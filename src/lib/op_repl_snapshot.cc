/*
 * Flare
 * --------------
 * Copyright (C) 2008-2014 GREE, Inc.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */
/**
 *	op_repl_snapshot.cc
 *
 *	implementation of gree::flare::op_repl_snapshot (see the header for the
 *	wire protocol and rationale)
 */
#include "op_repl_snapshot.h"
#include "bwlimitter.h"
#include "snapshot_reader.h"
#include "snapshot_header.h"
#include <boost/lexical_cast.hpp>
#include "connection_tcp.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#include "copy_capacity.h"
#endif

#include <algorithm>
#include <dirent.h>
#include <poll.h>
#include <sys/stat.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "external_follower.h"

namespace gree {
namespace flare {

// Stream files in bounded chunks so neither side ever materializes a whole
// SST in memory and the bandwidth throttle gets fine-grained sleep points.
static const size_t kSnapshotChunkBytes = 1024 * 1024;

// 120 s without one byte accepted: the receiver reads the socket
// continuously while it writes each file (op_repl_snapshot::_run_client),
// so only a receiver that stopped (hung, its disk stalled for minutes, or a
// half-open connection) waits that long; its own space watch stops the copy
// by closing the connection, which ends the serve at once. The sender's
// bwlimit sleeps are between writes and never count as a stall.
int op_repl_snapshot::reseed_progress_timeout_ms = 120 * 1000;
int op_repl_snapshot::keepalive_interval_ms = 10 * 1000;

// {{{ ctor/dtor
op_repl_snapshot::op_repl_snapshot(shared_connection c, storage* st):
		op(c, "repl_snapshot"),
		_storage(st),
		_bwlimit(0),
		_peer_bwlimit_request(0),
		_received_seq(0),
		_received_count(-1),
		_busy(false),
		_busy_space(false),
		_capture(false),
		_want_ext_header(false),
		_seed_token_bad(false),
		_want_keepalive(false),
		_capture_deadline_sec(kCaptureMaxDeadlineSec) {
}

op_repl_snapshot::~op_repl_snapshot() {
}
// }}}

// {{{ protected methods
int op_repl_snapshot::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	// Optional: the client's requested bandwidth cap in KB/s (0 = no
	// preference). The effective cap is min(server-configured, requested).
	// Unknown trailing tokens are ignored for forward compat.
	// tokens end at ' ', '\n' or NUL; a trailing '\r' is not part of one
	struct tok {
		static unsigned int next(const char* src, char* dst, unsigned int n) {
			const unsigned int used = util::next_word(src, dst, n);
			const size_t l = strlen(dst);
			if (l > 0 && dst[l - 1] == '\r') {
				dst[l - 1] = '\0';
			}
			return used;
		}
	};
	char q[BUFSIZ];
	const char* cur = p;
	cur += tok::next(cur, q, sizeof(q));
	if (q[0]) {
		try {
			this->_peer_bwlimit_request = boost::lexical_cast<uint64_t>(q);
		} catch (...) {
			// ignore malformed value; keep server default
		}
	}
	// Optional: "capture [<deadline_sec>]" — the verification capture mode
	// (see op_repl_snapshot.h). A deadline above the server maximum is cut
	// to it; a malformed or zero one keeps the maximum.
	// Optional, anywhere after the bandwidth: "hdr=ext" — the requester reads the extra header
	// words (see snapshot_header.h); without it the header is the previous release's.
	this->_want_ext_header = snapshot_header::request_wants_ext(string("repl_snapshot ") + p);
	// Optional: "seed <token>" — the receiver's offer of a concurrent seed (snapshot_header.h). A request with a
	// malformed token is refused in _run_server; one without the word is served exactly as before.
	{
		const int f = snapshot_header::find_seed_token(string(p), this->_seed_token);
		this->_seed_token_bad = f < 0;
		if (f <= 0) {
			this->_seed_token.clear();
		}
	}
	this->_want_keepalive = snapshot_header::request_wants_keepalive(string("repl_snapshot ") + p);
	char w[BUFSIZ];
	cur += tok::next(cur, w, sizeof(w));
	if (strcmp(w, "capture") == 0) {
		this->_capture = true;
		char d[BUFSIZ];
		tok::next(cur, d, sizeof(d));
		if (d[0]) {
			try {
				const uint64_t sec = boost::lexical_cast<uint64_t>(d);
				if (sec > 0 && sec < kCaptureMaxDeadlineSec) {
					this->_capture_deadline_sec = sec;
				}
			} catch (...) {
			}
		}
	}
	delete[] p;
	return 0;
}

/**
 *	SERVER side (the reseed SOURCE): create a checkpoint, stream its files.
 */
int op_repl_snapshot::_run_server() {
#ifdef HAVE_LIBROCKSDB
	if (this->_storage == NULL || this->_storage->get_type() != storage::type_rocksdb) {
		return this->_send_result(result_server_error, "not_supported");
	}
	storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "internal_error");
	}
	// restore provenance: an unverified RESTORED copy is not a replication source: its data may belong to another partition / routing layout (a
	// copy of it would come out bound to the map, laundering the restore)
	if (rdb->is_restored_unverified()) {
		log_warning("repl_snapshot refused: this copy is an unverified RESTORED copy", 0);
		return this->_send_result(result_server_error, "restored_unverified");
	}
	// "seed" offered with a missing or malformed token: refused before anything is pinned or counted
	if (this->_seed_token_bad) {
		log_warning("repl_snapshot refused: malformed seed token", 0);
		return this->_send_result(result_server_error, "seed_token_invalid");
	}

	// EXTERNAL FOLLOWER caps (external-follower-* options). Only a peer listed
	// in external-follower-peers is affected; an in-cluster replica passes
	// through untouched. Refused before anything is pinned or flushed.
	external_follower_registry& efr = external_follower_registry::instance();
	const string ext_peer = external_follower_registry::peer_address(this->_connection);
	const bool ext = efr.is_external(ext_peer);
	if (ext) {
		if (efr.admit(ext_peer, time(NULL)) == external_follower_registry::admit_follower_limit) {
			log_warning("repl_snapshot refused: external follower limit reached (peer=%s)", ext_peer.c_str());
			return this->_send_result(result_server_error, "external_follower_limit");
		}
		if (!efr.snapshot_begin(ext_peer)) {
			log_notice("repl_snapshot refused: external snapshot concurrency cap reached (peer=%s)", ext_peer.c_str());
			return this->_send_result(result_server_error, "busy");
		}
	}
	// releases the external slot and records the serve on every exit
	struct ext_serve_guard {
		external_follower_registry*	r;
		string						peer;
		bool						active;
		bool						ok;
		uint64_t					bytes;
		uint64_t					checked;		// bytes read by the CRC passes so far (the serve reads each file twice)
		time_t						started;
		uint64_t					reported_ms;	// monotonic time of the last live report
		ext_serve_guard(): r(NULL), active(false), ok(false), bytes(0), checked(0), started(time(NULL)), reported_ms(0) {}
		// the live number of the transfer: at most once a second (one lock of the registry), never per write
		void report(bool force) {
			if (!active) {
				return;
			}
			struct timespec t;
			clock_gettime(CLOCK_MONOTONIC, &t);
			const uint64_t ms = static_cast<uint64_t>(t.tv_sec) * 1000 + static_cast<uint64_t>(t.tv_nsec) / 1000000;
			if (force || reported_ms == 0 || ms - reported_ms >= 1000) {
				reported_ms = ms;
				r->snapshot_progress(peer, bytes, checked);
			}
		}
		~ext_serve_guard() {
			if (active) {
				const time_t now = time(NULL);
				r->snapshot_end(peer, ok, bytes, now > started ? static_cast<uint64_t>(now - started) : 0);
			}
		}
	} ext_guard;
	if (ext) {
		ext_guard.r = &efr;
		ext_guard.peer = ext_peer;
		ext_guard.active = true;
	}

	// VERIFICATION CAPTURE: guards before anything is pinned or flushed
	connection_tcp* ctcp = NULL;
	int64_t capture_reserve = -1;
	if (this->_capture) {
		string why;
		const char* reason = NULL;
		ctcp = dynamic_cast<connection_tcp*>(this->_connection.get());
		if (ctcp == NULL) {
			reason = "unbounded_connection";
			why = "the connection cannot carry write deadlines";
		} else if (rdb->is_rebuild_in_flight()) {
			reason = "rebuild_in_flight";
			why = "a rebuild is running on this node";
		} else {
			uint64_t need = 0;
			capture_reserve = rdb->get_rebuild_reserve_bytes();
			const capacity_verdict v = decide_capture_capacity(capture_reserve, true, rdb->local_copy_bytes(),
				rdb->rebuild_space_available(), need, why);
			if (v != capacity_ok) {
				reason = capacity_verdict_name(v);
			}
		}
		if (reason != NULL) {
			log_warning("capture refused (%s): %s — nothing pinned, no checkpoint", reason, why.c_str());
			rdb->note_capture(1, reason);
			return this->_send_result(result_server_error, (string("capture_refused ") + reason).c_str());
		}
		log_notice("capture may start: %s (progress timeout %d ms, deadline %llu s)", why.c_str(),
			kCaptureProgressMs, (unsigned long long)this->_capture_deadline_sec);
	}

	string cp_path;
	uint64_t cp_seq = 0;
	uint64_t capture_deadline_ms = 0;
	// The pin on file deletions: the receiver's follow-up WAL catch-up needs the range (cp_seq, now] to still exist
	// on THIS node. A request that offers "seed <token>" (and a node with rocksdb-snapshot-attach-pin on) is served
	// with the ATTACH pin: held until the receiver's WAL reader has been served its first slice from cp_seq (or
	// seed-attach-timeout-ms, or the serve ends); every other request keeps the whole-serve pin (unpinned in every
	// exit path). One guard object releases it, exactly once, whatever the exit.
	struct pin_guard {
		storage_rocksdb*	rdb;
		string				token;			// attach pin (non-empty) or the whole-serve pin (empty)
		bool				held;
		uint64_t			started_ms;
		pin_guard(storage_rocksdb* r): rdb(r), held(false), started_ms(0) {}
		int hold_whole() {
			if (rdb->serve_pin_take(started_ms) < 0) {
				return -1;
			}
			held = true;
			return 0;
		}
		int hold_attach(const string& t) {
			const int r = rdb->seed_attach_open(t);
			if (r == 0) {
				token = t;
				held = true;
			}
			return r;
		}
		void poll() {
			if (held && !token.empty()) {
				rdb->seed_attach_poll(token);
			}
		}
		void release() {
			if (!held) {
				return;
			}
			held = false;
			if (!token.empty()) {
				rdb->seed_attach_close(token);
			} else {
				rdb->serve_pin_drop(started_ms);
			}
		}
		~pin_guard() { release(); }
	} pin(rdb);
	const bool attach = !this->_capture && !this->_seed_token.empty() && rdb->get_snapshot_attach_pin();
	if (attach) {
		const int pr = pin.hold_attach(this->_seed_token);
		if (pr == -1) {
			log_warning("repl_snapshot refused: the seed token is already serving", 0);
			return this->_send_result(result_server_error, "seed_token_in_use");
		}
		if (pr < 0) {
			return this->_send_result(result_server_error, "pin_failed");
		}
	} else if (pin.hold_whole() < 0) {
		return this->_send_result(result_server_error, "pin_failed");
	}
	if (attach) {
		// the space admission on an estimate, before the checkpoint: a refused serve must not flush the memtables, which
		// grows what the receiver's serial attempt has to fit (design-concurrent-seed.md §4.2). The exact admission
		// after the checkpoint stays.
		string why;
		if (!rdb->snapshot_serve_admit_estimate(ext ? storage_rocksdb::serve_external : storage_rocksdb::serve_in_cluster, why)) {
			log_warning("snapshot serve refused (busy, space): %s", why.c_str());
			pin.release();
			return this->_send_result(result_server_error, "busy space");
		}
	}
	const int cr = rdb->create_snapshot_checkpoint(cp_path, cp_seq, ext ? storage_rocksdb::serve_external : storage_rocksdb::serve_in_cluster, !attach);
	if (cr < 0) {
		pin.release();
		if (this->_capture) {
			rdb->note_capture(1, cr == -2 ? "busy" : "checkpoint_failed");
		}
		// one serve per class (design §5, docs/design-concurrent-seed.md §4.2): the requester waits and retries
		return this->_send_result(result_server_error, cr == -2 ? "busy" : "checkpoint_failed");
	}
	if (attach) {
		rdb->seed_attach_set_seq(this->_seed_token, cp_seq);
	}
	if (ctcp != NULL) {
		// from here every write is bounded: a peer that stays connected but
		// stops reading ends the serve (and its pin) instead of holding it
		ctcp->set_write_progress_timeout_ms(kCaptureProgressMs);
		ctcp->set_write_deadline_from_now(static_cast<int>(this->_capture_deadline_sec * 1000));
		struct timespec dl;
		clock_gettime(CLOCK_MONOTONIC, &dl);
		capture_deadline_ms = static_cast<uint64_t>(dl.tv_sec) * 1000 + static_cast<uint64_t>(dl.tv_nsec) / 1000000
			+ this->_capture_deadline_sec * 1000;
	} else if (!this->_capture) {
		// RESEED: the progress bound only (review 2026-10-12, round 8). Before,
		// a receiver that stayed connected without reading held the
		// checkpoint, the file-deletion pin and the one-serve slot (every
		// other reseed answered busy) for as long as the connection lived.
		ctcp = dynamic_cast<connection_tcp*>(this->_connection.get());
		if (ctcp != NULL) {
			ctcp->set_write_progress_timeout_ms(op_repl_snapshot::reseed_progress_timeout_ms);
		} else {
			log_notice("snapshot serve on a non-TCP connection: its writes are not bounded", 0);
		}
	}
	// why a write failed (capture: recorded; reseed: logged)
	struct write_fail {
		static string why(connection_tcp* t) {
			if (t == NULL) return "write";
			const int e = t->get_errno();
			return e == -4 ? "no_progress" : e == -5 ? "deadline" : "write";
		}
	};

	// Enumerate the checkpoint's regular files (checkpoints are flat).
	vector<pair<string, uint64_t> > files;
	DIR* d = opendir(cp_path.c_str());
	if (d == NULL) {
		rdb->remove_snapshot_checkpoint(cp_path);
		pin.release();
		return this->_send_result(result_server_error, "checkpoint_unreadable");
	}
	struct dirent* ent;
	while ((ent = readdir(d)) != NULL) {
		string n = ent->d_name;
		if (n == "." || n == "..") {
			continue;
		}
		struct stat st;
		string child = cp_path + "/" + n;
		if (stat(child.c_str(), &st) == 0 && S_ISREG(st.st_mode)) {
			files.push_back(make_pair(n, static_cast<uint64_t>(st.st_size)));
		}
	}
	closedir(d);

	// The live-key count at the checkpoint's sequence, read from the checkpoint itself (exact by
	// construction), so the receiver need not scan every key. Absent when it cannot be stated
	// exactly; an older receiver ignores the extra word.
	uint64_t cp_count = 0;
	bool counts_present = false;
	if (this->_want_ext_header) {
		counts_present = rdb->read_checkpoint_count(cp_path, cp_count) == 0;
	}
	// the live number of the CRC pass: inside the read, rate-limited by the guard (once a second), never per write
	struct crc_progress {
		ext_serve_guard*	guard;
		uint64_t			base;
		// capture only: the CRC pass is throttled, so no write happens during it; the capture's
		// TOTAL deadline and a reader that went away must still end the serve inside the pass
		// (as when the pass was unthrottled), not after it
		bool				bounded;
		// reseed and capture alike: a receiver that closed its connection ends the serve inside the pass, so the
		// serve slot (and the checkpoint, the pin) is not held for as long as the throttled pass takes
		// (CI 51758305569: C3's receiver was killed, the external slot stayed busy through C4-C6)
		bool				watch_peer;
		int					sock;
		uint64_t			deadline_ms;
		const char*			why;
		// the attach pin's window must end inside the CRC pass too: it is bandwidth-limited and can run for
		// as long as the file takes, with no write (and so no poll of the send loop) in between
		pin_guard*			pin;
		// reseed: a requester that asked gets a KEEPALIVE line when the pass has sent nothing for a
		// while, so its read timeout measures a dead source, not a throttled checksum pass
		connection*			conn;
		bool				keepalive;
		uint64_t			last_sent_ms;
		static uint64_t now_ms() {
			struct timespec t;
			clock_gettime(CLOCK_MONOTONIC, &t);
			return static_cast<uint64_t>(t.tv_sec) * 1000 + static_cast<uint64_t>(t.tv_nsec) / 1000000;
		}
		static bool on_bytes(void* ctx, uint64_t pass_bytes) {
			crc_progress* self = static_cast<crc_progress*>(ctx);
			self->guard->checked = self->base + pass_bytes;
			self->guard->report(false);
			if (self->pin != NULL) {
				self->pin->poll();
			}
			if (self->keepalive && self->conn != NULL) {
				const uint64_t t = now_ms();
				if (t - self->last_sent_ms >= static_cast<uint64_t>(op_repl_snapshot::keepalive_interval_ms)) {
					const char* ka = snapshot_header::keepalive_line();
					if (self->conn->write(ka, strlen(ka)) < 0) {
						self->why = "write";
						return false;
					}
					self->last_sent_ms = t;
				}
			}
			if (self->bounded && now_ms() >= self->deadline_ms) {
				self->why = "deadline";
				return false;
			}
			if (self->watch_peer && self->sock >= 0) {
				struct pollfd pf;
				pf.fd = self->sock;
				pf.events = POLLRDHUP;
				pf.revents = 0;
				if (poll(&pf, 1, 0) > 0 && (pf.revents & (POLLRDHUP | POLLHUP | POLLERR | POLLNVAL))) {
					self->why = "write";
					return false;
				}
			}
			return true;
		}
	};

	char line[BUFSIZ];
	// the checkpoint's size, named in the header as a last token (a receiver that does not know it ignores it)
	uint64_t total_bytes = 0;
	for (size_t i = 0; i < files.size(); i++) {
		total_bytes += files[i].second;
	}
	if (attach) {
		// space admission (docs/design-concurrent-seed.md §4.2): the serve's own checkpoint and those of the serves
		// running must fit above the floor, else busy (reason space)
		string why;
		if (!rdb->snapshot_serve_admit_space(cp_path, total_bytes, why)) {
			log_warning("snapshot serve refused (busy, space): %s", why.c_str());
			rdb->remove_snapshot_checkpoint(cp_path);
			pin.release();
			return this->_send_result(result_server_error, "busy space");
		}
	}
	if (ext) {
		efr.snapshot_offer(ext_peer, total_bytes);
	}
	// counts=/total= only for a requester that asked (hdr=ext): the previous release's receivers
	// and tools read a strict 4- or 5-word header (snapshot_header.h)
	snprintf(line, sizeof(line), "%s", snapshot_header::format(cp_seq, rdb->get_master_id(), files.size(), this->_capture,
		this->_want_ext_header, counts_present, cp_count, total_bytes, attach ? this->_seed_token : string()).c_str());
	if (this->_connection->write(line, strlen(line)) < 0) {
		rdb->remove_snapshot_checkpoint(cp_path);
		pin.release();
		if (this->_capture) {
			rdb->note_capture(2, write_fail::why(ctcp));
		} else {
			log_warning("snapshot serve ended before the first file (%s): checkpoint removed, file deletions re-enabled, slot released",
				write_fail::why(ctcp).c_str());
		}
		return -1;
	}

	// Never saturate the NIC against serving traffic: the SENDER throttles.
	// Effective cap = min(this node's rocksdb-snapshot-bwlimit — default
	// ~1/4 of a 1 Gbps link — and whatever the receiver asked for).
	uint64_t effective_kbps = static_cast<uint64_t>(rdb->get_snapshot_bwlimit() < 0 ? 0 : rdb->get_snapshot_bwlimit());
	if (this->_peer_bwlimit_request > 0
			&& (effective_kbps == 0 || this->_peer_bwlimit_request < effective_kbps)) {
		effective_kbps = this->_peer_bwlimit_request;
	}
	// an external follower is also held to external-follower-snapshot-bwlimit,
	// and a request for "no preference" cannot lift it (it is a min)
	effective_kbps = efr.snapshot_bwlimit_kbps(ext_peer, effective_kbps);
	log_notice("snapshot stream bwlimit: %llu KB/s (server=%d, requested=%llu; 0=unlimited)",
		(unsigned long long)effective_kbps, rdb->get_snapshot_bwlimit(),
		(unsigned long long)this->_peer_bwlimit_request);
	bwlimitter bw;
	bw.set_bwlimit(effective_kbps);
	bwlimit_throttle throttle(bw);
	snapshot_reader reader(&throttle, kSnapshotChunkBytes);

	int r = 0;
	string abort_why;		// capture: why the serve was ended early
	struct timespec last_watch;
	clock_gettime(CLOCK_MONOTONIC, &last_watch);
	char* buf = new char[kSnapshotChunkBytes];
	rdb->peaks_begin(true);		// the measured window of this serve (source side)
	for (size_t i = 0; i < files.size() && r == 0; i++) {
		rdb->peaks_sample(true);
		const string& name = files[i].first;
		uint64_t size = files[i].second;

		// Per-file CRC-32, announced IN the FILE header so the receiver can
		// verify the raw byte stream end-to-end (a desynced/torn transport
		// otherwise installs shifted garbage as the live DB — observed as
		// sticky RocksDB "Corruption: unknown WriteBatch tag"). The header
		// gains a 4th token, which pre-CRC receivers parse-and-ignore
		// (next_word), so mixed-version reseeds keep working. Costs one
		// extra sequential read of the (hardlinked, immutable) checkpoint
		// file before streaming it.
		// The same limiter is charged for BOTH reads (this CRC pass and the
		// stream below), so rocksdb-snapshot-bwlimit bounds the disk read
		// rate too; pages this serve faults in are dropped once sent.
		string child = cp_path + "/" + name;
		uint32_t crc = 0;
		if (reader.open(child) < 0) {
			log_err("failed to open checkpoint file for checksum [%s]", child.c_str());
			r = -1;
			break;
		}
		pin.poll();
		crc_progress prog;
		prog.guard = &ext_guard;
		prog.base = ext_guard.checked;
		prog.bounded = this->_capture && ctcp != NULL;
		prog.watch_peer = ctcp != NULL;
		prog.sock = ctcp != NULL ? ctcp->get_sock() : -1;
		prog.deadline_ms = capture_deadline_ms;
		prog.why = NULL;
		prog.pin = &pin;
		prog.conn = this->_connection.get();
		prog.keepalive = this->_want_keepalive && !this->_capture;
		prog.last_sent_ms = crc_progress::now_ms();
		if (reader.crc(crc, buf, &crc_progress::on_bytes, &prog) < 0) {
			if (prog.why != NULL) {
				abort_why = prog.why;
				log_warning("%s checksum pass ended (%s)", this->_capture ? "capture" : "snapshot serve", prog.why);
			} else {
				log_err("failed to read checkpoint file for checksum [%s]", child.c_str());
			}
			r = -1;
			break;
		}

		ext_guard.checked = prog.base + size;
		ext_guard.report(true);		// the file's CRC pass is done: once per file
		snprintf(line, sizeof(line), "FILE %s %llu %u\r\n", name.c_str(), (unsigned long long)size, crc);
		if (this->_connection->write(line, strlen(line)) < 0) {
			r = -1;
			abort_why = write_fail::why(ctcp);
			break;
		}

		uint64_t sent = 0;
		while (sent < size) {
			size_t want = static_cast<size_t>(min<uint64_t>(kSnapshotChunkBytes, size - sent));
			ssize_t got = reader.read(buf, want);
			if (got <= 0) {
				log_err("short read streaming checkpoint file [%s] (sent=%llu size=%llu)",
					child.c_str(), (unsigned long long)sent, (unsigned long long)size);
				r = -1;
				break;
			}
			if (this->_connection->write(buf, static_cast<int>(got)) < 0) {
				r = -1;
				abort_why = write_fail::why(ctcp);
				break;
			}
			sent += got;
			pin.poll();
			ext_guard.bytes += got;
			ext_guard.report(false);
			if (this->_capture) {
				// at most once a second: free space must stay at the reserve
				struct timespec now;
				clock_gettime(CLOCK_MONOTONIC, &now);
				if (now.tv_sec > last_watch.tv_sec) {
					last_watch = now;
					string why;
					if (!capacity_watch_ok(capture_reserve, rdb->rebuild_space_available(), why)) {
						log_warning("capture ABORTED: free space fell below the reserve (%s)", why.c_str());
						abort_why = "no_space";
						r = -1;
						break;
					}
				}
			}
			reader.release_sent();
		}
		reader.close();
	}
	reader.close();
	delete[] buf;

	rdb->peaks_sample(true, true);
	rdb->remove_snapshot_checkpoint(cp_path);
	pin.release();

	if (r < 0) {
		// The stream is torn mid-file; the peer detects the short read and
		// falls back to the legacy dump. Nothing more we can send safely.
		if (this->_capture) {
			rdb->note_capture(2, abort_why.empty() ? "write" : abort_why);
			log_warning("capture serve ended early (%s): checkpoint removed, slot released",
				abort_why.empty() ? "write" : abort_why.c_str());
		} else {
			log_warning("snapshot serve ended early (%s): checkpoint removed, file deletions re-enabled, slot released; the receiver falls back (staged dump)",
				abort_why.empty() ? "local_read" : abort_why.c_str());
		}
		return -1;
	}

	if (this->_connection->write("END\r\n", 5) < 0) {
		if (this->_capture) {
			rdb->note_capture(2, write_fail::why(ctcp));
		} else {
			log_warning("snapshot serve: END not delivered (%s); checkpoint already removed, slot released", write_fail::why(ctcp).c_str());
		}
		return -1;
	}
	if (this->_capture) {
		rdb->note_capture(0, "");
	} else if (ctcp != NULL) {
		// the connection serves further requests: unbounded again
		ctcp->set_write_progress_timeout_ms(0);
	}
	ext_guard.ok = true;
	log_notice("snapshot streamed to peer (files=%zu, seq=%llu)", files.size(), (unsigned long long)cp_seq);
	return 0;
#else
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

int op_repl_snapshot::run_client() {
	if (this->_run_client() < 0) {
		return -1;
	}
	// No trailing result line beyond END; nothing else to parse.
	return 0;
}

int op_repl_snapshot::_fail(const string& cause) {
	this->_fail_cause = cause;
	log_warning("snapshot bootstrap ended early: %s", cause.c_str());
	return -1;
}

string op_repl_snapshot::_read_failure() {
	connection_tcp* t = dynamic_cast<connection_tcp*>(this->_connection.get());
	if (t == NULL) {
		return "the read from the source failed";
	}
	char b[160];
	switch (t->get_errno()) {
	case -1:
		snprintf(b, sizeof(b), "no data from the source for %d ms (read timeout)", t->get_read_timeout());
		break;
	case -2:
		snprintf(b, sizeof(b), "the source closed the connection");
		break;
	case -3:
		snprintf(b, sizeof(b), "the request deadline ran out");
		break;
	default:
		snprintf(b, sizeof(b), "the read from the source failed (errno %d)", t->get_errno());
		break;
	}
	return b;
}

/**
 *	CLIENT side (the reconstructing SLAVE): pull files, swap the DB in.
 */
int op_repl_snapshot::_run_client() {
	this->_fail_cause.clear();
#ifdef HAVE_LIBROCKSDB
	if (this->_storage == NULL || this->_storage->get_type() != storage::type_rocksdb) {
		return this->_fail("the local storage is not RocksDB");
	}
	storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (rdb == NULL) {
		return this->_fail("the local storage is not RocksDB");
	}

	{
		char req[160];
		snprintf(req, sizeof(req), "repl_snapshot %llu %s %s", (unsigned long long)this->_bwlimit, snapshot_header::request_word(),
			snapshot_header::keepalive_word());
		string line = req;
		if (!this->_seed_offer.empty()) {
			// the offer (an old source reads the words it knows and ignores these: it answers the plain header)
			line += " seed " + this->_seed_offer;
		}
		if (this->_connection->writeline(line.c_str()) < 0) {
			return this->_fail("the request could not be sent to the source");
		}
	}

	char* p;
	if (this->_connection->readline(&p) < 0) {
		return this->_fail("no reply to the snapshot request: " + this->_read_failure());
	}
	char q[BUFSIZ];
	int n = util::next_word(p, q, sizeof(q));
	if (strcmp(q, "SNAPSHOT") != 0) {
		// "SERVER_ERROR busy": the source is serving another snapshot
		// "SERVER_ERROR busy space": it has no room for a concurrent seed's serve (_run_server, design §4.2)
		this->_busy = strcmp(q, "SERVER_ERROR") == 0 && strstr(p, "busy") != NULL;
		this->_busy_space = this->_busy && strstr(p, "busy space") != NULL;
		log_warning("peer declined snapshot (reply=%s)%s", p, this->_busy ? " — busy: wait and retry" : "");
		this->_fail_cause = string("the source declined: ") + p;
		delete[] p;
		return -1;
	}
	n += util::next_word(p + n, q, sizeof(q));
	uint64_t cp_seq = 0;
	try {
		cp_seq = boost::lexical_cast<uint64_t>(q);
	} catch (...) {
		delete[] p;
		return this->_fail("the snapshot header has no readable sequence");
	}
	n += util::next_word(p + n, q, sizeof(q));		// master_id (informational; the
	string peer_master_id = q;						// authoritative copy is IN the files)
	n += util::next_word(p + n, q, sizeof(q));
	uint64_t nfiles = 0;
	try {
		nfiles = boost::lexical_cast<uint64_t>(q);
	} catch (...) {
		delete[] p;
		return this->_fail("the snapshot header has no readable file count");
	}
	// optional words after the file count: "capture" (ignored here), "counts=<n>", the live-key
	// count at the checkpoint's sequence, and "total=<bytes>", the checkpoint's size (each absent
	// from an older source); unknown ones are ignored
	int64_t carried_count = -1;
	uint64_t total_bytes = 0;
	seed_header sh;
	sh.cp_seq = cp_seq;
	sh.master_id = peer_master_id;
	sh.nfiles = nfiles;
	for (;;) {
		const int w = util::next_word(p + n, q, sizeof(q));
		if (w <= 0 || q[0] == '\0') {
			break;
		}
		n += w;
		if (strcmp(q, "seed") == 0) {
			// "seed <token> <total_bytes>": the source's capability. Taken only when the token is the one offered.
			char tk[BUFSIZ], tb[BUFSIZ];
			const int w1 = util::next_word(p + n, tk, sizeof(tk));
			if (w1 > 0) {
				n += w1;
			}
			const int w2 = w1 > 0 ? util::next_word(p + n, tb, sizeof(tb)) : 0;
			if (w2 > 0) {
				n += w2;
			}
			if (w1 > 0 && w2 > 0 && !this->_seed_offer.empty() && this->_seed_offer == tk) {
				try {
					sh.total_bytes = boost::lexical_cast<uint64_t>(tb);
					sh.token = tk;
					sh.has_seed = true;
				} catch (...) {
					sh.has_seed = false;
				}
			}
		} else if (strncmp(q, "counts=", 7) == 0) {
			try {
				const uint64_t c = boost::lexical_cast<uint64_t>(q + 7);
				if (c <= (static_cast<uint64_t>(1) << 62)) {
					carried_count = static_cast<int64_t>(c);
				}
			} catch (...) {
				carried_count = -1;		// unreadable: not used
			}
		} else if (strncmp(q, "total=", 6) == 0) {
			try {
				total_bytes = boost::lexical_cast<uint64_t>(q + 6);
			} catch (...) {
				total_bytes = 0;
			}
		}
	}
	delete[] p;
	this->_received_count = carried_count;
	if (sh.has_seed && total_bytes == 0) {
		total_bytes = sh.total_bytes;		// the progress total when the extended header was not asked for
	}
	if (this->_header_hook) {
		string why;
		if (!this->_header_hook(sh, why)) {
			log_err("snapshot transfer refused after the header: %s", why.c_str());
			return -1;
		}
	}

	string staging;
	if (!this->_receive_dir.empty()) {
		staging = this->_receive_dir;		// created (empty) by the caller, removed by it on failure
	} else if (rdb->prepare_snapshot_staging(staging) < 0) {
		return this->_fail("the staging directory could not be prepared");
	}

	log_notice("snapshot bootstrap: receiving %llu files (seq=%llu, source master_id=%s)",
		(unsigned long long)nfiles, (unsigned long long)cp_seq, peer_master_id.c_str());

	int r = 0;
	uint64_t received = 0;
	uint64_t watched = 0;
	struct timespec progress_at;
	clock_gettime(CLOCK_MONOTONIC, &progress_at);
	if (this->_progress) {
		this->_progress(0, total_bytes);
	}
	for (uint64_t i = 0; i < nfiles && r == 0; i++) {
		if (this->_space_watch) {
			string why;
			if (!this->_space_watch(why)) {
				log_err("snapshot transfer stopped by the space watch (received=%llu bytes): %s", (unsigned long long)received, why.c_str());
				this->_fail_cause = "the space watch stopped the transfer: " + why;
				r = -1;
				break;
			}
		}
		// the source sends KEEPALIVE lines while its checksum pass of a large file is throttled
		for (;;) {
			if (this->_connection->readline(&p) < 0) {
				this->_fail_cause = "waiting for file " + boost::lexical_cast<string>(i + 1) + " of " + boost::lexical_cast<string>(nfiles) + ": " + this->_read_failure();
				p = NULL;
				break;
			}
			util::next_word(p, q, sizeof(q));
			if (strcmp(q, "KEEPALIVE") != 0) {
				break;
			}
			delete[] p;
		}
		if (p == NULL) {
			r = -1;
			break;
		}
		n = util::next_word(p, q, sizeof(q));
		if (strcmp(q, "FILE") != 0) {
			log_err("snapshot stream desync (expected FILE, got [%s])", p);
			this->_fail_cause = "stream desync: expected FILE";
			delete[] p;
			r = -1;
			break;
		}
		n += util::next_word(p + n, q, sizeof(q));
		string name = q;
		n += util::next_word(p + n, q, sizeof(q));
		uint64_t size = 0;
		try {
			size = boost::lexical_cast<uint64_t>(q);
		} catch (...) {
			this->_fail_cause = "the FILE line has no readable size";
			delete[] p;
			r = -1;
			break;
		}
		// Optional 4th token (servers with per-file checksums): CRC-32 of the
		// file's raw bytes. Absent on older senders -> no verification.
		bool has_crc = false;
		uint32_t want_crc = 0;
		n += util::next_word(p + n, q, sizeof(q));
		if (q[0] != '\0') {
			try {
				want_crc = boost::lexical_cast<uint32_t>(q);
				has_crc = true;
			} catch (...) {
				// unknown extra token: ignore (forward compatibility)
			}
		}
		delete[] p;
		if (i == 0 && this->_first_file_hook) {
			string why;
			if (!this->_first_file_hook(why)) {
				log_err("snapshot transfer refused at the first file: %s", why.c_str());
				r = -1;
				break;
			}
		}

		// Path-traversal guard: reject separators and dotfiles outright.
		if (name.empty() || name[0] == '.' || name.find('/') != string::npos) {
			log_err("refusing suspicious snapshot file name [%s]", name.c_str());
			this->_fail_cause = "a suspicious file name was refused";
			r = -1;
			break;
		}

		string child = staging + "/" + name;
		FILE* fp = fopen(child.c_str(), "wb");
		if (fp == NULL) {
			log_err("failed to create staging file [%s]", child.c_str());
			this->_fail_cause = "a staging file could not be created";
			r = -1;
			break;
		}
		uint64_t got_total = 0;
		uint32_t got_crc = 0;
		while (got_total < size) {
			int want = static_cast<int>(min<uint64_t>(kSnapshotChunkBytes, size - got_total));
			char* data = NULL;
			if (this->_connection->readsize(want, &data) < 0 || data == NULL) {
				this->_fail_cause = "reading file " + name + " (" + boost::lexical_cast<string>(got_total) + " of " + boost::lexical_cast<string>(size) + " bytes): " + this->_read_failure();
				r = -1;
				break;
			}
			got_crc = util::crc32(got_crc, reinterpret_cast<const uint8_t*>(data), static_cast<size_t>(want));
			size_t written = fwrite(data, 1, want, fp);
			delete[] data;
			if (written != static_cast<size_t>(want)) {
				log_err("short write to staging file [%s]", child.c_str());
				this->_fail_cause = "a short write to the staging file";
				r = -1;
				break;
			}
			got_total += want;
			watched += want;
			if (this->_progress) {
				struct timespec t;
				clock_gettime(CLOCK_MONOTONIC, &t);
				if (t.tv_sec > progress_at.tv_sec) {
					progress_at = t;
					this->_progress(received + got_total, total_bytes);
				}
			}
			if (this->_space_watch && watched >= kSpaceWatchBytes) {
				watched = 0;
				string why;
				if (!this->_space_watch(why)) {
					log_err("snapshot transfer stopped by the space watch (file %s): %s", name.c_str(), why.c_str());
					this->_fail_cause = "the space watch stopped the transfer: " + why;
					r = -1;
					break;
				}
			}
		}
		fclose(fp);
		received += got_total;
		if (this->_progress) {
			this->_progress(received, total_bytes);
		}
		if (r == 0 && has_crc && got_crc != want_crc) {
			// A checksum mismatch means the transport delivered different
			// bytes than the sender read from the checkpoint — installing
			// them would corrupt the live DB. Abort; the caller falls back
			// to the logical dump and the staging dir is discarded.
			log_err("snapshot file checksum mismatch [%s] (want=%u, got=%u) -> aborting snapshot bootstrap",
				name.c_str(), want_crc, got_crc);
			this->_fail_cause = "checksum mismatch in " + name;
			r = -1;
		}
	}

	if (r == 0) {
		if (this->_connection->readline(&p) < 0) {
			this->_fail_cause = "waiting for END: " + this->_read_failure();
			r = -1;
		} else {
			util::next_word(p, q, sizeof(q));
			if (strcmp(q, "END") != 0) {
				log_err("snapshot stream missing END (got [%s])", p);
				this->_fail_cause = "the stream has no END";
				r = -1;
			}
			delete[] p;
		}
	}

	if (r < 0) {
		log_warning("snapshot bootstrap failed mid-stream (received=%llu bytes, cause: %s) -> removing the partial staging copy; caller falls back to full dump",
			(unsigned long long)received, this->_fail_cause.empty() ? "unknown" : this->_fail_cause.c_str());
		if (this->_receive_dir.empty()) {
			rdb->remove_snapshot_staging(staging);
		}
		return -1;
	}
	if (!this->_receive_dir.empty()) {
		// staged only: the caller opens, verifies and switches
		this->_received_seq = cp_seq;
		this->_received_master_id = peer_master_id;
		log_notice("snapshot received into [%s]: %llu bytes, checkpoint sequence %llu", staging.c_str(),
			(unsigned long long)received, (unsigned long long)cp_seq);
		return 0;
	}

	if (this->_pre_swap_gate) {
		string why;
		if (!this->_pre_swap_gate(why)) {
			log_warning("snapshot swap REFUSED by copy protection (%s) -> the staged copy is removed and the local copy is kept", why.c_str());
			rdb->remove_snapshot_staging(staging);
			return -1;
		}
	}
	if (rdb->swap_in_snapshot(staging, cp_seq, false, false, string(), carried_count) < 0) {
		// Refused (verification, unidentified history) or failed: the staged
		// copy must not stay on disk next to the full dump that follows — on
		// tmpfs that is two copies in RAM.
		rdb->remove_snapshot_staging(staging);
		return -1;
	}
	log_notice("snapshot bootstrap: swapped in %llu bytes, replication cursor at %llu",
		(unsigned long long)received, (unsigned long long)cp_seq);
	return 0;
#else
	return -1;
#endif
}
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

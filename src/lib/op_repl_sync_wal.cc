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
 *	op_repl_sync_wal.cc
 *
 *	implementation of gree::flare::op_repl_sync_wal
 *
 *	$Id$
 */
#include "op_repl_sync_wal.h"
#include "external_follower.h"
#include "snapshot_header.h"
#include "wal_standby_policy.h"
#include "standby_retire_policy.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for op_repl_sync_wal
 */
// D3: bounds for a batch announced on the wire. A WriteBatch has a 12-byte
// header; 1 GiB is far above any batch flared writes and keeps the size
// within readsize()'s int.
const size_t op_repl_sync_wal::kMinWireBatchBytes;
const size_t op_repl_sync_wal::kMaxWireBatchBytes;

// the sender's bound (see the header): slice + one client-accepted write + 4 MiB
// of metadata and write-group merge stays under the receiver's wire limit
static_assert(op_repl_sync_wal::kServerMaxSliceBytes + storage::entry::max_client_data_size + 4ULL * 1024 * 1024
		< op_repl_sync_wal::kMaxWireBatchBytes, "slice + one write must stay under the wire limit");

op_repl_sync_wal::op_repl_sync_wal(shared_connection c, storage* st):
		op(c, "repl_sync_wal"),
		_storage(st),
		_lsn(0),
		_client_master_id(""),
		_server_master_id(""),
		_client_result(client_server_error),
		_max_batch_bytes(0),
		_bwlimit_kbps(0),
		_interval_usec(0),
		_max_batches(0),
		_max_response_bytes(0),
		_seed_token_bad(false),
		_more_available(false),
		_applied(0),
		_skipped(0),
		_server_latest_lsn(0),
		_follow_mode(false),
		_follow_generation(0),
		_follow_strict(false),
		_follow_from_lsn(0),
		_strict_first(true),
		_strict_next(0),
		_epoch_line_seen(false),
		_retire_s(0),
		_tail_end_sent(false),
		_tail_end_s(0)
#ifdef HAVE_LIBROCKSDB
		, _pending_bytes(0)
		, _group_batches(kApplyGroupBatches)
		, _group_bytes(kApplyGroupBytes)
#endif
		{
}

/**
 *	dtor for op_repl_sync_wal
 */
op_repl_sync_wal::~op_repl_sync_wal() {
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	send client request
 */
int op_repl_sync_wal::run_client(uint64_t lsn, const string& master_id) {
	// Send the request, THEN read and apply the streamed WAL response.
	// Without the second step the master streams LSN/BATCH/.../END into a
	// connection the slave never reads: _client_result stays at its ctor
	// default (client_server_error), the caller sees a generic error and
	// falls back to a full dump every time, and wal_sync_success can never
	// increment. (Every other client op wires run_client the same way; see
	// op::run_client -> _parse_client_parameters.)
	if (this->_run_client(lsn, master_id) < 0) {
		// the request never went out: that is the connection, not a server answer
		// (the initial result, client_server_error, must not be read as one)
		if (this->_follow_strict) this->_client_result = client_transport_error;
		return -1;
	}
	return this->_parse_text_client_parameters();
}
// }}}

// {{{ protected methods
/**
 *	parser server request parameters
 *
 *	syntax:
 *	REPL_SYNC_WAL <lsn> <master_id>
 *
 *	<master_id> is either a UUID the slave remembers from the last sync
 *	or "-" meaning "I have no prior lineage (fresh slave)".
 */
int op_repl_sync_wal::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}

	char q[BUFSIZ];
	int n = util::next_digit(p, q, sizeof(q));
	if (q[0] == '\0') {
		log_warning("no LSN specified", 0);
		delete[] p;
		return -1;
	}

	try {
		this->_lsn = boost::lexical_cast<uint64_t>(q);
	} catch (boost::bad_lexical_cast e) {
		log_warning("invalid LSN [%s]", q);
		delete[] p;
		return -1;
	}

	// master_id token — missing ("") is accepted for backward
	// compatibility with pre-token clients; "-" explicitly means "no
	// prior lineage".
	n += util::next_word(p+n, q, sizeof(q));
	if (q[0] != '\0' && strcmp(q, "-") != 0) {
		this->_client_master_id = q;
	}
	log_debug("repl_sync_wal: lsn=%llu master_id=%s",
		this->_lsn, this->_client_master_id.c_str());

	// FOLLOW MODE (SAF-10b): optional trailing tokens
	//   <expected_epoch|-> <max_batches> <max_bytes>
	// A source that predates them ignores whatever it does not understand
	// (this is where the old "bogus parameter" notice was), and a follower
	// that gets no EPOCH line back refuses to follow — fail closed.
	n += util::next_word(p+n, q, sizeof(q));
	if (q[0] != '\0' && strcmp(q, "-") != 0) {
		this->_client_epoch = q;
	}
	n += util::next_word(p+n, q, sizeof(q));
	if (q[0] != '\0') {
		try {
			this->_max_batches = boost::lexical_cast<uint64_t>(q);
		} catch (boost::bad_lexical_cast&) {
			log_notice("bogus max_batches: %s -> ignoring", q);
		}
	}
	n += util::next_word(p+n, q, sizeof(q));
	if (q[0] != '\0') {
		try {
			this->_max_response_bytes = boost::lexical_cast<uint64_t>(q);
		} catch (boost::bad_lexical_cast&) {
			log_notice("bogus max_bytes: %s -> ignoring", q);
		}
	}

	// CONCURRENT SEED: a trailing "seed <token>" marks this request as the attached reader of that serve
	// (docs/design-concurrent-seed.md §1.2). It changes nothing in the checks below; a malformed token is refused.
	{
		const int f = snapshot_header::find_seed_token(string(p + n), this->_seed_token);
		this->_seed_token_bad = f < 0;
		if (f <= 0) {
			this->_seed_token.clear();
		}
	}

	delete[] p;
	return 0;
}

int op_repl_sync_wal::_run_server() {
#ifdef HAVE_LIBROCKSDB
	// Check if storage is RocksDB
	if (this->_storage->get_type() != storage::type_rocksdb) {
		log_warning("repl_sync_wal requested but storage is not RocksDB", 0);
		return this->_send_result(result_server_error, "not_supported");
	}

	storage_rocksdb* rocksdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (!rocksdb) {
		log_err("failed to cast storage to storage_rocksdb", 0);
		return this->_send_result(result_server_error, "internal_error");
	}
	// restore provenance: an unverified RESTORED copy is not a replication source
	if (rocksdb->is_restored_unverified()) {
		log_warning("repl_sync_wal refused: this copy is an unverified RESTORED copy", 0);
		return this->_send_result(result_server_error, "restored_unverified");
	}

	// CONCURRENT SEED reader: the token must name a live serve (docs/design-concurrent-seed.md §1.2), else the
	// reader stops and its seed fails closed. Checked before anything is counted or written.
	if (this->_seed_token_bad) {
		log_warning("repl_sync_wal refused: malformed seed token", 0);
		return this->_send_result(result_server_error, "seed_token_invalid");
	}
	if (!this->_seed_token.empty() && !rocksdb->seed_attach_known(this->_seed_token)) {
		log_warning("repl_sync_wal refused: the seed token names no live serve", 0);
		rocksdb->seed_attach_note_unknown();
		return this->_send_result(result_server_error, "seed_unknown");
	}

	// EXTERNAL FOLLOWER caps (external-follower-* options): only a peer listed
	// in external-follower-peers is affected, an in-cluster replica never is.
	external_follower_registry& efr = external_follower_registry::instance();
	const string ext_peer = external_follower_registry::peer_address(this->_connection);
	const bool ext = efr.is_external(ext_peer);
	if (ext) {
		if (efr.admit(ext_peer, time(NULL)) == external_follower_registry::admit_follower_limit) {
			log_warning("repl_sync_wal refused: external follower limit reached (peer=%s)", ext_peer.c_str());
			return this->_send_result(result_server_error, "external_follower_limit");
		}
		// the client's own max_batches / max_bytes cannot exceed the caps
		efr.clamp_wal_request(ext_peer, this->_max_batches, this->_max_response_bytes);
	}

	// Master identity token check. A slave that is following a
	// different lineage (split-brain, restored from backup, synced
	// against a different cluster) must NOT be allowed to consume WAL
	// batches from us — it would silently corrupt its own data.
	// Instead, respond with master_id_mismatch; the slave will fall
	// back to a non-destructive full dump and adopt our token.
	const string server_master_id = rocksdb->get_master_id();
	if (!this->_client_master_id.empty() && this->_client_master_id != server_master_id) {
		log_notice("master_id mismatch (client=%s server=%s) -> slave must resync",
			this->_client_master_id.c_str(), server_master_id.c_str());
		rocksdb->incr_wal_sync_master_id_mismatch();
		string msg = "master_id_mismatch " + server_master_id;
		return this->_send_result(result_server_error, msg.c_str());
	}

	// Slave-ahead check: if the slave claims a sequence number beyond
	// anything we have produced, it came from a different (or newer)
	// master. Force a full dump rather than silently returning zero
	// updates, which would make the slave believe it is synchronized.
	uint64_t server_latest = rocksdb->get_latest_sequence_number();
	if (this->_retire_s > 0 && server_latest > this->_retire_s) {
		// retiring: this history ends at S. What this node applied after its demotion (a successor's
		// writes, in its own numbering) is not part of it and is neither offered nor counted
		server_latest = this->_retire_s;
	}
	if (this->_lsn > server_latest) {
		log_warning("slave LSN (%llu) ahead of master latest (%llu) -> forcing resync",
			this->_lsn, server_latest);
		rocksdb->incr_wal_sync_lsn_ahead();
		char msg[BUFSIZ];
		snprintf(msg, sizeof(msg), "lsn_ahead %llu", (unsigned long long)server_latest);
		return this->_send_result(result_server_error, msg);
	}

	// HISTORY HANDSHAKE (SAF-10b). The follower's position is expressed in
	// THIS source's sequence space, so the source must say which history it
	// is serving and refuse a follower that belongs to another one. A source
	// that cannot identify its history serves nobody.
	if (ext) {
		efr.note_wal_request(ext_peer, this->_lsn, server_latest, time(NULL));
	}
	const string server_epoch = rocksdb->get_source_epoch();
	const string identity_incarnation = rocksdb->get_incarnation();
	if (server_epoch.empty()) {
		log_warning("repl_sync_wal refused: this node cannot identify its replication history", 0);
		return this->_send_result(result_server_error, "generations_unavailable");
	}
	if (!this->_client_epoch.empty() && this->_client_epoch != server_epoch) {
		log_notice("epoch mismatch (client=%s server=%s) -> the follower must rebuild",
			this->_client_epoch.c_str(), server_epoch.c_str());
		string msg = "epoch_mismatch " + server_epoch;
		return this->_send_result(result_server_error, msg.c_str());
	}
	{
		// Sent before any batch so the follower can bind what follows to a
		// history, and carries this source's current position so the
		// follower can report its lag with the time it was observed.
		// The 3rd and 4th tokens name this physical copy (its incarnation
		// advances whenever the copy is replaced) and its lineage, so the WAL
		// archive can bind its segments to ONE copy's sequence space with the
		// whole identity in one line. Older clients ignore them. The identity
		// is read again after the slice (below): a slice during which any of
		// it changed ends in an error instead of END.
		char line[BUFSIZ];
		snprintf(line, sizeof(line), "EPOCH %s %llu %s %s%s", server_epoch.c_str(),
			(unsigned long long)server_latest, identity_incarnation.empty() ? "-" : identity_incarnation.c_str(),
			server_master_id.empty() ? "-" : server_master_id.c_str(), line_delimiter);
		// a reply whose EPOCH line did not go out is incomplete: it must
		// not reach the END below and count (release a seed's attach pin)
		if (this->_connection->write(line, strlen(line)) < 0) {
			return -1;
		}
	}

	// Get updates since requested LSN. The slice is always bounded: a client
	// that asks for none (a receiver older than the bounded catch-up) or for
	// more than the server's cap gets the cap, and the MORE line below tells
	// it to ask again from where it got to. Older receivers already loop on
	// progress, so they converge in more rounds; nothing builds the whole
	// backlog in this process.
	this->_max_response_bytes = clamp_slice_bytes(this->_max_response_bytes);
	vector<pair<uint64_t, rocksdb::WriteBatch>> updates;
	bool more = false;
	// The requested LSN is the client's APPLIED position (follower and
	// catch-up both send get_repl_last_lsn()), so the batch holding it is
	// not sent again. A client already at our latest position has nothing to
	// fetch: answer it without opening a WAL iterator, which reads the live
	// WAL file from its start on every call (an idle follower polls every
	// 200 ms; 41558374022: master write ACK p99 20-30 ms while it did).
	int result = 0;
	if (this->_lsn < server_latest) {
		result = rocksdb->get_updates_since(this->_lsn, updates,
			this->_max_batches, this->_max_response_bytes, &more, this->_lsn, kMaxWireBatchBytes, NULL, true);
	}

	// retiring: not a batch past S goes on the wire, and the slice reaches S when a batch past it exists
	bool beyond_s = false;
	const bool truncated_by_bounds = more;
	if (this->_retire_s > 0) {
		while (!updates.empty() && updates.back().first > this->_retire_s) {
			updates.pop_back();
			beyond_s = true;
		}
		if (beyond_s) {
			more = false;
		}
	}

	if (result == storage_rocksdb::ERR_BATCH_TOO_LARGE) {
		// A single batch over the receiver's own wire limit: refused by the
		// reader before it was kept (so nothing of it is buffered here), and
		// answered before any batch is written. The receiver treats it as a
		// failed slice and its rebuild falls back to the key-by-key copy. A
		// batch below the wire limit is served whole, whatever
		// rocksdb_wal_max_batch_bytes says: refusing a batch the master itself
		// accepted would turn every large value into a full rebuild.
		log_warning("WAL batch from LSN %llu exceeds the wire limit %zu -> batch_too_large",
			(unsigned long long)this->_lsn, kMaxWireBatchBytes);
		rocksdb->incr_wal_sync_other_error();
		return this->_send_result(result_server_error, "batch_too_large");
	}
	if (result == storage_rocksdb::ERR_LSN_PURGED) {
		log_notice("LSN %llu purged from WAL, slave needs full sync", this->_lsn);
		rocksdb->incr_wal_sync_lsn_purged();
		if (ext) efr.note_lsn_purged(ext_peer);
		return this->_send_result(result_server_error, "lsn_purged");
	}
	// RocksDB does not always report a purged position as NotFound: when the
	// WAL file holding the requested sequence is gone, GetUpdatesSince can
	// start at the oldest file that is still there. The history between the
	// requested position and that first batch has been purged all the same,
	// so say so — a slave that applied the gap would silently lose it, and
	// one that refuses it (as ours does) would retry forever.
	if (result == 0 && !updates.empty() && this->_lsn > 0 && updates.front().first > this->_lsn + 1) {
		log_notice("LSN %llu is no longer served: the oldest WAL batch available is %llu -> lsn_purged (slave needs a rebuild)",
			(unsigned long long)this->_lsn, (unsigned long long)updates.front().first);
		rocksdb->incr_wal_sync_lsn_purged();
		if (ext) efr.note_lsn_purged(ext_peer);
		return this->_send_result(result_server_error, "lsn_purged");
	}

	if (result < 0) {
		log_err("get_updates_since failed for LSN %llu", this->_lsn);
		rocksdb->incr_wal_sync_other_error();
		return this->_send_result(result_server_error, "wal_read_error");
	}

	{
		uint64_t first_seq = updates.empty() ? 0 : updates.front().first;
		uint64_t last_seq  = updates.empty() ? 0 : updates.back().first;
		log_info("streaming %zu WAL updates from LSN %llu (range %llu..%llu, server_latest=%llu, master_id=%s)",
			updates.size(), (unsigned long long)this->_lsn,
			(unsigned long long)first_seq, (unsigned long long)last_seq,
			(unsigned long long)server_latest,
			server_master_id.c_str());
	}

	// Optional throttling for the WAL streaming path. A zero bwlimit
	// means "no rate cap"; a zero interval means "no per-batch
	// sleep". The bwlimiter is local so the config is scoped to this
	// single WAL sync and never leaks into other paths.
	bwlimitter throttler;
	if (this->_bwlimit_kbps > 0) {
		throttler.set_bwlimit(static_cast<uint64_t>(this->_bwlimit_kbps));
	}

	// Stream updates to client
	for (size_t i = 0; i < updates.size(); i++) {
		uint64_t seq = updates[i].first;
		rocksdb::WriteBatch& batch = updates[i].second;
		const string& batch_data = batch.Data();

		// Do not put a structurally corrupt batch on the wire: it would
		// CRC-match in transit and poison the slave at Write(). A bad read
		// of our own WAL aborts the sync; the slave falls back to full dump.
		if (!storage_rocksdb::validate_batch_rep(batch)) {
			log_err("WAL batch at LSN %llu failed structural validation at read time -> aborting sync serve (slave falls back to full dump)",
				(unsigned long long)seq);
			rocksdb->incr_wal_sync_other_error();
			return this->_send_result(result_server_error, "wal_read_error");
		}

		// Send LSN marker
		char lsn_line[BUFSIZ];
		snprintf(lsn_line, sizeof(lsn_line), "LSN %llu%s", (unsigned long long)seq, line_delimiter);
		if (this->_connection->write(lsn_line, strlen(lsn_line)) < 0) {
			return -1;
		}

		// Stream entries from WriteBatch
		// We need to iterate through the batch and send each key-value pair
		// For now, we'll send the raw batch data
		// TODO: Implement proper batch iteration and send as memcached protocol
		//
		// CRC-32 of the raw batch bytes rides as a 3rd token (older slaves
		// parse size and ignore the rest of the line). The receiver MUST be
		// able to reject a corrupt batch BEFORE handing it to Write():
		// RocksDB appends a batch to the local WAL before validating it in
		// the memtable insert, so an unchecked corrupt batch poisons the
		// receiver's own WAL even when the write is rejected (observed live
		// on wg-dev: two slaves latched Corruption at different LSNs from
		// the same source range = transport, not source, corruption).
		uint32_t batch_crc = util::crc32(0, reinterpret_cast<const uint8_t*>(batch_data.data()), batch_data.size());
		char batch_line[BUFSIZ];
		snprintf(batch_line, sizeof(batch_line), "BATCH %zu %u%s", batch_data.size(), batch_crc, line_delimiter);
		// a failed write ends this serve: the slice is incomplete, so the seed attach pin below must stay
		if (this->_connection->write(batch_line, strlen(batch_line)) < 0
				|| this->_connection->write(batch_data.data(), batch_data.size()) < 0
				|| this->_connection->write(line_delimiter, strlen(line_delimiter)) < 0) {
			return -1;
		}

		// Throttling: sleep according to the configured bandwidth
		// cap for the bytes we just sent, then apply any additional
		// per-batch interval. Skipped entirely for the common case
		// of both being zero.
		if (this->_bwlimit_kbps > 0) {
			long elapsed_usec = throttler.sleep_for_bwlimit(
				batch_data.size() + strlen(lsn_line) + strlen(batch_line) + strlen(line_delimiter));
			if (this->_interval_usec > 0 && this->_interval_usec > elapsed_usec) {
				usleep(this->_interval_usec - elapsed_usec);
			}
		} else if (this->_interval_usec > 0) {
			usleep(this->_interval_usec);
		}
	}

	// Each identity value only moves forward (minted, never reused), so a
	// slice whose before and after reads agree was served by one copy of one
	// history in one lineage.
	if (rocksdb->get_source_epoch() != server_epoch
			|| rocksdb->get_incarnation() != identity_incarnation
			|| rocksdb->get_master_id() != server_master_id) {
		log_notice("repl_sync_wal: this copy's identity changed while the slice was read -> identity_changed", 0);
		return this->_send_result(result_server_error, "identity_changed");
	}

	if (this->_retire_s > 0) {
		const wal_standby::dial::tail_slice t = wal_standby::dial::judge_tail_slice(this->_retire_s, this->_lsn, beyond_s, truncated_by_bounds);
		if (t.covers_s) {
			// everything up to S is in this reply (or the follower already has it): S is final
			const string line = wal_standby::dial::format_tail_end(this->_retire_s) + line_delimiter;
			if (this->_connection->write(line.c_str(), line.size()) < 0) {
				return -1;
			}
			this->_tail_end_sent = true;
			more = false;
		}
	}
	if (more) {
		// Say so explicitly instead of letting the follower infer from a full
		// slice: the follower asks again immediately rather than sleeping.
		static const char* const more_line = "MORE";
		char line[BUFSIZ];
		snprintf(line, sizeof(line), "%s%s", more_line, line_delimiter);
		if (this->_connection->write(line, strlen(line)) < 0) {
			return -1;
		}
	}
	const int sent = this->_send_result(result_end);
	// count and release only when every write of the reply and the END went out: a slice cut
	// short keeps the pin, and the reader's retry from the same cp_seq releases it (once)
	if (sent >= 0 && !this->_seed_token.empty()) {
		// a success slice for the token: counts the reader and, when it starts at cp_seq, ends the attach pin (once)
		uint64_t bytes = 0;
		for (size_t i = 0; i < updates.size(); i++) {
			bytes += updates[i].second.Data().size();
		}
		if (rocksdb->seed_attach_served(this->_seed_token, this->_lsn, updates.size(), bytes)) {
			log_notice("seed attach: the reader was served its first slice from %llu; the attach pin is released", (unsigned long long)this->_lsn);
		}
	}
	return sent;
#else
	log_warning("repl_sync_wal requested but RocksDB not compiled in", 0);
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

int op_repl_sync_wal::run_client_reconstruct(uint64_t lsn, const string& master_id, const string& expected_epoch) {
	this->_client_epoch = expected_epoch;
	this->_follow_mode = false;
	// one bounded slice per request: the source never holds the whole backlog
	// (the caller loops while get_more_available() / until its target)
	this->_max_response_bytes = kCatchUpSliceBytes;
	this->_server_epoch.clear();
	return this->run_client(lsn, master_id);
}

int op_repl_sync_wal::_run_client(uint64_t lsn, const string& master_id) {
	char request[BUFSIZ];
	const char* id = master_id.empty() ? "-" : master_id.c_str();
	if (this->_max_batches > 0 || this->_max_response_bytes > 0 || !this->_client_epoch.empty()) {
		snprintf(request, sizeof(request), "repl_sync_wal %llu %s %s %llu %llu",
			(unsigned long long)lsn, id,
			this->_client_epoch.empty() ? "-" : this->_client_epoch.c_str(),
			(unsigned long long)this->_max_batches,
			(unsigned long long)this->_max_response_bytes);
	} else {
		snprintf(request, sizeof(request), "repl_sync_wal %llu %s",
			(unsigned long long)lsn, id);
	}
	return this->_send_request(request);
}

/**
 *	FOLLOW MODE (SAF-10b stage 3b).
 *
 *	Asks for a bounded slice of the stream and applies it through the COMMON
 *	APPLY RULE — never verbatim — so a change that also arrived by forwarding
 *	is skipped instead of overwriting the newer copy of itself. The caller
 *	loops while more is available and reconnects on its own schedule; a lost
 *	connection is not a rebuild (design §5.4).
 */
int op_repl_sync_wal::run_client_follow(uint64_t lsn, const string& master_id,
		const string& expected_epoch, const string& incarnation,
		uint64_t max_batches, uint64_t max_response_bytes) {
	this->_client_epoch = expected_epoch;
	this->_incarnation = incarnation;
	this->_follow_mode = true;
	this->_max_batches = max_batches;
	this->_max_response_bytes = max_response_bytes;
	this->_applied = 0;
	this->_skipped = 0;
	this->_more_available = false;
	this->_server_epoch.clear();
	this->_follow_from_lsn = lsn;
	this->_strict_first = true;
	this->_strict_next = 0;
	this->_epoch_line_seen = false;
	this->_server_incarnation.clear();
	this->_server_line_master_id.clear();
	this->_wire_fault.clear();
	this->_tail_end_s = 0;
	if (this->_run_client(lsn, master_id) < 0) {
		// the request never went out: that is the connection, not a server answer
		// (the initial result, client_server_error, must not be read as one)
		if (this->_follow_strict) this->_client_result = client_transport_error;
		return -1;
	}
	return this->_parse_text_client_parameters();
}

/**
 *	Reads one response and applies it in groups: consecutive batches that have
 *	passed their CRC are handed to storage_rocksdb::apply_wal_batches() in one
 *	call (one exclusive window, one commit), up to kApplyGroupBatches batches
 *	or kApplyGroupBytes bytes. Whatever was verified before the stream ended —
 *	cleanly or not — is applied before this returns, as it was when each batch
 *	was applied on arrival, so a broken connection loses no progress.
 */
int op_repl_sync_wal::_parse_text_client_parameters() {
#ifdef HAVE_LIBROCKSDB
	this->_pending.clear();
	this->_pending_bytes = 0;
	const int r = this->_parse_text_client_stream();
	if (!this->_pending.empty()) {
		// Only reached on a failed stream (a clean END flushes first): keep the
		// verified progress, keep the failure that ended the stream.
		const client_result keep = this->_client_result;
		(void)this->_flush_pending();
		this->_client_result = keep;
	}
	return r;
#else
	return this->_parse_text_client_stream();
#endif
}

// defined in every build: run_client_reconstruct uses kCatchUpSliceBytes without RocksDB too
const uint64_t op_repl_sync_wal::kServerMaxSliceBytes;
const uint64_t op_repl_sync_wal::kCatchUpSliceBytes = 64ULL * 1024 * 1024;

#ifdef HAVE_LIBROCKSDB
static volatile uint64_t g_server_max_slice_bytes = 0;	// 0 = kServerMaxSliceBytes

void op_repl_sync_wal::set_server_max_slice_bytes_for_test(uint64_t bytes) {
	g_server_max_slice_bytes = bytes;
}

uint64_t op_repl_sync_wal::clamp_slice_bytes(uint64_t requested) {
	const uint64_t cap = g_server_max_slice_bytes != 0 ? g_server_max_slice_bytes : kServerMaxSliceBytes;
	return (requested == 0 || requested > cap) ? cap : requested;
}

const size_t op_repl_sync_wal::kApplyGroupBatches = 128;
const size_t op_repl_sync_wal::kApplyGroupBytes = 1024 * 1024;

/**
 *	Applies the verified batches collected so far (follow mode) through the
 *	common apply rule. 0 on success; -1 with _client_result set otherwise.
 */
int op_repl_sync_wal::_flush_pending() {
	storage_rocksdb* rocksdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (this->_pending.empty()) {
		return 0;
	}
	if (rocksdb == NULL) {
		this->_pending.clear();
		this->_pending_bytes = 0;
		this->_client_result = client_server_error;
		return -1;
	}
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal = storage_rocksdb::apply_applied;
	const uint64_t first_lsn = this->_pending.front().first;
	const int result = rocksdb->apply_wal_batches(this->_server_epoch, this->_incarnation,
		this->_pending, applied, skipped, refusal, this->_follow_generation);
	this->_pending.clear();
	this->_pending_bytes = 0;
	this->_applied += applied;
	this->_skipped += skipped;
	if (result < 0) {
		if (refusal == storage_rocksdb::apply_refused_paused) {
			// a sealed handover record fixes this copy's cursor: not a failure
			log_notice("follow group at LSN %llu dropped: a sealed handover holds the cursor", (unsigned long long)first_lsn);
			this->_client_result = client_apply_error;
			return -1;
		}
		if (refusal == storage_rocksdb::apply_refused_stale_follower) {
			// a follower of a history this copy has left (stopped, or the
			// history continued): its late group is dropped, nothing about
			// the copy is wrong
			log_notice("follow group at LSN %llu dropped: the follower is stale (stopped, or its history was continued)", (unsigned long long)first_lsn);
			this->_client_result = client_apply_error;
			return -1;
		}
		log_err("follow apply refused at LSN %llu (outcome=%d)", (unsigned long long)first_lsn, static_cast<int>(refusal));
		// A gap is history loss, not a transient apply failure: the
		// follower must declare needs_rebuild (lsn_purged), never retry.
		this->_client_result = (refusal == storage_rocksdb::apply_refused_session
			|| refusal == storage_rocksdb::apply_refused_incarnation)
			? client_epoch_mismatch
			: (refusal == storage_rocksdb::apply_refused_gap ? client_lsn_purged : client_apply_error);
		if (refusal == storage_rocksdb::apply_refused_gap) {
			rocksdb->incr_wal_sync_lsn_purged();
		}
		rocksdb->incr_wal_sync_apply_failure();
		return -1;
	}
	return 0;
}
#endif

/**
 *	A reply that cannot be proven. In strict follow the result is
 *	client_wire_fault and `fault` says why; otherwise the result is the one
 *	these sites always set (client_protocol_error).
 */
int op_repl_sync_wal::_fail_wire(const char* fault) {
	this->_wire_fault = fault;
	this->_client_result = this->_follow_strict ? client_wire_fault : client_protocol_error;
	return -1;
}

int op_repl_sync_wal::_parse_text_client_stream() {
#ifdef HAVE_LIBROCKSDB
	if (this->_storage->get_type() != storage::type_rocksdb) {
		log_err("slave storage is not RocksDB, cannot apply WAL", 0);
		this->_client_result = client_not_supported;
		return -1;
	}

	storage_rocksdb* rocksdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (!rocksdb) {
		log_err("failed to cast storage to storage_rocksdb", 0);
		this->_client_result = client_server_error;
		return -1;
	}

	// Read response lines
	for (;;) {
		char* p;
		if (this->_connection->readline(&p) < 0) {
			log_err("connection error while reading WAL stream", 0);
			this->_client_result = this->_follow_strict ? client_transport_error : client_protocol_error;
			return -1;
		}

		// Check for end or error
		if (strcmp(p, "END\n") == 0) {
			delete[] p;
			break;
		}

		if (strncmp(p, "SERVER_ERROR", 12) == 0) {
			// Classify the reason so the caller can decide whether to
			// fall back to a full dump and, if so, whether to adopt a
			// new master identity. Counters are incremented on the
			// slave side as well so operators can see the failure from
			// either end of the connection via `stats`.
			const char* body = p + 12;
			while (*body == ' ') body++;
			if (strncmp(body, "master_id_mismatch", 18) == 0) {
				const char* id = body + 18;
				while (*id == ' ') id++;
				// strip trailing \r\n
				string server_id = id;
				while (!server_id.empty() &&
					(server_id[server_id.size() - 1] == '\n' ||
					 server_id[server_id.size() - 1] == '\r')) {
					server_id.erase(server_id.size() - 1);
				}
				this->_server_master_id = server_id;
				if (rocksdb->continuation_left_master_id(server_id)) {
					// just continued a history, and the master that answers is
					// the one this copy left (an unrelated master_id is never
					// waited for): the new master has not committed it yet,
					// ask again, do not rebuild
					this->_client_result = client_server_error;
					log_notice("master_id mismatch (server reports %s): the new master has not committed the continued history yet -> retry", server_id.c_str());
				} else {
					this->_client_result = client_master_id_mismatch;
					rocksdb->incr_wal_sync_master_id_mismatch();
					log_warning("master_id mismatch (server reports %s)", server_id.c_str());
				}
			} else if (strncmp(body, "lsn_ahead", 9) == 0) {
				this->_client_result = client_lsn_ahead;
				rocksdb->incr_wal_sync_lsn_ahead();
				log_warning("slave LSN ahead of master (%s)", body);
			} else if (strncmp(body, "epoch_mismatch", 14) == 0) {
				// The source is serving a different history: our position is not
				// comparable to its sequence space, so this is a rebuild, not a
				// retry.
				string behind = body + 14;
				while (!behind.empty() && (behind[0] == ' ')) {
					behind.erase(0, 1);
				}
				while (!behind.empty() && (behind[behind.size() - 1] == '\n' || behind[behind.size() - 1] == '\r')) {
					behind.erase(behind.size() - 1);
				}
				if (!behind.empty() && rocksdb->continuation_source_behind(behind)) {
					// the source still serves the epoch this copy just left by
					// a continuation: it has not committed the new one yet
					this->_client_result = client_server_error;
					log_notice("source still serves the history this copy continued from (%s) -> retry", behind.c_str());
				} else {
					this->_client_result = client_epoch_mismatch;
					log_warning("source is serving a different history (%s)", body);
				}
			} else if (strncmp(body, "generations_unavailable", 23) == 0) {
				this->_client_result = client_no_epoch;
				log_warning("source cannot identify its replication history -> refusing to follow it", 0);
			} else if (strncmp(body, "lsn_purged", 10) == 0) {
				this->_client_result = client_lsn_purged;
				rocksdb->incr_wal_sync_lsn_purged();
				log_notice("master reports lsn_purged -> full dump required", 0);
			} else if (strncmp(body, "not_supported", 13) == 0 ||
			           strncmp(body, "not_compiled", 12) == 0) {
				this->_client_result = client_not_supported;
				log_notice("WAL sync not supported by peer", 0);
			} else if (strncmp(body, "batch_too_large", 15) == 0) {
				// The peer had a single WriteBatch that exceeded
				// its rocksdb_wal_max_batch_bytes ceiling. This is
				// classified as a transport failure, not a lineage
				// or data-integrity problem, so the caller still
				// falls back to full dump (which sends key-by-key
				// and is not subject to this limit).
				this->_client_result = this->_follow_strict ? client_unknown_reply : client_server_error;
				if (this->_follow_strict) this->_wire_fault = "batch_too_large";
				rocksdb->incr_wal_sync_other_error();
				log_warning("WAL sync aborted: %s", body);
			} else {
				this->_client_result = this->_follow_strict ? client_unknown_reply : client_server_error;
				if (this->_follow_strict) {
					string detail(body);
					while (!detail.empty() && (detail[detail.size() - 1] == '\n' || detail[detail.size() - 1] == '\r')) {
						detail.erase(detail.size() - 1);
					}
					this->_wire_fault = "server_error " + detail.substr(0, 64);
				}
				rocksdb->incr_wal_sync_other_error();
				log_warning("server error during WAL sync: %s", p);
			}
			delete[] p;
			return -1;
		}

		// Parse LSN line
		char q[BUFSIZ];
		int n = util::next_word(p, q, sizeof(q));
		if (strcmp(q, "EPOCH") == 0) {
			// The history this source is serving, and its current position.
			n += util::next_word(p+n, q, sizeof(q));
			const bool second_epoch_line = this->_epoch_line_seen;
			this->_epoch_line_seen = true;
			this->_server_epoch = q;
			// the successor reports the epoch this copy committed: the
			// continuation exception is over
			rocksdb->continuation_observe_source_epoch(this->_server_epoch);
			n += util::next_digit(p+n, q, sizeof(q));
			if (q[0]) {
				try {
					this->_server_latest_lsn = boost::lexical_cast<uint64_t>(q);
				} catch (boost::bad_lexical_cast&) {
					this->_server_latest_lsn = 0;
				}
			}
			// the 3rd and 4th tokens name the source copy and its lineage
			// ("-" = unknown); old sources do not send them
			string line_incarnation, line_master_id;
			n += util::next_word(p+n, q, sizeof(q));
			line_incarnation = q;
			n += util::next_word(p+n, q, sizeof(q));
			line_master_id = q;
			// next_word stops at a blank or '\n', so a token at the end of the line carries its '\r'
			while (!line_master_id.empty() && (line_master_id[line_master_id.size() - 1] == '\r' || line_master_id[line_master_id.size() - 1] == '\n')) {
				line_master_id.erase(line_master_id.size() - 1);
			}
			while (!line_incarnation.empty() && (line_incarnation[line_incarnation.size() - 1] == '\r' || line_incarnation[line_incarnation.size() - 1] == '\n')) {
				line_incarnation.erase(line_incarnation.size() - 1);
			}
			this->_server_incarnation = line_incarnation;
			this->_server_line_master_id = line_master_id;
			delete[] p;
			if (this->_follow_strict) {
				if (second_epoch_line) {
					return this->_fail_wire("duplicate_epoch_line");
				}
				if (this->_server_epoch.empty() || line_incarnation.empty() || line_incarnation == "-"
						|| line_master_id.empty() || line_master_id == "-") {
					return this->_fail_wire("epoch_line_incomplete");
				}
				if ((!this->_expect_source_incarnation.empty() && line_incarnation != this->_expect_source_incarnation)
						|| (!this->_expect_source_master_id.empty() && line_master_id != this->_expect_source_master_id)) {
					log_warning("the source copy is not the one followed (incarnation %s, master_id %s): refusing to apply anything",
						line_incarnation.c_str(), line_master_id.c_str());
					this->_client_result = client_source_changed;
					return -1;
				}
			}
			continue;
		}
		if (strcmp(q, "MORE") == 0) {
			this->_more_available = true;
			delete[] p;
			continue;
		}
		if (strcmp(q, "TAIL_END") == 0) {
			// a retiring source's last word: the position its history ends at (once, after every batch)
			uint64_t tail_s = 0;
			const bool ok = wal_standby::dial::parse_tail_end(string(p), tail_s);
			delete[] p;
			if (!ok) {
				return this->_fail_wire("tail_end_malformed");
			}
			if (this->_tail_end_s != 0) {
				return this->_fail_wire("duplicate_tail_end");
			}
			this->_tail_end_s = tail_s;
			continue;
		}
		if (strcmp(q, "LSN") == 0) {
			if (this->_tail_end_s != 0) {
				delete[] p;
				return this->_fail_wire("batch_after_tail_end");
			}
			n += util::next_digit(p+n, q, sizeof(q));
			// D3: a malformed or overflowing number is a protocol error, never
			// an exception out of the follower thread.
			uint64_t lsn = 0;
			try {
				if (q[0] == '\0') throw boost::bad_lexical_cast();
				lsn = boost::lexical_cast<uint64_t>(q);
			} catch (boost::bad_lexical_cast&) {
				log_err("malformed LSN line [%s] -> protocol error, nothing applied", p);
				delete[] p;
				return this->_fail_wire("malformed_lsn");
			}
			log_debug("received LSN %llu", lsn);

			delete[] p;

			// D2: in FOLLOW mode a source that did not identify its history
			// (no EPOCH line before the first batch) is refused: no data and
			// no cursor change. The verbatim apply is for reconstruction only.
			if ((this->_follow_mode || !this->_client_epoch.empty()) && this->_server_epoch.empty()) {
				log_err("%s reply carries a batch (LSN %llu) but no EPOCH line -> refusing to apply anything", this->_follow_mode ? "follow" : "catch-up", (unsigned long long)lsn);
				this->_client_result = client_no_epoch;
				return -1;
			}
			// R3-D: a catch-up bound to a history applies only that history
			if (!this->_client_epoch.empty() && this->_server_epoch != this->_client_epoch) {
				log_err("catch-up reply is history %s, not this copy's %s -> refusing to apply anything", this->_server_epoch.c_str(), this->_client_epoch.c_str());
				this->_client_result = client_no_epoch;
				return -1;
			}

			// Read BATCH line
			if (this->_connection->readline(&p) < 0) {
				log_err("connection error while reading BATCH line", 0);
				if (this->_follow_strict) this->_client_result = client_transport_error;
				return -1;
			}

			n = util::next_word(p, q, sizeof(q));
			if (strcmp(q, "BATCH") != 0) {
				log_err("expected BATCH, got %s", q);
				delete[] p;
				if (this->_follow_strict) {
					return this->_fail_wire("expected_batch_line");
				}
				return -1;
			}

			n += util::next_digit(p+n, q, sizeof(q));
			// D3: parse guarded; sizes outside [WriteBatch header, 1 GiB] are
			// refused before any allocation (readsize() takes an int).
			size_t batch_size = 0;
			try {
				if (q[0] == '\0') throw boost::bad_lexical_cast();
				batch_size = boost::lexical_cast<size_t>(q);
			} catch (boost::bad_lexical_cast&) {
				log_err("malformed BATCH size [%s] -> protocol error, nothing applied", q);
				delete[] p;
				return this->_fail_wire("malformed_batch_size");
			}
			if (batch_size < kMinWireBatchBytes || batch_size > kMaxWireBatchBytes) {
				log_err("BATCH size %zu outside [%zu, %zu] -> protocol error, nothing applied",
					batch_size, kMinWireBatchBytes, kMaxWireBatchBytes);
				delete[] p;
				return this->_fail_wire("batch_size_out_of_range");
			}

			// Optional CRC-32 (3rd token; absent from older masters -> no
			// verification, same compat scheme as the snapshot FILE header).
			bool has_crc = false;
			uint32_t want_crc = 0;
			util::next_word(p+n, q, sizeof(q));
			if (q[0] != '\0') {
				try {
					want_crc = boost::lexical_cast<uint32_t>(q);
					has_crc = true;
				} catch (...) {
					// unknown extra token: ignore (forward compatibility)
				}
			}
			delete[] p;
			if (this->_follow_strict && !has_crc) {
				// without a CRC the batch cannot be proven
				return this->_fail_wire("crc_missing");
			}

			// Read batch data. MUST be readsize(): raw read() returns
			// whatever the internal buffer happens to hold (a SHORT read)
			// when a readline refill split the batch across a buffer
			// boundary — the old code ignored the returned length and
			// built a WriteBatch from batch_size bytes of a SHORTER
			// allocation (heap overread). That garbage tail is what kept
			// surfacing as "unknown WriteBatch tag" corruption at a
			// different LSN every attempt.
			char* batch_data = NULL;
			if (this->_connection->readsize(static_cast<int>(batch_size), &batch_data) < 0
					|| batch_data == NULL) {
				log_err("failed to read batch data (size=%zu)", batch_size);
				if (batch_data) delete[] batch_data;
				if (this->_follow_strict) this->_client_result = client_transport_error;
				return -1;
			}

			// Read trailing newline
			if (this->_connection->readline(&p) < 0) {
				delete[] batch_data;
				if (this->_follow_strict) this->_client_result = client_transport_error;
				return -1;
			}
			delete[] p;

			// Verify BEFORE constructing/applying the batch. A corrupt
			// batch handed to Write() is appended to the local RocksDB WAL
			// ahead of memtable validation, so even a rejected write can
			// poison this node's storage across a restart. On mismatch:
			// abort the sync with NOTHING written; the caller falls back
			// to the non-destructive full-dump path.
			if (has_crc) {
				uint32_t got_crc = util::crc32(0,
					reinterpret_cast<const uint8_t*>(batch_data), batch_size);
				if (got_crc != want_crc) {
					log_err("WAL sync batch CRC mismatch at LSN %llu (want=%u got=%u size=%zu) -> aborting sync before apply (transport corruption; falling back to full dump)",
						(unsigned long long)lsn, want_crc, got_crc, batch_size);
					delete[] batch_data;
					rocksdb->incr_wal_sync_crc_mismatch();
					return this->_fail_wire("crc_mismatch");
				}
			}

			// Apply batch. In FOLLOW mode this goes through the common apply
			// rule (decoded, ordered per key against what the forwarding path
			// may already have written); the reconstruction path, where the
			// node takes no forwarded writes at all, keeps the verbatim apply
			// it has always used.
			rocksdb::WriteBatch batch(string(batch_data, batch_size));
			delete[] batch_data;

			if (this->_follow_strict) {
				// the batch must continue the position it was asked from (the
				// first one) or the batch before it (the others), exactly
				const uint32_t count = batch.Count();
				const wal_standby::seq_verdict sv = wal_standby::check_batch_sequence(
					this->_follow_from_lsn, this->_strict_first, this->_strict_next, lsn, count);
				if (sv != wal_standby::seq_ok) {
					log_err("WAL batch at LSN %llu (%u changes) is %s: it does not continue %llu -> refusing it and the rest of the reply",
						(unsigned long long)lsn, count, wal_standby::seq_verdict_name(sv),
						(unsigned long long)(this->_strict_first ? this->_follow_from_lsn : this->_strict_next - 1));
					return this->_fail_wire(wal_standby::seq_verdict_name(sv));
				}
				if (count > 0) {
					this->_strict_first = false;
					this->_strict_next = lsn + count;
				}
			}

			int result = 0;
			if (!this->_server_epoch.empty()) {
				this->_pending.push_back(std::make_pair(lsn, batch));
				this->_pending_bytes += batch_size;
				if (this->_pending.size() >= this->_group_batches || this->_pending_bytes >= this->_group_bytes) {
					if (this->_flush_pending() < 0) {
						return -1;
					}
				}
			} else {
				result = rocksdb->apply_batch_with_lsn(batch, lsn);
			}
			if (result < 0) {
				log_err("failed to apply batch for LSN %llu", lsn);
				this->_client_result = client_apply_error;
				rocksdb->incr_wal_sync_apply_failure();
				return -1;
			}

			log_debug("applied batch for LSN %llu (batch_size=%zu)", lsn, batch_size);
		} else {
			log_warning("unexpected line in WAL stream: %s", p);
			delete[] p;
			if (this->_follow_strict) {
				this->_wire_fault = "unexpected_line";
				this->_client_result = client_unknown_reply;
				return -1;
			}
		}
	}

	if (this->_flush_pending() < 0) {
		return -1;
	}
	if (!this->_server_epoch.empty()) {
		// follow mode: the position has moved (or not) — finish the tombstone
		// sweep the groups' bounded windows left, whether or not a group
		// applied a change (T9)
		const uint64_t dropped = rocksdb->collect_tombstones_until_swept();
		if (dropped > 0) {
			log_debug("dropped %llu tombstone(s) the applied position has passed (after the response)", (unsigned long long)dropped);
		}
	}
	// one per response, several per second per partition on a follower that keeps up: debug, not notice
	// (the position and the master are in the follower's own status: STANDBY_STATUS, repl_applied_lsn)
	log_debug("WAL sync completed successfully (last_applied_lsn=%llu, master_id=%s)",
		(unsigned long long)rocksdb->get_repl_last_lsn(),
		rocksdb->get_master_id().c_str());
	this->_client_result = client_success;
	rocksdb->incr_wal_sync_success();
	return 0;
#else
	log_err("RocksDB not compiled in, cannot apply WAL", 0);
	this->_client_result = client_not_supported;
	return -1;
#endif
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

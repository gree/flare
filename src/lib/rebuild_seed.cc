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
#include "rebuild_seed.h"

#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>

#include <boost/lexical_cast.hpp>

#include "copy_switch_fs.h"
#include "logger.h"
#include "storage_rocksdb.h"

namespace gree {
namespace flare {

namespace {
uint64_t mono_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + static_cast<uint64_t>(ts.tv_nsec / 1000000);
}
}

rebuild_seed::rebuild_seed(const params& p): _p(p), _concurrent(false), _same_device(true), _total_bytes(0), _received(0),
		_cp_seq(0), _behind_since_ms(0) {
	if (!this->_p.probe) {
		this->_p.probe = [](const string& path) { return seed_spool::probe_space(path); };
	}
}

rebuild_seed::~rebuild_seed() {
	this->end();
}

void rebuild_seed::attach(op_repl_snapshot* sp, shared_connection snapshot_conn) {
	if (!this->_p.offer) {
		log_notice("seed: seed-concurrent-wal = off: the serial rebuild", 0);
		return;
	}
	if (this->_p.memory != NULL && !this->_p.memory->seed_offer_allowed(this->_p.master_id, this->_p.epoch)) {
		log_notice("seed: this source had no room for a concurrent seed (busy space): no seed token, the serial rebuild", 0);
		return;
	}
	this->_token = seed_spool::make_token();
	this->_kick.reset(new seed_spool::socket_kick(snapshot_conn));
	sp->set_seed_offer(this->_token);
	sp->set_header_hook([this](const op_repl_snapshot::seed_header& h, string& why) -> bool { return this->on_header(h, why); });
	// the precheck of space before the first byte (§2.4 rule 1): the first slices have measured the WAL rate
	sp->set_first_file_hook([this](string& why) -> bool { return this->on_first_file(why); });
	sp->set_progress([this](uint64_t got, uint64_t) { this->on_progress(got); });
}

bool rebuild_seed::on_header(const op_repl_snapshot::seed_header& h, string& why) {
	if (!h.has_seed) {
		log_notice("seed: the master has no concurrent WAL: the serial rebuild", 0);
		return true;
	}
	if (h.master_id != this->_p.master_id) {
		why = seed_spool::kReasonSourceChanged;
		this->_refused = why;
		return false;
	}
	this->_total_bytes = h.total_bytes;
	this->_cp_seq = h.cp_seq;
	wal_archive::identity id;
	id.epoch = this->_p.epoch;
	id.master_id = this->_p.master_id;		// the incarnation is pinned from the first slice (probe_position does not return it)
	seed_spool::config cfg;
	cfg.dir = this->_p.spool_dir;
	cfg.token = h.token;
	cfg.cp_seq = h.cp_seq;
	cfg.id = id;
	cfg.max_lag_ms = this->_p.max_lag_ms;
	cfg.max_bps = this->_p.max_bps;
	cfg.poll_ms = 200;
	// a seam for the E2E (inert unless the variable is set): the spool's fsync is slowed by the number of
	// milliseconds in the file (design §9.2)
	const char* slow = getenv("FLARE_TEST_SEED_SPOOL_SLOW_FILE");
	if (slow != NULL && *slow != '\0') {
		const string file = slow;
		cfg.before_flush = [file]() {
			FILE* f = fopen(file.c_str(), "r");
			if (f == NULL) {
				return;
			}
			long long ms = 0;
			if (fscanf(f, "%lld", &ms) != 1) {
				ms = 0;
			}
			fclose(f);
			for (long long left = ms; left > 0; left -= 100) {
				usleep(static_cast<useconds_t>(std::min<long long>(left, 100)) * 1000);
			}
		};
	}
	const seed_spool::space_info si = this->_p.probe(this->_p.base_dir);
	uint64_t cap = this->_p.cap_bytes;
	if (si.ram_backed) {
		cap = seed_spool::auto_cap_ram(si.mem_available, cap, si.cgroup_room);
	} else if (cap == 0) {
		cap = seed_spool::auto_cap_disk(si.free_bytes, h.total_bytes, this->_p.floor_bytes, si.device_bytes);
	}
	if (cap == 0) {
		this->_serial("no room for the WAL spool beside the snapshot (" + (si.unreadable.empty() ? string("free ")
			+ boost::lexical_cast<string>(si.free_bytes) : si.unreadable) + ")");
		return true;
	}
	cfg.cap_bytes = cap;
	const uint64_t floor = this->_p.floor_bytes;
	cfg.reserve = [this, floor]() -> uint64_t {
		const uint64_t got = __atomic_load_n(&this->_received, __ATOMIC_SEQ_CST);
		return floor + (this->_total_bytes > got ? this->_total_bytes - got : 0);
	};
	this->_spool.reset(new seed_spool::seed_wal_spool(cfg, this->_p.factory));
	if (this->_spool->start() < 0) {
		this->_serial("the WAL reader cannot start: " + this->_spool->reason());
		return true;
	}
	this->_concurrent = true;
	if (this->_kick && this->_kick->valid()) {
		seed_spool::seed_wal_spool* spool = this->_spool.get();
		std::shared_ptr<seed_spool::socket_kick> k = this->_kick;
		this->_watch.reset(new seed_spool::reader_watch([spool]() { return seed_spool::reader_ends_transfer(*spool); }, [k]() { k->fire(); }));
		if (!this->_watch->start()) {
			this->_watch.reset();
		}
	}
	log_notice("seed: the master serves the concurrent WAL (checkpoint %llu, %llu bytes): the reader starts, spool %s, cap %llu",
		(unsigned long long)h.cp_seq, (unsigned long long)h.total_bytes, this->_p.spool_dir.c_str(), (unsigned long long)cap);
	this->_publish();
	return true;
}

bool rebuild_seed::on_first_file(string&) {
	if (!this->_concurrent) {
		return true;
	}
	const seed_spool::spool_stats st = this->_spool->snapshot();
	const double rate = this->_p.snapshot_bytes_per_second > 0 ? this->_p.snapshot_bytes_per_second : 50.0 * 1048576.0;
	const uint64_t spool_min = seed_spool::spool_min_bytes(st.wal_bytes_per_second, static_cast<double>(this->_total_bytes) / rate);
	string w;
	// the spool and the snapshot files share the data dir's filesystem: both must fit
	if (!seed_spool::precheck_ok(this->_p.probe(this->_p.base_dir), this->_total_bytes, spool_min, this->_p.floor_bytes, &w)) {
		// a reader that has already failed for another reason keeps its failure: the attempt ends with it
		if (!seed_spool::reader_ends_transfer(*this->_spool)) {
			this->_serial("no room: " + (w.empty() ? string("the files and the WAL spool do not fit") : w));
		}
	}
	return true;
}

// The concurrent seed is not used: the reader and its spool go, the transfer goes on and the rebuild is the serial one
// (catch-up from the checkpoint's sequence). Not a failure of the seed, so it is logged and not counted as aborted.
void rebuild_seed::_serial(const string& why) {
	log_notice("seed: %s: back to the serial rebuild", why.c_str());
	this->_stop_watch();
	if (this->_spool) {
		this->_spool->stop();
		this->_spool.reset();
	}
	if (!this->_p.spool_dir.empty() && copy_fs::dir_exists(this->_p.spool_dir)) {
		copy_fs::remove_tree_path(this->_p.spool_dir);
	}
	if (this->_concurrent && this->_p.publish) {
		this->_p.publish(false, 0, 0);
	}
	this->_concurrent = false;
}

void rebuild_seed::on_progress(uint64_t got) {
	__atomic_store_n(&this->_received, got, __ATOMIC_SEQ_CST);
	this->_publish();
}

bool rebuild_seed::reader_failed(string& reason) const {
	if (this->_spool && seed_spool::reader_ends_transfer(*this->_spool)) {
		reason = this->_spool->reason();
		return true;
	}
	if (!this->_refused.empty()) {
		reason = this->_refused;
		return true;
	}
	return false;
}

bool rebuild_seed::checkpoint_matches(const string& staged_epoch, const string& staged_master_id) const {
	return !this->_spool || this->_spool->checkpoint_matches(staged_epoch, staged_master_id);
}

// joins the watcher, then closes the duplicate: the receiver's close is then the socket's last
void rebuild_seed::_stop_watch() {
	if (this->_watch) {
		this->_watch->stop();
		this->_watch.reset();
	}
	this->_kick.reset();
}

void rebuild_seed::transfer_done(bool busy_space) {
	this->_stop_watch();
	// only an attempt that offered: the refusal answers the token
	if (busy_space && !this->_token.empty() && this->_p.memory != NULL) {
		this->_p.memory->note_seed_space_refusal(this->_p.master_id, this->_p.epoch);
	}
	if (this->_spool && this->_spool->ended_unattached()) {
		this->_serial("the source's serve ended before the WAL reader attached");
	}
}

void rebuild_seed::_publish() {
	if (!this->_p.publish || !this->_spool) {
		return;
	}
	const seed_spool::spool_stats s = this->_spool->snapshot();
	const uint64_t now = mono_ms();
	if (s.caught_up) {
		this->_behind_since_ms = 0;
	} else if (this->_behind_since_ms == 0) {
		this->_behind_since_ms = now;
	}
	this->_p.publish(true, s.spool_bytes + s.mem_bytes, this->_behind_since_ms == 0 ? 0 : (now - this->_behind_since_ms) / 1000);
}

seed_spool::drive_result rebuild_seed::replay(storage_rocksdb* stg, const string& incarnation, std::function<bool()> stop) {
	this->_stop_watch();
	if (!this->_spool) {
		seed_spool::drive_result r;
		r.st = seed_spool::drive_result::failed;
		r.reason = "reader_ended: no reader";
		return r;
	}
	seed_spool::drive_result r = seed_spool::drive_replay(*this->_spool, stg, incarnation, stop,
		[this](const seed_spool::spool_stats&) { this->_publish(); }, 50, this->_p.replay_max_ms);
	// the reader's first request was answered only after the transfer: nothing was spooled, the copy is still the checkpoint
	if (r.st == seed_spool::drive_result::failed && this->_spool->ended_unattached()) {
		this->_serial("the source's serve ended before the WAL reader attached");
		r.st = seed_spool::drive_result::converged;
		r.reason.clear();
	}
	return r;
}

void rebuild_seed::note_aborted(const string& full_reason) {
	if ((!this->_concurrent && this->_refused.empty()) || !this->_aborted.empty()) {
		return;
	}
	string r = full_reason;
	const size_t c = r.find(':');
	if (c != string::npos) {
		r = r.substr(0, c);
	}
	this->_aborted = r;
	if (this->_p.aborted) {
		this->_p.aborted(r);
	}
	log_warning("the concurrent seed ends: %s", full_reason.c_str());
}

void rebuild_seed::end() {
	this->_stop_watch();
	if (this->_spool) {
		this->_spool->stop();
		this->_spool.reset();
	}
	if (!this->_p.spool_dir.empty() && copy_fs::dir_exists(this->_p.spool_dir)) {
		copy_fs::remove_tree_path(this->_p.spool_dir);
	}
	if (this->_concurrent || !this->_refused.empty()) {
		if (this->_p.publish) {
			this->_p.publish(false, 0, 0);
		}
	}
	this->_concurrent = false;
}

}	// namespace flare
}	// namespace gree

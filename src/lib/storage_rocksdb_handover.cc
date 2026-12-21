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
 *  storage_rocksdb_handover.cc
 *
 *  The flared side of the 100 ms master-absent window
 *  (docs/design-handover-window-100ms.md): a leader generation installed per
 *  node (fence_install), a pending history that is OPENED before the fence and
 *  SEALED after it, and the waits a seal needs, done outside the lock the
 *  follower shares.
 *
 *  Lock rules (the step-0 findings, pinned by test_storage_rocksdb.cc):
 *    - the follower applies a WAL group holding _repl_apply_lock exclusively and
 *      then _mutex_wholelock SHARED; every history operation holds
 *      _mutex_wholelock EXCLUSIVELY, so anything that waits for the follower
 *      while holding it stalls the follower (and, through _repl_apply_lock,
 *      every forwarded write) until the deadline;
 *    - therefore seal waits for the cursor with NO lock, and takes the
 *      exclusive lock only to re-check, fix the cursor (pause) and persist;
 *    - nothing here takes _repl_apply_lock or any cluster lock while holding
 *      _mutex_wholelock (lock order _repl_apply_lock -> _mutex_wholelock ->
 *      _mutex_generations / _mutex_master_id), so no cycle with the follower,
 *      the forward queue or the cluster's write section exists.
 */
#include "app.h"
#include "storage_rocksdb.h"
#include "copy_switch_fs.h"
#include <time.h>
#include <pthread.h>
#include <uuid/uuid.h>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <boost/lexical_cast.hpp>

namespace gree {
namespace flare {

void (*storage_rocksdb::_test_hook_seal_after_wait)(storage_rocksdb*) = NULL;
void (*storage_rocksdb::_test_hook_seal_in_lock)(storage_rocksdb*) = NULL;

namespace {
const char* const kFenceGenFile = "FENCE_GEN";

void abs_deadline_after(struct timespec& ts, uint64_t usec) {
	clock_gettime(CLOCK_MONOTONIC, &ts);
	ts.tv_sec += usec / 1000000;
	ts.tv_nsec += (usec % 1000000) * 1000;
	if (ts.tv_nsec >= 1000000000) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000;
	}
}

}	// anonymous namespace

string storage_rocksdb::pod_uid() {
	const char* e = getenv("POD_UID");
	if (e == NULL || e[0] == '\0') {
		e = getenv("FLARE_POD_UID");
	}
	return e == NULL ? string("") : string(e);
}

// {{{ generation of the leader, kept outside the DB
int storage_rocksdb::_fence_gen_load() {
	string content, err;
	const copy_fs::file_status st = copy_fs::read_small_file_status(this->_data_dir + "/" + kFenceGenFile, content, &err);
	uint64_t g = 0;
	bool retired = false;
	if (st == copy_fs::file_present) {
		istringstream in(content);
		string ver, tag;
		in >> ver >> g;
		if (in.fail() || ver != "v1") {
			g = ~static_cast<uint64_t>(0);
			log_err("FENCE_GEN is unreadable [%s]: every generation-carrying operation is refused (fail closed)", content.c_str());
		} else if ((in >> tag) && tag == "retired") {
			retired = true;
		}
	} else if (st == copy_fs::file_error) {
		g = ~static_cast<uint64_t>(0);
		log_err("FENCE_GEN could not be read (%s): every generation-carrying operation is refused (fail closed)", err.c_str());
	}
	this->_fence_gen = g;
	this->_fence_retired = retired;
	this->_fence_activity_ms = wal_pin::now_ms();
	// a sealed record holds the follower across a restart too
	pending_history p;
	if (this->_read_pending_locked(p) == pending_present && p.phase == "sealed" && p.gen != 0) {
		this->_follow_paused = true;
	}
	return 0;
}

int storage_rocksdb::_fence_gen_store(uint64_t g) {
	return copy_fs::write_file_durable(this->_data_dir, kFenceGenFile, "v1 " + boost::lexical_cast<string>(g) + "\n");
}

int storage_rocksdb::_fence_gen_store_retired(uint64_t g) {
	return copy_fs::write_file_durable(this->_data_dir, kFenceGenFile, "v1 " + boost::lexical_cast<string>(g) + " retired\n");
}

uint64_t storage_rocksdb::get_fence_gen() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const uint64_t g = this->_fence_gen;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return g;
}

bool storage_rocksdb::history_gen_retired() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool r = this->_fence_retired;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

void storage_rocksdb::history_note_gen_activity() {
	this->_fence_activity_ms = wal_pin::now_ms();
}

void storage_rocksdb::set_fence_quiet_ms(uint64_t ms) {
	this->_fence_quiet_ms = ms;
}

string storage_rocksdb::history_legacy_gate() {
	this->_wholelock_wrlock_copy_change();
	const string refusal = this->_history_legacy_gate_locked();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return refusal;
}

string storage_rocksdb::_history_legacy_gate_locked() {
	string refusal;
	do {
		if (this->_fence_gen == 0 || this->_fence_retired) {
			break;
		}
		if (this->_fence_gen == ~static_cast<uint64_t>(0)) {
			// FENCE_GEN was unreadable: fail closed, never retired by anyone
			refusal = "refused:gen_required";
			break;
		}
		// a generation is installed. An old-form operation is accepted only when no leader of that
		// generation can still be acting: none of its operations was seen for the quiet time (longer
		// than the operator's lease plus a request in flight), and it left no sealed record.
		const uint64_t now = wal_pin::now_ms();
		const uint64_t last = this->_fence_activity_ms;
		if (now == 0 || now < last || now - last < this->_fence_quiet_ms) {
			refusal = "refused:gen_required";
			break;
		}
		pending_history p;
		const pending_read pr = this->_read_pending_locked(p);
		if (pr == pending_error || (pr == pending_present && p.gen != 0 && p.phase == "sealed")) {
			refusal = "refused:gen_required";
			break;
		}
		if (this->_fence_gen_store_retired(this->_fence_gen) < 0) {
			refusal = "failed:persist";
			break;
		}
		this->_fence_retired = true;
		log_notice("handover window: leader generation %llu retired by an operation without a generation (no leader operation for %llu ms)",
			(unsigned long long)this->_fence_gen, (unsigned long long)(now - last));
	} while (0);
	return refusal;
}

bool storage_rocksdb::history_gen_is(uint64_t g) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool same = g != 0 && g == this->_fence_gen && !this->_fence_retired;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return same;
}
// }}}

// {{{ snapshot / install
void storage_rocksdb::_fill_fence_snapshot_locked(fence_snapshot& snap) {
	snap.stored_gen = this->_fence_gen;
	pending_history p;
	const pending_read pr = this->_read_pending_locked(p);
	if (pr == pending_present) {
		snap.phase = p.phase;
		snap.hid = p.hid;
		snap.role = p.role;
		snap.armed_version = p.armed_version;
		snap.seq = p.seq;
		snap.master_id = p.master_id;
		snap.from_epoch = p.from_epoch;
		snap.to_epoch = p.to_epoch;
		snap.record_gen = p.gen;
	} else if (pr == pending_error) {
		snap.phase = "unreadable";
	} else {
		snap.phase = "none";
	}
	snap.epoch = this->get_source_epoch();
	snap.cursor = this->_get_repl_last_lsn_locked();
	snap.latest_seq = this->_db != NULL ? this->_db->GetLatestSequenceNumber() : 0;
	snap.master_id_now = this->get_master_id();
	snap.incarnation = this->get_incarnation();
	string v;
	if (this->_db != NULL && this->_cf_meta != NULL && this->_db->Get(this->_read_options, this->_cf_meta, kReplHandoverDoneKey, &v).ok()) {
		istringstream in(v);
		string ver;
		in >> ver >> snap.done_hid >> snap.done_gen >> snap.done_state >> snap.done_epoch;
		if (in.fail() || ver != "v1") {
			snap.done_hid.clear();
			snap.done_gen = 0;
			snap.done_state.clear();
			snap.done_epoch.clear();
		}
	}
}

int storage_rocksdb::history_fence_snapshot(fence_snapshot& snap) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db != NULL) {
		this->_fill_fence_snapshot_locked(snap);
		r = 0;
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::history_fence_install(uint64_t g, fence_snapshot& snap, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	if (g == 0) {
		result = "refused:bad_gen";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		if (g < this->_fence_gen || (g == this->_fence_gen && this->_fence_retired)) {
			// a stale leader (or one of the retired generation): stop (it must not retry). The answer carries no state.
			snap.stored_gen = this->_fence_gen;
			result = "refused:stale_leader";
			break;
		}
		if (g > this->_fence_gen) {
			// durable BEFORE the answer and before any operation of g is accepted
			if (this->_fence_gen_store(g) < 0) {
				result = "failed:persist";
				break;
			}
			this->_fence_gen = g;
			this->_fence_retired = false;
			result = "installed";
			log_notice("handover window: leader generation %llu installed", (unsigned long long)g);
		} else {
			result = "already";
		}
		this->_fill_fence_snapshot_locked(snap);
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}
// }}}

namespace {
// the answer to `op.g` against the stored generation; "" = equal
string gen_refusal(uint64_t op_g, uint64_t stored, bool retired) {
	if (op_g == 0) {
		return "refused:gen_required";
	}
	if (op_g < stored || (retired && op_g == stored)) {
		return "refused:stale_leader";
	}
	if (op_g > stored) {
		return "refused:not_installed";
	}
	return "";
}
}	// anonymous namespace

// {{{ open
int storage_rocksdb::history_open(const open_args& a, pending_history& out, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	const bool successor = a.role == "successor";
	if (a.hid.empty() || a.gen == 0 || (!successor && a.role != "replica") || a.successor.empty() || a.deadline_ms == 0
			|| a.left_master_id.empty() || a.left_incarnation.empty()
			|| (successor && a.leader_epoch == 0)
			|| (!successor && (a.to_epoch.empty() || a.from_epoch.empty() || a.expected_incarnation.empty()))) {
		result = "refused:bad_args";
		return -1;
	}
	if (!a.pod_uid.empty() && a.pod_uid != pod_uid()) {
		result = "refused:pod_uid";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		const string gr = gen_refusal(a.gen, this->_fence_gen, this->_fence_retired);
		if (!gr.empty()) {
			result = gr;
			break;
		}
		pending_history cur;
		const pending_read pr = this->_read_pending_locked(cur);
		if (pr == pending_error) {
			result = "refused:pending_unreadable";
			break;
		}
		if (pr == pending_present) {
			const bool same = cur.hid == a.hid && cur.role == a.role && cur.partition == a.partition
				&& cur.successor == a.successor && cur.gen == a.gen && cur.deadline_ms == a.deadline_ms
				&& (!successor || (cur.left_master_id == a.left_master_id && cur.left_incarnation == a.left_incarnation
					&& cur.leader_epoch == a.leader_epoch))
				&& (successor || (cur.from_epoch == a.from_epoch && cur.to_epoch == a.to_epoch
					&& cur.incarnation == a.expected_incarnation));
			if (same && cur.phase == "open") {
				out = cur;
				result = "already";
				r = 0;
			} else if (same) {
				result = "refused:already_sealed";
			} else {
				result = cur.hid == a.hid ? "refused:different_tuple" : "refused:another_pending";
			}
			break;
		}
		const string epoch = this->get_source_epoch();
		if (epoch.empty() || this->generations_broken()) {
			result = "refused:generations_unavailable";
			break;
		}
		if (!successor) {
			if (epoch != a.from_epoch) {
				result = "refused:epoch";
				break;
			}
			if (this->get_incarnation() != a.expected_incarnation) {
				result = "refused:incarnation";
				break;
			}
		}
		pending_history p;
		p.phase = "open";
		p.gen = a.gen;
		p.role = a.role;
		p.hid = a.hid;
		p.partition = a.partition;
		p.successor = a.successor;
		p.from_epoch = epoch;
		p.to_epoch = successor ? _mint_generation(epoch) : a.to_epoch;
		p.seq = 0;
		p.master_id.clear();
		p.deadline_ms = a.deadline_ms;
		p.incarnation = this->get_incarnation();
		p.armed_version = 0;
		if (successor) {
			p.has_continuation = true;
			p.old_last_lsn = 0;
			p.left_master_id = a.left_master_id;
			p.left_incarnation = a.left_incarnation;
			p.leader_epoch = a.leader_epoch;
			p.caught_up_at_prepare = false;
		}
		if (this->_persist_generation(kReplPendingHistoryKey, serialize_pending(p)) < 0) {
			result = "failed:persist";
			break;
		}
		log_notice("handover window: handover %s opened on the %s (gen %llu): %s -> %s",
			p.hid.c_str(), p.role.c_str(), (unsigned long long)p.gen, p.from_epoch.c_str(), p.to_epoch.c_str());
		out = p;
		result = "opened";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}
// }}}

// {{{ cursor and follower conditions
void storage_rocksdb::notify_cursor_moved() {
	pthread_mutex_lock(&this->_cursor_mutex);
	this->_cursor_ticks++;
	pthread_cond_broadcast(&this->_cursor_cond);
	pthread_mutex_unlock(&this->_cursor_mutex);
}

bool storage_rocksdb::wait_cursor_at(uint64_t last_lsn, uint64_t deadline_ms, bool& ahead) {
	ahead = false;
	for (;;) {
		// the tick BEFORE the read: a move after the read changes it, so the wait
		// below cannot miss it
		pthread_mutex_lock(&this->_cursor_mutex);
		const uint64_t tick = this->_cursor_ticks;
		pthread_mutex_unlock(&this->_cursor_mutex);
		const uint64_t c = this->get_repl_last_lsn();
		if (c == last_lsn) {
			return true;
		}
		if (c > last_lsn) {
			ahead = true;
			return false;
		}
		const uint64_t now = wal_pin::now_ms();
		if (now == 0 || now >= deadline_ms) {
			return false;
		}
		// at most 2 ms at a time: a cursor move that does not signal (the
		// legacy paths) is seen within a slice
		const uint64_t remain_us = (deadline_ms - now) * 1000;
		struct timespec ts;
		abs_deadline_after(ts, remain_us < 2000 ? remain_us : 2000);
		pthread_mutex_lock(&this->_cursor_mutex);
		if (this->_cursor_ticks == tick) {
			pthread_cond_timedwait(&this->_cursor_cond, &this->_cursor_mutex, &ts);
		}
		pthread_mutex_unlock(&this->_cursor_mutex);
	}
}

void storage_rocksdb::wake_follower() {
	pthread_mutex_lock(&this->_follow_wake_mutex);
	this->_follow_wake_flag = true;
	pthread_cond_broadcast(&this->_follow_wake_cond);
	pthread_mutex_unlock(&this->_follow_wake_mutex);
}

void storage_rocksdb::follow_idle_wait(uint64_t usec) {
	struct timespec ts;
	abs_deadline_after(ts, usec);
	pthread_mutex_lock(&this->_follow_wake_mutex);
	while (!this->_follow_wake_flag) {
		if (pthread_cond_timedwait(&this->_follow_wake_cond, &this->_follow_wake_mutex, &ts) != 0) {
			break;
		}
	}
	this->_follow_wake_flag = false;
	pthread_mutex_unlock(&this->_follow_wake_mutex);
}
// }}}

// {{{ seal
int storage_rocksdb::history_seal(const seal_args& a, pending_history& out, string& result,
		follow_ok_fn follow_ok, void* follow_ctx) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	if (a.hid.empty() || a.gen == 0 || a.last_lsn == 0 || a.left_master_id.empty() || a.left_incarnation.empty()
			|| a.commit_deadline_ms == 0 || (a.has_seq && (a.seq == 0 || a.master_id.empty()))) {
		result = "refused:bad_args";
		return -1;
	}
	if (!a.pod_uid.empty() && a.pod_uid != pod_uid()) {
		result = "refused:pod_uid";
		return -1;
	}
	const uint64_t start_ms = wal_pin::now_ms();
	if (start_ms == 0) {
		result = "refused:clock";
		return -1;
	}
	const uint64_t wait_deadline_ms = start_ms + a.wait_ms;
	// the follower may be idling in its poll interval: do not make the seal pay it
	this->wake_follower();

	for (;;) {
		// 0. a refusal that cannot change while we wait is given at once
		{
			pthread_rwlock_rdlock(&this->_mutex_wholelock);
			string early;
			if (this->_db == NULL) {
				early = "refused:not_live";
			} else {
				early = gen_refusal(a.gen, this->_fence_gen, this->_fence_retired);
				if (early.empty()) {
					pending_history cur;
					const pending_read pr = this->_read_pending_locked(cur);
					if (pr == pending_error) {
						early = "refused:pending_unreadable";
					} else if (pr == pending_absent) {
						early = "refused:no_open";
					} else if (cur.hid != a.hid) {
						early = "refused:other_handover";
					} else if (cur.phase == "sealed") {
						// decided below under the exclusive lock (idempotence)
					}
				}
			}
			pthread_rwlock_unlock(&this->_mutex_wholelock);
			if (!early.empty()) {
				result = early;
				return -1;
			}
		}

		// 1. THE WAIT, with no lock held: the follower keeps applying, and
		//    wakes this thread through the cursor condition
		bool ahead = false;
		if (!this->wait_cursor_at(a.last_lsn, wait_deadline_ms, ahead)) {
			result = ahead ? "refused:cursor_ahead" : "refused:tail_behind";
			return -1;
		}
		if (_test_hook_seal_after_wait != NULL) {
			_test_hook_seal_after_wait(this);
		}

		// 2. the exclusive section: re-check, fix the cursor, persist, in one
		this->_wholelock_wrlock_copy_change();
		int r = -1;
		bool retry = false;
		do {
			if (this->_db == NULL) {
				result = "refused:not_live";
				break;
			}
			const string gr = gen_refusal(a.gen, this->_fence_gen, this->_fence_retired);
			if (!gr.empty()) {
				result = gr;
				break;
			}
			pending_history cur;
			const pending_read pr = this->_read_pending_locked(cur);
			if (pr == pending_error) {
				result = "refused:pending_unreadable";
				break;
			}
			if (pr == pending_absent) {
				result = "refused:no_open";
				break;
			}
			if (cur.hid != a.hid) {
				result = "refused:other_handover";
				break;
			}
			if (cur.gen > a.gen) {
				result = "refused:stale_leader";
				break;
			}
			const bool successor = cur.role == "successor";
			if (successor == a.has_seq) {
				// the successor decides S, a replica is told it
				result = "refused:bad_args";
				break;
			}
			if (cur.phase == "sealed") {
				const bool same = successor
					? (cur.old_last_lsn == a.last_lsn && cur.left_master_id == a.left_master_id
						&& cur.left_incarnation == a.left_incarnation)
					: (cur.seq == a.seq && cur.master_id == a.master_id);
				if (same && (a.arm_version == 0 || cur.armed_version == a.arm_version)) {
					out = cur;
					result = "already";
					r = 0;
				} else {
					result = "refused:different_tuple";
				}
				break;
			}
			const uint64_t now_ms = wal_pin::now_ms();
			if (now_ms == 0 || now_ms >= cur.deadline_ms || now_ms >= a.commit_deadline_ms) {
				result = "refused:deadline";
				break;
			}
			if (this->get_source_epoch() != cur.from_epoch) {
				result = "refused:epoch";
				break;
			}
			if (this->get_master_id() != a.left_master_id) {
				result = "refused:master_id";
				break;
			}
			if (this->get_incarnation() != cur.incarnation) {
				result = "refused:incarnation";
				break;
			}
			if (successor && (cur.left_master_id != a.left_master_id || cur.left_incarnation != a.left_incarnation)) {
				result = "refused:left_identity";
				break;
			}
			const uint64_t cursor = this->_get_repl_last_lsn_locked();
			if (cursor > a.last_lsn) {
				result = "refused:cursor_ahead";
				break;
			}
			if (cursor != a.last_lsn) {
				// moved since the wait (a re-connect, a rebuild, an epoch change):
				// leave the lock and wait again, within the deadline
				retry = true;
				break;
			}
			if (follow_ok != NULL && !follow_ok(follow_ctx)) {
				result = "refused:follower_not_following";
				break;
			}
			pending_history p = cur;
			p.phase = "sealed";
			p.gen = a.gen;
			p.deadline_ms = a.commit_deadline_ms;
			if (successor) {
				p.seq = this->_db->GetLatestSequenceNumber();
				// the cursor > own sequence branch of a promotion (cluster.cc):
				// decided here, published only at the commit
				if (cursor > p.seq) {
					uuid_t uuid;
					char buf[37];
					uuid_generate(uuid);
					uuid_unparse_lower(uuid, buf);
					p.master_id = buf;
				} else {
					p.master_id = this->get_master_id();
				}
				p.has_continuation = true;
				p.old_last_lsn = a.last_lsn;
				p.caught_up_at_prepare = true;	// cursor == L and master_id == the old master's, just checked
			} else {
				p.seq = a.seq;
				p.master_id = a.master_id;
			}
			p.armed_version = a.arm_version;
			if (_test_hook_seal_in_lock != NULL) {
				_test_hook_seal_in_lock(this);
			}
			// the hold first, in memory (an apply cannot interleave: it needs the
			// whole-DB lock shared), then ONE synced write; undone when it fails
			this->_follow_paused = true;
			if (this->_persist_generation(kReplPendingHistoryKey, serialize_pending(p)) < 0) {
				this->_follow_paused = false;
				result = "failed:persist";
				break;
			}
			log_notice("handover window: handover %s sealed on the %s (gen %llu) at L=%llu, S=%llu, master_id %s",
				p.hid.c_str(), p.role.c_str(), (unsigned long long)p.gen, (unsigned long long)a.last_lsn,
				(unsigned long long)p.seq, p.master_id.c_str());
			out = p;
			result = "sealed";
			r = 0;
		} while (0);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		if (!retry) {
			return r;
		}
		const uint64_t now = wal_pin::now_ms();
		if (now == 0 || now >= wait_deadline_ms) {
			result = "refused:tail_behind";
			return -1;
		}
	}
}
// }}}

// {{{ arm / discard with a generation, the map gate, the follower hold
int storage_rocksdb::history_arm_g(const string& hid, uint64_t gen, uint64_t map_version, string& result) {
	if (map_version == 0) {
		result = "refused:version";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		const string gr = gen_refusal(gen, this->_fence_gen, this->_fence_retired);
		if (!gr.empty()) {
			result = gr;
			break;
		}
		pending_history p;
		if (this->_read_pending_locked(p) != pending_present || p.hid != hid) {
			result = "refused:no_pending";
			break;
		}
		if (p.phase != "sealed") {
			result = "refused:not_sealed";
			break;
		}
		if (p.armed_version == map_version) {
			result = "already";
			r = 0;
			break;
		}
		p.armed_version = map_version;
		if (this->_persist_generation(kReplPendingHistoryKey, serialize_pending(p)) < 0) {
			result = "failed:write";
			break;
		}
		result = "armed";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::history_discard_g(const string& hid, uint64_t gen, const string& why, string& result) {
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		const string gr = gen_refusal(gen, this->_fence_gen, this->_fence_retired);
		if (!gr.empty()) {
			result = gr;
			break;
		}
		pending_history cur;
		const pending_read pr = this->_read_pending_locked(cur);
		if (pr == pending_error) {
			result = "failed:pending_unreadable";
			break;
		}
		if (pr == pending_absent) {
			result = "already";
			r = 0;
			break;
		}
		// The record held is another hid's. A leader at generation `gen` (the
		// installed one: gen_refusal above) may clear an OPEN record that a
		// lower generation opened: that leader is fenced on this node, it can no
		// longer seal or arm it, and nothing was promised on its basis (an open
		// record has no S, no L, cannot be armed or committed). This is the orphan
		// a superseded attempt leaves under a hid the ledger never recorded
		// (S-F4, E2E 48928106816). A sealed record (the successor holds every
		// acknowledged write and the takeover goes on with it), a legacy record
		// (gen 0), and a record of this very generation stay another handover's.
		const bool orphan = cur.hid != hid && cur.phase == "open" && cur.gen != 0 && cur.gen < gen;
		if (cur.hid != hid && !orphan) {
			result = "refused:other_handover";
			break;
		}
		const string& gone = orphan ? cur.hid : hid;
		rocksdb::WriteBatch b;
		b.Delete(kReplPendingHistoryKey);
		b.Put(this->_cf_meta, kReplHandoverDoneKey, "v1 " + gone + " " + boost::lexical_cast<string>(gen) + " discarded -");
		rocksdb::WriteOptions wo;
		wo.sync = true;
		const rocksdb::Status st = this->_db->Write(wo, &b);
		if (!st.ok()) {
			log_err("handover window: discard of %s failed: %s", gone.c_str(), st.ToString().c_str());
			result = "failed:write";
			break;
		}
		this->_follow_paused = false;
		if (orphan) {
			log_notice("handover window: open record %s of generation %llu cleared by gen %llu asked to discard %s (%s)", gone.c_str(),
				(unsigned long long)cur.gen, (unsigned long long)gen, hid.c_str(), why.c_str());
		} else {
			log_notice("handover window: handover %s discarded by gen %llu (%s)", hid.c_str(), (unsigned long long)gen, why.c_str());
		}
		result = "discarded";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	if (r == 0) {
		this->wake_follower();
	}
	return r;
}

string storage_rocksdb::history_map_gate(uint64_t gen, const string& hid, bool is_master_in_map) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	string refusal;
	do {
		if (this->_db == NULL) {
			break;
		}
		if (gen < this->_fence_gen || (gen == this->_fence_gen && this->_fence_retired)) {
			refusal = "stale_leader";
			break;
		}
		if (!is_master_in_map || hid.empty()) {
			break;
		}
		// a map that makes THIS node the master: only the installed leader, and only
		// for a handover this node sealed (or already committed: a resend)
		if (gen > this->_fence_gen) {
			refusal = "not_installed";
			break;
		}
		pending_history p;
		if (this->_read_pending_locked(p) == pending_present && p.hid == hid && p.phase == "sealed") {
			break;
		}
		string v;
		if (this->_db->Get(this->_read_options, this->_cf_meta, kReplHandoverDoneKey, &v).ok()) {
			istringstream in(v);
			string ver, dhid, dstate;
			uint64_t dgen = 0;
			in >> ver >> dhid >> dgen >> dstate;
			if (!in.fail() && dhid == hid && dstate == "committed") {
				break;
			}
		}
		refusal = "no_sealed_record";
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return refusal;
}

bool storage_rocksdb::history_follow_blocked(const string& source_key) {
	pending_history p;
	if (!this->get_pending_history(p) || p.role != "replica") {
		return false;
	}
	if (p.phase == "sealed") {
		return true;
	}
	return source_key == p.successor;
}
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

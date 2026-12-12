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
 *  storage_rocksdb_leftguard.cc
 *
 *  The flared side of the old master's part of the continuation design
 *  (docs/design-old-master-continuation.md, stage 1):
 *    - the write gate: one flag every DB write / flush / compaction passes, with a drain (4.1 F1, 4.2 point 4);
 *    - INV-LG: the guard state decided once at open from what the disk holds (4.2), the checks of the
 *      check points, R-FROZEN (the gate), R-NR2 (fence_started / fenced / hold refuse the same things);
 *    - the copy state record, written in the same synced batch as every role / identity / fence transition (4.2.1a);
 *    - P0 (left_pending), F1..F5 (left_fence_begin / finish), the cancel (4.1, 4.2.2).
 *
 *  Nothing here is reached by a window the operator did not mark: P0, the fence and the cancel are commands only a
 *  marked window sends, and the operator sends none while the constants (left_limits.h) are not approved.
 *
 *  Lock order: _lg_mutex (P0 / fence / cancel / the guard strings) is taken first; _mutex_wholelock (shared) and
 *  _mutex_generations (shared) inside it, briefly; _cs_mutex and _wg_mutex are leaves held for a few instructions.
 *  The write gate is never entered while _lg_mutex is waited for by an in-flight writer: the checks the hot paths
 *  make read atomics only.
 */
#include "app.h"
#include "storage_rocksdb.h"
#include "copy_switch_fs.h"
#include <time.h>
#include <sys/stat.h>
#include <pthread.h>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <boost/lexical_cast.hpp>

namespace gree {
namespace flare {

const char* storage_rocksdb::_test_left_crash_point = NULL;

namespace {
__thread int tl_gate_token = 0;

bool crash_at(const char* point) {
	return storage_rocksdb::_test_left_crash_point != NULL && strcmp(storage_rocksdb::_test_left_crash_point, point) == 0;
}

string lg_gen_refusal(uint64_t op_g, uint64_t stored) {
	if (op_g == 0) return "refused:gen_required";
	if (op_g < stored) return "refused:stale_leader";
	if (op_g > stored) return "refused:not_installed";
	return "";
}

bool id_ok(const string& s) {
	if (s.empty() || s.size() > 128) return false;
	for (size_t i = 0; i < s.size(); i++) {
		const char c = s[i];
		if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == ':' || c == '-')) {
			return false;
		}
	}
	return true;
}
}	// anonymous namespace

storage_rocksdb::gate_allow::gate_allow() { tl_gate_token++; }
storage_rocksdb::gate_allow::~gate_allow() { tl_gate_token--; }

// {{{ the write gate
bool storage_rocksdb::_wg_enter() {
	__atomic_add_fetch(&this->_wg_inflight, 1, __ATOMIC_SEQ_CST);
	if (!__atomic_load_n(&this->_wg_closed, __ATOMIC_SEQ_CST) || tl_gate_token > 0) {
		return true;
	}
	// closed: back off (the closer may be draining, wake it)
	this->_wg_leave();
	__atomic_add_fetch(&this->_wg_refused, 1, __ATOMIC_RELAXED);
	return false;
}

void storage_rocksdb::_wg_leave() {
	if (__atomic_sub_fetch(&this->_wg_inflight, 1, __ATOMIC_SEQ_CST) == 0 && __atomic_load_n(&this->_wg_closed, __ATOMIC_SEQ_CST)) {
		pthread_mutex_lock(&this->_wg_mutex);
		pthread_cond_broadcast(&this->_wg_cond);
		pthread_mutex_unlock(&this->_wg_mutex);
	}
}

void storage_rocksdb::_wg_close_and_drain() {
	__atomic_store_n(&this->_wg_closed, true, __ATOMIC_SEQ_CST);
	pthread_mutex_lock(&this->_wg_mutex);
	while (__atomic_load_n(&this->_wg_inflight, __ATOMIC_SEQ_CST) > 0) {
		// a timed wait: a leave that read `closed` just before this store would not have signalled
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_nsec += 20 * 1000 * 1000;
		if (ts.tv_nsec >= 1000000000L) {
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		pthread_cond_timedwait(&this->_wg_cond, &this->_wg_mutex, &ts);
	}
	pthread_mutex_unlock(&this->_wg_mutex);
}

void storage_rocksdb::_wg_open() {
	__atomic_store_n(&this->_wg_closed, false, __ATOMIC_SEQ_CST);
}

bool storage_rocksdb::_refuse_if_frozen(const char* who) {
	if (this->_staging) {
		return false;
	}
	const bool frozen = this->_lg_state != left_guard::st_ok || this->_lg_fence_started;
	if (frozen) {
		log_err("%s refused: this copy is frozen by the old master guard (state %s%s): nothing of it is changed", who,
			left_guard::state_name(static_cast<left_guard::state>(this->_lg_state)), this->_lg_fence_started ? ", fence started" : "");
		__atomic_add_fetch(&this->_wg_refused, 1, __ATOMIC_RELAXED);
	}
	return frozen;
}
// }}}

// {{{ the guard state
void storage_rocksdb::_lg_apply_gate_locked() {
	const bool frozen = this->_lg_state != left_guard::st_ok || this->_lg_fence_started;
	if (frozen) {
		this->_wg_close_and_drain();
	} else {
		this->_wg_open();
	}
}

void storage_rocksdb::_lg_set_state_locked(left_guard::state st, const string& why) {
	this->_lg_why = why;
	__atomic_store_n(&this->_lg_state, static_cast<int>(st), __ATOMIC_SEQ_CST);
	this->_lg_apply_gate_locked();
}

string storage_rocksdb::left_guard_check(int point) {
	const left_guard::point p = static_cast<left_guard::point>(point);
	const left_guard::state st = static_cast<left_guard::state>(__atomic_load_n(&this->_lg_state, __ATOMIC_SEQ_CST));
	const bool fs = __atomic_load_n(&this->_lg_fence_started, __ATOMIC_SEQ_CST);
	if (st == left_guard::st_ok && !fs) {
		return "";
	}
	if (point >= 0 && point < 8) {
		__atomic_add_fetch(&this->_lg_refused[point], 1, __ATOMIC_RELAXED);
	}
	return left_guard::refuse(st, fs, "", p);
}

bool storage_rocksdb::left_guard_continuation_evidence_ok(string& why) {
	pthread_mutex_lock(&this->_lg_mutex);
	why = this->_lg_continuation_block;
	const bool ok = why.empty() && this->_lg_state == left_guard::st_ok && !this->_lg_fence_started;
	if (!ok && why.empty()) {
		why = this->_lg_fence_started ? string("fence_started") : string(left_guard::state_name(static_cast<left_guard::state>(this->_lg_state)));
	}
	pthread_mutex_unlock(&this->_lg_mutex);
	return ok;
}

storage_rocksdb::left_guard_status storage_rocksdb::get_left_guard_status() {
	left_guard_status r;
	pthread_mutex_lock(&this->_lg_mutex);
	r.state = left_guard::state_name(static_cast<left_guard::state>(this->_lg_state));
	r.why = this->_lg_why;
	r.fence_started = this->_lg_fence_started;
	r.fence_hid = this->_lg_fence_hid;
	r.marker_present = this->_lg_marker_present;
	if (this->_lg_marker_present) {
		r.marker_state = this->_lg_marker.state;
		r.marker_hid = this->_lg_marker.hid;
		r.marker_last_lsn = this->_lg_marker.last_lsn;
	}
	r.record_missing_tolerated = this->_lg_record_missing_tolerated;
	r.foreign_record = this->_lg_foreign_record;
	r.identity_reason = this->_lg_identity_reason;
	r.continuation_block = this->_lg_continuation_block;
	pthread_mutex_unlock(&this->_lg_mutex);
	copy_state::record cs;
	r.record_present = this->get_copy_state(cs);
	if (r.record_present) {
		r.record_kind = cs.kind;
		r.record_hid = cs.hid;
		r.record_gen = cs.gen;
	}
	r.gate_closed = this->_wg_closed;
	r.gate_refused = this->_wg_refused;
	for (int i = 0; i < 8; i++) {
		r.refused[i] = this->_lg_refused[i];
	}
	return r;
}

/**
 *	O2..O4 (design 4.2.3): read the evidence of the open copy and decide. Reads only; the DB and data_dir are open.
 *	Fills the in-memory marker and copy state record on the way. A medium that cannot be read is evidence in its own
 *	right (G4): it is never "absent".
 */
left_guard::decision storage_rocksdb::_lg_classify_disk(bool& has_record) {
	left_guard::inputs in;
	string detail;
	has_record = false;
	this->_lg_marker_present = false;
	this->_cs_present = false;
	this->_lg_foreign_record = false;
	this->_lg_identity_reason.clear();
	this->_lg_continuation_block.clear();

	// G1: the marker
	left_fence::marker m;
	string mwhy;
	const left_fence::status ms = left_fence::read(this->_data_dir, m, mwhy);
	if (ms == left_fence::absent) {
		in.marker.st = left_guard::ev_absent;
	} else if (ms == left_fence::valid) {
		in.marker.st = left_guard::ev_valid;
		in.marker.state = m.state;
		in.marker.hid = m.hid;
		in.marker.copy_id = m.copy_id;
		in.marker.epoch = m.from_epoch;
		this->_lg_marker = m;
		this->_lg_marker_present = true;
	} else {
		in.marker.st = ms == left_fence::invalid ? left_guard::ev_invalid : left_guard::ev_unreadable;
		detail = "marker: " + mwhy;
	}

	// emptiness of the default family: an empty copy has no record or detail key to judge, and is given its identity by this open (G1)
	bool db_empty;
	{
		rocksdb::Iterator* it = this->_db->NewIterator(this->_read_options, this->_cf_default != NULL ? this->_cf_default : this->_db->DefaultColumnFamily());
		it->SeekToFirst();
		db_empty = !it->Valid() && it->status().ok();
		delete it;
	}

	// this copy's own identity (the reserved key and the COPY_ID file): what a record or a detail key must name to be about it.
	// Each source is present(value) / absent (NotFound, ENOENT) / unreadable (any other error, a short read, an empty value): an
	// identity that was not obtained is not "no identity to compare with".
	enum ident { id_present, id_absent, id_unreadable };
	string own_key_id, own_file_id;
	ident key_st;
	{
		const rocksdb::Status ks = this->_db->Get(this->_read_options, kCopyIdKey, &own_key_id);
		key_st = ks.IsNotFound() ? id_absent : (!ks.ok() || own_key_id.empty() ? id_unreadable : id_present);
	}
	ident file_st;
	{
		const copy_fs::file_status fs = copy_fs::read_small_file_status(this->_data_path + "/" + copy_fs::kCopyIdFile, own_file_id, NULL);
		file_st = fs == copy_fs::file_absent ? id_absent : (fs == copy_fs::file_error || own_file_id.empty() ? id_unreadable : id_present);
	}
	// The reserved key lives in the same DB as the record and the detail key: with the key present, the identity is proven when the
	// COPY_ID file agrees with it, or is absent (a restore that left no marker: the copy is reported inconsistent by the open and
	// is replaced by a verified rebuild, which a frozen copy could not take part in). That is the freeze use only: the key travels with
// the DB contents, so without the external file it is no independent binding to this physical copy, and nothing of this copy
// counts as evidence for a P6 continuation (_lg_continuation_block, left_guard_continuation_evidence_ok). Everything else on a non-empty DB (the key
	// absent or unreadable, the file unreadable, the two disagreeing) leaves the classifier unable to tell whether a record or a
	// detail key is about this copy: fail closed. Whatever is short of both sources agreeing is reported in stats.
	const bool both_agree = key_st == id_present && file_st == id_present && own_key_id == own_file_id;
	const bool identity_proven = both_agree || (key_st == id_present && file_st == id_absent);
	const bool identity_unprovable = !db_empty && !identity_proven;
	if (!db_empty && !both_agree) {
		static const char* const names[] = {"present", "absent", "unreadable"};
		in.identity_reason = key_st == id_present && file_st == id_present ? string("key_file_disagree")
			: string("key_") + names[key_st] + ",file_" + names[file_st];
		this->_lg_identity_reason = in.identity_reason;
		this->_lg_continuation_block = "own_identity_unprovable:" + in.identity_reason;
		if (identity_unprovable) {
			log_warning("old master guard: this copy's own identity is not proven (%s): a copy state record or a detail key found is not taken as evidence about it", in.identity_reason.c_str());
		}
	}

	// G2: the copy state record, and what it must agree with
	string raw;
	rocksdb::Status gs = this->_db->Get(this->_read_options, kCopyStateKey, &raw);
	if (gs.IsNotFound()) {
		in.record.st = left_guard::ev_absent;
	} else if (!gs.ok()) {
		in.record.st = left_guard::ev_unreadable;
		detail = "copy state: " + gs.ToString();
	} else {
		copy_state::record cr;
		string cwhy;
		if (!copy_state::parse(raw, cr, cwhy)) {
			in.record.st = left_guard::ev_invalid;
			detail = "copy state: " + cwhy;
		} else {
			// the record names THIS copy and does not claim more writes than the DB has seen
			const uint64_t latest = this->_db->GetLatestSequenceNumber();
			if (identity_unprovable) {
				// this copy's identity is not known: the record cannot be shown to be about it, so it is not taken (as a record of
				// another copy is not), and nothing may call the copy ok on it
				in.record.st = left_guard::ev_absent;
				this->_lg_foreign_record = true;
				in.identity_unprovable_evidence = true;
			} else if (cr.copy_id != own_key_id) {
				// A record of ANOTHER copy: it got here as an ordinary key (a binary that did not know the key applied a
				// master's record from its stream, or a source's key came with files) and says nothing about this copy: a
				// record names the copy it describes. It is not evidence, and is not trusted either: this copy is judged as
				// one without a record (it is given its own at the next role / identity transition). The marker and the detail
				// key still count (they name this copy or they are broken evidence).
				in.record.st = left_guard::ev_absent;
				this->_lg_foreign_record = true;
				log_warning("old master guard: the copy state record names copy %s, this copy is %s: ignored as another copy's", cr.copy_id.c_str(), own_key_id.c_str());
			} else if (latest < cr.seq_before + cr.n_ops) {
				in.record.st = left_guard::ev_invalid;
				detail = "copy state: the DB is at sequence " + boost::lexical_cast<string>(latest) + ", before the record (" + boost::lexical_cast<string>(cr.seq_before + cr.n_ops) + "): rolled back";
			} else {
				in.record.st = left_guard::ev_valid;
				in.record.kind = cr.kind;
				in.record.copy_id = cr.copy_id;
				in.record.epoch = cr.epoch;
				in.record.hid = cr.hid;
				this->_cs = cr;
				this->_cs_present = true;
				has_record = true;
			}
		}
	}

	// P0's detail key
	string praw;
	rocksdb::Status ps = this->_db->Get(this->_read_options, kLeftPendingKey, &praw);
	if (ps.IsNotFound()) {
		in.pending.st = left_guard::ev_absent;
	} else if (!ps.ok()) {
		in.pending.st = left_guard::ev_unreadable;
		detail = "left_pending: " + ps.ToString();
	} else {
		istringstream is(praw);
		string ver, hid, copy, epoch, mid, inc, extra;
		uint64_t gen = 0, part = 0;
		is >> ver >> hid >> copy >> epoch >> mid >> inc >> gen >> part;
		if (is.fail() || (is >> extra) || ver != "v1" || hid.empty() || copy.empty()) {
			in.pending.st = left_guard::ev_invalid;
			detail = "left_pending: malformed";
		} else if (identity_unprovable) {
			in.pending.st = left_guard::ev_absent;
			this->_lg_foreign_record = true;
			in.identity_unprovable_evidence = true;
		} else if (copy != own_key_id) {
			// another copy's detail key (applied as an ordinary key by a binary that did not know it): not about this copy
			in.pending.st = left_guard::ev_absent;
			this->_lg_foreign_record = true;
			log_warning("old master guard: the left_pending key names copy %s, this copy is %s: ignored as another copy's", copy.c_str(), own_key_id.c_str());
		} else {
			in.pending.st = left_guard::ev_valid;
			in.pending.hid = hid;
			in.pending.copy_id = copy;
			in.pending.epoch = epoch == "-" ? string("") : epoch;
		}
	}

	// emptiness of the default family, and the COPY_ID file
	in.db_empty = db_empty;
	in.copy_id_file_present = file_st != id_absent;
	in.enforce_missing_record = left_guard::kEnforceMissingRecord;
	{
		struct stat rst;
		in.restored_copy = ::stat((this->_data_path + "/RESTORED").c_str(), &rst) == 0;
	}

	left_guard::decision d = left_guard::classify(in);
	if (!detail.empty() && d.st != left_guard::st_ok) {
		d.why += " (" + detail + ")";
	}
	return d;
}
// }}}

// {{{ the copy state record
void storage_rocksdb::_cs_add(rocksdb::WriteBatch& b, const string& copy_id, const string& kind, const string& hid,
		const string& epoch, copy_state::record& out) {
	copy_state::record r;
	r.copy_id = copy_id;
	r.kind = kind;
	r.epoch = epoch;
	r.hid = hid;
	{
		pthread_mutex_lock(&this->_cs_mutex);
		r.gen = this->_cs_present ? this->_cs.gen + 1 : 1;
		pthread_mutex_unlock(&this->_cs_mutex);
	}
	// the sequence before the batch, a lower bound for what the DB will have after it; n_ops counts the record itself
	r.seq_before = this->_db != NULL ? this->_db->GetLatestSequenceNumber() : 0;
	r.n_ops = static_cast<uint64_t>(b.Count()) + 1;
	b.Put(kCopyStateKey, copy_state::serialize(r));
	out = r;
}

void storage_rocksdb::_cs_adopt(const copy_state::record& r) {
	pthread_mutex_lock(&this->_cs_mutex);
	this->_cs = r;
	this->_cs_present = true;
	pthread_mutex_unlock(&this->_cs_mutex);
}

bool storage_rocksdb::get_copy_state(copy_state::record& out) {
	pthread_mutex_lock(&this->_cs_mutex);
	const bool p = this->_cs_present;
	if (p) {
		out = this->_cs;
	}
	pthread_mutex_unlock(&this->_cs_mutex);
	return p;
}

string storage_rocksdb::get_copy_state_text() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	string v;
	if (this->_db != NULL) {
		this->_db->Get(this->_read_options, kCopyStateKey, &v);
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

/**
 *	One role transition of the copy: the record joins `extra` (what else the transition writes) in ONE synced batch.
 *	`only_if_absent`: the migration of a copy that has no record yet (the writer stage), never an overwrite.
 *	-1 = could not be written, 1 = the guard refuses the copy any change, 0 = done (or nothing to do).
 */
int storage_rocksdb::_cs_transition(const string& kind, const string& hid, rocksdb::WriteBatch* extra, bool only_if_absent) {
	if (this->_staging) {
		return 0;
	}
	copy_state::record cur;
	const bool have = this->get_copy_state(cur);
	if (only_if_absent && have) {
		return 0;
	}
	const string epoch = this->get_source_epoch();
	const string copy_id = this->get_copy_id();
	if (copy_id.empty()) {
		return -1;
	}
	if (have && cur.kind == kind && cur.epoch == epoch && cur.hid == hid && extra == NULL) {
		return 0;		// the same tenure: nothing moved
	}
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	do {
		if (this->_db == NULL) {
			break;
		}
		rocksdb::WriteBatch b;
		if (extra != NULL) {
			b = *extra;
		}
		copy_state::record rec;
		this->_cs_add(b, copy_id, kind, hid, epoch, rec);
		rocksdb::WriteOptions wo;
		wo.sync = true;
		const rocksdb::Status st = this->_w_write(wo, &b);
		if (!st.ok()) {
			if (st.IsAborted()) {
				r = 1;
			} else {
				log_err("copy state: the record (%s) could not be written: %s", kind.c_str(), st.ToString().c_str());
			}
			break;
		}
		this->_cs_adopt(rec);
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::_persist_copy_id(const string& id, bool keep_kind) {
	if (this->_db == NULL) {
		log_err("_persist_copy_id: DB handle is closed", 0);
		return -1;
	}
	copy_state::record cur;
	const bool have = this->get_copy_state(cur);
	const string kind = (keep_kind && have) ? cur.kind : string(copy_state::kKindReplica);
	const string hid = (keep_kind && have && kind == copy_state::kKindLeftPending) ? cur.hid : string("");
	rocksdb::WriteBatch b;
	b.Put(kCopyIdKey, id);
	if (kind != copy_state::kKindLeftPending) {
		// a copy that is not (any more) the one a window was prepared for carries no trace of it
		string v;
		if (!this->_db->Get(this->_read_options, kLeftPendingKey, &v).IsNotFound()) {
			b.Delete(kLeftPendingKey);
		}
		if (!this->_db->Get(this->_read_options, kLeftRejoinKey, &v).IsNotFound()) {
			b.Delete(kLeftRejoinKey);
		}
	}
	copy_state::record rec;
	// the caller holds _mutex_generations: the epoch is read directly, not through the locking accessor
	this->_cs_add(b, id, kind, hid, this->_source_epoch, rec);
	rocksdb::WriteOptions wo;
	wo.sync = true;		// an identity must never be lost by a crash
	const rocksdb::Status st = this->_w_write(wo, &b);
	if (!st.ok()) {
		log_err("failed to persist the copy id %s: %s", id.c_str(), st.ToString().c_str());
		return -1;
	}
	this->_cs_adopt(rec);
	return 0;
}

int storage_rocksdb::note_role_serving() {
	if (this->_staging) {
		return 0;
	}
	if (this->_lg_state != left_guard::st_ok || this->_lg_fence_started) {
		return 1;
	}
	{
		// a copy that is prepared for a window (P0) is still the master that serves until the fence: a role assignment
		// that arrives meanwhile does not take its record back to `serving` (that would leave `serving` next to a pending
		// marker); only the cancel does, before the fence
		copy_state::record cur;
		if (this->get_copy_state(cur) && cur.kind == copy_state::kKindLeftPending) {
			return 0;
		}
	}
	return this->_cs_transition(copy_state::kKindServing, "", NULL, false);
}

int storage_rocksdb::note_role_replica() {
	if (this->_staging) {
		return 0;
	}
	// the migration of a copy that has no record: a role assignment gives it one. A copy that already has a record
	// keeps it (its transitions are the ones in this file and the identity paths)
	return this->_cs_transition(copy_state::kKindReplica, "", NULL, true);
}
// }}}

// {{{ P0, the fence, the cancel
namespace {
string detail_value(const storage_rocksdb::left_window_args& a, const string& master_id, const string& incarnation, const string& copy_id) {
	ostringstream o;
	o << "v1 " << a.hid << " " << copy_id << " " << (a.from_epoch.empty() ? string("-") : a.from_epoch) << " "
		<< (master_id.empty() ? string("-") : master_id) << " " << (incarnation.empty() ? string("-") : incarnation) << " "
		<< a.gen << " " << a.partition;
	return o.str();
}

// what the old master binds in its marker, from the operator's items and its own state
left_fence::marker marker_of(const storage_rocksdb::left_window_args& a, const string& state, uint64_t last_lsn,
		const string& copy_id, const string& master_id, const string& incarnation) {
	left_fence::marker m;
	m.state = state;
	m.hid = a.hid;
	m.partition = a.partition;
	m.gen = a.gen;
	m.leader_epoch = a.leader_epoch;
	m.map_version = a.map_version;
	m.from_epoch = a.from_epoch;
	m.last_lsn = last_lsn;
	m.copy_id = copy_id;
	m.master_id = master_id;
	m.incarnation = incarnation;
	m.succ_master_id = a.succ_master_id;
	m.succ_incarnation = a.succ_incarnation;
	m.succ_copy_id = a.succ_copy_id;
	return m;
}

// the operator's items against what an existing marker bound
bool marker_matches(const left_fence::marker& m, const storage_rocksdb::left_window_args& a) {
	return m.hid == a.hid && m.partition == a.partition && m.gen == a.gen && m.leader_epoch == a.leader_epoch
		&& m.map_version == a.map_version && m.from_epoch == a.from_epoch && m.copy_id == a.left_copy_id
		&& m.master_id == a.left_master_id && m.incarnation == a.left_incarnation
		&& m.succ_master_id == a.succ_master_id && m.succ_incarnation == a.succ_incarnation && m.succ_copy_id == a.succ_copy_id;
}
}	// anonymous namespace

int storage_rocksdb::left_pending(const left_window_args& a, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	if (!id_ok(a.hid) || a.gen == 0 || a.from_epoch.empty() || !id_ok(a.left_copy_id) || a.left_master_id.empty()
			|| a.left_incarnation.empty() || a.succ_master_id.empty() || a.succ_incarnation.empty() || !id_ok(a.succ_copy_id)
			|| a.map_version == 0 || a.leader_epoch == 0) {
		result = "refused:bad_args";
		return -1;
	}
	int r = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		const string gr = lg_gen_refusal(a.gen, this->_fence_gen);
		if (!gr.empty()) {
			result = gr;
			break;
		}
		if (this->_lg_state != left_guard::st_ok || this->_lg_fence_started) {
			result = "refused:" + string(this->_lg_fence_started ? "fence_started" : left_guard::state_name(static_cast<left_guard::state>(this->_lg_state)));
			break;
		}
		// the items of the window against what this copy is
		const string copy_id = this->get_copy_id();
		const string master_id = this->get_master_id();
		const string incarnation = this->get_incarnation();
		const string epoch = this->get_source_epoch();
		if (!this->copy_identity_consistent() || a.left_copy_id != copy_id || a.left_master_id != master_id
				|| a.left_incarnation != incarnation || a.from_epoch != epoch) {
			result = "refused:binding_mismatch";
			break;
		}
		copy_state::record cur;
		const bool have = this->get_copy_state(cur);
		if (this->_lg_marker_present) {
			if (this->_lg_marker.state == "pending" && this->_lg_marker.hid == a.hid && marker_matches(this->_lg_marker, a)
					&& have && cur.kind == copy_state::kKindLeftPending && cur.hid == a.hid) {
				result = "already";
				r = 0;
				break;
			}
			if (this->_lg_marker.state != "pending") {
				result = "refused:fenced";
				break;
			}
			// another window's pending marker: a new P0 may replace it (nothing was fenced)
		}
		if (have && cur.kind == copy_state::kKindLeftPending && !this->_lg_marker_present) {
			result = "refused:left_state_without_marker";
			break;
		}
		// serving -> left_pending (and the detail key) in ONE synced batch, BEFORE the marker: the marker is never the
		// first evidence of what this copy is about to be
		rocksdb::WriteBatch b;
		b.Put(kLeftPendingKey, detail_value(a, master_id, incarnation, copy_id));
		copy_state::record rec;
		this->_cs_add(b, copy_id, copy_state::kKindLeftPending, a.hid, epoch, rec);
		rocksdb::WriteOptions wo;
		wo.sync = true;
		const rocksdb::Status st = this->_w_write(wo, &b);
		if (!st.ok()) {
			log_err("old master P0 %s: the copy state record could not be written: %s", a.hid.c_str(), st.ToString().c_str());
			result = "failed:write";
			break;
		}
		this->_cs_adopt(rec);
		if (crash_at("p0_after_batch")) {
			result = "crashed:p0_after_batch";
			break;
		}
		const left_fence::marker m = marker_of(a, "pending", 0, copy_id, master_id, incarnation);
		if (left_fence::write(this->_data_dir, m) < 0) {
			// the record says left_pending and there is no marker: put the record back, or freeze the copy
			rocksdb::WriteBatch back;
			back.Delete(kLeftPendingKey);
			copy_state::record rb;
			this->_cs_add(back, copy_id, copy_state::kKindServing, "", epoch, rb);
			const rocksdb::Status bs = this->_w_write(wo, &back);
			if (bs.ok()) {
				this->_cs_adopt(rb);
				result = "failed:marker";
			} else {
				log_err("CRITICAL: old master P0 %s: the marker could not be written and the record could not be put back: the copy is frozen", a.hid.c_str());
				this->_lg_set_state_locked(left_guard::st_broken, "p0_marker_failed");
				result = "failed:marker_frozen";
			}
			break;
		}
		this->_lg_marker = m;
		this->_lg_marker_present = true;
		if (crash_at("p0_after_marker")) {
			result = "crashed:p0_after_marker";
			break;
		}
		log_notice("old master: window %s prepared (P0): copy %s is left_pending", a.hid.c_str(), copy_id.c_str());
		result = "pending";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_mutex_unlock(&this->_lg_mutex);
	return r;
}

int storage_rocksdb::left_fence_begin(const left_window_args& a, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	int r = -1;
	bool close_gate = false;
	pthread_mutex_lock(&this->_lg_mutex);
	do {
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		const string gr = lg_gen_refusal(a.gen, this->_fence_gen);
		const bool live = this->_db != NULL;
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		if (!live) {
			result = "refused:not_live";
			break;
		}
		if (!gr.empty()) {
			result = gr;
			break;
		}
		copy_state::record cur;
		const bool have = this->get_copy_state(cur);
		// F0': a fence needs P0 of the same window (the marker, the record and the detail key)
		if (!this->_lg_marker_present || !have || cur.kind != copy_state::kKindLeftPending || cur.hid != a.hid
				|| this->_lg_marker.hid != a.hid) {
			result = "refused:no_p0";
			break;
		}
		if (this->_lg_state != left_guard::st_ok && this->_lg_state != left_guard::st_fenced) {
			result = string("refused:") + left_guard::state_name(static_cast<left_guard::state>(this->_lg_state));
			break;
		}
		if (!marker_matches(this->_lg_marker, a)) {
			result = "refused:binding_mismatch";
			break;
		}
		if (this->_lg_marker.state != "pending" && this->_lg_marker.state != "fenced") {
			result = "refused:" + this->_lg_marker.state;
			break;
		}
		this->_lg_fence_started = true;
		this->_lg_fence_hid = a.hid;
		close_gate = true;
		result = this->_lg_marker.state == "fenced" ? "fenced_again" : "started";
		r = 0;
	} while (0);
	if (close_gate) {
		// F1: the gate is closed and everything already inside has come out (no half-way write when L is read)
		this->_lg_apply_gate_locked();
		if (crash_at("f1_after_gate")) {
			result = "crashed:f1_after_gate";
			r = -1;
		}
	}
	pthread_mutex_unlock(&this->_lg_mutex);
	return r;
}

int storage_rocksdb::left_fence_finish(const string& hid, uint64_t gen, uint64_t& last_lsn, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	int r = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	do {
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		const string gr = lg_gen_refusal(gen, this->_fence_gen);
		const bool live = this->_db != NULL;
		const uint64_t l1 = live ? this->_db->GetLatestSequenceNumber() : 0;
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		if (!live) {
			result = "refused:not_live";
			break;
		}
		if (!gr.empty()) {
			result = gr;
			break;
		}
		if (!this->_lg_fence_started || this->_lg_fence_hid != hid || !this->_lg_marker_present || this->_lg_marker.hid != hid) {
			result = "refused:not_started";
			break;
		}
		if (this->_lg_marker.state == "fenced") {
			// an idempotent repeat: the same L, and the copy still at it
			if (l1 != this->_lg_marker.last_lsn) {
				log_err("CRITICAL: old master: fenced at L=%llu but the copy is at %llu", (unsigned long long)this->_lg_marker.last_lsn, (unsigned long long)l1);
				result = "failed:l_moved";
				break;
			}
			last_lsn = this->_lg_marker.last_lsn;
			result = "fenced";
			r = 0;
			break;
		}
		// F3: L read twice (the gate has been closed since F1: the second read can only differ if something wrote past it)
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		const uint64_t l2 = this->_db != NULL ? this->_db->GetLatestSequenceNumber() : 0;
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		if (l1 == 0 || l1 != l2) {
			result = "failed:l_unstable";
			break;
		}
		if (crash_at("f3_after_read")) {
			result = "crashed:f3_after_read";
			break;
		}
		// F4: the marker, durable, BEFORE anything is answered
		left_fence::marker m = this->_lg_marker;
		m.state = "fenced";
		m.last_lsn = l1;
		if (crash_at("f4_before_marker")) {
			result = "crashed:f4_before_marker";
			break;
		}
		if (left_fence::write(this->_data_dir, m) < 0) {
			result = "failed:marker";
			break;
		}
		this->_lg_marker = m;
		if (crash_at("f4_after_marker")) {
			result = "crashed:f4_after_marker";
			break;
		}
		this->_lg_set_state_locked(left_guard::st_fenced, "fenced");
		last_lsn = l1;
		log_notice("old master: window %s fenced (F4): L=%llu, the marker is durable", hid.c_str(), (unsigned long long)l1);
		result = "fenced";
		r = 0;
	} while (0);
	pthread_mutex_unlock(&this->_lg_mutex);
	return r;
}

int storage_rocksdb::left_pending_cancel(const string& hid, uint64_t gen, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	int r = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	do {
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		const string gr = lg_gen_refusal(gen, this->_fence_gen);
		if (!gr.empty()) {
			result = gr;
			break;
		}
		copy_state::record cur;
		const bool have = this->get_copy_state(cur);
		if (this->_lg_fence_started || (this->_lg_marker_present && this->_lg_marker.state != "pending")) {
			// the fence is not undone by anything (R-NR): cancel is for a window that ended BEFORE it
			result = "refused:fence_started";
			break;
		}
		if (this->_lg_state != left_guard::st_ok) {
			result = string("refused:") + left_guard::state_name(static_cast<left_guard::state>(this->_lg_state));
			break;
		}
		if (!this->_lg_marker_present) {
			result = have && cur.kind == copy_state::kKindServing ? "already" : "refused:no_p0";
			r = have && cur.kind == copy_state::kKindServing ? 0 : -1;
			break;
		}
		if (this->_lg_marker.hid != hid || !have || cur.kind != copy_state::kKindLeftPending || cur.hid != hid) {
			result = "refused:other_window";
			break;
		}
		// the record back to serving (the same E, the next generation) and the detail key gone, in ONE batch; then the marker
		const string copy_id = this->get_copy_id();
		const string epoch = this->get_source_epoch();
		rocksdb::WriteBatch b;
		b.Delete(kLeftPendingKey);
		copy_state::record rec;
		this->_cs_add(b, copy_id, copy_state::kKindServing, "", epoch, rec);
		rocksdb::WriteOptions wo;
		wo.sync = true;
		const rocksdb::Status st = this->_w_write(wo, &b);
		if (!st.ok()) {
			result = "failed:write";
			break;
		}
		this->_cs_adopt(rec);
		if (crash_at("cancel_after_batch")) {
			result = "crashed:cancel_after_batch";
			break;
		}
		if (left_fence::remove(this->_data_dir) < 0) {
			// serving next to a marker is a contradiction (broken at the next open): freeze now
			log_err("CRITICAL: old master: the cancel of %s could not remove the marker: the copy is frozen", hid.c_str());
			this->_lg_set_state_locked(left_guard::st_broken, "cancel_marker_remove_failed");
			result = "failed:marker_frozen";
			break;
		}
		this->_lg_marker_present = false;
		log_notice("old master: window %s ended before the fence: P0 cancelled, the copy is serving again", hid.c_str());
		result = "cancelled";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_mutex_unlock(&this->_lg_mutex);
	return r;
}
// }}}

int storage_rocksdb::force_background_work_for_test() {
	if (this->_db == NULL) {
		return -1;
	}
	// what RocksDB does on its own (an automatic flush / compaction): not flared's, not gated
	rocksdb::FlushOptions fo;
	this->_db->Flush(fo);
	rocksdb::CompactRangeOptions co;
	this->_db->CompactRange(co, NULL, NULL);
	return 0;
}

bool storage_rocksdb::read_reserved_for_test(const string& key, string& value) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool ok = this->_db != NULL && this->_db->Get(this->_read_options, key, &value).ok();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok;
}

int storage_rocksdb::write_reserved_for_test(const string& key, const string& value) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	rocksdb::WriteOptions wo;
	wo.sync = true;
	const int r = this->_db != NULL && this->_db->Put(wo, key, value).ok() ? 0 : -1;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::delete_reserved_for_test(const string& key) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	rocksdb::WriteOptions wo;
	wo.sync = true;
	const int r = this->_db != NULL && this->_db->Delete(wo, key).ok() ? 0 : -1;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::emergency_reopen_empty_for_test() {
	this->_wholelock_wrlock_copy_change();
	if (this->_db != NULL) {
		this->_close_db();
	}
	const int r = this->_emergency_reopen_empty("test");
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

}	// namespace flare
}	// namespace gree

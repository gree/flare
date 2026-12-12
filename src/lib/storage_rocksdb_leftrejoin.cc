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
 *  storage_rocksdb_leftrejoin.cc
 *
 *  The flared side of the old master's REJOIN (docs/design-old-master-continuation.md, sections 5, 6, 6.2, 7.3, 8),
 *  stage 3. The rules are in left_rejoin.h (pure); this file gathers the facts, calls them and acts:
 *    - left_rejoin_grant / _revoke      the operator's grant (H3), kept for this process
 *    - left_rejoin_attempt              D0..D18: read, probe the successor, decide, confirm, decide again inside the
 *                                       exclusive lock, install in ONE batch; a HOLD becomes the sticky marker
 *    - left_confirm / left_installed    the successor's side (H4): the pin owner, the confirm latch (6.2)
 *    - _left_install                    the batch (epoch, master_id, cursor S, rebuilt_from, H5, copy state, copy id
 *                                       generation + 1), the COPY_ID file, memory, the marker
 *    - _lr_settle_at_open               an install the process died inside is settled by the next open from H5
 *    - left_exit_approve and the freeze exit   a human's approval lets a frozen copy be discarded / rebuilt ONCE
 *    - wal_pin_renew_left_granted       the owner's lease renewed for the grant it was confirmed for
 *
 *  INERT: nothing here runs before a grant arrives and the operator sends none while its constants are not approved.
 *  Lock order: _lg_mutex, then the whole-DB lock, then _mutex_wal_pin / _mutex_generations, then the leaves
 *  (_lr_mutex, _cs_mutex). Nothing waits for the network while holding any of them.
 */
#include "app.h"
#include "storage_rocksdb.h"
#include "copy_switch_fs.h"
#include "left_copy_tail.h"
#include <time.h>
#include <sys/stat.h>
#include <uuid/uuid.h>
#include <pthread.h>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <boost/lexical_cast.hpp>

namespace gree {
namespace flare {

uint64_t storage_rocksdb::_test_mono_ms = 0;
uint64_t storage_rocksdb::_test_wall_ms = 0;

namespace {
uint64_t mono_ms() {
	if (storage_rocksdb::_test_mono_ms != 0) {
		return storage_rocksdb::_test_mono_ms;
	}
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + static_cast<uint64_t>(ts.tv_nsec) / 1000000;
}

uint64_t wall_ms() {
	if (storage_rocksdb::_test_wall_ms != 0) {
		return storage_rocksdb::_test_wall_ms;
	}
	return wal_pin::now_ms();
}

// the cutter's seam returns `crashed:<point>`; the E2E's seam (FLARE_TEST_REJOIN_CRASH_AT=<point with dashes>, never set in
// production) ends the process there, the way a kill -9 would
bool crash_at(const char* point) {
	if (storage_rocksdb::_test_left_crash_point != NULL && strcmp(storage_rocksdb::_test_left_crash_point, point) == 0) {
		return true;
	}
	const char* e = getenv("FLARE_TEST_REJOIN_CRASH_AT");
	if (e != NULL && e[0] != '\0') {
		string want = string("rejoin_") + e;
		for (size_t i = 0; i < want.size(); i++) {
			if (want[i] == '-') want[i] = '_';
		}
		if (want == point) {
			// ONCE per data volume when FLARE_TEST_REJOIN_CRASH_ONCE_DIR names a directory on it (the container is restarted with the
			// same environment: without this the restarted process would die at the same point for ever)
			const char* once = getenv("FLARE_TEST_REJOIN_CRASH_ONCE_DIR");
			if (once != NULL && once[0] != '\0') {
				const string f = string(once) + "/.rejoin-crash-once-" + point;
				struct stat st;
				if (::stat(f.c_str(), &st) == 0) {
					return false;
				}
				FILE* fp = fopen(f.c_str(), "w");
				if (fp != NULL) {
					fclose(fp);
				}
			}
			log_err("TEST SEAM: the process dies at %s (FLARE_TEST_REJOIN_CRASH_AT)", point);
			_exit(86);
		}
	}
	return false;
}

string sanitize_reason(const string& r) {
	string o;
	for (size_t i = 0; i < r.size() && o.size() < 80; i++) {
		const char c = r[i];
		o += ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == ':' || c == '.' || c == '-') ? c : '_';
	}
	return o.empty() ? string("unknown") : o;
}

left_rejoin::guard guard_of(int st) {
	switch (static_cast<left_guard::state>(st)) {
	case left_guard::st_ok: return left_rejoin::g_ok;
	case left_guard::st_fenced: return left_rejoin::g_fenced;
	case left_guard::st_hold: return left_rejoin::g_hold;
	case left_guard::st_broken: return left_rejoin::g_broken;
	case left_guard::st_unknown: return left_rejoin::g_unknown;
	case left_guard::st_undecided: return left_rejoin::g_undecided;
	}
	return left_rejoin::g_undecided;
}

string random_nonce() {
	uuid_t u;
	char buf[37];
	uuid_generate(u);
	uuid_unparse_lower(u, buf);
	return string(buf);
}

// the words of one reply line
vector<string> words(const string& line) {
	vector<string> w;
	istringstream in(line);
	string x;
	while (in >> x) {
		w.push_back(x);
	}
	return w;
}

bool u64_of(const string& s, uint64_t& v) {
	if (s.empty() || s.size() > 20 || s.find_first_not_of("0123456789") != string::npos) {
		return false;
	}
	v = strtoull(s.c_str(), NULL, 10);
	return true;
}

// the value of `STAT <name> <value...>` among reply lines ("" + false when absent)
bool stat_value(const vector<string>& lines, const string& name, string& value) {
	const string p = "STAT " + name + " ";
	for (size_t i = 0; i < lines.size(); i++) {
		if (lines[i].compare(0, p.size(), p) == 0) {
			value = lines[i].substr(p.size());
			while (!value.empty() && (value[value.size() - 1] == '\r' || value[value.size() - 1] == ' ')) {
				value.erase(value.size() - 1);
			}
			return true;
		}
	}
	return false;
}
}	// anonymous namespace

// {{{ the facts of this copy
bool storage_rocksdb::_copy_unhealthy_for_rejoin(string& why) {
	string sw;
	if (this->is_copy_discarded()) {
		why = "copy_discarded";
	} else if (this->switch_unresolved_snapshot(sw)) {
		why = "switch_unresolved";
	} else if (this->is_rebuild_in_flight()) {
		why = "rebuild_in_flight";
	} else if (this->is_rebuild_parked()) {
		why = "rebuild_parked";
	} else if (this->snapshot_tail_pending()) {
		why = "snapshot_tail_pending";
	} else if (this->is_copy_partial()) {
		why = "copy_partial";
	} else if (this->is_quarantined()) {
		why = "quarantined";
	} else if (this->is_restored_unverified()) {
		why = "restored_unverified";
	} else if (this->has_bulk_pending()) {
		why = "bulk_pending";
	} else {
		return false;
	}
	return true;
}

void storage_rocksdb::_lr_own_view(left_rejoin::own_view& o, left_rejoin::marker_view& m, left_rejoin::guard& g, left_fence::marker& raw, bool lg_held, bool whole_held) {
	if (!lg_held) {
		pthread_mutex_lock(&this->_lg_mutex);
	}
	g = guard_of(this->_lg_state);
	m = left_rejoin::marker_view();
	raw = left_fence::marker();
	if (this->_lg_marker_present) {
		raw = this->_lg_marker;
		m.present = true;
		m.state = raw.state;
		m.hid = raw.hid;
		m.partition = raw.partition;
		m.last_lsn = raw.last_lsn;
		m.copy_id = raw.copy_id;
	}
	if (!lg_held) {
		pthread_mutex_unlock(&this->_lg_mutex);
	}
	o.copy_id = this->get_copy_id();
	o.master_id = this->get_master_id();
	o.incarnation = this->get_incarnation();
	o.epoch = this->get_source_epoch();
	o.identity_consistent = this->copy_identity_consistent();
	if (whole_held) {
		// inside the exclusive lock: the whole-DB lock is not taken again (the health of the copy is the first pass's: D1 is not a row
		// the lock re-decides)
		o.copy_unhealthy = false;
		o.latest = this->_db != NULL ? this->_db->GetLatestSequenceNumber() : 0;
	} else {
		string why;
		o.copy_unhealthy = this->_copy_unhealthy_for_rejoin(why);
		o.latest = this->get_latest_sequence_number();
	}
	o.marker_leader_epoch = raw.leader_epoch;
}
// }}}

// {{{ the grant
bool storage_rocksdb::_lr_read_h5(left_rejoin::rejoin_record& out) {
	string v;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool ok = this->_db != NULL && this->_db->Get(this->_read_options, kLeftRejoinKey, &v).ok();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok && left_rejoin::parse_rejoin(v, out);
}

int storage_rocksdb::left_rejoin_grant(const left_rejoin::grant_line& g, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	// idempotent for a grant that was already used (the install's own record, H5)
	{
		left_rejoin::rejoin_record rr;
		if (this->_lr_read_h5(rr) && rr.hid == g.hid && rr.grant_id == g.grant_id) {
			result = "already";
			return 0;
		}
	}
	left_rejoin::grant_facts f;
	f.own_copy_id = this->get_copy_id();
	f.now_ms = wall_ms();
	f.rejoin_max_ms = this->_left_limits.left_rejoin_max_ms;
	f.clock_skew_ms = this->_left_limits.clock_skew_ms;
	pthread_mutex_lock(&this->_lg_mutex);
	f.marker_present = this->_lg_marker_present;
	if (this->_lg_marker_present) {
		f.marker_state = this->_lg_marker.state;
		f.marker_hid = this->_lg_marker.hid;
		f.marker_gen = this->_lg_marker.gen;
		f.marker_leader_epoch = this->_lg_marker.leader_epoch;
		f.marker_map_version = this->_lg_marker.map_version;
	}
	pthread_mutex_unlock(&this->_lg_mutex);
	const string why = left_rejoin::check_grant(g, f);
	if (!why.empty()) {
		result = "refused:" + why;
		return -1;
	}
	int r = 0;
	pthread_mutex_lock(&this->_lr_mutex);
	if (this->_lr_grant.present && this->_lr_grant.grant_id == g.grant_id && this->_lr_grant.hid == g.hid) {
		result = this->_lr_grant.consumed ? "already" : (this->_lr_grant.revoked ? "refused:revoked" : "already");
		r = this->_lr_grant.revoked ? -1 : 0;
	} else {
		this->_lr_grant_line = g;
		this->_lr_grant = left_rejoin::grant_view();
		this->_lr_grant.present = true;
		this->_lr_grant.hid = g.hid;
		this->_lr_grant.grant_id = g.grant_id;
		this->_lr_grant.d2 = g.d2;
		this->_lr_grant.left_copy_id = g.left_copy_id;
		this->_lr_grant.leader_epoch = g.leader_epoch;
		this->_lr_grant.map_version = g.map_version;
		this->_lr_grant.expires_ms = g.expires_ms;
		result = "accepted";
	}
	pthread_mutex_unlock(&this->_lr_mutex);
	if (r == 0 && result == "accepted") {
		log_notice("old master rejoin: the grant %s of window %s is accepted (expires %llu)", g.grant_id.c_str(), g.hid.c_str(), (unsigned long long)g.expires_ms);
	}
	return r;
}

int storage_rocksdb::left_rejoin_revoke(const string& hid, const string& grant_id, string& result) {
	int r = -1;
	pthread_mutex_lock(&this->_lr_mutex);
	if (!this->_lr_grant.present || this->_lr_grant.hid != hid || this->_lr_grant.grant_id != grant_id) {
		result = "already";
		r = 0;
	} else {
		this->_lr_grant.revoked = true;
		result = "revoked";
		r = 0;
	}
	pthread_mutex_unlock(&this->_lr_mutex);
	return r;
}
// }}}

// {{{ HOLD (sticky)
/**
 *	The marker becomes `hold:<reason>` (outside the DB: HOLD writes nothing into it) and the guard state `hold`. The first
 *	reason wins; a hold is never turned back into anything by a message. Only a fenced copy can be put on HOLD this way: every
 *	other frozen state already is one.
 */
int storage_rocksdb::_left_hold(const string& reason) {
	int r = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	do {
		if (!this->_lg_marker_present) {
			break;
		}
		if (left_fence::is_hold(this->_lg_marker.state)) {
			r = 0;
			break;
		}
		if (this->_lg_marker.state != "fenced" || this->_lg_state != left_guard::st_fenced) {
			break;
		}
		left_fence::marker m = this->_lg_marker;
		m.state = "hold:" + sanitize_reason(reason);
		const int wr = left_fence::write(this->_data_dir, m);
		if (wr < 0) {
			log_err("CRITICAL: old master rejoin: the HOLD marker (%s) could not be written: the copy is held in memory only", reason.c_str());
		} else {
			this->_lg_marker = m;
		}
		this->_lg_set_state_locked(left_guard::st_hold, "hold:" + sanitize_reason(reason));
		log_err("CRITICAL: old master rejoin: HOLD %s — this copy stays frozen; only a human's approval (discard / rebuild) gets it out", reason.c_str());
		r = wr < 0 ? -1 : 0;
	} while (0);
	pthread_mutex_unlock(&this->_lg_mutex);
	return r;
}
// }}}

// {{{ the driver
namespace {
// the probe's reply lines -> what the table reads of the master and of its record
struct probed {
	bool whole;
	left_rejoin::master_view m;
	left_rejoin::record_view rec;
	storage_rocksdb::continuation_record cr;		// the record as parsed (valid when m.rec == rec_present)
	probed(): whole(false) {}
};

bool parse_probe(const vector<string>& lines, probed& out) {
	out = probed();
	bool have_epoch = false, have_copy = false, have_reason = false, have_cont = false;
	for (size_t i = 0; i < lines.size(); i++) {
		const vector<string> w = words(lines[i]);
		if (w.empty()) continue;
		if (w[0] == "EPOCH" && w.size() == 5) {
			out.m.epoch = w[1];
			if (!u64_of(w[2], out.m.latest)) return false;
			out.m.incarnation = w[3];
			out.m.master_id = w[4];
			have_epoch = true;
		} else if (w[0] == "COPY" && w.size() == 2) {
			out.m.copy_id = w[1];
			have_copy = true;
		} else if (w[0] == "REASON" && w.size() == 2) {
			out.m.epoch_reason = w[1];
			have_reason = true;
		} else if (w[0] == "CONTINUATION") {
			have_cont = true;
			if (w.size() >= 2 && w[1] == "none") {
				const string why = w.size() >= 3 ? w[2] : string("absent");
				out.m.rec = why == "absent" ? left_rejoin::master_view::rec_absent
					: why == "other_from_epoch" ? left_rejoin::master_view::rec_other_from_epoch
					: why == "stale" ? left_rejoin::master_view::rec_stale
					: left_rejoin::master_view::rec_unreadable;
			} else {
				// the record, as stored: everything after the word
				const size_t p = lines[i].find("CONTINUATION ");
				if (p == string::npos) {
					return false;
				}
				const string text = lines[i].substr(p + strlen("CONTINUATION "));
				storage_rocksdb::continuation_record& cr = out.cr;
				string t = text;
				while (!t.empty() && (t[t.size() - 1] == '\r' || t[t.size() - 1] == ' ')) t.erase(t.size() - 1);
				if (!storage_rocksdb::parse_continuation(t, cr)) {
					out.m.rec = left_rejoin::master_view::rec_unreadable;
				} else {
					out.m.rec = left_rejoin::master_view::rec_present;
					out.rec.v2 = cr.v2;
					out.rec.hid = cr.hid;
					out.rec.partition = cr.partition;
					out.rec.gen = cr.gen;
					out.rec.from_epoch = cr.from_epoch;
					out.rec.to_epoch = cr.to_epoch;
					out.rec.master_id = cr.master_id;
					out.rec.incarnation = cr.incarnation;
					out.rec.copy_id = cr.copy_id;
					out.rec.left_copy_id = cr.left_copy_id;
					out.rec.left_master_id = cr.left_master_id;
					out.rec.left_incarnation = cr.left_incarnation;
					out.rec.seq = cr.seq;
					out.rec.last_lsn = cr.old_last_lsn;
					out.rec.committed_at_ms = cr.committed_at_ms;
					out.rec.d2 = cr.d2;
				}
			}
		} else if (w[0] == "NEXT" && w.size() == 2) {
			if (w[1] != "none") {
				if (!u64_of(w[1], out.m.next_base)) return false;
				out.m.next_known = true;
			}
		}
	}
	out.m.complete = have_epoch && have_copy && have_reason && have_cont && !out.m.epoch.empty() && !out.m.incarnation.empty()
		&& !out.m.master_id.empty() && !out.m.copy_id.empty();
	out.whole = out.m.complete;
	return true;
}

}	// anonymous namespace

int storage_rocksdb::left_rejoin_attempt(left_peer& peer, bool slave_prepare, int64_t partition, left_rejoin_result& out) {
	// one attempt at a time: the grant op and the validator's tick both call the driver, and a second attempt over a first one that
	// installed would only report a change under the lock
	pthread_mutex_lock(&this->_lr_attempt_mutex);
	const int rc = this->_left_rejoin_attempt_locked(peer, slave_prepare, partition, out);
	pthread_mutex_unlock(&this->_lr_attempt_mutex);
	return rc;
}

int storage_rocksdb::_left_rejoin_attempt_locked(left_peer& peer, bool slave_prepare, int64_t partition, left_rejoin_result& out) {
	out.kind = "skip";
	out.reason = "not_eligible";
	if (this->_staging) {
		return 0;
	}
	const uint64_t now = wall_ms();
	left_rejoin::inputs in;
	left_fence::marker raw;
	in.slave_prepare = slave_prepare;
	this->_lr_own_view(in.own, in.marker, in.gd, raw);
	in.own.assigned_partition = partition;
	in.now_ms = now;
	in.grant_wait_ms = this->_left_limits.left_grant_wait_ms;
	in.rejoin_max_ms = this->_left_limits.left_rejoin_max_ms;
	pthread_mutex_lock(&this->_lr_mutex);
	this->_lr_attempts++;
	if (slave_prepare && in.gd != left_rejoin::g_ok && this->_lr_wait_since_ms == 0) {
		this->_lr_wait_since_ms = now;
	}
	in.wait_since_ms = this->_lr_wait_since_ms;
	in.grant = this->_lr_grant;
	pthread_mutex_unlock(&this->_lr_mutex);
	// a grant that was used (H5) is consumed whatever the memory says
	{
		left_rejoin::rejoin_record rr;
		if (in.grant.present && this->_lr_read_h5(rr) && rr.grant_id == in.grant.grant_id) {
			in.grant.consumed = true;
		}
	}
	// the answers that need no question to the master (the master is not read yet: the table stops at D0 / D1 or waits at D3)
	left_rejoin::decision d = left_rejoin::decide_left_copy(in);
	auto finish = [&](const left_rejoin::decision& dd, const char* shown) {
		out.kind = shown != NULL ? shown : left_rejoin::kind_name(dd.k);
		out.reason = dd.reason;
		pthread_mutex_lock(&this->_lr_mutex);
		this->_lr_last_kind = out.kind;
		this->_lr_last_reason = out.reason;
		pthread_mutex_unlock(&this->_lr_mutex);
	};
	if (d.k == left_rejoin::k_skip) {
		finish(d, NULL);
		return 0;
	}
	if (in.gd == left_rejoin::g_hold || in.gd == left_rejoin::g_broken || in.gd == left_rejoin::g_unknown || in.gd == left_rejoin::g_undecided) {
		// already frozen for good (or for a reason a message does not undo): nothing to ask, nothing to write
		finish(left_rejoin::decision(left_rejoin::k_hold, in.gd == left_rejoin::g_hold ? "sticky_hold" : "left_guard_broken"), NULL);
		return 0;
	}
	if (d.k == left_rejoin::k_hold) {
		// D1 on a fenced copy: its identity records disagree
		this->_left_hold(d.reason);
		finish(d, NULL);
		return 0;
	}
	// the master of the partition: identity, its record of this window and the first batch above S
	vector<string> lines;
	probed pr;
	if (!peer.probe(in.own.epoch, lines) || !parse_probe(lines, pr)) {
		pr = probed();
	}
	in.m = pr.m;
	in.rec = pr.rec;
	if (pr.m.rec == left_rejoin::master_view::rec_present && pr.rec.v2) {
		// R-D1..R-D4 against the raw items of THIS copy's marker (what the window bound); an item that differs is
		// `h2_field_mismatch:<item>`, a digest that does not fit its items is `chain_broken`
		storage_rocksdb::record_binding b;
		b.hid = raw.hid;
		b.partition = raw.partition;
		b.gen = raw.gen;
		b.leader_epoch = raw.leader_epoch;
		b.map_version = raw.map_version;
		b.from_epoch = raw.from_epoch;
		b.last_lsn = raw.last_lsn;
		b.left_copy_id = raw.copy_id;
		b.left_master_id = raw.master_id;
		b.left_incarnation = raw.incarnation;
		b.succ_master_id = raw.succ_master_id;
		b.succ_incarnation = raw.succ_incarnation;
		b.succ_copy_id = raw.succ_copy_id;
		b.now_ms = now;
		b.clock_skew_ms = this->_left_limits.clock_skew_ms;
		in.rec.check = storage_rocksdb::check_record_binding(pr.cr, b);
	}
	// L is a batch boundary (D13): read from the copy's own WAL
	{
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		in.own.boundary_known = false;
		in.own.l_is_boundary = false;
		if (raw.last_lsn != 0) {
			bool more = false;
			if (in.own.latest == raw.last_lsn) {
				// nothing after L: L is the end of the last batch
				in.own.boundary_known = true;
				in.own.l_is_boundary = true;
			} else if (this->get_updates_since(raw.last_lsn, updates, 0, 0, &more, raw.last_lsn) == 0) {
				const left_tail::report tr = left_tail::judge_tail(raw.last_lsn, in.own.latest, updates, &storage_rocksdb::is_reserved_key);
				in.own.boundary_known = tr.v != left_tail::tail_unknown || tr.w == left_tail::why_not_boundary;
				in.own.l_is_boundary = tr.boundary;
			}
		}
	}
	d = left_rejoin::decide_left_copy(in);
	if (d.k == left_rejoin::k_skip || d.k == left_rejoin::k_wait) {
		finish(d, NULL);
		return 0;
	}
	if (d.k == left_rejoin::k_hold) {
		this->_left_hold(d.reason);
		finish(d, NULL);
		return 0;
	}
	// D16: ask the successor to confirm (its pin owner, its latch); the clock of the latch is OURS, started before the request
	const uint64_t confirm_sent_mono = mono_ms();
	vector<string> clines;
	if (!peer.confirm(in.rec.hid, in.grant.grant_id, in.rec.d2, in.own.copy_id, raw.last_lsn, clines)) {
		finish(left_rejoin::decision(left_rejoin::k_wait, "confirm_unanswered"), NULL);
		return 0;
	}
	string cres;
	if (!stat_value(clines, "left_confirm_result", cres)) {
		finish(left_rejoin::decision(left_rejoin::k_wait, "confirm_unanswered"), NULL);
		return 0;
	}
	if (cres == "ok") {
		in.confirm.st = left_rejoin::confirm_view::ok;
	} else if (cres.compare(0, 8, "refused:") == 0) {
		in.confirm.st = left_rejoin::confirm_view::refused;
		in.confirm.why = cres.substr(8);
	} else {
		finish(left_rejoin::decision(left_rejoin::k_wait, "confirm_unanswered"), NULL);
		return 0;
	}
	d = left_rejoin::decide_left_copy(in);
	if (d.k == left_rejoin::k_hold) {
		this->_left_hold(d.reason);
		finish(d, NULL);
		return 0;
	}
	if (d.k != left_rejoin::k_confirm) {
		finish(d, NULL);
		return 0;
	}
	// D17 and D18, inside the exclusive lock: the facts again, the latch's deadline, and ONE batch
	left_rejoin::decision under;
	string install_result;
	int ir = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	this->_wholelock_wrlock_copy_change();
	do {
		left_rejoin::inputs in2 = in;
		left_fence::marker raw2;
		this->_lr_own_view(in2.own, in2.marker, in2.gd, raw2, true, true);
		in2.own.assigned_partition = partition;
		in2.own.boundary_known = in.own.boundary_known;
		in2.own.l_is_boundary = in.own.l_is_boundary;
		in2.lock.under_lock = true;
		in2.lock.changed = in2.gd != in.gd || in2.own.epoch != in.own.epoch || in2.own.copy_id != in.own.copy_id
			|| in2.own.master_id != in.own.master_id || in2.own.incarnation != in.own.incarnation || in2.own.latest != in.own.latest
			|| !(in2.marker.present && in2.marker.state == in.marker.state && in2.marker.hid == in.marker.hid);
		const uint64_t ttl = this->_left_limits.confirm_ttl_ms;
		const uint64_t margin = this->_left_limits.install_margin_ms;
		const uint64_t nowm = mono_ms();
		in2.lock.latch_expired = nowm < confirm_sent_mono || nowm - confirm_sent_mono + margin >= ttl;
		under = left_rejoin::decide_left_copy(in2);
		if (under.k != left_rejoin::k_continue) {
			break;
		}
		ir = this->_left_install(this->_lr_grant_line, in.rec.to_epoch, in.rec.master_id, in.rec.seq, raw.last_lsn, install_result);
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_mutex_unlock(&this->_lg_mutex);
	if (under.k == left_rejoin::k_hold) {
		this->_left_hold(under.reason);
		finish(under, NULL);
		return 0;
	}
	if (under.k != left_rejoin::k_continue) {
		finish(under, NULL);
		return 0;
	}
	if (ir != 0) {
		// the install did not happen (or the process "died" at a seam): the copy is as it was, still frozen
		finish(left_rejoin::decision(left_rejoin::k_wait, install_result.empty() ? string("install_failed") : install_result), NULL);
		return -1;
	}
	// the latch of the successor ends (best effort: it ends by itself at its deadline)
	vector<string> ilines;
	peer.installed(in.rec.hid, in.grant.grant_id, ilines);
	finish(left_rejoin::decision(left_rejoin::k_continue, "continued"), "installed");
	return 0;
}
// }}}

// {{{ the install
/**
 *	D18. The caller holds _lg_mutex and the whole-DB lock exclusively and has decided `continue` on facts read inside it. ONE synced
 *	batch, written through the closed write gate by the one token the design lets through (the install):
 *	  source_epoch := E', reason := continued, master_id := M', cursor := S, rebuilt_from := (M' E' E'),
 *	  H5 (`__flare_repl_left_rejoin`), the copy state record := replica of E', the window's detail key deleted,
 *	  the copy id one generation on.
 *	The user data is not touched. The COPY_ID file, memory and the marker follow; an open settles whatever a death left half way.
 */
int storage_rocksdb::_left_install(const left_rejoin::grant_line& g, const string& to_epoch, const string& master_id, uint64_t seq,
		uint64_t last_lsn, string& result) {
	const string old_id = this->get_copy_id();
	const string new_id = left_rejoin::next_generation(old_id);
	const string from_epoch = this->get_source_epoch();
	string left_master_id = this->get_master_id();
	if (new_id.empty() || this->_db == NULL || to_epoch.empty() || master_id.empty() || seq == 0) {
		result = "install_refused:bad_input";
		return -1;
	}
	left_rejoin::rejoin_record rr;
	rr.hid = g.hid;
	rr.grant_id = g.grant_id;
	rr.d2 = g.d2;
	rr.from_epoch = from_epoch;
	rr.to_epoch = to_epoch;
	rr.seq = seq;
	rr.last_lsn = last_lsn;
	rr.old_copy_id = old_id;
	rr.new_copy_id = new_id;
	rocksdb::WriteBatch b;
	b.Put(kReplSourceEpochKey, to_epoch);
	b.Put(kReplSourceEpochReasonKey, "continued");
	b.Put(kReplMasterIdKey, master_id);
	b.Put(kReplLastLsnKey, boost::lexical_cast<string>(seq));
	b.Put(kReplRebuiltFromKey, master_id + " " + to_epoch + " " + to_epoch);
	b.Put(kLeftRejoinKey, left_rejoin::serialize_rejoin(rr));
	b.Delete(kLeftPendingKey);
	b.Put(kCopyIdKey, new_id);
	copy_state::record rec;
	this->_cs_add(b, new_id, copy_state::kKindReplica, "", to_epoch, rec);
	if (crash_at("rejoin_before_write")) {
		result = "crashed:rejoin_before_write";
		return -1;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;
	{
		gate_allow install_token;
		const rocksdb::Status st = this->_w_write(wo, &b);
		if (!st.ok()) {
			log_err("old master rejoin: the install of %s failed: %s (nothing changed)", g.hid.c_str(), st.ToString().c_str());
			result = "install_failed:write";
			return -1;
		}
	}
	if (crash_at("rejoin_between_db_and_file")) {
		result = "crashed:rejoin_between_db_and_file";
		return -1;
	}
	if (copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, new_id) < 0) {
		// the DB says the next generation, the file does not yet: the copy is not consistent until the next open settles it from H5
		pthread_rwlock_wrlock(&this->_mutex_generations);
		this->_copy_identity_consistent = false;
		pthread_rwlock_unlock(&this->_mutex_generations);
		log_err("CRITICAL: old master rejoin: the install's batch is durable but the COPY_ID file could not be written: the next open settles it", 0);
		result = "install_failed:copy_id_file";
		return -1;
	}
	if (crash_at("rejoin_after_write")) {
		result = "crashed:rejoin_after_write";
		return -1;
	}
	// memory: the same as a replica's continuation commit (history_commit), under the same locks
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_source_epoch = to_epoch;
	this->_source_epoch_reason = "continued";
	this->_rebuilt_from_master_id = master_id;
	this->_rebuilt_from_epoch = to_epoch;
	this->_superseded_epoch = from_epoch;
	this->_superseded_master_id = left_master_id;
	this->_continued_deadline_ms = 0;
	this->_copy_id = new_id;
	this->_copy_identity_consistent = true;
	this->bump_follow_generation();
	pthread_rwlock_unlock(&this->_mutex_generations);
	pthread_rwlock_wrlock(&this->_mutex_master_id);
	this->_master_id = master_id;
	pthread_rwlock_unlock(&this->_mutex_master_id);
	this->_cs_adopt(rec);
	if (crash_at("rejoin_after_memory")) {
		result = "crashed:rejoin_after_memory";
		return -1;
	}
	// the freeze ends WITH the install (design 4.2.2 clear path 1): the marker goes, the guard is ok, the gate opens
	if (left_fence::remove(this->_data_dir) < 0) {
		log_err("CRITICAL: old master rejoin: the install's marker could not be removed: the copy stays frozen until the next open settles it", 0);
		result = "install_failed:marker";
		return -1;
	}
	this->_lg_marker_present = false;
	this->_lg_marker = left_fence::marker();
	this->_lg_fence_started = false;
	this->_lg_fence_hid.clear();
	this->_lg_set_state_locked(left_guard::st_ok, "installed");
	pthread_mutex_lock(&this->_lr_mutex);
	this->_lr_grant.consumed = true;
	this->_lr_installed_count++;
	pthread_mutex_unlock(&this->_lr_mutex);
	if (crash_at("rejoin_after_marker")) {
		result = "crashed:rejoin_after_marker";
		return 0;
	}
	log_notice("old master rejoin: window %s INSTALLED: epoch %s -> %s, cursor %llu, copy %s -> %s (the user data is as it was)", g.hid.c_str(),
		from_epoch.c_str(), to_epoch.c_str(), (unsigned long long)seq, old_id.c_str(), new_id.c_str());
	result = "installed";
	return 0;
}

/**
 *	open, after the DB is open and before the guard decides what the disk says: an install the process died inside is
 *	finished from H5 (the batch is durable, so the copy IS the next generation of E'). Only what the batch authorised is done:
 *	the COPY_ID file takes the new id, the window's marker goes. Anything else is left to the classification (broken).
 */
void storage_rocksdb::_lr_settle_at_open() {
	string v;
	if (!this->_db->Get(this->_read_options, kLeftRejoinKey, &v).ok()) {
		return;
	}
	left_rejoin::rejoin_record rr;
	if (!left_rejoin::parse_rejoin(v, rr)) {
		return;
	}
	string key_id;
	if (!this->_db->Get(this->_read_options, kCopyIdKey, &key_id).ok() || key_id != rr.new_copy_id) {
		return;		// not the copy H5 describes (a later identity, another copy): nothing to settle
	}
	string file_id;
	const copy_fs::file_status fs = copy_fs::read_small_file_status(this->_data_path + "/" + copy_fs::kCopyIdFile, file_id, NULL);
	if (fs == copy_fs::file_present && file_id == rr.old_copy_id) {
		if (copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, rr.new_copy_id) == 0) {
			log_notice("old master rejoin: the COPY_ID file of an install that died inside it is now %s", rr.new_copy_id.c_str());
		}
	}
	left_fence::marker m;
	string why;
	if (left_fence::read(this->_data_dir, m, why) == left_fence::valid && m.hid == rr.hid) {
		if (left_fence::remove(this->_data_dir) == 0) {
			log_notice("old master rejoin: the marker of window %s is gone (its install was complete)", rr.hid.c_str());
		}
	}
}
// }}}

// {{{ the successor's side: H4, the latch
bool storage_rocksdb::left_confirm_latched() {
	pthread_mutex_lock(&this->_lr_mutex);
	bool b = this->_lr_latch_active;
	if (b && mono_ms() >= this->_lr_latch_deadline_mono_ms) {
		this->_lr_latch_active = false;		// it ended by itself
		b = false;
	}
	pthread_mutex_unlock(&this->_lr_mutex);
	return b;
}

int storage_rocksdb::left_confirm(const string& hid, const string& grant_id, const string& d2, const string& left_copy_id, uint64_t last_lsn,
		int64_t master_partition, string& result, left_confirm_reply& out) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	left_rejoin::confirm_facts f;
	f.hid = hid;
	f.grant_id = grant_id;
	f.d2 = d2;
	f.left_copy_id = left_copy_id;
	f.last_lsn = last_lsn;
	// the first batch above S is read before the locks (a read of a WAL the pin keeps; no lock is taken twice)
	string raw;
	continuation_record cr;
	bool have = false;
	{
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		if (this->_db != NULL && this->_db->Get(this->_read_options, kReplContinuationKey, &raw).ok() && parse_continuation(raw, cr)) {
			have = true;
		}
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}
	f.latest = this->get_latest_sequence_number();
	if (have && cr.v2 && f.latest > cr.seq) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		bool more = false;
		if (this->get_updates_since(cr.seq, updates, 1, 0, &more, cr.seq) == 0 && !updates.empty()) {
			f.next_known = true;
			f.next_base = updates.front().first;
		}
	}
	const uint64_t now = wall_ms();
	string verdict;
	uint64_t lease_deadline = 0;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_wal_pin);
	do {
		f.record_present = have;
		if (have) {
			f.is_master_of_record = master_partition >= 0 && static_cast<uint64_t>(master_partition) == cr.partition;
			f.record_v2 = cr.v2;
			f.rec_hid = cr.hid;
			f.rec_left_copy_id = cr.left_copy_id;
			f.rec_last_lsn = cr.old_last_lsn;
			f.rec_seq = cr.seq;
			f.rec_to_epoch = cr.to_epoch;
			f.rec_master_id = cr.master_id;
			f.rec_incarnation = cr.incarnation;
			f.rec_copy_id = cr.copy_id;
			f.rec_d2 = continuation_d2_hex(cr);
			string cwhy;
			f.record_consistent = continuation_v2_consistent(cr, cwhy);
		}
		f.epoch = this->get_source_epoch();
		f.master_id = this->get_master_id();
		f.incarnation = this->get_incarnation();
		f.copy_id = this->get_copy_id();
		{
			copy_state::record cs;
			const bool cs_present = this->get_copy_state(cs);
			pending_history ph;
			const bool pending = this->_db != NULL && this->_read_pending_locked(ph) != pending_absent;
			f.handover_in_progress = this->_lg_state != left_guard::st_ok || this->_lg_fence_started
				|| (cs_present && cs.kind == copy_state::kKindLeftPending) || pending;
		}
		pthread_mutex_lock(&this->_lr_mutex);
		f.latch_held_by_other = this->_lr_latch_active && mono_ms() < this->_lr_latch_deadline_mono_ms
			&& (this->_lr_latch_hid != hid || this->_lr_latch_grant_id != grant_id);
		pthread_mutex_unlock(&this->_lr_mutex);
		f.pin_owner_present = this->_wal_pin_left_present;
		string pwhy;
		if (this->_wal_pin_left_present) {
			f.pin_hid = this->_wal_pin_left.hid;
			f.pin_copy_id = this->_wal_pin_left.copy_id;
			f.pin_seq = this->_wal_pin_left.seq;
			f.pin_owner_valid = this->_wal_pin_state != wal_pin::state_invalid
				&& wal_pin::decide_left(this->_wal_pin_left, now, this->_left_pin_lease_ms, this->_left_pin_hard_cap_ms, pwhy) == wal_pin::owner_valid;
		}
		f.pin_lost = this->_wal_pin_left_lost != 0 && !this->_wal_pin_left_present;
		verdict = left_rejoin::decide_confirm(f);
		if (!verdict.empty()) {
			break;
		}
		// (4) the lease is extended inside the same section: min(now + lease, the absolute cap)
		string rres;
		if (this->_wal_pin_renew_left_locked(hid, left_copy_id, now, rres) != 0) {
			verdict = "pin_renew_" + rres;
			break;
		}
		lease_deadline = this->_wal_pin_left.lease_deadline_ms;
	} while (0);
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_lr_mutex);
	if (!verdict.empty()) {
		this->_lr_confirms_refused++;
		pthread_mutex_unlock(&this->_lr_mutex);
		result = "refused:" + verdict;
		return -1;
	}
	// the latch: from here until `installed` (or its deadline) this node begins no other handover
	this->_lr_latch_active = true;
	this->_lr_latch_hid = hid;
	this->_lr_latch_grant_id = grant_id;
	this->_lr_latch_nonce = random_nonce();
	this->_lr_latch_deadline_mono_ms = mono_ms() + this->_left_limits.confirm_ttl_ms;
	this->_lr_conf_hid = hid;
	this->_lr_conf_grant_id = grant_id;
	this->_lr_conf_d2 = d2;
	this->_lr_conf_left_copy_id = left_copy_id;
	this->_lr_confirms_ok++;
	out.nonce = this->_lr_latch_nonce;
	pthread_mutex_unlock(&this->_lr_mutex);
	out.pin_lease_deadline_ms = lease_deadline;
	out.latch_ttl_ms = this->_left_limits.confirm_ttl_ms;
	out.latest = f.latest;
	result = "ok";
	return 0;
}

int storage_rocksdb::left_installed(const string& hid, const string& grant_id, string& result) {
	int r = -1;
	pthread_mutex_lock(&this->_lr_mutex);
	if (!this->_lr_latch_active) {
		result = "already";
		r = 0;
	} else if (this->_lr_latch_hid != hid || this->_lr_latch_grant_id != grant_id) {
		result = "refused:other_grant";
	} else {
		this->_lr_latch_active = false;
		result = "released";
		r = 0;
	}
	pthread_mutex_unlock(&this->_lr_mutex);
	return r;
}

int storage_rocksdb::wal_pin_renew_left_granted(const string& hid, const string& left_copy_id, const string& grant_id, const string& d2, string& result) {
	bool bound = false;
	pthread_mutex_lock(&this->_lr_mutex);
	bound = this->_lr_conf_hid == hid && this->_lr_conf_grant_id == grant_id && this->_lr_conf_d2 == d2
		&& this->_lr_conf_left_copy_id == left_copy_id && !hid.empty();
	pthread_mutex_unlock(&this->_lr_mutex);
	if (!bound) {
		// after a restart of this node nothing is remembered of the confirm: the durable record of the window is the binding
		// (hid, d2 recomputed from the record's own items, the old master's copy id); an invented renewal is bounded by the cap anyway
		string raw;
		continuation_record cr;
		bool have = false;
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		if (this->_db != NULL && this->_db->Get(this->_read_options, kReplContinuationKey, &raw).ok() && parse_continuation(raw, cr)) {
			have = true;
		}
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		string why;
		if (have && cr.v2 && continuation_v2_consistent(cr, why) && cr.hid == hid && cr.left_copy_id == left_copy_id
				&& continuation_d2_hex(cr) == d2 && !grant_id.empty()) {
			bound = true;
		}
	}
	if (!bound) {
		result = "refused:not_confirmed";
		return -1;
	}
	return this->wal_pin_renew_left(hid, left_copy_id, result);
}
// }}}

// {{{ the human's exit
/**
 *	The approval is checked (left_rejoin::check_exit: this pod, this copy, this window, this state, in time, unused) and
 *	used up in the same step: the freeze ends. The batch writes the copy state `replica` (the window's detail key deleted) through
 *	the closed gate by the one token the design lets through; then the marker goes and the guard is ok. A death between the two
 *	leaves a replica record next to a marker: the next open says `broken` and a new approval is asked for (nothing is worse than it was).
 */
int storage_rocksdb::_left_exit_release(const left_rejoin::exit_request& r, string& result) {
	int rc = -1;
	pthread_mutex_lock(&this->_lg_mutex);
	do {
		rocksdb::WriteBatch extra;
		extra.Delete(kLeftPendingKey);
		int tr;
		{
			gate_allow exit_token;
			tr = this->_cs_transition(copy_state::kKindReplica, "", &extra, false);
		}
		if (tr != 0) {
			result = "refused:copy_state_not_written";
			break;
		}
		if (left_fence::remove(this->_data_dir) < 0) {
			result = "refused:marker_not_removed";
			break;
		}
		this->_lg_marker_present = false;
		this->_lg_marker = left_fence::marker();
		this->_lg_fence_started = false;
		this->_lg_fence_hid.clear();
		this->_lg_continuation_block.clear();
		this->_lg_set_state_locked(left_guard::st_ok, "exited");
		pthread_mutex_lock(&this->_lr_mutex);
		this->_lr_exit_spent.insert(r.approval_id);
		this->_lr_exit_last = "released:" + r.operation;
		this->_lr_exits_released++;
		this->_lr_grant = left_rejoin::grant_view();
		pthread_mutex_unlock(&this->_lr_mutex);
		log_notice("old master guard: the frozen copy %s is released by a human's approval %s (%s): it goes through the existing rebuild / discard-before-copy; it is NOT continued",
			r.copy_id.c_str(), r.approval_id.c_str(), r.operation.c_str());
		result = "released";
		rc = 0;
	} while (0);
	pthread_mutex_unlock(&this->_lg_mutex);
	return rc;
}

int storage_rocksdb::left_exit_approve(const left_rejoin::exit_request& r, bool is_master, bool serving_active_slave, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	left_rejoin::exit_facts f;
	const char* uid = getenv("FLARE_POD_UID");
	f.own_pod_uid = uid != NULL ? uid : "";
	f.own_copy_id = this->get_copy_id();
	f.identity_consistent = this->copy_identity_consistent();
	f.guard_state = left_guard::state_name(static_cast<left_guard::state>(this->_lg_state));
	f.now_ms = wall_ms();
	f.is_master = is_master;
	f.serving_active_slave = serving_active_slave;
	pthread_mutex_lock(&this->_lg_mutex);
	if (this->_lg_marker_present) {
		f.marker_state = this->_lg_marker.state;
		f.marker_hid = this->_lg_marker.hid;
	}
	pthread_mutex_unlock(&this->_lg_mutex);
	{
		copy_state::record cs;
		if (this->get_copy_state(cs) && cs.kind == copy_state::kKindLeftPending) {
			f.record_hid = cs.hid;
		}
	}
	pthread_mutex_lock(&this->_lr_mutex);
	f.spent = this->_lr_exit_spent.count(r.approval_id) > 0;
	pthread_mutex_unlock(&this->_lr_mutex);
	const string why = left_rejoin::check_exit(r, f);
	if (!why.empty()) {
		result = "refused:" + why;
		pthread_mutex_lock(&this->_lr_mutex);
		this->_lr_exit_last = result;
		pthread_mutex_unlock(&this->_lr_mutex);
		return -1;
	}
	const int rc = this->_left_exit_release(r, result);
	if (rc != 0) {
		pthread_mutex_lock(&this->_lr_mutex);
		this->_lr_exit_last = result;
		pthread_mutex_unlock(&this->_lr_mutex);
	}
	return rc;
}
// }}}

int storage_rocksdb::set_history_for_test(const string& master_id, const string& epoch) {
	if (this->set_master_id(master_id) < 0) {
		return -1;
	}
	pthread_rwlock_wrlock(&this->_mutex_generations);
	const int r = this->_persist_generation(kReplSourceEpochKey, epoch);
	if (r == 0) {
		this->_source_epoch = epoch;
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}

vector<pair<string, string> > storage_rocksdb::left_stats_pairs() {
	vector<pair<string, string> > out;
	auto add = [&out](const string& k, const string& v) { out.push_back(make_pair(k, v)); };
	auto num = [](uint64_t n) { return boost::lexical_cast<string>(n); };
	// the guard: the state, always; the rest only while there is something to say (a frozen copy, a window in flight, a refusal)
	{
		const left_guard_status lg = this->get_left_guard_status();
		add("left_guard", lg.state == "ok" || lg.why.empty() ? lg.state : lg.state + ":" + lg.why);
		if (lg.state != "ok" || lg.fence_started || lg.marker_present || lg.gate_refused != 0 || lg.record_missing_tolerated || lg.foreign_record || !lg.identity_reason.empty()) {
			add("left_guard_fence_started", lg.fence_started ? "1" : "0");
			add("left_guard_marker", lg.marker_present ? lg.marker_state + " " + lg.marker_hid : string("-"));
			add("left_guard_marker_last_lsn", num(lg.marker_last_lsn));
			add("left_guard_copy_state", lg.record_present ? lg.record_kind : string("-"));
			add("left_guard_copy_state_missing_tolerated", lg.record_missing_tolerated ? "1" : "0");
			add("left_guard_copy_state_foreign", lg.foreign_record ? "1" : "0");
			add("left_guard_own_identity_unproven", lg.identity_reason.empty() ? string("-") : lg.identity_reason);
			add("left_guard_continuation_evidence", lg.continuation_block.empty() ? string("ok") : lg.continuation_block);
			add("left_guard_write_gate_closed", lg.gate_closed ? "1" : "0");
			add("left_guard_write_gate_refused", num(lg.gate_refused));
			add("left_guard_refused_role_master", num(lg.refused[left_guard::pt_role_master]));
			add("left_guard_refused_map", num(lg.refused[left_guard::pt_map_self_master]));
			add("left_guard_refused_local_read", num(lg.refused[left_guard::pt_local_read]));
		}
	}
	// the rejoin: only while there is something to say, so a node that never saw a window of this kind reports what it always did
	{
		const left_rejoin_status lr = this->get_left_rejoin_status();
		if (lr.grant_present || lr.installed_record || !lr.last_kind.empty() || lr.latch_active || lr.confirms_ok != 0
				|| lr.confirms_refused != 0 || !lr.exit_last.empty()) {
			add("left_rejoin_grant", lr.grant_present ? lr.grant_hid + " " + lr.grant_id + " " + (lr.grant_consumed ? "consumed" : (lr.grant_revoked ? "revoked" : "live")) : string("-"));
			add("left_rejoin_grant_expires_ms", num(lr.grant_expires_ms));
			add("left_rejoin_last", lr.last_kind.empty() ? string("-") : lr.last_kind + ":" + lr.last_reason);
			add("left_rejoin_attempts", num(lr.attempts));
			add("left_rejoin_installed", lr.installed_record ? lr.installed_hid + " " + lr.installed_grant_id + " " + lr.installed_from_epoch + " " + lr.installed_to_epoch + " " + lr.installed_copy_id : string("-"));
			add("left_rejoin_latch", lr.latch_active ? "1" : "0");
			add("left_rejoin_confirms_ok", num(lr.confirms_ok));
			add("left_rejoin_confirms_refused", num(lr.confirms_refused));
			add("left_rejoin_exit", lr.exit_last.empty() ? string("-") : lr.exit_last);
			add("left_rejoin_exits_released", num(lr.exits_released));
		}
	}
	return out;
}

storage_rocksdb::left_rejoin_status storage_rocksdb::get_left_rejoin_status() {
	left_rejoin_status s;
	pthread_mutex_lock(&this->_lr_mutex);
	s.grant_present = this->_lr_grant.present;
	s.grant_hid = this->_lr_grant.hid;
	s.grant_id = this->_lr_grant.grant_id;
	s.grant_expires_ms = this->_lr_grant.expires_ms;
	s.grant_revoked = this->_lr_grant.revoked;
	s.grant_consumed = this->_lr_grant.consumed;
	s.last_kind = this->_lr_last_kind;
	s.last_reason = this->_lr_last_reason;
	s.attempts = this->_lr_attempts;
	s.installed_count = this->_lr_installed_count;
	s.latch_active = this->_lr_latch_active && mono_ms() < this->_lr_latch_deadline_mono_ms;
	s.confirms_ok = this->_lr_confirms_ok;
	s.confirms_refused = this->_lr_confirms_refused;
	s.exit_last = this->_lr_exit_last;
	s.exits_released = this->_lr_exits_released;
	pthread_mutex_unlock(&this->_lr_mutex);
	left_rejoin::rejoin_record rr;
	if (this->_lr_read_h5(rr)) {
		s.installed_record = true;
		s.installed_hid = rr.hid;
		s.installed_grant_id = rr.grant_id;
		s.installed_from_epoch = rr.from_epoch;
		s.installed_to_epoch = rr.to_epoch;
		s.installed_copy_id = rr.new_copy_id;
	}
	return s;
}

}	// namespace flare
}	// namespace gree

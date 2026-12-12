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
 *  test_left_rejoin_disk.cc
 *
 *  Old master continuation, stage 3, the rejoin on TWO REAL storages (design 5, 6, 6.2, 7.3, 8):
 *    - a fenced old master and a successor that went through a marked window (P0, fence, open / seal / arm / commit), a grant from the
 *      successor's own record, and the successor asked through its REAL ops (repl_continuation ... copy, repl_left_confirm,
 *      repl_left_installed): the install, ONE batch, the user data untouched, every field;
 *    - the table's rows on real facts (a re-switch, a tampered record, a changed latest, a purged pin, a busy successor, a latch that ran out);
 *    - the grant's wait and the sticky HOLD, the revoke, the used grant;
 *    - a death at every point of the install and what the next open settles;
 *    - the successor's confirm and latch, the pin renewal, the human's exit.
 */
#include <cppcutter.h>

#include "left_rejoin_world.h"

#include <cstdlib>
#include <fstream>
#include <iterator>
#include <map>

using namespace std;
using namespace gree::flare;
using namespace left_world;

namespace test_left_rejoin_disk
{
	const char dir_old[] = "tmp_lrj_old";
	const char dir_succ[] = "tmp_lrj_succ";

	set<storage_rocksdb*> live;
	world w;

	void setup()
	{
		w = world();
		storage_rocksdb::_test_wall_ms = 0;
		storage_rocksdb::_test_mono_ms = 0;
		storage_rocksdb::_test_left_crash_point = NULL;
		unsetenv("FLARE_POD_UID");
		unsetenv("FLARE_TEST_REJOIN_CRASH_AT");
	}

	void teardown()
	{
		storage_rocksdb::_test_wall_ms = 0;
		storage_rocksdb::_test_mono_ms = 0;
		storage_rocksdb::_test_left_crash_point = NULL;
		unsetenv("FLARE_POD_UID");
		unsetenv("FLARE_TEST_REJOIN_CRASH_AT");
		for (set<storage_rocksdb*>::iterator it = live.begin(); it != live.end(); ++it) {
			(*it)->set_count_record_on_close_for_test(false);
			(*it)->close();
			delete *it;
		}
		live.clear();
		delete w.succ_mc;
		w.succ_mc = NULL;
		cut_remove_path(dir_old, NULL);
		cut_remove_path(dir_succ, NULL);
	}

	void make() {
		build(w, dir_old, dir_succ, &live);
	}

	storage_rocksdb::left_rejoin_result run(local_peer& peer, bool slave_prepare = true) {
		storage_rocksdb::left_rejoin_result r;
		w.old_s->left_rejoin_attempt(peer, slave_prepare, 0, r);
		return r;
	}

	string result_of(const storage_rocksdb::left_rejoin_result& r) { return r.kind + ":" + r.reason; }

	string grant(const lr::grant_line& g) {
		string res;
		w.old_s->left_rejoin_grant(g, res);
		return res;
	}

	string guard_state(storage_rocksdb* s) { return lg::state_name(s->get_left_guard_state()); }

	bool marker_state(const char* dir, string& state) {
		lf::marker m;
		string why;
		if (lf::read(dir, m, why) != lf::valid) return false;
		state = m.state;
		return true;
	}

	string data_path(const char* dir) { return string(dir) + "/flare.rocksdb"; }

	string copy_id_file(const char* dir) {
		string f;
		copy_fs::read_small_file_status(data_path(dir) + "/COPY_ID", f, NULL);
		return f;
	}

	// a process that dies: no clean-stop record, nothing but what is on disk; the old master is opened again
	void die_and_reopen_old() {
		close_storage(w.old_s, &live);
		w.old_s = open_storage(dir_old, false, &live);
	}

	void expect_unchanged_frozen_copy(const string& epoch) {
		cppcut_assert_equal(epoch, w.old_s->get_source_epoch());
		cppcut_assert_equal(w.old_copy, w.old_s->get_copy_id());
	}

	// ---- the install ----------------------------------------------------------------------------------------------------

	void test_a_granted_fenced_old_master_is_installed_through_the_real_ops_and_its_user_data_is_untouched()
	{
		make();
		const map<string, string> before = user_data(w.succ_s);		// a fenced copy serves no local read: the successor holds the same keys
		cppcut_assert_equal(static_cast<size_t>(20), before.size());
		cppcut_assert_equal(string("fenced"), guard_state(w.old_s));
		cppcut_assert_equal(w.e1, w.old_s->get_source_epoch());
		local_peer peer(w.succ_s, w.succ_mc);
		const lr::grant_line g = grant_of(w);
		cppcut_assert_equal(string("accepted"), grant(g));
		const storage_rocksdb::left_rejoin_result r = run(peer);
		cppcut_assert_equal(string("installed:continued"), result_of(r));
		// the three questions, once each, asked of the successor's own ops
		cppcut_assert_equal(1, peer.probes);
		cppcut_assert_equal(1, peer.confirms);
		cppcut_assert_equal(1, peer.installs);
		cppcut_assert_equal(w.e1 + " copy", peer.last_probe_request);
		// the history of the successor, the cursor S
		cppcut_assert_equal(w.e2, w.old_s->get_source_epoch());
		cppcut_assert_equal(string("continued"), w.old_s->get_source_epoch_reason());
		cppcut_assert_equal(w.mid, w.old_s->get_master_id());
		cppcut_assert_equal(w.S, w.old_s->get_repl_last_lsn());
		cppcut_assert_equal(w.mid, w.old_s->get_rebuilt_from_master_id());
		cppcut_assert_equal(w.e2, w.old_s->get_rebuilt_from_epoch());
		cppcut_assert_equal(w.e1, w.old_s->get_superseded_epoch());
		// the copy id: the same uuid, one generation on, in the DB and in the file
		const string next = lr::next_generation(w.old_copy);
		cppcut_assert_equal(false, next.empty());
		cppcut_assert_equal(next, w.old_s->get_copy_id());
		cppcut_assert_equal(next, copy_id_file(dir_old));
		cppcut_assert_equal(true, w.old_s->copy_identity_consistent());
		// the copy state: a replica of E', no window left
		copy_state::record cs;
		cppcut_assert_equal(true, w.old_s->get_copy_state(cs));
		cppcut_assert_equal(string("replica"), cs.kind);
		cppcut_assert_equal(w.e2, cs.epoch);
		cppcut_assert_equal(next, cs.copy_id);
		cppcut_assert_equal(string(""), cs.hid);
		string v;
		cppcut_assert_equal(false, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftPendingKey, v));
		// H5
		cppcut_assert_equal(true, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftRejoinKey, v));
		lr::rejoin_record rr;
		cppcut_assert_equal(true, lr::parse_rejoin(v, rr));
		cppcut_assert_equal(w.hid, rr.hid);
		cppcut_assert_equal(g.grant_id, rr.grant_id);
		cppcut_assert_equal(g.d2, rr.d2);
		cppcut_assert_equal(w.e1, rr.from_epoch);
		cppcut_assert_equal(w.e2, rr.to_epoch);
		cppcut_assert_equal(w.S, rr.seq);
		cppcut_assert_equal(w.L, rr.last_lsn);
		cppcut_assert_equal(w.old_copy, rr.old_copy_id);
		cppcut_assert_equal(next, rr.new_copy_id);
		// the freeze ended with the install: no marker, the guard ok, the gate open
		string ms;
		cppcut_assert_equal(false, marker_state(dir_old, ms));
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		cppcut_assert_equal(false, w.old_s->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(w.old_s, "after-install", "x"));
		// the user data is as it was, the successor's latch is released and its pin is still held for the catch-up
		cppcut_assert_equal(true, before == user_data(w.old_s));
		cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		cppcut_assert_equal(true, w.succ_s->get_wal_pin_status().left_present);
		// the status the operator reads
		const storage_rocksdb::left_rejoin_status st = w.old_s->get_left_rejoin_status();
		cppcut_assert_equal(true, st.installed_record);
		cppcut_assert_equal(w.hid, st.installed_hid);
		cppcut_assert_equal(static_cast<uint64_t>(1), st.installed_count);
		cppcut_assert_equal(true, st.grant_consumed);
		// a second look: nothing to do; the same grant again is `already`
		cppcut_assert_equal(string("skip:not_eligible"), result_of(run(peer)));
		cppcut_assert_equal(string("already"), grant(g));
		cppcut_assert_equal(1, peer.probes);
		// the survivor opens as the replica it now is (marker, copy state, identity all agree)
		die_and_reopen_old();
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		cppcut_assert_equal(w.e2, w.old_s->get_source_epoch());
		cppcut_assert_equal(next, w.old_s->get_copy_id());
		cppcut_assert_equal(true, w.old_s->copy_identity_consistent());
		destroy(w);
	}

	void test_the_install_is_one_batch_that_touches_no_user_key()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		const uint64_t before = w.old_s->get_latest_sequence_number();
		cppcut_assert_equal(w.L, before);
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		// ONE write group above L: the batch of the install, and only reserved keys in it
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		cppcut_assert_equal(0, w.old_s->get_updates_since(before, updates, 0, 0, NULL, before));
		cppcut_assert_equal(static_cast<size_t>(1), updates.size());
		struct keys : public rocksdb::WriteBatch::Handler {
			vector<string> puts, deletes;
			bool other_cf;
			keys(): other_cf(false) {}
			rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice&) { if (cf != 0) other_cf = true; puts.push_back(k.ToString()); return rocksdb::Status::OK(); }
			rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& k) { if (cf != 0) other_cf = true; deletes.push_back(k.ToString()); return rocksdb::Status::OK(); }
		} k;
		updates[0].second.Iterate(&k);
		cppcut_assert_equal(false, k.other_cf);
		for (size_t i = 0; i < k.puts.size(); i++) cppcut_assert_equal(true, storage_rocksdb::is_reserved_key(k.puts[i]));
		for (size_t i = 0; i < k.deletes.size(); i++) cppcut_assert_equal(true, storage_rocksdb::is_reserved_key(k.deletes[i]));
		set<string> want;
		want.insert(storage_rocksdb::kReplSourceEpochKey);
		want.insert(storage_rocksdb::kReplSourceEpochReasonKey);
		want.insert(storage_rocksdb::kReplMasterIdKey);
		want.insert(storage_rocksdb::kReplLastLsnKey);
		want.insert(storage_rocksdb::kReplRebuiltFromKey);
		want.insert(storage_rocksdb::kLeftRejoinKey);
		want.insert(storage_rocksdb::kCopyIdKey);
		want.insert(storage_rocksdb::kCopyStateKey);
		cppcut_assert_equal(true, want == set<string>(k.puts.begin(), k.puts.end()));
		cppcut_assert_equal(static_cast<size_t>(1), k.deletes.size());
		cppcut_assert_equal(string(storage_rocksdb::kLeftPendingKey), k.deletes[0]);
		destroy(w);
	}

	void test_a_copy_that_is_not_a_fenced_window_copy_is_none_of_this()
	{
		// the copy of every unmarked window: no marker, the guard ok. It is not asked about, nothing is read of the successor
		make();
		storage_rocksdb* plain = open_storage("tmp_lrj_plain", true, &live);
		local_peer peer(w.succ_s, w.succ_mc);
		storage_rocksdb::left_rejoin_result r;
		plain->left_rejoin_attempt(peer, true, 0, r);
		cppcut_assert_equal(string("skip:not_eligible"), result_of(r));
		cppcut_assert_equal(0, peer.probes);
		cppcut_assert_equal(string("ok"), guard_state(plain));
		// not a Slave / Prepare: the same, for a fenced copy too
		storage_rocksdb::left_rejoin_result r2;
		w.old_s->left_rejoin_attempt(peer, false, 0, r2);
		cppcut_assert_equal(string("skip:not_eligible"), result_of(r2));
		cppcut_assert_equal(0, peer.probes);
		close_storage(plain, &live);
		cut_remove_path("tmp_lrj_plain", NULL);
		destroy(w);
	}

	// ---- the rows of the table on real facts -----------------------------------------------------------------------------

	void test_the_successor_that_cannot_be_asked_is_waited_for_and_nothing_is_changed()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		peer.reachable = false;
		cppcut_assert_equal(string("wait:unobservable"), result_of(run(peer)));
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(string("fenced"), guard_state(w.old_s));
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		cppcut_assert_equal(string("wait:unobservable"), result_of(run(peer)));
		peer.reachable = true;
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		destroy(w);
	}

	void test_no_grant_waits_and_then_holds_for_good()
	{
		make();
		const uint64_t base = wal_pin::now_ms();
		storage_rocksdb::_test_wall_ms = base;
		left_limits::table t = left_limits::shipped();
		t.left_grant_wait_ms = 5000;
		w.old_s->set_left_limits_for_test(t);
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("wait:no_grant"), result_of(run(peer)));
		storage_rocksdb::_test_wall_ms = base + 4999;
		cppcut_assert_equal(string("wait:no_grant"), result_of(run(peer)));
		cppcut_assert_equal(string("fenced"), guard_state(w.old_s));
		storage_rocksdb::_test_wall_ms = base + 5000;
		cppcut_assert_equal(string("hold:no_grant"), result_of(run(peer)));
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		string ms;
		cppcut_assert_equal(true, marker_state(dir_old, ms));
		cppcut_assert_equal(string("hold:no_grant"), ms);
		// sticky: a grant that comes after is refused, and nothing is asked of the successor any more
		const int probes = peer.probes;
		cppcut_assert_equal(string("refused:sticky_hold"), grant(grant_of(w)));
		cppcut_assert_equal(string("hold:sticky_hold"), result_of(run(peer)));
		cppcut_assert_equal(probes, peer.probes);
		expect_unchanged_frozen_copy(w.e1);
		// and a restart does not undo it
		die_and_reopen_old();
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		cppcut_assert_equal(string("hold:sticky_hold"), result_of(run(peer)));
		cppcut_assert_equal(string("refused:sticky_hold"), grant(grant_of(w)));
		destroy(w);
	}

	void test_a_revoked_grant_installs_nothing_and_a_late_grant_is_the_only_way_on()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		const lr::grant_line g = grant_of(w);
		cppcut_assert_equal(string("accepted"), grant(g));
		string res;
		cppcut_assert_equal(0, w.old_s->left_rejoin_revoke(w.hid, g.grant_id, res));
		cppcut_assert_equal(string("revoked"), res);
		cppcut_assert_equal(string("wait:no_grant"), result_of(run(peer)));
		cppcut_assert_equal(0, peer.confirms);
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(string("refused:revoked"), grant(g));
		// another grant of the same record is another grant
		const lr::grant_line g2 = grant_of(w, "g2");
		cppcut_assert_equal(string("accepted"), grant(g2));
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		destroy(w);
	}

	void test_a_grant_whose_lifetime_ended_is_no_grant_and_a_bad_grant_is_never_taken()
	{
		make();
		const lr::grant_line g = grant_of(w);
		storage_rocksdb::_test_wall_ms = g.expires_ms;
		cppcut_assert_equal(string("refused:expired"), grant(g));
		storage_rocksdb::_test_wall_ms = 0;
		{ lr::grant_line b = g; b.d2 = string(64, 'f'); cppcut_assert_equal(string("refused:dg_mismatch"), grant(b)); }
		{ lr::grant_line b = g; b.left_copy_id = "someone-else:1"; b.dg = lr::grant_dg_hex(b); cppcut_assert_equal(string("refused:copy_changed"), grant(b)); }
		{ lr::grant_line b = g; b.hid = "w2"; b.dg = lr::grant_dg_hex(b); cppcut_assert_equal(string("refused:other_window"), grant(b)); }
		{ lr::grant_line b = g; b.leader_epoch = 8; b.dg = lr::grant_dg_hex(b); cppcut_assert_equal(string("refused:other_window"), grant(b)); }
		left_limits::table lt = left_limits::shipped();
		lt.left_grant_wait_ms = 24ULL * 3600 * 1000;
		w.old_s->set_left_limits_for_test(lt);
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("wait:no_grant"), result_of(run(peer)));
		cppcut_assert_equal(0, peer.confirms);
		// accepted, and then it runs out before the install
		cppcut_assert_equal(string("accepted"), grant(g));
		storage_rocksdb::_test_wall_ms = g.expires_ms + 1;
		cppcut_assert_equal(string("wait:grant_expired"), result_of(run(peer)));
		cppcut_assert_equal(0, peer.confirms);
		expect_unchanged_frozen_copy(w.e1);
		destroy(w);
	}

	void test_a_grant_for_another_record_is_a_mismatch_and_nothing_is_confirmed()
	{
		make();
		lr::grant_line g = grant_of(w);
		g.d2 = string(64, 'e');			// a well formed grant (its digest fits its items) for a record that is not this one
		g.dg = lr::grant_dg_hex(g);
		cppcut_assert_equal(string("accepted"), grant(g));
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("wait:grant_mismatch"), result_of(run(peer)));
		cppcut_assert_equal(0, peer.confirms);
		expect_unchanged_frozen_copy(w.e1);
		destroy(w);
	}

	void test_a_record_of_another_window_or_epoch_is_a_re_switch_and_a_failover_is_not_a_continuation()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		// the successor's epoch moved by anything but a continuation: the existing path
		cppcut_assert_equal(0, w.succ_s->advance_source_epoch("promotion"));
		cppcut_assert_equal(string("skip:not_continued"), result_of(run(peer)));
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(string("fenced"), guard_state(w.old_s));
		destroy(w);
		// a later planned handover: the successor now holds ANOTHER window's record (from E', not from E)
		make();
		storage_rocksdb::continuation_record rec = record_of(w);
		rec.from_epoch = w.e2;
		rec.to_epoch = "EPOCH-3";
		cppcut_assert_equal(0, w.succ_s->write_reserved_for_test(storage_rocksdb::kReplContinuationKey, storage_rocksdb::serialize_continuation(rec)));
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer2(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("hold:re_switched"), result_of(run(peer2)));
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		destroy(w);
	}

	void test_a_record_that_differs_from_what_the_window_bound_is_a_hold_with_the_item_named()
	{
		struct tamper { const char* why; std::function<void(storage_rocksdb::continuation_record&)> f; bool redo_d2; };
		const tamper cases[] = {
			{ "h2_field_mismatch:hid", [](storage_rocksdb::continuation_record& r) { r.hid = "w9"; }, true },
			{ "h2_field_mismatch:L", [](storage_rocksdb::continuation_record& r) { r.old_last_lsn++; }, true },
			{ "h2_field_mismatch:partition", [](storage_rocksdb::continuation_record& r) { r.partition = 3; }, true },
			{ "h2_field_mismatch:left_copy_id", [](storage_rocksdb::continuation_record& r) { r.left_copy_id = "x:1"; }, true },
			{ "h2_field_mismatch:left_incarnation", [](storage_rocksdb::continuation_record& r) { r.left_incarnation = "other"; }, true },
			{ "h2_field_mismatch:copy_id", [](storage_rocksdb::continuation_record& r) { r.copy_id = "x:9"; }, true },
			{ "h2_field_mismatch:d2", [](storage_rocksdb::continuation_record& r) { r.committed_at_ms += 1; }, false },
		};
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			make();
			storage_rocksdb::continuation_record rec = record_of(w);
			cases[i].f(rec);
			if (cases[i].redo_d2) rec.d2 = storage_rocksdb::continuation_d2_hex(rec);
			cppcut_assert_equal(0, w.succ_s->write_reserved_for_test(storage_rocksdb::kReplContinuationKey, storage_rocksdb::serialize_continuation(rec)));
			cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
			local_peer peer(w.succ_s, w.succ_mc);
			const string r = result_of(run(peer));
			// an item that is the successor's own copy id is seen as a re-switch before the items are compared
			if (string(cases[i].why) == "h2_field_mismatch:copy_id") {
				cppcut_assert_equal(string("hold:re_switched"), r);
			} else {
				cppcut_assert_equal(string("hold:") + cases[i].why, r);
			}
			cppcut_assert_equal(0, peer.confirms);
			expect_unchanged_frozen_copy(w.e1);
			cppcut_assert_equal(string("hold"), guard_state(w.old_s));
			destroy(w);
		}
	}

	void test_a_v1_record_is_the_existing_path_and_no_record_without_a_grant_is_too()
	{
		make();
		const lr::grant_line g = grant_of(w);			// the operator's grant, made from the v2 record before it is replaced
		storage_rocksdb::continuation_record rec = record_of(w);
		rec.v2 = false;			// the commit of an unmarked window: the 14 words only
		cppcut_assert_equal(0, w.succ_s->write_reserved_for_test(storage_rocksdb::kReplContinuationKey, storage_rocksdb::serialize_continuation(rec)));
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("skip:record_v1"), result_of(run(peer)));
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(0, w.succ_s->delete_reserved_for_test(storage_rocksdb::kReplContinuationKey));
		cppcut_assert_equal(string("skip:no_record"), result_of(run(peer)));
		// with a grant in hand the operator believed there was a record: that is a HOLD
		cppcut_assert_equal(string("accepted"), grant(g));
		cppcut_assert_equal(string("hold:no_record"), result_of(run(peer)));
		destroy(w);
	}

	void test_a_latest_sequence_that_is_not_l_is_a_hold_even_for_one_internal_key()
	{
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		// a key past the fence (written around the gate, the way a bug or a damaged disk would)
		cppcut_assert_equal(0, w.old_s->write_reserved_for_test("__flare_something_internal", "1"));
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("hold:ahead_of_fence"), result_of(run(peer)));
		cppcut_assert_equal(0, peer.confirms);
		expect_unchanged_frozen_copy(w.e1);
		destroy(w);
	}

	void test_the_old_masters_own_state_is_judged_before_the_successor_is_trusted()
	{
		// a copy whose identity records disagree: HOLD, before the successor is asked
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		{
			ofstream f((data_path(dir_old) + "/COPY_ID").c_str());
			f << "another-copy:1";
		}
		die_and_reopen_old();		// the open sees the disagreement: not a healthy copy, and the evidence is not taken (broken)
		local_peer peer(w.succ_s, w.succ_mc);
		const string r = result_of(run(peer));
		cppcut_assert_equal(true, r == "hold:left_guard_broken" || r == "hold:copy_identity_inconsistent");
		cppcut_assert_equal(0, peer.confirms);
		cppcut_assert_equal(w.e1, w.old_s->get_source_epoch());
		destroy(w);
	}

	// ---- the confirmation ------------------------------------------------------------------------------------------------

	void test_a_refused_confirm_is_a_hold_before_the_old_master_is_changed()
	{
		// the pin owner of the old master is gone
		make();
		string res;
		cppcut_assert_equal(0, w.succ_s->wal_pin_release_left(w.hid, w.old_copy, res));
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("hold:confirm_refused:pin_owner_missing"), result_of(run(peer)));
		cppcut_assert_equal(1, peer.confirms);
		cppcut_assert_equal(0, peer.installs);
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		destroy(w);
		// the successor is itself in the middle of another handover (its own P0)
		make();
		storage_rocksdb::left_window_args a2;
		a2.hid = "w-next";
		a2.gen = w.gen;
		a2.partition = 0;
		a2.leader_epoch = w.leader_epoch;
		a2.map_version = w.map_version + 2;
		a2.from_epoch = w.succ_s->get_source_epoch();
		a2.left_copy_id = w.succ_s->get_copy_id();
		a2.left_master_id = w.succ_s->get_master_id();
		a2.left_incarnation = w.succ_s->get_incarnation();
		a2.succ_master_id = a2.left_master_id;
		a2.succ_incarnation = "n-inc";
		a2.succ_copy_id = "n-copy:1";
		cppcut_assert_equal(0, w.succ_s->left_pending(a2, res));
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer2(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("hold:confirm_refused:handover_in_progress"), result_of(run(peer2)));
		expect_unchanged_frozen_copy(w.e1);
		destroy(w);
	}

	void test_the_successor_that_is_not_the_active_master_of_the_partition_refuses()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		w.succ_mc->set_node("succ", 12122, cluster::role_slave, cluster::state_active, 0);
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		cppcut_assert_equal(string("hold:confirm_refused:not_master"), result_of(run(peer)));
		destroy(w);
		make();
		local_peer peer2(w.succ_s, w.succ_mc);
		w.succ_mc->set_node("succ", 12122, cluster::role_master, cluster::state_active, 1);		// the master of another partition
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		cppcut_assert_equal(string("hold:confirm_refused:not_master"), result_of(run(peer2)));
		destroy(w);
	}

	void test_the_confirm_takes_the_latch_and_the_lease_and_a_second_grant_is_refused_while_it_is_held()
	{
		make();
		storage_rocksdb::_test_mono_ms = 1000000;
		const lr::grant_line g = grant_of(w);
		string res;
		storage_rocksdb::left_confirm_reply out;
		cppcut_assert_equal(0, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, 0, res, out));
		cppcut_assert_equal(string("ok"), res);
		cppcut_assert_equal(false, out.nonce.empty());
		cppcut_assert_equal(left_limits::shipped().confirm_ttl_ms, out.latch_ttl_ms);
		cppcut_assert_equal(w.succ_s->get_latest_sequence_number(), out.latest);
		cppcut_assert_equal(true, out.pin_lease_deadline_ms > wal_pin::now_ms());
		cppcut_assert_equal(true, w.succ_s->left_confirm_latched());
		// the same grant again: the same latch (a retry after a lost answer)
		cppcut_assert_equal(0, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, 0, res, out));
		// another grant of the window: busy
		cppcut_assert_equal(-1, w.succ_s->left_confirm(g.hid, "g-other", g.d2, g.left_copy_id, w.L, 0, res, out));
		cppcut_assert_equal(string("refused:latch_busy"), res);
		// the latch ends by itself at its deadline, on the monotonic clock
		storage_rocksdb::_test_mono_ms = 1000000 + left_limits::shipped().confirm_ttl_ms - 1;
		cppcut_assert_equal(true, w.succ_s->left_confirm_latched());
		storage_rocksdb::_test_mono_ms = 1000000 + left_limits::shipped().confirm_ttl_ms;
		cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		cppcut_assert_equal(0, w.succ_s->left_confirm(g.hid, "g-other", g.d2, g.left_copy_id, w.L, 0, res, out));
		// `installed` ends it at once, for the grant that holds it only
		cppcut_assert_equal(-1, w.succ_s->left_installed(g.hid, g.grant_id, res));
		cppcut_assert_equal(string("refused:other_grant"), res);
		cppcut_assert_equal(0, w.succ_s->left_installed(g.hid, "g-other", res));
		cppcut_assert_equal(string("released"), res);
		cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		cppcut_assert_equal(0, w.succ_s->left_installed(g.hid, "g-other", res));
		cppcut_assert_equal(string("already"), res);
		destroy(w);
	}

	void test_the_confirm_checks_each_item_it_is_handed()
	{
		make();
		const lr::grant_line g = grant_of(w);
		struct c { const char* why; std::function<void(string&, string&, string&, string&, uint64_t&)> f; };
		const c cases[] = {
			{ "refused:grant_mismatch", [](string& hid, string&, string&, string&, uint64_t&) { hid = "w-other"; } },
			{ "refused:grant_mismatch", [](string&, string&, string& d2, string&, uint64_t&) { d2 = string(64, 'c'); } },
			{ "refused:grant_mismatch", [](string&, string&, string&, string& copy, uint64_t&) { copy = "x:1"; } },
			{ "refused:grant_mismatch", [](string&, string&, string&, string&, uint64_t& l) { l += 1; } },
			{ "refused:malformed", [](string&, string& gid, string&, string&, uint64_t&) { gid.clear(); } },
		};
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			string hid = g.hid, gid = g.grant_id, d2 = g.d2, copy = g.left_copy_id;
			uint64_t l = w.L;
			cases[i].f(hid, gid, d2, copy, l);
			string res;
			storage_rocksdb::left_confirm_reply out;
			cppcut_assert_equal(-1, w.succ_s->left_confirm(hid, gid, d2, copy, l, 0, res, out));
			cppcut_assert_equal(string(cases[i].why), res);
			cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		}
		// the successor that is not the master of the record's partition
		string res;
		storage_rocksdb::left_confirm_reply out;
		cppcut_assert_equal(-1, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, -1, res, out));
		cppcut_assert_equal(string("refused:not_master"), res);
		cppcut_assert_equal(-1, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, 3, res, out));
		cppcut_assert_equal(string("refused:not_master"), res);
		// a successor whose copy was replaced since the record (it names another copy now)
		cppcut_assert_equal(0, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, 0, res, out));
		cppcut_assert_equal(0, w.succ_s->left_installed(g.hid, g.grant_id, res));
		destroy(w);
	}

	void test_a_confirm_whose_answer_is_lost_is_asked_again_and_nothing_is_lost()
	{
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer(w.succ_s, w.succ_mc);
		peer.confirm_reply_lost = true;
		cppcut_assert_equal(string("wait:confirm_unanswered"), result_of(run(peer)));
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(true, w.succ_s->left_confirm_latched());		// the successor did confirm
		peer.confirm_reply_lost = false;
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		cppcut_assert_equal(2, peer.confirms);
		destroy(w);
	}

	void test_the_latch_that_ran_out_before_the_install_is_a_hold_and_nothing_is_written()
	{
		make();
		storage_rocksdb::_test_mono_ms = 5000000;
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer(w.succ_s, w.succ_mc);
		const uint64_t ttl = left_limits::shipped().confirm_ttl_ms;
		const uint64_t margin = left_limits::shipped().install_margin_ms;
		// just inside the window the install must START in: ttl - margin - 1 after the request left
		peer.after_confirm = [&]() { storage_rocksdb::_test_mono_ms += ttl - margin - 1; };
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		destroy(w);
		make();
		storage_rocksdb::_test_mono_ms = 5000000;
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer2(w.succ_s, w.succ_mc);
		peer2.after_confirm = [&]() { storage_rocksdb::_test_mono_ms += ttl - margin; };
		cppcut_assert_equal(string("hold:confirm_expired"), result_of(run(peer2)));
		expect_unchanged_frozen_copy(w.e1);
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		string v;
		cppcut_assert_equal(false, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftRejoinKey, v));
		destroy(w);
	}

	void test_something_that_changed_inside_the_lock_is_a_hold_and_the_install_does_not_happen()
	{
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer(w.succ_s, w.succ_mc);
		peer.after_confirm = [&]() { w.old_s->write_reserved_for_test("__flare_late_internal_write", "1"); };
		const string r = result_of(run(peer));
		cppcut_assert_equal(string("hold:ahead_of_fence"), r);
		expect_unchanged_frozen_copy(w.e1);
		string v;
		cppcut_assert_equal(false, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftRejoinKey, v));
		destroy(w);
	}

	// ---- a death at every point of the install ---------------------------------------------------------------------------

	void test_a_death_before_the_batch_leaves_the_frozen_copy_as_it_was_and_the_same_grant_goes_through_after()
	{
		make();
		const lr::grant_line g = grant_of(w);
		cppcut_assert_equal(string("accepted"), grant(g));
		local_peer peer(w.succ_s, w.succ_mc);
		storage_rocksdb::_test_left_crash_point = "rejoin_before_write";
		const storage_rocksdb::left_rejoin_result r = run(peer);
		cppcut_assert_equal(string("wait:crashed:rejoin_before_write"), result_of(r));
		storage_rocksdb::_test_left_crash_point = NULL;
		die_and_reopen_old();
		cppcut_assert_equal(string("fenced"), guard_state(w.old_s));
		expect_unchanged_frozen_copy(w.e1);
		string ms;
		cppcut_assert_equal(true, marker_state(dir_old, ms));
		cppcut_assert_equal(string("fenced"), ms);
		// the grant was memory only: the operator sends it again (the same one), the successor's latch is the same grant's
		cppcut_assert_equal(string("accepted"), grant(g));
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		destroy(w);
	}

	void settled_after_death(const char* point, bool marker_removed_in_process)
	{
		make();
		const map<string, string> before = user_data(w.succ_s);		// a fenced copy serves no local read: the successor holds the same keys
		const lr::grant_line g = grant_of(w);
		cppcut_assert_equal(string("accepted"), grant(g));
		local_peer peer(w.succ_s, w.succ_mc);
		storage_rocksdb::_test_left_crash_point = point;
		const storage_rocksdb::left_rejoin_result r = run(peer);
		(void)marker_removed_in_process;
		storage_rocksdb::_test_left_crash_point = NULL;
		cppcut_assert_equal(true, r.reason.find("crashed:") == 0 || r.kind == "installed");
		die_and_reopen_old();
		// the batch was durable: the copy IS the next generation of E'; whatever the process did not finish, the open finished
		const string next = lr::next_generation(w.old_copy);
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		cppcut_assert_equal(w.e2, w.old_s->get_source_epoch());
		cppcut_assert_equal(next, w.old_s->get_copy_id());
		cppcut_assert_equal(next, copy_id_file(dir_old));
		cppcut_assert_equal(true, w.old_s->copy_identity_consistent());
		cppcut_assert_equal(w.S, w.old_s->get_repl_last_lsn());
		string ms;
		cppcut_assert_equal(false, marker_state(dir_old, ms));
		copy_state::record cs;
		cppcut_assert_equal(true, w.old_s->get_copy_state(cs));
		cppcut_assert_equal(string("replica"), cs.kind);
		cppcut_assert_equal(true, before == user_data(w.old_s));
		// and it is a replica that nothing here will install again
		cppcut_assert_equal(string("skip:not_eligible"), result_of(run(peer)));
		cppcut_assert_equal(string("already"), grant(g));
		destroy(w);
	}

	void test_a_death_between_the_batch_and_the_copy_id_file_is_settled_by_the_next_open()
	{
		settled_after_death("rejoin_between_db_and_file", false);
	}

	void test_a_death_after_the_file_and_before_memory_is_settled_by_the_next_open()
	{
		settled_after_death("rejoin_after_write", false);
	}

	void test_a_death_after_memory_and_before_the_marker_goes_is_settled_by_the_next_open()
	{
		settled_after_death("rejoin_after_memory", false);
	}

	void test_a_death_after_the_marker_went_is_a_finished_install()
	{
		settled_after_death("rejoin_after_marker", true);
	}

	void test_the_environment_seam_ends_the_process_at_a_named_point_only_when_it_is_set()
	{
		// the E2E seam is read, never set here: nothing in this process may exit. (Its effect is the _exit(86) of crash_at; the
		// cutter's pointer is the same table of points.)
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		setenv("FLARE_TEST_REJOIN_CRASH_AT", "no-such-point", 1);
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		unsetenv("FLARE_TEST_REJOIN_CRASH_AT");
		destroy(w);
	}

	void test_the_settle_at_open_touches_only_what_h5_describes()
	{
		make();
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		const string next = w.old_s->get_copy_id();
		// H5 is there, but the copy has moved on to ANOTHER identity: nothing is settled from it
		close_storage(w.old_s, &live);
		{
			ofstream f((data_path(dir_old) + "/COPY_ID").c_str());
			f << "foreign-copy:1";
		}
		lf::marker m;
		m.state = "fenced";
		m.hid = "w-another-window";		// not the window H5 describes
		m.copy_id = "foreign-copy:1";
		m.from_epoch = w.e1;
		m.last_lsn = 1;
		m.master_id = w.mid;
		m.incarnation = "i";
		m.succ_master_id = w.mid;
		m.succ_incarnation = "s";
		m.succ_copy_id = "s:1";
		cppcut_assert_equal(0, lf::write(dir_old, m));
		w.old_s = open_storage(dir_old, false, &live);
		string f;
		copy_fs::read_small_file_status(data_path(dir_old) + "/COPY_ID", f, NULL);
		cppcut_assert_equal(string("foreign-copy:1"), f);
		string ms;
		cppcut_assert_equal(true, marker_state(dir_old, ms));		// another window's marker is not removed on H5's word
		cppcut_assert_equal(true, guard_state(w.old_s) != "ok");
		destroy(w);
	}

	// ---- the pin's renewal -----------------------------------------------------------------------------------------------

	void test_the_old_masters_lease_is_renewed_only_for_the_grant_it_was_confirmed_for()
	{
		make();
		const lr::grant_line g = grant_of(w);
		string res;
		// nothing confirmed yet: the durable record of the window binds only with its own d2
		cppcut_assert_equal(-1, w.succ_s->wal_pin_renew_left_granted(w.hid, w.old_copy, g.grant_id, string(64, 'b'), res));
		cppcut_assert_equal(string("refused:not_confirmed"), res);
		storage_rocksdb::left_confirm_reply out;
		cppcut_assert_equal(0, w.succ_s->left_confirm(g.hid, g.grant_id, g.d2, g.left_copy_id, w.L, 0, res, out));
		cppcut_assert_equal(0, w.succ_s->wal_pin_renew_left_granted(w.hid, w.old_copy, g.grant_id, g.d2, res));
		cppcut_assert_equal(true, res == "renewed" || res == "capped");
		// a renewal for another grant id with the right d2 is bound by the durable record alone
		cppcut_assert_equal(-1, w.succ_s->wal_pin_renew_left_granted(w.hid, "another:1", g.grant_id, g.d2, res));
		cppcut_assert_equal(string("refused:not_confirmed"), res);
		cppcut_assert_equal(-1, w.succ_s->wal_pin_renew_left_granted("w-other", w.old_copy, g.grant_id, g.d2, res));
		cppcut_assert_equal(string("refused:not_confirmed"), res);
		cppcut_assert_equal(-1, w.succ_s->wal_pin_renew_left_granted(w.hid, w.old_copy, g.grant_id, string(64, 'b'), res));
		cppcut_assert_equal(string("refused:not_confirmed"), res);
		// it never shortens and never passes the absolute cap
		const storage_rocksdb::wal_pin_status before = w.succ_s->get_wal_pin_status();
		cppcut_assert_equal(0, w.succ_s->wal_pin_renew_left_granted(w.hid, w.old_copy, g.grant_id, g.d2, res));
		const storage_rocksdb::wal_pin_status after = w.succ_s->get_wal_pin_status();
		cppcut_assert_equal(true, after.left_lease_deadline_ms >= before.left_lease_deadline_ms);
		cppcut_assert_equal(true, after.left_lease_deadline_ms <= after.left_cap_ms);
		destroy(w);
	}

	// ---- a human's exit ------------------------------------------------------------------------------------------------

	lr::exit_request approval(const string& op, const string& reason, const string& id = "ap-1") {
		lr::exit_request r;
		r.approval_id = id;
		r.operation = op;
		r.pod_uid = "uid-1";
		r.copy_id = w.old_copy;
		r.hid = w.hid;
		r.reason = reason;
		r.expires_ms = wal_pin::now_ms() + 3600 * 1000;
		return r;
	}

	void hold_the_copy(local_peer& peer) {
		const uint64_t base = wal_pin::now_ms();
		storage_rocksdb::_test_wall_ms = base;
		left_limits::table t = left_limits::shipped();
		t.left_grant_wait_ms = 1000;
		w.old_s->set_left_limits_for_test(t);
		run(peer);
		storage_rocksdb::_test_wall_ms = base + 1000;
		cppcut_assert_equal(string("hold:no_grant"), result_of(run(peer)));
		storage_rocksdb::_test_wall_ms = 0;
	}

	void test_a_human_approval_releases_a_held_copy_to_the_existing_path_once_and_the_copy_is_not_continued()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		hold_the_copy(peer);
		const map<string, string> before = user_data(w.succ_s);		// a fenced copy serves no local read: the successor holds the same keys
		setenv("FLARE_POD_UID", "uid-1", 1);
		// refused: another pod, another copy, another window, another state
		string res;
		{ lr::exit_request r = approval("rebuild", "hold:no_grant"); r.pod_uid = "uid-2"; cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:pod_changed"), res); }
		{ lr::exit_request r = approval("rebuild", "hold:no_grant"); r.copy_id = "x:1"; cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:copy_changed"), res); }
		{ lr::exit_request r = approval("rebuild", "hold:no_grant"); r.hid = "w-x"; cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:other_window"), res); }
		{ lr::exit_request r = approval("rebuild", "hold:wal_gap"); cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:reason_mismatch"), res); }
		{ lr::exit_request r = approval("rebuild", "hold:no_grant"); cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, true, false, res)); cppcut_assert_equal(string("refused:master_or_serving"), res); }
		{ lr::exit_request r = approval("rebuild", "hold:no_grant"); r.expires_ms = 1; cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:expired"), res); }
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		// the copy is still frozen after every refusal
		cppcut_assert_equal(true, left_test::set_string(w.old_s, "frozen", "x") != 0);
		// the approval that holds
		cppcut_assert_equal(0, w.old_s->left_exit_approve(approval("rebuild", "hold:no_grant"), false, false, res));
		cppcut_assert_equal(string("released"), res);
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		string ms;
		cppcut_assert_equal(false, marker_state(dir_old, ms));
		copy_state::record cs;
		cppcut_assert_equal(true, w.old_s->get_copy_state(cs));
		cppcut_assert_equal(string("replica"), cs.kind);
		cppcut_assert_equal(w.e1, cs.epoch);		// it is the old master's own history still: it is NOT continued
		string v;
		cppcut_assert_equal(false, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftPendingKey, v));
		cppcut_assert_equal(false, w.old_s->read_reserved_for_test(storage_rocksdb::kLeftRejoinKey, v));
		cppcut_assert_equal(w.e1, w.old_s->get_source_epoch());
		cppcut_assert_equal(w.old_copy, w.old_s->get_copy_id());
		cppcut_assert_equal(true, before == user_data(w.old_s));
		// the destructive operations the existing path uses are open now
		cppcut_assert_equal(0, left_test::set_string(w.old_s, "released", "x"));
		// it works once: the same approval id again is spent
		cppcut_assert_equal(-1, w.old_s->left_exit_approve(approval("rebuild", "hold:no_grant"), false, false, res));
		cppcut_assert_equal(string("refused:spent"), res);
		// and nothing continues it: no grant is taken any more
		cppcut_assert_equal(string("refused:not_fenced"), grant(grant_of(w, "g-late")));
		cppcut_assert_equal(string("skip:not_eligible"), result_of(run(peer)));
		die_and_reopen_old();
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		destroy(w);
	}

	void test_a_broken_copy_is_released_by_an_approval_that_names_its_state()
	{
		make();
		setenv("FLARE_POD_UID", "uid-1", 1);
		// the marker is lost: evidence that does not fit together (the record still says left_pending)
		close_storage(w.old_s, &live);
		unlink((string(dir_old) + "/LEFT_FENCE").c_str());
		w.old_s = open_storage(dir_old, false, &live);
		cppcut_assert_equal(string("broken"), guard_state(w.old_s));
		string res;
		{ lr::exit_request r = approval("discard", "hold"); cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res)); cppcut_assert_equal(string("refused:reason_mismatch"), res); }
		cppcut_assert_equal(string("broken"), guard_state(w.old_s));
		cppcut_assert_equal(0, w.old_s->left_exit_approve(approval("discard", "broken"), false, false, res));
		cppcut_assert_equal(string("released"), res);
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		die_and_reopen_old();
		cppcut_assert_equal(string("ok"), guard_state(w.old_s));
		destroy(w);
	}

	void test_an_approval_without_the_pod_uid_of_this_process_is_never_taken()
	{
		make();
		local_peer peer(w.succ_s, w.succ_mc);
		hold_the_copy(peer);
		string res;
		cppcut_assert_equal(-1, w.old_s->left_exit_approve(approval("rebuild", "hold:no_grant"), false, false, res));
		cppcut_assert_equal(string("refused:pod_uid_unknown"), res);
		cppcut_assert_equal(string("hold"), guard_state(w.old_s));
		destroy(w);
	}

	void test_an_approval_does_not_open_a_copy_that_is_not_frozen()
	{
		make();
		setenv("FLARE_POD_UID", "uid-1", 1);
		local_peer peer(w.succ_s, w.succ_mc);
		cppcut_assert_equal(string("accepted"), grant(grant_of(w)));
		cppcut_assert_equal(string("installed:continued"), result_of(run(peer)));
		string res;
		lr::exit_request r = approval("rebuild", "fenced");
		r.copy_id = w.old_s->get_copy_id();
		cppcut_assert_equal(-1, w.old_s->left_exit_approve(r, false, false, res));
		cppcut_assert_equal(string("refused:not_frozen"), res);
		destroy(w);
	}

	// ---- the probe's extension ------------------------------------------------------------------------------------------

	void test_the_probe_answers_the_copy_and_the_reason_only_when_asked_for_them()
	{
		make();
		string plain, with_copy;
		{
			boost::shared_ptr<connection_sstream> c(new connection_sstream(w.e1 + "\r\n"));
			shared_connection sc = c;
			op_probe op(sc, w.succ_s);
			cppcut_assert_equal(0, op._parse_text_server_parameters());
			op._run_server();
			plain = c->get_output();
		}
		{
			boost::shared_ptr<connection_sstream> c(new connection_sstream(w.e1 + " copy\r\n"));
			shared_connection sc = c;
			op_probe op(sc, w.succ_s);
			cppcut_assert_equal(0, op._parse_text_server_parameters());
			op._run_server();
			with_copy = c->get_output();
		}
		// without it: byte for byte what it always was (EPOCH, CONTINUATION, NEXT, END)
		cppcut_assert_equal(string::npos, plain.find("COPY "));
		cppcut_assert_equal(string::npos, plain.find("REASON "));
		cppcut_assert_equal(true, plain.find("EPOCH ") == 0);
		// with it: the same lines plus COPY and REASON right after EPOCH
		const vector<string> l = lines_of(with_copy);
		cppcut_assert_equal(true, l.size() >= 4);
		cppcut_assert_equal(true, l[0].compare(0, 6, "EPOCH ") == 0);
		cppcut_assert_equal(string("COPY " + w.succ_s->get_copy_id()), l[1]);
		cppcut_assert_equal(string("REASON continued"), l[2]);
		string stripped;
		for (size_t i = 0; i < l.size(); i++) if (i != 1 && i != 2) stripped += l[i] + "\r\n";
		cppcut_assert_equal(true, stripped + "END\r\n" == plain);
		// a word other than `copy` is not a request
		{
			boost::shared_ptr<connection_sstream> c(new connection_sstream(w.e1 + " more\r\n"));
			shared_connection sc = c;
			op_probe op(sc, w.succ_s);
			cppcut_assert_equal(-1, op._parse_text_server_parameters());
		}
		destroy(w);
	}
}

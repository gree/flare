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
 *  test_left_rejoin.cc
 *
 *  Old master continuation, stage 3: the PURE rules of the rejoin (left_rejoin.h, design 5, 6, 6.2, 8.2):
 *    - the decision table D0..D18, one test per row and its reasons, and the count that says `continue` is
 *      reached by exactly one combination of facts (every subset of broken rows over the passing baseline);
 *    - check_grant (the old master's look at a grant line), decide_confirm (the successor's H4), the H5 record,
 *      check_exit (a human's approval for a frozen copy).
 *  No disk, no socket, no clock.
 */
#include <cppcutter.h>

#include <left_rejoin.h>
#include <left_limits.h>
#include <left_digest.h>

#include <functional>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace lr = gree::flare::left_rejoin;

namespace test_left_rejoin
{
	const string kD2(64, 'a');

	// the facts under which the table says `continue`: every row holds
	lr::inputs pass() {
		lr::inputs in;
		in.slave_prepare = true;
		in.gd = lr::g_fenced;
		in.own.copy_id = "cid-1:3";
		in.own.master_id = "mid";
		in.own.incarnation = "inc-old";
		in.own.epoch = "E1";
		in.own.identity_consistent = true;
		in.own.copy_unhealthy = false;
		in.own.latest = 100;
		in.own.boundary_known = true;
		in.own.l_is_boundary = true;
		in.own.assigned_partition = 2;
		in.own.marker_leader_epoch = 7;
		in.m.complete = true;
		in.m.stable = true;
		in.m.epoch = "E2";
		in.m.incarnation = "inc-s";
		in.m.master_id = "mid";
		in.m.copy_id = "scid:1";
		in.m.epoch_reason = "continued";
		in.m.rec = lr::master_view::rec_present;
		in.m.latest = 150;
		in.m.next_known = true;
		in.m.next_base = 131;
		in.rec.v2 = true;
		in.rec.hid = "h1";
		in.rec.partition = 2;
		in.rec.gen = 5;
		in.rec.from_epoch = "E1";
		in.rec.to_epoch = "E2";
		in.rec.master_id = "mid";
		in.rec.incarnation = "inc-s";
		in.rec.copy_id = "scid:1";
		in.rec.left_copy_id = "cid-1:3";
		in.rec.left_master_id = "mid";
		in.rec.left_incarnation = "inc-old";
		in.rec.seq = 130;
		in.rec.last_lsn = 100;
		in.rec.committed_at_ms = 1000;
		in.rec.d2 = kD2;
		in.marker.present = true;
		in.marker.state = "fenced";
		in.marker.hid = "h1";
		in.marker.partition = 2;
		in.marker.last_lsn = 100;
		in.marker.copy_id = "cid-1:3";
		in.grant.present = true;
		in.grant.hid = "h1";
		in.grant.grant_id = "g1";
		in.grant.d2 = kD2;
		in.grant.left_copy_id = "cid-1:3";
		in.grant.leader_epoch = 7;
		in.grant.map_version = 9;
		in.grant.expires_ms = 5000;
		in.now_ms = 2000;
		in.wait_since_ms = 1500;
		in.grant_wait_ms = 600000;
		in.rejoin_max_ms = 21600000;
		in.confirm.st = lr::confirm_view::ok;
		in.lock.under_lock = true;
		return in;
	}

	void expect(const lr::inputs& in, lr::kind k, const string& reason) {
		const lr::decision d = lr::decide_left_copy(in);
		cppcut_assert_equal(string(lr::kind_name(k)) + ":" + reason, string(lr::kind_name(d.k)) + ":" + d.reason);
	}

	// ---- the rows, one by one ----------------------------------------------------------------------------------------

	void test_the_baseline_continues()
	{
		expect(pass(), lr::k_continue, "continued");
	}

	void test_d0_an_unmarked_or_not_prepared_copy_is_none_of_this_features_business()
	{
		lr::inputs in = pass();
		in.slave_prepare = false;
		expect(in, lr::k_skip, "not_eligible");
		in = pass();
		in.gd = lr::g_ok;		// no window evidence at all: the copy of every unmarked window
		expect(in, lr::k_skip, "not_eligible");
		// ... whatever else is true of it
		in.m.complete = false;
		in.own.identity_consistent = false;
		expect(in, lr::k_skip, "not_eligible");
	}

	void test_d1_an_unhealthy_copy_is_skipped_and_an_inconsistent_identity_is_a_hold()
	{
		lr::inputs in = pass();
		in.own.copy_unhealthy = true;
		expect(in, lr::k_skip, "copy_unhealthy");
		in = pass();
		in.own.identity_consistent = false;
		expect(in, lr::k_hold, "copy_identity_inconsistent");
	}

	void test_d2_the_same_epoch_is_the_ordinary_follow()
	{
		lr::inputs in = pass();
		in.m.epoch = in.own.epoch;
		expect(in, lr::k_skip, "same_epoch");
		// an unread master says nothing about the epoch: that is D3
		in.m.complete = false;
		expect(in, lr::k_wait, "unobservable");
	}

	void test_d3_a_master_that_is_not_read_in_full_or_changed_between_the_reads_is_waited_for()
	{
		lr::inputs in = pass();
		in.m.complete = false;
		expect(in, lr::k_wait, "unobservable");
		in = pass();
		in.m.stable = false;
		expect(in, lr::k_wait, "unobservable");
		in = pass();
		in.m.incarnation.clear();
		expect(in, lr::k_wait, "unobservable");
		in = pass();
		in.m.master_id.clear();
		expect(in, lr::k_wait, "unobservable");
		in = pass();
		in.m.epoch_reason.clear();
		expect(in, lr::k_wait, "unobservable");
	}

	void test_d4_an_epoch_that_did_not_come_from_a_continuation_is_not_continued()
	{
		const char* const reasons[] = { "promotion", "failover", "new", "bulk", "seed", "rebuild" };
		for (size_t i = 0; i < sizeof(reasons) / sizeof(reasons[0]); i++) {
			lr::inputs in = pass();
			in.m.epoch_reason = reasons[i];
			expect(in, lr::k_skip, "not_continued");
		}
	}

	void test_d5_no_record_is_skip_without_a_grant_and_hold_with_one()
	{
		lr::inputs in = pass();
		in.m.rec = lr::master_view::rec_absent;
		in.grant.present = false;
		expect(in, lr::k_skip, "no_record");
		in.m.rec = lr::master_view::rec_unreadable;
		expect(in, lr::k_skip, "no_record");
		in.grant.present = true;
		expect(in, lr::k_hold, "no_record");
		in.m.rec = lr::master_view::rec_absent;
		expect(in, lr::k_hold, "no_record");
	}

	void test_d5_a_record_of_another_history_or_a_later_switch_is_a_re_switch()
	{
		lr::inputs in = pass();
		in.m.rec = lr::master_view::rec_other_from_epoch;
		expect(in, lr::k_hold, "re_switched");
		in.m.rec = lr::master_view::rec_stale;
		expect(in, lr::k_hold, "re_switched");
		// the parsed record against the master that answers now, item by item
		in = pass();
		in.rec.to_epoch = "E3";
		expect(in, lr::k_hold, "re_switched");
		in = pass();
		in.rec.master_id = "other";
		expect(in, lr::k_hold, "re_switched");
		in = pass();
		in.rec.incarnation = "inc-x";
		expect(in, lr::k_hold, "re_switched");
		in = pass();
		in.rec.copy_id = "scid:2";			// the successor's copy was replaced
		expect(in, lr::k_hold, "re_switched");
		in = pass();
		in.m.copy_id.clear();				// the master did not say which copy it is: not provable
		expect(in, lr::k_hold, "re_switched");
		in = pass();
		in.rec.from_epoch = "E0";			// not the history this copy left
		expect(in, lr::k_hold, "re_switched");
	}

	void test_d6_a_v1_record_is_the_existing_path()
	{
		lr::inputs in = pass();
		in.rec.v2 = false;
		in.rec.copy_id.clear();				// a v1 record has no copy_id': that is not a re-switch
		in.rec.left_copy_id.clear();
		expect(in, lr::k_skip, "record_v1");
	}

	void test_d7_a_record_that_does_not_hold_up_is_a_hold_with_its_own_reason()
	{
		const char* const whys[] = { "h2_field_mismatch:L", "h2_field_mismatch:master_id", "chain_broken:d2", "chain_broken:d01",
			"not_completed", "not_caught_up", "h2_field_mismatch:committed_at_ms" };
		for (size_t i = 0; i < sizeof(whys) / sizeof(whys[0]); i++) {
			lr::inputs in = pass();
			in.rec.check = whys[i];
			expect(in, lr::k_hold, whys[i]);
		}
		lr::inputs in = pass();
		in.rec.seq = 0;
		expect(in, lr::k_hold, "bad_record");
		in = pass();
		in.rec.last_lsn = 0;
		expect(in, lr::k_hold, "bad_record");
	}

	void test_d8_the_same_sequence_in_another_copy_is_a_hold()
	{
		lr::inputs in = pass();
		in.rec.left_copy_id = "cid-1:2";		// the generation counts
		expect(in, lr::k_hold, "identity_mismatch");
		in = pass();
		in.rec.left_copy_id = "other:3";
		expect(in, lr::k_hold, "identity_mismatch");
		in = pass();
		in.rec.left_master_id = "other";
		expect(in, lr::k_hold, "identity_mismatch");
		in = pass();
		in.rec.left_incarnation = "inc-x";
		expect(in, lr::k_hold, "identity_mismatch");
	}

	void test_d9_the_marker_and_the_window_must_be_the_records()
	{
		lr::inputs in = pass();
		in.gd = lr::g_broken;
		expect(in, lr::k_hold, "left_guard_broken");
		in.gd = lr::g_unknown;
		expect(in, lr::k_hold, "left_guard_broken");
		in.gd = lr::g_undecided;
		expect(in, lr::k_hold, "left_guard_broken");
		in = pass();
		in.marker.present = false;			// the marker is gone while the guard still says fenced
		expect(in, lr::k_hold, "left_guard_broken");
		in = pass();
		in.gd = lr::g_hold;
		in.marker.state = "hold:no_grant";
		expect(in, lr::k_hold, "sticky_hold");
		in = pass();
		in.marker.state = "hold:wal_gap";
		expect(in, lr::k_hold, "sticky_hold");
		in = pass();
		in.marker.state = "pending";
		expect(in, lr::k_hold, "no_left_fence");
		in = pass();
		in.marker.hid = "h0";
		expect(in, lr::k_hold, "other_window");
		in = pass();
		in.own.assigned_partition = 3;
		expect(in, lr::k_hold, "other_partition");
		in = pass();
		in.own.assigned_partition = -1;
		expect(in, lr::k_hold, "other_partition");
		in = pass();
		in.marker.partition = 4;
		expect(in, lr::k_hold, "other_partition");
		in = pass();
		in.marker.last_lsn = 99;
		expect(in, lr::k_hold, "no_left_fence");
		in = pass();
		in.marker.copy_id = "other:1";
		expect(in, lr::k_hold, "no_left_fence");
	}

	void test_d10_no_grant_waits_and_then_holds_for_good()
	{
		lr::inputs in = pass();
		in.grant.present = false;
		expect(in, lr::k_wait, "no_grant");
		// the wait is bounded by left_grant_wait_ms counted from when it began
		in.now_ms = 1000000;
		in.wait_since_ms = in.now_ms - 599999;
		expect(in, lr::k_wait, "no_grant");
		in.wait_since_ms = in.now_ms - 600000;
		expect(in, lr::k_hold, "no_grant");
		// a wait that never began does not run out
		in.wait_since_ms = 0;
		expect(in, lr::k_wait, "no_grant");
	}

	void test_d10_a_grant_that_is_used_revoked_late_or_not_this_records_is_no_grant()
	{
		lr::inputs in = pass();
		in.grant.consumed = true;
		expect(in, lr::k_wait, "no_grant");
		in = pass();
		in.grant.revoked = true;
		expect(in, lr::k_wait, "no_grant");
		in = pass();
		in.now_ms = in.grant.expires_ms;		// the lifetime ended
		expect(in, lr::k_wait, "grant_expired");
		in.wait_since_ms = 1;
		in.grant_wait_ms = 100;
		expect(in, lr::k_hold, "grant_expired");
		in = pass();
		in.grant.hid = "h0";
		expect(in, lr::k_wait, "grant_mismatch");
		in = pass();
		in.grant.leader_epoch = 8;
		expect(in, lr::k_wait, "grant_mismatch");
		in = pass();
		in.grant.d2 = string(64, 'b');
		expect(in, lr::k_wait, "grant_mismatch");
		in = pass();
		in.grant.left_copy_id = "cid-1:4";
		expect(in, lr::k_wait, "grant_mismatch");
		in.wait_since_ms = 1;
		in.grant_wait_ms = 100;
		expect(in, lr::k_hold, "grant_mismatch");
	}

	void test_d11_a_record_older_than_the_rejoin_bound_is_a_hold()
	{
		lr::inputs in = pass();
		in.rejoin_max_ms = 999;
		in.now_ms = 2000;
		in.rec.committed_at_ms = 1000;
		in.grant.expires_ms = 5000;
		expect(in, lr::k_hold, "expired");
		in.rejoin_max_ms = 1000;			// exactly at the bound is still inside it
		expect(in, lr::k_continue, "continued");
	}

	void test_d12_the_latest_sequence_must_be_exactly_l()
	{
		lr::inputs in = pass();
		in.own.latest = 99;
		expect(in, lr::k_hold, "behind_old_last");
		in.own.latest = 101;				// even one internal key past the fence
		expect(in, lr::k_hold, "ahead_of_fence");
		in.own.latest = 0;
		expect(in, lr::k_hold, "behind_old_last");
	}

	void test_d13_l_must_be_the_end_of_a_batch()
	{
		lr::inputs in = pass();
		in.own.l_is_boundary = false;
		expect(in, lr::k_hold, "l_not_boundary");
		in = pass();
		in.own.boundary_known = false;
		expect(in, lr::k_hold, "l_not_boundary");
	}

	void test_d14_d15_the_first_batch_above_s_is_s_plus_1()
	{
		lr::inputs in = pass();
		in.m.next_known = false;
		expect(in, lr::k_wait, "next_unknown");
		in = pass();
		in.m.next_base = 132;				// the successor lost S+1
		expect(in, lr::k_hold, "wal_gap");
		in = pass();
		in.m.next_base = 130;				// a position already used
		expect(in, lr::k_hold, "overlap");
		in.m.next_base = 1;
		expect(in, lr::k_hold, "overlap");
		// nothing above S: nothing to read, and so nothing to wait for
		in = pass();
		in.m.latest = 130;
		in.m.next_known = false;
		expect(in, lr::k_continue, "continued");
		// a successor below its own S has lost something
		in.m.latest = 129;
		expect(in, lr::k_hold, "wal_gap");
	}

	void test_d16_the_confirm_is_asked_for_then_its_refusal_is_a_hold()
	{
		lr::inputs in = pass();
		in.confirm.st = lr::confirm_view::not_asked;
		expect(in, lr::k_confirm, "ask_confirm");
		in.confirm.st = lr::confirm_view::refused;
		in.confirm.why = "latch_busy";
		expect(in, lr::k_hold, "confirm_refused:latch_busy");
	}

	void test_d17_the_install_is_decided_inside_the_lock_and_inside_the_latch()
	{
		lr::inputs in = pass();
		in.lock.under_lock = false;			// every read-only row held, the confirm is in: re-decide under the lock
		expect(in, lr::k_confirm, "recheck_under_lock");
		in = pass();
		in.lock.changed = true;
		expect(in, lr::k_hold, "changed_under_lock");
		in = pass();
		in.lock.latch_expired = true;
		expect(in, lr::k_hold, "confirm_expired");
		in = pass();
		in.lock.changed = true;
		in.lock.latch_expired = true;
		expect(in, lr::k_hold, "changed_under_lock");
	}

	// ---- `continue` is one combination ------------------------------------------------------------------------------

	struct mutation {
		const char* name;
		int row;
		function<void(lr::inputs&)> apply;
		lr::kind k;
		string reason;
	};

	vector<mutation> mutations() {
		vector<mutation> m;
		#define MUT(NAME, ROW, BODY, K, REASON) { mutation x; x.name = NAME; x.row = ROW; x.apply = [](lr::inputs& in) { BODY; }; x.k = K; x.reason = REASON; m.push_back(x); }
		MUT("D0 not slave/prepare", 0, in.slave_prepare = false, lr::k_skip, "not_eligible");
		MUT("D0 no evidence", 0, in.gd = lr::g_ok, lr::k_skip, "not_eligible");
		MUT("D1 unhealthy", 1, in.own.copy_unhealthy = true, lr::k_skip, "copy_unhealthy");
		MUT("D1 identity", 1, in.own.identity_consistent = false, lr::k_hold, "copy_identity_inconsistent");
		MUT("D2 same epoch", 2, in.m.epoch = in.own.epoch, lr::k_skip, "same_epoch");
		MUT("D3 unstable", 3, in.m.stable = false, lr::k_wait, "unobservable");
		MUT("D4 not continued", 4, in.m.epoch_reason = "failover", lr::k_skip, "not_continued");
		MUT("D5 stale", 5, in.m.rec = lr::master_view::rec_stale, lr::k_hold, "re_switched");
		MUT("D6 v1", 6, in.rec.v2 = false, lr::k_skip, "record_v1");
		MUT("D7 check", 7, in.rec.check = "h2_field_mismatch:L", lr::k_hold, "h2_field_mismatch:L");
		MUT("D8 other copy", 8, in.rec.left_copy_id = "other:1", lr::k_hold, "identity_mismatch");
		MUT("D9 other window", 9, in.marker.hid = "h0", lr::k_hold, "other_window");
		MUT("D10 no grant", 10, in.grant.present = false, lr::k_wait, "no_grant");
		MUT("D11 expired", 11, in.rejoin_max_ms = 10, lr::k_hold, "expired");
		MUT("D12 latest", 12, in.own.latest = 99, lr::k_hold, "behind_old_last");
		MUT("D13 boundary", 13, in.own.l_is_boundary = false, lr::k_hold, "l_not_boundary");
		MUT("D14 next unknown", 14, in.m.next_known = false, lr::k_wait, "next_unknown");
		MUT("D15 gap", 15, in.m.next_base = 200, lr::k_hold, "wal_gap");
		MUT("D16 refused", 16, { in.confirm.st = lr::confirm_view::refused; in.confirm.why = "x"; }, lr::k_hold, "confirm_refused:x");
		MUT("D17 changed", 17, in.lock.changed = true, lr::k_hold, "changed_under_lock");
		MUT("D17 latch", 17, in.lock.latch_expired = true, lr::k_hold, "confirm_expired");
		#undef MUT
		return m;
	}

	void test_continue_is_reached_by_one_combination_only_every_subset_of_broken_rows_stops_at_its_first_row()
	{
		const vector<mutation> m = mutations();
		const size_t n = m.size();
		cppcut_assert_operator(n, <=, static_cast<size_t>(24));
		size_t continues = 0;
		for (uint32_t mask = 0; mask < (1u << n); mask++) {
			lr::inputs in = pass();
			int first = -1;
			for (size_t i = 0; i < n; i++) {
				if (mask & (1u << i)) {
					m[i].apply(in);
					if (first < 0) first = static_cast<int>(i);
				}
			}
			const lr::decision d = lr::decide_left_copy(in);
			if (first < 0) {
				cppcut_assert_equal(true, d.k == lr::k_continue);
				continues++;
				continue;
			}
			if (d.k == lr::k_continue) {
				cut_fail("`continue` with %s broken (mask %u)", m[first].name, mask);
			}
			// the answer is the lowest broken row's own answer
			const string want_reason = m[first].reason;
			const lr::kind want_kind = m[first].k;
			if (d.k != want_kind || d.reason != want_reason) {
				cut_fail("mask %u: first broken row %s wants %s:%s, the table says %s:%s", mask, m[first].name,
					lr::kind_name(want_kind), want_reason.c_str(), lr::kind_name(d.k), d.reason.c_str());
			}
		}
		cppcut_assert_equal(static_cast<size_t>(1), continues);
	}

	void test_every_row_alone_gives_its_reason_and_never_continue()
	{
		const vector<mutation> m = mutations();
		for (size_t i = 0; i < m.size(); i++) {
			lr::inputs in = pass();
			m[i].apply(in);
			const lr::decision d = lr::decide_left_copy(in);
			cppcut_assert_equal(string(lr::kind_name(m[i].k)) + ":" + m[i].reason, string(lr::kind_name(d.k)) + ":" + d.reason);
		}
	}

	// ---- the grant (H3), as the old master receives it --------------------------------------------------------------------

	lr::grant_line good_grant() {
		lr::grant_line g;
		g.hid = "h1";
		g.gen = 5;
		g.grant_id = "h1:7:9";
		g.d2 = kD2;
		g.expires_ms = 5000;
		g.leader_epoch = 7;
		g.map_version = 9;
		g.left_copy_id = "cid-1:3";
		g.dg = lr::grant_dg_hex(g);
		return g;
	}

	lr::grant_facts good_facts() {
		lr::grant_facts f;
		f.own_copy_id = "cid-1:3";
		f.marker_present = true;
		f.marker_state = "fenced";
		f.marker_hid = "h1";
		f.marker_gen = 5;
		f.marker_leader_epoch = 7;
		f.marker_map_version = 8;
		f.now_ms = 2000;
		f.rejoin_max_ms = 21600000;
		f.clock_skew_ms = 60000;
		return f;
	}

	void test_a_grant_is_accepted_only_when_its_digest_and_its_bindings_hold()
	{
		cppcut_assert_equal(string(""), lr::check_grant(good_grant(), good_facts()));
		// the digest is recomputed from the raw items: change one item and the digest it carries no longer fits
		{ lr::grant_line g = good_grant(); g.expires_ms += 1; cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.map_version += 1; cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.grant_id = "x"; cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.d2 = string(64, 'c'); cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.hid = "h2"; cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.dg = string(64, 'd'); cppcut_assert_equal(string("dg_mismatch"), lr::check_grant(g, good_facts())); }
		// a well formed grant for another copy / window / generation of the operator
		{ lr::grant_line g = good_grant(); g.left_copy_id = "cid-1:4"; g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("copy_changed"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.hid = "h2"; g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("other_window"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.gen = 6; g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("other_window"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.leader_epoch = 8; g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("other_window"), lr::check_grant(g, good_facts())); }
		{ lr::grant_line g = good_grant(); g.map_version = 7; g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("map_version"), lr::check_grant(g, good_facts())); }
	}

	void test_a_grant_is_refused_by_a_copy_that_is_not_fenced_or_is_held_or_by_the_clock()
	{
		lr::grant_facts f = good_facts();
		f.marker_present = false;
		cppcut_assert_equal(string("not_fenced"), lr::check_grant(good_grant(), f));
		f = good_facts();
		f.marker_state = "pending";
		cppcut_assert_equal(string("not_fenced"), lr::check_grant(good_grant(), f));
		f.marker_state = "hold:no_grant";
		cppcut_assert_equal(string("sticky_hold"), lr::check_grant(good_grant(), f));
		f = good_facts();
		f.now_ms = 5000;
		cppcut_assert_equal(string("expired"), lr::check_grant(good_grant(), f));
		f.now_ms = 0;
		cppcut_assert_equal(string("clock"), lr::check_grant(good_grant(), f));
		// a lifetime longer than the rejoin bound (plus the skew) is not what the operator issues
		{
			lr::grant_line g = good_grant();
			g.expires_ms = 2000 + 21600000 + 60000 + 1;
			g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string("lifetime"), lr::check_grant(g, good_facts()));
			g.expires_ms = 2000 + 21600000 + 60000;
			g.dg = lr::grant_dg_hex(g);
			cppcut_assert_equal(string(""), lr::check_grant(g, good_facts()));
		}
		{
			lr::grant_line g = good_grant();
			g.d2 = "zz";
			cppcut_assert_equal(string("malformed"), lr::check_grant(g, good_facts()));
			g = good_grant();
			g.grant_id = "a b";
			cppcut_assert_equal(string("malformed"), lr::check_grant(g, good_facts()));
			g = good_grant();
			g.gen = 0;
			cppcut_assert_equal(string("malformed"), lr::check_grant(g, good_facts()));
		}
	}

	// ---- the successor's confirmation (H4) --------------------------------------------------------------------------------

	lr::confirm_facts good_confirm() {
		lr::confirm_facts f;
		f.hid = "h1";
		f.grant_id = "g1";
		f.d2 = kD2;
		f.left_copy_id = "cid-1:3";
		f.last_lsn = 100;
		f.record_present = true;
		f.record_v2 = true;
		f.rec_hid = "h1";
		f.rec_d2 = kD2;
		f.rec_left_copy_id = "cid-1:3";
		f.rec_last_lsn = 100;
		f.rec_seq = 130;
		f.rec_to_epoch = "E2";
		f.rec_master_id = "mid";
		f.rec_incarnation = "inc-s";
		f.rec_copy_id = "scid:1";
		f.record_consistent = true;
		f.epoch = "E2";
		f.master_id = "mid";
		f.incarnation = "inc-s";
		f.copy_id = "scid:1";
		f.is_master_of_record = true;
		f.pin_owner_present = true;
		f.pin_owner_valid = true;
		f.pin_hid = "h1";
		f.pin_copy_id = "cid-1:3";
		f.pin_seq = 130;
		f.next_known = true;
		f.next_base = 131;
		f.latest = 150;
		return f;
	}

	void test_the_successor_confirms_only_while_its_record_is_still_the_masters_and_the_pin_is_held()
	{
		cppcut_assert_equal(string(""), lr::decide_confirm(good_confirm()));
		struct c { const char* why; function<void(lr::confirm_facts&)> f; };
		const c cases[] = {
			{ "malformed", [](lr::confirm_facts& f) { f.last_lsn = 0; } },
			{ "malformed", [](lr::confirm_facts& f) { f.d2 = "nothex"; } },
			{ "no_record", [](lr::confirm_facts& f) { f.record_present = false; } },
			{ "no_record", [](lr::confirm_facts& f) { f.record_v2 = false; } },
			{ "record_inconsistent", [](lr::confirm_facts& f) { f.record_consistent = false; } },
			{ "grant_mismatch", [](lr::confirm_facts& f) { f.rec_hid = "h0"; } },
			{ "grant_mismatch", [](lr::confirm_facts& f) { f.rec_d2 = string(64, 'b'); } },
			{ "grant_mismatch", [](lr::confirm_facts& f) { f.rec_left_copy_id = "x:1"; } },
			{ "grant_mismatch", [](lr::confirm_facts& f) { f.rec_last_lsn = 99; } },
			{ "stale", [](lr::confirm_facts& f) { f.epoch = "E3"; } },
			{ "stale", [](lr::confirm_facts& f) { f.master_id = "x"; } },
			{ "stale", [](lr::confirm_facts& f) { f.incarnation = "inc-z"; } },
			{ "stale", [](lr::confirm_facts& f) { f.copy_id = "scid:2"; } },
			{ "not_master", [](lr::confirm_facts& f) { f.is_master_of_record = false; } },
			{ "handover_in_progress", [](lr::confirm_facts& f) { f.handover_in_progress = true; } },
			{ "latch_busy", [](lr::confirm_facts& f) { f.latch_held_by_other = true; } },
			{ "pin_owner_missing", [](lr::confirm_facts& f) { f.pin_owner_present = false; } },
			{ "pin_owner_missing", [](lr::confirm_facts& f) { f.pin_lost = true; } },
			{ "pin_owner_invalid", [](lr::confirm_facts& f) { f.pin_owner_valid = false; } },
			{ "pin_owner_invalid", [](lr::confirm_facts& f) { f.pin_hid = "h0"; } },
			{ "pin_owner_invalid", [](lr::confirm_facts& f) { f.pin_copy_id = "x:1"; } },
			{ "pin_owner_invalid", [](lr::confirm_facts& f) { f.pin_seq = 131; } },
			{ "wal_gap", [](lr::confirm_facts& f) { f.latest = 129; } },
			{ "next_unknown", [](lr::confirm_facts& f) { f.next_known = false; } },
			{ "wal_gap", [](lr::confirm_facts& f) { f.next_base = 132; } },
			{ "wal_gap", [](lr::confirm_facts& f) { f.next_base = 130; } },
		};
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			lr::confirm_facts f = good_confirm();
			cases[i].f(f);
			cppcut_assert_equal(string(cases[i].why), lr::decide_confirm(f));
		}
		// nothing above S: S+1 is not there and need not be
		lr::confirm_facts f = good_confirm();
		f.latest = 130;
		f.next_known = false;
		cppcut_assert_equal(string(""), lr::decide_confirm(f));
	}

	// ---- H5 ------------------------------------------------------------------------------------------------------------

	void test_the_h5_record_round_trips_and_only_whole_records_parse()
	{
		lr::rejoin_record r;
		r.hid = "h1";
		r.grant_id = "g1";
		r.d2 = kD2;
		r.from_epoch = "E1";
		r.to_epoch = "E2";
		r.seq = 130;
		r.last_lsn = 100;
		r.old_copy_id = "cid-1:3";
		r.new_copy_id = "cid-1:4";
		const string text = lr::serialize_rejoin(r);
		lr::rejoin_record back;
		cppcut_assert_equal(true, lr::parse_rejoin(text, back));
		cppcut_assert_equal(text, lr::serialize_rejoin(back));
		cppcut_assert_equal(false, lr::parse_rejoin(text + " x", back));
		cppcut_assert_equal(false, lr::parse_rejoin("v1" + text.substr(2), back));
		cppcut_assert_equal(false, lr::parse_rejoin("", back));
		cppcut_assert_equal(false, lr::parse_rejoin("v2 h1 g1 nothex E1 E2 130 100 a:1 a:2", back));
		cppcut_assert_equal(false, lr::parse_rejoin("v2 h1 g1 " + kD2 + " E1 E2 0 100 a:1 a:2", back));
	}

	void test_the_next_generation_of_a_copy_id()
	{
		cppcut_assert_equal(string("abc:4"), lr::next_generation("abc:3"));
		cppcut_assert_equal(string("abc:10"), lr::next_generation("abc:9"));
		cppcut_assert_equal(string(""), lr::next_generation("abc"));
		cppcut_assert_equal(string(""), lr::next_generation("abc:"));
		cppcut_assert_equal(string(""), lr::next_generation("abc:x"));
	}

	// ---- a human's approval for a frozen copy --------------------------------------------------------------------------

	lr::exit_request good_exit() {
		lr::exit_request r;
		r.approval_id = "ap-1";
		r.operation = "rebuild";
		r.pod_uid = "uid-1";
		r.copy_id = "cid-1:3";
		r.hid = "h1";
		r.reason = "hold:no_grant";
		r.expires_ms = 5000;
		return r;
	}

	lr::exit_facts good_exit_facts() {
		lr::exit_facts f;
		f.own_pod_uid = "uid-1";
		f.own_copy_id = "cid-1:3";
		f.identity_consistent = true;
		f.guard_state = "hold";
		f.marker_state = "hold:no_grant";
		f.marker_hid = "h1";
		f.now_ms = 2000;
		return f;
	}

	void test_an_approval_exits_a_frozen_copy_only_when_it_names_that_pod_copy_window_and_state()
	{
		cppcut_assert_equal(string(""), lr::check_exit(good_exit(), good_exit_facts()));
		{ lr::exit_request r = good_exit(); r.operation = "discard"; cppcut_assert_equal(string(""), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.operation = "forget"; cppcut_assert_equal(string("malformed"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.pod_uid = "uid-2"; cppcut_assert_equal(string("pod_changed"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.copy_id = "cid-1:4"; cppcut_assert_equal(string("copy_changed"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.hid = "h0"; cppcut_assert_equal(string("other_window"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.reason = "hold:wal_gap"; cppcut_assert_equal(string("reason_mismatch"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.reason = "hold"; cppcut_assert_equal(string(""), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_request r = good_exit(); r.expires_ms = 2000; cppcut_assert_equal(string("expired"), lr::check_exit(r, good_exit_facts())); }
		{ lr::exit_facts f = good_exit_facts(); f.own_pod_uid.clear(); cppcut_assert_equal(string("pod_uid_unknown"), lr::check_exit(good_exit(), f)); }
		{ lr::exit_facts f = good_exit_facts(); f.spent = true; cppcut_assert_equal(string("spent"), lr::check_exit(good_exit(), f)); }
		{ lr::exit_facts f = good_exit_facts(); f.guard_state = "ok"; cppcut_assert_equal(string("not_frozen"), lr::check_exit(good_exit(), f)); }
		{ lr::exit_facts f = good_exit_facts(); f.is_master = true; cppcut_assert_equal(string("master_or_serving"), lr::check_exit(good_exit(), f)); }
		{ lr::exit_facts f = good_exit_facts(); f.serving_active_slave = true; cppcut_assert_equal(string("master_or_serving"), lr::check_exit(good_exit(), f)); }
		{ lr::exit_facts f = good_exit_facts(); f.now_ms = 0; cppcut_assert_equal(string("clock"), lr::check_exit(good_exit(), f)); }
		// a broken copy (the marker is lost, its identity may be damaged) can be approved out too: that is what an approval is for
		{
			lr::exit_facts f = good_exit_facts();
			f.guard_state = "broken";
			f.marker_state.clear();
			f.marker_hid.clear();
			f.record_hid = "h1";
			f.identity_consistent = false;
			lr::exit_request r = good_exit();
			r.reason = "broken";
			cppcut_assert_equal(string(""), lr::check_exit(r, f));
			f.identity_consistent = false;
			f.guard_state = "fenced";
			r.reason = "fenced";
			cppcut_assert_equal(string("identity_inconsistent"), lr::check_exit(r, f));
		}
	}

	// ---- the test-only seam of the limits ----------------------------------------------------------------------------------

	void test_the_test_only_limits_seam_is_applied_whole_or_not_at_all_and_is_not_an_approval()
	{
		left_limits::table t = left_limits::shipped();
		cppcut_assert_equal(false, t.reviewed);
		cppcut_assert_equal(0, left_limits::apply_test_overrides(t, NULL));
		cppcut_assert_equal(0, left_limits::apply_test_overrides(t, ""));
		cppcut_assert_equal(3, left_limits::apply_test_overrides(t, "grant_wait_ms=20000,confirm_ttl_ms=5000,install_margin_ms=1000"));
		cppcut_assert_equal(static_cast<uint64_t>(20000), t.left_grant_wait_ms);
		cppcut_assert_equal(static_cast<uint64_t>(5000), t.confirm_ttl_ms);
		cppcut_assert_equal(static_cast<uint64_t>(1000), t.install_margin_ms);
		// the string of the suites also carries the operator's grant_ttl_ms: flared ignores it, the rest still applies
		left_limits::table g = left_limits::shipped();
		cppcut_assert_equal(2, left_limits::apply_test_overrides(g, "grant_wait_ms=60000,grant_ttl_ms=600000,confirm_ttl_ms=30000"));
		cppcut_assert_equal(static_cast<uint64_t>(60000), g.left_grant_wait_ms);
		cppcut_assert_equal(0, left_limits::apply_test_overrides(g, "grant_ttl_ms=0"));
		// the seam is not an approval: the table is still not reviewed and does not become valid
		cppcut_assert_equal(false, t.reviewed);
		string why;
		cppcut_assert_equal(false, left_limits::valid(t, why));
		cppcut_assert_equal(false, left_limits::continuation_approved());
		// anything it cannot read leaves the table as it was
		left_limits::table u = left_limits::shipped();
		const char* const bad[] = { "grant_wait_ms", "grant_wait_ms=", "=5", "grant_wait_ms=x", "grant_wait_ms=5,nope=1", "grant_wait_ms=0",
			"confirm_ttl_ms=5000,install_margin_ms=5000", "rejoin_max_ms=99999999999,pin_hard_cap_ms=1", "grant_wait_ms=-5" };
		for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
			cppcut_assert_equal(0, left_limits::apply_test_overrides(u, bad[i]));
			cppcut_assert_equal(true, u.left_grant_wait_ms == left_limits::shipped().left_grant_wait_ms && u.confirm_ttl_ms == left_limits::shipped().confirm_ttl_ms);
		}
	}
}

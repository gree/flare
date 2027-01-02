/**
 *	test_wal_standby_policy.cc
 *
 *	F2: the pure rules of the external standby follower (wal_standby_policy.h,
 *	docs/WAL_STANDBY_FOLLOW.md): batch sequence, the durable record, "is the copy
 *	provably the one we followed", the judgement of a slice and of an identity
 *	change (F1's decision with no evidence), finding the master, the
 *	configuration, the status line. Nothing here touches a socket or a disk.
 */
#include <cppcutter.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fstream>
#include <sstream>
#include <wal_standby_policy.h>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_wal_standby_policy {

	// {{{ fixtures
	state_record following() {
		state_record s;
		s.phase = state_record::phase_following;
		s.partition = 3;
		s.source = "10.0.0.5:12121";
		s.epoch = "E1";
		s.incarnation = "SRC1";
		s.master_id = "M1";
		s.local_incarnation = "LOC1";
		s.seed_seq = 1000;
		s.seeded_unix = 1700000000;
		s.seed_count = 2;
		return s;
	}

	local_view proven() {
		local_view l;
		l.state = following();
		l.epoch = "E1";
		l.master_id = "M1";
		l.incarnation = "LOC1";
		l.cursor = 1500;
		return l;
	}

	chain_master_view view(const string& epoch, const string& inc, const string& mid, const string& reason = "") {
		chain_master_view m;
		m.complete = true;
		m.epoch = epoch;
		m.incarnation = inc;
		m.master_id = mid;
		m.epoch_reason = reason;
		return m;
	}

	void expect(action a, const string& reason, const verdict& v) {
		cut_assert_equal_string(reason.c_str(), v.reason.c_str());
		cut_assert_equal_int(a, v.act);
	}
	// }}}

	// {{{ batch sequence
	void test_sequence_first_batch() {
		// the first batch holds cursor+1: it may start at or below the cursor
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, true, 0, 101, 5));	// exactly after
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, true, 0, 98, 5));	// holds 101 (98..102)
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, true, 0, 100, 2));	// 100..101
		cut_assert_equal_int(seq_gap, check_batch_sequence(100, true, 0, 102, 5));	// 101 never delivered
		cut_assert_equal_int(seq_duplicate, check_batch_sequence(100, true, 0, 96, 5));	// 96..100: all applied
		cut_assert_equal_int(seq_duplicate, check_batch_sequence(100, true, 0, 100, 1));
	}

	void test_sequence_later_batches() {
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, false, 106, 106, 3));
		cut_assert_equal_int(seq_gap, check_batch_sequence(100, false, 106, 107, 3));
		cut_assert_equal_int(seq_overlap, check_batch_sequence(100, false, 106, 105, 3));	// 105..107 over 106
		cut_assert_equal_int(seq_duplicate, check_batch_sequence(100, false, 106, 103, 3));	// 103..105 all delivered
		cut_assert_equal_int(seq_duplicate, check_batch_sequence(100, false, 106, 101, 1));
	}

	void test_sequence_empty_batch_covers_nothing() {
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, true, 0, 500, 0));
		cut_assert_equal_int(seq_ok, check_batch_sequence(100, false, 106, 1, 0));
	}

	void test_sequence_no_overflow_at_the_top() {
		const uint64_t top = 0xFFFFFFFFFFFFFF00ULL;
		cut_assert_equal_int(seq_ok, check_batch_sequence(top, true, 0, top + 1, 10));
		cut_assert_equal_int(seq_gap, check_batch_sequence(top, true, 0, top + 2, 10));
	}
	// }}}

	// {{{ durable record
	void test_state_roundtrip() {
		state_record out;
		const state_record in = following();
		cut_assert_equal_int(0, parse_state(format_state(in), out));
		cut_assert_equal_int(in.phase, out.phase);
		cut_assert_equal_int(in.partition, out.partition);
		cut_assert_equal_string(in.source.c_str(), out.source.c_str());
		cut_assert_equal_string(in.epoch.c_str(), out.epoch.c_str());
		cut_assert_equal_string(in.incarnation.c_str(), out.incarnation.c_str());
		cut_assert_equal_string(in.master_id.c_str(), out.master_id.c_str());
		cut_assert_equal_string(in.local_incarnation.c_str(), out.local_incarnation.c_str());
		cppcut_assert_equal(in.seed_seq, out.seed_seq);
		cppcut_assert_equal(in.seeded_unix, out.seeded_unix);
		cppcut_assert_equal(in.seed_count, out.seed_count);
	}

	void test_state_seeding_roundtrip() {
		state_record in;
		in.phase = state_record::phase_seeding;
		in.partition = 0;
		in.attempt = "A1";
		in.source = "h:1";
		state_record out;
		cut_assert_equal_int(0, parse_state(format_state(in), out));
		cut_assert_equal_int(state_record::phase_seeding, out.phase);
		cut_assert_equal_string("A1", out.attempt.c_str());
		cut_assert_equal_string("", out.epoch.c_str());
	}

	void test_state_untrusted_is_refused() {
		state_record out;
		const string good = format_state(following());
		cut_assert_equal_int(0, parse_state(good, out));
		cut_assert_equal_int(-1, parse_state("", out));
		cut_assert_equal_int(-1, parse_state("garbage\n", out));
		cut_assert_equal_int(-1, parse_state("FLARE_STANDBY 2\nend\n", out));
		// torn: cut at every byte, none may be accepted
		for (size_t n = 0; n < good.size(); n++) {
			cut_assert_equal_int(-1, parse_state(good.substr(0, n), out));
		}
		// no end line
		cut_assert_equal_int(-1, parse_state(good.substr(0, good.size() - 4), out));
		// something after end
		cut_assert_equal_int(-1, parse_state(good + "phase following\n", out));
		// an unknown key, a missing key, a bad number
		string unknown = good;
		unknown.insert(unknown.find("end\n"), "future_key 1\n");
		cut_assert_equal_int(-1, parse_state(unknown, out));
		string missing = good;
		const size_t p = missing.find("seed_count");
		missing.erase(p, missing.find('\n', p) - p + 1);
		cut_assert_equal_int(-1, parse_state(missing, out));
		string bad = good;
		const size_t q = bad.find("seed_seq 1000");
		bad.replace(q, 13, "seed_seq 10x0");
		cut_assert_equal_int(-1, parse_state(bad, out));
		string phase = good;
		const size_t r = phase.find("phase following");
		phase.replace(r, 15, "phase maybe");
		cut_assert_equal_int(-1, parse_state(phase, out));
	}
	// }}}

	// {{{ is the local copy the one we followed
	void test_local_proven() {
		expect(act_follow, "local_proven", check_local(proven()));
		string why;
		cut_assert_true(request_allowed(proven(), why));
	}

	void test_local_no_state_or_interrupted_snapshot_reseeds() {
		local_view l = proven();
		l.state = state_record();
		expect(act_reseed, "no_state", check_local(l));
		l.state = following();
		l.state.phase = state_record::phase_seeding;		// a crash in the middle of a snapshot
		expect(act_reseed, "interrupted_snapshot", check_local(l));
	}

	void test_local_every_identity_change_reseeds() {
		local_view l = proven();
		l.epoch = "E2";
		expect(act_reseed, "local_epoch_changed", check_local(l));
		l = proven();
		l.master_id = "M2";
		expect(act_reseed, "local_master_id_changed", check_local(l));
		l = proven();
		l.incarnation = "LOC2";
		expect(act_reseed, "local_copy_replaced", check_local(l));
		l = proven();
		l.cursor = 999;				// below the seed: the directory was rolled back
		expect(act_reseed, "cursor_below_seed", check_local(l));
		l = proven();
		l.cursor = 0;
		expect(act_reseed, "local_identity_missing", check_local(l));
		l = proven();
		l.epoch.clear();
		expect(act_reseed, "local_identity_missing", check_local(l));
		l = proven();
		l.master_id.clear();
		expect(act_reseed, "local_identity_missing", check_local(l));
		l = proven();
		l.incarnation.clear();
		expect(act_reseed, "local_identity_missing", check_local(l));
	}

	void test_local_incomplete_record_reseeds() {
		local_view l = proven();
		l.state.epoch.clear();
		expect(act_reseed, "state_incomplete", check_local(l));
		l = proven();
		l.state.incarnation.clear();
		expect(act_reseed, "state_incomplete", check_local(l));
		l = proven();
		l.state.local_incarnation.clear();
		expect(act_reseed, "state_incomplete", check_local(l));
		l = proven();
		l.state.seed_seq = 0;
		expect(act_reseed, "state_incomplete", check_local(l));
	}

	void test_request_is_never_made_without_a_proven_identity() {
		// an empty expected epoch is the trick that would read past an epoch_mismatch
		string why;
		local_view l = proven();
		l.epoch.clear();
		cut_assert_false(request_allowed(l, why));
		l = proven();
		l.master_id.clear();
		cut_assert_false(request_allowed(l, why));
		l = proven();
		l.state.incarnation.clear();
		cut_assert_false(request_allowed(l, why));
		l = proven();
		l.state.phase = state_record::phase_seeding;
		cut_assert_false(request_allowed(l, why));
		l = proven();
		l.cursor = 0;
		cut_assert_false(request_allowed(l, why));
	}
	// }}}

	// {{{ a slice
	void test_slice_ok_and_transport() {
		expect(act_follow, "ok", judge_slice(sc_ok, "", 0, 3));
		// a lost connection is never a repair trigger
		for (unsigned n = 0; n < 50; n++) {
			expect(act_retry, "transport", judge_slice(sc_transport, "", n, 3));
		}
	}

	void test_slice_cursor_unservable_reseeds() {
		expect(act_reseed, "lsn_purged", judge_slice(sc_cursor_purged, "", 0, 3));
		expect(act_reseed, "lsn_ahead", judge_slice(sc_cursor_ahead, "", 0, 3));
	}

	void test_slice_wire_fault_reseeds_at_once() {
		expect(act_reseed, "wire_fault:crc_mismatch", judge_slice(sc_wire_fault, "crc_mismatch", 0, 3));
		expect(act_reseed, "wire_fault:gap", judge_slice(sc_wire_fault, "gap", 0, 3));
		expect(act_reseed, "wire_fault:overlap", judge_slice(sc_wire_fault, "overlap", 0, 3));
		expect(act_reseed, "wire_fault:duplicate", judge_slice(sc_wire_fault, "duplicate", 0, 3));
	}

	void test_slice_unprovable_is_bounded() {
		// nothing is applied while it is asked again; at the limit the follower re-seeds
		expect(act_retry, "unprovable:server_error_x", judge_slice(sc_unprovable, "server_error_x", 1, 3));
		expect(act_retry, "unprovable:server_error_x", judge_slice(sc_unprovable, "server_error_x", 2, 3));
		expect(act_reseed, "unprovable_limit:server_error_x", judge_slice(sc_unprovable, "server_error_x", 3, 3));
		expect(act_reseed, "unprovable_limit:server_error_x", judge_slice(sc_unprovable, "server_error_x", 9, 3));
		expect(act_reseed, "unprovable_limit:z", judge_slice(sc_unprovable, "z", 1, 1));
	}

	void test_slice_identity_without_a_read_identity_is_a_reseed() {
		expect(act_reseed, "identity_changed:epoch_mismatch", judge_slice(sc_identity_changed, "epoch_mismatch", 0, 3));
	}
	// }}}

	// {{{ an identity change: F1's decision with no evidence
	class cannot_continue_evidence : public evidence_source {
	public:
		int reads;
		cannot_continue_evidence(): reads(0) {}
		virtual bool read(const chain_follower&, const chain_master_view&, chain_evidence&, chain_next_batch&) {
			reads++;
			return false;
		}
	};

	// A source that hands a complete, matching record (what the repl_continuation
	// probe returns): F1's decision says continue, and the follower switches.
	class full_evidence : public evidence_source {
	public:
		virtual bool read(const chain_follower& f, const chain_master_view& m, chain_evidence& ev, chain_next_batch& nb) {
			ev.present = true;
			ev.durable = true;
			ev.completed = true;
			ev.from_epoch = f.epoch;
			ev.to_epoch = m.epoch;
			ev.left_master_id = f.master_id;
			ev.left_incarnation = f.incarnation;
			ev.master_id = m.master_id;
			ev.incarnation = m.incarnation;
			ev.seq = 500;
			ev.has_old_last_lsn = true;
			// the old master's last LSN is the record's, not the follower's
			// position: proven() is at it (1500)
			ev.old_last_lsn = 1500;
			ev.successor_caught_up = true;
			ev.partition_ok = true;
			ev.hid = "p3-a1-900";
			ev.cluster_ok = true;
			nb.known = true;
			nb.base = 501;
			return true;
		}
	};

	void test_identity_epoch_change_reseeds() {
		no_evidence_source none;
		// a planned switch ("continued") without a record, and every other cause
		expect(act_reseed, "no_evidence", judge_identity(proven(), view("E2", "SRC2", "M2", "continued"), none, 1, 3));
		expect(act_reseed, "not_continued", judge_identity(proven(), view("E2", "SRC2", "M2", "failover"), none, 1, 3));
		expect(act_reseed, "not_continued", judge_identity(proven(), view("E2", "SRC2", "M2", "rebuild"), none, 1, 3));
		expect(act_reseed, "not_continued", judge_identity(proven(), view("E2", "SRC2", "M2", ""), none, 1, 3));
	}

	void test_identity_same_epoch_other_copy_waits_then_reseeds() {
		no_evidence_source none;
		// the same epoch, another copy or lineage: the successor before its continuation
		// commit is read so; asked again (nothing applied) up to the limit, then a re-seed
		expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC9", "M1"), none, 1, 3));
		expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC1", "M9"), none, 2, 3));
		expect(act_reseed, "wait_limit:same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC9", "M1"), none, 3, 3));
		expect(act_reseed, "wait_limit:same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC1", "M9"), none, 3, 3));
	}

	void test_identity_same_epoch_other_copy_waits_for_the_handover_window() {
		no_evidence_source none;
		// a planned handover's successor reads at the old epoch under its own copy until it commits (the old master's
		// drain takes tens of seconds): the count limit alone does not end the wait, the time window does
		expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC9", "M1"), none, 3, 3, 4, 180));
		expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC1", "M9"), none, 9, 3, 179, 180));
		// a copy that really was replaced keeps reading so: still a re-seed (a hold), after the window
		expect(act_reseed, "wait_limit:same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC9", "M1"), none, 9, 3, 180, 180));
		// the count limit is still a floor
		expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), view("E1", "SRC9", "M1"), none, 2, 3, 500, 180));
		// the window is for this case only
		expect(act_reseed, "wait_limit:unobservable", judge_identity(proven(), chain_master_view(), none, 3, 3, 4, 180));
		expect(act_reseed, "wait_limit:identity_unchanged_after_mismatch", judge_identity(proven(), view("E1", "SRC1", "M1"), none, 3, 3, 4, 180));
	}

	void test_identity_wait_window_is_measured_on_the_monotonic_clock() {
		no_evidence_source none;
		const chain_master_view successor = view("E1", "SRC9", "M1");
		// three identity reads of a planned handover's successor, 1 s apart on the monotonic clock; meanwhile the
		// wall clock is stepped an hour forward, then an hour back (NTP / an operator)
		const uint64_t mono[] = { 5000000, 5001000, 5002000 };
		const int64_t wall[] = { 1796742119, 1796742119 + 3600 + 1, 1796742119 - 3600 + 2 };
		identity_wait_timer timer;
		timer.start(mono[0]);
		for (unsigned i = 0; i < 3; i++) {
			const unsigned waited = timer.waited_s(mono[i]);
			cut_assert_equal_uint(i, waited);
			// the wait goes on: the window (180 s) is not over on the monotonic clock
			expect(act_retry, "same_epoch_other_copy", judge_identity(proven(), successor, none, 3, 3, waited, 180));
			// what a wall-clock difference would have said: the window over (+3600 s) or a wrapped unsigned
			// (-3598 s): a re-seed, i.e. a HOLD of the planned handover's standby
			if (i > 0) {
				const unsigned by_wall = static_cast<unsigned>(wall[i] - wall[0]);
				cut_assert_true(by_wall >= 180);
				expect(act_reseed, "wait_limit:same_epoch_other_copy", judge_identity(proven(), successor, none, 3, 3, by_wall, 180));
			}
		}
		// the window still ends: 180 s later on the monotonic clock a copy that stays replaced holds
		cut_assert_equal_uint(180, timer.waited_s(mono[0] + 180000));
		expect(act_reseed, "wait_limit:same_epoch_other_copy", judge_identity(proven(), successor, none, 9, 3, timer.waited_s(mono[0] + 180000), 180));
		// a clock that reads earlier than the start counts as 0 s, never as a wrapped value; a stopped timer is 0
		cut_assert_equal_uint(0, timer.waited_s(mono[0] - 1000));
		timer.stop();
		cut_assert_equal_uint(0, timer.waited_s(mono[2]));
	}

	void test_identity_that_reads_the_same_is_not_provable() {
		no_evidence_source none;
		// the source said "another history" but now reads as the one followed: ask again, bounded
		expect(act_retry, "identity_unchanged_after_mismatch", judge_identity(proven(), view("E1", "SRC1", "M1"), none, 1, 3));
		expect(act_retry, "identity_unchanged_after_mismatch", judge_identity(proven(), view("E1", "SRC1", "M1"), none, 2, 3));
		expect(act_reseed, "wait_limit:identity_unchanged_after_mismatch", judge_identity(proven(), view("E1", "SRC1", "M1"), none, 3, 3));
	}

	void test_identity_unreadable_waits_then_reseeds() {
		no_evidence_source none;
		chain_master_view unreadable;			// complete = false
		expect(act_retry, "unobservable", judge_identity(proven(), unreadable, none, 1, 3));
		expect(act_retry, "unobservable", judge_identity(proven(), unreadable, none, 2, 3));
		expect(act_reseed, "wait_limit:unobservable", judge_identity(proven(), unreadable, none, 3, 3));
		chain_master_view partial = view("E2", "", "M2");
		expect(act_retry, "unobservable", judge_identity(proven(), partial, none, 1, 3));
	}

	void test_identity_follower_without_identity_reseeds() {
		no_evidence_source none;
		local_view l = proven();
		l.state.epoch.clear();
		expect(act_reseed, "follower_identity", judge_identity(l, view("E1", "SRC1", "M1"), none, 1, 3));
	}

	void test_identity_evidence_is_consulted_and_a_complete_record_continues() {
		cannot_continue_evidence none_given;
		expect(act_reseed, "no_evidence", judge_identity(proven(), view("E2", "SRC2", "M2", "continued"), none_given, 1, 3));
		cut_assert_equal_int(1, none_given.reads);
		// a complete record, bound to this chain and this master: continue
		full_evidence full;
		local_view l = proven();
		chain_master_view m = view("E2", "SRC2", "M2", "continued");
		expect(act_continue, "continued", judge_identity(l, m, full, 1, 3));
		// the same record for a follower that is not at the old master's last LSN
		l.cursor = 1499;
		cut_assert_equal_string("behind_old_last", judge_identity(l, m, full, 1, 3).reason.c_str());
		expect(act_reseed, "behind_old_last", judge_identity(l, m, full, 1, 3));
	}
	// }}}

	// {{{ F1: the probe reply, the evidence it gives, the follower's own record
	vector<string> reply_with_record(const string& next = "NEXT 501") {
		vector<string> v;
		v.push_back("EPOCH E2 600 SRC2 M2");
		v.push_back("CONTINUATION v1 p3-a1-900 E1 E2 500 M1 SRC1 M2 SRC2 1500 1 4 7 completed");
		v.push_back(next);
		return v;
	}

	void test_probe_reply_parses_a_record() {
		probe_reply r;
		cut_assert_true(parse_probe_reply(reply_with_record(), r));
		cut_assert_true(r.ok);
		cut_assert_true(r.has_record);
		cut_assert_equal_string("E2", r.epoch.c_str());
		cut_assert_equal_string("SRC2", r.incarnation.c_str());
		cut_assert_equal_string("p3-a1-900", r.hid.c_str());
		cut_assert_equal_int(500, (int)r.seq);
		cut_assert_equal_int(1500, (int)r.old_last_lsn);
		cut_assert_true(r.caught_up);
		cut_assert_equal_int(4, (int)r.leader_epoch);
		cut_assert_equal_int(7, (int)r.map_version);
		cut_assert_true(r.next_known);
		cut_assert_equal_int(501, (int)r.next_base);
		cut_assert_true(parse_probe_reply(reply_with_record("NEXT none"), r));
		cut_assert_false(r.next_known);
	}

	void test_probe_reply_without_a_record() {
		vector<string> v;
		v.push_back("EPOCH E2 600 SRC2 M2");
		v.push_back("CONTINUATION none stale");
		probe_reply r;
		cut_assert_true(parse_probe_reply(v, r));
		cut_assert_true(r.ok);
		cut_assert_false(r.has_record);
		cut_assert_equal_string("stale", r.why.c_str());
		chain_evidence ev;
		chain_next_batch nb;
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_false(ev.present);
	}

	void test_probe_reply_that_is_not_whole_is_not_a_record() {
		probe_reply r;
		// a missing or extra line, a bad number, a "-" identity, a record without "completed"
		vector<string> v = reply_with_record();
		v.pop_back();
		cut_assert_false(parse_probe_reply(v, r));
		cut_assert_false(r.ok);
		v = reply_with_record();
		v.push_back("NEXT 502");
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[2] = "NEXT x";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[0] = "EPOCH E2 600 - M2";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[0] = "EPOCH - 600 SRC2 M2";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[1] = "CONTINUATION v1 p3-a1-900 E1 E2 500 M1 SRC1 M2 SRC2 1500 1 4 7";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[1] = "CONTINUATION v1 p3-a1-900 E1 E2 5x0 M1 SRC1 M2 SRC2 1500 1 4 7 completed";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[1] = "CONTINUATION v1 p3-a1-900 E1 E2 500 M1 SRC1 M2 SRC2 1500 2 4 7 completed";
		cut_assert_false(parse_probe_reply(v, r));
		v = reply_with_record();
		v[1] = "CONTINUATION v1 p3-a1-900 E1 E2 500 M1 SRC1 M2 SRC2 1500 1 4 7 completed extra";
		cut_assert_false(parse_probe_reply(v, r));
		v.clear();
		v.push_back("EPOCH E2 600 SRC2 M2");
		cut_assert_false(parse_probe_reply(v, r));
		v.push_back("CONTINUATION none");
		cut_assert_false(parse_probe_reply(v, r));
		v.clear();
		cut_assert_false(parse_probe_reply(v, r));
	}

	void test_probe_evidence_drives_the_decision_to_continue() {
		probe_reply r;
		cut_assert_true(parse_probe_reply(reply_with_record(), r));
		chain_evidence ev;
		chain_next_batch nb;
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_true(ev.present && ev.durable && ev.completed && ev.partition_ok);
		chain_follower f = chain_follower_of(proven(), chain_follower::cursor_ok);
		f.applied_lsn = 1500;
		chain_master_view m = view("E2", "SRC2", "M2", "continued");
		const chain_result ok = decide_chain(f, m, ev, nb);
		cut_assert_equal_int(chain_continue_successor, ok.decision);
		// another partition's record is a binding mismatch
		evidence_of_probe(r, 4, ev, nb, true);
		cut_assert_false(ev.partition_ok);
		cut_assert_equal_int(reason_binding_mismatch, decide_chain(f, m, ev, nb).reason);
		// "p30-..." is not partition 3
		r.hid = "p30-a1-900";
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_false(ev.partition_ok);
		// caught_up = 0, and the first batch not S+1
		cut_assert_true(parse_probe_reply(reply_with_record(), r));
		r.caught_up = false;
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_equal_int(reason_successor_not_caught_up, decide_chain(f, m, ev, nb).reason);
		cut_assert_true(parse_probe_reply(reply_with_record("NEXT 503"), r));
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_equal_int(reason_gap, decide_chain(f, m, ev, nb).reason);
		cut_assert_true(parse_probe_reply(reply_with_record("NEXT none"), r));
		evidence_of_probe(r, 3, ev, nb, true);
		cut_assert_equal_int(chain_wait, decide_chain(f, m, ev, nb).decision);
	}

	string switch_record(const string& from = "E1", const string& to = "E2") {
		return "v1 p3-a1-900 " + from + " " + to + " 500 M1 SRC1 M2 SRC2 1500 1 4 7 completed follower LOC1";
	}

	local_view switched_db() {
		local_view l = proven();
		l.epoch = "E2";
		l.master_id = "M2";
		l.cursor = 500;
		return l;
	}

	void test_reconcile_advances_the_state_only_to_the_chain_the_database_switched_to() {
		state_record out;
		cut_assert_true(reconcile_state(switched_db(), switch_record(), out));
		cut_assert_equal_string("E2", out.epoch.c_str());
		cut_assert_equal_string("SRC2", out.incarnation.c_str());
		cut_assert_equal_string("M2", out.master_id.c_str());
		cut_assert_equal_int(500, (int)out.seed_seq);
		cut_assert_equal_string("LOC1", out.local_incarnation.c_str());
		cut_assert_equal_int(state_record::phase_following, out.phase);
		// the cursor moved on since: fine; below S: not
		local_view l = switched_db();
		l.cursor = 640;
		cut_assert_true(reconcile_state(l, switch_record(), out));
		l.cursor = 499;
		cut_assert_false(reconcile_state(l, switch_record(), out));
		// nothing to reconcile when the epochs agree, or there is no record
		cut_assert_false(reconcile_state(proven(), switch_record(), out));
		cut_assert_false(reconcile_state(switched_db(), "", out));
		// a record from another chain, another copy, an unfinished or malformed one
		cut_assert_false(reconcile_state(switched_db(), switch_record("E0", "E2"), out));
		cut_assert_false(reconcile_state(switched_db(), switch_record("E1", "E3"), out));
		l = switched_db();
		l.master_id = "M9";
		cut_assert_false(reconcile_state(l, switch_record(), out));
		l = switched_db();
		l.incarnation = "LOC2";
		cut_assert_false(reconcile_state(l, switch_record(), out));
		l = switched_db();
		l.state.phase = state_record::phase_seeding;
		cut_assert_false(reconcile_state(l, switch_record(), out));
		cut_assert_false(reconcile_state(switched_db(), "v1 p3-a1-900 E1 E2 500 M1 SRC1 M2 SRC2 1500 0 4 7 completed follower LOC1", out));
		cut_assert_false(reconcile_state(switched_db(), "v1 junk", out));
	}

	void test_status_line_counts_the_switches() {
		partition_status s;
		cut_assert_not_null(strstr(format_status(s, 1).c_str(), "continued_count=0 continued_unix=0 continued_hid=-"));
		s.continued_count = 2;
		s.continued_unix = 77;
		s.continued_hid = "p0-a1-9";
		cut_assert_not_null(strstr(format_status(s, 1).c_str(), "continued_count=2 continued_unix=77 continued_hid=p0-a1-9"));
	}
	// }}}

	// {{{ finding the master
	vector<string> nodes() {
		vector<string> v;
		v.push_back("STAT a.example:12121:role master");
		v.push_back("STAT a.example:12121:state active");
		v.push_back("STAT a.example:12121:partition 0");
		v.push_back("STAT b.example:12121:role slave");
		v.push_back("STAT b.example:12121:state active");
		v.push_back("STAT b.example:12121:partition 0");
		v.push_back("STAT c.example:12121:role master");
		v.push_back("STAT c.example:12121:state active");
		v.push_back("STAT c.example:12121:partition 1");
		v.push_back("STAT p.example:12121:role proxy");
		v.push_back("STAT p.example:12121:state active");
		v.push_back("STAT p.example:12121:partition -1");
		return v;
	}

	void test_find_master_by_partition() {
		string host, why;
		int port = 0;
		cut_assert_true(parse_stats_nodes(nodes(), 0, host, port, why));
		cut_assert_equal_string("a.example", host.c_str());
		cut_assert_equal_int(12121, port);
		cut_assert_true(parse_stats_nodes(nodes(), 1, host, port, why));
		cut_assert_equal_string("c.example", host.c_str());
		cut_assert_false(parse_stats_nodes(nodes(), 2, host, port, why));
		cut_assert_equal_string("no_active_master", why.c_str());
	}

	void test_tail_candidates_are_the_other_nodes_of_the_partition() {
		// a follower restarted around a planned switch asks the nodes but the new master: the slave, and the demoted old
		// master (a proxy by now, partition -1); not a node of another partition
		const vector<string> c = parse_stats_node_candidates(nodes(), 0, "a.example:12121");
		cut_assert_equal_int(2, static_cast<int>(c.size()));
		cut_assert_equal_string("b.example:12121", c[0].c_str());
		cut_assert_equal_string("p.example:12121", c[1].c_str());
		const vector<string> d = parse_stats_node_candidates(nodes(), 1, "c.example:12121");
		cut_assert_equal_int(1, static_cast<int>(d.size()));
		cut_assert_equal_string("p.example:12121", d[0].c_str());
		cut_assert_true(parse_stats_node_candidates(vector<string>(), 0, "a.example:12121").empty());
	}

	void test_find_master_is_unknown_while_a_switch_is_in_progress() {
		string host, why;
		int port = 0;
		vector<string> v = nodes();
		v.push_back("STAT d.example:12121:role master");
		v.push_back("STAT d.example:12121:state active");
		v.push_back("STAT d.example:12121:partition 0");
		cut_assert_false(parse_stats_nodes(v, 0, host, port, why));
		cut_assert_equal_string("several_active_masters", why.c_str());
		v = nodes();
		v[1] = "STAT a.example:12121:state prepare";
		cut_assert_false(parse_stats_nodes(v, 0, host, port, why));
		cut_assert_equal_string("no_active_master", why.c_str());
		v = nodes();
		v[1] = "STAT a.example:12121:state down";
		cut_assert_false(parse_stats_nodes(v, 0, host, port, why));
	}

	void test_find_master_ignores_what_is_not_a_stat_line() {
		string host, why;
		int port = 0;
		vector<string> v = nodes();
		v.insert(v.begin(), "SERVER_ERROR nope");
		v.push_back("");
		v.push_back("STAT broken");
		cut_assert_true(parse_stats_nodes(v, 0, host, port, why));
		cut_assert_equal_string("a.example", host.c_str());
	}

	void test_split_host_port() {
		string h;
		int p = 0;
		cut_assert_true(split_host_port("host:12121", h, p));
		cut_assert_equal_string("host", h.c_str());
		cut_assert_equal_int(12121, p);
		cut_assert_false(split_host_port("host", h, p));
		cut_assert_false(split_host_port(":1", h, p));
		cut_assert_false(split_host_port("h:", h, p));
		cut_assert_false(split_host_port("h:0", h, p));
		cut_assert_false(split_host_port("h:70000", h, p));
		cut_assert_false(split_host_port("h:12x", h, p));
	}
	// }}}

	// {{{ configuration
	const char* const good_config =
		"# an external standby\n"
		"discovery = a.example:12121, b.example:12121\n"
		"max_batches = 500\n"
		"max_response_bytes = 2097152\n"
		"retry_initial_ms = 500\n"
		"retry_max_ms = 20000\n"
		"reseed_min_interval_s = 30\n"
		"sync_writes = true\n"
		"\n"
		"[partition 0]\n"
		"data_dir = /var/lib/flare-standby/p0\n"
		"\n"
		"[partition 1]\n"
		"source = c.example:12121\n"
		"data_dir = /var/lib/flare-standby/p1\n";

	void test_config_parse_and_validate() {
		config c;
		string err;
		cut_assert_equal_int(0, parse_config(good_config, c, err));
		cut_assert_equal_int(0, validate_config(c, err));
		cppcut_assert_equal(static_cast<size_t>(2), c.discovery.size());
		cppcut_assert_equal(static_cast<size_t>(2), c.partitions.size());
		cppcut_assert_equal(static_cast<uint64_t>(500), c.max_batches);
		cppcut_assert_equal(static_cast<uint64_t>(2097152), c.max_response_bytes);
		cut_assert_equal_int(500, c.retry_initial_ms);
		cut_assert_equal_int(30, c.reseed_min_interval_s);
		cut_assert_true(c.sync_writes);
		cut_assert_equal_string("", c.partitions[0].source.c_str());
		cut_assert_equal_string("c.example:12121", c.partitions[1].source.c_str());
		cut_assert_equal_int(1, c.partitions[1].partition);
	}

	void test_config_defaults_are_bounded() {
		config c;
		string err;
		cut_assert_equal_int(0, parse_config("discovery = a:1\n[partition 0]\ndata_dir = /d\n", c, err));
		cut_assert_equal_int(0, validate_config(c, err));
		cut_assert_true(c.max_batches > 0 && c.max_response_bytes > 0);
		cut_assert_true(c.reseed_min_interval_s > 0);
		cut_assert_true(c.sync_writes);		// the cursor is durable by default
	}

	void test_config_parse_errors() {
		config c;
		string err;
		cut_assert_equal_int(-1, parse_config("bogus_key = 1\n", c, err));
		cut_assert_equal_int(-1, parse_config("max_batches = many\n", c, err));
		cut_assert_equal_int(-1, parse_config("max_batches = -1\n", c, err));
		cut_assert_equal_int(-1, parse_config("[partition x]\n", c, err));
		cut_assert_equal_int(-1, parse_config("[partition 0\n", c, err));
		cut_assert_equal_int(-1, parse_config("[other]\n", c, err));
		cut_assert_equal_int(-1, parse_config("[partition 0]\nbogus = 1\n", c, err));
		cut_assert_equal_int(-1, parse_config("[partition 0]\n[partition 0]\n", c, err));
		cut_assert_equal_int(-1, parse_config("no equals sign\n", c, err));
		cut_assert_equal_int(-1, parse_config("sync_writes = maybe\n", c, err));
	}

	void test_config_validation() {
		string err;
		config c;
		cut_assert_equal_int(0, parse_config(good_config, c, err));
		config d = c;
		d.partitions.clear();
		cut_assert_equal_int(-1, validate_config(d, err));
		// the requests must be bounded
		d = c; d.max_batches = 0;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.max_batches = 100001;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.max_response_bytes = 0;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.max_response_bytes = (64ULL << 20) + 1;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.retry_max_ms = d.retry_initial_ms - 1;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.unprovable_limit = 0;
		cut_assert_equal_int(-1, validate_config(d, err));
		// a data directory per partition, absolute, never shared
		d = c; d.partitions[0].data_dir = "relative";
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.partitions[1].data_dir = d.partitions[0].data_dir;
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.partitions[0].data_dir.clear();
		cut_assert_equal_int(-1, validate_config(d, err));
		// every partition must have a way to find its master
		d = c; d.discovery.clear();
		cut_assert_equal_int(-1, validate_config(d, err));		// partition 0 has no source
		d = c; d.partitions[1].source = "nonsense";
		cut_assert_equal_int(-1, validate_config(d, err));
		d = c; d.discovery[0] = "nonsense";
		cut_assert_equal_int(-1, validate_config(d, err));
	}
	// }}}

	// {{{ status line
	void test_status_line() {
		partition_status s;
		s.partition = 3;
		s.phase = "following";
		s.source = "a:12121";
		s.epoch = "E1";
		s.incarnation = "SRC1";
		s.master_id = "M1";
		s.cursor = 900;
		s.source_latest = 1000;
		s.last_contact_unix = 1000;
		s.behind_since_unix = 970;
		s.snapshots = 2;
		s.snapshot_bytes = 123456;
		s.snapshot_last_ms = 4200;
		s.failclosed_count = 1;
		s.failclosed_reason = "lsn_purged";
		s.failclosed_unix = 500;
		const string line = format_status(s, 1005);
		cut_assert_not_null(strstr(line.c_str(), "partition=3 "));
		cut_assert_not_null(strstr(line.c_str(), "cursor=900 "));
		cut_assert_not_null(strstr(line.c_str(), "source_latest=1000 "));
		cut_assert_not_null(strstr(line.c_str(), "lag_lsn=100 "));
		cut_assert_not_null(strstr(line.c_str(), "lag_seconds=35 "));
		cut_assert_not_null(strstr(line.c_str(), "contact_age_seconds=5 "));
		cut_assert_not_null(strstr(line.c_str(), "snapshots=2 "));
		cut_assert_not_null(strstr(line.c_str(), "snapshot_bytes=123456 "));
		cut_assert_not_null(strstr(line.c_str(), "snapshot_last_ms=4200 "));
		cut_assert_not_null(strstr(line.c_str(), "failclosed_reason=lsn_purged "));
		cut_assert_not_null(strstr(line.c_str(), "epoch=E1 incarnation=SRC1 master_id=M1 "));
	}

	void test_status_line_caught_up_and_never_contacted() {
		partition_status s;
		s.partition = 0;
		s.cursor = 10;
		s.source_latest = 10;
		const string line = format_status(s, 1000);
		cut_assert_not_null(strstr(line.c_str(), "lag_lsn=0 "));
		cut_assert_not_null(strstr(line.c_str(), "lag_seconds=0 "));
		cut_assert_not_null(strstr(line.c_str(), "contact_age_seconds=-1 "));
		cut_assert_not_null(strstr(line.c_str(), "failclosed_reason=- "));
		cut_assert_not_null(strstr(line.c_str(), "source=- "));
	}

	void test_status_line_is_one_token_per_value() {
		partition_status s;
		s.failclosed_reason = "wire_fault: crc mismatch";
		s.last_error = "seed: the source changed";
		const string line = format_status(s, 1);
		cut_assert_not_null(strstr(line.c_str(), "failclosed_reason=wire_fault:_crc_mismatch "));
		cut_assert_not_null(strstr(line.c_str(), "last_error=seed:_the_source_changed"));
		cut_assert_null(strchr(line.c_str(), '\n'));
	}
	// }}}

	// {{{ restore
	config restore_cfg(const string& text) {
		config c;
		string err;
		cut_assert_equal_int(0, parse_config(text, c, err));
		return c;
	}

	void test_restore_partitions_must_be_0_to_n_minus_1() {
		string err;
		config ok = restore_cfg("discovery = h:1\n[partition 1]\ndata_dir = /b\n[partition 0]\ndata_dir = /a\n");
		cut_assert_equal_int(0, validate_restore_partitions(ok, err));
		config gap = restore_cfg("discovery = h:1\n[partition 0]\ndata_dir = /a\n[partition 2]\ndata_dir = /c\n");
		cut_assert_equal_int(-1, validate_restore_partitions(gap, err));
		cut_assert_not_null(strstr(err.c_str(), "0..1"));
		config from1 = restore_cfg("discovery = h:1\n[partition 1]\ndata_dir = /a\n");
		cut_assert_equal_int(-1, validate_restore_partitions(from1, err));
	}

	// a part of the partitions restored from this host: the new cluster's partition count is stated
	void test_restore_a_subset_with_cluster_partitions() {
		string err;
		config part = restore_cfg("cluster_partitions = 4\ndiscovery = h:1\n[partition 2]\ndata_dir = /c\n");
		cut_assert_equal_int(4, part.cluster_partitions);
		cut_assert_equal_int(0, validate_restore_partitions(part, err));
		config two = restore_cfg("cluster_partitions = 4\ndiscovery = h:1\n[partition 3]\ndata_dir = /d\n[partition 0]\ndata_dir = /a\n");
		cut_assert_equal_int(0, validate_restore_partitions(two, err));
		config all = restore_cfg("cluster_partitions = 2\ndiscovery = h:1\n[partition 0]\ndata_dir = /a\n[partition 1]\ndata_dir = /b\n");
		cut_assert_equal_int(0, validate_restore_partitions(all, err));
	}

	// fail closed: a partition outside the stated count, or more sections than the count, is refused
	void test_restore_cluster_partitions_refuses_what_cannot_line_up() {
		string err;
		config out = restore_cfg("cluster_partitions = 2\ndiscovery = h:1\n[partition 2]\ndata_dir = /c\n");
		cut_assert_equal_int(-1, validate_restore_partitions(out, err));
		cut_assert_not_null(strstr(err.c_str(), "0..1"));
		config many = restore_cfg("cluster_partitions = 1\ndiscovery = h:1\n[partition 0]\ndata_dir = /a\n[partition 1]\ndata_dir = /b\n");
		cut_assert_equal_int(-1, validate_restore_partitions(many, err));
		// without the count a subset stays refused, and the message says how to restore only some
		config gap = restore_cfg("discovery = h:1\n[partition 0]\ndata_dir = /a\n[partition 2]\ndata_dir = /c\n");
		cut_assert_equal_int(-1, validate_restore_partitions(gap, err));
		cut_assert_equal_int(0, gap.cluster_partitions);
		config from1 = restore_cfg("discovery = h:1\n[partition 1]\ndata_dir = /a\n");
		cut_assert_equal_int(-1, validate_restore_partitions(from1, err));
		cut_assert_not_null(strstr(err.c_str(), "cluster_partitions"));
	}

	void test_cluster_partitions_must_be_a_positive_count() {
		config c;
		string err;
		cut_assert_equal_int(-1, parse_config("cluster_partitions = 0\n[partition 0]\ndata_dir = /a\n", c, err));
		cut_assert_equal_int(-1, parse_config("cluster_partitions = x\n[partition 0]\ndata_dir = /a\n", c, err));
		// the follower accepts the same file (the key is the restore's, ignored there)
		cut_assert_equal_int(0, parse_config("cluster_partitions = 4\ndiscovery = h:1\n[partition 3]\ndata_dir = /a\n", c, err));
		cut_assert_equal_int(0, validate_config(c, err));
	}

	void test_restore_accepts_only_a_proven_copy() {
		expect(act_follow, "restorable", check_restore(proven(), false));
	}

	void test_restore_refuses_an_interrupted_swap_first() {
		expect(act_reseed, "interrupted_swap", check_restore(proven(), true));
	}

	void test_restore_refuses_a_copy_that_was_mid_snapshot_or_unrecorded() {
		local_view l = proven();
		l.state.phase = state_record::phase_seeding;
		expect(act_reseed, "interrupted_snapshot", check_restore(l, false));
		l = proven();
		l.state = state_record();
		expect(act_reseed, "no_state", check_restore(l, false));
	}

	void test_restore_refuses_a_copy_changed_under_its_record() {
		local_view l = proven();
		l.master_id = "M2";
		expect(act_reseed, "local_master_id_changed", check_restore(l, false));
		l = proven();
		l.incarnation = "OTHER";
		expect(act_reseed, "local_copy_replaced", check_restore(l, false));
		l = proven();
		l.cursor = 0;
		expect(act_reseed, "local_identity_missing", check_restore(l, false));
	}
	// }}}

	// {{{ restore: every partition is judged before any is pushed
	struct restore_fixture {
		std::vector<restore_probe> probes;
		std::vector<int> dest;			// exit code the destination check answers per partition
		std::vector<bool> push_ok;
		std::vector<size_t> pushed;
		explicit restore_fixture(size_t n): probes(n), dest(n, 0), push_ok(n, true) {
			for (size_t i = 0; i < n; i++) {
				probes[i].partition = static_cast<int>(i);
				probes[i].state_ok = true;
				probes[i].opened = true;
				probes[i].view = proven();
			}
		}
		void probe(size_t i, restore_probe& p) { p = probes[i]; }
		int destination(size_t i, std::string&) { return dest[i]; }
		bool push(size_t i) { pushed.push_back(i); return push_ok[i]; }
		int run(std::string& reason) {
			struct pr { restore_fixture* f; void operator()(size_t i, restore_probe& p) const { f->probe(i, p); } };
			struct de { restore_fixture* f; int operator()(size_t i, std::string& r) const { return f->destination(i, r); } };
			struct pu { restore_fixture* f; bool operator()(size_t i) const { return f->push(i); } };
			pr a = { this }; de b = { this }; pu c = { this };
			return restore_execute(probes.size(), a, b, c, reason);
		}
	};

	void test_restore_pushes_all_partitions_when_every_check_passes() {
		restore_fixture f(3);
		std::string reason;
		cut_assert_equal_int(0, f.run(reason));
		cut_assert_equal_int(3, static_cast<int>(f.pushed.size()));
	}

	void test_restore_pushes_nothing_when_a_later_partition_changed_identity() {
		restore_fixture f(3);
		f.probes[2].view.master_id = "OTHER";
		std::string reason;
		cut_assert_equal_int(3, f.run(reason));
		cut_assert_equal_int(0, static_cast<int>(f.pushed.size()));
		cut_assert_true(reason.find("partition 2") == 0, cut_message("reason: %s", reason.c_str()));
	}

	void test_restore_pushes_nothing_when_a_later_database_does_not_open() {
		restore_fixture f(2);
		f.probes[1].opened = false;
		std::string reason;
		cut_assert_equal_int(4, f.run(reason));
		cut_assert_equal_int(0, static_cast<int>(f.pushed.size()));
	}

	void test_restore_pushes_nothing_when_a_later_state_or_sentinel_is_bad() {
		restore_fixture f(2);
		f.probes[1].state_ok = false;
		std::string reason;
		cut_assert_equal_int(3, f.run(reason));
		cut_assert_equal_int(0, static_cast<int>(f.pushed.size()));
		restore_fixture g(2);
		g.probes[1].sentinel = true;
		cut_assert_equal_int(3, g.run(reason));
		cut_assert_equal_int(0, static_cast<int>(g.pushed.size()));
	}

	void test_restore_pushes_nothing_when_a_destination_is_not_empty() {
		restore_fixture f(2);
		f.dest[1] = 6;
		std::string reason;
		cut_assert_equal_int(6, f.run(reason));
		cut_assert_equal_int(0, static_cast<int>(f.pushed.size()));
	}

	void test_restore_a_failed_push_stops_the_rest() {
		restore_fixture f(3);
		f.push_ok[1] = false;
		std::string reason;
		cut_assert_equal_int(5, f.run(reason));
		cut_assert_equal_int(2, static_cast<int>(f.pushed.size()));	// partition 0 pushed, 1 failed, 2 not attempted
	}

	void test_stat_value_parse() {
		std::vector<std::string> lines;
		lines.push_back("STAT pid 12");
		lines.push_back("STAT curr_items 0");
		uint64_t v = 99;
		cut_assert_true(parse_stat_uint(lines, "curr_items", v));
		cut_assert_equal_int(0, static_cast<int>(v));
		lines[1] = "STAT curr_items 41";
		cut_assert_true(parse_stat_uint(lines, "curr_items", v));
		cut_assert_equal_int(41, static_cast<int>(v));
		lines[1] = "STAT curr_items x";
		cut_assert_false(parse_stat_uint(lines, "curr_items", v));
		cut_assert_false(parse_stat_uint(lines, "missing", v));
	}
	// }}}

	// {{{ HOLD_COPY (STANDBY-RESEED-POLICY): the first-seed latch, the hold, the user's reset
	seed_gate gate(bool latch_set, bool copy_empty, bool running = false, bool reset = false) {
		seed_gate g;
		g.latch_set = latch_set;
		g.copy_empty = copy_empty;
		g.first_seed_running = running;
		g.reset_requested = reset;
		return g;
	}

	// the latch states: absent + empty copy = the one automatic seed
	void test_first_seed_only_when_no_latch_and_empty() {
		expect(act_reseed, "first_seed", apply_seed_policy(verdict(act_reseed, "no_state"), gate(false, true)));
		// no latch but the copy holds data (a directory somebody filled, a lost latch file): never an automatic seed
		expect(act_hold, "no_state", apply_seed_policy(verdict(act_reseed, "no_state"), gate(false, false)));
		// the latch is set (a seed was started once): an empty copy is NOT a first seed
		expect(act_hold, "no_state", apply_seed_policy(verdict(act_reseed, "no_state"), gate(true, true)));
		expect(act_hold, "no_state", apply_seed_policy(verdict(act_reseed, "no_state"), gate(true, false)));
		// the default gate (nothing known) holds
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), seed_gate()));
	}

	void test_the_first_seed_of_this_process_may_be_retried() {
		// the source was busy / the transfer broke: the same first seed is tried again, nothing is lost
		expect(act_reseed, "first_seed_retry", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate(true, true, true)));
		// after a restart the process has not started it: held
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate(true, true, false)));
	}

	// every row of the decision table that used to re-seed is a hold once a copy exists
	void test_every_reseed_row_is_a_hold_for_an_established_copy() {
		const char* const rows[] = {
			"no_state", "interrupted_snapshot", "state_incomplete", "local_identity_missing", "local_epoch_changed",
			"local_master_id_changed", "local_copy_replaced", "cursor_below_seed", "lsn_purged", "lsn_ahead",
			"wire_fault:crc_mismatch", "wire_fault:gap", "wire_fault:duplicate", "wire_fault:overlap",
			"unprovable_limit:x", "request_not_allowed:identity_unknown",
			"identity_changed/no_evidence", "identity_changed/not_continued", "x/not_durable", "x/not_completed",
			"x/binding_mismatch", "x/receipt_incomplete", "x/old_last_unknown", "x/behind_old_last", "x/ahead_of_old_last",
			"x/successor_not_caught_up", "x/gap", "x/overlap", "x/cursor_unservable", "x/follower_identity",
			"wait_limit:same_epoch_other_copy", "wait_limit:unobservable", "wait_limit:identity_unchanged_after_mismatch",
			"continue_refused:cursor_moved",
		};
		for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
			// latch set, a real copy: a hold, whatever the reason
			expect(act_hold, rows[i], apply_seed_policy(verdict(act_reseed, rows[i]), gate(true, false)));
			// even an EMPTY copy with the latch set (somebody emptied it, or the first seed never finished)
			expect(act_hold, rows[i], apply_seed_policy(verdict(act_reseed, rows[i]), gate(true, true)));
		}
		// a verdict that is not a re-seed passes through
		expect(act_follow, "ok", apply_seed_policy(verdict(act_follow, "ok"), gate(true, false)));
		expect(act_retry, "transport", apply_seed_policy(verdict(act_retry, "transport"), gate(true, false)));
		expect(act_continue, "continued", apply_seed_policy(verdict(act_continue, "continued"), gate(true, false)));
	}

	// the identity judge's re-seed verdicts, as the follower's loop sees them
	void test_failover_and_a_foreign_master_hold_the_copy() {
		no_evidence_source none;
		const verdict failover = judge_identity(proven(), view("E2", "SRC2", "M2", "failover"), none, 1, 3);
		expect(act_reseed, "not_continued", failover);
		expect(act_hold, "not_continued", apply_seed_policy(failover, gate(true, false)));
		// an empty / other-lineage master that names a new epoch with no record
		const verdict other = judge_identity(proven(), view("E9", "SRC9", "M9", ""), none, 1, 3);
		expect(act_hold, "not_continued", apply_seed_policy(other, gate(true, false)));
		// a planned handover whose receipt is incomplete: the cluster is not proven
		class no_cluster : public evidence_source {
		public:
			virtual bool read(const chain_follower& f, const chain_master_view& m, chain_evidence& ev, chain_next_batch& nb) {
				full_evidence full;
				full.read(f, m, ev, nb);
				ev.cluster_ok = false;
				return true;
			}
		} nc;
		const verdict v = judge_identity(proven(), view("E2", "SRC2", "M2", "continued"), nc, 1, 3);
		expect(act_reseed, "receipt_incomplete", v);
		expect(act_hold, "receipt_incomplete", apply_seed_policy(v, gate(true, false)));
		// and the complete receipt still continues: a hold is for what is not proven
		full_evidence full;
		expect(act_continue, "continued", judge_identity(proven(), view("E2", "SRC2", "M2", "continued"), full, 1, 3));
	}

	void test_a_user_reset_takes_a_snapshot_in_every_state() {
		expect(act_reseed, "user_reset", apply_seed_policy(verdict(act_reseed, "no_evidence"), gate(true, false, false, true)));
		expect(act_reseed, "user_reset", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate(true, true, false, true)));
	}

	void test_hold_kinds() {
		cut_assert_equal_string("unplanned_failover", hold_kind("identity_changed/not_continued").c_str());
		cut_assert_equal_string("unplanned_failover", hold_kind("identity_changed/no_evidence").c_str());
		// the old master's tail was read to its end first: a planned switch whose history was not continued
		cut_assert_equal_string("planned_switch_not_continued", hold_kind("identity_changed/not_continued", true).c_str());
		cut_assert_equal_string("planned_switch_not_continued", hold_kind("not_continued", true).c_str());
		cut_assert_equal_string("unplanned_failover", hold_kind("not_continued", false).c_str());
		// the tail only changes the class of the continuation verdicts
		cut_assert_equal_string("receipt_mismatch", hold_kind("gap", true).c_str());
		cut_assert_equal_string("source_identity", hold_kind("unobservable", true).c_str());
		cut_assert_equal_string("receipt_mismatch", hold_kind("identity_changed/binding_mismatch").c_str());
		cut_assert_equal_string("receipt_mismatch", hold_kind("identity_changed/receipt_incomplete").c_str());
		cut_assert_equal_string("receipt_mismatch", hold_kind("identity_changed/behind_old_last").c_str());
		cut_assert_equal_string("receipt_mismatch", hold_kind("continue_refused:cursor_moved").c_str());
		cut_assert_equal_string("cursor_unservable", hold_kind("lsn_purged").c_str());
		cut_assert_equal_string("cursor_unservable", hold_kind("lsn_ahead").c_str());
		cut_assert_equal_string("source_identity", hold_kind("identity_changed/wait_limit:same_epoch_other_copy").c_str());
		cut_assert_equal_string("wire_fault", hold_kind("wire_fault:gap").c_str());
		cut_assert_equal_string("local_record", hold_kind("interrupted_snapshot").c_str());
		cut_assert_equal_string("local_record", hold_kind("local_copy_replaced").c_str());
		cut_assert_equal_string("local_record", hold_kind("no_state").c_str());
		cut_assert_equal_string("other", hold_kind("something_new").c_str());
	}

	void test_latch_record_round_trip_and_untrusted_forms() {
		latch_record l;
		l.partition = 3;
		l.first_seed_unix = 1700000123;
		latch_record got;
		cut_assert_equal_int(0, parse_latch(format_latch(l), got));
		cut_assert_equal_int(3, got.partition);
		cut_assert_equal_int(1700000123, static_cast<int>(got.first_seed_unix));
		// a torn, headerless, duplicated or incomplete latch is "unreadable" (the caller reads that as SET)
		const string ok = format_latch(l);
		cut_assert_equal_int(-1, parse_latch(ok.substr(0, ok.size() - 1), got));		// no final newline
		cut_assert_equal_int(-1, parse_latch(ok.substr(0, ok.size() - 4), got));		// no `end`
		cut_assert_equal_int(-1, parse_latch("partition 3\nfirst_seed_unix 1\nend\n", got));
		cut_assert_equal_int(-1, parse_latch("FLARE_STANDBY_LATCH 1\npartition 3\nend\n", got));
		cut_assert_equal_int(-1, parse_latch("FLARE_STANDBY_LATCH 1\npartition 3\npartition 3\nfirst_seed_unix 1\nend\n", got));
		cut_assert_equal_int(-1, parse_latch("FLARE_STANDBY_LATCH 1\npartition 3\nfirst_seed_unix 1\nend\nextra\n", got));
		cut_assert_equal_int(-1, parse_latch("FLARE_STANDBY_LATCH 1\npartition x\nfirst_seed_unix 1\nend\n", got));
		cut_assert_equal_int(-1, parse_latch("", got));
	}

	void test_latch_is_set_reads_every_state_as_set_but_absent() {
		latch_record l;
		l.partition = 3;
		l.first_seed_unix = 1700000000;
		bool readable = false;
		// absent, no seed ever started: the only "not set"
		cut_assert_false(latch_is_set(false, "", 3, false, &readable));
		// absent, but the durable state says a seed was started (a directory that predates the latch)
		cut_assert_true(latch_is_set(false, "", 3, true));
		// present and intact
		cut_assert_true(latch_is_set(true, format_latch(l), 3, false, &readable));
		cut_assert_true(readable);
		// present but torn / garbage / another partition's: still SET, never "absent"
		cut_assert_true(latch_is_set(true, "", 3, false, &readable));
		cut_assert_false(readable);
		cut_assert_true(latch_is_set(true, "garbage\n", 3, false, &readable));
		cut_assert_false(readable);
		cut_assert_true(latch_is_set(true, format_latch(l), 4, false, &readable));
		cut_assert_false(readable);
	}

	// A restart: the latch written before the first snapshot is read back from disk, and the empty copy it
	// leaves behind (the seed never finished) is held, not seeded.
	void test_the_latch_survives_a_restart() {
		const string dir = "/tmp/test_wal_standby_latch_" + string(cut_take_printf("%d", (int)getpid()));
		cut_remove_path(dir.c_str(), NULL);
		cut_assert_equal_int(0, mkdir(dir.c_str(), 0755));
		latch_record l;
		l.partition = 0;
		l.first_seed_unix = 1700000000;
		{
			ofstream f((dir + "/" + kLatchFileName).c_str());
			f << format_latch(l);
		}
		// the "restarted" process: no state worth anything (phase none), an empty database
		string text;
		{
			ifstream f((dir + "/" + kLatchFileName).c_str());
			stringstream ss;
			ss << f.rdbuf();
			text = ss.str();
		}
		seed_gate g;
		g.latch_set = latch_is_set(!text.empty(), text, 0, false);
		g.copy_empty = true;
		cut_assert_true(g.latch_set);
		expect(act_hold, "no_state", apply_seed_policy(verdict(act_reseed, "no_state"), g));
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
		// the same directory before any latch: a first seed
		g.latch_set = latch_is_set(false, "", 0, false);
		expect(act_reseed, "first_seed", apply_seed_policy(verdict(act_reseed, "no_state"), g));
		cut_remove_path(dir.c_str(), NULL);
	}

	// {{{ a restart during the FIRST seed resumes it (no seed was ever proven in this directory)
	seed_gate gate_proven(bool latch_set, bool ever_proven, bool reset = false) {
		seed_gate g;
		g.latch_set = latch_set;
		g.copy_empty = false;		// a partial restore: the database is not empty
		g.ever_proven = ever_proven;
		g.reset_requested = reset;
		return g;
	}

	void test_never_proven_interrupted_snapshot_resumes() {
		expect(act_reseed, "first_seed_resume", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate_proven(true, false)));
		expect(act_reseed, "first_seed_resume", apply_seed_policy(verdict(act_reseed, "no_state"), gate_proven(true, false)));
	}

	void test_proven_interrupted_snapshot_holds() {
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate_proven(true, true)));
		expect(act_hold, "cursor_below_seed", apply_seed_policy(verdict(act_reseed, "cursor_below_seed"), gate_proven(true, true)));
		// the default gate is fail closed
		cut_assert_true(seed_gate().ever_proven);
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), seed_gate()));
	}

	void test_user_reset_is_unchanged_by_ever_proven() {
		expect(act_reseed, "user_reset", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate_proven(true, true, true)));
		expect(act_reseed, "user_reset", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), gate_proven(true, false, true)));
		// a verdict that is not a re-seed passes through
		expect(act_hold, "x", apply_seed_policy(verdict(act_hold, "x"), gate_proven(true, false)));
	}

	void test_proven_record_round_trip_and_untrusted_forms() {
		proven_record r;
		r.partition = 2;
		r.proven_unix = 1700000777;
		proven_record got;
		const string ok = format_proven(r);
		cut_assert_equal_int(0, parse_proven(ok, got));
		cut_assert_equal_int(2, got.partition);
		cut_assert_equal_int(1700000777, static_cast<int>(got.proven_unix));
		cut_assert_equal_int(-1, parse_proven(ok.substr(0, ok.size() - 1), got));
		cut_assert_equal_int(-1, parse_proven("FLARE_STANDBY_PROVEN 1\npartition 2\nend\n", got));
		cut_assert_equal_int(-1, parse_proven("", got));
	}

	void test_latch_format_2_and_the_old_format() {
		latch_record l;
		l.partition = 3;
		l.first_seed_unix = 1700000000;
		latch_record got;
		cut_assert_equal_int(0, parse_latch(format_latch(l), got));
		cut_assert_true(got.tracks_proven);
		// an old build's latch reads, and is "unknown"
		cut_assert_equal_int(0, parse_latch("FLARE_STANDBY_LATCH 1\npartition 3\nfirst_seed_unix 5\nend\n", got));
		cut_assert_false(got.tracks_proven);
		cut_assert_equal_int(-1, parse_latch("FLARE_STANDBY_LATCH 3\npartition 3\nfirst_seed_unix 5\nend\n", got));
	}

	void test_ever_proven_shows_never_only_when_it_can() {
		latch_record l;
		l.partition = 3;
		const string v2 = format_latch(l);		// written by this directory's own first seed
		// format 2 latch of the own first seed, no proven record, state not following: never proven
		cut_assert_false(ever_proven(file_present, v2, 3, false, file_absent, true));
		// the proven record is there (intact or not), or the state is following: proven
		cut_assert_true(ever_proven(file_present, v2, 3, false, file_present, true));
		cut_assert_true(ever_proven(file_present, v2, 3, true, file_absent, true));
		// the proven record cannot be read (not ENOENT): unknown = proven (HOLD)
		cut_assert_true(ever_proven(file_present, v2, 3, false, file_unknown, true));
		// an unreadable latch, a latch that cannot be read at all, another partition's latch: unknown = proven (HOLD)
		cut_assert_true(ever_proven(file_present, "garbage\n", 3, false, file_absent, true));
		cut_assert_true(ever_proven(file_present, "", 3, false, file_absent, true));
		cut_assert_true(ever_proven(file_unknown, "", 3, false, file_absent, true));
		cut_assert_true(ever_proven(file_present, v2, 4, false, file_absent, true));
		// the old format (an older build): unknown = proven (fail closed)
		cut_assert_true(ever_proven(file_present, "FLARE_STANDBY_LATCH 1\npartition 3\nfirst_seed_unix 5\nend\n", 3, false, file_absent, true));
		// a format 2 latch without the origin, or with an unknown origin: not the own first seed
		cut_assert_true(ever_proven(file_present, "FLARE_STANDBY_LATCH 2\npartition 3\nfirst_seed_unix 5\nend\n", 3, false, file_absent, true));
		cut_assert_true(ever_proven(file_present, "FLARE_STANDBY_LATCH 2\npartition 3\nfirst_seed_unix 5\norigin x\nend\n", 3, false, file_absent, true));
		// a directory that predates the latch: it was seeded (state present, no latch); nothing started: not asked
		cut_assert_true(ever_proven(file_absent, "", 3, false, file_absent, true));
		cut_assert_false(ever_proven(file_absent, "", 3, false, file_absent, false));
		cut_assert_true(ever_proven(file_absent, "", 3, true, file_absent, true));
	}

	// P1-2: a latch written to back-fill a directory that already had a state is never "never proven"
	void test_backfilled_latch_is_proven_now_and_after_a_restart() {
		latch_record b;
		b.partition = 0;
		b.own_first_seed = false;
		const string backfill = format_latch(b);
		latch_record got;
		cut_assert_equal_int(0, parse_latch(backfill, got));
		cut_assert_true(got.tracks_proven);
		cut_assert_false(got.own_first_seed);
		// start 1: no latch, state `seeding`
		seed_gate g;
		g.latch_set = latch_is_set(false, "", 0, true);
		g.copy_empty = false;
		g.ever_proven = ever_proven(file_absent, "", 0, false, file_absent, true);
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
		// a later restart: the backfilled latch is there
		g.latch_set = latch_is_set(true, backfill, 0, true);
		g.ever_proven = ever_proven(file_present, backfill, 0, false, file_absent, true);
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
	}

	// P1-1: a proof file that cannot be read is not an absent one
	void test_unreadable_proof_file_holds() {
		latch_record l;
		l.partition = 0;
		const string latch = format_latch(l);
		seed_gate g;
		g.latch_set = latch_is_set(true, latch, 0, true);
		g.copy_empty = false;
		g.ever_proven = ever_proven(file_present, latch, 0, false, file_unknown, true);
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
		// the same directory with the proof file really absent resumes
		g.ever_proven = ever_proven(file_present, latch, 0, false, file_absent, true);
		expect(act_reseed, "first_seed_resume", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
	}

	// a restart: what the second process reads off the disk decides
	void test_restart_during_the_first_seed_and_after_it() {
		latch_record l;
		l.partition = 0;
		const string latch = format_latch(l);
		seed_gate g;
		g.latch_set = latch_is_set(true, latch, 0, true);		// the state says seeding
		g.copy_empty = false;
		g.ever_proven = ever_proven(file_present, latch, 0, false, file_absent, true);
		expect(act_reseed, "first_seed_resume", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
		// the seed was proven (STANDBY_PROVEN written); a later re-seed verdict holds
		g.ever_proven = ever_proven(file_present, latch, 0, false, file_present, true);
		expect(act_hold, "interrupted_snapshot", apply_seed_policy(verdict(act_reseed, "interrupted_snapshot"), g));
	}
	// }}}

	void test_hold_record_round_trip() {
		hold_record h;
		h.partition = 2;
		h.reason = "identity_changed/not_continued";
		h.kind = hold_kind(h.reason);
		h.since_unix = 1700000500;
		h.epoch = "E1";
		h.incarnation = "SRC1";
		h.master_id = "M1";
		h.cursor = 4242;
		h.source = "10.0.0.9:12121";
		hold_record got;
		cut_assert_equal_int(0, parse_hold(format_hold(h), got));
		cut_assert_equal_int(2, got.partition);
		cut_assert_equal_string(h.reason.c_str(), got.reason.c_str());
		cut_assert_equal_string("unplanned_failover", got.kind.c_str());
		cut_assert_equal_int(1700000500, static_cast<int>(got.since_unix));
		cut_assert_equal_string("E1", got.epoch.c_str());
		cut_assert_equal_int(4242, static_cast<int>(got.cursor));
		cut_assert_equal_string("10.0.0.9:12121", got.source.c_str());
		// empty identity fields survive as empty
		h.epoch.clear();
		h.source.clear();
		cut_assert_equal_int(0, parse_hold(format_hold(h), got));
		cut_assert_true(got.epoch.empty() && got.source.empty());
		// a hold without a reason is not a record (an unreadable hold file is held, not ignored: the IO layer)
		cut_assert_equal_int(-1, parse_hold("FLARE_STANDBY_HOLD 1\npartition 2\nreason -\nkind -\nsince_unix 1\nepoch -\nincarnation -\nmaster_id -\ncursor 1\nsource -\nend\n", got));
		const string ok = format_hold(h);
		cut_assert_equal_int(-1, parse_hold(ok.substr(0, ok.size() - 1), got));
	}

	void test_reset_request_needs_a_reason_and_one_partition() {
		reset_request r;
		r.partition = 1;
		r.requested_unix = 1700000900;
		r.requested_by = "operator";
		r.reason = "master_was_rebuilt_empty";
		reset_request got;
		cut_assert_equal_int(0, parse_reset(format_reset(r), got));
		cut_assert_equal_int(1, got.partition);
		cut_assert_equal_string("operator", got.requested_by.c_str());
		cut_assert_equal_string("master_was_rebuilt_empty", got.reason.c_str());
		// whitespace in a reason is kept on one line
		r.reason = "rebuilt after outage";
		cut_assert_equal_int(0, parse_reset(format_reset(r), got));
		cut_assert_equal_string("rebuilt_after_outage", got.reason.c_str());
		// no reason: not a request
		r.reason = "";
		cut_assert_equal_int(-1, parse_reset(format_reset(r), got));
		cut_assert_equal_int(-1, parse_reset("FLARE_STANDBY_RESET 1\npartition 1\nrequested_unix 1\nrequested_by u\nend\n", got));
	}

	void test_status_line_carries_the_hold_and_the_rpo() {
		partition_status s;
		s.partition = 1;
		s.cursor = 100;
		s.source_latest = 150;
		s.last_contact_unix = 990;
		s.caught_up_unix = 900;
		s.progress_unix = 950;
		s.latch_set = true;
		string line = format_status(s, 1000);
		cut_assert_not_null(strstr(line.c_str(), "hold=0 hold_reason=- hold_kind=- hold_since_unix=0 latch=1 progress_age_seconds=50 rpo_estimate_seconds=100 reset_pending=0"));
		cut_assert_not_null(strstr(line.c_str(), "lag_lsn=50"));
		s.hold = true;
		s.hold_reason = "identity_changed/not_continued";
		s.hold_kind = "unplanned_failover";
		s.hold_since_unix = 960;
		s.reset_pending = true;
		s.reset_reason = "rebuilt after outage";
		line = format_status(s, 1000);
		cut_assert_not_null(strstr(line.c_str(), "hold=1 hold_reason=identity_changed/not_continued hold_kind=unplanned_failover hold_since_unix=960"));
		cut_assert_not_null(strstr(line.c_str(), "reset_pending=1"));
		cut_assert_not_null(strstr(line.c_str(), "reset_reason=rebuilt_after_outage"));
		// never confirmed: -1, not 0
		partition_status n;
		n.partition = 0;
		cut_assert_equal_int(-1, static_cast<int>(rpo_estimate_seconds(n, 1000)));
		cut_assert_not_null(strstr(format_status(n, 1000).c_str(), "progress_age_seconds=-1 rpo_estimate_seconds=-1"));
	}

	void test_reset_count_is_read_back_from_the_reset_log() {
		// what _after_seed_proven appends, one line per finished reset
		const string l1 = "reset partition=0 requested_unix=100 requested_by=ops done_unix=110 reason=first was_held=0 held_reason=- held_cursor=0 cursor=5\n";
		const string l2 = "reset partition=0 requested_unix=200 requested_by=- done_unix=230 reason=e2e-force-reseed was_held=1 held_reason=x held_cursor=9 cursor=14173\n";
		reset_log_summary none = summarize_reset_log("", 0);
		cut_assert_equal_int(0, static_cast<int>(none.count));
		reset_log_summary r = summarize_reset_log(l1 + l2, 0);
		cut_assert_equal_int(2, static_cast<int>(r.count));
		cut_assert_equal_int(230, static_cast<int>(r.last_done_unix));
		cut_assert_equal_string("e2e-force-reseed", r.last_reason.c_str());
		// another partition's line and a torn last line are not counted
		r = summarize_reset_log(l1 + "reset partition=1 requested_unix=1 done_unix=2 reason=z\n" + "reset partition=0 requested_unix=1 done_unix=3 reas", 0);
		cut_assert_equal_int(1, static_cast<int>(r.count));
		cut_assert_equal_string("first", r.last_reason.c_str());
		// a restart: the restored values are what the status line and the metrics show
		partition_status s;
		s.partition = 0;
		s.reset_count = r.count;
		s.reset_unix = r.last_done_unix;
		s.reset_reason = r.last_reason;
		cut_assert_not_null(strstr(format_status(s, 1000).c_str(), "reset_count=1 reset_unix=110 reset_reason=first"));
		cut_assert_not_null(strstr(format_metrics(s, 1000).c_str(), "flare_standby_resets_total{partition=\"0\"} 1\n"));
	}

	void test_rpo_of_a_held_copy_grows_after_a_restart() {
		// the process restarted while the copy was held: nothing was confirmed in it, the hold's start is the floor
		partition_status h;
		h.partition = 0;
		h.hold = true;
		h.hold_since_unix = 900;
		cut_assert_equal_int(100, static_cast<int>(rpo_estimate_seconds(h, 1000)));
		cut_assert_equal_int(160, static_cast<int>(rpo_estimate_seconds(h, 1060)));
		cut_assert_not_null(strstr(format_status(h, 1000).c_str(), "progress_age_seconds=100 rpo_estimate_seconds=100"));
		cut_assert_not_null(strstr(format_status(h, 1060).c_str(), "progress_age_seconds=160 rpo_estimate_seconds=160"));
		cut_assert_not_null(strstr(format_metrics(h, 1060).c_str(), "flare_standby_rpo_estimate_seconds{partition=\"0\"} 160\n"));
		// a confirmation, earlier or later than the hold's start, does not move the base of a held copy
		h.caught_up_unix = 800;
		cut_assert_equal_int(100, static_cast<int>(rpo_estimate_seconds(h, 1000)));
		h.caught_up_unix = 950;
		cut_assert_equal_int(100, static_cast<int>(rpo_estimate_seconds(h, 1000)));
		// monotone over time while held, whatever the confirmations do
		long long last = -1;
		for (int64_t t = 1000; t < 1100; t++) {
			h.caught_up_unix = (t % 3 == 0) ? t : h.caught_up_unix;
			const long long r = rpo_estimate_seconds(h, t);
			cut_assert_operator(r, >=, last);
			last = r;
		}
		h.caught_up_unix = 800;
		// not held and never confirmed: still unknown
		h.hold = false;
		h.caught_up_unix = 0;
		cut_assert_equal_int(-1, static_cast<int>(rpo_estimate_seconds(h, 1000)));
	}

	void test_metrics_text() {
		partition_status s;
		s.partition = 4;
		s.cursor = 100;
		s.source_latest = 130;
		s.last_contact_unix = 995;
		s.caught_up_unix = 900;
		s.latch_set = true;
		string m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_hold{partition=\"4\"} 0\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_lag_lsn{partition=\"4\"} 30\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_last_contact_age_seconds{partition=\"4\"} 5\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_rpo_estimate_seconds{partition=\"4\"} 100\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_latch{partition=\"4\"} 1\n"));
		cut_assert_null(strstr(m.c_str(), "flare_standby_hold_info"));
		s.hold = true;
		s.hold_reason = "identity_changed/not_continued";
		s.hold_kind = "unplanned_failover";
		s.hold_since_unix = 940;
		m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_hold{partition=\"4\"} 1\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_hold_seconds{partition=\"4\"} 60\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_hold_info{partition=\"4\",kind=\"unplanned_failover\",reason=\"identity_changed/not_continued\"} 1\n"));
		// every sample line has a HELP and a TYPE before it
		cut_assert_not_null(strstr(m.c_str(), "# TYPE flare_standby_rpo_estimate_seconds gauge\n"));
		// the reason can never break the label
		s.hold_reason = "a\"b\\c d";
		m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "reason=\"a_b_c_d\""));
	}

	void test_metrics_dir_must_be_absolute() {
		config c;
		string err;
		const string base = "mode = dial\nlisten = 0.0.0.0:12125\ncluster_id = c1\nallow_from = 10.0.0.0/8\n[partition 0]\ndata_dir = /var/lib/s/p0\n";
		cut_assert_equal_int(0, parse_config(base + "", c, err));
		cut_assert_equal_int(0, parse_config("metrics_dir = /var/lib/prom\n" + base, c, err));
		cut_assert_equal_string("/var/lib/prom", c.metrics_dir.c_str());
		cut_assert_equal_int(0, validate_config(c, err));
		cut_assert_equal_int(0, parse_config("metrics_dir = prom\n" + base, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
	}
	// }}}

	// {{{ seed progress (stages, live numbers, the status line, the metrics)
	// the stage sequence of a seed, with the live bytes of the transfer and the rate / time left derived from them
	void test_seed_progress_stage_sequence() {
		seed_progress p;
		cut_assert_false(p.active());
		p.set_stage("verify", 5);			// no seed running: a late callback does not start one
		cut_assert_false(p.active());
		p.begin(100);
		cut_assert_equal_string("transfer", p.stage.c_str());
		cppcut_assert_equal((int64_t)100, p.started_unix);
		p.note_bytes(0, 1000000, 100);
		p.note_bytes(2000000 / 4, 1000000, 110);		// 500 kB in 10 s
		cppcut_assert_equal((uint64_t)500000, p.received);
		cppcut_assert_equal((uint64_t)50000, p.rate_bps(110));
		cppcut_assert_equal(50LL, p.percent());
		cppcut_assert_equal(10LL, p.eta_seconds(110));		// 500 kB left at 50 kB/s
		p.set_stage("verify", 130);
		cut_assert_equal_string("verify", p.stage.c_str());
		cppcut_assert_equal((int64_t)130, p.stage_started_unix);
		cppcut_assert_equal((int64_t)100, p.started_unix);	// the seed's own start does not move
		p.set_stage("verify", 140);						// the same stage again: its clock stays
		cppcut_assert_equal((int64_t)130, p.stage_started_unix);
		p.note_bytes(999, 5, 141);							// bytes are the transfer's: ignored after it
		cppcut_assert_equal((uint64_t)500000, p.received);
		const char* const rest[] = { "restore", "count", "follow-catchup" };
		for (int i = 0; i < 3; i++) {
			p.set_stage(rest[i], 150 + i);
			cut_assert_equal_string(rest[i], p.stage.c_str());
			cppcut_assert_equal((int64_t)(150 + i), p.stage_started_unix);
		}
		p.end();
		cut_assert_false(p.active());
		cppcut_assert_equal((uint64_t)0, p.received);
		cppcut_assert_equal((uint64_t)0, p.total);
		cppcut_assert_equal((int64_t)0, p.started_unix);
	}

	// a failed transfer resets the live numbers; the next seed starts from zero
	void test_seed_progress_failed_transfer_resets_the_live_numbers() {
		seed_progress p;
		p.begin(10);
		p.note_bytes(300, 1000, 11);
		p.note_bytes(600, 1000, 12);
		cppcut_assert_equal((uint64_t)600, p.received);
		p.end();
		cut_assert_equal_string("", p.stage.c_str());
		cppcut_assert_equal((uint64_t)0, p.received);
		cppcut_assert_equal((uint64_t)0, p.total);
		cppcut_assert_equal((uint64_t)0, p.rate_bps(13));
		p.begin(20);
		cppcut_assert_equal((uint64_t)0, p.received);
		cppcut_assert_equal(0, (int)p.samples.size());
		cppcut_assert_equal(-1LL, p.percent());			// the total is not named yet
		cppcut_assert_equal(-1LL, p.eta_seconds(20));
	}

	// the rate looks at the last minute only
	void test_seed_progress_rate_is_over_the_last_minute() {
		seed_progress p;
		p.begin(0);
		p.note_bytes(0, 0, 0);
		p.note_bytes(6000000, 0, 60);		// 100 kB/s for the first minute
		for (int t = 61; t <= 120; t++) {
			p.note_bytes(6000000 + (uint64_t)(t - 60) * 10000, 0, t);		// then 10 kB/s
		}
		cppcut_assert_equal((uint64_t)10000, p.rate_bps(120));
		cppcut_assert_operator((size_t)70, >, p.samples.size());		// the window is kept, not the whole history
	}

	// a transfer that stops: the rate falls while it is stalled inside the window and is 0 (ETA unknown) once the
	// last sample is older than the window, without any new sample
	void test_seed_progress_rate_and_eta_after_a_stall() {
		seed_progress p;
		p.begin(0);
		p.note_bytes(0, 1000000, 10);
		p.note_bytes(1000, 1000000, 11);
		cppcut_assert_equal((uint64_t)1000, p.rate_bps(11));
		cppcut_assert_operator(0LL, <, p.eta_seconds(11));
		cppcut_assert_equal((uint64_t)0, p.rate_bps(1000));		// stalled for ~16 min: no rate
		cppcut_assert_equal(-1LL, p.eta_seconds(1000));			// and no ETA
		cppcut_assert_equal((uint64_t)0, p.rate_bps(72));		// 61 s after the last sample
		cppcut_assert_equal(-1LL, p.eta_seconds(72));
		cppcut_assert_equal((uint64_t)100, p.rate_bps(20));		// stalled 9 s: 1000 bytes over 10 s, falling
		cppcut_assert_equal((uint64_t)20, p.rate_bps(60));		// 1000 bytes over 50 s
	}

	void test_status_line_seed_fields() {
		partition_status s;
		s.partition = 1;
		const string idle = format_status(s, 500);
		cut_assert_not_null(strstr(idle.c_str(), " seed_stage=none seed_received_bytes=0 seed_total_bytes=0 seed_started_unix=0 seed_stage_started_unix=0 seed_percent=-1 seed_rate_mb_s=0.0 seed_eta_seconds=-1"));
		s.seed.begin(100);
		s.seed.note_bytes(0, 209715200ULL, 190);
		s.seed.note_bytes(104857600ULL, 209715200ULL, 200);		// 10 MiB/s
		const string line = format_status(s, 200);
		cut_assert_not_null(strstr(line.c_str(), " seed_stage=transfer seed_received_bytes=104857600 seed_total_bytes=209715200 "
			"seed_started_unix=100 seed_stage_started_unix=100 seed_percent=50 seed_rate_mb_s=10.0 seed_eta_seconds=10"));
		cut_assert_null(strchr(line.c_str(), '\n'));
		s.seed.set_stage("count", 300);
		const string c = format_status(s, 310);
		cut_assert_not_null(strstr(c.c_str(), " seed_stage=count "));
		cut_assert_not_null(strstr(c.c_str(), "seed_stage_started_unix=300 "));
		cut_assert_not_null(strstr(c.c_str(), "seed_rate_mb_s=0.0 seed_eta_seconds=-1"));		// no rate outside the transfer
	}

	void test_metrics_seed_series() {
		partition_status s;
		s.partition = 2;
		string m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_received_bytes{partition=\"2\"} 0\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage{partition=\"2\",stage=\"none\"} 1\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage{partition=\"2\",stage=\"transfer\"} 0\n"));
		s.seed.begin(900);
		s.seed.note_bytes(4096, 8192, 950);
		m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_received_bytes{partition=\"2\"} 4096\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_total_bytes{partition=\"2\"} 8192\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_started_seconds{partition=\"2\"} 900\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage_started_seconds{partition=\"2\"} 900\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage{partition=\"2\",stage=\"transfer\"} 1\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage{partition=\"2\",stage=\"none\"} 0\n"));
		s.seed.set_stage("restore", 960);
		m = format_metrics(s, 1000);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage{partition=\"2\",stage=\"restore\"} 1\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_stage_started_seconds{partition=\"2\"} 960\n"));
	}
	// }}}

	// {{{ the concurrent seed (docs/design-concurrent-seed.md §6.2, §8; PR 3)
	// A state file without a spool is byte for byte what the binaries before this change wrote and read.
	void test_state_without_a_spool_is_the_old_file() {
		const state_record in = following();
		const string text = format_state(in);
		cut_assert_null(strstr(text.c_str(), "spool"));
		state_record out;
		cut_assert_equal_int(0, parse_state(text, out));
		cut_assert_equal_string("", out.spool.c_str());
	}

	// An old file (written by a binary that has no spool key) is read as `following`, no spool: the standby that is upgraded
	// keeps following and is not re-seeded.
	void test_an_old_state_file_is_following_and_check_local_proves_it() {
		const string old_file = "FLARE_STANDBY 1\nphase following\npartition 0\nattempt -\nsource h:1\nepoch E1\nincarnation I1\n"
			"master_id M1\nlocal_incarnation L1\nseed_seq 100\nseeded_unix 5\nseed_count 1\nend\n";
		state_record r;
		cut_assert_equal_int(0, parse_state(old_file, r));
		cut_assert_equal_int(state_record::phase_following, r.phase);
		cut_assert_equal_string("", r.spool.c_str());
		local_view l;
		l.state = r;
		l.epoch = "E1";
		l.master_id = "M1";
		l.incarnation = "L1";
		l.cursor = 250;
		const verdict v = check_local(l);
		cut_assert_equal_int(act_follow, v.act);
		cut_assert_equal_string("local_proven", v.reason.c_str());
		// and the file this binary writes for it is the same file
		cut_assert_equal_string(old_file.c_str(), format_state(r).c_str());
	}

	void test_state_spool_roundtrip() {
		state_record in = following();
		in.spool = "A7";
		const string text = format_state(in);
		cut_assert_not_null(strstr(text.c_str(), "\nspool A7\nend\n"));
		state_record out;
		cut_assert_equal_int(0, parse_state(text, out));
		cut_assert_equal_string("A7", out.spool.c_str());
		cut_assert_equal_int(state_record::phase_following, out.phase);
		// a spool never makes a copy re-seed by itself: the verdict is the same as without it
		local_view l;
		l.state = out;
		l.epoch = in.epoch;
		l.master_id = in.master_id;
		l.incarnation = in.local_incarnation;
		l.cursor = in.seed_seq + 10;
		cut_assert_equal_int(act_follow, check_local(l).act);
		// an empty value is not a spool
		state_record bad;
		cut_assert_equal_int(-1, parse_state(text.substr(0, text.find("spool A7")) + "spool -\nend\n", bad));
	}

	void test_config_seed_keys() {
		config c;
		string err;
		cut_assert_equal_int(0, parse_config("discovery = a:1\n[partition 0]\ndata_dir = /d\n", c, err));
		cut_assert_true(c.seed_concurrent_wal);			// auto
		cppcut_assert_equal(static_cast<uint64_t>(0), c.seed_spool_max_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(120), c.seed_spool_max_lag_s);
		cppcut_assert_equal(static_cast<uint64_t>(64) << 20, c.seed_reader_max_bps);
		cut_assert_equal_string("", c.seed_spool_dir.c_str());
		config d;
		cut_assert_equal_int(0, parse_config("discovery = a:1\nseed_concurrent_wal = off\nseed_spool_max_bytes = 1048576\n"
			"seed_spool_dir = /spool\nseed_spool_max_lag_s = 30\nseed_reader_max_bps = 1000\n[partition 0]\ndata_dir = /d\n", d, err));
		cut_assert_false(d.seed_concurrent_wal);
		cppcut_assert_equal(static_cast<uint64_t>(1048576), d.seed_spool_max_bytes);
		cut_assert_equal_string("/spool", d.seed_spool_dir.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(30), d.seed_spool_max_lag_s);
		cppcut_assert_equal(static_cast<uint64_t>(1000), d.seed_reader_max_bps);
		config e;
		cut_assert_equal_int(0, parse_config("discovery = a:1\nseed-concurrent-wal = auto\nseed-wal-spool-max-bytes = 7\n[partition 0]\ndata_dir = /d\n", e, err));
		cut_assert_true(e.seed_concurrent_wal);
		cppcut_assert_equal(static_cast<uint64_t>(7), e.seed_spool_max_bytes);
		cut_assert_equal_int(-1, parse_config("discovery = a:1\nseed_concurrent_wal = maybe\n[partition 0]\ndata_dir = /d\n", e, err));
		config f;
		cut_assert_equal_int(0, parse_config("discovery = a:1\nseed_spool_dir = relative\n[partition 0]\ndata_dir = /d\n", f, err));
		cut_assert_equal_int(-1, validate_config(f, err));
	}

	void test_status_and_metrics_carry_the_spool_and_the_aborts() {
		partition_status s;
		s.partition = 3;
		// no spool, no abort: the line of a serial seed is unchanged
		cut_assert_null(strstr(format_status(s, 100).c_str(), "spool_bytes"));
		cut_assert_null(strstr(format_metrics(s, 100).c_str(), "flare_standby_seed_spool_bytes"));
		s.spool_active = true;
		s.spool_bytes = 4096;
		s.spool_full_ms = 7500;
		s.spool_reader_lag_s = 9;
		s.spool_replay_bytes = 2048;
		s.seed_aborted["seed_wal_lost"] = 2;
		s.seed_aborted["no_space"] = 1;
		const string line = format_status(s, 100);
		cut_assert_not_null(strstr(line.c_str(), " spool_bytes=4096 spool_full_seconds=7 reader_lag_seconds=9 spool_replay_bytes=2048 seed_aborted=no_space:1,seed_wal_lost:2"));
		const string m = format_metrics(s, 100);
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_spool_bytes{partition=\"3\"} 4096\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_spool_full_seconds{partition=\"3\"} 7\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_reader_lag_seconds{partition=\"3\"} 9\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_spool_replay_bytes{partition=\"3\"} 2048\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_aborted_total{partition=\"3\",reason=\"seed_wal_lost\"} 2\n"));
		cut_assert_not_null(strstr(m.c_str(), "flare_standby_seed_aborted_total{partition=\"3\",reason=\"no_space\"} 1\n"));
		// an attempt that ended with nothing running still reports its count
		s.spool_active = false;
		cut_assert_not_null(strstr(format_metrics(s, 100).c_str(), "flare_standby_seed_aborted_total{partition=\"3\",reason=\"no_space\"} 1\n"));
		s.seed.begin(90);
		s.seed.set_stage("spool-replay", 95);
		cut_assert_not_null(strstr(format_metrics(s, 100).c_str(), "flare_standby_seed_stage{partition=\"3\",stage=\"spool-replay\"} 1\n"));
	}

	void test_a_failed_replay_is_its_own_hold_kind() {
		cut_assert_equal_string("seed_spool_replay", hold_kind("seed_spool_replay:seam_gap").c_str());
		cut_assert_equal_string("cursor_unservable", hold_kind("lsn_purged").c_str());
	}
	// }}}

	// {{{ "busy space"
	void test_a_space_refusal_ends_the_offer_to_that_source_only() {
		seed_space_refusal r;
		cut_assert_true(r.offer_allowed("m1", "e1"));
		r.note("m1", "e1");
		cut_assert_false(r.offer_allowed("m1", "e1"));
		cut_assert_false(r.offer_allowed("m1", "e1"));
		// another epoch: offered, and the record of the old history is gone
		cut_assert_true(r.offer_allowed("m1", "e2"));
		cut_assert_true(r.offer_allowed("m1", "e1"));
		// another lineage
		r.note("m1", "e1");
		cut_assert_true(r.offer_allowed("m2", "e1"));
		cut_assert_true(r.offer_allowed("m1", "e1"));
	}
	void test_a_space_refusal_is_cleared_by_a_proven_seed() {
		seed_space_refusal r;
		r.note("m1", "e1");
		cut_assert_false(r.offer_allowed("m1", "e1"));
		r.clear();
		cut_assert_true(r.offer_allowed("m1", "e1"));
	}
	// }}}
}

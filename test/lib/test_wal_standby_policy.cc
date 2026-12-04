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
		evidence_of_probe(r, 3, ev, nb);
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
		evidence_of_probe(r, 3, ev, nb);
		cut_assert_true(ev.present && ev.durable && ev.completed && ev.partition_ok);
		chain_follower f = chain_follower_of(proven(), chain_follower::cursor_ok);
		f.applied_lsn = 1500;
		chain_master_view m = view("E2", "SRC2", "M2", "continued");
		const chain_result ok = decide_chain(f, m, ev, nb);
		cut_assert_equal_int(chain_continue_successor, ok.decision);
		// another partition's record is a binding mismatch
		evidence_of_probe(r, 4, ev, nb);
		cut_assert_false(ev.partition_ok);
		cut_assert_equal_int(reason_binding_mismatch, decide_chain(f, m, ev, nb).reason);
		// "p30-..." is not partition 3
		r.hid = "p30-a1-900";
		evidence_of_probe(r, 3, ev, nb);
		cut_assert_false(ev.partition_ok);
		// caught_up = 0, and the first batch not S+1
		cut_assert_true(parse_probe_reply(reply_with_record(), r));
		r.caught_up = false;
		evidence_of_probe(r, 3, ev, nb);
		cut_assert_equal_int(reason_successor_not_caught_up, decide_chain(f, m, ev, nb).reason);
		cut_assert_true(parse_probe_reply(reply_with_record("NEXT 503"), r));
		evidence_of_probe(r, 3, ev, nb);
		cut_assert_equal_int(reason_gap, decide_chain(f, m, ev, nb).reason);
		cut_assert_true(parse_probe_reply(reply_with_record("NEXT none"), r));
		evidence_of_probe(r, 3, ev, nb);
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
}

/**
 *	test_chain_continuation.cc
 *
 *	F1: the pure chain decision for an external WAL follower
 *	(chain_continuation.h, docs/design-wal-standby-chain.md).
 */
#include <cppcutter.h>
#include <chain_continuation.h>

using namespace std;
using namespace gree::flare;

namespace test_chain_continuation {
	chain_follower follower() {
		chain_follower f;
		f.epoch = "E";
		f.incarnation = "I1";
		f.master_id = "M1";
		f.applied_lsn = 1000;
		return f;
	}

	chain_master_view successor() {
		chain_master_view m;
		m.complete = true;
		m.epoch = "E2";
		m.incarnation = "I2";
		m.master_id = "M2";
		m.epoch_reason = "continued";
		return m;
	}

	chain_evidence evidence() {
		chain_evidence ev;
		ev.present = true;
		ev.durable = true;
		ev.completed = true;
		ev.from_epoch = "E";
		ev.to_epoch = "E2";
		ev.left_master_id = "M1";
		ev.left_incarnation = "I1";
		ev.master_id = "M2";
		ev.incarnation = "I2";
		ev.seq = 500;
		ev.has_old_last_lsn = true;
		ev.old_last_lsn = 1000;
		ev.successor_caught_up = true;
		ev.partition_ok = true;
		ev.hid = "p0-attempt1";
		ev.cluster_ok = true;
		return ev;
	}

	chain_next_batch next(uint64_t base) {
		chain_next_batch nb;
		nb.known = true;
		nb.base = base;
		return nb;
	}

	void expect(chain_decision d, chain_reason r, const chain_result& got) {
		cut_assert_equal_string(chain_reason_name(r), chain_reason_name(got.reason));
		cut_assert_equal_int(d, got.decision);
	}

	void test_the_planned_handover_continues() {
		expect(chain_continue_successor, reason_continued,
			decide_chain(follower(), successor(), evidence(), next(501)));
	}

	void test_unchanged_identity_keeps_following() {
		chain_master_view m = successor();
		m.epoch = "E";
		m.incarnation = "I1";
		m.master_id = "M1";
		m.epoch_reason = "new";
		expect(chain_continue_same, reason_same_identity,
			decide_chain(follower(), m, chain_evidence(), chain_next_batch()));
	}

	void test_purged_or_ahead_cursor_reseeds_even_on_the_same_identity() {
		chain_master_view m = successor();
		m.epoch = "E";
		m.incarnation = "I1";
		m.master_id = "M1";
		chain_follower f = follower();
		f.cursor = chain_follower::cursor_purged;
		expect(chain_reseed, reason_cursor_unservable, decide_chain(f, m, chain_evidence(), chain_next_batch()));
		f.cursor = chain_follower::cursor_ahead;
		expect(chain_reseed, reason_cursor_unservable, decide_chain(f, m, chain_evidence(), chain_next_batch()));
	}

	void test_unknown_identity_stops_or_waits() {
		chain_follower f = follower();
		f.master_id = "";
		expect(chain_reseed, reason_follower_identity, decide_chain(f, successor(), evidence(), next(501)));
		f = follower();
		f.incarnation = "";
		expect(chain_reseed, reason_follower_identity, decide_chain(f, successor(), evidence(), next(501)));
		f = follower();
		f.epoch = "";
		expect(chain_reseed, reason_follower_identity, decide_chain(f, successor(), evidence(), next(501)));
		chain_master_view m = successor();
		m.complete = false;
		expect(chain_wait, reason_unobservable, decide_chain(follower(), m, evidence(), next(501)));
		m = successor();
		m.master_id = "";
		expect(chain_wait, reason_unobservable, decide_chain(follower(), m, evidence(), next(501)));
	}

	// the successor before its continuation commit (still the old epoch, its own
	// copy) or a replaced copy: never applied, waited for (the bounded wait is
	// judge_identity's), never continued
	void test_same_epoch_other_copy_waits() {
		chain_master_view m = successor();
		m.epoch = "E";
		m.incarnation = "I9";
		m.master_id = "M1";
		expect(chain_wait, reason_same_epoch_other_copy, decide_chain(follower(), m, evidence(), next(501)));
		m.incarnation = "I1";
		m.master_id = "M9";
		expect(chain_wait, reason_same_epoch_other_copy, decide_chain(follower(), m, evidence(), next(501)));
	}

	// an unplanned failover / crash / rebuild / reseed mints an epoch with
	// another reason and writes no continuation record
	void test_other_epoch_reasons_reseed() {
		const char* reasons[] = { "", "new", "bulk", "seed", "inherited", "promoted", "rebuilt" };
		for (size_t i = 0; i < sizeof(reasons) / sizeof(reasons[0]); i++) {
			chain_master_view m = successor();
			m.epoch_reason = reasons[i];
			expect(chain_reseed, reason_not_continued, decide_chain(follower(), m, chain_evidence(), next(501)));
			// even a record cannot turn another reason into a continuation
			expect(chain_reseed, reason_not_continued, decide_chain(follower(), m, evidence(), next(501)));
		}
	}

	void test_continued_without_a_record_reseeds() {
		expect(chain_reseed, reason_no_evidence, decide_chain(follower(), successor(), chain_evidence(), next(501)));
	}

	void test_non_durable_or_unfinished_record_reseeds() {
		chain_evidence ev = evidence();
		ev.durable = false;
		expect(chain_reseed, reason_not_durable, decide_chain(follower(), successor(), ev, next(501)));
		ev = evidence();
		ev.completed = false;
		expect(chain_reseed, reason_not_completed, decide_chain(follower(), successor(), ev, next(501)));
	}

	void test_binding_must_name_this_chain_and_this_master() {
		for (int field = 0; field < 9; field++) {
			chain_evidence ev = evidence();
			switch (field) {
			case 0: ev.from_epoch = "EX"; break;
			case 1: ev.left_master_id = "MX"; break;
			case 2: ev.left_incarnation = "IX"; break;
			case 3: ev.to_epoch = "EX"; break;
			case 4: ev.master_id = "MX"; break;
			case 5: ev.incarnation = "IX"; break;
			case 6: ev.from_epoch = ""; break;
			case 7: ev.incarnation = ""; break;
			case 8: ev.partition_ok = false; break;	// another partition's record
			}
			expect(chain_reseed, reason_binding_mismatch, decide_chain(follower(), successor(), ev, next(501)));
		}
		// a record of the handover BEFORE this follower's chain (two epochs ahead)
		chain_master_view m = successor();
		m.epoch = "E3";
		expect(chain_reseed, reason_binding_mismatch, decide_chain(follower(), m, evidence(), next(501)));
	}

	// STANDBY-RESEED-POLICY (4): a receipt that lacks a binding is never continued (the IO layer then holds the copy)
	void test_receipt_must_name_cluster_attempt_and_s() {
		chain_evidence ev = evidence();
		ev.cluster_ok = false;
		expect(chain_reseed, reason_receipt_incomplete, decide_chain(follower(), successor(), ev, next(501)));
		ev = evidence();
		ev.hid = "";
		expect(chain_reseed, reason_receipt_incomplete, decide_chain(follower(), successor(), ev, next(501)));
		ev = evidence();
		ev.seq = 0;
		expect(chain_reseed, reason_receipt_incomplete, decide_chain(follower(), successor(), ev, next(501)));
		expect(chain_continue_successor, reason_continued, decide_chain(follower(), successor(), evidence(), next(501)));
	}

	void test_old_last_lsn_must_be_known_and_equal() {
		chain_evidence ev = evidence();
		ev.has_old_last_lsn = false;
		expect(chain_reseed, reason_old_last_unknown, decide_chain(follower(), successor(), ev, next(501)));
		chain_follower f = follower();
		f.applied_lsn = 999;
		expect(chain_reseed, reason_behind_old_last, decide_chain(f, successor(), evidence(), next(501)));
		f.applied_lsn = 1001;
		expect(chain_reseed, reason_ahead_of_old_last, decide_chain(f, successor(), evidence(), next(501)));
	}

	void test_successor_must_have_caught_up() {
		chain_evidence ev = evidence();
		ev.successor_caught_up = false;
		expect(chain_reseed, reason_successor_not_caught_up, decide_chain(follower(), successor(), ev, next(501)));
	}

	void test_contiguity_with_the_continued_sequence() {
		expect(chain_wait, reason_next_unknown, decide_chain(follower(), successor(), evidence(), chain_next_batch()));
		expect(chain_reseed, reason_gap, decide_chain(follower(), successor(), evidence(), next(502)));
		expect(chain_reseed, reason_overlap, decide_chain(follower(), successor(), evidence(), next(500)));
		expect(chain_reseed, reason_overlap, decide_chain(follower(), successor(), evidence(), next(1)));
		expect(chain_continue_successor, reason_continued, decide_chain(follower(), successor(), evidence(), next(501)));
	}

	// Every combination of the inputs the rules look at: the decision is
	// "continue from the successor" exactly when the contract's conditions
	// all hold, and never anything else continues across a changed epoch.
	void test_every_combination_against_the_contract() {
		unsigned long checked = 0, continued = 0;
		for (unsigned bits = 0; bits < (1u << 12); bits++) {
			const bool complete = bits & 1, reason_ok = bits & 2, present = bits & 4, durable = bits & 8;
			const bool completed = bits & 16, bound = bits & 32, has_last = bits & 64, caught = bits & 128;
			const bool lsn_eq = bits & 256, same_epoch = bits & 512;
			const unsigned nb_kind = (bits >> 10) & 3;		// 0 unknown, 1 S+1, 2 gap, 3 overlap
			for (int lsn = 0; lsn < 2; lsn++) {
				chain_follower f = follower();
				if (!lsn_eq) f.applied_lsn = lsn ? 1001 : 999;
				else if (lsn) continue;
				chain_master_view m = successor();
				m.complete = complete;
				m.epoch_reason = reason_ok ? "continued" : "promoted";
				if (same_epoch) {
					m.epoch = "E";
				}
				chain_evidence ev = evidence();
				ev.present = present;
				ev.durable = durable;
				ev.completed = completed;
				ev.has_old_last_lsn = has_last;
				ev.successor_caught_up = caught;
				if (!bound) ev.left_master_id = "MX";
				chain_next_batch nb;
				if (nb_kind == 1) nb = next(501);
				else if (nb_kind == 2) nb = next(600);
				else if (nb_kind == 3) nb = next(400);
				const chain_result r = decide_chain(f, m, ev, nb);
				checked++;
				const bool contract = complete && !same_epoch && reason_ok && present && durable && completed
					&& bound && has_last && lsn_eq && caught && nb_kind == 1;
				cut_assert_equal_int(contract ? 1 : 0, r.decision == chain_continue_successor ? 1 : 0);
				if (r.decision == chain_continue_successor) {
					continued++;
				}
				if (same_epoch && complete) {
					// the same epoch under another copy (the successor's incarnation): a successor
					// before its continuation commit or a replaced copy — waited for, never applied
					cut_assert_equal_int(chain_wait, r.decision);
					cut_assert_equal_int(reason_same_epoch_other_copy, r.reason);
				}
				if (!complete) {
					cut_assert_equal_int(chain_wait, r.decision);
				}
			}
		}
		cut_assert_operator(checked, >, 4000UL);
		cut_assert_equal_int(1, (int)(continued == 1));
	}
}

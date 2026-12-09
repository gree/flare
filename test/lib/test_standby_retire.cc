/**
 *	test_standby_retire.cc
 *
 *	The pure rules of the TAIL DRAIN (standby_retire_policy.h, docs/WAL_STANDBY_FOLLOW.md): the wire
 *	lines, the retiring master's limits and its exits (the WAL pin is 0 after EVERY one), the rollback
 *	states (R3), what a retiring master puts in a reply, and the standby's holding of the new master's
 *	hello (hold -> read to its end -> adopt, the timeout, the exits). Nothing here touches a socket,
 *	a disk or a clock: `now_ms` is a number the test moves.
 */
#include <cppcutter.h>
#include <string.h>
#include <boost/bind.hpp>
#include <wal_standby_policy.h>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_standby_retire {

	// {{{ fixtures
	dial::identity ident(const string& epoch = "3:e", const string& inc = "1:i", const string& mid = "m1") {
		dial::identity i;
		i.epoch = epoch;
		i.incarnation = inc;
		i.master_id = mid;
		return i;
	}

	dial::retire_binding binding(const string& hid = "h-1", uint64_t attempt = 10, const dial::identity& id = ident()) {
		dial::retire_binding b;
		b.hid = hid;
		b.attempt = attempt;
		b.id = id;
		return b;
	}

	// a pin the test can read: acquire/release count into these
	struct pin_probe {
		int taken;
		int given;
		bool refuse;
		pin_probe(): taken(0), given(0), refuse(false) {}
	};
	bool probe_acquire(pin_probe* p) { if (p->refuse) return false; p->taken++; return true; }
	bool probe_release(pin_probe* p) { p->given++; return true; }

	struct session_fixture {
		pin_probe probe;
		dial::retire_session s;
		dial::retire_limits limits;
		session_fixture(): s(boost::bind(&probe_acquire, &probe), boost::bind(&probe_release, &probe)) {
			limits.drain_ms = 30000;
			limits.pin_bytes = 1000;
			limits.max_lsn = 500;
		}
		// the tail begins at t=1000: S=900, the standby asked from 850
		dial::retire_reason start(uint64_t s_pos = 900, uint64_t pos = 850) {
			return s.start(binding(), s_pos, pos, limits, 1000, 5000);
		}
		bool pin_is_zero() const { return !s.pinned() && probe.taken == probe.given; }
	};
	// }}}

	// {{{ the wire lines
	void test_tail_end_and_ack_round_trip()
	{
		uint64_t s = 0;
		cut_assert_equal_string("TAIL_END 9001", dial::format_tail_end(9001).c_str());
		cut_assert_true(dial::parse_tail_end("TAIL_END 9001\r\n", s));
		cut_assert_equal_int(9001, (int)s);
		cut_assert_equal_string("repl_retired_ack 9001", dial::format_retired_ack(9001).c_str());
		cut_assert_true(dial::parse_retired_ack("repl_retired_ack 9001", s));
		cut_assert_equal_int(9001, (int)s);
	}

	void test_tail_end_and_ack_refuse_anything_else()
	{
		uint64_t s = 7;
		cut_assert_false(dial::parse_tail_end("TAIL_END", s));
		cut_assert_false(dial::parse_tail_end("TAIL_END 0", s));
		cut_assert_false(dial::parse_tail_end("TAIL_END -1", s));
		cut_assert_false(dial::parse_tail_end("TAIL_END 5 6", s));
		cut_assert_false(dial::parse_tail_end("END 5", s));
		cut_assert_false(dial::parse_retired_ack("repl_retired_ack", s));
		cut_assert_false(dial::parse_retired_ack("repl_retired_ack 0", s));
		cut_assert_false(dial::parse_retired_ack("repl_retired_ack x", s));
		cut_assert_false(dial::parse_retired_ack("repl_dial_ok 5", s));
		cut_assert_equal_int(7, (int)s);		// nothing was taken from a refused line
	}

	void test_hello_reply_is_ok_wait_or_bad()
	{
		uint64_t g = 0;
		cut_assert_equal_int(dial::hello_reply_ok, dial::parse_hello_reply("repl_dial_ok 12", g));
		cut_assert_equal_int(12, (int)g);
		g = 0;
		cut_assert_equal_int(dial::hello_reply_wait, dial::parse_hello_reply("repl_dial_wait\r\n", g));
		cut_assert_equal_int(0, (int)g);
		cut_assert_equal_int(dial::hello_reply_bad, dial::parse_hello_reply("repl_dial_ok 0", g));
		cut_assert_equal_int(dial::hello_reply_bad, dial::parse_hello_reply("repl_dial_wait 3", g));
		cut_assert_equal_int(dial::hello_reply_bad, dial::parse_hello_reply("", g));
		cut_assert_equal_string("repl_dial_wait", dial::format_hello_wait().c_str());
		// a standby process of another partition: told, not a failure
		cut_assert_equal_int(dial::hello_reply_unserved, dial::parse_hello_reply(dial::format_hello_unserved(), g));
		cut_assert_equal_int(dial::hello_reply_unserved, dial::parse_hello_reply("repl_dial_refused unknown_partition\r\n", g));
		cut_assert_equal_int(dial::hello_reply_bad, dial::parse_hello_reply("repl_dial_refused cluster_mismatch", g));
		cut_assert_equal_int(dial::hello_reply_bad, dial::parse_hello_reply("repl_dial_refused", g));
	}
	// }}}

	// {{{ limits (R1)
	void test_defaults_are_the_documented_ones()
	{
		const dial::retire_limits l;
		cut_assert_equal_int(30000, l.drain_ms);
		cut_assert_equal_int(256 * 1024 * 1024, (int)l.pin_bytes);
		cut_assert_equal_int(2000000, (int)l.max_lsn);
	}

	void test_the_tail_begins_with_the_pin_held()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_none, f.start());
		cut_assert_true(f.s.active());
		cut_assert_true(f.s.pinned());
		cut_assert_equal_int(900, (int)f.s.machine().s());
	}

	void test_the_deadline_ends_it_at_drain_ms_and_not_before()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_none, f.s.tick(1000 + 29999, 5000));
		cut_assert_true(f.s.active());
		cut_assert_equal_int(dial::retire_deadline, f.s.tick(1000 + 30000, 5000));
		cut_assert_false(f.s.active());
		cut_assert_true(f.pin_is_zero());
	}

	void test_remaining_ms_is_the_deadline_of_every_send()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(30000, f.s.machine().remaining_ms(1000));
		cut_assert_equal_int(1, f.s.machine().remaining_ms(1000 + 29999));
		cut_assert_equal_int(0, f.s.machine().remaining_ms(1000 + 30000));
		cut_assert_equal_int(0, f.s.machine().remaining_ms(1000 + 99999));
		f.s.fail(dial::retire_conn_error);
		cut_assert_equal_int(0, f.s.machine().remaining_ms(1001));		// not retiring: no time to send in
	}

	void test_the_pin_limit_counts_the_growth_while_pinned()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_none, f.s.tick(1100, 5000 + 1000));		// exactly the limit: not over
		cut_assert_equal_int(dial::retire_pin_limit, f.s.tick(1200, 5000 + 1001));
		cut_assert_true(f.pin_is_zero());
		cut_assert_equal_string("pin_bytes", dial::retire_reason_name(f.s.machine().reason()));
	}

	void test_the_first_reading_is_the_base_when_none_was_given()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_none, f.s.start(binding(), 900, 850, f.limits, 1000, dial::pin_bytes_unknown()));
		cut_assert_equal_int(dial::retire_none, f.s.tick(1100, 7000));					// the base becomes 7000
		cut_assert_equal_int(dial::retire_none, f.s.tick(1200, 7000 + 1000));
		cut_assert_equal_int(dial::retire_pin_limit, f.s.tick(1300, 7000 + 1001));
		cut_assert_true(f.pin_is_zero());
	}

	void test_a_reading_that_failed_is_not_judged_but_the_deadline_still_is()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_none, f.s.tick(1100, dial::pin_bytes_unknown()));
		cut_assert_true(f.s.active());
		cut_assert_equal_int(dial::retire_deadline, f.s.tick(1000 + 30000, dial::pin_bytes_unknown()));
		cut_assert_true(f.pin_is_zero());
	}

	void test_a_wal_that_shrinks_is_not_growth()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_none, f.s.tick(1100, 100));		// the WAL got smaller than at the start
		cut_assert_true(f.s.active());
	}

	void test_a_standby_too_far_from_s_gets_no_tail_and_no_pin()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_lsn_limit, f.start(900, 399));		// gap 501 > 500
		cut_assert_false(f.s.active());
		cut_assert_equal_int(0, f.probe.taken);
		cut_assert_true(f.pin_is_zero());
		cut_assert_equal_int(dial::retire_none, f.start(900, 400));			// gap 500: still worth it
		cut_assert_true(f.s.pinned());
	}

	void test_a_standby_that_never_asked_is_far_from_s()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_lsn_limit, f.start(900, 0));
		cut_assert_true(f.pin_is_zero());
		// no limit configured: the tail is offered
		f.limits.max_lsn = 0;
		cut_assert_equal_int(dial::retire_none, f.start(900, 0));
		f.s.fail(dial::retire_shutdown);
		cut_assert_true(f.pin_is_zero());
	}

	void test_without_a_fixed_s_nothing_begins()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_no_position, f.start(0, 0));
		cut_assert_false(f.s.active());
		cut_assert_true(f.pin_is_zero());
	}

	void test_a_pin_that_cannot_be_taken_does_not_begin_the_tail()
	{
		session_fixture f;
		f.probe.refuse = true;
		cut_assert_equal_int(dial::retire_no_position, f.start());
		cut_assert_false(f.s.active());
		cut_assert_false(f.s.pinned());
	}

	void test_the_first_limit_hit_is_the_reason_and_it_is_kept()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_deadline, f.s.tick(1000 + 40000, 5000 + 99999));		// both are over: the deadline is checked first
		cut_assert_equal_int(dial::retire_none, f.s.tick(1000 + 40001, 5000));				// ended: nothing changes
		cut_assert_equal_int(dial::retire_deadline, f.s.fail(dial::retire_conn_error));
		cut_assert_equal_int(dial::retire_deadline, f.s.machine().reason());
	}

	void test_which_endings_are_limits_for_the_alert()
	{
		cut_assert_true(dial::retire_reason_is_limit(dial::retire_deadline));
		cut_assert_true(dial::retire_reason_is_limit(dial::retire_pin_limit));
		cut_assert_true(dial::retire_reason_is_limit(dial::retire_lsn_limit));
		cut_assert_false(dial::retire_reason_is_limit(dial::retire_acked));
		cut_assert_false(dial::retire_reason_is_limit(dial::retire_conn_error));
		cut_assert_false(dial::retire_reason_is_limit(dial::retire_shutdown));
		cut_assert_true(dial::retire_reason_handed_over(dial::retire_acked));
		cut_assert_false(dial::retire_reason_handed_over(dial::retire_deadline));
	}
	// }}}

	// {{{ every exit leaves the pin at 0 (R1)
	void test_exit_ack()
	{
		session_fixture f;
		f.start();
		f.s.tail_end_sent();
		cut_assert_equal_int(dial::retire_machine::ack_accepted, f.s.ack(900));
		cut_assert_equal_int(dial::retire_acked, f.s.machine().reason());
		cut_assert_true(f.pin_is_zero());
		cut_assert_equal_int(1, f.probe.taken);
	}

	void test_exit_connection_error()
	{
		session_fixture f;
		f.start();
		f.s.fail(dial::retire_conn_error);
		cut_assert_equal_int(dial::retire_conn_error, f.s.machine().reason());
		cut_assert_true(f.pin_is_zero());
	}

	void test_exit_the_process_stops()
	{
		session_fixture f;
		f.start();
		f.s.fail(dial::retire_shutdown);
		cut_assert_equal_int(dial::retire_shutdown, f.s.machine().reason());
		cut_assert_true(f.pin_is_zero());
	}

	void test_exit_another_partition()
	{
		session_fixture f;
		f.start();
		f.s.fail(dial::retire_other_partition);
		cut_assert_true(f.pin_is_zero());
	}

	void test_exit_a_newer_retiring_of_the_same_partition()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_none, f.s.start(binding("h-2", 20), 950, 940, f.limits, 5000, 7000));
		cut_assert_equal_int(2, f.probe.taken);
		cut_assert_equal_int(1, f.probe.given);			// the first one's pin went when the second began
		cut_assert_equal_int(950, (int)f.s.machine().s());
		f.s.fail(dial::retire_shutdown);
		cut_assert_true(f.pin_is_zero());
		cut_assert_equal_int(2, f.probe.given);
	}

	void test_exit_the_newer_retiring_that_does_not_begin_still_frees_the_first()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::retire_lsn_limit, f.s.start(binding("h-2", 20), 90000, 1, f.limits, 5000, 7000));
		cut_assert_true(f.pin_is_zero());
	}

	void test_exit_rollback()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::rollback_dissolved, f.s.repromoted("h-1", 11, ident()));
		cut_assert_false(f.s.active());
		cut_assert_true(f.pin_is_zero());
	}

	void test_every_exit_twice_does_not_release_twice()
	{
		session_fixture f;
		f.start();
		f.s.fail(dial::retire_conn_error);
		f.s.fail(dial::retire_shutdown);
		f.s.tick(999999, 999999);
		cut_assert_equal_int(1, f.probe.given);
		cut_assert_equal_int(1, (int)f.s.ledger().released_count());
	}

	void test_the_pin_is_never_held_without_an_active_retiring()
	{
		// a walk over every end: whatever ends it, pinned() == active()
		for (int k = 0; k < 7; k++) {
			session_fixture f;
			f.start();
			cut_assert_equal_int(1, f.s.pinned() ? 1 : 0);
			switch (k) {
			case 0: f.s.tail_end_sent(); f.s.ack(900); break;
			case 1: f.s.tick(1000 + 30000, 5000); break;
			case 2: f.s.tick(1100, 99999); break;
			case 3: f.s.fail(dial::retire_conn_error); break;
			case 4: f.s.fail(dial::retire_shutdown); break;
			case 5: f.s.repromoted("", 99, ident()); break;
			case 6: f.s.start(binding("h-2", 20), 0, 0, f.limits, 5000, 0); break;
			}
			cut_assert_false(f.s.active());
			cut_assert_true(f.pin_is_zero());
		}
	}
	// }}}

	// {{{ the ack (R2)
	void test_an_ack_is_taken_only_after_tail_end_and_for_this_s()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_machine::ack_not_retiring, f.s.ack(900));
		f.start();
		cut_assert_equal_int(dial::retire_machine::ack_before_tail_end, f.s.ack(900));
		cut_assert_true(f.s.active());
		f.s.tail_end_sent();
		cut_assert_equal_int(dial::retire_machine::ack_wrong_s, f.s.ack(899));
		cut_assert_equal_int(dial::retire_machine::ack_wrong_s, f.s.ack(901));
		cut_assert_true(f.s.active());
		cut_assert_true(f.s.pinned());
		cut_assert_equal_int(dial::retire_machine::ack_accepted, f.s.ack(900));
		cut_assert_equal_int(dial::retire_machine::ack_not_retiring, f.s.ack(900));
	}

	void test_the_phases_walk_tail_then_end_sent_then_done()
	{
		session_fixture f;
		cut_assert_equal_int(dial::phase_idle, f.s.machine().phase());
		f.start();
		cut_assert_equal_int(dial::phase_tail, f.s.machine().phase());
		f.s.tail_end_sent();
		cut_assert_equal_int(dial::phase_end_sent, f.s.machine().phase());
		cut_assert_true(f.s.active());
		f.s.ack(900);
		cut_assert_equal_int(dial::phase_done, f.s.machine().phase());
	}

	void test_the_standby_position_only_moves_forward()
	{
		session_fixture f;
		f.start(900, 850);
		f.s.note_position(870);
		cut_assert_equal_int(870, (int)f.s.machine().standby_pos());
		f.s.note_position(10);
		cut_assert_equal_int(870, (int)f.s.machine().standby_pos());
	}

	void test_no_snapshot_is_served_while_retiring()
	{
		session_fixture f;
		cut_assert_false(dial::retire_refuses_snapshot(f.s.machine()));
		f.start();
		cut_assert_true(dial::retire_refuses_snapshot(f.s.machine()));
		f.s.tail_end_sent();
		cut_assert_true(dial::retire_refuses_snapshot(f.s.machine()));
		f.s.ack(900);
		cut_assert_false(dial::retire_refuses_snapshot(f.s.machine()));		// ended: the connection is closing anyway
	}
	// }}}

	// {{{ what the retiring master sends (R2)
	void test_a_reply_that_reaches_s_carries_tail_end()
	{
		// the standby asked from 850, S = 900, the WAL has nothing after S, the reply was not cut
		dial::tail_slice t = dial::judge_tail_slice(900, 850, false, false);
		cut_assert_true(t.covers_s);
		cut_assert_false(t.lsn_ahead);
	}

	void test_a_cut_reply_does_not_carry_tail_end()
	{
		dial::tail_slice t = dial::judge_tail_slice(900, 100, false, true);
		cut_assert_false(t.covers_s);
	}

	void test_batches_after_s_are_not_sent_and_s_is_covered()
	{
		// the node applied a successor's writes after the demotion: the batch past S is dropped, the slice up to S is whole
		dial::tail_slice t = dial::judge_tail_slice(900, 850, true, true);
		cut_assert_true(t.covers_s);
	}

	void test_a_standby_already_at_s_is_told_at_once()
	{
		dial::tail_slice t = dial::judge_tail_slice(900, 900, false, false);
		cut_assert_true(t.covers_s);
		cut_assert_false(t.lsn_ahead);
	}

	void test_a_standby_past_s_is_not_of_this_tail()
	{
		dial::tail_slice t = dial::judge_tail_slice(900, 901, false, false);
		cut_assert_true(t.lsn_ahead);
		cut_assert_false(t.covers_s);
	}
	// }}}

	// {{{ rollback (R3): the map is bound to the handover and the attempt
	void test_rollback_before_the_tail_began_does_nothing()
	{
		session_fixture f;
		cut_assert_equal_int(dial::rollback_none, f.s.repromoted("h-1", 11, ident()));
		cut_assert_equal_int(dial::phase_idle, f.s.machine().phase());
	}

	void test_rollback_in_the_middle_of_the_tail_returns_to_an_ordinary_follow()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::rollback_dissolved, f.s.repromoted("h-1", 11, ident()));
		cut_assert_equal_int(dial::phase_idle, f.s.machine().phase());
		cut_assert_equal_int(0, (int)f.s.machine().s());			// S is not fixed any more
		cut_assert_false(dial::retire_refuses_snapshot(f.s.machine()));
	}

	void test_rollback_after_tail_end_before_the_ack_also_lifts_it()
	{
		session_fixture f;
		f.start();
		f.s.tail_end_sent();
		cut_assert_equal_int(dial::rollback_dissolved, f.s.repromoted("h-1", 11, ident()));
		// the standby's ack, if it still comes, finds nothing retiring and is refused: it goes on following
		cut_assert_equal_int(dial::retire_machine::ack_not_retiring, f.s.ack(900));
		cut_assert_true(f.pin_is_zero());
	}

	void test_rollback_after_the_ack_has_nothing_to_lift()
	{
		session_fixture f;
		f.start();
		f.s.tail_end_sent();
		f.s.ack(900);
		cut_assert_equal_int(dial::rollback_none, f.s.repromoted("h-1", 11, ident()));
		cut_assert_equal_int(dial::retire_acked, f.s.machine().reason());
	}

	void test_rollback_after_a_limit_ended_it_has_nothing_to_lift()
	{
		session_fixture f;
		f.start();
		f.s.tick(1000 + 30000, 5000);
		cut_assert_equal_int(dial::rollback_none, f.s.repromoted("h-1", 11, ident()));
		cut_assert_equal_int(dial::retire_deadline, f.s.machine().reason());
	}

	void test_another_handovers_map_does_not_change_retiring()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-OTHER", 11, ident()));
		cut_assert_true(f.s.active());
		cut_assert_true(f.s.pinned());
		cut_assert_equal_int(900, (int)f.s.machine().s());
	}

	void test_an_older_or_the_same_map_is_not_the_rollback()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-1", 10, ident()));		// the demoting map itself
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-1", 9, ident()));		// an older one
		cut_assert_true(f.s.active());
	}

	void test_a_map_with_another_history_is_not_the_rollback()
	{
		session_fixture f;
		f.start();
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-1", 11, ident("4:e2")));
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-1", 11, ident("3:e", "2:i2")));
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("h-1", 11, ident("3:e", "1:i", "m2")));
		cut_assert_true(f.s.active());
	}

	void test_a_node_told_no_handover_binds_by_history_and_map()
	{
		session_fixture f;
		cut_assert_equal_int(dial::retire_none, f.s.start(binding("", 10), 900, 850, f.limits, 1000, 0));
		cut_assert_equal_int(dial::rollback_ignored, f.s.repromoted("", 10, ident()));
		cut_assert_equal_int(dial::rollback_dissolved, f.s.repromoted("", 11, ident()));
	}

	void test_a_retiring_after_a_rollback_begins_again_from_the_start()
	{
		session_fixture f;
		f.start();
		f.s.repromoted("h-1", 11, ident());
		cut_assert_equal_int(dial::retire_none, f.s.start(binding("h-1", 12), 905, 900, f.limits, 9000, 5000));
		cut_assert_equal_int(905, (int)f.s.machine().s());
		cut_assert_true(f.s.pinned());
		cut_assert_equal_int(1 + 1, f.probe.taken);
		cut_assert_equal_int(1, f.probe.given);
	}
	// }}}

	// {{{ the standby holds the new master's hello
	dial::hold_view live_session()
	{
		dial::hold_view v;
		v.has_current = true;
		v.current_alive = true;
		return v;
	}

	void test_a_hello_of_another_master_is_held_while_the_old_session_is_alive()
	{
		cut_assert_equal_int(dial::hold_wait, dial::decide_hold(live_session()));
	}

	void test_every_other_state_adopts_at_once()
	{
		dial::hold_view v;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// no session
		v = live_session();
		v.current_alive = false;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// its socket is gone
		v = live_session();
		v.current_drained = true;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// already read to its end
		v = live_session();
		v.same_identity = true;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// the same master reconnecting
		v = live_session();
		v.attempt_in_flight = true;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// a re-seed in flight is void across a switch
		v = live_session();
		v.incoming_is_copy_history = true;
		cut_assert_equal_int(dial::hold_adopt_now, dial::decide_hold(v));			// the old master dialing again after a rollback
	}

	void test_hold_then_read_to_the_end_then_adopt_in_that_order()
	{
		const uint64_t t0 = 5000;
		dial::hold_view_now v;
		// 1. held: nothing has happened yet
		cut_assert_equal_int(dial::hold_exit_none, dial::judge_hold(v, t0, t0 + 10, 30000));
		// 2. the old session is read to its end: adopt, and ONLY then
		v.current_drained = true;
		const dial::hold_exit e = dial::judge_hold(v, t0, t0 + 2000, 30000);
		cut_assert_equal_int(dial::hold_exit_drained, e);
		cut_assert_true(dial::hold_exit_adopts(e));
	}

	void test_the_hold_ends_at_the_limit_and_adopts()
	{
		dial::hold_view_now v;
		cut_assert_equal_int(dial::hold_exit_none, dial::judge_hold(v, 5000, 5000 + 29999, 30000));
		const dial::hold_exit e = dial::judge_hold(v, 5000, 5000 + 30000, 30000);
		cut_assert_equal_int(dial::hold_exit_timeout, e);
		cut_assert_true(dial::hold_exit_adopts(e));
	}

	void test_the_old_session_gone_adopts_without_waiting()
	{
		dial::hold_view_now v;
		v.current_gone = true;
		const dial::hold_exit e = dial::judge_hold(v, 5000, 5100, 30000);
		cut_assert_equal_int(dial::hold_exit_session_gone, e);
		cut_assert_true(dial::hold_exit_adopts(e));
	}

	void test_a_new_master_that_closed_is_not_adopted()
	{
		dial::hold_view_now v;
		v.pending_peer_closed = true;
		v.current_drained = true;				// even if the old session finished meanwhile
		const dial::hold_exit e = dial::judge_hold(v, 5000, 5100, 30000);
		cut_assert_equal_int(dial::hold_exit_peer_closed, e);
		cut_assert_false(dial::hold_exit_adopts(e));
	}

	void test_a_stopping_standby_adopts_nothing()
	{
		dial::hold_view_now v;
		v.stopping = true;
		v.current_drained = true;
		const dial::hold_exit e = dial::judge_hold(v, 5000, 5100, 30000);
		cut_assert_equal_int(dial::hold_exit_stopping, e);
		cut_assert_false(dial::hold_exit_adopts(e));
		cut_assert_false(dial::hold_exit_adopts(dial::hold_exit_replaced));
		cut_assert_false(dial::hold_exit_adopts(dial::hold_exit_none));
	}

	void test_the_hold_limit_is_a_number_of_milliseconds_not_a_default_of_zero()
	{
		dial::hold_view_now v;
		cut_assert_equal_int(dial::hold_exit_timeout, dial::judge_hold(v, 5000, 5000, 0));		// 0 = no hold at all
		cut_assert_equal_int(dial::hold_exit_none, dial::judge_hold(v, 5000, 5000, 1));
	}
	// }}}

	// {{{ the ack of S (R2) and fencing
	void test_the_standby_acks_only_s_exactly_and_synced()
	{
		cut_assert_equal_int(dial::tail_end_ack, dial::judge_tail_end(900, 900, true, true));
		cut_assert_equal_int(dial::tail_end_unsynced, dial::judge_tail_end(900, 900, false, true));
		cut_assert_equal_int(dial::tail_end_short, dial::judge_tail_end(900, 899, true, true));
		cut_assert_equal_int(dial::tail_end_past, dial::judge_tail_end(900, 901, true, true));
		cut_assert_equal_int(dial::tail_end_wrong_session, dial::judge_tail_end(900, 900, true, false));
	}

	void test_a_session_that_is_not_current_never_acks()
	{
		// the session was replaced while the reply was read: its TAIL_END is not acknowledged
		cut_assert_equal_int(dial::tail_end_wrong_session, dial::judge_tail_end(900, 900, true, false));
		cut_assert_equal_int(dial::tail_end_wrong_session, dial::judge_tail_end(900, 10, false, false));
	}

	void test_the_copys_own_history_is_never_refused_as_retired()
	{
		const dial::identity old_m = ident("3:e", "1:i", "m-old");
		const dial::identity new_m = ident("4:e", "1:j", "m-new");
		std::vector<dial::identity> retired;
		dial::note_retired(retired, old_m);
		// the standby left old_m for new_m; the copy is still on old_m (no continuation was committed)
		cut_assert_equal_int(dial::adopt_refuse_retired, dial::decide_adoption(true, new_m, old_m, retired));
		cut_assert_equal_int(dial::adopt_replace, dial::decide_adoption_for_copy(true, new_m, old_m, retired, old_m));
		// after the continuation the copy is on new_m: old_m is a master left for good
		cut_assert_equal_int(dial::adopt_refuse_retired, dial::decide_adoption_for_copy(true, new_m, old_m, retired, new_m));
		// no current session: the same
		cut_assert_equal_int(dial::adopt_new, dial::decide_adoption_for_copy(false, dial::identity(), old_m, retired, old_m));
		cut_assert_equal_int(dial::adopt_refuse_retired, dial::decide_adoption_for_copy(false, dial::identity(), old_m, retired, new_m));
	}

	void test_the_fencing_token_moves_when_the_held_hello_is_adopted()
	{
		// the old session applies under token t; adopting the held hello is the one place t advances
		dial::fencing_gate g;
		uint64_t t1 = 0, t2 = 0;
		cut_assert_true(g.adopt(1000, t1));
		std::string attempt;
		uint64_t gen = 0;
		cut_assert_true(g.begin_attempt("a", gen, attempt));
		cut_assert_equal_int((int)t1, (int)gen);
		// the hello of the new master is held: the token did not move, the old session's attempt is still valid
		cut_assert_true(g.attempt_is(t1, attempt));
		// read to the end -> adopted: the token advances and the old attempt is void
		cut_assert_true(g.adopt(1000, t2));
		cut_assert_equal_int((int)t1 + 1, (int)t2);
		cut_assert_false(g.attempt_is(t1, attempt));
		g.lock_for_commit();
		cut_assert_false(g.token_is(t1, attempt));
		g.unlock();
	}
	// }}}
}

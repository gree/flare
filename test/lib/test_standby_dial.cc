/**
 *	test_standby_dial.cc
 *
 *	The pure rules of the external standby's REVERSE DIAL (standby_dial_policy.h,
 *	docs/WAL_STANDBY_FOLLOW.md): the hello and its validation, the adoption of two
 *	hellos, the re-dial backoff, closing on demotion, the snapshot binding (one
 *	snapshot connection per attempt) and the fencing token checked in both orders.
 *	Nothing here touches a socket or a disk.
 */
#include <cppcutter.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>
#include <wal_standby_policy.h>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_standby_dial {

	// {{{ fixtures
	dial::identity ident(const string& epoch = "3:e", const string& inc = "1:i", const string& mid = "m1") {
		dial::identity i;
		i.epoch = epoch;
		i.incarnation = inc;
		i.master_id = mid;
		return i;
	}

	dial::hello hello_of(int partition = 0, const string& cluster = "uid-1", const dial::identity& id = ident()) {
		dial::hello h;
		h.partition = partition;
		h.cluster_id = cluster;
		h.id = id;
		return h;
	}

	set<int> partitions() {
		set<int> s;
		s.insert(0);
		s.insert(1);
		return s;
	}

	dial::snapshot_hello snap_hello(uint64_t gen, const string& attempt, int partition = 0, const string& cluster = "uid-1",
			const dial::identity& id = ident()) {
		dial::snapshot_hello h;
		h.base = hello_of(partition, cluster, id);
		h.session_gen = gen;
		h.attempt_id = attempt;
		return h;
	}

	dial::session_view adopted_session(uint64_t gen, const string& attempt, bool claimed = false, const dial::identity& id = ident()) {
		dial::session_view v;
		v.adopted = true;
		v.session_gen = gen;
		v.id = id;
		v.attempt_id = attempt;
		v.attempt_claimed = claimed;
		return v;
	}
	// }}}

	// {{{ the hello
	void test_hello_round_trip()
	{
		const dial::hello h = hello_of(1, "uid-1", ident("7:abc", "2:def", "master-9"));
		const string line = dial::format_hello(h);
		cut_assert_equal_string("repl_dial 1 uid-1 7:abc 2:def master-9", line.c_str());
		dial::hello back;
		cut_assert_true(dial::parse_hello(line + "\r\n", back));
		cut_assert_equal_int(1, back.partition);
		cut_assert_equal_string("uid-1", back.cluster_id.c_str());
		cut_assert_true(back.id.same_as(h.id));
	}

	void test_hello_syntax_is_strict()
	{
		dial::hello h;
		cut_assert_false(dial::parse_hello("", h));
		cut_assert_false(dial::parse_hello("repl_dial 0 uid-1 e i", h));				// five words
		cut_assert_false(dial::parse_hello("repl_dial 0 uid-1 e i m extra", h));		// seven words
		cut_assert_false(dial::parse_hello("repl_sync_wal 0 uid-1 e i m", h));			// not a hello
		cut_assert_false(dial::parse_hello("repl_dial x uid-1 e i m", h));				// partition is not a number
		cut_assert_false(dial::parse_hello("repl_dial -1 uid-1 e i m", h));
		cut_assert_false(dial::parse_hello(string("repl_dial 0 uid-1 e i m\x01"), h));	// a control character
	}

	// partition, cluster_id: a mismatch or an unknown partition is refused, with the reason
	void test_hello_validation_refuses_partition_and_cluster_mismatches()
	{
		dial::hello h;
		cut_assert_equal_int(dial::hello_ok, dial::check_hello("repl_dial 1 uid-1 e i m", partitions(), "uid-1", h));
		cut_assert_equal_int(1, h.partition);
		cut_assert_equal_int(dial::hello_unknown_partition, dial::check_hello("repl_dial 7 uid-1 e i m", partitions(), "uid-1", h));
		cut_assert_equal_int(dial::hello_cluster_mismatch, dial::check_hello("repl_dial 0 uid-2 e i m", partitions(), "uid-1", h));
		cut_assert_equal_int(dial::hello_bad_syntax, dial::check_hello("hello", partitions(), "uid-1", h));
		// a standby with no cluster_id refuses everything (the configuration requires one)
		cut_assert_equal_int(dial::hello_cluster_mismatch, dial::check_hello("repl_dial 0 uid-1 e i m", partitions(), "", h));
	}

	void test_hello_ok_carries_the_session_gen()
	{
		uint64_t g = 0;
		cut_assert_true(dial::parse_hello_ok(dial::format_hello_ok(42), g));
		cut_assert_equal_int(42, static_cast<int>(g));
		cut_assert_false(dial::parse_hello_ok("repl_dial_ok 0", g));
		cut_assert_false(dial::parse_hello_ok("repl_dial_ok", g));
		cut_assert_false(dial::parse_hello_ok("SERVER_ERROR x", g));
	}
	// }}}

	// {{{ two hellos
	void test_first_hello_is_adopted()
	{
		cut_assert_equal_int(dial::adopt_new, dial::decide_adoption(false, dial::identity(), ident(), vector<dial::identity>()));
	}

	// the same master connecting again (the old connection may be half open): the new one replaces it
	void test_the_same_master_reconnecting_replaces_the_old_connection()
	{
		cut_assert_equal_int(dial::adopt_replace, dial::decide_adoption(true, ident(), ident(), vector<dial::identity>()));
	}

	// the successor's hello replaces the old master's connection; one connection remains
	void test_a_new_master_replaces_the_old_one()
	{
		cut_assert_equal_int(dial::adopt_replace,
			dial::decide_adoption(true, ident("3:e", "1:i", "m1"), ident("4:e", "2:i", "m2"), vector<dial::identity>()));
	}

	// the old master that has not noticed its demotion dials again: it must not evict the current one
	void test_a_master_that_was_left_does_not_evict_the_current_one()
	{
		vector<dial::identity> retired;
		dial::note_retired(retired, ident("3:e", "1:i", "m1"));
		cut_assert_equal_int(dial::adopt_refuse_retired,
			dial::decide_adoption(true, ident("4:e", "2:i", "m2"), ident("3:e", "1:i", "m1"), retired));
		// and with no current connection at all
		cut_assert_equal_int(dial::adopt_refuse_retired,
			dial::decide_adoption(false, dial::identity(), ident("3:e", "1:i", "m1"), retired));
	}

	void test_retired_identities_are_bounded_and_deduplicated()
	{
		vector<dial::identity> retired;
		for (int i = 0; i < 40; i++) {
			char b[16];
			snprintf(b, sizeof(b), "%d:e", i);
			dial::note_retired(retired, ident(b));
			dial::note_retired(retired, ident(b));
		}
		cut_assert_equal_int(16, static_cast<int>(retired.size()));
		dial::note_retired(retired, dial::identity());		// an incomplete identity is never kept
		cut_assert_equal_int(16, static_cast<int>(retired.size()));
	}
	// }}}

	// {{{ re-dial
	// the interval, then doubling, never above 60 s
	void test_dial_backoff()
	{
		cut_assert_equal_int(5000, dial::next_dial_delay_ms(0, 5000));		// a session that ended: the plain interval
		cut_assert_equal_int(5000, dial::next_dial_delay_ms(1, 5000));
		cut_assert_equal_int(10000, dial::next_dial_delay_ms(2, 5000));
		cut_assert_equal_int(20000, dial::next_dial_delay_ms(3, 5000));
		cut_assert_equal_int(40000, dial::next_dial_delay_ms(4, 5000));
		cut_assert_equal_int(60000, dial::next_dial_delay_ms(5, 5000));
		cut_assert_equal_int(60000, dial::next_dial_delay_ms(30, 5000));
		cut_assert_equal_int(60000, dial::next_dial_delay_ms(1, 90000));		// an interval above the cap is capped
		cut_assert_equal_int(100, dial::next_dial_delay_ms(1, 1));			// and below 100 ms is raised
	}

	// a read deadline with a snapshot of this session in flight keeps the session; EOF, an error and an idle session end it
	void test_session_survives_a_read_timeout_only_while_a_snapshot_is_in_flight()
	{
		dial::seed_wait w;
		cut_assert_false(w.in_progress_for(5));
		w.snapshot_started(5);
		w.snapshot_started(5);
		cut_assert_true(w.in_progress_for(5));
		w.snapshot_ended(5, false);
		cut_assert_true(w.in_progress_for(5));		// one thread still runs
		w.snapshot_ended(5, false);
		cut_assert_false(w.in_progress_for(5));		// none left, nothing served: the deadline ends it
		cut_assert_false(w.in_progress_for(0));
		cut_assert_true(dial::session_survives_read_end(-1, true, true));
		cut_assert_false(dial::session_survives_read_end(-1, false, true));
		cut_assert_false(dial::session_survives_read_end(-2, true, true));		// the peer closed (EOF)
		cut_assert_false(dial::session_survives_read_end(-3, true, true));		// a total deadline
		cut_assert_false(dial::session_survives_read_end(104, true, true));		// ECONNRESET
		cut_assert_false(dial::session_survives_read_end(110, true, true));		// ETIMEDOUT (keepalive found a dead peer)
		cut_assert_false(dial::session_survives_read_end(-1, true, false));		// closed
		cut_assert_false(dial::session_survives_read_end(0, true, true));
	}

	// after a snapshot was served and no request has come since, the standby loads the copy in silence: the session goes on
	void test_session_survives_a_read_timeout_after_a_snapshot_until_the_next_request()
	{
		dial::seed_wait w;
		w.snapshot_started(7);
		w.snapshot_ended(7, true);
		cut_assert_true(w.in_progress_for(7));		// served, the standby loads
		w.answered(7);
		cut_assert_false(w.in_progress_for(7));		// after the next request an idle deadline ends it
	}

	// an old session's snapshot, in flight or served, never extends a newer session
	void test_an_old_generation_does_not_extend_a_new_session()
	{
		dial::seed_wait w;
		w.snapshot_started(4);
		cut_assert_true(w.in_progress_for(4));
		cut_assert_false(w.in_progress_for(5));		// N-1 in flight, session N past its deadline
		w.snapshot_started(5);
		cut_assert_true(w.in_progress_for(5));		// N in flight
		w.snapshot_ended(5, false);
		cut_assert_false(w.in_progress_for(5));		// the old one still runs; it does not count for N
		cut_assert_true(w.in_progress_for(4));
		w.snapshot_ended(4, true);					// N-1 served and unanswered
		cut_assert_false(w.in_progress_for(5));
		cut_assert_true(w.in_progress_for(4));
		w.snapshot_started(5);
		w.snapshot_ended(5, true);					// N served: the marker moves to N
		cut_assert_true(w.in_progress_for(5));
		cut_assert_false(w.in_progress_for(4));
	}

	// out of order: session N's snapshot is served first, then N-1's late thread ends served; N keeps its mark
	// (N-1 never takes it away) while N's standby loads in silence, and N's answer ends N's wait
	void test_a_late_old_generation_end_does_not_take_the_new_mark()
	{
		dial::seed_wait w;
		w.snapshot_started(4);						// N-1 in flight
		w.snapshot_started(5);						// N in flight
		w.snapshot_ended(5, true);					// N served first: N's standby loads in silence
		cut_assert_true(w.in_progress_for(5));
		w.snapshot_ended(4, true);					// N-1 ends later, also served
		cut_assert_true(w.in_progress_for(5));		// N's read deadline still keeps the session
		w.snapshot_ended(4, false);					// and an unserved late end changes nothing for N either
		cut_assert_true(w.in_progress_for(5));
		w.answered(5);								// N's standby speaks again
		cut_assert_false(w.in_progress_for(5));
		cut_assert_false(w.in_progress_for(4));
		w.snapshot_started(4);
		w.snapshot_ended(4, true);					// a still later N-1 end after N's answer
		cut_assert_false(w.in_progress_for(5));		// does not extend N
	}

	// which requests end the wait: the stats of the final identity check precedes the load, so it does not
	void test_requests_that_end_the_seed_wait()
	{
		cut_assert_false(dial::request_ends_seed_wait("stats"));
		cut_assert_true(dial::request_ends_seed_wait("repl_sync_wal"));
		cut_assert_true(dial::request_ends_seed_wait("repl_snapshot_request"));
		cut_assert_true(dial::request_ends_seed_wait("repl_continuation"));
		cut_assert_true(dial::request_ends_seed_wait("repl_retired_ack"));
	}

	// only the current partition master dials; a demotion or a removed target ends it
	void test_dial_is_wanted_only_for_a_master_with_a_configured_target()
	{
		cut_assert_true(dial::dial_wanted(true, 3, true, false));
		cut_assert_false(dial::dial_wanted(false, 3, true, false));		// demoted / a replica / a proxy
		cut_assert_false(dial::dial_wanted(true, -1, true, false));		// master of nothing (not active)
		cut_assert_false(dial::dial_wanted(true, 3, false, false));		// the target was removed from the configuration
		cut_assert_false(dial::dial_wanted(true, 3, true, true));		// shutting down
	}

	void test_dial_targets()
	{
		vector<dial::target> t;
		string err;
		cut_assert_true(dial::parse_targets("192.0.2.10:12131, 192.0.2.11:12132;192.0.2.10:12131", t, err));
		cut_assert_equal_int(2, static_cast<int>(t.size()));
		cut_assert_equal_string("192.0.2.10", t[0].host.c_str());
		cut_assert_equal_int(12131, t[0].port);
		// the counting key of a destination is host AND port: two processes of one host are two
		cut_assert_equal_string("192.0.2.10:12131", t[0].label().c_str());
		cut_assert_true(dial::parse_targets("192.0.2.10:12131,192.0.2.10:12132", t, err));
		cut_assert_equal_int(2, static_cast<int>(t.size()));
		cut_assert_true(t[0].label() != t[1].label());
		cut_assert_true(dial::parse_targets("", t, err));
		cut_assert_equal_int(0, static_cast<int>(t.size()));
		cut_assert_false(dial::parse_targets("192.0.2.10", t, err));
		cut_assert_false(dial::parse_targets("192.0.2.10:0", t, err));
		cut_assert_false(dial::parse_targets("192.0.2.10:99999", t, err));
		cut_assert_false(dial::parse_targets("192.0.2.10:abc", t, err));
	}

	// every dial host is also a peer: the connection is counted, capped and alerted like any external follower
	void test_every_dial_host_must_also_be_a_peer()
	{
		vector<dial::target> t;
		string err;
		cut_assert_true(dial::parse_targets("192.0.2.10:12131", t, err));
		set<string> peers;
		cut_assert_false(dial::dial_hosts_are_peers(t, peers, err));
		cut_assert_true(err.find("192.0.2.10") != string::npos);
		peers.insert("192.0.2.10");
		cut_assert_true(dial::dial_hosts_are_peers(t, peers, err));
	}
	// }}}

	// {{{ the snapshot connection's binding (design 4.1)
	void test_a_snapshot_connection_of_the_current_attempt_is_accepted()
	{
		cut_assert_equal_int(dial::snapshot_accept,
			dial::check_snapshot_hello(snap_hello(5, "a1"), 0, "uid-1", adopted_session(5, "a1")));
	}

	// one connection per attempt: the second one is refused
	void test_one_snapshot_connection_per_attempt()
	{
		cut_assert_equal_int(dial::snapshot_duplicate,
			dial::check_snapshot_hello(snap_hello(5, "a1"), 0, "uid-1", adopted_session(5, "a1", true)));
	}

	void test_a_snapshot_connection_that_does_not_match_is_refused()
	{
		const dial::session_view s = adopted_session(5, "a1");
		cut_assert_equal_int(dial::snapshot_cluster_mismatch, dial::check_snapshot_hello(snap_hello(5, "a1", 0, "uid-2"), 0, "uid-1", s));
		cut_assert_equal_int(dial::snapshot_partition_mismatch, dial::check_snapshot_hello(snap_hello(5, "a1", 1), 0, "uid-1", s));
		// the master of another history (an old master's late snapshot after a switch)
		cut_assert_equal_int(dial::snapshot_identity_mismatch,
			dial::check_snapshot_hello(snap_hello(5, "a1", 0, "uid-1", ident("2:e", "1:i", "old")), 0, "uid-1", s));
		cut_assert_equal_int(dial::snapshot_identity_mismatch,
			dial::check_snapshot_hello(snap_hello(5, "a1", 0, "uid-1", ident("3:e", "9:i", "m1")), 0, "uid-1", s));
		// an older session's connection, after a newer hello was adopted
		cut_assert_equal_int(dial::snapshot_session_mismatch, dial::check_snapshot_hello(snap_hello(4, "a1"), 0, "uid-1", s));
		// a previous attempt's late connection
		cut_assert_equal_int(dial::snapshot_attempt_mismatch, dial::check_snapshot_hello(snap_hello(5, "a0"), 0, "uid-1", s));
		// nothing is waiting for a snapshot
		cut_assert_equal_int(dial::snapshot_no_attempt, dial::check_snapshot_hello(snap_hello(5, "a1"), 0, "uid-1", adopted_session(5, "")));
		// no session at all
		cut_assert_equal_int(dial::snapshot_no_session, dial::check_snapshot_hello(snap_hello(5, "a1"), 0, "uid-1", dial::session_view()));
	}

	void test_snapshot_request_and_hello_round_trip()
	{
		dial::snapshot_request r;
		r.partition = 2;
		r.session_gen = 9;
		r.attempt_id = "a77-3";
		const string line = dial::format_snapshot_request(r);
		cut_assert_equal_string("repl_snapshot_request 2 9 a77-3", line.c_str());
		dial::snapshot_request back;
		cut_assert_true(dial::parse_snapshot_request(line, back));
		cut_assert_equal_int(2, back.partition);
		cut_assert_equal_int(9, static_cast<int>(back.session_gen));
		cut_assert_equal_string("a77-3", back.attempt_id.c_str());
		cut_assert_false(dial::parse_snapshot_request("repl_snapshot_request 2 0 a", back));		// session_gen 0 is never issued
		cut_assert_false(dial::parse_snapshot_request("repl_snapshot_request 2 9", back));
		cut_assert_false(dial::parse_snapshot_request("repl_snapshot 2 9 a", back));

		const dial::snapshot_hello h = snap_hello(9, "a77-3", 2, "uid-1", ident("7:abc", "2:def", "master-9"));
		const string hl = dial::format_snapshot_hello(h);
		cut_assert_equal_string("repl_dial_snapshot 2 uid-1 7:abc 2:def master-9 9 a77-3", hl.c_str());
		dial::snapshot_hello hb;
		cut_assert_true(dial::parse_snapshot_hello(hl, hb));
		cut_assert_equal_int(2, hb.base.partition);
		cut_assert_equal_int(9, static_cast<int>(hb.session_gen));
		cut_assert_equal_string("a77-3", hb.attempt_id.c_str());
		cut_assert_true(hb.base.id.same_as(h.base.id));
		cut_assert_false(dial::parse_snapshot_hello("repl_dial_snapshot 2 uid-1 7:abc 2:def master-9 9", hb));
		cut_assert_false(dial::parse_snapshot_hello("repl_dial 2 uid-1 7:abc 2:def master-9 9 a", hb));
	}
	// }}}

	// {{{ the fencing token (design 4.2)
	struct adopter {
		dial::fencing_gate*	gate;
		int					timeout_ms;
		volatile int		done;
		bool				ok;
		uint64_t			gen;
	};

	void* adopt_thread(void* p)
	{
		adopter* a = static_cast<adopter*>(p);
		a->ok = a->gate->adopt(a->timeout_ms, a->gen);
		__atomic_store_n(&a->done, 1, __ATOMIC_SEQ_CST);
		return NULL;
	}

	// ORDER 1: the new hello was adopted before the commit entered its critical section: the token check fails
	void test_token_check_fails_when_a_hello_was_adopted_before_the_commit()
	{
		dial::fencing_gate g;
		uint64_t gen = 0, gen2 = 0;
		string attempt;
		cut_assert_true(g.adopt(1000, gen));
		cut_assert_true(g.begin_attempt("p", gen, attempt));			// the snapshot's attempt, under session `gen`
		cut_assert_true(g.attempt_is(gen, attempt));
		// staging and the final check are done; a newer hello is adopted before the commit
		cut_assert_true(g.adopt(1000, gen2));
		cut_assert_true(gen2 > gen);
		g.lock_for_commit();
		cut_assert_false(g.token_is(gen, attempt));					// nothing is committed
		g.unlock();
		cut_assert_false(g.attempt_is(gen, attempt));
		cut_assert_equal_string("", g.attempt().c_str());			// the attempt is void
	}

	// ORDER 2: the commit is inside its critical section: a hello waits for the end of it, then advances the token
	void test_a_hello_waits_for_a_commit_in_its_critical_section()
	{
		dial::fencing_gate g;
		uint64_t gen = 0;
		string attempt;
		cut_assert_true(g.adopt(1000, gen));
		cut_assert_true(g.begin_attempt("p", gen, attempt));
		g.lock_for_commit();
		cut_assert_true(g.token_is(gen, attempt));					// the commit proceeds

		adopter a;
		a.gate = &g;
		a.timeout_ms = 10000;
		a.done = 0;
		a.ok = false;
		a.gen = 0;
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, &adopt_thread, &a));
		usleep(300 * 1000);
		cut_assert_equal_int(0, __atomic_load_n(&a.done, __ATOMIC_SEQ_CST));	// still waiting: the token has not moved
		cut_assert_true(g.token_is(gen, attempt));
		g.unlock();
		pthread_join(t, NULL);
		cut_assert_true(a.ok);
		cut_assert_true(a.gen > gen);
		// after the commit, the new session's identity rules apply: the old attempt is not valid any more
		cut_assert_false(g.attempt_is(gen, attempt));
	}

	// a hello that cannot get the lock in time is refused (its connection is closed); the token is unchanged
	void test_a_hello_gives_up_after_the_commit_lock_timeout()
	{
		dial::fencing_gate g;
		uint64_t gen = 0, late = 0;
		string attempt;
		cut_assert_true(g.adopt(1000, gen));
		cut_assert_true(g.begin_attempt("p", gen, attempt));
		g.lock_for_commit();
		cut_assert_false(g.adopt(150, late));
		cut_assert_true(g.token_is(gen, attempt));
		g.unlock();
		cut_assert_true(g.attempt_is(gen, attempt));
	}

	void test_an_attempt_needs_a_session()
	{
		dial::fencing_gate g;
		uint64_t gen = 0;
		string attempt;
		cut_assert_false(g.begin_attempt("p", gen, attempt));		// no hello yet
		cut_assert_true(g.adopt(1000, gen));
		cut_assert_equal_int(1, static_cast<int>(gen));
		cut_assert_true(g.begin_attempt("p", gen, attempt));
		string second;
		cut_assert_true(g.begin_attempt("p", gen, second));
		cut_assert_true(attempt != second);						// a new attempt voids the earlier one
		cut_assert_false(g.attempt_is(gen, attempt));
		g.end_attempt();
		cut_assert_false(g.attempt_is(gen, second));
	}
	// }}}

	// {{{ allow_from
	void test_allow_from()
	{
		vector<dial::cidr> l;
		string err;
		cut_assert_true(dial::parse_allow_from("10.0.0.0/8, 192.0.2.5", l, err));
		uint32_t a = 0;
		cut_assert_true(dial::parse_ipv4("10.200.3.4", a));
		cut_assert_true(dial::allowed(l, a));
		cut_assert_true(dial::parse_ipv4("192.0.2.5", a));
		cut_assert_true(dial::allowed(l, a));
		cut_assert_true(dial::parse_ipv4("192.0.2.6", a));
		cut_assert_false(dial::allowed(l, a));
		cut_assert_true(dial::parse_ipv4("11.0.0.1", a));
		cut_assert_false(dial::allowed(l, a));
		cut_assert_false(dial::parse_allow_from("", l, err));						// required: an empty list would refuse everything
		cut_assert_false(dial::parse_allow_from("10.0.0.0/33", l, err));
		cut_assert_false(dial::parse_allow_from("10.0.0/8", l, err));
		cut_assert_false(dial::parse_allow_from("example.com", l, err));
		cut_assert_true(dial::parse_allow_from("0.0.0.0/0", l, err));
		cut_assert_true(dial::parse_ipv4("203.0.113.9", a));
		cut_assert_true(dial::allowed(l, a));
	}
	// }}}

	// {{{ the standby's configuration
	static const char* const dial_head =
		"mode = dial\nlisten = 0.0.0.0:12131\ncluster_id = uid-1\nallow_from = 10.0.0.0/8\n";
	static const char* const dial_parts =
		"[partition 0]\ndata_dir = /d/p0\n[partition 1]\ndata_dir = /d/p1\n";
	static const string dial_config = string(dial_head) + dial_parts;

	void test_config_mode_dial()
	{
		config c;
		string err;
		cut_assert_equal_int(0, parse_config(dial_config, c, err));
		cut_assert_true(c.dial);
		cut_assert_equal_int(0, validate_config(c, err));
		cut_assert_equal_string("uid-1", c.cluster_id.c_str());
		cut_assert_equal_int(30000, c.commit_lock_timeout_ms);
		// the default stays pull
		config p;
		cut_assert_equal_int(0, parse_config("discovery = a:1\n[partition 0]\ndata_dir = /d\n", p, err));
		cut_assert_false(p.dial);
	}

	// the hold of a new master's hello for the old master's tail (tail drain)
	void test_config_retire_drain_timeout()
	{
		config c;
		string err;
		cut_assert_equal_int(0, parse_config(dial_config, c, err));
		cut_assert_equal_int(30000, c.retire_drain_timeout_ms);
		cut_assert_equal_int(0, validate_config(c, err));
		cut_assert_equal_int(0, parse_config(string(dial_head) + "retire_drain_timeout_ms = 5000\n" + dial_parts, c, err));
		cut_assert_equal_int(5000, c.retire_drain_timeout_ms);
		cut_assert_equal_int(0, validate_config(c, err));
		// out of range: refused rather than held for ever or not at all
		cut_assert_equal_int(0, parse_config(string(dial_head) + "retire_drain_timeout_ms = 999\n" + dial_parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
		cut_assert_equal_int(0, parse_config(string(dial_head) + "retire_drain_timeout_ms = 600001\n" + dial_parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
	}

	void test_config_mode_dial_requires_its_keys()
	{
		config c;
		string err;
		cut_assert_equal_int(-1, parse_config("mode = push\n", c, err));
		const string base = "mode = dial\n";
		const string parts = "[partition 0]\ndata_dir = /d/p0\n";
		cut_assert_equal_int(0, parse_config(base + "cluster_id = u\nallow_from = 10.0.0.0/8\n" + parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));		// no listen
		cut_assert_equal_int(0, parse_config(base + "listen = 0.0.0.0:1\nallow_from = 10.0.0.0/8\n" + parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));		// no cluster_id
		cut_assert_equal_int(0, parse_config(base + "listen = 0.0.0.0:1\ncluster_id = u\n" + parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));		// no allow_from
		cut_assert_equal_int(0, parse_config(base + "listen = 0.0.0.0:1\ncluster_id = u\nallow_from = nonsense\n" + parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
		// a dial standby discovers nothing and follows no named source
		cut_assert_equal_int(0, parse_config(base + "discovery = a:1\nlisten = 0.0.0.0:1\ncluster_id = u\nallow_from = 10.0.0.0/8\n" + parts, c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
		cut_assert_equal_int(0, parse_config(base + "listen = 0.0.0.0:1\ncluster_id = u\nallow_from = 10.0.0.0/8\n[partition 0]\nsource = a:1\ndata_dir = /d/p0\n", c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
	}

	// the dial keys have no meaning in pull mode: refused rather than ignored
	void test_config_dial_keys_belong_to_mode_dial()
	{
		config c;
		string err;
		cut_assert_equal_int(0, parse_config("discovery = a:1\nlisten = 0.0.0.0:1\n[partition 0]\ndata_dir = /d\n", c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
		cut_assert_equal_int(0, parse_config("discovery = a:1\ncluster_id = u\n[partition 0]\ndata_dir = /d\n", c, err));
		cut_assert_equal_int(-1, validate_config(c, err));
	}

	// pull's status line is unchanged; a dial standby adds how the master reached it
	void test_status_line_of_a_dial_standby()
	{
		partition_status s;
		s.partition = 0;
		s.phase = "following";
		const string pull = format_status(s, 100);
		cut_assert_not_null(strstr(pull.c_str(), "continued_hid=-"));
		cut_assert_null(strstr(pull.c_str(), "mode=dial"));
		s.dial = true;
		s.last_hello_unix = 90;
		s.connected_from = "10.1.2.3:41234";
		const string d = format_status(s, 100);
		cut_assert_equal_int(0, d.compare(0, pull.size(), pull));
		cut_assert_not_null(strstr(d.c_str(), " mode=dial last_hello_unix=90 connected_from=10.1.2.3:41234"));
	}
	// }}}
}

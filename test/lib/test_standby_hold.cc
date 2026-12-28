/**
 *	test_standby_hold.cc
 *
 *	The standby's slot of one partition (wal_standby_dial_slot.h), run for real over socket pairs: a new master's hello
 *	is HELD (repl_dial_wait) while the old session is alive, and adopted only after the old session was read to its end
 *	(or gone, or at the hold limit), in that order; a closed peer, a stop, a snapshot attempt in flight, a reconnect of the
 *	same master and a rollback are judged as the tail drain says (standby_retire_policy.h). No clock but the numbers the
 *	test passes to tick().
 */
#include <cppcutter.h>
#include <errno.h>
#include <pthread.h>
#include <algorithm>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <app.h>
#include <wal_standby_dial_slot.h>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_standby_hold {

	const int kHoldMs = 30000;

	static dial::identity ident(const string& tag) {
		dial::identity i;
		i.epoch = "e-" + tag;
		i.incarnation = "i-" + tag;
		i.master_id = "m-" + tag;
		return i;
	}

	// one end of a socket pair is the "master"'s connection as the slot sees it, the other is the master (the test)
	struct master_end {
		int fd;
		master_end(): fd(-1) {}
		~master_end() { if (fd >= 0) ::close(fd); }
		void close_now() { if (fd >= 0) { ::close(fd); fd = -1; } }
		// a line the slot wrote to the master ("" = nothing within ms)
		string line(int ms = 1000) {
			string out;
			for (;;) {
				struct pollfd p;
				p.fd = fd;
				p.events = POLLIN;
				p.revents = 0;
				if (poll(&p, 1, ms) <= 0) {
					return out;
				}
				char c;
				if (read(fd, &c, 1) != 1) {
					return out;
				}
				if (c == '\n') {
					while (!out.empty() && out[out.size() - 1] == '\r') out.erase(out.size() - 1);
					return out;
				}
				out += c;
			}
		}
		bool quiet(int ms = 100) {
			struct pollfd p;
			p.fd = fd;
			p.events = POLLIN;
			p.revents = 0;
			return poll(&p, 1, ms) <= 0;
		}
		// the slot closed its end
		bool eof(int ms = 1000) {
			struct pollfd p;
			p.fd = fd;
			p.events = POLLIN;
			p.revents = 0;
			if (poll(&p, 1, ms) <= 0) {
				return false;
			}
			char c;
			return read(fd, &c, 1) == 0;
		}
	};

	static shared_dial_session session(master_end& m, const dial::identity& id, const string& from = "10.0.0.1:1") {
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		shared_dial_session s(new dial_session());
		s->conn.reset(new connection_tcp(sv[0], addr));
		m.fd = sv[1];
		s->hello.partition = 0;
		s->hello.cluster_id = "uid-1";
		s->hello.id = id;
		s->from = from;
		return s;
	}

	// the runner's connection inside its own close(): the number has been released and an unrelated socket has it
	struct drop_in_close_conn : public connection_tcp {
		dial_slot* slot;
		shared_dial_session session;
		int number, peer;
		bool hit;
		drop_in_close_conn(int sock, const struct sockaddr_un& a): connection_tcp(sock, a), slot(NULL), number(-1), peer(-1), hit(false) { }
		static void* run_drop(void* p) {
			drop_in_close_conn* c = static_cast<drop_in_close_conn*>(p);
			c->slot->drop(c->session);
			return NULL;
		}
		virtual int _sys_close(int fd) {
			const int r = connection_tcp::_sys_close(fd);
			int sv[2];
			pthread_t t;
			if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
				return r;
			}
			if (sv[1] == fd) {
				std::swap(sv[0], sv[1]);
			} else if (sv[0] != fd && dup2(sv[0], fd) == fd) {
				::close(sv[0]);
				sv[0] = fd;
			}
			if (sv[0] == fd && pthread_create(&t, NULL, &drop_in_close_conn::run_drop, this) == 0) {
				this->number = fd;
				this->peer = sv[1];
				pthread_join(t, NULL);
				struct pollfd p = { sv[1], POLLRDHUP, 0 };
				this->hit = poll(&p, 1, 0) > 0 && (p.revents & (POLLRDHUP | POLLHUP)) != 0;
			}
			return r;
		}
	};

	// the current session's connection: once armed, its owner (the runner, or the seed's WAL reader) closes it between the
	// slot's reading of the number and its use; if the number is released, an unrelated live socket takes it
	struct closed_during_peek_conn : public connection_tcp {
		bool armed, started;
		pthread_t closer;
		int close_done, number, peer;
		closed_during_peek_conn(int sock, const struct sockaddr_un& a): connection_tcp(sock, a), armed(false), started(false), closer(), close_done(0), number(-1), peer(-1) { }
		void finish() {
			if (started) { pthread_join(closer, NULL); started = false; }
			if (number >= 0) { ::close(number); ::close(peer); number = peer = -1; }
		}
		static void* run_close(void* p) {
			closed_during_peek_conn* c = static_cast<closed_during_peek_conn*>(p);
			c->close();
			__atomic_store_n(&c->close_done, 1, __ATOMIC_SEQ_CST);
			return NULL;
		}
		virtual ssize_t _sys_peek(int fd) {
			if (!armed) {
				return connection_tcp::_sys_peek(fd);
			}
			armed = false;
			started = pthread_create(&closer, NULL, &closed_during_peek_conn::run_close, this) == 0;
			for (int i = 0; i < 300 && !__atomic_load_n(&close_done, __ATOMIC_SEQ_CST); i++) {
				usleep(1000);
			}
			int sv[2];
			if (fcntl(fd, F_GETFD) < 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
				if (sv[1] == fd) {
					std::swap(sv[0], sv[1]);
				} else if (sv[0] != fd && dup2(sv[0], fd) == fd) {
					::close(sv[0]);
					sv[0] = fd;
				}
				number = sv[0];
				peer = sv[1];
			}
			return connection_tcp::_sys_peek(fd);
		}
	};

	static closed_during_peek_conn* session_closed_during_peek(master_end& m, shared_dial_session& s) {
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		closed_during_peek_conn* c = new closed_during_peek_conn(sv[0], addr);
		s.reset(new dial_session());
		s->conn.reset(c);
		m.fd = sv[1];
		s->hello.partition = 0;
		s->hello.cluster_id = "uid-1";
		s->hello.id = ident("old");
		s->from = "10.0.0.1:1";
		return c;
	}

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void teardown()
	{
		delete stats_object;
	}

	static uint64_t after_limit() { return dial_slot_now_ms() + kHoldMs + 1; }

	// a slot with the old master's session adopted (session 1)
	struct fixture {
		dial_slot slot;
		master_end old_end, new_end;
		shared_dial_session old_s, new_s;
		fixture(): slot(0, kHoldMs) {}
		void adopt_old() {
			old_s = session(old_end, ident("old"), "10.0.0.1:1");
			string why;
			cut_assert_equal_int(dial_slot::adopt_done, slot.adopt(old_s, 1000, why));
			cut_assert_equal_string("repl_dial_ok 1", old_end.line().c_str());
		}
		dial_slot::adopt_result hello_new(const string& tag = "new") {
			new_s = session(new_end, ident(tag), "10.0.0.2:2");
			string why;
			return slot.adopt(new_s, 1000, why);
		}
	};

	// the main thread's drop() at a stop while the thread that reads the session closes it on an error
	void test_drop_during_the_sessions_own_close_spares_the_socket_that_took_the_number()
	{
		dial_slot slot(0, kHoldMs);
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		drop_in_close_conn* c = new drop_in_close_conn(sv[0], addr);
		shared_dial_session s(new dial_session());
		s->conn.reset(c);
		s->hello.partition = 0;
		s->hello.cluster_id = "uid-1";
		s->hello.id = ident("old");
		s->from = "10.0.0.1:1";
		string why;
		cut_assert_equal_int(dial_slot::adopt_done, slot.adopt(s, 1000, why));
		c->slot = &slot;
		c->session = s;
		::close(sv[1]);		// the master is gone: the next read ends in the connection's own close()
		char* line = NULL;
		cut_assert_operator(c->readline(&line), <, 0);
		c->session.reset();
		cut_assert_equal_int(sv[0], c->number);
		const bool hit = c->hit;
		::close(c->number);
		::close(c->peer);
		cut_assert_false(hit, cut_message("drop() shut down the unrelated socket that had taken the number"));
	}

	void test_the_first_hello_is_adopted_with_the_first_session()
	{
		fixture f;
		f.adopt_old();
		cut_assert_true(f.slot.session() == f.old_s);
		cppcut_assert_equal(static_cast<uint64_t>(1), f.old_s->gen);
	}

	void test_a_hello_of_another_master_is_held_while_the_old_session_is_alive()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		// held: the old session is still THE session, nothing was adopted, no ok was sent
		cut_assert_true(f.slot.session() == f.old_s);
		cut_assert_true(f.new_end.quiet());
		cppcut_assert_equal(static_cast<uint64_t>(1), f.slot.gate().gen());
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 0;
		f.slot.hold_stats(holds, timeouts, holding);
		cppcut_assert_equal(static_cast<uint64_t>(1), holds);
		cut_assert_equal_int(1, holding);
	}

	void test_hold_then_read_to_the_end_then_adopt_in_that_order()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		// ticks before the end and before the limit change nothing
		f.slot.tick(dial_slot_now_ms() + 10, false);
		f.slot.tick(dial_slot_now_ms() + 1000, false);
		cut_assert_true(f.slot.session() == f.old_s);
		cut_assert_true(f.new_end.quiet());
		// the old session is read to its S and acknowledged: now, and only now, the new hello is adopted
		f.slot.session_retired(f.old_s, 900);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
		cppcut_assert_equal(static_cast<uint64_t>(2), f.new_s->gen);
		cppcut_assert_equal(static_cast<uint64_t>(2), f.slot.gate().gen());
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 1;
		f.slot.hold_stats(holds, timeouts, holding);
		cut_assert_equal_int(0, holding);
		cppcut_assert_equal(static_cast<uint64_t>(0), timeouts);
		uint64_t n = 0, s = 0;
		int64_t at = 0;
		f.slot.drained_stats(n, at, s);
		cppcut_assert_equal(static_cast<uint64_t>(1), n);
		cppcut_assert_equal(static_cast<uint64_t>(900), s);
		// the old session's connection is finished
		cut_assert_true(f.old_end.eof());
	}

	void test_the_hold_ends_at_the_limit_and_the_hello_is_adopted()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.slot.tick(dial_slot_now_ms() + kHoldMs - 1000, false);
		cut_assert_true(f.slot.session() == f.old_s);
		f.slot.tick(after_limit(), false);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 1;
		f.slot.hold_stats(holds, timeouts, holding);
		cppcut_assert_equal(static_cast<uint64_t>(1), timeouts);
		cut_assert_equal_int(0, holding);
		// the old session was dropped by the adoption (its attempt, if any, is void)
		cut_assert_true(f.old_end.eof());
	}

	void test_the_old_session_gone_adopts_the_held_hello_without_waiting()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.slot.drop(f.old_s);						// the runner gave the broken stream up
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 1;
		f.slot.hold_stats(holds, timeouts, holding);
		cppcut_assert_equal(static_cast<uint64_t>(0), timeouts);		// not the limit
	}

	void test_the_old_master_closing_its_end_ends_the_hold()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.old_end.close_now();						// the old master died: nothing more to read
		f.slot.tick(dial_slot_now_ms() + 10, false);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
	}

	void test_a_held_hello_whose_master_closed_is_dropped_and_the_old_session_stays()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.new_end.close_now();						// the new master is not master any more (a rollback)
		f.slot.tick(dial_slot_now_ms() + 10, false);
		cut_assert_true(f.slot.session() == f.old_s);
		cppcut_assert_equal(static_cast<uint64_t>(1), f.slot.gate().gen());		// the token did not move
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 1;
		f.slot.hold_stats(holds, timeouts, holding);
		cut_assert_equal_int(0, holding);
		// the old session carries on: ending it later adopts nothing
		f.slot.session_retired(f.old_s, 900);
		cut_assert_true(f.slot.session() == NULL);
	}

	void test_a_stopping_standby_closes_the_held_hello_and_adopts_nothing()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.slot.tick(dial_slot_now_ms() + 10, true);
		cut_assert_true(f.new_end.eof());
		cut_assert_true(f.slot.session() == f.old_s);
		cppcut_assert_equal(static_cast<uint64_t>(1), f.slot.gate().gen());
	}

	void test_a_snapshot_attempt_in_flight_adopts_the_new_hello_at_once()
	{
		// a re-seed cannot go on across a switch: there is nothing to wait for
		fixture f;
		f.adopt_old();
		uint64_t gen = 0;
		string attempt;
		cut_assert_true(f.slot.begin_attempt(gen, attempt));
		cut_assert_equal_int(dial_slot::adopt_done, f.hello_new());
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
		cut_assert_false(f.slot.gate().attempt_is(gen, attempt));			// the attempt is void
	}

	void test_the_same_master_reconnecting_is_not_held()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_done, f.hello_new("old"));
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		cut_assert_true(f.slot.session() == f.new_s);
	}

	void test_a_newer_hello_takes_the_place_of_the_held_one()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new("new"));
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		master_end third;
		shared_dial_session t = session(third, ident("third"), "10.0.0.3:3");
		string why;
		cut_assert_equal_int(dial_slot::adopt_held, f.slot.adopt(t, 1000, why));
		cut_assert_equal_string("repl_dial_wait", third.line().c_str());
		cut_assert_true(f.new_end.eof());								// the first held one was closed
		f.slot.session_retired(f.old_s, 900);
		cut_assert_equal_string("repl_dial_ok 2", third.line().c_str());
		cut_assert_true(f.slot.session() == t);
	}

	void test_a_hello_with_no_session_to_wait_for_is_adopted()
	{
		fixture f;
		f.adopt_old();
		f.slot.session_retired(f.old_s, 900);				// read to its end first
		cut_assert_true(f.slot.session() == NULL);
		cut_assert_equal_int(dial_slot::adopt_done, f.hello_new());
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
	}

	// {{{ the old session's connection is closed by its owner while the slot looks at it
	void test_a_new_hello_is_not_held_for_a_session_closed_while_it_is_looked_at()
	{
		fixture f;
		closed_during_peek_conn* c = session_closed_during_peek(f.old_end, f.old_s);
		string why;
		cut_assert_equal_int(dial_slot::adopt_done, f.slot.adopt(f.old_s, 1000, why));
		cut_assert_equal_string("repl_dial_ok 1", f.old_end.line().c_str());
		f.old_end.close_now();		// the old master is gone
		c->armed = true;
		const dial_slot::adopt_result r = f.hello_new();
		const bool looked = !c->armed;
		c->finish();
		cut_assert_true(looked);
		cut_assert_equal_int(dial_slot::adopt_done, r);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
	}

	void test_a_session_closed_while_it_is_looked_at_is_gone_not_timed_out()
	{
		fixture f;
		closed_during_peek_conn* c = session_closed_during_peek(f.old_end, f.old_s);
		string why;
		cut_assert_equal_int(dial_slot::adopt_done, f.slot.adopt(f.old_s, 1000, why));
		cut_assert_equal_string("repl_dial_ok 1", f.old_end.line().c_str());
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.old_end.close_now();
		c->armed = true;
		f.slot.tick(after_limit(), false);
		const bool looked = !c->armed;
		c->finish();
		cut_assert_true(looked);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		uint64_t holds = 0, timeouts = 0;
		unsigned holding = 1;
		f.slot.hold_stats(holds, timeouts, holding);
		cppcut_assert_equal(static_cast<uint64_t>(0), timeouts);
	}
	// }}}

	// {{{ rollback: who may dial again after the old master's tail was acknowledged
	void test_after_the_ack_the_same_master_dialing_again_is_taken()
	{
		// the handover was rolled back after S: the old master is master again, same identity
		fixture f;
		f.adopt_old();
		f.slot.session_retired(f.old_s, 900);
		cut_assert_equal_int(dial_slot::adopt_done, f.hello_new("old"));
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
	}

	void test_the_history_left_for_a_new_master_is_refused_but_not_the_copys_own()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new("new"));
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.slot.session_retired(f.old_s, 900);					// the new master is adopted
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		// the copy has not continued: it is still on the OLD master's history
		dial::identity copy = ident("old");
		f.slot.set_copy_identity(copy);
		master_end again;
		shared_dial_session o = session(again, ident("old"), "10.0.0.1:9");
		string why;
		cut_assert_equal_int(dial_slot::adopt_done, f.slot.adopt(o, 1000, why));		// R3: the old master dials again, the copy's history is taken
		cut_assert_equal_string("repl_dial_ok 3", again.line().c_str());
	}

	void test_once_the_copy_continued_the_old_master_is_refused_as_left()
	{
		fixture f;
		f.adopt_old();
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new("new"));
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		f.slot.session_retired(f.old_s, 900);
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		f.slot.set_copy_identity(ident("new"));					// the chain continued on the new master
		master_end again;
		shared_dial_session o = session(again, ident("old"), "10.0.0.1:9");
		string why;
		cut_assert_equal_int(dial_slot::adopt_refused, f.slot.adopt(o, 1000, why));
		cut_assert_equal_string("retired_identity", why.c_str());
		cut_assert_true(f.slot.session() == f.new_s);
	}

	void test_a_session_read_to_its_end_is_left_when_another_master_is_adopted_later()
	{
		// no hello was waiting: the drained session's history is noted as left when the next master is adopted
		fixture f;
		f.adopt_old();
		f.slot.session_retired(f.old_s, 900);
		cut_assert_equal_int(dial_slot::adopt_done, f.hello_new("new"));
		cut_assert_equal_string("repl_dial_ok 2", f.new_end.line().c_str());
		master_end again;
		shared_dial_session o = session(again, ident("old"), "10.0.0.1:9");
		string why;
		cut_assert_equal_int(dial_slot::adopt_refused, f.slot.adopt(o, 1000, why));
		cut_assert_equal_string("retired_identity", why.c_str());
	}
	// }}}

	// {{{ fencing
	void test_the_token_moves_only_when_the_held_hello_is_adopted()
	{
		fixture f;
		f.adopt_old();
		uint64_t gen = 0;
		string attempt;
		cut_assert_equal_int(dial_slot::adopt_held, f.hello_new());
		cut_assert_equal_string("repl_dial_wait", f.new_end.line().c_str());
		cppcut_assert_equal(static_cast<uint64_t>(1), f.slot.gate().gen());		// the hold does not move it
		f.slot.tick(after_limit(), false);
		cppcut_assert_equal(static_cast<uint64_t>(2), f.slot.gate().gen());		// the adoption does, once
		f.slot.tick(after_limit(), false);
		cppcut_assert_equal(static_cast<uint64_t>(2), f.slot.gate().gen());
		(void)gen;
		(void)attempt;
	}
	// }}}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

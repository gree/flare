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
 *	test_connection_tcp.cc
 *
 *	@author	Benjamin Surma <benjamin.surma@gree.net>
 */
#include <cppcutter.h>

#include "test_connection_tcp.h"

#include "common_connection_tests.h"
#include <app.h>
#include <connection_tcp.h>

#include <iostream>
#include <vector>
#include <utility>
#include <string>
#include <time.h>
#include <errno.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <netinet/in.h>
#include <signal.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <string.h>
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>

using namespace gree::flare;

namespace test_connection_tcp
{
	server* server_object;

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
		server_object = NULL;
	}

	connection* new_connection_tcp(const std::string& input, int* timeout = NULL)
	{
		server_object = new server(input);
		connection_tcp* instance = new connection_tcp("localhost", server_object->get_port());
		if (timeout)
			instance->set_read_timeout(*timeout);
		cut_assert_equal_string("localhost", instance->get_host().c_str());
		cut_assert_equal_int(server_object->get_port(), instance->get_port());
		sleep(1);
		return instance;
	}

	connection* connection_tcp_factory(const std::string& input)
	{
		int one_second = 1000;
		return new_connection_tcp(input, &one_second);
	}

	COMMON_CONNECTION_TEST(connection_tcp, readsize_basic);
	COMMON_CONNECTION_TEST(connection_tcp, readsize_zero);
	COMMON_CONNECTION_TEST(connection_tcp, readsize_empty);
	COMMON_CONNECTION_TEST(connection_tcp, readline_basic);
	COMMON_CONNECTION_TEST(connection_tcp, readline_unix);
	COMMON_CONNECTION_TEST(connection_tcp, push_back_basic);

	struct connection_tcp_test : public connection_tcp
	{
		using connection_tcp::_addr_family;
		using connection_tcp::_sock;
		using connection_tcp::_read_buf;
		using connection_tcp::_read_buf_p;
		using connection_tcp::_read_buf_len;
	};

	void test_connection_tcp_readsize_greedy()
	{
		shared_connection c(new_connection_tcp("short"));
		c->open();
		connection_tcp& ctcp = dynamic_cast<connection_tcp&>(*c);
		cut_assert_equal_int(10*60*1000, ctcp.get_read_timeout());
		cut_assert_equal_int(0, ctcp.set_read_timeout(1000)); // 1s.
		cut_assert_equal_int(1000, ctcp.get_read_timeout());
		char* buffer = NULL;
		cut_assert_equal_int(-1, c->readsize(10, &buffer));
		cut_assert_equal_int(0, static_cast<connection_tcp_test&>(*c)._read_buf_len);
		delete[] buffer;
	}
	
	void test_connection_tcp_readline_no_newline()
	{
		shared_connection c(new_connection_tcp("1 line only!"));
		c->open();
		connection_tcp& ctcp = dynamic_cast<connection_tcp&>(*c);
		cut_assert_equal_int(10*60*1000, ctcp.get_read_timeout());
		cut_assert_equal_int(0, ctcp.set_read_timeout(1000)); // 1s.
		cut_assert_equal_int(1000, ctcp.get_read_timeout());
		char* buffer = NULL;
		cut_assert_equal_int(-1, c->readline(&buffer));
		cut_assert_equal_int(0, static_cast<connection_tcp_test&>(*c)._read_buf_len);
		delete[] buffer;
	}

	void test_connection_tcp_check_internal_buffer()
	{
		shared_connection c(new_connection_tcp("0123456789"));
		c->open();
		char* buffer = NULL;
		bool actual;
		cut_assert_equal_int(5, c->read(&buffer, 5, false, actual));
		cut_assert_equal_substring("01234", buffer, 5);
		cut_assert_equal_boolean(true, actual);
		delete[] buffer;
		buffer = NULL;
		cut_assert_equal_substring("0123456789", static_cast<connection_tcp_test&>(*c)._read_buf, 10);
		cut_assert_equal_int(5, static_cast<connection_tcp_test&>(*c)._read_buf_len);
		cut_assert_equal_substring("56789", static_cast<connection_tcp_test&>(*c)._read_buf_p, 5);
		cut_assert_equal_int(5, c->read(&buffer, 5, false, actual));
		cut_assert_equal_substring("56789", buffer, 5);
		cut_assert_equal_boolean(false, actual);
		delete[] buffer;
	}

	bool get_tcp_nodelay(sa_family_t addr_family, int sock)
	{
		cut_assert(addr_family != AF_UNIX);
		int flag = 0;
		socklen_t flaglen = sizeof(flag);
		cut_assert_equal_int(0,
			      getsockopt(sock, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<char*>(&flag), &flaglen));
		return flag?true:false;
	}

	void test_connection_tcp_nodelay()
	{
		shared_connection c(new_connection_tcp(""));
		c->open();
		connection_tcp_test& ctcp = static_cast<connection_tcp_test&>(*c);
		bool nodelay;
		cut_assert_equal_int(0, ctcp.get_tcp_nodelay(nodelay));
		cut_assert_equal_boolean(false, nodelay);
		cut_assert_equal_boolean(false, get_tcp_nodelay(ctcp._addr_family, ctcp._sock));

		cut_assert_equal_int(0, ctcp.set_tcp_nodelay(true));
		cut_assert_equal_int(0, ctcp.get_tcp_nodelay(nodelay));
		cut_assert_equal_boolean(true, nodelay);
		cut_assert_equal_boolean(true, get_tcp_nodelay(ctcp._addr_family, ctcp._sock));

		cut_assert_equal_int(0, ctcp.set_tcp_nodelay(false));
		cut_assert_equal_int(0, ctcp.get_tcp_nodelay(nodelay));
		cut_assert_equal_boolean(false, nodelay);
		cut_assert_equal_boolean(false, get_tcp_nodelay(ctcp._addr_family, ctcp._sock));
	}

	// ---- deadlines (review 2026-10-06): a per-read timeout bounds a SILENT
	// peer; only the total deadline bounds a peer that TRICKLES bytes; the
	// connect deadline bounds an address that never answers.
	namespace {
		uint64_t mono_ms() {
			struct timespec ts;
			clock_gettime(CLOCK_MONOTONIC, &ts);
			return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
		}
		struct trickle_server {
			int sfd;
			unsigned short port;
			pthread_t th;
			bool started;
			trickle_server() : sfd(-1), port(0), started(false) {
				// the client may close while this server still writes: a write
				// to a closed peer must fail with EPIPE, not kill the test
				// process with SIGPIPE (flared ignores SIGPIPE as well)
				signal(SIGPIPE, SIG_IGN);
				sfd = socket(AF_INET, SOCK_STREAM, 0);
				int on = 1;
				setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
				struct sockaddr_in a;
				memset(&a, 0, sizeof(a));
				a.sin_family = AF_INET;
				a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
				a.sin_port = 0;
				// ::bind, not std::bind (an unqualified bind resolved to
				// std::bind here and silently bound nothing: port 0)
				if (::bind(sfd, (struct sockaddr*)&a, sizeof(a)) != 0) return;
				socklen_t len = sizeof(a);
				::getsockname(sfd, (struct sockaddr*)&a, &len);
				port = ntohs(a.sin_port);
				::listen(sfd, 4);
				started = (pthread_create(&th, NULL, &trickle_server::run, this) == 0);
			}
			static void* run(void* p) {
				trickle_server* self = static_cast<trickle_server*>(p);
				// never block forever: a client that does not come must not
				// hang the suite in the destructor's join
				struct pollfd pfd;
				pfd.fd = self->sfd;
				pfd.events = POLLIN;
				pfd.revents = 0;
				if (poll(&pfd, 1, 10000) != 1) return NULL;
				int c = ::accept(self->sfd, NULL, NULL);
				if (c < 0) return NULL;
				for (int i = 0; i < 20; i++) {		// 6 s of one byte / 300 ms, never a newline
					if (write(c, "a", 1) != 1) break;
					usleep(300 * 1000);
				}
				close(c);
				return NULL;
			}
			~trickle_server() {
				if (started) pthread_join(th, NULL);
				if (sfd >= 0) close(sfd);
			}
		};
	}

	void test_connection_tcp_read_timeout_bounds_a_silent_peer()
	{
		// the test server sends its output and then HOLDS the connection
		shared_connection c(new_connection_tcp("no newline, then silence"));
		cut_assert_equal_int(0, c->open());
		connection_tcp& ctcp = dynamic_cast<connection_tcp&>(*c);
		ctcp.set_read_timeout(1000);
		char* line = NULL;
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, c->readline(&line));
		const uint64_t took = mono_ms() - t0;
		// the per-read TIMEOUT ended it (not the peer closing: that is -2)
		cut_assert_equal_int(-1, ctcp.get_errno());
		cut_assert_operator(took, >=, (uint64_t)900);
		cut_assert_operator(took, <, (uint64_t)3000);
		delete[] line;
	}

	void test_connection_tcp_total_deadline_bounds_a_trickling_peer()
	{
		trickle_server srv;
		cut_assert_true(srv.started && srv.port != 0, cut_message("the local trickle server did not start (port %d)", (int)srv.port));
		connection_tcp* t = new connection_tcp("localhost", srv.port);
		shared_connection c(t);
		t->set_read_timeout(1000);			// never fires: a byte arrives every 300 ms
		cut_assert_equal_int(0, c->open(), cut_message("connect to the local trickle server on port %d failed (errno %d)", (int)srv.port, t->get_errno()));
		t->set_deadline_from_now(1500);
		char* line = NULL;
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, c->readline(&line));
		const uint64_t took = mono_ms() - t0;
		cut_assert_equal_int(-3, t->get_errno(), cut_message("readline ended after %llu ms with errno %d", (unsigned long long)took, t->get_errno()));			// the TOTAL deadline ended it
		cut_assert_operator(took, <, (uint64_t)3000);		// not the 6 s of trickling
		cut_assert_operator(took, >=, (uint64_t)1400);
		delete[] line;
	}

	void test_connection_tcp_connect_deadline_bounds_an_unanswered_address()
	{
		// 192.0.2.1 (TEST-NET-1, RFC 5737) is never routed: either the
		// connect is refused at once or it would wait for the kernel's SYN
		// timeout; with a deadline it must give up within the deadline.
		connection_tcp* t = new connection_tcp("192.0.2.1", 9);
		shared_connection c(t);
		t->set_connect_timeout_ms(1000);
		t->set_connect_retry_limit(1);
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, c->open());
		const uint64_t took = mono_ms() - t0;
		if (t->get_errno() != ETIMEDOUT) {
			// refused or unreachable at once: the DEADLINE path was not reached
			// (this network answers for TEST-NET-1). Not a pass of this test.
			cut_omit("connect to 192.0.2.1 failed immediately (errno %d): the connect deadline was not exercised here", t->get_errno());
		}
		cut_assert_operator(took, >=, (uint64_t)1800);		// two 1 s deadlines
		cut_assert_operator(took, <, (uint64_t)5000);		// 2 tries x 1 s + retry wait
	}

	// ---- write bounds (verification capture, 2026-10-12): a peer that stays
	// connected but never reads used to block write() forever (the poll loop
	// had no deadline). An accepted, NON-BLOCKING socket as flared's server
	// side has; the peer connects and never reads.
	namespace {
		struct stalled_pair {
			int lfd, cfd, afd;
			struct sockaddr_in addr;
			stalled_pair() : lfd(-1), cfd(-1), afd(-1) {
				lfd = socket(AF_INET, SOCK_STREAM, 0);
				memset(&addr, 0, sizeof(addr));
				addr.sin_family = AF_INET;
				addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
				addr.sin_port = 0;
				bind(lfd, (struct sockaddr*)&addr, sizeof(addr));
				listen(lfd, 1);
				socklen_t l = sizeof(addr);
				getsockname(lfd, (struct sockaddr*)&addr, &l);
				cfd = socket(AF_INET, SOCK_STREAM, 0);
				int small = 4096;
				setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &small, sizeof(small));
				connect(cfd, (struct sockaddr*)&addr, sizeof(addr));
				struct sockaddr_in peer;
				socklen_t pl = sizeof(peer);
				afd = accept(lfd, (struct sockaddr*)&peer, &pl);
				fcntl(afd, F_SETFL, fcntl(afd, F_GETFL, 0) | O_NONBLOCK);
			}
			~stalled_pair() {
				if (cfd >= 0) ::close(cfd);
				if (lfd >= 0) ::close(lfd);
			}
		};
	}

	void test_write_progress_timeout_ends_a_write_to_a_peer_that_stopped_reading()
	{
		stalled_pair sp;
		cut_assert_operator(sp.afd, >=, 0);
		connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
		shared_connection c(t);
		t->set_write_progress_timeout_ms(1500);
		const int n = 64 << 20;		// far beyond both socket buffers
		char* buf = new char[n];
		memset(buf, 'x', n);
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, c->write(buf, n));
		const uint64_t took = mono_ms() - t0;
		delete[] buf;
		cut_assert_equal_int(-4, t->get_errno());
		cut_assert_operator(took, >=, (uint64_t)1400);
		cut_assert_operator(took, <, (uint64_t)5000);
		cut_assert_false(t->is_available());		// closed: the serve ends
	}

	void test_write_deadline_ends_a_write_even_with_a_longer_progress_timeout()
	{
		stalled_pair sp;
		connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
		shared_connection c(t);
		t->set_write_progress_timeout_ms(60000);
		t->set_write_deadline_from_now(1000);
		const int n = 64 << 20;
		char* buf = new char[n];
		memset(buf, 'x', n);
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, c->write(buf, n));
		const uint64_t took = mono_ms() - t0;
		delete[] buf;
		cut_assert_equal_int(-5, t->get_errno());
		cut_assert_operator(took, <, (uint64_t)4000);
		// a later write is refused (the socket is closed)
		cut_assert_equal_int(-1, c->write("x", 1));
	}

	void test_write_bounds_do_not_end_a_write_the_peer_reads()
	{
		stalled_pair sp;
		connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
		shared_connection c(t);
		t->set_write_progress_timeout_ms(1000);
		t->set_write_deadline_from_now(30000);
		const int n = 1 << 20;
		char* buf = new char[n];
		memset(buf, 'y', n);
		// the peer reads in another thread: every byte arrives, no bound fires
		struct reader {
			static void* run(void* a) {
				int fd = *static_cast<int*>(a);
				char b[65536];
				long total = 0;
				while (total < (1 << 20)) {
					ssize_t r = ::read(fd, b, sizeof(b));
					if (r <= 0) break;
					total += r;
				}
				return reinterpret_cast<void*>(total);
			}
		};
		pthread_t th;
		pthread_create(&th, NULL, reader::run, &sp.cfd);
		cut_assert_equal_int(n, c->write(buf, n));
		void* got = NULL;
		pthread_join(th, &got);
		delete[] buf;
		cut_assert_equal_int(0, t->get_errno());
		cut_assert_equal_int(n, static_cast<int>(reinterpret_cast<long>(got)));
	}

	// the read timeout flared applies at startup AND on reload (one rule):
	// a SIGHUP used to turn the k8s build's 30 s into net_read_timeout (600 s)
	void test_effective_read_timeout_is_the_same_rule_at_startup_and_reload()
	{
		// k8s build, not configured: 30 s (whatever the option default says)
		cut_assert_equal_int(30000, connection_tcp::effective_read_timeout_ms(true, false, 600));
		// k8s build, configured explicitly: the configured value (also 600 when asked for)
		cut_assert_equal_int(5000, connection_tcp::effective_read_timeout_ms(true, true, 5));
		cut_assert_equal_int(600000, connection_tcp::effective_read_timeout_ms(true, true, 600));
		// classic build: net_read_timeout (default 600 s, or as configured)
		cut_assert_equal_int(600000, connection_tcp::effective_read_timeout_ms(false, false, 600));
		cut_assert_equal_int(10000, connection_tcp::effective_read_timeout_ms(false, true, 10));
	}

	// accepted connections (clients) keep net_read_timeout in every build: the
	// k8s build's 30 s closed idle clients, and behind a load balancer that
	// forgets the half-closed flow a libmemcached close() then hung for its
	// SO_LINGER
	void test_accepted_connections_use_net_read_timeout_in_every_build()
	{
		cut_assert_equal_int(600000, connection_tcp::effective_accepted_read_timeout_ms(600));
		cut_assert_equal_int(5000, connection_tcp::effective_accepted_read_timeout_ms(5));
		// client-idle-timeout overrides it for accepted connections; 0 = unset
		cut_assert_equal_int(120000, connection_tcp::effective_accepted_read_timeout_ms(600, 120));
		cut_assert_equal_int(600000, connection_tcp::effective_accepted_read_timeout_ms(600, 0));
		// the k8s build's 30 s stays on the connections flared opens
		cut_assert_equal_int(30000, connection_tcp::effective_read_timeout_ms(true, false, 600));

		const int saved_read = connection_tcp::read_timeout;
		const int saved_accepted = connection_tcp::accepted_read_timeout;
		connection_tcp::read_timeout = 30000;
		connection_tcp::accepted_read_timeout = 600000;
		int fds[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, fds));
		struct sockaddr_in in_addr;
		memset(&in_addr, 0, sizeof(in_addr));
		struct sockaddr_un un_addr;
		memset(&un_addr, 0, sizeof(un_addr));
		connection_tcp opened("127.0.0.1", 1);
		connection_tcp accepted_in(fds[0], in_addr);
		connection_tcp accepted_un(fds[1], un_addr);
		connection_tcp::read_timeout = saved_read;
		connection_tcp::accepted_read_timeout = saved_accepted;
		cut_assert_equal_int(30000, opened.get_read_timeout());
		cut_assert_equal_int(600000, accepted_in.get_read_timeout());
		cut_assert_equal_int(600000, accepted_un.get_read_timeout());
	}

	// ---- the client request window (begin_request): W counts from the FIRST
	// BYTE of a request; the idle wait for that byte is not bounded; every
	// later read of the request is. A real socket pair, a paced peer.
	namespace {
		// writes `data` to fd after `delay_ms`, `count` times, `every_ms` apart
		struct paced_writer {
			int fd;
			int delay_ms;
			std::string data;
			int count;
			int every_ms;
			pthread_t th;
			bool started;
			paced_writer(int f, int delay, const std::string& d, int n, int every) :
				fd(f), delay_ms(delay), data(d), count(n), every_ms(every), started(false) {
				signal(SIGPIPE, SIG_IGN);
				started = (pthread_create(&th, NULL, &paced_writer::run, this) == 0);
			}
			static void* run(void* p) {
				paced_writer* w = static_cast<paced_writer*>(p);
				usleep(w->delay_ms * 1000);
				for (int i = 0; i < w->count; i++) {
					if (write(w->fd, w->data.data(), w->data.size()) < 0) break;
					if (i + 1 < w->count) usleep(w->every_ms * 1000);
				}
				return NULL;
			}
			~paced_writer() { if (started) pthread_join(th, NULL); }
		};
		struct client_pair {
			int fds[2];
			connection_tcp* c;
			client_pair() : c(NULL) {
				fds[0] = fds[1] = -1;
				if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) return;
				struct sockaddr_un un_addr;
				memset(&un_addr, 0, sizeof(un_addr));
				c = new connection_tcp(fds[0], un_addr);
				c->set_read_timeout(8000);		// the per-read timeout never decides these tests
			}
			~client_pair() {
				delete c;
				if (fds[1] >= 0) ::close(fds[1]);
			}
		};
	}

	void test_request_window_a_stalled_body_ends_at_w_from_the_first_byte()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(800);
		// the verb line at once, then nothing
		paced_writer w(cp.fds[1], 0, "set k 0 0 10\r\n", 1, 0);
		char* line = NULL;
		const uint64_t t0 = mono_ms();
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cut_assert_operator(cp.c->request_arrival_ms(), >=, t0);
		char* body = NULL;
		cut_assert_equal_int(-1, cp.c->readsize(12, &body));
		const uint64_t took = mono_ms() - t0;
		cut_assert_true(cp.c->request_deadline_expired(), cut_message("errno %d", cp.c->get_errno()));
		cut_assert_operator(took, >=, (uint64_t)700);
		cut_assert_operator(took, <, (uint64_t)2000, cut_message("ended after %llu ms (W 800)", (unsigned long long)took));
		delete[] body;
	}

	void test_request_window_a_trickled_body_that_finishes_after_w_is_refused()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(800);
		// one byte per 200 ms: a 12-byte block would take 2.4 s, each byte well inside the per-read timeout
		paced_writer w(cp.fds[1], 0, "x", 12, 200);
		char* body = NULL;
		const uint64_t t0 = mono_ms();
		cut_assert_equal_int(-1, cp.c->readsize(12, &body));
		const uint64_t took = mono_ms() - t0;
		cut_assert_true(cp.c->request_deadline_expired(), cut_message("errno %d", cp.c->get_errno()));
		cut_assert_operator(took, <, (uint64_t)1800, cut_message("ended after %llu ms (W 800)", (unsigned long long)took));
		delete[] body;
	}

	void test_request_window_does_not_bound_the_idle_wait_for_the_first_byte()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(500);
		// 1.5 s of idle (3 x W) before the request: it is not cut, and W counts from its byte
		paced_writer w(cp.fds[1], 1500, "get a\r\n", 1, 0);
		const uint64_t t0 = mono_ms();
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cut_assert_false(cp.c->request_deadline_expired());
		cut_assert_operator(cp.c->request_arrival_ms(), >=, t0 + 1400);
	}

	void test_request_window_off_keeps_the_per_read_timeout_only()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->set_read_timeout(1000);
		cp.c->begin_request(0);
		paced_writer w(cp.fds[1], 0, "set k 0 0 10\r\n", 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		char* body = NULL;
		cut_assert_equal_int(-1, cp.c->readsize(12, &body));
		cut_assert_equal_int(-1, cp.c->get_errno());		// the per-read timeout, not the window
		cut_assert_false(cp.c->request_deadline_expired());
	}

	void test_request_window_released_after_the_request_leaves_the_next_idle_unbounded()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(400);
		paced_writer w1(cp.fds[1], 0, "get a\r\n", 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cp.c->release_request_deadline();
		// the next request arrives after 1.2 s (3 x W) of idle on the kept-open connection
		cp.c->begin_request(400);
		paced_writer w2(cp.fds[1], 1200, "get b\r\n", 1, 0);
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cut_assert_false(cp.c->request_deadline_expired());
	}

	// ---- pipelined requests: the arrival of a request is the recv that
	// delivered its FIRST byte, also when it was read ahead with the previous
	// request and only consumed after that one was served.
	void test_request_window_pipelined_request_counts_from_its_recv_not_from_the_end_of_the_previous()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		const int W = 800;
		cp.c->begin_request(W);
		// one write carries two requests; request 2's body never comes
		const uint64_t t_first = mono_ms();
		paced_writer w(cp.fds[1], 0, "get a\r\nset k 0 0 10\r\n", 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		// request 1 is served slowly (a held lock / slow dispatch): 600 ms
		usleep(600 * 1000);
		cp.c->release_request_deadline();
		cp.c->begin_request(W);
		line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		const uint64_t arrival = cp.c->request_arrival_ms();
		cut_assert_operator(arrival, <=, t_first + 100, cut_message("arrival %llu ms after the first byte", (unsigned long long)(arrival - t_first)));
		char* body = NULL;
		cut_assert_equal_int(-1, cp.c->readsize(12, &body));
		const uint64_t t_end = mono_ms();
		cut_assert_true(cp.c->request_deadline_expired(), cut_message("errno %d", cp.c->get_errno()));
		// request 2 ends at W from the real first byte, not 600 ms later
		cut_assert_operator(t_end, <=, t_first + W + 20, cut_message("ended %llu ms after the first byte (W %d)", (unsigned long long)(t_end - t_first), W));
		cut_assert_operator(t_end, >=, t_first + W - connection::reply_reserve_ms - 20);
	}

	void test_request_window_second_request_first_byte_in_a_later_recv_keeps_the_later_time()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(500);
		// request 1 in one recv; request 2 only 400 ms later (the reader is busy until 800 ms)
		paced_writer w1(cp.fds[1], 0, "get a\r\n", 1, 0);
		const uint64_t t0 = mono_ms();
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		paced_writer w2(cp.fds[1], 400, "get b\r\n", 1, 0);
		usleep(800 * 1000);
		cp.c->release_request_deadline();
		cp.c->begin_request(500);
		line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cut_assert_false(cp.c->request_deadline_expired());
		cut_assert_operator(cp.c->request_arrival_ms(), >=, t0 + 700);		// not the earlier recv of request 1
	}

	void test_request_window_buffered_second_request_keeps_the_recv_that_delivered_its_first_byte()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->begin_request(5000);
		// recv A: request 1 + the start of request 2; recv B (300 ms later): the rest of request 2
		const uint64_t t0 = mono_ms();
		paced_writer w1(cp.fds[1], 0, "get a\r\nget ", 1, 0);
		paced_writer w2(cp.fds[1], 300, "b\r\n", 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		usleep(600 * 1000);
		cp.c->release_request_deadline();
		cp.c->begin_request(5000);
		line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		const uint64_t arrival = cp.c->request_arrival_ms();
		cut_assert_operator(arrival, <=, t0 + 100);		// recv A, not recv B and not the consume time
	}

	// ---- a request read in several chunks: the arrival is the recv of the
	// chunk holding its first byte (also for the read-ahead remainder of a
	// later chunk), never a later chunk's time
	void test_request_window_multi_chunk_request_counts_from_its_first_chunk()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		const int W = 800;
		cp.c->begin_request(W);
		const uint64_t t0 = mono_ms();
		const std::string head = "set k 0 0 2000\r\n";
		paced_writer w1(cp.fds[1], 0, head + std::string(1000, 'x'), 1, 0);
		paced_writer w2(cp.fds[1], 300, std::string(500, 'y'), 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		const uint64_t arrival = cp.c->request_arrival_ms();
		cut_assert_operator(arrival, <=, t0 + 100, cut_message("arrival %llu ms after the first chunk", (unsigned long long)(arrival - t0)));
		char* body = NULL;
		cut_assert_equal_int(-1, cp.c->readsize(2002, &body));		// the last 502 bytes never come
		const uint64_t t_end = mono_ms();
		cut_assert_true(cp.c->request_deadline_expired(), cut_message("errno %d", cp.c->get_errno()));
		cut_assert_operator(t_end, <=, t0 + W + 20, cut_message("ended %llu ms after the first chunk (W %d)", (unsigned long long)(t_end - t0), W));
	}

	// ---- deterministic chunk shapes (read seam): a stream read may return
	// less than asked, so the aggregation of several ::read calls is injected
	// with exact chunks and receive times. The kernel socket holds the whole
	// byte sequence (poll and FIONREAD see it); the scripted _sys_read hands
	// it out chunk by chunk.
	namespace {
		class scripted_tcp : public connection_tcp {
		public:
			std::vector<std::pair<std::string, uint64_t> > script;
			size_t next;
			uint64_t cur_ms;
			scripted_tcp(int sock, struct sockaddr_un addr) : connection_tcp(sock, addr), next(0), cur_ms(0) { }
			uint64_t deadline_ms() const { return this->_deadline_ms; }
			void chunk(const std::string& data, uint64_t at_ms) { script.push_back(std::make_pair(data, at_ms)); }
		protected:
			virtual ssize_t _sys_read(char* buf, size_t len) {
				if (next >= script.size()) {
					return 0;
				}
				const std::string& d = script[next].first;
				const size_t n = d.size() < len ? d.size() : len;
				memcpy(buf, d.data(), n);
				cur_ms = script[next].second;
				next++;
				return (ssize_t)n;
			}
			virtual uint64_t _recv_clock() { return cur_ms; }
		};
		struct scripted_pair {
			int fds[2];
			scripted_tcp* c;
			scripted_pair() : c(NULL) {
				fds[0] = fds[1] = -1;
				if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) return;
				struct sockaddr_un un_addr;
				memset(&un_addr, 0, sizeof(un_addr));
				c = new scripted_tcp(fds[0], un_addr);
				c->set_read_timeout(8000);
			}
			// the kernel side: all bytes of the scripted chunks, readable at once
			void feed_kernel() {
				std::string all;
				for (size_t i = 0; i < c->script.size(); i++) all += c->script[i].first;
				signal(SIGPIPE, SIG_IGN);
				const ssize_t w = write(fds[1], all.data(), all.size());
				(void)w;
			}
			~scripted_pair() {
				delete c;
				if (fds[1] >= 0) ::close(fds[1]);
			}
		};
		const int sW = 800;
		// request 2 is consumed by the next readline: its arrival and deadline
		void assert_next_request(scripted_tcp* c, uint64_t expect_arrival, const char* expect_line) {
			c->release_request_deadline();
			c->begin_request(sW);
			char* line = NULL;
			const int n = c->readline(&line);
			cut_assert_operator(n, >, 0);
			cut_assert_equal_string(expect_line, line);
			delete[] line;
			const uint64_t expect_deadline = expect_arrival + (uint64_t)(sW - connection::reply_reserve_for(sW));
			cut_assert_true(c->request_arrival_ms() == expect_arrival, cut_message("arrival %llu, expected %llu", (unsigned long long)c->request_arrival_ms(), (unsigned long long)expect_arrival));
			cut_assert_true(c->deadline_ms() == expect_deadline, cut_message("deadline %llu, expected %llu", (unsigned long long)c->deadline_ms(), (unsigned long long)expect_deadline));
		}
	}

	// shape 1: request 2's head ("ge") is in chunk 1, the rest in chunk 2
	void test_chunk_seam_readline_remainder_head_in_first_chunk_takes_first_chunk_time()
	{
		scripted_pair sp;
		cut_assert_not_null(sp.c);
		const uint64_t t1 = mono_ms(), t2 = t1 + 300;
		sp.c->chunk("get a\r\nge", t1);
		sp.c->chunk("t b\r\n", t2);
		sp.feed_kernel();
		sp.c->begin_request(sW);
		char* line = NULL;
		cut_assert_equal_int(6, sp.c->readline(&line));
		cut_assert_equal_string("get a\n", line);
		delete[] line;
		cut_assert_equal_int(2, (int)sp.c->next);
		assert_next_request(sp.c, t1, "get b\n");
	}

	// shape 2: request 2 starts exactly at the chunk boundary
	void test_chunk_seam_readline_remainder_on_chunk_boundary_takes_second_chunk_time()
	{
		scripted_pair sp;
		cut_assert_not_null(sp.c);
		const uint64_t t1 = mono_ms(), t2 = t1 + 300;
		sp.c->chunk("get a\r\n", t1);
		sp.c->chunk("get b\r\n", t2);
		sp.feed_kernel();
		sp.c->begin_request(sW);
		char* line = NULL;
		cut_assert_equal_int(6, sp.c->readline(&line));
		cut_assert_equal_string("get a\n", line);
		delete[] line;
		cut_assert_equal_int(2, (int)sp.c->next);
		assert_next_request(sp.c, t2, "get b\n");
	}

	// shape 1 for readsize(expect_len): the block, then request 2's head in the same chunk
	void test_chunk_seam_readsize_remainder_head_in_first_chunk_takes_first_chunk_time()
	{
		scripted_pair sp;
		cut_assert_not_null(sp.c);
		const uint64_t t1 = mono_ms(), t2 = t1 + 300;
		sp.c->chunk("abcdege", t1);
		sp.c->chunk("t b\r\n", t2);
		sp.feed_kernel();
		sp.c->begin_request(sW);
		char* body = NULL;
		cut_assert_equal_int(5, sp.c->readsize(5, &body));
		cut_assert_equal_int(0, memcmp("abcde", body, 5));
		delete[] body;
		cut_assert_equal_int(2, (int)sp.c->next);
		assert_next_request(sp.c, t1, "get b\n");
	}

	// shape 2 for readsize(expect_len): the block ends exactly at the chunk boundary
	void test_chunk_seam_readsize_remainder_on_chunk_boundary_takes_second_chunk_time()
	{
		scripted_pair sp;
		cut_assert_not_null(sp.c);
		const uint64_t t1 = mono_ms(), t2 = t1 + 300;
		sp.c->chunk("abcde", t1);
		sp.c->chunk("get b\r\n", t2);
		sp.feed_kernel();
		sp.c->begin_request(sW);
		char* body = NULL;
		cut_assert_equal_int(5, sp.c->readsize(5, &body));
		cut_assert_equal_int(0, memcmp("abcde", body, 5));
		delete[] body;
		cut_assert_equal_int(2, (int)sp.c->next);
		assert_next_request(sp.c, t2, "get b\n");
	}

	// the same two shapes through read(expect_len) itself
	void test_chunk_seam_read_expect_len_split_shapes()
	{
		{
			scripted_pair sp;
			cut_assert_not_null(sp.c);
			const uint64_t t1 = mono_ms(), t2 = t1 + 300;
			sp.c->chunk("abcdege", t1);
			sp.c->chunk("t b\r\n", t2);
			sp.feed_kernel();
			sp.c->begin_request(sW);
			char* p = NULL;
			bool actual = false;
			cut_assert_equal_int(5, sp.c->read(&p, 5, false, actual));
			cut_assert_true(actual);
			delete[] p;
			assert_next_request(sp.c, t1, "get b\n");
		}
		{
			scripted_pair sp;
			cut_assert_not_null(sp.c);
			const uint64_t t1 = mono_ms(), t2 = t1 + 300;
			sp.c->chunk("abcde", t1);
			sp.c->chunk("get b\r\n", t2);
			sp.feed_kernel();
			sp.c->begin_request(sW);
			char* p = NULL;
			bool actual = false;
			cut_assert_equal_int(5, sp.c->read(&p, 5, false, actual));
			cut_assert_true(actual);
			delete[] p;
			assert_next_request(sp.c, t2, "get b\n");
		}
	}

	// push_back of a consumed request: the first chunk of the last socket read
	// is never later than its real receive time
	void test_chunk_seam_push_back_takes_the_first_chunk_time()
	{
		scripted_pair sp;
		cut_assert_not_null(sp.c);
		const uint64_t t1 = mono_ms(), t2 = t1 + 300;
		sp.c->chunk("get ", t1);
		sp.c->chunk("a\r\n", t2);
		sp.feed_kernel();
		sp.c->begin_request(sW);
		char* line = NULL;
		cut_assert_equal_int(6, sp.c->readline(&line));
		cut_assert_equal_string("get a\n", line);
		sp.c->push_back(line, 6);
		delete[] line;
		assert_next_request(sp.c, t1, "get a\n");
	}

	void test_request_window_off_pipelined_request_is_unchanged()
	{
		client_pair cp;
		cut_assert_not_null(cp.c);
		cp.c->set_read_timeout(700);
		cp.c->begin_request(0);
		paced_writer w(cp.fds[1], 0, "get a\r\nset k 0 0 10\r\n", 1, 0);
		char* line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		cp.c->release_request_deadline();
		cp.c->begin_request(0);
		line = NULL;
		{ const int n = cp.c->readline(&line); cut_assert_operator(n, >, 0); }
		delete[] line;
		char* body = NULL;
		cut_assert_equal_int(-1, cp.c->readsize(12, &body));
		cut_assert_equal_int(-1, cp.c->get_errno());		// the per-read timeout, no window
		cut_assert_false(cp.c->request_deadline_expired());
	}

	// {{{ shutdown_both() from another thread against the owner's close(), on real sockets: the owner closes its socket by
	// itself on an I/O error, so the number another thread reads may already belong to an unrelated socket
	bool shut_down(int fd) {
		struct pollfd p = { fd, POLLRDHUP, 0 };
		return poll(&p, 1, 0) > 0 && (p.revents & (POLLRDHUP | POLLHUP)) != 0;
	}

	// an unrelated socket pair whose first end is given the number `fd` (just freed)
	bool take_number(int fd, int& peer) {
		int sv[2];
		if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
			return false;
		}
		if (sv[1] == fd) {
			peer = sv[0];
			return true;
		}
		if (sv[0] != fd) {
			if (dup2(sv[0], fd) != fd) {
				return false;
			}
			::close(sv[0]);
		}
		peer = sv[1];
		return true;
	}

	void* call_shutdown_both(void* p) {
		static_cast<connection_tcp*>(p)->shutdown_both();
		return NULL;
	}

	// close() of the owner: once the kernel has released the number, an unrelated socket takes it and another thread calls
	// shutdown_both() before close() goes on
	class reused_at_close_conn : public connection_tcp {
	public:
		int number, peer;
		bool hit;
		reused_at_close_conn(int sock, const struct sockaddr_un& a): connection_tcp(sock, a), number(-1), peer(-1), hit(false) { }
	protected:
		virtual int _sys_close(int fd) {
			const int r = connection_tcp::_sys_close(fd);
			pthread_t t;
			if (take_number(fd, this->peer) && pthread_create(&t, NULL, &call_shutdown_both, this) == 0) {
				this->number = fd;
				pthread_join(t, NULL);
				this->hit = shut_down(this->peer);
			}
			return r;
		}
	};

	void test_shutdown_both_during_the_owners_close_spares_the_socket_that_took_the_number()
	{
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		reused_at_close_conn c(sv[0], addr);
		c.set_read_timeout(3000);
		::close(sv[1]);
		char* line = NULL;
		cut_assert_operator(c.readline(&line), <, 0);		// end of stream: the connection closes itself
		cut_assert_equal_int(sv[0], c.number);
		const bool hit = c.hit;
		::close(c.number);
		::close(c.peer);
		cut_assert_false(hit, cut_message("shutdown_both() shut down the unrelated socket that had taken the number"));
	}

	// shutdown_both() is held between reading the number and using it while the owner calls close()
	class closed_during_shutdown_conn : public connection_tcp {
	public:
		pthread_t closer;
		int close_done;
		bool started, released;
		closed_during_shutdown_conn(int sock, const struct sockaddr_un& a): connection_tcp(sock, a), closer(), close_done(0), started(false), released(false) { }
		static void* run_close(void* p) {
			closed_during_shutdown_conn* c = static_cast<closed_during_shutdown_conn*>(p);
			c->close();
			__atomic_store_n(&c->close_done, 1, __ATOMIC_SEQ_CST);
			return NULL;
		}
	protected:
		virtual int _sys_shutdown(int fd) {
			this->started = pthread_create(&this->closer, NULL, &closed_during_shutdown_conn::run_close, this) == 0;
			for (int i = 0; i < 300 && !__atomic_load_n(&this->close_done, __ATOMIC_SEQ_CST); i++) {
				usleep(1000);
			}
			this->released = fcntl(fd, F_GETFD) < 0;		// the number is free: any new socket may get it
			return connection_tcp::_sys_shutdown(fd);
		}
	};

	void test_the_number_is_not_released_while_shutdown_both_is_using_it()
	{
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		closed_during_shutdown_conn c(sv[0], addr);
		c.shutdown_both();
		cut_assert_true(c.started);
		pthread_join(c.closer, NULL);
		cut_assert_true(shut_down(sv[1]));
		::close(sv[1]);
		cut_assert_false(c.is_available());
		cut_assert_false(c.released, cut_message("close() released the number while shutdown_both() held it"));
	}
	// }}}

	// {{{ peek_closed() from another thread against the owner's close(): the owner calls close() after peek_closed() has
	// read the number and before it uses it; if the number is released, an unrelated live socket takes it
	class closed_during_peek_conn : public connection_tcp {
	public:
		pthread_t closer;
		int close_done, number, peer;
		bool started, released;
		closed_during_peek_conn(int sock, const struct sockaddr_un& a): connection_tcp(sock, a), closer(), close_done(0), number(-1), peer(-1), started(false), released(false) { }
		static void* run_close(void* p) {
			closed_during_peek_conn* c = static_cast<closed_during_peek_conn*>(p);
			c->close();
			__atomic_store_n(&c->close_done, 1, __ATOMIC_SEQ_CST);
			return NULL;
		}
	protected:
		virtual ssize_t _sys_peek(int fd) {
			this->started = pthread_create(&this->closer, NULL, &closed_during_peek_conn::run_close, this) == 0;
			for (int i = 0; i < 300 && !__atomic_load_n(&this->close_done, __ATOMIC_SEQ_CST); i++) {
				usleep(1000);
			}
			this->released = fcntl(fd, F_GETFD) < 0;
			if (this->released && take_number(fd, this->peer)) {
				this->number = fd;
			}
			return connection_tcp::_sys_peek(fd);
		}
	};

	void test_peek_closed_looks_at_its_own_socket_while_the_owner_closes_it()
	{
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un addr;
		memset(&addr, 0, sizeof(addr));
		addr.sun_family = AF_UNIX;
		closed_during_peek_conn c(sv[0], addr);
		::close(sv[1]);		// the peer is gone: the only right answer is "closed"
		const bool closed = c.peek_closed();
		cut_assert_true(c.started);
		pthread_join(c.closer, NULL);
		const bool released = c.released;
		if (c.number >= 0) {
			::close(c.number);
			::close(c.peer);
		}
		cut_assert_true(closed, cut_message("peek_closed() looked at the unrelated socket that had taken the number"));
		cut_assert_false(released, cut_message("close() released the number while peek_closed() held it"));
		cut_assert_false(c.is_available());
		cut_assert_true(c.peek_closed());
	}
	// }}}

	void teardown()
	{
		delete stats_object;
		delete server_object;
	}
}
// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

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
 * test_handler_proxy.cc
 *
 *	@author Masanori Yoshimoto <masanori.yoshimoto@gree.net>
 *
 */

#include "app.h"
#include "stats.h"
#include "handler_proxy.h"
#include "mock_cluster.h"
#include "connection_iostream.h"

#include "queue_proxy_read.h"
#include "queue_proxy_write.h"
#include "server.h"
#include "op_get.h"

#include <boost/ref.hpp>
#include <sys/socket.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <pthread.h>
#include <errno.h>
#include <cppcutter.h>

#include "logger.h"

using namespace std;
using namespace gree::flare;

namespace test_handler_proxy {
	static const int wait_retry_num = 10;

	// Let the kernel reserve a port instead of guessing one and ignoring
	// bind failure. Keep the listener open until the handler connects.
	struct test_server : server {
		int bound_port() {
			struct sockaddr_in addr;
			socklen_t size = sizeof(addr);
			if (_listen_socket_index == 0 ||
				getsockname(_listen_socket[0], reinterpret_cast<struct sockaddr*>(&addr), &size) != 0) return -1;
			return ntohs(addr.sin_port);
		}
	};

	void sa_usr1_handler(int sig) {
		// just ignore
	}

	int							port;
	mock_cluster*		cl;
	AtomicCounter*		thread_idx;
	thread_pool*		tp;
	server*					s;
	vector<shared_connection_tcp>		cs;
	struct sigaction	prev_sigusr1_action;

	void setup() {
		struct sigaction sa;
		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = sa_usr1_handler;
		if (sigaction(SIGUSR1, &sa, &prev_sigusr1_action) < 0) {
			log_err("sigaction for %d failed: %s (%d)", SIGUSR1, util::strerror(errno), errno);
			return;
		}
#if __APPLE__
		signal(SIGPIPE, SIG_IGN);
#endif

		stats_object = new stats();
		stats_object->update_timestamp();

		test_server* listener = new test_server();
		s = listener;
		cut_assert_equal_int(0, s->listen(0));
		port = listener->bound_port();
		cut_assert_true(port > 0);

		cl = new mock_cluster("localhost", port);
		thread_idx = new AtomicCounter(1);
		tp = new thread_pool(5, 128, thread_idx);
	}

	void teardown() {
		for (int i = 0; i < cs.size(); i++) {
			cs[i]->close();
		}
		cs.clear();
		if (s) {
			s->close();
		}
		tp->shutdown();
		delete s;
		delete tp;
		delete thread_idx;
		delete cl;
		delete stats_object;

		if (sigaction(SIGUSR1, &prev_sigusr1_action, NULL) < 0) {
			log_err("sigaction for %d failed: %s (%d)", SIGUSR1, util::strerror(errno), errno);
			return;
		}
	}

	storage::entry get_entry(string input, storage::parse_type type, string value = "") {
		storage::entry e;
		e.parse(input.c_str(), type);
		if (e.size > 0 && value.length() > 0) {
			shared_byte data(new uint8_t[e.size]);
			memcpy(data.get(), value.c_str(), e.size);
			e.data = data;
		}
		return e;
	}

	shared_queue_proxy_write get_proxy_queue_write() {
		vector<string> proxy;
		storage::entry e = get_entry(" key 0 0 5 3", storage::parse_type_set, "VALUE");
		shared_queue_proxy_write q(new queue_proxy_write(
				NULL, NULL, proxy, e, "set"));
		return q;
	}

	shared_queue_proxy_read get_proxy_queue_read() {
		vector<string> proxy;
		storage::entry e = get_entry(" key", storage::parse_type_get);
		shared_queue_proxy_read q(new queue_proxy_read(
				NULL, NULL, proxy, e, NULL, "get"));
		return q;
	}

	shared_thread start_handler_proxy(int thread_type) {
		shared_thread t = tp->get(thread_type);
		handler_proxy* h = new handler_proxy(t, cl, "localhost", port);
		t->trigger(h, true, false);
		return t;
	}

	void proxy_request(shared_thread t, shared_thread_queue q, string response) {
		int retry = 0;
		q->sync_ref();
		t->enqueue(q);
		while (cs.size() == 0 && retry < wait_retry_num) {
			cs = s->wait();
			if (cs.size() > 0) {
				break;
			}
			// server->wait() might fail by system call interruption
			// when it is called immediately after server->listen()
			usleep(100 * 1000); // 100 msecs
			retry++;
		}
		if (retry == wait_retry_num) {
			// server failed to establish connection in 1 seconds due to a critical reason
			// so abort test case
			cut_fail("failed to wait for connection establishment");
		}
		if (response.length() > 0) {
			cs[0]->writeline(response.c_str());
		}
		q->sync();
	}

	void proxy_request_to_down_node(shared_thread t, shared_thread_queue q) {
		q->sync_ref();
		t->enqueue(q);
		q->sync();  // this will return by failure of connection_tcp->open() at handler_proxy
	}

	void test_proxy_write_to_master() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");

		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(op::result_stored, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	// the SENDER closes a forwarding connection it has not used for
	// proxy_idle_close_sec (the receiver keeps idle connections for its client
	// idle timeout, 600 s): the receiver sees EOF, and the next forward opens
	// a new connection and succeeds
	void test_idle_forwarding_connection_is_closed_by_the_sender_and_reopened() {
		const int saved = handler_proxy::proxy_idle_close_sec;
		handler_proxy::proxy_idle_close_sec = 1;
		cluster::node n = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q1 = get_proxy_queue_write();
		proxy_request(t, q1, "STORED");
		const bool ok1 = q1->is_success();

		// the receiver's end of the first connection reads EOF once the
		// sender has closed it (within a few seconds, not 600). The forwarded
		// request was never read here, so read it off first: EOF comes after it
		bool eof = false;
		for (int r = 0; r < 50 && !eof && cs.size() > 0; r++) {
			char b[1024];
			const int x = ::recv(cs[0]->get_sock(), b, sizeof(b), MSG_DONTWAIT);
			if (x == 0) {
				eof = true;
			} else if (x < 0) {
				usleep(100 * 1000);
			}
		}

		shared_queue_proxy_write q2 = get_proxy_queue_write();
		q2->sync_ref();
		shared_thread_queue tq2 = q2;
		t->enqueue(tq2);
		vector<shared_connection_tcp> cs2;
		for (int r = 0; r < 50 && cs2.size() == 0; r++) {
			cs2 = s->wait();
			if (cs2.size() == 0) usleep(100 * 1000);
		}
		if (cs2.size() > 0) {
			cs2[0]->writeline("STORED");
		}
		q2->sync();
		const bool ok2 = q2->is_success();
		for (size_t k = 0; k < cs2.size(); k++) {
			cs.push_back(cs2[k]);
		}
		handler_proxy::proxy_idle_close_sec = saved;

		cut_assert_true(ok1, cut_message("the first forward did not succeed"));
		cut_assert_true(eof, cut_message("the sender did not close its idle forwarding connection"));
		cut_assert_true(cs2.size() > 0, cut_message("the next forward did not open a new connection"));
		cut_assert_true(ok2, cut_message("the forward on the reopened connection did not succeed"));
	}

	void test_proxy_write_to_slave() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");

		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(op::result_stored, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_write_to_proxy() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, ""); // proxy request should be skip so no response

		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int(op::result_none, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}


	// ---- a client write forwarded to the master (pre) and a master's change
	// sent to a replica (post): the wire mark, and the check before each send
	// (T9, full matrix 50575272362: a forward queued behind a broken
	// connection was sent after the map had made its destination a replica;
	// the destination took it for the new master's own change) ----

	static const char* const all_idents[] = { "set", "add", "replace", "cas", "append", "prepend", "incr", "decr", "delete", "touch", "gat", NULL };
	static const char* const non_idempotent_idents[] = { "add", "replace", "cas", "append", "prepend", "incr", "decr", NULL };
	static const char* const sender_key = "me:1";

	// a queue as the writer builds it: its cluster, this node's key last on the
	// proxy list, pre (client write to the master) or post (to a replica)
	shared_queue_proxy_write fwd_queue(const string& ident, bool post) {
		vector<string> proxy;
		proxy.push_back(sender_key);
		storage::entry e = get_entry(" key 0 0 5 3", storage::parse_type_set, "VALUE");
		shared_queue_proxy_write q(new queue_proxy_write(cl, NULL, proxy, e, ident));
		q->set_post_proxy(post);
		q->freeze_forward_kind();
		return q;
	}

	// the destination is `dest_is_master` for the key's partition in the map in force
	void fwd_map(cluster::role dest_role, bool dest_is_master, cluster::node* dest) {
		*dest = cl->set_node("localhost", port, dest_role, cluster::state_active, 0, 100);
		cluster::node other = cl->set_node("other", 12121, dest_is_master ? cluster::role_slave : cluster::role_master, cluster::state_active, 0, 100);
		if (dest_is_master) {
			cl->set_partition(0, *dest, &other, 1);
		} else {
			cl->set_partition(0, other, dest, 1);
		}
	}

	// the first line of what the destination has been sent so far
	string fwd_first_line(shared_connection_tcp c) {
		char* p = NULL;
		if (c->readline(&p) < 0) {
			return "";
		}
		string r(p);
		delete[] p;
		return r;
	}

	// bytes the destination was sent, without waiting for any
	bool fwd_anything_received() {
		usleep(300 * 1000);
		vector<shared_connection_tcp> more = s->wait();
		for (size_t k = 0; k < more.size(); k++) {
			cs.push_back(more[k]);
		}
		for (size_t k = 0; k < cs.size(); k++) {
			char b[64];
			if (::recv(cs[k]->get_sock(), b, sizeof(b), MSG_DONTWAIT | MSG_PEEK) > 0) {
				return true;
			}
		}
		return false;
	}

	shared_connection_tcp fwd_accept() {
		for (int r = 0; r < 100; r++) {
			vector<shared_connection_tcp> more = s->wait();
			for (size_t k = 0; k < more.size(); k++) {
				cs.push_back(more[k]);
			}
			if (more.size() > 0) {
				return more[0];
			}
			usleep(100 * 1000);
		}
		cut_fail("no connection arrived");
		return shared_connection_tcp();
	}

	// an answer the op sent for `ident` parses
	string fwd_answer(const string& ident, bool post) {
		if (ident == "delete" || ident == "touch" || ident == "gat") {
			return "NOT_FOUND";
		}
		if (!post && (ident == "incr" || ident == "decr")) {
			return "5";
		}
		return "STORED";
	}

	// the forwarding thread is done with the item within 20 s (a send that should not
	// have been made, or an answer that never comes, fails the test instead of hanging it)
	void fwd_wait(shared_queue_proxy_write q) {
		cut_assert_true(q->sync_until(op::monotonic_now_ms() + 20000), cut_message("the forward was not finished within 20 s"));
	}

	struct probe_queue : public queue_proxy_write {
		probe_queue(cluster* c, vector<string> proxy, storage::entry e, const string& ident):
				queue_proxy_write(c, NULL, proxy, e, ident) { }
		op_proxy_write* make(const string& ident, shared_connection c) { return this->_get_op(ident, c); }
	};

	// the line each op sends carries the mark of its queue, whatever the op: the
	// first token of the proxy list, naming the sender (the last node on the list)
	void test_every_forward_is_marked_pre_or_post_on_the_wire() {
		for (int post = 0; post < 2; post++) {
			for (int i = 0; all_idents[i] != NULL; i++) {
				const string ident = all_idents[i];
				vector<string> proxy;
				proxy.push_back("a:1");
				proxy.push_back(sender_key);
				storage::entry e = get_entry(" key 0 0 5 3", storage::parse_type_set, "VALUE");
				probe_queue q(NULL, proxy, e, ident);
				q.set_post_proxy(post == 1);
				q.freeze_forward_kind();
				cut_assert_equal_int(post == 1 ? (int)op::forward_post : (int)op::forward_pre, q.get_forward_kind(), cut_message("%s", ident.c_str()));
				shared_connection c(new connection_sstream(std::string()));
				op_proxy_write* p = q.make(ident, c);
				cut_assert_not_null(p);
				p->set_proxy(proxy);
				p->set_forward_kind(q.get_forward_kind());
				p->run_client(e);		// the (empty) answer does not parse: only what was sent matters
				const string sent = static_cast<const connection_sstream&>(*c).get_output();
				const string want = string(post == 1 ? "<~post@" : "<~pre@") + sender_key + ",a:1," + sender_key + ">";
				cut_assert_equal_int(0, (int)sent.compare(0, want.size(), want), cut_message("%s %s: sent [%s]", post ? "post" : "pre", ident.c_str(), sent.c_str()));
				delete p;
			}
		}
	}

	// a forward is marked once, when it is queued: a later change of the item's
	// post flag does not change what is sent
	void test_the_kind_is_fixed_when_the_forward_is_queued() {
		shared_queue_proxy_write q = fwd_queue("set", false);
		cut_assert_equal_int((int)op::forward_pre, q->get_forward_kind());
		q->set_post_proxy(true);
		q->freeze_forward_kind();
		cut_assert_equal_int((int)op::forward_pre, q->get_forward_kind());
		shared_queue_proxy_write r = fwd_queue("set", true);
		cut_assert_equal_int((int)op::forward_post, r->get_forward_kind());
	}

	// The T9 order, every command: the write was queued when the destination was
	// the master; by the time the forwarding thread sends, the map makes it a
	// replica. Never sent (no byte), skipped, so the sender routes it again by the map.
	void test_pre_forward_to_a_node_that_is_no_longer_the_master_is_not_sent_for_every_command() {
		for (int i = 0; all_idents[i] != NULL; i++) {
			cs.clear();
			cluster::node dest;
			fwd_map(cluster::role_slave, false, &dest);
			shared_thread t = start_handler_proxy(dest.node_thread_type);
			shared_queue_proxy_write q = fwd_queue(all_idents[i], false);
			q->sync_ref();
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq), cut_message("%s", all_idents[i]));
			fwd_wait(q);
			cut_assert_equal_boolean(true, q->is_skipped(), cut_message("%s", all_idents[i]));
			cut_assert_equal_boolean(false, q->is_success(), cut_message("%s", all_idents[i]));
			cut_assert_equal_boolean(false, q->maybe_sent(), cut_message("%s", all_idents[i]));
			cut_assert_equal_boolean(false, fwd_anything_received(), cut_message("%s was sent to a node that is not the master", all_idents[i]));
		}
	}

	// The map names no master for the key's partition to compare with: an empty
	// map, or a map without an entry for the key's partition. Nobody is known to be
	// the master, so not one byte is sent (an rc81 receiver would apply a pre as a
	// replica's copy). Never sent: skipped, the sender routes it again.
	void test_pre_forward_is_not_sent_when_the_partition_is_not_resolved_for_every_command() {
		for (int mode = 0; mode < 2; mode++) {
			for (int i = 0; all_idents[i] != NULL; i++) {
				cs.clear();
				cluster::node dest = cl->set_node("localhost", port, cluster::role_master, cluster::state_active, 0, 100);
				if (mode == 1) {
					// one partition, numbered 1: the key's partition (0) has no entry
					cluster::node other = cl->set_node("other", 12121, cluster::role_slave, cluster::state_active, 0, 100);
					cl->set_partition(1, dest, &other, 1);
				}
				shared_thread t = start_handler_proxy(dest.node_thread_type);
				shared_queue_proxy_write q = fwd_queue(all_idents[i], false);
				q->sync_ref();
				shared_thread_queue tq = q;
				cut_assert_equal_int(0, t->enqueue(tq), cut_message("%s", all_idents[i]));
				q->sync();
				cut_assert_equal_boolean(true, q->is_skipped(), cut_message("mode %d %s", mode, all_idents[i]));
				cut_assert_equal_boolean(false, q->is_success(), cut_message("mode %d %s", mode, all_idents[i]));
				cut_assert_equal_boolean(false, q->maybe_sent(), cut_message("mode %d %s", mode, all_idents[i]));
				cut_assert_equal_boolean(false, fwd_anything_received(), cut_message("mode %d: %s was sent with the partition not resolved", mode, all_idents[i]));
			}
		}
	}

	// the item of a post is shared by the threads of every replica: a post's send
	// never writes _maybe_sent (a pre's does, it has one destination)
	void test_a_post_forward_does_not_set_maybe_sent() {
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_slave, false, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", true);
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		fwd_first_line(c);
		c->writeline("STORED");
		q->sync();
		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_boolean(false, q->maybe_sent());
	}

	// ---- proxy_pre_in_flight / proxy_pre_unanswered_age_ms (stats.h) ----
	// The tests label the destination themselves (the counters are keyed by
	// the label the writer queued the forward under) so that they do not see
	// one another's counts or the last-unanswered time.
	uint64_t pre_in_flight_of(const string& label) {
		stats::pre_snapshot m = stats_object->get_pre_snapshot();
		return m.in_flight.count(label) ? m.in_flight[label] : 0;
	}
	uint64_t pre_unanswered_of(const string& label) {
		stats::pre_snapshot m = stats_object->get_pre_snapshot();
		return m.unanswered.count(label) ? m.unanswered[label] : 0;
	}
	bool pre_unanswered_age_of(const string& label, uint64_t* age) {
		stats::pre_snapshot m = stats_object->get_pre_snapshot();
		if (!m.age_ms.count(label)) {
			return false;
		}
		*age = m.age_ms[label];
		return true;
	}

	// queued -> 1; answered -> back to 0; an answer leaves no unanswered time
	void test_pre_in_flight_counts_from_enqueue_to_the_answer() {
		const string label = "pre-count-answered:1";
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_master, true, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", false);
		q->track_pre_in_flight(label);
		cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		fwd_first_line(c);
		// sent, not answered yet: still counted
		cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		c->writeline("STORED");
		fwd_wait(q);
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		uint64_t age = 0;
		cut_assert_equal_boolean(false, pre_unanswered_age_of(label, &age));
	}

	// never sent (skipped): 0, and nothing unanswered
	void test_pre_in_flight_returns_to_zero_when_skipped_without_a_send() {
		const string label = "pre-count-skipped:1";
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_slave, false, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", false);
		q->track_pre_in_flight(label);
		cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		fwd_wait(q);
		cut_assert_equal_boolean(true, q->is_skipped());
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		uint64_t age = 0;
		cut_assert_equal_boolean(false, pre_unanswered_age_of(label, &age));
	}

	// sent, then the connection broke with no answer (not sent again): leaves
	// in_flight, and the last-unanswered time is set (and grows)
	void test_pre_in_flight_leaves_and_unanswered_is_stamped_when_the_connection_breaks_after_a_send() {
		const string label = "pre-count-broken:1";
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_master, true, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("add", false);		// not idempotent: not sent again
		q->track_pre_in_flight(label);
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		fwd_first_line(c);
		cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		c->close();
		fwd_wait(q);
		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_boolean(true, q->maybe_sent());
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		cut_assert_equal_int(1, (int)pre_unanswered_of(label));
		uint64_t age0 = 0;
		cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age0));
		usleep(60 * 1000);
		uint64_t age1 = 0;
		cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age1));
		cut_assert_operator(age1, >=, age0 + 50);
	}

	// EVERY attempt counts: the first attempt of an idempotent write is sent and
	// the connection breaks with no answer, the second is answered. The item
	// ends answered, but the first attempt may still reach the destination: one
	// unanswered attempt is recorded (and the count is out of in_flight)
	void test_an_unanswered_first_attempt_is_recorded_though_the_retry_is_answered() {
		const string label = "pre-count-retry:1";
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_master, true, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", false);
		q->track_pre_in_flight(label);
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		fwd_first_line(c);
		c->close();
		// the sender dials again: the second attempt is answered
		shared_connection_tcp c2 = fwd_accept();
		fwd_first_line(c2);
		c2->writeline("STORED");
		fwd_wait(q);
		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		cut_assert_equal_int(1, (int)pre_unanswered_of(label));
		uint64_t age = 0;
		cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age));
	}

	// a client's noreply is not passed on: an older release does not answer a
	// noreply request, so the answer could never be told from a lost forward.
	// The line carries no noreply, the answer is read, and the item keeps the
	// client's option (a skipped one is routed again as a noreply write)
	void test_a_noreply_pre_forward_is_sent_without_noreply_and_its_answer_is_read() {
		const string label = "pre-count-noreply:1";
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_master, true, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", false);
		q->get_entry().option |= storage::option_noreply;
		q->track_pre_in_flight(label);
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		const string line = fwd_first_line(c);
		cut_assert_equal_int(0, (int)(line.find("noreply") != string::npos), cut_message("sent [%s]", line.c_str()));
		cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		c->writeline("STORED");
		fwd_wait(q);
		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		cut_assert_equal_int(0, (int)pre_unanswered_of(label));
		cut_assert_equal_boolean(true, (q->get_entry().option & storage::option_noreply) != 0);
	}

	// an item destroyed without its thread ever settling it: not sent = no trace
	void test_pre_in_flight_of_a_destroyed_item_is_released() {
		const string label = "pre-count-destroyed:1";
		{
			shared_queue_proxy_write q = fwd_queue("set", false);
			q->track_pre_in_flight(label);
			cut_assert_equal_int(1, (int)pre_in_flight_of(label));
		}
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		uint64_t age = 0;
		cut_assert_equal_boolean(false, pre_unanswered_age_of(label, &age));
	}

	// attempts finish in any order: A is sent, B is sent later, B ends unanswered
	// first and A ends unanswered after it (settle, mark in both orders). The age
	// stays that of the LATEST send: an older attempt finishing late must not move
	// the time back (it would read a retired old master's process as newer than B)
	void test_the_last_unanswered_send_time_is_the_latest_whatever_the_completion_order() {
		const uint64_t now = stats::monotonic_ms();
		const uint64_t send_a = now - 40000;
		const uint64_t send_b = now - 100;
		{
			const string label = "pre-order-settle:1";
			stats_object->pre_in_flight_add(label);
			stats_object->pre_in_flight_add(label);
			stats_object->pre_in_flight_settle(label, true, send_b);
			stats_object->pre_in_flight_settle(label, true, send_a);
			cut_assert_equal_int(2, (int)pre_unanswered_of(label));
			uint64_t age = 0;
			cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age));
			cut_assert_operator(age, <, (uint64_t)20000, cut_message("age %llu: the older attempt moved the time back", (unsigned long long)age));
		}
		{
			const string label = "pre-order-mark:1";
			stats_object->pre_unanswered_mark(label, send_b);
			stats_object->pre_unanswered_mark(label, send_a);
			uint64_t age = 0;
			cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age));
			cut_assert_operator(age, <, (uint64_t)20000, cut_message("age %llu: the older attempt moved the time back", (unsigned long long)age));
		}
		{
			// the natural order still advances the time
			const string label = "pre-order-forward:1";
			stats_object->pre_unanswered_mark(label, send_a);
			stats_object->pre_unanswered_mark(label, send_b);
			uint64_t age = 0;
			cut_assert_equal_boolean(true, pre_unanswered_age_of(label, &age));
			cut_assert_operator(age, <, (uint64_t)20000);
		}
	}

	// the map version of a pre snapshot is the one read BEFORE the counts: a
	// version that advances (V1 applied) while the snapshot is being taken, with a
	// pre forward counted under the old map in between, is reported as the old
	// version, never as one newer than the counts
	struct straddle_reader {
		string label;
		uint64_t version;
		uint64_t operator()() {
			const uint64_t before = this->version;
			// the map moves on and a forward routed by the OLD map is counted, both
			// after the version was read and before the counts are
			this->version = before + 1;
			stats_object->pre_in_flight_add(this->label);
			return before;
		}
	};
	void test_a_pre_snapshot_reports_the_map_version_read_before_its_counts() {
		straddle_reader rd;
		rd.label = "pre-straddle:1";
		rd.version = 8;
		stats::pre_snapshot m = stats_object->get_pre_snapshot_after(boost::ref(rd));
		cut_assert_equal_int(8, (int)m.map_version);
		cut_assert_equal_int(9, (int)rd.version);
		cut_assert_equal_int(1, (int)(m.in_flight.count(rd.label) ? m.in_flight[rd.label] : 0));
		stats_object->pre_in_flight_settle(rd.label, false, 0);
		cut_assert_equal_int(0, (int)pre_in_flight_of(rd.label));
	}

	// a post (to a replica) is not counted as a pre
	void test_a_post_forward_is_not_counted_in_pre_in_flight() {
		const string label = "pre-count-post:1";
		shared_queue_proxy_write q = fwd_queue("set", true);
		q->track_pre_in_flight(label);
		cut_assert_equal_int(0, (int)pre_in_flight_of(label));
		cut_assert_equal_boolean(false, q->pre_tracked());
	}

	// the same forward to the node the map names the master is sent, marked pre
	void test_pre_forward_to_the_master_is_sent_marked_pre_for_every_command() {
		for (int i = 0; all_idents[i] != NULL; i++) {
			cs.clear();
			cluster::node dest;
			fwd_map(cluster::role_master, true, &dest);
			shared_thread t = start_handler_proxy(dest.node_thread_type);
			shared_queue_proxy_write q = fwd_queue(all_idents[i], false);
			q->sync_ref();
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq));
			shared_connection_tcp c = fwd_accept();
			const string line = fwd_first_line(c);
			c->writeline(fwd_answer(all_idents[i], false).c_str());
			fwd_wait(q);
			cut_assert_equal_boolean(false, q->is_skipped(), cut_message("%s", all_idents[i]));
			const string want = string("<~pre@") + sender_key + "," + sender_key + ">" + all_idents[i];
			cut_assert_equal_int(0, (int)line.compare(0, want.size(), want), cut_message("pre %s: sent [%s]", all_idents[i], line.c_str()));
		}
	}

	// a replica's forward (post) is never held back by the destination's role in the
	// map: a replica is exactly what it is sent to. Marked post.
	void test_post_forward_to_a_replica_is_sent_marked_post_for_every_command() {
		for (int i = 0; all_idents[i] != NULL; i++) {
			cs.clear();
			cluster::node dest;
			fwd_map(cluster::role_slave, false, &dest);
			shared_thread t = start_handler_proxy(dest.node_thread_type);
			shared_queue_proxy_write q = fwd_queue(all_idents[i], true);
			q->sync_ref();
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq));
			shared_connection_tcp c = fwd_accept();
			const string line = fwd_first_line(c);
			c->writeline(fwd_answer(all_idents[i], true).c_str());
			fwd_wait(q);
			cut_assert_equal_boolean(false, q->is_skipped(), cut_message("%s", all_idents[i]));
			const string want = string("<~post@") + sender_key + "," + sender_key + ">";
			cut_assert_equal_int(0, (int)line.compare(0, want.size(), want), cut_message("post %s: sent [%s]", all_idents[i], line.c_str()));
		}
	}

	// the destination was sent the request (it may have applied it) and the connection
	// broke before an answer; the map then made it a replica: never skipped (the
	// sender must not route again a write that may be applied), never sent again
	void test_a_forward_that_may_have_been_sent_is_not_skipped_when_the_destination_stops_being_master() {
		const char* idents[] = { "set", "incr", NULL };
		for (int i = 0; idents[i] != NULL; i++) {
			cs.clear();
			cluster::node dest;
			fwd_map(cluster::role_master, true, &dest);
			shared_thread t = start_handler_proxy(dest.node_thread_type);
			shared_queue_proxy_write q = fwd_queue(idents[i], false);
			q->sync_ref();
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq));
			shared_connection_tcp c = fwd_accept();
			fwd_first_line(c);
			// the roles flip while the request is out, then the connection breaks
			cluster::node other = cl->set_node("other", 12121, cluster::role_master, cluster::state_active, 0, 100);
			cluster::node me = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active, 0, 100);
			cl->set_partition(0, other, &me, 1);
			c->close();
			fwd_wait(q);
			cut_assert_equal_boolean(false, q->is_skipped(), cut_message("%s", idents[i]));
			cut_assert_equal_boolean(false, q->is_success(), cut_message("%s", idents[i]));
			cut_assert_equal_boolean(true, q->maybe_sent(), cut_message("%s", idents[i]));
			// no second request, on the old connection or a new one
			cut_assert_equal_boolean(false, fwd_anything_received(), cut_message("%s was sent again to a node that is not the master", idents[i]));
		}
	}

	// the destination is still the master but did not answer: an operation that is
	// not idempotent is not sent again (it may have been applied); a set is
	void test_a_forward_that_may_have_been_sent_is_sent_again_only_if_idempotent() {
		for (int i = 0; non_idempotent_idents[i] != NULL; i++) {
			cs.clear();
			cluster::node dest;
			fwd_map(cluster::role_master, true, &dest);
			shared_thread t = start_handler_proxy(dest.node_thread_type);
			shared_queue_proxy_write q = fwd_queue(non_idempotent_idents[i], false);
			q->sync_ref();
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq));
			shared_connection_tcp c = fwd_accept();
			fwd_first_line(c);
			c->close();
			fwd_wait(q);
			cut_assert_equal_boolean(false, q->is_success(), cut_message("%s", non_idempotent_idents[i]));
			cut_assert_equal_boolean(false, q->is_skipped(), cut_message("%s", non_idempotent_idents[i]));
			cut_assert_equal_boolean(false, fwd_anything_received(), cut_message("%s was sent again after a send that may have been applied", non_idempotent_idents[i]));
		}
		// a set repeated is the same state: sent again, to the same master, and answered
		cs.clear();
		cluster::node dest;
		fwd_map(cluster::role_master, true, &dest);
		shared_thread t = start_handler_proxy(dest.node_thread_type);
		shared_queue_proxy_write q = fwd_queue("set", false);
		q->sync_ref();
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));
		shared_connection_tcp c = fwd_accept();
		fwd_first_line(c);
		c->close();
		shared_connection_tcp c2 = fwd_accept();
		fwd_first_line(c2);
		c2->writeline("STORED");
		fwd_wait(q);
		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(op::result_stored, q->get_result());
	}

	void test_proxy_write_to_prepare_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_prepare);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");

		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(op::result_stored, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_write_to_ready_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_ready);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");

		cut_assert_equal_boolean(true, q->is_success());
		cut_assert_equal_int(op::result_stored, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_write_to_down_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_down);
		shared_thread t = start_handler_proxy(n.node_thread_type);
		s->close();

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request_to_down_node(t, q);

		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int(op::result_none, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_read_to_master() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_read q = get_proxy_queue_read();
		proxy_request(t, q, "VALUE key 0 5\r\nVALUE\r\nEND");

		cut_assert_equal_boolean(true, q->is_success());
		//cut_assert_equal_int(op::result_found, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_read_to_slave() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_read q = get_proxy_queue_read();
		proxy_request(t, q, "VALUE key 0 5\r\nVALUE\r\nEND");

		cut_assert_equal_boolean(true, q->is_success());
		//cut_assert_equal_int(op::result_found, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_read_to_proxy() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_read q = get_proxy_queue_read();
		// A skipped request must complete its queue reference. It does not
		// require successful transport: run() skips it before _process_queue.
		q->sync_ref();
		shared_thread_queue queued = q;
		cut_assert_equal_int(0, t->enqueue(queued));
		q->sync();

		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int(op::result_none, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_stale_balance_read_guard_uses_production_routing_and_recovers() {
		cluster::node master = cl->set_node("master", 12121, cluster::role_master, cluster::state_active, 0, 100);
		cluster::node slave = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active, 0, 50);
		cl->set_partition(0, master, &slave, 1);
		// R3: a slave copy that was never validated against its source in
		// this process answers nothing locally (forwarded to the master; here
		// no transport target, so enqueue failure — never a local read).
		{
			shared_connection c0;
			op_get op0(c0, cl, NULL);
			storage::entry e0 = get_entry(" key", storage::parse_type_get);
			shared_queue_proxy_read q0;
			cl->clear_node_map();
			cut_assert_equal_int(cluster::proxy_request_error_enqueue, cl->pre_proxy_read(&op0, e0, NULL, q0));
			master = cl->set_node("master", 12121, cluster::role_master, cluster::state_active, 0, 100);
			slave = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active, 0, 50);
		}
		// The follow guard below is checked on a copy bound to its source
		// (as a completed reconstruction binds it), with the map in force.
		cl->bind_read_source("master:12121", "lineage", "epoch", "test: validated copy");
		// Keep the stale positive-balance partition, but no transport target:
		// forced master routing must return enqueue failure, never local read.
		cl->clear_node_map();
		stats_object->follow_set_enabled(true);
		stats_object->follow_set_source("master:12121", "epoch");
		stats_object->follow_note_source_position(100);
		stats_object->follow_note_progress(100);
		stats_object->follow_set_state(stats::follow_following, "");
		shared_connection c;
		op_get op(c, cl, NULL);
		storage::entry e = get_entry(" key", storage::parse_type_get);
		shared_queue_proxy_read q;
		cut_assert_equal_int(cluster::proxy_request_continue, cl->pre_proxy_read(&op, e, NULL, q));
		stats_object->follow_set_state(stats::follow_disconnected, "test-cut");
		cut_assert_equal_int(cluster::proxy_request_error_enqueue, cl->pre_proxy_read(&op, e, NULL, q));
		stats_object->follow_set_state(stats::follow_following, "");
		stats_object->follow_note_source_position(101);
		cut_assert_equal_int(cluster::proxy_request_error_enqueue, cl->pre_proxy_read(&op, e, NULL, q));
		stats_object->follow_note_progress(101);
		cut_assert_equal_int(cluster::proxy_request_continue, cl->pre_proxy_read(&op, e, NULL, q));
		stats_object->follow_set_source("other-master:12121", "other-epoch");
		cut_assert_equal_int(cluster::proxy_request_error_enqueue, cl->pre_proxy_read(&op, e, NULL, q));
	}

	void test_proxy_read_to_prepare_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_prepare);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_read q = get_proxy_queue_read();
		proxy_request(t, q, "VALUE key 0 5\r\nVALUE\r\nEND");

		cut_assert_equal_boolean(true, q->is_success());
		//cut_assert_equal_int(op::result_found, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_read_to_ready_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_ready);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_read q = get_proxy_queue_read();
		proxy_request(t, q, "VALUE key 0 5\r\nVALUE\r\nEND");

		cut_assert_equal_boolean(true, q->is_success());
		//cut_assert_equal_int(op::result_found, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	void test_proxy_read_to_down_node() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_down);
		shared_thread t = start_handler_proxy(n.node_thread_type);
		s->close();

		shared_queue_proxy_read q = get_proxy_queue_read();
		proxy_request_to_down_node(t, q);

		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int(op::result_none, q->get_result());
		cut_assert_equal_int(0, stats_object->get_total_thread_queue());
	}

	// active -> down -> active
	void test_proxy_state_machine_for_node_state() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());

		cl->set_node("localhost", port, cluster::role_master, cluster::state_down);
		for (int i = 0; i < cs.size(); i++) {
			cs[i]->close();
		}
		s->close();
		delete s;
		s = NULL;

		q = get_proxy_queue_write();
		proxy_request_to_down_node(t, q);
		cut_assert_equal_boolean(false, q->is_success());

		cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		s = new server();
		s->listen(port);
		cs.clear();

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());
	}

	// proxy -> master
	void test_proxy_state_machine_when_node_role_going_into_master_from_proxy() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(false, q->is_success());

		cl->set_node("localhost", port, cluster::role_master, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());
	}

	// proxy -> slave
	void test_proxy_state_machine_when_node_role_going_into_slave_from_proxy() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(false, q->is_success());

		cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());
	}

	// slave -> master (failover)
	void test_proxy_state_machine_when_node_role_going_into_master_from_slave() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());

		cl->set_node("localhost", port, cluster::role_master, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());
	}

	// master -> slave (invalid case, actually not happen)
	void test_proxy_state_machine_when_node_role_going_into_slave_from_master() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());

		cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());
	}

	// master -> proxy
	void test_proxy_state_machine_when_node_role_going_into_proxy_from_master() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());

		cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(false, q->is_success());
	}

	// slave -> proxy
	void test_proxy_state_machine_when_node_role_going_into_proxy_from_slave() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_slave, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);

		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(true, q->is_success());

		cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);

		q = get_proxy_queue_write();
		proxy_request(t, q, "STORED");
		cut_assert_equal_boolean(false, q->is_success());
	}

	// A destination whose address takes SYNs but never answers (a replaced
	// pod's old IP, forward-window-steps 38048708017): reproduced with a
	// listener whose accept queue is full — Linux drops further SYNs, so a
	// blocking connect hangs for the kernel's SYN timeout (~130 s) per attempt.
	struct sync_args { shared_queue_proxy_write q; volatile bool done; };
	void* run_sync(void* a) {
		sync_args* x = static_cast<sync_args*>(a);
		x->q->sync();
		x->done = true;
		return NULL;
	}



	// a loopback listener whose accept queue is full (Linux drops further
	// SYNs: a connect to it times out); returns its port, fds in `fds`
	int make_unanswering_listener(vector<int>& fds) {
		int lfd = socket(AF_INET, SOCK_STREAM, 0);
		cut_assert_true(lfd >= 0, cut_message("socket() failed: errno %d", errno));
		fds.push_back(lfd);
		struct sockaddr_in addr;
		memset(&addr, 0, sizeof(addr));
		addr.sin_family = AF_INET;
		addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		addr.sin_port = 0;
		int one = 1;
		cut_assert_equal_int(0, setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)), cut_message("setsockopt failed: errno %d", errno));
		cut_assert_equal_int(0, bind(lfd, (struct sockaddr*)&addr, sizeof(addr)), cut_message("bind failed: errno %d", errno));
		cut_assert_equal_int(0, listen(lfd, 0), cut_message("listen failed: errno %d", errno));
		socklen_t len = sizeof(addr);
		cut_assert_equal_int(0, getsockname(lfd, (struct sockaddr*)&addr, &len), cut_message("getsockname failed: errno %d", errno));
		cut_assert_true(ntohs(addr.sin_port) > 0, cut_message("no port assigned"));
		for (int k = 0; k < 4; k++) {
			int f = socket(AF_INET, SOCK_STREAM, 0);
			cut_assert_true(f >= 0, cut_message("filler socket() failed: errno %d", errno));
			fds.push_back(f);
			cut_assert_equal_int(0, fcntl(f, F_SETFL, fcntl(f, F_GETFL, 0) | O_NONBLOCK), cut_message("fcntl failed: errno %d", errno));
			const int cr = connect(f, (struct sockaddr*)&addr, sizeof(addr));
			cut_assert_true(cr == 0 || errno == EINPROGRESS, cut_message("filler connect failed: errno %d", errno));
		}
		usleep(300 * 1000);
		return ntohs(addr.sin_port);
	}

	// enqueue `q` on `t` and wait at most `limit_ms` for its sync; true when it finished
	bool run_with_watchdog(shared_thread t, shared_queue_proxy_write q, int limit_ms, vector<int>& release, pthread_t& th, sync_args& a) {
		q->sync_ref();
		shared_thread_queue tq = q;
		t->enqueue(tq);
		a.q = q;
		a.done = false;
		const int pc = pthread_create(&th, NULL, run_sync, &a);
		if (pc != 0) {
			// no watchdog thread: the forward cannot be waited for safely —
			// release anything that could hang and FAIL (never a silent pass)
			for (size_t k = 0; k < release.size(); k++) {
				::close(release[k]);
			}
			release.clear();
			cut_fail("pthread_create failed (%d): the watchdog could not start", pc);
		}
		int waited = 0;
		while (!a.done && waited < limit_ms) {
			usleep(100 * 1000);
			waited += 100;
		}
		const bool finished = a.done;
		if (!finished) {
			// release a connect still hanging (pending SYNs get a RST)
			for (size_t k = 0; k < release.size(); k++) {
				::close(release[k]);
			}
			release.clear();
		}
		pthread_join(th, NULL);
		return finished;
	}

	void test_proxy_write_to_an_unanswering_address_is_a_counted_drop_within_seconds() {
		vector<int> fds;
		const int bh_port = make_unanswering_listener(fds);
		cluster::node n = cl->set_node("127.0.0.1", bh_port, cluster::role_slave, cluster::state_active);
		shared_thread t = tp->get(n.node_thread_type);
		handler_proxy* h = new handler_proxy(t, cl, "127.0.0.1", bh_port);
		t->trigger(h, true, false);

		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		shared_queue_proxy_write q = get_proxy_queue_write();
		q->set_post_proxy(true);
		pthread_t th;
		sync_args a;
		const bool finished = run_with_watchdog(t, q, 20000, fds, th, a);
		for (size_t k = 0; k < fds.size(); k++) {
			::close(fds[k]);
		}
		cut_assert_true(finished, cut_message("the forward was neither sent nor dropped within 20 s (it queued behind a hanging connect)"));
		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_true(stats_object->get_proxy_write_dropped() > dropped0, cut_message("the failed forward was not counted as a drop"));
	}

	// after a TIMED-OUT open was counted as a drop, a later forward (past the
	// fail-fast window) reconnects as soon as the destination answers
	void test_after_a_timed_out_open_a_later_forward_reconnects_once_the_destination_answers() {
		vector<int> fds;
		const int bh_port = make_unanswering_listener(fds);
		cluster::node n = cl->set_node("127.0.0.1", bh_port, cluster::role_slave, cluster::state_active);
		shared_thread t = tp->get(n.node_thread_type);
		handler_proxy* h = new handler_proxy(t, cl, "127.0.0.1", bh_port);
		t->trigger(h, true, false);

		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		shared_queue_proxy_write q1 = get_proxy_queue_write();
		q1->set_post_proxy(true);
		pthread_t th;
		sync_args a;
		const bool f1 = run_with_watchdog(t, q1, 20000, fds, th, a);
		const uint64_t dropped1 = stats_object->get_proxy_write_dropped();
		// the destination comes back on the same port
		for (size_t k = 0; k < fds.size(); k++) {
			::close(fds[k]);
		}
		fds.clear();
		server* back = new server();
		const int lr = back->listen(bh_port);
		usleep((handler_proxy::proxy_fail_fast_window_ms + 500) * 1000);	// past the fail-fast window
		shared_queue_proxy_write q2 = get_proxy_queue_write();
		q2->set_post_proxy(true);
		q2->sync_ref();
		shared_thread_queue tq2 = q2;
		t->enqueue(tq2);
		vector<shared_connection_tcp> bcs;
		for (int r = 0; r < 100 && bcs.size() == 0; r++) {
			bcs = back->wait();
			if (bcs.size() == 0) usleep(100 * 1000);
		}
		if (bcs.size() > 0) {
			bcs[0]->writeline("STORED");
		}
		q2->sync();
		const bool ok2 = q2->is_success();
		for (size_t k = 0; k < bcs.size(); k++) {
			bcs[k]->close();
		}
		back->close();
		delete back;
		cut_assert_true(f1, cut_message("the first forward was neither sent nor dropped within 20 s"));
		cut_assert_true(dropped1 > dropped0, cut_message("the timed-out forward was not counted"));
		cut_assert_equal_int(0, lr);
		cut_assert_true(bcs.size() > 0, cut_message("no reconnect after the destination came back"));
		cut_assert_true(ok2, cut_message("the forward after the reconnect did not succeed"));
		cut_assert_equal_int((int)dropped1, (int)stats_object->get_proxy_write_dropped());
	}

	// a client write forwarded TO a master (pre-proxy) through an address that
	// times out fails for the client and is NOT counted as a replica drop
	void test_pre_proxy_write_to_an_unanswering_address_fails_without_a_replica_drop() {
		vector<int> fds;
		const int bh_port = make_unanswering_listener(fds);
		cluster::node n = cl->set_node("127.0.0.1", bh_port, cluster::role_master, cluster::state_active);
		shared_thread t = tp->get(n.node_thread_type);
		handler_proxy* h = new handler_proxy(t, cl, "127.0.0.1", bh_port);
		t->trigger(h, true, false);

		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		shared_queue_proxy_write q = get_proxy_queue_write();		// pre-proxy (post_proxy false)
		pthread_t th;
		sync_args a;
		const bool finished = run_with_watchdog(t, q, 20000, fds, th, a);
		for (size_t k = 0; k < fds.size(); k++) {
			::close(fds[k]);
		}
		cut_assert_true(finished, cut_message("the client write was neither answered nor failed within 20 s"));
		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int((int)dropped0, (int)stats_object->get_proxy_write_dropped());
	}

	// the same for a REFUSED master connection (retries exhausted): the client
	// hears the failure, no replica drop is counted (it was, before)
	void test_pre_proxy_write_to_a_refused_master_is_not_a_replica_drop() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);
		s->close();
		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		shared_queue_proxy_write q = get_proxy_queue_write();
		proxy_request_to_down_node(t, q);
		cut_assert_equal_boolean(false, q->is_success());
		cut_assert_equal_int((int)dropped0, (int)stats_object->get_proxy_write_dropped());
	}

	// a forward to a replica whose role became PROXY is skipped: counted as a
	// drop when it was a post-proxy forward, not when it was a client write
	void test_post_proxy_forward_skipped_to_a_proxy_is_a_counted_drop() {
		cluster::node n = cl->set_node("localhost", port, cluster::role_proxy, cluster::state_active);
		shared_thread t = start_handler_proxy(n.node_thread_type);
		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		shared_queue_proxy_write pre = get_proxy_queue_write();
		proxy_request(t, pre, "STORED");
		cut_assert_equal_boolean(false, pre->is_success());
		cut_assert_equal_int((int)dropped0, (int)stats_object->get_proxy_write_dropped());
		// the client write was never sent: marked so its sender routes it
		// again by the map in force (cluster::pre_proxy_write)
		cut_assert_equal_boolean(true, pre->is_skipped());
		shared_queue_proxy_write post = get_proxy_queue_write();
		post->set_post_proxy(true);
		post->sync_ref();
		shared_thread_queue tq = post;
		t->enqueue(tq);
		post->sync();
		cut_assert_equal_boolean(false, post->is_success());
		cut_assert_equal_int((int)dropped0 + 1, (int)stats_object->get_proxy_write_dropped());
		// a replica forward is a counted drop, never routed again (the master
		// already applied it)
		cut_assert_equal_boolean(false, post->is_skipped());
	}

	// forwards still QUEUED when their thread shuts down are counted as drops
	// (post-proxy) — they vanished without a trace before; client writes are not
	// a handler that never dequeues: its queue stays as it is until shutdown
	struct idle_handler : public thread_handler {
		idle_handler(shared_thread t): thread_handler(t) {};
		int run() {
			while (this->_thread->is_shutdown_request() == thread::shutdown_request_none) {
				usleep(10 * 1000);
			}
			return 0;
		};
	};

	void test_forwards_abandoned_at_thread_shutdown_are_counted() {
		shared_thread t = tp->get(42);
		t->trigger(new idle_handler(t), true, false);
		t->set_peer("abandoned.example", 12121);
		const uint64_t dropped0 = stats_object->get_proxy_write_dropped();
		for (int k = 0; k < 3; k++) {
			shared_queue_proxy_write q = get_proxy_queue_write();
			q->set_post_proxy(true);
			shared_thread_queue tq = q;
			cut_assert_equal_int(0, t->enqueue(tq));
		}
		shared_queue_proxy_write pre = get_proxy_queue_write();
		shared_thread_queue tpre = pre;
		cut_assert_equal_int(0, t->enqueue(tpre));
		// a GRACEFUL shutdown, as node removal does (cluster.cc): the thread
		// notifies, THEN cleans its queue (thread_run) — so wait for the count
		// (bounded) instead of reading it the instant shutdown() returns
		t->shutdown(true, false);
		for (int w = 0; w < 50 && stats_object->get_proxy_write_dropped() < dropped0 + 3; w++) {
			usleep(100 * 1000);
		}
		cut_assert_equal_int((int)dropped0 + 3, (int)stats_object->get_proxy_write_dropped(), cut_message("the queued post-proxy forwards were not counted within 5 s of the shutdown"));
		map<string, uint64_t> by = stats_object->get_proxy_write_dropped_by_dest();
		cut_assert_equal_int(3, (int)by["abandoned.example:12121"]);
	}

	// Review 2026-10-13 [P1] (in-cluster paths): cluster::_enqueue and
	// _broadcast copy the active map, release its lock and enqueue later; in
	// between the thread can be cleaned and REUSED for another handler (a
	// proxy to another node after a map change), whose run opens the queue
	// again. The hook does exactly that between the copy and the enqueue: the
	// item must be refused, never handed to the new handler.
	struct pool_cluster : public mock_cluster {
		pool_cluster(string name, int port, thread_pool* p): mock_cluster(name, port) {
			this->_other_thread_pool = p;
			this->_proxy_concurrency = 1;
		}
		int enqueue_node(shared_thread_queue q, string node_key, int key_hash) { return this->_enqueue(q, node_key, key_hash, false); }
		int enqueue_type(shared_thread_queue q, thread_pool::thread_type type) { return this->_enqueue(q, type, false); }
		int broadcast(shared_thread_queue q, vector<string> prior) { return this->_broadcast(q, false, prior); }
	};

	// review of 93f5cc3: a NOREPLY client write on its way to a master that
	// turned proxy before it was sent has no sender waiting to route it
	// again; the forwarding thread queues it to the partition's master in
	// force instead of dropping it unseen
	void test_noreply_client_write_skipped_to_a_proxy_goes_to_the_master_in_force() {
		test_server* m = new test_server();
		cut_assert_equal_int(0, m->listen(0));
		const int mport = m->bound_port();
		pool_cluster pc("localhost", 1, tp);
		cluster::node old_master = pc.set_node("localhost", port, cluster::role_proxy, cluster::state_active, -1);
		cluster::node new_master = pc.set_node("localhost", mport, cluster::role_master, cluster::state_active, 0, 100);
		pc.set_partition(0, new_master);
		shared_thread t = tp->get(old_master.node_thread_type);
		t->trigger(new handler_proxy(t, &pc, "localhost", port), true, false);

		storage::entry e = get_entry(" nkey 0 0 5 3", storage::parse_type_set, "VALUE");
		e.option |= storage::option_noreply;
		shared_queue_proxy_write q(new queue_proxy_write(&pc, NULL, vector<string>(), e, "set"));
		shared_thread_queue tq = q;
		cut_assert_equal_int(0, t->enqueue(tq));

		vector<shared_connection_tcp> mcs;
		for (int r = 0; r < 50 && mcs.size() == 0; r++) {
			mcs = m->wait();
			if (mcs.size() == 0) usleep(100 * 1000);
		}
		string got;
		if (mcs.size() > 0) {
			char* line = NULL;
			if (mcs[0]->readline(&line) > 0) {
				got = line;
				// a pre forward's answer is always read (a client's noreply is not
				// passed on): the master in force answers, and the forwarding thread
				// is done with the item before the cluster of this test goes away
				mcs[0]->writeline("STORED");
			}
			delete[] line;
		}
		for (int r = 0; r < 100 && q->pre_tracked(); r++) {
			usleep(50 * 1000);
		}
		for (size_t k = 0; k < mcs.size(); k++) {
			mcs[k]->close();
		}
		m->close();
		delete m;
		cut_assert_true(mcs.size() > 0, cut_message("the master in force was never contacted: the noreply write was dropped unseen"));
		cut_assert_true(got.find("set nkey 0 0 5") == 0, cut_message("the master in force got [%s]", got.c_str()));
		cut_assert_equal_boolean(true, got.find("noreply") == string::npos, cut_message("the master in force got [%s]", got.c_str()));
		cut_assert_equal_boolean(false, q->pre_tracked());
		cut_assert_equal_boolean(false, q->is_skipped());
	}


	// the second handler: takes what reaches it, counts it and releases a
	// waiting sender (so the old code fails the count instead of hanging)
	AtomicCounter* delivered_to_new_handler = NULL;
	struct recording_handler : public thread_handler {
		recording_handler(shared_thread t): thread_handler(t) {};
		int run() {
			while (this->_thread->is_shutdown_request() == thread::shutdown_request_none) {
				shared_thread_queue q;
				if (this->_thread->dequeue(q, 1) == 0 && q) {
					delivered_to_new_handler->incr();
					q->sync_unref();
				}
			}
			return 0;
		};
	};

	bool reuse_fired = false;
	int reuse_type = 0;
	shared_thread reused;
	void reuse_thread_for_another_handler(thread* t) {
		if (reuse_fired) {
			return;
		}
		reuse_fired = true;
		t->shutdown(true, false);
		for (int i = 0; i < 50 && t->is_running(); i++) {
			usleep(100 * 1000);
		}
		usleep(500 * 1000);		// clean(): back to the pool
		// another destination: another node's thread type (a fresh copy of
		// THIS type's active map then no longer contains the thread)
		reused = tp->get(reuse_type);
		reused->trigger(new recording_handler(reused), true, false);
		for (int i = 0; i < 50 && !reused->is_running(); i++) {
			usleep(100 * 1000);
		}
	}

	// starts the one idle thread of `type`, runs `enqueue` with the reuse
	// hook armed, and checks the item was refused and nothing reached the
	// reused thread
	template <typename F>
	void assert_refused_after_reuse(int type, F enqueue, const char* path) {
		shared_thread old_t = tp->get(type);
		old_t->trigger(new idle_handler(old_t), true, false);
		for (int i = 0; i < 50 && !old_t->is_running(); i++) {
			usleep(100 * 1000);
		}
		cut_assert(old_t->is_running());
		const unsigned int old_id = old_t->get_id();
		AtomicCounter delivered(0);
		delivered_to_new_handler = &delivered;
		reuse_fired = false;
		reuse_type = type + 1000;
		reused.reset();
		thread::enqueue_before_lock_hook = reuse_thread_for_another_handler;
		int r = enqueue();
		thread::enqueue_before_lock_hook = NULL;
		cut_assert(reuse_fired, cut_message("%s: the hook did not run (no enqueue was attempted)", path));
		cut_assert(reused, cut_message("%s: no thread for the second handler", path));
		cut_assert(reused.get() == old_t.get(), cut_message("%s: the pool gave a new thread, not the cleaned one: the reuse was not reproduced", path));
		cut_assert(reused->get_id() != old_id, cut_message("%s: the reused thread kept id %u", path, old_id));
		usleep(300 * 1000);		// the new handler takes anything it was given within 1 s
		const int got = (int)delivered.fetch();
		const int queued = (int)reused->get_thread_info().queue_size;
		cut_notify("%s: reused thread %u -> %u: r=%d taken by the new handler=%d queued=%d total=%d",
			path, old_id, reused->get_id(), r, got, queued, (int)stats_object->get_total_thread_queue());
		reused->shutdown(true, false);
		for (int i = 0; i < 50 && reused->is_running(); i++) {
			usleep(100 * 1000);
		}
		reused.reset();
		delivered_to_new_handler = NULL;
		cut_assert_equal_int(0, got + queued, cut_message("%s: the item was handed to the reused thread's new handler", path));
		cut_assert_equal_int(0, (int)stats_object->get_total_thread_queue());
	}

	void test_proxy_enqueue_is_not_handed_to_a_reused_thread() {
		pool_cluster pc("localhost", port, tp);
		cluster::node n = pc.set_node("localhost", port, cluster::role_master, cluster::state_active);
		const string node_key = pc.to_node_key("localhost", port);
		shared_queue_proxy_write q = get_proxy_queue_write();
		shared_thread_queue tq = q;
		int r = 0;
		struct call { pool_cluster* pc; shared_thread_queue tq; string k; int* r;
			int operator()() { *r = pc->enqueue_node(tq, k, 7); return *r; } };
		call c = { &pc, tq, node_key, &r };
		assert_refused_after_reuse(n.node_thread_type, c, "_enqueue(node_key)");
		// never the reused thread (checked above), but not dropped either: the
		// destination is still in the map, so the forward is offered again
		// and a fresh forwarding thread of the destination takes it
		cut_assert_equal_int(0, r, cut_message("_enqueue(node_key) dropped a forward whose destination is still there"));
		thread_pool::local_map m = tp->get_active(n.node_thread_type);
		cut_assert_equal_int(1, (int)m.size());
		shared_thread fresh = m.begin()->second;
		fresh->shutdown(true, false);
		for (int i = 0; i < 50 && fresh->is_running(); i++) {
			usleep(100 * 1000);
		}
	}

	void test_typed_enqueue_is_not_handed_to_a_reused_thread() {
		pool_cluster pc("localhost", port, tp);
		shared_queue_proxy_write q = get_proxy_queue_write();
		shared_thread_queue tq = q;
		int r = 0;
		struct call { pool_cluster* pc; shared_thread_queue tq; int* r;
			int operator()() { *r = pc->enqueue_type(tq, thread_pool::thread_type_controller); return *r; } };
		call c = { &pc, tq, &r };
		assert_refused_after_reuse(thread_pool::thread_type_controller, c, "_enqueue(type)");
		cut_assert_equal_int(-1, r);
	}

	void test_broadcast_is_not_handed_to_a_reused_thread() {
		pool_cluster pc("localhost", port, tp);
		cluster::node n = pc.set_node("localhost", port, cluster::role_master, cluster::state_active);
		shared_queue_proxy_write q = get_proxy_queue_write();
		shared_thread_queue tq = q;
		struct call { pool_cluster* pc; shared_thread_queue tq;
			int operator()() { vector<string> none; return pc->broadcast(tq, none); } };
		call c = { &pc, tq };
		assert_refused_after_reuse(n.node_thread_type, c, "_broadcast");
	}

	void test_broadcast_to_a_prior_node_is_not_handed_to_a_reused_thread() {
		pool_cluster pc("localhost", port, tp);
		cluster::node n = pc.set_node("localhost", port, cluster::role_master, cluster::state_active);
		vector<string> prior;
		prior.push_back(pc.to_node_key("localhost", port));
		shared_queue_proxy_write q = get_proxy_queue_write();
		shared_thread_queue tq = q;
		// sync for the prior node: a refused item is unref'd, so sync() returns
		struct call { pool_cluster* pc; shared_thread_queue tq; vector<string> prior;
			int operator()() { return pc->broadcast(tq, prior); } };
		call c = { &pc, tq, prior };
		assert_refused_after_reuse(n.node_thread_type, c, "_broadcast(prior)");
	}
}
// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

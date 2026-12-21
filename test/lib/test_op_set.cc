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
 *	test_op_set.cc
 *
 *	Note: More exhaustive parser tests are performed in test_storage_entry.cc
 *
 *	@author	Benjamin Surma <benjamin.surma@gree.net>
 */

#include <cppcutter.h>

#include "test_op.h"
#include "connection_iostream.h"

#include <app.h>
#include <op_set.h>
#include "mock_cluster.h"
#include <binary_request_header.h>

#include <connection_tcp.h>

#include <string.h>
#include <time.h>
#include <unistd.h>
#include <stdio.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <poll.h>
#include <fcntl.h>
#include <errno.h>
#include <limits>
#include <boost/lexical_cast.hpp>
#include <boost/predef/other/endian.h>

using namespace gree::flare;

namespace test_op_set
{
	TEST_OP_CLASS_BEGIN(op_set, NULL, NULL)
		EXPOSE(op, _parse_binary_server_parameters);
		EXPOSE(op_set, _entry);
		EXPOSE(op_set, _too_large);
		EXPOSE(op, set_proxy);
		EXPOSE(op, _send_terminal_result);
	TEST_OP_CLASS_END;

	// A request line, then a data block of `size` zero bytes and "\r\n" that is
	// handed out without being held in memory, then a next command line. It
	// records how much of the block was read, so a test sees whether the
	// connection stays in step with the next command.
	class block_connection : public connection {
	public:
		block_connection(const string& request, uint64_t size, const string& next):
				_request(request), _next(next), _block_left(size + 2), _block_read(0), _lines(0), _desync(false), _out() { }
		virtual int open() { return 0; }
		virtual int close() { return 0; }
		virtual bool is_available() const { return true; }
		virtual int read(char**, int, bool, bool&) { return -1; }
		virtual int readline(char** p) {
			const string* line = NULL;
			if (_lines == 0) {
				line = &_request;
			} else if (_block_left == 0 && _lines == 1) {
				line = &_next;
			} else {
				// a line asked for while the data block is not read off yet
				_desync = true;
				return -1;
			}
			_lines++;
			*p = new char[line->size() + 1];
			memcpy(*p, line->c_str(), line->size() + 1);
			return line->size();
		}
		virtual int readsize(int n, char** p) {
			if (static_cast<uint64_t>(n) > _block_left) {
				_desync = true;
				return -1;
			}
			*p = new char[n];
			memset(*p, 'z', n);
			_block_left -= n;
			_block_read += n;
			return n;
		}
		virtual int push_back(const char*, int) { return 0; }
		virtual int write(const char* p, int n, bool) { _out.append(p, n); return n; }
		virtual int writeline(const char* p) { _out.append(p); _out.append("\r\n"); return 0; }
		uint64_t block_left() const { return _block_left; }
		uint64_t block_read() const { return _block_read; }
		bool desync() const { return _desync; }
		const string& output() const { return _out; }
	private:
		string _request;
		string _next;
		uint64_t _block_left;
		uint64_t _block_read;
		int _lines;
		bool _desync;
		string _out;
	};

	static string set_line(uint64_t size, const char* tail = "")
	{
		return " key 0 0 " + boost::lexical_cast<string>(size) + tail;
	}

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void test_parse_text_server_parameters_empty()
	{
		shared_connection c(new connection_sstream(std::string()));
		test_op_set op(c);
		cut_assert_equal_int(-1, op._parse_text_server_parameters());
	}

	void test_parse_text_server_parameters()
	{
		stats_object->update_timestamp();
		shared_connection c(new connection_sstream(" key 5 60 10 \r\n0123456789\r\n"));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("key", op._entry.key.c_str());
		cut_assert_equal_double(stats_object->get_timestamp() + 60, 2, op._entry.expire);
		cut_assert_equal_int(10, op._entry.size);
		cut_assert_equal_memory("0123456789", 10, op._entry.data.get(), 10);
	}

	// SAF-10b stage 3: a forwarded change carries its source's replication
	// identity as a trailing token. It must be recognised as an identity and
	// not fall into the option parser, which rejects unknown words.
	void test_parse_text_server_parameters_replication_tag()
	{
		stats_object->update_timestamp();
		shared_connection c(new connection_sstream(" key 5 60 10 7 rl=3:1f2e/4242\r\n0123456789\r\n"));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("key", op._entry.key.c_str());
		cut_assert_equal_int(7, static_cast<int>(op._entry.version));
		cut_assert_equal_string("3:1f2e/4242", op._entry.repl_tag.c_str());
		cut_assert_equal_memory("0123456789", 10, op._entry.data.get(), 10);
	}

	// The identity may travel together with the ordinary options, in any
	// position among them.
	void test_parse_text_server_parameters_replication_tag_with_options()
	{
		stats_object->update_timestamp();
		shared_connection c(new connection_sstream(" key 5 60 10 7 rl=3:1f2e/4242 noreply\r\n0123456789\r\n"));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("3:1f2e/4242", op._entry.repl_tag.c_str());
		cut_assert_equal_int(storage::option_noreply, op._entry.option & storage::option_noreply);
	}

	// A request without one is unchanged: no identity, no behaviour change.
	void test_parse_text_server_parameters_without_replication_tag()
	{
		stats_object->update_timestamp();
		shared_connection c(new connection_sstream(" key 5 60 10 7\r\n0123456789\r\n"));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("", op._entry.repl_tag.c_str());
	}

	// A client's value over 256 MiB is refused before anything is stored or
	// forwarded, and the connection is closed after the answer: the data block
	// is not read at all (no body is waited for, nothing is drained). This
	// replaces the earlier expectation that the next command on the same
	// connection could be read (review of bbe035c1).
	void test_client_value_over_the_cap_is_refused_and_the_connection_is_closed()
	{
		const uint64_t size = storage::entry::max_client_data_size + 1;
		block_connection* bc = new block_connection(set_line(size), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_boolean(false, op._entry.is_data_available());
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_int((int)(size + 2), (int)bc->block_left());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
		cut_assert_equal_int(0, op._run_server());
		cut_assert_equal_string("SERVER_ERROR object too large for cache\r\n", bc->output().c_str());
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
	}

	// noreply: nothing is answered, nothing is read, the connection is closed.
	void test_client_value_over_the_cap_with_noreply_is_silent_and_closed()
	{
		const uint64_t size = storage::entry::max_client_data_size + 1;
		block_connection* bc = new block_connection(set_line(size, " noreply"), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_int(0, op._run_server());
		cut_assert_equal_string("", bc->output().c_str());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
	}

	// A size over the 2 GiB protocol limit is refused the same way: no data
	// read, answered, closed.
	void test_value_over_the_protocol_limit_is_refused_and_the_connection_is_closed()
	{
		const uint64_t size = storage::entry::max_data_size + 1;
		block_connection* bc = new block_connection(set_line(size), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_boolean(true, op._too_large);
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
		cut_assert_equal_int(0, op._run_server());
		cut_assert_equal_string("SERVER_ERROR object too large for cache\r\n", bc->output().c_str());
		cut_assert_equal_int(0, (int)bc->block_read());
	}

	// The same over the protocol limit with noreply (the options are not
	// parsed past the failed size): silent, closed.
	void test_value_over_the_protocol_limit_with_noreply_is_silent_and_closed()
	{
		const uint64_t size = storage::entry::max_data_size + 1;
		block_connection* bc = new block_connection(set_line(size, " noreply"), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(0, op._run_server());
		cut_assert_equal_string("", bc->output().c_str());
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
	}

	// A length at the top of the 64-bit range (where size + 2 wraps), and one
	// that does not fit 64 bits at all, are refused and closed: nothing is read,
	// nothing wraps, nothing throws.
	void refuse_and_close(const string& size_text)
	{
		block_connection* bc = new block_connection(" key 0 0 " + size_text, 0, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_boolean(true, op._too_large);
		cut_assert_equal_boolean(false, op._entry.is_data_available());
		cut_assert_equal_int(0, (int)bc->block_read());
		cut_assert_equal_boolean(true, op.is_shutdown_request());
		cut_assert_equal_int(0, op._run_server());
		cut_assert_equal_string("SERVER_ERROR object too large for cache\r\n", bc->output().c_str());
	}

	void test_value_of_uint64_max_is_refused_and_the_connection_is_closed()
	{
		refuse_and_close(boost::lexical_cast<string>(std::numeric_limits<uint64_t>::max()));
	}

	void test_value_of_uint64_max_minus_one_is_refused_and_the_connection_is_closed()
	{
		refuse_and_close(boost::lexical_cast<string>(std::numeric_limits<uint64_t>::max() - 1));
	}

	void test_value_of_a_25_digit_size_is_refused_and_the_connection_is_closed()
	{
		refuse_and_close("1234567890123456789012345");
		refuse_and_close("18446744073709551616");	// UINT64_MAX + 1
	}

	// A body shorter than its size, with nothing more coming (the stream ends
	// here), ends the request with a read error and does not wait or loop. The
	// read timeout that bounds a silent peer is
	// test_connection_tcp::test_connection_tcp_read_timeout_bounds_a_silent_peer.
	void test_incomplete_body_under_the_cap_fails_without_waiting()
	{
		shared_connection c(new connection_sstream(" key 0 0 100\r\n0123456789"));
		test_op_set op(c);
		cut_assert_equal_int(-1, op._parse_text_server_parameters());
		cut_assert_equal_boolean(false, op.is_shutdown_request());
	}

	// A binary request whose value is over 256 MiB is refused and closed
	// without its body being read (the header alone is on the connection).
	void test_binary_value_over_the_cap_is_refused_and_the_connection_is_closed()
	{
		binary_request_header header(binary_header::opcode_set);
		header.set_key_length(3);
		header.set_extras_length(8);
		header.set_total_body_length(static_cast<uint32_t>(storage::entry::max_client_data_size + 3 + 8 + 1));
		shared_connection c(new connection_sstream(header, NULL));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_binary_server_parameters());
		cut_assert_equal_boolean(true, op._too_large);
		cut_assert_equal_boolean(true, op.is_shutdown_request());
		cut_assert_equal_boolean(false, op._entry.is_data_available());
	}

	// A body length near UINT32_MAX does not wrap or wait either.
	void test_binary_body_length_at_the_top_is_refused_and_the_connection_is_closed()
	{
		binary_request_header header(binary_header::opcode_set);
		header.set_key_length(3);
		header.set_extras_length(8);
		header.set_total_body_length(0xFFFFFFFFu);
		shared_connection c(new connection_sstream(header, NULL));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_binary_server_parameters());
		cut_assert_equal_boolean(true, op._too_large);
		cut_assert_equal_boolean(true, op.is_shutdown_request());
	}

	// Exactly 256 MiB is read whole and is not refused by the client limit.
	void test_client_value_of_exactly_the_cap_is_read_whole()
	{
		const uint64_t size = storage::entry::max_client_data_size;
		block_connection* bc = new block_connection(set_line(size), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_boolean(true, op._entry.is_data_available());
		cut_assert_equal_int((int)size, (int)op._entry.size);
		cut_assert_equal_boolean(false, op._too_large);
		cut_assert_equal_int(0, (int)bc->block_left());
		cut_assert_equal_boolean(false, bc->desync());
	}

	// A request marked as proxied (a replica's forward of what its master
	// accepted, another cluster's replication) over the client limit is read
	// and kept: the old 2 GiB protocol limit holds for it, so a replica never
	// diverges from an older master that accepted the value.
	void test_proxied_value_over_the_cap_is_still_read_and_kept()
	{
		const uint64_t size = storage::entry::max_client_data_size + 1;
		block_connection* bc = new block_connection(set_line(size), size, "get next");
		shared_connection c(bc);
		test_op_set op(c);
		op.set_proxy(string("other:12121"));
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_boolean(true, op._entry.is_data_available());
		cut_assert_equal_int((int)size, (int)op._entry.size);
		cut_assert_equal_boolean(false, op._too_large);
		cut_assert_equal_boolean(false, bc->desync());
	}

	// The forward kind on the wire: "~pre@<node>" or "~post@<node>" as the first
	// token of the proxy list. It counts only when <node> is the last node of the
	// list (the sender): a node that copies a list on without knowing marks adds
	// itself, and the mark copied no longer describes its own forward. The mark
	// is not a node and is never part of the list.
	void test_the_forward_mark_is_read_only_when_it_names_the_sender()
	{
		shared_connection c(new connection_sstream(std::string()));
		test_op_set op(c);
		op.set_proxy(string("~pre@b:1,a:1,b:1"));
		cut_assert_equal_int((int)op::forward_pre, op.get_forward_kind());
		cut_assert_equal_string("a:1,b:1", util::vector_join<string>(op.get_proxy(), ",").c_str());
		op.set_proxy(string("~post@b:1,a:1,b:1"));
		cut_assert_equal_int((int)op::forward_post, op.get_forward_kind());
		cut_assert_equal_string("a:1,b:1", util::vector_join<string>(op.get_proxy(), ",").c_str());
		// copied on by a node that does not know marks (it added itself)
		op.set_proxy(string("~pre@a:1,a:1,c:1"));
		cut_assert_equal_int((int)op::forward_none, op.get_forward_kind());
		cut_assert_equal_string("a:1,c:1", util::vector_join<string>(op.get_proxy(), ",").c_str());
		// no mark (an rc81 sender), an unknown mark, a mark with no sender
		op.set_proxy(string("a:1,b:1"));
		cut_assert_equal_int((int)op::forward_none, op.get_forward_kind());
		op.set_proxy(string("~later@b:1,a:1,b:1"));
		cut_assert_equal_int((int)op::forward_none, op.get_forward_kind());
		cut_assert_equal_string("a:1,b:1", util::vector_join<string>(op.get_proxy(), ",").c_str());
		op.set_proxy(string("~pre@"));
		cut_assert_equal_int((int)op::forward_none, op.get_forward_kind());
		cut_assert_equal_boolean(true, op.is_proxy_request());
	}

	void test_parse_binary_server_parameters_empty()
	{
		binary_request_header header(binary_header::opcode_set);
		shared_connection c(new connection_sstream(header, NULL));
		test_op_set op(c);
		cut_assert_equal_int(-1, op._parse_binary_server_parameters());
		char* dummy;
		cut_assert_equal_int(-1, c->readsize(1, &dummy));
	}

	void test_parse_binary_server_parameters_missing_extras()
	{
		binary_request_header header(binary_header::opcode_set);
		header.set_key_length(3);
		header.set_total_body_length(8);
		shared_connection c(new connection_sstream(header, "setvalue"));
		test_op_set op(c);
		cut_assert_equal_int(-1, op._parse_binary_server_parameters());
		char* dummy;
		cut_assert_equal_int(-1, c->readsize(1, &dummy));
	}

	void test_parse_binary_server_parameters_basic()
	{
		binary_request_header header(binary_header::opcode_set);
		header.set_key_length(3);
		header.set_extras_length(8);
		header.set_total_body_length(16);
		header.set_cas(5);
		shared_connection c(new connection_sstream(header, "\x00\x00\x00\x01\x00\x00\x00\x3Csetvalue"));
		test_op_set op(c);
		cut_assert_equal_int(0, op._parse_binary_server_parameters());
		cut_assert_equal_string("set", op._entry.key.c_str());
		cut_assert_equal_int(1, op._entry.flag);
		cut_assert_equal_double(stats_object->get_timestamp() + 60, 2, op._entry.expire);
		cut_assert_equal_int(5, op._entry.size);
		cut_assert_equal_int(5, op._entry.version);
		cut_assert_equal_memory("value", 5, op._entry.data.get(), 5);
		char* dummy;
		cut_assert_equal_int(-1, c->readsize(1, &dummy));
	}

	// flare-parked-slave-forward-noise: op_set / op_delete answer a forwarded
	// change from another history with "rebuild pending" only when this node's
	// copy is being rebuilt (a slave in Prepare); an Active replica keeps
	// "replication identity refused" (it really diverged).
	void test_rebuild_pending_only_for_a_preparing_slave()
	{
		mock_cluster cl("localhost", 12121);
		cut_assert_equal_boolean(false, cl.is_rebuild_pending_here(NULL));
		cl.set_node("localhost", 12121, cluster::role_slave, cluster::state_prepare, 0, 0);
		cut_assert_equal_boolean(true, cl.is_rebuild_pending_here(NULL));
		cl.set_node("localhost", 12121, cluster::role_slave, cluster::state_active, 0, 1);
		cut_assert_equal_boolean(false, cl.is_rebuild_pending_here(NULL));
		cl.set_node("localhost", 12121, cluster::role_master, cluster::state_prepare, 0, 1);
		cut_assert_equal_boolean(false, cl.is_rebuild_pending_here(NULL));
		cut_assert_equal_string("rebuild pending", op::rebuild_pending_message);
	}

	// ---- the request window on a REAL socket: the body of a set that does not
	// arrive within W of the request's first byte fails the parse (the stream is
	// left mid-request, so the connection is closed after the error), and no
	// value is held for storing
	namespace {
		uint64_t mono_ms()
		{
			struct timespec ts;
			clock_gettime(CLOCK_MONOTONIC, &ts);
			return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
		}
		struct slow_client {
			int fd;
			std::string head;
			std::string trickle;
			int every_ms;
			pthread_t th;
			bool started;
			slow_client(int f, const std::string& h, const std::string& t, int every) : fd(f), head(h), trickle(t), every_ms(every), started(false)
			{
				signal(SIGPIPE, SIG_IGN);
				started = (pthread_create(&th, NULL, &slow_client::run, this) == 0);
			}
			static void* run(void* p)
			{
				slow_client* c = static_cast<slow_client*>(p);
				if (write(c->fd, c->head.data(), c->head.size()) < 0) return NULL;
				for (size_t i = 0; i < c->trickle.size(); i++) {
					usleep(c->every_ms * 1000);
					if (write(c->fd, c->trickle.data() + i, 1) < 0) break;
				}
				return NULL;
			}
			~slow_client() { if (started) pthread_join(th, NULL); }
		};
	}

	void test_parse_text_server_parameters_a_stalled_body_fails_at_w_from_the_first_byte()
	{
		int fds[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, fds));
		struct sockaddr_un un_addr;
		memset(&un_addr, 0, sizeof(un_addr));
		connection_tcp* t = new connection_tcp(fds[0], un_addr);
		shared_connection c(t);
		t->set_read_timeout(8000);
		t->begin_request(800);
		{
			// the header line of " key 0 0 10", then the body never comes
			slow_client cl(fds[1], " key 0 0 10\r\n", "", 0);
			test_op_set op(c);
			const uint64_t t0 = mono_ms();
			cut_assert_equal_int(-1, op._parse_text_server_parameters());
			const uint64_t took = mono_ms() - t0;
			cut_assert_true(c->request_deadline_expired());
			cut_assert_operator(took, <, (uint64_t)2000);
			cut_assert_null(op._entry.data.get());
		}
		::close(fds[1]);
	}

	void test_parse_text_server_parameters_a_trickled_body_that_ends_after_w_is_refused()
	{
		int fds[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, fds));
		struct sockaddr_un un_addr;
		memset(&un_addr, 0, sizeof(un_addr));
		connection_tcp* t = new connection_tcp(fds[0], un_addr);
		shared_connection c(t);
		t->set_read_timeout(8000);
		t->begin_request(800);
		{
			// 10 bytes + CRLF, one per 200 ms: every byte is inside the per-read timeout, the whole is past W
			slow_client cl(fds[1], " key 0 0 10\r\n", "0123456789\r\n", 200);
			test_op_set op(c);
			const uint64_t t0 = mono_ms();
			cut_assert_equal_int(-1, op._parse_text_server_parameters());
			const uint64_t took = mono_ms() - t0;
			cut_assert_true(c->request_deadline_expired());
			cut_assert_operator(took, <, (uint64_t)1800);
			cut_assert_null(op._entry.data.get());
		}
		::close(fds[1]);
	}

	void test_parse_text_server_parameters_a_body_inside_w_is_parsed()
	{
		int fds[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, fds));
		struct sockaddr_un un_addr;
		memset(&un_addr, 0, sizeof(un_addr));
		connection_tcp* t = new connection_tcp(fds[0], un_addr);
		shared_connection c(t);
		t->set_read_timeout(8000);
		t->begin_request(3000);
		{
			slow_client cl(fds[1], " key 0 0 3\r\n", "abc\r\n", 100);
			test_op_set op(c);
			cut_assert_equal_int(0, op._parse_text_server_parameters());
			cut_assert_false(c->request_deadline_expired());
			cut_assert_equal_memory("abc", 3, op._entry.data.get(), 3);
		}
		::close(fds[1]);
	}

	// ---- what the CLIENT observes on a real TCP socket, from the first byte of
	// its request: the terminal reply of a request that ran into W (and the
	// reply of a tracked request in general) is bounded, so the client sees the
	// error or the end of the connection within W + a margin even when it does
	// not read.
	namespace {
		struct tcp_pair {
			int cfd;
			int sfd;
			tcp_pair(int client_rcvbuf, int server_sndbuf) : cfd(-1), sfd(-1)
			{
				signal(SIGPIPE, SIG_IGN);
				int l = socket(AF_INET, SOCK_STREAM, 0);
				int on = 1;
				setsockopt(l, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
				if (server_sndbuf > 0) setsockopt(l, SOL_SOCKET, SO_SNDBUF, &server_sndbuf, sizeof(server_sndbuf));
				struct sockaddr_in a;
				memset(&a, 0, sizeof(a));
				a.sin_family = AF_INET;
				a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
				a.sin_port = 0;
				if (bind(l, (struct sockaddr*)&a, sizeof(a)) != 0 || listen(l, 1) != 0) { ::close(l); return; }
				socklen_t alen = sizeof(a);
				getsockname(l, (struct sockaddr*)&a, &alen);
				cfd = socket(AF_INET, SOCK_STREAM, 0);
				if (client_rcvbuf > 0) setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &client_rcvbuf, sizeof(client_rcvbuf));
				if (connect(cfd, (struct sockaddr*)&a, sizeof(a)) != 0) { ::close(l); return; }
				sfd = accept(l, NULL, NULL);
				::close(l);
				if (sfd >= 0) fcntl(sfd, F_SETFL, fcntl(sfd, F_GETFL, 0) | O_NONBLOCK);	// as flared's accepted sockets
			}
			~tcp_pair()
			{
				if (cfd >= 0) ::close(cfd);
				if (sfd >= 0) ::close(sfd);
			}
		};

		// the server side of one request: reads it, answers it by `mode`
		struct reply_server {
			enum { stalled_body, big_normal_reply, big_terminal_reply, small_reply, get_like_reply };
			int mode;
			int window_ms;
			size_t big;
			int sfd;
			int write_result;
			int delay_ms;		// dispatch time: after the request is read, before the reply
			pthread_t th;
			bool started;
			reply_server(int m, int w, size_t b, int fd, int delay = 0) : mode(m), window_ms(w), big(b), sfd(fd), write_result(0), delay_ms(delay), started(false)
			{
				started = (pthread_create(&th, NULL, &reply_server::run, this) == 0);
			}
			~reply_server() { if (started) pthread_join(th, NULL); }
			static void* run(void* p)
			{
				reply_server* s = static_cast<reply_server*>(p);
				struct sockaddr_in in_addr;
				memset(&in_addr, 0, sizeof(in_addr));
				connection_tcp* t = new connection_tcp(s->sfd, in_addr);
				shared_connection c(t);
				t->set_read_timeout(8000);
				t->begin_request(s->window_ms);
				test_op_set op(c);
				if (s->mode == stalled_body) {
					if (op._parse_text_server_parameters() < 0 && c->request_deadline_expired()) {
						op._send_terminal_result(op::result_server_error, "request timeout");
					}
				} else {
					char* line = NULL;
					const int n = t->readline(&line);
					delete[] line;
					if (n <= 0) return NULL;
					if (s->delay_ms > 0) {
						usleep(s->delay_ms * 1000);
					}
					if (s->mode == get_like_reply) {
						// as op_get: header, value, END in separate writes; a
						// write that fails (the deadline) ends the reply, END
						// is never written after it
						const string value(s->big, 'x');
						char head[64];
						snprintf(head, sizeof(head), "VALUE a 0 %d\r\n", (int)s->big);
						if (t->write(head, strlen(head)) >= 0 && t->write(value.data(), value.size()) >= 0) {
							s->write_result = t->write("END\r\n", 5);
						} else {
							s->write_result = -1;
						}
					} else if (s->mode == big_normal_reply) {
						const string reply(s->big, 'x');
						s->write_result = t->write(reply.data(), reply.size());
					} else if (s->mode == big_terminal_reply) {
						const string message(s->big, 'x');
						op._send_terminal_result(op::result_server_error, message.c_str());
					} else {
						t->writeline("END");
					}
				}
				c->close();
				return NULL;
			}
		};

		// Tolerance of the "<= W" assertions, the only one: the client takes t0
		// before its first byte is written and the server stamps the arrival after
		// it is read, so the server's W ends this much later than t0 + W: the
		// loopback delivery (~0.1 ms), the wake of the polling server thread and
		// the poll granularity (1 ms) are each well under 10 ms, so 20 ms covers
		// them with a 2x margin. It is not a slack for the server's own work:
		// the reserve R (50 ms) is inside W.
		const uint64_t sched_tol_ms = 20;

		// the client sees the end of the connection (reset / hangup) without reading
		uint64_t wait_connection_end(int fd, int timeout_ms, bool& ended)
		{
			struct pollfd pfd;
			pfd.fd = fd;
			pfd.events = 0;		// POLLHUP / POLLERR are always reported
			pfd.revents = 0;
			const int n = poll(&pfd, 1, timeout_ms);
			ended = n > 0 && (pfd.revents & (POLLHUP | POLLERR)) != 0;
			return mono_ms();
		}

		// reads until EOF / error / timeout; true when the connection ended
		bool read_to_end(int fd, string& out, int timeout_ms)
		{
			const uint64_t until = mono_ms() + timeout_ms;
			char buf[8192];
			while (mono_ms() < until) {
				struct pollfd pfd;
				pfd.fd = fd;
				pfd.events = POLLIN;
				pfd.revents = 0;
				if (poll(&pfd, 1, 100) <= 0) continue;
				const ssize_t n = read(fd, buf, sizeof(buf));
				if (n == 0) return true;
				if (n < 0) return errno != EINTR && errno != EAGAIN;
				out.append(buf, n);
			}
			return false;
		}
	}

	void test_client_observes_the_request_timeout_error_within_w_of_its_first_byte()
	{
		tcp_pair pair(0, 0);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::stalled_body, 800, 0, pair.sfd);
		pair.sfd = -1;		// the server's connection owns it
		const uint64_t t0 = mono_ms();
		const string head = " key 0 0 10\r\n";		// the body never comes
		cut_assert_operator(write(pair.cfd, head.data(), head.size()), >, 0);
		string out;
		const bool ended = read_to_end(pair.cfd, out, 6000);
		const uint64_t took = mono_ms() - t0;
		cut_assert_true(ended);
		cut_assert_true(out.find("SERVER_ERROR request timeout") != string::npos, cut_message("got '%s'", out.c_str()));
		// the read deadline is arrival + W - R, so the error is not early either
		cut_assert_operator(took, >=, (uint64_t)(800 - connection::reply_reserve_ms - 20));
		cut_assert_operator(took, <=, 800 + sched_tol_ms, cut_message("client saw the end after %llu ms (W 800)", (unsigned long long)took));
	}

	void test_client_observes_the_end_within_w_when_w_is_not_above_the_reserve()
	{
		// W <= R: no reserve, the deadline is arrival + W and the reset at
		// arrival + W is the only end: the error may not get out, the end does
		const int w = connection::reply_reserve_ms - 10;
		cut_assert_equal_int(0, connection::reply_reserve_for(w));
		tcp_pair pair(0, 0);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::stalled_body, w, 0, pair.sfd);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string head = " key 0 0 10\r\n";
		cut_assert_operator(write(pair.cfd, head.data(), head.size()), >, 0);
		string out;
		const bool ended = read_to_end(pair.cfd, out, 6000);
		const uint64_t took = mono_ms() - t0;
		cut_assert_true(ended);
		cut_assert_operator(took, <=, (uint64_t)w + sched_tol_ms, cut_message("client saw the end after %llu ms (W %d)", (unsigned long long)took, w));
	}

	void test_client_that_stops_reading_a_normal_reply_is_reset_within_w_of_its_request()
	{
		// a tiny receive / send buffer and an 8 MB reply: the reply cannot be
		// taken, the server resets on its own at arrival + W (a reply is bounded
		// from the request, not from the last accepted byte)
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::big_normal_reply, 800, 8 * 1024 * 1024, pair.sfd);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		bool ended = false;
		const uint64_t t1 = wait_connection_end(pair.cfd, 6000, ended);
		cut_assert_true(ended);
		cut_assert_operator(t1 - t0, >=, (uint64_t)700);
		cut_assert_operator(t1 - t0, <=, 800 + sched_tol_ms, cut_message("client saw the end after %llu ms (W 800)", (unsigned long long)(t1 - t0)));
		pthread_join(srv.th, NULL);
		srv.started = false;
		cut_assert_equal_int(-1, srv.write_result);
	}

	namespace {
		// a client that does make progress, slowly: reads `chunk` bytes every
		// `pause_ms` until the connection ends; the time of the end and how it ended
		struct slow_reader_result {
			bool ended;
			bool reset;
			uint64_t end_ms;
			string data;
			slow_reader_result() : ended(false), reset(false), end_ms(0) { }
		};
		slow_reader_result read_slowly(int fd, int chunk, int pause_ms, int timeout_ms)
		{
			slow_reader_result r;
			const uint64_t until = mono_ms() + timeout_ms;
			char buf[8192];
			while (mono_ms() < until) {
				struct pollfd pfd;
				pfd.fd = fd;
				pfd.events = POLLIN;
				pfd.revents = 0;
				if (poll(&pfd, 1, 50) <= 0) continue;
				const ssize_t n = read(fd, buf, chunk < (int)sizeof(buf) ? chunk : (int)sizeof(buf));
				if (n > 0) {
					r.data.append(buf, n);
					usleep(pause_ms * 1000);
					continue;
				}
				if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
				r.ended = true;
				r.reset = n < 0 && errno == ECONNRESET;
				break;
			}
			r.end_ms = mono_ms();
			return r;
		}
	}

	void test_slow_but_progressing_reader_of_a_large_get_reply_is_reset_by_w_without_end()
	{
		// the reader takes 4 KB every 5 ms (it never stalls) but the 4 MB value
		// needs far more than W: the reply is cut at arrival + W by a reset, the
		// value is partial and END (written after the value) never follows it
		const size_t big = 4 * 1024 * 1024;
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::get_like_reply, 800, big, pair.sfd);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		const slow_reader_result r = read_slowly(pair.cfd, 4096, 5, 6000);
		cut_assert_true(r.ended);
		cut_assert_true(r.reset, cut_message("the end was not a reset"));
		cut_assert_operator(r.end_ms - t0, <=, 800 + sched_tol_ms, cut_message("client saw the end after %llu ms (W 800)", (unsigned long long)(r.end_ms - t0)));
		cut_assert_operator(r.data.size(), >, (size_t)0, cut_message("the reader made no progress"));
		cut_assert_operator(r.data.size(), <, big);
		cut_assert_true(r.data.find("END") == string::npos, cut_message("a partial value was followed by END"));
		pthread_join(srv.th, NULL);
		srv.started = false;
		cut_assert_equal_int(-1, srv.write_result);
	}

	void test_reply_after_a_dispatch_of_w_minus_r_still_ends_by_w()
	{
		// the dispatch used W - R (750 of 800 ms), the reply is large and read
		// slowly: it gets what is left of W, then the reset
		const int w = 800;
		const int dispatch = w - connection::reply_reserve_ms;
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::get_like_reply, w, 4 * 1024 * 1024, pair.sfd, dispatch);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		const slow_reader_result r = read_slowly(pair.cfd, 4096, 5, 6000);
		cut_assert_true(r.ended);
		cut_assert_operator(r.end_ms - t0, <=, (uint64_t)w + sched_tol_ms, cut_message("client saw the end after %llu ms (W %d)", (unsigned long long)(r.end_ms - t0), w));
		cut_assert_true(r.data.find("END") == string::npos);
		pthread_join(srv.th, NULL);
		srv.started = false;
		cut_assert_equal_int(-1, srv.write_result);
	}

	void test_small_reply_after_a_dispatch_of_w_minus_r_is_complete_by_w()
	{
		const int w = 800;
		tcp_pair pair(0, 0);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::small_reply, w, 0, pair.sfd, w - connection::reply_reserve_ms);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		string out;
		cut_assert_true(read_to_end(pair.cfd, out, 6000));
		const uint64_t took = mono_ms() - t0;
		cut_assert_equal_string("END\r\n", out.c_str());
		cut_assert_operator(took, <=, (uint64_t)w + sched_tol_ms, cut_message("reply after %llu ms (W %d)", (unsigned long long)took, w));
	}

	void test_window_off_does_not_cut_a_slow_progressing_reader()
	{
		// W = 0: the same slow reader gets the whole get reply, END included
		const size_t big = 1024 * 1024;
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::get_like_reply, 0, big, pair.sfd);
		pair.sfd = -1;
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		const slow_reader_result r = read_slowly(pair.cfd, 65536, 1, 30000);
		cut_assert_true(r.ended);
		cut_assert_false(r.reset);
		cut_assert_operator(r.data.size(), >=, big);
		cut_assert_equal_string("END\r\n", r.data.substr(r.data.size() - 5).c_str());
		pthread_join(srv.th, NULL);
		srv.started = false;
		cut_assert_equal_int(5, srv.write_result);
	}

	void test_terminal_error_to_a_client_that_stops_reading_is_reset_within_w_of_its_request()
	{
		// the send is blocked (tiny buffers, 8 MB error text, the client never
		// reads): the write deadline is arrival + W, nothing past it
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::big_terminal_reply, 800, 8 * 1024 * 1024, pair.sfd);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		bool ended = false;
		const uint64_t t1 = wait_connection_end(pair.cfd, 6000, ended);
		cut_assert_true(ended);
		cut_assert_operator(t1 - t0, >=, (uint64_t)700);
		cut_assert_operator(t1 - t0, <=, 800 + sched_tol_ms, cut_message("client saw the end after %llu ms (W 800)", (unsigned long long)(t1 - t0)));
	}

	void test_normal_reply_reaches_the_client_well_within_w()
	{
		tcp_pair pair(0, 0);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::small_reply, 2000, 0, pair.sfd);
		pair.sfd = -1;
		const uint64_t t0 = mono_ms();
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		string out;
		cut_assert_true(read_to_end(pair.cfd, out, 6000));
		const uint64_t took = mono_ms() - t0;
		cut_assert_equal_string("END\r\n", out.c_str());
		cut_assert_operator(took, <=, (uint64_t)(2000 - connection::reply_reserve_ms), cut_message("reply after %llu ms (W 2000)", (unsigned long long)took));
		cut_assert_operator(took, <, (uint64_t)500, cut_message("reply after %llu ms (W 2000)", (unsigned long long)took));
	}

	void test_window_off_does_not_cut_a_slow_reader()
	{
		// W = 0: nothing is bounded, a reader that starts late still gets the whole reply
		const size_t big = 2 * 1024 * 1024;
		tcp_pair pair(4096, 4096);
		cut_assert_operator(pair.sfd, >=, 0);
		reply_server srv(reply_server::big_normal_reply, 0, big, pair.sfd);
		pair.sfd = -1;
		const string req = "get a\r\n";
		cut_assert_operator(write(pair.cfd, req.data(), req.size()), >, 0);
		usleep(1500 * 1000);
		string out;
		cut_assert_true(read_to_end(pair.cfd, out, 20000));
		cut_assert_equal_int((int)big, (int)out.size());
		pthread_join(srv.th, NULL);
		srv.started = false;
		cut_assert_equal_int((int)big, srv.write_result);
	}


	void teardown()
	{
		delete stats_object;
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

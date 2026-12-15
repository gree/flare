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
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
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

	void teardown()
	{
		delete stats_object;
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

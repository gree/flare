/**
 *	test_op_repl_snapshot_request.cc
 *
 *	The standby's snapshot request on the reverse dial's control connection
 *	(op_repl_snapshot_request): its parameters, and that it means something only
 *	where the dialer installed a handler.
 */
#include <cppcutter.h>

#include "test_op.h"
#include "connection_iostream.h"

#include <app.h>
#include <op_repl_snapshot_request.h>

using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_op_repl_snapshot_request
{
	TEST_OP_CLASS_BEGIN(op_repl_snapshot_request)
	TEST_OP_CLASS_END;

	static int g_calls;
	static dial::snapshot_request g_seen;

	static bool accepting(const dial::snapshot_request& r, std::string&)
	{
		g_calls++;
		g_seen = r;
		return true;
	}

	static bool refusing(const dial::snapshot_request&, std::string& why)
	{
		g_calls++;
		why = "busy";
		return false;
	}

	void setup()
	{
		g_calls = 0;
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void teardown()
	{
		delete stats_object;
	}

	// the text parser took the command word: what is left of the line is the three parameters
	void test_parameters()
	{
		shared_connection c(new connection_sstream(" 2 9 a77-3\r\n"));
		test_op_repl_snapshot_request op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(2, op.get_request().partition);
		cut_assert_equal_int(9, static_cast<int>(op.get_request().session_gen));
		cut_assert_equal_string("a77-3", op.get_request().attempt_id.c_str());
	}

	void test_malformed_parameters()
	{
		const char* const bad[] = { "\r\n", " 2 9\r\n", " x 9 a\r\n", " 2 0 a\r\n", " 2 9 a b\r\n" };
		for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
			shared_connection c(new connection_sstream(bad[i]));
			test_op_repl_snapshot_request op(c);
			cut_assert_equal_int(-1, op._parse_text_server_parameters());
		}
	}

	// an ordinary client connection has no handler: the node never connects anywhere because a client asked
	void test_without_a_handler_it_is_refused()
	{
		shared_connection c(new connection_sstream(" 2 9 a1\r\n"));
		connection_sstream& cstr = dynamic_cast<connection_sstream&>(*c);
		test_op_repl_snapshot_request op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		cut_assert_equal_string("SERVER_ERROR not_a_dial_connection\r\n", cstr.get_output().c_str());
	}

	void test_the_handler_decides()
	{
		shared_connection c(new connection_sstream(" 2 9 a1\r\n"));
		connection_sstream& cstr = dynamic_cast<connection_sstream&>(*c);
		test_op_repl_snapshot_request op(c);
		op.set_handler(accepting);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		cut_assert_equal_string("OK\r\n", cstr.get_output().c_str());
		cut_assert_equal_int(1, g_calls);
		cut_assert_equal_int(2, g_seen.partition);
		cut_assert_equal_string("a1", g_seen.attempt_id.c_str());

		shared_connection c2(new connection_sstream(" 2 9 a2\r\n"));
		connection_sstream& cstr2 = dynamic_cast<connection_sstream&>(*c2);
		test_op_repl_snapshot_request op2(c2);
		op2.set_handler(refusing);
		cut_assert_equal_int(0, op2._parse_text_server_parameters());
		op2._run_server();
		cut_assert_equal_string("SERVER_ERROR busy\r\n", cstr2.get_output().c_str());
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

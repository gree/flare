/**
 *	test_op_repl_retired_ack.cc
 *
 *	The standby's ack of the old master's last position on the reverse dial's control connection
 *	(op_repl_retired_ack): its parameter, and that it means something only where the dialer installed
 *	a handler (a retiring master).
 */
#include <cppcutter.h>

#include "test_op.h"
#include "connection_iostream.h"

#include <app.h>
#include <op_repl_retired_ack.h>

using namespace gree::flare;

namespace test_op_repl_retired_ack
{
	TEST_OP_CLASS_BEGIN(op_repl_retired_ack)
	TEST_OP_CLASS_END;

	static int g_calls;
	static uint64_t g_seen;

	static bool accepting(uint64_t s, std::string&)
	{
		g_calls++;
		g_seen = s;
		return true;
	}

	static bool refusing(uint64_t, std::string& why)
	{
		g_calls++;
		why = "not_retiring";
		return false;
	}

	void setup()
	{
		g_calls = 0;
		g_seen = 0;
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void teardown()
	{
		delete stats_object;
	}

	// the text parser took the command word: what is left of the line is S
	void test_parameter()
	{
		shared_connection c(new connection_sstream(" 9001\r\n"));
		test_op_repl_retired_ack op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(9001, static_cast<int>(op.get_s()));
	}

	void test_malformed_parameter()
	{
		const char* const bad[] = { "\r\n", " 0\r\n", " x\r\n", " 5 6\r\n", " -3\r\n" };
		for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
			shared_connection c(new connection_sstream(bad[i]));
			test_op_repl_retired_ack op(c);
			cut_assert_equal_int(-1, op._parse_text_server_parameters());
		}
	}

	// an ordinary client connection has no handler: nothing ends a retiring because a client said so
	void test_without_a_handler_it_is_refused()
	{
		shared_connection c(new connection_sstream(" 9001\r\n"));
		connection_sstream& cstr = dynamic_cast<connection_sstream&>(*c);
		test_op_repl_retired_ack op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		cut_assert_equal_string("SERVER_ERROR not_a_dial_connection\r\n", cstr.get_output().c_str());
	}

	void test_the_handler_decides()
	{
		shared_connection c(new connection_sstream(" 9001\r\n"));
		connection_sstream& cstr = dynamic_cast<connection_sstream&>(*c);
		test_op_repl_retired_ack op(c);
		op.set_handler(accepting);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		cut_assert_equal_string("OK\r\n", cstr.get_output().c_str());
		cut_assert_equal_int(1, g_calls);
		cut_assert_equal_int(9001, static_cast<int>(g_seen));

		shared_connection c2(new connection_sstream(" 9001\r\n"));
		connection_sstream& cstr2 = dynamic_cast<connection_sstream&>(*c2);
		test_op_repl_retired_ack op2(c2);
		op2.set_handler(refusing);
		cut_assert_equal_int(0, op2._parse_text_server_parameters());
		op2._run_server();
		cut_assert_equal_string("SERVER_ERROR not_retiring\r\n", cstr2.get_output().c_str());
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

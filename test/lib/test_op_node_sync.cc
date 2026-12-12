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
 *	test_op_node_sync.cc
 *
 *	@author	Benjamin Surma <benjamin.surma@gree.net>
 */

#include <cppcutter.h>

#include "test_op.h"
#include "connection_iostream.h"

#include <app.h>
#include <op_node_sync.h>

using namespace gree::flare;

namespace test_op_node_sync
{
	TEST_OP_CLASS_BEGIN(op_node_sync, NULL)
		using gree::flare::op_node_sync::_fence_gen;
		using gree::flare::op_node_sync::_fence_hid;
	TEST_OP_CLASS_END;

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void test_parse_text_server_parameters_empty()
	{
		shared_connection c(new connection_sstream(std::string()));
		test_op_node_sync op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
	}

	void test_parse_text_server_parameters_garbage()
	{
		shared_connection c(new connection_sstream(" garbage\r\n"));
		test_op_node_sync op(c);
		cut_assert_equal_int(-1, op._parse_text_server_parameters());
	}

	// the 100 ms window: `node sync <version> <g> <hid>` names the leader
	// generation and the handover the map belongs to
	void test_parse_text_server_parameters_generation_and_hid()
	{
		shared_connection c(new connection_sstream(" 12 5 p0-a1-1\r\n"));
		test_op_node_sync op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(5, static_cast<int>(op._fence_gen));
		cut_assert_equal_string("p0-a1-1", op._fence_hid.c_str());
	}

	void test_parse_text_server_parameters_generation_without_a_handover()
	{
		shared_connection c(new connection_sstream(" 12 5 -\r\n"));
		test_op_node_sync op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_int(5, static_cast<int>(op._fence_gen));
		cut_assert_equal_string("", op._fence_hid.c_str());
	}

	void test_parse_text_server_parameters_generation_alone_is_an_error()
	{
		shared_connection c(new connection_sstream(" 12 5\r\n"));
		test_op_node_sync op(c);
		cut_assert_equal_int(-1, op._parse_text_server_parameters());
	}

	void test_parse_text_server_parameters_bad_generation_and_extra_words()
	{
		shared_connection c1(new connection_sstream(" 12 x p0\r\n"));
		test_op_node_sync op1(c1);
		cut_assert_equal_int(-1, op1._parse_text_server_parameters());
		shared_connection c2(new connection_sstream(" 12 5 p0 extra\r\n"));
		test_op_node_sync op2(c2);
		cut_assert_equal_int(-1, op2._parse_text_server_parameters());
		// the legacy line is unchanged: no generation
		shared_connection c3(new connection_sstream(" 12\r\n"));
		test_op_node_sync op3(c3);
		cut_assert_equal_int(0, op3._parse_text_server_parameters());
		cut_assert_equal_int(0, static_cast<int>(op3._fence_gen));
	}

	void teardown()
	{
		delete stats_object;
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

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
 *	test_op_prewarm.cc
 *
 *	`prewarm start` argument validation: every numeric argument is bounded at parse time
 *	(a rate of 2^54 used to wrap `rate * 1024` to 0 and SIGFPE flared).
 */

#include <cppcutter.h>

#include "test_op.h"
#include "connection_iostream.h"

#include <app.h>
#include <cache_prewarm.h>
#include <op_prewarm.h>

#include <stdint.h>
#include <stdio.h>
#include <string>

using namespace gree::flare;

namespace test_op_prewarm
{
	TEST_OP_CLASS_BEGIN(op_prewarm, NULL)
		EXPOSE(op_prewarm, _budget_mb);
		EXPOSE(op_prewarm, _deadline_ms);
		EXPOSE(op_prewarm, _rate_kbps);
		EXPOSE(op_prewarm, _error);
	TEST_OP_CLASS_END;

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	std::string num(uint64_t v)
	{
		char b[32];
		snprintf(b, sizeof(b), "%llu", (unsigned long long)v);
		return b;
	}

	// the reply of `prewarm start <args>` ("" = parsed fine and no CLIENT_ERROR)
	std::string reply(const std::string& args, int expect_parse = 0)
	{
		shared_connection c(new connection_sstream(" start " + args + "\r\n"));
		connection_sstream& cstr = dynamic_cast<connection_sstream&>(*c);
		test_op_prewarm op(c);
		cut_assert_equal_int(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) {
			return "ERROR";
		}
		op._run_server();
		return cstr.get_output();
	}

	bool rejected(const std::string& args)
	{
		return reply(args).find("CLIENT_ERROR prewarm_") == 0;
	}

	void test_accepts_zero_and_the_maximum_of_each_argument()
	{
		const std::string mb = num(cache_prewarm::kMaxBudgetMb);
		const std::string ms = num(cache_prewarm::kMaxDeadlineMs);
		const std::string kb = num(cache_prewarm::kMaxRateKbps);
		cut_assert_false(rejected("0 0 0"));
		cut_assert_false(rejected("0 0"));
		cut_assert_false(rejected(mb + " " + ms + " " + kb));
		cut_assert_false(rejected(mb + " 0 0"));
		cut_assert_false(rejected("0 " + ms + " 0"));
		cut_assert_false(rejected("0 0 " + kb));
		shared_connection c(new connection_sstream(" start " + mb + " " + ms + " " + kb + "\r\n"));
		test_op_prewarm op(c);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cppcut_assert_equal(cache_prewarm::kMaxBudgetMb, op._budget_mb);
		cppcut_assert_equal(cache_prewarm::kMaxDeadlineMs, op._deadline_ms);
		cppcut_assert_equal(cache_prewarm::kMaxRateKbps, op._rate_kbps);
		cut_assert_true(op._error.empty());
	}

	// max + 1, 2^54 (the wrapping rate), 2^63, 2^64 - 1, 2^64 and beyond: every argument, each in its position
	void test_rejects_above_the_maximum_in_every_argument()
	{
		const uint64_t maxs[3] = { cache_prewarm::kMaxBudgetMb, cache_prewarm::kMaxDeadlineMs, cache_prewarm::kMaxRateKbps };
		const char* names[3] = { "budget_mb", "deadline_ms", "rate_kbps" };
		for (int arg = 0; arg < 3; arg++) {
			const std::string bad[] = {
				num(maxs[arg] + 1), num(1ULL << 54), num(1ULL << 63), num(UINT64_MAX),
				"18446744073709551616", "99999999999999999999999999999", "000018446744073709551616"
			};
			for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
				std::string v[3] = { "1", "1", "1" };
				v[arg] = bad[i];
				const std::string r = reply(v[0] + " " + v[1] + " " + v[2]);
				const std::string want = std::string("CLIENT_ERROR prewarm_out_of_range ") + names[arg] + "\r\n";
				cppcut_assert_equal(want, r);
			}
		}
	}

	void test_rejects_malformed_values_in_every_argument()
	{
		const char* names[3] = { "budget_mb", "deadline_ms", "rate_kbps" };
		const char* bad[] = { "-1", "+1", "0x10", "1e3", "1.5", "abc", "1a", "-0", "\xff" };
		for (int arg = 0; arg < 3; arg++) {
			for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
				std::string v[3] = { "1", "1", "1" };
				v[arg] = bad[i];
				const std::string want = std::string("CLIENT_ERROR prewarm_bad_argument ") + names[arg] + "\r\n";
				cppcut_assert_equal(want, reply(v[0] + " " + v[1] + " " + v[2]));
			}
		}
		// leading zeros are plain digits
		cut_assert_false(rejected("0000000000000000000000000001 0000000000000000000000000002 0000000000000000000000000003"));
		// missing required arguments
		cppcut_assert_equal(std::string("CLIENT_ERROR prewarm_bad_argument budget_mb\r\n"), reply(""));
		cppcut_assert_equal(std::string("CLIENT_ERROR prewarm_bad_argument deadline_ms\r\n"), reply("5"));
	}

	void test_trailing_garbage_and_unknown_actions_are_errors()
	{
		reply("1 1 1 extra", -1);
		{
			shared_connection c(new connection_sstream(" bogus\r\n"));
			test_op_prewarm op(c);
			cut_assert_equal_int(-1, op._parse_text_server_parameters());
		}
		{
			shared_connection c(new connection_sstream(" status\r\n"));
			test_op_prewarm op(c);
			cut_assert_equal_int(0, op._parse_text_server_parameters());
		}
	}

	void teardown()
	{
		delete stats_object;
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

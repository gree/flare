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
 *	test_connection_limit.cc
 *
 *	max-connection: when a connection is refused, the descriptor limit it
 *	needs, the refusal counter and its Prometheus names.
 */
#include <cppcutter.h>

#include <string>

#include <app.h>
#include <connection_limit.h>
#include <metrics_formatter.h>
#include <stats.h>

using namespace std;
using namespace gree::flare;

namespace test_connection_limit
{
	static struct rlimit make(rlim_t cur, rlim_t max) {
		struct rlimit r;
		r.rlim_cur = cur;
		r.rlim_max = max;
		return r;
	}

	// a connection is refused exactly when the request threads reach the limit
	void test_is_at_limit()
	{
		cut_assert_false(connection_limit::is_at_limit(0, 128));
		cut_assert_false(connection_limit::is_at_limit(127, 128));
		cut_assert_true(connection_limit::is_at_limit(128, 128));
		cut_assert_true(connection_limit::is_at_limit(129, 128));
		// raising the limit (a reload) readmits at once
		cut_assert_false(connection_limit::is_at_limit(128, 4096));
		cut_assert_true(connection_limit::is_at_limit(4096, 4096));
		// a limit of 0 refuses everything
		cut_assert_true(connection_limit::is_at_limit(0, 0));
	}

	// the rule: two descriptors per connection and 16 for the rest
	void test_fd_needed()
	{
		cut_assert_equal_int(272, static_cast<int>(connection_limit::fd_needed(128)));
		cut_assert_equal_int(8208, static_cast<int>(connection_limit::fd_needed(4096)));
		cut_assert_equal_int(65552, static_cast<int>(connection_limit::fd_needed(32768)));
		// no 32 bit overflow for the largest max-connection
		cut_assert_true(connection_limit::fd_needed(4294967295u) > 4294967295u);
	}

	// a limit below the need is raised to it, the hard limit with it
	void test_nofile_raised_when_lower()
	{
		struct rlimit out = make(0, 0);
		cut_assert_true(connection_limit::nofile_to_set(make(256, 256), 4096, &out));
		cut_assert_equal_int(8208, static_cast<int>(out.rlim_cur));
		cut_assert_equal_int(8208, static_cast<int>(out.rlim_max));
		// a higher hard limit is kept
		cut_assert_true(connection_limit::nofile_to_set(make(256, 1048576), 4096, &out));
		cut_assert_equal_int(8208, static_cast<int>(out.rlim_cur));
		cut_assert_equal_int(1048576, static_cast<int>(out.rlim_max));
	}

	// a limit that is enough is never lowered, nor touched
	void test_nofile_never_lowered()
	{
		struct rlimit out = make(1, 1);
		cut_assert_false(connection_limit::nofile_to_set(make(1048576, 1048576), 4096, &out));
		cut_assert_false(connection_limit::nofile_to_set(make(8208, 8208), 4096, &out));
		cut_assert_false(connection_limit::nofile_to_set(make(RLIM_INFINITY, RLIM_INFINITY), 4096, &out));
		cut_assert_true(connection_limit::nofile_to_set(make(8207, 8207), 4096, &out));
	}

	// without the privilege to raise the hard limit: up to the hard limit, and how many connections that allows
	void test_nofile_to_hard()
	{
		struct rlimit out = make(0, 0);
		cut_assert_true(connection_limit::nofile_to_hard(make(1024, 4096), &out));
		cut_assert_equal_int(4096, static_cast<int>(out.rlim_cur));
		cut_assert_equal_int(4096, static_cast<int>(out.rlim_max));
		cut_assert_false(connection_limit::nofile_to_hard(make(4096, 4096), &out));
		cut_assert_false(connection_limit::nofile_to_hard(make(1024, RLIM_INFINITY), &out));
		cut_assert_equal_int(2040, static_cast<int>(connection_limit::connections_allowed_by_fd(4096)));
		cut_assert_equal_int(0, static_cast<int>(connection_limit::connections_allowed_by_fd(10)));
		// the inverse of fd_needed
		cut_assert_equal_int(4096, static_cast<int>(connection_limit::connections_allowed_by_fd(connection_limit::fd_needed(4096))));
	}

	// the refusal counter counts every refusal and nothing else
	void test_refused_counter()
	{
		stats s;
		cut_assert_equal_int(0, static_cast<int>(s.get_connections_refused()));
		s.increment_connections_refused();
		s.increment_connections_refused();
		cut_assert_equal_int(2, static_cast<int>(s.get_connections_refused()));
		// an accepted connection is not a refusal
		s.increment_total_connections();
		cut_assert_equal_int(2, static_cast<int>(s.get_connections_refused()));
	}

	// the names an alert reads
	void test_prometheus_names()
	{
		metrics_formatter::stats_list l;
		l.push_back(make_pair(string("connections_refused"), string("7")));
		l.push_back(make_pair(string("max_connection"), string("4096")));
		string out = metrics_formatter::format(l);
		cut_assert_true(out.find("# TYPE flare_node_connections_refused_total counter\n") != string::npos);
		cut_assert_true(out.find("flare_node_connections_refused_total 7\n") != string::npos);
		cut_assert_true(out.find("# TYPE flare_node_max_connection gauge\n") != string::npos);
		cut_assert_true(out.find("flare_node_max_connection 4096\n") != string::npos);
	}
}

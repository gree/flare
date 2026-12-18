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
 *	test_thread_pool.cc
 *
 *	@author	Benjamin Surma <benjamin.surma@gree.net>
 */

#include <cppcutter.h>

#include <app.h>
#include <thread_pool.h>
#include <option_limits.h>

using namespace gree::flare;

namespace test_thread_pool
{
	void setup() {
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	struct thread_pool_test : public thread_pool
	{
		AtomicCounter thread_idx;
		thread_pool_test():
			thread_idx(1),
			thread_pool(128, 128, &thread_idx) { }
		~thread_pool_test() { }

		using thread_pool::_index;
		using thread_pool::_global_map;
		using thread_pool::_pool;
	};

	void test_duplicate_thread_id_different_types() {
		// Preparation
		thread_pool_test pool;
		cut_assert_equal_int(1, pool._index->fetch());
		//	Put a dummy thread (Type 0, ID 1, ensuring collision) in the global map
		shared_thread dummy(new gree::flare::thread(&pool));
		dummy->setup(0, pool._index->fetch());
		pool._global_map[0][dummy->get_id()] = dummy;
		// Test
		// 	Fetch thread, ID should be != 1
		shared_thread thread = pool.get(1);
		::sleep(1); // Avoids memory corruption when pool is destroyed too early
		cut_assert_not_equal_int(dummy->get_id(), thread->get_id());
	}

	void test_duplicate_thread_id_same_type() {
		// Preparation
		thread_pool_test pool;
		cut_assert_equal_int(1, pool._index->fetch());
		//	Put a dummy thread (Type 0, ID 1, ensuring collision) in the global map
		shared_thread dummy(new gree::flare::thread(&pool));
		dummy->setup(0, pool._index->fetch());
		pool._global_map[0][dummy->get_id()] = dummy;
		// Test
		// 	Fetch thread, ID should be != 1
		shared_thread thread = pool.get(0);
		::sleep(1); // Avoids memory corruption when pool is destroyed too early
		cut_assert_not_equal_int(dummy->get_id(), thread->get_id());
	}

	// The pool and every thread object it handed out are kept for the life of the process: each
	// object has a real pthread that still refers to it and to the pool (a destroyed object, or a
	// destroyed pool, under a running pthread aborts the test binary).
	static std::vector<shared_thread>& all_threads = *new std::vector<shared_thread>();

	// how many of n finished threads the pool keeps for reuse (idle objects), the bound being
	// the pool's current max size
	static int finish_threads(thread_pool_test& pool, int n) {
		std::vector<shared_thread> ts;
		for (int i = 0; i < n; i++) {
			ts.push_back(pool.get(gree::flare::thread_pool::thread_type_request));
			all_threads.push_back(ts.back());
		}
		int kept = 0;
		for (int i = 0; i < n; i++) {
			bool is_pool = false;
			pool.clean(ts[i].get(), is_pool);
			if (is_pool) {
				kept++;
			}
		}
		return kept;
	}

	// thread-pool-size bounds the idle thread objects kept, nothing else
	void test_pool_keeps_at_most_max_pool_size() {
		thread_pool_test& pool = *new thread_pool_test();
		pool.set_max_pool_size(3);
		cut_assert_equal_int(3, finish_threads(pool, 8));
		cut_assert_equal_int(3, static_cast<int>(pool.get_pool_size()));
		::sleep(1);
	}

	// a reload (SIGHUP) applies thread-pool-size through set_max_pool_size: a larger value keeps
	// more idle objects from then on, a smaller one stops keeping more (the ones kept stay until used)
	void test_reload_applies_max_pool_size() {
		thread_pool_test& pool = *new thread_pool_test();
		pool.set_max_pool_size(2);
		cut_assert_equal_int(2, finish_threads(pool, 6));
		pool.set_max_pool_size(5);
		cut_assert_equal_int(5, static_cast<int>(pool.get_max_pool_size()));
		// the 6 threads taken first reuse the 2 kept ones; finishing them keeps 5 now
		cut_assert_equal_int(5, finish_threads(pool, 6));
		pool.set_max_pool_size(1);
		// 4 of the 5 kept are taken, 1 stays; at the smaller bound none of the 4 is kept
		cut_assert_equal_int(0, finish_threads(pool, 4));
		::sleep(1);
	}

	// the supported ranges of the three sizing options: 1..max accepted, 0, negative and max+1 refused
	// (an int32 near its limit reaches here from the ini and would size a table or keep threads)
	void test_option_limits_boundaries() {
		using gree::flare::option_limits;
		std::string err;
		cut_assert_true(option_limits::check_thread_pool_size(1, err));
		cut_assert_true(option_limits::check_thread_pool_size(option_limits::thread_pool_size_max, err));
		cut_assert_false(option_limits::check_thread_pool_size(0, err));
		cut_assert_false(option_limits::check_thread_pool_size(-1, err));
		cut_assert_false(option_limits::check_thread_pool_size(option_limits::thread_pool_size_max + 1, err));
		cut_assert_true(err.find("thread-pool-size") != std::string::npos);
		cut_assert_true(option_limits::check_proxy_concurrency(1, err));
		cut_assert_true(option_limits::check_proxy_concurrency(option_limits::proxy_concurrency_max, err));
		cut_assert_false(option_limits::check_proxy_concurrency(0, err));
		cut_assert_false(option_limits::check_proxy_concurrency(option_limits::proxy_concurrency_max + 1, err));
		cut_assert_true(err.find("proxy-concurrency") != std::string::npos);
		cut_assert_true(option_limits::check_mutex_slot(1, err));
		cut_assert_true(option_limits::check_mutex_slot(option_limits::mutex_slot_max, err));
		cut_assert_false(option_limits::check_mutex_slot(0, err));
		cut_assert_false(option_limits::check_mutex_slot(-1, err));
		cut_assert_false(option_limits::check_mutex_slot(option_limits::mutex_slot_max + 1, err));
		cut_assert_false(option_limits::check_mutex_slot(2147483647, err));
		cut_assert_true(err.find("mutex-slot") != std::string::npos);
		cut_assert_true(err.find("1048576") != std::string::npos);
		// a 64-bit value is not wrapped into range
		cut_assert_false(option_limits::check_mutex_slot(4294967296LL + 64, err));
	}

	void teardown()
	{
		delete stats_object;
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

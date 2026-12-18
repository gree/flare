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
 *	option_limits.h
 *
 *	Supported ranges of the options that size a resource at start or keep
 *	threads around: thread-pool-size, proxy-concurrency, mutex-slot.
 *	The maxima come from docs/design-thread-defaults.md ("Supported maxima");
 *	the CRD (spec.rocksdb.threadPoolSize / proxyConcurrency / mutexSlot) carries
 *	the same numbers, keep them in step.
 */
#ifndef	OPTION_LIMITS_H
#define	OPTION_LIMITS_H

#include <cstdio>
#include <string>

namespace gree {
namespace flare {

struct option_limits {
	// idle thread objects kept per pool (two pools): 2 x 1024 threads ~ 50 MiB, 2048 pids
	static const int thread_pool_size_max = 1024;
	// forwarding threads per destination node: 16 x 50 nodes = 800 threads
	static const int proxy_concurrency_max = 16;
	// 2^20 pthread_rwlock_t of 56 B = 56 MiB, filled in 27 ms at start
	static const int mutex_slot_max = 1048576;

	// true when 1 <= value <= max; otherwise err names the option, the value and the range
	static bool check(const char* name, long long value, int max, std::string& err) {
		if (value >= 1 && value <= max) {
			return true;
		}
		err = std::string(name) + " " + to_s(value) + " is out of range (1.." + to_s(max) + ")";
		return false;
	}

	static bool check_thread_pool_size(long long v, std::string& err) {
		return check("thread-pool-size", v, thread_pool_size_max, err);
	}
	static bool check_proxy_concurrency(long long v, std::string& err) {
		return check("proxy-concurrency", v, proxy_concurrency_max, err);
	}
	static bool check_mutex_slot(long long v, std::string& err) {
		return check("mutex-slot", v, mutex_slot_max, err);
	}

private:
	static std::string to_s(long long v) {
		char buf[32];
		snprintf(buf, sizeof(buf), "%lld", v);
		return std::string(buf);
	}
};

}	// namespace flare
}	// namespace gree

#endif	// OPTION_LIMITS_H

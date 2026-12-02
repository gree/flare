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
 *	test_external_follower.cc
 *
 *	server-side caps for external followers (external_follower_registry)
 */
#include <cppcutter.h>

#include "connection_iostream.h"

#include <app.h>
#include <external_follower.h>

using namespace gree::flare;

namespace test_external_follower
{
	static const char* const kExt = "203.0.113.10";
	static const char* const kExt2 = "203.0.113.11";
	static const char* const kInCluster = "10.1.2.3";

	external_follower_registry::config configured()
	{
		external_follower_registry::config c;
		c.peers = external_follower_registry::parse_peers(string(kExt) + ", " + kExt2);
		c.max_followers = 1;
		c.wal_max_batches = 100;
		c.wal_max_response_bytes = 1000;
		c.snapshot_max_concurrent = 1;
		c.snapshot_bwlimit_kbps = 500;
		return c;
	}

	void setup()
	{
		external_follower_registry::instance().reset();
	}

	void teardown()
	{
		external_follower_registry::instance().reset();
	}

	// 0 means "no limit": a negative value must be refused, never turned into 0
	void test_validate_limits_refuses_negative_values()
	{
		string err;
		cut_assert_true(external_follower_registry::validate_limits(0, 0, 0, err));
		cut_assert_true(external_follower_registry::validate_limits(1, 2, 1024, err));
		cut_assert_false(external_follower_registry::validate_limits(-1, 0, 0, err));
		cut_assert_true(err.find("max-followers") != string::npos);
		cut_assert_false(external_follower_registry::validate_limits(0, -1, 0, err));
		cut_assert_true(err.find("snapshot-max-concurrent") != string::npos);
		cut_assert_false(external_follower_registry::validate_limits(0, 0, -1, err));
		cut_assert_true(err.find("snapshot-bwlimit") != string::npos);
	}

	void test_parse_peers()
	{
		set<string> s = external_follower_registry::parse_peers(" 1.1.1.1,2.2.2.2 ,, 1.1.1.1;3.3.3.3 ");
		cppcut_assert_equal(static_cast<size_t>(3), s.size());
		cppcut_assert_equal(static_cast<size_t>(0), external_follower_registry::parse_peers("").size());
	}

	// a non-TCP connection has no peer address: never external
	void test_peer_address_of_non_tcp_connection()
	{
		shared_connection c(new connection_sstream(""));
		cut_assert_equal_string("", external_follower_registry::peer_address(c).c_str());
	}

	// DEFAULT (nothing configured): nobody is external, nothing is capped
	void test_default_changes_nothing()
	{
		external_follower_registry& r = external_follower_registry::instance();
		cut_assert_false(r.configured());
		cut_assert_false(r.is_external(kExt));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_not_external), static_cast<int>(r.admit(kExt, 1000)));
		uint64_t b = 0, y = 0;
		r.clamp_wal_request(kExt, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(0), b);
		cppcut_assert_equal(static_cast<uint64_t>(0), y);
		cut_assert_true(r.snapshot_begin(kExt));
		cppcut_assert_equal(static_cast<uint64_t>(777), r.snapshot_bwlimit_kbps(kExt, 777));
		cppcut_assert_equal(static_cast<size_t>(0), r.get_records().size());
	}

	// IN-CLUSTER replicas (a peer that is not listed) are unaffected by every cap
	void test_in_cluster_replica_is_unaffected()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		cut_assert_false(r.is_external(kInCluster));
		cut_assert_false(r.is_external(""));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_not_external), static_cast<int>(r.admit(kInCluster, 1000)));
		// the repair path asks for an unbounded stream and must keep getting it
		uint64_t b = 0, y = 0;
		r.clamp_wal_request(kInCluster, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(0), b);
		cppcut_assert_equal(static_cast<uint64_t>(0), y);
		b = 1000000; y = 1ULL << 40;
		r.clamp_wal_request(kInCluster, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(1000000), b);
		cppcut_assert_equal(static_cast<uint64_t>(1ULL << 40), y);
		// any number of snapshot serves is admitted by this layer, with the node's own bandwidth
		cut_assert_true(r.snapshot_begin(kInCluster));
		cut_assert_true(r.snapshot_begin(kInCluster));
		cppcut_assert_equal(static_cast<uint64_t>(0), r.snapshot_bwlimit_kbps(kInCluster, 0));
		cppcut_assert_equal(static_cast<uint64_t>(32768), r.snapshot_bwlimit_kbps(kInCluster, 32768));
		// and an external follower holding the only slot does not lock an in-cluster peer out
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kExt, 1000)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_not_external), static_cast<int>(r.admit(kInCluster, 1001)));
		cppcut_assert_equal(static_cast<size_t>(1), r.get_records().size());
	}

	// per-response caps: the client's own max_batches / max_bytes cannot exceed them
	void test_wal_response_caps_bind_the_client()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		uint64_t b = 0, y = 0;			// "unbounded" is cut to the caps
		r.clamp_wal_request(kExt, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(100), b);
		cppcut_assert_equal(static_cast<uint64_t>(1000), y);
		b = 1000000; y = 1ULL << 40;	// larger is cut
		r.clamp_wal_request(kExt, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(100), b);
		cppcut_assert_equal(static_cast<uint64_t>(1000), y);
		b = 10; y = 50;					// smaller is kept
		r.clamp_wal_request(kExt, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(10), b);
		cppcut_assert_equal(static_cast<uint64_t>(50), y);
	}

	// a cap that is 0 leaves that dimension alone
	void test_wal_cap_zero_means_no_cap()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = configured();
		c.wal_max_batches = 0;
		r.configure(c);
		uint64_t b = 0, y = 5000;
		r.clamp_wal_request(kExt, b, y);
		cppcut_assert_equal(static_cast<uint64_t>(0), b);
		cppcut_assert_equal(static_cast<uint64_t>(1000), y);
	}

	// at most max_followers distinct external followers at once
	void test_follower_limit()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kExt, 1000)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kExt, 1010)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_follower_limit), static_cast<int>(r.admit(kExt2, 1020)));
		// once the first has been silent for the active window, the slot is free
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok),
			static_cast<int>(r.admit(kExt2, 1010 + external_follower_registry::kActiveWindowSec + 1)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_follower_limit),
			static_cast<int>(r.admit(kExt, 1010 + external_follower_registry::kActiveWindowSec + 2)));
	}

	void test_follower_limit_zero_is_unlimited()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = configured();
		c.max_followers = 0;
		r.configure(c);
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kExt, 1000)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kExt2, 1000)));
	}

	// concurrent snapshot serves to external followers
	void test_snapshot_concurrency_cap()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = configured();
		c.max_followers = 2;
		r.configure(c);
		cut_assert_true(r.snapshot_begin(kExt));
		cut_assert_false(r.snapshot_begin(kExt2));		// over the cap
		cut_assert_false(r.snapshot_begin(kExt));
		r.snapshot_end(kExt, true, 10, 1);
		cut_assert_true(r.snapshot_begin(kExt2));		// slot released
		r.snapshot_end(kExt2, false, 5, 2);
	}

	// bandwidth: the smaller non-zero of the node cap and the external cap; a
	// node with no cap (0) is still bounded for an external follower
	void test_snapshot_bandwidth_cap()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		cppcut_assert_equal(static_cast<uint64_t>(500), r.snapshot_bwlimit_kbps(kExt, 0));
		cppcut_assert_equal(static_cast<uint64_t>(500), r.snapshot_bwlimit_kbps(kExt, 32768));
		cppcut_assert_equal(static_cast<uint64_t>(100), r.snapshot_bwlimit_kbps(kExt, 100));
		cppcut_assert_equal(static_cast<uint64_t>(32768), r.snapshot_bwlimit_kbps(kInCluster, 32768));
	}

	// stats: cursor, lag inputs, last contact, lsn_purged, snapshot count/bytes/time
	void test_records_for_stats()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		r.admit(kExt, 1000);
		r.note_wal_request(kExt, 40, 90, 1000);
		r.note_wal_request(kExt, 60, 100, 1005);
		r.note_lsn_purged(kExt);
		cut_assert_true(r.snapshot_begin(kExt));
		r.snapshot_end(kExt, true, 4096, 7);
		cut_assert_true(r.snapshot_begin(kExt));
		r.snapshot_end(kExt, false, 100, 3);
		r.note_wal_request(kInCluster, 1, 2, 1006);		// not recorded
		vector<external_follower_registry::record> v = r.get_records();
		cppcut_assert_equal(static_cast<size_t>(1), v.size());
		cut_assert_equal_string(kExt, v[0].peer.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(60), v[0].cursor_lsn);
		cppcut_assert_equal(static_cast<uint64_t>(100), v[0].source_lsn);
		cppcut_assert_equal(static_cast<time_t>(1005), v[0].last_contact);
		cppcut_assert_equal(static_cast<uint64_t>(2), v[0].wal_requests);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].lsn_purged);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].snapshot_count);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].snapshot_failed);
		cppcut_assert_equal(static_cast<uint64_t>(4196), v[0].snapshot_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(10), v[0].snapshot_seconds);
		cppcut_assert_equal(static_cast<uint64_t>(3), v[0].snapshot_last_seconds);
		cppcut_assert_equal(static_cast<unsigned>(0), v[0].snapshots_active);
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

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
#include <sstream>
#include <external_follower.h>
#include <connection_tcp.h>
#include <metrics_formatter.h>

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
		r.note_master(true);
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
		cppcut_assert_equal(static_cast<size_t>(2), r.get_records().size());	// both configured peers, not the in-cluster one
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
		r.note_master(true);
		r.admit(kExt, 1000);
		r.note_wal_request(kExt, 40, 90, 1000);
		r.note_wal_request(kExt, 60, 100, 1005);
		r.note_lsn_purged(kExt);
		cut_assert_true(r.snapshot_begin(kExt, 1006));
		r.snapshot_end(kExt, true, 4096, 7, 1006);
		cut_assert_true(r.snapshot_begin(kExt, 1006));
		r.snapshot_end(kExt, false, 100, 3, 1006);
		r.note_wal_request(kInCluster, 1, 2, 1006);		// not recorded
		vector<external_follower_registry::record> v = r.get_records();
		cppcut_assert_equal(static_cast<size_t>(2), v.size());
		cut_assert_equal_string(kExt, v[0].peer.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(60), v[0].cursor_lsn);
		cppcut_assert_equal(static_cast<uint64_t>(100), v[0].source_lsn);
		cppcut_assert_equal(static_cast<time_t>(1006), v[0].last_contact);	// a snapshot serve is contact
		cppcut_assert_equal(static_cast<uint64_t>(2), v[0].wal_requests);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].lsn_purged);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].snapshot_count);
		cppcut_assert_equal(static_cast<uint64_t>(1), v[0].snapshot_failed);
		cppcut_assert_equal(static_cast<uint64_t>(4196), v[0].snapshot_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(10), v[0].snapshot_seconds);
		cppcut_assert_equal(static_cast<uint64_t>(3), v[0].snapshot_last_seconds);
		cppcut_assert_equal(static_cast<unsigned>(0), v[0].snapshots_active);
	}
	// the /metrics text the master would serve for the registry at `now`
	static string rendered(time_t now)
	{
		metrics_formatter::stats_list st;
		st.push_back(make_pair(string("own_partition"), string("3")));
		st.push_back(make_pair(string("external_follower_master"), string(external_follower_registry::instance().is_master() ? "1" : "0")));
		st.push_back(make_pair(string("external_follower_snapshot_active"), string(external_follower_registry::instance().snapshot_active() ? "1" : "0")));
		vector<external_follower_registry::record> v = external_follower_registry::instance().get_records();
		ostringstream n;
		n << v.size();
		st.push_back(make_pair(string("external_followers"), n.str()));
		for (size_t i = 0; i < v.size(); i++) {
			vector<pair<string, uint64_t> > f = external_follower_registry::record_stats(v[i], now);
			for (size_t j = 0; j < f.size(); j++) {
				ostringstream o;
				o << f[j].second;
				st.push_back(make_pair("external_follower." + v[i].peer + "." + f[j].first, o.str()));
			}
		}
		return metrics_formatter::format(st);
	}

	static bool has(const string& out, const string& line)
	{
		return out.find(line + "\n") != string::npos;
	}

	static string series(const char* name, const char* peer)
	{
		return string("flare_node_external_follower_") + name + "{partition=\"3\",follower=\"" + peer + "\"} ";
	}

	// right after start, before any contact: every configured peer is exported as never contacted
	void test_metrics_right_after_start_without_contact()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		const string out = rendered(1000);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(out, series("ever_contacted", kExt2) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt2) + "0"));
		cut_assert_true(has(out, "flare_node_external_followers 2"));
		cut_assert_false(has(out, series("ever_contacted", kInCluster) + "0"));
	}

	// a peer that never contacts: the age runs from the configuration and keeps growing
	void test_metrics_never_contacted_age_grows()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		cut_assert_true(has(rendered(1000 + 600), series("last_contact_age_seconds", kExt) + "600"));
		cut_assert_true(has(rendered(1000 + 600), series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(rendered(1000 + 7200), series("last_contact_age_seconds", kExt) + "7200"));
		// one peer connecting does not hide the other
		r.admit(kExt, 1100);
		const string out = rendered(1700);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "1"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "600"));
		cut_assert_true(has(out, series("ever_contacted", kExt2) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt2) + "700"));
	}

	// contact, then the follower stops: the age counts from the last contact
	void test_metrics_contact_then_stop()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		r.admit(kExt, 1500);
		r.note_wal_request(kExt, 40, 90, 1500);
		string out = rendered(1503);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "1"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "3"));
		out = rendered(1500 + 900);
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "900"));
		cut_assert_true(has(out, series("lag_lsn", kExt) + "50"));
	}

	// master flared restart: records are rebuilt from the configuration, so the
	// peers are never-contacted again and nothing of the old contact is shown
	void test_metrics_master_restart_resets_contact()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		r.admit(kExt, 1500);
		r.note_wal_request(kExt, 40, 90, 1500);
		r.note_lsn_purged(kExt);
		cut_assert_true(has(rendered(1501), series("ever_contacted", kExt) + "1"));
		r.reset();							// the process restarts ...
		cppcut_assert_equal(static_cast<size_t>(0), r.get_records().size());
		r.configure(configured(), 2000);
		r.note_master(true, 2000);	// ... and reads its configuration again
		const string out = rendered(2010);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "10"));
		cut_assert_true(has(out, series("cursor_lsn", kExt) + "0"));
		cut_assert_true(has(out, series("wal_requests_total", kExt) + "0"));
		cut_assert_true(has(out, series("lsn_purged_total", kExt) + "0"));
		cut_assert_true(has(out, series("ever_contacted", kExt2) + "0"));
	}
	// a replica (not master) exports no per-peer series, only the node gauges
	void test_replica_exports_no_peer_series()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);			// never master
		cppcut_assert_equal(static_cast<size_t>(0), r.get_records().size());
		const string out = rendered(1000 + 7200);
		cut_assert_true(has(out, "flare_node_external_follower_master 0"));
		cut_assert_true(has(out, "flare_node_external_follower_snapshot_active 0"));
		cut_assert_true(has(out, "flare_node_external_followers 0"));
		cut_assert_false(out.find("flare_node_external_follower_ever_contacted") != string::npos);
		cut_assert_false(out.find("flare_node_external_follower_last_contact_age_seconds") != string::npos);
	}

	// promotion starts the untouched clock at 0, even after a long uptime
	void test_promotion_starts_clock_from_zero()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(false, 1000);
		const time_t promoted = 1000 + 86400;		// a day later
		r.note_master(true, promoted);
		string out = rendered(promoted + 5);
		cut_assert_true(has(out, "flare_node_external_follower_master 1"));
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "5"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt2) + "5"));
		// still master: a repeated notification does not restart the clock
		r.note_master(true, promoted + 100);
		cut_assert_true(has(rendered(promoted + 120), series("last_contact_age_seconds", kExt) + "120"));
	}

	// a promotion forgets the previous term's contact but keeps the counters
	void test_promotion_resets_contact_keeps_counters()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		r.note_wal_request(kExt, 40, 90, 1100);
		r.note_master(false, 1200);
		cppcut_assert_equal(static_cast<size_t>(0), r.get_records().size());
		r.note_master(true, 5000);
		const string out = rendered(5010);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "10"));
		cut_assert_true(has(out, series("wal_requests_total", kExt) + "1"));
	}

	// a lag of the previous term is not shown after a re-promotion: the
	// positions are forgotten until the follower asks the new master
	void test_promotion_forgets_previous_term_lag()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		r.admit(kExt, 1100);
		r.note_wal_request(kExt, 100, 500100, 1100);		// far behind in the old term
		cut_assert_true(has(rendered(1101), series("lag_lsn", kExt) + "500000"));
		r.note_master(false, 1200);
		r.note_master(true, 5000);							// re-promoted, not contacted yet
		string out = rendered(5010);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));
		cut_assert_true(has(out, series("lag_lsn", kExt) + "0"));
		cut_assert_true(has(out, series("cursor_lsn", kExt) + "0"));
		cut_assert_true(has(out, series("source_lsn", kExt) + "0"));
		// contact again: the lag is the one observed in this term
		r.admit(kExt, 5020);
		r.note_wal_request(kExt, 7000, 7040, 5020);
		out = rendered(5021);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "1"));
		cut_assert_true(has(out, series("lag_lsn", kExt) + "40"));
	}

	// a demotion removes the series
	void test_demotion_removes_series()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		cut_assert_true(has(rendered(1010), series("ever_contacted", kExt) + "0"));
		r.note_master(false, 1020);
		const string out = rendered(1030);
		cut_assert_true(has(out, "flare_node_external_follower_master 0"));
		cut_assert_false(out.find(series("ever_contacted", kExt)) != string::npos);
	}

	// while a snapshot is served the age is 0 and a never-contacted peer
	// is "contacted"; after it ends the age counts from the end
	void test_snapshot_counts_as_contact()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured(), 1000);
		r.note_master(true, 1000);
		cut_assert_true(r.snapshot_begin(kExt, 1100));
		string out = rendered(1100 + 3600);			// an hour into the serve
		cut_assert_true(has(out, "flare_node_external_follower_snapshot_active 1"));
		cut_assert_true(has(out, series("ever_contacted", kExt) + "1"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "0"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt2) + "3700"));	// the other peer is unaffected
		r.snapshot_end(kExt, true, 1000, 3600, 1100 + 3600);
		out = rendered(1100 + 3600 + 30);
		cut_assert_true(has(out, "flare_node_external_follower_snapshot_active 0"));
		cut_assert_true(has(out, series("ever_contacted", kExt) + "1"));
		cut_assert_true(has(out, series("last_contact_age_seconds", kExt) + "30"));
	}

	// {{{ reverse dial (docs/WAL_STANDBY_FOLLOW.md): the master's connection to a registered standby
	static const char* const kDial = "203.0.113.10:12131";
	static const char* const kDial2 = "203.0.113.10:12132";

	static external_follower_registry::config dialing()
	{
		external_follower_registry::config c = configured();
		c.dial_labels.insert(kDial);
		return c;
	}

	// dial_connected / dial_failures exist only for a peer this master dials, and follow the connection
	void test_dial_metrics_for_a_dialed_peer_only()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(dialing(), 1000);
		r.note_master(true, 1000);
		string out = rendered(1010);
		cut_assert_true(has(out, series("dial_connected", kDial) + "0"));
		cut_assert_true(has(out, series("dial_failures_total", kDial) + "0"));
		cut_assert_false(out.find(series("dial_connected", kExt2)) != string::npos);	// a pull peer has no dial series
		r.note_dial(kDial, true);
		cut_assert_true(has(rendered(1011), series("dial_connected", kDial) + "1"));
		r.note_dial_failure(kDial);
		r.note_dial_failure(kDial);
		out = rendered(1012);
		cut_assert_true(has(out, series("dial_connected", kDial) + "0"));		// a failed dial is not connected
		cut_assert_true(has(out, series("dial_failures_total", kDial) + "2"));
		r.note_dial(kDial, true);
		r.note_dials_closed();
		cut_assert_true(has(rendered(1013), series("dial_connected", kDial) + "0"));
		// not configured, not recorded
		r.note_dial(kInCluster, true);
		r.note_dial_failure(kInCluster);
		cut_assert_false(rendered(1014).find(kInCluster) != string::npos);
		// a demotion hides the series like every other
		r.note_master(false, 1020);
		cut_assert_false(rendered(1021).find(series("dial_connected", kDial)) != string::npos);
	}

	// the dial is removed from the configuration: the peer goes on as a pull peer with no dial series
	void test_removing_the_dial_removes_its_series()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(dialing(), 1000);
		r.note_master(true, 1000);
		r.note_dial(kDial, true);
		cut_assert_true(has(rendered(1001), series("dial_connected", kDial) + "1"));
		r.configure(configured(), 1002);
		const string out = rendered(1003);
		cut_assert_false(out.find(series("dial_connected", kDial)) != string::npos);
		cut_assert_true(has(out, series("ever_contacted", kExt) + "0"));		// the bare address is a pull peer again
		cut_assert_false(out.find(series("ever_contacted", kDial)) != string::npos);
	}

	// a connection the master opened is counted under the dial destination (what the registration names),
	// not under the address a NAT shows; the caps of an external follower apply to it
	void test_a_dialed_connection_is_counted_as_its_destination()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(dialing(), 1000);
		connection_tcp* t = new connection_tcp("203.0.113.99", 12131);
		t->set_dial_label(kDial);
		shared_connection c(t);
		cut_assert_equal_string(kDial, external_follower_registry::peer_address(c).c_str());
		cut_assert_true(r.is_external(external_follower_registry::peer_address(c)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kDial, 1000)));
		// the second configured follower is over max-followers (1) while the first is active
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_follower_limit), static_cast<int>(r.admit(kExt2, 1001)));
		// without the label the peer is whatever the socket says (here: nothing, not accepted)
		shared_connection plain(new connection_tcp("203.0.113.99", 12131));
		cut_assert_equal_string("", external_follower_registry::peer_address(plain).c_str());	// not an accepted connection: no peer
	}

	// TWO standby processes on one host (two dial destinations, one address): each has its own record,
	// series and limit slot -- the master no longer counts them as one follower by the address
	void test_two_processes_on_one_host_are_two_followers()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = dialing();
		c.dial_labels.insert(kDial2);
		c.max_followers = 2;
		r.configure(c, 1000);
		r.note_master(true, 1000, 0);
		// the bare address of a dialed host is not a record of its own (it would be a peer that never contacts)
		string out = rendered(1010);
		cut_assert_true(has(out, series("ever_contacted", kDial) + "0"));
		cut_assert_true(has(out, series("ever_contacted", kDial2) + "0"));
		cut_assert_false(out.find(series("ever_contacted", kExt)) != string::npos);
		cut_assert_true(has(out, series("ever_contacted", kExt2) + "0"));
		// both are external, admitted as two followers; a third distinct one is over the limit of 2
		cut_assert_true(r.is_external(kDial));
		cut_assert_true(r.is_external(kDial2));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kDial, 1010)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kDial2, 1010)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_follower_limit), static_cast<int>(r.admit(kExt2, 1011)));
		// what one process asks and what is served to it are recorded under its own destination
		r.note_wal_request(kDial, 100, 150, 1012);
		r.note_wal_request(kDial2, 7, 9, 1012);
		r.note_dial(kDial, true);
		r.note_dial_failure(kDial2);
		out = rendered(1013);
		cut_assert_true(has(out, series("cursor_lsn", kDial) + "100"));
		cut_assert_true(has(out, series("cursor_lsn", kDial2) + "7"));
		cut_assert_true(has(out, series("lag_lsn", kDial) + "50"));
		cut_assert_true(has(out, series("lag_lsn", kDial2) + "2"));
		cut_assert_true(has(out, series("dial_connected", kDial) + "1"));
		cut_assert_true(has(out, series("dial_connected", kDial2) + "0"));
		cut_assert_true(has(out, series("dial_failures_total", kDial) + "0"));
		cut_assert_true(has(out, series("dial_failures_total", kDial2) + "1"));
		// the snapshot concurrency and the retiring are per destination too
		r.note_retire_begin(kDial);
		r.note_retire_end(kDial, "acked", 10, true);
		r.note_retire_end(kDial2, "deadline", 20, true);
		const vector<external_follower_registry::retire_record> rets = r.get_retire_records();
		cppcut_assert_equal(static_cast<size_t>(2), rets.size());
		for (size_t i = 0; i < rets.size(); i++) {
			if (rets[i].peer == kDial) {
				cppcut_assert_equal(static_cast<uint64_t>(1), rets[i].acked);
				cppcut_assert_equal(static_cast<uint64_t>(0), rets[i].deadline);
			} else {
				cut_assert_equal_string(kDial2, rets[i].peer.c_str());
				cppcut_assert_equal(static_cast<uint64_t>(1), rets[i].deadline);
			}
		}
	}

	// A standby process that follows another partition than this master's (every master dials every process of
	// the host): its series is not exported by this master -- it would alert as a follower that never contacts --
	// until the master's term starts again or the destination is adopted. It is not a dial failure either.
	void test_a_process_of_another_partition_is_not_a_missing_follower()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = dialing();
		c.dial_labels.insert(kDial2);
		r.configure(c, 1000);
		r.note_master(true, 1000, 0);
		cut_assert_true(has(rendered(1010), series("ever_contacted", kDial2) + "0"));		// not known yet: exported
		r.note_dial_unserved(kDial2);
		string out = rendered(1011);
		cut_assert_false(out.find(series("ever_contacted", kDial2)) != string::npos);
		cut_assert_false(out.find(series("dial_failures_total", kDial2)) != string::npos);
		cut_assert_true(has(out, series("ever_contacted", kDial) + "0"));					// the process that serves it is
		cut_assert_true(has(out, series("dial_failures_total", kDial) + "0"));
		// adopted: exported again
		r.note_dial(kDial2, true);
		cut_assert_true(has(rendered(1012), series("dial_connected", kDial2) + "1"));
		// a new term asks again
		r.note_dial(kDial2, false);
		r.note_dial_unserved(kDial2);
		cut_assert_false(rendered(1013).find(series("ever_contacted", kDial2)) != string::npos);
		r.note_master(false, 1014);
		r.note_master(true, 1015, 1);
		cut_assert_true(has(rendered(1016), series("ever_contacted", kDial2) + "0"));
		// not a configured destination: nothing is recorded
		r.note_dial_unserved(kInCluster);
		cut_assert_false(rendered(1017).find(kInCluster) != string::npos);
	}

	// one process of the two is over a limit of ONE follower: the other host process is refused, not merged into it
	void test_the_follower_limit_counts_destinations_not_addresses()
	{
		external_follower_registry& r = external_follower_registry::instance();
		external_follower_registry::config c = dialing();
		c.dial_labels.insert(kDial2);
		c.max_followers = 1;
		r.configure(c, 1000);
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kDial, 1000)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_follower_limit), static_cast<int>(r.admit(kDial2, 1001)));
		cppcut_assert_equal(static_cast<int>(external_follower_registry::admit_ok), static_cast<int>(r.admit(kDial, 1002)));
	}

	void test_label_host()
	{
		cut_assert_equal_string("10.0.0.5", external_follower_registry::label_host("10.0.0.5:12131").c_str());
		cut_assert_equal_string("10.0.0.5", external_follower_registry::label_host("10.0.0.5").c_str());
	}

	// the dialer is told every time this node becomes or stops being a master, with its partition
	static int g_calls;
	static bool g_last_master;
	static int g_last_partition;
	static void listener(bool master, int partition)
	{
		g_calls++;
		g_last_master = master;
		g_last_partition = partition;
	}

	void test_the_master_listener_hears_the_partition()
	{
		external_follower_registry& r = external_follower_registry::instance();
		g_calls = 0;
		r.set_master_listener(listener);
		r.note_master(true, 1000, 4);
		cppcut_assert_equal(1, g_calls);
		cut_assert_true(g_last_master);
		cppcut_assert_equal(4, g_last_partition);
		r.note_master(false, 1001, 4);
		cppcut_assert_equal(2, g_calls);
		cut_assert_false(g_last_master);
		cppcut_assert_equal(-1, g_last_partition);			// a node that is not a master serves no partition
		r.note_master(true, 1002);							// master of no active partition: not dialable
		cppcut_assert_equal(-1, g_last_partition);
		r.set_master_listener(external_follower_registry::master_listener());
		r.note_master(true, 1003, 4);
		cppcut_assert_equal(3, g_calls);
	}
	// }}}

	// the live numbers of the transfer being served: set during it, reset per transfer and at its end;
	// snapshot_bytes keeps its meaning (a total that grows when a serve ends)
	void test_snapshot_live_numbers()
	{
		external_follower_registry& r = external_follower_registry::instance();
		r.configure(configured());
		r.note_master(true);
		cut_assert_true(r.snapshot_begin(kExt, 2000));
		r.snapshot_offer(kExt, 5000);
		r.snapshot_progress(kExt, 1200);
		vector<external_follower_registry::record> v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(1200), v[0].snapshot_sent_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(5000), v[0].snapshot_total_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(2000), v[0].snapshot_started_unix);
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_bytes);			// the counter moves at the end only
		r.snapshot_progress(kExt, 0, 2500);		// inside a CRC pass: nothing sent yet
		v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_sent_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(2500), v[0].snapshot_checked_bytes);
		r.snapshot_progress(kExt, 3400, 5000);
		v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(3400), v[0].snapshot_sent_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(5000), v[0].snapshot_checked_bytes);
		bool seen = false, checked_seen = false;
		const vector<pair<string, uint64_t> > f = external_follower_registry::record_stats(v[0], 2001);
		for (size_t i = 0; i < f.size(); i++) {
			if (f[i].first == "snapshot_sent_bytes") { cppcut_assert_equal(static_cast<uint64_t>(3400), f[i].second); seen = true; }
			if (f[i].first == "snapshot_total_bytes") { cppcut_assert_equal(static_cast<uint64_t>(5000), f[i].second); }
			if (f[i].first == "snapshot_checked_bytes") { cppcut_assert_equal(static_cast<uint64_t>(5000), f[i].second); checked_seen = true; }
			if (f[i].first == "snapshot_started_seconds") { cppcut_assert_equal(static_cast<uint64_t>(2000), f[i].second); }
		}
		cut_assert_true(seen);
		cut_assert_true(checked_seen);
		r.snapshot_end(kExt, true, 5000, 9, 2009);
		v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_sent_bytes);		// nothing in flight any more
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_checked_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_total_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_started_unix);
		cppcut_assert_equal(static_cast<uint64_t>(5000), v[0].snapshot_bytes);
		// the next transfer starts from zero, a failed one too
		cut_assert_true(r.snapshot_begin(kExt, 3000));
		v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_sent_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(3000), v[0].snapshot_started_unix);
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_checked_bytes);
		r.snapshot_progress(kExt, 77, 90);
		r.snapshot_end(kExt, false, 77, 1, 3001);
		v = r.get_records();
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_sent_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(0), v[0].snapshot_checked_bytes);
		cppcut_assert_equal(static_cast<uint64_t>(5077), v[0].snapshot_bytes);
		// not an external peer: nothing recorded
		r.snapshot_offer(kInCluster, 10);
		r.snapshot_progress(kInCluster, 10);
		r.snapshot_progress(kInCluster, 10, 10);
		cppcut_assert_equal(static_cast<size_t>(2), r.get_records().size());
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

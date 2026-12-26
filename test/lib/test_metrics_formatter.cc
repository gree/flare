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
 *	test_metrics_formatter.cc
 *
 *	memcached stats -> Prometheus text format translation
 */
#include <cppcutter.h>

#include <metrics_formatter.h>

using namespace std;
using namespace gree::flare;

namespace test_metrics_formatter
{
	metrics_formatter::stats_list stats;

	void setup() {
		stats.clear();
	}

	void teardown() {
	}

	void push(const char* key, const char* value) {
		stats.push_back(make_pair(string(key), string(value)));
	}

	bool contains(const string& haystack, const string& needle) {
		return haystack.find(needle) != string::npos;
	}

	void test_is_numeric() {
		cut_assert_true(metrics_formatter::is_numeric("0"));
		cut_assert_true(metrics_formatter::is_numeric("15829896"));
		cut_assert_true(metrics_formatter::is_numeric("10.962023"));		// rusage timeval
		cut_assert_true(metrics_formatter::is_numeric("-1"));
		cut_assert_false(metrics_formatter::is_numeric(""));
		cut_assert_false(metrics_formatter::is_numeric("-"));
		cut_assert_false(metrics_formatter::is_numeric("1.3.4"));			// version string
		cut_assert_false(metrics_formatter::is_numeric("1."));
		cut_assert_false(metrics_formatter::is_numeric(".5"));
		cut_assert_false(metrics_formatter::is_numeric("abc"));
		cut_assert_false(metrics_formatter::is_numeric("12a"));
	}

	// gauge/counter mapping keeps the exact original digits (no float
	// round-trip: 8-digit curr_items must survive verbatim)
	void test_gauges_verbatim() {
		push("curr_items", "15829896");
		push("bytes", "3128429267");
		push("uptime", "202");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "# TYPE memcached_current_items gauge\n"));
		cut_assert_true(contains(out, "memcached_current_items 15829896\n"));
		cut_assert_true(contains(out, "memcached_current_bytes 3128429267\n"));
		cut_assert_true(contains(out, "# TYPE memcached_uptime_seconds counter\n"));
		cut_assert_true(contains(out, "memcached_uptime_seconds 202\n"));
	}

	void test_commands_hit_miss() {
		push("get_hits", "10");
		push("get_misses", "4");
		push("cas_hits", "1");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "# TYPE memcached_commands_total counter\n"));
		cut_assert_true(contains(out, "memcached_commands_total{command=\"get\",status=\"hit\"} 10\n"));
		cut_assert_true(contains(out, "memcached_commands_total{command=\"get\",status=\"miss\"} 4\n"));
		cut_assert_true(contains(out, "memcached_commands_total{command=\"cas\",status=\"hit\"} 1\n"));
	}

	// set = cmd_set - (cas_hits + cas_misses + cas_badval), matching flare_exporter
	void test_derived_set_excludes_cas() {
		push("cmd_set", "100");
		push("cas_hits", "5");
		push("cas_misses", "3");
		push("cas_badval", "2");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "memcached_commands_total{command=\"set\",status=\"hit\"} 90\n"));
	}

	// copy retention monitoring: why a rebuild stopped, parked / in flight,
	// and the bytes the kept copies take
	void test_rebuild_blocked_and_retained_metrics() {
		push("rebuild_blocked", "no_space");
		push("rebuild_parked", "1");
		push("rebuild_in_flight", "0");
		push("rocksdb_retained_copies", "2");
		push("rocksdb_retained_bytes", "4096");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_rebuild_blocked_info{reason=\"no_space\"} 1\n"));
		cut_assert_true(contains(out, "flare_node_rebuild_parked 1\n"));
		cut_assert_true(contains(out, "flare_node_rebuild_in_flight 0\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_retained_copies 2\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_retained_bytes 4096\n"));
		stats.clear();
		push("rebuild_blocked", "");
		cut_assert_false(contains(metrics_formatter::format(stats), "rebuild_blocked_info"));
	}

	// a node the map made master that refuses to serve as one: exported as a
	// confirmed refusal (0 / 1); the restored-copy flag passes through too
	void test_promotion_refused_and_restored_unverified() {
		push("promotion_refused", "1");
		push("rocksdb_restored_unverified", "1");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_promotion_refused 1\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_restored_unverified 1\n"));
		stats.clear();
		push("promotion_refused", "0");
		cut_assert_true(contains(metrics_formatter::format(stats), "flare_node_promotion_refused 0\n"));
		stats.clear();
		cut_assert_false(contains(metrics_formatter::format(stats), "flare_node_promotion_refused"));
	}

	void test_version_label() {
		push("version", "1.3.4");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flared_version{version=\"1.3.4\"} 1\n"));
	}

	void test_flared_gauges() {
		push("node_map_version", "12884902097");
		push("total_thread_queue", "0");
		push("rusage_user", "10.962023");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flared_node_map_version 12884902097\n"));
		cut_assert_true(contains(out, "flared_thread_queue_total 0\n"));
		cut_assert_true(contains(out, "flared_process_user_cpu_seconds_total 10.962023\n"));
	}

	// Replica writes the master gave up forwarding — silent divergence until
	// the replica reconstructs, so it must be visible for alerting.
	void test_proxy_write_dropped_gauge() {
		push("proxy_write_dropped", "7");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_proxy_write_dropped 7\n"));
	}

	// the drain gate's counters reach Prometheus (review of 10f5f57)
	void test_proxy_write_drain_counters() {
		push("proxy_write_in_flight", "3");
		push("proxy_write_failed", "2");
		push("proxy_write_skipped", "5");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_proxy_write_in_flight 3\n"));
		cut_assert_true(contains(out, "flare_node_proxy_write_failed 2\n"));
		cut_assert_true(contains(out, "flare_node_proxy_write_skipped 5\n"));
	}

	void test_proxy_write_held_counters() {
		push("proxy_write_held", "7");
		push("proxy_write_held_ms_max", "4100");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_proxy_write_held 7\n"));
		cut_assert_true(contains(out, "flare_node_proxy_write_held_ms_max 4100\n"));
		push("requests_in_progress", "2");
		out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_requests_in_progress 2\n"));
	}

	// data-dir usage (statvfs): the tmpfs-RAM truth that container-level
	// memory metrics miss — must reach /metrics for the dashboards.
	void test_data_dir_usage_gauges() {
		push("data_dir_used_bytes", "3340763136");
		push("data_dir_capacity_bytes", "8589934592");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_data_dir_used_bytes 3340763136\n"));
		cut_assert_true(contains(out, "flare_node_data_dir_capacity_bytes 8589934592\n"));
	}

	// every rocksdb_* stat passes through without a per-key allowlist, so new
	// flared stats show up in /metrics automatically
	void test_rocksdb_passthrough() {
		push("rocksdb_wal_fallback_to_dump", "0");
		push("rocksdb_snapshot_bootstrap", "1");
		push("rocksdb_expire_reaped", "265");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_rocksdb_wal_fallback_to_dump 0\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_snapshot_bootstrap 1\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_expire_reaped 265\n"));
	}

	// the write-stall stats: *_total are counters (rate() of the stall
	// micros), the rest gauges
	void test_write_stall_stats_types() {
		push("rocksdb_write_stall_micros_total", "1500000");
		push("rocksdb_cf_default_stall_stops_total", "3");
		push("rocksdb_cf_default_l0_files", "36");
		push("rocksdb_write_stopped", "1");
		push("rocksdb_live_wal_bytes", "402653184");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "# TYPE flare_node_rocksdb_live_wal_bytes gauge\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_live_wal_bytes 402653184\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_rocksdb_write_stall_micros_total counter\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_write_stall_micros_total 1500000\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_rocksdb_cf_default_stall_stops_total counter\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_cf_default_stall_stops_total 3\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_rocksdb_cf_default_l0_files gauge\n"));
		cut_assert_true(contains(out, "flare_node_rocksdb_cf_default_l0_files 36\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_rocksdb_write_stopped gauge\n"));
	}

	// non-numeric values must never leak into a sample line (Prometheus
	// rejects the whole scrape on a malformed sample)
	void test_non_numeric_skipped() {
		push("curr_items", "garbage");
		push("rocksdb_wal_enabled", "true");
		string out = metrics_formatter::format(stats);
		cut_assert_false(contains(out, "garbage"));
		cut_assert_false(contains(out, "true"));
		cut_assert_false(contains(out, "memcached_current_items"));
	}

	void test_absent_stats_emit_nothing() {
		string out = metrics_formatter::format(stats);
		cut_assert_equal_string("", out.c_str());
	}

	// EV-15: the replica's own follow state, lag and source
	void test_repl_follow_metrics() {
		push("repl_follow_enabled", "1");
		push("repl_follow_source", "m-0.svc:12121");
		push("repl_follow_source_epoch", "3:ab\"c");
		push("repl_follow_state", "following");
		push("repl_applied_lsn", "900");
		push("repl_source_lsn", "1000");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_repl_follow_enabled 1\n"));
		cut_assert_true(contains(out, "flare_node_repl_applied_lsn 900\n"));
		cut_assert_true(contains(out, "flare_node_repl_follow_lag 100\n"));
		cut_assert_true(contains(out, "flare_node_repl_follow_info{state=\"following\",source=\"m-0.svc:12121\",epoch=\"3:ab\\\"c\"} 1\n"));
	}

	// an applied position ahead of the reported source never yields a negative lag
	void test_repl_follow_lag_never_negative() {
		push("repl_applied_lsn", "1200");
		push("repl_source_lsn", "1000");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_repl_follow_lag 0\n"));
	}
	// per-external-follower stats: labelled by partition and follower, one
	// header per metric, dotted peer addresses kept whole
	void test_external_follower_metrics() {
		push("own_partition", "2");
		push("external_followers", "2");
		push("external_follower_master", "1");
		push("external_follower_snapshot_active", "1");
		push("external_follower.10.0.0.5.cursor_lsn", "900");
		push("external_follower.10.0.0.5.lag", "100");
		push("external_follower.10.0.0.5.last_contact_age_sec", "7");
		push("external_follower.10.0.0.5.snapshot_count", "1");
		push("external_follower.fd00::5.cursor_lsn", "5");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_external_followers 2\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_master 1\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_snapshot_active 1\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_cursor_lsn{partition=\"2\",follower=\"10.0.0.5\"} 900\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_cursor_lsn{partition=\"2\",follower=\"fd00::5\"} 5\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_lag_lsn{partition=\"2\",follower=\"10.0.0.5\"} 100\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_last_contact_age_seconds{partition=\"2\",follower=\"10.0.0.5\"} 7\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_snapshots_total{partition=\"2\",follower=\"10.0.0.5\"} 1\n"));
		cut_assert_equal_int(1, static_cast<int>(out.find("# TYPE flare_node_external_follower_cursor_lsn gauge\n") != string::npos));
		cut_assert_equal_int(out.find("# TYPE flare_node_external_follower_cursor_lsn"), static_cast<int>(out.rfind("# TYPE flare_node_external_follower_cursor_lsn")));
	}

	// no external follower configured: nothing is emitted; unknown partition is -1
	void test_external_follower_absent_and_unknown_partition() {
		push("rocksdb_corrupted", "0");
		cut_assert_false(contains(metrics_formatter::format(stats), "external_follower"));
		push("external_follower.1.2.3.4.lag", "3");
		cut_assert_true(contains(metrics_formatter::format(stats), "flare_node_external_follower_lag_lsn{partition=\"-1\",follower=\"1.2.3.4\"} 3\n"));
	}

	// the live numbers of the transfer being served are gauges (snapshot_bytes_total stays a counter)
	void test_external_follower_snapshot_live_gauges() {
		push("own_partition", "2");
		push("external_follower.10.0.0.5.snapshot_sent_bytes", "1234");
		push("external_follower.10.0.0.5.snapshot_checked_bytes", "2345");
		push("external_follower.10.0.0.5.snapshot_total_bytes", "9999");
		push("external_follower.10.0.0.5.snapshot_started_seconds", "1700000000");
		push("external_follower.10.0.0.5.snapshot_bytes", "55");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "flare_node_external_follower_snapshot_sent_bytes{partition=\"2\",follower=\"10.0.0.5\"} 1234\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_snapshot_total_bytes{partition=\"2\",follower=\"10.0.0.5\"} 9999\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_snapshot_started_seconds{partition=\"2\",follower=\"10.0.0.5\"} 1700000000\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_external_follower_snapshot_sent_bytes gauge\n"));
		cut_assert_true(contains(out, "flare_node_external_follower_snapshot_checked_bytes{partition=\"2\",follower=\"10.0.0.5\"} 2345\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_external_follower_snapshot_checked_bytes gauge\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_external_follower_snapshot_bytes_total counter\n"));
	}

	// concurrent seed, receiving side of an in-cluster rebuild: the spool, the reader's lag, the aborts by reason
	void test_seed_receive_metrics() {
		push("seed_spool_bytes", "4096");
		push("seed_reader_lag_seconds", "2");
		push("seed_aborted_total.seed_wal_lost", "3");
		push("seed_aborted_total.no_space", "1");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "# TYPE flare_node_seed_spool_bytes gauge\nflare_node_seed_spool_bytes 4096\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_seed_reader_lag_seconds gauge\nflare_node_seed_reader_lag_seconds 2\n"));
		cut_assert_true(contains(out, "flare_node_seed_aborted_total{reason=\"seed_wal_lost\"} 3\n"));
		cut_assert_true(contains(out, "flare_node_seed_aborted_total{reason=\"no_space\"} 1\n"));
		cut_assert_equal_int(out.find("# TYPE flare_node_seed_aborted_total"), static_cast<int>(out.rfind("# TYPE flare_node_seed_aborted_total")));
		// a node with no reader and no abort emits none of them
		stats.clear();
		push("rocksdb_corrupted", "0");
		string none = metrics_formatter::format(stats);
		cut_assert_false(contains(none, "seed_spool"));
		cut_assert_false(contains(none, "seed_aborted"));
	}

	// concurrent seed, serving side: the pin, the timeouts and the busy refusals by class
	void test_seed_serve_metrics() {
		push("snapshot_serve_pin_seconds", "12");
		push("seed_attach_timeout_total", "3");
		push("snapshot_serve_slot_busy_total.in_cluster", "4");
		push("snapshot_serve_slot_busy_total.external", "0");
		push("seed_reader_slices_total", "9");
		string out = metrics_formatter::format(stats);
		cut_assert_true(contains(out, "# TYPE flare_node_snapshot_serve_pin_seconds gauge\nflare_node_snapshot_serve_pin_seconds 12\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_seed_attach_timeout_total counter\nflare_node_seed_attach_timeout_total 3\n"));
		cut_assert_true(contains(out, "flare_node_snapshot_serve_slot_busy_total{class=\"in_cluster\"} 4\n"));
		cut_assert_true(contains(out, "flare_node_snapshot_serve_slot_busy_total{class=\"external\"} 0\n"));
		cut_assert_true(contains(out, "# TYPE flare_node_seed_reader_slices_total counter\n"));
		cut_assert_equal_int(out.find("# TYPE flare_node_snapshot_serve_slot_busy_total"), static_cast<int>(out.rfind("# TYPE flare_node_snapshot_serve_slot_busy_total")));
		// a node without the stats emits none of them
		stats.clear();
		push("rocksdb_corrupted", "0");
		cut_assert_false(contains(metrics_formatter::format(stats), "snapshot_serve"));
	}
}
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

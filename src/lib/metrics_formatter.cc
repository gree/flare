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
 *	metrics_formatter.cc
 *
 *	implementation of gree::flare::metrics_formatter
 */
#include "metrics_formatter.h"

#include <stdio.h>
#include <stdlib.h>

using namespace std;

namespace gree {
namespace flare {

namespace {

struct stat_mapping {
	const char* stat_key;
	const char* metric_name;
	const char* prom_type;
};

// memcached-origin stats under the standard prometheus/memcached_exporter
// names, so community memcached Grafana dashboards are drop-in
const stat_mapping memcached_gauges[] = {
	{ "curr_items",        "memcached_current_items",       "gauge"   },
	{ "bytes",             "memcached_current_bytes",       "gauge"   },
	{ "limit_maxbytes",    "memcached_limit_bytes",         "gauge"   },
	{ "curr_connections",  "memcached_current_connections", "gauge"   },
	{ "total_connections", "memcached_connections_total",   "counter" },
	{ "total_items",       "memcached_items_total",         "counter" },
	{ "bytes_read",        "memcached_read_bytes_total",    "counter" },
	{ "bytes_written",     "memcached_written_bytes_total", "counter" },
	{ "evictions",         "memcached_items_evicted_total", "counter" },
	{ "uptime",            "memcached_uptime_seconds",      "counter" },
	{ "time",              "memcached_time_seconds",        "gauge"   },
};

struct command_mapping {
	const char* stat_key;
	const char* command;
	const char* status;
};

// hit/miss-style stats -> memcached_commands_total{command,status}
const command_mapping memcached_commands[] = {
	{ "get_hits",      "get",    "hit"    },
	{ "get_misses",    "get",    "miss"   },
	{ "delete_hits",   "delete", "hit"    },
	{ "delete_misses", "delete", "miss"   },
	{ "incr_hits",     "incr",   "hit"    },
	{ "incr_misses",   "incr",   "miss"   },
	{ "decr_hits",     "decr",   "hit"    },
	{ "decr_misses",   "decr",   "miss"   },
	{ "touch_hits",    "touch",  "hit"    },
	{ "touch_misses",  "touch",  "miss"   },
	{ "cas_hits",      "cas",    "hit"    },
	{ "cas_misses",    "cas",    "miss"   },
	{ "cas_badval",    "cas",    "badval" },
};

// flared-specific numeric stats under flared_* (wire-compatible with
// flare_exporter); rusage_user/system are timeval strings "sec.usec" which
// pass the numeric check and are emitted verbatim as fixed-point seconds
const stat_mapping flared_gauges[] = {
	{ "node_map_version",   "flared_node_map_version",                 "gauge"   },
	{ "count_cap",          "flared_count_cap",                        "gauge"   },
	{ "durable_count_ready",       "flare_node_durable_count_ready",       "gauge"   },
	{ "curr_items_exact",          "flare_node_curr_items_exact",         "gauge"   },
	{ "live_count_fault_total",    "flare_node_live_count_fault_total",   "counter" },
	{ "live_count_emitted_total",  "flare_node_live_count_emitted_total", "counter" },
	{ "proxy_write_dropped",     "flare_node_proxy_write_dropped",     "counter" },
	// connections closed at once because max-connection was reached, and the
	// limit itself (the alert compares memcached_current_connections to it)
	{ "connections_refused",     "flare_node_connections_refused_total", "counter" },
	{ "max_connection",          "flare_node_max_connection",          "gauge"   },
	// in-cluster forwards to replicas: queued now (gauge) and answered with a
	// refusal / with "already newer" (counters); the drain gate reads them
	{ "proxy_write_in_flight",   "flare_node_proxy_write_in_flight",   "gauge"   },
	{ "proxy_write_failed",      "flare_node_proxy_write_failed",      "counter" },
	{ "proxy_write_skipped",     "flare_node_proxy_write_skipped",     "counter" },
	{ "proxy_write_refused_rebuilding", "flare_node_proxy_write_refused_rebuilding", "counter" },
	// forwards that waited out an unanswering replica (L12 hold) and the
	// longest such wait (msec)
	{ "proxy_write_held",        "flare_node_proxy_write_held",        "counter" },
	{ "proxy_write_held_ms_max", "flare_node_proxy_write_held_ms_max", "gauge"   },
	// client requests being executed now (a graceful stop waits for 0)
	{ "requests_in_progress",    "flare_node_requests_in_progress",    "gauge"   },
	// writes waiting for their partition to get a master (planned handover)
	{ "writes_waiting_for_master", "flare_node_writes_waiting_for_master", "gauge" },
	{ "master_waits_ok",         "flare_node_master_waits_ok",         "counter" },
	{ "master_waits_timeout",    "flare_node_master_waits_timeout",    "counter" },
	// 1 = the node map makes this node a master but it REFUSES to serve as one
	// (a copy it knows is unfit, or a restored copy of another partition):
	// writes to its partition fail. A confirmed refusal, read from the node
	// itself; an unreachable node is not this (no sample: `up` says it).
	{ "promotion_refused",       "flare_node_promotion_refused",       "gauge"   },
	{ "reconstruction_started",   "flare_node_reconstruction_started_total",   "counter" },
	{ "reconstruction_completed", "flare_node_reconstruction_completed_total", "counter" },
	{ "reconstruction_failed",    "flare_node_reconstruction_failed_total",    "counter" },
	{ "reconstruction_current_id",      "flare_node_reconstruction_current_id",      "gauge" },
	{ "reconstruction_last_success_id", "flare_node_reconstruction_last_success_id", "gauge" },
	{ "data_dir_used_bytes",     "flare_node_data_dir_used_bytes",     "gauge"   },
	{ "data_dir_capacity_bytes", "flare_node_data_dir_capacity_bytes", "gauge"   },
	// concurrent seed, serving side (docs/design-concurrent-seed.md §4, §8): how long file deletions have been pinned
	// for a seed (the longest pin held now, else the last one), the attach windows that timed out, the refusals for
	// space, and the attached WAL readers
	{ "snapshot_serve_pin_seconds",   "flare_node_snapshot_serve_pin_seconds",   "gauge"   },
	{ "snapshot_serve_pins_held",     "flare_node_snapshot_serve_pins_held",     "gauge"   },
	{ "snapshot_serve_space_busy_total", "flare_node_snapshot_serve_space_busy_total", "counter" },
	{ "seed_attach_open",             "flare_node_seed_attach_open",             "gauge"   },
	{ "seed_attach_timeout_total",    "flare_node_seed_attach_timeout_total",    "counter" },
	{ "seed_reader_slices_total",     "flare_node_seed_reader_slices_total",     "counter" },
	{ "seed_reader_batches_total",    "flare_node_seed_reader_batches_total",    "counter" },
	{ "seed_reader_bytes_total",      "flare_node_seed_reader_bytes_total",      "counter" },
	{ "seed_reader_attached_total",   "flare_node_seed_reader_attached_total",   "counter" },
	{ "seed_reader_unknown_total",    "flare_node_seed_reader_unknown_total",    "counter" },
	// concurrent seed, receiving side of the in-cluster rebuild (design §8)
	{ "seed_spool_bytes",             "flare_node_seed_spool_bytes",             "gauge"   },
	{ "seed_reader_lag_seconds",      "flare_node_seed_reader_lag_seconds",      "gauge"   },
	{ "total_thread_queue", "flared_thread_queue_total",               "gauge"   },
	{ "malloc_in_use_bytes", "flared_malloc_in_use_bytes",             "gauge"   },
	{ "malloc_free_bytes",   "flared_malloc_free_bytes",               "gauge"   },
	{ "malloc_arena_bytes",  "flared_malloc_arena_bytes",              "gauge"   },
	{ "rusage_user",        "flared_process_user_cpu_seconds_total",   "counter" },
	{ "rusage_system",      "flared_process_system_cpu_seconds_total", "counter" },
};

// per-external-follower stats ("external_follower.<peer>.<field>") ->
// flare_node_external_follower_*{partition,follower}. The peer is the part
// between the prefix and the LAST '.', so dotted IPv4 addresses work. The set
// of peers is bounded by external-follower-peers (the master only records
// listed peers), so the label cardinality is too.
const stat_mapping external_follower_fields[] = {
	{ "cursor_lsn",            "flare_node_external_follower_cursor_lsn",             "gauge"   },
	{ "source_lsn",            "flare_node_external_follower_source_lsn",             "gauge"   },
	{ "lag",                   "flare_node_external_follower_lag_lsn",                "gauge"   },
	{ "last_contact_age_sec",  "flare_node_external_follower_last_contact_age_seconds", "gauge" },
	{ "ever_contacted",        "flare_node_external_follower_ever_contacted",         "gauge"   },
	{ "wal_requests",          "flare_node_external_follower_wal_requests_total",     "counter" },
	{ "wal_refused",           "flare_node_external_follower_wal_refused_total",      "counter" },
	{ "lsn_purged",            "flare_node_external_follower_lsn_purged_total",       "counter" },
	{ "snapshot_count",        "flare_node_external_follower_snapshots_total",        "counter" },
	{ "snapshot_failed",       "flare_node_external_follower_snapshots_failed_total", "counter" },
	{ "snapshot_refused",      "flare_node_external_follower_snapshots_refused_total", "counter" },
	{ "snapshot_bytes",        "flare_node_external_follower_snapshot_bytes_total",   "counter" },
	{ "snapshot_seconds",      "flare_node_external_follower_snapshot_seconds_total", "counter" },
	{ "snapshot_last_seconds", "flare_node_external_follower_snapshot_last_seconds",  "gauge"   },
	{ "snapshot_sent_bytes",   "flare_node_external_follower_snapshot_sent_bytes",    "gauge"   },
	{ "snapshot_checked_bytes", "flare_node_external_follower_snapshot_checked_bytes", "gauge"  },
	{ "snapshot_total_bytes",  "flare_node_external_follower_snapshot_total_bytes",   "gauge"   },
	{ "snapshot_started_seconds", "flare_node_external_follower_snapshot_started_seconds", "gauge" },
	// reverse dial: exported only for a peer this master dials
	{ "dial_connected",        "flare_node_external_follower_dial_connected",         "gauge"   },
	{ "dial_failures",         "flare_node_external_follower_dial_failures_total",    "counter" },
};

// the tail drain of a demoted master ("external_follower_retire.<peer>.<field>"); labelled by the dial destination only
// (the old master is no longer a master of its partition)
const stat_mapping external_follower_retire_fields[] = {
	{ "retiring",              "flare_node_external_follower_retiring",               "gauge"   },
	{ "started",               "flare_node_external_follower_retire_started_total",   "counter" },
	{ "acked",                 "flare_node_external_follower_retire_acked_total",     "counter" },
	{ "deadline",              "flare_node_external_follower_retire_deadline_total",  "counter" },
	{ "pin_bytes",             "flare_node_external_follower_retire_pin_bytes_total", "counter" },
	{ "lsn_gap",               "flare_node_external_follower_retire_lsn_gap_total",   "counter" },
	{ "conn_error",            "flare_node_external_follower_retire_conn_error_total", "counter" },
	{ "other",                 "flare_node_external_follower_retire_other_total",     "counter" },
	{ "limit_exceeded",        "flare_node_external_follower_retire_limit_exceeded_total", "counter" },
	{ "last_ms",               "flare_node_external_follower_retire_last_ms",         "gauge"   },
};

void append_header(string& out, const string& name, const char* prom_type) {
	out += "# HELP " + name + " flared stat\n";
	out += "# TYPE " + name + " " + prom_type + "\n";
}

// Prometheus label values: escape backslash, double quote and newline.
string label_escape(const string& v) {
	string r;
	r.reserve(v.size());
	for (string::size_type i = 0; i < v.size(); i++) {
		char c = v[i];
		if (c == '\\') { r += "\\\\"; }
		else if (c == '"') { r += "\\\""; }
		else if (c == '\n') { r += "\\n"; }
		else { r += c; }
	}
	return r;
}

}	// anonymous namespace

// {{{ public methods
bool metrics_formatter::is_numeric(const string& s) {
	if (s.empty()) {
		return false;
	}
	string::size_type i = 0;
	if (s[0] == '-') {
		i = 1;
		if (s.size() == 1) {
			return false;
		}
	}
	bool seen_dot = false;
	bool seen_digit = false;
	for (; i < s.size(); i++) {
		char c = s[i];
		if (c == '.') {
			if (seen_dot || !seen_digit || i + 1 >= s.size()) {
				return false;
			}
			seen_dot = true;
		} else if (c >= '0' && c <= '9') {
			seen_digit = true;
		} else {
			return false;
		}
	}
	return seen_digit;
}

string metrics_formatter::format(const stats_list& stats) {
	string out;
	out.reserve(4096);

	for (size_t i = 0; i < sizeof(memcached_gauges) / sizeof(memcached_gauges[0]); i++) {
		const stat_mapping& m = memcached_gauges[i];
		const string* v = _lookup(stats, m.stat_key);
		if (v && is_numeric(*v)) {
			append_header(out, m.metric_name, m.prom_type);
			_append_sample(out, m.metric_name, "", *v);
		}
	}

	bool command_header = false;
	for (size_t i = 0; i < sizeof(memcached_commands) / sizeof(memcached_commands[0]); i++) {
		const command_mapping& m = memcached_commands[i];
		const string* v = _lookup(stats, m.stat_key);
		if (v && is_numeric(*v)) {
			if (!command_header) {
				append_header(out, "memcached_commands_total", "counter");
				command_header = true;
			}
			_append_sample(out, "memcached_commands_total",
					string("command=\"") + m.command + "\",status=\"" + m.status + "\"", *v);
		}
	}
	// set = cmd_set - (cas_hits + cas_misses + cas_badval), matching
	// flare_exporter (cmd_set counts CAS operations too; the cas breakdown is
	// emitted above)
	const string* cmd_set = _lookup(stats, "cmd_set");
	if (cmd_set && is_numeric(*cmd_set)) {
		long long set_count = atoll(cmd_set->c_str());
		const char* cas_keys[] = { "cas_hits", "cas_misses", "cas_badval" };
		for (size_t i = 0; i < 3; i++) {
			const string* cas = _lookup(stats, cas_keys[i]);
			if (cas && is_numeric(*cas)) {
				set_count -= atoll(cas->c_str());
			}
		}
		if (!command_header) {
			append_header(out, "memcached_commands_total", "counter");
			command_header = true;
		}
		char buf[32];
		snprintf(buf, sizeof(buf), "%lld", set_count);
		_append_sample(out, "memcached_commands_total", "command=\"set\",status=\"hit\"", buf);
	}

	// flared_version{version}: constant 1, version carried as a label
	const string* version = _lookup(stats, "version");
	if (version) {
		append_header(out, "flared_version", "gauge");
		_append_sample(out, "flared_version", "version=\"" + *version + "\"", "1");
	}

	for (size_t i = 0; i < sizeof(flared_gauges) / sizeof(flared_gauges[0]); i++) {
		const stat_mapping& m = flared_gauges[i];
		const string* v = _lookup(stats, m.stat_key);
		if (v && is_numeric(*v)) {
			append_header(out, m.metric_name, m.prom_type);
			_append_sample(out, m.metric_name, "", *v);
		}
	}

	// storage/replication/backup extras: pass through EVERY rocksdb_* stat as
	// flare_node_rocksdb_* so new flared stats (reaper, snapshot bootstrap, ...)
	// are exported without touching this table again
	for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
		if (it->first.compare(0, 8, "rocksdb_") == 0 && is_numeric(it->second)) {
			string name = "flare_node_" + it->first;
			// a stat named *_total only ever grows (write stall counts and
			// micros): a counter, so rate() / increase() read it right
			const size_t n = it->first.size();
			const bool cumulative = n > 6 && it->first.compare(n - 6, 6, "_total") == 0;
			append_header(out, name, cumulative ? "counter" : "gauge");
			_append_sample(out, name, "", it->second);
		}
	}

	// copy retention: why a staged rebuild stopped (absent = not blocked),
	// and whether it is parked / running (design §9, §10)
	{
		const string* blocked = _lookup(stats, "rebuild_blocked");
		if (blocked != NULL && !blocked->empty()) {
			append_header(out, "flare_node_rebuild_blocked_info", "gauge");
			_append_sample(out, "flare_node_rebuild_blocked_info", "reason=\"" + label_escape(*blocked) + "\"", "1");
		}
		const char* passthrough[] = { "rebuild_parked", "rebuild_in_flight" };
		for (size_t i = 0; i < sizeof(passthrough) / sizeof(passthrough[0]); i++) {
			const string* v = _lookup(stats, passthrough[i]);
			if (v != NULL && is_numeric(*v)) {
				const string name = string("flare_node_") + passthrough[i];
				append_header(out, name, "gauge");
				_append_sample(out, name, "", *v);
			}
		}
	}

	// continuous replication, follower side (SAF-10 / EV-15): this replica's
	// own follow state, so operations compare each replica with its source
	// instead of inferring from cluster-wide counts. Numeric repl_* stats
	// pass through as flare_node_repl_*; the lag and the state/source/epoch
	// strings are derived below.
	for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
		if (it->first.compare(0, 5, "repl_") == 0 && is_numeric(it->second)) {
			string name = "flare_node_" + it->first;
			append_header(out, name, "gauge");
			_append_sample(out, name, "", it->second);
		}
	}
	{
		const string* applied = _lookup(stats, "repl_applied_lsn");
		const string* source = _lookup(stats, "repl_source_lsn");
		if (applied != NULL && source != NULL && is_numeric(*applied) && is_numeric(*source)
				&& applied->find('.') == string::npos && source->find('.') == string::npos
				&& (*applied)[0] != '-' && (*source)[0] != '-') {
			unsigned long long a = strtoull(applied->c_str(), NULL, 10);
			unsigned long long sv = strtoull(source->c_str(), NULL, 10);
			char buf[32];
			snprintf(buf, sizeof(buf), "%llu", sv > a ? sv - a : 0ULL);
			append_header(out, "flare_node_repl_follow_lag", "gauge");
			_append_sample(out, "flare_node_repl_follow_lag", "", buf);
		}
		const string* state = _lookup(stats, "repl_follow_state");
		if (state != NULL) {
			const string* src = _lookup(stats, "repl_follow_source");
			const string* epoch = _lookup(stats, "repl_follow_source_epoch");
			string labels = "state=\"" + label_escape(*state) + "\""
				+ ",source=\"" + label_escape(src != NULL ? *src : string()) + "\""
				+ ",epoch=\"" + label_escape(epoch != NULL ? *epoch : string()) + "\"";
			append_header(out, "flare_node_repl_follow_info", "gauge");
			_append_sample(out, "flare_node_repl_follow_info", labels, "1");
		}
	}

	// external followers (standbys outside the node map): per-peer stats of
	// this master, labelled by this node's partition and the follower's address
	{
		static const char prefix[] = "external_follower.";
		const size_t plen = sizeof(prefix) - 1;
		const string* count = _lookup(stats, "external_followers");
		if (count != NULL && is_numeric(*count)) {
			append_header(out, "flare_node_external_followers", "gauge");
			_append_sample(out, "flare_node_external_followers", "", *count);
		}
		const string* master = _lookup(stats, "external_follower_master");
		if (master != NULL && is_numeric(*master)) {
			append_header(out, "flare_node_external_follower_master", "gauge");
			_append_sample(out, "flare_node_external_follower_master", "", *master);
		}
		const string* snap = _lookup(stats, "external_follower_snapshot_active");
		if (snap != NULL && is_numeric(*snap)) {
			append_header(out, "flare_node_external_follower_snapshot_active", "gauge");
			_append_sample(out, "flare_node_external_follower_snapshot_active", "", *snap);
		}
		const string* part = _lookup(stats, "own_partition");
		const string plabel = "partition=\"" + label_escape(part != NULL && is_numeric(*part) ? *part : string("-1")) + "\"";
		for (size_t f = 0; f < sizeof(external_follower_fields) / sizeof(external_follower_fields[0]); f++) {
			const stat_mapping& m = external_follower_fields[f];
			bool header = false;
			for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
				const string& k = it->first;
				if (k.compare(0, plen, prefix) != 0 || !is_numeric(it->second)) {
					continue;
				}
				const string::size_type dot = k.rfind('.');
				if (dot == string::npos || dot < plen || k.compare(dot + 1, string::npos, m.stat_key) != 0) {
					continue;
				}
				if (!header) {
					append_header(out, m.metric_name, m.prom_type);
					header = true;
				}
				_append_sample(out, m.metric_name,
						plabel + ",follower=\"" + label_escape(k.substr(plen, dot - plen)) + "\"", it->second);
			}
		}
		static const char rprefix[] = "external_follower_retire.";
		const size_t rlen = sizeof(rprefix) - 1;
		for (size_t f = 0; f < sizeof(external_follower_retire_fields) / sizeof(external_follower_retire_fields[0]); f++) {
			const stat_mapping& m = external_follower_retire_fields[f];
			bool header = false;
			for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
				const string& k = it->first;
				if (k.compare(0, rlen, rprefix) != 0 || !is_numeric(it->second)) {
					continue;
				}
				const string::size_type dot = k.rfind('.');
				if (dot == string::npos || dot < rlen || k.compare(dot + 1, string::npos, m.stat_key) != 0) {
					continue;
				}
				if (!header) {
					append_header(out, m.metric_name, m.prom_type);
					header = true;
				}
				_append_sample(out, m.metric_name, "follower=\"" + label_escape(k.substr(rlen, dot - rlen)) + "\"", it->second);
			}
		}
	}

	// snapshot serves refused because the slot of the requester's class was taken (or, for an attach serve, the
	// space was short): flare_node_snapshot_serve_slot_busy_total{class="in_cluster|external"}
	{
		static const char* const classes[] = { "in_cluster", "external" };
		bool header = false;
		for (size_t c = 0; c < sizeof(classes) / sizeof(classes[0]); c++) {
			const string* v = _lookup(stats, string("snapshot_serve_slot_busy_total.") + classes[c]);
			if (v != NULL && is_numeric(*v)) {
				if (!header) {
					append_header(out, "flare_node_snapshot_serve_slot_busy_total", "counter");
					header = true;
				}
				_append_sample(out, "flare_node_snapshot_serve_slot_busy_total", string("class=\"") + classes[c] + "\"", *v);
			}
		}
	}

	// concurrent seed, receiving side: attempts that ended without a proven handoff, by named reason
	{
		static const char prefix[] = "seed_aborted_total.";
		const size_t plen = sizeof(prefix) - 1;
		bool header = false;
		for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
			const string& k = it->first;
			if (k.compare(0, plen, prefix) != 0 || k.size() == plen || !is_numeric(it->second)) {
				continue;
			}
			if (!header) {
				append_header(out, "flare_node_seed_aborted_total", "counter");
				header = true;
			}
			_append_sample(out, "flare_node_seed_aborted_total", "reason=\"" + label_escape(k.substr(plen)) + "\"", it->second);
		}
	}

	return out;
}
// }}}

// {{{ protected methods
const string* metrics_formatter::_lookup(const stats_list& stats, const string& key) {
	for (stats_list::const_iterator it = stats.begin(); it != stats.end(); it++) {
		if (it->first == key) {
			return &it->second;
		}
	}
	return NULL;
}

void metrics_formatter::_append_sample(string& out, const string& name, const string& labels, const string& value) {
	out += name;
	if (!labels.empty()) {
		out += "{" + labels + "}";
	}
	out += " " + value + "\n";
}
// }}}

}	// namespace flare
}	// namespace gree
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

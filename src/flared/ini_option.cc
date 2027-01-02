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
 *	ini_option.cc
 *	
 *	implementation of gree::flare::ini_option
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *	
 *	@todo handling reload() SHOULD be more elegant:(
 *	
 *	$Id$
 */
#include "ini_option.h"
#include "external_follower.h"
#include "option_limits.h"
#include "standby_dial_policy.h"

namespace gree {
namespace flare {

// The reverse-dial settings together: every target host:port, every host also a peer,
// a usable interval and (when something is dialed) the cluster id the hello names.
static bool validate_external_follower_dial(const string& dial, int interval_ms, const string& cluster_id, const string& peers, string& err) {
	std::vector<wal_standby::dial::target> targets;
	if (!wal_standby::dial::parse_targets(dial, targets, err)) {
		return false;
	}
	if (targets.empty()) {
		return true;
	}
	if (interval_ms < 100) {
		err = "external-follower-dial-interval-ms must be at least 100";
		return false;
	}
	if (!wal_standby::dial::valid_token(cluster_id)) {
		err = "external-follower-dial needs external-follower-cluster-id (one word)";
		return false;
	}
	return wal_standby::dial::dial_hosts_are_peers(targets, external_follower_registry::parse_peers(peers), err);
}

namespace {
	// out-of-range values are cut to the nearest valid one, with a warning (the options are dynamic: a bad reload must not stop the node)
	int clamp_serve_slots(int v, const char* name) {
		const int max = ini_option::max_rocksdb_snapshot_serve_slots;
		if (v < 1 || v > max) {
			const int c = v < 1 ? 1 : max;
			log_warning("%s=%d is out of range 1..%d: using %d", name, v, max, c);
			return c;
		}
		return v;
	}
	// seed-concurrent-wal: auto (offer the token, default) | off (the serial rebuild)
	bool parse_seed_concurrent_wal(const string& v, bool current) {
		if (v == "auto") {
			return true;
		}
		if (v == "off") {
			return false;
		}
		log_warning("seed-concurrent-wal=%s is not auto or off: keeping %s", v.c_str(), current ? "auto" : "off");
		return current;
	}
	int clamp_spool_lag(int v) {
		if (v < 1 || v > 86400) {
			const int c = v < 1 ? 1 : 86400;
			log_warning("seed-spool-max-lag-s=%d is out of range 1..86400: using %d", v, c);
			return c;
		}
		return v;
	}
	int clamp_attach_timeout(int v) {
		const int max = ini_option::max_seed_attach_timeout_ms;
		if (v < 1 || v > max) {
			const int c = v < 1 ? ini_option::default_seed_attach_timeout_ms : max;
			log_warning("seed-attach-timeout-ms=%d is out of range 1..%d: using %d", v, max, c);
			return c;
		}
		return v;
	}
}

// {{{ ctor/dtor
/**
 *	ctor for ini_option
 */
ini_option::ini_option():
		_argc(0),
		_argv(NULL),
		_back_log(default_back_log),
		_config_path(""),
		_pid_path(""),
		_daemonize(false),
		_data_dir(""),
		_log_facility(""),
		_max_connection(default_max_connection),
		_mutex_slot(default_mutex_slot),
#ifdef ENABLE_MYSQL_REPLICATION
		_mysql_replication(false),
		_mysql_replication_port(default_mysql_replication_port),
		_mysql_replication_id(default_mysql_replication_id),
		_mysql_replication_db(""),
		_mysql_replication_table(""),
#endif
		_noreply_window_limit(default_noreply_window_limit),
		_shutdown_forward_drain_msec(default_shutdown_forward_drain_msec),
		_proxy_forward_hold_msec(default_proxy_forward_hold_msec),
		_master_wait_msec(default_master_wait_msec),
		_net_read_timeout(default_net_read_timeout),
		_net_read_timeout_set(false),
		_client_idle_timeout(0),
		_proxy_concurrency(default_proxy_concurrency),
		_reconstruction_interval(default_reconstruction_interval),
		_reconstruction_bwlimit(default_reconstruction_bwlimit),
		_replication_type(""),
		_server_name(""),
		_server_port(default_server_port),
		_server_socket(""),
		_stack_size(default_stack_size),
		_storage_ap(default_storage_ap),
		_storage_fp(default_storage_fp),
		_storage_bucket_size(default_storage_bucket_size),
		_storage_cache_size(default_storage_cache_size),
		_storage_compress(""),
		_storage_large(false),
		_storage_lmemb(default_storage_lmemb),
		_storage_nmemb(default_storage_nmemb),
		_storage_dfunit(default_storage_dfunit),
		_storage_type(""),
		_thread_pool_size(default_thread_pool_size),
		_proxy_prior_netmask(default_proxy_prior_netmask),
		_max_total_thread_queue(default_max_total_thread_queue),
		_read_unavailable_error(default_read_unavailable_error),
		_time_watcher_enabled(false),
		_time_watcher_polling_interval_msec(default_time_watcher_polling_interval_msec),
		_storage_access_watch_threshold_warn_msec(0),
		_storage_access_watch_threshold_ping_ng_msec(0),
		_cluster_replication(false),
		_cluster_replication_server_name(""),
		_cluster_replication_server_port(default_server_port),
		_cluster_replication_concurrency(default_proxy_concurrency),
		_cluster_replication_mode(""),
		_cluster_replication_snapshot_push(true),
		_rocksdb_block_cache_size_mb(default_rocksdb_block_cache_size_mb),
		_rocksdb_write_buffer_size_mb(default_rocksdb_write_buffer_size_mb),
		_rocksdb_max_write_buffer_number(default_rocksdb_max_write_buffer_number),
		_rocksdb_wal_ttl_seconds(default_rocksdb_wal_ttl_seconds),
		_rocksdb_wal_size_limit_mb(default_rocksdb_wal_size_limit_mb),
		_rocksdb_max_total_wal_size_mb(default_rocksdb_max_total_wal_size_mb),
		_rocksdb_sync_writes(false),
		_rocksdb_blob_gc(true),
		_rocksdb_resync_failure_threshold(default_rocksdb_resync_failure_threshold),
		_rocksdb_wal_max_batch_bytes(default_rocksdb_wal_max_batch_bytes),
		_rocksdb_wal_sync_bwlimit(default_rocksdb_wal_sync_bwlimit),
		_rocksdb_wal_sync_interval(default_rocksdb_wal_sync_interval),
		_rocksdb_backup_keep(default_rocksdb_backup_keep),
		_rocksdb_rebuild_reserve_bytes(-1),
		_rocksdb_snapshot_bwlimit(default_rocksdb_snapshot_bwlimit),
		_rocksdb_snapshot_attach_pin(true),
		_rocksdb_snapshot_serve_slots_in_cluster(1),
		_rocksdb_snapshot_serve_slots_external(1),
		_seed_attach_timeout_ms(default_seed_attach_timeout_ms),
		_seed_concurrent_wal(true),
		_seed_wal_spool_max_bytes(0),
		_seed_spool_max_lag_s(120),
		_seed_wal_reader_max_bps(64ULL << 20),
		_external_follower_peers(""),
		_external_follower_max_followers(1),
		_external_follower_wal_max_batches(0),
		_external_follower_wal_max_bytes(0),
		_external_follower_snapshot_max_concurrent(0),
		_external_follower_snapshot_bwlimit(0),
		_external_follower_dial(""),
		_external_follower_dial_interval_ms(5000),
		_external_follower_cluster_id(""),
		_external_follower_retire_drain_ms(30000),
		_external_follower_retire_pin_bytes(256ULL * 1024 * 1024),
		_external_follower_retire_max_lsn(2000000),
		_flush_all_enabled(default_flush_all_enabled),
		_repl_identity_forward(default_repl_identity_forward),
		_wal_follow_enabled(default_wal_follow_enabled),
		_wal_follow_max_batches(default_wal_follow_max_batches),
		_wal_follow_max_bytes(default_wal_follow_max_bytes),
		_wal_follow_poll_interval_usec(default_wal_follow_poll_interval_usec),
		_wal_follow_batch_delay_usec(0),
		_reap_expired(default_reap_expired),
		_reap_expired_interval(default_reap_expired_interval),
		_reap_expired_chunk_size(default_reap_expired_chunk_size),
		_reap_expired_chunk_sleep_msec(default_reap_expired_chunk_sleep_msec),
		_metrics_server_port(default_metrics_server_port),
		_storage_check_interval(default_storage_check_interval),
		_rocksdb_blob_compact_interval(default_rocksdb_blob_compact_interval),
		_rocksdb_blob_compact_percent(default_rocksdb_blob_compact_percent),
		_rocksdb_blob_compact_min_mb(default_rocksdb_blob_compact_min_mb),
		_rocksdb_blob_compact_pause_ms(default_rocksdb_blob_compact_pause_ms),
		_rocksdb_blob_compact_min_free_percent(default_rocksdb_blob_compact_min_free_percent),
		_log_stderr(false) {
	pthread_mutex_init(&this->_mutex_index_servers, NULL);
}

/**
 *	dtor for ini_option
 */
ini_option::~ini_option() {
	if (pthread_mutex_destroy(&this->_mutex_index_servers) != 0) {
		log_err("failed to destroy the mutex for index_servers", 0);
	}
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	load configuration from command line and/or config
 */
int ini_option::load() {
	if (this->_load) {
		log_warning("already loaded...", 0);
		return 0;
	}

	program_options::options_description cli_option("cli");
	program_options::options_description config_option("config");
	program_options::positional_options_description p;
	program_options::variables_map opt_var_map;

	this->_setup_cli_option(cli_option);
	this->_setup_config_option(config_option);

	program_options::options_description option;
	option.add(cli_option).add(config_option);

	// parse cli option
	try {
		program_options::store(program_options::command_line_parser(this->_argc, this->_argv).options(option).positional(p).run(), opt_var_map);
		program_options::notify(opt_var_map);
	} catch (program_options::error e) {
		cout << e.what() << endl;
		cout << option << endl;
		return -1;
	}

	// handle cli specific options
	if (opt_var_map.count("help")) {
		cout << option << endl;
		return -1;
	}
	if (opt_var_map.count("version")) {
		cout << PACKAGE_STRING << endl;
		return -1;
	}
	if (opt_var_map.count("config")) {
		this->_config_path = opt_var_map["config"].as<string>();
	}
	if (opt_var_map.count("pid")) {
		this->_pid_path = opt_var_map["pid"].as<string>();
	}
	if (opt_var_map.count("stderr")) {
		this->_log_stderr = true;
	}

	// parse config file
	if (this->_config_path.empty() == false) {
		try {
			ifstream ifs(this->_config_path.c_str());
			if (ifs.fail()) {
				cout << this->_config_path << " not found" << endl;
				throw -1;
			}
			program_options::store(program_options::parse_config_file(ifs, config_option), opt_var_map);
			program_options::notify(opt_var_map);
		} catch (int e) {
			cout << option << endl;
			return -1;
		} catch (program_options::error e) {
			cout << e.what() << endl;
			cout << option << endl;
			return -1;
		}
	}

	try {
		if (opt_var_map.count("back-log")) {
			this->_back_log = opt_var_map["back-log"].as<int>();
		}

		if (opt_var_map.count("daemonize")) {
			this->_daemonize = true;
		}

		if (opt_var_map.count("data-dir")) {
			this->_data_dir = opt_var_map["data-dir"].as<string>();
		}
		if (this->_data_dir.empty()) {
			cout << "option [data-dir] is required" << endl;
			throw -1;
		}

		if (this->_process_index_servers(opt_var_map) < 0) {
			cout << "invalid index servers are specified" << endl;
			throw -1;
		}

		if (opt_var_map.count("log-facility")) {
			this->_log_facility = opt_var_map["log-facility"].as<string>();
		}

		if (opt_var_map.count("max-connection")) {
			this->_max_connection = opt_var_map["max-connection"].as<int>();
		}

		if (opt_var_map.count("mutex-slot")) {
			string err;
			if (!option_limits::check_mutex_slot(opt_var_map["mutex-slot"].as<int>(), err)) {
				cout << err << endl;
				throw -1;
			}
			this->_mutex_slot = opt_var_map["mutex-slot"].as<int>();
		}

#ifdef ENABLE_MYSQL_REPLICATION
		if (opt_var_map.count("mysql-replication")) {
			this->_mysql_replication = true;
		}

		if (opt_var_map.count("mysql-replication-port")) {
			this->_mysql_replication_port = opt_var_map["mysql-replication-port"].as<int>();
		}

		if (opt_var_map.count("mysql-replication-id")) {
			this->_mysql_replication_id = opt_var_map["mysql-replication-id"].as<uint32_t>();
		}

		if (opt_var_map.count("mysql-replication-db")) {
			this->_mysql_replication_db = opt_var_map["mysql-replication-db"].as<string>();
		} else {
			this->_mysql_replication_db = "flare";
		}

		if (opt_var_map.count("mysql-replication-table")) {
			this->_mysql_replication_table = opt_var_map["mysql-replication-table"].as<string>();
		} else {
			this->_mysql_replication_table = "flare";
		}
#endif

		if (opt_var_map.count("shutdown-forward-drain-msec")) {
			this->_shutdown_forward_drain_msec = opt_var_map["shutdown-forward-drain-msec"].as<int>();
		}
		if (opt_var_map.count("proxy-forward-hold-msec")) {
			this->_proxy_forward_hold_msec = opt_var_map["proxy-forward-hold-msec"].as<int>();
		}
		if (opt_var_map.count("master-wait-msec")) {
			this->_master_wait_msec = opt_var_map["master-wait-msec"].as<int>();
		}
		if (opt_var_map.count("noreply-window-limit")) {
			this->_noreply_window_limit = opt_var_map["noreply-window-limit"].as<int>();
		}

		if (opt_var_map.count("net-read-timeout")) {
			this->_net_read_timeout = opt_var_map["net-read-timeout"].as<int>();
			this->_net_read_timeout_set = true;
		}
		if (opt_var_map.count("client-idle-timeout")) {
			this->_client_idle_timeout = opt_var_map["client-idle-timeout"].as<int>();
		}

		if (opt_var_map.count("proxy-concurrency")) {
			string err;
			if (!option_limits::check_proxy_concurrency(opt_var_map["proxy-concurrency"].as<int>(), err)) {
				cout << err << endl;
				throw -1;
			}
			this->_proxy_concurrency = opt_var_map["proxy-concurrency"].as<int>();
		}

		if (opt_var_map.count("reconstruction-interval")) {
			this->_reconstruction_interval = opt_var_map["reconstruction-interval"].as<int>();
		}

		if (opt_var_map.count("reconstruction-bwlimit")) {
			this->_reconstruction_bwlimit = opt_var_map["reconstruction-bwlimit"].as<int>();
		}

		if (opt_var_map.count("replication-type")) {
			cluster::replication t;
			if (cluster::replication_cast(opt_var_map["replication-type"].as<string>(), t) < 0) {
				cout << "unknown replication type [" << opt_var_map["replication-type"].as<string>() << "]" << endl;
				throw -1;
			}
			this->_replication_type = opt_var_map["replication-type"].as<string>();
		} else {
			this->_replication_type = cluster::replication_cast(cluster::replication_async);
		}

		if (opt_var_map.count("server-name")) {
			this->_server_name = opt_var_map["server-name"].as<string>();
		} else {
			util::get_fqdn(this->_server_name);
		}

		if (opt_var_map.count("server-port")) {
			this->_server_port = opt_var_map["server-port"].as<int>();
		}

		if (opt_var_map.count("server-socket")) {
			this->_server_socket = opt_var_map["server-socket"].as<string>();
		}

		if (opt_var_map.count("stack-size")) {
			this->_stack_size = opt_var_map["stack-size"].as<int>();
		}

		if (opt_var_map.count("storage-ap")) {
			this->_storage_ap = opt_var_map["storage-ap"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-fp")) {
			this->_storage_fp = opt_var_map["storage-fp"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-bucket-size")) {
			this->_storage_bucket_size = opt_var_map["storage-bucket-size"].as<uint64_t>();
		}

		if (opt_var_map.count("storage-cache-size")) {
			this->_storage_cache_size = opt_var_map["storage-cache-size"].as<int>();
		}

		if (opt_var_map.count("storage-compress")) {
			storage::compress t;
			if (storage::compress_cast(opt_var_map["storage-compress"].as<string>(), t) < 0) {
				cout << "unknown storage compress [" << opt_var_map["storage-compress"].as<string>() << "]" << endl;
				throw -1;
			}
			this->_storage_compress = opt_var_map["storage-compress"].as<string>();
		} else {
			this->_storage_compress = storage::compress_cast(storage::compress_none);
		}

		if (opt_var_map.count("storage-large")) {
			this->_storage_large = true;
		}

		if (opt_var_map.count("storage-lmemb")) {
			this->_storage_lmemb = opt_var_map["storage-lmemb"].as<int>();
		}

		if (opt_var_map.count("storage-nmemb")) {
			this->_storage_nmemb = opt_var_map["storage-nmemb"].as<int>();
		}

		if (opt_var_map.count("storage-dfunit")) {
			this->_storage_dfunit = opt_var_map["storage-dfunit"].as<int32_t>();
		}

		if (opt_var_map.count("storage-type")) {
			storage::type t;
			if (storage::type_cast(opt_var_map["storage-type"].as<string>(), t) < 0) {
				cout << "unknown storage type [" << opt_var_map["storage-type"].as<string>() << "]" << endl;
				throw -1;
			}
			this->_storage_type = opt_var_map["storage-type"].as<string>();
		} else {
			this->_storage_type = storage::type_cast(storage::type_tch);
		}

		if (opt_var_map.count("thread-pool-size")) {
			string err;
			if (!option_limits::check_thread_pool_size(opt_var_map["thread-pool-size"].as<int>(), err)) {
				cout << err << endl;
				throw -1;
			}
			this->_thread_pool_size = opt_var_map["thread-pool-size"].as<int>();
		}

		if (opt_var_map.count("proxy-prior-netmask")) {
			this->_proxy_prior_netmask = opt_var_map["proxy-prior-netmask"].as<uint32_t>();
		}

		if (opt_var_map.count("read-unavailable-error")) {
			this->_read_unavailable_error = opt_var_map["read-unavailable-error"].as<bool>();
		}
		if (opt_var_map.count("max-total-thread-queue")) {
			this->_max_total_thread_queue = opt_var_map["max-total-thread-queue"].as<uint32_t>();
		}

		if (opt_var_map.count("time-watcher-enabled")) {
			this->_time_watcher_enabled = opt_var_map["time-watcher-enabled"].as<bool>();
		}

		if (opt_var_map.count("time-watcher-polling-interval-msec")) {
			this->_time_watcher_polling_interval_msec = opt_var_map["time-watcher-polling-interval-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-access-watch-threshold-warn-msec")) {
			this->_storage_access_watch_threshold_warn_msec = opt_var_map["storage-access-watch-threshold-warn-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-access-watch-threshold-ping-ng-msec")) {
			this->_storage_access_watch_threshold_ping_ng_msec = opt_var_map["storage-access-watch-threshold-ping-ng-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("cluster-replication")) {
			this->_cluster_replication = opt_var_map["cluster-replication"].as<bool>();
		}

		if (opt_var_map.count("cluster-replication-server-name")) {
			this->_cluster_replication_server_name = opt_var_map["cluster-replication-server-name"].as<string>();
		}

		if (opt_var_map.count("cluster-replication-server-port")) {
			this->_cluster_replication_server_port = opt_var_map["cluster-replication-server-port"].as<int>();
		}

		if (opt_var_map.count("cluster-replication-concurrency")) {
			this->_cluster_replication_concurrency = opt_var_map["cluster-replication-concurrency"].as<int>();
		} else {
			this->_cluster_replication_concurrency = this->_proxy_concurrency;
		}

		if (opt_var_map.count("cluster-replication-mode")) {
			cluster_replication::mode m;
			if (cluster_replication::mode_cast(opt_var_map["cluster-replication-mode"].as<string>(), m) < 0) {
				log_warning("unknown cluster replication mode [%s]", opt_var_map["cluster-replication-mode"].as<string>().c_str());
				throw -1;
			}
			this->_cluster_replication_mode = opt_var_map["cluster-replication-mode"].as<string>();
		} else {
			this->_cluster_replication_mode = cluster_replication::mode_cast(cluster_replication::mode_duplicate);
		}

		// Opt-in: false = a cross-cluster seed never tries a snapshot push
		// (the per-key merge dump only; the destination keeps its own
		// history). Default true (unchanged). In-cluster replica snapshots
		// (repl_snapshot reseed) are a different path and are not affected.
		this->_cluster_replication_snapshot_push = opt_var_map.count("cluster-replication-snapshot-push")
			? opt_var_map["cluster-replication-snapshot-push"].as<bool>() : true;

		if (opt_var_map.count("rocksdb-block-cache-size-mb")) {
			this->_rocksdb_block_cache_size_mb = opt_var_map["rocksdb-block-cache-size-mb"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-write-buffer-size-mb")) {
			this->_rocksdb_write_buffer_size_mb = opt_var_map["rocksdb-write-buffer-size-mb"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-max-write-buffer-number")) {
			this->_rocksdb_max_write_buffer_number = opt_var_map["rocksdb-max-write-buffer-number"].as<int>();
		}
		if (opt_var_map.count("rocksdb-wal-ttl-seconds")) {
			this->_rocksdb_wal_ttl_seconds = opt_var_map["rocksdb-wal-ttl-seconds"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-max-total-wal-size-mb")) {
			this->_rocksdb_max_total_wal_size_mb = opt_var_map["rocksdb-max-total-wal-size-mb"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-wal-size-limit-mb")) {
			this->_rocksdb_wal_size_limit_mb = opt_var_map["rocksdb-wal-size-limit-mb"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-blob-gc")) {
			this->_rocksdb_blob_gc = opt_var_map["rocksdb-blob-gc"].as<bool>();
		}
		if (opt_var_map.count("rocksdb-sync-writes")) {
			this->_rocksdb_sync_writes = opt_var_map["rocksdb-sync-writes"].as<bool>();
		}
		if (opt_var_map.count("rocksdb-resync-failure-threshold")) {
			this->_rocksdb_resync_failure_threshold = opt_var_map["rocksdb-resync-failure-threshold"].as<int>();
		}
		if (opt_var_map.count("rocksdb-wal-max-batch-bytes")) {
			this->_rocksdb_wal_max_batch_bytes = opt_var_map["rocksdb-wal-max-batch-bytes"].as<uint64_t>();
		}
		if (opt_var_map.count("rocksdb-wal-sync-bwlimit")) {
			this->_rocksdb_wal_sync_bwlimit = opt_var_map["rocksdb-wal-sync-bwlimit"].as<int>();
		}
		if (opt_var_map.count("rocksdb-wal-sync-interval")) {
			this->_rocksdb_wal_sync_interval = opt_var_map["rocksdb-wal-sync-interval"].as<int>();
		}

		if (opt_var_map.count("rocksdb-backup-keep")) {
			this->_rocksdb_backup_keep = opt_var_map["rocksdb-backup-keep"].as<int>();
		}
		if (opt_var_map.count("rocksdb-rebuild-reserve-bytes")) {
			this->_rocksdb_rebuild_reserve_bytes = opt_var_map["rocksdb-rebuild-reserve-bytes"].as<long long>();
		}

		if (opt_var_map.count("rocksdb-snapshot-bwlimit")) {
			this->_rocksdb_snapshot_bwlimit = opt_var_map["rocksdb-snapshot-bwlimit"].as<int>();
		}
		if (opt_var_map.count("rocksdb-snapshot-attach-pin")) {
			this->_rocksdb_snapshot_attach_pin = opt_var_map["rocksdb-snapshot-attach-pin"].as<bool>();
		}
		if (opt_var_map.count("rocksdb-snapshot-serve-slots-in-cluster")) {
			this->_rocksdb_snapshot_serve_slots_in_cluster = clamp_serve_slots(opt_var_map["rocksdb-snapshot-serve-slots-in-cluster"].as<int>(), "rocksdb-snapshot-serve-slots-in-cluster");
		}
		if (opt_var_map.count("rocksdb-snapshot-serve-slots-external")) {
			this->_rocksdb_snapshot_serve_slots_external = clamp_serve_slots(opt_var_map["rocksdb-snapshot-serve-slots-external"].as<int>(), "rocksdb-snapshot-serve-slots-external");
		}
		if (opt_var_map.count("seed-attach-timeout-ms")) {
			this->_seed_attach_timeout_ms = clamp_attach_timeout(opt_var_map["seed-attach-timeout-ms"].as<int>());
		}
		if (opt_var_map.count("seed-concurrent-wal")) {
			this->_seed_concurrent_wal = parse_seed_concurrent_wal(opt_var_map["seed-concurrent-wal"].as<string>(), this->_seed_concurrent_wal);
		}
		if (opt_var_map.count("seed-wal-spool-max-bytes")) {
			this->_seed_wal_spool_max_bytes = opt_var_map["seed-wal-spool-max-bytes"].as<uint64_t>();
		}
		if (opt_var_map.count("seed-spool-max-lag-s")) {
			this->_seed_spool_max_lag_s = clamp_spool_lag(opt_var_map["seed-spool-max-lag-s"].as<int>());
		}
		if (opt_var_map.count("seed-wal-reader-max-bps")) {
			this->_seed_wal_reader_max_bps = opt_var_map["seed-wal-reader-max-bps"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-peers")) {
			this->_external_follower_peers = opt_var_map["external-follower-peers"].as<string>();
		}
		if (opt_var_map.count("external-follower-max-followers")) {
			this->_external_follower_max_followers = opt_var_map["external-follower-max-followers"].as<int>();
		}
		if (opt_var_map.count("external-follower-wal-max-batches")) {
			this->_external_follower_wal_max_batches = opt_var_map["external-follower-wal-max-batches"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-wal-max-bytes")) {
			this->_external_follower_wal_max_bytes = opt_var_map["external-follower-wal-max-bytes"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-snapshot-max-concurrent")) {
			this->_external_follower_snapshot_max_concurrent = opt_var_map["external-follower-snapshot-max-concurrent"].as<int>();
		}
		if (opt_var_map.count("external-follower-snapshot-bwlimit")) {
			this->_external_follower_snapshot_bwlimit = opt_var_map["external-follower-snapshot-bwlimit"].as<int>();
		}
		{
			string err;
			if (!external_follower_registry::validate_limits(this->_external_follower_max_followers,
						this->_external_follower_snapshot_max_concurrent,
						this->_external_follower_snapshot_bwlimit, err)) {
				cout << err << endl;
				return -1;
			}
		}
		if (opt_var_map.count("external-follower-dial")) {
			this->_external_follower_dial = opt_var_map["external-follower-dial"].as<string>();
		}
		if (opt_var_map.count("external-follower-dial-interval-ms")) {
			this->_external_follower_dial_interval_ms = opt_var_map["external-follower-dial-interval-ms"].as<int>();
		}
		if (opt_var_map.count("external-follower-cluster-id")) {
			this->_external_follower_cluster_id = opt_var_map["external-follower-cluster-id"].as<string>();
		}
		{
			string err;
			if (!validate_external_follower_dial(this->_external_follower_dial, this->_external_follower_dial_interval_ms,
						this->_external_follower_cluster_id, this->_external_follower_peers, err)) {
				cout << err << endl;
				return -1;
			}
		}
		if (opt_var_map.count("external-follower-retire-drain-ms")) {
			this->_external_follower_retire_drain_ms = opt_var_map["external-follower-retire-drain-ms"].as<int>();
		}
		if (opt_var_map.count("external-follower-retire-pin-bytes")) {
			this->_external_follower_retire_pin_bytes = opt_var_map["external-follower-retire-pin-bytes"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-retire-max-lsn")) {
			this->_external_follower_retire_max_lsn = opt_var_map["external-follower-retire-max-lsn"].as<uint64_t>();
		}
		if (this->_external_follower_retire_drain_ms < 1000 || this->_external_follower_retire_drain_ms > 600000) {
			cout << "external-follower-retire-drain-ms must be between 1000 and 600000" << endl;
			return -1;
		}

		if (opt_var_map.count("repl-identity-forward")) {
			this->_repl_identity_forward = opt_var_map["repl-identity-forward"].as<bool>();
		}
		if (opt_var_map.count("repl-follow-enabled")) {
			this->_wal_follow_enabled = opt_var_map["repl-follow-enabled"].as<bool>();
		}
		if (opt_var_map.count("repl-follow-max-batches")) {
			this->_wal_follow_max_batches = opt_var_map["repl-follow-max-batches"].as<int>();
		}
		if (opt_var_map.count("repl-follow-max-bytes")) {
			this->_wal_follow_max_bytes = opt_var_map["repl-follow-max-bytes"].as<int>();
		}
		if (opt_var_map.count("repl-follow-poll-interval-usec")) {
			this->_wal_follow_poll_interval_usec = opt_var_map["repl-follow-poll-interval-usec"].as<int>();
		}
		if (opt_var_map.count("repl-follow-batch-delay-usec")) {
			this->_wal_follow_batch_delay_usec = opt_var_map["repl-follow-batch-delay-usec"].as<int>();
		}

		if (opt_var_map.count("flush-all-enabled")) {
			this->_flush_all_enabled = opt_var_map["flush-all-enabled"].as<bool>();
		}

		if (opt_var_map.count("reap-expired")) {
			this->_reap_expired = opt_var_map["reap-expired"].as<bool>();
		}
		if (opt_var_map.count("reap-expired-interval")) {
			this->_reap_expired_interval = opt_var_map["reap-expired-interval"].as<int>();
		}
		if (opt_var_map.count("reap-expired-chunk-size")) {
			this->_reap_expired_chunk_size = opt_var_map["reap-expired-chunk-size"].as<int>();
		}
		if (opt_var_map.count("reap-expired-chunk-sleep-msec")) {
			this->_reap_expired_chunk_sleep_msec = opt_var_map["reap-expired-chunk-sleep-msec"].as<int>();
		}
		if (opt_var_map.count("metrics-server-port")) {
			this->_metrics_server_port = opt_var_map["metrics-server-port"].as<int>();
		}
		if (opt_var_map.count("storage-check-interval")) {
			this->_storage_check_interval = opt_var_map["storage-check-interval"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-interval")) {
			this->_rocksdb_blob_compact_interval = opt_var_map["rocksdb-blob-compact-interval"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-percent")) {
			this->_rocksdb_blob_compact_percent = opt_var_map["rocksdb-blob-compact-percent"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-min-mb")) {
			this->_rocksdb_blob_compact_min_mb = opt_var_map["rocksdb-blob-compact-min-mb"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-pause-ms")) {
			this->_rocksdb_blob_compact_pause_ms = opt_var_map["rocksdb-blob-compact-pause-ms"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-min-free-percent")) {
			this->_rocksdb_blob_compact_min_free_percent = opt_var_map["rocksdb-blob-compact-min-free-percent"].as<int>();
		}
	} catch (int e) {
		cout << option << endl;
		return -1;
	}

	this->_load = true;

	return 0;
}

/**
 *	reload configuration from config
 */
int ini_option::reload() {
	if (this->_load == false) {
		log_warning("not yet loaded...", 0);
		return 0;
	}

	program_options::options_description config_option("config");
	program_options::variables_map opt_var_map;

	this->_setup_config_option(config_option);

	program_options::options_description option;
	option.add(config_option);

	// parse config file
	if (this->_config_path.empty() == false) {
		try {
			ifstream ifs(this->_config_path.c_str());
			if (ifs.fail()) {
				cout << this->_config_path << " not found" << endl;
				throw -1;
			}
			program_options::store(program_options::parse_config_file(ifs, config_option), opt_var_map);
			program_options::notify(opt_var_map);
		} catch (int e) {
			ostringstream ss;
			ss << option << endl;
			log_warning("%s", ss.str().c_str());
			return -1;
		} catch (program_options::error e) {
			ostringstream ss;
			ss << e.what() << endl;
			ss << option << endl;
			log_warning("%s", ss.str().c_str());
			return -1;
		}
	}

	try {
		if (opt_var_map.count("log-facility")) {
			log_notice("  log_facility:           %s -> %s", this->_log_facility.c_str(), opt_var_map["log-facility"].as<string>().c_str());
			this->_log_facility = opt_var_map["log-facility"].as<string>();
		}

		if (opt_var_map.count("max-connection")) {
			log_notice("  max_connection:         %d -> %d", this->_max_connection, opt_var_map["max-connection"].as<int>());
			this->_max_connection = opt_var_map["max-connection"].as<int>();
		}

		if (opt_var_map.count("net-read-timeout")) {
			log_notice("  net_read_timeout:       %d -> %d", this->_net_read_timeout, opt_var_map["net-read-timeout"].as<int>());
			this->_net_read_timeout = opt_var_map["net-read-timeout"].as<int>();
			this->_net_read_timeout_set = true;
		}
		{
			// read from the file on every reload: a file without it goes back
			// to net-read-timeout (the operator rewrites the whole file)
			const int v = opt_var_map.count("client-idle-timeout") ? opt_var_map["client-idle-timeout"].as<int>() : 0;
			if (v != this->_client_idle_timeout) {
				log_notice("  client_idle_timeout:    %d -> %d", this->_client_idle_timeout, v);
			}
			this->_client_idle_timeout = v;
		}

		if (opt_var_map.count("reconstruction-interval")) {
			log_notice("  reconstruction_interval: %d -> %d", this->_reconstruction_interval, opt_var_map["reconstruction-interval"].as<int>());
			this->_reconstruction_interval = opt_var_map["reconstruction-interval"].as<int>();
		}

		if (opt_var_map.count("reconstruction-bwlimit")) {
			log_notice("  reconstruction_bwlimit: %d -> %d", this->_reconstruction_bwlimit, opt_var_map["reconstruction-bwlimit"].as<int>());
			this->_reconstruction_bwlimit = opt_var_map["reconstruction-bwlimit"].as<int>();
		}

		// RocksDB WAL streaming limits are runtime-tunable: they are only
		// read per-batch by the WAL sync path, so a plain setter propagation
		// (see flared::reload()) is enough. Reload them here.
		if (opt_var_map.count("rocksdb-wal-sync-bwlimit")) {
			log_notice("  rocksdb_wal_sync_bwlimit: %d -> %d", this->_rocksdb_wal_sync_bwlimit, opt_var_map["rocksdb-wal-sync-bwlimit"].as<int>());
			this->_rocksdb_wal_sync_bwlimit = opt_var_map["rocksdb-wal-sync-bwlimit"].as<int>();
		}

		if (opt_var_map.count("rocksdb-wal-sync-interval")) {
			log_notice("  rocksdb_wal_sync_interval: %d -> %d", this->_rocksdb_wal_sync_interval, opt_var_map["rocksdb-wal-sync-interval"].as<int>());
			this->_rocksdb_wal_sync_interval = opt_var_map["rocksdb-wal-sync-interval"].as<int>();
		}

		if (opt_var_map.count("rocksdb-wal-max-batch-bytes")) {
			log_notice("  rocksdb_wal_max_batch_bytes: %llu -> %llu",
					(unsigned long long)this->_rocksdb_wal_max_batch_bytes,
					(unsigned long long)opt_var_map["rocksdb-wal-max-batch-bytes"].as<uint64_t>());
			this->_rocksdb_wal_max_batch_bytes = opt_var_map["rocksdb-wal-max-batch-bytes"].as<uint64_t>();
		}

		if (opt_var_map.count("rocksdb-resync-failure-threshold")) {
			log_notice("  rocksdb_resync_failure_threshold: %d -> %d", this->_rocksdb_resync_failure_threshold, opt_var_map["rocksdb-resync-failure-threshold"].as<int>());
			this->_rocksdb_resync_failure_threshold = opt_var_map["rocksdb-resync-failure-threshold"].as<int>();
		}

		if (opt_var_map.count("rocksdb-backup-keep")) {
			log_notice("  rocksdb_backup_keep: %d -> %d", this->_rocksdb_backup_keep, opt_var_map["rocksdb-backup-keep"].as<int>());
			this->_rocksdb_backup_keep = opt_var_map["rocksdb-backup-keep"].as<int>();
		}
		if (opt_var_map.count("rocksdb-rebuild-reserve-bytes")) {
			log_notice("  rocksdb_rebuild_reserve_bytes: %lld -> %lld", this->_rocksdb_rebuild_reserve_bytes, opt_var_map["rocksdb-rebuild-reserve-bytes"].as<long long>());
			this->_rocksdb_rebuild_reserve_bytes = opt_var_map["rocksdb-rebuild-reserve-bytes"].as<long long>();
		}

		if (opt_var_map.count("rocksdb-snapshot-bwlimit")) {
			log_notice("  rocksdb_snapshot_bwlimit: %d -> %d", this->_rocksdb_snapshot_bwlimit, opt_var_map["rocksdb-snapshot-bwlimit"].as<int>());
			this->_rocksdb_snapshot_bwlimit = opt_var_map["rocksdb-snapshot-bwlimit"].as<int>();
		}
		if (opt_var_map.count("rocksdb-snapshot-attach-pin")) {
			log_notice("  rocksdb_snapshot_attach_pin: %s -> %s", this->_rocksdb_snapshot_attach_pin ? "on" : "off",
				opt_var_map["rocksdb-snapshot-attach-pin"].as<bool>() ? "on" : "off");
			this->_rocksdb_snapshot_attach_pin = opt_var_map["rocksdb-snapshot-attach-pin"].as<bool>();
		}
		if (opt_var_map.count("rocksdb-snapshot-serve-slots-in-cluster")) {
			const int v = clamp_serve_slots(opt_var_map["rocksdb-snapshot-serve-slots-in-cluster"].as<int>(), "rocksdb-snapshot-serve-slots-in-cluster");
			log_notice("  rocksdb_snapshot_serve_slots_in_cluster: %d -> %d", this->_rocksdb_snapshot_serve_slots_in_cluster, v);
			this->_rocksdb_snapshot_serve_slots_in_cluster = v;
		}
		if (opt_var_map.count("rocksdb-snapshot-serve-slots-external")) {
			const int v = clamp_serve_slots(opt_var_map["rocksdb-snapshot-serve-slots-external"].as<int>(), "rocksdb-snapshot-serve-slots-external");
			log_notice("  rocksdb_snapshot_serve_slots_external: %d -> %d", this->_rocksdb_snapshot_serve_slots_external, v);
			this->_rocksdb_snapshot_serve_slots_external = v;
		}
		if (opt_var_map.count("seed-attach-timeout-ms")) {
			const int v = clamp_attach_timeout(opt_var_map["seed-attach-timeout-ms"].as<int>());
			log_notice("  seed_attach_timeout_ms: %d -> %d", this->_seed_attach_timeout_ms, v);
			this->_seed_attach_timeout_ms = v;
		}
		if (opt_var_map.count("seed-concurrent-wal")) {
			const bool v = parse_seed_concurrent_wal(opt_var_map["seed-concurrent-wal"].as<string>(), this->_seed_concurrent_wal);
			log_notice("  seed_concurrent_wal: %s -> %s", this->_seed_concurrent_wal ? "auto" : "off", v ? "auto" : "off");
			this->_seed_concurrent_wal = v;
		}
		if (opt_var_map.count("seed-wal-spool-max-bytes")) {
			const uint64_t v = opt_var_map["seed-wal-spool-max-bytes"].as<uint64_t>();
			log_notice("  seed_wal_spool_max_bytes: %llu -> %llu", (unsigned long long)this->_seed_wal_spool_max_bytes, (unsigned long long)v);
			this->_seed_wal_spool_max_bytes = v;
		}
		if (opt_var_map.count("seed-spool-max-lag-s")) {
			const int v = clamp_spool_lag(opt_var_map["seed-spool-max-lag-s"].as<int>());
			log_notice("  seed_spool_max_lag_s: %d -> %d", this->_seed_spool_max_lag_s, v);
			this->_seed_spool_max_lag_s = v;
		}
		if (opt_var_map.count("seed-wal-reader-max-bps")) {
			const uint64_t v = opt_var_map["seed-wal-reader-max-bps"].as<uint64_t>();
			log_notice("  seed_wal_reader_max_bps: %llu -> %llu", (unsigned long long)this->_seed_wal_reader_max_bps, (unsigned long long)v);
			this->_seed_wal_reader_max_bps = v;
		}
		if (opt_var_map.count("external-follower-peers")) {
			log_notice("  external_follower_peers: %s -> %s", this->_external_follower_peers.c_str(), opt_var_map["external-follower-peers"].as<string>().c_str());
			this->_external_follower_peers = opt_var_map["external-follower-peers"].as<string>();
		}
		bool external_follower_limits_ok = true;
		{
			string err;
			const int mf = opt_var_map.count("external-follower-max-followers") ? opt_var_map["external-follower-max-followers"].as<int>() : this->_external_follower_max_followers;
			const int mc = opt_var_map.count("external-follower-snapshot-max-concurrent") ? opt_var_map["external-follower-snapshot-max-concurrent"].as<int>() : this->_external_follower_snapshot_max_concurrent;
			const int bw = opt_var_map.count("external-follower-snapshot-bwlimit") ? opt_var_map["external-follower-snapshot-bwlimit"].as<int>() : this->_external_follower_snapshot_bwlimit;
			if (!external_follower_registry::validate_limits(mf, mc, bw, err)) {
				log_err("  %s: keeping the current external follower limits", err.c_str());
				external_follower_limits_ok = false;
			}
		}
		if (external_follower_limits_ok && opt_var_map.count("external-follower-max-followers")) {
			log_notice("  external_follower_max_followers: %d -> %d", this->_external_follower_max_followers, opt_var_map["external-follower-max-followers"].as<int>());
			this->_external_follower_max_followers = opt_var_map["external-follower-max-followers"].as<int>();
		}
		if (opt_var_map.count("external-follower-wal-max-batches")) {
			log_notice("  external_follower_wal_max_batches: %llu -> %llu", (unsigned long long)this->_external_follower_wal_max_batches, (unsigned long long)opt_var_map["external-follower-wal-max-batches"].as<uint64_t>());
			this->_external_follower_wal_max_batches = opt_var_map["external-follower-wal-max-batches"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-wal-max-bytes")) {
			log_notice("  external_follower_wal_max_bytes: %llu -> %llu", (unsigned long long)this->_external_follower_wal_max_bytes, (unsigned long long)opt_var_map["external-follower-wal-max-bytes"].as<uint64_t>());
			this->_external_follower_wal_max_bytes = opt_var_map["external-follower-wal-max-bytes"].as<uint64_t>();
		}
		if (external_follower_limits_ok && opt_var_map.count("external-follower-snapshot-max-concurrent")) {
			log_notice("  external_follower_snapshot_max_concurrent: %d -> %d", this->_external_follower_snapshot_max_concurrent, opt_var_map["external-follower-snapshot-max-concurrent"].as<int>());
			this->_external_follower_snapshot_max_concurrent = opt_var_map["external-follower-snapshot-max-concurrent"].as<int>();
		}
		if (external_follower_limits_ok && opt_var_map.count("external-follower-snapshot-bwlimit")) {
			log_notice("  external_follower_snapshot_bwlimit: %d -> %d", this->_external_follower_snapshot_bwlimit, opt_var_map["external-follower-snapshot-bwlimit"].as<int>());
			this->_external_follower_snapshot_bwlimit = opt_var_map["external-follower-snapshot-bwlimit"].as<int>();
		}
		{
			// The dial group is replaced as a whole by what the file says: an absent key
			// is "no dial" (a removed registration stops the connection, no pod restart)
			const string dial = opt_var_map.count("external-follower-dial") ? opt_var_map["external-follower-dial"].as<string>() : string();
			const int interval = opt_var_map.count("external-follower-dial-interval-ms") ? opt_var_map["external-follower-dial-interval-ms"].as<int>() : 5000;
			const string cid = opt_var_map.count("external-follower-cluster-id") ? opt_var_map["external-follower-cluster-id"].as<string>() : string();
			string err;
			if (!validate_external_follower_dial(dial, interval, cid, this->_external_follower_peers, err)) {
				log_err("  %s: keeping the current external follower dial settings", err.c_str());
			} else {
				if (dial != this->_external_follower_dial) {
					log_notice("  external_follower_dial: [%s] -> [%s]", this->_external_follower_dial.c_str(), dial.c_str());
				}
				this->_external_follower_dial = dial;
				this->_external_follower_dial_interval_ms = interval;
				this->_external_follower_cluster_id = cid;
			}
		}
		if (opt_var_map.count("external-follower-retire-drain-ms")) {
			const int ms = opt_var_map["external-follower-retire-drain-ms"].as<int>();
			if (ms < 1000 || ms > 600000) {
				log_err("  external-follower-retire-drain-ms must be between 1000 and 600000: keeping %d", this->_external_follower_retire_drain_ms);
			} else {
				if (ms != this->_external_follower_retire_drain_ms) {
					log_notice("  external_follower_retire_drain_ms: %d -> %d", this->_external_follower_retire_drain_ms, ms);
				}
				this->_external_follower_retire_drain_ms = ms;
			}
		}
		if (opt_var_map.count("external-follower-retire-pin-bytes")) {
			log_notice("  external_follower_retire_pin_bytes: %llu -> %llu", (unsigned long long)this->_external_follower_retire_pin_bytes, (unsigned long long)opt_var_map["external-follower-retire-pin-bytes"].as<uint64_t>());
			this->_external_follower_retire_pin_bytes = opt_var_map["external-follower-retire-pin-bytes"].as<uint64_t>();
		}
		if (opt_var_map.count("external-follower-retire-max-lsn")) {
			log_notice("  external_follower_retire_max_lsn: %llu -> %llu", (unsigned long long)this->_external_follower_retire_max_lsn, (unsigned long long)opt_var_map["external-follower-retire-max-lsn"].as<uint64_t>());
			this->_external_follower_retire_max_lsn = opt_var_map["external-follower-retire-max-lsn"].as<uint64_t>();
		}

		if (opt_var_map.count("repl-identity-forward")) {
			log_notice("  repl_identity_forward: %d -> %d", this->_repl_identity_forward, opt_var_map["repl-identity-forward"].as<bool>());
			this->_repl_identity_forward = opt_var_map["repl-identity-forward"].as<bool>();
		}
		if (opt_var_map.count("repl-follow-enabled")) {
			log_notice("  repl_follow_enabled: %d -> %d", this->_wal_follow_enabled, opt_var_map["repl-follow-enabled"].as<bool>());
			this->_wal_follow_enabled = opt_var_map["repl-follow-enabled"].as<bool>();
		}
		if (opt_var_map.count("repl-follow-max-batches")) {
			this->_wal_follow_max_batches = opt_var_map["repl-follow-max-batches"].as<int>();
		}
		if (opt_var_map.count("repl-follow-max-bytes")) {
			this->_wal_follow_max_bytes = opt_var_map["repl-follow-max-bytes"].as<int>();
		}
		if (opt_var_map.count("repl-follow-poll-interval-usec")) {
			this->_wal_follow_poll_interval_usec = opt_var_map["repl-follow-poll-interval-usec"].as<int>();
		}
		if (opt_var_map.count("repl-follow-batch-delay-usec")) {
			this->_wal_follow_batch_delay_usec = opt_var_map["repl-follow-batch-delay-usec"].as<int>();
		}

		if (opt_var_map.count("flush-all-enabled")) {
			log_notice("  flush_all_enabled: %d -> %d", this->_flush_all_enabled, opt_var_map["flush-all-enabled"].as<bool>());
			this->_flush_all_enabled = opt_var_map["flush-all-enabled"].as<bool>();
		}

		if (opt_var_map.count("reap-expired")) {
			log_notice("  reap_expired: %d -> %d", this->_reap_expired, opt_var_map["reap-expired"].as<bool>());
			this->_reap_expired = opt_var_map["reap-expired"].as<bool>();
		}
		if (opt_var_map.count("reap-expired-interval")) {
			log_notice("  reap_expired_interval: %d -> %d", this->_reap_expired_interval, opt_var_map["reap-expired-interval"].as<int>());
			this->_reap_expired_interval = opt_var_map["reap-expired-interval"].as<int>();
		}
		if (opt_var_map.count("reap-expired-chunk-size")) {
			log_notice("  reap_expired_chunk_size: %d -> %d", this->_reap_expired_chunk_size, opt_var_map["reap-expired-chunk-size"].as<int>());
			this->_reap_expired_chunk_size = opt_var_map["reap-expired-chunk-size"].as<int>();
		}
		if (opt_var_map.count("reap-expired-chunk-sleep-msec")) {
			log_notice("  reap_expired_chunk_sleep_msec: %d -> %d", this->_reap_expired_chunk_sleep_msec, opt_var_map["reap-expired-chunk-sleep-msec"].as<int>());
			this->_reap_expired_chunk_sleep_msec = opt_var_map["reap-expired-chunk-sleep-msec"].as<int>();
		}
		if (opt_var_map.count("storage-check-interval")) {
			log_notice("  storage_check_interval: %d -> %d", this->_storage_check_interval, opt_var_map["storage-check-interval"].as<int>());
			this->_storage_check_interval = opt_var_map["storage-check-interval"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-interval")) {
			log_notice("  rocksdb_blob_compact_interval: %d -> %d", this->_rocksdb_blob_compact_interval, opt_var_map["rocksdb-blob-compact-interval"].as<int>());
			this->_rocksdb_blob_compact_interval = opt_var_map["rocksdb-blob-compact-interval"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-percent")) {
			log_notice("  rocksdb_blob_compact_percent: %d -> %d", this->_rocksdb_blob_compact_percent, opt_var_map["rocksdb-blob-compact-percent"].as<int>());
			this->_rocksdb_blob_compact_percent = opt_var_map["rocksdb-blob-compact-percent"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-min-mb")) {
			log_notice("  rocksdb_blob_compact_min_mb: %d -> %d", this->_rocksdb_blob_compact_min_mb, opt_var_map["rocksdb-blob-compact-min-mb"].as<int>());
			this->_rocksdb_blob_compact_min_mb = opt_var_map["rocksdb-blob-compact-min-mb"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-pause-ms")) {
			log_notice("  rocksdb_blob_compact_pause_ms: %d -> %d", this->_rocksdb_blob_compact_pause_ms, opt_var_map["rocksdb-blob-compact-pause-ms"].as<int>());
			this->_rocksdb_blob_compact_pause_ms = opt_var_map["rocksdb-blob-compact-pause-ms"].as<int>();
		}
		if (opt_var_map.count("rocksdb-blob-compact-min-free-percent")) {
			log_notice("  rocksdb_blob_compact_min_free_percent: %d -> %d", this->_rocksdb_blob_compact_min_free_percent, opt_var_map["rocksdb-blob-compact-min-free-percent"].as<int>());
			this->_rocksdb_blob_compact_min_free_percent = opt_var_map["rocksdb-blob-compact-min-free-percent"].as<int>();
		}

		// The remaining rocksdb options require reopening the DB (block cache,
		// write buffers, WAL retention, sync-writes, storage-type). We do NOT
		// hot-reload them; instead warn that a restart is required if the
		// config value differs from the running value. This mirrors how
		// non-reloadable options are treated (cf. storage-type in load()).
		if (opt_var_map.count("rocksdb-block-cache-size-mb")
				&& opt_var_map["rocksdb-block-cache-size-mb"].as<uint64_t>() != this->_rocksdb_block_cache_size_mb) {
			log_warning("rocksdb-block-cache-size-mb changed in config (%llu -> %llu) but requires reopening the DB; restart flared to apply",
					(unsigned long long)this->_rocksdb_block_cache_size_mb,
					(unsigned long long)opt_var_map["rocksdb-block-cache-size-mb"].as<uint64_t>());
		}
		if (opt_var_map.count("rocksdb-write-buffer-size-mb")
				&& opt_var_map["rocksdb-write-buffer-size-mb"].as<uint64_t>() != this->_rocksdb_write_buffer_size_mb) {
			log_warning("rocksdb-write-buffer-size-mb changed in config (%llu -> %llu) but requires reopening the DB; restart flared to apply",
					(unsigned long long)this->_rocksdb_write_buffer_size_mb,
					(unsigned long long)opt_var_map["rocksdb-write-buffer-size-mb"].as<uint64_t>());
		}
		if (opt_var_map.count("rocksdb-max-write-buffer-number")
				&& opt_var_map["rocksdb-max-write-buffer-number"].as<int>() != this->_rocksdb_max_write_buffer_number) {
			log_warning("rocksdb-max-write-buffer-number changed in config (%d -> %d) but requires reopening the DB; restart flared to apply",
					this->_rocksdb_max_write_buffer_number,
					opt_var_map["rocksdb-max-write-buffer-number"].as<int>());
		}
		if (opt_var_map.count("rocksdb-wal-ttl-seconds")
				&& opt_var_map["rocksdb-wal-ttl-seconds"].as<uint64_t>() != this->_rocksdb_wal_ttl_seconds) {
			log_warning("rocksdb-wal-ttl-seconds changed in config (%llu -> %llu) but requires reopening the DB; restart flared to apply",
					(unsigned long long)this->_rocksdb_wal_ttl_seconds,
					(unsigned long long)opt_var_map["rocksdb-wal-ttl-seconds"].as<uint64_t>());
		}
		if (opt_var_map.count("rocksdb-max-total-wal-size-mb")
				&& opt_var_map["rocksdb-max-total-wal-size-mb"].as<uint64_t>() != this->_rocksdb_max_total_wal_size_mb) {
			log_warning("rocksdb-max-total-wal-size-mb changed in config (%llu -> %llu) but requires reopening the DB; restart flared to apply",
					(unsigned long long)this->_rocksdb_max_total_wal_size_mb,
					(unsigned long long)opt_var_map["rocksdb-max-total-wal-size-mb"].as<uint64_t>());
		}
		if (opt_var_map.count("rocksdb-wal-size-limit-mb")
				&& opt_var_map["rocksdb-wal-size-limit-mb"].as<uint64_t>() != this->_rocksdb_wal_size_limit_mb) {
			log_warning("rocksdb-wal-size-limit-mb changed in config (%llu -> %llu) but requires reopening the DB; restart flared to apply",
					(unsigned long long)this->_rocksdb_wal_size_limit_mb,
					(unsigned long long)opt_var_map["rocksdb-wal-size-limit-mb"].as<uint64_t>());
		}
		if (opt_var_map.count("rocksdb-blob-gc")
				&& opt_var_map["rocksdb-blob-gc"].as<bool>() != this->_rocksdb_blob_gc) {
			log_warning("rocksdb-blob-gc changed in config (%s -> %s) but requires reopening the DB; restart flared to apply",
					this->_rocksdb_blob_gc ? "true" : "false",
					opt_var_map["rocksdb-blob-gc"].as<bool>() ? "true" : "false");
		}
		if (opt_var_map.count("rocksdb-sync-writes")
				&& opt_var_map["rocksdb-sync-writes"].as<bool>() != this->_rocksdb_sync_writes) {
			log_warning("rocksdb-sync-writes changed in config (%s -> %s) but requires reopening the DB; restart flared to apply",
					this->_rocksdb_sync_writes ? "true" : "false",
					opt_var_map["rocksdb-sync-writes"].as<bool>() ? "true" : "false");
		}

		if (opt_var_map.count("replication-type")) {
			log_notice("  replication_type:       %s -> %s", this->_replication_type.c_str(), opt_var_map["replication-type"].as<string>().c_str());

			cluster::replication t;
			if (cluster::replication_cast(opt_var_map["replication-type"].as<string>(), t) < 0) {
				log_warning("unknown replication type [%s]", opt_var_map["replication-type"].as<string>().c_str());
				throw -1;
			}
			this->_replication_type = opt_var_map["replication-type"].as<string>();
		}

		if (opt_var_map.count("thread-pool-size")) {
			string err;
			if (!option_limits::check_thread_pool_size(opt_var_map["thread-pool-size"].as<int>(), err)) {
				log_err("  %s: keeping thread_pool_size %d", err.c_str(), this->_thread_pool_size);
			} else {
				log_notice("  thread_pool_size:       %d -> %d", this->_thread_pool_size, opt_var_map["thread-pool-size"].as<int>());
				this->_thread_pool_size = opt_var_map["thread-pool-size"].as<int>();
			}
		}
		// read at start only, but a value outside the supported range is named here too
		// rather than left in the file to fail the next start
		if (opt_var_map.count("proxy-concurrency")) {
			string err;
			if (!option_limits::check_proxy_concurrency(opt_var_map["proxy-concurrency"].as<int>(), err)) {
				log_err("  %s: not applied (the next start refuses it); keeping proxy_concurrency %d", err.c_str(), this->_proxy_concurrency);
			}
		}
		if (opt_var_map.count("mutex-slot")) {
			string err;
			if (!option_limits::check_mutex_slot(opt_var_map["mutex-slot"].as<int>(), err)) {
				log_err("  %s: not applied (the next start refuses it); keeping mutex_slot %d", err.c_str(), this->_mutex_slot);
			}
		}

		vector<cluster::index_server> index_servers = ini_option_object().get_index_servers();
		if (opt_var_map.count("index-servers")) {
			ostringstream ss;
			for (vector<cluster::index_server>::iterator it = index_servers.begin(); it != index_servers.end(); it++) {
				if (it != index_servers.begin()) {
					ss << ",";
				}
				ss << it->index_server_name.c_str() << ":" << it->index_server_port;
			}
			log_notice("  index_servers:          %s -> %s", ss.str().c_str(),  opt_var_map["index-servers"].as<string>().c_str());
		} else {
			if (index_servers.size() > 0) {
				cluster::index_server is = index_servers[0];
				if (opt_var_map.count("index-server-name")) {
					log_notice(" index_server_name: %s -> %s", is.index_server_name.c_str(), opt_var_map["index-server-name"].as<string>().c_str());
				}
				if (opt_var_map.count("index-server-port")) {
					log_notice(" index_server_port: %d -> %d", is.index_server_port, opt_var_map["index-server-port"].as<int>());
				}
			}
		}

		// Index servers are provided on the COMMAND LINE (--index-server-name /
		// --index-server-port), not in the reloadable config file, and do not
		// change at runtime. reload() re-parses only the config FILE, so on a
		// normal SIGHUP opt_var_map has no index-server entries and
		// _process_index_servers() would fail its "index-server-name is required"
		// check, throw, and make reload() reject the WHOLE file as invalid —
		// silently discarding every runtime-tunable change (rocksdb WAL settings,
		// cluster-replication mode, ...). That is why config changes never took
		// effect at runtime. Only re-process index servers when the reloaded file
		// actually specifies them; otherwise keep the ones set at startup.
		if (opt_var_map.count("index-servers")
				|| opt_var_map.count("index-server-name")
				|| opt_var_map.count("index-server-port")) {
			if (this->_process_index_servers(opt_var_map) < 0) {
				throw -1;
			}
		}

		if (opt_var_map.count("read-unavailable-error")) {
			log_notice("  read_unavailable_error: %d -> %d", this->_read_unavailable_error, opt_var_map["read-unavailable-error"].as<bool>());
			this->_read_unavailable_error = opt_var_map["read-unavailable-error"].as<bool>();
		}
		if (opt_var_map.count("max-total-thread-queue")) {
			log_notice("  max_total_thread_queue: %u -> %u", this->_max_total_thread_queue, opt_var_map["max-total-thread-queue"].as<uint32_t>());
			this->_max_total_thread_queue = opt_var_map["max-total-thread-queue"].as<uint32_t>();
		}

		if (opt_var_map.count("noreply-window-limit")) {
			log_notice("  noreply_window_limit: %d -> %d", this->_noreply_window_limit, opt_var_map["noreply-window-limit"].as<int>());
			this->_noreply_window_limit = opt_var_map["noreply-window-limit"].as<int>();
		}

		if (opt_var_map.count("time-watcher-enabled")) {
			log_notice("  time_watcher_enabled: %s -> %s",
					this->_time_watcher_enabled ? "true" : "false",
					opt_var_map["time-watcher-enabled"].as<bool>() ? "true" : "false");
			this->_time_watcher_enabled = opt_var_map["time-watcher-enabled"].as<bool>();
		}

		if (opt_var_map.count("time-watcher-polling-interval-msec")) {
			log_notice("  time_watcher_polling_interval_msec: %u -> %u", this->_time_watcher_polling_interval_msec, opt_var_map["time-watcher-polling-interval-msec"].as<uint32_t>());
			this->_time_watcher_polling_interval_msec = opt_var_map["time-watcher-polling-interval-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-access-watch-threshold-warn-msec")) {
			log_notice("  storage_access_watch_threshold_warn_msec: %u -> %u", this->_storage_access_watch_threshold_warn_msec, opt_var_map["storage-access-watch-threshold-warn-msec"].as<uint32_t>());
			this->_storage_access_watch_threshold_warn_msec = opt_var_map["storage-access-watch-threshold-warn-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("storage-access-watch-threshold-ping-ng-msec")) {
			log_notice("  storage_access_watch_threshold_ping_ng_msec: %u -> %u", this->_storage_access_watch_threshold_ping_ng_msec, opt_var_map["storage-access-watch-threshold-ping-ng-msec"].as<uint32_t>());
			this->_storage_access_watch_threshold_ping_ng_msec = opt_var_map["storage-access-watch-threshold-ping-ng-msec"].as<uint32_t>();
		}

		if (opt_var_map.count("cluster-replication")) {
			log_notice("  cluster_replication: %s -> %s",
					this->_cluster_replication ? "true" : "false",
					opt_var_map["cluster-replication"].as<bool>() ? "true" : "false");
			this->_cluster_replication = opt_var_map["cluster-replication"].as<bool>();
		}

		if (opt_var_map.count("cluster-replication-server-name")) {
			log_notice("  cluster_replication_server_name: %s -> %s", this->_cluster_replication_server_name.c_str(), opt_var_map["cluster-replication-server-name"].as<string>().c_str());
			this->_cluster_replication_server_name = opt_var_map["cluster-replication-server-name"].as<string>();
		}

		if (opt_var_map.count("cluster-replication-server-port")) {
			log_notice("  cluster_replication_server_port: %d -> %d", this->_cluster_replication_server_port, opt_var_map["cluster-replication-server-port"].as<int>());
			this->_cluster_replication_server_port = opt_var_map["cluster-replication-server-port"].as<int>();
		}

		if (opt_var_map.count("cluster-replication-mode")) {
			log_notice("  cluster_replication_mode: %s -> %s",
					this->_cluster_replication_mode.c_str(),
					opt_var_map["cluster-replication-mode"].as<string>().c_str());
			cluster_replication::mode m;
			if (cluster_replication::mode_cast(opt_var_map["cluster-replication-mode"].as<string>(), m) < 0) {
				log_warning("unknown cluster replication mode [%s]", opt_var_map["cluster-replication-mode"].as<string>().c_str());
				throw -1;
			}
			this->_cluster_replication_mode = opt_var_map["cluster-replication-mode"].as<string>();
		}

		{
			// absent = the default (true): every reload states it fully
			bool sp = opt_var_map.count("cluster-replication-snapshot-push")
				? opt_var_map["cluster-replication-snapshot-push"].as<bool>() : true;
			if (sp != this->_cluster_replication_snapshot_push) {
				log_notice("  cluster_replication_snapshot_push: %s -> %s",
						this->_cluster_replication_snapshot_push ? "true" : "false", sp ? "true" : "false");
			}
			this->_cluster_replication_snapshot_push = sp;
		}

	} catch (int e) {
		ostringstream ss;
		ss << option << endl;
		log_warning("%s", ss.str().c_str());
		return -1;
	}

	return 0;
}
// }}}

// {{{ protected methods
// }}}

// {{{ private methods
/**
 *	setup cli option
 */
int ini_option::_setup_cli_option(program_options::options_description& option) {
	option.add_options()
		("config,f",					program_options::value<string>(),	"path to config file")
		("pid,p",							program_options::value<string>(),	"path to pid file")
		("stderr,s",																						"output log to stderr")
		("version,v",																						"display version")
		("help,h",																							"display this help");

	return 0;
}

/**
 *	setup config option
 */
int ini_option::_setup_config_option(program_options::options_description& option) {
	option.add_options()
		("back-log",								program_options::value<int>(),			"listen backlog (startup only; the kernel caps it at net.core.somaxconn)")
		("daemonize",																										"run as daemon")
		("data-dir",								program_options::value<string>(),		"data directory")
		("index-servers",						program_options::value<string>(),		"index servers (name:port,...)")
		("index-server-name",				program_options::value<string>(),		"index server name")
		("index-server-port",				program_options::value<int>(),	 		"index server port")
		("log-facility",						program_options::value<string>(),		"log facility (dynamic)")
		("max-connection",					program_options::value<int>(),			"max concurrent connections to accept, one thread each; a new one beyond it is closed at once (dynamic; a reload raises RLIMIT_NOFILE to 2 x this + 16 as far as the hard limit allows)")
		("mutex-slot",							program_options::value<int>(),			"mutex slot size for storage I/O")
#ifdef ENABLE_MYSQL_REPLICATION
		("mysql-replication",																						"enable mysql replication")
		("mysql-replication-port",	program_options::value<int>(),			"mysql replication port")
		("mysql-replication-id",		program_options::value<uint32_t>(),	"mysql replication server id")
		("mysql-replication-db",		program_options::value<string>(),		"mysql replication database")
		("mysql-replication-table",	program_options::value<string>(),		"mysql replication table")
#endif
		("noreply-window-limit",		program_options::value<int>(),			"noreply window limit")
		("shutdown-forward-drain-msec",	program_options::value<int>(),			"on a graceful stop, how long the forwarding threads keep sending the in-cluster forwards still queued to replicas before they stop (msec, 0 = do not wait)")
		("proxy-forward-hold-msec",	program_options::value<int>(),			"how long an in-cluster forward to a replica that does not answer is kept and sent again, resolving the replica's name on each try, before it is dropped and counted (msec, 0 = the 4 quick tries of before)")
		("master-wait-msec",	program_options::value<int>(),			"how long a write to a partition without a master (its master is down in the node map during a planned handover) waits for a master before it fails (msec, 0 = fail at once as before)")
		("net-read-timeout",				program_options::value<int>(),			"network read timeout (sec) (dynamic)")
		("client-idle-timeout",				program_options::value<int>(),			"idle timeout of the connections flared accepts (clients), sec; 0 or unset = net-read-timeout. A reload without it in the config file goes back to net-read-timeout (dynamic)")
		("proxy-concurrency",				program_options::value<int>(),			"proxy request concurrency for each node")
		("reconstruction-interval",	program_options::value<int>(),			"master/slave dump interval in usec (dynamic)")
		("reconstruction-bwlimit",	program_options::value<int>(),			"master/slave dump limit I/O bandwidth; KBytes per second (dynamic)")
		("replication-type",				program_options::value<string>(),		"replication type (async, sync) (dynamic)")
		("server-name",							program_options::value<string>(),		"my server name")
		("server-port",							program_options::value<int>(),			"my server port")
		("server-socket",						program_options::value<string>(),		"my server unix domain socket (optional)")
		("stack-size",							program_options::value<int>(),			"thread stack size (kb)")
		("storage-ap",							program_options::value<uint32_t>(),	"storage size of record alignment by power of 2 (tch)")
		("storage-fp",							program_options::value<uint32_t>(),	"storage size of free block pool by power of 2 (tch)")
		("storage-bucket-size",			program_options::value<uint64_t>(),	"number of elements of the bucket array (tch)")
		("storage-cache-size",			program_options::value<int>(),			"storage header cache size")
		("storage-compress",				program_options::value<string>(),		"storage compress type (deflate, bz2, tcbs) (tch)")
		("storage-large",																								"use large storage (tch)")
		("storage-lmemb",						program_options::value<int>(),			"number of members in each leaf page (tcb)")
		("storage-nmemb",						program_options::value<int>(),			"number of members in each non-leaf page (tcb")
		("storage-dfunit",					program_options::value<int32_t>(),	"unit step number of auto defragmentation of a database object (tch/tcb)")
		("storage-type",						program_options::value<string>(),		"storage type (tch:tokyo cabinet hash database, tcb:tokyo cabinet b+tree database, kch:kyoto cabinet hash database)")
		("thread-pool-size",				program_options::value<int>(),			"thread pool size (dynamic)")
		("proxy-prior-netmask",			program_options::value<uint32_t>(),	"proxy prior netmask")
		("max-total-thread-queue",	program_options::value<uint32_t>(),	"max thread queue length (dynamic)")
		("read-unavailable-error",	program_options::value<bool>(),	"answer SERVER_ERROR instead of a miss when a get cannot be served (forward to the master failed, no partition, enqueue or storage error); for flare used as the primary store (default false = legacy miss, dynamic)")
		("time-watcher-enabled",												program_options::value<bool>(),			"time watcher enabled")
		("time-watcher-polling-interval-msec",					program_options::value<uint32_t>(),	"time watcher polling interval (msec)")
		("storage-access-watch-threshold-warn-msec",		program_options::value<uint32_t>(),	"threshold to log error when a thread accessing storage long time (msec)")
		("storage-access-watch-threshold-ping-ng-msec",	program_options::value<uint32_t>(),	"threshold to return ping ng when a thread accessing storage long time (msec)")
		("cluster-replication",							program_options::value<bool>(),		"enable cluster replication")
		("cluster-replication-server-name",	program_options::value<string>(),	"destination server name to replicate over cluster (dynamic)")
		("cluster-replication-server-port",	program_options::value<int>(),		"destination server port to replicate over cluster (dynamic)")
		("cluster-replication-concurrency",	program_options::value<int>(),		"concurrency to replicate over cluster")
		("cluster-replication-mode",				program_options::value<string>(),	"cluster replication mode (write, read, both) (write)")
		("cluster-replication-snapshot-push",	program_options::value<bool>(),		"cross-cluster seed may use a snapshot push (default true; false = per-key dump only, the destination keeps its history)")
		("rocksdb-block-cache-size-mb",		program_options::value<uint64_t>(),	"RocksDB block cache size in MB (default 512, rocksdb only)")
		("rocksdb-write-buffer-size-mb",	program_options::value<uint64_t>(),	"RocksDB memtable write buffer size in MB (default 64, rocksdb only)")
		("rocksdb-max-write-buffer-number",	program_options::value<int>(),		"RocksDB max number of memtables (default 3, rocksdb only)")
		("rocksdb-wal-ttl-seconds",				program_options::value<uint64_t>(),	"RocksDB WAL retention window in seconds; controls how far a slave may fall behind before full-dump is forced (default 86400, rocksdb only)")
		("rocksdb-wal-size-limit-mb",			program_options::value<uint64_t>(),	"RocksDB WAL retention size cap in MB (default 10240, rocksdb only)")
		("rocksdb-max-total-wal-size-mb",		program_options::value<uint64_t>(),	"RocksDB live WAL bound in MB: past it memtables flush and the WAL switches files. Keep it above rocksdb-max-write-buffer-number x rocksdb-write-buffer-size-mb so the memtable decides when to flush: a small bound makes small L0 files and L0 reaches the write stop trigger. A soft threshold, not a cap: while the flush is slow the live WAL grows past it (up to bound + max-write-buffer-number x write-buffer-size-mb, see rocksdb_live_wal_bytes); a kill -9 replays the live WAL of that moment; on tmpfs it is memory (default 256, 0 = RocksDB default, rocksdb only)")
		("rocksdb-blob-gc",							program_options::value<bool>(),		"RocksDB blob garbage collection: compactions rewrite the live values of old blob files so overwritten values >= 4 KB are reclaimed (default true, rocksdb only)")
		("rocksdb-sync-writes",						program_options::value<bool>(),		"force fsync on every RocksDB write for strict durability (default false, rocksdb only)")
		("rocksdb-resync-failure-threshold",program_options::value<int>(),		"consecutive WAL/dump resync failures before the slave self-demotes to down state; data is preserved (default 3, rocksdb only)")
		("rocksdb-wal-max-batch-bytes",		program_options::value<uint64_t>(),	"max size of a single replicated RocksDB WriteBatch; batches beyond this abort WAL sync and fall back to full dump (default 16MB, 0 disables, rocksdb only)")
		("rocksdb-wal-sync-bwlimit",			program_options::value<int>(),		"bandwidth limit in KB/s for WAL incremental sync; 0 inherits reconstruction-bwlimit (default 0, rocksdb only)")
		("rocksdb-wal-sync-interval",			program_options::value<int>(),		"inter-batch delay in usec for WAL incremental sync; 0 inherits reconstruction-interval (default 0, rocksdb only)")
		("rocksdb-rebuild-reserve-bytes",		program_options::value<long long>(),	"bytes kept free besides the staging copy during a rebuild (compaction, WAL catch-up, quarantine). UNSET = staged rebuilds STOP (stats rebuild_blocked=reserve_unset); no default is assumed (dynamic, rocksdb only)")
		("rocksdb-backup-keep",					program_options::value<int>(),		"number of on-disk named backups (checkpoints) to retain under data-dir/backups/; oldest pruned by name order (default 7, dynamic, rocksdb only)")
		("rocksdb-snapshot-bwlimit",			program_options::value<int>(),		"bandwidth cap in KB/s for serving a snapshot-bootstrap stream (repl_snapshot); 0 = unlimited (default 32768 = ~256 Mbps, dynamic, rocksdb only)")
		("rocksdb-snapshot-attach-pin",			program_options::value<bool>(),		"concurrent seed, serving side: a repl_snapshot request that offers a seed token pins file deletions only until the receiver's WAL reader is served its first slice from the checkpoint sequence (or seed-attach-timeout-ms, or the serve ends), instead of for the whole serve. off = every serve keeps the whole-serve pin (the rollback); requests without a token always do (default on, dynamic, rocksdb only)")
		("rocksdb-snapshot-serve-slots-in-cluster",	program_options::value<int>(),	"snapshot serves to in-cluster peers that may run at once (attach-pin serves only; a serve that keeps the whole-serve pin runs alone on the node); a further one is answered busy (default 1, 1..16, dynamic, rocksdb only)")
		("rocksdb-snapshot-serve-slots-external",	program_options::value<int>(),	"snapshot serves to external followers that may run at once, a class of its own next to the in-cluster slots (attach-pin serves only; see rocksdb-snapshot-serve-slots-in-cluster); a further one is answered busy (default 1, 1..16, dynamic, rocksdb only)")
		("seed-attach-timeout-ms",			program_options::value<int>(),		"concurrent seed, serving side: longest the attach pin is held while the receiver's WAL reader has not been served its first slice from the checkpoint sequence; after it the pin is released and the serve goes on (default 120000, 1..600000, dynamic, rocksdb only)")
		("seed-concurrent-wal",				program_options::value<string>(),	"concurrent seed, receiving side of an in-cluster rebuild: auto = offer the seed token and, when the master answers with the capability, read its WAL into a spool while the snapshot arrives; off = the serial rebuild (default auto, dynamic, rocksdb only)")
		("seed-wal-spool-max-bytes",			program_options::value<uint64_t>(),	"concurrent seed, receiving side: cap of the rebuild's WAL spool in bytes; at the cap the reader pauses and never drops (default 0 = auto: min(free - files - floor, 25 % of the device, 256 GiB); a RAM-backed data dir: 10 % of the memory room; dynamic, rocksdb only)")
		("seed-spool-max-lag-s",			program_options::value<int>(),		"concurrent seed, receiving side: a batch held in memory longer than this without becoming durable ends the seed (spool_disk_slow) (default 120, 1..86400, dynamic, rocksdb only)")
		("seed-wal-reader-max-bps",			program_options::value<uint64_t>(),	"concurrent seed, receiving side: ceiling of the WAL reader's rate in bytes per second, so a catch-up after a pause cannot starve the snapshot on a shared NIC (default 67108864, 0 = none, dynamic, rocksdb only)")
		("external-follower-peers",			program_options::value<string>(),	"comma-separated addresses of external followers (standbys outside the node map) allowed to pull this node's WAL and snapshot; only these peers are subject to the external-follower-* caps, in-cluster replicas never are (default empty = none, dynamic)")
		("external-follower-max-followers",	program_options::value<int>(),		"distinct external followers served at once per node (= per partition master); further ones get SERVER_ERROR external_follower_limit; 0 = unlimited (default 1, dynamic)")
		("external-follower-wal-max-batches",	program_options::value<uint64_t>(),	"cap on WAL batches per repl_sync_wal response to an external follower; the client's own limit cannot exceed it; 0 = no cap (default 0, dynamic)")
		("external-follower-wal-max-bytes",	program_options::value<uint64_t>(),	"cap on bytes per repl_sync_wal response to an external follower; 0 = no cap (default 0, dynamic)")
		("external-follower-snapshot-max-concurrent",	program_options::value<int>(),	"cap on concurrent repl_snapshot serves to external followers (the node still serves one snapshot at a time); 0 = no extra cap (default 0, dynamic)")
		("external-follower-snapshot-bwlimit",	program_options::value<int>(),	"bandwidth cap in KB/s for snapshot serves to external followers, applied on top of rocksdb-snapshot-bwlimit (the smaller wins); 0 = no extra cap (default 0, dynamic)")
		("external-follower-dial",	program_options::value<string>(),	"reverse dial: comma-separated host:port of external standbys that THIS node connects to while it is a partition master; the standby then pulls over that connection (every host must also be in external-follower-peers; default empty = none, dynamic)")
		("external-follower-dial-interval-ms",	program_options::value<int>(),	"base wait before dialing a standby again after its connection ended; failed dials back off by doubling up to 60 s (default 5000, dynamic)")
		("external-follower-cluster-id",	program_options::value<string>(),	"the cluster id (FlareCluster UID) this node names in its reverse-dial hello; a standby refuses another cluster's master (default empty = no dial, dynamic)")
		("external-follower-retire-drain-ms",	program_options::value<int>(),	"tail drain: how long a demoted master keeps its dial connection to hand the standby the rest of its WAL up to its last position, then closes it (1000..600000, default 30000, dynamic)")
		("external-follower-retire-pin-bytes",	program_options::value<uint64_t>(),	"tail drain: the most WAL the retiring pin may keep beyond what was there when it began; past it the tail is not handed over (default 268435456, 0 = no limit, dynamic)")
		("external-follower-retire-max-lsn",	program_options::value<uint64_t>(),	"tail drain: a standby more than this many sequences short of the master's last position at the demotion gets no tail (default 2000000, 0 = no limit, dynamic)")
		("flush-all-enabled",					program_options::value<bool>(),		"administrative gate for the flush_all op; false refuses it with SERVER_ERROR (default true, dynamic)")
		("repl-identity-forward",			program_options::value<bool>(),		"carry the source's replication identity on forwarded writes so the destination orders them against the WAL stream (SAF-10b); enable only when every node understands it (default false, dynamic)")
		("repl-follow-enabled",				program_options::value<bool>(),		"run a continuous WAL follower on an active RocksDB slave so a blip is recovered from the applied position without a rebuild (SAF-10c); requires repl-identity-forward cluster-wide (default false, dynamic)")
		("repl-follow-max-batches",			program_options::value<int>(),		"bound on WAL batches per follow response (default 4096, dynamic)")
		("repl-follow-max-bytes",			program_options::value<int>(),		"bound on WAL bytes per follow response (default 4194304, dynamic)")
		("repl-follow-poll-interval-usec",	program_options::value<int>(),		"how often an idle follower asks its source again (default 200000, dynamic)")
		("repl-follow-batch-delay-usec",	program_options::value<int>(),		"pause after every follow response that applied changes, throttling catch-up (default 0 = none, dynamic)")
		("reap-expired",						program_options::value<bool>(),		"enable the background expire crawler that physically deletes past-expire keys on the partition master (default true, dynamic, rocksdb only)")
		("reap-expired-interval",				program_options::value<int>(),		"seconds between full expire sweeps (default 300, dynamic, rocksdb only)")
		("reap-expired-chunk-size",				program_options::value<int>(),		"keys scanned per chunk before the throttle sleep (default 10000, dynamic, rocksdb only)")
		("reap-expired-chunk-sleep-msec",		program_options::value<int>(),		"throttle sleep between chunks in msec (default 100, dynamic, rocksdb only)")
		("metrics-server-port",					program_options::value<int>(),		"port for the native Prometheus /metrics endpoint; 0 = disabled (default 0, static)")
		("storage-check-interval",				program_options::value<int>(),		"seconds between periodic full-checksum storage integrity checks; 0 = disabled (default 0, dynamic, rocksdb only)")
		("rocksdb-blob-compact-interval",	program_options::value<int>(),		"seconds between checks for blob garbage RocksDB's GC left behind; when found, SSTs are compacted one at a time until it is below the thresholds; 0 = off (default 600, dynamic, rocksdb only)")
		("rocksdb-blob-compact-percent",		program_options::value<int>(),		"compact while the blob garbage is at least this percent of the blob file bytes (default 50, dynamic, rocksdb only)")
		("rocksdb-blob-compact-min-mb",		program_options::value<int>(),		"and at least this many MB (default 512, dynamic, rocksdb only)")
		("rocksdb-blob-compact-pause-ms",	program_options::value<int>(),		"pause between two SST compactions (default 1000, dynamic, rocksdb only)")
		("rocksdb-blob-compact-min-free-percent",	program_options::value<int>(),	"compact one SST only if, after its largest possible output (the SST and the live values of the blob files it may reference) and a margin, at least this percent of the data dir stays free; a local backup holds the files a compaction replaces until the next backup (default 25, 0 = no check, dynamic, rocksdb only)");

	return 0;
}


int ini_option::_process_index_servers(program_options::variables_map& opt_var_map) {
	vector<cluster::index_server> v;
	if (opt_var_map.count("index-servers")) {
		static const char * pattern = ",?\\s*([^,:\\s]+):(\\d+)";
		string index_servers = opt_var_map["index-servers"].as<string>();
		static const boost::regex e(pattern);
		boost::smatch match;
		string::const_iterator start = index_servers.begin();
		string::const_iterator end = index_servers.end();

		while (boost::regex_search(start, end, match, e)) {
			string index_server_name = match.str(1);
			int index_server_port = default_index_server_port;
			try {
				index_server_port = boost::lexical_cast<int>(match.str(2));
			} catch (boost::bad_lexical_cast& e) {
				log_warning("invalid port number %s", match.str(2).c_str());
				return -1;
			}
			cluster::index_server is = { index_server_name, index_server_port };
			v.push_back(is);
			start = match[0].second;
		}

		if (v.size() == 0) {
			log_warning("option [index-servers] is invalid", 0);
			return -1;
		}
		if (opt_var_map.count("index-server-name") || opt_var_map.count("index-server-port")) {
			log_warning("option [index-server-port] is found although [index-servers] is specified", 0);
			return -1;
		}
	} else {
		string index_server_name("");
		int index_server_port(default_index_server_port);

		if (opt_var_map.count("index-server-name")) {
			index_server_name = opt_var_map["index-server-name"].as<string>();
		}
		if (opt_var_map.count("index-server-port")) {
			index_server_port = opt_var_map["index-server-port"].as<int>();
		}
		if (index_server_name.empty()) {
			log_warning("option [index-server-name] is required", 0);
			return -1;
		}
		cluster::index_server is = { index_server_name, index_server_port };
		v.push_back(is);
	}
	pthread_mutex_lock(&this->_mutex_index_servers);
	this->_index_servers = v;
	pthread_mutex_unlock(&this->_mutex_index_servers);
	return 0;
}

// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

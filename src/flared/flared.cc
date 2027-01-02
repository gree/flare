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
 *	flared.cc
 *
 *	implementation of gree::flare::flared (and some other global stuffs)
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <pthread.h>
#include <vector>
#include <sys/stat.h>
#include <unistd.h>
#include "signal_interrupt.h"
#include "connection_limit.h"
#include "flared.h"
#include "connection_tcp.h"
#include "queue_proxy_write.h"
#include "handler_alarm.h"
#include "handler_metrics.h"
#include "handler_reaper.h"
#include "handler_storage_check.h"
#include "handler_blob_gc.h"
#include "handler_request.h"
#include "op_repl_snapshot_push.h"
#include "external_follower.h"
#include "external_follower_dial.h"
#ifdef ENABLE_MYSQL_REPLICATION
# include "handler_mysql_replication.h"
#endif
#include "show_node.h"
#include "time_watcher.h"
#include "time_watcher_observer.h"

#include "storage_tch.h"
#include "storage_tcb.h"
#ifdef HAVE_LIBKYOTOCABINET
#include "storage_kch.h"
#endif
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#include "wal_archive.h"
#include "wal_standby.h"
#endif

#ifdef ENABLE_K8S_OPERATOR
# include <cstdlib>
#endif

namespace gree {
namespace flare {

namespace {
bool flared_k8s_build() {
#ifdef ENABLE_K8S_OPERATOR
	return true;
#else
	return false;
#endif
}
}	// anonymous namespace


// This variable is set by main thread.
static volatile sig_atomic_t reload_request = 0;

// {{{ global functions
/**
 *	signal handler (SIGTERM/SIGINT)
 */
void sa_term_handler(int sig) {
	if (sig != SIGTERM && sig != SIGINT) {
		return;
	}
	log_notice("received signal [%s] -> requesting shutdown", sig == SIGTERM ? "SIGTERM" : "SIGINT");

	singleton<flared>::instance().request_shutdown();

	return;
}

/**
 *	signal handler (SIGHUP)
 */
void sa_hup_handler(int sig) {
	//
	// Set signal flag. 
	// Reload action is executed in the main loop.
	//
	reload_request = 1;
}

/**
 *	signal handler (SIGUSR1)
 */
void sa_usr1_handler(int sig) {
	// just interrupting -> nothing to do. Async-signal-safe only: no logging
	// (it allocated and locked inside the handler; see signal_interrupt.h)
	sigusr1_interrupt_handler(sig);
}
// }}}

// {{{ external follower caps
// Push the external-follower-* options to the registry the repl_sync_wal /
// repl_snapshot serve paths consult (startup and reload).
static void apply_external_follower_options() {
	external_follower_registry::config c;
	c.peers = external_follower_registry::parse_peers(ini_option_object().get_external_follower_peers());
	const int mf = ini_option_object().get_external_follower_max_followers();
	const int mc = ini_option_object().get_external_follower_snapshot_max_concurrent();
	const int bw = ini_option_object().get_external_follower_snapshot_bwlimit();
	string err;
	if (!external_follower_registry::validate_limits(mf, mc, bw, err)) {
		// never reached through ini_option (load fails, reload keeps the old values);
		// kept so a negative value can never reach the registry as "no limit"
		log_err("%s: external follower limits not changed", err.c_str());
		return;
	}
	c.max_followers = static_cast<unsigned>(mf);
	c.wal_max_batches = ini_option_object().get_external_follower_wal_max_batches();
	c.wal_max_response_bytes = ini_option_object().get_external_follower_wal_max_bytes();
	c.snapshot_max_concurrent = static_cast<unsigned>(mc);
	c.snapshot_bwlimit_kbps = bw;
	c.dial_labels.clear();
	external_follower_dialer::settings ds;
	string derr;
	if (wal_standby::dial::parse_targets(ini_option_object().get_external_follower_dial(), ds.targets, derr)) {
		for (size_t i = 0; i < ds.targets.size(); i++) {
			c.dial_labels.insert(ds.targets[i].label());
		}
		ds.interval_ms = ini_option_object().get_external_follower_dial_interval_ms();
		ds.cluster_id = ini_option_object().get_external_follower_cluster_id();
		ds.retire.drain_ms = ini_option_object().get_external_follower_retire_drain_ms();
		ds.retire.pin_bytes = ini_option_object().get_external_follower_retire_pin_bytes();
		ds.retire.max_lsn = ini_option_object().get_external_follower_retire_max_lsn();
	} else {
		// never reached through ini_option (it validates); no dial rather than a wrong one
		log_err("%s: no reverse dial", derr.c_str());
		ds.targets.clear();
		c.dial_labels.clear();
	}
	external_follower_registry::instance().configure(c);
	// the dial follows this node's mastership (told by every node map change)
	static bool listener_set = false;
	if (!listener_set) {
		external_follower_registry::instance().set_master_listener(
			boost::bind(&external_follower_dialer::note_master, &external_follower_dialer::instance(), _1, _2));
		listener_set = true;
	}
	external_follower_dialer::instance().configure(ds);
}
// }}}

// {{{ ctor/dtor
/**
 *	ctor for flared
 */
flared::flared():
		_server(NULL),
		_thread_index(NULL),
		_req_thread_pool(NULL),
		_other_thread_pool(NULL),
		_cluster(NULL),
		_storage(NULL),
		_drain_baseline_set(false),
		_drain_dropped0(0),
		_drain_failed0(0) {
}

/**
 *	dtor for flared
 */
flared::~flared() {
	// Tear cluster_replication down FIRST, while its thread pool and the
	// cluster are still alive. _cluster_replication is a shared_ptr member;
	// left to itself it is destroyed only AFTER this dtor body returns, at
	// which point _other_thread_pool (the pool it holds as _thread_pool) has
	// already been delete'd below — so ~cluster_replication()->stop() would
	// walk a freed thread pool and abort with "pure virtual method called".
	// Stopping and releasing it here, before those deletes, keeps every
	// pointer it touches valid. stop() is a no-op when replication was never
	// started; when it was, this is the only place it can be stopped safely.
	if (this->_cluster_replication) {
		this->_cluster_replication->stop();
		this->_cluster_replication.reset();
	}

	delete this->_storage;
	this->_storage = NULL;

	delete this->_server;
	this->_server = NULL;

	delete this->_req_thread_pool;
	this->_req_thread_pool = NULL;

	delete this->_other_thread_pool;
	this->_other_thread_pool = NULL;

	delete this->_thread_index;
	this->_thread_index = NULL;

	delete this->_cluster;
	this->_cluster = NULL;

	delete stats_object;
	stats_object = NULL;

	delete status_object;
	status_object = NULL;

	delete time_watcher_object;
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
namespace {
/**
 *	Refreshes the "alive, still starting" marker while flared opens its
 *	storage and does not listen yet. Stopped (and the marker removed) by stop()
 *	or the destructor; gives up refreshing after startup_marker_max_sec.
 */
class startup_marker_beat {
public:
	static const unsigned startup_marker_max_sec = 3600;
	explicit startup_marker_beat(const char* path) : _path(path), _stop(false), _started(false) {
		pthread_mutex_init(&this->_mutex, NULL);
		pthread_cond_init(&this->_cond, NULL);
		cluster::write_first_index_marker(this->_path.c_str(), time(NULL));
		this->_started = (pthread_create(&this->_thread, NULL, &startup_marker_beat::_run, this) == 0);
		if (!this->_started) {
			unlink(this->_path.c_str());
		}
	}
	~startup_marker_beat() { this->stop(); }
	void stop() {
		if (this->_started) {
			pthread_mutex_lock(&this->_mutex);
			this->_stop = true;
			pthread_cond_signal(&this->_cond);
			pthread_mutex_unlock(&this->_mutex);
			pthread_join(this->_thread, NULL);
			this->_started = false;
			unlink(this->_path.c_str());
		}
	}
private:
	static void* _run(void* arg) {
		startup_marker_beat* self = static_cast<startup_marker_beat*>(arg);
		const time_t begin = time(NULL);
		pthread_mutex_lock(&self->_mutex);
		while (!self->_stop && (unsigned)(time(NULL) - begin) < startup_marker_max_sec) {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_sec += 5;
			pthread_cond_timedwait(&self->_cond, &self->_mutex, &ts);
			if (self->_stop) {
				break;
			}
			cluster::write_first_index_marker(self->_path.c_str(), time(NULL));
		}
		pthread_mutex_unlock(&self->_mutex);
		return NULL;
	}
	std::string _path;
	bool _stop;
	bool _started;
	pthread_t _thread;
	pthread_mutex_t _mutex;
	pthread_cond_t _cond;
};
}

/**
 *	flared application startup procs
 */
int flared::startup(int argc, char **argv) {
	ini_option_object().set_args(argc, argv);
	if (ini_option_object().load() < 0) {
		return -1;
	}

	singleton<logger>::instance().open(this->_ident, ini_option_object().get_log_facility(), ini_option_object().get_log_stderr());
	apply_external_follower_options();
	stats_object = new stats_node();
	stats_object->startup();

	status_object = new status_node();

	log_notice("%s version %s - system logger started", this->_ident.c_str(), PACKAGE_VERSION);

	log_notice("application startup in progress...", 0);

	vector<string> lines = show_node::lines();
	for (vector<string>::iterator line = lines.begin(); line != lines.end(); line++) {
		log_notice("  %s", line->c_str());
	}

	// startup procs
	if (this->_set_resource_limit() < 0) {
		return -1;
	}

	if (ini_option_object().is_daemonize()) {
		if (this->_daemonize() < 0) {
			return -1;
		}
	}

	if (this->_set_signal_handler() < 0) {
		return -1;
	}

	// application objects
	// In K8s operator mode the read timeout of the connections flared opens is
	// 30 s unless net-read-timeout is set explicitly (faster failover
	// detection); accepted connections (clients) use net_read_timeout. The
	// same rule on reload.
	connection_tcp::read_timeout = connection_tcp::effective_read_timeout_ms(flared_k8s_build(),
		ini_option_object().is_net_read_timeout_set(), ini_option_object().get_net_read_timeout());
	connection_tcp::accepted_read_timeout = connection_tcp::effective_accepted_read_timeout_ms(ini_option_object().get_net_read_timeout(),
		ini_option_object().get_client_idle_timeout());
	log_notice("  client idle timeout:    %d ms", connection_tcp::accepted_read_timeout);
	this->_server = new server();
	this->_server->set_back_log(ini_option_object().get_back_log());
#ifndef ENABLE_K8S_OPERATOR
	if (this->_listen() < 0) {
		return -1;
	}
#endif

	this->_thread_index = new AtomicCounter(1);
	this->_req_thread_pool = new thread_pool(ini_option_object().get_thread_pool_size(), ini_option_object().get_stack_size(), this->_thread_index);
	this->_other_thread_pool = new thread_pool(ini_option_object().get_thread_pool_size(), ini_option_object().get_stack_size(), this->_thread_index);

	this->_cluster_replication = shared_cluster_replication(new cluster_replication(this->_other_thread_pool));

	this->_cluster = new cluster(this->_req_thread_pool, this->_other_thread_pool, ini_option_object().get_server_name(), ini_option_object().get_server_port());
	this->_cluster->set_proxy_concurrency(ini_option_object().get_proxy_concurrency());
	this->_cluster->set_reconstruction_interval(ini_option_object().get_reconstruction_interval());
	this->_cluster->set_reconstruction_bwlimit(ini_option_object().get_reconstruction_bwlimit());
	this->_cluster->set_repl_identity_forward(ini_option_object().is_repl_identity_forward());
	this->_cluster->set_wal_follow_limits(ini_option_object().get_wal_follow_max_batches(),
		ini_option_object().get_wal_follow_max_bytes(), ini_option_object().get_wal_follow_poll_interval_usec(),
		ini_option_object().get_wal_follow_batch_delay_usec());
	this->_cluster->set_wal_follow_enabled(ini_option_object().is_wal_follow_enabled());
	this->_cluster->set_replication_type(ini_option_object().get_replication_type());
	this->_cluster->set_max_total_thread_queue(ini_option_object().get_max_total_thread_queue());
	this->_cluster->set_read_unavailable_error(ini_option_object().is_read_unavailable_error());
	this->_cluster->set_noreply_window_limit(ini_option_object().get_noreply_window_limit());
	queue_proxy_write::hold_window_ms = ini_option_object().get_proxy_forward_hold_msec();
	this->_cluster->set_master_wait_ms(ini_option_object().get_master_wait_msec());
	handler_request::set_request_window_ms(ini_option_object().get_master_wait_msec());
	this->_cluster->add_proxy_event_listener(this->_cluster_replication);
#ifdef ENABLE_K8S_OPERATOR
	// In K8s operator mode, override the index server address from environment
	// variables if set. This allows the operator pod's Service ClusterIP to be
	// injected via K8s downward API or ConfigMap, so flared connects to the
	// Lean 4 operator instead of the legacy flarei.
	{
		vector<cluster::index_server> k8s_index_servers = ini_option_object().get_index_servers();
		const char* op_host = std::getenv("FLARE_OPERATOR_HOST");
		const char* op_port = std::getenv("FLARE_OPERATOR_PORT");
		if (op_host != NULL && op_port != NULL) {
			k8s_index_servers.clear();
			cluster::index_server s;
			s.index_server_name = string(op_host);
			s.index_server_port = atoi(op_port);
			k8s_index_servers.push_back(s);
			log_notice("K8s operator mode: using operator at %s:%d as index server",
				op_host, atoi(op_port));
		}
		// A new cluster's operator that waits for the first-build approval
		// answers every request with "SERVER_ERROR first_build_approval_pending".
		// Only that exact answer to the first registration makes flared wait and
		// retry; any other answer exits as before. A connection that cannot be
		// made (refused, timed out, unreachable: a new pod whose IP the network
		// policy has not admitted yet, an operator that is restarting) is also
		// waited out; the wait is bounded absolutely (every connect of it, the
		// first included, has a deadline), see cluster::first_index_connect_budget_ms.
		this->_cluster->set_wait_first_index_connect(true);
		// SIGTERM/SIGINT end the wait at once (the handler only sets the request)
		this->_cluster->set_first_index_stop(boost::bind(&app::is_shutdown_requested, this));
		if (this->_cluster->startup_node(k8s_index_servers,
																		 ini_option_object().get_proxy_prior_netmask()) < 0) {
			return -1;
		}
		// The listening sockets are opened later, AFTER the registration
		// reply was applied AND the storage is open (see below): neither a
		// client nor an operator send can then hang in the kernel backlog of
		// a process that is not serving yet.
	}
#else
	if (this->_cluster->startup_node(ini_option_object().get_index_servers(),
																	 ini_option_object().get_proxy_prior_netmask()) < 0) {
		return -1;
	}
#endif
	// R3: re-validates the read source of this node's copy (idle unless the
	// node is a slave with a validated copy)
	this->_cluster->start_source_validator();

	storage::type t = storage::type_tch;
	storage::type_cast(ini_option_object().get_storage_type(), t);
	switch (t) {
	case storage::type_tch:
		this->_storage = new storage_tch(ini_option_object().get_data_dir(),
				ini_option_object().get_mutex_slot(),
				ini_option_object().get_storage_ap(),
				ini_option_object().get_storage_fp(),
				ini_option_object().get_storage_bucket_size(),
				ini_option_object().get_storage_cache_size(),
				ini_option_object().get_storage_compress(),
				ini_option_object().is_storage_large(),
				ini_option_object().get_storage_dfunit());

		break;
	case storage::type_tcb:
		this->_storage = new storage_tcb(ini_option_object().get_data_dir(),
				ini_option_object().get_mutex_slot(),
				ini_option_object().get_storage_ap(),
				ini_option_object().get_storage_fp(),
				ini_option_object().get_storage_bucket_size(),
				ini_option_object().get_storage_cache_size(),
				ini_option_object().get_storage_compress(),
				ini_option_object().is_storage_large(),
				ini_option_object().get_storage_lmemb(),
				ini_option_object().get_storage_nmemb(),
				ini_option_object().get_storage_dfunit());
		break;
	#ifdef HAVE_LIBKYOTOCABINET
	case storage::type_kch:
		this->_storage = new storage_kch(ini_option_object().get_data_dir(),
				ini_option_object().get_mutex_slot(),
				ini_option_object().get_storage_ap(),
				ini_option_object().get_storage_bucket_size(),
				ini_option_object().get_storage_cache_size(),
				ini_option_object().get_storage_compress(),
				ini_option_object().is_storage_large(),
				ini_option_object().get_storage_dfunit());
		break;
	#endif
	#ifdef HAVE_LIBROCKSDB
	case storage::type_rocksdb:
		{
			storage_rocksdb* rdb = new storage_rocksdb(ini_option_object().get_data_dir(),
					ini_option_object().get_mutex_slot(),
					ini_option_object().get_storage_cache_size(),
					ini_option_object().get_rocksdb_block_cache_size_mb(),
					ini_option_object().get_rocksdb_write_buffer_size_mb(),
					ini_option_object().get_rocksdb_max_write_buffer_number(),
					ini_option_object().get_rocksdb_wal_ttl_seconds(),
					ini_option_object().get_rocksdb_wal_size_limit_mb(),
					ini_option_object().is_rocksdb_sync_writes());
			rdb->set_resync_failure_threshold(
				ini_option_object().get_rocksdb_resync_failure_threshold());
			rdb->set_wal_max_batch_bytes(
				ini_option_object().get_rocksdb_wal_max_batch_bytes());
			rdb->set_max_total_wal_size_mb(
				ini_option_object().get_rocksdb_max_total_wal_size_mb());
			rdb->set_blob_gc(ini_option_object().is_rocksdb_blob_gc());
			rdb->set_wal_sync_bwlimit(
				ini_option_object().get_rocksdb_wal_sync_bwlimit());
			rdb->set_wal_sync_interval(
				ini_option_object().get_rocksdb_wal_sync_interval());
			rdb->set_backup_keep(
				ini_option_object().get_rocksdb_backup_keep());
			rdb->set_rebuild_reserve_bytes(ini_option_object().get_rocksdb_rebuild_reserve_bytes());
			rdb->set_snapshot_bwlimit(
				ini_option_object().get_rocksdb_snapshot_bwlimit());
			rdb->set_snapshot_attach_pin(ini_option_object().is_rocksdb_snapshot_attach_pin());
			rdb->set_snapshot_serve_slots(ini_option_object().get_rocksdb_snapshot_serve_slots_in_cluster(),
				ini_option_object().get_rocksdb_snapshot_serve_slots_external());
			rdb->set_seed_attach_timeout_ms(ini_option_object().get_seed_attach_timeout_ms());
			rdb->set_seed_receive(ini_option_object().is_seed_concurrent_wal(), ini_option_object().get_seed_wal_spool_max_bytes(),
				ini_option_object().get_seed_spool_max_lag_s(), ini_option_object().get_seed_wal_reader_max_bps());
			this->_storage = rdb;
		}
		break;
	#endif
	default:
		log_err("unknown storage type [%s]", ini_option_object().get_storage_type().c_str());
		return -1;
	}
	// Opening a large copy can take minutes (WAL replay, the count seed), and
	// nothing listens yet: the marker the chart's liveness probe accepts while
	// it is fresh says "alive, still starting". It is refreshed by a beat
	// thread for at most startup_marker_max_sec, so an open that never returns
	// is still restarted by liveness in the end.
#ifdef ENABLE_K8S_OPERATOR
	startup_marker_beat beat(cluster::first_index_wait_marker);
#endif
	// TEST SEAM (E2E only, never set in production): when
	// FLARE_TEST_STORAGE_OPEN_DELAY_FILE names a file that exists, flared
	// reads a number of milliseconds from it, removes it (so only this one
	// start is slow) and waits that long before it opens the storage: a large
	// copy opening for a long time (a liveness-kill restart). Nothing listens
	// yet in the K8s build, so a client is refused, never left waiting.
	{
		const char* f = getenv("FLARE_TEST_STORAGE_OPEN_DELAY_FILE");
		if (f != NULL && *f != '\0') {
			FILE* fp = fopen(f, "r");
			if (fp != NULL) {
				long ms = 0;
				if (fscanf(fp, "%ld", &ms) != 1) {
					ms = 0;
				}
				fclose(fp);
				unlink(f);
				if (ms > 0) {
					log_warning("TEST SEAM: opening the storage is delayed by %ld ms (FLARE_TEST_STORAGE_OPEN_DELAY_FILE)", ms);
					usleep((useconds_t)ms * 1000);
				}
			}
		}
	}
	// TEST SEAM (E2E only): while the file named by FLARE_TEST_STORAGE_OPEN_HOLD_FILE
	// exists the storage open waits (SIGTERM ends it), the slow open of a large
	// copy made deterministic: liveness must not kill the pod, nothing listens.
	{
		const char* hold = getenv("FLARE_TEST_STORAGE_OPEN_HOLD_FILE");
		struct stat hsb;
		if (hold != NULL && hold[0] != '\0' && stat(hold, &hsb) == 0) {
			log_warning("storage open held by FLARE_TEST_STORAGE_OPEN_HOLD_FILE (test seam)", 0);
			while (stat(hold, &hsb) == 0 && !this->is_shutdown_requested()) {
				usleep(100000);
			}
		}
	}
	if (this->_storage->open() < 0) {
		return -1;
	}
	this->_storage->set_listener(this);
	this->_cluster->set_storage(this->_storage);
	// A restarted node's very first map can already assign it a role (the
	// operator re-registers it onto its old partition); the shift was
	// deferred until the storage exists — run it now or the node sits in
	// prepare forever.
	this->_cluster->run_boot_shift();
#ifdef ENABLE_K8S_OPERATOR
	// Listen only AFTER the registration reply was applied (a node-map send
	// that reached this process earlier — connected into the listen backlog
	// while `node add` waited — was applied after the reply, so the older map
	// won: topology-authority test 8) and AFTER the storage is open (a client
	// that connected during a long open hung until it finished). Refused
	// instead, the send stays unconfirmed and the operator's next pass
	// publishes the live map; a client gets a prompt refusal and retries.
	if (this->_listen() < 0) {
		return -1;
	}
#endif
#ifdef ENABLE_K8S_OPERATOR
	beat.stop();
#endif

	// creating alarm thread in advance
	shared_thread th_alarm = this->_other_thread_pool->get(thread_pool::thread_type_alarm);
	handler_alarm* h_alarm = new handler_alarm(th_alarm);
	th_alarm->trigger(h_alarm);

	// background expire crawler (master-only; deletes past-expire keys so their
	// space is reclaimed and the deletes replicate through the WAL to slaves).
	// It self-gates on role each cycle, so it is safe to start unconditionally;
	// on non-rocksdb backends and non-master roles it simply no-ops.
	shared_thread th_reaper = this->_other_thread_pool->get(thread_pool::thread_type_reaper);
	handler_reaper* h_reaper = new handler_reaper(th_reaper, this->_cluster, this->_storage);
	th_reaper->trigger(h_reaper);

	// background storage integrity verifier (opt-in via storage-check-interval;
	// latches rocksdb_corrupted for alerting — recovery is owned by
	// reconstruction self-heal / the operator). Safe to start unconditionally:
	// a zero interval makes it idle, and it no-ops on non-rocksdb backends.
	shared_thread th_storage_check = this->_other_thread_pool->get(thread_pool::thread_type_storage_check);
	handler_storage_check* h_storage_check = new handler_storage_check(th_storage_check, this->_cluster, this->_storage);
	th_storage_check->trigger(h_storage_check);

	// blob garbage the automatic GC leaves behind (see handler_blob_gc.h);
	// idle when rocksdb-blob-compact-interval is 0 or on non-rocksdb
	// backends
	shared_thread th_blob_gc = this->_other_thread_pool->get(thread_pool::thread_type_blob_gc);
	handler_blob_gc* h_blob_gc = new handler_blob_gc(th_blob_gc, this->_storage);
	th_blob_gc->trigger(h_blob_gc);

	// native Prometheus /metrics endpoint: every node exports its own metrics,
	// so observability shares the node's fault domain instead of a central
	// collector's (a collector outage is indistinguishable from a real outage
	// during triage — see handler_metrics.h)
	if (ini_option_object().get_metrics_server_port() > 0) {
		shared_thread th_metrics = this->_other_thread_pool->get(thread_pool::thread_type_metrics);
		handler_metrics* h_metrics = new handler_metrics(th_metrics,
				ini_option_object().get_metrics_server_port(),
				ini_option_object().get_server_port());
		th_metrics->trigger(h_metrics);
	}

	time_watcher_object = new time_watcher();
	time_watcher_observer::set_threshold_warn_msec(ini_option_object().get_storage_access_watch_threshold_warn_msec());
	time_watcher_observer::set_threshold_ping_ng_msec(ini_option_object().get_storage_access_watch_threshold_ping_ng_msec());
	time_watcher_observer::set_storage_listener(this);
	if (ini_option_object().get_time_watcher_enabled()) {
		time_watcher_object->start(ini_option_object().get_time_watcher_polling_interval_msec());
	}


#ifdef ENABLE_MYSQL_REPLICATION
	if (ini_option_object().is_mysql_replication()) {
		shared_thread th_mysql_replication = this->_other_thread_pool->get(thread_pool::thread_type_mysql_replication);
		handler_mysql_replication* h_mysql_replication = new handler_mysql_replication(th_mysql_replication, this->_cluster);
		th_mysql_replication->trigger(h_mysql_replication);
	}
#endif

	// cluster replication
	cluster_replication::mode m = cluster_replication::mode_duplicate;
	if (cluster_replication::mode_cast(ini_option_object().get_cluster_replication_mode(), m) >= 0) {
		this->_cluster_replication->set_mode(m);
		this->_cluster_replication->set_snapshot_push(ini_option_object().is_cluster_replication_snapshot_push());
		op_repl_snapshot_push::accept_push = ini_option_object().is_cluster_replication_snapshot_push();
	} else {
		return -1;
	}
	if (ini_option_object().is_cluster_replication()) {
		string n = ini_option_object().get_cluster_replication_server_name();
		int p = ini_option_object().get_cluster_replication_server_port();
		int c = ini_option_object().get_cluster_replication_concurrency();
		if (this->_cluster_replication->start(n, p, c, this->_storage, this->_cluster) < 0) {
			return -1;
		}
	}

	if (this->_set_pid() < 0) {
		return -1;
	}

	return 0;
}

/**
 *	flared application running loop
 */
int flared::run() {
	log_notice("entering running loop", 0);

	for (;;) {
		if (this->_shutdown_request) {
			log_notice("shutdown request accepted -> breaking running loop", 0);
			// the drain's baseline is the moment the stop was requested: a
			// forward dropped or refused while the request threads finish
			// is part of this stop (review of 10f5f57)
			this->_note_drain_baseline();
			log_notice("send shutdown message to index server", 0);
			this->_server->close(); /* prevent this node from responding */
			// Stop following before telling the index we are leaving, so no
			// batch is applied onto a node that is shutting down.
			this->_cluster->stop_wal_follower();
			if (this->_cluster->shutdown_node()) {
				log_warning("failed to send shutdown message", 0);
			}
			break;
		}

		if (reload_request) {
			log_notice("received signal [SIGHUP] -> reloading", 0);
			singleton<flared>::instance().reload();
			reload_request = 0;
		}

		vector<shared_connection_tcp> connection_list = this->_server->wait();

		// TEST SEAM (E2E only, never set in production): a hard crash on
		// demand. pid 1 of a container cannot be killed from inside it, so
		// while FLARE_TEST_CRASH_FILE names a file that exists flared aborts
		// (SIGABRT: no preStop, no goodbye to the index) at the next
		// connection. Put the file on the container's own file system, not
		// on the data volume: the restarted process must not find it.
		{
			static const char* crash_file = getenv("FLARE_TEST_CRASH_FILE");
			if (crash_file != NULL && *crash_file != '\0' && access(crash_file, F_OK) == 0) {
				log_err("TEST SEAM: crashing now (FLARE_TEST_CRASH_FILE %s exists)", crash_file);
				abort();
			}
		}

		if (reload_request) {
			log_notice("received signal [SIGHUP] -> reloading", 0);
			singleton<flared>::instance().reload();
			reload_request = 0;
		}

		vector<shared_connection_tcp>::iterator it;
		for (it = connection_list.begin(); it != connection_list.end(); it++) {
			shared_connection_tcp c = *it;

			if (connection_limit::is_at_limit(this->_req_thread_pool->get_thread_size(thread_pool::thread_type_request), ini_option_object().get_max_connection())) {
				stats_object->increment_connections_refused();
				log_warning("too many connections [%d] -> closing socket and continue", ini_option_object().get_max_connection());
				continue;
			}

			stats_object->increment_total_connections();

			shared_thread t = this->_req_thread_pool->get(thread_pool::thread_type_request);
			if (t->get_id() == 0) {
				log_warning("too many threads (failed to create thread) [%d] -> closing socket and continue", this->_req_thread_pool->get_thread_size(thread_pool::thread_type_request));
				continue;
			}
			handler_request* h = new handler_request(t, c);
			t->trigger(h);
		}
	}

	return 0;
}

/**
 *	open the listening sockets (port, and the unix socket when configured)
 */
int flared::_listen() {
	if (this->_server->listen(ini_option_object().get_server_port()) < 0) {
		return -1;
	}
	if (ini_option_object().get_server_socket().empty() == false) {
		if (this->_server->listen(ini_option_object().get_server_socket()) < 0) {
			return -1;
		}
	}
	return 0;
}

/**
 *	flared application reload procs
 */
int flared::reload() {
	if (ini_option_object().reload() < 0) {
		log_notice("invalid config file -> skip reloading", 0);
		return -1;
	}

	// log_facility
	log_notice("re-opening syslog...", 0);
	singleton<logger>::instance().close();
	singleton<logger>::instance().open(this->_ident, ini_option_object().get_log_facility(), ini_option_object().get_log_stderr());

	// net_read_timeout — the SAME rule as at startup (this used to apply
	// net_read_timeout unconditionally: a SIGHUP in the k8s build turned the
	// 30 s read timeout into 600 s)
	connection_tcp::read_timeout = connection_tcp::effective_read_timeout_ms(flared_k8s_build(),
		ini_option_object().is_net_read_timeout_set(), ini_option_object().get_net_read_timeout());
	connection_tcp::accepted_read_timeout = connection_tcp::effective_accepted_read_timeout_ms(ini_option_object().get_net_read_timeout(),
		ini_option_object().get_client_idle_timeout());
	log_notice("  read timeout:           %d ms", connection_tcp::read_timeout);
	log_notice("  client idle timeout:    %d ms", connection_tcp::accepted_read_timeout);

	//  index_servers
	this->_cluster->set_index_servers(ini_option_object().get_index_servers());

	// reconstruction_interval
	this->_cluster->set_reconstruction_interval(ini_option_object().get_reconstruction_interval());

	// reconstruction_interval
	this->_cluster->set_reconstruction_interval(ini_option_object().get_reconstruction_interval());

	// reconstruction_bwlimit
	this->_cluster->set_reconstruction_bwlimit(ini_option_object().get_reconstruction_bwlimit());
	this->_cluster->set_repl_identity_forward(ini_option_object().is_repl_identity_forward());
	this->_cluster->set_wal_follow_limits(ini_option_object().get_wal_follow_max_batches(),
		ini_option_object().get_wal_follow_max_bytes(), ini_option_object().get_wal_follow_poll_interval_usec(),
		ini_option_object().get_wal_follow_batch_delay_usec());
	this->_cluster->set_wal_follow_enabled(ini_option_object().is_wal_follow_enabled());

#ifdef HAVE_LIBROCKSDB
	// RocksDB WAL streaming limits are runtime-tunable. Push the reloaded
	// values onto the live storage instance. These setters only update
	// plain members read per-batch by the WAL sync path, so no DB reopen
	// is needed. DB-reopen-required rocksdb options are ignored here on
	// purpose; ini_option::reload() already warned that a restart is needed.
	if (this->_storage != NULL && this->_storage->get_type() == storage::type_rocksdb) {
		storage_rocksdb* rdb = static_cast<storage_rocksdb*>(this->_storage);
		rdb->set_resync_failure_threshold(
			ini_option_object().get_rocksdb_resync_failure_threshold());
		rdb->set_wal_max_batch_bytes(
			ini_option_object().get_rocksdb_wal_max_batch_bytes());
		rdb->set_wal_sync_bwlimit(
			ini_option_object().get_rocksdb_wal_sync_bwlimit());
		rdb->set_wal_sync_interval(
			ini_option_object().get_rocksdb_wal_sync_interval());
		rdb->set_backup_keep(
			ini_option_object().get_rocksdb_backup_keep());
		rdb->set_rebuild_reserve_bytes(ini_option_object().get_rocksdb_rebuild_reserve_bytes());
		rdb->set_snapshot_bwlimit(
			ini_option_object().get_rocksdb_snapshot_bwlimit());
		rdb->set_snapshot_attach_pin(ini_option_object().is_rocksdb_snapshot_attach_pin());
		rdb->set_snapshot_serve_slots(ini_option_object().get_rocksdb_snapshot_serve_slots_in_cluster(),
			ini_option_object().get_rocksdb_snapshot_serve_slots_external());
		rdb->set_seed_attach_timeout_ms(ini_option_object().get_seed_attach_timeout_ms());
		rdb->set_seed_receive(ini_option_object().is_seed_concurrent_wal(), ini_option_object().get_seed_wal_spool_max_bytes(),
			ini_option_object().get_seed_spool_max_lag_s(), ini_option_object().get_seed_wal_reader_max_bps());
	}
#endif

	apply_external_follower_options();

	// replication_type
	this->_cluster->set_replication_type(ini_option_object().get_replication_type());
	
	// thread_pool_size
	this->_req_thread_pool->set_max_pool_size(ini_option_object().get_thread_pool_size());

	// thread_pool_size
	this->_other_thread_pool->set_max_pool_size(ini_option_object().get_thread_pool_size());

	// max_total_thread_queue
	this->_cluster->set_max_total_thread_queue(ini_option_object().get_max_total_thread_queue());
	this->_cluster->set_read_unavailable_error(ini_option_object().is_read_unavailable_error());

	// re-setup resource limit (do not care about return value here)
	this->_set_resource_limit();

	// noreply_window_limit
	this->_cluster->set_noreply_window_limit(ini_option_object().get_noreply_window_limit());
	queue_proxy_write::hold_window_ms = ini_option_object().get_proxy_forward_hold_msec();
	this->_cluster->set_master_wait_ms(ini_option_object().get_master_wait_msec());
	handler_request::set_request_window_ms(ini_option_object().get_master_wait_msec());

	time_watcher_object->stop();
	time_watcher_observer::set_threshold_warn_msec(ini_option_object().get_storage_access_watch_threshold_warn_msec());
	time_watcher_observer::set_threshold_ping_ng_msec(ini_option_object().get_storage_access_watch_threshold_ping_ng_msec());
	if (ini_option_object().get_time_watcher_enabled()) {
		time_watcher_object->start(ini_option_object().get_time_watcher_polling_interval_msec());
	}

	// cluster replication
	// TEST SEAM (E2E only, review 2026-10-12): while the file named by
	// FLARE_TEST_RELOAD_REPL_HOLD_FILE exists, a reload leaves THIS pod's
	// cluster replication exactly as it is — one pod of a source keeps the
	// old mode while the others switch, the mixed-mode window of a forward
	// switch made deterministic (ConfigMap propagation per pod otherwise).
	{
		const char* hold = getenv("FLARE_TEST_RELOAD_REPL_HOLD_FILE");
		struct stat hsb;
		if (hold != NULL && hold[0] != '\0' && stat(hold, &hsb) == 0) {
			log_warning("reload: cluster replication left unchanged (mode %s): held by FLARE_TEST_RELOAD_REPL_HOLD_FILE (test seam)",
					cluster_replication::mode_cast(this->_cluster_replication->get_mode()).c_str());
			log_notice("process successfully reloaded", 0);
			return 0;
		}
	}
	cluster_replication::mode m = cluster_replication::mode_duplicate;
	if (cluster_replication::mode_cast(ini_option_object().get_cluster_replication_mode(), m) >= 0) {
		this->_cluster_replication->set_mode(m);
		this->_cluster_replication->set_snapshot_push(ini_option_object().is_cluster_replication_snapshot_push());
		op_repl_snapshot_push::accept_push = ini_option_object().is_cluster_replication_snapshot_push();
		if (ini_option_object().is_cluster_replication()) {
			string cl_repl_server_name = ini_option_object().get_cluster_replication_server_name();
			int cl_repl_server_port = ini_option_object().get_cluster_replication_server_port();
			int cl_repl_concurrency = ini_option_object().get_cluster_replication_concurrency();

			if (this->_cluster_replication->is_started()
					&& (cl_repl_server_name != this->_cluster_replication->get_server_name()
							|| cl_repl_server_port != this->_cluster_replication->get_server_port())) {
				this->_cluster_replication->stop();
			}

			this->_cluster_replication->start(cl_repl_server_name, cl_repl_server_port, cl_repl_concurrency,
				   this->_storage, this->_cluster);
		} else if (this->_cluster_replication->is_started()) {
			// Only stop what was actually started. reload() runs on every
			// SIGHUP, and the operator SIGHUPs a lot during churn (rolling
			// restart); calling stop() unconditionally drove
			// _stop_dump_replication over a recycling/tearing-down thread
			// set and crashed flared with "pure virtual method called"
			// (observed on a rolling restart, bug #15). Guarding on
			// is_started() matches the start-side reconfigure branch above
			// and makes a disabled-replication reload a no-op instead of a
			// repeated teardown.
			this->_cluster_replication->stop();
		}
	}

	log_notice("process successfully reloaded", 0);

	return 0;
}

/**
 *	flared application shutdown procs
 */
int flared::shutdown() {
	log_notice("shutting down active, and pool threads...", 0);
	// no reverse-dial connection (or snapshot sent on one) outlives the node's request threads
	external_follower_dialer::instance().stop_all();
	// A request being executed (on a proxy, a client write being forwarded
	// to its master) is finished and answered before its thread is
	// interrupted: threads close their client connection after the current
	// request, and the interrupt waits (bounded) until none is executing
	// (review of cf27570). An idle connection is closed by the interrupt;
	// its client reconnects (through the Service) for its next request.
	//
	// One budget for both waits (review of 09624ee): a client write may be
	// waiting on a forward held for up to proxy-forward-hold-msec (sync
	// replication), so the budget is at least that hold plus 5 s; the pod's
	// terminationGracePeriodSeconds must cover the preStop window plus it.
	const int budget_ms = flared::shutdown_budget_ms(ini_option_object().get_shutdown_forward_drain_msec(),
		ini_option_object().get_proxy_forward_hold_msec());
	struct timespec t0;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	handler_request::set_stop_after_request(true);
	this->_wait_requests(budget_ms);
	this->_req_thread_pool->shutdown();
	// No client request runs any more, so no new forward is made. The ones
	// still queued to replicas carry writes a client was told STORED: keep
	// the forwarding threads (other pool) running until they are sent, within
	// a bound (NODE-OPS-LOSSLESS-PLAN L2). What is left at the bound is
	// abandoned and counted, as before.
	{
		struct timespec t1;
		clock_gettime(CLOCK_MONOTONIC, &t1);
		const long long used = (static_cast<long long>(t1.tv_sec) - t0.tv_sec) * 1000 + (static_cast<long long>(t1.tv_nsec) - t0.tv_nsec) / 1000000;
		// at least 1 ms: a budget of 0 means "do not wait" (NOT confirmed)
		const long long left = budget_ms - used;
		this->_drain_forwards(budget_ms <= 0 ? 0 : (left > 0 ? static_cast<int>(left) : 1));
	}
	this->_other_thread_pool->shutdown();
	log_notice("all threads are successfully shutdown", 0);

	log_notice("closing storage...", 0);
	this->_storage->close();

	this->_clear_pid();

	return 0;
}

/**
 *	wait (at most `msec`) until no client request is being executed
 */
void flared::_wait_requests(int msec) {
	struct timespec t0;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	for (;;) {
		const uint64_t n = stats_object->get_requests_in_progress();
		struct timespec t1;
		clock_gettime(CLOCK_MONOTONIC, &t1);
		const long long elapsed = (static_cast<long long>(t1.tv_sec) - t0.tv_sec) * 1000 + (static_cast<long long>(t1.tv_nsec) - t0.tv_nsec) / 1000000;
		if (n == 0) {
			log_notice("no client request in progress at shutdown (waited %lld msec)", elapsed);
			return;
		}
		if (msec <= 0 || elapsed >= msec) {
			log_err("shutdown: %llu client request(s) still in progress after %lld msec — their threads are interrupted (the clients get no answer)",
				static_cast<unsigned long long>(n), elapsed);
			return;
		}
		usleep(10 * 1000);
	}
}

/**
 *	wait (at most `msec`) until no in-cluster forward to a replica exists
 */
void flared::_note_drain_baseline() {
	if (this->_drain_baseline_set) {
		return;
	}
	stats_object->get_proxy_write_failed(this->_drain_failed0);
	this->_drain_dropped0 = stats_object->get_proxy_write_dropped();
	this->_drain_baseline_set = true;
}

void flared::_drain_forwards(int msec) {
	// "in flight = 0" means every forward item ended — delivered, refused or
	// dropped — not that it was delivered (review of 8d64aaf). The drain is
	// lossless only if no forward to a replica was dropped or refused since
	// the stop was requested, nothing is left when it ends, and it ended
	// within the bound. A bound of 0 does not wait: anything still queued
	// makes the drain NOT confirmed (review of 10f5f57).
	this->_note_drain_baseline();
	const uint64_t failed0 = this->_drain_failed0;
	const uint64_t dropped0 = this->_drain_dropped0;
	uint64_t total = 0;
	stats_object->get_repl_in_flight(total);
	struct timespec t0;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	long long elapsed = 0;
	if (total > 0 && msec > 0) {
		log_notice("in-cluster forwards in flight at shutdown: %llu -> waiting up to %d msec for them to end", static_cast<unsigned long long>(total), msec);
		for (;;) {
			usleep(20 * 1000);
			stats_object->get_repl_in_flight(total);
			struct timespec t1;
			clock_gettime(CLOCK_MONOTONIC, &t1);
			elapsed = (static_cast<long long>(t1.tv_sec) - t0.tv_sec) * 1000 + (static_cast<long long>(t1.tv_nsec) - t0.tv_nsec) / 1000000;
			if (total == 0 || elapsed >= msec) {
				break;
			}
		}
	}
	if (total > 0) {
		map<string, uint64_t> left = stats_object->get_repl_in_flight(total);
		for (map<string, uint64_t>::const_iterator it = left.begin(); it != left.end(); it++) {
			log_err("shutdown: %llu in-cluster forward(s) to %s still in flight after %lld msec (bound %d msec) — they are abandoned (counted as dropped)",
				static_cast<unsigned long long>(it->second), it->first.c_str(), elapsed, msec);
		}
	}
	uint64_t failed1 = 0;
	stats_object->get_proxy_write_failed(failed1);
	const uint64_t dropped1 = stats_object->get_proxy_write_dropped();
	if (total > 0 || dropped1 != dropped0 || failed1 != failed0) {
		log_err("shutdown forward drain NOT LOSSLESS: %s; since the stop was requested %llu forward(s) dropped and %llu refused by a replica (after %lld msec)",
			total > 0 ? "forwards were still queued when the drain ended" : "every forward ended, but not all were delivered",
			static_cast<unsigned long long>(dropped1 - dropped0), static_cast<unsigned long long>(failed1 - failed0), elapsed);
	} else {
		log_notice("shutdown forward drain lossless: every in-cluster forward was delivered (after %lld msec; none dropped or refused since the stop was requested)", elapsed);
	}
}

/**
 *	notified storage error event procs
 */
void flared::on_storage_error() {
	status_node* s = dynamic_cast<status_node*>(status_object);
	if (!s) {
		log_err("status_object dynamic cast failed", 0);
		return;
	}
	s->set_node_status_code(status_node::node_status_storage_error);
}
// }}}

// {{{ protected methods
string flared::_get_pid_path() {
	return ini_option_object().get_pid_path().empty() ?
					ini_option_object().get_data_dir() + "/" + this->_ident + ".pid" :
					ini_option_object().get_pid_path();
};
// }}}

// {{{ private methods
/**
 *	set resource limit
 */
int flared::_set_resource_limit() {
	struct rlimit rl;
	if (getrlimit(RLIMIT_NOFILE, &rl) < 0) {
		log_err("getrlimit() failed: %s (%d)", util::strerror(errno), errno);
		return -1;
	} else {
		// also run by a reload (max-connection is dynamic): the limit is raised,
		// never lowered
		uint64_t fd_limit = connection_limit::fd_needed(ini_option_object().get_max_connection());
		struct rlimit want;
		if (connection_limit::nofile_to_set(rl, ini_option_object().get_max_connection(), &want)) {
			if (setrlimit(RLIMIT_NOFILE, &want) < 0) {
				// Not fatal: a pod whose hard limit is below the need (and that may not raise it) serves
				// fewer connections than max-connection says, and says so here. Refusing to start would
				// turn a larger max-connection into a node that does not start at all.
				int e = errno;
				log_err("setrlimit() failed: %s (%d) - run as root or grant CAP_SYS_RESOURCE: max-connection %d needs %lu descriptors, the limit is %lu (hard %lu)",
						util::strerror(e), e, ini_option_object().get_max_connection(), (unsigned long)fd_limit, (unsigned long)rl.rlim_cur, (unsigned long)rl.rlim_max);
				struct rlimit hard;
				rlim_t soft = rl.rlim_cur;
				if (connection_limit::nofile_to_hard(rl, &hard) && setrlimit(RLIMIT_NOFILE, &hard) == 0) {
					soft = hard.rlim_cur;
				}
				log_warning("RLIMIT_NOFILE is %lu: connections beyond about %lu fail with 'too many open files' although max-connection is %d",
						(unsigned long)soft, (unsigned long)connection_limit::connections_allowed_by_fd(soft), ini_option_object().get_max_connection());
				return 0;
			}
		}
		log_info("setting resource limit (RLIMIT_NOFILE): %lu", (unsigned long)fd_limit);
	}

	return 0;
}

/**
 *	setup signal handler(s)
 */
int flared::_set_signal_handler() {
	struct sigaction sa;

	// SIGTERM/SIGINT
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = sa_term_handler;
	if (sigaction(SIGTERM, &sa, NULL) < 0) {
		log_err("sigaction for %d failed: %s (%d)", SIGTERM, util::strerror(errno), errno);
		return -1;
	}
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = sa_term_handler;
	if (sigaction(SIGINT, &sa, NULL) < 0) {
		log_err("sigaction for %d failed: %s (%d)", SIGINT, util::strerror(errno), errno);
		return -1;
	}
	log_info("set up sigterm/sigint handler", 0);

	// SIGHUP
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = sa_hup_handler;
	if (sigaction(SIGHUP, &sa, NULL) < 0) {
		log_err("sigaction for %d failed: %s (%d)", SIGHUP, util::strerror(errno), errno);
		return -1;
	}
	log_info("set up sighup handler", 0);

	// SIGUSR1
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = sa_usr1_handler;
	if (sigaction(SIGUSR1, &sa, NULL) < 0) {
		log_err("sigaction for %d failed: %s (%d)", SIGUSR1, util::strerror(errno), errno);
		return -1;
	}
	log_info("set up sigusr1 handler", 0);

	// signal mask
	sigset_t ss;
	sigfillset(&ss);
	sigdelset(&ss, SIGTERM);
	sigdelset(&ss, SIGINT);
	sigdelset(&ss, SIGHUP);
#if __APPLE__
	sigdelset(&ss, SIGPIPE);
#endif
	if (sigprocmask(SIG_SETMASK, &ss, NULL) < 0) {
		log_err("sigprocmask() failed: %s (%d)", util::strerror(errno), errno);
	}

	return 0;
}
// }}}

}	// namespace flare
}	// namespace gree

// {{{ ::main (entry point)
#ifdef HAVE_LIBROCKSDB
static volatile sig_atomic_t wal_archive_stop = 0;
static void wal_archive_stop_handler(int) {
	wal_archive_stop = 1;
}
#endif

int main(int argc, char **argv) {
	// OFFLINE mode: `flared --analyze-checkpoint <dir>` opens a RocksDB
	// checkpoint READ-ONLY and streams `key,expire,ttl,size` CSV to stdout,
	// one row per live key, then exits — no server, no writes. For keyspace /
	// expire / value-length analysis against an S3 backup checkpoint, OFF the
	// serving cluster. See docs/BACKUP_RESTORE.md.
	for (int i = 1; i + 1 < argc; i++) {
		// OFFLINE: `flared --checkpoint-binding <dir>` prints the partition
		// binding a RocksDB directory (checkpoint or live copy) carries —
		// "binding <v1 ...|->" and "restored_unverified <0|1>" — read-only.
		// The restore hook compares the backup's with the live copy's BEFORE
		// it replaces anything (docs/BACKUP_RESTORE.md). Exit 0 read, 2 not.
		if (strcmp(argv[i], "--checkpoint-binding") == 0) {
#ifdef HAVE_LIBROCKSDB
			std::string b;
			bool ru = false;
			if (gree::flare::storage_rocksdb::checkpoint_binding(argv[i + 1], b, ru) < 0) {
				fprintf(stderr, "checkpoint-binding: %s could not be read\n", argv[i + 1]);
				return 2;
			}
			printf("binding %s\nrestored_unverified %d\n", b.empty() ? "-" : b.c_str(), ru ? 1 : 0);
			return 0;
#else
			fprintf(stderr, "flared built without RocksDB; --checkpoint-binding unavailable\n");
			return 2;
#endif
		}
		// OFFLINE: `flared --dump-checkpoint <dir>` writes the checkpoint's
		// keys and values in the `dump` framing (verification V capture;
		// read-only, never connects to a server). Exit 0 complete, 1 not.
		if (strcmp(argv[i], "--dump-checkpoint") == 0) {
#ifdef HAVE_LIBROCKSDB
			gree::flare::storage_rocksdb st(argv[i + 1], 1, 0);
			return st.dump_checkpoint(argv[i + 1], stdout) == 0 ? 0 : 1;
#else
			fprintf(stderr, "flared built without RocksDB; --dump-checkpoint unavailable\n");
			return 1;
#endif
		}
		// WAL ARCHIVE (wal_archive.h). Both run without a server of their own.
		//   flared --wal-archive-follow HOST PORT INCARNATION EPOCH MASTER_ID FROM_LSN OUT_DIR [SEGMENT_SECONDS]
		//     follows HOST's WAL from FROM_LSN and writes closed segments to
		//     OUT_DIR. Exit 0 stopped (SIGTERM/SIGINT), 10 a new base is
		//     needed (OUT_DIR/needs-base says why), 2 usage, 3 I/O.
		//   flared --wal-replay DB_DIR SEGMENT_DIR [UNTIL_UNIX_SECONDS]
		//     replays the segments onto the checkpoint in DB_DIR (offline).
		//     Exit 0 complete, 4 only part of the archive was reachable (gap,
		//     conflict, corrupt later segment; the part is applied), 3 the base
		//     does not describe DB_DIR, 1 open/write error.
		if (strcmp(argv[i], "--wal-archive-follow") == 0) {
#ifdef HAVE_LIBROCKSDB
			if (argc - i - 1 < 7) {
				fprintf(stderr, "usage: flared --wal-archive-follow HOST PORT INCARNATION EPOCH MASTER_ID FROM_LSN OUT_DIR [SEGMENT_SECONDS]\n");
				return 2;
			}
			gree::flare::wal_archive::follower::options o;
			o.host = argv[i + 1];
			o.port = atoi(argv[i + 2]);
			o.id.incarnation = argv[i + 3];
			o.id.epoch = argv[i + 4];
			o.id.master_id = argv[i + 5];
			o.from_lsn = strtoull(argv[i + 6], NULL, 10);
			o.out_dir = argv[i + 7];
			if (argc - i - 1 >= 8) {
				o.segment_seconds = atoi(argv[i + 8]);
			}
			signal(SIGTERM, wal_archive_stop_handler);
			signal(SIGINT, wal_archive_stop_handler);
			signal(SIGPIPE, SIG_IGN);
			gree::flare::wal_archive::follower f(o);
			return f.run(&wal_archive_stop);
#else
			fprintf(stderr, "flared built without RocksDB; --wal-archive-follow unavailable\n");
			return 2;
#endif
		}
		// WAL STANDBY (wal_standby.h, docs/WAL_STANDBY_FOLLOW.md): an external
		// follower outside the node map; runs in the foreground without a server.
		//   flared --wal-standby-follow CONFIG_FILE
		//     Exit 0 stopped (SIGTERM/SIGINT), 2 the configuration is not usable,
		//     3 a data directory / database / state file failed (a service
		//     manager restarts it; the durable cursor resumes it).
		if (strcmp(argv[i], "--wal-standby-follow") == 0) {
#ifdef HAVE_LIBROCKSDB
			if (argc - i - 1 < 1) {
				fprintf(stderr, "usage: flared --wal-standby-follow CONFIG_FILE\n");
				return 2;
			}
			signal(SIGTERM, wal_archive_stop_handler);
			signal(SIGINT, wal_archive_stop_handler);
			signal(SIGPIPE, SIG_IGN);
			gree::flare::singleton<gree::flare::logger>::instance().open("flared-standby", "daemon", true);
			return gree::flare::wal_standby::main_standby(argv[i + 1], &wal_archive_stop);
#else
			fprintf(stderr, "flared built without RocksDB; --wal-standby-follow unavailable\n");
			return 2;
#endif
		}
		// RESTORE from the standby (docs/WAL_STANDBY_FOLLOW.md): one-shot, with the follower stopped.
		//   flared --wal-standby-restore CONFIG_FILE HOST:PORT [PARTITION]
		//     Exit 0 pushed, 2 usage, 3 a copy is not restorable, 4 a database could not be
		//     opened, 5 the destination declined or the transfer failed.
		if (strcmp(argv[i], "--wal-standby-restore") == 0) {
#ifdef HAVE_LIBROCKSDB
			if (argc - i - 1 < 2) {
				fprintf(stderr, "usage: flared --wal-standby-restore CONFIG_FILE HOST:PORT [PARTITION]\n");
				return 2;
			}
			int only = -1;
			if (argc - i - 1 >= 3) {
				char* e = NULL;
				long v = strtol(argv[i + 3], &e, 10);
				if (*argv[i + 3] == '\0' || *e != '\0' || v < 0 || v > 1000000) {
					fprintf(stderr, "usage: flared --wal-standby-restore CONFIG_FILE HOST:PORT [PARTITION]\n");
					return 2;
				}
				only = static_cast<int>(v);
			}
			signal(SIGPIPE, SIG_IGN);
			gree::flare::singleton<gree::flare::logger>::instance().open("flared-standby-restore", "daemon", true);
			return gree::flare::wal_standby::main_restore(argv[i + 1], argv[i + 2], only);
#else
			fprintf(stderr, "flared built without RocksDB; --wal-standby-restore unavailable\n");
			return 2;
#endif
		}
		// RESET (docs/WAL_STANDBY_FOLLOW.md, "HOLD_COPY"): the user's explicit initialization of one partition's copy.
		//   flared --wal-standby-reset CONFIG_FILE PARTITION REASON [--force]
		//     Exit 0 requested, 2 usage, 3 not held (without --force), 4 could not write the request.
		if (strcmp(argv[i], "--wal-standby-reset") == 0) {
#ifdef HAVE_LIBROCKSDB
			const char* reset_usage = "usage: flared --wal-standby-reset CONFIG_FILE PARTITION REASON [--force]\n";
			bool force = false;
			std::vector<const char*> args;
			for (int j = i + 1; j < argc; j++) {
				if (strcmp(argv[j], "--force") == 0) {
					force = true;
				} else {
					args.push_back(argv[j]);
				}
			}
			char* e = NULL;
			long v = args.size() == 3 ? strtol(args[1], &e, 10) : -1;
			if (args.size() != 3 || *args[1] == '\0' || *e != '\0' || v < 0 || v > 1000000) {
				fprintf(stderr, "%s", reset_usage);
				return 2;
			}
			signal(SIGPIPE, SIG_IGN);
			gree::flare::singleton<gree::flare::logger>::instance().open("flared-standby-reset", "daemon", true);
			return gree::flare::wal_standby::main_reset(args[0], static_cast<int>(v), args[2], force);
#else
			fprintf(stderr, "flared built without RocksDB; --wal-standby-reset unavailable\n");
			return 2;
#endif
		}
		if (strcmp(argv[i], "--wal-replay") == 0) {
#ifdef HAVE_LIBROCKSDB
			if (argc - i - 1 < 2) {
				fprintf(stderr, "usage: flared --wal-replay DB_DIR SEGMENT_DIR [UNTIL_UNIX_SECONDS]\n");
				return 2;
			}
			int64_t until_us = 0;
			if (argc - i - 1 >= 3) {
				until_us = static_cast<int64_t>(strtoll(argv[i + 3], NULL, 10)) * 1000000;
			}
			return gree::flare::wal_archive::replay(argv[i + 1], argv[i + 2], until_us, stdout);
#else
			fprintf(stderr, "flared built without RocksDB; --wal-replay unavailable\n");
			return 2;
#endif
		}
		// DURABLE COUNT S1 (docs/design-durable-key-count.md 5.7.5), OFFLINE, on a
		// STOPPED data dir: the marker family is created before the first
		// emission (S2) and dropped only through the purge proof. Emission is off
		// in this release; these exist so the procedure is testable against real
		// binaries (scripts/durable_count_flared_regression.py).
		//   flared --count-marker-create DATA_DIR REQUIRED_CAP   exit 0 created
		//   flared --count-purge DATA_DIR                        exit 0 verified (prints the proof)
		if (strcmp(argv[i], "--count-marker-create") == 0 || strcmp(argv[i], "--count-purge") == 0) {
#ifdef HAVE_LIBROCKSDB
			const bool create = strcmp(argv[i], "--count-marker-create") == 0;
			if (argc - i - 1 < (create ? 2 : 1)) {
				fprintf(stderr, "usage: flared %s DATA_DIR%s\n", argv[i], create ? " REQUIRED_CAP" : "");
				return 2;
			}
			gree::flare::storage_rocksdb st(argv[i + 1], 32, 0);
			if (st.open() < 0) {
				fprintf(stderr, "%s: %s could not be opened\n", argv[i], argv[i + 1]);
				return 1;
			}
			int r;
			if (create) {
				r = st.create_count_marker(atoi(argv[i + 2]));
				printf("count-marker-create %s\n", r == 0 ? "ok" : "failed");
			} else {
				std::string proof;
				r = st.purge_count_namespace_and_prove(proof);
				printf("count-purge %s %s\n", r == 0 ? "verified" : "FAILED", proof.c_str());
			}
			st.close();
			return r == 0 ? 0 : 1;
#else
			fprintf(stderr, "flared built without RocksDB; %s unavailable\n", argv[i]);
			return 2;
#endif
		}
		if (strcmp(argv[i], "--analyze-checkpoint") == 0) {
#ifdef HAVE_LIBROCKSDB
			gree::flare::storage_rocksdb st(argv[i + 1], 1, 0);
			return st.analyze_checkpoint(argv[i + 1], stdout) == 0 ? 0 : 1;
#else
			fprintf(stderr, "flared built without RocksDB; --analyze-checkpoint unavailable\n");
			return 1;
#endif
		}
	}

	gree::flare::flared& f = gree::flare::singleton<gree::flare::flared>::instance();
	f.set_ident("flared");

	if (f.startup(argc, argv) < 0) {
		return -1;
	}
	int r = f.run();
	f.shutdown();

	return r;
}
// }}}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

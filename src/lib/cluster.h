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
 *	cluster.h
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#ifndef	CLUSTER_H
#define	CLUSTER_H

#include <fstream>
#include <map>
#include <stack>
#include <vector>

#include <boost/archive/xml_oarchive.hpp>
#include <boost/archive/xml_iarchive.hpp>
#include <boost/archive/archive_exception.hpp>
#include <boost/serialization/serialization.hpp>
#include <boost/serialization/nvp.hpp>
#include <boost/serialization/map.hpp>
#include <boost/serialization/string.hpp>
#include <boost/lexical_cast.hpp>
#include <boost/function.hpp>
#include <boost/bind.hpp>

#include <sys/types.h>
#include <sys/stat.h>
#include <unistd.h>

#include "connection.h"
#include "storage.h"
#include "thread_pool.h"
#include "key_resolver.h"
#include "coordinator.h"
#include "source_eligibility.h"

using namespace std;

namespace gree {
namespace flare {

typedef class proxy_event_listener proxy_event_listener;

typedef boost::shared_ptr<proxy_event_listener> shared_proxy_event_listener;

typedef class op op;
typedef class op_proxy_write op_proxy_write;
typedef class op_proxy_read op_proxy_read;

typedef class queue_proxy_read queue_proxy_read;
typedef boost::shared_ptr<queue_proxy_read> shared_queue_proxy_read;

typedef class queue_proxy_write queue_proxy_write;
typedef boost::shared_ptr<queue_proxy_write> shared_queue_proxy_write;

/**
 *	cluster class
 */
class cluster {
public:
	enum							type {
		type_index,
		type_node,
	};

	enum							replication {
		replication_async,
		replication_sync,
	};

	enum							role {
		role_master,
		role_slave,
		role_proxy,
	};

	enum							state {
		state_active,
		state_prepare,
		state_down,
		state_ready,
	};

	enum							proxy_request {
		// a client READ that spent its whole W from arrival waiting (for a master,
		// a read source, the section or the answer of a forward): answered with an
		// error, never as a miss
		proxy_request_error_deadline = -3,
		proxy_request_error_partition = -2,
		proxy_request_error_enqueue = -1,
		proxy_request_continue = 1,
		proxy_request_complete,
	};

	typedef struct		_index_server {
		string					index_server_name;
		int							index_server_port;
	} index_server;

	typedef struct		_node {
		string		node_server_name;
		int				node_server_port;
		role						node_role;
		state						node_state;
		int							node_partition;
		int							node_balance;
		int							node_thread_type;

		int parse(const char* p);

	private:
		friend class boost::serialization::access;
		template<class T> void serialize(T& ar, const unsigned int node_map_version) {
			ar & BOOST_SERIALIZATION_NVP(node_server_name);
			ar & BOOST_SERIALIZATION_NVP(node_server_port);
			ar & BOOST_SERIALIZATION_NVP(node_role);
			ar & BOOST_SERIALIZATION_NVP(node_state);
			ar & BOOST_SERIALIZATION_NVP(node_partition);
			ar & BOOST_SERIALIZATION_NVP(node_balance);
			ar & BOOST_SERIALIZATION_NVP(node_thread_type);
		};
	} node;

	typedef struct		_partition_node {
		string					node_key;
		int							node_balance;
	} partition_node;

	typedef struct		_partition {
		partition_node					master;
		vector<partition_node>	slave;
		vector<string>					balance;
		vector<string>					prior_balance;
		map<string, bool>				index;
	} partition;

	typedef struct _node_shift_state {
		string node_key;
		state old_state;
		state new_state;
	} node_shift_state;

	typedef struct _node_shift_role {
		string node_key;
		role old_role;
		int old_partition;
		role new_role;
		int new_partition;
	} node_shift_role;
	
	typedef map<string, node>		node_map;
	typedef map<int, partition>	node_partition_map;

	static const int	default_thread_type = 16;
	static const int	default_partition_size = 1024;
	static const int	default_key_resolver_modular_virtual = 4096;

protected:
	thread_pool*					_req_thread_pool;
	thread_pool*					_other_thread_pool;
	storage::hash_algorithm _key_hash_algorithm;
	const storage::hash_algorithm _proxy_hash_algorithm;
	key_resolver*					_key_resolver;
	storage*							_storage;
	type									_type;
	pthread_mutex_t				_mutex_serialization;

	int										_master_reconstruction;
	bool _boot_shift_pending;
	// The source epoch was already advanced for the current master tenure
	// (cleared when this node stops being master): a retried boot shift in
	// the same tenure must not advance it again (rc68: 7 -> 8 in one map).
	bool _master_epoch_advanced;
	// the version of the map being applied (history continuation commits
	// only on the exact armed map)
	uint64_t _applying_map_version;
	bool _reannounce_active;
	bool _activation_pending;
	pthread_mutex_t				_mutex_master_reconstruction;

	uint64_t							_node_map_version;
	pthread_mutex_t				_mutex_node_map_version;
	node_map							_node_map;
	node_partition_map		_node_partition_map;
	node_partition_map		_node_partition_prepare_map;
	pthread_rwlock_t			_mutex_node_map;
	pthread_rwlock_t			_mutex_node_partition_map;
	// WRITE SECTION (NODE-OPS-LOSSLESS-PLAN L1): a write that this node applies
	// (as master or replica) holds it shared from the role decision in
	// pre_proxy_write until its forwards to the replicas are queued in
	// post_proxy_write; reconstruct_node takes it exclusively around the map
	// swap. A demotion map therefore never lands between "applied as master"
	// and "forwarded", which returned STORED with nothing forwarded. Writer-
	// preferring, so a map swap is not starved by a steady write load. Order:
	// write section, then the node / partition map locks.
	pthread_rwlock_t			_mutex_write_section;

	string								_node_key;
	// decision 2026-10-08: set when the map made this node a master while its
	// copy was in a forbidden state; it then serves no reads or writes as
	// that master (fail closed) until the map takes the role away
	volatile bool					_promotion_refused = false;
	string								_promotion_refused_why;
	string								_server_name;
	int										_server_port;

	// [index]
	int										_monitor_threshold;
	int										_monitor_interval;
	int										_monitor_read_timeout;
	int										_partition_size;
	int										_thread_type;
#ifdef ENABLE_MYSQL_REPLICATION
	bool									_mysql_replication;
#endif
	coordinator*					_coordinator;
	int										_noreply_window_limit;

	// [node]
	vector<index_server>	_index_servers;
	int										_proxy_concurrency;
	int										_reconstruction_interval;
	int										_reconstruction_bwlimit;
	bool									_repl_identity_forward;
	bool									_wal_follow_enabled;
	uint64_t								_wal_follow_max_batches;
	uint64_t								_wal_follow_max_bytes;
	int										_wal_follow_poll_interval_usec;
	int										_wal_follow_batch_delay_usec;
	shared_thread							_wal_follower_thread;
	// R3: the source this node's copy is eligible for (source_eligibility.h).
	// Lock order: the map locks (when held) BEFORE _mutex_read_source; the
	// binding lock is a leaf. Changed together with the map that invalidates
	// it, so no read decided under the new map can see the old eligibility.
	source_binding							_read_source;
	pthread_mutex_t							_mutex_read_source;
	pthread_cond_t							_cond_read_source;
	// W (handover design, HANDOVER-DESIGN-rc68.md): a write to a partition
	// whose master is empty in the map (a planned handover's demote step:
	// the old master is master/down) waits, up to _master_wait_ms, for a map
	// with a master instead of failing. reconstruct_node bumps the
	// generation and wakes the waiters. A leaf lock.
	pthread_mutex_t							_mutex_map_generation;
	pthread_cond_t							_cond_map_generation;
	uint64_t								_map_generation;
	int										_master_wait_ms;
	bool									_read_source_wake;
	shared_thread							_source_validator_thread;
	int										_source_check_interval_ms;
	string									_wal_follower_source;	// node key being followed
	replication						_replication_type;
	uint32_t							_proxy_prior_netmask;
	// K8s first-build wait. The operator of a NEW cluster that waits for its
	// first-build approval answers every request on its index port with
	// "SERVER_ERROR first_build_approval_pending" (nothing else: no node map, no
	// registration). Only that exact answer to the first `node add` makes
	// startup_node wait and retry; any other answer and everything after the
	// registration behave as before. A connection that cannot be made (refused,
	// timed out, unreachable, resolver) also waits, but only for
	// first_index_connect_budget_ms of consecutive failures (a new pod's IP is
	// admitted by the network policy some seconds late; the operator may be
	// restarting); then startup fails as before.
	// false = never wait (the legacy index server, a non-K8s build).
	bool								_wait_first_index_connect;
	// monotonic ms of the first of the consecutive connect failures (0 = none)
	uint64_t							_first_index_connect_fail_since_ms;
	// ends the first-index wait (flared: its shutdown request); empty = never
	boost::function<bool()>	_first_index_stop;
	uint32_t							_max_total_thread_queue;
	bool								_read_unavailable_error;

	list<shared_proxy_event_listener>			_proxy_event_listeners;
	vector<shared_proxy_event_listener>		_fixed_proxy_event_listeners;

public:
	cluster(thread_pool* req_tp, thread_pool* other_tp, string server_name, int server_port);
	virtual ~cluster();

	int startup_index(coordinator* coord, key_resolver::type key_resolver_type, int key_resolver_modular_hint, int key_resolver_modular_virtual);
	int startup_node(const vector<index_server>& index_servers, uint32_t proxy_prior_netmask);

	// First-build wait (K8s operator mode only), see _wait_first_index_connect.
	void set_wait_first_index_connect(bool b) { this->_wait_first_index_connect = b; };
	void set_first_index_stop(const boost::function<bool()>& stop) { this->_first_index_stop = stop; };
	// the answer of a waiting operator, exactly (without the line delimiter)
	static const char* const first_build_pending_answer;
	// exists only while startup_node waits for the operator's first-build
	// approval. Its content is the time (epoch seconds) of the last attempt
	// step: a heartbeat the liveness probe accepts only while it is fresh, so a
	// stalled attempt (a resolver that does not answer) stops passing it.
	static const char* const first_index_wait_marker;
	static const unsigned first_index_marker_max_age_sec = 60;	// the chart's probe uses the same value
	// writes `now` into `path` atomically (temp file + rename); false on failure
	static bool write_first_index_marker(const char* path, time_t now);
	// the probe's rule: the marker exists, holds a time, and is younger than max_age_sec
	static bool first_index_marker_fresh(const char* path, time_t now, unsigned max_age_sec);
	static const int first_index_connect_timeout_ms = 5000;	// deadline of each connect of the wait
	static const uint32_t first_index_attempt_deadline_ms = 10000;	// whole attempt of the wait, resolver included
	static const uint32_t first_index_stop_poll_ms = 100;	// how often a stop request is looked at during an attempt
	static const uint32_t first_index_backoff_base_ms = 500;
	static const uint32_t first_index_backoff_cap_ms = 3000;	// short: flared does not listen while it waits, so a long sleep delays recovery after the operator is ready
	// exponential backoff with jitter: for attempt n (0-based) the ceiling is
	// min(cap, base * 2^n) and the result lies in [ceiling/2, ceiling];
	// jitter_permille (0..1000) picks the point
	static uint32_t first_index_backoff_ms(unsigned attempt, uint32_t jitter_permille);
	// ABSOLUTE bound on how long consecutive connect failures are waited out
	// before startup fails: counted from the start of the first attempt, and
	// every connect, the first included, ends at it (see _first_index_attempt).
	// Worst case: budget + first_index_stop_poll_ms (+ scheduling).
	static const uint32_t first_index_connect_budget_ms = 120000;
	// the budget in force: the above, or a shorter one from the test seam
	// FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS (never set in production)
	static uint32_t first_index_connect_budget();
	// true while `failing_ms` (time since the first of the consecutive connect failures) is within the budget
	static bool first_index_connect_budget_left(uint64_t failing_ms, uint32_t budget_ms = first_index_connect_budget_ms);
	// the deadline of one connect: min(first_index_attempt_deadline_ms, what is left of the budget); 0 = none left
	static uint32_t first_index_attempt_deadline(uint64_t failing_ms, uint32_t budget_ms = first_index_connect_budget_ms);

	// the result of one registration attempt (connect + node add)
	enum first_index_step {
		first_index_registered,	// the operator answered the registration: go on
		first_index_pending,	// exactly the pending answer: wait and try again
		first_index_failed		// anything else: startup fails, as before
	};
	// the decision (pure): only an explicit pending answer, with the wait enabled, waits
	static first_index_step first_index_decide(bool wait_enabled, bool connected, bool added, bool pending_answer, bool connect_budget_left);
	// the line is exactly the pending answer (a trailing line delimiter is ignored)
	static bool is_first_build_pending_line(const char* line);

	enum first_index_wait_result {
		first_index_wait_registered,
		first_index_wait_failed,
		first_index_wait_stopped
	};
	// runs `attempt` until it is not pending; sleeps first_index_backoff_ms
	// between attempts through `sleep_ms`. `stop` (may be empty) is checked
	// after a pending answer and after the backoff and ends the wait.
	// `heartbeat` (may be empty) is called after each pending answer and after
	// each backoff, never inside an attempt, so a stalled attempt leaves it stale.
	static first_index_wait_result run_first_index_wait(const boost::function<first_index_step()>& attempt,
			const boost::function<void(uint32_t)>& sleep_ms,
			const boost::function<uint32_t()>& jitter_permille,
			const boost::function<bool()>& stop,
			const boost::function<void()>& heartbeat = boost::function<void()>());
	// runs `open` (a connect that may sit in a resolver) on a helper thread
	// and waits for it at most deadline_ms, looking at `stop` every poll_ms;
	// an empty connection if the deadline passed or stop was requested (the
	// helper thread is left to finish on its own; `stopped` tells which)
	static shared_connection open_bounded(const boost::function<shared_connection()>& open,
			const boost::function<bool()>& stop, uint32_t deadline_ms, uint32_t poll_ms, bool* stopped = NULL);

	int add_node(string node_server_name, int node_server_port);
	int down_node(string node_server_name, int node_server_port, bool shutdown_mode = false);
	int shutdown_node(string node_server_name, int node_server_port);
	int ready_node(string node_server_name, int node_server_port);
	int up_node(string node_server_name, int node_server_port);
	int remove_node(string node_server_name, int node_server_port);
	int set_node_role(string node_server_name, int node_server_port, role node_role, int node_balance, int node_partition);
	int set_node_state(string node_server_name, int node_server_port, state node_state);
	int reconstruct_node(vector<node> v, uint64_t node_map_version = 0);
	void write_section_enter();
	void write_section_leave();
	// enter, waiting at most until the monotonic deadline_ms (0 = no limit,
	// as write_section_enter); false = not entered (the section stayed busy).
	// A nested entry in the same thread never waits.
	bool write_section_enter_until(uint64_t deadline_ms);
	// W: how long a write waits for its partition to get a master (msec, 0 =
	// fail at once as before)
	void set_master_wait_ms(int ms) { this->_master_wait_ms = ms; };
	int get_master_wait_ms() const { return this->_master_wait_ms; };
	// the monotonic msec by which a client request that reached this node at
	// o->arrival_ms() must be answered: arrival + W - R, R = the reserve of the
	// terminal error (connection::reply_reserve_for); 0 = W off, no limit
	uint64_t request_deadline(const op* o) const;
	uint64_t get_map_generation();
	// wait until the map generation moves past `seen` or the monotonic
	// `deadline_ms` passes; true = it moved
	bool wait_map_change(uint64_t seen, uint64_t deadline_ms);
	bool _read_wait_for_master(uint64_t generation, bool& waiting, uint64_t deadline, bool& expired, int n, const string& key);
	// enter only if the section is free of a queued swap (tryrdlock); false =
	// not entered. Used by the tests to observe the swap's priority.
	bool write_section_try_enter();
	int run_boot_shift();
	void set_activation_pending(bool v) { this->_activation_pending = v; };
	int _run_boot_shift_locked();

	int set_storage(storage* st) { this->_storage = st; return 0; };

	int notify_master_reconstruction() { int n; pthread_mutex_lock(&this->_mutex_master_reconstruction); this->_master_reconstruction--; n = this->_master_reconstruction; pthread_mutex_unlock(&this->_mutex_master_reconstruction); return n; };
	int activate_node(bool skip_ready_state = false);
	int deactivate_node();
	int shutdown_node();
	int request_down_node(string node_server_name, int node_server_port);
	int request_up_node(string node_server_name, int node_server_port);
	int add_proxy_event_listener(shared_proxy_event_listener listener);
	proxy_request pre_proxy_read(op_proxy_read* op, storage::entry& e, void* parameter, shared_queue_proxy_read& q);
	proxy_request pre_proxy_write(op_proxy_write* op, shared_queue_proxy_write& q, uint64_t generic_value = 0);
	proxy_request post_proxy_write(op_proxy_write* op, bool sync = false);
private:
	int _reconstruct_node(vector<node> v, uint64_t node_map_version);
	proxy_request _post_proxy_write(op_proxy_write* op, bool sync);
public:
	// a client write forwarded with noreply to a master that turned proxy
	// before it was sent: queued again to the partition's master in force
	// (waiting up to master-wait-msec for one), at most 5 times
	int reroute_skipped_noreply_write(shared_queue_proxy_write q);
	// how long a forward is offered again when the forwarding thread found
	// for its destination was ending or reused (_enqueue); a test seam
	static int enqueue_retry_ms;
	// TEST SEAM (FLARE_TEST_READ_TRACE_PREFIX): is `key` traced, and log the
	// ANSWER a traced read got (hit / miss / unavailable + why), on the same
	// connection identity as the decision line.
	static bool is_read_traced(const string& key);
	static void trace_read_result(op_proxy_read* o, const string& key, const char* result, const char* reason);

	uint64_t get_node_map_version() {
		uint64_t node_map_version;
		pthread_mutex_lock(&this->_mutex_node_map_version);
		node_map_version = this->_node_map_version;
		pthread_mutex_unlock(&this->_mutex_node_map_version);
		return node_map_version;
	}
	node get_node(string node_key);
	inline node get_node(string node_server_name, int node_server_port) {
		return this->get_node(this->to_node_key(node_server_name, node_server_port));
	}
	vector<node> get_node();
	vector<node> get_slave_node();
	// True only when the map in force names the key's partition and its master
	// is node_key. An unresolvable partition (empty map, no entry) is false:
	// nothing is sent to a node not known to be the master.
	bool is_forward_target_master(storage::entry& e, const string& node_key);

	storage::hash_algorithm get_key_hash_algorithm() { return this->_key_hash_algorithm; };
	storage::hash_algorithm get_proxy_hash_algorithm() { return this->_proxy_hash_algorithm; };
	int set_key_hash_algorithm(storage::hash_algorithm key_hash_algorithm) { this->_key_hash_algorithm = key_hash_algorithm; return 0; };
	key_resolver* get_key_resolver() { return this->_key_resolver; };
	int set_monitor_threshold(int monitor_threshold);
	int set_monitor_interval(int monitor_interval);
	int set_monitor_read_timeout(int monitor_read_timeout);
	int get_partition_size() { return this->_partition_size; };
	int set_partition_size(int partition_size) { this->_partition_size = partition_size; return 0; };
	int get_node_partition_map_size();
	// Node key of the partition's master in the CURRENT map (active map, else
	// the prepare map); "" when the partition has none. Read under the
	// partition-map lock; a reconstruction re-reads it every attempt.
	string get_partition_master_key(int partition);
	string get_own_node_key() { return this->_node_key; }
	// the 100 ms window: refuse (non-empty) a map that carries a leader generation
	// and a handover id when this node's storage says so (stale leader, not
	// installed, or no sealed record for a map that makes this node the master)
	string handover_map_gate(uint64_t gen, const string& hid, const vector<node>& v);
	bool is_promotion_refused() { return this->_promotion_refused; }
	string get_promotion_refused_why() { return this->_promotion_refused ? this->_promotion_refused_why : string(""); }
	// ---- R3: source eligibility of this node's copy ----------------------
	source_binding get_read_source();
	// a completed, validated copy (reconstruction activated it)
	void bind_read_source(const string& source, const string& master_id, const string& source_epoch, const string& reason);
	// A replica committed a continued history: move the binding of a still
	// valid copy to it. Under the map write locks the caller holds.
	void continue_read_source_locked(const string& source, const string& master_id, const string& source_epoch);
	// no validated copy any more (a reconstruction started, or the role changed)
	void reset_read_source(const string& reason);
	storage* get_storage() { return this->_storage; }
	// the validator's decision, applied only if the binding is still the one
	// it judged (generation) and `current` is still the partition's master
	bool apply_source_decision(unsigned long long generation, const string& current, source_decision d, const string& reason);
	// own (role, state, partition) from the current map
	bool get_own_assignment(role& r, state& st, int& partition);
	// Holds the node map (read lock) so no map is installed meanwhile: this
	// node's role, state and node_map_version stay what they are until
	// release_node_map(). Keep it short — a map waiting to be installed
	// holds back writes. While held, read this node's assignment with
	// get_own_assignment_held (never get_own_assignment: no nested lock).
	void hold_node_map() { pthread_rwlock_rdlock(&this->_mutex_node_map); }
	void release_node_map() { pthread_rwlock_unlock(&this->_mutex_node_map); }
	bool get_own_assignment_held(role& r, state& st, int& partition);
	// true when this node's copy is being rebuilt, so a forward carrying
	// another history is expected to be refused: own assignment is a slave in
	// state_prepare, or (backstop) the storage reports a parked / in-flight
	// rebuild. An Active replica is never "rebuild pending".
	bool is_rebuild_pending_here(storage* st);
	// validator pacing: sleep until woken or `timeout_ms`
	void wait_source_check(int timeout_ms);
	void wake_source_validator();
	int get_source_check_interval_ms() { return this->_source_check_interval_ms; }
	int set_source_check_interval_ms(int ms) { this->_source_check_interval_ms = ms > 0 ? ms : 2000; return 0; }
	int start_source_validator();
	int set_proxy_concurrency(int proxy_concurrency) { this->_proxy_concurrency = proxy_concurrency; return 0; };
	int get_reconstruction_interval() { return this->_reconstruction_interval; };
	int set_reconstruction_interval(int reconstruction_interval) { this->_reconstruction_interval = reconstruction_interval; return 0; };
	int get_reconstruction_bwlimit() { return this->_reconstruction_bwlimit; };
	// SAF-10b stage 3: when set, a forwarded write carries the source's
	// replication identity ("rl=<epoch>/<label>") and the destination applies
	// it through the common rule instead of a plain local set. OFF by default:
	// a node that predates the tag would reject the request outright, so this
	// may only be turned on once every node in the cluster understands it.
	int set_repl_identity_forward(bool b) { this->_repl_identity_forward = b; return 0; };
	bool get_repl_identity_forward() { return this->_repl_identity_forward; };

	// CONTINUOUS REPLICATION lifecycle (SAF-10c). When enabled, a node that is
	// an ACTIVE SLAVE on a RocksDB backend runs one follower against its
	// partition's master, started and stopped from the node map: it is
	// (re)evaluated after every accepted map, and on every change of this
	// flag. OFF by default; the follower applies only through the common
	// rule, so it is safe to enable only once repl-identity-forward is on
	// cluster-wide as well.
	int set_wal_follow_enabled(bool b);
	bool get_wal_follow_enabled() { return this->_wal_follow_enabled; };
	int set_wal_follow_limits(uint64_t max_batches, uint64_t max_bytes, int poll_interval_usec,
			int batch_delay_usec = 0) {
		this->_wal_follow_max_batches = max_batches;
		this->_wal_follow_max_bytes = max_bytes;
		this->_wal_follow_poll_interval_usec = poll_interval_usec;
		this->_wal_follow_batch_delay_usec = batch_delay_usec;
		return 0;
	};
	// Stop the follower (shutdown path).
	int stop_wal_follower();
	int set_reconstruction_bwlimit(int reconstruction_bwlimit) { this->_reconstruction_bwlimit = reconstruction_bwlimit; return 0; };
	replication get_replication_type() { return this->_replication_type; };
	int set_replication_type(string replication_type) { cluster::replication_cast(replication_type, this->_replication_type); return 0; };
	string get_server_name() { return this->_server_name; };
	int get_server_port() { return this->_server_port; };
	string get_index_server_name() { return this->_index_servers[0].index_server_name; };
	int get_index_server_port() { return this->_index_servers[0].index_server_port; };
	int set_index_servers(const vector<index_server>& index_servers) {
		this->_index_servers = index_servers;
		return 0;
	};
	uint32_t get_max_total_thread_queue() { return this->_max_total_thread_queue; };
	uint32_t set_max_total_thread_queue(uint32_t max_total_thread_queue) { this->_max_total_thread_queue = max_total_thread_queue; return 0; };
	bool is_read_unavailable_error() { return this->_read_unavailable_error; };
	void set_read_unavailable_error(bool b) { this->_read_unavailable_error = b; };

#ifdef ENABLE_MYSQL_REPLICATION
	int set_mysql_replication(bool mysql_replication) { this->_mysql_replication = mysql_replication; return 0; };
	bool is_mysql_replication() { return this->_mysql_replication; };
#endif
	int set_noreply_window_limit(int noreply_window_limit) { this->_noreply_window_limit = noreply_window_limit; return 0; };
	int get_noreply_window_limit() { return this->_noreply_window_limit; }

	inline string to_node_key(string server_name, int server_port) {
		string node_key = server_name + ":" + boost::lexical_cast<string>(server_port);
		return node_key;
	};

	inline int from_node_key(string node_key, string& server_name, int& server_port) {
		string::size_type n = node_key.find(":", 0);
		if (n == string::npos) {
			return -1;
		}
		server_name = node_key.substr(0, n);
		try {
			server_port = boost::lexical_cast<int>(node_key.substr(n+1));
		} catch (boost::bad_lexical_cast e) {
			return -1;
		}
		return 0;
	}

	static inline int replication_cast(string s, replication& t) {
		if (s == "async") {
			t = replication_async;
		} else if (s == "sync") {
			t = replication_sync;
		} else {
			return -1;
		}
		return 0;
	}

	static inline string replication_cast(replication t) {
		switch (t) {
		case replication_async:
			return "async";
		case replication_sync:
			return "sync";
		}
		return "";
	}

	static inline int role_cast(string s, role& r) {
		if (s == "master") {
			r = role_master;
		} else if (s == "slave") {
			r = role_slave;
		} else if (s == "proxy") {
			r = role_proxy;
		} else {
			return -1;
		}
		return 0;
	}

	static inline string role_cast(role r) {
		switch (r) {
		case role_master:
			return "master";
		case role_slave:
			return "slave";
		case role_proxy:
			return "proxy";
		}
		return "";
	}

	static inline int state_cast(string s, state& t) {
		if (s == "active") {
			t = state_active;
		} else if (s == "prepare") {
			t = state_prepare;
		} else if (s == "down") {
			t = state_down;
		} else if (s == "ready") {
			t = state_ready;
		} else {
			return -1;
		}
		return 0;
	}

	static inline string state_cast(state t) {
		switch (t) {
		case state_active:
			return "active";
		case state_prepare:
			return "prepare";
		case state_down:
			return "down";
		case state_ready:
			return "ready";
		}
		return "";
	}

protected:
	int _shift_node_state(string node_key, state old_state, state new_state);
	int _shift_node_role(string node_key, role old_role, int old_partition, role new_role, int new_partition);
	// restore provenance: the binding the accepted map gives this node in
	// `partition`, count informational ("v1 partition=.. partitions=.. size=.. hash=.. resolver=..
	// hint=.. virtual=.."); assumes the partition map is locked
	string _partition_binding_for(int partition);
	int _enqueue(shared_thread_queue q, string node_key, int key_hash, bool sync = false);
	int _enqueue(shared_thread_queue q, thread_pool::thread_type t, bool sync);
	int _broadcast(shared_thread_queue q, bool sync, vector<string> prior_node_key, string exclude_node_key = "");
	int _save();
	int _load(bool update_monitor = true);
	void _update();
	int _reconstruct_node_partition(bool lock = true);
	int _check_node_balance(string node_key, int node_balance);
	int _check_node_partition(int node_partition, bool& preparing);
	int _check_node_partition_for_new(int node_partition, bool& preparing);
	int _determine_partition(storage::entry& e, partition& p, bool include_prepare, bool& is_preprare);
	// TEST SEAM (E2E only): with FLARE_TEST_READ_TRACE_PREFIX set, one log
	// line per read of a key with that prefix, recording what this process
	// based the local-or-proxy decision on. Unset (the default): no effect.
	void _trace_read(const string& key, const string& conn, const string& via, const char* decision, const string& reason, const partition& p, int partition_index, const string& target, const string& follow);
	// Start/stop/restart the follower to match this node's role in the
	// current maps. Assumes node_map and node_partition_map are locked by the
	// caller (it only reads them).
	int _reconcile_wal_follower_locked();
	// R3: called with the map write locks held, right after a map is installed
	void _check_read_source_locked(uint64_t node_map_version);
	bool _is_local_proxy_request(op_proxy_write* op);
	// L4: the immediate sender (last proxy mark) is a master of `partition` in
	// this node's map (active or the down placeholder), or the prepare master
	bool _is_partition_master_sender(op_proxy_write* op, int partition, const string& prepare_master);
	string _get_partition_key(string key);
	// t_id: the thread's id (map key) in the copy it was found in; pass it to
	// thread::enqueue so a thread reused since then refuses the item
	int _get_proxy_thread(string node_key, int key_hash, shared_thread& t, unsigned int& t_id);
	shared_connection _open_index();
	// one registration attempt of startup_node (see first_index_step)
	first_index_step _first_index_attempt(shared_connection& c, vector<node>& v);
	static shared_connection _open_index_for_wait(vector<index_server> servers, int deadline_ms);
	static uint64_t _mono_ms();
	void _first_index_sleep(uint32_t ms);
	static void _sleep_ms(uint32_t ms, const boost::function<bool()>& stop);
	static uint32_t _jitter_permille();
	static void _first_index_heartbeat();
	shared_connection _open_index_single_server();
	shared_connection _open_index_redundant();
	int _get_reconstruction_bwlimit_for_new_partition(size_t current_partition_size);

	int _set_node_map_version(uint64_t node_map_version) {
		pthread_mutex_lock(&this->_mutex_node_map_version);
		this->_node_map_version = node_map_version;
		pthread_mutex_unlock(&this->_mutex_node_map_version);
		return 0;
	}

	uint64_t _increment_node_map_version() {
		uint64_t node_map_version;
		pthread_mutex_lock(&this->_mutex_node_map_version);
		node_map_version = this->_node_map_version;
		this->_node_map_version++;
		pthread_mutex_unlock(&this->_mutex_node_map_version);
		return node_map_version;
	}
};

}	// namespace flare
}	// namespace gree

#endif	// CLUSTER_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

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
 *	cluster.cc
 *
 *	implementation of gree::flare::cluster
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include "cluster.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif
#include "connection_tcp.h"
#include "handler_monitor.h"
#include "handler_proxy.h"
#include "handler_reconstruction.h"
#include "handler_wal_follower.h"
#include "handler_source_validator.h"
#include "app.h"
#include "key_resolver_modular.h"
#include "op_meta.h"
#include "op_node_add.h"
#include "op_node_role.h"
#include "op_node_state.h"
#include "op_shutdown.h"
#include "op_proxy_read.h"
#include "op_proxy_write.h"
#include "queue_node_sync.h"
#include "queue_node_state.h"
#include "queue_proxy_read.h"
#include "queue_proxy_write.h"
#include "queue_update_monitor_option.h"
#include "coordinator.h"
#include "external_follower.h"
#include "proxy_event_listener.h"

#include <functional>
#include <boost/shared_ptr.hpp>
#include <pthread.h>
#include <time.h>
#include <boost/bind.hpp>
#include <cerrno>
#include <cstdio>
#include <cstring>

namespace gree {
namespace flare {

const char* const cluster::first_build_pending_answer = "first_build_approval_pending";
const char* const cluster::first_index_wait_marker = "/tmp/flared-waiting-first-index";

// {{{ global functions
// }}}

// {{{ ctor/dtor
/**
 *	ctor for cluster
 */
cluster::cluster(thread_pool* req_tp, thread_pool* other_tp, string server_name, int server_port):
		_req_thread_pool(req_tp),
		_other_thread_pool(other_tp),
		_key_hash_algorithm(storage::hash_algorithm_simple),
		_proxy_hash_algorithm(storage::hash_algorithm_murmur),
		_key_resolver(NULL),
		_storage(NULL),
		_type(type_node),
		_master_reconstruction(0),
		_boot_shift_pending(false),
		_master_epoch_advanced(false),
		_applying_map_version(0),
		_reannounce_active(false),
		_activation_pending(false),
		_node_map_version(0),
		_server_name(server_name),
		_server_port(server_port),
		_monitor_threshold(0),
		_monitor_interval(0),
		_monitor_read_timeout(0),
		_partition_size(default_partition_size),
		_thread_type(default_thread_type),
#ifdef ENABLE_MYSQL_REPLICATION
		_mysql_replication(false),
#endif
		_coordinator(NULL),
		_noreply_window_limit(0),
		_proxy_concurrency(0),
		_reconstruction_interval(0),
		_reconstruction_bwlimit(0),
		_repl_identity_forward(false),
		_wal_follow_enabled(false),
		_wal_follow_max_batches(4096),
		_wal_follow_max_bytes(4 * 1024 * 1024),
		_wal_follow_poll_interval_usec(200 * 1000),
		_wal_follow_batch_delay_usec(0),
		_replication_type(replication_async),
		_proxy_prior_netmask(0), 
		_wait_first_index_connect(false),
		_first_index_connect_fail_since_ms(0),
		_max_total_thread_queue(0),
		_read_unavailable_error(false) {
	this->_node_key = this->to_node_key(server_name, server_port);
	pthread_mutex_init(&this->_mutex_serialization, NULL);
	pthread_mutex_init(&this->_mutex_master_reconstruction, NULL);
	pthread_mutex_init(&this->_mutex_node_map_version, NULL);
	pthread_rwlock_init(&this->_mutex_node_map, NULL);
	pthread_rwlock_init(&this->_mutex_node_partition_map, NULL);
	{
		// writer preference, so a map swap is not starved by a steady write load.
		// On glibc PTHREAD_RWLOCK_PREFER_WRITER_NONRECURSIVE_NP is an enum
		// constant, not a macro: test the C library, not the name (review of
		// 8d64aaf). Other C libraries keep their default policy; the
		// sustained-reader test (test_cluster) shows whether a swap gets the
		// lock under continuous writes on the platform it runs on.
		pthread_rwlockattr_t a;
		pthread_rwlockattr_init(&a);
#if defined(__GLIBC__)
		pthread_rwlockattr_setkind_np(&a, PTHREAD_RWLOCK_PREFER_WRITER_NONRECURSIVE_NP);
#endif
		pthread_rwlock_init(&this->_mutex_write_section, &a);
		pthread_rwlockattr_destroy(&a);
	}
	pthread_mutex_init(&this->_mutex_read_source, NULL);
	pthread_cond_init(&this->_cond_read_source, NULL);
	this->_read_source_wake = false;
	pthread_mutex_init(&this->_mutex_map_generation, NULL);
	{
		// timed waits on the monotonic clock (the deadline is monotonic)
		pthread_condattr_t ca;
		pthread_condattr_init(&ca);
		pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
		pthread_cond_init(&this->_cond_map_generation, &ca);
		pthread_condattr_destroy(&ca);
	}
	this->_map_generation = 0;
	this->_master_wait_ms = 0;
	this->_source_check_interval_ms = 2000;
}

/**
 *	dtor for cluster
 */
cluster::~cluster() {
	if (this->_coordinator != NULL) {
		this->_coordinator->set_update_handler(NULL);
		this->_coordinator = NULL;
	}

	delete this->_key_resolver;
	this->_key_resolver = NULL;

	this->_proxy_event_listeners.clear();
	this->_fixed_proxy_event_listeners.clear();
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	parse node sync line
 */
int cluster::node::parse(const char* p) {
	char q[BUFSIZ];
	try {
		int i = util::next_word(p, q, sizeof(q));
		if (strcmp(q, "NODE") != 0) {
			log_warning("unknown first token [%s]", q);
			return -1;
		}

		// node_server_name
		i += util::next_word(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no server name (required)", 0);
			return -1;
		}
		this->node_server_name = q;

		// node_server_port
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no server port (required)", 0);
			return -1;
		}
		this->node_server_port = boost::lexical_cast<int>(q);

		// node_role
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no role (required)", 0);
			return -1;
		}
		this->node_role = static_cast<cluster::role>(boost::lexical_cast<int>(q));

		// node_state
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no state (required)", 0);
			return -1;
		}
		this->node_state = static_cast<cluster::state>(boost::lexical_cast<int>(q));

		// node_partition
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no partition (required)", 0);
			return -1;
		}
		this->node_partition = boost::lexical_cast<int>(q);

		// node_balance
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no balance (required)", 0);
			return -1;
		}
		this->node_balance = boost::lexical_cast<int>(q);

		// node_thread_type
		i += util::next_digit(p+i, q, sizeof(q));
		if (q[0] == '\0') {
			log_warning("no thread_type (required)", 0);
			return -1;
		}
		this->node_thread_type = boost::lexical_cast<int>(q);
	} catch (boost::bad_lexical_cast e) {
		log_warning("invalid digit [%s]", e.what());
		return -1;
	}

	return 0;
}

/**
 *	startup proc for index process
 */
int cluster::startup_index(coordinator* coord, key_resolver::type key_resolver_type, int key_resolver_modular_hint, int key_resolver_modular_virtual) {
	this->_type = type_index;

	// setup
	if (coord == NULL) {
		log_err("invalid coordinator %p", coord);
		return -1;
	}
	this->_coordinator = coord;

	// key resolver
	if (key_resolver_type == key_resolver::type_modular) {
		this->_key_resolver = new key_resolver_modular(this->_partition_size, key_resolver_modular_hint, key_resolver_modular_virtual);
	} else {
		log_err("unknown key resolver type [%s]", key_resolver::type_cast(key_resolver_type).c_str());
		return -1;
	}
	if (this->_key_resolver->startup() < 0) {
		return -1;
	}

	// load
	coordinator::shared_operation operation;
	if (this->_coordinator->begin_operation(operation, "startup index") < 0) {
		log_err("failed to acquire coordination lock", 0);
		return -1;
	}
	if (this->_load(false) < 0) {
		log_err("failed to load serialized vars (node map, etc)", 0);
		this->_coordinator->end_operation(operation);
		return -1;
	}
	if (this->_reconstruct_node_partition() < 0) {
		log_err("failed to reconstruct node partition map", 0);
		this->_coordinator->end_operation(operation);
		return -1;
	}
	if (this->_coordinator->end_operation(operation) < 0) {
		log_err("failed to release coordination lock", 0);
		return -1;
	}

	// monitoring threads
	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		shared_thread t = this->_other_thread_pool->get(it->second.node_thread_type);
		handler_monitor* h = new handler_monitor(t, this, it->second.node_server_name, it->second.node_server_port);
		h->set_monitor_threshold(this->_monitor_threshold);
		h->set_monitor_interval(this->_monitor_interval);
		h->set_monitor_read_timeout(this->_monitor_read_timeout);
		t->trigger(h);
	}

	this->_coordinator->set_update_handler(boost::bind(&cluster::_update, this));

	return 0;
}

/**
 *	startup proc for node process
 */
int cluster::startup_node(const vector<index_server>& index_servers, uint32_t proxy_prior_netmask) {
	this->_type = type_node;
	this->_index_servers = index_servers;

	if (proxy_prior_netmask != 0) {
		this->_proxy_prior_netmask = htonl((uint32_t)0xffffffff << (32-proxy_prior_netmask)); // length -> mask bits
		struct in_addr in;
		in.s_addr = util::inet_addr(this->_server_name.c_str(), this->_proxy_prior_netmask);
		log_notice("my network address (server_name=%s, proxy_prior_netmask=0x%x, prior_network_address=%s)", this->_server_name.c_str(), ntohl(this->_proxy_prior_netmask), inet_ntoa(in));
	}

	log_notice("setting up cluster node... (type=%d, index_server_name=%s, index_server_port=%d)", this->_type, this->_index_servers[0].index_server_name.c_str(), this->_index_servers[0].index_server_port);

	shared_connection c;
	vector<node> v;
	if (this->_wait_first_index_connect) {
		// the first attempt is the plain one (as without the wait); only the
		// operator's explicit pending answer to it turns startup into a wait.
		// flared listens only after its registration, so the liveness probe
		// cannot reach its port while it waits here: this marker tells the
		// probe that the process is alive and waiting (the chart's liveness
		// accepts it while it is fresh). It exists during that wait and is
		// removed after it (also on a shutdown request); flared writes it again
		// while it opens its storage, before it listens (flared.cc).
		first_index_wait_result r = run_first_index_wait(
				boost::bind(&cluster::_first_index_attempt, this, boost::ref(c), boost::ref(v)),
				boost::bind(&cluster::_first_index_sleep, this, _1),
				boost::bind(&cluster::_jitter_permille),
				this->_first_index_stop,
				boost::bind(&cluster::_first_index_heartbeat));
		unlink(first_index_wait_marker);
		if (r == first_index_wait_stopped) {
			log_notice("shutdown requested while waiting for the first-build approval", 0);
			return -1;
		}
		if (r != first_index_wait_registered) {
			if (this->_first_index_stop && this->_first_index_stop()) {
				log_notice("shutdown requested during the first-build wait", 0);
			}
			return -1;
		}
	} else if (this->_first_index_attempt(c, v) != first_index_registered) {
		return -1;
	}

	// get meta data from index server
	key_resolver::type key_resolver_type;
	int partition_size = cluster::default_partition_size;
	storage::hash_algorithm key_hash_algorithm = storage::hash_algorithm_simple;
	int key_resolver_modular_hint = 0;
	int key_resolver_modular_virtual = cluster::default_key_resolver_modular_virtual;
	op_meta* p_m = new op_meta(c, this);
	if (p_m->run_client(partition_size, key_hash_algorithm, key_resolver_type, key_resolver_modular_hint, key_resolver_modular_virtual) < 0) {
		log_err("failed to get meta data from index server", 0);
		delete p_m;
		return -1;
	}
	delete p_m;

	log_notice("meta data from index server:", 0);
	log_notice("  partition_size:                 %d", partition_size);
	log_notice("  key_hash_algorithm:             %s", storage::hash_algorithm_cast(key_hash_algorithm).c_str());
	log_notice("  key_resolver_type:              %s", key_resolver::type_cast(key_resolver_type).c_str());
	log_notice("  key_resolver_modular_hint:      %d", key_resolver_modular_hint);
	log_notice("  key_resolver_modular_virtual:   %d", key_resolver_modular_virtual);
	this->_partition_size = partition_size;
	this->_key_hash_algorithm = key_hash_algorithm;

	// startup key resolver
	if (key_resolver_type == key_resolver::type_modular) {
		this->_key_resolver = new key_resolver_modular(partition_size, key_resolver_modular_hint, key_resolver_modular_virtual);
	} else {
		log_err("unknown key resolver type [%s]", key_resolver::type_cast(key_resolver_type).c_str());
		return -1;
	}
	if (this->_key_resolver->startup() < 0) {
		return -1;
	}

	// set state and other nodes
	if (this->reconstruct_node(v) < 0) {
		log_err("failed to reconstruct node map", 0);
		return -1;
	}

	vector<shared_proxy_event_listener> listeners;
	for (list<shared_proxy_event_listener>::iterator it = this->_proxy_event_listeners.begin();
			   it != this->_proxy_event_listeners.end(); it++) {
		listeners.push_back(*it);
	}
	this->_fixed_proxy_event_listeners = listeners;

	return 0;
}

uint32_t cluster::first_index_backoff_ms(unsigned attempt, uint32_t jitter_permille) {
	uint64_t ceiling = first_index_backoff_base_ms;
	for (unsigned i = 0; i < attempt && ceiling < first_index_backoff_cap_ms; i++) {
		ceiling *= 2;
	}
	if (ceiling > first_index_backoff_cap_ms) {
		ceiling = first_index_backoff_cap_ms;
	}
	if (jitter_permille > 1000) {
		jitter_permille = 1000;
	}
	uint64_t half = ceiling / 2;
	return (uint32_t)(half + (ceiling - half) * jitter_permille / 1000);
}

bool cluster::is_first_build_pending_line(const char* line) {
	if (line == NULL) {
		return false;
	}
	size_t n = strlen(first_build_pending_answer);
	if (strncmp(line, "SERVER_ERROR ", 13) != 0 || strncmp(line + 13, first_build_pending_answer, n) != 0) {
		return false;
	}
	const char* rest = line + 13 + n;
	return strcmp(rest, "") == 0 || strcmp(rest, "\n") == 0 || strcmp(rest, "\r\n") == 0;
}

uint32_t cluster::first_index_connect_budget() {
	// TEST SEAM (never set in production): FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS
	// shortens the budget so a deadline test does not take 120 s
	const char* e = getenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
	if (e != NULL) {
		long v = strtol(e, NULL, 10);
		if (v > 0 && v < (long)first_index_connect_budget_ms) {
			return (uint32_t)v;
		}
	}
	return first_index_connect_budget_ms;
}

bool cluster::first_index_connect_budget_left(uint64_t failing_ms, uint32_t budget_ms) {
	return failing_ms < budget_ms;
}

uint32_t cluster::first_index_attempt_deadline(uint64_t failing_ms, uint32_t budget_ms) {
	if (!first_index_connect_budget_left(failing_ms, budget_ms)) {
		return 0;
	}
	uint64_t left = budget_ms - failing_ms;
	return left < first_index_attempt_deadline_ms ? (uint32_t)left : first_index_attempt_deadline_ms;
}

uint64_t cluster::_mono_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 + 1;	// +1: never 0
}

// the backoff never reaches past the end of the connect-failure budget
void cluster::_first_index_sleep(uint32_t ms) {
	if (this->_first_index_connect_fail_since_ms != 0) {
		uint64_t used = _mono_ms() - this->_first_index_connect_fail_since_ms;
		uint32_t budget = first_index_connect_budget();
		uint64_t left = used < budget ? budget - used : 0;
		if (left < ms) {
			ms = (uint32_t)left;
		}
	}
	_sleep_ms(ms, this->_first_index_stop);
}

cluster::first_index_step cluster::first_index_decide(bool wait_enabled, bool connected, bool added, bool pending_answer, bool connect_budget_left) {
	if (!connected) {
		// refused, timed out, unreachable, resolver: waited out (bounded) only with the wait enabled
		return (wait_enabled && connect_budget_left) ? first_index_pending : first_index_failed;
	}
	if (added) {
		return first_index_registered;
	}
	return (wait_enabled && pending_answer) ? first_index_pending : first_index_failed;
}

cluster::first_index_step cluster::_first_index_attempt(shared_connection& c, vector<node>& v) {
	c.reset();
	v.clear();
	uint32_t budget = first_index_connect_budget();
	if (this->_wait_first_index_connect) {
		// Every connect of the wait, the first one included, is bounded by what
		// is left of the budget (consecutive failures, counted from the start
		// of the first attempt) and stoppable: flared gives up at
		// budget + first_index_stop_poll_ms at the latest, never inside a
		// blocking connect or a resolver.
		uint64_t start = _mono_ms();
		if (this->_first_index_connect_fail_since_ms == 0) {
			this->_first_index_connect_fail_since_ms = start;
		}
		uint32_t deadline = first_index_attempt_deadline(start - this->_first_index_connect_fail_since_ms, budget);
		if (deadline == 0) {
			log_err("failed to connect to index server (the %u msec budget is used up)", budget);
			return first_index_decide(true, false, false, false, false);
		}
		c = open_bounded(boost::bind(&cluster::_open_index_for_wait, this->_index_servers, (int)deadline),
				this->_first_index_stop, deadline, first_index_stop_poll_ms);
	} else {
		c = this->_open_index();
	}
	if (!c) {
		uint64_t now_ms = _mono_ms();
		uint64_t used = this->_wait_first_index_connect ? now_ms - this->_first_index_connect_fail_since_ms : 0;
		first_index_step r = first_index_decide(this->_wait_first_index_connect, false, false, false,
				first_index_connect_budget_left(used, budget));
		if (r == first_index_pending) {
			log_warning("failed to connect to index server; waiting and retrying (%llu msec of the %u msec budget used)", (unsigned long long)used, (unsigned)budget);
		} else {
			log_err("failed to connect to index server", 0);
		}
		return r;
	}
	this->_first_index_connect_fail_since_ms = 0;	// connected: the failures are not consecutive any more
	op_node_add* p_na = new op_node_add(c, this);
	bool added = p_na->run_client(v) >= 0;
	bool pending = p_na->first_build_pending();
	delete p_na;
	first_index_step r = first_index_decide(this->_wait_first_index_connect, true, added, pending, false);
	if (r == first_index_pending) {
		c.reset();	// the operator serves nothing yet: a new connection per attempt
	} else if (r == first_index_failed) {
		log_err("failed to add node to index server", 0);
	}
	return r;
}

cluster::first_index_wait_result cluster::run_first_index_wait(const boost::function<first_index_step()>& attempt,
		const boost::function<void(uint32_t)>& sleep_ms,
		const boost::function<uint32_t()>& jitter_permille,
		const boost::function<bool()>& stop,
		const boost::function<void()>& heartbeat) {
	for (unsigned n = 0; ; n++) {
		first_index_step r = attempt();
		if (r == first_index_registered) {
			return first_index_wait_registered;
		}
		if (r == first_index_failed) {
			return first_index_wait_failed;
		}
		if (stop && stop()) {
			return first_index_wait_stopped;
		}
		if (heartbeat) {
			heartbeat();
		}
		uint32_t ms = first_index_backoff_ms(n, jitter_permille());
		// log on the first answer, then about once a minute at the cap (3 s)
		if (n == 0 || n % 20 == 0) {
			log_warning("first registration with the index server is not done yet (try %u; the operator answers %s or is not reachable); retrying in %u msec -- flared keeps waiting", n + 1, first_build_pending_answer, ms);
		}
		sleep_ms(ms);
		if (stop && stop()) {
			return first_index_wait_stopped;
		}
		if (heartbeat) {
			heartbeat();
		}
	}
}

namespace {
	// state shared by open_bounded's caller and its helper thread; the helper
	// may outlive the caller (a resolver that does not return), so it owns a
	// reference of its own
	struct bounded_open_state {
		pthread_mutex_t mutex;
		pthread_cond_t cond;
		bool done;
		shared_connection result;
		boost::function<shared_connection()> open;
		bounded_open_state(const boost::function<shared_connection()>& o): done(false), open(o) {
			pthread_mutex_init(&mutex, NULL);
			pthread_cond_init(&cond, NULL);
		}
		~bounded_open_state() {
			pthread_cond_destroy(&cond);
			pthread_mutex_destroy(&mutex);
		}
	};
	void* bounded_open_run(void* arg) {
		boost::shared_ptr<bounded_open_state>* sp = static_cast<boost::shared_ptr<bounded_open_state>*>(arg);
		boost::shared_ptr<bounded_open_state> st = *sp;
		delete sp;
		shared_connection c = st->open();
		pthread_mutex_lock(&st->mutex);
		st->result = c;
		st->done = true;
		pthread_cond_signal(&st->cond);
		pthread_mutex_unlock(&st->mutex);
		return NULL;
	}
}

shared_connection cluster::open_bounded(const boost::function<shared_connection()>& open,
		const boost::function<bool()>& stop, uint32_t deadline_ms, uint32_t poll_ms, bool* stopped) {
	if (stopped) {
		*stopped = false;
	}
	boost::shared_ptr<bounded_open_state> st(new bounded_open_state(open));
	pthread_t th;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	boost::shared_ptr<bounded_open_state>* arg = new boost::shared_ptr<bounded_open_state>(st);
	int e = pthread_create(&th, &attr, bounded_open_run, arg);
	pthread_attr_destroy(&attr);
	if (e != 0) {
		delete arg;
		log_err("could not start the connect thread (%s)", strerror(e));
		return shared_connection();
	}
	uint32_t waited = 0;
	pthread_mutex_lock(&st->mutex);
	while (!st->done) {
		if (stop && stop()) {
			if (stopped) {
				*stopped = true;
			}
			break;
		}
		if (waited >= deadline_ms) {
			break;
		}
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_nsec += (long)poll_ms * 1000000L;
		ts.tv_sec += ts.tv_nsec / 1000000000L;
		ts.tv_nsec %= 1000000000L;
		pthread_cond_timedwait(&st->cond, &st->mutex, &ts);
		waited += poll_ms;
	}
	shared_connection c = st->done ? st->result : shared_connection();
	pthread_mutex_unlock(&st->mutex);
	return c;
}

bool cluster::write_first_index_marker(const char* path, time_t now) {
	std::string tmp = std::string(path) + ".tmp";
	FILE* f = fopen(tmp.c_str(), "w");
	if (f == NULL) {
		return false;
	}
	bool ok = fprintf(f, "%lld\n", (long long)now) > 0;
	ok = (fclose(f) == 0) && ok;
	if (!ok || rename(tmp.c_str(), path) < 0) {
		unlink(tmp.c_str());
		return false;
	}
	return true;
}

bool cluster::first_index_marker_fresh(const char* path, time_t now, unsigned max_age_sec) {
	FILE* f = fopen(path, "r");
	if (f == NULL) {
		return false;
	}
	long long t = 0;
	int n = fscanf(f, "%lld", &t);
	fclose(f);
	if (n != 1) {
		return false;
	}
	long long age = (long long)now - t;
	return age < (long long)max_age_sec;
}

void cluster::_first_index_heartbeat() {
	// best effort: a failed write leaves the marker as it was (it ages out)
	write_first_index_marker(first_index_wait_marker, time(NULL));
}

// sleeps in short slices so that a shutdown request ends the backoff at once
void cluster::_sleep_ms(uint32_t ms, const boost::function<bool()>& stop) {
	const uint32_t slice_ms = 200;
	while (ms > 0) {
		if (stop && stop()) {
			return;
		}
		uint32_t d = ms < slice_ms ? ms : slice_ms;
		usleep((useconds_t)d * 1000);
		ms -= d;
	}
}

uint32_t cluster::_jitter_permille() {
	return (uint32_t)(random() % 1001);
}

/**
 *	get node info vector
 */
vector<cluster::node> cluster::get_node() {
	vector<node> v;

	pthread_rwlock_rdlock(&this->_mutex_node_map);
	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		v.push_back(it->second);
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);

	return v;
}

cluster::node cluster::get_node(string node_key) {
	node n;
	n.node_server_name = "";
	n.node_server_port = 0;
	n.node_role = role_proxy;
	n.node_state = state_down;
	n.node_partition = -1;
	n.node_balance = 0;
	n.node_thread_type = 0;

	pthread_rwlock_rdlock(&this->_mutex_node_map);
	if (this->_node_map.count(node_key) > 0) {
		n = this->_node_map[node_key];
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);

	return n;
};

/**
 *	get slave node info vector
 */
vector<cluster::node> cluster::get_slave_node() {
	vector<node> v;

	node n = this->get_node(this->_node_key);
	if (n.node_role != role_master) {
		return v;
	}

	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	vector<partition_node> slave;
	if (this->_node_partition_map.count(n.node_partition) > 0) {
		slave = this->_node_partition_map[n.node_partition].slave;
	} else if (this->_node_partition_prepare_map.count(n.node_partition) > 0) {
		slave = this->_node_partition_prepare_map[n.node_partition].slave;
	} else {
		// something is going wrong
		log_warning("not found node_partition [%d]", n.node_partition);
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);

	for (vector<partition_node>::iterator it = slave.begin(); it != slave.end(); it++) {
		node tmp = this->get_node(it->node_key);
		v.push_back(tmp);
	}

	return v;
}

/**
 *	[index] add new node
 */
int cluster::add_node(string node_server_name, int node_server_port) {
	if (this->_type != type_index) {
		log_err("node add request for non-index server", 0);
		return -1;
	}

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "add node " << node_server_name << ":" << node_server_port;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s:%d", node_server_name.c_str(), node_server_port);
		return -1;
	}

	string node_key = this->to_node_key(node_server_name, node_server_port);
	log_debug("adding new node (server_name=%s, server_port=%d, node_key=%s)", node_server_name.c_str(), node_server_port, node_key.c_str());

	// add node to map
	int thread_type;
	bool replace = false;
	pthread_rwlock_wrlock(&this->_mutex_node_map);
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}
		
		if (this->_node_map.count(node_key) > 0) {
			if (this->_node_map[node_key].node_state == state_down) {
				log_notice("node_key [%s] is already in node map (state is down -> continue processing)", node_key.c_str());
				thread_type = this->_node_map[node_key].node_thread_type;
				replace = true;
			} else {
				log_warning("node_key [%s] is already in node map", node_key.c_str());
				throw -1;
			}
		} else {
			thread_type = this->_thread_type;
			this->_thread_type++;
		}

		if (replace == false) {
			// initial node setup
			node n;
			n.node_server_name = node_server_name;
			n.node_server_port = node_server_port;
			n.node_role = role_proxy;
			n.node_state = state_active;
			n.node_partition = -1;
			n.node_balance = 0;
			n.node_thread_type = thread_type;
			this->_node_map[node_key] = n;
			log_debug("node is [%s] added to node map (state=%d, thread_type=%d)", node_key.c_str(), n.node_state, n.node_thread_type, replace);
		} else {
			log_debug("node is already in node map (perhaps node is restarting) (state=%d, thread_type=%d)", this->_node_map[node_key].node_state, this->_node_map[node_key].node_thread_type);
		}

		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// create monitoring thread
	if (replace == false) {
		shared_thread t = this->_other_thread_pool->get(thread_type);
		handler_monitor* h = new handler_monitor(t, this, node_server_name, node_server_port);
		h->set_monitor_threshold(this->_monitor_threshold);
		h->set_monitor_interval(this->_monitor_interval);
		h->set_monitor_read_timeout(this->_monitor_read_timeout);
		t->trigger(h);
	}

	// notify other nodes - add node
	shared_queue_node_sync q(new queue_node_sync(this));
	vector<string> dummy;
	this->_broadcast(q, false, dummy);
	
	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] node down event handler
 */
int cluster::down_node(string node_server_name, int node_server_port, bool shutdown_mode) {
	string node_key = this->to_node_key(node_server_name, node_server_port);
	string exclude_node_key;

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "down node " << node_key << " shutdown_mode=" << shutdown_mode;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s", node_key.c_str());
		return -1;
	}

	if (shutdown_mode) {
		exclude_node_key = node_key; // skip broadcasting to a terminated node.
	} else {
		log_notice("handling node down event [node_key=%s]", node_key.c_str());
		exclude_node_key = "";
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	vector<string> prior_node_key;
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}

		if (this->_node_map.count(node_key) == 0) {
			log_warning("no such node (node_key=%s)", node_key.c_str());
			throw -1;
		}
		if (this->_node_map[node_key].node_state == state_down) {
			log_notice("node is already down (node_key=%s)", node_key.c_str());
			throw 0;
		}

		node& n = this->_node_map[node_key];
		bool preserve = false;
		if (n.node_role == role_master) {
			if (n.node_state == state_active) {
				log_err("master node down -> finding an active slave and shift its role to master", 0);
				if (shutdown_mode) {
					log_err("master node[%s] maybe send shutdown op", node_key.c_str());
					exclude_node_key = "";	// try to send down message, and shift role master -> proxy.
				}
				if (this->_node_partition_map[n.node_partition].slave.size() == 0) {
					log_err("no slave for this partition (partition=%d) -> all requests for this partition will fail!", n.node_partition);
					preserve = true;		// leave role as master to keep partition count (*important*)
				} else {
					string failover_node_key = "";
					int balance = 0;
					int prev_balance = 0;
					for (vector<partition_node>::iterator it = this->_node_partition_map[n.node_partition].slave.begin(); it != this->_node_partition_map[n.node_partition].slave.end(); it++) {
						if (this->_node_map[it->node_key].node_state == state_active) {
							if (failover_node_key.empty() || it->node_balance > prev_balance) {	// first slave(balance == 0) or balance is largest.
								failover_node_key = it->node_key;
								prev_balance = it->node_balance;
							}
						}
						balance += it->node_balance;
					}

					if (failover_node_key.empty()) {
						log_err("no active slave :( -> all requests for this partition will fail!", 0);
						preserve = true;		// leave role as master to keep partition count (*important*)
					} else {
						// shift target slave role to master
						this->_node_map[failover_node_key].node_role = role_master;
						if (balance == 0) {
							this->_node_map[failover_node_key].node_balance++;
						}
						log_notice("found new master node (node_key=%s, partition=%d, balance=%d)", failover_node_key.c_str(), n.node_partition, this->_node_map[failover_node_key].node_balance);
						prior_node_key.push_back(failover_node_key);
					}
				}
			} else if (n.node_state == state_prepare || n.node_state == state_ready) {
				log_err("master node (prepare|ready) down -> clearing all preparing nodes in this partition (partition=%d)", n.node_partition);

				for (vector<partition_node>::iterator it = this->_node_partition_prepare_map[n.node_partition].slave.begin(); it != this->_node_partition_prepare_map[n.node_partition].slave.end(); it++) {
					log_debug("  -> node_key: %s", it->node_key.c_str());
					this->_node_map[it->node_key].node_role = role_proxy;
					this->_node_map[it->node_key].node_state = state_active;
					this->_node_map[it->node_key].node_balance = 0;
					this->_node_map[it->node_key].node_partition = -1;
				}
			}
		}

		log_notice("setting node state to down (and clearing role, etc)", 0);
		n.node_state = state_down;
		if (preserve == false) {
			n.node_role = role_proxy;
			n.node_partition = -1;
			n.node_balance = 0;
		}

		this->_reconstruct_node_partition(false);
		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// notify - down node
	shared_queue_node_sync q(new queue_node_sync(this));
	this->_broadcast(q, false, prior_node_key, exclude_node_key);

	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] node shutdown event handler
 */
int cluster::shutdown_node(string node_server_name, int node_server_port) {
	string node_key = this->to_node_key(node_server_name, node_server_port);
	log_notice("node shutdown event [node_key=%s]", node_key.c_str());
	return this->down_node(node_server_name, node_server_port, true);
}

/**
 *	[index] node ready event handler
 */
int cluster::ready_node(string node_server_name, int node_server_port) {
	string node_key = this->to_node_key(node_server_name, node_server_port);

	log_notice("handling node ready event [node_key=%s]", node_key.c_str());

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "ready node " << node_key;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s:%d", node_server_name.c_str(), node_server_port);
		return -1;
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}
		
		if (this->_node_map.count(node_key) == 0) {
			log_warning("no such node (node_key=%s)", node_key.c_str());
			throw -1;
		}
		node& n = this->_node_map[node_key];
		if (n.node_state != state_prepare) {
			log_notice("node state is not prepare (node_key=%s, node_state=%s)", node_key.c_str(), cluster::state_cast(n.node_state).c_str());
			throw -1;
		}

		this->_node_map[node_key].node_state = state_ready;

		this->_reconstruct_node_partition(false);
		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// notify - ready node
	shared_queue_node_sync q(new queue_node_sync(this));
	vector<string> dummy;
	this->_broadcast(q, false, dummy);

	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] node up event handler
 */
int cluster::up_node(string node_server_name, int node_server_port) {
	string node_key = this->to_node_key(node_server_name, node_server_port);

	log_notice("handling node up event [node_key=%s]", node_key.c_str());

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "up node " << node_key;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s:%d", node_server_name.c_str(), node_server_port);
		return -1;
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	vector<string> prior_node_key;
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}

		if (this->_node_map.count(node_key) == 0) {
			log_warning("no such node (node_key=%s)", node_key.c_str());
			throw -1;
		}
		node& n = this->_node_map[node_key];
		if (n.node_state == state_active) {
			log_notice("node is already active (node_key=%s, node_state=%s)", node_key.c_str(), cluster::state_cast(n.node_state).c_str());
			throw 0;
		} else if (n.node_role != role_slave && n.node_state == state_prepare) {
			log_notice("node is not ready to be active (current state=prepare), skip this operation (node_key=%s, node_state=%s)", node_key.c_str(), cluster::state_cast(n.node_state).c_str());
			throw -1;
		}

		if (n.node_state == state_ready || (n.node_role == role_slave && n.node_state == state_prepare)) {
			// just shift state to active
			if (n.node_state == state_ready && n.node_role == role_master) {
				// when new master shifts from ready to active, we need to activate new master prior to other nodes (to avoid dead lock between nodes)
				prior_node_key.push_back(node_key);
				for (vector<partition_node>::iterator it = this->_node_partition_prepare_map[n.node_partition].slave.begin(); it != this->_node_partition_prepare_map[n.node_partition].slave.end(); it++) {
					prior_node_key.push_back(it->node_key);
				}
			}
		} else {
			if (n.node_role == role_master) {
				for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
					if (it->first == node_key) {
						continue;
					}
					if (it->second.node_partition == n.node_partition && it->second.node_state != state_down) {
						log_warning("preserved master node is up, but already have another master -> role is set to proxy (node_key=%s, node_partition=%d, node_state=%s)", it->first.c_str(), it->second.node_partition, cluster::state_cast(it->second.node_state).c_str());
						n.node_role = role_proxy;
						n.node_partition = -1;
						n.node_balance = 0;
					}
				}
			} else {
				log_notice("node role is set to proxy for safety...", 0);
				n.node_role = role_proxy;
				n.node_partition = -1;
			}
		}
		this->_node_map[node_key].node_state = state_active;

		this->_reconstruct_node_partition(false);
		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// notify - up node
	shared_queue_node_sync q(new queue_node_sync(this));
	this->_broadcast(q, false, prior_node_key);

	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] remove node from map
 *
 *	removing node is only available when node is down and not preserved
 */
int cluster::remove_node(string node_server_name, int node_server_port) {
	string node_key = this->to_node_key(node_server_name, node_server_port);

	log_notice("removing node [node_key=%s]", node_key.c_str());

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "remove node " << node_key;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s:%d", node_server_name.c_str(), node_server_port);
		return -1;
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}

		if (this->_node_map.count(node_key) == 0) {
			log_warning("no such node (node_key=%s)", node_key.c_str());
			throw -1;
		}

		node& n = this->_node_map[node_key];

		// see if node is really down and removable
		if (n.node_state != state_down) {
			log_warning("cannot remove active or preparing node (node_key=%s, node_stae=%s, node_role=%s)", node_key.c_str(), cluster::state_cast(n.node_state).c_str(), cluster::role_cast(n.node_role).c_str());
			throw -1;
		}
		bool need_preserving = true;
		if (n.node_role == role_master) {
			for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
				if (it->first == node_key) {
					continue;
				}
				if (it->second.node_partition == n.node_partition && it->second.node_state != state_down) {
					need_preserving = false;
					break;
				}
			}
			if (need_preserving) {
				log_warning("cannot remove preserved node (node_key=%s, node_stae=%s, node_role=%s)", node_key.c_str(), cluster::state_cast(n.node_state).c_str(), cluster::role_cast(n.node_role).c_str());
				throw -1;
			}
		}

		// remove a node
		thread_pool::local_map m = this->_other_thread_pool->get_active(n.node_thread_type);
		for (thread_pool::local_map::iterator it = m.begin(); it != m.end(); it++) {
			log_notice("killing monitoring thread(s)... (node_thread_type=%d, thread_id=%d)", n.node_thread_type, it->second->get_id());
			it->second->set_state("killed");
			it->second->shutdown(true, false);
		}
		this->_node_map.erase(node_key);

		this->_reconstruct_node_partition(false);
		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}

	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// notify - remove node
	shared_queue_node_sync q(new queue_node_sync(this));
	vector<string> dummy;
	this->_broadcast(q, false, dummy);

	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] set node role
 *
 *	node_partition is (currently) only available in case of [role=proxy, state=active] -> [role=master|slave]
 *	
 *	@todo	too long, too complicated -> refactoring
 */
int cluster::set_node_role(string node_server_name, int node_server_port, role node_role, int node_balance, int node_partition) {
	string node_key = this->to_node_key(node_server_name, node_server_port);

	log_notice("set node role (node_key=%s, node_role=%d, node_balance=%d, node_partition=%d)", node_key.c_str(), node_role, node_balance, node_partition);

	coordinator::shared_operation operation;
	ostringstream msg;
	msg << "set node role " << node_key << " " << node_role << " " << node_balance << " " << node_partition;
	if (this->_coordinator->begin_operation(operation, msg.str()) < 0) {
		log_err("failed to begin operation for %s:%d", node_server_name.c_str(), node_server_port);
		return -1;
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	try {
		if (this->_load() < 0) {
			log_warning("failed to load nodemap", 0);
			throw -1;
		}

		if (this->_node_map.count(node_key) == 0) {
			log_warning("no such node (node_key=%s)", node_key.c_str());
			throw -1;
		}

		node& n = this->_node_map[node_key];

		// state=down -> nothing to do
		if (n.node_state == state_down) {
			log_notice("failed to set node role [role=*, state=down] -> [role=*] not allowed", 0);
			throw -1;
		}

		// state=prepare|ready
		if (n.node_state == state_prepare || n.node_state == state_ready) {
			// current role=master
			if (n.node_role == role_master) {
				if (node_role == role_master) {
					if (this->_check_node_balance(node_key, node_balance) < 0) {
						throw -1;
					}
					n.node_balance = node_balance;
					log_notice("setting node balance [node_key=%s, node_balance=%d -> %d]", node_key.c_str(), n.node_balance, node_balance);
				} else if (node_role == role_slave) {
					log_notice("failed to set node role [role=master, state=prepare|ready] -> [role=slave] not allowed", 0);
					throw -1;
				} else if (node_role == role_proxy) {
					log_notice("clearing all slave nodes (partition=%d)", n.node_partition);
					for (vector<partition_node>::iterator it = this->_node_partition_prepare_map[n.node_partition].slave.begin(); it != this->_node_partition_prepare_map[n.node_partition].slave.end(); it++) {
						log_notice("  -> node_key: %s", it->node_key.c_str());
						this->_node_map[it->node_key].node_role = role_proxy;
						this->_node_map[it->node_key].node_state = state_active;
						this->_node_map[it->node_key].node_balance = 0;
						this->_node_map[it->node_key].node_partition = -1;
					}
					n.node_role = node_role;
					n.node_state = state_active;
					n.node_balance = 0;
					n.node_partition = -1;
					log_notice("setting node role [role=master, state=prepare] -> [role=proxy, state=active]", 0);
				}
			// role=slave
			} else if (n.node_role == role_slave) {
				if (node_role == role_master) {
					log_notice("failed to set node role [role=slave, state=prepare] -> [role=master] not allowed", 0);
					throw -1;
				} else if (node_role == role_slave) {
					bool preparing = false;
					if (this->_check_node_partition(n.node_partition, preparing) < 0) {
						throw -1;
					}
					if (preparing == false) {
						log_notice("updating node_balance is allowed only when master is also preparing (otherwise, it should always be 0)", 0);
						throw -1;
					}
					if (this->_check_node_balance(node_key, node_balance) < 0) {
						throw -1;
					}
					n.node_balance = node_balance;
					log_notice("setting node balance [node_key=%s, node_balance=%d -> %d]", node_key.c_str(), n.node_balance, node_balance);
				} else if (node_role == role_proxy) {
					// we do not have to check node balance here (<- state=prepare|ready)
					n.node_role = node_role;
					n.node_state = state_active;
					n.node_balance = 0;
					n.node_partition = -1;
					log_notice("setting node role [role=slave, state=prepare] -> [role=proxy, state=active]", 0);
				}
			} else if (n.node_role == role_proxy) {
				n.node_state = state_active;
				log_notice("setting node role [role=proxy, state=prepare|ready] -> something inconsistent -> shift state to active", 0);
			}
		}

		// state=active
		if (n.node_state == state_active) {
			// role=master
			if (n.node_role == role_master) {
				if (node_role == role_master) {
					if (this->_check_node_balance(node_key, node_balance) < 0) {
						throw -1;
					}
					n.node_balance = node_balance;
					log_notice("setting node balance [node_key=%s, node_balance=%d -> %d]", node_key.c_str(), n.node_balance, node_balance);
				} else {
					log_notice("failed to set node role [role=master, state=active] -> [role=slave|proxy] not allowed", 0);
					throw -1;
				}
			// role=slave
			} else if (n.node_role == role_slave) {
				if (node_role == role_master) {
					log_notice("failed to set node role [role=slave, state=active] -> [role=master] not allowed", 0);
					throw -1;
				} else if (node_role == role_slave) {
					if (this->_check_node_balance(node_key, node_balance) < 0) {
						throw -1;
					}
					n.node_balance = node_balance;
					log_notice("setting node balance [node_key=%s, node_balance=%d -> %d]", node_key.c_str(), n.node_balance, node_balance);
				} else if (node_role == role_proxy) {
					if (this->_check_node_balance(node_key, 0) < 0) {
						throw -1;
					}
					n.node_role = node_role;
					n.node_state = state_active;
					n.node_balance = 0;
					n.node_partition = -1;
					log_notice("setting node role [role=slave, state=active] -> [role=proxy, state=active]", 0);
				}
			// role=proxy
			} else if (n.node_role == role_proxy) {
				if (node_role == role_master) {
					// only new (next) partition is allowed
					bool preparing = false;
					if (this->_check_node_partition_for_new(node_partition, preparing) < 0) {
						throw -1;
					}
					if (node_balance <= 0) {
						log_notice("node_balance should be positive when adding new master node (node_balance=%d)", node_balance);
						throw -1;
					}
					n.node_role = node_role;
					// first partition (== 0) can start as active
					n.node_state = preparing ? (node_partition == 0 ? state_active : state_prepare) : state_active;
					n.node_balance = node_balance;
					n.node_partition = node_partition;
					log_notice("setting node role [role=proxy, state=active] -> [role=master, state=%s]", cluster::state_cast(n.node_state).c_str());
				} else if (node_role == role_slave) {
					bool preparing = false;
					if (this->_check_node_partition(node_partition, preparing) < 0) {
						throw -1;
					}
					if (preparing && node_balance < 0) {
						log_info("node_balance is set to 0 (given node_balance=%d)", node_balance);
						node_balance = 0;
					}
					n.node_role = node_role;
					n.node_state = state_prepare;
					n.node_balance = preparing ? node_balance : 0;
					n.node_partition = node_partition;
					log_notice("setting node role [role=proxy, state=active] -> [role=slave, state=prepare]", 0);
				} else if (node_role == role_proxy) {
					// nothing to do
				}
			}
		}

		this->_reconstruct_node_partition(false);
		if (this->_save() < 0) {
			log_err("failed to save nodemap and skip broadcasting", 0);
			throw -1;
		}
	} catch (int e) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		this->_coordinator->end_operation(operation);
		return e;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	// notify - set node role
	shared_queue_node_sync q(new queue_node_sync(this));
	vector<string> dummy;
	this->_broadcast(q, false, dummy);

	this->_coordinator->end_operation(operation);
	return 0;
}

/**
 *	[index] set node state
 */
int cluster::set_node_state(string node_server_name, int node_server_port, state node_state) {
	string node_key = this->to_node_key(node_server_name, node_server_port);

	log_notice("set node state (node_key=%s, node_state=%d)", node_key.c_str(), node_state);
	if (node_state == state_prepare) {
		log_warning("currently (force) state shift to prepare is not yet supported", 0);
		return -1;
	}

	if (node_state == state_down) {
		return this->down_node(node_server_name, node_server_port);
	} else if (node_state == state_active) {
		return this->up_node(node_server_name, node_server_port);
	} else if (node_state == state_ready) {
		return this->ready_node(node_server_name, node_server_port);
	}

	return 0;
}

/*
 * [index] request node down
 */
int cluster::request_down_node(string node_server_name, int node_server_port) {
	shared_queue_node_state q(new queue_node_state(node_server_name, node_server_port, queue_node_state::state_operation_down));
	return this->_enqueue(q, thread_pool::thread_type_controller, false);
}

/*
 * [index] request node up
 */
int cluster::request_up_node(string node_server_name, int node_server_port) {
	shared_queue_node_state q(new queue_node_state(node_server_name, node_server_port, queue_node_state::state_operation_up));
	return this->_enqueue(q, thread_pool::thread_type_controller, false);
}

/**
 *	reconstruct all node map
 */
int cluster::reconstruct_node(vector<node> v, uint64_t node_map_version) {
	// waits for the writes in their write section (applied, forwards not yet
	// queued) and keeps new ones out while the map is swapped
	pthread_rwlock_wrlock(&this->_mutex_write_section);
	int r = this->_reconstruct_node(v, node_map_version);
	pthread_rwlock_unlock(&this->_mutex_write_section);
	// W: writes waiting for a master look at the new map
	pthread_mutex_lock(&this->_mutex_map_generation);
	this->_map_generation++;
	pthread_cond_broadcast(&this->_cond_map_generation);
	pthread_mutex_unlock(&this->_mutex_map_generation);
	return r;
}

uint64_t cluster::get_map_generation() {
	pthread_mutex_lock(&this->_mutex_map_generation);
	const uint64_t g = this->_map_generation;
	pthread_mutex_unlock(&this->_mutex_map_generation);
	return g;
}

namespace {
	uint64_t monotonic_ms() {
		struct timespec ts;
		clock_gettime(CLOCK_MONOTONIC, &ts);
		return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
	}
}

/**
 *	a read that has no master to go to: wait (once per read, up to
 *	_master_wait_ms in all) for the next map; true = decide the read again
 */
bool cluster::_read_wait_for_master(uint64_t generation, bool& waiting, uint64_t deadline, bool& expired, int n, const string& key) {
	if (this->_master_wait_ms <= 0 || deadline == 0) {
		return false;
	}
	const uint64_t now = monotonic_ms();
	if (!waiting) {
		waiting = true;
		stats_object->increment_reads_waited_for_master();
	}
	if (now >= deadline || !this->wait_map_change(generation, deadline)) {
		expired = true;
		log_warning("read: no master for partition %d within %d msec of arrival (key=%s) -> error", n, this->_master_wait_ms, key.c_str());
		return false;
	}
	return true;
}

uint64_t cluster::request_deadline(const op* o) const {
	// W from arrival minus the reserve R of the terminal error (connection::
	// reply_reserve_for; none when W <= R), so the error fits inside W
	return this->_master_wait_ms > 0 ? o->arrival_ms() + (uint64_t)(this->_master_wait_ms - connection::reply_reserve_for(this->_master_wait_ms)) : 0;
}

bool cluster::wait_map_change(uint64_t seen, uint64_t deadline_ms) {
	struct timespec ts;
	ts.tv_sec = deadline_ms / 1000;
	ts.tv_nsec = (deadline_ms % 1000) * 1000000;
	pthread_mutex_lock(&this->_mutex_map_generation);
	while (this->_map_generation == seen && monotonic_ms() < deadline_ms) {
		pthread_cond_timedwait(&this->_cond_map_generation, &this->_mutex_map_generation, &ts);
	}
	const bool moved = this->_map_generation != seen;
	pthread_mutex_unlock(&this->_mutex_map_generation);
	return moved;
}

namespace {
	// the write-section depth of THIS thread, per cluster instance: a nested
	// entry into the same cluster's section does not lock again; an entry
	// into another instance's section takes that instance's lock (review of
	// 8d64aaf: one shared counter let a nested call on a second instance skip
	// its lock). A thread is inside the sections of at most a few instances.
	const int write_section_slots = 8;
	__thread const void* write_section_owner[write_section_slots];
	__thread int write_section_depth[write_section_slots];
	// entries taken without a slot (more instances than slots); released by
	// the matching leave that finds no slot
	__thread int write_section_overflow = 0;

	int write_section_slot(const void* c, bool create) {
		int free_slot = -1;
		for (int i = 0; i < write_section_slots; i++) {
			if (write_section_depth[i] > 0 && write_section_owner[i] == c) {
				return i;
			}
			if (free_slot < 0 && write_section_depth[i] == 0) {
				free_slot = i;
			}
		}
		if (!create) {
			return -1;
		}
		if (free_slot >= 0) {
			write_section_owner[free_slot] = c;
		}
		return free_slot;
	}
}

void cluster::write_section_enter() {
	int i = write_section_slot(this, true);
	if (i < 0) {
		// more instances at once than slots: take the lock without counting
		// (fail safe: the swap still waits; a nested entry would deadlock, so
		// this is logged as an error to be noticed)
		log_err("write section: more than %d cluster instances entered by one thread", write_section_slots);
		write_section_overflow++;
		pthread_rwlock_rdlock(&this->_mutex_write_section);
		return;
	}
	if (write_section_depth[i]++ == 0) {
		pthread_rwlock_rdlock(&this->_mutex_write_section);
	}
}

namespace {
	// a shared take of the lock waiting at most left_ms; 0 = taken
	int write_section_timed_rdlock(pthread_rwlock_t* l, uint64_t left_ms) {
		struct timespec ts;
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 30))
		clock_gettime(CLOCK_MONOTONIC, &ts);
#else
		clock_gettime(CLOCK_REALTIME, &ts);
#endif
		ts.tv_sec += left_ms / 1000;
		ts.tv_nsec += (left_ms % 1000) * 1000000L;
		if (ts.tv_nsec >= 1000000000L) {
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 30))
		return pthread_rwlock_clockrdlock(l, CLOCK_MONOTONIC, &ts);
#else
		return pthread_rwlock_timedrdlock(l, &ts);
#endif
	}
}

bool cluster::write_section_enter_until(uint64_t deadline_ms) {
	if (deadline_ms == 0) {
		this->write_section_enter();
		return true;
	}
	const uint64_t now = monotonic_ms();
	const uint64_t left_ms = deadline_ms > now ? deadline_ms - now : 0;
	int i = write_section_slot(this, true);
	if (i < 0) {
		// no slot to count in (more instances at once than slots): the take is
		// still bounded by the deadline, never the untimed one. It is counted
		// as an overflow entry, released by the matching leave that finds no slot.
		log_err("write section: more than %d cluster instances entered by one thread", write_section_slots);
		if (write_section_timed_rdlock(&this->_mutex_write_section, left_ms) != 0) {
			return false;
		}
		write_section_overflow++;
		return true;
	}
	if (write_section_depth[i] > 0) {
		// nested in this thread: never waits
		write_section_depth[i]++;
		return true;
	}
	if (write_section_timed_rdlock(&this->_mutex_write_section, left_ms) != 0) {
		write_section_owner[i] = NULL;
		return false;
	}
	write_section_depth[i] = 1;
	return true;
}

bool cluster::write_section_try_enter() {
	int i = write_section_slot(this, true);
	if (i < 0) {
		return false;
	}
	if (write_section_depth[i] > 0) {
		write_section_depth[i]++;
		return true;
	}
	if (pthread_rwlock_tryrdlock(&this->_mutex_write_section) != 0) {
		write_section_owner[i] = NULL;
		return false;
	}
	write_section_depth[i] = 1;
	return true;
}

void cluster::write_section_leave() {
	int i = write_section_slot(this, false);
	if (i >= 0) {
		if (--write_section_depth[i] == 0) {
			write_section_owner[i] = NULL;
			pthread_rwlock_unlock(&this->_mutex_write_section);
		}
	} else if (write_section_overflow > 0) {
		write_section_overflow--;
		pthread_rwlock_unlock(&this->_mutex_write_section);
	}
}

int cluster::_reconstruct_node(vector<node> v, uint64_t node_map_version) {
	stack<node_shift_state> shift_state_stack;
	stack<node_shift_role> shift_role_stack;
	this->_applying_map_version = node_map_version;

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);

	if (this->get_node_map_version() > 0 && this->get_node_map_version() > node_map_version) {
		log_notice("ignored: the current node_map_version (%llu) is newer than (%llu)", this->get_node_map_version(), node_map_version);
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
		return -1;
	}

	log_notice("reconstructing node map... (%d entries)", v.size());

	node_map nm;

	for (vector<node>::iterator it = v.begin(); it != v.end(); it++) {
		string node_key = this->to_node_key(it->node_server_name, it->node_server_port);
		log_debug("node_key: %s%s", node_key.c_str(), node_key == this->_node_key ? " (myself)" : "");

		if (this->_type == type_node) {
			if (this->_node_map.count(node_key) == 0) {
				// in this case, logically we do not have to handle anything
				// - myself -> should be role=proxy
				// - others -> this node does not have to care about anything
				log_debug("-> new node", 0);
				if (node_key == this->_node_key && it->node_role != role_proxy) {
					// The very first map we receive can already assign us a
					// role: the index re-registers a restarted node onto its
					// old partition (slave/prepare) instead of demoting it to
					// proxy. No later role DIFF will ever arrive, so without
					// a synthesized boot transition the node sits in prepare
					// forever and never reconstructs. The shift cannot run
					// HERE: startup_node executes before flared wires the
					// storage into the cluster, and handler_reconstruction
					// with a null storage takes the process down. Record it;
					// flared calls run_boot_shift() right after set_storage.
					log_notice("boot map already assigns my role (role=%s, partition=%d) — deferring role shift until storage is attached", cluster::role_cast(it->node_role).c_str(), it->node_partition);
					this->_boot_shift_pending = true;
				}
			} else {
				log_debug("-> existing node", 0);
				if (it->node_state != this->_node_map[node_key].node_state) {
					if (node_key == this->_node_key
							&& it->node_state == state_prepare
							&& this->_node_map[node_key].node_state == state_active
							&& it->node_role == this->_node_map[node_key].node_role
							&& it->node_partition == this->_node_map[node_key].node_partition) {
						// The index believes we are still syncing, but we
						// completed reconstruction and ARE active with the
						// same role/partition. This happens when the
						// activation landed on an operator leader that died
						// before persisting it (leader handover lost-update,
						// observed live). Regressing to prepare would strand
						// the node: no role diff ever arrives, so nothing
						// would re-trigger reconstruction or activation.
						// Keep active locally and re-announce it (after the
						// locks are released).
						log_notice("index map says prepare but local state is active (role/partition unchanged) — keeping active and re-announcing activation", 0);
						it->node_state = state_active;
						this->_reannounce_active = true;
					} else if (node_key == this->_node_key
							&& it->node_state == state_active
							&& this->_node_map[node_key].node_state == state_prepare
							&& !this->_activation_pending
							&& stats_object != NULL
							&& stats_object->get_reconstruction_current_state() == "running") {
						// This node is still building its copy and its own
						// activation was never acknowledged: a map that says
						// active is a stale view of this node (e.g. from before
						// a restart, CI 37572870090), not the echo of an
						// activation. Becoming active here would also make the
						// re-announce above report a copy that is not complete.
						// Stay prepare; the activation decides.
						log_warning("index map says active but this node's reconstruction is still running and its activation was not acknowledged — staying prepare (the map is a stale view of this node)", 0);
						it->node_state = state_prepare;
					} else {
						node_shift_state tmp = { node_key, this->_node_map[node_key].node_state, it->node_state};
						shift_state_stack.push(tmp);
					}
				}
				if (it->node_role != this->_node_map[node_key].node_role || it->node_partition != this->_node_map[node_key].node_partition) {
					node_shift_role tmp = {node_key, this->_node_map[node_key].node_role, this->_node_map[node_key].node_partition, it->node_role, it->node_partition};
					shift_role_stack.push(tmp);
				}

				if (it->node_balance != this->_node_map[node_key].node_balance) {
					log_notice("update: node_balance (%d -> %d)", this->_node_map[node_key].node_balance, it->node_balance);
				}
				if (it->node_thread_type != this->_node_map[node_key].node_thread_type) {
					// this should not happen
					log_err("update: node_thread_type (%d -> %d)", this->_node_map[node_key].node_thread_type, it->node_thread_type);
				}
				this->_node_map.erase(node_key);
			}
		}
		nm[node_key] = *it;
	}

	// check out removed nodes
	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		log_notice("detecting removed node [node_key=%s]", it->first.c_str());

		// do something?
	}

	this->_node_map = nm;

	this->_reconstruct_node_partition(false);

	while (shift_state_stack.size() > 0) {
		node_shift_state tmp = shift_state_stack.top();
		this->_shift_node_state(tmp.node_key, tmp.old_state, tmp.new_state);
		shift_state_stack.pop();
	}

	while (shift_role_stack.size() > 0) {
		node_shift_role tmp = shift_role_stack.top();
		this->_shift_node_role(tmp.node_key, tmp.old_role, tmp.old_partition, tmp.new_role, tmp.new_partition);
		shift_role_stack.pop();
	}

	// CONTINUOUS REPLICATION (SAF-10c): the maps are final for this
	// broadcast, so decide whether this node should be following, and whom.
	this->_reconcile_wal_follower_locked();

	// retry a deferred/failed boot role shift now that this broadcast may
	// have brought the missing reconstruction source (storage NULL = still
	// inside startup_node; flared runs the first attempt via run_boot_shift
	// right after set_storage).
	if (this->_boot_shift_pending && this->_storage != NULL) {
		this->_run_boot_shift_locked();
	}

	// Anti-entropy v2: our activation was ACKNOWLEDGED, yet accepted maps
	// keep saying we are prepare. That means the ack landed on an index
	// leader that died before persisting it (observed live): the activation
	// RETRY cannot fire (the op succeeded) and the v1 re-announce above
	// cannot fire either (local state only becomes active via the map echo
	// that never came). Keep re-announcing on every accepted map until one
	// shows us out of prepare.
	{
		node_map::iterator me = this->_node_map.find(this->_node_key);
		if (me != this->_node_map.end() && me->second.node_role != role_proxy) {
			if (me->second.node_state == state_prepare) {
				if (this->_activation_pending) {
					log_notice("activation was acknowledged but the map still says prepare — re-announcing (anti-entropy)", 0);
					this->_reannounce_active = true;
				}
			} else {
				this->_activation_pending = false;
			}
		}
	}

	this->_set_node_map_version(node_map_version);

	// R3: under the same write locks that installed the map — a read decided
	// under this map can never see the previous source's eligibility.
	this->_check_read_source_locked(node_map_version);

	// restore provenance: an ACTIVE slave records the map's binding (a live
	// copy is re-bound to where the map puts it). A RESTORED copy of another
	// partition is logged (its reads stay gated by R3; it is not a master).
	{
		node_map::iterator me = this->_node_map.find(this->_node_key);
		if (me != this->_node_map.end() && me->second.node_role == role_slave
				&& me->second.node_state == state_active && me->second.node_partition >= 0 && this->_storage != NULL) {
			string why;
			const string want = this->_partition_binding_for(me->second.node_partition);
			if (this->_storage->check_partition_binding(want, false, why) != 0) {
				log_err("CRITICAL: this Active slave's copy does not match the map's partition binding: %s", why.c_str());
			}
		}
	}

	// History continuation: a prepared replica commits once the map names
	// the prepared successor as its partition's master (the operator sends
	// this map to the prepared replicas BEFORE the successor), and drops the
	// pending history when the map names another master (rollback).
	{
		node_map::iterator me = this->_node_map.find(this->_node_key);
		if (me != this->_node_map.end() && me->second.node_partition >= 0 && me->second.node_role != role_master
				&& this->_storage != NULL) {
			string master_key;
			for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
				if (it->second.node_role == role_master && it->second.node_partition == me->second.node_partition
						&& it->second.node_state == state_active) {
					master_key = it->first;
				}
			}
			const int hc = this->_storage->history_on_map(me->second.node_partition, master_key, this->_node_key, node_map_version);
			if (hc == 1) {
				// Committed as a replica: the follower started from the
				// previous history (the old master's, or one already
				// pointed at the new master from the old position) is
				// stopped; the reconcile below starts one from the
				// committed epoch and cursor.
				this->stop_wal_follower();
#ifdef HAVE_LIBROCKSDB
				// The read-source binding moves to the committed history
				// under the same map write locks, before any validator
				// decision (its apply takes them in read mode and is
				// generation-checked) can compare the new epoch with the
				// old binding.
				if (storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_storage)) {
					this->continue_read_source_locked(master_key, rdb->get_master_id(), rdb->get_source_epoch());
				}
#endif
			}
			// a pending history held the followers where they were (see
			// _reconcile_wal_follower_locked); it is decided now
			this->_reconcile_wal_follower_locked();
		}
	}

	// One line per accepted map: when this process took which master, so a
	// decision (activation, read) can be placed before or after a switch.
	{
		ostringstream masters;
		for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
			if (it->second.node_role == role_master) {
				masters << " " << it->second.node_partition << "=" << it->first << "/" << state_cast(it->second.node_state);
			}
		}
		node_map::iterator me = this->_node_map.find(this->_node_key);
		log_notice("node map accepted (version %llu, %d entries); own role=%s state=%s balance=%d partition=%d; masters:%s",
			(unsigned long long)node_map_version, (int)this->_node_map.size(),
			me != this->_node_map.end() ? role_cast(me->second.node_role).c_str() : "absent",
			me != this->_node_map.end() ? state_cast(me->second.node_state).c_str() : "absent",
			me != this->_node_map.end() ? me->second.node_balance : -1,
			me != this->_node_map.end() ? me->second.node_partition : -1,
			masters.str().c_str());
	}

	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	if (this->_reannounce_active) {
		this->_reannounce_active = false;
		// network IO — deliberately outside the map locks
		this->activate_node(true);
	}

	return 0;
}

/**
 *	[node] run the role shift synthesized at boot.
 *	reconstruct_node cannot run it inline: startup_node executes before
 *	flared attaches the storage to the cluster, and handler_reconstruction
 *	with a null storage takes the process down. flared calls this right
 *	after set_storage(). Reads the CURRENT map (not a recorded snapshot) so
 *	a broadcast landing in between cannot make the shift stale.
 */
int cluster::run_boot_shift() {
	if (!this->_boot_shift_pending) {
		return 0;
	}

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	int result = this->_run_boot_shift_locked();
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);

	return result;
}

/**
 *	core of run_boot_shift; caller must hold _mutex_node_map and
 *	_mutex_node_partition_map (write).
 *
 *	The pending flag is only cleared on SUCCESS: a node that reboots right
 *	after its partition lost the master (rolling restart of a master) sees
 *	no reconstruction source for a few seconds — the index promotes a new
 *	master on its next reconcile tick. _shift_node_role returns -1 in that
 *	window; keeping the flag set makes reconstruct_node retry on every
 *	subsequent node map broadcast until a source exists. Without the retry
 *	the node sits in prepare forever (observed live: rolled ex-master
 *	rebooted 4s before the slave promotion landed).
 */
int cluster::_run_boot_shift_locked() {
	role r = role_proxy;
	int p = -1;
	node_map::iterator me = this->_node_map.find(this->_node_key);
	if (me != this->_node_map.end()) {
		r = me->second.node_role;
		p = me->second.node_partition;
	}
	if (r == role_proxy) {
		// role was withdrawn in the meantime: nothing to synthesize
		this->_boot_shift_pending = false;
		return 0;
	}
	if (this->_shift_node_role(this->_node_key, role_proxy, -1, r, p) == 0) {
		this->_boot_shift_pending = false;
		return 0;
	}
	log_notice("boot role shift could not run yet (no reconstruction source for partition %d?) — retrying on the next node map broadcast", p);
	return -1;
}

/**
 *	[index] set node server monitoring threshold
 */
int cluster::set_monitor_threshold(int monitor_threshold) {
	this->_monitor_threshold = monitor_threshold;

	// notify current threads
	shared_queue_update_monitor_option q(new queue_update_monitor_option(this->_monitor_threshold, this->_monitor_interval, this->_monitor_read_timeout));
	vector<string> dummy;
	this->_broadcast(q, true, dummy);

	return 0;
}

/**
 *	[index] set node server monitoring interval
 */
int cluster::set_monitor_interval(int monitor_interval) {
	this->_monitor_interval = monitor_interval;

	// notify current threads
	shared_queue_update_monitor_option q(new queue_update_monitor_option(this->_monitor_threshold, this->_monitor_interval, this->_monitor_read_timeout));
	vector<string> dummy;
	this->_broadcast(q, true, dummy);

	return 0;
}

/**
 *	[index] set node server monitoring read timeout
 */
int cluster::set_monitor_read_timeout(int monitor_read_timeout) {
#ifdef ENABLE_K8S_OPERATOR
	// In K8s operator mode, cap the monitor read timeout to 10 seconds.
	// The operator handles node health monitoring via K8s pod readiness probes,
	// so the in-process monitor only needs a short timeout as a secondary check.
	if (monitor_read_timeout > 10) {
		log_notice("K8s operator mode: capping monitor_read_timeout from %d to 10s", monitor_read_timeout);
		monitor_read_timeout = 10;
	}
#endif
	this->_monitor_read_timeout = monitor_read_timeout;

	// notify current threads
	shared_queue_update_monitor_option q(new queue_update_monitor_option(this->_monitor_threshold, this->_monitor_interval, this->_monitor_read_timeout));
	vector<string> dummy;
	this->_broadcast(q, true, dummy);

	return 0;
}

/**
 *	[node] activate node (prepare -> ready)
 */
int cluster::activate_node(bool skip_ready_state) {
	shared_connection c = this->_open_index();
	if (!c) {
		log_err("failed to connect to index server", 0);
		return -1;
	}

	op_node_state* p = new op_node_state(c, this);
	state new_state = skip_ready_state ? state_active : state_ready;
	if (p->run_client(this->_server_name, this->_server_port, new_state) < 0 || p->get_result() != op::result_ok) {
		log_err("failed to activate node", 0);
		delete p;
		return -1;
	}
	delete p;

	return 0;
}

/**
 *	[node] deactivate node (* -> proxy)
 */
int cluster::deactivate_node() {
	shared_connection c = this->_open_index();
	if (!c) {
		log_err("failed to connect to index server", 0);
		return -1;
	}

	op_node_role* p = new op_node_role(c, this);
	if (p->run_client(this->_server_name, this->_server_port, role_proxy, 0, -1) < 0 || p->get_result() != op::result_ok) {
		log_err("failed to deactivate node", 0);
		delete p;
		return -1;
	}
	delete p;

	return 0;
}

/**
 *  [node] send shutdown message upon receiving a SIGTERM.
 */
int cluster::shutdown_node() {
	shared_connection c = this->_open_index();
	if (!c) {
		log_err("failed to connect to index server", 0);
		return -1;
	}

	op_shutdown* p = new op_shutdown(c, this);
	if (p->run_client(this->_server_name, this->_server_port) < 0 || p->get_result() != op::result_ok) {
		log_err("failed to send shutdown message", 0);
		delete p;
		return -1;
	}
	delete p;

	return 0;
}

/**
 *	[node] add proxy listener
 *	# Do not add the listener after the cluster is started up.
 *	# You must add all listeners before cluster::startup_node is called.
 */
int cluster::add_proxy_event_listener(shared_proxy_event_listener listener) {
	if (find(this->_proxy_event_listeners.begin(), this->_proxy_event_listeners.end(), listener) == this->_proxy_event_listeners.end()) {
		this->_proxy_event_listeners.push_back(listener);
	}
	return 0;
}

/**
 *	[node] pre proxy for reading ops (get, gets)
 *
 *	@todo fix performance issue
 */
namespace {
// Read once per process; "" disables the trace.
const string& read_trace_prefix() {
	static const string prefix = getenv("FLARE_TEST_READ_TRACE_PREFIX") != NULL ? getenv("FLARE_TEST_READ_TRACE_PREFIX") : "";
	return prefix;
}

// Process-wide order of trace lines (log order can interleave threads).
uint64_t read_trace_next_seq() {
	static AtomicCounter seq(0);
	return seq.incr();
}

// Peer ip:port of the client connection an op arrived on ("" if unknown).
string connection_peer(op* o) {
	connection_tcp* ct = dynamic_cast<connection_tcp*>(o->get_connection().get());
	return ct != NULL ? ct->get_peer() : "";
}

// Which input of the local read guard refused (or "allowed").
string follow_guard_reason(const stats::follow_record& r, time_t now) {
	if (!r.enabled) return "mode_off";
	if (r.state != "following") return "state=" + r.state;
	if (r.source_epoch.empty()) return "no_source_epoch";
	if (r.source_lsn == 0) return "no_source_position";
	if (r.applied_lsn < r.source_lsn) return "behind";
	if (r.source_lsn_observed_at <= 0 || now < r.source_lsn_observed_at) return "no_observation_time";
	if (now - r.source_lsn_observed_at > 5) return "observation_stale";
	return "allowed";
}

// R3: the read-source binding the decision used.
string describe_source(const source_binding& b) {
	return string(" source_state=") + source_binding::state_name(b.st) + " source=" + (b.source.empty() ? string("-") : b.source)
		+ " source_epoch=" + (b.source_epoch.empty() ? string("-") : b.source_epoch);
}

// The follow record the guard read, or "follow=unread" when it read none.
string describe_follow(const stats::follow_record* r) {
	if (r == NULL) return "follow=unread";
	time_t now = stats_object != NULL ? stats_object->get_timestamp() : 0;
	ostringstream s;
	s << "follow_enabled=" << (r->enabled ? 1 : 0)
		<< " follow_state=" << r->state
		<< " follow_source=" << r->source
		<< " follow_epoch=" << r->source_epoch
		<< " applied_lsn=" << r->applied_lsn
		<< " source_lsn=" << r->source_lsn
		<< " observed_at=" << r->source_lsn_observed_at
		<< " now=" << now
		<< " guard=" << follow_guard_reason(*r, now);
	return s.str();
}
}

/**
 *	TEST SEAM: see cluster.h. The map version and this node's own entry are
 *	read after the decision under their own locks, so a map installed in
 *	between can show here; the partition fields (master, own slave balance)
 *	are the ones the decision used.
 */
void cluster::_trace_read(const string& key, const string& conn, const string& via, const char* decision, const string& reason, const partition& p, int partition_index, const string& target, const string& follow) {
	const string& prefix = read_trace_prefix();
	if (prefix.empty() || key.compare(0, prefix.size(), prefix) != 0) {
		return;
	}
	node self = this->get_node(this->_node_key);
	int own_slave_balance = -1;
	for (vector<partition_node>::const_iterator it = p.slave.begin(); it != p.slave.end(); it++) {
		if (it->node_key == this->_node_key) own_slave_balance = it->node_balance;
	}
	log_notice("read-trace seq=%llu conn=%s key=%s via=%s decision=%s reason=%s target=%s partition=%d partition_master=%s own_slave_balance=%d own_role=%s own_state=%s own_balance=%d own_partition=%d map_version=%llu boot_id=%llu %s",
		(unsigned long long)read_trace_next_seq(), conn.empty() ? "-" : conn.c_str(), key.c_str(), via.empty() ? "client" : via.c_str(), decision, reason.c_str(), target.c_str(), partition_index, p.master.node_key.c_str(), own_slave_balance,
		role_cast(self.node_role).c_str(), state_cast(self.node_state).c_str(), self.node_balance, self.node_partition,
		(unsigned long long)this->get_node_map_version(),
		(unsigned long long)(stats_object != NULL ? stats_object->get_reconstruction_boot_id() : 0),
		follow.c_str());
}

bool cluster::is_read_traced(const string& key) {
	const string& prefix = read_trace_prefix();
	return !prefix.empty() && key.compare(0, prefix.size(), prefix) == 0;
}

void cluster::trace_read_result(op_proxy_read* o, const string& key, const char* result, const char* reason) {
	if (!is_read_traced(key)) {
		return;
	}
	vector<string> chain = o->get_proxy();
	string via;
	for (vector<string>::iterator it = chain.begin(); it != chain.end(); it++) {
		via += (via.empty() ? "" : ",") + *it;
	}
	const string conn = connection_peer(o);
	log_notice("read-trace-result seq=%llu conn=%s key=%s via=%s result=%s reason=%s",
		(unsigned long long)read_trace_next_seq(), conn.empty() ? "-" : conn.c_str(), key.c_str(),
		via.empty() ? "client" : via.c_str(), result, reason);
}

cluster::proxy_request cluster::pre_proxy_read(op_proxy_read* op, storage::entry& e, void* parameter, shared_queue_proxy_read& q_result) {
	// TEST SEAM (see _trace_read): the proxy chain that delivered this read,
	// so a trace of a client read is not confused with a forwarded one.
	string via;
	string conn;
	if (!read_trace_prefix().empty()) {
		conn = connection_peer(op);
		vector<string> chain = op->get_proxy();
		for (vector<string>::iterator it = chain.begin(); it != chain.end(); it++) {
			via += (via.empty() ? "" : ",") + *it;
		}
	}
	for (vector<shared_proxy_event_listener>::iterator it = this->_fixed_proxy_event_listeners.begin();
			it != this->_fixed_proxy_event_listeners.end(); it++) {
		shared_queue_proxy_read q_proxy_result;
		proxy_request r = (*it)->on_pre_proxy_read(op, e, parameter, q_proxy_result);
		if (r == proxy_request_complete) {
			q_result = q_proxy_result;
			if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "listener", "proxy_event_listener", partition(), -1, "", describe_follow(NULL));
			return proxy_request_complete;
		} else if (r == proxy_request_continue) {
			continue;
		} else {
			return r;
		}
	}

	// W for reads (plan: "writes to a partition with no master, and reads
	// sent to its master, wait for a map that names one"): a read that would
	// fail only because the partition has no master in the map (a planned
	// handover between its demote and promote maps) waits for the next map,
	// up to _master_wait_ms, and is decided again from the start. Answered as
	// a miss instead, a key that exists looked absent for the whole handover
	// (998dc30 copy-identity 11: ~4.5 s of misses on both slaves).
	// W counts from the request's arrival here too (the same op::arrival_ms as a
	// write): one deadline for the wait for a master, for a read source and,
	// in the op, for the answer of a forward. 0 = W off.
	const uint64_t read_wait_deadline = this->request_deadline(op);
	bool read_waiting = false;
	bool read_expired = false;
read_retry:
	const uint64_t read_generation = this->get_map_generation();
	partition p;
	bool dummy;
	int n = this->_determine_partition(e, p, false, dummy);
	if (n < 0) {
		// perhaps no partition available
		if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "error", "no_partition", p, n, "", describe_follow(NULL));
		return proxy_request_error_partition;
	}

	if (p.master.node_key == this->_node_key && this->_promotion_refused) {
		if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "error", "promotion_refused", p, n, "", describe_follow(NULL));
		return proxy_request_error_partition;
	}
	if (p.master.node_key == this->_node_key) {
		if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "local", "master", p, n, this->_node_key, describe_follow(NULL));
		return proxy_request_continue;
	}
	bool follow_proxy_to_master = false;
	bool own_slave = false;
	// R3: this node's copy answers only while it is eligible for the source it
	// was validated against. Read AFTER the partition copy above: a map that
	// withdrew the eligibility was installed together with that change, so a
	// read decided under it cannot see the old eligibility.
	bool source_gated = false;
	source_binding read_source;
	stats::follow_record follow_seen;
	bool follow_read = false;
	for (vector<partition_node>::iterator it = p.slave.begin(); it != p.slave.end(); it++) {
		if (it->node_key == this->_node_key) {
			own_slave = true;
			read_source = this->get_read_source();
			source_gated = !read_source.is_eligible();
			if (stats_object != NULL) {
				const stats::follow_record follow = stats_object->get_follow_record();
				follow_seen = follow;
				follow_read = true;
				// TEST SEAM (visibility-bench only, never set in production):
				// FLARE_TEST_FOLLOW_LOCAL_READS answers every read locally, so a
				// benchmark measures when a write lands in this replica's own
				// copy instead of the master answering for a follower behind it
				static const bool follow_local_reads = getenv("FLARE_TEST_FOLLOW_LOCAL_READS") != NULL;
				follow_proxy_to_master = !follow_local_reads && follow.enabled
					&& (!stats::follow_allows_local_read(follow, stats_object->get_timestamp())
						|| follow.source != p.master.node_key);
			}
			if (it->node_balance > 0 && !follow_proxy_to_master && !source_gated) {
				if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "local", "slave_guard_allowed", p, n, this->_node_key, describe_follow(follow_read ? &follow_seen : NULL) + describe_source(read_source));
				return proxy_request_continue;
			}
		}
	}

	// select one (rand() will do)
	if (p.balance.size() == 0 && !follow_proxy_to_master && !source_gated) {
		if (p.master.node_key.empty() && this->_read_wait_for_master(read_generation, read_waiting, read_wait_deadline, read_expired, n, e.key)) {
			goto read_retry;
		}
		if (read_expired) {
			return proxy_request_error_deadline;
		}
		log_err("no node is available for this partition (all balances are set to 0)", 0);
		if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "error", "no_balance", p, n, "", describe_follow(follow_read ? &follow_seen : NULL));
		return proxy_request_error_partition;
	}

	string node_key;
	if (source_gated) {
		// the partition's master NOW (not the copy of the map this read
		// started with), never another replica
		node_key = this->get_partition_master_key(n);
		if (node_key.empty() || node_key == this->_node_key) {
			if (this->_read_wait_for_master(read_generation, read_waiting, read_wait_deadline, read_expired, n, e.key)) {
				goto read_retry;
			}
			if (read_expired) {
				return proxy_request_error_deadline;
			}
			if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "error", "source_unverified_no_master", p, n, "", describe_follow(follow_read ? &follow_seen : NULL) + describe_source(read_source));
			return proxy_request_error_partition;
		}
	} else if (follow_proxy_to_master) {
		// Do not select this stale replica again from an old balance map.
		// Keep its Slave role so the follower can continue catching up.
		if (p.master.node_key.empty()) {
			if (this->_read_wait_for_master(read_generation, read_waiting, read_wait_deadline, read_expired, n, e.key)) {
				goto read_retry;
			}
			if (read_expired) {
				return proxy_request_error_deadline;
			}
			if (!read_trace_prefix().empty()) this->_trace_read(e.key, conn, via, "error", "follow_guard_no_master", p, n, "", describe_follow(follow_read ? &follow_seen : NULL));
			return proxy_request_error_partition;
		}
		node_key = p.master.node_key;
	} else if (p.prior_balance.size() > 0) {
		node_key = p.prior_balance[rand() % p.prior_balance.size()];
	} else {
		node_key = p.balance[rand() % p.balance.size()];
	}
	log_debug("selected proxy node (node_key=%s)", node_key.c_str());
	if (!read_trace_prefix().empty()) {
		const char* why = source_gated ? "source_unverified" : follow_proxy_to_master ? "follow_guard"
			: own_slave ? "own_slave_balance_0" : "not_in_partition";
		this->_trace_read(e.key, conn, via, "proxy", why, p, n, node_key, describe_follow(follow_read ? &follow_seen : NULL) + (own_slave ? describe_source(read_source) : string("")));
	}

	// a forward is not started for a request whose W is already spent
	if (read_wait_deadline > 0 && monotonic_ms() >= read_wait_deadline) {
		log_warning("read already past %d msec of arrival before its forward (key=%s) -> error", this->_master_wait_ms, e.key.c_str());
		return proxy_request_error_deadline;
	}
	vector<string> proxy = op->get_proxy();
	proxy.push_back(this->_node_key);
	shared_queue_proxy_read q(new queue_proxy_read(this, this->_storage, proxy, e, parameter, op->get_ident()));
	q->set_strict(source_gated);
	if (this->_enqueue(boost::static_pointer_cast<thread_queue, queue_proxy_read>(q), node_key, e.get_key_hash_value(this->_proxy_hash_algorithm), true) < 0) {
		return proxy_request_error_enqueue;
	}
	q_result = q;
	return proxy_request_complete;
}

/**
 *	[node] pre proxy for writing ops (set, add, replace, append, prepend, cas, incr, decr)
 *
 *	@todo fix performance issue
 */
cluster::proxy_request cluster::pre_proxy_write(op_proxy_write* op, shared_queue_proxy_write& q_result, uint64_t generic_value) {
	// W counts from the request's ARRIVAL (op::arrival_ms: stamped when its
	// command line / header was read, so the body read and the wait to be
	// dispatched are spent from it too): the one deadline of this request, kept
	// across every reroute. The wait for the write section, for a master, for a
	// forward to the master and the reroutes after a skipped forward all spend
	// the same time, so the client is answered (ACK or error) within
	// _master_wait_ms of arrival. 0 = W off.
	const uint64_t arrival_deadline = this->request_deadline(op);
	storage::entry& e = op->get_entry();
	for (vector<shared_proxy_event_listener>::iterator it = this->_fixed_proxy_event_listeners.begin();
			it != this->_fixed_proxy_event_listeners.end(); it++) {
		shared_queue_proxy_write q_proxy_result;
		proxy_request r = (*it)->on_pre_proxy_write(op, e, q_proxy_result, generic_value);
		if (r == proxy_request_complete) {
			q_result = q_proxy_result;
			return proxy_request_complete;
		} else if (r == proxy_request_continue) {
			continue;
		} else {
			return r;
		}
	}

	// a client write whose W is already spent before it is routed (its body
	// came in slowly, it waited to be dispatched): answered with the partition
	// error, nothing applied. A proxied change (a replica's apply, a forward) is
	// not refused for the time its sender took.
	if (arrival_deadline > 0 && !op->is_proxy_request() && monotonic_ms() >= arrival_deadline) {
		log_warning("write already past %d msec of arrival before routing (key=%s) -> error", this->_master_wait_ms, e.key.c_str());
		return proxy_request_error_partition;
	}

	// TEST SEAM (E2E only, never set in production): a forward marked pre whose key
	// starts with FLARE_TEST_PRE_HOLD_PREFIX waits here, before this node looks at
	// its own role (the L4 decision below), while the file FLARE_TEST_PRE_HOLD_FILE
	// exists (at most 300 s). The E2E flips the roles meanwhile: the receiver is a
	// replica and the sender the master when the forward is decided (T9).
	if (op->get_forward_kind() == op::forward_pre) {
		static const char* hold_file = getenv("FLARE_TEST_PRE_HOLD_FILE");
		static const char* hold_prefix = getenv("FLARE_TEST_PRE_HOLD_PREFIX");
		struct stat hold_st;
		if (hold_file != NULL && hold_file[0] != '\0' && hold_prefix != NULL && hold_prefix[0] != '\0'
				&& e.key.compare(0, strlen(hold_prefix), hold_prefix) == 0 && stat(hold_file, &hold_st) == 0) {
			log_warning("TEST SEAM: a forward marked pre is held before its role decision (key=%s, file=%s, proxy=%s)", e.key.c_str(), hold_file, util::vector_join<string>(op->get_proxy(), ",").c_str());
			for (int i = 0; i < 6000 && stat(hold_file, &hold_st) == 0; i++) {
				usleep(50 * 1000);
			}
			log_warning("TEST SEAM: the held forward marked pre goes on to its role decision (key=%s)", e.key.c_str());
		}
	}

	// W: a write whose partition has no master in the map (master/down: a
	// planned handover's demote step) waits for a map with one, up to
	// arrival_deadline, then decides again from the start
	const uint64_t wait_deadline = arrival_deadline;
	bool waiting = false;
	partition p, p_prepare;
	bool is_prepare;
	// a forward to the master that was never sent (its destination turned
	// proxy while it was queued: a handover's promote map) is routed again
	int reroutes = 0;
	// the map generation the forward's master was read under (a failed forward
	// waits for a newer map from here)
	uint64_t forwarded_generation = 0;
reroute:
	for (;;) {
	const uint64_t generation = this->get_map_generation();
	// the role decision and, for a local apply, everything up to queueing the
	// forwards in post_proxy_write, is one write section (L1)
	// a reconstruction holds the section exclusively while it applies a map
	// (a handover's successor: the whole history commit); the wait for it is
	// bounded by the same arrival deadline. On expiry nothing was applied.
	if (!this->write_section_enter_until(arrival_deadline)) {
		if (waiting) {
			stats_object->master_wait_end(false);
		}
		log_warning("write section not free within %d msec of arrival (key=%s) -> error", this->_master_wait_ms, e.key.c_str());
		return proxy_request_error_partition;
	}
	int n = this->_determine_partition(e, p, false, is_prepare);
	if (n < 0) {
		// perhaps no partition available
		this->write_section_leave();
		if (waiting) {
			stats_object->master_wait_end(false);
		}
		return proxy_request_error_partition;
	}
	this->_determine_partition(e, p_prepare, true, is_prepare);

	// Proxy marks mean "final delivery from within OUR cluster, apply
	// locally" — honor them only when the marking node actually shares our
	// node map. Cluster replication (and any external forwarder) delivers
	// requests still carrying the SOURCE cluster's proxy list; an LB
	// destination can pin such a stream to a slave, and treating the
	// foreign marks as final delivery makes that slave hoard keys its own
	// master never sees (invisible to reads via the master, wiped by the
	// next reseed — observed live). Foreign-marked requests are routed
	// like fresh client writes instead.
	bool local_proxy_request = this->_is_local_proxy_request(op);

	if (p.master.node_key == this->_node_key && this->_promotion_refused) {
		// decision 2026-10-08: a master over a forbidden copy accepts nothing
		this->write_section_leave();
		if (waiting) {
			stats_object->master_wait_end(false);
		}
		return proxy_request_error_partition;
	}
	if (p.master.node_key == this->_node_key || (local_proxy_request && is_prepare && p_prepare.master.node_key == this->_node_key)) {
		// should be write at this node
		if (waiting) {
			stats_object->master_wait_end(true);
		}
		op->set_in_write_section(true);
		// the deciding node: a client's write (direct, or proxied by a replica of
		// this cluster) is held to the accepted maximum here; a request marked by
		// another cluster is a replicated change and is not
		op->set_decides_write(!op->is_proxy_request() || local_proxy_request);
		return proxy_request_continue;
	}

	if (local_proxy_request) {
		// L4: a change is applied as a replica only when it comes from a
		// master of this partition in OUR map (the current master, or the
		// master/down placeholder of a handover whose forwards are still
		// being drained). A forward from a node that is no longer a master
		// here (a late one of an old map) is routed like a client write
		// instead, so it never overwrites the copy of the current master.
		// A forward marked pre is a client write a replica passes on to the
		// master IT knows: never a master's change, whatever the sender's role
		// is in this map now (T9, 50575272362: the sender became the master
		// after it sent). Routed like a client write below. A forward marked
		// post, or not marked (an rc81 sender), is judged as before.
		if (op->get_forward_kind() != op::forward_pre
				&& (p.index.count(this->_node_key) > 0 || (is_prepare && p_prepare.index.count(this->_node_key) > 0))
				&& this->_is_partition_master_sender(op, n, is_prepare ? p_prepare.master.node_key : string(""))) {
			// a change applied because this node is a replica of the partition
			if (waiting) {
				stats_object->master_wait_end(true);
			}
			op->set_in_write_section(true);
			return proxy_request_continue;
		}
	}

	if (p.master.node_key.empty()) {
		this->write_section_leave();
		if (this->_master_wait_ms <= 0) {
			return proxy_request_error_partition;
		}
		const uint64_t now = monotonic_ms();
		if (!waiting) {
			waiting = true;
			stats_object->master_wait_begin();
		}
		if (now >= wait_deadline || !this->wait_map_change(generation, wait_deadline)) {
			stats_object->master_wait_end(false);
			log_warning("no master for partition %d within %d msec (key=%s) -> error", n, this->_master_wait_ms, e.key.c_str());
			return proxy_request_error_partition;
		}
		continue;
	}
	if (waiting) {
		stats_object->master_wait_end(true);
	}
	forwarded_generation = generation;
	break;
	}

	// not applied here: the forward to the master is a network round trip and
	// must not hold the section (a map swap would wait for it)
	this->write_section_leave();

	// proxy request to master
	bool sync = (e.option & storage::option_noreply) ? false : true;
	vector<string> proxy = op->get_proxy();
	proxy.push_back(this->_node_key);
	shared_queue_proxy_write q(new queue_proxy_write(this, this->_storage, proxy, e, op->get_ident()));
	q->set_generic_value(generic_value);
	if (this->_enqueue(boost::static_pointer_cast<thread_queue, queue_proxy_write>(q), p.master.node_key, e.get_key_hash_value(this->_proxy_hash_algorithm), sync) < 0) {
		return proxy_request_error_enqueue;
	}
	if (sync) {
		// the wait for the forward is bounded by what is left of W: a master
		// that holds the write (or cannot be reached) must not keep the client
		// past W from arrival. The forward is not cancelled: it is the same
		// abandoned forward as any whose client stopped waiting. The client
		// is answered with the partition error (the "no partition available"
		// it already gets for a master it cannot reach), never an ACK, so a
		// later apply by the master is an un-acknowledged write, not an ACK loss.
		if (arrival_deadline > 0) {
			if (!q->sync_until(arrival_deadline)) {
				log_warning("forward to %s not answered within %d msec of arrival (key=%s) -> error; the forward stays queued and its answer is dropped", p.master.node_key.c_str(), this->_master_wait_ms, e.key.c_str());
				return proxy_request_error_partition;
			}
		} else {
			q->sync();
		}
		// never sent (local kind 2026-10-28: a write queued to the old master
		// 9 ms before the demote map waited behind writes held at the old
		// master, and when the promote map made it a proxy the forwarding
		// thread skipped it: "SERVER_ERROR proxy error" although this node
		// was the new master). Nothing was applied anywhere: decide again.
		if (q->is_skipped() && reroutes < 5) {
			reroutes++;
			log_notice("forward to %s was not sent (it is a proxy now) -> routing the write again by the map in force (key=%s, attempt %d)", p.master.node_key.c_str(), e.key.c_str(), reroutes);
			goto reroute;
		}
		// the forward did not reach a master (its connection could not be opened
		// or broke: the master is gone, its address is stale): never "proxy
		// error". Spec 14c: the write fails with the partition error, never an
		// ACK, within W of arrival. Before giving up the master is read again
		// from the map in force: a map that names another master (the one a
		// handover or a failover published while the forward was retrying the
		// address of the gone one) sends the write there; the same master waits
		// for the next map until W runs out. Only a write whose repeat is the
		// same change (set, delete) goes to another master after a forward that
		// may have been sent; an increment or an append is not repeated.
		if (!q->is_success()) {
			const string ident = op->get_ident();
			const bool repeatable = (ident == "set" || ident == "delete");
			if (repeatable && reroutes < 5 && (arrival_deadline == 0 || monotonic_ms() < arrival_deadline)) {
				partition p_now;
				bool prepare_now;
				const int n_now = this->_determine_partition(e, p_now, false, prepare_now);
				const bool moved = n_now >= 0 && !p_now.master.node_key.empty() && p_now.master.node_key != p.master.node_key;
				if (moved || (arrival_deadline > 0 && this->wait_map_change(forwarded_generation, arrival_deadline))) {
					reroutes++;
					log_notice("forward to %s failed (the master is gone or unreachable) -> routing the write again by the map in force (key=%s, attempt %d)", p.master.node_key.c_str(), e.key.c_str(), reroutes);
					goto reroute;
				}
			}
			log_warning("forward to %s failed and no other master is named within %d msec of arrival (key=%s) -> error (no partition available)", p.master.node_key.c_str(), this->_master_wait_ms, e.key.c_str());
			return proxy_request_error_partition;
		}
		q_result = q;
	}
	
	return proxy_request_complete;
}

/**
 *	[node] post proxy for writing ops
 */
cluster::proxy_request cluster::post_proxy_write(op_proxy_write* op, bool sync) {
	proxy_request r = this->_post_proxy_write(op, sync);
	// the forwards are queued (or this node had none to make): the map may change now
	op->leave_write_section();
	return r;
}

cluster::proxy_request cluster::_post_proxy_write(op_proxy_write* op, bool sync) {
	for (vector<shared_proxy_event_listener>::iterator it = this->_fixed_proxy_event_listeners.begin();
			   it != this->_fixed_proxy_event_listeners.end(); it++) {
		proxy_request r = (*it)->on_post_proxy_write(op, this->get_node(this->_node_key));
		if (r == proxy_request_continue) {
			continue;
		} else {
			return r;
		}
	}

	storage::entry& e = op->get_entry();

	partition p, p_prepare;
	bool is_prepare;
	int n = 0;
	n = this->_determine_partition(e, p, false, is_prepare);
	if (n < 0) {
		// perhaps no partition available
		return proxy_request_error_partition;
	}
	this->_determine_partition(e, p_prepare, true, is_prepare);

	if ((p.master.node_key == this->_node_key) || (this->_is_local_proxy_request(op) && is_prepare && p_prepare.master.node_key == this->_node_key)) {
		// fall through
	} else {
		// nothing to do
		return proxy_request_complete;
	}

	int key_hash_value = e.get_key_hash_value(this->_proxy_hash_algorithm);
	vector<string> proxy = op->get_proxy();
	if (static_cast<int>(count(proxy.begin(), proxy.end(), this->_node_key)) >= 2) {
		// nothing to do
		// The following cases may occur. (count() == 1, w/failover)
		// e.g.) client -> nodeA(slave) -> nodeB(preparing, changed role from master to slave) -> nodeA(master, failovered) -> nodeB
		//                                                                                        ^^^^^
		log_warning("skip proxy request to slave -> storing proxied node list (n=%d, proxy=%s)", proxy.size(), util::vector_join<string>(proxy, ",").c_str());
		return proxy_request_complete;
	}
	proxy.push_back(this->_node_key);
	shared_queue_proxy_write q(new queue_proxy_write(this, this->_storage, proxy, e, op->get_ident()));
	q->set_post_proxy(true);
	// who wrote it, for the line logged when a forward is dropped
	{
		string origin;
		const connection_tcp* octp = dynamic_cast<const connection_tcp*>(op->get_connection().get());
		const string peer = octp ? octp->get_peer() : string("");
		if (peer.empty()) {
			origin = "internal: no accepted tcp peer (op=" + op->get_ident() + ")";
		} else if (op->is_proxy_request()) {
			origin = "proxied by another node of the cluster, peer=" + peer + ", via=" + util::vector_join<string>(op->get_proxy(), ",");
		} else {
			origin = "client peer=" + peer;
		}
		q->set_origin(origin, sync);
	}

	partition& p_tmp = (is_prepare && p_prepare.master.node_key == this->_node_key) ? p_prepare : p;
	for (vector<partition_node>::iterator it = p_tmp.slave.begin(); it != p_tmp.slave.end(); it++) {
		// proxy request to slave
		log_debug("proxy request to slave (node_key=%s, ident=%s)", it->node_key.c_str(), op->get_ident().c_str());
		q->track_repl_in_flight(it->node_key);
		if (this->_enqueue(q, it->node_key, key_hash_value, sync) < 0) {
			// The forward was not queued (max-total-thread-queue reached, or the
			// proxy thread is exiting): the replica will miss this write. Count
			// it as a dropped forward to that replica so the repair path sees it
			// (with continuous replication the follower fills it from the WAL).
			// Rate-limited: at the cap this fires for every write.
			stats_object->increment_proxy_write_dropped(it->node_key);
			q->log_drop("enqueue-failed", it->node_key, NULL, "the forward was not queued (thread exiting/reused or queue limit)");
			static AtomicCounter dropped_logged(0);
			if (dropped_logged.incr() % 1000 == 1) {
				log_warning("enqueue failed (node_key=%s) -> forward dropped (logged every 1000th)", it->node_key.c_str());
			}
			continue;
		}
		if (stats_object->diag_enabled()) {
			stats_object->diag_incr("fwd_enqueued:" + it->node_key);
		}
	}
#ifdef ENABLE_MYSQL_REPLICATION
	if (this->_mysql_replication) {
		this->_enqueue(q, thread_pool::thread_type_mysql_replication, sync);
		// no follow up...?
	}
#endif
	// A sync write's answer waits for its forwards, but never past W from the
	// request's arrival (spec 14b): a replica that does not answer (a cut, a
	// held forward that retries for proxy-forward-hold-msec) must not keep the
	// client waiting. The wait ends at arrival + W - R and the client gets the
	// terminal error of a write whose W ran out (14c), never a late STORED.
	// The forward is not cancelled: it stays queued (the hold window is the
	// internal retry bound, not the client's), so the write was applied here
	// and may still reach the replica — the outcome is unknown to the client,
	// an un-acknowledged write, not an ACK loss.
	bool waited_out = false;
	if (sync) {
		const uint64_t deadline = this->request_deadline(op);
		if (deadline > 0) {
			if (!q->sync_until(deadline)) {
				log_warning("sync write: forward(s) not answered within %d msec of arrival (key=%s) -> error to the client; the forward(s) stay queued (result unknown to the client, no ACK)", this->_master_wait_ms, e.key.c_str());
				waited_out = true;
			}
		} else {
			q->sync();
		}
	}

	// proxy to preparing master (if we need)
	if (is_prepare && p.master.node_key == this->_node_key) {
		log_debug("proxy request to preparing master (node_key=%s, ident=%s)", p_prepare.master.node_key.c_str(), op->get_ident().c_str());
		if (this->_enqueue(q, p_prepare.master.node_key, key_hash_value, sync) < 0) {
			log_warning("enqueue failed (node_key=%s) -> continue processing", p_prepare.master.node_key.c_str());
			// no follow up...?
		}
	}

	return waited_out ? proxy_request_error_deadline : proxy_request_complete;
}

string cluster::get_partition_master_key(int partition) {
	string key = "";
	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	if (this->_node_partition_map.count(partition) > 0) {
		key = this->_node_partition_map[partition].master.node_key;
	} else if (this->_node_partition_prepare_map.count(partition) > 0) {
		key = this->_node_partition_prepare_map[partition].master.node_key;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	return key;
}

int cluster::get_node_partition_map_size() {
	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	int partition_size = this->_node_partition_map.size();
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	return partition_size;
}
// }}}

// {{{ protected methods
/**
 *	[node] shift node state
 *
 *	assumes that node_map and node_partition_map is alreadby write locked
 */
int cluster::set_wal_follow_enabled(bool b) {
	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	this->_wal_follow_enabled = b;
	if (stats_object != NULL) {
		stats_object->follow_set_enabled(b);
	}
	this->_reconcile_wal_follower_locked();
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);
	return 0;
}


// {{{ R3: source eligibility of this node's copy
source_binding cluster::get_read_source() {
	pthread_mutex_lock(&this->_mutex_read_source);
	source_binding b = this->_read_source;
	pthread_mutex_unlock(&this->_mutex_read_source);
	return b;
}

/**
 *	Bind under the map READ locks: a map that names another master cannot be
 *	installed in between (installation takes the write locks), so the copy is
 *	eligible only if `source` is the partition's master in the map in force
 *	now; otherwise it is bound as revalidating (the copy is kept, reads stay
 *	proxied) and the validator is woken.
 */
void cluster::bind_read_source(const string& source, const string& master_id, const string& source_epoch, const string& reason) {
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	string current;
	node_map::iterator me = this->_node_map.find(this->_node_key);
	if (me != this->_node_map.end() && me->second.node_role == role_slave && me->second.node_partition >= 0) {
		node_partition_map::iterator p = this->_node_partition_map.find(me->second.node_partition);
		if (p != this->_node_partition_map.end()) {
			current = p->second.master.node_key;
		}
	}
	const bool still_master = !current.empty() && current == source;
	pthread_mutex_lock(&this->_mutex_read_source);
	this->_read_source.st = still_master ? source_binding::eligible : source_binding::revalidating;
	this->_read_source.source = source;
	this->_read_source.master_id = master_id;
	this->_read_source.source_epoch = source_epoch;
	this->_read_source.reason = still_master ? reason
		: reason + "; but the map in force names " + (current.empty() ? string("no master") : current) + ", so it is re-validated first";
	this->_read_source.generation++;
	if (!still_master) {
		this->_read_source_wake = true;
		pthread_cond_signal(&this->_cond_read_source);
	}
	pthread_mutex_unlock(&this->_mutex_read_source);
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);
	log_notice("read source %s: %s (master_id %s, source epoch %s): %s", still_master ? "BOUND" : "BOUND FOR RE-VALIDATION",
		source.c_str(), master_id.c_str(), source_epoch.empty() ? "(legacy, lineage only)" : source_epoch.c_str(), reason.c_str());
}

void cluster::continue_read_source_locked(const string& source, const string& master_id, const string& source_epoch) {
	pthread_mutex_lock(&this->_mutex_read_source);
	// only a copy that was validated moves on; a copy already found different
	// (none / needs_rebuild) is not made valid by a continuation
	if (this->_read_source.st == source_binding::eligible || this->_read_source.st == source_binding::revalidating) {
		const string from = this->_read_source.source_epoch;
		if (this->_read_source.st == source_binding::eligible) {
			this->_read_source.source = source;
		}
		this->_read_source.master_id = master_id;
		this->_read_source.source_epoch = source_epoch;
		this->_read_source.reason = "continued history committed (" + from + " -> " + source_epoch + ")";
		this->_read_source.generation++;
		this->_read_source_wake = true;
		pthread_cond_signal(&this->_cond_read_source);
		log_notice("read source continued: %s (master_id %s, source epoch %s -> %s)", source.c_str(), master_id.c_str(), from.c_str(), source_epoch.c_str());
	}
	pthread_mutex_unlock(&this->_mutex_read_source);
}

void cluster::reset_read_source(const string& reason) {
	pthread_mutex_lock(&this->_mutex_read_source);
	const bool changed = this->_read_source.st != source_binding::none;
	this->_read_source.st = source_binding::none;
	this->_read_source.reason = reason;
	this->_read_source.generation++;
	pthread_mutex_unlock(&this->_mutex_read_source);
	if (changed) {
		log_notice("read source RESET: %s", reason.c_str());
	}
}

bool cluster::get_own_assignment(role& r, state& st, int& partition) {
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	const bool found = this->get_own_assignment_held(r, st, partition);
	pthread_rwlock_unlock(&this->_mutex_node_map);
	return found;
}

bool cluster::get_own_assignment_held(role& r, state& st, int& partition) {
	node_map::iterator me = this->_node_map.find(this->_node_key);
	if (me == this->_node_map.end()) {
		return false;
	}
	r = me->second.node_role;
	st = me->second.node_state;
	partition = me->second.node_partition;
	return true;
}

bool cluster::is_rebuild_pending_here(storage* st) {
	role r;
	state s;
	int partition = -1;
	if (this->get_own_assignment(r, s, partition) && r == role_slave && s == state_prepare) {
		return true;
	}
#ifdef HAVE_LIBROCKSDB
	if (storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(st)) {
		return rdb->is_rebuild_parked() || rdb->is_rebuild_in_flight();
	}
#else
	(void)st;
#endif
	return false;
}

/**
 *	With the map write locks held, right after a map is installed. A slave
 *	whose partition master is no longer the source its copy was validated
 *	against loses its eligibility HERE, atomically with the map: reads are
 *	proxied from now on, and the validator is woken to re-validate. A node
 *	that is no longer a slave has no copy to bind.
 */
void cluster::_check_read_source_locked(uint64_t node_map_version) {
	node_map::iterator me = this->_node_map.find(this->_node_key);
	const bool slave = me != this->_node_map.end() && me->second.node_role == role_slave && me->second.node_partition >= 0;
	string current;
	if (slave) {
		node_partition_map::iterator p = this->_node_partition_map.find(me->second.node_partition);
		if (p != this->_node_partition_map.end()) {
			current = p->second.master.node_key;
		}
	}
	bool wake = false;
	string invalidated;
	pthread_mutex_lock(&this->_mutex_read_source);
	if (!slave) {
		if (this->_read_source.st != source_binding::none) {
			this->_read_source.st = source_binding::none;
			this->_read_source.reason = "no longer a slave";
			this->_read_source.generation++;
			invalidated = "no longer a slave";
		}
	} else if (this->_read_source.st == source_binding::eligible && current != this->_read_source.source) {
		ostringstream why;
		why << "map v" << node_map_version << " names " << (current.empty() ? string("no master") : current)
			<< " for partition " << me->second.node_partition << "; the copy was validated against " << this->_read_source.source;
		this->_read_source.st = source_binding::revalidating;
		this->_read_source.reason = why.str();
		this->_read_source.generation++;
		invalidated = why.str();
		wake = true;
	} else if (this->_read_source.st == source_binding::revalidating) {
		wake = true;		// a newer map: re-check against its master now
	}
	if (wake) {
		this->_read_source_wake = true;
		pthread_cond_signal(&this->_cond_read_source);
	}
	pthread_mutex_unlock(&this->_mutex_read_source);
	if (!invalidated.empty()) {
		log_notice("read source INVALIDATED (local reads and promotion eligibility withdrawn until re-validated): %s", invalidated.c_str());
	}
}

bool cluster::apply_source_decision(unsigned long long generation, const string& current, source_decision d, const string& reason) {
	if (d == decision_keep) {
		return true;
	}
	bool applied = false;
	string log_line;
	// map read lock FIRST (lock order), so `current` cannot change under us
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	string now_master;
	node_map::iterator me = this->_node_map.find(this->_node_key);
	if (me != this->_node_map.end() && me->second.node_role == role_slave && me->second.node_partition >= 0) {
		node_partition_map::iterator p = this->_node_partition_map.find(me->second.node_partition);
		if (p != this->_node_partition_map.end()) {
			now_master = p->second.master.node_key;
		}
	}
	pthread_mutex_lock(&this->_mutex_read_source);
	if (this->_read_source.generation == generation && now_master == current && !current.empty()) {
		switch (d) {
		case decision_rebind:
			this->_read_source.st = source_binding::eligible;
			this->_read_source.source = current;
			this->_read_source.reason = reason;
			log_line = "read source RE-VALIDATED against " + current + ": " + reason;
			break;
		case decision_wait_unknown:
			if (this->_read_source.st == source_binding::eligible) {
				this->_read_source.st = source_binding::revalidating;
			}
			this->_read_source.reason = reason;
			log_line = "read source re-validation deferred (copy kept, reads proxied): " + reason;
			break;
		case decision_needs_rebuild:
			this->_read_source.st = source_binding::needs_rebuild;
			this->_read_source.reason = reason;
			log_line = "read source NEEDS REBUILD (reads proxied; rebuild requested through the controller): " + reason;
			break;
		default:
			break;
		}
		this->_read_source.generation++;
		applied = true;
	}
	pthread_mutex_unlock(&this->_mutex_read_source);
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);
	if (!log_line.empty()) {
		if (d == decision_wait_unknown) log_warning("%s", log_line.c_str());
		else log_notice("%s", log_line.c_str());
	}
	return applied;
}

void cluster::wait_source_check(int timeout_ms) {
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_sec += timeout_ms / 1000;
	ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
	if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
	pthread_mutex_lock(&this->_mutex_read_source);
	if (!this->_read_source_wake) {
		pthread_cond_timedwait(&this->_cond_read_source, &this->_mutex_read_source, &ts);
	}
	this->_read_source_wake = false;
	pthread_mutex_unlock(&this->_mutex_read_source);
}

void cluster::wake_source_validator() {
	pthread_mutex_lock(&this->_mutex_read_source);
	this->_read_source_wake = true;
	pthread_cond_signal(&this->_cond_read_source);
	pthread_mutex_unlock(&this->_mutex_read_source);
}

int cluster::start_source_validator() {
	if (this->_source_validator_thread) {
		return 0;
	}
	shared_thread t = this->_other_thread_pool->get(thread_pool::thread_type_source_validator);
	handler_source_validator* h = new handler_source_validator(t, this);
	this->_source_validator_thread = t;
	log_notice("starting read source validator (interval=%dms)", this->_source_check_interval_ms);
	t->trigger(h);
	return 0;
}
// }}}

int cluster::stop_wal_follower() {
	if (this->_wal_follower_thread) {
		log_notice("stopping continuous replication follower (source=%s)", this->_wal_follower_source.c_str());
		// The handler parks instead of returning, so the thread is ours until
		// this shutdown. Never shut down a thread that is no longer running a
		// handler: a graceful request delivered to a POOLED thread makes it
		// exit while its object stays in the pool, and the next get() hands
		// out a dead thread (observed: the rebuild of this node never ran).
		if (this->_wal_follower_thread->is_running()) {
			this->_wal_follower_thread->shutdown(true, true);
		} else {
			log_warning("continuous replication follower thread is not running a handler; releasing the reference without a shutdown request", 0);
		}
		this->_wal_follower_thread.reset();
		this->_wal_follower_source.clear();
		// D7: the stopped handler may still finish a slice (async stop); a new
		// generation makes its applies refused under the apply lock.
		this->_storage->bump_follow_generation();
		if (stats_object != NULL) {
			stats_object->follow_set_state(stats::follow_idle, "stopped");
		}
	}
	return 0;
}

string cluster::handover_map_gate(uint64_t gen, const string& hid, const vector<node>& v) {
	if (this->_storage == NULL) {
		return "";
	}
	bool is_master = false;
	for (vector<node>::const_iterator it = v.begin(); it != v.end(); it++) {
		if (this->to_node_key(it->node_server_name, it->node_server_port) == this->_node_key
				&& it->node_role == role_master && it->node_state == state_active) {
			is_master = true;
			break;
		}
	}
	return this->_storage->history_map_gate(gen, hid, is_master);
}

/**
 *	Decide from the CURRENT maps whether this node follows, and whom:
 *	an active slave on a WAL-capable backend follows its partition's master.
 *	Anything else — a master, a proxy, a preparing slave, a partition without
 *	a master — does not. A follower that declared needs_rebuild is NOT
 *	restarted on the same source: the rebuild path (demote -> hold -> reseat)
 *	cycles this node's role, and that cycle is what produces a fresh start.
 */
int cluster::_reconcile_wal_follower_locked() {
	bool desired = this->_wal_follow_enabled
		&& this->_storage != NULL
		&& this->_storage->get_type() == storage::type_rocksdb;
	string source_key;
	if (desired) {
		node_map::iterator me = this->_node_map.find(this->_node_key);
		if (me == this->_node_map.end()
				|| me->second.node_role != role_slave
				|| me->second.node_state != state_active
				|| me->second.node_partition < 0) {
			desired = false;
		} else {
			node_partition_map::iterator p = this->_node_partition_map.find(me->second.node_partition);
			if (p != this->_node_partition_map.end() && p->second.master.node_key.empty()
					&& this->_wal_follower_thread && !this->_wal_follower_source.empty()) {
				// An ordered handover's master/down placeholder (the partition
				// keeps no master key): the master this follower ALREADY
				// follows was demoted and writes nothing more, but its last
				// writes may not be applied here yet. Keep that follower so
				// it drains the finite tail up to the old master's last
				// sequence (history continuation: the cursor must reach L;
				// 42163241045 stopped it a few sequences short under load).
				// Never started toward a down node, only kept.
				node_map::iterator src = this->_node_map.find(this->_wal_follower_source);
				if (src != this->_node_map.end() && src->second.node_role == role_master
						&& src->second.node_state == state_down
						&& src->second.node_partition == me->second.node_partition) {
					source_key = this->_wal_follower_source;
				} else {
					desired = false;
				}
			} else if (p == this->_node_partition_map.end() || p->second.master.node_key.empty()
					|| p->second.master.node_key == this->_node_key) {
				desired = false;
			} else {
				source_key = p->second.master.node_key;
			}
		}
	}

	if (!desired) {
		this->stop_wal_follower();
		return 0;
	}

	const bool running = this->_wal_follower_thread
		&& this->_wal_follower_thread->is_shutdown_request() == thread::shutdown_request_none
		&& this->_wal_follower_source == source_key;
	if (running) {
		// Same source, still ours. If it has declared needs_rebuild it stays
		// stopped until the role cycles; nothing to do here either way.
		return 0;
	}
	if (this->_wal_follower_thread && this->_wal_follower_source == source_key && stats_object != NULL
			&& stats_object->get_follow_record().state == "needs_rebuild") {
		return 0;
	}

	if (this->_storage->history_follow_blocked(source_key)) {
		// A prepared history continuation of this replica is undecided: the
		// epoch, master_id and cursor a follower of the new master must
		// start from are the COMMIT's. One started now would ask the new
		// master with the old position (another sequence space) and its
		// first group would land on the continued history. The map that
		// commits or discards the pending history reconciles again.
		return 0;
	}

	this->stop_wal_follower();

	string host;
	int port = 0;
	this->from_node_key(source_key, host, port);
	shared_thread t = this->_other_thread_pool->get(thread_pool::thread_type_wal_follower);
	const uint64_t follow_generation = this->_storage->bump_follow_generation();
	handler_wal_follower* h = new handler_wal_follower(t, this, this->_storage, host, port,
		this->_wal_follow_max_batches, this->_wal_follow_max_bytes, this->_wal_follow_poll_interval_usec,
		this->_wal_follow_batch_delay_usec, follow_generation);
	this->_wal_follower_thread = t;
	this->_wal_follower_source = source_key;
	log_notice("starting continuous replication follower (source=%s, max_batches=%llu, max_bytes=%llu, poll=%dus, batch_delay=%dus)",
		source_key.c_str(), (unsigned long long)this->_wal_follow_max_batches,
		(unsigned long long)this->_wal_follow_max_bytes, this->_wal_follow_poll_interval_usec,
		this->_wal_follow_batch_delay_usec);
	t->trigger(h);
	return 0;
}

int cluster::_shift_node_state(string node_key, state old_state, state new_state) {
	log_notice("shifting node_state (node_key=%s, old_state=%s, new_state=%s)", node_key.c_str(), cluster::state_cast(old_state).c_str(), cluster::state_cast(new_state).c_str());

	if (node_key == this->_node_key) {
		// nothing to do?
	} else {
		// TODO: queue failover if we need
	}

	return 0;
}

/**
 *	[node] shift node role (and partition)
 *
 *	assumes that node_map and node_partition_map is already write locked
 */
string cluster::_partition_binding_for(int partition) {
	int hint = 0;
	int virt = 0;
	string resolver = "unknown";
	if (this->_key_resolver != NULL) {
		resolver = key_resolver::type_cast(this->_key_resolver->get_type());
		key_resolver_modular* m = dynamic_cast<key_resolver_modular*>(this->_key_resolver);
		if (m != NULL) {
			hint = m->get_hint();
			virt = m->get_virtual();
		}
	}
	ostringstream b;
	b << "v1 partition=" << partition << " partitions=" << this->_node_partition_map.size()
		<< " size=" << this->_partition_size << " hash=" << storage::hash_algorithm_cast(this->_key_hash_algorithm)
		<< " resolver=" << resolver << " hint=" << hint << " virtual=" << virt;
	return b.str();
}

int cluster::_shift_node_role(string node_key, role old_role, int old_partition, role new_role, int new_partition) {
	log_notice("shifting node_role (node_key=%s, old_role=%s, old_partition=%d, new_role=%s, new_partition=%d)", node_key.c_str(), cluster::role_cast(old_role).c_str(), old_partition, cluster::role_cast(new_role).c_str(), new_partition);

	if (node_key != this->_node_key) {
		// we do not have to care about other nodes (maybe?)
		return 0;
	}
	// D1: only the partition master deletes an expired entry when a read
	// finds it; a replica only hides it (its own clock must not change its
	// data outside the replication history).
	this->_storage->set_lazy_expiry_delete(new_role == role_master);
	if (new_role != role_master) {
		this->_master_epoch_advanced = false;
	}
	if (new_role != role_master && this->_promotion_refused) {
		log_notice("promotion refusal lifted: no longer a master (new_role=%s)", cluster::role_cast(new_role).c_str());
		this->_promotion_refused = false;
	}
	// decision 2026-10-08: flared refuses, on its own, to act as a master
	// over a copy it knows is not fit (the operator classifies by reason and
	// aborts such a commit; this is the last line if the state changed after
	// that check). No new source epoch is started over it; reads and writes
	// for its partitions fail (pre_proxy_read / pre_proxy_write).
	if (new_role == role_master && old_role != role_master && this->_storage != NULL) {
		string why;
		if (this->_storage->promotion_forbidden(why)) {
			this->_promotion_refused_why = why;
			this->_promotion_refused = true;
			log_err("CRITICAL: PROMOTION REFUSED by this node: %s — it serves no reads or writes as master until the map takes the role away", why.c_str());
			return 0;
		}
	}
	// restore provenance (restore-isolated 5): a RESTORED copy of another
	// partition or routing layout — or one that cannot show which — never
	// serves as this partition's master; also when a master is moved to
	// another partition (a live copy is only re-bound)
	if (new_role == role_master && (old_role != role_master || old_partition != new_partition) && this->_storage != NULL) {
		string why;
		const string want = this->_partition_binding_for(new_partition);
		const int b = this->_storage->check_partition_binding(want, true, why);
		if (b != 0) {
			this->_promotion_refused_why = (b < 0 ? string("the partition binding could not be checked: ") : string("")) + why;
			this->_promotion_refused = true;
			log_err("CRITICAL: PROMOTION REFUSED by this node: %s — it serves no reads or writes as master until the map takes the role away", this->_promotion_refused_why.c_str());
			return 0;
		}
	}
	if (new_role == role_proxy) {
		// we do not have to care about anything in this case, too (maybe?)
		return 0;
	}

	// proxy -> slave or master: requesting reconstruction
	// we intentionally do not truncate current database here (for safe)
	// if user *really* want to reconstruct database, they can use "flush_all" op
	// NOTE: the RocksDB reconstruction path (handler_reconstruction) now
	// truncates its local storage before a FULL DUMP so deletions on the
	// source propagate (otherwise a long-down replica would resurrect
	// deleted keys). tch/tcb keep the legacy merge behavior. This comment
	// still holds here: the truncate is done in the handler, not at this
	// dispatch point.
	// Our own broadcast state as just applied to the node map (this branch
	// only runs for node_key == this->_node_key). The operator (index
	// server) decides state: it assigns a freshly-recreated designated
	// master directly to state=active when its data is authoritative (e.g.
	// P0 on a persistent volume), and only uses state=prepare for a node
	// that must reconstruct from a live source (scale-out P1+). Matching the
	// Lean model (FlaredNode.lean): "assigned master with state active ->
	// instant, no reconstruction".
	cluster::state my_state = state_prepare;
	{
		node_map::iterator me = this->_node_map.find(node_key);
		if (me != this->_node_map.end()) {
			my_state = me->second.node_state;
		}
	}

	// Fix A (repl_last_lsn / sequence-space inversion): a node promoted TO
	// master may carry a repl_last_lsn cursor seeded from a FORMER master's
	// sequence space during its own past full-dump reconstruction
	// (handler_reconstruction seeds the cursor from the SOURCE's latest_lsn,
	// not from records written locally). That cursor is meaningless in this
	// DB instance and can exceed this instance's own GetLatestSequenceNumber.
	// Once this node serves as master it advertises its OWN sequence, but
	// same-lineage slaves compare their (equally inflated) cursor against it
	// and wrongly conclude the master is "not newer" (#14 truncate-skip) or
	// "lsn_ahead" (op_repl_sync_wal), stranding themselves in Prepare forever
	// (observed live on dev: master repl_last_lsn=273 vs latest_seq=42).
	// Two RocksDB instances never share a sequence space, so WAL-incremental
	// across a master change was never sound; mint a fresh master_id here so
	// same-lineage slaves see a clean lineage break (master_id_mismatch) and
	// take a correct full dump. The #14 empty-master guard is untouched: a
	// genuinely empty source still refuses to be a truncate source
	// (peer_latest_lsn == 0), so this does not reopen the empty-master cascade.
	// These accessors are virtual on the base storage (non-RocksDB backends
	// return 0, so the guard is a no-op there); we deliberately avoid pulling
	// the RocksDB headers into cluster.cc.
	if (new_role == role_master && old_role != role_master && this->_storage != NULL) {
		// SOURCE EPOCH (SAF-10, design §3.1): this node's history stops being
		// a continuation of the one its followers were reading — its sequence
		// space is its own DB's, unrelated to the previous master's. Advance
		// the epoch UNCONDITIONALLY here, before the narrower cursor check
		// below: master_id alone cannot carry this, because the check below
		// only fires when the cursor exceeds our own sequence, so a
		// snapshot-rebuilt replica (cursor == checkpoint sequence) would keep
		// the old token over an unrelated sequence space.
		// Once per master tenure: the diff shift (slave -> master) and a
		// still-pending boot shift (proxy -> master) of the SAME map, or a
		// boot shift retried on every broadcast while no reconstruction
		// source exists, each advanced it (rc68: epoch 7, 8 in one map
		// application). One tenure is one history; a second token only
		// forces the followers of the first to rebuild again.
		const int continued = this->_master_epoch_advanced ? 0
			: this->_storage->history_on_promotion(new_partition, this->_node_key, this->_applying_map_version);
		if (this->_master_epoch_advanced) {
			log_notice("promotion: the source epoch was already advanced for this master tenure — not advanced again", 0);
		} else if (continued == 1) {
			// ordered handover with history continuation: the epoch, master_id
			// and cursor prepared before this map were committed together
			log_notice("promotion: the prepared history of the ordered handover was committed (the remaining replicas continue it)", 0);
			this->_master_epoch_advanced = true;
		} else if (this->_storage->advance_source_epoch("promotion") < 0) {
			// Fail closed: the storage marks its generations unavailable and
			// every replication path refuses on that, rather than this node
			// serving a new history under the previous identity.
			log_err("promotion: could not advance the source epoch -> replication is UNAVAILABLE on this node until it can be persisted", 0);
		} else {
			this->_master_epoch_advanced = true;
		}
		uint64_t cursor = this->_storage->get_repl_last_lsn();
		uint64_t seq = this->_storage->get_latest_sequence_number();
		if (cursor > seq) {
			log_warning("promotion to master with replication cursor ahead of own sequence (repl_last_lsn=%llu > latest_sequence_number=%llu): cursor belongs to a former master's sequence space. Minting fresh master_id so same-lineage slaves take a clean full dump instead of stranding on lsn_ahead / #14 truncate-skip.",
				(unsigned long long)cursor, (unsigned long long)seq);
			this->_storage->regenerate_master_id();
			this->_storage->set_repl_last_lsn(seq);
		}
	}

	// Active means the operator has declared this node's local data
	// authoritative / in-sync. Reconstructing anyway is not just wasteful:
	// it picks a source from the churning ring (possibly the wrong
	// partition's master), the dump contributes nothing or wrong data, the
	// Active->Ready transition is rejected, and connect-failure
	// deactivation amplifies churn until data is lost. So skip
	// reconstruction entirely for an Active assignment (both master and
	// slave) and keep the local data as-is.
	if (my_state == state_active) {
		if (new_role == role_master && old_role == role_proxy) {
			log_notice("assigned master with state active — skipping reconstruction (operator designated this node the source of truth; local data is authoritative)", 0);
			return 0;
		}
		if (new_role == role_slave) {
			log_notice("assigned slave with state active — skipping reconstruction (operator declared this node in-sync per the node map)", 0);
			return 0;
		}
	}

	log_debug("creating reconstruction thread(s)... (type=%s)", cluster::role_cast(new_role).c_str());
	if (new_role == role_master && old_role == role_proxy) {
		int partition_size = this->_node_partition_map.size() + this->_node_partition_prepare_map.size();
		log_debug("partition_size: %d", partition_size);
		for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
			log_debug("node_key: %s, node_role=%s, node_state=%s", it->first.c_str(), cluster::role_cast(it->second.node_role).c_str(), cluster::state_cast(it->second.node_state).c_str());
			if (it->first == node_key || it->second.node_role != role_master || it->second.node_state != state_active) {
				continue;
			}
			log_debug("determined reconstruction source node (node_key=%s, partition=%d, new_role=%s, new_partition=%d)", it->first.c_str(), it->second.node_partition, cluster::role_cast(new_role).c_str(), new_partition);

			pthread_mutex_lock(&this->_mutex_master_reconstruction);
			this->_master_reconstruction++;
			pthread_mutex_unlock(&this->_mutex_master_reconstruction);

			shared_thread t = this->_other_thread_pool->get(thread_pool::thread_type_reconstruction);
			string node_server_name;
			int node_server_port = 0;
			this->from_node_key(it->first, node_server_name, node_server_port);
			handler_reconstruction* h = new handler_reconstruction(
				t,
				this,
				this->_storage,
				node_server_name,
				node_server_port,
				new_partition,
				partition_size,
				new_role,
				this->get_reconstruction_interval(),
				this->_get_reconstruction_bwlimit_for_new_partition(this->_node_partition_map.size())
			);
			t->trigger(h);
		}
		pthread_mutex_lock(&this->_mutex_master_reconstruction);
		log_notice("master reconstruction started (n=%d)", this->_master_reconstruction);
		pthread_mutex_unlock(&this->_mutex_master_reconstruction);
	} else if (new_role == role_slave) {
		// ANY shift into slave/prepare needs a resync, not just proxy->slave.
		// The operator demotes masters to slaves routinely (duplicate-master
		// repair after a leader handover, failover flip-back); legacy flare
		// only ever produced proxy->slave here, so a demoted ex-master in
		// prepare used to fall through with NO reconstruction and sit there
		// forever (observed live). The ex-master's data may also contain
		// keys deleted on the new master, so the gated truncate + dump in
		// handler_reconstruction is exactly the right resync.
		string master_node_key = "";
		int partition_size = this->_node_partition_map.size();
		if (this->_node_partition_map.count(new_partition) > 0) {
			master_node_key = this->_node_partition_map[new_partition].master.node_key;
			log_debug("determined reconstruction source node (type=active master_node_key=%s)", master_node_key.c_str());
		} else if (this->_node_partition_prepare_map.count(new_partition) > 0) {
			master_node_key = this->_node_partition_prepare_map[new_partition].master.node_key;
			log_debug("determined reconstruction source node (type=prepare master_node_key=%s)", master_node_key.c_str());
			partition_size += this->_node_partition_prepare_map.size();
		} else {
			log_err("could not find reconstruction source node (node_key=%s, new_role=%s, new_partition=%d) -> deactivating node", node_key.c_str(), cluster::role_cast(new_role).c_str(), new_partition);
			this->deactivate_node();
			return -1;
		}
		
		shared_thread t = this->_other_thread_pool->get(thread_pool::thread_type_reconstruction);
		string node_server_name;
		int node_server_port = 0;
		this->from_node_key(master_node_key, node_server_name, node_server_port);
		handler_reconstruction* h = new handler_reconstruction(t, this, this->_storage, node_server_name, node_server_port, new_partition, partition_size, new_role, this->get_reconstruction_interval(), this->get_reconstruction_bwlimit());
		t->trigger(h);
	} else {
		// Transition-matrix guard: every remaining combination reaches here
		// (e.g. master assigned from a non-proxy role while in prepare).
		// Today's operator never produces one, but two production
		// incidents were exactly "a transition no branch handled, parked
		// in prepare forever" — if a new combination ever appears, say so
		// instead of silently doing nothing.
		if (my_state == state_prepare) {
			log_warning("unhandled role shift while in prepare (old_role=%s -> new_role=%s, partition=%d) — no reconstruction was dispatched; this node will NOT activate on its own", cluster::role_cast(old_role).c_str(), cluster::role_cast(new_role).c_str(), new_partition);
		}
	}

	return 0;
}

/**
 *	see if a proxy-marked request originated inside THIS cluster.
 *
 *	True when at least one node on the request's proxy list exists in our
 *	node map. A request whose proxy list names no node we know (typically
 *	cluster replication from another cluster, which forwards each op with
 *	the SOURCE cluster's hop list attached) must not get final-delivery
 *	treatment here: its marks describe a foreign topology.
 */
bool cluster::_is_partition_master_sender(op_proxy_write* op, int partition, const string& prepare_master) {
	vector<string> proxy = op->get_proxy();
	if (proxy.empty()) {
		return false;
	}
	const string sender = proxy.back();
	if (!prepare_master.empty() && sender == prepare_master) {
		return true;
	}
	bool r = false;
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	node_map::iterator it = this->_node_map.find(sender);
	if (it != this->_node_map.end() && it->second.node_role == role_master && it->second.node_partition == partition) {
		r = true;
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);
	return r;
}

bool cluster::is_forward_target_master(storage::entry& e, const string& node_key) {
	partition p;
	bool is_prepare;
	if (this->_determine_partition(e, p, false, is_prepare) < 0) {
		// an empty map, or no entry for the key's partition: nobody is known to be
		// the master, so nothing is sent (an rc81 receiver would apply a pre as a
		// replica's copy, L4). The sender routes it again (a skipped pre) or the
		// client hears the error (a pre that may have been sent).
		return false;
	}
	return p.master.node_key == node_key;
}

bool cluster::_is_local_proxy_request(op_proxy_write* op) {
	if (!op->is_proxy_request()) {
		return false;
	}
	vector<string> proxy = op->get_proxy();
	bool known = false;
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	for (vector<string>::iterator it = proxy.begin(); it != proxy.end(); it++) {
		if (this->_node_map.count(*it) > 0) {
			known = true;
			break;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);
	return known;
}

int cluster::enqueue_retry_ms = 2000;

int cluster::reroute_skipped_noreply_write(shared_queue_proxy_write q) {
	storage::entry& e = q->get_entry();
	const int attempt = q->incr_reroutes();
	if (attempt > 5) {
		log_err("noreply write LOST: routed again 5 times, its master kept turning proxy (key=%s)", e.key.c_str());
		return -1;
	}
	q->set_skipped(false);
	const uint64_t deadline = monotonic_ms() + (this->_master_wait_ms > 0 ? (uint64_t)this->_master_wait_ms : 0);
	for (;;) {
		const uint64_t generation = this->get_map_generation();
		partition p;
		bool is_prepare;
		bool resolved = this->_determine_partition(e, p, false, is_prepare) >= 0;
		// an unresolved partition (empty map, no entry for the key) waits for the
		// next map like a partition with no master, bounded by W
		if (resolved && !p.master.node_key.empty()) {
			// to the master in force — this node itself included (its own
			// port: applied there as a write from a node of this cluster)
			log_notice("noreply forward was not sent (its destination is a proxy now) -> queued to %s (key=%s, attempt %d)", p.master.node_key.c_str(), e.key.c_str(), attempt);
			if (this->_enqueue(q, p.master.node_key, e.get_key_hash_value(this->_proxy_hash_algorithm), false) < 0) {
				log_err("noreply write LOST: could not be queued to %s (key=%s)", p.master.node_key.c_str(), e.key.c_str());
				return -1;
			}
			return 0;
		}
		// no master (a handover's demote step), or no partition: wait for a map with one (W)
		if (monotonic_ms() >= deadline || !this->wait_map_change(generation, deadline)) {
			log_err("noreply write LOST: no %s for its partition within %d msec (key=%s)", resolved ? "master" : "partition", this->_master_wait_ms, e.key.c_str());
			return -1;
		}
	}
}

int cluster::_enqueue(shared_thread_queue q, string node_key, int key_hash, bool sync) {
	// pre or post is fixed here, before any thread sees the item
	if (q->get_ident() == "proxy_write") {
		shared_queue_proxy_write w = boost::dynamic_pointer_cast<queue_proxy_write, thread_queue>(q);
		if (w) {
			w->freeze_forward_kind();
			if (w->get_forward_kind() == op::forward_pre) {
				// counted toward this destination from now until its outcome
				// is settled (stats proxy_pre_in_flight[node_key])
				w->track_pre_in_flight(node_key);
			}
		}
	}
	log_debug("enqueue (ident=%s, node_key=%s, key_hash=%d)", q->get_ident().c_str(), node_key.c_str(), key_hash);

	// A forwarding thread found in the active map may be ending (its handler
	// returned: the queue is closed) or already reused for another handler.
	// It does not take the forward (review 2026-10-13, finding 2), but the
	// destination is still there: look the thread up again — the ended one
	// leaves the map when it is cleaned and a new one is started for the
	// destination — for a bounded time instead of dropping the forward
	// (local kind 2026-10-28: one forward lost this way at load start sent
	// the replica to a full rebuild).
	const int retry_ms = 10;
	const int retry_limit = cluster::enqueue_retry_ms / retry_ms;
	for (int attempt = 0; ; attempt++) {
		shared_thread t;
		unsigned int t_id = 0;		// the id the thread had in the map copy it was found in
		if (this->_get_proxy_thread(node_key, key_hash, t, t_id) < 0) {
			return -1;
		}

		if (sync) {
			q->sync_ref();
		}
		const int r = t->enqueue(q, this->_max_total_thread_queue, t_id);
		if (r == 0) {
			if (attempt > 0) {
				log_notice("enqueue to %s succeeded after %d retr%s (the thread found first was ending or reused)", node_key.c_str(), attempt, attempt == 1 ? "y" : "ies");
			}
			return 0;
		}
		if (sync) {
			q->sync_unref();
		}
		if (r != -2 || attempt >= retry_limit) {
			log_warning("enqueue failed (%s) [node_key=%s, attempts=%d]", r == -2 ? "the thread is exiting or was reused" : "the total queue limit", node_key.c_str(), attempt + 1);
			return -1;
		}
		usleep(retry_ms * 1000);
	}
}

int cluster::_enqueue(shared_thread_queue q, thread_pool::thread_type type, bool sync) {
	log_debug("enqueue (ident=%s, thread_type=%d)", q->get_ident().c_str(), type);

	shared_thread t;
	thread_pool::local_map m = this->_other_thread_pool->get_active(type);
	thread_pool::local_map::iterator it = m.begin();
	if (it == m.end()) {
		return -1;
	}
	t = it->second;
	const unsigned int t_id = it->first;

	if (sync) {
		q->sync_ref();
	}
	if (t->enqueue(q, 0, t_id) < 0) {
		log_warning("enqueue failed (the thread is exiting or was reused)", 0);
		if (sync) {
			q->sync_unref();
		}
		return -1;
	}

	return 0;
}

/**
 *	broadcast thread_queue to all node servers
 *	
 *	[notice] all threads receive same thread_queue object
 */
int cluster::_broadcast(shared_thread_queue q, bool sync, vector<string> prior_node_key, string exclude_node_key) {
	log_debug("broadcasting queue [ident=%s]", q->get_ident().c_str());

	// handle prior node key first
	if (prior_node_key.size() > 0) {
		bool sync_for_proior_nodes = false;
		pthread_rwlock_rdlock(&this->_mutex_node_map);
		for (vector<string>::iterator it = prior_node_key.begin(); it != prior_node_key.end(); it++) {
			string p = *it;
			if (exclude_node_key == p) {
				log_notice("node key = %s skip enqueue", exclude_node_key.c_str());
				continue;
			}

			log_notice("prior node key = %s -> process target node first w/ sync mode", p.c_str());
			thread_pool::local_map m = this->_other_thread_pool->get_active(this->_node_map[p].node_thread_type);

			int n = 0;
			for (thread_pool::local_map::iterator it_local = m.begin(); it_local != m.end(); it_local++) {
				if (it_local->second->is_myself()) {
					log_warning("thread is myself -> skip enqueue (<- will cause dead lock) (id=%d, thread_id=%d)", it_local->first, it_local->second->get_thread_id());
					continue;
				}
				q->sync_ref();
				if (it_local->second->enqueue(q, 0, it_local->first) < 0) {
					log_warning("enqueue failed (the thread is exiting or was reused)", 0);
					q->sync_unref();
					continue;
				}
				log_debug("  -> enqueue (id=%d)", it_local->first);
				n++;

				// only 1 queue for each node
				break;
			}
			if (n > 0) {
				sync_for_proior_nodes = true;
			}
		}
		pthread_rwlock_unlock(&this->_mutex_node_map);
		if (sync_for_proior_nodes) {
			q->sync();
		}
	}

	// TODO: see if thread is myself or not to avoid dead locks
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		if (exclude_node_key == it->first) {
			log_notice("node key = %s skip enqueue", exclude_node_key.c_str());
			continue;
		}
		thread_pool::local_map m = this->_other_thread_pool->get_active(it->second.node_thread_type);
		for (thread_pool::local_map::iterator it_local = m.begin(); it_local != m.end(); it_local++) {
			if (sync) {
				q->sync_ref();
			}
			if (it_local->second->enqueue(q, 0, it_local->first) < 0) {
				log_warning("enqueue failed (the thread is exiting or was reused)", 0);
				if (sync) {
					q->sync_unref();
				}
				continue;
			}
			log_debug("  -> enqueue (id=%d)", it_local->first);

			// only 1 queue for each node
			break;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_node_map);

	if (sync) {
		q->sync();
	}

	return 0;
}

/**
 *	save node variables
 *  Note that this function doesn't acquire the lock for this->_node_map.
 */
int cluster::_save() {
	if (this->_coordinator == NULL) {
		log_err("coordinator not initialized", 0);
		return -1;
	}

	pthread_mutex_lock(&this->_mutex_serialization);
	this->_increment_node_map_version();

	ostringstream oss;
	// creating scope to destroy xml_oarchive object before ostringstream::close();
	{
		boost::archive::xml_oarchive oa(oss);
		oa << boost::serialization::make_nvp("version", (const uint64_t&)this->_node_map_version);
		oa << boost::serialization::make_nvp("node_map", (const node_map&)this->_node_map);
		oa << boost::serialization::make_nvp("thread_type", (const int&)this->_thread_type);
	}

	string flare_xml = oss.str();
	if (this->_coordinator->store_state(flare_xml) < 0) {
		log_err("failed to store node variables", 0);
		pthread_mutex_unlock(&this->_mutex_serialization);
		return -1;
	}

	pthread_mutex_unlock(&this->_mutex_serialization);
	return 0;
}

/**
 *	load node variables
 *  Note that this function doesn't acquire the lock for this->_node_map.
 */
int cluster::_load(bool update_monitor) {
	if (this->_coordinator == NULL) {
		log_err("coordinator not initialized", 0);
		return -1;
	}

	map<string, node> preserved_node_map = this->_node_map;

	pthread_mutex_lock(&this->_mutex_serialization);
	string flare_xml;
	if (this->_coordinator->restore_state(flare_xml) < 0) {
		pthread_mutex_unlock(&this->_mutex_serialization);
		log_err("failed to restore state", 0);
		return -1;
	}
	if (!flare_xml.empty()) {
		try {
			istringstream iss(flare_xml);
			boost::archive::xml_iarchive ia(iss);
			ia >> boost::serialization::make_nvp("version", this->_node_map_version);
			ia >> boost::serialization::make_nvp("node_map", this->_node_map);
			ia >> boost::serialization::make_nvp("thread_type", this->_thread_type);
		} catch (boost::archive::archive_exception& e) {
			try {
				istringstream iss(flare_xml);
				boost::archive::xml_iarchive ia(iss);
				this->_node_map_version = 0;
				ia >> boost::serialization::make_nvp("node_map", this->_node_map);
				ia >> boost::serialization::make_nvp("thread_type", this->_thread_type);
			} catch (boost::archive::archive_exception& e) {
				pthread_mutex_unlock(&this->_mutex_serialization);
				log_err("invalid XML format", 0);
				return -1;
			}
		}
	}

	// sanity check
	for (node_map::const_iterator it_node = this->_node_map.begin();
			 it_node != this->_node_map.end();
			 ++it_node) {
		if (it_node->second.node_thread_type >= this->_thread_type) {
			pthread_mutex_unlock(&this->_mutex_serialization);
			log_err("node %s has a thread_type (%d) greater or equal to the global thread_type value (%d)",
							it_node->first.c_str(),
							it_node->second.node_thread_type,
							this->_thread_type);
			return -1;
		}
	}

	pthread_mutex_unlock(&this->_mutex_serialization);

	if (update_monitor) {
		// kill monitoring threads
		for (node_map::iterator it = preserved_node_map.begin(); it != preserved_node_map.end(); it++) {
			if (this->_node_map.count(it->first) == 0) {
				thread_pool::local_map m = this->_other_thread_pool->get_active(it->second.node_thread_type);
				for (thread_pool::local_map::iterator tit = m.begin(); tit != m.end(); tit++) {
					log_notice("killing monitoring thread(s)... (node_thread_type=%d, thread_id=%d)",
										 it->second.node_thread_type, tit->second->get_id());
					tit->second->set_state("killed");
					tit->second->shutdown(true, false);
				}
			}
		}

		// create monitoring threads
		for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
			if (preserved_node_map.count(it->first) == 0) {
				shared_thread t = this->_other_thread_pool->get(it->second.node_thread_type);
				handler_monitor* h = new handler_monitor(t, this, it->second.node_server_name, it->second.node_server_port);
				h->set_monitor_threshold(this->_monitor_threshold);
				h->set_monitor_interval(this->_monitor_interval);
				h->set_monitor_read_timeout(this->_monitor_read_timeout);
				t->trigger(h);
			}
		}
	}

	return 0;
}

void cluster::_update() {
	log_notice("updating node partition map", 0);

	pthread_rwlock_wrlock(&this->_mutex_node_map);
	pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	if (this->_load() < 0) {
		log_warning("failed to load nodemap", 0);
	} else {
		this->_reconstruct_node_partition(false);
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);
	pthread_rwlock_unlock(&this->_mutex_node_map);
}

/**
 *	reconstruct node partition map from current node map
 */
int cluster::_reconstruct_node_partition(bool lock) {
	int r = 0;

	if (lock) {
		pthread_rwlock_rdlock(&this->_mutex_node_map);
		pthread_rwlock_wrlock(&this->_mutex_node_partition_map);
	}

	log_notice("reconstructing node partition map... (from %d entries in node map)", this->_node_map.size());

	node_partition_map npm;
	node_partition_map nppm;

	const in_addr_t network_addr = util::inet_addr(this->_server_name.c_str(), this->_proxy_prior_netmask);
	log_debug("network address (myself): %u", network_addr);

	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		// master (1st path)
		node& n = it->second;
		if (n.node_role != role_master) {
			continue;
		}
		if (n.node_state == state_down) {
			// this means that we should preserve this partition (even if it's empty)
			if (npm[n.node_partition].master.node_key.empty()) {
				npm[n.node_partition].master.node_key = "";
				npm[n.node_partition].master.node_balance = 0;
				log_notice("role is master but state is down -> preserve as empty partition (node_key=%s, partition=%d)", it->first.c_str(), n.node_partition);
				continue;
			}
		}

		string node_key = it->first;
		log_debug("node_key: %s%s", node_key.c_str(), node_key == this->_node_key ? " (myself)" : "");

		try {
			if (n.node_partition < 0) {
				throw "node partition is inconsistent (role=master but have no partition)";
			}

			if (n.node_state == state_active) {
				if (npm[n.node_partition].master.node_key.empty() == false) {
					throw "master is already set, cannot overwrite";
				}
				npm[n.node_partition].master.node_key = node_key;
				npm[n.node_partition].master.node_balance = n.node_balance;

				for (int i = 0; i < n.node_balance; i++) {
					npm[n.node_partition].balance.push_back(node_key);
				}
				npm[n.node_partition].index[node_key] = true;

				log_debug("master node added (node_key=%s, partition=%d, balance=%d)", node_key.c_str(), n.node_partition, n.node_balance);

				if (this->_proxy_prior_netmask == 0) {
					continue;
				}
				const in_addr_t addr = util::inet_addr(n.node_server_name.c_str(), this->_proxy_prior_netmask);
				log_debug("master network address %s:%u", node_key.c_str(), addr);
				if (network_addr == addr) {
					for (int i = 0; i < n.node_balance; i++) {
						npm[n.node_partition].prior_balance.push_back(node_key);
					}
				}
			} else if (n.node_state == state_prepare || n.node_state == state_ready) {
				if (nppm[n.node_partition].master.node_key.empty() == false) {
					throw "master (prepare) is already set, cannot overwrite";
				}
				nppm[n.node_partition].master.node_key = node_key;
				nppm[n.node_partition].master.node_balance = n.node_balance;

				for (int i = 0; i < n.node_balance; i++) {
					nppm[n.node_partition].balance.push_back(node_key);
				}
				nppm[n.node_partition].index[node_key] = true;

				log_debug("master (prepare) node added (node_key=%s, partition=%d, balance=%d)", node_key.c_str(), n.node_partition, n.node_balance);
			}
		} catch (const char* e) {
			log_err("%s [node_key=%s, state=%d, role=%d, partition=%d]", e, node_key.c_str(), n.node_state, n.node_role, n.node_partition);
			r = -1;
		}
	}

	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		// slave (2nd path)
		node& n = it->second;
		if (n.node_role != role_slave || n.node_state == state_down) {
			continue;
		}

		string node_key = it->first;
		try {
			if (n.node_partition < 0) {
				throw "node partition is inconsistent (role=slave but have no partition)";
			}

			partition_node pn;
			if (n.node_state == state_active) {
				pn.node_key = node_key;
				pn.node_balance = n.node_balance;
			} else {
				pn.node_key = node_key;
				pn.node_balance = 0;		// should be always 0 for safe
			}

			if (npm.count(n.node_partition) > 0) {
				npm[n.node_partition].slave.push_back(pn);
				for (int i = 0; i < pn.node_balance; i++) {
					npm[n.node_partition].balance.push_back(node_key);
				}
				npm[n.node_partition].index[node_key] = true;

				if (this->_proxy_prior_netmask == 0) {
					continue;
				}
				const in_addr_t addr = util::inet_addr(n.node_server_name.c_str(), this->_proxy_prior_netmask);
				log_debug("network address %s:%u", node_key.c_str(), addr);
				if (network_addr == addr) {
					for (int i = 0; i < pn.node_balance; i++) {
						npm[n.node_partition].prior_balance.push_back(node_key);
					}
				}
			} else if (nppm.count(n.node_partition) > 0) {
				nppm[n.node_partition].slave.push_back(pn);
				for (int i = 0; i < pn.node_balance; i++) {
					nppm[n.node_partition].balance.push_back(node_key);
				}
				nppm[n.node_partition].index[node_key] = true;
			} else {
				throw "no node partition for this slave";
			}
		} catch (const char *e) {
			log_err("%s [node_key=%s, state=%d, role=%d, partition=%d]", e, node_key.c_str(), n.node_state, n.node_role, n.node_partition);
			r = -1;
		}
	}

	// check and log node partition map consistency
	try {
		int n = 0;
		log_notice("node partition map:", 0);
		for (node_partition_map::iterator it = npm.begin(); it != npm.end(); it++) {
			if (it->first > n) {
				n = it->first;
			}
			log_notice("%d: master (node_key=%s, node_balance=%d)", it->first, it->second.master.node_key.c_str(), it->second.master.node_balance);

			int m = 0;
			for (vector<partition_node>::iterator it_slave = it->second.slave.begin(); it_slave != it->second.slave.end(); it_slave++) {
				log_notice("%d: slave[%d] (node_key=%s, node_balance=%d)", it->first, m, it_slave->node_key.c_str(), it_slave->node_balance);
				m++;
			}
		}
		if (npm.size() > 0 && (n+1) != static_cast<int>(npm.size())) {
			log_err("possibly missing partition (partition=%d, size=%d)", n, npm.size());
			throw -1;
		}

		n = 0;
		log_notice("node partition map (prepare):", 0);
		if (nppm.size() > 1) {
			log_err("more than 1 partition prepare map -> something is seriously going wrong", 0);
			throw -1;
		}

		for (node_partition_map::iterator it = nppm.begin(); it != nppm.end(); it++) {
			if (it->first != static_cast<int>(npm.size())) {
				// allow only 1 and next partition
				log_err("invalid partition [%d] for partition prepare map -> something is seriously going wrong", it->first);
				throw -1;
			}

			log_notice("%d(prepare): master (node_key=%s, node_balance=%d)", it->first, it->second.master.node_key.c_str(), it->second.master.node_balance);

			int m = 0;
			for (vector<partition_node>::iterator it_slave = it->second.slave.begin(); it_slave != it->second.slave.end(); it_slave++) {
				log_notice("%d(prepare): slave[%d] (node_key=%s, node_balance=%d)", it->first, m, it_slave->node_key.c_str(), it_slave->node_balance);
				m++;
			}
		}
	} catch (int e) {
		if (lock) {
			pthread_rwlock_unlock(&this->_mutex_node_partition_map);
			pthread_rwlock_unlock(&this->_mutex_node_map);
		}
		return -1;
	}

	this->_node_partition_map = npm;
	this->_node_partition_prepare_map = nppm;

	// every node map change ends here: tell the external follower registry
	// whether this node is a partition master now (a promotion starts the
	// untouched clock of its followers; a demotion hides their series)
	{
		node_map::iterator me = this->_node_map.find(this->_node_key);
		const bool master_now = me != this->_node_map.end() && me->second.node_role == role_master && me->second.node_partition >= 0;
		// the version of the map being installed (a retiring master binds to the map that demoted it)
		external_follower_registry::instance().note_master(master_now, time(NULL),
			master_now && me->second.node_state == state_active ? me->second.node_partition : -1,
			this->_applying_map_version);
	}

	if (lock) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		pthread_rwlock_unlock(&this->_mutex_node_map);
	}

	return r;
}

/**
 *	check if node balance is valid
 *
 *	caller *should* lock node_map in advance
 */
int cluster::_check_node_balance(string node_key, int node_balance) {
	int n = 0;
	if (node_balance < 0) {
		log_warning("node_balance is negative (node_key=%s, node_balance=%d)", node_key.c_str(), node_balance);
		return -1;
	}
	if (this->_node_map.count(node_key) == 0) {
		log_warning("no such node (node_key=%s)", node_key.c_str());
		return -1;
	}
	int node_partition = this->_node_map[node_key].node_partition;
	if (node_partition < 0) {
		log_warning("node_partition is invalid -> cannot check (node_partition=%d)", node_partition);
		return -1;
	}

	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		if (it->first == node_key) {
			n += node_balance;
		} else if (it->second.node_partition == node_partition) {
			n += it->second.node_balance;
		}
	}

	if (n == 0) {
		log_warning("node_balance is invalid (this will cause zero-sum-balance) (node_key=%s, node_partition=%d, node_balance=%d)", node_key.c_str(), node_partition, node_balance);
		return -1;
	}

	return 0;
}

/**
 *	check if given node partition is valid for new slave
 *
 *	caller *should* lock node_map in advance
 */
int cluster::_check_node_partition(int node_partition, bool& preparing) {
	if (node_partition < 0) {
		log_warning("node_partition is negative (node_partition=%d)", node_partition);
		return -1;
	}

	for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
		if (it->second.node_role != role_master || it->second.node_state == state_down) {
			continue;
		}
		if (it->second.node_partition == node_partition) {
			preparing = it->second.node_state == state_active ? false : true;
			return 0;
		}
	}

	return -1;
}

/**
 *	check if given node partition is valid for new partition
 *
 *	caller *should* lock node_map in advance
 */
int cluster::_check_node_partition_for_new(int node_partition, bool& preparing) {
	if (node_partition > static_cast<int>(this->_node_partition_map.size()) || node_partition < 0) {
		log_warning("node_partition should be %d or less than it, and positive (given node_partition=%d) (currently only next partition or replacing down master node is allowed)", this->_node_partition_map.size(), node_partition);
		return -1;
	}

	if (node_partition == static_cast<int>(this->_node_partition_map.size())) {
		// see if we already have one
		for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
			if (it->second.node_role == role_master && it->second.node_partition == node_partition) {
				log_warning("already have same node partition (node_key=%s, node_state=%d, node_partition=%d)", it->first.c_str(), node_partition, it->second.node_state);
				return -1;
			}
		}
		preparing = true;
	} else {
		for (node_map::iterator it = this->_node_map.begin(); it != this->_node_map.end(); it++) {
			if (it->second.node_role == role_master && it->second.node_partition == node_partition) {
				if (it->second.node_state == state_down) {
					log_notice("already have same node partition but state is down -> replacable (node_key=%s, node_state=%d, node_partition=%d)", it->first.c_str(), node_partition, it->second.node_state);
				} else {
					log_warning("already have same node partition (node_key=%s, node_state=%d, node_partition=%d)", it->first.c_str(), node_partition, it->second.node_state);
					return -1;
				}
			}
		}
		preparing = false;
	}

	return 0;
}

int cluster::_determine_partition(storage::entry& e, partition& p, bool check_prepare, bool& is_prepare) {
	pthread_rwlock_rdlock(&this->_mutex_node_partition_map);
	int n;
	is_prepare = false;
	try {
		if (this->_node_partition_map.size() <= 0) {
			log_warning("no partition is available", 0);
			throw -1;
		}

		int partition_size = this->_node_partition_map.size();
		if (check_prepare) {
			partition_size += this->_node_partition_prepare_map.size();
		}
		n = this->_key_resolver->resolve(e.get_key_hash_value(this->_key_hash_algorithm), partition_size);
		log_debug("determined partition (key=%s, n=%d)", e.key.c_str(), n);

		if (check_prepare) {
			if (this->_node_partition_prepare_map.count(n) > 0) {
				is_prepare = true;
				p = this->_node_partition_prepare_map[n];
			}
		}

		if (is_prepare == false) {
			if (this->_node_partition_map.count(n) == 0) {
				log_err("have no partition map for this key (key=%s, n=%d, size=%d)", e.key.c_str(), n, this->_node_partition_map.size());
				throw -1;
			}
			p = this->_node_partition_map[n];
		}
	} catch (int error) {
		pthread_rwlock_unlock(&this->_mutex_node_partition_map);
		return error;
	}
	pthread_rwlock_unlock(&this->_mutex_node_partition_map);

	return n;
}

string cluster::_get_partition_key(string key) {
	string::size_type m = key.find_first_of("{{");
	if (m == string::npos) {
		return key;
	}
	string::size_type n = key.find_first_of("}}", m+1);
	if (n == string::npos) {
		return key;
	}

	string s = key.substr(m+2, n-m-2);
	log_debug("found partition key (key=%s, partition_key=%s)", key.c_str(), s.c_str());

	return s;
}

int cluster::_get_proxy_thread(string node_key, int key_hash, shared_thread& t, unsigned int& t_id) {
	int thread_type = 0;
	pthread_rwlock_rdlock(&this->_mutex_node_map);
	if (this->_node_map.count(node_key) == 0) {
		pthread_rwlock_unlock(&this->_mutex_node_map);
		log_warning("no such node (node_key=%s)", node_key.c_str());
		return -1;
	}
	thread_type = this->_node_map[node_key].node_thread_type;
	pthread_rwlock_unlock(&this->_mutex_node_map);

	thread_pool::local_map m = this->_other_thread_pool->get_active(thread_type);
	if (static_cast<int>(m.size()) < this->_proxy_concurrency) {
		int i;
		for (i = 0; i < this->_proxy_concurrency - static_cast<int>(m.size()); i++) {
			shared_thread tmp = this->_other_thread_pool->get(thread_type);
			string node_server_name;
			int node_server_port = 0;
			this->from_node_key(node_key, node_server_name, node_server_port);
			handler_proxy* h = new handler_proxy(tmp, this, node_server_name, node_server_port);
			tmp->trigger(h, true, false);
		}
		m = this->_other_thread_pool->get_active(thread_type);
	}

	int index = key_hash % m.size();
	int i = 0;
	for (thread_pool::local_map::iterator it = m.begin(); it != m.end(); it++) {
		if (i == index) {
			t = it->second;
			t_id = it->first;
			return 0;
		}
		i++;
	}

	return -1;
}

shared_connection cluster::_open_index() {
	return this->_index_servers.size() > 1
		? this->_open_index_redundant()
		: this->_open_index_single_server();
}

/**
 * open index server with default connect_index_retry_limit count
 */
shared_connection cluster::_open_index_single_server() {
	index_server server = this->_index_servers.front();
	shared_connection_tcp ctp(new connection_tcp(server.index_server_name, server.index_server_port));
#ifdef ENABLE_K8S_OPERATOR
	// In K8s operator mode, reduce connect retry limit for faster startup.
	// The operator pod is expected to be reachable via K8s Service ClusterIP
	// with minimal latency. If it's not reachable, K8s will restart the pod.
	ctp->set_connect_retry_limit(2);
#endif
	if (ctp && ctp->open() == 0) {
		return ctp;
	}
	return shared_connection();
}

/**
 * one connect of the first-build wait (a helper thread runs it): a deadline per
 * connect and no retry of its own, the wait loop is the retry
 */
shared_connection cluster::_open_index_for_wait(vector<index_server> servers, int deadline_ms) {
	int timeout_ms = deadline_ms < first_index_connect_timeout_ms ? deadline_ms : first_index_connect_timeout_ms;
	for (vector<index_server>::iterator it = servers.begin(); it != servers.end(); it++) {
		shared_connection_tcp ctp(new connection_tcp(it->index_server_name, it->index_server_port));
		ctp->set_connect_timeout_ms(timeout_ms);
		ctp->set_connect_retry_limit(0);
		if (ctp->open() == 0) {
			return ctp;
		}
	}
	return shared_connection();
}

/**
 * open index server.
 * try to connect other server when failed once.
 */
shared_connection cluster::_open_index_redundant() {
	vector<index_server> servers = this->_index_servers;
	random_shuffle(servers.begin(), servers.end());
	for (vector<index_server>::iterator it = servers.begin(); it != servers.end(); it++) {
		shared_connection_tcp ctp(new connection_tcp(it->index_server_name, it->index_server_port));
		int connect_retry_limit = ctp->get_connect_retry_limit();
		ctp->set_connect_retry_limit(0);
		if (ctp && ctp->open() == 0) {
			ctp->set_connect_retry_limit(connect_retry_limit);
			return ctp;
		}
	}
	return shared_connection();
}

/**
 * return bwlimit divided by partition size
 */
int cluster::_get_reconstruction_bwlimit_for_new_partition(size_t current_partition_size) {
	int bwlimit = this->get_reconstruction_bwlimit();
	if (bwlimit <= 0 || current_partition_size <= 0) {
		return bwlimit;
	}

	// avoid 0 (= unlimited)
	return max(bwlimit / (int)current_partition_size, 1);
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

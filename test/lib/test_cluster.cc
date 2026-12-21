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
 *	test_cluster.cc
 *
 *	@author	Benjamin Surma <benjamin.surma@gree.net>
 */

#include <cppcutter.h>
#include "op_set.h"
#include "op_add.h"
#include "op_append.h"
#include "op_cas.h"
#include "op_decr.h"
#include "op_delete.h"
#include "op_gat.h"
#include "op_incr.h"
#include "op_prepend.h"
#include "op_replace.h"
#include "op_touch.h"
#include "op_get.h"
#include "op_keys.h"

#include <fstream>
#include <sstream>
#include <vector>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#include <app.h>
#include <cluster.h>
#include <coordinator_factory.h>
#include <stats.h>
#include <thread_queue.h>
#include <queue_proxy_write.h>

using namespace gree::flare;


namespace test_cluster
{
	void sa_usr1_handler(int sig) {
		// just ignore
	}

	const std::string tmp_dir = "tmp";
	AtomicCounter *thread_idx;
	thread_pool *req_tp;
	thread_pool *other_tp;
	struct sigaction prev_sigusr1_action;

	void setup() {
		struct sigaction sa;
		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = sa_usr1_handler;
		if (sigaction(SIGUSR1, &sa, &prev_sigusr1_action) < 0) {
			log_err("sigaction for %d failed: %s (%d)", SIGUSR1, util::strerror(errno), errno);
		}

		thread_idx = new AtomicCounter(1);
		req_tp = new thread_pool(5, 128, thread_idx);
		other_tp = new thread_pool(5, 128, thread_idx);

		mkdir(tmp_dir.c_str(), 0700);

		singleton<logger>::instance().open("test-cluster", "local5", false);
		stats_object = new stats();
		stats_object->startup();
	}

	void teardown() {
		req_tp->shutdown();
		delete req_tp;
		other_tp->shutdown();
		delete other_tp;
		delete thread_idx;
		delete stats_object;
		singleton<logger>::instance().close();
		cut_remove_path(tmp_dir.c_str(), NULL);

		if (sigaction(SIGUSR1, &prev_sigusr1_action, NULL) < 0) {
			log_err("sigaction for %d failed: %s (%d)", SIGUSR1, util::strerror(errno), errno);
			return;
		}
	}

	struct cluster_test : public cluster
	{
		// the write section (protected in cluster): tests hold it as a reconstruction does
		pthread_rwlock_t* write_section_lock() { return &this->_mutex_write_section; }
		cluster_test(std::string data_dir):
			cluster(req_tp, other_tp, "localhost", 11211) {
			char cwd[PATH_MAX];
			if (getcwd(cwd, sizeof(cwd)) != cwd) {
				log_err("getcwd() failed.", 1);
				exit(1);
			}

			char *uri = getenv("TEST_CLUSTER_INDEX_DB");

			coordinator *coord = NULL;
			if (uri != NULL) {
				coord = this->_coordinator_factory.create_coordinator(uri, "myname");
			}
			if (coord == NULL) {
				coord = this->_coordinator_factory.create_coordinator("file://"+std::string(cwd)+"/"+data_dir, "myname");
			}

			key_resolver::type t;
			key_resolver::type_cast("modular", t);
			this->startup_index(coord, t, 1, 65536);
		}
		~cluster_test() {
			this->_coordinator->set_update_handler(NULL);
			this->_coordinator_factory.destroy_coordinator(this->_coordinator);
			this->_coordinator = NULL;
		}

		coordinator_factory _coordinator_factory;
		std::string _tmp_data_dir;
		using cluster::_load;
		using cluster::_save;
		using cluster::_node_map;
		using cluster::_thread_type;
		using cluster::_type;
	};

	void test_deserialization_skip() {
		cluster_test cluster(".");
		cut_assert_equal_int(0, cluster._load());
		cut_assert_equal_int(0, cluster._node_map.size());
		cut_assert_equal_int(16, cluster._thread_type);
	}

	void test_deserialization_ok() {
		// Initialization
		const std::string _tmp_dir = tmp_dir + std::string("/cdo");
		mkdir(_tmp_dir.c_str(), 0700);
		std::string flare_xml_contents = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\" ?>\n"
			"<!DOCTYPE boost_serialization>\n"
			"<boost_serialization signature=\"serialization::archive\" version=\"7\">\n"
			"<node_map_version>1</node_map_version>\n"
			"<node_map class_id=\"0\" tracking_level=\"0\" version=\"0\">\n"
			"	<count>1</count>\n"
			"	<item_version>0</item_version>\n"
			"	<item class_id=\"1\" tracking_level=\"0\" version=\"0\">\n"
			"		<first>172.16.65.242:13301</first>\n"
			"		<second class_id=\"2\" tracking_level=\"0\" version=\"0\">\n"
			"			<node_server_name>172.16.65.242</node_server_name>\n"
			"			<node_server_port>13301</node_server_port>\n"
			"			<node_role>0</node_role>\n"
			"			<node_state>1</node_state>\n"
			"			<node_partition>2</node_partition>\n"
			"			<node_balance>3</node_balance>\n"
			"			<node_thread_type>4</node_thread_type>\n"
			"		</second>\n"
			"	</item>\n"
			"</node_map>\n"
			"<thread_type>5</thread_type>\n"	// Wrong: thread_type == item.node_thread_type
			"</boost_serialization>\n";
		std::ofstream flare_xml_file(std::string(_tmp_dir + std::string("/flare.xml")).c_str());
		flare_xml_file << flare_xml_contents;
		flare_xml_file.close();
		// Test
		cluster_test cluster(_tmp_dir);
		cut_assert_equal_int(0, cluster._load());
		cut_assert_equal_int(1, cluster._node_map.size());
		cut_assert_equal_string("172.16.65.242:13301", cluster._node_map.begin()->first.c_str());
		cut_assert_equal_string("172.16.65.242", cluster._node_map.begin()->second.node_server_name.c_str());
		cut_assert_equal_int(13301, cluster._node_map.begin()->second.node_server_port);
		cut_assert_equal_int(0, cluster._node_map.begin()->second.node_role);
		cut_assert_equal_int(1, cluster._node_map.begin()->second.node_state);
		cut_assert_equal_int(2, cluster._node_map.begin()->second.node_partition);
		cut_assert_equal_int(3, cluster._node_map.begin()->second.node_balance);
		cut_assert_equal_int(4, cluster._node_map.begin()->second.node_thread_type);
		cut_assert_equal_int(5, cluster._thread_type);
	}

	void test_deserialization_wrong_thread_type() {
		// Initialization
		const std::string _tmp_dir = tmp_dir + std::string("/thread_type");
		mkdir(_tmp_dir.c_str(), 0700);
		std::string flare_xml_contents = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\" ?>\n"
			"<!DOCTYPE boost_serialization>\n"
			"<boost_serialization signature=\"serialization::archive\" version=\"7\">\n"
			"<node_map_version>1</node_map_version>\n"
			"<node_map class_id=\"0\" tracking_level=\"0\" version=\"0\">\n"
			"	<count>1</count>\n"
			"	<item_version>0</item_version>\n"
			"	<item class_id=\"1\" tracking_level=\"0\" version=\"0\">\n"
			"		<first>172.16.65.242:13301</first>\n"
			"		<second class_id=\"2\" tracking_level=\"0\" version=\"0\">\n"
			"			<node_server_name>172.16.65.242</node_server_name>\n"
			"			<node_server_port>13301</node_server_port>\n"
			"			<node_role>1</node_role>\n"
			"			<node_state>0</node_state>\n"
			"			<node_partition>0</node_partition>\n"
			"			<node_balance>1</node_balance>\n"
			"			<node_thread_type>80</node_thread_type>\n"
			"		</second>\n"
			"	</item>\n"
			"</node_map>\n"
			"<thread_type>80</thread_type>\n"	// Wrong: thread_type == item.node_thread_type
			"</boost_serialization>\n";
		std::ofstream flare_xml_file(std::string(_tmp_dir + std::string("/flare.xml")).c_str());
		flare_xml_file << flare_xml_contents;
		flare_xml_file.close();
		// Test
		cluster_test cluster(_tmp_dir);
		cut_assert_equal_int(-1, cluster._load());
	}

	void test_version_for_index()
	{
		// Initialization
		const std::string _tmp_dir = tmp_dir + std::string("/version_for_index");
		mkdir(_tmp_dir.c_str(), 0700);
		// Test
		cluster_test cluster(_tmp_dir);
		uint64_t ver = 0;
		ver = cluster.get_node_map_version();
		cppcut_assert_equal(ver, cluster.get_node_map_version());
		if (cluster.add_node("localhost", 12121) < 0) {
			cppcut_assert_equal(ver, cluster.get_node_map_version());
		} else {
			ver++;
			cppcut_assert_equal(ver, cluster.get_node_map_version());
		}
		cluster.down_node("localhost", 12121);
		ver = cluster.get_node_map_version();
		if (cluster.remove_node("localhost", 12121) < 0) {
			cppcut_assert_equal(ver, cluster.get_node_map_version());
		} else {
			ver++;
			cppcut_assert_equal(ver, cluster.get_node_map_version());
		}
	}

	void test_version_for_data()
	{
		// Initialization
		const std::string _tmp_dir = tmp_dir + std::string("/version_for_data");
		mkdir(_tmp_dir.c_str(), 0700);
		// Test
		cluster_test cluster(_tmp_dir);
		uint64_t ver = cluster.get_node_map_version();
		vector<cluster::node> v;
		ver += 10;
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));    // allow higher version
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));    // allow the same version
		cppcut_assert_equal(-1, cluster.reconstruct_node(v, ver-1)); // deny lower version
	}

	// shared flags between the test threads: atomic loads / stores (no data
	// race; review of 10f5f57)
	static int ld(const int* p) { return __atomic_load_n(p, __ATOMIC_SEQ_CST); }
	static void st(int* p, int v) { __atomic_store_n(p, v, __ATOMIC_SEQ_CST); }
	static long ldl(const long* p) { return __atomic_load_n(p, __ATOMIC_SEQ_CST); }

	struct swap_arg {
		cluster_test* c;
		uint64_t ver;
		int done;
	};

	static void* swap_map(void* a) {
		swap_arg* x = static_cast<swap_arg*>(a);
		vector<cluster::node> v;
		x->c->reconstruct_node(v, x->ver);
		st(&x->done, 1);
		return NULL;
	}

	static bool wait_flag(const int* f, int ms) {
		for (int i = 0; i < ms / 10 && !ld(f); i++) {
			usleep(10 * 1000);
		}
		return ld(f) != 0;
	}

	// NODE-OPS-LOSSLESS-PLAN L1: a write in its write section (role decided,
	// applied, forwards not yet queued) holds a map swap back until it leaves;
	// a nested entry on the same thread does not lock again (no self-deadlock)
	void test_map_swap_waits_for_a_write_in_its_section()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/write_section");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		swap_arg a;
		a.c = &cluster;
		a.ver = cluster.get_node_map_version() + 10;
		st(&a.done, 0);
		cluster.write_section_enter();
		cluster.write_section_enter();		// nested: depth 2, one lock
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, swap_map, &a));
		usleep(300 * 1000);
		cut_assert_equal_int(0, ld(&a.done), cut_message("the map was swapped while a write was in its section"));
		cluster.write_section_leave();		// depth 1: still held
		usleep(300 * 1000);
		cut_assert_equal_int(0, ld(&a.done), cut_message("the map was swapped after the inner leave"));
		cluster.write_section_leave();		// released
		cut_assert_true(wait_flag(&a.done, 5000));
		pthread_join(t, NULL);
		cppcut_assert_equal(a.ver, cluster.get_node_map_version());
		// an unbalanced leave is ignored
		cluster.write_section_leave();
		cluster.write_section_enter();
		cluster.write_section_leave();
	}

	struct probe_arg {
		cluster_test* c;
		int refused;			// a new write was refused while the swap waited
		int entered_while_waiting;
		int stop;
	};

	// a NEW write (another thread, no section held) tries to enter while a
	// write holds the section and a swap waits; it records whether it was
	// refused (the swap is preferred) or let in
	static void* probe_new_write(void* a) {
		probe_arg* x = static_cast<probe_arg*>(a);
		for (int i = 0; i < 200 && !ld(&x->stop); i++) {
			if (x->c->write_section_try_enter()) {
				x->c->write_section_leave();
			} else {
				st(&x->refused, 1);
				break;
			}
			usleep(10 * 1000);
		}
		return NULL;
	}

	// The map swap is preferred over new writes (review of 8d64aaf / 10f5f57):
	// while one write holds the section and a swap is QUEUED, a new write must
	// be refused (try-enter fails) — with a reader-preferring lock it is let
	// in, and a steady stream of writes can hold the swap off indefinitely.
	// The probe keeps trying for up to 2 s, so it is not a guess about when
	// the swap queued: it is refused only once the swap is queued, and never
	// on a reader-preferring lock.
	void test_a_waiting_map_swap_is_preferred_over_a_new_write()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/write_section_pref");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster.write_section_enter();			// write 1 holds the section
		swap_arg a;
		a.c = &cluster;
		a.ver = cluster.get_node_map_version() + 10;
		st(&a.done, 0);
		pthread_t ts;
		cut_assert_equal_int(0, pthread_create(&ts, NULL, swap_map, &a));
		probe_arg p;
		p.c = &cluster;
		st(&p.refused, 0);
		st(&p.entered_while_waiting, 0);
		st(&p.stop, 0);
		pthread_t tp;
		cut_assert_equal_int(0, pthread_create(&tp, NULL, probe_new_write, &p));
		pthread_join(tp, NULL);
		const int refused = ld(&p.refused);
		const int swapped_early = ld(&a.done);
		cluster.write_section_leave();			// write 1 ends: the swap goes
		cut_assert_true(wait_flag(&a.done, 5000), cut_message("the swap did not complete after the write left"));
		pthread_join(ts, NULL);
		cut_assert_equal_int(0, swapped_early, cut_message("the swap completed while a write held the section"));
		cut_assert_equal_int(1, refused, cut_message("a new write kept entering the section for 2 s while a map swap was queued (the lock prefers readers)"));
	}

	struct reader_arg {
		cluster_test* c;
		int stop;
		long entries;
	};

	static void* steady_writer(void* a) {
		reader_arg* x = static_cast<reader_arg*>(a);
		while (!ld(&x->stop)) {
			x->c->write_section_enter();
			usleep(300);
			x->c->write_section_leave();
			__atomic_add_fetch(&x->entries, 1, __ATOMIC_SEQ_CST);
		}
		return NULL;
	}

	// liveness under a steady write load: a map swap gets the section within
	// a bound. A smoke test only: on a reader-preferring lock it passed once
	// and failed once with this load, so the preference itself is shown by
	// the deterministic test above
	void test_map_swap_is_not_starved_by_a_steady_write_load()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/write_section_steady");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		const int n = 4;
		reader_arg ra[n];
		pthread_t rt[n];
		for (int i = 0; i < n; i++) {
			ra[i].c = &cluster;
			st(&ra[i].stop, 0);
			__atomic_store_n(&ra[i].entries, 0L, __ATOMIC_SEQ_CST);
			cut_assert_equal_int(0, pthread_create(&rt[i], NULL, steady_writer, &ra[i]));
		}
		usleep(200 * 1000);
		swap_arg a;
		a.c = &cluster;
		a.ver = cluster.get_node_map_version() + 10;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, swap_map, &a));
		const bool done = wait_flag(&a.done, 2000);
		long before = 0;
		for (int i = 0; i < n; i++) {
			before += ldl(&ra[i].entries);
		}
		for (int i = 0; i < n; i++) {
			st(&ra[i].stop, 1);
		}
		for (int i = 0; i < n; i++) {
			pthread_join(rt[i], NULL);
		}
		pthread_join(t, NULL);
		cut_assert_true(done, cut_message("the map swap did not get the write section within 2 s under a steady write load (%ld writes)", before));
		cut_assert(before > 100, cut_message("the write load was not steady (%ld writes)", before));
		cppcut_assert_equal(a.ver, cluster.get_node_map_version());
	}

	// a section held on one cluster instance does not let a nested entry on
	// another instance skip that instance's lock
	void test_write_section_depth_is_per_cluster_instance()
	{
		const std::string d1 = tmp_dir + std::string("/write_section_i1");
		const std::string d2 = tmp_dir + std::string("/write_section_i2");
		mkdir(d1.c_str(), 0700);
		mkdir(d2.c_str(), 0700);
		cluster_test c1(d1);
		cluster_test c2(d2);
		c1.write_section_enter();
		c2.write_section_enter();		// another instance: takes c2's lock
		swap_arg a;
		a.c = &c2;
		a.ver = c2.get_node_map_version() + 10;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, swap_map, &a));
		usleep(300 * 1000);
		cut_assert_equal_int(0, ld(&a.done), cut_message("c2's map was swapped while a write was in c2's section"));
		c2.write_section_leave();
		cut_assert_true(wait_flag(&a.done, 5000));
		pthread_join(t, NULL);
		c1.write_section_leave();
	}

	cluster::node mk(const char* name, int port, cluster::role r, cluster::state st, int part) {
		cluster::node n;
		n.node_server_name = name;
		n.node_server_port = port;
		n.node_role = r;
		n.node_state = st;
		n.node_partition = part;
		n.node_balance = 0;
		n.node_thread_type = 16;
		return n;
	}

	// CI 37572870090: a restarted replica, still building its copy, accepted a
	// map that (from a stale view) said it was active, became active locally
	// and re-announced an activation for a copy that was not complete. While
	// its own reconstruction runs and its activation was not acknowledged, a
	// map saying active leaves it prepare; the echo of an acknowledged
	// activation is accepted.
	void test_stale_active_map_while_reconstructing_stays_prepare()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/stale_active");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;		// the self-node rules apply to a node
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("master", 12121, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_prepare, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		stats_object->reconstruction_begin();
		v[1].node_state = cluster::state_active;
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ++ver));
		cut_assert_equal_int(cluster::state_prepare, cluster.get_node("localhost", 11211).node_state);
		// the activation was acknowledged: the map's echo is accepted
		cluster.set_activation_pending(true);
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ++ver));
		cut_assert_equal_int(cluster::state_active, cluster.get_node("localhost", 11211).node_state);
	}

	// a client (or proxied) set of `key` through pre_proxy_write; `sender` is
	// the proxy mark ("" = a client write)
	struct ppw_arg {
		cluster_test* c;
		std::string key;
		std::string sender;
		int result;
		long ms;
		int done;
		long age_ms;		// the request arrived this long before pre_proxy_write (a slow body, a dispatch delay)
		ppw_arg() : c(NULL), result(0), ms(0), done(0), age_ms(0) {}
	};

	static long now_ms() {
		struct timespec ts;
		clock_gettime(CLOCK_MONOTONIC, &ts);
		return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
	}

	static void* run_ppw(void* a) {
		ppw_arg* x = static_cast<ppw_arg*>(a);
		op_set* o = new op_set(shared_connection(), x->c, NULL);
		storage::entry& e = o->get_entry();
		e.key = x->key;
		e.version = 3;
		if (!x->sender.empty()) {
			o->set_proxy(x->sender);
		}
		o->set_arrival_ms((uint64_t)(now_ms() - x->age_ms));
		shared_queue_proxy_write q;
		const long t0 = now_ms();
		x->result = x->c->pre_proxy_write(o, q, 0);
		x->ms = now_ms() - t0;
		delete o;		// leaves the write section of a local apply
		st(&x->done, 1);
		return NULL;
	}

	// W (handover design): the partition's master is master/down (a planned
	// handover's demote step). A client write waits for a map with a master
	// instead of failing; when the map names a master again it is decided
	// from the start. Here the map that ends the wait is the handover's
	// rollback (this node, the master/down placeholder, back to master/active:
	// no role shift, which the test cluster cannot do), so the write is applied
	// here. Every check is made after the thread is joined: an assertion that
	// left the test with the thread still waiting would destroy the cluster
	// under it.
	void test_a_write_waits_for_a_master_while_the_partition_has_none()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/master_wait");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(5000);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		const uint64_t ok0 = stats_object->get_master_waits_ok();
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppw, &a));
		usleep(300 * 1000);
		const int done_early = ld(&a.done);
		const int waiting = (int)stats_object->get_writes_waiting_for_master();
		// the rollback map: the master is back
		v[0] = mk("localhost", 11211, cluster::role_master, cluster::state_active, 0);
		const int rc = cluster.reconstruct_node(v, ++ver);
		const bool finished = wait_flag(&a.done, 5000);
		if (!finished) {
			// end the wait before leaving (the cluster is on this stack)
			cluster.set_master_wait_ms(0);
		}
		pthread_join(t, NULL);
		cut_assert_equal_int(0, done_early, cut_message("the write did not wait for a master"));
		cut_assert_equal_int(1, waiting);
		cppcut_assert_equal(0, rc);
		cut_assert_true(finished);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		cut_assert(a.ms >= 250, cut_message("answered after %ld ms", a.ms));
		cut_assert_equal_int(0, (int)stats_object->get_writes_waiting_for_master());
		cut_assert_equal_int(1, (int)(stats_object->get_master_waits_ok() - ok0));
	}

	// ... and fails with the partition error when no master comes within the
	// wait (the client hears an error, as before W)
	void test_a_write_waiting_for_a_master_fails_at_the_bound()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/master_wait_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(400);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("old", 12121, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		const uint64_t timeout0 = stats_object->get_master_waits_timeout();
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		st(&a.done, 0);
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 300 && a.ms < 2000, cut_message("failed after %ld ms (bound 400 - R 50)", a.ms));
		cut_assert_equal_int(1, (int)(stats_object->get_master_waits_timeout() - timeout0));
		// without W (0) it fails at once, as before
		cluster.set_master_wait_ms(0);
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms < 200, cut_message("W off still waited %ld ms", a.ms));
	}

	// W for a sync write's forwards (spec 14b, S6 of 2892f75c's full matrix):
	// the master applied the write and its answer waits for the forward to the
	// replica, but never past W from the request's arrival. Here the replica
	// does not answer (an unresolvable name: every try fails) and the forward is
	// held for retry longer than W (proxy-forward-hold-msec): the wait ends at
	// W - R with the deadline error, never with the later complete. Before the
	// fix the answer waited the whole hold window.
	void test_a_sync_write_waits_for_its_forwards_at_most_W()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/sync_forward_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(400);
		// one forwarding thread per destination (0 leaves none to pick from)
		cluster.set_proxy_concurrency(1);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("unresolvable-replica.invalid", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		const int hold0 = queue_proxy_write::hold_window_ms;
		queue_proxy_write::hold_window_ms = 2000;
		op_set* o = new op_set(shared_connection(), &cluster, NULL);
		storage::entry& e = o->get_entry();
		e.key = "k";
		e.version = 3;
		o->set_arrival_ms((uint64_t)now_ms());
		const long t0 = now_ms();
		const int r = cluster.post_proxy_write(o, true);
		const long ms = now_ms() - t0;
		delete o;
		// the forward is still held: let it end (dropped at the hold) before the
		// cluster on this stack goes away
		usleep(2600 * 1000);
		queue_proxy_write::hold_window_ms = hold0;
		cut_assert_equal_int(cluster::proxy_request_error_deadline, r);
		cut_assert(ms >= 300 && ms < 1000, cut_message("answered after %ld ms (W 400 - R 50; the hold is 2000)", ms));
	}

	// A client write forwarded to a master that cannot be reached (it is gone,
	// its address is stale: E2E 49721868340, K7 — "SERVER_ERROR proxy error"
	// after 17 s of retrying) is answered with the spec 14c partition error
	// ("no partition available"), never "proxy error" and never an ACK, within
	// W of arrival: the master is read again from the map in force first, and
	// the same master waits for the next map until W runs out.
	void test_a_write_whose_forward_cannot_reach_the_master_is_a_partition_error_within_W()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/forward_unreachable");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(1500);
		cluster.set_proxy_concurrency(1);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("unresolvable-master.invalid", 12121, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms < 1500, cut_message("answered after %ld ms (W 1500)", a.ms));
	}

	// ... and the failed forward does not give up at once: it waits for the
	// next map (the failover's) within W and routes again by it. The test
	// cluster cannot shift this node's role, so the new map names another
	// unreachable master: the write is sent there (a second failed forward), and
	// still ends with the partition error within W, after the map arrived, never
	// at the first failure.
	void test_a_write_whose_forward_failed_waits_for_the_next_map_and_routes_again()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/forward_unreachable_reroute");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(3000);
		cluster.set_proxy_concurrency(1);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("unresolvable-master.invalid", 12121, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppw, &a));
		usleep(500 * 1000);
		const int done_early = ld(&a.done);
		// the failover's map: another master
		v[0] = mk("other-master.invalid", 12121, cluster::role_master, cluster::state_active, 0);
		const int rc = cluster.reconstruct_node(v, ++ver);
		const bool finished = wait_flag(&a.done, 6000);
		if (!finished) {
			cluster.set_master_wait_ms(0);
		}
		pthread_join(t, NULL);
		cut_assert_equal_int(0, done_early, cut_message("the write was answered before the next map"));
		cppcut_assert_equal(0, rc);
		cut_assert_true(finished);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 450 && a.ms < 3000, cut_message("answered after %ld ms (the map came at 500, W 3000)", a.ms));
	}

	struct ppr_arg {
		cluster_test* c;
		std::string key;
		int result;
		long ms;
		int done;
		long age_ms;
		ppr_arg() : c(NULL), result(0), ms(0), done(0), age_ms(0) {}
	};

	static void* run_ppr(void* a) {
		ppr_arg* x = static_cast<ppr_arg*>(a);
		op_get o(shared_connection(), x->c, NULL);
		o.set_arrival_ms((uint64_t)(now_ms() - x->age_ms));
		storage::entry e;
		e.key = x->key;
		shared_queue_proxy_read q;
		const long t0 = now_ms();
		x->result = x->c->pre_proxy_read(&o, e, NULL, q);
		x->ms = now_ms() - t0;
		st(&x->done, 1);
		return NULL;
	}

	// W for reads (998dc30 copy-identity 11): while the map names no master
	// for the partition (a handover's demote map: this node the master/down
	// placeholder) a read waits for the next map instead of failing as "no
	// partition" (answered as a miss). The map that ends the wait is the
	// rollback (this node master/active again), so the read is decided from
	// the start and served here (a forward needs the transport the test
	// cluster lacks). Checks after the join, as for the write.
	void test_a_read_waits_for_a_master_while_the_partition_has_none()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/read_master_wait");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(5000);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		const uint64_t waited0 = stats_object->get_reads_waited_for_master();
		ppr_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppr, &a));
		usleep(300 * 1000);
		const int done_early = ld(&a.done);
		v[0] = mk("localhost", 11211, cluster::role_master, cluster::state_active, 0);
		const int rc = cluster.reconstruct_node(v, ++ver);
		const bool finished = wait_flag(&a.done, 5000);
		if (!finished) {
			cluster.set_master_wait_ms(0);
		}
		pthread_join(t, NULL);
		cut_assert_equal_int(0, done_early, cut_message("the read did not wait for a master"));
		cppcut_assert_equal(0, rc);
		cut_assert_true(finished);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		cut_assert(a.ms >= 250, cut_message("answered after %ld ms", a.ms));
		cut_assert_equal_int(1, (int)(stats_object->get_reads_waited_for_master() - waited0));
	}

	// ... and fails with the partition error when no master comes within the
	// wait; with W off (0) at once, as before
	void test_a_read_waiting_for_a_master_fails_at_the_bound()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/read_master_wait_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(400);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppr_arg a;
		a.c = &cluster;
		a.key = "k";
		st(&a.done, 0);
		run_ppr(&a);
		cut_assert_equal_int(cluster::proxy_request_error_deadline, a.result);
		cut_assert(a.ms >= 300 && a.ms < 2000, cut_message("failed after %ld ms (bound 400 - R 50)", a.ms));
		cluster.set_master_wait_ms(0);
		run_ppr(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms < 200, cut_message("W off still waited %ld ms", a.ms));
	}

	// L4: a proxied change is applied as a replica only when its sender is a
	// master of the partition in this node's map — the current master, or
	// the master/down placeholder of a handover still draining its forwards.
	// From any other node (a late forward of an old map) it is routed like a
	// client write instead, never applied here as a replica. (The routed
	// case is checked with the partition's master down and no wait, so it
	// ends at once in the partition error: this cluster has no forwarding
	// threads.)
	void test_a_replica_applies_only_changes_from_a_master_of_the_partition()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/replica_sender");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(0);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("m1", 12121, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		v.push_back(mk("px", 12121, cluster::role_proxy, cluster::state_active, -1));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.sender = "m1:12121";		// the current master
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		// a handover's demote step: m1 is the master/down placeholder
		v[0] = mk("m1", 12121, cluster::role_master, cluster::state_down, 0);
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ++ver));
		a.sender = "m1:12121";		// its forwards still drain: applied
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		a.sender = "px:12121";		// a node of this cluster that is not a master
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result,
			cut_message("a change from a non-master was applied as a replica (or not routed as a client write)"));
	}


	// pre_proxy_write of `key` by the op named `ident` with the proxy list `sender`
	// (as the parser reads it from the line: marks included)
	static int ppw_ident(cluster_test* c, const std::string& ident, const std::string& sender) {
		shared_connection conn;
		op_proxy_write* o = NULL;
		if (ident == "set") o = new op_set(conn, c, NULL);
		else if (ident == "add") o = new op_add(conn, c, NULL);
		else if (ident == "replace") o = new op_replace(conn, c, NULL);
		else if (ident == "cas") o = new op_cas(conn, c, NULL);
		else if (ident == "append") o = new op_append(conn, c, NULL);
		else if (ident == "prepend") o = new op_prepend(conn, c, NULL);
		else if (ident == "incr") o = new op_incr(conn, c, NULL);
		else if (ident == "decr") o = new op_decr(conn, c, NULL);
		else if (ident == "delete") o = new op_delete(conn, c, NULL);
		else if (ident == "touch") o = new op_touch(conn, c, NULL);
		else o = new op_gat(conn, c, NULL);
		o->get_entry().key = "k";
		o->get_entry().version = 3;
		if (!sender.empty()) {
			o->set_proxy(sender);
		}
		shared_queue_proxy_write q;
		const int r = c->pre_proxy_write(o, q, 0);
		delete o;
		return r;
	}

	// T9 (full matrix 50575272362): a client write a slave passed on to the master
	// it knew arrives after the roles flipped, from a node this node's map now
	// calls the master. A forward marked pre is never a master's change: it is
	// routed like a client write (here: not applied as a replica), whoever the
	// sender is now. A forward marked post, or not marked (rc81), is judged by
	// the sender's role as before. Every command.
	void test_a_forward_marked_pre_is_never_applied_as_a_replica_for_every_command()
	{
		static const char* const idents[] = { "set", "add", "replace", "cas", "append", "prepend", "incr", "decr", "delete", "touch", "gat", NULL };
		const std::string _tmp_dir = tmp_dir + std::string("/replica_pre");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(0);
		cluster.set_proxy_concurrency(1);	// a forward picks one of the proxy threads (0 = none: key_hash % 0)
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		// this node is now a replica of m1, which was a slave when it sent
		v.push_back(mk("m1", 12121, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		v.push_back(mk("px", 12121, cluster::role_proxy, cluster::state_active, -1));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		for (int i = 0; idents[i] != NULL; i++) {
			const std::string id = idents[i];
			// the late client forward of the old map: pre from the node that is the master now
			cut_assert(cluster::proxy_request_continue != ppw_ident(&cluster, id, "~pre@m1:12121,m1:12121"),
				cut_message("%s: a pre forward was applied as the master's change", idents[i]));
			// the master's own change: applied
			cut_assert_equal_int(cluster::proxy_request_continue, ppw_ident(&cluster, id, "~post@m1:12121,m1:12121"),
				cut_message("%s: a post forward of the master was not applied", idents[i]));
			// a post forward of a node that is not the master: still not applied
			cut_assert(cluster::proxy_request_continue != ppw_ident(&cluster, id, "~post@px:12121,px:12121"),
				cut_message("%s: a post forward of a non-master was applied", idents[i]));
			// no mark (rc81 sender): as before, by the sender's role
			cut_assert_equal_int(cluster::proxy_request_continue, ppw_ident(&cluster, id, "m1:12121"),
				cut_message("%s: an unmarked forward of the master was not applied", idents[i]));
			cut_assert(cluster::proxy_request_continue != ppw_ident(&cluster, id, "px:12121"),
				cut_message("%s: an unmarked forward of a non-master was applied", idents[i]));
			// a mark copied on by a node that does not know marks: it describes another
			// sender, so the forward counts as unmarked (here the last node is the master)
			cut_assert_equal_int(cluster::proxy_request_continue, ppw_ident(&cluster, id, "~pre@px:12121,px:12121,m1:12121"),
				cut_message("%s: a copied mark decided a forward of another sender", idents[i]));
		}
		// this node is the master (a map that starts so: no role shift): a pre forward is
		// a client write like any, applied here
		const std::string _tmp_dir2 = tmp_dir + std::string("/replica_pre_master");
		mkdir(_tmp_dir2.c_str(), 0700);
		cluster_test master(_tmp_dir2);
		master._type = cluster::type_node;
		master.set_master_wait_ms(0);
		master.set_proxy_concurrency(1);
		vector<cluster::node> w;
		w.push_back(mk("m1", 12121, cluster::role_slave, cluster::state_active, 0));
		w.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		cppcut_assert_equal(0, master.reconstruct_node(w, master.get_node_map_version() + 10));
		for (int i = 0; idents[i] != NULL; i++) {
			cut_assert_equal_int(cluster::proxy_request_continue, ppw_ident(&master, idents[i], "~pre@m1:12121,m1:12121"),
				cut_message("%s: a pre forward to the master was not applied", idents[i]));
		}
	}

	// ---- first-build wait (K8s first build) ----
	// scripted attempts: what each registration attempt answers
	struct fic {
		std::vector<cluster::first_index_step> script;	// the last entry repeats
		int attempts;
		std::vector<uint32_t> sleeps;
		int stop_after;		// stop() true after this many attempts (0 = never)
		fic() : attempts(0), stop_after(0) {}
		cluster::first_index_step attempt() {
			cluster::first_index_step r = script[(size_t)attempts < script.size() ? attempts : script.size() - 1];
			attempts++;
			return r;
		}
		void sleep(uint32_t ms) { sleeps.push_back(ms); }
		bool stop() { return stop_after > 0 && attempts >= stop_after; }
	};
	static uint32_t jit_lo() { return 0; }
	static uint32_t jit_hi() { return 1000; }
	static bool stop_flag(bool* b) { return *b; }

	void test_first_index_backoff_bounds() {
		for (unsigned a = 0; a < 40; a++) {
			uint64_t ceiling = 500;
			for (unsigned i = 0; i < a && ceiling < 3000; i++) { ceiling *= 2; }
			if (ceiling > 3000) { ceiling = 3000; }
			uint32_t lo = cluster::first_index_backoff_ms(a, 0);
			uint32_t hi = cluster::first_index_backoff_ms(a, 1000);
			cppcut_assert_equal((uint32_t)(ceiling / 2), lo);
			cppcut_assert_equal((uint32_t)ceiling, hi);
			for (uint32_t j = 0; j <= 1000; j += 100) {
				uint32_t v = cluster::first_index_backoff_ms(a, j);
				cut_assert_true(v >= lo && v <= hi);
			}
		}
		cppcut_assert_equal((uint32_t)3000, cluster::first_index_backoff_ms(1000000, 1000));
		cppcut_assert_equal((uint32_t)2000, cluster::first_index_backoff_ms(2, 5000)); // jitter clamped to the ceiling (500*2^2)
	}

	// THE decision: the explicit pending answer, or (bounded) a failed connect, with the wait enabled, waits
	void test_first_index_decide_only_the_explicit_signal_waits() {
		// not connected (refused, timed out, resolver), wait on, budget left: waits
		cppcut_assert_equal((int)cluster::first_index_pending, (int)cluster::first_index_decide(true, false, false, false, true));
		// ... budget used up: fails as before
		cppcut_assert_equal((int)cluster::first_index_failed, (int)cluster::first_index_decide(true, false, false, false, false));
		// ... wait off: fails whatever the budget
		cppcut_assert_equal((int)cluster::first_index_failed, (int)cluster::first_index_decide(false, false, false, false, true));
		cppcut_assert_equal((int)cluster::first_index_failed, (int)cluster::first_index_decide(false, false, false, true, true));
		// registered: goes on
		cppcut_assert_equal((int)cluster::first_index_registered, (int)cluster::first_index_decide(true, true, true, false, false));
		cppcut_assert_equal((int)cluster::first_index_registered, (int)cluster::first_index_decide(false, true, true, false, false));
		// connected, not registered, no pending answer (any other answer, a closed connection): fails, budget irrelevant
		cppcut_assert_equal((int)cluster::first_index_failed, (int)cluster::first_index_decide(true, true, false, false, true));
		// the pending answer waits only when the wait is enabled
		cppcut_assert_equal((int)cluster::first_index_pending, (int)cluster::first_index_decide(true, true, false, true, false));
		cppcut_assert_equal((int)cluster::first_index_failed, (int)cluster::first_index_decide(false, true, false, true, false));
	}

	void test_first_index_connect_budget() {
		cut_assert_true(cluster::first_index_connect_budget_left(0));
		cut_assert_true(cluster::first_index_connect_budget_left(cluster::first_index_connect_budget_ms - 1));
		cut_assert_false(cluster::first_index_connect_budget_left(cluster::first_index_connect_budget_ms));
		cut_assert_false(cluster::first_index_connect_budget_left(cluster::first_index_connect_budget_ms + 1));
	}

	// a clock for the connect-failure bound: each failed attempt costs `cost` ms, each sleep its ms
	struct budget_run {
		uint64_t now, since, cost;
		int connect_ok_after;	// attempts that fail to connect before one registers (-1 = never)
		int attempts;
		bool wait_on;
		budget_run(bool w, int ok_after) : now(1), since(0), cost(1500), connect_ok_after(ok_after), attempts(0), wait_on(w) {}
		cluster::first_index_step attempt() {
			attempts++;
			if (connect_ok_after >= 0 && attempts > connect_ok_after) { return cluster::first_index_registered; }
			now += cost;
			if (since == 0) { since = now; }
			return cluster::first_index_decide(wait_on, false, false, false, cluster::first_index_connect_budget_left(now - since));
		}
		void sleep(uint32_t ms) { now += ms; }
	};

	static bool budget_stop(budget_run* b) { return b->attempts >= 3; }

	// refused on the first attempts, then registered: the wait covers it
	void test_first_index_connect_failure_then_registered() {
		budget_run b(true, 5);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&budget_run::attempt, &b), boost::bind(&budget_run::sleep, &b, _1),
				&jit_hi, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_registered, (int)r);
		cppcut_assert_equal(6, b.attempts);
	}

	// wait off: the first refused connection ends startup, no sleep
	void test_first_index_connect_failure_without_the_wait_fails() {
		budget_run b(false, 5);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&budget_run::attempt, &b), boost::bind(&budget_run::sleep, &b, _1),
				&jit_hi, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_failed, (int)r);
		cppcut_assert_equal(1, b.attempts);
	}

	// never reachable: the wait ends (failed) once the budget is used, not before
	void test_first_index_connect_failure_bound_exceeded() {
		budget_run b(true, -1);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&budget_run::attempt, &b), boost::bind(&budget_run::sleep, &b, _1),
				&jit_hi, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_failed, (int)r);
		cut_assert_true(b.now - b.since >= cluster::first_index_connect_budget_ms);
		cut_assert_true(b.now - b.since < cluster::first_index_connect_budget_ms + 2 * cluster::first_index_backoff_cap_ms + 2 * b.cost);
	}

	// SIGTERM during a connect-failure wait ends it (stopped), well inside the budget
	void test_first_index_connect_failure_stop_requested() {
		budget_run b(true, -1);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&budget_run::attempt, &b), boost::bind(&budget_run::sleep, &b, _1),
				&jit_lo, boost::bind(&budget_stop, &b));
		cppcut_assert_equal((int)cluster::first_index_wait_stopped, (int)r);
		cppcut_assert_equal(3, b.attempts);
		cut_assert_true(b.now - b.since < cluster::first_index_connect_budget_ms);
	}

	// the answer is exactly one line; nothing close to it counts
	void test_first_build_pending_line_is_exact() {
		cut_assert_true(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval_pending"));
		cut_assert_true(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval_pending\n"));
		cut_assert_true(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval_pending\r\n"));
		cut_assert_false(cluster::is_first_build_pending_line(NULL));
		cut_assert_false(cluster::is_first_build_pending_line(""));
		cut_assert_false(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval_pending2"));
		cut_assert_false(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval_pending extra"));
		cut_assert_false(cluster::is_first_build_pending_line("SERVER_ERROR first_build_approval"));
		cut_assert_false(cluster::is_first_build_pending_line("SERVER_ERROR registration closed: the first-build history record is not written yet"));
		cut_assert_false(cluster::is_first_build_pending_line("SERVER_ERROR failed to add node"));
		cut_assert_false(cluster::is_first_build_pending_line("first_build_approval_pending"));
		cut_assert_false(cluster::is_first_build_pending_line("NODE flared-0 12121 0 0 0 0 16"));
		cut_assert_false(cluster::is_first_build_pending_line("END"));
	}

	void test_first_index_wait_pending_then_registered() {
		fic f;
		for (int i = 0; i < 499; i++) { f.script.push_back(cluster::first_index_pending); }
		f.script.push_back(cluster::first_index_registered);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_hi, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_registered, (int)r);
		cppcut_assert_equal(500, f.attempts);
		cppcut_assert_equal((size_t)499, f.sleeps.size());
		for (size_t i = 0; i < f.sleeps.size(); i++) {
			cut_assert_true(f.sleeps[i] <= 3000);
			cut_assert_true(f.sleeps[i] >= 250);
		}
		cppcut_assert_equal((uint32_t)3000, f.sleeps.back());
		for (size_t i = 1; i < f.sleeps.size(); i++) {
			cut_assert_true(f.sleeps[i] >= f.sleeps[i - 1]);
		}
	}

	// no pending answer, no wait: the first failure ends startup, no sleep
	void test_first_index_no_wait_without_the_signal() {
		fic f;
		f.script.push_back(cluster::first_index_failed);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_lo, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_failed, (int)r);
		cppcut_assert_equal(1, f.attempts);
		cppcut_assert_equal((size_t)0, f.sleeps.size());
	}

	// a failure after the operator said "pending" (it went away) ends startup, as before
	void test_first_index_failure_during_the_wait_ends_it() {
		fic f;
		f.script.push_back(cluster::first_index_pending);
		f.script.push_back(cluster::first_index_pending);
		f.script.push_back(cluster::first_index_failed);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_lo, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_failed, (int)r);
		cppcut_assert_equal(3, f.attempts);
		cppcut_assert_equal((size_t)2, f.sleeps.size());
	}

	void test_first_index_immediate_registration_does_not_sleep() {
		fic f;
		f.script.push_back(cluster::first_index_registered);
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_lo, boost::function<bool()>());
		cppcut_assert_equal((int)cluster::first_index_wait_registered, (int)r);
		cppcut_assert_equal(1, f.attempts);
		cppcut_assert_equal((size_t)0, f.sleeps.size());
	}

	void test_first_index_wait_stop_ends_wait() {
		fic f;
		f.script.push_back(cluster::first_index_pending);
		f.stop_after = 3;
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_lo, boost::bind(&fic::stop, &f));
		cppcut_assert_equal((int)cluster::first_index_wait_stopped, (int)r);
		cppcut_assert_equal(3, f.attempts);
	}

	// SIGTERM during the backoff: ends the wait without another attempt
	void test_first_index_wait_stop_after_the_backoff() {
		fic f;
		f.script.push_back(cluster::first_index_pending);
		bool stopped = true;
		cluster::first_index_wait_result r = cluster::run_first_index_wait(
				boost::bind(&fic::attempt, &f), boost::bind(&fic::sleep, &f, _1),
				&jit_lo, boost::bind(&stop_flag, &stopped));
		cppcut_assert_equal((int)cluster::first_index_wait_stopped, (int)r);
		cppcut_assert_equal(1, f.attempts);
		cppcut_assert_equal((size_t)0, f.sleeps.size());
	}

	// heartbeat vs. a resolver stall (an attempt that does not return for long)
	struct clk {
		long long now;
		long long last_beat;
		long long stall_sec;			// the duration of an attempt (a stalled lookup)
		long long worst_age_at_end_of_attempt;
		clk() : now(1000), last_beat(-1), stall_sec(0), worst_age_at_end_of_attempt(0) {}
		cluster::first_index_step attempt() {
			now += stall_sec;
			long long age = now - last_beat;
			if (age > worst_age_at_end_of_attempt) { worst_age_at_end_of_attempt = age; }
			return cluster::first_index_pending;
		}
		void sleep(uint32_t ms) { now += ms / 1000; }
		void beat() { last_beat = now; }
		bool stop() { return now > 1000 + 600; }
	};

	void test_first_index_heartbeat_stays_fresh_while_attempts_return() {
		clk k;
		k.stall_sec = 10;	// the per-attempt deadline
		k.last_beat = 1000;	// the beat after the first pending answer
		cluster::run_first_index_wait(
				boost::bind(&clk::attempt, &k), boost::bind(&clk::sleep, &k, _1),
				&jit_hi, boost::bind(&clk::stop, &k), boost::bind(&clk::beat, &k));
		cut_assert_true(k.worst_age_at_end_of_attempt < (long long)cluster::first_index_marker_max_age_sec);
	}

	void test_first_index_heartbeat_goes_stale_when_an_attempt_stalls() {
		clk k;
		k.stall_sec = 300;	// an attempt with no deadline
		k.last_beat = 1000;	// the beat after the first pending answer
		cluster::run_first_index_wait(
				boost::bind(&clk::attempt, &k), boost::bind(&clk::sleep, &k, _1),
				&jit_hi, boost::bind(&clk::stop, &k), boost::bind(&clk::beat, &k));
		cut_assert_true(k.worst_age_at_end_of_attempt >= (long long)cluster::first_index_marker_max_age_sec);
	}

	// ---- P2: an attempt that sits in the resolver is bounded and stoppable ----
	struct stall {
		unsigned ms;				// how long the "resolver" does not answer
		stall(unsigned m) : ms(m) {}
		shared_connection open() {
			usleep(ms * 1000);
			return shared_connection();
		}
	};
	struct stop_later {
		long long at_ms;		// the stop request arrives this long after the start
		struct timespec t0;
		stop_later(long long a) : at_ms(a) { clock_gettime(CLOCK_MONOTONIC, &t0); }
		bool stop() {
			struct timespec n;
			clock_gettime(CLOCK_MONOTONIC, &n);
			return ((n.tv_sec - t0.tv_sec) * 1000LL + (n.tv_nsec - t0.tv_nsec) / 1000000LL) >= at_ms;
		}
	};
	static long long mono_ms() {
		struct timespec n;
		clock_gettime(CLOCK_MONOTONIC, &n);
		return n.tv_sec * 1000LL + n.tv_nsec / 1000000LL;
	}

	// SIGTERM during a resolver stall (the lookup does not return for 5 s): the
	// attempt ends within the stop poll, not when the lookup returns
	void test_open_bounded_sigterm_during_a_resolver_stall() {
		stall s(5000);
		stop_later sl(200);
		bool stopped = false;
		long long t0 = mono_ms();
		shared_connection c = cluster::open_bounded(boost::bind(&stall::open, &s),
				boost::bind(&stop_later::stop, &sl), 10000, 100, &stopped);
		long long dt = mono_ms() - t0;
		cut_assert_true(c.get() == NULL);
		cut_assert_true(stopped);
		cut_assert_true(dt >= 150);
		cut_assert_true(dt < 1000, cut_message("the stop took %lld ms to end the attempt", dt));
	}

	// a resolver that never answers: the attempt ends at its deadline
	void test_open_bounded_deadline_during_a_resolver_stall() {
		stall s(5000);
		bool stopped = true;
		long long t0 = mono_ms();
		shared_connection c = cluster::open_bounded(boost::bind(&stall::open, &s),
				boost::function<bool()>(), 500, 100, &stopped);
		long long dt = mono_ms() - t0;
		cut_assert_true(c.get() == NULL);
		cut_assert_false(stopped);
		cut_assert_true(dt >= 450);
		cut_assert_true(dt < 1500, cut_message("the deadline took %lld ms", dt));
	}

	// an attempt that returns in time passes its connection through
	struct quick {
		shared_connection open() { return shared_connection_tcp(new connection_tcp("127.0.0.1", 1)); }
	};
	void test_open_bounded_passes_a_connection_through() {
		quick q;
		bool stopped = true;
		shared_connection c = cluster::open_bounded(boost::bind(&quick::open, &q),
				boost::function<bool()>(), 5000, 100, &stopped);
		cut_assert_true(c.get() != NULL);
		cut_assert_false(stopped);
	}

	// ---- the budget is an absolute bound: each connect ends at it ----
	void test_first_index_attempt_deadline_is_bounded_by_the_budget() {
		const uint32_t B = cluster::first_index_connect_budget_ms;
		cppcut_assert_equal((uint32_t)cluster::first_index_attempt_deadline_ms, cluster::first_index_attempt_deadline(0, B));
		cppcut_assert_equal((uint32_t)5000, cluster::first_index_attempt_deadline(B - 5000, B));
		cppcut_assert_equal((uint32_t)1, cluster::first_index_attempt_deadline(B - 1, B));
		cppcut_assert_equal((uint32_t)0, cluster::first_index_attempt_deadline(B, B));
		cppcut_assert_equal((uint32_t)0, cluster::first_index_attempt_deadline(B + 7, B));
		cppcut_assert_equal((uint32_t)2000, cluster::first_index_attempt_deadline(0, 2000));
	}

	void test_first_index_budget_test_seam() {
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
		cppcut_assert_equal((uint32_t)cluster::first_index_connect_budget_ms, cluster::first_index_connect_budget());
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "1500", 1);
		cppcut_assert_equal((uint32_t)1500, cluster::first_index_connect_budget());
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "99999999", 1);	// never longer than the real budget
		cppcut_assert_equal((uint32_t)cluster::first_index_connect_budget_ms, cluster::first_index_connect_budget());
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "junk", 1);
		cppcut_assert_equal((uint32_t)cluster::first_index_connect_budget_ms, cluster::first_index_connect_budget());
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
	}

	// a node cluster that waits for the first index (startup_node only)
	struct wait_node : public cluster {
		wait_node() : cluster(req_tp, other_tp, "localhost", 11211) {}
		using cluster::_wait_first_index_connect;
	};

	// a listener whose accept queue is full: a further connect() gets no answer
	// (SYN dropped) and hangs, like a network policy that drops the packets
	struct blackhole {
		int lfd;
		std::vector<int> fillers;
		int port;
		blackhole() : lfd(-1), port(0) {
			lfd = socket(AF_INET, SOCK_STREAM, 0);
			struct sockaddr_in a;
			memset(&a, 0, sizeof(a));
			a.sin_family = AF_INET;
			a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			bind(lfd, (struct sockaddr*)&a, sizeof(a));
			listen(lfd, 0);
			socklen_t l = sizeof(a);
			getsockname(lfd, (struct sockaddr*)&a, &l);
			port = ntohs(a.sin_port);
			for (int i = 0; i < 8; i++) {
				int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
				connect(fd, (struct sockaddr*)&a, sizeof(a));
				fillers.push_back(fd);
			}
		}
		~blackhole() {
			for (size_t i = 0; i < fillers.size(); i++) { close(fillers[i]); }
			if (lfd >= 0) { close(lfd); }
		}
		// does a fresh connect hang?
		bool hangs() {
			struct sockaddr_in a;
			memset(&a, 0, sizeof(a));
			a.sin_family = AF_INET;
			a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			a.sin_port = htons(port);
			int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
			connect(fd, (struct sockaddr*)&a, sizeof(a));
			struct pollfd p = { fd, POLLOUT, 0 };
			bool h = poll(&p, 1, 300) == 0;
			close(fd);
			return h;
		}
	};

	struct stop_flag {
		volatile bool v;
		stop_flag() : v(false) {}
		bool get() { return v; }
	};

	static std::vector<cluster::index_server> one_index(int port) {
		std::vector<cluster::index_server> s;
		cluster::index_server i;
		i.index_server_name = "127.0.0.1";
		i.index_server_port = port;
		s.push_back(i);
		return s;
	}

	// an index port that never answers: flared exits within budget + epsilon
	// (not after blocking connects that each outlast the budget)
	void test_first_index_blackhole_exits_within_the_budget() {
		blackhole bh;
		if (!bh.hangs()) { cut_omit("this kernel does not drop the SYN of a full accept queue"); }
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "3000", 1);
		wait_node n;
		n.set_wait_first_index_connect(true);
		long long t0 = mono_ms();
		int r = n.startup_node(one_index(bh.port), 0);
		long long dt = mono_ms() - t0;
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
		cppcut_assert_equal(-1, r);
		cut_assert_true(dt >= 2900, cut_message("ended after %lld ms, before the budget", dt));
		cut_assert_true(dt < 3000 + 700, cut_message("ended after %lld ms, past the 3000 ms budget", dt));
	}

	// a budget shorter than one connect timeout still bounds the first plain attempt
	void test_first_index_blackhole_first_attempt_is_bounded() {
		blackhole bh;
		if (!bh.hangs()) { cut_omit("this kernel does not drop the SYN of a full accept queue"); }
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "700", 1);
		wait_node n;
		n.set_wait_first_index_connect(true);
		long long t0 = mono_ms();
		int r = n.startup_node(one_index(bh.port), 0);
		long long dt = mono_ms() - t0;
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
		cppcut_assert_equal(-1, r);
		cut_assert_true(dt < 700 + 700, cut_message("ended after %lld ms", dt));
	}

	// a stop request ends the wait on a blackholed port promptly (the budget is 120 s)
	void test_first_index_blackhole_stop_ends_it_promptly() {
		blackhole bh;
		if (!bh.hangs()) { cut_omit("this kernel does not drop the SYN of a full accept queue"); }
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
		wait_node n;
		n.set_wait_first_index_connect(true);
		stop_later sl(500);
		n.set_first_index_stop(boost::bind(&stop_later::stop, &sl));
		long long t0 = mono_ms();
		int r = n.startup_node(one_index(bh.port), 0);
		long long dt = mono_ms() - t0;
		cppcut_assert_equal(-1, r);
		cut_assert_true(dt >= 450);
		cut_assert_true(dt < 500 + 1000, cut_message("the stop took %lld ms to end the wait", dt));
	}

	// a refused port (nothing listens): waited out, then exits at the budget
	void test_first_index_refused_exits_at_the_budget() {
		int port;
		{
			blackhole b;	// borrow a free port number, then close it
			port = b.port;
		}
		setenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS", "2000", 1);
		wait_node n;
		n.set_wait_first_index_connect(true);
		long long t0 = mono_ms();
		int r = n.startup_node(one_index(port), 0);
		long long dt = mono_ms() - t0;
		unsetenv("FLARE_TEST_FIRST_INDEX_CONNECT_BUDGET_MS");
		cppcut_assert_equal(-1, r);
		cut_assert_true(dt >= 1900, cut_message("ended after %lld ms, before the budget", dt));
		cut_assert_true(dt < 2000 + 700, cut_message("ended after %lld ms", dt));
	}

	void test_first_index_marker_freshness_rule() {
		char dir[] = "/tmp/test_cluster_marker_XXXXXX";
		cut_assert_not_null(mkdtemp(dir));
		std::string path = std::string(dir) + "/marker";
		cut_assert_false(cluster::first_index_marker_fresh(path.c_str(), 5000, 60));	// absent
		cut_assert_true(cluster::write_first_index_marker(path.c_str(), 5000));
		cut_assert_true(cluster::first_index_marker_fresh(path.c_str(), 5000, 60));
		cut_assert_true(cluster::first_index_marker_fresh(path.c_str(), 5059, 60));
		cut_assert_false(cluster::first_index_marker_fresh(path.c_str(), 5060, 60));	// stale
		cut_assert_true(cluster::write_first_index_marker(path.c_str(), 6000));		// a later beat refreshes it
		cut_assert_true(cluster::first_index_marker_fresh(path.c_str(), 6010, 60));
		unlink(path.c_str());
		rmdir(dir);
	}

	// ---- W counts from arrival: the wait for the write section is bounded too ----

	// a reconstruction that holds the write section for longer than W: a
	// concurrent client write is answered with the partition error at W from
	// arrival (not when the section is free), and applies nothing (it never
	// entered the section: it is free for a new entry once the hold ends)
	void test_a_write_waiting_for_the_write_section_is_cut_at_w_from_arrival()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/ws_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(600);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		pthread_rwlock_wrlock(cluster.write_section_lock());	// the reconstruction's hold
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		a.ms = -1;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppw, &a));
		usleep(2500 * 1000);					// held for far longer than W
		const int done_during_hold = ld(&a.done);
		pthread_rwlock_unlock(cluster.write_section_lock());
		pthread_join(t, NULL);
		cut_assert_equal_int(1, done_during_hold, cut_message("the write waited out the hold"));
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 500 && a.ms < 1500, cut_message("answered after %ld ms (W 600 from arrival)", a.ms));
		cut_assert_true(cluster.write_section_try_enter(), cut_message("the refused write left the section held"));
		cluster.write_section_leave();
		cluster.set_master_wait_ms(0);
	}

	// a hold shorter than W is waited through as before: the write proceeds
	void test_a_write_waits_through_a_short_write_section_hold()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/ws_short");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(5000);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		pthread_rwlock_wrlock(cluster.write_section_lock());
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		a.ms = -1;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppw, &a));
		usleep(400 * 1000);
		const int done_during_hold = ld(&a.done);
		pthread_rwlock_unlock(cluster.write_section_lock());
		const bool finished = wait_flag(&a.done, 5000);
		if (!finished) {
			cluster.set_master_wait_ms(0);
		}
		pthread_join(t, NULL);
		cut_assert_equal_int(0, done_during_hold);
		cut_assert_true(finished);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		cut_assert(a.ms >= 350 && a.ms < 3000, cut_message("answered after %ld ms", a.ms));
		cluster.set_master_wait_ms(0);
	}

	// the timed entry: a nested entry in the same thread never waits (even
	// with a swap queued and a deadline passed), W = 0 (deadline 0) waits as
	// before, and an expired wait leaves the thread's depth untouched
	struct wsu_arg {
		cluster_test* c;
		int entered;
		long ms;
		int done;
	};
	static void* wsu_enter(void* p) {
		wsu_arg* x = static_cast<wsu_arg*>(p);
		const long t0 = now_ms();
		x->entered = x->c->write_section_enter_until((uint64_t)t0 + 300) ? 1 : 0;
		x->ms = now_ms() - t0;
		if (x->entered) {
			x->c->write_section_leave();
		}
		st(&x->done, 1);
		return NULL;
	}

	void test_write_section_enter_until_nested_and_expiry()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/ws_until");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		// nested: the thread holds the section, a swap is queued behind it, and the
		// deadline is already past: the nested take still succeeds at once
		cluster.write_section_enter();
		swap_arg sa;
		sa.c = &cluster;
		sa.ver = cluster.get_node_map_version() + 10;
		st(&sa.done, 0);
		pthread_t ts;
		cut_assert_equal_int(0, pthread_create(&ts, NULL, swap_map, &sa));
		usleep(300 * 1000);
		const long t0 = now_ms();
		const bool nested = cluster.write_section_enter_until((uint64_t)t0 - 1);
		const long nested_ms = now_ms() - t0;
		if (nested) {
			cluster.write_section_leave();
		}
		// another thread: the swap is queued (writer-preferring), so it waits and expires
		wsu_arg wa;
		wa.c = &cluster;
		wa.entered = -1;
		wa.ms = -1;
		st(&wa.done, 0);
		pthread_t tw;
		cut_assert_equal_int(0, pthread_create(&tw, NULL, wsu_enter, &wa));
		const bool wdone = wait_flag(&wa.done, 5000);
		cluster.write_section_leave();
		cut_assert_true(wait_flag(&sa.done, 5000));
		pthread_join(tw, NULL);
		pthread_join(ts, NULL);
		cut_assert_true(nested);
		cut_assert_true(nested_ms < 100);
		cut_assert_true(wdone);
		cut_assert_equal_int(0, wa.entered);
		cut_assert(wa.ms >= 250 && wa.ms < 1500, cut_message("expired after %ld ms (bound 300)", wa.ms));
		// deadline 0 = no limit: an entry with a free section succeeds
		cut_assert_true(cluster.write_section_enter_until(0));
		cluster.write_section_leave();
	}

	// ---- W counts from arrival: the wait for a forward is bounded too ----

	// a queue item nobody processes: sync_until() gives up at its deadline;
	// one processed in time returns at once
	void test_sync_until_returns_at_the_deadline_or_when_processed()
	{
		shared_thread_queue q(new thread_queue("ident"));
		q->sync_ref();
		long long t0 = mono_ms();
		cut_assert_false(q->sync_until((uint64_t)t0 + 300));
		long long dt = mono_ms() - t0;
		cut_assert_true(dt >= 250 && dt < 1500, cut_message("gave up after %lld ms (bound 300)", dt));
		// a deadline already past does not wait
		t0 = mono_ms();
		cut_assert_false(q->sync_until((uint64_t)t0 - 1));
		cut_assert_true(mono_ms() - t0 < 100);
		// processed (the thread's unref) before the deadline
		q->sync_unref();
		t0 = mono_ms();
		cut_assert_true(q->sync_until((uint64_t)t0 + 5000));
		cut_assert_true(mono_ms() - t0 < 100);
	}

	// a master that does not answer the forward (its connect hangs; a
	// handover's holding successor is the same to the writer): the client
	// is answered with the partition error at W from arrival, not when the
	// connect gives up
	void test_a_forward_to_an_unresponsive_master_is_cut_at_w_from_arrival()
	{
		blackhole bh;
		if (!bh.hangs()) { cut_omit("this kernel does not drop the SYN of a full accept queue"); }
		const std::string _tmp_dir = tmp_dir + std::string("/fwd_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(800);
		cluster.set_proxy_concurrency(1);	// a forward picks one of the proxy threads (0 = none: key_hash % 0)
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("127.0.0.1", bh.port, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 700 && a.ms < 1800, cut_message("answered after %ld ms (W 800 from arrival)", a.ms));
		// W off keeps the unbounded wait: not exercised here (it ends with the connect)
		cluster.set_master_wait_ms(0);
	}

	// keys: the wait for a forward is bounded by W from arrival like a get's:
	// the master does not answer (its connect hangs), the client is answered
	// with SERVER_ERROR at W, never a (partial or empty) key list
	struct recording_connection : public connection {
		std::string out;
		virtual int open() { return 0; }
		virtual int close() { return 0; }
		virtual bool is_available() const { return true; }
		virtual int read(char**, int, bool, bool&) { return -1; }
		virtual int readline(char**) { return -1; }
		virtual int readsize(int, char**) { return -1; }
		virtual int push_back(const char*, int) { return 0; }
		virtual int write(const char* p, int n, bool) { out.append(p, n); return n; }
		virtual int writeline(const char* p) { out.append(p); out.append("\n"); return 0; }
	};
	struct keys_test_op : public op_keys {
		keys_test_op(shared_connection c, cluster* cl) : op_keys(c, cl, NULL) { }
		int run_keys(const std::string& key) {
			storage::entry e;
			e.key = key;
			this->_entry_list.push_back(e);
			this->_parameter = reinterpret_cast<void*>(10);
			return this->_run_server();
		}
	};

	void test_keys_forward_to_an_unresponsive_master_is_cut_at_w_from_arrival()
	{
		blackhole bh;
		if (!bh.hangs()) { cut_omit("this kernel does not drop the SYN of a full accept queue"); }
		const std::string _tmp_dir = tmp_dir + std::string("/keys_fwd_bound");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(800);
		cluster.set_proxy_concurrency(1);	// a forward picks one of the proxy threads (0 = none: key_hash % 0)
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		cluster::node m = mk("127.0.0.1", bh.port, cluster::role_master, cluster::state_active, 0);
		m.node_balance = 1;			// reads are balanced to it (this node's own balance is 0)
		v.push_back(m);
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		recording_connection* rc = new recording_connection();
		shared_connection c(rc);
		keys_test_op o(c, &cluster);
		const long t0 = now_ms();
		o.run_keys("k");
		const long ms = now_ms() - t0;
		cluster.set_master_wait_ms(0);
		cut_assert(ms >= 700 && ms < 1800, cut_message("answered after %ld ms (W 800 from arrival)", ms));
		cut_assert_equal_string("SERVER_ERROR read unavailable\n", rc->out.c_str());
	}

	// a healthy forward (the master answers at once) is not changed by the bound
	struct fake_master {
		int lfd;
		int port;
		pthread_t t;
		fake_master() : lfd(-1), port(0) {
			lfd = socket(AF_INET, SOCK_STREAM, 0);
			struct sockaddr_in a;
			memset(&a, 0, sizeof(a));
			a.sin_family = AF_INET;
			a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			bind(lfd, (struct sockaddr*)&a, sizeof(a));
			listen(lfd, 4);
			socklen_t l = sizeof(a);
			getsockname(lfd, (struct sockaddr*)&a, &l);
			port = ntohs(a.sin_port);
			pthread_create(&t, NULL, serve, this);
		}
		~fake_master() {
			shutdown(lfd, SHUT_RDWR);
			close(lfd);
			pthread_join(t, NULL);
		}
		static void* serve(void* p) {
			fake_master* m = static_cast<fake_master*>(p);
			for (;;) {
				int fd = accept(m->lfd, NULL, NULL);
				if (fd < 0) {
					return NULL;
				}
				char buf[4096];
				struct pollfd pf = { fd, POLLIN, 0 };
				while (poll(&pf, 1, 300) > 0 && read(fd, buf, sizeof(buf)) > 0) {
					// every request (the set and its data) is answered once it goes quiet
					if (poll(&pf, 1, 50) == 0) {
						const char* r = "STORED\r\n";
						if (write(fd, r, strlen(r)) < 0) { break; }
					}
				}
				close(fd);
			}
		}
	};

	void test_a_healthy_forward_is_not_delayed_by_the_bound()
	{
		fake_master fm;
		const std::string _tmp_dir = tmp_dir + std::string("/fwd_healthy");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(5000);
		cluster.set_proxy_concurrency(1);	// a forward picks one of the proxy threads (0 = none: key_hash % 0)
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("127.0.0.1", fm.port, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		op_set* o = new op_set(shared_connection(), &cluster, NULL);
		o->get_entry().key = "k";
		o->get_entry().version = 3;
		shared_queue_proxy_write q;
		const long t0 = now_ms();
		const int r = cluster.pre_proxy_write(o, q, 0);
		const long ms = now_ms() - t0;
		delete o;
		cluster.set_master_wait_ms(0);
		cut_assert_equal_int(cluster::proxy_request_complete, r);
		cut_assert(ms < 2000, cut_message("a healthy forward took %ld ms", ms));
	}

	// ---- W counts from the request's ARRIVAL (op::arrival_ms), for reads as well as writes ----

	// the op stamps its arrival when it is built
	void test_an_op_is_stamped_with_its_arrival()
	{
		const long t0 = now_ms();
		op_set o(shared_connection(), NULL, NULL);
		const long t1 = now_ms();
		cut_assert(o.arrival_ms() >= (uint64_t)t0 && o.arrival_ms() <= (uint64_t)t1);
		op_get g(shared_connection(), NULL, NULL);
		cut_assert(g.arrival_ms() >= (uint64_t)t0);
	}

	// a client write whose W was spent before pre_proxy_write (its body came in
	// slowly / it waited to be dispatched) is refused with the partition error
	// and applies nothing, though this node is the master and the section is free
	void test_a_write_past_w_from_arrival_before_routing_is_refused()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/arrival_slow_body");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(600);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		a.age_ms = 2000;			// arrived 2 s ago: W (600) is long spent
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms < 200, cut_message("refused after %ld ms", a.ms));
		// nothing was taken: the section is free for an exclusive take
		cut_assert_equal_int(0, pthread_rwlock_trywrlock(cluster.write_section_lock()));
		pthread_rwlock_unlock(cluster.write_section_lock());
		// a request that arrived 100 ms ago is within W and proceeds
		a.age_ms = 100;
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
		// W off: a request is never refused for its age
		cluster.set_master_wait_ms(0);
		a.age_ms = 100000;
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);
	}

	// the wait for a master spends only what is left of W after the age the
	// request already had: W 800, arrived 500 ms ago -> about 300 ms of waiting
	void test_a_write_waiting_for_a_master_counts_its_age()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/arrival_master_wait");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(800);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("old", 12121, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("localhost", 11211, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.age_ms = 500;
		run_ppw(&a);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 200 && a.ms < 600, cut_message("waited %ld ms (W 800, age 500)", a.ms));
		cluster.set_master_wait_ms(0);
	}

	// the same for the wait for the write section
	void test_a_write_waiting_for_the_section_counts_its_age()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/arrival_section");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(900);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		pthread_rwlock_wrlock(cluster.write_section_lock());
		ppw_arg a;
		a.c = &cluster;
		a.key = "k";
		a.age_ms = 600;
		a.result = -100;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppw, &a));
		usleep(2000 * 1000);
		const int done_during_hold = ld(&a.done);
		pthread_rwlock_unlock(cluster.write_section_lock());
		pthread_join(t, NULL);
		cut_assert_equal_int(1, done_during_hold);
		cut_assert_equal_int(cluster::proxy_request_error_partition, a.result);
		cut_assert(a.ms >= 200 && a.ms < 700, cut_message("waited %ld ms (W 900, age 600)", a.ms));
		cluster.set_master_wait_ms(0);
	}

	// a get while the partition has no master: answered with the deadline
	// error at W from arrival (not a miss: the caller turns it into SERVER_ERROR),
	// spending the age it already had
	void test_a_get_without_a_master_fails_with_the_deadline_error_at_w_from_arrival()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/get_no_master");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(800);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_down, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppr_arg a;
		a.c = &cluster;
		a.key = "k";
		a.age_ms = 500;
		run_ppr(&a);
		cut_assert_equal_int(cluster::proxy_request_error_deadline, a.result);
		cut_assert(a.ms >= 200 && a.ms < 700, cut_message("failed after %ld ms (W 800, age 500)", a.ms));
		// an already spent W fails at once
		a.age_ms = 5000;
		run_ppr(&a);
		cut_assert_equal_int(cluster::proxy_request_error_deadline, a.result);
		cut_assert(a.ms < 200, cut_message("spent W still waited %ld ms", a.ms));
		cluster.set_master_wait_ms(0);
	}

	// read-after-write across a map change: a write acknowledged by this master,
	// then a map that leaves the partition without a master (a handover's demote
	// step), then a get: it waits for the next map and is served by the master
	// that map names (never answered as a miss meanwhile); when no map comes
	// within W it is an error, never a miss
	void test_a_get_after_an_acknowledged_set_never_misses_across_a_map_change()
	{
		const std::string _tmp_dir = tmp_dir + std::string("/get_after_set");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		cluster._type = cluster::type_node;
		cluster.set_master_wait_ms(3000);
		uint64_t ver = cluster.get_node_map_version() + 10;
		vector<cluster::node> v;
		v.push_back(mk("localhost", 11211, cluster::role_master, cluster::state_active, 0));
		v.push_back(mk("s1", 12121, cluster::role_slave, cluster::state_active, 0));
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ver));
		ppw_arg w;
		w.c = &cluster;
		w.key = "k";
		run_ppw(&w);
		cut_assert_equal_int(cluster::proxy_request_continue, w.result);	// accepted (applied) here
		// the demote map
		v[0] = mk("localhost", 11211, cluster::role_master, cluster::state_down, 0);
		cppcut_assert_equal(0, cluster.reconstruct_node(v, ++ver));
		ppr_arg a;
		a.c = &cluster;
		a.key = "k";
		a.result = -100;
		st(&a.done, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, run_ppr, &a));
		usleep(300 * 1000);
		const int done_early = ld(&a.done);
		// the promote map: the master is back, the get is decided again and served by it
		v[0] = mk("localhost", 11211, cluster::role_master, cluster::state_active, 0);
		const int rc = cluster.reconstruct_node(v, ++ver);
		const bool finished = wait_flag(&a.done, 5000);
		if (!finished) {
			cluster.set_master_wait_ms(0);
		}
		pthread_join(t, NULL);
		cut_assert_equal_int(0, done_early, cut_message("the get was answered (a miss) during the demote map"));
		cppcut_assert_equal(0, rc);
		cut_assert_true(finished);
		cut_assert_equal_int(cluster::proxy_request_continue, a.result);	// served from this master's storage
		cluster.set_master_wait_ms(0);
	}

	// another thread holds the write side of a cluster's section until told to let go
	struct wshold_arg {
		cluster_test* c;
		int held;
		int release;
	};
	static void* wshold_run(void* p) {
		wshold_arg* x = static_cast<wshold_arg*>(p);
		pthread_rwlock_wrlock(x->c->write_section_lock());
		st(&x->held, 1);
		wait_flag(&x->release, 20000);
		pthread_rwlock_unlock(x->c->write_section_lock());
		return NULL;
	}

	// write_section_enter_until with every thread-local slot taken (more cluster
	// instances in one thread than slots): the take is STILL bounded by the
	// deadline (it used to fall back to the untimed take), fails with nothing
	// held, and a free section is entered and released
	void test_the_timed_write_section_take_is_bounded_when_the_slots_are_full()
	{
		const int slots = 8;
		std::vector<cluster_test*> held;
		for (int i = 0; i < slots; i++) {
			std::ostringstream d;
			d << tmp_dir << "/ws_slot" << i;
			mkdir(d.str().c_str(), 0700);
			cluster_test* c = new cluster_test(d.str());
			c->write_section_enter();
			held.push_back(c);
		}
		const std::string _tmp_dir = tmp_dir + std::string("/ws_slot_full");
		mkdir(_tmp_dir.c_str(), 0700);
		cluster_test cluster(_tmp_dir);
		// free: entered without a slot, released by the matching leave
		const bool free_entered = cluster.write_section_enter_until((uint64_t)now_ms() + 300);
		cluster.write_section_leave();
		const int free_again = pthread_rwlock_trywrlock(cluster.write_section_lock());
		if (free_again == 0) {
			pthread_rwlock_unlock(cluster.write_section_lock());
		}
		// busy (another thread holds the write side): fails at the deadline
		wshold_arg h;
		h.c = &cluster;
		st(&h.held, 0);
		st(&h.release, 0);
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, wshold_run, &h));
		const bool holding = wait_flag(&h.held, 5000);
		const long t0 = now_ms();
		const bool entered = holding ? cluster.write_section_enter_until((uint64_t)t0 + 300) : true;
		const long ms = now_ms() - t0;
		st(&h.release, 1);
		pthread_join(t, NULL);
		for (size_t i = 0; i < held.size(); i++) {
			held[i]->write_section_leave();
			delete held[i];
		}
		cut_assert_true(free_entered);
		cut_assert_equal_int(0, free_again);
		cut_assert_true(holding);
		cut_assert_false(entered);
		cut_assert(ms >= 250 && ms < 1500, cut_message("expired after %ld ms (bound 300)", ms));
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

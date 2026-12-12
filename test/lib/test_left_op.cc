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
 *  test_left_op.cc
 *
 *  Old master continuation, stage 1, what a real flared does with the old master's commands and maps
 *  (docs/design-old-master-continuation.md 4.1, 4.2 point 3, R-NR2):
 *    - the `history` lines of a marked window (left_pending, fence_report with the window's binding,
 *      left_pending_cancel) and the commands that do not exist (the unfence family);
 *    - an unmarked fence_report is exactly what it was (the gate stays open);
 *    - the node map gate: a map that makes this node the master / active of its partition is not applied to this
 *      node while it is frozen, with or without a tag, with or without a role change (V1'), at the first map too.
 */
#include <cppcutter.h>

#include "connection_iostream.h"
#include "mock_cluster.h"
#include "left_test_util.h"

#include <app.h>
#include <op_history.h>
#include <op_node_sync.h>
#include <storage_rocksdb.h>
#include <left_guard.h>
#include <left_fence_marker.h>
#include <boost/lexical_cast.hpp>
#include <sys/stat.h>
#include <unistd.h>
#include <sstream>

using namespace gree::flare;
namespace lg = gree::flare::left_guard;
namespace lf = gree::flare::left_fence;

namespace test_left_op
{
	const char dir[] = "tmp_left_op";

	struct test_history : public op_history {
		test_history(shared_connection c, storage* st, cluster* cl) : op_history(c, st, cl) { }
		using op_history::_parse_text_server_parameters;
		using op_history::_run_server;
	};

	storage_rocksdb* stg = NULL;
	mock_cluster* mc = NULL;

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
		cut_remove_path(dir, NULL);
		mkdir(dir, 0700);
		stg = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		cppcut_assert_equal(0, stg->open());
		mc = new mock_cluster("self", 12121);
	}

	void teardown()
	{
		delete mc;
		mc = NULL;
		if (stg != NULL) {
			stg->set_count_record_on_close_for_test(false);
			stg->close();
			delete stg;
			stg = NULL;
		}
		cut_remove_path(dir, NULL);
		delete stats_object;
	}

	std::string run(const std::string& line, int expect_parse = 0)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		test_history op(sc, stg, mc);
		cppcut_assert_equal(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) {
			return "";
		}
		op._run_server();
		return c->get_output();
	}

	std::string stat(const std::string& out, const std::string& name)
	{
		const std::string key = "STAT " + name + " ";
		const size_t at = out.find(key);
		if (at == std::string::npos) {
			return "<absent>";
		}
		const size_t end = out.find("\r\n", at);
		return out.substr(at + key.size(), end - at - key.size());
	}

	std::string result(const std::string& out) { return stat(out, "history_result"); }

	// the window's binding as the operator sends it (H0): <E> <left_copy_id> <left_master_id> <left_incarnation> <succ_master_id> <succ_incarnation> <succ_copy_id>
	std::string binding()
	{
		return stg->get_source_epoch() + " " + stg->get_copy_id() + " " + stg->get_master_id() + " " + stg->get_incarnation()
			+ " " + stg->get_master_id() + " succ-inc succ-uuid:3";
	}

	std::string p0_line(const std::string& hid = "w1", int gen = 5)
	{
		return "left_pending " + hid + " " + boost::lexical_cast<std::string>(gen) + " 0 7 12 " + binding();
	}

	std::string fence_line(const std::string& hid = "w1", int gen = 5, int v1 = 5, int wait = 10)
	{
		return "fence_report " + hid + " " + boost::lexical_cast<std::string>(gen) + " 0 " + boost::lexical_cast<std::string>(v1)
			+ " " + boost::lexical_cast<std::string>(wait) + " marked 7 12 " + binding();
	}

	void map_self(cluster::role r, cluster::state s, uint64_t version)
	{
		cluster::node self;
		std::vector<cluster::node> v;
		self.node_server_name = "self";
		self.node_server_port = 12121;
		self.node_role = r;
		self.node_state = s;
		self.node_partition = 0;
		self.node_balance = 0;
		self.node_thread_type = 0;
		v.push_back(self);
		cppcut_assert_equal(0, mc->reconstruct_node(v, version));
	}

	void prepare_master()
	{
		for (int i = 0; i < 10; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(stg, k, "v"));
		}
		cppcut_assert_equal(0, stg->note_role_serving());
		cppcut_assert_equal(std::string("installed"), result(run("fence_install 5")));
	}

	// ---- the lines -------------------------------------------------------------------------------------------------

	void test_the_old_masters_lines_are_parsed_by_their_shape()
	{
		run("left_pending w1 5 0 7 12 E c m i sm si sc");
		run("left_pending w1 5 0 7 12 E c m i sm si", -1);							// one short
		run("left_pending w1 5 0 7 12 E c m i sm si sc x", -1);						// one more
		run("left_pending_cancel w1 5");
		run("left_pending_cancel w1", -1);
		run("fence_report w1 5 0 5 20 marked 7 12 E c m i sm si sc");
		run("fence_report w1 5 0 5 20 marked 7 12 E c m i sm si", -1);
		run("fence_report w1 5 0 5 20 unmarked 7 12 E c m i sm si sc", -1);			// the tag is the word `marked`
		run("fence_report w1 5 0 5 20");											// the unmarked line is as it was
		run("left_fence_release");
		run("left_fence_release w1 5 x y z");
		run("left_fence_release_begin w1 5 nonce");
		run("left_fence_release_commit w1 5 nonce");
	}

	void test_a_bad_number_is_a_client_error_and_nothing_is_written()
	{
		prepare_master();
		const std::string out = run("left_pending w1 5 zero 7 12 " + binding());
		cut_assert_true(out.find("CLIENT_ERROR") != std::string::npos);
		map_self(cluster::role_master, cluster::state_down, 6);
		const std::string out2 = run("fence_report w1 5 0 5 10 marked x 12 " + binding());
		cppcut_assert_equal(std::string("refused:bad_args"), result(out2));
		cppcut_assert_equal(false, stg->left_fence_started());
		cppcut_assert_equal(std::string("ok"), stg->get_left_guard_status().state);
		lf::marker m;
		std::string why;
		cppcut_assert_equal(static_cast<int>(lf::absent), static_cast<int>(lf::read(dir, m, why)));
	}

	void test_p0_then_the_marked_fence_through_the_ops()
	{
		prepare_master();
		// the generation is what the operator installed: another one is refused like any window command
		cppcut_assert_equal(std::string("refused:stale_leader"), result(run(p0_line("w1", 4))));
		cppcut_assert_equal(std::string("refused:not_installed"), result(run(p0_line("w1", 6))));
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		cppcut_assert_equal(std::string("already"), result(run(p0_line())));
		// V1 is not applied yet / the node is still the active master: nothing is fenced (the gate stays open)
		map_self(cluster::role_master, cluster::state_active, 5);
		cppcut_assert_equal(std::string("not_fenced:still_master"), result(run(fence_line())));
		cppcut_assert_equal(false, stg->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(stg, "still-open", "v"));
		// V1: the master/down placeholder
		map_self(cluster::role_master, cluster::state_down, 6);
		const std::string out = run(fence_line());
		cppcut_assert_equal(std::string("fenced"), result(out));
		cppcut_assert_equal(std::string("1"), stat(out, "fence_marker_durable"));
		cppcut_assert_equal(std::string("1"), stat(out, "fence_drained"));
		lf::marker m;
		std::string why;
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(std::string("fenced"), m.state);
		// the answer carries the L the marker holds, and the copy is at it
		cppcut_assert_equal(boost::lexical_cast<std::string>(m.last_lsn), stat(out, "fence_latest_seq"));
		cppcut_assert_equal(m.last_lsn, stg->get_latest_sequence_number());
		cppcut_assert_equal(-1, left_test::set_string(stg, "after-fence", "v"));
		// the repeat is idempotent and gives the same L
		const std::string again = run(fence_line());
		cppcut_assert_equal(std::string("fenced"), result(again));
		cppcut_assert_equal(stat(out, "fence_latest_seq"), stat(again, "fence_latest_seq"));
		// a cancel after the fence is refused
		cppcut_assert_equal(std::string("refused:fence_started"), result(run("left_pending_cancel w1 5")));
	}

	void test_a_marked_fence_without_p0_or_with_another_binding_fences_nothing()
	{
		prepare_master();
		map_self(cluster::role_master, cluster::state_down, 6);
		cppcut_assert_equal(std::string("refused:no_p0"), result(run(fence_line())));
		cppcut_assert_equal(false, stg->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(stg, "still-open", "v"));
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		// another binding: the window's copy id differs
		const std::string bad = "fence_report w1 5 0 5 10 marked 7 12 " + stg->get_source_epoch() + " other:1 " + stg->get_master_id()
			+ " " + stg->get_incarnation() + " " + stg->get_master_id() + " succ-inc succ-uuid:3";
		cppcut_assert_equal(std::string("refused:binding_mismatch"), result(run(bad)));
		cppcut_assert_equal(std::string("refused:no_p0"), result(run(fence_line("other-window"))));
		cppcut_assert_equal(false, stg->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(stg, "still-open-2", "v"));
	}

	void test_a_forward_still_in_flight_holds_the_answer_but_not_the_gate()
	{
		prepare_master();
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		map_self(cluster::role_master, cluster::state_down, 6);
		stats_object->repl_in_flight_add("replica:1");
		const std::string held = run(fence_line("w1", 5, 5, 40));
		cppcut_assert_equal(std::string("not_drained"), result(held));
		// F1 ran (nothing is written any more) but F4 did not: the marker still says pending, and no L is answered
		cppcut_assert_equal(true, stg->left_fence_started());
		cppcut_assert_equal(-1, left_test::set_string(stg, "x", "v"));
		cppcut_assert_equal(std::string("<absent>"), stat(held, "fence_marker_durable"));
		lf::marker m;
		std::string why;
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(std::string("pending"), m.state);
		stats_object->repl_in_flight_sub("replica:1");
		const std::string done = run(fence_line("w1", 5, 5, 40));
		cppcut_assert_equal(std::string("fenced"), result(done));
		cppcut_assert_equal(std::string("1"), stat(done, "fence_marker_durable"));
	}

	void test_an_unmarked_fence_report_is_what_it_was()
	{
		prepare_master();
		map_self(cluster::role_master, cluster::state_down, 6);
		const std::string out = run("fence_report w1 5 0 5 10");
		cppcut_assert_equal(std::string("fenced"), result(out));
		cppcut_assert_equal(std::string("<absent>"), stat(out, "fence_marker_durable"));
		cppcut_assert_equal(false, stg->left_fence_started());
		cppcut_assert_equal(std::string("ok"), stg->get_left_guard_status().state);
		lf::marker m;
		std::string why;
		cppcut_assert_equal(static_cast<int>(lf::absent), static_cast<int>(lf::read(dir, m, why)));
		// the copy is still writable: an unmarked window changes nothing of the old master's behaviour
		cppcut_assert_equal(0, left_test::set_string(stg, "after-unmarked-fence", "v"));
	}

	void test_the_cancel_through_the_op()
	{
		prepare_master();
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		cppcut_assert_equal(std::string("refused:other_window"), result(run("left_pending_cancel w2 5")));
		cppcut_assert_equal(std::string("cancelled"), result(run("left_pending_cancel w1 5")));
		cppcut_assert_equal(std::string("already"), result(run("left_pending_cancel w1 5")));
		cppcut_assert_equal(std::string("ok"), stg->get_left_guard_status().state);
		cppcut_assert_equal(0, left_test::set_string(stg, "after-cancel", "v"));
		map_self(cluster::role_master, cluster::state_down, 6);
		cppcut_assert_equal(std::string("refused:no_p0"), result(run(fence_line())));
	}

	void test_the_unfence_commands_do_not_exist_whatever_the_state_and_whenever_they_arrive()
	{
		// before any generation is installed, with the copy serving, pending and fenced: always the same answer, and nothing moves
		const char* lines[] = {
			"left_fence_release w1 5",
			"left_fence_release w1 5 n1 99 extra",
			"left_fence_release_begin w1 5",
			"left_fence_release_begin w1 5 n1 4",
			"left_fence_release_commit w1 5 nonce-1",
			"left_fence_release_commit w1 6 nonce-1 0 1",
		};
		for (size_t i = 0; i < 6; i++) {
			cppcut_assert_equal(std::string("refused:release_unsupported"), result(run(lines[i])));
		}
		prepare_master();
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		map_self(cluster::role_master, cluster::state_down, 6);
		cppcut_assert_equal(std::string("fenced"), result(run(fence_line())));
		const uint64_t latest = stg->get_latest_sequence_number();
		for (size_t i = 0; i < 6; i++) {
			cppcut_assert_equal(std::string("refused:release_unsupported"), result(run(lines[i])));
		}
		cppcut_assert_equal(std::string("fenced"), stg->get_left_guard_status().state);
		cppcut_assert_equal(latest, stg->get_latest_sequence_number());
		cppcut_assert_equal(-1, left_test::set_string(stg, "x", "v"));
		lf::marker m;
		std::string why;
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(std::string("fenced"), m.state);
	}

	// ---- the node map gate ---------------------------------------------------------------------------------------------

	void fence_the_copy()
	{
		prepare_master();
		// the node is the active master of the partition (its first map, version 5), then the window: P0, V1 (master/down), the fence
		map_self(cluster::role_master, cluster::state_active, 5);
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		map_self(cluster::role_master, cluster::state_down, 6);
		cppcut_assert_equal(std::string("fenced"), result(run(fence_line())));
	}

	cluster::role role_of_self() {
		cluster::role r = cluster::role_proxy;
		cluster::state s = cluster::state_active;
		int p = -1;
		cppcut_assert_equal(true, mc->get_own_assignment(r, s, p));
		return r;
	}

	cluster::state state_of_self() {
		cluster::role r = cluster::role_proxy;
		cluster::state s = cluster::state_active;
		int p = -1;
		cppcut_assert_equal(true, mc->get_own_assignment(r, s, p));
		return s;
	}

	void test_a_node_map_that_makes_a_fenced_node_the_master_is_not_applied_to_it()
	{
		mc->set_storage(stg);
		fence_the_copy();
		cppcut_assert_equal(static_cast<int>(cluster::role_master), static_cast<int>(role_of_self()));
		cppcut_assert_equal(static_cast<int>(cluster::state_down), static_cast<int>(state_of_self()));
		mc->take_map_refusal();
		// V1' (a state-only change: master/down -> master/active; no role changes, no role check sees it)
		map_self(cluster::role_master, cluster::state_active, 7);
		cppcut_assert_equal(static_cast<int>(cluster::role_master), static_cast<int>(role_of_self()));
		cppcut_assert_equal(static_cast<int>(cluster::state_down), static_cast<int>(state_of_self()));
		const std::string refusal = mc->take_map_refusal();
		cppcut_assert_equal(std::string("left_fenced_refused:map_self_master"), refusal.substr(0, 35));
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());		// taken
		// an older or newer version, the same
		map_self(cluster::role_master, cluster::state_active, 100);
		cppcut_assert_equal(static_cast<int>(cluster::state_down), static_cast<int>(state_of_self()));
		cppcut_assert_equal(false, mc->take_map_refusal().empty());
		// the map version itself is taken (the node is in the map as everyone else's view of it), the node is not a master
		cppcut_assert_equal(static_cast<uint64_t>(100), mc->get_node_map_version());
		cppcut_assert_operator(mc->get_map_refusals(), >=, static_cast<uint64_t>(2));
		// the same V1' map again, and a map that repeats V1 (master/down): the latter is accepted as it is
		map_self(cluster::role_master, cluster::state_down, 101);
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
		cppcut_assert_equal(static_cast<int>(cluster::state_down), static_cast<int>(state_of_self()));
		// V2: the node is no longer in the master's seat (proxy): accepted
		map_self(cluster::role_proxy, cluster::state_active, 102);
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
		cppcut_assert_equal(static_cast<int>(cluster::role_proxy), static_cast<int>(role_of_self()));
		// and now, as a proxy, a map that makes it a master of any state is refused: a role change into Master
		map_self(cluster::role_master, cluster::state_down, 103);
		cppcut_assert_equal(static_cast<int>(cluster::role_proxy), static_cast<int>(role_of_self()));
		cppcut_assert_equal(false, mc->take_map_refusal().empty());
		map_self(cluster::role_master, cluster::state_active, 104);
		cppcut_assert_equal(static_cast<int>(cluster::role_proxy), static_cast<int>(role_of_self()));
		cppcut_assert_equal(false, mc->take_map_refusal().empty());
		// a Slave assignment is taken as a view, and nothing is started for it: no reconstruction, no replication client
		// (R-FROZEN: a frozen copy pulls nothing, applies nothing, receives no snapshot)
		map_self(cluster::role_slave, cluster::state_prepare, 105);
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
		cppcut_assert_equal(static_cast<int>(cluster::role_slave), static_cast<int>(role_of_self()));
		map_self(cluster::role_slave, cluster::state_active, 106);
		cppcut_assert_equal(static_cast<int>(cluster::role_slave), static_cast<int>(role_of_self()));
		// the copy was never changed by any of it
		cppcut_assert_equal(std::string("fenced"), stg->get_left_guard_status().state);
		cppcut_assert_equal(-1, left_test::set_string(stg, "x", "v"));
	}

	void test_the_first_map_of_a_fenced_node_cannot_make_it_a_master_either()
	{
		mc->set_storage(stg);
		fence_the_copy();
		delete mc;
		mc = new mock_cluster("self", 12121);		// a restarted flared: no map yet
		mc->set_storage(stg);
		map_self(cluster::role_master, cluster::state_active, 0);		// the registration answer (version 0 is accepted without a gate)
		cppcut_assert_equal(static_cast<int>(cluster::role_proxy), static_cast<int>(role_of_self()));
		cppcut_assert_equal(false, mc->take_map_refusal().empty());
	}

	void test_a_healthy_node_takes_every_map_as_before()
	{
		mc->set_storage(stg);
		prepare_master();
		map_self(cluster::role_master, cluster::state_active, 5);
		cppcut_assert_equal(static_cast<int>(cluster::role_master), static_cast<int>(role_of_self()));
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
		map_self(cluster::role_master, cluster::state_down, 6);
		map_self(cluster::role_master, cluster::state_active, 7);
		cppcut_assert_equal(static_cast<int>(cluster::state_active), static_cast<int>(state_of_self()));
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
		cppcut_assert_equal(static_cast<uint64_t>(0), mc->get_map_refusals());
	}

	void test_a_node_whose_window_was_prepared_but_not_fenced_still_takes_maps()
	{
		mc->set_storage(stg);
		prepare_master();
		cppcut_assert_equal(std::string("pending"), result(run(p0_line())));
		map_self(cluster::role_master, cluster::state_active, 5);
		map_self(cluster::role_master, cluster::state_down, 6);
		cppcut_assert_equal(static_cast<int>(cluster::state_down), static_cast<int>(state_of_self()));
		// a rollback of the window BEFORE the fence (V1' with a cancel): the guard says nothing, P0 is cancelled
		cppcut_assert_equal(std::string("cancelled"), result(run("left_pending_cancel w1 5")));
		map_self(cluster::role_master, cluster::state_active, 7);
		cppcut_assert_equal(static_cast<int>(cluster::state_active), static_cast<int>(state_of_self()));
		cppcut_assert_equal(std::string(""), mc->take_map_refusal());
	}
}

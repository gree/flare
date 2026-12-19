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
 *	test_op_history.cc
 *
 *	The `history` admin operation, the 100 ms window's lines in particular
 *	(docs/design-handover-window-100ms.md): every one carries the leader
 *	generation, and once a generation is installed the lines without one are
 *	refused.
 */
#include <cppcutter.h>

#include "connection_iostream.h"
#include "mock_cluster.h"

#include <app.h>
#include <op_history.h>
#include <storage_rocksdb.h>
#include <boost/lexical_cast.hpp>
#include <sys/stat.h>
#include <unistd.h>

using namespace gree::flare;

namespace test_op_history
{
	const char dir[] = "tmp_rocksdb_op_history";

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
		mkdir(dir, 0700);
		stg = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		stg->open();
		mc = new mock_cluster("self", 12121);
	}

	void teardown()
	{
		delete mc;
		mc = NULL;
		stg->close();
		delete stg;
		stg = NULL;
		cut_remove_path(dir, NULL);
		delete stats_object;
	}

	// one line in, the reply out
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

	void test_lines_are_parsed_by_their_shape()
	{
		run("fence_install 3");
		run("fence_install", -1);
		run("fence_install 3 4", -1);
		run("seal h 3 20 m i 100 9999 0 -", -1);					// one argument short
		run("seal h 3 20 m i 100 9999 0 - - -");				// complete
		run("open replica h 3 0 s:1 9999 m i 0 e1 e2 i2 -");
		run("open replica h 3 0 s:1 9999 m i 0 e1 e2 i2", -1);	// one short
		run("arm h 5 3");
		run("arm h 5");										// the legacy line
		run("discard h 3");
		run("discard h");									// the legacy line
		run("fence_report h 3 0 5 20");
		run("fence_report h 3 0 5", -1);
	}

	void test_legacy_lines_work_until_a_generation_is_installed()
	{
		const std::string dl = boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000);
		std::string out = run("promote_prepare h0 0 succ:1 " + dl);
		cut_assert_equal_string("prepared", result(out).c_str());
		out = run("discard h0");
		cut_assert_equal_string("discarded", result(out).c_str());
		out = run("fence_install 3");
		cut_assert_equal_string("installed", result(out).c_str());
		cut_assert_equal_string("3", stat(out, "fence_stored_gen").c_str());
		cut_assert_equal_string("none", stat(out, "fence_phase").c_str());
		// from now on a line without a generation is a stale (or old) operator's
		out = run("promote_prepare h1 0 succ:1 " + dl);
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		out = run("discard h1");
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		out = run("arm h1 5");
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		out = run("fence_install 2");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		cut_assert_equal_string("3", stat(out, "fence_stored_gen").c_str());
	}

	// the rollback to the previous release: its operator sends the old form after a generation was
	// installed by this release's operator that is gone now (docs/handover-window.md, "Rollback")
	void test_old_form_retires_the_generation_when_no_leader_is_acting()
	{
		const std::string dl = boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000);
		stg->set_fence_quiet_ms(150);
		run("fence_install 3");
		// the leader was heard from just now: still refused, and the generation stays
		std::string out = run("promote_prepare h1 0 succ:1 " + dl);
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		out = run("prepare h1 0 succ:1 e1 e2 1 m 99999999999 inc");
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		cut_assert_false(stg->history_gen_retired());
		// each leader operation, accepted or refused, restarts the quiet time
		usleep(100 * 1000);
		run("fence_install 3");
		usleep(100 * 1000);
		out = run("discard h1");
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		cut_assert_false(stg->history_gen_retired());
		// quiet: the old form is accepted and the generation is retired
		usleep(200 * 1000);
		out = run("promote_prepare h1 0 succ:1 " + dl);
		cut_assert_equal_string("prepared", result(out).c_str());
		cut_assert_true(stg->history_gen_retired());
		out = run("discard h1");
		cut_assert_equal_string("discarded", result(out).c_str());
		// after it the old generation's leader is stale, whatever its number
		out = run("fence_install 3");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("fence_install 2");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		const std::string mid = stg->get_master_id();
		out = run("open successor h2 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("arm h2 5 3");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("discard h2 3");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("fence_report h 3 0 5 10");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		// the old form keeps working; a NEWER leader installs its generation and the old form is refused again
		out = run("promote_prepare h3 0 succ:1 " + dl);
		cut_assert_equal_string("prepared", result(out).c_str());
		run("discard h3");
		out = run("fence_install 4");
		cut_assert_equal_string("installed", result(out).c_str());
		cut_assert_false(stg->history_gen_retired());
		out = run("promote_prepare h4 0 succ:1 " + dl);
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
	}

	void test_retirement_survives_a_restart_and_is_not_made_while_sealed()
	{
		const std::string dl = boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000);
		const std::string mid = stg->get_master_id();
		stg->set_fence_quiet_ms(0);
		run("fence_install 3");
		run("open successor h1 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		cut_assert_equal_int(0, stg->set_repl_last_lsn(20));
		std::string out = run("seal h1 3 20 " + mid + " old-inc 200 " + boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000) + " 41 - - -");
		cut_assert_equal_string("sealed", result(out).c_str());
		// a sealed record is a handover in doubt: not for an old-form operation to settle
		out = run("promote_prepare h9 0 succ:1 " + dl);
		cut_assert_equal_string("refused:gen_required", result(out).c_str());
		cut_assert_false(stg->history_gen_retired());
		run("discard h1 3");
		out = run("discard h9");
		cut_assert_equal_string("already", result(out).c_str());
		cut_assert_true(stg->history_gen_retired());
		stg->close();
		delete stg;
		stg = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		stg->open();
		cut_assert_true(stg->history_gen_retired());
		cut_assert_equal_string("refused:stale_leader", result(run("fence_install 3")).c_str());
	}

	void test_window_lines_open_seal_arm_discard()
	{
		const std::string mid = stg->get_master_id();
		const std::string dl = boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000);
		std::string out = run("open successor h1 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		cut_assert_equal_string("refused:not_installed", result(out).c_str());
		run("fence_install 3");
		out = run("open successor h1 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		cut_assert_equal_string("opened", result(out).c_str());
		cut_assert_equal_string("open", stat(out, "history_phase").c_str());
		cut_assert_equal_string("3", stat(out, "history_gen").c_str());
		const std::string e1 = stat(out, "history_to_epoch");
		cut_assert_true(e1 != "<absent>" && !e1.empty());
		out = run("open successor h1 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		cut_assert_equal_string("already", result(out).c_str());
		// the successor decides S: the cursor equals L, seal succeeds at once
		cut_assert_equal_int(0, stg->set_repl_last_lsn(20));
		out = run("seal h1 2 20 " + mid + " old-inc 200 " + boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000) + " 41 - - -");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("seal h1 3 20 " + mid + " old-inc 200 " + boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000) + " 41 - - -");
		cut_assert_equal_string("sealed", result(out).c_str());
		cut_assert_equal_string("sealed", stat(out, "history_phase").c_str());
		cut_assert_equal_string("41", stat(out, "history_armed").c_str());
		cut_assert_equal_string(e1.c_str(), stat(out, "history_to_epoch").c_str());
		out = run("arm h1 42 3");
		cut_assert_equal_string("armed", result(out).c_str());
		out = run("arm h1 42 2");
		cut_assert_equal_string("refused:stale_leader", result(out).c_str());
		out = run("discard h1 3");
		cut_assert_equal_string("discarded", result(out).c_str());
		out = run("discard h1 3");
		cut_assert_equal_string("already", result(out).c_str());
		out = run("fence_install 3");
		cut_assert_equal_string("h1", stat(out, "fence_done_hid").c_str());
		cut_assert_equal_string("discarded", stat(out, "fence_done_state").c_str());
		// an unreachable L ends as tail_behind within the wait
		run("open successor h2 3 0 me:1 " + dl + " " + mid + " old-inc 7 - - - -");
		out = run("seal h2 3 99 " + mid + " old-inc 60 " + boost::lexical_cast<std::string>(wal_pin::now_ms() + 60000) + " 0 - - -");
		cut_assert_equal_string("refused:tail_behind", result(out).c_str());
		// a number that is not one
		out = run("fence_install 3x");
		cut_assert_true(out.find("CLIENT_ERROR") != std::string::npos);
	}

	void test_fence_report_says_fenced_only_after_the_map_and_the_role_change()
	{
		cluster::node self;
		std::vector<cluster::node> v;
		self.node_server_name = "self";
		self.node_server_port = 12121;
		self.node_role = cluster::role_master;
		self.node_state = cluster::state_active;
		self.node_partition = 0;
		self.node_balance = 0;
		self.node_thread_type = 0;
		v.push_back(self);
		cut_assert_equal_int(0, mc->reconstruct_node(v, 4));
		cut_assert_equal_string("refused:not_installed", result(run("fence_report h 3 0 5 10")).c_str());
		run("fence_install 3");
		cut_assert_equal_string("refused:stale_leader", result(run("fence_report h 2 0 5 10")).c_str());
		// V1 (version 5) is not applied yet
		cut_assert_equal_string("not_fenced:map_version", result(run("fence_report h 3 0 5 10")).c_str());
		// the map is there but this node is still the active master of the partition
		cut_assert_equal_int(0, mc->reconstruct_node(v, 5));
		cut_assert_equal_string("not_fenced:still_master", result(run("fence_report h 3 0 5 10")).c_str());
		// V1: the old master is down (the master/down placeholder)
		v[0].node_state = cluster::state_down;
		cut_assert_equal_int(0, mc->reconstruct_node(v, 6));
		const std::string out = run("fence_report h 3 0 5 10");
		cut_assert_equal_string("fenced", result(out).c_str());
		cut_assert_equal_string("1", stat(out, "fence_drained").c_str());
		cut_assert_equal_string("6", stat(out, "fence_node_map_version").c_str());
		cppcut_assert_equal(boost::lexical_cast<std::string>(stg->get_latest_sequence_number()), stat(out, "fence_latest_seq"));
		cut_assert_equal_string(stg->get_source_epoch().c_str(), stat(out, "fence_epoch").c_str());
		cut_assert_equal_string(stg->get_master_id().c_str(), stat(out, "fence_master_id_now").c_str());
		cut_assert_equal_string(stg->get_incarnation().c_str(), stat(out, "fence_incarnation").c_str());
		cut_assert_equal_string("0", stat(out, "fence_proxy_write_dropped").c_str());
		// a forward still in flight is waited for on this side, bounded by wait_ms
		stats_object->repl_in_flight_add("replica:1");
		const std::string held = run("fence_report h 3 0 5 40");
		cut_assert_equal_string("not_drained", result(held).c_str());
		cut_assert_equal_string("0", stat(held, "fence_drained").c_str());
		stats_object->repl_in_flight_sub("replica:1");
		cut_assert_equal_string("fenced", result(run("fence_report h 3 0 5 40")).c_str());
	}
}

// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

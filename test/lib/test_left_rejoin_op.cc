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
 *  test_left_rejoin_op.cc
 *
 *  Old master continuation, stage 3, the ops and the wiring of the rejoin (design 6, 6.2, 8.2):
 *    - `history left_rejoin_grant / left_rejoin_revoke / left_exit` and `wal_pin renew`, `repl_left_confirm`, `repl_left_installed`: their shapes,
 *      their answers, what they refuse;
 *    - the confirm latch refuses another handover's P0 and fence on the successor (`left_confirm_busy`) and lets them through when it ends;
 *    - the grant op drives the decision (the successor is dialled over the node protocol: here nothing listens, and that is a wait);
 *    - the tcp peer against a canned server: the line it sends, the reply it reads, every way a reply is short of whole;
 *    - the stats the operator reads;
 *    - who may call what: the rejoin's entry points are the ops and the validator's tick, nothing else.
 */
#include <cppcutter.h>

#include "left_rejoin_world.h"

#include <op_history.h>
#include <op_wal_pin.h>
#include <left_rejoin_peer.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sys/socket.h>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>

using namespace std;
using namespace gree::flare;
using namespace left_world;

namespace test_left_rejoin_op
{
	const char dir_old[] = "tmp_lro_old";
	const char dir_succ[] = "tmp_lro_succ";

	set<storage_rocksdb*> live;
	world w;
	mock_cluster* old_mc = NULL;

	struct test_history : public op_history {
		test_history(shared_connection c, storage* st, cluster* cl) : op_history(c, st, cl) { }
		using op_history::_parse_text_server_parameters;
		using op_history::_run_server;
	};
	struct test_wal_pin : public op_wal_pin {
		test_wal_pin(shared_connection c, storage* st) : op_wal_pin(c, st) { }
		using op_wal_pin::_parse_text_server_parameters;
		using op_wal_pin::_run_server;
	};

	void setup()
	{
		w = world();
		old_mc = NULL;
		stats_object = new stats();
		stats_object->update_timestamp();
		storage_rocksdb::_test_wall_ms = 0;
		storage_rocksdb::_test_mono_ms = 0;
		unsetenv("FLARE_POD_UID");
	}

	void teardown()
	{
		storage_rocksdb::_test_wall_ms = 0;
		storage_rocksdb::_test_mono_ms = 0;
		unsetenv("FLARE_POD_UID");
		delete old_mc;
		old_mc = NULL;
		for (set<storage_rocksdb*>::iterator it = live.begin(); it != live.end(); ++it) {
			(*it)->set_count_record_on_close_for_test(false);
			(*it)->close();
			delete *it;
		}
		live.clear();
		delete w.succ_mc;
		w.succ_mc = NULL;
		cut_remove_path(dir_old, NULL);
		cut_remove_path(dir_succ, NULL);
		delete stats_object;
		stats_object = NULL;
	}

	// the cluster of the OLD master: this node is "old":12120, a Slave in Prepare of partition 0, and the master of partition 0 is
	// 127.0.0.1:1 (nothing listens there: a refused connection, at once)
	void make(bool slave_prepare = true)
	{
		build(w, dir_old, dir_succ, &live);
		old_mc = new mock_cluster("old", 12120);
		old_mc->set_node("old", 12120, cluster::role_slave, slave_prepare ? cluster::state_prepare : cluster::state_active, 0);
		cluster::node master = old_mc->set_node("127.0.0.1", 1, cluster::role_master, cluster::state_active, 0);
		old_mc->set_partition(0, master);
	}

	string run_history(storage_rocksdb* s, mock_cluster* mc, const string& line, int expect_parse = 0)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		test_history op(sc, s, mc);
		cppcut_assert_equal(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) return "";
		op._run_server();
		return c->get_output();
	}

	string stat(const string& out, const string& name)
	{
		return stat_of(lines_of(out), name);
	}

	string grant_line(const lr::grant_line& g)
	{
		ostringstream o;
		o << "left_rejoin_grant " << g.hid << " " << g.gen << " " << g.grant_id << " " << g.d2 << " " << g.dg << " " << g.expires_ms << " "
			<< g.leader_epoch << " " << g.map_version << " " << g.left_copy_id;
		return o.str();
	}

	// ---- the shapes ---------------------------------------------------------------------------------------------------

	void test_the_new_history_lines_are_parsed_by_their_shape()
	{
		make();
		const lr::grant_line g = grant_of(w);
		const string ok = grant_line(g);
		run_history(w.old_s, old_mc, ok, 0);
		run_history(w.old_s, old_mc, ok + " extra", -1);
		run_history(w.old_s, old_mc, ok.substr(0, ok.rfind(' ')), -1);
		run_history(w.old_s, old_mc, "left_rejoin_revoke w1 g1", 0);
		run_history(w.old_s, old_mc, "left_rejoin_revoke w1", -1);
		run_history(w.old_s, old_mc, "left_rejoin_revoke w1 g1 x", -1);
		run_history(w.old_s, old_mc, "left_exit ap-1 rebuild uid-1 cid:1 w1 hold:no_grant 99999999999999", 0);
		run_history(w.old_s, old_mc, "left_exit ap-1 rebuild uid-1 cid:1 w1 hold:no_grant", -1);
		// a bad number is a client error and nothing was done
		const string bad = run_history(w.old_s, old_mc, "left_rejoin_grant w1 x g1 " + g.d2 + " " + g.dg + " 5 7 13 c:1");
		cppcut_assert_equal(true, bad.find("CLIENT_ERROR") != string::npos);
		const string bad2 = run_history(w.old_s, old_mc, "left_exit ap-1 rebuild uid-1 cid:1 w1 hold:no_grant soon");
		cppcut_assert_equal(true, bad2.find("CLIENT_ERROR") != string::npos);
		destroy(w);
	}

	void test_a_fence_generation_does_not_make_the_new_lines_gen_required()
	{
		// the old master holds an installed leader generation: lines without one are refused ... but these carry their own binding
		make();
		cppcut_assert_equal(true, w.old_s->get_fence_gen() > 0);
		const string out = run_history(w.old_s, old_mc, "left_rejoin_revoke w1 g1");
		cppcut_assert_equal(string("already"), stat(out, "history_result"));
		const string out2 = run_history(w.old_s, old_mc, "left_exit ap-1 rebuild uid-1 cid:1 - nope 99999999999999");
		cppcut_assert_equal(true, stat(out2, "history_result").find("refused:") == 0);
		destroy(w);
	}

	// ---- the grant op drives the decision ------------------------------------------------------------------------------

	void test_the_grant_op_accepts_the_grant_and_decides_at_once_nothing_listens_so_it_waits()
	{
		make();
		const lr::grant_line g = grant_of(w);
		const string out = run_history(w.old_s, old_mc, grant_line(g));
		cppcut_assert_equal(string("accepted"), stat(out, "history_result"));
		cppcut_assert_equal(string("wait"), stat(out, "left_rejoin_kind"));
		cppcut_assert_equal(string("unobservable"), stat(out, "left_rejoin_reason"));
		cppcut_assert_equal(w.e1, w.old_s->get_source_epoch());
		cppcut_assert_equal(string("fenced"), string(lg::state_name(w.old_s->get_left_guard_state())));
		// the same grant again: idempotent, and decides again
		const string again = run_history(w.old_s, old_mc, grant_line(g));
		cppcut_assert_equal(string("already"), stat(again, "history_result"));
		cppcut_assert_equal(string("wait"), stat(again, "left_rejoin_kind"));
		destroy(w);
	}

	void test_the_grant_op_refuses_what_check_grant_refuses_and_decides_nothing()
	{
		make();
		lr::grant_line g = grant_of(w);
		g.leader_epoch = 8;
		g.dg = lr::grant_dg_hex(g);
		const string out = run_history(w.old_s, old_mc, grant_line(g));
		cppcut_assert_equal(string("refused:other_window"), stat(out, "history_result"));
		cppcut_assert_equal(string("<absent>"), stat(out, "left_rejoin_kind"));
		destroy(w);
	}

	void test_a_grant_for_a_node_that_is_not_a_slave_in_prepare_is_taken_but_decides_nothing()
	{
		make(false);			// the map has it Active: not the rejoin's case
		const string out = run_history(w.old_s, old_mc, grant_line(grant_of(w)));
		cppcut_assert_equal(string("accepted"), stat(out, "history_result"));
		cppcut_assert_equal(string("skip"), stat(out, "left_rejoin_kind"));
		cppcut_assert_equal(string("not_eligible"), stat(out, "left_rejoin_reason"));
		destroy(w);
	}

	void test_the_revoke_op_takes_the_grant_back_for_its_hid_and_id_only()
	{
		make();
		const lr::grant_line g = grant_of(w);
		run_history(w.old_s, old_mc, grant_line(g));
		cppcut_assert_equal(string("already"), stat(run_history(w.old_s, old_mc, "left_rejoin_revoke w1 other"), "history_result"));
		cppcut_assert_equal(string("already"), stat(run_history(w.old_s, old_mc, "left_rejoin_revoke w2 " + g.grant_id), "history_result"));
		cppcut_assert_equal(string("revoked"), stat(run_history(w.old_s, old_mc, "left_rejoin_revoke w1 " + g.grant_id), "history_result"));
		const string out = run_history(w.old_s, old_mc, grant_line(g));
		cppcut_assert_equal(string("refused:revoked"), stat(out, "history_result"));
		destroy(w);
	}

	// ---- a human's exit, through the op ---------------------------------------------------------------------------------

	void test_the_exit_op_releases_a_frozen_copy_and_dispatches_its_reconstruction()
	{
		make();
		setenv("FLARE_POD_UID", "uid-1", 1);
		// held: the grant never came
		left_limits::table t = left_limits::shipped();
		t.left_grant_wait_ms = 1;
		w.old_s->set_left_limits_for_test(t);
		const uint64_t base = wal_pin::now_ms();
		storage_rocksdb::_test_wall_ms = base;
		local_peer peer(w.succ_s, w.succ_mc);
		storage_rocksdb::left_rejoin_result r;
		w.old_s->left_rejoin_attempt(peer, true, 0, r);
		storage_rocksdb::_test_wall_ms = base + 5;
		w.old_s->left_rejoin_attempt(peer, true, 0, r);
		cppcut_assert_equal(string("hold:no_grant"), r.kind + ":" + r.reason);
		storage_rocksdb::_test_wall_ms = 0;
		ostringstream line;
		line << "left_exit ap-1 rebuild uid-1 " << w.old_copy << " " << w.hid << " hold:no_grant " << (wal_pin::now_ms() + 3600000);
		// a Master assignment is never released this way
		{
			mock_cluster mc("old", 12120);
			mc.set_node("old", 12120, cluster::role_master, cluster::state_active, 0);
			cppcut_assert_equal(string("refused:master_or_serving"), stat(run_history(w.old_s, &mc, line.str()), "history_result"));
			cppcut_assert_equal(static_cast<uint64_t>(0), mc.get_left_resume_calls());
		}
		cppcut_assert_equal(string("hold"), string(lg::state_name(w.old_s->get_left_guard_state())));
		const uint64_t resumed = old_mc->get_left_resume_calls();
		const string out = run_history(w.old_s, old_mc, line.str());
		cppcut_assert_equal(string("released"), stat(out, "history_result"));
		// the reconstruction the Slave / Prepare role asked for while the copy was frozen is dispatched now (asked once)
		cppcut_assert_equal(resumed + 1, old_mc->get_left_resume_calls());
		cppcut_assert_equal(string("ok"), string(lg::state_name(w.old_s->get_left_guard_state())));
		const string again = run_history(w.old_s, old_mc, line.str());
		cppcut_assert_equal(string("refused:spent"), stat(again, "history_result"));
		destroy(w);
	}

	// ---- the successor's ops --------------------------------------------------------------------------------------------

	string run_confirm(const string& line, int expect_parse = 0)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		op_confirm op(sc, w.succ_s, w.succ_mc);
		cppcut_assert_equal(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) return "";
		op._run_server();
		return c->get_output();
	}

	string run_installed(const string& line, int expect_parse = 0)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		op_installed op(sc, w.succ_s);
		cppcut_assert_equal(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) return "";
		op._run_server();
		return c->get_output();
	}

	void test_the_confirm_and_installed_ops_have_their_shapes_and_answers()
	{
		make();
		const lr::grant_line g = grant_of(w);
		run_confirm("w1 g1 " + g.d2 + " " + g.left_copy_id, -1);
		run_confirm("w1 g1 " + g.d2 + " " + g.left_copy_id + " 1 2", -1);
		run_installed("w1", -1);
		run_installed("w1 g1 x", -1);
		const string bad = run_confirm("w1 g1 " + g.d2 + " " + g.left_copy_id + " soon");
		cppcut_assert_equal(true, bad.find("CLIENT_ERROR") != string::npos);
		// refused: the reason is in the answer and there is no latch
		const string no = run_confirm("w-other g1 " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L));
		cppcut_assert_equal(string("refused:grant_mismatch"), stat(no, "left_confirm_result"));
		cppcut_assert_equal(string("<absent>"), stat(no, "left_confirm_nonce"));
		cppcut_assert_equal(false, w.succ_s->left_confirm_latched());
		// ok: the nonce, the lease, the latch's ttl and the latest sequence
		const string yes = run_confirm(g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L));
		cppcut_assert_equal(string("ok"), stat(yes, "left_confirm_result"));
		cppcut_assert_equal(true, stat(yes, "left_confirm_nonce") != "<absent>");
		cppcut_assert_equal(boost::lexical_cast<string>(left_limits::shipped().confirm_ttl_ms), stat(yes, "left_confirm_latch_ttl_ms"));
		cppcut_assert_equal(true, stat(yes, "left_confirm_pin_lease_deadline_ms") != "<absent>");
		cppcut_assert_equal(boost::lexical_cast<string>(w.succ_s->get_latest_sequence_number()), stat(yes, "left_confirm_latest"));
		cppcut_assert_equal(true, w.succ_s->left_confirm_latched());
		cppcut_assert_equal(string("refused:other_grant"), stat(run_installed(g.hid + " nope"), "left_installed_result"));
		cppcut_assert_equal(string("released"), stat(run_installed(g.hid + " " + g.grant_id), "left_installed_result"));
		cppcut_assert_equal(string("already"), stat(run_installed(g.hid + " " + g.grant_id), "left_installed_result"));
		destroy(w);
	}

	void test_the_confirm_op_asks_whether_this_node_is_the_active_master_of_the_records_partition()
	{
		make();
		const lr::grant_line g = grant_of(w);
		const string line = g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L);
		w.succ_mc->set_node("succ", 12122, cluster::role_slave, cluster::state_active, 0);
		cppcut_assert_equal(string("refused:not_master"), stat(run_confirm(line), "left_confirm_result"));
		w.succ_mc->set_node("succ", 12122, cluster::role_master, cluster::state_prepare, 0);
		cppcut_assert_equal(string("refused:not_master"), stat(run_confirm(line), "left_confirm_result"));
		w.succ_mc->set_node("succ", 12122, cluster::role_master, cluster::state_active, 4);
		cppcut_assert_equal(string("refused:not_master"), stat(run_confirm(line), "left_confirm_result"));
		w.succ_mc->set_node("succ", 12122, cluster::role_master, cluster::state_active, 0);
		cppcut_assert_equal(string("ok"), stat(run_confirm(line), "left_confirm_result"));
		destroy(w);
	}

	// ---- the latch and the next handover ---------------------------------------------------------------------------------

	storage_rocksdb::left_window_args next_window_of_successor()
	{
		storage_rocksdb::left_window_args a;
		a.hid = "w-next";
		a.gen = w.gen;
		a.partition = 0;
		a.leader_epoch = w.leader_epoch;
		a.map_version = w.map_version + 2;
		a.from_epoch = w.succ_s->get_source_epoch();
		a.left_copy_id = w.succ_s->get_copy_id();
		a.left_master_id = w.succ_s->get_master_id();
		a.left_incarnation = w.succ_s->get_incarnation();
		a.succ_master_id = a.left_master_id;
		a.succ_incarnation = "n-inc";
		a.succ_copy_id = "n-copy:1";
		return a;
	}

	string p0_line(const storage_rocksdb::left_window_args& a)
	{
		ostringstream o;
		o << "left_pending " << a.hid << " " << a.gen << " 0 " << a.leader_epoch << " " << a.map_version << " " << a.from_epoch << " " << a.left_copy_id
			<< " " << a.left_master_id << " " << a.left_incarnation << " " << a.succ_master_id << " " << a.succ_incarnation << " " << a.succ_copy_id;
		return o.str();
	}

	string fence_line(const storage_rocksdb::left_window_args& a, bool marked)
	{
		ostringstream o;
		o << "fence_report " << a.hid << " " << a.gen << " 0 5 10";
		if (marked) {
			o << " marked " << a.leader_epoch << " " << a.map_version << " " << a.from_epoch << " " << a.left_copy_id << " " << a.left_master_id
				<< " " << a.left_incarnation << " " << a.succ_master_id << " " << a.succ_incarnation << " " << a.succ_copy_id;
		}
		return o.str();
	}

	void test_while_the_confirm_latch_is_held_no_other_handover_is_prepared_or_fenced_on_the_successor()
	{
		make();
		const lr::grant_line g = grant_of(w);
		storage_rocksdb::_test_mono_ms = 9000000;
		cppcut_assert_equal(string("ok"), stat(run_confirm(g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L)), "left_confirm_result"));
		const storage_rocksdb::left_window_args next = next_window_of_successor();
		const string held_p0 = run_history(w.succ_s, w.succ_mc, p0_line(next));
		cppcut_assert_equal(string("refused:left_confirm_busy"), stat(held_p0, "history_result"));
		cppcut_assert_equal(string("refused:left_confirm_busy"), stat(run_history(w.succ_s, w.succ_mc, fence_line(next, true)), "history_result"));
		cppcut_assert_equal(string("refused:left_confirm_busy"), stat(run_history(w.succ_s, w.succ_mc, fence_line(next, false)), "history_result"));
		// nothing was changed by them
		cppcut_assert_equal(string("ok"), string(lg::state_name(w.succ_s->get_left_guard_state())));
		copy_state::record cs;
		cppcut_assert_equal(true, w.succ_s->get_copy_state(cs));
		cppcut_assert_equal(true, cs.kind != "left_pending");
		// the latch ends (installed): the next window is prepared as it always was
		cppcut_assert_equal(string("released"), stat(run_installed(g.hid + " " + g.grant_id), "left_installed_result"));
		cppcut_assert_equal(string("pending"), stat(run_history(w.succ_s, w.succ_mc, p0_line(next)), "history_result"));
		destroy(w);
	}

	void test_the_latch_that_ran_out_lets_the_next_handover_through()
	{
		make();
		const lr::grant_line g = grant_of(w);
		storage_rocksdb::_test_mono_ms = 9000000;
		cppcut_assert_equal(string("ok"), stat(run_confirm(g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L)), "left_confirm_result"));
		storage_rocksdb::_test_mono_ms = 9000000 + left_limits::shipped().confirm_ttl_ms;
		const storage_rocksdb::left_window_args next = next_window_of_successor();
		cppcut_assert_equal(string("pending"), stat(run_history(w.succ_s, w.succ_mc, p0_line(next)), "history_result"));
		destroy(w);
	}

	void test_a_confirm_is_refused_while_another_window_is_prepared_on_the_successor()
	{
		make();
		const lr::grant_line g = grant_of(w);
		const storage_rocksdb::left_window_args next = next_window_of_successor();
		cppcut_assert_equal(string("pending"), stat(run_history(w.succ_s, w.succ_mc, p0_line(next)), "history_result"));
		const string out = run_confirm(g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L));
		cppcut_assert_equal(string("refused:handover_in_progress"), stat(out, "left_confirm_result"));
		destroy(w);
	}

	// ---- the pin's renewal -----------------------------------------------------------------------------------------------

	string run_pin(const string& line, int expect_parse = 0)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		test_wal_pin op(sc, w.succ_s);
		cppcut_assert_equal(expect_parse, op._parse_text_server_parameters());
		if (expect_parse != 0) return "";
		op._run_server();
		return c->get_output();
	}

	void test_the_wal_pin_renew_command_is_for_the_old_masters_owner_and_the_grant_it_was_confirmed_for()
	{
		make();
		const lr::grant_line g = grant_of(w);
		run_pin("renew " + g.hid + " " + g.left_copy_id + " " + g.grant_id + " " + g.d2, -1);			// the owner word is `left:<copy>`
		run_pin("renew " + g.hid + " left:" + g.left_copy_id + " " + g.grant_id, -1);
		run_pin("renew " + g.hid + " left:" + g.left_copy_id + " " + g.grant_id + " " + g.d2 + " x", -1);
		run_pin("renew " + g.hid + " left: " + g.grant_id + " " + g.d2, -1);
		const string line = "renew " + g.hid + " left:" + g.left_copy_id + " " + g.grant_id + " " + g.d2;
		// before the confirm: the durable record binds, d2 is the record's own, so it renews
		cppcut_assert_equal(true, stat(run_pin(line), "wal_pin_result") == "renewed" || stat(run_pin(line), "wal_pin_result") == "capped");
		// a d2 that is not the record's, another window, another owner: refused
		cppcut_assert_equal(string("refused:not_confirmed"), stat(run_pin("renew " + g.hid + " left:" + g.left_copy_id + " " + g.grant_id + " " + string(64, 'b')), "wal_pin_result"));
		cppcut_assert_equal(string("refused:not_confirmed"), stat(run_pin("renew w-other left:" + g.left_copy_id + " " + g.grant_id + " " + g.d2), "wal_pin_result"));
		cppcut_assert_equal(string("refused:not_confirmed"), stat(run_pin("renew " + g.hid + " left:someone:1 " + g.grant_id + " " + g.d2), "wal_pin_result"));
		// release is what it was (the follower pin, and the old master's owner on its own)
		cppcut_assert_equal(string("released"), stat(run_pin("release " + g.hid + " left:" + g.left_copy_id), "wal_pin_result"));
		cppcut_assert_equal(string("refused:no_owner"), stat(run_pin(line), "wal_pin_result"));
		destroy(w);
	}

	// ---- the tcp peer against a canned server ---------------------------------------------------------------------------

	struct canned {
		int fd;
		int port;
		pthread_t th;
		vector<string> replies;		// one per connection
		vector<string> requests;
		pthread_mutex_t mu;
		bool silent_close;
		canned(): fd(-1), port(0), silent_close(false) { pthread_mutex_init(&mu, NULL); }
		~canned() { if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); pthread_join(th, NULL); } pthread_mutex_destroy(&mu); }
		static void* serve(void* p) {
			canned* c = static_cast<canned*>(p);
			for (size_t i = 0; i < c->replies.size(); i++) {
				const int s = accept(c->fd, NULL, NULL);
				if (s < 0) break;
				string req;
				char ch;
				while (read(s, &ch, 1) == 1) {
					req += ch;
					if (ch == '\n') break;
				}
				pthread_mutex_lock(&c->mu);
				c->requests.push_back(req);
				pthread_mutex_unlock(&c->mu);
				const string rep = c->replies[i];
				if (!rep.empty()) {
					ssize_t n = write(s, rep.data(), rep.size());
					(void)n;
				}
				close(s);
			}
			return NULL;
		}
		void start() {
			fd = socket(AF_INET, SOCK_STREAM, 0);
			int on = 1;
			setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
			struct sockaddr_in a;
			memset(&a, 0, sizeof(a));
			a.sin_family = AF_INET;
			a.sin_addr.s_addr = inet_addr("127.0.0.1");
			a.sin_port = 0;
			cppcut_assert_equal(0, bind(fd, (struct sockaddr*)&a, sizeof(a)));
			socklen_t l = sizeof(a);
			getsockname(fd, (struct sockaddr*)&a, &l);
			port = ntohs(a.sin_port);
			cppcut_assert_equal(0, listen(fd, 8));
			pthread_create(&th, NULL, &canned::serve, this);
		}
	};

	void test_the_tcp_peer_sends_one_line_per_question_and_reads_up_to_end()
	{
		canned srv;
		srv.replies.push_back("EPOCH E2 150 inc mid\r\nCOPY c:1\r\nREASON continued\r\nCONTINUATION none absent\r\nEND\r\n");
		srv.replies.push_back("STAT left_confirm_result ok\r\nSTAT left_confirm_nonce n1\r\nEND\r\n");
		srv.replies.push_back("STAT left_installed_result released\r\nEND\r\n");
		srv.start();
		mock_cluster mc("old", 12120);
		cluster::node m = mc.set_node("127.0.0.1", srv.port, cluster::role_master, cluster::state_active, 0);
		mc.set_partition(0, m);
		boost::shared_ptr<left_peer> peer(new_left_peer_tcp(&mc, 0));
		vector<string> lines;
		cppcut_assert_equal(true, peer->probe("E1", lines));
		cppcut_assert_equal(static_cast<size_t>(4), lines.size());
		cppcut_assert_equal(string("EPOCH E2 150 inc mid"), lines[0]);
		cppcut_assert_equal(string("COPY c:1"), lines[1]);
		cppcut_assert_equal(true, peer->confirm("w1", "g1", string(64, 'a'), "cid:3", 100, lines));
		cppcut_assert_equal(string("left_confirm_result ok"), lines[0].substr(5));
		cppcut_assert_equal(true, peer->installed("w1", "g1", lines));
		pthread_mutex_lock(&srv.mu);
		cppcut_assert_equal(static_cast<size_t>(3), srv.requests.size());
		cppcut_assert_equal(string("repl_continuation E1 copy\r\n"), srv.requests[0]);
		cppcut_assert_equal(string("repl_left_confirm w1 g1 " + string(64, 'a') + " cid:3 100\r\n"), srv.requests[1]);
		cppcut_assert_equal(string("repl_left_installed w1 g1\r\n"), srv.requests[2]);
		pthread_mutex_unlock(&srv.mu);
	}

	void test_the_tcp_peer_reports_every_way_a_reply_is_short_of_whole()
	{
		canned srv;
		srv.replies.push_back("EPOCH E2 150 inc mid\r\n");					// the connection closes before END
		srv.replies.push_back("SERVER_ERROR not_supported\r\n");				// an error line
		srv.replies.push_back("CLIENT_ERROR bad\r\nEND\r\n");
		srv.replies.push_back("");											// nothing at all
		srv.start();
		mock_cluster mc("old", 12120);
		cluster::node m = mc.set_node("127.0.0.1", srv.port, cluster::role_master, cluster::state_active, 0);
		mc.set_partition(0, m);
		boost::shared_ptr<left_peer> peer(new_left_peer_tcp(&mc, 0));
		vector<string> lines;
		cppcut_assert_equal(false, peer->probe("E1", lines));
		cppcut_assert_equal(false, peer->probe("E1", lines));
		cppcut_assert_equal(false, peer->probe("E1", lines));
		cppcut_assert_equal(false, peer->probe("E1", lines));
		// no master known for the partition, and a partition that is not one
		mock_cluster nomaster("old", 12120);
		boost::shared_ptr<left_peer> p2(new_left_peer_tcp(&nomaster, 0));
		cppcut_assert_equal(false, p2->probe("E1", lines));
		boost::shared_ptr<left_peer> p3(new_left_peer_tcp(&mc, -1));
		cppcut_assert_equal(false, p3->probe("E1", lines));
		// a master nothing listens at
		mock_cluster dead("old", 12120);
		cluster::node dm = dead.set_node("127.0.0.1", 1, cluster::role_master, cluster::state_active, 0);
		dead.set_partition(0, dm);
		boost::shared_ptr<left_peer> p4(new_left_peer_tcp(&dead, 0));
		cppcut_assert_equal(false, p4->confirm("w1", "g1", string(64, 'a'), "cid:3", 100, lines));
	}

	// ---- the stats the operator reads -------------------------------------------------------------------------------------

	string stats_of(storage_rocksdb* s)
	{
		// the rejoin's stats are printed by op_stats from get_left_rejoin_status(): the same values are read here
		const storage_rocksdb::left_rejoin_status st = s->get_left_rejoin_status();
		ostringstream o;
		o << (st.grant_present ? 1 : 0) << "|" << st.last_kind << ":" << st.last_reason << "|" << (st.installed_record ? st.installed_hid + " " + st.installed_grant_id : string("-"));
		return o.str();
	}

	void test_the_status_says_nothing_until_there_is_something_to_say_and_then_what_became_of_it()
	{
		make();
		cppcut_assert_equal(string("0|:|-"), stats_of(w.old_s));
		local_peer peer(w.succ_s, w.succ_mc);
		const lr::grant_line g = grant_of(w);
		string res;
		w.old_s->left_rejoin_grant(g, res);
		storage_rocksdb::left_rejoin_result r;
		w.old_s->left_rejoin_attempt(peer, true, 0, r);
		cppcut_assert_equal(string("1|installed:continued|") + w.hid + " " + g.grant_id, stats_of(w.old_s));
		destroy(w);
	}

	// ---- who may call what -------------------------------------------------------------------------------------------------

	bool read_src(const string& name, string& out)
	{
		const char* roots[] = { "../../src/lib/", "../src/lib/", "src/lib/", "../../../src/lib/" };
		for (size_t i = 0; i < sizeof(roots) / sizeof(roots[0]); i++) {
			ifstream f((string(roots[i]) + name).c_str());
			if (f) {
				out.assign(istreambuf_iterator<char>(f), istreambuf_iterator<char>());
				return true;
			}
		}
		return false;
	}

	void test_the_rejoin_is_entered_only_from_the_ops_and_the_validators_tick()
	{
		const char* files[] = { "cluster.cc", "handler_reconstruction.cc", "handler_wal_follower.cc", "handler_monitor.cc", "storage_rocksdb.cc",
			"storage_rocksdb_handover.cc", "storage_rocksdb_leftguard.cc", "op_node_sync.cc", "op_stats.cc", "op_wal_pin.cc", "op_repl_left_confirm.cc",
			"op_repl_continuation.cc", "left_rejoin_peer.cc" };
		for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
			string src;
			if (!read_src(files[i], src)) {
				cut_omit("src/lib is not reachable from the test directory");
			}
			const char* callers[] = { "left_rejoin_attempt(", "left_exit_approve(", "left_rejoin_grant(", "_left_install(", "_left_hold(", "_left_exit_release(" };
			for (size_t j = 0; j < 6; j++) {
				// the definitions live in storage_rocksdb_leftrejoin.cc; no other storage file calls them
				if (src.find(callers[j]) != string::npos) {
					cut_fail("%s mentions %s: only op_history.cc, handler_source_validator.cc and storage_rocksdb_leftrejoin.cc may", files[i], callers[j]);
				}
			}
		}
		string hist, val;
		cppcut_assert_equal(true, read_src("op_history.cc", hist));
		cppcut_assert_equal(true, read_src("handler_source_validator.cc", val));
		cppcut_assert_equal(true, hist.find("rdb->left_rejoin_attempt(") != string::npos);
		cppcut_assert_equal(true, val.find("lrdb->left_rejoin_attempt(") != string::npos);
		// the only things that move a window's evidence back are an install and a human's exit
		string rj;
		cppcut_assert_equal(true, read_src("storage_rocksdb_leftrejoin.cc", rj));
		// the install goes through the one gate token and writes with the wrapper, never `_db->` directly
		for (const char* w2 : { "_db->Put(", "_db->Delete(", "_db->Write(", "_db->Flush(", "_db->CompactRange(", "_db->SetOptions(" }) {
			if (rj.find(w2) != string::npos) cut_fail("storage_rocksdb_leftrejoin.cc writes with %s: it goes through the _w_* wrappers", w2);
		}
		cppcut_assert_equal(true, rj.find("gate_allow install_token;") != string::npos);
		// no consultation of the constants' approval: flared never decides to MARK anything
		cppcut_assert_equal(true, rj.find("continuation_approved") == string::npos);
	}
}

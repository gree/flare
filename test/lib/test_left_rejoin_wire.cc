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
 *  test_left_rejoin_wire.cc
 *
 *  Old master continuation, stage 3, the flared <-> operator ROUND TRIP without a cluster. Two real storages run a marked window the way the
 *  operator drives one, through the REAL ops and with the operator's own lines (the lines are the ones OldMasterContinuation.lean builds:
 *  leftPendingCmd, fenceReportMarkedCmd, the 15 word seal, leftRejoinGrantCmd, probeCmd, ...). What flared answers at every step is
 *  captured, normalised (ids and times replaced by names) and compared with test/lib/left_rejoin_wire_golden.txt, the file the operator's
 *  unit checks (FlareOperatorTests/UnitTestsLeftWire.lean) read and parse with the operator's own parsers. A change on either side of the wire
 *  that the other does not follow fails one of the two. To regenerate after an intended change: FLARE_LEFT_WIRE_GOLDEN_REGEN=1 (writes the
 *  file in the source tree; review the diff).
 */
#include <cppcutter.h>

#include "left_rejoin_world.h"

#include <op_history.h>
#include <fstream>
#include <iterator>
#include <map>
#include <regex>

using namespace std;
using namespace gree::flare;
using namespace left_world;

namespace test_left_rejoin_wire
{
	const char dir_old[] = "tmp_lrw_old";
	const char dir_succ[] = "tmp_lrw_succ";

	set<storage_rocksdb*> live;
	world w;
	mock_cluster* old_mc = NULL;

	struct test_history : public op_history {
		test_history(shared_connection c, storage* st, cluster* cl) : op_history(c, st, cl) { }
		using op_history::_parse_text_server_parameters;
		using op_history::_run_server;
	};

	void setup()
	{
		w = world();
		old_mc = NULL;
		stats_object = new stats();
		stats_object->update_timestamp();
	}

	void teardown()
	{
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

	string run_history(storage_rocksdb* s, mock_cluster* mc, const string& line)
	{
		boost::shared_ptr<connection_sstream> c(new connection_sstream(line + "\r\n"));
		shared_connection sc = c;
		test_history op(sc, s, mc);
		cppcut_assert_equal(0, op._parse_text_server_parameters());
		op._run_server();
		return c->get_output();
	}

	string stats_text(storage_rocksdb* s)
	{
		string out;
		const vector<pair<string, string> > p = s->left_stats_pairs();
		for (size_t i = 0; i < p.size(); i++) out += "STAT " + p[i].first + " " + p[i].second + "\r\n";
		return out;
	}

	// ids and times are replaced by names, so the golden does not move with every run
	map<string, string> names;
	string normalise(string text)
	{
		for (map<string, string>::iterator it = names.begin(); it != names.end(); ++it) {
			size_t at = 0;
			while ((at = text.find(it->first, at)) != string::npos) {
				text.replace(at, it->first.size(), it->second);
				at += it->second.size();
			}
		}
		// anything that still looks like a long hex digest or a wall clock in ms: replaced by a PARSEABLE stand-in (a number, a 64 digit
		// hex string; the digests in order a..., b..., c...), so the operator's parsers read the golden as they read the real thing
		text = regex_replace(text, regex("\\b1[0-9]{12}\\b"), "1700000000000");
		string out;
		size_t at = 0, n = 0;
		const regex hex64("[0-9a-f]{64}");
		smatch m;
		string rest = text;
		while (regex_search(rest, m, hex64)) {
			out += m.prefix().str() + string(64, static_cast<char>('a' + (n % 6)));
			rest = m.suffix().str();
			n++;
		}
		(void)at;
		return out + rest;
	}

	string section(const string& name, const string& body)
	{
		string b = normalise(body);
		string out = "== " + name + "\n";
		size_t p = 0;
		while (p < b.size()) {
			size_t e = b.find("\r\n", p);
			if (e == string::npos) e = b.size();
			string l = b.substr(p, e - p);
			if (!l.empty()) out += l + "\n";
			p = e + 2;
		}
		return out;
	}

	string golden_path()
	{
		// the same places test_left_digest.cc looks the golden of the digests in (the test directory is the working directory of the run, or its
		// source directory is named by the environment)
		vector<string> candidates;
		const char* base = getenv("TEST_BASE_DIR");
		if (base == NULL) base = getenv("BASE_DIR");
		if (base != NULL) candidates.push_back(string(base) + "/lib/left_rejoin_wire_golden.txt");
		candidates.push_back("lib/left_rejoin_wire_golden.txt");
		candidates.push_back("../lib/left_rejoin_wire_golden.txt");
		candidates.push_back("test/lib/left_rejoin_wire_golden.txt");
		candidates.push_back("left_rejoin_wire_golden.txt");
		for (size_t i = 0; i < candidates.size(); i++) {
			ifstream f(candidates[i].c_str());
			if (f) return candidates[i];
		}
		return "";
	}

	void test_what_flared_says_at_every_step_of_a_marked_window_is_the_golden_the_operator_parses()
	{
		string golden;
		string p0_stats, fence_stats;
		string P0_line, FENCE_line;
		build(w, dir_old, dir_succ, &live, 20, [&](const char* stage) {
			if (string(stage) == "after_p0") p0_stats = stats_text(w.old_s);
			if (string(stage) == "after_fence") fence_stats = stats_text(w.old_s);
		});
		// the names
		names["EPOCH-1"] = "E1";
		names[w.e2] = "E2";
		names[w.old_copy] = "OLDCOPY:1";
		names[w.succ_copy] = "SUCCCOPY:1";
		names[w.old_inc] = "OLDINC";
		names[w.succ_inc] = "SUCCINC";
		{
			// the copy ids carry a uuid: it is what is replaced; their generation stays
			const string o = w.old_copy.substr(0, w.old_copy.rfind(':'));
			const string s = w.succ_copy.substr(0, w.succ_copy.rfind(':'));
			names.erase(w.old_copy);
			names.erase(w.succ_copy);
			names[o] = "OLDUUID";
			names[s] = "SUCCUUID";
		}
		old_mc = new mock_cluster("old", 12120);
		old_mc->set_node("old", 12120, cluster::role_slave, cluster::state_prepare, 0);
		cluster::node master = old_mc->set_node("127.0.0.1", 1, cluster::role_master, cluster::state_active, 0);
		old_mc->set_partition(0, master);

		golden += section("old_stats_after_p0", p0_stats);
		golden += section("old_stats_fenced", fence_stats);

		// the successor's probe, as the operator asks it
		{
			boost::shared_ptr<connection_sstream> c(new connection_sstream(w.e1 + " copy\r\n"));
			shared_connection sc = c;
			op_probe op(sc, w.succ_s);
			cppcut_assert_equal(0, op._parse_text_server_parameters());
			op._run_server();
			golden += section("successor_probe", c->get_output());
		}
		// the successor's pin owner, as stats prints it (wal_pin_left_*)
		{
			const storage_rocksdb::wal_pin_status pw = w.succ_s->get_wal_pin_status();
			string out = "STAT wal_pin_state " + pw.state + "\r\n";
			if (pw.left_present) {
				out += "STAT wal_pin_left_owner " + pw.left_copy_id + "\r\nSTAT wal_pin_left_hid " + pw.left_hid + "\r\n";
			}
			golden += section("successor_pin", out);
		}
		// the grant line as the operator sends it, and what flared answers
		const lr::grant_line g = grant_of(w);
		ostringstream gl;
		gl << "left_rejoin_grant " << g.hid << " " << g.gen << " " << g.grant_id << " " << g.d2 << " " << g.dg << " " << g.expires_ms << " "
			<< g.leader_epoch << " " << g.map_version << " " << g.left_copy_id;
		golden += section("grant_reply", run_history(w.old_s, old_mc, gl.str()));
		golden += section("old_stats_granted", stats_text(w.old_s));
		// the confirm the old master's flared asks of the successor
		{
			boost::shared_ptr<connection_sstream> c(new connection_sstream(g.hid + " " + g.grant_id + " " + g.d2 + " " + g.left_copy_id + " " + boost::lexical_cast<string>(w.L) + "\r\n"));
			shared_connection sc = c;
			op_confirm op(sc, w.succ_s, w.succ_mc);
			cppcut_assert_equal(0, op._parse_text_server_parameters());
			op._run_server();
			string out = c->get_output();
			// the nonce is a uuid
			out = regex_replace(out, regex("left_confirm_nonce [0-9a-f-]{36}"), "left_confirm_nonce NONCE");
			golden += section("confirm_reply", out);
		}
		// the install (the grant op's own decision cannot dial; the driver is run with the successor's real ops)
		local_peer peer(w.succ_s, w.succ_mc);
		storage_rocksdb::left_rejoin_result r;
		w.old_s->left_rejoin_attempt(peer, true, 0, r);
		cppcut_assert_equal(string("installed:continued"), r.kind + ":" + r.reason);
		golden += section("old_stats_installed", stats_text(w.old_s));

		const string path = golden_path();
		const char* regen = getenv("FLARE_LEFT_WIRE_GOLDEN_REGEN");
		if (regen != NULL && regen[0] == '1') {
			const string out_path = path.empty() ? string("../../test/lib/left_rejoin_wire_golden.txt") : path;
			ofstream o(out_path.c_str());
			o << "# the flared <-> operator wire of a marked window (test_left_rejoin_wire.cc writes it; the operator's unit checks parse it)\n" << golden;
			cut_notify("golden written to %s", out_path.c_str());
			destroy(w);
			return;
		}
		if (path.empty()) {
			cut_omit("test/lib/left_rejoin_wire_golden.txt is not reachable from the test directory");
		}
		ifstream f(path.c_str());
		const string have((istreambuf_iterator<char>(f)), istreambuf_iterator<char>());
		const string want = "# the flared <-> operator wire of a marked window (test_left_rejoin_wire.cc writes it; the operator's unit checks parse it)\n" + golden;
		cppcut_assert_equal(want, have);
		destroy(w);
	}
}

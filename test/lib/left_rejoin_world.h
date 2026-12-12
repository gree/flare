/**
 *	left_rejoin_world.h
 *
 *	Helpers shared by the stage 3 cutter tests of the old master's rejoin: TWO REAL storages that went through a marked window the way the
 *	operator drives one (P0, the fence, then the successor's open / seal / arm / commit with the v2 record and the pin owner), a
 *	grant built from the successor's own record, and a peer that asks the successor through the REAL ops (repl_continuation,
 *	repl_left_confirm, repl_left_installed over an in-memory connection). Header only.
 */
#ifndef	LEFT_REJOIN_WORLD_H
#define	LEFT_REJOIN_WORLD_H

#include <cppcutter.h>

#include "connection_iostream.h"
#include "mock_cluster.h"
#include "left_test_util.h"

#include <app.h>
#include <op_repl_continuation.h>
#include <op_repl_left_confirm.h>
#include <storage_rocksdb.h>
#include <left_digest.h>
#include <left_fence_marker.h>
#include <left_guard.h>
#include <left_rejoin.h>
#include <left_rejoin_peer.h>
#include <copy_switch_fs.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <functional>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace left_world {

using namespace gree::flare;
using std::string;
using std::vector;
namespace lg = gree::flare::left_guard;
namespace lf = gree::flare::left_fence;
namespace ld = gree::flare::left_digest;
namespace lr = gree::flare::left_rejoin;

struct op_probe : public op_repl_continuation {
	op_probe(shared_connection c, storage* st) : op_repl_continuation(c, st) { }
	using op_repl_continuation::_parse_text_server_parameters;
	using op_repl_continuation::_run_server;
};
struct op_confirm : public op_repl_left_confirm {
	op_confirm(shared_connection c, storage* st, cluster* cl) : op_repl_left_confirm(c, st, cl) { }
	using op_repl_left_confirm::_parse_text_server_parameters;
	using op_repl_left_confirm::_run_server;
};
struct op_installed : public op_repl_left_installed {
	op_installed(shared_connection c, storage* st) : op_repl_left_installed(c, st) { }
	using op_repl_left_installed::_parse_text_server_parameters;
	using op_repl_left_installed::_run_server;
};

// the lines of a reply (without the line ending and without END)
inline vector<string> lines_of(const string& out) {
	vector<string> v;
	size_t p = 0;
	while (p < out.size()) {
		size_t e = out.find("\r\n", p);
		if (e == string::npos) e = out.size();
		const string l = out.substr(p, e - p);
		if (l == "END") break;
		if (!l.empty()) v.push_back(l);
		p = e + 2;
	}
	return v;
}

inline string stat_of(const vector<string>& lines, const string& name) {
	const string key = "STAT " + name + " ";
	for (size_t i = 0; i < lines.size(); i++) {
		if (lines[i].compare(0, key.size(), key) == 0) return lines[i].substr(key.size());
	}
	return "<absent>";
}

/**
 *	The successor, asked through its real ops. `mc` is the successor's cluster (it is the Active master of partition 0). The hooks run
 *	before the named question is answered, so a test can change the world between two of them (a re-switch, a purged pin, a
 *	clock that jumps).
 */
class local_peer : public left_peer {
public:
	storage_rocksdb* succ;
	mock_cluster* mc;
	bool reachable;
	bool confirm_reply_lost;
	int probes, confirms, installs;
	string last_probe_request;
	std::function<void()> before_probe;
	std::function<void()> before_confirm;
	std::function<void()> after_confirm;
	std::function<void()> before_installed;

	local_peer(storage_rocksdb* s, mock_cluster* c): succ(s), mc(c), reachable(true), confirm_reply_lost(false),
		probes(0), confirms(0), installs(0) { }

	virtual bool probe(const string& from_epoch, vector<string>& lines) {
		probes++;
		if (before_probe) before_probe();
		if (!reachable) return false;
		last_probe_request = from_epoch + " copy";
		boost::shared_ptr<connection_sstream> c(new connection_sstream(last_probe_request + "\r\n"));
		shared_connection sc = c;
		op_probe op(sc, succ);
		if (op._parse_text_server_parameters() != 0) return false;
		op._run_server();
		lines = lines_of(c->get_output());
		return !lines.empty();
	}
	virtual bool confirm(const string& hid, const string& grant_id, const string& d2, const string& left_copy_id,
			uint64_t last_lsn, vector<string>& lines) {
		confirms++;
		if (before_confirm) before_confirm();
		if (!reachable) return false;
		std::ostringstream req;
		req << hid << " " << grant_id << " " << d2 << " " << left_copy_id << " " << last_lsn << "\r\n";
		boost::shared_ptr<connection_sstream> c(new connection_sstream(req.str()));
		shared_connection sc = c;
		op_confirm op(sc, succ, mc);
		if (op._parse_text_server_parameters() != 0) return false;
		op._run_server();
		if (after_confirm) after_confirm();
		if (confirm_reply_lost) return false;
		lines = lines_of(c->get_output());
		return !lines.empty();
	}
	virtual bool installed(const string& hid, const string& grant_id, vector<string>& lines) {
		installs++;
		if (before_installed) before_installed();
		if (!reachable) return false;
		boost::shared_ptr<connection_sstream> c(new connection_sstream(hid + " " + grant_id + "\r\n"));
		shared_connection sc = c;
		op_installed op(sc, succ);
		if (op._parse_text_server_parameters() != 0) return false;
		op._run_server();
		lines = lines_of(c->get_output());
		return true;
	}
};

struct world {
	string dir_old, dir_succ;
	storage_rocksdb* old_s;
	storage_rocksdb* succ_s;
	mock_cluster* succ_mc;
	string mid, e1, e2, hid, old_copy, old_inc, succ_copy, succ_inc;
	uint64_t gen, leader_epoch, map_version, L, S;
	std::set<storage_rocksdb*>* live;
	world(): old_s(NULL), succ_s(NULL), succ_mc(NULL), mid("MID-1"), e1("EPOCH-1"), hid("w1"), gen(5), leader_epoch(7), map_version(12),
		L(0), S(0), live(NULL) { }
};

inline storage_rocksdb* open_storage(const string& dir, bool remove_first, std::set<storage_rocksdb*>* live) {
	if (remove_first) cut_remove_path(dir.c_str(), NULL);
	mkdir(dir.c_str(), 0700);
	storage_rocksdb* s = new storage_rocksdb(dir.c_str(), 32, 4, 16, 4, 2, 86400, 1024);
	if (live != NULL) live->insert(s);
	cppcut_assert_equal(0, s->open());
	return s;
}

inline void close_storage(storage_rocksdb*& s, std::set<storage_rocksdb*>* live) {
	if (s != NULL) {
		if (live != NULL) live->erase(s);
		s->set_count_record_on_close_for_test(false);
		s->close();
		delete s;
		s = NULL;
	}
}

// the old master's window binding (H0), from what the old master and the successor are
inline storage_rocksdb::left_window_args window_of(const world& w) {
	storage_rocksdb::left_window_args a;
	a.hid = w.hid;
	a.gen = w.gen;
	a.partition = 0;
	a.leader_epoch = w.leader_epoch;
	a.map_version = w.map_version;
	a.from_epoch = w.e1;
	a.left_copy_id = w.old_copy;
	a.left_master_id = w.mid;
	a.left_incarnation = w.old_inc;
	a.succ_master_id = w.mid;
	a.succ_incarnation = w.succ_inc;
	a.succ_copy_id = w.succ_copy;
	return a;
}

/**
 *	Build the world: an old master with data, P0 and the fence (L); a successor that follows the same history, reached L, and went
 *	through the marked window's open / seal / arm / commit (the v2 record and the old master's pin owner).
 */
inline void build(world& w, const string& dir_old, const string& dir_succ, std::set<storage_rocksdb*>* live, int keys = 20,
		const std::function<void(const char*)>& at = std::function<void(const char*)>()) {
	w.dir_old = dir_old;
	w.dir_succ = dir_succ;
	w.live = live;
	w.old_s = open_storage(dir_old, true, live);
	for (int i = 0; i < keys; i++) {
		char k[32];
		snprintf(k, sizeof(k), "key%03d", i);
		cppcut_assert_equal(0, left_test::set_string(w.old_s, k, "value"));
	}
	cppcut_assert_equal(0, w.old_s->set_history_for_test(w.mid, w.e1));
	cppcut_assert_equal(0, w.old_s->note_role_serving());
	storage_rocksdb::fence_snapshot snap;
	string res;
	cppcut_assert_equal(0, w.old_s->history_fence_install(w.gen, snap, res));
	w.old_copy = w.old_s->get_copy_id();
	w.old_inc = w.old_s->get_incarnation();

	w.succ_s = open_storage(dir_succ, true, live);
	// the successor has applied everything of the old master up to L (the same keys), and holds more sequence than L: a commit
	// whose cursor is not ahead of its own sequence keeps its master_id (the other branch mints a new one)
	for (int i = 0; i < keys; i++) {
		char k[32];
		snprintf(k, sizeof(k), "key%03d", i);
		cppcut_assert_equal(0, left_test::set_string(w.succ_s, k, "value"));
	}
	for (int i = 0; i < 100; i++) {
		char k[32];
		snprintf(k, sizeof(k), "succ-only-%03d", i);
		cppcut_assert_equal(0, left_test::set_string(w.succ_s, k, "value"));
	}
	cppcut_assert_equal(0, w.succ_s->set_history_for_test(w.mid, w.e1));
	w.succ_inc = w.succ_s->get_incarnation();
	w.succ_copy = w.succ_s->get_copy_id();

	// P0 and the fence on the old master, in the operator's order
	const storage_rocksdb::left_window_args a = window_of(w);
	cppcut_assert_equal(0, w.old_s->left_pending(a, res));
	cppcut_assert_equal(string("pending"), res);
	if (at) at("after_p0");
	cppcut_assert_equal(0, w.old_s->left_fence_begin(a, res));
	uint64_t l = 0;
	cppcut_assert_equal(0, w.old_s->left_fence_finish(a.hid, a.gen, l, res));
	cppcut_assert_equal(string("fenced"), res);
	w.L = l;
	if (at) at("after_fence");

	// the successor reached L; the window's open / seal / arm / commit
	cppcut_assert_equal(0, w.succ_s->set_repl_last_lsn(w.L));
	cppcut_assert_equal(0, w.succ_s->history_fence_install(w.gen, snap, res));
	storage_rocksdb::open_args o;
	o.hid = w.hid;
	o.gen = w.gen;
	o.role = "successor";
	o.partition = 0;
	o.successor = "me:12121";
	o.deadline_ms = wal_pin::now_ms() + 600000;
	o.left_master_id = w.mid;
	o.left_incarnation = w.old_inc;
	o.leader_epoch = w.leader_epoch;
	storage_rocksdb::pending_history out;
	cppcut_assert_equal(0, w.succ_s->history_open(o, out, res));
	storage_rocksdb::seal_args sa;
	sa.hid = w.hid;
	sa.gen = w.gen;
	sa.last_lsn = w.L;
	sa.left_master_id = w.mid;
	sa.left_incarnation = w.old_inc;
	sa.wait_ms = 2000;
	sa.commit_deadline_ms = wal_pin::now_ms() + 600000;
	sa.has_seq = false;
	sa.left_copy_id = w.old_copy;
	sa.d01_map_version = w.map_version;
	ld::d01_input d;
	d.hid = w.hid;
	d.partition = 0;
	d.gen = w.gen;
	d.leader_epoch = w.leader_epoch;
	d.map_version = w.map_version;
	d.from_epoch = w.e1;
	d.last_lsn = w.L;
	d.left_copy_id = w.old_copy;
	d.left_master_id = w.mid;
	d.left_incarnation = w.old_inc;
	d.succ_master_id = w.mid;
	d.succ_incarnation = w.succ_inc;
	d.succ_copy_id = w.succ_copy;
	sa.d01 = ld::to_hex(ld::d01(d));
	cppcut_assert_equal(0, w.succ_s->history_seal(sa, out, res));
	cppcut_assert_equal(0, w.succ_s->history_arm_g(w.hid, w.gen, w.map_version + 1, res));
	cppcut_assert_equal(1, w.succ_s->history_on_promotion(0, "me:12121", w.map_version + 1));
	w.e2 = w.succ_s->get_source_epoch();
	storage_rocksdb::continuation_record rec;
	cppcut_assert_equal(true, storage_rocksdb::parse_continuation(w.succ_s->get_continuation_record(), rec));
	w.S = rec.seq;
	w.succ_mc = new mock_cluster("succ", 12122);
	w.succ_mc->set_node("succ", 12122, cluster::role_master, cluster::state_active, 0);
}

inline storage_rocksdb::continuation_record record_of(world& w) {
	storage_rocksdb::continuation_record rec;
	cppcut_assert_equal(true, storage_rocksdb::parse_continuation(w.succ_s->get_continuation_record(), rec));
	return rec;
}

// the grant the operator would issue for this record (grantDecision / leftRejoinGrantCmd): d2 of the record, dg recomputed from the items
inline lr::grant_line grant_of(world& w, const string& grant_id = "g1", uint64_t life_ms = 30 * 60 * 1000) {
	const storage_rocksdb::continuation_record rec = record_of(w);
	lr::grant_line g;
	g.hid = w.hid;
	g.gen = w.gen;
	g.grant_id = grant_id;
	g.d2 = rec.d2;
	g.expires_ms = wal_pin::now_ms() + life_ms;
	g.leader_epoch = w.leader_epoch;
	g.map_version = w.map_version + 1;
	g.left_copy_id = w.old_copy;
	g.dg = lr::grant_dg_hex(g);
	return g;
}

inline void destroy(world& w) {
	close_storage(w.old_s, w.live);
	close_storage(w.succ_s, w.live);
	delete w.succ_mc;
	w.succ_mc = NULL;
	cut_remove_path(w.dir_old.c_str(), NULL);
	cut_remove_path(w.dir_succ.c_str(), NULL);
}

// every non-reserved key and value of a copy, read through the storage
inline std::map<string, string> user_data(storage_rocksdb* s, int keys = 20) {
	std::map<string, string> m;
	for (int i = 0; i < keys; i++) {
		char k[32];
		snprintf(k, sizeof(k), "key%03d", i);
		string v;
		if (left_test::get_string(s, k, v) == 0) m[k] = v;
	}
	return m;
}

}	// namespace left_world

#endif	// LEFT_REJOIN_WORLD_H

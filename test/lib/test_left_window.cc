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
 *  test_left_window.cc
 *
 *  Old master continuation, stage 1, the old master's side on a real storage (design 4.1, 4.2, 4.2.1a):
 *    - the copy state record: written in the same synced batch as every identity / role / fence transition;
 *    - P0, the fence (F1..F5) and the cancel, with a "process death" at every named point and the classification
 *      the next open makes from what is on disk;
 *    - the write gate over every write path (W1..W11): a frozen copy's logical state does not move, also while
 *      RocksDB does its own background work;
 *    - INV-LG at the check points on a real copy: every state and every way the evidence can be damaged;
 *    - swap / switch rewrite the copy state record and delete the window keys; G1; no direct _db write left.
 */
#include <cppcutter.h>

#include "left_test_util.h"
#include <app.h>
#include <storage_rocksdb.h>
#include <left_digest.h>
#include <left_fence_marker.h>
#include <left_guard.h>
#include <copy_switch_fs.h>
#include <rocksdb/db.h>
#include <rocksdb/options.h>
#include <rocksdb/write_batch.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <pthread.h>
#include <fstream>
#include <iterator>
#include <map>
#include <regex>
#include <set>
#include <sstream>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace lg = gree::flare::left_guard;
namespace lf = gree::flare::left_fence;
namespace cs = gree::flare::copy_state;
namespace ld = gree::flare::left_digest;

namespace test_left_window
{
	const char dir_a[] = "tmp_left_window_a";
	const char dir_b[] = "tmp_left_window_b";

	// every storage a test opens, so that a failed assertion does not leave a DB open for the next test
	set<storage_rocksdb*> live;

	storage_rocksdb* make_db(const char* dir, bool remove_first = true) {
		if (remove_first) cut_remove_path(dir, NULL);
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		live.insert(s);
		cppcut_assert_equal(0, s->open());
		return s;
	}

	void destroy(storage_rocksdb*& s) {
		if (s != NULL) {
			live.erase(s);
			s->close();
			delete s;
			s = NULL;
		}
	}

	void teardown()
	{
		storage_rocksdb::_test_left_crash_point = NULL;
		lf::set_write_fault_for_test(0, -1);
		for (set<storage_rocksdb*>::iterator it = live.begin(); it != live.end(); ++it) {
			(*it)->set_count_record_on_close_for_test(false);
			(*it)->close();
			delete *it;
		}
		live.clear();
		cut_remove_path(dir_a, NULL);
		cut_remove_path(dir_b, NULL);
	}

	void drop(storage_rocksdb* s, const char* dir) {
		destroy(s);
		cut_remove_path(dir, NULL);
	}

	// a process that dies: no clean-stop record, no marker change, nothing but what is on disk
	void die_and_return(storage_rocksdb*& s, const char* dir) {
		s->set_count_record_on_close_for_test(false);
		destroy(s);
		s = make_db(dir, false);
	}

	// ---- the fixture: a serving master with data, a leader generation installed, a window to prepare ----------------------

	struct fixture {
		storage_rocksdb* s;
		const char* dir;
		uint64_t gen;
		fixture(): s(NULL), dir(dir_a), gen(5) {}
	};

	void open_fixture(fixture& f, const char* dir = dir_a, int keys = 20) {
		f.dir = dir;
		f.s = make_db(dir);
		for (int i = 0; i < keys; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(f.s, k, "value"));
		}
		cppcut_assert_equal(0, f.s->note_role_serving());
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(0, f.s->history_fence_install(f.gen, snap, res));
	}

	storage_rocksdb::left_window_args window(const fixture& f, const char* hid = "p0-a1-9") {
		storage_rocksdb::left_window_args a;
		a.hid = hid;
		a.gen = f.gen;
		a.partition = 0;
		a.leader_epoch = 7;
		a.map_version = 12;
		a.from_epoch = f.s->get_source_epoch();
		a.left_copy_id = f.s->get_copy_id();
		a.left_master_id = f.s->get_master_id();
		a.left_incarnation = f.s->get_incarnation();
		a.succ_master_id = a.left_master_id;
		a.succ_incarnation = "succ-inc";
		a.succ_copy_id = "succ-uuid:3";
		return a;
	}

	string p0(fixture& f, const storage_rocksdb::left_window_args& a) {
		string res;
		f.s->left_pending(a, res);
		return res;
	}

	// F1 .. F4 in the order the op does them; returns the result of the last step run
	string fence(fixture& f, const storage_rocksdb::left_window_args& a, uint64_t* last = NULL) {
		string res;
		if (f.s->left_fence_begin(a, res) != 0) return res;
		uint64_t l = 0;
		f.s->left_fence_finish(a.hid, a.gen, l, res);
		if (last != NULL) *last = l;
		return res;
	}

	string state_of(storage_rocksdb* s) { return lg::state_name(s->get_left_guard_state()); }
	string why_of(storage_rocksdb* s) { return s->get_left_guard_status().why; }

	bool marker_of(const char* dir, lf::marker& m) {
		string why;
		return lf::read(dir, m, why) == lf::valid;
	}

	// ---- WAL batch contents --------------------------------------------------------------------------------------------

	struct key_collector : public rocksdb::WriteBatch::Handler {
		map<string, string> puts;
		set<string> deletes;
		rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice& v) {
			if (cf == 0) puts[k.ToString()] = v.ToString();
			return rocksdb::Status::OK();
		}
		rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& k) {
			if (cf == 0) deletes.insert(k.ToString());
			return rocksdb::Status::OK();
		}
	};

	// the batches written after sequence `from`, each as (puts, deletes)
	vector<key_collector> batches_since(storage_rocksdb* s, uint64_t from) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		vector<key_collector> out;
		if (s->get_updates_since(from, updates, 1000, 0, NULL, from) != 0) return out;
		for (size_t i = 0; i < updates.size(); i++) {
			key_collector c;
			updates[i].second.Iterate(&c);
			out.push_back(c);
		}
		return out;
	}

	// the one batch (after `from`) that puts `key`; fails the test when none does
	key_collector batch_putting(storage_rocksdb* s, uint64_t from, const string& key) {
		vector<key_collector> v = batches_since(s, from);
		for (size_t i = 0; i < v.size(); i++) {
			if (v[i].puts.count(key)) return v[i];
		}
		cut_fail("no batch after %llu puts %s", (unsigned long long)from, key.c_str());
		return key_collector();
	}

	// ---- the logical state of a closed copy, read raw -------------------------------------------------------------------

	struct logical_state {
		uint64_t latest;
		string digest;		// over every key and value of every column family (reserved keys included)
		string text;		// the same, readable (for a failure message)
		logical_state(): latest(0) {}
		bool operator==(const logical_state& o) const { return latest == o.latest && digest == o.digest; }
	};

	logical_state ls_of(const char* dir) {
		logical_state r;
		const string path = string(dir) + "/flare.rocksdb";
		rocksdb::DBOptions o;
		vector<string> names;
		rocksdb::Status ls = rocksdb::DB::ListColumnFamilies(o, path, &names);
		cppcut_assert_equal(true, ls.ok());
		vector<rocksdb::ColumnFamilyDescriptor> d;
		for (size_t i = 0; i < names.size(); i++) d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions()));
		vector<rocksdb::ColumnFamilyHandle*> h;
		rocksdb::DB* db = NULL;
		rocksdb::Status os = rocksdb::DB::OpenForReadOnly(o, path, d, &h, &db);
		cppcut_assert_equal(true, os.ok());
		r.latest = db->GetLatestSequenceNumber();
		ld::sha256_ctx c;
		for (size_t i = 0; i < h.size(); i++) {
			rocksdb::Iterator* it = db->NewIterator(rocksdb::ReadOptions(), h[i]);
			for (it->SeekToFirst(); it->Valid(); it->Next()) {
				const string k = it->key().ToString(), v = it->value().ToString();
				c.update(names[i].data(), names[i].size());
				c.update("\0", 1);
				c.update(k.data(), k.size());
				c.update("\0", 1);
				c.update(v.data(), v.size());
				c.update("\1", 1);
				r.text += names[i] + "/" + k + "\n";
			}
			delete it;
		}
		r.digest = ld::to_hex(c.final());
		for (size_t i = 0; i < h.size(); i++) delete h[i];
		delete db;
		return r;
	}

	// ---- the copy state record -----------------------------------------------------------------------------------------

	void test_a_new_copy_has_a_replica_record_written_with_its_identity()
	{
		storage_rocksdb* s = make_db(dir_a);
		cs::record r;
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		cppcut_assert_equal(s->get_source_epoch(), r.epoch);
		cppcut_assert_equal(string(""), r.hid);
		// the stored text is the verified record, and the key is reserved (invisible, not replicated)
		cs::record back;
		string why;
		cppcut_assert_equal(true, cs::parse(s->get_copy_state_text(), back, why));
		cppcut_assert_equal(true, storage_rocksdb::is_reserved_key(storage_rocksdb::kCopyStateKey));
		string v;
		cppcut_assert_equal(-1, left_test::get_string(s, storage_rocksdb::kCopyStateKey, v));
		// a fresh copy is "ok": a new copy
		cppcut_assert_equal(string("ok"), state_of(s));
		drop(s, dir_a);
	}

	void test_the_record_and_the_copy_id_share_one_batch()
	{
		storage_rocksdb* s = make_db(dir_a);
		cppcut_assert_equal(0, left_test::set_string(s, "k", "v"));
		uint64_t before = s->get_latest_sequence_number();
		cppcut_assert_equal(0, s->new_copy_identity("test"));
		key_collector b = batch_putting(s, before, storage_rocksdb::kCopyIdKey);
		cppcut_assert_equal(true, b.puts.count(storage_rocksdb::kCopyStateKey) == 1);
		cs::record r;
		string why;
		cppcut_assert_equal(true, cs::parse(b.puts[storage_rocksdb::kCopyStateKey], r, why));
		cppcut_assert_equal(b.puts[storage_rocksdb::kCopyIdKey], r.copy_id);
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		// the record binds the sequence: n_ops counts every operation of the batch, itself included
		cppcut_assert_operator(static_cast<uint64_t>(2), <=, r.n_ops);
		cppcut_assert_operator(s->get_latest_sequence_number(), >=, r.seq_before + r.n_ops);
		// bump (truncate's generation): the same uuid, the next generation, the same kind, one batch
		cppcut_assert_equal(0, s->note_role_serving());
		before = s->get_latest_sequence_number();
		cppcut_assert_equal(0, s->bump_copy_generation("test"));
		b = batch_putting(s, before, storage_rocksdb::kCopyIdKey);
		cppcut_assert_equal(true, cs::parse(b.puts[storage_rocksdb::kCopyStateKey], r, why));
		cppcut_assert_equal(b.puts[storage_rocksdb::kCopyIdKey], r.copy_id);
		cppcut_assert_equal(string("serving"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		drop(s, dir_a);
	}

	void test_role_notes_write_once_per_tenure_and_migrate_only_a_copy_without_a_record()
	{
		storage_rocksdb* s = make_db(dir_a);
		cs::record r;
		cppcut_assert_equal(0, s->note_role_serving());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("serving"), r.kind);
		const uint64_t gen1 = r.gen;
		const uint64_t seq1 = s->get_latest_sequence_number();
		// the same tenure again writes nothing
		cppcut_assert_equal(0, s->note_role_serving());
		cppcut_assert_equal(seq1, s->get_latest_sequence_number());
		// a new epoch is a new tenure
		cppcut_assert_equal(0, s->advance_source_epoch("promotion"));
		cppcut_assert_equal(0, s->note_role_serving());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_operator(r.gen, >, gen1);
		cppcut_assert_equal(s->get_source_epoch(), r.epoch);
		// a record is never overwritten by the replica migration
		cppcut_assert_equal(0, s->note_role_replica());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("serving"), r.kind);
		// a copy without a record (written by a version before this stage) gets one with its role
		s->close();
		cppcut_assert_equal(0, s->open());
		cppcut_assert_equal(0, s->delete_reserved_for_test(storage_rocksdb::kCopyStateKey));
		s->close();
		cppcut_assert_equal(0, s->open());
		cppcut_assert_equal(string("ok"), state_of(s));						// writer stage: tolerated
		cppcut_assert_equal(true, s->get_left_guard_status().record_missing_tolerated);
		cppcut_assert_equal(false, s->get_copy_state(r));
		cppcut_assert_equal(0, s->note_role_replica());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		drop(s, dir_a);
	}

	// ---- P0, the fence, the cancel --------------------------------------------------------------------------------------

	void test_p0_writes_the_record_and_the_detail_in_one_batch_then_the_marker()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		const uint64_t before = f.s->get_latest_sequence_number();
		cppcut_assert_equal(string("pending"), p0(f, a));
		key_collector b = batch_putting(f.s, before, storage_rocksdb::kLeftPendingKey);
		cppcut_assert_equal(true, b.puts.count(storage_rocksdb::kCopyStateKey) == 1);
		cs::record r;
		string why;
		cppcut_assert_equal(true, cs::parse(b.puts[storage_rocksdb::kCopyStateKey], r, why));
		cppcut_assert_equal(string("left_pending"), r.kind);
		cppcut_assert_equal(string("p0-a1-9"), r.hid);
		cppcut_assert_equal(a.left_copy_id, r.copy_id);
		lf::marker m;
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("pending"), m.state);
		cppcut_assert_equal(a.left_copy_id, m.copy_id);
		cppcut_assert_equal(static_cast<uint64_t>(0), m.last_lsn);
		// the copy is still the master, writable (P0 is before the window; L is not decided)
		cppcut_assert_equal(string("ok"), state_of(f.s));
		cppcut_assert_equal(0, left_test::set_string(f.s, "after-p0", "v"));
		// idempotent for the same window; another window's pending marker may be replaced while nothing is fenced
		cppcut_assert_equal(string("already"), p0(f, a));
		storage_rocksdb::left_window_args other = window(f, "p0-a2-1");
		cppcut_assert_equal(string("pending"), p0(f, other));
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("p0-a2-1"), m.hid);
		drop(f.s, dir_a);
	}

	void test_p0_refuses_what_does_not_fit_this_copy()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::left_window_args a = window(f);
		a.left_copy_id = "someone-else:1";
		cppcut_assert_equal(string("refused:binding_mismatch"), p0(f, a));
		a = window(f); a.left_master_id = "x";
		cppcut_assert_equal(string("refused:binding_mismatch"), p0(f, a));
		a = window(f); a.left_incarnation = "x";
		cppcut_assert_equal(string("refused:binding_mismatch"), p0(f, a));
		a = window(f); a.from_epoch = "x";
		cppcut_assert_equal(string("refused:binding_mismatch"), p0(f, a));
		a = window(f); a.gen = f.gen - 1;
		cppcut_assert_equal(string("refused:stale_leader"), p0(f, a));
		a = window(f); a.gen = f.gen + 1;
		cppcut_assert_equal(string("refused:not_installed"), p0(f, a));
		a = window(f); a.hid = "";
		cppcut_assert_equal(string("refused:bad_args"), p0(f, a));
		a = window(f); a.hid = "bad hid";
		cppcut_assert_equal(string("refused:bad_args"), p0(f, a));
		a = window(f); a.succ_copy_id = "";
		cppcut_assert_equal(string("refused:bad_args"), p0(f, a));
		// nothing was written by any of them
		cs::record r;
		cppcut_assert_equal(true, f.s->get_copy_state(r));
		cppcut_assert_equal(string("serving"), r.kind);
		lf::marker m;
		cppcut_assert_equal(false, marker_of(dir_a, m));
		drop(f.s, dir_a);
	}

	void test_a_fence_needs_p0_of_the_same_window_and_its_binding()
	{
		fixture f;
		open_fixture(f);
		storage_rocksdb::left_window_args a = window(f);
		string res;
		// no P0
		cppcut_assert_equal(-1, f.s->left_fence_begin(a, res));
		cppcut_assert_equal(string("refused:no_p0"), res);
		cppcut_assert_equal(false, f.s->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(f.s, "still-writable", "v"));
		cppcut_assert_equal(string("pending"), p0(f, a));
		// another window
		storage_rocksdb::left_window_args o = window(f, "other-window");
		cppcut_assert_equal(-1, f.s->left_fence_begin(o, res));
		cppcut_assert_equal(string("refused:no_p0"), res);
		// the same window with a different binding (every bound item)
		storage_rocksdb::left_window_args x;
		x = a; x.partition = 9;           cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.leader_epoch = 8;        cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.map_version = 13;        cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.from_epoch = "E-other";  cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.left_copy_id = "c:1";    cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.left_master_id = "m";    cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.left_incarnation = "i";  cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.succ_master_id = "m";    cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.succ_incarnation = "i";  cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.succ_copy_id = "c:2";    cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:binding_mismatch"), res);
		x = a; x.gen = f.gen - 1;         cppcut_assert_equal(-1, f.s->left_fence_begin(x, res)); cppcut_assert_equal(string("refused:stale_leader"), res);
		// none of them closed anything
		cppcut_assert_equal(false, f.s->left_fence_started());
		cppcut_assert_equal(0, left_test::set_string(f.s, "still-writable-2", "v"));
		drop(f.s, dir_a);
	}

	void test_the_fence_closes_the_gate_then_makes_the_marker_durable_before_it_answers()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		string res;
		cppcut_assert_equal(0, f.s->left_fence_begin(a, res));
		cppcut_assert_equal(string("started"), res);
		// F1: from here nothing is written, the marker still says pending
		cppcut_assert_equal(true, f.s->left_fence_started());
		cppcut_assert_equal(-1, left_test::set_string(f.s, "after-f1", "v"));
		lf::marker m;
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("pending"), m.state);
		const uint64_t latest = f.s->get_latest_sequence_number();
		// F3, F4
		uint64_t l = 0;
		cppcut_assert_equal(0, f.s->left_fence_finish(a.hid, a.gen, l, res));
		cppcut_assert_equal(string("fenced"), res);
		cppcut_assert_equal(latest, l);
		// the marker is durable the moment finish returned (that is what F5 waits for)
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("fenced"), m.state);
		cppcut_assert_equal(l, m.last_lsn);
		cppcut_assert_equal(string("fenced"), state_of(f.s));
		cppcut_assert_equal(latest, f.s->get_latest_sequence_number());
		// idempotent: the same L again, nothing moved
		cppcut_assert_equal(0, f.s->left_fence_begin(a, res));
		cppcut_assert_equal(string("fenced_again"), res);
		uint64_t l2 = 0;
		cppcut_assert_equal(0, f.s->left_fence_finish(a.hid, a.gen, l2, res));
		cppcut_assert_equal(l, l2);
		cppcut_assert_equal(latest, f.s->get_latest_sequence_number());
		drop(f.s, dir_a);
	}

	void test_a_marker_that_cannot_be_written_means_no_answer()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		string res;
		cppcut_assert_equal(0, f.s->left_fence_begin(a, res));
		lf::set_write_fault_for_test(EIO, 0);
		uint64_t l = 0;
		cppcut_assert_equal(-1, f.s->left_fence_finish(a.hid, a.gen, l, res));
		cppcut_assert_equal(string("failed:marker"), res);
		// no answer was possible: the marker still says pending, the gate stays closed (fail closed)
		lf::marker m;
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("pending"), m.state);
		cppcut_assert_equal(-1, left_test::set_string(f.s, "x", "v"));
		cppcut_assert_equal(true, f.s->left_fence_started());
		// a retry completes it
		lf::set_write_fault_for_test(0, -1);
		cppcut_assert_equal(0, f.s->left_fence_finish(a.hid, a.gen, l, res));
		cppcut_assert_equal(string("fenced"), res);
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(string("fenced"), m.state);
		drop(f.s, dir_a);
	}

	// the crash points: the process dies there; what the next open makes of the disk
	struct crash_case {
		const char* point;
		bool in_p0;
		const char* marker;			// "" = no marker file
		const char* record;			// the copy state kind after the death
		const char* state;			// the classification at the next open
		const char* why_prefix;
	};

	void test_every_crash_point_leaves_a_disk_the_next_open_classifies_fail_closed()
	{
		const crash_case cases[] = {
			{ "p0_after_batch",     true,  "",        "left_pending", "broken", "left_record_without_marker" },
			{ "p0_after_marker",    true,  "pending", "left_pending", "broken", "pending_marker_at_open" },
			{ "f1_after_gate",      false, "pending", "left_pending", "broken", "pending_marker_at_open" },
			{ "f3_after_read",      false, "pending", "left_pending", "broken", "pending_marker_at_open" },
			{ "f4_before_marker",   false, "pending", "left_pending", "broken", "pending_marker_at_open" },
			{ "f4_after_marker",    false, "fenced",  "left_pending", "fenced", "fenced" },
		};
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			const crash_case& c = cases[i];
			fixture f;
			open_fixture(f);
			const storage_rocksdb::left_window_args a = window(f);
			storage_rocksdb::_test_left_crash_point = c.point;
			string res;
			if (c.in_p0) {
				f.s->left_pending(a, res);
			} else {
				cppcut_assert_equal(string("pending"), p0(f, a));
				string r2;
				if (f.s->left_fence_begin(a, r2) == 0) {
					uint64_t l = 0;
					f.s->left_fence_finish(a.hid, a.gen, l, r2);
				}
				res = r2;
			}
			storage_rocksdb::_test_left_crash_point = NULL;
			cppcut_assert_equal(string("crashed:") + c.point, res);
			die_and_return(f.s, dir_a);
			lf::marker m;
			string why;
			const lf::status ms = lf::read(dir_a, m, why);
			if (string(c.marker).empty()) {
				cppcut_assert_equal(static_cast<int>(lf::absent), static_cast<int>(ms));
			} else {
				cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(ms));
				cppcut_assert_equal(string(c.marker), m.state);
			}
			cs::record r;
			cppcut_assert_equal(true, f.s->get_copy_state(r));
			cppcut_assert_equal(string(c.record), r.kind);
			cppcut_assert_equal(string(c.state), state_of(f.s));
			cppcut_assert_equal(string(c.why_prefix), why_of(f.s).substr(0, strlen(c.why_prefix)));
			// whatever it is, it accepts no write, no Master role and no local read
			cppcut_assert_equal(-1, left_test::set_string(f.s, "after-death", "v"));
			cppcut_assert_equal(false, f.s->left_guard_check(lg::pt_role_master).empty());
			string v;
			cppcut_assert_equal(-1, left_test::get_string(f.s, "key000", v));
			if (string(c.state) == "fenced") {
				// F4 was durable: the answer was lost, the fence stands, L is what the marker holds
				cppcut_assert_equal(m.last_lsn, f.s->get_latest_sequence_number());
			}
			drop(f.s, dir_a);
		}
	}

	void test_a_process_that_survives_the_lost_answer_repeats_the_fence_with_the_same_l()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		storage_rocksdb::_test_left_crash_point = "f4_after_marker";
		uint64_t l0 = 0;
		const string r1 = fence(f, a, &l0);
		storage_rocksdb::_test_left_crash_point = NULL;
		cppcut_assert_equal(string("crashed:f4_after_marker"), r1);
		// the same process, the answer was lost: a repeated fence (the operator's retry) completes
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		lf::marker m;
		cppcut_assert_equal(true, marker_of(dir_a, m));
		cppcut_assert_equal(m.last_lsn, l);
		cppcut_assert_equal(f.s->get_latest_sequence_number(), l);
		drop(f.s, dir_a);
	}

	void test_a_fenced_copy_comes_back_fenced_after_a_clean_stop_and_after_a_kill()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		// a clean stop writes nothing (its count record is a write: refused)
		f.s->close();
		cppcut_assert_equal(0, f.s->open());
		cppcut_assert_equal(string("fenced"), state_of(f.s));
		cppcut_assert_equal(l, f.s->get_latest_sequence_number());
		// and a kill
		die_and_return(f.s, dir_a);
		cppcut_assert_equal(string("fenced"), state_of(f.s));
		cppcut_assert_equal(l, f.s->get_latest_sequence_number());
		// fence_started is memory: a new process has not started a fence, and is frozen all the same
		cppcut_assert_equal(false, f.s->left_fence_started());
		cppcut_assert_equal(-1, left_test::set_string(f.s, "x", "v"));
		drop(f.s, dir_a);
	}

	void test_the_cancel_only_ends_a_window_that_was_not_fenced()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		string res;
		// nothing to cancel: a serving copy with no marker has nothing to undo (a retried cancel is not an error)
		cppcut_assert_equal(0, f.s->left_pending_cancel(a.hid, a.gen, res));
		cppcut_assert_equal(string("already"), res);
		cppcut_assert_equal(string("pending"), p0(f, a));
		// the wrong window / generation
		cppcut_assert_equal(-1, f.s->left_pending_cancel("other", a.gen, res));
		cppcut_assert_equal(string("refused:other_window"), res);
		cppcut_assert_equal(-1, f.s->left_pending_cancel(a.hid, a.gen - 1, res));
		cppcut_assert_equal(string("refused:stale_leader"), res);
		// cancel: the record back to serving in one batch, then the marker goes
		const uint64_t before = f.s->get_latest_sequence_number();
		cppcut_assert_equal(0, f.s->left_pending_cancel(a.hid, a.gen, res));
		cppcut_assert_equal(string("cancelled"), res);
		key_collector b = batch_putting(f.s, before, storage_rocksdb::kCopyStateKey);
		cppcut_assert_equal(true, b.deletes.count(storage_rocksdb::kLeftPendingKey) == 1);
		cs::record r;
		string why;
		cppcut_assert_equal(true, cs::parse(b.puts[storage_rocksdb::kCopyStateKey], r, why));
		cppcut_assert_equal(string("serving"), r.kind);
		cppcut_assert_equal(f.s->get_source_epoch(), r.epoch);		// the same E
		lf::marker m;
		cppcut_assert_equal(false, marker_of(dir_a, m));
		cppcut_assert_equal(string("ok"), state_of(f.s));
		cppcut_assert_equal(0, left_test::set_string(f.s, "after-cancel", "v"));
		cppcut_assert_equal(0, f.s->left_pending_cancel(a.hid, a.gen, res));
		cppcut_assert_equal(string("already"), res);
		// a fence after the cancel has no P0 behind it
		cppcut_assert_equal(-1, f.s->left_fence_begin(a, res));
		cppcut_assert_equal(string("refused:no_p0"), res);
		// a clean open afterwards: serving, no marker, ok
		f.s->close();
		cppcut_assert_equal(0, f.s->open());
		cppcut_assert_equal(string("ok"), state_of(f.s));
		drop(f.s, dir_a);
	}

	void test_a_cancel_after_the_fence_started_is_refused_and_a_lost_cancel_is_broken_at_restart()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		string res;
		cppcut_assert_equal(string("pending"), p0(f, a));
		cppcut_assert_equal(0, f.s->left_fence_begin(a, res));
		cppcut_assert_equal(-1, f.s->left_pending_cancel(a.hid, a.gen, res));
		cppcut_assert_equal(string("refused:fence_started"), res);
		uint64_t l = 0;
		cppcut_assert_equal(0, f.s->left_fence_finish(a.hid, a.gen, l, res));
		cppcut_assert_equal(-1, f.s->left_pending_cancel(a.hid, a.gen, res));
		cppcut_assert_equal(string("refused:fence_started"), res);
		drop(f.s, dir_a);
		// a cancel whose marker removal never happened (the batch is durable, the process died): the next open is broken
		fixture g;
		open_fixture(g);
		const storage_rocksdb::left_window_args b = window(g);
		cppcut_assert_equal(string("pending"), p0(g, b));
		storage_rocksdb::_test_left_crash_point = "cancel_after_batch";
		g.s->left_pending_cancel(b.hid, b.gen, res);
		storage_rocksdb::_test_left_crash_point = NULL;
		cppcut_assert_equal(string("crashed:cancel_after_batch"), res);
		die_and_return(g.s, dir_a);
		cppcut_assert_equal(string("broken"), state_of(g.s));
		cppcut_assert_equal(string("marker_with_serving"), why_of(g.s).substr(0, 19));
		drop(g.s, dir_a);
	}

	// ---- the write gate over every write path --------------------------------------------------------------------------------

	void test_a_frozen_copy_changes_nothing_through_any_write_path()
	{
		fixture f;
		open_fixture(f);
		// an expired key (a read of it would delete it), and a user key to overwrite / delete
		cppcut_assert_equal(0, left_test::set_string(f.s, "expired-key", "v", 1));	// expire = 1970
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		const uint64_t latest = f.s->get_latest_sequence_number();
		const string copy_before = f.s->get_copy_id();
		const string epoch_before = f.s->get_source_epoch();
		const string master_before = f.s->get_master_id();
		const string inc_before = f.s->get_incarnation();

		storage::entry e;
		storage::result r;
		string v;
		// W1: set family, incr; W2: remove; (add / replace / cas / append / prepend / touch go through set)
		cppcut_assert_equal(-1, left_test::set_string(f.s, "key001", "new"));
		cppcut_assert_equal(-1, left_test::set_string(f.s, "brand-new", "new"));
		cppcut_assert_equal(-1, left_test::remove_key(f.s, "key002"));
		{
			storage::entry ie;
			ie.key = "counter";
			storage::result ir;
			// incr reads first: the refused local read ends it (the key is not changed, nothing is written)
			cppcut_assert_equal(true, f.s->incr(ie, 1, ir, true, 0) != 0 || ir != storage::result_stored);
		}
		// W4 flush_all (truncate): not even a key is deleted, the copy id does not move
		cppcut_assert_equal(-1, f.s->truncate(0));
		// W5 dump (a key written with behavior_dump) and W6 orphan purge (a remove)
		{
			storage::entry d;
			d.key = "dumped";
			d.flag = 0; d.expire = 0; d.version = 1; d.size = 1;
			shared_byte data(new uint8_t[1]);
			data.get()[0] = 'x';
			d.data = data;
			storage::result dr;
			cppcut_assert_equal(-1, f.s->set(d, dr, storage::behavior_dump));
		}
		// W7 the reaper's chunk: it finds the expired key and cannot delete it
		{
			string last_key;
			bool more = false;
			uint32_t scanned = 0, reaped = 0;
			f.s->reap_expired(time(NULL) + 1000000, 1000, "", last_key, more, scanned, reaped);
			cppcut_assert_equal(static_cast<uint32_t>(0), reaped);
		}
		// W8 the read of an expired key: refused as a local read, nothing deleted
		cppcut_assert_equal(-1, left_test::get_string(f.s, "expired-key", v));
		cppcut_assert_equal(-1, left_test::get_string(f.s, "key003", v));
		// W9 apply paths
		{
			rocksdb::WriteBatch b;
			b.Put("zzz", "v");
			uint64_t ap = 0, sk = 0;
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			f.s->apply_wal_batch(f.s->get_source_epoch(), f.s->get_incarnation(), latest + 1, b, ap, sk, why);
		}
		{
			// W9 the forwarded change and the push tail's batches
			storage::entry fe;
			fe.key = "forwarded";
			fe.flag = 0; fe.expire = 0; fe.version = 1; fe.size = 1;
			shared_byte fd(new uint8_t[1]);
			fd.get()[0] = 'x';
			fe.data = fd;
			const storage_rocksdb::apply_outcome fo = f.s->apply_forwarded_change(f.s->get_source_epoch(), f.s->get_incarnation(), latest + 5, fe, false);
			cppcut_assert_equal(true, fo != storage_rocksdb::apply_applied);
			rocksdb::WriteBatch pb;
			pb.Put("pushed", "v");
			cppcut_assert_operator(f.s->apply_batch(pb), <, 0);
			cppcut_assert_operator(f.s->apply_batch_with_lsn(pb, latest + 9), <, 0);
		}
		// W10 replacement of the copy: a snapshot of another copy, verified and ready, is not swapped in; a reservation is not taken
		{
			storage_rocksdb* other = make_db(dir_b);
			cppcut_assert_equal(0, left_test::set_string(other, "from-the-other-copy", "v"));
			string cp_path, staging;
			uint64_t cp_seq = 0;
			cppcut_assert_equal(0, other->create_snapshot_checkpoint(cp_path, cp_seq));
			cppcut_assert_equal(0, f.s->prepare_snapshot_staging(staging));
			cppcut_assert_equal(0, system(("cp -a '" + cp_path + "'/. '" + staging + "'/").c_str()));
			cppcut_assert_operator(f.s->swap_in_snapshot(staging, cp_seq), <, 0);
			cppcut_assert_equal(-1, left_test::get_string(f.s, "from-the-other-copy", v));
			cppcut_assert_equal(f.s->get_copy_id(), copy_before);
			cppcut_assert_operator(f.s->reserve_restore("a"), !=, 0);
			f.s->remove_snapshot_staging(staging);
			other->remove_snapshot_checkpoint(cp_path);
			destroy(other);
		}
		cppcut_assert_equal(-1, f.s->hard_reset());
		string moved;
		cppcut_assert_equal(-1, f.s->quarantine_reset(moved));
		cppcut_assert_equal(-1, f.s->switch_to_staging("no-such-attempt", "x:1"));
		// W11 the history family and identity writes
		string res;
		cppcut_assert_equal(-1, f.s->new_copy_identity("test"));
		cppcut_assert_equal(-1, f.s->bump_copy_generation("test"));
		cppcut_assert_operator(f.s->advance_source_epoch("test"), <, 0);
		cppcut_assert_operator(f.s->advance_incarnation(), <, 0);
		cppcut_assert_equal(-1, f.s->set_repl_last_lsn(1));
		cppcut_assert_equal(-1, f.s->set_master_id("another-master"));
		storage_rocksdb::pending_history ph;
		cppcut_assert_equal(-1, f.s->history_promote_prepare("hx", 0, "me:1", wal_pin::now_ms() + 60000, ph, res));
		storage_rocksdb::open_args oa;
		oa.hid = "hy"; oa.gen = f.gen; oa.role = "successor"; oa.partition = 0; oa.successor = "me:1";
		oa.deadline_ms = wal_pin::now_ms() + 60000; oa.left_master_id = "m"; oa.left_incarnation = "i"; oa.leader_epoch = 3;
		cppcut_assert_equal(-1, f.s->history_open(oa, ph, res));
		// flared-initiated flush / compaction (R-FROZEN): refused, and not even attempted
		cppcut_assert_equal(-1, f.s->flush_for_test());
		cppcut_assert_equal(-1, f.s->compact_for_test());
		// the role notes
		cppcut_assert_equal(1, f.s->note_role_serving());
		// nothing moved, and the gate says how many it refused
		cppcut_assert_equal(latest, f.s->get_latest_sequence_number());
		cppcut_assert_equal(copy_before, f.s->get_copy_id());
		cppcut_assert_equal(epoch_before, f.s->get_source_epoch());
		cppcut_assert_equal(master_before, f.s->get_master_id());
		cppcut_assert_equal(inc_before, f.s->get_incarnation());
		cppcut_assert_operator(f.s->gate_refused_count(), >, static_cast<uint64_t>(10));
		// the clean stop is a write too (the count record): refused, L stays
		destroy(f.s);
		const logical_state after = ls_of(dir_a);
		cppcut_assert_equal(latest, after.latest);
		cut_remove_path(dir_a, NULL);
	}

	void test_the_logical_state_is_the_same_while_rocksdb_does_its_own_work()
	{
		fixture f;
		open_fixture(f, dir_a, 400);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		destroy(f.s);
		const logical_state before = ls_of(dir_a);
		cppcut_assert_equal(l, before.latest);
		f.s = make_db(dir_a, false);
		cppcut_assert_equal(string("fenced"), state_of(f.s));
		// what flared does is refused ...
		cppcut_assert_equal(-1, f.s->flush_for_test());
		cppcut_assert_equal(-1, f.s->compact_for_test());
		// ... what RocksDB does by itself (an automatic flush and compaction) is not stopped, and is not a change
		cppcut_assert_equal(0, f.s->force_background_work_for_test());
		cppcut_assert_equal(0, f.s->force_background_work_for_test());
		cppcut_assert_equal(l, f.s->get_latest_sequence_number());
		destroy(f.s);
		const logical_state after = ls_of(dir_a);
		cppcut_assert_equal(before.latest, after.latest);
		cppcut_assert_equal(before.digest, after.digest);
		cut_remove_path(dir_a, NULL);
	}

	// the drain: writers run while the fence closes the gate. Every write that was acknowledged is in the DB at L, every one
	// that was refused is not, and L does not move after the answer (no write is half way when F3 reads it).
	struct writer_args {
		storage_rocksdb* s;
		int id;
		vector<string> acked;
		bool stop;
	};

	void* writer_main(void* p) {
		writer_args* w = static_cast<writer_args*>(p);
		for (int i = 0; i < 100000 && !w->stop; i++) {
			char k[48];
			snprintf(k, sizeof(k), "w%d-%06d", w->id, i);
			if (left_test::set_string(w->s, k, "v") != 0) {
				break;
			}
			w->acked.push_back(k);
		}
		return NULL;
	}

	void test_the_fence_drains_the_writes_inside_the_gate_so_that_l_covers_every_acknowledged_write()
	{
		fixture f;
		open_fixture(f, dir_a, 5);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		const int n = 4;
		writer_args w[n];
		pthread_t t[n];
		for (int i = 0; i < n; i++) {
			w[i].s = f.s;
			w[i].id = i;
			w[i].stop = false;
			cppcut_assert_equal(0, pthread_create(&t[i], NULL, writer_main, &w[i]));
		}
		usleep(150 * 1000);
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		for (int i = 0; i < n; i++) pthread_join(t[i], NULL);
		size_t acked = 0;
		for (int i = 0; i < n; i++) acked += w[i].acked.size();
		cppcut_assert_operator(acked, >, static_cast<size_t>(0));
		// L did not move once the fence answered, however long the writers kept trying
		cppcut_assert_equal(l, f.s->get_latest_sequence_number());
		destroy(f.s);
		const logical_state ls = ls_of(dir_a);
		cppcut_assert_equal(l, ls.latest);
		// the DB holds exactly the acknowledged keys (and the 5 of the fixture): not one more, not one less
		f.s = make_db(dir_a, false);
		cppcut_assert_equal(string("fenced"), state_of(f.s));
		destroy(f.s);
		{
			const string path = string(dir_a) + "/flare.rocksdb";
			rocksdb::DBOptions o;
			vector<string> names;
			cppcut_assert_equal(true, rocksdb::DB::ListColumnFamilies(o, path, &names).ok());
			vector<rocksdb::ColumnFamilyDescriptor> d;
			for (size_t i = 0; i < names.size(); i++) d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions()));
			vector<rocksdb::ColumnFamilyHandle*> h;
			rocksdb::DB* db = NULL;
			cppcut_assert_equal(true, rocksdb::DB::OpenForReadOnly(o, path, d, &h, &db).ok());
			set<string> present;
			rocksdb::Iterator* it = db->NewIterator(rocksdb::ReadOptions(), h[0]);
			for (it->SeekToFirst(); it->Valid(); it->Next()) {
				const string k = it->key().ToString();
				if (k.size() > 1 && k[0] == 'w' && k.find('-') != string::npos) present.insert(k);
			}
			delete it;
			set<string> want;
			for (int i = 0; i < n; i++) for (size_t j = 0; j < w[i].acked.size(); j++) want.insert(w[i].acked[j]);
			cppcut_assert_equal(want.size(), present.size());
			cppcut_assert_equal(true, want == present);
			for (size_t i = 0; i < h.size(); i++) delete h[i];
			delete db;
		}
		cut_remove_path(dir_a, NULL);
	}

	void test_a_gate_allow_passes_a_closed_gate_for_that_thread_only()
	{
		fixture f;
		open_fixture(f);
		const storage_rocksdb::left_window_args a = window(f);
		cppcut_assert_equal(string("pending"), p0(f, a));
		uint64_t l = 0;
		cppcut_assert_equal(string("fenced"), fence(f, a, &l));
		cppcut_assert_equal(-1, f.s->set_repl_last_lsn(5));
		{
			// the install's batch, the cancel's, the consumption of an approval (stage 2): only what holds a token passes
			storage_rocksdb::gate_allow token;
			cppcut_assert_equal(0, f.s->set_repl_last_lsn(5));
		}
		cppcut_assert_equal(-1, f.s->set_repl_last_lsn(6));
		drop(f.s, dir_a);
	}
}

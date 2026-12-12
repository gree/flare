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
 *  test_left_guard_disk.cc
 *
 *  Old master continuation, stage 1, INV-LG on a real copy (design 4.2): the evidence the open reads is damaged
 *  in every way the design names (G1 the marker, G2 the copy state record and the detail key, G4 unreadable /
 *  mismatching), and in each case the copy refuses what it must at the check points a real storage has:
 *  the open's decision, the role (promotion_forbidden / note_role_serving), the write gate (set, remove, flush_all,
 *  the identity writes) and the local read. The map gate is in test_left_map_gate.
 *
 *  Also here: a swap and a staged switch rewrite the copy state record and delete the window keys (V13), G1
 *  (the emergency empty reopen mints), the audit of the reserved keys and of the direct DB writes.
 */
#include <cppcutter.h>

#include "left_test_util.h"
#include <app.h>
#include <storage_rocksdb.h>
#include <left_fence_marker.h>
#include <left_guard.h>
#include <copy_switch_fs.h>
#include <rocksdb/db.h>
#include <rocksdb/options.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <cstdlib>
#include <fstream>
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

namespace test_left_guard_disk
{
	const char dir_a[] = "tmp_left_disk_a";
	const char dir_b[] = "tmp_left_disk_b";

	set<storage_rocksdb*> live;

	storage_rocksdb* open_db(const char* dir, bool remove_first = false) {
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
			s->set_count_record_on_close_for_test(false);
			s->close();
			delete s;
			s = NULL;
		}
	}

	void teardown()
	{
		for (set<storage_rocksdb*>::iterator it = live.begin(); it != live.end(); ++it) {
			(*it)->set_count_record_on_close_for_test(false);
			(*it)->close();
			delete *it;
		}
		live.clear();
		storage_rocksdb::_test_left_crash_point = NULL;
		cut_remove_path(dir_a, NULL);
		cut_remove_path(dir_b, NULL);
	}

	// a master with data, P0 and the fence done; the process stops. The disk is what the matrix then damages.
	void make_fenced_disk(const char* dir) {
		storage_rocksdb* s = open_db(dir, true);
		for (int i = 0; i < 20; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(s, k, "v"));
		}
		cppcut_assert_equal(0, s->note_role_serving());
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(0, s->history_fence_install(5, snap, res));
		storage_rocksdb::left_window_args a;
		a.hid = "p0-a1-9";
		a.gen = 5;
		a.partition = 0;
		a.leader_epoch = 7;
		a.map_version = 12;
		a.from_epoch = s->get_source_epoch();
		a.left_copy_id = s->get_copy_id();
		a.left_master_id = s->get_master_id();
		a.left_incarnation = s->get_incarnation();
		a.succ_master_id = a.left_master_id;
		a.succ_incarnation = "succ-inc";
		a.succ_copy_id = "succ-uuid:3";
		cppcut_assert_equal(0, s->left_pending(a, res));
		cppcut_assert_equal(0, s->left_fence_begin(a, res));
		uint64_t l = 0;
		cppcut_assert_equal(0, s->left_fence_finish(a.hid, a.gen, l, res));
		destroy(s);
	}

	// ---- raw access to a closed copy --------------------------------------------------------------------------------

	struct raw_db {
		rocksdb::DB* db;
		vector<rocksdb::ColumnFamilyHandle*> handles;
		explicit raw_db(const char* dir): db(NULL) {
			const string path = string(dir) + "/flare.rocksdb";
			rocksdb::DBOptions o;
			vector<string> names;
			cppcut_assert_equal(true, rocksdb::DB::ListColumnFamilies(o, path, &names).ok());
			vector<rocksdb::ColumnFamilyDescriptor> d;
			for (size_t i = 0; i < names.size(); i++) d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions()));
			cppcut_assert_equal(true, rocksdb::DB::Open(o, path, d, &handles, &db).ok());
		}
		~raw_db() {
			for (size_t i = 0; i < handles.size(); i++) delete handles[i];
			delete db;
		}
		string get(const string& k) {
			string v;
			if (!db->Get(rocksdb::ReadOptions(), handles[0], k, &v).ok()) return "<absent>";
			return v;
		}
		void put(const string& k, const string& v) {
			rocksdb::WriteOptions wo;
			wo.sync = true;
			cppcut_assert_equal(true, db->Put(wo, handles[0], k, v).ok());
		}
		void del(const string& k) {
			rocksdb::WriteOptions wo;
			wo.sync = true;
			cppcut_assert_equal(true, db->Delete(wo, handles[0], k).ok());
		}
	};

	string slurp(const string& path) {
		ifstream in(path.c_str());
		stringstream ss;
		ss << in.rdbuf();
		return ss.str();
	}

	void spit(const string& path, const string& text) {
		ofstream out(path.c_str(), ios::trunc);
		out << text;
	}

	// ---- the matrix --------------------------------------------------------------------------------------------------

	struct damage {
		const char* name;
		const char* want_state;
		const char* want_why;		// a prefix
		void (*apply)(const char* dir);
	};

	const string K_STATE = storage_rocksdb::kCopyStateKey;
	const string K_DETAIL = storage_rocksdb::kLeftPendingKey;

	string marker_path(const char* dir) { return string(dir) + "/LEFT_FENCE"; }

	lf::marker read_marker(const char* dir) {
		lf::marker m;
		string why;
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		return m;
	}

	void none(const char*) {}
	void marker_deleted(const char* dir) { unlink(marker_path(dir).c_str()); }
	void marker_flipped(const char* dir) {
		string t = slurp(marker_path(dir));
		t[10] = static_cast<char>(t[10] ^ 1);
		spit(marker_path(dir), t);
	}
	void marker_truncated(const char* dir) {
		string t = slurp(marker_path(dir));
		spit(marker_path(dir), t.substr(0, t.size() / 2));
	}
	void marker_is_a_directory(const char* dir) {
		unlink(marker_path(dir).c_str());
		mkdir(marker_path(dir).c_str(), 0700);
	}
	void marker_other_hid(const char* dir) {
		lf::marker m = read_marker(dir);
		m.hid = "some-other-window";
		cppcut_assert_equal(0, lf::write(dir, m));
	}
	void marker_other_copy(const char* dir) {
		lf::marker m = read_marker(dir);
		m.copy_id = "another-copy:7";
		cppcut_assert_equal(0, lf::write(dir, m));
	}
	void marker_other_epoch(const char* dir) {
		lf::marker m = read_marker(dir);
		m.from_epoch = "9:other-epoch";
		cppcut_assert_equal(0, lf::write(dir, m));
	}
	void marker_hold(const char* dir) {
		lf::marker m = read_marker(dir);
		m.state = "hold:no_grant";
		cppcut_assert_equal(0, lf::write(dir, m));
	}
	void marker_pending(const char* dir) {
		lf::marker m = read_marker(dir);
		m.state = "pending";
		m.last_lsn = 0;
		cppcut_assert_equal(0, lf::write(dir, m));
	}
	void record_deleted(const char* dir) { raw_db r(dir); r.del(K_STATE); }
	void record_serving(const char* dir) {
		raw_db r(dir);
		cs::record rec;
		string why;
		cppcut_assert_equal(true, cs::parse(r.get(K_STATE), rec, why));
		rec.kind = "serving";
		rec.hid = "";
		r.put(K_STATE, cs::serialize(rec));
	}
	void record_replica(const char* dir) {
		raw_db r(dir);
		cs::record rec;
		string why;
		cppcut_assert_equal(true, cs::parse(r.get(K_STATE), rec, why));
		rec.kind = "replica";
		rec.hid = "";
		r.put(K_STATE, cs::serialize(rec));
	}
	void record_digest_wrong(const char* dir) {
		raw_db r(dir);
		string t = r.get(K_STATE);
		t[t.size() - 1] = t[t.size() - 1] == '0' ? '1' : '0';
		r.put(K_STATE, t);
	}
	void record_other_copy(const char* dir) {
		raw_db r(dir);
		cs::record rec;
		string why;
		cppcut_assert_equal(true, cs::parse(r.get(K_STATE), rec, why));
		rec.copy_id = "a-different-copy:1";
		r.put(K_STATE, cs::serialize(rec));
	}
	void record_rolled_back(const char* dir) {
		// the record claims more writes than the DB has seen: the DB went back past it
		raw_db r(dir);
		cs::record rec;
		string why;
		cppcut_assert_equal(true, cs::parse(r.get(K_STATE), rec, why));
		rec.seq_before = 1ULL << 40;
		r.put(K_STATE, cs::serialize(rec));
	}
	void record_garbage(const char* dir) { raw_db r(dir); r.put(K_STATE, "not a record"); }
	void detail_deleted(const char* dir) { raw_db r(dir); r.del(K_DETAIL); }
	void detail_other_hid(const char* dir) {
		raw_db r(dir);
		string t = r.get(K_DETAIL);
		const size_t at = t.find("p0-a1-9");
		t.replace(at, 7, "p0-zz-9");
		r.put(K_DETAIL, t);
	}
	void detail_other_copy(const char* dir) {
		raw_db r(dir);
		string t = r.get(K_DETAIL);
		// v1 <hid> <copy_id> ...: the copy id is the third word
		const size_t a = t.find(' ', t.find(' ') + 1);
		const size_t b = t.find(' ', a + 1);
		t.replace(a + 1, b - a - 1, "another-copy:4");
		r.put(K_DETAIL, t);
	}
	void detail_garbage(const char* dir) { raw_db r(dir); r.put(K_DETAIL, "garbage"); }
	void marker_and_record_deleted(const char* dir) { marker_deleted(dir); record_deleted(dir); }
	void marker_record_and_detail_deleted(const char* dir) { marker_deleted(dir); record_deleted(dir); detail_deleted(dir); }
	void serving_with_a_stray_marker(const char* dir) { record_serving(dir); detail_deleted(dir); }
	void serving_with_a_stray_detail(const char* dir) { record_serving(dir); marker_deleted(dir); }

	const damage cases[] = {
		{ "nothing damaged (a fenced copy)",              "fenced",  "fenced",                       none },
		{ "G1 marker deleted",                            "broken",  "left_record_without_marker",   marker_deleted },
		{ "G1 marker: a byte flipped (crc)",              "broken",  "marker_invalid",               marker_flipped },
		{ "G1 marker truncated (torn write)",             "broken",  "marker_invalid",               marker_truncated },
		{ "G4 marker unreadable (a directory in its place)", "broken", "marker_unreadable",           marker_is_a_directory },
		{ "G1 marker of another window",                  "broken",  "left_evidence_mismatch",       marker_other_hid },
		{ "G1 marker of another copy",                    "broken",  "left_evidence_mismatch",       marker_other_copy },
		{ "G1 marker of another epoch",                   "broken",  "left_evidence_epoch_mismatch", marker_other_epoch },
		{ "marker hold (sticky)",                         "hold",    "hold:no_grant",                marker_hold },
		{ "marker pending at open",                       "broken",  "pending_marker_at_open",       marker_pending },
		{ "G2 record deleted (marker and detail remain)", "broken",  "marker_without_copy_state",    record_deleted },
		{ "G2 record rewritten as serving, marker present", "broken", "marker_with_serving",         record_serving },
		{ "G2 record rewritten as replica, marker present", "broken", "marker_with_replica",         record_replica },
		{ "G4 record digest wrong",                       "broken",  "copy_state_invalid",           record_digest_wrong },
		{ "record of another copy (marker and detail remain)", "broken", "marker_without_copy_state", record_other_copy },
		{ "G4 record ahead of the DB (rolled back)",      "broken",  "copy_state_invalid",           record_rolled_back },
		{ "G4 record garbage",                            "broken",  "copy_state_invalid",           record_garbage },
		{ "detail key deleted",                           "broken",  "left_record_without_detail",   detail_deleted },
		{ "detail key of another window (same copy)",     "broken",  "left_evidence_mismatch",       detail_other_hid },
		{ "detail key of another copy (marker, record remain)", "broken", "left_record_without_detail", detail_other_copy },
		{ "G4 detail key garbage",                        "broken",  "left_pending_invalid",         detail_garbage },
		{ "marker and record both lost (detail remains)", "broken",  "left_pending_key_without_copy_state", marker_and_record_deleted },
		{ "serving record, the marker still there",       "broken",  "marker_with_serving",          serving_with_a_stray_marker },
		{ "serving record, the detail key still there",   "broken",  "left_pending_key_with_serving", serving_with_a_stray_detail },
	};

	const char* refused_points() { return "role_master promote map_self_master user_write internal_write local_read"; }

	void check_every_point_refuses(storage_rocksdb* s, const string& what) {
		const lg::point pts[] = { lg::pt_role_master, lg::pt_promote, lg::pt_map_self_master, lg::pt_user_write, lg::pt_internal_write, lg::pt_local_read };
		for (size_t i = 0; i < 6; i++) {
			const string r = s->left_guard_check(pts[i]);
			if (r.empty()) cut_fail("%s: point %s is not refused", what.c_str(), lg::point_name(pts[i]));
		}
		// a client write, a delete, flush_all, the identity and generation writes, a local read
		string v;
		if (left_test::set_string(s, "damaged-write", "v") != -1) cut_fail("%s: a client write passed", what.c_str());
		if (left_test::remove_key(s, "key001") != -1) cut_fail("%s: a delete passed", what.c_str());
		if (s->truncate(0) != -1) cut_fail("%s: flush_all passed", what.c_str());
		if (s->new_copy_identity("t") >= 0) cut_fail("%s: an identity write passed", what.c_str());
		if (s->advance_source_epoch("t") >= 0) cut_fail("%s: an epoch write passed", what.c_str());
		if (left_test::get_string(s, "key001", v) != -1) cut_fail("%s: a local read was served", what.c_str());
		// the role: no promotion, no serving record
		string why;
		if (!s->promotion_forbidden(why)) cut_fail("%s: a Master role is not forbidden", what.c_str());
		if (why.find("old master guard") == string::npos) cut_fail("%s: the refusal does not name the guard: %s", what.c_str(), why.c_str());
		if (s->note_role_serving() != 1) cut_fail("%s: note_role_serving was not refused", what.c_str());
	}

	void check_nothing_refuses(storage_rocksdb* s, const string& what) {
		const lg::point pts[] = { lg::pt_role_master, lg::pt_promote, lg::pt_map_self_master, lg::pt_user_write, lg::pt_internal_write, lg::pt_local_read };
		for (size_t i = 0; i < 6; i++) {
			const string r = s->left_guard_check(pts[i]);
			if (!r.empty()) cut_fail("%s: point %s is refused: %s", what.c_str(), lg::point_name(pts[i]), r.c_str());
		}
		string v;
		if (left_test::set_string(s, "healthy-write", "v") != 0) cut_fail("%s: a client write was refused", what.c_str());
		if (left_test::get_string(s, "healthy-write", v) != 0) cut_fail("%s: a local read was refused", what.c_str());
	}

	void test_every_way_the_evidence_can_be_damaged_ends_fail_closed_at_every_check_point()
	{
		if (geteuid() == 0) {
			// nothing here depends on file permissions: a directory in the marker's place is the unreadable case
		}
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			const damage& d = cases[i];
			make_fenced_disk(dir_a);
			d.apply(dir_a);
			storage_rocksdb* s = open_db(dir_a);
			const string what = d.name;
			if (string(s->get_left_guard_status().state) != d.want_state) {
				cut_fail("%s: the state is %s (%s), expected %s", d.name, s->get_left_guard_status().state.c_str(),
					s->get_left_guard_status().why.c_str(), d.want_state);
			}
			const string why = s->get_left_guard_status().why;
			if (why.compare(0, strlen(d.want_why), d.want_why) != 0) {
				cut_fail("%s: the reason is [%s], expected it to start with [%s]", d.name, why.c_str(), d.want_why);
			}
			// fenced, hold and broken are all frozen: every point refuses
			check_every_point_refuses(s, what);
			// R-FROZEN: not one of the refused attempts moved the DB (the copy was closed by destroy(): the open wrote nothing)
			destroy(s);
			cut_remove_path(dir_a, NULL);
		}
	}

	void test_the_evidence_lost_together_is_tolerated_in_the_writer_stage_and_unknown_when_enforced()
	{
		// marker, record and detail key all gone from a non-empty copy: in the writer stage (stage 1) the copy opens ok and says
		// so; the reader stage turns exactly this into `unknown` (left_guard.h: kEnforceMissingRecord)
		make_fenced_disk(dir_a);
		marker_record_and_detail_deleted(dir_a);
		storage_rocksdb* s = open_db(dir_a);
		cppcut_assert_equal(string("ok"), string(s->get_left_guard_status().state));
		cppcut_assert_equal(true, s->get_left_guard_status().record_missing_tolerated);
		check_nothing_refuses(s, "tolerated");
		// it is given its record with its next role
		cs::record r;
		cppcut_assert_equal(false, s->get_copy_state(r));
		cppcut_assert_equal(0, s->note_role_serving());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("serving"), r.kind);
		destroy(s);
		// and the same disk under the reader stage's rule (the pure classification the open would apply)
		lg::inputs in;
		in.db_empty = false;
		in.copy_id_file_present = true;
		in.enforce_missing_record = true;
		cppcut_assert_equal(static_cast<int>(lg::st_unknown), static_cast<int>(lg::classify(in).st));
	}

	void test_another_copys_record_applied_as_an_ordinary_key_is_not_evidence_about_this_copy()
	{
		// a rolling upgrade: a replica that still runs a binary which does not know the key applies the master's copy state
		// record from its stream as a user key. When it is upgraded the record it finds names the MASTER's copy. That is not a
		// copy that was an old master and must not freeze it.
		storage_rocksdb* master = open_db(dir_a, true);
		cppcut_assert_equal(0, master->note_role_serving());
		storage_rocksdb* replica = open_db(dir_b, true);
		for (int i = 0; i < 5; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(replica, k, "v"));
		}
		const string master_record = master->get_copy_state_text();
		cppcut_assert_equal(false, master_record.empty());
		cppcut_assert_equal(0, replica->write_reserved_for_test(storage_rocksdb::kCopyStateKey, master_record));
		destroy(replica);
		replica = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(replica->get_left_guard_status().state));
		cppcut_assert_equal(true, replica->get_left_guard_status().foreign_record);
		cppcut_assert_equal(true, replica->get_left_guard_status().record_missing_tolerated);
		check_nothing_refuses(replica, "replica with the master's record");
		// the same for the detail key a master leaves for its window
		destroy(replica);
		replica = open_db(dir_b);
		cppcut_assert_equal(0, replica->write_reserved_for_test(storage_rocksdb::kLeftPendingKey, "v1 p0-a1-9 the-masters-copy:1 E m i 5 0"));
		destroy(replica);
		replica = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(replica->get_left_guard_status().state));
		cppcut_assert_equal(true, replica->get_left_guard_status().foreign_record);
		check_nothing_refuses(replica, "replica with the master's window key");
		// its next role gives it its own record
		cs::record r;
		cppcut_assert_equal(false, replica->get_copy_state(r));
		cppcut_assert_equal(0, replica->note_role_replica());
		cppcut_assert_equal(true, replica->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(replica->get_copy_id(), r.copy_id);
		destroy(replica);
		replica = open_db(dir_b);
		// its own record is there now; the master's window key (still an ordinary key in this copy) is still ignored
		cppcut_assert_equal(true, replica->get_left_guard_status().foreign_record);
		cppcut_assert_equal(false, replica->get_left_guard_status().record_missing_tolerated);
		cppcut_assert_equal(string("ok"), string(replica->get_left_guard_status().state));
		destroy(replica);
		destroy(master);
	}

	void test_a_healthy_serving_and_replica_copy_refuse_nothing()
	{
		storage_rocksdb* s = open_db(dir_a, true);
		for (int i = 0; i < 5; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(s, k, "v"));
		}
		cppcut_assert_equal(string("ok"), string(s->get_left_guard_status().state));
		check_nothing_refuses(s, "replica");
		cppcut_assert_equal(0, s->note_role_serving());
		check_nothing_refuses(s, "serving");
		string why;
		cppcut_assert_equal(false, s->promotion_forbidden(why));
		destroy(s);
		// restart: still ok, the same record
		s = open_db(dir_a);
		cppcut_assert_equal(string("ok"), string(s->get_left_guard_status().state));
		cs::record r;
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("serving"), r.kind);
		check_nothing_refuses(s, "serving after a restart");
		destroy(s);
	}

	void test_a_frozen_open_changes_nothing_on_the_disk()
	{
		// the open of a fenced copy writes nothing: not an identity, not a generation, not a count record
		make_fenced_disk(dir_a);
		const string before = slurp(marker_path(dir_a));
		storage_rocksdb* s = open_db(dir_a);
		const uint64_t latest = s->get_latest_sequence_number();
		destroy(s);
		s = open_db(dir_a);
		cppcut_assert_equal(latest, s->get_latest_sequence_number());
		destroy(s);
		cppcut_assert_equal(before, slurp(marker_path(dir_a)));
	}

	// ---- swap / switch / G1 ---------------------------------------------------------------------------------------------

	int copy_flat(const string& from, const string& to) {
		return system(("cp -a '" + from + "'/. '" + to + "'/").c_str());
	}

	bool reserved(storage_rocksdb* s, const string& key, string& v) { return s->read_reserved_for_test(key, v); }

	void test_a_snapshot_swap_rewrites_the_record_and_deletes_the_window_keys()
	{
		storage_rocksdb* master = open_db(dir_a, true);
		storage_rocksdb* dest = open_db(dir_b, true);
		cppcut_assert_equal(0, left_test::set_string(master, "k", "v"));
		cppcut_assert_equal(0, master->note_role_serving());
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(0, master->history_fence_install(5, snap, res));
		storage_rocksdb::left_window_args a;
		a.hid = "p0-a1-9"; a.gen = 5; a.partition = 0; a.leader_epoch = 7; a.map_version = 12;
		a.from_epoch = master->get_source_epoch(); a.left_copy_id = master->get_copy_id();
		a.left_master_id = master->get_master_id(); a.left_incarnation = master->get_incarnation();
		a.succ_master_id = a.left_master_id; a.succ_incarnation = "i"; a.succ_copy_id = "s:1";
		cppcut_assert_equal(0, master->left_pending(a, res));
		// the master's disk now carries everything a window leaves: a left_pending record and the detail key (and, planted, a
		// rejoin record), all of which travel inside a checkpoint
		cppcut_assert_equal(0, master->write_reserved_for_test(storage_rocksdb::kLeftRejoinKey, "v2 planted"));
		string cp_path;
		uint64_t cp_seq = 0;
		cppcut_assert_equal(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		string staging;
		cppcut_assert_equal(0, dest->prepare_snapshot_staging(staging));
		cppcut_assert_equal(0, copy_flat(cp_path, staging));
		cppcut_assert_equal(0, master->remove_snapshot_checkpoint(cp_path));
		cppcut_assert_equal(0, dest->swap_in_snapshot(staging, cp_seq));
		// the new copy is a replica of its own id; the master's record, detail key and rejoin record did not come with it
		cs::record r;
		cppcut_assert_equal(true, dest->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(dest->get_copy_id(), r.copy_id);
		cppcut_assert_equal(string(""), r.hid);
		cppcut_assert_equal(true, dest->get_copy_id() != master->get_copy_id());
		string v;
		cppcut_assert_equal(false, reserved(dest, storage_rocksdb::kLeftPendingKey, v));
		cppcut_assert_equal(false, reserved(dest, storage_rocksdb::kLeftRejoinKey, v));
		cppcut_assert_equal(true, reserved(dest, storage_rocksdb::kCopyStateKey, v));
		cs::record parsed;
		string why;
		cppcut_assert_equal(true, cs::parse(v, parsed, why));
		cppcut_assert_equal(dest->get_copy_id(), parsed.copy_id);
		// and it opens as an ordinary copy
		destroy(dest);
		dest = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(dest->get_left_guard_status().state));
		cppcut_assert_equal(false, dest->get_left_guard_status().record_missing_tolerated);
		check_nothing_refuses(dest, "swapped copy");
		destroy(dest);
		destroy(master);
	}

	void test_a_copy_restored_from_a_backup_of_a_prepared_master_is_a_new_ordinary_copy()
	{
		// a checkpoint taken while the master was prepared for a window (P0) carries the left_pending record and the detail key
		storage_rocksdb* master = open_db(dir_a, true);
		cppcut_assert_equal(0, left_test::set_string(master, "k", "v"));
		cppcut_assert_equal(0, master->note_role_serving());
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(0, master->history_fence_install(5, snap, res));
		storage_rocksdb::left_window_args a;
		a.hid = "p0-a1-9"; a.gen = 5; a.partition = 0; a.leader_epoch = 7; a.map_version = 12;
		a.from_epoch = master->get_source_epoch(); a.left_copy_id = master->get_copy_id();
		a.left_master_id = master->get_master_id(); a.left_incarnation = master->get_incarnation();
		a.succ_master_id = a.left_master_id; a.succ_incarnation = "i"; a.succ_copy_id = "s:1";
		cppcut_assert_equal(0, master->left_pending(a, res));
		string cp_path;
		uint64_t cp_seq = 0;
		cppcut_assert_equal(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		const string master_id = master->get_copy_id();
		// put the checkpoint's files where a restore puts them, with the RESTORED marker
		cut_remove_path(dir_b, NULL);
		mkdir(dir_b, 0700);
		cppcut_assert_equal(0, system(("mkdir -p '" + string(dir_b) + "/flare.rocksdb' && cp -a '" + cp_path + "'/. '" + dir_b + "/flare.rocksdb'/").c_str()));
		spit(string(dir_b) + "/flare.rocksdb/RESTORED", "restored\n");
		master->remove_snapshot_checkpoint(cp_path);
		storage_rocksdb* r = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(r->get_left_guard_status().state));
		cs::record rec;
		cppcut_assert_equal(true, r->get_copy_state(rec));
		cppcut_assert_equal(string("replica"), rec.kind);
		cppcut_assert_equal(r->get_copy_id(), rec.copy_id);
		cppcut_assert_equal(true, r->get_copy_id() != master_id);
		string v;
		cppcut_assert_equal(false, reserved(r, storage_rocksdb::kLeftPendingKey, v));
		check_nothing_refuses(r, "restored copy");
		destroy(r);
		r = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(r->get_left_guard_status().state));
		cppcut_assert_equal(false, r->get_left_guard_status().record_missing_tolerated);
		destroy(r);
		destroy(master);
	}

	void test_a_seeded_swap_does_the_same_in_its_restore_batch()
	{
		storage_rocksdb* master = open_db(dir_a, true);
		storage_rocksdb* dest = open_db(dir_b, true);
		cppcut_assert_equal(0, left_test::set_string(master, "k", "v"));
		cppcut_assert_equal(0, master->note_role_serving());
		cppcut_assert_equal(0, master->write_reserved_for_test(storage_rocksdb::kLeftPendingKey, "v1 planted p c E m i 1 0"));
		cppcut_assert_equal(0, master->write_reserved_for_test(storage_rocksdb::kLeftRejoinKey, "v2 planted"));
		string cp_path;
		uint64_t cp_seq = 0;
		cppcut_assert_equal(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		string staging;
		cppcut_assert_equal(0, dest->prepare_snapshot_staging(staging));
		cppcut_assert_equal(0, copy_flat(cp_path, staging));
		cppcut_assert_equal(0, master->remove_snapshot_checkpoint(cp_path));
		cppcut_assert_equal(0, dest->reserve_restore("a"));
		cppcut_assert_equal(0, dest->swap_in_snapshot(staging, cp_seq, true, false, "a"));
		cs::record r;
		cppcut_assert_equal(true, dest->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(dest->get_copy_id(), r.copy_id);
		string v;
		cppcut_assert_equal(false, reserved(dest, storage_rocksdb::kLeftPendingKey, v));
		cppcut_assert_equal(false, reserved(dest, storage_rocksdb::kLeftRejoinKey, v));
		destroy(dest);
		dest = open_db(dir_b);
		cppcut_assert_equal(string("ok"), string(dest->get_left_guard_status().state));
		cppcut_assert_equal(false, dest->get_left_guard_status().record_missing_tolerated);
		destroy(dest);
		destroy(master);
	}

	void test_a_staged_switch_rewrites_the_record_and_deletes_the_window_keys()
	{
		storage_rocksdb* s = open_db(dir_a, true);
		cppcut_assert_equal(0, left_test::set_string(s, "k", "v"));
		cppcut_assert_equal(0, s->note_role_serving());
		storage_rocksdb* stg = s->open_staging("i1", false);
		cppcut_assert_not_null(stg);
		cppcut_assert_equal(0, left_test::set_string(stg, "k", "rebuilt"));
		cppcut_assert_equal(0, stg->adopt_history("M", "E", 1));
		const string staged_id = stg->get_copy_id();
		// what a staging copy made from a source's files can carry: the source's serving record (for the staged id), a window's
		// detail key and a rejoin record
		cs::record planted;
		planted.copy_id = staged_id;
		planted.kind = "serving";
		planted.epoch = "E";
		planted.gen = 99;
		planted.seq_before = 1;
		planted.n_ops = 1;
		cppcut_assert_equal(0, stg->write_reserved_for_test(storage_rocksdb::kCopyStateKey, cs::serialize(planted)));
		cppcut_assert_equal(0, stg->write_reserved_for_test(storage_rocksdb::kLeftPendingKey, "v1 planted p c E m i 1 0"));
		cppcut_assert_equal(0, stg->write_reserved_for_test(storage_rocksdb::kLeftRejoinKey, "v2 planted"));
		cppcut_assert_equal(0, stg->seal());
		delete stg;
		cppcut_assert_equal(0, s->switch_to_staging("i1", staged_id));
		cs::record r;
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(staged_id, r.copy_id);
		string v;
		cppcut_assert_equal(false, reserved(s, storage_rocksdb::kLeftPendingKey, v));
		cppcut_assert_equal(false, reserved(s, storage_rocksdb::kLeftRejoinKey, v));
		cppcut_assert_equal(true, reserved(s, storage_rocksdb::kCopyStateKey, v));
		cs::record parsed;
		string why;
		cppcut_assert_equal(true, cs::parse(v, parsed, why));
		cppcut_assert_equal(string("replica"), parsed.kind);
		destroy(s);
		s = open_db(dir_a);
		cppcut_assert_equal(string("ok"), string(s->get_left_guard_status().state));
		cppcut_assert_equal(false, s->get_left_guard_status().record_missing_tolerated);
		destroy(s);
	}

	void test_the_resets_and_the_emergency_reopen_give_the_new_copy_its_own_record()
	{
		storage_rocksdb* s = open_db(dir_a, true);
		cppcut_assert_equal(0, left_test::set_string(s, "k", "v"));
		cppcut_assert_equal(0, s->note_role_serving());
		string before = s->get_copy_id();
		// hard_reset: an empty copy of another id, a replica
		cppcut_assert_equal(0, s->hard_reset());
		cs::record r;
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		cppcut_assert_equal(true, s->get_copy_id() != before);
		// G1: the emergency empty reopen (what a failed reopen falls back to) used to leave the id of the copy that was gone
		cppcut_assert_equal(0, left_test::set_string(s, "k2", "v"));
		cppcut_assert_equal(0, s->note_role_serving());
		before = s->get_copy_id();
		cppcut_assert_equal(0, s->emergency_reopen_empty_for_test());
		cppcut_assert_equal(true, s->get_copy_id() != before);
		cppcut_assert_equal(true, s->copy_identity_consistent());
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		cppcut_assert_equal(static_cast<uint32_t>(0), static_cast<uint32_t>(s->count()));
		string f;
		copy_fs::read_small_file_status(string(dir_a) + "/flare.rocksdb/COPY_ID", f, NULL);
		cppcut_assert_equal(s->get_copy_id(), f);
		// quarantine_reset: the copy moves aside, an empty one takes its place
		cppcut_assert_equal(0, left_test::set_string(s, "k3", "v"));
		before = s->get_copy_id();
		string moved;
		cppcut_assert_equal(0, s->quarantine_reset(moved));
		cppcut_assert_equal(true, s->get_copy_state(r));
		cppcut_assert_equal(string("replica"), r.kind);
		cppcut_assert_equal(s->get_copy_id(), r.copy_id);
		cppcut_assert_equal(true, s->get_copy_id() != before);
		destroy(s);
		s = open_db(dir_a);
		cppcut_assert_equal(string("ok"), string(s->get_left_guard_status().state));
		destroy(s);
	}

	// ---- the audits ---------------------------------------------------------------------------------------------------------

	bool read_src(const string& name, string& out) {
		const char* base = getenv("BASE_DIR");
		vector<string> cands;
		if (base != NULL) cands.push_back(string(base) + "/../src/lib/" + name);
		cands.push_back("../../src/lib/" + name);
		cands.push_back("../src/lib/" + name);
		cands.push_back("src/lib/" + name);
		for (size_t i = 0; i < cands.size(); i++) {
			ifstream in(cands[i].c_str());
			if (in) {
				stringstream ss;
				ss << in.rdbuf();
				out = ss.str();
				return true;
			}
		}
		return false;
	}

	// function name -> the lines in it that match `re` (comments skipped)
	map<string, vector<string> > matches_by_function(const string& src, const regex& re) {
		map<string, vector<string> > out;
		istringstream in(src);
		string line, fn;
		const regex def("^[A-Za-z_][^(]*storage_rocksdb::([A-Za-z_0-9]+)\\(.*");
		while (getline(in, line)) {
			smatch m;
			if (regex_match(line, m, def)) {
				fn = m[1];
				continue;
			}
			const size_t first = line.find_first_not_of(" \t");
			if (first == string::npos) continue;
			if (line.compare(first, 2, "//") == 0 || line[first] == '*' || line.compare(first, 2, "/*") == 0) continue;
			if (regex_search(line, re)) out[fn].push_back(line);
		}
		return out;
	}

	void test_no_write_reaches_the_db_except_through_the_gate()
	{
		string cc, handover, guard, header;
		if (!read_src("storage_rocksdb.cc", cc) || !read_src("storage_rocksdb_handover.cc", handover)
				|| !read_src("storage_rocksdb_leftguard.cc", guard) || !read_src("storage_rocksdb.h", header)) {
			cut_omit("src/lib is not reachable from the test directory");
		}
		const regex direct("_db->(Put|Delete|SingleDelete|DeleteRange|Merge|Write|Flush|FlushWAL|CompactRange|CompactFiles|SetOptions|"
			"CreateColumnFamily|DropColumnFamily|DeleteFile|IngestExternalFile|SetDBOptions)\\(");
		// the two files that hold the storage: not one direct call of a writing / maintenance API
		const map<string, vector<string> > a = matches_by_function(cc, direct);
		const map<string, vector<string> > b = matches_by_function(handover, direct);
		if (!a.empty() || !b.empty()) {
			string names;
			for (map<string, vector<string> >::const_iterator it = a.begin(); it != a.end(); ++it) names += "storage_rocksdb.cc:" + it->first + " ";
			for (map<string, vector<string> >::const_iterator it = b.begin(); it != b.end(); ++it) names += "storage_rocksdb_handover.cc:" + it->first + " ";
			cut_fail("a DB write / maintenance call bypasses the write gate (use the _w_* wrapper): %s", names.c_str());
		}
		// the guard's own file: only the test seams (RocksDB's own background work, a damaged disk) call the DB raw
		const map<string, vector<string> > g = matches_by_function(guard, direct);
		set<string> allowed;
		allowed.insert("force_background_work_for_test");
		allowed.insert("write_reserved_for_test");
		allowed.insert("delete_reserved_for_test");
		for (map<string, vector<string> >::const_iterator it = g.begin(); it != g.end(); ++it) {
			if (!allowed.count(it->first)) cut_fail("storage_rocksdb_leftguard.cc:%s writes the DB without the gate", it->first.c_str());
		}
		// the header: only inside the gate's wrappers (11 of them: the templates and the three with a fixed signature)
		size_t n = 0;
		// (put_raw_for_test is an old test seam that writes a record get() cannot decode, raw: it is not a production path)
		{
			const size_t raw = header.find("int put_raw_for_test(");
			cppcut_assert_equal(true, raw != string::npos);
			header.erase(raw, header.find('}', raw) - raw);
		}
		for (size_t at = 0; (at = header.find("this->_db->", at)) != string::npos; at++) {
			const size_t e = header.find('(', at);
			const string call = header.substr(at + 11, e - at - 11);
			static const char* w[] = { "Put", "Delete", "Write", "Flush", "FlushWAL", "CompactRange", "CompactFiles", "SetOptions", "CreateColumnFamily", "DropColumnFamily" };
			for (size_t i = 0; i < 10; i++) if (call == w[i]) n++;
		}
		cppcut_assert_equal(static_cast<size_t>(10), n);
		// the gate is entered in each of them
		size_t scopes = 0;
		for (size_t at = 0; (at = header.find("gate_scope g(this);", at)) != string::npos; at++) scopes++;
		cppcut_assert_equal(static_cast<size_t>(10), scopes);
	}

	// Nothing in flared marks a window: the only callers of the old master's window functions are the op that parses the
	// operator's line (and the functions themselves). The operator marks windows (stage 3) and does not while the constants table
	// is not approved (left_limits.h).
	void test_nothing_in_flared_marks_a_window()
	{
		const char* files[] = { "cluster.cc", "handler_reconstruction.cc", "handler_wal_follower.cc", "handler_monitor.cc",
			"storage_rocksdb.cc", "storage_rocksdb_handover.cc", "op_node_sync.cc", "op_stats.cc", "op_wal_pin.cc" };
		for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
			string src;
			if (!read_src(files[i], src)) {
				cut_omit("src/lib is not reachable from the test directory");
			}
			const char* callers[] = { "left_pending(", "left_fence_begin(", "left_fence_finish(", "left_pending_cancel(" };
			for (size_t j = 0; j < 4; j++) {
				if (src.find(callers[j]) != string::npos) {
					cut_fail("%s calls %s: only op_history.cc (the operator's line) may", files[i], callers[j]);
				}
			}
		}
		string op;
		cppcut_assert_equal(true, read_src("op_history.cc", op));
		cppcut_assert_equal(true, op.find("rdb->left_pending(") != string::npos);
		// the constants table says "not approved", and flared never consults a table to decide to mark
		string limits;
		cppcut_assert_equal(true, read_src("left_limits.h", limits));
		cppcut_assert_equal(true, limits.find("false,					// reviewed: NOT YET APPROVED") != string::npos);
		string cl;
		cppcut_assert_equal(true, read_src("cluster.cc", cl));
		cppcut_assert_equal(true, cl.find("continuation_approved") == string::npos);
	}

	// every reserved key and what a snapshot swap's restore batch and a staged switch's batch do with it. A NEW reserved key
	// that is not in this table fails the test: someone has to decide what a swap and a switch do with it (design 4.2.1a).
	struct key_policy {
		const char* name;
		const char* swap;		// rewritten | deleted | carried
		const char* switchb;
		const char* why;
	};

	void test_every_reserved_key_has_a_decision_for_the_swap_and_the_switch()
	{
		string cc;
		if (!read_src("storage_rocksdb.cc", cc)) {
			cut_omit("src/lib/storage_rocksdb.cc is not reachable from the test directory");
		}
		const key_policy table[] = {
			// rewritten by the restore batch of a swap (the cursor, the history and the incarnation of the NEW copy)
			{ "kReplLastLsnKey",              "rewritten", "carried",   "the swap sets the checkpoint's cursor; a switch keeps the staged copy's own" },
			{ "kReplSourceEpochKey",          "rewritten", "carried",   "the swap sets the inherited history" },
			{ "kReplSourceEpochReasonKey",    "rewritten", "carried",   "the swap sets seed / inherited" },
			{ "kReplIncarnationKey",          "rewritten", "carried",   "the swap mints a new receiver incarnation" },
			{ "kReplRestoreDoneKey",          "rewritten", "carried",   "the swap's completion marker" },
			{ "kReplRebuiltFromKey",          "deleted",   "carried",   "the source's evidence says nothing about the new copy (a staged copy sets its own with adopt_history)" },
			{ "kPartitionBindingKey",         "deleted",   "deleted",   "the new copy is bound again when the map makes it Active" },
			{ "kRestoredUnverifiedKey",       "deleted",   "deleted",   "a replicated copy is not a restored one" },
			{ "kUserWriteStateKey",           "rewritten", "carried",   "a reserved restore value is never kept (written)" },
			{ "kCopyIdKey",                   "rewritten", "carried",   "a seed writes its successor id in the batch; otherwise new_copy_identity follows at once; a staged copy has its own" },
			{ "kBulkChainKey",                "rewritten", "carried",   "a seed appends its receipt; otherwise the checkpoint's chain is the new copy's lineage (unchanged by this stage)" },
			{ "kBulkPendingKey",              "deleted",   "carried",   "a seed completes the bulk; otherwise unchanged by this stage" },
			// THIS stage: the copy state record and the window keys are decided per key, not carried
			{ "kCopyStateKey",                "rewritten", "rewritten", "the new copy is a replica of the id it has, in the SAME batch (a source's serving / left_pending never moves over)" },
			{ "kLeftPendingKey",              "deleted",   "deleted",   "a window's detail key belongs to the copy that was prepared for it" },
			{ "kLeftRejoinKey",               "deleted",   "deleted",   "a rejoin record belongs to the copy that was rejoined" },
			// carried today, unchanged by this stage (design 4.2.1a: only the new keys' rule is decided here). Each is bound to an
			// epoch / master id / incarnation / copy id that a different copy does not match, which is why carrying them is harmless
			{ "kReplMasterIdKey",             "carried",   "carried",   "adopted from the source anyway (a swap keeps the lineage the cursor belongs to)" },
			{ "kReplRebuiltFromSuspendedKey", "carried",   "carried",   "a rebuild's own evidence of the stored copy" },
			{ "kReplPendingHistoryKey",       "carried",   "carried",   "a pending history is bound to a hid, an epoch and an incarnation of its own copy; a different copy refuses it (incarnation)" },
			{ "kReplContinuedKey",            "carried",   "carried",   "bound to an epoch pair and a deadline" },
			{ "kReplContinuationKey",         "carried",   "carried",   "the probe answers only for the epoch / master id / incarnation of the copy that answers" },
			{ "kStandbyContinuationKey",      "carried",   "carried",   "an external follower's own record (not a Flare copy's)" },
			{ "kReplHandoverDoneKey",         "carried",   "carried",   "bound to a hid and a generation" },
			{ "kCountRecordKey",              "carried",   "carried",   "bound to a copy id and a sequence: it never matches another copy" },
		};
		set<string> decided;
		for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
			cppcut_assert_equal(true, decided.insert(table[i].name).second);
			const string sw = table[i].swap, sg = table[i].switchb;
			cppcut_assert_equal(true, sw == "rewritten" || sw == "deleted" || sw == "carried");
			cppcut_assert_equal(true, sg == "rewritten" || sg == "deleted" || sg == "carried");
			cppcut_assert_equal(true, strlen(table[i].why) > 10);
		}
		// every key is_reserved_key lists
		const size_t from = cc.find("bool storage_rocksdb::is_reserved_key(");
		const size_t to = cc.find("// }}}", from);
		cppcut_assert_equal(true, from != string::npos && to != string::npos);
		const string body = cc.substr(from, to - from);
		set<string> listed;
		const regex name("\\b(k[A-Za-z]+Key)\\b");
		for (sregex_iterator it(body.begin(), body.end(), name), end; it != end; ++it) listed.insert((*it)[1]);
		for (set<string>::const_iterator it = listed.begin(); it != listed.end(); ++it) {
			if (!decided.count(*it)) cut_fail("the reserved key %s has no decision for the swap / the switch: add it to the table with a reason", it->c_str());
		}
		for (set<string>::const_iterator it = decided.begin(); it != decided.end(); ++it) {
			if (!listed.count(*it)) cut_fail("the table names %s, which is not a reserved key any more", it->c_str());
		}
		// the decisions that this stage makes are really in the two batches: the swap's restore batch and the switch's batch
		const size_t swap_at = cc.find("restore.Delete(kLeftPendingKey);");
		cppcut_assert_equal(true, swap_at != string::npos);
		cppcut_assert_equal(true, cc.find("restore.Delete(kLeftRejoinKey);") != string::npos);
		cppcut_assert_equal(true, cc.find("this->_cs_add(restore,") != string::npos);
		cppcut_assert_equal(true, cc.find("bb.Delete(kLeftPendingKey);") != string::npos);
		cppcut_assert_equal(true, cc.find("bb.Delete(kLeftRejoinKey);") != string::npos);
		cppcut_assert_equal(true, cc.find("this->_cs_add(bb,") != string::npos);
		// and every path that writes the copy id writes the record in the same batch
		cppcut_assert_equal(true, cc.find("this->_persist_copy_id(id, false)") != string::npos);
		cppcut_assert_equal(true, cc.find("this->_persist_copy_id(next, true)") != string::npos);
	}

	void none_dir(const char*) {}

	// ---- the copy's own identity as a tri-state (review of 79ed7db5, P1) ----------------------------------------------------

	const string K_ID = storage_rocksdb::kCopyIdKey;

	struct id_damage {
		const char* name;
		bool proven;		// the identity is still proven after the damage
		const char* want_reason;
		bool fault_file;	// COPY_ID read fails with EIO while the copy is opened
		void (*apply)(const char* dir);
	};

	void id_key_absent(const char* dir) { raw_db r(dir); r.del(K_ID); }
	void id_file_absent(const char* dir) { unlink((string(dir) + "/flare.rocksdb/" + copy_fs::kCopyIdFile).c_str()); }
	void id_both_absent(const char* dir) { id_key_absent(dir); id_file_absent(dir); }
	void id_key_empty(const char* dir) { raw_db r(dir); r.put(K_ID, ""); }
	void id_file_empty(const char* dir) { spit(string(dir) + "/flare.rocksdb/" + copy_fs::kCopyIdFile, ""); }
	void id_disagree(const char* dir) { spit(string(dir) + "/flare.rocksdb/" + copy_fs::kCopyIdFile, "another-copy:1"); }

	// a non-empty serving copy, closed; the record and the identity are this copy's
	void make_serving_disk(const char* dir, string& id, string& record) {
		storage_rocksdb* s = open_db(dir, true);
		for (int i = 0; i < 10; i++) {
			char k[32];
			snprintf(k, sizeof(k), "key%03d", i);
			cppcut_assert_equal(0, left_test::set_string(s, k, "v"));
		}
		cppcut_assert_equal(0, s->note_role_serving());
		id = s->get_copy_id();
		record = s->get_copy_state_text();
		destroy(s);
	}

	void test_an_identity_that_is_not_proven_takes_no_record_or_detail_as_evidence()
	{
		const id_damage damages[] = {
			{"none", true, "", false, none_dir},
			{"key absent", false, "key_absent,file_present", false, id_key_absent},
			{"file absent (the key names the copy)", true, "key_present,file_absent", false, id_file_absent},
			{"both absent", false, "key_absent,file_absent", false, id_both_absent},
			{"key unreadable (empty value)", false, "key_unreadable,file_present", false, id_key_empty},
			{"file unreadable (empty)", false, "key_present,file_unreadable", false, id_file_empty},
			{"file unreadable (EIO)", false, "key_present,file_unreadable", true, none_dir},
			{"key and file disagree", false, "key_file_disagree", false, id_disagree},
		};
		// who the evidence names: this copy / another copy / nothing
		const char* whose[] = {"this copy's record", "another copy's record", "this copy's detail", "another copy's detail", "no record, no detail"};
		for (size_t d = 0; d < sizeof(damages) / sizeof(damages[0]); d++) {
			for (size_t w = 0; w < sizeof(whose) / sizeof(whose[0]); w++) {
				const string what = string(damages[d].name) + " / " + whose[w];
				string id, record;
				make_serving_disk(dir_a, id, record);
				cs::record rec;
				string why;
				cppcut_assert_equal(true, cs::parse(record, rec, why));
				{
					raw_db r(dir_a);
					if (w == 0 || w == 1) {
						rec.copy_id = w == 0 ? id : string("the-masters-copy:1");
						r.put(K_STATE, cs::serialize(rec));
					} else {
						r.del(K_STATE);
						if (w == 2 || w == 3) {
							r.put(K_DETAIL, "v1 p0-a1-9 " + (w == 2 ? id : string("the-masters-copy:1")) + " E m i 5 0");
						}
					}
				}
				damages[d].apply(dir_a);
				if (damages[d].fault_file) copy_fs::set_read_fault_for_test(copy_fs::kCopyIdFile, EIO);
				storage_rocksdb* s = new storage_rocksdb(dir_a, 32, 4, 16, 4, 2, 86400, 1024);
				live.insert(s);
				cppcut_assert_equal(0, s->open());
				copy_fs::clear_read_faults_for_test();
				const storage_rocksdb::left_guard_status st = s->get_left_guard_status();
				const bool evidence = w != 4;
				{
					// continuation evidence needs the key AND the file agreeing: key-only is not frozen, and is still no evidence
					string cwhy;
					const bool agree = d == 0;
					if (s->left_guard_continuation_evidence_ok(cwhy) != (agree && st.state == "ok")) cut_fail("%s: continuation evidence is %s [%s]", what.c_str(), agree ? "refused" : "allowed", cwhy.c_str());
					if (!agree && cwhy != string("own_identity_unprovable:") + damages[d].want_reason) cut_fail("%s: the continuation reason is [%s]", what.c_str(), cwhy.c_str());
					if (st.continuation_block != (agree ? string("") : cwhy)) cut_fail("%s: status continuation_block [%s]", what.c_str(), st.continuation_block.c_str());
				}
				if (damages[d].proven) {
					// the control: with the identity proven, this copy's evidence counts and another copy's is ignored
					if (st.identity_reason != damages[d].want_reason) cut_fail("%s: the reason is [%s], expected [%s]", what.c_str(), st.identity_reason.c_str(), damages[d].want_reason);
					const bool foreign = w == 1 || w == 3;
					if (st.foreign_record != foreign) cut_fail("%s: foreign_record is %d", what.c_str(), st.foreign_record);
				} else {
					if (st.identity_reason != damages[d].want_reason) {
						cut_fail("%s: the reason is [%s], expected [%s]", what.c_str(), st.identity_reason.c_str(), damages[d].want_reason);
					}
					if (evidence) {
						// a record or a detail key was found: never ok, whoever it names
						if (st.state == "ok") cut_fail("%s: the copy is ok on a record or a detail key it cannot prove to be its own", what.c_str());
						if (st.state != "unknown") cut_fail("%s: the state is %s, expected unknown", what.c_str(), st.state.c_str());
						if (st.why.compare(0, 24, "own_identity_unprovable:") != 0) cut_fail("%s: the reason is [%s]", what.c_str(), st.why.c_str());
						if (!st.foreign_record) cut_fail("%s: the record / detail is not reported as not taken", what.c_str());
						check_every_point_refuses(s, what);
					} else if (st.foreign_record) {
						cut_fail("%s: nothing was found, yet something is reported as not taken", what.c_str());
					}
				}
				destroy(s);
			}
		}
	}

	void test_a_marker_is_still_evidence_when_the_identity_is_not_proven()
	{
		make_fenced_disk(dir_a);
		id_both_absent(dir_a);
		storage_rocksdb* s = open_db(dir_a);
		cppcut_assert_equal(string("broken"), string(s->get_left_guard_status().state));
		destroy(s);
	}
}

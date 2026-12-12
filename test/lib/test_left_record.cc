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
 *  test_left_record.cc
 *
 *  Old master continuation, stage 1 (design 3.4, 3.1.2, 7.2): the successor's continuation record v2
 *  (v1 still readable and byte for byte unchanged), the seal arguments that carry the old master's copy id
 *  and the H1 digest (d01 recomputed from the raw items), the commit that takes the left:<copy_id> owner
 *  and writes the v2 record, and the allowed-change check run on a record made by the REAL history_commit.
 */
#include <cppcutter.h>

#include "left_test_util.h"
#include <app.h>
#include <storage_rocksdb.h>
#include <wal_standby_policy.h>
#include <left_digest.h>
#include <left_limits.h>
#include <copy_switch_fs.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <sstream>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace ld = gree::flare::left_digest;
namespace ws = gree::flare::wal_standby;

namespace test_left_record
{
	const char dir_s[] = "tmp_left_record_s";
	typedef storage_rocksdb::continuation_record rec_t;

	storage_rocksdb* make_db(const char* dir) {
		cut_remove_path(dir, NULL);
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 2, 1, 1);
		cppcut_assert_equal(0, s->open());
		return s;
	}

	void drop(storage_rocksdb* s, const char* dir) {
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	rec_t v1_record() {
		rec_t r;
		r.hid = "p0-a1-9";
		r.from_epoch = "E1";
		r.to_epoch = "E2";
		r.seq = 500;
		r.left_master_id = "mid-a";
		r.left_incarnation = "inc-a";
		r.master_id = "mid-a";
		r.incarnation = "inc-s";
		r.old_last_lsn = 42;
		r.caught_up = true;
		r.leader_epoch = 3;
		r.map_version = 12;
		return r;
	}

	rec_t v2_record() {
		rec_t r = v1_record();
		r.v2 = true;
		r.partition = 7;
		r.gen = 5;
		r.left_copy_id = "uuid-a:2";
		r.copy_id = "uuid-s:5";
		r.committed_at_ms = 1700000000000ULL;
		r.prev_digest = string(64, 'a');
		r.d2 = storage_rocksdb::continuation_d2_hex(r);
		return r;
	}

	// ---- the record: v1 unchanged, v2 round trips -------------------------------------------------------

	void test_a_v1_record_is_byte_for_byte_what_it_was()
	{
		const rec_t r = v1_record();
		const string line = storage_rocksdb::serialize_continuation(r);
		cppcut_assert_equal(string("v1 p0-a1-9 E1 E2 500 mid-a inc-a mid-a inc-s 42 1 3 12 completed"), line);
		rec_t back;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(line, back));
		cppcut_assert_equal(false, back.v2);
		cppcut_assert_equal(line, storage_rocksdb::serialize_continuation(back));
		// the follower's own copy form
		rec_t f = r;
		f.follower_incarnation = "inc-f";
		const string fl = storage_rocksdb::serialize_continuation(f, true);
		cppcut_assert_equal(string("v1 p0-a1-9 E1 E2 500 mid-a inc-a mid-a inc-s 42 1 3 12 completed follower inc-f"), fl);
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(fl, back, true));
		cppcut_assert_equal(false, back.v2);
		cppcut_assert_equal(string("inc-f"), back.follower_incarnation);
	}

	void test_a_v2_record_round_trips_and_keeps_the_v1_words_in_place()
	{
		const rec_t r = v2_record();
		const string line = storage_rocksdb::serialize_continuation(r);
		const string v1words = "v1 p0-a1-9 E1 E2 500 mid-a inc-a mid-a inc-s 42 1 3 12 completed";
		cppcut_assert_equal(v1words, line.substr(0, v1words.size()));
		rec_t back;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(line, back));
		cppcut_assert_equal(true, back.v2);
		cppcut_assert_equal(static_cast<uint64_t>(7), back.partition);
		cppcut_assert_equal(static_cast<uint64_t>(5), back.gen);
		cppcut_assert_equal(string("uuid-a:2"), back.left_copy_id);
		cppcut_assert_equal(string("uuid-s:5"), back.copy_id);
		cppcut_assert_equal(r.committed_at_ms, back.committed_at_ms);
		cppcut_assert_equal(r.d2, back.d2);
		cppcut_assert_equal(line, storage_rocksdb::serialize_continuation(back));
		// the v1 reading of the same line (what an external follower takes from it)
		istringstream in(line);
		vector<string> w;
		string x;
		while (in >> x) w.push_back(x);
		cppcut_assert_equal(static_cast<size_t>(14 + 8), w.size());
		cppcut_assert_equal(string("completed"), w[13]);
		cppcut_assert_equal(string("v2"), w[14]);
	}

	void test_a_malformed_v2_tail_is_refused()
	{
		const string good = storage_rocksdb::serialize_continuation(v2_record());
		rec_t r;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(good, r));
		// a tail cut short, an unknown tag, a bad digest, extra words
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(good.substr(0, good.size() - 5), r));
		string t = good;
		t.replace(t.find(" v2 "), 4, " v3 ");
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(t, r));
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(good + " x", r));
		string up = good;
		up[up.size() - 1] = 'Z';
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(up, r));
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(good.substr(0, good.find(" v2 ")) + " v2", r));
	}

	void test_d2_covers_every_item_of_the_record()
	{
		const rec_t base = v2_record();
		string why;
		cppcut_assert_equal(true, storage_rocksdb::continuation_v2_consistent(base, why));
		// every item changed on its own while d2 stays: the record contradicts itself
		vector<rec_t> v;
		{ rec_t r = base; r.hid += "x"; v.push_back(r); }
		{ rec_t r = base; r.from_epoch += "x"; v.push_back(r); }
		{ rec_t r = base; r.to_epoch += "x"; v.push_back(r); }
		{ rec_t r = base; r.seq++; v.push_back(r); }
		{ rec_t r = base; r.left_master_id += "x"; v.push_back(r); }
		{ rec_t r = base; r.left_incarnation += "x"; v.push_back(r); }
		{ rec_t r = base; r.master_id += "x"; v.push_back(r); }
		{ rec_t r = base; r.incarnation += "x"; v.push_back(r); }
		{ rec_t r = base; r.old_last_lsn++; v.push_back(r); }
		{ rec_t r = base; r.caught_up = false; v.push_back(r); }
		{ rec_t r = base; r.leader_epoch++; v.push_back(r); }
		{ rec_t r = base; r.map_version++; v.push_back(r); }
		{ rec_t r = base; r.partition++; v.push_back(r); }
		{ rec_t r = base; r.gen++; v.push_back(r); }
		{ rec_t r = base; r.left_copy_id += "x"; v.push_back(r); }
		{ rec_t r = base; r.copy_id += "x"; v.push_back(r); }
		{ rec_t r = base; r.committed_at_ms++; v.push_back(r); }
		{ rec_t r = base; r.prev_digest = string(64, 'b'); v.push_back(r); }
		for (size_t i = 0; i < v.size(); i++) {
			cppcut_assert_equal(false, storage_rocksdb::continuation_v2_consistent(v[i], why));
			cppcut_assert_equal(string("d2_mismatch"), why);
		}
		rec_t v1 = v1_record();
		cppcut_assert_equal(false, storage_rocksdb::continuation_v2_consistent(v1, why));
		cppcut_assert_equal(string("record_v1"), why);
	}

	void test_an_external_standby_reads_a_v2_record_as_the_v1_record_it_contains()
	{
		vector<string> lines;
		lines.push_back("EPOCH E2 600 inc-s mid-a");
		lines.push_back("CONTINUATION " + storage_rocksdb::serialize_continuation(v1_record()));
		lines.push_back("NEXT 501");
		ws::probe_reply a;
		cppcut_assert_equal(true, ws::parse_probe_reply(lines, a));
		lines[1] = "CONTINUATION " + storage_rocksdb::serialize_continuation(v2_record());
		ws::probe_reply b;
		cppcut_assert_equal(true, ws::parse_probe_reply(lines, b));
		cppcut_assert_equal(true, b.has_record);
		cppcut_assert_equal(a.hid, b.hid);
		cppcut_assert_equal(a.seq, b.seq);
		cppcut_assert_equal(a.old_last_lsn, b.old_last_lsn);
		cppcut_assert_equal(a.rec_master_id, b.rec_master_id);
		cppcut_assert_equal(a.map_version, b.map_version);
		// a tail that is neither absent nor the v2 form is refused
		lines[1] = "CONTINUATION " + storage_rocksdb::serialize_continuation(v1_record()) + " v9 1 2 3 4 5 6 7";
		ws::probe_reply c;
		cppcut_assert_equal(false, ws::parse_probe_reply(lines, c));
	}

	// ---- the pending record: the mark is all or nothing, unmarked is unchanged -----------------------------

	void test_the_pending_record_carries_the_mark_only_when_marked()
	{
		storage_rocksdb::pending_history p;
		p.role = "successor";
		p.hid = "w-1";
		p.partition = 0;
		p.successor = "me:12121";
		p.from_epoch = "E1";
		p.to_epoch = "E2";
		p.seq = 10;
		p.master_id = "m";
		p.deadline_ms = 1000;
		p.incarnation = "inc";
		p.has_continuation = true;
		p.old_last_lsn = 9;
		p.left_master_id = "lm";
		p.left_incarnation = "li";
		p.leader_epoch = 7;
		p.caught_up_at_prepare = true;
		p.phase = "sealed";
		p.gen = 5;
		const string unmarked = storage_rocksdb::serialize_pending(p);
		cppcut_assert_equal(string("v2 sealed 5 successor w-1 0 me:12121 E1 E2 10 m 1000 inc 0 9 lm li 7 1"), unmarked);
		storage_rocksdb::pending_history back;
		cppcut_assert_equal(true, storage_rocksdb::parse_pending(unmarked, back));
		cppcut_assert_equal(string(""), back.left_copy_id);
		p.left_copy_id = "uuid-a:2";
		p.d01_map_version = 12;
		p.d01 = string(64, 'c');
		p.succ_copy_id = "uuid-s:5";
		const string marked = storage_rocksdb::serialize_pending(p);
		cppcut_assert_equal(unmarked + " uuid-a:2 12 " + string(64, 'c') + " uuid-s:5", marked);
		cppcut_assert_equal(true, storage_rocksdb::parse_pending(marked, back));
		cppcut_assert_equal(string("uuid-a:2"), back.left_copy_id);
		cppcut_assert_equal(static_cast<uint64_t>(12), back.d01_map_version);
		cppcut_assert_equal(string("uuid-s:5"), back.succ_copy_id);
		// a partial mark is not a record
		cppcut_assert_equal(false, storage_rocksdb::parse_pending(unmarked + " uuid-a:2", back));
		cppcut_assert_equal(false, storage_rocksdb::parse_pending(unmarked + " uuid-a:2 12 " + string(64, 'c'), back));
		cppcut_assert_equal(false, storage_rocksdb::parse_pending(unmarked + " uuid-a:2 0 " + string(64, 'c') + " uuid-s:5", back));
		cppcut_assert_equal(false, storage_rocksdb::parse_pending(unmarked + " uuid-a:2 12 short uuid-s:5", back));
		cppcut_assert_equal(false, storage_rocksdb::parse_pending(marked + " x", back));
	}

	// ---- a window on a real successor -----------------------------------------------------------------------

	struct fixture {
		storage_rocksdb* s;
		string e0, inc, mid, copy;
		uint64_t L;
		uint64_t gen;
		fixture(): s(NULL), L(20), gen(5) {}
	};

	void open_fixture(fixture& f) {
		f.s = make_db(dir_s);
		for (int i = 0; i < 30; i++) {
			cppcut_assert_equal(0, left_test::set_string(f.s, "k" + string(1, 'a' + (i % 26)) + string(1, 'a' + (i / 26)), "v"));
		}
		// a replica of the old master: the cursor is the old master's sequence space
		cppcut_assert_equal(0, f.s->set_repl_last_lsn(f.L));
		f.e0 = f.s->get_source_epoch();
		f.inc = f.s->get_incarnation();
		f.mid = f.s->get_master_id();
		f.copy = f.s->get_copy_id();
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(0, f.s->history_fence_install(f.gen, snap, res));
	}

	storage_rocksdb::open_args successor_open(const fixture& f, const char* hid) {
		storage_rocksdb::open_args o;
		o.hid = hid;
		o.gen = f.gen;
		o.role = "successor";
		o.partition = 0;
		o.successor = "me:12121";
		o.deadline_ms = wal_pin::now_ms() + 60000;
		o.left_master_id = f.mid;
		o.left_incarnation = "OLDINC";
		o.leader_epoch = 7;
		return o;
	}

	ld::d01_input d01_items(const fixture& f, const char* hid, uint64_t map_version, const string& left_copy) {
		ld::d01_input d;
		d.hid = hid;
		d.partition = 0;
		d.gen = f.gen;
		d.leader_epoch = 7;
		d.map_version = map_version;
		d.from_epoch = f.e0;
		d.last_lsn = f.L;
		d.left_copy_id = left_copy;
		d.left_master_id = f.mid;
		d.left_incarnation = "OLDINC";
		d.succ_master_id = f.mid;
		d.succ_incarnation = f.inc;
		d.succ_copy_id = f.copy;
		return d;
	}

	storage_rocksdb::seal_args marked_seal(const fixture& f, const char* hid, const string& left_copy, uint64_t map_version) {
		storage_rocksdb::seal_args a;
		a.hid = hid;
		a.gen = f.gen;
		a.last_lsn = f.L;
		a.left_master_id = f.mid;
		a.left_incarnation = "OLDINC";
		a.wait_ms = 2000;
		a.commit_deadline_ms = wal_pin::now_ms() + 60000;
		a.has_seq = false;
		a.left_copy_id = left_copy;
		a.d01_map_version = map_version;
		a.d01 = ld::to_hex(ld::d01(d01_items(f, hid, map_version, left_copy)));
		return a;
	}

	storage_rocksdb::record_binding binding_of(const fixture& f, const char* hid, uint64_t map_version, const string& left_copy) {
		storage_rocksdb::record_binding b;
		b.hid = hid;
		b.partition = 0;
		b.gen = f.gen;
		b.leader_epoch = 7;
		b.map_version = map_version;
		b.from_epoch = f.e0;
		b.last_lsn = f.L;
		b.left_copy_id = left_copy;
		b.left_master_id = f.mid;
		b.left_incarnation = "OLDINC";
		b.succ_master_id = f.mid;
		b.succ_incarnation = f.inc;
		b.succ_copy_id = f.copy;
		return b;
	}

	void test_a_marked_window_seals_commits_and_writes_a_v2_record_the_allowed_table_accepts()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-ok"), out, res));
		cppcut_assert_equal(0, f.s->history_seal(marked_seal(f, "w-ok", "uuid-left:3", 12), out, res));
		cppcut_assert_equal(string("sealed"), res);
		cppcut_assert_equal(string("uuid-left:3"), out.left_copy_id);
		cppcut_assert_equal(f.copy, out.succ_copy_id);
		// the same seal again is idempotent
		cppcut_assert_equal(0, f.s->history_seal(marked_seal(f, "w-ok", "uuid-left:3", 12), out, res));
		cppcut_assert_equal(string("already"), res);
		cppcut_assert_equal(0, f.s->history_arm_g("w-ok", f.gen, 13, res));
		cppcut_assert_equal(1, f.s->history_on_promotion(0, "me:12121", 13));
		// the REAL commit's record: v2, the v1 words as the commit wrote them, the allowed table accepts it
		rec_t rec;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(f.s->get_continuation_record(), rec));
		cppcut_assert_equal(true, rec.v2);
		cppcut_assert_equal(f.mid, rec.master_id);			// master_id' == left_master_id
		cppcut_assert_equal(f.inc, rec.incarnation);			// incarnation unchanged
		cppcut_assert_equal(f.copy, rec.copy_id);				// copy_id unchanged
		cppcut_assert_equal(f.copy, f.s->get_copy_id());
		cppcut_assert_equal(string("uuid-left:3"), rec.left_copy_id);
		cppcut_assert_equal(static_cast<uint64_t>(13), rec.map_version);
		cppcut_assert_equal(true, rec.caught_up);
		cppcut_assert_equal(string(""), storage_rocksdb::check_record_binding(rec, binding_of(f, "w-ok", 12, "uuid-left:3")));
		string why;
		cppcut_assert_equal(true, storage_rocksdb::continuation_v2_consistent(rec, why));
		// the old master's owner and the replicas' pin were taken together at the commit, before the batch
		const storage_rocksdb::wal_pin_status w = f.s->get_wal_pin_status();
		cppcut_assert_equal(string("active"), w.state);
		cppcut_assert_equal(true, w.left_present);
		cppcut_assert_equal(string("uuid-left:3"), w.left_copy_id);
		cppcut_assert_equal(rec.seq, w.left_seq);
		cppcut_assert_equal(left_limits::shipped().left_pin_hard_cap_ms, w.left_cap_ms - w.left_created_ms);
		string r2;
		f.s->wal_pin_release("w-ok", r2);
		f.s->wal_pin_release_left("w-ok", "uuid-left:3", r2);
		drop(f.s, dir_s);
	}

	void test_the_allowed_table_refuses_each_change_to_a_bound_item()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-tbl"), out, res));
		cppcut_assert_equal(0, f.s->history_seal(marked_seal(f, "w-tbl", "uuid-left:3", 12), out, res));
		cppcut_assert_equal(0, f.s->history_arm_g("w-tbl", f.gen, 13, res));
		cppcut_assert_equal(1, f.s->history_on_promotion(0, "me:12121", 13));
		rec_t rec;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(f.s->get_continuation_record(), rec));
		const storage_rocksdb::record_binding ok = binding_of(f, "w-tbl", 12, "uuid-left:3");
		cppcut_assert_equal(string(""), storage_rocksdb::check_record_binding(rec, ok));
		// the party's raw item differs from the record's copy, one at a time
		{ storage_rocksdb::record_binding b = ok; b.hid = "x"; cppcut_assert_equal(string("h2_field_mismatch:hid"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.partition = 9; cppcut_assert_equal(string("h2_field_mismatch:partition"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.gen++; cppcut_assert_equal(string("h2_field_mismatch:gen"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.leader_epoch++; cppcut_assert_equal(string("h2_field_mismatch:leader_epoch"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.from_epoch += "x"; cppcut_assert_equal(string("h2_field_mismatch:E"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.last_lsn++; cppcut_assert_equal(string("h2_field_mismatch:L"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.left_copy_id = "uuid-other:1"; cppcut_assert_equal(string("h2_field_mismatch:left_copy_id"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.left_master_id += "x"; cppcut_assert_equal(string("h2_field_mismatch:left_master_id"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.left_incarnation += "x"; cppcut_assert_equal(string("h2_field_mismatch:left_incarnation"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.succ_master_id += "x"; cppcut_assert_equal(string("h2_field_mismatch:master_id"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.succ_incarnation += "x"; cppcut_assert_equal(string("h2_field_mismatch:incarnation"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.succ_copy_id += "x"; cppcut_assert_equal(string("h2_field_mismatch:copy_id"), storage_rocksdb::check_record_binding(rec, b)); }
		// a map version the record is below, a time outside the window
		{ storage_rocksdb::record_binding b = ok; b.map_version = 14; cppcut_assert_equal(string("h2_field_mismatch:prev_digest"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.h0_time_ms = rec.committed_at_ms + 1; cppcut_assert_equal(string("h2_field_mismatch:committed_at_ms"), storage_rocksdb::check_record_binding(rec, b)); }
		{ storage_rocksdb::record_binding b = ok; b.now_ms = rec.committed_at_ms - 100000; b.clock_skew_ms = 1000; cppcut_assert_equal(string("h2_field_mismatch:committed_at_ms"), storage_rocksdb::check_record_binding(rec, b)); }
		// the record changed after the fact: d2 no longer covers it
		{ rec_t r = rec; r.seq++; cppcut_assert_equal(string("h2_field_mismatch:d2"), storage_rocksdb::check_record_binding(r, ok)); }
		// a record that regenerated master_id (the cursor > own sequence branch) is not allowed, even self-consistent
		{
			rec_t r = rec;
			r.master_id = "regenerated";
			r.d2 = storage_rocksdb::continuation_d2_hex(r);
			cppcut_assert_equal(string("h2_field_mismatch:master_id"), storage_rocksdb::check_record_binding(r, ok));
		}
		// an incarnation or a copy_id generation that moved (a successor replaced in the window), self-consistent
		{
			rec_t r = rec;
			r.incarnation += "x";
			r.d2 = storage_rocksdb::continuation_d2_hex(r);
			cppcut_assert_equal(string("h2_field_mismatch:incarnation"), storage_rocksdb::check_record_binding(r, ok));
			r = rec;
			r.copy_id = f.copy.substr(0, f.copy.find(':')) + ":99";
			r.d2 = storage_rocksdb::continuation_d2_hex(r);
			cppcut_assert_equal(string("h2_field_mismatch:copy_id"), storage_rocksdb::check_record_binding(r, ok));
		}
		// E' == E, S == 0, not caught up
		{ rec_t r = rec; r.to_epoch = r.from_epoch; r.d2 = storage_rocksdb::continuation_d2_hex(r); cppcut_assert_equal(string("h2_field_mismatch:E_prime"), storage_rocksdb::check_record_binding(r, ok)); }
		{ rec_t r = rec; r.seq = 0; r.d2 = storage_rocksdb::continuation_d2_hex(r); cppcut_assert_equal(string("h2_field_mismatch:S"), storage_rocksdb::check_record_binding(r, ok)); }
		{ rec_t r = rec; r.caught_up = false; r.d2 = storage_rocksdb::continuation_d2_hex(r); cppcut_assert_equal(string("h2_field_mismatch:caught_up"), storage_rocksdb::check_record_binding(r, ok)); }
		// a v1 record is not a v2 record
		{ rec_t r = v1_record(); cppcut_assert_equal(string("record_v1"), storage_rocksdb::check_record_binding(r, ok)); }
		string r2;
		f.s->wal_pin_release("w-tbl", r2);
		f.s->wal_pin_release_left("w-tbl", "uuid-left:3", r2);
		drop(f.s, dir_s);
	}

	void test_the_seal_recomputes_d01_and_refuses_any_difference()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-d01"), out, res));
		// each raw item the successor holds or is given, changed on its own while the operator's d01 stays
		const storage_rocksdb::seal_args good = marked_seal(f, "w-d01", "uuid-left:3", 12);
		storage_rocksdb::seal_args a;
		a = good; a.left_copy_id = "uuid-left:4";
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:d01_mismatch"), res);
		a = good; a.d01_map_version = 13;
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:d01_mismatch"), res);
		a = good; a.left_incarnation = "OTHER";
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));		// the successor's own identity checks also see it
		a = good; a.d01 = string(64, '0');
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:d01_mismatch"), res);
		// a digest of different items entirely (the operator's d01 built with another successor copy id)
		ld::d01_input other = d01_items(f, "w-d01", 12, "uuid-left:3");
		other.succ_copy_id = "uuid-elsewhere:1";
		a = good; a.d01 = ld::to_hex(ld::d01(other));
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:d01_mismatch"), res);
		// malformed marks are bad arguments
		a = good; a.d01 = "abc";
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:bad_args"), res);
		a = good; a.d01_map_version = 0;
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:bad_args"), res);
		a = good; a.left_copy_id.clear();		// a d01 without the copy id
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:bad_args"), res);
		a = good; a.left_copy_id = f.copy;		// the old master's copy cannot be the successor's own
		a.d01 = ld::to_hex(ld::d01(d01_items(f, "w-d01", 12, f.copy)));
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:left_copy_is_own"), res);
		// nothing was sealed by any of them
		storage_rocksdb::pending_history p;
		cppcut_assert_equal(true, f.s->get_pending_history(p));
		cppcut_assert_equal(string("open"), p.phase);
		cppcut_assert_equal(0, f.s->history_seal(good, out, res));
		cppcut_assert_equal(string("sealed"), res);
		// a different mark on an already sealed record is a different tuple
		a = good; a.left_copy_id = "uuid-left:9";
		a.d01 = ld::to_hex(ld::d01(d01_items(f, "w-d01", 12, "uuid-left:9")));
		cppcut_assert_equal(-1, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("refused:different_tuple"), res);
		f.s->history_discard_g("w-d01", f.gen, "test", res);
		drop(f.s, dir_s);
	}

	void test_an_unmarked_window_is_exactly_what_it_was()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-plain"), out, res));
		storage_rocksdb::seal_args a = marked_seal(f, "w-plain", "", 0);
		a.d01.clear();
		cppcut_assert_equal(0, f.s->history_seal(a, out, res));
		cppcut_assert_equal(string("sealed"), res);
		cppcut_assert_equal(string(""), out.left_copy_id);
		cppcut_assert_equal(0, f.s->history_arm_g("w-plain", f.gen, 13, res));
		cppcut_assert_equal(1, f.s->history_on_promotion(0, "me:12121", 13));
		rec_t rec;
		cppcut_assert_equal(true, storage_rocksdb::parse_continuation(f.s->get_continuation_record(), rec));
		cppcut_assert_equal(false, rec.v2);
		// 14 words, as stage 0 pinned
		istringstream in(f.s->get_continuation_record());
		int words = 0;
		string w;
		while (in >> w) words++;
		cppcut_assert_equal(14, words);
		// only the replicas' pin: a v1 marker, no old master owner
		const storage_rocksdb::wal_pin_status ws = f.s->get_wal_pin_status();
		cppcut_assert_equal(string("active"), ws.state);
		cppcut_assert_equal(false, ws.left_present);
		string content;
		copy_fs::read_small_file_status(string(dir_s) + "/WAL_PIN", content, NULL);
		cppcut_assert_equal(0, content.compare(0, 3, "v1 "));
		// an unmarked seal with half a mark is refused
		string r2;
		f.s->wal_pin_release("w-plain", r2);
		drop(f.s, dir_s);
	}

	void test_a_commit_whose_pin_cannot_hold_both_owners_commits_nothing()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		// another window's old master owner is still held: this window's cannot be taken, so the commit refuses
		cppcut_assert_equal(0, f.s->wal_pin_set("w-prev", 5, wal_pin::now_ms() + 60000, res, "uuid-prev:1"));
		cppcut_assert_equal(0, f.s->wal_pin_release("w-prev", res));
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-next"), out, res));
		cppcut_assert_equal(0, f.s->history_seal(marked_seal(f, "w-next", "uuid-left:3", 12), out, res));
		cppcut_assert_equal(0, f.s->history_arm_g("w-next", f.gen, 13, res));
		const string epoch_before = f.s->get_source_epoch();
		// the commit cannot take its owner: it fails as a commit does (the promotion goes on as usual, the
		// record is discarded) and nothing is committed
		cppcut_assert_equal(-1, f.s->history_on_promotion(0, "me:12121", 13));
		cppcut_assert_equal(epoch_before, f.s->get_source_epoch());
		storage_rocksdb::pending_history p;
		cppcut_assert_equal(false, f.s->get_pending_history(p));
		rec_t rec;
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(f.s->get_continuation_record(), rec));
		// the other window's owner is untouched and is still the only one
		cppcut_assert_equal(string("uuid-prev:1"), f.s->get_wal_pin_status().left_copy_id);
		cppcut_assert_equal(string("none"), f.s->get_wal_pin_status().state);
		f.s->wal_pin_release_left("w-prev", "uuid-prev:1", res);
		drop(f.s, dir_s);
	}

	void test_the_successor_copy_id_that_changed_after_the_seal_refuses_the_commit()
	{
		fixture f;
		open_fixture(f);
		string res;
		storage_rocksdb::pending_history out;
		cppcut_assert_equal(0, f.s->history_open(successor_open(f, "w-cp"), out, res));
		cppcut_assert_equal(0, f.s->history_seal(marked_seal(f, "w-cp", "uuid-left:3", 12), out, res));
		cppcut_assert_equal(0, f.s->history_arm_g("w-cp", f.gen, 13, res));
		// the copy's generation moves between the seal and the commit (d01 carries the copy id)
		cppcut_assert_equal(0, f.s->bump_copy_generation("test"));
		const string epoch_before = f.s->get_source_epoch();
		cppcut_assert_equal(-1, f.s->history_on_promotion(0, "me:12121", 13));
		cppcut_assert_equal(epoch_before, f.s->get_source_epoch());
		storage_rocksdb::pending_history p;
		cppcut_assert_equal(false, f.s->get_pending_history(p));
		rec_t rec;
		cppcut_assert_equal(false, storage_rocksdb::parse_continuation(f.s->get_continuation_record(), rec));
		// the pins taken for the failed commit went again, both owners together
		cppcut_assert_equal(false, f.s->get_wal_pin_status().left_present);
		cppcut_assert_equal(string("none"), f.s->get_wal_pin_status().state);
		drop(f.s, dir_s);
	}
}

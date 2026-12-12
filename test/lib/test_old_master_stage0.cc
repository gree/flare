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
 *  test_old_master_stage0.cc
 *
 *  Old master continuation, stage 0 (docs/old-master-continuation-stage0.md). These tests PIN FACTS about
 *  today's flared that the design (docs/design-old-master-continuation.md) rests on; none of them
 *  tests a new behaviour. When one fails the design's premise has changed and the design is re-read:
 *
 *    V1/V13  what a start / a clean stop writes, and what does NOT move `latest_sequence_number`
 *    V4      reads that write (lazy expiry on a master)
 *    V5      what a master's own writes leave behind (no replication metadata)
 *    V6      every path that replaces the content of a copy rotates its copy_id (and the audited call sites)
 *    V12     what history_commit writes: master_id, incarnation, copy_id, the continuation record's shape
 */
#include <cppcutter.h>

#include <app.h>
#include <storage_rocksdb.h>
#include <left_copy_tail.h>
#include <copy_switch_fs.h>
#include <wal_pin.h>
#include <rocksdb/write_batch.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <dirent.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <regex>
#include <set>
#include <sstream>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace lt = gree::flare::left_tail;

namespace test_old_master_stage0
{
	typedef vector<pair<uint64_t, rocksdb::WriteBatch> > batches_t;

	const char dir_a[] = "tmp_stage0_a";
	const char dir_b[] = "tmp_stage0_b";

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
		cut_remove_path(dir_a, NULL);
		cut_remove_path(dir_b, NULL);
	}

	void teardown()
	{
		cut_remove_path(dir_a, NULL);
		cut_remove_path(dir_b, NULL);
	}

	storage_rocksdb* make_db(const char* dir, bool count_scan_fails = false) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		if (count_scan_fails) {
			s->set_count_scan_fail_for_test(true);
		}
		s->open();
		return s;
	}

	void close_db(storage_rocksdb*& s) {
		if (s != NULL) {
			s->close();
			delete s;
			s = NULL;
		}
	}

	int put_user(storage_rocksdb* s, const string& key, const string& value, time_t expire = 0) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = expire;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	int remove_user(storage_rocksdb* s, const string& key) {
		storage::entry e;
		e.key = key;
		e.version = 0;
		storage::result r;
		return s->remove(e, r, storage::behavior_skip_version);
	}

	string get_user(storage_rocksdb* s, const string& key) {
		storage::entry e;
		e.key = key;
		storage::result r;
		if (s->get(e, r) < 0 || r != storage::result_none) {
			return "(none)";
		}
		return string(reinterpret_cast<const char*>(e.data.get()), e.size);
	}

	string read_file_s(const string& path) {
		string out;
		FILE* f = fopen(path.c_str(), "r");
		if (!f) return "";
		char buf[256];
		size_t n;
		while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
		fclose(f);
		while (!out.empty() && out[out.size() - 1] == '\n') out.erase(out.size() - 1);
		return out;
	}

	lt::report judge_db(storage_rocksdb* s, uint64_t L) {
		batches_t b;
		cut_assert_equal_int(0, s->get_updates_since(L, b, 0, 0, NULL, L));
		return lt::judge_tail(L, s->get_latest_sequence_number(), b, &storage_rocksdb::is_reserved_key);
	}

	string uuid_of(const string& copy_id) {
		const string::size_type c = copy_id.rfind(':');
		return c == string::npos ? copy_id : copy_id.substr(0, c);
	}

	int copy_dir_flat(const string& src, const string& dst) {
		DIR* d = opendir(src.c_str());
		if (d == NULL) return -1;
		struct dirent* ent;
		int r = 0;
		while ((ent = readdir(d)) != NULL) {
			string n = ent->d_name;
			if (n == "." || n == "..") continue;
			struct stat st;
			string from = src + "/" + n;
			if (stat(from.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) continue;
			FILE* in = fopen(from.c_str(), "rb");
			FILE* out = fopen((dst + "/" + n).c_str(), "wb");
			if (in == NULL || out == NULL) { if (in) fclose(in); if (out) fclose(out); r = -1; break; }
			char buf[65536];
			size_t got;
			while ((got = fread(buf, 1, sizeof(buf), in)) > 0) {
				if (fwrite(buf, 1, got, out) != got) { r = -1; break; }
			}
			fclose(in); fclose(out);
			if (r != 0) break;
		}
		closedir(d);
		return r;
	}

	// ---- V1: what a start and a clean stop write ---------------------------------------------

	// Starting an existing copy writes nothing: three restarts, the same latest_sequence_number.
	void test_v1_start_of_an_existing_copy_writes_nothing()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		cut_assert_equal_int(0, put_user(s, "k2", "v"));
		s->set_count_record_on_close_for_test(false);
		const uint64_t L = s->get_latest_sequence_number();
		close_db(s);
		for (int i = 0; i < 3; i++) {
			s = make_db(dir_a);
			cppcut_assert_equal(L, s->get_latest_sequence_number());
			s->set_count_record_on_close_for_test(false);
			close_db(s);
		}
	}

	// A clean stop is ONE write of ONE reserved key: the clean-shutdown count record. Exact count: a Put.
	void test_v1_clean_stop_writes_exactly_one_reserved_record()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		cut_assert_equal_int(0, put_user(s, "k2", "v"));
		const uint64_t L = s->get_latest_sequence_number();
		close_db(s);					// the record is on by default

		s = make_db(dir_a);
		cppcut_assert_equal(L + 1, s->get_latest_sequence_number());
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_only_reserved, r.v);
		cut_assert_equal_int(1, static_cast<int>(r.batches));
		cut_assert_equal_int(1, static_cast<int>(r.reserved_ops));
		// the record names the sequence it was written at and the copy it describes
		cut_assert_true(storage_rocksdb::is_reserved_key(storage_rocksdb::kCountRecordKey));
		// and the next open takes its count from it: the stop moved latest by one, and nothing else did
		s->set_count_record_on_close_for_test(false);
		const uint64_t L2 = s->get_latest_sequence_number();
		close_db(s);
		s = make_db(dir_a);
		cppcut_assert_equal(L2, s->get_latest_sequence_number());
		cut_assert_equal_int(2, static_cast<int>(s->count()));
		close_db(s);
	}

	// A count that is not known exact is DELETED at close: still one write, still one reserved key.
	void test_v1_clean_stop_with_an_unknown_count_writes_a_delete_of_the_record()
	{
		storage_rocksdb* s = make_db(dir_a, true);	// the open-time key scan fails: count not exact
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t L = s->get_latest_sequence_number();
		close_db(s);
		s = make_db(dir_a);
		cppcut_assert_equal(L + 1, s->get_latest_sequence_number());
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_only_reserved, r.v);
		cut_assert_equal_int(1, static_cast<int>(r.reserved_ops));
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ... and with the record off (the seam a write-suppressed stop would use) latest stays at L.
	void test_v1_clean_stop_without_the_record_leaves_latest_at_L()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t L = s->get_latest_sequence_number();
		s->set_count_record_on_close_for_test(false);
		close_db(s);
		s = make_db(dir_a);
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		cut_assert_equal_int(lt::tail_empty, judge_db(s, L).v);
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ---- V13(4): what does not advance the sequence -------------------------------------------

	void test_v13_flush_compaction_checkpoint_and_wal_sync_do_not_move_latest()
	{
		storage_rocksdb* s = make_db(dir_a);
		for (int i = 0; i < 20; i++) {
			cut_assert_equal_int(0, put_user(s, "k" + string(1, 'a' + i), string(5000, 'x')));	// blob-sized values too
		}
		const uint64_t L = s->get_latest_sequence_number();
		cut_assert_equal_int(0, s->flush_for_test());
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		cut_assert_equal_int(0, s->compact_for_test());
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		cut_assert_equal_int(0, s->sync_wal_now());
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		cut_assert_equal_int(0, s->disable_file_deletions());
		cut_assert_equal_int(0, s->enable_file_deletions());
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		cut_assert_equal_int(0, s->verify_integrity());
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		// a fenced old master can be asked for a snapshot: serving one writes nothing to its DB
		string cp;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, cp_seq));
		cppcut_assert_equal(L, cp_seq);
		cut_assert_equal_int(0, s->remove_snapshot_checkpoint(cp));
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		// reads, counting and stats do not either
		cut_assert_equal_string(string(5000, 'x').c_str(), get_user(s, "ka").c_str());
		(void)s->count();
		(void)s->get_repl_last_lsn();
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		// and the reopen after all of it (recovery of the WAL, no clean-stop record)
		s->set_count_record_on_close_for_test(false);
		close_db(s);
		s = make_db(dir_a);
		cppcut_assert_equal(L, s->get_latest_sequence_number());
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ---- V4 / V1: a READ that writes ----------------------------------------------------------

	// get() of an expired key deletes it when the storage is flagged as a master's (cluster.cc sets the
	// flag in _shift_node_role for role == master; a down placeholder keeps the role, so the flag stays).
	void test_v4_lazy_expiry_read_on_a_master_moves_latest_but_not_on_a_replica()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "old", "v", 1));	// expired since 1970
		const uint64_t L = s->get_latest_sequence_number();
		cut_assert_false(s->get_lazy_expiry_delete());
		cut_assert_equal_string("(none)", get_user(s, "old").c_str());
		cppcut_assert_equal(L, s->get_latest_sequence_number());		// a replica only hides it
		s->set_lazy_expiry_delete(true);
		cut_assert_equal_string("(none)", get_user(s, "old").c_str());
		cppcut_assert_equal(L + 1, s->get_latest_sequence_number());	// a master deletes it: a user-key write
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_string("old", r.first_user_key.c_str());
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ---- V5: what a master's own writes leave behind ------------------------------------------

	// A master's set / remove write the default family only: no per-key label row, no tombstone row.
	// A replica's apply writes a label row (and a tombstone for a delete) in the metadata family.
	void test_v5_a_masters_own_writes_leave_no_replication_metadata()
	{
		storage_rocksdb* s = make_db(dir_a);
		const uint64_t L0 = s->get_latest_sequence_number();
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		cut_assert_equal_int(0, put_user(s, "k2", "v"));
		cut_assert_equal_int(0, remove_user(s, "k2"));
		lt::report r = judge_db(s, L0);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_int(3, static_cast<int>(r.user_ops));
		cut_assert_equal_int(0, static_cast<int>(r.other_cf_ops));	// no label / tombstone rows
		uint64_t tombs = 99;
		string why;
		cut_assert_equal_int(0, s->count_repl_tombstones(tombs, why));
		cut_assert_equal_int(0, static_cast<int>(tombs));

		// the same two operations arriving as identified (replicated) changes: label rows ride along
		const uint64_t L1 = s->get_latest_sequence_number();
		storage::entry e;
		e.key = "r1";
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = 1;
		shared_byte data(new uint8_t[1]);
		data.get()[0] = 'v';
		e.data = data;
		cut_assert_equal_int(storage::identified_applied, s->apply_identified_change(s->get_source_epoch() + "/50", e, false));
		storage::entry d;
		d.key = "r1";
		d.version = 0;
		cut_assert_equal_int(storage::identified_applied, s->apply_identified_change(s->get_source_epoch() + "/51", d, true));
		lt::report q = judge_db(s, L1);
		cut_assert_equal_int(2, static_cast<int>(q.user_ops));
		cut_assert_equal_int(2, static_cast<int>(q.other_cf_ops));	// one label row per change
		cut_assert_equal_int(lt::tail_has_user_ops, q.v);
		cut_assert_equal_int(0, s->count_repl_tombstones(tombs, why));
		cut_assert_equal_int(1, static_cast<int>(tombs));			// the delete left a tombstone row
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// A key with NO label row (every key a master wrote itself) takes a later identified change of this
	// epoch whose label is above the applied position, and refuses one at or below it: the decision needs the
	// epoch and the cursor, not a row (design §2 / V5).
	void test_v5_an_absent_label_row_decides_by_epoch_and_cursor_only()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k1", "master-wrote-this"));
		cut_assert_equal_int(0, s->set_repl_last_lsn(100));
		storage::entry e;
		e.key = "k1";
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = 1;
		shared_byte data(new uint8_t[1]);
		data.get()[0] = 'n';
		e.data = data;
		const string epoch = s->get_source_epoch();
		cut_assert_equal_int(storage::identified_skipped, s->apply_identified_change(epoch + "/100", e, false));	// at the cursor
		cut_assert_equal_string("master-wrote-this", get_user(s, "k1").c_str());
		cut_assert_equal_int(storage::identified_applied, s->apply_identified_change(epoch + "/101", e, false));
		cut_assert_equal_string("n", get_user(s, "k1").c_str());
		// a tag of another epoch is not this copy's history
		cut_assert_equal_int(storage::identified_refused_history, s->apply_identified_change("0:other-epoch/500", e, false));
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ---- V12: what history_commit writes ------------------------------------------------------

	// The successor's commit changes the epoch (and reason) and nothing of the copy's identity; the master_id
	// is the successor's CURRENT one unless the cursor is ahead of its own sequence; the record has no copy_id,
	// no gen, no partition and no commit time.
	void test_v12_commit_keeps_incarnation_copy_id_and_master_id_in_the_normal_case()
	{
		storage_rocksdb* s = make_db(dir_a);
		for (int i = 0; i < 60; i++) {
			cut_assert_equal_int(0, put_user(s, "k" + string(1, 'a' + (i % 26)) + string(1, 'a' + (i / 26)), "v"));
		}
		// a replica of the old master: the cursor (the old master's sequence space) is below its own sequence
		cut_assert_equal_int(0, s->set_repl_last_lsn(42));
		const string e0 = s->get_source_epoch();
		const string inc0 = s->get_incarnation();
		const string copy0 = s->get_copy_id();
		const string mid0 = s->get_master_id();
		storage_rocksdb::continuation_input ci;
		ci.old_last_lsn = 42;
		ci.left_master_id = mid0;				// a replica has adopted its master's master_id
		ci.left_incarnation = "OLDINC";
		ci.leader_epoch = 3;
		storage_rocksdb::pending_history out;
		string res;
		const uint64_t dl = wal_pin::now_ms() + 60000;
		cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, out, res, &ci));
		cut_assert_equal_string(mid0.c_str(), out.master_id.c_str());		// master_id' == the old master's master_id
		cut_assert_equal_int(0, s->history_arm("p0-a1-9", 7, res));
		cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 7));

		cut_assert_true(s->get_source_epoch() != e0);						// the epoch moves
		cut_assert_equal_string("continued", s->get_source_epoch_reason().c_str());
		cut_assert_equal_string(inc0.c_str(), s->get_incarnation().c_str());	// NOT strictly greater: unchanged
		cut_assert_equal_string(copy0.c_str(), s->get_copy_id().c_str());		// no generation moves either
		cut_assert_equal_string(copy0.c_str(), read_file_s(string(dir_a) + "/flare.rocksdb/COPY_ID").c_str());
		cut_assert_equal_string(mid0.c_str(), s->get_master_id().c_str());		// master_id' == left_master_id

		storage_rocksdb::continuation_record rec;
		cut_assert_true(storage_rocksdb::parse_continuation(s->get_continuation_record(), rec));
		cut_assert_equal_string(mid0.c_str(), rec.left_master_id.c_str());
		cut_assert_equal_string(rec.left_master_id.c_str(), rec.master_id.c_str());
		cut_assert_equal_string(inc0.c_str(), rec.incarnation.c_str());
		cut_assert_true(rec.caught_up);
		// the shape of the stored record: 14 words, none of them a copy_id, gen, partition or time
		istringstream in(s->get_continuation_record());
		int words = 0;
		string w;
		while (in >> w) words++;
		cut_assert_equal_int(14, words);
		string res2;
		s->wal_pin_release("p0-a1-9", res2);
		close_db(s);
	}

	// The one case in which master_id' differs from the old master's: the cursor is above the copy's own sequence.
	void test_v12_master_id_is_new_only_when_the_cursor_is_above_the_own_sequence()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k", "v"));
		cut_assert_equal_int(0, s->set_repl_last_lsn(100000));
		const string mid0 = s->get_master_id();
		storage_rocksdb::continuation_input ci;
		ci.old_last_lsn = 100000;
		ci.left_master_id = mid0;
		ci.left_incarnation = "OLDINC";
		ci.leader_epoch = 3;
		storage_rocksdb::pending_history out;
		string res;
		cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", wal_pin::now_ms() + 60000, out, res, &ci));
		cut_assert_true(out.master_id != mid0);
		string res2;
		s->history_discard("p0-a1-9", "test", res2);
		close_db(s);
	}

	// ---- V6: every path that replaces the content of a copy rotates its copy_id ----------------

	string id_of(storage_rocksdb* s) { return s->get_copy_id(); }

	// Table of the paths reachable in a unit test. For each: the id differs afterwards, both records agree.
	void test_v6_content_replacing_paths_rotate_the_copy_id()
	{
		storage_rocksdb* s = make_db(dir_a);
		const string path_file = string(dir_a) + "/flare.rocksdb/COPY_ID";
		cut_assert_equal_int(0, put_user(s, "k", "v1"));
		string before = id_of(s);

		// 1. truncate / flush_all: the content is replaced in place: same uuid, next generation
		cut_assert_equal_int(0, s->truncate(0));
		string after = id_of(s);
		cut_assert_true(after != before);
		cut_assert_equal_string(uuid_of(before).c_str(), uuid_of(after).c_str());
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());

		// 2. hard_reset: a new, empty copy: a new uuid
		cut_assert_equal_int(0, put_user(s, "k", "v2"));
		before = id_of(s);
		cut_assert_equal_int(0, s->hard_reset());
		after = id_of(s);
		cut_assert_true(uuid_of(after) != uuid_of(before));
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());

		// 3. quarantine_reset: the copy moves aside, an empty one takes its place
		cut_assert_equal_int(0, put_user(s, "k", "v3"));
		before = id_of(s);
		string moved;
		cut_assert_equal_int(0, s->quarantine_reset(moved));
		after = id_of(s);
		cut_assert_true(uuid_of(after) != uuid_of(before));
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());
		cut_assert_equal_string(before.c_str(), read_file_s(moved + "/COPY_ID").c_str());	// the moved copy keeps its own id

		// 4. a verified staged copy is switched in (the rebuild path)
		before = id_of(s);
		storage_rocksdb* stg = s->open_staging("i1", false);
		cut_assert_not_null(stg);
		cut_assert_equal_int(0, put_user(stg, "k", "rebuilt"));
		cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
		const string staged_id = stg->get_copy_id();
		cut_assert_true(staged_id != before);
		cut_assert_equal_int(0, stg->seal());
		delete stg;
		cut_assert_equal_int(0, s->switch_to_staging("i1", staged_id));
		after = id_of(s);
		cut_assert_equal_string(staged_id.c_str(), after.c_str());
		cut_assert_true(after != before);
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());
		cut_assert_equal_string(before.c_str(), read_file_s(string(dir_a) + "/retained-i1/COPY_ID").c_str());

		// 5. a restored copy (RESTORED marker, no COPY_ID: a backup bootstrap / restore hook): a new identity at open
		before = id_of(s);
		close_db(s);
		unlink(path_file.c_str());
		FILE* f = fopen((string(dir_a) + "/flare.rocksdb/RESTORED").c_str(), "w");
		cut_assert_not_null(f);
		fclose(f);
		s = make_db(dir_a);
		after = id_of(s);
		cut_assert_true(after != before);
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());

		// 6. a snapshot swap (the in-place reseed from a source's checkpoint)
		storage_rocksdb* src = make_db(dir_b);
		cut_assert_equal_int(0, put_user(src, "from-source", "v"));
		string cp;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, src->create_snapshot_checkpoint(cp, cp_seq));
		string staging;
		cut_assert_equal_int(0, s->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_dir_flat(cp, staging));
		cut_assert_equal_int(0, src->remove_snapshot_checkpoint(cp));
		before = id_of(s);
		cut_assert_equal_int(0, s->swap_in_snapshot(staging, cp_seq));
		after = id_of(s);
		cut_assert_true(uuid_of(after) != uuid_of(before));
		cut_assert_true(after != id_of(src));						// not the source's identity either
		cut_assert_equal_string(after.c_str(), read_file_s(path_file).c_str());
		cut_assert_true(s->copy_identity_consistent());
		cut_assert_equal_string("v", get_user(s, "from-source").c_str());

		s->set_count_record_on_close_for_test(false);
		src->set_count_record_on_close_for_test(false);
		close_db(src);
		close_db(s);
	}

	// The paths that change the content and do NOT rotate, by design. Each is guarded by something else; the
	// design (§3.3, D8 / D12) must not assume that a changed copy has a new copy_id on THESE.
	void test_v6_paths_that_change_content_without_rotating_the_copy_id()
	{
		storage_rocksdb* s = make_db(dir_a);
		cut_assert_equal_int(0, put_user(s, "k", "v"));
		const string id0 = id_of(s);
		const string mid0 = s->get_master_id();

		// (a) WAL / forwarded apply: the same lineage continues (guarded by the cursor, epoch, master_id)
		storage::entry e;
		e.key = "w";
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = 1;
		shared_byte data(new uint8_t[1]);
		data.get()[0] = 'v';
		e.data = data;
		cut_assert_equal_int(storage::identified_applied, s->apply_identified_change(s->get_source_epoch() + "/10", e, false));
		rocksdb::WriteBatch b;
		b.Put("w2", "v");
		cut_assert_equal_int(0, s->apply_batch(b));
		cut_assert_equal_string(id0.c_str(), id_of(s).c_str());

		// (b) the MERGING full dump (handler_reconstruction, no truncate): op_dump stores key by key with
		// behavior_dump; the guard is copy.partial (is_copy_partial), then set_master_id(peer's)
		cut_assert_equal_int(0, s->mark_copy_partial("merging full dump"));
		storage::entry d;
		d.key = "dumped";
		d.flag = 0;
		d.expire = 0;
		d.version = 5;
		d.size = 1;
		shared_byte dd(new uint8_t[1]);
		dd.get()[0] = 'v';
		d.data = dd;
		storage::result r;
		cut_assert_equal_int(0, s->set(d, r, storage::behavior_dump));
		cut_assert_equal_int(0, s->set_master_id("peers-master-id"));
		cut_assert_equal_string(id0.c_str(), id_of(s).c_str());					// same copy_id, other content
		cut_assert_true(s->get_master_id() != mid0);							// what changed is the master_id
		cut_assert_true(s->is_copy_partial());
		cut_assert_equal_int(0, s->clear_copy_partial("test"));
		s->set_count_record_on_close_for_test(false);
		close_db(s);
	}

	// ---- V6: the audited call sites (a guard against a new path that forgets to rotate) --------

	bool read_source(string& out) {
		const char* base = getenv("BASE_DIR");		// test/ (run-tests.sh)
		vector<string> candidates;
		if (base != NULL) candidates.push_back(string(base) + "/../src/lib/storage_rocksdb.cc");
		candidates.push_back("../../src/lib/storage_rocksdb.cc");
		candidates.push_back("../src/lib/storage_rocksdb.cc");
		candidates.push_back("src/lib/storage_rocksdb.cc");
		for (size_t i = 0; i < candidates.size(); i++) {
			ifstream in(candidates[i].c_str());
			if (in) {
				stringstream ss;
				ss << in.rdbuf();
				out = ss.str();
				return true;
			}
		}
		return false;
	}

	// function name -> number of occurrences of `what` in its body (comments and the definition line skipped)
	map<string, int> count_in_functions(const string& src, const string& what) {
		map<string, int> out;
		istringstream in(src);
		string line;
		string fn;
		const regex def("^[A-Za-z_][^(]*storage_rocksdb::([A-Za-z_0-9]+)\\(.*");
		while (getline(in, line)) {
			smatch m;
			if (regex_match(line, m, def)) {
				fn = m[1];
				continue;
			}
			size_t first = line.find_first_not_of(" \t");
			if (first == string::npos) continue;
			if (line.compare(first, 2, "//") == 0 || line[first] == '*' || line.compare(first, 2, "/*") == 0) continue;
			size_t at = 0;
			while ((at = line.find(what, at)) != string::npos) {
				out[fn]++;
				at += what.size();
			}
		}
		return out;
	}

	string show(const map<string, int>& m) {
		ostringstream o;
		for (map<string, int>::const_iterator it = m.begin(); it != m.end(); ++it) o << it->first << "=" << it->second << " ";
		return o.str();
	}

	void test_v6_copy_id_rotation_call_sites_are_the_audited_ones()
	{
		string src;
		if (!read_source(src)) {
			cut_omit("src/lib/storage_rocksdb.cc is not reachable from the test directory");
		}
		// who mints / bumps a copy_id (the definitions' own lines are the function heads: skipped by the scan)
		map<string, int> mint = count_in_functions(src, "this->new_copy_identity(");
		map<string, int> bump = count_in_functions(src, "this->bump_copy_generation(");
		map<string, int> want_mint;
		want_mint["open"] = 3;						// staging copy, restored copy, first open of a copy without an identity
		want_mint["bump_copy_generation"] = 1;		// a bump of an empty id mints
		want_mint["_swap_in_verified"] = 1;			// snapshot swap (a seed writes the id in its restore batch instead)
		want_mint["hard_reset"] = 1;
		want_mint["quarantine_reset"] = 1;
		map<string, int> want_bump;
		want_bump["truncate"] = 1;
		if (mint != want_mint || bump != want_bump) {
			cut_fail("the call sites that rotate a copy_id changed (V6, docs/old-master-continuation-stage0.md).\n"
				"  new_copy_identity: %s\n  bump_copy_generation: %s\n"
				"Decide for each new path whether it replaces the content of the copy; update this table and the stage 0 note.",
				show(mint).c_str(), show(bump).c_str());
		}

		// who deletes the live DB directory or puts another one in its place
		map<string, int> wipe = count_in_functions(src, "remove_tree(this->_data_path)");
		map<string, int> want_wipe;
		want_wipe["_emergency_reopen_empty"] = 1;	// KNOWN GAP G1 below
		want_wipe["hard_reset"] = 1;
		want_wipe["_swap_in_verified"] = 1;
		want_wipe["_discard_incomplete_restore"] = 1;	// at open: the identity is minted by the same open
		want_wipe["_finish_interrupted_discard"] = 1;	// at open: the same
		if (wipe != want_wipe) {
			cut_fail("the functions that remove the live DB directory changed (V6): %s\n"
				"A new one must rotate the copy_id (or be followed by an open that mints one); update this table.",
				show(wipe).c_str());
		}

		// KNOWN GAP G1 (stage 0, V6): _emergency_reopen_empty empties the copy and reopens it WITHOUT minting a new
		// identity. hard_reset and quarantine_reset mint right after it; _swap_in_verified's emergency branch
		// `break`s without one, so the in-memory copy_id keeps naming the emptied copy until the next open
		// finds neither key nor COPY_ID file and mints. When stage 1 closes the gap (mint inside
		// _emergency_reopen_empty), this check fails: move the function to the minting list above.
		const map<string, int> in_emergency = count_in_functions(src, "new_copy_identity(");
		cut_assert_true(in_emergency.find("_emergency_reopen_empty") == in_emergency.end());
	}
}

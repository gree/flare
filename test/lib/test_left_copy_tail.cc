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
 *  test_left_copy_tail.cc
 *
 *  Old master continuation, stage 0, V3 (docs/old-master-continuation-stage0.md):
 *  left_tail::judge_tail() on hand-made batches (every verdict and reason) and on the batches a
 *  real RocksDB returns for get_updates_since(L, ..., applied_through = L) (the contract the
 *  header documents: what comes back when latest == L, when L is a batch boundary, when it is not).
 */
#include <cppcutter.h>

#include <app.h>
#include <storage_rocksdb.h>
#include <left_copy_tail.h>
#include <rocksdb/db.h>
#include <rocksdb/options.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace lt = gree::flare::left_tail;

namespace test_left_copy_tail
{
	typedef vector<pair<uint64_t, rocksdb::WriteBatch> > batches_t;

	const char db_dir[] = "tmp_left_tail_db";
	const char raw_dir[] = "tmp_left_tail_raw";

	void setup()
	{
		stats_object = new stats();
		stats_object->update_timestamp();
		cut_remove_path(db_dir, NULL);
		cut_remove_path(raw_dir, NULL);
	}

	void teardown()
	{
		cut_remove_path(db_dir, NULL);
		cut_remove_path(raw_dir, NULL);
	}

	storage_rocksdb* make_db() {
		mkdir(db_dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(db_dir, 32, 4, 16, 4, 2, 86400, 1024);
		s->open();
		return s;
	}

	void drop_db(storage_rocksdb*& s) {
		if (s != NULL) {
			s->close();
			delete s;
			s = NULL;
		}
	}

	int put_user(storage_rocksdb* s, const string& key, const string& value) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	// what the follower path asks for: from L, skipping what ends at or before L
	int collect(storage_rocksdb* s, uint64_t L, batches_t& out) {
		out.clear();
		return s->get_updates_since(L, out, 0, 0, NULL, L);
	}

	lt::report judge_db(storage_rocksdb* s, uint64_t L) {
		batches_t b;
		cut_assert_equal_int(0, collect(s, L, b));
		return lt::judge_tail(L, s->get_latest_sequence_number(), b, &storage_rocksdb::is_reserved_key);
	}

	batches_t one(uint64_t seq, const rocksdb::WriteBatch& b) {
		batches_t v;
		v.push_back(make_pair(seq, b));
		return v;
	}

	bool reserved(const string& k) { return storage_rocksdb::is_reserved_key(k); }

	// ---- pure: hand-made batches -------------------------------------------------------

	void test_empty_tail_and_bad_input()
	{
		batches_t none;
		lt::report r = lt::judge_tail(10, 10, none, &reserved);
		cut_assert_equal_int(lt::tail_empty, r.v);
		cut_assert_true(r.boundary);
		cut_assert_equal_int(0, static_cast<int>(r.batches));

		// latest < L: the copy lost its tail (or never had it)
		r = lt::judge_tail(10, 9, none, &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_behind, r.w);

		// L == 0 and a missing predicate are bad input, never "empty"
		r = lt::judge_tail(0, 0, none, &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_bad_input, r.w);
		r = lt::judge_tail(10, 10, none, NULL);
		cut_assert_equal_int(lt::why_bad_input, r.w);

		// latest == L but a batch came back: the reader is lying (or the arguments are wrong)
		rocksdb::WriteBatch b;
		b.Put(storage_rocksdb::kReplLastLsnKey, "1");
		r = lt::judge_tail(10, 10, one(10, b), &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_gap, r.w);
	}

	void test_only_reserved_keys_after_L()
	{
		rocksdb::WriteBatch b;
		b.Put(storage_rocksdb::kReplLastLsnKey, "7");
		b.Delete(storage_rocksdb::kReplRebuiltFromKey);
		lt::report r = lt::judge_tail(10, 12, one(11, b), &reserved);
		cut_assert_equal_int(lt::tail_only_reserved, r.v);
		cut_assert_true(r.boundary);
		cut_assert_equal_int(1, static_cast<int>(r.batches));
		cut_assert_equal_int(2, static_cast<int>(r.reserved_ops));
		cut_assert_equal_int(0, static_cast<int>(r.user_ops));

		// every key the design names as written by a clean stop / a start is reserved
		const char* const names[] = {
			storage_rocksdb::kCountRecordKey, storage_rocksdb::kReplMasterIdKey, storage_rocksdb::kReplSourceEpochKey,
			storage_rocksdb::kReplSourceEpochReasonKey, storage_rocksdb::kReplIncarnationKey, storage_rocksdb::kCopyIdKey,
			storage_rocksdb::kUserWriteStateKey, storage_rocksdb::kReplHandoverDoneKey, storage_rocksdb::kReplPendingHistoryKey };
		for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
			rocksdb::WriteBatch x;
			x.Put(names[i], "v");
			cut_assert_equal_int(lt::tail_only_reserved, lt::judge_tail(10, 11, one(11, x), &reserved).v);
		}
	}

	void test_a_user_operation_in_the_tail_is_found_whatever_comes_with_it()
	{
		rocksdb::WriteBatch b;
		b.Put("user-key", "v");
		lt::report r = lt::judge_tail(10, 11, one(11, b), &reserved);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_string("user-key", r.first_user_key.c_str());

		// a delete is a user operation too
		rocksdb::WriteBatch d;
		d.Delete("gone");
		cut_assert_equal_int(lt::tail_has_user_ops, lt::judge_tail(10, 11, one(11, d), &reserved).v);

		// "only reserved because it is a reserved-looking name" does not exist: a key that merely
		// starts like one is a user key
		rocksdb::WriteBatch n;
		n.Put("__flare_repl_not_a_reserved_key", "v");
		cut_assert_equal_int(lt::tail_has_user_ops, lt::judge_tail(10, 11, one(11, n), &reserved).v);

		// a reserved key and a user key in ONE batch: the user key decides
		rocksdb::WriteBatch m;
		m.Put(storage_rocksdb::kReplLastLsnKey, "7");
		m.Put("user-key", "v");
		r = lt::judge_tail(10, 12, one(11, m), &reserved);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_int(1, static_cast<int>(r.reserved_ops));
		cut_assert_equal_int(1, static_cast<int>(r.user_ops));

		// the first user key is the first in the tail, later ones only count
		batches_t two;
		rocksdb::WriteBatch a1, a2;
		a1.Put(storage_rocksdb::kReplLastLsnKey, "7");
		a2.Put("first", "v");
		a2.Put("second", "v");
		two.push_back(make_pair(static_cast<uint64_t>(11), a1));
		two.push_back(make_pair(static_cast<uint64_t>(12), a2));
		r = lt::judge_tail(10, 13, two, &reserved);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_string("first", r.first_user_key.c_str());
		cut_assert_equal_int(2, static_cast<int>(r.batches));
		cut_assert_equal_int(2, static_cast<int>(r.user_ops));
	}

	void test_l_in_the_middle_of_a_batch_is_not_a_boundary()
	{
		// the batch holding L starts below L+1 and is not skipped by applied_through = L
		rocksdb::WriteBatch b;
		b.Put(storage_rocksdb::kReplLastLsnKey, "1");
		b.Put(storage_rocksdb::kReplLastLsnKey, "2");
		b.Put(storage_rocksdb::kReplLastLsnKey, "3");
		lt::report r = lt::judge_tail(11, 12, one(10, b), &reserved);	// ops are sequences 10, 11, 12
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_not_boundary, r.w);
		cut_assert_false(r.boundary);
		// L == the batch's first sequence is also in the middle of it
		r = lt::judge_tail(10, 12, one(10, b), &reserved);
		cut_assert_equal_int(lt::why_not_boundary, r.w);
	}

	void test_gaps_are_unknown_never_reserved_only()
	{
		rocksdb::WriteBatch b;
		b.Put(storage_rocksdb::kReplLastLsnKey, "1");
		// the first batch does not start at L+1
		lt::report r = lt::judge_tail(10, 12, one(12, b), &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_gap, r.w);
		// no batch although latest > L (the WAL of the tail is gone)
		batches_t none;
		r = lt::judge_tail(10, 12, none, &reserved);
		cut_assert_equal_int(lt::why_gap, r.w);
		// a hole between two batches
		batches_t two;
		two.push_back(make_pair(static_cast<uint64_t>(11), b));
		two.push_back(make_pair(static_cast<uint64_t>(13), b));
		r = lt::judge_tail(10, 13, two, &reserved);
		cut_assert_equal_int(lt::why_gap, r.w);
		// the batches stop short of latest
		r = lt::judge_tail(10, 13, one(11, b), &reserved);
		cut_assert_equal_int(lt::why_gap, r.w);
		// the batches run past latest
		batches_t two_b;
		two_b.push_back(make_pair(static_cast<uint64_t>(11), b));
		two_b.push_back(make_pair(static_cast<uint64_t>(12), b));
		r = lt::judge_tail(10, 11, two_b, &reserved);
		cut_assert_equal_int(lt::why_gap, r.w);
	}

	void test_operations_that_cannot_be_judged_are_unknown()
	{
		rocksdb::WriteBatch m;
		m.Merge("k", "v");
		lt::report r = lt::judge_tail(10, 11, one(11, m), &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_unsupported_op, r.w);

		rocksdb::WriteBatch dr;
		dr.DeleteRange("a", "z");
		r = lt::judge_tail(10, 11, one(11, dr), &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_unsupported_op, r.w);

		// a header whose count says 2 over one record: RocksDB itself refuses to iterate it
		string rep(12, '\0');
		rep[8] = 2;
		rep += '\x01';	// kTypeValue
		rep += '\x01'; rep += 'k';
		rep += '\x01'; rep += 'v';
		rocksdb::WriteBatch bad(rep);
		r = lt::judge_tail(10, 12, one(11, bad), &reserved);
		cut_assert_equal_int(lt::tail_unknown, r.v);
	}

	void test_another_column_family_is_not_reserved_only()
	{
		// the replication-metadata family: only a replica writes it, so a master's tail with such
		// a row is not "a reserved-key-only tail"
		rocksdb::DB* db = NULL;
		rocksdb::Options o;
		o.create_if_missing = true;
		mkdir(raw_dir, 0700);
		cut_assert_true(rocksdb::DB::Open(o, string(raw_dir) + "/db", &db).ok());
		rocksdb::ColumnFamilyHandle* cf = NULL;
		cut_assert_true(db->CreateColumnFamily(rocksdb::ColumnFamilyOptions(), "meta", &cf).ok());
		rocksdb::WriteBatch b;
		b.Put(cf, "user-key", "E|5|0");
		lt::report r = lt::judge_tail(10, 11, one(11, b), &reserved);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_int(1, static_cast<int>(r.other_cf_ops));
		cut_assert_equal_int(0, static_cast<int>(r.user_ops));
		// a reserved NAME in another family is still another family
		rocksdb::WriteBatch c;
		c.Put(cf, storage_rocksdb::kReplLastLsnKey, "1");
		cut_assert_equal_int(lt::tail_has_user_ops, lt::judge_tail(10, 11, one(11, c), &reserved).v);
		db->DestroyColumnFamilyHandle(cf);
		delete db;
	}

	// ---- against a real RocksDB: what get_updates_since(L, ..., L) returns --------------------

	void test_real_wal_tail_empty_when_latest_is_L()
	{
		storage_rocksdb* s = make_db();
		for (int i = 0; i < 5; i++) {
			cut_assert_equal_int(0, put_user(s, "k" + string(1, 'a' + i), "v"));
		}
		const uint64_t L = s->get_latest_sequence_number();
		batches_t b;
		cut_assert_equal_int(0, collect(s, L, b));
		cut_assert_equal_int(0, static_cast<int>(b.size()));	// the batch holding L ends at L: skipped
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_empty, r.v);
		cut_assert_true(r.boundary);
		drop_db(s);
	}

	void test_real_wal_user_write_after_L_is_found()
	{
		storage_rocksdb* s = make_db();
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t L = s->get_latest_sequence_number();
		cut_assert_equal_int(0, put_user(s, "k2", "v"));
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_equal_string("k2", r.first_user_key.c_str());
		cut_assert_equal_int(1, static_cast<int>(r.batches));
		cut_assert_equal_int(static_cast<int>(L + 1), static_cast<int>(s->get_latest_sequence_number()));
		drop_db(s);
	}

	void test_real_wal_only_reserved_keys_after_L()
	{
		storage_rocksdb* s = make_db();
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t L = s->get_latest_sequence_number();
		// the epoch and its reason: two synced reserved writes, what a promotion of a copy does
		cut_assert_equal_int(0, s->advance_source_epoch("stage0 test"));
		cut_assert_equal_int(0, s->advance_incarnation());
		lt::report r = judge_db(s, L);
		cut_assert_equal_int(lt::tail_only_reserved, r.v);
		cut_assert_true(r.boundary);
		// the epoch (1 op), the rebuild evidence cleared (2 ops, one batch), its reason (1 op),
		// the incarnation (1 op): every operation is a sequence, every one is reserved
		cut_assert_equal_int(static_cast<int>(s->get_latest_sequence_number() - L), static_cast<int>(r.reserved_ops));
		cut_assert_equal_int(5, static_cast<int>(r.reserved_ops));
		cut_assert_equal_int(4, static_cast<int>(r.batches));
		// ... and a user write behind them flips the verdict
		cut_assert_equal_int(0, put_user(s, "k2", "v"));
		cut_assert_equal_int(lt::tail_has_user_ops, judge_db(s, L).v);
		drop_db(s);
	}

	void test_real_wal_l_inside_a_multi_operation_batch_is_not_a_boundary()
	{
		storage_rocksdb* s = make_db();
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t before = s->get_latest_sequence_number();
		// ONE batch of three operations: sequences before+1 .. before+3
		rocksdb::WriteBatch b;
		b.Put("m1", "v");
		b.Put(storage_rocksdb::kReplLastLsnKey, "5");
		b.Put("m2", "v");
		cut_assert_equal_int(0, s->apply_batch(b));
		const uint64_t latest = s->get_latest_sequence_number();
		cut_assert_equal_int(static_cast<int>(before + 3), static_cast<int>(latest));

		// L at the batch boundary: judged
		lt::report r = judge_db(s, before);
		cut_assert_equal_int(lt::tail_has_user_ops, r.v);
		cut_assert_true(r.boundary);
		cut_assert_equal_int(1, static_cast<int>(r.batches));
		cut_assert_equal_int(1, static_cast<int>(r.reserved_ops));
		cut_assert_equal_int(2, static_cast<int>(r.user_ops));
		// L == latest: the batch ends at L, the tail is empty
		cut_assert_equal_int(lt::tail_empty, judge_db(s, latest).v);
		// L in the middle of the batch: not a boundary, whichever of its operations it names
		for (uint64_t mid = before + 1; mid < latest; mid++) {
			lt::report m = judge_db(s, mid);
			cut_assert_equal_int(lt::tail_unknown, m.v);
			cut_assert_equal_int(lt::why_not_boundary, m.w);
		}
		drop_db(s);
	}

	void test_real_wal_latest_behind_L_is_unknown()
	{
		storage_rocksdb* s = make_db();
		cut_assert_equal_int(0, put_user(s, "k1", "v"));
		const uint64_t latest = s->get_latest_sequence_number();
		batches_t none;
		lt::report r = lt::judge_tail(latest + 5, latest, none, &storage_rocksdb::is_reserved_key);
		cut_assert_equal_int(lt::tail_unknown, r.v);
		cut_assert_equal_int(lt::why_behind, r.w);
		// the storage itself refuses to read from a sequence it never wrote
		batches_t b;
		cut_assert_operator(collect(s, latest + 5, b), <, 0);
		drop_db(s);
	}
}

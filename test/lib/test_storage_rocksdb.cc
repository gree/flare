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
 *  test_storage_rocksdb.cc
 *
 *  Unit tests for RocksDB storage backend
 */
#include <cppcutter.h>

#include "common_storage_tests.h"
#include <app.h>
#include <storage_rocksdb.h>
#include <handler_wal_follower.h>
#include <op_repl_sync_wal.h>
#include <op_repl_snapshot.h>
#include <external_follower.h>
#include <connection_tcp.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <stdint.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include "mock_storage.h"
#include "connection_iostream.h"

#include <limits>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/inotify.h>
#include <pthread.h>
#include <atomic>
#include <thread>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <malloc.h>
#include <unistd.h>
#include <poll.h>
#include <set>
#include <dirent.h>
#include <dirent.h>
#include <cerrno>
#include <copy_switch_fs.h>
#include <rocksdb/db.h>
#include <rocksdb/options.h>
#include <wal_archive.h>
#include <live_count.h>
#include <fstream>
#include <iterator>
#include <algorithm>
#include <map>
#include <vector>

using namespace std;

namespace test_storage_rocksdb
{
	const char tmp_dir[] = "tmp_rocksdb";
	test_storage::storage_tester* rocksdb_tester;

	void setup()
	{
		// the armed durable-count paths stay tested; rc82 itself refuses to arm (see
		// test_rc81_compat_*), so the tests of those paths allow it explicitly
		storage_rocksdb::set_allow_durable_count_arm_for_test(true);
		stats_object = new stats();
		stats_object->update_timestamp();
		const char *db_dir;
		db_dir = tmp_dir;
		mkdir(db_dir, 0700);
		rocksdb_tester = new test_storage::storage_tester(new storage_rocksdb(
					db_dir,
					32,        // mutex_slot_size
					4,         // header_cache_size
					512,       // block_cache_size_mb
					64,        // write_buffer_size_mb
					3,         // max_write_buffer_number
					86400,     // wal_ttl_seconds
					10240));   // wal_size_limit_mb
	}

// Common storage tests
COMMON_STORAGE_TEST(rocksdb_tester, get_not_found);
COMMON_STORAGE_TEST(rocksdb_tester, set_basic);
COMMON_STORAGE_TEST(rocksdb_tester, set_empty_key);
COMMON_STORAGE_TEST(rocksdb_tester, set_space_key);
COMMON_STORAGE_TEST(rocksdb_tester, set_multiline_key);
COMMON_STORAGE_TEST(rocksdb_tester, set_key_too_long_for_memcached);
COMMON_STORAGE_TEST(rocksdb_tester, set_enormous_value);
COMMON_STORAGE_TEST(rocksdb_tester, value_cap_refusals);
COMMON_STORAGE_TEST(rocksdb_tester, remove_not_found);
COMMON_STORAGE_TEST(rocksdb_tester, remove_basic);
COMMON_STORAGE_TEST(rocksdb_tester, multiple_iter_begin);
COMMON_STORAGE_TEST(rocksdb_tester, iter_basic);
COMMON_STORAGE_TEST(rocksdb_tester, iter_non_initialized);
COMMON_STORAGE_TEST(rocksdb_tester, iter_end_error);
COMMON_STORAGE_TEST(rocksdb_tester, iter_next_concurrent_add);
COMMON_STORAGE_TEST(rocksdb_tester, iter_next_concurrent_replace);
COMMON_STORAGE_TEST(rocksdb_tester, iter_next_concurrent_remove);
COMMON_STORAGE_TEST(rocksdb_tester, truncate);
COMMON_STORAGE_TEST(rocksdb_tester, count);

// Generate comprehensive test suites using macros
GENERATE_SET_TESTS(rocksdb_tester);
GENERATE_INCR_TESTS(rocksdb_tester);
GENERATE_REMOVE_TESTS(rocksdb_tester);
GENERATE_GET_TESTS(rocksdb_tester);

// ---------------------------------------------------------------------------
// WAL-based incremental replication tests
//
// These tests directly exercise the storage_rocksdb APIs used by
// op_repl_sync_wal (get_latest_sequence_number / get_updates_since /
// apply_batch_with_lsn / get_repl_last_lsn) to verify that incremental
// replication from a master instance to a slave instance produces an
// identical key/value state on the slave.
// ---------------------------------------------------------------------------

namespace {
	const char wal_master_dir[] = "tmp_rocksdb_wal_master";
	const char wal_slave_dir[]  = "tmp_rocksdb_wal_slave";

	// The handles make_rocksdb() returned and drop_rocksdb*() has not released. RocksDB keeps its directory
	// lock per process and per path, and removing the directory does not release it: a test that fails (a
	// cut_assert leaves the function) while it holds a handle would make every later open of the same path
	// fail ("lock held by current process"), and every write to the then NULL handle -1. teardown() closes
	// what is left here.
	std::set<storage_rocksdb*>& open_handles() {
		static std::set<storage_rocksdb*> h;
		return h;
	}

	// a handle that takes itself off the list when it is deleted by whatever path (most tests `delete` it)
	struct tracked_rocksdb : public storage_rocksdb {
		tracked_rocksdb(const char* dir, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e, uint32_t f, uint32_t g)
			: storage_rocksdb(dir, a, b, c, d, e, f, g) {
			open_handles().insert(this);
		}
		virtual ~tracked_rocksdb() { open_handles().erase(this); }
	};

	void release_leftover_handles() {
		const std::set<storage_rocksdb*> left(open_handles());
		for (std::set<storage_rocksdb*>::const_iterator i = left.begin(); i != left.end(); ++i) {
			(*i)->close();
			delete *i;
		}
		open_handles().clear();
	}

	storage_rocksdb* make_rocksdb(const char* dir) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new tracked_rocksdb(
			dir,
			32,     // mutex_slot_size
			4,      // header_cache_size
			16,     // block_cache_size_mb
			4,      // write_buffer_size_mb
			2,      // max_write_buffer_number
			86400,  // wal_ttl_seconds
			1024);  // wal_size_limit_mb
		s->open();
		return s;
	}

	// opened with the exact key scan failing (a read error): the count is 0 and not exact
	storage_rocksdb* make_rocksdb_scan_fails(const char* dir) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		s->set_count_scan_fail_for_test(true);
		s->open();
		return s;
	}

	void drop_rocksdb(storage_rocksdb*& s, const char* dir) {
		if (s) {
			s->close();
			delete s;
			s = NULL;
		}
		cut_remove_path(dir, NULL);
	}

	// Close and delete the storage handle but LEAVE the directory on
	// disk so that the next make_rocksdb() / open() call on the same
	// path reopens the same database (used by reopen-persistence tests).
	void drop_rocksdb_noremove(storage_rocksdb*& s) {
		if (s) {
			s->close();
			delete s;
			s = NULL;
		}
	}

	int storage_set_string(storage* s, const string& key, const string& value) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = 0;
		e.version = 0;     // let storage assign
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	int storage_get_string(storage* s, const string& key, string& out) {
		storage::entry e;
		e.key = key;
		storage::result r;
		int rc = s->get(e, r, 0);
		if (rc < 0 || r == storage::result_not_found) {
			return -1;
		}
		out.assign(reinterpret_cast<const char*>(e.data.get()), e.size);
		return 0;
	}

	int storage_remove_key(storage* s, const string& key) {
		storage::entry e;
		e.key = key;
		e.version = 0;
		storage::result r;
		return s->remove(e, r, storage::behavior_skip_version);
	}

	// Replicate every update from master with lsn > from_lsn into slave.
	// Returns the number of batches applied, or -1 on error.
	int replicate_from(storage_rocksdb* master, storage_rocksdb* slave, uint64_t from_lsn) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		int rc = master->get_updates_since(from_lsn, updates);
		if (rc < 0) {
			return rc;
		}
		int applied = 0;
		for (size_t i = 0; i < updates.size(); i++) {
			uint64_t seq = updates[i].first;
			// Skip batches the slave has already applied (inclusive semantics
			// of GetUpdatesSince means the first batch may be the one at
			// from_lsn itself).
			if (seq <= from_lsn) {
				continue;
			}
			if (slave->apply_batch_with_lsn(updates[i].second, seq) < 0) {
				return -1;
			}
			applied++;
		}
		return applied;
	}
}

void test_wal_get_latest_sequence_number_monotonic() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);

	uint64_t s0 = m->get_latest_sequence_number();
	cut_assert_equal_int(0, storage_set_string(m, "k1", "v1"));
	uint64_t s1 = m->get_latest_sequence_number();
	cut_assert_equal_int(0, storage_set_string(m, "k2", "v2"));
	uint64_t s2 = m->get_latest_sequence_number();

	cut_assert_operator(s1, >, s0);
	cut_assert_operator(s2, >, s1);

	drop_rocksdb(m, wal_master_dir);
}

/*
 *	A record get() cannot decode is "not found" to a client read (0 +
 *	result_not_found, as before), but -1 with behavior_read_error: a caller
 *	that acts on "not found" (the cross-cluster seed skipping or retracting
 *	a key) can tell a failed read from a real absence.
 */
void test_get_read_error_only_with_behavior_read_error() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, m->put_raw_for_test("short", "x"));

	storage::entry e;
	e.key = "short";
	storage::result r = storage::result_none;
	cut_assert_equal_int(0, m->get(e, r));
	cut_assert_equal_int(storage::result_not_found, r);

	storage::entry e2;
	e2.key = "short";
	r = storage::result_none;
	cut_assert_equal_int(-1, m->get(e2, r, storage::behavior_read_error));
	cut_assert_equal_int(storage::result_none, r);

	// a key that is not there is still "not found", also with the flag
	storage::entry e3;
	e3.key = "absent";
	r = storage::result_none;
	cut_assert_equal_int(0, m->get(e3, r, storage::behavior_read_error));
	cut_assert_equal_int(storage::result_not_found, r);

	drop_rocksdb(m, wal_master_dir);
}

/*
 *	Reopen after writes that were never flushed to an SST: the counter must
 *	be exact. The old seed read rocksdb.estimate-num-keys, which does not see
 *	WAL-only keys — the SAF-10d crash test found curr_items short by exactly
 *	the unflushed tail after a kill -9.
 */
void test_reopen_counts_wal_only_keys_exactly() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	for (int i = 0; i < 57; i++) {
		std::ostringstream k; k << "k" << i;
		cut_assert_equal_int(0, storage_set_string(s, k.str(), "v"));
	}
	cut_assert_equal_int(57, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);

	// Nothing was flushed: the 57 keys exist only in the WAL. The reopen
	// recovers them and must COUNT them.
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(57, static_cast<int>(s->count()));
	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// The open-time count must not read the values: a copy closed cleanly opens
// from its count record (no scan), and a copy that was NOT closed cleanly
// (crash, or any write after the record) is counted by the exact scan.
// ---------------------------------------------------------------------------
namespace {
	// bytes this process read through read(2): includes page-cache hits, so it
	// measures what the open asks of the storage, not what the disk served
	uint64_t process_rchar() {
		FILE* f = fopen("/proc/self/io", "r");
		if (f == NULL) return 0;
		char line[128];
		uint64_t v = 0;
		while (fgets(line, sizeof(line), f)) {
			unsigned long long x = 0;
			if (sscanf(line, "rchar: %llu", &x) == 1) { v = x; break; }
		}
		fclose(f);
		return v;
	}

	// n keys with 16 KB values (blob files), every 7th key overwritten and
	// every 5th removed -- after a flush, so part of the history is in SSTs
	// and blob files and the tail (the last 100 operations) only in the WAL
	int fill_blob_copy(storage_rocksdb* s, int n) {
		const string big(16384, 'x');
		int live = 0;
		for (int i = 0; i < n; i++) {
			std::ostringstream k; k << "key" << i;
			cut_assert_equal_int(0, storage_set_string(s, k.str(), big));
			live++;
		}
		cut_assert_equal_int(0, s->flush_for_test());
		for (int i = 0; i < n; i += 7) {
			std::ostringstream k; k << "key" << i;
			cut_assert_equal_int(0, storage_set_string(s, k.str(), big + "y"));
		}
		for (int i = 0; i < n; i += 5) {
			std::ostringstream k; k << "key" << i;
			cut_assert_equal_int(0, storage_remove_key(s, k.str()));
			live--;
		}
		for (int i = n; i < n + 100; i++) {		// the WAL-only tail
			std::ostringstream k; k << "key" << i;
			cut_assert_equal_int(0, storage_set_string(s, k.str(), big));
			live++;
		}
		return live;
	}
}

void test_open_count_from_record_reads_no_values_and_equals_the_scan() {
	const char dir[] = "tmp_rocksdb_count_record";
	cut_remove_path(dir, NULL);
	const int n = 3000;
	storage_rocksdb* s = make_rocksdb(dir);
	const int live = fill_blob_copy(s, n);
	cut_assert_equal_int(live, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);		// clean close: the record is written

	uint64_t r0 = process_rchar();
	s = make_rocksdb(dir);
	uint64_t with_record = process_rchar() - r0;
	cut_assert_equal_int(live, static_cast<int>(s->count()));
	// a write after the open: the record is stale from now on
	cut_assert_equal_int(0, storage_set_string(s, "after-open", "v"));
	s->set_count_record_on_close_for_test(false);		// "crash": no new record
	drop_rocksdb_noremove(s);

	r0 = process_rchar();
	s = make_rocksdb(dir);		// the stale record is not trusted: exact scan
	uint64_t scanned = process_rchar() - r0;
	cut_assert_equal_int(live + 1, static_cast<int>(s->count()));
	fprintf(stderr, "[count-seed] %d keys (16 KB blob values, ~%d MB): open reads %llu bytes with the record, %llu bytes with the scan\n",
		live, static_cast<int>((uint64_t)live * 16384 / (1024 * 1024)),
		(unsigned long long)with_record, (unsigned long long)scanned);
	// the scan resolved every blob (about the data size); the record path did not
	cut_assert_operator(scanned, >, (uint64_t)live * 16384 / 2);
	cut_assert_operator(with_record * 5, <, scanned);	// the rest is WAL replay + metadata, not values
	drop_rocksdb(s, dir);
}

void test_open_after_a_crash_with_a_wal_tail_counts_exactly_with_blobs() {
	const char dir[] = "tmp_rocksdb_count_crash";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	const int live = fill_blob_copy(s, 800);
	s->set_count_record_on_close_for_test(false);		// the crash: no record
	drop_rocksdb_noremove(s);
	s = make_rocksdb(dir);
	cut_assert_equal_int(live, static_cast<int>(s->count()));
	drop_rocksdb(s, dir);
}

void test_count_record_is_not_trusted_for_another_copy_or_an_empty_copy() {
	const char dir[] = "tmp_rocksdb_count_record_empty";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	drop_rocksdb_noremove(s);
	s = make_rocksdb(dir);
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	drop_rocksdb_noremove(s);		// a record: 1 key
	s = make_rocksdb(dir);
	cut_assert_equal_int(1, static_cast<int>(s->count()));
	cut_assert_equal_int(0, storage_remove_key(s, "a"));
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);		// a record: 0 keys
	s = make_rocksdb(dir);
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	drop_rocksdb(s, dir);
}

// A failed open-time scan leaves 0 in the counter, and that 0 is not exact: a
// clean close must not turn it into a record the next open trusts.
void test_failed_open_scan_never_becomes_a_clean_count_record() {
	const char dir[] = "tmp_rocksdb_count_scan_fail";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	cut_assert_equal_int(0, storage_set_string(s, "b", "2"));
	cut_assert_equal_int(0, storage_set_string(s, "c", "3"));
	s->set_count_record_on_close_for_test(false);		// the crash: no record, the next open scans
	drop_rocksdb_noremove(s);

	s = make_rocksdb_scan_fails(dir);
	cut_assert_equal_int(0, static_cast<int>(s->count()));	// seeded 0 by the failed scan
	cut_assert_false(s->count_is_exact_for_test());
	drop_rocksdb_noremove(s);		// clean close: no record may be written

	s = make_rocksdb(dir);		// a full scan again
	cut_assert_true(s->count_is_exact_for_test());
	cut_assert_equal_int(3, static_cast<int>(s->count()));
	drop_rocksdb(s, dir);
}

// A trusted record keeps the count exact; writes keep it exact; the next record is the new count.
void test_trusted_count_record_then_writes_then_clean_close_reopens_with_the_new_record() {
	const char dir[] = "tmp_rocksdb_count_trusted_writes";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	cut_assert_equal_int(0, storage_set_string(s, "b", "2"));
	drop_rocksdb_noremove(s);		// record: 2

	s = make_rocksdb(dir);
	cut_assert_true(s->count_is_exact_for_test());
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	cut_assert_equal_int(0, storage_set_string(s, "c", "3"));
	cut_assert_equal_int(0, storage_remove_key(s, "a"));
	cut_assert_true(s->count_is_exact_for_test());
	drop_rocksdb_noremove(s);		// record: 2 (b, c)

	// the scan would fail now: only a trusted record gives the count
	s = make_rocksdb_scan_fails(dir);
	cut_assert_true(s->count_is_exact_for_test());
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	cut_assert_equal_int(0, storage_set_string(s, "d", "4"));
	drop_rocksdb_noremove(s);		// record: 3

	s = make_rocksdb_scan_fails(dir);
	cut_assert_equal_int(3, static_cast<int>(s->count()));
	drop_rocksdb(s, dir);
}

// The flag is cleared by a failed reseed and by a reset, and set again by an exact scan.
void test_count_exact_flag_is_cleared_by_failures_and_resets() {
	const char dir[] = "tmp_rocksdb_count_flag_paths";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	cut_assert_true(s->count_is_exact_for_test());
	cut_assert_equal_int(0, s->hard_reset());
	cut_assert_false(s->count_is_exact_for_test());
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);		// no record from a reset copy; a stale one would not match anyway

	s = make_rocksdb(dir);		// scans (empty): exact again
	cut_assert_true(s->count_is_exact_for_test());
	cut_assert_equal_int(0, storage_set_string(s, "x", "1"));
	cut_assert_equal_int(0, storage_set_string(s, "y", "1"));
	drop_rocksdb_noremove(s);	// clean close with an exact count: record written
	s = make_rocksdb(dir);
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	drop_rocksdb(s, dir);
}

// REFUTED (S3, spec 2026-12-11): "live keys = metadata rows - tombstones" is NOT
// an invariant, so the replication-metadata family cannot be the exact count.
// A client write (set/remove on the master) writes the data family only; a
// replicated write leaves a row that a later local remove does not clear.
void test_metadata_rows_minus_tombstones_is_not_the_live_count() {
	const char dir[] = "tmp_rocksdb_meta_not_count";
	cut_remove_path(dir, NULL);
	storage_rocksdb* s = make_rocksdb(dir);
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));		// client writes: no metadata row
	cut_assert_equal_int(0, storage_set_string(s, "c", "3"));
	storage::entry fwd;
	fwd.key = "b";
	fwd.flag = 0; fwd.expire = 0; fwd.version = 0;
	fwd.size = 1;
	fwd.data = shared_byte(new uint8_t[1]);
	fwd.data.get()[0] = 'x';
	cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, 900000, fwd, false));	// one row, one key
	cut_assert_equal_int(0, storage_remove_key(s, "b"));		// the key is gone, its row stays
	storage::entry gone;
	gone.key = "never-there";
	cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, 900001, gone, true));	// a row (tombstone), no key
	const int live = static_cast<int>(s->count());		// a, c
	cut_assert_equal_int(2, live);
	uint64_t tomb = 0;
	string why;
	cut_assert_equal_int(0, s->count_repl_tombstones(tomb, why));
	cut_assert_equal_int(1, static_cast<int>(tomb));
	drop_rocksdb_noremove(s);

	const string rdir = string(dir) + "/flare.rocksdb";
	rocksdb::DB* db = NULL;
	rocksdb::Options opt;
	vector<string> names;
	rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(opt), rdir, &names);
	vector<rocksdb::ColumnFamilyDescriptor> d;
	for (size_t i = 0; i < names.size(); i++) {
		d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions(opt)));
	}
	vector<rocksdb::ColumnFamilyHandle*> h;
	cut_assert_true(rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(opt), rdir, d, &h, &db).ok());
	int meta_rows = -1;
	for (size_t i = 0; i < names.size(); i++) {
		if (names[i] == "flare_repl_meta") {
			meta_rows = 0;
			rocksdb::Iterator* it = db->NewIterator(rocksdb::ReadOptions(), h[i]);
			for (it->SeekToFirst(); it->Valid(); it->Next()) meta_rows++;
			delete it;
		}
	}
	for (size_t i = 0; i < h.size(); i++) db->DestroyColumnFamilyHandle(h[i]);
	delete db;
	// "b" (removed locally), the tombstone, and the clean-close count record (kept in this family
	// since rc81 rollback compatibility)
	cut_assert_equal_int(3, meta_rows);
	cut_assert_operator(meta_rows - 1 - static_cast<int>(tomb), !=, live);	// 1 != 2: not exact, so never used as the count
	cut_remove_path(dir, NULL);
}

void test_wal_get_updates_since_empty() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);

	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	uint64_t latest = m->get_latest_sequence_number();
	int rc = m->get_updates_since(latest, updates);

	cut_assert_equal_int(0, rc);
	// No updates after the latest sequence number.
	size_t new_count = 0;
	for (size_t i = 0; i < updates.size(); i++) {
		if (updates[i].first > latest) new_count++;
	}
	cut_assert_equal_int(0, static_cast<int>(new_count));

	drop_rocksdb(m, wal_master_dir);
}

// The live WAL is bounded (set_max_total_wal_size_mb): a follower poll reads
// the WAL file holding its position from the start, so with one large
// memtable never flushed every poll re-read tens of MB (41558374022). Past
// the bound the memtables flush and the WAL switches files; the older
// positions stay served from the archive.
namespace {
	uint64_t live_wal_bytes(const string& db) {
		uint64_t total = 0;
		DIR* d = opendir(db.c_str());
		if (d == NULL) return 0;
		struct dirent* de;
		while ((de = readdir(d)) != NULL) {
			const string name = de->d_name;
			if (name.size() > 4 && name.compare(name.size() - 4, 4, ".log") == 0) {
				struct stat st;
				if (stat((db + "/" + name).c_str(), &st) == 0) total += st.st_size;
			}
		}
		closedir(d);
		return total;
	}
}

void test_wal_live_size_is_bounded() {
	const char dir[] = "tmp_rocksdb_wal_bound";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16,
		64,     // write_buffer_size_mb: one memtable never fills in this test
		2, 86400, 1024);
	s->set_max_total_wal_size_mb(1);
	cut_assert_equal_int(1, static_cast<int>(s->get_max_total_wal_size_mb()));
	cut_assert_equal_int(0, s->open());
	const uint64_t first = s->get_latest_sequence_number();
	const string value(1000, 'v');
	for (int i = 0; i < 4000; i++) {
		char key[32];
		snprintf(key, sizeof(key), "bound_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	// RocksDB checks max_total_wal_size on a WRITE, and only switches the WAL
	// again once the flush the previous switch asked for has finished: a
	// fast writer puts everything after the first switch into the next WAL
	// before that flush is done, and with no write after it nothing checks
	// the bound again (kjob, 16 CPUs: 3.19 MB left in WAL 10 every run,
	// "Try to delete WAL files size 1049024, prev total WAL file size
	// 4215236"). So keep writing while waiting, as a live copy does: the
	// next write after the flush switches the WAL and the old one is
	// archived.
	const string db = string(dir) + "/flare.rocksdb";
	uint64_t live = live_wal_bytes(db);
	int waited_ms = 0;
	for (int i = 0; i < 100 && live >= 2 * 1024 * 1024; i++) {
		usleep(50 * 1000);
		waited_ms += 50;
		cut_assert_equal_int(0, storage_set_string(s, "bound_tick", value));
		live = live_wal_bytes(db);
	}
	// ~4 MB written: the live WAL holds about the bound, not all of it
	cut_assert_operator(live, <, static_cast<uint64_t>(2 * 1024 * 1024),
		cut_message("live WAL %llu bytes after %d ms; running flushes %llu, flush pending %llu",
			(unsigned long long)live, waited_ms,
			(unsigned long long)s->int_property_for_test("rocksdb.num-running-flushes"),
			(unsigned long long)s->int_property_for_test("rocksdb.mem-table-flush-pending")));
	// a position from before the switch is still served (archived WAL)
	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, s->get_updates_since(first, updates, 16, 1024 * 1024));
	cut_assert_operator(updates.size(), >, static_cast<size_t>(0));
	cut_assert_operator(updates.front().first, <=, first + 1);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// The DEFAULT live WAL bound (256 MB) is above 3 memtables of 64 MB. With ~3 MB
// written nothing reaches the bound or a memtable, so this checks only the
// default value and that, below it, every position is read from the live WAL
// and the same positions are served after a reopen (the WAL replayed, then
// archived). It does not cross a rollover: see
// test_wal_rollover_serves_a_follower_across_it.
void test_wal_default_bound_serves_the_live_wal() {
	const char dir[] = "tmp_rocksdb_wal_default";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(256, static_cast<int>(s->get_max_total_wal_size_mb()));
	cut_assert_operator(s->get_max_total_wal_size_mb(), >=, static_cast<uint64_t>(3 * 64));
	cut_assert_equal_int(0, s->open());
	const uint64_t first = s->get_latest_sequence_number();
	const string value(1000, 'v');
	for (int i = 0; i < 3000; i++) {
		char key[32];
		snprintf(key, sizeof(key), "dflt_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, s->get_updates_since(first + 1, updates, 0, 0));
	cut_assert_operator(updates.size(), >=, static_cast<size_t>(3000));
	cut_assert_operator(updates.front().first, <=, first + 1);
	// the same position after a reopen
	s->close();
	delete s;
	s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	vector<pair<uint64_t, rocksdb::WriteBatch> > again;
	cut_assert_equal_int(0, s->get_updates_since(first + 1, again, 0, 0));
	cut_assert_operator(again.size(), >=, static_cast<size_t>(3000));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// A follower's poll continues a kept WAL iterator (tail_reuse) instead of
// reading the live WAL from its first byte: what it returns is the same as the
// fresh read, poll after poll, with the follower's position moving as it applies.
// Two reads of the same position are made one after the other while the node
// may still write on its own (a background batch lands between them): they
// agree when one is a prefix of the other (a few batches longer, never different).
static bool same_updates(const vector<pair<uint64_t, rocksdb::WriteBatch> >& a, const vector<pair<uint64_t, rocksdb::WriteBatch> >& b) {
	const size_t n = a.size() < b.size() ? a.size() : b.size();
	const size_t longer = a.size() < b.size() ? b.size() : a.size();
	if (longer - n > 4) {
		return false;
	}
	for (size_t i = 0; i < n; i++) {
		if (a[i].first != b[i].first || a[i].second.Data() != b[i].second.Data()) {
			return false;
		}
	}
	return true;
}

static uint64_t last_seq_of(const vector<pair<uint64_t, rocksdb::WriteBatch> >& u) {
	return u.back().first + u.back().second.Count() - 1;
}

void test_wal_tail_reuse_returns_what_a_fresh_read_returns() {
	const char dir[] = "tmp_rocksdb_wal_tail_reuse";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	const string value(500, 'v');
	for (int i = 0; i < 50; i++) {
		cut_assert_equal_int(0, storage_set_string(s, "tail_pre", value));
	}
	uint64_t lsn = s->get_latest_sequence_number();
	for (int round = 0; round < 30; round++) {
		const int writes = round % 4;		// 0 writes: nothing new at all
		for (int i = 0; i < writes; i++) {
			char key[32];
			snprintf(key, sizeof(key), "tail_%d_%d", round, i);
			cut_assert_equal_int(0, storage_set_string(s, key, value));
		}
		vector<pair<uint64_t, rocksdb::WriteBatch> > kept, fresh;
		bool more_k = false, more_f = false;
		const bool ask = s->get_latest_sequence_number() > lsn;
		if (!ask) {
			continue;		// the server answers an up-to-date follower without a read
		}
		cut_assert_equal_int(0, s->get_updates_since(lsn, kept, 0, 0, &more_k, lsn, 0, NULL, true));
		cut_assert_equal_int(0, s->get_updates_since(lsn, fresh, 0, 0, &more_f, lsn));
		cut_assert_true(same_updates(kept, fresh));
		cut_assert_equal_int(more_f, more_k);
		cut_assert_operator(kept.size(), >, static_cast<size_t>(0));
		lsn = last_seq_of(kept);
	}
	// the first poll was a fresh read, the rest continued it
	cut_assert_operator(s->wal_tail_reused_for_test(), >=, static_cast<uint64_t>(15));
	cut_assert_operator(s->wal_tail_fresh_for_test(), <=, static_cast<uint64_t>(2));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// slices bounded by max_batches: the iterator stands on a batch a slice did not take
void test_wal_tail_reuse_across_bounded_slices() {
	const char dir[] = "tmp_rocksdb_wal_tail_slices";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	const string value(500, 'v');
	uint64_t lsn = s->get_latest_sequence_number();
	const uint64_t start = lsn;
	for (int i = 0; i < 40; i++) {
		char key[32];
		snprintf(key, sizeof(key), "slice_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	vector<pair<uint64_t, rocksdb::WriteBatch> > all;
	cut_assert_equal_int(0, s->get_updates_since(start, all, 0, 0, NULL, start));
	cut_assert_operator(all.size(), >=, static_cast<size_t>(40));
	vector<pair<uint64_t, rocksdb::WriteBatch> > got;
	int polls = 0;
	for (;;) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > slice, fresh;
		bool more = false, more_f = false;
		cut_assert_equal_int(0, s->get_updates_since(lsn, slice, 3, 0, &more, lsn, 0, NULL, true));
		cut_assert_equal_int(0, s->get_updates_since(lsn, fresh, 3, 0, &more_f, lsn));
		cut_assert_true(same_updates(slice, fresh));
		cut_assert_equal_int(more_f, more);
		polls++;
		for (size_t i = 0; i < slice.size(); i++) {
			got.push_back(make_pair(slice[i].first, slice[i].second));
		}
		if (slice.empty()) {
			break;
		}
		lsn = last_seq_of(slice);
		if (!more) {
			break;
		}
	}
	cut_assert_true(same_updates(got, all));
	cut_assert_operator(polls, >=, 10);
	cut_assert_operator(s->wal_tail_reused_for_test(), >=, static_cast<uint64_t>(polls - 2));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// slices bounded by max_bytes (a slice stops on a batch it did not take: the iterator gave that batch
// up, so it is not kept) with values like a web load's 6 KB ones
void test_wal_tail_reuse_across_byte_bounded_slices() {
	const char dir[] = "tmp_rocksdb_wal_tail_bytes";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	const string value(6000, 'v');
	uint64_t lsn = s->get_latest_sequence_number();
	for (int i = 0; i < 60; i++) {
		char key[32];
		snprintf(key, sizeof(key), "bytes_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	size_t total = 0;
	for (int polls = 0; polls < 100; polls++) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > slice, fresh;
		bool more = false, more_f = false;
		cut_assert_equal_int(0, s->get_updates_since(lsn, slice, 0, 20000, &more, lsn, 0, NULL, true));
		cut_assert_equal_int(0, s->get_updates_since(lsn, fresh, 0, 20000, &more_f, lsn));
		cut_assert_true(same_updates(slice, fresh));
		cut_assert_equal_int(more_f, more);
		if (slice.empty()) {
			break;
		}
		total += slice.size();
		lsn = last_seq_of(slice);
		if (!more) {
			// a write in between, the follower's next poll
			cut_assert_equal_int(0, storage_set_string(s, "bytes_more", value));
		}
	}
	cut_assert_operator(total, >=, static_cast<size_t>(60));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// the live WAL switches files between two polls: a kept iterator holds the files it was made
// with, finds nothing, and is not believed (the read is made again)
void test_wal_tail_reuse_survives_a_wal_switch() {
	const char dir[] = "tmp_rocksdb_wal_tail_switch";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 1, 2, 86400, 1024);
	s->set_max_total_wal_size_mb(1);
	cut_assert_equal_int(0, s->open());
	const string value(1000, 'v');
	cut_assert_equal_int(0, storage_set_string(s, "sw_first", value));
	uint64_t lsn = s->get_latest_sequence_number();
	vector<pair<uint64_t, rocksdb::WriteBatch> > first;
	cut_assert_equal_int(0, s->get_updates_since(lsn - 1, first, 0, 0, NULL, lsn - 1, 0, NULL, true));
	lsn = s->get_latest_sequence_number();
	int mismatches = 0;
	for (int round = 0; round < 12; round++) {
		// ~0.6 MB a round: the 1 MB bound is passed every other round
		for (int i = 0; i < 600; i++) {
			char key[32];
			snprintf(key, sizeof(key), "sw_%d_%d", round, i);
			cut_assert_equal_int(0, storage_set_string(s, key, value));
		}
		usleep(100 * 1000);
		vector<pair<uint64_t, rocksdb::WriteBatch> > kept, fresh;
		cut_assert_equal_int(0, s->get_updates_since(lsn, kept, 0, 0, NULL, lsn, 0, NULL, true));
		cut_assert_equal_int(0, s->get_updates_since(lsn, fresh, 0, 0, NULL, lsn));
		if (!same_updates(kept, fresh)) {
			mismatches++;
		}
		cut_assert_operator(kept.size(), >, static_cast<size_t>(0));
		lsn = last_seq_of(kept);
	}
	cut_assert_equal_int(0, mismatches);
	cut_assert_operator(s->get_latest_sequence_number() - lsn, <=, static_cast<uint64_t>(4));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// a request that is not the kept position, and a handle that is closed and opened again
// a kept iterator is released after the idle limit with NO further poll, and
// the WAL it held is then purgeable
void test_wal_tail_idle_iterator_is_released_without_a_poll() {
	const char dir[] = "tmp_rocksdb_wal_tail_idle";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	const string value(500, 'v');
	for (int i = 0; i < 20; i++) {
		cut_assert_equal_int(0, storage_set_string(s, "idle_pre", value));
	}
	uint64_t lsn = s->get_latest_sequence_number();
	cut_assert_equal_int(0, storage_set_string(s, "idle_a", value));
	vector<pair<uint64_t, rocksdb::WriteBatch> > u;
	bool more = false;
	cut_assert_equal_int(0, s->get_updates_since(lsn, u, 0, 0, &more, lsn, 0, NULL, true));
	cut_assert_operator(u.size(), >, static_cast<size_t>(0));
	cut_assert_equal_int(1, static_cast<int>(s->wal_tail_kept_for_test()));
	// within the limit: the sweep keeps it
	cut_assert_equal_int(0, static_cast<int>(s->wal_tail_sweep_for_test()));
	cut_assert_equal_int(1, static_cast<int>(s->wal_tail_kept_for_test()));
	// past the limit, no poll: the periodic tick releases it
	s->set_wal_tail_idle_ms_for_test(50);
	usleep(120 * 1000);
	s->wal_pin_tick(0);
	cut_assert_equal_int(0, static_cast<int>(s->wal_tail_kept_for_test()));
	// nothing holds the WAL any more (the kept count is the pinned-iterator count),
	// and the next poll of that position reads with a fresh iterator
	const uint64_t fresh = s->wal_tail_fresh_for_test();
	lsn = last_seq_of(u);
	cut_assert_equal_int(0, storage_set_string(s, "idle_b", value));
	u.clear();
	cut_assert_equal_int(0, s->get_updates_since(lsn, u, 0, 0, &more, lsn, 0, NULL, true));
	cut_assert_operator(u.size(), >, static_cast<size_t>(0));
	cut_assert_equal_int(static_cast<int>(fresh + 1), static_cast<int>(s->wal_tail_fresh_for_test()));
	cut_assert_equal_int(0, s->close());
	delete s;
	cut_remove_path(dir, NULL);
}

void test_wal_tail_reuse_only_for_the_exact_position() {
	const char dir[] = "tmp_rocksdb_wal_tail_exact";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	const string value(200, 'v');
	const uint64_t start = s->get_latest_sequence_number();
	for (int i = 0; i < 20; i++) {
		char key[32];
		snprintf(key, sizeof(key), "ex_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	vector<pair<uint64_t, rocksdb::WriteBatch> > a;
	cut_assert_equal_int(0, s->get_updates_since(start, a, 0, 0, NULL, start, 0, NULL, true));
	cut_assert_operator(a.size(), >=, static_cast<size_t>(20));
	const uint64_t end = last_seq_of(a);
	// an older position (a follower that did not get the slice): the batches again, from a fresh read
	vector<pair<uint64_t, rocksdb::WriteBatch> > again, fresh;
	cut_assert_equal_int(0, s->get_updates_since(start, again, 0, 0, NULL, start, 0, NULL, true));
	cut_assert_equal_int(0, s->get_updates_since(start, fresh, 0, 0, NULL, start));
	cut_assert_true(same_updates(again, fresh));
	cut_assert_operator(again.size(), >=, static_cast<size_t>(20));
	// no applied_through: the batch holding the position is returned too, never from a kept iterator
	vector<pair<uint64_t, rocksdb::WriteBatch> > with_holder, fresh_holder;
	cut_assert_equal_int(0, s->get_updates_since(end, with_holder, 0, 0, NULL, 0, 0, NULL, true));
	cut_assert_equal_int(0, s->get_updates_since(end, fresh_holder, 0, 0, NULL, 0));
	cut_assert_true(same_updates(with_holder, fresh_holder));
	cut_assert_operator(with_holder.size(), >=, static_cast<size_t>(1));
	cut_assert_operator(with_holder.size(), <=, static_cast<size_t>(3));
	cut_assert_operator(with_holder.front().first, <=, end);
	cut_assert_operator(with_holder.front().first + with_holder.front().second.Count() - 1, >=, end);
	// reopen: no kept iterator of the old handle is used
	s->close();
	delete s;
	s = new storage_rocksdb(dir, 32, 4, 16, 64, 3, 86400, 1024);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "ex_after", value));
	vector<pair<uint64_t, rocksdb::WriteBatch> > after, after_fresh;
	cut_assert_equal_int(0, s->get_updates_since(end, after, 0, 0, NULL, end, 0, NULL, true));
	cut_assert_equal_int(0, s->get_updates_since(end, after_fresh, 0, 0, NULL, end));
	cut_assert_true(same_updates(after, after_fresh));
	cut_assert_operator(after.size(), >=, static_cast<size_t>(1));
	cut_assert_operator(after.front().first, >, end);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// A WAL rollover with a follower reading across it. The default bound (256 MB)
// is too big to cross in a unit test, so this uses test-sized options: a 2 MB
// bound and 1 MB memtables, ~8 MB written (several memtable flushes and WAL
// switches). get_updates_since from before the first switch must return every
// write of the run as one contiguous run of sequence numbers (archived WALs
// then the live one), a position inside the live WAL is served, and so is the
// same position after a reopen. The default value itself is checked separately
// in test_wal_default_bound_serves_the_live_wal.
void test_wal_rollover_serves_a_follower_across_it() {
	const char dir[] = "tmp_rocksdb_wal_rollover";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 1, 2, 86400, 1024);
	s->set_max_total_wal_size_mb(2);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = s->get_latest_sequence_number();
	const string value(1000, 'v');
	const int n = 8000;
	for (int i = 0; i < n; i++) {
		char key[32];
		snprintf(key, sizeof(key), "roll_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
	}
	// keep writing while the flush the bound asked for finishes (see
	// test_wal_live_size_is_bounded), until the live WAL has switched at least once
	const string db = string(dir) + "/flare.rocksdb";
	for (int i = 0; i < 100 && live_wal_bytes(db) >= 6 * 1024 * 1024; i++) {
		usleep(50 * 1000);
		cut_assert_equal_int(0, storage_set_string(s, "roll_tick", value));
	}
	cut_assert_operator(live_wal_bytes(db), <, static_cast<uint64_t>(6 * 1024 * 1024));
	// the WAL did switch: archived files exist
	uint64_t archived = 0;
	{
		DIR* d = opendir((db + "/archive").c_str());
		cut_assert_not_null(d);
		struct dirent* de;
		while ((de = readdir(d)) != NULL) {
			const string name = de->d_name;
			if (name.size() > 4 && name.compare(name.size() - 4, 4, ".log") == 0) archived++;
		}
		closedir(d);
	}
	cut_assert_operator(archived, >, static_cast<uint64_t>(0));
	// from before the first switch: all writes, contiguous
	vector<pair<uint64_t, rocksdb::WriteBatch> > all;
	cut_assert_equal_int(0, s->get_updates_since(first + 1, all, 0, 0));
	cut_assert_operator(all.size(), >=, static_cast<size_t>(n));
	cut_assert_operator(all.front().first, <=, first + 1);
	for (size_t i = 1; i < all.size(); i++) {
		cut_assert_equal_int(static_cast<int>(all[i - 1].first + all[i - 1].second.Count()), static_cast<int>(all[i].first));
	}
	const uint64_t last_seq = all.back().first + all.back().second.Count() - 1;
	cut_assert_equal_int(static_cast<int>(s->get_latest_sequence_number()), static_cast<int>(last_seq));
	// from the tail (inside the live WAL)
	const uint64_t tail_from = last_seq - 10;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	cut_assert_equal_int(0, s->get_updates_since(tail_from, tail, 0, 0));
	cut_assert_operator(tail.size(), >, static_cast<size_t>(0));
	cut_assert_operator(tail.front().first, <=, tail_from);
	// and the same two reads after a reopen
	s->close();
	delete s;
	s = new storage_rocksdb(dir, 32, 4, 16, 1, 2, 86400, 1024);
	s->set_max_total_wal_size_mb(2);
	cut_assert_equal_int(0, s->open());
	vector<pair<uint64_t, rocksdb::WriteBatch> > again;
	cut_assert_equal_int(0, s->get_updates_since(first + 1, again, 0, 0));
	cut_assert_operator(again.size(), >=, static_cast<size_t>(n));
	cut_assert_operator(again.front().first, <=, first + 1);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// The write-stall state is exported (write_stall_stats): the stopped / delayed
// flags, the cumulative stall micros, and per family the L0 file count and the
// cumulative delay / stop counts by cause. Read from DB properties, so the
// values are plain numbers and a quiet DB shows zeros.
namespace {
	bool stall_stat(const vector<pair<string, uint64_t> >& v, const string& name, uint64_t& out) {
		for (size_t i = 0; i < v.size(); i++) {
			if (v[i].first == name) {
				out = v[i].second;
				return true;
			}
		}
		return false;
	}
}

void test_write_stall_stats_are_exported() {
	const char dir[] = "tmp_rocksdb_write_stall_stats";
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 1, 2, 86400, 1024);
	cut_assert_equal_int(0, static_cast<int>(s->write_stall_stats().size()));	// closed: nothing
	cut_assert_equal_int(0, s->open());
	uint64_t v = 99;
	vector<pair<string, uint64_t> > st = s->write_stall_stats();
	const char* required[] = {
		"rocksdb_write_stopped", "rocksdb_write_delayed_rate_bytes", "rocksdb_write_stall_micros_total",
		"rocksdb_pending_compaction_bytes", "rocksdb_running_compactions", "rocksdb_running_flushes",
		"rocksdb_live_wal_bytes", "rocksdb_live_wal_files",
		"rocksdb_cf_default_l0_files", "rocksdb_cf_default_stall_delays_total", "rocksdb_cf_default_stall_stops_total",
		"rocksdb_cf_default_stall_l0_stops_total", "rocksdb_cf_default_stall_memtable_stops_total",
		"rocksdb_cf_default_stall_compaction_stops_total",
	};
	for (size_t i = 0; i < sizeof(required) / sizeof(required[0]); i++) {
		cut_assert_true(stall_stat(st, required[i], v), cut_message("%s missing", required[i]));
	}
	// quiet DB: not stopped, not delayed, no stall counted
	cut_assert_true(stall_stat(st, "rocksdb_write_stopped", v));
	cut_assert_equal_int(0, static_cast<int>(v));
	cut_assert_true(stall_stat(st, "rocksdb_cf_default_stall_stops_total", v));
	cut_assert_equal_int(0, static_cast<int>(v));
	// ~3 MB through a 1 MB memtable: flushes make L0 files (compaction may
	// merge some, so only that the count is read and a file was seen)
	const string value(1000, 'v');
	uint64_t max_l0 = 0;
	for (int i = 0; i < 3000; i++) {
		char key[32];
		snprintf(key, sizeof(key), "stall_%d", i);
		cut_assert_equal_int(0, storage_set_string(s, key, value));
		if (i % 100 == 0) {
			if (stall_stat(s->write_stall_stats(), "rocksdb_cf_default_l0_files", v) && v > max_l0) max_l0 = v;
		}
	}
	for (int i = 0; i < 50 && max_l0 == 0; i++) {
		usleep(100 * 1000);
		if (stall_stat(s->write_stall_stats(), "rocksdb_cf_default_l0_files", v) && v > max_l0) max_l0 = v;
	}
	cut_assert_operator(max_l0, >, static_cast<uint64_t>(0));
	// the live WAL stat is the *.log files of the data directory
	uint64_t live_stat = 0, live_files = 0;
	cut_assert_true(stall_stat(s->write_stall_stats(), "rocksdb_live_wal_bytes", live_stat));
	cut_assert_true(stall_stat(s->write_stall_stats(), "rocksdb_live_wal_files", live_files));
	cut_assert_operator(live_files, >=, static_cast<uint64_t>(1));
	cut_assert_operator(live_stat, >, static_cast<uint64_t>(0));
	{
		uint64_t b = 0, f = 0;
		cut_assert_true(s->live_wal_size(b, f));
		cut_assert_operator(f, >=, static_cast<uint64_t>(1));
	}
	// the counts only grow
	uint64_t a1 = 0, a2 = 0;
	cut_assert_true(stall_stat(s->write_stall_stats(), "rocksdb_write_stall_micros_total", a1));
	cut_assert_true(stall_stat(s->write_stall_stats(), "rocksdb_write_stall_micros_total", a2));
	cut_assert_operator(a2, >=, a1);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// WAL retention across an ordered handover (wal_pin.h, design 6th rev.):
// a marker outside the DB is read before DB::Open. With small WAL TTL /
// size caps and the WAL older than the TTL, a normal reopen purges the
// archived WAL (the control) and a pinned reopen keeps it.
namespace {
	storage_rocksdb* make_small_wal(const char* dir) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16,
			64, 2,
			1,      // wal_ttl_seconds
			1);     // wal_size_limit_mb
		s->set_max_total_wal_size_mb(1);
		return s;
	}

	// write ~4 MB so the live WAL switches files and the old ones are archived
	uint64_t fill_and_archive(storage_rocksdb* s, const char* pfx) {
		const uint64_t first = s->get_latest_sequence_number();
		const string value(1000, 'v');
		for (int i = 0; i < 4000; i++) {
			char key[48];
			snprintf(key, sizeof(key), "%s_%d", pfx, i);
			cut_assert_equal_int(0, storage_set_string(s, key, value));
		}
		usleep(500 * 1000);
		return first;
	}

	bool serves_from(storage_rocksdb* s, uint64_t first) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		if (s->get_updates_since(first, updates, 16, 1024 * 1024) != 0 || updates.empty()) {
			return false;
		}
		return updates.front().first <= first + 1;
	}
}

void test_wal_pin_decide() {
	wal_pin::pin p;
	string why;
	const uint64_t now = 1000000;
	cut_assert_equal_int(wal_pin::state_absent, wal_pin::decide(copy_fs::file_absent, "", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_error, "", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "garbage\n", now, 120000, p, why));
	// as read back by read_small_file_status (line end stripped): valid
	cut_assert_equal_int(wal_pin::state_valid, wal_pin::decide(copy_fs::file_present, "v1 h1 10 1060000", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "v1 h1\n10 1060000", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "v1 h1 10 2000000 x\n", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "v1 h/1 10 1060000\n", now, 120000, p, why));
	cut_assert_equal_int(wal_pin::state_valid, wal_pin::decide(copy_fs::file_present, "v1 h1 10 1060000\n", now, 120000, p, why));
	cut_assert_equal_string("h1", p.hid.c_str());
	cut_assert_equal_int(10, (int)p.seq);
	cut_assert_equal_int(wal_pin::state_expired, wal_pin::decide(copy_fs::file_present, "v1 h1 10 999999\n", now, 120000, p, why));
	// further ahead than twice the limit: not believed
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "v1 h1 10 1300000\n", now, 120000, p, why));
	// the clock could not be read
	cut_assert_equal_int(wal_pin::state_invalid, wal_pin::decide(copy_fs::file_present, "v1 h1 10 1060000\n", 0, 120000, p, why));
	wal_pin::pin q;
	q.hid = "hx:1";
	q.seq = 42;
	q.deadline_ms = 77;
	wal_pin::pin r;
	cut_assert_true(wal_pin::parse(wal_pin::serialize(q), r, why));
	cut_assert_equal_string("hx:1", r.hid.c_str());
}

void test_wal_pin_open_control_purges_archived_wal() {
	const char dir[] = "tmp_rocksdb_wal_pin_control";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "ctl");
	cut_assert_true(serves_from(s, first));
	s->close();
	sleep(3);
	cut_assert_equal_int(0, s->open());
	// no marker: the open's own cleanup purged the archive past the 1 s TTL
	cut_assert_false(serves_from(s, first));
	cut_assert_equal_string("none", s->get_wal_pin_status().state.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_wal_pin_open_keeps_archived_wal_and_release_purges() {
	const char dir[] = "tmp_rocksdb_wal_pin_kept";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "pin");
	string res;
	const uint64_t dl1 = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->wal_pin_set("h1", first, dl1, res));
	cut_assert_equal_string("pinned", res.c_str());
	cut_assert_equal_int(0, s->wal_pin_set("h1", first, dl1, res));
	cut_assert_equal_string("already", res.c_str());
	// the same hid with another sequence or another deadline is another pin
	// (review of f0171df, P2)
	cut_assert_equal_int(-1, s->wal_pin_set("h1", first + 1, dl1, res));
	cut_assert_equal_string("refused:different_pin", res.c_str());
	cut_assert_equal_int(-1, s->wal_pin_set("h1", first, dl1 + 1000, res));
	cut_assert_equal_string("refused:different_pin", res.c_str());
	cut_assert_equal_int((int)first, (int)s->get_wal_pin_status().seq);
	cut_assert_equal_int(-1, s->wal_pin_set("h2", first, wal_pin::now_ms() + 60000, res));
	// a crash: the process goes away with the marker on disk
	s->close();
	sleep(3);
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_true(w.protected_open);
	cut_assert_true(w.deletions_disabled);
	cut_assert_true(serves_from(s, first));
	// release: other handover refused, the right one released, then idempotent
	cut_assert_equal_int(-1, s->wal_pin_release("h2", res));
	cut_assert_equal_int(0, s->wal_pin_release("h1", res));
	cut_assert_equal_string("released", res.c_str());
	cut_assert_equal_int(0, s->wal_pin_release("h1", res));
	cut_assert_equal_string("already", res.c_str());
	struct stat sb;
	cut_assert_true(stat((string(dir) + "/WAL_PIN").c_str(), &sb) != 0);
	// this handle keeps every WAL file: flared purges by the configured TTL
	cut_assert_operator(s->wal_pin_tick(wal_pin::now_ms()), >, 0);
	cut_assert_false(serves_from(s, first));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_wal_pin_invalid_marker_fails_closed() {
	const char dir[] = "tmp_rocksdb_wal_pin_invalid";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "inv");
	s->close();
	cut_assert_equal_int(0, copy_fs::write_file_durable(dir, "WAL_PIN", "not a marker\n"));
	sleep(3);
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("invalid", w.state.c_str());
	cut_assert_true(w.protected_open);
	cut_assert_true(serves_from(s, first));
	string res;
	cut_assert_equal_int(-1, s->wal_pin_release("h1", res));
	cut_assert_equal_string("refused:invalid_marker", res.c_str());
	cut_assert_equal_int(-1, s->wal_pin_release_invalid("111", "222", res));
	cut_assert_equal_string("refused:boot_id", res.c_str());
	// the deadline tick never releases an invalid marker
	s->wal_pin_tick(wal_pin::now_ms() + 3600 * 1000);
	cut_assert_equal_string("invalid", s->get_wal_pin_status().state.c_str());
	cut_assert_equal_int(0, s->wal_pin_release_invalid("222", "222", res));
	cut_assert_equal_string("released", res.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_wal_pin_expired_marker_opens_normally() {
	const char dir[] = "tmp_rocksdb_wal_pin_expired";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	s->close();
	wal_pin::pin p;
	p.hid = "old";
	p.seq = 1;
	p.deadline_ms = wal_pin::now_ms() - 1000;
	cut_assert_equal_int(0, wal_pin::write(dir, p));
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("none", w.state.c_str());
	cut_assert_false(w.protected_open);
	struct stat sb;
	cut_assert_true(stat((string(dir) + "/WAL_PIN").c_str(), &sb) != 0);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of 2f6294a, P1-1: a release that fails at the unlink or at the
// directory fsync leaves the pin in force (state active, deletions still
// disabled) and S+1 still served; a later release completes it.
void test_wal_pin_release_failure_keeps_the_pin() {
	const char dir[] = "tmp_rocksdb_wal_pin_relfail";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "rf");
	string res;
	cut_assert_equal_int(0, s->wal_pin_set("hr", first, wal_pin::now_ms() + 60000, res));
	sleep(2);
	wal_pin::set_remove_fault_for_test(EIO, false);
	cut_assert_equal_int(-1, s->wal_pin_release("hr", res));
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_true(w.deletions_disabled);
	s->wal_pin_tick(wal_pin::now_ms());
	cut_assert_true(serves_from(s, first));
	// the unlink succeeded, the fsync after it failed: uncertain -> still pinned
	wal_pin::set_remove_fault_for_test(EIO, true);
	cut_assert_equal_int(-1, s->wal_pin_release("hr", res));
	w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_true(w.deletions_disabled);
	s->wal_pin_tick(wal_pin::now_ms());
	cut_assert_true(serves_from(s, first));
	wal_pin::set_remove_fault_for_test(0, false);
	cut_assert_equal_int(0, s->wal_pin_release("hr", res));
	cut_assert_equal_string("released", res.c_str());
	cut_assert_false(s->get_wal_pin_status().deletions_disabled);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of 4eb6974, P2: a release whose EnableFileDeletions fails keeps
// its disable; a pin set right after REUSES it (never stacks a second
// one), and the next release balances it — deletions end up enabled.
// The free-space floor (design 6th rev.): the tick releases a pin once the
// free space is below the floor (CRITICAL, floor_releases +1, deletions
// enabled again, reason "free space below the floor"); above the floor, or
// with no floor (the default -1 = half of an unset reserve = 0), it stays.
void test_wal_pin_free_space_floor_releases() {
	const char dir[] = "tmp_rocksdb_wal_pin_floor";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "fl");
	string res;
	// no floor: nothing is released by the tick
	cut_assert_equal_int(0, s->wal_pin_set("hf", first, wal_pin::now_ms() + 60000, res));
	s->wal_pin_tick(wal_pin::now_ms());
	cut_assert_equal_string("active", s->get_wal_pin_status().state.c_str());
	// a floor of 1 byte: the free space is above it
	s->set_wal_pin_floor_bytes(1);
	s->wal_pin_tick(wal_pin::now_ms());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_equal_int(0, (int)w.floor_releases);
	// a floor above any free space: released
	s->set_wal_pin_floor_bytes(INT64_MAX / 2);
	s->wal_pin_tick(wal_pin::now_ms());
	w = s->get_wal_pin_status();
	cut_assert_equal_string("none", w.state.c_str());
	cut_assert_equal_int(1, (int)w.floor_releases);
	cut_assert_equal_string("free space below the floor", w.reason.c_str());
	cut_assert_false(w.deletions_disabled);
	s->close();
	delete s;
}

// NOT_STORED is the version check's answer only: a versioned set at the
// same or an older version is NOT_STORED (rc 0), and a write RocksDB refused
// is an error (rc -1, op_set answers SERVER_ERROR). A cross-cluster forward
// and seed count NOT_STORED as a no-op, so a failed write must not look like
// one (before, a failed Put answered NOT_STORED too).
void test_set_not_stored_only_by_version_put_failure_is_error() {
	const char dir[] = "tmp_rocksdb_set_put_fault";
	storage_rocksdb* s = make_rocksdb(dir);
	const string value = "v";
	shared_byte data(new uint8_t[1]);
	data.get()[0] = 'v';
	storage::entry e;
	e.key = "k";
	e.size = value.size();
	e.data = data;
	e.version = 5;
	storage::result r;
	cut_assert_equal_int(0, s->set(e, r, 0));
	cut_assert_equal_int(storage::result_stored, r);
	e.version = 5;
	cut_assert_equal_int(0, s->set(e, r, 0));
	cut_assert_equal_int(storage::result_not_stored, r);
	e.version = 4;
	cut_assert_equal_int(0, s->set(e, r, 0));
	cut_assert_equal_int(storage::result_not_stored, r);

	storage_rocksdb::_test_put_fault = true;
	storage::entry f;
	f.key = "k2";
	f.size = value.size();
	f.data = data;
	f.version = 1;
	int rc = s->set(f, r, 0);
	storage_rocksdb::_test_put_fault = false;
	cut_assert_equal_int(-1, rc);
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k2", out));
	cut_assert_equal_int(0, s->set(f, r, 0));
	cut_assert_equal_int(storage::result_stored, r);
	drop_rocksdb(s, dir);
}

void test_wal_pin_failed_enable_then_new_pin_stays_balanced() {
	const char dir[] = "tmp_rocksdb_wal_pin_enfail";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	uint64_t base = 0, n = 0;
	cut_assert_true(s->file_deletion_disables(base));
	string res;
	cut_assert_equal_int(0, s->wal_pin_set("h1", 1, wal_pin::now_ms() + 60000, res));
	cut_assert_true(s->file_deletion_disables(n));
	cut_assert_true(n != base);
	storage_rocksdb::_test_enable_fault = true;
	cut_assert_equal_int(0, s->wal_pin_release("h1", res));
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("none", w.state.c_str());
	cut_assert_true(w.deletions_disabled);
	cut_assert_true(s->file_deletion_disables(n));
	cut_assert_true(n != base);
	// an immediate new pin, before any tick retried the enable: reused,
	// not stacked
	cut_assert_equal_int(0, s->wal_pin_set("h2", 2, wal_pin::now_ms() + 60000, res));
	cut_assert_equal_string("pinned", res.c_str());
	cut_assert_true(s->file_deletion_disables(n));
	cut_assert_true(n != base);
	storage_rocksdb::_test_enable_fault = false;
	cut_assert_equal_int(0, s->wal_pin_release("h2", res));
	w = s->get_wal_pin_status();
	cut_assert_false(w.deletions_disabled);
	// RocksDB itself: back to where it was before the pins (a second,
	// stacked disable would leave it disabled after the one enable)
	cut_assert_true(s->file_deletion_disables(n));
	cut_assert_equal_int((int)base, (int)n);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of 2f6294a, P1-2: a pin set while the archive purge of a released
// pin is running waits until the purge is over (same locks through the
// unlinks), and the new pin's S+1 is served afterwards.
namespace {
	struct purge_race {
		storage_rocksdb* s;
		uint64_t seq;
		std::atomic<bool> done;
		string res;
	};
	purge_race* g_race = NULL;
	bool g_set_returned_during_purge = false;

	void* race_set_pin(void* arg) {
		purge_race* r = static_cast<purge_race*>(arg);
		r->s->wal_pin_set("h-new", r->seq, wal_pin::now_ms() + 60000, r->res);
		r->done = true;
		return NULL;
	}

	pthread_t g_race_thread;
	void race_hook(storage_rocksdb*) {
		pthread_create(&g_race_thread, NULL, race_set_pin, g_race);
		usleep(300 * 1000);
		g_set_returned_during_purge = g_race->done.load();
	}
}

void test_wal_pin_purge_does_not_race_a_new_pin() {
	const char dir[] = "tmp_rocksdb_wal_pin_race";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "ra");
	string res;
	cut_assert_equal_int(0, s->wal_pin_set("h-old", first, wal_pin::now_ms() + 60000, res));
	s->close();
	sleep(2);
	cut_assert_equal_int(0, s->open());		// a protected open (marker present)
	cut_assert_true(s->get_wal_pin_status().protected_open);
	cut_assert_equal_int(0, s->wal_pin_release("h-old", res));
	purge_race r;
	r.s = s;
	r.seq = s->get_latest_sequence_number();
	r.done.store(false);
	g_race = &r;
	g_set_returned_during_purge = false;
	storage_rocksdb::_test_hook_wal_purge_decided = race_hook;
	s->wal_pin_tick(wal_pin::now_ms());
	storage_rocksdb::_test_hook_wal_purge_decided = NULL;
	pthread_join(g_race_thread, NULL);
	g_race = NULL;
	// the set did not slip in between the purge decision and its unlinks
	cut_assert_false(g_set_returned_during_purge);
	cut_assert_equal_string("pinned", r.res.c_str());
	cut_assert_equal_string("active", s->get_wal_pin_status().state.c_str());
	// the new pin's range is served after more writes and a tick
	fill_and_archive(s, "rb");
	s->wal_pin_tick(wal_pin::now_ms());
	cut_assert_true(serves_from(s, r.seq));
	s->wal_pin_release("h-new", res);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of ef2f35a, P1: concurrent first prepares of one hid mint ONE
// tuple (read, compare and persist under one exclusive section)
namespace {
	struct prep_race {
		storage_rocksdb* s;
		pthread_barrier_t* bar;
		storage_rocksdb::pending_history out;
		string res;
		int rc;
	};
	void* prep_race_run(void* arg) {
		prep_race* r = static_cast<prep_race*>(arg);
		pthread_barrier_wait(r->bar);
		r->rc = r->s->history_promote_prepare("p0-race", 0, "me:12121", 999999999999ULL, r->out, r->res);
		return NULL;
	}
}

void test_history_promote_prepare_concurrent_first_requests_mint_one_tuple() {
	const char dir[] = "tmp_rocksdb_history_prep_race";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const int n = 6;
	pthread_barrier_t bar;
	pthread_barrier_init(&bar, NULL, n);
	prep_race rs[n];
	pthread_t th[n];
	for (int i = 0; i < n; i++) {
		rs[i].s = s;
		rs[i].bar = &bar;
		rs[i].rc = -2;
		pthread_create(&th[i], NULL, prep_race_run, &rs[i]);
	}
	for (int i = 0; i < n; i++) {
		pthread_join(th[i], NULL);
	}
	pthread_barrier_destroy(&bar);
	int prepared = 0;
	for (int i = 0; i < n; i++) {
		cut_assert_equal_int(0, rs[i].rc);
		if (rs[i].res == "prepared") prepared++;
		cut_assert_equal_string(rs[0].out.to_epoch.c_str(), rs[i].out.to_epoch.c_str());
		cut_assert_equal_string(rs[0].out.master_id.c_str(), rs[i].out.master_id.c_str());
		cut_assert_equal_int((int)rs[0].out.seq, (int)rs[i].out.seq);
	}
	cut_assert_equal_int(1, prepared);
	storage_rocksdb::pending_history p;
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_string(rs[0].out.to_epoch.c_str(), p.to_epoch.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of ef2f35a, P2: the successor's idempotence covers the request;
// an unreadable pending record is never "already" (fail closed)
void test_history_promote_prepare_other_request_refused_and_unreadable_fails_closed() {
	const char dir[] = "tmp_rocksdb_history_prep_neg";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::pending_history out;
	string res;
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-x", 0, "me:12121", dl, out, res));
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-x", 1, "me:12121", dl, out, res));
	cut_assert_equal_string("refused:different_tuple", res.c_str());
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-x", 0, "other:12121", dl, out, res));
	cut_assert_equal_string("refused:different_tuple", res.c_str());
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-x", 0, "me:12121", dl + 1, out, res));
	cut_assert_equal_string("refused:different_tuple", res.c_str());
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-y", 0, "me:12121", dl, out, res));
	cut_assert_equal_string("refused:another_pending", res.c_str());
	cut_assert_equal_int(0, s->history_promote_prepare("p0-x", 0, "me:12121", dl, out, res));
	cut_assert_equal_string("already", res.c_str());
	// a read error: no "already", no new tuple, no discard reported
	storage_rocksdb::_test_pending_read_fault = true;
	cut_assert_equal_int(-1, s->history_discard("p0-x", "test", res));
	cut_assert_equal_string("failed:pending_unreadable", res.c_str());
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-x", 0, "me:12121", dl, out, res));
	cut_assert_equal_string("refused:pending_unreadable", res.c_str());
	storage_rocksdb::pending_history in = out;
	in.hid = "p0-z";
	cut_assert_equal_int(-1, s->history_replica_prepare(in, s->get_incarnation(), res));
	cut_assert_equal_string("refused:pending_unreadable", res.c_str());
	storage_rocksdb::_test_pending_read_fault = false;
	// the record is still there and is discarded once readable
	storage_rocksdb::pending_history p;
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_int(0, s->history_discard("p0-x", "test", res));
	cut_assert_equal_string("discarded", res.c_str());
	cut_assert_equal_int(0, s->history_discard("p0-x", "test", res));
	cut_assert_equal_string("already", res.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of f0171df (A1 / A2), P2: a successor commit against a WAL pin of
// the same hid but another sequence refuses and commits nothing
void test_history_commit_refuses_a_pin_of_another_sequence() {
	const char dir[] = "tmp_rocksdb_history_pin_seq";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	const string e0 = s->get_source_epoch();
	storage_rocksdb::pending_history out;
	string res;
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-pin", 0, "me:12121", dl, out, res));
	// a pin of the same hid already holds ANOTHER position
	cut_assert_equal_int(0, s->wal_pin_set("p0-pin", out.seq + 5, wal_pin::now_ms() + 60000, res));
	cut_assert_equal_int(-1, s->history_commit("p0-pin", res));
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	storage_rocksdb::pending_history p;
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_int((int)out.seq + 5, (int)s->get_wal_pin_status().seq);
	s->wal_pin_release("p0-pin", res);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// review of 2de21f2 (A1 / A2), P1: the successor's commit pins the WAL
// (marker durable) and crashes before the history commit; after a reopen
// the same commit retry finds the same pin (the requested deadline is in
// the marker), commits, and S+1 is still served
void test_history_commit_retry_after_crash_between_pin_and_commit() {
	const char dir[] = "tmp_rocksdb_history_pin_crash";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const uint64_t first = fill_and_archive(s, "pc");
	storage_rocksdb::pending_history out;
	string res;
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-crash", 0, "me:12121", dl, out, res));
	cut_assert_equal_int(0, s->history_arm("p0-crash", 7, res));
	// what history_commit does first: pin S with the requested deadline
	// (the cap makes the stored deadline differ from it)
	cut_assert_equal_int(0, s->wal_pin_set("p0-crash", out.seq, out.deadline_ms + 120000, res));
	cut_assert_equal_string("pinned", res.c_str());
	// the crash: the process goes away before the history commit
	s->close();
	sleep(2);
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_equal_int((int)out.seq, (int)w.seq);
	// the same retry: recognised as the same pin, the commit completes
	cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 7));
	cut_assert_equal_string(out.to_epoch.c_str(), s->get_source_epoch().c_str());
	storage_rocksdb::pending_history p;
	cut_assert_false(s->get_pending_history(p));
	cut_assert_equal_string("active", s->get_wal_pin_status().state.c_str());
	cut_assert_true(serves_from(s, first));
	s->wal_pin_release("p0-crash", res);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// {{{ F1 (docs/design-wal-standby-chain.md): the continuation record
namespace {
// the keys of every Put in a batch
class f1_keys_handler : public rocksdb::WriteBatch::Handler {
public:
	vector<string> keys;
	rocksdb::Status PutCF(uint32_t, const rocksdb::Slice& k, const rocksdb::Slice&) override {
		keys.push_back(k.ToString());
		return rocksdb::Status::OK();
	}
	rocksdb::Status DeleteCF(uint32_t, const rocksdb::Slice& k) override {
		keys.push_back("-" + k.ToString());
		return rocksdb::Status::OK();
	}
	bool has(const string& k) const {
		for (size_t i = 0; i < keys.size(); i++) {
			if (keys[i] == k) {
				return true;
			}
		}
		return false;
	}
};

storage_rocksdb::continuation_input f1_input(storage_rocksdb* s, uint64_t last) {
	storage_rocksdb::continuation_input ci;
	ci.old_last_lsn = last;
	ci.left_master_id = s->get_master_id();
	ci.left_incarnation = "OLDINC";
	ci.leader_epoch = 3;
	return ci;
}

// prepare + arm + promotion commit of a successor whose follow cursor is `cursor`
// (the old master's last LSN is `last`); the record text, "" when none
string f1_commit(storage_rocksdb* s, const char* hid, uint64_t cursor, const storage_rocksdb::continuation_input* ci,
		storage_rocksdb::pending_history& out) {
	string res;
	cut_assert_equal_int(0, s->set_repl_last_lsn(cursor));
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare(hid, 0, "me:12121", dl, out, res, ci));
	cut_assert_equal_int(0, s->history_arm(hid, 7, res));
	cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 7));
	string r = s->get_continuation_record();
	s->wal_pin_release(hid, res);
	return r;
}
}	// namespace

void test_f1_pending_continuation_tail_roundtrip() {
	storage_rocksdb::pending_history p;
	p.role = "successor";
	p.hid = "p0-a1-9";
	p.successor = "me:12121";
	p.from_epoch = "E1";
	p.to_epoch = "E2";
	p.master_id = "M1";
	p.deadline_ms = 99;
	p.incarnation = "I";
	p.armed_version = 4;
	// the old 12-item form is read, and has no fence evidence
	storage_rocksdb::pending_history q;
	cut_assert_true(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(p), q));
	cut_assert_false(q.has_continuation);
	p.has_continuation = true;
	p.old_last_lsn = 42;
	p.left_master_id = "M1";
	p.left_incarnation = "OLD";
	p.leader_epoch = 3;
	p.caught_up_at_prepare = true;
	cut_assert_true(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(p), q));
	cut_assert_true(q.has_continuation);
	cut_assert_equal_int(42, (int)q.old_last_lsn);
	cut_assert_equal_string("OLD", q.left_incarnation.c_str());
	cut_assert_equal_int(3, (int)q.leader_epoch);
	cut_assert_true(q.caught_up_at_prepare);
	// the tail is all or nothing and well formed
	const string good = storage_rocksdb::serialize_pending(p);
	cut_assert_false(storage_rocksdb::parse_pending(good + " 9", q));
	cut_assert_false(storage_rocksdb::parse_pending(good.substr(0, good.rfind(' ')), q));
	cut_assert_false(storage_rocksdb::parse_pending(good.substr(0, good.rfind(' ')) + " 2", q));
	p.leader_epoch = 0;
	cut_assert_false(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(p), q));
	// a replica never carries it
	p.leader_epoch = 3;
	p.role = "replica";
	cut_assert_false(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(p), q));
}

void test_f1_continuation_record_roundtrip_and_strict_parse() {
	storage_rocksdb::continuation_record r;
	r.hid = "p0-a1-9";
	r.from_epoch = "E1";
	r.to_epoch = "E2";
	r.seq = 500;
	r.left_master_id = "M1";
	r.left_incarnation = "I1";
	r.master_id = "M2";
	r.incarnation = "I2";
	r.old_last_lsn = 42;
	r.caught_up = true;
	r.leader_epoch = 3;
	r.map_version = 7;
	storage_rocksdb::continuation_record q;
	cut_assert_true(storage_rocksdb::parse_continuation(storage_rocksdb::serialize_continuation(r), q));
	cut_assert_equal_string(storage_rocksdb::serialize_continuation(r).c_str(), storage_rocksdb::serialize_continuation(q).c_str());
	cut_assert_false(storage_rocksdb::parse_continuation(storage_rocksdb::serialize_continuation(r) + " x", q));
	cut_assert_false(storage_rocksdb::parse_continuation("v2 a b", q));
	// the follower's own copy carries its incarnation
	r.follower_incarnation = "F9";
	cut_assert_true(storage_rocksdb::parse_continuation(storage_rocksdb::serialize_continuation(r, true), q, true));
	cut_assert_equal_string("F9", q.follower_incarnation.c_str());
	cut_assert_false(storage_rocksdb::parse_continuation(storage_rocksdb::serialize_continuation(r, true), q, false));
}

void test_f1_successor_commit_writes_the_record_in_the_commit_batch() {
	const char dir[] = "tmp_rocksdb_f1_commit";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	const string e0 = s->get_source_epoch();
	const storage_rocksdb::continuation_input ci = f1_input(s, 42);
	storage_rocksdb::pending_history out;
	string res;
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->set_repl_last_lsn(42));
	cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, out, res, &ci));
	cut_assert_equal_string("prepared", res.c_str());
	// nothing is written by the prepare
	cut_assert_equal_string("", s->get_continuation_record().c_str());
	storage_rocksdb::continuation_probe_result pr;
	cut_assert_equal_int(0, s->continuation_probe(e0, pr));
	cut_assert_false(pr.has_record);
	cut_assert_equal_string("absent", pr.why.c_str());
	// the same request again is "already"; another fence evidence is a different tuple
	storage_rocksdb::pending_history again;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, again, res, &ci));
	cut_assert_equal_string("already", res.c_str());
	storage_rocksdb::continuation_input other = ci;
	other.old_last_lsn = 43;
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, again, res, &other));
	cut_assert_equal_string("refused:different_tuple", res.c_str());
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, again, res, NULL));
	storage_rocksdb::continuation_input bad = ci;
	bad.leader_epoch = 0;
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl, again, res, &bad));
	cut_assert_equal_string("refused:bad_continuation_args", res.c_str());
	cut_assert_equal_int(0, s->history_arm("p0-a1-9", 7, res));
	cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 7));
	s->wal_pin_release("p0-a1-9", res);

	storage_rocksdb::continuation_record rec;
	cut_assert_true(storage_rocksdb::parse_continuation(s->get_continuation_record(), rec));
	cut_assert_equal_string("p0-a1-9", rec.hid.c_str());
	cut_assert_equal_string(e0.c_str(), rec.from_epoch.c_str());
	cut_assert_equal_string(s->get_source_epoch().c_str(), rec.to_epoch.c_str());
	cut_assert_equal_string(out.to_epoch.c_str(), rec.to_epoch.c_str());
	cut_assert_equal_int((int)out.seq, (int)rec.seq);
	cut_assert_equal_string(ci.left_master_id.c_str(), rec.left_master_id.c_str());
	cut_assert_equal_string("OLDINC", rec.left_incarnation.c_str());
	cut_assert_equal_string(s->get_master_id().c_str(), rec.master_id.c_str());
	cut_assert_equal_string(s->get_incarnation().c_str(), rec.incarnation.c_str());
	cut_assert_equal_int(42, (int)rec.old_last_lsn);
	cut_assert_true(rec.caught_up);
	cut_assert_equal_int(3, (int)rec.leader_epoch);
	cut_assert_equal_int(7, (int)rec.map_version);

	// ONE batch: the epoch, its reason and the record are written together
	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	bool more = false;
	cut_assert_equal_int(0, s->get_updates_since(out.seq, updates, 0, 0, &more, out.seq));
	bool together = false;
	for (size_t i = 0; i < updates.size(); i++) {
		f1_keys_handler h;
		updates[i].second.Iterate(&h);
		if (h.has(storage_rocksdb::kReplContinuationKey)) {
			together = h.has(storage_rocksdb::kReplSourceEpochKey) && h.has(storage_rocksdb::kReplSourceEpochReasonKey)
				&& h.has(storage_rocksdb::kReplMasterIdKey);
		}
	}
	cut_assert_true(together);

	// the probe: this record, bound to the asked epoch and this copy; the first batch above S is S+1
	cut_assert_equal_int(0, s->continuation_probe(e0, pr));
	cut_assert_true(pr.has_record);
	cut_assert_equal_string(s->get_source_epoch().c_str(), pr.epoch.c_str());
	cut_assert_true(pr.next_known);
	cut_assert_equal_int((int)(out.seq + 1), (int)pr.next_base);
	cut_assert_equal_int(0, s->continuation_probe("another-epoch", pr));
	cut_assert_false(pr.has_record);
	cut_assert_equal_string("other_from_epoch", pr.why.c_str());
	cut_assert_equal_int(-1, s->continuation_probe("", pr));
	cut_assert_equal_int(-1, s->continuation_probe("-", pr));

	// durable: the record and the epoch survive a restart together
	s->close();
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, s->continuation_probe(e0, pr));
	cut_assert_true(pr.has_record);
	cut_assert_equal_string(rec.to_epoch.c_str(), s->get_source_epoch().c_str());

	// a later epoch change (here: another continuation without a record) makes it stale
	storage_rocksdb::pending_history out2;
	const string r2 = f1_commit(s, "p0-a2-9", 5, NULL, out2);
	cut_assert_equal_string(pr.record.c_str(), r2.c_str());
	cut_assert_equal_int(0, s->continuation_probe(e0, pr));
	cut_assert_false(pr.has_record);
	cut_assert_equal_string("stale", pr.why.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_f1_caught_up_is_decided_by_the_successors_own_cursor() {
	const char dir[] = "tmp_rocksdb_f1_caught_up";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	storage_rocksdb::continuation_record rec;
	storage_rocksdb::pending_history out;
	// the cursor is the old master's last LSN: caught up
	storage_rocksdb::continuation_input ci = f1_input(s, 42);
	cut_assert_true(storage_rocksdb::parse_continuation(f1_commit(s, "p0-a1-1", 42, &ci, out), rec));
	cut_assert_true(rec.caught_up);
	// behind at the prepare: the commit still happens (the replicas continue), the record says no
	ci = f1_input(s, 50);
	cut_assert_true(storage_rocksdb::parse_continuation(f1_commit(s, "p0-a1-2", 42, &ci, out), rec));
	cut_assert_false(rec.caught_up);
	cut_assert_equal_int(50, (int)rec.old_last_lsn);
	// another lineage than the one the old master had: no
	ci = f1_input(s, 42);
	ci.left_master_id = "SOMEONE-ELSE";
	cut_assert_true(storage_rocksdb::parse_continuation(f1_commit(s, "p0-a1-3", 42, &ci, out), rec));
	cut_assert_false(rec.caught_up);
	// the cursor moved between the prepare and the commit: no, whatever the prepare saw
	ci = f1_input(s, 42);
	string res;
	cut_assert_equal_int(0, s->set_repl_last_lsn(42));
	const uint64_t dl = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-4", 0, "me:12121", dl, out, res, &ci));
	storage_rocksdb::pending_history pend;
	cut_assert_true(s->get_pending_history(pend));
	cut_assert_true(pend.caught_up_at_prepare);
	cut_assert_equal_int(0, s->set_repl_last_lsn(41));
	cut_assert_equal_int(0, s->history_arm("p0-a1-4", 7, res));
	cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 7));
	s->wal_pin_release("p0-a1-4", res);
	cut_assert_true(storage_rocksdb::parse_continuation(s->get_continuation_record(), rec));
	cut_assert_false(rec.caught_up);
	// no fence evidence passed: the commit is the old continuation, no record is written
	cut_assert_equal_int(0, s->set_repl_last_lsn(42));
	const string before = s->get_continuation_record();
	cut_assert_equal_string(before.c_str(), f1_commit(s, "p0-a1-5", 42, NULL, out).c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_f1_standby_switch_is_one_batch_and_refuses_what_it_cannot_prove() {
	const char dir[] = "tmp_rocksdb_f1_standby";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(0, s->set_repl_last_lsn(42));
	const string e0 = s->get_source_epoch();
	const string m0 = s->get_master_id();
	const string inc0 = s->get_incarnation();
	storage_rocksdb::standby_chain_expect e;
	e.epoch = e0;
	e.master_id = m0;
	e.local_incarnation = inc0;
	e.cursor = 42;
	storage_rocksdb::continuation_record rec;
	rec.hid = "p0-a1-9";
	rec.from_epoch = e0;
	rec.to_epoch = "E-NEW";
	rec.seq = 500;
	rec.left_master_id = m0;
	rec.left_incarnation = "SRC-INC";
	rec.master_id = "M-NEW";
	rec.incarnation = "N-INC";
	rec.old_last_lsn = 42;
	rec.caught_up = true;
	rec.leader_epoch = 3;
	rec.map_version = 7;
	string res;
	// every refusal changes nothing
	storage_rocksdb::continuation_record bad = rec;
	bad.caught_up = false;
	cut_assert_equal_int(-1, s->standby_continue_chain(e, bad, res));
	bad = rec;
	bad.old_last_lsn = 41;
	cut_assert_equal_int(-1, s->standby_continue_chain(e, bad, res));
	bad = rec;
	bad.from_epoch = "other";
	cut_assert_equal_int(-1, s->standby_continue_chain(e, bad, res));
	bad = rec;
	bad.left_master_id = "other";
	cut_assert_equal_int(-1, s->standby_continue_chain(e, bad, res));
	bad = rec;
	bad.to_epoch = e0;
	cut_assert_equal_int(-1, s->standby_continue_chain(e, bad, res));
	storage_rocksdb::standby_chain_expect ex = e;
	ex.local_incarnation = "another-copy";
	cut_assert_equal_int(-1, s->standby_continue_chain(ex, rec, res));
	cut_assert_equal_string("refused:identity", res.c_str());
	ex = e;
	ex.cursor = 43;
	storage_rocksdb::continuation_record at43 = rec;
	at43.old_last_lsn = 43;
	cut_assert_equal_int(-1, s->standby_continue_chain(ex, at43, res));
	cut_assert_equal_string("refused:cursor", res.c_str());
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	cut_assert_equal_int(42, (int)s->get_repl_last_lsn());
	cut_assert_equal_string("", s->get_standby_continuation().c_str());

	cut_assert_equal_int(0, s->standby_continue_chain(e, rec, res));
	cut_assert_equal_string("continued", res.c_str());
	cut_assert_equal_string("E-NEW", s->get_source_epoch().c_str());
	cut_assert_equal_string("continued", s->get_source_epoch_reason().c_str());
	cut_assert_equal_string("M-NEW", s->get_master_id().c_str());
	cut_assert_equal_int(500, (int)s->get_repl_last_lsn());
	cut_assert_equal_string(e0.c_str(), s->get_superseded_epoch().c_str());
	cut_assert_equal_string(inc0.c_str(), s->get_incarnation().c_str());
	storage_rocksdb::continuation_record own;
	cut_assert_true(storage_rocksdb::parse_continuation(s->get_standby_continuation(), own, true));
	cut_assert_equal_string(inc0.c_str(), own.follower_incarnation.c_str());
	// the same switch again finds the chain already moved: refused, nothing applied twice
	cut_assert_equal_int(-1, s->standby_continue_chain(e, rec, res));
	cut_assert_equal_string("refused:identity", res.c_str());
	// all of it is durable
	s->close();
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_string("E-NEW", s->get_source_epoch().c_str());
	cut_assert_equal_string("M-NEW", s->get_master_id().c_str());
	cut_assert_equal_int(500, (int)s->get_repl_last_lsn());
	cut_assert_true(storage_rocksdb::parse_continuation(s->get_standby_continuation(), own, true));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}
// }}}

// History continuation (design 6th rev. §4-3..6): pending -> commit.
void test_history_replica_prepare_commit_is_atomic_and_survives_restart() {
	const char dir[] = "tmp_rocksdb_history_replica";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string mid0 = s->get_master_id();
	const uint64_t cursor0 = s->get_repl_last_lsn();
	storage_rocksdb::pending_history in;
	in.hid = "p0-a1-1";
	in.partition = 0;
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:newepoch";
	in.seq = 4242;
	in.master_id = "new-master-id";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	// another epoch / another copy is refused; nothing is written
	storage_rocksdb::pending_history bad = in;
	bad.from_epoch = "1:other";
	cut_assert_equal_int(-1, s->history_replica_prepare(bad, inc, res));
	cut_assert_equal_string("refused:epoch", res.c_str());
	cut_assert_equal_int(-1, s->history_replica_prepare(in, "other-incarnation", res));
	cut_assert_equal_string("refused:incarnation", res.c_str());
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_equal_string("prepared", res.c_str());
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_equal_string("already", res.c_str());
	// prepared only: nothing active changed
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	cut_assert_equal_string(mid0.c_str(), s->get_master_id().c_str());
	cut_assert_equal_int((int)cursor0, (int)s->get_repl_last_lsn());
	// a restart keeps the pending record
	s->close();
	cut_assert_equal_int(0, s->open());
	storage_rocksdb::pending_history p;
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_string("replica", p.role.c_str());
	// not armed: a map naming the successor does not commit
	cut_assert_equal_int(0, s->history_on_map(0, "succ:12121", "me:12121", 77));
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_int(0, s->history_arm("p0-a1-1", 77, res));
	cut_assert_equal_string("armed", res.c_str());
	cut_assert_equal_int(0, s->history_arm("p0-a1-1", 77, res));
	cut_assert_equal_string("already", res.c_str());
	// an uncommitted arm for another version is replaced (the operator arms
	// again for the version it really publishes when its send was skipped):
	// the map of the old version no longer commits
	cut_assert_equal_int(0, s->history_arm("p0-a1-1", 78, res));
	cut_assert_equal_string("armed", res.c_str());
	cut_assert_equal_int(0, s->history_on_map(0, "succ:12121", "me:12121", 77));
	cut_assert_true(s->get_pending_history(p));
	cut_assert_equal_int(0, s->history_arm("p0-a1-1", 77, res));
	cut_assert_equal_string("armed", res.c_str());
	cut_assert_equal_int(0, s->history_on_map(0, "succ:12121", "me:12121", 78));
	cut_assert_true(s->get_pending_history(p));
	// another map version, or this node being the successor: no commit
	cut_assert_equal_int(0, s->history_on_map(0, "succ:12121", "me:12121", 76));
	cut_assert_equal_int(0, s->history_on_map(0, "succ:12121", "succ:12121", 77));
	cut_assert_true(s->get_pending_history(p));
	// the armed map naming the prepared successor commits it in one batch
	cut_assert_equal_int(1, s->history_on_map(0, "succ:12121", "me:12121", 77));
	cut_assert_equal_string("99:newepoch", s->get_source_epoch().c_str());
	cut_assert_equal_string("new-master-id", s->get_master_id().c_str());
	cut_assert_equal_int(4242, (int)s->get_repl_last_lsn());
	cut_assert_equal_string("new-master-id", s->get_rebuilt_from_master_id().c_str());
	cut_assert_false(s->get_pending_history(p));
	// committed: no arm (for any version) can make it commit again
	cut_assert_equal_int(-1, s->history_arm("p0-a1-1", 79, res));
	cut_assert_equal_string("refused:no_pending", res.c_str());
	// and it is durable
	s->close();
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_string("99:newepoch", s->get_source_epoch().c_str());
	cut_assert_equal_int(4242, (int)s->get_repl_last_lsn());
	// the user data is untouched
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("v", out.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_history_replica_discards_on_another_master_and_waits_without_one() {
	const char dir[] = "tmp_rocksdb_history_discard";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const string e0 = s->get_source_epoch();
	storage_rocksdb::pending_history in;
	in.hid = "p0-a1-2";
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:x";
	in.seq = 7;
	in.master_id = "m";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	cut_assert_equal_int(0, s->history_replica_prepare(in, s->get_incarnation(), res));
	storage_rocksdb::pending_history p;
	// no master (the demote map) or another partition: kept
	cut_assert_equal_int(0, s->history_on_map(0, "", "me:12121", 5));
	cut_assert_equal_int(0, s->history_on_map(1, "succ:12121", "me:12121", 5));
	cut_assert_true(s->get_pending_history(p));
	// a different tuple under the same hid is not "already"
	storage_rocksdb::pending_history other = in;
	other.seq = 8;
	cut_assert_equal_int(-1, s->history_replica_prepare(other, s->get_incarnation(), res));
	cut_assert_equal_string("refused:different_tuple", res.c_str());
	// the old master again (the rollback map): dropped, nothing changed
	cut_assert_equal_int(0, s->history_on_map(0, "old:12121", "me:12121", 6));
	cut_assert_false(s->get_pending_history(p));
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	// a deadline that passed: dropped by the tick
	in.hid = "p0-a1-3";
	in.deadline_ms = wal_pin::now_ms() + 1;
	cut_assert_equal_int(0, s->history_replica_prepare(in, s->get_incarnation(), res));
	s->wal_pin_tick(wal_pin::now_ms() + 1000);
	cut_assert_false(s->get_pending_history(p));
	// a commit after the discard (a stale caller) finds nothing to activate
	cut_assert_equal_int(-1, s->history_commit("p0-a1-3", res));
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	// a record whose deadline passed is never committed, even before the tick drops it
	in.hid = "p0-a1-4";
	in.deadline_ms = wal_pin::now_ms() + 300;
	cut_assert_equal_int(0, s->history_replica_prepare(in, s->get_incarnation(), res));
	cut_assert_equal_int(0, s->history_arm("p0-a1-4", 9, res));
	usleep(400 * 1000);
	cut_assert_equal_int(-1, s->history_commit("p0-a1-4", res));
	cut_assert_equal_string("refused:deadline", res.c_str());
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_history_successor_prepare_commit_at_promotion_pins_wal() {
	const char dir[] = "tmp_rocksdb_history_successor";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	const string e0 = s->get_source_epoch();
	const string mid0 = s->get_master_id();
	storage_rocksdb::pending_history out, again;
	string res;
	const uint64_t dl9 = wal_pin::now_ms() + 60000;
	cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl9, out, res));
	cut_assert_equal_string("prepared", res.c_str());
	cut_assert_equal_string(e0.c_str(), out.from_epoch.c_str());
	cut_assert_true(out.to_epoch != e0);
	// the cursor is not ahead of the own sequence: the master_id is kept
	cut_assert_equal_string(mid0.c_str(), out.master_id.c_str());
	// idempotent: the same values again
	// the SAME request again (every field equal, deadline included)
	cut_assert_equal_int(0, s->history_promote_prepare("p0-a1-9", 0, "me:12121", dl9, again, res));
	cut_assert_equal_string("already", res.c_str());
	cut_assert_equal_string(out.to_epoch.c_str(), again.to_epoch.c_str());
	cut_assert_equal_int((int)out.seq, (int)again.seq);
	// another handover is refused while one is pending
	cut_assert_equal_int(-1, s->history_promote_prepare("p0-a2-9", 0, "me:12121", wal_pin::now_ms() + 60000, again, res));
	// nothing active changed before the promotion
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	// not armed / another node / another map version: an ordinary promotion
	cut_assert_equal_int(0, s->history_on_promotion(0, "me:12121", 41));
	cut_assert_equal_int(0, s->history_arm("p0-a1-9", 41, res));
	cut_assert_equal_int(0, s->history_on_promotion(0, "other:12121", 41));
	cut_assert_equal_int(0, s->history_on_promotion(0, "me:12121", 40));
	cut_assert_equal_int(0, s->history_on_promotion(1, "me:12121", 41));
	cut_assert_equal_string(e0.c_str(), s->get_source_epoch().c_str());
	cut_assert_equal_int(1, s->history_on_promotion(0, "me:12121", 41));
	cut_assert_equal_string(out.to_epoch.c_str(), s->get_source_epoch().c_str());
	storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
	cut_assert_equal_string("active", w.state.c_str());
	cut_assert_equal_string("p0-a1-9", w.hid.c_str());
	cut_assert_equal_int((int)out.seq, (int)w.seq);
	storage_rocksdb::pending_history p;
	cut_assert_false(s->get_pending_history(p));
	// a second promotion call finds nothing to commit
	cut_assert_equal_int(0, s->history_on_promotion(0, "me:12121", 41));
	s->wal_pin_release("p0-a1-9", res);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// History continuation (design 6th rev. §8-3): the meta family is kept
// across a commit; its rows of the previous epoch are absent for every
// decision and the tombstone GC drops them whatever their label (a label
// of another sequence space is not compared with the new cursor).
void test_history_commit_keeps_meta_and_gc_drops_old_epoch_rows() {
	const char dir[] = "tmp_rocksdb_history_meta";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	storage::entry d1; d1.key = "gone";
	s->apply_forwarded_change(e0, inc, 900000, d1, true);   // a tombstone far above any cursor
	uint64_t n = 0;
	string why;
	cut_assert_equal_int(0, s->count_repl_tombstones(n, why));
	cut_assert_equal_int(1, (int)n);
	// with the old epoch its label is above the cursor: kept by the GC
	s->collect_tombstones(256);
	cut_assert_equal_int(0, s->count_repl_tombstones(n, why));
	cut_assert_equal_int(1, (int)n);
	storage_rocksdb::pending_history in;
	in.hid = "p0-a1-meta";
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:meta";
	in.seq = 5;
	in.master_id = "m";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_equal_int(0, s->history_arm("p0-a1-meta", 3, res));
	cut_assert_equal_int(1, s->history_on_map(0, "succ:12121", "me:12121", 3));
	// committed: the row is still there (the family was not dropped) ...
	cut_assert_equal_int(0, s->count_repl_tombstones(n, why));
	cut_assert_equal_int(1, (int)n);
	// ... a change of the new epoch is decided without it ...
	storage::entry p1;
	p1.key = "gone";
	p1.flag = 0;
	p1.expire = 0;
	p1.version = 1;
	p1.size = 4;
	shared_byte pd(new uint8_t[4]);
	memcpy(pd.get(), "back", 4);
	p1.data = pd;
	cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change("99:meta", s->get_incarnation(), 6, p1, false));
	// ... and the old-epoch rows go at the next collection
	storage::entry d2; d2.key = "other";
	s->apply_forwarded_change(e0, inc, 900001, d2, true);    // refused: another epoch, writes nothing
	s->collect_tombstones(256);
	cut_assert_equal_int(0, s->count_repl_tombstones(n, why));
	cut_assert_equal_int(0, (int)n);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

namespace {
	storage::entry val_entry(const string& key, const string& v, uint64_t version) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = 0;
		e.version = version;
		e.size = v.size();
		shared_byte d(new uint8_t[v.size()]);
		memcpy(d.get(), v.data(), v.size());
		e.data = d;
		return e;
	}
}

// Design §7 (negative): old-epoch forwards that reach a replica AFTER its
// commit of the continued history, in reverse order (the delete first, then
// the set it came after) — both refused, the data unchanged. Before the
// commit the same old-epoch forward applies (the refusal is the commit's).
void test_history_old_epoch_forwards_after_commit_refused_in_reverse_order() {
	const char dir[] = "tmp_rocksdb_history_reverse";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	// control: before the commit an old-epoch forward is applied
	storage::entry pre = val_entry("k2", "pre", 1);
	cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, 900000, pre, false));
	storage_rocksdb::pending_history in;
	in.hid = "p0-a1-9";
	in.partition = 0;
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:reverse";
	in.seq = 4242;
	in.master_id = "new-master-id";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_equal_int(0, s->history_arm("p0-a1-9", 77, res));
	cut_assert_equal_int(1, s->history_on_map(0, "succ:12121", "me:12121", 77));
	cut_assert_equal_string("99:reverse", s->get_source_epoch().c_str());
	// the late old-epoch changes, newest first: the delete of k, then a set
	// of k and of k2 that preceded it — every one refused
	storage::entry del; del.key = "k";
	cut_assert_equal_int(storage_rocksdb::apply_refused_session, s->apply_forwarded_change(e0, inc, 900002, del, true));
	storage::entry late = val_entry("k", "late", 2);
	cut_assert_equal_int(storage_rocksdb::apply_refused_session, s->apply_forwarded_change(e0, inc, 900001, late, false));
	storage::entry late2 = val_entry("k2", "late", 2);
	cut_assert_equal_int(storage_rocksdb::apply_refused_session, s->apply_forwarded_change(e0, inc, 900001, late2, false));
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("v", out.c_str());
	cut_assert_equal_int(0, storage_get_string(s, "k2", out));
	cut_assert_equal_string("pre", out.c_str());
	// a change of the new epoch still applies
	storage::entry now1 = val_entry("k", "new", 3);
	cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change("99:reverse", s->get_incarnation(), 4243, now1, false));
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("new", out.c_str());
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

void test_wal_incremental_replication_basic() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	// Prepopulate master and slave to a common baseline using an initial
	// full "sync" (copy all current entries via WAL from sequence 0).
	cut_assert_equal_int(0, storage_set_string(master, "a", "alpha"));
	cut_assert_equal_int(0, storage_set_string(master, "b", "bravo"));
	cut_assert_operator(replicate_from(master, slave, 0), >=, 2);

	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "a", out));
	cut_assert_equal_string("alpha", out.c_str());
	cut_assert_equal_int(0, storage_get_string(slave, "b", out));
	cut_assert_equal_string("bravo", out.c_str());

	// Record slave's current LSN, write more to master, then replicate
	// only the incremental delta.
	uint64_t slave_lsn = slave->get_repl_last_lsn();
	cut_assert_operator(slave_lsn, >, static_cast<uint64_t>(0));

	cut_assert_equal_int(0, storage_set_string(master, "c", "charlie"));
	cut_assert_equal_int(0, storage_set_string(master, "a", "alpha2"));  // update

	int applied = replicate_from(master, slave, slave_lsn);
	cut_assert_operator(applied, >=, 2);

	cut_assert_equal_int(0, storage_get_string(slave, "c", out));
	cut_assert_equal_string("charlie", out.c_str());
	cut_assert_equal_int(0, storage_get_string(slave, "a", out));
	cut_assert_equal_string("alpha2", out.c_str());

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

void test_wal_incremental_replication_replays_deletes() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	cut_assert_equal_int(0, storage_set_string(master, "keep", "1"));
	cut_assert_equal_int(0, storage_set_string(master, "drop", "2"));
	cut_assert_operator(replicate_from(master, slave, 0), >=, 2);

	// Sanity: slave has both keys.
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "drop", out));
	cut_assert_equal_string("2", out.c_str());

	uint64_t slave_lsn = slave->get_repl_last_lsn();

	// Delete on master, then replicate the delete.
	cut_assert_equal_int(0, storage_remove_key(master, "drop"));
	cut_assert_operator(replicate_from(master, slave, slave_lsn), >=, 1);

	cut_assert_equal_int(-1, storage_get_string(slave, "drop", out));
	cut_assert_equal_int(0,  storage_get_string(slave, "keep", out));
	cut_assert_equal_string("1", out.c_str());

	// O(1) curr_items bookkeeping must hold on BOTH roles: the master counts
	// through set()/remove(), the slave through the WriteBatch-apply handler
	// (replicated batches bypass set()/remove() entirely).
	cut_assert_equal_int(1, static_cast<int>(master->count()));
	cut_assert_equal_int(1, static_cast<int>(slave->count()));

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

void test_wal_get_repl_last_lsn_tracks_applied_batches() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	// Fresh slave has no previous sync.
	cut_assert_equal_int(0, static_cast<int>(slave->get_repl_last_lsn()));

	cut_assert_equal_int(0, storage_set_string(master, "x", "1"));
	cut_assert_equal_int(0, storage_set_string(master, "y", "2"));
	cut_assert_operator(replicate_from(master, slave, 0), >=, 2);

	uint64_t lsn_after_first = slave->get_repl_last_lsn();
	cut_assert_operator(lsn_after_first, >, static_cast<uint64_t>(0));

	// Another round -> LSN must advance.
	cut_assert_equal_int(0, storage_set_string(master, "z", "3"));
	cut_assert_operator(replicate_from(master, slave, lsn_after_first), >=, 1);

	uint64_t lsn_after_second = slave->get_repl_last_lsn();
	cut_assert_operator(lsn_after_second, >, lsn_after_first);

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// ---------------------------------------------------------------------------
// Phase A hardening tests
// ---------------------------------------------------------------------------

// Reserved metadata keys must be invisible to every user-facing operation.
void test_phaseA_reserved_keys_hidden_from_set_get_remove_iter() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	// set/get/remove on reserved keys are refused
	cut_assert_equal_int(0, storage_set_string(s, storage_rocksdb::kReplLastLsnKey, "evil"));
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, storage_rocksdb::kReplLastLsnKey, out));
	cut_assert_equal_int(0, storage_remove_key(s, storage_rocksdb::kReplLastLsnKey));
	cut_assert_equal_int(0, storage_set_string(s, storage_rocksdb::kReplMasterIdKey, "evil"));
	cut_assert_equal_int(-1, storage_get_string(s, storage_rocksdb::kReplMasterIdKey, out));
	cut_assert_equal_int(0, storage_remove_key(s, storage_rocksdb::kReplMasterIdKey));

	// Populate some real data and verify iter_next never surfaces a reserved key
	cut_assert_equal_int(0, storage_set_string(s, "alpha", "1"));
	cut_assert_equal_int(0, storage_set_string(s, "bravo", "2"));

	cut_assert_equal_int(0, s->iter_begin());
	int seen_alpha = 0, seen_bravo = 0, seen_reserved = 0;
	storage::iteration it;
	string key;
	while ((it = s->iter_next(key)) == storage::iteration_continue) {
		if (key == "alpha") seen_alpha++;
		else if (key == "bravo") seen_bravo++;
		else if (storage_rocksdb::is_reserved_key(key)) seen_reserved++;
	}
	s->iter_end();
	cut_assert_equal_int(1, seen_alpha);
	cut_assert_equal_int(1, seen_bravo);
	cut_assert_equal_int(0, seen_reserved);

	// The master id still exists internally — accessible only via the
	// dedicated getter, never via storage operations.
	cut_assert_operator(s->get_master_id().empty(), ==, false);

	drop_rocksdb(s, wal_master_dir);
}

// count() must not include reserved metadata keys.
void test_phaseA_reserved_keys_excluded_from_count() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "k1", "v1"));
	cut_assert_equal_int(0, storage_set_string(s, "k2", "v2"));
	// The reserved master_id key has been written internally by open();
	// count() must still report only user keys.
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	drop_rocksdb(s, wal_master_dir);
}

// truncate() must not destroy reserved metadata keys, so that lineage
// tracking survives flush_all.
void test_phaseA_truncate_preserves_master_id() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string original_id = s->get_master_id();
	cut_assert_operator(original_id.empty(), ==, false);

	cut_assert_equal_int(0, storage_set_string(s, "k1", "v1"));
	cut_assert_equal_int(0, storage_set_string(s, "k2", "v2"));
	cut_assert_equal_int(0, s->truncate());

	// User data gone
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k1", out));
	// Master id preserved
	cut_assert_equal_string(original_id.c_str(), s->get_master_id().c_str());

	drop_rocksdb(s, wal_master_dir);
}

// Master identity token persists across open/close cycles.
void test_phaseA_master_id_persists_across_reopen() {
	storage_rocksdb* s1 = make_rocksdb(wal_master_dir);
	string id1 = s1->get_master_id();
	cut_assert_operator(id1.empty(), ==, false);
	drop_rocksdb_noremove(s1);

	// Reopen WITHOUT removing the directory — expect the same id.
	storage_rocksdb* s2 = new storage_rocksdb(
		wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(0, s2->open());
	cut_assert_equal_string(id1.c_str(), s2->get_master_id().c_str());
	s2->close();
	delete s2;
	cut_remove_path(wal_master_dir, NULL);
}

// Two independent DBs get distinct master ids.
void test_phaseA_master_id_unique_per_db() {
	storage_rocksdb* a = make_rocksdb(wal_master_dir);
	storage_rocksdb* b = make_rocksdb(wal_slave_dir);
	cut_assert_operator(a->get_master_id().empty(), ==, false);
	cut_assert_operator(b->get_master_id().empty(), ==, false);
	cut_assert_operator(a->get_master_id() != b->get_master_id(), ==, true);
	drop_rocksdb(a, wal_master_dir);
	drop_rocksdb(b, wal_slave_dir);
}

// set_master_id() overwrites and persists.
void test_phaseA_set_master_id_overwrites_and_persists() {
	storage_rocksdb* s1 = make_rocksdb(wal_master_dir);
	string new_id = "abcdef01-2345-6789-abcd-ef0123456789";
	cut_assert_equal_int(0, s1->set_master_id(new_id));
	cut_assert_equal_string(new_id.c_str(), s1->get_master_id().c_str());
	drop_rocksdb_noremove(s1);

	storage_rocksdb* s2 = new storage_rocksdb(
		wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(0, s2->open());
	cut_assert_equal_string(new_id.c_str(), s2->get_master_id().c_str());
	s2->close();
	delete s2;
	cut_remove_path(wal_master_dir, NULL);
}

// ---------------------------------------------------------------------------
// Phase B hardening tests
// ---------------------------------------------------------------------------

// Resync failure streak increments and resets correctly.
void test_phaseB_resync_failure_count_tracking() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, static_cast<int>(s->get_resync_failure_count()));

	cut_assert_equal_int(1, static_cast<int>(s->notify_resync_result(false)));
	cut_assert_equal_int(2, static_cast<int>(s->notify_resync_result(false)));
	cut_assert_equal_int(3, static_cast<int>(s->notify_resync_result(false)));
	cut_assert_equal_int(3, static_cast<int>(s->get_resync_failure_count()));

	// Success resets the streak.
	cut_assert_equal_int(0, static_cast<int>(s->notify_resync_result(true)));
	cut_assert_equal_int(0, static_cast<int>(s->get_resync_failure_count()));

	// Another failure restarts from 1.
	cut_assert_equal_int(1, static_cast<int>(s->notify_resync_result(false)));

	drop_rocksdb(s, wal_master_dir);
}

// should_self_demote returns true only after the streak reaches the
// configured threshold; a threshold of 0 disables the feature entirely.
void test_phaseB_should_self_demote_respects_threshold() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	// Threshold 0 (default) -> never demote.
	cut_assert_equal_int(0, s->get_resync_failure_threshold());
	s->notify_resync_result(false);
	s->notify_resync_result(false);
	s->notify_resync_result(false);
	cut_assert_equal_int(0, s->should_self_demote() ? 1 : 0);

	s->notify_resync_result(true);  // reset

	// Threshold 3 -> demote when streak hits 3.
	s->set_resync_failure_threshold(3);
	cut_assert_equal_int(0, s->should_self_demote() ? 1 : 0);
	s->notify_resync_result(false);
	cut_assert_equal_int(0, s->should_self_demote() ? 1 : 0);
	s->notify_resync_result(false);
	cut_assert_equal_int(0, s->should_self_demote() ? 1 : 0);
	s->notify_resync_result(false);
	cut_assert_equal_int(1, s->should_self_demote() ? 1 : 0);

	// Success brings it back under threshold.
	s->notify_resync_result(true);
	cut_assert_equal_int(0, s->should_self_demote() ? 1 : 0);

	drop_rocksdb(s, wal_master_dir);
}

// WAL sync counters move as expected through a successful replication.
void test_phaseB_wal_counters_success_path() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	uint64_t before = slave->get_wal_sync_success();

	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	// Simulate a successful apply path by writing directly through
	// the storage API (bypassing the network layer which has the
	// documented direction-inversion caveat). The counter under test
	// is the "success" counter incremented at the end of the apply
	// sequence, which apply_batch_with_lsn does not touch — so we
	// call the increment helper directly as an op_repl_sync_wal
	// would after a successful loop.
	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, master->get_updates_since(0, updates));
	cut_assert_operator(updates.empty(), ==, false);
	cut_assert_equal_int(0, slave->apply_batch_with_lsn(updates.back().second, 99));
	slave->incr_wal_sync_success();

	cut_assert_equal_int(static_cast<int>(before + 1),
		static_cast<int>(slave->get_wal_sync_success()));
	cut_assert_equal_int(99, static_cast<int>(slave->get_repl_last_lsn()));

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// Each mismatch/ahead/purged classification increments its own counter.
void test_phaseB_wal_counters_error_classifications() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	uint64_t m0 = s->get_wal_sync_master_id_mismatch();
	uint64_t a0 = s->get_wal_sync_lsn_ahead();
	uint64_t p0 = s->get_wal_sync_lsn_purged();
	uint64_t f0 = s->get_wal_sync_apply_failure();
	uint64_t o0 = s->get_wal_sync_other_error();
	uint64_t d0 = s->get_wal_fallback_to_dump();

	s->incr_wal_sync_master_id_mismatch();
	s->incr_wal_sync_lsn_ahead();
	s->incr_wal_sync_lsn_purged();
	s->incr_wal_sync_apply_failure();
	s->incr_wal_sync_other_error();
	s->incr_wal_fallback_to_dump();

	cut_assert_equal_int(static_cast<int>(m0 + 1), static_cast<int>(s->get_wal_sync_master_id_mismatch()));
	cut_assert_equal_int(static_cast<int>(a0 + 1), static_cast<int>(s->get_wal_sync_lsn_ahead()));
	cut_assert_equal_int(static_cast<int>(p0 + 1), static_cast<int>(s->get_wal_sync_lsn_purged()));
	cut_assert_equal_int(static_cast<int>(f0 + 1), static_cast<int>(s->get_wal_sync_apply_failure()));
	cut_assert_equal_int(static_cast<int>(o0 + 1), static_cast<int>(s->get_wal_sync_other_error()));
	cut_assert_equal_int(static_cast<int>(d0 + 1), static_cast<int>(s->get_wal_fallback_to_dump()));

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Phase C tests (orphan scan / purge state machine at the storage level)
// ---------------------------------------------------------------------------

// A fresh scan produces a token with the recorded state.
void test_phaseC_orphan_scan_token_roundtrip() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string t = s->remember_orphan_scan(42, 10, 2048);
	cut_assert_operator(t.empty(), ==, false);

	storage_rocksdb::orphan_scan_token out;
	cut_assert_equal_int(1, s->lookup_orphan_scan(t, out) ? 1 : 0);
	cut_assert_equal_string(t.c_str(), out.token.c_str());
	cut_assert_equal_int(42, static_cast<int>(out.node_map_version));
	cut_assert_equal_int(10, static_cast<int>(out.orphan_count));
	cut_assert_equal_int(2048, static_cast<int>(out.orphan_bytes));

	drop_rocksdb(s, wal_master_dir);
}

// Issuing a new scan invalidates the previous token.
void test_phaseC_orphan_scan_new_invalidates_old() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string first = s->remember_orphan_scan(1, 1, 1);
	string second = s->remember_orphan_scan(2, 2, 2);
	cut_assert_operator(first != second, ==, true);

	storage_rocksdb::orphan_scan_token out;
	cut_assert_equal_int(0, s->lookup_orphan_scan(first, out) ? 1 : 0);
	cut_assert_equal_int(1, s->lookup_orphan_scan(second, out) ? 1 : 0);
	cut_assert_equal_int(2, static_cast<int>(out.node_map_version));

	drop_rocksdb(s, wal_master_dir);
}

// clear_orphan_scan() consumes the token so it cannot be replayed.
void test_phaseC_orphan_scan_clear_consumes_token() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string t = s->remember_orphan_scan(7, 5, 500);
	storage_rocksdb::orphan_scan_token out;
	cut_assert_equal_int(1, s->lookup_orphan_scan(t, out) ? 1 : 0);
	s->clear_orphan_scan();
	cut_assert_equal_int(0, s->lookup_orphan_scan(t, out) ? 1 : 0);
	drop_rocksdb(s, wal_master_dir);
}

// A random unrelated token never validates.
void test_phaseC_orphan_scan_rejects_random_token() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->remember_orphan_scan(1, 1, 1);
	storage_rocksdb::orphan_scan_token out;
	cut_assert_equal_int(0, s->lookup_orphan_scan("not-a-real-token", out) ? 1 : 0);
	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Phase D tests (WAL streaming limits and throttling configuration)
// ---------------------------------------------------------------------------

// Default Phase D settings are "unlimited / inherit" so pre-Phase-D
// deployments see no change in behavior.
void test_phaseD_defaults_are_permissive() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, static_cast<int>(s->get_wal_max_batch_bytes()));
	cut_assert_equal_int(0, s->get_wal_sync_bwlimit());
	cut_assert_equal_int(0, s->get_wal_sync_interval());
	drop_rocksdb(s, wal_master_dir);
}

// Setters persist for the lifetime of the storage object and are
// independently observable via the getters.
void test_phaseD_setters_roundtrip() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	s->set_wal_max_batch_bytes(4 * 1024 * 1024);
	s->set_wal_sync_bwlimit(256);
	s->set_wal_sync_interval(1500);

	cut_assert_equal_int(static_cast<int>(4 * 1024 * 1024),
		static_cast<int>(s->get_wal_max_batch_bytes()));
	cut_assert_equal_int(256, s->get_wal_sync_bwlimit());
	cut_assert_equal_int(1500, s->get_wal_sync_interval());

	// Overwriting with 0 restores the "inherit / unlimited" semantics.
	s->set_wal_max_batch_bytes(0);
	s->set_wal_sync_bwlimit(0);
	s->set_wal_sync_interval(0);
	cut_assert_equal_int(0, static_cast<int>(s->get_wal_max_batch_bytes()));
	cut_assert_equal_int(0, s->get_wal_sync_bwlimit());
	cut_assert_equal_int(0, s->get_wal_sync_interval());

	drop_rocksdb(s, wal_master_dir);
}

// Tiny batch-size ceiling combined with a real write demonstrates the
// precondition for op_repl_sync_wal's batch_too_large check: a real
// batch does in fact exceed the configured ceiling. We verify from
// the storage side so that the check in op_repl_sync_wal is not a
// dead branch.
void test_phaseD_batch_size_ceiling_is_reachable() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	master->set_wal_max_batch_bytes(16);  // absurdly small

	string big_value(1024, 'x');
	cut_assert_equal_int(0, storage_set_string(master, "large_key", big_value));

	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, master->get_updates_since(0, updates));
	cut_assert_operator(updates.empty(), ==, false);

	size_t max_seen = 0;
	for (size_t i = 0; i < updates.size(); i++) {
		size_t sz = updates[i].second.Data().size();
		if (sz > max_seen) max_seen = sz;
	}
	cut_assert_operator(max_seen, >, static_cast<size_t>(master->get_wal_max_batch_bytes()));

	drop_rocksdb(master, wal_master_dir);
}

// With a realistic ceiling, ordinary traffic never trips the guard.
void test_phaseD_batch_size_ceiling_does_not_false_positive() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_wal_max_batch_bytes(16 * 1024 * 1024);  // 16 MB

	cut_assert_equal_int(0, storage_set_string(s, "a", "A"));
	cut_assert_equal_int(0, storage_set_string(s, "b", "B"));
	cut_assert_equal_int(0, storage_set_string(s, "c", "C"));

	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, s->get_updates_since(0, updates));
	for (size_t i = 0; i < updates.size(); i++) {
		cut_assert_operator(updates[i].second.Data().size(), <=,
			static_cast<size_t>(s->get_wal_max_batch_bytes()));
	}

	drop_rocksdb(s, wal_master_dir);
}

// apply_batch_with_lsn is atomic: after a successful call, both the
// key writes and the LSN marker are visible. After a failure (simulated
// here by applying a malformed batch), neither is visible.
void test_phaseA_apply_batch_with_lsn_atomic_success() {
	storage_rocksdb* master_s = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave_s  = make_rocksdb(wal_slave_dir);

	cut_assert_equal_int(0, storage_set_string(master_s, "a", "A"));
	cut_assert_equal_int(0, storage_set_string(master_s, "b", "B"));

	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, master_s->get_updates_since(0, updates));
	cut_assert_operator(updates.empty(), ==, false);

	// Pick any non-trivial batch and apply with a synthetic LSN.
	uint64_t fake_lsn = 42;
	cut_assert_equal_int(0, slave_s->apply_batch_with_lsn(updates.back().second, fake_lsn));

	// LSN marker reflects the value we passed — proving it was updated
	// in the same Write() as the data, not skipped or lost.
	cut_assert_equal_int(static_cast<int>(fake_lsn),
		static_cast<int>(slave_s->get_repl_last_lsn()));

	drop_rocksdb(master_s, wal_master_dir);
	drop_rocksdb(slave_s,  wal_slave_dir);
}

// ---------------------------------------------------------------------------
// Concurrency: truncate() vs set()
//
// truncate() takes the wholelock in write mode plus every slot lock, so it
// must be mutually exclusive with set()/get()/remove() (which take the
// wholelock in read mode plus a single slot lock). This test hammers set()
// from a worker thread while the main thread interleaves truncate() calls,
// then asserts: no deadlock/crash, no torn reads (every readable key returns
// its last written value or not-found — never garbage), and that a final
// truncate leaves count()==0 with the reserved master_id preserved.
// ---------------------------------------------------------------------------

namespace {
	struct set_loop_arg {
		storage_rocksdb* s;
		int iterations;
		int num_keys;
	};

	// Writes keys key0..key{num_keys-1} = "vN" on each iteration, where N is
	// the iteration index, so the last value written for keyK is
	// "v{iterations-1}". Runs concurrently with truncate() on the main thread.
	void* set_loop(void* raw) {
		set_loop_arg* a = static_cast<set_loop_arg*>(raw);
		for (int i = 0; i < a->iterations; i++) {
			char val[32];
			snprintf(val, sizeof(val), "v%d", i);
			for (int k = 0; k < a->num_keys; k++) {
				char key[32];
				snprintf(key, sizeof(key), "key%d", k);
				storage_set_string(a->s, key, val);
			}
		}
		return NULL;
	}
}

void test_concurrent_truncate_and_set() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	// master_id must exist before we start so we can assert it survives.
	cut_assert_operator(s->get_master_id().empty(), ==, false);

	const int iterations = 200;
	const int num_keys   = 8;
	set_loop_arg arg = { s, iterations, num_keys };

	pthread_t writer;
	cut_assert_equal_int(0, pthread_create(&writer, NULL, set_loop, &arg));

	// Interleave a handful of truncates while the writer runs. Each
	// truncate must acquire the wholelock, proving mutual exclusion holds
	// without deadlocking against the concurrent set()s.
	for (int t = 0; t < 5; t++) {
		cut_assert_equal_int(0, s->truncate(0));
		usleep(1000);
	}

	cut_assert_equal_int(0, pthread_join(writer, NULL));

	// Consistency: any key still present must read back a value the writer
	// actually wrote ("v0".."v{iterations-1}"), never a torn/garbage value.
	for (int k = 0; k < num_keys; k++) {
		char key[32];
		snprintf(key, sizeof(key), "key%d", k);
		string out;
		int rc = storage_get_string(s, key, out);
		if (rc == 0) {
			cut_assert_equal_int('v', out.empty() ? 0 : out[0]);
			bool numeric = out.size() >= 2;
			for (size_t i = 1; numeric && i < out.size(); i++) {
				if (out[i] < '0' || out[i] > '9') numeric = false;
			}
			cut_assert_operator(numeric, ==, true);
		}
	}

	// A final truncate with no concurrent writer: storage is empty of user
	// keys, and the reserved master_id lineage token is preserved.
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_operator(s->get_master_id().empty(), ==, false);

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Orphan scan token TTL expiry
//
// lookup_orphan_scan() rejects a token once it is older than the configured
// TTL window. Drive it fast by shrinking the window to 1 second.
// ---------------------------------------------------------------------------

void test_phaseC_orphan_scan_token_expires_after_ttl() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_orphan_scan_ttl_seconds(1);

	string t = s->remember_orphan_scan(9, 3, 300);
	storage_rocksdb::orphan_scan_token out;
	// Valid immediately after issue.
	cut_assert_equal_int(1, s->lookup_orphan_scan(t, out) ? 1 : 0);

	// After the TTL window elapses the same token is no longer actionable.
	sleep(2);
	cut_assert_equal_int(0, s->lookup_orphan_scan(t, out) ? 1 : 0);

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Named backups (RocksDB checkpoints) + retention
// ---------------------------------------------------------------------------

namespace {
	// Count immediate subdirectories of a path (used to check retention).
	int count_subdirs(const string& path) {
		DIR* d = opendir(path.c_str());
		if (d == NULL) {
			return -1;
		}
		int n = 0;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			string name = ent->d_name;
			if (name == "." || name == "..") {
				continue;
			}
			struct stat st;
			string child = path + "/" + name;
			if (lstat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
				n++;
			}
		}
		closedir(d);
		return n;
	}

	bool path_is_dir(const string& path) {
		struct stat st;
		return stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
	}

	bool path_exists(const string& path) {
		struct stat st;
		return stat(path.c_str(), &st) == 0;
	}
}

// A backup of a populated DB produces a complete, openable checkpoint dir
// (has a CURRENT file) from which the written key is readable.
void test_backup_create_and_read_back() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "hello", "world"));

	string out_path;
	cut_assert_equal_int(0, s->create_named_backup("20260712-000000", out_path));
	cut_assert_operator(out_path.empty(), ==, false);
	cut_assert_operator(path_is_dir(out_path), ==, true);
	// A RocksDB directory always has a CURRENT manifest pointer.
	cut_assert_operator(path_exists(out_path + "/CURRENT"), ==, true);

	// Open the checkpoint as a standalone read-only RocksDB and confirm the
	// key is present. The stored value carries storage_rocksdb's serialized
	// header prefix, so we assert the payload appears at the tail rather
	// than doing an exact-equals on the raw bytes.
	rocksdb::DB* raw = NULL;
	rocksdb::Options opt;
	opt.create_if_missing = false;
	rocksdb::Status st = rocksdb::DB::OpenForReadOnly(opt, out_path, &raw);
	cut_assert_operator(st.ok(), ==, true);
	string val;
	rocksdb::Status g = raw->Get(rocksdb::ReadOptions(), "hello", &val);
	cut_assert_operator(g.ok(), ==, true);
	cut_assert_operator(val.size() >= 5, ==, true);
	cut_assert_equal_string("world", val.substr(val.size() - 5).c_str());
	delete raw;

	// Success is reflected in the counters / epoch.
	cut_assert_equal_int(1, static_cast<int>(s->get_backup_success()));
	cut_assert_operator(s->get_last_backup_epoch(), >, static_cast<time_t>(0));

	drop_rocksdb(s, wal_master_dir);
}

// Names that could escape the backups/ directory (or are otherwise invalid)
// are rejected and create nothing.
void test_backup_rejects_invalid_names() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	const char* bad[] = { "../evil", "a/b", "", ".hidden" };
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		string out_path;
		cut_assert_equal_int(-1, s->create_named_backup(bad[i], out_path));
	}
	// Every rejection bumped the failure counter; nothing succeeded.
	cut_assert_equal_int(0, static_cast<int>(s->get_backup_success()));
	cut_assert_equal_int(4, static_cast<int>(s->get_backup_failure()));
	// No backups directory content was produced by the invalid names. (A
	// backups/ dir may not even exist; count_subdirs returns -1 then.)
	string backups = string(wal_master_dir) + "/backups";
	int n = count_subdirs(backups);
	cut_assert_operator(n <= 0, ==, true);

	drop_rocksdb(s, wal_master_dir);
}

// With _backup_keep=2, creating 4 backups leaves only the 2 newest (by
// sortable name order).
void test_backup_retention_prunes_oldest() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_backup_keep(2);
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));

	const char* names[] = {
		"20260712-000001",
		"20260712-000002",
		"20260712-000003",
		"20260712-000004",
	};
	for (size_t i = 0; i < 4; i++) {
		string out_path;
		cut_assert_equal_int(0, s->create_named_backup(names[i], out_path));
	}

	string backups = string(wal_master_dir) + "/backups";
	cut_assert_equal_int(2, count_subdirs(backups));
	// The two newest survive; the two oldest are pruned.
	cut_assert_operator(path_is_dir(backups + "/20260712-000003"), ==, true);
	cut_assert_operator(path_is_dir(backups + "/20260712-000004"), ==, true);
	cut_assert_operator(path_exists(backups + "/20260712-000001"), ==, false);
	cut_assert_operator(path_exists(backups + "/20260712-000002"), ==, false);

	drop_rocksdb(s, wal_master_dir);
}

// Pruning must run BEFORE checkpoint creation: on a nearly-full disk the
// old checkpoints are exactly what blocks the new one, and a post-create
// prune never runs when the create fails (observed live: hourly backups
// wedged a 100%-full tmpfs forever). Force the create to fail by
// pre-creating the target dir (CreateCheckpoint refuses to overwrite) and
// assert the oldest backup was still pruned.
void test_backup_prune_runs_before_create() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_backup_keep(2);
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));

	string out_path;
	cut_assert_equal_int(0, s->create_named_backup("20260712-000001", out_path));

	string backups = string(wal_master_dir) + "/backups";
	// "zzz" sorts last (newest), so the pre-create prune (keep-1 = 1)
	// removes 20260712-000001 before the create attempt fails on the
	// pre-existing target dir.
	cut_assert_equal_int(0, mkdir((backups + "/zzz-existing").c_str(), 0700));
	cut_assert_equal_int(-1, s->create_named_backup("zzz-existing", out_path));

	cut_assert_operator(path_exists(backups + "/20260712-000001"), ==, false);

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Replication cursor seeding (set_repl_last_lsn)
// ---------------------------------------------------------------------------

// set_repl_last_lsn writes the cursor durably; get_repl_last_lsn reads it back.
void test_set_repl_last_lsn_roundtrip() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, static_cast<int>(s->get_repl_last_lsn()));  // fresh DB: 0
	cut_assert_equal_int(0, s->set_repl_last_lsn(42));
	cppcut_assert_equal(static_cast<uint64_t>(42), s->get_repl_last_lsn());
	drop_rocksdb(s, wal_master_dir);
}

// The seeded cursor survives a close/open cycle (durable Put).
void test_set_repl_last_lsn_survives_reopen() {
	storage_rocksdb* s1 = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, s1->set_repl_last_lsn(123456));
	drop_rocksdb_noremove(s1);

	storage_rocksdb* s2 = new storage_rocksdb(
		wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(0, s2->open());
	cppcut_assert_equal(static_cast<uint64_t>(123456), s2->get_repl_last_lsn());
	s2->close();
	delete s2;
	cut_remove_path(wal_master_dir, NULL);
}

// truncate-before-full-dump flow used by handler_reconstruction: truncate
// clears user keys and resets the LSN cursor while preserving the master_id
// lineage token, and the cursor can then be re-seeded from the master's
// pre-dump LSN.
//
// NOTE: this exercises only the storage-level primitive. WHEN the handler
// actually truncates is a handler-level policy gated on THREE conditions
// (rocksdb backend AND target role == slave AND the pre-dump feature probe
// reached a live source); a master reconstruction or an unreachable source
// must NOT truncate (its local data may be the last copy). That gating is
// covered by the e2e pvc-data-survival suite, not here.
void test_truncate_then_reseed_repl_lsn() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string master_id = s->get_master_id();
	cut_assert_operator(master_id.empty(), ==, false);

	cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
	cut_assert_equal_int(0, storage_set_string(s, "b", "2"));
	cut_assert_equal_int(0, s->set_repl_last_lsn(5));
	cut_assert_operator(s->count(), >, static_cast<uint32_t>(0));

	// truncate: user keys gone, LSN reset to 0, master_id preserved.
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_equal_int(0, static_cast<int>(s->get_repl_last_lsn()));
	cut_assert_equal_string(master_id.c_str(), s->get_master_id().c_str());

	// re-seed the cursor from the master's pre-dump LSN (as the handler does).
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	cppcut_assert_equal(static_cast<uint64_t>(9), s->get_repl_last_lsn());

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Expire reaping: lazy delete-on-get + background crawler (reap_expired).
//
// RocksDB has no lazy-expiry-on-get (unlike storage_tch) nor any TTL sweep, so
// past-expire keys used to linger forever. A compaction filter can't fix it
// under WAL replication (its drops bypass the WAL and diverge slaves), so the
// master reaps with real deletes that replicate. These tests pin both paths.
// ---------------------------------------------------------------------------
namespace {
	// set a key carrying an explicit expire (epoch seconds; 0 = never expires).
	int storage_set_string_expire(storage* s, const string& key, const string& value, time_t expire) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = expire;
		e.version = 0;   // let storage assign
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}
}

// On the partition MASTER a get() landing on an expired entry returns
// NOT_FOUND *and* physically removes it (mirrors storage_tch) so its space is
// reclaimed; the delete reaches replicas through the WAL.
void test_expire_lazy_delete_on_get() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_lazy_expiry_delete(true);   // the cluster sets this for a master

	// expire=1 => 1970, always past relative to the live timestamp.
	cut_assert_equal_int(0, storage_set_string_expire(s, "k", "v", 1));
	cut_assert_equal_int(1, static_cast<int>(s->count()));            // physically present
	cut_assert_equal_int(0, static_cast<int>(s->get_expire_reaped()));

	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k", out));       // observes expiry

	cut_assert_equal_int(0, static_cast<int>(s->count()));           // physically gone
	cut_assert_equal_int(1, static_cast<int>(s->get_expire_reaped()));

	drop_rocksdb(s, wal_master_dir);
}

// D1 (WSTR-0 audit): on a node that is NOT the partition master (the default
// until the cluster says otherwise) the expired value is hidden but the entry
// stays: a replica must not change its data by its own clock outside the
// replication history. The master's delete arrives through the stream.
void test_expire_replica_filters_without_deleting() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_false(s->get_lazy_expiry_delete());
	cut_assert_equal_int(0, storage_set_string_expire(s, "k", "v", 1));
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k", out));       // hidden
	cut_assert_equal_int(1, static_cast<int>(s->count()));           // still present
	cut_assert_equal_int(0, static_cast<int>(s->get_expire_reaped()));
	cut_assert_equal_int(1, static_cast<int>(s->get_expire_filtered()));
	// promoted to master: the next read deletes it
	s->set_lazy_expiry_delete(true);
	cut_assert_equal_int(-1, storage_get_string(s, "k", out));
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_equal_int(1, static_cast<int>(s->get_expire_reaped()));
	drop_rocksdb(s, wal_master_dir);
}

// reap_expired deletes only past-expire entries, keeps live/never-expire ones,
// and reports accurate counts.
void test_expire_reap_removes_only_expired() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	time_t now = stats_object->get_timestamp();
	cut_assert_equal_int(0, storage_set_string_expire(s, "past",   "v", now - 10));  // expired
	cut_assert_equal_int(0, storage_set_string_expire(s, "never",  "v", 0));         // never
	cut_assert_equal_int(0, storage_set_string_expire(s, "future", "v", now + 1000));// not yet
	cut_assert_equal_int(3, static_cast<int>(s->count()));

	uint32_t scanned = 0, reaped = 0;
	bool more = true;
	string last;
	cut_assert_equal_int(0, s->reap_expired(now, 100, "", last, more, scanned, reaped));

	cut_assert_equal_int(1, static_cast<int>(reaped));
	cppcut_assert_equal(false, more);                          // whole keyspace in one chunk
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	cut_assert_equal_int(1, static_cast<int>(s->get_expire_reaped()));

	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "past", out));    // gone
	cut_assert_equal_int(0,  storage_get_string(s, "never", out));   // kept
	cut_assert_equal_int(0,  storage_get_string(s, "future", out));  // kept

	drop_rocksdb(s, wal_master_dir);
}

// A chunked sweep (small max_scan) drains the whole keyspace across calls,
// resuming strictly after each chunk's last key.
void test_expire_reap_chunked_sweep() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	time_t now = stats_object->get_timestamp();
	const int n = 25;
	for (int i = 0; i < n; i++) {
		char k[32];
		snprintf(k, sizeof(k), "e%03d", i);
		cut_assert_equal_int(0, storage_set_string_expire(s, k, "v", now - 5));
	}
	cut_assert_equal_int(n, static_cast<int>(s->count()));

	uint64_t total_reaped = 0;
	string after = "";
	bool more = true;
	int guard = 0;
	while (more && guard++ < 1000) {
		uint32_t scanned = 0, reaped = 0;
		string last;
		cut_assert_equal_int(0, s->reap_expired(now, 10, after, last, more, scanned, reaped));
		total_reaped += reaped;
		after = last;
	}
	cut_assert_equal_int(n, static_cast<int>(total_reaped));
	cut_assert_equal_int(0, static_cast<int>(s->count()));

	drop_rocksdb(s, wal_master_dir);
}

// reap_expired reports every key it deleted, with the version it deleted at,
// so handler_reaper can forward them as version-carrying deletes to slaves
// (the storage-level remove itself is local). Refreshed keys are NOT reported.
void test_expire_reap_reports_reaped_entries() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	time_t now = stats_object->get_timestamp();
	cut_assert_equal_int(0, storage_set_string_expire(s, "gone1", "v", now - 5));
	cut_assert_equal_int(0, storage_set_string_expire(s, "gone2", "v", now - 5));
	cut_assert_equal_int(0, storage_set_string_expire(s, "alive", "v", now + 3600));
	cut_assert_equal_int(0, storage_set_string_expire(s, "never", "v", 0));

	vector<storage::entry> reported;
	string after = "", last;
	bool more = true;
	uint32_t scanned = 0, reaped = 0;
	cut_assert_equal_int(0, s->reap_expired(now, 100, after, last, more, scanned, reaped, &reported));
	cut_assert_equal_int(2, static_cast<int>(reaped));
	cut_assert_equal_int(2, static_cast<int>(reported.size()));
	for (size_t i = 0; i < reported.size(); i++) {
		cut_assert_true(reported[i].key == "gone1" || reported[i].key == "gone2");
		cut_assert_true(reported[i].version > 0);   // carries the version it deleted at
	}
	cut_assert_equal_int(2, static_cast<int>(s->count()));

	drop_rocksdb(s, wal_master_dir);
}

// reap_expired must NOT delete a key whose expire was refreshed into the future
// (a re-set before the sweep): only genuinely past-expire entries go.
void test_expire_reap_skips_refreshed_key() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	time_t now = stats_object->get_timestamp();
	cut_assert_equal_int(0, storage_set_string_expire(s, "k", "old", now - 10));
	// re-set with a future expire (new version) before the sweep.
	cut_assert_equal_int(0, storage_set_string_expire(s, "k", "new", now + 1000));

	uint32_t scanned = 0, reaped = 0;
	bool more = true;
	string last;
	cut_assert_equal_int(0, s->reap_expired(now, 100, "", last, more, scanned, reaped));

	cut_assert_equal_int(0, static_cast<int>(reaped));
	cut_assert_equal_int(1, static_cast<int>(s->count()));

	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("new", out.c_str());

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// Snapshot bootstrap: checkpoint (with exact sequence) -> transfer -> swap ->
// WAL catch-up. Pins the storage-layer contract behind op_repl_snapshot: the
// swapped-in DB must carry the source's data, lineage token and an exact
// replication cursor, such that a subsequent incremental WAL sync delivers
// precisely the post-checkpoint tail. The wire transfer itself is exercised
// by E2E (every fresh-slave reconstruction now goes snapshot-first).
// ---------------------------------------------------------------------------

namespace {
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
}

void test_snapshot_bootstrap_checkpoint_swap_and_wal_catchup() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	const int n = 100;
	for (int i = 0; i < n; i++) {
		char k[32];
		snprintf(k, sizeof(k), "snap%03d", i);
		cut_assert_equal_int(0, storage_set_string(master, k, "v"));
	}

	// Checkpoint captures data + the EXACT sequence number.
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	cut_assert_operator(cp_seq, >, static_cast<uint64_t>(0));

	// Post-checkpoint tail: must arrive via WAL catch-up, not the files.
	cut_assert_equal_int(0, storage_set_string(master, "after1", "tail"));
	cut_assert_equal_int(0, storage_set_string(master, "after2", "tail"));

	// "Transfer" the files (unit-level stand-in for the wire op).
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));

	// Swap in: data, lineage, cursor and the O(1) counter must all be right.
	cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));
	cppcut_assert_equal(cp_seq, slave->get_repl_last_lsn());
	cut_assert_equal_string(master->get_master_id().c_str(), slave->get_master_id().c_str());
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "snap000", out));
	cut_assert_equal_int(-1, storage_get_string(slave, "after1", out));   // tail not in files
	cut_assert_equal_int(n, static_cast<int>(slave->count()));            // exact reseed incl. WAL-only keys

	// WAL catch-up from the checkpoint sequence delivers exactly the tail.
	cut_assert_operator(replicate_from(master, slave, cp_seq), >=, 2);
	cut_assert_equal_int(0, storage_get_string(slave, "after1", out));
	cut_assert_equal_string("tail", out.c_str());
	cut_assert_equal_int(0, storage_get_string(slave, "after2", out));
	cut_assert_equal_int(n + 2, static_cast<int>(slave->count()));

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// validate_batch_rep(): structural walk without applying — senders use it to
// refuse to stream a batch that was already corrupt at WAL-read time.
void test_validate_batch_rep() {
	rocksdb::WriteBatch good;
	good.Put("k", "v");
	good.Delete("gone");
	cut_assert_true(storage_rocksdb::validate_batch_rep(good));

	string rep(12, '\0');
	rep[8] = 1;              // count = 1
	rep += '\xf7';           // unknown record tag
	rocksdb::WriteBatch bad(rep);
	cut_assert_false(storage_rocksdb::validate_batch_rep(bad));
}

// A corrupt INCOMING batch latches the corruption flag, but a successful
// snapshot swap replaces the DB wholesale — the latch must clear with it.
// (Observed live: slaves that failed WAL sync on a corrupt batch, then
// reseeded cleanly via snapshot bootstrap, kept paging rocksdb_corrupted=1.)
void test_swap_in_snapshot_clears_corruption_latch() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k1", "v1"));

	// Garbage WriteBatch: valid 12-byte header (seq=0, count=1) + a bogus
	// record tag. Write() rejects it with Corruption and the latch sets.
	string rep(12, '\0');
	rep[8] = 1;              // count = 1 (little-endian)
	rep += '\xf7';           // unknown record tag
	rocksdb::WriteBatch bad(rep);
	cut_assert_operator(slave->apply_batch_with_lsn(bad, 1), <, 0);
	cut_assert_true(slave->is_corrupted());
	cut_assert_operator(slave->get_corruption_detected(), >, static_cast<uint64_t>(0));

	// Clean snapshot swap-in -> latch must clear.
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
	cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));
	cut_assert_false(slave->is_corrupted());
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "k1", out));

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// The reverse dial splits the swap (design 4.2): verify_staged_snapshot is every check that does not
// touch the live copy (it opens the staged checkpoint read-only and reports the history it carries) and
// may run long without any lock; commit_staged_snapshot is the swap itself. swap_in_snapshot is the two
// in a row, so a copy committed this way is the one swap_in_snapshot would have produced.
void test_staged_snapshot_verify_touches_nothing_and_commit_swaps() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k1", "v1"));
	cut_assert_equal_int(0, storage_set_string(slave, "own", "mine"));

	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));

	const string incarnation_before = slave->get_incarnation();
	const uint64_t cursor_before = slave->get_repl_last_lsn();
	string epoch, master_id;
	cut_assert_equal_int(0, slave->verify_staged_snapshot(staging, &epoch, &master_id));
	// it names the history the staged copy carries ...
	cut_assert_equal_string(master->get_source_epoch().c_str(), epoch.c_str());
	cut_assert_equal_string(master->get_master_id().c_str(), master_id.c_str());
	// ... and the live copy is exactly as it was
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "own", out));
	cut_assert_equal_string("mine", out.c_str());
	cut_assert_operator(storage_get_string(slave, "k1", out), !=, 0);
	cut_assert_equal_string(incarnation_before.c_str(), slave->get_incarnation().c_str());
	cppcut_assert_equal(cursor_before, slave->get_repl_last_lsn());
	struct stat st;
	cut_assert_equal_int(0, stat(staging.c_str(), &st));			// the staging directory is still there

	// the commit is the swap: the source's data, lineage and cursor, a new incarnation, the sentinel gone
	cut_assert_equal_int(0, slave->commit_staged_snapshot(staging, cp_seq));
	cut_assert_equal_int(0, storage_get_string(slave, "k1", out));
	cut_assert_equal_string("v1", out.c_str());
	cut_assert_operator(storage_get_string(slave, "own", out), !=, 0);
	cppcut_assert_equal(cp_seq, slave->get_repl_last_lsn());
	cut_assert_equal_string(master->get_master_id().c_str(), slave->get_master_id().c_str());
	cut_assert_equal_string(master->get_source_epoch().c_str(), slave->get_source_epoch().c_str());
	cut_assert_true(incarnation_before != slave->get_incarnation());
	cut_assert_operator(stat((string(wal_slave_dir) + "/.flare_restore_pending").c_str(), &st), !=, 0);

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// A staged checkpoint that fails verification is refused without any effect on the live copy, and
// without ever reaching the commit: the caller (which holds no lock while it verifies) just drops it.
void test_staged_snapshot_verify_refuses_an_unopenable_staging_dir() {
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(slave, "own", "mine"));
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));		// empty: not a checkpoint
	string epoch, master_id;
	cut_assert_operator(slave->verify_staged_snapshot(staging, &epoch, &master_id), <, 0);
	cut_assert_equal_string("", epoch.c_str());
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "own", out));
	cut_assert_equal_string("mine", out.c_str());
	cut_assert_equal_int(0, slave->remove_snapshot_staging(staging));
	drop_rocksdb(slave, wal_slave_dir);
}

// analyze_checkpoint(): open a checkpoint READ-ONLY and stream one CSV row per
// live key (key,expire,ttl,size). Exercises the inline path, the BLOB path
// (values >= min_blob_size 4096 live in blob files and must be dereferenced),
// an explicit expire, and reserved-key filtering.
void test_analyze_checkpoint_streams_key_expire_size() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "small", "hello"));   // inline, size 5
	string big(5000, 'x');
	cut_assert_equal_int(0, storage_set_string(s, "big", big));         // >=4096 -> blob file
	{
		storage::entry e;
		e.key = "withexp"; e.flag = 0; e.expire = time(NULL) + 3600; e.version = 0;
		e.size = 3;
		shared_byte d(new uint8_t[3]); memcpy(d.get(), "abc", 3); e.data = d;
		storage::result r;
		cut_assert_equal_int(0, s->set(e, r, 0));
	}

	// The real analyze input is a checkpoint (an S3 backup copy in production).
	string cp; uint64_t seq = 0;
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, seq));

	FILE* f = tmpfile();
	cut_assert_not_null(f);
	cut_assert_equal_int(0, s->analyze_checkpoint(cp, f));

	rewind(f);
	string out;
	char buf[4096]; size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
	fclose(f);

	cut_assert_true(out.find("key,expire,ttl,size") != string::npos);
	cut_assert_true(out.find("\"small\",0,-1,5") != string::npos);      // no expire -> ttl -1
	cut_assert_true(out.find("\"big\",0,-1,5000") != string::npos);      // blob value, exact length
	cut_assert_true(out.find("\"withexp\",") != string::npos);
	// header + exactly 3 data rows: reserved replication keys are filtered out
	int rows = 0; size_t pos = 0;
	while ((pos = out.find('\n', pos)) != string::npos) { rows++; pos++; }
	cppcut_assert_equal(4, rows);

	s->remove_snapshot_checkpoint(cp);
	drop_rocksdb(s, wal_master_dir);
}

// dump_checkpoint() (verification V capture): a checkpoint decoded offline in
// the `dump` framing — keys and values from the SAME point in time (a write
// after the checkpoint is not in it), binary values byte-exact (a value
// containing "\r\nEND\r\n"), blob values, flag / version / absolute expire,
// an already-EXPIRED key included (not reaped, not hidden), reserved keys
// filtered, and the master unchanged: no reap, no sequence movement.
void test_dump_checkpoint_point_in_time_and_side_effect_free() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	string bin("a\r\nEND\r\nb\0c", 11);
	cut_assert_equal_int(0, storage_set_string(s, "bin", bin));
	string big(5000, 'x');
	cut_assert_equal_int(0, storage_set_string(s, "big", big));       // blob file
	time_t past = time(NULL) - 100;
	{
		storage::entry e;
		e.key = "expired"; e.flag = 7; e.expire = past; e.version = 0; e.size = 2;
		shared_byte d(new uint8_t[2]); memcpy(d.get(), "zz", 2); e.data = d;
		storage::result r;
		cut_assert_equal_int(0, s->set(e, r, 0));
	}
	uint64_t reaped0 = s->get_expire_reaped();

	string cp; uint64_t seq = 0;
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, seq));
	uint64_t seq_after_cp = s->get_latest_sequence_number();
	// after the checkpoint: must NOT appear in the capture
	cut_assert_equal_int(0, storage_set_string(s, "later", "nope"));
	cut_assert_equal_int(0, storage_set_string(s, "bin", "overwritten"));

	FILE* f = tmpfile();
	cut_assert_not_null(f);
	cut_assert_equal_int(0, s->dump_checkpoint(cp, f));
	rewind(f);
	string out; char buf[8192]; size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
	fclose(f);

	cppcut_assert_equal(seq, seq_after_cp);                               // checkpoint moved no position
	cppcut_assert_equal(reaped0, s->get_expire_reaped());                 // nothing reaped
	cut_assert_true(out.find("VALUE big 0 5000 ") == 0);                  // first in key order
	cut_assert_true(out.find("VALUE bin 0 11 ") != string::npos);
	cut_assert_true(out.find(string("\r\n") + bin + "\r\n") != string::npos);  // binary, byte-exact, OLD value
	cut_assert_true(out.find(big) != string::npos);
	char exp_hdr[128];
	snprintf(exp_hdr, sizeof(exp_hdr), "VALUE expired 7 2 ");
	size_t ep = out.find(exp_hdr);
	cut_assert_true(ep != string::npos);                                  // expired key INCLUDED
	char exp_tail[64];
	snprintf(exp_tail, sizeof(exp_tail), " %ld\r\nzz\r\n", static_cast<long>(past));
	cut_assert_true(out.find(exp_tail, ep) != string::npos);              // absolute expire kept
	cut_assert_true(out.find("later") == string::npos);
	cut_assert_true(out.find("overwritten") == string::npos);
	cut_assert_true(out.find("__flare") == string::npos);                 // reserved keys filtered
	cut_assert_true(out.size() >= 5 && out.compare(out.size() - 5, 5, "END\r\n") == 0);
	// "big" sorts before "bin": the capture is in key order
	cut_assert_true(out.find("VALUE big ") < out.find("VALUE bin "));

	s->remove_snapshot_checkpoint(cp);
	drop_rocksdb(s, wal_master_dir);
}

// Blob garbage collection. A workload that keeps overwriting values >= 4 KB
// (blob files) leaves the old values in blob files that still hold some live
// ones; without GC those files are never rewritten, so the copy grows while
// the number of items stays the same (seen live: 2.7 GB of live values in a
// 5.5 GB copy). Same workload with GC on and with GC off (the control):
// 400 keys of 8 KB, then 40 rounds that each overwrite a pseudo-random 30%
// of them, flushing and compacting after every round.
namespace {
	struct blob_run {
		uint64_t total;
		uint64_t garbage;
	};

	blob_run run_overwrite_workload(bool gc) {
		const char* dir = "tmp_rocksdb_blob_gc";
		cut_remove_path(dir, NULL);
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		s->set_blob_gc(gc);
		s->open();
		const int keys = 400;
		const string value(8192, 'v');
		uint32_t rnd = 12345;
		for (int k = 0; k < keys; k++) {
			cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), value));
		}
		cut_assert_equal_int(0, s->flush_for_test());
		for (int round = 0; round < 40; round++) {
			for (int k = 0; k < keys; k++) {
				rnd = rnd * 1103515245u + 12345u;
				if ((rnd >> 16) % 10 < 3) {
					cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), value));
				}
			}
			cut_assert_equal_int(0, s->flush_for_test());
			cut_assert_equal_int(0, s->compact_for_test());
		}
		blob_run r;
		cut_assert_true(s->blob_file_bytes(r.total, r.garbage));
		cut_assert_equal_int(keys, static_cast<int>(s->count()));
		string out;
		cut_assert_equal_int(0, storage_get_string(s, "k7", out));
		cut_assert_equal_string(value.c_str(), out.c_str());
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
		return r;
	}
}

void test_blob_gc_reclaims_overwritten_values() {
	const uint64_t live = 400 * 8192;
	blob_run on = run_overwrite_workload(true);
	blob_run off = run_overwrite_workload(false);
	cut_notify("blob files after 40 overwrite rounds: GC on %llu bytes (garbage %llu), GC off %llu bytes (garbage %llu), live values %llu bytes",
		(unsigned long long)on.total, (unsigned long long)on.garbage,
		(unsigned long long)off.total, (unsigned long long)off.garbage, (unsigned long long)live);
	// the control shows the growth GC removes
	cut_assert_operator(off.total, >, 3 * live);
	// with GC the blob files stay within twice the live values
	cut_assert_operator(on.total, <, 2 * live);
}

// The prewarm's file list and a run over a real DB: the SST files level by level, then the blob
// files newest first; every listed file exists; a run reads (or finds resident) all of their bytes.
void test_prewarm_lists_ssts_before_blobs_and_reads_them() {
	const char* dir = "tmp_rocksdb_prewarm";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->open();
	const string big(8192, 'b');		// >= 4096: a blob file
	for (int round = 0; round < 3; round++) {
		for (int k = 0; k < 50; k++) {
			cut_assert_equal_int(0, storage_set_string(s, "s" + std::to_string(round) + "_" + std::to_string(k), "small" + std::to_string(k)));
			cut_assert_equal_int(0, storage_set_string(s, "b" + std::to_string(round) + "_" + std::to_string(k), big));
		}
		cut_assert_equal_int(0, s->flush_for_test());
	}
	std::vector<cache_prewarm::file_item> files = s->prewarm_files();
	cut_assert_operator(files.size(), >=, 6);			// 3 SSTs and 3 blob files
	bool seen_blob = false;
	uint64_t total = 0;
	for (size_t i = 0; i < files.size(); i++) {
		struct stat st;
		cut_assert_equal_int(0, stat(files[i].path.c_str(), &st), cut_message("%s", files[i].path.c_str()));
		cppcut_assert_equal(static_cast<uint64_t>(st.st_size), files[i].size);
		total += files[i].size;
		const bool blob = files[i].path.size() > 5 && files[i].path.substr(files[i].path.size() - 5) == ".blob";
		if (blob) seen_blob = true;
		cut_assert_false(seen_blob && !blob, cut_message("an SST is listed after a blob file: %s", files[i].path.c_str()));
	}
	cut_assert_true(seen_blob);

	string err;
	cut_assert_equal_int(0, s->prewarm_start(64, 0, 0, err));
	s->prewarm_wait();
	cache_prewarm::stats_t st = s->prewarm_stats();
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(st.state));
	cppcut_assert_equal(total, st.bytes_read + st.bytes_skipped_cached);
	cppcut_assert_equal(static_cast<uint64_t>(files.size()), st.files_done);
	cppcut_assert_equal(static_cast<uint64_t>(storage_rocksdb::kPrewarmDefaultRateKbps), st.rate_kbps);
	// the data is intact
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "b2_7", out));
	cppcut_assert_equal(big, out);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

static int64_t prewarm_mem_unknown() { return -1; }
static int64_t prewarm_mem_plenty() { return 1LL << 40; }

// prewarm_start refuses every argument above its bound (the op rejects them first; this is the second
// line) and never wraps: budget_mb * 1MiB, the deadline and the rate*1024 divisor stay in range.
void test_prewarm_start_refuses_values_above_the_bounds() {
	const char* dir = "tmp_rocksdb_prewarm_bounds";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->open();
	for (int k = 0; k < 50; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), string(8192, 'v')));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	s->prewarm_set_free_memory(&prewarm_mem_plenty);
	const uint64_t bad[] = { 1ULL << 54, 1ULL << 63, UINT64_MAX };
	string err;
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		cut_assert_equal_int(-1, s->prewarm_start(bad[i], 0, 0, err));
		cppcut_assert_equal(string("out_of_range"), err);
		cut_assert_equal_int(-1, s->prewarm_start(0, bad[i], 0, err));
		cppcut_assert_equal(string("out_of_range"), err);
		cut_assert_equal_int(-1, s->prewarm_start(0, 0, bad[i], err));
		cppcut_assert_equal(string("out_of_range"), err);
	}
	cut_assert_equal_int(-1, s->prewarm_start(cache_prewarm::kMaxBudgetMb + 1, 0, 0, err));
	cut_assert_equal_int(-1, s->prewarm_start(0, cache_prewarm::kMaxDeadlineMs + 1, 0, err));
	cut_assert_equal_int(-1, s->prewarm_start(0, 0, cache_prewarm::kMaxRateKbps + 1, err));
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_idle), static_cast<int>(s->prewarm_stats().state));
	// the maxima are accepted
	cut_assert_equal_int(0, s->prewarm_start(cache_prewarm::kMaxBudgetMb, cache_prewarm::kMaxDeadlineMs, cache_prewarm::kMaxRateKbps, err));
	s->prewarm_wait();
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(s->prewarm_stats().state));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// The free memory is at or below the floor: the prewarm is refused as `memory` (not started with budget 0, which
// would end `budget` and hide why), nothing is read; above the floor it reads.
static int64_t prewarm_mem_at_floor() { return static_cast<int64_t>(storage_rocksdb::kPrewarmMemFloorBytes) - 1024 * 1024; }
void test_prewarm_is_refused_below_the_free_memory_floor() {
	const char* dir = "tmp_rocksdb_prewarm_floor";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->open();
	for (int k = 0; k < 50; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), string(8192, 'v')));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	string err;
	s->prewarm_set_free_memory(&prewarm_mem_at_floor);
	cut_assert_equal_int(-1, s->prewarm_start(64, 0, 0, err));
	cppcut_assert_equal(string("memory"), err);
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_idle), static_cast<int>(s->prewarm_stats().state));
	cppcut_assert_equal(static_cast<uint64_t>(0), s->prewarm_stats().bytes_read);
	s->prewarm_set_free_memory(&prewarm_mem_plenty);
	cut_assert_equal_int(0, s->prewarm_start(64, 0, 0, err));
	s->prewarm_wait();
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(s->prewarm_stats().state));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// The free memory cannot be observed: a prewarm is refused (fail closed), nothing is read; once it can
// be observed, and is above the floor, it reads.
void test_prewarm_is_refused_when_the_free_memory_is_unknown() {
	const char* dir = "tmp_rocksdb_prewarm_mem";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->open();
	for (int k = 0; k < 50; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), string(8192, 'v')));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	string err;
	s->prewarm_set_free_memory(&prewarm_mem_unknown);
	cut_assert_equal_int(-1, s->prewarm_start(64, 0, 0, err));
	cppcut_assert_equal(string("memory_unknown"), err);
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_idle), static_cast<int>(s->prewarm_stats().state));
	cppcut_assert_equal(static_cast<uint64_t>(0), s->prewarm_stats().bytes_read);
	s->prewarm_set_free_memory(&prewarm_mem_plenty);
	cut_assert_equal_int(0, s->prewarm_start(64, 0, 0, err));
	s->prewarm_wait();
	cache_prewarm::stats_t st = s->prewarm_stats();
	cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(st.state));
	cut_assert_operator(st.bytes_read + st.bytes_skipped_cached, >, 0);
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// Blob garbage the automatic GC leaves behind (seen live on a copy whose
// garbage built up before GC was on: 2.37 GB of 2.86 GB garbage, and
// RocksDB forced one GC in 22 h). RocksDB forces a compaction only when the
// OLDEST batch of blob files is mostly garbage; here the oldest file holds
// the keys that are never overwritten, so it is not, while the later files
// are almost all garbage with a few live values each. The copy is built with
// GC off (900 cold keys and 300 hot keys in the first blob file, so it is
// at most a quarter garbage and RocksDB never forces its GC; then the hot
// keys overwritten 30% at a time for 40 rounds, flushed and compacted each
// round), then reopened with GC on. A
// small SST size splits the copy into several SSTs.
// Below the thresholds blob_gc_compact_step does nothing; above them one
// pass, as handler_blob_gc runs it (one step per SST that references a blob
// file, the first with the thresholds), reclaims it one SST at a time (each
// step compacts exactly one SST).
void test_blob_gc_compact_step_reclaims_garbage_gc_left() {
	const char* dir = "tmp_rocksdb_blob_gc_step";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->set_blob_gc(false);
	s->set_target_file_size_for_test(1024);
	s->open();
	const int keys = 300;
	const int cold_keys = 3 * keys;
	const string cold(8192, 'c');
	const string hot(8192, 'h');
	for (int k = 0; k < cold_keys; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "c" + std::to_string(k), cold));
	}
	for (int k = 0; k < keys; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "h" + std::to_string(k), hot));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	cut_assert_equal_int(0, s->compact_for_test());
	uint32_t rnd = 12345;
	for (int round = 0; round < 40; round++) {
		for (int k = 0; k < keys; k++) {
			rnd = rnd * 1103515245u + 12345u;
			if ((rnd >> 16) % 10 < 3) {
				cut_assert_equal_int(0, storage_set_string(s, "h" + std::to_string(k), hot));
			}
		}
		cut_assert_equal_int(0, s->flush_for_test());
		cut_assert_equal_int(0, s->compact_for_test());
	}
	s->close();
	s->set_blob_gc(true);
	s->open();

	uint64_t total0 = 0, garbage0 = 0;
	cut_assert_true(s->blob_file_bytes(total0, garbage0));
	// the shape: at least half of the blob bytes are garbage
	cut_assert_operator(2 * garbage0, >=, total0);

	// below the thresholds: nothing is compacted
	cut_assert_equal_int(0, s->blob_gc_compact_step(0.5, total0 + 1));
	cut_assert_equal_int(0, s->blob_gc_compact_step(1.01, 0));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compactions()));

	const size_t ssts0 = s->sst_files_for_test().size();
	cut_assert_operator(ssts0, >=, 3u);
	const int pass = s->blob_referencing_ssts();
	cut_assert_operator(pass, >=, 3);
	// as the pass does: a busy step (another compaction in the way) is
	// tried again after a pause and is not a step
	int steps = 0;
	int busy = 0;
	// another compaction in the way of the first step (seam: its
	// CompactFiles is refused with Status::Aborted): busy, not an error
	s->set_blob_gc_abort_once_for_test();
	int r = s->blob_gc_compact_step(0.5, 0);
	cut_assert_equal_int(2, r);
	cut_assert_equal_int(1, static_cast<int>(s->get_blob_gc_busy()));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compact_errors()));
	cut_assert_equal_string("", s->get_blob_gc_last_error().c_str());
	while (r == 1 || r == 2) {
		if (r == 1) {
			steps++;
			busy = 0;
			if (steps >= pass) {
				break;
			}
		} else if (++busy >= 50) {
			break;
		} else {
			usleep(100 * 1000);
		}
		r = s->blob_gc_compact_step(0.0, 0);
	}
	cut_assert_equal_int(1, r, cut_message("step %d of %d: %s", steps + 1, pass, s->get_blob_gc_last_error().c_str()));
	cut_assert_equal_int(pass, steps);
	cut_notify("blob GC steps that found another compaction in the way: %llu", (unsigned long long)s->get_blob_gc_busy());
	uint64_t total1 = 0, garbage1 = 0;
	cut_assert_true(s->blob_file_bytes(total1, garbage1));
	cut_notify("blob files before %llu bytes (garbage %llu) in %d SSTs, after %d steps %llu bytes (garbage %llu), live values %llu bytes",
		(unsigned long long)total0, (unsigned long long)garbage0, static_cast<int>(ssts0), steps,
		(unsigned long long)total1, (unsigned long long)garbage1,
		(unsigned long long)((cold_keys + keys) * 8192));
	// every step compacted exactly one SST: the LOG since the reopen has one
	// manual compaction per step, each with a single input file. RocksDB's
	// own forced GC may join in once the steps have moved the live values
	// out of the oldest blob files; those are its usual single-file jobs.
	{
		std::ifstream log(string(dir) + "/flare.rocksdb/LOG");
		string line;
		int manual = 0;
		while (std::getline(log, line)) {
			if (line.find("\"event\": \"compaction_started\"") == string::npos
					|| line.find("\"compaction_reason\": \"ManualCompaction\"") == string::npos) {
				continue;
			}
			manual++;
			const size_t f = line.find("\"files_L");
			cut_assert_true(f != string::npos);
			cut_assert_true(line.find("\"files_L", f + 1) == string::npos);	// one level
			const size_t open = line.find('[', f), close = line.find(']', f);
			cut_assert_true(open != string::npos && close != string::npos);
			cut_assert_true(line.find(',', open) > close);						// one file
		}
		cut_assert_equal_int(steps, manual);
	}
	cut_assert_equal_int(steps, static_cast<int>(s->get_blob_gc_compactions()));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compact_errors()));
	// after the pass the garbage is at most a tenth of the blob bytes
	cut_assert_operator(10 * garbage1, <=, total1);
	cut_assert_operator(total1, <, total0);
	// the data is unchanged
	cut_assert_equal_int(cold_keys + keys, static_cast<int>(s->count()));
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "c7", out));
	cut_assert_equal_string(cold.c_str(), out.c_str());
	cut_assert_equal_int(0, storage_get_string(s, "h7", out));
	cut_assert_equal_string(hot.c_str(), out.c_str());

	// a step that fails (seam: CompactFiles answers IOError) is counted, and
	// its SST and RocksDB status are kept for stats rocksdb_blob_gc_last_error
	cut_assert_equal_string("", s->get_blob_gc_last_error().c_str());
	s->set_blob_gc_abort_once_for_test(true);
	cut_assert_equal_int(-1, s->blob_gc_compact_step(0.0, 0));
	cut_assert_equal_int(1, static_cast<int>(s->get_blob_gc_compact_errors()));
	const string last_error = s->get_blob_gc_last_error();
	cut_assert_true(last_error.find(".sst: IO error: test: compaction failed") != string::npos,
		cut_message("last error: %s", last_error.c_str()));
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// Every SetOptions stops all sets while RocksDB writes its OPTIONS file
// (RocksDB 8.3.2 DBImpl::WriteOptionsFile enters the write thread), so a
// pass sets blob_garbage_collection_force_threshold / _age_cutoff once with
// its first step (hold_options) and puts them back once (blob_gc_pass_end),
// and a step on its own still sets and restores them itself: the number of
// SetOptions calls is the evidence, with the data and the one-SST steps
// unchanged. The options go back on every way out: a busy step, a failed
// step, a pass_end called twice, a pass_end that comes after close.
void test_blob_gc_pass_sets_options_once_and_restores_them() {
	const char* dir = "tmp_rocksdb_blob_gc_pass_options";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->set_blob_gc(false);
	s->set_target_file_size_for_test(1024);
	s->open();
	const int keys = 200;
	const string cold(8192, 'c');
	for (int k = 0; k < 3 * keys; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "c" + std::to_string(k), cold));
	}
	for (int round = 0; round < 8; round++) {
		for (int k = 0; k < keys; k++) {
			cut_assert_equal_int(0, storage_set_string(s, "h" + std::to_string(k), cold));
		}
		cut_assert_equal_int(0, s->flush_for_test());
		cut_assert_equal_int(0, s->compact_for_test());
	}
	s->close();
	s->set_blob_gc(true);
	s->open();
	const int pass = s->blob_referencing_ssts();
	cut_assert_operator(pass, >=, 3);
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_false(s->blob_gc_options_held());

	// nothing to do: the options are not touched (below the thresholds, no pass starts)
	cut_assert_equal_int(0, s->blob_gc_compact_step(1.01, 0, 0, true));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_false(s->blob_gc_options_held());
	// pass_end with nothing held does nothing
	cut_assert_true(s->blob_gc_pass_end());
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_set_options_calls()));

	// a step on its own: one set and one restore, nothing held
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0));
	cut_assert_equal_int(2, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_false(s->blob_gc_options_held());

	// a pass: the first step sets and holds, a busy step and the next steps
	// find them held, pass_end restores: 2 calls for the whole pass
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0, 0, true));
	cut_assert_equal_int(3, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_true(s->blob_gc_options_held());
	s->set_blob_gc_abort_once_for_test();
	cut_assert_equal_int(2, s->blob_gc_compact_step(0.0, 0, 0, true));
	cut_assert_true(s->blob_gc_options_held());
	int steps = 1;
	for (int i = 0; i < pass + 2 && steps < pass; i++) {
		int r = s->blob_gc_compact_step(0.0, 0, 0, true);
		cut_assert_operator(r, >=, 1);
		if (r == 1) {
			steps++;
		}
	}
	// a failed step in the pass (seam: CompactFiles answers IOError): counted, the options stay held
	s->set_blob_gc_abort_once_for_test(true);
	cut_assert_equal_int(-1, s->blob_gc_compact_step(0.0, 0, 0, true));
	cut_assert_true(s->blob_gc_options_held());
	cut_assert_equal_int(3, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_equal_int(1, static_cast<int>(s->get_blob_gc_compact_errors()));
	cut_assert_true(s->blob_gc_pass_end());
	cut_assert_false(s->blob_gc_options_held());
	cut_assert_equal_int(4, static_cast<int>(s->get_blob_gc_set_options_calls()));
	// pass_end again: nothing to put back
	cut_assert_true(s->blob_gc_pass_end());
	cut_assert_equal_int(4, static_cast<int>(s->get_blob_gc_set_options_calls()));

	// after the pass a step on its own sets and restores again
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0));
	cut_assert_equal_int(6, static_cast<int>(s->get_blob_gc_set_options_calls()));
	cut_assert_false(s->blob_gc_options_held());

	// the data is unchanged and a held pass that is closed over holds nothing
	cut_assert_equal_int(4 * keys, static_cast<int>(s->count()));
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "h7", out));
	cut_assert_equal_string(cold.c_str(), out.c_str());
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0, 0, true));
	cut_assert_true(s->blob_gc_options_held());
	s->close();
	cut_assert_false(s->blob_gc_options_held());
	s->open();
	cut_assert_true(s->blob_gc_pass_end());
	delete s;
	cut_remove_path(dir, NULL);
}

// A step starts only if, after writing its largest possible output (the SST
// and the live values of every blob file it may reference) and a margin (a
// tenth of it and 64 MiB), at least min_free_percent of the data dir stays
// free. It counts none of the files it replaces as freed: a compaction
// writes its output before they go, and a local backup checkpoint keeps
// them until the next backup (live on a tmpfs cluster, a pass right after a
// backup: 5.3G -> 7.7G of 8G). Refused: nothing done, answers 3, counted in
// low_space, not an error. min_free_percent 0 turns the check off; free
// space that cannot be read counts as full.
void test_blob_gc_compact_step_stops_below_free_floor() {
	const char* dir = "tmp_rocksdb_blob_gc_free_floor";
	cut_remove_path(dir, NULL);
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->set_blob_gc(true);
	s->set_target_file_size_for_test(1024);
	s->open();
	const string value(8192, 'v');
	for (int k = 0; k < 200; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), value));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	cut_assert_equal_int(0, s->compact_for_test());
	for (int k = 0; k < 200; k += 2) {
		cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(k), value));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	cut_assert_equal_int(0, s->compact_for_test());
	cut_assert_operator(s->blob_referencing_ssts(), >=, 2);
	// a local backup holds the current files, as the hourly one does
	string backup;
	cut_assert_equal_int(0, s->create_named_backup("20261122-090004", backup));
	const uint64_t GiB = 1ULL << 30, MiB = 1ULL << 20;
	int low = 0, done = 0;

	// the reviewed case: a step that may write 2.4 GiB with 2.1 GiB free of
	// 8 GiB is refused, whatever the floor
	s->set_blob_gc_step_need_for_test(static_cast<int64_t>(24 * GiB / 10));
	s->set_blob_gc_space_for_test(static_cast<int64_t>(21 * GiB / 10), 8 * GiB);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 25));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 1));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compactions()));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compact_errors()));
	cut_assert_equal_int(static_cast<int>(24 * GiB / 10 / MiB), static_cast<int>(s->get_blob_gc_last_need() / MiB));

	// the boundary: free = need + need/10 + 64 MiB + 25% of the capacity
	// compacts; a byte less is refused
	const uint64_t need = 100 * MiB, cap = 8 * GiB;
	const uint64_t enough = need + need / 10 + 64 * MiB + cap / 4;
	s->set_blob_gc_step_need_for_test(static_cast<int64_t>(need));
	s->set_blob_gc_space_for_test(static_cast<int64_t>(enough - 1), cap);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 25));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	s->set_blob_gc_space_for_test(static_cast<int64_t>(enough), cap);
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0, 25));
	cut_assert_equal_int(++done, static_cast<int>(s->get_blob_gc_compactions()));

	// a step that writes nothing still keeps the floor
	s->set_blob_gc_step_need_for_test(0);
	s->set_blob_gc_space_for_test(static_cast<int64_t>(cap / 4), cap);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 25));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	// free space that cannot be read counts as full
	s->set_blob_gc_space_for_test(static_cast<int64_t>(cap), 0);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 25));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	// below the garbage thresholds the space is not looked at
	cut_assert_equal_int(0, s->blob_gc_compact_step(1.01, 0, 25));
	cut_assert_equal_int(low, static_cast<int>(s->get_blob_gc_low_space()));
	// min_free_percent 0: no check
	s->set_blob_gc_space_for_test(0, cap);
	cut_assert_equal_int(1, s->blob_gc_compact_step(0.0, 0, 0));
	cut_assert_equal_int(++done, static_cast<int>(s->get_blob_gc_compactions()));

	// the estimate from the pick: the SST and the live bytes of every blob
	// file from its oldest on, so at least the live blob bytes when it
	// starts from the oldest blob file
	uint64_t total = 0, garbage = 0;
	cut_assert_true(s->blob_file_bytes(total, garbage));
	s->set_blob_gc_step_need_for_test(-1);
	s->set_blob_gc_space_for_test(static_cast<int64_t>(cap), cap);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 100));
	cut_assert_operator(s->get_blob_gc_last_need(), >, 0u);
	cut_notify("step estimate %llu bytes; blob files %llu bytes, garbage %llu",
		(unsigned long long)s->get_blob_gc_last_need(), (unsigned long long)total, (unsigned long long)garbage);
	cut_assert_operator(s->get_blob_gc_last_need(), >=, total - garbage);
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));
	// with the real data dir (statvfs; tmpfs also the memory cgroup), 100%
	// free after the step is never met
	s->set_blob_gc_space_for_test(-1, 0);
	cut_assert_equal_int(3, s->blob_gc_compact_step(0.0, 0, 100));
	cut_assert_equal_int(++low, static_cast<int>(s->get_blob_gc_low_space()));

	cut_assert_equal_int(done, static_cast<int>(s->get_blob_gc_compactions()));
	cut_assert_equal_int(0, static_cast<int>(s->get_blob_gc_compact_errors()));
	// the data is unchanged
	cut_assert_equal_int(200, static_cast<int>(s->count()));
	string out;
	for (int k = 0; k < 200; k += 37) {
		cut_assert_equal_int(0, storage_get_string(s, "k" + std::to_string(k), out));
		cut_assert_equal_string(value.c_str(), out.c_str());
	}
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}

// Blob GC peak (measurement, not run by CI): the test above compacts by hand
// and reads only the end state. This one leaves every flush and compaction
// to RocksDB, as flared runs it, and samples the data dir every 50 ms while
// an overwrite load runs and for 60 s after it, so the peak includes old blob
// files and their rewrites existing at the same time. Runs only when
// FLARE_BLOB_GC_SOAK_DIR names a directory (a tmpfs to measure RAM); GC on
// first, then off (the control), each in a fresh directory. Options are
// flared's defaults with the WAL retention used on tmpfs clusters
// (rocksdb-wal-ttl-seconds 10800, rocksdb-wal-size-limit-mb 1024).
namespace {
	struct dir_bytes {
		uint64_t all;		// every file under the dir (WAL archive included)
		uint64_t data;		// *.sst + *.blob
		uint64_t blob;		// *.blob
	};

	void sum_dir(const string& path, dir_bytes& b) {
		DIR* d = opendir(path.c_str());
		if (d == NULL) {
			return;
		}
		struct dirent* e;
		while ((e = readdir(d)) != NULL) {
			const string n = e->d_name;
			if (n == "." || n == "..") {
				continue;
			}
			const string f = path + "/" + n;
			struct stat st;
			if (lstat(f.c_str(), &st) != 0) {
				continue;	// removed by a compaction meanwhile
			}
			if (S_ISDIR(st.st_mode)) {
				sum_dir(f, b);
				continue;
			}
			const uint64_t sz = static_cast<uint64_t>(st.st_size);
			b.all += sz;
			const bool is_blob = n.size() > 5 && n.compare(n.size() - 5, 5, ".blob") == 0;
			const bool is_sst = n.size() > 4 && n.compare(n.size() - 4, 4, ".sst") == 0;
			if (is_blob) {
				b.blob += sz;
			}
			if (is_blob || is_sst) {
				b.data += sz;
			}
		}
		closedir(d);
	}

	struct soak_result {
		dir_bytes peak;		// each field's own maximum over the run
		dir_bytes end;		// after the load and 60 s of idle compaction
		uint64_t live;		// value bytes of the final items
		double seconds;
	};

	soak_result run_soak(const string& dir, bool gc) {
		cut_remove_path(dir.c_str(), NULL);
		mkdir(dir.c_str(), 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 512, 64, 3, 10800, 1024);
		s->set_blob_gc(gc);
		cut_assert_equal_int(0, s->open());
		// 40000 values of 8 KB (blob files) and 400000 of 200 B (inline)
		const int large = 40000, small = 400000;
		const string big(8192, 'b'), little(200, 's');
		for (int k = 0; k < large; k++) {
			cut_assert_equal_int(0, storage_set_string(s, "L" + std::to_string(k), big));
		}
		for (int k = 0; k < small; k++) {
			cut_assert_equal_int(0, storage_set_string(s, "S" + std::to_string(k), little));
		}
		soak_result r;
		memset(&r, 0, sizeof(r));
		std::atomic<bool> stop(false);
		std::thread sampler([&]() {
			while (!stop.load()) {
				dir_bytes b = {0, 0, 0};
				sum_dir(dir, b);
				r.peak.all = std::max(r.peak.all, b.all);
				r.peak.data = std::max(r.peak.data, b.data);
				r.peak.blob = std::max(r.peak.blob, b.blob);
				usleep(50 * 1000);
			}
		});
		struct timespec t0, t1;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		// 600000 overwrites of random keys, 1 in 3 a large value: about
		// 1.6 GB of blob writes, 5x the live blob values
		uint32_t rnd = 4242;
		for (int i = 0; i < 600000; i++) {
			rnd = rnd * 1103515245u + 12345u;
			const uint32_t x = rnd >> 8;
			if (x % 3 == 0) {
				cut_assert_equal_int(0, storage_set_string(s, "L" + std::to_string(x % large), big));
			} else {
				cut_assert_equal_int(0, storage_set_string(s, "S" + std::to_string(x % small), little));
			}
		}
		clock_gettime(CLOCK_MONOTONIC, &t1);
		sleep(60);
		stop.store(true);
		sampler.join();
		sum_dir(dir, r.end);
		r.live = static_cast<uint64_t>(large) * big.size() + static_cast<uint64_t>(small) * little.size();
		r.seconds = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
		cut_assert_equal_int(large + small, static_cast<int>(s->count()));
		string out;
		cut_assert_equal_int(0, storage_get_string(s, "L7", out));
		cut_assert_equal_string(big.c_str(), out.c_str());
		s->close();
		delete s;
		cut_remove_path(dir.c_str(), NULL);
		return r;
	}
}

void test_blob_gc_peak_on_tmpfs_soak() {
	const char* base = getenv("FLARE_BLOB_GC_SOAK_DIR");
	if (base == NULL || *base == '\0') {
		cut_omit("FLARE_BLOB_GC_SOAK_DIR is not set (measurement only)");
	}
	const soak_result on = run_soak(string(base) + "/gc-on", true);
	const soak_result off = run_soak(string(base) + "/gc-off", false);
	const soak_result* rs[2] = {&on, &off};
	const char* names[2] = {"GC on", "GC off"};
	for (int i = 0; i < 2; i++) {
		const soak_result& r = *rs[i];
		cut_notify("%s: load %.1f s; live values %llu; peak all %llu / data(sst+blob) %llu / blob %llu; after 60 s idle all %llu / data %llu / blob %llu",
			names[i], r.seconds, (unsigned long long)r.live,
			(unsigned long long)r.peak.all, (unsigned long long)r.peak.data, (unsigned long long)r.peak.blob,
			(unsigned long long)r.end.all, (unsigned long long)r.end.data, (unsigned long long)r.end.blob);
	}
	// GC must leave less blob data than the control
	cut_assert_operator(on.end.blob, <, off.end.blob);
}

// Blob GC pass peak (measurement, not run by CI; FLARE_BLOB_GC_SOAK_DIR as
// above): the extra space one blob_gc_compact_step pass takes while it runs.
// The copy has the shape seen live: built with GC off (30000 cold 8 KB values,
// 400000 values of 200 B, then 10000 hot 8 KB values overwritten 30% at a
// time for 15 rounds, flushed and compacted each round), reopened with GC on
// and SSTs cut at 64 KB so the pass has many steps. The data dir is sampled
// every 50 ms during the pass (no pause between steps).
void test_blob_gc_compact_pass_peak_soak() {
	const char* base = getenv("FLARE_BLOB_GC_SOAK_DIR");
	if (base == NULL || *base == '\0') {
		cut_omit("FLARE_BLOB_GC_SOAK_DIR is not set (measurement only)");
	}
	const string dir = string(base) + "/pass";
	cut_remove_path(dir.c_str(), NULL);
	mkdir(dir.c_str(), 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 512, 64, 3, 10800, 1024);
	s->set_blob_gc(false);
	s->set_target_file_size_for_test(64 * 1024);
	cut_assert_equal_int(0, s->open());
	const int cold = 30000, small = 400000, hot = 10000;
	const string big(8192, 'b'), little(200, 's');
	for (int k = 0; k < cold; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "C" + std::to_string(k), big));
	}
	for (int k = 0; k < small; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "S" + std::to_string(k), little));
	}
	for (int k = 0; k < hot; k++) {
		cut_assert_equal_int(0, storage_set_string(s, "H" + std::to_string(k), big));
	}
	cut_assert_equal_int(0, s->flush_for_test());
	cut_assert_equal_int(0, s->compact_for_test());
	uint32_t rnd = 777;
	for (int round = 0; round < 15; round++) {
		for (int k = 0; k < hot; k++) {
			rnd = rnd * 1103515245u + 12345u;
			if ((rnd >> 16) % 10 < 3) {
				cut_assert_equal_int(0, storage_set_string(s, "H" + std::to_string(k), big));
			}
		}
		cut_assert_equal_int(0, s->flush_for_test());
		cut_assert_equal_int(0, s->compact_for_test());
	}
	s->close();
	s->set_blob_gc(true);
	cut_assert_equal_int(0, s->open());

	dir_bytes start = {0, 0, 0};
	sum_dir(dir, start);
	uint64_t total0 = 0, garbage0 = 0;
	cut_assert_true(s->blob_file_bytes(total0, garbage0));
	const int pass = s->blob_referencing_ssts();
	dir_bytes peak = start;
	std::atomic<bool> stop(false);
	std::thread sampler([&]() {
		while (!stop.load()) {
			dir_bytes b = {0, 0, 0};
			sum_dir(dir, b);
			peak.all = std::max(peak.all, b.all);
			peak.data = std::max(peak.data, b.data);
			peak.blob = std::max(peak.blob, b.blob);
			usleep(50 * 1000);
		}
	});
	struct timespec t0, t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	int steps = 0;
	int r = s->blob_gc_compact_step(0.5, 0);
	while (r == 1 && ++steps < pass) {
		r = s->blob_gc_compact_step(0.0, 0);
	}
	clock_gettime(CLOCK_MONOTONIC, &t1);
	sleep(5);
	stop.store(true);
	sampler.join();
	dir_bytes end = {0, 0, 0};
	sum_dir(dir, end);
	uint64_t total1 = 0, garbage1 = 0;
	cut_assert_true(s->blob_file_bytes(total1, garbage1));
	const uint64_t live = static_cast<uint64_t>(cold + hot) * big.size() + static_cast<uint64_t>(small) * little.size();
	cut_notify("pass: %d SSTs, %d steps in %.1f s; blob %llu (garbage %llu) -> %llu (garbage %llu); data(sst+blob) start %llu, peak %llu (+%llu), end %llu; all files start %llu, peak %llu, end %llu; live values %llu",
		pass, steps, (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9,
		(unsigned long long)total0, (unsigned long long)garbage0,
		(unsigned long long)total1, (unsigned long long)garbage1,
		(unsigned long long)start.data, (unsigned long long)peak.data,
		(unsigned long long)(peak.data - start.data), (unsigned long long)end.data,
		(unsigned long long)start.all, (unsigned long long)peak.all, (unsigned long long)end.all,
		(unsigned long long)live);
	cut_assert_operator(garbage1, <, garbage0);
	cut_assert_equal_int(cold + small + hot, static_cast<int>(s->count()));
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "C7", out));
	cut_assert_equal_string(big.c_str(), out.c_str());
	s->close();
	delete s;
	cut_remove_path(dir.c_str(), NULL);
}

// SPACE-AWARE REBUILD (2026-10-04) used to discard the stale copy when two
// did not fit. Copy retention (design §9) replaced that rule: no room stops
// the rebuild (copy_capacity.h, test_copy_switch); nothing is discarded.

// The inputs of the rule are real: a DB with data has a non-zero local copy,
// and the space reading is known on a normal filesystem.
void test_rebuild_space_inputs() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "a", "alpha"));
	cut_assert_operator(s->local_copy_bytes(), >, static_cast<uint64_t>(0));
	cut_assert_operator(s->rebuild_space_available(), >, static_cast<int64_t>(0));
	cut_assert_equal_int(0, static_cast<int>(s->get_rebuild_stale_discarded()));
	drop_rocksdb(s, wal_master_dir);
}

// hard_reset(): the in-process Case-A recovery must wipe all data, clear the
// corruption latch, keep the DB usable, and reset curr_items to 0.
void test_hard_reset_wipes_and_recovers() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "a", "alpha"));
	cut_assert_equal_int(0, storage_set_string(s, "b", "bravo"));
	cut_assert_equal_int(2, static_cast<int>(s->count()));
	cut_assert_false(s->is_corrupted());

	cut_assert_equal_int(0, s->hard_reset());

	// data gone, counter reset, DB still writable
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	string out;
	cut_assert_operator(storage_get_string(s, "a", out), !=, 0);
	cut_assert_false(s->is_corrupted());
	cut_assert_operator(s->get_hard_reset(), >, static_cast<uint64_t>(0));
	cut_assert_equal_int(0, storage_set_string(s, "fresh", "value"));
	cut_assert_equal_int(0, storage_get_string(s, "fresh", out));
	cut_assert_equal_string("value", out.c_str());

	drop_rocksdb(s, wal_master_dir);
}

// verify_integrity() on a healthy DB reports clean and does not latch.
void test_verify_integrity_clean() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(0, s->verify_integrity());
	cut_assert_false(s->is_corrupted());
	cut_assert_equal_int(0, static_cast<int>(s->get_corruption_detected()));
	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// SAF-10b stage 1: generation identities and the all-or-nothing restore.
//
// These pin the four defects found in review of the first cut: a per-node
// counter cannot distinguish two histories (sequential promotion), a repeated
// reset returns to the same value, a failed persist left the node advertising
// an unchanged identity over changed data, and a failed cleanup at a restore
// boundary could still expose a half-restored copy.
// ---------------------------------------------------------------------------

namespace {
	// The sentinel swap_in_snapshot writes beside the DB directory.
	string restore_sentinel(const char* dir) {
		return string(dir) + "/.flare_restore_pending";
	}
}

// Two SEPARATE copies, each promoted in turn, must never advertise the same
// source epoch: their sequence spaces are unrelated, and a follower comparing
// numbers across them would apply one history's positions against another's.
void test_generation_epoch_unique_across_sequential_promotions() {
	storage_rocksdb* a = make_rocksdb(wal_master_dir);
	storage_rocksdb* b = make_rocksdb(wal_slave_dir);

	const string a0 = a->get_source_epoch();
	const string b0 = b->get_source_epoch();
	cut_assert_operator(a0.size(), >, static_cast<size_t>(0));
	cut_assert_operator(b0.size(), >, static_cast<size_t>(0));
	cut_assert_not_equal_string(a0.c_str(), b0.c_str());

	// Promote A, then promote B — the same number of advances on each.
	cut_assert_equal_int(0, a->advance_source_epoch());
	cut_assert_equal_int(0, b->advance_source_epoch());
	const string a1 = a->get_source_epoch();
	const string b1 = b->get_source_epoch();
	cut_assert_not_equal_string(a1.c_str(), a0.c_str());
	cut_assert_not_equal_string(b1.c_str(), b0.c_str());
	// The point of the test: equal advance counts, different identities.
	cut_assert_not_equal_string(a1.c_str(), b1.c_str());

	drop_rocksdb(a, wal_master_dir);
	drop_rocksdb(b, wal_slave_dir);
}

// A repeated hard reset must mint a NEW incarnation every time. With a
// counter, each reset re-initialised an empty DB and produced the same value,
// so a delivery issued against the previous copy would be accepted.
void test_generation_incarnation_unique_across_repeated_hard_reset() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string i0 = s->get_incarnation();
	const string e0 = s->get_source_epoch();
	cut_assert_operator(i0.size(), >, static_cast<size_t>(0));

	cut_assert_equal_int(0, s->hard_reset());
	const string i1 = s->get_incarnation();
	const string e1 = s->get_source_epoch();
	cut_assert_not_equal_string(i1.c_str(), i0.c_str());
	cut_assert_not_equal_string(e1.c_str(), e0.c_str());   // its history is gone too

	cut_assert_equal_int(0, s->hard_reset());
	const string i2 = s->get_incarnation();
	cut_assert_not_equal_string(i2.c_str(), i1.c_str());
	cut_assert_not_equal_string(i2.c_str(), i0.c_str());

	drop_rocksdb(s, wal_master_dir);
}

// Both identities survive a plain reopen unchanged: a process restart is not
// a history change and must not cost a rebuild.
void test_generations_survive_reopen() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string e = s->get_source_epoch();
	const string i = s->get_incarnation();
	drop_rocksdb_noremove(s);

	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(e.c_str(), s->get_source_epoch().c_str());
	cut_assert_equal_string(i.c_str(), s->get_incarnation().c_str());
	cut_assert_false(s->generations_broken());
	drop_rocksdb(s, wal_master_dir);
}

// SAF-08 (review 2026-10-05): the epoch records WHY it was minted, so a
// repair can tell a legitimately emptied source (bulk delete, same history)
// from an empty copy that was promoted. The reason survives a restart.
void test_source_epoch_reason_recorded_and_persisted() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("new", s->get_source_epoch_reason().c_str());
	cut_assert_equal_int(0, s->advance_source_epoch("promotion"));
	cut_assert_equal_string("promotion", s->get_source_epoch_reason().c_str());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	const string before = s->get_source_epoch();
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_equal_string("bulk", s->get_source_epoch_reason().c_str());
	cut_assert_operator(s->get_source_epoch() != before, ==, true);
	const string e = s->get_source_epoch();
	drop_rocksdb_noremove(s);

	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(e.c_str(), s->get_source_epoch().c_str());
	cut_assert_equal_string("bulk", s->get_source_epoch_reason().c_str());
	drop_rocksdb(s, wal_master_dir);
}

// SAF-08 (review 2026-10-05): rebuild evidence is recorded only for a clean
// rebuild (truncated first) whose dump succeeded from a source whose identity
// (master_id AND source epoch) was non-empty and unchanged from start to end.
void test_rebuild_evidence_rule() {
	cut_assert_true(storage_rocksdb::rebuild_evidence_valid(true, true, "M", "5:a", "M", "5:a"));
	// the source was re-promoted / restored / bulk-rewritten mid-dump
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, true, "M", "5:a", "M", "6:b"));
	// a different lineage answered at the end (source replaced)
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, true, "M", "5:a", "N", "5:a"));
	// the end probe failed or the source did not advertise an epoch
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, true, "M", "5:a", "", ""));
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, true, "M", "", "M", ""));
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, true, "", "5:a", "", "5:a"));
	// a merge dump (no truncate) or a failed dump
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(false, true, "M", "5:a", "M", "5:a"));
	cut_assert_false(storage_rocksdb::rebuild_evidence_valid(true, false, "M", "5:a", "M", "5:a"));
}

// The evidence survives a restart, is a reserved key (never served, never
// counted), and is dropped durably by clear, by ANY advance of this node's
// own source epoch (promotion, truncate) — so a later restart cannot bring
// it back over a changed copy.
void test_rebuild_evidence_persisted_and_cleared() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	cut_assert_true(storage_rocksdb::is_reserved_key(storage_rocksdb::kReplRebuiltFromKey));
	cut_assert_equal_int(-1, s->set_rebuilt_from("", "5:a"));
	cut_assert_equal_int(-1, s->set_rebuilt_from("M", ""));
	cut_assert_equal_string("", s->get_rebuilt_from_master_id().c_str());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "5:a"));
	cut_assert_equal_int(1, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);

	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("M", s->get_rebuilt_from_master_id().c_str());
	cut_assert_equal_string("5:a", s->get_rebuilt_from_epoch().c_str());
	cut_assert_equal_int(0, s->clear_rebuilt_from());
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);

	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	// promotion of this node clears it, durably
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "5:a"));
	cut_assert_equal_int(0, s->advance_source_epoch("promotion"));
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	// a truncate (bulk) clears it too
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "5:a"));
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_rebuilt_from_master_id().c_str());
	drop_rocksdb(s, wal_master_dir);
}

// R3-D: a rebuild attempt withdraws the advertised evidence but keeps it,
// durably and separately, as the evidence of the STORED copy — so the
// protection rule can still judge the copy after a restart. It never comes
// back as advertised evidence, and it is gone once the copy changes.
void test_suspended_evidence_survives_restart_and_never_readvertises() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_true(storage_rocksdb::is_reserved_key(storage_rocksdb::kReplRebuiltFromSuspendedKey));
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "5:a"));
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	// not advertised while the rebuild runs
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	cut_assert_equal_string("M", s->get_suspended_rebuilt_from_master_id().c_str());
	cut_assert_equal_string("5:a", s->get_suspended_rebuilt_from_epoch().c_str());
	// a second attempt (nothing advertised) keeps the stored copy's record
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	cut_assert_equal_string("5:a", s->get_suspended_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);

	// restart: still the stored copy's record, still NOT advertised
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	cut_assert_equal_string("M", s->get_suspended_rebuilt_from_master_id().c_str());
	cut_assert_equal_string("5:a", s->get_suspended_rebuilt_from_epoch().c_str());
	// new evidence (a completed clean rebuild) replaces it
	cut_assert_equal_int(0, s->set_rebuilt_from("N", "6:b"));
	cut_assert_equal_string("", s->get_suspended_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_suspended_rebuilt_from_epoch().c_str());
	cut_assert_equal_string("6:b", s->get_rebuilt_from_epoch().c_str());

	// the stored copy changes (a truncate advances the local history): gone
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	cut_assert_equal_string("6:b", s->get_suspended_rebuilt_from_epoch().c_str());
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_equal_string("", s->get_suspended_rebuilt_from_epoch().c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_suspended_rebuilt_from_epoch().c_str());
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());

	// an explicit clear (a merging dump) drops it durably
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "7:c"));
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	cut_assert_equal_int(0, s->clear_suspended_rebuilt_from());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("", s->get_suspended_rebuilt_from_epoch().c_str());
	drop_rocksdb(s, wal_master_dir);
}

// Copy retention (design §2, §4): the persistent copy identity and the
// crash-safe switch from a staging copy.
namespace {
	string read_file_s(const string& path) {
		string out;
		FILE* f = fopen(path.c_str(), "r");
		if (!f) return "";
		char buf[256];
		size_t n;
		while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
		fclose(f);
		while (!out.empty() && (out[out.size()-1] == '\n')) out.erase(out.size()-1);
		return out;
	}

	string get_value(storage_rocksdb* s, const string& key) {
		storage::entry e;
		e.key = key;
		storage::result r;
		if (s->get(e, r) < 0 || r != storage::result_none) return "(none)";
		return string(reinterpret_cast<const char*>(e.data.get()), e.size);
	}

	// a staging copy for attempt `a` in `dir`: built as its own DB in a
	// sibling dir, closed (durable), moved to dir/staging-<a>
	string make_staging_copy(const char* dir, const char* a, const string& key, const string& value) {
		const char sdir[] = "tmp_rocksdb_copy_staging_build";
		storage_rocksdb* t = make_rocksdb(sdir);
		storage_set_string(t, key, value);
		const string id = t->get_copy_id();
		drop_rocksdb_noremove(t);
		const string to = string(dir) + "/staging-" + a;
		cut_assert_equal_int(0, rename((string(sdir) + "/flare.rocksdb").c_str(), to.c_str()));
		cut_remove_path(sdir, NULL);
		return id;
	}
}

void test_copy_identity_persisted_mirrored_and_bumped() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string id = s->get_copy_id();
	cut_assert_true(!id.empty());
	cut_assert_true(storage_rocksdb::is_reserved_key(storage_rocksdb::kCopyIdKey));
	cut_assert_equal_string(id.c_str(), read_file_s(string(wal_master_dir) + "/flare.rocksdb/COPY_ID").c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(id.c_str(), s->get_copy_id().c_str());
	// a truncate replaces the content in place: same uuid, next generation
	cut_assert_equal_int(0, s->truncate(0));
	const string id2 = s->get_copy_id();
	cut_assert_equal_string(id.substr(0, id.rfind(':')).c_str(), id2.substr(0, id2.rfind(':')).c_str());
	cut_assert_true(id2 != id);
	cut_assert_equal_string(id2.c_str(), read_file_s(string(wal_master_dir) + "/flare.rocksdb/COPY_ID").c_str());
	drop_rocksdb(s, wal_master_dir);
}

// The two identity records disagree (a crash between the reserved-key write
// and the COPY_ID write, either order): NOT a normal healthy copy.
void test_copy_identity_records_disagree_is_inconsistent() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_true(s->copy_identity_consistent());
	const string id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string file = string(wal_master_dir) + "/flare.rocksdb/COPY_ID";
	// the key moved to a new generation, the file still names the old one
	FILE* f = fopen(file.c_str(), "w");
	fprintf(f, "%s-stale\n", id.c_str());
	fclose(f);
	s = make_rocksdb(wal_master_dir);
	cut_assert_false(s->copy_identity_consistent());
	drop_rocksdb_noremove(s);
	// the file is missing while the key exists
	unlink(file.c_str());
	s = make_rocksdb(wal_master_dir);
	cut_assert_false(s->copy_identity_consistent());
	// a successful generation move (a truncate replaces the content) makes
	// both records agree again
	cut_assert_equal_int(0, s->truncate(0));
	cut_assert_true(s->copy_identity_consistent());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_true(s->copy_identity_consistent());
	drop_rocksdb(s, wal_master_dir);
}

// The generation moves BEFORE the truncate deletes anything: a truncate that
// fails part-way has already left the old generation behind, so an approval
// for the old generation can never apply to the changed content.
void test_truncate_moves_the_generation_before_deleting() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "v");
	const string before = s->get_copy_id();
	cut_assert_equal_int(0, s->truncate(0));
	const string after = s->get_copy_id();
	cut_assert_true(after != before);
	cut_assert_equal_string(after.c_str(), read_file_s(string(wal_master_dir) + "/flare.rocksdb/COPY_ID").c_str());
	// a truncate stopped right after the identity moved (the state a crash
	// there leaves): the data is still there, but the copy already carries
	// the NEXT generation — the old generation never names changed content
	storage_set_string(s, "k2", "v2");
	const string before2 = s->get_copy_id();
	setenv("FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY", "1", 1);
	cut_assert_equal_int(-1, s->truncate(0));
	unsetenv("FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY");
	const string moved = s->get_copy_id();
	cut_assert_true(moved != before2);
	cut_assert_equal_int(1, static_cast<int>(s->count()));
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(moved.c_str(), s->get_copy_id().c_str());
	cut_assert_true(s->copy_identity_consistent());
	drop_rocksdb(s, wal_master_dir);
}

void test_switch_to_staging_retains_the_old_copy() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	const string new_id = make_staging_copy(wal_master_dir, "a1", "k", "new");
	cut_assert_equal_int(0, s->switch_to_staging("a1", new_id));
	cut_assert_equal_string(new_id.c_str(), s->get_copy_id().c_str());
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	cut_assert_equal_string(old_id.c_str(), read_file_s(string(wal_master_dir) + "/retained-a1/COPY_ID").c_str());
	cut_assert_equal_string("", read_file_s(string(wal_master_dir) + "/switch.intent").c_str());
	// a staging copy that is not the named one is refused
	const string other = make_staging_copy(wal_master_dir, "a2", "k", "x");
	cut_assert_equal_int(-1, s->switch_to_staging("a2", other + "-not"));
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	drop_rocksdb(s, wal_master_dir);
}

// The stats / metrics / follower paths read the storage without any storage
// lock. A copy switch closes the live handle and reopens it under the
// whole-lock for write: readers must wait, never touch the closed handle
// (CI 40729559672: flared died right after "copy closed" under load).
struct switch_readers_arg {
	storage_rocksdb* s;
	int stop;			// __atomic: set by the test thread, read by the readers
};

static void* switch_readers_main(void* p) {
	switch_readers_arg* a = static_cast<switch_readers_arg*>(p);
	string last;
	uint32_t scanned = 0, reaped = 0;
	bool more = false;
	while (!__atomic_load_n(&a->stop, __ATOMIC_ACQUIRE)) {
		a->s->get_repl_last_lsn();
		a->s->size();
		a->s->get_bulk_chain();
		a->s->has_bulk_pending();
		a->s->get_latest_sequence_number();
		a->s->reap_expired(time(NULL), 100, "", last, more, scanned, reaped, NULL);
	}
	return NULL;
}

void test_switch_to_staging_under_concurrent_readers() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "old");
	switch_readers_arg a;
	a.s = s;
	__atomic_store_n(&a.stop, 0, __ATOMIC_RELEASE);
	pthread_t th[4];
	for (int i = 0; i < 4; i++) {
		pthread_create(&th[i], NULL, switch_readers_main, &a);
	}
	for (int i = 0; i < 20; i++) {
		char at[16];
		snprintf(at, sizeof(at), "c%d", i);
		const string new_id = make_staging_copy(wal_master_dir, at, "k", "new");
		cut_assert_equal_int(0, s->switch_to_staging(at, new_id));
	}
	__atomic_store_n(&a.stop, 1, __ATOMIC_RELEASE);
	for (int i = 0; i < 4; i++) {
		pthread_join(th[i], NULL);
	}
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	drop_rocksdb(s, wal_master_dir);
}

// Deterministic form of the above: hold a reader between its _db NULL check
// and its use (test hook) for 300 ms and run the switch meanwhile. The switch
// closes the handle under the whole-lock for write, so it must not finish
// before the reader leaves; a lock-free reader lets it finish in the middle.
// Only the reader thread marks itself (thread-local), so the switch's own
// internal reads never stop in the hook. hook_reader_inside is __atomic.
static __thread bool hook_is_held_reader = false;
static int hook_reader_inside = 0;
static struct timespec hook_reader_end;	// written by the reader, read after join

static double ts_ms(const struct timespec& t) {
	return t.tv_sec * 1000.0 + t.tv_nsec / 1e6;
}

static void switch_reader_hook() {
	if (!hook_is_held_reader || __atomic_load_n(&hook_reader_inside, __ATOMIC_ACQUIRE)) {
		return;
	}
	__atomic_store_n(&hook_reader_inside, 1, __ATOMIC_RELEASE);
	usleep(300 * 1000);
}

static void* held_reader_main(void* p) {
	storage_rocksdb* s = static_cast<storage_rocksdb*>(p);
	hook_is_held_reader = true;
	s->get_repl_last_lsn();
	clock_gettime(CLOCK_MONOTONIC, &hook_reader_end);
	return NULL;
}

void test_switch_to_staging_waits_for_a_reader_inside_the_handle() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "old");
	const string new_id = make_staging_copy(wal_master_dir, "held", "k", "new");

	__atomic_store_n(&hook_reader_inside, 0, __ATOMIC_RELEASE);
	pthread_t th;
	storage_rocksdb::_test_hook_reader_checked = switch_reader_hook;
	pthread_create(&th, NULL, held_reader_main, s);
	for (int i = 0; i < 5000 && !__atomic_load_n(&hook_reader_inside, __ATOMIC_ACQUIRE); i++) {
		usleep(1000);
	}
	const int inside = __atomic_load_n(&hook_reader_inside, __ATOMIC_ACQUIRE);

	const int r = s->switch_to_staging("held", new_id);
	struct timespec switched;
	clock_gettime(CLOCK_MONOTONIC, &switched);
	pthread_join(th, NULL);
	storage_rocksdb::_test_hook_reader_checked = NULL;
	const string after = get_value(s, "k");
	// clean up before asserting: a failed assertion must not leave the store
	// open for the tests that follow
	drop_rocksdb(s, wal_master_dir);

	cut_assert_equal_int(1, inside);
	cut_assert_equal_int(0, r);
	// the switch returned only after the reader left the handle
	cut_assert_operator_double(ts_ms(switched), >=, ts_ms(hook_reader_end));
	cut_assert_equal_string("new", after.c_str());
}

// The expire reaper reads its candidates (key + version) and deletes them
// version-equal. A copy switch between the two installs another copy that may
// hold the same key at the same version, not expired (review of a8b9793): the
// delete must not reach it. The hook holds the reaper between its scan and its
// deletes for 300 ms while the test thread runs the switch.
static int reap_hook_inside = 0;	// __atomic

static void reap_scanned_hook() {
	__atomic_store_n(&reap_hook_inside, 1, __ATOMIC_RELEASE);
	usleep(300 * 1000);
}

struct reap_arg {
	storage_rocksdb* s;
	time_t now;
	uint32_t reaped;
	int rc;
};

static void* held_reaper_main(void* p) {
	reap_arg* a = static_cast<reap_arg*>(p);
	string last;
	bool more = false;
	uint32_t scanned = 0;
	a->rc = a->s->reap_expired(a->now, 100, "", last, more, scanned, a->reaped, NULL);
	return NULL;
}

void test_reap_does_not_delete_from_a_copy_switched_in_after_its_scan() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const time_t now = stats_object->get_timestamp();
	// live copy: k expired; staging copy: k not expired, at the same version
	storage_set_string_expire(s, "k", "old", now - 10);
	storage::entry live;
	live.key = "k";
	storage::result lr;
	s->get(live, lr, storage::behavior_skip_timestamp);
	const string new_id = make_staging_copy(wal_master_dir, "reap", "k", "new");

	__atomic_store_n(&reap_hook_inside, 0, __ATOMIC_RELEASE);
	storage_rocksdb::_test_hook_reap_scanned = reap_scanned_hook;
	reap_arg a;
	a.s = s;
	a.now = now;
	a.reaped = 0;
	a.rc = -2;
	pthread_t th;
	pthread_create(&th, NULL, held_reaper_main, &a);
	for (int i = 0; i < 5000 && !__atomic_load_n(&reap_hook_inside, __ATOMIC_ACQUIRE); i++) {
		usleep(1000);
	}
	const int inside = __atomic_load_n(&reap_hook_inside, __ATOMIC_ACQUIRE);
	const int r = s->switch_to_staging("reap", new_id);
	pthread_join(th, NULL);
	storage_rocksdb::_test_hook_reap_scanned = NULL;

	storage::entry now_e;
	now_e.key = "k";
	storage::result nr;
	s->get(now_e, nr);
	const string after = get_value(s, "k");
	drop_rocksdb(s, wal_master_dir);

	cut_assert_equal_int(1, inside);
	cut_assert_equal_int(0, r);
	cut_assert_equal_int(0, a.rc);
	cut_assert_equal_string("new", after.c_str());
	// the switched-in entry has the scanned version, so only the copy binding
	// (not the version check) kept it
	cppcut_assert_equal(live.version, now_e.version);
	cut_assert_equal_int(1, static_cast<int>(a.reaped));	// the old copy's k
}

// IN-PLACE RESTORE (docs/plan-inplace-restore-retention.md): the hook left
// staging-restore-<ts> (RESTORED marker) named in RESTORE.switch; the open
// switches it in and RETAINS the live copy, with no record (never reaped)
namespace {
	void write_s(const string& path, const string& text) {
		FILE* f = fopen(path.c_str(), "w");
		cut_assert_not_null(f);
		fputs(text.c_str(), f);
		fclose(f);
	}
	// a prepared in-place restore: staging-restore-1 holding k=restored
	string prepare_restore(const char* dir) {
		const string id = make_staging_copy(dir, "restore-1", "k", "restored");
		write_s(string(dir) + "/staging-restore-1/RESTORED", "");
		write_s(string(dir) + "/RESTORE.switch", "restore-1\n");
		return id;
	}
}

void test_in_place_restore_switches_in_and_retains_the_live_copy() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "live");
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string d = wal_master_dir;
	prepare_restore(wal_master_dir);
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("restored", get_value(s, "k").c_str());
	cut_assert_true(s->is_restored_unverified());
	cut_assert_equal_string(old_id.c_str(), read_file_s(d + "/retained-restore-1/COPY_ID").c_str());
	cut_assert_equal_string("", read_file_s(d + "/RESTORE.switch").c_str());
	cut_assert_equal_string("", read_file_s(d + "/switch.intent").c_str());
	// the retained copy has no record: the reaper keeps it even when every
	// other condition favours deletion (bound eligible, own Active)
	string rep;
	cut_assert_equal_int(0, s->reap_retained("any-master", "any-epoch", true, true, rep));
	cut_assert_true(rep.find("no record") != string::npos);
	struct stat st;
	cut_assert_equal_int(0, stat((d + "/retained-restore-1").c_str(), &st));
	drop_rocksdb(s, wal_master_dir);
}

void test_in_place_restore_interrupted_after_the_first_rename_completes_at_the_next_open() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "live");
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string d = wal_master_dir;
	const string new_id = prepare_restore(wal_master_dir);
	// the state a crash leaves after live -> retained, before staging -> live
	write_s(d + "/switch.intent", "attempt=restore-1\nold=" + old_id + "\nnew=" + new_id + "\nphase=prepared\n");
	cut_assert_equal_int(0, rename((d + "/flare.rocksdb").c_str(), (d + "/retained-restore-1").c_str()));
	s = make_rocksdb(wal_master_dir);
	// recovery rolled back, then the prepared restore was switched in again
	cut_assert_equal_string("restored", get_value(s, "k").c_str());
	cut_assert_equal_string(old_id.c_str(), read_file_s(d + "/retained-restore-1/COPY_ID").c_str());
	cut_assert_equal_string("", read_file_s(d + "/RESTORE.switch").c_str());
	drop_rocksdb(s, wal_master_dir);
}

void test_in_place_restore_naming_a_missing_copy_keeps_the_live_copy() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "live");
	drop_rocksdb_noremove(s);
	const string d = wal_master_dir;
	write_s(d + "/RESTORE.switch", "restore-9\n");
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("live", get_value(s, "k").c_str());
	cut_assert_equal_string("", read_file_s(d + "/RESTORE.switch").c_str());
	cut_assert_equal_string("restore-9", read_file_s(d + "/RESTORE.switch.failed").c_str());
	drop_rocksdb(s, wal_master_dir);
}

void test_in_place_restore_over_a_live_copy_without_identity_refuses_and_moves_nothing() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "live");
	drop_rocksdb_noremove(s);
	const string d = wal_master_dir;
	unlink((d + "/flare.rocksdb/COPY_ID").c_str());
	prepare_restore(wal_master_dir);
	storage_rocksdb* t = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(-1, t->open());
	delete t;
	struct stat st;
	cut_assert_equal_int(0, stat((d + "/staging-restore-1").c_str(), &st));
	cut_assert_equal_int(0, stat((d + "/flare.rocksdb").c_str(), &st));
	cut_assert_true(stat((d + "/retained-restore-1").c_str(), &st) != 0);
	cut_assert_equal_string("restore-1", read_file_s(d + "/RESTORE.switch").c_str());
	cut_remove_path(wal_master_dir, NULL);
}

// a crash right after live -> retained (before the staging rename and
// before the intent phase update): the next open ROLLS BACK
void test_switch_crash_after_first_rename_rolls_back_at_open() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string new_id = make_staging_copy(wal_master_dir, "a1", "k", "new");
	const string d = wal_master_dir;
	FILE* f = fopen((d + "/switch.intent").c_str(), "w");
	fprintf(f, "attempt=a1\nold=%s\nnew=%s\nphase=prepared\n", old_id.c_str(), new_id.c_str());
	fclose(f);
	cut_assert_equal_int(0, rename((d + "/flare.rocksdb").c_str(), (d + "/retained-a1").c_str()));
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(old_id.c_str(), s->get_copy_id().c_str());
	cut_assert_equal_string("old", get_value(s, "k").c_str());
	cut_assert_equal_string("", read_file_s(d + "/switch.intent").c_str());
	// the unfinished staging copy is removed only AFTER the intent was resolved
	cut_assert_equal_string("", read_file_s(d + "/staging-a1/COPY_ID").c_str());
	drop_rocksdb(s, wal_master_dir);
}

// concurrent seed (in-cluster rebuild): the WAL spool of an attempt that did not finish is removed at open, with its
// staging copy; a seed-spool-* directory (a standby's) and every other entry are left alone
void test_open_removes_an_unfinished_rebuild_spool() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string d = wal_master_dir;
	cut_assert_equal_string((d + "/rebuild-spool-a9").c_str(), s->rebuild_spool_path("a9").c_str());
	drop_rocksdb_noremove(s);
	mkdir((d + "/rebuild-spool-a9").c_str(), 0700);
	FILE* f = fopen((d + "/rebuild-spool-a9/1-5-1.wal").c_str(), "w");
	fputs("x", f);
	fclose(f);
	mkdir((d + "/seed-spool-keep").c_str(), 0700);
	s = make_rocksdb(wal_master_dir);
	struct stat st;
	cut_assert_true(stat((d + "/rebuild-spool-a9").c_str(), &st) != 0);
	cut_assert_equal_int(0, stat((d + "/seed-spool-keep").c_str(), &st));
	drop_rocksdb(s, wal_master_dir);
}

// the receiving side's options and what the stats show: the numbers while a reader runs, the aborts by reason
void test_seed_receive_options_and_stats() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_rocksdb::seed_receive_config c = s->get_seed_receive();
	cut_assert_true(c.concurrent);
	cppcut_assert_equal(static_cast<uint64_t>(0), c.spool_max_bytes);
	cppcut_assert_equal(120, c.max_lag_s);
	cppcut_assert_equal(static_cast<uint64_t>(64) << 20, c.reader_max_bps);
	s->set_seed_receive(false, 123, 7, 9);
	c = s->get_seed_receive();
	cut_assert_false(c.concurrent);
	cppcut_assert_equal(static_cast<uint64_t>(123), c.spool_max_bytes);
	cppcut_assert_equal(7, c.max_lag_s);
	cppcut_assert_equal(static_cast<uint64_t>(9), c.reader_max_bps);
	storage_rocksdb::seed_receive_stats st;
	s->get_seed_receive_stats(st);
	cut_assert_false(st.active);
	cut_assert_true(st.aborted.empty());
	s->note_seed_receive(true, 4096, 3);
	s->get_seed_receive_stats(st);
	cut_assert_true(st.active);
	cppcut_assert_equal(static_cast<uint64_t>(4096), st.spool_bytes);
	cppcut_assert_equal(static_cast<uint64_t>(3), st.reader_lag_seconds);
	s->note_seed_aborted("seed_wal_lost");
	s->note_seed_aborted("seed_wal_lost");
	s->note_seed_aborted("no_space");
	s->note_seed_receive(false, 4096, 3);		// an inactive reader shows no numbers
	s->get_seed_receive_stats(st);
	cut_assert_false(st.active);
	cppcut_assert_equal(static_cast<uint64_t>(0), st.spool_bytes);
	cppcut_assert_equal(static_cast<uint64_t>(0), st.reader_lag_seconds);
	cppcut_assert_equal(static_cast<uint64_t>(2), st.aborted["seed_wal_lost"]);
	cppcut_assert_equal(static_cast<uint64_t>(1), st.aborted["no_space"]);
	drop_rocksdb(s, wal_master_dir);
}

// a crash after staging -> live (intent phase stale): ROLL FORWARD
void test_switch_crash_after_second_rename_rolls_forward_at_open() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string new_id = make_staging_copy(wal_master_dir, "a1", "k", "new");
	const string d = wal_master_dir;
	FILE* f = fopen((d + "/switch.intent").c_str(), "w");
	fprintf(f, "attempt=a1\nold=%s\nnew=%s\nphase=prepared\n", old_id.c_str(), new_id.c_str());
	fclose(f);
	cut_assert_equal_int(0, rename((d + "/flare.rocksdb").c_str(), (d + "/retained-a1").c_str()));
	cut_assert_equal_int(0, rename((d + "/staging-a1").c_str(), (d + "/flare.rocksdb").c_str()));
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string(new_id.c_str(), s->get_copy_id().c_str());
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	cut_assert_equal_string(old_id.c_str(), read_file_s(d + "/retained-a1/COPY_ID").c_str());
	cut_assert_equal_string("", read_file_s(d + "/switch.intent").c_str());
	drop_rocksdb(s, wal_master_dir);
}

// an inconsistent state: the open is REFUSED and nothing is touched
void test_switch_inconsistent_state_refuses_open() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	const string d = wal_master_dir;
	FILE* f = fopen((d + "/switch.intent").c_str(), "w");
	fprintf(f, "attempt=a1\nold=%s\nnew=NEW:1\nphase=new_live\n", old_id.c_str());
	fclose(f);
	// live is the old copy, retained also claims... nothing; staging absent,
	// and a foreign retained copy: not in the table
	mkdir((d + "/retained-a1").c_str(), 0700);
	f = fopen((d + "/retained-a1/COPY_ID").c_str(), "w");
	fprintf(f, "FOREIGN:1\n");
	fclose(f);
	storage_rocksdb* t = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(-1, t->open());
	delete t;
	// nothing touched
	cut_assert_equal_string("FOREIGN:1", read_file_s(d + "/retained-a1/COPY_ID").c_str());
	cut_assert_true(read_file_s(d + "/switch.intent").find("attempt=a1") != string::npos);
	cut_remove_path(wal_master_dir, NULL);
}

// Copy retention phase 3 (design §3.2): a staged copy of a source that keeps
// changing while it is copied. The dump reads keys one at a time (not one
// point in time) while the source updates, deletes, re-creates and sets
// expiries; the epoch-bound replay of (L0, L1] then brings the staging copy
// to exactly the source's state at L1 — every key, value and expiry,
// including keys that never changed. The switch keeps the old copy, and the
// retained copy is deleted only under the §8 conditions.
namespace {
	struct entry_view {
		bool found;
		string value;
		time_t expire;
		uint32_t flag;
	};

	entry_view view(storage* s, const string& key) {
		entry_view v;
		storage::entry e;
		e.key = key;
		storage::result r;
		v.found = s->get(e, r, 0) == 0 && r != storage::result_not_found;
		v.expire = v.found ? e.expire : 0;
		v.flag = v.found ? e.flag : 0;
		if (v.found) v.value.assign(reinterpret_cast<const char*>(e.data.get()), e.size);
		return v;
	}

	// what op_dump's client does with one VALUE line: store the entry as sent
	void dump_one(storage* src, storage* dst, const string& key) {
		storage::entry e;
		e.key = key;
		storage::result r;
		if (src->get(e, r, 0) < 0 || r == storage::result_not_found) {
			return;		// gone by the time the iterator reached it
		}
		storage::result w;
		cut_assert_equal_int(0, dst->set(e, w, storage::behavior_dump));
	}

	int set_with(storage* s, const string& key, const string& value, time_t expire, uint32_t flag) {
		storage::entry e;
		e.key = key;
		e.flag = flag;
		e.expire = expire;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	string kname(int i) {
		char b[16];
		snprintf(b, sizeof(b), "k%03d", i);
		return b;
	}
}

void test_staged_dump_then_replay_matches_the_source_and_switches() {
	storage_rocksdb* src = make_rocksdb(wal_master_dir);
	storage_rocksdb* live = make_rocksdb(wal_slave_dir);
	storage_set_string(live, "k000", "stale-local");
	storage_set_string(live, "only-local", "stale");
	const string live_id = live->get_copy_id();
	for (int i = 0; i < 60; i++) {
		cut_assert_equal_int(0, storage_set_string(src, kname(i), "v0"));
	}
	const time_t future = time(NULL) + 3600;
	const uint64_t l0 = src->get_latest_sequence_number();
	const string epoch = src->get_source_epoch();
	const string mid = src->get_master_id();

	storage_rocksdb* stg = live->open_staging("t1", false);
	cut_assert_not_null(stg);
	cut_assert_true(stg->is_staging());
	cut_assert_true(stg->get_copy_id() != live_id);
	cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
	cut_assert_equal_string(epoch.c_str(), stg->get_source_epoch().c_str());

	// the "dump": key by key, with the source changing in between
	for (int i = 0; i < 60; i++) {
		if (i == 10) {
			storage_set_string(src, kname(40), "v1");			// updated before it is dumped
			storage_remove_key(src, kname(5));					// deleted after it was dumped
			storage_remove_key(src, kname(6));					// deleted and re-created after
			storage_set_string(src, kname(6), "v2");
			storage_set_string(src, kname(45), "tmp");			// updated then deleted before dumped
			storage_remove_key(src, kname(45));
			set_with(src, kname(7), "v3", future, 7);			// expiry and flags change after dumped
			set_with(src, kname(50), "v3", future, 9);			// ... and before dumped
			storage_set_string(src, "new-key", "v4");			// created (beyond the iterator)
		}
		dump_one(src, stg, kname(i));
	}
	storage_set_string(src, kname(1), "v5");					// after the dump, before L1
	storage_remove_key(src, kname(2));
	const uint64_t l1 = src->get_latest_sequence_number();
	cut_assert_true(l1 > l0);

	// the epoch-bound replay of (L0, L1]: a batch of ANOTHER history is refused
	vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
	cut_assert_equal_int(0, src->get_updates_since(l0 + 1, updates));
	cut_assert_true(!updates.empty());
	{
		uint64_t a = 0, k = 0;
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		cut_assert_equal_int(-1, stg->apply_wal_batch("other-epoch", "", updates[0].first, updates[0].second, a, k, why));
	}
	for (size_t i = 0; i < updates.size(); i++) {
		uint64_t a = 0, k = 0;
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		cut_assert_equal_int(0, stg->apply_wal_batch(epoch, "", updates[i].first, updates[i].second, a, k, why));
	}
	cut_assert_true(stg->get_repl_last_lsn() >= l1);

	// every key the source has (or does not have) at L1 is the same in staging
	vector<string> keys;
	for (int i = 0; i < 60; i++) keys.push_back(kname(i));
	keys.push_back("new-key");
	for (size_t i = 0; i < keys.size(); i++) {
		const entry_view a = view(src, keys[i]);
		const entry_view b = view(stg, keys[i]);
		cut_assert_equal_boolean(a.found, b.found, cut_message("key %s", keys[i].c_str()));
		cut_assert_equal_string(a.value.c_str(), b.value.c_str(), cut_message("key %s", keys[i].c_str()));
		cut_assert_equal_int(static_cast<int>(a.expire), static_cast<int>(b.expire), cut_message("key %s", keys[i].c_str()));
		cut_assert_equal_int(static_cast<int>(a.flag), static_cast<int>(b.flag), cut_message("key %s", keys[i].c_str()));
	}
	cut_assert_equal_string("v0", view(stg, kname(20)).value.c_str());		// never changed: present
	cut_assert_false(view(stg, kname(5)).found);
	cut_assert_equal_string("v2", view(stg, kname(6)).value.c_str());
	cut_assert_false(view(stg, kname(45)).found);
	cut_assert_false(view(stg, "only-local").found);							// nothing of the old copy

	// the live copy was never touched while staging was built
	cut_assert_equal_string("stale-local", view(live, "k000").value.c_str());

	// seal, switch: the old copy is retained, the new one is live
	const string new_id = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, live->switch_to_staging("t1", new_id));
	cut_assert_equal_string(new_id.c_str(), live->get_copy_id().c_str());
	cut_assert_true(live->copy_identity_consistent());
	cut_assert_equal_string(mid.c_str(), live->get_master_id().c_str());
	cut_assert_equal_string(epoch.c_str(), live->get_source_epoch().c_str());
	cut_assert_true(live->get_repl_last_lsn() >= l1);
	cut_assert_equal_string("v5", view(live, kname(1)).value.c_str());
	cut_assert_equal_int(static_cast<int>(src->count()), static_cast<int>(live->count()));
	cut_assert_equal_int(0, live->record_retained("t1", mid, epoch));
	cut_assert_equal_int(1, static_cast<int>(live->list_retained().size()));

	// §8: deleted only when all four conditions hold
	string report;
	cut_assert_equal_int(0, live->reap_retained(mid, epoch, true, false, report));		// not Active
	cut_assert_equal_int(0, live->reap_retained(mid, "E2", true, true, report));		// other history
	cut_assert_equal_int(0, live->reap_retained(mid, epoch, false, true, report));		// not eligible
	cut_assert_equal_int(1, static_cast<int>(live->list_retained().size()));
	cut_assert_equal_int(1, live->reap_retained(mid, epoch, true, true, report));
	cut_assert_equal_int(0, static_cast<int>(live->list_retained().size()));

	// the switched-in copy survives a restart unchanged
	drop_rocksdb_noremove(live);
	live = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string(new_id.c_str(), live->get_copy_id().c_str());
	cut_assert_true(live->copy_identity_consistent());
	cut_assert_equal_string("v2", view(live, kname(6)).value.c_str());
	drop_rocksdb(live, wal_slave_dir);
	drop_rocksdb(src, wal_master_dir);
}

// Design §5: one snapshot serve (or push) at a time per source, each in its
// own directory; a second request is answered busy; the slot is released by
// the removal; leftovers of a previous process are removed at open.
void test_snapshot_serve_one_at_a_time_in_its_own_dir() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_set_string(s, "k", "v");
	string p1, p2, p3;
	uint64_t q1 = 0, q2 = 0, q3 = 0;
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(p1, q1));
	cut_assert_true(s->is_snapshot_serving());
	cut_assert_true(p1.find("/snapshot.serve.") != string::npos);
	cut_assert_equal_int(-2, s->create_snapshot_checkpoint(p2, q2));		// busy
	cut_assert_equal_int(-1, s->remove_snapshot_checkpoint(string(wal_master_dir) + "/flare.rocksdb"));
	cut_assert_true(s->is_snapshot_serving());							// a refused removal releases nothing
	cut_assert_equal_int(0, s->remove_snapshot_checkpoint(p1));
	cut_assert_false(s->is_snapshot_serving());
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(p3, q3));
	cut_assert_true(p3 != p1);
	// a crash while serving: the directory is left; the next open removes it
	drop_rocksdb_noremove(s);
	struct stat st;
	cut_assert_equal_int(0, stat(p3.c_str(), &st));
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(-1, stat(p3.c_str(), &st));
	cut_assert_false(s->is_snapshot_serving());
	cut_assert_equal_string("v", view(s, "k").value.c_str());
	drop_rocksdb(s, wal_master_dir);
}

// Design §6 / §11.6: the quarantine marker is durable BEFORE the corrupt
// copy moves and before the empty copy exists; wherever a crash lands, the
// next open treats the live copy as the post-quarantine copy (not healthy).
// One generation; a verified staged switch replaces it and the marker goes
// with the retained copy under the §8 conditions.
void test_quarantine_marker_crash_points_and_one_generation() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	const string id0 = s->get_copy_id();
	string moved;
	cut_assert_equal_int(0, s->quarantine_reset(moved));
	cut_assert_true(s->is_quarantined());
	cut_assert_equal_string((d + "/quarantine-" + id0).c_str(), moved.c_str());
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	const string marker = read_file_s(d + "/quarantine.marker");
	cut_assert_true(marker.find("corrupt=" + id0) != string::npos);
	cut_assert_true(marker.find("empty=" + s->get_copy_id()) != string::npos);
	// restart: still the post-quarantine copy
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_quarantined());
	// one generation: a second quarantine stops, nothing moves
	const string id1 = s->get_copy_id();
	cut_assert_equal_int(-1, s->quarantine_reset(moved));
	cut_assert_equal_string("quarantine_full", s->get_rebuild_blocked().c_str());
	cut_assert_equal_string(id1.c_str(), s->get_copy_id().c_str());

	// a verified staged copy replaces it: no longer quarantined; the marker
	// and the retained (empty) copy go once bound and Active
	storage_rocksdb* stg = s->open_staging("q1", false);
	cut_assert_not_null(stg);
	storage_set_string(stg, "k", "rebuilt");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string nid = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, s->switch_to_staging("q1", nid));
	cut_assert_false(s->is_quarantined());
	cut_assert_equal_int(0, s->record_retained("q1", "M", "E"));
	string report;
	cut_assert_equal_int(0, s->reap_retained("M", "E", true, false, report));		// not Active yet
	cut_assert_true(!read_file_s(d + "/quarantine.marker").empty());
	cut_assert_equal_int(1, s->reap_retained("M", "E", true, true, report));
	cut_assert_equal_string("", read_file_s(d + "/quarantine.marker").c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_quarantined());
	struct stat st;
	cut_assert_equal_int(0, stat((d + "/quarantine-" + id0).c_str(), &st));		// the quarantined copy itself is kept
	drop_rocksdb(s, wal_slave_dir);

	// crash right after the marker (nothing moved yet): the live copy is
	// treated as the post-quarantine copy
	s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	drop_rocksdb_noremove(s);
	FILE* f = fopen((d + "/quarantine.marker").c_str(), "w");
	fprintf(f, "corrupt=X:1\n");
	fclose(f);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_quarantined());
	drop_rocksdb_noremove(s);
	// crash after the rename, before the empty copy: open creates an empty
	// copy, still quarantined
	cut_assert_equal_int(0, rename((d + "/flare.rocksdb").c_str(), (d + "/quarantine-X:1").c_str()));
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_quarantined());
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	drop_rocksdb(s, wal_slave_dir);
}

// Design §7 / §11.9: an approval names ONE copy and is used once. The
// request id is recorded before anything is deleted: a repeat (also after a
// crash between the two records) never runs again; a refused approval is
// consumed too. The live copy is discarded only on a non-master and only
// while its identity records agree.
void test_copy_discard_approval_is_named_and_one_shot() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	storage_rocksdb* stg = s->open_staging("r1", false);
	storage_set_string(stg, "k", "new");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string new_id = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, s->switch_to_staging("r1", new_id));
	string res;
	// another copy named: refused, and the request is consumed
	s->discard_copy("req1", "discard-retained", "NOT:1", true, res);
	cut_assert_equal_string("refused:no_such_copy", res.c_str());
	s->discard_copy("req1", "discard-retained", old_id, true, res);
	cut_assert_equal_string("already:refused:no_such_copy", res.c_str());
	cut_assert_equal_int(1, static_cast<int>(s->list_retained().size()));
	// the named retained copy: applied once
	s->discard_copy("req2", "discard-retained", old_id, true, res);
	cut_assert_equal_string("applied", res.c_str());
	cut_assert_equal_int(0, static_cast<int>(s->list_retained().size()));
	s->discard_copy("req2", "discard-retained", old_id, true, res);
	cut_assert_equal_string("already:applied", res.c_str());
	// a crash after "started" and before the result: never executed again
	FILE* f = fopen((d + "/approvals.log").c_str(), "a");
	fprintf(f, "req3 started\n");
	fclose(f);
	s->discard_copy("req3", "discard-before-copy", new_id, true, res);
	cut_assert_equal_string("already:started", res.c_str());
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	// the live copy: not of a master, only the named copy
	s->discard_copy("req4", "discard-before-copy", new_id, false, res);
	cut_assert_equal_string("refused:live_copy_of_a_master_or_serving_node", res.c_str());
	s->discard_copy("req5", "discard-before-copy", old_id, true, res);
	cut_assert_equal_string("refused:copy_changed", res.c_str());
	s->discard_copy("req6", "discard-before-copy", new_id, true, res);
	cut_assert_equal_string("applied", res.c_str());
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_true(s->get_copy_id() != new_id);
	// identity records disagree: the live copy is not discarded by approval
	const string cur = s->get_copy_id();
	drop_rocksdb_noremove(s);
	f = fopen((d + "/flare.rocksdb/COPY_ID").c_str(), "w");
	fprintf(f, "%s-stale\n", cur.c_str());
	fclose(f);
	s = make_rocksdb(wal_slave_dir);
	s->discard_copy("req7", "discard-before-copy", cur, true, res);
	cut_assert_equal_string("refused:identity_inconsistent", res.c_str());
	// the approvals record survives a restart
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	s->discard_copy("req2", "discard-retained", old_id, true, res);
	cut_assert_equal_string("already:applied", res.c_str());
	drop_rocksdb(s, wal_slave_dir);
}

// docs/spec.md "redundant copy": a discard writes copy.discarded BEFORE the
// wipe; the emptied copy is never promotable until a verified staged copy is
// switched in, and only that switch clears the marker (a new identity does not).
void test_copy_discard_marker_until_a_verified_copy_is_switched_in() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	string why, res;
	cut_assert_false(s->is_copy_discarded());
	cut_assert_false(s->promotion_forbidden(why));
	s->discard_copy("redundant:" + old_id + ":7", "discard-before-copy", old_id, true, res);
	cut_assert_equal_string("applied", res.c_str());
	struct stat st;
	cut_assert_equal_int(0, stat((d + "/copy.discarded").c_str(), &st));
	cut_assert_true(s->is_copy_discarded());
	cut_assert_true(s->promotion_forbidden(why));
	cut_assert_true(s->get_copy_id() != old_id);
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	// still forbidden after a restart
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->promotion_forbidden(why));
	// a verified staged copy switched in clears it
	storage_rocksdb* stg = s->open_staging("r1", false);
	storage_set_string(stg, "k", "new");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string new_id = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, s->switch_to_staging("r1", new_id));
	cut_assert_equal_int(-1, stat((d + "/copy.discarded").c_str(), &st));
	cut_assert_false(s->is_copy_discarded());
	cut_assert_false(s->promotion_forbidden(why));
	cut_assert_equal_string("new", get_value(s, "k").c_str());
	drop_rocksdb(s, wal_slave_dir);
}

namespace {
	// a gate that records its calls and answers a set reason
	struct fake_gate: public discard_commit_gate {
		string answer;
		string marker_path;
		int holds, releases, rechecks;
		bool held, marker_at_recheck;
		fake_gate(const string& a, const string& m): answer(a), marker_path(m), holds(0), releases(0), rechecks(0), held(false), marker_at_recheck(false) {}
		void hold() { holds++; held = true; }
		string recheck() {
			rechecks++;
			struct stat st;
			marker_at_recheck = stat(marker_path.c_str(), &st) == 0;
			cut_assert_true(held);
			return answer;
		}
		void release() { releases++; held = false; }
	};
}

// review of PR 279 (P1): the grant is checked again at the discard's commit
// point, under the gate; a grant gone stale meanwhile (map changed, expired)
// deletes nothing and leaves no marker. The gate is always released.
void test_copy_discard_gate_refusal_keeps_the_copy_and_writes_no_marker() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	string res;
	struct stat st;
	const char* stale[] = {"map_changed", "expired", "master_or_serving", "attempt_changed"};
	for (size_t i = 0; i < sizeof(stale) / sizeof(stale[0]); i++) {
		fake_gate g(stale[i], d + "/copy.discarded");
		const string rid = string("redundant:") + old_id + ":" + stale[i];
		s->discard_copy(rid, "discard-before-copy", old_id, true, res, &g);
		cut_assert_equal_string((string("refused:") + stale[i]).c_str(), res.c_str());
		cut_assert_equal_int(1, g.holds);
		cut_assert_equal_int(1, g.rechecks);
		cut_assert_equal_int(1, g.releases);
		cut_assert_false(g.held);
		cut_assert_equal_int(-1, stat((d + "/copy.discarded").c_str(), &st));
		cut_assert_false(s->is_copy_discarded());
		cut_assert_equal_string(old_id.c_str(), s->get_copy_id().c_str());
		cut_assert_equal_string("old", get_value(s, "k").c_str());
		// one-shot: the refused request is never run again
		fake_gate ok("", d + "/copy.discarded");
		s->discard_copy(rid, "discard-before-copy", old_id, true, res, &ok);
		cut_assert_equal_string((string("already:refused:") + stale[i]).c_str(), res.c_str());
		cut_assert_equal_int(0, ok.holds);
	}
	// still kept after a restart: nothing to finish at open
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string("old", get_value(s, "k").c_str());
	string why;
	cut_assert_false(s->promotion_forbidden(why));
	// a gate that holds: checked before the marker, the marker written, released
	fake_gate g("", d + "/copy.discarded");
	s->discard_copy("redundant:" + old_id + ":ok", "discard-before-copy", old_id, true, res, &g);
	cut_assert_equal_string("applied", res.c_str());
	cut_assert_false(g.marker_at_recheck);
	cut_assert_equal_int(1, g.holds);
	cut_assert_equal_int(1, g.releases);
	cut_assert_false(g.held);
	cut_assert_equal_int(0, stat((d + "/copy.discarded").c_str(), &st));
	cut_assert_true(s->promotion_forbidden(why));
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	drop_rocksdb(s, wal_slave_dir);
}

// A crash after the marker and before the wipe finished: the wipe is finished
// at open (the old data never serves again) and the marker stays.
void test_copy_discard_crash_finishes_the_wipe_at_open() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "old");
	const string old_id = s->get_copy_id();
	drop_rocksdb_noremove(s);
	FILE* f = fopen((d + "/copy.discarded").c_str(), "w");
	fprintf(f, "old=%s\n", old_id.c_str());
	fclose(f);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_true(s->get_copy_id() != old_id);
	string why;
	cut_assert_true(s->promotion_forbidden(why));
	// a marker whose wipe already finished (the live copy is another one) does not wipe again
	storage_set_string(s, "k2", "v");
	const string cur = s->get_copy_id();
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string(cur.c_str(), s->get_copy_id().c_str());
	cut_assert_equal_string("v", get_value(s, "k2").c_str());
	drop_rocksdb(s, wal_slave_dir);
}

// A grant is consumed once; a plain resume clears it.
void test_discard_grant_is_held_in_memory_and_cleared_by_resume() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	discard_grant g, got;
	g.pod_uid = "u";
	g.copy_id = s->get_copy_id();
	g.map_version = 3;
	cut_assert_false(s->take_discard_grant(got));
	s->set_rebuild_parked(true);
	s->set_discard_grant(g);
	cut_assert_false(s->is_rebuild_parked());
	cut_assert_true(s->take_discard_grant(got));
	cut_assert_equal_string("u", got.pod_uid.c_str());
	cut_assert_equal_int(3, static_cast<int>(got.map_version));
	cut_assert_false(s->take_discard_grant(got));
	s->set_rebuild_parked(true);
	s->set_discard_grant(g);
	s->set_rebuild_parked(true);
	s->resume_rebuild();
	cut_assert_false(s->take_discard_grant(got));
	drop_rocksdb(s, wal_slave_dir);
}

// The quarantine generation is freed only by an approval naming it.
void test_copy_discard_frees_the_quarantine_generation() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	const string id0 = s->get_copy_id();
	string moved, res;
	cut_assert_equal_int(0, s->quarantine_reset(moved));
	cut_assert_equal_int(-1, s->quarantine_reset(moved));
	cut_assert_equal_string("quarantine_full", s->get_rebuild_blocked().c_str());
	s->discard_copy("q1", "discard-quarantine", "OTHER:1", true, res);
	cut_assert_equal_string("refused:no_such_copy", res.c_str());
	s->discard_copy("q2", "discard-quarantine", id0, true, res);
	cut_assert_equal_string("applied", res.c_str());
	cut_assert_equal_string("", s->get_rebuild_blocked().c_str());
	struct stat st;
	cut_assert_equal_int(-1, stat((d + "/quarantine-" + id0).c_str(), &st));
	drop_rocksdb(s, wal_slave_dir);
}

// A copy put in place by a restore (RESTORED marker from the backup
// bootstrap / restore hook) is a different copy: a new, consistent identity.
// Without the marker, key-without-file stays inconsistent; such a live copy
// is still replaced by a verified staged copy (CI 37578618876 backup-restore:
// the switch refused 'live ?' forever) and retained under its key's id.
void test_restored_copy_and_switch_over_an_inconsistent_live() {
	const string d = wal_slave_dir;
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	const string id0 = s->get_copy_id();
	drop_rocksdb_noremove(s);
	unlink((d + "/flare.rocksdb/COPY_ID").c_str());
	FILE* f = fopen((d + "/flare.rocksdb/RESTORED").c_str(), "w");
	fclose(f);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->copy_identity_consistent());
	cut_assert_true(s->get_copy_id() != id0);
	struct stat st;
	cut_assert_equal_int(-1, stat((d + "/flare.rocksdb/RESTORED").c_str(), &st));
	cut_assert_equal_string("v", get_value(s, "k").c_str());
	const string id1 = s->get_copy_id();
	drop_rocksdb_noremove(s);
	// no marker, no COPY_ID: inconsistent
	unlink((d + "/flare.rocksdb/COPY_ID").c_str());
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->copy_identity_consistent());
	// a verified staged copy replaces it; the old one is retained under its key's id
	storage_rocksdb* stg = s->open_staging("i1", false);
	cut_assert_not_null(stg);
	storage_set_string(stg, "k", "rebuilt");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string nid = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, s->switch_to_staging("i1", nid));
	cut_assert_true(s->copy_identity_consistent());
	cut_assert_equal_string(nid.c_str(), s->get_copy_id().c_str());
	cut_assert_equal_string(id1.c_str(), read_file_s(d + "/retained-i1/COPY_ID").c_str());
	cut_assert_equal_string("rebuilt", get_value(s, "k").c_str());
	drop_rocksdb(s, wal_slave_dir);
}

// Design §10 (decision 2026-10-07, item 3): a blocked rebuild is parked until
// the operator resumes it; in_flight marks a running copy/switch; the bytes
// the kept copies take are reported.
void test_rebuild_park_resume_and_kept_copy_bytes() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_rebuild_parked());
	cut_assert_false(s->resume_rebuild());
	s->set_rebuild_parked(true);
	cut_assert_true(s->is_rebuild_parked());
	cut_assert_true(s->resume_rebuild());
	cut_assert_false(s->is_rebuild_parked());
	s->set_rebuild_in_flight(true);
	cut_assert_true(s->is_rebuild_in_flight());
	s->set_rebuild_in_flight(false);
	cut_assert_equal_int(0, static_cast<int>(s->bytes_with_prefix("retained-")));
	storage_rocksdb* stg = s->open_staging("b1", false);
	storage_set_string(stg, "k", string(4096, 'x'));
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string nid = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_operator(s->bytes_with_prefix("staging-"), >, static_cast<uint64_t>(0));
	cut_assert_equal_int(0, s->switch_to_staging("b1", nid));
	cut_assert_equal_int(0, static_cast<int>(s->bytes_with_prefix("staging-")));
	cut_assert_operator(s->bytes_with_prefix("retained-"), >, static_cast<uint64_t>(0));
	drop_rocksdb(s, wal_slave_dir);
}

// Decision 2026-10-08: the partial-copy marker is durable before the first
// change, survives a crash part-way, and goes only on success or when a
// different (verified) copy replaces the partial one.
void test_copy_partial_marker_survives_a_crash_and_clears_on_replacement() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_copy_partial());
	cut_assert_equal_int(0, s->mark_copy_partial("merging full dump"));
	storage_set_string(s, "k1", "v1");		// the merge changed something, then the process died
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_copy_partial());
	// success clears it
	cut_assert_equal_int(0, s->clear_copy_partial("merging full dump completed"));
	cut_assert_false(s->is_copy_partial());
	// left partial again, then a verified staged copy replaces it
	cut_assert_equal_int(0, s->mark_copy_partial("merging full dump"));
	storage_rocksdb* stg = s->open_staging("p1", false);
	cut_assert_true(s->is_copy_partial());		// staging does not touch the live copy's marker
	storage_set_string(stg, "k1", "full");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	const string nid = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	cut_assert_equal_int(0, s->switch_to_staging("p1", nid));
	cut_assert_false(s->is_copy_partial());
	drop_rocksdb(s, wal_slave_dir);
}

// Review 2026-10-08 P1: a marker or intent that cannot be read is never
// "absent". Deterministic injection (works under root too).
void test_unreadable_quarantine_and_partial_markers_fail_closed() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	string why;
	cut_assert_false(s->is_quarantined());
	cut_assert_false(s->promotion_forbidden(why));
	drop_rocksdb_noremove(s);
	// the quarantine marker cannot be read at open: treated as quarantined
	copy_fs::set_read_fault_for_test("quarantine.marker", EIO);
	s = make_rocksdb(wal_slave_dir);
	copy_fs::clear_read_faults_for_test();
	cut_assert_true(s->is_quarantined());
	cut_assert_true(s->promotion_forbidden(why));
	drop_rocksdb_noremove(s);
	// copy.partial cannot be checked: treated as part-way, not promotable
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_copy_partial());
	copy_fs::set_read_fault_for_test("copy.partial", EACCES);
	cut_assert_true(s->is_copy_partial());
	cut_assert_true(s->promotion_forbidden(why));
	copy_fs::clear_read_faults_for_test();
	cut_assert_false(s->is_copy_partial());
	drop_rocksdb(s, wal_slave_dir);
}

void test_unreadable_switch_intent_refuses_open_and_touches_nothing() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	drop_rocksdb_noremove(s);
	const string dir = wal_slave_dir;
	::mkdir((dir + "/staging-a1").c_str(), 0700);
	copy_fs::write_file_durable(dir + "/staging-a1", copy_fs::kCopyIdFile, "NEW:1\n");
	switch_intent in;
	in.attempt = "a1";
	in.old_id = "OLD:3";
	in.new_id = "NEW:1";
	in.phase = "prepared";
	cut_assert_equal_int(0, copy_fs::write_intent(dir, in));
	copy_fs::set_read_fault_for_test(copy_fs::kIntentFile, EIO);
	storage_rocksdb* t = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(-1, t->open());
	delete t;
	copy_fs::clear_read_faults_for_test();
	struct stat st;
	cut_assert_equal_int(0, ::stat((dir + "/staging-a1/COPY_ID").c_str(), &st));
	cut_assert_equal_int(0, ::stat((dir + "/" + copy_fs::kIntentFile).c_str(), &st));
	cut_assert_equal_int(0, ::stat((dir + "/flare.rocksdb").c_str(), &st));
	cut_remove_path(wal_slave_dir, NULL);
}

// Review P1 (running switch): the live copy is already retained, the next
// rename fails, and the intent cannot be read during recovery. Nothing is
// created where the live copy was; retained / staging / intent stay; the
// copy is not healthy; the same process does not retry or reset.
storage_rocksdb* staged_ready(const char* dir, string& nid) {
	storage_rocksdb* s = make_rocksdb(dir);
	storage_set_string(s, "k1", "old");
	storage_rocksdb* stg = s->open_staging("u1", false);
	storage_set_string(stg, "k1", "new");
	cut_assert_equal_int(0, stg->adopt_history("M", "E", 1));
	nid = stg->get_copy_id();
	cut_assert_equal_int(0, stg->seal());
	delete stg;
	return s;
}

void check_unresolved_switch(bool after_rename) {
	string nid;
	storage_rocksdb* s = staged_ready(wal_slave_dir, nid);
	const string dir = wal_slave_dir;
	copy_fs::set_rename_fault_for_test("/staging-u1", EIO, after_rename);
	copy_fs::set_read_fault_for_test(copy_fs::kIntentFile, EIO);
	cut_assert_equal_int(-1, s->switch_to_staging("u1", nid));
	cut_assert_true(s->is_switch_unresolved());
	struct stat st;
	if (!after_rename) {
		// no DB was created where the live copy was
		cut_assert_not_equal_int(0, ::stat((dir + "/flare.rocksdb").c_str(), &st));
		cut_assert_equal_int(0, ::stat((dir + "/staging-u1/COPY_ID").c_str(), &st));
	}
	cut_assert_equal_int(0, ::stat((dir + "/retained-u1").c_str(), &st));
	cut_assert_equal_int(0, ::stat((dir + "/" + copy_fs::kIntentFile).c_str(), &st));
	string why;
	cut_assert_true(s->promotion_forbidden(why));
	cut_assert_false(s->copy_identity_consistent());
	// the same process neither retries nor resets
	cut_assert_equal_int(-1, s->switch_to_staging("u1", nid));
	cut_assert_equal_int(-1, s->hard_reset());
	// no new copy in this process, and the intent's staging copy cannot be
	// removed through the storage API either
	cut_assert_null(s->open_staging("u2", false));
	string p2;
	cut_assert_equal_int(-1, s->make_staging_dir("u3", p2));
	cut_assert_equal_int(-1, s->remove_staging("u1"));
	cut_assert_not_equal_int(0, ::stat((dir + "/staging-u2").c_str(), &st));
	if (!after_rename) {
		cut_assert_not_equal_int(0, ::stat((dir + "/flare.rocksdb").c_str(), &st));
	}
	cut_assert_equal_int(0, ::stat((dir + "/retained-u1").c_str(), &st));
	copy_fs::clear_read_faults_for_test();
	delete s;
	// the next start resolves it from what is on disk
	storage_rocksdb* t = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(0, t->open());
	cut_assert_false(t->is_switch_unresolved());
	delete t;
	cut_remove_path(wal_slave_dir, NULL);
}

void test_running_switch_rename_fails_and_intent_unreadable_stays_unresolved() { check_unresolved_switch(false); }
void test_running_switch_fsync_fails_after_rename_and_intent_unreadable_stays_unresolved() { check_unresolved_switch(true); }

// recovery succeeds and the live directory IS the old copy again: reopened
void test_running_switch_rename_fails_with_readable_intent_rolls_back_and_reopens() {
	string nid;
	storage_rocksdb* s = staged_ready(wal_slave_dir, nid);
	const string old = s->get_copy_id();
	copy_fs::set_rename_fault_for_test("/staging-u1", EIO);
	cut_assert_equal_int(-1, s->switch_to_staging("u1", nid));
	copy_fs::clear_read_faults_for_test();
	cut_assert_false(s->is_switch_unresolved());
	cut_assert_equal_string(old.c_str(), s->get_copy_id().c_str());
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k1", out));
	cut_assert_equal_string("old", out.c_str());
	drop_rocksdb(s, wal_slave_dir);
}

// Review P1-6: the receipt of a bulk (truncate / flush_all) is written with
// the epoch's completion, atomically replacing a durable pending marker; a
// failed write is never reported as success; a crash at either boundary is
// recovered (receipt finalised at open) or stays visibly unproven.
void test_bulk_receipt_normal_failed_write_and_crash_before_epoch() {
	// normal
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	const string c0 = s->get_copy_id();
	cut_assert_equal_int(0, s->truncate(0));
	const string c1 = s->get_copy_id();
	cut_assert_not_equal_string(c0.c_str(), c1.c_str());
	cut_assert_false(s->has_bulk_pending());
	cut_assert_true(s->get_bulk_chain().find(c0 + " " + c1 + " " + s->get_source_epoch()) != string::npos);
	// the receipt write fails: truncate reports failure, the pending marker
	// stays, and the next open finalises the receipt (the epoch did advance)
	setenv("FLARE_TEST_BULK_RECEIPT_FAIL", "1", 1);
	cut_assert_equal_int(-1, s->truncate(0));
	unsetenv("FLARE_TEST_BULK_RECEIPT_FAIL");
	const string c2 = s->get_copy_id();
	cut_assert_true(s->has_bulk_pending());
	cut_assert_true(s->get_bulk_chain().find(c1 + " " + c2) == string::npos);
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->has_bulk_pending());
	cut_assert_true(s->get_bulk_chain().find(c1 + " " + c2 + " " + s->get_source_epoch()) != string::npos);
	// a crash after the copy id moved and BEFORE the epoch advanced: no receipt,
	// not after a reopen either (the bulk is not proven complete)
	const string e2 = s->get_source_epoch();
	setenv("FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY", "1", 1);
	cut_assert_equal_int(-1, s->truncate(0));
	unsetenv("FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY");
	const string c3 = s->get_copy_id();
	cut_assert_true(s->has_bulk_pending());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string(e2.c_str(), s->get_source_epoch().c_str());
	cut_assert_true(s->has_bulk_pending());
	cut_assert_true(s->get_bulk_chain().find(" " + c3 + " ") == string::npos);
	drop_rocksdb(s, wal_slave_dir);
}

// A SEED (the cross-cluster snapshot push replacing a destination master's
// copy) leaves a receipt like a bulk: pred copy -> succ copy with the
// inherited epoch, in the same batch as the restore marker, reason "seed";
// the chain the destination already carried stays (a bulk before the seed),
// the SOURCE's chain does not. A replica's pull (no seed) leaves none.
static void seed_swap(storage_rocksdb* master, storage_rocksdb* dest, bool seed) {
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, dest->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
	cut_assert_equal_int(0, dest->swap_in_snapshot(staging, cp_seq, seed));
}

void test_seed_receipt_chain_reason_and_reopen() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	// the source has a bulk of its own: its chain must not travel
	const string m0 = master->get_copy_id();
	cut_assert_equal_int(0, master->truncate(0));
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	cut_assert_true(master->get_bulk_chain().find(m0) != string::npos);
	// the destination has one too (before the seed)
	cut_assert_equal_int(0, storage_set_string(dest, "old", "x"));
	const string d0 = dest->get_copy_id();
	cut_assert_equal_int(0, dest->truncate(0));
	const string d1 = dest->get_copy_id();

	seed_swap(master, dest, true);
	const string d2 = dest->get_copy_id();
	cut_assert_not_equal_string(d1.c_str(), d2.c_str());
	cut_assert_not_equal_string(master->get_copy_id().c_str(), d2.c_str());
	cut_assert_equal_string("seed", dest->get_source_epoch_reason().c_str());
	cut_assert_equal_string(master->get_source_epoch().c_str(), dest->get_source_epoch().c_str());
	string chain = dest->get_bulk_chain();
	cut_assert_true(chain.find(d0 + " " + d1 + " ") != string::npos);
	cut_assert_true(chain.find(d1 + " " + d2 + " " + dest->get_source_epoch()) != string::npos);
	cut_assert_true(chain.find(m0) == string::npos);
	cut_assert_false(dest->has_bulk_pending());
	cut_assert_true(dest->copy_identity_consistent());

	// durable: the receipt, reason and identity survive a reopen
	drop_rocksdb_noremove(dest);
	dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string(d2.c_str(), dest->get_copy_id().c_str());
	cut_assert_equal_string("seed", dest->get_source_epoch_reason().c_str());
	cut_assert_true(dest->get_bulk_chain().find(d1 + " " + d2 + " " + dest->get_source_epoch()) != string::npos);
	cut_assert_true(dest->copy_identity_consistent());
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// ---- restore reservation (the receiver of a restore push) ----

static int refused_incr(storage* s, const string& key) {
	storage::entry e;
	e.key = key;
	storage::result r;
	return s->incr(e, 1, r, true, 0);
}

static int refused_remove(storage* s, const string& key) {
	storage::entry e;
	e.key = key;
	storage::result r;
	return s->remove(e, r, 0);
}

void test_restore_reservation_cas_and_double_reserve() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_pristine());
	cut_assert_false(s->is_restore_reserved());
	cut_assert_equal_int(0, s->reserve_restore("a"));
	cut_assert_true(s->is_restore_reserved());
	cut_assert_false(s->is_pristine());
	cut_assert_true(s->restore_reservation_held("a"));
	cut_assert_false(s->restore_reservation_held("b"));
	cut_assert_equal_int(1, s->reserve_restore("b"));		// a second restore is refused
	cut_assert_equal_int(1, s->reserve_restore("a"));
	cut_assert_true(s->restore_reservation_held("a"));
	// only the owner releases
	cut_assert_equal_int(0, s->release_restore("b"));
	cut_assert_true(s->restore_reservation_held("a"));
	cut_assert_equal_int(0, s->release_restore("a"));
	cut_assert_true(s->is_pristine());
	cut_assert_false(s->is_restore_reserved());
	// a database that took a client write is never reserved
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(1, s->reserve_restore("c"));
	cut_assert_false(s->is_restore_reserved());
	drop_rocksdb(s, wal_slave_dir);
}

void test_restore_reservation_refuses_every_client_write_path() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, s->reserve_restore("a"));
	cut_assert_equal_int(-1, storage_set_string(s, "k", "v"));
	cut_assert_equal_int(-1, refused_incr(s, "n"));
	cut_assert_equal_int(-1, refused_remove(s, "k"));
	cut_assert_equal_int(-1, s->truncate(0));
	// add / replace / append / prepend / cas / touch go through set()
	{
		const int behaviors[] = {
			storage::behavior_add, storage::behavior_replace, storage::behavior_append,
			storage::behavior_prepend, storage::behavior_cas };
		for (size_t i = 0; i < sizeof(behaviors) / sizeof(behaviors[0]); i++) {
			storage::entry e;
			e.key = "k";
			e.size = 1;
			shared_byte data(new uint8_t[1]);
			data.get()[0] = 'x';
			e.data = data;
			storage::result r;
			cut_assert_equal_int(-1, s->set(e, r, behaviors[i]));
		}
	}
	// nothing was stored, and the reservation is untouched (never "written")
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k", out));
	cut_assert_true(s->restore_reservation_held("a"));
	cut_assert_equal_int(0, s->release_restore("a"));
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));		// writable again
	drop_rocksdb(s, wal_slave_dir);
}

void test_restore_reservation_survives_reopen_empty_is_pristine() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, s->reserve_restore("a"));
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	// an empty database left reserved by a dead process: pristine again
	cut_assert_false(s->is_restore_reserved());
	cut_assert_true(s->is_pristine());
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	drop_rocksdb(s, wal_slave_dir);
}

void test_restore_reservation_recovery_of_a_non_empty_database_is_written() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, s->reserve_restore("a"));
	// a key that arrived without a client write (a replicated apply)
	{
		rocksdb::WriteBatch batch;
		batch.Put("stray", "v");
		cut_assert_equal_int(0, s->apply_batch_with_lsn(batch, 1));
	}
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_restore_reserved());
	cut_assert_false(s->is_pristine());			// fail closed
	cut_assert_equal_int(1, s->reserve_restore("b"));
	drop_rocksdb(s, wal_slave_dir);
}

void test_restore_swap_rechecks_the_reservation() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, dest->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
	// the reservation is gone (released) or another request's: nothing is swapped
	cut_assert_equal_int(0, dest->reserve_restore("a"));
	cut_assert_operator(dest->swap_in_snapshot(staging, cp_seq, true, false, "b"), <, 0);
	cut_assert_true(dest->restore_reservation_held("a"));
	string out;
	cut_assert_equal_int(-1, storage_get_string(dest, "k", out));
	cut_assert_equal_int(0, dest->release_restore("a"));
	cut_assert_operator(dest->swap_in_snapshot(staging, cp_seq, true, false, "a"), <, 0);
	cut_assert_equal_int(-1, storage_get_string(dest, "k", out));
	// the request's own reservation: swapped, and the reservation is gone
	cut_assert_equal_int(0, dest->reserve_restore("a"));
	cut_assert_equal_int(0, dest->swap_in_snapshot(staging, cp_seq, true, false, "a"));
	cut_assert_equal_int(0, storage_get_string(dest, "k", out));
	cut_assert_false(dest->is_restore_reserved());
	cut_assert_false(dest->restore_reservation_held("a"));
	cut_assert_equal_int(0, dest->release_restore("a"));
	cut_assert_equal_int(0, storage_get_string(dest, "k", out));
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// ---- snapshot PUSH tail (fail closed) ----------------------------------

namespace {
	// A push as the receiver sees it up to the swap: the master's checkpoint
	// swapped into `dest` as a seed that WAITS for its WAL tail. After the
	// checkpoint the master takes a replicated change (default family + labels
	// in the replication-metadata family, as a label/tombstone write does), so
	// the tail is what the master's WAL holds past the checkpoint.
	// tail_version: each push of the same master writes its tail entry with a
	// newer version (an equal one is not applied: the key already has it)
	void push_swap_held(storage_rocksdb* master, storage_rocksdb* dest, uint64_t& cp_seq,
			vector<pair<uint64_t, rocksdb::WriteBatch> >& tail, uint64_t tail_version = 900000) {
		string cp_path;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		storage::entry e = val_entry("after_cp", "tail", 1);
		cut_assert_equal_int(storage_rocksdb::apply_applied,
			master->apply_forwarded_change(master->get_source_epoch(), master->get_incarnation(), tail_version, e, false));
		string staging;
		cut_assert_equal_int(0, dest->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		cut_assert_equal_int(0, dest->swap_in_snapshot(staging, cp_seq, true, true));
		cut_assert_equal_int(0, master->get_updates_since(cp_seq, tail));
		cut_assert_operator(tail.size(), >=, static_cast<size_t>(1));
	}

	int apply_tail_rewritten(storage_rocksdb* dest, uint64_t cp_seq, vector<pair<uint64_t, rocksdb::WriteBatch> >& tail) {
		int applied = 0;
		for (size_t i = 0; i < tail.size(); i++) {
			if (tail[i].first <= cp_seq) {
				continue;
			}
			rocksdb::WriteBatch out;
			string why;
			cut_assert_equal_int(0, dest->rewrite_snapshot_tail_batch(tail[i].second, out, why));
			cut_assert_equal_int(0, dest->apply_batch_with_lsn(out, tail[i].first));
			applied++;
		}
		return applied;
	}
}

// The failure seen live (a pushed copy whose tail could not be applied,
// "Invalid column family specified in write batch"): the swap recreates the
// metadata family under another id, so a tail batch naming the SOURCE's id is
// refused by RocksDB. A tail batch that carries metadata-family rows is
// reproduced here (control: the raw batch is refused) ...
void test_push_tail_with_metadata_family_rows_is_refused_raw() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	bool raw_refused = false;
	for (size_t i = 0; i < tail.size(); i++) {
		if (tail[i].first > cp_seq && dest->apply_batch_with_lsn(tail[i].second, tail[i].first) < 0) {
			raw_refused = true;
		}
	}
	cut_assert_true(raw_refused);
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// ... and the receiver matches families by what they are: the data lands, the
// source's metadata rows do not.
void test_push_tail_with_metadata_family_rows_is_matched_by_family() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	cut_assert_operator(apply_tail_rewritten(dest, cp_seq, tail), >=, 1);
	string v;
	cut_assert_equal_int(0, storage_get_string(dest, "after_cp", v));
	cut_assert_equal_string("tail", v.c_str());
	cut_assert_equal_int(0, dest->complete_snapshot_tail());
	cut_assert_false(dest->snapshot_tail_pending());
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// What the receiver may not apply: a merge and a range delete are refused
// (they cannot be matched), and the reserved keys of the default family (this
// copy's identity and cursor) are dropped rather than overwritten.
void test_push_tail_rewrite_refuses_unmatchable_and_drops_reserved() {
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	string why;
	rocksdb::WriteBatch out;
	{
		rocksdb::WriteBatch in;
		in.Put("plain", "1");
		in.Put(storage_rocksdb::kReplMasterIdKey, "someone-else");
		cut_assert_equal_int(0, dest->rewrite_snapshot_tail_batch(in, out, why));
		cut_assert_equal_int(1, static_cast<int>(out.Count()));
	}
	{
		rocksdb::WriteBatch in;
		in.Merge("m", "x");
		cut_assert_equal_int(-1, dest->rewrite_snapshot_tail_batch(in, out, why));
		cut_assert_false(why.empty());
	}
	{
		rocksdb::WriteBatch in;
		in.DeleteRange("a", "z");
		cut_assert_equal_int(-1, dest->rewrite_snapshot_tail_batch(in, out, why));
	}
	drop_rocksdb(dest, wal_slave_dir);
}

// A tail that never completed leaves the swapped copy unfit: not promotable,
// reported partial, and discarded (not exposed) when the node restarts.
void test_push_tail_incomplete_copy_is_fail_closed() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	string why;
	cut_assert_true(dest->snapshot_tail_pending());
	cut_assert_true(dest->is_copy_partial());
	cut_assert_true(dest->promotion_forbidden(why));
	cut_assert_true(why.find("WAL tail") != string::npos);
	// the node restarts before anything else happens (a crash mid-tail): the
	// copy is discarded, not exposed
	drop_rocksdb_noremove(dest);
	dest = make_rocksdb(wal_slave_dir);
	string v;
	cut_assert_equal_int(-1, storage_get_string(dest, "k", v));
	cut_assert_false(dest->snapshot_tail_pending());
	cut_assert_false(dest->promotion_forbidden(why));
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// The tail fails while the process lives (bad batch, lost connection, no
// WEND): the swapped copy is discarded at once, so nothing of it is served and
// the sentinel does not discard a later good copy.
void test_push_tail_abandoned_copy_is_discarded_in_process() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	string v;
	cut_assert_equal_int(0, storage_get_string(dest, "k", v));
	dest->abandon_snapshot_tail("test");
	cut_assert_false(dest->snapshot_tail_pending());
	cut_assert_false(dest->is_copy_partial());
	cut_assert_equal_int(-1, storage_get_string(dest, "k", v));
	// a later write survives a restart: no stale sentinel discards it
	cut_assert_equal_int(0, storage_set_string(dest, "later", "x"));
	drop_rocksdb_noremove(dest);
	dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_get_string(dest, "later", v));
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// The discarded copy's receipt chain: the copy the push replaced is handed on
// to the empty copy that took its place, so a later push that completes still
// has a chain from the recorded copy to the new one (the operator adopts a
// seed only through that chain; the discard wipes the DB that held it). A
// chain that is not carried on would leave the operator refusing every
// rebuild from the re-seeded master (E2E snapshot-push-tail-failclosed 14).
void test_push_tail_abandon_keeps_receipt_chain_to_the_recorded_copy() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	const string recorded = dest->get_copy_id();
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	dest->abandon_snapshot_tail("test");
	const string empty_copy = dest->get_copy_id();
	cut_assert_operator(empty_copy != recorded, ==, true);
	cut_assert_true(dest->get_bulk_chain().find(recorded + " " + empty_copy + " ") != string::npos);
	// the push repeats and completes: the chain walks recorded -> empty -> seeded
	tail.clear();
	push_swap_held(master, dest, cp_seq, tail, 900001);
	apply_tail_rewritten(dest, cp_seq, tail);
	cut_assert_equal_int(0, dest->complete_snapshot_tail());
	const string chain = dest->get_bulk_chain();
	const string seeded = dest->get_copy_id();
	cut_assert_true(chain.find(recorded + " " + empty_copy + " ") != string::npos);
	cut_assert_true(chain.find(empty_copy + " " + seeded + " ") != string::npos);
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// The same chain across a RESTART: the node dies while the swapped copy still
// awaits its tail, the next start discards it by the sentinel — and the
// sentinel carried the replaced copy and its chain, so the empty copy that
// takes its place is linked from the recorded copy, and a re-push that
// completes still walks recorded -> empty -> seeded (no REBUILD HELD).
void test_push_tail_restart_discard_keeps_receipt_chain_to_the_recorded_copy() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	const string recorded = dest->get_copy_id();
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	drop_rocksdb_noremove(dest);
	dest = make_rocksdb(wal_slave_dir);
	string v;
	cut_assert_equal_int(-1, storage_get_string(dest, "k", v));
	const string empty_copy = dest->get_copy_id();
	cut_assert_operator(empty_copy != recorded, ==, true);
	cut_assert_true(dest->get_bulk_chain().find(recorded + " " + empty_copy + " ") != string::npos);
	// the sentinel is gone once the chain is recorded: a later write survives
	struct stat sb;
	cut_assert_operator(stat(restore_sentinel(wal_slave_dir).c_str(), &sb), !=, 0);
	// the push repeats and completes
	tail.clear();
	push_swap_held(master, dest, cp_seq, tail, 900001);
	apply_tail_rewritten(dest, cp_seq, tail);
	cut_assert_equal_int(0, dest->complete_snapshot_tail());
	const string chain = dest->get_bulk_chain();
	const string seeded = dest->get_copy_id();
	cut_assert_true(chain.find(recorded + " " + empty_copy + " ") != string::npos);
	cut_assert_true(chain.find(empty_copy + " " + seeded + " ") != string::npos);
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// An old-format (empty) sentinel discards the copy and records nothing.
void test_push_tail_restart_discard_with_empty_sentinel_records_no_chain() {
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	const string before = dest->get_copy_id();
	drop_rocksdb_noremove(dest);
	FILE* fp = fopen(restore_sentinel(wal_slave_dir).c_str(), "w");
	cut_assert_not_null(fp);
	fclose(fp);
	dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string("", dest->get_bulk_chain().c_str());
	struct stat sb;
	cut_assert_operator(stat(restore_sentinel(wal_slave_dir).c_str(), &sb), !=, 0);
	drop_rocksdb(dest, wal_slave_dir);
}

// A sentinel that cannot be read is NOT taken for an old-format empty one:
// open refuses and keeps the DB and the sentinel (discarding by it would
// drop the replaced copy's chain for good). Once readable, the start
// discards and records the chain as usual.
void test_push_tail_restart_discard_unreadable_sentinel_refuses_open() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	const string recorded = dest->get_copy_id();
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	drop_rocksdb_noremove(dest);
	copy_fs::set_read_fault_for_test(".flare_restore_pending", EIO);
	storage_rocksdb* s = new storage_rocksdb(wal_slave_dir, 32, 4, 16, 4, 2, 86400, 1024);
	const int r = s->open();
	delete s;
	copy_fs::clear_read_faults_for_test();
	cut_assert_equal_int(-1, r);
	struct stat sb;
	cut_assert_equal_int(0, stat(restore_sentinel(wal_slave_dir).c_str(), &sb));
	cut_assert_equal_int(0, stat((string(wal_slave_dir) + "/flare.rocksdb").c_str(), &sb));
	// readable again: discarded by the sentinel, chain recorded
	dest = make_rocksdb(wal_slave_dir);
	const string empty_copy = dest->get_copy_id();
	cut_assert_true(dest->get_bulk_chain().find(recorded + " " + empty_copy + " ") != string::npos);
	cut_assert_operator(stat(restore_sentinel(wal_slave_dir).c_str(), &sb), !=, 0);
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// A sentinel whose content is not "<copy id>" + chain lines is refused the
// same way (DB and sentinel kept).
void test_push_tail_restart_discard_malformed_sentinel_refuses_open() {
	const char* bad[] = {
		"copy id with spaces\n",
		"\npred-missing a b\n",
		"u1:1\nonly two\n",
		"u1:1\na b c d\n",
	};
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
		cut_assert_equal_int(0, storage_set_string(dest, "kept", "v"));
		drop_rocksdb_noremove(dest);
		FILE* fp = fopen(restore_sentinel(wal_slave_dir).c_str(), "w");
		cut_assert_not_null(fp);
		fputs(bad[i], fp);
		fclose(fp);
		storage_rocksdb* s = new storage_rocksdb(wal_slave_dir, 32, 4, 16, 4, 2, 86400, 1024);
		const int r = s->open();
		delete s;
		cut_assert_equal_int(-1, r, cut_message("sentinel content #%d", static_cast<int>(i)));
		struct stat sb;
		cut_assert_equal_int(0, stat(restore_sentinel(wal_slave_dir).c_str(), &sb));
		// the DB was not discarded
		unlink(restore_sentinel(wal_slave_dir).c_str());
		dest = make_rocksdb(wal_slave_dir);
		string out;
		cut_assert_equal_int(0, storage_get_string(dest, "kept", out));
		drop_rocksdb(dest, wal_slave_dir);
	}
}

// The completed tail: the copy is whole, promotable, and survives a restart.
void test_push_tail_completed_copy_is_kept() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	uint64_t cp_seq = 0;
	vector<pair<uint64_t, rocksdb::WriteBatch> > tail;
	push_swap_held(master, dest, cp_seq, tail);
	apply_tail_rewritten(dest, cp_seq, tail);
	cut_assert_equal_int(0, dest->complete_snapshot_tail());
	string why;
	cut_assert_false(dest->is_copy_partial());
	cut_assert_false(dest->promotion_forbidden(why));
	drop_rocksdb_noremove(dest);
	dest = make_rocksdb(wal_slave_dir);
	string v;
	cut_assert_equal_int(0, storage_get_string(dest, "k", v));
	cut_assert_equal_int(0, storage_get_string(dest, "after_cp", v));
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

void test_pull_swap_leaves_no_receipt_and_reason_inherited() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	const string d0 = dest->get_copy_id();
	seed_swap(master, dest, false);
	cut_assert_equal_string("inherited", dest->get_source_epoch_reason().c_str());
	cut_assert_true(dest->get_bulk_chain().find(d0) == string::npos);
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(master, wal_master_dir);
}

// Restore provenance (restore-isolated 5): a LIVE copy is never refused for
// its binding (its partition is the operator's decision) — the binding is
// recorded and re-recorded from the map, so its checkpoints carry where the
// data belongs; a malformed assignment is an error; an abandoned rebuild
// attempt keeps it, a completed full dump drops it.
void test_partition_binding_live_copy() {
	const string p0n1 = "v1 partition=0 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096";
	const string p1n2 = "v1 partition=1 partitions=2 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096";
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	string why;
	cut_assert_equal_string("", s->get_partition_binding().c_str());
	cut_assert_false(s->is_restored_unverified());
	cut_assert_equal_int(0, s->check_partition_binding(p0n1, true, why));
	cut_assert_equal_string(p0n1.c_str(), s->get_partition_binding().c_str());
	// moved by the operator (a recycled proxy, a zone swap): re-bound, not refused
	cut_assert_equal_int(0, s->check_partition_binding(p1n2, false, why));
	cut_assert_equal_string(p1n2.c_str(), s->get_partition_binding().c_str());
	// malformed / incomplete assignments are errors
	cut_assert_equal_int(-1, s->check_partition_binding("v1 partition=0", true, why));
	cut_assert_equal_int(-1, s->check_partition_binding("v2 partition=0 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096", true, why));
	// durable, and the binding is a reserved key (not user data)
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string(p1n2.c_str(), s->get_partition_binding().c_str());
	cut_assert_true(storage_rocksdb::is_reserved_key("__flare_partition_binding"));
	cut_assert_true(storage_rocksdb::is_reserved_key("__flare_restored_unverified"));
	// a rebuild ATTEMPT starting leaves the stored copy (and its binding) as
	// it is; a COMPLETED full dump replaces the content: the binding goes
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	cut_assert_equal_string(p1n2.c_str(), s->get_partition_binding().c_str());
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "2:e"));
	cut_assert_equal_string("", s->get_partition_binding().c_str());
	drop_rocksdb(s, wal_slave_dir);
}

namespace {
	// what the restore hook / backup bootstrap does: the live copy replaced by
	// the checkpoint, RESTORED marker, flared opens it
	storage_rocksdb* restore_into(const string& dir, const string& checkpoint) {
		const string live = dir + "/flare.rocksdb";
		cut_assert_equal_int(0, system(("rm -rf '" + live + "' && cp -a '" + checkpoint + "' '" + live + "' && touch '" + live + "/RESTORED'").c_str()));
		return make_rocksdb(dir.c_str());
	}
}

// A RESTORED copy serves as a master ONLY of the partition and routing rule
// its binding names (another partition — P1 of a two-partition cluster put
// into a one-partition cluster — or another hash is refused); a backup
// WITHOUT a binding is refused; the verified state is durable; the binding
// can be read from a checkpoint without opening it read-write.
void test_partition_binding_restored_copy() {
	const string p1n2 = "v1 partition=1 partitions=2 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096";
	const string p0n1 = "v1 partition=0 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096";
	const string p1n3 = "v1 partition=1 partitions=3 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096";
	const string p1hash = "v1 partition=1 partitions=2 size=1024 hash=simple resolver=modular hint=1 virtual=4096";
	const string d = wal_slave_dir;
	string why;
	// a bound copy (P1 of 2), backed up
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "v");
	cut_assert_equal_int(0, s->check_partition_binding(p1n2, true, why));
	string bound_ckpt;
	cut_assert_equal_int(0, s->create_named_backup("bound", bound_ckpt));
	// keep the checkpoints outside the data dir (copied BEFORE the dir goes)
	const string keep = d + "-keep";
	const int kept_bound = system(("rm -rf '" + keep + "' && mkdir -p '" + keep + "' && cp -a '" + bound_ckpt + "' '" + keep + "/bound'").c_str());
	// an unbound copy (a backup from before bindings), backed up
	drop_rocksdb(s, wal_slave_dir);
	cut_assert_equal_int(0, kept_bound);
	s = make_rocksdb(wal_slave_dir);
	storage_set_string(s, "k", "old");
	string unbound_ckpt;
	const int made_unbound = s->create_named_backup("unbound", unbound_ckpt);
	const int kept_unbound = made_unbound == 0 ? system(("cp -a '" + unbound_ckpt + "' '" + keep + "/unbound'").c_str()) : -1;
	// close BEFORE asserting: a failed assertion must not leave the shared
	// test directory locked for the tests that follow
	drop_rocksdb_noremove(s);
	cut_assert_equal_int(0, made_unbound);
	cut_assert_equal_int(0, kept_unbound);
	// read-only inspection (the hook's pre-replacement check)
	string b;
	bool ru = true;
	cut_assert_equal_int(0, storage_rocksdb::checkpoint_binding(keep + "/bound", b, ru));
	cut_assert_equal_string(p1n2.c_str(), b.c_str());
	cut_assert_false(ru);
	cut_assert_equal_int(0, storage_rocksdb::checkpoint_binding(keep + "/unbound", b, ru));
	cut_assert_equal_string("", b.c_str());
	cut_assert_equal_int(-1, storage_rocksdb::checkpoint_binding(keep + "/absent", b, ru));
	// restored P1-of-2 into a one-partition cluster's P0: refused
	s = restore_into(d, keep + "/bound");
	cut_assert_true(s->is_restored_unverified());
	cut_assert_equal_int(1, s->check_partition_binding(p0n1, true, why));
	cut_assert_true(why.find("RESTORED copy bound to") != string::npos);
	// the same partition under another routing rule: refused
	cut_assert_equal_int(1, s->check_partition_binding(p1hash, true, why));
	cut_assert_true(why.find("hash differs") != string::npos);
	// as a slave: refused (logged by the caller), the flag stays
	cut_assert_equal_int(1, s->check_partition_binding(p0n1, false, why));
	cut_assert_true(s->is_restored_unverified());
	// its own partition and routing rule as a master — the partition COUNT is
	// not compared (flared's count is not a stable fact): verified, durably,
	// and from then on bound to the map's binding
	cut_assert_equal_int(0, s->check_partition_binding(p1n3, true, why));
	cut_assert_false(s->is_restored_unverified());
	cut_assert_equal_string(p1n3.c_str(), s->get_partition_binding().c_str());
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_false(s->is_restored_unverified());
	cut_assert_equal_string("v", get_value(s, "k").c_str());
	drop_rocksdb_noremove(s);
	// a backup WITHOUT a binding: refused as a master (cannot be verified),
	// and the refusal survives a reopen
	s = restore_into(d, keep + "/unbound");
	cut_assert_true(s->is_restored_unverified());
	cut_assert_equal_int(1, s->check_partition_binding(p0n1, true, why));
	cut_assert_true(why.find("without a partition binding") != string::npos);
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_slave_dir);
	cut_assert_true(s->is_restored_unverified());
	cut_assert_equal_int(1, s->check_partition_binding(p0n1, true, why));
	cut_assert_equal_string("", s->get_partition_binding().c_str());
	// an ABANDONED rebuild attempt must not launder it: still unverified
	cut_assert_equal_int(0, s->suspend_rebuilt_from());
	cut_assert_true(s->is_restored_unverified());
	cut_assert_equal_int(1, s->check_partition_binding(p0n1, true, why));
	// a COMPLETED full dump replaced the content: flag and binding go, the
	// next Active assignment binds it
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "2:e"));
	cut_assert_false(s->is_restored_unverified());
	cut_assert_equal_int(0, s->check_partition_binding(p0n1, false, why));
	cut_assert_equal_string(p0n1.c_str(), s->get_partition_binding().c_str());
	drop_rocksdb(s, wal_slave_dir);
	cut_remove_path(keep.c_str(), NULL);
}

// An abandoned attempt (a failed dump, a refused gate, a crash) leaves the
// live copy as it was; a staging directory is never reused, and an
// unfinished one is removed at the next open.
void test_staging_abandoned_and_left_over() {
	storage_rocksdb* live = make_rocksdb(wal_slave_dir);
	storage_set_string(live, "k", "mine");
	const string id = live->get_copy_id();
	storage_rocksdb* stg = live->open_staging("t2", false);
	cut_assert_not_null(stg);
	storage_set_string(stg, "k", "partial");
	cut_assert_null(live->open_staging("t2", false));		// never reused
	delete stg;
	cut_assert_equal_int(0, live->remove_staging("t2"));
	cut_assert_equal_string("mine", view(live, "k").value.c_str());
	cut_assert_equal_string(id.c_str(), live->get_copy_id().c_str());
	// a crash while staging (no intent): the next open removes the leftover
	stg = live->open_staging("t3", false);
	cut_assert_not_null(stg);
	delete stg;
	drop_rocksdb_noremove(live);
	struct stat st;
	cut_assert_equal_int(0, stat((string(wal_slave_dir) + "/staging-t3").c_str(), &st));
	live = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(-1, stat((string(wal_slave_dir) + "/staging-t3").c_str(), &st));
	cut_assert_equal_string("mine", view(live, "k").value.c_str());
	// a retained copy without a record (crash between switch and record, or a
	// legacy source) is never deleted automatically
	mkdir((string(wal_slave_dir) + "/retained-old").c_str(), 0700);
	string report;
	cut_assert_equal_int(0, live->reap_retained("M", "E", true, true, report));
	cut_assert_equal_int(1, static_cast<int>(live->list_retained().size()));
	drop_rocksdb(live, wal_slave_dir);
}


// Evidence that cannot be persisted is never published; a clear that cannot
// be persisted still drops the in-memory copy and reports failure (the caller
// then refuses to rebuild).
void test_rebuild_evidence_persist_failure() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, s->set_rebuilt_from("M", "5:a"));
	s->close();
	cut_assert_equal_int(-1, s->clear_rebuilt_from());
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	cut_assert_equal_int(-1, s->set_rebuilt_from("M", "6:b"));
	cut_assert_equal_string("", s->get_rebuilt_from_epoch().c_str());
	delete s;
	s = NULL;
	cut_remove_path(wal_master_dir, NULL);
}

// A snapshot restore copies the SOURCE's files, including the source's own
// rebuild evidence; the restored copy must not inherit it.
void test_swap_in_snapshot_drops_source_rebuild_evidence() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k1", "v1"));
	cut_assert_equal_int(0, master->set_rebuilt_from("OLD", "1:x"));
	cut_assert_equal_int(0, slave->set_rebuilt_from("MINE", "2:y"));
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
	cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));
	cut_assert_equal_string("", slave->get_rebuilt_from_epoch().c_str());
	cut_assert_equal_string("", slave->get_rebuilt_from_master_id().c_str());
	drop_rocksdb_noremove(slave);
	slave = make_rocksdb(wal_slave_dir);
	cut_assert_equal_string("", slave->get_rebuilt_from_epoch().c_str());
	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// D2 (WSTR-0 audit): a FOLLOW reply that carries a batch but no EPOCH line
// is refused — no data and no cursor change (the verbatim apply is for
// reconstruction only).
void test_follow_reply_without_epoch_is_refused() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(s, "keep", "v"));
	const uint64_t cursor0 = s->get_repl_last_lsn();
	std::string reply = "LSN 5\r\nBATCH 12 0\r\n";
	reply += std::string(12, '\0');
	reply += "\r\nEND\r\n";
	shared_connection c(new connection_sstream(reply));
	op_repl_sync_wal op(c, s);
	cut_assert_equal_int(-1, op.run_client_follow(4, s->get_master_id(), s->get_source_epoch(), s->get_incarnation(), 10, 1 << 20));
	cut_assert_equal_int(op_repl_sync_wal::client_no_epoch, op.get_client_result());
	cppcut_assert_equal(cursor0, s->get_repl_last_lsn());
	cut_assert_equal_int(1, static_cast<int>(s->count()));
	cppcut_assert_equal(static_cast<uint64_t>(0), op.get_applied());
	drop_rocksdb(s, wal_slave_dir);
}

// D3: malformed, overflowing or out-of-range numbers in a reply are protocol
// errors with nothing applied — never an exception, never a huge allocation.
void test_follow_reply_bad_numbers_are_protocol_errors() {
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	const char* replies[] = {
		"EPOCH e 10\r\nLSN 99999999999999999999999\r\nBATCH 12 0\r\n",   // LSN overflow
		"EPOCH e 10\r\nLSN 5\r\nBATCH 5000000000 0\r\n",                   // over 1 GiB
		"EPOCH e 10\r\nLSN 5\r\nBATCH 3 0\r\nabc\r\n",                   // below a WriteBatch header
		"EPOCH e 10\r\nLSN 5\r\nBATCH abc 0\r\n",                          // not a number
		"EPOCH e 10\r\nLSN x\r\n",                                           // not a number
	};
	const uint64_t cursor0 = s->get_repl_last_lsn();
	for (size_t i = 0; i < sizeof(replies) / sizeof(replies[0]); i++) {
		shared_connection c(new connection_sstream(replies[i]));
		op_repl_sync_wal op(c, s);
		cut_assert_equal_int(-1, op.run_client_follow(4, s->get_master_id(), "e", s->get_incarnation(), 10, 1 << 20));
		cut_assert_equal_int(op_repl_sync_wal::client_protocol_error, op.get_client_result());
		cppcut_assert_equal(cursor0, s->get_repl_last_lsn());
		cppcut_assert_equal(static_cast<uint64_t>(0), op.get_applied());
	}
	drop_rocksdb(s, wal_slave_dir);
}

// A generation that cannot be persisted must leave the node UNAVAILABLE for
// replication, not advertising the old identity over changed data.
void test_generation_persist_failure_is_fail_closed() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_operator(s->get_source_epoch().size(), >, static_cast<size_t>(0));

	// Closing the handle makes every persist fail, which is the observable
	// stand-in for a write error at the moment of the advance.
	s->close();
	cut_assert_equal_int(-1, s->advance_source_epoch());
	cut_assert_true(s->generations_broken());
	cut_assert_equal_string("", s->get_source_epoch().c_str());
	cut_assert_equal_string("", s->get_incarnation().c_str());

	delete s;
	s = NULL;
	cut_remove_path(wal_master_dir, NULL);
}

// A restore interrupted anywhere between "old copy destroyed" and "cursor,
// generations and marker committed" leaves the sentinel behind; the next open
// must discard that copy rather than expose the source's data with our
// metadata unset.
void test_restore_sentinel_discards_half_restored_copy() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "survivor", "v"));
	const string before = s->get_incarnation();
	drop_rocksdb_noremove(s);

	// Simulate the crash window: the sentinel is on disk, the DB is not ours.
	FILE* fp = fopen(restore_sentinel(wal_master_dir).c_str(), "w");
	cut_assert_not_null(fp);
	fclose(fp);

	s = make_rocksdb(wal_master_dir);
	string out;
	cut_assert_operator(storage_get_string(s, "survivor", out), !=, 0);   // discarded
	cut_assert_equal_int(0, static_cast<int>(s->count()));
	cut_assert_operator(s->get_incarnation().size(), >, static_cast<size_t>(0));
	cut_assert_not_equal_string(before.c_str(), s->get_incarnation().c_str());
	cut_assert_false(s->generations_broken());
	drop_rocksdb(s, wal_master_dir);
}

// If the sentinel itself cannot be cleared, opening would discard the NEXT
// (good) restore as well, so open must refuse instead. A directory in its
// place makes unlink() fail deterministically.
void test_restore_sentinel_unremovable_refuses_open() {
	mkdir(wal_master_dir, 0700);
	cut_assert_equal_int(0, mkdir(restore_sentinel(wal_master_dir).c_str(), 0700));

	storage_rocksdb* s = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
	cut_assert_equal_int(-1, s->open());
	delete s;

	rmdir(restore_sentinel(wal_master_dir).c_str());
	cut_remove_path(wal_master_dir, NULL);
}

// A checkpoint that carries no source epoch cannot be identified, so the
// restore must be refused rather than completed against an unknown history.
void test_swap_in_snapshot_refuses_checkpoint_without_source_epoch() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	cut_assert_equal_int(0, storage_set_string(slave, "own", "mine"));

	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));

	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));

	// Strip the identity from the staged copy: open it and delete the key.
	// Every column family the checkpoint carries must be listed — it now has
	// the replication-metadata one as well.
	{
		rocksdb::DB* db = NULL;
		rocksdb::Options o;
		o.create_if_missing = false;
		vector<string> names;
		cut_assert_true(rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(o), staging, &names).ok());
		vector<rocksdb::ColumnFamilyDescriptor> descriptors;
		for (size_t i = 0; i < names.size(); i++) {
			descriptors.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions(o)));
		}
		vector<rocksdb::ColumnFamilyHandle*> handles;
		cut_assert_true(rocksdb::DB::Open(rocksdb::DBOptions(o), staging, descriptors, &handles, &db).ok());
		cut_assert_true(db->Delete(rocksdb::WriteOptions(), storage_rocksdb::kReplSourceEpochKey).ok());
		for (size_t i = 0; i < handles.size(); i++) {
			db->DestroyColumnFamilyHandle(handles[i]);
		}
		delete db;
	}

	const string before = slave->get_incarnation();
	cut_assert_operator(slave->swap_in_snapshot(staging, cp_seq), <, 0);
	// Refused: the identity did not move, and the node is not left claiming
	// a cursor for a history it cannot name.
	cut_assert_equal_string(before.c_str(), slave->get_incarnation().c_str());
	// Refused BEFORE the swap (pf-dev rc56 -> rc64, 2026-10-05): the local DB
	// is untouched — its own key is there, the source's is not. A refusal
	// after the swap left the source's full copy in place and the fallback
	// dump wrote a second one (OOM on tmpfs).
	string out;
	cut_assert_equal_int(0, storage_get_string(slave, "own", out));
	cut_assert_equal_string("mine", out.c_str());
	cut_assert_operator(storage_get_string(slave, "k", out), !=, 0);
	// and the staging copy can be removed (the client does it on refusal)
	struct stat st;
	cut_assert_equal_int(0, stat(staging.c_str(), &st));
	cut_assert_equal_int(0, slave->remove_snapshot_staging(staging));
	cut_assert_operator(stat(staging.c_str(), &st), !=, 0);
	cut_assert_operator(slave->remove_snapshot_staging(string(wal_slave_dir) + "/flare.rocksdb"), <, 0);

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// A successful restore inherits the source's epoch and mints a FRESH
// incarnation; restoring twice must not reuse the identity.
void test_restore_inherits_epoch_and_mints_incarnation() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));

	string incarnations[2];
	for (int round = 0; round < 2; round++) {
		string cp_path;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		string staging;
		cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));

		cut_assert_equal_string(master->get_source_epoch().c_str(), slave->get_source_epoch().c_str());
		incarnations[round] = slave->get_incarnation();
		cut_assert_operator(incarnations[round].size(), >, static_cast<size_t>(0));
		// The sentinel must be gone once the restore completed.
		struct stat sb;
		cut_assert_operator(stat(restore_sentinel(wal_slave_dir).c_str(), &sb), !=, 0);
	}
	cut_assert_not_equal_string(incarnations[0].c_str(), incarnations[1].c_str());

	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// truncate() replaces the history, so followers must see a different source
// epoch rather than a silently rewritten one.
void test_truncate_advances_source_epoch() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
	const string before = s->get_source_epoch();
	cut_assert_equal_int(0, s->truncate());
	cut_assert_not_equal_string(before.c_str(), s->get_source_epoch().c_str());
	drop_rocksdb(s, wal_master_dir);
}

// The order label is captured inside the key's critical section, so the next
// change to the SAME key always carries a strictly greater one — including
// the delete that follows a set, which is the resurrection counterexample.
void test_order_label_strictly_monotonic_per_key() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);

	storage::entry e1;
	e1.key = "k";
	e1.size = 1;
	e1.data = shared_byte(new uint8_t[1]);
	e1.data.get()[0] = 'a';
	storage::result r;
	cut_assert_equal_int(0, s->set(e1, r));
	cut_assert_operator(e1.seq_label, >, static_cast<uint64_t>(0));

	// An unrelated key's write may inflate the label, which is allowed.
	storage_set_string(s, "other", "x");

	storage::entry e2;
	e2.key = "k";
	storage::result r2;
	cut_assert_equal_int(0, s->remove(e2, r2));
	cut_assert_operator(e2.seq_label, >, e1.seq_label);

	drop_rocksdb(s, wal_master_dir);
}

// ---------------------------------------------------------------------------
// SAF-10b stage 2: the common apply rule (design §3.3 / §3.4 / §3.5).
//
// Both delivery paths reach storage through it, so these pin the three
// hazards the reviewer named: a newer forwarded value overtaken by an older
// WAL delivery, a delete followed by an older put, and the position never
// advancing over something that was not applied.
// ---------------------------------------------------------------------------

namespace {
	// Build the serialized entry a forwarded change carries.
	void fill_entry(storage::entry& e, const char* key, const char* value) {
		e.key = key;
		e.size = strlen(value);
		e.data = shared_byte(new uint8_t[e.size > 0 ? e.size : 1]);
		memcpy(e.data.get(), value, e.size);
		e.flag = 0;
		e.expire = 0;
		e.version = 1;
	}

	// Pull the value bytes a real write produced out of the WAL, so a batch
	// built here carries exactly what the stream would carry — no assumption
	// about the on-disk header layout is baked into the tests.
	struct value_grabber : public rocksdb::WriteBatch::Handler {
		string want_key;
		string value;
		bool found;
		value_grabber(const string& k): want_key(k), found(false) {}
		rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice& v) {
			if (cf == 0 && key.ToString() == this->want_key) {
				this->value = v.ToString();
				this->found = true;
			}
			return rocksdb::Status::OK();
		}
		rocksdb::Status DeleteCF(uint32_t, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		rocksdb::Status SingleDeleteCF(uint32_t, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		void LogData(const rocksdb::Slice&) {}
	};

	string serialized_entry(storage_rocksdb* scratch, const char* key, const char* value) {
		const uint64_t before = scratch->get_latest_sequence_number();
		cut_assert_equal_int(0, storage_set_string(scratch, key, value));
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		cut_assert_equal_int(0, scratch->get_updates_since(before + 1, updates));
		value_grabber g(key);
		for (size_t i = 0; i < updates.size(); i++) {
			updates[i].second.Iterate(&g);
		}
		cut_assert_true(g.found);
		return g.value;
	}
}

namespace {
	struct apply_args { storage_rocksdb* s; rocksdb::WriteBatch* b; int rc; };
	void* run_apply(void* a) {
		apply_args* x = static_cast<apply_args*>(a);
		x->rc = x->s->apply_batch_with_lsn(*x->b, 7);
		return NULL;
	}
	struct set_args { storage_rocksdb* s; int rc; };
	void* run_set(void* a) {
		set_args* x = static_cast<set_args*>(a);
		x->rc = storage_set_string(x->s, "race", "forwarded");
		return NULL;
	}
}

// copy-identity 11 investigation (2026-10-10): a replicated batch (WAL
// incremental sync of a Prepare replica) and a forwarded set() of the SAME key
// run concurrently. The batch is stopped between its existence check and its
// write (FLARE_TEST_APPLY_PAUSE_FILE); the set() is issued meanwhile. Without
// the slot locks both saw the key absent and both counted it (curr_items 2 for
// one key); with them the set() waits for the batch, finds the key, and the
// counter stays equal to the keys.
void test_replicated_batch_and_a_concurrent_set_count_one_key_once() {
	storage_rocksdb* scratch = make_rocksdb(wal_master_dir);
	const string value = serialized_entry(scratch, "race", "replicated");
	drop_rocksdb(scratch, wal_master_dir);
	storage_rocksdb* s = make_rocksdb(wal_slave_dir);
	const string pause = string(wal_slave_dir) + "-apply-pause";
	const string reached = pause + ".reached";
	unlink(reached.c_str());
	FILE* f = fopen(pause.c_str(), "w");
	cut_assert_not_null(f);
	fclose(f);
	setenv("FLARE_TEST_APPLY_PAUSE_FILE", pause.c_str(), 1);
	rocksdb::WriteBatch b;
	b.Put("race", value);
	apply_args aa = { s, &b, -9 };
	pthread_t ta;
	cut_assert_equal_int(0, pthread_create(&ta, NULL, run_apply, &aa));
	struct stat st;
	for (int i = 0; i < 500 && stat(reached.c_str(), &st) != 0; i++) {
		usleep(10000);
	}
	const bool paused = stat(reached.c_str(), &st) == 0;
	set_args sa = { s, -9 };
	pthread_t tb;
	cut_assert_equal_int(0, pthread_create(&tb, NULL, run_set, &sa));
	usleep(300000);		// the old code completed the set() here
	unlink(pause.c_str());
	pthread_join(ta, NULL);
	pthread_join(tb, NULL);
	unsetenv("FLARE_TEST_APPLY_PAUSE_FILE");
	unlink(reached.c_str());
	const uint32_t counted = s->count();
	const string got = get_value(s, "race");
	drop_rocksdb(s, wal_slave_dir);
	cut_assert_true(paused);
	cut_assert_equal_int(0, aa.rc);
	cut_assert_equal_int(0, sa.rc);
	cut_assert_equal_int(1, (int)counted);
	cut_assert_equal_string("forwarded", got.c_str());
}

// D7 (WSTR-0 audit): a follower stopped asynchronously may still finish its
// slice after its successor started. Its batches carry the generation it was
// started with; once the generation moves they are refused under the apply
// lock with nothing written, while the current generation applies.
void test_apply_refuses_a_stopped_followers_generation() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	rocksdb::WriteBatch b;
	b.Put(rocksdb::Slice("k"), rocksdb::Slice(serialized_entry(scratch, "k", "v")));
	const uint64_t old_gen = s->bump_follow_generation();
	const uint64_t new_gen = s->bump_follow_generation();   // stop + restart
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(-1, s->apply_wal_batch(epoch, inc, 10, b, applied, skipped, refusal, old_gen));
	cppcut_assert_equal(storage_rocksdb::apply_refused_stale_follower, refusal);
	cppcut_assert_equal(static_cast<uint64_t>(9), s->get_repl_last_lsn());
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "k", out));
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc, 10, b, applied, skipped, refusal, new_gen));
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("v", out.c_str());
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// History continuation under write load (a dev cluster, 200 writes/s): a replica that
// COMMITS a continued history must make every later group of the follower it
// had before harmless. The commit moves the follow generation under the same
// lock an apply decides under, and the epoch it left is refused as a stale
// follower (never as "another history", which makes the copy rebuild).
void test_history_commit_as_replica_makes_the_old_follower_stale() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	rocksdb::WriteBatch b;
	b.Put(rocksdb::Slice("late"), rocksdb::Slice(serialized_entry(scratch, "late", "v")));
	const uint64_t gen0 = s->bump_follow_generation();   // the old follower
	storage_rocksdb::pending_history in;
	in.hid = "p0-a1-load";
	in.partition = 0;
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:load";
	in.seq = 500;
	in.master_id = "new-master-id";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_true(s->history_replica_pending());
	cut_assert_equal_int(0, s->history_arm("p0-a1-load", 5, res));
	// before the commit the old follower's group applies (same history)
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(e0, inc, 10, b, applied, skipped, refusal, gen0));
	cut_assert_false(s->continuation_source_behind(""));
	cut_assert_equal_int(1, s->history_on_map(0, "succ:12121", "me:12121", 5));
	cut_assert_false(s->history_replica_pending());
	cut_assert_true(s->get_follow_generation() > gen0);
	cut_assert_equal_string(e0.c_str(), s->get_superseded_epoch().c_str());
	// after it: the old follower (its generation) and any follower still
	// carrying the old epoch are refused as STALE, nothing is written
	rocksdb::WriteBatch late;
	late.Put(rocksdb::Slice("late2"), rocksdb::Slice(serialized_entry(scratch, "late2", "v")));
	cut_assert_equal_int(-1, s->apply_wal_batch(e0, inc, 501, late, applied, skipped, refusal, gen0));
	cppcut_assert_equal(storage_rocksdb::apply_refused_stale_follower, refusal);
	cut_assert_equal_int(-1, s->apply_wal_batch(e0, inc, 501, late, applied, skipped, refusal, s->get_follow_generation()));
	cppcut_assert_equal(storage_rocksdb::apply_refused_stale_follower, refusal);
	cut_assert_equal_int(-1, s->apply_wal_batch(e0, inc, 501, late, applied, skipped, refusal, 0));
	cppcut_assert_equal(storage_rocksdb::apply_refused_stale_follower, refusal);
	cppcut_assert_equal(static_cast<uint64_t>(500), s->get_repl_last_lsn());
	string out;
	cut_assert_equal_int(-1, storage_get_string(s, "late2", out));
	// a follower of the continued history (new epoch, current generation)
	// continues from the committed cursor
	cut_assert_equal_int(0, s->apply_wal_batch("99:load", inc, 501, late, applied, skipped, refusal, s->get_follow_generation()));
	cut_assert_equal_int(0, storage_get_string(s, "late2", out));
	// the new master that has not committed yet still serves the epoch left
	cut_assert_true(s->continuation_source_behind(e0));
	cut_assert_true(s->continuation_source_behind(""));
	cut_assert_false(s->continuation_source_behind("98:another"));
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// The same group on a copy that did NOT continue: a real epoch mismatch is
// still "another history" (apply_refused_session -> the copy rebuilds), and
// a source answering another epoch is not "behind".
void test_a_real_epoch_mismatch_is_still_refused_as_another_history() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	rocksdb::WriteBatch b;
	b.Put(rocksdb::Slice("k"), rocksdb::Slice(serialized_entry(scratch, "k", "v")));
	const uint64_t gen = s->bump_follow_generation();
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(-1, s->apply_wal_batch("77:other", inc, 10, b, applied, skipped, refusal, gen));
	cppcut_assert_equal(storage_rocksdb::apply_refused_session, refusal);
	cut_assert_true(s->get_superseded_epoch().empty());
	cut_assert_false(s->continuation_source_behind(s->get_source_epoch()));
	cut_assert_false(s->continuation_source_behind(""));
	cppcut_assert_equal(static_cast<uint64_t>(9), s->get_repl_last_lsn());
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// Commit a replica continuation on `s` (it left master_id "old-master-id" and
// its current epoch); returns the epoch it left.
static string continue_replica_for_test(storage_rocksdb* s, const char* hid) {
	const string e0 = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_master_id("old-master-id"));
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	storage_rocksdb::pending_history in;
	in.hid = hid;
	in.partition = 0;
	in.successor = "succ:12121";
	in.from_epoch = e0;
	in.to_epoch = "99:load";
	in.seq = 500;
	in.master_id = "new-master-id";
	in.deadline_ms = wal_pin::now_ms() + 60000;
	string res;
	cut_assert_equal_int(0, s->history_replica_prepare(in, inc, res));
	cut_assert_equal_int(0, s->history_arm(hid, 5, res));
	cut_assert_equal_int(1, s->history_on_map(0, "succ:12121", "me:12121", 5));
	return e0;
}

// P1: the grace of a continued replica survives a restart of flared, bound to
// the epoch/master_id it left, and is not extended by the restart.
void test_continuation_evidence_survives_restart_and_expires_by_its_deadline() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_continuation_grace_ms(1500);
	const string e0 = continue_replica_for_test(s, "p0-a1-dur");
	cut_assert_true(s->continuation_source_behind(e0));
	drop_rocksdb_noremove(s);
	// restart inside the window: the evidence is back, bound to the old lineage
	s = make_rocksdb(wal_master_dir);
	cut_assert_equal_string("99:load", s->get_source_epoch().c_str());
	cut_assert_equal_string(e0.c_str(), s->get_superseded_epoch().c_str());
	cut_assert_true(s->continuation_source_behind(e0));
	cut_assert_true(s->continuation_source_behind(""));
	cut_assert_false(s->continuation_source_behind("98:another"));
	cut_assert_true(s->continuation_left_master_id("old-master-id"));
	cut_assert_false(s->continuation_left_master_id("unrelated-master-id"));
	cut_assert_false(s->continuation_left_master_id(""));
	// a restart does not restart the window: the persisted deadline stands
	drop_rocksdb_noremove(s);
	usleep(1700 * 1000);
	s = make_rocksdb(wal_master_dir);
	cut_assert_false(s->continuation_source_behind(e0));
	cut_assert_false(s->continuation_left_master_id("old-master-id"));
	drop_rocksdb(s, wal_master_dir);
}

// The successor reporting the committed epoch ends the exception, durably.
void test_continuation_evidence_is_cleared_when_the_successor_commits() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string e0 = continue_replica_for_test(s, "p0-a1-clr");
	// another epoch is not the successor's commit
	s->continuation_observe_source_epoch(e0);
	cut_assert_true(s->continuation_source_behind(e0));
	s->continuation_observe_source_epoch("99:load");
	cut_assert_false(s->continuation_source_behind(e0));
	cut_assert_false(s->continuation_left_master_id("old-master-id"));
	drop_rocksdb_noremove(s);
	s = make_rocksdb(wal_master_dir);
	cut_assert_false(s->continuation_source_behind(e0));
	cut_assert_false(s->continuation_left_master_id("old-master-id"));
	drop_rocksdb(s, wal_master_dir);
}

// P1 (review of f861c0b4): clearing the continuation evidence deletes from the
// DB, which a copy switch closes and replaces under the whole-lock for write.
// Deterministic form: the observer is held (hook) between taking its locks and
// its delete for 300 ms while the switch runs; the switch must wait for it, and
// the state after it is the switched copy's, with no evidence left.
static int cont_hook_inside = 0;	// __atomic
static struct timespec cont_observer_end;	// written by the observer, read after join

static void cont_before_delete_hook() {
	if (__atomic_exchange_n(&cont_hook_inside, 1, __ATOMIC_ACQ_REL)) {
		return;
	}
	usleep(300 * 1000);
}

static void* cont_observer_main(void* p) {
	static_cast<storage_rocksdb*>(p)->continuation_observe_source_epoch("99:load");
	clock_gettime(CLOCK_MONOTONIC, &cont_observer_end);
	return NULL;
}

void test_continuation_evidence_delete_waits_for_a_copy_switch() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	continue_replica_for_test(s, "p0-a1-sw");
	const string new_id = make_staging_copy(wal_master_dir, "contsw", "k", "new");
	__atomic_store_n(&cont_hook_inside, 0, __ATOMIC_RELEASE);
	storage_rocksdb::_test_hook_continuation_before_delete = cont_before_delete_hook;
	pthread_t th;
	pthread_create(&th, NULL, cont_observer_main, s);
	for (int i = 0; i < 5000 && !__atomic_load_n(&cont_hook_inside, __ATOMIC_ACQUIRE); i++) {
		usleep(1000);
	}
	const int inside = __atomic_load_n(&cont_hook_inside, __ATOMIC_ACQUIRE);
	const int r = s->switch_to_staging("contsw", new_id);
	struct timespec switched;
	clock_gettime(CLOCK_MONOTONIC, &switched);
	pthread_join(th, NULL);
	storage_rocksdb::_test_hook_continuation_before_delete = NULL;
	const string copy_id = s->get_copy_id();
	const bool behind = s->continuation_source_behind("");
	const string after = get_value(s, "k");
	drop_rocksdb(s, wal_master_dir);

	cut_assert_equal_int(1, inside);
	cut_assert_equal_int(0, r);
	cut_assert_operator_double(ts_ms(switched), >=, ts_ms(cont_observer_end));
	cut_assert_equal_string(new_id.c_str(), copy_id.c_str());
	cut_assert_false(behind);
	cut_assert_equal_string("new", after.c_str());
}

// The same race without a hook, many iterations: observers hammer the delete
// while every iteration re-arms the evidence and switches the copy. Must not
// crash; afterwards the live copy is the switched one and carries no evidence.
struct cont_race_arg {
	storage_rocksdb* s;
	int stop;			// __atomic
};

static void* cont_race_observer_main(void* p) {
	cont_race_arg* a = static_cast<cont_race_arg*>(p);
	while (!__atomic_load_n(&a->stop, __ATOMIC_ACQUIRE)) {
		a->s->continuation_observe_source_epoch("99:load");
	}
	return NULL;
}

void test_continuation_evidence_delete_races_copy_switches_without_crashing() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cont_race_arg a;
	a.s = s;
	__atomic_store_n(&a.stop, 0, __ATOMIC_RELEASE);
	pthread_t th[2];
	for (int i = 0; i < 2; i++) {
		pthread_create(&th[i], NULL, cont_race_observer_main, &a);
	}
	string new_id;
	for (int i = 0; i < 20; i++) {
		char hid[32], at[16];
		snprintf(hid, sizeof(hid), "p0-a1-race%d", i);
		snprintf(at, sizeof(at), "cr%d", i);
		continue_replica_for_test(s, hid);
		new_id = make_staging_copy(wal_master_dir, at, "k", "new");
		cut_assert_equal_int(0, s->switch_to_staging(at, new_id));
	}
	__atomic_store_n(&a.stop, 1, __ATOMIC_RELEASE);
	for (int i = 0; i < 2; i++) {
		pthread_join(th[i], NULL);
	}
	const string copy_id = s->get_copy_id();
	const bool behind = s->continuation_source_behind("");
	const string after = get_value(s, "k");
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_string(new_id.c_str(), copy_id.c_str());
	cut_assert_false(behind);
	cut_assert_equal_string("new", after.c_str());
}

// P2: the text client stream. A master_id_mismatch reply is waited for only
// when it names the master_id this copy left.
static int mismatch_result_for_test(storage_rocksdb* s, const char* reply_line) {
	shared_connection c(new connection_sstream(reply_line));
	op_repl_sync_wal op(c, s);
	op.run_client_follow(501, s->get_master_id(), s->get_source_epoch(), s->get_incarnation(), 10, 1 << 20);
	return op.get_client_result();
}

void test_master_id_mismatch_of_the_left_master_id_is_retried_within_the_grace() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	continue_replica_for_test(s, "p0-a1-p2a");
	cut_assert_equal_int(op_repl_sync_wal::client_server_error,
		mismatch_result_for_test(s, "SERVER_ERROR master_id_mismatch old-master-id\r\n"));
	drop_rocksdb(s, wal_master_dir);
}

void test_master_id_mismatch_of_an_unrelated_master_id_rebuilds_at_once() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	continue_replica_for_test(s, "p0-a1-p2b");
	cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch,
		mismatch_result_for_test(s, "SERVER_ERROR master_id_mismatch unrelated-master-id\r\n"));
	// an empty-epoch / empty-id reply does not grant the grace either
	cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch,
		mismatch_result_for_test(s, "SERVER_ERROR master_id_mismatch\r\n"));
	drop_rocksdb(s, wal_master_dir);
}

void test_master_id_mismatch_of_the_left_master_id_without_a_continuation_rebuilds() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, s->set_master_id("old-master-id"));
	cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch,
		mismatch_result_for_test(s, "SERVER_ERROR master_id_mismatch old-master-id\r\n"));
	drop_rocksdb(s, wal_master_dir);
}

void test_master_id_mismatch_of_the_left_master_id_after_the_grace_rebuilds() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	s->set_continuation_grace_ms(200);
	continue_replica_for_test(s, "p0-a1-p2c");
	usleep(400 * 1000);
	cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch,
		mismatch_result_for_test(s, "SERVER_ERROR master_id_mismatch old-master-id\r\n"));
	drop_rocksdb(s, wal_master_dir);
}

// A newer value arrives by forwarding; the WAL then delivers an older change
// for the same key. The newer value must stand.
void test_apply_rule_forwarded_newer_survives_older_wal() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string inc_for_batch = inc;

	storage::entry e;
	fill_entry(e, "k", "new");
	cppcut_assert_equal(storage_rocksdb::apply_applied,
		s->apply_forwarded_change(epoch, inc, 100, e, false));

	// The stream has already been followed up to 89, so a batch at 90
	// continues it (a gap would be refused — see the gap test).
	cut_assert_equal_int(0, s->set_repl_last_lsn(89));

	// An older WAL change for the same key, delivered afterwards.
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string old_bytes = serialized_entry(scratch, "k", "old");
	rocksdb::WriteBatch older;
	older.Put(rocksdb::Slice("k"), rocksdb::Slice(old_bytes));
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc_for_batch, 90, older, applied, skipped, refusal));
	cppcut_assert_equal(static_cast<uint64_t>(0), applied);
	cppcut_assert_equal(static_cast<uint64_t>(1), skipped);

	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("new", out.c_str());
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// pf-dev 2026-10-20: a plain stats used to SCAN the whole metadata family for
// the tombstone count. Now plain stats reads the last observation (no scan);
// `stats tombstones` counts exactly, one count at a time, giving way to a
// copy change, never publishing an incomplete or cancelled count.
namespace {
	void put_identity_records(storage_rocksdb* s, int puts, int deletes) {
		const string epoch = s->get_source_epoch();
		const string inc = s->get_incarnation();
		for (int i = 0; i < puts; i++) {
			storage::entry e;
			char k[32];
			snprintf(k, sizeof(k), "p%d", i);
			fill_entry(e, k, "v");
			s->apply_forwarded_change(epoch, inc, 10 + i, e, false);
		}
		for (int i = 0; i < deletes; i++) {
			storage::entry d;
			char k[32];
			snprintf(k, sizeof(k), "d%d", i);
			d.key = k;
			s->apply_forwarded_change(epoch, inc, 100000 + i, d, true);
		}
	}
	storage_rocksdb*	tomb_hook_storage = NULL;
	int					tomb_hook_calls = 0;
	int					tomb_hook_inner_rc = 0;
	string				tomb_hook_inner_why;
	pthread_t			tomb_hook_thread;
	bool				tomb_hook_thread_started = false;
	void* tomb_truncate_main(void*) {
		tomb_hook_storage->truncate();
		return NULL;
	}
	void tomb_hook_busy(storage_rocksdb* s) {
		if (tomb_hook_calls++ == 0) {
			uint64_t n = 0;
			tomb_hook_inner_rc = s->count_repl_tombstones(n, tomb_hook_inner_why);
		}
	}
	void tomb_hook_copy_change(storage_rocksdb* s) {
		if (tomb_hook_calls++ == 0) {
			tomb_hook_storage = s;
			tomb_hook_thread_started = pthread_create(&tomb_hook_thread, NULL, tomb_truncate_main, NULL) == 0;
			// deterministic: return only once the truncate is WAITING for the
			// whole-DB lock (bounded: 10 s)
			for (int i = 0; tomb_hook_thread_started && i < 1000 && s->debug_wholelock_writers_waiting() == 0; i++) {
				usleep(10 * 1000);
			}
		}
	}
}

// the live count equals the exact scan (the invariant every case below checks)
namespace {
	bool live_equals_exact(storage_rocksdb* s, uint64_t& live, uint64_t& exact) {
		const bool valid = s->get_repl_tombstones_live(live);
		exact = s->get_repl_tombstones();
		return valid && live == exact;
	}
}

void test_tombstone_live_count_forwarded_transitions() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	uint64_t live = 0, exact = 0;
	const uint64_t scans0 = s->get_repl_tombstone_scans();
	bool ok0 = s->get_repl_tombstones_live(live);   // seeded at open: 0
	const uint64_t l0 = live;
	const uint64_t scans1 = s->get_repl_tombstone_scans();   // reading it scans nothing
	storage::entry d1; d1.key = "k";
	s->apply_forwarded_change(epoch, inc, 10, d1, true);          // absent -> deleted: +1
	s->get_repl_tombstones_live(live); const uint64_t l1 = live;
	storage::entry d2; d2.key = "k";
	s->apply_forwarded_change(epoch, inc, 11, d2, true);          // deleted -> deleted: 0
	s->get_repl_tombstones_live(live); const uint64_t l2 = live;
	storage::entry p1; fill_entry(p1, "k", "v");
	s->apply_forwarded_change(epoch, inc, 12, p1, false);         // deleted -> put: -1
	s->get_repl_tombstones_live(live); const uint64_t l3 = live;
	storage::entry p2; fill_entry(p2, "k", "v2");
	s->apply_forwarded_change(epoch, inc, 13, p2, false);         // put -> put: 0
	storage::entry old; old.key = "k";
	const storage_rocksdb::apply_outcome refused = s->apply_forwarded_change(epoch, inc, 5, old, true);  // superseded: 0
	s->get_repl_tombstones_live(live); const uint64_t l4 = live;
	storage::entry d3; d3.key = "j";
	s->apply_forwarded_change(epoch, inc, 14, d3, true);          // absent -> deleted: +1
	const bool eq = live_equals_exact(s, live, exact);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_true(ok0);
	cppcut_assert_equal(static_cast<uint64_t>(0), l0);
	cppcut_assert_equal(scans0, scans1);
	cppcut_assert_equal(static_cast<uint64_t>(1), l1);
	cppcut_assert_equal(static_cast<uint64_t>(1), l2);
	cppcut_assert_equal(static_cast<uint64_t>(0), l3);
	cut_assert_true(refused != storage_rocksdb::apply_applied);
	cppcut_assert_equal(static_cast<uint64_t>(0), l4);
	cut_assert_true(eq);
	cppcut_assert_equal(static_cast<uint64_t>(1), live);
}

// a decoded WAL batch touching the same key twice: the in-batch overlay
// counts absent -> deleted (+1), deleted -> deleted (0); the collection that
// runs in the same window drops what the position passed (-dropped). The
// live count stays equal to the exact scan throughout.
void test_tombstone_live_count_wal_batch_overlay_and_collection() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	uint64_t live = 0, exact = 0;
	// a forwarded delete far ahead (label 1000): not collectable by this batch
	storage::entry far; far.key = "far";
	s->apply_forwarded_change(epoch, inc, 1000, far, true);
	cut_assert_equal_int(0, s->set_repl_last_lsn(9));
	rocksdb::WriteBatch b;
	b.Delete("w");
	b.Delete("w");
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	const int r = s->apply_wal_batch(epoch, inc, 10, b, applied, skipped, refusal);
	const uint64_t dropped = s->get_repl_tombstones_dropped();
	const bool eq = live_equals_exact(s, live, exact);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(0, r);
	cut_assert_true(eq);
	// "far" stays; "w" (labels 10, 11 <= the new position 11) may be collected
	cppcut_assert_equal(static_cast<uint64_t>(2) - (dropped > 0 ? 1 : 0), live);
}

void test_tombstone_live_count_raw_batch_overlay_and_seed_at_reopen() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	uint64_t live = 0, exact = 0;
	// one raw batch, the same key twice: absent -> tombstone -> not: 0;
	// another key: absent -> tombstone: +1
	rocksdb::WriteBatch b1;
	b1.Put(s->debug_meta_cf(), "x", "2:e|5|1");
	b1.Put(s->debug_meta_cf(), "x", "2:e|6|0");
	b1.Put(s->debug_meta_cf(), "y", "2:e|7|1");
	b1.Put("data-key", "not metadata");                      // the data family does not count
	const int r1 = s->apply_batch(b1);
	const bool eq1 = live_equals_exact(s, live, exact);
	const uint64_t l1 = live;
	// a delete of a tombstone row: -1
	rocksdb::WriteBatch b2;
	b2.Delete(s->debug_meta_cf(), "y");
	const int r2 = s->apply_batch(b2);
	s->get_repl_tombstones_live(live);
	const uint64_t l2 = live;
	// add one more, then reopen: the in-memory count is seeded again by the
	// exact scan (a crash loses nothing the scan does not restore)
	rocksdb::WriteBatch b3;
	b3.Put(s->debug_meta_cf(), "z", "2:e|8|1");
	s->apply_batch(b3);
	s->close();
	s->open();
	const bool eq3 = live_equals_exact(s, live, exact);
	const uint64_t l3 = live;
	// truncate keeps the metadata family: unchanged and still exact
	s->truncate();
	const bool eq4 = live_equals_exact(s, live, exact);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(0, r1);
	cut_assert_true(eq1);
	cppcut_assert_equal(static_cast<uint64_t>(1), l1);
	cut_assert_equal_int(0, r2);
	cppcut_assert_equal(static_cast<uint64_t>(0), l2);
	cut_assert_true(eq3);
	cppcut_assert_equal(static_cast<uint64_t>(1), l3);
	cut_assert_true(eq4);
}

// review of fbcda71 (P2): a raw batch whose counts cannot be computed is
// refused BEFORE its write — a read error other than NotFound in either
// handler, an operation that is not counted, a batch that cannot be walked —
// so neither count ever takes a partial delta while staying valid
namespace {
	// one tombstone and one data key, then the state that must not move
	void raw_batch_base(storage_rocksdb* s) {
		rocksdb::WriteBatch b;
		b.Put(s->debug_meta_cf(), "t0", "2:e|1|1");
		b.Put("d0", "v");
		s->apply_batch(b);
	}
	void raw_batch_probe(storage_rocksdb* s, rocksdb::WriteBatch& b) {
		b.Put(s->debug_meta_cf(), "t1", "2:e|2|1");
		b.Put("d1", "v");
	}
}

void test_raw_batch_refused_when_a_count_read_fails() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	raw_batch_base(s);
	int rc[4];
	for (int which = 1; which <= 2; which++) {
		s->set_count_get_fail_for_test(which);
		rocksdb::WriteBatch b;
		raw_batch_probe(s, b);
		rc[(which - 1) * 2] = s->apply_batch(b);
		rc[(which - 1) * 2 + 1] = s->apply_batch_with_lsn(b, 99);
	}
	s->set_count_get_fail_for_test(0);
	uint64_t live = 0, exact = 0;
	const bool eq = live_equals_exact(s, live, exact);
	const uint64_t items = s->count();
	const uint64_t lsn = s->get_repl_last_lsn();
	drop_rocksdb(s, wal_master_dir);
	for (int i = 0; i < 4; i++) {
		cut_assert_equal_int(-1, rc[i]);
	}
	cut_assert_true(eq);
	cppcut_assert_equal(static_cast<uint64_t>(1), exact);   // t1 not written
	cppcut_assert_equal(static_cast<uint64_t>(1), items);   // d1 not written
	cut_assert_true(lsn != 99);                             // nor the LSN marker
}

void test_raw_batch_with_an_uncounted_operation_is_refused() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	raw_batch_base(s);
	rocksdb::WriteBatch m;
	raw_batch_probe(s, m);
	m.Merge("d0", "x");
	const int rm = s->apply_batch(m);
	rocksdb::WriteBatch r;
	raw_batch_probe(s, r);
	r.DeleteRange(s->debug_meta_cf(), "a", "z");
	const int rr = s->apply_batch_with_lsn(r, 99);
	uint64_t live = 0, exact = 0;
	const bool eq = live_equals_exact(s, live, exact);
	const uint64_t items = s->count();
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(-1, rm);
	cut_assert_equal_int(-1, rr);
	cut_assert_true(eq);
	cppcut_assert_equal(static_cast<uint64_t>(1), exact);
	cppcut_assert_equal(static_cast<uint64_t>(1), items);
}

void test_raw_batch_that_cannot_be_walked_is_refused() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	raw_batch_base(s);
	rocksdb::WriteBatch good;
	raw_batch_probe(s, good);
	// the rep cut short inside its last record
	const string rep = good.Data();
	rocksdb::WriteBatch bad(rep.substr(0, rep.size() - 2));
	const int r = s->apply_batch(bad);
	uint64_t live = 0, exact = 0;
	const bool eq = live_equals_exact(s, live, exact);
	const uint64_t items = s->count();
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(-1, r);
	cut_assert_true(eq);
	cppcut_assert_equal(static_cast<uint64_t>(1), exact);
	cppcut_assert_equal(static_cast<uint64_t>(1), items);
}

// curr_items counts the default (data) family only: a metadata row with
// the same key name is not an item (a meta-only Put/Delete moved it before,
// and default Put + meta Delete of one key in one batch netted 0, not +1)
void test_raw_batch_curr_items_ignores_the_metadata_family() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const uint64_t i0 = s->count();
	rocksdb::WriteBatch a;                                   // meta only
	a.Put(s->debug_meta_cf(), "k1", "2:e|1|0");
	const int ra = s->apply_batch(a);
	const uint64_t i1 = s->count();
	rocksdb::WriteBatch b;                                   // both families, one key
	b.Put("k2", "v");
	b.Delete(s->debug_meta_cf(), "k2");
	const int rb = s->apply_batch(b);
	const uint64_t i2 = s->count();
	rocksdb::WriteBatch c;                                   // meta delete of a live key
	c.Delete(s->debug_meta_cf(), "k2");
	const int rc = s->apply_batch_with_lsn(c, 7);
	const uint64_t i3 = s->count();
	s->close();
	s->open();                                               // the exact seed agrees
	const uint64_t i4 = s->count();
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(0, ra);
	cut_assert_equal_int(0, rb);
	cut_assert_equal_int(0, rc);
	cppcut_assert_equal(i0, i1);
	cppcut_assert_equal(i0 + 1, i2);
	cppcut_assert_equal(i0 + 1, i3);
	cppcut_assert_equal(i3, i4);
}

// the live count describes the open copy: unknown while closed, exact again
// after the seed at open (never the closed copy's value)
void test_tombstone_live_count_unknown_while_closed() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	raw_batch_base(s);
	uint64_t live = 0, exact = 0;
	const bool before = s->get_repl_tombstones_live(live);
	s->close();
	const bool closed = s->get_repl_tombstones_live(live);
	s->open();
	const bool eq = live_equals_exact(s, live, exact);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_true(before);
	cut_assert_false(closed);
	cut_assert_true(eq);
	cppcut_assert_equal(static_cast<uint64_t>(1), live);
}

void test_tombstone_live_count_below_zero_is_unknown_not_wrapped() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	uint64_t live = 0;
	s->debug_tomb_add(-1);       // an impossible delta (a missed / double count)
	const bool valid = s->get_repl_tombstones_live(live);
	// the next seed (reopen) makes it exact and valid again
	s->close();
	s->open();
	uint64_t exact = 0;
	const bool eq = live_equals_exact(s, live, exact);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_false(valid);
	cut_assert_true(eq);
}

void test_tombstone_count_one_at_a_time() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	put_identity_records(s, 1500, 600);
	tomb_hook_calls = 0;
	tomb_hook_inner_rc = 0;
	s->set_tombstone_scan_hook(tomb_hook_busy);
	uint64_t n = 0;
	string why;
	const int rc = s->count_repl_tombstones(n, why);
	s->set_tombstone_scan_hook(NULL);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(0, rc);
	cppcut_assert_equal(static_cast<uint64_t>(600), n);
	// the second count, started while the first ran, was refused
	cut_assert_equal_int(-1, tomb_hook_inner_rc);
	cut_assert_true(tomb_hook_inner_why.find("busy") != string::npos);
}

void test_tombstone_count_gives_way_to_a_copy_change_and_publishes_nothing() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	put_identity_records(s, 3000, 1000);
	tomb_hook_calls = 0;
	tomb_hook_thread_started = false;
	s->set_tombstone_scan_hook(tomb_hook_copy_change);
	uint64_t n = 0;
	string why;
	const int rc = s->count_repl_tombstones(n, why);
	s->set_tombstone_scan_hook(NULL);
	if (tomb_hook_thread_started) {
		pthread_join(tomb_hook_thread, NULL);
	}
	drop_rocksdb(s, wal_master_dir);
	cut_assert_true(tomb_hook_thread_started);
	cut_assert_equal_int(-1, rc);
	cut_assert_true(why.find("cancelled") != string::npos);
}

void test_tombstone_count_incomplete_iterator_publishes_nothing() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	put_identity_records(s, 10, 2);
	uint64_t n = 0;
	string why;
	s->set_tombstone_scan_fail_for_test(true);
	const int rc = s->count_repl_tombstones(n, why);
	s->set_tombstone_scan_fail_for_test(false);
	drop_rocksdb(s, wal_master_dir);
	cut_assert_equal_int(-1, rc);
	cut_assert_true(why.find("incomplete") != string::npos);
}

// A delete, then an older put for the same key: the key stays deleted. This
// is the resurrection the in-memory header cache could not prevent.
void test_apply_rule_delete_then_older_put_does_not_resurrect() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string inc_for_batch = inc;

	storage::entry put1;
	fill_entry(put1, "k", "v1");
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 10, put1, false));

	storage::entry del;
	del.key = "k";
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 20, del, true));

	// The late copy of the ORIGINAL put arrives again (a retry of the
	// forwarded change, or the WAL copy of it).
	storage::entry late;
	fill_entry(late, "k", "v1");
	cppcut_assert_equal(storage_rocksdb::apply_skipped_superseded,
		s->apply_forwarded_change(epoch, inc, 10, late, false));

	string out;
	cut_assert_operator(storage_get_string(s, "k", out), !=, 0);   // still gone
	cut_assert_operator(s->get_repl_tombstones(), >, static_cast<uint64_t>(0));
	drop_rocksdb(s, wal_master_dir);
}

// An idle replica (or one that caught up in few apply windows) must not keep
// tombstones the position has passed: one pass looks at 256 metadata rows, so
// the follower finishes the sweep once a response has been applied (T9: 64 of
// 100 stayed, none ever dropped on an idle replica).
void test_tombstones_swept_completely_after_the_position_passed_them() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	// nothing to do: a known-zero count returns before any pass
	cppcut_assert_equal(static_cast<uint64_t>(0), s->collect_tombstones_until_swept(256, 16));
	for (int i = 0; i < 700; i++) {
		storage::entry del;
		del.key = "t" + boost::lexical_cast<string>(i);
		s->apply_forwarded_change(epoch, inc, 1 + i, del, true);
	}
	cppcut_assert_equal(static_cast<uint64_t>(700), s->get_repl_tombstones());
	cut_assert_equal_int(0, s->set_repl_last_lsn(5000));
	// one bounded pass leaves most of them: the stuck state
	const uint64_t first = s->collect_tombstones(256);
	cut_assert_operator(first, <=, static_cast<uint64_t>(256));
	cut_assert_operator(s->get_repl_tombstones(), >, static_cast<uint64_t>(0));
	// the finishing sweep takes the rest, in bounded passes
	const uint64_t rest = s->collect_tombstones_until_swept(256, 16);
	cppcut_assert_equal(static_cast<uint64_t>(700), first + rest);
	cppcut_assert_equal(static_cast<uint64_t>(0), s->get_repl_tombstones());
	uint64_t live = 99;
	cut_assert_true(s->get_repl_tombstones_live(live));
	cppcut_assert_equal(static_cast<uint64_t>(0), live);
	// a tombstone the position has NOT passed is kept, and the sweep ends
	storage::entry ahead; ahead.key = "ahead";
	s->apply_forwarded_change(epoch, inc, 9000, ahead, true);
	cppcut_assert_equal(static_cast<uint64_t>(0), s->collect_tombstones_until_swept(256, 16));
	cppcut_assert_equal(static_cast<uint64_t>(1), s->get_repl_tombstones());
	drop_rocksdb(s, wal_master_dir);
}

// Once the applied position has passed the delete, the tombstone may be
// collected — and an older put is then refused by the POSITION instead
// (design §3.5). This is the case a wall-clock window could not decide.
void test_apply_rule_old_put_refused_after_tombstone_collected() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string inc_for_batch = inc;

	storage::entry del;
	del.key = "k";
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 20, del, true));
	cppcut_assert_equal(static_cast<uint64_t>(1), s->get_repl_tombstones());

	// Advance the applied position past the delete with an empty WAL batch,
	// which also runs the bounded collection.
	cut_assert_equal_int(0, s->set_repl_last_lsn(29));
	rocksdb::WriteBatch empty_batch;
	// A reserved key: numbered by the decoder, never applied as data (§3.6).
	empty_batch.Put(rocksdb::Slice(storage_rocksdb::kReplLastLsnKey), rocksdb::Slice("30"));
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc_for_batch, 30, empty_batch, applied, skipped, refusal));
	cut_assert_operator(s->get_repl_last_lsn(), >=, static_cast<uint64_t>(20));
	cppcut_assert_equal(static_cast<uint64_t>(0), s->get_repl_tombstones());   // collected
	{
		// the live counter followed the collection (-dropped, inside the same window)
		uint64_t live = 99;
		cut_assert_true(s->get_repl_tombstones_live(live));
		cppcut_assert_equal(static_cast<uint64_t>(0), live);
	}

	storage::entry late;
	fill_entry(late, "k", "v1");
	cppcut_assert_equal(storage_rocksdb::apply_refused_cursor,
		s->apply_forwarded_change(epoch, inc, 10, late, false));
	string out;
	cut_assert_operator(storage_get_string(s, "k", out), !=, 0);   // still gone
	drop_rocksdb(s, wal_master_dir);
}

// A forwarded change never advances the replication position: it says nothing
// about what the WAL has delivered (design §3.4).
void test_apply_rule_forwarded_change_does_not_advance_cursor() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string inc_for_batch = inc;
	const uint64_t before = s->get_repl_last_lsn();

	storage::entry e;
	fill_entry(e, "k", "v");
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 500, e, false));
	cppcut_assert_equal(before, s->get_repl_last_lsn());
	drop_rocksdb(s, wal_master_dir);
}

// A change from another history, or issued against a previous copy, is
// refused before anything is compared.
void test_apply_rule_refuses_foreign_session_and_stale_incarnation() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	const string inc_for_batch = inc;

	storage::entry e;
	fill_entry(e, "k", "v");
	cppcut_assert_equal(storage_rocksdb::apply_refused_session,
		s->apply_forwarded_change("9:not-our-history", inc, 10, e, false));
	cppcut_assert_equal(storage_rocksdb::apply_refused_incarnation,
		s->apply_forwarded_change(epoch, "9:not-our-copy", 10, e, false));

	string out;
	cut_assert_operator(storage_get_string(s, "k", out), !=, 0);   // nothing written
	drop_rocksdb(s, wal_master_dir);
}

// Within one WAL batch the same key may change twice; the later change must
// see the earlier one, and the result must equal applying them in order.
void test_apply_rule_intra_batch_same_key_twice() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc_for_batch = s->get_incarnation();

	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string v1 = serialized_entry(scratch, "k", "v1");
	const string v2 = serialized_entry(scratch, "k", "v2");
	rocksdb::WriteBatch batch;
	batch.Put(rocksdb::Slice("k"), rocksdb::Slice(v1));
	batch.Put(rocksdb::Slice("k"), rocksdb::Slice(v2));

	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc_for_batch, 1, batch, applied, skipped, refusal));
	cppcut_assert_equal(static_cast<uint64_t>(2), applied);   // both, in order
	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("v2", out.c_str());
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// A batch the decoder cannot number is refused in a RELEASE build, with
// nothing written and nothing skipped — never applied partially.
void test_apply_rule_refuses_undecodable_batch() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc_for_batch = s->get_incarnation();
	const uint64_t before_cursor = s->get_repl_last_lsn();

	rocksdb::WriteBatch batch;
	batch.Merge(rocksdb::Slice("k"), rocksdb::Slice("x"));   // not a flare operation
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(-1, s->apply_wal_batch(epoch, inc_for_batch, 1, batch, applied, skipped, refusal));
	cppcut_assert_equal(storage_rocksdb::apply_error, refusal);
	cppcut_assert_equal(before_cursor, s->get_repl_last_lsn());
	cut_assert_operator(s->get_repl_decode_refused(), >, static_cast<uint64_t>(0));
	drop_rocksdb(s, wal_master_dir);
}

// A batch that does not continue the applied position is refused: advancing
// over a gap would record changes as applied that never were.
void test_apply_rule_refuses_gap_in_the_stream() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc_for_batch = s->get_incarnation();

	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string v = serialized_entry(scratch, "k", "v");
	rocksdb::WriteBatch batch;
	batch.Put(rocksdb::Slice("k"), rocksdb::Slice(v));

	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	// The position is 0; a batch starting at 50 leaves 1..49 unaccounted.
	cut_assert_equal_int(-1, s->apply_wal_batch(epoch, inc_for_batch, 50, batch, applied, skipped, refusal));
	// A gap is HISTORY LOSS, distinguished from a transient error: the
	// follower turns it into lsn_purged / needs_rebuild instead of retrying
	// the same batch forever (found by the T6 E2E: RocksDB served the oldest
	// surviving WAL file instead of reporting NotFound).
	cut_assert_equal_int(static_cast<int>(storage_rocksdb::apply_refused_gap), static_cast<int>(refusal));
	cppcut_assert_equal(static_cast<uint64_t>(0), s->get_repl_last_lsn());
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// The metadata family is per-copy: a restore must not inherit the source's
// rows, or labels from two histories would be compared.
void test_apply_rule_restore_clears_inherited_metadata() {
	storage_rocksdb* master = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);

	// Give the SLAVE some metadata of its own, then restore over it.
	const string sepoch = slave->get_source_epoch();
	const string sinc = slave->get_incarnation();
	storage::entry e;
	fill_entry(e, "own", "v");
	cppcut_assert_equal(storage_rocksdb::apply_applied, slave->apply_forwarded_change(sepoch, sinc, 5, e, false));
	storage::entry d;
	d.key = "own";
	cppcut_assert_equal(storage_rocksdb::apply_applied, slave->apply_forwarded_change(sepoch, sinc, 6, d, true));
	cut_assert_operator(slave->get_repl_tombstones(), >, static_cast<uint64_t>(0));

	cut_assert_equal_int(0, storage_set_string(master, "k", "v"));
	string cp_path;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
	string staging;
	cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
	cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
	cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
	cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));

	cppcut_assert_equal(static_cast<uint64_t>(0), slave->get_repl_tombstones());
	drop_rocksdb(master, wal_master_dir);
	drop_rocksdb(slave,  wal_slave_dir);
}

// ---------------------------------------------------------------------------
// SAF-10b stage 2, review fixes: the generation check inside the section, the
// live-key count, metadata-only batches, and concurrent delivery.
// ---------------------------------------------------------------------------

namespace {
	// Count the keys actually present in the default family, excluding the
	// reserved replication keys — the independent truth curr_items must match.
	uint64_t real_key_count(storage_rocksdb* s) {
		uint64_t n = 0;
		storage::entry e;
		if (s->iter_begin() < 0) {
			return 0;
		}
		while (s->iter_next(e.key) == storage::iteration_continue) {
			n++;
		}
		s->iter_end();
		return n;
	}

	struct forward_worker_arg {
		storage_rocksdb* s;
		string epoch;
		string incarnation;
		int base_label;
		int count;
		int applied;
	};

	void* forward_worker(void* raw) {
		forward_worker_arg* a = static_cast<forward_worker_arg*>(raw);
		for (int i = 0; i < a->count; i++) {
			char k[32];
			snprintf(k, sizeof(k), "conc%03d", i);
			storage::entry e;
			e.key = k;
			e.size = 2;
			e.data = shared_byte(new uint8_t[2]);
			memcpy(e.data.get(), "vv", 2);
			e.flag = 0;
			e.expire = 0;
			e.version = 1;
			if (a->s->apply_forwarded_change(a->epoch, a->incarnation,
					static_cast<uint64_t>(a->base_label + i), e, false) == storage_rocksdb::apply_applied) {
				a->applied++;
			}
		}
		return NULL;
	}
}

// A WAL batch that carries ONLY metadata-family entries applies no data, but
// its entries are still numbered, so the position moves past them. If they
// were not counted, every later change in the stream would be mis-numbered.
void test_apply_rule_metadata_only_batch_advances_position() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(10));

	// Three entries in a family that is not the default one: exactly what a
	// source that applied deliveries has in its own WAL.
	rocksdb::WriteBatch batch;
	rocksdb::DB* raw = NULL;      // handles come from the storage's own DB
	(void)raw;
	rocksdb::ColumnFamilyHandle* meta = s->debug_meta_cf();
	cut_assert_not_null(meta);
	batch.Put(meta, rocksdb::Slice("a"), rocksdb::Slice("1:x|5|0"));
	batch.Put(meta, rocksdb::Slice("b"), rocksdb::Slice("1:x|6|0"));
	batch.Put(meta, rocksdb::Slice("c"), rocksdb::Slice("1:x|7|1"));

	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc, 11, batch, applied, skipped, refusal));
	cppcut_assert_equal(static_cast<uint64_t>(0), applied);     // no data applied
	cppcut_assert_equal(static_cast<uint64_t>(0), skipped);
	// 11, 12, 13 were consumed by the three entries.
	cppcut_assert_equal(static_cast<uint64_t>(13), s->get_repl_last_lsn());
	cppcut_assert_equal(static_cast<uint64_t>(0), real_key_count(s));
	drop_rocksdb(s, wal_master_dir);
}

// An empty batch covers no sequence and must not move the position.
void test_apply_rule_empty_batch_does_not_move_position() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(10));

	rocksdb::WriteBatch empty;
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc, 11, empty, applied, skipped, refusal));
	cppcut_assert_equal(static_cast<uint64_t>(10), s->get_repl_last_lsn());
	drop_rocksdb(s, wal_master_dir);
}

// curr_items must equal the real key count after both paths have run,
// including a key created and deleted inside ONE batch and a key changed
// twice in one batch — the cases a per-change probe counts twice.
void test_apply_rule_curr_items_matches_real_key_count() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();

	// Forwarded: two creations, one overwrite, one delete.
	storage::entry a1; fill_entry(a1, "a", "1");
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 1, a1, false));
	storage::entry b1; fill_entry(b1, "b", "1");
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 2, b1, false));
	storage::entry a2; fill_entry(a2, "a", "2");
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 3, a2, false));
	storage::entry bdel; bdel.key = "b";
	cppcut_assert_equal(storage_rocksdb::apply_applied, s->apply_forwarded_change(epoch, inc, 4, bdel, true));
	cut_assert_equal_int(static_cast<int>(real_key_count(s)), static_cast<int>(s->count()));

	// WAL: one key written twice in a single batch, and one created then
	// deleted in the same batch.
	const string cv1 = serialized_entry(scratch, "c", "1");
	const string cv2 = serialized_entry(scratch, "c", "2");
	const string dv1 = serialized_entry(scratch, "d", "1");
	rocksdb::WriteBatch batch;
	batch.Put(rocksdb::Slice("c"), rocksdb::Slice(cv1));
	batch.Put(rocksdb::Slice("c"), rocksdb::Slice(cv2));
	batch.Put(rocksdb::Slice("d"), rocksdb::Slice(dv1));
	batch.Delete(rocksdb::Slice("d"));

	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc, 1, batch, applied, skipped, refusal));
	cppcut_assert_equal(static_cast<uint64_t>(4), applied);
	cut_assert_equal_int(static_cast<int>(real_key_count(s)), static_cast<int>(s->count()));
	cut_assert_equal_int(2, static_cast<int>(s->count()));   // a and c

	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// A delivery for a PREVIOUS copy must be refused even when the copy is
// replaced after the delivery was issued: the check belongs inside the
// applying section, not before it.
void test_apply_rule_incarnation_checked_against_the_current_copy() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();
	const string stale_inc = s->get_incarnation();

	// The copy is replaced (a hard reset stands in for a snapshot restore).
	cut_assert_equal_int(0, s->hard_reset());
	const string fresh_inc = s->get_incarnation();
	cut_assert_not_equal_string(stale_inc.c_str(), fresh_inc.c_str());
	const string fresh_epoch = s->get_source_epoch();

	storage::entry e;
	fill_entry(e, "k", "v");
	cppcut_assert_equal(storage_rocksdb::apply_refused_incarnation,
		s->apply_forwarded_change(fresh_epoch, stale_inc, 100, e, false));

	rocksdb::WriteBatch batch;
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string v = serialized_entry(scratch, "k", "v");
	batch.Put(rocksdb::Slice("k"), rocksdb::Slice(v));
	uint64_t applied = 0, skipped = 0;
	storage_rocksdb::apply_outcome refusal;
	cut_assert_equal_int(-1, s->apply_wal_batch(fresh_epoch, stale_inc, 1, batch, applied, skipped, refusal));
	cppcut_assert_equal(storage_rocksdb::apply_refused_incarnation, refusal);

	string out;
	cut_assert_operator(storage_get_string(s, "k", out), !=, 0);
	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// Concurrency: forwarded changes from several threads while the WAL applier
// runs. The rule must hold under contention — no lost or double counting, no
// key left with an older value, and the position only moved by the applier.
void test_apply_rule_concurrent_forwarded_and_wal() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	storage_rocksdb* scratch = make_rocksdb(wal_slave_dir);
	const string epoch = s->get_source_epoch();
	const string inc = s->get_incarnation();
	cut_assert_equal_int(0, s->set_repl_last_lsn(1000));

	const int threads = 4;
	const int per_thread = 40;
	pthread_t tid[threads];
	forward_worker_arg args[threads];
	for (int t = 0; t < threads; t++) {
		args[t].s = s;
		args[t].epoch = epoch;
		args[t].incarnation = inc;
		// Every thread offers the SAME keys with different labels, so the
		// rule has to arbitrate: only the highest label may survive.
		args[t].base_label = 2000 + t * 1000;
		args[t].count = per_thread;
		args[t].applied = 0;
		cut_assert_equal_int(0, pthread_create(&tid[t], NULL, forward_worker, &args[t]));
	}

	// Meanwhile the applier delivers its own batches for other keys.
	for (int i = 0; i < 20; i++) {
		char k[32];
		snprintf(k, sizeof(k), "wal%03d", i);
		const string v = serialized_entry(scratch, k, "w");
		rocksdb::WriteBatch batch;
		batch.Put(rocksdb::Slice(k), rocksdb::Slice(v));
		uint64_t applied = 0, skipped = 0;
		storage_rocksdb::apply_outcome refusal;
		cut_assert_equal_int(0, s->apply_wal_batch(epoch, inc, 1001 + i, batch, applied, skipped, refusal));
	}

	for (int t = 0; t < threads; t++) {
		cut_assert_equal_int(0, pthread_join(tid[t], NULL));
	}

	// The count never drifted from the key space, whatever the interleaving.
	cut_assert_equal_int(static_cast<int>(real_key_count(s)), static_cast<int>(s->count()));
	cut_assert_equal_int(per_thread + 20, static_cast<int>(s->count()));
	// The position moved only by the applier's batches.
	cppcut_assert_equal(static_cast<uint64_t>(1020), s->get_repl_last_lsn());
	// Every contended key ends at the highest label offered for it.
	for (int i = 0; i < per_thread; i++) {
		char k[32];
		snprintf(k, sizeof(k), "conc%03d", i);
		storage::entry e;
		fill_entry(e, k, "older");
		cppcut_assert_equal(storage_rocksdb::apply_skipped_superseded,
			s->apply_forwarded_change(epoch, inc, static_cast<uint64_t>(2000 + (threads - 1) * 1000 + i), e, false));
	}

	drop_rocksdb(scratch, wal_slave_dir);
	drop_rocksdb(s, wal_master_dir);
}

// The wire-level entry point: a forwarded change that arrived with an
// identity is mapped onto the common rule, and each outcome is reported in
// the form the source needs — "skipped" must not look like a failure, or the
// source would count a drop and request a repair for nothing.
void test_identified_change_maps_outcomes_for_the_source() {
	storage_rocksdb* s = make_rocksdb(wal_master_dir);
	const string epoch = s->get_source_epoch();

	storage::entry e1;
	fill_entry(e1, "k", "v1");
	cut_assert_equal_int(storage::identified_applied,
		s->apply_identified_change(epoch + "/10", e1, false));

	// The same change again, and an older one: already superseded, which is
	// a success from the source's point of view.
	storage::entry e2;
	fill_entry(e2, "k", "v1");
	cut_assert_equal_int(storage::identified_skipped,
		s->apply_identified_change(epoch + "/10", e2, false));
	storage::entry e3;
	fill_entry(e3, "k", "old");
	cut_assert_equal_int(storage::identified_skipped,
		s->apply_identified_change(epoch + "/9", e3, false));

	// Another history: the source must hear about it.
	storage::entry e4;
	fill_entry(e4, "k", "foreign");
	// (an ordinary key of another history = a copy being rebuilt)
	cut_assert_equal_int(storage::identified_refused_history,
		s->apply_identified_change("9:another-history/11", e4, false));
	cut_assert_equal_int(storage::identified_refused_history,
		s->apply_identified_change("9:another-history/11", e4, true));
	// ... but a reserved key of another history stays a plain refusal
	storage::entry e4r;
	fill_entry(e4r, storage_rocksdb::kReplLastLsnKey, "foreign");
	cut_assert_equal_int(storage::identified_refused,
		s->apply_identified_change("9:another-history/11", e4r, false));

	// Malformed tags are refused, never guessed.
	storage::entry e5;
	fill_entry(e5, "k", "bad");
	cut_assert_equal_int(storage::identified_refused, s->apply_identified_change("no-slash", e5, false));
	cut_assert_equal_int(storage::identified_refused, s->apply_identified_change(epoch + "/notanumber", e5, false));
	cut_assert_equal_int(storage::identified_refused, s->apply_identified_change(epoch + "/0", e5, false));

	string out;
	cut_assert_equal_int(0, storage_get_string(s, "k", out));
	cut_assert_equal_string("v1", out.c_str());

	// A delete through the same entry point leaves the tombstone that stops
	// an older put from resurrecting the key.
	storage::entry d;
	d.key = "k";
	cut_assert_equal_int(storage::identified_applied, s->apply_identified_change(epoch + "/20", d, true));
	storage::entry late;
	fill_entry(late, "k", "v1");
	cut_assert_equal_int(storage::identified_skipped, s->apply_identified_change(epoch + "/10", late, false));
	cut_assert_operator(storage_get_string(s, "k", out), !=, 0);

	drop_rocksdb(s, wal_master_dir);
}

// A backend without a replication identity reports "unsupported" so the
// caller keeps doing what it always did.
void test_identified_change_unsupported_on_a_plain_storage() {
	storage::entry e;
	fill_entry(e, "k", "v");
	// The base implementation is what a non-WAL backend inherits.
	storage* plain = new mock_storage("tmp_mock_storage", 8, 4);
	cut_assert_equal_int(storage::identified_unsupported, plain->apply_identified_change("1:x/5", e, false));
	delete plain;
}

// ---------------------------------------------------------------------------
// SAF-10b stage 3b: the follower's decision table.
//
// The rule that matters most for the requirement this work exists for: a lost
// connection must NEVER be a repair trigger. Only a position that can no
// longer be satisfied — purged history, another history, a position ahead of
// the source — hands the node to the rebuild path (design §5.4).
// ---------------------------------------------------------------------------

void test_follow_disconnect_is_not_a_rebuild() {
	// Transport failure, whatever the last client result was.
	cppcut_assert_equal(handler_wal_follower::attempt_disconnected,
		handler_wal_follower::classify(op_repl_sync_wal::client_success, false));
	cppcut_assert_equal(handler_wal_follower::attempt_disconnected,
		handler_wal_follower::classify(op_repl_sync_wal::client_protocol_error, false));
	// Even a result that WOULD mean rebuild is not acted on when we could not
	// talk to the source: we did not learn anything about our position.
	cppcut_assert_equal(handler_wal_follower::attempt_disconnected,
		handler_wal_follower::classify(op_repl_sync_wal::client_lsn_purged, false));
}

// MORE with progress (the position moved, even if every change in the slice
// was already delivered by forwarding) drains at once. MORE WITHOUT progress
// waits the poll interval: pf-dev 2026-10-14, the source re-sent the 26.8 MB
// batch holding the position, the byte budget cut the slice after it, and
// "idle + MORE" retried with no sleep — a hot loop at ~0.45 core on each node
// with no writes at all.
void test_follow_more_drains_even_when_forwarding_already_applied_slice() {
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_idle, true));
	cut_assert_true(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_progress, true));
	// Progress is the position moving, whether the slice's changes were
	// applied or skipped as already forwarded.
	cppcut_assert_equal(handler_wal_follower::attempt_progress, handler_wal_follower::slice_outcome(100, 101));
	cppcut_assert_equal(handler_wal_follower::attempt_idle, handler_wal_follower::slice_outcome(100, 100));
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_idle, false));
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_progress, false));
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_disconnected, true));
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_error, true));
	cut_assert_false(handler_wal_follower::retry_immediately(handler_wal_follower::attempt_needs_rebuild, true));
}

namespace {
	struct serving_sync_wal : public op_repl_sync_wal {
		serving_sync_wal(shared_connection c, storage* st) : op_repl_sync_wal(c, st) { }
		using op_repl_sync_wal::_parse_text_server_parameters;
		using op_repl_sync_wal::_run_server;
	};

	// The LSN of every batch a served slice carries, in order.
	vector<uint64_t> served_lsns(const string& out) {
		vector<uint64_t> lsns;
		size_t pos = 0;
		while ((pos = out.find("LSN ", pos)) != string::npos) {
			if (pos == 0 || out[pos - 1] == '\n') {
				lsns.push_back(strtoull(out.c_str() + pos + 4, NULL, 10));
			}
			pos += 4;
		}
		return lsns;
	}
}

// A follow slice must start AFTER the follower's position. RocksDB begins at
// the batch holding the requested sequence, and the follower asks with the
// position it has applied, so that batch is one it already has. pf-dev
// 2026-10-14: that batch was a 26.8 MB value, the follower's 4 MB budget was
// spent on it alone, the slice ended with MORE before anything new, and the
// follower stood at the same position for good (applied 325853 for 52 min,
// until the source purged it and the replica had to be rebuilt).
void test_follow_slice_does_not_spend_its_budget_on_the_batch_already_applied() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(m, "before", "v"));
	const string big(5 * 1024 * 1024, 'x');		// more than the 4 MB budget
	cut_assert_equal_int(0, storage_set_string(m, "big", big));
	const uint64_t position = m->get_latest_sequence_number();	// the follower applied the big batch
	cut_assert_equal_int(0, storage_set_string(m, "after1", "v"));
	cut_assert_equal_int(0, storage_set_string(m, "after2", "v"));
	const uint64_t head = m->get_latest_sequence_number();

	char request[BUFSIZ];
	snprintf(request, sizeof(request), " %llu - - 256 4194304\r\n", (unsigned long long)position);
	shared_connection c(new connection_sstream(request));
	serving_sync_wal op(c, m);
	cut_assert_equal_int(0, op._parse_text_server_parameters());
	op._run_server();
	const string out = static_cast<connection_sstream*>(c.get())->get_output();

	const vector<uint64_t> lsns = served_lsns(out);
	// Close and remove the store BEFORE asserting: a failed assertion leaves
	// the test at once, and a store left open on wal_master_dir would break
	// every later test that opens it (the old-code run 38529234422 hung).
	drop_rocksdb(m, wal_master_dir);

	cut_assert_false(lsns.empty());
	// Nothing at or before the position is sent again ...
	cut_assert_operator(lsns.front(), >, position);
	// ... and the slice reaches the writes after it.
	cut_assert_operator(lsns.back(), <=, head);
	cut_assert_operator(lsns.back(), >, position);
}

// The boundaries of applied_through (review of d311227): a batch is left out
// only when the reader holds ALL of it. A cursor inside a multi-op batch keeps
// that batch (its tail is unapplied); a batch ending at the cursor is left
// out; a NEW batch larger than max_bytes is still sent, whole — max_bytes
// bounds how much is READ after it, it is not a hard limit on one batch.
void test_follow_slice_applied_through_boundaries() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(m, "before", "v"));
	rocksdb::WriteBatch three;
	three.Put("t1", "v");
	three.Put("t2", "v");
	three.Put("t3", "v");
	cut_assert_equal_int(0, m->apply_batch(three));
	const uint64_t three_last = m->get_latest_sequence_number();
	const uint64_t three_first = three_last - 2;
	const string big(5 * 1024 * 1024, 'y');
	cut_assert_equal_int(0, storage_set_string(m, "big", big));
	const uint64_t big_last = m->get_latest_sequence_number();
	cut_assert_equal_int(0, storage_set_string(m, "after", "v"));
	const uint64_t budget = 4 * 1024 * 1024;

	// a cursor in the middle of the three-op batch: the batch is sent
	vector<pair<uint64_t, rocksdb::WriteBatch> > mid;
	bool mid_more = false;
	const int mid_rc = m->get_updates_since(three_first + 1, mid, 256, 0, &mid_more, three_first + 1);
	// a cursor at the batch's last op: it is left out, the big batch is first
	vector<pair<uint64_t, rocksdb::WriteBatch> > held;
	bool held_more = false;
	const int held_rc = m->get_updates_since(three_last, held, 256, budget, &held_more, three_last);
	// without applied_through (legacy readers) nothing is left out
	vector<pair<uint64_t, rocksdb::WriteBatch> > legacy;
	const int legacy_rc = m->get_updates_since(three_last, legacy, 256, 0, NULL, 0);
	const uint64_t mid_first = mid.empty() ? 0 : mid.front().first;
	const uint64_t mid_count = mid.empty() ? 0 : mid.front().second.Count();
	const uint64_t held_first = held.empty() ? 0 : held.front().first;
	const uint64_t held_size = held.empty() ? 0 : held.front().second.Data().size();
	const size_t held_n = held.size();
	const uint64_t legacy_first = legacy.empty() ? 0 : legacy.front().first;
	// close and remove the store before asserting (see the test above)
	drop_rocksdb(m, wal_master_dir);

	cut_assert_equal_int(0, mid_rc);
	cut_assert_equal_int(0, held_rc);
	cut_assert_equal_int(0, legacy_rc);
	cut_assert_equal_int((int)three_first, (int)mid_first);
	cut_assert_equal_int(3, (int)mid_count);
	// the big batch: first, alone (the budget is spent on it) and whole
	cut_assert_operator(held_first, >, three_last);
	cut_assert_operator(held_first, <=, big_last);
	cut_assert_equal_int(1, (int)held_n);
	cut_assert_operator(held_size, >, budget);
	cut_assert_true(held_more);
	cut_assert_equal_int((int)three_first, (int)legacy_first);
}

void test_follow_local_read_guard_until_caught_up() {
	stats::follow_record r = stats_object->get_follow_record();
	r.enabled = true;
	r.source_epoch = "epoch";
	r.state = "following";
	r.source_lsn = 100;
	r.applied_lsn = 99;
	r.source_lsn_observed_at = 1000;
	cut_assert_false(stats::follow_allows_local_read(r, 1000));
	r.applied_lsn = 100;
	cut_assert_true(stats::follow_allows_local_read(r, 1000));
	cut_assert_false(stats::follow_allows_local_read(r, 1006));
	cut_assert_false(stats::follow_allows_local_read(r, 999));
	r.state = "disconnected";
	cut_assert_false(stats::follow_allows_local_read(r, 1000));
	r.state = "needs_rebuild";
	cut_assert_false(stats::follow_allows_local_read(r, 1000));
	r.enabled = false;
	cut_assert_true(stats::follow_allows_local_read(r, 1000));
}

void test_follow_only_unsatisfiable_positions_rebuild() {
	cppcut_assert_equal(handler_wal_follower::attempt_needs_rebuild,
		handler_wal_follower::classify(op_repl_sync_wal::client_lsn_purged, true));
	cppcut_assert_equal(handler_wal_follower::attempt_needs_rebuild,
		handler_wal_follower::classify(op_repl_sync_wal::client_epoch_mismatch, true));
	cppcut_assert_equal(handler_wal_follower::attempt_needs_rebuild,
		handler_wal_follower::classify(op_repl_sync_wal::client_master_id_mismatch, true));
	cppcut_assert_equal(handler_wal_follower::attempt_needs_rebuild,
		handler_wal_follower::classify(op_repl_sync_wal::client_lsn_ahead, true));

	// A source that cannot identify its history, or does not speak the op, is
	// an error to retry — not a reason to throw this copy away.
	cppcut_assert_equal(handler_wal_follower::attempt_error,
		handler_wal_follower::classify(op_repl_sync_wal::client_no_epoch, true));
	cppcut_assert_equal(handler_wal_follower::attempt_error,
		handler_wal_follower::classify(op_repl_sync_wal::client_not_supported, true));
	cppcut_assert_equal(handler_wal_follower::attempt_error,
		handler_wal_follower::classify(op_repl_sync_wal::client_apply_error, true));

	cppcut_assert_equal(handler_wal_follower::attempt_progress,
		handler_wal_follower::classify(op_repl_sync_wal::client_success, true));
}

// Every non-success carries a reason the operator can read; success carries
// none, so a stale reason is never shown as current.
void test_follow_reasons_are_named() {
	cut_assert_equal_string("", handler_wal_follower::reason_for(op_repl_sync_wal::client_success));
	cut_assert_equal_string("lsn_purged", handler_wal_follower::reason_for(op_repl_sync_wal::client_lsn_purged));
	cut_assert_equal_string("epoch_mismatch", handler_wal_follower::reason_for(op_repl_sync_wal::client_epoch_mismatch));
	cut_assert_equal_string("source_has_no_epoch", handler_wal_follower::reason_for(op_repl_sync_wal::client_no_epoch));
}

// flare-continuation-seqspace: the applied position only rises within one
// history, but a follower of another history (a continuation resumes in the
// successor's own sequence space) starts from its own cursor: the position of
// the history left must not stay as a high-water mark.
void test_follow_position_restarts_when_the_history_changes() {
	stats_object->follow_set_source("10.0.0.1:12121", "3:abc", 100);
	stats_object->follow_note_source_position(15114800);
	stats_object->follow_note_progress(15114727);
	stats::follow_record r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(15114727), r.applied_lsn);
	// the same history again (a restarted follower): nothing is lowered
	stats_object->follow_set_source("10.0.0.1:12121", "3:abc", 7);
	r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(15114727), r.applied_lsn);
	// the continued history: the successor's own space, from S
	stats_object->follow_set_source("10.0.0.2:12121", "4:def", 7728188);
	r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(7728188), r.applied_lsn);
	cppcut_assert_equal(static_cast<uint64_t>(0), r.source_lsn);
	stats_object->follow_note_source_position(7728880);
	stats_object->follow_note_progress(7728500);
	r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(7728500), r.applied_lsn);
	cppcut_assert_equal(static_cast<uint64_t>(7728880), r.source_lsn);
}

// The record the operator reads: state, reason, position and — always — the
// time the source's position was observed.
void test_follow_record_carries_state_reason_and_observation_time() {
	stats_object->follow_set_source("10.0.0.1:12121", "3:abc");
	stats_object->follow_set_state(stats::follow_initial_sync, "");
	stats::follow_record r = stats_object->get_follow_record();
	cut_assert_equal_string("10.0.0.1:12121", r.source.c_str());
	cut_assert_equal_string("3:abc", r.source_epoch.c_str());
	cut_assert_equal_string("initial_sync", r.state.c_str());

	stats_object->follow_note_source_position(4242);
	stats_object->follow_note_progress(4200);
	r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(4242), r.source_lsn);
	cppcut_assert_equal(static_cast<uint64_t>(4200), r.applied_lsn);
	cut_assert_operator(static_cast<int>(r.source_lsn_observed_at), >, 0);
	cut_assert_operator(static_cast<int>(r.last_progress_at), >, 0);

	// A position that does not advance does not refresh the progress time.
	const time_t progressed_at = r.last_progress_at;
	stats_object->follow_note_progress(4100);
	r = stats_object->get_follow_record();
	cppcut_assert_equal(static_cast<uint64_t>(4200), r.applied_lsn);
	cppcut_assert_equal(progressed_at, r.last_progress_at);

	stats_object->follow_set_state(stats::follow_disconnected, "peer_unreachable");
	r = stats_object->get_follow_record();
	cut_assert_equal_string("disconnected", r.state.c_str());
	cut_assert_equal_string("peer_unreachable", r.last_reason.c_str());

	// Back to following clears the reason, so a stale one is never read as
	// the current condition.
	stats_object->follow_set_state(stats::follow_following, "");
	r = stats_object->get_follow_record();
	cut_assert_equal_string("following", r.state.c_str());
	cut_assert_equal_string("", r.last_reason.c_str());
	stats_object->follow_set_state(stats::follow_idle, "");
}


// ---------------------------------------------------------------------------
// RESEED serve bounds (review 2026-10-12, round 8): the non-capture
// repl_snapshot serve had no write bound — a receiver that stayed connected
// and stopped reading held the checkpoint, the file-deletion pin and the
// one-serve slot (every other reseed: busy) for as long as it stayed.
// ---------------------------------------------------------------------------
namespace {
	uint64_t serve_mono_ms() {
		struct timespec ts;
		clock_gettime(CLOCK_MONOTONIC, &ts);
		return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
	}

	// a server-side (accepted, NON-BLOCKING, as flared's) socket and its peer,
	// both with small buffers so the serve must wait for the peer's reads
	struct serve_pair {
		int lfd, cfd, afd;
		struct sockaddr_in addr;
		serve_pair() : lfd(-1), cfd(-1), afd(-1) {
			lfd = socket(AF_INET, SOCK_STREAM, 0);
			memset(&addr, 0, sizeof(addr));
			addr.sin_family = AF_INET;
			addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			addr.sin_port = 0;
			bind(lfd, (struct sockaddr*)&addr, sizeof(addr));
			listen(lfd, 1);
			socklen_t l = sizeof(addr);
			getsockname(lfd, (struct sockaddr*)&addr, &l);
			cfd = socket(AF_INET, SOCK_STREAM, 0);
			int small = 4096;
			setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &small, sizeof(small));
			connect(cfd, (struct sockaddr*)&addr, sizeof(addr));
			struct sockaddr_in peer;
			socklen_t pl = sizeof(peer);
			afd = accept(lfd, (struct sockaddr*)&peer, &pl);
			int sb = 16384;
			setsockopt(afd, SOL_SOCKET, SO_SNDBUF, &sb, sizeof(sb));
			fcntl(afd, F_SETFL, fcntl(afd, F_GETFL, 0) | O_NONBLOCK);
		}
		void close_peer() { if (cfd >= 0) { ::close(cfd); cfd = -1; } }
		~serve_pair() {
			close_peer();
			if (lfd >= 0) ::close(lfd);
		}
	};

	struct serve_op : public op_repl_snapshot {
		serve_op(shared_connection c, storage* st) : op_repl_snapshot(c, st) {}
		using op_repl_snapshot::_run_server;
		// what the request word "hdr=ext" of this release's receiver sets (the test calls _run_server, not the request parse)
		void ask_extended_header() { this->_want_ext_header = true; }
		// what the request word "keepalive" sets
		void ask_keepalive() { this->_want_keepalive = true; }
	};

	struct serve_run {
		serve_op* op;
		volatile bool done;
		int result;
		pthread_t th;
		static void* run(void* a) {
			serve_run* self = static_cast<serve_run*>(a);
			self->result = self->op->_run_server();
			self->done = true;
			return NULL;
		}
	};

	// incompressible values: the checkpoint is ~`mb` MB of SST
	void fill_incompressible(storage_rocksdb* s, int mb) {
		string v(8192, 'x');
		unsigned int seed = 12345;
		for (int i = 0; i < mb * 128; i++) {
			for (size_t j = 0; j < v.size(); j++) {
				v[j] = static_cast<char>(rand_r(&seed) & 0xff);
			}
			char k[32];
			snprintf(k, sizeof(k), "big%06d", i);
			storage_set_string(s, k, v);
		}
	}

	string read_line_fd(int fd) {
		string line;
		char ch;
		while (::read(fd, &ch, 1) == 1) {
			line += ch;
			if (ch == '\n') break;
		}
		return line;
	}

	int count_serve_dirs(const char* dir) {
		int n = 0;
		DIR* d = opendir(dir);
		if (d == NULL) return -1;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			if (string(ent->d_name).compare(0, 15, "snapshot.serve.") == 0) n++;
		}
		closedir(d);
		return n;
	}
}

// (a) the receiver reads the header and stops: the serve ends within the
// progress window and leaves no checkpoint, no pin and no busy slot behind.
// Old code: the serve blocks in write() until the peer goes away — here
// until this test's own 10 s guard closes the peer (then: "did not end").
void test_reseed_serve_ends_when_the_receiver_stops_reading() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	const int saved = op_repl_snapshot::reseed_progress_timeout_ms;
	op_repl_snapshot::reseed_progress_timeout_ms = 1500;
	serve_pair sp;
	cut_assert_operator(sp.afd, >=, 0);
	connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
	shared_connection c(t);
	serve_op* op = new serve_op(c, m);
	serve_run sr;
	sr.op = op;
	sr.done = false;
	sr.result = 0;
	const uint64_t t0 = serve_mono_ms();
	cut_assert_equal_int(0, pthread_create(&sr.th, NULL, &serve_run::run, &sr));
	const string header = read_line_fd(sp.cfd);		// then never read again
	while (!sr.done && serve_mono_ms() - t0 < 10000) {
		usleep(50 * 1000);
	}
	const bool ended_by_itself = sr.done;
	const uint64_t took = serve_mono_ms() - t0;
	sp.close_peer();		// the guard: unblocks a serve that did not end
	pthread_join(sr.th, NULL);
	op_repl_snapshot::reseed_progress_timeout_ms = saved;
	delete op;
	cut_notify("reseed serve to a stalled receiver: header '%s', ended by itself=%d after %llu ms, result %d, errno %d",
		header.c_str(), (int)ended_by_itself, (unsigned long long)took, sr.result, t->get_errno());
	cut_assert_equal_int(0, (int)header.compare(0, 9, "SNAPSHOT "));
	cut_assert_true(ended_by_itself, cut_message("the serve did not end within 10 s of a receiver that stopped reading"));
	cut_assert_equal_int(-1, sr.result);
	cut_assert_equal_int(-4, t->get_errno());
	cut_assert_operator(took, <, (uint64_t)8000);
	// released: no serve directory left, the slot is free
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
	string cp;
	uint64_t seq = 0;
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(cp, seq));		// not -2 (busy)
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(cp));
	drop_rocksdb(m, wal_master_dir);
}

namespace {
	struct live_serve_run {
		serve_op* op;
		volatile bool done;
		int result;
		pthread_t th;
		static void* run(void* a) {
			live_serve_run* self = static_cast<live_serve_run*>(a);
			self->result = self->op->_run_server();
			self->done = true;
			return NULL;
		}
	};
	struct live_client_run {
		op_repl_snapshot* op;
		volatile bool done;
		int result;
		pthread_t th;
		static void* run(void* a) {
			live_client_run* self = static_cast<live_client_run*>(a);
			self->result = self->op->run_client();
			self->done = true;
			return NULL;
		}
	};
	volatile uint64_t g_live_got = 0;
	volatile uint64_t g_live_total = 0;
	std::vector<std::string> g_live_stages;
	void live_progress(uint64_t got, uint64_t total) {
		g_live_got = got;
		g_live_total = total;
	}
	void live_stage(const char* n) {
		g_live_stages.push_back(n);
	}
}

// The live numbers of a throttled transfer to an EXTERNAL follower: the master's sent bytes move between two
// samples while the serve is active (total = the checkpoint's size, started set), the receiver's progress
// follows with the total named in the header, the stages after the transfer are told in order, and the live
// numbers are back to zero when the serve ends (snapshot_bytes then holds the transfer).
void test_live_progress_of_a_throttled_serve_to_an_external_follower() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* dest = make_rocksdb(wal_slave_dir);
	// a failed assertion leaves the test at once: the two storages (their LOCKs, the directories) and the
	// process-wide registry must not stay behind (the serve tests after this one hung on them)
	struct cleanup {
		storage_rocksdb*& a;
		storage_rocksdb*& b;
		cleanup(storage_rocksdb*& x, storage_rocksdb*& y) : a(x), b(y) {}
		~cleanup() {
			external_follower_registry::instance().reset();
			drop_rocksdb(b, wal_slave_dir);
			drop_rocksdb(a, wal_master_dir);
		}
	} cleanup_on_exit(dest, m);
	fill_incompressible(m, 4);
	external_follower_registry& efr = external_follower_registry::instance();
	external_follower_registry::config ec;
	ec.peers.insert("127.0.0.1");
	ec.snapshot_bwlimit_kbps = 1024;		// ~1 MB/s, charged for the CRC pass and the stream: seconds; a step is 256 KiB (limit / 4), a CRC pass of the 4 MB lasts ~4 s, so the once-a-second reports fall inside it
	efr.configure(ec);
	efr.note_master(true);
	serve_pair sp;
	cut_assert_operator(sp.afd, >=, 0);
	shared_connection sc(new connection_tcp(sp.afd, sp.addr));
	serve_op* sop = new serve_op(sc, m);
	sop->ask_extended_header();		// the receiver below is this release's: it names the total in its progress
	live_serve_run sr;
	sr.op = sop;
	sr.done = false;
	sr.result = 0;
	string staging;
	cut_assert_equal_int(0, dest->prepare_snapshot_staging(staging));
	shared_connection cc(new connection_tcp(sp.cfd, sp.addr));
	op_repl_snapshot* cop = new op_repl_snapshot(cc, dest);
	cop->set_receive_dir(staging);
	g_live_got = 0;
	g_live_total = 0;
	cop->set_progress(live_progress);
	live_client_run cr;
	cr.op = cop;
	cr.done = false;
	cr.result = 0;
	cut_assert_equal_int(0, pthread_create(&sr.th, NULL, &live_serve_run::run, &sr));
	cut_assert_equal_int(0, pthread_create(&cr.th, NULL, &live_client_run::run, &cr));
	// sample the master's registry about every 400 ms while the serve runs
	vector<uint64_t> sent;
	vector<uint64_t> work;			// checked + sent
	int in_crc_growth = 0;			// samples where only the CRC pass moved: sent flat, checked up
	uint64_t prev_sent = 0, prev_checked = 0, checked_max = 0;
	bool work_went_back = false, receiver_over_total = false;
	uint64_t total_seen = 0, started_seen = 0;
	bool active_seen = false;
	const uint64_t t0 = serve_mono_ms();
	while (!sr.done && serve_mono_ms() - t0 < 60000) {
		vector<external_follower_registry::record> v = efr.get_records();
		if (!v.empty() && v[0].snapshots_active > 0) {
			active_seen = true;
			if (v[0].snapshot_sent_bytes > 0) {
				sent.push_back(v[0].snapshot_sent_bytes);
			}
			const uint64_t w = v[0].snapshot_checked_bytes + v[0].snapshot_sent_bytes;
			if (!work.empty() && w < work.back()) {
				work_went_back = true;		// asserted after the threads are joined
			}
			if (w > 0) work.push_back(w);
			if (v[0].snapshot_sent_bytes == prev_sent && v[0].snapshot_checked_bytes > prev_checked) {
				in_crc_growth++;
			}
			prev_sent = v[0].snapshot_sent_bytes;
			prev_checked = v[0].snapshot_checked_bytes;
			if (prev_checked > checked_max) checked_max = prev_checked;
			if (v[0].snapshot_total_bytes > 0) total_seen = v[0].snapshot_total_bytes;
			if (v[0].snapshot_started_unix > 0) started_seen = v[0].snapshot_started_unix;
			// a sample of the receiver's side too: the live bytes never exceed what the header named
			if (g_live_total != 0 && g_live_got > g_live_total) {
				receiver_over_total = true;
			}
		}
		usleep(400 * 1000);
	}
	const bool finished_in_time = sr.done;
	pthread_join(sr.th, NULL);
	pthread_join(cr.th, NULL);
	delete sop;
	cut_assert_false(work_went_back, cut_message("checked + sent went back within a transfer"));
	cut_assert_false(receiver_over_total, cut_message("the receiver's live bytes exceeded the total its header named"));
	cut_assert_true(finished_in_time, cut_message("the serve did not end within 60 s"));
	cut_assert_equal_int(0, sr.result);
	cut_assert_equal_int(0, cr.result);
	cut_assert_true(active_seen);
	// not set up when the transfer was too short to sample twice: never a pass by luck
	cut_assert_operator((int)sent.size(), >=, 2, cut_message("the transfer was too short to sample twice (%d samples)", (int)sent.size()));
	cut_assert_operator(sent.back(), >, sent.front());
	for (size_t i = 1; i < sent.size(); i++) {
		cut_assert_operator(sent[i], >=, sent[i - 1]);
	}
	cut_assert_operator(total_seen, >, (uint64_t)3 * 1024 * 1024);
	cut_assert_operator(started_seen, >, (uint64_t)0);
	// the live work moves inside a file's CRC pass too (nothing is sent then): at least two samples where only
	// `checked` grew, and `checked` reaches the file sizes (the checkpoint's size) by the end
	cut_assert_operator(in_crc_growth, >=, 2, cut_message("checked + sent did not move inside a CRC pass (%d samples)", in_crc_growth));
	cut_assert_operator(work.size(), >=, (size_t)2);
	cut_assert_operator(work.back(), >, work.front());
	cut_assert_operator(checked_max, >, (uint64_t)0);
	cut_assert_operator(checked_max, <=, total_seen);
	cut_assert_operator(work.back(), <=, 2 * total_seen);
	cut_assert_operator(sent.back(), <=, total_seen);
	// the receiver: the header named the same total, the last progress is everything
	cut_assert_equal_int((int)total_seen, (int)g_live_total);
	cut_assert_equal_int((int)total_seen, (int)g_live_got);
	// the serve ended: nothing in flight, the counter holds the transfer
	vector<external_follower_registry::record> v = efr.get_records();
	cut_assert_equal_int(1, (int)v.size());
	cut_assert_equal_int(0, (int)v[0].snapshot_sent_bytes);
	cut_assert_equal_int(0, (int)v[0].snapshot_checked_bytes);
	cut_assert_equal_int(0, (int)v[0].snapshot_total_bytes);
	cut_assert_equal_int(0, (int)v[0].snapshot_started_unix);
	cut_assert_equal_int(1, (int)v[0].snapshot_count);
	cut_assert_equal_int((int)total_seen, (int)v[0].snapshot_bytes);
	// the stages after the transfer: verify, restore, count, in this order
	g_live_stages.clear();
	dest->set_install_stage_hook(live_stage);
	string epoch, mid;
	cut_assert_equal_int(0, dest->verify_staged_snapshot(staging, &epoch, &mid));
	cut_assert_equal_int(0, dest->commit_staged_snapshot(staging, cop->get_received_seq()));
	dest->set_install_stage_hook(boost::function<void (const char*)>());
	delete cop;
	cut_assert_equal_int(3, (int)g_live_stages.size());
	cut_assert_equal_string("verify", g_live_stages[0].c_str());
	cut_assert_equal_string("restore", g_live_stages[1].c_str());
	cut_assert_equal_string("count", g_live_stages[2].c_str());
	efr.reset();
	drop_rocksdb(dest, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

// (b) a SLOW but reading receiver: the whole serve takes several progress
// windows and still completes — the bound is on progress, never on the
// total time (a fixed short deadline would fail every large reseed).
void test_reseed_serve_to_a_slow_reader_completes_past_several_windows() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 3);
	const int saved = op_repl_snapshot::reseed_progress_timeout_ms;
	op_repl_snapshot::reseed_progress_timeout_ms = 1000;
	serve_pair sp;
	connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
	shared_connection c(t);
	serve_op* op = new serve_op(c, m);
	serve_run sr;
	sr.op = op;
	sr.done = false;
	sr.result = 0;
	const uint64_t t0 = serve_mono_ms();
	cut_assert_equal_int(0, pthread_create(&sr.th, NULL, &serve_run::run, &sr));
	// 16 KB every 25 ms (~640 KB/s): never a 1 s gap, far slower than the serve
	string tail;
	uint64_t total = 0;
	char b[16384];
	while (serve_mono_ms() - t0 < 60000) {
		ssize_t r = ::read(sp.cfd, b, sizeof(b));
		if (r <= 0) break;
		total += r;
		tail.append(b, r);
		if (tail.size() > 16) tail.erase(0, tail.size() - 16);
		// the stream's terminator (a random file byte run matching it is ~2^-40)
		if (tail.size() >= 5 && tail.compare(tail.size() - 5, 5, "END\r\n") == 0) break;
		usleep(25 * 1000);
	}
	const uint64_t took = serve_mono_ms() - t0;
	sp.close_peer();
	pthread_join(sr.th, NULL);
	op_repl_snapshot::reseed_progress_timeout_ms = saved;
	delete op;
	cut_notify("slow reader: %llu bytes in %llu ms, result %d", (unsigned long long)total, (unsigned long long)took, sr.result);
	cut_assert_equal_int(0, sr.result);
	cut_assert_operator(took, >, (uint64_t)3000);		// more than three windows
	cut_assert_true(tail.size() >= 5 && tail.compare(tail.size() - 5, 5, "END\r\n") == 0, cut_message("the stream did not end with END"));
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
	drop_rocksdb(m, wal_master_dir);
}

// ---------------------------------------------------------------------------
// The sender reads every file twice (CRC pass, stream pass) through
// snapshot_reader (throttled, fadvise). End to end over a real socket: what
// the receiver gets is verified against the CRC announced in the FILE header,
// and a corrupted stream is refused (the staged copy is discarded).
// ---------------------------------------------------------------------------
namespace {
	struct recv_op : public op_repl_snapshot {
		recv_op(shared_connection c, storage* st) : op_repl_snapshot(c, st) {}
		using op_repl_snapshot::_run_client;
	};

	struct feed {
		int fd;
		string data;
		pthread_t th;
		static void* run(void* a) {
			feed* f = static_cast<feed*>(a);
			size_t off = 0;
			while (off < f->data.size()) {
				ssize_t w = ::write(f->fd, f->data.data() + off, f->data.size() - off);
				if (w <= 0) break;
				off += w;
			}
			return NULL;
		}
	};

	// the whole stream a serve sends for the checkpoint of `m`
	string serve_whole_stream(storage_rocksdb* m, int* result) {
		serve_pair sp;
		connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
		shared_connection c(t);
		serve_op* op = new serve_op(c, m);
		serve_run sr;
		sr.op = op;
		sr.done = false;
		sr.result = 0;
		pthread_create(&sr.th, NULL, &serve_run::run, &sr);
		string all;
		char b[65536];
		bool stalled = false;
		const uint64_t t0 = serve_mono_ms();
		while (serve_mono_ms() - t0 < 60000) {
			// every wait is bounded: a stalled serve fails the test (-7) instead of hanging the suite
			struct pollfd pfd;
			pfd.fd = sp.cfd;
			pfd.events = POLLIN;
			pfd.revents = 0;
			if (poll(&pfd, 1, 5000) <= 0) {
				stalled = true;
				break;
			}
			ssize_t r = ::read(sp.cfd, b, sizeof(b));
			if (r <= 0) break;
			all.append(b, r);
			if (all.size() >= 5 && all.compare(all.size() - 5, 5, "END\r\n") == 0) break;
		}
		sp.close_peer();
		pthread_join(sr.th, NULL);
		delete op;
		*result = stalled ? -7 : sr.result;
		return all;
	}

	// run the receiver on `stream`, staged into a fresh directory; returns run_client's result
	int receive_stream(storage_rocksdb* slave, const string& stream, string& staging) {
		char tmpl[] = "tmp_rocksdb_snap_recv_XXXXXX";
		staging = mkdtemp(tmpl);
		serve_pair sp;
		feed f;
		f.fd = sp.afd;
		fcntl(sp.afd, F_SETFL, fcntl(sp.afd, F_GETFL, 0) & ~O_NONBLOCK);
		f.data = stream;
		pthread_create(&f.th, NULL, &feed::run, &f);
		connection_tcp* t = new connection_tcp(sp.cfd, sp.addr);
		shared_connection c(t);
		recv_op* op = new recv_op(c, slave);
		op->set_receive_dir(staging);
		int r = op->_run_client();
		sp.close_peer();
		pthread_join(f.th, NULL);
		delete op;
		return r;
	}

	int count_files(const string& dir) {
		int n = 0;
		DIR* d = opendir(dir.c_str());
		if (d == NULL) return -1;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			if (ent->d_name[0] != '.') n++;
		}
		closedir(d);
		return n;
	}

	void rm_dir_flat(const string& dir) {
		DIR* d = opendir(dir.c_str());
		if (d != NULL) {
			struct dirent* ent;
			while ((ent = readdir(d)) != NULL) {
				if (ent->d_name[0] != '.') unlink((dir + "/" + ent->d_name).c_str());
			}
			closedir(d);
		}
		rmdir(dir.c_str());
	}
}

void test_snapshot_stream_is_accepted_by_the_receiver_with_fadvise_reads() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 3);
	int sres = -9;
	const string stream = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	string staging;
	cut_assert_equal_int(0, receive_stream(slave, stream, staging));		// every FILE's CRC matched the received bytes
	cut_assert_operator(count_files(staging), >, 0);
	rm_dir_flat(staging);
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

namespace {
	// a stream sent in two parts with a silent gap between them (the source's throttled checksum pass
	// before a FILE header), with KEEPALIVE lines every `ka_ms` during the gap when ka_ms > 0
	struct gap_feed {
		int fd;
		string head, tail;
		int gap_ms, ka_ms;
		pthread_t th;
		static void put(int fd, const string& d) {
			size_t off = 0;
			while (off < d.size()) {
				ssize_t w = ::write(fd, d.data() + off, d.size() - off);
				if (w <= 0) break;
				off += w;
			}
		}
		static void* run(void* a) {
			gap_feed* f = static_cast<gap_feed*>(a);
			put(f->fd, f->head);
			for (int waited = 0; waited < f->gap_ms; ) {
				const int step = f->ka_ms > 0 ? f->ka_ms : f->gap_ms;
				usleep(step * 1000);
				waited += step;
				if (f->ka_ms > 0) put(f->fd, "KEEPALIVE\r\n");
			}
			put(f->fd, f->tail);
			return NULL;
		}
	};

	// receive `stream` split before its first FILE line, with the gap; returns run_client's result
	int receive_with_gap(storage_rocksdb* slave, const string& stream, int gap_ms, int ka_ms, int read_timeout_ms, string& cause) {
		const size_t at = stream.find("FILE ");
		cut_assert_operator(at, !=, string::npos);
		char tmpl[] = "tmp_rocksdb_snap_gap_XXXXXX";
		string staging = mkdtemp(tmpl);
		serve_pair sp;
		gap_feed f;
		f.fd = sp.afd;
		fcntl(sp.afd, F_SETFL, fcntl(sp.afd, F_GETFL, 0) & ~O_NONBLOCK);
		f.head = stream.substr(0, at);
		f.tail = stream.substr(at);
		f.gap_ms = gap_ms;
		f.ka_ms = ka_ms;
		pthread_create(&f.th, NULL, &gap_feed::run, &f);
		connection_tcp* t = new connection_tcp(sp.cfd, sp.addr);
		t->set_read_timeout(read_timeout_ms);
		shared_connection c(t);
		recv_op* op = new recv_op(c, slave);
		op->set_receive_dir(staging);
		const int r = op->_run_client();
		cause = op->get_failure_cause();
		sp.close_peer();
		pthread_join(f.th, NULL);
		delete op;
		rm_dir_flat(staging);
		return r;
	}

	// a throttled serve (the checksum pass of each file takes a while) to a receiver with a short
	// read timeout; `keepalive`: whether the requester asked for the lines
	int throttled_serve_and_receive(storage_rocksdb* m, storage_rocksdb* slave, bool keepalive, string& cause) {
		serve_pair sp;
		connection_tcp* st = new connection_tcp(sp.afd, sp.addr);
		shared_connection sc(st);
		serve_op* sop = new serve_op(sc, m);
		sop->ask_extended_header();
		if (keepalive) sop->ask_keepalive();
		serve_run sr;
		sr.op = sop;
		sr.done = false;
		sr.result = 0;
		pthread_create(&sr.th, NULL, &serve_run::run, &sr);
		char tmpl[] = "tmp_rocksdb_snap_thr_XXXXXX";
		string staging = mkdtemp(tmpl);
		connection_tcp* ct = new connection_tcp(sp.cfd, sp.addr);
		ct->set_read_timeout(1000);
		shared_connection cc(ct);
		recv_op* rop = new recv_op(cc, slave);
		rop->set_receive_dir(staging);
		const int r = rop->_run_client();
		cause = rop->get_failure_cause();
		sp.close_peer();
		pthread_join(sr.th, NULL);
		delete rop;
		delete sop;
		rm_dir_flat(staging);
		return r;
	}
}

// THE ABORT: the source sends nothing while its (throttled) checksum pass reads a large file, so the
// receiver's read timeout (30 s in flared, 1 s here) ends the transfer — silently before, with the
// cause now stated. A node map accepted at that moment was only coincident.
void test_snapshot_receiver_times_out_when_the_source_is_silent_and_says_why() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 1);
	int sres = -9;
	const string stream = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	string cause;
	cut_assert_equal_int(-1, receive_with_gap(slave, stream, 2500, 0, 1000, cause));
	cut_assert_operator(cause.find("read timeout"), !=, string::npos);
	cut_assert_operator(cause.find("waiting for file 1"), !=, string::npos);
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

// the same silent gap with KEEPALIVE lines: the receiver waits it out and completes
void test_snapshot_receiver_waits_out_a_silent_checksum_pass_on_keepalives() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 1);
	int sres = -9;
	const string stream = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	string cause;
	cut_assert_equal_int(0, receive_with_gap(slave, stream, 2500, 300, 1000, cause));
	cut_assert_equal_string("", cause.c_str());
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

// end to end over the real serve: a 3 MB checkpoint at 1 MB/s takes seconds in each checksum pass, so
// without keepalives the 1 s receiver timeout ends it (the observed abort); with them it completes
void test_throttled_snapshot_serve_completes_with_keepalives_and_aborts_without() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(1024);
	fill_incompressible(m, 3);
	const int saved = op_repl_snapshot::keepalive_interval_ms;
	op_repl_snapshot::keepalive_interval_ms = 200;
	string cause;
	cut_assert_equal_int(-1, throttled_serve_and_receive(m, slave, false, cause));
	cut_assert_operator(cause.find("read timeout"), !=, string::npos);
	cut_assert_equal_int(0, throttled_serve_and_receive(m, slave, true, cause));
	op_repl_snapshot::keepalive_interval_ms = saved;
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

void test_snapshot_stream_with_a_corrupted_byte_is_refused_before_install() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 3);
	int sres = -9;
	string stream = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	// flip one byte inside a file body (past the first FILE header line)
	const size_t at = stream.find("FILE ");
	cut_assert_operator(at, !=, string::npos);
	const size_t body = stream.find("\r\n", at) + 2 + 4096;
	cut_assert_operator(body, <, stream.size() - 8);
	stream[body] = static_cast<char>(stream[body] ^ 0x5a);
	string staging;
	const uint64_t before = slave->get_repl_last_lsn();
	cut_assert_equal_int(-1, receive_stream(slave, stream, staging));		// the checksum mismatch aborts
	cppcut_assert_equal(before, slave->get_repl_last_lsn());		// nothing was installed
	rm_dir_flat(staging);
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}


// {{{ the receiver's offer of a concurrent seed (docs/design-concurrent-seed.md §1.2, PR 3): the capability is the header's
// "seed <token> <total_bytes>", the hooks run once each, a refusal ends the transfer before a file is written
namespace {
	struct hook_log {
		int					headers;
		int					first_files;
		op_repl_snapshot::seed_header	last;
		hook_log(): headers(0), first_files(0) {}
	};
	int receive_stream_with_offer(storage_rocksdb* slave, const string& stream, string& staging, const string& offer,
			hook_log& log, bool header_ok, bool first_file_ok) {
		char tmpl[] = "tmp_rocksdb_snap_recv_XXXXXX";
		staging = mkdtemp(tmpl);
		serve_pair sp;
		feed f;
		f.fd = sp.afd;
		fcntl(sp.afd, F_SETFL, fcntl(sp.afd, F_GETFL, 0) & ~O_NONBLOCK);
		f.data = stream;
		pthread_create(&f.th, NULL, &feed::run, &f);
		connection_tcp* t = new connection_tcp(sp.cfd, sp.addr);
		shared_connection c(t);
		recv_op* op = new recv_op(c, slave);
		op->set_receive_dir(staging);
		op->set_seed_offer(offer);
		op->set_header_hook([&log, header_ok](const op_repl_snapshot::seed_header& h, string& why) -> bool {
			log.headers++;
			log.last = h;
			why = "refused by the test";
			return header_ok;
		});
		op->set_first_file_hook([&log, first_file_ok](string& why) -> bool {
			log.first_files++;
			why = "no_space: refused by the test";
			return first_file_ok;
		});
		int r = op->_run_client();
		sp.close_peer();
		pthread_join(f.th, NULL);
		delete op;
		return r;
	}
	// the stream with its header line replaced
	string with_header(const string& stream, const string& header) {
		const size_t e = stream.find("\r\n");
		return header + stream.substr(e);
	}
}

void test_the_snapshot_client_takes_the_seed_capability_from_the_header_and_starts_the_reader_once() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 2);
	int sres = -9;
	const string plain = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	const string token = "0123456789abcdef0123456789abcdef";
	const string hdr = plain.substr(0, plain.find("\r\n"));
	cut_assert_equal_int(0, (int)hdr.compare(0, 9, "SNAPSHOT "));
	// a master that serves the offer: "seed <token> <total>" after the file count
	string staging;
	hook_log log;
	cut_assert_equal_int(0, receive_stream_with_offer(slave, with_header(plain, hdr + " seed " + token + " 12345"), staging, token, log, true, true));
	cppcut_assert_equal(1, log.headers);
	cppcut_assert_equal(1, log.first_files);
	cut_assert_true(log.last.has_seed);
	cut_assert_equal_string(token.c_str(), log.last.token.c_str());
	cppcut_assert_equal(static_cast<uint64_t>(12345), log.last.total_bytes);
	cut_assert_true(log.last.cp_seq > 0);
	cut_assert_operator(count_files(staging), >, 0);
	rm_dir_flat(staging);
	// an old master answers the plain header: no capability, the hooks still run (the standby then seeds serially)
	hook_log old_master;
	cut_assert_equal_int(0, receive_stream_with_offer(slave, plain, staging, token, old_master, true, true));
	cppcut_assert_equal(1, old_master.headers);
	cut_assert_false(old_master.last.has_seed);
	rm_dir_flat(staging);
	// a header that names another token is not the capability of this offer
	hook_log other;
	cut_assert_equal_int(0, receive_stream_with_offer(slave, with_header(plain, hdr + " seed ffffffffffffffffffffffffffffffff 99"), staging, token, other, true, true));
	cut_assert_false(other.last.has_seed);
	rm_dir_flat(staging);
	// no offer made: the capability words are not taken
	hook_log no_offer;
	cut_assert_equal_int(0, receive_stream_with_offer(slave, with_header(plain, hdr + " seed " + token + " 5"), staging, "", no_offer, true, true));
	cut_assert_false(no_offer.last.has_seed);
	rm_dir_flat(staging);
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}

void test_the_snapshot_client_ends_the_transfer_when_a_hook_refuses() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
	m->set_snapshot_bwlimit(0);
	fill_incompressible(m, 2);
	int sres = -9;
	const string plain = serve_whole_stream(m, &sres);
	cut_assert_equal_int(0, sres);
	const string token = "0123456789abcdef0123456789abcdef";
	const string hdr = plain.substr(0, plain.find("\r\n"));
	const string seeded = with_header(plain, hdr + " seed " + token + " 1");
	const uint64_t before = slave->get_repl_last_lsn();
	string staging;
	// the header hook refuses: no file is written
	hook_log h1;
	cut_assert_equal_int(-1, receive_stream_with_offer(slave, seeded, staging, token, h1, false, true));
	cppcut_assert_equal(1, h1.headers);
	cppcut_assert_equal(0, h1.first_files);
	cppcut_assert_equal(0, count_files(staging));
	rm_dir_flat(staging);
	// the first-file hook (the space precheck) refuses: no byte of a file is kept
	hook_log h2;
	cut_assert_equal_int(-1, receive_stream_with_offer(slave, seeded, staging, token, h2, true, false));
	cppcut_assert_equal(1, h2.headers);
	cppcut_assert_equal(1, h2.first_files);
	cppcut_assert_equal(0, count_files(staging));
	rm_dir_flat(staging);
	cppcut_assert_equal(before, slave->get_repl_last_lsn());
	drop_rocksdb(slave, wal_slave_dir);
	drop_rocksdb(m, wal_master_dir);
}
// }}}

	// {{{ WAL archive (wal_archive.h)
	const char wa_restore_dir[] = "tmp_rocksdb_wa_restore";
	const char wa_seg_dir[] = "tmp_rocksdb_wa_segments";

	// The batches a copy wrote after `from`, as the archiver records them.
	vector<wal_archive::record> wa_records_since(storage_rocksdb* s, uint64_t from, int64_t time_us = 1) {
		vector<pair<uint64_t, rocksdb::WriteBatch>> u;
		cut_assert_equal_int(0, s->get_updates_since(from, u, 0, 0, NULL, from));
		vector<wal_archive::record> out;
		for (size_t i = 0; i < u.size(); i++) {
			wal_archive::record r;
			r.lsn = u[i].first;
			r.count = u[i].second.Count();
			r.time_us = time_us + static_cast<int64_t>(i);
			r.data = u[i].second.Data();
			out.push_back(r);
		}
		return out;
	}

	wal_archive::identity wa_identity_of(storage_rocksdb* s) {
		wal_archive::identity id;
		id.incarnation = s->get_incarnation();
		id.epoch = s->get_source_epoch();
		id.master_id = s->get_master_id();
		return id;
	}

	void wa_reset_dirs() {
		cut_remove_path(wa_restore_dir, NULL);
		cut_remove_path(wa_seg_dir, NULL);
		mkdir(wa_seg_dir, 0700);
	}

	// Copies a checkpoint to the restore directory (a restore downloads one).
	void wa_restore_from(const string& checkpoint) {
		cut_remove_path(wa_restore_dir, NULL);
		const string cmd = "cp -a '" + checkpoint + "' '" + string(wa_restore_dir) + "'";
		cut_assert_equal_int(0, system(cmd.c_str()));
	}

	string wa_dump(const string& dir) {
		storage_rocksdb reader(dir, 1, 0);
		char* buf = NULL;
		size_t len = 0;
		FILE* f = open_memstream(&buf, &len);
		int r = reader.dump_checkpoint(dir, f);
		fclose(f);
		string out = r == 0 ? string(buf, len) : string("dump failed");
		free(buf);
		return out;
	}

	uint64_t wa_seq_of(const string& dir) {
		rocksdb::DB* db = NULL;
		rocksdb::Options opt;
		vector<string> names;
		rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(opt), dir, &names);
		vector<rocksdb::ColumnFamilyDescriptor> d;
		for (size_t i = 0; i < names.size(); i++) {
			d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions(opt)));
		}
		vector<rocksdb::ColumnFamilyHandle*> h;
		if (!rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(opt), dir, d, &h, &db).ok()) {
			return 0;
		}
		uint64_t seq = db->GetLatestSequenceNumber();
		for (size_t i = 0; i < h.size(); i++) db->DestroyColumnFamilyHandle(h[i]);
		delete db;
		return seq;
	}

	int wa_replay(int64_t until_us, string& summary) {
		char* buf = NULL;
		size_t len = 0;
		FILE* f = open_memstream(&buf, &len);
		int r = wal_archive::replay(wa_restore_dir, wa_seg_dir, until_us, f);
		fclose(f);
		summary.assign(buf, len);
		free(buf);
		return r;
	}

	// The backup's base marker carries the checkpoint's own sequence number and
	// the identity read from the checkpoint.
	void test_wal_archive_backup_writes_base_marker() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261118-000000", cp));
		wal_archive::base b;
		const int r = wal_archive::read_base_file(cp, b);
		const uint64_t cp_seq = wa_seq_of(cp);
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb(s, wal_master_dir);
		cut_assert_equal_int(0, r);
		cppcut_assert_equal(cp_seq, b.seq);
		cut_assert_true(b.id == id);
		cut_assert_true(b.id.complete());
		cut_notify("wal archive: checked");
	}

	void test_wal_archive_base_marker_round_trip_and_refusals() {
		wal_archive::base b;
		b.seq = 42;
		b.time = 1794990000;
		b.id.incarnation = "3:aaaa";
		b.id.epoch = "7:bbbb";
		b.id.master_id = "cccc";
		wal_archive::base got;
		cut_assert_equal_int(0, wal_archive::parse_base(wal_archive::format_base(b), got));
		cppcut_assert_equal(static_cast<uint64_t>(42), got.seq);
		cut_assert_true(got.id == b.id);
		cut_assert_equal_int(-1, wal_archive::parse_base("FLAREBASE 1 seq=42 epoch=e master_id=m time=1\n", got));	// no incarnation
		cut_assert_equal_int(-1, wal_archive::parse_base("FLAREBASE 2 seq=42\n", got));
		cut_assert_equal_int(-1, wal_archive::parse_base("FLAREBASE 1 seq=-1 incarnation=i epoch=e master_id=m time=1\n", got));
		cut_notify("wal archive: checked");
	}

	// A segment is whole or refused: a flipped byte, a missing trailer or a
	// record that does not continue are errors, never a partial result.
	void test_wal_archive_segment_round_trip_and_corruption() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		const uint64_t from = s->get_latest_sequence_number();
		for (int i = 0; i < 5; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "k" + boost::lexical_cast<string>(i), "v"));
		}
		vector<wal_archive::record> rs = wa_records_since(s, from);
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb(s, wal_master_dir);
		cut_assert_operator(rs.size(), >=, static_cast<size_t>(5));

		string path, err;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, rs, 1000, path, err));
		wal_archive::identity got_id;
		vector<wal_archive::record> got;
		cut_assert_equal_int(0, wal_archive::read_segment(path, got_id, got, err));
		cut_assert_true(got_id == id);
		cppcut_assert_equal(rs.size(), got.size());
		cppcut_assert_equal(rs.back().last_lsn(), got.back().last_lsn());

		string content;
		{
			std::ifstream in(path.c_str(), std::ios::binary);
			content.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
		}
		// a flipped byte inside the first record's data
		string bad = content;
		const size_t data_at = bad.find('\n', bad.find("\nR ") + 1) + 1;
		bad[data_at + 5] ^= 0x55;
		{ std::ofstream o(path.c_str(), std::ios::binary | std::ios::trunc); o << bad; }
		cut_assert_equal_int(-1, wal_archive::read_segment(path, got_id, got, err));
		// no trailer
		bad = content.substr(0, content.rfind("END "));
		{ std::ofstream o(path.c_str(), std::ios::binary | std::ios::trunc); o << bad; }
		cut_assert_equal_int(-1, wal_archive::read_segment(path, got_id, got, err));
		// records that do not continue
		vector<wal_archive::record> holed;
		holed.push_back(rs[0]);
		holed.push_back(rs[2]);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, holed, 2000, path, err));
		cut_assert_equal_int(-1, wal_archive::read_segment(path, got_id, got, err));
		wa_reset_dirs();
		cut_notify("wal archive: checked");
	}

	wal_archive::record wa_fake(uint64_t lsn, uint32_t count, int64_t t, const string& data = "x") {
		wal_archive::record r;
		r.lsn = lsn;
		r.count = count;
		r.time_us = t;
		r.data = data + boost::lexical_cast<string>(lsn);
		return r;
	}

	void test_wal_archive_plan_contiguity_duplicates_conflicts_and_time() {
		vector<wal_archive::record> rs;
		rs.push_back(wa_fake(11, 2, 100));		// 11..12
		rs.push_back(wa_fake(13, 1, 200));
		rs.push_back(wa_fake(11, 2, 100));		// the same batch archived twice
		rs.push_back(wa_fake(5, 3, 50));		// before the base: skipped
		rs.push_back(wa_fake(14, 3, 300));		// 14..16
		rs.push_back(wa_fake(20, 1, 400));		// after a hole at 17
		wal_archive::replay_plan p = wal_archive::plan_replay(10, rs, 0);
		cppcut_assert_equal(static_cast<size_t>(3), p.apply.size());
		cppcut_assert_equal(static_cast<uint64_t>(16), p.last_lsn);
		cut_assert_true(p.gap);
		cppcut_assert_equal(static_cast<uint64_t>(17), p.gap_expected);
		cppcut_assert_equal(static_cast<uint64_t>(20), p.gap_found);

		// time bound: a batch received at the bound is kept, the next is not
		p = wal_archive::plan_replay(10, rs, 200);
		cppcut_assert_equal(static_cast<size_t>(2), p.apply.size());
		cut_assert_true(p.stopped_by_until);
		cut_assert_false(p.gap);

		// a different batch at a planned position: two histories mixed
		vector<wal_archive::record> mixed = rs;
		mixed.push_back(wa_fake(13, 1, 200, "other"));
		p = wal_archive::plan_replay(10, mixed, 0);
		cut_assert_true(p.conflict);

		// a batch straddling the base is not this copy's history
		vector<wal_archive::record> straddle;
		straddle.push_back(wa_fake(9, 3, 1));		// 9..11 over base 10
		p = wal_archive::plan_replay(10, straddle, 0);
		cut_assert_true(p.conflict);
		cppcut_assert_equal(static_cast<size_t>(0), p.apply.size());
		cut_notify("wal archive: checked");
	}

	// The whole path: backup -> later writes archived -> restore the
	// checkpoint and replay: the restored copy equals the source at the last
	// archived batch, in the SAME sequence space.
	void test_wal_archive_replay_reaches_the_last_archived_batch() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		cut_assert_equal_int(0, storage_set_string(s, "gone", "1"));
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261118-000001", cp));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		for (int i = 0; i < 40; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "k" + boost::lexical_cast<string>(i), string(100, 'a' + i % 26)));
		}
		storage::result res;
		storage::entry e;
		e.key = "gone";
		e.version = 0;
		cut_assert_equal_int(0, s->remove(e, res, 0));
		vector<wal_archive::record> rs = wa_records_since(s, b.seq);
		const wal_archive::identity id = wa_identity_of(s);
		string head_cp;
		cut_assert_equal_int(0, s->create_named_backup("20261118-000002", head_cp));
		const uint64_t head = s->get_latest_sequence_number();
		drop_rocksdb_noremove(s);

		const size_t half = rs.size() / 2;
		vector<wal_archive::record> a(rs.begin(), rs.begin() + half), c(rs.begin() + half, rs.end());
		string path, err;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, c, 2, path, err));

		wa_restore_from(cp);
		string summary;
		const int r = wa_replay(0, summary);
		const uint64_t restored_seq = wa_seq_of(wa_restore_dir);
		const string restored = wa_dump(wa_restore_dir);
		const string expected = wa_dump(head_cp);
		cut_remove_path(wal_master_dir, NULL);
		cut_assert_equal_int(0, r, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(rs.back().last_lsn(), restored_seq);
		cut_assert_operator(head, >=, restored_seq);
		cut_assert_true(restored == expected);
		cut_assert_true(summary.find("gap=0") != string::npos, cut_message("%s", summary.c_str()));
		wa_reset_dirs();
		cut_notify("wal archive replay: %s", summary.c_str());
	}

	// RESUME RULE: a replay interrupted part way continues the same chain; a
	// database written past the base by anything else is refused, and so is a
	// chain whose batch at a replayed position differs.
	void test_wal_archive_replay_resume_only_the_same_chain() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261118-000003", cp));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		for (int i = 0; i < 10; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "r" + boost::lexical_cast<string>(i), "v"));
		}
		vector<wal_archive::record> rs = wa_records_since(s, b.seq);
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb_noremove(s);
		const size_t half = rs.size() / 2;
		vector<wal_archive::record> a(rs.begin(), rs.begin() + half), c(rs.begin() + half, rs.end());
		string path, err, summary;

		// 1) first segment only, then the second arrives: continues
		wa_restore_from(cp);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cppcut_assert_equal(a.back().last_lsn(), wa_seq_of(wa_restore_dir));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, c, 2, path, err));
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cppcut_assert_equal(rs.back().last_lsn(), wa_seq_of(wa_restore_dir));
		// a re-run at the end applies nothing and succeeds
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("applied=0") != string::npos, cut_message("%s", summary.c_str()));

		// 2) a database written past the base by something else: refused
		wa_restore_from(cp);
		{
			rocksdb::DB* db = NULL;
			rocksdb::Options opt;
			vector<string> names;
			rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(opt), wa_restore_dir, &names);
			vector<rocksdb::ColumnFamilyDescriptor> d;
			for (size_t i = 0; i < names.size(); i++) {
				d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions(opt)));
			}
			vector<rocksdb::ColumnFamilyHandle*> h;
			cut_assert_true(rocksdb::DB::Open(rocksdb::DBOptions(opt), wa_restore_dir, d, &h, &db).ok());
			// exactly as many sequence numbers as the first archived batch
			rocksdb::WriteBatch wb;
			for (uint32_t k = 0; k < rs[0].count; k++) {
				wb.Put("foreign" + boost::lexical_cast<string>(k), "x");
			}
			cut_assert_true(db->Write(rocksdb::WriteOptions(), &wb).ok());
			for (size_t i = 0; i < h.size(); i++) db->DestroyColumnFamilyHandle(h[i]);
			delete db;
		}
		cut_assert_equal_int(3, wa_replay(0, summary), cut_message("%s", summary.c_str()));

		// 3) the journal names other batches than the archive now holds
		wa_restore_from(cp);
		cut_remove_path(wa_seg_dir, NULL);
		mkdir(wa_seg_dir, 0700);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_remove_path(wa_seg_dir, NULL);
		mkdir(wa_seg_dir, 0700);
		vector<wal_archive::record> other = a;
		// same positions, but the last replayed batch differs (a value byte)
		other.back().data[other.back().data.size() - 1] ^= 0x01;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, other, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, c, 2, path, err));
		cut_assert_equal_int(3, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("journal=differs") != string::npos, cut_message("%s", summary.c_str()));

		// 4) a segment of another identity is ignored, not mixed in
		wa_restore_from(cp);
		cut_remove_path(wa_seg_dir, NULL);
		mkdir(wa_seg_dir, 0700);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		wal_archive::identity foreign = id;
		foreign.incarnation += "x";
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, foreign, c, 3, path, err));
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("foreign=1") != string::npos, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(a.back().last_lsn(), wa_seq_of(wa_restore_dir));

		cut_remove_path(wal_master_dir, NULL);
		wa_reset_dirs();
		cut_notify("wal archive: checked");
	}

	// The archiver reads the SOURCE's real reply: identity tuple in the EPOCH
	// line, batches kept only on END.
	void test_wal_archive_follower_reads_a_source_reply() {
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t from = m->get_latest_sequence_number();
		for (int i = 0; i < 3; i++) {
			cut_assert_equal_int(0, storage_set_string(m, "f" + boost::lexical_cast<string>(i), "v"));
		}
		const uint64_t head = m->get_latest_sequence_number();
		const wal_archive::identity id = wa_identity_of(m);
		char request[BUFSIZ];
		snprintf(request, sizeof(request), " %llu %s %s 100 1048576\r\n", (unsigned long long)from,
			id.master_id.c_str(), id.epoch.c_str());
		shared_connection c(new connection_sstream(request));
		serving_sync_wal op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		const string reply = static_cast<connection_sstream*>(c.get())->get_output();
		drop_rocksdb(m, wal_master_dir);

		// the identity tuple is on the EPOCH line
		cut_assert_true(reply.find("EPOCH " + id.epoch + " ") == 0, cut_message("%s", reply.substr(0, 200).c_str()));
		cut_assert_true(reply.find(" " + id.incarnation + " " + id.master_id + "\r\n") != string::npos);

		uint64_t cursor = from, latest = 0;
		vector<wal_archive::record> out;
		bool more = false;
		string reason;
		shared_connection r(new connection_sstream(reply));
		cut_assert_equal_int(wal_archive::follower::response_ok,
			wal_archive::follower::read_response(r, id, cursor, out, more, latest, reason));
		cppcut_assert_equal(head, cursor);
		cut_assert_false(out.empty());
		cppcut_assert_equal(from + 1, out.front().lsn);

		// the same reply ending in an error instead of END keeps nothing
		string cut_reply = reply.substr(0, reply.rfind("END"));
		cut_reply += "SERVER_ERROR identity_changed\r\n";
		cursor = from;
		out.clear();
		shared_connection r2(new connection_sstream(cut_reply));
		cut_assert_equal_int(wal_archive::follower::response_needs_base,
			wal_archive::follower::read_response(r2, id, cursor, out, more, latest, reason));
		cppcut_assert_equal(from, cursor);
		cut_assert_true(out.empty());

		// another copy (incarnation) -> needs a new base, nothing kept
		wal_archive::identity other = id;
		other.incarnation += "x";
		cursor = from;
		shared_connection r3(new connection_sstream(reply));
		cut_assert_equal_int(wal_archive::follower::response_needs_base,
			wal_archive::follower::read_response(r3, other, cursor, out, more, latest, reason));
		cut_assert_equal_string("incarnation_changed", reason.c_str());
		cut_assert_true(out.empty());

		// an EPOCH line without the identity tokens (older source): fail closed
		const string old_epoch = "EPOCH " + id.epoch + " 10\r\nEND\r\n";
		shared_connection r4(new connection_sstream(old_epoch));
		cut_assert_equal_int(wal_archive::follower::response_retry,
			wal_archive::follower::read_response(r4, id, cursor, out, more, latest, reason));
		cut_assert_equal_string("source_without_identity", reason.c_str());

		// purged / other history -> new base
		const char* needs[] = { "SERVER_ERROR lsn_purged\r\n", "SERVER_ERROR epoch_mismatch x\r\n",
			"SERVER_ERROR master_id_mismatch y\r\n" };
		for (size_t i = 0; i < 3; i++) {
			shared_connection rn(new connection_sstream(needs[i]));
			cut_assert_equal_int(wal_archive::follower::response_needs_base,
				wal_archive::follower::read_response(rn, id, cursor, out, more, latest, reason));
		}
		shared_connection ru(new connection_sstream("SERVER_ERROR restored_unverified\r\n"));
		cut_assert_equal_int(wal_archive::follower::response_retry,
			wal_archive::follower::read_response(ru, id, cursor, out, more, latest, reason));
		cut_notify("wal archive: checked");
	}

	// FAIL CLOSED on an incomplete archive: replay applies the contiguous part
	// and returns 4 when the archive holds history it did not reach — a corrupt
	// LAST segment (no gap shows for it), a missing middle segment, or a
	// different batch at a covered position. A corrupt segment whose range is
	// covered by another one costs nothing and stays 0.
	void test_wal_archive_replay_refuses_an_incomplete_archive() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261118-000009", cp));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		for (int i = 0; i < 9; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "x" + boost::lexical_cast<string>(i), "v"));
		}
		vector<wal_archive::record> rs = wa_records_since(s, b.seq, 1000);
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb_noremove(s);
		cut_assert_operator(rs.size(), >=, static_cast<size_t>(9));
		vector<wal_archive::record> a(rs.begin(), rs.begin() + 3), m(rs.begin() + 3, rs.begin() + 6), z(rs.begin() + 6, rs.end());
		string path, err, summary;
		auto corrupt = [](const string& f) {
			std::fstream io(f.c_str(), std::ios::in | std::ios::out | std::ios::binary);
			io.seekp(-12, std::ios::end);
			char c = 0;
			io.read(&c, 1);
			io.seekp(-12, std::ios::end);
			c ^= 0x5a;
			io.write(&c, 1);
		};
		auto reset_segs = [&]() { cut_remove_path(wa_seg_dir, NULL); mkdir(wa_seg_dir, 0700); };

		// 1) the last segment corrupt: no gap, but history lost -> 4
		wa_restore_from(cp);
		reset_segs();
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, m, 2, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, z, 3, path, err));
		corrupt(path);
		cut_assert_equal_int(4, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("gap=0") != string::npos, cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("corrupt_beyond=1 complete=0") != string::npos, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(m.back().last_lsn(), wa_seq_of(wa_restore_dir));	// the contiguous part is applied

		// 2) a middle segment missing -> 4 (gap)
		wa_restore_from(cp);
		reset_segs();
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, z, 3, path, err));
		cut_assert_equal_int(4, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("gap=1") != string::npos, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(a.back().last_lsn(), wa_seq_of(wa_restore_dir));

		// 3) a different batch at a covered position -> 4 (conflict)
		wa_restore_from(cp);
		reset_segs();
		vector<wal_archive::record> other(m.begin(), m.begin() + 1);
		other[0].data[other[0].data.size() - 1] ^= 0x01;	// a value byte: still a batch
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, m, 2, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, other, 4, path, err));
		cut_assert_equal_int(4, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("conflict=1") != string::npos, cut_message("%s", summary.c_str()));

		// 4) a corrupt duplicate of a covered range costs nothing -> 0
		wa_restore_from(cp);
		reset_segs();
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 5, path, err));
		corrupt(path);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, m, 2, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, z, 3, path, err));
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("corrupt=1 corrupt_beyond=0 complete=1") != string::npos, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(z.back().last_lsn(), wa_seq_of(wa_restore_dir));

		// 5) past a time bound that stopped the replay, a corrupt segment is not wanted -> 0
		wa_restore_from(cp);
		reset_segs();
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, a, 1, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, m, 2, path, err));
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, z, 3, path, err));
		corrupt(path);
		cut_assert_equal_int(0, wa_replay(a.back().time_us, summary), cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("until=1") != string::npos && summary.find("complete=1") != string::npos,
			cut_message("%s", summary.c_str()));

		cut_remove_path(wal_master_dir, NULL);
		wa_reset_dirs();
		cut_notify("wal archive: incomplete archives refused");
	}

	// One field of /proc/self/status, in KiB (VmRSS, VmHWM).
	long wa_status_kb(const char* field) {
		FILE* f = fopen("/proc/self/status", "r");
		long kb = -1;
		if (f != NULL) {
			char line[256];
			const size_t n = strlen(field);
			while (fgets(line, sizeof(line), f) != NULL) {
				if (strncmp(line, field, n) == 0 && line[n] == ':') {
					kb = strtol(line + n + 1, NULL, 10);
					break;
				}
			}
			fclose(f);
		}
		return kb;
	}

	// Resets this process's peak RSS (VmHWM) to its current RSS.
	bool wa_reset_peak_rss() {
		FILE* f = fopen("/proc/self/clear_refs", "w");
		if (f == NULL) return false;
		const bool ok = fputs("5", f) >= 0;
		return fclose(f) == 0 && ok;
	}

	// Builds a chain of `mib` MiB of 1 MiB values after a fresh base, writing
	// segments of 16 batches as it reads them (the test itself never holds the
	// chain), then replays it and returns how much the process's peak RSS grew
	// above its RSS at the start of the replay (KiB). Measured in this process:
	// a forked child would inherit RocksDB's background thread pool without
	// its threads, and a replay that needs a flush would wait forever.
	long wa_replay_growth_kb(int mib, string& summary) {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261119-" + boost::lexical_cast<string>(mib), cp));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		const wal_archive::identity id = wa_identity_of(s);
		{
			const string v(1 << 20, 'w');
			for (int i = 0; i < mib; i++) {
				cut_assert_equal_int(0, storage_set_string(s, "big" + boost::lexical_cast<string>(i), v));
			}
		}
		uint64_t from = b.seq;
		int64_t t = 1;
		for (;;) {
			vector<pair<uint64_t, rocksdb::WriteBatch>> u;
			cut_assert_equal_int(0, s->get_updates_since(from, u, 16, 0, NULL, from));
			if (u.empty()) break;
			vector<wal_archive::record> rs;
			for (size_t i = 0; i < u.size(); i++) {
				wal_archive::record r;
				r.lsn = u[i].first;
				r.count = u[i].second.Count();
				r.time_us = t++;
				r.data = u[i].second.Data();
				rs.push_back(r);
			}
			string path, err;
			cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, rs, t, path, err));
			from = rs.back().last_lsn();
		}
		drop_rocksdb_noremove(s);
		wa_restore_from(cp);
		cut_assert_true(wa_reset_peak_rss(), cut_message("cannot reset the peak RSS (/proc/self/clear_refs)"));
		const long before = wa_status_kb("VmRSS");
		char* buf = NULL;
		size_t len = 0;
		FILE* out = open_memstream(&buf, &len);
		cut_assert_not_null(out);
		const int rc = wal_archive::replay(wa_restore_dir, wa_seg_dir, 0, out);
		fclose(out);
		const long peak = wa_status_kb("VmHWM");
		summary.assign(buf, len);
		free(buf);
		cut_remove_path(wal_master_dir, NULL);
		cut_assert_equal_int(0, rc, cut_message("%s", summary.c_str()));
		cut_assert_true(summary.find("complete=1") != string::npos, cut_message("%s", summary.c_str()));
		cut_assert_true(before > 0 && peak >= before, cut_message("VmRSS %ld KiB, VmHWM %ld KiB", before, peak));
		return peak - before;
	}

	// BOUNDED MEMORY: the replay reads the archive one record at a time, so
	// the memory it uses does not grow with the chain. Measured in this
	// process (its peak RSS above its RSS at the start) for a 64 MiB and a
	// 256 MiB chain of 1 MiB batches: both stay far below the chain, and the
	// larger chain does not cost proportionally more.
	void test_wal_archive_replay_memory_does_not_grow_with_the_chain() {
		string s64, s256;
		const long g64 = wa_replay_growth_kb(64, s64);
		const long g256 = wa_replay_growth_kb(256, s256);
		wa_reset_dirs();
		cut_notify("wal archive replay memory: 64 MiB chain +%ld KiB, 256 MiB chain +%ld KiB", g64, g256);
		cut_assert_true(s256.find(" applied=0 ") == string::npos, cut_message("%s", s256.c_str()));
		cut_assert_operator(g256, <, 128L * 1024, cut_message("256 MiB chain grew %ld KiB", g256));
		// 4x the chain must not cost anything near 4x: allow the memtables' fill
		cut_assert_operator(g256, <, g64 + 48L * 1024, cut_message("64 MiB +%ld KiB, 256 MiB +%ld KiB", g64, g256));
	}

	// A canned repl_sync_wal source on a real TCP port: the first connection
	// gets `first`, every later one `idle`.
	struct canned_source {
		int lfd;
		int port;
		string first, idle;
		volatile bool stop;
		int served;
		pthread_t th;
		canned_source(const string& f, const string& i): lfd(-1), port(0), first(f), idle(i), stop(false), served(0) {
			lfd = socket(AF_INET, SOCK_STREAM, 0);
			int one = 1;
			setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
			struct sockaddr_in a;
			memset(&a, 0, sizeof(a));
			a.sin_family = AF_INET;
			a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			bind(lfd, (struct sockaddr*)&a, sizeof(a));
			listen(lfd, 8);
			socklen_t l = sizeof(a);
			getsockname(lfd, (struct sockaddr*)&a, &l);
			port = ntohs(a.sin_port);
			fcntl(lfd, F_SETFL, fcntl(lfd, F_GETFL, 0) | O_NONBLOCK);
			pthread_create(&th, NULL, run, this);
		}
		~canned_source() {
			stop = true;
			pthread_join(th, NULL);
			::close(lfd);
		}
		static void* run(void* p) {
			canned_source* s = static_cast<canned_source*>(p);
			while (!s->stop) {
				int fd = accept(s->lfd, NULL, NULL);
				if (fd < 0) {
					usleep(10000);
					continue;
				}
				char c;
				while (read(fd, &c, 1) == 1 && c != '\n') {}
				const string& r = s->served++ == 0 ? s->first : s->idle;
				size_t off = 0;
				while (off < r.size()) {
					ssize_t w = write(fd, r.data() + off, r.size() - off);
					if (w <= 0) break;
					off += static_cast<size_t>(w);
				}
				::close(fd);
			}
			return NULL;
		}
	};

	struct stop_after {
		volatile sig_atomic_t flag;
		int usec;
		pthread_t th;
		explicit stop_after(int u): flag(0), usec(u) { pthread_create(&th, NULL, run, this); }
		~stop_after() { pthread_join(th, NULL); }
		static void* run(void* p) {
			stop_after* s = static_cast<stop_after*>(p);
			usleep(s->usec);
			s->flag = 1;
			return NULL;
		}
	};

	// The follower as `flared --wal-archive-follow` runs it: real TCP, and NO
	// process-wide stats object (the offline mode skips the server start-up).
	// It must not crash, must write the batches to a closed segment and record
	// the synced time (CI 44299609676: it died on the first read).
	void test_wal_archive_follower_over_tcp_without_server_startup() {
		wa_reset_dirs();
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t from = m->get_latest_sequence_number();
		for (int i = 0; i < 3; i++) {
			cut_assert_equal_int(0, storage_set_string(m, "t" + boost::lexical_cast<string>(i), "v"));
		}
		const uint64_t head = m->get_latest_sequence_number();
		const wal_archive::identity id = wa_identity_of(m);
		char request[BUFSIZ];
		snprintf(request, sizeof(request), " %llu %s %s 100 1048576\r\n", (unsigned long long)from,
			id.master_id.c_str(), id.epoch.c_str());
		shared_connection c(new connection_sstream(request));
		serving_sync_wal op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		const string reply = static_cast<connection_sstream*>(c.get())->get_output();
		char idle[512];
		snprintf(idle, sizeof(idle), "EPOCH %s %llu %s %s\r\nEND\r\n", id.epoch.c_str(),
			(unsigned long long)head, id.incarnation.c_str(), id.master_id.c_str());
		drop_rocksdb(m, wal_master_dir);

		int rc = -1;
		{
			canned_source src(reply, idle);
			wal_archive::follower::options o;
			o.host = "127.0.0.1";
			o.port = src.port;
			o.id = id;
			o.from_lsn = from;
			o.out_dir = wa_seg_dir;
			o.segment_seconds = 1;
			o.poll_usec = 50000;
			stats* saved = stats_object;
			stats_object = NULL;
			{
				stop_after stopper(2500000);
				wal_archive::follower f(o);
				rc = f.run(&stopper.flag);
			}
			delete stats_object;
			stats_object = saved;
		}
		cut_assert_equal_int(wal_archive::follower::exit_ok, rc);
		vector<wal_archive::record> got;
		DIR* d = opendir(wa_seg_dir);
		cut_assert_not_null(d);
		struct dirent* e;
		int segments = 0;
		while ((e = readdir(d)) != NULL) {
			const string n = e->d_name;
			if (n.size() > 4 && n.compare(n.size() - 4, 4, ".wal") == 0) {
				wal_archive::identity sid;
				vector<wal_archive::record> rs;
				string err;
				cut_assert_equal_int(0, wal_archive::read_segment(string(wa_seg_dir) + "/" + n, sid, rs, err));
				cut_assert_true(sid == id);
				got.insert(got.end(), rs.begin(), rs.end());
				segments++;
			}
		}
		closedir(d);
		cut_assert_operator(segments, >=, 1);
		cut_assert_false(got.empty());
		cppcut_assert_equal(from + 1, got.front().lsn);
		cppcut_assert_equal(head, got.back().last_lsn());
		struct stat st;
		cut_assert_equal_int(0, stat((string(wa_seg_dir) + "/synced").c_str(), &st));
		wa_reset_dirs();
		cut_notify("wal archive: follower over tcp, %d segment(s), %zu batches", segments, got.size());
	}

	// An existing slave follower still reads the longer EPOCH line.
	void test_follow_client_accepts_the_identity_tuple_epoch_line() {
		storage_rocksdb* s = make_rocksdb(wal_slave_dir);
		const uint64_t cursor0 = s->get_repl_last_lsn();
		const string reply = "EPOCH " + s->get_source_epoch() + " 10 inc mid\r\nEND\r\n";
		shared_connection c(new connection_sstream(reply));
		op_repl_sync_wal op(c, s);
		cut_assert_equal_int(0, op.run_client_follow(cursor0, s->get_master_id(), s->get_source_epoch(),
			s->get_incarnation(), 10, 1 << 20));
		cppcut_assert_equal(static_cast<uint64_t>(10), op.get_server_latest_lsn());
		drop_rocksdb(s, wal_slave_dir);
		cut_notify("wal archive: checked");
	}
	// }}}


	// {{{ follow throughput measurement
	// Where a follower's time goes: reading a slice from the source
	// (get_updates_since, one WAL iterator per call) versus applying it
	// (apply_wal_batch per source batch, or apply_wal_batches per group).
	// Prints the numbers; asserts that both ways end with the same copy.
	double bench_now() {
		struct timespec ts;
		clock_gettime(CLOCK_MONOTONIC, &ts);
		return ts.tv_sec + ts.tv_nsec / 1e9;
	}

	struct follow_bench_result {
		double read_s, apply_s;
		uint64_t batches;
		uint32_t items;
		uint64_t cursor;
		int slices;
	};

	// n writes of 512-byte values into a source (single-key batches, as the
	// forwarded/ordinary write path produces), then a staged copy that follows
	// it in slices of at most max_batches, applying `group` batches per call.
	follow_bench_result follow_bench(int n, uint64_t max_batches, size_t group, bool with_deletes) {
		follow_bench_result res = {0, 0, 0, 0, 0, 0};
		storage_rocksdb* src = make_rocksdb(wal_master_dir);
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		storage_set_string(src, "seed", "x");
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		static int attempt = 0;
		char attempt_name[32];
		snprintf(attempt_name, sizeof(attempt_name), "bench%d", ++attempt);
		storage_rocksdb* stg = live->open_staging(attempt_name, false);
		cut_assert_not_null(stg);
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));

		const string value(512, 'v');
		for (int i = 0; i < n; i++) {
			char k[32];
			snprintf(k, sizeof(k), "bench-%08d", i);
			cut_assert_equal_int(0, storage_set_string(src, k, value));
			if (with_deletes && i % 7 == 3) {
				snprintf(k, sizeof(k), "bench-%08d", i - 2);
				cut_assert_equal_int(0, storage_remove_key(src, k));
			}
			if (with_deletes && i % 11 == 5) {
				snprintf(k, sizeof(k), "bench-%08d", i - 4);
				cut_assert_equal_int(0, storage_set_string(src, k, "again"));
			}
		}

		uint64_t cursor = l0;
		for (;;) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			bool more = false;
			double a = bench_now();
			cut_assert_equal_int(0, src->get_updates_since(cursor, updates, max_batches, 4 * 1024 * 1024, &more, cursor));
			res.read_s += bench_now() - a;
			if (updates.empty()) break;
			a = bench_now();
			for (size_t i = 0; i < updates.size(); i += group) {
				vector<pair<uint64_t, rocksdb::WriteBatch> > g(updates.begin() + i,
					updates.begin() + std::min(updates.size(), i + group));
				uint64_t ap = 0, sk = 0;
				storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
				cut_assert_equal_int(0, stg->apply_wal_batches(epoch, "", g, ap, sk, why));
			}
			res.apply_s += bench_now() - a;
			res.batches += updates.size();
			cursor = stg->get_repl_last_lsn();
			res.slices++;
			if (!more) break;
		}
		res.cursor = cursor;
		res.items = stg->count();
		cppcut_assert_equal(src->count() - 1, res.items);
		// same keys, same values
		for (int i = 0; i < n; i += (with_deletes ? 1 : 97)) {
			char k[32];
			snprintf(k, sizeof(k), "bench-%08d", i);
			string a, b;
			const int ra = storage_get_string(src, k, a);
			const int rb = storage_get_string(stg, k, b);
			cppcut_assert_equal(ra, rb);
			cppcut_assert_equal(a, b);
		}
		drop_rocksdb(src, wal_master_dir);
		drop_rocksdb(live, wal_slave_dir);
		return res;
	}

	void test_follow_throughput_measurement() {
		const int n = getenv("FLARE_BENCH_N") ? atoi(getenv("FLARE_BENCH_N")) : 20000;
		const uint64_t max_batches = getenv("FLARE_BENCH_BATCHES") ? atoll(getenv("FLARE_BENCH_BATCHES")) : 256;
		const follow_bench_result one = follow_bench(n, max_batches, 1, false);
		const follow_bench_result grp = follow_bench(n, max_batches, op_repl_sync_wal::kApplyGroupBatches, false);
		cut_notify("follow bench: %d writes, slices of <=%llu batches. one batch per apply: read %.0f/s apply %.0f/s combined %.0f/s | %zu batches per apply: read %.0f/s apply %.0f/s combined %.0f/s",
			n, (unsigned long long)max_batches,
			one.batches / one.read_s, one.batches / one.apply_s, one.batches / (one.read_s + one.apply_s),
			op_repl_sync_wal::kApplyGroupBatches,
			grp.batches / grp.read_s, grp.batches / grp.apply_s, grp.batches / (grp.read_s + grp.apply_s));
		cppcut_assert_equal(one.cursor, grp.cursor);
		cppcut_assert_equal(one.items, grp.items);
		// the follower must keep up with the ~4,400 writes/s a partition takes
		// in a bulk fill, with headroom
		cut_assert_true(grp.batches / (grp.read_s + grp.apply_s) > 8800.0);
	}

	// T9 shape (SC-20): a replica far behind drains a backlog of puts followed
	// by deletes the way the follower does (responses of <= 4 MiB, applied in
	// groups of <= 128 batches / 1 MiB). When the last response has been
	// applied the position has passed every delete, so no tombstone may stay:
	// nothing else will write to an idle replica to move the sweep on.
	void test_follower_drain_leaves_no_tombstone_the_position_passed() {
		storage_rocksdb* src = make_rocksdb(wal_master_dir);
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		storage_set_string(src, "seed", "x");
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		storage_rocksdb* stg = live->open_staging("t9shape", false);
		cut_assert_not_null(stg);
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));

		const string big(50000, 'b');
		for (int i = 0; i < 20; i++) {
			cut_assert_equal_int(0, storage_set_string(src, "base_" + boost::lexical_cast<string>(i), "v"));
		}
		for (int i = 0; i < 300; i++) {
			cut_assert_equal_int(0, storage_set_string(src, "bulk_" + boost::lexical_cast<string>(i), big));
		}
		for (int i = 0; i < 100; i++) {
			cut_assert_equal_int(0, storage_remove_key(src, "bulk_" + boost::lexical_cast<string>(i)));
		}

		uint64_t cursor = l0, applied_total = 0, skipped_total = 0, groups = 0;
		for (int round = 0; round < 1000; round++) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			bool more = false;
			cut_assert_equal_int(0, src->get_updates_since(cursor, updates, 4096, 4 * 1024 * 1024, &more, cursor));
			if (updates.empty()) break;
			vector<pair<uint64_t, rocksdb::WriteBatch> > g;
			size_t bytes = 0;
			for (size_t i = 0; i <= updates.size(); i++) {
				const bool last = (i == updates.size());
				if (!last) {
					g.push_back(updates[i]);
					bytes += updates[i].second.GetDataSize();
				}
				if (!g.empty() && (last || g.size() >= op_repl_sync_wal::kApplyGroupBatches || bytes >= op_repl_sync_wal::kApplyGroupBytes)) {
					uint64_t ap = 0, sk = 0;
					storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
					cut_assert_equal_int(0, stg->apply_wal_batches(epoch, "", g, ap, sk, why));
					applied_total += ap;
					skipped_total += sk;
					groups++;
					g.clear();
					bytes = 0;
				}
			}
			cursor = stg->get_repl_last_lsn();
			// what the follower does once a response has been applied
			stg->collect_tombstones_until_swept();
			if (!more) break;
			cut_assert_operator(cursor, >, updates.front().first - 1);
		}
		cut_notify("T9 shape: %llu group(s), applied %llu skipped %llu, position %llu of %llu, live tombstones %llu, dropped %llu",
			(unsigned long long)groups, (unsigned long long)applied_total, (unsigned long long)skipped_total,
			(unsigned long long)cursor, (unsigned long long)src->get_latest_sequence_number(),
			(unsigned long long)stg->get_repl_tombstones(), (unsigned long long)stg->get_repl_tombstones_dropped());
		cppcut_assert_equal(src->get_latest_sequence_number(), cursor);
		cppcut_assert_equal(static_cast<uint64_t>(0), stg->get_repl_tombstones());
		drop_rocksdb(src, wal_master_dir);
		drop_rocksdb(live, wal_slave_dir);
	}

	// The whole follow loop, as the follower thread runs it, minus the socket:
	// every slice is a fresh request answered by op_repl_sync_wal's server side
	// (a new WAL iterator, CRC, framing) and consumed by run_client_follow
	// (parse, CRC, apply). The source has the production WAL geometry (64 MB
	// write buffers, one WAL file holds tens of MB), which is what makes the
	// per-request seek visible. Uses only calls the base tree has too.
	struct follow_loop_result {
		double seconds;
		uint64_t batches;
		int slices;
		uint64_t cursor;
		uint32_t items;
	};

	follow_loop_result follow_loop(int n, uint64_t max_batches, uint64_t max_bytes, size_t group = 0) {
		follow_loop_result res = {0, 0, 0, 0, 0};
		mkdir(wal_master_dir, 0700);
		storage_rocksdb* src = new storage_rocksdb(wal_master_dir, 32, 4, 16, 64, 3, 86400, 4096);
		src->open();
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		storage_set_string(src, "seed", "x");
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		static int attempt = 0;
		char attempt_name[32];
		snprintf(attempt_name, sizeof(attempt_name), "loop%d", ++attempt);
		storage_rocksdb* stg = live->open_staging(attempt_name, false);
		cut_assert_not_null(stg);
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
		const string inc = stg->get_incarnation();

		const string value(512, 'v');
		for (int i = 0; i < n; i++) {
			char k[32];
			snprintf(k, sizeof(k), "bench-%08d", i);
			cut_assert_equal_int(0, storage_set_string(src, k, value));
		}

		const double t0 = bench_now();
		for (;;) {
			const uint64_t cursor = stg->get_repl_last_lsn();
			char request[BUFSIZ];
			snprintf(request, sizeof(request), " %llu %s %s %llu %llu\r\n", (unsigned long long)cursor,
				mid.c_str(), epoch.c_str(), (unsigned long long)max_batches, (unsigned long long)max_bytes);
			shared_connection sc(new connection_sstream(request));
			serving_sync_wal srv(sc, src);
			cut_assert_equal_int(0, srv._parse_text_server_parameters());
			srv._run_server();
			const string reply = static_cast<connection_sstream*>(sc.get())->get_output();
			shared_connection cc(new connection_sstream(reply));
			op_repl_sync_wal cli(cc, stg);
			if (group > 0) cli.set_apply_group(group, 1 << 30);
			cut_assert_equal_int(0, cli.run_client_follow(cursor, mid, epoch, inc, max_batches, max_bytes));
			res.slices++;
			if (stg->get_repl_last_lsn() == cursor || !cli.get_more_available()) break;
		}
		res.seconds = bench_now() - t0;
		res.batches = stg->get_repl_last_lsn() - l0;
		res.cursor = stg->get_repl_last_lsn();
		res.items = stg->count();
		cppcut_assert_equal(src->count() - 1, res.items);
		cppcut_assert_equal(src->get_latest_sequence_number(), res.cursor);
		drop_rocksdb(src, wal_master_dir);
		drop_rocksdb(live, wal_slave_dir);
		return res;
	}

	void test_follow_loop_throughput_measurement() {
		const int n = getenv("FLARE_BENCH_N") ? atoi(getenv("FLARE_BENCH_N")) : 100000;
		const uint64_t b0 = getenv("FLARE_BENCH_BATCHES") ? atoll(getenv("FLARE_BENCH_BATCHES")) : 4096;
		const uint64_t by0 = getenv("FLARE_BENCH_BYTES") ? atoll(getenv("FLARE_BENCH_BYTES")) : 4 * 1024 * 1024;
		const size_t group = getenv("FLARE_BENCH_GROUP") ? atoll(getenv("FLARE_BENCH_GROUP")) : 0;
		// the slice the follower asked for before (256 batches), then the default now
		const follow_loop_result old_slice = follow_loop(n, 256, by0, group);
		const follow_loop_result r = follow_loop(n, b0, by0, group);
		cut_notify("follow loop bench: %d writes, %zu batches per apply, slices of <=256 batches: %d slices %.2fs %.0f positions/s (%.1f ms/slice); slices of <=%llu batches / %llu bytes: %d slices %.2fs %.0f positions/s (%.1f ms/slice)",
			n, group ? group : op_repl_sync_wal::kApplyGroupBatches,
			old_slice.slices, old_slice.seconds, old_slice.batches / old_slice.seconds, 1000 * old_slice.seconds / old_slice.slices,
			(unsigned long long)b0, (unsigned long long)by0, r.slices, r.seconds, r.batches / r.seconds, 1000 * r.seconds / r.slices);
		cppcut_assert_equal(old_slice.cursor, r.cursor);
		cppcut_assert_equal(old_slice.items, r.items);
		// well above the ~4,400 writes/s a partition takes in a bulk fill (the
		// production rate before the change was ~3,200/s; the same loop on the
		// base tree measured 2,900-3,100/s)
		cut_assert_true(r.batches / r.seconds > 8800.0);
	}

	// What a response that goes wrong part-way leaves behind, now that the
	// follower applies its batches in groups. A fixture: a source with `n`
	// single-key writes, a staged copy following it, and the served reply.
	struct group_fixture {
		storage_rocksdb* src;
		storage_rocksdb* live;
		storage_rocksdb* stg;
		string epoch, mid, inc, reply;
		uint64_t l0;
		vector<size_t> lsn_pos;		// offset of every "LSN " line in reply
	};

	void group_fixture_open(group_fixture& f, int n) {
		f.src = make_rocksdb(wal_master_dir);
		f.live = make_rocksdb(wal_slave_dir);
		storage_set_string(f.src, "seed", "x");
		f.l0 = f.src->get_latest_sequence_number();
		f.epoch = f.src->get_source_epoch();
		f.mid = f.src->get_master_id();
		static int attempt = 0;
		char attempt_name[32];
		snprintf(attempt_name, sizeof(attempt_name), "grp%d", ++attempt);
		f.stg = f.live->open_staging(attempt_name, false);
		cut_assert_not_null(f.stg);
		cut_assert_equal_int(0, f.stg->adopt_history(f.mid, f.epoch, f.l0));
		f.inc = f.stg->get_incarnation();
		for (int i = 0; i < n; i++) {
			cut_assert_equal_int(0, storage_set_string(f.src, "g" + boost::lexical_cast<string>(i), "v" + boost::lexical_cast<string>(i)));
		}
		char request[BUFSIZ];
		snprintf(request, sizeof(request), " %llu %s %s 0 0\r\n", (unsigned long long)f.l0, f.mid.c_str(), f.epoch.c_str());
		shared_connection sc(new connection_sstream(request));
		serving_sync_wal srv(sc, f.src);
		cut_assert_equal_int(0, srv._parse_text_server_parameters());
		srv._run_server();
		f.reply = static_cast<connection_sstream*>(sc.get())->get_output();
		size_t pos = 0;
		while ((pos = f.reply.find("LSN ", pos)) != string::npos) {
			if (pos == 0 || f.reply[pos - 1] == '\n') f.lsn_pos.push_back(pos);
			pos += 4;
		}
		cut_assert_equal_int(n, static_cast<int>(f.lsn_pos.size()));
	}

	int group_fixture_follow(group_fixture& f, const string& reply, op_repl_sync_wal::client_result& result) {
		shared_connection cc(new connection_sstream(reply));
		op_repl_sync_wal cli(cc, f.stg);
		const int rc = cli.run_client_follow(f.l0, f.mid, f.epoch, f.inc, 0, 0);
		result = cli.get_client_result();
		return rc;
	}

	void group_fixture_close(group_fixture& f) {
		drop_rocksdb(f.src, wal_master_dir);
		drop_rocksdb(f.live, wal_slave_dir);
	}

	// The reply is intact: every batch lands, the position is the source's,
	// nothing is skipped, and it holds across more than one apply group.
	void test_follow_response_applies_in_groups_and_every_key_lands() {
		group_fixture f;
		const int n = static_cast<int>(op_repl_sync_wal::kApplyGroupBatches) * 2 + 5;
		group_fixture_open(f, n);
		op_repl_sync_wal::client_result result;
		cut_assert_equal_int(0, group_fixture_follow(f, f.reply, result));
		cppcut_assert_equal(static_cast<int>(op_repl_sync_wal::client_success), static_cast<int>(result));
		cppcut_assert_equal(f.src->get_latest_sequence_number(), f.stg->get_repl_last_lsn());
		for (int i = 0; i < n; i++) {
			string v;
			cut_assert_equal_int(0, storage_get_string(f.stg, "g" + boost::lexical_cast<string>(i), v));
			cut_assert_equal_string(("v" + boost::lexical_cast<string>(i)).c_str(), v.c_str());
		}
		group_fixture_close(f);
	}

	// A batch whose CRC does not match is never applied, and what was verified
	// before it IS applied (the connection did not lose that progress): the
	// position stops exactly before the bad batch, and a re-request from
	// there completes the copy.
	void test_follow_response_crc_mismatch_keeps_the_verified_batches_only() {
		group_fixture f;
		const int n = 10;
		group_fixture_open(f, n);
		string bad = f.reply;
		const size_t bad_idx = 6;			// the 7th batch
		const size_t batch_line = bad.find("BATCH ", f.lsn_pos[bad_idx]);
		const size_t data = bad.find("\r\n", batch_line) + 2;
		bad[data + 13] ^= 0x55;				// inside the payload, past the 12-byte header
		op_repl_sync_wal::client_result result;
		cut_assert_equal_int(-1, group_fixture_follow(f, bad, result));
		cppcut_assert_equal(static_cast<int>(op_repl_sync_wal::client_protocol_error), static_cast<int>(result));
		cppcut_assert_equal(f.l0 + bad_idx, f.stg->get_repl_last_lsn());
		string v;
		cut_assert_equal_int(0, storage_get_string(f.stg, "g5", v));
		cut_assert_equal_int(-1, storage_get_string(f.stg, "g6", v));
		// nothing lost: the intact reply completes it (batches at or below the
		// position are re-delivered by design and not applied twice)
		f.l0 = f.stg->get_repl_last_lsn();
		op_repl_sync_wal::client_result again;
		shared_connection cc(new connection_sstream(f.reply));
		op_repl_sync_wal cli(cc, f.stg);
		cut_assert_equal_int(0, cli.run_client_follow(f.l0, f.mid, f.epoch, f.inc, 0, 0));
		cppcut_assert_equal(f.src->get_latest_sequence_number(), f.stg->get_repl_last_lsn());
		cut_assert_equal_int(0, storage_get_string(f.stg, "g9", v));
		(void)again;
		group_fixture_close(f);
	}

	// A hole in the stream is history loss: the response is refused as
	// lsn_purged (the follower rebuilds), the position does not move over the
	// hole, and nothing past it is applied.
	void test_follow_response_with_a_hole_is_refused_and_does_not_pass_it() {
		group_fixture f;
		group_fixture_open(f, 10);
		// drop the 4th batch (LSN .. BATCH .. data .. \r\n) from the reply
		string holed = f.reply.substr(0, f.lsn_pos[3]) + f.reply.substr(f.lsn_pos[4]);
		op_repl_sync_wal::client_result result;
		cut_assert_equal_int(-1, group_fixture_follow(f, holed, result));
		cppcut_assert_equal(static_cast<int>(op_repl_sync_wal::client_lsn_purged), static_cast<int>(result));
		cut_assert_true(f.stg->get_repl_last_lsn() <= f.l0 + 3);
		string v;
		cut_assert_equal_int(-1, storage_get_string(f.stg, "g4", v));
		cut_assert_equal_int(-1, storage_get_string(f.stg, "g9", v));
		group_fixture_close(f);
	}

	// All or nothing inside one apply call: a refusal of a later batch of the
	// group (here a hole) leaves the copy and its position untouched.
	void test_apply_wal_batches_refusal_writes_nothing() {
		group_fixture f;
		group_fixture_open(f, 6);
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		cut_assert_equal_int(0, f.src->get_updates_since(f.l0, updates, 0, 0, NULL, f.l0));
		cut_assert_equal_int(6, static_cast<int>(updates.size()));
		updates.erase(updates.begin() + 3);
		uint64_t ap = 0, sk = 0;
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		cut_assert_equal_int(-1, f.stg->apply_wal_batches(f.epoch, f.inc, updates, ap, sk, why));
		cppcut_assert_equal(static_cast<int>(storage_rocksdb::apply_refused_gap), static_cast<int>(why));
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		string v;
		cut_assert_equal_int(-1, storage_get_string(f.stg, "g0", v));
		cppcut_assert_equal(static_cast<uint32_t>(0), f.stg->count());
		group_fixture_close(f);
	}

	// Same data, same safety checks, nothing skipped: a grouped apply of a
	// history with overwrites and deletes ends with the copy a per-batch apply
	// gives (items, every key, position).
	void test_follow_group_apply_equals_per_batch_apply() {
		const follow_bench_result one = follow_bench(3000, 256, 1, true);
		const follow_bench_result grp = follow_bench(3000, 256, 64, true);
		const follow_bench_result all = follow_bench(3000, 4096, 100000, true);
		cppcut_assert_equal(one.cursor, grp.cursor);
		cppcut_assert_equal(one.items, grp.items);
		cppcut_assert_equal(one.cursor, all.cursor);
		cppcut_assert_equal(one.items, all.items);
	}
	// }}}


	// {{{ the 100 ms window: the lock interference (step 0) and the flared operations
	// (docs/design-handover-window-100ms.md, S4-2). What the review asked to be
	// confirmed in code and pinned: the follower applies under _repl_apply_lock
	// (exclusive) and then the whole-DB lock (shared); every history operation
	// holds the whole-DB lock EXCLUSIVELY. So a seal that waited for the follower
	// inside its section would stall it; the seal waits outside, re-checks,
	// pauses and persists inside, in one section, and nothing here can deadlock
	// with the follower, the forward path or the (cluster-level) write section.
	namespace {
		const char win_dir[] = "tmp_rocksdb_window";
		const char win_scratch_dir[] = "tmp_rocksdb_window_scratch";

		struct win_fixture {
			storage_rocksdb* s;
			storage_rocksdb* scratch;
			string e0, inc, mid;
			uint64_t gen;
			win_fixture(): s(NULL), scratch(NULL), gen(0) {}
		};

		uint64_t win_now_us() {
			struct timespec ts;
			clock_gettime(CLOCK_MONOTONIC, &ts);
			return static_cast<uint64_t>(ts.tv_sec) * 1000000 + ts.tv_nsec / 1000;
		}

		void win_open(win_fixture& f, uint64_t cursor, uint64_t gen) {
			f.s = make_rocksdb(win_dir);
			f.scratch = make_rocksdb(win_scratch_dir);
			f.e0 = f.s->get_source_epoch();
			f.inc = f.s->get_incarnation();
			f.mid = f.s->get_master_id();
			cut_assert_equal_int(0, f.s->set_repl_last_lsn(cursor));
			f.gen = gen;
			if (gen != 0) {
				storage_rocksdb::fence_snapshot snap;
				string res;
				cut_assert_equal_int(0, f.s->history_fence_install(gen, snap, res));
			}
		}

		void win_close(win_fixture& f) {
			storage_rocksdb::_test_hook_seal_after_wait = NULL;
			storage_rocksdb::_test_hook_seal_in_lock = NULL;
			drop_rocksdb(f.scratch, win_scratch_dir);
			drop_rocksdb(f.s, win_dir);
		}

		// the WAL group the follower would apply: one change at sequence `seq`
		int win_apply(win_fixture& f, uint64_t seq, storage_rocksdb::apply_outcome& why) {
			char key[64];
			snprintf(key, sizeof(key), "w%llu", (unsigned long long)seq);
			rocksdb::WriteBatch b;
			b.Put(rocksdb::Slice(key), rocksdb::Slice(serialized_entry(f.scratch, key, "v")));
			uint64_t ap = 0, sk = 0;
			return f.s->apply_wal_batch(f.e0, f.inc, seq, b, ap, sk, why);
		}

		storage_rocksdb::open_args win_replica_open(const win_fixture& f, const char* hid, uint64_t gen) {
			storage_rocksdb::open_args o;
			o.hid = hid;
			o.gen = gen;
			o.role = "replica";
			o.partition = 0;
			o.successor = "succ:12121";
			o.from_epoch = f.e0;
			o.to_epoch = "99:window";
			o.deadline_ms = wal_pin::now_ms() + 60000;
			o.left_master_id = f.mid;
			o.left_incarnation = "old-incarnation";
			o.expected_incarnation = f.inc;
			return o;
		}

		storage_rocksdb::open_args win_successor_open(const win_fixture& f, const char* hid, uint64_t gen) {
			storage_rocksdb::open_args o = win_replica_open(f, hid, gen);
			o.role = "successor";
			o.from_epoch.clear();
			o.to_epoch.clear();
			o.expected_incarnation.clear();
			o.leader_epoch = 7;
			return o;
		}

		storage_rocksdb::seal_args win_replica_seal(const win_fixture& f, const char* hid, uint64_t gen, uint64_t L, uint64_t wait_ms) {
			storage_rocksdb::seal_args a;
			a.hid = hid;
			a.gen = gen;
			a.last_lsn = L;
			a.left_master_id = f.mid;
			a.left_incarnation = "old-incarnation";
			a.wait_ms = wait_ms;
			a.commit_deadline_ms = wal_pin::now_ms() + 60000;
			a.has_seq = true;
			a.seq = 500;
			a.master_id = "new-master-id";
			return a;
		}

		struct win_seal_run {
			storage_rocksdb* s;
			storage_rocksdb::seal_args a;
			storage_rocksdb::pending_history out;
			string res;
			int rc;
			volatile bool done;
			uint64_t took_us;
		};
		void* win_run_seal(void* p) {
			win_seal_run* r = static_cast<win_seal_run*>(p);
			const uint64_t t0 = win_now_us();
			r->rc = r->s->history_seal(r->a, r->out, r->res);
			r->took_us = win_now_us() - t0;
			r->done = true;
			return NULL;
		}

		volatile int win_hook_in_lock = 0;
		void win_hook_hold_lock(storage_rocksdb*) {
			win_hook_in_lock = 1;
			usleep(400000);
		}
		volatile int win_hook_calls = 0;
		volatile int win_hook_moved = 0;
		void win_hook_move_cursor_once(storage_rocksdb* s) {
			if (win_hook_calls++ == 0) {
				// the follower re-connected / a rebuild moved the cursor between the wait and the lock
				s->set_repl_last_lsn(19);
				win_hook_moved = 1;
			}
		}
	}

	// STEP 0 (the premise): a section that holds the whole-DB lock exclusively
	// stalls the follower for as long as it is held — the follower's apply needs
	// that lock shared. And the re-check + pause + seal is ONE section: the apply
	// that was waiting is refused afterwards (paused), never applied in between.
	void test_window_exclusive_section_stalls_the_follower_and_seal_is_atomic() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-lock", 5), out, res));
		cut_assert_equal_string("opened", res.c_str());
		win_hook_in_lock = 0;
		storage_rocksdb::_test_hook_seal_in_lock = win_hook_hold_lock;
		win_seal_run r;
		r.s = f.s;
		r.a = win_replica_seal(f, "w-lock", 5, 20, 5000);
		r.rc = -2;
		r.done = false;
		r.took_us = 0;
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, win_run_seal, &r));
		for (int i = 0; i < 500 && !win_hook_in_lock; i++) {
			usleep(2000);
		}
		cut_assert_true(win_hook_in_lock != 0);
		// the follower's next group arrives while the seal is inside its section
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		const uint64_t t0 = win_now_us();
		const int arc = win_apply(f, 21, why);
		const uint64_t waited = win_now_us() - t0;
		pthread_join(t, NULL);
		cut_assert_equal_int(0, r.rc);
		cut_assert_equal_string("sealed", r.res.c_str());
		// it waited for the section (the hook holds it 400 ms) ...
		cut_assert_true(waited > 250000);
		// ... and was then refused by the hold the seal set in the SAME section:
		// not applied before the seal, not applied after it
		cut_assert_equal_int(-1, arc);
		cppcut_assert_equal(static_cast<int>(storage_rocksdb::apply_refused_paused), static_cast<int>(why));
		cppcut_assert_equal(static_cast<uint64_t>(20), f.s->get_repl_last_lsn());
		storage_rocksdb::pending_history p;
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("sealed", p.phase.c_str());
		cut_assert_true(f.s->follow_paused());
		win_close(f);
	}

	// STEP 0 (the design's assumption): while a seal WAITS for the cursor it holds
	// no lock, so the follower keeps advancing, the other admin operations are not
	// held up, and the seal completes right after the cursor reaches L.
	void test_window_seal_waits_outside_the_lock_and_the_follower_keeps_advancing() {
		win_fixture f;
		win_open(f, 9, 5);
		string res;
		storage_rocksdb::pending_history out;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-wait", 5), out, res));
		win_seal_run r;
		r.s = f.s;
		r.a = win_replica_seal(f, "w-wait", 5, 20, 20000);
		r.rc = -2;
		r.done = false;
		r.took_us = 0;
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, win_run_seal, &r));
		uint64_t worst_apply_us = 0, worst_admin_us = 0;
		for (uint64_t seq = 10; seq <= 20; seq++) {
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			const uint64_t a0 = win_now_us();
			const int arc = win_apply(f, seq, why);
			worst_apply_us = std::max(worst_apply_us, win_now_us() - a0);
			cut_assert_equal_int(0, arc);
			if (seq < 20) {
				// other admin operations are served while the seal waits
				const uint64_t b0 = win_now_us();
				storage_rocksdb::fence_snapshot snap;
				cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
				storage_rocksdb::pending_history p;
				cut_assert_true(f.s->get_pending_history(p));
				cut_assert_equal_string("open", p.phase.c_str());
				string dres;
				cut_assert_equal_int(-1, f.s->history_discard_g("another-hid", 5, "probe", dres));
				worst_admin_us = std::max(worst_admin_us, win_now_us() - b0);
				cut_assert_false(r.done);
				usleep(15000);
			}
		}
		for (int i = 0; i < 1000 && !r.done; i++) {
			usleep(2000);
		}
		cut_assert_true(r.done);
		pthread_join(t, NULL);
		cut_assert_equal_int(0, r.rc);
		cut_assert_equal_string("sealed", r.res.c_str());
		// no apply and no admin call waited for the seal's wait (generous bounds:
		// they would be the whole deadline if the wait held the lock)
		cut_assert_true(worst_apply_us < 1000000);
		cut_assert_true(worst_admin_us < 1000000);
		// the seal woke on the cursor, it did not sleep a poll interval
		cut_assert_true(r.took_us < 1500000);
		cppcut_assert_equal(static_cast<uint64_t>(20), f.s->get_repl_last_lsn());
		cut_assert_equal_int(500, static_cast<int>(r.out.seq));
		cut_assert_equal_string("new-master-id", r.out.master_id.c_str());
		win_close(f);
	}

	// A re-check that fails (the cursor moved between the wait and the lock: a
	// re-connect, a rebuild) leaves the lock, changes nothing and waits again
	// within the deadline; a seal that never reaches L ends as tail_behind with the
	// open record untouched and the follower not held.
	void test_window_seal_recheck_failure_retries_and_the_deadline_is_tail_behind() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-retry", 5), out, res));
		win_hook_calls = 0;
		win_hook_moved = 0;
		storage_rocksdb::_test_hook_seal_after_wait = win_hook_move_cursor_once;
		win_seal_run r;
		r.s = f.s;
		r.a = win_replica_seal(f, "w-retry", 5, 20, 20000);
		r.rc = -2;
		r.done = false;
		r.took_us = 0;
		pthread_t t;
		cut_assert_equal_int(0, pthread_create(&t, NULL, win_run_seal, &r));
		for (int i = 0; i < 500 && !win_hook_moved; i++) {
			usleep(2000);
		}
		cut_assert_true(win_hook_moved != 0);
		// (c) the failed re-check changed nothing: the record is still open, the follower is free
		usleep(30000);
		cut_assert_false(r.done);
		storage_rocksdb::pending_history p;
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("open", p.phase.c_str());
		cut_assert_false(f.s->follow_paused());
		// the follower catches up again
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		cut_assert_equal_int(0, win_apply(f, 20, why));
		for (int i = 0; i < 1000 && !r.done; i++) {
			usleep(2000);
		}
		cut_assert_true(r.done);
		pthread_join(t, NULL);
		cut_assert_equal_int(0, r.rc);
		cut_assert_equal_string("sealed", r.res.c_str());
		cut_assert_true(win_hook_calls >= 2);
		cut_assert_true(f.s->follow_paused());
		win_close(f);

		// the deadline
		win_fixture g;
		win_open(g, 10, 5);
		cut_assert_equal_int(0, g.s->history_open(win_replica_open(g, "w-late", 5), out, res));
		win_seal_run late;
		late.s = g.s;
		late.a = win_replica_seal(g, "w-late", 5, 20, 120);
		late.rc = -2;
		late.done = false;
		late.took_us = 0;
		win_run_seal(&late);
		cut_assert_equal_int(-1, late.rc);
		cut_assert_equal_string("refused:tail_behind", late.res.c_str());
		cut_assert_true(late.took_us >= 100000);
		cut_assert_true(late.took_us < 3000000);
		cut_assert_true(g.s->get_pending_history(p));
		cut_assert_equal_string("open", p.phase.c_str());
		cut_assert_false(g.s->follow_paused());
		// and a cursor already past L is not waited for
		cut_assert_equal_int(0, g.s->set_repl_last_lsn(25));
		cut_assert_equal_int(-1, g.s->history_seal(late.a, out, res));
		cut_assert_equal_string("refused:cursor_ahead", res.c_str());
		win_close(g);
	}

	namespace {
		struct win_stress {
			win_fixture* f;
			volatile bool stop;
			volatile int follower_done, forward_done, ops_done;
			volatile int follower_applied, forwards_applied, op_cycles;
			volatile int follower_failures;
		};
		void* win_stress_follower(void* p) {
			win_stress* x = static_cast<win_stress*>(p);
			uint64_t seq = x->f->s->get_repl_last_lsn() + 1;
			while (!x->stop) {
				// an empty group still takes the apply lock and the whole-DB lock
				// exactly as a real one does (the cursor-only path)
				storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
				rocksdb::WriteBatch empty;
				uint64_t ap = 0, sk = 0;
				const int rc = x->f->s->apply_wal_batch(x->f->e0, x->f->inc, seq, empty, ap, sk, why);
				if (rc == 0) {
					x->follower_applied++;
				} else if (why != storage_rocksdb::apply_refused_paused) {
					x->follower_failures++;
				}
				usleep(200);
			}
			x->follower_done = 1;
			return NULL;
		}
		void* win_stress_forward(void* p) {
			win_stress* x = static_cast<win_stress*>(p);
			int i = 0;
			while (!x->stop) {
				char key[64];
				snprintf(key, sizeof(key), "fw%d", i);
				storage::entry e = val_entry(key, "v", 1);
				x->f->s->apply_forwarded_change(x->f->e0, x->f->inc, 900000 + i, e, false);
				x->forwards_applied++;
				i++;
				usleep(100);
			}
			x->forward_done = 1;
			return NULL;
		}
		void* win_stress_ops(void* p) {
			win_stress* x = static_cast<win_stress*>(p);
			int i = 0;
			while (!x->stop) {
				char hid[32];
				snprintf(hid, sizeof(hid), "w-stress-%d", i);
				storage_rocksdb::open_args o = win_replica_open(*x->f, hid, x->f->gen);
				storage_rocksdb::pending_history out;
				string res;
				x->f->s->history_open(o, out, res);
				storage_rocksdb::fence_snapshot snap;
				x->f->s->history_fence_snapshot(snap);
				// a seal that cannot be satisfied: waits outside the lock, then gives up
				storage_rocksdb::seal_args a = win_replica_seal(*x->f, hid, x->f->gen, 1, 5);
				x->f->s->history_seal(a, out, res);
				x->f->s->history_discard_g(hid, x->f->gen, "stress", res);
				x->op_cycles++;
				i++;
			}
			x->ops_done = 1;
			return NULL;
		}
	}

	// No deadlock between the follower, the forward path and the window's
	// operations (open, seal, discard, snapshot, install) running together; the
	// cluster's write section is never taken under the whole-DB lock, and
	// nothing here takes _repl_apply_lock under it (lock order unchanged).
	void test_window_operations_do_not_deadlock_with_the_follower_and_the_forward_path() {
		win_fixture f;
		win_open(f, 100, 5);
		win_stress st;
		st.f = &f;
		st.stop = false;
		st.follower_done = st.forward_done = st.ops_done = 0;
		st.follower_applied = st.forwards_applied = st.op_cycles = 0;
		st.follower_failures = 0;
		pthread_t tf, tw, to;
		cut_assert_equal_int(0, pthread_create(&tf, NULL, win_stress_follower, &st));
		cut_assert_equal_int(0, pthread_create(&tw, NULL, win_stress_forward, &st));
		cut_assert_equal_int(0, pthread_create(&to, NULL, win_stress_ops, &st));
		usleep(1500000);
		st.stop = true;
		for (int i = 0; i < 1500 && !(st.follower_done && st.forward_done && st.ops_done); i++) {
			usleep(10000);
		}
		cut_assert_true(st.follower_done && st.forward_done && st.ops_done);
		pthread_join(tf, NULL);
		pthread_join(tw, NULL);
		pthread_join(to, NULL);
		// all three made progress (none starved by the others)
		cut_assert_true(st.follower_applied > 10);
		cut_assert_true(st.forwards_applied > 10);
		cut_assert_true(st.op_cycles > 5);
		cut_assert_equal_int(0, st.follower_failures);
		win_close(f);
	}

	// install: durable, monotonic, idempotent; a stale leader is refused and never
	// retried; the generation survives a restart AND a copy-independent reopen.
	void test_window_fence_install_is_monotonic_and_survives_restart() {
		win_fixture f;
		win_open(f, 5, 0);
		storage_rocksdb::fence_snapshot snap;
		string res;
		cppcut_assert_equal(static_cast<uint64_t>(0), f.s->get_fence_gen());
		cut_assert_equal_int(-1, f.s->history_fence_install(0, snap, res));
		cut_assert_equal_int(0, f.s->history_fence_install(7, snap, res));
		cut_assert_equal_string("installed", res.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(7), snap.stored_gen);
		cut_assert_equal_string("none", snap.phase.c_str());
		cut_assert_equal_int(0, f.s->history_fence_install(7, snap, res));
		cut_assert_equal_string("already", res.c_str());
		cut_assert_equal_int(-1, f.s->history_fence_install(6, snap, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(7), f.s->get_fence_gen());
		cut_assert_equal_int(0, f.s->history_fence_install(9, snap, res));
		cut_assert_equal_string("installed", res.c_str());
		// restart: the generation is read back (a file outside the DB)
		drop_rocksdb(f.scratch, win_scratch_dir);
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cppcut_assert_equal(static_cast<uint64_t>(9), f.s->get_fence_gen());
		cut_assert_equal_int(-1, f.s->history_fence_install(8, snap, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		drop_rocksdb(f.s, win_dir);
	}

	// Every state-changing operation checks `op.g == stored_gen` in its own
	// exclusive section: older = stale_leader, newer = not_installed, and the
	// state does not change. The newer leader then takes over the record.
	void test_window_stale_generation_is_refused_by_every_operation() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out, now_p;
		// not installed yet
		cut_assert_equal_int(-1, f.s->history_open(win_replica_open(f, "w-a", 6), out, res));
		cut_assert_equal_string("refused:not_installed", res.c_str());
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-a", 5), out, res));
		cut_assert_equal_string("opened", res.c_str());
		// leader B (gen 6) installs: A (gen 5) is now stale for everything
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_fence_install(6, snap, res));
		cut_assert_equal_string("open", snap.phase.c_str());
		cut_assert_equal_string("w-a", snap.hid.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(5), snap.record_gen);
		cut_assert_equal_int(-1, f.s->history_open(win_replica_open(f, "w-a2", 5), out, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		storage_rocksdb::seal_args sa = win_replica_seal(f, "w-a", 5, 20, 50);
		cut_assert_equal_int(-1, f.s->history_seal(sa, out, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(-1, f.s->history_arm_g("w-a", 5, 77, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(-1, f.s->history_discard_g("w-a", 5, "late", res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_true(f.s->get_pending_history(now_p));
		cut_assert_equal_string("open", now_p.phase.c_str());
		cut_assert_false(f.s->follow_paused());
		cut_assert_equal_string("stale_leader", f.s->history_map_gate(5, "w-a", true).c_str());
		cut_assert_equal_string("stale_leader", f.s->history_map_gate(5, "", false).c_str());
		// B seals A's open record (it is the same handover) and later discards it
		sa = win_replica_seal(f, "w-a", 6, 20, 2000);
		cut_assert_equal_int(0, f.s->history_seal(sa, out, res));
		cut_assert_equal_string("sealed", res.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(6), out.gen);
		cut_assert_equal_int(-1, f.s->history_arm_g("w-a", 5, 77, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(0, f.s->history_arm_g("w-a", 6, 77, res));
		cut_assert_equal_string("armed", res.c_str());
		cut_assert_equal_int(-1, f.s->history_discard_g("w-a", 5, "late", res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(0, f.s->history_discard_g("w-a", 6, "rollback", res));
		cut_assert_equal_string("discarded", res.c_str());
		cut_assert_false(f.s->get_pending_history(now_p));
		cut_assert_false(f.s->follow_paused());
		// the discard is remembered: a V2 for that hid is refused by the gate
		cut_assert_equal_string("no_sealed_record", f.s->history_map_gate(6, "w-a", true).c_str());
		cut_assert_equal_string("", f.s->history_map_gate(6, "w-a", false).c_str());
		cut_assert_equal_string("not_installed", f.s->history_map_gate(7, "w-a", true).c_str());
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("w-a", snap.done_hid.c_str());
		cut_assert_equal_string("discarded", snap.done_state.c_str());
		win_close(f);
	}

	// S-F4 (E2E 48928106816): a superseded attempt (generation 1) left an open
	// record under a hid the ledger never recorded (a2). The takeover under
	// generation 12 asks to discard the stored entry's hid (a1): the node holds
	// another hid's record, opened under a LOWER generation, still open. That
	// record is cleared at once (the leader that opened it is fenced and
	// promised nothing on it) instead of refusing other_handover until its TTL.
	// A sealed record of a lower generation, a record of the leader's own
	// generation and a legacy record are not cleared.
	void test_window_discard_clears_an_open_record_of_a_lower_generation() {
		win_fixture f;
		win_open(f, 20, 1);
		string res;
		storage_rocksdb::pending_history out, now_p;
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_open(win_successor_open(f, "p0-a2", 1), out, res));
		cut_assert_equal_string("opened", res.c_str());
		cut_assert_equal_int(0, f.s->history_fence_install(12, snap, res));
		cut_assert_equal_string("installed", res.c_str());
		// the superseded leader is stale; the takeover's discard of a1 clears a2
		cut_assert_equal_int(-1, f.s->history_discard_g("p0-a2", 1, "late", res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(0, f.s->history_discard_g("p0-a1", 12, "takeover", res));
		cut_assert_equal_string("discarded", res.c_str());
		cut_assert_false(f.s->get_pending_history(now_p));
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("p0-a2", snap.done_hid.c_str());
		cut_assert_equal_string("discarded", snap.done_state.c_str());
		// nothing held: a second discard is "already"
		cut_assert_equal_int(0, f.s->history_discard_g("p0-a1", 12, "takeover", res));
		cut_assert_equal_string("already", res.c_str());
		// the fresh window of the takeover opens on the cleared node
		cut_assert_equal_int(0, f.s->history_open(win_successor_open(f, "p0-a3", 12), out, res));
		cut_assert_equal_string("opened", res.c_str());
		// a record of the leader's own generation is another handover's
		cut_assert_equal_int(-1, f.s->history_discard_g("p0-a1", 12, "takeover", res));
		cut_assert_equal_string("refused:other_handover", res.c_str());
		cut_assert_true(f.s->get_pending_history(now_p));
		cut_assert_equal_string("p0-a3", now_p.hid.c_str());
		win_close(f);
	}

	// the sealed rule: a sealed record keeps its protection whatever its
	// generation (design: a sealed successor holds every acknowledged write and
	// the takeover goes on with it); only the hid it holds may discard it
	void test_window_discard_keeps_a_sealed_record_of_a_lower_generation() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out, now_p;
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-s", 5), out, res));
		cut_assert_equal_int(0, f.s->history_seal(win_replica_seal(f, "w-s", 5, 20, 2000), out, res));
		cut_assert_equal_string("sealed", res.c_str());
		cut_assert_equal_int(0, f.s->history_fence_install(6, snap, res));
		cut_assert_equal_int(-1, f.s->history_discard_g("w-other", 6, "takeover", res));
		cut_assert_equal_string("refused:other_handover", res.c_str());
		cut_assert_true(f.s->get_pending_history(now_p));
		cut_assert_equal_string("w-s", now_p.hid.c_str());
		cut_assert_equal_string("sealed", now_p.phase.c_str());
		win_close(f);
	}

	// A pod recreated on an empty volume holds generation 0 until it is made a
	// participant (the operator installs the ledger's generation when the node
	// registers). Before that it takes no operation of any leader (all
	// not_installed), and a map that would make it master is refused; after the
	// install it is at the current generation and an older leader is stale on
	// every operation (docs: S-F1, the recreated master pod).
	void test_window_pod_without_generation_takes_no_leader_operation_until_installed() {
		win_fixture f;
		win_open(f, 20, 0);
		string res;
		storage_rocksdb::pending_history out;
		storage_rocksdb::fence_snapshot snap;
		cppcut_assert_equal(static_cast<uint64_t>(0), f.s->get_fence_gen());
		// an old leader (generation 5) and the current one (7): neither is accepted
		for (uint64_t g = 5; g <= 7; g += 2) {
			cut_assert_equal_int(-1, f.s->history_open(win_replica_open(f, "w-new", g), out, res));
			cut_assert_equal_string("refused:not_installed", res.c_str());
			storage_rocksdb::seal_args sa = win_replica_seal(f, "w-new", g, 20, 50);
			cut_assert_equal_int(-1, f.s->history_seal(sa, out, res));
			cut_assert_equal_string("refused:not_installed", res.c_str());
			cut_assert_equal_int(-1, f.s->history_arm_g("w-new", g, 77, res));
			cut_assert_equal_string("refused:not_installed", res.c_str());
			cut_assert_equal_int(-1, f.s->history_discard_g("w-new", g, "late", res));
			cut_assert_equal_string("refused:not_installed", res.c_str());
			// a node map that makes this node the master is not taken under a generation it does not hold
			cut_assert_equal_string("not_installed", f.s->history_map_gate(g, "w-new", true).c_str());
		}
		storage_rocksdb::pending_history now_p;
		cut_assert_false(f.s->get_pending_history(now_p));
		// the register-time install brings it to the current generation
		cut_assert_equal_int(0, f.s->history_fence_install(7, snap, res));
		cut_assert_equal_string("installed", res.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(7), f.s->get_fence_gen());
		// the old leader is now stale on everything, the map included
		cut_assert_equal_int(-1, f.s->history_open(win_replica_open(f, "w-old", 5), out, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(-1, f.s->history_arm_g("w-old", 5, 77, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(-1, f.s->history_discard_g("w-old", 5, "late", res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_int(-1, f.s->history_fence_install(5, snap, res));
		cut_assert_equal_string("refused:stale_leader", res.c_str());
		cut_assert_equal_string("stale_leader", f.s->history_map_gate(5, "w-old", true).c_str());
		cut_assert_equal_string("stale_leader", f.s->history_map_gate(5, "", false).c_str());
		cut_assert_false(f.s->get_pending_history(now_p));
		win_close(f);
	}

	// open: idempotent for the same request, refused for another while one is
	// pending, mints E' on the successor, checks the epoch / incarnation / pod uid
	// of a replica; an open record can be neither armed nor committed.
	void test_window_open_states_cannot_be_armed_or_committed() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out, again;
		storage_rocksdb::open_args o = win_successor_open(f, "w-open", 5);
		cut_assert_equal_int(0, f.s->history_open(o, out, res));
		cut_assert_equal_string("opened", res.c_str());
		cut_assert_equal_string("open", out.phase.c_str());
		cut_assert_equal_string(f.e0.c_str(), out.from_epoch.c_str());
		cut_assert_true(out.to_epoch != f.e0 && !out.to_epoch.empty());
		cppcut_assert_equal(static_cast<uint64_t>(0), out.seq);
		cut_assert_true(out.master_id.empty());
		cut_assert_equal_int(0, f.s->history_open(o, again, res));
		cut_assert_equal_string("already", res.c_str());
		cut_assert_equal_string(out.to_epoch.c_str(), again.to_epoch.c_str());
		cut_assert_equal_int(-1, f.s->history_open(win_successor_open(f, "w-other", 5), again, res));
		cut_assert_equal_string("refused:another_pending", res.c_str());
		storage_rocksdb::open_args diff = o;
		diff.deadline_ms += 1;
		cut_assert_equal_int(-1, f.s->history_open(diff, again, res));
		cut_assert_equal_string("refused:different_tuple", res.c_str());
		// not armable, not committable, a map does not discard it
		cut_assert_equal_int(-1, f.s->history_arm("w-open", 41, res));
		cut_assert_equal_string("refused:not_sealed", res.c_str());
		cut_assert_equal_int(-1, f.s->history_arm_g("w-open", 5, 41, res));
		cut_assert_equal_string("refused:not_sealed", res.c_str());
		cut_assert_equal_int(-1, f.s->history_commit("w-open", res));
		cut_assert_equal_string("refused:not_sealed", res.c_str());
		cut_assert_equal_int(0, f.s->history_on_map(0, "old:12121", "me:12121", 3));
		cut_assert_true(f.s->get_pending_history(again));
		cut_assert_equal_string("open", again.phase.c_str());
		// promoted with no sealed record: the open record goes
		cut_assert_equal_int(0, f.s->history_on_promotion(0, "succ:12121", 9));
		cut_assert_false(f.s->get_pending_history(again));
		// a replica: epoch, incarnation and the pod it is addressed to are checked
		storage_rocksdb::open_args ro = win_replica_open(f, "w-rep", 5);
		storage_rocksdb::open_args bad = ro;
		bad.from_epoch = "1:other";
		cut_assert_equal_int(-1, f.s->history_open(bad, again, res));
		cut_assert_equal_string("refused:epoch", res.c_str());
		bad = ro;
		bad.expected_incarnation = "other-incarnation";
		cut_assert_equal_int(-1, f.s->history_open(bad, again, res));
		cut_assert_equal_string("refused:incarnation", res.c_str());
		bad = ro;
		bad.pod_uid = "uid-of-another-pod";
		cut_assert_equal_int(-1, f.s->history_open(bad, again, res));
		cut_assert_equal_string("refused:pod_uid", res.c_str());
		cut_assert_equal_int(0, f.s->history_open(ro, again, res));
		cut_assert_equal_string("opened", res.c_str());
		// open does not hold the follower toward the old master; it does toward the successor
		cut_assert_false(f.s->history_follow_blocked("old:12121"));
		cut_assert_true(f.s->history_follow_blocked("succ:12121"));
		cut_assert_false(f.s->follow_paused());
		win_close(f);
	}

	// Each pending state across a restart (crash): open and sealed are durable, a
	// sealed record holds the follower again after the reopen, committed and
	// discarded leave their trace, and v1 records keep their exact legacy form.
	void test_window_pending_states_survive_a_restart() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out, p;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-crash", 5), out, res));
		drop_rocksdb(f.scratch, win_scratch_dir);
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("open", p.phase.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(5), p.gen);
		cut_assert_false(f.s->follow_paused());
		cppcut_assert_equal(static_cast<uint64_t>(5), f.s->get_fence_gen());
		storage_rocksdb::seal_args sa = win_replica_seal(f, "w-crash", 5, 20, 2000);
		sa.arm_version = 77;
		cut_assert_equal_int(0, f.s->history_seal(sa, out, res));
		cut_assert_equal_string("sealed", res.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(77), out.armed_version);
		// the same seal again is idempotent (a lost reply)
		cut_assert_equal_int(0, f.s->history_seal(sa, out, res));
		cut_assert_equal_string("already", res.c_str());
		storage_rocksdb::seal_args other = sa;
		other.seq = 501;
		cut_assert_equal_int(-1, f.s->history_seal(other, out, res));
		cut_assert_equal_string("refused:different_tuple", res.c_str());
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("sealed", p.phase.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(500), p.seq);
		cppcut_assert_equal(static_cast<uint64_t>(77), p.armed_version);
		cut_assert_true(f.s->follow_paused());
		// and the follower stays refused after the restart too
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		f.scratch = make_rocksdb(win_scratch_dir);
		cut_assert_equal_int(-1, win_apply(f, 21, why));
		cppcut_assert_equal(static_cast<int>(storage_rocksdb::apply_refused_paused), static_cast<int>(why));
		// committed: the V2 that was armed for
		cut_assert_equal_string("", f.s->history_map_gate(5, "w-crash", true).c_str());
		cut_assert_equal_int(1, f.s->history_on_map(0, "succ:12121", "me:12121", 77));
		cut_assert_false(f.s->follow_paused());
		cut_assert_equal_string("99:window", f.s->get_source_epoch().c_str());
		cppcut_assert_equal(static_cast<uint64_t>(500), f.s->get_repl_last_lsn());
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("none", snap.phase.c_str());
		cut_assert_equal_string("w-crash", snap.done_hid.c_str());
		cut_assert_equal_string("committed", snap.done_state.c_str());
		cut_assert_equal_string("99:window", snap.done_epoch.c_str());
		// a resent V2 of a committed handover passes the gate; another hid does not
		cut_assert_equal_string("", f.s->history_map_gate(5, "w-crash", true).c_str());
		cut_assert_equal_string("no_sealed_record", f.s->history_map_gate(5, "w-x", true).c_str());
		drop_rocksdb(f.scratch, win_scratch_dir);
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("committed", snap.done_state.c_str());
		cut_assert_false(f.s->follow_paused());
		drop_rocksdb(f.s, win_dir);

		// the record forms: a legacy prepare is still "v1", the window's is "v2"
		storage_rocksdb::pending_history legacy;
		legacy.role = "replica";
		legacy.hid = "h";
		legacy.successor = "s:1";
		legacy.from_epoch = "e1";
		legacy.to_epoch = "e2";
		legacy.seq = 4;
		legacy.master_id = "m";
		legacy.deadline_ms = 9;
		legacy.incarnation = "i";
		cut_assert_equal_string("v1 replica h 0 s:1 e1 e2 4 m 9 i 0", storage_rocksdb::serialize_pending(legacy).c_str());
		storage_rocksdb::pending_history parsed;
		cut_assert_true(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(legacy), parsed));
		cut_assert_equal_string("sealed", parsed.phase.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(0), parsed.gen);
		storage_rocksdb::pending_history op = legacy;
		op.phase = "open";
		op.gen = 3;
		op.seq = 0;
		op.master_id.clear();
		cut_assert_equal_string("v2 open 3 replica h 0 s:1 e1 e2 0 - 9 i 0", storage_rocksdb::serialize_pending(op).c_str());
		cut_assert_true(storage_rocksdb::parse_pending(storage_rocksdb::serialize_pending(op), parsed));
		cut_assert_equal_string("open", parsed.phase.c_str());
		cut_assert_true(parsed.master_id.empty());
		cut_assert_false(storage_rocksdb::parse_pending("v1 replica h 0 s:1 e1 e2 4 - 9 i 0", parsed));
		cut_assert_false(storage_rocksdb::parse_pending("v2 open 0 replica h 0 s:1 e1 e2 0 - 9 i 0", parsed));
		cut_assert_false(storage_rocksdb::parse_pending("v2 open 3 replica h 0 s:1 e1 e2 5 - 9 i 0", parsed));
	}

	// (d) of the first measurement: a sealed record survives a restart AND the map
	// a restarted pod is handed (it still names the old master) does not discard
	// it; only the operator's discard by generation (or the deadline) ends it.
	void test_window_sealed_record_survives_a_restart_and_the_old_master_map() {
		win_fixture f;
		win_open(f, 20, 6);
		string res;
		storage_rocksdb::pending_history out, p;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-seal-d", 6), out, res));
		storage_rocksdb::seal_args sa = win_replica_seal(f, "w-seal-d", 6, 20, 2000);
		cut_assert_equal_int(0, f.s->history_seal(sa, out, res));
		cut_assert_equal_string("sealed", res.c_str());
		drop_rocksdb(f.scratch, win_scratch_dir);
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("sealed", p.phase.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(500), p.seq);
		cut_assert_true(f.s->follow_paused());
		// the map at the restart names the old master
		cut_assert_equal_int(0, f.s->history_on_map(0, "old:12121", "me:12121", 5));
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("sealed", p.phase.c_str());
		cut_assert_true(f.s->follow_paused());
		drop_rocksdb_noremove(f.s);
		f.s = make_rocksdb(win_dir);
		cut_assert_true(f.s->get_pending_history(p));
		cut_assert_equal_string("sealed", p.phase.c_str());
		drop_rocksdb(f.s, win_dir);
	}

	// The successor: seal decides S and master_id' from its own cursor under the
	// lock, records the old master's L and the fence evidence, and the commit at
	// V2 writes the continuation record with caught_up (cursor == L).
	void test_window_successor_seal_and_commit() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out, p;
		cut_assert_equal_int(0, f.s->history_open(win_successor_open(f, "w-succ", 5), out, res));
		const string to_epoch = out.to_epoch;
		storage_rocksdb::seal_args a;
		a.hid = "w-succ";
		a.gen = 5;
		a.last_lsn = 20;
		a.left_master_id = f.mid;
		a.left_incarnation = "old-incarnation";
		a.wait_ms = 500;
		a.commit_deadline_ms = wal_pin::now_ms() + 60000;
		a.arm_version = 41;
		// a replica's S is refused for a successor, and a wrong L is a tail_behind/ahead
		storage_rocksdb::seal_args bad = a;
		bad.has_seq = true;
		bad.seq = 4;
		bad.master_id = "x";
		cut_assert_equal_int(-1, f.s->history_seal(bad, out, res));
		cut_assert_equal_string("refused:bad_args", res.c_str());
		bad = a;
		bad.left_master_id = "another-master";
		cut_assert_equal_int(-1, f.s->history_seal(bad, out, res));
		cut_assert_equal_string("refused:master_id", res.c_str());
		cut_assert_equal_int(0, f.s->history_seal(a, out, res));
		cut_assert_equal_string("sealed", res.c_str());
		cut_assert_equal_string("sealed", out.phase.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(20), out.old_last_lsn);
		cut_assert_true(out.caught_up_at_prepare);
		cut_assert_equal_string(to_epoch.c_str(), out.to_epoch.c_str());
		// the cursor (20) is above the successor's own sequence: a new master_id
		cut_assert_true(out.master_id != f.mid && !out.master_id.empty());
		cppcut_assert_equal(static_cast<uint64_t>(41), out.armed_version);
		// V2 for another version does not commit; the armed one does
		cut_assert_equal_int(0, f.s->history_on_promotion(0, "succ:12121", 40));
		cut_assert_equal_int(0, f.s->history_on_promotion(0, "other:12121", 41));
		cut_assert_equal_int(1, f.s->history_on_promotion(0, "succ:12121", 41));
		cut_assert_equal_string(to_epoch.c_str(), f.s->get_source_epoch().c_str());
		cut_assert_false(f.s->get_pending_history(p));
		cut_assert_false(f.s->follow_paused());
		const string cont = f.s->get_continuation_record();
		storage_rocksdb::continuation_record cr;
		cut_assert_true(storage_rocksdb::parse_continuation(cont, cr));
		cut_assert_equal_string("w-succ", cr.hid.c_str());
		cppcut_assert_equal(static_cast<uint64_t>(20), cr.old_last_lsn);
		cut_assert_true(cr.caught_up);
		string pres;
		f.s->wal_pin_release("w-succ", pres);
		win_close(f);
	}
	// }}}

	// {{{ durable live-key count, stage S1 (docs/design-durable-key-count.md rev3)
	//
	// Nothing in S1 emits a Merge; these tests prove what has to exist BEFORE one
	// can be emitted: the operator on every open path, the strip of the counter
	// namespace on every receive path, the marker family and its purge proof.
	namespace {
		const char lc_shard0[] = "__flare_live_count_0";
		const char lc_shard1[] = "__flare_live_count_1";
		const char lc_state[] = "__flare_live_count_state";
		const char lc_raw_dir[] = "tmp_live_count_raw";

		string lc_db_path(const char* data_dir) { return string(data_dir) + "/flare.rocksdb"; }

		vector<string> lc_families(const string& path) {
			vector<string> n;
			rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(), path, &n);
			return n;
		}

		bool lc_has_family(const string& path, const string& name) {
			vector<string> n = lc_families(path);
			return find(n.begin(), n.end(), name) != n.end();
		}

		string lc_file_hash_dir(const string& dir) {
			// name + size of every file but the info LOG (a refused open must not change them)
			string out;
			DIR* d = opendir(dir.c_str());
			if (d == NULL) {
				return "?";
			}
			vector<string> names;
			struct dirent* e;
			while ((e = readdir(d)) != NULL) {
				string n = e->d_name;
				if (n != "." && n != ".." && n.compare(0, 3, "LOG") != 0) {
					names.push_back(n);
				}
			}
			closedir(d);
			sort(names.begin(), names.end());
			for (size_t i = 0; i < names.size(); i++) {
				struct stat st;
				stat((dir + "/" + names[i]).c_str(), &st);
				out += names[i] + ":" + boost::lexical_cast<string>(static_cast<long long>(st.st_size)) + ";";
			}
			return out;
		}

		// open a directory with exactly the named families (raw RocksDB, with the operator)
		rocksdb::Status lc_raw_open(const string& path, const vector<string>& names, rocksdb::DB** db,
				vector<rocksdb::ColumnFamilyHandle*>& handles, bool create_missing = false) {
			rocksdb::Options o;
			o.create_if_missing = true;
			o.create_missing_column_families = create_missing;
			live_count::register_merge_operator(o);
			vector<rocksdb::ColumnFamilyDescriptor> d;
			for (size_t i = 0; i < names.size(); i++) {
				d.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions(o)));
			}
			return rocksdb::DB::Open(rocksdb::DBOptions(o), path, d, &handles, db);
		}

		void lc_raw_close(rocksdb::DB* db, vector<rocksdb::ColumnFamilyHandle*>& handles) {
			for (size_t i = 0; i < handles.size(); i++) {
				db->DestroyColumnFamilyHandle(handles[i]);
			}
			handles.clear();
			delete db;
		}

		int64_t lc_value(const string& raw, bool& ok) {
			int64_t v = 0;
			ok = live_count::get_le64(rocksdb::Slice(raw), &v);
			return v;
		}

		// the hostile batches of design 9 ("Receive side"): every one carries a data key too
		rocksdb::WriteBatch lc_hostile(int which) {
			rocksdb::WriteBatch b;
			b.Put("dk", "v");
			switch (which) {
			case 1: b.Put(lc_state, "ready:v1:16:foreign"); break;						// (i) only state=ready
			case 2: b.Put(lc_shard0, "x"); b.Put(lc_state, "ready:v1:16:foreign"); break;	// (ii) a subset plus state
			case 3:																			// (iii) all shards plus state, a wrong sum
				for (int i = 0; i < 16; i++) { b.Put("__flare_live_count_" + boost::lexical_cast<string>(i), live_count::delta_operand(1000000)); }
				b.Put(lc_state, "ready:v1:16:foreign");
				break;
			case 4: b.Delete(lc_shard0); break;												// (iv) shard Delete
			case 5: b.Delete(lc_state); b.SingleDelete(lc_shard1); break;					// (v) state Delete
			case 6: b.Merge(lc_shard0, live_count::delta_operand(7)); break;				// (vi) a Merge only
			case 7: b.DeleteRange("__flare_live_count", "__flare_live_county"); break;	// (vii) DeleteRange over the namespace
			}
			return b;
		}

		const int kLcHostile = 7;

		void lc_assert_no_counter(storage_rocksdb* s) {
			string v;
			cut_assert_false(s->get_counter_raw_for_test(lc_state, v), cut_message("state written from a received batch"));
			cut_assert_false(s->get_counter_raw_for_test(lc_shard0, v), cut_message("a shard written from a received batch"));
			cut_assert_false(s->get_counter_raw_for_test(lc_shard1, v), cut_message("a shard written from a received batch"));
		}

		static void lc_inject_merge(storage_rocksdb* s) {
			s->merge_counter_for_test(lc_shard0, 1);
		}
	}

	// The operator name and the byte format are a format contract (RocksDB 8.3.2
	// does not compare the name at open, T0 E5d): pinned here.
	void test_live_count_operator_name_and_byte_format() {
		cppcut_assert_equal(string("flare_int64_add"), string(live_count::merge_operator()->Name()));
		cppcut_assert_equal(string("\x01\0\0\0\0\0\0\0", 8), live_count::delta_operand(1));
		cppcut_assert_equal(string("\xff\xff\xff\xff\xff\xff\xff\xff", 8), live_count::delta_operand(-1));
		cppcut_assert_equal(string("\x00\x01\0\0\0\0\0\0", 8), live_count::delta_operand(256));
		cppcut_assert_equal(2, live_count::kCountCap);
		cppcut_assert_equal(string("__flare_count_v1"), string(live_count::kMarkerCfName));
	}

	// The operator is total (T0 E6): a wrong size, an overflow or a foreign existing
	// value gives the sticky poison, never a false return; partial merges (flush,
	// compaction) do not change a result.
	void test_live_count_operator_is_total_and_poison_is_sticky() {
		cut_remove_path(lc_raw_dir, NULL);
		rocksdb::DB* db = NULL;
		vector<rocksdb::ColumnFamilyHandle*> h;
		vector<string> names; names.push_back("default");
		cut_assert_true(lc_raw_open(lc_raw_dir, names, &db, h).ok());
		rocksdb::WriteOptions wo;
		rocksdb::ColumnFamilyHandle* cf = h[0];
		// sum, with flushes between so that partial merges run
		for (int i = 0; i < 6; i++) {
			cut_assert_true(db->Merge(wo, cf, "sum", live_count::delta_operand(i < 5 ? 1 : -3)).ok());
			if (i == 2) { cut_assert_true(db->Flush(rocksdb::FlushOptions(), cf).ok()); }
		}
		// the three poison sources
		cut_assert_true(db->Merge(wo, cf, "short", "abc").ok());
		cut_assert_true(db->Merge(wo, cf, "short", live_count::delta_operand(5)).ok());		// sticky
		cut_assert_true(db->Put(wo, cf, "over", live_count::delta_operand(INT64_MAX)).ok());
		cut_assert_true(db->Merge(wo, cf, "over", live_count::delta_operand(1)).ok());
		cut_assert_true(db->Put(wo, cf, "foreign", "xyz").ok());
		cut_assert_true(db->Merge(wo, cf, "foreign", live_count::delta_operand(1)).ok());
		for (int round = 0; round < 2; round++) {
			string v;
			bool ok;
			cut_assert_true(db->Get(rocksdb::ReadOptions(), cf, "sum", &v).ok());
			cppcut_assert_equal(static_cast<int64_t>(2), lc_value(v, ok));
			cut_assert_true(ok);
			const char* poisoned[] = { "short", "over", "foreign" };
			for (int k = 0; k < 3; k++) {
				cut_assert_true(db->Get(rocksdb::ReadOptions(), cf, poisoned[k], &v).ok(), cut_message("%s", poisoned[k]));
				cppcut_assert_equal(live_count::kPoison, lc_value(v, ok));
				cut_assert_true(ok);
			}
			// the second round reads the same after a full compaction
			rocksdb::CompactRangeOptions co;
			co.bottommost_level_compaction = rocksdb::BottommostLevelCompaction::kForce;
			cut_assert_true(db->Flush(rocksdb::FlushOptions(), cf).ok());
			cut_assert_true(db->CompactRange(co, cf, NULL, NULL).ok());
		}
		lc_raw_close(db, h);
		cut_remove_path(lc_raw_dir, NULL);
	}

	// ---- rc81 rollback compatibility ------------------------------------------------------
	// rc81 (v0.1.0-rc81) opens this data dir and treats every default-family key that its own
	// is_reserved_key does not list as a user key (count, dump, get, replication, truncate).
	// This is that list, copied from rc81's storage_rocksdb.cc.
	bool rc81_is_reserved_key(const string& key) {
		static const char* const names[] = {
			"__flare_repl_last_lsn", "__flare_repl_master_id", "__flare_repl_source_epoch",
			"__flare_repl_source_epoch_reason", "__flare_repl_incarnation", "__flare_repl_restore_done",
			"__flare_repl_rebuilt_from", "__flare_repl_rebuilt_from_suspended", "__flare_copy_id",
			"__flare_bulk_chain", "__flare_bulk_pending", "__flare_partition_binding",
			"__flare_restored_unverified", "__flare_repl_pending_history", "__flare_repl_continued",
			"__flare_repl_continuation", "__flare_standby_continuation", "__flare_user_write_state"
		};
		for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
			if (key == names[i]) {
				return true;
			}
		}
		return false;
	}

	// the keys of the default family of a CLOSED data dir that rc81 would show as user keys
	// (the column families are listed, as rc81 does, and all but the default one ignored)
	vector<string> rc81_visible_default_keys(const char* data_dir) {
		const string dir_s = string(data_dir) + "/flare.rocksdb";
		const char* dir = dir_s.c_str();
		vector<string> names;
		rocksdb::Options o;
		cut_assert_true(rocksdb::DB::ListColumnFamilies(o, dir, &names).ok());
		vector<rocksdb::ColumnFamilyDescriptor> cfs;
		for (size_t i = 0; i < names.size(); i++) {
			cfs.push_back(rocksdb::ColumnFamilyDescriptor(names[i], rocksdb::ColumnFamilyOptions()));
		}
		// rc81 opens only these two: any other family would make its open fail
		cut_assert_true(names.size() <= 2);
		for (size_t i = 0; i < names.size(); i++) {
			cut_assert_true(names[i] == "default" || names[i] == "flare_repl_meta");
		}
		vector<rocksdb::ColumnFamilyHandle*> hs;
		rocksdb::DB* db = NULL;
		cut_assert_true(rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(), dir, cfs, &hs, &db).ok());
		vector<string> visible;
		rocksdb::Iterator* it = db->NewIterator(rocksdb::ReadOptions(), hs[0]);
		for (it->SeekToFirst(); it->Valid(); it->Next()) {
			if (!rc81_is_reserved_key(it->key().ToString())) {
				visible.push_back(it->key().ToString());
			}
		}
		delete it;
		for (size_t i = 0; i < hs.size(); i++) {
			db->DestroyColumnFamilyHandle(hs[i]);
		}
		delete db;
		return visible;
	}

	void test_rc81_compat_close_leaves_no_rc82_key_in_the_data_family() {
		const char dir[] = "tmp_rocksdb_rc81_compat";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_rocksdb(dir);
		const int n = 50;
		for (int i = 0; i < n; i++) {
			char k[32];
			snprintf(k, sizeof(k), "k%d", i);
			cut_assert_equal_int(0, storage_set_string(s, k, "v"));
		}
		drop_rocksdb_noremove(s);		// the clean close writes the count record
		vector<string> v = rc81_visible_default_keys(dir);
		cppcut_assert_equal(static_cast<size_t>(n), v.size());
		for (size_t i = 0; i < v.size(); i++) {
			cut_assert_equal_char('k', v[i][0]);
		}
		// and the record is still used by the next open (it moved, it did not go away)
		s = make_rocksdb(dir);
		cppcut_assert_equal(static_cast<uint64_t>(n), static_cast<uint64_t>(s->count()));
		drop_rocksdb(s, dir);
	}

	void test_rc81_compat_handover_record_is_not_a_data_family_key() {
		win_fixture f;
		win_open(f, 20, 5);
		string res;
		storage_rocksdb::pending_history out;
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_open(win_replica_open(f, "w-a", 5), out, res));
		cut_assert_equal_int(0, f.s->history_discard_g("w-a", 5, "rollback", res));
		cut_assert_equal_string("discarded", res.c_str());
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("w-a", snap.done_hid.c_str());
		cut_assert_equal_string("discarded", snap.done_state.c_str());
		drop_rocksdb(f.scratch, win_scratch_dir);
		drop_rocksdb_noremove(f.s);
		vector<string> v = rc81_visible_default_keys(win_dir);
		cppcut_assert_equal(static_cast<size_t>(0), v.size());
		// the record survives the restart where it now lives
		f.s = make_rocksdb(win_dir);
		cut_assert_equal_int(0, f.s->history_fence_snapshot(snap));
		cut_assert_equal_string("w-a", snap.done_hid.c_str());
		drop_rocksdb(f.s, win_dir);
	}

	// rc81 did not reserve these two names: a value under either is a user's. rc82 keeps and shows it
	// (no reservation, no delete at open); no release tag ever wrote them as internal rows.
	void test_rc81_compat_old_internal_names_are_plain_user_keys() {
		const char dir[] = "tmp_rocksdb_rc81_compat_legacy";
		const char* const names[] = { "__flare_repl_handover_done", "__flare_count_record" };
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_rocksdb(dir);
		cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
		for (int i = 0; i < 2; i++) {
			cut_assert_false(storage_rocksdb::is_reserved_key(names[i]));
			cut_assert_equal_int(0, storage_set_string(s, names[i], string("user value ") + names[i]));
		}
		cppcut_assert_equal(static_cast<uint64_t>(3), static_cast<uint64_t>(s->count()));
		drop_rocksdb_noremove(s);
		for (int round = 0; round < 2; round++) {
			s = make_rocksdb(dir);
			for (int i = 0; i < 2; i++) {
				string out;
				cut_assert_equal_int(0, storage_get_string(s, names[i], out));
				cut_assert_equal_string((string("user value ") + names[i]).c_str(), out.c_str());
			}
			cppcut_assert_equal(static_cast<uint64_t>(3), static_cast<uint64_t>(s->count()));
			drop_rocksdb_noremove(s);
			// what rc81 sees in the data family: all three keys
			cppcut_assert_equal(static_cast<size_t>(3), rc81_visible_default_keys(dir).size());
		}
		cut_remove_path(dir, NULL);
	}

	storage_rocksdb::pending_history legacy_race_prepare_in(const win_fixture& f, const char* hid) {
		storage_rocksdb::pending_history in;
		in.hid = hid;
		in.partition = 0;
		in.successor = "succ:12121";
		in.from_epoch = f.e0;
		in.to_epoch = "99:legacyrace";
		in.seq = 4242;
		in.master_id = "legacy-race-master";
		in.deadline_ms = wal_pin::now_ms() + 60000;
		return in;
	}

	// gate passed (no generation yet) -> a generation is installed -> the old-form operation runs:
	// it decides again under its own lock and is refused; nothing changes.
	void test_legacy_form_operations_recheck_the_gate_under_their_lock() {
		for (int which = 0; which < 4; which++) {
			win_fixture f;
			win_open(f, 20, 0);
			string res;
			storage_rocksdb::pending_history before, after;
			if (which >= 2) {
				// a legacy record exists (prepared before the generation)
				cut_assert_equal_int(0, f.s->history_replica_prepare(legacy_race_prepare_in(f, "h-old"), f.inc, res));
				cut_assert_equal_string("prepared", res.c_str());
			}
			cut_assert_equal_string("", f.s->history_legacy_gate().c_str());	// the caller's gate passes
			storage_rocksdb::fence_snapshot snap;
			cut_assert_equal_int(0, f.s->history_fence_install(7, snap, res));	// ... the install completes
			f.s->history_note_gen_activity();
			const bool had = f.s->get_pending_history(before);
			storage_rocksdb::pending_history out;
			int rc = 0;
			if (which == 0) {
				rc = f.s->history_promote_prepare("h-new", 0, "me:12121", wal_pin::now_ms() + 60000, out, res, NULL, true);
			} else if (which == 1) {
				rc = f.s->history_replica_prepare(legacy_race_prepare_in(f, "h-new"), f.inc, res, true);
			} else if (which == 2) {
				rc = f.s->history_arm("h-old", 5, res, true);
			} else {
				rc = f.s->history_discard("h-old", "stale operator", res, true);
			}
			cut_assert_equal_int(-1, rc);
			cut_assert_equal_string("refused:gen_required", res.c_str());
			const bool has = f.s->get_pending_history(after);
			cppcut_assert_equal(had, has);
			if (had) {
				cut_assert_equal_string(storage_rocksdb::serialize_pending(before).c_str(), storage_rocksdb::serialize_pending(after).c_str());
			}
			// flared's own calls (no mark) are not gated
			if (which == 3) {
				cut_assert_equal_int(0, f.s->history_discard("h-old", "internal", res));
				cut_assert_equal_string("discarded", res.c_str());
			}
			win_close(f);
		}
	}

	void test_legacy_form_operations_pass_after_the_generation_retired() {
		win_fixture f;
		win_open(f, 20, 0);
		string res;
		cut_assert_equal_int(0, f.s->history_replica_prepare(legacy_race_prepare_in(f, "h-old"), f.inc, res));
		storage_rocksdb::fence_snapshot snap;
		cut_assert_equal_int(0, f.s->history_fence_install(7, snap, res));
		f.s->history_note_gen_activity();
		cut_assert_equal_int(-1, f.s->history_discard("h-old", "stale operator", res, true));
		cut_assert_equal_string("refused:gen_required", res.c_str());
		f.s->set_fence_quiet_ms(0);	// no leader operation for the quiet time: retired by the old-form operation
		cut_assert_equal_int(0, f.s->history_discard("h-old", "stale operator", res, true));
		cut_assert_equal_string("discarded", res.c_str());
		cut_assert_true(f.s->history_gen_retired());
		win_close(f);
	}

	void test_rc81_compat_durable_count_is_never_armed() {
		const char dir[] = "tmp_rocksdb_rc81_compat_arm";
		cut_remove_path(dir, NULL);
		storage_rocksdb::set_allow_durable_count_arm_for_test(false);
		storage_rocksdb* s = make_rocksdb(dir);
		string r;
		cut_assert_equal_int(-1, s->durable_count_arm("v1:2:7:abc123", r));
		cut_assert_equal_string("refused:rollback_compat", r.c_str());
		cut_assert_false(s->durable_count_armed());
		cut_assert_equal_string("off", s->durable_count_state().c_str());
		drop_rocksdb_noremove(s);
		// no marker family, no counter key, no armed file
		vector<string> names;
		cut_assert_true(rocksdb::DB::ListColumnFamilies(rocksdb::Options(), string(dir) + "/flare.rocksdb", &names).ok());
		cppcut_assert_equal(static_cast<size_t>(2), names.size());
		cut_assert_equal_int(-1, access((string(dir) + "/" + storage_rocksdb::kDurableCountArmedFile).c_str(), F_OK));
		cut_remove_path(dir, NULL);
	}

	void test_live_count_counter_namespace_is_reserved() {
		cut_assert_true(storage_rocksdb::is_reserved_key("__flare_live_count_0"));
		cut_assert_true(storage_rocksdb::is_reserved_key("__flare_live_count_15"));
		cut_assert_true(storage_rocksdb::is_reserved_key("__flare_live_count_state"));
		cut_assert_true(storage_rocksdb::is_reserved_key("__flare_live_count"));
		cut_assert_true(storage_rocksdb::is_reserved_key("__flare_live_count_anything_a_later_format_adds"));
		cut_assert_false(storage_rocksdb::is_reserved_key("__flare_live_coun"));
		cut_assert_false(storage_rocksdb::is_reserved_key("my___flare_live_count_0"));
		cut_assert_false(storage_rocksdb::is_reserved_key("live_count_0"));
		// the pre-existing reserved keys still are
		cut_assert_true(storage_rocksdb::is_reserved_key(storage_rocksdb::kCountRecordKey));
	}

	// R1: the operator is registered on every open path. Without it a Get of a
	// shard that holds operands fails (T0 E4/E5) and an iterator scan breaks.
	void test_live_count_main_and_read_only_opens_read_merge_operands() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		cut_assert_equal_int(0, storage_set_string(s, "a", "1"));
		cut_assert_equal_int(0, storage_set_string(s, "b", "2"));
		cut_assert_equal_int(0, storage_set_string(s, "c", "3"));
		for (int i = 0; i < 3; i++) {
			cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard0, 1));
		}
		cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard1, 5));
		string v;
		bool ok;
		cut_assert_true(s->get_counter_raw_for_test(lc_shard0, v));
		cppcut_assert_equal(static_cast<int64_t>(3), lc_value(v, ok));
		// a checkpoint taken while the operands live in the memtable/WAL, read by the probe paths
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261212-000001", cp));
		const string dumped = wa_dump(cp);
		cut_assert_true(dumped != "dump failed", cut_message("a read-only open of a checkpoint with counter operands failed"));
		cut_assert_true(dumped.find("__flare_live_count") == string::npos, cut_message("a counter key was dumped as data"));
		cut_assert_true(dumped.find("a") != string::npos);
		// operands in SSTs, then a reopen through the main open path (WAL replay + SST read)
		cut_assert_equal_int(0, s->flush_for_test());
		cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard0, 2));
		cut_assert_equal_int(0, s->compact_for_test());
		drop_rocksdb_noremove(s);
		s = make_rocksdb(wal_master_dir);
		cut_assert_true(s->get_counter_raw_for_test(lc_shard0, v));
		cppcut_assert_equal(static_cast<int64_t>(5), lc_value(v, ok));
		// the open-time exact scan does not count the counter keys as items
		cppcut_assert_equal(static_cast<uint32_t>(3), s->count());
		drop_rocksdb(s, wal_master_dir);
	}

	// Receive side: every raw path strips the whole counter namespace, never
	// writes state, and the receiver's count stays its own (table of design 9).
	void test_live_count_raw_batches_never_import_counter_state() {
		for (int path = 0; path < 2; path++) {
			for (int which = 1; which <= kLcHostile; which++) {
				storage_rocksdb* s = make_rocksdb(wal_master_dir);
				cut_assert_equal_int(0, storage_set_string(s, "local-extra", "x"));	// a replica with an extra local key
				const uint64_t stripped0 = s->count_ops_stripped();
				rocksdb::WriteBatch b = lc_hostile(which);
				const int r = path == 0 ? s->apply_batch(b) : s->apply_batch_with_lsn(b, 77);
				if (which == kLcHostile) {
					// a DeleteRange is refused whole, nothing of the batch is written
					cut_assert_equal_int(-1, r, cut_message("path %d: DeleteRange accepted", path));
					string v;
					cut_assert_false(s->get_counter_raw_for_test("dk", v), cut_message("the DeleteRange batch was partly written"));
				} else {
					cut_assert_equal_int(0, r, cut_message("path %d case %d", path, which));
					string v;
					cut_assert_true(s->get_counter_raw_for_test("dk", v), cut_message("path %d case %d: the data key was not written", path, which));
					cut_assert_true(s->count_ops_stripped() > stripped0, cut_message("path %d case %d: nothing stripped", path, which));
				}
				lc_assert_no_counter(s);
				const uint32_t expect = which == kLcHostile ? 1 : 2;
				cppcut_assert_equal(expect, s->count(), cut_message("path %d case %d", path, which));
				drop_rocksdb(s, wal_master_dir);
			}
		}
	}

	// The WAL-follow path (decoded batches): the counter operations consume their
	// sequence numbers and are dropped; the position moves over them.
	void test_live_count_wal_follow_strips_counter_operations() {
		for (int which = 1; which <= kLcHostile; which++) {
			storage_rocksdb* s = make_rocksdb(wal_master_dir);
			const string epoch = s->get_source_epoch();
			const string inc = s->get_incarnation();
			rocksdb::WriteBatch b = lc_hostile(which);
			const uint32_t ops = b.Count();
			uint64_t applied = 0, skipped = 0;
			storage_rocksdb::apply_outcome refusal;
			const int r = s->apply_wal_batch(epoch, inc, 1, b, applied, skipped, refusal);
			if (which == kLcHostile) {
				cut_assert_equal_int(-1, r, cut_message("DeleteRange accepted by the WAL follower"));
			} else {
				cut_assert_equal_int(0, r, cut_message("case %d", which));
				cppcut_assert_equal(static_cast<uint64_t>(1), applied);
				string v;
				cut_assert_true(s->get_counter_raw_for_test("dk", v));
				// the cursor moved over every operation of the batch, the counter ones included
				cppcut_assert_equal(static_cast<uint64_t>(ops), s->get_repl_last_lsn());
			}
			lc_assert_no_counter(s);
			cppcut_assert_equal(static_cast<uint32_t>(which == kLcHostile ? 0 : 1), s->count());
			drop_rocksdb(s, wal_master_dir);
		}
	}

	// The strip keeps everything that is not the namespace: the metadata family
	// rows (tombstone accounting) and the log data.
	void test_live_count_strip_keeps_the_other_operations() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		rocksdb::WriteBatch b;
		b.Put(s->debug_meta_cf(), "x", "2:e|5|1");
		b.Merge(lc_shard0, live_count::delta_operand(1));
		b.Put("data-key", "v");
		b.PutLogData("blob");
		b.Put(lc_state, "ready:v1:16:foreign");
		cut_assert_equal_int(0, s->apply_batch(b));
		uint64_t live = 0;
		cut_assert_true(s->get_repl_tombstones_live(live));
		cppcut_assert_equal(static_cast<uint64_t>(1), live);
		string v;
		cut_assert_true(s->get_counter_raw_for_test("data-key", v));
		cppcut_assert_equal(static_cast<uint32_t>(1), s->count());
		lc_assert_no_counter(s);
		drop_rocksdb(s, wal_master_dir);
	}

	// Snapshot tail: the rewrite drops the namespace, refuses any other Merge and
	// any DeleteRange, and what it returns holds no counter operation.
	void test_live_count_snapshot_tail_rewrite_strips_the_namespace() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		for (int which = 1; which <= kLcHostile; which++) {
			rocksdb::WriteBatch in = lc_hostile(which), out;
			string why;
			const int r = s->rewrite_snapshot_tail_batch(in, out, why);
			if (which == kLcHostile) {
				cut_assert_equal_int(-1, r);
				continue;
			}
			cut_assert_equal_int(0, r, cut_message("case %d: %s", which, why.c_str()));
			live_count::batch_scan sc;
			cut_assert_true(live_count::scan_batch(out, &sc).ok());
			cppcut_assert_equal(static_cast<size_t>(0), sc.counter_ops);
			cppcut_assert_equal(static_cast<size_t>(0), sc.merges);
			cppcut_assert_equal(static_cast<uint32_t>(1), out.Count());		// only "dk" survives
		}
		rocksdb::WriteBatch other;
		other.Merge("user-key", "1");
		rocksdb::WriteBatch out;
		string why;
		cut_assert_equal_int(-1, s->rewrite_snapshot_tail_batch(other, out, why));
		drop_rocksdb(s, wal_master_dir);
	}

	// WAL archive: the validator accepts exactly the counter-namespace shape, the
	// sequence-exact replay reproduces it with the operator registered, and a
	// replay below the capability a marker records is refused (E10c: the marker
	// itself does not stop this path).
	void test_live_count_wal_archive_accepts_the_counter_shape_and_replays_it() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261212-000002", cp));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb_noremove(s);		// the checkpoint lives under the data dir

		wal_archive::record good;
		good.lsn = b.seq + 1;
		rocksdb::WriteBatch wb;
		wb.Put("rk", "v");
		wb.Merge(lc_shard0, live_count::delta_operand(1));
		wb.Put(lc_state, "ready:v1:16:donor");
		good.count = wb.Count();
		good.time_us = 1;
		good.data = wb.Data();
		wal_archive::record bad = good;
		rocksdb::WriteBatch wb2;
		wb2.Merge("user-key", "1");
		bad.count = wb2.Count();
		bad.data = wb2.Data();
		rocksdb::WriteBatch wb3;
		wb3.DeleteRange("a", "b");
		wal_archive::record bad_range = good;
		bad_range.count = wb3.Count();
		bad_range.data = wb3.Data();

		// the archive's reader is the validator: a segment holding anything but the
		// counter shape does not read back (the archiver refuses such a batch at ingest)
		string path, err;
		wal_archive::identity rid;
		vector<wal_archive::record> got;
		vector<wal_archive::record> one(1, bad);
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, one, 1, path, err));
		cut_assert_true(wal_archive::read_segment(path, rid, got, err) != 0, cut_message("a user-key Merge was accepted by the archive validator"));
		cut_assert_equal_int(0, unlink(path.c_str()));
		one[0] = bad_range;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, one, 2, path, err));
		cut_assert_true(wal_archive::read_segment(path, rid, got, err) != 0, cut_message("a DeleteRange was accepted by the archive validator"));
		cut_assert_equal_int(0, unlink(path.c_str()));
		one[0] = good;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, one, 3, path, err), cut_message("%s", err.c_str()));
		got.clear();
		cut_assert_equal_int(0, wal_archive::read_segment(path, rid, got, err), cut_message("the counter shape was refused: %s", err.c_str()));
		cppcut_assert_equal(static_cast<size_t>(1), got.size());

		wa_restore_from(cp);
		string summary;
		cut_assert_equal_int(0, wa_replay(0, summary), cut_message("%s", summary.c_str()));
		// read it back through the read-only path WITH the operator (the replayed counter is readable;
		// wa_seq_of opens without one, which is the pre-S1 open that loses the WAL from the first Merge, E5)
		{
			rocksdb::Options o;
			live_count::register_merge_operator(o);
			vector<string> n = lc_families(wa_restore_dir);
			vector<rocksdb::ColumnFamilyDescriptor> d;
			for (size_t i = 0; i < n.size(); i++) {
				d.push_back(rocksdb::ColumnFamilyDescriptor(n[i], rocksdb::ColumnFamilyOptions(o)));
			}
			rocksdb::DB* db = NULL;
			vector<rocksdb::ColumnFamilyHandle*> h;
			cut_assert_true(rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(o), wa_restore_dir, d, &h, &db).ok());
			cppcut_assert_equal(good.last_lsn(), db->GetLatestSequenceNumber());
			string v;
			size_t def = 0;
			for (size_t i = 0; i < n.size(); i++) {
				if (n[i] == "default") { def = i; }
			}
			cut_assert_true(db->Get(rocksdb::ReadOptions(), h[def], "rk", &v).ok());
			cut_assert_true(db->Get(rocksdb::ReadOptions(), h[def], lc_shard0, &v).ok());
			bool ok;
			cppcut_assert_equal(static_cast<int64_t>(1), lc_value(v, ok));
			lc_raw_close(db, h);
		}
		wa_reset_dirs();
		cut_remove_path(wal_master_dir, NULL);
		cut_notify("wal archive counter shape: %s", summary.c_str());
	}

	void test_live_count_replay_and_probes_refuse_a_marker_that_needs_a_newer_reader() {
		wa_reset_dirs();
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
		cut_assert_equal_int(0, s->create_count_marker(1));
		string cp;
		cut_assert_equal_int(0, s->create_named_backup("20261212-000003", cp));
		cut_assert_true(lc_has_family(cp, "__flare_count_v1"));
		wal_archive::base b;
		cut_assert_equal_int(0, wal_archive::read_base_file(cp, b));
		const wal_archive::identity id = wa_identity_of(s);
		drop_rocksdb_noremove(s);		// the checkpoint lives under the data dir
		// a later release records a capability above this binary's in the checkpoint's marker: raise the row in the copy
		{
			rocksdb::DB* db = NULL;
			vector<rocksdb::ColumnFamilyHandle*> h;
			vector<string> n = lc_families(cp);
			cut_assert_true(lc_raw_open(cp, n, &db, h).ok());
			for (size_t i = 0; i < n.size(); i++) {
				if (n[i] == "__flare_count_v1") {
					cut_assert_true(db->Put(rocksdb::WriteOptions(), h[i], live_count::kMarkerCapKey, boost::lexical_cast<string>(live_count::kCountCap + 1)).ok());
				}
			}
			lc_raw_close(db, h);
		}
		// the read-only probes (checkpoint dump) refuse
		cppcut_assert_equal(string("dump failed"), wa_dump(cp));
		// the replay refuses, before it writes anything
		rocksdb::WriteBatch wb;
		wb.Put("rk", "v");
		wal_archive::record r;
		r.lsn = b.seq + 1;
		r.count = wb.Count();
		r.time_us = 1;
		r.data = wb.Data();
		vector<wal_archive::record> rs(1, r);
		string path, err;
		cut_assert_equal_int(0, wal_archive::write_segment(wa_seg_dir, id, rs, 1, path, err));
		wa_restore_from(cp);
		const string before = lc_file_hash_dir(wa_restore_dir);
		string summary;
		cut_assert_equal_int(1, wa_replay(0, summary));
		cut_assert_true(summary.find("count_cap") != string::npos, cut_message("%s", summary.c_str()));
		cppcut_assert_equal(before, lc_file_hash_dir(wa_restore_dir), cut_message("the refused replay changed the directory"));
		wa_reset_dirs();
		cut_remove_path(wal_master_dir, NULL);
	}

	// The marker family through the real main open path: created (S2 does it BEFORE
	// emission), kept across reopen, and the capability it records is enforced.
	void test_live_count_marker_family_opens_and_enforces_the_capability() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		cut_assert_false(s->has_count_marker());
		cut_assert_equal_int(-1, s->create_count_marker(0));
		cut_assert_equal_int(0, s->create_count_marker(1));
		cut_assert_equal_int(0, s->create_count_marker(1));			// idempotent
		cut_assert_true(s->has_count_marker());
		cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
		drop_rocksdb_noremove(s);
		cut_assert_true(lc_has_family(lc_db_path(wal_master_dir), "__flare_count_v1"));
		s = make_rocksdb(wal_master_dir);
		cut_assert_true(s->has_count_marker());
		string v;
		cut_assert_equal_int(0, storage_get_string(s, "k", v));
		// a marker that needs a capability above this binary's is refused: fail closed
		cut_assert_equal_int(0, s->create_count_marker(live_count::kCountCap + 1));
		drop_rocksdb_noremove(s);
		const string before = lc_file_hash_dir(lc_db_path(wal_master_dir));
		storage_rocksdb* refused = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
		cut_assert_equal_int(-1, refused->open());
		delete refused;
		cppcut_assert_equal(before, lc_file_hash_dir(lc_db_path(wal_master_dir)));
		cut_remove_path(wal_master_dir, NULL);
	}

	// A marker whose row is missing (created, crashed before the row) is any S1
	// reader's; a row that is not a number, or a family nobody knows, is refused.
	void test_live_count_open_fail_closed_rules() {
		struct { const char* family; const char* row; bool opens; } cases[] = {
			{ "__flare_count_v1", NULL, true },				// the row not written yet: capability 1
			{ "__flare_count_v1", "1", true },
			{ "__flare_count_v1", "x", false },				// malformed: fail closed
			{ "__flare_count_v1", "", false },
			{ "__flare_count_v1", "3", false },				// a newer reader is needed
			{ "some_other_family", NULL, false },			// unknown family
		};
		for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
			storage_rocksdb* s = make_rocksdb(wal_master_dir);
			cut_assert_equal_int(0, storage_set_string(s, "k", "v"));
			drop_rocksdb_noremove(s);
			{
				rocksdb::DB* db = NULL;
				vector<rocksdb::ColumnFamilyHandle*> h;
				vector<string> names;
				names.push_back("default");
				names.push_back("flare_repl_meta");
				cut_assert_true(lc_raw_open(lc_db_path(wal_master_dir), names, &db, h).ok());
				rocksdb::ColumnFamilyHandle* cf = NULL;
				cut_assert_true(db->CreateColumnFamily(rocksdb::ColumnFamilyOptions(), cases[i].family, &cf).ok());
				if (cases[i].row != NULL) {
					cut_assert_true(db->Put(rocksdb::WriteOptions(), cf, live_count::kMarkerCapKey, cases[i].row).ok());
				}
				db->DestroyColumnFamilyHandle(cf);
				lc_raw_close(db, h);
			}
			storage_rocksdb* t = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
			const int r = t->open();
			cut_assert_equal_int(cases[i].opens ? 0 : -1, r, cut_message("case %zu (%s, %s)", i, cases[i].family, cases[i].row ? cases[i].row : "no row"));
			if (cases[i].opens) {
				string v;
				cut_assert_equal_int(0, storage_get_string(t, "k", v));
			}
			t->close();
			delete t;
			cut_remove_path(wal_master_dir, NULL);
		}
	}

	// A whole-copy install (snapshot swap-in) never keeps the SOURCE's counter
	// namespace: it is dropped in the restore batch, the receiver's count is its own.
	void test_live_count_swap_in_drops_the_source_counter_namespace() {
		storage_rocksdb* master = make_rocksdb(wal_master_dir);
		storage_rocksdb* slave  = make_rocksdb(wal_slave_dir);
		cut_assert_equal_int(0, storage_set_string(master, "k1", "v1"));
		cut_assert_equal_int(0, master->merge_counter_for_test(lc_shard0, 7));
		cut_assert_equal_int(0, master->merge_counter_for_test(lc_shard1, 9));
		string cp_path;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		string staging;
		cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));
		string out;
		cut_assert_equal_int(0, storage_get_string(slave, "k1", out));
		cppcut_assert_equal(static_cast<uint32_t>(1), slave->count());
		lc_assert_no_counter(slave);
		// and still after a reopen
		drop_rocksdb_noremove(slave);
		slave = make_rocksdb(wal_slave_dir);
		lc_assert_no_counter(slave);
		cppcut_assert_equal(static_cast<uint32_t>(1), slave->count());
		string raw;
		cut_assert_true(master->get_counter_raw_for_test(lc_shard0, raw));		// the source keeps its own
		drop_rocksdb(master, wal_master_dir);
		drop_rocksdb(slave,  wal_slave_dir);
	}

	// Purge -> proof -> drop (E10, design 5.7.5). The marker goes only after the
	// proof; a leftover Merge keeps it (dropping it first removes the only guard).
	void test_live_count_purge_proves_before_it_drops_the_marker() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		for (int i = 0; i < 10; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "p" + boost::lexical_cast<string>(i), "v"));
		}
		cut_assert_equal_int(0, s->create_count_marker(1));
		for (int i = 0; i < 5; i++) {
			cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard0, 1));
			if (i == 2) { cut_assert_equal_int(0, s->flush_for_test()); }
		}
		cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard1, 3));

		// a Merge arriving between the compaction and the proof (the injected failure)
		storage_rocksdb::_test_hook_purge_before_proof = lc_inject_merge;
		string proof;
		const int bad = s->purge_count_namespace_and_prove(proof);
		storage_rocksdb::_test_hook_purge_before_proof = NULL;
		cut_assert_equal_int(-1, bad, cut_message("%s", proof.c_str()));
		cut_assert_true(proof.find("not_clean") != string::npos, cut_message("%s", proof.c_str()));
		cut_assert_true(s->has_count_marker(), cut_message("the marker was dropped without a proof"));
		struct stat st;
		const string verified = string(wal_master_dir) + "/" + storage_rocksdb::kCountPurgeVerifiedFile;
		cut_assert_true(stat(verified.c_str(), &st) != 0, cut_message("verified marker file written without a proof"));

		// the clean run
		cut_assert_equal_int(0, s->purge_count_namespace_and_prove(proof), cut_message("%s", proof.c_str()));
		cut_assert_true(proof.find("sst_merge_operands=0") != string::npos, cut_message("%s", proof.c_str()));
		cut_assert_true(proof.find("marker=dropped") != string::npos, cut_message("%s", proof.c_str()));
		cut_assert_false(s->has_count_marker());
		cut_assert_equal_int(0, stat(verified.c_str(), &st));
		string v;
		cut_assert_false(s->get_counter_raw_for_test(lc_shard0, v));
		cut_assert_false(s->get_counter_raw_for_test(lc_shard1, v));
		cppcut_assert_equal(static_cast<uint32_t>(10), s->count());
		drop_rocksdb_noremove(s);
		cut_assert_false(lc_has_family(lc_db_path(wal_master_dir), "__flare_count_v1"));
		s = make_rocksdb(wal_master_dir);
		cppcut_assert_equal(static_cast<uint32_t>(10), s->count());
		// a purge with nothing to purge and no marker is a verified no-op
		cut_assert_equal_int(0, s->purge_count_namespace_and_prove(proof), cut_message("%s", proof.c_str()));
		cut_assert_true(proof.find("marker=absent") != string::npos, cut_message("%s", proof.c_str()));
		drop_rocksdb(s, wal_master_dir);
	}
	// }}}


	// ---- rebuild catch-up: a lost WAL range is reported, a slice is bounded ----
	// {{{
	namespace {
		// A source whose WAL spans several archived files (a 1 MB total-WAL cap
		// makes the live file switch), `n` single-key batches of ~1 KB.
		storage_rocksdb* make_archiving_source(const char* dir, int n, vector<uint64_t>& seqs) {
			mkdir(dir, 0700);
			storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 10240);
			s->set_max_total_wal_size_mb(1);
			cut_assert_equal_int(0, s->open());
			const string value(1000, 'g');
			for (int i = 0; i < n; i++) {
				char k[32];
				snprintf(k, sizeof(k), "gap-%08d", i);
				cut_assert_equal_int(0, storage_set_string(s, k, value));
				seqs.push_back(s->get_latest_sequence_number());
			}
			usleep(500 * 1000);
			return s;
		}

		vector<string> archived_wal_files(const char* dir) {
			vector<string> files;
			const string a = string(dir) + "/flare.rocksdb/archive";
			DIR* d = opendir(a.c_str());
			if (d == NULL) {
				return files;
			}
			struct dirent* e;
			while ((e = readdir(d)) != NULL) {
				const string name = e->d_name;
				if (name.size() > 4 && name.substr(name.size() - 4) == ".log") {
					files.push_back(a + "/" + name);
				}
			}
			closedir(d);
			sort(files.begin(), files.end());
			return files;
		}
	}

	// A hole in the retained WAL (a middle file purged) is a lost range. The
	// read used to end at the hole and answer success with nothing, so the
	// receiver reported "no progress" and took a fresh snapshot again. Now
	// the read says purged: from a position before the hole (the hole is
	// reached mid-read, the slice fails whole) and from the last batch before
	// it (the hole is reached at once, nothing new at all).
	void test_wal_gap_is_reported_at_the_start_and_mid_range()
	{
		vector<uint64_t> seqs;
		storage_rocksdb* s = make_archiving_source(wal_master_dir, 12000, seqs);
		const vector<string> files = archived_wal_files(wal_master_dir);
		cut_assert_operator(files.size(), >=, (size_t)3, cut_message("%zu archived WAL files", files.size()));
		// control: the whole range reads before the hole is made
		vector<pair<uint64_t, rocksdb::WriteBatch> > all;
		cut_assert_equal_int(0, s->get_updates_since(seqs.front(), all, 0, 0, NULL, seqs.front()));
		cut_assert_equal_int((int)seqs.size() - 1, (int)all.size());
		// remove one archived file in the middle
		cut_assert_equal_int(0, unlink(files[files.size() / 2].c_str()));

		// mid-range: a read from before the hole fails whole, bounded or not
		vector<pair<uint64_t, rocksdb::WriteBatch> > u;
		bool more = false;
		const int mid_rc = s->get_updates_since(seqs.front(), u, 0, 0, &more, seqs.front());
		const size_t mid_kept = u.size();
		u.clear();
		const int mid_nomore_rc = s->get_updates_since(seqs.front(), u, 0, 0, NULL, seqs.front());
		u.clear();
		// the last batch before the hole: the first position that is purged from
		// the other side is found by bisection (purged for every position up to
		// the hole, served for every position after it)
		size_t lo = 0, hi = seqs.size() - 1;		// seqs[lo] purged, seqs[hi] served
		cut_assert_equal_int(storage_rocksdb::ERR_LSN_PURGED, s->get_updates_since(seqs[lo], u, 0, 0, NULL, seqs[lo]));
		u.clear();
		const int tail_rc = s->get_updates_since(seqs[hi - 1], u, 0, 0, NULL, seqs[hi - 1]);
		u.clear();
		while (hi - lo > 1) {
			const size_t m = lo + (hi - lo) / 2;
			const int rc = s->get_updates_since(seqs[m], u, 0, 0, NULL, seqs[m]);
			u.clear();
			if (rc == storage_rocksdb::ERR_LSN_PURGED) {
				lo = m;
			} else {
				hi = m;
			}
		}
		// seqs[lo] is the last batch before the hole: nothing is held after it
		const int start_rc = s->get_updates_since(seqs[lo], u, 0, 0, &more, seqs[lo]);
		const size_t start_kept = u.size();
		u.clear();
		// a bounded read that stops before the hole is not an error (control)
		const int bounded_rc = s->get_updates_since(seqs.front(), u, 4, 0, &more, seqs.front());
		const size_t bounded_n = u.size();
		const bool bounded_more = more;
		drop_rocksdb(s, wal_master_dir);

		cut_assert_equal_int(storage_rocksdb::ERR_LSN_PURGED, mid_rc);
		cut_assert_equal_int(0, (int)mid_kept);
		cut_assert_equal_int(storage_rocksdb::ERR_LSN_PURGED, mid_nomore_rc);
		cut_assert_equal_int(0, tail_rc);
		cut_assert_operator(lo, >, (size_t)0);
		cut_assert_operator(hi - lo, ==, (size_t)1);
		cut_assert_equal_int(storage_rocksdb::ERR_LSN_PURGED, start_rc);
		cut_assert_equal_int(0, (int)start_kept);
		cut_assert_equal_int(0, bounded_rc);
		cut_assert_equal_int(4, (int)bounded_n);
		cut_assert_true(bounded_more);
	}

	// A read that reaches the live tail while a writer appends ends the
	// iterator with TryAgain ("Create a new iterator to fetch the new tail"):
	// the log is complete up to there, so the slice is a success and the next
	// request starts from the new tail. It was failed as wal_read_error, and a
	// follower under a sustained write load went to `error` (wal-follow T1).
	void test_wal_read_at_the_live_tail_under_writes_is_not_a_failure()
	{
		vector<uint64_t> seqs;
		storage_rocksdb* s = make_archiving_source(wal_master_dir, 2000, seqs);
		std::atomic<bool> stop(false);
		std::thread writer([&]() {
			const string value(1000, 'w');
			for (int i = 0; !stop.load() && i < 200000; i++) {
				char k[32];
				snprintf(k, sizeof(k), "tail-%08d", i);
				storage_set_string(s, k, value);
			}
		});
		int bad = 0;
		int last_bad = 0;
		uint64_t pos = seqs.back();
		for (int i = 0; i < 3000; i++) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > u;
			bool more = false;
			const int rc = s->get_updates_since(pos, u, 0, 0, &more, pos);
			if (rc != 0) {
				bad++;
				last_bad = rc;
				continue;
			}
			if (!u.empty()) {
				pos = u.back().first + u.back().second.Count() - 1;
			}
		}
		stop.store(true);
		writer.join();
		drop_rocksdb(s, wal_master_dir);
		cut_assert_equal_int(0, bad, cut_message("last rc %d", last_bad));
	}

	// The same hole through the serving side: the answer is lsn_purged (the
	// metric true), never END with nothing, for a reader at the last batch
	// before the hole (the R2 case) and for one far behind it.
	void test_wal_gap_is_answered_lsn_purged_by_the_server()
	{
		vector<uint64_t> seqs;
		storage_rocksdb* s = make_archiving_source(wal_master_dir, 12000, seqs);
		const vector<string> files = archived_wal_files(wal_master_dir);
		cut_assert_operator(files.size(), >=, (size_t)3, cut_message("%zu archived WAL files", files.size()));
		cut_assert_equal_int(0, unlink(files[files.size() / 2].c_str()));
		const uint64_t purged_before = s->get_wal_sync_lsn_purged();

		string outs[2];
		for (int k = 0; k < 2; k++) {
			// k=0: far behind the hole; k=1: the last batch before it, found by bisection
			uint64_t from = seqs.front();
			if (k == 1) {
				size_t lo = 0, hi = seqs.size() - 1;
				while (hi - lo > 1) {
					const size_t m = lo + (hi - lo) / 2;
					vector<pair<uint64_t, rocksdb::WriteBatch> > u;
					const int rc = s->get_updates_since(seqs[m], u, 0, 0, NULL, seqs[m]);
					if (rc == storage_rocksdb::ERR_LSN_PURGED) {
						lo = m;
					} else {
						hi = m;
					}
				}
				from = seqs[lo];
			}
			char request[BUFSIZ];
			snprintf(request, sizeof(request), " %llu - - 0 0\r\n", (unsigned long long)from);
			shared_connection c(new connection_sstream(request));
			serving_sync_wal op(c, s);
			cut_assert_equal_int(0, op._parse_text_server_parameters());
			op._run_server();
			outs[k] = static_cast<connection_sstream*>(c.get())->get_output();
		}
		const uint64_t purged_after = s->get_wal_sync_lsn_purged();
		drop_rocksdb(s, wal_master_dir);

		for (int k = 0; k < 2; k++) {
			cut_assert_true(outs[k].find("lsn_purged") != string::npos, cut_message("%s", outs[k].c_str()));
			cut_assert_true(outs[k].find("END") == string::npos, cut_message("%s", outs[k].c_str()));
		}
		cut_assert_equal_int(2, (int)(purged_after - purged_before));
	}

	// The reconstruction asked for an unbounded slice, which built the whole
	// backlog in the source's memory (8.0 GB for a 9.4 GB backlog). A request
	// with no bound (a receiver older than the bounded catch-up), or with one
	// above the server's cap, is cut to the cap: the reply carries at most the
	// cap (plus the one batch that crosses it) and MORE.
	void test_unbounded_and_oversized_requests_are_capped_by_the_server()
	{
		cut_assert_equal_int((int)op_repl_sync_wal::kServerMaxSliceBytes, (int)op_repl_sync_wal::clamp_slice_bytes(0));
		cut_assert_equal_int((int)op_repl_sync_wal::kServerMaxSliceBytes, (int)op_repl_sync_wal::clamp_slice_bytes(op_repl_sync_wal::kServerMaxSliceBytes + 1));
		cut_assert_equal_int((int)op_repl_sync_wal::kServerMaxSliceBytes, (int)op_repl_sync_wal::clamp_slice_bytes(~(uint64_t)0));
		cut_assert_equal_int(4096, (int)op_repl_sync_wal::clamp_slice_bytes(4096));
		cut_assert_operator(op_repl_sync_wal::kCatchUpSliceBytes, <=, op_repl_sync_wal::kServerMaxSliceBytes);

		const uint64_t cap = 256 * 1024;
		op_repl_sync_wal::set_server_max_slice_bytes_for_test(cap);
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		const string value(1000, 'c');
		for (int i = 0; i < 2000; i++) {
			char k[32];
			snprintf(k, sizeof(k), "cap-%08d", i);
			cut_assert_equal_int(0, storage_set_string(m, k, value));
		}
		const char* requests[3] = {
			" %llu -\r\n",					// a receiver that predates the bounds
			" %llu - - 0 0\r\n",			// explicitly unbounded
			" %llu - - 0 1073741824\r\n",	// a bound far above the cap
		};
		string outs[3];
		for (int k = 0; k < 3; k++) {
			char request[BUFSIZ];
			snprintf(request, sizeof(request), requests[k], (unsigned long long)l0);
			shared_connection c(new connection_sstream(request));
			serving_sync_wal op(c, m);
			cut_assert_equal_int(0, op._parse_text_server_parameters());
			op._run_server();
			outs[k] = static_cast<connection_sstream*>(c.get())->get_output();
		}
		op_repl_sync_wal::set_server_max_slice_bytes_for_test(0);
		drop_rocksdb(m, wal_master_dir);

		for (int k = 0; k < 3; k++) {
			const vector<uint64_t> lsns = served_lsns(outs[k]);
			cut_assert_false(lsns.empty());
			// the reply holds the cap and the batch that crossed it, not the backlog
			cut_assert_operator(lsns.size(), <, (size_t)400);
			cut_assert_operator(outs[k].size(), <, (size_t)(cap + cap / 4));
			cut_assert_true(outs[k].find("\r\nMORE\r\n") != string::npos, cut_message("request %d", k));
		}
	}

	// A large backlog is served in bounded slices and a reader following them
	// reaches the exact target: every slice stays within its bound (plus the
	// batch that crosses it), the batches are contiguous across slices, the
	// last slice says there is no more, and the staged copy ends at the
	// source's position with every key.
	void test_catch_up_over_many_bounded_slices_reaches_the_exact_target()
	{
		const int n = 6000;
		const uint64_t bound = 256 * 1024;
		storage_rocksdb* src = make_rocksdb(wal_master_dir);
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		storage_set_string(src, "seed", "x");
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		storage_rocksdb* stg = live->open_staging("slices", false);
		cut_assert_not_null(stg);
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
		const string value(1000, 's');
		for (int i = 0; i < n; i++) {
			char k[32];
			snprintf(k, sizeof(k), "slice-%08d", i);
			cut_assert_equal_int(0, storage_set_string(src, k, value));
		}
		const uint64_t target = src->get_latest_sequence_number();

		size_t slices = 0, max_slice_bytes = 0, max_slice_batches = 0, total = 0;
		bool contiguous = true, ended_without_more = false;
		uint64_t cursor = l0;
		while (cursor < target) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			bool more = false;
			cut_assert_equal_int(0, src->get_updates_since(cursor, updates, 0, bound, &more, cursor));
			cut_assert_false(updates.empty());
			size_t bytes = 0;
			uint64_t expect = cursor + 1;
			for (size_t i = 0; i < updates.size(); i++) {
				bytes += updates[i].second.Data().size();
				contiguous = contiguous && updates[i].first == expect;
				expect = updates[i].first + updates[i].second.Count();
			}
			max_slice_bytes = std::max(max_slice_bytes, bytes);
			max_slice_batches = std::max(max_slice_batches, updates.size());
			total += updates.size();
			uint64_t ap = 0, sk = 0;
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			cut_assert_equal_int(0, stg->apply_wal_batches(epoch, "", updates, ap, sk, why));
			const uint64_t reached = stg->get_repl_last_lsn();
			cut_assert_operator(reached, >, cursor);
			cursor = reached;
			slices++;
			ended_without_more = !more;
		}
		const uint32_t items = stg->count();
		const uint64_t final_cursor = stg->get_repl_last_lsn();
		drop_rocksdb(src, wal_master_dir);
		drop_rocksdb(live, wal_slave_dir);

		cut_assert_true(contiguous);
		cut_assert_true(ended_without_more);
		cut_assert_operator(slices, >=, (size_t)20);
		// the bound is checked before each batch: at most the bound plus one batch
		cut_assert_operator(max_slice_bytes, <=, bound + 2 * 1024);
		cut_assert_operator(max_slice_batches, <, (size_t)n / 10);
		cut_assert_equal_int(n, (int)total);
		cut_assert_equal_int((int)target, (int)final_cursor);
		cut_assert_equal_int(n, (int)items);
	}

	// A slice stays within its bound, not within the bound plus the batch that
	// crosses it: the batch that would pass it waits for the next slice (MORE).
	// A first batch larger than the whole bound is sent alone and whole.
	void test_slice_stops_before_the_batch_that_would_pass_the_bound()
	{
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		const string small(100 * 1024, 's');
		for (int i = 0; i < 6; i++) {
			char k[16];
			snprintf(k, sizeof(k), "s-%d", i);
			cut_assert_equal_int(0, storage_set_string(m, k, small));
		}
		const string huge(600 * 1024, 'h');
		cut_assert_equal_int(0, storage_set_string(m, "huge", huge));
		cut_assert_equal_int(0, storage_set_string(m, "tail", "t"));
		const uint64_t bound = 250 * 1024;

		// the reference: every batch of the range in one unbounded read (the eight
		// writes and whatever metadata batches the storage wrote with them)
		vector<pair<uint64_t, rocksdb::WriteBatch> > all;
		bool all_more = false;
		cut_assert_equal_int(0, m->get_updates_since(l0, all, 0, 0, &all_more, l0));
		cut_assert_false(all_more);
		cut_assert_operator(all.size(), >=, (size_t)8);
		vector<uint64_t> seen;

		size_t max_multi = 0, huge_alone = 0, rounds = 0, total = 0;
		uint64_t cursor = l0;
		bool last_more = true;
		while (last_more && rounds < 50) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			bool more = false;
			cut_assert_equal_int(0, m->get_updates_since(cursor, updates, 0, bound, &more, cursor));
			cut_assert_false(updates.empty());
			size_t bytes = 0;
			for (size_t i = 0; i < updates.size(); i++) {
				bytes += updates[i].second.Data().size();
				seen.push_back(updates[i].first);
			}
			if (updates.size() > 1) {
				max_multi = std::max(max_multi, bytes);
			} else if (bytes > bound) {
				huge_alone++;
			}
			total += updates.size();
			cursor = updates.back().first + updates.back().second.Count() - 1;
			last_more = more;
			rounds++;
		}
		drop_rocksdb(m, wal_master_dir);
		cut_assert_false(last_more);
		// the slices together deliver exactly the reference batches, in order
		cut_assert_equal_int((int)all.size(), (int)total);
		for (size_t i = 0; i < all.size(); i++) {
			cut_assert_equal_int((int)all[i].first, (int)seen[i], cut_message("batch %d", (int)i));
		}
		// every slice of several batches is within the bound itself
		cut_assert_operator(max_multi, <=, (size_t)bound);
		cut_assert_equal_int(1, (int)huge_alone);
	}

	// A large batch is served by WAL, not refused: the configured
	// rocksdb_wal_max_batch_bytes (even absurdly small) does not make the
	// server answer batch_too_large; only the receiver's wire limit does. The
	// reply carries exactly the batches of the range.
	void test_server_serves_a_large_batch_whatever_the_configured_ceiling()
	{
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		cut_assert_equal_int(0, storage_set_string(m, "small", "v"));
		const string big(200 * 1024, 'b');
		cut_assert_equal_int(0, storage_set_string(m, "big", big));
		vector<pair<uint64_t, rocksdb::WriteBatch> > all;
		bool all_more = false;
		cut_assert_equal_int(0, m->get_updates_since(l0, all, 0, 0, &all_more, l0));
		cut_assert_operator(all.size(), >=, (size_t)2);

		const uint64_t ceilings[3] = { 100 * 1024, 0, 1024 * 1024 };
		for (int k = 0; k < 3; k++) {
			m->set_wal_max_batch_bytes(ceilings[k]);
			char request[BUFSIZ];
			snprintf(request, sizeof(request), " %llu - - 256 4194304\r\n", (unsigned long long)l0);
			shared_connection c(new connection_sstream(request));
			serving_sync_wal op(c, m);
			cut_assert_equal_int(0, op._parse_text_server_parameters());
			op._run_server();
			const string out = static_cast<connection_sstream*>(c.get())->get_output();
			cut_assert_true(out.find("batch_too_large") == string::npos, cut_message("case %d", k));
			cut_assert_equal_int((int)all.size(), (int)served_lsns(out).size(), cut_message("case %d", k));
		}
		drop_rocksdb(m, wal_master_dir);
	}

	// The hard ceiling the reader checks on the iterator's batch BEFORE it is
	// kept: a batch over it returns ERR_BATCH_TOO_LARGE with nothing kept.
	void test_reader_refuses_a_batch_over_the_hard_ceiling_before_keeping_it()
	{
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		cut_assert_equal_int(0, storage_set_string(m, "small", "v"));
		const string big(200 * 1024, 'b');
		cut_assert_equal_int(0, storage_set_string(m, "big", big));
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		storage_rocksdb::wal_read_stats st;
		bool more = false;
		cut_assert_equal_int(storage_rocksdb::ERR_BATCH_TOO_LARGE,
			m->get_updates_since(l0, updates, 0, 0, &more, l0, 100 * 1024, &st));
		cut_assert_true(updates.empty());
		cut_assert_operator(st.peak_held_bytes, >, (uint64_t)100 * 1024);
		// a ceiling above the batch keeps everything
		cut_assert_equal_int(0, m->get_updates_since(l0, updates, 0, 0, &more, l0, 1024 * 1024, &st));
		cut_assert_false(updates.empty());
		drop_rocksdb(m, wal_master_dir);
	}

	// Nothing is copied into the slice beyond the one batch in hand: over a
	// backlog of many small batches and several large ones, the bytes held at
	// once (kept + the batch the iterator materialised) never pass the slice
	// bound plus the largest single batch, and a slice that stops short of a
	// batch does not keep it.
	void test_slice_holds_at_most_the_bound_plus_one_batch()
	{
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		const string small(4 * 1024, 's');
		for (int i = 0; i < 60; i++) {
			char k[16];
			snprintf(k, sizeof(k), "s-%d", i);
			cut_assert_equal_int(0, storage_set_string(m, k, small));
			if (i % 15 == 7) {
				char kb[16];
				snprintf(kb, sizeof(kb), "b-%d", i);
				cut_assert_equal_int(0, storage_set_string(m, kb, string(800 * 1024, 'B')));
			}
		}
		const uint64_t bound = 256 * 1024;
		vector<pair<uint64_t, rocksdb::WriteBatch> > all;
		cut_assert_equal_int(0, m->get_updates_since(l0, all, 0, 0, NULL, l0));
		uint64_t largest = 0;
		for (size_t i = 0; i < all.size(); i++) {
			largest = std::max<uint64_t>(largest, all[i].second.Data().size());
		}
		cut_assert_operator(largest, >, (uint64_t)800 * 1024);

		uint64_t cursor = l0, max_peak = 0, max_kept = 0;
		size_t rounds = 0, total = 0;
		bool more = true;
		while (more && rounds < 200) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			storage_rocksdb::wal_read_stats st;
			cut_assert_equal_int(0, m->get_updates_since(cursor, updates, 0, bound, &more, cursor, 0, &st));
			cut_assert_false(updates.empty());
			uint64_t bytes = 0;
			for (size_t i = 0; i < updates.size(); i++) {
				bytes += updates[i].second.Data().size();
			}
			cut_assert_equal_int((int)bytes, (int)st.kept_bytes);
			max_kept = std::max(max_kept, st.kept_bytes);
			max_peak = std::max(max_peak, st.peak_held_bytes);
			total += updates.size();
			cursor = updates.back().first + updates.back().second.Count() - 1;
			rounds++;
		}
		drop_rocksdb(m, wal_master_dir);
		cut_assert_false(more);
		cut_assert_equal_int((int)all.size(), (int)total);
		// kept is within max(bound, one batch); held at once adds one batch at most
		cut_assert_operator(max_kept, <=, std::max<uint64_t>(bound, largest));
		cut_assert_operator(max_peak, <=, max_kept + largest);
		cut_assert_operator(max_peak, <=, bound + largest);
	}

	// The receiver's side of the same outcome: batch_too_large is a failed
	// slice (not success, nothing applied), non-strict as the rebuild reads it.
	void test_receiver_reads_batch_too_large_as_a_failed_slice()
	{
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		continue_replica_for_test(s, "p0-btl");
		const uint64_t before = s->get_repl_last_lsn();
		cut_assert_equal_int(op_repl_sync_wal::client_server_error,
			mismatch_result_for_test(s, "SERVER_ERROR batch_too_large 268435456\r\n"));
		cut_assert_equal_int((int)before, (int)s->get_repl_last_lsn());
		drop_rocksdb(s, wal_master_dir);
	}
	// }}}

	// {{{ durable live-key count, stage S2 (docs/durable-key-count-s2.md)
	//
	// There is no on/off flag: a node the operator ARMED builds its counter at the next
	// open (the blocking Stage 1 backfill) and from then on every counted write emits
	// its delta in the same WriteBatch. "kill" in these tests = the storage handle
	// dropped without the clean-shutdown record, so the next open cannot use the record
	// and the only exact source besides a scan is the counter.
	namespace {
		const char* const dc_token = "v1:2:7:abc123";
		const char dc_src_dir[] = "tmp_dc_src";

		void dc_kill(storage_rocksdb*& s) {
			s->set_count_record_on_close_for_test(false);
			drop_rocksdb_noremove(s);
		}

		// the number of live keys by a full iteration: the audit every test compares with
		uint64_t dc_scan(storage_rocksdb* s) {
			uint64_t n = 0;
			string k;
			s->iter_begin();
			while (s->iter_next(k) == storage::iteration_continue) {
				n++;
			}
			s->iter_end();
			return n;
		}

		// counter == scan == count(), and the counter state is the one this copy wrote
		void dc_assert_exact(storage_rocksdb* s, const string& what) {
			uint64_t n = 0;
			cut_assert_equal_int(0, s->read_live_counter_for_test(n), cut_message("%s: the counter is not exact", what.c_str()));
			cppcut_assert_equal(dc_scan(s), n, cut_message("%s: counter != scan", what.c_str()));
			cppcut_assert_equal(static_cast<uint32_t>(n), s->count(), cut_message("%s: count() != counter", what.c_str()));
		}

		void dc_arm(storage_rocksdb* s) {
			string r;
			cut_assert_equal_int(0, s->durable_count_arm(dc_token, r));
			cut_assert_equal_string("armed", r.c_str());
		}

		// an armed, ready, EMPTY copy: open, arm, reopen (the seed makes it ready)
		storage_rocksdb* dc_ready(const char* dir) {
			storage_rocksdb* s = make_rocksdb(dir);
			if (!s->durable_count_armed()) {
				dc_arm(s);
				cut_assert_false(s->durable_count_on());
				drop_rocksdb_noremove(s);
				s = make_rocksdb(dir);
			}
			cut_assert_true(s->durable_count_on());
			return s;
		}

		// kill, reopen: the reopen must read the counter (no scan) and the counter must be exact
		storage_rocksdb* dc_kill_reopen_exact(storage_rocksdb*& s, const char* dir, const string& what) {
			dc_kill(s);
			s = make_rocksdb(dir);
			cut_assert_true(s->durable_count_on(), cut_message("%s: not ready after the reopen", what.c_str()));
			cppcut_assert_equal(static_cast<uint64_t>(0), s->live_count_scans_for_test(), cut_message("%s: the open scanned", what.c_str()));
			dc_assert_exact(s, what);
			return s;
		}

		int dc_set(storage* s, const string& key, const string& value, int behavior = 0, time_t expire = 0, uint64_t version = 0) {
			storage::entry e;
			e.key = key;
			e.flag = 0;
			e.expire = expire;
			e.version = version;
			e.size = value.size();
			shared_byte data(new uint8_t[value.size()]);
			memcpy(data.get(), value.data(), value.size());
			e.data = data;
			storage::result r;
			return s->set(e, r, behavior);
		}

		storage::result dc_set_r(storage* s, const string& key, const string& value, int behavior, uint64_t version = 0) {
			storage::entry e;
			e.key = key;
			e.flag = 0;
			e.expire = 0;
			e.version = version;
			e.size = value.size();
			shared_byte data(new uint8_t[value.size()]);
			memcpy(data.get(), value.data(), value.size());
			e.data = data;
			storage::result r = storage::result_none;
			s->set(e, r, behavior);
			return r;
		}

		string dc_k(int i) { return "dk" + boost::lexical_cast<string>(i); }

		// the changes a source made since `from`, as the follower fetches them
		vector<pair<uint64_t, rocksdb::WriteBatch> > dc_updates(storage_rocksdb* src, uint64_t from) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > u;
			cut_assert_equal_int(0, src->get_updates_since(from + 1, u));
			vector<pair<uint64_t, rocksdb::WriteBatch> > out;
			for (size_t i = 0; i < u.size(); i++) {
				if (u[i].first > from) {
					out.push_back(u[i]);
				}
			}
			return out;
		}

		// a source with `n` keys and counters on (armed, ready), its changes since the start returned
		uint64_t dc_workload(storage_rocksdb* src, int n) {
			const uint64_t from = src->get_latest_sequence_number();
			for (int i = 0; i < n; i++) {
				cut_assert_equal_int(0, dc_set(src, dc_k(i), "v"));
			}
			for (int i = 0; i < n; i += 3) {
				cut_assert_equal_int(0, storage_remove_key(src, dc_k(i)));
			}
			for (int i = 1; i < n; i += 5) {
				cut_assert_equal_int(0, dc_set(src, dc_k(i), "w"));		// overwrite: no delta
			}
			return from;
		}
	}

	// Stage 1 (the blocking backfill, once): an old copy (no counter) on an armed node is
	// scanned at the open, becomes ready, and every later open — also after a kill — reads the counter.
	void test_durable_count_stage1_backfill_then_a_kill_reads_the_counter() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);			// an old copy: keys, no counter
		for (int i = 0; i < 400; i++) {
			cut_assert_equal_int(0, dc_set(s, dc_k(i), "v"));
		}
		for (int i = 0; i < 400; i += 4) {
			cut_assert_equal_int(0, storage_remove_key(s, dc_k(i)));
		}
		cut_assert_false(s->durable_count_on());
		cppcut_assert_equal(string("off"), s->durable_count_state());
		uint64_t n = 0;
		cut_assert_equal_int(1, s->read_live_counter_for_test(n));	// no state
		dc_arm(s);
		cppcut_assert_equal(string("armed"), s->durable_count_state());
		dc_kill(s);

		s = make_rocksdb(wal_master_dir);								// the backfill: one scan, then ready
		cppcut_assert_equal(static_cast<uint64_t>(1), s->live_count_scans_for_test());
		cut_assert_true(s->durable_count_on());
		cut_assert_true(s->count_exact());
		cppcut_assert_equal(string("ready"), s->durable_count_state());
		cut_assert_true(s->has_count_marker(), cut_message("the marker family must exist before the first emission"));
		cppcut_assert_equal(static_cast<uint32_t>(300), s->count());
		dc_assert_exact(s, "after the backfill");

		// writes after the backfill carry their delta; kill; the open reads the counter
		for (int i = 400; i < 450; i++) {
			cut_assert_equal_int(0, dc_set(s, dc_k(i), "v"));
		}
		cut_assert_equal_int(0, storage_remove_key(s, dc_k(1)));
		cppcut_assert_equal(static_cast<uint64_t>(51), s->live_count_emitted());
		dc_kill_reopen_exact(s, wal_master_dir, "kill after the backfill");
		cppcut_assert_equal(static_cast<uint32_t>(349), s->count());
		// the marker survives and a later clean reopen keeps it
		cut_assert_true(s->has_count_marker());
		drop_rocksdb_noremove(s);
		cut_assert_true(lc_has_family(lc_db_path(wal_master_dir), "__flare_count_v1"));
		{
			// an emitting copy requires count_cap 2 of whatever opens it: an S1 binary (cap 1) refuses it
			// instead of writing counted keys without their deltas
			rocksdb::DB* db = NULL;
			vector<rocksdb::ColumnFamilyHandle*> h;
			vector<string> names = lc_families(lc_db_path(wal_master_dir));
			cut_assert_true(lc_raw_open(lc_db_path(wal_master_dir), names, &db, h).ok());
			string row;
			for (size_t i = 0; i < names.size(); i++) {
				if (names[i] == "__flare_count_v1") {
					cut_assert_true(db->Get(rocksdb::ReadOptions(), h[i], "required_cap", &row).ok());
				}
			}
			lc_raw_close(db, h);
			cppcut_assert_equal(string("2"), row);
			cut_assert_false(live_count::reader_may_open(1, 2));
			cut_assert_true(live_count::reader_may_open(live_count::kCountCap, 2));
		}
		s = make_rocksdb(wal_master_dir);
		cppcut_assert_equal(static_cast<uint64_t>(0), s->live_count_scans_for_test());
		dc_assert_exact(s, "clean reopen");
		drop_rocksdb(s, wal_master_dir);
	}

	void test_durable_count_empty_armed_copy_is_ready_without_a_scan_of_data() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		cppcut_assert_equal(static_cast<uint32_t>(0), s->count());
		dc_assert_exact(s, "empty");
		cut_assert_true(s->count_exact());
		drop_rocksdb(s, wal_master_dir);
	}

	// Every local write path of design 5.2, each followed by a kill and a reopen that must read an exact counter.
	void test_durable_count_every_local_write_path_is_exact_after_a_kill() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		s->set_lazy_expiry_delete(true);
		const char* const d = wal_master_dir;
		uint64_t emitted = s->live_count_emitted();
		const time_t now = stats_object->get_timestamp();

		// set creating and overwriting
		for (int i = 0; i < 60; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		cppcut_assert_equal(emitted + 60, s->live_count_emitted(), cut_message("a creating set must emit"));
		emitted = s->live_count_emitted();
		for (int i = 0; i < 20; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "w")); }
		cppcut_assert_equal(emitted, s->live_count_emitted(), cut_message("an overwrite must emit nothing"));
		dc_kill_reopen_exact(s, d, "set/overwrite");
		s->set_lazy_expiry_delete(true);
		cppcut_assert_equal(static_cast<uint32_t>(60), s->count());

		// add (new, existing), replace (existing, absent), cas, append, prepend, touch, incr, decr
		cut_assert_equal_int(storage::result_stored, dc_set_r(s, "add-new", "1", storage::behavior_add));
		cut_assert_equal_int(storage::result_not_stored, dc_set_r(s, "add-new", "2", storage::behavior_add));
		cut_assert_equal_int(storage::result_stored, dc_set_r(s, "add-new", "3", storage::behavior_replace));
		cut_assert_equal_int(storage::result_not_stored, dc_set_r(s, "replace-absent", "3", storage::behavior_replace));
		cut_assert_equal_int(storage::result_stored, dc_set_r(s, "add-new", "ab", storage::behavior_append));
		cut_assert_equal_int(storage::result_stored, dc_set_r(s, "add-new", "pre", storage::behavior_prepend));
		cut_assert_equal_int(storage::result_touched, dc_set_r(s, "add-new", "", storage::behavior_touch));
		{
			storage::entry e; e.key = "add-new"; storage::result r;
			cut_assert_equal_int(0, s->get(e, r, 0));
			cut_assert_equal_int(storage::result_stored, dc_set_r(s, "add-new", "cas", storage::behavior_cas, e.version));
		}
		cut_assert_equal_int(0, dc_set(s, "counter", "10"));
		{
			storage::entry e; e.key = "counter"; storage::result r;
			cut_assert_equal_int(0, s->incr(e, 5, r, true, 0));
			cut_assert_equal_int(0, s->incr(e, 2, r, false, 0));
		}
		dc_kill_reopen_exact(s, d, "add/replace/cas/append/prepend/touch/incr");
		s->set_lazy_expiry_delete(true);
		cppcut_assert_equal(static_cast<uint32_t>(62), s->count());

		// remove (present, absent)
		for (int i = 0; i < 10; i++) { cut_assert_equal_int(0, storage_remove_key(s, dc_k(i))); }
		emitted = s->live_count_emitted();
		cut_assert_equal_int(0, storage_remove_key(s, "never-there"));
		cppcut_assert_equal(emitted, s->live_count_emitted(), cut_message("removing an absent key must emit nothing"));
		dc_kill_reopen_exact(s, d, "remove");
		s->set_lazy_expiry_delete(true);
		cppcut_assert_equal(static_cast<uint32_t>(52), s->count());

		// expiry on get (lazy delete) and the reaper
		cut_assert_equal_int(0, dc_set(s, "exp-get", "v", 0, 1));
		cut_assert_equal_int(0, dc_set(s, "exp-reap1", "v", 0, now - 10));
		cut_assert_equal_int(0, dc_set(s, "exp-reap2", "v", 0, now - 10));
		cut_assert_equal_int(0, dc_set(s, "exp-future", "v", 0, now + 1000));
		string out;
		cut_assert_equal_int(-1, storage_get_string(s, "exp-get", out));		// removes it
		uint32_t scanned = 0, reaped = 0;
		bool more = true;
		string last;
		cut_assert_equal_int(0, s->reap_expired(now, 1000, "", last, more, scanned, reaped));
		cppcut_assert_equal(static_cast<uint32_t>(2), reaped);
		dc_kill_reopen_exact(s, d, "expiry on get and the reaper");
		s->set_lazy_expiry_delete(true);
		cppcut_assert_equal(static_cast<uint32_t>(53), s->count());

		// truncate (flush_all): chunked deletes with their Merge(-n)
		for (int i = 100; i < 2500; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		cut_assert_equal_int(0, s->truncate(0));
		dc_assert_exact(s, "after truncate");
		cppcut_assert_equal(static_cast<uint32_t>(0), s->count());
		dc_kill_reopen_exact(s, d, "truncate");
		cppcut_assert_equal(static_cast<uint32_t>(0), s->count());
		drop_rocksdb(s, d);
	}

	// A kill between the chunks of a truncate leaves an exact counter (each chunk is atomic with its Merge).
	void test_durable_count_truncate_killed_between_chunks() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		for (int i = 0; i < 3500; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		setenv("FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS", "2", 1);
		const int r = s->truncate(0);
		unsetenv("FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS");
		cut_assert_equal_int(-1, r);
		// two chunks of 1000 went; the rest is still there
		uint64_t n = 0;
		cut_assert_equal_int(0, s->read_live_counter_for_test(n));
		cppcut_assert_equal(dc_scan(s), n);
		cut_assert_true(n > 0 && n < 3500, cut_message("n=%llu", (unsigned long long)n));
		dc_kill_reopen_exact(s, wal_master_dir, "truncate killed between chunks");
		drop_rocksdb(s, wal_master_dir);
	}

	// The forwarded and replicated paths of a node whose counter is on: the source's deltas
	// are not trusted (they are stripped), this node adds its own, and the counter is exact after a kill.
	void test_durable_count_replicated_paths_are_exact_after_a_kill() {
		for (int path = 0; path < 5; path++) {
			storage_rocksdb* src = dc_ready(dc_src_dir);
			const string epoch = src->get_source_epoch();
			const uint64_t from = dc_workload(src, 90);
			vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(src, from);
			cut_assert_true(!ups.empty());

			storage_rocksdb* r = dc_ready(wal_slave_dir);
			cut_assert_equal_int(0, dc_set(r, "local-extra", "x"));		// a replica with a key the source never had
			cut_assert_equal_int(0, dc_set(r, dc_k(3), "pre"));			// and one the source also writes
			const string inc = r->get_incarnation();
			const string repoch = r->get_source_epoch();
			const uint64_t em0 = r->live_count_emitted();
			uint64_t cursor = 0;
			if (path == 2 || path == 3) {
				cut_assert_equal_int(0, r->set_repl_last_lsn(from));		// the follower continues where it stopped
			}
			for (size_t i = 0; i < ups.size(); i++) {
				uint64_t a = 0, k = 0;
				storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
				switch (path) {
				case 0: cut_assert_equal_int(0, r->apply_batch(ups[i].second)); break;
				case 1: cut_assert_equal_int(0, r->apply_batch_with_lsn(ups[i].second, ups[i].first)); break;
				case 2: cut_assert_equal_int(0, r->apply_wal_batch(repoch, inc, ups[i].first, ups[i].second, a, k, why)); break;
				case 3: {
					vector<pair<uint64_t, rocksdb::WriteBatch> > one;
					one.push_back(ups[i]);
					cut_assert_equal_int(0, r->apply_wal_batches(repoch, inc, one, a, k, why));
					break;
				}
				case 4: {
					// the snapshot tail: rewritten (the source's counter and metadata dropped), then applied
					rocksdb::WriteBatch rewritten;
					string w;
					cut_assert_equal_int(0, r->rewrite_snapshot_tail_batch(ups[i].second, rewritten, w), cut_message("%s", w.c_str()));
					cut_assert_equal_int(0, r->apply_batch_with_lsn(rewritten, ups[i].first));
					break;
				}
				}
				cursor = ups[i].first;
			}
			(void)cursor;
			(void)epoch;
			cut_assert_true(r->live_count_emitted() > em0, cut_message("path %d: the receiver emitted nothing", path));
			// the receiver's counter is its own: it counts local-extra, which the source never had
			uint64_t n = 0;
			cut_assert_equal_int(0, r->read_live_counter_for_test(n));
			cppcut_assert_equal(dc_scan(r), n, cut_message("path %d: counter != scan", path));
			cut_assert_true(n != dc_scan(src), cut_message("path %d: the receiver's key set must differ from the source's", path));
			dc_kill_reopen_exact(r, wal_slave_dir, "replicated path " + boost::lexical_cast<string>(path));
			cut_assert_equal_int(0, dc_set(r, "after", "y"));
			dc_kill_reopen_exact(r, wal_slave_dir, "replicated path then a local write " + boost::lexical_cast<string>(path));
			drop_rocksdb(r, wal_slave_dir);
			drop_rocksdb(src, dc_src_dir);
		}
	}

	// A forwarded change (create, overwrite, delete of a present key, delete of an absent one).
	void test_durable_count_forwarded_changes_are_exact_after_a_kill() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		const string e0 = s->get_source_epoch();
		const string inc = s->get_incarnation();
		uint64_t label = 900000;
		for (int i = 0; i < 40; i++) {
			storage::entry e;
			e.key = dc_k(i); e.flag = 0; e.expire = 0; e.version = 0; e.size = 1;
			shared_byte data(new uint8_t[1]); data.get()[0] = 'v'; e.data = data;
			cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, label++, e, false));
		}
		for (int i = 0; i < 40; i += 2) {
			storage::entry e;
			e.key = dc_k(i); e.flag = 0; e.expire = 0; e.version = 0; e.size = 1;
			shared_byte data(new uint8_t[1]); data.get()[0] = 'w'; e.data = data;
			cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, label++, e, false));	// overwrite
		}
		for (int i = 0; i < 40; i += 4) {
			storage::entry e; e.key = dc_k(i); e.version = 0;
			cut_assert_equal_int(storage_rocksdb::apply_applied, s->apply_forwarded_change(e0, inc, label++, e, true));
		}
		{
			storage::entry e; e.key = "absent"; e.version = 0;
			s->apply_forwarded_change(e0, inc, label++, e, true);		// a tombstone of a key that was never there
		}
		cppcut_assert_equal(static_cast<uint32_t>(30), s->count());
		dc_kill_reopen_exact(s, wal_master_dir, "forwarded changes");
		cppcut_assert_equal(static_cast<uint32_t>(30), s->count());
		drop_rocksdb(s, wal_master_dir);
	}

	// A raw batch from an emitting source into a node with NO counter (S1 behaviour on
	// the receive side: strip, never emit) and into a ready node: neither takes the source's counter.
	void test_durable_count_receiver_never_imports_the_source_counter() {
		for (int armed = 0; armed < 2; armed++) {
			storage_rocksdb* src = dc_ready(dc_src_dir);
			cut_assert_equal_int(0, src->merge_counter_for_test("__flare_live_count_3", 5000));		// a counter that is plainly wrong
			const uint64_t from = dc_workload(src, 50);
			vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(src, from);
			storage_rocksdb* r = armed ? dc_ready(wal_slave_dir) : make_rocksdb(wal_slave_dir);
			for (size_t i = 0; i < ups.size(); i++) {
				cut_assert_equal_int(0, r->apply_batch_with_lsn(ups[i].second, ups[i].first));
			}
			cppcut_assert_equal(static_cast<uint32_t>(dc_scan(src)), r->count());
			if (armed) {
				dc_assert_exact(r, "armed receiver");
				cut_assert_true(r->count_ops_stripped() > 0);
			} else {
				uint64_t n = 0;
				cut_assert_equal_int(1, r->read_live_counter_for_test(n), cut_message("an unarmed receiver took a counter from a batch"));
				cut_assert_false(r->durable_count_on());
				cppcut_assert_equal(static_cast<uint64_t>(0), r->live_count_emitted());
			}
			drop_rocksdb(r, wal_slave_dir);
			drop_rocksdb(src, dc_src_dir);
		}
	}

	// Rolling skew: an S1-style reader (never armed: it strips, it does not emit) follows an
	// emitting master through the WAL follower and stays exact; so does it after a kill.
	void test_durable_count_rolling_skew_unarmed_follower_of_an_emitting_master() {
		storage_rocksdb* master = dc_ready(wal_master_dir);
		storage_rocksdb* rep = make_rocksdb(wal_slave_dir);
		const string epoch = rep->get_source_epoch();
		const string inc = rep->get_incarnation();
		const uint64_t from = dc_workload(master, 120);
		vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(master, from);
		cut_assert_equal_int(0, rep->set_repl_last_lsn(from));
		uint64_t a = 0, k = 0;
		storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
		cut_assert_equal_int(0, rep->apply_wal_batches(epoch, inc, ups, a, k, why));
		cppcut_assert_equal(static_cast<uint32_t>(dc_scan(master)), rep->count());
		cppcut_assert_equal(static_cast<uint64_t>(0), rep->live_count_emitted());
		dc_kill(rep);
		rep = make_rocksdb(wal_slave_dir);
		cppcut_assert_equal(static_cast<uint32_t>(dc_scan(master)), rep->count());
		cppcut_assert_equal(dc_scan(rep), static_cast<uint64_t>(rep->count()));
		drop_rocksdb(rep, wal_slave_dir);
		drop_rocksdb(master, wal_master_dir);
	}

	// The open fault matrix (design 5.3): a counter that is malformed, incomplete, poisoned, overflowed,
	// negative or that names another copy/format is never reported as the count; the open scans and repairs it.
	void test_durable_count_open_fault_matrix() {
		struct fault { const char* name; bool is_fault; };
		const fault cases[] = {
			{"shard of 3 bytes", true}, {"missing shard", true}, {"poisoned shard", true},
			{"overflowed total", true}, {"negative total", true},
			{"state of another copy", false}, {"state with another shard count", false}, {"state backfilling", false},
		};
		for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
			storage_rocksdb* s = dc_ready(wal_master_dir);
			for (int i = 0; i < 70; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
			const string own_state = storage_rocksdb::live_count_state_for(s->get_copy_id());
			dc_kill(s);
			{
				rocksdb::DB* db = NULL;
				vector<rocksdb::ColumnFamilyHandle*> h;
				vector<string> names = lc_families(lc_db_path(wal_master_dir));
				cut_assert_equal_int(0, lc_raw_open(lc_db_path(wal_master_dir), names, &db, h).ok() ? 0 : 1);
				rocksdb::WriteOptions wo;
				wo.sync = true;
				size_t def = 0;
				for (size_t i = 0; i < names.size(); i++) { if (names[i] == "default") def = i; }
				rocksdb::ColumnFamilyHandle* d = h[def];
				string v;
				switch (c) {
				case 0: db->Put(wo, d, "__flare_live_count_3", "abc"); break;
				case 1: db->Delete(wo, d, "__flare_live_count_5"); break;
				case 2: live_count::put_le64(live_count::kPoison, &v); db->Put(wo, d, "__flare_live_count_2", v); break;
				case 3: live_count::put_le64(static_cast<int64_t>(1) << 62, &v); db->Put(wo, d, "__flare_live_count_0", v); db->Put(wo, d, "__flare_live_count_1", v); break;
				case 4: live_count::put_le64(-1000, &v); db->Put(wo, d, "__flare_live_count_0", v); break;
				case 5: db->Put(wo, d, lc_state, "ready:v1:16:another-copy"); break;
				case 6: db->Put(wo, d, lc_state, "ready:v1:8:" + own_state.substr(string("ready:v1:16:").size())); break;
				case 7: db->Put(wo, d, lc_state, "backfilling:v1:16:x:0"); break;
				}
				lc_raw_close(db, h);
			}
			s = make_rocksdb(wal_master_dir);
			cppcut_assert_equal(static_cast<uint64_t>(1), s->live_count_scans_for_test(), cut_message("%s: no scan", cases[c].name));
			cppcut_assert_equal(static_cast<uint64_t>(cases[c].is_fault ? 1 : 0), s->live_count_faults(), cut_message("%s: fault count", cases[c].name));
			cppcut_assert_equal(static_cast<uint32_t>(70), s->count(), cut_message("%s: the corrupt value was reported", cases[c].name));
			cut_assert_true(s->count_exact());
			cut_assert_true(s->durable_count_on(), cut_message("%s: the counter was not rewritten", cases[c].name));
			dc_assert_exact(s, cases[c].name);
			// repaired: the next open (after a kill) reads it
			dc_kill_reopen_exact(s, wal_master_dir, string(cases[c].name) + " repaired");
			cppcut_assert_equal(static_cast<uint32_t>(70), s->count());
			drop_rocksdb(s, wal_master_dir);
		}
	}

	// A node nobody armed has no counter and emits nothing; a counter it finds that it did not build is removed.
	void test_durable_count_unarmed_node_does_not_keep_or_emit_a_counter() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		for (int i = 0; i < 30; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		cppcut_assert_equal(static_cast<uint64_t>(0), s->live_count_emitted());
		cut_assert_false(s->has_count_marker());
		cut_assert_equal_int(0, s->merge_counter_for_test(lc_shard0, 7));
		cut_assert_equal_int(0, s->put_raw_for_test(lc_state, "ready:v1:16:someone-else"));
		dc_kill(s);
		s = make_rocksdb(wal_master_dir);			// a foreign state, not armed: scan, then the namespace goes
		cppcut_assert_equal(static_cast<uint32_t>(30), s->count());
		string raw;
		cut_assert_false(s->get_counter_raw_for_test(lc_state, raw));
		cut_assert_false(s->get_counter_raw_for_test(lc_shard0, raw));
		cut_assert_false(s->durable_count_on());
		drop_rocksdb(s, wal_master_dir);
	}

	// The gate side of the node: a token below this binary's floor, a malformed token or a staging copy
	// never arms; disarm stops emission at once (state absent) and the next open scans.
	void test_durable_count_arm_needs_a_token_and_disarm_stops_emission() {
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		string r;
		cut_assert_equal_int(-1, s->durable_count_arm("", r));
		cppcut_assert_equal(string("refused:token"), r);
		cut_assert_equal_int(-1, s->durable_count_arm("v2:1:1:x", r));
		cppcut_assert_equal(string("refused:token"), r);
		cut_assert_equal_int(-1, s->durable_count_arm("v1:0:1:x", r));
		cppcut_assert_equal(string("refused:floor"), r);
		cut_assert_equal_int(-1, s->durable_count_arm("v1:1:1:x", r));		// an S1 floor: S1 readers cannot open an emitting copy
		cppcut_assert_equal(string("refused:floor"), r);
		cut_assert_false(s->durable_count_armed());
		cut_assert_equal_int(0, s->durable_count_arm(dc_token, r));
		cppcut_assert_equal(string("armed"), r);
		cut_assert_equal_int(0, s->durable_count_arm(dc_token, r));
		cppcut_assert_equal(string("already"), r);
		cut_assert_true(s->durable_count_armed());
		// the permission survives a restart
		drop_rocksdb_noremove(s);
		s = make_rocksdb(wal_master_dir);
		cut_assert_true(s->durable_count_armed());
		cut_assert_true(s->durable_count_on());			// armed, empty: ready at once
		for (int i = 0; i < 25; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		cut_assert_equal_int(0, s->durable_count_disarm(r));
		cppcut_assert_equal(string("disarmed"), r);
		cut_assert_false(s->durable_count_on());
		cppcut_assert_equal(string("off"), s->durable_count_state());
		string raw;
		cut_assert_false(s->get_counter_raw_for_test(lc_state, raw));
		cut_assert_false(s->get_counter_raw_for_test(lc_shard0, raw));
		const uint64_t em = s->live_count_emitted();
		cut_assert_equal_int(0, dc_set(s, "after-disarm", "v"));
		cppcut_assert_equal(em, s->live_count_emitted());
		dc_kill(s);
		s = make_rocksdb(wal_master_dir);
		cut_assert_false(s->durable_count_armed());
		cut_assert_false(s->durable_count_on());
		cppcut_assert_equal(static_cast<uint32_t>(26), s->count());		// scanned (no counter, no record)
		cut_assert_true(s->has_count_marker());						// the marker stays until the purge proof
		drop_rocksdb(s, wal_master_dir);
	}

	// A checkpoint of an emitting node into an armed node: the receiver's counter is its own, built from
	// its own scan, not the source's (which is made wrong on purpose). An unarmed receiver keeps none.
	void test_durable_count_swap_in_writes_the_receivers_own_counter() {
		for (int armed = 0; armed < 2; armed++) {
			storage_rocksdb* master = dc_ready(wal_master_dir);
			for (int i = 0; i < 80; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			cut_assert_equal_int(0, master->merge_counter_for_test(lc_shard1, 12345));		// the source's counter is wrong
			storage_rocksdb* slave = armed ? dc_ready(wal_slave_dir) : make_rocksdb(wal_slave_dir);
			cut_assert_equal_int(0, dc_set(slave, "old-local", "x"));
			string cp_path;
			uint64_t cp_seq = 0;
			cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
			string staging;
			cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
			cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
			cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
			cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq));
			cppcut_assert_equal(static_cast<uint32_t>(80), slave->count());
			if (armed) {
				cut_assert_true(slave->durable_count_on());
				dc_assert_exact(slave, "swap-in");			// 80, not 80 + 12345
				dc_kill_reopen_exact(slave, wal_slave_dir, "swap-in then kill");
			} else {
				cut_assert_false(slave->durable_count_on());
				lc_assert_no_counter(slave);
			}
			cppcut_assert_equal(static_cast<uint32_t>(80), slave->count());
			drop_rocksdb(slave, wal_slave_dir);
			drop_rocksdb(master, wal_master_dir);
		}
	}

	// receive a checkpoint of `master` into `slave` the way the snapshot receivers do, passing the count the source
	// states (read_checkpoint_count) after `tweak`; returns the scans the swap ran
	uint64_t dc_swap_carried(storage_rocksdb* master, storage_rocksdb* slave, int64_t (*pick)(int64_t stated, bool ok)) {
		string cp_path;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		uint64_t stated = 0;
		const bool ok = master->read_checkpoint_count(cp_path, stated) == 0;
		string staging;
		cut_assert_equal_int(0, slave->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_dir_flat(cp_path, staging));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		const uint64_t scans0 = slave->live_count_scans_for_test();
		cut_assert_equal_int(0, slave->swap_in_snapshot(staging, cp_seq, false, false, string(), pick(static_cast<int64_t>(stated), ok)));
		return slave->live_count_scans_for_test() - scans0;
	}
	static int64_t dc_pick_stated(int64_t stated, bool ok) { return ok ? stated : -1; }
	static int64_t dc_pick_none(int64_t, bool) { return -1; }
	static int64_t dc_pick_wrong(int64_t stated, bool) { return stated + 1; }

	// The count carried with a snapshot replaces the receiver's full key scan: used and equal to a scan, for an armed and
	// an unarmed receiver; the repl_tombstones scan of the received (and dropped) metadata family is not run either.
	void test_snapshot_carried_count_replaces_the_scan() {
		for (int armed = 0; armed < 2; armed++) {
			storage_rocksdb* master = dc_ready(wal_master_dir);
			for (int i = 0; i < 80; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			cut_assert_equal_int(0, storage_remove_key(master, dc_k(3)));
			storage_rocksdb* slave = armed ? dc_ready(wal_slave_dir) : make_rocksdb(wal_slave_dir);
			cut_assert_equal_int(0, dc_set(slave, "old-local", "x"));
			cppcut_assert_equal(static_cast<uint64_t>(0), dc_swap_carried(master, slave, dc_pick_stated), cut_message("armed=%d: the swap scanned", armed));
			cppcut_assert_equal(static_cast<uint32_t>(79), slave->count());
			cut_assert_true(slave->count_is_exact_for_test());
			cppcut_assert_equal(static_cast<uint64_t>(0), slave->get_repl_tombstones());
			if (armed) {
				cut_assert_true(slave->durable_count_on());
				dc_assert_exact(slave, "carried count");
				dc_kill_reopen_exact(slave, wal_slave_dir, "carried count then kill");
			} else {
				lc_assert_no_counter(slave);
			}
			cppcut_assert_equal(static_cast<uint32_t>(79), slave->count());
			// equal to a scan
			cppcut_assert_equal(dc_scan(slave), static_cast<uint64_t>(slave->count()));
			drop_rocksdb(slave, wal_slave_dir);
			drop_rocksdb(master, wal_master_dir);
		}
	}

	// No count sent (an older source) or one the checkpoint does not confirm: the receiver scans, and is exact.
	void test_snapshot_without_or_with_a_wrong_carried_count_scans() {
		for (int mode = 0; mode < 2; mode++) {
			storage_rocksdb* master = dc_ready(wal_master_dir);
			for (int i = 0; i < 40; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
			const uint64_t scans = dc_swap_carried(master, slave, mode == 0 ? dc_pick_none : dc_pick_wrong);
			cppcut_assert_equal(static_cast<uint64_t>(1), scans, cut_message("mode %d: no scan", mode));
			cppcut_assert_equal(static_cast<uint32_t>(40), slave->count());
			cut_assert_true(slave->count_is_exact_for_test());
			drop_rocksdb(slave, wal_slave_dir);
			drop_rocksdb(master, wal_master_dir);
		}
	}

	// A source that keeps no durable counter cannot state a count at the checkpoint's sequence: none is sent, the receiver scans.
	void test_snapshot_source_without_a_counter_states_no_count() {
		storage_rocksdb* master = make_rocksdb(wal_master_dir);
		for (int i = 0; i < 30; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
		string cp_path;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		uint64_t n = 0;
		cppcut_assert_equal(-1, master->read_checkpoint_count(cp_path, n));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		storage_rocksdb* slave = make_rocksdb(wal_slave_dir);
		cppcut_assert_equal(static_cast<uint64_t>(1), dc_swap_carried(master, slave, dc_pick_stated));
		cppcut_assert_equal(static_cast<uint32_t>(30), slave->count());
		drop_rocksdb(slave, wal_slave_dir);
		drop_rocksdb(master, wal_master_dir);
	}

	// The count stated is that of the checkpoint's sequence, not of the live node: writes after the checkpoint do not move it.
	void test_snapshot_stated_count_is_that_of_the_checkpoint_sequence() {
		storage_rocksdb* master = dc_ready(wal_master_dir);
		for (int i = 0; i < 50; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
		string cp_path;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		for (int i = 50; i < 70; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
		uint64_t n = 0;
		cut_assert_equal_int(0, master->read_checkpoint_count(cp_path, n));
		cppcut_assert_equal(static_cast<uint64_t>(50), n);
		cppcut_assert_equal(static_cast<uint32_t>(70), master->count());
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		drop_rocksdb(master, wal_master_dir);
	}

	// The staged rebuild receives a checkpoint of `master` into a staging copy of `live` the way the handler does, passing the
	// count the source states (after `pick`); returns the open staging copy, its checkpoint sequence in `cp_seq`.
	storage_rocksdb* dc_open_staged_carried(storage_rocksdb* master, storage_rocksdb* live, const string& attempt, int64_t (*pick)(int64_t stated, bool ok), uint64_t& cp_seq, int64_t stated_override = -2) {
		string cp_path;
		cp_seq = 0;
		cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, cp_seq));
		uint64_t stated = 0;
		const bool ok = master->read_checkpoint_count(cp_path, stated) == 0;
		string dir;
		cut_assert_equal_int(0, live->make_staging_dir(attempt, dir));
		cut_assert_equal_int(0, copy_dir_flat(cp_path, dir));
		cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
		const int64_t carried = stated_override != -2 ? stated_override : pick(static_cast<int64_t>(stated), ok);
		storage_rocksdb* stg = live->open_staging(attempt, true, carried);
		cut_assert_not_null(stg);
		return stg;
	}

	// The staged rebuild takes the count carried with the snapshot: the staging copy's open runs no scan (nor does the history
	// adoption or the copy switch), the count is the carried one, the counter is bound to the staging copy, and after the
	// switch and a reopen it is trusted.
	void test_staged_rebuild_takes_the_carried_count_and_binds_the_counter() {
		for (int armed = 0; armed < 2; armed++) {
			storage_rocksdb* master = dc_ready(wal_master_dir);
			for (int i = 0; i < 80; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			cut_assert_equal_int(0, storage_remove_key(master, dc_k(3)));
			storage_rocksdb* live = armed ? dc_ready(wal_slave_dir) : make_rocksdb(wal_slave_dir);
			cut_assert_equal_int(0, dc_set(live, "old-local", "x"));
			uint64_t cp_seq = 0;
			storage_rocksdb* stg = dc_open_staged_carried(master, live, "c1", dc_pick_stated, cp_seq);
			cppcut_assert_equal(static_cast<uint64_t>(0), stg->live_count_scans_for_test(), cut_message("armed=%d: the staging open scanned", armed));
			cppcut_assert_equal(static_cast<uint32_t>(79), stg->count());
			cut_assert_true(stg->count_is_exact_for_test());
			if (armed) {
				cut_assert_true(stg->durable_count_on());
				dc_assert_exact(stg, "staging copy with the carried count");	// the counter names the staging copy, not the source's
			} else {
				lc_assert_no_counter(stg);
			}
			cut_assert_equal_int(0, stg->adopt_history(master->get_master_id(), master->get_source_epoch(), cp_seq));
			cppcut_assert_equal(static_cast<uint64_t>(0), stg->live_count_scans_for_test(), cut_message("armed=%d: the adoption scanned", armed));
			const string new_id = stg->get_copy_id();
			cut_assert_equal_int(0, stg->seal());
			delete stg;
			const uint64_t scans0 = live->live_count_scans_for_test();
			cut_assert_equal_int(0, live->switch_to_staging("c1", new_id));
			cppcut_assert_equal(scans0, live->live_count_scans_for_test(), cut_message("armed=%d: the switch scanned", armed));
			cppcut_assert_equal(static_cast<uint32_t>(79), live->count());
			if (armed) {
				cut_assert_true(live->durable_count_on());
				dc_assert_exact(live, "after the switch");
				dc_kill_reopen_exact(live, wal_slave_dir, "carried count, switch, kill");
			}
			cppcut_assert_equal(static_cast<uint32_t>(79), live->count());
			cppcut_assert_equal(dc_scan(live), static_cast<uint64_t>(live->count()));
			drop_rocksdb(live, wal_slave_dir);
			drop_rocksdb(master, wal_master_dir);
		}
	}

	// No count carried (an older source), one for another sequence, an unreadable one: the staging open scans exactly as before;
	// the source's counter state (it names another copy) is not trusted without the carried proof.
	void test_staged_rebuild_without_a_confirmed_carried_count_scans() {
		for (int mode = 0; mode < 4; mode++) {
			storage_rocksdb* master = dc_ready(wal_master_dir);
			for (int i = 0; i < 40; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			uint64_t earlier = 0;
			{
				string cp_path;
				uint64_t s0 = 0;
				cut_assert_equal_int(0, master->create_snapshot_checkpoint(cp_path, s0));
				cut_assert_equal_int(0, master->read_checkpoint_count(cp_path, earlier));
				cut_assert_equal_int(0, master->remove_snapshot_checkpoint(cp_path));
			}
			for (int i = 40; i < 55; i++) { cut_assert_equal_int(0, dc_set(master, dc_k(i), "v")); }
			storage_rocksdb* live = dc_ready(wal_slave_dir);
			uint64_t cp_seq = 0;
			// 0: none sent; 1: the count of an earlier sequence; 2: off by one; 3: a value no count can be
			const int64_t override = mode == 0 ? -1 : mode == 1 ? static_cast<int64_t>(earlier) : mode == 2 ? 56 : (static_cast<int64_t>(1) << 40);
			storage_rocksdb* stg = dc_open_staged_carried(master, live, "c2", dc_pick_none, cp_seq, override);
			cppcut_assert_equal(static_cast<uint64_t>(1), stg->live_count_scans_for_test(), cut_message("mode %d: no scan", mode));
			cppcut_assert_equal(static_cast<uint32_t>(55), stg->count(), cut_message("mode %d", mode));
			cut_assert_true(stg->count_is_exact_for_test());
			cut_assert_true(stg->durable_count_on());
			dc_assert_exact(stg, "scanned staging copy");
			cut_assert_equal_int(0, stg->adopt_history(master->get_master_id(), master->get_source_epoch(), cp_seq));
			const string new_id = stg->get_copy_id();
			cut_assert_equal_int(0, stg->seal());
			delete stg;
			cut_assert_equal_int(0, live->switch_to_staging("c2", new_id));
			cppcut_assert_equal(static_cast<uint32_t>(55), live->count());
			dc_assert_exact(live, "after the switch");
			drop_rocksdb(live, wal_slave_dir);
			drop_rocksdb(master, wal_master_dir);
		}
	}

	// The copy switch: a staging copy of an armed node carries its own counter (written by its own seed), so the
	// switch reads it and runs no scan; a counter that does not name the staged copy is scanned.
	void test_durable_count_switch_skips_the_scan_for_a_staged_copy_with_its_own_counter() {
		storage_rocksdb* src = make_rocksdb(dc_src_dir);
		storage_rocksdb* live = dc_ready(wal_slave_dir);
		for (int i = 0; i < 60; i++) { cut_assert_equal_int(0, dc_set(src, dc_k(i), "v0")); }
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		storage_rocksdb* stg = live->open_staging("d1", false);
		cut_assert_not_null(stg);
		cut_assert_true(stg->durable_count_on(), cut_message("the staging copy of an armed node builds its own counter"));
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
		for (int i = 0; i < 60; i++) { dump_one(src, stg, dc_k(i)); }
		cut_assert_equal_int(0, storage_remove_key(src, dc_k(5)));
		vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(src, l0);
		for (size_t i = 0; i < ups.size(); i++) {
			uint64_t a = 0, k = 0;
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			cut_assert_equal_int(0, stg->apply_wal_batch(epoch, "", ups[i].first, ups[i].second, a, k, why));
		}
		dc_assert_exact(stg, "staging copy");
		const string new_id = stg->get_copy_id();
		cut_assert_equal_int(0, stg->seal());
		delete stg;
		const uint64_t scans0 = live->live_count_scans_for_test();
		cut_assert_equal_int(0, live->switch_to_staging("d1", new_id));
		cppcut_assert_equal(scans0, live->live_count_scans_for_test(), cut_message("the switch scanned a copy whose own counter was valid"));
		cut_assert_true(live->durable_count_on());
		cppcut_assert_equal(static_cast<uint32_t>(59), live->count());
		dc_assert_exact(live, "after the switch");
		dc_kill_reopen_exact(live, wal_slave_dir, "switch then kill");
		cppcut_assert_equal(static_cast<uint32_t>(59), live->count());
		drop_rocksdb(live, wal_slave_dir);
		drop_rocksdb(src, dc_src_dir);
	}

	// A node that keeps no durable counter, scan succeeding: the staging copy is scanned once (its open), the history adoption
	// and the copy switch run no scan. The count carried is the staging copy's in-memory count at the seal
	// (clean-shutdown record); without that record the switch scans, so a count is never guessed.
	void staged_unarmed_flow(bool record_at_seal, uint64_t expect_switch_scans) {
		storage_rocksdb* src = make_rocksdb(dc_src_dir);
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		cut_assert_false(live->durable_count_armed());
		for (int i = 0; i < 60; i++) { cut_assert_equal_int(0, dc_set(src, dc_k(i), "v0")); }
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		storage_rocksdb* stg = live->open_staging("k1", false);
		cut_assert_not_null(stg);
		cppcut_assert_equal(static_cast<uint64_t>(1), stg->live_count_scans_for_test());
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
		cppcut_assert_equal(static_cast<uint64_t>(1), stg->live_count_scans_for_test(), cut_message("the adoption scanned"));
		for (int i = 0; i < 60; i++) { dump_one(src, stg, dc_k(i)); }
		cut_assert_equal_int(0, storage_remove_key(src, dc_k(5)));
		cut_assert_equal_int(0, dc_set(src, dc_k(100), "new"));
		vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(src, l0);
		for (size_t i = 0; i < ups.size(); i++) {
			uint64_t a = 0, k = 0;
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			cut_assert_equal_int(0, stg->apply_wal_batch(epoch, "", ups[i].first, ups[i].second, a, k, why));
		}
		cppcut_assert_equal(static_cast<uint32_t>(60), stg->count());
		const string new_id = stg->get_copy_id();
		stg->set_count_record_on_close_for_test(record_at_seal);
		cut_assert_equal_int(0, stg->seal());
		delete stg;
		const uint64_t scans0 = live->live_count_scans_for_test();
		cut_assert_equal_int(0, live->switch_to_staging("k1", new_id));
		cppcut_assert_equal(scans0 + expect_switch_scans, live->live_count_scans_for_test());
		cut_notify("staged rebuild, scan succeeding (seal record %d): the switch ran %llu scan(s)", static_cast<int>(record_at_seal), (unsigned long long)(live->live_count_scans_for_test() - scans0));
		cppcut_assert_equal(static_cast<uint32_t>(60), live->count());
		cut_assert_true(live->count_is_exact_for_test());
		// the carried count equals a full scan (a reopen that cannot use a record)
		live->set_count_record_on_close_for_test(false);
		drop_rocksdb_noremove(live);
		live = make_rocksdb(wal_slave_dir);
		cppcut_assert_equal(static_cast<uint32_t>(60), live->count());
		drop_rocksdb(live, wal_slave_dir);
		drop_rocksdb(src, dc_src_dir);
	}

	void test_staged_rebuild_without_durable_counter_scans_once_when_the_scan_succeeds() {
		staged_unarmed_flow(true, 0);
	}

	void test_staged_rebuild_without_a_seal_record_scans_at_the_switch() {
		staged_unarmed_flow(false, 1);
	}

	// Fault injection on the key scans of one staged rebuild attempt: the scan fails at the chosen steps (the staging
	// open, the history adoption, the copy switch). A rebuild scans once when its scan succeeds and the seal record is
	// valid, twice when the record is missing (test_staged_rebuild_without_a_seal_record_scans_at_the_switch);
	// after a failed scan each later step may scan again, at most 3 in one attempt. The switch still happens; the count after it is
	// exact, or marked not exact (and fixed by the next scan, here a reopen).
	void staged_scan_failure_flow(bool fail_open, bool fail_adopt, bool fail_switch, uint64_t expect_scans, bool expect_exact) {
		storage_rocksdb* src = make_rocksdb(dc_src_dir);
		storage_rocksdb* live = make_rocksdb(wal_slave_dir);
		cut_assert_false(live->durable_count_armed());
		for (int i = 0; i < 60; i++) { cut_assert_equal_int(0, dc_set(src, dc_k(i), "v0")); }
		const uint64_t l0 = src->get_latest_sequence_number();
		const string epoch = src->get_source_epoch();
		const string mid = src->get_master_id();
		live->set_staging_open_scan_fail_for_test(fail_open);
		storage_rocksdb* stg = live->open_staging("k1", false);
		cut_assert_not_null(stg);
		cppcut_assert_equal(fail_open, !stg->count_is_exact_for_test());
		stg->set_count_scan_fail_for_test(fail_adopt);
		cut_assert_equal_int(0, stg->adopt_history(mid, epoch, l0));
		stg->set_count_scan_fail_for_test(false);
		for (int i = 0; i < 60; i++) { dump_one(src, stg, dc_k(i)); }
		cut_assert_equal_int(0, storage_remove_key(src, dc_k(5)));
		cut_assert_equal_int(0, dc_set(src, dc_k(100), "new"));
		vector<pair<uint64_t, rocksdb::WriteBatch> > ups = dc_updates(src, l0);
		for (size_t i = 0; i < ups.size(); i++) {
			uint64_t a = 0, k = 0;
			storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
			cut_assert_equal_int(0, stg->apply_wal_batch(epoch, "", ups[i].first, ups[i].second, a, k, why));
		}
		// the staging copy's count is exact only when a scan of its own succeeded (open or adoption)
		cppcut_assert_equal(!(fail_open && fail_adopt), stg->count_is_exact_for_test());
		const string new_id = stg->get_copy_id();
		const uint64_t stg_scans = stg->live_count_scans_for_test();
		cppcut_assert_equal(static_cast<uint64_t>(fail_open ? 2 : 1), stg_scans);
		cut_assert_equal_int(0, stg->seal());
		delete stg;
		const uint64_t scans0 = live->live_count_scans_for_test();
		live->set_count_scan_fail_for_test(fail_switch);
		cut_assert_equal_int(0, live->switch_to_staging("k1", new_id));	// the switch happens whatever the scans did
		live->set_count_scan_fail_for_test(false);
		cppcut_assert_equal(expect_scans, stg_scans + (live->live_count_scans_for_test() - scans0));
		cppcut_assert_equal(expect_exact, live->count_is_exact_for_test());
		cut_notify("staged rebuild scan failures (open %d, adoption %d, switch %d): %llu scan(s), count exact after the switch %d", static_cast<int>(fail_open), static_cast<int>(fail_adopt), static_cast<int>(fail_switch), (unsigned long long)(stg_scans + (live->live_count_scans_for_test() - scans0)), static_cast<int>(live->count_is_exact_for_test()));
		if (expect_exact) {
			cppcut_assert_equal(static_cast<uint32_t>(60), live->count());
		}
		// the next scan (a reopen that cannot use a record) gives the exact count in every case
		live->set_count_record_on_close_for_test(false);
		drop_rocksdb_noremove(live);
		live = make_rocksdb(wal_slave_dir);
		cppcut_assert_equal(static_cast<uint32_t>(60), live->count());
		cut_assert_true(live->count_is_exact_for_test());
		drop_rocksdb(live, wal_slave_dir);
		drop_rocksdb(src, dc_src_dir);
	}

	void test_staged_rebuild_scan_failure_at_the_staging_open_only_scans_twice_and_stays_exact() {
		staged_scan_failure_flow(true, false, false, 2, true);
	}

	void test_staged_rebuild_scan_failure_at_open_and_adoption_scans_three_times_and_stays_exact() {
		staged_scan_failure_flow(true, true, false, 3, true);
	}

	void test_staged_rebuild_scan_failure_at_all_three_scans_switches_with_an_inexact_count() {
		staged_scan_failure_flow(true, true, true, 3, false);
	}

	// Resets to an empty copy (the counter is exact 0 and ready on an armed node); a restored copy (a new
	// identity over a counter that names the old one) scans once and then reads its own.
	void test_durable_count_resets_and_a_restored_copy() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		for (int i = 0; i < 40; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		cut_assert_equal_int(0, s->hard_reset());
		cut_assert_true(s->durable_count_on());
		cppcut_assert_equal(static_cast<uint32_t>(0), s->count());
		dc_assert_exact(s, "hard_reset");
		for (int i = 0; i < 7; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		dc_kill_reopen_exact(s, wal_master_dir, "after hard_reset");
		cppcut_assert_equal(static_cast<uint32_t>(7), s->count());
		string moved;
		cut_assert_equal_int(0, s->quarantine_reset(moved));
		cut_assert_true(s->durable_count_on());
		dc_assert_exact(s, "quarantine_reset");
		for (int i = 0; i < 9; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		dc_kill(s);
		// a copy put in place by a restore: its counter names the copy it came from
		{
			FILE* f = fopen((lc_db_path(wal_master_dir) + "/RESTORED").c_str(), "w");
			cut_assert_not_null(f);
			fclose(f);
		}
		s = make_rocksdb(wal_master_dir);
		cppcut_assert_equal(static_cast<uint64_t>(1), s->live_count_scans_for_test(), cut_message("a restored copy must scan once"));
		cppcut_assert_equal(static_cast<uint64_t>(0), s->live_count_faults(), cut_message("a restored copy is foreign, not faulty"));
		cppcut_assert_equal(static_cast<uint32_t>(9), s->count());
		dc_kill_reopen_exact(s, wal_master_dir, "restored then kill");
		drop_rocksdb(s, wal_master_dir);
	}

	// A torn WAL tail (the process died in the middle of a record): RocksDB's recovery keeps a prefix of
	// whole batches, and because the delta is in the same batch as its data the counter equals a scan.
	void test_durable_count_torn_wal_tail_keeps_the_counter_exact() {
		const int cuts[] = { 1, 5, 17, 40, 120, 333, 900 };
		for (size_t c = 0; c < sizeof(cuts) / sizeof(cuts[0]); c++) {
			cut_remove_path(wal_master_dir, NULL);
			storage_rocksdb* s = dc_ready(wal_master_dir);
			for (int i = 0; i < 250; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
			for (int i = 0; i < 250; i += 3) { cut_assert_equal_int(0, storage_remove_key(s, dc_k(i))); }
			cut_assert_equal_int(0, dc_set(s, "multi", string(300, 'm')));
			dc_kill(s);
			// the newest WAL file of the copy loses its last bytes
			string newest;
			time_t newest_mtime = 0;
			DIR* d = opendir(lc_db_path(wal_master_dir).c_str());
			cut_assert_not_null(d);
			struct dirent* e;
			while ((e = readdir(d)) != NULL) {
				const string n = e->d_name;
				if (n.size() > 4 && n.substr(n.size() - 4) == ".log" && n != "LOG") {
					struct stat st;
					const string p = lc_db_path(wal_master_dir) + "/" + n;
					if (stat(p.c_str(), &st) == 0 && st.st_size > 0 && (newest.empty() || n > newest)) {
						newest = p;
						newest_mtime = st.st_mtime;
					}
				}
			}
			closedir(d);
			(void)newest_mtime;
			cut_assert_true(!newest.empty(), cut_message("no WAL file to tear"));
			struct stat st;
			cut_assert_equal_int(0, stat(newest.c_str(), &st));
			cut_assert_operator(static_cast<int64_t>(st.st_size), >, static_cast<int64_t>(cuts[c]));
			cut_assert_equal_int(0, truncate(newest.c_str(), st.st_size - cuts[c]));
			storage_rocksdb* r = new storage_rocksdb(wal_master_dir, 32, 4, 16, 4, 2, 86400, 1024);
			if (r->open() < 0) {
				// a recovery mode that refuses a torn tail is also exact: nothing was opened with a wrong count
				delete r;
				continue;
			}
			cut_assert_true(r->durable_count_on(), cut_message("cut %d: not ready", cuts[c]));
			cppcut_assert_equal(static_cast<uint64_t>(0), r->live_count_scans_for_test());
			dc_assert_exact(r, "torn WAL tail, cut " + boost::lexical_cast<string>(cuts[c]));
			// the lost tail is the last batch(es): a prefix of the history, never more keys than were ever written
			cut_assert_operator(static_cast<int>(r->count()), <=, 251);
			drop_rocksdb(r, wal_master_dir);
		}
	}

	// A checkpoint of an emitting copy carries its counter at its own sequence: opened read-only with the
	// operator, sum(shards) equals the number of keys in that checkpoint (design 9, checkpoint round trips).
	void test_durable_count_checkpoint_counter_equals_its_own_scan() {
		storage_rocksdb* s = dc_ready(wal_master_dir);
		for (int i = 0; i < 300; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "v")); }
		for (int i = 0; i < 300; i += 4) { cut_assert_equal_int(0, storage_remove_key(s, dc_k(i))); }
		string cp;
		uint64_t seq = 0;
		cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, seq));
		for (int i = 300; i < 340; i++) { cut_assert_equal_int(0, dc_set(s, dc_k(i), "after")); }		// after the checkpoint
		rocksdb::DB* db = NULL;
		vector<rocksdb::ColumnFamilyHandle*> h;
		vector<string> names = lc_families(cp);
		cut_assert_true(lc_raw_open(cp, names, &db, h).ok());
		size_t def = 0;
		for (size_t i = 0; i < names.size(); i++) { if (names[i] == "default") def = i; }
		int64_t sum = 0;
		for (int i = 0; i < 16; i++) {
			string v;
			cut_assert_true(db->Get(rocksdb::ReadOptions(), h[def], "__flare_live_count_" + boost::lexical_cast<string>(i), &v).ok());
			bool ok = false;
			sum += lc_value(v, ok);
			cut_assert_true(ok);
		}
		int64_t scan = 0;
		rocksdb::Iterator* it = db->NewIterator(rocksdb::ReadOptions(), h[def]);
		for (it->SeekToFirst(); it->Valid(); it->Next()) {
			if (!storage_rocksdb::is_reserved_key(it->key().ToString())) scan++;
		}
		delete it;
		lc_raw_close(db, h);
		cppcut_assert_equal(static_cast<int64_t>(225), sum);
		cppcut_assert_equal(scan, sum);
		cut_assert_equal_int(0, s->remove_snapshot_checkpoint(cp));
		dc_kill_reopen_exact(s, wal_master_dir, "after a checkpoint");
		cppcut_assert_equal(static_cast<uint32_t>(265), s->count());
		drop_rocksdb(s, wal_master_dir);
	}

	namespace {
		// The writer child is started with fork+exec of dc_sigkill_writer (test/lib), not with a bare fork():
		// this process is multi-threaded (RocksDB's default Env keeps background threads, and the earlier
		// tests leave their pools behind), and a forked child inherits that state without the threads, so its
		// open or its writes could wait for a flush no thread would run (nix-linux 50505983442, 50498039242).
		string dc_writer_path() {
			const char* base = getenv("BASE_DIR");		// test/, set by run-tests.sh
			return string(base ? base : ".") + "/lib/dc_sigkill_writer";
		}
	}

	// A real kill: a child process writes from four threads and is SIGKILLed; the parent's open reads the
	// counter (no scan) and it equals a full scan. Repeated at different moments; sync writes on and off.
	void test_durable_count_sigkill_under_concurrent_writers() {
		for (int round = 0; round < 6; round++) {
			storage_rocksdb* s = dc_ready(wal_master_dir);
			drop_rocksdb_noremove(s);
			int ready[2];
			cut_assert_equal_int(0, pipe(ready));
			const string writer = dc_writer_path();
			const string fdarg = boost::lexical_cast<string>(ready[1]);
			const string syncarg = round % 2 == 1 ? "1" : "0";
			const pid_t pid = fork();
			cut_assert_operator(pid, >=, 0);
			if (pid == 0) {
				// only async-signal-safe calls between fork and exec; the pipe's read end is close-on-exec
				fcntl(ready[0], F_SETFD, FD_CLOEXEC);
				execl(writer.c_str(), writer.c_str(), wal_master_dir, syncarg.c_str(), fdarg.c_str(), (char*)NULL);
				_exit(127);
			}
			close(ready[1]);
			// the child reports 'o' (opened) and then 'w' (a write landed); a stall shows which stage it was in
			char stage_seen = '-';
			bool wrote = false;
			for (;;) {
				struct pollfd pfd;
				pfd.fd = ready[0];
				pfd.events = POLLIN;
				char got = 0;
				if (poll(&pfd, 1, 60000) != 1 || read(ready[0], &got, 1) != 1) { break; }
				stage_seen = got;
				if (got == 'w') { wrote = true; break; }
			}
			close(ready[0]);
			if (wrote) { usleep(150000 + round * 120000); }	// then it keeps writing for a different time each round
			kill(pid, SIGKILL);
			int status = 0;
			waitpid(pid, &status, 0);
			cut_assert_true(wrote, cut_message("round %d: the child wrote nothing in 60 s (last stage: %c; - none, o opened)", round, stage_seen));
			s = make_rocksdb(wal_master_dir);
			cppcut_assert_equal(static_cast<uint64_t>(0), s->live_count_scans_for_test(), cut_message("round %d: scanned", round));
			cut_assert_true(s->durable_count_on());
			dc_assert_exact(s, "SIGKILL round " + boost::lexical_cast<string>(round));
			cut_assert_true(s->count() > 0, cut_message("round %d wrote nothing", round));
			drop_rocksdb_noremove(s);
		}
		cut_remove_path(wal_master_dir, NULL);
	}
	// }}}

	// {{{ the value cap (storage::entry::max_client_data_size, 256 MiB)
	namespace {
		storage::result cap_write(storage* s, const string& key, const string& value, int behavior) {
			storage::entry e;
			e.key = key;
			e.size = value.size();
			shared_byte data(new uint8_t[value.size()]);
			memcpy(data.get(), value.data(), value.size());
			e.data = data;
			storage::result r = storage::result_none;
			cut_assert_equal_int(0, s->set(e, r, behavior));
			return r;
		}
		// the stored size of a key (not found: -1), without copying the value out
		int64_t cap_stored_size(storage* s, const string& key) {
			storage::entry e;
			e.key = key;
			storage::result r;
			if (s->get(e, r, 0) < 0 || r == storage::result_not_found) {
				return -1;
			}
			return static_cast<int64_t>(e.size);
		}
	}

	// A value of exactly the cap is stored; one byte more is refused and
	// nothing is written for it.
	void test_value_cap_exactly_the_cap_is_stored_one_more_is_refused()
	{
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		const uint64_t cap = storage::entry::max_client_data_size;
		cut_assert_equal_int(268435456, (int)cap);
		{
			const string exact(cap, 'e');
			cut_assert_equal_int(storage::result_stored, cap_write(s, "exact", exact, storage::behavior_cap_value));
		}
		cut_assert_equal_int((int)cap, (int)cap_stored_size(s, "exact"));
		{
			const string over(cap + 1, 'o');
			cut_assert_equal_int(storage::result_too_large, cap_write(s, "over", over, storage::behavior_cap_value));
			cut_assert_equal_int(-1, (int)cap_stored_size(s, "over"));
			// the same bytes applied WITHOUT the cap (a replica's apply of what its
			// master accepted, an older master's 2 GiB protocol limit) are kept
			cut_assert_equal_int(storage::result_stored, cap_write(s, "over", over, 0));
		}
		cut_assert_equal_int((int)(cap + 1), (int)cap_stored_size(s, "over"));
		drop_rocksdb(s, wal_master_dir);
	}

	// The merged result of an append/prepend counts: one that would pass the
	// cap is refused and the old value is unchanged; one that lands exactly on
	// the cap is stored. A replica's apply of the same append has no cap.
	void test_value_cap_append_and_prepend_count_the_merged_value()
	{
		storage_rocksdb* s = make_rocksdb(wal_master_dir);
		const uint64_t cap = storage::entry::max_client_data_size;
		{
			const string base(cap - 10, 'b');
			cut_assert_equal_int(storage::result_stored, cap_write(s, "k", base, storage::behavior_cap_value));
		}
		const int cap_append = storage::behavior_cap_value | storage::behavior_append;
		const int cap_prepend = storage::behavior_cap_value | storage::behavior_prepend;
		cut_assert_equal_int(storage::result_too_large, cap_write(s, "k", string(11, 'x'), cap_append));
		cut_assert_equal_int(storage::result_too_large, cap_write(s, "k", string(11, 'x'), cap_prepend));
		cut_assert_equal_int((int)(cap - 10), (int)cap_stored_size(s, "k"));
		cut_assert_equal_int(storage::result_stored, cap_write(s, "k", string(10, 'x'), cap_append));
		cut_assert_equal_int((int)cap, (int)cap_stored_size(s, "k"));
		{
			storage::entry e;
			e.key = "k";
			storage::result r;
			cut_assert_equal_int(0, s->get(e, r, 0));
			cut_assert_equal_int('b', e.data.get()[0]);
			cut_assert_equal_int('b', e.data.get()[cap - 11]);
			cut_assert_equal_int('x', e.data.get()[cap - 10]);
			cut_assert_equal_int('x', e.data.get()[cap - 1]);
		}
		cut_assert_equal_int(storage::result_too_large, cap_write(s, "k", "y", cap_prepend));
		cut_assert_equal_int(storage::result_too_large, cap_write(s, "k", "y", cap_append));
		cut_assert_equal_int((int)cap, (int)cap_stored_size(s, "k"));
		// a replica applying an append its master accepted
		cut_assert_equal_int(storage::result_stored, cap_write(s, "k", "y", storage::behavior_append));
		cut_assert_equal_int((int)(cap + 1), (int)cap_stored_size(s, "k"));
		drop_rocksdb(s, wal_master_dir);
	}
	// }}}

	// {{{ the sender's resident memory with the largest allowed write (measurement)
	namespace {
		// "VmRSS:" or "VmHWM:" of this process, in bytes (0 when unreadable)
		uint64_t proc_status_bytes(const char* field) {
			FILE* f = fopen("/proc/self/status", "r");
			if (f == NULL) {
				return 0;
			}
			char line[256];
			uint64_t kb = 0;
			const size_t n = strlen(field);
			while (fgets(line, sizeof(line), f) != NULL) {
				if (strncmp(line, field, n) == 0) {
					kb = strtoull(line + n, NULL, 10);
					break;
				}
			}
			fclose(f);
			return kb * 1024;
		}
		bool reset_peak_rss() {
			FILE* f = fopen("/proc/self/clear_refs", "w");
			if (f == NULL) {
				return false;
			}
			const bool ok = fputs("5", f) >= 0;
			return (fclose(f) == 0) && ok;
		}
	}

	// A MEASUREMENT, not a regression test: it runs only with
	// FLARE_RSS_MEASURE=1 (it writes ~512 MiB). The WAL behind a catch-up holds
	// 256 MiB of small writes, then the largest write a master accepts (a
	// 256 MiB value), then more small writes. The database is closed and
	// reopened (the writing side's memtable and buffers are gone), then the
	// catch-up's slices are read with the server's slice bound; the peak
	// resident set above the level before the first slice is printed and held
	// to slice + one write + iterator buffers (a margin of 128 MiB).
	void test_sender_peak_rss_with_the_largest_allowed_write()
	{
		if (getenv("FLARE_RSS_MEASURE") == NULL) {
			cut_omit("measurement: set FLARE_RSS_MEASURE=1");
		}
		const uint64_t cap = storage::entry::max_client_data_size;
		const uint64_t bound = op_repl_sync_wal::kServerMaxSliceBytes;
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		const uint64_t l0 = m->get_latest_sequence_number();
		{
			const string small(64 * 1024, 's');
			for (int i = 0; i < 4096; i++) {
				char k[16];
				snprintf(k, sizeof(k), "s-%d", i);
				cut_assert_equal_int(0, storage_set_string(m, k, small));
			}
		}
		{
			const string big(cap, 'B');
			cut_assert_equal_int(storage::result_stored, cap_write(m, "big", big, storage::behavior_cap_value));
		}
		for (int i = 0; i < 16; i++) {
			char k[16];
			snprintf(k, sizeof(k), "t-%d", i);
			cut_assert_equal_int(0, storage_set_string(m, k, string(64 * 1024, 't')));
		}
		drop_rocksdb_noremove(m);
		m = make_rocksdb(wal_master_dir);
		malloc_trim(0);

		const bool can_reset = reset_peak_rss();
		const uint64_t base_rss = proc_status_bytes("VmRSS:");
		uint64_t cursor = l0, max_kept = 0, max_peak = 0, largest = 0;
		size_t rounds = 0, batches = 0;
		bool more = true;
		while (more && rounds < 1000) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			storage_rocksdb::wal_read_stats st;
			cut_assert_equal_int(0, m->get_updates_since(cursor, updates, 0, bound, &more, cursor, 0, &st));
			cut_assert_false(updates.empty());
			for (size_t i = 0; i < updates.size(); i++) {
				largest = std::max<uint64_t>(largest, updates[i].second.Data().size());
			}
			max_kept = std::max(max_kept, st.kept_bytes);
			max_peak = std::max(max_peak, st.peak_held_bytes);
			batches += updates.size();
			cursor = updates.back().first + updates.back().second.Count() - 1;
			rounds++;
		}
		const uint64_t hwm = proc_status_bytes("VmHWM:");
		const uint64_t rss_peak_over_base = hwm > base_rss ? hwm - base_rss : 0;
		fprintf(stderr, "RSS-MEASURE: slice_bound=%llu largest_batch=%llu rounds=%zu batches=%zu max_kept=%llu max_peak_held=%llu "
			"base_rss=%llu hwm=%llu peak_rss_over_base=%llu peak_reset=%d\n",
			(unsigned long long)bound, (unsigned long long)largest, rounds, batches, (unsigned long long)max_kept,
			(unsigned long long)max_peak, (unsigned long long)base_rss, (unsigned long long)hwm,
			(unsigned long long)rss_peak_over_base, can_reset ? 1 : 0);
		drop_rocksdb(m, wal_master_dir);
		cut_assert_false(more);
		cut_assert_operator(largest, >, cap);
		cut_assert_operator(max_peak, <=, bound + largest);
		if (can_reset) {
			cut_assert_operator(rss_peak_over_base, <=, bound + largest + (uint64_t)128 * 1024 * 1024);
		}
	}
	// }}}


// ---------------------------------------------------------------------------
// Request latency while a reload-equivalent storage reconfiguration and a
// seed-start checkpoint run (dial-reload-latency-spike). A steady paced load
// (gets + sets, latency measured from the INTENDED start so a stall is not
// hidden by the load generator waiting) runs against a few hundred MB of
// on-disk data; the p50/p99/max of each window is printed (stderr) and the
// request maximum of every window is bounded.
// ---------------------------------------------------------------------------
namespace {
	struct lat_sample { uint32_t t_ms; uint32_t us; uint8_t phase; };

	struct paced_load {
		storage_rocksdb* s;
		std::atomic<int> phase;
		std::atomic<bool> stop;
		uint64_t t0_us;
		int keys;
		std::vector<std::vector<lat_sample> > out;
		std::vector<std::thread> th;

		static uint64_t now_us() {
			timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
			return (uint64_t)ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000;
		}
		void worker(int id, bool writer, int per_sec) {
			std::vector<lat_sample>& o = out[id];
			const uint64_t gap = 1000000ULL / per_sec;
			uint64_t next = now_us();
			uint64_t n = id * 7919;
			const string val(1024, 'v');
			while (!stop.load()) {
				const uint64_t t = now_us();
				if (t < next) { usleep(next - t); }
				const uint64_t intended = next;
				next += gap;
				const string key = "k" + std::to_string((n++ * 2654435761ULL) % keys);
				if (writer) {
					storage_set_string(s, key, val);
				} else {
					string v; storage_get_string(s, key, v);
				}
				const uint64_t d = now_us();
				lat_sample ls;
				ls.t_ms = (uint32_t)((intended - t0_us) / 1000);
				ls.us = (uint32_t)(d - intended);
				ls.phase = (uint8_t)phase.load();
				o.push_back(ls);
			}
		}
		void start(storage_rocksdb* st, int nkeys, int writers, int readers, int w_rate, int r_rate) {
			s = st; keys = nkeys; phase = 0; stop = false; t0_us = now_us();
			out.assign(writers + readers, std::vector<lat_sample>());
			for (int i = 0; i < writers; i++) th.push_back(std::thread(&paced_load::worker, this, i, true, w_rate));
			for (int i = 0; i < readers; i++) th.push_back(std::thread(&paced_load::worker, this, writers + i, false, r_rate));
		}
		void finish() { stop = true; for (size_t i = 0; i < th.size(); i++) th[i].join(); th.clear(); }
	};

	// prints and returns the max latency (us) of the window
	uint32_t report_window(paced_load& l, int phase, const char* name) {
		std::vector<uint32_t> v;
		std::map<uint32_t, uint32_t> bucket_max;
		for (size_t i = 0; i < l.out.size(); i++) {
			for (size_t j = 0; j < l.out[i].size(); j++) {
				const lat_sample& x = l.out[i][j];
				if (x.phase != phase) continue;
				v.push_back(x.us);
				uint32_t& m = bucket_max[x.t_ms / 100];
				if (x.us > m) m = x.us;
			}
		}
		if (v.empty()) return 0;
		std::sort(v.begin(), v.end());
		uint32_t worst_bucket = 0;
		for (std::map<uint32_t, uint32_t>::iterator b = bucket_max.begin(); b != bucket_max.end(); ++b) {
			if (b->second > worst_bucket) worst_bucket = b->second;
		}
		cut_notify("[stall-measure under load] %-34s n=%zu buckets=%zu p50=%uus p99=%uus p99.9=%uus max=%uus",
			name, v.size(), bucket_max.size(), v[v.size() / 2], v[v.size() * 99 / 100], v[v.size() * 999 / 1000], v.back());
		return v.back();
	}

	void reload_like_reconfigure(storage_rocksdb* s, int i) {
		// the storage setters flared::reload() calls on every SIGHUP
		s->set_resync_failure_threshold(5 + (i & 1));
		s->set_wal_max_batch_bytes(1 << 20);
		s->set_wal_sync_bwlimit(0);
		s->set_wal_sync_interval(100);
		s->set_backup_keep(3);
		s->set_rebuild_reserve_bytes(0);
		s->set_snapshot_bwlimit(0);
	}
}

void test_request_latency_during_reload_and_seed_checkpoint() {
	const int nkeys = 300000;      // x 1 KB = ~300 MB
	mkdir(wal_master_dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(wal_master_dir, 32, 4, 256, 64, 3, 86400, 10240);
	s->open();
	{
		const string val(1024, 'p');
		for (int i = 0; i < nkeys; i++) {
			cut_assert_equal_int(0, storage_set_string(s, "k" + std::to_string(i), val));
		}
	}
	sleep(5);	// let the background flush / compaction settle

	paced_load l;
	l.start(s, nkeys, 2, 4, 1000, 2000);
	sleep(5);
	l.phase = 1;	// reload: the setters, 100 times (a SIGHUP is far rarer)
	for (int i = 0; i < 100; i++) { reload_like_reconfigure(s, i); usleep(50000); }
	l.phase = 2;
	sleep(3);
	l.phase = 3;	// the seed start: checkpoint, then a slow reader of its files
	string cp; uint64_t seq = 0;
	const uint64_t c0 = paced_load::now_us();
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, seq));
	cut_notify("[stall-measure under load] create_snapshot_checkpoint took %llu ms", (unsigned long long)((paced_load::now_us() - c0) / 1000));
	{
		DIR* d = opendir(cp.c_str());
		struct dirent* e;
		char buf[65536];
		while (d != NULL && (e = readdir(d)) != NULL) {
			if (e->d_name[0] == '.') continue;
			int fd = open((cp + "/" + e->d_name).c_str(), O_RDONLY);
			if (fd < 0) continue;
			ssize_t r; size_t total = 0;
			while ((r = read(fd, buf, sizeof(buf))) > 0 && total < (64u << 20)) { total += r; usleep(3000); }	// ~20 MB/s
			close(fd);
		}
		if (d != NULL) closedir(d);
	}
	l.phase = 4;
	s->remove_snapshot_checkpoint(cp);
	sleep(3);
	l.finish();

	report_window(l, 0, "baseline");
	const uint32_t reload = report_window(l, 1, "reload-like setters");
	report_window(l, 2, "after reload");
	const uint32_t ckpt = report_window(l, 3, "checkpoint + slow reader");
	report_window(l, 4, "after checkpoint");
	cut_assert_operator(reload, <, 2000000u);
	cut_assert_operator(ckpt, <, 2000000u);
	drop_rocksdb(s, wal_master_dir);
}


// ---------------------------------------------------------------------------
// CONCURRENT SEED, master side (docs/design-concurrent-seed.md §4, §9.1): the
// attach registry and its pin, the serve slots by class, the space admission,
// the wire words, and a serve end to end. "Balanced" is read from RocksDB
// itself (file_deletions_enabled: its own count of the pins) and from the
// registry's pin count.
// ---------------------------------------------------------------------------
namespace {
	const char seed_tok[]  = "0123456789abcdef0123456789abcdef";
	const char seed_tok2[] = "fedcba9876543210fedcba9876543210";

	struct seed_serve_op : public op_repl_snapshot {
		seed_serve_op(shared_connection c, storage* st) : op_repl_snapshot(c, st) {}
		using op_repl_snapshot::_run_server;
		using op_repl_snapshot::_parse_text_server_parameters;
		void offer_seed(const string& t) { this->_seed_token = t; }
		const string& token() const { return this->_seed_token; }
		bool token_bad() const { return this->_seed_token_bad; }
	};

	struct seed_wal_op : public op_repl_sync_wal {
		seed_wal_op(shared_connection c, storage* st) : op_repl_sync_wal(c, st) { }
		using op_repl_sync_wal::_parse_text_server_parameters;
		using op_repl_sync_wal::_run_server;
		const string& token() const { return this->_seed_token; }
		bool token_bad() const { return this->_seed_token_bad; }
	};

	storage_rocksdb::seed_serve_stats seed_stats(storage_rocksdb* s) {
		storage_rocksdb::seed_serve_stats st;
		s->get_seed_serve_stats(st);
		return st;
	}

	// one repl_sync_wal request of the attached reader, served from `s`; returns what went on the wire
	string seed_wal_request(storage_rocksdb* s, uint64_t lsn, const string& token) {
		char req[512];
		snprintf(req, sizeof(req), " %llu %s - 10 1048576%s%s\r\n", (unsigned long long)lsn, s->get_master_id().c_str(),
			token.empty() ? "" : " seed ", token.c_str());
		shared_connection c(new connection_sstream(req));
		seed_wal_op op(c, s);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		op._run_server();
		return static_cast<connection_sstream*>(c.get())->get_output();
	}

	// the header's cp_seq and the token it carries (has_seed false: the plain header)
	bool parse_seed_header(const string& line, uint64_t& cp_seq, string& master_id, bool& has_seed, string& token, uint64_t& total) {
		istringstream in(line);
		string w;
		uint64_t nfiles = 0;
		if (!(in >> w >> cp_seq >> master_id >> nfiles) || w != "SNAPSHOT") {
			return false;
		}
		has_seed = false;
		string a;
		if (in >> a && a == "seed") {
			in >> token >> total;
			has_seed = true;
		}
		return true;
	}
}

// the request words: the offer parses, a malformed one is refused, one without the word is as before
void test_seed_request_parse_snapshot_and_wal() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	{
		shared_connection c(new connection_sstream(string(" 0 seed ") + seed_tok + "\r\n"));
		seed_serve_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string(seed_tok, op.token().c_str());
		cut_assert_false(op.token_bad());
	}
	{
		// after the other request words, in any place
		shared_connection c(new connection_sstream(string(" 0 hdr=ext seed ") + seed_tok2 + "\r\n"));
		seed_serve_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string(seed_tok2, op.token().c_str());
	}
	const char* const plain[] = { " 0\r\n", " 0 hdr=ext\r\n", " 32768 capture 60\r\n", " 0 hdr=ext junk more\r\n" };
	for (size_t i = 0; i < sizeof(plain) / sizeof(plain[0]); i++) {
		shared_connection c(new connection_sstream(plain[i]));
		seed_serve_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("", op.token().c_str());
		cut_assert_false(op.token_bad());
	}
	const char* const bad[] = { " 0 seed\r\n", " 0 seed short\r\n", " 0 seed 0123456789abcdef0123456789abcdeg\r\n",
		" 0 seed 0123456789abcdef0123456789abcdef00\r\n" };
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		shared_connection c(new connection_sstream(bad[i]));
		seed_serve_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("", op.token().c_str());
		cut_assert_true(op.token_bad(), cut_message("[%s]", bad[i]));
		// a malformed token is refused before anything is pinned
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR seed_token_invalid") == 0, cut_message("[%s] -> [%s]", bad[i], out.c_str()));
	}
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_false(m->is_snapshot_serving());
	// the reader's request
	{
		shared_connection c(new connection_sstream(string(" 7 mid - 10 1048576 seed ") + seed_tok + "\r\n"));
		seed_wal_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string(seed_tok, op.token().c_str());
		cut_assert_false(op.token_bad());
	}
	{
		shared_connection c(new connection_sstream(" 7 mid - 10 1048576 seed nothex\r\n"));
		seed_wal_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_true(op.token_bad());
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR seed_token_invalid") == 0, cut_message("[%s]", out.c_str()));
	}
	{
		// an old-style request, whatever follows it, carries no token
		shared_connection c(new connection_sstream(" 7 mid - 10 1048576 extra junk\r\n"));
		seed_wal_op op(c, m);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		cut_assert_equal_string("", op.token().c_str());
		cut_assert_false(op.token_bad());
	}
	drop_rocksdb(m, wal_master_dir);
}

// the attach pin: held from the open, released ONCE by the first slice from cp_seq of the SAME token, not by another
// lsn or another token; every release is one enable (read from an outer pin that must survive them all)
void test_seed_attach_releases_on_the_first_slice_from_cp_seq_only() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	uint64_t outer = 0;
	cut_assert_equal_int(0, m->serve_pin_take(outer));			// the observer: deletions stay off while it holds
	cut_assert_equal_int(0, m->seed_attach_open(seed_tok));
	cut_assert_equal_int(2, seed_stats(m).pins_held);
	cut_assert_equal_int(-1, m->seed_attach_open(seed_tok));	// the token is live: no second serve under it
	cut_assert_equal_int(2, seed_stats(m).pins_held);
	cut_assert_true(m->seed_attach_known(seed_tok));
	cut_assert_false(m->seed_attach_known(seed_tok2));
	m->seed_attach_set_seq(seed_tok, 100);
	cut_assert_false(m->seed_attach_served(seed_tok, 99, 1, 10));		// another lsn
	cut_assert_false(m->seed_attach_served(seed_tok, 101, 1, 10));
	cut_assert_false(m->seed_attach_served(seed_tok2, 100, 1, 10));		// another token: names no live serve
	cut_assert_equal_int(2, seed_stats(m).pins_held);
	cut_assert_true(m->seed_attach_served(seed_tok, 100, 3, 30));		// the first slice from cp_seq
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->seed_attach_served(seed_tok, 100, 1, 10));		// not twice
	cut_assert_false(m->seed_attach_poll(seed_tok));
	m->seed_attach_close(seed_tok);
	m->seed_attach_close(seed_tok);
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->file_deletions_enabled());				// the observer's pin is still there: no extra enable
	const storage_rocksdb::seed_serve_stats st = seed_stats(m);
	cppcut_assert_equal((uint64_t)2, st.reader_attached);		// counts every slice from cp_seq (the first and the retry); only the first releases
	cppcut_assert_equal((uint64_t)4, st.reader_slices);			// the slices of the live token: lsn 99, 101, 100 and 100 again (the other token is no reader)
	m->serve_pin_drop(outer);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	drop_rocksdb(m, wal_master_dir);
}

// the attach window ends at the timeout (once), and the serve end releases a pin still held (once)
void test_seed_attach_timeout_and_serve_end_release_once() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	uint64_t outer = 0;
	cut_assert_equal_int(0, m->serve_pin_take(outer));
	m->set_seed_attach_timeout_ms(60);
	cut_assert_equal_int(0, m->seed_attach_open(seed_tok));
	m->seed_attach_set_seq(seed_tok, 5);
	cut_assert_false(m->seed_attach_poll(seed_tok));			// inside the window
	cppcut_assert_equal((uint64_t)0, seed_stats(m).attach_timeouts);
	usleep(150 * 1000);
	cut_assert_true(m->seed_attach_poll(seed_tok));
	cut_assert_false(m->seed_attach_poll(seed_tok));			// once
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	// a slice from cp_seq after the timeout releases nothing more
	cut_assert_false(m->seed_attach_served(seed_tok, 5, 1, 1));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	m->seed_attach_close(seed_tok);
	cut_assert_false(m->seed_attach_known(seed_tok));
	cut_assert_false(m->file_deletions_enabled());				// the observer only
	// the serve ends before any slice: the close releases
	cut_assert_equal_int(0, m->seed_attach_open(seed_tok2));
	cut_assert_equal_int(2, seed_stats(m).pins_held);
	m->seed_attach_close(seed_tok2);
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);	// not a timeout
	m->serve_pin_drop(outer);
	cut_assert_true(m->file_deletions_enabled());
	drop_rocksdb(m, wal_master_dir);
}

// the slots by class: one per class by default; a whole-pin serve (an in-cluster rebuild, the push) takes the slot of its class and
// excludes only another whole-pin serve
void test_seed_serve_slots_by_class() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	string a, b, c, d;
	uint64_t sa = 0, sb = 0, sc = 0, sd = 0;
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(a, sa, storage_rocksdb::serve_in_cluster, false));
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_in_cluster, false));	// same class: busy as today
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(c, sc, storage_rocksdb::serve_external, false));		// the other class runs at once
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(d, sd, storage_rocksdb::serve_external, false));
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(d, sd));												// a whole-pin serve needs the node empty
	cut_assert_true(m->is_snapshot_serving());
	storage_rocksdb::seed_serve_stats st = seed_stats(m);
	cppcut_assert_equal((uint64_t)2, st.slot_busy[0]);		// the in-cluster refusal and the whole-pin one (class in-cluster by default)
	cppcut_assert_equal((uint64_t)1, st.slot_busy[1]);
	cut_assert_equal_int(1, st.serving[0]);
	cut_assert_equal_int(1, st.serving[1]);
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(a));
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_in_cluster, false));	// the slot is back
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(b));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(c));
	cut_assert_false(m->is_snapshot_serving());
	// a whole-pin serve takes the slot of its class only (CI 51758305569 C3: an in-cluster rebuild, which sends no seed token,
	// must not wait for an external seed)
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(a, sa, storage_rocksdb::serve_external, true));
	// two whole-pin serves of different classes: still excluded (the old reasoning of the pin: one pinned serve at a time)
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(c, sc, storage_rocksdb::serve_in_cluster, true));
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_in_cluster, false));		// the other class runs at once
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(c, sc, storage_rocksdb::serve_external, false));		// its own class is full
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(b));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(a));
	// the other way round: an in-cluster whole-pin serve (the rebuild) running, the external attach serve is admitted
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_in_cluster, true));
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(a, sa, storage_rocksdb::serve_external, false));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(a));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(b));
	cut_assert_false(m->is_snapshot_serving());
	// configured sizes
	m->set_snapshot_serve_slots(2, 1);
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(a, sa, storage_rocksdb::serve_in_cluster, false));
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_in_cluster, false));
	cut_assert_equal_int(-2, m->create_snapshot_checkpoint(c, sc, storage_rocksdb::serve_in_cluster, false));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(a));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(b));
	cut_assert_false(m->is_snapshot_serving());
	drop_rocksdb(m, wal_master_dir);
}

// space admission: free >= floor + sum(S_cp running) + S_cp, else busy (space)
void test_seed_serve_space_admission() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	const int64_t avail = m->rebuild_space_available();
	cut_assert_operator(avail, >, 0);
	const uint64_t unit = static_cast<uint64_t>(avail) / 16 < (64ULL << 20) ? static_cast<uint64_t>(avail) / 16 : (64ULL << 20);
	if (unit < (8ULL << 20)) {
		cut_notify("space admission: free space %lld is too small to place the margins", (long long)avail);
		drop_rocksdb(m, wal_master_dir);
		return;
	}
	m->set_rebuild_reserve_bytes(avail - 4 * (int64_t)unit);
	string a, b, why;
	uint64_t sa = 0, sb = 0;
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(a, sa, storage_rocksdb::serve_in_cluster, false));
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(b, sb, storage_rocksdb::serve_external, false));
	cut_assert_true(m->snapshot_serve_admit_space(a, unit, why));			// floor + 1u
	cut_assert_true(m->snapshot_serve_admit_space(b, unit, why));			// floor + 1u (running) + 1u
	string c;
	uint64_t sc = 0;
	m->set_snapshot_serve_slots(2, 1);
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(c, sc, storage_rocksdb::serve_in_cluster, false));
	why.clear();
	cut_assert_false(m->snapshot_serve_admit_space(c, 3 * unit, why));		// floor + 2u + 3u > free
	cut_assert_false(why.empty());
	cppcut_assert_equal((uint64_t)1, seed_stats(m).space_busy);
	cut_assert_true(m->snapshot_serve_admit_space(c, unit, why));			// floor + 2u + 1u fits
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(a));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(b));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(c));
	drop_rocksdb(m, wal_master_dir);
}

namespace {
	// every name created in dir while this lives (a checkpoint that is removed again is still seen)
	struct created_names {
		int fd;
		created_names(const char* dir): fd(inotify_init1(IN_NONBLOCK)) {
			if (fd >= 0 && inotify_add_watch(fd, dir, IN_CREATE | IN_MOVED_TO) < 0) {
				::close(fd);
				fd = -1;
			}
		}
		~created_names() { if (fd >= 0) ::close(fd); }
		// how many of the names seen since the last call start with prefix
		int count(const string& prefix) {
			int n = 0;
			char b[8192] __attribute__((aligned(__alignof__(struct inotify_event))));
			ssize_t r;
			while ((r = read(fd, b, sizeof(b))) > 0) {
				for (char* p = b; p < b + r;) {
					const struct inotify_event* e = reinterpret_cast<const struct inotify_event*>(p);
					if (e->len > 0 && string(e->name).compare(0, prefix.size(), prefix) == 0) n++;
					p += sizeof(struct inotify_event) + e->len;
				}
			}
			return n;
		}
	};
}

// a serve refused for space changes nothing on the source: no checkpoint directory and no memtable flush
// (a flush grows the WAL/SST bytes the receiver's next, serial, attempt has to fit)
void test_seed_serve_space_refusal_leaves_the_source_unflushed() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 3);
	const uint64_t entries = m->int_property_for_test("rocksdb.num-entries-active-mem-table");
	const uint64_t sst = m->int_property_for_test("rocksdb.live-sst-files-size");
	const uint64_t blob = m->int_property_for_test("rocksdb.live-blob-file-size");
	cut_assert_operator(entries, >, (uint64_t)0);
	m->set_rebuild_reserve_bytes(m->rebuild_space_available() + (1LL << 40));
	created_names created(wal_master_dir);
	cut_assert_operator(created.fd, >=, 0);
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);
		op.offer_seed(seed_tok);
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR busy space") == 0, cut_message("[%s]", out.c_str()));
	}
	cut_assert_equal_int(0, created.count("snapshot.serve."));
	cppcut_assert_equal(entries, m->int_property_for_test("rocksdb.num-entries-active-mem-table"));
	cppcut_assert_equal(sst, m->int_property_for_test("rocksdb.live-sst-files-size"));
	cppcut_assert_equal(blob, m->int_property_for_test("rocksdb.live-blob-file-size"));
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_false(m->seed_attach_known(seed_tok));
	cppcut_assert_equal((uint64_t)1, seed_stats(m).space_busy);
	cppcut_assert_equal((uint64_t)1, seed_stats(m).slot_busy[0]);
	drop_rocksdb(m, wal_master_dir);
}

// the estimate counts what the checkpoint would hold: the memtables (flushed by it) and, once flushed, the files —
// values of 4 KB and more are in blob files, not SSTs. A serve the slots refuse anyway is not answered "space"
void test_seed_serve_space_estimate() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 3);
	const int64_t margin = 256 * 1024;
	string why;
	m->set_rebuild_reserve_bytes(0);
	cut_assert_true(m->snapshot_serve_admit_estimate(storage_rocksdb::serve_in_cluster, why));
	cppcut_assert_equal((uint64_t)0, seed_stats(m).space_busy);
	// in the memtables only
	m->set_rebuild_reserve_bytes(m->rebuild_space_available() - margin);
	cut_assert_false(m->snapshot_serve_admit_estimate(storage_rocksdb::serve_in_cluster, why));
	cut_assert_true(why.find("estimate") != string::npos, cut_message("[%s]", why.c_str()));
	// in the blob and SST files
	m->set_rebuild_reserve_bytes(0);
	string cp;
	uint64_t seq = 0;
	cut_assert_equal_int(0, m->create_snapshot_checkpoint(cp, seq, storage_rocksdb::serve_in_cluster, false));
	cut_assert_operator(m->int_property_for_test("rocksdb.live-blob-file-size"), >, (uint64_t)(2 << 20));
	m->set_rebuild_reserve_bytes(m->rebuild_space_available() - margin);
	// the in-cluster slot is taken: create answers "busy", the estimate does not turn it into "space"
	cut_assert_true(m->snapshot_serve_admit_estimate(storage_rocksdb::serve_in_cluster, why));
	cut_assert_false(m->snapshot_serve_admit_estimate(storage_rocksdb::serve_external, why));
	cut_assert_equal_int(0, m->remove_snapshot_checkpoint(cp));
	cut_assert_false(m->snapshot_serve_admit_estimate(storage_rocksdb::serve_in_cluster, why));
	cppcut_assert_equal((uint64_t)3, seed_stats(m).space_busy);
	drop_rocksdb(m, wal_master_dir);
}

// the serve end to end over a stream: the token is answered with the capability, the pin is gone at the end, and the
// slot and the registry are free; an old-style request is answered with the plain header
void test_seed_serve_header_and_balance() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	cut_assert_equal_int(0, storage_set_string(m, "k", "v"));
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);
		op.offer_seed(seed_tok);
		cut_assert_equal_int(0, op._run_server());
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		const string header = out.substr(0, out.find("\r\n"));
		uint64_t cp = 0, total = 0;
		string mid, tok;
		bool has = false;
		cut_assert_true(parse_seed_header(header, cp, mid, has, tok, total), cut_message("[%s]", header.c_str()));
		cut_assert_true(has, cut_message("[%s]", header.c_str()));
		cut_assert_equal_string(seed_tok, tok.c_str());
		cut_assert_operator(total, >, (uint64_t)0);
		cut_assert_equal_string(m->get_master_id().c_str(), mid.c_str());
		cut_assert_true(out.size() >= 5 && out.compare(out.size() - 5, 5, "END\r\n") == 0);
	}
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(m->seed_attach_known(seed_tok));
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);		// no token: as before
		cut_assert_equal_int(0, op._run_server());
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		const string header = out.substr(0, out.find("\r\n"));
		uint64_t cp = 0, total = 0;
		string mid, tok;
		bool has = true;
		cut_assert_true(parse_seed_header(header, cp, mid, has, tok, total));
		cut_assert_false(has, cut_message("an old-style request is answered with the plain header: [%s]", header.c_str()));
		cut_assert_equal_int(0, (int)header.compare(0, 9, "SNAPSHOT "));
		cut_assert_equal_int(-1, (int)header.find("seed"));
	}
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	drop_rocksdb(m, wal_master_dir);
}

namespace {
	// a serve to a receiver that read the header and then stops reading: it stays up until the peer goes
	// reads and drops everything a serve sends to fd until the peer is closed
	struct stream_drainer {
		int			fd;
		pthread_t	th;
		bool		started;
		stream_drainer(): fd(-1), started(false) {}
		void start(int f) {
			fd = f;
			cut_assert_equal_int(0, pthread_create(&th, NULL, &stream_drainer::run, this));
			started = true;
		}
		static void* run(void* a) {
			stream_drainer* self = static_cast<stream_drainer*>(a);
			char buf[65536];
			for (;;) {
				ssize_t n = read(self->fd, buf, sizeof(buf));
				if (n <= 0 && !(n < 0 && errno == EINTR)) {
					break;
				}
			}
			return NULL;
		}
		void join() {
			if (started) {
				pthread_join(th, NULL);
				started = false;
			}
		}
		~stream_drainer() { join(); }
	};

	struct held_serve {
		serve_pair		sp;
		seed_serve_op*	op;
		serve_run		sr;
		string			header;
		uint64_t		cp_seq;
		bool			has_seed;
		string			token;
		uint64_t		total;
		string			master_id;
		bool			started;
		held_serve(): op(NULL), cp_seq(0), has_seed(false), total(0), started(false) {}
		void start(storage_rocksdb* m, const string& offer) {
			signal(SIGPIPE, SIG_IGN);		// as flared: a write to a peer that went away is an error, not a signal
			connection_tcp* t = new connection_tcp(sp.afd, sp.addr);
			shared_connection c(t);
			op = new seed_serve_op(c, m);
			if (!offer.empty()) {
				op->offer_seed(offer);
			}
			sr.done = false;
			sr.result = 0;
			cut_assert_equal_int(0, pthread_create(&sr.th, NULL, &held_serve::run, this));
			started = true;
			header = read_line_fd(sp.cfd);
			parse_seed_header(header, cp_seq, master_id, has_seed, token, total);
		}
		static void* run(void* a) {
			held_serve* self = static_cast<held_serve*>(a);
			self->sr.result = self->op->_run_server();
			self->sr.done = true;
			return NULL;
		}
		void finish() {
			if (started) {
				sp.close_peer();
				pthread_join(sr.th, NULL);
				started = false;
			}
			delete op;
			op = NULL;
		}
		~held_serve() { finish(); }
	};
}

// the whole life of an attach serve: pinned while the reader has not attached; a slice of another token or another
// lsn does not release; the first slice from cp_seq does, while the serve goes on; the serve end then releases nothing
// more; the WAL range after cp_seq is served from cp_seq + 1
void test_seed_serve_pin_ends_with_the_first_slice_from_cp_seq() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_true(hs.has_seed, cut_message("[%s]", hs.header.c_str()));
	cut_assert_equal_string(seed_tok, hs.token.c_str());
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->file_deletions_enabled());
	// writes after cp_seq
	cut_assert_equal_int(0, storage_set_string(m, "after1", "v"));
	cut_assert_equal_int(0, storage_set_string(m, "after2", "v"));
	// the reader of ANOTHER token: seed_unknown, counted, nothing released
	string out = seed_wal_request(m, hs.cp_seq, seed_tok2);
	cut_assert_true(out.find("SERVER_ERROR seed_unknown") == 0, cut_message("[%s]", out.c_str()));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cppcut_assert_equal((uint64_t)1, seed_stats(m).reader_unknown);
	// a slice of the right token from ANOTHER lsn (a position the serve did not name): served, not an attach
	out = seed_wal_request(m, hs.cp_seq + 1, hs.token);
	cut_assert_true(out.find("END") != string::npos, cut_message("[%s]", out.c_str()));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->file_deletions_enabled());
	// the first slice from cp_seq: the WAL after it starts at cp_seq + 1, and the pin ends
	out = seed_wal_request(m, hs.cp_seq, hs.token);
	const vector<uint64_t> lsns = served_lsns(out);
	cut_assert_false(lsns.empty(), cut_message("[%s]", out.c_str()));
	cppcut_assert_equal(hs.cp_seq + 1, lsns.front());
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(hs.sr.done);				// the serve itself goes on streaming
	cut_assert_true(m->seed_attach_known(hs.token));
	// a second slice from cp_seq (a retry) releases nothing more
	seed_wal_request(m, hs.cp_seq, hs.token);
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	// the receiver goes away: the serve ends, the entry is closed, the slot is free
	hs.finish();
	cut_assert_false(m->seed_attach_known(hs.token));
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
	cut_assert_true(m->file_deletions_enabled());
	// the same token is a token like any other once its serve is gone
	out = seed_wal_request(m, hs.cp_seq, hs.token);
	cut_assert_true(out.find("SERVER_ERROR seed_unknown") == 0);
	drop_rocksdb(m, wal_master_dir);
}

namespace {
	// a connection whose Nth write (1-based; writeline counts) fails: a peer that went away part-way through a reply
	// fails the write number `fail_at` (0 = none), or the write of the line `fail_line` (without its line end; "" = none)
	struct failing_sstream : public connection_sstream {
		int		fail_at;
		int		calls;
		string	fail_line;
		bool	line_failed;
		failing_sstream(const string& in, int at, const string& line = "")
			: connection_sstream(in), fail_at(at), calls(0), fail_line(line), line_failed(false) { }
		bool is_fail_line(const char* p, int n) {
			if (fail_line.empty()) {
				return false;
			}
			string w(p, n);
			while (!w.empty() && (w[w.size() - 1] == '\n' || w[w.size() - 1] == '\r')) {
				w.erase(w.size() - 1);
			}
			return w == fail_line;
		}
		virtual int write(const char* p, int bufsiz, bool buffered = false) {
			if (++calls == fail_at) {
				return -1;
			}
			if (is_fail_line(p, bufsiz)) {
				line_failed = true;
				return -1;
			}
			return connection_sstream::write(p, bufsiz, buffered);
		}
		virtual int writeline(const char* p) {
			if (++calls == fail_at) {
				return -1;
			}
			if (is_fail_line(p, strlen(p))) {
				line_failed = true;
				return -1;
			}
			return connection_sstream::writeline(p);
		}
	};

	// one slice request over a connection that fails at write number `fail_at` (0 = none) or at the line `fail_line`;
	// returns the serve's result; *line_failed tells whether the failure was injected at that line
	int seed_wal_request_failing(storage_rocksdb* s, uint64_t lsn, const string& token, int fail_at, int* writes,
								 const string& fail_line = "", bool* line_failed = NULL) {
		char req[512];
		snprintf(req, sizeof(req), " %llu %s - 10 1048576 seed %s\r\n", (unsigned long long)lsn, s->get_master_id().c_str(), token.c_str());
		failing_sstream* f = new failing_sstream(req, fail_at, fail_line);
		shared_connection c(f);
		seed_wal_op op(c, s);
		cut_assert_equal_int(0, op._parse_text_server_parameters());
		const int r = op._run_server();
		if (writes != NULL) {
			*writes = f->calls;
		}
		if (line_failed != NULL) {
			*line_failed = f->line_failed;
		}
		return r;
	}
}

// a slice cut short (a send fails in the middle, or the END does not go out) neither counts nor releases the attach
// pin: the WAL stays until a retry from the same cp_seq is served completely, and that one releases exactly once
void test_seed_serve_incomplete_slice_keeps_the_pin_until_a_complete_retry() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_true(hs.has_seed, cut_message("[%s]", hs.header.c_str()));
	cut_assert_equal_int(0, storage_set_string(m, "after1", "v"));
	cut_assert_equal_int(0, storage_set_string(m, "after2", "v"));
	const uint64_t slices0 = seed_stats(m).reader_slices;
	// fail at the first writes of the reply to the request from cp_seq:
	// 1 = the EPOCH line, 2 = LSN, 3 = the BATCH header, 4 = the BATCH body
	const int cuts[] = { 1, 2, 3, 4 };
	for (size_t i = 0; i < sizeof(cuts) / sizeof(cuts[0]); i++) {
		const int r = seed_wal_request_failing(m, hs.cp_seq, hs.token, cuts[i], NULL);
		cut_assert_true(r < 0, cut_message("cut at write %d: result %d", cuts[i], r));
		cut_assert_equal_int(1, seed_stats(m).pins_held);
		cut_assert_false(m->file_deletions_enabled());
		cppcut_assert_equal((uint64_t)0, seed_stats(m).reader_attached);
		cppcut_assert_equal(slices0, seed_stats(m).reader_slices);
	}
	// fail at the END line itself (found by its content, not by a write count), and check it was the END that failed
	bool end_failed = false;
	const int re = seed_wal_request_failing(m, hs.cp_seq, hs.token, 0, NULL, "END", &end_failed);
	cut_assert_true(end_failed, cut_message("the END line was not written (result %d)", re));
	cut_assert_true(re < 0, cut_message("END failed: result %d", re));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->file_deletions_enabled());
	cppcut_assert_equal((uint64_t)0, seed_stats(m).reader_attached);
	cppcut_assert_equal(slices0, seed_stats(m).reader_slices);
	// the retry from the same cp_seq that goes out in full releases, once
	cut_assert_operator(seed_wal_request_failing(m, hs.cp_seq, hs.token, 0, NULL), >=, 0);
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cppcut_assert_equal((uint64_t)1, seed_stats(m).reader_attached);
	cppcut_assert_equal(slices0 + 1, seed_stats(m).reader_slices);
	seed_wal_request_failing(m, hs.cp_seq, hs.token, 0, NULL);		// a further complete slice is counted, releases nothing more
	cppcut_assert_equal((uint64_t)2, seed_stats(m).reader_attached);
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	hs.finish();
	drop_rocksdb(m, wal_master_dir);
}

// the client disconnects before any slice: the pin is released at the serve end, exactly once
void test_seed_serve_pin_released_when_the_client_goes_away() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	uint64_t outer = 0;
	cut_assert_equal_int(0, m->serve_pin_take(outer));
	const int saved = op_repl_snapshot::reseed_progress_timeout_ms;
	op_repl_snapshot::reseed_progress_timeout_ms = 1500;
	{
		held_serve hs;
		hs.start(m, seed_tok);
		cut_assert_true(hs.has_seed);
		cut_assert_equal_int(2, seed_stats(m).pins_held);
		hs.finish();			// the client goes away
	}
	op_repl_snapshot::reseed_progress_timeout_ms = saved;
	cut_assert_equal_int(1, seed_stats(m).pins_held);			// the observer's only
	cut_assert_false(m->file_deletions_enabled());				// and no enable too many: the observer's pin still holds
	cut_assert_false(m->seed_attach_known(seed_tok));
	cut_assert_false(m->is_snapshot_serving());
	m->serve_pin_drop(outer);
	cut_assert_true(m->file_deletions_enabled());
	drop_rocksdb(m, wal_master_dir);
}

// the attach window of a running serve times out; the serve goes on
void test_seed_serve_attach_timeout_releases_while_the_serve_goes_on() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	m->set_seed_attach_timeout_ms(200);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	// the serve polls the window as it streams: a reader that reads on lets it run
	const uint64_t t0 = serve_mono_ms();
	char buf[65536];
	while (seed_stats(m).pins_held > 0 && serve_mono_ms() - t0 < 15000) {
		if (::recv(hs.sp.cfd, buf, sizeof(buf), MSG_DONTWAIT) <= 0) {
			usleep(20 * 1000);
		}
	}
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);
	cut_assert_true(m->file_deletions_enabled());
	hs.finish();
	cut_assert_true(m->file_deletions_enabled());
	drop_rocksdb(m, wal_master_dir);
}

// a low bandwidth limit makes the CRC pass of one file last seconds, with no send in it: the attach window still ends
// on time INSIDE the pass (not after it), once; the serve goes on, and its end releases nothing more
void test_seed_serve_attach_timeout_ends_inside_a_bandwidth_limited_crc_pass() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 4);
	m->set_snapshot_bwlimit(1024);				// ~1 MB/s: the CRC pass of the 4 MB lasts ~4 s
	m->set_seed_attach_timeout_ms(300);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_true(hs.has_seed, cut_message("[%s]", hs.header.c_str()));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	// the receiver reads (and drops) the stream, so the serve never waits on a full socket: what this test
	// times is the bandwidth-limited CRC pass alone (a send blocked on a receiver that does not read is
	// bounded by the write progress timeout, not by this window)
	stream_drainer dr;
	dr.start(hs.sp.cfd);
	const uint64_t t0 = serve_mono_ms();
	while (seed_stats(m).pins_held > 0 && serve_mono_ms() - t0 < 15000) {
		usleep(20 * 1000);
	}
	const uint64_t took = serve_mono_ms() - t0;
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_operator(took, <, (uint64_t)2500, cut_message("released after %llu ms: not inside the CRC pass", (unsigned long long)took));
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(hs.sr.done);				// the transfer goes on
	cut_assert_true(m->seed_attach_known(hs.token));
	usleep(1200 * 1000);						// further polls of the pass release nothing more
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);
	::shutdown(hs.sp.cfd, SHUT_RDWR);			// wakes the drainer's read (a close alone does not)
	dr.join();
	hs.finish();
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cppcut_assert_equal((uint64_t)1, seed_stats(m).attach_timeouts);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(m->seed_attach_known(hs.token));
	m->set_snapshot_bwlimit(0);
	drop_rocksdb(m, wal_master_dir);
}

// a receiver that closes its connection during the bandwidth-limited CRC pass ends the serve inside the pass: the slot, the
// checkpoint and the pin are released at once, not when the pass is done (CI 51758305569: a killed receiver left the
// external slot busy through the next tests; the pass lasts minutes at the throttle of that suite). Both the whole-pin
// serve (no token) and the attach serve.
void test_seed_serve_ends_when_the_receiver_closes_during_the_crc_pass() {
	for (int attach = 0; attach < 2; attach++) {
		storage_rocksdb* m = make_rocksdb(wal_master_dir);
		fill_incompressible(m, 4);
		m->set_snapshot_bwlimit(128);				// ~128 KB/s: the CRC pass of the 4 MB lasts ~30 s
		held_serve hs;
		hs.start(m, attach ? seed_tok : string());
		cut_assert_true(m->is_snapshot_serving());
		cut_assert_false(hs.sr.done);
		const uint64_t t0 = serve_mono_ms();
		hs.sp.close_peer();							// the receiver goes away; nothing was ever written after the header
		while (!hs.sr.done && serve_mono_ms() - t0 < 10000) {
			usleep(20 * 1000);
		}
		const uint64_t took = serve_mono_ms() - t0;
		cut_assert_true(hs.sr.done, cut_message("attach=%d: the serve did not end within 10 s of the receiver's close", attach));
		cut_assert_operator(took, <, (uint64_t)5000, cut_message("attach=%d: ended after %llu ms", attach, (unsigned long long)took));
		hs.finish();
		cut_assert_false(m->is_snapshot_serving());
		cut_assert_equal_int(0, seed_stats(m).pins_held);
		cut_assert_true(m->file_deletions_enabled());
		cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
		string cp;
		uint64_t seq = 0;
		cut_assert_equal_int(0, m->create_snapshot_checkpoint(cp, seq));		// the slot is free: not -2
		cut_assert_equal_int(0, m->remove_snapshot_checkpoint(cp));
		m->set_snapshot_bwlimit(0);
		drop_rocksdb(m, wal_master_dir);
	}
}

// rocksdb-snapshot-attach-pin = off: a request with a token keeps the whole-serve pin and is answered with the plain
// header; the token names no serve
void test_seed_serve_attach_pin_off_keeps_the_whole_serve_pin() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	m->set_snapshot_attach_pin(false);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_false(hs.has_seed, cut_message("[%s]", hs.header.c_str()));
	cut_assert_equal_int(1, seed_stats(m).pins_held);
	cut_assert_false(m->file_deletions_enabled());
	const string out = seed_wal_request(m, hs.cp_seq, seed_tok);
	cut_assert_true(out.find("SERVER_ERROR seed_unknown") == 0, cut_message("[%s]", out.c_str()));
	cut_assert_equal_int(1, seed_stats(m).pins_held);				// still the whole-serve pin
	cut_assert_false(m->file_deletions_enabled());
	hs.finish();
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(m->is_snapshot_serving());
	drop_rocksdb(m, wal_master_dir);
}

// slots at the op: a second serve of the same class is answered busy (the pin it took is given back); a serve that
// keeps the whole-serve pin is alone on the node; a serve that does not fit the space is answered busy space
void test_seed_serve_busy_and_space_replies() {
	storage_rocksdb* m = make_rocksdb(wal_master_dir);
	fill_incompressible(m, 6);
	held_serve hs;
	hs.start(m, seed_tok);
	cut_assert_true(hs.has_seed);
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);
		op.offer_seed(seed_tok2);
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR busy") == 0, cut_message("[%s]", out.c_str()));
	}
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);			// an old receiver: needs the node empty
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR busy") == 0, cut_message("[%s]", out.c_str()));
	}
	cut_assert_equal_int(1, seed_stats(m).pins_held);			// only the running serve's: the refused ones gave theirs back
	cut_assert_false(m->seed_attach_known(seed_tok2));
	hs.finish();
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	// space
	m->set_rebuild_reserve_bytes(m->rebuild_space_available() + (1LL << 40));
	{
		shared_connection c(new connection_sstream(""));
		seed_serve_op op(c, m);
		op.offer_seed(seed_tok);
		op._run_server();
		const string out = static_cast<connection_sstream*>(c.get())->get_output();
		cut_assert_true(out.find("SERVER_ERROR busy space") == 0, cut_message("[%s]", out.c_str()));
	}
	cut_assert_equal_int(0, seed_stats(m).pins_held);
	cut_assert_true(m->file_deletions_enabled());
	cut_assert_false(m->is_snapshot_serving());
	cut_assert_false(m->seed_attach_known(seed_tok));
	cut_assert_equal_int(0, count_serve_dirs(wal_master_dir));
	cppcut_assert_equal((uint64_t)1, seed_stats(m).space_busy);
	drop_rocksdb(m, wal_master_dir);
}

// A WAL range after cp_seq is kept while the attach pin is held, and may be purged after the release: the reader then
// gets lsn_purged (never a slice that starts above its position)
void test_seed_wal_after_cp_seq_is_kept_while_pinned_and_lsn_purged_after() {
	const char dir[] = "tmp_rocksdb_seed_attach_purge";
	storage_rocksdb* s = make_small_wal(dir);
	cut_assert_equal_int(0, s->open());
	cut_assert_equal_int(0, storage_set_string(s, "base", "v"));
	cut_assert_equal_int(0, s->seed_attach_open(seed_tok));
	string cp;
	uint64_t cp_seq = 0;
	cut_assert_equal_int(0, s->create_snapshot_checkpoint(cp, cp_seq, storage_rocksdb::serve_external, false));
	s->seed_attach_set_seq(seed_tok, cp_seq);
	fill_and_archive(s, "pa");
	fill_and_archive(s, "pb");
	sleep(3);		// past the 1 s TTL and the 1 MB cap: unpinned, the archive would go
	cut_assert_true(serves_from(s, cp_seq), cut_message("the WAL after cp_seq is purged while the attach pin is held"));
	{
		const string out = seed_wal_request(s, cp_seq, seed_tok);
		const vector<uint64_t> l = served_lsns(out);
		cut_assert_false(l.empty(), cut_message("[%s]", out.substr(0, 200).c_str()));
		cppcut_assert_equal(cp_seq + 1, l.front());
	}
	// the first slice from cp_seq released the pin (it is the one just served): the range may now go. The purge of
	// the archive by the TTL runs at the open (as in test_wal_pin_open_control_purges_archived_wal)
	cut_assert_equal_int(0, seed_stats(s).pins_held);
	cut_assert_true(s->file_deletions_enabled());
	s->remove_snapshot_checkpoint(cp);
	s->seed_attach_close(seed_tok);
	s->close();
	sleep(3);
	cut_assert_equal_int(0, s->open());
	cut_assert_false(serves_from(s, cp_seq), cut_message("the range after cp_seq was still served after the release, the TTL and a reopen"));
	const string purged = seed_wal_request(s, cp_seq, "");
	cut_assert_true(purged.find("SERVER_ERROR lsn_purged") != string::npos, cut_message("[%s]", purged.substr(0, 200).c_str()));
	const vector<uint64_t> after = served_lsns(purged);
	cut_assert_true(after.empty());		// no slice, so no silent gap
	s->close();
	delete s;
	cut_remove_path(dir, NULL);
}


	void teardown()
	{
		release_leftover_handles();		// before the directories go: see open_handles()
		delete rocksdb_tester;
		cut_remove_path(tmp_dir, NULL);
		// the external-follower registry is process-wide: a test that failed before its own reset() must not leave
		// 127.0.0.1 an external peer with a bandwidth cap for the serve tests that follow (they would run throttled
		// and, with the sockets of the failed test still open, hang)
		external_follower_registry::instance().reset();
		// Clean up any leftover WAL replication test dirs in case a test
		// aborted before drop_rocksdb() was called.
		cut_remove_path(wal_master_dir, NULL);
		cut_remove_path(wal_slave_dir, NULL);
		delete stats_object;
	}
}
// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent

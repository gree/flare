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
 *  storage_rocksdb.cc
 *
 *  implementation of gree::flare::storage_rocksdb
 *
 *  $Id$
 */
#include "app.h"
#include <sys/statvfs.h>
#include <sys/vfs.h>
#include "storage_rocksdb.h"
#include "live_count.h"
#include "copy_switch_fs.h"
#include "wal_archive.h"
#include <time.h>

#include <rocksdb/utilities/checkpoint.h>

#include <uuid/uuid.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/types.h>
#include <dirent.h>
#include <cerrno>
#include <cstring>
#include <cstdio>
#include <algorithm>
#include <sstream>
#include <map>
#include <vector>

namespace gree {
namespace flare {

// T17 lock timing helpers (diagnostic only).
static inline uint64_t repl_now_us() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}
static inline void repl_atomic_max(uint64_t* p, uint64_t v) {
	uint64_t cur = __sync_fetch_and_add(p, 0);
	while (v > cur && !__sync_bool_compare_and_swap(p, cur, v)) {
		cur = __sync_fetch_and_add(p, 0);
	}
}

// {{{ reserved keys
// Keys used by the WAL replication subsystem for per-slave metadata.
// They are hidden from get/set/remove/iter/truncate so that user-visible
// operations cannot accidentally clobber or observe them.
const char* const storage_rocksdb::kReplLastLsnKey  = "__flare_repl_last_lsn";
const char* const storage_rocksdb::kReplMasterIdKey = "__flare_repl_master_id";
// Generations (design §3.1) and the restore completion marker (§3.9(D)).
const char* const storage_rocksdb::kReplSourceEpochKey = "__flare_repl_source_epoch";
const char* const storage_rocksdb::kReplSourceEpochReasonKey = "__flare_repl_source_epoch_reason";
const char* const storage_rocksdb::kReplIncarnationKey = "__flare_repl_incarnation";
const char* const storage_rocksdb::kReplRestoreDoneKey = "__flare_repl_restore_done";
// Rebuild evidence: "<master_id> <source epoch> <own epoch>" — the clean
// full-dump source, bound to THIS node's own source epoch at recording time.
const char* const storage_rocksdb::kReplRebuiltFromKey = "__flare_repl_rebuilt_from";
// Same format, the evidence of the stored copy while a rebuild is in progress.
const char* const storage_rocksdb::kReplRebuiltFromSuspendedKey = "__flare_repl_rebuilt_from_suspended";
const char* const storage_rocksdb::kCopyIdKey = "__flare_copy_id";
const char* const storage_rocksdb::kReplPendingHistoryKey = "__flare_repl_pending_history";
const char* const storage_rocksdb::kReplContinuedKey = "__flare_repl_continued";
// rc81 rollback compatibility: these two rows live in the flare_repl_meta family under a key
// no text-protocol client can produce (a control byte), NOT in the data family. rc81 reads that
// family only as per-key "<epoch>|<label>|<deleted>" rows and ignores a value that does not end in
// "|1", so it never shows them as user keys. The old data-family names (__flare_repl_handover_done,
// __flare_count_record) are NOT reserved: rc81 did not reserve them, so a value under either is a
// user's and is kept and shown. No release tag ever wrote them as internal rows (only unreleased
// development builds did).
const char* const storage_rocksdb::kReplHandoverDoneKey = "\001flare.handover_done";
const char* const storage_rocksdb::kReplContinuationKey = "__flare_repl_continuation";
const char* const storage_rocksdb::kStandbyContinuationKey = "__flare_standby_continuation";
const uint64_t storage_rocksdb::kContinuationGraceMs = 120000;
// Receipts of COMPLETED bulks (truncate / flush_all): "<pred copy> <succ copy>
// <new epoch>" per line, the last kBulkChainKeep, written only AFTER the new
// epoch was recorded (docs/design-authoritative-history.md: the operator
// adopts a bulk of the authoritative holder only through this chain).
const char* const storage_rocksdb::kBulkChainKey = "__flare_bulk_chain";
// A bulk in progress: "<pred copy> <epoch before>", written BEFORE the copy id
// moves; replaced by the receipt (one atomic batch) once the epoch advanced.
const char* const storage_rocksdb::kBulkPendingKey = "__flare_bulk_pending";
// Partition binding and the restored-copy flag (restore provenance: a copy
// restored from a backup serves as a master only of the partition, under the
// routing layout, its data was taken from).
const char* const storage_rocksdb::kPartitionBindingKey = "__flare_partition_binding";
const char* const storage_rocksdb::kRestoredUnverifiedKey = "__flare_restored_unverified";
const char* const storage_rocksdb::kUserWriteStateKey = "__flare_user_write_state";
const char* const storage_rocksdb::kCountRecordKey = "\001flare.count_record";
// rc81 rollback compatibility: the durable count is never armed by rc82 (see durable_count_arm)
static bool g_allow_durable_count_arm = false;
void storage_rocksdb::set_allow_durable_count_arm_for_test(bool on) { g_allow_durable_count_arm = on; }
const char* const storage_rocksdb::kRestoreReservedPrefix = "restore_reserved:";
const char* const storage_rocksdb::kQuarantineMarkerFile = "quarantine.marker";
const char* const storage_rocksdb::kApprovalsFile = "approvals.log";
const char* const storage_rocksdb::kDiscardedMarkerFile = "copy.discarded";
// Name of the replication-metadata column family (design §3.7).
const char* const storage_rocksdb::kReplMetaCfName = "flare_repl_meta";

bool storage_rocksdb::is_reserved_key(const string& key) {
	return key == kReplLastLsnKey || key == kReplMasterIdKey
		|| key == kReplSourceEpochKey || key == kReplSourceEpochReasonKey || key == kReplIncarnationKey
		|| key == kReplRestoreDoneKey || key == kReplRebuiltFromKey || key == kReplRebuiltFromSuspendedKey || key == kCopyIdKey
		|| key == kBulkChainKey || key == kBulkPendingKey
		|| key == kPartitionBindingKey || key == kRestoredUnverifiedKey || key == kReplPendingHistoryKey
		|| key == kReplContinuedKey || key == kReplContinuationKey || key == kStandbyContinuationKey
		|| key == kReplHandoverDoneKey
		|| key == kUserWriteStateKey || key == kCountRecordKey
		|| live_count::is_counter_key(key);
}
const char* const storage_rocksdb::kCountPurgeVerifiedFile = "COUNT_PURGE_VERIFIED";
const char* const storage_rocksdb::kDurableCountArmedFile = "DURABLE_COUNT_ARMED";
// }}}

// {{{ ctor/dtor
/**
 *  ctor for storage_rocksdb
 */
storage_rocksdb::storage_rocksdb(
	string data_dir,
	int mutex_slot_size,
	int header_cache_size,
	uint64_t block_cache_size_mb,
	uint64_t write_buffer_size_mb,
	int max_write_buffer_number,
	uint64_t wal_ttl_seconds,
	uint64_t wal_size_limit_mb,
	bool sync_writes
):
	storage(data_dir, mutex_slot_size, header_cache_size),
	_db(NULL),
	_cf_default(NULL),
	_cf_meta(NULL),
	_cf_count_marker(NULL),
	_iter_snapshot(NULL),
	_iter(NULL),
	_iter_first(false),
	_block_cache_size_mb(block_cache_size_mb),
	_write_buffer_size_mb(write_buffer_size_mb),
	_max_write_buffer_number(max_write_buffer_number),
	_wal_ttl_seconds(wal_ttl_seconds),
	_wal_size_limit_mb(wal_size_limit_mb),
	_sync_writes(sync_writes),
	_master_id(""),
	_source_epoch(""),
	_incarnation(""),
	_generations_broken(false),
	_repl_forward_applied(0),
	_count_ops_stripped(0),
	_open_skip_tomb_scan(false),
	_dc_on(0),
	_dc_armed(0),
	_dc_exact(0),
	_dc_fault(0),
	_dc_emitted(0),
	_dc_scans(0),
	_repl_forward_skipped(0),
	_repl_wal_applied(0),
	_repl_wal_skipped(0),
	_repl_decode_refused(0),
	_repl_apply_lock_count(0),
	_repl_apply_lock_hold_us(0),
	_repl_apply_lock_hold_us_max(0),
	_repl_apply_lock_wait_us_max(0),
	_repl_forward_lock_wait_us_max(0),
	_repl_tombstones_dropped(0),
	_wal_sync_success(0),
	_wal_sync_lsn_purged(0),
	_wal_sync_lsn_ahead(0),
	_wal_sync_master_id_mismatch(0),
	_wal_sync_apply_failure(0),
	_wal_sync_other_error(0),
	_wal_sync_crc_mismatch(0),
	_wal_fallback_to_dump(0),
	_expire_reaped(0),
	_blob_gc_compactions(0),
	_blob_gc_compact_errors(0),
	_blob_gc_busy(0),
	_blob_gc_low_space(0),
	_blob_gc_set_options(0),
	_blob_gc_pass_open(false),
	_blob_gc_space_avail_for_test(-1),
	_blob_gc_space_capacity_for_test(0),
	_blob_gc_step_need_for_test(-1),
	_blob_gc_last_need(0),
	_blob_gc_abort_once_for_test(false),
	_blob_gc_ioerror_for_test(false),
	_lazy_expiry_delete(false),
	_follow_generation(0),
	_fence_gen(0),
	_fence_retired(false),
	_fence_activity_ms(0),
	_fence_quiet_ms(60000),
	_follow_paused(false),
	_cursor_ticks(0),
	_follow_wake_flag(false),
	_continued_deadline_ms(0),
	_continuation_grace_ms(kContinuationGraceMs),
	_expire_filtered(0),
	_snapshot_bootstrap(0),
	_corruption_detected(0),
	_hard_reset(0),
	_rebuild_stale_discarded(0),
	_corrupted(false),
	_curr_items(0),
	_count_exact(false),
	_resync_failure_count(0),
	_resync_failure_threshold(0),
	_wal_max_batch_bytes(0),
	_wal_sync_bwlimit(0),
	_wal_sync_interval(0),
	_snapshot_bwlimit(32768),
	_orphan_scan_valid(false),
	_orphan_scan_ttl_seconds(300),
	_backup_keep(7),
	_last_backup_epoch(0),
	_backup_success(0),
	_backup_failure(0) {
	pthread_mutex_init(&this->_resync_failure_mutex, NULL);
	pthread_rwlock_init(&this->_mutex_generations, NULL);
	pthread_rwlock_init(&this->_repl_apply_lock, NULL);
	pthread_mutex_init(&this->_orphan_scan_mutex, NULL);
	pthread_rwlock_init(&this->_mutex_master_id, NULL);
	pthread_mutex_init(&this->_mutex_rebuild_status, NULL);
	pthread_mutex_init(&this->_mutex_wal_pin, NULL);
	pthread_mutex_init(&this->_mutex_wal_tails, NULL);
	pthread_mutex_init(&this->_mutex_switch_unresolved, NULL);
	pthread_mutex_init(&this->_mutex_user_write_state, NULL);
	pthread_mutex_init(&this->_mutex_blob_gc_last_error, NULL);
	{
		pthread_condattr_t ca;
		pthread_condattr_init(&ca);
		pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
		pthread_mutex_init(&this->_cursor_mutex, NULL);
		pthread_cond_init(&this->_cursor_cond, &ca);
		pthread_mutex_init(&this->_follow_wake_mutex, NULL);
		pthread_cond_init(&this->_follow_wake_cond, &ca);
		pthread_condattr_destroy(&ca);
	}
	this->_wholelock_writers_waiting = 0;
	pthread_mutex_init(&this->_tomb_count_mutex, NULL);
	this->_tomb_scans = 0;
	this->_user_write_known_db = NULL;
	pthread_mutex_init(&this->_tomb_live_mutex, NULL);
	this->_tomb_live = 0;
	this->_tomb_live_valid = false;
	this->_count_get_fail_for_test = 0;
	this->_tomb_scan_hook = NULL;
	this->_tomb_scan_fail_for_test = false;
	this->_data_path = this->_data_dir + "/flare.rocksdb";
	this->_setup_rocksdb_options();
}

/**
 *  dtor for storage_rocksdb
 */
storage_rocksdb::~storage_rocksdb() {
	if (this->_open) {
		this->close();
	}
	this->_close_db();
	pthread_rwlock_destroy(&this->_repl_apply_lock);
	pthread_rwlock_destroy(&this->_mutex_generations);
	pthread_mutex_destroy(&this->_tomb_count_mutex);
	pthread_mutex_destroy(&this->_tomb_live_mutex);
	pthread_mutex_destroy(&this->_mutex_wal_tails);
	pthread_mutex_destroy(&this->_mutex_wal_pin);
	pthread_mutex_destroy(&this->_resync_failure_mutex);
	pthread_mutex_destroy(&this->_mutex_blob_gc_last_error);
	pthread_mutex_destroy(&this->_orphan_scan_mutex);
	pthread_rwlock_destroy(&this->_mutex_master_id);
	pthread_mutex_destroy(&this->_mutex_rebuild_status);
	pthread_mutex_destroy(&this->_mutex_switch_unresolved);
	pthread_mutex_destroy(&this->_mutex_user_write_state);
	pthread_cond_destroy(&this->_cursor_cond);
	pthread_mutex_destroy(&this->_cursor_mutex);
	pthread_cond_destroy(&this->_follow_wake_cond);
	pthread_mutex_destroy(&this->_follow_wake_mutex);
}
// }}}

// {{{ private methods
/**
 *  setup RocksDB options
 */
void storage_rocksdb::_setup_rocksdb_options() {
	// Create LRU block cache (replaces TCMAP header cache)
	rocksdb::BlockBasedTableOptions table_options;
	table_options.block_cache = rocksdb::NewLRUCache(this->_block_cache_size_mb * 1024 * 1024);
	this->_options.table_factory.reset(rocksdb::NewBlockBasedTableFactory(table_options));

	// MemTable configuration
	this->_options.write_buffer_size = this->_write_buffer_size_mb * 1024 * 1024;
	this->_options.max_write_buffer_number = this->_max_write_buffer_number;

	// Enable blob files for large values (memcached often has large values)
	this->_options.enable_blob_files = true;
	this->_options.min_blob_size = 4096;  // Values >= 4KB go to blob files
	// Blob garbage collection. Without it an overwritten or deleted value
	// stays in its blob file until every value in that file is dead, so a
	// workload that overwrites keys grows the copy while curr_items stays
	// flat (seen live: 2.7 GB of live values in a 5.5 GB copy). Compactions
	// rewrite the live values of the oldest quarter of the blob files, and
	// once garbage is at least half of those files a compaction is forced.
	// ini rocksdb-blob-gc=false turns it off (set_blob_gc before open).
	this->_options.enable_blob_garbage_collection = this->_blob_gc;
	this->_options.blob_garbage_collection_age_cutoff = 0.25;
	this->_options.blob_garbage_collection_force_threshold = 0.5;

	// WAL retention configuration
	this->_options.WAL_ttl_seconds = this->_wal_ttl_seconds;
	this->_options.WAL_size_limit_MB = this->_wal_size_limit_mb;
	this->_options.keep_log_file_num = 1000;
	this->_options.max_total_wal_size = this->_max_total_wal_size_mb * 1024 * 1024;

	// General settings
	this->_options.create_if_missing = true;
	this->_options.max_open_files = -1;  // Keep all files open
	// Durable count S1: the merge operator is on EVERY open path, so this
	// binary can replay, read and compact the Merge records a later stage emits
	// (an old binary without it drops the WAL from the first Merge on, T0 E5)
	live_count::register_merge_operator(this->_options);

	// Write options. `sync` is configurable via ini_option's
	// `rocksdb_sync_writes` — default false keeps the established
	// performance characteristic; operators on ephemeral single-AZ
	// storage can flip it on for stricter durability.
	this->_write_options.sync = this->_sync_writes;
	this->_write_options.disableWAL = false;  // Keep WAL enabled for replication

	// Read options
	this->_read_options.verify_checksums = true;
}

/**
 *  get header from storage
 */
int storage_rocksdb::_get_header(string key, entry& e) {
	rocksdb::Status status;
	string value;

	if (this->_db == NULL) {
		// Handle closed by a failed reopen (ENOSPC path) — report cleanly.
		return -1;
	}

	status = this->_db->Get(this->_read_options, key, &value);

	if (!status.ok()) {
		if (status.IsNotFound()) {
			// Check header cache for deleted entries (matching storage_tcb behavior)
			this->_get_header_cache(key, e);
			return -1;
		}
		log_err("RocksDB::Get() failed: %s", status.ToString().c_str());
		return -1;
	}

	if (value.size() < static_cast<size_t>(entry::header_size)) {
		log_err("invalid header size (key=%s, size=%zu)", key.c_str(), value.size());
		return -1;
	}

	this->_unserialize_header(reinterpret_cast<const uint8_t*>(value.data()), value.size(), e);
	e.key = key;

	return 0;
}
// }}}

// {{{ master identity token
/**
 * Load the persisted master identity token, or generate and persist a new
 * one if the database has never had a token. Called from open() after the
 * RocksDB handle is ready and before the storage is announced as open, so
 * that `get_master_id()` is always meaningful for a successfully-opened DB.
 */
int storage_rocksdb::_load_or_generate_master_id() {
	string value;
	rocksdb::Status status = this->_db->Get(this->_read_options, kReplMasterIdKey, &value);
	if (status.ok()) {
		pthread_rwlock_wrlock(&this->_mutex_master_id);
		this->_master_id = value;
		pthread_rwlock_unlock(&this->_mutex_master_id);
		log_debug("loaded existing master id (id=%s)", value.c_str());
		return 0;
	}
	if (!status.IsNotFound()) {
		log_err("failed to read master id: %s", status.ToString().c_str());
		return -1;
	}

	// Generate a fresh token. We bypass _write_options.sync deliberately
	// here: the token is durable enough as long as the DB survives, and a
	// regenerated token on a crash-during-first-boot is indistinguishable
	// from a fresh DB, which is safe.
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);
	string new_id = buf;

	rocksdb::WriteOptions wo;
	wo.sync = true;  // first-time token creation IS durable
	wo.disableWAL = false;
	status = this->_db->Put(wo, kReplMasterIdKey, new_id);
	if (!status.ok()) {
		log_err("failed to persist master id: %s", status.ToString().c_str());
		return -1;
	}
	pthread_rwlock_wrlock(&this->_mutex_master_id);
	this->_master_id = new_id;
	pthread_rwlock_unlock(&this->_mutex_master_id);
	// A database born here has taken no client write yet. The marker is what a
	// strict "empty destination" check (restore) can rely on: deleted keys leave
	// nothing else behind. A database without it (older, or swapped in) is never
	// judged pristine.
	if (this->_persist_generation(kUserWriteStateKey, "pristine") < 0) {
		return -1;
	}
	log_notice("generated new master id (id=%s)", new_id.c_str());
	return 0;
}

/**
 * The first client write (set, remove, incr, truncate) on a pristine database
 * records that it is no longer pristine, durably, BEFORE the write itself (a
 * crash in between only errs towards "written"). Afterwards a pointer compare.
 */
int storage_rocksdb::_note_user_write() {
	rocksdb::DB* db = this->_db;
	if (db == NULL || __atomic_load_n(&this->_user_write_known_db, __ATOMIC_ACQUIRE) == db) {
		return 0;
	}
	// the same lock as reserve_restore: a first write and a reservation are ordered
	pthread_mutex_lock(&this->_mutex_user_write_state);
	string v;
	rocksdb::Status st = db->Get(this->_read_options, kUserWriteStateKey, &v);
	if (st.ok() && v.compare(0, strlen(kRestoreReservedPrefix), kRestoreReservedPrefix) == 0) {
		// a restore holds this database: refuse BEFORE the write, and stay unsettled
		pthread_mutex_unlock(&this->_mutex_user_write_state);
		log_notice("client write refused: a restore holds this database (restore_in_progress)", 0);
		return -1;
	}
	if (st.ok() && v == "pristine") {
		if (this->_persist_generation(kUserWriteStateKey, "written") < 0) {
			pthread_mutex_unlock(&this->_mutex_user_write_state);
			return -1;
		}
	} else if (!st.ok() && !st.IsNotFound()) {
		pthread_mutex_unlock(&this->_mutex_user_write_state);
		log_err("failed to read %s: %s", kUserWriteStateKey, st.ToString().c_str());
		return -1;
	}
	__atomic_store_n(&this->_user_write_known_db, db, __ATOMIC_RELEASE);
	pthread_mutex_unlock(&this->_mutex_user_write_state);
	return 0;
}

bool storage_rocksdb::_restore_reservation_is(const string& id) {
	// caller holds _mutex_user_write_state
	if (this->_db == NULL) {
		return false;
	}
	string v;
	rocksdb::Status st = this->_db->Get(this->_read_options, kUserWriteStateKey, &v);
	return st.ok() && v == string(kRestoreReservedPrefix) + id;
}

int storage_rocksdb::reserve_restore(const string& id) {
	if (id.empty()) {
		return -1;
	}
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_user_write_state);
	int r = -1;
	if (this->_db != NULL) {
		string v;
		rocksdb::Status st = this->_db->Get(this->_read_options, kUserWriteStateKey, &v);
		if (st.ok() && v == "pristine") {
			r = this->_persist_generation(kUserWriteStateKey, string(kRestoreReservedPrefix) + id) < 0 ? -1 : 0;
		} else if (st.ok() || st.IsNotFound()) {
			r = 1;
		} else {
			log_err("failed to read %s: %s", kUserWriteStateKey, st.ToString().c_str());
		}
	}
	pthread_mutex_unlock(&this->_mutex_user_write_state);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::release_restore(const string& id) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_user_write_state);
	int r = 0;
	if (this->_restore_reservation_is(id)) {
		r = this->_persist_generation(kUserWriteStateKey, "pristine") < 0 ? -1 : 0;
	}
	pthread_mutex_unlock(&this->_mutex_user_write_state);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

bool storage_rocksdb::restore_reservation_held(const string& id) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_user_write_state);
	const bool held = this->_restore_reservation_is(id);
	pthread_mutex_unlock(&this->_mutex_user_write_state);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return held;
}

bool storage_rocksdb::is_restore_reserved() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool held = false;
	if (this->_db != NULL) {
		string v;
		rocksdb::Status st = this->_db->Get(this->_read_options, kUserWriteStateKey, &v);
		held = st.ok() && v.compare(0, strlen(kRestoreReservedPrefix), kRestoreReservedPrefix) == 0;
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return held;
}

/**
 * A process that died while a restore held this database leaves the
 * reservation behind. Client writes were refused meanwhile, so the database is
 * expected to be empty: then it is pristine again; anything else is "written"
 * (fail closed). Runs at open, before the node serves.
 */
int storage_rocksdb::_recover_restore_reservation() {
	string v;
	rocksdb::Status st = this->_db->Get(this->_read_options, kUserWriteStateKey, &v);
	if (!st.ok() || v.compare(0, strlen(kRestoreReservedPrefix), kRestoreReservedPrefix) != 0) {
		return 0;
	}
	uint64_t live = 0;
	uint64_t tombstones = 0;
	bool known = true;
	{
		rocksdb::ReadOptions ro = this->_read_options;
		ro.fill_cache = false;
		rocksdb::Iterator* it = this->_db->NewIterator(ro);
		for (it->SeekToFirst(); it->Valid() && live == 0; it->Next()) {
			if (!is_reserved_key(it->key().ToString())) {
				live++;
			}
		}
		known = known && it->status().ok();
		delete it;
	}
	if (this->_cf_meta != NULL) {
		rocksdb::ReadOptions ro = this->_read_options;
		ro.fill_cache = false;
		rocksdb::Iterator* it = this->_db->NewIterator(ro, this->_cf_meta);
		for (it->SeekToFirst(); it->Valid() && tombstones == 0; it->Next()) {
			const rocksdb::Slice val = it->value();
			if (val.size() >= 2 && val[val.size() - 2] == '|' && val[val.size() - 1] == '1') {
				tombstones++;
			}
		}
		known = known && it->status().ok();
		delete it;
	}
	const char* next = (known && live == 0 && tombstones == 0) ? "pristine" : "written";
	log_notice("a restore reservation [%s] was left by a previous process: the database is %s -> %s",
		v.c_str(), (known && live == 0 && tombstones == 0) ? "empty" : "not empty (or unreadable)", next);
	return this->_persist_generation(kUserWriteStateKey, next);
}

bool storage_rocksdb::is_pristine() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool ok = false;
	if (this->_db != NULL) {
		string v;
		rocksdb::Status st = this->_db->Get(this->_read_options, kUserWriteStateKey, &v);
		ok = st.ok() && v == "pristine";
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok;
}

string storage_rocksdb::get_master_id() const {
	pthread_rwlock_rdlock(&this->_mutex_master_id);
	string id = this->_master_id;
	pthread_rwlock_unlock(&this->_mutex_master_id);
	return id;
}

int storage_rocksdb::set_master_id(const string& id) {
	if (id.empty()) {
		log_err("refusing to set empty master id", 0);
		return -1;
	}
	if (this->_db == NULL) {
		log_err("set_master_id: DB handle is closed (failed reopen)", 0);
		return -1;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;
	wo.disableWAL = false;
	rocksdb::Status status = this->_db->Put(wo, kReplMasterIdKey, id);
	if (!status.ok()) {
		log_err("failed to persist master id: %s", status.ToString().c_str());
		return -1;
	}
	pthread_rwlock_wrlock(&this->_mutex_master_id);
	string old_id = this->_master_id;
	this->_master_id = id;
	pthread_rwlock_unlock(&this->_mutex_master_id);
	log_notice("master id updated (old=%s, new=%s)", old_id.c_str(), id.c_str());
	return 0;
}

string storage_rocksdb::get_bulk_chain() {
	// stats scrape: outside the storage locks, so read under the whole-lock (a copy switch closes the handle)
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const string v = this->_get_bulk_chain_locked();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

string storage_rocksdb::_get_bulk_chain_locked() {
	if (this->_db == NULL) {
		return "";
	}
	string v;
	if (!this->_db->Get(this->_read_options, kBulkChainKey, &v).ok()) {
		return "";
	}
	return v;
}

// The chain with one more line, kept to the last kBulkChainKeep.
static string _append_bulk_chain(const string& chain, const string& line) {
	vector<string> lines;
	istringstream in(chain);
	string l;
	while (getline(in, l)) {
		if (!l.empty()) lines.push_back(l);
	}
	lines.push_back(line);
	while (lines.size() > storage_rocksdb::kBulkChainKeep) {
		lines.erase(lines.begin());
	}
	ostringstream out;
	for (size_t i = 0; i < lines.size(); i++) {
		out << lines[i] << "\n";
	}
	return out.str();
}

/**
 *	The receipt of a completed bulk: append "<pred> <succ> <epoch>" to the
 *	chain (the last kBulkChainKeep) and remove the pending marker in ONE
 *	synced batch. -1 when it could not be written (the pending marker stays;
 *	recover_bulk_pending() finalises it at the next open).
 */
int storage_rocksdb::_finalize_bulk_receipt(const string& pred, const string& succ, const string& epoch) {
	if (this->_db == NULL || pred.empty() || succ.empty() || epoch.empty()) {
		log_err("bulk receipt NOT recorded (pred [%s], succ [%s], epoch [%s])", pred.c_str(), succ.c_str(), epoch.c_str());
		return -1;
	}
	const char* seam = getenv("FLARE_TEST_BULK_RECEIPT_FAIL");
	if (seam != NULL && seam[0] != '\0' && strcmp(seam, "0") != 0) {
		log_err("bulk receipt NOT recorded (FLARE_TEST_BULK_RECEIPT_FAIL test seam)", 0);
		return -1;
	}
	rocksdb::WriteBatch batch;
	batch.Put(kBulkChainKey, _append_bulk_chain(this->_get_bulk_chain_locked(), pred + " " + succ + " " + epoch));
	batch.Delete(kBulkPendingKey);
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::Status st = this->_db->Write(wo, &batch);
	if (!st.ok()) {
		log_err("bulk receipt %s -> %s could not be persisted: %s (finalised at the next open)", pred.c_str(), succ.c_str(), st.ToString().c_str());
		return -1;
	}
	log_notice("bulk receipt: copy %s -> %s, epoch %s", pred.c_str(), succ.c_str(), epoch.c_str());
	return 0;
}

/**
 *	At open: a pending bulk whose epoch HAS advanced since (another epoch, the
 *	reason bulk, the copy id moved) completed — its receipt is finalised. One
 *	whose epoch did not advance (a crash before) stays pending: no receipt, the
 *	operator holds the partition. 1 finalised, 0 nothing to do / left pending,
 *	-1 the receipt could not be written.
 */
bool storage_rocksdb::has_bulk_pending() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool r = false;
	if (this->_db != NULL) {
		string v;
		r = this->_db->Get(this->_read_options, kBulkPendingKey, &v).ok() && !v.empty();
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::recover_bulk_pending() {
	if (this->_db == NULL) return 0;
	string v;
	if (!this->_db->Get(this->_read_options, kBulkPendingKey, &v).ok() || v.empty()) {
		return 0;
	}
	istringstream in(v);
	string pred, before;
	if (!(in >> pred >> before)) {
		log_err("bulk pending record is malformed [%s]: left as it is (no receipt)", v.c_str());
		return 0;
	}
	const string now_copy = this->get_copy_id();
	const string now_epoch = this->get_source_epoch();
	if (now_copy != pred && !now_epoch.empty() && now_epoch != before && this->get_source_epoch_reason() == "bulk") {
		log_notice("bulk pending %s -> %s completed before a crash: finalising its receipt", pred.c_str(), now_copy.c_str());
		return this->_finalize_bulk_receipt(pred, now_copy, now_epoch) < 0 ? -1 : 1;
	}
	log_warning("bulk pending from copy %s did not complete (epoch %s, reason %s): no receipt (the operator holds the partition)",
		pred.c_str(), now_epoch.c_str(), this->get_source_epoch_reason().c_str());
	return 0;
}

int storage_rocksdb::_persist_generation(const char* key, const string& value) {
	if (this->_db == NULL) {
		log_err("_persist_generation: DB handle is closed", 0);
		return -1;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;			// a generation must never be lost by a crash
	wo.disableWAL = false;
	rocksdb::Status st = this->_db->Put(wo, key, value);
	if (!st.ok()) {
		log_err("failed to persist %s: %s", key, st.ToString().c_str());
		return -1;
	}
	return 0;
}

/**
 *	Mint a generation identity: "<n>:<uuid>".
 *
 *	The uuid is what makes it an IDENTITY. A bare counter is not sufficient:
 *	two copies of the same data promoted one after the other would each
 *	advance their own counter to the same value, so two unrelated sequence
 *	spaces would advertise the same generation and a follower comparing them
 *	would apply one history's numbers against another's. The same argument
 *	applies to a repeated hard reset, which re-initialises a fresh DB every
 *	time. The counter is kept only so a human can see how often it moved; it
 *	is never compared alone.
 */
string storage_rocksdb::_mint_generation(const string& previous) {
	uint64_t n = 0;
	string::size_type colon = previous.find(':');
	if (colon != string::npos) {
		try {
			n = boost::lexical_cast<uint64_t>(previous.substr(0, colon));
		} catch (boost::bad_lexical_cast&) {
			n = 0;
		}
	}
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);
	return boost::lexical_cast<string>(n + 1) + ":" + buf;
}

/**
 *	Load both generations, minting them on a fresh DB (design §3.1).
 *	A plain process restart keeps both values, which is the point: a restart
 *	is not a history change and must not cost a rebuild.
 */
int storage_rocksdb::_load_or_init_generations() {
	struct { const char* key; string* slot; } gens[] = {
		{ kReplSourceEpochKey, &this->_source_epoch },
		{ kReplIncarnationKey, &this->_incarnation },
	};
	pthread_rwlock_wrlock(&this->_mutex_generations);
	int rc = 0;
	bool minted_epoch_now = false;
	for (size_t i = 0; i < sizeof(gens) / sizeof(gens[0]); i++) {
		string value;
		rocksdb::Status st = this->_db->Get(this->_read_options, gens[i].key, &value);
		if (st.ok() && !value.empty()) {
			*gens[i].slot = value;
			continue;
		}
		if (!st.ok() && !st.IsNotFound()) {
			log_err("failed to read %s: %s", gens[i].key, st.ToString().c_str());
			rc = -1;
			break;
		}
		const string minted = _mint_generation("");
		if (this->_persist_generation(gens[i].key, minted) < 0) {
			rc = -1;
			break;
		}
		*gens[i].slot = minted;
		if (gens[i].slot == &this->_source_epoch) {
			minted_epoch_now = true;
		}
	}
	// The epoch's reason: read it back; a freshly minted epoch on a new DB is
	// "new"; an epoch from before reasons were recorded stays unknown.
	if (rc == 0) {
		string why;
		rocksdb::Status rs = this->_db->Get(this->_read_options, kReplSourceEpochReasonKey, &why);
		if (rs.ok()) {
			this->_source_epoch_reason = why;
		} else if (rs.IsNotFound() && minted_epoch_now) {
			if (this->_persist_generation(kReplSourceEpochReasonKey, "new") == 0) {
				this->_source_epoch_reason = "new";
			}
		} else {
			this->_source_epoch_reason = "";
		}
	}
	// Rebuild evidence: absent or malformed = none (never guessed). It is
	// valid only while this node's own epoch is the one it was recorded
	// under: every change of the local history advances that epoch first, so
	// evidence whose delete was lost cannot come back after a restart.
	if (rc == 0) {
		this->_rebuilt_from_master_id.clear();
		this->_rebuilt_from_epoch.clear();
		string ev;
		rocksdb::Status es = this->_db->Get(this->_read_options, kReplRebuiltFromKey, &ev);
		if (es.ok()) {
			vector<string> parts;
			string::size_type at = 0;
			while (at <= ev.size()) {
				string::size_type sp = ev.find(' ', at);
				if (sp == string::npos) { parts.push_back(ev.substr(at)); break; }
				parts.push_back(ev.substr(at, sp - at));
				at = sp + 1;
			}
			if (parts.size() == 3 && !parts[0].empty() && !parts[1].empty()
					&& parts[2] == this->_source_epoch) {
				this->_rebuilt_from_master_id = parts[0];
				this->_rebuilt_from_epoch = parts[1];
			} else {
				log_notice("rebuild evidence ignored: recorded under another local history or malformed [%s]", ev.c_str());
			}
		}
		this->_suspended_from_master_id.clear();
		this->_suspended_from_epoch.clear();
		string sv;
		rocksdb::Status ss = this->_db->Get(this->_read_options, kReplRebuiltFromSuspendedKey, &sv);
		if (ss.ok()) {
			vector<string> parts;
			string::size_type at = 0;
			while (at <= sv.size()) {
				string::size_type sp = sv.find(' ', at);
				if (sp == string::npos) { parts.push_back(sv.substr(at)); break; }
				parts.push_back(sv.substr(at, sp - at));
				at = sp + 1;
			}
			// valid only under the local history it was recorded under: a
			// truncate / swap / promotion advanced that history and the
			// stored copy is no longer the one it describes
			if (parts.size() == 3 && !parts[0].empty() && !parts[1].empty()
					&& parts[2] == this->_source_epoch) {
				this->_suspended_from_master_id = parts[0];
				this->_suspended_from_epoch = parts[1];
				log_notice("suspended rebuild evidence of the stored copy restored (rebuild in progress): master_id=%s, source epoch %s", parts[0].c_str(), parts[1].c_str());
			} else {
				log_notice("suspended rebuild evidence ignored: recorded under another local history or malformed [%s]", sv.c_str());
			}
		}
	}
	// Continuation evidence (the grace of a continued replica): valid only
	// for the epoch its commit installed and until its persisted wall-clock
	// deadline (commit time + window, never restarted by a restart).
	if (rc == 0) {
		this->_superseded_epoch.clear();
		this->_superseded_master_id.clear();
		this->_continued_deadline_ms = 0;
		string cv;
		rocksdb::Status cs = this->_db->Get(this->_read_options, kReplContinuedKey, &cv);
		if (cs.ok()) {
			vector<string> parts;
			string::size_type at = 0;
			while (at <= cv.size()) {
				string::size_type sp = cv.find(' ', at);
				if (sp == string::npos) { parts.push_back(cv.substr(at)); break; }
				parts.push_back(cv.substr(at, sp - at));
				at = sp + 1;
			}
			uint64_t deadline = 0;
			if (parts.size() == 5 && parts[0] == "v1" && !parts[1].empty() && !parts[2].empty()
					&& !parts[3].empty() && parts[4] == this->_source_epoch) {
				try {
					deadline = boost::lexical_cast<uint64_t>(parts[2]);
				} catch (boost::bad_lexical_cast&) {
					deadline = 0;
				}
			}
			if (deadline != 0) {
				this->_superseded_epoch = parts[1];
				this->_superseded_master_id = parts[3] == "-" ? string("") : parts[3];
				this->_continued_deadline_ms = deadline;
				log_notice("continuation evidence restored: left epoch %s, master_id %s, grace until %llu ms",
					parts[1].c_str(), parts[3].c_str(), static_cast<unsigned long long>(deadline));
			} else {
				log_notice("continuation evidence ignored: recorded under another local history or malformed [%s]", cv.c_str());
			}
		}
	}
	this->_generations_broken = (rc != 0);
	const string epoch = this->_source_epoch;
	const string incarnation = this->_incarnation;
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (rc != 0) {
		log_err("replication generations UNAVAILABLE: this node will neither serve nor accept replication until they can be established", 0);
		return -1;
	}
	log_notice("replication generations (source_epoch=%s, incarnation=%s)",
		epoch.c_str(), incarnation.c_str());
	return 0;
}

string storage_rocksdb::get_source_epoch() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_source_epoch;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

string storage_rocksdb::get_source_epoch_reason() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_source_epoch_reason;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

string storage_rocksdb::get_rebuilt_from_master_id() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_rebuilt_from_master_id;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

string storage_rocksdb::get_rebuilt_from_epoch() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_rebuilt_from_epoch;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

/**
 *	Durably remove the rebuild evidence. The in-memory copy is dropped FIRST
 *	so a failed delete never leaves this process advertising evidence for a
 *	copy that is about to change; the caller must not rebuild if this fails
 *	(the persisted evidence would survive a crash mid-rebuild).
 */
int storage_rocksdb::_clear_rebuilt_from_locked() {
	this->_rebuilt_from_master_id.clear();
	this->_rebuilt_from_epoch.clear();
	this->_suspended_from_master_id.clear();
	this->_suspended_from_epoch.clear();
	if (this->_db == NULL) {
		return -1;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::WriteBatch wb;
	wb.Delete(kReplRebuiltFromKey);
	wb.Delete(kReplRebuiltFromSuspendedKey);
	rocksdb::Status st = this->_db->Write(wo, &wb);
	if (!st.ok()) {
		log_err("failed to clear the rebuild evidence: %s", st.ToString().c_str());
		return -1;
	}
	return 0;
}

int storage_rocksdb::clear_rebuilt_from() {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	int r = this->_clear_rebuilt_from_locked();
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}


string storage_rocksdb::get_copy_id() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_copy_id;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

bool storage_rocksdb::copy_identity_consistent() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	bool b = this->_copy_identity_consistent;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return b;
}

int storage_rocksdb::new_copy_identity(const char* why) {
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);
	const string id = string(buf) + ":1";
	pthread_rwlock_wrlock(&this->_mutex_generations);
	int r = this->_persist_generation(kCopyIdKey, id);
	if (r == 0) {
		this->_copy_id = id;
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (r == 0) {
		r = copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, id);
		log_notice("copy identity: %s (%s)", id.c_str(), why);
		// a different copy: the durable counter names it (the count stays the count of these keys)
		this->_dc_rebind_identity();
	}
	// a DIFFERENT copy is live now (swap, switch, reset): a tail still
	// awaited, and a partial marker left by a merge, described the copy that
	// is gone (its sentinel with it: it would discard THIS copy at the next open)
	if (r == 0 && !this->_staging && this->snapshot_tail_pending()) {
		pthread_rwlock_wrlock(&this->_mutex_generations);
		this->_snapshot_tail_pending = false;
		pthread_rwlock_unlock(&this->_mutex_generations);
		unlink(this->_restore_pending_path().c_str());
		log_notice("a different copy replaced the one awaiting its snapshot tail", 0);
	}
	if (r == 0 && !this->_staging) {
		struct stat pst;
		if (::stat((this->_data_dir + "/copy.partial").c_str(), &pst) == 0) {
			this->clear_copy_partial("a different copy replaced the partially changed one");
		}
	}
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_copy_identity_consistent = (r == 0);
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}

int storage_rocksdb::bump_copy_generation(const char* why) {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	string id = this->_copy_id;
	const size_t c = id.rfind(':');
	unsigned long long g = 0;
	if (c != string::npos) {
		g = strtoull(id.c_str() + c + 1, NULL, 10);
	}
	const string next = (c == string::npos ? id : id.substr(0, c)) + ":" + boost::lexical_cast<string>(g + 1);
	int r = id.empty() ? -1 : this->_persist_generation(kCopyIdKey, next);
	if (r == 0) {
		this->_copy_id = next;
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (id.empty()) {
		return this->new_copy_identity(why);
	}
	if (r == 0) {
		r = copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, next);
		log_notice("copy identity: %s (generation bumped: %s)", next.c_str(), why);
	}
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_copy_identity_consistent = (r == 0);
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}

bool storage_rocksdb::switch_unresolved_snapshot(string& why) {
	pthread_mutex_lock(&this->_mutex_switch_unresolved);
	const bool b = this->_switch_unresolved;
	why = b ? this->_switch_unresolved_why : string("");
	pthread_mutex_unlock(&this->_mutex_switch_unresolved);
	return b;
}

void storage_rocksdb::_mark_switch_unresolved(const string& why) {
	// the latch FIRST (every guard reads it), then the identity
	pthread_mutex_lock(&this->_mutex_switch_unresolved);
	this->_switch_unresolved_why = why;
	this->_switch_unresolved = true;
	pthread_mutex_unlock(&this->_mutex_switch_unresolved);
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_copy_identity_consistent = false;
	pthread_rwlock_unlock(&this->_mutex_generations);
	log_err("CRITICAL: copy switch UNRESOLVED: %s — the DB stays closed, nothing is created, reset or removed, and this copy is not a healthy copy (no reads, not a source, not promotable) until the next start resolves the switch intent", why.c_str());
}

bool storage_rocksdb::_refuse_if_switch_unresolved(const char* who) {
	string why;
	if (!this->switch_unresolved_snapshot(why)) {
		return false;
	}
	log_err("%s refused: the copy switch is unresolved (%s)", who, why.c_str());
	return true;
}

int storage_rocksdb::switch_to_staging(const string& attempt, const string& expected_new_id) {
	if (this->_refuse_if_switch_unresolved("switch_to_staging")) {
		return -1;
	}
	const string staging = this->_data_dir + "/" + copy_fs::kStagingPrefix + attempt;
	if (copy_fs::read_copy_id(staging) != expected_new_id) {
		log_err("switch refused: staging [%s] is not copy %s (found %s)", staging.c_str(), expected_new_id.c_str(),
			copy_fs::read_copy_id(staging).c_str());
		return -1;
	}
	switch_intent in;
	in.attempt = attempt;
	in.old_id = this->get_copy_id();
	in.new_id = expected_new_id;
	if (in.old_id.empty()) {
		ostringstream u;
		u << "unidentified-" << time(NULL) << "-" << getpid();
		in.old_id = u.str();
	}
	// A live copy whose identity records disagree (or has no COPY_ID: a
	// restore that left no marker) is exactly what a verified rebuild
	// replaces. Name it on disk first, so the switch and its crash recovery
	// identify it (CI 37578618876 backup-restore: 'live ?' refused forever).
	if (copy_fs::read_copy_id(this->_data_path) != in.old_id) {
		log_warning("copy switch: the live copy's COPY_ID file does not name %s (identity inconsistent); naming it before it is retained", in.old_id.c_str());
		if (copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, in.old_id) < 0) {
			return -1;
		}
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db != NULL) {
			this->_close_db();		// the live copy is durable once closed
		}
		if (copy_fs::switch_dirs(this->_data_dir, "flare.rocksdb", in) < 0) {
			// review P1: reopen ONLY when recovery succeeded AND the live
			// directory on disk is the old copy again (a rollback / abort that
			// really happened); an in-memory copy id proves nothing
			string report;
			const int rr = copy_fs::recover(this->_data_dir, "flare.rocksdb", report);
			const string live_now = copy_fs::read_copy_id(this->_data_path);
			log_err("copy switch failed; recovery (%d): %s; live directory now [%s]", rr, report.c_str(), live_now.c_str());
			if (rr == 0 && live_now == in.old_id) {
				rocksdb::Status ro = this->_open_db(this->_data_path);
				if (!ro.ok()) {
					this->_db = NULL;
					this->_mark_switch_unresolved("the restored old copy " + in.old_id + " does not open: " + ro.ToString());
				} else {
					this->_dc_reopen_same();		// the same copy: its counter, no scan
				}
			} else {
				this->_db = NULL;
				this->_mark_switch_unresolved("after a failed switch the live directory is [" + live_now + "], not the old copy " + in.old_id
					+ (rr == 0 ? string("") : string("; recovery refused: ") + report));
			}
			break;
		}
		rocksdb::Status st = this->_open_db(this->_data_path);
		if (!st.ok()) {
			this->_db = NULL;
			this->_mark_switch_unresolved("the new live copy does not open: " + st.ToString() + " (intent kept: the next open resolves it)");
			break;
		}
		string v;
		rocksdb::Status cs = this->_db->Get(this->_read_options, kCopyIdKey, &v);
		if (!cs.ok() || v != expected_new_id) {
			this->_close_db();
			this->_db = NULL;
			this->_mark_switch_unresolved("the opened live copy is " + v + ", not " + expected_new_id + " (intent kept)");
			break;
		}
		this->_copy_id = v;
		{
			string f;
			this->_copy_identity_consistent = copy_fs::read_small_file(this->_data_path + "/" + copy_fs::kCopyIdFile, f) == 0 && f == v;
		}
		// the sealed staging copy left a clean-shutdown record (its exact count); valid only while
		// no sequence number was spent since, so it is read before anything below writes
		this->_dc_record_ok = this->_read_count_record(this->_dc_record);
		this->_clear_header_cache();
		if (this->_load_or_init_generations() < 0) {
			log_err("copy switch: generations of the new live copy could not be loaded", 0);
		}
		{
			string mid;
			if (this->_db->Get(this->_read_options, kReplMasterIdKey, &mid).ok() && !mid.empty()) {
				pthread_rwlock_wrlock(&this->_mutex_master_id);
				this->_master_id = mid;
				pthread_rwlock_unlock(&this->_mutex_master_id);
			}
		}
		this->_tombstone_sweep_cursor.clear();
		// the staged copy carries the counter its own staging seed wrote (validated), or, on a node
		// that keeps none, the record its seal wrote: no scan. Only a copy with neither (its scans
		// failed, so the seal wrote no record) is scanned; see docs/design-rebuild-key-scans.md.
		this->_dc_seed("copy switch", true);
		this->_quarantined = this->_quarantined_now();
		{
			// the verified staged copy replaced the live one: a partial marker
			// left by an earlier merge described the copy that is now retained
			struct stat pst;
			if (::stat((this->_data_dir + "/copy.partial").c_str(), &pst) == 0) {
				this->clear_copy_partial("a verified staged copy replaced the partially changed one");
			}
		}
		// the latch described the old copy
		this->_corrupted = false;
		{
			// the staged copy was received from a source: not a RESTORED copy
			// (a source's flag must not travel), re-bound when it is Active
			rocksdb::WriteOptions bwo;
			bwo.sync = true;
			rocksdb::WriteBatch bb;
			bb.Delete(kRestoredUnverifiedKey);
			bb.Delete(kPartitionBindingKey);
			rocksdb::Status bs = this->_db->Write(bwo, &bb);
			if (!bs.ok()) {
				log_err("copy switch: the source's partition binding / restored flag could not be cleared: %s", bs.ToString().c_str());
			}
		}
		if (copy_fs::remove_intent(this->_data_dir) < 0) {
			break;
		}
		{
			// a verified staged copy is live: the emptied copy the marker
			// described is gone (the marker is cleared HERE only)
			const string mp = this->_data_dir + "/" + kDiscardedMarkerFile;
			if (unlink(mp.c_str()) != 0 && errno != ENOENT) {
				log_err("could not remove the discarded-copy marker [%s]: %s (the copy stays not promotable)", mp.c_str(), strerror(errno));
			} else {
				copy_fs::fsync_dir(this->_data_dir);
			}
		}
		log_notice("copy switch DONE: live is copy %s; the old copy %s is retained as %s%s", v.c_str(), in.old_id.c_str(),
			copy_fs::kRetainedPrefix, attempt.c_str());
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

void storage_rocksdb::_write_count_record() {
	// a sealed staging copy writes it too: the copy switch reads it (switch_to_staging), so the
	// whole-copy scan there is not needed; the record is bound to the sequence and the copy id
	if (!this->_count_record_on_close || this->_db == NULL) {
		return;
	}
	if (!this->_count_exact) {
		// the count is not known exact: no record, and none left behind that
		// a later open could take for one
		rocksdb::Status ds = this->_cf_meta != NULL ? this->_db->Delete(rocksdb::WriteOptions(), this->_cf_meta, kCountRecordKey) : rocksdb::Status::OK();
		if (!ds.ok()) {
			log_warning("count record: stale record not deleted (%s); its sequence no longer matches, the next open scans", ds.ToString().c_str());
		}
		return;
	}
	// close() runs after the request threads stopped, so nothing writes
	// between the three steps. The order matters: the sequence is read FIRST,
	// so a write that slipped in would move the record's own sequence away
	// from the one it states and the record would never be trusted.
	const uint64_t seq = this->_db->GetLatestSequenceNumber();
	const uint64_t count = this->_curr_items.fetch();
	string copy_id;
	this->_db->Get(this->_read_options, kCopyIdKey, &copy_id);
	if (this->_cf_meta == NULL) {
		return;
	}
	std::ostringstream v;
	v << count << " " << (seq + 1) << " " << copy_id;
	rocksdb::WriteOptions wo;
	rocksdb::Status s = this->_db->Put(wo, this->_cf_meta, kCountRecordKey, v.str());
	if (!s.ok()) {
		log_warning("count record: not written (%s); the next open scans", s.ToString().c_str());
	}
}

bool storage_rocksdb::_read_count_record(uint64_t& count) {
	if (this->_staging) {
		return false;
	}
	string v;
	if (this->_cf_meta == NULL || !this->_db->Get(this->_read_options, this->_cf_meta, kCountRecordKey, &v).ok()) {
		return false;
	}
	std::istringstream in(v);
	unsigned long long c = 0, seq = 0;
	if (!(in >> c >> seq) || seq != this->_db->GetLatestSequenceNumber()) {
		return false;
	}
	string copy_id;
	in >> copy_id;
	string now_id;
	this->_db->Get(this->_read_options, kCopyIdKey, &now_id);
	if (copy_id != now_id) {
		return false;
	}
	count = c;
	return true;
}

/**
 *	Exact number of live (non-reserved) keys of the data family, on one
 *	snapshot. RocksDB 8.x resolves every blob while an iterator moves (there
 *	is no key-only iterator for a blob family, no allow_unprepared_value), so
 *	the cost is one blob read per key. Cutting the key space into ranges read
 *	by several threads was measured and did not help (device-bound, see
 *	docs/safety-evidence.json EV-17 note), so this stays one pass. false: a
 *	read failed.
 */
bool storage_rocksdb::_count_live_keys(uint64_t& out) {
	out = 0;
	rocksdb::ReadOptions ro = this->_read_options;
	ro.fill_cache = false;
	rocksdb::Iterator* it = this->_db->NewIterator(ro);
	for (it->SeekToFirst(); it->Valid(); it->Next()) {
		if (!is_reserved_key(it->key().ToString())) {
			out++;
		}
	}
	const bool ok = it->status().ok() && !this->_count_scan_fail_for_test;
	delete it;
	return ok;
}

void storage_rocksdb::_seed_curr_items_by_scan(const char* why) {
	uint64_t exact = 0;
	const bool ok = this->_count_live_keys(exact);
	this->_curr_items.sub(this->_curr_items.fetch());
	if (ok && exact > 0) {
		this->_curr_items.add(exact);
	}
	this->_count_exact = ok;
	log_notice("curr_items seeded by an exact scan (%s): %llu live key(s)%s", why, (unsigned long long)exact, ok ? "" : " (scan FAILED -> 0)");
}

// {{{ durable live-key count, stage S2 (docs/durable-key-count-s2.md)
string storage_rocksdb::live_count_shard_key(unsigned i) {
	return string(live_count::kCounterPrefix) + "_" + boost::lexical_cast<string>(i);
}

namespace {
// the part of a copy id that names the copy: "<uuid>:<generation>" -> "<uuid>"
// (a generation bump, truncate for instance, keeps the copy and so its counter)
string dc_copy_uuid(const string& copy_id) {
	const string::size_type c = copy_id.rfind(':');
	return c == string::npos ? copy_id : copy_id.substr(0, c);
}
}	// anonymous namespace

string storage_rocksdb::live_count_state_for(const string& copy_id) {
	return string("ready:v1:") + boost::lexical_cast<string>(kLiveCountShards) + ":" + dc_copy_uuid(copy_id);
}

bool storage_rocksdb::_dc_merge(rocksdb::WriteBatch& b, int64_t delta, const string& hint) {
	if (delta == 0 || !this->durable_count_on()) {
		return true;
	}
	// the shard only spreads the memtable hot spot: any shard is correct
	uint64_t h = 1469598103934665603ULL;
	for (size_t i = 0; i < hint.size(); i++) {
		h = (h ^ static_cast<unsigned char>(hint[i])) * 1099511628211ULL;
	}
	if (hint.empty()) {
		h = this->_dc_emitted.fetch();
	}
	// the key strings are built once (a lexical_cast per write was a measurable part of the cost)
	static const std::vector<string> keys = []() {
		std::vector<string> k;
		for (int i = 0; i < kLiveCountShards; i++) {
			k.push_back(live_count_shard_key(i));
		}
		return k;
	}();
	const rocksdb::Status st = b.Merge(this->_cf_default, keys[h % kLiveCountShards], live_count::delta_operand(delta));
	if (!st.ok()) {
		log_err("durable count: the delta %lld could not be staged: %s", (long long)delta, st.ToString().c_str());
		return false;
	}
	this->_dc_emitted.incr();
	return true;
}

bool storage_rocksdb::_truncate_flush_chunk(rocksdb::WriteBatch& chunk, int64_t& keys) {
	// TEST SEAM (FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS, unit tests only): truncate stops
	// before writing the chunk after the N-th, the state a kill between chunks leaves
	{
		const char* seam = getenv("FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS");
		if (seam != NULL && seam[0] != '\0' && this->_truncate_chunks_done >= atoi(seam)) {
			log_warning("truncate stopped after %d chunk(s) (FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS test seam)", this->_truncate_chunks_done);
			return false;
		}
	}
	if (!this->_dc_merge(chunk, -keys, "truncate")) {
		return false;
	}
	this->_truncate_chunks_done++;
	rocksdb::Status status = this->_db->Write(this->_write_options, &chunk);
	if (!this->_note_write_status(status, "truncate")) {
		log_err("RocksDB::Write() failed during truncate: %s", status.ToString().c_str());
		return false;
	}
	chunk.Clear();
	keys = 0;
	return true;
}

/**
 *	The counter as open reads it (design 5.3). 0: exact, `n` is the live-key count.
 *	1: no state (an old copy, or a copy that never had a counter). 2: a state that is
 *	valid in itself but names another copy or another format (a restored backup, a
 *	copy taken by hand, the source's counter in a checkpoint): not trusted, not a
 *	fault. 3: malformed, incomplete, poisoned, overflowed, negative or unreadable.
 *	Nothing here ever reports a count it has not validated.
 */
namespace {
// the durable counter as a DB holds it (the reader of _dc_read, also used on a received checkpoint): 0 exact (n set),
// 1 no state, 2 another copy's or format's state, 3 malformed/incomplete/poisoned
int dc_read_counter(rocksdb::DB* db, rocksdb::ColumnFamilyHandle* cf, const rocksdb::ReadOptions& ro, const string& copy_id, uint64_t& n) {
	n = 0;
	string st;
	rocksdb::Status gs = db->Get(ro, cf, live_count::kCounterStateKey, &st);
	if (gs.IsNotFound()) {
		return 1;
	}
	if (!gs.ok()) {
		return 3;
	}
	// ready:v1:<S>:<uuid>
	vector<string> f;
	{
		string::size_type at = 0;
		for (int i = 0; i < 3; i++) {
			const string::size_type c = st.find(':', at);
			if (c == string::npos) {
				return 2;
			}
			f.push_back(st.substr(at, c - at));
			at = c + 1;
		}
		f.push_back(st.substr(at));
	}
	if (f[0] != "ready" || f[1] != "v1" || f[2] != boost::lexical_cast<string>(storage_rocksdb::kLiveCountShards)) {
		return 2;		// another stage's state (backfilling, a newer format): scan
	}
	const string own = dc_copy_uuid(copy_id);
	if (own.empty() || f[3] != own) {
		return 2;
	}
	int64_t sum = 0;
	for (int i = 0; i < storage_rocksdb::kLiveCountShards; i++) {
		string v;
		rocksdb::Status vs = db->Get(ro, cf, storage_rocksdb::live_count_shard_key(i), &v);
		int64_t x = 0;
		if (!vs.ok() || !live_count::get_le64(rocksdb::Slice(v), &x) || x == live_count::kPoison) {
			return 3;
		}
		if (__builtin_add_overflow(sum, x, &sum)) {
			return 3;
		}
	}
	if (sum < 0 || sum > (static_cast<int64_t>(1) << 62)) {
		return 3;
	}
	n = static_cast<uint64_t>(sum);
	return 0;
}
}	// anonymous namespace

int storage_rocksdb::_dc_read(uint64_t& n) {
	n = 0;
	if (this->_db == NULL) {
		return 3;
	}
	return dc_read_counter(this->_db, this->_cf_default, this->_read_options, this->get_copy_id(), n);
}

int storage_rocksdb::read_live_counter_for_test(uint64_t& n) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const int r = this->_dc_read(n);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

void storage_rocksdb::_dc_load_armed_file() {
	if (this->_staging) {
		return;
	}
	string text;
	string err;
	const copy_fs::file_status fs = copy_fs::read_small_file_status(this->_data_dir + "/" + kDurableCountArmedFile, text, &err);
	__atomic_store_n(&this->_dc_armed, fs == copy_fs::file_present ? 1 : 0, __ATOMIC_RELEASE);
}

/**
 *	The invariant "sum(shards) == live keys of THIS copy" is true NOW (the caller
 *	has `count` from the validated record or a completed scan and nothing writes
 *	meanwhile: open before serving, or under the whole-lock in write mode). One
 *	synced batch replaces the whole counter namespace (the shards and the state,
 *	whatever was there) and only then does this copy emit. The marker family is
 *	created and made durable BEFORE the batch: an older flared refuses a directory
 *	with it (E10), so no Merge exists without it.
 */
bool storage_rocksdb::_dc_install(uint64_t count, const char* why) {
	if (this->_db == NULL || count > (static_cast<uint64_t>(1) << 62)) {
		return false;
	}
	const string cid = this->get_copy_id();
	if (dc_copy_uuid(cid).empty()) {
		log_warning("durable count: no copy identity yet (%s): the counter is not started", why);
		return false;
	}
	if (this->_dc_create_marker_locked(live_count::kCountCap) != 0) {
		log_err("durable count: the marker family could not be created (%s): the counter is not started", why);
		return false;
	}
	rocksdb::WriteBatch wb;
	{
		rocksdb::ReadOptions ro;
		ro.fill_cache = false;
		std::unique_ptr<rocksdb::Iterator> it(this->_db->NewIterator(ro, this->_cf_default));
		for (it->Seek(live_count::kCounterPrefix); it->Valid() && live_count::is_counter_key(it->key().ToString()); it->Next()) {
			wb.Delete(this->_cf_default, it->key());
		}
		if (!it->status().ok()) {
			log_err("durable count: the old counter namespace could not be read (%s): %s", why, it->status().ToString().c_str());
			return false;
		}
	}
	for (int i = 0; i < kLiveCountShards; i++) {
		string v;
		live_count::put_le64(i == 0 ? static_cast<int64_t>(count) : 0, &v);
		wb.Put(this->_cf_default, live_count_shard_key(i), v);
	}
	wb.Put(this->_cf_default, live_count::kCounterStateKey, live_count_state_for(cid));
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::Status st = this->_db->Write(wo, &wb);
	if (!st.ok()) {
		log_err("durable count: the counter could not be written (%s): %s", why, st.ToString().c_str());
		return false;
	}
	__atomic_store_n(&this->_dc_on, 1, __ATOMIC_RELEASE);
	log_notice("durable count: counter ready on copy %s (%s): %llu live key(s)", cid.c_str(), why, (unsigned long long)count);
	return true;
}

// the counter namespace goes (state absent); emission stops. The marker family stays.
void storage_rocksdb::_dc_drop_namespace(const char* why) {
	__atomic_store_n(&this->_dc_on, 0, __ATOMIC_RELEASE);
	if (this->_db == NULL) {
		return;
	}
	rocksdb::WriteBatch wb;
	{
		rocksdb::ReadOptions ro;
		ro.fill_cache = false;
		std::unique_ptr<rocksdb::Iterator> it(this->_db->NewIterator(ro, this->_cf_default));
		for (it->Seek(live_count::kCounterPrefix); it->Valid() && live_count::is_counter_key(it->key().ToString()); it->Next()) {
			wb.Delete(this->_cf_default, it->key());
		}
		if (!it->status().ok()) {
			log_err("durable count: the counter namespace could not be read (%s): %s", why, it->status().ToString().c_str());
			return;
		}
	}
	if (wb.Count() == 0) {
		return;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::Status st = this->_db->Write(wo, &wb);
	if (!st.ok()) {
		log_err("durable count: the counter namespace could not be removed (%s): %s", why, st.ToString().c_str());
		return;
	}
	log_notice("durable count: counter namespace removed (%s)", why);
}

// the copy got a NEW identity (a different copy): the counter state names the copy,
// so it is rewritten (the count itself stays the count of these keys)
void storage_rocksdb::_dc_rebind_identity() {
	if (!this->durable_count_on() || this->_db == NULL) {
		return;
	}
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::Status st = this->_db->Put(wo, this->_cf_default, live_count::kCounterStateKey, live_count_state_for(this->get_copy_id()));
	if (!st.ok()) {
		// the old state names another copy: the next open does not trust it and scans
		log_err("durable count: the counter state could not follow the new copy identity: %s", st.ToString().c_str());
		__atomic_store_n(&this->_dc_on, 0, __ATOMIC_RELEASE);
	}
}

void storage_rocksdb::_dc_seed(const char* why, bool allow_record) {
	uint64_t n = 0;
	const int rs = this->_dc_read(n);
	if (rs == 0) {
		this->_curr_items.sub(this->_curr_items.fetch());
		if (n > 0) {
			this->_curr_items.add(n);
		}
		__atomic_store_n(&this->_dc_on, 1, __ATOMIC_RELEASE);
		__atomic_store_n(&this->_dc_exact, 1, __ATOMIC_RELEASE);
		this->_count_exact = true;
		log_notice("curr_items from the durable counter (%s): %llu live key(s), no scan", why, (unsigned long long)n);
		return;
	}
	__atomic_store_n(&this->_dc_on, 0, __ATOMIC_RELEASE);
	if (rs == 3) {
		this->_dc_fault.incr();
		log_err("durable count: the counter of this copy is malformed, incomplete or poisoned (%s; metric flare_node_live_count_fault_total): falling back to an exact scan; the counter is rewritten", why);
	} else if (rs == 2) {
		log_notice("durable count: the counter state names another copy or format (%s): not trusted", why);
	}
	const bool armed = this->durable_count_armed();
	uint64_t count = 0;
	bool ok = false;
	if (allow_record && this->_dc_record_ok) {
		count = this->_dc_record;
		ok = true;
		log_notice("curr_items seeded from the clean-shutdown record: %llu live key(s), no scan", (unsigned long long)count);
	} else {
		struct timeval t0, t1;
		gettimeofday(&t0, NULL);
		this->_dc_scans.incr();
		ok = this->_count_live_keys(count);
		gettimeofday(&t1, NULL);
		const long ms = (t1.tv_sec - t0.tv_sec) * 1000L + (t1.tv_usec - t0.tv_usec) / 1000L;
		if (!ok) {
			log_warning("curr_items seed: the key scan failed -> seeding 0; the count is rebuilt by writes only (%s)", why);
			count = 0;
		} else {
			log_notice("curr_items seeded by an exact scan: %llu live key(s) in %ld ms (%s)", (unsigned long long)count, ms, why);
		}
	}
	this->_curr_items.sub(this->_curr_items.fetch());
	if (count > 0) {
		this->_curr_items.add(count);
	}
	__atomic_store_n(&this->_dc_exact, ok ? 1 : 0, __ATOMIC_RELEASE);
	this->_count_exact = ok;	// the clean-shutdown record at close is written only from an exact count
	if (!ok) {
		return;			// a count that was not established is never recorded as exact
	}
	if (armed) {
		this->_dc_install(count, why);	// Stage 1 backfill: blocking, once; a failure leaves the copy without a counter
	} else if (rs != 1) {
		this->_dc_drop_namespace(why);	// an unarmed node does not keep a counter it did not build
	}
}

void storage_rocksdb::_dc_seed_empty(const char* why) {
	__atomic_store_n(&this->_dc_on, 0, __ATOMIC_RELEASE);
	__atomic_store_n(&this->_dc_exact, 1, __ATOMIC_RELEASE);
	if (this->durable_count_armed()) {
		this->_dc_install(0, why);
	}
}

void storage_rocksdb::_dc_reopen_same() {
	uint64_t n = 0;
	const int rs = this->_dc_read(n);
	if (rs == 0) {
		__atomic_store_n(&this->_dc_on, 1, __ATOMIC_RELEASE);
		__atomic_store_n(&this->_dc_exact, 1, __ATOMIC_RELEASE);
	} else if (rs != 1) {
		// a counter that cannot be validated must not be left `ready` while writes stop
		// emitting: it is removed, and the next open scans
		this->_dc_drop_namespace("a counter that could not be validated after a reopen");
	}
}

string storage_rocksdb::durable_count_state() {
	if (this->durable_count_on()) {
		return "ready";
	}
	return this->durable_count_armed() ? "armed" : "off";
}

int storage_rocksdb::durable_count_arm(const string& token, string& result) {
	// rc81 rollback compatibility: an armed copy carries a marker column family (rc81 cannot open
	// it) and counter keys in the data family (rc81 lists them as user keys). rc82 never arms; the
	// body below stays for the release that drops the rc81 rollback requirement.
	if (!g_allow_durable_count_arm) {
		result = "refused:rollback_compat";
		log_notice("durable count: arm refused (rc81 rollback compatibility)%s", "");
		return -1;
	}
	// v1:<floor>:<inventoryRev>:<hash>: the operator's word that the S1 gate passed
	// (it proves a gate ran, not that the readers are capable: that proof is the CR status)
	vector<string> f;
	{
		string::size_type at = 0;
		for (int i = 0; i < 3; i++) {
			const string::size_type c = token.find(':', at);
			if (c == string::npos) {
				break;
			}
			f.push_back(token.substr(at, c - at));
			at = c + 1;
		}
		f.push_back(token.substr(at));
	}
	int floor = -1;
	if (f.size() == 4 && f[0] == "v1" && !f[1].empty() && f[1].size() <= 4 && !f[2].empty() && !f[3].empty()
			&& f[1].find_first_not_of("0123456789") == string::npos) {
		floor = atoi(f[1].c_str());
	}
	if (floor < 0) {
		result = "refused:token";
		return -1;
	}
	if (floor < live_count::kCountCap) {
		result = "refused:floor";
		return -1;
	}
	if (this->_staging) {
		result = "refused:staging";
		return -1;
	}
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "failed";
			break;
		}
		string cur;
		string cur_err;
		const copy_fs::file_status fs = copy_fs::read_small_file_status(this->_data_dir + "/" + kDurableCountArmedFile, cur, &cur_err);
		if (fs == copy_fs::file_present && cur == token && this->durable_count_armed()) {
			result = "already";
			r = 0;
			break;
		}
		if (copy_fs::write_file_durable(this->_data_dir, kDurableCountArmedFile, token) < 0) {
			result = "failed";
			break;
		}
		__atomic_store_n(&this->_dc_armed, 1, __ATOMIC_RELEASE);
		result = "armed";
		r = 0;
		log_notice("durable count: this node is ARMED (token %s): the counter is built at the next open of this copy", token.c_str());
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::durable_count_disarm(string& result) {
	if (this->_staging) {
		result = "refused:staging";
		return -1;
	}
	pthread_rwlock_wrlock(&this->_mutex_wholelock);
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "failed";
			break;
		}
		// the state goes first (an emitting copy never keeps a `ready` counter that stops
		// being maintained, design 5.5 R3), then the permission
		this->_dc_drop_namespace("disarm");
		string st;
		if (this->_db->Get(this->_read_options, this->_cf_default, live_count::kCounterStateKey, &st).ok()) {
			result = "failed";
			break;
		}
		const string path = this->_data_dir + "/" + kDurableCountArmedFile;
		if (unlink(path.c_str()) != 0 && errno != ENOENT) {
			result = "failed";
			break;
		}
		copy_fs::fsync_dir(this->_data_dir);
		__atomic_store_n(&this->_dc_armed, 0, __ATOMIC_RELEASE);
		result = "disarmed";
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}
// }}}

void storage_rocksdb::set_rebuild_blocked(const string& why) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_rebuild_blocked = why;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::set_rebuild_parked(bool b) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_rebuild_parked = b;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::is_rebuild_parked() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = this->_rebuild_parked;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

bool storage_rocksdb::resume_rebuild() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool was = this->_rebuild_parked;
	this->_rebuild_parked = false;
	this->_discard_grant.clear();		// a plain resume carries no discard
	this->_verdict_released = true;		// ... and ends the wait for the operator's verdict
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (was) {
		log_notice("staged rebuild RESUMED by the operator (a slot is free); the next attempt re-checks capacity, source and copy identity", 0);
	}
	return was;
}

void storage_rocksdb::set_discard_grant(const discard_grant& g) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	discard_grant stamped = g;
	stamped.issued_ms = discard_grant_now_ms();
	this->_discard_grant.set(stamped);
	this->_rebuild_parked = false;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	log_notice("staged rebuild RESUMED by the operator WITH a discard grant for copy %s (map version %llu, attempt %llu): the live copy is discarded before the copy is received, once, only if 1x + reserve fits and every binding still holds",
		g.copy_id.c_str(), (unsigned long long)g.map_version, (unsigned long long)g.attempt);
}

bool storage_rocksdb::take_discard_grant(discard_grant& g) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool had = this->_discard_grant.take(g);
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return had;
}

void storage_rocksdb::clear_discard_grant() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_discard_grant.clear();
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::has_discard_grant() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = !this->_discard_grant.held.empty();
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

uint64_t storage_rocksdb::get_rebuild_attempt() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const uint64_t n = this->_rebuild_attempt;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return n;
}

void storage_rocksdb::note_rebuild_attempt_started() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_rebuild_attempt++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::begin_verdict_wait() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_awaiting_verdict = true;
	this->_verdict_released = false;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::end_verdict_wait() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_awaiting_verdict = false;
	this->_verdict_released = false;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::is_awaiting_verdict() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = this->_awaiting_verdict;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

bool storage_rocksdb::is_verdict_released() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = this->_verdict_released;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

uint64_t storage_rocksdb::get_redundant_discards() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const uint64_t n = this->_redundant_discards;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return n;
}

void storage_rocksdb::note_redundant_discard() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_redundant_discards++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::set_seed_receive(bool concurrent, uint64_t spool_max_bytes, int max_lag_s, uint64_t reader_max_bps) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_recv_concurrent = concurrent;
	this->_seed_recv_spool_max_bytes = spool_max_bytes;
	this->_seed_recv_max_lag_s = max_lag_s;
	this->_seed_recv_reader_max_bps = reader_max_bps;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

storage_rocksdb::seed_receive_config storage_rocksdb::get_seed_receive() {
	seed_receive_config c;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	c.concurrent = this->_seed_recv_concurrent;
	c.spool_max_bytes = this->_seed_recv_spool_max_bytes;
	c.max_lag_s = this->_seed_recv_max_lag_s;
	c.reader_max_bps = this->_seed_recv_reader_max_bps;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return c;
}

void storage_rocksdb::get_seed_receive_stats(seed_receive_stats& out) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	out.active = this->_seed_recv_active;
	out.spool_bytes = this->_seed_recv_spool_bytes;
	out.reader_lag_seconds = this->_seed_recv_lag_s;
	out.aborted = this->_seed_recv_aborted;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::note_seed_receive(bool active, uint64_t spool_bytes, uint64_t lag_s) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_recv_active = active;
	this->_seed_recv_spool_bytes = active ? spool_bytes : 0;
	this->_seed_recv_lag_s = active ? lag_s : 0;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::note_seed_aborted(const std::string& reason) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_recv_aborted[reason]++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::note_seed_space_refusal(const std::string& master_id, const std::string& epoch) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_space_refused = true;
	this->_seed_space_master_id = master_id;
	this->_seed_space_epoch = epoch;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	this->note_seed_aborted("source_no_space");
	log_warning("the concurrent seed is given up: the source has no room for it (busy space; master_id=%s, epoch=%s): the next attempts offer no seed token (the serial rebuild) until a reconstruction completes or the source changes",
		master_id.c_str(), epoch.c_str());
}

bool storage_rocksdb::seed_offer_allowed(const std::string& master_id, const std::string& epoch) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	if (this->_seed_space_refused && (this->_seed_space_master_id != master_id || this->_seed_space_epoch != epoch)) {
		this->_seed_space_refused = false;
	}
	const bool allowed = !this->_seed_space_refused;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return allowed;
}

void storage_rocksdb::clear_seed_space_refusal() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_space_refused = false;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::set_rebuild_in_flight(bool b) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_rebuild_in_flight = b;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::is_rebuild_in_flight() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = this->_rebuild_in_flight;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

string storage_rocksdb::get_rebuild_blocked() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	string v = this->_rebuild_blocked;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return v;
}

void storage_rocksdb::note_staged_result(bool switched) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	if (switched) this->_staged_switched++; else this->_staged_abandoned++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

uint64_t storage_rocksdb::get_staged_switched() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	uint64_t v = this->_staged_switched;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return v;
}

uint64_t storage_rocksdb::get_staged_abandoned() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	uint64_t v = this->_staged_abandoned;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return v;
}

string storage_rocksdb::new_attempt_id() {
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);
	// short and filesystem-safe; unique enough per data_dir
	return string(buf).substr(0, 8) + string(buf).substr(9, 4);
}

int storage_rocksdb::make_staging_dir(const string& attempt, string& path) {
	if (this->_staging || attempt.empty() || attempt.find('/') != string::npos) {
		return -1;
	}
	if (this->_refuse_if_switch_unresolved("make_staging_dir")) {
		return -1;		// no new copy while a switch is unresolved (review P1)
	}
	path = this->_data_dir + "/" + copy_fs::kStagingPrefix + attempt;
	if (copy_fs::dir_exists(path)) {
		log_err("staging: [%s] already exists; refusing to reuse it", path.c_str());
		return -1;
	}
	if (mkdir(path.c_str(), 0700) != 0) {
		log_err("staging: cannot create [%s]: %s", path.c_str(), util::strerror(errno));
		return -1;
	}
	if (!copy_fs::same_device(this->_data_dir, path)) {
		log_err("staging: [%s] is not on the data dir's filesystem (the switch would not be atomic)", path.c_str());
		copy_fs::remove_tree_path(path);
		return -1;
	}
	return copy_fs::fsync_dir(this->_data_dir);
}

storage_rocksdb* storage_rocksdb::open_staging(const string& attempt, bool existing_files, int64_t carried_count) {
	if (this->_staging || attempt.empty() || attempt.find('/') != string::npos) {
		return NULL;
	}
	if (this->_refuse_if_switch_unresolved("open_staging")) {
		return NULL;
	}
	string path = this->_data_dir + "/" + copy_fs::kStagingPrefix + attempt;
	if (!existing_files) {
		if (this->make_staging_dir(attempt, path) < 0) {
			return NULL;
		}
	} else if (!copy_fs::dir_exists(path) || !copy_fs::same_device(this->_data_dir, path)) {
		log_err("staging: [%s] does not exist or is not on the data dir's filesystem", path.c_str());
		return NULL;
	}
	// A small cache and write buffer: the staging copy is written, not
	// served, and on tmpfs its memory counts against the pod as well.
	storage_rocksdb* s = new storage_rocksdb(this->_data_dir, this->_mutex_slot_size, this->_header_cache_size,
		8, std::min<uint64_t>(this->_write_buffer_size_mb, 32), 2,
		this->_wal_ttl_seconds, this->_wal_size_limit_mb, false);
	s->_staging = true;
	s->_data_path = path;
	s->_dc_armed = this->_dc_armed;		// a staging copy gets its own counter, written by its own seed
	s->set_max_total_wal_size_mb(this->_max_total_wal_size_mb);
	s->set_blob_gc(this->_blob_gc);
	s->_count_scan_fail_for_test = this->_staging_open_scan_fail_for_test;
	this->_staging_open_scan_fail_for_test = false;
	// the live-key count the source stated for the received checkpoint (only a received checkpoint has one); the
	// open uses it only if the checkpoint's own counter confirms it, and then skips the received metadata family's
	// tombstone scan, which adopt_history drops (as the standby's swap does)
	s->_staging_carried_count = existing_files ? carried_count : -1;
	s->_open_skip_tomb_scan = s->_staging_carried_count >= 0;
	const int opened = s->open();
	s->_open_skip_tomb_scan = false;
	s->_count_scan_fail_for_test = false;
	if (opened < 0) {
		log_err("staging: the copy at [%s] does not open", path.c_str());
		delete s;
		return NULL;
	}
	log_notice("staging copy opened at [%s] (copy %s, %s)", path.c_str(), s->get_copy_id().c_str(),
		existing_files ? "received files" : "new and empty");
	return s;
}

int storage_rocksdb::adopt_history(const string& master_id, const string& epoch, uint64_t cursor) {
	if (!this->_staging || this->_db == NULL || master_id.empty()) {
		return -1;
	}
	const string adopted = epoch.empty() ? this->get_source_epoch() : epoch;
	if (adopted.empty()) {
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		// inherited replication metadata (a checkpoint carries the source's)
		// is expressed in another sequence space: start from an empty family
		if (this->_cf_meta != NULL) {
			this->_tomb_set(0, false, "metadata family being dropped (history adopted)");
			rocksdb::Status ds = this->_db->DropColumnFamily(this->_cf_meta);
			this->_db->DestroyColumnFamilyHandle(this->_cf_meta);
			this->_cf_meta = NULL;
			if (!ds.ok()) {
				log_err("staging: could not drop the inherited replication metadata: %s", ds.ToString().c_str());
				break;
			}
		}
		rocksdb::ColumnFamilyHandle* fresh = NULL;
		rocksdb::Status cs = this->_db->CreateColumnFamily(rocksdb::ColumnFamilyOptions(this->_options), kReplMetaCfName, &fresh);
		if (!cs.ok()) {
			log_err("staging: could not recreate the replication metadata family: %s", cs.ToString().c_str());
			break;
		}
		this->_cf_meta = fresh;
		this->_tomb_set(0, true, "metadata family recreated empty (history adopted)");
		this->_tombstone_sweep_cursor.clear();
		const string next_incarnation = _mint_generation(this->get_incarnation());
		rocksdb::WriteBatch b;
		b.Put(kReplMasterIdKey, master_id);
		b.Put(kReplLastLsnKey, boost::lexical_cast<string>(cursor));
		b.Put(kReplSourceEpochKey, adopted);
		b.Put(kReplSourceEpochReasonKey, epoch.empty() ? "new" : "inherited");
		b.Put(kReplIncarnationKey, next_incarnation);
		b.Delete(kReplRebuiltFromKey);
		b.Delete(kReplRebuiltFromSuspendedKey);
		b.Delete(kReplRestoreDoneKey);
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Write(wo, &b);
		if (!st.ok()) {
			log_err("staging: could not record the adopted history: %s", st.ToString().c_str());
			break;
		}
		pthread_rwlock_wrlock(&this->_mutex_master_id);
		this->_master_id = master_id;
		pthread_rwlock_unlock(&this->_mutex_master_id);
		pthread_rwlock_wrlock(&this->_mutex_generations);
		this->_source_epoch = adopted;
		this->_source_epoch_reason = epoch.empty() ? "new" : "inherited";
		this->_incarnation = next_incarnation;
		this->_rebuilt_from_master_id.clear();
		this->_rebuilt_from_epoch.clear();
		this->_suspended_from_master_id.clear();
		this->_suspended_from_epoch.clear();
		this->_generations_broken = false;
		pthread_rwlock_unlock(&this->_mutex_generations);
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	if (r == 0) {
		// adopting a history writes reserved keys and recreates the metadata family only: the live
		// keys are those of the open (or of the dump), so the count stays. Only a staging copy whose
		// count was never established (the open's scan failed) is scanned here. A rebuild scans once when
		// its scan succeeds and the seal record is valid at the switch, twice when the record is missing
		// or stale (the switch scans); after a failed scan each later step (this one, the copy switch)
		// may scan again. At most 3 scans in one attempt, and the copy is never counted by guess.
		if (!this->_count_exact) {
			this->_dc_seed("staging adopted a history", false);
		}
		log_notice("staging copy %s follows master_id %s, source epoch %s from %llu", this->get_copy_id().c_str(),
			master_id.c_str(), epoch.empty() ? "(none: legacy source; own epoch kept)" : epoch.c_str(), (unsigned long long)cursor);
	}
	return r;
}

int storage_rocksdb::seal() {
	if (!this->_staging || this->_db == NULL) {
		return -1;
	}
	rocksdb::FlushOptions fo;
	fo.wait = true;
	rocksdb::Status f1 = this->_db->Flush(fo, this->_cf_default);
	rocksdb::Status f2 = this->_cf_meta != NULL ? this->_db->Flush(fo, this->_cf_meta) : rocksdb::Status::OK();
	rocksdb::Status w = this->_db->FlushWAL(true);
	if (!f1.ok() || !f2.ok() || !w.ok()) {
		log_err("staging: the copy could not be made durable (flush %s / %s, wal %s)", f1.ToString().c_str(),
			f2.ToString().c_str(), w.ToString().c_str());
		return -1;
	}
	this->close();
	if (copy_fs::fsync_dir(this->_data_path) < 0 || copy_fs::fsync_dir(this->_data_dir) < 0) {
		return -1;
	}
	return 0;
}

int storage_rocksdb::remove_staging(const string& attempt) {
	if (attempt.empty() || attempt.find('/') != string::npos) {
		return -1;
	}
	if (this->_refuse_if_switch_unresolved("remove_staging")) {
		return -1;		// the staging copy may be what the intent needs (review P1)
	}
	const string path = this->_data_dir + "/" + copy_fs::kStagingPrefix + attempt;
	if (copy_fs::remove_tree_path(path) != 0) {
		log_err("staging: could not remove [%s]", path.c_str());
		return -1;
	}
	copy_fs::fsync_dir(this->_data_dir);
	log_notice("staging copy [%s] removed (attempt abandoned; the live copy is unchanged)", path.c_str());
	return 0;
}

int storage_rocksdb::record_retained(const string& attempt, const string& master_id, const string& epoch) {
	const string dir = this->_data_dir + "/" + copy_fs::kRetainedPrefix + attempt;
	if (!copy_fs::dir_exists(dir) || master_id.empty() || epoch.empty()) {
		return -1;
	}
	return copy_fs::write_file_durable(dir, copy_fs::kRetainedRecordFile,
		this->get_copy_id() + " " + master_id + " " + epoch);
}

vector<string> storage_rocksdb::list_retained() {
	vector<string> out;
	DIR* d = opendir(this->_data_dir.c_str());
	if (d == NULL) {
		return out;
	}
	struct dirent* e;
	const size_t plen = strlen(copy_fs::kRetainedPrefix);
	while ((e = readdir(d)) != NULL) {
		const string n = e->d_name;
		if (n.size() > plen && n.compare(0, plen, copy_fs::kRetainedPrefix) == 0
				&& copy_fs::dir_exists(this->_data_dir + "/" + n)) {
			out.push_back(n.substr(plen));
		}
	}
	closedir(d);
	return out;
}

int storage_rocksdb::reap_retained(const string& bound_master_id, const string& bound_epoch, bool bound_eligible, bool own_active, string& report) {
	report.clear();
	int removed = 0;
	const vector<string> attempts = this->list_retained();
	for (size_t i = 0; i < attempts.size(); i++) {
		const string dir = this->_data_dir + "/" + copy_fs::kRetainedPrefix + attempts[i];
		string text;
		retained_record rec;
		const bool has = copy_fs::read_small_file(dir + "/" + copy_fs::kRetainedRecordFile, text) == 0
			&& parse_retained_record(text, rec);
		string why;
		if (!retained_deletable(has, rec, this->get_copy_id(), this->copy_identity_consistent(),
				bound_master_id, bound_epoch, bound_eligible, own_active, why)) {
			report += (report.empty() ? "" : "; ") + attempts[i] + " kept: " + why;
			continue;
		}
		// the live copy is a verified replacement that is bound and Active:
		// a quarantine marker no longer describes it (removed BEFORE the
		// retained copy goes, so a crash never leaves the marker orphaned
		// on a deleted copy's account)
		if (copy_fs::dir_exists(this->_data_dir) && !this->_quarantined_now()) {
			string mt;
			if (copy_fs::read_small_file(this->_data_dir + "/" + kQuarantineMarkerFile, mt) == 0
					&& this->_clear_quarantine_marker("a verified rebuild replaced the post-quarantine copy and is bound and Active") < 0) {
				report += (report.empty() ? "" : "; ") + attempts[i] + " kept: the quarantine marker could not be removed";
				continue;
			}
		}
		if (copy_fs::remove_tree_path(dir) != 0) {
			log_err("retained copy [%s]: deletion failed part-way (what is left stays; checked again)", dir.c_str());
			report += (report.empty() ? "" : "; ") + attempts[i] + " deletion failed";
			continue;
		}
		copy_fs::fsync_dir(this->_data_dir);
		removed++;
		log_notice("retained copy [%s] deleted (%s)", dir.c_str(), why.c_str());
	}
	return removed;
}

int storage_rocksdb::suspend_rebuilt_from() {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	int r = 0;
	const string mid = this->_rebuilt_from_master_id;
	const string ep = this->_rebuilt_from_epoch;
	// the advertised evidence goes FIRST in memory (as clear_rebuilt_from)
	this->_rebuilt_from_master_id.clear();
	this->_rebuilt_from_epoch.clear();
	if (this->_db == NULL) {
		r = -1;
	} else {
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::WriteBatch wb;
		wb.Delete(kReplRebuiltFromKey);
		// NOT the partition binding / restored flag: an attempt that is
		// abandoned leaves the STORED copy as it was (copy retention), and a
		// restored copy of another partition must stay unverified — they go
		// only when the content IS replaced (set_rebuilt_from; a staging
		// switch replaces the whole DB, the source's binding with it)
		if (!mid.empty() && !ep.empty() && !this->_source_epoch.empty()) {
			// atomically: advertised -> suspended (same format and binding)
			wb.Put(kReplRebuiltFromSuspendedKey, mid + " " + ep + " " + this->_source_epoch);
		}
		rocksdb::Status st = this->_db->Write(wo, &wb);
		if (!st.ok()) {
			log_err("failed to suspend the rebuild evidence: %s", st.ToString().c_str());
			r = -1;
		} else if (!mid.empty() && !ep.empty()) {
			this->_suspended_from_master_id = mid;
			this->_suspended_from_epoch = ep;
		}
		// with no advertised evidence, an earlier attempt's suspended record
		// (same stored copy, same local history) stays as it is
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}

int storage_rocksdb::clear_suspended_rebuilt_from() {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_suspended_from_master_id.clear();
	this->_suspended_from_epoch.clear();
	int r = -1;
	if (this->_db != NULL) {
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Delete(wo, kReplRebuiltFromSuspendedKey);
		r = st.ok() ? 0 : -1;
		if (!st.ok()) log_err("failed to clear the suspended rebuild evidence: %s", st.ToString().c_str());
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	return r;
}

string storage_rocksdb::get_suspended_rebuilt_from_master_id() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_suspended_from_master_id;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

string storage_rocksdb::get_suspended_rebuilt_from_epoch() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_suspended_from_epoch;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

int storage_rocksdb::set_rebuilt_from(const string& master_id, const string& epoch) {
	if (master_id.empty() || epoch.empty()
			|| master_id.find(' ') != string::npos || epoch.find(' ') != string::npos) {
		return -1;
	}
	pthread_rwlock_wrlock(&this->_mutex_generations);
	int r = (this->_generations_broken || this->_source_epoch.empty()) ? -1
		: this->_persist_generation(kReplRebuiltFromKey, master_id + " " + epoch + " " + this->_source_epoch);
	if (r == 0) {
		this->_rebuilt_from_master_id = master_id;
		this->_rebuilt_from_epoch = epoch;
		// the stored copy is now the one this evidence describes
		this->_suspended_from_master_id.clear();
		this->_suspended_from_epoch.clear();
		if (this->_db != NULL) {
			rocksdb::WriteOptions wo;
			wo.sync = true;
			rocksdb::WriteBatch wb;
			wb.Delete(kReplRebuiltFromSuspendedKey);
			// a rebuilt copy holds the SOURCE's data: re-bound at activation
			wb.Delete(kPartitionBindingKey);
			wb.Delete(kRestoredUnverifiedKey);
			this->_db->Write(wo, &wb);
		}
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (r == 0) {
		log_notice("rebuild evidence recorded: this copy was rebuilt by a full dump from master_id=%s, source epoch %s (evidence of the history, not of a replication position)", master_id.c_str(), epoch.c_str());
	}
	return r;
}

bool storage_rocksdb::rebuild_evidence_valid(bool truncated, bool dump_ok,
		const string& start_master_id, const string& start_epoch,
		const string& end_master_id, const string& end_epoch) {
	return truncated && dump_ok
		&& !start_master_id.empty() && !start_epoch.empty()
		&& start_master_id == end_master_id && start_epoch == end_epoch;
}

string storage_rocksdb::get_incarnation() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	string v = this->_generations_broken ? string("") : this->_incarnation;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return v;
}

bool storage_rocksdb::generations_broken() const {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	bool b = this->_generations_broken;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return b;
}

/**
 *	Advance the SOURCE EPOCH: this node's history is no longer a continuation
 *	of what followers have been reading. Promotion, a replacement of the local
 *	history, and a bulk rewrite (truncate / flush_all) all qualify. Followers
 *	see a different identity, refuse the old stream and rebuild.
 *
 *	FAIL CLOSED: if the new identity cannot be persisted, the node must not
 *	keep advertising the old one over a changed history. The generations go
 *	UNAVAILABLE, which every replication path refuses on.
 */
int storage_rocksdb::advance_source_epoch(const char* reason) {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	const string minted = _mint_generation(this->_source_epoch);
	int r = this->_persist_generation(kReplSourceEpochKey, minted);
	if (r == 0) {
		this->_source_epoch = minted;
		// This node's own history changed: what it was rebuilt from no
		// longer describes it.
		this->_clear_rebuilt_from_locked();
		// The reason is evidence, not identity: if it cannot be persisted it is
		// left UNKNOWN (empty), never guessed, and a repair that needs it defers.
		const string why = reason != NULL ? reason : "";
		if (this->_persist_generation(kReplSourceEpochReasonKey, why) == 0) {
			this->_source_epoch_reason = why;
		} else {
			this->_source_epoch_reason = "";
		}
	} else {
		this->_generations_broken = true;
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (r == 0) {
		log_notice("source epoch advanced to %s (reason: %s; followers of the previous history must rebuild)", minted.c_str(), reason != NULL ? reason : "");
	} else {
		log_err("could not persist the new source epoch: this node's history changed but the identity did not — replication is now UNAVAILABLE here (fail closed)", 0);
	}
	return r;
}

/**
 *	Advance the RECEIVER INCARNATION: this node's own copy was replaced, so
 *	streams and forwarded changes issued against the previous copy must be
 *	refused rather than applied onto the new one. Same fail-closed rule.
 */
int storage_rocksdb::advance_incarnation() {
	pthread_rwlock_wrlock(&this->_mutex_generations);
	const string minted = _mint_generation(this->_incarnation);
	int r = this->_persist_generation(kReplIncarnationKey, minted);
	if (r == 0) {
		this->_incarnation = minted;
	} else {
		this->_generations_broken = true;
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (r == 0) {
		log_notice("receiver incarnation advanced to %s (deliveries for the previous copy are refused)", minted.c_str());
	} else {
		log_err("could not persist the new receiver incarnation: this node's copy was replaced but the identity did not change — replication is now UNAVAILABLE here (fail closed)", 0);
	}
	return r;
}

int storage_rocksdb::regenerate_master_id() {
	// Mint a fresh UUID (same generator as _load_or_generate_master_id) and
	// persist it via set_master_id (durable Put + in-memory swap under
	// _mutex_master_id). Used to deliberately break lineage at promotion so a
	// former master's inflated replication cursor can never be compared, across
	// a discontinuous sequence space, against this node's own sequence.
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);
	string new_id = buf;
	log_notice("regenerating master id (promotion with inverted replication cursor)", 0);
	return this->set_master_id(new_id);
}
// }}}

// {{{ public methods
/**
 *	Open the DB with the default column family and the replication-metadata
 *	one, creating the latter when the directory predates it. Every open site
 *	goes through here: RocksDB refuses to open a directory whose column
 *	families are not all listed, so a single place has to know about them.
 */
rocksdb::Status storage_rocksdb::_open_db(const string& path) {
	{
		string why;
		if (this->switch_unresolved_snapshot(why)) {
			// never create a DB where the live copy may be missing (review P1)
			return rocksdb::Status::Aborted("copy switch unresolved: " + why);
		}
	}
	vector<string> existing;
	rocksdb::Status ls = rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(this->_options), path, &existing);
	bool has_meta = false;
	bool has_marker = false;
	if (ls.ok()) {
		for (size_t i = 0; i < existing.size(); i++) {
			if (existing[i] == kReplMetaCfName) {
				has_meta = true;
			} else if (existing[i] == live_count::kMarkerCfName) {
				has_marker = true;
			} else if (existing[i] != rocksdb::kDefaultColumnFamilyName) {
				// fail closed: a family this binary does not know is never opened
				// around (RocksDB would refuse it as well; the reason is named)
				log_err("RocksDB directory has an unknown column family [%s]: refusing to open", existing[i].c_str());
				return rocksdb::Status::InvalidArgument("unknown column family: " + existing[i]);
			}
		}
	}

	if (has_marker) {
		// The capability the marker records is read BEFORE the read-write open: a
		// refusal must leave the directory byte-identical
		int need = -1;
		rocksdb::Status rs = live_count::marker_required_cap_readonly(this->_options, path, existing, &need);
		if (!rs.ok()) {
			return rs;
		}
		if (!live_count::reader_may_open(live_count::kCountCap, need)) {
			log_err("count marker requires count_cap %d (this binary has %d, -1 = unreadable): refusing to open, the directory is unchanged", need, live_count::kCountCap);
			return rocksdb::Status::NotSupported("count marker requires a newer reader");
		}
	}

	// the operator is registered on every family's options (default is the one
	// that matters), whatever the caller's _options held
	rocksdb::ColumnFamilyOptions cf_options(this->_options);
	cf_options.merge_operator = live_count::merge_operator();
	vector<rocksdb::ColumnFamilyDescriptor> descriptors;
	descriptors.push_back(rocksdb::ColumnFamilyDescriptor(rocksdb::kDefaultColumnFamilyName, cf_options));
	if (has_meta) {
		descriptors.push_back(rocksdb::ColumnFamilyDescriptor(
			kReplMetaCfName, rocksdb::ColumnFamilyOptions(this->_options)));
	}
	if (has_marker) {
		descriptors.push_back(rocksdb::ColumnFamilyDescriptor(
			live_count::kMarkerCfName, rocksdb::ColumnFamilyOptions(this->_options)));
	}

	vector<rocksdb::ColumnFamilyHandle*> handles;
	rocksdb::DBOptions open_options(this->_options);
	// WAL_PIN (wal_pin.h) is read BEFORE DB::Open: the open's own cleanup
	// would otherwise archive-purge or delete what a pinned follower needs
	this->_wal_pin_before_open(open_options);
	rocksdb::Status st = rocksdb::DB::Open(open_options, path, descriptors, &handles, &this->_db);
	if (!st.ok()) {
		return st;
	}
	// before any follower can be answered (the caller has not published the
	// handle yet)
	this->_wal_pin_after_open();
	// the installed leader generation lives in a file of the data dir, outside
	// the DB (a copy switch replaces the DB, never the generation)
	if (!this->_staging) {
		this->_fence_gen_load();
	}
	this->_cf_default = handles[0];
	this->_cf_meta = NULL;
	this->_cf_count_marker = NULL;
	if (has_meta) {
		this->_cf_meta = handles[1];
	}
	if (has_marker) {
		this->_cf_count_marker = handles[has_meta ? 2 : 1];
		// fail closed: the marker names the capability a reader needs; a binary
		// below it (or a marker that cannot be read) must not serve this copy
		const int need = live_count::marker_required_cap(this->_db, this->_cf_count_marker);
		if (!live_count::reader_may_open(live_count::kCountCap, need)) {
			log_err("count marker requires count_cap %d (this binary has %d, -1 = unreadable): refusing to open", need, live_count::kCountCap);
			this->_close_db();
			return rocksdb::Status::NotSupported("count marker requires a newer reader");
		}
	}
	if (!has_meta) {
		rocksdb::ColumnFamilyHandle* cf = NULL;
		rocksdb::Status cs = this->_db->CreateColumnFamily(
			rocksdb::ColumnFamilyOptions(this->_options), kReplMetaCfName, &cf);
		if (!cs.ok()) {
			log_err("failed to create the replication metadata column family: %s", cs.ToString().c_str());
			return cs;
		}
		this->_cf_meta = cf;
	}
	// every DB handle (open, reopen, swap, staging switch, resets) starts
	// with an exact live tombstone count: the counter is in memory only
	if (this->_open_skip_tomb_scan) {
		// a checkpoint being swapped in: its metadata family is the SOURCE's and is dropped and
		// recreated empty by the swap (which then sets the exact count, 0); scanning it (one row per
		// key, ~72M rows) would count what is about to be discarded
		this->_tomb_set(0, false, "metadata family of a received checkpoint, replaced by the swap");
		return rocksdb::Status::OK();
	}
	this->_seed_repl_tombstones_by_scan(has_meta ? "open" : "open (new metadata family)");
	return rocksdb::Status::OK();
}

void storage_rocksdb::_close_db() {
	// kept WAL iterators belong to the handle: gone before it
	this->_wal_tail_drop_all();
	__atomic_store_n(&this->_user_write_known_db, static_cast<rocksdb::DB*>(NULL), __ATOMIC_RELEASE);
	if (this->_db != NULL) {
		// the live count describes this copy: unknown until the next seed
		__atomic_store_n(&this->_dc_on, 0, __ATOMIC_RELEASE);
		__atomic_store_n(&this->_dc_exact, 0, __ATOMIC_RELEASE);
		this->_tomb_set(0, false, "copy closed");
		if (this->_cf_count_marker != NULL) {
			this->_db->DestroyColumnFamilyHandle(this->_cf_count_marker);
			this->_cf_count_marker = NULL;
		}
		if (this->_cf_meta != NULL) {
			this->_db->DestroyColumnFamilyHandle(this->_cf_meta);
			this->_cf_meta = NULL;
		}
		if (this->_cf_default != NULL) {
			this->_db->DestroyColumnFamilyHandle(this->_cf_default);
			this->_cf_default = NULL;
		}
		delete this->_db;
		this->_db = NULL;
	}
}

int storage_rocksdb::open() {
	if (this->_open) {
		log_warning("storage has been already opened", 0);
		return -1;
	}

	// Copy retention (design §4.2): resolve an interrupted switch from what
	// exists on disk BEFORE the live DB is opened; only then remove the
	// unfinished staging copies.
	if (!this->_staging && copy_fs::dir_exists(this->_data_dir)) {
		string report;
		if (copy_fs::recover(this->_data_dir, "flare.rocksdb", report) < 0) {
			log_err("storage open refused: the copy switch could not be resolved (%s)", report.c_str());
			return -1;
		}
		// an in-place restore the hook prepared: switched in with the live
		// copy RETAINED, before the unfinished staging copies are removed
		if (this->_apply_restore_switch() < 0) {
			log_err("storage open refused: the prepared in-place restore could not be applied safely (nothing was removed)", 0);
			return -1;
		}
		if (copy_fs::cleanup_staging(this->_data_dir) < 0) {
			// an intent still present or UNREADABLE: nothing is removed, and
			// the live DB is not opened over an unresolved switch (review P1)
			log_err("storage open refused: staging copies could not be cleaned up safely (switch intent present or unreadable)", 0);
			return -1;
		}
		// the WAL spool of an in-cluster rebuild that did not finish (concurrent seed, design §2.5): it belongs to the
		// attempt whose staging copy was just removed, and nothing of an older checkpoint may be matched against a new one
		{
			const int sp = copy_fs::remove_prefixed(this->_data_dir, rebuild_spool_prefix());
			if (sp > 0) {
				log_notice("storage open: %d unfinished rebuild WAL spool(s) removed", sp);
			}
		}
		// no transfer of the previous process survives it: its serve and
		// receive areas are removed (design §5)
		copy_fs::remove_prefixed(this->_data_dir, "snapshot.serve.");
		copy_fs::remove_prefixed(this->_data_dir, "snapshot.recv.");
	}

	// A wipe on the operator's word (or an approval) that a crash interrupted
	// is finished before anything is served (spec: the discard is crash-safe)
	if (!this->_staging && this->_finish_interrupted_discard() < 0) {
		log_err("storage open refused: an interrupted copy discard could not be finished", 0);
		return -1;
	}

	// Never expose a half-restored copy (design §3.9(D)).
	string discarded_pred;
	string discarded_chain;
	if (!this->_staging && this->_discard_incomplete_restore(discarded_pred, discarded_chain) < 0) {
		log_err("storage open refused: an interrupted restore could not be cleaned up", 0);
		return -1;
	}

	rocksdb::Status status = this->_open_db(this->_data_path);
	if (!status.ok()) {
		log_err("RocksDB::Open() failed: %s", status.ToString().c_str());
		this->_close_db();
		return -1;
	}

	// The clean-shutdown record is only valid while no sequence number was spent
	// since the close, and the identity writes below spend some: read it HERE, use
	// it in _dc_seed once the identity is settled.
	this->_dc_record_ok = !this->_staging && this->_read_count_record(this->_dc_record);

	// A staging copy made from received checkpoint files: what history do
	// those files carry? Read BEFORE generations are initialised (that would
	// mint one for a copy that has none).
	if (this->_staging) {
		string e;
		rocksdb::Status es = this->_db->Get(this->_read_options, kReplSourceEpochKey, &e);
		this->_staging_found_epoch = es.ok() ? e : string("");
	}

	// Establish this DB's master identity token. Must succeed; otherwise
	// the WAL replication subsystem cannot detect cross-lineage sync
	// attempts, so we fail closed.
	if (this->_load_or_generate_master_id() < 0) {
		this->_close_db();
		return -1;
	}
	if (!this->_staging && this->_recover_restore_reservation() < 0) {
		log_err("failed to resolve a restore reservation left at the last stop", 0);
		this->_close_db();
		return -1;
	}
	if (this->_load_or_init_generations() < 0) {
		log_err("failed to initialise replication generations", 0);
		return -1;
	}
	{
		// the copy identity: load, or mint for a copy that has none yet
		// The two records (reserved key, COPY_ID file) are both updated
		// BEFORE the content changes. A copy whose records disagree (a
		// crash between the two writes) is NOT a normal healthy copy: it is
		// flagged inconsistent until a verified rebuild replaces it.
		string v;
		rocksdb::Status cs = this->_db->Get(this->_read_options, kCopyIdKey, &v);
		string f;
		string ferr;
		const copy_fs::file_status fs = copy_fs::read_small_file_status(this->_data_path + "/" + copy_fs::kCopyIdFile, f, &ferr);
		const bool file_unreadable = fs == copy_fs::file_error;
		const bool has_file = fs == copy_fs::file_present && !f.empty();
		const bool has_key = cs.ok() && !v.empty();
		const string restored_marker = this->_data_path + "/RESTORED";
		struct stat rst;
		const bool restored = !this->_staging && stat(restored_marker.c_str(), &rst) == 0;
		if (this->_staging) {
			// COUNT CARRIED WITH THE SNAPSHOT (the staged rebuild's): confirmed only while the checkpoint's own
			// durable counter - written in the same batches as the data, so exact for this very sequence - names
			// the checkpoint's copy (the SOURCE's key, read before the new identity replaces it) and equals the
			// stated count. Anything else (none, no counter, another format, another number) scans, as before.
			if (this->_staging_carried_count >= 0) {
				uint64_t cp_n = 0;
				if (has_key && dc_read_counter(this->_db, this->_cf_default, this->_read_options, v, cp_n) == 0
						&& cp_n == static_cast<uint64_t>(this->_staging_carried_count)) {
					this->_staging_carried_ok = true;
				} else {
					log_notice("staging open: the count carried with the snapshot (%lld) is not confirmed by the checkpoint's own counter -> scanning", (long long)this->_staging_carried_count);
				}
			}
			// a staging copy is always a different copy (received checkpoint
			// files carry the SOURCE's key and no COPY_ID file)
			if (this->new_copy_identity("staging copy") < 0) {
				log_err("failed to give the staging copy an identity", 0);
				return -1;
			}
		} else if (file_unreadable) {
			// the COPY_ID file exists but cannot be read (review P1): never
			// minted over, never assumed absent — not a healthy copy
			this->_copy_id = has_key ? v : string("");
			this->_copy_identity_consistent = false;
			log_err("CRITICAL: the COPY_ID file could not be read (%s): this copy is not treated as a healthy copy (no approvals, no read binding, not promotable, not a repair source); no new identity is minted", ferr.c_str());
		} else if (restored) {
			// put in place by a restore (backup bootstrap, restore hook): a
			// checkpoint carries the reserved key of the copy it was taken
			// from and no COPY_ID file. It is a DIFFERENT copy: a new
			// identity, then the marker goes (a crash in between mints again)
			if (this->new_copy_identity("restored copy (RESTORED marker)") < 0) {
				log_err("failed to give the restored copy an identity", 0);
				return -1;
			}
			// restore provenance: until a map makes it the master of the
			// partition (and routing layout) its binding names, it is not
			// verified — durably, BEFORE the marker goes
			if (this->_persist_generation(kRestoredUnverifiedKey, "1") < 0) {
				log_err("failed to record the restored copy as unverified", 0);
				return -1;
			}
			log_notice("restored copy: partition binding [%s] — it serves as a master only of that partition under that routing layout", this->get_partition_binding().c_str());
			unlink(restored_marker.c_str());
			copy_fs::fsync_dir(this->_data_path);
		} else if (!has_key && !has_file) {
			if (this->new_copy_identity("first open of a copy without an identity") < 0) {
				log_err("failed to initialise the copy identity", 0);
				return -1;
			}
			this->_copy_identity_consistent = true;
		} else if (has_key && has_file && v == f) {
			this->_copy_id = v;
			this->_copy_identity_consistent = true;
		} else {
			this->_copy_id = has_key ? v : f;
			this->_copy_identity_consistent = false;
			log_err("CRITICAL: copy identity INCONSISTENT (reserved key [%s], COPY_ID file [%s]): this copy is not treated as a healthy copy (no approvals, no read binding, not promotable, not a repair source) until a verified rebuild replaces it",
				has_key ? v.c_str() : "(none)", has_file ? f.c_str() : "(none)");
		}
	}

	// curr_items. The copy identity is settled above, which the durable counter
	// needs (its state names the copy), so the seed runs here. In order: the
	// validated durable counter (no scan), the clean-shutdown record, one exact
	// scan; on a node the operator armed the copy then becomes `ready` (the
	// blocking Stage 1 backfill, once). See _dc_seed and docs/durable-key-count-s2.md.
	this->_dc_load_armed_file();
	if (this->_staging && this->_staging_carried_ok) {
		// the keys are the checkpoint's and the reserved/identity writes are outside the count: the count now is the
		// count at the checkpoint. The counter state, which names the source's copy, is replaced by one bound to
		// THIS copy (a later open and the copy switch trust it); the source's is never trusted without this proof.
		const uint64_t exact = static_cast<uint64_t>(this->_staging_carried_count);
		this->_curr_items.sub(this->_curr_items.fetch());
		if (exact > 0) this->_curr_items.add(exact);
		this->_count_exact = true;
		__atomic_store_n(&this->_dc_exact, 1, __ATOMIC_RELEASE);
		log_notice("curr_items: counts from the snapshot: %llu live key(s), no scan", (unsigned long long)exact);
		if (this->durable_count_armed()) {
			this->_dc_install(exact, "staging copy, count carried with the snapshot");
		} else {
			this->_dc_drop_namespace("staging copy of a node that keeps no counter");
		}
	} else {
		this->_dc_seed("open", true);
	}

	if (!this->_staging) {
		this->_quarantined = this->_quarantined_now();
		if (this->_quarantined) {
			log_err("CRITICAL: this copy (%s) is the empty copy left by a quarantine (quarantine.marker): it is NOT a healthy copy (no reads, not promotable, not a repair source) until a verified rebuild replaces it", this->get_copy_id().c_str());
		}
	}

	if (!this->_staging) {
		this->recover_bulk_pending();
		if (!discarded_pred.empty()) {
			this->_record_discarded_restore_chain(discarded_pred, discarded_chain);
		}
	}

	log_notice("storage open (path=%s, type=%s, master_id=%s, sync_writes=%s, wal_ttl=%llus, wal_size_limit=%lluMB)",
		this->_data_path.c_str(), storage::type_cast(this->_type).c_str(), this->get_master_id().c_str(),
		this->_sync_writes ? "true" : "false",
		(unsigned long long)this->_wal_ttl_seconds,
		(unsigned long long)this->_wal_size_limit_mb);
	this->_open = true;

	return 0;
}

int storage_rocksdb::close() {
	if (!this->_open) {
		log_warning("storage is not yet opened", 0);
		return -1;
	}

	// Clean up any active iteration
	if (this->_iter_snapshot) {
		this->iter_end();
	}

	this->_write_count_record();
	this->_close_db();
	// the options a pass held went with the DB; the next open starts from its own
	__atomic_store_n(&this->_blob_gc_pass_open, false, __ATOMIC_RELEASE);

	log_debug("storage close", 0);
	this->_open = false;

	return 0;
}

int storage_rocksdb::set(entry& e, result& r, int b) {
	log_info("set (key=%s, flag=%d, expire=%ld, size=%llu, version=%llu, behavior=%x)",
		e.key.c_str(), e.flag, e.expire, e.size, e.version, b);

	// Reject attempts to touch reserved replication metadata keys from
	// any user-visible path. Returning result_not_stored mirrors the
	// semantics clients already see for version conflicts, so existing
	// error-handling in upstream code paths Just Works.
	if (is_reserved_key(e.key)) {
		log_warning("refusing set on reserved key (key=%s)", e.key.c_str());
		r = result_not_stored;
		return 0;
	}

	int mutex_index = 0;
	if ((b & behavior_skip_lock) == 0) {
		mutex_index = e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size;
	}

	uint8_t* p = NULL;
	try {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_rdlock(&this->_mutex_wholelock);
			pthread_rwlock_wrlock(&this->_mutex_slot[mutex_index]);
		}

		if (this->_db == NULL) {
			// Handle closed by a failed reopen (ENOSPC path) — hard error,
			// never dereference NULL.
			throw -1;
		}
		if (this->_note_user_write() < 0) {
			throw -1;
		}

		// get current entry
		entry e_current;
		int e_current_exists = 0;
		if (b & (behavior_append | behavior_prepend | behavior_touch)) {
			result r;
			e_current.key = e.key;
			int n = this->get(e_current, r, behavior_skip_lock);
			if (r == result_not_found || n < 0) {
				this->_get_header_cache(e_current.key, e_current);
				e_current_exists = -1;
			} else {
				e_current_exists = 0;
			}
		} else {
			e_current_exists = this->_get_header(e.key, e_current);
		}

		// determine state
		enum st {
			st_alive,
			st_not_expired,
			st_gone,
		};
		int e_current_st = st_alive;
		if (e_current_exists == 0) {
			if ((b & behavior_skip_timestamp) == 0 && e_current.expire > 0 && e_current.expire <= stats_object->get_timestamp()) {
				e_current_st = st_gone;
			}
		} else {
			if ((b & behavior_skip_timestamp) == 0 && e_current.expire > 0 && e_current.expire > stats_object->get_timestamp()) {
				e_current_st = st_not_expired;
			} else {
				e_current_st = st_gone;
			}
		}

		// check for "add"
		if ((b & behavior_add) != 0 && e_current_st != st_gone) {
			log_debug("behavior=add and data exists (or delete queue not expired) -> skip setting", 0);
			r = result_not_stored;
			throw 0;
		}

		// check for "replace"
		if ((b & behavior_replace) != 0 && e_current_st != st_alive) {
			log_debug("behavior=replace and data not found (or delete queue not expired) -> skip setting", 0);
			r = result_not_stored;
			throw 0;
		}

		// check for "touch" and "gat"
		if ((b & behavior_touch) != 0 && e_current_st != st_alive) {
			log_debug("behavior=touch and data not found (or delete queue not expired) -> skip setting", 0);
			r = result_not_found;
			throw 0;
		}

		// version handling
		if (b & behavior_cas) {
			if (e_current_st == st_gone) {
				log_debug("behavior=cas and data not found -> skip setting", 0);
				r = result_not_found;
				throw 0;
			}
			if (e.version != e_current.version) {
				log_info("behavior=cas and specified version is not equal to current version -> skip setting (current=%llu, specified=%llu)", e_current.version, e.version);
				r = result_exists;
				throw 0;
			}
			e.version++;
		} else if (b & behavior_touch) {
			// touch does not update the version
			e.version = e_current.version;
		} else if ((b & behavior_skip_version) == 0 && e.version != 0) {
			if ((e_current_st == st_alive || (b & behavior_dump) != 0) && e.version <= e_current.version) {
				log_info("specified version is older than (or equal to) current version -> skip setting (current=%llu, specified=%llu)", e_current.version, e.version);
				r = result_not_stored;
				throw 0;
			}
		} else if (e.version == 0) {
			e.version = e_current.version+1;
			log_debug("updating version (version=%llu)", e.version);
		}

		// the largest value this node accepts as the deciding master (append and
		// prepend: the merged result); checked under the key's lock, before the
		// merged buffer is built
		if (b & behavior_cap_value) {
			uint64_t result_size = e.size;
			if ((b & (behavior_append | behavior_prepend)) && e_current_st == st_alive) {
				result_size += e_current.size;
			}
			if (result_size > entry::max_client_data_size) {
				log_info("value over the accepted maximum -> skip setting (key=%s, size=%llu)", e.key.c_str(), static_cast<unsigned long long>(result_size));
				r = result_too_large;
				throw 0;
			}
		}

		// prepare data for storage
		if (b & (behavior_append | behavior_prepend)) {
			if (e_current_st != st_alive) {
				log_warning("behavior=append|prepend but no data exists -> skip setting", 0);
				throw -1;
			}
			// memcached ignores expire and flag in case of append|prepend
			e.expire = e_current.expire;
			e.flag = e_current.flag;
			p = new uint8_t[entry::header_size + e.size + e_current.size];
			uint64_t e_size = e.size;
			e.size += e_current.size;
			this->_serialize_header(e, p);

			// :(
			if (b & behavior_append) {
				memcpy(p+entry::header_size, e_current.data.get(), e_current.size);
				memcpy(p+entry::header_size+e_current.size, e.data.get(), e_size);
			} else {
				memcpy(p+entry::header_size, e.data.get(), e_size);
				memcpy(p+entry::header_size+e_size, e_current.data.get(), e_current.size);
			}
			shared_byte data(new uint8_t[e.size]);
			memcpy(data.get(), p+entry::header_size, e.size);
			e.data = data;
		} else if (b & behavior_touch) {
			// copy everything except the expiration
			e.flag = e_current.flag;
			e.size = e_current.size;
			e.data = e_current.data;
			p = new uint8_t[entry::header_size + e.size];
			this->_serialize_header(e, p);
			memcpy(p+entry::header_size, e_current.data.get(), e.size);
		} else {
			p = new uint8_t[entry::header_size + e.size];
			this->_serialize_header(e, p);
			memcpy(p+entry::header_size, e.data.get(), e.size);
		}

		// Write to RocksDB
		rocksdb::Slice key_slice(e.key);
		rocksdb::Slice value_slice(reinterpret_cast<char*>(p), entry::header_size + e.size);
		// durable count: a Put that creates the key carries +1 in the SAME batch.
		// The Merge goes FIRST so the Put keeps the last sequence number of the
		// batch, which is the ORDER LABEL read below (the WAL decoder of a
		// follower labels the Put with its own position in the batch).
		rocksdb::Status status;
		if (_test_put_fault) {
			status = rocksdb::Status::IOError("injected put failure");
		} else if (e_current_exists < 0 && this->durable_count_on()) {
			rocksdb::WriteBatch wb;
			if (!this->_dc_merge(wb, 1, e.key)) {
				status = rocksdb::Status::Corruption("durable count: the delta could not be staged");
			} else {
				wb.Put(key_slice, value_slice);
				status = this->_db->Write(this->_write_options, &wb);
			}
		} else {
			status = this->_db->Put(this->_write_options, key_slice, value_slice);
		}

		// A write that failed is an error (op_set answers SERVER_ERROR), not
		// NOT_STORED: NOT_STORED is the answer of the version check and of
		// add/replace, and a cross-cluster forward or seed counts it as a
		// no-op (the destination already holds that key).
		if (!this->_note_write_status(status, "set")) {
			log_err("RocksDB::Put() failed: %s", status.ToString().c_str());
			throw -1;
		}

		r = (b & behavior_touch) ? result_touched : result_stored;
		// ORDER LABEL (design §3.9(B)): read INSIDE the key's critical
		// section. Read after the write and while the slot lock is still
		// held, so the next change to this key — which must take the same
		// lock — is guaranteed a strictly greater value. Reading it after
		// the lock is released is the counterexample that resurrects a
		// deleted key, so this must not be moved into the caller.
		e.seq_label = this->_db->GetLatestSequenceNumber();

		// O(1) curr_items bookkeeping: this Put created a key that was not
		// physically present (e_current_exists reflects a real Get above).
		if (e_current_exists < 0) {
			this->_curr_items.incr();
		}

		delete[] p;
		p = NULL;

	} catch (int e) {
		if (p) {
			delete[] p;
		}
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return e;
	}

	if ((b & behavior_skip_lock) == 0) {
		pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}

	return 0;
}

int storage_rocksdb::get(entry& e, result& r, int b) {
	log_debug("get (key=%s, behavior=%x)", e.key.c_str(), b);

	// Reserved keys are invisible to readers.
	if (is_reserved_key(e.key)) {
		r = result_not_found;
		return 0;
	}

	int mutex_index = 0;
	if ((b & behavior_skip_lock) == 0) {
		mutex_index = e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size;
	}

	bool expired = false;

	try {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_rdlock(&this->_mutex_wholelock);
			pthread_rwlock_rdlock(&this->_mutex_slot[mutex_index]);
		}

		if (this->_db == NULL) {
			// Handle closed by a failed reopen (ENOSPC path) — hard error,
			// never dereference NULL.
			throw -1;
		}

		string value;
		rocksdb::Status status = this->_db->Get(this->_read_options, e.key, &value);

		if (!status.ok()) {
			if (status.IsNotFound()) {
				log_debug("key not found (key=%s)", e.key.c_str());
				r = result_not_found;
			} else {
				log_err("RocksDB::Get() failed: %s", status.ToString().c_str());
				if (b & behavior_read_error) {
					r = result_none;
					throw -1;
				}
				r = result_not_found;
			}
			throw 0;
		}

		if (value.size() < static_cast<size_t>(entry::header_size)) {
			log_err("invalid data size (key=%s, size=%zu)", e.key.c_str(), value.size());
			if (b & behavior_read_error) {
				r = result_none;
				throw -1;
			}
			r = result_not_found;
			throw 0;
		}

		// Deserialize header
		const uint8_t* value_ptr = reinterpret_cast<const uint8_t*>(value.data());
		this->_unserialize_header(value_ptr, value.size(), e);

		// Check expiration
		if ((b & behavior_skip_timestamp) == 0 && e.expire > 0 && e.expire <= stats_object->get_timestamp()) {
			log_debug("entry expired (key=%s, expire=%ld, timestamp=%ld)",
				e.key.c_str(), e.expire, stats_object->get_timestamp());
			r = result_not_found;
			expired = true;
			throw 0;
		}

		// Copy data
		if (e.size > 0) {
			e.data = shared_byte(new uint8_t[e.size]);
			memcpy(e.data.get(), value_ptr + entry::header_size, e.size);
		}

		r = result_none;

	} catch (int error) {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		// Lazy expiry (mirrors storage_tch): physically remove the expired entry
		// so its space is reclaimed and — on the partition master — the delete
		// flows through the RocksDB WAL to replicas (a compaction filter would
		// bypass the WAL and diverge the followers). version_equal so a delete is
		// skipped if the key was re-set between the read and here. e already holds
		// the current header (version/expire) from _unserialize_header above.
		if (expired && !this->_lazy_expiry_delete) {
			// Not the partition master: the value is hidden (not_found
			// above) but stays on disk; the master's delete arrives through
			// the replication stream.
			this->_expire_filtered.incr();
		} else if (expired) {
			result r_remove;
			// behavior_skip_timestamp so remove() reports result_deleted rather
			// than result_not_found for the (known-expired) entry it deletes.
			if (this->remove(e, r_remove,
						(b & behavior_skip_lock) | behavior_skip_timestamp | behavior_version_equal) == 0
					&& r_remove == result_deleted) {
				this->_expire_reaped.incr();
			}
		}
		return error;
	}

	if ((b & behavior_skip_lock) == 0) {
		pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}

	return 0;
}

int storage_rocksdb::remove(entry& e, result& r, int b) {
	log_debug("remove (key=%s, behavior=%x)", e.key.c_str(), b);

	if (is_reserved_key(e.key)) {
		log_warning("refusing remove on reserved key (key=%s)", e.key.c_str());
		r = result_not_found;
		return 0;
	}

	int mutex_index = 0;
	if ((b & behavior_skip_lock) == 0) {
		mutex_index = e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size;
	}

	try {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_rdlock(&this->_mutex_wholelock);
			pthread_rwlock_wrlock(&this->_mutex_slot[mutex_index]);
		}

		if (this->_db == NULL) {
			// Handle closed by a failed reopen (ENOSPC path) — hard error,
			// never dereference NULL.
			throw -1;
		}
		if (this->_note_user_write() < 0) {
			throw -1;
		}

		entry e_current;
		int e_current_exists = this->_get_header(e.key, e_current);
		if ((b & behavior_skip_version) == 0 && e.version != 0) {
			if (((b & behavior_version_equal) == 0 && e.version < e_current.version) || ((b & behavior_version_equal) != 0 && e.version != e_current.version)) {
				log_info("specified version is older than (or equal to) current version -> skip removing (current=%u, specified=%u)", e_current.version, e.version);
				r = result_not_found;
				throw 0;
			}
		}

		if (e_current_exists < 0) {
			log_debug("data not found in database -> skip removing and updating header cache if we need", 0);
			if (e.version != 0) {
				this->_set_header_cache(e.key, e);
			}
			r = result_not_found;
			throw 0;
		}

		bool expired = false;
		if ((b & behavior_skip_timestamp) == 0 && e_current.expire > 0 && e_current.expire <= stats_object->get_timestamp()) {
			log_info("data expired [expire=%d] -> result is NOT_FOUND but continue processing", e_current.expire);
			expired = true;
		}

		// durable count: the Delete of a present key carries -1 in the SAME batch
		// (Merge first: the label below is the Delete's own sequence, see set())
		rocksdb::Status status;
		if (this->durable_count_on()) {
			rocksdb::WriteBatch wb;
			if (!this->_dc_merge(wb, -1, e.key)) {
				status = rocksdb::Status::Corruption("durable count: the delta could not be staged");
			} else {
				wb.Delete(e.key);
				status = this->_db->Write(this->_write_options, &wb);
			}
		} else {
			status = this->_db->Delete(this->_write_options, e.key);
		}
		(void)this->_note_write_status(status, "remove");
		if (status.ok()) {
			r = expired ? result_not_found : result_deleted;
			// ORDER LABEL: same rule as set() — inside the slot lock.
			e.seq_label = this->_db->GetLatestSequenceNumber();
			// O(1) curr_items bookkeeping: the not-found path threw before this
			// point, so a physically present key was just deleted.
			this->_curr_items.decr();
			log_debug("removed data (key=%s)", e.key.c_str());
		} else {
			log_err("RocksDB::Delete() failed: %s", status.ToString().c_str());
			this->_listener->on_storage_error();
			throw -1;
		}

		if (e.version == 0) {
			e.version = e_current.version;
		}
		this->_set_header_cache(e.key, e);

	} catch (int e) {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return e;
	}

	if ((b & behavior_skip_lock) == 0) {
		pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}

	return 0;
}

int storage_rocksdb::incr(entry& e, uint64_t value, result& r, bool increment, int b) {
	log_debug("incr (key=%s, value=%llu, increment=%d, behavior=%x)", e.key.c_str(), value, increment, b);

	if (is_reserved_key(e.key)) {
		log_warning("refusing incr on reserved key (key=%s)", e.key.c_str());
		r = result_not_found;
		return 0;
	}

	int mutex_index = 0;
	if ((b & behavior_skip_lock) == 0) {
		mutex_index = e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size;
	}

	try {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_rdlock(&this->_mutex_wholelock);
			pthread_rwlock_wrlock(&this->_mutex_slot[mutex_index]);
		}

		if (this->_db == NULL) {
			// Handle closed by a failed reopen (ENOSPC path) — hard error,
			// never dereference NULL.
			throw -1;
		}
		if (this->_note_user_write() < 0) {
			throw -1;
		}

		// Get current entry
		entry e_current;
		e_current.key = e.key;
		int result_code = this->get(e_current, r, behavior_skip_lock | (b & behavior_skip_timestamp));

		if (result_code < 0 || r == result_not_found) {
			log_debug("key not found for incr/decr (key=%s)", e.key.c_str());
			r = result_not_found;
			throw 0;
		}

		// Parse current value as uint64 (matching storage_tcb behavior)
		// Truncate at first non-digit character
		uint64_t current_value = 0;
		if (e_current.size > 0 && e_current.data.get() != NULL) {
			uint8_t* q = e_current.data.get();
			size_t valid_len = 0;
			while (valid_len < e_current.size && *q) {
				if (isdigit(*q) == false) {
					break;
				}
				q++;
				valid_len++;
			}

			if (valid_len > 0) {
				string current_str(reinterpret_cast<char*>(e_current.data.get()), valid_len);
				try {
					current_value = boost::lexical_cast<uint64_t>(current_str);
				} catch (boost::bad_lexical_cast& e) {
					current_value = 0;
				}
			}
		}

		// Perform increment/decrement
		uint64_t new_value;
		if (increment) {
			new_value = current_value + value;
		} else {
			if (current_value < value) {
				new_value = 0;
			} else {
				new_value = current_value - value;
			}
		}

		// Convert back to string
		string new_value_str = boost::lexical_cast<string>(new_value);
		e.size = new_value_str.size();
		e.data = shared_byte(new uint8_t[e.size]);
		memcpy(e.data.get(), new_value_str.data(), e.size);
		e.flag = e_current.flag;
		e.expire = e_current.expire;
		e.version = e_current.version + 1;

		// Store updated value
		result set_result;
		int set_code = this->set(e, set_result, behavior_skip_lock);

		if (set_code < 0 || set_result != result_stored) {
			log_err("failed to store incr/decr result (key=%s)", e.key.c_str());
			r = result_not_stored;
			throw 0;
		}

r = result_stored;
		// ORDER LABEL: the nested set() captured it inside the slot lock we
		// are already holding (behavior_skip_lock), so it is this change's
		// label; incr/decr are forwarded as the RESULTING VALUE (design
		// §3.2), never re-computed on a replica.

	} catch (int e) {
		if ((b & behavior_skip_lock) == 0) {
			pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return e;
	}

	if ((b & behavior_skip_lock) == 0) {
		pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}

	return 0;
}

int storage_rocksdb::truncate(int b) {
	log_notice("truncating storage (this may take a while)", 0);
	// BULK OPERATION (design §3.9(B)): truncate / flush_all replace the
	// history rather than edit keys inside it, so no per-key order label is
	// meaningful and ordering a mass delete against in-flight forwarded
	// changes by label would be guesswork. Advance the SOURCE EPOCH instead:
	// followers refuse the old stream and rebuild. Done at the END of a
	// successful truncate (see below) so a failed truncate does not cost
	// every replica a rebuild.

	// Exclude every concurrent get/set/remove/incr (they hold the
	// wholelock in read mode plus a slot lock) while we scan-delete and
	// clear the header cache. Same locking convention as
	// storage_tcb::truncate().
	if ((b & behavior_skip_lock) == 0) {
		this->_wholelock_wrlock_copy_change();
		this->_mutex_slot_wrlock_all();
	}

	if (this->_db == NULL) {
		log_err("truncate: DB handle is closed (failed reopen) — refusing", 0);
		if ((b & behavior_skip_lock) == 0) {
			this->_mutex_slot_unlock_all();
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return -1;
	}

	if (this->_note_user_write() < 0) {
		log_err("truncate refused: the first-write marker could not be recorded", 0);
		if ((b & behavior_skip_lock) == 0) {
			this->_mutex_slot_unlock_all();
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return -1;
	}
	// Copy retention (design §2): the copy identity moves to its next
	// generation BEFORE anything is deleted, so a crash part-way never leaves
	// the old generation naming changed content (an approval for the old
	// generation must not apply to it). If it cannot be recorded, no truncate.
	const string bulk_pred_copy = this->get_copy_id();
	// the bulk is recorded as PENDING before the copy id moves: a crash at any
	// later point is recoverable (finalised at open once the epoch advanced)
	// or stays visibly unproven (no receipt: the operator holds)
	if (this->_persist_generation(kBulkPendingKey, bulk_pred_copy + " " + this->get_source_epoch()) < 0) {
		log_err("truncate refused: the bulk could not be recorded as pending", 0);
		if ((b & behavior_skip_lock) == 0) {
			this->_mutex_slot_unlock_all();
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return -1;
	}
	if (this->bump_copy_generation("truncate (before deleting)") < 0) {
		log_err("truncate refused: the copy identity could not move to its next generation", 0);
		if ((b & behavior_skip_lock) == 0) {
			this->_mutex_slot_unlock_all();
			pthread_rwlock_unlock(&this->_mutex_wholelock);
		}
		return -1;
	}
	// TEST SEAM (unit tests only): stop right after the identity moved and
	// before anything is deleted — the state a crash at that point leaves
	{
		const char* seam = getenv("FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY");
		if (seam != NULL && seam[0] != '\0' && strcmp(seam, "0") != 0) {
			log_warning("truncate stopped after the identity moved (FLARE_TEST_TRUNCATE_STOP_AFTER_IDENTITY test seam)", 0);
			if ((b & behavior_skip_lock) == 0) {
				this->_mutex_slot_unlock_all();
				pthread_rwlock_unlock(&this->_mutex_wholelock);
			}
			return -1;
		}
	}

	int r = 0;

	// Full table scan delete (RocksDB doesn't have fast truncate).
	// Reserved replication metadata keys are preserved: truncating them
	// would silently break WAL sync lineage tracking on the next sync.
	// If an operator truly wants to start over they can remove the DB
	// directory.
	rocksdb::Iterator* it = this->_db->NewIterator(this->_read_options);

	// durable count: the deletes go in chunks, each with ONE Merge(-chunk) in the
	// same batch, so a crash between chunks leaves an exact counter (every chunk is
	// atomic and truncate holds every lock). Without the counter it is the plain
	// per-key Delete it always was.
	const bool counted = this->durable_count_on();
	this->_truncate_chunks_done = 0;
	rocksdb::WriteBatch chunk;
	int64_t chunk_keys = 0;
	for (it->SeekToFirst(); it->Valid(); it->Next()) {
		string k = it->key().ToString();
		if (is_reserved_key(k)) {
			continue;
		}
		if (!counted) {
			rocksdb::Status status = this->_db->Delete(this->_write_options, k);
			if (!this->_note_write_status(status, "truncate")) {
				log_err("RocksDB::Delete() failed during truncate: %s", status.ToString().c_str());
				r = -1;
				break;
			}
			continue;
		}
		chunk.Delete(k);
		chunk_keys++;
		if (chunk_keys >= kTruncateChunkKeys) {
			if (!this->_truncate_flush_chunk(chunk, chunk_keys)) {
				r = -1;
				break;
			}
		}
	}
	if (r == 0 && counted && chunk_keys > 0 && !this->_truncate_flush_chunk(chunk, chunk_keys)) {
		r = -1;
	}

	delete it;

	if (r == 0) {
		// Reset the replicated-LSN marker: after a truncate the slave is
		// logically empty from the application's perspective and the next
		// sync should start from scratch. The master-id lineage token is
		// preserved so that incremental sync with the current master can
		// continue if appropriate.
		rocksdb::WriteOptions wo;
		wo.sync = this->_sync_writes;
		wo.disableWAL = false;
		this->_db->Delete(wo, kReplLastLsnKey);
	}

	this->_clear_header_cache();

	// O(1) curr_items bookkeeping: all non-reserved keys are gone. Reset under
	// the wholelock (writes are excluded here, so a plain read-then-sub is
	// exact). On a partial failure (r != 0) leave the counter alone — it may
	// drift, but the storage error listener escalates anyway.
	if (r == 0) {
		this->_curr_items.sub(this->_curr_items.fetch());
	} else {
		this->_count_exact = false;
	}

	// Advance the epoch BEFORE releasing the whole-lock, so no reader can
	// observe the truncated history still carrying the old epoch. Lock order
	// is whole-lock -> generations, the same as hard_reset().
	if (r == 0) {
		// the receipt only once the new epoch is recorded: a crash before it
		// leaves the new copy id WITHOUT a receipt (the operator holds)
		if (this->advance_source_epoch("bulk") < 0) {
			r = -1;			// fail closed: the bulk is NOT complete (no receipt)
		} else if (this->_finalize_bulk_receipt(bulk_pred_copy, this->get_copy_id(), this->get_source_epoch()) < 0) {
			r = -1;			// the epoch advanced; the receipt is finalised at the next open
		}
	}

	if ((b & behavior_skip_lock) == 0) {
		this->_mutex_slot_unlock_all();
		pthread_rwlock_unlock(&this->_mutex_wholelock);
	}

	if (r == 0) {
		log_notice("storage truncated (master_id preserved=%s, repl_last_lsn reset to 0)",
			this->get_master_id().c_str());
	}
	return r;
}

int storage_rocksdb::iter_begin() {
	log_debug("iter_begin()", 0);

	pthread_rwlock_rdlock(&this->_mutex_wholelock);

	if (this->_iter_snapshot) {
		log_warning("iteration already in progress", 0);
		// Release the wholelock acquired above: leaking a rdlock here
		// would permanently block any later wrlock (e.g. truncate()).
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return -1;
	}

	if (this->_db == NULL) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return -1;
	}

	// Create snapshot for consistent iteration
	this->_iter_snapshot = this->_db->GetSnapshot();

	// Localized read options for the iterator only — do not pollute
	// this->_read_options, which is used by Get() in set()/remove()/etc.
	rocksdb::ReadOptions iter_options = this->_read_options;
	iter_options.snapshot = this->_iter_snapshot;

	this->_iter = this->_db->NewIterator(iter_options);
	this->_iter->SeekToFirst();
	this->_iter_first = true;

	return 0;
}

storage::iteration storage_rocksdb::iter_next(string& key) {
	if (!this->_iter_snapshot || !this->_iter) {
		log_warning("iteration not initialized", 0);
		return iteration_error;
	}

	// Advance past any reserved replication metadata keys so iteration
	// (dump, reconstruction, orphan scan, etc.) never exposes them.
	for (;;) {
		if (this->_iter_first) {
			this->_iter_first = false;
		} else {
			this->_iter->Next();
		}

		if (!this->_iter->Valid()) {
			return iteration_end;
		}

		string candidate = this->_iter->key().ToString();
		if (is_reserved_key(candidate)) {
			continue;
		}
		key = candidate;
		return iteration_continue;
	}
}

namespace {
	// Defined later in this file, next to the named-backup code that also
	// uses it (anonymous namespaces in one TU merge, so this forward
	// declaration binds to that definition).
	int remove_tree(const string& path);

	// Recursive byte size of a directory tree (regular files; hardlinks are
	// counted once per name, an over-estimate, which is the safe side).
	uint64_t tree_bytes(const string& path) {
		DIR* d = opendir(path.c_str());
		if (d == NULL) {
			return 0;
		}
		uint64_t total = 0;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			string n = ent->d_name;
			if (n == "." || n == "..") {
				continue;
			}
			string child = path + "/" + n;
			struct stat st;
			if (lstat(child.c_str(), &st) != 0) {
				continue;
			}
			if (S_ISDIR(st.st_mode)) {
				total += tree_bytes(child);
			} else if (S_ISREG(st.st_mode)) {
				total += static_cast<uint64_t>(st.st_size);
			}
		}
		closedir(d);
		return total;
	}

	// Bytes a removal of the tree really releases: allocated blocks of
	// regular files that have no other link (a lower bound; apparent size
	// over-counts sparse/preallocated files, and a linked file frees nothing).
	uint64_t tree_reclaimable_bytes(const string& path) {
		DIR* d = opendir(path.c_str());
		if (d == NULL) {
			return 0;
		}
		uint64_t total = 0;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			string n = ent->d_name;
			if (n == "." || n == "..") {
				continue;
			}
			string child = path + "/" + n;
			struct stat st;
			if (lstat(child.c_str(), &st) != 0) {
				continue;
			}
			if (S_ISDIR(st.st_mode)) {
				total += tree_reclaimable_bytes(child);
			} else if (S_ISREG(st.st_mode) && st.st_nlink == 1) {
				const uint64_t alloc = static_cast<uint64_t>(st.st_blocks) * 512ULL;
				const uint64_t logical = static_cast<uint64_t>(st.st_size);
				total += alloc < logical ? alloc : logical;
			}
		}
		closedir(d);
		return total;
	}

	// First number in a one-line file, or -1 ("max" or unreadable).
	int64_t read_cgroup_number(const char* path) {
		FILE* fp = fopen(path, "r");
		if (fp == NULL) {
			return -1;
		}
		char buf[64] = {0};
		const char* got = fgets(buf, sizeof(buf), fp);
		fclose(fp);
		if (got == NULL || strncmp(buf, "max", 3) == 0) {
			return -1;
		}
		char* end = NULL;
		unsigned long long v = strtoull(buf, &end, 10);
		if (end == buf) {
			return -1;
		}
		return static_cast<int64_t>(v);
	}
}

uint64_t storage_rocksdb::bytes_with_prefix(const string& prefix) {
	uint64_t total = 0;
	DIR* d = opendir(this->_data_dir.c_str());
	if (d == NULL) {
		return 0;
	}
	struct dirent* e;
	vector<string> names;
	while ((e = readdir(d)) != NULL) {
		const string n = e->d_name;
		if (n.size() > prefix.size() && n.compare(0, prefix.size(), prefix) == 0) {
			names.push_back(n);
		}
	}
	closedir(d);
	for (size_t i = 0; i < names.size(); i++) {
		total += tree_bytes(this->_data_dir + "/" + names[i]);
	}
	return total;
}

void storage_rocksdb::peaks_begin(bool serve) {
	const uint64_t now = tree_bytes(this->_data_dir);
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	peak_set& p = serve ? this->_peaks_serve : this->_peaks_rebuild;
	p = peak_set();
	p.start_data_dir_bytes = now;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	this->peaks_sample(serve, true);
}

void storage_rocksdb::peaks_sample(bool serve, bool force) {
	struct timeval tv;
	gettimeofday(&tv, NULL);
	const uint64_t now_ms = static_cast<uint64_t>(tv.tv_sec) * 1000 + tv.tv_usec / 1000;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	peak_set& p0 = serve ? this->_peaks_serve : this->_peaks_rebuild;
	const bool skip = !force && p0.last_sample_ms != 0 && now_ms < p0.last_sample_ms + 1000;
	if (!skip) p0.last_sample_ms = now_ms;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (skip) {
		return;
	}
	const uint64_t dir = tree_bytes(this->_data_dir);
	int64_t mem = read_cgroup_number("/sys/fs/cgroup/memory.current");
	if (mem < 0) {
		mem = read_cgroup_number("/sys/fs/cgroup/memory/memory.usage_in_bytes");
	}
	const int64_t avail = this->rebuild_space_available();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	peak_set& p = serve ? this->_peaks_serve : this->_peaks_rebuild;
	if (dir > p.data_dir_bytes) p.data_dir_bytes = dir;
	if (mem > p.memory_bytes) p.memory_bytes = mem;
	if (avail >= 0 && (p.min_available < 0 || avail < p.min_available)) p.min_available = avail;
	p.samples++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::peaks_get(bool serve, uint64_t& data_dir_max, int64_t& memory_max, int64_t& min_available,
		uint64_t& data_dir_start, uint64_t& samples) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const peak_set& p = serve ? this->_peaks_serve : this->_peaks_rebuild;
	data_dir_max = p.data_dir_bytes;
	memory_max = p.memory_bytes;
	min_available = p.min_available;
	data_dir_start = p.start_data_dir_bytes;
	samples = p.samples;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

uint64_t storage_rocksdb::local_copy_bytes() {
	return tree_bytes(this->_data_path);
}

uint64_t storage_rocksdb::reclaimable_copy_bytes() {
	return tree_reclaimable_bytes(this->_data_path);
}

int64_t storage_rocksdb::rebuild_space_available() {
	struct statvfs vfs;
	if (statvfs(this->_data_dir.c_str(), &vfs) != 0) {
		return -1;
	}
	int64_t avail = static_cast<int64_t>(static_cast<uint64_t>(vfs.f_bavail) * vfs.f_frsize);
	// tmpfs (TMPFS_MAGIC): the staged files are RAM charged to this
	// container's memory cgroup, so the binding limit is usually the cgroup,
	// not the tmpfs size (a pod whose tmpfs sizeLimit equals its memory limit
	// is OOM-killed long before the tmpfs is full).
	struct statfs fs;
	if (statfs(this->_data_dir.c_str(), &fs) == 0 && static_cast<unsigned long>(fs.f_type) == 0x01021994UL) {
		int64_t limit = read_cgroup_number("/sys/fs/cgroup/memory.max");
		int64_t used = read_cgroup_number("/sys/fs/cgroup/memory.current");
		if (limit < 0 || used < 0) {
			limit = read_cgroup_number("/sys/fs/cgroup/memory/memory.limit_in_bytes");
			used = read_cgroup_number("/sys/fs/cgroup/memory/memory.usage_in_bytes");
		}
		// cgroup v1 reports "no limit" as a huge number: treat as unlimited.
		if (limit > 0 && used >= 0 && limit < (static_cast<int64_t>(1) << 60)) {
			// no fixed margin: flared's own growth during the copy is part of
			// the configured reserve (rocksdb-rebuild-reserve-bytes, design §9)
			int64_t headroom = limit - used;
			if (headroom < 0) {
				headroom = 0;
			}
			if (headroom < avail) {
				avail = headroom;
			}
		}
	}
	return avail;
}

string storage_rocksdb::_restore_pending_path() const {
	return this->_data_dir + "/.flare_restore_pending";
}

/**
 *	A restore that did not finish must never be exposed (design §3.9(D)).
 *	Called from open() BEFORE the DB is opened: if the sentinel is present, the
 *	previous snapshot restore was interrupted and the directory holds the
 *	source's data with our replication metadata unset. Wipe it and come up
 *	empty; reconstruction reseeds. Returns true when it wiped.
 */
/**
 *	In-place restore (docs/plan-inplace-restore-retention.md, RUNBOOK
 *	#restore-in-place): the restore hook copied the backup NEXT TO the live
 *	copy as staging-<attempt> (with the RESTORED marker and a fresh COPY_ID)
 *	and named it in RESTORE.switch. Here, after an interrupted switch was
 *	resolved and before staging copies are cleaned up, the EXISTING copy
 *	switch puts it in place: intent -> live renamed retained-<attempt> ->
 *	staging renamed live. No retained record is written, so the replaced copy
 *	is NEVER deleted automatically (only through a FlareCopyDiscardApproval).
 *	Nothing is removed on any path; an inconsistent state refuses to open.
 */
int storage_rocksdb::_apply_restore_switch() {
	const string marker = this->_data_dir + "/RESTORE.switch";
	string text;
	if (copy_fs::read_small_file_status(marker, text, NULL) != copy_fs::file_present) {
		return 0;
	}
	string attempt = text;
	while (!attempt.empty() && (attempt[attempt.size() - 1] == '\n' || attempt[attempt.size() - 1] == '\r' || attempt[attempt.size() - 1] == ' ')) {
		attempt.erase(attempt.size() - 1);
	}
	bool name_ok = attempt.compare(0, 8, "restore-") == 0 && attempt.size() > 8;
	for (size_t i = 0; i < attempt.size() && name_ok; i++) {
		const char c = attempt[i];
		name_ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-';
	}
	if (!name_ok) {
		log_err("CRITICAL: in-place restore: RESTORE.switch names [%s], not a restore attempt — nothing is switched or removed", attempt.c_str());
		return -1;
	}
	const string staging = this->_data_dir + "/staging-" + attempt;
	const string retained = this->_data_dir + "/retained-" + attempt;
	const string live = this->_data_dir + "/flare.rocksdb";
	if (!copy_fs::dir_exists(staging)) {
		if (copy_fs::dir_exists(retained)) {
			// the switch completed before a crash removed the marker
			unlink(marker.c_str());
			copy_fs::fsync_dir(this->_data_dir);
			log_notice("in-place restore %s: already switched (the replaced copy is retained as %s); marker removed", attempt.c_str(), retained.c_str());
			return 0;
		}
		log_err("CRITICAL: in-place restore %s: the prepared copy %s does not exist — the live copy is kept as it is; the marker is renamed RESTORE.switch.failed", attempt.c_str(), staging.c_str());
		rename(marker.c_str(), (marker + ".failed").c_str());
		copy_fs::fsync_dir(this->_data_dir);
		return 0;
	}
	const string new_id = copy_fs::read_copy_id(staging);
	if (new_id.empty() || new_id == "?") {
		log_err("CRITICAL: in-place restore %s: the prepared copy has no readable COPY_ID — nothing is switched or removed", attempt.c_str());
		return -1;
	}
	if (!copy_fs::dir_exists(live)) {
		// no live copy: nothing to retain
		if (copy_fs::rename_durable(this->_data_dir, staging, live) < 0) {
			log_err("CRITICAL: in-place restore %s: the prepared copy could not be put in place", attempt.c_str());
			return -1;
		}
		unlink(marker.c_str());
		copy_fs::fsync_dir(this->_data_dir);
		log_notice("in-place restore %s: there was no live copy; the restored copy is in place", attempt.c_str());
		return 0;
	}
	const string old_id = copy_fs::read_copy_id(live);
	if (old_id.empty() || old_id == "?" || old_id == new_id) {
		log_err("CRITICAL: in-place restore %s: the live copy's identity [%s] cannot be told from the prepared one [%s] — nothing is switched or removed (the live copy is kept)",
			attempt.c_str(), old_id.c_str(), new_id.c_str());
		return -1;
	}
	switch_intent in;
	in.attempt = attempt;
	in.old_id = old_id;
	in.new_id = new_id;
	if (copy_fs::switch_dirs(this->_data_dir, "flare.rocksdb", in) < 0) {
		// the intent (if written) is resolved by recover() at the next open
		log_err("CRITICAL: in-place restore %s: the switch failed part-way; the next open resolves it from what exists on disk", attempt.c_str());
		return -1;
	}
	if (copy_fs::remove_intent(this->_data_dir) < 0) {
		log_err("CRITICAL: in-place restore %s: switched, but the intent could not be removed; the next open resolves it", attempt.c_str());
		return -1;
	}
	unlink(marker.c_str());
	copy_fs::fsync_dir(this->_data_dir);
	log_notice("in-place restore %s: the restored copy %s is live; the replaced copy %s is RETAINED as %s — never deleted automatically (FlareCopyDiscardApproval to discard it)",
		attempt.c_str(), new_id.c_str(), old_id.c_str(), retained.c_str());
	return 0;
}

/**
 *	A seeding push's restore sentinel: "<copy id>\n" then the replaced copy's
 *	receipt chain, one "<pred> <succ> <epoch>" line each. false for anything
 *	else (the caller fails closed).
 */
bool storage_rocksdb::_parse_restore_sentinel(const string& content, string& pred, string& pred_chain) {
	const size_t nl = content.find('\n');
	pred = content.substr(0, nl);
	pred_chain = nl == string::npos ? string() : content.substr(nl + 1);
	if (pred.empty() || pred.find_first_of(" \t\r") != string::npos) {
		return false;
	}
	istringstream in(pred_chain);
	string l;
	while (getline(in, l)) {
		if (l.empty()) {
			continue;
		}
		istringstream f(l);
		string a, b, c, extra;
		if (!(f >> a >> b >> c) || (f >> extra)) {
			return false;
		}
	}
	return true;
}

int storage_rocksdb::_discard_incomplete_restore(string& pred, string& pred_chain) {
	const string pending = this->_restore_pending_path();
	struct stat sb;
	if (stat(pending.c_str(), &sb) != 0) {
		return 0;
	}
	// The sentinel of a seeding push names the copy it replaced (first line)
	// and the receipt chain that copy carried (the rest). Only a sentinel that
	// is read and really empty (old format / non-seed) carries nothing: one
	// that cannot be read, or whose content is not that shape, is NOT taken
	// for an empty one — discarding by it would drop the chain for good.
	// FAIL CLOSED: refuse to open, keep the DB and the sentinel (the next
	// start reads it again; a person can inspect it).
	pred.clear();
	pred_chain.clear();
	{
		string content;
		string rerr;
		if (copy_fs::read_small_file_status(pending, content, &rerr) != copy_fs::file_present) {
			log_err("CRITICAL: the restore sentinel [%s] exists but cannot be read (%s) -> refusing to open (the DB and the sentinel are kept)",
				pending.c_str(), rerr.c_str());
			return -1;
		}
		if (!content.empty() && !_parse_restore_sentinel(content, pred, pred_chain)) {
			log_err("CRITICAL: the restore sentinel [%s] is not a copy id followed by receipt-chain lines -> refusing to open (the DB and the sentinel are kept)",
				pending.c_str());
			pred.clear();
			pred_chain.clear();
			return -1;
		}
	}
	log_err("an interrupted snapshot restore was found (sentinel=%s): the DB holds the source's data with our replication metadata unset -> discarding it and starting empty; reconstruction will reseed",
		pending.c_str());
	if (remove_tree(this->_data_path) != 0) {
		// FAIL CLOSED: opening the directory now would expose the source's
		// data under this node's identity with no cursor and no generations.
		// Refuse to open at all; the node stays down and is rebuilt.
		log_err("failed to remove the half-restored DB dir [%s] -> refusing to open it", this->_data_path.c_str());
		return -1;
	}
	if (!pred.empty()) {
		// the sentinel stays until the chain is on the empty copy (a crash in
		// between discards the empty copy again and retries from the sentinel)
		return 0;
	}
	if (unlink(pending.c_str()) != 0 && errno != ENOENT) {
		// The data is gone, so opening is safe, but leaving the sentinel
		// would discard the NEXT (good) restore as well.
		log_err("the half-restored DB was removed but its sentinel [%s] could not be: %s -> refusing to open (the next restore would be discarded too)",
			pending.c_str(), util::strerror(errno));
		return -1;
	}
	return 0;
}

void storage_rocksdb::_record_discarded_restore_chain(const string& pred, const string& pred_chain) {
	// Same shape as abandon_snapshot_tail: the replaced copy's chain, ending
	// with "replaced -> empty copy", so a later push that completes is still
	// reachable from the copy the operator recorded.
	const string pending = this->_restore_pending_path();
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const string chain = _append_bulk_chain(pred_chain, pred + " " + this->get_copy_id() + " " + this->get_source_epoch());
	const int r = this->_persist_generation(kBulkChainKey, chain);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	if (r < 0) {
		log_err("CRITICAL: the receipt chain of the copy discarded at start could not be recorded: a later push is not adopted by the operator until the partition is recovered by hand", 0);
	}
	// either way the sentinel goes now: left in place it would discard the
	// next good copy (and the writes made meanwhile)
	if (unlink(pending.c_str()) != 0 && errno != ENOENT) {
		log_err("the discarded restore's sentinel [%s] could not be removed: %s", pending.c_str(), util::strerror(errno));
	}
	copy_fs::fsync_dir(this->_data_dir);
}

static uint64_t serve_mono_ms() {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return static_cast<uint64_t>(t.tv_sec) * 1000 + static_cast<uint64_t>(t.tv_nsec) / 1000000;
}

int storage_rocksdb::create_snapshot_checkpoint(string& out_path, uint64_t& out_seq, int cls, bool whole_pin) {
	if (this->_db == NULL) {
		log_err("create_snapshot_checkpoint called before DB open", 0);
		return -1;
	}
	if (cls != serve_in_cluster && cls != serve_external) {
		cls = serve_in_cluster;
	}

	// Sibling of the DB dir, never under backups/ (the pruner cannot race
	// it); CreateCheckpoint creates the dir itself (it must not exist).
	const string path = this->_data_dir + "/snapshot.serve." + new_attempt_id();

	// COPY RETENTION (design §5), by class (docs/design-concurrent-seed.md §4.2): each serve in its own
	// directory snapshot.serve.<request> — never a shared fixed path another transfer could recreate under a
	// running one. A serve that keeps the whole-serve pin (whole_pin: an old receiver, the push, attach-pin off)
	// is alone on the node: it needs every slot free and takes them all (fail safe: its reasoning is the old
	// one-slot one). An attach-pin serve needs a free slot of its own class and no whole-pin serve running.
	// -2 = busy (the caller answers "busy" and the requester waits). The slot is released by
	// remove_snapshot_checkpoint(), which every caller runs on every exit.
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	bool busy = false;
	{
		// every serve takes a slot of its class; a whole-pin serve (an in-cluster rebuild: the receiver does not offer
		// the seed token) only excludes another whole-pin serve. The pin is a counted DisableFileDeletions, and an
		// attach serve of the other class reads its own checkpoint, so the two do not interfere (CI 51758305569 C3:
		// the in-cluster rebuild waited 10 min behind an external seed, "alone on the node")
		int in_class = 0;
		for (std::map<string, serve_entry>::const_iterator i = this->_serves.begin(); i != this->_serves.end(); ++i) {
			if (whole_pin && i->second.whole) {
				busy = true;
			}
			if (i->second.cls == cls) {
				in_class++;
			}
		}
		if (in_class >= this->_serve_slots_cap[cls]) {
			busy = true;
		}
	}
	if (busy) {
		this->_serve_slot_busy[cls]++;
		pthread_mutex_unlock(&this->_mutex_rebuild_status);
		log_notice("snapshot serve refused: another snapshot is being served from this node (busy, class=%s)",
			cls == serve_external ? "external" : "in_cluster");
		return -2;
	}
	serve_entry se;
	se.cls = cls;
	se.whole = whole_pin;
	this->_serves[path] = se;
	this->_snapshot_serving = true;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);

	rocksdb::Checkpoint* cp = NULL;
	rocksdb::Status s = rocksdb::Checkpoint::Create(this->_db, &cp);
	if (!s.ok() || cp == NULL) {
		log_err("Checkpoint::Create failed: %s", s.ToString().c_str());
		this->_release_snapshot_serve(path);
		return -1;
	}

	// sequence_number_ptr: the exact sequence the checkpoint captures —
	// everything after it is in this node's WAL, so the receiver can finish
	// with an incremental WAL sync from out_seq. This is what makes the
	// physical reseed equivalent to (snapshot + binlog) bootstrap.
	uint64_t seq = 0;
	s = cp->CreateCheckpoint(path, 0 /* log_size_for_flush: default */, &seq);
	delete cp;
	if (!s.ok()) {
		log_err("CreateCheckpoint(%s) failed: %s", path.c_str(), s.ToString().c_str());
		remove_tree(path);
		this->_release_snapshot_serve(path);
		return -1;
	}

	out_path = path;
	out_seq = seq;
	log_notice("snapshot checkpoint created (path=%s, seq=%llu)", path.c_str(), (unsigned long long)seq);
	return 0;
}

bool storage_rocksdb::snapshot_serve_admit_space(const string& cp_path, uint64_t cp_bytes, string& why) {
	const int64_t avail = this->rebuild_space_available();
	const int64_t reserve = this->_rebuild_reserve_bytes;
	const uint64_t floor = reserve > 0 ? static_cast<uint64_t>(reserve) : 0;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::map<string, serve_entry>::iterator me = this->_serves.find(cp_path);
	uint64_t others = 0;
	for (std::map<string, serve_entry>::const_iterator i = this->_serves.begin(); i != this->_serves.end(); ++i) {
		if (i->first != cp_path) {
			others += i->second.bytes;
		}
	}
	const uint64_t need = floor + others + cp_bytes;
	// unknown free space (statvfs failed) cannot show that the serve fits: refuse
	const bool ok = avail >= 0 && static_cast<uint64_t>(avail) >= need && need >= cp_bytes;
	if (ok && me != this->_serves.end()) {
		me->second.bytes = cp_bytes;
	}
	if (!ok) {
		this->_serve_space_busy++;
		const int cls = me != this->_serves.end() ? me->second.cls : serve_in_cluster;
		this->_serve_slot_busy[cls]++;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (!ok) {
		char b[256];
		snprintf(b, sizeof(b), "free=%lld need=%llu (floor=%llu + serving=%llu + this=%llu)", (long long)avail,
			(unsigned long long)need, (unsigned long long)floor, (unsigned long long)others, (unsigned long long)cp_bytes);
		why = b;
	}
	return ok;
}

bool storage_rocksdb::snapshot_serve_admit_estimate(int cls, string& why) {
	if (cls != serve_in_cluster && cls != serve_external) {
		cls = serve_in_cluster;
	}
	// what the checkpoint would hold: the live SST and blob files of every family, plus the memtables it flushes.
	// A property that cannot be read counts as 0: the admission after the checkpoint is the exact one.
	static const char* const props[] = {
		"rocksdb.live-sst-files-size", "rocksdb.live-blob-file-size", "rocksdb.cur-size-all-mem-tables",
	};
	uint64_t estimate = 0;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	for (size_t i = 0; this->_db != NULL && i < sizeof(props) / sizeof(props[0]); i++) {
		uint64_t v = 0;
		if (this->_db->GetAggregatedIntProperty(props[i], &v)) {
			estimate += v;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	const int64_t avail = this->rebuild_space_available();
	const int64_t reserve = this->_rebuild_reserve_bytes;
	const uint64_t floor = reserve > 0 ? static_cast<uint64_t>(reserve) : 0;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	uint64_t others = 0;
	int in_class = 0;
	bool whole = false;
	for (std::map<string, serve_entry>::const_iterator i = this->_serves.begin(); i != this->_serves.end(); ++i) {
		others += i->second.bytes;
		whole = whole || i->second.whole;
		if (i->second.cls == cls) {
			in_class++;
		}
	}
	// a request with no free slot is create_snapshot_checkpoint's "busy" (wait and offer again), not "space"
	const bool no_slot = whole || in_class >= this->_serve_slots_cap[cls];
	const uint64_t need = floor + others + estimate;
	const bool ok = no_slot || (avail >= 0 && static_cast<uint64_t>(avail) >= need && need >= estimate);
	if (!ok) {
		this->_serve_space_busy++;
		this->_serve_slot_busy[cls]++;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (!ok) {
		char b[256];
		snprintf(b, sizeof(b), "free=%lld need=%llu (floor=%llu + serving=%llu + estimate=%llu), before the checkpoint",
			(long long)avail, (unsigned long long)need, (unsigned long long)floor, (unsigned long long)others,
			(unsigned long long)estimate);
		why = b;
	}
	return ok;
}

void storage_rocksdb::set_snapshot_serve_slots(int in_cluster, int external) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_serve_slots_cap[serve_in_cluster] = in_cluster < 1 ? 1 : in_cluster;
	this->_serve_slots_cap[serve_external] = external < 1 ? 1 : external;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

int storage_rocksdb::serve_pin_take(uint64_t& started_ms) {
	if (this->disable_file_deletions() < 0) {
		return -1;
	}
	started_ms = serve_mono_ms();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_serve_pins.insert(started_ms);
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return 0;
}

void storage_rocksdb::serve_pin_drop(uint64_t started_ms) {
	this->enable_file_deletions();
	const uint64_t now = serve_mono_ms();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::multiset<uint64_t>::iterator i = this->_serve_pins.find(started_ms);
	if (i != this->_serve_pins.end()) {
		this->_serve_pins.erase(i);
	}
	this->_serve_pin_last_ms = now > started_ms ? now - started_ms : 0;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

// the pin of an attach entry is released here, under the mutex, exactly once (the flag is cleared with it)
bool storage_rocksdb::_release_seed_attach_pin_locked(seed_attach_entry& e) {
	if (!e.pinned) {
		return false;
	}
	e.pinned = false;
	const uint64_t now = serve_mono_ms();
	std::multiset<uint64_t>::iterator i = this->_serve_pins.find(e.pin_started_ms);
	if (i != this->_serve_pins.end()) {
		this->_serve_pins.erase(i);
	}
	this->_serve_pin_last_ms = now > e.pin_started_ms ? now - e.pin_started_ms : 0;
	return true;
}

int storage_rocksdb::seed_attach_open(const string& token) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	if (this->_seed_attach.find(token) != this->_seed_attach.end()) {
		pthread_mutex_unlock(&this->_mutex_rebuild_status);
		return -1;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	// the pin is the same call as the whole-serve one: non-forced, balanced by one enable
	if (this->disable_file_deletions() < 0) {
		return -2;
	}
	seed_attach_entry e;
	e.pinned = true;
	e.opened_ms = e.pin_started_ms = serve_mono_ms();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	if (this->_seed_attach.find(token) != this->_seed_attach.end()) {
		// another serve took the token between the check and here: give the pin back
		pthread_mutex_unlock(&this->_mutex_rebuild_status);
		this->enable_file_deletions();
		return -1;
	}
	this->_seed_attach[token] = e;
	this->_serve_pins.insert(e.pin_started_ms);
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return 0;
}

void storage_rocksdb::seed_attach_set_seq(const string& token, uint64_t cp_seq) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::map<string, seed_attach_entry>::iterator i = this->_seed_attach.find(token);
	if (i != this->_seed_attach.end()) {
		i->second.cp_seq = cp_seq;
		i->second.seq_known = true;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::seed_attach_known(const string& token) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool k = this->_seed_attach.find(token) != this->_seed_attach.end();
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return k;
}

bool storage_rocksdb::seed_attach_served(const string& token, uint64_t lsn, uint64_t batches, uint64_t bytes) {
	bool released = false;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::map<string, seed_attach_entry>::iterator i = this->_seed_attach.find(token);
	if (i == this->_seed_attach.end()) {
		pthread_mutex_unlock(&this->_mutex_rebuild_status);
		return false;
	}
	this->_seed_reader_slices++;
	this->_seed_reader_batches += batches;
	this->_seed_reader_bytes += bytes;
	if (i->second.seq_known && lsn == i->second.cp_seq) {
		this->_seed_reader_attached++;
		released = this->_release_seed_attach_pin_locked(i->second);
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (released) {
		this->enable_file_deletions();
	}
	return released;
}

bool storage_rocksdb::seed_attach_poll(const string& token) {
	bool released = false;
	const uint64_t now = serve_mono_ms();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::map<string, seed_attach_entry>::iterator i = this->_seed_attach.find(token);
	if (i != this->_seed_attach.end() && i->second.pinned
			&& now >= i->second.opened_ms + static_cast<uint64_t>(this->_seed_attach_timeout_ms)) {
		released = this->_release_seed_attach_pin_locked(i->second);
		this->_seed_attach_timeouts++;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (released) {
		this->enable_file_deletions();
		log_warning("seed attach timed out (%d ms): the reader did not attach; the attach pin is released, the serve goes on", this->_seed_attach_timeout_ms);
	}
	return released;
}

void storage_rocksdb::seed_attach_close(const string& token) {
	bool released = false;
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	std::map<string, seed_attach_entry>::iterator i = this->_seed_attach.find(token);
	if (i != this->_seed_attach.end()) {
		released = this->_release_seed_attach_pin_locked(i->second);
		this->_seed_attach.erase(i);
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	if (released) {
		this->enable_file_deletions();
	}
}

void storage_rocksdb::seed_attach_note_unknown() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_seed_reader_unknown++;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::get_seed_serve_stats(seed_serve_stats& o) {
	const uint64_t now = serve_mono_ms();
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	uint64_t ms = this->_serve_pin_last_ms;
	if (!this->_serve_pins.empty()) {
		const uint64_t oldest = *this->_serve_pins.begin();
		ms = now > oldest ? now - oldest : 0;
	}
	o.pin_seconds = ms / 1000;
	o.pins_held = static_cast<int>(this->_serve_pins.size());
	o.slot_busy[0] = this->_serve_slot_busy[0];
	o.slot_busy[1] = this->_serve_slot_busy[1];
	o.space_busy = this->_serve_space_busy;
	o.attach_timeouts = this->_seed_attach_timeouts;
	o.reader_slices = this->_seed_reader_slices;
	o.reader_batches = this->_seed_reader_batches;
	o.reader_bytes = this->_seed_reader_bytes;
	o.reader_attached = this->_seed_reader_attached;
	o.reader_unknown = this->_seed_reader_unknown;
	o.serving[0] = o.serving[1] = 0;
	for (std::map<string, serve_entry>::const_iterator i = this->_serves.begin(); i != this->_serves.end(); ++i) {
		o.serving[i->second.cls]++;
	}
	o.attach_open = static_cast<int>(this->_seed_attach.size());
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

int storage_rocksdb::disable_file_deletions() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db != NULL) {
		rocksdb::Status s = this->_db->DisableFileDeletions();
		if (s.ok()) {
			r = 0;
		} else {
			log_err("DisableFileDeletions failed: %s", s.ToString().c_str());
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::enable_file_deletions() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db != NULL) {
		// non-forced: balances nested disable/enable pairs (each caller
		// releases only its own pin)
		rocksdb::Status s = this->_db->EnableFileDeletions(false);
		if (s.ok()) {
			r = 0;
		} else {
			log_err("EnableFileDeletions failed: %s", s.ToString().c_str());
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

bool storage_rocksdb::file_deletions_enabled() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	string v;
	bool on = false;
	if (this->_db != NULL && this->_db->GetProperty("rocksdb.is-file-deletions-enabled", &v)) {
		on = v == "1";
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return on;
}

int storage_rocksdb::sync_wal_now() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db != NULL) {
		const rocksdb::Status s = this->_db->FlushWAL(true);
		if (s.ok()) {
			r = 0;
		} else {
			log_err("FlushWAL(sync) failed: %s", s.ToString().c_str());
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

uint64_t storage_rocksdb::wal_total_bytes() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	uint64_t total = ~static_cast<uint64_t>(0);
	if (this->_db != NULL) {
		rocksdb::VectorLogPtr files;
		const rocksdb::Status s = this->_db->GetSortedWalFiles(files);
		if (s.ok()) {
			total = 0;
			for (size_t i = 0; i < files.size(); i++) {
				total += files[i]->SizeFileBytes();
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return total;
}

// {{{ history continuation across an ordered handover (pending -> commit)
string storage_rocksdb::serialize_pending(const pending_history& p) {
	ostringstream o;
	// "v1" = the legacy (un-fenced, sealed-at-prepare) record, byte for byte;
	// "v2 <phase> <gen>" = the 100 ms window's record (open or sealed, with the
	// generation that wrote it)
	if (p.phase == "sealed" && p.gen == 0) {
		o << "v1 ";
	} else {
		o << "v2 " << p.phase << " " << p.gen << " ";
	}
	o << p.role << " " << p.hid << " " << p.partition << " " << p.successor << " "
		<< p.from_epoch << " " << p.to_epoch << " " << p.seq << " " << (p.master_id.empty() ? string("-") : p.master_id) << " "
		<< p.deadline_ms << " " << (p.incarnation.empty() ? string("-") : p.incarnation)
		<< " " << p.armed_version;
	if (p.has_continuation) {
		// F1: the old master's fence evidence (absent = the 12-item form)
		o << " " << p.old_last_lsn << " " << p.left_master_id << " " << p.left_incarnation
			<< " " << p.leader_epoch << " " << (p.caught_up_at_prepare ? 1 : 0);
	}
	return o.str();
}

bool storage_rocksdb::parse_pending(const string& text, pending_history& p) {
	istringstream in(text);
	string ver, extra;
	pending_history r;
	in >> ver;
	if (ver == "v2") {
		in >> r.phase >> r.gen;
		if (in.fail() || (r.phase != "open" && r.phase != "sealed") || r.gen == 0) {
			return false;
		}
	}
	in >> r.role >> r.hid >> r.partition >> r.successor >> r.from_epoch >> r.to_epoch
		>> r.seq >> r.master_id >> r.deadline_ms >> r.incarnation >> r.armed_version;
	if (in.fail()) {
		return false;
	}
	// the F1 tail is all or nothing
	string first;
	if (in >> first) {
		unsigned caught = 0;
		istringstream n(first);
		if (!(n >> r.old_last_lsn) || !n.eof()) {
			return false;
		}
		in >> r.left_master_id >> r.left_incarnation >> r.leader_epoch >> caught;
		if (in.fail() || (in >> extra) || caught > 1 || r.left_master_id.empty() || r.left_incarnation.empty()
				|| r.leader_epoch == 0) {
			return false;
		}
		r.has_continuation = true;
		r.caught_up_at_prepare = caught == 1;
	}
	if ((ver != "v1" && ver != "v2") || (r.role != "successor" && r.role != "replica")
			|| r.hid.empty() || r.successor.empty() || r.from_epoch.empty() || r.to_epoch.empty()
			|| r.master_id.empty() || r.deadline_ms == 0) {
		return false;
	}
	if (r.master_id == "-") {
		// only an open record has no master_id' yet
		if (r.phase != "open") {
			return false;
		}
		r.master_id.clear();
	}
	if (r.phase == "open" && (r.seq != 0 || r.armed_version != 0)) {
		return false;
	}
	if (r.has_continuation && r.role != "successor") {
		return false;
	}
	if (r.incarnation == "-") {
		r.incarnation.clear();
	}
	p = r;
	return true;
}

string storage_rocksdb::serialize_continuation(const continuation_record& r, bool with_follower) {
	ostringstream o;
	o << "v1 " << r.hid << " " << r.from_epoch << " " << r.to_epoch << " " << r.seq << " "
		<< r.left_master_id << " " << r.left_incarnation << " " << r.master_id << " " << r.incarnation << " "
		<< r.old_last_lsn << " " << (r.caught_up ? 1 : 0) << " " << r.leader_epoch << " " << r.map_version
		<< " completed";
	if (with_follower) {
		o << " follower " << r.follower_incarnation;
	}
	return o.str();
}

bool storage_rocksdb::parse_continuation(const string& text, continuation_record& out, bool with_follower) {
	istringstream in(text);
	string ver, done, extra, fw;
	continuation_record r;
	unsigned caught = 0;
	in >> ver >> r.hid >> r.from_epoch >> r.to_epoch >> r.seq >> r.left_master_id >> r.left_incarnation
		>> r.master_id >> r.incarnation >> r.old_last_lsn >> caught >> r.leader_epoch >> r.map_version >> done;
	if (in.fail() || ver != "v1" || done != "completed" || caught > 1) {
		return false;
	}
	if (with_follower) {
		in >> fw >> r.follower_incarnation;
		if (in.fail() || fw != "follower" || r.follower_incarnation.empty()) {
			return false;
		}
	}
	if (in >> extra) {
		return false;
	}
	if (r.hid.empty() || r.from_epoch.empty() || r.to_epoch.empty() || r.left_master_id.empty()
			|| r.left_incarnation.empty() || r.master_id.empty() || r.incarnation.empty()) {
		return false;
	}
	r.caught_up = caught == 1;
	out = r;
	return true;
}

// caller holds _mutex_wholelock (read or write). ABSENT only on NotFound;
// a read error or a record that does not parse is an ERROR (review of
// ef2f35a, P2: an unreadable pending record is never "already gone")
storage_rocksdb::pending_read storage_rocksdb::_read_pending_locked(pending_history& out) {
	if (this->_db == NULL) {
		return pending_error;
	}
	if (_test_pending_read_fault) {
		return pending_error;
	}
	string v;
	rocksdb::Status st = this->_db->Get(this->_read_options, kReplPendingHistoryKey, &v);
	if (st.IsNotFound()) {
		return pending_absent;
	}
	if (!st.ok()) {
		log_err("pending history could not be read: %s", st.ToString().c_str());
		return pending_error;
	}
	if (!parse_pending(v, out)) {
		log_err("pending history is unreadable [%s]", v.c_str());
		return pending_error;
	}
	return pending_present;
}

bool storage_rocksdb::_test_pending_read_fault = false;
bool storage_rocksdb::_test_enable_fault = false;
bool storage_rocksdb::_test_put_fault = false;

// RocksDB's own reading of "rocksdb.is-file-deletions-enabled" (8.3.2
// answers 1 while deletions are enabled and 0 while any disable is held,
// whatever rocksdb/db.h says): compared with the value right after open by
// the tests. false when it cannot be read.
bool storage_rocksdb::file_deletion_disables(uint64_t& n) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool ok = this->_db != NULL && this->_db->GetIntProperty("rocksdb.is-file-deletions-enabled", &n);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok;
}

bool storage_rocksdb::get_pending_history(pending_history& out) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool found = false;
	if (this->_db != NULL) {
		string v;
		rocksdb::Status st = this->_db->Get(this->_read_options, kReplPendingHistoryKey, &v);
		if (st.ok()) {
			found = parse_pending(v, out);
			if (!found) {
				log_err("pending history is unreadable [%s]: treated as none (nothing is activated from it)", v.c_str());
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return found;
}

int storage_rocksdb::history_promote_prepare(const string& hid, uint64_t partition, const string& successor,
		uint64_t deadline_ms, pending_history& out, string& result, const continuation_input* ci, bool legacy_form) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	if (ci != NULL && (ci->left_master_id.empty() || ci->left_incarnation.empty() || ci->leader_epoch == 0)) {
		result = "refused:bad_continuation_args";
		return -1;
	}
	// read, compare and persist in ONE exclusive section (review of
	// ef2f35a, P1): two first requests of one hid never mint two tuples
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (legacy_form) {
			// the operator's old-form operation decides again under the lock it changes state with
			const string refusal = this->_history_legacy_gate_locked();
			if (!refusal.empty()) {
				result = refusal;
				break;
			}
		}
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		pending_history cur;
		const pending_read pr = this->_read_pending_locked(cur);
		if (pr == pending_error) {
			result = "refused:pending_unreadable";
			break;
		}
		if (pr == pending_present) {
			// idempotent only for the same request (review of ef2f35a, P2)
			if (cur.hid == hid && cur.role == "successor" && cur.partition == partition
					&& cur.successor == successor && cur.deadline_ms == deadline_ms
					&& cur.has_continuation == (ci != NULL)
					&& (ci == NULL || (cur.old_last_lsn == ci->old_last_lsn && cur.left_master_id == ci->left_master_id
						&& cur.left_incarnation == ci->left_incarnation && cur.leader_epoch == ci->leader_epoch))) {
				out = cur;
				result = "already";
				r = 0;
			} else {
				result = cur.hid == hid ? "refused:different_tuple" : "refused:another_pending";
			}
			break;
		}
		const string epoch = this->get_source_epoch();
		if (epoch.empty() || this->generations_broken()) {
			result = "refused:generations_unavailable";
			break;
		}
		pending_history p;
		p.role = "successor";
		p.hid = hid;
		p.partition = partition;
		p.successor = successor;
		p.from_epoch = epoch;
		p.to_epoch = _mint_generation(epoch);
		// under the whole-lock: read the handle directly
		p.seq = this->_db->GetLatestSequenceNumber();
		// the cursor > own sequence branch of a promotion (cluster.cc):
		// decided and minted here, published only at the commit
		if (this->_get_repl_last_lsn_locked() > p.seq) {
			uuid_t uuid;
			char buf[37];
			uuid_generate(uuid);
			uuid_unparse_lower(uuid, buf);
			p.master_id = buf;
		} else {
			p.master_id = this->get_master_id();
		}
		p.deadline_ms = deadline_ms;
		p.incarnation = this->get_incarnation();
		if (ci != NULL) {
			// F1: the fence evidence. A mismatch here does NOT refuse the
			// prepare (an in-cluster replica's continuation must not depend on
			// what only an external follower needs): the record just says
			// caught_up = 0
			p.has_continuation = true;
			p.old_last_lsn = ci->old_last_lsn;
			p.left_master_id = ci->left_master_id;
			p.left_incarnation = ci->left_incarnation;
			p.leader_epoch = ci->leader_epoch;
			p.caught_up_at_prepare = ci->left_master_id == this->get_master_id()
				&& this->_get_repl_last_lsn_locked() == ci->old_last_lsn;
		}
		if (this->_persist_generation(kReplPendingHistoryKey, serialize_pending(p)) < 0) {
			result = "failed:persist";
			break;
		}
		log_notice("history continuation: handover %s prepared on the successor: %s -> %s at seq %llu (master_id %s)",
			hid.c_str(), p.from_epoch.c_str(), p.to_epoch.c_str(), (unsigned long long)p.seq, p.master_id.c_str());
		out = p;
		result = "prepared";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::history_replica_prepare(const pending_history& in, const string& expected_incarnation, string& result, bool legacy_form) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (legacy_form) {
			const string refusal = this->_history_legacy_gate_locked();
			if (!refusal.empty()) {
				result = refusal;
				break;
			}
		}
		if (this->_db == NULL) {
			result = "refused:not_live";
			break;
		}
		pending_history cur;
		const pending_read pr = this->_read_pending_locked(cur);
		if (pr == pending_error) {
			result = "refused:pending_unreadable";
			break;
		}
		if (pr == pending_present) {
			if (cur.hid == in.hid && cur.role == "replica" && cur.partition == in.partition && cur.successor == in.successor
					&& cur.from_epoch == in.from_epoch && cur.to_epoch == in.to_epoch && cur.seq == in.seq
					&& cur.master_id == in.master_id && cur.deadline_ms == in.deadline_ms && cur.incarnation == expected_incarnation) {
				result = "already";
				r = 0;
			} else {
				result = cur.hid == in.hid ? "refused:different_tuple" : "refused:another_pending";
			}
			break;
		}
		if (this->get_source_epoch() != in.from_epoch) {
			result = "refused:epoch";
			break;
		}
		if (expected_incarnation.empty() || this->get_incarnation() != expected_incarnation) {
			result = "refused:incarnation";
			break;
		}
		pending_history p = in;
		p.role = "replica";
		p.incarnation = expected_incarnation;
		p.armed_version = 0;
		if (this->_persist_generation(kReplPendingHistoryKey, serialize_pending(p)) < 0) {
			result = "failed:persist";
			break;
		}
		log_notice("history continuation: handover %s prepared on this replica: %s -> %s, continue from seq %llu of %s",
			p.hid.c_str(), p.from_epoch.c_str(), p.to_epoch.c_str(), (unsigned long long)p.seq, p.successor.c_str());
		result = "prepared";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::history_commit(const string& hid, string& result) {
	pending_history p;
	if (!this->get_pending_history(p)) {
		result = "refused:no_pending";
		return -1;
	}
	if (p.hid != hid) {
		result = "refused:other_handover";
		return -1;
	}
	if (p.phase != "sealed") {
		// an open record has no S and no L: it can be neither armed nor committed
		result = "refused:not_sealed";
		return -1;
	}
	bool pinned_here = false;
	if (p.role == "successor") {
		// test seam: when FLARE_TEST_HISTORY_COMMIT_DELAY_FILE names a file
		// holding a number of seconds, the successor's commit waits that long
		// (its replicas commit first). Inert when the variable is unset.
		const char* delay_file = getenv("FLARE_TEST_HISTORY_COMMIT_DELAY_FILE");
		if (delay_file != NULL && delay_file[0] != '\0') {
			FILE* df = fopen(delay_file, "r");
			if (df != NULL) {
				int secs = 0;
				if (fscanf(df, "%d", &secs) == 1 && secs > 0 && secs <= 60) {
					log_warning("history continuation: successor commit of %s delayed %d s by FLARE_TEST_HISTORY_COMMIT_DELAY_FILE (test seam)", p.hid.c_str(), secs);
					sleep(secs);
				}
				fclose(df);
			}
		}
		// the new master keeps every WAL file from S until the prepared
		// replicas are past it (WAL_PIN), written BEFORE the history is
		// committed so a crash in between still protects S+1 on
		string pr;
		if (this->wal_pin_set(p.hid, p.seq, p.deadline_ms + this->_wal_pin_max_ms, pr) < 0) {
			result = "failed:wal_pin:" + pr;
			return -1;
		}
		pinned_here = (pr == "pinned");
		// the range retained must be exactly this history's S
		const wal_pin_status w = this->get_wal_pin_status();
		if (w.state != "active" || w.hid != p.hid || w.seq != p.seq) {
			if (pinned_here) {
				string rr;
				this->wal_pin_release(p.hid, rr);
			}
			result = "refused:pin_mismatch";
			return -1;
		}
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:closed";
			break;
		}
		// the decision is taken HERE, under the same exclusive lock as a
		// discard and the deadline: what was read before may be gone
		pending_history now_p;
		if (this->_read_pending_locked(now_p) != pending_present || now_p.hid != hid || serialize_pending(now_p) != serialize_pending(p)) {
			result = "refused:pending_changed";
			break;
		}
		const uint64_t now_ms = wal_pin::now_ms();
		if (now_ms == 0 || now_ms >= p.deadline_ms) {
			result = "refused:deadline";
			break;
		}
		if (this->get_incarnation() != p.incarnation) {
			result = "refused:incarnation";
			break;
		}
		rocksdb::WriteBatch b;
		b.Put(kReplSourceEpochKey, p.to_epoch);
		b.Put(kReplSourceEpochReasonKey, "continued");
		b.Put(kReplMasterIdKey, p.master_id);
		string left_master_id;
		uint64_t continued_deadline = 0;
		if (p.role == "replica") {
			// the grace evidence is durable with the epoch change itself: a
			// restart before the successor commits must not turn the wait
			// into a rebuild. A wall-clock deadline, so a restart cannot
			// extend the window.
			pthread_rwlock_rdlock(&this->_mutex_master_id);
			left_master_id = this->_master_id;
			pthread_rwlock_unlock(&this->_mutex_master_id);
			continued_deadline = now_ms + this->_continuation_grace_ms;
			b.Put(kReplContinuedKey, "v1 " + p.from_epoch + " " + boost::lexical_cast<string>(continued_deadline)
				+ " " + (left_master_id.empty() ? string("-") : left_master_id) + " " + p.to_epoch);
			// continues the new master's WAL from S; rebuilt from its history
			b.Put(kReplLastLsnKey, boost::lexical_cast<string>(p.seq));
			b.Put(kReplRebuiltFromKey, p.master_id + " " + p.to_epoch + " " + p.to_epoch);
		} else {
			// the successor: its own history now; the cursor > own sequence
			// branch of a promotion moves the cursor with the new master_id
			const uint64_t cursor_now = this->_get_repl_last_lsn_locked();
			if (cursor_now > p.seq) {
				b.Put(kReplLastLsnKey, boost::lexical_cast<string>(p.seq));
			}
			b.Delete(kReplRebuiltFromKey);
			b.Delete(kReplRebuiltFromSuspendedKey);
			b.Delete(kReplContinuedKey);
			if (p.has_continuation) {
				// F1: the continuation record, in THIS batch (docs/design-wal-standby-chain.md §5).
				// caught_up is decided here, under the exclusive lock, from the
				// successor's own cursor: it held everything the old master
				// wrote up to its last LSN (the old master is fenced by V1)
				continuation_record cr;
				cr.hid = p.hid;
				cr.from_epoch = p.from_epoch;
				cr.to_epoch = p.to_epoch;
				cr.seq = p.seq;
				cr.left_master_id = p.left_master_id;
				cr.left_incarnation = p.left_incarnation;
				cr.master_id = p.master_id;
				cr.incarnation = p.incarnation;
				cr.old_last_lsn = p.old_last_lsn;
				cr.caught_up = p.caught_up_at_prepare && cursor_now == p.old_last_lsn
					&& this->get_master_id() == p.left_master_id;
				cr.leader_epoch = p.leader_epoch;
				cr.map_version = p.armed_version;
				b.Put(kReplContinuationKey, serialize_continuation(cr));
			}
		}
		b.Delete(kReplPendingHistoryKey);
		if (p.gen != 0) {
			b.Put(this->_cf_meta, kReplHandoverDoneKey, "v1 " + p.hid + " " + boost::lexical_cast<string>(p.gen) + " committed " + p.to_epoch);
		}
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Write(wo, &b);
		if (!st.ok()) {
			log_err("history continuation: commit of %s failed: %s (nothing changed)", hid.c_str(), st.ToString().c_str());
			result = "failed:write";
			break;
		}
		// the record is gone: the follower hold of its seal ends (a replica's
		// follower of the old history is made stale just below)
		this->_follow_paused = false;
		pthread_rwlock_wrlock(&this->_mutex_generations);
		this->_source_epoch = p.to_epoch;
		this->_source_epoch_reason = "continued";
		if (p.role == "replica") {
			this->_rebuilt_from_master_id = p.master_id;
			this->_rebuilt_from_epoch = p.to_epoch;
			// The follower of the OLD master (and one already started
			// toward the new one from the old position) belongs to the
			// history just left. This runs under the whole-lock in write
			// mode, the same lock an apply takes in read mode after the
			// generation check: a group of the old stream is either
			// applied before this commit or refused as a stale follower
			// after it, never applied on top of the continued history.
			this->_superseded_epoch = p.from_epoch;
			this->_superseded_master_id = left_master_id;
			this->_continued_deadline_ms = continued_deadline;
			this->bump_follow_generation();
		} else {
			this->_rebuilt_from_master_id.clear();
			this->_rebuilt_from_epoch.clear();
			this->_suspended_from_master_id.clear();
			this->_suspended_from_epoch.clear();
		}
		pthread_rwlock_unlock(&this->_mutex_generations);
		pthread_rwlock_wrlock(&this->_mutex_master_id);
		this->_master_id = p.master_id;
		pthread_rwlock_unlock(&this->_mutex_master_id);
		log_notice("history continuation: handover %s COMMITTED as %s: epoch %s -> %s, master_id %s%s",
			hid.c_str(), p.role.c_str(), p.from_epoch.c_str(), p.to_epoch.c_str(), p.master_id.c_str(),
			p.role == "replica" ? (", cursor " + boost::lexical_cast<string>(p.seq)).c_str() : "");
		result = "committed";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	if (r != 0 && pinned_here) {
		// not committed: the pin taken for it goes too
		string pr;
		this->wal_pin_release(hid, pr);
	}
	return r;
}

bool storage_rocksdb::history_replica_pending() {
	pending_history p;
	return this->get_pending_history(p) && p.role == "replica";
}

string storage_rocksdb::get_superseded_epoch() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	const string e = this->_superseded_epoch;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return e;
}

bool storage_rocksdb::continuation_source_behind(const string& server_epoch) {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	const bool continued = !this->_superseded_epoch.empty() && this->_continued_deadline_ms != 0;
	const uint64_t deadline = this->_continued_deadline_ms;
	const bool same_epoch = !server_epoch.empty() && server_epoch == this->_superseded_epoch;
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (!continued || (!server_epoch.empty() && !same_epoch)) {
		return false;
	}
	const uint64_t now = wal_pin::now_ms();
	return now != 0 && now < deadline;
}

bool storage_rocksdb::continuation_left_master_id(const string& server_master_id) {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	const bool match = !server_master_id.empty() && !this->_superseded_epoch.empty()
		&& !this->_superseded_master_id.empty() && server_master_id == this->_superseded_master_id;
	const uint64_t deadline = this->_continued_deadline_ms;
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (!match || deadline == 0) {
		return false;
	}
	const uint64_t now = wal_pin::now_ms();
	return now != 0 && now < deadline;
}

void storage_rocksdb::continuation_observe_source_epoch(const string& server_epoch) {
	if (server_epoch.empty()) {
		return;
	}
	// Lock order wholelock -> generations (as history_commit and the copy
	// switch). The whole-lock in read mode keeps switch_to_staging from closing
	// or replacing the DB under the delete; _db is checked under it.
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_rwlock_wrlock(&this->_mutex_generations);
	if (this->_continued_deadline_ms != 0 && server_epoch == this->_source_epoch && this->_db != NULL) {
		// the successor reports the committed epoch: the exception is over
		if (_test_hook_continuation_before_delete != NULL) {
			_test_hook_continuation_before_delete();
		}
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Delete(wo, kReplContinuedKey);
		if (st.ok()) {
			this->_continued_deadline_ms = 0;
			this->_superseded_master_id.clear();
		} else {
			log_warning("failed to clear the continuation evidence: %s", st.ToString().c_str());
		}
	}
	pthread_rwlock_unlock(&this->_mutex_generations);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
}

int storage_rocksdb::history_arm(const string& hid, uint64_t map_version, string& result, bool legacy_form) {
	if (map_version == 0) {
		result = "refused:version";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	pending_history p;
	const string legacy_refusal = legacy_form ? this->_history_legacy_gate_locked() : string();
	if (!legacy_refusal.empty()) {
		result = legacy_refusal;
	} else if (this->_read_pending_locked(p) != pending_present || p.hid != hid) {
		result = "refused:no_pending";
	} else if (p.phase != "sealed") {
		result = "refused:not_sealed";
	} else if (p.armed_version == map_version) {
		result = "already";
		r = 0;
	} else {
		// An arm for another version is REPLACED while the record is still
		// pending: the operator arms for the version it is about to publish,
		// and when that publish was skipped (the live map moved) the next
		// arm names the version actually sent. Safe: the record commits at
		// most once (a commit removes it: a later arm answers no_pending),
		// and only on the one armed version, so two maps never both commit.
		const uint64_t previous = p.armed_version;
		p.armed_version = map_version;
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Put(wo, kReplPendingHistoryKey, serialize_pending(p));
		if (st.ok()) {
			if (previous != 0) {
				log_notice("history continuation: pending handover %s re-armed for map v%llu (was v%llu, never delivered)", hid.c_str(), (unsigned long long)map_version, (unsigned long long)previous);
			} else {
				log_notice("history continuation: pending handover %s armed for map v%llu", hid.c_str(), (unsigned long long)map_version);
			}
			result = "armed";
			r = 0;
		} else {
			result = "failed:write";
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

// {{{ F1: the continuation record, the probe and an external follower's switch
// (docs/design-wal-standby-chain.md §4, §5, §7)
string storage_rocksdb::get_continuation_record() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	string v;
	if (this->_db != NULL) {
		rocksdb::Status st = this->_db->Get(this->_read_options, kReplContinuationKey, &v);
		if (!st.ok()) {
			v.clear();
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

string storage_rocksdb::get_standby_continuation() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	string v;
	if (this->_db != NULL) {
		rocksdb::Status st = this->_db->Get(this->_read_options, kStandbyContinuationKey, &v);
		if (!st.ok()) {
			v.clear();
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

int storage_rocksdb::continuation_probe(const string& from_epoch, continuation_probe_result& out) {
	out = continuation_probe_result();
	if (from_epoch.empty() || from_epoch == "-") {
		return -1;
	}
	// identity before and after: a probe during which any of it changed is not
	// an answer (the same rule as a repl_sync_wal slice)
	const string epoch0 = this->get_source_epoch();
	const string inc0 = this->get_incarnation();
	const string mid0 = this->get_master_id();
	if (epoch0.empty() || inc0.empty() || mid0.empty()) {
		return -1;
	}
	out.epoch = epoch0;
	out.incarnation = inc0;
	out.master_id = mid0;
	out.latest = this->get_latest_sequence_number();
	// a durable read of the stored record: never memory or a grace window
	string raw;
	bool found = false, read_error = false;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db == NULL) {
		read_error = true;
	} else {
		rocksdb::Status st = this->_db->Get(this->_read_options, kReplContinuationKey, &raw);
		if (st.ok()) {
			found = true;
		} else if (!st.IsNotFound()) {
			read_error = true;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	continuation_record r;
	if (read_error) {
		out.why = "unreadable";
	} else if (!found) {
		out.why = "absent";
	} else if (!parse_continuation(raw, r)) {
		out.why = "unreadable";
	} else if (r.from_epoch != from_epoch) {
		out.why = "other_from_epoch";
	} else if (r.to_epoch != epoch0 || r.master_id != mid0 || r.incarnation != inc0) {
		out.why = "stale";
	} else {
		out.has_record = true;
		out.record = raw;
		// the first batch above S: what a strict follower sees first
		if (out.latest > r.seq) {
			vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
			bool more = false;
			if (this->get_updates_since(r.seq, updates, 1, 0, &more, r.seq) == 0 && !updates.empty()) {
				out.next_known = true;
				out.next_base = updates.front().first;
			}
		}
	}
	if (this->get_source_epoch() != epoch0 || this->get_incarnation() != inc0 || this->get_master_id() != mid0) {
		return -2;
	}
	return 0;
}

int storage_rocksdb::standby_continue_chain(const standby_chain_expect& e, const continuation_record& rec, string& result) {
	if (this->_staging) {
		result = "refused:not_live";
		return -1;
	}
	if (e.epoch.empty() || e.master_id.empty() || e.local_incarnation.empty() || e.cursor == 0
			|| rec.from_epoch != e.epoch || rec.to_epoch.empty() || rec.to_epoch == rec.from_epoch
			|| rec.master_id.empty() || rec.incarnation.empty() || rec.seq == 0
			|| rec.left_master_id != e.master_id || !rec.caught_up || rec.old_last_lsn != e.cursor) {
		result = "refused:binding";
		return -1;
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db == NULL) {
			result = "refused:closed";
			break;
		}
		// everything again, under the exclusive lock: the copy is the one the
		// follower's chain describes, and it stands exactly on old_last_lsn
		if (this->get_source_epoch() != e.epoch || this->get_master_id() != e.master_id
				|| this->get_incarnation() != e.local_incarnation) {
			result = "refused:identity";
			break;
		}
		if (this->_get_repl_last_lsn_locked() != e.cursor) {
			result = "refused:cursor";
			break;
		}
		continuation_record own = rec;
		own.follower_incarnation = e.local_incarnation;
		rocksdb::WriteBatch b;
		b.Put(kReplSourceEpochKey, rec.to_epoch);
		b.Put(kReplSourceEpochReasonKey, "continued");
		b.Put(kReplMasterIdKey, rec.master_id);
		b.Put(kReplLastLsnKey, boost::lexical_cast<string>(rec.seq));
		b.Put(kStandbyContinuationKey, serialize_continuation(own, true));
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st = this->_db->Write(wo, &b);
		if (!st.ok()) {
			log_err("standby continuation to %s failed: %s (nothing changed)", rec.to_epoch.c_str(), st.ToString().c_str());
			result = "failed:write";
			break;
		}
		pthread_rwlock_wrlock(&this->_mutex_generations);
		this->_source_epoch = rec.to_epoch;
		this->_source_epoch_reason = "continued";
		// a batch of the history just left is never applied any more
		this->_superseded_epoch = rec.from_epoch;
		pthread_rwlock_unlock(&this->_mutex_generations);
		pthread_rwlock_wrlock(&this->_mutex_master_id);
		this->_master_id = rec.master_id;
		pthread_rwlock_unlock(&this->_mutex_master_id);
		log_notice("standby continuation (handover %s): epoch %s -> %s, master_id %s, cursor %llu -> %llu",
			rec.hid.c_str(), rec.from_epoch.c_str(), rec.to_epoch.c_str(), rec.master_id.c_str(),
			(unsigned long long)e.cursor, (unsigned long long)rec.seq);
		result = "continued";
		r = 0;
	} while (0);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}
// }}}

int storage_rocksdb::history_on_map(int partition, const string& master_key, const string& own_key, uint64_t map_version) {
	pending_history p;
	if (partition < 0 || !this->get_pending_history(p) || (int64_t)p.partition != (int64_t)partition) {
		return 0;
	}
	if (p.phase == "open") {
		// recorded before the fence: the map still names the old master, which is
		// not "another master" (a discard); only the operator (or the deadline)
		// ends it, and only a sealed record can commit
		return 0;
	}
	string r;
	if (master_key.empty()) {
		return 0;		// no master yet (the demote map): keep waiting
	}
	if (master_key == p.successor) {
		// commit only on the exact map it was armed for, as a replica that
		// is not the successor itself
		if (p.role == "replica" && own_key != p.successor && p.armed_version != 0 && map_version == p.armed_version) {
			return this->history_commit(p.hid, r) == 0 ? 1 : -1;
		}
		return 0;
	}
	if (p.gen != 0) {
		// a window record (fenced by generation) is decided by the operator
		// only (a discard by generation, V1' after a confirmed discard) or by
		// its deadline: a pod that restarts after the seal is handed the map
		// that still names the old master, which is not a rollback
		return 0;
	}
	// another master: the handover was rolled back (V1') or replaced
	this->history_discard(p.hid, "the map names another master (" + master_key + ")", r);
	return 0;
}

int storage_rocksdb::history_on_promotion(int partition, const string& own_key, uint64_t map_version) {
	pending_history p;
	if (this->get_pending_history(p) && p.phase == "open" && p.role == "successor"
			&& (int64_t)p.partition == (int64_t)partition && own_key == p.successor) {
		// promoted with no sealed record (a failover, not the handover it was
		// opened for): it can never commit
		string dr;
		this->history_discard(p.hid, "promoted while its record was still open", dr);
		return 0;
	}
	if (!this->get_pending_history(p) || p.role != "successor" || (int64_t)p.partition != (int64_t)partition
			|| own_key != p.successor || p.armed_version == 0 || map_version != p.armed_version) {
		return 0;
	}
	string r;
	if (this->history_commit(p.hid, r) == 0) {
		return 1;
	}
	log_err("history continuation: the prepared history %s could not be committed at the promotion (%s): the epoch is advanced as usual (the prepared replicas rebuild)", p.hid.c_str(), r.c_str());
	this->history_discard(p.hid, "commit failed at the promotion", r);
	return -1;
}

int storage_rocksdb::history_discard(const string& hid, const string& why, string& result, bool legacy_form) {
	// decided only under the lock, from a read that tells absence from an
	// error (review of ef2f35a, P2)
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	pending_history now_p;
	const string legacy_refusal = legacy_form ? this->_history_legacy_gate_locked() : string();
	const pending_read pr = legacy_refusal.empty() ? this->_read_pending_locked(now_p) : pending_error;
	if (!legacy_refusal.empty()) {
		result = legacy_refusal;
	} else if (pr == pending_absent) {
		result = "already";
		r = 0;
	} else if (pr == pending_error) {
		// fail closed: never report a discard that did not happen
		result = "failed:pending_unreadable";
	} else if (!hid.empty() && now_p.hid != hid) {
		result = "refused:other_handover";
	} else if (this->_db != NULL) {
		rocksdb::WriteOptions wo;
		wo.sync = true;
		rocksdb::Status st;
		if (now_p.gen != 0) {
			rocksdb::WriteBatch db_;
			db_.Delete(kReplPendingHistoryKey);
			db_.Put(this->_cf_meta, kReplHandoverDoneKey, "v1 " + now_p.hid + " " + boost::lexical_cast<string>(now_p.gen) + " discarded -");
			st = this->_db->Write(wo, &db_);
		} else {
			st = this->_db->Delete(wo, kReplPendingHistoryKey);
		}
		if (st.ok()) {
			this->_follow_paused = false;
			this->wake_follower();
			log_notice("history continuation: pending handover %s discarded (%s)", now_p.hid.c_str(), why.c_str());
			result = "discarded";
			r = 0;
		} else {
			result = "failed:write";
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}
// }}}

// {{{ WAL retention across an ordered handover (wal_pin.h)
/**
 *	Before DB::Open of the LIVE copy: read WAL_PIN. A marker that is valid,
 *	or that exists but cannot be read or judged (fail closed), opens with the
 *	keep-all WAL options: every obsolete WAL file is archived and none is
 *	purged by the open's cleanup. Only a readable marker whose deadline has
 *	passed is removed, and that open is a normal one.
 */
void storage_rocksdb::_wal_pin_before_open(rocksdb::DBOptions& opts) {
	if (this->_staging) {
		return;
	}
	pthread_mutex_lock(&this->_mutex_wal_pin);
	wal_pin::pin p;
	string why;
	wal_pin::state st = wal_pin::read(this->_data_dir, wal_pin::now_ms(), this->_wal_pin_max_ms, p, why);
	if (st == wal_pin::state_expired) {
		if (wal_pin::remove(this->_data_dir) == 0) {
			log_notice("WAL_PIN: the pin of handover %s (seq %llu) expired before this open: removed, normal open", p.hid.c_str(), (unsigned long long)p.seq);
			st = wal_pin::state_absent;
		} else {
			// could not remove it: keep protecting
			why = "an expired marker could not be removed";
			st = wal_pin::state_invalid;
		}
	}
	this->_wal_pin_state = st;
	this->_wal_pin = p;
	// durable since the marker carries it (review of 2de21f2, P1): a retry
	// of the same request after a restart is the same pin
	this->_wal_pin_requested_deadline = p.requested_deadline_ms;
	this->_wal_pin_reason = why;
	this->_wal_pin_deletions_disabled = false;
	this->_wal_pin_protected_open = (st == wal_pin::state_valid || st == wal_pin::state_invalid);
	if (this->_wal_pin_protected_open) {
		opts.WAL_ttl_seconds = wal_pin::kKeepAllTtlSeconds;
		opts.WAL_size_limit_MB = wal_pin::kKeepAllSizeLimitMb;
		opts.recycle_log_file_num = 0;
		if (st == wal_pin::state_valid) {
			log_notice("WAL_PIN: handover %s pins the WAL from seq %llu until %llu: opening with every WAL file kept", p.hid.c_str(), (unsigned long long)p.seq, (unsigned long long)p.deadline_ms);
		} else {
			log_err("CRITICAL: WAL_PIN exists but cannot be used (%s): opening with every WAL file kept (fail closed); release it with a matching history_release or an approved release for this boot", why.c_str());
		}
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
}

void storage_rocksdb::_wal_pin_after_open() {
	if (this->_staging || this->_db == NULL) {
		return;
	}
	pthread_mutex_lock(&this->_mutex_wal_pin);
	if (this->_wal_pin_state == wal_pin::state_valid || this->_wal_pin_state == wal_pin::state_invalid) {
		rocksdb::Status s = this->_db->DisableFileDeletions();
		if (s.ok()) {
			this->_wal_pin_deletions_disabled = true;
		} else {
			// the keep-all options still keep every archived WAL file
			log_err("WAL_PIN: DisableFileDeletions after open failed: %s (the keep-all WAL options still apply)", s.ToString().c_str());
		}
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
}

// caller holds _mutex_wholelock (read) and then _mutex_wal_pin — the order
// every path takes them in (an open runs under the whole lock and takes
// _mutex_wal_pin inside).
//
// The marker goes FIRST, deletions are re-enabled only after it is durably
// gone (review of 2f6294a, P1-1): a release that fails at any step leaves
// this handle exactly as protected as before (DisableFileDeletions still
// held, state still valid). An unlink that succeeded with a failed fsync is
// uncertain (the marker may come back at a crash): it is reported as a
// failure and the handle stays protected; the next release retries.
int storage_rocksdb::_wal_pin_release_locked(const string& why) {
	if (wal_pin::remove(this->_data_dir) < 0) {
		log_err("WAL_PIN: the marker of %s could not be removed durably: the pin stays (deletions still disabled)", this->_wal_pin.hid.c_str());
		return -1;
	}
	this->_wal_pin_state = wal_pin::state_absent;
	this->_wal_pin_reason = why;
	this->_wal_pin_released++;
	if (this->_wal_pin_deletions_disabled && this->_db != NULL) {
		// non-forced: releases only this pin's DisableFileDeletions
		rocksdb::Status s = _test_enable_fault ? rocksdb::Status::IOError("injected enable failure")
			: this->_db->EnableFileDeletions(false);
		if (s.ok()) {
			this->_wal_pin_deletions_disabled = false;
		} else {
			// over-protecting, never under: deletions stay disabled and the
			// tick retries the enable
			log_err("WAL_PIN: EnableFileDeletions after the release of %s failed: %s — deletions stay disabled until it succeeds", this->_wal_pin.hid.c_str(), s.ToString().c_str());
		}
	}
	log_notice("WAL_PIN: released the pin of handover %s (seq %llu): %s%s", this->_wal_pin.hid.c_str(), (unsigned long long)this->_wal_pin.seq, why.c_str(),
		this->_wal_pin_protected_open ? " — this handle was opened with every WAL file kept: archived WAL is now purged by flared with the configured TTL / size" : "");
	return 0;
}

std::vector<cache_prewarm::file_item> storage_rocksdb::prewarm_files() {
	std::vector<cache_prewarm::file_item> out;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db != NULL) {
		rocksdb::ColumnFamilyMetaData meta;
		this->_db->GetColumnFamilyMetaData(this->_cf_default, &meta);
		// the upper levels are the smallest and the most re-read; within a level the newest data first
		for (const rocksdb::LevelMetaData& level : meta.levels) {
			std::vector<const rocksdb::SstFileMetaData*> fs;
			for (const rocksdb::SstFileMetaData& f : level.files) {
				fs.push_back(&f);
			}
			std::sort(fs.begin(), fs.end(), [](const rocksdb::SstFileMetaData* a, const rocksdb::SstFileMetaData* b) {
				return a->largest_seqno > b->largest_seqno;
			});
			for (const rocksdb::SstFileMetaData* f : fs) {
				std::string rel = f->relative_filename;
				while (!rel.empty() && rel[0] == '/') {
					rel.erase(0, 1);
				}
				out.push_back(cache_prewarm::file_item(this->_data_path + "/" + rel, f->size));
			}
		}
		std::vector<const rocksdb::BlobMetaData*> bs;
		for (const rocksdb::BlobMetaData& b : meta.blob_files) {
			bs.push_back(&b);
		}
		std::sort(bs.begin(), bs.end(), [](const rocksdb::BlobMetaData* a, const rocksdb::BlobMetaData* b) {
			return a->blob_file_number > b->blob_file_number;
		});
		for (const rocksdb::BlobMetaData* b : bs) {
			std::string rel = b->blob_file_name;
			while (!rel.empty() && rel[0] == '/') {
				rel.erase(0, 1);
			}
			out.push_back(cache_prewarm::file_item(this->_data_path + "/" + rel, b->blob_file_size));
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return out;
}

int storage_rocksdb::prewarm_start(uint64_t budget_mb, uint64_t deadline_ms, uint64_t rate_kbps, string& err) {
	if (budget_mb > cache_prewarm::kMaxBudgetMb || deadline_ms > cache_prewarm::kMaxDeadlineMs || rate_kbps > cache_prewarm::kMaxRateKbps) {
		err = "out_of_range";
		return -1;
	}
	if (this->_prewarm.running()) {
		err = "running";
		return -1;
	}
	std::vector<cache_prewarm::file_item> files = this->prewarm_files();
	if (files.empty()) {
		err = "no_files";
		return -1;
	}
	uint64_t budget = std::min<uint64_t>(budget_mb > 0 ? budget_mb : this->_block_cache_size_mb, cache_prewarm::kMaxBudgetMb) * 1024 * 1024;
	// never more than the free memory less the floor: filling the rest would evict the node's own pages
	const cache_prewarm::free_memory_fn mem = this->_prewarm_free_mem ? this->_prewarm_free_mem : cache_prewarm::free_memory_fn(&cache_prewarm::system_free_memory);
	const int64_t fm = mem();
	if (fm < 0) {
		// the memory cannot be observed (no /proc/meminfo, cgroup unreadable): fail closed
		err = "memory_unknown";
		return -1;
	}
	if (static_cast<uint64_t>(fm) <= kPrewarmMemFloorBytes) {
		// at or below the floor: nothing may be read; refused as `memory` (a run started with budget 0 would end
		// `budget` and hide the reason: E2E 49490271522)
		err = "memory";
		return -1;
	}
	const uint64_t room = static_cast<uint64_t>(fm) - kPrewarmMemFloorBytes;
	budget = std::min(budget, room);
	if (this->_prewarm.start(files, budget, rate_kbps > 0 ? rate_kbps : kPrewarmDefaultRateKbps, deadline_ms,
			kPrewarmMemFloorBytes, mem) < 0) {
		err = "running";
		return -1;
	}
	return 0;
}

int storage_rocksdb::wal_pin_set(const string& hid, uint64_t seq, uint64_t deadline_ms, string& result) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_wal_pin);
	int r = -1;
	if (this->_wal_pin_state == wal_pin::state_valid && this->_wal_pin.hid == hid) {
		// idempotent only for the SAME pin (review of f0171df, P2): the
		// sequence and the requested deadline must match, else the caller
		// would be told S is retained while another range is
		const bool same_deadline = deadline_ms == this->_wal_pin.deadline_ms
			|| (this->_wal_pin_requested_deadline != 0 && deadline_ms == this->_wal_pin_requested_deadline);
		if (seq == this->_wal_pin.seq && same_deadline) {
			result = "already";
			r = 0;
		} else {
			result = "refused:different_pin";
		}
	} else if (this->_wal_pin_state == wal_pin::state_valid || this->_wal_pin_state == wal_pin::state_invalid) {
		result = "refused:another_pin";
	} else {
		wal_pin::pin p;
		p.hid = hid;
		p.seq = seq;
		// never further ahead than the pin limit: a marker beyond twice the
		// limit is not believed at the next open (wal_pin::decide), so a
		// longer request is capped here, not stored as an invalid marker
		const uint64_t now = wal_pin::now_ms();
		p.deadline_ms = (now > 0 && deadline_ms > now + this->_wal_pin_max_ms) ? now + this->_wal_pin_max_ms : deadline_ms;
		p.requested_deadline_ms = deadline_ms;
		string why;
		if (!wal_pin::parse(wal_pin::serialize(p), p, why)) {
			result = "refused:" + why;
		} else if (wal_pin::write(this->_data_dir, p) < 0) {
			result = "failed:write";
		} else if (this->_db == NULL
				|| (!this->_wal_pin_deletions_disabled && !this->_db->DisableFileDeletions().ok())) {
			// a disable still held from a release whose enable failed is
			// REUSED, never stacked (review of 4eb6974, P2): one disable per
			// handle, balanced by the one enable of the next release
			wal_pin::remove(this->_data_dir);
			result = "failed:disable_file_deletions";
		} else {
			this->_wal_pin_deletions_disabled = true;
			this->_wal_pin_state = wal_pin::state_valid;
			this->_wal_pin = p;
			this->_wal_pin_requested_deadline = deadline_ms;
			this->_wal_pin_reason = "";
			log_notice("WAL_PIN: handover %s pins the WAL from seq %llu until %llu", hid.c_str(), (unsigned long long)seq, (unsigned long long)deadline_ms);
			result = "pinned";
			r = 0;
		}
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::wal_pin_release(const string& hid, string& result) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_wal_pin);
	int r = -1;
	if (this->_wal_pin_state == wal_pin::state_absent) {
		result = "already";
		r = 0;
	} else if (this->_wal_pin_state == wal_pin::state_invalid) {
		result = "refused:invalid_marker";
	} else if (this->_wal_pin.hid != hid) {
		result = "refused:other_handover";
	} else if (this->_wal_pin_release_locked("released by the operator") == 0) {
		result = "released";
		r = 0;
	} else {
		result = "failed";
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::wal_pin_release_invalid(const string& boot_id, const string& own_boot_id, string& result) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_wal_pin);
	int r = -1;
	if (boot_id.empty() || boot_id != own_boot_id) {
		result = "refused:boot_id";
	} else if (this->_wal_pin_state != wal_pin::state_invalid) {
		result = this->_wal_pin_state == wal_pin::state_absent ? "already" : "refused:not_invalid";
		r = this->_wal_pin_state == wal_pin::state_absent ? 0 : -1;
	} else if (this->_wal_pin_release_locked("an invalid marker released by an approved request for boot " + boot_id) == 0) {
		result = "released";
		r = 0;
	} else {
		result = "failed";
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

namespace {
struct archived_wal {
	string path;
	string name;
	uint64_t bytes;
	time_t mtime;
};
}	// anonymous namespace

int storage_rocksdb::wal_pin_tick(uint64_t now_ms) {
	// idle kept WAL tail iterators pin WAL files: release them on time
	this->_wal_tail_sweep();
	if (this->_staging) {
		return 0;
	}
	bool purge = false;
	// read outside the locks below (it takes its own)
	const int64_t free_bytes = this->rebuild_space_available();
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	pthread_mutex_lock(&this->_mutex_wal_pin);
	if (this->_wal_pin_state == wal_pin::state_valid && now_ms > 0 && this->_wal_pin.deadline_ms <= now_ms) {
		this->_wal_pin_release_locked("the deadline passed");
	}
	if (this->_wal_pin_state == wal_pin::state_valid || this->_wal_pin_state == wal_pin::state_invalid) {
		int64_t floor = this->_wal_pin_floor_bytes;
		if (floor < 0) {
			floor = this->_rebuild_reserve_bytes > 0 ? this->_rebuild_reserve_bytes / 2 : 0;
		}
		if (floor > 0) {
			if (free_bytes >= 0 && free_bytes < floor) {
				log_err("CRITICAL: WAL_PIN: free space %lld is below the floor %lld: the pin of %s is released (a follower behind S rebuilds in full; the master's data is kept)",
					(long long)free_bytes, (long long)floor, this->_wal_pin.hid.c_str());
				if (this->_wal_pin_release_locked("free space below the floor") == 0) {
					this->_wal_pin_floor_releases++;
				}
			}
		}
	}
	if (this->_wal_pin_state == wal_pin::state_absent && this->_wal_pin_deletions_disabled && this->_db != NULL) {
		// a release whose enable failed: retry it
		if (!_test_enable_fault && this->_db->EnableFileDeletions(false).ok()) {
			this->_wal_pin_deletions_disabled = false;
		}
	}
	purge = this->_wal_pin_protected_open && this->_wal_pin_state == wal_pin::state_absent;
	int removed = 0;
	if (purge) {
		// the whole destructive section runs under the SAME locks a new pin
		// takes (review of 2f6294a, P1-2): a pin set concurrently waits
		// until the purge is over, and a pin set before it is seen here
		if (_test_hook_wal_purge_decided != NULL) {
			_test_hook_wal_purge_decided(this);
		}
		removed = this->_wal_archive_purge_locked(now_ms);
	}
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	{
		// a prepared history whose handover neither committed nor aborted
		// by its deadline is dropped (nothing active was changed)
		pending_history ph;
		if (now_ms > 0 && this->get_pending_history(ph) && ph.deadline_ms <= now_ms) {
			string dr;
			this->history_discard(ph.hid, "its deadline passed", dr);
		}
	}
	return removed;
}

// caller holds _mutex_wholelock (read) and _mutex_wal_pin
int storage_rocksdb::_wal_archive_purge_locked(uint64_t now_ms) {
	if (this->_wal_pin_state != wal_pin::state_absent) {
		return 0;
	}

	// This handle keeps every archived WAL file (opened under a pin): purge
	// the archive by the configured policy, as RocksDB would have.
	const string dir = this->_data_path + "/archive";
	DIR* d = opendir(dir.c_str());
	if (d == NULL) {
		return 0;
	}
	vector<archived_wal> files;
	uint64_t total = 0;
	struct dirent* e;
	while ((e = readdir(d)) != NULL) {
		const string name = e->d_name;
		if (name.size() < 5 || name.compare(name.size() - 4, 4, ".log") != 0) {
			continue;
		}
		struct stat sb;
		const string path = dir + "/" + name;
		if (::stat(path.c_str(), &sb) != 0) {
			continue;
		}
		archived_wal w;
		w.path = path;
		w.name = name;
		w.bytes = (uint64_t)sb.st_size;
		w.mtime = sb.st_mtime;
		files.push_back(w);
		total += w.bytes;
	}
	closedir(d);
	// WAL file names are zero-padded log numbers: name order is age order
	sort(files.begin(), files.end(), [](const archived_wal& a, const archived_wal& b) { return a.name < b.name; });
	const time_t now = (time_t)(now_ms / 1000);
	const uint64_t cap = this->_wal_size_limit_mb * 1024 * 1024;
	int removed = 0;
	for (size_t i = 0; i < files.size(); i++) {
		const bool too_old = this->_wal_ttl_seconds > 0 && now > files[i].mtime && (uint64_t)(now - files[i].mtime) > this->_wal_ttl_seconds;
		const bool over_cap = cap > 0 && total > cap;
		const bool none_kept = this->_wal_ttl_seconds == 0 && this->_wal_size_limit_mb == 0;
		if (!(too_old || over_cap || none_kept)) {
			continue;
		}
		if (::unlink(files[i].path.c_str()) == 0) {
			total -= files[i].bytes;
			removed++;
		}
	}
	if (removed > 0) {
		log_info("WAL_PIN: purged %d archived WAL file(s) by the configured TTL / size (this handle was opened with every WAL file kept)", removed);
	}
	return removed;
}

storage_rocksdb::wal_pin_status storage_rocksdb::get_wal_pin_status() {
	wal_pin_status r;
	pthread_mutex_lock(&this->_mutex_wal_pin);
	r.state = wal_pin::state_name(this->_wal_pin_state);
	r.hid = this->_wal_pin.hid;
	r.seq = this->_wal_pin.seq;
	r.deadline_ms = this->_wal_pin.deadline_ms;
	r.reason = this->_wal_pin_reason;
	r.protected_open = this->_wal_pin_protected_open;
	r.deletions_disabled = this->_wal_pin_deletions_disabled;
	r.released = this->_wal_pin_released;
	r.floor_releases = this->_wal_pin_floor_releases;
	pthread_mutex_unlock(&this->_mutex_wal_pin);
	return r;
}
// }}}

int storage_rocksdb::remove_snapshot_checkpoint(const string& path) {
	// Only ever remove a serve dir of our own — refuse anything else so a
	// bug in the caller cannot escalate into deleting the live DB.
	const string prefix = this->_data_dir + "/snapshot.serve.";
	if (path.size() <= prefix.size() || path.compare(0, prefix.size(), prefix) != 0
			|| path.find('/', prefix.size()) != string::npos) {
		log_err("refusing to remove non-staging path [%s]", path.c_str());
		return -1;
	}
	const int r = remove_tree(path);
	this->_release_snapshot_serve(path);
	return r;
}

void storage_rocksdb::_release_snapshot_serve(const string& path) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	this->_serves.erase(path);
	this->_snapshot_serving = !this->_serves.empty();
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::note_capture(int outcome, const string& what) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	if (outcome == 0) {
		this->_capture_served++;
		this->_capture_last = "served";
	} else if (outcome == 1) {
		this->_capture_refused++;
		this->_capture_last = "refused:" + what;
	} else {
		this->_capture_aborted++;
		this->_capture_last = "aborted:" + what;
	}
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

void storage_rocksdb::get_capture_stats(uint64_t& served, uint64_t& refused, uint64_t& aborted, string& last) {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	served = this->_capture_served;
	refused = this->_capture_refused;
	aborted = this->_capture_aborted;
	last = this->_capture_last;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
}

bool storage_rocksdb::is_snapshot_serving() {
	pthread_mutex_lock(&this->_mutex_rebuild_status);
	const bool b = this->_snapshot_serving;
	pthread_mutex_unlock(&this->_mutex_rebuild_status);
	return b;
}

int storage_rocksdb::remove_snapshot_staging(const string& path) {
	// Only ever remove our own receive staging dir.
	if (path != this->_data_dir + "/snapshot.recv.tmp") {
		log_err("refusing to remove non-staging path [%s]", path.c_str());
		return -1;
	}
	return remove_tree(path);
}

int storage_rocksdb::prepare_snapshot_staging(string& out_dir) {
	const string path = this->_data_dir + "/snapshot.recv.tmp";
	remove_tree(path);
	if (mkdir(path.c_str(), 0700) != 0) {
		log_err("failed to create snapshot staging dir [%s]: %s", path.c_str(), util::strerror(errno));
		return -1;
	}
	out_dir = path;
	return 0;
}

namespace {
	/**
	 *	Open a directory READ-ONLY with every column family it contains.
	 *	RocksDB refuses to open a directory whose families are not all listed,
	 *	and a checkpoint taken from a node that has applied deliveries carries
	 *	the replication-metadata family, so probes cannot use the one-argument
	 *	form any more.
	 */
	rocksdb::Status open_read_only_all_cfs(const rocksdb::Options& options_in,
			const string& dir, rocksdb::DB** db,
			vector<rocksdb::ColumnFamilyHandle*>& handles) {
		// the merge operator on every read-only open (R1): a Get of a counter
		// shard that holds operands fails without it (T0 E4/E5)
		rocksdb::Options options = options_in;
		live_count::register_merge_operator(options);
		vector<string> names;
		rocksdb::Status ls = rocksdb::DB::ListColumnFamilies(rocksdb::DBOptions(options), dir, &names);
		if (!ls.ok() || names.empty()) {
			names.clear();
			names.push_back(rocksdb::kDefaultColumnFamilyName);
		}
		vector<rocksdb::ColumnFamilyDescriptor> descriptors;
		for (size_t i = 0; i < names.size(); i++) {
			descriptors.push_back(rocksdb::ColumnFamilyDescriptor(
				names[i], rocksdb::ColumnFamilyOptions(options)));
		}
		rocksdb::Status st = rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(options), dir, descriptors, &handles, db);
		if (!st.ok()) {
			return st;
		}
		// The marker does NOT stop this path in an OLD binary (E10c: it lists and
		// opens every family). A binary of this stage checks the capability the
		// marker records and refuses a reader that is below it (fail closed).
		for (size_t i = 0; i < names.size(); i++) {
			if (names[i] == live_count::kMarkerCfName) {
				const int need = live_count::marker_required_cap(*db, handles[i]);
				if (!live_count::reader_may_open(live_count::kCountCap, need)) {
					log_err("read-only open of %s: the count marker requires count_cap %d (this binary has %d, -1 = unreadable)",
						dir.c_str(), need, live_count::kCountCap);
					for (size_t k = 0; k < handles.size(); k++) {
						(*db)->DestroyColumnFamilyHandle(handles[k]);
					}
					handles.clear();
					delete *db;
					*db = NULL;
					return rocksdb::Status::NotSupported("count marker requires a newer reader");
				}
			}
		}
		return st;
	}

	void close_read_only(rocksdb::DB* db, vector<rocksdb::ColumnFamilyHandle*>& handles) {
		if (db == NULL) {
			return;
		}
		for (size_t i = 0; i < handles.size(); i++) {
			db->DestroyColumnFamilyHandle(handles[i]);
		}
		handles.clear();
		delete db;
	}
}

int storage_rocksdb::read_checkpoint_count(const string& checkpoint_dir, uint64_t& n) {
	n = 0;
	rocksdb::DB* probe = NULL;
	rocksdb::Options probe_options = this->_options;
	probe_options.create_if_missing = false;
	vector<rocksdb::ColumnFamilyHandle*> handles;
	rocksdb::Status ps = open_read_only_all_cfs(probe_options, checkpoint_dir, &probe, handles);
	if (!ps.ok() || handles.empty()) {
		log_notice("snapshot checkpoint count not stated: the checkpoint could not be opened read-only (%s)", ps.ToString().c_str());
		if (probe != NULL) {
			close_read_only(probe, handles);
		}
		return -1;
	}
	// handles[0] is the default family (ListColumnFamilies lists it first)
	string copy_id;
	int rc = -1;
	if (probe->Get(rocksdb::ReadOptions(), handles[0], kCopyIdKey, &copy_id).ok() && !copy_id.empty()) {
		const int rs = dc_read_counter(probe, handles[0], rocksdb::ReadOptions(), copy_id, n);
		if (rs == 0) {
			rc = 0;
		} else {
			log_notice("snapshot checkpoint count not stated: the checkpoint's durable counter is not usable (state %d)", rs);
		}
	} else {
		log_notice("snapshot checkpoint count not stated: the checkpoint carries no copy identity", 0);
	}
	close_read_only(probe, handles);
	return rc;
}

int storage_rocksdb::verify_staged_snapshot(const string& staging_dir, string* epoch_out, string* master_id_out) {
	if (this->_refuse_if_switch_unresolved("verify_staged_snapshot")) {
		return -1;
	}
	this->_install_stage("verify");
	// STRUCTURAL VERIFICATION before the point of no return: open the staged
	// checkpoint read-only (parses MANIFEST + replays its WAL) and touch one
	// key. The per-file CRC in the transfer protocol catches transport
	// corruption; this catches everything else (truncated files, a bad
	// checkpoint). Refusing here keeps the CURRENT data intact and lets the
	// caller fall back to the logical dump — swapping first and discovering
	// corruption later leaves the node with a poisoned DB whose writes all
	// fail with a sticky Corruption status (observed live).
	{
		rocksdb::DB* probe = NULL;
		rocksdb::Options probe_options = this->_options;
		probe_options.create_if_missing = false;
		vector<rocksdb::ColumnFamilyHandle*> probe_handles;
		rocksdb::Status ps = open_read_only_all_cfs(probe_options, staging_dir, &probe, probe_handles);
		if (!ps.ok()) {
			log_err("swap_in_snapshot: staged checkpoint failed verification (open: %s) -> refusing swap", ps.ToString().c_str());
			return -1;
		}
		string tmp;
		rocksdb::Status gs = probe->Get(rocksdb::ReadOptions(), storage_rocksdb::kReplMasterIdKey, &tmp);
		// The SOURCE EPOCH check belongs HERE, before the point of no return.
		// It used to run after the rename: a checkpoint from a source that
		// predates epochs (pf-dev rc56 master -> rc64 replica, 2026-10-05) was
		// refused only once it had REPLACED the local DB, so the replica kept
		// the source's full copy, the fallback truncate (a key-by-key delete
		// on RocksDB) freed no space, the full dump wrote a second copy, and
		// the pod was OOM-killed on every retry.
		string epoch;
		rocksdb::Status es = probe->Get(rocksdb::ReadOptions(), storage_rocksdb::kReplSourceEpochKey, &epoch);
		close_read_only(probe, probe_handles);
		if (!gs.ok() && !gs.IsNotFound()) {
			log_err("swap_in_snapshot: staged checkpoint failed verification (read: %s) -> refusing swap", gs.ToString().c_str());
			return -1;
		}
		if (!es.ok() || epoch.empty()) {
			log_err("swap_in_snapshot: the staged checkpoint carries no source epoch (a source older than continuous replication?) -> refusing BEFORE the swap; the local DB is untouched and the caller falls back to the full dump", 0);
			return -1;
		}
		if (epoch_out != NULL) {
			*epoch_out = epoch;
		}
		if (master_id_out != NULL) {
			*master_id_out = gs.ok() ? tmp : string();
		}
	}
	return 0;
}

int storage_rocksdb::swap_in_snapshot(const string& staging_dir, uint64_t checkpoint_seq, bool seed, bool hold_for_tail, const string& expect_restore_id, int64_t carried_count) {
	if (this->_refuse_if_switch_unresolved("swap_in_snapshot")) {
		return -1;
	}
	if (this->verify_staged_snapshot(staging_dir) < 0) {
		return -1;
	}
	return this->_swap_in_verified(staging_dir, checkpoint_seq, seed, hold_for_tail, expect_restore_id, carried_count);
}

int storage_rocksdb::commit_staged_snapshot(const string& staging_dir, uint64_t checkpoint_seq, int64_t carried_count) {
	if (this->_refuse_if_switch_unresolved("commit_staged_snapshot")) {
		return -1;
	}
	return this->_swap_in_verified(staging_dir, checkpoint_seq, false, false, string(), carried_count);
}

int storage_rocksdb::_swap_in_verified(const string& staging_dir, uint64_t checkpoint_seq, bool seed, bool hold_for_tail, const string& expect_restore_id, int64_t carried_count) {
	this->_install_stage("restore");
	// Exclusive access for the whole swap: writers/readers take the
	// wholelock in read mode, so a write lock parks every op while the DB
	// handle is torn down and rebuilt. The node is a Prepare slave during
	// reconstruction (balance 0, readiness-gated NotReady), so nothing
	// user-visible is interrupted.
	this->_wholelock_wrlock_copy_change();
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_snapshot_tail_pending = false;
	this->_inherited_meta_cf_id = -1;
	pthread_rwlock_unlock(&this->_mutex_generations);

	// SEED receipt inputs, taken BEFORE the old copy is torn down: the copy
	// this replaces, and the chain it already carries (a bulk before the seed
	// stays part of the walk from the recorded copy; the chain the checkpoint
	// brings is the SOURCE's and is dropped).
	string seed_pred;
	string seed_succ;
	string seed_old_chain;
	if (seed) {
		seed_pred = this->get_copy_id();
		seed_old_chain = this->_get_bulk_chain_locked();
		uuid_t uuid;
		char ubuf[37];
		uuid_generate(uuid);
		uuid_unparse_lower(uuid, ubuf);
		seed_succ = string(ubuf) + ":1";
	}

	int r = -1;
	do {
		// A restore push: the destination must still be held by THIS request
		// (writers are excluded by the lock above). Otherwise nothing is touched.
		if (!expect_restore_id.empty()) {
			pthread_mutex_lock(&this->_mutex_user_write_state);
			const bool held = this->_restore_reservation_is(expect_restore_id);
			pthread_mutex_unlock(&this->_mutex_user_write_state);
			if (!held) {
				log_err("swap_in_snapshot: the restore reservation of this request is gone -> refusing the swap, the local DB is untouched", 0);
				break;
			}
		}
		if (this->_db != NULL) {
			// Flush is unnecessary (the DB is about to be discarded); just
			// close the handle (and its column family handles) so the
			// directory can be replaced.
			this->_close_db();
		}

		// INCOMPLETE-RESTORE SENTINEL (design §3.9(D)). Written as a sibling
		// of the DB directory — not inside it, so RocksDB never sees it —
		// BEFORE the old copy is destroyed, and removed only once the restore
		// batch has committed. A crash anywhere in between leaves it on disk,
		// and open() then refuses to expose the half-restored DB and wipes it
		// so reconstruction runs again. Reserved keys inherited from the
		// source cannot serve this purpose: the checkpoint carries the
		// SOURCE's copies of them.
		{
			// A seeding push also writes into the sentinel the copy it replaces
			// (first line) and the receipt chain that copy carried (the rest):
			// a start that discards this copy by the sentinel hands them on to
			// the empty copy (_record_discarded_restore_chain), as
			// abandon_snapshot_tail does in process. Written durably: the old
			// copy, which held the chain, is destroyed next.
			const string pending = this->_restore_pending_path();
			const string content = (seed && !seed_pred.empty()) ? seed_pred + "\n" + seed_old_chain : string();
			if (copy_fs::write_file_durable(this->_data_dir, ".flare_restore_pending", content) < 0) {
				log_err("swap_in_snapshot: could not create the restore sentinel [%s] -> refusing the swap", pending.c_str());
				break;
			}
		}

		if (remove_tree(this->_data_path) != 0) {
			log_err("swap_in_snapshot: failed to remove old DB dir [%s]", this->_data_path.c_str());
		}
		if (rename(staging_dir.c_str(), this->_data_path.c_str()) != 0) {
			log_err("swap_in_snapshot: rename(%s -> %s) failed: %s",
				staging_dir.c_str(), this->_data_path.c_str(), util::strerror(errno));
			// Try to come back up on an empty DB rather than staying closed:
			// reconstruction will retry with a full dump.
		}

		this->_open_skip_tomb_scan = true;
		rocksdb::Status status = this->_open_db(this->_data_path);
		this->_open_skip_tomb_scan = false;
		if (!status.ok()) {
			log_err("swap_in_snapshot: reopen failed: %s", status.ToString().c_str());
			this->_db = NULL;
			this->_emergency_reopen_empty("swap_in_snapshot");
			break;
		}

		// Lineage: the checkpoint carries the SOURCE's master-id reserved key;
		// adopt it as our in-memory token (mirrors what open() does).
		{
			string value;
			rocksdb::Status st = this->_db->Get(this->_read_options, kReplMasterIdKey, &value);
			if (st.ok()) {
				pthread_rwlock_wrlock(&this->_mutex_master_id);
				this->_master_id = value;
				pthread_rwlock_unlock(&this->_mutex_master_id);
			}
		}

		// COUNT CARRIED WITH THE SNAPSHOT: the source states the live-key count that holds at the
		// checkpoint's sequence. It is used (no scan) only while the checkpoint's own durable counter
		// - written in the same batches as the data, so exact for this very sequence - names the
		// checkpoint's copy and equals it. Read here, BEFORE the restore batch below deletes the
		// source's counter namespace. Anything else (none sent, no counter, another format, a
		// different number) scans, as before.
		bool carried_ok = false;
		if (carried_count >= 0) {
			string cp_copy_id;
			uint64_t cp_n = 0;
			if (this->_db->Get(this->_read_options, kCopyIdKey, &cp_copy_id).ok() && !cp_copy_id.empty()
					&& dc_read_counter(this->_db, this->_cf_default, this->_read_options, cp_copy_id, cp_n) == 0
					&& cp_n == static_cast<uint64_t>(carried_count)) {
				carried_ok = true;
			} else {
				log_notice("snapshot install: the count carried with the snapshot (%lld) is not confirmed by the checkpoint's own counter -> scanning", (long long)carried_count);
			}
		}

		// Replication cursor := the checkpoint's exact sequence. Everything
		// after it is in the source's WAL; the follow-up incremental sync
		// starts here. (Write the marker with WAL enabled like set_repl_last_lsn.)
		{
			// ALL-OR-NOTHING RESTORE (design §3.9(D)). The checkpoint carries
			// the SOURCE's replication metadata — its cursor, its generations
			// and (once the metadata column family exists) its per-key labels
			// and tombstones. Those describe the source's relationship to ITS
			// source, not ours, so they are cleared here and replaced in ONE
			// batch that ends with a completion marker:
			//   - cursor := the checkpoint's exact sequence,
			//   - source epoch := the source's (we are now following that
			//     history),
			//   - incarnation := ours + 1 (our copy was replaced, so anything
			//     issued against the previous copy must be refused),
			//   - restore-done marker, written last IN THE SAME BATCH.
			// A crash before the batch commits leaves no marker, and an
			// unmarked DB is treated as an incomplete restore at open() and
			// rebuilt rather than exposed. Until this batch commits the node
			// accepts no delivery: it is inside the whole-lock and is a
			// Prepare slave with balance 0.
			rocksdb::WriteOptions wo;
			wo.sync = true;			// the marker must not outlive a crash unwritten
			wo.disableWAL = false;
			string lsn_value;
			try {
				lsn_value = boost::lexical_cast<string>(checkpoint_seq);
			} catch (...) {
				lsn_value = "0";
			}

			// The checkpoint carries the SOURCE's replication metadata — its
			// per-key labels and tombstones, expressed in ITS source's
			// sequence space (design §3.9(D)). Drop the whole family and
			// recreate it empty: an absent row is safe here because the
			// cursor is about to be set to the checkpoint sequence, and the
			// positional rule refuses everything at or below it.
			if (this->_cf_meta != NULL) {
				// the id the SOURCE's batches name this family by (the tail
				// that follows a push); the recreated one gets another
				pthread_rwlock_wrlock(&this->_mutex_generations);
				this->_inherited_meta_cf_id = static_cast<int64_t>(this->_cf_meta->GetID());
				pthread_rwlock_unlock(&this->_mutex_generations);
				this->_tomb_set(0, false, "metadata family being dropped (snapshot swap)");
				rocksdb::Status ds = this->_db->DropColumnFamily(this->_cf_meta);
				this->_db->DestroyColumnFamilyHandle(this->_cf_meta);
				this->_cf_meta = NULL;
				if (!ds.ok()) {
					log_err("swap_in_snapshot: could not drop the inherited replication metadata: %s -> refusing to complete the restore", ds.ToString().c_str());
					break;
				}
				rocksdb::ColumnFamilyHandle* fresh = NULL;
				rocksdb::Status cs = this->_db->CreateColumnFamily(
					rocksdb::ColumnFamilyOptions(this->_options), kReplMetaCfName, &fresh);
				if (!cs.ok()) {
					log_err("swap_in_snapshot: could not recreate the replication metadata family: %s", cs.ToString().c_str());
					break;
				}
				this->_cf_meta = fresh;
				this->_tomb_set(0, true, "metadata family recreated empty (snapshot swap)");
			}
			this->_tombstone_sweep_cursor.clear();

			// The SOURCE EPOCH is inherited from the checkpoint: we are now
			// following that history, and its identity is what our cursor
			// belongs to. A checkpoint without one is refused rather than
			// guessed — an unidentified history cannot be compared later.
			string inherited_epoch;
			{
				rocksdb::Status gs = this->_db->Get(this->_read_options, kReplSourceEpochKey, &inherited_epoch);
				if (!gs.ok() || inherited_epoch.empty()) {
					log_err("swap_in_snapshot: the checkpoint carries no source epoch -> refusing to complete the restore (the history could not be identified)", 0);
					break;
				}
			}
			// The RECEIVER INCARNATION is freshly minted, never derived from
			// what the checkpoint carries: a repeated restore must produce a
			// different identity every time, or a delivery issued against the
			// previous copy would be accepted onto this one.
			const string next_incarnation = _mint_generation(this->get_incarnation());

			rocksdb::WriteBatch restore;
			restore.Put(kReplLastLsnKey, lsn_value);
			restore.Put(kReplSourceEpochKey, inherited_epoch);
			restore.Put(kReplSourceEpochReasonKey, seed ? "seed" : "inherited");
			restore.Put(kReplIncarnationKey, next_incarnation);
			restore.Put(kReplRestoreDoneKey, boost::lexical_cast<string>(checkpoint_seq));
			if (seed) {
				// the receipt of the seed, in the SAME synced batch as the
				// restore marker: either the new copy exists with its receipt
				// (and its own identity) or the marker is absent and the copy
				// is rebuilt at open
				if (seed_pred.empty()) {
					log_err("swap_in_snapshot: seed of a copy without an identity: no receipt can be recorded -> refusing to complete the restore", 0);
					break;
				}
				restore.Put(kCopyIdKey, seed_succ);
				restore.Put(kBulkChainKey, _append_bulk_chain(seed_old_chain, seed_pred + " " + seed_succ + " " + inherited_epoch));
				restore.Delete(kBulkPendingKey);
			}
			// The checkpoint carries the SOURCE's own rebuild evidence, which
			// says nothing about this copy: drop it (the inherited epoch
			// already identifies the history).
			restore.Delete(kReplRebuiltFromKey);
			// nor do the source's partition binding or restored flag (this
			// copy is bound again when the map makes it Active; a replicated
			// copy is not a restored one)
			restore.Delete(kPartitionBindingKey);
			restore.Delete(kRestoredUnverifiedKey);
			{
				// the source's counter namespace (durable live-key count: shards and
				// state) says nothing about THIS copy and is never trusted: dropped in
				// the same batch (design 5.5; a later stage writes the receiver's own
				// counter here, from its own scan)
				std::unique_ptr<rocksdb::Iterator> ci(this->_db->NewIterator(this->_read_options, this->_cf_default));
				for (ci->Seek(live_count::kCounterPrefix); ci->Valid() && live_count::is_counter_key(ci->key().ToString()); ci->Next()) {
					restore.Delete(this->_cf_default, ci->key());
				}
				if (!ci->status().ok()) {
					log_err("swap_in_snapshot: the checkpoint's counter namespace could not be read: %s", ci->status().ToString().c_str());
					break;
				}
			}
			{
				// the first-write marker of the new copy is the source's own; the
				// reservation of the old copy is gone with it, and a reserved value
				// the checkpoint might carry is never kept
				string um;
				rocksdb::Status ums = this->_db->Get(this->_read_options, kUserWriteStateKey, &um);
				if (ums.ok() && um.compare(0, strlen(kRestoreReservedPrefix), kRestoreReservedPrefix) == 0) {
					restore.Put(kUserWriteStateKey, "written");
				}
			}
			rocksdb::Status st = this->_db->Write(wo, &restore);
			if (!st.ok()) {
				log_err("swap_in_snapshot: failed to complete the restore batch: %s", st.ToString().c_str());
				break;
			}
			pthread_rwlock_wrlock(&this->_mutex_generations);
			this->_source_epoch = inherited_epoch;
			this->_source_epoch_reason = seed ? "seed" : "inherited";
			this->_incarnation = next_incarnation;
			if (seed) {
				this->_copy_id = seed_succ;
			}
			this->_rebuilt_from_master_id.clear();
			this->_rebuilt_from_epoch.clear();
			this->_generations_broken = false;
			pthread_rwlock_unlock(&this->_mutex_generations);
			if (seed) {
				// the COPY_ID file follows the key BEFORE the sentinel goes:
				// a crash in between rebuilds instead of exposing a copy whose
				// two identity records disagree
				if (copy_fs::write_file_durable(this->_data_path, copy_fs::kCopyIdFile, seed_succ) != 0) {
					log_err("swap_in_snapshot: could not write the COPY_ID file of the seeded copy %s -> the restore is not completed", seed_succ.c_str());
					break;
				}
				log_notice("seed receipt: copy %s -> %s, epoch %s", seed_pred.c_str(), seed_succ.c_str(), inherited_epoch.c_str());
			}
			log_notice("restore completed (cursor=%llu, source_epoch=%s, incarnation=%s)",
				(unsigned long long)checkpoint_seq,
				inherited_epoch.c_str(), next_incarnation.c_str());
			// The restore is complete and durable: clear the sentinel. If it
			// cannot be removed the DB is GOOD but will be discarded and
			// rebuilt at the next start — costly, never unsafe. Say so at
			// error level so the cause is visible before that happens.
			if (hold_for_tail) {
				// the restore is whole only once the WAL tail is applied: the
				// sentinel stays (a crash discards the copy) and the copy
				// counts as part-way until complete_snapshot_tail()
				pthread_rwlock_wrlock(&this->_mutex_generations);
				this->_snapshot_tail_pending = true;
				this->_tail_pred_copy = seed ? seed_pred : string();
				this->_tail_pred_chain = seed ? seed_old_chain : string();
				pthread_rwlock_unlock(&this->_mutex_generations);
				log_notice("restore batch committed; the copy stays part-way (sentinel kept) until its WAL tail is applied", 0);
			} else {
				const string pending = this->_restore_pending_path();
				int attempts = 0;
				while (unlink(pending.c_str()) != 0 && errno != ENOENT && ++attempts < 3) {
					usleep(10000);
				}
				struct stat sb;
				if (stat(pending.c_str(), &sb) == 0) {
					log_err("swap_in_snapshot: the restore completed but its sentinel [%s] could not be removed: this node will DISCARD this copy and reconstruct again at the next start",
						pending.c_str());
				}
			}
		}

		// Reseed the O(1) curr_items counter with an EXACT scan. The estimate
		// property is unusable here: a checkpoint ships the unflushed tail as
		// WAL files, and estimate-num-keys does not see WAL-only keys — a
		// write-heavy source would seed a large undercount. The swap is a
		// rare one-time bootstrap, so a single fill_cache=false iteration is
		// the right trade (and it doubles as a read-through of the fresh DB).
		// The SOURCE's counter (dropped in the restore batch above) is never
		// trusted for a checkpoint taken from another node: this copy's own counter
		// is written from THIS scan once its identity is settled (below).
		uint64_t swap_exact = 0;
		bool swap_scanned = false;
		if (carried_ok) {
			// the keys of this copy are the checkpoint's, and the metadata/identity writes of the restore batch
			// are reserved keys, outside the count: the count at the checkpoint is the count now
			const uint64_t exact = static_cast<uint64_t>(carried_count);
			this->_curr_items.sub(this->_curr_items.fetch());
			if (exact > 0) this->_curr_items.add(exact);
			swap_scanned = true;
			swap_exact = exact;
			this->_count_exact = true;
			__atomic_store_n(&this->_dc_exact, 1, __ATOMIC_RELEASE);
			log_notice("curr_items: counts from the snapshot: %llu live key(s), no scan", (unsigned long long)exact);
		} else {
			uint64_t exact = 0;
			this->_install_stage("count");
			this->_dc_scans.incr();
			swap_scanned = this->_count_live_keys(exact);
			this->_curr_items.sub(this->_curr_items.fetch());
			if (swap_scanned && exact > 0) this->_curr_items.add(exact);
			swap_exact = swap_scanned ? exact : 0;
			this->_count_exact = swap_scanned;
			__atomic_store_n(&this->_dc_exact, swap_scanned ? 1 : 0, __ATOMIC_RELEASE);
			if (!swap_scanned) {
				log_warning("snapshot install: the exact key scan failed -> count 0, not exact; no count record at close", 0);
			} else {
				log_notice("curr_items: snapshot install scanned every key: %llu live key(s)", (unsigned long long)exact);
			}
		}

		this->_clear_header_cache();
		// The DB was replaced wholesale by a verified checkpoint, so a
		// corruption latch set against the OLD db (e.g. a corrupt incoming
		// batch during a preceding WAL-sync attempt) no longer describes
		// this storage. Leaving it set kept healthy reseeded slaves paging
		// rocksdb_corrupted=1 (observed live on wg-dev after the rc34 roll).
		this->_corrupted = false;
		this->incr_snapshot_bootstrap();
		// a different copy (the source's checkpoint carries the SOURCE's
		// identity key): mint this copy's own (a seed minted it inside the
		// restore batch, with its receipt)
		if (!seed) {
			this->new_copy_identity("snapshot swap");
		} else {
			if (!this->_staging) {
				struct stat pst;
				if (::stat((this->_data_dir + "/copy.partial").c_str(), &pst) == 0) {
					this->clear_copy_partial("a different copy replaced the partially changed one");
				}
			}
			pthread_rwlock_wrlock(&this->_mutex_generations);
			this->_copy_identity_consistent = true;
			pthread_rwlock_unlock(&this->_mutex_generations);
			log_notice("copy identity: %s (seed)", seed_succ.c_str());
		}
		// the receiver's own counter, from its own scan, now that the copy's identity is settled
		if (swap_scanned && this->durable_count_armed()) {
			this->_dc_install(swap_exact, "snapshot swap");
		}
		log_notice("snapshot bootstrap complete (seq=%llu, master_id=%s)",
			(unsigned long long)checkpoint_seq, this->get_master_id().c_str());
		r = 0;
	} while (false);

	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

bool storage_rocksdb::parse_partition_binding(const string& b, std::map<string, string>& out) {
	out.clear();
	string::size_type at = 0;
	bool first = true;
	while (at < b.size()) {
		string::size_type sp = b.find(' ', at);
		const string tok = b.substr(at, sp == string::npos ? string::npos : sp - at);
		at = sp == string::npos ? b.size() : sp + 1;
		if (tok.empty()) {
			return false;
		}
		if (first) {
			if (tok != "v1") {
				return false;
			}
			first = false;
			continue;
		}
		string::size_type eq = tok.find('=');
		if (eq == string::npos || eq == 0 || eq + 1 >= tok.size() || out.count(tok.substr(0, eq)) > 0) {
			return false;
		}
		out[tok.substr(0, eq)] = tok.substr(eq + 1);
	}
	static const char* const need[] = { "partition", "partitions", "size", "hash", "resolver", "hint", "virtual" };
	for (size_t i = 0; i < sizeof(need) / sizeof(need[0]); i++) {
		if (out.count(need[i]) == 0) {
			return false;
		}
	}
	return !first && out.size() == sizeof(need) / sizeof(need[0]);
}

// _db is replaced under the whole-DB write lock (copy switch, snapshot swap,
// quarantine): every access here holds the read lock (review of 3b5f2b4)
string storage_rocksdb::get_partition_binding() {
	string v;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool ok = this->_db != NULL && this->_db->Get(this->_read_options, kPartitionBindingKey, &v).ok();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok ? v : string("");
}

bool storage_rocksdb::is_restored_unverified() {
	string v;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool r = false;
	if (this->_db != NULL) {
		rocksdb::Status st = this->_db->Get(this->_read_options, kRestoredUnverifiedKey, &v);
		// an unreadable flag is NOT "verified": treated as set
		r = st.ok() ? v == "1" : !st.IsNotFound();
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

/**
 *	Restore provenance (restore-isolated 5). A copy put in place by a restore
 *	(RESTORED marker, `__flare_restored_unverified`) serves as a master only of
 *	the partition, under the routing rule (partition-size, hash, resolver,
 *	hint, virtual), its binding names; a restored copy without a binding (a
 *	backup taken before bindings, or not by flared) cannot be verified and is
 *	refused. The partition COUNT is not compared: flared's count of the map's
 *	Active partitions is not a stable fact (Prepare partitions are not in it;
 *	review of 3b5f2b4) — whether a backup taken at another count may be
 *	restored is a separate decision.
 *	A LIVE (not restored) copy is never refused here: its partition is the
 *	operator's decision (history, rebuilds); its binding is just (re)recorded
 *	from the map, so that its checkpoints carry where their data belongs.
 *	Returns 0 allowed (recorded), 1 refused (`why`), -1 unreadable/unwritable.
 */
int storage_rocksdb::check_partition_binding(const string& want, bool as_master, string& why) {
	std::map<string, string> w;
	if (!parse_partition_binding(want, w)) {
		why = "the assigned binding is malformed [" + want + "]";
		return -1;
	}
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = 0;
	do {
		if (this->_db == NULL) {
			why = "the DB is closed";
			r = -1;
			break;
		}
		string cur;
		rocksdb::Status cs = this->_db->Get(this->_read_options, kPartitionBindingKey, &cur);
		if (!cs.ok() && !cs.IsNotFound()) {
			why = "the partition binding could not be read: " + cs.ToString();
			r = -1;
			break;
		}
		string flag;
		rocksdb::Status fs = this->_db->Get(this->_read_options, kRestoredUnverifiedKey, &flag);
		if (!fs.ok() && !fs.IsNotFound()) {
			why = "the restored-copy flag could not be read: " + fs.ToString();
			r = -1;
			break;
		}
		const bool restored = fs.ok() && flag == "1";
		const bool bound = cs.ok() && !cur.empty();
		rocksdb::WriteOptions wo;
		wo.sync = true;
		if (restored) {
			std::map<string, string> c;
			if (!bound) {
				why = "a RESTORED copy without a partition binding (a backup taken before partition bindings): its partition and routing layout cannot be verified";
				r = 1;
				break;
			}
			if (!parse_partition_binding(cur, c)) {
				why = "a RESTORED copy with a malformed partition binding [" + cur + "]";
				r = 1;
				break;
			}
			static const char* const rule[] = { "partition", "size", "hash", "resolver", "hint", "virtual" };
			for (size_t i = 0; i < sizeof(rule) / sizeof(rule[0]) && r == 0; i++) {
				if (c[rule[i]] != w[rule[i]]) {
					why = string("a RESTORED copy bound to [") + cur + "] is assigned [" + want + "]: " + rule[i] + " differs (another partition or routing layout)";
					r = 1;
				}
			}
			if (r != 0 || !as_master) {
				break;
			}
			// verified as the master of its own partition: no longer a restored
			// copy; the binding follows the map from now on
			rocksdb::WriteBatch vb;
			vb.Delete(kRestoredUnverifiedKey);
			vb.Put(kPartitionBindingKey, want);
			rocksdb::Status ds = this->_db->Write(wo, &vb);
			if (!ds.ok()) {
				why = "the restored-copy flag could not be cleared: " + ds.ToString();
				r = -1;
				break;
			}
			log_notice("restored copy VERIFIED as the master of its own partition and routing rule [%s]", cur.c_str());
			break;
		}
		if (!bound || cur != want) {
			if (this->_persist_generation(kPartitionBindingKey, want) < 0) {
				why = "the partition binding could not be recorded";
				r = -1;
				break;
			}
			log_notice("partition binding recorded [%s]%s%s%s", want.c_str(), bound ? " (was [" : "", bound ? cur.c_str() : "", bound ? "])" : "");
		}
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::checkpoint_binding(const string& dir, string& binding, bool& restored_unverified) {
#ifdef HAVE_LIBROCKSDB
	binding.clear();
	restored_unverified = false;
	rocksdb::DB* db = NULL;
	rocksdb::Options opt;
	opt.create_if_missing = false;
	vector<rocksdb::ColumnFamilyHandle*> cf_handles;
	rocksdb::Status s = open_read_only_all_cfs(opt, dir, &db, cf_handles);
	if (!s.ok()) {
		log_err("checkpoint_binding: OpenForReadOnly(%s) failed: %s", dir.c_str(), s.ToString().c_str());
		return -1;
	}
	rocksdb::ReadOptions ro;
	string v;
	rocksdb::Status bs = db->Get(ro, kPartitionBindingKey, &v);
	int r = 0;
	if (bs.ok()) {
		binding = v;
	} else if (!bs.IsNotFound()) {
		log_err("checkpoint_binding: binding unreadable in %s: %s", dir.c_str(), bs.ToString().c_str());
		r = -1;
	}
	string f;
	rocksdb::Status fs = db->Get(ro, kRestoredUnverifiedKey, &f);
	if (fs.ok()) {
		restored_unverified = f == "1";
	} else if (!fs.IsNotFound()) {
		r = -1;
	}
	close_read_only(db, cf_handles);
	return r;
#else
	(void)dir; (void)binding; (void)restored_unverified;
	return -1;
#endif
}

int storage_rocksdb::analyze_checkpoint(const string& dir, FILE* out) {
#ifdef HAVE_LIBROCKSDB
	// Read-only open: no writes, no master-id minting, no counter seeding — the
	// checkpoint (typically an S3 backup copy) is left byte-identical. Reading
	// blob-indexed values does NOT require enable_blob_files; RocksDB
	// dereferences blob files transparently on read.
	rocksdb::DB* db = NULL;
	rocksdb::Options opt;
	opt.create_if_missing = false;
	vector<rocksdb::ColumnFamilyHandle*> cf_handles;
	rocksdb::Status s = open_read_only_all_cfs(opt, dir, &db, cf_handles);
	if (!s.ok()) {
		log_err("analyze_checkpoint: OpenForReadOnly(%s) failed: %s", dir.c_str(), s.ToString().c_str());
		return -1;
	}

	rocksdb::ReadOptions ro;
	ro.fill_cache = false;  // one-pass scan must not thrash the block cache
	rocksdb::Iterator* it = db->NewIterator(ro);
	if (it == NULL) {
		close_read_only(db, cf_handles);
		return -1;
	}

	time_t now = time(NULL);
	uint64_t count = 0, expired = 0, no_expire = 0, total_bytes = 0;
	fprintf(out, "key,expire,ttl,size\n");
	for (it->SeekToFirst(); it->Valid(); it->Next()) {
		const string k = it->key().ToString();
		if (is_reserved_key(k)) {
			continue;  // replication metadata keys are invisible to readers
		}
		rocksdb::Slice v = it->value();
		entry e;
		if (this->_unserialize_header(reinterpret_cast<const uint8_t*>(v.data()),
				static_cast<int>(v.size()), e) < 0) {
			continue;  // short/malformed value
		}
		long long ttl;
		if (e.expire == 0) {
			ttl = -1;  // no expiry
			no_expire++;
		} else {
			ttl = static_cast<long long>(e.expire) - static_cast<long long>(now);
			if (e.expire <= now) {
				expired++;  // logically expired but not yet reaped
			}
		}
		// Keys may legally contain commas, so quote. (Embedded double-quotes in
		// keys are vanishingly rare — not escaped; note it if it ever matters.)
		fprintf(out, "\"%s\",%lld,%lld,%llu\n",
			k.c_str(), static_cast<long long>(e.expire), ttl,
			static_cast<unsigned long long>(e.size));
		count++;
		total_bytes += e.size;
	}

	rocksdb::Status its = it->status();
	delete it;
	close_read_only(db, cf_handles);
	if (!its.ok()) {
		log_err("analyze_checkpoint: iteration error: %s", its.ToString().c_str());
		return -1;
	}
	fprintf(stderr,
		"analyze_checkpoint: keys=%llu expired_unreaped=%llu no_expire=%llu total_value_bytes=%llu\n",
		static_cast<unsigned long long>(count),
		static_cast<unsigned long long>(expired),
		static_cast<unsigned long long>(no_expire),
		static_cast<unsigned long long>(total_bytes));
	return 0;
#else
	(void)dir; (void)out;
	log_warning("analyze_checkpoint requested but RocksDB not compiled in", 0);
	return -1;
#endif
}

int storage_rocksdb::dump_checkpoint(const string& dir, FILE* out) {
#ifdef HAVE_LIBROCKSDB
	// OFFLINE capture decoder for verification V (scripts/flare_verify_copy.py):
	// opens a checkpoint (e.g. one received from `repl_snapshot`) READ-ONLY and
	// writes every non-reserved key in the `dump` framing —
	//   VALUE <key> <flag> <size> <version> <expire>\r\n<size bytes>\r\n ... END\r\n
	// — keys AND values from the same point in time, in RocksDB key order.
	// Unlike `dump` on a live master it reaps nothing, takes no iteration slot
	// and no lock (it never touches a server). Expired-but-unreaped keys are
	// INCLUDED with their absolute expire (the comparator judges them). No
	// partition filter: every key the copy holds is written. A value whose
	// size disagrees with its header is a FAILURE (exit 1, no END): a capture
	// must never look complete when it is not.
	rocksdb::DB* db = NULL;
	rocksdb::Options opt;
	opt.create_if_missing = false;
	vector<rocksdb::ColumnFamilyHandle*> cf_handles;
	rocksdb::Status s = open_read_only_all_cfs(opt, dir, &db, cf_handles);
	if (!s.ok()) {
		log_err("dump_checkpoint: OpenForReadOnly(%s) failed: %s", dir.c_str(), s.ToString().c_str());
		return -1;
	}
	rocksdb::ReadOptions ro;
	ro.fill_cache = false;
	rocksdb::Iterator* it = db->NewIterator(ro);
	if (it == NULL) {
		close_read_only(db, cf_handles);
		return -1;
	}
	uint64_t count = 0;
	int rc = 0;
	for (it->SeekToFirst(); it->Valid(); it->Next()) {
		const string k = it->key().ToString();
		if (is_reserved_key(k)) {
			continue;
		}
		rocksdb::Slice v = it->value();
		entry e;
		if (this->_unserialize_header(reinterpret_cast<const uint8_t*>(v.data()),
				static_cast<int>(v.size()), e) < 0
				|| v.size() != static_cast<size_t>(entry::header_size) + e.size) {
			log_err("dump_checkpoint: malformed value (key length=%zu, value length=%zu)", k.size(), v.size());
			rc = -1;
			break;
		}
		fprintf(out, "VALUE %s %u %llu %llu %ld\r\n", k.c_str(), e.flag,
			static_cast<unsigned long long>(e.size), static_cast<unsigned long long>(e.version),
			static_cast<long>(e.expire));
		if (e.size > 0 && fwrite(v.data() + entry::header_size, 1, e.size, out) != e.size) {
			rc = -1;
			break;
		}
		fputs("\r\n", out);
		count++;
	}
	rocksdb::Status its = it->status();
	rocksdb::SequenceNumber seq = db->GetLatestSequenceNumber();
	delete it;
	close_read_only(db, cf_handles);
	if (rc < 0 || !its.ok()) {
		log_err("dump_checkpoint: iteration failed: %s", its.ToString().c_str());
		return -1;
	}
	fputs("END\r\n", out);
	if (fflush(out) != 0) {
		return -1;
	}
	fprintf(stderr, "dump_checkpoint: keys=%llu seq=%llu\n",
		static_cast<unsigned long long>(count), static_cast<unsigned long long>(seq));
	return 0;
#else
	(void)dir; (void)out;
	log_warning("dump_checkpoint requested but RocksDB not compiled in", 0);
	return -1;
#endif
}

bool storage_rocksdb::_note_write_status(const rocksdb::Status& status, const char* where) {
	if (status.ok()) {
		return true;
	}
	if (status.IsCorruption()) {
		this->_corruption_detected.incr();
		if (!this->_corrupted) {
			// Log loudly ONCE per poison episode (a corrupt DB rejects every
			// subsequent write, so unguarded logging would flood).
			log_err("STORAGE CORRUPTION detected at %s: %s -> latching corrupted (a SLAVE self-heals via hard_reset on its next reconstruction; a MASTER needs operator attention)",
				where, status.ToString().c_str());
		}
		this->_corrupted = true;
	}
	return false;
}

int storage_rocksdb::verify_integrity() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = 0;
	if (this->_db != NULL) {
		rocksdb::Status s = this->_db->VerifyChecksum();
		if (!s.ok()) {
			this->_corruption_detected.incr();
			if (!this->_corrupted) {
				log_err("STORAGE CORRUPTION found by periodic verify: %s -> latching corrupted", s.ToString().c_str());
			}
			this->_corrupted = true;
			r = -1;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

void storage_rocksdb::_prune_named_backups(int keep) {
	// Keep only the newest `keep` named backups under <data_dir>/backups/.
	// Names are timestamp-prefixed, so lexical order == chronological order
	// and the oldest sort first.
	const string backups_dir = this->_data_dir + "/backups";
	vector<string> names;
	DIR* d = opendir(backups_dir.c_str());
	if (d == NULL) {
		return;
	}
	struct dirent* ent;
	while ((ent = readdir(d)) != NULL) {
		string n = ent->d_name;
		if (n == "." || n == "..") {
			continue;
		}
		struct stat st;
		string child = backups_dir + "/" + n;
		if (lstat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
			names.push_back(n);
		}
	}
	closedir(d);
	if (keep < 0) {
		keep = 0;
	}
	if (static_cast<int>(names.size()) <= keep) {
		return;
	}
	sort(names.begin(), names.end());
	int to_remove = static_cast<int>(names.size()) - keep;
	for (int i = 0; i < to_remove; i++) {
		string victim = backups_dir + "/" + names[i];
		if (remove_tree(victim) == 0) {
			log_notice("pruned old backup %s", victim.c_str());
		} else {
			log_warning("failed to fully prune old backup %s", victim.c_str());
		}
	}
}

int storage_rocksdb::_emergency_reopen_empty(const char* who) {
	if (this->_refuse_if_switch_unresolved(who)) {
		return -1;
	}
	// Last-ditch recovery for a failed reopen (typically ENOSPC on a full
	// data dir — observed live: hourly backup checkpoints hardlink-pinned
	// compacted-away SSTs until a tmpfs hit 100%, and the post-crash reopen
	// left _db NULL, turning every subsequent op into a SIGSEGV). Free
	// everything redundant we own — the unopenable DB dir and every local
	// backup checkpoint (tier-2 object storage holds the history; a local
	// checkpoint is worthless if flared cannot even open a DB) — and try
	// once more to come up EMPTY. Caller holds the wholelock in write mode
	// and _db is NULL. Returns 0 when serving again on an empty DB.
	remove_tree(this->_data_path);
	this->_prune_named_backups(0);
	rocksdb::Status status = this->_open_db(this->_data_path);
	if (!status.ok()) {
		log_err("%s: emergency empty reopen failed too (%s) — DB handle stays closed; ops fail cleanly and self-heal keeps retrying", who, status.ToString().c_str());
		this->_db = NULL;
		this->_corrupted = true;   // engage the slave self-heal retry loop
		return -1;
	}
	this->_curr_items.sub(this->_curr_items.fetch());
	this->_count_exact = false;
	this->_dc_seed_empty("emergency reopen on an empty copy");
	this->_clear_header_cache();
	this->_corrupted = false;
	log_err("%s: reopen failed but recovered on an EMPTY DB (local backups pruned to free space); reconstruction must reseed", who);
	return 0;
}

int storage_rocksdb::hard_reset() {
	if (this->_refuse_if_switch_unresolved("hard_reset")) {
		return -1;
	}
	// In-process Case-A: discard the (corrupt) local DB entirely and reopen
	// empty. Same teardown/reopen as swap_in_snapshot, minus the staging
	// swap — reconstruction reseeds the data afterwards. The caller guarantees
	// this is not the last good copy (slave / reconstructing node only).
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		if (this->_db != NULL) {
			this->_close_db();
		}
		if (remove_tree(this->_data_path) != 0) {
			log_err("hard_reset: failed to remove data dir [%s] -> reopen may still fail", this->_data_path.c_str());
		}
		rocksdb::Status status = this->_open_db(this->_data_path);
		if (!status.ok()) {
			log_err("hard_reset: reopen failed: %s", status.ToString().c_str());
			this->_db = NULL;
			if (this->_emergency_reopen_empty("hard_reset") != 0) {
				break;
			}
		}
		// Empty DB: reset the live-key counter and clear the corruption latch.
		this->_curr_items.sub(this->_curr_items.fetch());
		this->_count_exact = false;
		this->_clear_header_cache();
		this->_corrupted = false;
		this->_hard_reset.incr();
		this->new_copy_identity("reset to an empty copy");
		this->_dc_seed_empty("hard_reset");
		// The local copy was replaced: deliveries and streams issued against
		// the previous copy must be refused (design §3.1). hard_reset reopens
		// the handle directly, so establish the generations here. The DB is
		// empty, so _load_or_init_generations() MINTS both — a fresh identity
		// per reset, which is what makes a repeated hard reset distinguishable
		// (a counter would return to the same value every time). Its history
		// is gone too, so the source epoch is new as well.
		if (this->_load_or_init_generations() < 0) {
			log_err("hard_reset: could not establish replication generations; replication stays UNAVAILABLE on this node", 0);
		}
		// A fresh empty DB has no lineage; repl_last_lsn is 0, so the next
		// reconstruction takes the clean full/snapshot reseed path.
		log_notice("hard_reset: wiped and reopened empty DB [%s]; reconstruction will reseed", this->_data_path.c_str());
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::quarantine_reset(string& moved_to) {
	moved_to.clear();
	if (this->_refuse_if_switch_unresolved("quarantine_reset")) {
		return -1;
	}
	// design §6: ONE generation. Another quarantine already here: stop and
	// notify; nothing is moved or deleted (its removal needs an approval).
	{
		DIR* d = opendir(this->_data_dir.c_str());
		if (d != NULL) {
			struct dirent* e;
			string found;
			while ((e = readdir(d)) != NULL) {
				const string n = e->d_name;
				if (n.compare(0, 11, "quarantine-") == 0) {
					found = n;
					break;
				}
			}
			closedir(d);
			if (!found.empty()) {
				this->set_rebuild_blocked("quarantine_full");
				log_err("CRITICAL: rebuild_blocked=quarantine_full — a quarantined copy [%s] is already kept (one generation); the corrupt copy is NOT moved and NOTHING is deleted (operator action / approval needed)", found.c_str());
				return -1;
			}
		}
	}
	this->_wholelock_wrlock_copy_change();
	int r = -1;
	do {
		string cid = this->get_copy_id();
		if (cid.empty()) {
			ostringstream u;
			u << "unknown-" << time(NULL) << "-" << getpid();
			cid = u.str();
		}
		// 1. the marker FIRST, durable: from here on, whatever is live after a
		//    crash is treated as the post-quarantine copy (not a healthy one)
		if (copy_fs::write_file_durable(this->_data_dir, kQuarantineMarkerFile, "corrupt=" + cid + "\n") < 0) {
			log_err("quarantine_reset: could not write the quarantine marker -> NOTHING moved", 0);
			break;
		}
		moved_to = this->_data_dir + "/quarantine-" + cid;
		if (this->_db != NULL) {
			this->_close_db();
		}
		// 2. the corrupt copy moves aside (never deleted)
		if (copy_fs::rename_durable(this->_data_dir, this->_data_path, moved_to) < 0) {
			const int e = errno;
			log_err("quarantine_reset: could not move the corrupt DB [%s] aside to [%s]: %s -> NOTHING deleted; reopening it as it is",
				this->_data_path.c_str(), moved_to.c_str(), strerror(e));
			rocksdb::Status reopen = this->_open_db(this->_data_path);
			if (!reopen.ok()) {
				log_err("quarantine_reset: reopening the corrupt DB failed too: %s (the node stays unusable; operator action needed)", reopen.ToString().c_str());
				this->_db = NULL;
			} else {
				this->_dc_reopen_same();		// the same copy again: its counter keeps being maintained
			}
			moved_to.clear();
			break;
		}
		// 3. a new empty copy
		rocksdb::Status status = this->_open_db(this->_data_path);
		if (!status.ok()) {
			log_err("quarantine_reset: reopen of an empty DB failed: %s", status.ToString().c_str());
			this->_db = NULL;
			if (this->_emergency_reopen_empty("quarantine_reset") != 0) {
				break;
			}
		}
		this->_curr_items.sub(this->_curr_items.fetch());
		this->_count_exact = false;
		this->_clear_header_cache();
		this->_corrupted = false;
		this->_hard_reset.incr();
		this->new_copy_identity("reset to an empty copy after quarantine");
		this->_dc_seed_empty("quarantine_reset");
		if (this->_load_or_init_generations() < 0) {
			log_err("quarantine_reset: could not establish replication generations; replication stays UNAVAILABLE on this node", 0);
		}
		// the marker names the empty copy too: it stays "post-quarantine"
		// until a verified rebuild replaces it
		copy_fs::write_file_durable(this->_data_dir, kQuarantineMarkerFile, "corrupt=" + cid + "\nempty=" + this->get_copy_id() + "\n");
		this->_quarantined = true;
		log_warning("quarantine_reset: the corrupt DB was MOVED ASIDE to [%s] (kept, not deleted) and an empty copy %s opened; it is NOT a healthy copy (stats rocksdb_quarantined=1: no reads, not promotable, not a repair source) until a verified rebuild replaces it",
			moved_to.c_str(), this->get_copy_id().c_str());
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

namespace {
	// lines "<request id> <state>" of the approvals record; the LAST state wins
	string approval_state(const string& text, const string& request_id) {
		string state;
		string::size_type at = 0;
		while (at < text.size()) {
			string::size_type nl = text.find('\n', at);
			const string line = text.substr(at, nl == string::npos ? string::npos : nl - at);
			at = nl == string::npos ? text.size() : nl + 1;
			const string::size_type sp = line.find(' ');
			if (sp != string::npos && line.compare(0, sp, request_id) == 0 && sp == request_id.size()) {
				state = line.substr(sp + 1);
			}
		}
		return state;
	}

	int append_durable(const string& path, const string& line) {
		FILE* f = fopen(path.c_str(), "a");
		if (f == NULL) return -1;
		const bool ok = fputs(line.c_str(), f) >= 0 && fflush(f) == 0 && fsync(fileno(f)) == 0;
		fclose(f);
		return ok ? 0 : -1;
	}
}

int storage_rocksdb::discard_copy(const string& request_id, const string& operation, const string& copy_id,
		bool may_discard_live, string& result, discard_commit_gate* gate) {
	result.clear();
	if (request_id.empty() || request_id.size() > 128 || request_id.find_first_of(" \t\r\n") != string::npos
			|| copy_id.empty() || copy_id.find_first_of(" \t\r\n/") != string::npos) {
		result = "refused:malformed";
		return 0;
	}
	if (operation != "discard-retained" && operation != "discard-quarantine" && operation != "discard-before-copy") {
		result = "refused:unknown_operation";
		return 0;
	}
	const string ledger = this->_data_dir + "/" + kApprovalsFile;
	string text;
	string lerr;
	if (copy_fs::read_small_file_status(ledger, text, &lerr) == copy_fs::file_error) {
		// the one-shot record cannot be read: an approval could run twice
		log_err("copy_discard refused: the approvals ledger could not be read (%s)", lerr.c_str());
		result = "refused:ledger_unreadable";
		return 0;
	}
	{
		const string prev = approval_state(text, request_id);
		if (!prev.empty()) {
			result = "already:" + prev;		// one-shot: never executed twice
			return 0;
		}
	}
	// what is named must be exactly what is here, and a healthy copy
	string target;
	if (operation == "discard-retained") {
		const vector<string> rs = this->list_retained();
		for (size_t i = 0; i < rs.size(); i++) {
			const string dir = this->_data_dir + "/" + copy_fs::kRetainedPrefix + rs[i];
			if (copy_fs::read_copy_id(dir) == copy_id) target = dir;
		}
	} else if (operation == "discard-quarantine") {
		const string dir = this->_data_dir + "/quarantine-" + copy_id;
		if (copy_fs::dir_exists(dir)) target = dir;
	} else {
		if (!may_discard_live) {
			result = "refused:live_copy_of_a_master_or_serving_node";
		} else if (!this->copy_identity_consistent()) {
			result = "refused:identity_inconsistent";
		} else if (this->get_copy_id() != copy_id) {
			result = "refused:copy_changed";
		} else {
			target = this->_data_path;
		}
		if (!result.empty()) {
			append_durable(ledger, request_id + " " + result + "\n");
			return 0;
		}
	}
	if (target.empty()) {
		result = "refused:no_such_copy";
		append_durable(ledger, request_id + " " + result + "\n");
		return 0;
	}
	// recorded BEFORE anything is deleted
	if (append_durable(ledger, request_id + " started\n") < 0) {
		result = "refused:approval_record_unwritable";
		return 0;
	}
	int r = -1;
	if (operation == "discard-before-copy") {
		// the marker BEFORE the wipe: a crash in between finishes the wipe at
		// open, and the emptied copy is never promotable until a verified copy
		// is switched in. The gate's last check and the marker are one step:
		// nothing that makes the grant stale gets in between.
		if (gate != NULL) {
			gate->hold();
		}
		string refused;
		if (gate != NULL) {
			refused = gate->recheck();
		}
		if (refused.empty() && this->is_switch_unresolved()) {
			refused = "switch_unresolved";
		}
		if (refused.empty() && (!this->copy_identity_consistent() || this->get_copy_id() != copy_id)) {
			refused = this->copy_identity_consistent() ? "copy_changed" : "identity_inconsistent";
		}
		if (!refused.empty()) {
			if (gate != NULL) {
				gate->release();
			}
			result = "refused:" + refused;
			append_durable(ledger, request_id + " " + result + "\n");
			log_warning("copy discard %s refused at its commit point (%s): nothing was deleted", request_id.c_str(), refused.c_str());
			return 0;
		}
		const int m = copy_fs::write_file_durable(this->_data_dir, kDiscardedMarkerFile, "old=" + copy_id + "\n");
		if (gate != NULL) {
			gate->release();
		}
		if (m < 0) {
			result = "failed";
			append_durable(ledger, request_id + " " + result + "\n");
			log_err("copy discard %s: the discarded-copy marker could not be written; nothing was deleted", request_id.c_str());
			return 0;
		}
		r = this->hard_reset();
	} else {
		r = copy_fs::remove_tree_path(target);
		copy_fs::fsync_dir(this->_data_dir);
		if (r == 0 && operation == "discard-quarantine" && this->get_rebuild_blocked() == "quarantine_full") {
			this->set_rebuild_blocked("");
		}
	}
	result = r == 0 ? "applied" : "failed";
	append_durable(ledger, request_id + " " + result + "\n");
	log_warning("APPROVED copy discard %s: %s of copy %s (%s) -> %s", request_id.c_str(), operation.c_str(), copy_id.c_str(), target.c_str(), result.c_str());
	return 0;
}

bool storage_rocksdb::snapshot_tail_pending() {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	const bool b = this->_snapshot_tail_pending;
	pthread_rwlock_unlock(&this->_mutex_generations);
	return b;
}

int storage_rocksdb::complete_snapshot_tail() {
	const string pending = this->_restore_pending_path();
	if (unlink(pending.c_str()) != 0 && errno != ENOENT) {
		// still part-way: never reported whole with the sentinel in place
		log_err("snapshot tail applied but its sentinel [%s] could not be removed: %s -> the copy stays part-way and is rebuilt",
			pending.c_str(), util::strerror(errno));
		return -1;
	}
	copy_fs::fsync_dir(this->_data_dir);
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_snapshot_tail_pending = false;
	this->_tail_pred_copy.clear();
	this->_tail_pred_chain.clear();
	pthread_rwlock_unlock(&this->_mutex_generations);
	log_notice("snapshot tail applied: the pushed copy is whole", 0);
	return 0;
}

void storage_rocksdb::abandon_snapshot_tail(const char* why) {
	if (!this->snapshot_tail_pending()) {
		return;
	}
	// The swapped copy holds the source's checkpoint and an incomplete tail:
	// neither a copy of the source nor of what this node had. It is discarded
	// NOW (an empty copy, as before the push: the source falls back to the
	// dump / a later push re-seeds it). Until the discard has happened the copy
	// stays part-way (snapshot_tail_pending: no promotion, no read source,
	// copy_partial reported) and the sentinel makes the next start discard it.
	log_err("CRITICAL: the pushed snapshot was swapped in but its WAL tail failed (%s): discarding the part-way copy (it is never offered as a master, a source or a read binding)", why);
	string pred;
	string pred_chain;
	pthread_rwlock_rdlock(&this->_mutex_generations);
	pred = this->_tail_pred_copy;
	pred_chain = this->_tail_pred_chain;
	pthread_rwlock_unlock(&this->_mutex_generations);
	if (this->hard_reset() < 0) {
		log_err("CRITICAL: the part-way pushed copy could not be discarded: it stays marked part-way (not promotable) and is discarded at the next start", 0);
		return;
	}
	pthread_rwlock_wrlock(&this->_mutex_generations);
	this->_tail_pred_copy.clear();
	this->_tail_pred_chain.clear();
	pthread_rwlock_unlock(&this->_mutex_generations);
	// The discarded copy was never recorded anywhere (its seed receipt died
	// with it); the copy it REPLACED is gone too and the empty copy now takes
	// its place. Carry the replaced copy's chain on, ending with
	// "replaced -> empty copy": a later push that completes seeds from THIS
	// copy, and the receipt chain the operator walks from the recorded copy
	// then still reaches it. The link is only a step of that walk: the
	// operator follows a seed only when its LAST link ends at the copy's epoch
	// with reason "seed", so the empty copy itself is never adopted.
	if (!pred.empty()) {
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		const string chain = _append_bulk_chain(pred_chain, pred + " " + this->get_copy_id() + " " + this->get_source_epoch());
		const int r = this->_persist_generation(kBulkChainKey, chain);
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		if (r < 0) {
			log_err("CRITICAL: the receipt chain of the discarded pushed copy could not be recorded: a later push is not adopted by the operator until the partition is recovered by hand", 0);
		}
	}
}

namespace {
	struct tail_rewriter : public rocksdb::WriteBatch::Handler {
		rocksdb::WriteBatch* out;
		int64_t meta_cf_id;
		string bad;
		tail_rewriter(rocksdb::WriteBatch* o, int64_t m): out(o), meta_cf_id(m) {}
		bool is_meta(uint32_t cf) const { return cf != 0 && static_cast<int64_t>(cf) == this->meta_cf_id; }
		rocksdb::Status refuse(const string& what) {
			this->bad = what;
			return rocksdb::Status::NotSupported(what);
		}
		rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice& value) {
			if (cf == 0) {
				if (!storage_rocksdb::is_reserved_key(key.ToString())) {
					return this->out->Put(key, value);
				}
				return rocksdb::Status::OK();
			}
			return this->is_meta(cf) ? rocksdb::Status::OK() : this->refuse("put in an unknown column family");
		}
		rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& key) {
			if (cf == 0) {
				if (!storage_rocksdb::is_reserved_key(key.ToString())) {
					return this->out->Delete(key);
				}
				return rocksdb::Status::OK();
			}
			return this->is_meta(cf) ? rocksdb::Status::OK() : this->refuse("delete in an unknown column family");
		}
		rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& key) {
			return this->DeleteCF(cf, key);
		}
		rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) {
			// the source's counter Merge is dropped (the receiver writes its own
			// delta, design 5.5); any other Merge is refused
			if (live_count::is_counter_op(cf, key)) {
				return rocksdb::Status::OK();
			}
			return this->refuse("merge");
		}
		rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) {
			return this->refuse("range delete");
		}
		void LogData(const rocksdb::Slice&) {}
	};
}

int storage_rocksdb::rewrite_snapshot_tail_batch(const rocksdb::WriteBatch& in, rocksdb::WriteBatch& out, string& why) {
	pthread_rwlock_rdlock(&this->_mutex_generations);
	const int64_t meta_id = this->_inherited_meta_cf_id;
	pthread_rwlock_unlock(&this->_mutex_generations);
	out.Clear();
	tail_rewriter h(&out, meta_id);
	rocksdb::Status st = in.Iterate(&h);
	if (!st.ok()) {
		why = h.bad.empty() ? st.ToString() : h.bad;
		return -1;
	}
	// a counter-namespace operation that survived the rewrite fails the batch
	// (replication stops visibly) instead of being applied
	live_count::batch_scan left;
	st = live_count::scan_batch(out, &left);
	if (!st.ok() || left.counter_ops != 0 || left.other_merge != 0 || left.range_delete != 0) {
		why = "counter-namespace operation left after the snapshot tail rewrite";
		out.Clear();
		return -1;
	}
	return 0;
}

int storage_rocksdb::mark_copy_partial(const char* why) {
	if (copy_fs::write_file_durable(this->_data_dir, "copy.partial", string(why) + "\n") < 0) {
		return -1;
	}
	log_notice("copy marked PARTIAL (%s): not promotable until the change completes", why);
	return 0;
}

int storage_rocksdb::clear_copy_partial(const char* why) {
	const string p = this->_data_dir + "/copy.partial";
	if (unlink(p.c_str()) != 0 && errno != ENOENT) {
		log_err("could not remove the partial-copy marker [%s]: %s", p.c_str(), strerror(errno));
		return -1;
	}
	copy_fs::fsync_dir(this->_data_dir);
	log_notice("copy no longer partial (%s)", why);
	return 0;
}

bool storage_rocksdb::is_copy_partial() {
	if (this->snapshot_tail_pending()) {
		return true;		// swapped in, tail not applied: part-way (operator evidence reads this)
	}
	// absent only on ENOENT; a marker that cannot be checked counts as present
	// (fail closed: the copy is not offered as complete) (review P1)
	string err;
	const copy_fs::file_status st = copy_fs::stat_path_status(this->_data_dir + "/copy.partial", &err);
	if (st == copy_fs::file_error) {
		log_err("copy.partial could not be checked (%s): the copy is treated as part-way", err.c_str());
		return true;
	}
	return st == copy_fs::file_present;
}

bool storage_rocksdb::is_copy_discarded() {
	string err;
	const copy_fs::file_status st = copy_fs::stat_path_status(this->_data_dir + "/" + kDiscardedMarkerFile, &err);
	if (st == copy_fs::file_error) {
		log_err("copy.discarded could not be checked (%s): the copy is treated as discarded", err.c_str());
		return true;
	}
	return st == copy_fs::file_present;
}

int storage_rocksdb::_finish_interrupted_discard() {
	string text;
	string err;
	const copy_fs::file_status ms = copy_fs::read_small_file_status(this->_data_dir + "/" + kDiscardedMarkerFile, text, &err);
	if (ms == copy_fs::file_absent) {
		return 0;
	}
	if (ms == copy_fs::file_error) {
		log_err("copy.discarded could not be read (%s): the live copy is neither wiped nor served", err.c_str());
		return -1;
	}
	string old_id;
	const string::size_type e = text.find("old=");
	if (e != string::npos) {
		old_id = text.substr(e + 4);
		const string::size_type nl = old_id.find('\n');
		if (nl != string::npos) old_id.erase(nl);
	}
	if (!copy_fs::dir_exists(this->_data_path)) {
		return 0;		// already wiped; the marker stays until a verified copy is switched in
	}
	string cur;
	const copy_fs::file_status cs = copy_fs::read_small_file_status(this->_data_path + "/" + copy_fs::kCopyIdFile, cur, &err);
	if (cs == copy_fs::file_present && !cur.empty() && !old_id.empty() && cur != old_id) {
		return 0;		// the wipe finished: what is here is the empty copy opened after it
	}
	log_warning("copy discard INTERRUPTED (copy.discarded names %s, live COPY_ID [%s]): finishing the wipe before opening", old_id.c_str(), cs == copy_fs::file_present ? cur.c_str() : "(none)");
	if (remove_tree(this->_data_path) != 0 || copy_fs::dir_exists(this->_data_path)) {
		log_err("copy discard: the live directory [%s] could not be removed", this->_data_path.c_str());
		return -1;
	}
	copy_fs::fsync_dir(this->_data_dir);
	return 0;
}

bool storage_rocksdb::promotion_forbidden(string& why) {
	string sw;
	if (this->is_copy_discarded()) {
		why = "the copy was discarded and no verified copy has replaced it yet (copy.discarded)";
	} else if (this->switch_unresolved_snapshot(sw)) {
		why = "a copy switch is unresolved (" + sw + ")";
	} else if (this->is_rebuild_in_flight()) {
		why = "a copy is being rebuilt (transfer or switch in flight)";
	} else if (this->is_rebuild_parked()) {
		why = "a rebuild is parked part-way (its copy was never completed)";
	} else if (this->snapshot_tail_pending()) {
		why = "a pushed snapshot was swapped in but its WAL tail was never completely applied";
	} else if (this->is_copy_partial()) {
		why = "a merging dump left the copy part-way (copy.partial)";
	} else if (this->is_quarantined()) {
		why = "the empty copy left by a quarantine";
	} else if (!this->copy_identity_consistent()) {
		why = "copy identity records disagree";
	} else {
		return false;
	}
	return true;
}

bool storage_rocksdb::_quarantined_now() {
	string text;
	string err;
	const copy_fs::file_status ms = copy_fs::read_small_file_status(this->_data_dir + "/" + kQuarantineMarkerFile, text, &err);
	if (ms == copy_fs::file_absent) {
		return false;
	}
	if (ms == copy_fs::file_error) {
		// a marker that cannot be read is NOT "no quarantine" (review P1): the
		// copy is treated as quarantined (no read binding, not promotable, not
		// a source) until the marker can be read
		log_err("quarantine marker could not be read (%s): the copy is treated as quarantined", err.c_str());
		return true;
	}
	const string::size_type e = text.find("empty=");
	if (e == string::npos) {
		return true;		// a crash before the empty copy was recorded: whatever is live is that copy
	}
	string empty_id = text.substr(e + 6);
	const string::size_type nl = empty_id.find('\n');
	if (nl != string::npos) empty_id.erase(nl);
	return empty_id.empty() || empty_id == this->get_copy_id();
}

int storage_rocksdb::_clear_quarantine_marker(const char* why) {
	const string p = this->_data_dir + "/" + kQuarantineMarkerFile;
	if (unlink(p.c_str()) != 0 && errno != ENOENT) {
		log_err("could not remove the quarantine marker [%s]: %s", p.c_str(), strerror(errno));
		return -1;
	}
	copy_fs::fsync_dir(this->_data_dir);
	this->_quarantined = false;
	log_notice("quarantine marker removed: %s (the quarantined copy itself is kept)", why);
	return 0;
}

int storage_rocksdb::reap_expired(time_t now, uint32_t max_scan, const string& after_key,
		string& last_key, bool& more, uint32_t& scanned, uint32_t& reaped,
		vector<entry>* reaped_entries) {
	scanned = 0;
	reaped = 0;
	more = false;
	last_key = after_key;

	// Best-effort sweep over the live DB. We deliberately do NOT take a
	// long-lived snapshot (unlike iter_begin) so the caller can throttle a
	// full-keyspace scan across many chunks without pinning superversions and
	// blocking compaction from reclaiming space between chunks. A fresh
	// iterator per chunk sees a slightly newer view each time, which is fine:
	// reaping is idempotent and re-scanning a key is cheap.
	// The scan AND the deletes run under one hold of the whole-lock for read:
	// a copy switch closes and reopens the handle under it for write, so the
	// candidates are deleted from the copy they were read from. Released
	// between the two, a switch could install a copy holding the same key at
	// the same version but not expired, and the version-equal delete would
	// remove that valid entry (review of a8b9793). remove() takes the
	// whole-lock for read again: the lock has default (reader-preferring)
	// attributes, so the nested read lock does not wait on a queued switch.
	vector<entry> expired;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db == NULL) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return -1;
	}
	rocksdb::ReadOptions ro = this->_read_options;
	ro.fill_cache = false;                 // a full sweep must not thrash the block cache
	rocksdb::Iterator* it = this->_db->NewIterator(ro);
	if (it == NULL) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		log_err("reap_expired: NewIterator returned NULL", 0);
		return -1;
	}
	if (after_key.empty()) {
		it->SeekToFirst();
	} else {
		// Resume strictly after the previous chunk's last key.
		it->Seek(after_key);
		if (it->Valid() && it->key().ToString() == after_key) {
			it->Next();
		}
	}

	while (it->Valid()) {
		if (scanned >= max_scan) {
			more = true;                   // stopped on the budget, not end-of-keyspace
			break;
		}
		string key = it->key().ToString();
		last_key = key;
		scanned++;

		if (is_reserved_key(key)) {
			it->Next();
			continue;
		}

		rocksdb::Slice value = it->value();
		if (value.size() >= static_cast<size_t>(entry::header_size)) {
			entry hdr;
			const uint8_t* value_ptr = reinterpret_cast<const uint8_t*>(value.data());
			this->_unserialize_header(value_ptr, value.size(), hdr);
			if (hdr.expire > 0 && hdr.expire <= now) {
				entry del;
				del.key = key;
				del.version = hdr.version;
				expired.push_back(del);
			}
		}

		it->Next();
	}

	delete it;
	if (_test_hook_reap_scanned != NULL) {
		_test_hook_reap_scanned();
	}

	for (size_t i = 0; i < expired.size(); i++) {
		// Delete only if the version is unchanged since we read the header
		// (a concurrent set may have refreshed / un-expired the key).
		// remove() is a LOCAL storage write (it lands in this node's WAL,
		// which live slaves do NOT consume — WAL sync is reconstruction-
		// only); replication is the caller's job via reaped_entries.
		// remove() takes its own per-slot lock.
		entry del = expired[i];
		result r;
		// behavior_skip_timestamp: we already know it is expired and want
		// the delete to REPORT result_deleted. Without it, remove() treats
		// an expired entry as already-gone and returns result_not_found
		// (even though it deletes), which would under-count the reap.
		if (this->remove(del, r, behavior_skip_timestamp | behavior_version_equal) == 0
				&& r == result_deleted) {
			reaped++;
			this->_expire_reaped.incr();
			if (reaped_entries != NULL) {
				reaped_entries->push_back(del);   // key + the version we deleted at
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return 0;
}

int storage_rocksdb::iter_end() {
	log_debug("iter_end()", 0);

	if (!this->_iter && !this->_iter_snapshot) {
		log_warning("cursor is not initialized", 0);
		return -1;
	}

	if (this->_iter) {
		delete this->_iter;
		this->_iter = NULL;
	}

	if (this->_iter_snapshot) {
		this->_db->ReleaseSnapshot(this->_iter_snapshot);
		this->_iter_snapshot = NULL;
	}

	pthread_rwlock_unlock(&this->_mutex_wholelock);

	return 0;
}

uint32_t storage_rocksdb::count() {
	// O(1): incrementally-maintained live-key counter (see _curr_items in the
	// header). The previous implementation iterated the ENTIRE keyspace per
	// call — and `stats` calls this, and the exporter polls `stats`
	// periodically, so every scrape burned a full O(N) sweep and thrashed the
	// block cache.
	return static_cast<uint32_t>(this->_curr_items.fetch());
}

bool storage_rocksdb::blob_file_bytes(uint64_t& total, uint64_t& garbage) {
	total = garbage = 0;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool ok = this->_db != NULL
		&& this->_db->GetIntProperty("rocksdb.total-blob-file-size", &total)
		&& this->_db->GetIntProperty("rocksdb.live-blob-file-garbage-size", &garbage);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok;
}

// Sum of the live WAL files: *.log directly in the data directory (the archive
// is a subdirectory). One readdir and a stat per file, no DB mutex. Caller
// holds _mutex_wholelock (the DB is open).
bool storage_rocksdb::live_wal_size(uint64_t& bytes, uint64_t& files) const {
	bytes = files = 0;
	DIR* d = opendir(this->_data_path.c_str());
	if (d == NULL) return false;
	struct dirent* de;
	while ((de = readdir(d)) != NULL) {
		const string name = de->d_name;
		if (name.size() <= 4 || name.compare(name.size() - 4, 4, ".log") != 0) continue;
		struct stat st;
		if (stat((this->_data_path + "/" + name).c_str(), &st) != 0) continue;	// switched away meanwhile
		bytes += st.st_size;
		files++;
	}
	closedir(d);
	return true;
}

std::vector<std::pair<std::string, uint64_t> > storage_rocksdb::write_stall_stats() {
	std::vector<std::pair<std::string, uint64_t> > out;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db == NULL) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return out;
	}
	uint64_t v = 0;
	// DB-wide: stalled now, the rate writes are slowed to (0 = not delayed),
	// the time writers have spent stalled since open, and what the stall
	// waits on (compaction debt, running flushes / compactions)
	if (this->_db->GetIntProperty("rocksdb.is-write-stopped", &v)) out.push_back(make_pair("rocksdb_write_stopped", v));
	if (this->_db->GetIntProperty("rocksdb.actual-delayed-write-rate", &v)) out.push_back(make_pair("rocksdb_write_delayed_rate_bytes", v));
	std::map<std::string, std::string> m;
	if (this->_db->GetMapProperty("rocksdb.dbstats", &m)) {
		std::map<std::string, std::string>::const_iterator it = m.find("db.user_write_stall_micros");
		if (it != m.end()) out.push_back(make_pair("rocksdb_write_stall_micros_total", strtoull(it->second.c_str(), NULL, 10)));
	}
	if (this->_db->GetIntProperty("rocksdb.estimate-pending-compaction-bytes", &v)) out.push_back(make_pair("rocksdb_pending_compaction_bytes", v));
	if (this->_db->GetIntProperty("rocksdb.num-running-compactions", &v)) out.push_back(make_pair("rocksdb_running_compactions", v));
	if (this->_db->GetIntProperty("rocksdb.num-running-flushes", &v)) out.push_back(make_pair("rocksdb_running_flushes", v));
	// the live WAL actually on disk (the *.log files of the DB directory, not
	// the archive): max_total_wal_size only asks for a flush, so this can be
	// above it while a flush is slow or a family pins the WAL
	{
		uint64_t live_bytes = 0, live_files = 0;
		if (this->live_wal_size(live_bytes, live_files)) {
			out.push_back(make_pair("rocksdb_live_wal_bytes", live_bytes));
			out.push_back(make_pair("rocksdb_live_wal_files", live_files));
		}
	}
	struct cf_ref { const char* name; rocksdb::ColumnFamilyHandle* h; };
	const cf_ref cfs[] = {
		{ "default", this->_cf_default != NULL ? this->_cf_default : this->_db->DefaultColumnFamily() },
		{ "meta", this->_cf_meta },
		{ "count_marker", this->_cf_count_marker },
	};
	static const struct { const char* key; const char* stat; } causes[] = {
		{ "total-delays", "stall_delays_total" },
		{ "total-stops", "stall_stops_total" },
		{ "l0-file-count-limit-delays", "stall_l0_delays_total" },
		{ "l0-file-count-limit-stops", "stall_l0_stops_total" },
		{ "memtable-limit-delays", "stall_memtable_delays_total" },
		{ "memtable-limit-stops", "stall_memtable_stops_total" },
		{ "pending-compaction-bytes-delays", "stall_compaction_delays_total" },
		{ "pending-compaction-bytes-stops", "stall_compaction_stops_total" },
	};
	for (size_t i = 0; i < sizeof(cfs) / sizeof(cfs[0]); i++) {
		rocksdb::ColumnFamilyHandle* h = cfs[i].h;
		if (h == NULL) continue;
		const string pre = string("rocksdb_cf_") + cfs[i].name + "_";
		std::string l0;	// a string property (the level is a suffix), not an integer one
		if (this->_db->GetProperty(h, "rocksdb.num-files-at-level0", &l0)) out.push_back(make_pair(pre + "l0_files", strtoull(l0.c_str(), NULL, 10)));
		std::map<std::string, std::string> sm;
		if (this->_db->GetMapProperty(h, "rocksdb.cf-write-stall-stats", &sm)) {
			for (size_t c = 0; c < sizeof(causes) / sizeof(causes[0]); c++) {
				std::map<std::string, std::string>::const_iterator it = sm.find(causes[c].key);
				if (it != sm.end()) out.push_back(make_pair(pre + causes[c].stat, strtoull(it->second.c_str(), NULL, 10)));
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return out;
}

int storage_rocksdb::blob_gc_compact_step(double min_ratio, uint64_t min_garbage_bytes, int min_free_percent, bool hold_options) {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db == NULL || this->_corrupted || !this->_blob_gc) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return 0;
	}
	uint64_t total = 0, garbage = 0;
	if (!this->_db->GetIntProperty("rocksdb.total-blob-file-size", &total)
			|| !this->_db->GetIntProperty("rocksdb.live-blob-file-garbage-size", &garbage)) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		this->_blob_gc_compact_errors.incr();
		return -1;
	}
	if (total == 0 || garbage < min_garbage_bytes
			|| static_cast<double>(garbage) < min_ratio * static_cast<double>(total)) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return 0;
	}
	std::string pick_name;
	int pick_level = -1;
	uint64_t pick_oldest = 0;
	uint64_t need = 0;
	if (!this->_blob_gc_pick(pick_name, pick_level, pick_oldest, need)) {
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		return 0;
	}
	if (this->_blob_gc_step_need_for_test >= 0) {
		need = static_cast<uint64_t>(this->_blob_gc_step_need_for_test);
	}
	pthread_mutex_lock(&this->_mutex_blob_gc_last_error);
	this->_blob_gc_last_need = need;
	pthread_mutex_unlock(&this->_mutex_blob_gc_last_error);
	if (min_free_percent > 0) {
		// The step writes its output before the files it replaces go, and a
		// local backup checkpoint may keep those until the next backup, so
		// count none of them as freed: the step starts only if, after
		// writing its largest possible output (need, from the pick) and a
		// margin, min_free_percent of the data dir is still free. Free space
		// as a rebuild sees it (on tmpfs, also the memory cgroup's
		// headroom); a data dir it cannot read counts as full.
		int64_t avail = this->_blob_gc_space_avail_for_test;
		uint64_t capacity = this->_blob_gc_space_capacity_for_test;
		if (avail < 0) {
			avail = this->rebuild_space_available();
			capacity = this->get_data_dir_capacity_bytes();
		}
		const double margin = static_cast<double>(need) / 10.0 + static_cast<double>(blob_gc_step_margin_bytes);
		if (avail < 0 || capacity == 0
				|| (static_cast<double>(avail) - static_cast<double>(need) - margin) * 100.0
					< static_cast<double>(min_free_percent) * static_cast<double>(capacity)) {
			pthread_rwlock_unlock(&this->_mutex_wholelock);
			this->_blob_gc_low_space.incr();
			log_info("blob GC compaction: %s (L%d) may write %llu bytes (+%.0f margin) with %lld of %llu bytes free under the data dir, which would leave less than rocksdb-blob-compact-min-free-percent %d; trying again at the next check",
				pick_name.c_str(), pick_level, (unsigned long long)need, margin, (long long)avail, (unsigned long long)capacity, min_free_percent);
			return 3;
		}
	}
	// CompactFiles on that one file into its own level: no file of another
	// level joins (CompactRange would take every file overlapping the range
	// level by level, so a wide upper-level file can pull in much of the
	// bottom level). CompactFiles takes the blob GC age cutoff from the
	// column family's options, so it is 1.0 (every blob the file references
	// is rewritten) for this call only. With every blob file inside the
	// cutoff, RocksDB's own forced GC would mark the SSTs of the oldest batch
	// and compact them alongside, so the force threshold is 1.0 (off) for the
	// same call; an automatic compaction that starts meanwhile relocates all
	// its blobs, which costs work, not data. Both go back afterwards.
	//
	// SetOptions is not free for the writers: RocksDB 8.3.2 persists the
	// OPTIONS file inside the write thread (DBImpl::WriteOptionsFile enters
	// it unbatched), so every set waits for the file's writes, its fsyncs
	// and the directory's, twice per step (measured: sets stop for as long as
	// the call, which is some fsyncs; a CompactFiles of the same step stops
	// none). A pass therefore sets the two options once, with its first
	// step (hold_options), and puts them back once, with blob_gc_pass_end;
	// the steps in between find them set. A step without hold_options, with
	// no pass open, sets and restores them itself.
	const bool pass_open = __atomic_load_n(&this->_blob_gc_pass_open, __ATOMIC_ACQUIRE);
	rocksdb::Status st;
	if (!pass_open) {
		this->_blob_gc_set_options.incr();
		st = this->_db->SetOptions(this->_cf_default,
			{{"blob_garbage_collection_force_threshold", "1.0"},
			 {"blob_garbage_collection_age_cutoff", "1.0"}});
		if (st.ok() && hold_options) {
			__atomic_store_n(&this->_blob_gc_pass_open, true, __ATOMIC_RELEASE);
		}
	}
	bool restored = true;
	if (st.ok()) {
		rocksdb::CompactionOptions co;
		co.compression = this->_options.compression;
		if (this->_blob_gc_abort_once_for_test) {
			this->_blob_gc_abort_once_for_test = false;
			st = this->_blob_gc_ioerror_for_test
				? rocksdb::Status::IOError("test: compaction failed")
				: rocksdb::Status::Aborted("test: another compaction in the way");
		} else {
			st = this->_db->CompactFiles(co, this->_cf_default, {pick_name}, pick_level);
		}
		// held by a pass: the pass puts them back (blob_gc_pass_end)
		if (!__atomic_load_n(&this->_blob_gc_pass_open, __ATOMIC_ACQUIRE)) {
			rocksdb::Status rs = this->_blob_gc_restore_options();
			if (!rs.ok()) {
				restored = false;
				if (st.ok()) {
					st = rs;
				}
			}
		}
		// A compaction RocksDB runs on its own can be in the way between the
		// pick and CompactFiles: it holds the picked SST or an overlapping
		// one, or writes the same level in an overlapping range (all
		// Status::Aborted in RocksDB 8.9 CompactFiles), or it has already
		// compacted the SST away (InvalidArgument: does not exist). Nothing
		// was done and nothing is wrong: the step answers busy and the pass
		// tries again after its pause. Seen as a step answering -1 in
		// test_blob_gc_compact_step_reclaims_garbage_gc_left (nix-linux
		// 44906184820).
		if (!st.ok() && restored
				&& (st.IsAborted() || (st.IsInvalidArgument() && this->_blob_gc_pick_taken(pick_name)))) {
			pthread_rwlock_unlock(&this->_mutex_wholelock);
			this->_blob_gc_busy.incr();
			log_info("blob GC compaction: %s (L%d) is in the way of another compaction (%s); trying again later",
				pick_name.c_str(), pick_level, st.ToString().c_str());
			return 2;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	if (!st.ok()) {
		log_warning("blob GC compaction of %s (L%d, oldest blob file %llu) failed: %s",
			pick_name.c_str(), pick_level, (unsigned long long)pick_oldest, st.ToString().c_str());
		pthread_mutex_lock(&this->_mutex_blob_gc_last_error);
		this->_blob_gc_last_error = pick_name + ": " + st.ToString();
		pthread_mutex_unlock(&this->_mutex_blob_gc_last_error);
		this->_blob_gc_compact_errors.incr();
		return -1;
	}
	this->_blob_gc_compactions.incr();
	log_debug("blob GC compaction: %s (L%d, oldest blob file %llu); garbage %llu of %llu blob bytes before",
		pick_name.c_str(), pick_level, (unsigned long long)pick_oldest,
		(unsigned long long)garbage, (unsigned long long)total);
	return 1;
}

// the two options a step sets, back to the column family's own values
rocksdb::Status storage_rocksdb::_blob_gc_restore_options() {
	char cutoff[32], force[32];
	snprintf(cutoff, sizeof(cutoff), "%g", this->_options.blob_garbage_collection_age_cutoff);
	snprintf(force, sizeof(force), "%g", this->_options.blob_garbage_collection_force_threshold);
	this->_blob_gc_set_options.incr();
	rocksdb::Status rs = this->_db->SetOptions(this->_cf_default,
		{{"blob_garbage_collection_age_cutoff", cutoff},
		 {"blob_garbage_collection_force_threshold", force}});
	if (!rs.ok()) {
		log_err("blob GC compaction: restoring blob_garbage_collection_age_cutoff %s / force_threshold %s failed: %s",
			cutoff, force, rs.ToString().c_str());
	}
	return rs;
}

bool storage_rocksdb::blob_gc_pass_end() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	bool ok = true;
	if (__atomic_load_n(&this->_blob_gc_pass_open, __ATOMIC_ACQUIRE)) {
		if (this->_db == NULL) {
			__atomic_store_n(&this->_blob_gc_pass_open, false, __ATOMIC_RELEASE);
		} else if (this->_blob_gc_restore_options().ok()) {
			__atomic_store_n(&this->_blob_gc_pass_open, false, __ATOMIC_RELEASE);
		} else {
			// still held: the next call tries again
			ok = false;
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return ok;
}

// The SST (L1 and below) whose oldest blob reference is the oldest and that
// no compaction holds: compacting it rewrites that reference, so the next
// step picks another SST and the steps go round every SST that points into
// a blob file. L0 is left to the automatic compactions that take it down.
bool storage_rocksdb::_blob_gc_pick(std::string& name, int& level_out, uint64_t& oldest, uint64_t& need) {
	rocksdb::ColumnFamilyMetaData meta;
	this->_db->GetColumnFamilyMetaData(this->_cf_default, &meta);
	level_out = -1;
	uint64_t sst_size = 0;
	for (const rocksdb::LevelMetaData& level : meta.levels) {
		if (level.level == 0) {
			continue;
		}
		for (const rocksdb::SstFileMetaData& f : level.files) {
			if (f.oldest_blob_file_number == 0 || f.being_compacted) {
				continue;
			}
			if (level_out < 0 || f.oldest_blob_file_number < oldest) {
				name = f.relative_filename;
				level_out = level.level;
				oldest = f.oldest_blob_file_number;
				sst_size = f.size;
			}
		}
	}
	if (level_out < 0) {
		return false;
	}
	// The most the step can write: the SST again, and every live value of
	// every blob file it may reference. RocksDB records only the oldest blob
	// file an SST references, so every blob file from that one on counts,
	// with its garbage taken out (the step drops garbage, it does not copy
	// it). Values other SSTs reference are counted too: an upper bound.
	need = sst_size;
	for (const rocksdb::BlobMetaData& b : meta.blob_files) {
		if (b.blob_file_number >= oldest) {
			need += b.blob_file_size > b.garbage_blob_bytes ? b.blob_file_size - b.garbage_blob_bytes : 0;
		}
	}
	return true;
}

// true when the SST is gone or a compaction holds it now
bool storage_rocksdb::_blob_gc_pick_taken(const std::string& name) {
	rocksdb::ColumnFamilyMetaData meta;
	this->_db->GetColumnFamilyMetaData(this->_cf_default, &meta);
	for (const rocksdb::LevelMetaData& level : meta.levels) {
		for (const rocksdb::SstFileMetaData& f : level.files) {
			if (f.relative_filename == name) {
				return f.being_compacted;
			}
		}
	}
	return true;
}

int storage_rocksdb::blob_referencing_ssts() {
	int n = 0;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db != NULL) {
		rocksdb::ColumnFamilyMetaData meta;
		this->_db->GetColumnFamilyMetaData(this->_cf_default, &meta);
		for (const rocksdb::LevelMetaData& level : meta.levels) {
			for (const rocksdb::SstFileMetaData& f : level.files) {
				if (level.level > 0 && f.oldest_blob_file_number != 0) {
					n++;
				}
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return n;
}

std::vector<std::string> storage_rocksdb::sst_files_for_test() {
	std::vector<std::string> names;
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db != NULL) {
		rocksdb::ColumnFamilyMetaData meta;
		this->_db->GetColumnFamilyMetaData(this->_cf_default, &meta);
		for (const rocksdb::LevelMetaData& level : meta.levels) {
			for (const rocksdb::SstFileMetaData& f : level.files) {
				if (level.level > 0) {
					names.push_back(f.relative_filename);
				}
			}
		}
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	std::sort(names.begin(), names.end());
	return names;
}

int storage_rocksdb::compact_for_test() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db != NULL) {
		rocksdb::CompactRangeOptions o;
		o.bottommost_level_compaction = rocksdb::BottommostLevelCompaction::kForce;
		r = (this->_db->Flush(rocksdb::FlushOptions()).ok()
			&& this->_db->CompactRange(o, NULL, NULL).ok()) ? 0 : -1;
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::flush_for_test() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const int r = (this->_db != NULL && this->_db->Flush(rocksdb::FlushOptions()).ok()) ? 0 : -1;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

// {{{ durable live-key count, stage S1: marker family and the purge proof
bool storage_rocksdb::has_count_marker() {
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const bool r = this->_cf_count_marker != NULL;
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

int storage_rocksdb::_dc_create_marker_locked(int required_cap) {
	if (required_cap < 1 || required_cap > 999 || this->_db == NULL) {
		return -1;
	}
	if (this->_cf_count_marker == NULL) {
		rocksdb::ColumnFamilyHandle* cf = NULL;
		rocksdb::Status cs = this->_db->CreateColumnFamily(
			rocksdb::ColumnFamilyOptions(this->_options), live_count::kMarkerCfName, &cf);
		if (!cs.ok()) {
			log_err("failed to create the count marker column family: %s", cs.ToString().c_str());
			return -1;
		}
		this->_cf_count_marker = cf;
	}
	// the capability a reader needs, durable before the caller may emit
	rocksdb::WriteOptions wo;
	wo.sync = true;
	rocksdb::Status ps = this->_db->Put(wo, this->_cf_count_marker, live_count::kMarkerCapKey,
		boost::lexical_cast<string>(required_cap));
	if (!ps.ok()) {
		log_err("failed to record the count marker capability: %s", ps.ToString().c_str());
		return -1;
	}
	return 0;
}

int storage_rocksdb::create_count_marker(int required_cap) {
	pthread_rwlock_wrlock(&this->_mutex_wholelock);
	const int r = this->_dc_create_marker_locked(required_cap);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return r;
}

void (*storage_rocksdb::_test_hook_purge_before_proof)(storage_rocksdb*) = NULL;

int storage_rocksdb::purge_count_namespace_and_prove(string& proof) {
	pthread_rwlock_wrlock(&this->_mutex_wholelock);
	int r = -1;
	std::ostringstream rep;
	do {
		if (this->_db == NULL) {
			rep << "error=closed";
			break;
		}
		// 1. one batch per chunk deletes the whole counter namespace (shards and state)
		const string prefix = live_count::kCounterPrefix;
		size_t deleted = 0;
		{
			rocksdb::ReadOptions ro;
			ro.fill_cache = false;
			std::unique_ptr<rocksdb::Iterator> it(this->_db->NewIterator(ro, this->_cf_default));
			rocksdb::WriteBatch wb;
			rocksdb::WriteOptions wo;
			wo.sync = true;
			for (it->Seek(prefix); it->Valid() && live_count::is_counter_key(it->key().ToString()); it->Next()) {
				wb.Delete(this->_cf_default, it->key());
				deleted++;
				if (wb.Count() >= 1000) {
					if (!this->_db->Write(wo, &wb).ok()) {
						rep << "error=delete";
						break;
					}
					wb.Clear();
				}
			}
			if (!it->status().ok()) {
				rep << "error=scan (" << it->status().ToString() << ")";
				break;
			}
			if (wb.Count() > 0 && !this->_db->Write(wo, &wb).ok()) {
				rep << "error=delete";
				break;
			}
		}
		rep << "deleted=" << deleted;
		// 2. every memtable out of the WAL (the WAL that recovery would replay holds no Merge afterwards)
		rocksdb::FlushOptions fo;
		fo.wait = true;
		vector<rocksdb::ColumnFamilyHandle*> cfs;
		cfs.push_back(this->_cf_default);
		if (this->_cf_meta != NULL) {
			cfs.push_back(this->_cf_meta);
		}
		if (this->_cf_count_marker != NULL) {
			cfs.push_back(this->_cf_count_marker);
		}
		bool ok = true;
		for (size_t i = 0; i < cfs.size() && ok; i++) {
			ok = this->_db->Flush(fo, cfs[i]).ok();
		}
		ok = ok && this->_db->FlushWAL(true).ok();
		// 3. forced bottommost compaction: the operands and tombstones fold away
		rocksdb::CompactRangeOptions co;
		co.bottommost_level_compaction = rocksdb::BottommostLevelCompaction::kForce;
		for (size_t i = 0; i < cfs.size() && ok; i++) {
			ok = this->_db->CompactRange(co, cfs[i], NULL, NULL).ok();
		}
		if (!ok) {
			rep << " error=flush_or_compaction";
			break;
		}
		if (_test_hook_purge_before_proof != NULL) {
			_test_hook_purge_before_proof(this);
		}
		// 4. PROOF (per node). Anything that cannot be established is a failure.
		uint64_t operands = 0;
		for (size_t i = 0; i < cfs.size(); i++) {
			rocksdb::TablePropertiesCollection props;
			rocksdb::Status ps = this->_db->GetPropertiesOfAllTables(cfs[i], &props);
			if (!ps.ok()) {
				rep << " error=sst_properties (" << ps.ToString() << ")";
				ok = false;
				break;
			}
			for (rocksdb::TablePropertiesCollection::const_iterator pi = props.begin(); pi != props.end(); ++pi) {
				operands += pi->second->num_merge_operands;
			}
		}
		if (!ok) {
			break;
		}
		rep << " sst_merge_operands=" << operands;
		uint64_t wal_merges = 0;
		{
			std::vector<std::unique_ptr<rocksdb::LogFile> > wals;
			rocksdb::Status ws = this->_db->GetSortedWalFiles(wals);
			if (!ws.ok()) {
				rep << " error=wal_list (" << ws.ToString() << ")";
				break;
			}
			uint64_t first_alive = 0;
			for (size_t i = 0; i < wals.size(); i++) {
				if (wals[i]->Type() == rocksdb::kAliveLogFile && (first_alive == 0 || wals[i]->StartSequence() < first_alive)) {
					first_alive = wals[i]->StartSequence();
				}
			}
			if (first_alive != 0) {
				std::unique_ptr<rocksdb::TransactionLogIterator> ti;
				rocksdb::Status us = this->_db->GetUpdatesSince(first_alive, &ti);
				if (!us.ok()) {
					rep << " error=wal_read (" << us.ToString() << ")";
					break;
				}
				for (; ti->Valid(); ti->Next()) {
					rocksdb::BatchResult br = ti->GetBatch();
					live_count::batch_scan sc;
					if (br.writeBatchPtr == NULL || !live_count::scan_batch(*br.writeBatchPtr, &sc).ok()) {
						rep << " error=wal_batch";
						ok = false;
						break;
					}
					wal_merges += sc.merges;
				}
				if (!ok || !ti->status().ok()) {
					if (ok) {
						rep << " error=wal_iter (" << ti->status().ToString() << ")";
					}
					ok = false;
					break;
				}
			}
		}
		if (!ok) {
			break;
		}
		rep << " wal_merge_records=" << wal_merges;
		uint64_t visible = 0;
		{
			rocksdb::ReadOptions ro;
			ro.fill_cache = false;
			std::unique_ptr<rocksdb::Iterator> it(this->_db->NewIterator(ro, this->_cf_default));
			for (it->Seek(prefix); it->Valid() && live_count::is_counter_key(it->key().ToString()); it->Next()) {
				visible++;
			}
			if (!it->status().ok()) {
				rep << " error=visible_scan (" << it->status().ToString() << ")";
				break;
			}
		}
		rep << " counter_keys_visible=" << visible;
		if (operands != 0 || wal_merges != 0 || visible != 0) {
			rep << " verdict=not_clean (the marker stays: dropping it first removes the only guard, E10f)";
			break;
		}
		const uint64_t seq = this->_db->GetLatestSequenceNumber();
		// 5. only now the marker family goes
		if (this->_cf_count_marker != NULL) {
			rocksdb::Status ds = this->_db->DropColumnFamily(this->_cf_count_marker);
			if (!ds.ok()) {
				rep << " error=drop (" << ds.ToString() << ")";
				break;
			}
			this->_db->DestroyColumnFamilyHandle(this->_cf_count_marker);
			this->_cf_count_marker = NULL;
			rep << " marker=dropped";
		} else {
			rep << " marker=absent";
		}
		rep << " seq=" << seq << " verdict=verified";
		if (copy_fs::write_file_durable(this->_data_dir, kCountPurgeVerifiedFile, rep.str() + "\n") < 0) {
			rep << " error=marker_file";
			break;
		}
		r = 0;
	} while (false);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	proof = rep.str();
	if (r != 0) {
		log_err("count namespace purge did not verify: %s", proof.c_str());
	} else {
		log_notice("count namespace purge verified: %s", proof.c_str());
	}
	return r;
}

int storage_rocksdb::merge_counter_for_test(const string& key, int64_t delta) {
	// no lock: the purge test hook calls it with the whole-lock held
	if (this->_db == NULL) {
		return -1;
	}
	return this->_db->Merge(this->_write_options, this->_cf_default, key, live_count::delta_operand(delta)).ok() ? 0 : -1;
}

bool storage_rocksdb::get_counter_raw_for_test(const string& key, string& value) {
	if (this->_db == NULL) {
		return false;
	}
	return this->_db->Get(rocksdb::ReadOptions(), this->_cf_default, key, &value).ok();
}
// }}}

uint64_t storage_rocksdb::size() {
	uint64_t size = 0;
	std::string value;

	// a copy switch closes the handle under the whole-lock for write
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	if (this->_db != NULL && this->_db->GetProperty("rocksdb.total-sst-files-size", &value)) {
		// Get approximate size from RocksDB property
		size = boost::lexical_cast<uint64_t>(value);
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);

	return size;
}

bool storage_rocksdb::is_capable(capability c) {
	// RocksDB doesn't support prefix search or list operations natively
	return false;
}

// WAL replication methods
uint64_t storage_rocksdb::get_latest_sequence_number() {
	// D6: callers are outside storage's own locks (stats, features, the WAL
	// server, promotion); a DB handle swap (snapshot swap, hard_reset,
	// truncate) holds the whole-lock for write, so read it under the
	// whole-lock to never touch a handle being replaced. Internal callers
	// (set/remove) read _db directly under their own locks.
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	uint64_t v = (this->_db == NULL) ? 0 : this->_db->GetLatestSequenceNumber();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

int storage_rocksdb::get_updates_since(uint64_t seq_number, vector<pair<uint64_t, rocksdb::WriteBatch>>& updates,
		uint64_t max_batches, uint64_t max_bytes, bool* more, uint64_t applied_through,
		uint64_t max_batch_bytes, wal_read_stats* stats, bool tail_reuse) {
	if (more != NULL) {
		*more = false;
	}
	// D6: hold the whole-lock for READ while the iterator lives, so a DB
	// handle swap (snapshot swap, hard_reset, truncate: whole-lock WRITE)
	// can never free the handle under it. Writers also take it for read,
	// so serving a follower does not block writes; the read is bounded by
	// max_batches/max_bytes. The lock is released on every return path
	// (the RAII guard), after the iterator is destroyed.
	struct wholelock_reader {
		pthread_rwlock_t* l;
		explicit wholelock_reader(pthread_rwlock_t* x) : l(x) { pthread_rwlock_rdlock(l); }
		~wholelock_reader() { pthread_rwlock_unlock(l); }
	} guard(&this->_mutex_wholelock);
	if (this->_db == NULL) {
		return -1;
	}
	return this->_get_updates_since_locked(seq_number, updates, max_batches, max_bytes, more, applied_through,
		max_batch_bytes, stats, tail_reuse && applied_through == seq_number && seq_number > 0);
}

// get_updates_since with the whole-lock held for read and _db set.
// reuse: try a kept tail iterator first (see get_updates_since).
int storage_rocksdb::_get_updates_since_locked(uint64_t seq_number, vector<pair<uint64_t, rocksdb::WriteBatch>>& updates,
		uint64_t max_batches, uint64_t max_bytes, bool* more, uint64_t applied_through,
		uint64_t max_batch_bytes, wal_read_stats* stats, bool reuse) {
	std::unique_ptr<rocksdb::TransactionLogIterator> iter;
	bool reused = false;
	if (reuse) {
		wal_tail kept;
		if (this->_wal_tail_take(seq_number, kept)) {
			reused = true;
			iter = std::move(kept.it);
			if (!kept.pending) {
				// it stood at the end of what it read: go on from there
				iter->Next();
			}
		}
	}
	if (!reused) {
		// Use RocksDB's GetUpdatesSince for WAL-based replication
		rocksdb::Status status = this->_db->GetUpdatesSince(seq_number, &iter);

		if (!status.ok()) {
			if (status.IsNotFound()) {
				log_warning("LSN %llu not found (purged from WAL)", seq_number);
				return ERR_LSN_PURGED;
			}
			log_err("GetUpdatesSince failed: %s", status.ToString().c_str());
			return ERR_LSN_INVALID;
		}
		if (reuse) {
			__atomic_add_fetch(&this->_wal_tail_fresh, 1, __ATOMIC_RELAXED);
		}
	}

	// the last sequence the iterator passed (returned or skipped) and whether it stands on a batch not taken
	uint64_t through = 0;
	bool pending = false;
	bool first_seen = false;
	bool mismatch = false;
	bool keep = true;
	uint64_t bytes = 0;
	// A kept iterator may stop short of the end of the log (its reader pauses
	// at the end of the part of the file it had read, and goes on at its next
	// step): what the log held when the read began is the target, and the
	// iterator is stepped on until it is reached (a few times at most).
	const uint64_t target = reused ? this->_db->GetLatestSequenceNumber() : 0;
	if (reused) {
		through = seq_number;
	}
	int stalled = 0;
	for (;;) {
	const uint64_t through_before = through;
	while (iter->Valid()) {
		if ((max_batches > 0 && updates.size() >= max_batches)
				|| (max_bytes > 0 && bytes >= max_bytes)) {
			// Stop READING, not just sending: the point of the bound is that
			// a far-behind reader cannot make us materialise its whole
			// backlog.
			if (more != NULL) {
				*more = true;
			}
			pending = through > 0;
			break;
		}
		rocksdb::BatchResult batch = iter->GetBatch();
		if (reused && !first_seen) {
			// a kept iterator goes on from the position it was asked for: its
			// first batch is the very next one, or it is not trusted
			first_seen = true;
			if (batch.sequence != applied_through + 1) {
				mismatch = true;
				break;
			}
		}
		// A batch whose last sequence is at or before applied_through is one
		// the reader already holds: skip it without spending the bounds on
		// it. pf-dev 2026-10-14: a 26.8 MB batch at the follower's position
		// filled its 4 MB slice by itself on every request, so nothing after
		// it was ever sent.
		if (applied_through > 0
				&& batch.sequence + batch.writeBatchPtr->Count() <= applied_through + 1) {
			through = batch.sequence + batch.writeBatchPtr->Count() - 1;
			iter->Next();
			continue;
		}
		// A batch that would carry the slice past max_bytes is left for the
		// next slice (MORE), unless the slice is empty: then it is sent alone,
		// whole, because a batch is never split and a reader could not pass
		// it otherwise. So a slice is at most max(max_bytes, one batch), not
		// max_bytes plus a batch.
		const uint64_t batch_bytes = batch.writeBatchPtr->Data().size();
		if (max_bytes > 0 && !updates.empty() && bytes + batch_bytes > max_bytes) {
			if (more != NULL) {
				*more = true;
			}
			// the iterator handed this batch over (GetBatch gives it up once):
			// it cannot give it again, so this iterator is not kept
			keep = false;
			break;
		}
		if (stats != NULL && bytes + batch_bytes > stats->peak_held_bytes) {
			stats->peak_held_bytes = bytes + batch_bytes;
		}
		if (max_batch_bytes > 0 && batch_bytes > max_batch_bytes) {
			log_warning("WAL batch at %llu is %llu bytes, over the ceiling %llu", (unsigned long long)batch.sequence,
				(unsigned long long)batch_bytes, (unsigned long long)max_batch_bytes);
			updates.clear();
			return ERR_BATCH_TOO_LARGE;
		}
		bytes += batch_bytes;
		// Take the batch the iterator materialised by move (it is ours: GetBatch
		// hands over its unique_ptr), so no second copy of it is made.
		const uint64_t batch_last = batch.sequence + batch.writeBatchPtr->Count() - 1;
		updates.push_back(std::make_pair(batch.sequence, std::move(*batch.writeBatchPtr)));
		through = batch_last;
		iter->Next();
	}
	// stepped on while each step brings something; two that bring nothing end it
	stalled = through == through_before ? stalled + 1 : 0;
	if (!(reused && !pending && !mismatch && through < target && stalled < 2
			&& (iter->status().ok() || iter->status().IsTryAgain()))) {
		break;
	}
	iter->Next();
	}

	// The loop also ends when the iterator cannot go on: a hole in the
	// retained WAL (a middle file purged) leaves it invalid with a status of
	// NotFound ("Gap in sequence numbers"), not at the end of the log. Reading
	// that as the end answered "nothing new, success" and the reader gave up
	// without knowing the range was lost. A lost range is a purged position,
	// at the start of the read and in the middle of it alike. In the middle
	// the slice is failed whole instead of returned short: the reader's next
	// request would only run into the same hole, and a caller that passes no
	// `more` (the snapshot push tail) could not tell a short slice from the
	// complete one. Nothing read is kept on this return path.
	if (reused) {
		// A kept iterator is only ever a shortcut: one that ended in an error,
		// or stopped short of what the log held when the read began (the WAL
		// switched files, and it holds the files it was made with), is not believed; the read
		// is made again with a fresh iterator, as without reuse.
		const bool bad = mismatch || !iter->Valid() && !iter->status().ok() && !iter->status().IsTryAgain();
		const bool stale = !pending && keep && !mismatch && through < target;
		if (bad || stale) {
			updates.clear();
			if (more != NULL) {
				*more = false;
			}
			if (stats != NULL) {
				stats->kept_bytes = 0;
			}
			iter.reset();
			return this->_get_updates_since_locked(seq_number, updates, max_batches, max_bytes, more, applied_through,
				max_batch_bytes, stats, false);
		}
		__atomic_add_fetch(&this->_wal_tail_reused, 1, __ATOMIC_RELAXED);
	}

	if (!iter->Valid()) {
		const rocksdb::Status end = iter->status();
		// TryAgain ("Create a new iterator to fetch the new tail") is how RocksDB
		// says the reader has reached the live tail while a writer is appending:
		// the log is complete up to here, what was read stands, and the next
		// request starts from the new tail. It is the normal end of a read under
		// a sustained write load, not a failure (wal-follow T1, 40327568).
		if (!end.ok() && !end.IsTryAgain()) {
			updates.clear();
			if (stats != NULL) {
				stats->kept_bytes = 0;
			}
			if (end.IsNotFound()) {
				log_warning("WAL read from %llu hit a gap (%s): the range is purged", seq_number, end.ToString().c_str());
				return ERR_LSN_PURGED;
			}
			log_err("WAL read from %llu failed: %s", seq_number, end.ToString().c_str());
			return ERR_LSN_INVALID;
		}
	}

	if (stats != NULL) {
		stats->kept_bytes = bytes;
	}
	if (reuse && keep && through > 0 && (pending || !iter->Valid())) {
		// keep the iterator for the next poll of this follower (a valid one that
		// is not pending cannot occur here: the loop only ends on a bound, an
		// invalid iterator or a return)
		wal_tail t;
		t.it = std::move(iter);
		t.through = through;
		t.pending = pending;
		this->_wal_tail_put(t);
	}
	return 0;
}

namespace {
uint64_t wal_tail_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
}

// take the kept iterator that stands at `through` (the caller owns it until it
// puts it back); idle ones are dropped here
bool storage_rocksdb::_wal_tail_take(uint64_t through, wal_tail& out) {
	const uint64_t now = wal_tail_now_ms();
	bool found = false;
	pthread_mutex_lock(&this->_mutex_wal_tails);
	for (size_t i = 0; i < this->_wal_tails.size();) {
		if (now > this->_wal_tails[i].used_ms + this->_wal_tail_idle_ms) {
			this->_wal_tails.erase(this->_wal_tails.begin() + i);
			continue;
		}
		if (!found && this->_wal_tails[i].through == through) {
			out.it = std::move(this->_wal_tails[i].it);
			out.through = this->_wal_tails[i].through;
			out.pending = this->_wal_tails[i].pending;
			this->_wal_tails.erase(this->_wal_tails.begin() + i);
			found = true;
			continue;
		}
		i++;
	}
	pthread_mutex_unlock(&this->_mutex_wal_tails);
	return found;
}

void storage_rocksdb::_wal_tail_put(wal_tail& t) {
	t.used_ms = wal_tail_now_ms();
	pthread_mutex_lock(&this->_mutex_wal_tails);
	if (this->_wal_tails.size() >= wal_tail_max) {
		this->_wal_tails.erase(this->_wal_tails.begin());	// the oldest
	}
	this->_wal_tails.push_back(std::move(t));
	pthread_mutex_unlock(&this->_mutex_wal_tails);
}

// release the kept iterators idle past the limit, whether or not a poll comes.
// Takes only _mutex_wal_tails (a leaf lock: no wholelock, no DB call), and an
// iterator a read is using is not in the list (take moved it out), so none is
// destroyed under a reader.
size_t storage_rocksdb::_wal_tail_sweep() {
	const uint64_t now = wal_tail_now_ms();
	size_t dropped = 0;
	pthread_mutex_lock(&this->_mutex_wal_tails);
	for (size_t i = 0; i < this->_wal_tails.size();) {
		if (now > this->_wal_tails[i].used_ms + this->_wal_tail_idle_ms) {
			this->_wal_tails.erase(this->_wal_tails.begin() + i);
			dropped++;
			continue;
		}
		i++;
	}
	pthread_mutex_unlock(&this->_mutex_wal_tails);
	return dropped;
}

void storage_rocksdb::_wal_tail_drop_all() {
	pthread_mutex_lock(&this->_mutex_wal_tails);
	this->_wal_tails.clear();
	pthread_mutex_unlock(&this->_mutex_wal_tails);
}

namespace {
// Computes the live-key delta a WriteBatch will cause, BEFORE it is applied:
// +1 for a Put creating a key, -1 for a Delete of an existing key, 0 for
// overwrites / deletes of absent keys / reserved replication-metadata keys.
// Same-key sequences inside one batch are simulated via the overlay so e.g.
// Put+Delete of a fresh key nets 0. Existence probes are memtable/bloom-cheap
// (replicated keys were just written on the master moments ago).
class curr_items_delta_handler : public rocksdb::WriteBatch::Handler {
public:
	rocksdb::DB* db;
	const rocksdb::ReadOptions* ro;
	std::map<std::string, bool> overlay;
	int64_t delta;

	bool inject_get_error;		// test seam: every DB read fails (IOError)

	curr_items_delta_handler(rocksdb::DB* db_, const rocksdb::ReadOptions* ro_, bool inject_get_error_ = false):
			db(db_), ro(ro_), delta(0), inject_get_error(inject_get_error_) {}

	// only the default (data) family holds live keys: a replication-metadata
	// row of the same key name is not an item (it moved curr_items before)
	rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) override {
		return cf == 0 ? this->_track(key.ToString(), true) : rocksdb::Status::OK();
	}
	rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		return cf == 0 ? this->_track(key.ToString(), false) : rocksdb::Status::OK();
	}
	rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		return this->DeleteCF(cf, key);
	}
	// flare never writes these; counting them is not defined, so the batch
	// is refused (the default handler would skip a default-family Merge)
	// (a counter-namespace Merge is not a live key: it is skipped here, and the
	// raw-batch paths have stripped it before this walk)
	rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) override {
		if (live_count::is_counter_op(cf, key)) {
			return rocksdb::Status::OK();
		}
		return rocksdb::Status::NotSupported("Merge in a replicated batch");
	}
	rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override {
		return rocksdb::Status::NotSupported("DeleteRange in a replicated batch");
	}

private:
	// only NotFound means absent; any other read failure stops the walk
	// (Iterate returns it) and the batch is refused before its Write
	rocksdb::Status _track(const std::string& k, bool present_after) {
		if (storage_rocksdb::is_reserved_key(k)) {
			return rocksdb::Status::OK();
		}
		bool present_before;
		std::map<std::string, bool>::iterator it = this->overlay.find(k);
		if (it != this->overlay.end()) {
			present_before = it->second;
		} else {
			std::string v;
			rocksdb::Status st = this->inject_get_error ? rocksdb::Status::IOError("injected (test)") : this->db->Get(*this->ro, k, &v);
			if (st.ok()) {
				present_before = true;
			} else if (st.IsNotFound()) {
				present_before = false;
			} else {
				return st;
			}
		}
		if (!present_before && present_after) {
			this->delta++;
		} else if (present_before && !present_after) {
			this->delta--;
		}
		this->overlay[k] = present_after;
		return rocksdb::Status::OK();
	}
};

// Live tombstone accounting for a raw replicated batch: only operations on
// the replication-metadata family count. The row each operation replaces
// comes from an earlier operation of the same batch (overlay) or the DB.
class tombstone_delta_handler : public rocksdb::WriteBatch::Handler {
public:
	rocksdb::DB* db;
	const rocksdb::ReadOptions* ro;
	rocksdb::ColumnFamilyHandle* meta;
	std::map<std::string, bool> overlay;	// key -> is a tombstone after this op
	int64_t delta;

	bool inject_get_error;		// test seam: every DB read fails (IOError)

	tombstone_delta_handler(rocksdb::DB* db_, const rocksdb::ReadOptions* ro_, rocksdb::ColumnFamilyHandle* meta_, bool inject_get_error_ = false):
			db(db_), ro(ro_), meta(meta_), delta(0), inject_get_error(inject_get_error_) {}

	rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice& value) override {
		if (this->meta != NULL && cf == this->meta->GetID()) {
			return this->_track(key.ToString(), value.size() >= 2 && value[value.size() - 2] == '|' && value[value.size() - 1] == '1');
		}
		return rocksdb::Status::OK();
	}
	rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		if (this->meta != NULL && cf == this->meta->GetID()) {
			return this->_track(key.ToString(), false);
		}
		return rocksdb::Status::OK();
	}
	rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		return this->DeleteCF(cf, key);
	}
	// see curr_items_delta_handler: refused, never silently uncounted
	rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) override {
		if (live_count::is_counter_op(cf, key)) {
			return rocksdb::Status::OK();
		}
		return rocksdb::Status::NotSupported("Merge in a replicated batch");
	}
	rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override {
		return rocksdb::Status::NotSupported("DeleteRange in a replicated batch");
	}

private:
	// only NotFound means "no row"; any other read failure stops the walk
	rocksdb::Status _track(const std::string& k, bool tomb_after) {
		bool tomb_before = false;
		std::map<std::string, bool>::iterator it = this->overlay.find(k);
		if (it != this->overlay.end()) {
			tomb_before = it->second;
		} else {
			std::string v;
			rocksdb::Status st = this->inject_get_error ? rocksdb::Status::IOError("injected (test)") : this->db->Get(*this->ro, this->meta, k, &v);
			if (st.ok()) {
				tomb_before = v.size() >= 2 && v[v.size() - 2] == '|' && v[v.size() - 1] == '1';
			} else if (!st.IsNotFound()) {
				return st;
			}
		}
		this->delta += (tomb_after ? 1 : 0) - (tomb_before ? 1 : 0);
		this->overlay[k] = tomb_after;
		return rocksdb::Status::OK();
	}
};
}	// anonymous namespace

namespace {
// The user keys a replicated batch writes (reserved keys included: they share
// the slot of their own key hash, never a user key's lock).
class batch_key_collector : public rocksdb::WriteBatch::Handler {
public:
	std::vector<std::string> keys;
	rocksdb::Status PutCF(uint32_t, const rocksdb::Slice& key, const rocksdb::Slice&) override { keys.push_back(key.ToString()); return rocksdb::Status::OK(); }
	rocksdb::Status DeleteCF(uint32_t, const rocksdb::Slice& key) override { keys.push_back(key.ToString()); return rocksdb::Status::OK(); }
	rocksdb::Status SingleDeleteCF(uint32_t, const rocksdb::Slice& key) override { keys.push_back(key.ToString()); return rocksdb::Status::OK(); }
};
}	// anonymous namespace

/**
 *	A replicated batch (WAL incremental sync, snapshot push catch-up) is applied
 *	under the SAME locks as set()/remove(): the whole-DB read lock and the slot
 *	locks of every key it writes, taken in index order (set() takes one slot,
 *	so no cycle). Without them a forwarded set() of the same key could run
 *	between the batch's existence check and its write: both counted the key
 *	(curr_items above the keys), and the batch touched _db while a copy switch
 *	could replace it. Returns the slot indices to release.
 */
std::vector<int> storage_rocksdb::_lock_batch_slots(const rocksdb::WriteBatch& batch) {
	batch_key_collector c;
	const_cast<rocksdb::WriteBatch&>(batch).Iterate(&c);
	std::vector<int> idx;
	for (size_t i = 0; i < c.keys.size(); i++) {
		storage::entry e;
		e.key = c.keys[i];
		idx.push_back(e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size);
	}
	std::sort(idx.begin(), idx.end());
	idx.erase(std::unique(idx.begin(), idx.end()), idx.end());
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	for (size_t i = 0; i < idx.size(); i++) {
		pthread_rwlock_wrlock(&this->_mutex_slot[idx[i]]);
	}
	return idx;
}

void storage_rocksdb::_unlock_batch_slots(const std::vector<int>& idx) {
	for (size_t i = idx.size(); i > 0; i--) {
		pthread_rwlock_unlock(&this->_mutex_slot[idx[i - 1]]);
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
}

namespace {
// TEST SEAM (FLARE_TEST_APPLY_PAUSE_FILE): a replicated batch stops between its
// existence check and its write while the file exists; "<file>.reached" says
// it got there (the concurrency test of apply_batch_with_lsn vs set()).
void test_apply_pause() {
	const char* f = getenv("FLARE_TEST_APPLY_PAUSE_FILE");
	if (f == NULL || f[0] == '\0') {
		return;
	}
	struct stat st;
	if (stat(f, &st) != 0) {
		return;
	}
	const std::string reached = std::string(f) + ".reached";
	FILE* r = fopen(reached.c_str(), "w");
	if (r != NULL) {
		fclose(r);
	}
	while (stat(f, &st) == 0) {
		usleep(10000);
	}
}
}	// anonymous namespace

// Both counts of a replicated batch, or the first failure: a read error
// (anything but NotFound), an operation that is not counted (Merge,
// DeleteRange, ...) or a batch that cannot be walked. Any failure refuses the
// batch BEFORE its Write, so a count is never advanced by a partial delta.
rocksdb::Status storage_rocksdb::_count_batch(const rocksdb::WriteBatch& batch, rocksdb::WriteBatch::Handler& h, rocksdb::WriteBatch::Handler& th) {
	rocksdb::Status st = const_cast<rocksdb::WriteBatch&>(batch).Iterate(&h);
	if (st.ok()) {
		st = const_cast<rocksdb::WriteBatch&>(batch).Iterate(&th);
	}
	return st;
}

/**
 *	Durable count S1, receive side (design 5.5): a batch this node did not build
 *	never imports counter state. `use` is the batch to apply: the original when
 *	it holds nothing of the namespace, else `stripped` (every counter operation
 *	removed by the one strip function). A Merge elsewhere or a DeleteRange is
 *	refused, as before. Called with the handles stable (under the batch's locks).
 */
rocksdb::Status storage_rocksdb::_strip_received_batch(const rocksdb::WriteBatch& batch, rocksdb::WriteBatch& stripped,
		const rocksdb::WriteBatch*& use, size_t& counter_ops, string& why) {
	use = &batch;
	counter_ops = 0;
	live_count::batch_scan sc;
	rocksdb::Status st = live_count::scan_batch(batch, &sc);
	if (!st.ok()) {
		why = st.ToString();
		return st;
	}
	if (sc.counter_ops == 0 && sc.other_merge == 0 && sc.range_delete == 0) {
		return rocksdb::Status::OK();
	}
	st = live_count::strip_batch(batch, &stripped, this->_cf_default, this->_cf_meta, &counter_ops, &why);
	if (st.ok()) {
		use = &stripped;
		this->_count_ops_stripped.add(counter_ops);
	}
	return st;
}

int storage_rocksdb::apply_batch(const rocksdb::WriteBatch& batch_in) {
	// the apply lock in read mode excludes the tombstone collection (which
	// holds it exclusively) between the delta handlers' reads and the write;
	// lock order _repl_apply_lock -> whole-DB -> slots
	pthread_rwlock_rdlock(&this->_repl_apply_lock);
	const std::vector<int> slots = this->_lock_batch_slots(batch_in);
	if (this->_db == NULL) {
		this->_unlock_batch_slots(slots);
		pthread_rwlock_unlock(&this->_repl_apply_lock);
		return -1;
	}
	rocksdb::WriteBatch stripped;
	const rocksdb::WriteBatch* use = &batch_in;
	{
		size_t n = 0;
		string why;
		const rocksdb::Status ss = this->_strip_received_batch(batch_in, stripped, use, n, why);
		if (!ss.ok()) {
			this->_unlock_batch_slots(slots);
			pthread_rwlock_unlock(&this->_repl_apply_lock);
			log_err("replicated batch refused before its write: %s", why.c_str());
			return -1;
		}
	}
	const rocksdb::WriteBatch& batch = *use;
	// O(1) curr_items bookkeeping for the replica path: replicated batches
	// bypass set()/remove(), so walk the batch for its live-key delta first.
	curr_items_delta_handler h(this->_db, &this->_read_options, this->_count_get_fail_for_test == 1);
	tombstone_delta_handler th(this->_db, &this->_read_options, this->_cf_meta, this->_count_get_fail_for_test == 2);
	const rocksdb::Status hs = this->_count_batch(batch, h, th);
	if (!hs.ok()) {
		this->_unlock_batch_slots(slots);
		pthread_rwlock_unlock(&this->_repl_apply_lock);
		log_err("replicated batch refused before its write: its counts cannot be computed (%s)", hs.ToString().c_str());
		return -1;
	}
	test_apply_pause();
	// WriteBatch is passed as const reference, but Write() needs non-const pointer
	rocksdb::WriteBatch* batch_ptr = const_cast<rocksdb::WriteBatch*>(&batch);
	// durable count: this node's OWN delta (computed from its own probes above) goes
	// in the same batch; the source's counter operations were stripped
	rocksdb::WriteBatch counted;
	if (h.delta != 0 && this->durable_count_on()) {
		counted = rocksdb::WriteBatch(batch.Data());
		if (!this->_dc_merge(counted, h.delta, "")) {
			this->_unlock_batch_slots(slots);
			pthread_rwlock_unlock(&this->_repl_apply_lock);
			log_err("replicated batch refused before its write: the counter delta could not be staged", 0);
			return -1;
		}
		batch_ptr = &counted;
	}
	rocksdb::Status status = this->_db->Write(this->_write_options, batch_ptr);
	if (!status.ok()) {
		this->_unlock_batch_slots(slots);
		pthread_rwlock_unlock(&this->_repl_apply_lock);
		log_err("WriteBatch apply failed: %s", status.ToString().c_str());
		return -1;
	}
	// counted after the successful write, inside the same locks
	if (h.delta > 0) {
		this->_curr_items.add(static_cast<uint64_t>(h.delta));
	} else if (h.delta < 0) {
		this->_curr_items.sub(static_cast<uint64_t>(-h.delta));
	}
	this->_tomb_add(th.delta, "replicated batch");
	this->_unlock_batch_slots(slots);
	pthread_rwlock_unlock(&this->_repl_apply_lock);
	return 0;
}

bool storage_rocksdb::validate_batch_rep(const rocksdb::WriteBatch& batch) {
	// Structural walk of the serialized rep WITHOUT applying anything.
	// Senders call this before putting a batch on the wire: a batch that is
	// already corrupt at read time (e.g. a torn read of the live WAL) would
	// otherwise CRC-match in transit and poison the receiver at Write().
	struct noop_handler : public rocksdb::WriteBatch::Handler {
		rocksdb::Status PutCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		rocksdb::Status DeleteCF(uint32_t, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		rocksdb::Status SingleDeleteCF(uint32_t, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		rocksdb::Status MergeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) { return rocksdb::Status::OK(); }
		void LogData(const rocksdb::Slice&) {}
	} h;
	return batch.Iterate(&h).ok();
}

// ===========================================================================
// COMMON APPLY RULE (SAF-10b, design §3.3 / §3.4 / §3.5 / §3.8)
//
// Both delivery paths reach storage through this section. Nothing here
// applies a raw WriteBatch: the WAL stream is DECODED into changes first, so
// a forwarded change and its WAL copy are compared by the same rule instead
// of one silently overwriting the other.
// ===========================================================================

int storage_rocksdb::_read_repl_meta(const string& key, repl_meta& out) {
	if (this->_db == NULL || this->_cf_meta == NULL) {
		return -1;
	}
	string value;
	rocksdb::Status st = this->_db->Get(this->_read_options, this->_cf_meta, key, &value);
	if (st.IsNotFound()) {
		return 1;
	}
	if (!st.ok()) {
		log_err("failed to read replication metadata for [%s]: %s", key.c_str(), st.ToString().c_str());
		return -1;
	}
	// "<epoch>|<label>|<deleted>" — the epoch is "<n>:<uuid>" and carries no
	// separator, so two splits from the right are unambiguous.
	string::size_type p2 = value.rfind('|');
	if (p2 == string::npos || p2 == 0) {
		log_err("malformed replication metadata for [%s]", key.c_str());
		return -1;
	}
	string::size_type p1 = value.rfind('|', p2 - 1);
	if (p1 == string::npos) {
		log_err("malformed replication metadata for [%s]", key.c_str());
		return -1;
	}
	try {
		out.epoch = value.substr(0, p1);
		out.label = boost::lexical_cast<uint64_t>(value.substr(p1 + 1, p2 - p1 - 1));
		out.deleted = (value.substr(p2 + 1) == "1");
	} catch (boost::bad_lexical_cast&) {
		log_err("unparseable replication metadata for [%s]", key.c_str());
		return -1;
	}
	return 0;
}

void storage_rocksdb::_stage_repl_meta(rocksdb::WriteBatch& batch, const string& key,
		const string& epoch, uint64_t label, bool deleted) {
	string value = epoch + "|" + boost::lexical_cast<string>(label) + "|" + (deleted ? "1" : "0");
	batch.Put(this->_cf_meta, key, value);
}

/**
 *	The rule, with no I/O so it can be reasoned about and tested directly.
 *
 *	Order of the tests matters:
 *	  1. the change must belong to the history this node is following;
 *	  2. a change at or below the applied position has already been fetched
 *	     from the WAL and decided — re-deciding it could only undo a later
 *	     decision, and this is what lets a tombstone be dropped once the
 *	     position passes the delete (§3.5);
 *	  3. otherwise compare against what this key already carries.
 *	Metadata that belongs to another epoch is treated as ABSENT rather than
 *	compared: labels from two histories are not comparable.
 */
storage_rocksdb::apply_outcome storage_rocksdb::_decide_change(const string& epoch,
		uint64_t label, bool have_meta, const repl_meta& current, uint64_t applied_cursor) {
	if (epoch.empty()) {
		return apply_refused_session;
	}
	const string local_epoch = this->get_source_epoch();
	if (local_epoch.empty() || local_epoch != epoch) {
		return apply_refused_session;
	}
	if (label <= applied_cursor) {
		return apply_refused_cursor;
	}
	if (have_meta && current.epoch == epoch && label <= current.label) {
		return apply_skipped_superseded;
	}
	return apply_applied;
}

/**
 *	Entry point for a forwarded change that arrived with an identity on the
 *	wire ("<epoch>/<label>"). Everything the rule needs travels with the
 *	change except the receiver incarnation, which the source cannot know: the
 *	protection against a delivery for a previous copy therefore rests on the
 *	epoch and on the applied position, both of which a restore resets (design
 *	§3.5), not on the incarnation for this path.
 */
int storage_rocksdb::apply_identified_change(const string& tag, entry& e, bool is_delete) {
	const string::size_type slash = tag.rfind('/');
	if (slash == string::npos || slash == 0 || slash + 1 >= tag.size()) {
		log_warning("malformed replication tag [%s] on a forwarded change (key=%s)", tag.c_str(), e.key.c_str());
		return identified_refused;
	}
	const string epoch = tag.substr(0, slash);
	uint64_t label = 0;
	try {
		label = boost::lexical_cast<uint64_t>(tag.substr(slash + 1));
	} catch (boost::bad_lexical_cast&) {
		log_warning("unparseable label in replication tag [%s] (key=%s)", tag.c_str(), e.key.c_str());
		return identified_refused;
	}
	if (label == 0) {
		return identified_refused;
	}

	const apply_outcome outcome = this->apply_forwarded_change(epoch, "", label, e, is_delete);
	switch (outcome) {
		case apply_applied:
			return identified_applied;
		case apply_skipped_superseded:
		case apply_refused_cursor:
			// Not an error: this copy already holds this change or a newer
			// one, so the source is not ahead of us and must not count a
			// drop — that would request a repair for nothing.
			return identified_skipped;
		case apply_refused_session: {
			// Another history on an ordinary key is the signature of a copy
			// being rebuilt (see identified_refused_history). An unavailable
			// local epoch or a reserved key is not.
			const string local_epoch = this->get_source_epoch();
			if (!is_reserved_key(e.key) && !local_epoch.empty() && local_epoch != epoch) {
				return identified_refused_history;
			}
			return identified_refused;
		}
		case apply_refused_incarnation:
			// We are not following this copy. The source must hear about
			// it: its retry and drop accounting are what surface the
			// divergence to the controller.
			return identified_refused;
		default:
			return identified_error;
	}
}

/**
 *	Forwarded delivery of one change (design §3.8: SHARED apply lock + the
 *	key's slot lock; the applied position is read inside that section, never
 *	carried over from before a queue wait or a retry).
 */
storage_rocksdb::apply_outcome storage_rocksdb::apply_forwarded_change(const string& source_epoch,
		const string& incarnation, uint64_t label, entry& e, bool is_delete) {
	if (is_reserved_key(e.key)) {
		return apply_refused_session;
	}
	const uint64_t fw0 = repl_now_us();
	pthread_rwlock_rdlock(&this->_repl_apply_lock);
	repl_atomic_max(&this->_repl_forward_lock_wait_us_max, repl_now_us() - fw0);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const int mutex_index = e.get_key_hash_value(hash_algorithm_murmur) % this->_mutex_slot_size;
	pthread_rwlock_wrlock(&this->_mutex_slot[mutex_index]);

	apply_outcome outcome = apply_error;
	do {
		// The DB handle is only valid while the whole-lock is held: a
		// snapshot swap, a hard reset or a close takes it in write mode and
		// destroys the handle. Check it here, never before.
		if (this->_db == NULL || this->_cf_meta == NULL) {
			break;
		}
		// A delivery issued against a copy this node no longer is must not
		// land on the new one (design §3.1). Read INSIDE the section for the
		// same reason the position is: the copy may have been replaced while
		// this change waited for a connection, a retry or a lock.
		const string local_incarnation = this->get_incarnation();
		if (local_incarnation.empty() || (!incarnation.empty() && incarnation != local_incarnation)) {
			outcome = apply_refused_incarnation;
			break;
		}
		repl_meta current;
		const int mr = this->_read_repl_meta(e.key, current);
		if (mr < 0) {
			break;
		}
		// Read INSIDE the critical section: the applier may have advanced it
		// while this change was waiting for a connection, a retry or a lock.
		const uint64_t cursor = this->_get_repl_last_lsn_locked();
		outcome = this->_decide_change(source_epoch, label, mr == 0, current, cursor);
		if (outcome != apply_applied) {
			break;
		}

		// Live-key accounting: probe BEFORE staging, under this key's slot
		// lock, so the count cannot drift from the key space (the forwarded
		// path used to write without touching it at all).
		bool existed = false;
		{
			string probe;
			existed = this->_db->Get(this->_read_options, this->_cf_default, e.key, &probe).ok();
		}

		rocksdb::WriteBatch batch;
		// durable count: the delta of this change in the same batch (`existed` was
		// decided above under this key's slot lock)
		if (!this->_dc_merge(batch, is_delete ? (existed ? -1 : 0) : (existed ? 0 : 1), e.key)) {
			outcome = apply_error;
			break;
		}
		if (is_delete) {
			batch.Delete(this->_cf_default, e.key);
		} else {
			uint8_t* p = new uint8_t[entry::header_size + e.size];
			this->_serialize_header(e, p);
			if (e.size > 0 && e.data.get() != NULL) {
				memcpy(p + entry::header_size, e.data.get(), e.size);
			}
			batch.Put(this->_cf_default, e.key,
				rocksdb::Slice(reinterpret_cast<char*>(p), entry::header_size + e.size));
			delete[] p;
		}
		// The tombstone IS the metadata row: a delete leaves the key's label
		// behind so an older change is refused by the per-key test until the
		// position passes it (§3.5).
		this->_stage_repl_meta(batch, e.key, source_epoch, label, is_delete);

		// Data and metadata in ONE write: they can never disagree.
		rocksdb::Status st = this->_db->Write(this->_write_options, &batch);
		if (!this->_note_write_status(st, "apply_forwarded_change")) {
			log_err("forwarded apply failed (key=%s, label=%llu): %s",
				e.key.c_str(), (unsigned long long)label, st.ToString().c_str());
			outcome = apply_error;
			break;
		}
		// The forwarded path does NOT advance the replication cursor
		// (design §3.4): a forwarded write says nothing about what the WAL
		// has delivered, and treating it as progress would skip the range it
		// never carried.
		if (is_delete && existed) {
			this->_curr_items.decr();
		} else if (!is_delete && !existed) {
			this->_curr_items.incr();
		}
		// live tombstones: the metadata row this write replaced (read above,
		// under the same slot lock) against the one it wrote
		this->_tomb_add((is_delete ? 1 : 0) - ((mr == 0 && current.deleted) ? 1 : 0), "apply_forwarded_change");
		e.seq_label = label;
	} while (0);

	pthread_rwlock_unlock(&this->_mutex_slot[mutex_index]);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_rwlock_unlock(&this->_repl_apply_lock);

	if (outcome == apply_applied) {
		this->_repl_forward_applied.incr();
	} else if (outcome == apply_skipped_superseded || outcome == apply_refused_cursor) {
		this->_repl_forward_skipped.incr();
	}
	return outcome;
}

namespace {
	/**
	 *	Decode a WAL WriteBatch into changes (design §3.2).
	 *
	 *	Numbering: RocksDB gives the i-th sequence-consuming entry of a batch
	 *	starting at S the sequence S+i, so entries of EVERY column family are
	 *	counted even though only the default one carries data. An operation
	 *	this decoder does not understand is not silently skipped — it would
	 *	shift every later number in the batch — it fails the whole batch.
	 */
	struct wal_decoder : public rocksdb::WriteBatch::Handler {
		struct change {
			string   key;
			string   value;
			bool     is_delete;
			uint64_t label;
		};
		vector<change> changes;
		uint64_t base_seq;
		uint64_t index;
		bool     unsupported;

		wal_decoder(uint64_t base): base_seq(base), index(0), unsupported(false) {}

		void _record(const rocksdb::Slice& key, const rocksdb::Slice* value, bool is_delete, uint32_t cf_id) {
			const uint64_t label = this->base_seq + this->index;
			this->index++;
			if (cf_id != 0) {
				return;			// another column family: numbered, not data
			}
			const string k = key.ToString();
			if (storage_rocksdb::is_reserved_key(k)) {
				return;			// reserved keys are managed explicitly (§3.6)
			}
			change c;
			c.key = k;
			c.is_delete = is_delete;
			c.label = label;
			if (value != NULL) {
				c.value = value->ToString();
			}
			this->changes.push_back(c);
		}

		rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice& value) {
			this->_record(key, &value, false, cf);
			return rocksdb::Status::OK();
		}
		rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& key) {
			this->_record(key, NULL, true, cf);
			return rocksdb::Status::OK();
		}
		rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& key) {
			this->_record(key, NULL, true, cf);
			return rocksdb::Status::OK();
		}
		rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) {
			// the source's counter Merge consumes its sequence number and is
			// dropped; the receiver counts by its own probes (design 5.5)
			if (!live_count::is_counter_op(cf, key)) {
				this->unsupported = true;
			}
			this->index++;
			return rocksdb::Status::OK();
		}
		rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) {
			this->unsupported = true;
			this->index++;
			return rocksdb::Status::OK();
		}
		void LogData(const rocksdb::Slice&) {}		// consumes no sequence
	};
}

/**
 *	Drop tombstones the applied position has passed (design §3.5).
 *
 *	A tombstone is only needed while a change older than its delete could
 *	still be admitted, and the positional rule refuses anything at or below
 *	the applied position whichever path delivered it. So once the position has
 *	passed the delete, the row can go — no wall-clock window, no assumption
 *	about how long a forwarded change can still be in flight.
 *
 *	Bounded and resumable: it runs inside the applier's exclusive window, so a
 *	large collection must not extend that window (design §3.8).
 */
uint64_t storage_rocksdb::_collect_tombstones_locked(uint64_t budget) {
	if (this->_db == NULL || this->_cf_meta == NULL || budget == 0) {
		return 0;
	}
	const uint64_t cursor = this->_get_repl_last_lsn_locked();
	// labels are positions in ONE source's sequence space: the cursor
	// compares only with rows of the current epoch. A row of another epoch
	// (kept across a history continuation, design 6th rev. §8-3) is absent
	// for every decision and is dropped whatever its label.
	const string epoch = this->get_source_epoch();
	rocksdb::ReadOptions ro = this->_read_options;
	ro.fill_cache = false;
	rocksdb::Iterator* it = this->_db->NewIterator(ro, this->_cf_meta);
	if (it == NULL) {
		return 0;
	}
	if (this->_tombstone_sweep_cursor.empty()) {
		it->SeekToFirst();
	} else {
		it->Seek(this->_tombstone_sweep_cursor);
	}

	rocksdb::WriteBatch batch;
	uint64_t seen = 0;
	uint64_t dropped = 0;
	string last;
	for (; it->Valid() && seen < budget; it->Next(), seen++) {
		last = it->key().ToString();
		repl_meta m;
		// Parse inline: the same format _read_repl_meta writes.
		const string v = it->value().ToString();
		string::size_type p2 = v.rfind('|');
		if (p2 == string::npos || p2 == 0) {
			continue;
		}
		string::size_type p1 = v.rfind('|', p2 - 1);
		if (p1 == string::npos) {
			continue;
		}
		if (v.substr(p2 + 1) != "1") {
			continue;					// not a tombstone
		}
		uint64_t label = 0;
		try {
			label = boost::lexical_cast<uint64_t>(v.substr(p1 + 1, p2 - p1 - 1));
		} catch (boost::bad_lexical_cast&) {
			continue;
		}
		const bool other_epoch = !epoch.empty() && v.substr(0, p1) != epoch;
		if (other_epoch || label <= cursor) {
			batch.Delete(this->_cf_meta, last);
			dropped++;
		}
	}
	// Resume where this pass stopped; wrap when the family is exhausted.
	this->_tombstone_sweep_cursor = it->Valid() ? last : string("");
	delete it;

	if (dropped > 0) {
		rocksdb::Status st = this->_db->Write(this->_write_options, &batch);
		if (!st.ok()) {
			log_warning("tombstone collection failed to commit: %s", st.ToString().c_str());
			return 0;
		}
		this->_repl_tombstones_dropped.add(dropped);
		// under the same exclusive apply lock as the write: no forwarded
		// change can move the counter in between
		this->_tomb_add(-static_cast<int64_t>(dropped), "tombstone collection");
	}
	return dropped;
}

uint64_t storage_rocksdb::collect_tombstones(uint64_t budget) {
	// The whole-lock is what keeps the DB handle alive: a snapshot swap, a
	// hard reset or a close takes it in write mode and destroys the handle.
	// Lock order is _repl_apply_lock -> _mutex_wholelock, as everywhere else.
	pthread_rwlock_wrlock(&this->_repl_apply_lock);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const uint64_t n = this->_collect_tombstones_locked(budget);
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_rwlock_unlock(&this->_repl_apply_lock);
	return n;
}

/**
 *	Finish the sweep an apply window left unfinished. The sweep inside a
 *	window looks at `budget` metadata rows, so a replica that caught up in few
 *	windows keeps the tombstones its position has already passed until a later
 *	window comes by, and an idle replica has none (T9: 64 of 100 stayed,
 *	identical across runs). The follower calls this once a response has been
 *	applied (and on an empty poll), not only after a group that applied
 *	changes: a group in which the forwarding path had already applied
 *	everything counts no applied change yet still moves the position.
 *
 *	Each pass takes the apply lock on its own, exactly as collect_tombstones
 *	does, so the exclusion against a forwarded change between its decision and
 *	its write is the same, and the rule is the same (label <= position, or
 *	another epoch); only the number of passes is bounded. A known-zero count
 *	returns before any lock is taken.
 */
uint64_t storage_rocksdb::collect_tombstones_until_swept(uint64_t budget, unsigned max_passes) {
	uint64_t dropped = 0;
	bool wrapped_once = false;
	for (unsigned i = 0; i < max_passes; i++) {
		if (this->_tomb_live_known_zero()) {
			break;
		}
		pthread_rwlock_wrlock(&this->_repl_apply_lock);
		pthread_rwlock_rdlock(&this->_mutex_wholelock);
		dropped += this->_collect_tombstones_locked(budget);
		// the cursor is empty when the pass reached the end of the family
		const bool wrapped = this->_tombstone_sweep_cursor.empty();
		pthread_rwlock_unlock(&this->_mutex_wholelock);
		pthread_rwlock_unlock(&this->_repl_apply_lock);
		if (wrapped) {
			// both ends reached: every row was seen since the call began
			if (wrapped_once) {
				break;
			}
			wrapped_once = true;
		}
	}
	return dropped;
}

void storage_rocksdb::_wholelock_wrlock_copy_change() {
	__sync_add_and_fetch(&this->_wholelock_writers_waiting, 1);
	pthread_rwlock_wrlock(&this->_mutex_wholelock);
	__sync_sub_and_fetch(&this->_wholelock_writers_waiting, 1);
}

int storage_rocksdb::count_repl_tombstones(uint64_t& n, string& why) {
	n = 0;
	if (pthread_mutex_trylock(&this->_tomb_count_mutex) != 0) {
		why = "busy: another count is running";
		return -1;
	}
	__sync_add_and_fetch(&this->_tomb_scans, 1);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	int r = -1;
	if (this->_db == NULL || this->_cf_meta == NULL) {
		why = "not open";
	} else {
		const rocksdb::Snapshot* snap = this->_db->GetSnapshot();
		rocksdb::ReadOptions ro = this->_read_options;
		ro.fill_cache = false;
		ro.snapshot = snap;
		rocksdb::Iterator* it = this->_db->NewIterator(ro, this->_cf_meta);
		if (it == NULL) {
			why = "no iterator";
		} else {
			uint64_t count = 0;
			uint64_t seen = 0;
			bool cancelled = false;
			for (it->SeekToFirst(); it->Valid(); it->Next()) {
				const rocksdb::Slice v = it->value();
				if (v.size() >= 2 && v[v.size() - 2] == '|' && v[v.size() - 1] == '1') {
					count++;
				}
				if ((++seen & 1023) == 0) {
					if (this->_tomb_scan_hook != NULL) {
						this->_tomb_scan_hook(this);
					}
					// a copy change is waiting for the whole-DB lock: give way
					if (__sync_add_and_fetch(&this->_wholelock_writers_waiting, 0) > 0) {
						cancelled = true;
						break;
					}
				}
			}
			const rocksdb::Status st = this->_tomb_scan_fail_for_test ? rocksdb::Status::IOError("test") : it->status();
			delete it;
			if (cancelled) {
				why = "cancelled: a copy change is waiting";
			} else if (!st.ok()) {
				why = "incomplete: " + st.ToString();
			} else {
				n = count;
				r = 0;
			}
		}
		this->_db->ReleaseSnapshot(snap);
	}
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	pthread_mutex_unlock(&this->_tomb_count_mutex);
	return r;
}

bool storage_rocksdb::get_repl_tombstones_live(uint64_t& n) {
	pthread_mutex_lock(&this->_tomb_live_mutex);
	const int64_t v = this->_tomb_live;
	const bool valid = this->_tomb_live_valid;
	pthread_mutex_unlock(&this->_tomb_live_mutex);
	n = v > 0 ? static_cast<uint64_t>(v) : 0;
	return valid && v >= 0;
}

/**
 *	True only when the live tombstone count is known and zero: there is then
 *	nothing for the collection to drop, and the sweep (an iterator over up to
 *	256 metadata rows) is skipped. An unknown count never skips it.
 *	Measured: for a follower whose source writes only create keys, this sweep
 *	was 65% of every applied batch.
 */
bool storage_rocksdb::_tomb_live_known_zero() {
	pthread_mutex_lock(&this->_tomb_live_mutex);
	const bool zero = this->_tomb_live_valid && this->_tomb_live == 0;
	pthread_mutex_unlock(&this->_tomb_live_mutex);
	return zero;
}

void storage_rocksdb::_tomb_add(int64_t delta, const char* where) {
	if (delta == 0) {
		return;
	}
	bool went_below = false;
	int64_t v = 0;
	pthread_mutex_lock(&this->_tomb_live_mutex);
	if (this->_tomb_live_valid) {
		v = this->_tomb_live + delta;
		this->_tomb_live = v;
		if (v < 0) {
			// cannot happen when every metadata write is accounted for: a
			// missed path or a double count. Unknown from now on, never a
			// wrapped value.
			this->_tomb_live_valid = false;
			went_below = true;
		}
	}
	pthread_mutex_unlock(&this->_tomb_live_mutex);
	if (went_below) {
		log_err("CRITICAL: the live tombstone count went below zero (%lld after %lld at %s): reported UNKNOWN until the next exact seed", (long long)v, (long long)delta, where);
	}
}

void storage_rocksdb::_tomb_set(uint64_t n, bool valid, const char* why) {
	pthread_mutex_lock(&this->_tomb_live_mutex);
	this->_tomb_live = static_cast<int64_t>(n);
	this->_tomb_live_valid = valid;
	pthread_mutex_unlock(&this->_tomb_live_mutex);
	log_notice("repl_tombstones set to %llu (%s)%s", (unsigned long long)n, why, valid ? "" : " — INVALID, reported unknown");
}

void storage_rocksdb::_seed_repl_tombstones_by_scan(const char* why) {
	if (this->_db == NULL || this->_cf_meta == NULL) {
		this->_tomb_set(0, false, "no metadata family");
		return;
	}
	struct timespec t0, t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	rocksdb::ReadOptions ro = this->_read_options;
	ro.fill_cache = false;
	rocksdb::Iterator* it = this->_db->NewIterator(ro, this->_cf_meta);
	uint64_t count = 0;
	uint64_t rows = 0;
	for (it->SeekToFirst(); it->Valid(); it->Next()) {
		rows++;
		const rocksdb::Slice v = it->value();
		if (v.size() >= 2 && v[v.size() - 2] == '|' && v[v.size() - 1] == '1') {
			count++;
		}
	}
	const bool ok = it->status().ok();
	delete it;
	clock_gettime(CLOCK_MONOTONIC, &t1);
	const long ms = (t1.tv_sec - t0.tv_sec) * 1000L + (t1.tv_nsec - t0.tv_nsec) / 1000000L;
	log_notice("repl_tombstones seeded by an exact scan (%s): %llu tombstone(s) in %llu metadata row(s), %ld ms%s",
		why, (unsigned long long)count, (unsigned long long)rows, ms, ok ? "" : " — scan FAILED: count INVALID");
	this->_tomb_set(ok ? count : 0, ok, why);
}

uint64_t storage_rocksdb::get_repl_tombstones() {
	uint64_t n = 0;
	string why;
	if (this->count_repl_tombstones(n, why) < 0) {
		log_warning("tombstone count failed: %s", why.c_str());
		return static_cast<uint64_t>(-1);
	}
	return n;
}

int storage_rocksdb::apply_wal_batch(const string& source_epoch, const string& incarnation,
		uint64_t base_seq, const rocksdb::WriteBatch& batch,
		uint64_t& applied, uint64_t& skipped, apply_outcome& refusal,
		uint64_t follow_generation) {
	vector<pair<uint64_t, rocksdb::WriteBatch> > one;
	one.push_back(std::make_pair(base_seq, batch));
	return this->apply_wal_batches(source_epoch, incarnation, one, applied, skipped, refusal, follow_generation);
}

int storage_rocksdb::apply_wal_batches(const string& source_epoch, const string& incarnation,
		const vector<pair<uint64_t, rocksdb::WriteBatch> >& batches,
		uint64_t& applied, uint64_t& skipped, apply_outcome& refusal,
		uint64_t follow_generation) {
	applied = 0;
	skipped = 0;
	refusal = apply_applied;
	if (batches.empty()) {
		return 0;
	}

	// Decoding touches no shared state and must not happen while the write
	// path is blocked (design §3.8: no work that can wait inside the
	// exclusive window; the network read happens even further out).
	vector<wal_decoder> decoders;
	decoders.reserve(batches.size());
	for (size_t b = 0; b < batches.size(); b++) {
		const uint64_t base_seq = batches[b].first;
		const rocksdb::WriteBatch& batch = batches[b].second;
		decoders.push_back(wal_decoder(base_seq));
		wal_decoder& decoder = decoders.back();
		rocksdb::Status ds = batch.Iterate(&decoder);
		if (!ds.ok() || decoder.unsupported || decoder.index != batch.Count()) {
			// RELEASE-BUILD detection, not an assert: an operation we cannot
			// number or apply makes every later label in this batch wrong, so the
			// batch is refused and the caller must rebuild rather than continue.
			log_err("WAL batch at %llu refused: decode status=%s unsupported=%d decoded=%llu batch_count=%u (a change that cannot be numbered would mis-order every later one)",
				(unsigned long long)base_seq, ds.ToString().c_str(), decoder.unsupported ? 1 : 0,
				(unsigned long long)decoder.index, batch.Count());
			this->_repl_decode_refused.incr();
			refusal = apply_error;
			return -1;
		}
	}

	const uint64_t lk0 = repl_now_us();
	pthread_rwlock_wrlock(&this->_repl_apply_lock);
	const uint64_t lk1 = repl_now_us();
	repl_atomic_max(&this->_repl_apply_lock_wait_us_max, lk1 - lk0);
	pthread_rwlock_rdlock(&this->_mutex_wholelock);

	int rc = -1;
	do {
		if (this->_db == NULL || this->_cf_meta == NULL) {
			refusal = apply_error;
			break;
		}
		// Same rule as the forwarded path: a response issued against a copy
		// this node no longer is must not be applied onto the new one. The
		// stream is long-lived, so this cannot be a connect-time check only.
		const string local_incarnation = this->get_incarnation();
		if (local_incarnation.empty() || (!incarnation.empty() && incarnation != local_incarnation)) {
			refusal = apply_refused_incarnation;
			break;
		}
		// D7: a follower stopped asynchronously may still be finishing a
		// slice after its successor started; checked under the apply lock.
		if (follow_generation != 0 && follow_generation != this->get_follow_generation()) {
			refusal = apply_refused_stale_follower;
			break;
		}
		// A sealed handover record fixes the cursor (the seal decided S and
		// master_id' from it): set and cleared only under the whole-DB lock in
		// write mode, which this section excludes
		if (this->_follow_paused) {
			refusal = apply_refused_paused;
			break;
		}
		// A batch of the history this copy left by a continuation (its
		// follower of the old master, or one started toward the new master
		// before the commit): refused as a stale follower whatever generation
		// it carries. It is not a history that differs, the copy IS on the
		// continued one, so it must not make the copy rebuild.
		if (!source_epoch.empty() && source_epoch != this->get_source_epoch()
				&& source_epoch == this->get_superseded_epoch()) {
			refusal = apply_refused_stale_follower;
			break;
		}
		const uint64_t cursor0 = this->_get_repl_last_lsn_locked();
		// The position as it moves through the group: each batch is decided
		// against the position the batches before it have already reached,
		// exactly as when they are applied one after the other.
		uint64_t cursor = cursor0;

		rocksdb::WriteBatch out;
		// In-batch overlay (design §3.8): a later change to the same key must
		// see the earlier ones of this batch, which are not in the DB yet —
		// both for the ordering decision and for the live-key count, which
		// would otherwise count the same creation twice. One overlay serves
		// the whole group (the earlier batches are not in the DB yet either).
		std::map<string, repl_meta> overlay;
		std::map<string, bool> exists_overlay;
		int64_t items_delta = 0;
		int64_t tomb_delta = 0;
		bool failed = false;

		for (size_t bi = 0; bi < batches.size() && !failed; bi++) {
			const uint64_t base_seq = batches[bi].first;
			const wal_decoder& decoder = decoders[bi];
			// Contiguity: the stream must continue where this node stopped. The
			// batch that CONTAINS the cursor is re-delivered by design (RocksDB
			// starts at the batch holding the requested sequence), so a base at
			// or below the cursor is expected; a gap is not.
			if (base_seq > cursor + 1) {
				log_err("WAL batch at %llu refused: it does not continue the applied position %llu (a gap would advance the cursor over changes that were never applied; the history in between is not being served -> this copy must be rebuilt)",
					(unsigned long long)base_seq, (unsigned long long)cursor);
				refusal = apply_refused_gap;
				failed = true;
				break;
			}

			for (size_t i = 0; i < decoder.changes.size(); i++) {
				const wal_decoder::change& c = decoder.changes[i];
				repl_meta current;
				bool have = false;
				std::map<string, repl_meta>::iterator it = overlay.find(c.key);
				if (it != overlay.end()) {
					current = it->second;
					have = true;
				} else {
					const int mr = this->_read_repl_meta(c.key, current);
					if (mr < 0) {
						failed = true;
						break;
					}
					have = (mr == 0);
				}

				const apply_outcome d = this->_decide_change(source_epoch, c.label, have, current, cursor);
				if (d == apply_refused_session) {
					refusal = d;
					failed = true;
					break;
				}
				if (d != apply_applied) {
					skipped++;
					continue;
				}

				bool existed = false;
				std::map<string, bool>::iterator eit = exists_overlay.find(c.key);
				if (eit != exists_overlay.end()) {
					existed = eit->second;
				} else {
					string probe;
					existed = this->_db->Get(this->_read_options, this->_cf_default, c.key, &probe).ok();
				}
				if (c.is_delete) {
					out.Delete(this->_cf_default, c.key);
					if (existed) {
						items_delta--;
					}
					exists_overlay[c.key] = false;
				} else {
					if (!existed) {
						items_delta++;
					}
					out.Put(this->_cf_default, c.key, c.value);
					exists_overlay[c.key] = true;
				}
				this->_stage_repl_meta(out, c.key, source_epoch, c.label, c.is_delete);
				// the row it replaces: from the overlay (an earlier change of this
				// batch) or the DB (`have` / `current` above)
				tomb_delta += (c.is_delete ? 1 : 0) - ((have && current.deleted) ? 1 : 0);
				repl_meta staged;
				staged.epoch = source_epoch;
				staged.label = c.label;
				staged.deleted = c.is_delete;
				overlay[c.key] = staged;
				applied++;
			}

			// An empty batch covers no sequence, so it must not claim one: the
			// position may only move to a sequence a batch actually carried.
			if (decoder.index > 0 && base_seq + decoder.index - 1 > cursor) {
				cursor = base_seq + decoder.index - 1;
			}
		}

		if (failed) {
			if (refusal == apply_applied) {
				refusal = apply_error;
			}
			break;
		}

		// The new position goes in the SAME batch as the changes it covers,
		// so a crash after applying and before recording it is impossible
		// (design §3.4). A group in which everything was skipped still writes
		// the position, alone.
		if (cursor > cursor0) {
			out.Put(this->_cf_default, kReplLastLsnKey, boost::lexical_cast<string>(cursor));
		}

		// durable count: this node's own delta for the whole group, same batch
		if (items_delta != 0 && this->durable_count_on() && !this->_dc_merge(out, items_delta, "")) {
			log_err("WAL batch(es) at %llu.. refused before the commit: the counter delta could not be staged", (unsigned long long)batches[0].first);
			refusal = apply_error;
			break;
		}
		rocksdb::Status st = this->_db->Write(this->_write_options, &out);
		if (!this->_note_write_status(st, "apply_wal_batch")) {
			log_err("WAL batch(es) at %llu.. failed to commit: %s", (unsigned long long)batches[0].first, st.ToString().c_str());
			refusal = apply_error;
			break;
		}
		if (items_delta > 0) {
			this->_curr_items.add(static_cast<uint64_t>(items_delta));
		} else if (items_delta < 0) {
			this->_curr_items.sub(static_cast<uint64_t>(-items_delta));
		}
		this->_tomb_add(tomb_delta, "apply_wal_batch");
		rc = 0;
	} while (0);

	// Tombstone GC runs INSIDE this window (design §3.8), so a tombstone can
	// never be dropped while a forwarded change admitted against an older
	// position is still between its decision and its write.
	uint64_t dropped = 0;
	if (rc == 0 && !this->_tomb_live_known_zero()) {
		dropped = this->_collect_tombstones_locked(256);
	}

	pthread_rwlock_unlock(&this->_mutex_wholelock);
	{
		const uint64_t held = repl_now_us() - lk1;
		this->_repl_apply_lock_count.incr();
		this->_repl_apply_lock_hold_us.add(held);
		repl_atomic_max(&this->_repl_apply_lock_hold_us_max, held);
	}
	pthread_rwlock_unlock(&this->_repl_apply_lock);

	if (rc == 0) {
		this->notify_cursor_moved();
		this->_repl_wal_applied.add(applied);
		this->_repl_wal_skipped.add(skipped);
		if (dropped > 0) {
			log_debug("dropped %llu tombstone(s) the applied position has passed", (unsigned long long)dropped);
		}
	}
	return rc;
}

int storage_rocksdb::apply_batch_with_lsn(const rocksdb::WriteBatch& batch, uint64_t master_lsn) {
	// see apply_batch: excludes the tombstone collection
	pthread_rwlock_rdlock(&this->_repl_apply_lock);
	const std::vector<int> slots = this->_lock_batch_slots(batch);
	const int r = this->_apply_batch_with_lsn_locked(batch, master_lsn);
	this->_unlock_batch_slots(slots);
	pthread_rwlock_unlock(&this->_repl_apply_lock);
	return r;
}

int storage_rocksdb::_apply_batch_with_lsn_locked(const rocksdb::WriteBatch& batch_in, uint64_t master_lsn) {
	if (this->_db == NULL) {
		return -1;
	}
	// Atomic LSN tracking: copy the incoming batch, append the
	// last-LSN marker update, and commit both in a single RocksDB
	// Write(). RocksDB guarantees that either the whole merged batch
	// is applied or none of it is, so a crash between "data applied"
	// and "LSN marker updated" is impossible — the slave is always
	// crash-consistent with respect to its recorded replication
	// position. See ROCKSDB_REPLICATION.md (S5) for rationale.
	rocksdb::WriteBatch stripped;
	const rocksdb::WriteBatch* use = &batch_in;
	{
		size_t n = 0;
		string why;
		const rocksdb::Status ss = this->_strip_received_batch(batch_in, stripped, use, n, why);
		if (!ss.ok()) {
			// as the counting walk below would: a batch that cannot be walked latches
			// corrupted (a slave self-heals, test_swap_in_snapshot_clears_corruption_latch)
			(void)this->_note_write_status(ss, "apply_batch_with_lsn (counting)");
			log_err("apply_batch_with_lsn refused before its write (lsn=%llu): %s", (unsigned long long)master_lsn, why.c_str());
			return -1;
		}
	}
	const rocksdb::WriteBatch& batch = *use;
	rocksdb::WriteBatch merged(batch.Data());
	string lsn_value = boost::lexical_cast<string>(master_lsn);
	rocksdb::Status put_status = merged.Put(kReplLastLsnKey, lsn_value);
	if (!put_status.ok()) {
		log_err("failed to append LSN marker to batch: %s", put_status.ToString().c_str());
		return -1;
	}

	// O(1) curr_items bookkeeping (the LSN marker is a reserved key and is
	// excluded by the handler).
	curr_items_delta_handler h(this->_db, &this->_read_options, this->_count_get_fail_for_test == 1);
	tombstone_delta_handler th(this->_db, &this->_read_options, this->_cf_meta, this->_count_get_fail_for_test == 2);
	const rocksdb::Status hs = this->_count_batch(merged, h, th);
	if (!hs.ok()) {
		// as its Write would have: a Corruption (a batch that cannot be
		// walked, a corrupt read) latches corrupted, so a slave self-heals
		// (test_swap_in_snapshot_clears_corruption_latch)
		(void)this->_note_write_status(hs, "apply_batch_with_lsn (counting)");
		log_err("apply_batch_with_lsn refused before its write (lsn=%llu): its counts cannot be computed (%s)",
			(unsigned long long)master_lsn, hs.ToString().c_str());
		return -1;
	}
	test_apply_pause();

	// durable count: this node's own delta, same batch (see apply_batch)
	if (h.delta != 0 && this->durable_count_on() && !this->_dc_merge(merged, h.delta, "")) {
		log_err("apply_batch_with_lsn refused before its write (lsn=%llu): the counter delta could not be staged", (unsigned long long)master_lsn);
		return -1;
	}
	rocksdb::Status status = this->_db->Write(this->_write_options, &merged);
	if (!this->_note_write_status(status, "apply_batch_with_lsn")) {
		log_err("apply_batch_with_lsn Write() failed (lsn=%llu): %s",
			(unsigned long long)master_lsn, status.ToString().c_str());
		return -1;
	}
	if (h.delta > 0) {
		this->_curr_items.add(static_cast<uint64_t>(h.delta));
	} else if (h.delta < 0) {
		this->_curr_items.sub(static_cast<uint64_t>(-h.delta));
	}
	this->_tomb_add(th.delta, "replicated batch");
	log_debug("apply_batch_with_lsn success (lsn=%llu, batch_bytes=%zu)",
		(unsigned long long)master_lsn, batch.Data().size());
	return 0;
}

uint64_t storage_rocksdb::get_repl_last_lsn() {
	// stats / follower / cluster callers hold no storage lock: a copy switch
	// closes and reopens the handle under the whole-lock for write
	pthread_rwlock_rdlock(&this->_mutex_wholelock);
	const uint64_t v = this->_get_repl_last_lsn_locked();
	pthread_rwlock_unlock(&this->_mutex_wholelock);
	return v;
}

void (*storage_rocksdb::_test_hook_reader_checked)() = NULL;
void (*storage_rocksdb::_test_hook_wal_purge_decided)(storage_rocksdb*) = NULL;
void (*storage_rocksdb::_test_hook_reap_scanned)() = NULL;
void (*storage_rocksdb::_test_hook_continuation_before_delete)() = NULL;

uint64_t storage_rocksdb::_get_repl_last_lsn_locked() {
	string value;

	if (this->_db == NULL) {
		return 0;
	}
	if (_test_hook_reader_checked != NULL) {
		_test_hook_reader_checked();
	}

	rocksdb::Status status = this->_db->Get(this->_read_options, kReplLastLsnKey, &value);
	if (status.ok()) {
		return boost::lexical_cast<uint64_t>(value);
	}

	return 0;  // No previous sync
}

int storage_rocksdb::set_repl_last_lsn(uint64_t lsn) {
	struct wl_reader {
		pthread_rwlock_t* l;
		explicit wl_reader(pthread_rwlock_t* x) : l(x) { pthread_rwlock_rdlock(l); }
		~wl_reader() { pthread_rwlock_unlock(l); }
	} guard(&this->_mutex_wholelock);
	if (this->_db == NULL) {
		return -1;
	}
	// Durable, WAL-logged Put so the seeded cursor survives a crash /
	// restart just like the marker written by apply_batch_with_lsn. This
	// is how a slave reconstructed by full dump acquires a nonzero
	// replication cursor (seeded from the master's latest_lsn) so that a
	// *subsequent* WAL sync can be incremental. See handler_reconstruction.
	uint64_t old_lsn = this->_get_repl_last_lsn_locked();
	string lsn_value = boost::lexical_cast<string>(lsn);

	rocksdb::WriteOptions wo;
	wo.sync = this->_sync_writes;
	wo.disableWAL = false;
	rocksdb::Status status = this->_db->Put(wo, kReplLastLsnKey, lsn_value);
	if (!status.ok()) {
		log_err("set_repl_last_lsn Put() failed (lsn=%llu): %s",
			(unsigned long long)lsn, status.ToString().c_str());
		return -1;
	}
	log_notice("repl_last_lsn seeded: %llu -> %llu",
		(unsigned long long)old_lsn, (unsigned long long)lsn);
	return 0;
}

// Returns the current consecutive-failure streak. Held under a
// dedicated mutex because the counter supports reset-on-success, which
// AtomicCounter does not.
uint64_t storage_rocksdb::get_resync_failure_count() {
	pthread_mutex_lock(&this->_resync_failure_mutex);
	uint64_t n = this->_resync_failure_count;
	pthread_mutex_unlock(&this->_resync_failure_mutex);
	return n;
}

uint64_t storage_rocksdb::notify_resync_result(bool success) {
	pthread_mutex_lock(&this->_resync_failure_mutex);
	uint64_t old_count = this->_resync_failure_count;
	if (success) {
		this->_resync_failure_count = 0;
	} else {
		this->_resync_failure_count++;
	}
	uint64_t n = this->_resync_failure_count;
	pthread_mutex_unlock(&this->_resync_failure_mutex);
	if (success && old_count > 0) {
		log_notice("resync succeeded; failure streak reset (was %llu)",
			(unsigned long long)old_count);
	} else if (!success) {
		log_warning("resync failed; failure streak now %llu (threshold=%d)",
			(unsigned long long)n, this->_resync_failure_threshold);
	}
	return n;
}

// Snapshot the streak vs. the configured threshold. A threshold of 0
// disables self-demotion so operators can opt out of the behavior
// without recompiling.
bool storage_rocksdb::should_self_demote() {
	if (this->_resync_failure_threshold <= 0) {
		return false;
	}
	pthread_mutex_lock(&this->_resync_failure_mutex);
	bool demote = (this->_resync_failure_count >= (uint64_t)this->_resync_failure_threshold);
	pthread_mutex_unlock(&this->_resync_failure_mutex);
	return demote;
}

// Record a fresh scan result and return the token the operator must
// quote back in the follow-up `orphan_purge`. The token is a UUID so
// that it cannot be guessed or collided across processes.
string storage_rocksdb::remember_orphan_scan(uint64_t node_map_version,
                                             uint64_t orphan_count,
                                             uint64_t orphan_bytes) {
	uuid_t uuid;
	char buf[37];
	uuid_generate(uuid);
	uuid_unparse_lower(uuid, buf);

	pthread_mutex_lock(&this->_orphan_scan_mutex);
	this->_orphan_scan.token            = buf;
	this->_orphan_scan.node_map_version = node_map_version;
	this->_orphan_scan.orphan_count     = orphan_count;
	this->_orphan_scan.orphan_bytes     = orphan_bytes;
	this->_orphan_scan.issued_at        = time(NULL);
	this->_orphan_scan_valid            = true;
	string t = this->_orphan_scan.token;
	pthread_mutex_unlock(&this->_orphan_scan_mutex);
	return t;
}

bool storage_rocksdb::lookup_orphan_scan(const string& token,
                                         orphan_scan_token& out) {
	pthread_mutex_lock(&this->_orphan_scan_mutex);
	bool ok = false;
	if (this->_orphan_scan_valid && this->_orphan_scan.token == token) {
		time_t now = time(NULL);
		if (now - this->_orphan_scan.issued_at <= this->_orphan_scan_ttl_seconds) {
			out = this->_orphan_scan;
			ok = true;
		}
	}
	pthread_mutex_unlock(&this->_orphan_scan_mutex);
	return ok;
}

void storage_rocksdb::clear_orphan_scan() {
	pthread_mutex_lock(&this->_orphan_scan_mutex);
	this->_orphan_scan_valid = false;
	this->_orphan_scan.token.clear();
	pthread_mutex_unlock(&this->_orphan_scan_mutex);
}

// }}}

// {{{ named backups (checkpoints + retention)

namespace {
	// Validate a user-supplied backup name. It becomes a directory
	// component under backups/, so it must not enable path traversal or
	// escape the backups/ dir. Allowed: [A-Za-z0-9._-], non-empty, no
	// leading '.', no '/'. Returns true if safe.
	bool is_valid_backup_name(const string& name) {
		if (name.empty()) {
			return false;
		}
		if (name[0] == '.') {
			return false;
		}
		for (size_t i = 0; i < name.size(); i++) {
			char c = name[i];
			bool ok = (c >= 'A' && c <= 'Z') ||
			          (c >= 'a' && c <= 'z') ||
			          (c >= '0' && c <= '9') ||
			          c == '.' || c == '_' || c == '-';
			if (!ok) {
				return false;
			}
		}
		return true;
	}

	// Recursively delete a directory tree. Best-effort: logs but does not
	// throw. Returns 0 on success, -1 if anything could not be removed.
	int remove_tree(const string& path) {
		DIR* d = opendir(path.c_str());
		if (d == NULL) {
			// Not a directory (or gone): try a plain unlink.
			if (unlink(path.c_str()) == 0 || errno == ENOENT) {
				return 0;
			}
			return -1;
		}
		int r = 0;
		struct dirent* ent;
		while ((ent = readdir(d)) != NULL) {
			string n = ent->d_name;
			if (n == "." || n == "..") {
				continue;
			}
			string child = path + "/" + n;
			struct stat st;
			if (lstat(child.c_str(), &st) != 0) {
				r = -1;
				continue;
			}
			if (S_ISDIR(st.st_mode)) {
				if (remove_tree(child) != 0) {
					r = -1;
				}
			} else {
				if (unlink(child.c_str()) != 0 && errno != ENOENT) {
					r = -1;
				}
			}
		}
		closedir(d);
		if (rmdir(path.c_str()) != 0 && errno != ENOENT) {
			r = -1;
		}
		return r;
	}
}

/**
 *	WAL ARCHIVE base marker (wal_archive.h). Binds the checkpoint's sequence
 *	number to the identity read FROM THE CHECKPOINT ITSELF — never from this
 *	node's live state, which may already have moved on. A checkpoint whose
 *	identity cannot be read, or whose own sequence number disagrees, gets no
 *	marker: the backup stays usable, only the archive cannot extend it.
 */
void storage_rocksdb::_write_checkpoint_base(const string& path, uint64_t seq) {
	rocksdb::DB* db = NULL;
	rocksdb::Options opt;
	opt.create_if_missing = false;
	vector<rocksdb::ColumnFamilyHandle*> cf_handles;
	rocksdb::Status s = open_read_only_all_cfs(opt, path, &db, cf_handles);
	if (!s.ok()) {
		log_warning("checkpoint %s: cannot read its identity (%s) -> no WAL archive base", path.c_str(), s.ToString().c_str());
		return;
	}
	wal_archive::base b;
	b.seq = seq;
	b.time = time(NULL);
	rocksdb::ReadOptions ro;
	bool ok = db->GetLatestSequenceNumber() == seq;
	ok = ok && db->Get(ro, kReplIncarnationKey, &b.id.incarnation).ok();
	ok = ok && db->Get(ro, kReplSourceEpochKey, &b.id.epoch).ok();
	ok = ok && db->Get(ro, kReplMasterIdKey, &b.id.master_id).ok();
	const uint64_t own_seq = db->GetLatestSequenceNumber();
	close_read_only(db, cf_handles);
	if (!ok || !b.id.complete()) {
		log_warning("checkpoint %s: identity incomplete or sequence %llu != %llu -> no WAL archive base",
			path.c_str(), (unsigned long long)own_seq, (unsigned long long)seq);
		return;
	}
	if (wal_archive::write_base_file(path, b) < 0) {
		log_warning("checkpoint %s: could not write the WAL archive base", path.c_str());
		return;
	}
	log_info("checkpoint %s: WAL archive base seq=%llu epoch=%s", path.c_str(),
		(unsigned long long)seq, b.id.epoch.c_str());
}

int storage_rocksdb::create_named_backup(const string& name, string& out_path) {
	if (!is_valid_backup_name(name)) {
		log_err("invalid backup name [%s] (allowed: [A-Za-z0-9._-], no leading '.', no '/')", name.c_str());
		this->incr_backup_failure();
		return -1;
	}

	if (this->_db == NULL) {
		log_err("create_named_backup called before DB open", 0);
		this->incr_backup_failure();
		return -1;
	}

	const string backups_dir = this->_data_dir + "/backups";
	const string path        = backups_dir + "/" + name;

	// Ensure the backups/ parent exists (EEXIST is fine).
	if (mkdir(backups_dir.c_str(), 0700) != 0 && errno != EEXIST) {
		log_err("failed to create backups dir [%s]: %s", backups_dir.c_str(), util::strerror(errno));
		this->incr_backup_failure();
		return -1;
	}

	// Prune BEFORE creating: on a nearly-full data dir the old checkpoints
	// are exactly what blocks the new one, and a post-create prune never
	// runs when the create fails — the disk stays wedged and every later
	// hourly backup fails the same way (observed live on a tmpfs cluster).
	// Prune down to keep-1 so the new checkpoint lands exactly at keep.
	if (this->_backup_keep > 0) {
		this->_prune_named_backups(this->_backup_keep - 1);
	}

	// Free-space floor: the checkpoint hardlinks SSTs (cheap) but its
	// implied memtable flush + MANIFEST/OPTIONS/WAL copies need real space;
	// refuse early with a clean error instead of wedging mid-checkpoint.
	{
		struct statvfs vfs;
		if (statvfs(backups_dir.c_str(), &vfs) == 0) {
			const uint64_t min_free = 64ULL << 20;
			uint64_t free_bytes = static_cast<uint64_t>(vfs.f_bavail) * vfs.f_frsize;
			if (free_bytes < min_free) {
				log_err("create_named_backup refused: only %llu bytes free under %s (floor %llu)",
					(unsigned long long)free_bytes, backups_dir.c_str(), (unsigned long long)min_free);
				this->incr_backup_failure();
				return -1;
			}
		}
	}

	rocksdb::Checkpoint* cp = NULL;
	rocksdb::Status s = rocksdb::Checkpoint::Create(this->_db, &cp);
	if (!s.ok() || cp == NULL) {
		log_err("Checkpoint::Create failed: %s", s.ToString().c_str());
		this->incr_backup_failure();
		return -1;
	}

	// CreateCheckpoint requires the target directory to NOT already
	// exist; it fails otherwise. That is the behavior we want (never
	// silently overwrite an existing backup).
	// The sequence number RocksDB reports for THIS checkpoint (it flushes
	// first, so the checkpoint holds exactly 1..seq): the base the WAL
	// archive replays forward from.
	uint64_t checkpoint_seq = 0;
	s = cp->CreateCheckpoint(path, 0, &checkpoint_seq);
	delete cp;
	if (!s.ok()) {
		log_err("CreateCheckpoint(%s) failed: %s", path.c_str(), s.ToString().c_str());
		this->incr_backup_failure();
		return -1;
	}
	_write_checkpoint_base(path, checkpoint_seq);

	out_path = path;
	this->incr_backup_success();
	this->_last_backup_epoch = time(NULL);
	log_notice("backup created at %s (keep=%d)", path.c_str(), this->_backup_keep);

	return 0;
}

// }}}

}   // namespace flare
}   // namespace gree
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

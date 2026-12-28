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
 *  storage_rocksdb.h
 *
 *  RocksDB storage backend with WAL replication support
 *
 *  $Id$
 */
#ifndef STORAGE_ROCKSDB_H
#define STORAGE_ROCKSDB_H

#ifdef HAVE_STDLIB_H
# include <stdlib.h>
#endif // HAVE_STDLIB_H

#ifdef HAVE_STDINT_H
# include <stdint.h>
#endif // HAVE_STDINT_H

#include <boost/function.hpp>
#include <cstdio>
#include <map>
#include <memory>
#include <set>
#include <vector>
#include <rocksdb/db.h>
#include <rocksdb/options.h>
#include <rocksdb/table.h>
#include <rocksdb/cache.h>
#include <rocksdb/write_batch.h>
#include <rocksdb/slice.h>
#include <rocksdb/iterator.h>
#include <rocksdb/snapshot.h>
#include <rocksdb/transaction_log.h>

#include "storage.h"
#include "util.h"
#include "wal_pin.h"
#include "cache_prewarm.h"
#include "copy_discard_grant.h"

using namespace std;

namespace gree {
namespace flare {

/**
 *  storage_rocksdb class - RocksDB storage backend
 */
class storage_rocksdb : public storage {
public:
	// Error codes for WAL operations
	// Outcome of the COMMON APPLY RULE (design §3.3). Both delivery paths —
	// op-level forwarding and the WAL stream — go through it, so a change
	// that is not strictly newer than what the key already has is never
	// applied, whichever path carried it.
	enum apply_outcome {
		apply_applied = 0,			// written
		apply_skipped_superseded,	// the key already holds this or a newer change
		apply_refused_cursor,		// at or below the applied position: already decided
		apply_refused_session,		// different source history, or generations unavailable
		apply_refused_incarnation,
		apply_refused_stale_follower,	// D7: from a follower that was stopped (overlap after an async stop)	// issued against a copy this node no longer is
		apply_refused_gap,			// the batch does not continue the applied position: the history between is GONE (or was never served) — rebuild, not retry
		apply_error,				// storage failure; nothing was written
		apply_refused_paused,		// a sealed handover record holds the follower: the cursor is fixed until it commits or is discarded
	};

	static const int ERR_LSN_PURGED       = -1;
	static const int ERR_LSN_INVALID      = -2;
	static const int ERR_LSN_AHEAD        = -3;  // slave's LSN > master's latest
	static const int ERR_MASTER_ID_MISMATCH = -4;
	static const int ERR_BATCH_TOO_LARGE  = -5;  // get_updates_since: a batch is over the hard ceiling

	// What one get_updates_since call held in memory (a counter of bytes, not
	// RSS): kept_bytes is the WriteBatch bytes in `updates` at the end,
	// peak_held_bytes the most held at once, which is kept plus the one batch
	// the iterator had in hand when it decided to stop or to keep it.
	struct wal_read_stats {
		uint64_t kept_bytes;
		uint64_t peak_held_bytes;
		wal_read_stats(): kept_bytes(0), peak_held_bytes(0) {}
	};

	// Reserved metadata keys (hidden from get/set/remove/iter/truncate).
	// Defined in the .cc so they link once across TUs.
	static const char* const kReplLastLsnKey;
	static const char* const kReplMasterIdKey;
	static const char* const kReplSourceEpochKey;
	// Why the current source epoch was minted: "new" (fresh DB), "promotion",
	// "bulk" (truncate/flush_all) or "inherited" (snapshot restore). Absent on
	// DBs written before the reason was recorded (read as unknown).
	static const char* const kReplSourceEpochReasonKey;
	static const char* const kBulkChainKey;
	static const char* const kBulkPendingKey;
	// Partition binding: "v1 partition=<p> partitions=<n> size=<s> hash=<a>
	// resolver=<t> hint=<h> virtual=<v>" — the partition and the routing
	// layout whose keys this copy holds. Travels inside every checkpoint.
	static const char* const kPartitionBindingKey;
	// "1" while a RESTORED copy has not been accepted as a master of the
	// partition its binding names (set at the open that consumed RESTORED).
	static const char* const kRestoredUnverifiedKey;
	// "pristine" from the birth of a database until its first client write, then "written"
	static const char* const kUserWriteStateKey;
	// The clean-shutdown count record: "<curr_items> <sequence it sits at> <copy id>",
	// written by close() as the LAST write of the copy. open() trusts it only
	// while the latest sequence number is still exactly that sequence (nothing
	// was written, replayed or recovered since) and the copy id is the same;
	// otherwise the count is taken by the exact scan.
	static const char* const kCountRecordKey;
	// the value prefix of kUserWriteStateKey while a restore holds the destination: "restore_reserved:<request id>"
	static const char* const kRestoreReservedPrefix;
	static const size_t kBulkChainKeep = 8;
	static const char* const kReplIncarnationKey;
	static const char* const kReplRestoreDoneKey;
	static const char* const kReplRebuiltFromKey;
	// R3-D: the evidence of the STORED copy while a rebuild is in progress
	// (moved here, durably, when an attempt starts; never advertised)
	static const char* const kReplRebuiltFromSuspendedKey;
	// durable grace evidence of a continued replica: "v1 <left epoch> <deadline_ms> <left master_id|-> <committed epoch>"
	static const char* const kReplContinuedKey;
	static const uint64_t kContinuationGraceMs;
	// F1 (docs/design-wal-standby-chain.md §5): the SUCCESSOR's continuation
	// record, written in the same synced batch as its continuation commit, and
	// an external follower's own record of the switch it made (same batch as
	// its epoch / cursor change)
	static const char* const kReplContinuationKey;
	static const char* const kStandbyContinuationKey;
	// History continuation across an ordered handover (design
	// docs/design-handover-history-continuation.md): a PENDING history,
	// prepared but not active. "v1 <role> <hid> <partition> <successor>
	// <from_epoch> <to_epoch> <seq> <master_id> <deadline_ms> <incarnation>"
	static const char* const kReplPendingHistoryKey;
	// The last handover of the 100 ms window protocol this copy took part in
	// (docs/design-handover-window-100ms.md): "v1 <hid> <gen> <committed|discarded> <epoch>".
	// Written in the same batch as the commit / the discard, so a stale V2 for a
	// discarded hid is recognised and a resent V2 for a committed one is idempotent.
	static const char* const kReplHandoverDoneKey;
	// Copy retention (docs/design-copy-retention.md §2): the persistent
	// identity of THIS stored copy, "<uuid>:<generation>". A different copy
	// (swap, reset, quarantine, a staging copy) gets a new uuid; replacing the
	// content in place (truncate) bumps the generation. Mirrored in the copy's
	// directory as COPY_ID (read by the switch recovery before the DB opens).
	static const char* const kCopyIdKey;
	// design §6: in data_dir, written BEFORE a corrupt copy is moved aside
	static const char* const kQuarantineMarkerFile;
	// data_dir/copy.discarded ("old=<copy id>"): written durably BEFORE the live
	// copy is wiped on the operator's word (or an approval); removed only after
	// a verified staged copy is switched in. While it exists the copy is empty
	// or about to be: never promotable. A crash finishes the wipe at open.
	static const char* const kDiscardedMarkerFile;

	// Return true if key is a reserved replication metadata key, or any key of
	// the durable-count counter namespace (live_count.h, prefix test).
	static bool is_reserved_key(const string& key);

	// {{{ durable live-key count, stage S1 (docs/design-durable-key-count.md)
	// Nothing here emits a Merge. The marker column family exists only after
	// create_count_marker() (S2 calls it BEFORE its first emission); S1 opens
	// it when a directory has it, refuses a marker that needs a newer reader
	// (fail closed) and drops it only through purge_count_namespace_and_prove().
	bool has_count_marker();
	// Create the marker family (idempotent) and record the capability a reader
	// needs. Durable (MANIFEST edit + synced row) before it returns 0.
	int create_count_marker(int required_cap);
	// Purge, then prove, then drop (E10, design 5.7.5): one batch deletes the
	// whole counter namespace, every memtable is flushed, a forced bottommost
	// compaction runs, and the proof must show no merge operand in any SST, no
	// Merge in any live WAL and no counter key. Only then is the marker family
	// dropped and COUNT_PURGE_VERIFIED written to the data dir. A failed proof
	// returns -1 and leaves the marker in place (dropping it first removes the
	// only guard of an old binary, E10f). `proof` is the report either way.
	int purge_count_namespace_and_prove(string& proof);
	static const char* const kCountPurgeVerifiedFile;
	// test seam: a counter Merge as the S2 emitter will write it (no S1 path emits)
	int merge_counter_for_test(const string& key, int64_t delta);
	// test seam: the raw value of a counter key ("" + false when absent)
	bool get_counter_raw_for_test(const string& key, string& value);
	// test seam: runs inside the purge after the compaction, before the proof
	static void (*_test_hook_purge_before_proof)(storage_rocksdb*);
	// counter operations removed from received batches since start
	uint64_t count_ops_stripped() { return this->_count_ops_stripped.fetch(); }
	// }}}

	// {{{ durable live-key count, stage S2 (docs/durable-key-count-s2.md)
	// There is NO on/off switch. A copy emits counter deltas (Merge in the same
	// WriteBatch as the data change) exactly while its counter state is `ready`,
	// and a copy becomes `ready` only by a local procedure that established the
	// invariant itself (empty copy, the blocking scan at open, the scan after a
	// swap/reset/switch). That procedure runs only on a node the operator ARMED
	// after the S1 gate proved every reader capable. Arming is a durable
	// node-level permission (data_dir/DURABLE_COUNT_ARMED); it is never taken from
	// a received batch and is not an operator-facing policy.
	static const int kLiveCountShards = 16;
	static const int64_t kTruncateChunkKeys = 1000;
	static string live_count_shard_key(unsigned i);
	static const char* const kDurableCountArmedFile;
	// the counter state this copy writes: ready:v1:<S>:<copy uuid>
	static string live_count_state_for(const string& copy_id);
	// true while every counted write of this copy emits its delta
	bool durable_count_on() { return __atomic_load_n(&this->_dc_on, __ATOMIC_ACQUIRE) != 0; }
	// curr_items is exact: from a validated counter, the clean-shutdown record or a
	// completed scan (false after a scan that failed)
	bool count_exact() { return __atomic_load_n(&this->_dc_exact, __ATOMIC_ACQUIRE) != 0; }
	bool durable_count_armed() { return __atomic_load_n(&this->_dc_armed, __ATOMIC_ACQUIRE) != 0; }
	// `STAT durable_count <state>`: off | armed | ready (what the operator reads)
	string durable_count_state();
	// The operator's arm: durable permission; takes effect at the next open (or
	// swap/reset/switch) of this copy. token = "v1:<floor>:<inventoryRev>:<hash>"
	// proves only that a gate ran; floor must be >= this binary's count_cap.
	// result: armed | already | refused:<reason> | failed
	int durable_count_arm(const string& token, string& result);
	// Stop emitting now: one batch deletes the counter namespace (state absent), the
	// permission file goes. The marker family stays until the purge proof (5.7.5).
	int durable_count_disarm(string& result);
	uint64_t live_count_faults() { return this->_dc_fault.fetch(); }
	uint64_t live_count_emitted() { return this->_dc_emitted.fetch(); }
	// the counter read as open() reads it: 0 exact (n set), 1 no state, 2 another
	// copy's or another format's state, 3 malformed/incomplete/poisoned
	int read_live_counter_for_test(uint64_t& n);
	// test seam: arm without the file (unit tests of the storage alone)
	void set_durable_count_armed_for_test(bool on) { __atomic_store_n(&this->_dc_armed, on ? 1 : 0, __ATOMIC_RELEASE); }
	// test seam: the scans an open/switch/swap ran (the count of full scans)
	uint64_t live_count_scans_for_test() { return this->_dc_scans.fetch(); }
	// }}}

	// Orphan-key management support. A scan issues a confirmation
	// token and remembers just enough context (count, bytes,
	// node_map_version, creation time) that a follow-up purge can
	// verify the token is still valid. Tokens are in-memory only; a
	// process restart invalidates all outstanding tokens, which is
	// the safe default for a destructive operation.
	struct orphan_scan_token {
		string   token;
		uint64_t node_map_version;
		uint64_t orphan_count;
		uint64_t orphan_bytes;
		time_t   issued_at;
	};

protected:
	static const type _type = storage::type_rocksdb;

	rocksdb::DB* _db;
	// REPLICATION METADATA column family (design §3.7): one row per key that
	// a delivery has been applied to, holding the source epoch, the order
	// label and whether that label was a delete (a tombstone). Kept out of
	// the default column family so it never shows up in iteration, dumps,
	// counts or the key space, and so it can be dropped wholesale when this
	// copy is replaced. Written ONLY by the apply paths — a master's own
	// client writes do not need it, and a demoted master rebuilds anyway.
	rocksdb::ColumnFamilyHandle* _cf_default;
	rocksdb::ColumnFamilyHandle* _cf_meta;
	// durable-count marker family (live_count.h kMarkerCfName), NULL when absent
	rocksdb::ColumnFamilyHandle* _cf_count_marker;
	// Serialization between the two delivery paths (design §3.8). The WAL
	// applier takes this EXCLUSIVELY for decode->decide->write->GC; a
	// forwarded change takes it SHARED and additionally the key's slot lock.
	// Lock order everywhere: _repl_apply_lock -> _mutex_wholelock -> slot
	// locks in ascending index.
	pthread_rwlock_t _repl_apply_lock;
	AtomicCounter _repl_forward_applied;
	AtomicCounter _count_ops_stripped;	// durable count S1: counter operations stripped from received batches
	// durable count S2
	bool _open_skip_tomb_scan;	// swap only: the metadata family of the opened checkpoint is dropped right after, so its tombstone scan is skipped
	int _dc_on;				// atomic: this copy's counter state is `ready`, every counted write emits
	int _dc_armed;			// atomic: the operator armed this node (file DURABLE_COUNT_ARMED)
	int _dc_exact;			// atomic: curr_items is exact
	AtomicCounter _dc_fault;		// malformed/incomplete counters met at open (never a foreign copy)
	AtomicCounter _dc_emitted;		// deltas emitted (Merges written)
	AtomicCounter _dc_scans;		// full scans of the data family run by the seeding procedures
	AtomicCounter _repl_forward_skipped;
	AtomicCounter _repl_wal_applied;
	AtomicCounter _repl_wal_skipped;
	AtomicCounter _repl_decode_refused;
	// T17 (2026-10-02): _repl_apply_lock hold and wait times, diagnostic
	// only. The follower applies a WAL batch holding the lock EXCLUSIVELY;
	// forwarded (live) writes take it SHARED and wait while a batch applies.
	AtomicCounter _repl_apply_lock_count;
	AtomicCounter _repl_apply_lock_hold_us;
	uint64_t _repl_apply_lock_hold_us_max;
	uint64_t _repl_apply_lock_wait_us_max;
	uint64_t _repl_forward_lock_wait_us_max;
	AtomicCounter _repl_tombstones_dropped;
	// Resume point for the chunked tombstone sweep.
	string _tombstone_sweep_cursor;
	rocksdb::Options _options;
	rocksdb::WriteOptions _write_options;
	rocksdb::ReadOptions _read_options;

	// Iteration support
	const rocksdb::Snapshot* _iter_snapshot;
	rocksdb::Iterator* _iter;
	bool _iter_first;

	// Configuration parameters
	uint64_t _block_cache_size_mb;
	uint64_t _write_buffer_size_mb;
	int _max_write_buffer_number;
	uint64_t _wal_ttl_seconds;
	uint64_t _wal_size_limit_mb;
	uint64_t _max_total_wal_size_mb = 256;
	bool _blob_gc = true;
	bool     _sync_writes;

	// Master identity token (this node's DB lineage identifier, persisted
	// in the reserved key `__flare_repl_master_id`). Populated by open().
	// Guarded by _mutex_master_id: set_master_id() runs on the
	// reconstruction thread (token adoption after a full dump) while op
	// worker threads read it concurrently, and std::string mutation is
	// not atomic.
	mutable pthread_rwlock_t _mutex_master_id;
	string _master_id;
	// Generations (design §3.1). Guarded by _mutex_generations; persisted
	// under the reserved keys above so they survive a restart unchanged.
	string _source_epoch;
	string _source_epoch_reason;
	string _incarnation;
	// Rebuild evidence: the (master_id, source epoch) of the source this
	// copy was last rebuilt from by a clean truncate + full dump whose source
	// identity matched at its start and its end. Empty = no evidence. It says
	// WHICH HISTORY the copy was rebuilt from; it is not a replication
	// position and not proof of being in sync. Persisted under
	// kReplRebuiltFromKey, guarded by _mutex_generations.
	string _rebuilt_from_master_id;
	string _rebuilt_from_epoch;
	string _copy_id;
	bool _copy_identity_consistent = false;
	// swap_in_snapshot(hold_for_tail): the swapped copy awaits its WAL tail;
	// and the id the SOURCE's metadata family had in the checkpoint (-1 =
	// none). Guarded by _mutex_generations.
	bool _snapshot_tail_pending = false;
	int64_t _inherited_meta_cf_id = -1;
	// the copy a tail-awaiting SEED replaced and the chain it carried: kept
	// until the tail is applied, so a discard can hand them on to the empty
	// copy that replaces the part-way one (see abandon_snapshot_tail)
	string _tail_pred_copy;
	string _tail_pred_chain;
	// COPY RETENTION (design §3): this instance is a staging copy at
	// data_dir/staging-<attempt>, not the live one. It is never in the map,
	// never read, never a source; only the switch makes it live.
	bool _staging = false;
	// capacity (design §9): spec.rocksdb.rebuildReserveBytes; -1 = unset
	// (staged rebuilds stop). Why the last staged rebuild stopped ("" = not
	// blocked), for stats.
	int64_t _rebuild_reserve_bytes = -1;
	// WAL retention across an ordered handover (wal_pin.h). The marker on
	// disk is the truth; these describe this DB handle. Guarded by
	// _mutex_wal_pin.
	pthread_mutex_t _mutex_wal_pin;
	// kept WAL tail iterators of get_updates_since(.., tail_reuse): `through` =
	// the last sequence the iterator passed (a poll continues it when it asks
	// for exactly that), `pending` = it stands on a valid batch not yet
	// returned (a slice ended there), else it is at the end of what it read.
	struct wal_tail {
		std::unique_ptr<rocksdb::TransactionLogIterator> it;
		uint64_t through;
		bool pending;
		uint64_t used_ms;
		wal_tail(): through(0), pending(false), used_ms(0) {}
	};
	static const size_t wal_tail_max = 8;
	static const uint64_t wal_tail_default_idle_ms = 60 * 1000;
	uint64_t _wal_tail_idle_ms = wal_tail_default_idle_ms;
	pthread_mutex_t _mutex_wal_tails;
	std::vector<wal_tail> _wal_tails;
	uint64_t _wal_tail_reused = 0;
	uint64_t _wal_tail_fresh = 0;
	int _get_updates_since_locked(uint64_t seq_number, vector<pair<uint64_t, rocksdb::WriteBatch>>& updates,
		uint64_t max_batches, uint64_t max_bytes, bool* more, uint64_t applied_through,
		uint64_t max_batch_bytes, wal_read_stats* stats, bool reuse);
	bool _wal_tail_take(uint64_t through, wal_tail& out);
	void _wal_tail_put(wal_tail& t);
	void _wal_tail_drop_all();
	size_t _wal_tail_sweep();
	cache_prewarm _prewarm;
	cache_prewarm::free_memory_fn _prewarm_free_mem;		// empty: cache_prewarm::system_free_memory
	wal_pin::state _wal_pin_state = wal_pin::state_absent;
	wal_pin::pin _wal_pin;
	string _wal_pin_reason;
	// this handle was opened with the keep-all WAL options (a marker was
	// present at open): archived WAL is then purged by flared itself with
	// the configured TTL / size once the pin is released
	bool _wal_pin_protected_open = false;
	// this handle holds one DisableFileDeletions for the pin
	bool _wal_pin_deletions_disabled = false;
	uint64_t _wal_pin_max_ms = 120000;
	// the deadline the current pin was REQUESTED with (before the cap); 0
	// after an open from the marker (only the stored deadline is known)
	uint64_t _wal_pin_requested_deadline = 0;
	int64_t _wal_pin_floor_bytes = -1;	// -1 = half the rebuild reserve
	uint64_t _wal_pin_released = 0;
	uint64_t _wal_pin_floor_releases = 0;
	void _wal_pin_before_open(rocksdb::DBOptions& opts);
	void _wal_pin_after_open();
	int _wal_pin_release_locked(const string& why);
	int _wal_archive_purge_locked(uint64_t now_ms);
	pthread_mutex_t _mutex_rebuild_status;
	string _rebuild_blocked;
	uint64_t _staged_switched = 0;
	uint64_t _staged_abandoned = 0;
	// design §10 (user decision 2026-10-07, item 3): a blocked staged rebuild
	// is PARKED — no transfer, no automatic retry — until the operator
	// resumes it (rebuild_resume) when a slot is free; in_flight = a staged
	// copy, catch-up or switch is running right now
	bool _rebuild_parked = false;
	// the source that refused a concurrent seed for lack of space (note_seed_space_refusal)
	bool _seed_space_refused = false;
	string _seed_space_master_id;
	string _seed_space_epoch;
	discard_grant_slot _discard_grant;
	uint64_t _rebuild_attempt = 0;
	bool _awaiting_verdict = false;
	bool _verdict_released = false;
	uint64_t _redundant_discards = 0;
	bool _rebuild_in_flight = false;
	// concurrent seed, receiving side of the in-cluster rebuild (design §6.1, §8; under _mutex_rebuild_status)
	bool _seed_recv_concurrent = true;			// seed-concurrent-wal = auto (off = the serial rebuild)
	uint64_t _seed_recv_spool_max_bytes = 0;	// seed-wal-spool-max-bytes, 0 = auto
	int _seed_recv_max_lag_s = 120;				// seed-spool-max-lag-s
	uint64_t _seed_recv_reader_max_bps = 64ULL << 20;	// seed-wal-reader-max-bps
	bool _seed_recv_active = false;
	uint64_t _seed_recv_spool_bytes = 0;
	uint64_t _seed_recv_lag_s = 0;
	std::map<std::string, uint64_t> _seed_recv_aborted;
	// design §9 / decision 2026-10-07 item 4: measured peaks, so the reserve
	// is set from measurements (receiver = staged rebuild, source = serve)
	struct peak_set {
		uint64_t data_dir_bytes = 0;		// largest size of the whole data dir seen
		int64_t memory_bytes = -1;			// largest cgroup memory use seen (-1 = not readable)
		int64_t min_available = -1;			// smallest rebuild_space_available seen (-1 = none)
		uint64_t start_data_dir_bytes = 0;	// data dir size when the window began
		uint64_t samples = 0;
		uint64_t last_sample_ms = 0;
	};
	peak_set _peaks_rebuild;
	peak_set _peaks_serve;
	// design §5: a snapshot (serve or push) is being served from this node
	bool _snapshot_serving = false;
	// CONCURRENT SEED, master side (docs/design-concurrent-seed.md §4). Under _mutex_rebuild_status.
	// Serve slots by class: a serve that keeps the whole-serve pin (an old receiver, the push, attach-pin off) takes
	// every slot; an attach-pin serve takes the one of its class.
	struct serve_entry {
		int			cls;			// serve_in_cluster / serve_external
		bool		whole;			// whole-serve pin: excludes every other serve
		uint64_t	bytes;			// S_cp: the checkpoint's size (0 = not admitted by space yet)
		serve_entry(): cls(0), whole(true), bytes(0) {}
	};
	std::map<string, serve_entry> _serves;			// checkpoint path -> slot
	int _serve_slots_cap[2] = { 1, 1 };				// rocksdb-snapshot-serve-slots-in-cluster / -external
	uint64_t _serve_slot_busy[2] = { 0, 0 };		// refusals, by class of the requester
	uint64_t _serve_space_busy = 0;					// refusals for space
	// the pins: when each held pin began (ms, monotonic) and how long the last released one lasted
	std::multiset<uint64_t> _serve_pins;
	uint64_t _serve_pin_last_ms = 0;
	bool _attach_pin_enabled = true;				// rocksdb-snapshot-attach-pin
	int _seed_attach_timeout_ms = 120000;			// seed-attach-timeout-ms
	struct seed_attach_entry {
		uint64_t	cp_seq;
		bool		seq_known;
		bool		pinned;				// the attach pin is held (released exactly once)
		uint64_t	pin_started_ms;
		uint64_t	opened_ms;
		seed_attach_entry(): cp_seq(0), seq_known(false), pinned(false), pin_started_ms(0), opened_ms(0) {}
	};
	std::map<string, seed_attach_entry> _seed_attach;
	uint64_t _seed_attach_timeouts = 0;
	uint64_t _seed_reader_slices = 0;
	uint64_t _seed_reader_batches = 0;
	uint64_t _seed_reader_bytes = 0;
	uint64_t _seed_reader_attached = 0;
	uint64_t _seed_reader_unknown = 0;
	// under _mutex_rebuild_status: marks the pin released (once) and returns true when the caller must now call
	// enable_file_deletions() — after it has dropped the mutex (that call takes the whole lock)
	bool _release_seed_attach_pin_locked(seed_attach_entry& e);
	// verification captures (repl_snapshot capture mode): counts and the
	// last outcome ("-" none, "served", "refused:<why>", "aborted:<why>")
	uint64_t _capture_served = 0;
	uint64_t _capture_refused = 0;
	uint64_t _capture_aborted = 0;
	string _capture_last = "-";
	// design §6: the live copy is the empty copy left by a quarantine
	bool _quarantined = false;
	// review P1: a copy switch that failed and could not be PROVEN resolved
	// on disk (recovery refused, or the live directory is not the old copy).
	// Until the next start resolves it: no reopen / create, no further switch,
	// no destructive reset, not a healthy copy (no reads, not a source, not
	// promotable). Never cleared in this process.
	// a LEAF lock: nothing else is taken while it is held (lock order)
	pthread_mutex_t _mutex_switch_unresolved;
	// serialises the first-write marker (_note_user_write) with the restore reservation
	pthread_mutex_t _mutex_user_write_state;
	bool _switch_unresolved = false;
	string _switch_unresolved_why;
	void _mark_switch_unresolved(const string& why);
	int _finalize_bulk_receipt(const string& pred, const string& succ, const string& epoch);
	bool _refuse_if_switch_unresolved(const char* who);
	// the source epoch the staged files carried when opened (a received
	// checkpoint), read BEFORE generations are initialised; "" = none
	string _staging_found_epoch;
	string _suspended_from_master_id;
	string _suspended_from_epoch;
	// Set when a generation could not be established or persisted. The
	// accessors then report "unavailable" and the replication paths refuse:
	// serving a changed history under an unchanged token is the failure this
	// guards against.
	bool _generations_broken;
	mutable pthread_rwlock_t _mutex_generations;

	// WAL replication observability counters. Read-only after increment;
	// exposed to `stats` via getter methods below. Incrementing happens
	// on the slave side for client-observed outcomes and on the master
	// side for server-side classifications.
	AtomicCounter _wal_sync_success;
	AtomicCounter _wal_sync_lsn_purged;
	AtomicCounter _wal_sync_lsn_ahead;
	AtomicCounter _wal_sync_master_id_mismatch;
	AtomicCounter _wal_sync_apply_failure;
	AtomicCounter _wal_sync_other_error;
	AtomicCounter _wal_sync_crc_mismatch;
	AtomicCounter _wal_fallback_to_dump;

	// Total entries physically reaped by the background expire crawler
	// (reap_expired) plus the lazy delete-on-get path. Monotonic.
	AtomicCounter _expire_reaped;
	// blob_gc_compact_step: steps that compacted, and steps that failed
	AtomicCounter _blob_gc_compactions;
	AtomicCounter _blob_gc_compact_errors;
	// steps that found another compaction in the way (nothing done, no error)
	AtomicCounter _blob_gc_busy;
	// steps refused because the data dir's free space was below the floor
	AtomicCounter _blob_gc_low_space;
	// SetOptions calls of the blob GC steps and passes
	AtomicCounter _blob_gc_set_options;
	// a pass holds force_threshold / age_cutoff at 1.0 (see blob_gc_compact_step)
	bool _blob_gc_pass_open;
	int64_t _blob_gc_space_avail_for_test;		// -1 = none (the real statvfs)
	uint64_t _blob_gc_space_capacity_for_test;
	int64_t _blob_gc_step_need_for_test;		// -1 = none (estimated from the pick)
	// the most the last step that picked an SST could write (bytes; under
	// _mutex_blob_gc_last_error)
	uint64_t _blob_gc_last_need;
	bool _blob_gc_abort_once_for_test;
	bool _blob_gc_ioerror_for_test;
	// the RocksDB status of the last step that failed ("" until one fails)
	mutable pthread_mutex_t _mutex_blob_gc_last_error;
	std::string _blob_gc_last_error;
	// D1 (WSTR-0 audit): physically delete an entry found expired by get()
	// only on the partition MASTER (its delete reaches replicas through the
	// WAL). A replica filters the expired value but never deletes it by its
	// own clock — that would change its data outside the replication
	// history. Off until the cluster says this node is a master.
	volatile bool _lazy_expiry_delete;
	uint64_t _follow_generation;
	// The 100 ms window: the installed leader generation (guarded by the whole-DB
	// lock; kept in a file of the data dir, outside the DB, so a copy switch
	// cannot lose it), the follower hold of a sealed record, the cursor condition
	// and the follower's wake condition.
	uint64_t _fence_gen;
	// the generation is retired: an old-form operator (no generation) was accepted after the leaders'
	// quiet time; every operation of a generation <= _fence_gen is stale from then on (FENCE_GEN: "v1 g retired")
	bool _fence_retired;
	// wall-clock ms of the last operation that carried a generation (or of the boot): a leader is alive while it is recent
	volatile uint64_t _fence_activity_ms;
	uint64_t _fence_quiet_ms;
	volatile bool _follow_paused;
	pthread_mutex_t _cursor_mutex;
	pthread_cond_t _cursor_cond;
	uint64_t _cursor_ticks;
	pthread_mutex_t _follow_wake_mutex;
	pthread_cond_t _follow_wake_cond;
	bool _follow_wake_flag;
	int _fence_gen_load();
	int _fence_gen_store(uint64_t g);
	int _fence_gen_store_retired(uint64_t g);
	// History continuation (replica commit): the epoch the copy left, and
	// when (wall clock ms) — under _mutex_generations
	string _superseded_epoch;
	string _superseded_master_id;	// the master_id the copy left ("" = none recorded)
	uint64_t _continued_deadline_ms;	// wall clock; persisted, 0 = none
	uint64_t _continuation_grace_ms;	// window a continuation commit grants (tests shorten it)
	// Expired entries hidden from a read but NOT deleted (replica side).
	AtomicCounter _expire_filtered;

	// Completed snapshot bootstraps on this node (slave side: a physical
	// checkpoint reseed replaced the logical full dump). Monotonic.
	AtomicCounter _snapshot_bootstrap;

	// Corruption self-healing. `_corrupted` latches true the instant any
	// write path (Put/Delete/Write) returns a RocksDB Corruption status —
	// the poison state where reads still work but every write (and even
	// truncate) fails, so a normal reconstruction retry loops forever.
	// `_corruption_detected` counts detections (monotonic, for alerting);
	// `_hard_reset` counts in-process wipe+reopen recoveries. Exposed via
	// stats so the operator/alerts can act on the LATCH before an outage,
	// instead of discovering it on a client write.
	AtomicCounter _corruption_detected;
	AtomicCounter _hard_reset;
	AtomicCounter _rebuild_stale_discarded;
	volatile bool _corrupted;

	// Live (non-reserved) key count, maintained incrementally so `stats`
	// curr_items is O(1) instead of a full-keyspace iteration per call (the
	// exporter polls stats periodically — the old scan burned a whole
	// keyspace sweep per poll). Updated on every mutation path: set()/remove()
	// on the master (they already read prior existence), WriteBatch
	// application on the slave (apply_batch* walks the batch with an
	// existence-checking handler), truncate() resets to 0. Seeded at open()
	// from rocksdb.estimate-num-keys: exact 0 for a fresh DB; approximate
	// (± compaction-pending garbage + ≤2 reserved keys) after reopening an
	// existing directory — documented tradeoff, drift does not accumulate.
	AtomicCounter _curr_items;
	// True only while _curr_items is KNOWN exact: it came from a successful
	// exact scan or a trusted count record and has been maintained exactly
	// since. Every failure path, reset and approximate reseed clears it;
	// close() writes the count record only while it is set (a 0 left by a
	// failed scan must never become a trusted record).
	volatile bool _count_exact;

	// Consecutive resync failure streak. Reset to 0 on success, so it
	// needs a non-monotonic reset operation — AtomicCounter only
	// supports add, so we use a plain counter under a dedicated mutex.
	// Access frequency is low (one update per resync attempt) so the
	// lock is uncontended in practice.
	mutable pthread_mutex_t _resync_failure_mutex;
	uint64_t                _resync_failure_count;

	// Threshold at which notify_resync_result(false) signals to the
	// caller that the slave should self-demote. 0 disables.
	int                     _resync_failure_threshold;

	// Phase D tuning: max bytes per replicated WAL batch (0 =
	// unlimited) and WAL-specific bandwidth throttle (0 = inherit
	// the cluster-wide reconstruction settings).
	uint64_t                _wal_max_batch_bytes;
	int                     _wal_sync_bwlimit;
	int                     _wal_sync_interval;
	// Snapshot-bootstrap stream cap in KB/s (0 = unlimited). Applied on the
	// SENDING side; defaults to ~1/4 of a 1 Gbps link so a reseed never
	// saturates the node NIC against serving traffic.
	int                     _snapshot_bwlimit;

	// Outstanding orphan scan token (at most one at a time). Guarded
	// by its own mutex; expected contention is zero because scans are
	// an operator-initiated activity.
	mutable pthread_mutex_t _orphan_scan_mutex;
	bool                    _orphan_scan_valid;
	orphan_scan_token       _orphan_scan;
	time_t                  _orphan_scan_ttl_seconds;

	// Named-checkpoint backups (logical-destruction protection). Backups
	// are RocksDB Checkpoints placed under _data_dir + "/backups/<name>".
	// _backup_keep bounds how many are retained (oldest pruned by name
	// order); _last_backup_epoch is the wall-clock time of the last
	// successful backup (0 = never) so monitoring can alert on staleness.
	int                     _backup_keep;
	time_t                  _last_backup_epoch;
	AtomicCounter           _backup_success;
	AtomicCounter           _backup_failure;

	virtual int _get_header(string key, entry& e);
	void _setup_rocksdb_options();

	// Load or generate the master identity token. Called from open() after
	// the DB handle is ready. Returns 0 on success, -1 on fatal I/O error.
	int _load_or_generate_master_id();
	// Load both generations, initialising them to 1 on a fresh DB. Called
	// from open() after the master id.
	int _load_or_init_generations();
	string _restore_pending_path() const;
	// 0: nothing to do or discarded cleanly. -1: a half-restored DB is on
	// disk and could NOT be removed — the caller must not open it.
	// pred / pred_chain: what the sentinel carried (the copy the interrupted
	// push replaced and the chain it held; both empty for an old-format
	// sentinel or a non-seed restore). When pred is set the sentinel is KEPT
	// until open() has recorded the chain on the empty copy
	// (_record_discarded_restore_chain).
	// -1 also when the sentinel cannot be read or is malformed (DB and
	// sentinel kept: never taken for an old-format empty one)
	int _discard_incomplete_restore(string& pred, string& pred_chain);
	static bool _parse_restore_sentinel(const string& content, string& pred, string& pred_chain);
	void _record_discarded_restore_chain(const string& pred, const string& pred_chain);
	// in-place restore (docs/plan-inplace-restore-retention.md): the switch
	// the restore hook prepared (RESTORE.switch naming staging-<attempt>)
	int _apply_restore_switch();
	void _release_snapshot_serve(const string& path);
	// marker present and the live copy is the post-quarantine empty copy (or
	// the crash came before it was recorded)
	bool _quarantined_now();
	// finishes a wipe a crash interrupted (copy.discarded names the live copy)
	int _finish_interrupted_discard();
	int _clear_quarantine_marker(const char* why);
	// exact count of live (non-reserved) keys -> curr_items; logs `why`
	void _seed_curr_items_by_scan(const char* why);
	bool _count_live_keys(uint64_t& out);
	// durable count S2 (all of them run with the DB handle stable: open before
	// serving, or under the whole-lock in write mode; _dc_merge under any writer's)
	// false: the operation could not be staged (the caller must not write the batch)
	bool _dc_merge(rocksdb::WriteBatch& b, int64_t delta, const string& hint);
	int _dc_read(uint64_t& n);
	bool _dc_install(uint64_t count, const char* why);
	int _dc_create_marker_locked(int required_cap);
	void _dc_drop_namespace(const char* why);
	void _dc_rebind_identity();
	void _dc_load_armed_file();
	// seeds curr_items for the copy that is open now, from (in order) the validated
	// counter, the clean-shutdown record, one exact scan; then, on an armed node,
	// makes the copy `ready` (the blocking Stage 1 backfill). `allow_record`: the
	// clean-shutdown record may be used (open, not a swap)
	void _dc_seed(const char* why, bool allow_record);
	// an EMPTY copy was just created/reopened (reset, quarantine, emergency): exact 0, and ready on an armed node
	void _dc_seed_empty(const char* why);
	// the same copy was reopened (a switch that rolled back): the counter it carries, no scan
	void _dc_reopen_same();
	// truncate(): write the deletes staged so far with their Merge(-n) (chunks of kTruncateChunkKeys)
	bool _truncate_flush_chunk(rocksdb::WriteBatch& chunk, int64_t& keys);
	int _truncate_chunks_done = 0;
	bool _dc_record_ok = false;
	uint64_t _dc_record = 0;
	bool _count_record_on_close = true;
	bool _count_scan_fail_for_test = false;
	int64_t _staging_carried_count = -1;			// open_staging: the count the source stated for the received checkpoint
	bool _staging_carried_ok = false;				// ... and the checkpoint's own counter confirmed it (set by open)
	bool _staging_open_scan_fail_for_test = false;	// the next staging copy's open scan fails (see open_staging)
	void _write_count_record();
	bool _read_count_record(uint64_t& count);
	int _persist_generation(const char* key, const string& value);
	int _clear_rebuilt_from_locked();
	// Open/close the DB with both column families, creating the metadata one
	// if the directory does not have it yet (an older DB, or a checkpoint
	// taken from a node that never applied a delivery).
	rocksdb::Status _open_db(const string& path);
	// Per-key replication metadata (design §3.7): "<epoch>|<label>|<0|1>".
	struct repl_meta {
		string   epoch;
		uint64_t label;
		bool     deleted;
		repl_meta(): label(0), deleted(false) {}
	};
	// 0: found. 1: absent. -1: read error.
	int _read_repl_meta(const string& key, repl_meta& out);
	void _stage_repl_meta(rocksdb::WriteBatch& batch, const string& key,
		const string& epoch, uint64_t label, bool deleted);
	// The rule itself, with no I/O: given what the key already carries, may a
	// change with (epoch,label) be applied?
	apply_outcome _decide_change(const string& epoch, uint64_t label,
		bool have_meta, const repl_meta& current, uint64_t applied_cursor);
	void _close_db();
	static const char* const kReplMetaCfName;
	// "<n>:<uuid>": n is monotonic within this DB and for humans; the uuid
	// makes the value unique across DBs and across repeated resets.
	static string _mint_generation(const string& previous);

public:
	storage_rocksdb(
		string data_dir,
		int mutex_slot_size,
		int header_cache_size,
		uint64_t block_cache_size_mb = 512,
		uint64_t write_buffer_size_mb = 64,
		int max_write_buffer_number = 3,
		uint64_t wal_ttl_seconds = 86400,
		uint64_t wal_size_limit_mb = 10240,
		bool sync_writes = false
	);
	virtual ~storage_rocksdb();

	virtual int open();
	virtual int close();
	virtual int set(entry& e, result& r, int b = 0);
	virtual int incr(entry& e, uint64_t value, result& r, bool increment, int b = 0);
	virtual int get(entry& e, result& r, int b = 0);
	virtual int remove(entry& e, result& r, int b = 0);
	virtual int truncate(int b = 0);
	virtual int iter_begin();
	virtual iteration iter_next(string& key);
	virtual int iter_end();

	// OFFLINE analysis: open a checkpoint dir READ-ONLY (no writes, no server,
	// no lineage side effects) and stream one CSV row per live key —
	// key,expire,ttl,size — to `out`, plus a one-line summary to stderr.
	// Streaming (constant memory) over the RocksDB cursor; blob-indexed values
	// are dereferenced transparently. Intended to run against an S3 BACKUP
	// checkpoint off the serving cluster, so the expensive full-header scan
	// never touches production. See docs/BACKUP_RESTORE.md.
	int analyze_checkpoint(const string& dir, FILE* out);
	int dump_checkpoint(const string& dir, FILE* out);
	virtual uint32_t count();
	virtual uint64_t size();
	virtual int reap_expired(time_t now, uint32_t max_scan, const string& after_key,
			string& last_key, bool& more, uint32_t& scanned, uint32_t& reaped,
			vector<entry>* reaped_entries = NULL);

	// Snapshot bootstrap (physical reseed = "snapshot + WAL catch-up" instead
	// of the logical full dump). Master side: create a RocksDB checkpoint in a
	// private staging dir and report the EXACT sequence number it captures —
	// everything after that seq is in the master's WAL, so a peer that swaps
	// this checkpoint in can finish with an incremental WAL sync from out_seq.
	// Caller must remove_snapshot_checkpoint() when done streaming.
	// cls: the requester's class (serve_in_cluster / serve_external); whole_pin: the serve keeps the whole-serve pin
	// and so excludes every other serve (the default, and what the push and an old receiver need). -2 = busy.
	enum serve_class { serve_in_cluster = 0, serve_external = 1 };
	int create_snapshot_checkpoint(string& out_path, uint64_t& out_seq, int cls = serve_in_cluster, bool whole_pin = true);
	int remove_snapshot_checkpoint(const string& path);
	// Pin SST + archived-WAL deletion while a snapshot (+ its WAL tail) is
	// being streamed, so the needed range cannot be purged mid-transfer no
	// matter how small wal-ttl/size caps are. MUST be paired with
	// enable_file_deletions() on every exit path; the cost while held is
	// disk growth bounded by the transfer duration.
	int disable_file_deletions();
	int enable_file_deletions();
	// Space admission of an attach serve once its checkpoint's size is known: free >= floor + sum(S_cp of the serves
	// running) + S_cp, floor = rocksdb-rebuild-reserve-bytes (0 when unset). false = busy, reason "space" (the serve is
	// not registered as admitted; the caller removes its checkpoint).
	bool snapshot_serve_admit_space(const string& cp_path, uint64_t cp_bytes, string& why);
	// The same admission BEFORE the checkpoint, on an estimate of its size, so that a serve that is refused changes
	// nothing on the source (CreateCheckpoint flushes the memtables). false = busy, reason "space".
	bool snapshot_serve_admit_estimate(int cls, string& why);
	// the whole-serve pin (old receiver, attach-pin off): counted, timed, balanced by serve_pin_drop. 0 = pinned
	int serve_pin_take(uint64_t& started_ms);
	void serve_pin_drop(uint64_t started_ms);
	// the attach pin: registers the token and takes the pin. 0 = ok, -1 = the token is live already, -2 = pin failed
	int seed_attach_open(const string& token);
	void seed_attach_set_seq(const string& token, uint64_t cp_seq);
	bool seed_attach_known(const string& token);
	// a success slice from `lsn` was served for the token: releases the pin, once, when lsn == cp_seq; counts the reader
	// (batches and bytes of the slice). Returns true when this call released the pin.
	bool seed_attach_served(const string& token, uint64_t lsn, uint64_t batches, uint64_t bytes);
	// the timeout of the attach window: releases the pin (once) when it has passed. true = this call released it
	bool seed_attach_poll(const string& token);
	// the serve ends: releases the pin when still held, forgets the token
	void seed_attach_close(const string& token);
	// reader that named no live serve (answered seed_unknown)
	void seed_attach_note_unknown();
	void set_snapshot_attach_pin(bool on)		{ this->_attach_pin_enabled = on; }
	bool get_snapshot_attach_pin() const		{ return this->_attach_pin_enabled; }
	void set_seed_attach_timeout_ms(int ms)	{ this->_seed_attach_timeout_ms = ms; }
	int get_seed_attach_timeout_ms() const		{ return this->_seed_attach_timeout_ms; }
	void set_snapshot_serve_slots(int in_cluster, int external);
	struct seed_serve_stats {
		uint64_t	pin_seconds;			// the longest pin held now, else the last released one
		int			pins_held;
		uint64_t	slot_busy[2];
		uint64_t	space_busy;
		uint64_t	attach_timeouts;
		uint64_t	reader_slices, reader_batches, reader_bytes, reader_attached, reader_unknown;
		int			serving[2];
		int			attach_open;
	};
	void get_seed_serve_stats(seed_serve_stats& out);
	// whether RocksDB currently deletes obsolete files (its own count of the pins: every disable balanced by one
	// enable); false = at least one pin is held. For tests and diagnostics.
	bool file_deletions_enabled();
	// The bytes of every WAL file this DB holds now (live and archived); ~0 = not readable now. The tail drain
	// of a demoted master (standby_retire_policy.h) reads it to bound the WAL its file-deletion pin keeps.
	uint64_t wal_total_bytes();
	// Makes every write applied so far durable (fsync of the WAL); 0 = done. The standby calls it before it acknowledges
	// the old master's last position S (repl_retired_ack), whatever sync-writes it runs with.
	int sync_wal_now();
	// WAL retention across an ordered handover (wal_pin.h). set: the marker
	// is written durably FIRST, then file deletions are disabled on this
	// handle; the same hid again is a no-op. release: only the pin of that
	// hid (idempotent: no marker = "already"); an invalid marker is released
	// only by release_invalid naming this process's boot id. tick: releases
	// at the deadline or when free space falls below the floor.
	// History continuation (design 6th rev. §4-3..6). prepare persists a
	// pending record only (nothing active changes). commit makes it active
	// in ONE batch of reserved default-CF keys (epoch, reason, master_id,
	// cursor, rebuilt_from; the meta family is kept, epoch-scoped). discard
	// drops it. All are idempotent per hid.
	struct pending_history {
		string role;		// "successor" | "replica"
		string hid;
		uint64_t partition = 0;
		string successor;
		string from_epoch;
		string to_epoch;
		uint64_t seq = 0;
		string master_id;
		uint64_t deadline_ms = 0;
		string incarnation;
		// the V2 map version the operator armed this record with (0 = not
		// armed): the commit happens only on that exact map
		uint64_t armed_version = 0;
		// F1: what the operator knew of the old master at the fence (successor
		// only; has_continuation = it passed all of it). caught_up_at_prepare:
		// the successor's cursor was old_last_lsn and its master_id was the
		// old master's when it prepared
		bool has_continuation = false;
		uint64_t old_last_lsn = 0;
		string left_master_id;
		string left_incarnation;
		uint64_t leader_epoch = 0;
		bool caught_up_at_prepare = false;
		// The 100 ms window (design §3.1): "open" = recorded before the fence (no
		// S, no L; cannot be armed or committed), "sealed" = what the legacy
		// prepare recorded. gen = the leader generation that opened it (0 = the
		// legacy, un-fenced protocol, serialized as "v1").
		string phase = "sealed";
		uint64_t gen = 0;
	};
	// What the operator passes to promote_prepare (all or nothing)
	struct continuation_input {
		uint64_t old_last_lsn = 0;
		string left_master_id;
		string left_incarnation;
		uint64_t leader_epoch = 0;
	};
	// The continuation record (design §5). follower_incarnation is only in an
	// external follower's own copy of it.
	struct continuation_record {
		string hid;
		string from_epoch;
		string to_epoch;
		uint64_t seq = 0;
		string left_master_id;
		string left_incarnation;
		string master_id;
		string incarnation;
		uint64_t old_last_lsn = 0;
		bool caught_up = false;
		uint64_t leader_epoch = 0;
		uint64_t map_version = 0;
		string follower_incarnation;
	};
	static string serialize_continuation(const continuation_record& r, bool with_follower = false);
	static bool parse_continuation(const string& text, continuation_record& r, bool with_follower = false);
	// What `repl_continuation <from_epoch>` answers (design §4)
	struct continuation_probe_result {
		string epoch;
		uint64_t latest = 0;
		string incarnation;
		string master_id;
		bool has_record = false;
		string record;		// the record line as stored, when has_record
		string why;			// when !has_record: absent / unreadable / other_from_epoch / stale / not_completed
		bool next_known = false;
		uint64_t next_base = 0;
	};
	int continuation_probe(const string& from_epoch, continuation_probe_result& out);
	// the stored record ("" = none), for stats
	string get_continuation_record();
	// An external follower's switch to the continued chain, in ONE synced batch
	// (design §7-4). Everything is checked again under the exclusive lock.
	struct standby_chain_expect {
		string epoch;				// E: the history the follower is on
		string master_id;
		string local_incarnation;
		uint64_t cursor = 0;
	};
	int standby_continue_chain(const standby_chain_expect& expect, const continuation_record& rec, string& result);
	// the follower's own record of its last switch ("" = none)
	string get_standby_continuation();
	static string serialize_pending(const pending_history& p);
	static bool parse_pending(const string& text, pending_history& p);
	bool get_pending_history(pending_history& out);
	// successor: mint E' (from the current epoch), S (own latest sequence)
	// and, when the cursor is ahead of S, a new master_id; persist as pending
	int history_promote_prepare(const string& hid, uint64_t partition, const string& successor,
		uint64_t deadline_ms, pending_history& out, string& result, const continuation_input* ci = NULL, bool legacy_form = false);
	// replica: requires source epoch == from_epoch and incarnation ==
	// expected (the copy read at the barrier)
	// legacy_form: the operator's old-form (no generation) operation: the legacy gate is decided
	// again inside the lock the operation changes state with (an install may have completed since
	// the caller's history_legacy_gate). flared's own calls leave it false.
	int history_replica_prepare(const pending_history& in, const string& expected_incarnation, string& result, bool legacy_form = false);
	int history_commit(const string& hid, string& result);
	virtual bool history_replica_pending();
	// After a replica committed a continued history (and for a bounded time):
	// is a refusal by the source `server_epoch` ("" = not known, the
	// master_id answer) the new master not having committed it yet? Then the
	// follower retries; it is not a history that differs.
	bool continuation_source_behind(const string& server_epoch);
	// the probed master_id is the one the copy left at its continuation
	// commit, inside the same grace window (false when none was recorded)
	bool continuation_left_master_id(const string& server_master_id);
	// the source reported `server_epoch`: when it is this copy's committed epoch,
	// the successor has committed and the evidence is cleared (memory and disk)
	void continuation_observe_source_epoch(const string& server_epoch);
	void set_continuation_grace_ms(uint64_t ms) { this->_continuation_grace_ms = ms; }
	// The epoch this copy left by a continued history ("" = none): a batch
	// of that epoch can never be applied any more
	string get_superseded_epoch();
	int history_discard(const string& hid, const string& why, string& result, bool legacy_form = false);
	// arm: bind the pending record of `hid` to the V2 map version (sent by
	// the operator BEFORE that map; idempotent for the same version)
	int history_arm(const string& hid, uint64_t map_version, string& result, bool legacy_form = false);

	// {{{ the 100 ms master-absent window (docs/design-handover-window-100ms.md)
	// Everything below is serialized by the whole-DB lock taken EXCLUSIVELY (the
	// same lock as every other history operation): the check `op.g == stored_gen`
	// and the state change it guards are one section. The follower applies a WAL
	// group under _repl_apply_lock (exclusive) and then the whole-DB lock
	// (shared), so a section that WAITS for the follower must not hold the
	// whole-DB lock: seal waits outside it.
	struct fence_snapshot {
		uint64_t stored_gen = 0;
		string phase = "none";			// none | open | sealed
		string hid;
		string role;
		uint64_t armed_version = 0;
		uint64_t seq = 0;				// S (sealed)
		string master_id;				// master_id' (sealed)
		string from_epoch;
		string to_epoch;
		uint64_t record_gen = 0;
		string epoch;					// the source epoch now
		uint64_t cursor = 0;
		uint64_t latest_seq = 0;
		string master_id_now;
		string incarnation;
		string done_hid;				// the last handover recorded as committed / discarded
		uint64_t done_gen = 0;
		string done_state;
		string done_epoch;
	};
	struct open_args {
		string hid;
		uint64_t gen = 0;
		string role;				// successor | replica
		uint64_t partition = 0;
		string successor;
		string from_epoch;			// "" (successor): the current epoch
		string to_epoch;			// replica: E' minted by the successor
		uint64_t deadline_ms = 0;	// the open's TTL (wall clock)
		string left_master_id;
		string left_incarnation;
		uint64_t leader_epoch = 0;	// successor only
		string expected_incarnation;	// replica only: the copy read by the operator
		string pod_uid;				// "" = not checked
	};
	struct seal_args {
		string hid;
		uint64_t gen = 0;
		uint64_t last_lsn = 0;		// L
		string left_master_id;
		string left_incarnation;
		uint64_t wait_ms = 0;
		uint64_t commit_deadline_ms = 0;	// wall clock; the sealed record's deadline
		bool has_seq = false;		// replica: S and master_id' from the successor's seal
		uint64_t seq = 0;
		string master_id;
		uint64_t arm_version = 0;	// 0 = not armed here
		string pod_uid;
	};
	typedef bool (*follow_ok_fn)(void*);
	// this pod's UID (downward API: POD_UID, or FLARE_POD_UID the chart has long set); "" = not set
	static string pod_uid();
	void _fill_fence_snapshot_locked(fence_snapshot& snap);
	uint64_t get_fence_gen();
	// true when g is the installed generation (a read; the changing operations check again themselves)
	bool history_gen_is(uint64_t g);
	// the leader generation is retired (see history_legacy_gate)
	bool history_gen_retired();
	// a generation-carrying operation arrived (accepted or not): its leader is alive
	void history_note_gen_activity();
	// the quiet time a generation must have had before an old-form operation retires it (default 60 s)
	void set_fence_quiet_ms(uint64_t ms);
	// An operation WITHOUT a generation (rc81's operator). No generation installed, or retired: ""
	// (accepted). Installed: accepted only when no generation-carrying operation was seen for the quiet
	// time and no sealed record exists; the generation is then retired durably. Otherwise the refusal.
	string history_legacy_gate();
	// the decision of history_legacy_gate with the whole-DB lock already held exclusively
	string _history_legacy_gate_locked();
	int history_fence_install(uint64_t g, fence_snapshot& snap, string& result);
	int history_fence_snapshot(fence_snapshot& snap);
	int history_open(const open_args& a, pending_history& out, string& result);
	// follow_ok is asked INSIDE the lock (nullptr = not asked); false -> follower_not_following
	int history_seal(const seal_args& a, pending_history& out, string& result,
		follow_ok_fn follow_ok = NULL, void* follow_ctx = NULL);
	int history_arm_g(const string& hid, uint64_t gen, uint64_t map_version, string& result);
	int history_discard_g(const string& hid, uint64_t gen, const string& why, string& result);
	// the gate of a map (node sync) that carries a generation and a hid:
	// "" = admit, else the refusal. is_master_in_map: this node is the master of a partition in it.
	virtual string history_map_gate(uint64_t gen, const string& hid, bool is_master_in_map);
	// true while the pending record forbids starting a follower toward `source_key`
	// (a replica's sealed record forbids all; an open one only the successor)
	virtual bool history_follow_blocked(const string& source_key);
	// a sealed record holds the follower (its cursor is fixed)
	bool follow_paused() { return this->_follow_paused; }
	// the follower waits here instead of sleeping its poll interval; seal wakes it
	void follow_idle_wait(uint64_t usec);
	void wake_follower();
	// returns when the cursor == last_lsn (true), passed it (ahead=true, false) or the
	// wall-clock deadline passed (false). Takes no lock while waiting.
	bool wait_cursor_at(uint64_t last_lsn, uint64_t deadline_ms, bool& ahead);
	void notify_cursor_moved();
	// test seams (unit tests only)
	static void (*_test_hook_seal_after_wait)(storage_rocksdb*);
	static void (*_test_hook_seal_in_lock)(storage_rocksdb*);
	// }}}
	virtual int history_on_map(int partition, const string& master_key, const string& own_key, uint64_t map_version);
	virtual int history_on_promotion(int partition, const string& own_key, uint64_t map_version);
	int wal_pin_set(const string& hid, uint64_t seq, uint64_t deadline_ms, string& result);
	// Page-cache prewarm of the data CF (cache_prewarm.h): the SST files level by level (L0 newest
	// first), then the blob files newest first. budget_mb 0 = the block cache size; the budget is
	// capped by the node's free memory less a floor. rate_kbps 0 = kPrewarmDefaultRateKbps.
	// 0 started, -1 one is running / no DB (err says which)
	static const uint64_t kPrewarmDefaultRateKbps = 51200;			// 50 MB/s
	static const uint64_t kPrewarmMemFloorBytes = 256ULL << 20;		// free memory kept untouched
	int prewarm_start(uint64_t budget_mb, uint64_t deadline_ms, uint64_t rate_kbps, string& err);
	void prewarm_cancel() { this->_prewarm.cancel(); }
	// cancel, then wait (bounded) until the run has stopped: true = no read in flight any more
	bool prewarm_cancel_wait(uint64_t timeout_ms) { return this->_prewarm.cancel_and_wait(timeout_ms); }
	cache_prewarm::stats_t prewarm_stats() { return this->_prewarm.get_stats(); }
	// test hook: where the free memory is observed (default: cache_prewarm::system_free_memory)
	void prewarm_set_free_memory(cache_prewarm::free_memory_fn f) { this->_prewarm_free_mem = f; }
	void prewarm_wait() { this->_prewarm.wait(); }
	std::vector<cache_prewarm::file_item> prewarm_files();
	enum pending_read { pending_absent = 0, pending_present, pending_error };
	pending_read _read_pending_locked(pending_history& out);
	// TEST SEAM (unit tests only): the pending record reads as an error
	static bool _test_pending_read_fault;
	int wal_pin_release(const string& hid, string& result);
	int wal_pin_release_invalid(const string& boot_id, const string& own_boot_id, string& result);
	int wal_pin_tick(uint64_t now_ms);
	void set_wal_pin_max_ms(uint64_t ms) { this->_wal_pin_max_ms = ms; }
	void set_wal_pin_floor_bytes(int64_t b) { this->_wal_pin_floor_bytes = b; }
	struct wal_pin_status {
		string state;
		string hid;
		uint64_t seq = 0;
		uint64_t deadline_ms = 0;
		string reason;
		bool protected_open = false;
		bool deletions_disabled = false;
		uint64_t released = 0;
		uint64_t floor_releases = 0;
	};
	wal_pin_status get_wal_pin_status();
	// TEST SEAM (unit tests only): called inside wal_pin_tick after the
	// archive purge was decided, with the purge's locks held
	static void (*_test_hook_wal_purge_decided)(storage_rocksdb*);
	// TEST SEAM (unit tests only): EnableFileDeletions of a WAL_PIN release
	// fails as if RocksDB refused it
	static bool _test_enable_fault;
	// TEST SEAM (unit tests only): the Put of set() fails as if RocksDB
	// refused the write
	static bool _test_put_fault;
	bool file_deletion_disables(uint64_t& n);
	// Blob files of the default family: their total size and the bytes in
	// them already known to be garbage (RocksDB's own accounting, updated by
	// compactions). false when the DB is closed or a property is unknown.
	bool blob_file_bytes(uint64_t& total, uint64_t& garbage);
	// RocksDB write-stall state, as (stat name, value) pairs for the stats
	// output (rocksdb_write_*, rocksdb_cf_<cf>_*): whether writes are stopped
	// or delayed right now, the cumulative stall time, per column family the
	// L0 file count and the cumulative delay / stop counts by cause. Reads
	// DB properties only (no per-write cost); empty if the DB is closed.
	std::vector<std::pair<std::string, uint64_t> > write_stall_stats();
	// sum of the live WAL files (bytes, files); false if the directory cannot be read
	bool live_wal_size(uint64_t& bytes, uint64_t& files) const;
	// Blob garbage the automatic GC leaves behind. RocksDB forces a
	// compaction only when the OLDEST batch of blob files is at least
	// blob_garbage_collection_force_threshold garbage. When that batch holds
	// mostly live values (keys never overwritten), nothing is forced, and
	// files that are almost all garbage stay until an ordinary compaction
	// rewrites the SSTs that still point into them, which a copy with few
	// writes rarely gets (seen live: 2.37 GB of 2.86 GB garbage, one forced
	// GC in 22 h, the oldest batch 20% garbage). One step: when the garbage
	// is at least min_garbage_bytes and min_ratio of the blob bytes, compact
	// the ONE default-family SST (L1 and below) with the oldest blob
	// reference into its own level, relocating every blob it references
	// (age cutoff 1.0 for that compaction). A step rewrites one SST and its
	// live blobs, never the whole copy, so the extra space at a time is about
	// one SST. Returns 1 when it compacted, 0 when below the thresholds, GC
	// is off (rocksdb-blob-gc false) or no SST references a blob file, -1 on
	// an error, 2 when a compaction RocksDB runs on its own is in the way
	// (nothing done, no error: the pass tries again after its pause), 3 when
	// the step's largest possible output (the SST and the live values of
	// every blob file it may reference) plus a margin (a tenth of it and
	// blob_gc_step_margin_bytes) would leave less than min_free_percent of
	// the data dir free, or the free space cannot be read (nothing done, no
	// error: the pass ends and a later check tries again). The step counts
	// none of the files it replaces as freed: a compaction writes its output
	// before they go, and a local backup checkpoint hardlinks them until the
	// next backup (live on a tmpfs cluster, a pass right after a backup: the
	// master 5.3G -> 7.7G of 8G). min_free_percent 0 turns the check off.
	//
	// hold_options: the step leaves blob_garbage_collection_force_threshold
	// and _age_cutoff set to 1.0 after it (it sets them if no pass holds them
	// yet), and the steps after it, which find them held, do not set them
	// again. A caller that passes it must call blob_gc_pass_end when the pass
	// is over, on every path. Without it (the default) a step sets the two
	// options and restores them itself, if no pass holds them. Each SetOptions
	// stops every set for the duration of RocksDB's OPTIONS file write.
	int blob_gc_compact_step(double min_ratio, uint64_t min_garbage_bytes, int min_free_percent = 0, bool hold_options = false);
	// ends a pass: puts the two options back if a step held them. false when
	// that failed (they stay held, the next call tries again; logged).
	bool blob_gc_pass_end();
	// SetOptions calls the blob GC steps have made (set and restore)
	uint64_t get_blob_gc_set_options_calls()  { return this->_blob_gc_set_options.fetch(); }
	// true while a pass holds the two options set
	bool blob_gc_options_held()               { return __atomic_load_n(&this->_blob_gc_pass_open, __ATOMIC_ACQUIRE); }
	// SSTs (L1 and below) that reference a blob file: the steps of one pass
	// (each step moves the SST it compacts to the end of the order)
	int blob_referencing_ssts();
	uint64_t get_blob_gc_compactions()        { return this->_blob_gc_compactions.fetch(); }
	uint64_t get_blob_gc_compact_errors()     { return this->_blob_gc_compact_errors.fetch(); }
	uint64_t get_blob_gc_busy()               { return this->_blob_gc_busy.fetch(); }
	uint64_t get_blob_gc_low_space()          { return this->_blob_gc_low_space.fetch(); }
	uint64_t get_blob_gc_last_need() const {
		pthread_mutex_lock(&this->_mutex_blob_gc_last_error);
		const uint64_t n = this->_blob_gc_last_need;
		pthread_mutex_unlock(&this->_mutex_blob_gc_last_error);
		return n;
	}
	static const uint64_t blob_gc_step_margin_bytes = 64ULL << 20;
	std::string get_blob_gc_last_error() const {
		pthread_mutex_lock(&this->_mutex_blob_gc_last_error);
		const std::string e = this->_blob_gc_last_error;
		pthread_mutex_unlock(&this->_mutex_blob_gc_last_error);
		return e;
	}
	// TEST SEAMS (unit tests only): flush the memtable; flush and compact
	// the whole default family down to the bottom level
	int flush_for_test();
	int compact_for_test();
	// TEST SEAMS: the SST size a compaction splits its output at (before
	// open; small values give a small copy several SSTs), and the names of
	// the default family's SSTs below L0
	void set_target_file_size_for_test(uint64_t bytes) { this->_options.target_file_size_base = bytes; }
	// the next blob_gc_compact_step finds its CompactFiles refused with
	// Status::Aborted, as when another compaction is in the way, or (io)
	// failed with Status::IOError, a failure the step counts
	void set_blob_gc_abort_once_for_test(bool io = false) { this->_blob_gc_abort_once_for_test = true; this->_blob_gc_ioerror_for_test = io; }
	// blob_gc_compact_step sees this free space and capacity instead of the
	// data dir's (avail -1: back to the real ones)
	void set_blob_gc_space_for_test(int64_t avail, uint64_t capacity) { this->_blob_gc_space_avail_for_test = avail; this->_blob_gc_space_capacity_for_test = capacity; }
	// blob_gc_compact_step takes this as the step's largest output instead
	// of the estimate from the pick (-1: back to the estimate)
	void set_blob_gc_step_need_for_test(int64_t need) { this->_blob_gc_step_need_for_test = need; }
	std::vector<std::string> sst_files_for_test();
	// the RocksDB options the next open() uses, for measurement programs that
	// try a setting before it becomes a default (test/experiments only)
	rocksdb::Options& options_for_experiment() { return this->_options; }
	// a RocksDB integer property of the default family (unit tests only)
	uint64_t int_property_for_test(const char* name) {
		uint64_t v = 0;
		return this->_db != NULL && this->_db->GetIntProperty(name, &v) ? v : UINT64_MAX;
	}
	// write one record into the replication meta family (measurement programs:
	// an unflushed record there keeps every WAL since it was written alive until
	// max_total_wal_size flushes the family)
	int put_meta_raw_for_test(const std::string& key, const std::string& value) {
		return this->_db != NULL && this->_cf_meta != NULL && this->_db->Put(this->_write_options, this->_cf_meta, key, value).ok() ? 0 : -1;
	}
	// write a raw default-family record (unit tests only: a record get()
	// cannot decode)
	int put_raw_for_test(const std::string& key, const std::string& value) {
		return this->_db != NULL && this->_db->Put(this->_write_options, key, value).ok() ? 0 : -1;
	}
	// Blob garbage collection (ini rocksdb-blob-gc, default on); takes
	// effect at the next open
	// test only: close() leaves no count record (the state a crash leaves)
	// rc81 rollback compatibility: arming is refused unless a test (of the armed paths) allows it
	static void set_allow_durable_count_arm_for_test(bool on);
	void set_count_record_on_close_for_test(bool on) { this->_count_record_on_close = on; }
	/** test seams: the exact key scan fails (IOError); whether the count is known exact */
	void set_count_scan_fail_for_test(bool on) { this->_count_scan_fail_for_test = on; }
	// test seam: the key scan of the staging copy's open (called on the live copy) fails once
	void set_staging_open_scan_fail_for_test(bool on) { this->_staging_open_scan_fail_for_test = on; }
	bool count_is_exact_for_test() const { return this->_count_exact; }
	void set_blob_gc(bool on) { this->_blob_gc = on; this->_options.enable_blob_garbage_collection = on; }
	bool get_blob_gc() const { return this->_blob_gc; }
	// Slave side: replace the live DB with the received checkpoint (staging
	// dir is renamed into place under the whole-storage write lock — readers
	// and writers are excluded for the swap) and seed the replication cursor
	// to the checkpoint's sequence. The master identity token travels INSIDE
	// the checkpoint (reserved key), so lineage is inherited automatically.
	// `seed` (the cross-cluster snapshot PUSH onto a destination master, not a
	// replica's pull): the copy this replaces and its successor are recorded
	// as a receipt (pred -> succ, the inherited epoch) in the bulk chain, in
	// the same synced batch as the restore marker, and the epoch reason is
	// "seed" — the operator's authoritative history follows a seed only
	// through that receipt.
	// `hold_for_tail` (the push receiver, whose WAL tail follows the swap): the
	// restore is NOT complete at the swap. The incomplete-restore sentinel is
	// kept and the copy counts as part-way (snapshot_tail_pending: no
	// promotion, no read source, copy_partial reported) until
	// complete_snapshot_tail(); a crash before that discards the copy at open.
	// carried_count >= 0: the live-key count the source states for this checkpoint (counts_from_snapshot
	// below); it replaces the receiver's full key scan when the checkpoint's own counter confirms it,
	// otherwise the receiver scans as before. -1 = none sent (an older source).
	int swap_in_snapshot(const string& staging_dir, uint64_t checkpoint_seq, bool seed = false, bool hold_for_tail = false,
			const string& expect_restore_id = string(), int64_t carried_count = -1);
	// a restore id passed where hold_for_tail stands (a string literal converts
	// to bool) must not compile
	int swap_in_snapshot(const string& staging_dir, uint64_t checkpoint_seq, bool seed, const char* expect_restore_id) = delete;
	// swap_in_snapshot in two steps, for the external standby's reverse dial (design 4.2).
	// verify_staged_snapshot: every check that does not touch the live copy (the staged
	// checkpoint opens read-only and carries a source epoch); takes no lock and may be slow.
	// commit_staged_snapshot: the swap itself (restore sentinel, directory swap, one synced
	// batch with the completion marker, cursor and source identity); the caller holds its
	// fencing lock and has checked its token. swap_in_snapshot is the two in a row.
	// `epoch` / `master_id` (optional) get the history the staged checkpoint carries.
	// A seed's stages after the transfer, told to the standby's status ("verify", "restore", "count"): called
	// on the thread that runs verify_staged_snapshot / the commit, so the hook must not block. Set by the one
	// thread that seeds, before the call, and cleared after (an empty function = none).
	void set_install_stage_hook(boost::function<void (const char*)> h) { this->_install_stage_hook = h; }
	int verify_staged_snapshot(const string& staging_dir, string* epoch_out = NULL, string* master_id_out = NULL);
	int commit_staged_snapshot(const string& staging_dir, uint64_t checkpoint_seq, int64_t carried_count = -1);
	// Source side: the live-key count that holds AT the sequence of a checkpoint this node created.
	// It is read from the checkpoint itself (the durable counter is written in the same batch as the
	// data, so it is exact for the checkpoint's sequence), never from the live in-memory count, which
	// is moved by writes after the checkpoint. 0 = n set; -1 = none can be stated exactly (no counter,
	// a counter of another copy or format, unreadable): the checkpoint is then sent without a count.
	int read_checkpoint_count(const string& checkpoint_dir, uint64_t& n);
	// the tail was received, verified and applied up to WEND: the copy is whole
	int complete_snapshot_tail();
	// the tail failed (bad batch, lost connection, no WEND): the swapped copy
	// is discarded (hard_reset: an empty copy, as before the push); if that
	// fails it stays unfit (no master, no source, no read binding, copy_partial)
	// and the next start discards it
	void abandon_snapshot_tail(const char* why);
	bool snapshot_tail_pending();
	// Rewrite a WAL-tail batch of the SOURCE for this copy. Column families are
	// matched by what they ARE, not by the source's numeric ids: the default
	// family maps to ours; the source's replication-metadata family (whose id
	// this copy dropped and recreated at the swap) is not applied — that data is
	// in the source's sequence space and the swap resets it. Reserved keys of
	// the default family are not applied either (this copy's own identity and
	// cursor). Anything else (an unknown family, a merge, a range delete)
	// refuses the batch: returns -1 with the reason in `why`.
	int rewrite_snapshot_tail_batch(const rocksdb::WriteBatch& in, rocksdb::WriteBatch& out, string& why);
	// Prepare (wipe + mkdir) the receive-side staging dir and return its
	// path. Kept inside storage so callers never hand-construct DB paths.
	int prepare_snapshot_staging(string& out_dir);
private:
	int _swap_in_verified(const string& staging_dir, uint64_t checkpoint_seq, bool seed, bool hold_for_tail, const string& expect_restore_id, int64_t carried_count);
public:
	// Remove the receive staging dir (after a failed or refused bootstrap, so
	// the fallback full dump does not run next to an abandoned copy).
	int remove_snapshot_staging(const string& path);

	virtual type get_type() {
		return this->_type;
	};
	virtual bool is_capable(capability c);

	// RocksDB-specific methods for WAL replication
	uint64_t get_latest_sequence_number();
	// Read WAL updates from a sequence. max_batches/max_bytes bound what is
	// materialised: without them the whole backlog of a far-behind reader is
	// pulled into memory before a single byte is sent (design §4, condition
	// 7). 0 means unbounded, which is what the reconstruction path still
	// asks for. `more` says whether the iterator had further updates.
	// applied_through (0 = off): the reader already holds every sequence up
	// to it, so batches ending at or before it are neither returned nor
	// counted against the bounds (RocksDB starts at the batch HOLDING
	// seq_number; re-sending it could spend a whole bounded slice). A batch
	// is left out only when ALL of it is at or before applied_through; a
	// batch the reader holds part of is sent whole. max_bytes is checked
	// BEFORE each batch is kept: a batch that would carry the slice past
	// max_bytes is left for the next slice, except that an empty slice takes
	// its first batch whole whatever its size (a batch is never split). A
	// slice is therefore at most max(max_bytes, its first batch)
	// (test_follow_slice_applied_through_boundaries).
	int get_updates_since(uint64_t seq_number, vector<pair<uint64_t, rocksdb::WriteBatch>>& updates,
		uint64_t max_batches = 0, uint64_t max_bytes = 0, bool* more = NULL,
		uint64_t applied_through = 0, uint64_t max_batch_bytes = 0, wal_read_stats* stats = NULL,
		bool tail_reuse = false);
	// tail_reuse (a follower's poll, op_repl_sync_wal): RocksDB serves a read
	// from a position by reading the WAL file that holds it from its FIRST
	// byte, checking every record's CRC, so a poll of a caught-up follower cost
	// as much as the live WAL is long (256 MB at the default bound: the master's
	// CPU grew with the WAL while its slaves' did not). With tail_reuse the
	// iterator a poll ended on is kept, for the next poll of the SAME position
	// (seq_number == applied_through == the last sequence it passed), and
	// continued: a poll then reads only what is new. Only that exact case
	// reuses; any other request, an iterator that ends in an error, and a
	// reused one that finds nothing while the log has moved on (the WAL
	// switched files: an iterator holds the files it was made with) read with a
	// fresh iterator, i.e. exactly as before. What is returned is the same as
	// the fresh read. Kept iterators are dropped when the handle is closed or
	// swapped, and after wal_tail_idle_ms unused (they hold their WAL file).
	uint64_t wal_tail_reused_for_test() const { return __atomic_load_n(&this->_wal_tail_reused, __ATOMIC_RELAXED); }
	// Idle kept iterators are also released by wal_pin_tick (run every second by
	// the storage check thread), so one whose follower went away does not pin
	// its WAL files until the next poll. TEST SEAMS: the idle limit, the number
	// kept, and a sweep on demand.
	void set_wal_tail_idle_ms_for_test(uint64_t ms) { this->_wal_tail_idle_ms = ms; }
	size_t wal_tail_kept_for_test() {
		pthread_mutex_lock(&this->_mutex_wal_tails);
		size_t n = this->_wal_tails.size();
		pthread_mutex_unlock(&this->_mutex_wal_tails);
		return n;
	}
	size_t wal_tail_sweep_for_test() { return this->_wal_tail_sweep(); }
	uint64_t wal_tail_fresh_for_test() const { return __atomic_load_n(&this->_wal_tail_fresh, __ATOMIC_RELAXED); }
	// A batch is taken from the iterator by move: nothing is copied into
	// `updates`, so the reader holds the slice plus the ONE batch the iterator
	// materialises (peak = max(max_bytes, first batch) + one batch, never more).
	// max_batch_bytes (0 = none) is a hard ceiling checked on the iterator's
	// batch before it is moved or kept: a larger one returns ERR_BATCH_TOO_LARGE
	// with `updates` cleared.
	// ---- COMMON APPLY RULE (design §3.3, §3.4, §3.5, §3.8) ----------------
	// Forwarded delivery of ONE change. Takes the apply lock in SHARED mode
	// plus this key's slot lock: forwarded changes stay concurrent with one
	// another and serialized per key, but never overlap the WAL applier's
	// window. The applied position is read INSIDE that section.
	virtual int apply_identified_change(const string& tag, entry& e, bool is_delete);

	apply_outcome apply_forwarded_change(const string& source_epoch,
		const string& incarnation, uint64_t label, entry& e, bool is_delete);

	// WAL delivery of one fetched batch, identified by the sequence RocksDB
	// gave it. Takes the apply lock EXCLUSIVELY, decodes the batch into
	// changes, decides each against the key's metadata and the earlier
	// changes of the same batch, and commits the survivors, their metadata,
	// the tombstone updates AND the new cursor in one WriteBatch — so a
	// crash between applying and recording the position cannot happen.
	// Returns 0 on success (counts filled), -1 when the batch was refused;
	// `refusal` then says why and nothing was written.
	int apply_wal_batch(const string& source_epoch, const string& incarnation,
		uint64_t base_seq, const rocksdb::WriteBatch& batch,
		uint64_t& applied, uint64_t& skipped, apply_outcome& refusal,
		uint64_t follow_generation = 0);
	// The same, for a run of consecutive fetched batches in ONE exclusive
	// window and ONE commit (one WriteBatch holding every surviving change,
	// its metadata and the final position). Every batch is decoded, decided
	// and contiguity-checked exactly as when applied one by one — each
	// against the position the earlier ones reached — so the result is the
	// same data, metadata, counts and position; only the per-batch lock,
	// commit and tombstone sweep are paid once. All or nothing: a refusal of
	// any batch writes nothing. `batches` is in source order.
	int apply_wal_batches(const string& source_epoch, const string& incarnation,
		const vector<pair<uint64_t, rocksdb::WriteBatch> >& batches,
		uint64_t& applied, uint64_t& skipped, apply_outcome& refusal,
		uint64_t follow_generation = 0);
	// D7: every stop/start of the follower bumps the generation; a batch
	// carrying an older non-zero generation is refused under the apply lock,
	// so a stopped follower that is still finishing its slice writes nothing.
	virtual uint64_t bump_follow_generation() { return __sync_add_and_fetch(&this->_follow_generation, 1); }
	uint64_t get_follow_generation() { return __sync_add_and_fetch(&this->_follow_generation, 0); }

	// Drop tombstones the applied position has passed (design §3.5). Bounded
	// and resumable: called from inside the applier's window, never as a
	// long sweep. Returns how many were dropped.
	uint64_t collect_tombstones(uint64_t budget = 256);
	// Repeated collect_tombstones passes (each under its own apply lock) until
	// every row has been seen or max_passes ran. The follower calls it once a
	// response has been applied, so a replica that caught up in few windows,
	// or that is idle, keeps no tombstone its position has passed.
	uint64_t collect_tombstones_until_swept(uint64_t budget = 256, unsigned max_passes = 16);
private:
	// Same, with _repl_apply_lock already held exclusively.
	uint64_t _collect_tombstones_locked(uint64_t budget);
	// blob_gc_compact_step: pick the SST to compact; whether the picked SST
	// was taken by another compaction (gone, or being compacted)
	// also the most the step compacting it can write (need, bytes)
	bool _blob_gc_pick(std::string& name, int& level_out, uint64_t& oldest, uint64_t& need);
	rocksdb::Status _blob_gc_restore_options();
	bool _blob_gc_pick_taken(const std::string& name);
public:
	/**
	 *	Tombstone count (pf-dev 2026-10-20: the full metadata scan used to
	 *	run inside EVERY plain `stats`, ~15 s and ~0.7 core on a replica with
	 *	millions of identity records). The live count is now a DELTA counter,
	 *	like curr_items: seeded by an exact scan of the metadata family
	 *	whenever a DB handle is opened (_open_db: open, reopen, swap, staging
	 *	switch, resets; the duration is logged), 0 when the family is
	 *	recreated empty, and moved after every SUCCESSFUL metadata write,
	 *	inside the same locks as the write (forwarded change, decoded WAL
	 *	batch with its in-batch overlay, raw replicated batch, tombstone GC).
	 *	absent / not deleted -> deleted +1, deleted -> not deleted / absent -1,
	 *	deleted -> deleted 0; a refused or failed write moves nothing. It is
	 *	in memory only: a crash loses nothing that the open-time scan does not
	 *	restore. A delta that would go below zero, or a failed seed scan,
	 *	marks the count INVALID (reported unknown, never 0) until the next
	 *	seed.
	 *
	 *	VALIDITY ACROSS COPY CHANGES AND CLOSE. The live count describes the
	 *	metadata family of the copy that is open now. Every step that destroys
	 *	that family marks the count INVALID first (_close_db — every copy
	 *	switch, reset and reopen goes through it — and the drop of the family
	 *	in adopt_history / swap_in_snapshot); it becomes valid again only by
	 *	the exact seed at the end of _open_db or by a freshly created empty
	 *	family (0). A failed reopen or recreate leaves it invalid. Value and
	 *	validity are one pair under _tomb_live_mutex, a leaf mutex held for a
	 *	few loads and stores, never across I/O or another lock: a reader sees
	 *	the old copy's count (the change had not begun), unknown, or the new
	 *	copy's count — never an old value with a new validity. Plain stats
	 *	takes only this mutex, never the whole-DB lock.
	 *
	 *	A replicated raw batch whose counts cannot be computed (a read error
	 *	other than NotFound, Merge / DeleteRange, a batch that cannot be
	 *	walked) is REFUSED before its write: no partial delta is applied.
	 *
	 *	* get_repl_tombstones_live: O(1); false = invalid.
	 *	* count_repl_tombstones: the EXACT count for verification, a full
	 *	  scan under one RocksDB snapshot (O(N)), one at a time ("busy"),
	 *	  giving way to a copy change waiting for the whole-DB lock
	 *	  ("cancelled"), and an error if the iterator ends badly
	 *	  ("incomplete"). It does not touch the live counter.
	 */
	int count_repl_tombstones(uint64_t& n, std::string& why);
	/** true only for a database born under this code that has taken no client write */
	bool is_pristine();
	/**
	 *	Restore reservation (the receiver of a restore push). reserve_restore is a
	 *	compare-and-swap of the first-write marker from "pristine" to
	 *	"restore_reserved:<id>", persisted before it returns, under the lock that
	 *	_note_user_write takes: 0 = reserved, 1 = not pristine (written, or held by
	 *	another restore), -1 = error. While reserved every client write is refused
	 *	(the marker never becomes "written"). release_restore puts "pristine" back,
	 *	only if the reservation is still this id's. restore_reservation_held asks
	 *	the same question. A reservation found at open is resolved there (empty ->
	 *	pristine, else written).
	 */
	int reserve_restore(const std::string& id);
	int release_restore(const std::string& id);
	bool restore_reservation_held(const std::string& id);
	virtual bool is_restore_reserved();
	bool get_repl_tombstones_live(uint64_t& n);
	/** exact count for tests; returns (uint64_t)-1 on failure */
	uint64_t get_repl_tombstones();
	/** test seams: scans started so far; a hook called every 1024 entries */
	uint64_t get_repl_tombstone_scans() { return __sync_add_and_fetch(&this->_tomb_scans, 0); }
	void set_tombstone_scan_hook(void (*hook)(storage_rocksdb*)) { this->_tomb_scan_hook = hook; }
	void set_tombstone_scan_fail_for_test(bool on) { this->_tomb_scan_fail_for_test = on; }
	int debug_wholelock_writers_waiting() { return __sync_add_and_fetch(&this->_wholelock_writers_waiting, 0); }
	void debug_tomb_add(int64_t d) { this->_tomb_add(d, "test"); }
	/** test seam: the raw-batch count handlers' DB reads fail (IOError):
	    1 = the curr_items handler, 2 = the tombstone handler, 0 = off */
	void set_count_get_fail_for_test(int which) { this->_count_get_fail_for_test = which; }
private:
	/** the whole-DB lock in write mode for a COPY change: first marks a
	    writer as waiting, so a running exact count stops */
	void _wholelock_wrlock_copy_change();
	volatile int				_wholelock_writers_waiting;
	pthread_mutex_t				_tomb_count_mutex;		// one exact count at a time (trylock)
	uint64_t					_tomb_scans;
	void						(*_tomb_scan_hook)(storage_rocksdb*);
	bool						_tomb_scan_fail_for_test;
	/** the live delta counter (see above): value and validity, one pair
	    under _tomb_live_mutex (a leaf) */
	pthread_mutex_t				_tomb_live_mutex;
	// the handle whose first-write marker is known to be settled (see _note_user_write)
	rocksdb::DB*				_user_write_known_db;
	int _note_user_write();
	// open-time resolution of a restore reservation left by a process that died
	int _recover_restore_reservation();
	bool _restore_reservation_is(const string& id);
	int64_t						_tomb_live;
	bool						_tomb_live_valid;
	int							_count_get_fail_for_test;
	boost::function<void (const char*)>	_install_stage_hook;
	void _install_stage(const char* name) { if (this->_install_stage_hook) this->_install_stage_hook(name); }
	rocksdb::Status _count_batch(const rocksdb::WriteBatch& batch, rocksdb::WriteBatch::Handler& h, rocksdb::WriteBatch::Handler& th);
	// durable count S1: the single strip of the counter namespace for a batch this node did not build
	rocksdb::Status _strip_received_batch(const rocksdb::WriteBatch& batch, rocksdb::WriteBatch& stripped,
		const rocksdb::WriteBatch*& use, size_t& counter_ops, string& why);
	void _tomb_add(int64_t delta, const char* where);
	bool _tomb_live_known_zero();
	void _tomb_set(uint64_t n, bool valid, const char* why);
	/** exact scan of the metadata family into the live counter (DB handle
	    held by the caller) */
	void _seed_repl_tombstones_by_scan(const char* why);
public:
	// Test-only accessor: lets a unit test build a batch that targets the
	// replication-metadata family, which is what a source that has applied
	// deliveries carries in its own WAL.
	rocksdb::ColumnFamilyHandle* debug_meta_cf() { return this->_cf_meta; }

	uint64_t get_repl_forward_applied()   { return this->_repl_forward_applied.fetch(); }
	uint64_t get_repl_forward_skipped()   { return this->_repl_forward_skipped.fetch(); }
	uint64_t get_repl_wal_applied()       { return this->_repl_wal_applied.fetch(); }
	uint64_t get_repl_wal_skipped()       { return this->_repl_wal_skipped.fetch(); }
	uint64_t get_repl_decode_refused()    { return this->_repl_decode_refused.fetch(); }
	uint64_t get_repl_apply_lock_count()   { return this->_repl_apply_lock_count.fetch(); }
	uint64_t get_repl_apply_lock_hold_us() { return this->_repl_apply_lock_hold_us.fetch(); }
	uint64_t get_repl_apply_lock_hold_us_max()   { return __sync_fetch_and_add(&this->_repl_apply_lock_hold_us_max, 0); }
	uint64_t get_repl_apply_lock_wait_us_max()   { return __sync_fetch_and_add(&this->_repl_apply_lock_wait_us_max, 0); }
	uint64_t get_repl_forward_lock_wait_us_max() { return __sync_fetch_and_add(&this->_repl_forward_lock_wait_us_max, 0); }
	uint64_t get_repl_tombstones_dropped(){ return this->_repl_tombstones_dropped.fetch(); }

	int apply_batch(const rocksdb::WriteBatch& batch);
	int apply_batch_with_lsn(const rocksdb::WriteBatch& batch, uint64_t master_lsn);
	// the slot locks of a replicated batch (same order as set())
	std::vector<int> _lock_batch_slots(const rocksdb::WriteBatch& batch);
	void _unlock_batch_slots(const std::vector<int>& idx);
	int _apply_batch_with_lsn_locked(const rocksdb::WriteBatch& batch, uint64_t master_lsn);
	static bool validate_batch_rep(const rocksdb::WriteBatch& batch);
	uint64_t get_repl_last_lsn();
	uint64_t _get_repl_last_lsn_locked();
	// Test only (NULL in production, one pointer test): called by get_repl_last_lsn
	// between the _db NULL check and its use, to hold a reader inside that window.
	static void (*_test_hook_reader_checked)();
	// Test only (NULL in production): called by reap_expired between its scan
	// and its deletes, with the whole-lock still held for read.
	static void (*_test_hook_reap_scanned)();
	// Test only (NULL in production): called by continuation_observe_source_epoch
	// before it deletes the continuation evidence, with the whole-lock held for
	// read and the generations lock held.
	static void (*_test_hook_continuation_before_delete)();
	// Durably overwrite the replication cursor (kReplLastLsnKey). Used to
	// seed the cursor after a full-dump reconstruction so the next WAL
	// sync can be incremental. Returns 0 on success, -1 on write failure.
	int set_repl_last_lsn(uint64_t lsn);

	// Master identity token access. `get_master_id()` returns this DB's
	// token (set at open(); empty only if open() was never called or
	// failed). `set_master_id()` overwrites and persists a new token,
	// used after a successful full dump or reconstruction from a different
	// master to adopt that master's lineage. Returns a copy (not a
	// reference) because the token can be rewritten concurrently by the
	// reconstruction thread; see _mutex_master_id.
	string get_master_id() const;
	string get_source_epoch();
	string get_source_epoch_reason();
	string get_incarnation();
	// Rebuild evidence (see _rebuilt_from_*). clear_rebuilt_from() durably
	// removes it (0 on success); set_rebuilt_from() durably records it (0 on
	// success; on failure the evidence stays absent, never half-written).
	string get_rebuilt_from_master_id();
	string get_rebuilt_from_epoch();
	int clear_rebuilt_from();
	int set_rebuilt_from(const string& master_id, const string& epoch);
	// R3-D: a rebuild attempt starts — the evidence stops being advertised
	// (no evidence is visible while the copy may change) but is kept,
	// durably and separately, as what the STORED copy is, so the protection
	// rule can still judge it after a restart. Cleared as soon as the stored
	// copy changes (truncate, swap, merge dump, a change of the local
	// history) and replaced when new evidence is recorded. 0 on success.
	string get_copy_id();
	// false: the reserved key and COPY_ID disagree (or the second write
	// failed) — not a normal healthy copy (design §2)
	bool copy_identity_consistent();
	// new uuid, generation 1 (a different copy); bump = same uuid, +1
	int new_copy_identity(const char* why);
	int bump_copy_generation(const char* why);
	// Replace the live copy with the verified, durable staging copy
	// data_dir/staging-<attempt> whose COPY_ID is `expected_new_id` (design
	// §4.1). The old copy is kept as data_dir/retained-<attempt>. 0 on success;
	// on failure the live copy is whatever the recovery table restores.
	int switch_to_staging(const string& attempt, const string& expected_new_id);
	// --- staging (design §3) ---
	// A new attempt id (also names staging-/retained- directories).
	static string new_attempt_id();
	// The WAL spool of an in-cluster concurrent seed lives BESIDE the staging copy, on the data dir's filesystem:
	// <data_dir>/rebuild-spool-<attempt>. The prefix is its own (a standby's seed-spool-* directories share a data dir
	// with nothing of this), and storage open removes what an earlier process left.
	static const char* rebuild_spool_prefix() { return "rebuild-spool-"; }
	string rebuild_spool_path(const string& attempt) const { return this->_data_dir + "/" + rebuild_spool_prefix() + attempt; }
	// Open a separate instance on data_dir/staging-<attempt>: a NEW empty
	// directory (existing_files=false; refused if it exists) or the files a
	// snapshot transfer just wrote there (existing_files=true). It always gets
	// a new copy identity. NULL on failure (nothing left behind for a new dir).
	// carried_count >= 0: the live-key count the source stated for the received checkpoint (existing_files only);
	// used, with no scan, only if the checkpoint's own counter confirms it (see open)
	storage_rocksdb* open_staging(const string& attempt, bool existing_files, int64_t carried_count = -1);
	// Create the EMPTY directory data_dir/staging-<attempt> (refused if it
	// exists or is on another filesystem), for a transfer to write into.
	int make_staging_dir(const string& attempt, string& path);
	bool is_staging() const { return this->_staging; }
	void set_rebuild_reserve_bytes(int64_t b) { this->_rebuild_reserve_bytes = b; }
	int64_t get_rebuild_reserve_bytes() const { return this->_rebuild_reserve_bytes; }
	void set_rebuild_blocked(const string& why);
	string get_rebuild_blocked();
	void note_staged_result(bool switched);
	bool is_snapshot_serving();
	// outcome: 0 served, 1 refused, 2 aborted; `what` = reason
	void note_capture(int outcome, const string& what);
	void get_capture_stats(uint64_t& served, uint64_t& refused, uint64_t& aborted, string& last);
	void set_rebuild_parked(bool b);
	bool is_rebuild_parked();
	// true if it was parked (the next attempt re-checks everything)
	bool resume_rebuild();
	// the operator's grant to discard this redundant copy (see copy_discard_grant.h);
	// held in memory only (a restart loses it), cleared by a plain resume
	void set_discard_grant(const discard_grant& g);
	bool take_discard_grant(discard_grant& g);
	void clear_discard_grant();
	// the staged-rebuild attempt counter (a grant is bound to it) and the
	// operator-verdict wait before the first capacity check of an attempt
	uint64_t get_rebuild_attempt();
	void note_rebuild_attempt_started();
	void begin_verdict_wait();
	void end_verdict_wait();
	bool is_awaiting_verdict();
	bool is_verdict_released();
	bool has_discard_grant();
	bool is_copy_discarded();
	uint64_t get_redundant_discards();
	void note_redundant_discard();
	// concurrent seed, receiving side of the in-cluster rebuild: the options and what the stats show
	void set_seed_receive(bool concurrent, uint64_t spool_max_bytes, int max_lag_s, uint64_t reader_max_bps);
	struct seed_receive_config {
		bool		concurrent;
		uint64_t	spool_max_bytes;
		int			max_lag_s;
		uint64_t	reader_max_bps;
	};
	seed_receive_config get_seed_receive();
	struct seed_receive_stats {
		bool		active;				// a reader of this node's rebuild runs now
		uint64_t	spool_bytes;
		uint64_t	reader_lag_seconds;
		std::map<std::string, uint64_t>	aborted;	// seed_aborted_total{reason}
	};
	void get_seed_receive_stats(seed_receive_stats& out);
	void note_seed_receive(bool active, uint64_t spool_bytes, uint64_t lag_s);
	void note_seed_aborted(const std::string& reason);
	// The source refused this node's concurrent seed for lack of space ("busy space"): while the source is the same
	// history (master_id, epoch), the next rebuild attempts offer no seed token (the serial rebuild; the source serves
	// it under its whole-serve pin, with no space admission). Held in memory: it outlives attempts, a park and the
	// handler; cleared by a completed reconstruction and by another source.
	void note_seed_space_refusal(const std::string& master_id, const std::string& epoch);
	// false = refused before by this very source. Another source clears the record.
	bool seed_offer_allowed(const std::string& master_id, const std::string& epoch);
	void clear_seed_space_refusal();
	void set_rebuild_in_flight(bool b);
	bool is_rebuild_in_flight();
	// peaks: start a measurement window, sample (at most once a second unless
	// forced), read. serve = the source side (snapshot / dump being served).
	void peaks_begin(bool serve);
	void peaks_sample(bool serve, bool force = false);
	void peaks_get(bool serve, uint64_t& data_dir_max, int64_t& memory_max, int64_t& min_available,
		uint64_t& data_dir_start, uint64_t& samples);
	bool is_quarantined() const { return this->_quarantined; }
	// one synchronized snapshot of the flag and its reason
	bool switch_unresolved_snapshot(string& why);
	bool is_switch_unresolved() { string w; return this->switch_unresolved_snapshot(w); }
	// receipts of completed bulks, "<pred> <succ> <epoch>" per line
	string get_bulk_chain();
	string _get_bulk_chain_locked();
	int recover_bulk_pending();
	bool has_bulk_pending();
	bool promotion_forbidden(std::string& why);
	int check_partition_binding(const std::string& want, bool as_master, std::string& why);
	// "" = no binding recorded (or unreadable: see the -1 of the check)
	string get_partition_binding();
	bool is_restored_unverified();
	// "partition=<p>" ... fields of a binding; false when malformed
	static bool parse_partition_binding(const string& b, std::map<string, string>& out);
	// a checkpoint's binding, read-only (flared --checkpoint-binding)
	static int checkpoint_binding(const string& dir, string& binding, bool& restored_unverified);
	// decision 2026-10-08: data_dir/copy.partial — the live copy is being (or
	// was left) changed part-way by a merging dump. Written durably BEFORE the
	// first change, removed only on confirmed success; survives a crash.
	int mark_copy_partial(const char* why);
	int clear_copy_partial(const char* why);
	bool is_copy_partial();
	// design §7: an explicit, one-shot approval to discard ONE named copy.
	// operation: discard-retained | discard-quarantine | discard-before-copy.
	// request_id is recorded durably BEFORE anything is deleted and with its
	// result after: the same request id never runs twice (also across a crash
	// between the two records). discard-before-copy needs `may_discard_live`
	// (the caller checked this node is neither a master nor an Active slave). `result` is one of
	// applied, already:<recorded>, refused:<reason>. 0 = answered.
	// `gate` (discard-before-copy): held from its recheck until the
	// copy.discarded marker is durable; a recheck that fails refuses with
	// its reason and nothing is written or deleted.
	int discard_copy(const string& request_id, const string& operation, const string& copy_id,
		bool may_discard_live, string& result, discard_commit_gate* gate = NULL);
	static const char* const kApprovalsFile;
	uint64_t get_staged_switched();
	uint64_t get_staged_abandoned();
	// The source epoch the staged files carried (received checkpoint), "" if none.
	string get_staging_found_epoch() const { return this->_staging_found_epoch; }
	// Staging only: this copy follows (master_id, epoch) from `cursor` on
	// (epoch "" = a source without epochs: the copy keeps its own) —
	// drops inherited replication metadata and rebuild evidence, mints a new
	// incarnation, one synced batch. 0 on success.
	int adopt_history(const string& master_id, const string& epoch, uint64_t cursor);
	// Staging only: flush, sync the WAL, close, fsync the copy's directory
	// and data_dir. After this the copy is durable and closed. 0 on success.
	int seal();
	// Remove data_dir/staging-<attempt> (an abandoned attempt). 0 on success.
	int remove_staging(const string& attempt);
	// After a switch: record in retained-<attempt> what replaced it (the new
	// copy id and the source it was verified against). Durable. 0 on success.
	int record_retained(const string& attempt, const string& master_id, const string& epoch);
	// Names of retained-* directories present (attempt ids).
	vector<string> list_retained();
	// bytes under data_dir entries whose name starts with `prefix`
	// (retained-, quarantine-, staging-): what the copies kept here take
	uint64_t bytes_with_prefix(const string& prefix);
	// Design §8: delete every retained copy whose four conditions hold
	// (record present; live copy id = the one that replaced it and the
	// identity is consistent; the read source bound eligible to the recorded
	// lineage and history; this replica Active in its own map). Returns the
	// number removed; `report` says why each one was kept.
	int reap_retained(const string& bound_master_id, const string& bound_epoch, bool bound_eligible, bool own_active, string& report);
	int suspend_rebuilt_from();
	int clear_suspended_rebuilt_from();
	string get_suspended_rebuilt_from_master_id();
	string get_suspended_rebuilt_from_epoch();
	// The rule for recording it, stated once: only a clean rebuild (the
	// local copy was truncated first) whose dump succeeded, from a source
	// that advertised a non-empty identity that did not change between the
	// start and the end of the dump.
	static bool rebuild_evidence_valid(bool truncated, bool dump_ok,
		const string& start_master_id, const string& start_epoch,
		const string& end_master_id, const string& end_epoch);
	// Mint, persist and publish a fresh identity. 0 on success; on failure
	// the generations become UNAVAILABLE (fail closed) and -1 is returned.
	int advance_source_epoch(const char* reason = "unspecified");
	int advance_incarnation();
	bool generations_broken() const;
	int set_master_id(const string& id);
	// Mint and persist a brand-new master_id (fresh UUID). Called at
	// promotion to master when this node carries a replication cursor from a
	// former master's sequence space (repl_last_lsn > latest_sequence_number),
	// so same-lineage slaves see a clean lineage break and take a correct full
	// dump instead of stranding on lsn_ahead / the #14 truncate-skip. See the
	// call site in cluster::_shift_node_role.
	int regenerate_master_id();

	// WAL sync observability. All counters are monotonically increasing
	// (except get_resync_failure_count() which is the current streak,
	// reset to zero on success). Readers should treat each call as a
	// point-in-time sample.
	uint64_t get_wal_sync_success()           { return this->_wal_sync_success.fetch(); }
	uint64_t get_wal_sync_lsn_purged()        { return this->_wal_sync_lsn_purged.fetch(); }
	uint64_t get_wal_sync_lsn_ahead()         { return this->_wal_sync_lsn_ahead.fetch(); }
	uint64_t get_wal_sync_master_id_mismatch(){ return this->_wal_sync_master_id_mismatch.fetch(); }
	uint64_t get_wal_sync_apply_failure()     { return this->_wal_sync_apply_failure.fetch(); }
	uint64_t get_wal_sync_other_error()       { return this->_wal_sync_other_error.fetch(); }
	uint64_t get_wal_sync_crc_mismatch()      { return this->_wal_sync_crc_mismatch.fetch(); }
	uint64_t get_wal_fallback_to_dump()       { return this->_wal_fallback_to_dump.fetch(); }
	uint64_t get_expire_reaped()              { return this->_expire_reaped.fetch(); }
	virtual void set_lazy_expiry_delete(bool on) { this->_lazy_expiry_delete = on; }
	bool get_lazy_expiry_delete() const       { return this->_lazy_expiry_delete; }
	uint64_t get_expire_filtered()            { return this->_expire_filtered.fetch(); }
	uint64_t get_snapshot_bootstrap()         { return this->_snapshot_bootstrap.fetch(); }
	void incr_snapshot_bootstrap()            { this->_snapshot_bootstrap.incr(); }
	uint64_t get_corruption_detected()        { return this->_corruption_detected.fetch(); }
	uint64_t get_hard_reset()                 { return this->_hard_reset.fetch(); }
	uint64_t get_rebuild_stale_discarded()    { return this->_rebuild_stale_discarded.fetch(); }
	void incr_rebuild_stale_discarded()       { this->_rebuild_stale_discarded.incr(); }
	// SPACE-AWARE REBUILD. A physical reseed stages the incoming copy next to
	// the local one, so a rebuild in place needs room for two copies; on tmpfs
	// that room is RAM counted against the container's memory limit.
	// Bytes of the local DB directory (the estimate of the incoming copy).
	uint64_t local_copy_bytes();
	// Bytes a wipe of the local copy is sure to release: allocated blocks
	// (not the logical size) of files with no other link. A lower bound.
	uint64_t reclaimable_copy_bytes();
	// Bytes free for a staging copy: free space under the data dir and, when
	// the data dir is tmpfs, the smaller of that and the cgroup memory
	// headroom (limit - current usage, which includes the tmpfs pages and
	// flared). No fixed margin: the configured reserve covers flared's growth.
	// -1 = unknown (no decision possible).
	int64_t rebuild_space_available();
	// True once a Corruption status has been seen on a write path; latched
	// until a successful hard_reset()/reopen clears it.
	bool is_corrupted()                       { return this->_corrupted; }
	// Verify every SST/blob checksum (RocksDB DB::VerifyChecksum). Returns 0
	// if clean, -1 on corruption (latches _corrupted + bumps the counter).
	// Expensive (reads all files) — driven by the opt-in storage-check thread.
	int verify_integrity();
	// In-process Case-A recovery: close the DB, remove the data directory,
	// reopen empty, reset counters, clear the corruption latch. Returns 0 on
	// success. The CALLER must ensure this node is not the last good copy
	// (only a SLAVE / a reconstructing node), because it discards all local
	// data unconditionally — reconstruction reseeds it afterwards.
	int hard_reset();
	// R3-D: a CORRUPT copy is not proof that nothing valuable is in it. Move
	// it aside (data dir / quarantine-<time>-<pid>) instead of deleting it,
	// then reopen empty. If it cannot be moved aside, NOTHING is deleted and
	// -1 is returned (the caller stops). `moved_to` names where it went.
	int quarantine_reset(string& moved_to);

protected:
	// Latch corruption from a write-path status. Returns status.ok() so call
	// sites can `if (!_note_write_status(st)) { ... }` inline.
	bool _note_write_status(const rocksdb::Status& status, const char* where);

	// ENOSPC hardening (see the .cc docstrings): prune named backups to the
	// newest `keep`, and the last-ditch empty-reopen used when a teardown/
	// reopen (swap_in_snapshot / hard_reset) fails.
	void _prune_named_backups(int keep);
	void _write_checkpoint_base(const string& path, uint64_t seq);
	int _emergency_reopen_empty(const char* who);

public:
	uint64_t get_resync_failure_count();

	// Observability mutators. Callers on the sync code paths invoke
	// these; tests may also call them directly to verify behavior.
	void incr_wal_sync_success()           { this->_wal_sync_success.incr(); }
	void incr_wal_sync_lsn_purged()        { this->_wal_sync_lsn_purged.incr(); }
	void incr_wal_sync_lsn_ahead()         { this->_wal_sync_lsn_ahead.incr(); }
	void incr_wal_sync_master_id_mismatch(){ this->_wal_sync_master_id_mismatch.incr(); }
	void incr_wal_sync_apply_failure()     { this->_wal_sync_apply_failure.incr(); }
	void incr_wal_sync_other_error()       { this->_wal_sync_other_error.incr(); }
	void incr_wal_sync_crc_mismatch()      { this->_wal_sync_crc_mismatch.incr(); }
	void incr_wal_fallback_to_dump()       { this->_wal_fallback_to_dump.incr(); }

	// Resync failure tracking. `notify_resync_result(true)` records a
	// successful resynchronization (WAL or full dump) and resets the
	// streak counter to 0. `notify_resync_result(false)` increments it
	// and returns the new value.
	uint64_t notify_resync_result(bool success);

	// Policy: configured threshold (0 = disabled) and helper that
	// answers "should the caller self-demote now, given the current
	// streak?". Separating the check from the update lets tests and
	// operators inspect state without side effects.
	void set_resync_failure_threshold(int threshold) {
		this->_resync_failure_threshold = threshold;
	}
	int get_resync_failure_threshold() const {
		return this->_resync_failure_threshold;
	}
	bool should_self_demote();

	// Phase D: WAL streaming limits. Set at startup from ini_option
	// and read by op_repl_sync_wal configured via handler_dump_replication.
	void set_wal_max_batch_bytes(uint64_t n) { this->_wal_max_batch_bytes = n; }
	// Bound on the LIVE WAL (RocksDB max_total_wal_size): past it the
	// memtables are flushed and the WAL switches files. Two costs pull on it.
	// A follower's poll is served by GetUpdatesSince, which reads the WAL file
	// holding the requested position from its start, so one memtable that never
	// flushed made every poll re-read tens of MB. And every flush the bound
	// causes writes an L0 file of whatever the memtables hold by then: with the
	// bound at 16 MB each flush was 16 MB, so L0 grew four times as fast as
	// with full 64 MB memtables, to 28-35 files of the 36 that stop writes
	// (kjob flare-rocksdb-write-stall: 22-26k sets/s of 650 B), while a bound
	// of at least 128 MB left the flush to the memtable (L0 at most 13).
	// The default, 256 MB, is above maxWriteBufferNumber x write buffer
	// (3 x 64 MB), the live WAL of a full set of memtables, so the memtable
	// decides when to flush and the bound only caps a family that is never
	// flushed otherwise (the replication meta family keeps the WAL alive).
	// The poll re-reads one WAL file, and a file ends with its memtable: a
	// bound of 256 MB or 1 GB costs a poll no more than 64 MB does (about
	// 55 ms against 20 ms at 16 MB, a follower, 5k sets/s). The bound is
	// a SOFT threshold: passing it only schedules a flush, and while the flush
	// is slow the live WAL keeps growing until the memtable limit stops writes
	// (measured: 1.01 x the bound with a flush that keeps up, up to 1.66 x =
	// 425 MB with every flush 20 s slower; budget bound + maxWriteBufferNumber
	// x write buffer, 448 MB at the defaults; write_stall_stats() has the live
	// size). A kill -9 replays the live WAL of that moment (about 5 s per GB at
	// 64 MB memtables; 20 s per GB with one huge memtable); on tmpfs it is
	// memory. Before open(); 0 =
	// RocksDB's own default. Archived WALs (TTL / size limit) are unaffected.
	void set_max_total_wal_size_mb(uint64_t mb) {
		this->_max_total_wal_size_mb = mb;
		this->_options.max_total_wal_size = mb * 1024 * 1024;
	}
	uint64_t get_max_total_wal_size_mb() const { return this->_max_total_wal_size_mb; }
	void set_wal_sync_bwlimit(int kbps)      { this->_wal_sync_bwlimit    = kbps; }
	void set_snapshot_bwlimit(int v)          { this->_snapshot_bwlimit = v; }
	void set_wal_sync_interval(int usec)     { this->_wal_sync_interval   = usec; }
	uint64_t get_wal_max_batch_bytes() const { return this->_wal_max_batch_bytes; }
	int get_wal_sync_bwlimit() const         { return this->_wal_sync_bwlimit; }
	int get_snapshot_bwlimit()                { return this->_snapshot_bwlimit; }
	int get_wal_sync_interval() const        { return this->_wal_sync_interval; }

	// Record a scan result and return the newly issued token. Any
	// prior outstanding token is discarded: only the most recent scan
	// can be acted upon, which keeps the invariant simple.
	string remember_orphan_scan(uint64_t node_map_version,
	                            uint64_t orphan_count,
	                            uint64_t orphan_bytes);

	// Look up an outstanding token and copy its recorded state into
	// `out`. Returns true if `token` matches the active outstanding
	// scan and has not expired (configurable window, default 300s).
	// On false, `out` is unchanged.
	bool lookup_orphan_scan(const string& token, orphan_scan_token& out);

	// Discard any outstanding token. Called implicitly after a
	// successful purge so the same token cannot be replayed.
	void clear_orphan_scan();

	// Validity window for an outstanding orphan scan token, in seconds
	// (default 300). Exposed so operators can tune how long a scan result
	// stays actionable and so tests can drive the TTL-expiry path without
	// a multi-minute sleep.
	void set_orphan_scan_ttl_seconds(time_t seconds) {
		this->_orphan_scan_ttl_seconds = seconds;
	}
	time_t get_orphan_scan_ttl_seconds() const {
		return this->_orphan_scan_ttl_seconds;
	}

	// Create a RocksDB Checkpoint (a consistent, hard-linked snapshot of
	// the live DB) under _data_dir + "/backups/<name>". `name` must be a
	// simple, non-empty identifier ([A-Za-z0-9._-], no leading '.', no
	// '/') — this is a path-traversal guard, since the name becomes a
	// directory component. On success returns 0 and sets out_path to the
	// checkpoint directory; on any failure returns -1. After a successful
	// checkpoint, prunes sibling backups down to the newest _backup_keep
	// by lexical name order (callers are expected to use sortable
	// timestamp-prefixed names so lexical order == chronological order).
	int create_named_backup(const string& name, string& out_path);

	// Retention: how many backups to keep under backups/ (default 7).
	void set_backup_keep(int n) { this->_backup_keep = n; }
	int  get_backup_keep() const { return this->_backup_keep; }

	// Wall-clock epoch of the last successful backup (0 = never).
	time_t get_last_backup_epoch() const { return this->_last_backup_epoch; }

	// Backup observability counters (monotonic).
	uint64_t get_backup_success() { return this->_backup_success.fetch(); }
	uint64_t get_backup_failure() { return this->_backup_failure.fetch(); }
	void incr_backup_success()    { this->_backup_success.incr(); }
	void incr_backup_failure()    { this->_backup_failure.incr(); }
};

}   // namespace flare
}   // namespace gree

#endif  // STORAGE_ROCKSDB_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent

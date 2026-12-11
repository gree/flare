# Design: an exact, durable live-key count that survives crashes

Status: DESIGN ONLY. No production behaviour changes with this document.
Base: `fix/node-startup-scan` at 8d4e6a60 (has the clean-shutdown count record
and the open-time exact scan). Issue: flare-durable-key-count.

## 1. Problem

`curr_items` is an in-memory counter (`storage_rocksdb::_curr_items`). It is
seeded at open and then moved by every write path. The seed is:

* the clean-shutdown record (`__flare_count_record`, valid only while its
  sequence number is still the latest), or
* otherwise an exact scan of the data family (`_count_live_keys`).

After a crash, a liveness kill or an OOM the record does not match, so the scan
runs. RocksDB 8.3.2 has no key-only iterator (`allow_unprepared_value` is not
available) and the iterator resolves a blob on every `Next`, so the scan reads
every value. Measured on a production copy (~72M keys, ~47 GB, values mostly in
blob files): 564-591 s cold. Key-range threads gave no gain (IOPS bound). The
metadata family cannot replace it: master-own writes create no metadata row, a
replicate-then-local-delete leaves a row, tombstones are collected, old copies
have none.

Goal: an exact count that is part of the data, so that the open after any stop
reads it instead of recomputing it.

## 2. What "live" means (must not change)

`curr_items` today counts exactly the keys that are **physically present in the
default column family and not reserved** (`is_reserved_key`: the `__flare_*`
keys and `restore_reserved:` rows are excluded). Consequences kept as they are:

* an expired but not yet reaped key is counted (the reaper's `remove()` is what
  lowers the count);
* a metadata-family row of the same key name is not an item;
* the delta of a write is decided by "was the key physically present before
  this write", read under the key's slot lock.

Every design below keeps that rule, so the durable count equals the value the
open-time scan returns, bit for bit. That equality is also the audit (§7).

## 3. Write paths that change the live-key set

Inventory from `src/lib/storage_rocksdb.cc` (all of them already compute the
delta for the in-memory counter; the design reuses that value, it adds no new
read):

| Path | Where | Delta source today |
|---|---|---|
| set / add / replace / cas / append / prepend / touch | `set()` | `_get_header` before `Put`; +1 when absent |
| incr / decr | `incr()` -> `set()` | same (nested `set`) |
| remove, and expiry on get | `remove()` (also called from `get()` on an expired key) | -1 when present |
| reaper | `reap_expired()` -> `remove()` | same |
| forwarded write | `apply_forwarded_change()` | `existed` probe under slot lock; data + metadata row in one batch |
| WAL-follow apply | `_apply_wal_batch_*` (items_delta) | `curr_items_delta_handler` + overlay |
| raw replicated batch | `apply_batch`, `apply_batch_with_lsn` | `curr_items_delta_handler` |
| snapshot install / copy switch | `_swap_in_verified` (exact scan), `switch_to_staging` (scan), `adopt_history` (scan) | whole-copy reseed |
| snapshot tail | `rewrite_snapshot_tail_batch` + apply | handler on the rewritten batch |
| restore | `_apply_restore_switch`, restore batch in `_swap_in_verified` | whole-copy reseed |
| discard / hard reset / quarantine / emergency reopen | `discard_copy`, `hard_reset`, `quarantine_reset`, `_emergency_reopen_empty` | counter reset to 0 |
| truncate / flush_all | `truncate()` (per-key `Delete`, then reset) | reset |

Important: today the in-memory counter moves AFTER `Write()` returns, outside
the batch. A crash between the write and the increment, or a process that never
seeds, is exactly the gap the scan covers. The durable count has to be in the
batch.

## 4. Options

Notation: N = live keys (72M), W = a write that creates or deletes a key
(overwrites have delta 0).

### (a) Absolute counter key, `Put(count, N+delta)` in the batch

* Write cost: no new read (existence is already known). One extra small Put per
  W.
* Correctness: the value written depends on the value the previous writer
  wrote. Writers on different key slots run concurrently, so the Put must be
  ordered with the Write: a global mutex held across `Write()` (serialises every
  W, defeats RocksDB's write groups, and with `rocksdb_sync_writes` puts an
  fsync per write inside the lock), or a lock-free "reserve the next value"
  that can commit out of order (a crash then keeps a value whose predecessors
  were lost). Replication has the same problem: the replica's batch cannot carry
  the master's absolute value.
* Verdict: rejected. The concurrency problem is exactly what option (c) removes.

### (b) Key-only column family, one small row per live key

* Write cost: one extra `Put`/`Delete` (key -> empty) per W in the same batch.
  No read needed for correctness (both are idempotent), but the delta is
  computed anyway for the in-memory counter. Memtable/WAL/compaction load grows
  by ~1 small row per created key; a delete writes a tombstone that survives
  until bottom-level compaction.
* Correctness: exact by construction, independent of any delta arithmetic; a
  lost or doubled delta is impossible. Replication: the replica would have to
  rewrite the master's key-CF ops like it rewrites metadata-CF ops today, or
  trust them (the key set of a replica can differ by forwarded writes), so the
  batch handlers need the same strip-and-recompute step as (c).
* Open: scan N small rows. Estimate (NOT measured): key ~40 B + overhead ~ 4-5
  GB of SST for 72M rows; a single sequential pass at 0.3-1 GB/s is
  roughly 10-60 s; `estimate-num-keys`-style properties are not exact. Open time
  is O(N) forever, just 10-50x smaller than today.
* Disk/memory: ~4-5 GB at 72M, plus bloom/index/filter memory (~100-200 MB), plus
  write amplification of a second LSM tree.
* Backfill: a full scan of the data CF (the 570 s pass), writing the key CF.
  Must run while writes continue, so each key needs a per-key reconciliation
  (write racing the scan) - doable under slot locks but intricate.
* Extra value: independent key set -> usable for key-only enumeration (dump,
  reaper scan, `iter_*`) and as the audit reference.

### (c) Merge-operator counter (deltas, commutative)

A reserved key `__flare_live_count` (a few shards, see §5.4) in the default
family, with a uint64/int64 **add** merge operator. Every W adds one
`batch.Merge(counter, +1/-1)` to the very WriteBatch that carries the data
change. Overwrites emit nothing.

* Write cost: no new read (delta already known); one ~20-30 B record in the WAL
  and memtable per W. Zero cost for overwrites. The merge does no read on the
  write path (no `max_successive_merges`, which would add one).
* Correctness under concurrency: addition commutes, so writers on different
  slots need no shared lock. The per-key delta is decided under that key's slot
  lock, as today. Atomic with the change: same batch, same sequence number, same
  WAL record.
* Crash consistency: recovery replays the WAL batch as a whole, so the counter
  and the data agree at every sequence number. This also holds for checkpoints:
  the counter in a checkpoint is exactly the count of that checkpoint.
* Open: `Get(counter)` resolves the operands: milliseconds. Partial merges are
  associative, so each flush/compaction collapses operands; the counter key
  never carries more than about one operand per SST/memtable.
* Disk/memory: ~16 B per shard per file; nothing at 72M.
* Risks: (1) the hot key in the memtable under concurrent inserts (mitigated by
  sharding, §5.4); (2) a replicated batch carries the SOURCE's counter merges
  and the receiver must drop them and write its own delta (§5.5), including a
  rolling-upgrade skew; (3) a counter that is wrong stays wrong - there is no
  structure to re-derive it from except a scan, hence the audit (§7).

### (d) Others considered

* **Periodic record + WAL tail replay**: the open reads the last record and
  replays the tail after its sequence. The replay needs the "before" state of
  each key, which is gone once the batch is applied; per-batch deltas as WAL
  `LogData` are lost when the WAL is recycled. A durable record that is merged
  with later deltas is option (c).
* **Counter in the metadata CF**: the CF is dropped and recreated on
  `adopt_history`/copy switch, so the counter would be lost on every switch. The
  default family is where `__flare_repl_last_lsn` already lives atomically with
  data; use it.
* **`rocksdb.estimate-num-keys`**: not exact (and blind to WAL-only keys, the
  reason for the scan in the first place).
* **A sidecar file / database**: cannot be atomic with the batch.

## 5. Recommendation: option (c), sharded merge counter

### 5.1 State

* `__flare_live_count_<i>` for i in 0..S-1 (S = 16): each value is a signed
  64-bit little-endian delta sum. Added to `is_reserved_key`, so `_count_live_keys`,
  `truncate`, dumps and the delta handlers keep ignoring them.
* `__flare_live_count_state`: `ready` | `backfilling:<E>` | absent. `ready` means
  the sum of the shards is exactly the live-key count. Absent on a non-empty
  copy means "unknown (old copy)".
* The merge operator `flare_int64_add` is registered on the default family
  (`ColumnFamilyOptions::merge_operator`) with `PartialMerge` implemented, so
  the existing data keys are unaffected (they are never merged). `kDefault`
  options are also used when reading read-only checkpoints
  (`open_read_only_all_cfs`): the operator must be set there too, or a Get of
  the counter fails.

### 5.2 Write path

The delta is the value each path already computes for `_curr_items`:

* `set()` / `remove()`: replace `_db->Put/Delete` by a `WriteBatch` when
  delta != 0 (`Put` + `Merge(shard(key), +1)`; `Delete` + `Merge(-1)`); keep the
  plain `Put` for overwrites. The in-memory `_curr_items` is still updated after
  the write, as now (it is the cheap serving value).
* `apply_forwarded_change()`: add the `Merge` to the existing batch.
* WAL-follow / raw batches / snapshot tail: the delta handler already walks
  the batch; it additionally (1) drops the source's counter ops (a Merge on a
  counter key is not a data change and must never be applied as-is) and
  (2) appends its own `Merge(+delta)`. The `MergeCF`/`NotSupported` branches of
  `curr_items_delta_handler`, `tombstone_delta_handler`, `tail_rewriter` and
  `wal_archive.cc` change to "counter merge: skip, anything else: refuse".
* `truncate()`: delete in chunked WriteBatches, each with `Merge(-chunk)`, so a
  crash in the middle leaves an exact count (it only has to be atomic per chunk,
  and truncate holds every lock). Replaces the "reset after the loop" step.
* Empty-DB resets (`hard_reset`, `quarantine_reset`, `discard_copy`,
  `_emergency_reopen_empty`): a fresh DB is created with `state=ready` and no
  operands (count 0), in the same first batch that creates it.
* Whole-copy replacement (`_swap_in_verified`, `switch_to_staging`,
  `adopt_history`, restore): the counter travels in the checkpoint, exact at the
  checkpoint's sequence, and the WAL tail rides along. If `state=ready` after
  the swap, `_curr_items = sum(shards)` and the current exact scans at these
  sites are skipped; otherwise (a checkpoint from an old copy) the scan runs and
  the backfill rule of §6 writes the counter. The staged-copy handling of the
  counter belongs to the same "restore batch" that already carries identity keys.

### 5.3 Open

```
state ready        -> curr_items = sum(shards)             (ms)
state backfilling  -> restart the backfill (§6.2)
state absent:
   copy empty (no non-reserved key)  -> initialise ready, count 0
   copy non-empty                    -> old copy: backfill (§6)
```

The clean-shutdown record (`__flare_count_record`) becomes redundant once all
copies are `ready`; keep it for one release as a cross-check (log a mismatch),
then remove it with its test seam.

### 5.4 Why shards

Every W would insert an operand for the same user key into the memtable; with
concurrent memtable writes that is one hot skip-list position. S shards chosen
by the key hash that the slot lock already computes remove the contention at the
cost of S small Gets at open. S=16 is a starting point; the prototype bench
(§9, T0) decides it.

### 5.5 Replication and rolling upgrade

* The receiver always recomputes. Trusting the source's delta would be wrong
  whenever the two key sets differ (forwarded writes, local deletes, replicas
  seeded by a scan); recomputing is what the in-memory counter does today.
* Skew: a NEW master ships counter merges to an OLD replica, whose handlers
  refuse `Merge` and so refuse the batch (replication stops). Therefore the
  rollout order is: (1) release that only TOLERATES counter ops on the receive
  side (drops them) but does not write them (flag `durable-count=off`);
  (2) once every replica/standby/cross-cluster follower runs (1), enable
  `durable-count=on` on masters and run the backfill. The flag also is the
  rollback: turning it off stops new merges; the counter is then stale, so
  `state` is reset to absent in the same batch that turns it off at open
  (never leave a `ready` counter that stopped being maintained).
* WAL archive/standby chain (`wal_archive.cc`, `op_repl_sync_wal`): the
  validators accept exactly the counter-merge shape and still refuse any other
  Merge/DeleteRange.

### 5.6 Cost summary at 72M keys

| | today | (c) |
|---|---|---|
| open after crash, cold | 564-591 s (scan) | ~ms for the count (the rest of open - WAL replay, MANIFEST - is unchanged and unrelated) |
| write that creates/deletes a key | 1 Put | Put + Merge in one batch (+~25 B WAL) |
| overwrite | 1 Put | unchanged |
| disk | - | < 1 KB |
| swap-in / copy switch | full scan | none when the source is `ready` |

## 6. Backfill of existing copies (online, bounded, no serving block)

Merge deltas make this simple, because a delta sum plus a base is exact if the
base is the count at the instant the deltas start.

### 6.1 Stage 1: at open, blocking, once

An old copy (state absent, non-empty) does today's scan before serving (same
liveness handling that exists now), then writes `Put(shard0 = count)`,
`Put(others = 0)`, `Put(state = ready)` in one batch. Cost: today's 570 s, once
per copy, only on the first start of the new binary. This is the minimum stage
and needs no serving-time protocol.

### 6.2 Stage 2: online

1. Under a short write exclusion (the `wholelock` write lock; no writer is
   inside a batch while it is held): write `Put(state = backfilling:E)` and
   `Put(all shards = 0)` in one batch, turn merge emission on, and take a
   RocksDB snapshot `SN`. Microseconds to milliseconds.
2. Release the lock. Serving continues; every W from now on merges its delta.
3. A background thread counts `SN` (an exact non-reserved scan, rate-limited,
   `fill_cache=false`, low IO priority). Result: `C`.
4. One batch: `Merge(shard0, +C)` and `Put(state = ready)`. Now
   `sum(shards) = C + deltas since SN` = exact live count.
5. Crash at any point before 4: the state is still `backfilling`, the counter is
   meaningless, the next open restarts at step 1 (the `Put` of zeros makes it
   idempotent). The scan is the cost of one restart, never an incorrect count.

During the backfill `curr_items` is not exact. Options: (i) report it as today's
estimate and mark `count_exact=0` in stats; (ii) keep Stage 1 for the copies
whose count gates a decision. The count currently gates the empty-master guard
and replica divergence checks (see open questions).

A backfill also needs a "stop" if the copy is replaced (copy switch) during the
scan: the snapshot is released and the new copy's own state decides.

## 7. Validation: periodic audit

Because the counter and the data change in one sequence, an audit needs no
write pause:

1. take a snapshot `SN`, read `sum(shards)` AT `SN` (`ReadOptions::snapshot`);
2. count the non-reserved keys at `SN`;
3. compare. A mismatch is logged at error, exported as
   `flare_node_live_count_audit_mismatch`, and the state is reset to absent so
   the next open re-derives it (self-healing; no serving impact).

The pass is the same 570 s scan, so it is rate-limited, off by default for
a big copy, and runs on a schedule (e.g. weekly, jittered, one pod of a
partition at a time). Also run it once after Stage 1/2 completes, and in every
test. A cheaper continuous check is the existing clean-shutdown record
(counter vs record at close).

## 8. Staged plan

* **S0 (this document)** + prototype test T0 (see §9) to confirm: merge in a
  batch survives a crash; the counter in a checkpoint; shard-count choice.
* **S1** receive-side tolerance (drop counter ops in the three handlers and the
  WAL archive validator, accept `state`), operator registered on the default
  family and on read-only opens. No emission. Ship to every pod type.
* **S2** emission behind `durable-count` (ini + Helm value), write paths of §5.2,
  open per §5.3, Stage 1 backfill, scans at swap/switch skipped when `ready`.
  Enable on standbys/replicas first, masters last (§5.5).
* **S3** online backfill (§6.2), audit (§7), metrics.
* **S4** retire the clean-shutdown record; the flag default becomes on.

Each stage is independently releasable and reversible (flag off + state reset).

## 9. Tests

Unit (`test/lib/test_storage_rocksdb.cc`, crash injection):
* T0 prototype: 1M creates/deletes from 8 threads; kill (drop the handle without
  close, as `set_count_record_on_close_for_test(false)` does) at random points;
  reopen; `sum(shards) == scan`. Same with `sync_writes` on and off. Bench:
  create rate with S in {1,4,16} and with the feature off.
* Per path: set/add/replace/cas/append/touch, incr creating a key, remove,
  expiry-on-get, reaper, forwarded write and delete, `apply_batch`,
  `apply_batch_with_lsn`, WAL-follow group, snapshot tail: after each, crash
  (no clean close) and compare durable vs scan; each as a before/after pair so a
  missing `Merge` fails.
* Receive side: a batch containing the source's counter merges is applied; the
  receiver's counter equals its own scan, not the source's; a replica with an
  extra local key stays exact.
* Truncate killed between chunks (`FLARE_TEST_TRUNCATE_*` seam style).
* Checkpoint: counter in a checkpoint opened read-only and as staging equals the
  scan of that checkpoint; swap-in with `ready` source runs no scan (count the
  scans with a seam).
* Backfill: crash during step 3 of §6.2; writes racing the scan (writer thread
  creating/deleting during backfill) end exact; Stage 1 on an old-format copy
  (a copy built without the counter).
* Audit: corrupt a shard in the test, the audit detects and resets.
* Flag off after on: state goes absent, the next open scans.
* Old-binary receiver (merge refusal): a regression test pinning that S1
  tolerates what S2 emits.

Cutter: a `flare` test pair `test_storage_rocksdb_durable_count` for the above
plus a master/replica pair through the real follower path.

kind / E2E: (1) roll a partition with `durable-count=on` after the receive-side
release: no replication refusal, counts equal on master/replica/standby;
(2) `kill -9` a loaded pod: its open log shows "curr_items from the durable
counter" and the liveness never needs the "still starting" marker;
(3) a migration-target pod (the template with the liveness comment) opens
instantly; (4) an old copy (restored from a pre-feature backup) is
backfilled and stays exact under load (compare to a scan via the audit).
At scale: the 72M-key production copy, killed during a write load, cold
page cache: open time and the audit result.

## 10. Expected open time at 72M keys, cold

* Count: `Get` of 16 keys; with cold cache each touches at most one block per SST
  level, so < 100 ms even with L0 files.
* Whole open = RocksDB open (MANIFEST + WAL replay, unchanged) + the count. The
  570 s scan is not part of it.
* If option (b) were chosen instead: estimated 10-60 s (to be measured; the
  estimate comes from the size of a key-only SST, not from a run).

## 11. Open questions for the reviewer

1. Replica policy: recompute the delta on every receiver (recommended) or ship
   the source's delta when the receiver is "known identical"? (recompute is
   safer, costs the existing handler walk it already does).
2. Backfill: is the one-time blocking scan of Stage 1 acceptable for the first
   restart after the upgrade (it is today's cost, once), or must it be the
   online Stage 2 before enabling on masters? What may read `curr_items` while
   `backfilling` (empty-master guard, divergence comparison)?
3. Is the sharded counter worth its complexity, or start with S=1 and measure
   (T0)?
4. Is option (b) wanted anyway for its key-only iterator value (dump, reaper
   enumeration), independent of the count?
5. Audit cadence/ownership: weekly one-pod-at-a-time by the operator, or a node
   background thread?
6. Counting the keys of a `copy.partial` / `snapshot_tail_pending` copy: stay
   "unknown" until the tail completes (needs a flag), or report the counter as
   it is?
7. Do cross-cluster followers and external tools that parse the WAL
   (`wal_archive` consumers) exist outside this repository that refuse Merge?
8. Operator evidence (`safety-evidence.json`): which control owns "the count is
   exact after a crash" (a new EV entry)?

## 12. Not measured / assumptions

* No run was done for this document. The 564-591 s scan is from the earlier
  investigation; the (b) estimate and the merge-on-hot-key cost are estimates,
  hence T0.
* RocksDB 8.3.2 behaviour assumed: `Merge` is allowed in a `WriteBatch` with
  `Put`/`Delete` across the default family; the user-defined `PartialMerge` is
  used by flush and compaction; a checkpoint carries the WAL files. T0 checks
  each.

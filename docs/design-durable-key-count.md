# Design: an exact, durable live-key count that survives crashes

Status: DESIGN ONLY. No production behaviour changes with this document.
Base: `fix/node-startup-scan` at 8d4e6a60 (has the clean-shutdown count record
and the open-time exact scan). Issue: flare-durable-key-count.

**Revision 2 (changes marked `[REV2]`)** answers the review of c6aaf465:

1. P1: the receiver strips the source's WHOLE counter namespace (state, shards,
   Merge, Put, Delete), writes only its own recomputed delta, and records
   `ready` only from a local procedure whose invariant it checked (§5.5, §5.1
   state format). A whole-copy install no longer trusts the source's counter
   (§5.2, §5.6).
2. Open with a malformed / overflowed / incomplete / foreign counter never
   reports exact: it falls back to the full scan and rewrites the counter
   (§5.3, total operator §5.1).
3. While `backfilling`, `curr_items` is reported as "not exact" and every
   decision that uses it is classified and made to wait, refuse or use the scan
   path (§6.3).
4. S0 T0 was run on real RocksDB 8.3.2 (`test/experiments/durable_count_t0.cc`,
   output `docs/design-durable-key-count-t0-results.txt`, summary §13). Findings
   that changed the design: an old binary replaying a WAL that holds Merge
   records silently drops everything after the first Merge batch (default
   recovery mode) or refuses to open; an old binary's SST read, iterator and
   compaction fail on Merge operands. So the rollout floor and the downgrade
   purge in §5.5/§8 are now hard rules.

**Revision 3 (changes marked `[REV3]`)** answers the review of 18fd322a (one P1:
the rollout floor guarantee). The floor is no longer "the operator enforces it,
or a runbook" (old Q10): it is a machine gate in the design (§5.7). Summary:

1. Before the first Merge can be emitted, every reader of the DB or its WAL must
   have reported S1+ through a defined channel, the operator records the verified
   floor in the CR status, and `durable-count=on` is refused while any reader is
   unknown (§5.7.1-5.7.3).
2. An external WAL consumer inventory is a mandatory gate input (§5.7.4).
3. Downgrade below S1 is a state machine with a proof step (no merge operand in
   WAL/SSTs) before the floor is lowered; how the old binary is prevented is
   stated, including what older releases cannot do (§5.7.5).
4. Q10 is closed: operator enforcement, plus a node-side emission interlock, no
   runbook-only path (§11).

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
* `__flare_live_count_state`: `ready:v1:<S>:<copy_id>` | `backfilling:v1:<S>:<copy_id>:<E>` | absent.
  `ready` means the sum of the shards is exactly the live-key count of THIS copy.
  Absent on a non-empty copy means "unknown (old copy)". `[REV2]` The state
  carries the shard count and the copy id (`kCopyIdKey`, already a reserved
  identity key) so that a counter that did not originate on this copy (a
  physical copy, a restored backup, a source's batch that slipped through) is
  recognised as foreign and rejected at open (§5.3).
* `[REV2]` **Counter namespace** = every key with the prefix `__flare_live_count`
  (`is_counter_key()`, a prefix test, unlike the exact-key list of
  `is_reserved_key`). It is written ONLY by the storage's own counter routines
  (one function builds the Merge, one builds the state transition); no
  replication/restore/raw-batch input may write it (§5.5).
* `[REV2]` **The operator is total.** `flare_int64_add` never returns false: an
  operand whose size is not 8, an overflow of the signed add, or an existing
  value that is not 8 bytes turns the result into the sticky sentinel
  `INT64_MIN` ("poisoned"); a poisoned value stays poisoned under any later
  operand (T0 E6). The reader treats poison as invalid (§5.3). Why not return
  false: T0 E6 shows a false return makes every later `Get` of that shard
  `Corruption` while flush/compaction keep the unmerged operands, i.e. an
  unreadable counter that gets no chance to be recovered; a poisoned value
  is detectable and the scan fallback repairs it. The operator name
  `flare_int64_add` is a format contract: RocksDB 8.3.2 does NOT compare the
  operator name at open (T0 E5d: reopening with a different name succeeded), so
  a unit test pins the name and the byte format, and the state carries `v1`.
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
  the batch; it additionally (1) `[REV2]` drops EVERY op on a counter-namespace
  key (Put, Delete, SingleDelete, Merge, and any DeleteRange whose range covers
  the namespace is refused) - the shards AND `__flare_live_count_state`, not
  only the Merge - and (2) appends its own `Merge(+delta)` in the same
  WriteBatch, only when the local state is `ready` or `backfilling`. The
  `MergeCF`/`NotSupported` branches of `curr_items_delta_handler`,
  `tombstone_delta_handler`, `tail_rewriter` and `wal_archive.cc` change to
  "counter-namespace op: skip, any other Merge/DeleteRange: refuse". Details
  and the readiness rule are §5.5.
* `truncate()`: delete in chunked WriteBatches, each with `Merge(-chunk)`, so a
  crash in the middle leaves an exact count (it only has to be atomic per chunk,
  and truncate holds every lock). Replaces the "reset after the loop" step.
* Empty-DB resets (`hard_reset`, `quarantine_reset`, `discard_copy`,
  `_emergency_reopen_empty`): a fresh DB is created with `state=ready` and no
  operands (count 0), in the same first batch that creates it.
* Whole-copy replacement (`_swap_in_verified`, `switch_to_staging`,
  `adopt_history`, restore): `[REV2]` the source's counter namespace inside the
  checkpoint is NOT trusted. The checkpoint's counter is exact only if the
  source's invariant held, and the receiver may not record `ready` on someone
  else's word (a path that delivers only `state=ready`, or only some shards,
  would otherwise let the receiver claim an exact count it never built). The
  existing exact scans at these sites STAY (they run today, so there is no
  regression), and the same "restore batch" that carries the identity keys then
  writes the receiver's own counter: `Delete` of the whole foreign namespace,
  `Put(shard_0 = scan result)`, `Put(shard_1..S-1 = 0)`, `Put(state =
  ready:v1:<S>:<this copy_id>)`, in ONE batch under the swap's exclusive lock
  (absolute Puts are safe here: nothing else writes the DB). Skipping the scan
  when the source is `ready` (the earlier draft) is dropped; it can come back
  as a later, separately reviewed optimisation only with an end-to-end checksum
  of the counter (§11 Q9).

### 5.3 Open

`[REV2]` Open never reports an exact count it has not validated. The reader
`read_counter()` returns `exact(N)` only when ALL of these hold; any other
outcome is a *counter fault* that is handled by the scan fallback below.

1. `state` parses as `ready:v1:<S'>:<id>` with `S' == S` and `id == this copy's
   id` (a foreign or old-format state is a fault; `backfilling` is not a fault,
   it is its own branch).
2. Every shard `0..S-1` `Get` returns OK with exactly 8 bytes (a missing shard
   is a fault: `ready` is written together with all S shards, T0 E8; a `Get`
   status such as `Corruption`/`Invalid argument` is a fault, T0 E5/E6).
3. No shard is the poison value `INT64_MIN`, no shard is negative-overflowed,
   and the checked sum of the shards is in `[0, 2^62]` (a negative total or an
   overflow is a fault).

```
state ready, reader exact          -> curr_items = sum(shards), count_exact=1   (ms)
state ready, counter fault         -> fail closed: log error + metric flare_node_live_count_fault_total,
                                      run the exact scan (today's path, same liveness handling),
                                      then ONE batch rewrites the whole namespace (Delete foreign keys,
                                      Put shards, Put state=ready:...)  [self-heal]; count_exact=1 after the scan
state backfilling                  -> count_exact=0; restart the backfill (§6.2); decisions per §6.3
state absent:
   copy empty (no non-reserved key)  -> initialise ready, count 0 (one batch with all shards)
   copy non-empty                    -> old copy: Stage 1 blocking scan, or Stage 2 online backfill (§6)
```

There is no mode in which a malformed counter is "best effort used" or ignored
while still claiming exact: either validated, or recomputed by the scan. A scan
that itself fails (iterator error) leaves `count_exact=0` and the node does not
answer an exactness-gated decision (§6.3), instead of seeding 0 as the current
fallback does.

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

**Receiver rule `[REV2]` (answers P1).** A node never imports counter state from
anyone. Concretely, for every batch it did not build itself (WAL-follow, raw
replicated batch, forwarded change, snapshot tail, WAL-archive replay, restore
batch, snapshot-push batch):

1. Every operation on a counter-namespace key is removed: `__flare_live_count_<i>`
   Put/Delete/Merge AND `__flare_live_count_state` Put/Delete. A batch that
   carries only `state=ready`, only some shards, or only the source's Merges
   becomes, after stripping, a batch with no counter content.
2. The receiver adds its own `Merge(shard, +delta)` computed from its own
   existence probes (the delta handler it already runs), in the SAME WriteBatch
   as the data ops, and only while its OWN state is `ready` or `backfilling`.
   With state absent it adds nothing.
3. `state` is never written from a received batch. The ONLY writers of
   `ready` are local procedures, each of which has just established the
   invariant itself: (a) creation of an empty copy (count 0 by construction,
   all shards in the creating batch); (b) Stage 1 blocking scan; (c) Stage 2
   backfill step 4 (§6.2: counted `SN` plus the deltas since); (d) whole-copy
   swap-in after the receiver's own scan (§5.2); (e) the self-heal rewrite after
   a counter fault (§5.3). Each writes `ready:v1:<S>:<own copy_id>` in the batch
   that makes the invariant true.
4. A receiver that finds a counter-namespace op in a batch where it should not
   be (a counter op in a snapshot-tail rewrite after the rewrite) fails the
   batch (refuse, replication stops visibly) rather than apply it: the strip
   happens in ONE function used by `curr_items_delta_handler`,
   `tombstone_delta_handler`, `tail_rewriter` and the archive validators, and a
   unit test feeds all four the same hostile batches (§9).
5. Defence in depth: even if a foreign counter did land physically (an operator
   restores files by hand), open rejects it because `state` carries a
   different copy id (§5.3 step 1).

**Why recompute, not trust.** Trusting the source's delta is wrong whenever the
two key sets differ (forwarded writes, local deletes, replicas seeded by a scan);
recomputing is what the in-memory counter does today.

**Rolling upgrade skew (T0 E5, measured on 8.3.2).** Three facts decide the
order:

* An OLD binary (no merge operator on the default family) that replays a WAL
  with Merge records: under the default `kPointInTimeRecovery` it opens
  successfully and silently drops the WAL from the first Merge batch on (T0:
  `Invalid argument: Merge requires merge_operator != nullptr`, "dropping 49
  bytes", only 1 of 300 keys survived; flushing makes the loss permanent). Under
  `kTolerateCorruptedTailRecords` / `kAbsoluteConsistency` it refuses to open;
  `kSkipAnyCorruptedRecords` drops silently too.
* An old binary opening SSTs that hold Merge operands: `Get(shard)` and the
  iterator fail with `Invalid argument: merge_operator is not properly
  initialized`, so its exact scan fails; its `CompactRange` fails and later
  writes return the same error (background error).
* A NEW binary on an OLD DB (no counter, no merge records) is fine (T0 E5a:
  open OK, shard `Get` = NotFound which maps to state absent).

Therefore, hard rules:

* **R1 rollout floor** `[REV3]`. The merge operator is registered on the default
  family on EVERY open path of S1 and later (`open`, `OpenForReadOnly`, checkpoint
  probes, staging; `storage_rocksdb.cc` 4602/4632/5181/5221/5306 and the main
  open), and S1 ships to every pod type and soaks before any Merge is emitted.
  No node may emit a Merge until EVERY reader of that DB or its WAL is proven S1+
  by the machine gate of §5.7 (running pods, the StatefulSet template, the
  recorded rollback image, backup/restore tools, WAL consumers, migration pods).
  This is enforced by the operator and, independently, by the node (emission
  interlock, §5.7.3); it is not a runbook step.
* **R2 receive-side tolerance** (S1): strip rule above, accept (and drop)
  counter ops from a newer source. A NEW master ships counter ops to an OLD
  replica whose handlers refuse `Merge`, so replication stops (fail closed, not
  corrupting). Hence masters turn on last, replicas/standbys/cross-cluster
  followers first, as before.
* **R3 downgrade below S1 needs the purge** (T0 E9 validated; `[REV3]` the full
  state machine and its proof step are §5.7.5, this bullet is the mechanism): `durable-count=off`;
  one batch deletes the whole counter namespace (shards and state); flush every
  memtable (so no WAL needed for recovery holds a Merge); `CompactRange` with
  `bottommost_level_compaction=kForce`; check `num_merge_operands == 0` over
  `GetPropertiesOfAllTables` (and no live WAL containing a Merge); only then may an
  old binary open the directory. An old binary also counts any leftover plain
  `__flare_live_count_*` key as a live item (its `is_reserved_key` is an exact-key
  list), which the delete in the purge prevents. Turning the flag off while
  staying on S1 or later is safe without the purge: the state is reset to absent in
  the same batch (never leave a `ready` counter that stopped being maintained).
* WAL archive/standby chain (`wal_archive.cc`, `op_repl_sync_wal`): the
  validators accept exactly the counter-namespace shape (strip/skip) and still
  refuse any other Merge/DeleteRange. `[REV3]` External consumers that parse the
  WAL are an inventory item of the gate (§5.7.4), no longer an open question.

### 5.6 Cost summary at 72M keys

| | today | (c) |
|---|---|---|
| open after crash, cold | 564-591 s (scan) | ~ms for the count (the rest of open - WAL replay, MANIFEST - is unchanged and unrelated) |
| write that creates/deletes a key | 1 Put | Put + Merge in one batch (+~25 B WAL) |
| overwrite | 1 Put | unchanged |
| disk | - | < 1 KB |
| swap-in / copy switch | full scan | unchanged (scan, `[REV2]` then writes its own counter; the source counter is not trusted) |

### 5.7 `[REV3]` Capability gate, floor record and downgrade (answers the P1)

Why this is in the design: T0 E5 showed an old binary replaying a WAL with Merge
records opens and silently loses that batch and everything after it. One
unverified reader is therefore a data-loss path, so "every reader is S1+" must be
checked by code before the first Merge exists, and be re-checked on every later
change of the reader set.

**5.7.1 Readers and how each reports its capability.** A reader is anything that
opens the RocksDB directory, or parses its WAL / batches. Capability is the single
value `count_cap` (integer; 0 = pre-S1 or unknown, 1 = S1 receive-side tolerance +
operator on every open path, 2 = S2 emission). It must be reported by the reader
itself (a running process) or by an immutable artifact tied to the image digest,
never inferred from a tag name or a version string.

| Reader | Reports `count_cap` by | Operator verifies |
|---|---|---|
| flared pods of the cluster (all partitions, masters/replicas/standbys) | new line `STAT count_cap <n>` in `stats` (S1 adds it; absent = 0) | stats of every running pod, per pod, read each reconcile |
| StatefulSet / pod template (what a restart or a reschedule would start) | image annotation `flare.io/count-cap` (a label baked at build, `LABEL`) read from the image config by digest, plus the same value in the Helm chart's values for the chart version | template image digest resolved to the annotation; tag-only references are unknown |
| recorded rollback target image | the same annotation; the operator stores the digest in `status.countFloor.rollbackImage` (set at install/upgrade from the previous template, and by an explicit `rollbackImage` field; never empty once any Merge could exist) | annotation of that digest |
| backup / restore tools that open the DB (`Dockerfile.backup`, `deploy/backup-scripts`, `flare-restore-hook`, checkpoint/restore jobs) | same image annotation; tool scripts print `count_cap` in their log line at start | image annotation of every image referenced by the chart's CronJobs/Jobs and by the restore hook config |
| migration-provisioned pods (the template written by the migration path) | same image annotation, read from the provisioned template, not from the chart | the migration template digest |
| external WAL consumers: `wal-standby`, archive readers (`wal_archive.cc`, `op_repl_sync_wal`, `flare-wal-follow`, `flare-wal-upload`), cross-cluster followers | standby/follower `hello` line gets `count_cap=<n>` (absent = 0); archive reader images by annotation; consumers that are not images (scripts, third-party) by an entry in the inventory (5.7.4) | live consumers from their hello, archive readers by annotation, the rest from the inventory |

**5.7.2 Where the floor is recorded (CR status).** `status.countFloor` of the
FlareCluster resource:

```
countFloor:
  verifiedCap: 1            # minimum count_cap over every reader below, at observedAt
  observedAt: <time>
  observedGeneration: <metadata.generation>
  readers:                  # one entry per reader, each with cap, source, evidence
    - {kind: pod, name: ..., cap: 1, source: stats}
    - {kind: template, digest: sha256:..., cap: 1, source: annotation}
    - {kind: rollbackImage, digest: ..., cap: 1, source: annotation}
    - {kind: backup|restore|migration|consumer, ...}
  unknown: []               # readers whose cap could not be established
  inventoryRev: <n>         # accepted external-consumer inventory (5.7.4)
```

Rules: `unknown` must be empty and `verifiedCap >= 1` for the gate to open. An
entry whose evidence is older than `countFloor.maxAge` (default 10 min for pods,
the image digest for annotations) counts as unknown. Any change of spec that adds
a reader or an image (template edit, rollback image, a new CronJob, a new
consumer) resets `verifiedCap` to unknown until the next reconcile re-verifies.

**5.7.3 The gate.**

1. Operator: `durable-count` can move to `on` only while `verifiedCap >= 1`,
   `unknown` is empty and `observedGeneration` equals the current generation. The
   admission webhook (or, if none exists, the reconciler refusing and writing a
   `DurableCountRefused` condition with the reader list) rejects the change. The
   operator turns `on` partition by partition, replicas/standbys/followers first,
   masters last (§5.5); before each partition it re-runs the check.
2. While `on`, the operator refuses (admission / reconcile refusal with a
   condition) any spec change that would introduce a reader below the floor:
   template image, `rollbackImage`, backup/restore image, a new standby or
   consumer, a migration template. The only way down is 5.7.5.
3. Node-side emission interlock (independent of the operator, so a hand-edited
   ini or a missing operator cannot start emission): the flag `durable-count=on`
   alone does not emit. The node also needs a `count_floor_token` in its config,
   which the operator writes (a hash of `{cluster, verifiedCap, inventoryRev,
   rollbackImage digest}`) only after the gate passed. Without a valid token the
   node refuses to start emission, logs it, and reports `STAT durable_count
   refused`. This does not prove the readers, it proves the operator gate ran;
   the proof is the CR status. Standalone (no operator) installs keep the flag
   off and cannot turn it on except by the token written by `flarectl count-gate
   --confirm` after the same checks (stats of the listed peers, the inventory
   file); there is no unchecked `on`.
4. Per-pod fail closed: a node that receives a `hello` from a standby/consumer
   without `count_cap >= 1` after emission is on stops serving that consumer's
   WAL stream (visible refusal), instead of sending Merge records to it.

**5.7.4 External WAL consumer inventory (part of the gate).** Before emission an
inventory is created and accepted; it is an input to `countFloor` and has an
owner. It lists every consumer of WAL/archive/batches: in-repo (`wal-standby`,
`op_repl_sync_wal`, `wal_archive` validators and uploaders, `flare-wal-follow`,
`flare-wal-upload`, cross-cluster followers `external_follower`) and outside the
repo (any tool or third-party that reads the archive bucket, parses WAL files,
or follows the replication stream). Each entry: name, owner, how it reads
(replication stream / WAL files / checkpoint open), image or script, `count_cap`
and the evidence, and "tolerates Merge / counter-namespace ops: yes/no, tested
how". An entry with unknown or no evidence blocks the gate. The inventory is a
file/CR (`spec.countGate.consumers`) reviewed and `inventoryRev` bumped; an
unlisted consumer discovered later is a gate violation: it is added, the gate
re-runs, and if it is below the floor emission is turned off and 5.7.5 applies.
This closes Q7 as a gate input, not as a question: we cannot see outside the
repository, so the control is "no entry, no emission".

**5.7.5 Downgrade (below S1) and keeping the old binary off a dirty DB.**

State machine per DB directory (and for the cluster): `clean` (no Merge ever
emitted) -> `emitting` (`on`) -> `purging` -> `purged-verified` -> `clean`.

1. *Disable emission.* Set `durable-count=off` (and reset `state` to absent, the
   same batch as §5.5). Remove the floor token. From here no new Merge is
   written. Order: masters first, so no source keeps producing operands for replicas.
2. *Purge.* One batch deletes the whole counter namespace; flush every memtable
   (so no WAL still needed for recovery holds a Merge; roll the WAL and drop
   obsolete ones); `CompactRange` bottommost `kForce`; checkpoint-based variant
   for a copy that cannot be compacted in place (take a checkpoint after the
   flush+compaction, verify it, and use that as the downgraded copy).
3. *Verify (proof, per node).* `num_merge_operands == 0` for every SST over
   `GetPropertiesOfAllTables` (all CFs), `GetLiveFilesMetaData` shows no file
   written before the purge compaction at the bottommost level, no live WAL file
   contains a Merge record (scan with `GetSortedWalFiles` + the batch iterator),
   and no counter-namespace key is visible. The node reports
   `STAT count_purge verified <seqno>` and writes the marker
   `COUNT_PURGE_VERIFIED` (a file with the seqno and the SST/WAL proof) next to
   the DB. Archive/standby WAL that was shipped while emitting is NOT covered by
   the proof: archived WAL segments from the emitting period still contain
   Merge records, so a consumer below the floor must not read them; the operator
   records `archive.emittedUpTo` and the old-binary readers of the archive stay
   forbidden for those segments (they need the S1+ tolerant reader or a
   re-seed from a purged snapshot).
4. *Lower the floor.* Only when every node of the cluster has verified, the
   operator sets `status.countFloor.verifiedCap` back down / `allowRollbackBelow:
   true` and permits the image change. The operator refuses a template/rollback
   image below the floor at any earlier point (5.7.3 item 2): this is the control
   that prevents the old binary from being started.

*What stops an old binary on its own?* Honest statement: nothing in the
pre-S1 releases checks for a marker, and RocksDB does not check the merge
operator name at open (T0 E5), so a binary that was released before this change
cannot be made to refuse by anything we write to the DB, except a mechanism
RocksDB itself enforces. `[REV3]` E10 (measured, §13.1) shows what that mechanism
does and does not cover. S2 creates an extra (empty) column family
`__flare_count_v1` BEFORE the first emission (`CreateColumnFamily` is a durable
MANIFEST edit, not part of a WriteBatch; emission is enabled only after it
returned OK). RocksDB 8.3.2 then refuses an open that does not list every column
family of the directory:

* REFUSED, before any WAL replay, directory byte-identical afterwards (every
  non-LOG file has the same size and hash; no WAL deleted, no flush, no new
  MANIFEST/OPTIONS), error
  `Invalid argument: Column families not opened: __flare_count_v1`: the flared
  main open `storage_rocksdb::_open_db` of v0.1.0-rc67, rc68, rc80, rc81 and HEAD
  (it lists only `default` and `flare_repl_meta`; every live-copy open, reopen,
  swap and staging switch goes through it), and the pre-meta one-argument
  `DB::Open` of rc1..rc40 (which refuses any DB with a family, as it already
  refuses a meta-family DB today). The same refusal holds for a checkpoint taken
  from a marker DB (the checkpoint carries the family).
* NOT REFUSED: the two paths that call `ListColumnFamilies` and open EVERY family:
  `open_read_only_all_cfs` (checkpoint probes, `analyze_checkpoint`,
  `dump_checkpoint`, `checkpoint_binding`) and the `wal_archive.cc` replay (rc80,
  rc81, HEAD). The read-only open leaves the directory unchanged but its reads
  of shards that hold operands fail (an iterator scan returned 0 keys: E5). The
  REPLAY opens read-write and, on a DB that holds Merge records, rewrote the
  directory (deleted the WAL files, flushed): it is exactly the E5 silent-loss
  path, and the marker does not stop it. Those two paths stay controlled by the
  operator gate (inventory entry per reader, §5.7.2/§5.7.3), and S1 adds the
  floor/`count_cap` check to them so that FUTURE binaries refuse; the old ones
  cannot be changed.
* The family does not hide anything else: a DB without the marker but with
  operands (state before S2 creates the family, or after a wrong-order drop) is
  opened silently by `_open_db` (E10 scenario F, keys=0), so the ORDER is part of
  the contract: create the family first, drop it only after the proof (§5.7.5
  step 3; E10 part 3 variant 1 shows that dropping it first, with the WAL still
  holding Merge records, gives an old binary that opens "OK" with 0 of 2000 keys).

So `markerEnforced` is per reader: `status.countFloor.markerEnforced` lists
`flared-open` (true for every supported tag) and `readonly-probe` / `wal-replay`
(false: gate only). The operator refusing to roll to a lower image stays the
primary control; the marker is the defence in depth for hands-on starts of the
flared binary (a manual `docker run` of an old image, a pod template edited
around the operator). It is NOT a control for the replay tool or for read-only
probes run by hand with an old image.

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

During the backfill `curr_items` is not exact: see §6.3 (`[REV2]`, decided).

A backfill also needs a "stop" if the copy is replaced (copy switch) during the
scan: the snapshot is released and the new copy's own state decides.

### 6.3 `[REV2]` Protecting decisions that read `curr_items` while the count is not exact

The storage exposes `count_exact()` (true only in `ready` and after a validated
open; false in `backfilling`, after a counter fault until the scan finishes,
and after a failed scan). `stats` adds `curr_items_exact 0|1` and keeps printing
`curr_items` for dashboards (with the best available value, never silently
presented as exact). Existing consumers, and their rule when `count_exact==0`
(unknown is never read as 0 and never as "equal"):

| Consumer | Uses | Rule while not exact |
|---|---|---|
| empty-master guard (`wal_standby.cc` restore: master must hold 0 keys) | `stats curr_items`, `== 0` | A copy is in `backfilling` only because it was non-empty at the start, and counts only fall to 0 through `truncate`/reset which re-establish `ready`. So not-exact means **not empty**: refuse with a distinct reason ("count not exact, retry"); the guard additionally treats a missing `curr_items_exact` line as unknown. Never proceed on unknown. |
| snapshot-push freshness guard (`op_repl_snapshot_push.cc`, `count() <= fresh_destination_threshold`) | `count()` | Same reasoning: unknown on a non-empty copy => decline `count_unknown` (retryable), as for `not_fresh`. |
| replica divergence / acceptance comparisons (`handler_reconstruction.cc`, `curr_items` of master vs replica vs standby) | `stats curr_items` equality / tolerance | **Wait or scan path**: if either side reports `curr_items_exact=0` the comparison returns "not comparable yet" (the check does not pass and does not fail; the caller waits with its existing retry/timeout, a timeout is a failure of the step, not a pass). An operator can force the scan path (the node's existing exact scan, `stats`-triggered, rate limited) when waiting is not acceptable. |
| `_curr_items` close record, metrics | the in-memory value | Record written only when exact; metrics expose `curr_items_exact`. |

The in-memory value during an online backfill starts from the cheap estimate
(`estimate-num-keys` is unreliable by design, so it is shown but never used by
a decision) and is replaced by `sum(shards)` the moment step 4 commits. Stage 1
(blocking scan at open) has no such window at all, which is the reason it is the
only stage enabled for masters until the §6.3 consumers are implemented and
tested (S2 ships Stage 1 only; S3 adds Stage 2 together with the §6.3 changes;
see §8).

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

* **S0 (this document)** + T0 `[REV2]`: DONE for crash consistency, WAL replay,
  torn WAL, checkpoint contents, PartialMerge, audit/backfill protocol and
  rolling skew (§13). Still for S1/S2: the shard-count bench (S in {1,4,16}) on
  the real write path, the real-scale cold-open timing.
* **S1** receive-side tolerance (the single strip function: drop the WHOLE
  counter namespace in the three handlers and the WAL archive validator,
  `[REV2]` including `state`), the total operator registered on the default
  family on every open path (R1), `is_reserved_key`/`is_counter_key`. No
  emission. Ship to every pod type; it is the rollout floor and cannot be
  rolled back below once S2 is on (R3). `[REV3]` S1 also adds `STAT count_cap`,
  the `hello` `count_cap` field, the image annotation `flare.io/count-cap` on
  every image built from this repo (flared, backup, restore, standby, tools,
  operator), and the operator side of the gate (CR `status.countFloor`, reader
  discovery, refusal) - all without emission. The gate is exercised against
  `on` being refused before any S2 code exists.
* **S2** (`[REV3]` precondition: the §5.7 gate passes, inventory accepted, E10
  measured (§13.1, done) and the marker family decided (Q11)) emission behind `durable-count` (ini + Helm value), write paths of §5.2,
  open per §5.3, Stage 1 backfill, scans at swap/switch skipped when `ready`.
  Enable on standbys/replicas first, masters last (§5.5). `[REV2]` Only
  Stage 1 (blocking, `count_exact` is true at serving time) in S2.
* **S3** online backfill (§6.2) together with the §6.3 consumer changes
  (`curr_items_exact`, guards, comparisons), audit (§7), metrics.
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
  extra local key stays exact. `[REV2]` Hostile-batch table, run through every
  path (WAL-follow, `apply_batch`, `apply_batch_with_lsn`, forwarded change,
  snapshot tail, archive replay, restore batch): (i) only `state=ready` Put;
  (ii) a subset of shards plus state; (iii) all shards plus state with a wrong
  sum; (iv) shard Delete; (v) state Delete; (vi) a Merge only; (vii) a
  `DeleteRange` over the namespace. After each: the receiver's state is
  unchanged by the batch and `sum(shards)` equals the receiver's own scan; a
  receiver with state absent stays absent and never becomes `ready` from the
  batch. A "before/after" pair proves a missing strip fails the test.
* Open fault matrix `[REV2]`: malformed shard (size != 8), missing shard, shard
  = `INT64_MIN` (poison), overflowed total, negative total, shard with a `Get`
  error, state of a different copy id, state with a different `S`/version:
  each must (1) log the fault, (2) run the scan, (3) end with `count_exact` and
  a repaired namespace, (4) never report the corrupt value as `curr_items`.
* Backfill decisions `[REV2]`: with a backfill held open (seam), the
  empty-master guard, snapshot-push guard and the divergence comparison each
  refuse / wait and none passes; after step 4 they proceed.
* Rolling skew `[REV2]`: the T0 E5 matrix as a regression test against a build
  with the operator removed (an "old binary" seam) proves S1 emits nothing and
  that R3's purge makes the old build open and count correctly.
* Gate `[REV3]`: (i) `on` refused with one pod reporting no `count_cap`, one
  template tag-only, an empty/unknown `rollbackImage`, a backup image without the
  annotation, a migration template below the floor, a standby hello without
  `count_cap`, an inventory entry without evidence - each case alone blocks and
  names the reader; (ii) a spec change adding a below-floor image while `on` is
  refused; (iii) node without a valid floor token never emits even with the flag;
  (iv) a consumer hello below the floor is refused the WAL stream; (v) downgrade:
  proof step fails if one SST operand or one WAL Merge remains (inject), passes
  after purge; the operator refuses the lower image before `purged-verified`;
  (vi) the E10 marker family: the old-binary seam (the three open paths of §13.1)
  refuses to open, create-before-emission and drop-after-proof order are enforced,
  and the purge removes the family.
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
   restart after the upgrade (it is today's cost, once)? `[REV2]` Proposed:
   yes, Stage 1 only for S2/masters; Stage 2 only with the §6.3 consumer rules.
   What may read `curr_items` while not exact is decided in §6.3 (guards refuse
   or wait, comparisons are "not comparable yet").
3. Is the sharded counter worth its complexity, or start with S=1 and measure
   (T0)?
4. Is option (b) wanted anyway for its key-only iterator value (dump, reaper
   enumeration), independent of the count?
5. Audit cadence/ownership: weekly one-pod-at-a-time by the operator, or a node
   background thread?
6. Counting the keys of a `copy.partial` / `snapshot_tail_pending` copy: stay
   "unknown" until the tail completes (needs a flag), or report the counter as
   it is?
7. `[REV3]` CLOSED: external WAL consumers are an inventory input of the gate
   (§5.7.4); no entry or no evidence means no emission. Residual: a consumer
   nobody lists is not detectable by us; the control is that the inventory is
   owned and re-accepted (`inventoryRev`).
8. Operator evidence (`safety-evidence.json`): which control owns "the count is
   exact after a crash" (a new EV entry)?
9. `[REV2]` Whole-copy install: keep the receiver's own scan (decided here,
   costs what it costs today), or later trust a source counter protected by an
   end-to-end checksum / a verified-by-sampling check?
10. `[REV3]` CLOSED. Decision: the operator enforces R1 as a machine gate
    (§5.7.3): `durable-count=on` is refused while any reader (running pods,
    template, rollback image, backup/restore, consumers, migration pods) is
    unknown or below the floor, and the verified floor is recorded in
    `status.countFloor`. A runbook alone is not accepted, because a missed reader
    is silent data loss (T0 E5). The node also has an emission interlock (floor
    token), so a missing or bypassed operator cannot start emission. Downgrade
    goes through the purge-and-prove state machine (§5.7.5).
11. `[REV3]` Open for the reviewer (E10 is now measured, §13.1): is the marker
    column family acceptable? Material:
    * Measured: the flared main open path of every supported tag (rc67, rc68, rc80,
      rc81, HEAD) refuses a DB with the extra family, before WAL replay, directory
      unchanged, and a refused open is non-destructive (the next open by a binary
      that lists every family recovers all 2000 of 2000 keys, WAL intact). The
      reverse works: purge, flush, bottommost compaction, then
      `DropColumnFamily`, and the old open path opens it with the data intact
      (2000/2000), also when the WAL tail still held records written to the
      marker family. Not covered: the read-only all-families open (no mutation, reads
      of operand shards fail) and the `wal_archive` replay (opens read-write and
      rewrites a Merge-holding DB: the E5 loss path).
    * Option A, marker + operator gate (RECOMMENDED): adds the hands-on-start
      refusal for the main binary at the cost of one empty family on every DB that
      has ever emitted (no data cost; one more family handle in S1+ code, which
      already opens every listed family), the create-before-emission and
      drop-after-proof ordering in the S2 and purge procedures, and a purge step
      to drop it. If a node is stuck with the marker after an aborted purge, a
      new-enough binary still opens it, an old one refuses (fail-closed, which is
      the point). Residual: replay tool and read-only probes by hand with an old
      image remain gate-only.
    * Option B, gate only: no extra family, no drop step, simplest purge; a hands-on
      start of an old flared image on an emitting DB is silently destructive (E5:
      1 of 300 keys left after the WAL drop). Not recommended given R1 is the only
      guard and the failure is silent.
    * Option C, A plus changing the unlisted paths: not possible for released tags
      (the replay and probe code in rc80/rc81 is fixed); it only helps future
      binaries (done in S1 either way).
    Recommendation: A. It is cheap, reversible (drop the family), and the
    measurement shows it blocks the one path that has no other guard, while the
    remaining holes are documented and owned by the operator gate.

## 12. Not measured / assumptions

* `[REV2]` Measured (§13): everything about RocksDB 8.3.2 semantics listed
  there. NOT measured: the 564-591 s scan figure (earlier investigation), the
  (b) estimate, the merge-on-hot-key cost / best S (needs the real write path
  bench), cold-cache open time at 72M keys, power-loss (as opposed to
  process-kill and torn-WAL-tail) behaviour with real fsync loss, and the
  flare-specific integration (the handlers, the guards).
* `[REV3]` Measured (§13.1): E10 (the extra column family and the old open paths).
  NOT measured: the `count_cap` reporting plumbing, the operator gate itself, how
  many external consumers exist, and E10 against the real flared binaries of the
  old tags (the open paths were copied from the tag sources into the standalone
  program; the call sequences are identical to rc67/rc68/rc80/rc81 and HEAD, but
  no flared process was started), power loss with lost fsync, and external tools
  (`ldb`, `sst_dump`) that list every family.
* T0 is a standalone RocksDB program with a model writer, not the flare write
  paths; it proves the RocksDB mechanism the design relies on, not that every
  flare path emits its Merge (that is the per-path test pairs of §9).

## 13. `[REV2]` T0 results (RocksDB 8.3.2)

Program `test/experiments/durable_count_t0.cc` (test code only), full output
`docs/design-durable-key-count-t0-results.txt`. Options mimic flare: two column
families, blob files on, small write buffers (many flushes/compactions).

| # | Question | Result |
|---|---|---|
| E1 | PartialMerge behaviour | Flush/compaction call `PartialMerge` (180 calls for 200 operands over 20 flushes). After a full compaction a shard has 1 operand/value. With `PartialMerge` returning false, operands still collapse at the full merge (bottommost) - correctness does not depend on PartialMerge, only the number of operands between full merges does. A malformed 3-byte operand and `INT64_MAX+1` are silently wrapped/zeroed by a naive operator -> the total operator with poison (§5.1) and the open validation (§5.3). |
| E2 | Crash consistency | 6 writer threads (+ one 500-op batch writer) in a child process, SIGKILL at random points, reopen: sum(shards) == scan in 30/30 kills (`sync_writes=false`) and 15/15 (`true`). A multi-op batch is all-or-nothing together with its Merge. (First attempt had a test-model bug that restarted key models per process; fixed, the counts above are from the fixed run.) |
| E3 | WAL replay | Merge operands that exist only in the WAL replay to the exact count (5000/5000). 40 torn-tail WAL truncations x 3 recovery modes: every opened DB had sum == scan (batch atomicity holds at record granularity). Process-kill and torn tail only; real power loss with lost fsync is not exercised. |
| E4 | Checkpoint | Checkpoints taken while 4 writers run, with `log_size_for_flush` 0 and "never flush": opened read-write and read-only with the operator, sum(shards) == scan each time, so a checkpoint's counter is exact at its sequence. Read-only open WITHOUT the operator opens, but reading shards that still hold operands fails (E5): the operator must be on every open path (R1). |
| E5 | Rolling skew | New binary on old DB: fine (state absent). Old binary on a DB with Merge records: WAL replay silently drops from the first Merge batch under the default recovery mode (1/300 keys left, permanent after its flush), refuses to open under TolerateCorruptedTail/AbsoluteConsistency, silently drops under SkipAnyCorrupted; SST operands break its `Get`, iterator scan and compaction/later writes. Operator name is not checked by RocksDB at open. -> R1/R2/R3, name pinned by test. |
| E6 | Failing operator | A false return makes every `Get` of the key `Corruption` and leaves operands unmerged (no background error in 8.3.2). A total operator with sticky poison is detectable and compaction-safe -> §5.1. |
| E7 | Audit | sum(shards)@snapshot == scan@same snapshot, 12/12 under 6 writers: the §7 audit needs no write pause. |
| E8 | Online backfill (§6.2) | Old copy (120k keys), writers deleting/recreating old keys and creating new ones concurrently; exclusion for step 1, snapshot, scan of SN, `Merge(+C)`+`ready`: sum == scan at 6/6 later snapshots under load and after reopen. A crash before step 4 leaves `backfilling` with sum != scan, so open must trust the state, not the sum. |
| E9 | Downgrade purge | Delete the namespace, flush, forced bottommost compaction: 0 merge operands left, old binary opens, scans 400/400, writes and compacts. |

### 13.1 `[REV3]` E10 results (RocksDB 8.3.2)

Program `test/experiments/durable_count_e10.cc` (test code only), full output
`docs/design-durable-key-count-e10-results.txt`. The old open paths are copied
from the tag sources (`git grep` of `DB::Open`, `OpenForReadOnly`,
`ListColumnFamilies` in v0.1.0-rc1/rc20/rc40/rc67/rc68/rc80/rc81 and HEAD):
rc1..rc40 open with the one-argument `DB::Open` (default family only); rc67, rc68,
rc80, rc81 and HEAD open through `_open_db` (`ListColumnFamilies`, keep only
`default` and `flare_repl_meta`, `DB::Open`); the read-only probes and the
`wal_archive` replay (rc80 onward) list and open all families. Source DBs are
written by a separate process that exits without a clean close (half of the 2000
writes only in the WAL); the directory before and after each attempt is compared
by size and hash (LOG excluded).

| # | Question | Result |
|---|---|---|
| E10a | Old main open vs a DB with the marker family | `_open_db` (rc67..HEAD): `Invalid argument: Column families not opened: __flare_count_v1`, in all marker scenarios (with and without the meta family, with and without Merge operands in SST and WAL). Directory UNCHANGED (no WAL deleted, no flush, no MANIFEST/OPTIONS). The legacy one-argument open (rc1..rc40) refuses likewise. |
| E10b | Non-destructive | After a refused open, a binary listing every family opens the same directory and sees 2000/2000 keys (the WAL tail was not consumed). |
| E10c | Paths that list every family | Read-only all-families open: opens, directory unchanged, reads of operand shards fail (scan returned 0 keys). `wal_archive` replay: opens read-write, and on a Merge-holding DB deleted the WAL files, flushed and rewrote CURRENT/MANIFEST (E5 loss path). The marker does NOT stop these two. |
| E10d | Control without the marker | A Merge-holding DB without the family: `_open_db` opens "OK" with 0 keys visible (silent, E5). |
| E10e | Purge then drop | Delete namespace, flush, forced bottommost compaction, `DropColumnFamily`: `_open_db`, read-only all-families and replay open, 2000/2000 keys. The same when the WAL tail still holds a write to the dropped family (2000/2000). The dropped family is no longer listed. |
| E10f | Wrong order | `DropColumnFamily` with Merge records still in the WAL: `_open_db` opens "OK" with 0 of 2000 keys: dropping the marker before the proof removes the only guard (order is part of the procedure, §5.7.5). |
| E10g | Checkpoint | A checkpoint of a marker DB carries the family: `_open_db` refuses it, the read-only all-families open accepts it. |

Limits: standalone program with copied call sequences (no flared process), process
exit not power loss, one RocksDB build, `ldb`/`sst_dump` not run.

Not covered by T0 and left to S1/S2 tests: the shard-count choice (S=1 vs 4 vs
16 on the memtable hot key), flare's handlers, real-scale timing.


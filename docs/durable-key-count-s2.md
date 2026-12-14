# Durable live-key count, stage S2 (implementation)

Design: `docs/design-durable-key-count.md` rev3 + E10, section 8 "S2"; S1 is
`docs/durable-key-count-s1.md`. S2 is the first stage that **emits**: every write that
creates or deletes a key carries its delta in the same WriteBatch, and an open after any stop
(clean, crash, `kill -9`, liveness kill) reads the counter instead of scanning every value.

## There is no switch

User rule (overrides the design text): no ini key, no Helm value, no operator flag turns the
counter on or off. What exists instead:

* **The node** keeps a counter exactly while its counter state is `ready`. `ready` is written
  only by a local procedure that has just established the invariant itself (below), and only on a
  node the operator has **armed**. Arming is a durable, node-level permission
  (`<data_dir>/DURABLE_COUNT_ARMED`, written by `durable_count arm <token>`); it is never taken
  from a received batch.
* **The operator** arms a pod only when the S1 gate is open for the current spec generation and
  the verified floor is `count_cap` 2 (every pod, backup/restore tool, migration template, rollback
  image and consumer of the inventory is S2 or later), in the order of design 5.5. A cluster that
  cannot pass the gate (an unknown reader, a tag-only image, an inventory not accepted, an S1
  image anywhere) is never armed and stays as it is. A cluster that did not configure
  `spec.countGate` is not even probed.
* The only test seams are `FLARE_TEST_TRUNCATE_STOP_AFTER_CHUNKS` (unset in production) and the
  `set_durable_count_armed_for_test` / `*_for_test` methods of the unit tests.

No case was found that needs an operator-facing control. (Questions for the reviewer are listed in
the report, not made into flags.)

`spec.durableCount.enabled` (S1) stays readable and is no longer needed: configuring
`spec.countGate` is the request. The chart and the CRD say so.

## What S2 changes in flared (per item of design 8, S2)

| Item | Where | Behaviour |
|---|---|---|
| emission on every write path (5.2) | `storage_rocksdb.cc` `_dc_merge` and the sites below | one `Merge(shard, delta)` in the **same** WriteBatch as the data change, only when `durable_count_on()`; an overwrite and the delete of an absent key emit nothing |
| set / add / replace / cas / append / prepend / touch | `set()` | a Put that creates the key is a batch `[Merge(+1), Put]` |
| incr / decr | via `set()` | never creates a key: no delta |
| remove, expiry on get, the reaper | `remove()` | a Delete of a present key is a batch `[Merge(-1), Delete]` |
| forwarded write | `apply_forwarded_change` | the delta (from the slot-locked `existed` probe) joins the data + metadata batch |
| WAL apply | `_apply_wal_batches` (also single batch) | the group's own `items_delta` joins the commit batch |
| raw replicated batch | `apply_batch`, `apply_batch_with_lsn` | the **receiver's own** delta from its own probes is appended after the S1 strip removed every counter operation of the source |
| snapshot tail | `rewrite_snapshot_tail_batch` then `apply_batch_with_lsn` | as above |
| snapshot / restore | `_swap_in_verified` | the checkpoint's counter namespace was already dropped (S1); the receiver's own scan (kept) writes **its own** counter after the copy identity is settled. Not trusted from the source (design 5.2 REV2, Q9) |
| copy switch / adopt_history | `switch_to_staging`, `adopt_history` | the staged copy carries the counter its **own** staging seed wrote (state names the staged copy's id): validated, then **no scan** |
| resets | `hard_reset`, `quarantine_reset`, `_emergency_reopen_empty` | exact 0, and `ready` at once on an armed node |
| truncate / flush_all | `truncate()` | deletes in chunks of 1000, each with one `Merge(-n)`: a kill between chunks leaves an exact counter |
| open (5.3) | `open()` -> `_dc_seed` | the validated counter (no scan); else the clean-shutdown record; else one exact scan. Never reports an unvalidated count (fault matrix below) |
| Stage 1 backfill (6.1) | `_dc_seed` -> `_dc_install` | an armed node with no counter (an old copy) scans once at the open, **before serving** (`count_exact` true at serving time), creates the marker family, and writes the counter in one synced batch. Later opens read it |
| node interface | `op_durable_count.cc`, `op_stats.cc` | `durable_count arm <token>` / `disarm` / `status`; `STAT durable_count off\|armed\|ready`, `durable_count_ready`, `curr_items_exact`, `live_count_fault_total`, `live_count_emitted_total` (Prometheus: `flare_node_durable_count_ready`, `flare_node_curr_items_exact`, `flare_node_live_count_fault_total`, `flare_node_live_count_emitted_total`) |

### Decisions that differ from, or complete, the design text

1. **Merge first.** `set()` and `remove()` read `GetLatestSequenceNumber()` after the write as the
   ORDER LABEL. The follower's WAL decoder labels the Put/Delete with its own position in the batch.
   With `[Merge, Put]` the Put is the batch's last sequence, so both agree (with `[Put, Merge]` the
   label would be one too high).
2. **The state names the copy by its uuid**, not by `uuid:generation`. A generation bump (truncate)
   keeps the copy; a new uuid (swap, reset, restore, staging) is another copy, and the state is
   rewritten (`_dc_rebind_identity`) or, for a foreign state, not trusted.
3. **The open reads the counter after the copy identity is settled**, which moved the seed in
   `open()` below the identity block. The clean-shutdown record is read **before** the identity
   writes (it is valid only while no sequence number was spent) and used afterwards.
4. **count_cap is 2 and the marker records `required_cap` 2.** Rolling an emitting copy back to an
   S1 binary would otherwise open it (cap 1 >= 1), write counted keys without their deltas and
   leave a `ready` counter that is wrong when S2 returns. With the marker at 2, an S1 flared (and an
   S1 read-only probe or WAL replay) refuses the directory, which is unchanged
   (`docs/durable-key-count-s1.md`: fail closed). The consequence is deliberate: arming needs every
   reader at 2 (`CountEnable.armFloor`), the S1 gate floor (1) stays the condition that a reader
   tolerates what is emitted, and an S1 image is no longer a valid rollback target of an emitting
   cluster.
5. **Swap-in from a foreign checkpoint keeps its scan** (design 5.2 REV2 wins over the S2 bullet
   "scans skipped when ready"): the source's counter cannot be trusted without an end-to-end
   checksum (Q9). What is skipped is the scan at `switch_to_staging` and `adopt_history`, where the
   counter is the node's own.
6. **A counter that is not validated is never kept.** A node that is not armed and finds a counter
   it did not build (a restored backup, a foreign state) scans and removes the namespace; an armed
   node scans and rewrites it. `disarm` deletes the namespace first and the permission second.

### Open fault matrix (5.3)

| Found at open | Class | What happens |
|---|---|---|
| no state | old copy | armed: Stage 1 (scan, install); not armed: as before S2 (record or scan) |
| state `ready:v1:16:<uuid>`, 16 shards of 8 bytes, none poisoned, total in [0, 2^62] | exact | `curr_items` = sum, no scan |
| shard of another size, a missing shard, a poisoned shard (`INT64_MIN`), an overflowed or negative total | **fault** | `live_count_fault_total`++, error log, exact scan, the namespace is rewritten |
| state of another copy / another shard count / `backfilling` / a newer format | foreign | scan, rewritten (armed) or removed (not armed); not counted as a fault |

## What S2 changes in the operator

| Piece | Where |
|---|---|
| the enable decision (pure) | `StateMachine/CountEnable.lean`: `armPlan`, `armDue`, `armToken`, parsers of `STAT durable_count` and of the arm reply |
| the pass | `Main.lean` `runCountEnable` (every 60 s, lease holder only): reads every pod's stats in parallel, arms the pods the plan names (non-masters first; a partition's master only when every other pod of that partition is `ready` or cannot be armed), at most 2 per pass |
| the restart that builds the counter | `Rolling.Candidate.armDue`: an armed pod that is not `ready` is a rolling candidate, replaced like an outdated pod (one at a time, only while the cluster is stable, non-masters first, a master last through the ordered handover). A pod that restarted and is armed again is not restarted a second time |
| gate coupling | `countGateOpenRef` (this pass found the gate open for a cluster that configured `spec.countGate`, fresh within three passes); `armFloor` 2 |
| the request | `Spec.requested` = `spec.countGate` present (or the S1 `durableCount.enabled`) |

The token `v1:<verifiedCap>:<inventoryRev>:<hash>` is tied to the cluster, the floor, the accepted
inventory revision and the rollback image. It proves to the node that a gate ran (design 5.7.3
item 3); the proof of the readers remains the CR status.

## Tests

* `test/lib/test_storage_rocksdb.cc` `test_durable_count_*` (15 tests, ~10 000 assertions): Stage 1
  backfill then a kill reads the counter (no scan, marker created, marker row 2); every local write
  path, each followed by kill + reopen with `counter == full scan` and a check that a creating write
  emits and an overwrite / absent delete does not; truncate (and killed between chunks); forwarded
  changes; replicated paths (raw batch, `apply_batch_with_lsn`, WAL apply single and group, snapshot
  tail) on a receiver with an extra local key, whose counter is its own, not the source's; the
  source's counter made wrong on purpose into an armed and an unarmed receiver; an S1-style
  unarmed follower of an emitting master (rolling skew); the open fault matrix (8 cases); an unarmed
  node never keeps or emits a counter; arm needs a gate token at floor 2, disarm; swap-in writes the
  receiver's own counter; the switch runs no scan for a staged copy with its own counter; resets and
  a restored copy; **SIGKILL of a child process under four writer threads**, repeated 6 times with
  `sync_writes` on and off, and the open reads the counter and equals a full scan.
* `flare_operator/FlareOperatorTests/UnitTestsCountEnable.lean`: the order (replica before master,
  master waits for its partition, S1 absent does not block, another partition does not hold back),
  a reader below the floor / unread / tag-only / unaccepted inventory arms nothing, S1 pods keep the
  arm closed while the S1 gate is open, the token, the arm reply, and the rolling hook.

## Not in S2 (listed in the report)

* The audit (design 7) and the online Stage 2 backfill with the 6.3 consumer changes: S3.
* The wire `count_cap` in the dial hello (released binaries parse it strictly) and the per-consumer
  refusal of a WAL stream (5.7.3 item 4).
* `STAT count_purge` and the operator's purge state-machine inputs; the node-side floor token is a
  well-formedness and floor check, not a secret.
* Standbys (`flare-wal-standby`): their storage reads the same permission file, but no operator path
  arms them yet (inventory input).
* Retiring the clean-shutdown record (S4).

## Measurements (2026-12-12, this tree, local NVMe, 8 cores, RocksDB 8.3.2)

Program `test/experiments/durable_count_s2_cold_open.cc` on the real `storage_rocksdb`.

**Cold open after `kill -9` (design 10).** A database filled through `set()` by 16 threads with the
production-like mix (90% 100-byte values, 10% 6 KB values in blob files), armed, then `SIGKILL`ed
while writing (no clean close, WAL tail pending), 59.5 GB on disk, **65,005,485 live keys**. The page
cache of every file was evicted (`posix_fadvise DONTNEED`) before each step:

| | seconds |
|---|---|
| `open()` with the durable counter (WAL replay included): `scans=0`, `count_exact=1`, `curr_items=65005485` | **0.296** |
| the full scan the open used to run (one blob read per key), same database, cold | 64.6 |

The counter equalled the scan (65,005,485). Extrapolation to 72M keys: the counter open does not
depend on the key count (17 point reads plus the unchanged WAL replay), so it stays at well under a
second; the scan would be about 72 s here (production measured 564-591 s on its slower storage).
The target of "tens of seconds" is met with a large margin on this hardware; the production figure
needs the production volume. The fill took over an hour because of blob writes and compaction on the
same disk, so the target 72M was not reached; 65M was the state at the kill.

**Write cost, 3M creates, 16 threads, 100-byte values, no fsync** (creates per second, two runs each):

| | counter off | counter on |
|---|---|---|
| S=16 (shipped) | 181k, 193k, 187k, 199k | 98k, 98k, 112k, 100k |
| S=1 | 182k, 201k | 114k, 117k |
| S=4 | 170k, 205k | 99k, 103k |
| S=64 | 200k, 179k | 95k, 97k |

A batch without the Merge costs nothing (173-179k with the Merge elided), so the cost is the extra
memtable/WAL entry: about +1 microsecond per create single threaded (453k to 312k/s). It applies only
to creates and deletes; an overwrite emits nothing. More shards did not help; S=1 measured about 15%
faster than 16, within a noisy environment. S stays 16 (the design value; the state carries S, so a
change is a format bump that makes the next open scan once). Whether S=1 is wanted is a question for
the reviewer.

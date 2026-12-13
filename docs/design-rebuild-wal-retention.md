# Design: keep the sender's WAL until the rebuilding receiver has read it

Status: design, nothing implemented. Base: `fix/rebuild-wal-gap-and-slice` (a lost range is reported as purged; catch-up reads bounded slices).
Evidence: the scaled rebuild report (steps 1-8, model §2, proposals 2 and 8), runs R1-R4. Numbers below marked "cold" use 12.1 s/GB per key scan, "hot" 1.45 s/GB.

## 0. Problem in one paragraph

`op_repl_snapshot::_run_server` pins file deletions (`disable_file_deletions`) from before the checkpoint to the end of the stream.
After the unpin, the WAL the receiver still has to read (`cp_seq` onward, during key scan #1, `adopt_history`'s scan #2, catch-up #1, the copy-switch scan #3 and
catch-up #2) is protected only by `rocksdb-wal-ttl-seconds` and `rocksdb-wal-size-limit-mb`, enforced by RocksDB's own archive purge on its own schedule. A run
with a 1 GB cap lost a middle range (R2) and the rebuild never converged. While the pin is held, it also keeps every obsolete SST (and a pin ignores the cap: the WAL peaked at 13.4 GB on a 10 GB cap).

The WAL that must survive is `rate x 715 B x (T_serve + 2*T_scan)`: 10 GB at 300 GB / 750 per s / 51200 KB/s, 100 GB at 7500 per s.

## 1. Mechanism

### 1.1 Options considered

| | A. extend the existing pin (`DisableFileDeletions` until catch-up ends) | B. archive to a separate directory (hard-link WAL files into a hold dir) | C. a counted, expiring WAL **hold** (lease) that only lowers the floor of the WAL purge |
|---|---|---|---|
| WAL kept | yes | only what the linker saw | yes |
| Obsolete SSTs kept | **yes, for hours**: every compaction input stays. Order of magnitude (unmeasured): compaction write volume = write-amplification x ingest, i.e. tens of GB per hour at 7500/s, unbounded by the copy size | no | no |
| Races | none | RocksDB has no "WAL archived" hook: a file archived and purged between two linker ticks is lost; the hard-link of a live WAL cannot be told from one still being appended to | none, if flared (not RocksDB) does the purge |
| Reader | `GetUpdatesSince` as today | needs a second WAL reader over a foreign directory | `GetUpdatesSince` as today |
| Bound on disk | none (pin ignores the cap) | per-hold directory, easy | explicit budget (§2) |
| New code | small | medium + a new reader | medium, mostly reuses `wal_pin` |

**Choice: C.** A hold is "do not purge WAL at or after sequence F while this hold is alive". It is not `DisableFileDeletions`, so obsolete SSTs are deleted as usual
(WAL-only hold). A is rejected for the SST cost, B for the race and the second reader.

### 1.2 How C works with RocksDB

RocksDB's own archive purge cannot be told about a hold (`WAL_ttl_seconds` / `WAL_size_limit_MB` are open-time DB options, not settable at run time). The code
already has the other half: a handle opened with `wal_pin::kKeepAllTtlSeconds` / `kKeepAllSizeLimitMb` and `recycle_log_file_num = 0` makes RocksDB archive every obsolete
WAL file and purge none, and `storage_rocksdb::_wal_archive_purge_locked` (called from `wal_pin_tick`) applies TTL and size cap itself. Today this is on only when a `WAL_PIN` marker exists at open.

Change: **every RocksDB copy opens with the keep-all WAL options, and the flared tick is the only thing that purges the archive**, by this rule:

```
purge candidates   = archived WAL files, oldest first (GetSortedWalFiles gives StartSequence per file; live files are never candidates)
protected floor F  = min over { valid WAL_PIN seq, every valid hold's floor }          (no holds: F = +inf)
a file i is deletable by a hold-free policy (TTL, size cap) as today, and additionally
    only if  StartSequence(file i+1) <= F        (the whole file lies below F)
over-budget: see §2 (a hold that exceeds its budget is dropped first, then the rule runs without it)
```

Without a hold behaviour is today's (TTL 24 h, 10 GB cap), with the tick's granularity (default 10 s) instead of RocksDB's. Obsolete SSTs are untouched (no pin).
`DisableFileDeletions` stays only where it is needed for exactness: nothing in a rebuild needs it once the checkpoint exists (its hard links keep its own SSTs).

The serve-time pin in `op_repl_snapshot::_run_server` is **replaced by the hold**: the hold is taken (floor = current last sequence, then moved to `cp_seq`) before
`CreateCheckpoint`, and `enable_file_deletions` on exit goes away for this path. The SSTs compacted away while the stream runs are still kept by the checkpoint's hard links until step 4 removes the checkpoint — that
cost is inherent in serving a consistent copy and is bounded by the transfer time, not by the scans and catch-up.

### 1.3 Lease protocol

A hold is owned by one rebuild: key = `(receiver address, rebuild attempt id)`; one live hold per receiver (a new request from the same receiver replaces its old hold).

State on the sender, persisted as one small file per hold in `data_dir/WAL_HOLD/<id>` (tmp + fsync + rename + fsync dir, same helpers as `wal_pin`): `id`, `owner`, `floor_seq`,
`created_ms`, `max_age_ms`, `budget_bytes`, `last_renew_ms` (not persisted on every renew; reset at load, §3). It must be readable before `DB::Open` only for the keep-all decision, which is now unconditional, so a marker file is only about re-loading holds after a restart.

Wire (text protocol, forward compatible like the existing tokens):

- **Acquire**: a trailing token on the `repl_snapshot` request (`hold <attempt id>`, after the existing optional `capture`). A sender that does not know it ignores it (the parser already ignores unknown trailing tokens); the receiver learns the sender's capability from the result line: the sender answers `STAT hold <id> <floor_seq> <budget_bytes> <max_age_s>` before the file list; absent = old sender.
- **Renew / advance**: a new command `repl_hold renew <id> <applied_seq> <phase>` (phase: `transfer|scan1|adopt|catchup1|switch|catchup2`), reply `STAT hold_result <ok|dropped:<reason>|unknown>`. `applied_seq` moves the floor up (the receiver has applied everything below it) so the held bytes shrink as catch-up proceeds. Sent every 30 s by a **separate thread of the receiver's rebuild handler**, because the scans block the handler thread.
  Every catch-up slice request (`repl_sync_wal`) also carries the hold id as a trailing token and counts as a renew.
- **Release**: `repl_hold release <id>`: on Active (after catch-up #2), on every abort path of `_staged_rebuild` (the same exits that call the staging cleanup), and by the sender at expiry. Idempotent.
- The renew reply is also the early warning: `dropped:over_budget|max_age|liveness|disk` tells the receiver (hours earlier than the first catch-up) that the range is lost; it stops with reason `hold_lost` instead of spending 2 scans first.

Hold lifetime on the sender: alive while `now - last_renew < liveness_ttl` (default 10 min = 20 missed heartbeats) **and** `now - created < max_age` **and** held bytes <= budget **and** free space above the floor (the existing `_wal_pin_floor_bytes` rule, `free < floor` drops the hold, as it does for the handover pin). Whichever hits first drops it.

Interaction with the handover `WAL_PIN`: unchanged protocol; its seq is one more input to the same F. Its keep-all open is now the normal open.

## 2. Bounds and failure

### 2.1 Budget

`hold_budget_bytes` (per node, shared by all holds) = `min(configured max, free_bytes_now - floor)` where `floor` is the existing `rocksdb-rebuild-reserve-bytes / 2`.
The configured maximum is a plain numeric limit (`rocksdb-wal-hold-max-mb`), not a switch; unset = only the free-space term applies. A hold also has `max_age` (default 12 h: 2x the 300 GB / 51200 cold window of 5.2 h).

Needed budget (model, one partition carrying the whole load, cold scans, x1.5 margin; WAL 715 B per write):

| copy | bwlimit KB/s | window | H at 750/s | H at 7500/s | budget at 750/s (x1.5) | budget at 7500/s (x1.5) |
|---|---|---|---|---|---|---|
| 47 GB | 51200 | 0.81 h | 1.6 GB | 15.7 GB | 2.4 GB | 23.6 GB |
| 47 GB | 262144 | 0.41 h | 0.8 GB | 8.0 GB | 1.2 GB | 12.0 GB |
| 300 GB | 51200 | 5.20 h | 10.0 GB | 100 GB | 15 GB | **150 GB** |
| 300 GB | 262144 | 2.64 h | 5.1 GB | 51 GB | 7.7 GB | **76 GB** |

### 2.2 Disk headroom this implies

- **Sender**: free space must cover `budget + floor`, plus the SSTs the checkpoint keeps during the transfer (not measured; scale with write-amplification x ingest x `T_serve`; to be measured by the harness, §5). At 300 GB / 7500 per s / 51200 that is about 150 GB + floor; at 750/s 15 GB.
- **Receiver**: copy `S` + 1.5 x backlog (staging applies the backlog through its own WAL and memtable: 46.8 GB for a 30.4 GB copy in R3) + reserve.
- **Operator precheck** `free < 1.25 x copy_bytes + 2.25 GiB` (checked on the receiver): it leaves `0.25 S + 2.25 GiB` for the backlog.

| copy | bwlimit | rate | receiver need `S + 1.5 H` | precheck passes at | covered? |
|---|---|---|---|---|---|
| 47 GB | 51200 | 750 | 49.4 GB | 61.2 GB | yes |
| 47 GB | 51200 | 7500 | 70.6 GB | 61.2 GB | **no** |
| 47 GB | 262144 | 7500 | 59.0 GB | 61.2 GB | barely |
| 300 GB | 51200 | 750 | 315 GB | 377 GB | yes |
| 300 GB | 51200 | 7500 | 450 GB | 377 GB | **no** |
| 300 GB | 262144 | 7500 | 377 GB | 377 GB | no margin |

So the precheck is right for today's 750/s and wrong at 10x. The sender should publish the number the operator needs: in the `repl_snapshot` answer (`STAT hold ... predicted_bytes`) and in stats, so the precheck can use `free >= S + 1.5 x predicted_H + 2.25 GiB` instead of `1.25 S + 2.25 GiB` (change in the operator, not here). Nothing in this design changes the receiver's own space watch.

### 2.3 When the bound is hit

Two layers, so a stuck or dead receiver cannot fill the sender's disk and a hopeless rebuild does not start:

1. **Refuse at start (prediction)**: the sender estimates `rate` from the sequence advance over the last 10 min (`WAL bytes/s` is directly measurable: bytes of WAL written), `window = 2 S/bw + 2 S x t_scan` (`t_scan` default 12.1 s/GB, the cold measurement) and answers `hold_budget` (with the predicted and the available bytes) if `1.25 x rate x window > budget`. The receiver treats it like `source_unverifiable`: **parked** (`rebuild_blocked=hold_budget`, `rebuild_parked`), nothing transferred, live copy kept. The message says what to change: bwlimit (shortens `T_serve`), budget, or load.
2. **Drop at run time (backstop)**: over budget, over `max_age`, liveness expired, or disk below the floor: the hold is dropped, logged `CRITICAL`, counted by reason, and the sender's purge proceeds. The receiver learns it from the next renew (`dropped:<reason>`) or from `lsn_purged` (now truthful) and stops with `hold_lost`.
   **Not an automatic rebuild again**: the same load and budget would repeat the same loss for hours. After a drop the rebuild is parked like `blocker::stop` does; the operator resumes it with `rebuild_resume` after changing the cause. Decision D2 below.

The live copy of the receiver and the data of the sender are never touched by a drop: a drop only releases WAL retention.

## 3. Restarts and mixes

| event | behaviour |
|---|---|
| sender restarts during the stream | the stream is cut, the receiver discards its staging; the hold is reloaded from `WAL_HOLD/`, gets `last_renew = load time`, and expires after the liveness TTL (the receiver releases it earlier on its abort path). Checkpoint directories `snapshot.serve.*` are cleaned at start as today. |
| sender restarts after the stream (scans / catch-up) | keep-all open keeps the archive; holds reload with a fresh liveness window; the receiver's heartbeats resume (it retries; a failed renew is not fatal until the TTL). WAL from before the restart is replayed/archived by RocksDB, `GetUpdatesSince` continues across it as it does for any follower. If the marker is lost (disk replaced): renew answers `unknown`, receiver stops with `hold_lost`. |
| receiver restarts | heartbeats stop, the hold expires in <= 10 min; the new attempt takes a new hold (replaces the old one: same owner). Whether a restarted receiver resumes a staging dir or discards it is an implementation check in `_staged_rebuild` (not verified here); either way the hold follows the receiver's liveness. |
| operator restart (rolling restart of either pod) | same as the pod's own restart; the data dir must be persistent. On a node with a non-persistent data dir the WAL itself is gone and the hold is `unknown` after restart: rebuild again (this is why tmpfs-backed nodes are excluded). |
| master switch of the sender's partition during the hold | **the hold is on a node, not on the role.** The old master keeps the hold (its WAL is its own physical log) until the receiver releases it or it expires. The receiver's catch-up is epoch-bound: after a promotion the history epoch moves and the catch-up is refused (`another history`), so the receiver aborts, releases, and starts again against the new master (a new hold there). The two holds can coexist for at most the liveness TTL. Holds are never copied or moved between nodes. |
| new sender, old receiver | the receiver never renews: the hold lasts the stream plus one liveness TTL (10 min) — never worse than today (today: nothing after the stream). The sender logs `hold_no_renew`. |
| old sender, new receiver | no `STAT hold` in the reply: the receiver continues exactly as today, logs a warning and counts `rebuild_hold_unsupported`; it does not start the heartbeat thread. |
| mixed versions in one rolling upgrade | each pair behaves as one of the two rows above. The keep-all open is local to a node and invisible on the wire. |
| first start of the new version on an existing node | opens keep-all; its existing archive is subject to the tick's TTL / cap at the first tick (same policy as RocksDB's own, a little later). |

## 4. Observability

Stats on the sender (next to `wal_pin_*` in `op_stats.cc`):

- `wal_hold_active` (count), `wal_hold_bytes` (WAL bytes at or after the lowest floor, i.e. kept only because of holds), `wal_hold_budget_bytes`, `wal_hold_oldest_age_seconds`, `wal_hold_floor_seq`, `wal_hold_predicted_bytes` (last accepted/refused prediction).
- Counters: `wal_hold_taken`, `wal_hold_released`, `wal_hold_dropped_over_budget`, `..._max_age`, `..._liveness`, `..._disk`, `wal_hold_refused_budget`.

Stats on the receiver: `rebuild_hold_state` (`none|unsupported|held|lost`), `rebuild_hold_last_renew_age_seconds`, and `rebuild_blocked=hold_budget|hold_lost`.

Alerts (names in the style of the existing runbook): `FlareWalHoldNearBudget` (held bytes > 80% of budget), `FlareWalHoldAged` (oldest age > 75% of max age), `FlareWalHoldDropped` (any drop counter increases: the rebuild will be parked), `FlareRebuildParkedHold` (`rebuild_blocked` in hold_*). Runbook text: raise the budget or the bwlimit, or shorten the window (other Issues), then `rebuild_resume`.

## 5. Tests

**Unit (`test/lib`, storage_rocksdb)**
1. floor rule: three archived files, a hold at a sequence in file 2: files 1 stays/2 and 3 survive TTL and size pressure; files wholly below F are deleted by policy; a gap never appears for a reader starting at F.
2. WAL-only: with a hold alive and a compaction run, the obsolete SSTs are deleted (compare live files vs directory), the pin-based path of option A would keep them.
3. budget: over budget the hold is dropped, reason counted, the following `get_updates_since(F)` returns `ERR_LSN_PURGED` (not a short success).
4. liveness and max age with an injected clock; renew moves the floor up and frees bytes.
5. persistence: write markers, reopen, the hold is reloaded with a fresh liveness window; a corrupt marker fails closed like `WAL_PIN`; two holds + `WAL_PIN` take the minimum.
6. keep-all open for every copy: a copy without holds purges by TTL and cap through the tick as before; `recycle_log_file_num = 0`.
7. protocol: parser of the `hold` token, old line without it, `repl_hold` renew/release replies, `unknown` after marker loss.

**Harness (`test/experiments/rebuild_converge_local.py`)** with forced purge pressure: small fill (1-2 GB), `--wal-size-mb 64` (a cap far below the need), `--snapshot-bwlimit` low enough for a long window, writers at a rate that makes the window's WAL several times the cap; plus a new sampled column for the sender's obsolete-SST bytes and `wal_hold_*` stats.
- Positive: with the hold it ends Active with the same flags that fail on the base (the R2 shape at small scale), source WAL peak <= budget.
- Negative: budget below the need: refused at start (`hold_budget`), or dropped in the run (`hold_lost`) and parked; no loop.
- Measure: obsolete-SST bytes during the scans with the hold (expected ~0) vs the old pin path (to put a number on §1.1).
- Restarts: kill/restart the source after the stream; the rebuild still ends Active. Kill the receiver: the hold disappears within the TTL (set short in the test).

**E2E (cluster matrix)**: rebuild under write load with a small cap on every node; sender restart, receiver restart, master switch on the source partition mid-hold; old-sender/new-receiver and new-sender/old-receiver pairs; verify the alert metrics move.

## 6. Effect at 10x (300 GB, 7500 writes/s)

The hold removes the retention cause: the range cannot be purged while the hold lives, and the slice memory is already bounded by the base. What remains is what it costs:

| other Issues landed | window `T_serve + 2 T_scan` (cold) | H at 7500/s | sender budget (x1.5) |
|---|---|---|---|
| none, 51200 | 5.20 h | 100 GB | 150 GB |
| none, 262144 | 2.64 h | 51 GB | 76 GB |
| CRC pass out of the limiter, 51200 | T_serve 1.59 h + 2 scans 2.0 h = 3.6 h | 69 GB | 103 GB |
| key scans #1/#2 removed, 51200 | 3.18 h | 61 GB | 92 GB |
| both, 51200 | 1.59 h | 31 GB | 46 GB |
| both, 262144 | 0.31 h | 6 GB | 9 GB |

So **yes, it converges at 300 GB / 7500 per s provided the sender can spend 100-150 GB (51200, no other change)**, and the receiver has `S + 1.5 H` = 450 GB (the precheck at 1.25 S + 2.25 GiB = 377 GB does not cover it). Without
the other Issues the hold turns a silent failure into a 5 h rebuild that needs 150 GB; with scan removal and the CRC change it needs about 46 GB. The hold is necessary (nothing else bounds the retention) but not sufficient for a short rebuild: it does not reduce the two transfers or the three scans.
Catch-up speed (63k/s against 7500/s) and slice memory are not limits, as in the report.

## 7. Decisions for the user

**D1. Every copy opens with the keep-all WAL options and flared does the archive purge.** (Required by §1.2; the hold cannot be done in RocksDB's purge.)
- Options: (a) yes, as designed; (b) only nodes that serve a rebuild (not knowable at open); (c) extend the pin instead (A) and accept SSTs kept for hours.
- Impact: (a) purge granularity becomes the tick (10 s) rather than RocksDB's schedule; behaviour otherwise the same; one code path with the handover pin. No data loss: only archived WAL beyond TTL/cap is deleted, as before. (c) risks disk growth of obsolete SSTs on the master that serves the rebuild, unbounded by the copy size.
- Recommendation: (a). Reversible: restoring RocksDB's purge is a code change, no data format changes.
- If not decided: the implementation cannot start; (c) is the fallback.

**D2. What happens when the bound is hit.** Options: (a) drop and park the rebuild (operator resumes after changing budget/bwlimit); (b) drop and rebuild again automatically; (c) never drop, fail the receiver instead. Recommendation (a) plus refuse-at-start: (b) repeats a multi-hour loss under the same load; (c) can fill the sender's disk, which is the master's. Impact of (a): a missing copy stays missing until the operator acts (alert `FlareRebuildParkedHold`); no data loss. Reversible.

**D3. Budget default.** Options: (a) free-space-based (`free - floor`) with an optional numeric ceiling `rocksdb-wal-hold-max-mb`; (b) a fixed default (e.g. 100 GiB). Recommendation (a): disks differ, and 100 GiB would not cover the 150 GB case nor fit a small disk. Reversible.

**D4 (for the operator side, outside this repository).** Change the precheck from `1.25 S + 2.25 GiB` to `S + 1.5 H_pred + 2.25 GiB` using the number the sender publishes. Without it the receiver fails midway at 10x load, after hours.

## 8. Non-goals / open

- Reducing the transfers and scans (other Issues); the throttle of writes.
- Measured sender obsolete-SST volume at scale: the harness column in §5 will give it; §2.2's sender headroom excludes it until then.
- The wire names (`hold`, `repl_hold`) are proposals; the staging-resume behaviour on receiver restart must be confirmed in `_staged_rebuild`.

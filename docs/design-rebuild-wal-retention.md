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

The serve-time pin in `op_repl_snapshot::_run_server` is **replaced by the hold**: the hold is taken (floor = current last sequence, which is `<= cp_seq`; it moves up only from the receiver's durable cursor, §1.3) before
`CreateCheckpoint`, and `enable_file_deletions` on exit goes away for this path. The SSTs compacted away while the stream runs are still kept by the checkpoint's hard links until step 4 removes the checkpoint — that
cost is inherent in serving a consistent copy and is bounded by the transfer time, not by the scans and catch-up.

### 1.3 Lease protocol

#### Identity of a hold

A hold is bound to the rebuild it serves by a tuple, all four parts fixed at acquire and checked on every later message:

- `owner`: **derived by the sender from the connection's peer address** (`getpeername` of the accepted socket), never from a field the client sends. A hold operation is accepted only on a connection whose peer address equals the stored owner. The peer address is an accounting and scoping key, not an authenticator (the protocol has no authentication): the guard against stale or mistaken messages is the unguessable `hold id` plus the full tuple below; two receivers behind one address are told apart by `attempt`/`copy_id`;
- `copy_id`: the identity of the **staging copy** the receiver is building (`stg->get_copy_id()`; the copy that later becomes live keeps it);
- `attempt`: the rebuild attempt id (`storage_rocksdb::new_attempt_id()`, the staging directory name);
- `epoch` and `master_id`: the history the receiver probed before the copy (`epoch` in `_staged_rebuild`, the `master_id` of the source it probed); it is the history the checkpoint carries.

**Every hold operation carries the whole tuple and is checked against the stored one**: acquire (`attempt`, `epoch`, `master_id`; `copy_id = -`), renew, release, and every `repl_sync_wal` slice request (`<id> <copy_id> <attempt> <epoch> <master_id>`, in addition to the existing history check of the sync). The owner is the peer in all of them. A message missing a part of the tuple (an old receiver) is not a hold operation: it is served as a plain sync and touches no hold.

**Source identity is checked by the sender twice**: at acquire (the sender's current `epoch`/`master_id`, and that it is still the master of the partition, must equal what the receiver sent; otherwise `STAT hold refused:history`, no hold, the receiver takes the existing "another history" path) and again **after `CreateCheckpoint` and before the file list is sent** (same comparison; on a change the hold is dropped with reason `history`, the stream is not started, the checkpoint is removed). A promotion or demotion between the two checks cannot yield a checkpoint of one history guarded by a hold of another. On every later renew and sync the sender compares its **current** `epoch`/`master_id` with the stored tuple as well: a mismatch is `dropped:history`, not an extension.

`hold id` = an opaque token the sender returns at acquire; it is only a handle. A message is accepted only if the tuple it carries equals the tuple stored with that id.
The receiver knows `copy_id` only after `open_staging`, which is after the stream; at acquire it sends `copy_id = -` and `attempt`, and binds the `copy_id` with its first renew (`bind`, once; a second bind with another value is refused). Until bound, the floor cannot move (it stays at the acquire floor), so the unbound window costs nothing in safety.

#### State on the sender

One small file per hold in `data_dir/WAL_HOLD/<id>` (tmp + fsync + rename + fsync dir, same helpers as `wal_pin`): `id`, tuple, `floor_seq`, `created_ms`, `granted_bytes`, `max_age_ms`, `phase`, `boot_nonce` of the receiver. `last_renew_ms` is not persisted per renew; it is reset to the load time at restart (§3). The file is written **before** the reply that grants or moves the floor (an `fsync`ed floor is never lower than what the receiver was told).

#### Wire (text protocol, forward compatible like the existing tokens)

- **Acquire**: a trailing token on the `repl_snapshot` request (`hold <copy_id|-> <attempt> <epoch> <master_id> <boot_nonce>`, after the existing optional `capture`; `copy_id` is `-` until the bind, §1.3; `epoch`/`master_id` are the source identity the receiver expects and are compared with the sender's current ones at acquire and after the checkpoint, test 12). A sender that does not know it ignores it (the parser ignores unknown trailing tokens). The sender answers `STAT hold <id> <floor_seq> <granted_bytes> <max_age_s> <predicted_bytes>` before the file list; absent = old sender. A repeated acquire with the **same** tuple returns the same hold (idempotent: a retried request never makes a second hold).
- **Transfer heartbeat (P-A only)**: `repl_hold beat <id> <attempt> <epoch> <master_id>` (no `copy_id`, no sequence). Accepted when the peer, `attempt`, `epoch` and `master_id` equal the stored tuple and the hold is not yet bound; it **extends the liveness only and never moves the floor**. Reply `STAT hold_result <ok|dropped:<reason>|refused:<identity|history>|unknown>`. After the bind the receiver sends `renew` instead; a late `beat` with a matching tuple is answered `ok`, extends the liveness like a renew and still never moves the floor. While the sender is streaming this hold's checkpoint to the owner, the open stream also counts as liveness (the sender is serving it), so a stream longer than the liveness TTL cannot expire its own hold even if a beat is lost.
- **Renew / advance**: `repl_hold renew <id> <copy_id> <attempt> <epoch> <master_id> <applied_seq> <phase>` (phase: `transfer|scan1|adopt|catchup1|switch|catchup2`). Reply `STAT hold_result <ok|dropped:<reason>|refused:<identity|regress|unbound|history>|unknown>`.
  Sent every 30 s by a **separate thread of the receiver's rebuild handler** (the scans block the handler thread); before the bind the same thread sends `beat` instead (a `renew` before the bind is `refused:unbound` and does not extend the lease, so the receiver never sends one). Every `repl_sync_wal` slice request also carries the tuple above and counts as a renew with the slice's start sequence as `applied_seq` **only if** that sequence is at or below the receiver's durable cursor (it always is: a slice asks for what the cursor still lacks).
- **Release**: `repl_hold release <id> <copy_id> <attempt> <epoch> <master_id>`: on Active (after catch-up #2) and on every abort path of `_staged_rebuild` (the same exits that call `abandon::now` / the staging cleanup). Idempotent. A release whose tuple does not match is refused and changes nothing.
- The renew reply is also the early warning: `dropped:over_budget|max_age|liveness|disk` tells the receiver (hours before the first catch-up) that the range is lost; it stops with reason `hold_lost`.

#### `applied_seq`: the only thing that moves the floor

`applied_seq` is **not** the receiver's in-memory progress. It is read by the receiver's renew thread from the **durable cursor of the staging copy** (`get_repl_last_lsn()` of the staged/adopted copy, the cursor that `catch_up_to` advances through `set_repl_last_lsn`), and only after the write that advanced it has been made durable (the staging DB's WAL synced, i.e. the same condition under which the cursor survives a receiver crash; to be confirmed against `set_repl_last_lsn` at implementation, T-A1 below fails if the cursor can be ahead of the data). Rules on the sender:

1. **Binding**: `copy_id`, `attempt`, `epoch`, `master_id` and the connection's peer must equal the stored tuple; else `refused:identity`, floor unchanged, counted `wal_hold_refused_identity`. A renew or sync carrying another copy, another attempt (a stale thread of an older rebuild), another epoch/master (the history moved; §3 master switch) or arriving from another peer never moves anything. A delayed message still in flight when the epoch switches or a new attempt starts is therefore refused, in whatever order the messages arrive.
2. **Monotone**: `applied_seq` below the stored value is `refused:regress`, no change (a duplicate or reordered renew is harmless; a durable cursor that went backwards means the receiver's copy was replaced or its disk lost: the hold stays where it is and the receiver is told `refused:regress`, it must stop with `hold_lost` and rebuild).
3. **Bounded**: the new floor is `min(applied_seq + 1, last_seq_of_sender)`; the floor never exceeds what the receiver proved durable.
4. **After any restart the value is re-checked**: a receiver that restarts re-reads its cursor from disk before its first renew (the renew thread is created after the cursor is loaded); it never sends a value remembered from before the crash. A cursor that would leave the receiver needing WAL below the stored floor is refused (below), never accepted.

#### Invariants, per phase

Let `need` be the lowest sequence the receiver may still read from this sender. The one safety statement is **`floor_seq <= need` at all times, and WAL at or above `floor_seq` is not purged while the hold is alive**. What `need` is, and where `floor_seq` comes from, differs by phase; no phase applies the other's rule.

| phase | covers | `need` | source of `floor_seq` | invariant |
|---|---|---|---|---|
| **P-A** (acquire) | B1 to B3: from the acquire until the receiver has opened the staging copy and its durable cursor exists | `cp_seq` (catch-up starts at the checkpoint's sequence; no bound cursor of the staging copy exists) | the acquire: `f0 = last_seq` read **before** `CreateCheckpoint`, so `f0 <= cp_seq`. Fixed; **no message moves it**. Liveness in this phase comes from `repl_hold beat` and from the open stream (§1.3 wire); an unbound `renew` is `refused:unbound` and is never sent | **IA**: `floor_seq = f0 <= cp_seq = need` |
| **transition** | the first renew that carries a bound `copy_id` and a durable cursor `C` | `C + 1` | accepted only if the tuple matches and `C + 1 >= floor_seq` (the receiver needs nothing below the floor; otherwise `refused:regress` and the receiver stops with `hold_lost`: it would read a range the floor never covered); new floor `min(C + 1, last_seq)`, persisted before the reply | the floor rises to `C + 1 = need'`; everything the receiver can still ask for (`>= C + 1`) is at or above it, so **nothing it needs is released by crossing** |
| **P-B** (cursor) | B4 to B9 | `durable_cursor(copy_id) + 1` | only an accepted renew/sync of the bound tuple, with `applied_seq` read from the durable cursor | **IB**: `floor_seq <= durable_cursor(copy_id) + 1`, monotone non-decreasing |

Why the crossing is safe: the staging copy's cursor is durable at `cp_seq` when the checkpoint is adopted (to confirm at implementation, `T-A1`), so the first value it can report is `>= cp_seq >= f0`, at or above the floor. In P-A the claim depends on no receiver state, only on the sender's own `f0 <= cp_seq`. In P-B it depends on the durable cursor alone, re-read after every restart. A restart in P-A has no cursor to lose; a restart in P-B has a cursor `>=` every reported value (`T-A1`) or the renew is refused as `regress` (the hold stays, the receiver stops).

**IC** (all phases): a hold ends only by release (receiver done), a drop reported to the receiver (renew reply or `lsn_purged`), or fencing (below); never silently. **ID**: the hold file is persisted before the reply that grants or moves the floor.

**Shipping gate `T-A1` (cursor durability).** The P-B floor advance ships only if `T-A1` passes: after a simulated crash (unsynced writes dropped) the reloaded cursor of the staging copy is `>=` every `applied_seq` ever reported. If it cannot be made to pass, the advance is not shipped: the floor stays at `f0` for the whole rebuild and the renew remains a heartbeat. That is still correct (it holds more WAL, which §2's budget already covers because `H` is computed from the acquire). The gate is repeated in §5 and §8.

#### One live hold per receiver, and attempt replacement

A new attempt from the same receiver **does not replace** the old hold. The old attempt may still be running (a late catch-up slice, a switch in flight) and may still need its WAL. A hold is released only by one of:

1. **Explicit release by the old attempt** (tuple matches): the normal path; `_staged_rebuild` releases on abandon before it starts the next attempt (the next attempt id is made after `abandon::now`).
2. **Expiry**: liveness TTL, max age, budget, disk (§1.3 lifetime rule).
3. **Fencing**: the new acquire carries a `boot_nonce` greater than the old hold's, and states that the receiver process has started anew. A restarted receiver process cannot be running the old attempt (one flared process per address: the old process is dead, its in-flight slice requests are on closed connections), so the old attempt is proven dead **provided the restarted receiver does not resume the old staging directory**. That last condition is not verified today (open question in §8, decision D5). **Until D5 is settled the rule is disabled and only (1) and (2) apply**: after a receiver restart the old hold lives at most one liveness TTL.

Until one of the three happens the old and the new hold **coexist**, both counted in the aggregate budget (§2.1); the new acquire is refused `hold_budget` (`retry_after` is information only) if the aggregate cannot hold both. The receiver then **parks**, like every hold outcome (§2.3: one rule), and the operator resumes with `rebuild_resume`. The old attempt releases on abandon before the next acquire, so this refusal means the budget is insufficient or the release was lost (that hold expires within the liveness TTL).

Handling of the odd cases (each has a test, §5):

- **Duplicate acquire, same tuple**: idempotent, same hold, no second charge.
- **Second acquire, same owner, other attempt, old hold alive**: coexistence as above; at most 2 holds per owner (a third is refused `hold_budget`) so a loop of failing attempts cannot multiply holds.
- **Stale renew** (old attempt's tuple after its hold was released, expired or fenced): `unknown` or `dropped:superseded`; no effect on the new hold. A renew bearing the new attempt but the old `copy_id`: `refused:identity`.
- **Stale release** (old tuple, hold already gone): `unknown`, no effect; a release can never release another attempt's hold because the tuple is checked.
- **Late renew after drop**: `dropped:<reason>` again (the reason is remembered until the hold's file is garbage-collected after one liveness TTL), so a receiver that missed the first reply still learns.

#### Hold lifetime on the sender

Alive while `now - last_renew < liveness_ttl` (default 10 min = 20 missed heartbeats) **and** `now - created < max_age` **and** held bytes `<= granted_bytes` **and** free space above the floor (the existing `_wal_pin_floor_bytes` rule: `free < floor` drops the hold, as it does for the handover pin). Whichever hits first drops it. Only an **accepted** renew or beat, or the open snapshot stream of this hold, extends the lease; a refused message (identity, regress, unbound, history) does not.

Interaction with the handover `WAL_PIN`: unchanged protocol; its seq is one more input to the same F. Its keep-all open is now the normal open.

## 2. Bounds and failure

### 2.1 One definition of the margin and the budget

One constant, used at admission, at grant and in the receiver's precheck:

```
K = 1.5                                   (hold_margin, a plain numeric limit, not a switch)
H            = rate_wal_bytes_per_s x window            (predicted WAL while the hold lives)
window       = T_serve + 2 x T_scan                      T_serve = S / bwlimit, T_scan = S x 12.1 s/GB (cold)
need(H)      = K x H                                     (what a hold is granted and refused against)
M_sst        = W x rate_wal_bytes_per_s x T_serve        (obsolete SSTs the checkpoint keeps while it is served; W = 12, measured 1.8-10.8, see 2.1a; not capped at S)
available    = free_bytes_now - floor - M_sst - sum(granted_bytes of the other live holds)
admit        iff need(H) <= available                    (refused otherwise: hold_budget)
granted_bytes = need(H)                                  (a hold is dropped when its held bytes exceed it)
```

The previous text refused at `1.25 x H > budget` while sizing the budget with `1.5 x H`; both now use `need(H) = K x H`. `rocksdb-wal-hold-max-mb` (optional numeric ceiling on `granted_bytes` of one hold) is the only other term; unset = only `available` limits. `floor` is the existing `rocksdb-rebuild-reserve-bytes / 2`.

**Aggregate budget over all holds on a sender**: `sum(granted_bytes) + M_sst of every hold still in `transfer`` is charged against `free_bytes - floor`; the admission term above subtracts the other holds' grants, so a second or third hold (another receiver, or the coexisting old attempt) is refused when the node cannot carry both. `wal_hold_bytes` (actual) is checked against the aggregate too: if the **sum of held bytes** exceeds `free - floor` (disk fell, grants over-committed by growth of other data) the **youngest** hold is dropped first (it has the least sunk work), with reason `disk`.

Needed grant (model, one partition carrying the whole load, cold scans; WAL 715 B per write); `granted = K x H`:

| copy | bwlimit KB/s | window | H at 750/s | H at 7500/s | grant at 750/s | grant at 7500/s |
|---|---|---|---|---|---|---|
| 47 GB | 51200 | 0.81 h | 1.6 GB | 15.7 GB | 2.4 GB | 23.6 GB |
| 47 GB | 262144 | 0.41 h | 0.8 GB | 8.0 GB | 1.2 GB | 12.0 GB |
| 300 GB | 51200 | 5.20 h | 10.0 GB | 100 GB | 15 GB | **150 GB** |
| 300 GB | 262144 | 2.64 h | 5.1 GB | 51 GB | 7.7 GB | **76 GB** |

All figures here are **WAL only**. They do not include the obsolete SSTs the sender keeps while the checkpoint is served (compaction inputs held by the checkpoint's hard links, which is the inherent cost of the transfer, bounded by `T_serve`, not by the scans). That volume is measured in §2.1a (`W` = obsolete SST bytes per WAL byte written while the checkpoint is served).

### 2.1a Measured obsolete SSTs on the sender (flare-rebuild-sst-margin)

Method: `test/experiments/rebuild_converge_local.py` on local NVMe, two flared + flarei, 20 GB fill (650 B values), writers alone for 900 s first (`--settle`, so the fill's compaction debt is not charged to the rebuild), `rocksdb-snapshot-bwlimit` 25600 KB/s, WAL cap 10240 MB, sampled every 5 s. Obsolete SST bytes = `*.sst` on disk (a hard-linked file counted once) minus the live SST size from flared stats; no obsolete bytes existed at pin start in any run. `W = obsolete SST bytes at the end of the pinned window / WAL bytes written in that window`. The obsolete bytes only grow while the sender is pinned, so the end value is the peak.

| run | writes | observed rate | pinned window | WAL written | obsolete SST peak | W | live SST start -> end | sender data dir peak | outcome |
|---|---|---|---|---|---|---|---|---|---|
| A | new keys | 1265/s | 1209 s | 647 MB | 1188 MB | 1.84 | 20.7 -> 21.3 GB | 30.3 GB | Active |
| B | new keys | 11263/s | 1459 s | 7815 MB | 21827 MB | 2.79 | 25.0 -> 32.5 GB | 72.0 GB | Active |
| C | overwrite | 1217/s | 1210 s | 648 MB | 2450 MB | 3.78 | 20.7 -> 21.3 GB | 31.6 GB | Active |
| D | overwrite | 10949/s | 1352 s | 7240 MB | 77872 MB | 10.76 | 23.1 -> 23.2 GB | 118.1 GB | failed (WAL purged after unpin, the retention gap this design addresses) |

(The harness pacing ran 1.5x the nominal 750/s and 1.5x the nominal 7500/s; `W` is per WAL byte so it does not depend on that.) Findings:
- `W` ranges 1.8-10.8 and rises with both the write rate and with overwrites: the obsolete bytes are compaction output churn (write amplification) held by the checkpoint, not the size of the data. Run D's obsolete bytes (78 GB) are 3.4x the live data (23 GB), so **the old cap `min(S, ...)` is wrong** and is removed.
- Proposed `W = 12` (worst case seen, 10.8, plus about 10%). A per-class value (new keys 3, overwrite 12) would need a way for the sender to know the class; not proposed.
- The sender's data dir peaks at live + obsolete + WAL: 118 GB for a 23 GB copy in run D.
- Run D failed only after the pinned window (the WAL range was purged), consistent with §1; its pinned-window samples are complete.
- Limits: one 20 GB copy, scaled bwlimit, uniform random overwrite of the whole key space, local disk with hot page cache. A 300 GB copy has more LSM levels and may have higher write amplification; `W` for it is extrapolated, so the 300 GB numbers in §2.2 are a margin until a run at scale. Raw: summary.json and samples.csv per run.

### 2.2 Disk headroom this implies

- **Sender** must have `floor + sum(grants) + M_sst`. With the measured `W` (§2.1a), proposed value 12, no cap at `S`:

| copy | bwlimit | rate | grant (WAL) | `M_sst` (W = 12) | sender free needed (+ floor) |
|---|---|---|---|---|---|
| 47 GB | 51200 | 750 | 2.4 GB | 6 GB | 8 GB |
| 47 GB | 51200 | 7500 | 23.6 GB | 59 GB | 83 GB |
| 47 GB | 262144 | 7500 | 12.0 GB | 12 GB | 24 GB |
| 300 GB | 51200 | 750 | 15 GB | 73 GB | 88 GB |
| 300 GB | 51200 | 7500 | 150 GB | 735 GB | **885 GB** |
| 300 GB | 262144 | 750 | 7.7 GB | 14 GB | 22 GB |
| 300 GB | 262144 | 7500 | 76 GB | 143 GB | 219 GB |

  (`M_sst` = 12 x rate x 715 B x T_serve, T_serve = 2S/bw as in §2.1; this is the worst case seen, a full-keyspace random overwrite. With new keys only, W is 1.8-2.8 and the 300 GB / 51200 / 7500 cell is ~170 GB instead of 735 GB.)
  The `M_sst` column is the measured worst-case `W` times the model's WAL volume; it is extrapolated from a 20 GB copy (see the limits in §2.1a), and the stats publish it (`wal_hold_sst_margin_bytes`) so it can be compared with the sender's real obsolete-SST bytes. The runtime drop rule (`free < floor`) is the backstop for a margin that is too small; the start refusal is what makes it rare.
- **Receiver**: copy `S` + `K` x backlog (staging applies the backlog through its own WAL and memtable: 46.8 GB for a 30.4 GB copy in R3) + reserve = `S + K x H + 2.25 GiB` (same `K`).
- **Operator precheck (receiver side)** today: `free < 1.25 x copy_bytes + 2.25 GiB` leaves `0.25 S + 2.25 GiB` for the backlog.

| copy | bwlimit | rate | receiver need `S + K x H` | precheck passes at | covered? |
|---|---|---|---|---|---|
| 47 GB | 51200 | 750 | 49.4 GB | 61.2 GB | yes |
| 47 GB | 51200 | 7500 | 70.6 GB | 61.2 GB | **no** |
| 47 GB | 262144 | 7500 | 59.0 GB | 61.2 GB | barely |
| 300 GB | 51200 | 750 | 315 GB | 377 GB | yes |
| 300 GB | 51200 | 7500 | 450 GB | 377 GB | **no** |
| 300 GB | 262144 | 7500 | 377 GB | 377 GB | no margin |

The precheck is right for today's 750/s and wrong at 10x. The sender publishes the number the operator needs in the `repl_snapshot` answer (`STAT hold ... predicted_bytes`, which is `H`) and in stats; the precheck becomes `free >= S + K x H_pred + 2.25 GiB` and, on the sender side, `free >= floor + sum(grants) + M_sst` is the **same** admission as §2.1 (not a second formula). Nothing here changes the receiver's own space watch.

### 2.3 When the bound is hit

Two layers, so a stuck or dead receiver cannot fill the sender's disk and a hopeless rebuild does not start.

**One rule for every hold outcome (the same in every section): the rebuild is parked (`rebuild_blocked=hold_budget` or `hold_lost`, `rebuild_parked`) and only the operator's `rebuild_resume` starts it again. There is no automatic retry after a hold outcome**, because the same load and budget would repeat the same refusal or loss for hours. Outcomes that are **not** hold outcomes keep today's behaviour: a failed stream or connection retries on the normal schedule; `another history` / `refused:history` / `dropped:history` (the source's epoch or master moved, §3.2) is the existing path "abort, release, probe the new master, start again" and is not parked, because the cause is gone once the new master is probed.

1. **Refuse at start (admission, §2.1)**: the sender estimates `rate` from the WAL bytes written over the last 10 min and answers `hold_budget` (with `predicted`, `need`, `available`, `M_sst`) if `need(H) > available`. The receiver parks: nothing transferred, live copy kept. The message says what to change: bwlimit (shortens `T_serve`), budget, or load.
2. **Drop at run time (backstop)**: over `granted_bytes`, over `max_age` (default 12 h: 2x the 300 GB / 51200 cold window of 5.2 h), liveness expired, or disk below the floor: the hold is dropped, logged `CRITICAL`, counted by reason, and the sender's purge proceeds. The receiver learns it from the next renew (`dropped:<reason>`) or from `lsn_purged` (now truthful), stops with `hold_lost` and parks. `unknown` (marker lost) and `refused:regress` are treated the same.

| outcome | where | receiver behaviour |
|---|---|---|
| `hold_budget` at acquire | start | park, operator resume |
| `dropped:over_budget`, `max_age`, `liveness`, `disk`; `unknown`; `refused:regress`; `lsn_purged` | run time | `hold_lost`, park, operator resume |
| `refused:history`, `dropped:history`, `another history` | start or run time | existing path: abort, release, re-probe, new attempt (not parked) |
| stream / connection failure | any | normal retry, as today |

The live copy of the receiver and the data of the sender are never touched by a drop: a drop only releases WAL retention. Decision D2.

## 3. Restarts, crash boundaries and mixes

### 3.1 Crash boundaries

Rebuild timeline (names from `_staged_rebuild`): **B1** acquire done, checkpoint not yet created; **B2** checkpoint exists, files streaming (`transfer`); **B3** stream done, receiver opens staging and verifies (`open_staging`); **B4** `adopt_history` scan #2 and key scan #1 (`scan1`/`adopt`); **B5** catch-up #1 slices (`catchup1`); **B6** L1 probe and final verify; **B7** copy switch in progress (`copy_switch`, journalled); **B8** scan #3 and catch-up #2 on the switched copy (`switch`/`catchup2`); **B9** activate and release.

Hold state at each boundary (P-A: floor fixed at `f0`; P-B: floor from the durable cursor, IB; see the per-phase invariants):

| | hold's `floor_seq` | sender crash | receiver crash | operator restart (either pod or both) | why no needed WAL is released |
|---|---|---|---|---|---|
| B1 | `last_seq` at acquire (`<= cp_seq`, taken before the checkpoint) | hold file may exist or not; if not, no checkpoint was served: the receiver sees the stream fail and retries (a stream failure, not a hold outcome). If it exists it reloads (liveness reset) | receiver never got a `STAT hold` or got it and died: hold expires at the liveness TTL (or release on the next abort path) | as the crashed pod | floor is below `cp_seq` before the checkpoint is created, so `cp_seq` and everything after it is covered |
| B2 | acquire floor (`<= cp_seq`), unchanged | stream cut; receiver discards staging and releases (its next attempt: coexistence rule). Reloaded hold covers `cp_seq..` until release/TTL | heartbeats stop: expiry <= TTL; the staging dir is garbage (discarded) | pod restarts: same as the crashed pod; a persistent data dir is required | no cursor progress is claimed, so the floor cannot rise |
| B3 | acquire floor | as B2 | as B2; if the staging is **resumed** (D5) it re-reads its cursor from disk and renews with the same tuple; a discarded staging means the attempt is dead and the old hold is released/expired | as B2 | floor still `<= cp_seq`; the copy has no cursor beyond `cp_seq` |
| B4 | acquire floor (no catch-up yet) | reload; the receiver's renews resume after retry; a lost marker -> `unknown` -> `hold_lost`, the receiver aborts and parks (nothing lost: nothing was switched) | the scans are discarded with the attempt; hold expires or is released by the next attempt's abort path | as B2 | the scans read only the copy; the sender's WAL is not consulted until catch-up, and the floor is still `<= cp_seq` |
| B5 | `applied_seq + 1` where `applied_seq` is the last **durable** cursor the receiver reported (<= its current cursor) | reload keeps that floor; `GetUpdatesSince` continues across the restart (RocksDB replays/archives the WAL); slices retry | receiver restarts with its durable cursor C; the hold's floor is `<= C + 1` by IB, so the retry from C reads from retained WAL; a cursor `< floor` -> `refused:regress`, receiver stops `hold_lost` | as B5 sender/receiver; no value from before the crash is reused | the floor never exceeds the durable cursor, so a crash that loses non-durable progress cannot leave the receiver behind the floor |
| B6 | as B5 | as B5 | as B5 | as B5 | unchanged: the target L1 is not an input to the floor |
| B7 | as B5 (frozen at the last durable cursor; the switch changes no cursor) | reload; receiver resumes its journalled switch (`copy_switch` recovery) | `copy_switch` recovery completes or rolls back; the copy that results keeps its `copy_id`; the renew thread, restarted, uses the cursor of whichever copy is live and the tuple's `copy_id` (equal for the new copy) | as B7 | the floor stays at the old durable cursor throughout; after a rollback the cursor of the surviving copy is used (a lower cursor than the floor would be `refused:regress`: possible only if the receiver rolled back to the **old** copy, whose `copy_id` differs from the tuple, so the renew is `refused:identity`, the floor stays, the receiver rebuilds) |
| B8 | `applied_seq + 1` of the switched copy | as B5 | as B5 (the tuple matches: same `copy_id`) | as B5 | as B5; the scan #3 reads the copy only |
| B9 | released | the release was lost: expiry at the liveness TTL (no further need) | the receiver died after Active but before the release: expiry | as the crashed pod | the receiver is Active and needs no more WAL from the sender (it follows by normal replication); late holds only cost disk until the TTL |

### 3.2 Role and version cases

| event | behaviour |
|---|---|
| master switch of the sender's partition during the hold | **the hold is on a node, not on the role.** The old master keeps the hold (its WAL is its own physical log) until the receiver releases it or it expires. The receiver's catch-up is epoch-bound: after a promotion the history epoch moves and the catch-up is refused (`another history`); any renew carrying the old epoch is `refused:identity`; the receiver aborts, releases, and starts again against the new master (a new hold there; the existing `another history` path, not parked, §2.3). A **delayed** renew or sync of the old attempt that reaches either node after the switch carries the old `epoch`/`master_id` and is refused (`refused:identity` or `dropped:history`); it cannot extend or move any hold, including the new attempt's hold on the same node. The two holds can coexist for at most the liveness TTL. Holds are never copied or moved between nodes. A promotion on the old master's own node also does not move the floor (floor is not role state). |
| new sender, old receiver | the receiver never renews: the hold lasts the stream plus one liveness TTL (10 min), never worse than today. The sender logs `hold_no_renew`. |
| old sender, new receiver | no `STAT hold` in the reply: the receiver continues exactly as today, logs a warning and counts `rebuild_hold_unsupported`; it does not start the renew thread. |
| mixed versions in one rolling upgrade | each pair behaves as one of the two rows above. The keep-all open is local to a node and invisible on the wire. |
| first start of the new version on an existing node | opens keep-all; its existing archive is subject to the tick's TTL / cap at the first tick (same policy as RocksDB's own, a little later). |
| non-persistent data dir | the WAL itself is gone after a restart and the hold is `unknown`: rebuild again (tmpfs-backed nodes are excluded). |

## 4. Observability

Stats on the sender (next to `wal_pin_*` in `op_stats.cc`):

- `wal_hold_active` (count), `wal_hold_bytes` (WAL bytes at or after the lowest floor, i.e. kept only because of holds), `wal_hold_budget_bytes`, `wal_hold_oldest_age_seconds`, `wal_hold_floor_seq`, `wal_hold_predicted_bytes` (last accepted/refused prediction), `wal_hold_sst_margin_bytes` (`M_sst` in use), `wal_hold_granted_bytes` (sum of grants).
- Counters: `wal_hold_taken`, `wal_hold_released`, `wal_hold_dropped_over_budget`, `..._max_age`, `..._liveness`, `..._disk`, `wal_hold_refused_budget`, `wal_hold_refused_identity`, `wal_hold_refused_regress`, `wal_hold_stale_renew`, `wal_hold_stale_release`.

Stats on the receiver: `rebuild_hold_state` (`none|unsupported|held|lost`), `rebuild_hold_last_renew_age_seconds`, and `rebuild_blocked=hold_budget|hold_lost`.

Alerts (names in the style of the existing runbook): `FlareWalHoldNearBudget` (held bytes > 80% of budget), `FlareWalHoldAged` (oldest age > 75% of max age), `FlareWalHoldDropped` (any drop counter increases: the rebuild will be parked), `FlareRebuildParkedHold` (`rebuild_blocked` in hold_*). Runbook text: raise the budget or the bwlimit, or shorten the window (other Issues), then `rebuild_resume` (the only way out of a hold outcome).

## 5. Tests

**Unit (`test/lib`, storage_rocksdb and the hold registry)**
1. floor rule: three archived files, a hold at a sequence in file 2: file 1 may go, files 2 and 3 survive TTL and size pressure; files wholly below F are deleted by policy; a gap never appears for a reader starting at F.
2. WAL-only: with a hold alive and a compaction run, the obsolete SSTs are deleted (compare live files vs directory); the pin-based path of option A would keep them.
3. budget: over `granted_bytes` the hold is dropped, reason counted, the following `get_updates_since(F)` returns `ERR_LSN_PURGED` (not a short success).
4. liveness and max age with an injected clock; an accepted renew moves the floor up and frees bytes; a refused renew does not extend the lease.
5. persistence: write markers, reopen, the hold is reloaded with a fresh liveness window; a corrupt marker fails closed like `WAL_PIN`; two holds + `WAL_PIN` take the minimum; the floor file is persisted before the reply (fault-injected crash between persist and reply leaves a floor not above the one the receiver was told).
6. keep-all open for every copy: a copy without holds purges by TTL and cap through the tick as before; `recycle_log_file_num = 0`.
7. protocol: parser of the `hold` token with `copy_id|-`, `attempt`, `epoch`, `master_id`, `boot_nonce` (a token missing `master_id` is refused, no hold), `repl_hold beat`, old line without it, `repl_hold` renew/release replies, `unknown` after marker loss.
8. identity (P1 applied_seq): renew with another `copy_id`, another `attempt`, another `epoch`, a not-yet-bound `copy_id` moving the floor: each refused, floor unchanged; `bind` twice with different values refused; regress refused; a duplicate renew harmless.
9. `T-A1` cursor durability: the value the receiver reports is the staging copy's durable cursor; after a simulated crash (drop un-synced writes) the reloaded cursor is `>=` every value ever reported (IB). **Shipping gate**: the P-B floor advance does not ship unless this passes.
10. attempt replacement: a second acquire from the same owner with another attempt does not drop the first hold; both counted in the aggregate; a third acquire refused `hold_budget`; release by the old tuple drops only the old hold; a stale release/renew after the old hold's release is `unknown` and affects nothing; a duplicate acquire (same tuple) returns the same hold; a hold expires by TTL and frees its grant; fencing (boot nonce) is a no-op while D5 is undecided (test asserts the old hold survives).
11. admission and aggregate: one `need(H) = K x H` for refusal and grant (a table-driven test over §2.1's rows, asserting the refusal and grant use the same function); `available` subtracts other grants and `M_sst`; the youngest hold is dropped first when the sum of held bytes exceeds `free - floor`.

12. identity on the wire (P1): the owner comes from the connection's peer: a renew/release/sync from another peer address, or one that claims another owner in a field, is refused and changes nothing; an acquire whose `epoch`/`master_id` differs from the sender's current one is `refused:history` (no hold); a promotion injected between acquire and the post-checkpoint re-check drops the hold (`history`), starts no stream and removes the checkpoint.
13. delayed messages: a `repl_hold renew` and a `repl_sync_wal` slice request of attempt N, held back and delivered (a) after an epoch switch, (b) after attempt N+1 acquired a hold on the same sender, (c) after N's hold was released: each refused or `unknown`, neither the floor nor the lease of any hold changes, in both arrival orders; a sync that omits part of the tuple is served as a plain sync and touches no hold.
14. phases: in P-A no message moves the floor (a `beat` and an unbound `renew` leave it at `f0`; the unbound renew is `refused:unbound` and does not extend the lease); the transition renew with `C + 1 < floor` is `refused:regress`; with `C + 1 >= floor` it moves the floor to `min(C + 1, last_seq)`; in P-B a lower value is `refused:regress`; the floor never exceeds `durable_cursor + 1` in a randomised sequence of renews.
15. outcome rule: every hold outcome in the §2.3 table parks the receiver with the stated `rebuild_blocked` value and does not start an attempt without `rebuild_resume`; the `history` outcomes and a stream failure start the next attempt without it.
16. long stream in P-A (expiry and purge): with an injected liveness TTL of 1 min and purge pressure (TTL/size cap far below the WAL written), a snapshot stream of 5 min: (a) with beats every 30 s, (b) with all beats dropped but the stream open, the hold survives, `f0` is unchanged and no WAL at or above `f0` is purged; (c) the stream cut and beats stopped: the hold expires at the TTL, the purge proceeds, and the receiver sees `dropped:liveness` or `lsn_purged`; (d) a beat carrying another `attempt`/`epoch`/`master_id`, or from another peer, is refused and does not extend the lease (the hold then expires as in (c)).

**Per-boundary tests (§3.1; fault injection points in the sender, the receiver and the copy switch)**
- `T-B1` sender killed between acquire and checkpoint: reload; no WAL below `cp_seq` is purged; the receiver retries.
- `T-B2` sender/receiver killed mid-stream: staging discarded; hold released or expired; the next attempt's hold coexists then the old one is gone.
- `T-B3` receiver killed after the stream before adoption; both a resume and a discard variant (D5); the hold ends as per rule (1)/(2).
- `T-B4` sender restarted during scans: renews resume; with marker deleted -> `unknown` -> `hold_lost`, no switch.
- `T-B5` receiver killed mid catch-up with an artificially lagging flush: after restart the cursor C satisfies `floor <= C + 1`; the retry reads from retained WAL (no `lsn_purged`) with purge pressure applied while it was down.
- `T-B6` kill between L1 probe and verify: same as B5.
- `T-B7` kill during `copy_switch` at each journal step: recovery completes or rolls back; if it rolls back to the old copy the renew is `refused:identity` and the floor does not move; the receiver rebuilds, no WAL needed by the surviving copy is released.
- `T-B8` kill during scan #3/catch-up #2: as B5 with the switched copy's tuple.
- `T-B9` kill after Active before release: the hold expires; with a sender kill the file is reloaded and expires.
- `T-OP` operator restart of both pods at each boundary, using the harness with both processes restarted; asserts the final state is Active or parked, never a silent lost range.
- `T-MS` master switch of the source partition at B5: old-epoch renew refused, receiver aborts and releases, new hold at the new master, old hold gone within the TTL.

**Harness (`test/experiments/rebuild_converge_local.py`)** with forced purge pressure: small fill (1-2 GB), `--wal-size-mb 64` (a cap far below the need), `--snapshot-bwlimit` low enough for a long window, writers at a rate that makes the window's WAL several times the cap; plus new sampled columns for the sender's obsolete-SST bytes during the transfer and `wal_hold_*` stats.
- Positive: with the hold it ends Active with the same flags that fail on the base (the R2 shape at small scale), source WAL peak `<= granted_bytes`.
- Negative: budget below the need: refused at start (`hold_budget`), or dropped in the run (`hold_lost`) and parked; no loop.
- Measured at 20 GB (§2.1a, `W` = 12); still to measure at scale. Also:  with the hold during the scans (expected ~0) vs the old pin path (to put a number on §1.1).
- Restarts: kill/restart the source after the stream; the rebuild still ends Active. Kill the receiver: the hold disappears within the TTL (set short in the test).
- Attempt replacement: force an abort and an immediate new attempt; both holds counted; the old one gone by release or TTL.

**E2E (cluster matrix)**: rebuild under write load with a small cap on every node; sender restart, receiver restart, operator restart, master switch on the source partition mid-hold; old-sender/new-receiver and new-sender/old-receiver pairs; verify the alert metrics move.

## 6. Effect at 10x (300 GB, 7500 writes/s)

The hold removes the retention cause for the **WAL**: the range cannot be purged while the hold lives, and the slice memory is already bounded by the base. What remains is what it costs:

| other Issues landed | window `T_serve + 2 T_scan` (cold) | H at 7500/s | grant `K x H` | `M_sst` (W = 12) |
|---|---|---|---|---|
| none, 51200 | 5.20 h | 100 GB | 150 GB | 157 GB |
| none, 262144 | 2.64 h | 51 GB | 76 GB | 31 GB |
| CRC pass out of the limiter, 51200 | T_serve 1.59 h + 2 scans 2.0 h = 3.6 h | 69 GB | 103 GB | 157 GB |
| key scans #1/#2 removed, 51200 | 3.18 h | 61 GB | 92 GB | 157 GB |
| both, 51200 | 1.59 h | 31 GB | 46 GB | 157 GB |
| both, 262144 | 0.31 h | 6 GB | 9 GB | 31 GB |

**What this supports.** The rebuild converges at 300 GB / 7500 per s **if the sender has the capacity**: the WAL grant above, plus the obsolete SSTs kept while the checkpoint is served, plus the floor, and the receiver has `S + K x H` (450 GB at 51200 with no other change; the old precheck 377 GB does not cover it). The WAL figures (150/76 GB) are measured by the model; the SST term is measured at 20 GB only (§2.1a, `W` = 12, extrapolated), so the total sender capacity (885 GB at 51200 and 219 GB at 262144 at the worst-case `W`; about 320 GB and 100 GB with new-key writes) is a margin, not a result. Admission (§2.1) refuses the rebuild at start when that capacity is not there, rather than discovering it mid-way. With the hold the failure at 10x changes from a silent range loss after hours into either a refusal at start or a long rebuild that has what it needs.

The hold is necessary (nothing else bounds the retention) but not sufficient for a **short** rebuild: it does not reduce the two transfers or the three scans (other Issues). Catch-up speed (63k/s against 7500/s) and slice memory are not limits, as in the report. A claim that it converges "at 10x" without qualification needs the harness's measured `W` and the capacity above.

## 7. Decisions for the user

**D1. Every copy opens with the keep-all WAL options and flared does the archive purge.** (Required by §1.2; the hold cannot be done in RocksDB's purge.)
- Options: (a) yes, as designed; (b) only nodes that serve a rebuild (not knowable at open); (c) extend the pin instead (A) and accept SSTs kept for hours.
- Impact: (a) purge granularity becomes the tick (10 s) rather than RocksDB's schedule; behaviour otherwise the same; one code path with the handover pin. No data loss: only archived WAL beyond TTL/cap is deleted, as before. (c) risks disk growth of obsolete SSTs on the master that serves the rebuild, unbounded by the copy size.
- Recommendation: (a). Reversible: restoring RocksDB's purge is a code change, no data format changes.
- If not decided: the implementation cannot start; (c) is the fallback.

**D2. What happens when the bound is hit (the one rule of §2.3).** Options: (a) park the rebuild, for refusal at start and for loss at run time alike (operator resumes with `rebuild_resume` after changing budget/bwlimit); (b) drop and rebuild again automatically; (c) never drop, fail the receiver instead. Recommendation (a) plus refuse-at-start: (b) repeats a multi-hour loss under the same load; (c) can fill the sender's disk, which is the master's. Impact of (a): a missing copy stays missing until the operator acts (alert `FlareRebuildParkedHold`); no data loss. Reversible.

**D3. Budget default and the SST margin.** Options: (a) free-space-based `available` (§2.1) with an optional numeric ceiling `rocksdb-wal-hold-max-mb`, and `M_sst` with the measured `W = 12` (§2.1a); (b) a fixed default (e.g. 100 GiB), which would not cover the 150 GB case nor fit a small disk. Recommendation (a): disks differ. Impact of a too-small `W`: a hold can be admitted and dropped at run time by the disk rule (parked, no data loss); of a too-large `W`: a rebuild is refused that would have worked (operator lowers the load or raises bwlimit). Reversible; `W` was set from the harness run (§2.1a).

**D4 (operator side, outside this repository).** Change the precheck from `1.25 S + 2.25 GiB` to `S + K x H_pred + 2.25 GiB` using the number the sender publishes (the same `K`). Without it the receiver fails midway at 10x load, after hours.

**D5. May a restarted receiver's new attempt fence (replace) the old hold at once?**
- Fact needed: whether `_staged_rebuild` / startup ever resumes an old staging directory (not verified here).
- Options: (a) no fast fencing; the old hold lives until release or the liveness TTL (10 min), and the new acquire needs budget for both; (b) fence by `boot_nonce` once it is verified that a restart never resumes an old staging; (c) fence by `boot_nonce` regardless.
- Impact: (a) costs up to 10 minutes of a second hold's disk after a receiver restart; (b) frees it at once; (c) risks releasing WAL an old attempt still needs if staging **is** resumed (a lost range). 
- Recommendation: (a) now, move to (b) after the check. Reversible (a code constant). If not decided: (a) applies.

## 8. Non-goals / open

- Reducing the transfers and scans (other Issues); the throttle of writes.
- Measured sender obsolete-SST volume at scale: measured at 20 GB (§2.1a: W 1.8-10.8, proposed 12, no cap at `S`); a run at 300 GB is still open and the capacity statements stay a margin.
- That `set_repl_last_lsn`'s cursor is durable in the sense of IB (test `T-A1`, a shipping gate for the floor advance), and whether a restarted receiver resumes its staging (D5), are to be confirmed in code at implementation.
- The wire names (`hold`, `repl_hold`) are proposals.

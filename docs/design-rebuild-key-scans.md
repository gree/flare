# Design: one full key scan in a staged rebuild whose scan succeeds and whose seal record is valid

The bound, stated exactly: **a rebuild scans once when its scan succeeds and the sealed staging copy's
count record is written and valid at the switch. If that record is missing or does not match (its write
failed, or its sequence / copy id differ), the switch scans: 2 scans. After a failed scan, each later
step may scan again. In every case, at most 3 scans in one attempt.** A failed scan never aborts the
attempt and never produces a guessed count (§2a).

Base: `feat/durable-key-count-s2` (the durable key counter, S2). Evidence: the rebuild-at-scale
report (§1 steps 5 and 7, §4 item 4). Read with `docs/design-durable-key-count.md` and
`docs/durable-key-count-s2.md`.

## 1. The scans, where and why

`_count_live_keys` (`storage_rocksdb.cc`) is the only full scan: one iterator over the data family,
one blob read per key (RocksDB 8.3.2 has no key-only iterator). Cost measured on a production copy:
570 s at 47 GB, so about 3600 s at 300 GB. It is reached only through `_dc_seed` (and the
swap-in of a foreign checkpoint, which is not part of the staged rebuild). The staged rebuild
(`handler_reconstruction::_staged_rebuild`) calls `_dc_seed` at three places:

| # | Where | Why it existed | State on this base |
|---|---|---|---|
| 1 | `storage_rocksdb::open()` of the staging copy (`open_staging`, `_dc_seed("open", true)`) | a received checkpoint has no valid clean-shutdown record (record is bound to the sequence and the copy id; staging gets a new identity) and its counter names the source's copy | **kept**: the one scan |
| 2 | `adopt_history` (`_dc_seed("staging adopted a history")`) | defensive reseed after the metadata family was recreated | scanned when the node keeps no durable counter; no scan when it does (S2) |
| 3 | `switch_to_staging` (`_dc_seed("copy switch")`) after the staged directory was reopened as the live copy | the live object had closed the old DB and has no count for the new one | scanned when the node keeps no durable counter; no scan when it does (S2) |

On a node that is armed for the durable counter, S2 already removed #2 and #3: the staging open
(#1) installs the staging copy's own counter (state names the staged copy's uuid), the catch-up
emits the receiver's own deltas into it, and #2/#3 only read and validate it. A node that is not
armed (the counter is off until the operator arms it, one pod at a time after the gate) still ran all
three: 3 x T_scan in the window in which the source's WAL keeps accumulating.

## 2. Which scan can go, and why the count stays exact

**#2 `adopt_history`: removed (a no-op for the count).** The function drops and recreates the
metadata family and writes reserved keys (`__flare_repl_*`). Reserved keys are excluded from the
live count by `is_reserved_key`, and the metadata family is not the data family. The set of live keys
(default family, not reserved) is identical before and after, so the count taken at #1 (or by the
dump, which counts through `set()`) is still the count. The call keeps a rescan only when the count was
never established (`_count_exact == false`, e.g. the #1 scan failed), so a failed scan is retried
rather than carried.

**#3 `switch_to_staging`: removed by carrying the count in the sealed copy.** The staging object
holds an exact in-memory count (seeded exactly at #1, then moved by every applied dump item and WAL
batch with the delta the same code computes for a live follower). `seal()` closes the staging object,
and `close()` now writes the existing clean-shutdown record (`__flare_count_record` =
`count seq+1 copy_id`) for a staging copy too, but only from an exact count (otherwise the record is
deleted, as for any copy). The switch reopens the directory and reads the record **right after
`_open_db`, before any write** (the same rule as `open()`), then seeds with `allow_record = true`.
The record is trusted only while its sequence equals the latest sequence and its copy id equals the
copy's: any write after the seal, a different copy, or a missing record makes `_dc_seed` scan, as
before. This is the same trust the live node already places in its record across a clean restart; no
new mechanism.

**#1 the staging open: kept in this change.** Removing it means trusting a count the receiver did not
produce (the checkpoint's counter is the source's; the design rejects trusting it without an end-to-end
proof, `design-durable-key-count.md` §5.2 REV2 and Q9) or counting while the catch-up applies
(Stage 2 backfill, §6.2 of the same design). Both need the S3 audit to be safe. Result: **one scan**
(down from three) on every node, armed or not, when that scan succeeds and the seal record is valid at
the switch; a missing or stale record and the failure cases are §2a.

## 2a. When a scan fails

`_dc_seed` on a failed scan seeds 0 and marks the count not exact (`_count_exact == false`); the open
proceeds, the dump and catch-up run, and no count is trusted. Each later step then re-establishes it:

| failed scans | what runs next | scans in the attempt | count after the switch |
|---|---|---|---|
| none | adoption and the switch read the in-memory count / the seal record | 1 | exact |
| none, but the seal record is missing or stale (its write failed, sequence / copy id differ) | adoption reads the in-memory count; the switch finds no valid record and scans | 2 | exact |
| #1 (staging open) only | adoption sees `_count_exact == false` and scans; it succeeds, so the seal writes the record and the switch reads it | 2 | exact |
| #1 and the adoption scan | the seal writes no record (count not exact); the switch scans | 3 | exact (the switch scan succeeded) |
| all three | the switch happens with count 0, marked not exact, no record at close | 3 | not exact; the next open scans (before serving) and fixes it |

**Choice: keep the retry; do not abort the attempt on the first failed scan.** A scan failure is a read
error on a copy that has just been received over a long transfer; aborting discards that transfer and
restarts the attempt, during which the sender's WAL keeps accumulating, whereas the retry costs at most
2 extra scans (up to ~2 x T_scan) and only on a failure. Correctness is the same either way: a count is
exact only when a scan or a valid record established it. The alternative (abandon at the first failed
scan) gives the strict bound of 1 scan per attempt at the price of one full rebuild per failure; it can be
added later without changing the normal path. A rebuild is therefore bounded by 3 scans per attempt; it
is 1 when its scan succeeds and the seal record is valid, and 2 when the scan succeeds but the record is
missing or stale (`test_staged_rebuild_without_a_seal_record_scans_at_the_switch`).

### Next step (not implemented): take scan #1 off the window

The remaining scan can be overlapped with the catch-up: take a snapshot at `cp_seq`, scan it in the
background while `catch_up_to` applies batches with deltas recorded against the snapshot boundary, and
install `scan + deltas` when both are done (the design's Stage 2 backfill). The window the sender must
retain WAL for then shrinks to `T_serve + epsilon`. It needs the 6.3 consumer rules and the S3 audit; it
is a separate issue.

## 3. Old sender, checkpoint without a count record

The staging count never comes from the sender. The sender's checkpoint, with or without a counter or
a record, is scanned once at #1 and the receiver's own count is carried from there. An old sender
therefore behaves exactly like a new one. (Carrying the sender's counter would need the sender to
send it and the receiver to trust it; that is the unimplemented option above and would fall back to the
scan for an old sender.)

## 4. Crash and restart at each step

| Crash point | State on disk | Next start |
|---|---|---|
| during the staging open scan, adoption, dump, catch-up | staging directory only; the live copy and its count are untouched | `cleanup_staging` removes the staging copy; the attempt restarts |
| after `seal()`, before the switch intent | sealed staging copy with a record; live copy unchanged | same as above (the staging copy is removed or reused by the next attempt; the record is only read by a switch) |
| inside `switch_dirs` | the switch intent; `copy_fs::recover` rolls back or forward | roll forward: the staged directory is live, the next `open()` reads its record if no write spent a sequence, else scans (once, before serving). Roll back: the old copy, whose own record or counter is used as for any restart |
| after the switch, before any write | the record is valid | no scan |
| after the switch, after writes (partner-binding delete etc.) | the record's sequence no longer matches | the open scans, as after any crash. Never a wrong count: a record is rejected by sequence, copy id, or its absence |

A record can only be wrong if the in-memory count of the staging object was wrong at seal; that is
the same exposure as the live node's own clean shutdown record and the in-memory counter it serves
from. A count taken from a hostile or foreign file is not accepted: the record is bound to the
staged copy's own identity, which is minted at the staging open.

## 5. Checks that still catch an error

* Verification before the switch (`handler_reconstruction.cc`): identity, lineage, history and
  position only. The key count is deliberately **not** a criterion ("counts are not a criterion"), so no
  check against the source's count is lost by this change.
* A staged copy whose count was not established (failed scan, `_count_exact == false`) writes no record
  and the switch scans: a count is never guessed.
* The durable counter's own checks (open fault matrix, S2) are unchanged and run on every armed
  open; a count record never overrides a valid counter.
* The S3 audit (counter vs a scan at a snapshot) remains the independent check for both paths.

## 6. Tests

Scan counts are read from `live_count_scans_for_test()`; failures are injected with
`set_staging_open_scan_fail_for_test` (the staging open's scan) and `set_count_scan_fail_for_test` (the
adoption's scan on the staging object, the switch's scan on the live object).

`test/lib/test_storage_rocksdb.cc`:

* `test_staged_rebuild_without_durable_counter_scans_once_when_the_scan_succeeds`: a node that is not armed; staging scan
  counter is 1 after open, still 1 after `adopt_history`, dump and catch-up; the switch adds 0 scans; the
  count is 60 and equals a full scan after a reopen that cannot use a record.
* `test_staged_rebuild_without_a_seal_record_scans_at_the_switch`: the same flow with the record
  suppressed at the seal: the switch scans exactly once and the count is the same (the fallback path).
* `test_staged_rebuild_scan_failure_at_the_staging_open_only_scans_twice_and_stays_exact`: 2 scans, the
  switch happens, the count is 60 and exact.
* `test_staged_rebuild_scan_failure_at_open_and_adoption_scans_three_times_and_stays_exact`: 3 scans, the
  switch happens, the count is 60 and exact.
* `test_staged_rebuild_scan_failure_at_all_three_scans_switches_with_an_inexact_count`: 3 scans, the switch
  happens, the count is marked not exact, and a reopen scans to the exact 60.
* `test_durable_count_switch_skips_the_scan_for_a_staged_copy_with_its_own_counter` (existing) covers
  the armed node.

## 7. Time saved

Per rebuild, T_scan = 12.1 s/GB cold (production), 1.45 s/GB hot (test Pod):

| copy | scans before (not armed) | scans now | saved, cold | saved, hot |
|---|---|---|---|---|
| 47 GB | 3 x 570 s = 1710 s | 570 s | **1140 s** (19 min) | 136 s |
| 300 GB | 3 x 3638 s = 10914 s | 3638 s | **7276 s** (2.0 h) | 868 s |

The scans sit between the end of the transfer and the first catch-up, so the sender's retained
WAL window shrinks by the same amount: `window = T_serve + 1 x T_scan + epsilon` instead of
`T_serve + 2 x T_scan + epsilon` (the model's §1 counted #1 and #2 in the window, #3 after catch-up #1).
For an armed node the saving relative to the base is zero (S2 already did it); relative to the report
it is the same 2 x T_scan.

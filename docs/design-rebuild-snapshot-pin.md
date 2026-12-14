# Design: do not keep obsolete SSTs while a rebuild's snapshot is sent

Status: design, nothing implemented. Base: `design/rebuild-wal-retention` 8c0867b7 (`docs/design-rebuild-wal-retention.md`, rev 4 with the measured `W`).
Evidence: `rebuild-sst-margin-2026-12-14.md` (runs A-D, 20 GB copy), `op_repl_snapshot::_run_server`, `storage_rocksdb::create_snapshot_checkpoint`, RocksDB 8.3.2 headers (`utilities/checkpoint.h`, `db.h`).
Numbers marked "measured" are from that report; "bound" is derived here; "to measure" is what §4 proves.

## 0. Problem in one paragraph

While the sender streams the checkpoint it holds `disable_file_deletions()` (`op_repl_snapshot.cc`, taken before `create_snapshot_checkpoint`, released on every exit). RocksDB then deletes **no** obsolete file, so every SST that compaction makes obsolete during the stream stays, including SSTs that were themselves created after the checkpoint and compacted again. Measured per WAL byte written while pinned: 1.84 / 2.79 / 3.78 / 10.76 (A-D). Run D (7500/s overwrite) kept 78 GB obsolete on a 23 GB copy; the sender's data dir peaked at 118 GB. At 300 GB, 51200 KB/s and 7500/s of overwrites the hold design's `M_sst = 12 x rate x 715 B x T_serve` is 735 GB (885 GB total sender free): the pin does not fit.
The pin was added for the **WAL** (its comment: the receiver's catch-up needs `(cp_seq, now]` on this node). The SSTs were never what it was for.

## 1. What the stream really needs

### 1.1 What `_run_server` reads

After `create_snapshot_checkpoint` the serve reads **only** `cp_path` (`snapshot.serve.<attempt>`, a sibling of the DB dir, flat):
- the file list is `opendir(cp_path)` + `stat` of each regular file;
- per file, one `fopen(cp_path/name)` for the CRC pass and one for the send pass; sizes come from the same `stat`;
- nothing is opened in the live DB directory: no SST, no MANIFEST, no OPTIONS, no WAL file. The comment in the code says it already: "the (hardlinked, immutable) checkpoint".

So for the **stream itself** the live directory is not an input. The one thing read from the sender's live DB after the checkpoint exists is the **WAL**, later and by another request (`repl_sync_wal` slices from `cp_seq`, §1.3).

### 1.2 What the checkpoint pins

`Checkpoint::CreateCheckpoint(dir, log_size_for_flush = 0, &seq)` (header, 8.3.2):
1. SST (and blob) files are **hard linked** into `dir` when `dir` is on the DB's filesystem (it is: `data_dir/snapshot.serve.*`), copied otherwise;
2. MANIFEST, CURRENT and OPTIONS are **copied** (never linked: small, private to the checkpoint);
3. `log_size_for_flush = 0` means a flush is always triggered, so the checkpoint is complete without WAL files; the code passes 0. (Test U4 asserts no `*.log` in the checkpoint, so a future change of that argument is caught.)
4. `seq` is a sequence number guaranteed to be in the checkpoint; the code uses it as `cp_seq`, the start of the receiver's catch-up.

A hard link keeps an inode alive after RocksDB unlinks its own name. Therefore **once `CreateCheckpoint` returns, every SST the stream will send is already protected by the checkpoint's own links, whatever `DisableFileDeletions` says.** RocksDB's file deletion (`PurgeObsoleteFiles`) unlinks the live-directory name; the link in `snapshot.serve.*` remains, and the bytes stay until `remove_snapshot_checkpoint` removes the tree. Compaction runs as usual; it only cannot reclaim the **checkpoint's own files that it replaced**.
`CreateCheckpoint` takes its own `DisableFileDeletions`/`EnableFileDeletions(false)` pair around the link creation (non-forced, so it nests with any caller pin and is a no-op here once the outer pin is gone); that is what makes "the set of files in the version at `cp_seq`" and "the set of links" the same set. This is to be confirmed in the 8.3.2 source at implementation; test U1 proves it behaviourally (compaction storm concurrent with `CreateCheckpoint`: every linked file opens and checksums).

### 1.3 What the outer pin is still needed for (and for nothing else)

| need | covered by the checkpoint's links? | covered by `disable_file_deletions`? |
|---|---|---|
| the SSTs/MANIFEST/OPTIONS sent in the stream | **yes** (§1.2) | redundant |
| WAL `(cp_seq, now]` for catch-up #1 after the stream | no | yes, by keeping all archived WAL while pinned |
| WAL for the scans and catch-up #2 after the unpin | no | no: unprotected today (the base problem of the hold design) |

So the pin is doing the WAL's job with the largest possible hammer. The WAL job is exactly what the approved hold design replaces (hold `floor = f0 <= cp_seq` taken before the checkpoint; flared, not RocksDB, does the archive purge; no `DisableFileDeletions`). **That design already removes this pin** (its §1.2: "the serve-time pin in `_run_server` is replaced by the hold ... `enable_file_deletions` on exit goes away for this path"). What it got wrong is the cost it then charged: it says the SSTs compacted away during the stream "are still kept by the checkpoint's hard links ... bounded by the transfer time". The `W` measurements were taken **with the pin in place**; they measure the pin, not the checkpoint links, and the bound is not "transfer time" but the checkpoint's size (§3).

Other readers of the live directory during a serve: none on the stream path. The receiver's staging, `adopt_history` and key scans read the **receiver's own** copy. `repl_sync_wal` reads the sender's WAL through `GetUpdatesSince` (archive dir), governed by the hold.

## 2. Options

Let `S` = copy size (live SST bytes), `S_cp` = bytes of the checkpoint's SST files (= live SST bytes at `cp_seq`, `S_cp ~ S`), `R` = bytes of checkpoint files that compaction replaced while the serve ran (the sender's extra disk), `W_wal` = WAL written by the sender while it serves/holds.

### Option A: today (pin the whole serve)
- Disk: `R_pin = every compaction input while the serve runs`, including SSTs created after `cp_seq`. Measured 1.84-10.76 x WAL bytes, 3.4 x S in run D. **No bound in S**: it grows with write rate x write amplification x `T_serve`.
- Correctness: trivially safe for the stream and for the WAL during the serve only; WAL after the unpin is unprotected.
- Restart: the pin is an in-memory count; a restart clears it (the stream is cut anyway).
- Hold design: redundant once the hold exists.
- Rejected: the cost is the whole problem.

### Option B: stream only from the checkpoint, drop `disable_file_deletions` from the serve; WAL by the hold (recommended)
- Disk bound on the sender: obsolete SST bytes = the checkpoint's files that compaction replaced: **`R <= S_cp <= S + (flush at cp)`**, and also `R <= total compaction input bytes during the serve` (the quantity measured as `W x W_wal`); take the smaller. SSTs created after `cp_seq` and compacted again are deleted at once (nothing links them). The sender's data dir peak is `live + R + WAL_kept <= 2 S + WAL_kept` (+ growth), against run D's measured `live + 3.4 S + WAL`.
- Correctness (no file the receiver needs disappears mid-stream): the stream reads files by their checkpoint names; those names are links in `snapshot.serve.<attempt>`, which only `remove_snapshot_checkpoint` removes (after the last byte, on every exit). RocksDB never touches that directory (`remove_snapshot_checkpoint` refuses any path not under `snapshot.serve.`; the open-time `remove_prefixed(data_dir, "snapshot.serve.")` is the only other remover). Hard-link semantics, not a lock, so there is no window and no pin to forget. The WAL range the receiver needs next is the hold's job (floor `f0 <= cp_seq`, taken before the checkpoint).
- Sender restart: nothing new is persisted by this option. A restart kills the stream (the receiver retries as a stream failure), and the existing open-time cleanup removes `snapshot.serve.*`, which releases the held SSTs; no pin or counter has to survive or be repaired. The hold's file (`WAL_HOLD/`) survives per its own design.
- Hold design: this **is** the hold design's replacement of the pin; the difference is that the budget uses `R`'s bound (§3) instead of `W x rate x T_serve`.
- Without the hold B is unsafe for the WAL: it removes the only thing that keeps `(cp_seq, now]` during a long stream when `rocksdb-wal-ttl-seconds` / `rocksdb-wal-size-limit-mb` are small (the failure the pin's comment describes). B must therefore ship with, not before, the hold's floor rule and keep-all open.

### Option B+: B, and unlink each checkpoint file right after it is sent
- After the `FILE` body for `name` has been written (the CRC pass and the send pass are both over), `unlink(cp_path/name)`. If compaction has already replaced that SST in the live DB, its bytes are freed now, not at the end of the serve; if not, nothing changes (the live name still holds the inode). `R` then shrinks over time: it is the replaced files **not yet sent**, so the peak is `<= S_cp` as in B but the average and the tail are lower, and the order of the file list can lean on it (small files first, which are the most recently written and the most likely replaced).
- Correctness: a file is read exactly twice, in the loop iteration that sends it, and never again in this serve. A failed or restarted stream is redone from a **new** checkpoint (one serve per source, fresh `snapshot.serve.<id>`), so no later consumer needs the unlinked name. Touches only the serve loop.
- Risk: `remove_snapshot_checkpoint` and the enumeration must tolerate missing names (they already `stat`/`remove_tree`). One extra syscall per file.
- Optional; gain is a lower tail, not a lower bound. Decision P3.

### Option C: drop the pin without the hold (no replacement for the WAL)
- Disk: as B. Correctness: not safe, see B. Rejected as a standalone change; B is "C plus the hold".

### Option D: stop compaction while the stream runs (`disable_auto_compactions` or `DisableManualCompaction` + options)
- Disk: no new obsolete files at all; but L0 grows for hours at 7500/s, hits `level0_slowdown/stop_writes_trigger` and stalls or slows the master's writes; reads slow with L0. It trades the sender's disk for the master's availability. Rejected.

### Option E: stream live SSTs with per-file pins (no checkpoint)
- Needs `GetLiveFilesStorageInfo` under a pin, i.e. today's behaviour; or a per-file refcount RocksDB does not offer. Hard links already are that refcount. Rejected.

### Option F: shorten `T_serve` (bwlimit, CRC pass out of the limiter)
- Orthogonal, it lowers `R`'s second bound linearly. Not an alternative; kept as the lever in §3.

### Summary

| | extra sender disk from SSTs | WAL during stream | WAL after stream | persistent state | change |
|---|---|---|---|---|---|
| A (today) | `W x W_wal`, 1.8-10.8 x, no bound in S | yes (all files) | **no** | none | none |
| **B** | `min(S_cp, W-term)`, checkpoint's own replaced files | hold | hold | none new | small: remove the pin in `_run_server` (with the hold) |
| B+ | as B, tail lower | hold | hold | none | B + one `unlink` per sent file |
| C | as B | **no** | no | none | rejected |
| D | 0, but master stalls | n/a | n/a | n/a | rejected |

## 3. Budget at 300 GB / 7500 writes/s with B

Inputs as the hold design: `S = 300 GB`, 715 B per write, `T_serve = 2S/bw` (the model's 3.18 h at 51200 KB/s), `W = 12` (measured worst, 10.8 + 10%), `K = 1.5`.
`M_sst` is replaced by **`M_sst' = min(S_cp, W x rate x 715 B x T_serve)`**. The second term is still an upper bound for B: B's compaction trajectory is the pinned one, and B retains a subset of what the pin retained (the checkpoint's files among all compaction inputs). The first term is new and is the reason the old cap `min(S, ...)` "was wrong" only for the pin; for checkpoint links it is exact.
Nothing else changes: the WAL grant `K x H`, the floor and the receiver's `S + K x H + 2.25 GiB`.

| copy | bwlimit | rate | WAL grant | `M_sst` today (pin, W = 12, no cap) | `M_sst'` (B) | sender free needed today | sender free needed with B |
|---|---|---|---|---|---|---|---|
| 47 GB | 51200 | 750 | 2.4 GB | 6 GB | 6 GB | 8 GB | 8 GB |
| 47 GB | 51200 | 7500 | 23.6 GB | 59 GB | **47 GB** (S) | 83 GB | 71 GB |
| 47 GB | 262144 | 7500 | 12.0 GB | 12 GB | 12 GB | 24 GB | 24 GB |
| 300 GB | 51200 | 750 | 15 GB | 73 GB | 73 GB | 88 GB | 88 GB |
| 300 GB | 51200 | 7500 | 150 GB | 735 GB | **300 GB** (S) | **885 GB** | **450 GB** |
| 300 GB | 262144 | 750 | 7.7 GB | 14 GB | 14 GB | 22 GB | 22 GB |
| 300 GB | 262144 | 7500 | 76 GB | 143 GB | 143 GB | 219 GB | 219 GB |

(plus the floor in every row; "sender free" is the same term the hold design's admission uses.)

What this says, without stretching it:
- The cap `S` is a **proof**, the `W` term is a **measured proxy from a 20 GB copy**. Where `S` is the smaller term (the 10x row at 51200) B halves the requirement: 885 -> 450 GB free, i.e. a sender node of about `S + 450 = 750 GB` instead of about 1.2 TB. Where the `W` term is smaller (low rates, or 262144 KB/s) B's bound equals today's, because the bound cannot assume that intermediate files dominate.
- The **expected** `R` is lower than either bound: run D's 78 GB includes every intermediate compaction output; B drops those at once, and keeps only the first-generation files. That is a hypothesis; §4 measures it (R vs the bound), and until it is measured the table uses the bound. A tighter `W_cp` (obsolete bytes in the checkpoint per WAL byte) can replace 12 only from that measurement, not from this document.
- Does a rebuild at 300 GB / 7500/s / 51200 then fit? **On the sender, yes if the node has `S + 450 GB` (WAL grant 150 + `S_cp` 300) of disk; the SST term is no longer a multiple of the copy.** It does not make the rebuild short or cheap: the receiver still needs `S + K x H = 450 GB` plus the transfer/scan time of the hold design's §6. At 262144 KB/s the SST term was already below `S`; there the improvement is the lower expected `R`, not the bound.
- The data dir peak on the sender in run D's shape is bounded by `live + R + WAL <= 23 + 23 + 17 = 63 GB` instead of the measured 118 GB (`WAL` there is the unchanged over-cap WAL of the base; with the hold it is `<= granted_bytes`).

Admission and the runtime rule are unchanged in form: `available = free - floor - M_sst' - sum(other grants)`; the `free < floor` drop is the backstop; `wal_hold_sst_margin_bytes` publishes `M_sst'` and a new `rebuild_serve_replaced_bytes` (bytes of the serve's checkpoint files no longer linked in the live DB, i.e. `R` now) lets the operator compare the bound with reality.

## 4. Tests

**Unit (`test/lib`, `test_storage_rocksdb.cc`)** with a small DB, tiny `target_file_size_base` / level sizes so compaction runs in milliseconds:
- **U1 checkpoint is self-sufficient.** No outer pin. Run `create_snapshot_checkpoint` while a thread overwrites keys and another loops `CompactRange`; for 200 iterations: every file in the checkpoint opens and its CRC equals the CRC read again after the compaction storm; opening the checkpoint directory as a DB returns exactly the data visible at `cp_seq` (compare with a snapshot taken at the same sequence). Run again with the serve loop's read pattern (stat, CRC pass, send pass) interleaved with forced compactions of every level.
  **U1 result (Revision 2, run against the premise itself): PASS.** Test `test_u1_checkpoint_survives_obsolete_original_ssts` (`test/lib/test_storage_rocksdb.cc`, built and run by the existing `nix build .#flare-rocksdb` target; `nix/default.nix` greps it from the cutter log and fails the build if it did not run). RocksDB 8.3.2 (nixpkgs pin; the test asserts `ROCKSDB_MAJOR.MINOR.PATCH` = 8.3.2). Plain RocksDB DB, file deletions enabled (never disabled), 6 flushes -> `CreateCheckpoint`:
  - right after the checkpoint: 12 SSTs, 65604 bytes, link count 2 on every file, same inode as the live name (hard links, not copies);
  - then the data was overwritten twice with a flush and `CompactRange` each: all 12 original SSTs are gone from the live directory (asserted, the deletion happened);
  - every checkpoint SST still exists with the same inode and size, link count 1;
  - the checkpoint opens read-only with `paranoid_checks`, `VerifyChecksum()` is OK, an iterator with `verify_checksums` returns 2400 keys and every value equals what was written before the checkpoint, and point `Get`s of all 2400 keys agree; the live DB returns the new values (the compaction did replace the data). 0.83 s.
  Scope: this proves the premise (links keep the files, the checkpoint is complete after the originals are deleted). The concurrent form is U1b (next paragraph). On a filesystem where `link()` fails RocksDB's checkpoint copies the file instead: still correct, but the bytes are then a real second copy at checkpoint time (disk cost `S_cp` immediately, not only for replaced files); the test would fail its link-count assertion there on purpose, so a copy fallback cannot go unnoticed.
  **U1b result (concurrent form): PASS.** Test `test_u1b_checkpoint_during_compaction_storm` (same file, same build target, also grepped from the cutter log by `nix/default.nix`). RocksDB 8.3.2, file deletions enabled (never disabled), `target_file_size_base` 32 KiB, `max_bytes_for_level_base` 128 KiB, 64 KiB memtable, 1000 keys of about 200 bytes. One thread overwrites keys (single writer, so each write's sequence is `GetLatestSequenceNumber()` right after the `Put` and is recorded as history), another loops `Flush` + full-range `CompactRange` (`kForce` on the bottom level). 200 iterations, each: `CreateCheckpoint` during the storm; record every checkpoint SST's inode, size and CRC32; wait for two more full compactions; stat + CRC pass; `CompactFiles` of every non-empty level (serve read pattern interleaved with forced compactions of every level; races with the compactor thread are allowed to fail); wait for the originals to be unlinked from the live directory; stat + CRC pass again; open the checkpoint read-only with `paranoid_checks`, `VerifyChecksum()`, and compare all keys and values (iterator and point `Get`) with the state replayed from the writer history up to the checkpoint's sequence (`GetLatestSequenceNumber()` of the opened checkpoint); a last stat + CRC pass; remove the checkpoint directory. Result in `nix build .#flare-rocksdb`: 200 iterations, 583 checkpoint SSTs, all 583 originals observed gone from the live directory (printed by the test; the test's gate asserts only that at least one original is gone, so "all" is an observation of these runs, also 565 of 565 in CI nix-linux 49185693011, not an assertion), every file kept inode, size and CRC, every checkpoint equal to the live state at its sequence, 799 compactions (0 failed), 103098 writes (0 failed), `CompactFiles` succeeded 270 of 337 attempts, 10 s for the test. The suite: 5947 tests, 4578006 assertions, 0 failures, 0 errors, 3 omissions. N stayed at the design's 200 because the run is far below the 60 s limit. Scope: one DB, one filesystem, plain SSTs (no blob files, no WAL in the checkpoint was asserted here; that is U4).
- **U2 non-checkpoint files are reclaimed during the serve.** With a checkpoint held and writes + compactions continuing, assert no SST on disk is outside `{live files} U {checkpoint files}`: files created after `cp_seq` and compacted away are gone. (Under the pin this assertion fails; keep a case that takes the pin to show the difference.)
- **U3 bound.** `bytes(on disk SST not live) <= bytes(checkpoint SST)` at every sample, by set arithmetic over inode numbers (`st_ino`), including after a full-range compaction that replaces the whole checkpoint (the `R = S_cp` extreme, which must free completely at `remove_snapshot_checkpoint`).
- **U4 no WAL in the checkpoint.** The directory contains only `*.sst` (and blob if enabled), MANIFEST, CURRENT, OPTIONS; no `*.log`.
- **U5 (if P3 = yes) unlink after send.** Sent file's name is gone; bytes of a replaced file are freed at that moment (`df`-style delta or `st_nlink`); the receiver gets all bytes and CRCs; a stream aborted after file i leaves nothing (tree removed); a serve cannot observe a missing name it still needs.
- **U6 restart.** Kill the sender mid-serve (fault point after the first file): reopen removes `snapshot.serve.*`; SST bytes on disk == live SST bytes; no file-deletion pin is held (a following compaction deletes obsolete files), no unbalanced `EnableFileDeletions` counter.
- **U7 `_run_server` no longer touches `disable_file_deletions`**: a counting hook on `storage_rocksdb::disable_file_deletions` is 0 across a serve; enable/disable calls from the handover `WAL_PIN` stay balanced (the pin and the serve do not interact).
- **U8 with the hold** (the hold design's tests 1, 2 and 16 plus): hold + checkpoint-only serve under purge pressure: WAL at or above `f0` kept, the receiver catches up after the stream; and the same run without the hold under the same pressure **fails** with `lsn_purged` (the pin's reason for existing; proves B cannot ship alone).

**Harness `test/experiments/rebuild_converge_local.py` with `--settle`** (the sampling columns and `--settle`, overwrite mode and obsolete-SST sampling are the harness commits `4ae407aa..a25f5331` from the margin runs; cherry-pick those into this branch first). Same shape as the report: 20 GB fill, 900 s settle, bwlimit 25600 KB/s, WAL cap 10240 MB, sample 5 s, runs A (750/s new), B (7500/s new), C (750/s overwrite), D (7500/s overwrite). New sample columns: `obsolete_sst_bytes` (as in the report: `*.sst` by inode minus the live SST size) and `serve_replaced_bytes` = bytes of `snapshot.serve.*` files whose inode is not live (`R`); `obsolete_sst_bytes - serve_replaced_bytes` must be ~0.
- **Before** (control): the base with the pin, the report's numbers: obsolete peak 1188 / 21827 / 2450 / 77872 MB, sender data dir peak 30.3 / 72.0 / 31.6 / 118.1 GB. Re-run D with the pin once on the same host as the "after" so the host is the same.
- **After** (B, with the hold's floor rule so the WAL does not purge; if the hold is not yet implemented, run B with a large `rocksdb-wal-size-limit-mb`/ttl so the WAL is retained by the cap and the test isolates the SST effect, and say so):
  - acceptance: for A-D, `serve_replaced_bytes` at the end of the serve `<= S_cp` (live SST at `cp_seq`, from the stats sample) and `obsolete_sst_bytes - serve_replaced_bytes <= 1 GB` throughout; run D's sender data dir peak `<= live + S_cp + WAL peak + 5%`;
  - report `R / S_cp` and `R / W_wal` per run next to the old `W`: the measured `W_cp` that may later replace 12; flag runs where `R` hits `S_cp`;
  - the rebuild ends Active exactly as before (no regression in time: the stream, CRC and receiver are unchanged); B+ run: also the `R` timeline, to show the tail shrinking.
- **Negative**: a run with the pin put back (`DisableFileDeletions` via a test hook) reproduces the old obsolete bytes, so the harness shows the change and not noise.
- **Restart**: kill the sender mid-stream in run C's shape: data dir returns to live + WAL after reopen; the retry from a new checkpoint completes.
- **At scale** (open, as in the hold design): the 300 GB run replaces the extrapolation; until then §3 uses the bound.

## 5. Decisions for the user

**P1. Drop the serve-time `disable_file_deletions` and rely on the checkpoint plus the WAL hold (option B); ship it with the hold, not before.**
- Impact: the sender's obsolete SSTs are bounded by the copy size instead of by write volume x time; at 300 GB / 7500/s / 51200 KB/s the sender needs 450 GB instead of 885 GB of free disk. No behaviour of the stream changes (same files, same CRCs). It touches the same lines as the hold's replacement of the pin, so it is one change, not a second one.
- Alternatives: (a) as recommended; (b) keep the pin until the hold ships (today's cost: obsolete SSTs 1.8-10.8 x WAL, no bound; no WAL regression); (c) drop the pin now without the hold: a long stream on a small WAL cap can strand the catch-up range again (rejected).
- Recommendation: (a), with (b) as the state until the hold increment lands. Reversible (code only; no data format).
- If not decided: (b) stays, and the hold design's `M_sst` keeps the 12 x term, i.e. 885 GB at the 10x corner.

**P2. Budget term `M_sst' = min(S_cp, 12 x rate x 715 B x T_serve)` until a measured `W_cp` exists.**
- Alternatives: (a) as written (provable, may over-refuse at the 10x corner by the amount `R` falls below `S`); (b) wait for the run at §4 and fix `W_cp` first (admission would be correct but nothing ships meanwhile); (c) use `S_cp` only (the `W` term is a measurement of the pin and adds nothing as a bound beyond `S` ... but is smaller at low rates and sizes, so (c) over-refuses there).
- Impact of a too-large term: a rebuild is refused that would have worked (operator lowers load or raises bwlimit). Of a too-small term: impossible while `R <= S_cp` holds (the term is an upper bound); the runtime `free < floor` drop remains the backstop.
- Recommendation: (a); replace the `W` term by the measured `W_cp` after §4. Reversible (a constant).

**P3. Unlink each checkpoint file after it is sent (B+).**
- Alternatives: (a) no, keep the checkpoint intact until the end (simpler; same bound); (b) yes (lower tail of `R`; one more thing in the serve loop to get right).
- Impact: none on the receiver or the protocol; frees replaced files earlier. Does not change `M_sst'`.
- Recommendation: (a) first, measure `R` over time in §4, take (b) only if the tail matters. Reversible.

**P4. The same pin in the other places.** `op_repl_snapshot_push.cc` (push serves a checkpoint under `disable_file_deletions`), the external follower's tail drain (`external_follower_dial.cc` `pin_acquire`) and the handover `WAL_PIN` (`_wal_pin_after_open`, `wal_pin_set`) all call `DisableFileDeletions` for WAL reasons and so also keep every obsolete SST while held.
- Impact: push has the same stream-from-checkpoint shape, so the same drop applies, but its WAL need `(cp_seq, swap]` is not in the hold design (no hold registry entry for push yet). The handover pin and the tail drain protect the live WAL tail, not a checkpoint: their SST cost is not covered by this document.
- Recommendation: do the receiver-rebuild path (this document) first; open one follow-up each for push (same B, add a hold or the floor rule) and for the handover pin / tail drain (the hold design's keep-all open already makes a WAL-only variant possible). Not decided here.
- If not decided: those paths keep today's cost, which is a single transfer or a short tail and has not been measured as a problem.

## 6. Non-goals / open

- Reducing the two transfers, the scans or the write rate (other Issues); the WAL hold itself (the approved design).
- `R` at 300 GB; `W_cp` as a measured constant; whether RocksDB 8.3.2 `CreateCheckpoint` nests its own deletion pin exactly as described in §1.2 (U1 proves the behaviour, the source confirms the reason).
- Cross-filesystem checkpoints (hard links impossible, files copied): the serve dir is a sibling of the DB dir and is on the same filesystem in every supported layout; if it were not, the checkpoint would copy `S` once (extra `S` of disk, no retention growth). A startup check that the link count of a freshly made checkpoint file is 2 is a cheap guard; not specified here.

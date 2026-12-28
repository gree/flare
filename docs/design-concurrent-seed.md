# Design: receive the snapshot and the WAL at the same time (external standby and in-cluster rebuild)

Status: design; PR 1-4 implemented (master side, receiver library, standby, in-cluster rebuild). Base: `origin/feature/lossless-switch` 60d5e91b.
Issue: flare-rebuild-wal-retention (moved into rc82). Read with `docs/WAL_STANDBY_FOLLOW.md` (§4.1, §7.2),
`docs/design-continuous-wal-replication.md`, `docs/design-rebuild-key-scans.md`, and the branch
`design/rebuild-wal-retention` (`docs/design-rebuild-wal-retention.md` rev 4, `docs/design-rebuild-snapshot-pin.md`).

Numbers marked "derived" are computed here from the figures quoted in the issue (50 GB, 51 min at 24000 KB/s, ~10 min of
count scans) and the 715 bytes per write of the older design; none is measured by this job. Code is cited as `file:line`
on the base above.

## 0. The problem, and the idea in one paragraph

A seed today is serial: the master serves a snapshot (receiver silent on the control path), then the receiver reads the WAL
from the checkpoint sequence `cp_seq`. The only thing that keeps `(cp_seq, now]` alive on the master is
`DisableFileDeletions()` for the whole serve (`op_repl_snapshot.cc:222`, enabled again at `:265`, `:287`, `:399` and on every
exit). When the serve ends, RocksDB's own policy resumes (`WAL_ttl_seconds` default 86400 `storage_rocksdb.h:686`,
`WAL_size_limit_MB` default 10240 `:687`, applied at `storage_rocksdb.cc:316-317`), and the WAL the receiver still has to
read (during the open and key scan of the staging copy, catch-up #1, the switch and catch-up #2: `handler_reconstruction.cc:1442-1452`,
`:1534`; for the standby: after `commit_staged_snapshot`, `wal_standby.cc:1429`) is protected only by that policy. A transfer
whose WAL volume nears the size limit, or whose duration nears the TTL, loses the head of that WAL: `lsn_purged`
(`op_repl_sync_wal.cc:340-355`) after the seed is committed, i.e. HOLD for a standby, an abandoned rebuild in cluster.
The pin itself costs the master: no file is deleted for the whole serve (obsolete SSTs, WAL), on a RAM-backed data
directory that is RAM; and `_snapshot_serving` (`storage_rocksdb.cc:3857-3863`) lets one serve run per source, so an external seed blocks every
in-cluster rebuild from that master for its whole duration.

**Idea.** The receiver learns `cp_seq` from the first line of the snapshot stream (`SNAPSHOT <cp_seq> <master_id> <n>`,
`op_repl_snapshot.cc:283`, parsed at `:472-496`). From that moment the WAL after `cp_seq` already exists on the master and
is being appended to. The receiver opens a **second stream** that reads the WAL from `cp_seq` *while the files are still
arriving* and writes it to a durable **spool** next to the staging copy. When the files are in and verified, the spool is
replayed onto the copy through the normal apply path, the reader keeps running until the replay has caught up with it, and
the ordinary catch-up/follower takes over a few seconds behind the master. The master is asked for WAL only a few seconds
behind its head, all the time, so it needs to pin nothing for longer than the attach (§4). The bytes do not vanish: they
move to the receiver (§2.4).

What it replaces of `design/rebuild-wal-retention` is in §10.

## 1. Protocol

### 1.1 What exists and is reused

- The snapshot stream: `repl_snapshot <bwlimit> [capture]` → `SNAPSHOT <cp_seq> <master_id> <nfiles>` → per file
  `FILE <name> <size> <crc32>` + bytes → `END` (`op_repl_snapshot.cc:131-433`, client `:445-640`). Per-file CRC-32 is
  checked on the receiver at `:573-609`. The sender throttles itself (`bwlimitter`, `:303-312`).
- The WAL slice: `repl_sync_wal <lsn> <master_id> <expected_epoch|-> <max_batches> <max_bytes>` → `EPOCH <epoch> <latest>
  <incarnation> <master_id>`, `LSN <seq>` + `BATCH <len> <crc>` + bytes, `MORE`/`END` (`op_repl_sync_wal.cc:121-171`,
  EPOCH line `:285`, batch CRC `:419`). `lsn` is the reader's *applied* position: batches whose last sequence is `<= lsn` are skipped on the
  server (`storage_rocksdb.cc:7610-7614`), a reader already at the latest sequence is answered without opening a WAL
  iterator (`op_repl_sync_wal.cc:296-306`, the idle-poll cost note), and a position that is gone is `lsn_purged`
  (`:340-355`; a hole in the middle also, `storage_rocksdb.cc:7655-7667`). The slice is bounded in batches and bytes, so a far
  reader cannot make the master materialise its backlog.
- The client side of that slice with strict identity (`_follow_strict`, `_expect_source_incarnation`,
  `_expect_source_master_id`, `op_repl_sync_wal.cc:800-827`) and the CRC check before anything is applied (`:963-973`).
- Receivers: in-cluster `handler_reconstruction::_staged_rebuild` (`handler_reconstruction.cc:1228`; snapshot at `:1364-1395`),
  external standby, pull (`wal_standby.cc:1103`, `run_client` `:1172`) and reverse dial (`wal_standby.cc:1247`, snapshot `:1382`,
  commit `:1414-1429`).

### 1.2 New wire (all additive; unknown trailing tokens are ignored by an old parser)

```
receiver -> master   repl_snapshot <bwlimit> seed <token>            (token: unguessable id of this attempt, 16 hex bytes)
master   -> receiver SNAPSHOT <cp_seq> <master_id> <nfiles> seed <token> <total_bytes>
receiver -> master   repl_sync_wal <cp_seq> <master_id> <epoch> <max_batches> <max_bytes> seed <token>
```

- `seed <token>` in the request is the receiver's offer. An old master reads the first token after the bandwidth as `capture`
  or ignores it (`op_repl_snapshot.cc:97-121`), so it serves exactly as today (whole-serve pin) and answers the plain header.
  A new master answers the header **with** `seed <token> <total_bytes>`: that is the capability. The receiver starts the WAL
  reader only on seeing it; without it the seed is the classic serial one (§7). `total_bytes` (sum of the checkpoint's regular file sizes,
  already known at `:268-281` when the file list is built) lets the receiver check space for the files *and* the spool before the first byte (§2.4).
- The token in `repl_sync_wal` marks the request as the attached reader of that serve. It changes nothing for the
  identity checks; it only lets the master (a) end the attach pin when the first slice from `cp_seq` is served (§4.1), (b) count
  and log the reader (`seed_reader_*` metrics), (c) clamp a reader that does not match a live serve (`unknown_seed`).
  A `repl_sync_wal` with a token that names no live serve is answered `SERVER_ERROR seed_unknown`: the reader stops and the seed fails closed, except before the first slice:
  the serve of a small snapshot ends before the reader's first request, nothing was spooled, and the seed goes on as the serial one.

### 1.3 Where the second stream runs

| receiver | the WAL stream is | why |
|---|---|---|
| in-cluster rebuild | its own connection (`bounded_connection(host, port)`, as `catch_up_to` opens one, `handler_reconstruction.cc:1190-1200`) | the snapshot connection is busy; the master accepts any number of `repl_sync_wal` connections |
| pull standby | its own connection to the source (as the follow loop does) | same |
| reverse dial standby | the **control connection** the master dialed | the master dials the standby only; the standby cannot open a connection to the cluster (§7.2 of `WAL_STANDBY_FOLLOW.md`). The master's control loop already serves `repl_sync_wal`, `stats`, `repl_snapshot_request`, `repl_retired_ack` on it in one loop and runs the snapshot on a second, master-dialed connection in its own thread (`external_follower_dial.cc:437-474`, `:599`, `:626-704`) |

For dial the control connection is shared with `_probe_dial` (`stats`, before and after the snapshot, `wal_standby.cc:1484`, `:1407`):
a per-session mutex serialises one request/response at a time; a probe waits at most one slice. This also ends the silence
of the control connection during a seed: the standby now sends a request every poll interval, so the session read deadline
(`kSessionReadMs`, `external_follower_dial.cc:46`, set at `:598`, and the deadline fixes of 095d7508/04fe1467) never fires
during a new-receiver seed. Those fixes stay for old receivers.

### 1.4 Flow control between the two

There is no cross-stream window; each has its own bound and they meet only at the receiver's disk and the master's disk/NIC.

- Snapshot: unchanged, sender-throttled (`rocksdb-snapshot-bwlimit`, the min with the receiver's request, `:303-312`).
- WAL: receiver-paced request/response, bounded per slice (`max_batches`, `max_bytes`, external-follower clamps
  `efr.clamp_wal_request`, `op_repl_sync_wal.cc:218`). Its own bandwidth bound is the existing `wal_sync_bwlimit` (`handler_reconstruction.cc:1198`);
  default for the seed reader: the WAL rate is a few MB/s, so no extra limit, only a ceiling `seed-wal-reader-max-bps`
  (default 64 MiB/s) so that a catch-up after a pause cannot starve the snapshot on a shared NIC.
- The reader is *pull*: when the spool is full or its disk is slow the reader does not ask; the master's cost of that is only the archive growing
  until RocksDB's own policy (§4.3). There is no push to overrun.
- Disk priority on the receiver: the reader writes with a sync every group (§2.2) — 1 fsync per ≥ 16 MiB or ≥ 10 s, so it is far below the
  snapshot's write rate and cannot be starved into lag by it.

## 2. Staging of the WAL on the receiver

### 2.1 Format: the existing archive segment

The WAL archive already defines the exact thing needed (`wal_archive.h`, `wal_archive.cc`): a segment file with the source identity
(`incarnation`, `epoch`, `master_id`) in its header, records `LSN count time size crc` + raw `WriteBatch`, and a trailer; `write_segment` writes
`<name>.tmp`, fsyncs, renames and fsyncs the directory, so a segment exists whole or not at all; `segment_reader` re-checks every record CRC and
the trailer while streaming; the names sort in sequence order. The spool is **a directory of these segments**: `…/<staging>.spool/<first>-<last>-<ms>.wal`. No new
format, no new reader, and the same tool can read a spool that is left behind for diagnosis.

The raw `WriteBatch` bytes are what the master put on the wire (the master's own WAL batch), so replay through `apply_wal_batches`
(`storage_rocksdb.cc:8647`) is byte-for-byte what a live follower would have applied; nothing is re-encoded.

### 2.2 Durability and the durable head

The reader holds the slices of a *group* in memory and writes one segment when the group reaches 16 MiB or 10 s, whichever is first (the segment
write is `write_segment`, unchanged). The **durable head** is the last LSN of the last renamed segment. The reader asks the master for the next
position from its **in-memory** head (it has the bytes), so there is no re-fetch in the normal flow; after a crash of the receiver the in-memory group
is lost (≤ 16 MiB / 10 s of WAL) and is simply read again, because the master still has it (it is seconds old, §4). The durable head is what replay,
the metrics and the lag alarm use. Nothing the receiver says to the master depends on it (the master keeps no per-reader state, §4).

### 2.3 What the spool is and is not applied to

During the transfer the copy does not exist as a database (the MANIFEST is one of the files being received), so nothing can be applied until the files are
in. Applying records directly into the files as they arrive is not possible; this is the reason for a spool at all. The live copy (when a later seed
replaces one) is untouched until the commit, exactly as today.

### 2.4 Bound, and what happens when it fills

Size of the spool = `rate_wal × (T_serve + T_open + T_replay_until_caught_up)`. With the 715 B per write and the figures of the issue
(derived): 750 writes/s → 0.54 MB/s → 1.6 GB over 51 min of transfer, 2.0 GB with 10 min of scan; 7500 writes/s → 19.6 GB;
at 10× data (≈ 5.6 h of transfer + 100 min of scans) 14 GB and 141 GB. This is the same volume the older design asked the **sender** to keep
(`K × rate × (T_serve + 2 T_scan)`, there 150 GB at the large end); here it is on the receiver, which must already hold `S` plus the scan headroom
(`rebuild_space_available`, `storage_rocksdb.cc:3610`) and is the node the operator chose for the seed.

Rules:

1. **Precheck before the first byte** (receiver): `free(staging fs) ≥ total_bytes (from the header) + spool_min + floor`, with `spool_min = max(1 GiB, 2 × recent WAL bytes per
   second × (estimated transfer time + 600 s))`, where the rate is read from the first slices of the reader (it starts reading before the first FILE; the check is done when the
   first FILE header arrives, so the estimate has data). Fail → the concurrent seed is not used (the reader stops, the spool is removed) and the seed goes on as the serial one, in both paths; the same when the header leaves no room for the spool.
2. **Cap** `seed-wal-spool-max-bytes` (receiver option; 0 = auto = min(free − S − floor, 25 % of the device, 256 GiB)).
3. **Full → pause, never drop.** At the cap the reader stops asking for new batches. The connection is kept: in dial a `stats` probe every 60 s keeps the control session from being idle (the rule of 04fe1467: a `stats` is a request,
   and the control loop answers it, `external_follower_dial.cc:599`); in cluster and pull the idle connection is simply held. The pause ends when replay frees space (replay cannot start before the files are in) or when the master has
   purged the position: the first request after the pause answers `lsn_purged` and the seed fails **immediately** (§5.4), not after the commit.
4. **Receivers on RAM-backed storage (tmpfs).** Detected with `statfs`. The spool then counts against memory, not disk: the auto cap is
   `min(10 % of MemAvailable at start, configured)`, the precheck uses `S + cap` against MemAvailable minus the reserve (the staging itself is already RAM-resident
   today). The consequence is stated plainly: the part of the WAL volume that does not fit in the cap stays on the master, in its archive, up to the size limit (§4.3);
   a seed whose WAL volume exceeds *cap + size limit* still fails with `lsn_purged`, but early. A receiver with a disk should use `seed-wal-spool-dir` on it
   (the segments are copied, not renamed into staging, so the directory may be on another device). The master's RAM is no longer involved: this is what unblocks
   the tmpfs concern of the earlier hold design.
5. Optional later: compress segments (WAL batches compress well); not in this design.

### 2.5 Lifetime

The spool belongs to the attempt: it is removed with its staging directory on every abandon path (`abandon::now`, `handler_reconstruction.cc:1349-1360`; the standby's `staging_guard`,
`wal_standby.cc:1359-1363`), on a process start (`copy_fs::cleanup_staging`, `storage_rocksdb.cc:2492`) and after the replay is durable. Segments are deleted
only after the cursor that covers them is durable (`sync_wal_now`, `storage_rocksdb.cc:3929`).

## 3. The seam between the snapshot and the WAL

Definitions: `cp_seq` is the sequence the checkpoint captures (`CreateCheckpoint(..., &seq)`, `storage_rocksdb.cc:3882`; the checkpoint flushes, so it holds exactly `1..cp_seq`).
A write batch is atomic in sequence numbers, so `cp_seq` is a batch boundary and the first batch after it starts at `cp_seq + 1`.

Rules (each is checked, none is assumed):

- **S1 first record.** The first spooled record has `lsn == cp_seq + 1`. `>` : a gap (the head of the range was purged before the reader attached) → fail closed, reason `seam_gap`.
  `<`: cannot happen, because the server skips batches whose last sequence is `≤ cp_seq` (`storage_rocksdb.cc:7610-7614`), and a batch that straddles `cp_seq` would mean the
  checkpoint is not at a batch boundary; treated as `seam_overlap`, fail closed. The request itself carries `lsn = cp_seq` (the "applied position" semantics).
  At the replay the apply path enforces the same rule again: the staging copy's cursor is `cp_seq` after `adopt_history(…, cp_seq)` (`handler_reconstruction.cc:1391`; the standby's `commit_staged_snapshot(staging, seq)` writes it, `wal_standby.cc:1429`, `:1435` checks `seq == cursor`), and a batch that does not start at `cursor + 1` is `apply_refused_gap`, which the sync client maps to `client_lsn_purged` (`op_repl_sync_wal.cc:622-632`).
- **S2 continuity.** Every following record starts at `previous.lsn + previous.count`. A discontinuity inside the reader is `seam_gap` and aborts; across segments the same rule is checked
  on the file names and the first record of each segment at replay.
- **S3 identity of the stream.** Every slice's `EPOCH` line (`op_repl_sync_wal.cc:285`) must carry the same `epoch`, `incarnation`, `master_id` as
  (a) the identity probed before the seed — the standby's `before` (`wal_standby.cc:1254-1266`, `same_identity(sess->hello.id, before)`), in-cluster the probed `epoch` and `peer_master_id`
  (`_staged_rebuild`'s arguments; `incarnation` is taken from the first slice and then pinned, because `probe_position` does not return it) and (b) the first slice of this reader.
  The request uses the strict mode already present (`_follow_strict`, `:800-827`: `epoch_line_incomplete`, `client_source_changed`). Any change is `source_changed`, abort.
  The server re-reads identity after the slice and answers `identity_changed` if it moved mid-slice (`:442-447`).
- **S4 identity of the checkpoint.** After the last file: `verify_staged_snapshot` (`wal_standby.cc:1395`) and, in cluster, `stg->get_staging_found_epoch()` / `get_master_id()`
  (`handler_reconstruction.cc:1386-1390`) must carry the reader's `epoch` and `master_id`. A checkpoint of one history with a WAL of another is therefore refused before anything is applied.
  The final `after` probe (`wal_standby.cc:1407`) is unchanged.
- **S5 integrity.** Snapshot: per-file CRC-32 (unchanged, `op_repl_snapshot.cc:327-351`, `:603`). WAL: the batch CRC is verified when the batch arrives (`op_repl_sync_wal.cc:963-973`, before it is
  kept), recorded in the spool record, and verified again when the record is read for replay (a bit flip on the receiver's disk is an abort, not an apply).
- **S6 fail closed.** Any of S1–S5, a spool write error, a `repl_sync_wal` answer other than a slice, `lsn_purged`, `lsn_ahead` (the master's latest is below `cp_seq`: it lost data
  or was rolled back), `epoch_mismatch`, `master_id_mismatch`, `seed_unknown` ends the seed attempt with a named reason; the staging directory and the spool are removed; the live copy and
  (standby) the cursor and `STANDBY_STATE` stay as they were; the next attempt takes a new checkpoint. No part of the spool survives to be matched against a newer `cp_seq`.

## 4. The master side

### 4.1 What it pins, and for how long

| what | before | now |
|---|---|---|
| all file deletions (`DisableFileDeletions`) | the whole serve (`op_repl_snapshot.cc:222` → `:399`) | **the attach window only**: from before `create_snapshot_checkpoint` until the attached reader's first slice from `cp_seq` has been served, or `seed-attach-timeout-ms` (default 120 s, max 600 s), or the serve ends, whichever is first |
| the checkpoint's SSTs | the hard links of `snapshot.serve.<attempt>` + the pin | the hard links only (see below) |
| WAL after `cp_seq` | by the pin, until the unpin; then TTL/size only | by the attach pin until attach; then by TTL/size only, with the reader seconds behind (§4.3) |

The attach pin is the same call as today (`rdb->disable_file_deletions()`, non-forced, balanced with `enable_file_deletions()`, `storage_rocksdb.cc:3898-3925`) released from a new place: a small
`seed_attach` registry on the storage object (token → {cp_seq, started, pinned}) that `op_repl_sync_wal`'s server marks when it serves a success slice for that token with `lsn == cp_seq`, and
that the serve loop closes on every exit. It is released exactly once (a flag in the registry entry), so the "every exit" enumeration of the current code (`:227`, `:265`, `:287`, `:399`) shrinks
to one guard object.

The checkpoint's hard links keep every SST the stream sends alive whatever the pin says (`design-rebuild-snapshot-pin.md` §1.2: `CreateCheckpoint` links the files, the stream reads only
`snapshot.serve.<attempt>`). That design's Option B ("drop the outer pin for the SSTs") therefore comes for free: after attach the sender's extra disk is `R ≤ S_cp` (the checkpoint's own replaced files), not 1.8–10.8× the WAL
written (its runs A–D); on a RAM-backed data directory that is the difference between RAM for the files being served and RAM for every compaction input for hours.

### 4.2 One serve slot versus concurrent in-cluster rebuilds

The slot is a bool, `_snapshot_serving` (`storage_rocksdb.cc:3857-3863`, cleared in `_release_snapshot_serve`, `:5270-5274`), plus the external-follower concurrency cap
(`efr.snapshot_begin`, `op_repl_snapshot.cc:158`). Its reason was copy retention (design-copy-retention §5): one pinned serve at a time. With no long pin the per-serve cost is its own checkpoint
(`R ≤ S_cp`) and its disk reads. So: two slots by class — **in-cluster** (peer is a cluster node) and **external** (`efr.is_external`) — each of size 1 by default
(`rocksdb-snapshot-serve-slots-in-cluster = 1`, `…-external = 1`; a second serve of the *same* class is `busy` as today). A serve is admitted only if
`rebuild_space_available() ≥ floor + Σ (S_cp of the serves running) + S_cp` (the worst case that all replaced files of every serve stay); otherwise `busy` with reason `space`. External seeds then no longer block
rebuilds, and the rebuilds of two replicas of the same master still queue behind each other (their cost is bandwidth, which the
sender's `bwlimit` already caps per serve; two in-cluster serves would double it, which is why the default stays 1).

**A refused serve does not change the source.** `CreateCheckpoint` flushes the memtables, which grows what the receiver's next (serial) attempt has to fit. So an attach serve is first admitted on an
estimate, before the checkpoint: `free ≥ floor + Σ (S_cp of the serves running) + E`, where `E` is the live SST bytes plus the live blob bytes plus the memtable bytes of all column families (values of 4 KiB and more are in blob files).
If it does not fit, no checkpoint is made and the reply, the log line and the counters are those of the space refusal. A request with no free slot is not judged by the estimate: it is `busy`, as above. The exact admission
above, on the checkpoint's size, still runs afterwards, for an estimate that was too low. An estimate that is too high (memtable arenas) refuses a serve that would have fitted: the rebuild then goes the serial way.

**An in-cluster receiver refused for space goes back to the serial rebuild.** The space admission applies only to an attach serve (a request with the seed token), and waiting does not help on a small medium
(a RAM-backed data directory where the checkpoint and the floor never fit): retrying with the token would fail forever. So on `SERVER_ERROR busy space` the in-cluster rebuild records the source
(`master_id`, `epoch`), ends the attempt as for any `busy`, and its next attempts offer no token: the serial rebuild, which the master serves under the whole-serve pin with no space admission
(as before the concurrent seed). The record is held on the node's storage object, so it covers the handler's retries and the attempt after a park and `rebuild_resume`; a process restart forgets it (one more
refusal). It is cleared when a reconstruction completes, and when the source's `master_id` or `epoch` changes. A plain `busy` records nothing: the receiver waits and offers the token again. The refusal is
logged and counted `seed_aborted_total{reason="source_no_space"}`. The serial attempt needs the source to be serving nothing else (the whole-serve pin), and the WAL after the checkpoint in the master's own retention.

**An external standby refused for space goes back to the serial seed too** (pull and reverse dial). On `SERVER_ERROR busy space` the standby records the source (`master_id`, `epoch`), logs that the concurrent seed is given up,
counts `seed_aborted_total{reason="source_no_space"}`, and its next attempts send no token. The record is held in the follower process, one per partition: a restart forgets it (one more refusal). It is cleared when a seed
is proven, and when the source's `master_id` or `epoch` changes. A plain `busy` records nothing. The serial seed has no spool, so the WAL after the checkpoint has to stay in the master's own retention until the follower reads it.

### 4.3 Detecting a reader that falls behind: `lsn_purged`, and no silent corruption

After attach the master keeps nothing for the reader. What protects it is the lag: a reader that is seconds behind needs the newest few MB of the log, and RocksDB purges the archive oldest-first by TTL
(`WAL_ttl_seconds`) and by total archive size (`WAL_size_limit_MB`). The reader's position is purged only if its lag exceeds the TTL or the archive cap — i.e. only if it stopped for that long (a full spool on a
tiny cap, a stalled receiver disk). Then `GetUpdatesSince` reports `NotFound` or a first batch above the requested position, and the server answers `lsn_purged` (`storage_rocksdb.cc:7581-7586`,
`:7655-7667`, `op_repl_sync_wal.cc:340-355`); the existing check that the first batch is `≤ lsn + 1` (`:347-355`) is what prevents a silent gap (the reader would otherwise apply a log with a hole). This is the "detected rather than corrupted"
property, and it is the same code every follower relies on; the seed adds no master-side state to get it.

What is *not* done in this design (v1): a per-reader floor in the master (the older design's lease). It would only matter for a reader stopped longer than the TTL/size window while the seed goes on, and the right answer
for that is to fail the seed (§5.4), because a stopped receiver is the failure. If field data shows readers that pause legitimately for long (a very small spool cap with a slow replay), the optional PR6 (§9) adds the floor with
the old design's mechanism, bounded by one budget; it is deliberately not in the critical path.

Operator guidance that falls out: the archive must be allowed to hold the *reader's lag*, not the transfer: `rocksdb-wal-ttl-seconds ≥ 1 h` and `rocksdb-wal-size-limit-mb ≥ 10 × rate_wal_bytes_per_s × 60` are generous; the
defaults (24 h, 10 GiB) are, at 7500 writes/s (5.4 MB/s), 30 min of archive.

### 4.4 The attach window, in detail (the only race left)

Between `CreateCheckpoint` returning `cp_seq` and the reader's first slice, the WAL `> cp_seq` must not be purged. The attach pin covers exactly that, plus the receiver's time to read the header and connect
(for dial: one round trip on the control connection). If the reader never attaches (a receiver that took the header and died, a stuck dial connection), `seed-attach-timeout-ms` releases the pin and the serve
continues to stream the files; the receiver's reader then finds the range possibly purged and fails with `lsn_purged` — closed, never silent. An old receiver (no token) never attaches: its serve keeps the whole-serve pin, as today (§7).

## 5. Failure cases

| case | what happens | state afterwards |
|---|---|---|
| **5.1 transfer cut** (snapshot connection closes, `no_progress` after `reseed_progress_timeout_ms` 120 s, `op_repl_snapshot.cc:57`) | `run_client` returns ≠ 0; the reader is stopped (its connection closed, in dial it releases the control mutex); staging and spool removed; master: serve ends → registry entry closed → attach pin (if still held) released, checkpoint removed | as today: attempt fails, the next attempt takes a new checkpoint and a new reader. Nothing of the old spool is reused |
| **5.2 receiver restart, first seed** | no copy exists; staging and spool are in the attempt directory, removed at start (`cleanup_staging`, `storage_rocksdb.cc:2492`; the standby's latch/`seeding` record, `wal_standby.cc:877`, `:1267-1278`, keeps the first-seed rule of §4.1 of `WAL_STANDBY_FOLLOW.md`); the master sees both connections close | restart from a new checkpoint. The transfer is not resumable today and this design does not change that |
| **5.3 receiver restart, later seed** | the live copy is untouched until the commit, so it is as it was; spool and staging removed; for a standby the state record stays `seeding`/the latch rule applies as today | same |
| **5.3b restart after the commit, during the replay (standby, §6.2)** | the committed copy has cursor `cp_seq + k`; the spool segments `> cursor` are intact (they are removed only after the cursor that covers them is durable); the state record carries `spool=<attempt>` until the replay is drained; at start the replay resumes, the reader restarts from the spool's head (or from the cursor if the spool is gone — then the master must still have it: it is minutes old, otherwise `lsn_purged` → HOLD as today) | follows; never applies out of order because apply refuses `cursor+1` violations |
| **5.4 spool full / slow receiver disk / reader stopped** | reader pauses (§2.4.3); the master's archive grows toward its own cap; when RocksDB purges the reader's position the next request answers `lsn_purged` and the seed **aborts at that moment**, not after the commit. The receiver also aborts at once if its durable head lags its in-memory head by more than `seed-spool-max-lag-s` (default 120 s: the disk cannot keep up with the WAL, no amount of waiting helps) | `seed_wal_lost` / `spool_disk_slow` named in the last error; operator action is clear (bigger cap, faster disk, smaller bwlimit) |
| **5.5 WAL ahead of the snapshot** | normal: the reader runs ahead of the files. Spooled until replay | |
| **5.6 WAL behind the snapshot** (reader attaches late and the first batch is `> cp_seq + 1`) | S1 `seam_gap`; abort, close, retry with a new checkpoint. The attach pin + the attach timeout make this rare (§4.4) | |
| **5.7 master switch, planned** | dial: the demoting master does not close the control connection; it enters *retiring* and ends in-flight snapshots (`external_follower_dial.cc:286`, `:608`, `retire_refuses_snapshot` `:628`); the reader sees `TAIL_END <S>` (a retiring answer) or the connection closing: it aborts the seed as `source_retired` and does **not** send `repl_retired_ack` (it applied nothing durable); the master leaves retiring at its own deadline (30 s). In cluster: the next slice answers `epoch_mismatch`/`master_id_mismatch`/identity change (S3), abort. A seed does not survive a switch today and does not in v1 | the next seed targets the new master. (A later improvement could keep the spool of the old master's history up to its S and reuse the tail-drain; out of scope, listed in §9) |
| **5.8 master switch, unplanned** | connections reset or the new master has another identity; same as 5.7 or 5.1 | same |
| **5.9 the receiver's identity probe at the end differs from the start** | unchanged (`wal_standby.cc:1407`, `handler_reconstruction.cc:1442-1447`): not accepted | |

## 6. Putting the spool on the copy

### 6.1 In-cluster rebuild (`_staged_rebuild`)

Today: snapshot → open staging (scan #1) → `adopt_history(…, cp_seq)` → probe `L1` → `catch_up_to(L1)` (#1) → verify → seal → switch → `catch_up_to(now)` (#2)
(`handler_reconstruction.cc:1364-1534`). New, with a spool:

1. `run_client` is started with the seed token; on the capability the reader thread starts on its own connection (`seed_wal_spool::start(cp_seq, identity, …)`).
2. Snapshot done → `open_staging`, `adopt_history(…, cp_seq)` exactly as now (the reader still runs).
3. **Replay rounds** onto the staging copy: stream the spool's segments through `apply_wal_batches` in groups (the same call the catch-up client makes, `op_repl_sync_wal.cc:599-601`; its
   incarnation argument is the staging copy's), advancing the staging cursor; each round consumes what the reader has made durable; a segment is deleted after the staging cursor covering it is durable.
4. **Converge** when `staging cursor ≥ reader head − ε` (ε = 4 MiB of WAL or 2 s of the observed rate): stop the reader (close the connection; the master releases nothing, it holds nothing).
5. From here, **unchanged**: `probe_position` → `L1`, `catch_up_to(L1)` (now a few seconds of WAL), verify, `seal`, `switch_to_staging`, `catch_up_to(now)`. The master is asked only for positions seconds behind its head.

If the replay is slower than the arrival rate it never converges: the spool grows to the cap and §5.4 applies (the apply rate of a follower is a design fact of the node; the same ratio governs today's catch-up).

### 6.2 External standby (pull and dial)

The standby's copy is not an opened database until `commit_staged_snapshot` (`wal_standby.cc:1429`; the adoption of metadata, sentinel, receipt and COPY_ID happens there, `storage_rocksdb.cc:5453-5750`), and the commit
runs under the fencing lock (`wal_standby.cc:1414`), which must stay short. So the order is:

1. snapshot done → `verify_staged_snapshot` (S4) → final probe (`after`, S3) → `lock_for_commit` → token check → `commit_staged_snapshot(staging, cp_seq)` → state `following` (`seed_seq = cursor = cp_seq`) → unlock. **The reader keeps running through all of this** (the probe takes the control mutex between slices, §1.3).
2. The state record gets `spool=<attempt>` before the unlock (same atomic write as `following`), and `STANDBY_STATUS` shows `phase=following spool_replay=<bytes>` — the copy is not yet the head and the follower is not started.
3. Replay rounds as in §6.1 (onto the live standby copy through the same `apply_wal_batches`; the follower generation is the seed's, `follow_generation` check, `storage_rocksdb.cc:8700-8704`), until converged.
4. **Handoff**: stop the reader, clear `spool=`, delete the segments, start the normal follower from the cursor (`wal_standby` follow loop) on the same control connection (dial) or a fresh one (pull). The master is asked for positions seconds behind.

A failure after the commit and before the handoff is §5.3b. A failure of the *replay itself* (apply refusal, CRC mismatch on a spool record): the copy has applied only a verified prefix; the standby goes to
HOLD_COPY with the named reason (the standby never re-seeds by itself, §1 of `WAL_STANDBY_FOLLOW.md`), identical to today's `lsn_purged` HOLD but reached with a copy that is *valid up to its cursor*.

Alternative considered and rejected: apply the spool to the staging directory before the commit (as in cluster). The standby's commit does the adoption of the checkpoint into the standby's identity; opening the raw checkpoint
as a database to write into it before that would need a second adoption path. Rejected as a larger change for the one case, in exchange for a longer window with a copy that is not at the head; the HOLD semantics make that window safe.

## 7. Counts (flare-seed-skip-count-scan)

The issue named `flare-seed-skip-count-scan` carries the key count in the checkpoint at its sequence, so the receiver does not scan (`design-rebuild-key-scans.md`, scan #1 in `open_staging`; 570 s at 47 GB). It is compatible
by construction and the seam is its precondition made explicit: the count is exact **at `cp_seq`**; the first replayed record is `cp_seq + 1` (S1); `apply_wal_batches` moves the count with each batch's `items_delta` exactly as a live follower does
(`storage_rocksdb.cc:8647-8860`); so `count(cp_seq) + Σ deltas` is the count at any replay point. Two interactions:

- Without the scan, `T_scan ≈ 0` and the spool is `rate × T_serve` only (in the example 1.6 GB instead of 2.0 GB at 750/s).
- If the carried count is missing or unverified and the scan still runs, it counts the files at `cp_seq` before any replay (the reader keeps spooling meanwhile), as scan #1 does today. A failed scan leaves the count "not exact" as in §2a of that
  design and changes nothing about the spool.

The spool never contains a count. A count that cannot be tied to `cp_seq` is not used (fail to the scan).

## 8. Mixed versions

| master | receiver | result |
|---|---|---|
| old | old | today |
| old | new | the new receiver offers `seed <token>`; the old master ignores it and answers the plain header; the receiver sees no `seed` capability → **serial seed** (no reader), exactly today's behaviour; log `seed: master has no concurrent WAL` |
| new | old | no token → the master takes the **whole-serve pin** (today's `:222`…`:399`), plain header. Old receivers see no difference; the 12/17 failure mode is not fixed for them, by definition |
| new | new | concurrent |

The master's rule is local and keyed on the request, so it needs no global switch. The two options that exist for safety:
master `rocksdb-snapshot-attach-pin = on|off` (off = whole-serve pin for everyone, the rollback) and receiver `seed-concurrent-wal = auto|off` (auto = offer the token). Both default to on/auto in the release that ships them.

Rollout: the standby is the same `flared` binary (`--wal-standby-follow`) and upgrades independently of the cluster. The chart/operator needs **no ordering**: any pair is safe (table). The operator's rolling order (replicas first, master by handover)
already puts the new master last; the first seeds that benefit are those from a master that has the pin logic. Operator changes: a CR/chart value for `seedConcurrentWal` (standby side, default auto), the master options in `extra.conf`
(`rocksdb-snapshot-attach-pin`, `…-serve-slots-in-cluster|external`, `seed-attach-timeout-ms`, written like `external-follower-dial` is, `WAL_STANDBY_FOLLOW.md` §7.2), and alerts: master `flare_node_snapshot_serve_pin_seconds`, `…_serve_slot_busy_total{class}`, `…_seed_attach_timeout_total`; receiver
`seed_spool_bytes`, `seed_spool_full_seconds`, `seed_reader_lag_seconds`, `seed_aborted_total{reason}`; the RUNBOOK gets the reasons of §3 and §5 as a table.

## 9. Tests

### 9.1 Unit (`test/lib`)

| test | what it proves | what it catches on today's code |
|---|---|---|
| spool: write/read round trip through `write_segment`/`segment_reader`; torn tail (`.tmp` only) ignored; CRC flip in a record → read error | S5, durability rule | (new code; the segment code is already tested, the new part is the group/durable-head logic) |
| seam: first record `cp_seq+1` accepted; `cp_seq+2` → `seam_gap`; `cp_seq` → `seam_overlap`; a hole between segments → `seam_gap`; two batches with `count>1` continue by `lsn+count` | S1, S2 | today a gap is found only at apply (`apply_refused_gap`) after the commit; the test fixes the earlier detection |
| identity: a slice with another `epoch`/`incarnation`/`master_id` in the EPOCH line mid-stream → abort; checkpoint with another epoch than the reader → refused | S3, S4 | |
| `test_op_repl_snapshot_push`-style serve: the pin is held until a `seed`-token slice from `cp_seq` is served; released once; released at the attach timeout; released when the serve ends; never held beyond; a request without a token keeps the whole-serve pin | §4.1 | on today's code the pin lives for the whole serve, so "pin released after attach" fails there — this is the test that fails before the change |
| slots: in-cluster and external serves run concurrently; a second of the same class is `busy`; space admission refuses | §4.2 | today any second serve is `busy` (`:3858`) |
| lsn purged: reader at a purged position (small `wal_ttl`, rotate, purge) → `lsn_purged`; first batch above the request → `lsn_purged` (existing check) | §4.3 | |
| replay: spool of N batches onto a staged copy at `cp_seq` through `apply_wal_batches`, count carried, cursor durable before delete; a refusal mid-replay leaves a valid prefix | §6, §7 | |
| backpressure: cap reached → reader stops asking; resumes after drain; `spool_disk_slow` abort | §2.4, §5.4 | |
| wire: `seed` token parse (request, header, `repl_sync_wal`), old parser ignores it (golden strings of both generations) | §1.2, §8 | |

### 9.2 kind E2E with the time ratios preserved

The production ratio is: transfer ≫ WAL TTL, transfer ≫ session read deadline, WAL volume during transfer ≳ size limit. Scale all three together, as T12 does with the read-deadline seam
(`WalStandbyDial.lean`, `FLARE_TEST_DIAL_SESSION_READ_MS_FILE`, throttle of 8 KB/s against a 10 s deadline, 22ae5eb0):

- `rocksdb-wal-ttl-seconds = 60`, `rocksdb-wal-size-limit-mb = 64`, session deadline 10 s, a data set whose transfer is made ≥ 3× the TTL (≥ 180 s) by `rocksdb-snapshot-bwlimit`/the existing
  `FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE` seam (a seam *to slow the transfer*; also a new `FLARE_TEST_SEED_SPOOL_SLOW_FILE` to slow the spool's fsync), and a writer producing ≥ 2× 64 MB of WAL during the transfer.
- **C1 long transfer (dial)**: seed completes and the standby follows with `lsn_purged = 0` and `snapshots = 1`; the master's pin metric < `seed-attach-timeout-ms`; master data dir growth bounded by the checkpoint
  (`R ≤ S_cp`). *On today's code:* the TTL passes during the serve, the pin is lifted at its end, the follower's first request after the commit answers `lsn_purged` → HOLD (the 12/17 failure, reproduced at scale) — the test fails on the base, passes on the change.
- **C2 same for pull and for the in-cluster rebuild** (a replica forced to rebuild with the same limits): rebuild converges, no abandon with `purged history` (`handler_reconstruction.cc:1209-1214`).
- **C3 slot**: during an external seed (held by the delay seam) an in-cluster rebuild from the same master is served concurrently. *Today:* `busy` until the seed ends.
- **C4 the reader falls behind**: spool cap tiny + a pause seam so the reader stops for > TTL → the seed aborts promptly with `seed_wal_lost` while the transfer is still running, not after the commit; live copy untouched. The WAL TTL applies to archived WAL files only, so the source must also switch files while the reader stands: the E2E takes a snapshot of the source every 20 s (its checkpoint flushes every column family).
  *Today:* the same condition is found only after the commit (HOLD).
- **C5 receiver restart** mid-transfer (first seed and a later seed): staging and spool removed, next attempt succeeds with a new `cp_seq`; for the later seed the live copy and its state are byte-identical before and after the abort.
- **C6 restart during the replay (standby)**: the copy resumes from `spool=<attempt>`, converges, no gap (apply would refuse one).
- **C7 master switch** during the seed: planned (rolling handover) and unplanned (kill): the seed aborts `source_retired`/`source_changed`, no commit, no ack, the standby seeds again from the new master.
- **C8 mixed versions**: old master × new standby (serial seed, no reader), new master × old standby (whole-serve pin), both complete; image tags of two builds in one matrix run (the existing rolling harness).
- **C9 counts**: with the count carried (when `flare-seed-skip-count-scan` lands) the key count after catch-up equals the source's; with the scan, same.
- The long cases run in the dedicated long window (`T12` convention: `watched`, one case per window) rather than the default suite.

## 10. What this replaces and keeps of `design/rebuild-wal-retention` (1cc6f76e)

| older design | here |
|---|---|
| WAL **hold** with lease (acquire/beat/renew/release), tuple (owner, copy_id, attempt, epoch, master_id), `WAL_HOLD/<id>` files, `boot_nonce` fencing | **dropped.** The reader is never more than seconds behind, so the master holds nothing per reader; the unguessable token of §1.2 only names the attach. The failure mode the lease guarded (hours of unprotected WAL) does not exist |
| budget `K × rate × (T_serve + 2 T_scan)` on the **sender** (150 GB at 300 GB / 7500/s), admission `hold_budget`, the sender's disk and RAM (tmpfs) | **moved to the receiver** as the spool (§2.4), where the node and its disk were chosen for the seed; the sender's only cost is the checkpoint's replaced SSTs |
| T-A1 gate (durable cursor of the staging copy), `applied_seq`, floor monotonicity | not needed: nothing on the master moves with the receiver's cursor |
| keep-all WAL options on *every* open + the flared purge tick (`_wal_archive_purge_locked`, `storage_rocksdb.cc:5182`) | not needed in v1; kept as the optional PR6 floor |
| `design-rebuild-snapshot-pin` Option B (drop the whole-serve pin; hard links protect the SSTs) | **adopted** (§4.1): the whole-serve pin is replaced by the attach pin. Option B+ (unlink each sent file) stays orthogonal |
| the receiver's catch-up #1/#2 over a window of `T_serve + 2 T_scan` | the bulk of catch-up #1 is replayed from the spool; the remaining `catch_up_to(L1)` and #2 are seconds |

What it does **not** change: one transfer is not resumable; the receiver still needs `S` plus scan headroom; a seed through a switch restarts; the apply rate of the receiver bounds the replay.

## 11. Effort and the order of PRs

Estimates are engineer-days including unit tests, excluding E2E stabilization (add ~30 %).

| PR | content | days | depends on |
|---|---|---|---|
| 1 master | wire (`seed` token, header capability, `total_bytes`), `seed_attach` registry, attach pin replacing the whole-serve pin for token requests, serve slots by class + space admission, metrics, options (`rocksdb-snapshot-attach-pin`, `seed-attach-timeout-ms`, slots); unit tests; no receiver sends the token yet, so it is inert and safe alone | 4 | – |
| 2 library | `seed_wal_spool` (reader loop on a connection factory, group → `write_segment`, durable head, caps, backpressure, tmpfs detection), spool mode of the `repl_sync_wal` client (strict identity, CRC, S1–S3), replay driver over `apply_wal_batches`, unit tests | 6 | 1 |
| 3 standby (dial and pull) | reader on the control connection with the session mutex, header capability, precheck, commit with the reader running, `spool=` in `STANDBY_STATE`, replay and handoff, restart rules, STATUS/metrics; E2E C1, C3, C4, C5, C6, C7 | 7 | 1, 2 |
| 4 in-cluster | `_staged_rebuild` integration (§6.1), abandon paths, E2E C2 | 4 | 1, 2 |
| 5 rollout | chart/CR values, `extra.conf` keys in the operator, alerts, RUNBOOK and `WAL_STANDBY_FOLLOW.md` sections, mixed-version matrix C8, C9 | 3 | 3, 4 |
| 6 optional | per-reader floor on the master (the older mechanism, one budget) — only if field data shows long legitimate reader pauses | 6 | 5 |
| later | a seed that survives a planned switch (keep the spool up to the old master's S and the tail-drain) | – | – |

Total for PR 1–5: about 24 engineer-days (≈ 31 with E2E stabilization). The external standby is the production pain, so the shippable cut for rc82 is PR 1 + 2 + 3 (about 17 days; ≈ 22 with E2E); PR 4 follows because it shares the library and the master side.

Open points to decide before PR 2 (each has a default in this text): the `seed-wal-reader-max-bps` default; whether the spool compresses; whether `seed-attach-timeout-ms` should scale with the number of files (the header arrives before the first file, so no); whether the in-cluster slot should also admit two replicas.

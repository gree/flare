# The receiver library of a concurrent seed (PR 2 of `design-concurrent-seed.md` §11)

Code: `src/lib/seed_wal_spool.{h,cc}`. Tests: `test/lib/test_seed_wal_spool.cc` (66 cases; no flared, no E2E).
Scope: the library only. The master side (PR 1), the standby (PR 3) and the in-cluster rebuild (PR 4) call it; nothing of
the snapshot serve, the dial worker or the standby seed path is changed here.

## What is in it

| piece | where | design |
|---|---|---|
| wire tokens: `format_wal_request` (`... seed <token>`), `snapshot_offer_suffix`, `parse_snapshot_header` (capability `seed <token> <total_bytes>`, old header = serial seed), `make_token` | `seed_spool::` | §1.2, §8 |
| capacity: `auto_cap_disk`, `auto_cap_ram`, `spool_min_bytes`, `precheck_ok`, `effective_cap`, `converged`, `probe_space` (statvfs + statfs tmpfs/ramfs + MemAvailable) | `seed_spool::` | §2.4 |
| spool-mode reply parser `read_slice`: strict identity (epoch, incarnation pinned from the first slice, master_id), batch CRC, S1/S2 seam, `TAIL_END`, named server errors; a reply is kept only if it ends in `END` | `seed_spool::` | §3 S1–S3, S5, S6 |
| `seed_wal_spool`: reader thread on a connection factory, group → `write_segment`, durable head, cap, pause/resume, purge probe, reconnect, restart with a spool on disk, cleanup | class | §2, §5.4 |
| `replay_round`: segments → `apply_wal_batches` in the follower's groups, cursor durable (`sync_wal_now`) before a segment is deleted, S1/S2/S3/S5 again at the replay | method | §2.5, §6 |

The reader reuses the WAL archive segment (`wal_archive::write_segment` / `segment_reader`): no new format.

## Rules that the library enforces (each has a unit test)

* S1 first record = `cp_seq + 1` (`seam_gap` above, `seam_overlap` at or below); S2 every record = previous + count; S3 any other
  epoch / incarnation / master_id, a second or short `EPOCH` line (`source_changed`, `epoch_mismatch`, `source_without_identity`,
  `wire_fault`); S5 CRC on arrival (`crc_mismatch`), not a WriteBatch (`bad_batch`), and the CRC again when the segment is read for the replay (`spool_corrupt`).
* `lsn_purged` → `seed_wal_lost`; `lsn_ahead` (also a source whose latest is below `cp_seq`); `seed_unknown`; `TAIL_END` → `source_retired`; any other
  `SERVER_ERROR` → `unknown_reply`; a connection that cannot be kept after `transport_retries` → `source_lost` (dial sets 0).
* A spool write error → `spool_io`; a batch held in memory longer than `max_lag_ms` (seed-spool-max-lag-s, default 120 s) before it is durable → `spool_disk_slow`.
* A fresh attempt removes only its own files (segments and their `.tmp`); a directory with anything else is `spool_dirty`. A resume verifies
  identity and contiguity of the segments (a hole or another identity refuses) and continues from the spool's head or, with no spool, from the copy's cursor.
* Nothing is ever dropped. At the cap (or when the medium has no room above the reserve) the reader flushes its group and PAUSES, asking for nothing.
  Every `probe_ms` (60 s) a paused reader asks for ONE batch at its position and throws the answer away: this is what finds a purged position (`seed_wal_lost`)
  while the transfer is still running, and the caller's `keepalive` hook (the dial `stats`) is called there. The cap is exceeded by at most one slice's last batch (a batch is never split).
* `replay_round` stops at the first refusal; the copy holds a verified prefix (whole segments are applied, so a damaged segment applies nothing of itself).

## A RAM-backed spool is bounded by the pod's cgroup, and fails closed

A tmpfs file is charged to the cgroup of the process that writes it, and in a container the limit that kills is the cgroup's
`memory.max`, not the host's memory. For a spool on tmpfs/ramfs (detected by `statfs`) the room is therefore

    room = min(tmpfs free, MemAvailable, cgroup room)
    cgroup room = min over the cgroups on the path of (limit - memory.current - margin), floored at 0

* The cgroup is the process's own: `/proc/self/cgroup` names it, `<root>/<path>/memory.max` and `memory.current` are read (cgroup v2). A level whose
  `memory.max` is `max` has no bound of its own; the walk goes up to the mount root and takes the smallest bound, so a leaf with `max` under a
  limited parent is bounded by the parent. The mount root may have no `memory.max` (the host's top cgroup): no bound there. No bound anywhere = the
  host value only.
* cgroup v1 when no v2 files are there: `memory.limit_in_bytes` / `memory.usage_in_bytes` of the `memory` controller, the same walk
  (a limit of 2^62 or more is v1's "no limit").
* `memory.current` includes the spool's own bytes, so the room is what is left for NEW growth, the same meaning as `free` on a disk; the
  recheck (`recheck_ms`) reads it again each time and between two readings the estimate is lowered by what the spool took.
* The default cap (`auto_cap_ram`) is a tenth of min(MemAvailable, cgroup room), or the configured value if smaller.
* **Margin** per limited level: `max(10 % of the limit, 1 GiB)`. The process itself grows while the spool fills: the RocksDB block cache and
  memtables of the copy being built, the snapshot receive buffers, and the WAL group in memory. Those are charged to the same cgroup, and the spool
  must not use the room they need; 10 % of the limit covers them on a large pod and 1 GiB is the floor on a small one. A pod whose `memory.current` is
  already within the margin of its limit has room 0.
* **Fail closed**: if MemAvailable cannot be read, or a cgroup file that has to be read (the leaf's `memory.max`, `memory.current` of a limited level, an
  ancestor's `memory.max` below the root, `/proc/self/cgroup`) cannot, the room of a RAM medium is 0. The reader pauses and never grows; the status
  (`spool_stats::pause_reason`) and the log name the reason: `spool_ram_meminfo_unreadable` or `spool_ram_cgroup_unreadable`. It resumes when the files can be read.
  `precheck_ok(const space_info&, ...)` refuses to start a concurrent seed on such a medium and gives the same reason; the serial seed path does not call it and is unchanged.
* Disk-backed media keep the statvfs rule; their meminfo and cgroup files are not read.
* The readers take paths (`config::meminfo_path`, `proc_cgroup`, `cgroup_root`; `probe_space` arguments), so the tests use fake trees.

## Choices where the design left a default open

* `seed-wal-reader-max-bps` default 64 MiB/s (`config::max_bps`); no compression; the attach timeout and the in-cluster slot are PR 1's.
* The free-space recheck (`recheck_ms`, default 5 s) is a measurement; between two measurements the free space is estimated as the last reading minus what the spool
  has taken since (plus what the replay gave back), so a reader faster than the recheck cannot run past a stale reading.
* `reserve` is a callback: the floor plus the snapshot files still to arrive (PR 3/4 supply it from the header's `total_bytes` and the files received).

## Measured (this build, `make check` test `test_measure_*`; local SSD, RocksDB 8.3.2)

Bytes of spool per write, single-key `set` of a value of the given size, 400 writes, one segment each:

| value | raw WriteBatch per write | on disk per write | overhead |
|---|---|---|---|
| 16 B | 68.0 B | 107.9 B | 39.9 B (58.6 %) |
| 128 B | 181.0 B | 221.9 B | 40.9 B (22.6 %) |
| 512 B | 565.0 B | 605.8 B | 40.8 B (7.2 %) |
| 2048 B | 2101.0 B | 2142.9 B | 41.9 B (2.0 %) |

So the spool costs the raw batch + about 41 B (the record line `LSN count time size crc` plus the per-segment header/trailer) per write; one write is one record and one sequence number here.
The design's 715 B per write is a property of the workload's values, not of the spool: spool bytes per write = batch bytes + ~41. Capacity = rate × bytes per write × (T_serve + T_open + T_replay).

The recheck: `probe_space` (statvfs + statfs + `/proc/meminfo`) costs 9.0 µs (2000 calls), about 2·10^-6 of a core at the default 5 s interval. With a recheck of 10 ms and slices of ≤ 2 batches, a medium that
dropped to 0 free paused the reader after 15 ms with 10 629 bytes held and nothing dropped; when the medium returned the reader resumed and caught up. With a medium that shrinks as the spool grows
(the real case) a reader on 6000 bytes of room above the reserve stopped at 6562 bytes (room + one slice).

## In-cluster rebuild (PR 4 of the design, `_staged_rebuild`)

Code: `src/lib/rebuild_seed.{h,cc}` (the attempt's glue, testable without a cluster), `seed_spool::drive_replay` (the replay loop),
`handler_reconstruction.cc` (`_staged_rebuild`). Tests: `test_seed_wal_spool.cc` (`test_drive_*`, `test_rebuild_seed_*`), kind E2E C2 in suite
`wal-standby-seed`.

* `rebuild_seed` offers `seed <token>` on the snapshot request; on the header's capability it starts the reader on its own `bounded_connection`
  (strict identity: the probed epoch and master_id, the incarnation pinned from the first slice), with the cap/space rules of the standby
  (`spool` beside the staging copy: `<data_dir>/rebuild-spool-<attempt>`, same device) and a watcher that closes the snapshot connection when the
  reader fails. An old master: no capability, the serial rebuild, nothing created.
* After the snapshot: `open_staging` -> S4 (the checkpoint is of the reader's history) -> `adopt_history(cp_seq)` as before -> `drive_replay`:
  rounds of `replay_round` onto the staging copy (its own incarnation), a segment deleted only after the staging cursor covering it is durable,
  until the copy has caught up with the reader (4 MiB of WAL or 2 s of the observed rate), then the reader is stopped and the last rounds run.
  Then, unchanged: probe L1, `catch_up_to(L1)`, verify, copy-protection gate, seal, switch, `catch_up_to(now)`.
* `drive_replay` outcomes: `converged`; `reader_ended` (the master's serve ended under the reader: quiet, what is durable is applied and the
  catch-up asks the master for the rest); `failed` (a replay refusal, or the reader FAILED - never accepted quietly); `stopped` (shutdown).
* Failure: the staging copy and the spool are removed, the live copy is kept (the redundant-copy discard of the operator's grant happens BEFORE
  the copy as before; the spool is only for the staging copy). The attempt is counted `seed_aborted_total{reason}`. A reader/replay failure
  returns (retry with a new checkpoint) and does not fall back to the serial dump.
* Back to the serial path (not a failure, not counted): no room for the spool (header or first FILE), a reader that cannot be
  started, or `ended_unattached()` (`seed_unknown` before the first slice): the reader and the spool are dropped, the received
  checkpoint is used and `start_lsn = cp_seq`. The standby does the same and its follower reads on from the checkpoint.
* Test seam (E2E only): `FLARE_TEST_REBUILD_SEED_REPLAY_HOLD_MS` waits before the first replay round.

## Not in this PR

Options of flared (`seed-wal-spool-max-bytes`, `seed-wal-spool-dir`, `seed-spool-max-lag-s`, `seedConcurrentWal`), metrics, the control-connection mutex for dial, the E2E seam
`FLARE_TEST_SEED_SPOOL_SLOW_FILE` (the library has the hook `before_flush`), the integration into the standby and `_staged_rebuild`.

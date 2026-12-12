# RocksDB write stall and the live WAL bound (`rocksdb-max-total-wal-size-mb`)

Issue flare-rocksdb-write-stall (kjob flare-stall-1). Measured with
`test/experiments/write_stall_bench.cc`, the real `storage_rocksdb` (3 column
families, blob files on, merge operator), RocksDB 8.3.2.

## What was seen, what was added

Writes stopped for hundreds of ms to seconds when L0 reached 36 files, every
flush caused by the WAL bound (flared default `rocksdb-max-total-wal-size-mb`
16): each flush wrote a 16 MB L0 file. A production cluster ran with the
setting unset (so 16).

flared now exports the stall state (`stats`, and `:9150` as
`flare_node_rocksdb_*`; `*_total` are Prometheus counters). All of it comes
from DB properties (`rocksdb.is-write-stopped`,
`rocksdb.actual-delayed-write-rate`, `rocksdb.dbstats` `user_write_stall_micros`,
`rocksdb.num-files-at-level0`, `rocksdb.cf-write-stall-stats`,
`rocksdb.estimate-pending-compaction-bytes`, running flushes / compactions): no
per-write cost, no `Statistics` object.

| stat | |
|---|---|
| `rocksdb_write_stopped`, `rocksdb_write_delayed_rate_bytes` | now |
| `rocksdb_write_stall_micros_total` | cumulative stall time |
| `rocksdb_cf_{default,meta,count_marker}_l0_files` | per family |
| `rocksdb_cf_<cf>_stall_{delays,stops}_total` and `..._stall_{l0,memtable,compaction}_{delays,stops}_total` | per family, by cause |
| `rocksdb_pending_compaction_bytes`, `rocksdb_running_compactions`, `rocksdb_running_flushes` | |

## Method

5 M keys of 650 B (3.3 GB of SST, no blob files; a second set of 3 M keys with 90%
100 B + 10% 6 KB blob values gave the same picture), block cache 64 MB (data is 50x the
cache), write buffer 64 MB x 3, 8 CPUs, one SSD shared with other jobs. Writers overwrite
random keys, 5% of the writes a delete + set; one reader thread (3-5k gets/s); one
follower polling `get_updates_since` every 100 ms like `op_repl_sync_wal`. Set latency
is from the intended start of an open-loop schedule (a stall is not hidden by the writer
being late). 150 s per run. The production rate is ~75 sets/s per master; 10x is 750/s.

## (a) Stalls and the longest set

| load | bound MB | stops | delays | stall s | max L0 | set p99 ms | set max ms |
|---|---|---|---|---|---|---|---|
| 750/s (10x) | 16 | 0 | 0 | 0 | 5 | 0.76 | 102 |
| | 128 | 0 | 0 | 0 | 3 | 0.77 | 148 |
| | 1024 | 0 | 0 | 0 | 3 | 0.83 | 42 |
| 5000/s | 16 | 0 | 0 | 0 | 5 | 59 | 204 |
| | 128 | 0 | 0 | 0 | 4 | 0.94 | 155 |
| | 1024 | 0 | 0 | 0 | 4 | 1.54 | 126 |
| 15000/s | 16 | 0 | 1 | 0 | 14 | 134 | 311 |
| | 64 | 0 | 0 | 0 | 6 | 103 | 309 |
| | 128 | 0 | 0 | 0 | 5 | 51 | 154 |
| | 1024 | 0 | 0 | 0 | 5 | 90 | 274 |
| unbounded, 8 writers (22-38k/s, disk saturated) | 16 | 5 (memtable) | 148 (L0) | 13.5 | 35 | 1.9 | 5193 |
| | 64 | 20 (memtable) | 0 | 26.7 | 19 | 1.5 | 5718 |
| | 128 | 14 (memtable) | 0 | 18.0 | 13 | 1.4 | 3068 |
| | 256 | 9 (memtable) | 0 | 10.4 | 14 | 1.4 | 4044 |
| | 1024 | 5 (memtable) | 0 | 7.7 | 13 | 1.4 | 3960 |

* At the 10x goal and at 20x of it, no setting stops or slows a write; the longest set
  is under 0.4 s for every bound. The 100-300 ms sets seen at 5-15k/s are in every row, with
  no stall counted: they are not RocksDB's write stall.
* The bound decides how many L0 files there are. At 16 MB L0 reached 35 of the 36 that
  stop writes under saturation (148 slowdowns); from 128 MB L0 stayed at 13-14 and there
  was no L0 slowdown. Above 128 MB nothing more is gained: every flush is the 64 MB memtable.
* Under saturation (31k sets/s, ~40x the goal; the disk is the limit: 6-7 GB of compaction
  debt) the stops are all "memtable limit": the flush cannot keep up. Neither the bound
  nor `max_background_jobs` 2 -> 6 (stops 9 -> 18, longest 8.2 s) nor `max_write_buffer_number`
  3 -> 6 (5 stops, 8.4 s) changed that, so they are left alone. L0 slowdown / stop triggers (20 / 36)
  were never reached once the bound is 128 MB or more, so they are left alone too.
* The blob GC loop with no thresholds (`blob_gc_compact_step(0, 0, 0)` back to back, 750/s)
  paused sets for 0.3-0.7 s (p99 270-380 ms) at every bound, with no stall counted
  (`SetOptions` / `CompactFiles`): a separate cause, not changed here.

## (b) Replay after kill -9 (open time)

Writers at 5k sets/s with the replication meta family holding one record (it keeps the WAL
alive until the bound flushes it); `kill -9` when the live WAL reached 95% of the bound; then
`storage_rocksdb::open()` (warm page cache). The open includes the key count, which a kill
-9 leaves without a clean-shutdown record: the clean open of the same copy took 2.0 s.

| bound MB | WAL replayed | open s |
|---|---|---|
| 16 | 17 MB | 12.7 |
| 128 | 122 MB | 16.4 |
| 256 | 244 MB | 13.9 |
| 1024 | 974 MB | 17.9 |

About 5 s per GB. The same with one 4 GB memtable (nothing flushes between): 0.5 GB 23 s,
1 GB 33 s against 14 s: about 20 s per GB, when a memtable is far larger than the default.

## (c) Disk and memory

The live WAL is at most the bound (observed 17 / 122 / 244 / 974 MB at 16 / 128 / 256 / 1024,
with the meta family pinning it; without a pin it stays at about 2 memtables, 60-130 MB).
On tmpfs it is memory. The archive (`rocksdb-wal-size-limit-mb`, TTL) is separate: 2.6-5.7 GB
in the runs, set by the copy's history, not by the bound.

## (d) WAL retention for replication

`get_updates_since` serves a position from the archive or from the live WAL; the live WAL
bound only changes where the boundary is. Measured: a follower polling the live WAL
continuously (5k sets/s, meta family pinned) averaged 20 ms per poll at 16 MB and 53-56 ms
at 128 MB, 256 MB and 1024 MB: a poll reads one WAL file from its start and a file ends with
its memtable (64 MB), so the bound beyond one memtable does not slow it. Only a memtable far
larger than the bound (one 4 GB memtable) makes a poll read the whole WAL: 0.4-0.9 ms per MB
(1.8 s at 940 MB), the reason the bound exists. Archived files are purged when a flush or
compaction runs; flushes now come with every 64 MB memtable, so at 750 sets/s the cap is
enforced every ~110 s instead of every ~27 s: the archive can stay over its cap for longer
(the RUNBOOK already budgets `walSizeLimitMb` + the bytes written between two cleanups).
The existing tests with a 1 MB bound (live WAL bounded, WAL pin across a handover, reopen)
are unchanged; a new test checks the default and that a follower is served across it.

## Default

`rocksdb-max-total-wal-size-mb`: 16 -> **256**.

* It is above 3 memtables of 64 MB (the live WAL of a full set), so the memtable decides when
  to flush and the L0 files are full memtables: at 10x writes (0.6 MB/s) a flush every ~110 s
  instead of every ~27 s, four times fewer L0 files, 130 -> 34 per hour; under saturation L0
  35 -> 14.
* 128 gets the same L0 numbers with no margin (2 x 64): it would flush early again as soon as
  the memtables are raised. 256 covers `writeBufferSizeMb` up to 85 MB with 3 buffers.
* 1024 gains nothing in L0 or stalls over 256, costs up to 1 GB of disk / tmpfs RAM and
  ~5 s of replay per GB.
* Not changed: `max_background_jobs`, `max_write_buffer_number`, the L0 triggers.

Open question for the cluster: the production stall at 75 writes/s per master was not
reproduced at 10x (no stall at 16 MB either); the likeliest source is a compaction that holds
the single compaction slot (blob GC `CompactFiles`) while the 16 MB flushes pile up in L0. The
new `l0_files`, `stall_*` and `pending_compaction_bytes` stats show that on the cluster.

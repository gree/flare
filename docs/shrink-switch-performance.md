# Performance degradation during the node reduction: measure, then reduce

Issue `flare-shrink-switch-perf` (rc82). Base: `feature/lossless-switch` 31bef618 (snapshot-carried count, f7af5297, included).
This is a plan and an analysis from the code and from the existing E2E evidence. **No production code was changed and
nothing was measured in this job** (the Pod has no cluster, no cgroup control and no production-class disk). Every number
is labelled: *measured (source)*, *derived* (arithmetic from measured numbers) or *estimate* (a model, to be replaced by
the measurement of section 3).

## 0. The case

| | before | after |
|---|---|---|
| nodes | 6 dedicated, 64 GB | 3 dedicated, 64 GB |
| flared pods | 6 (2 partitions x 3 copies), 1 per node | 6, **2 per node**, the 3 copies of a partition on 3 different nodes |
| flared memory limit | 56 GiB | **28 GiB** |
| data per copy | ~72 M keys, ~50 GB RocksDB (10 % of values are blobs) | same |
| page cache per pod | ~50 GiB (limit 56 − block cache 4 − memtables/process) | **~20 GiB** (*derived*: 28 − 4 block cache − ~0.9 write buffers at the default floor − ~3 process/compaction/blob-GC headroom) |
| data : page cache | ~1 : 1 (the whole copy is resident) | **~2.5 : 1** (at most 40 % of a copy can be resident) |
| data : block cache | 12 : 1 | 12 : 1 |
| volume | network SSD, ~195 MB/s | same per volume (**the per-node aggregate with two volumes is unknown**) |

Clients are web requests (p50 ~300 ms end to end). Flare's budget: 100 ms target, 2 s hard line per request, spec 14a for a
healthy planned operation. Reads go to the master only (`readBalance` master 100): **replicas' block caches hold nothing a
read brought in**; their page caches hold what they wrote (compaction/flush outputs, WAL) and what the follower read.

The first thing the table says: **the memory halving is not a transient.** Every other operation below costs minutes;
the page cache that falls from "everything" to "40 % at best" changes the master's steady-state disk read rate for as long
as the cluster runs. It is the item to measure first (section 3, M1) and the one a shrink can be abandoned on.

## 1. The operations, and what a client can see during each

### 1.1 Rolling restart of every pod for the memory change

The StatefulSet is `OnDelete`; the operator replaces the pods one at a time (node guard holds a delete/eviction until the
handover is done). A **replica** is deleted directly. A **master** is handed over first.

**Master handover** (`Operator/Handovers.lean`; `docs/handover-window-operator.md`, `docs/continuation-window-implementation.md`):

1. *Before V1* (the old master keeps serving, time is free): lease and fence generation, successor binding checks, **successor
   prewarm** (`docs/successor-prewarm.md`: `prewarm start 0 60000`, 50 MB/s, at most 60 s, V1 waits for it; never evicts: reads
   only into free memory less a 256 MB floor), gates of the history continuation decided in advance.
2. *The window* (V1 published, old master demoted … V2 published and confirmed): fence report, re-validation, seal on the
   successor and on the replicas, V2 commit, V2 publish. A request that finds no master in the map waits up to
   `_master_wait_ms` (20 s) for the next map and is then decided again: **it waits, it does not fail**. The wait is (window
   length − arrival offset). Number of requests affected ≈ request rate x window.
3. *After V2:* the new master serves from **its own cold caches** (block cache empty, page cache = what a replica holds).
   The old master is demoted to a replica and restarted (below).

What a client sees: ≤ window per request in the window (measured 120–420 ms in kind, healthy; one 5.4 s outlier in an
earlier run before the window work, with ~5 s untimed; the bound the E2E enforces for healthy continuation is 2 s),
**then a cold-cache period on the new master** (the larger effect, 1.2). Connections: the preStop drain keeps a request from
reaching a stopped pod; a client that connects to a stopped pod gets `connection refused` (measured 63–79 refused in the
0.6–2 s of a plain SIGTERM without the drain, `switch-latency-analysis.md` §4; not representative of the operator's path).

**Restart of the pod** (master after handover, or a replica), what happens in the new process:

* *Open:* WAL replay (≈ 5 s per GB of live WAL, measured, `rocksdb-write-stall.md` (b); the WAL bound is 256 MB, so ≈ 1.3 s
  if full; ~14 s after a `kill -9` including the count) and the **durable key count**.
* *Durable key count* (`design-durable-key-count.md`, `durable-key-count-s2.md`): on a pod that is armed and shut down
  cleanly the count comes from the counter record: **0.296 s** at 65 M keys, cold page cache (measured, local NVMe), against
  **64.6 s** for the full scan on the same database there and **564–591 s at 47 GB on the production volume** (measured
  in production, `design-rebuild-key-scans.md` §1). The scan does **one blob read per key**: it reads the whole copy
  through the page cache of that pod. A pod that is not armed, or whose last shutdown was not clean (kill -9, OOM kill), scans.
  **A memory limit cut to 28 GiB makes an OOM kill during the change more likely, and an OOM kill means a scan.**
* *Catch-up:* WAL follow from the cursor when the master still retains the history (continuation), else a snapshot rebuild
  (1.3). Replicas that stay in the partition keep their history after a master change (history continuation): no rebuild.
* *Compaction after reopen:* a reopened DB runs the compactions that were pending, and the blob-GC passes (operator-driven
  `blob_gc_compact_step`: `CompactFiles` of 0.1–0.7 s per step plus 2 `SetOptions` per pass) restart. On a replica this competes
  only with its own apply; **on the master** it competes with reads for the volume. `SetOptions` rewrites the OPTIONS file
  and stops sets: ~200 ms max where an fsync takes 100 ms (measured, `rocksdb-write-stall.md`; under 2 s, over 100 ms).
  Sets only; reads are not on that lock.
* *Page cache of the restarted pod:* the files are the same, so pages the previous cgroup charged may still be resident on
  the node and are found again by the new process (*not measured here; kernel behaviour to confirm in M3*). With the memory
  limit lowered they are reclaimed down to the new limit.

### 1.2 Cold successor after a handover (the credible mechanism of production degradation)

Measured locally (`switch-latency-analysis.md` §2, `successor-prewarm.md`): the successor's disk reads after the switch went
from 12–43 MB/s warm to 140–295 MB/s cold; on the production disk (195 MB/s) that is the whole device; the issue's earlier
switch made 71 of 176 requests wait 3–11 s (window 10.9 s plus this). Prewarm (read the successor's SST/blob files at
50 MB/s for ≤ 60 s) cut the post-switch disk read in the 60 s after the switch from 0.86–1.25 GB to 0.34 GB (2 GB budget) and
0 (all data) on a 7.3 GB copy; **no latency effect was visible on that local NVMe**, so the production effect is an *estimate*
(`successor-prewarm.md`, "Model for a 195 MB/s disk"). Limits that matter here:

* Coverage: 60 s x 50 MB/s = **3 GB of ~20 GiB page cache (15 %)**, in LSM order (L0 newest first, then levels, then blob
  files), not by hotness. With a hot set scattered over every file the benefit is proportional to coverage.
* Budget: prewarm never evicts. After the memory halving the page cache of a running replica is mostly full with the pages
  it wrote, so *free memory above the floor may be small and the run ends `aborted/memory`* (a `FlarePrewarmNotWarmed` /
  `FlarePrewarmPartial` Event; `flare_operator_prewarm_total{result,reason}`). Check these first in M2.
* The block cache is not warmed: a block-cache miss that hits the page cache costs a copy and a decompress, not an I/O.

### 1.3 Cordon move of the pods off the 3 nodes (and the replica rebuild)

Per pod (`docs/spec.md`, "A cordoned node is moved off proactively"; `docs/RUNBOOK.md#cordon-move`):

1. A master is first handed over (1.1). If the removal set is chosen well, **no cordon move has to move a master** (4.4, 5).
2. The pod is made a proxy and its serving label is removed; it is deleted when it has no connection (forwarding connections
   close ~30 s after it became a proxy; an idle client connection holds the release up to the client idle timeout, 600 s by
   default; held after 120 s, stuck after 1800 s). **The partition has one copy fewer from here to the end of the move** (it is
   a copy that serves nothing). `minCopies` (default 3) is checked before the move starts, so a move never starts with fewer
   than 3 real copies; the plan is per pod.
3. The pod is recreated on another node:
   * **keep** (the claim is reused on a node that can run it): the volume detaches and reattaches in the same zone
     (*the time is not measured; assume minutes*), the pod starts, opens (1.1), and follows the WAL from its cursor if the
     master still retains the history, else it is rebuilt (below). Its page cache on the new node is **cold** for the whole
     50 GB; as a replica that is invisible to clients; it matters only if the pod becomes master.
   * **reseed** (a dynamically provisioned claim is re-provisioned; the old disk is released only after the new copy was
     checked): a new empty volume, then a **snapshot rebuild**: 3.5 min for 15.9 M items in an earlier test cluster
     (`spec.md`, ~4.4 M items/min), **13–30 min for 47 GB in production** (`switch-latency-analysis.md` §3).
4. Once synced, the serving label returns.

**Snapshot rebuild** (`op_repl_snapshot.cc`, `snapshot_reader.*`, `docs/snapshot-read-throttle.md`, `docs/design-rebuild-key-scans.md`):

* **The source is always the master** of the partition (`switch-latency-analysis.md` §3 item 1; to be re-checked in the code
  before relying on it). The rebuild therefore reads 50 GB from the volume that serves the partition's reads.
* The sender reads each file twice (CRC pass, stream pass); both are now charged to the one limiter, with
  `POSIX_FADV_SEQUENTIAL` and `DONTNEED` on the pages that were not resident. The limit is
  `min(rocksdb-snapshot-bwlimit, receiver's request)`, flared default 32 MB/s. **The production deployment value (2 Gbps,
  262144 KB/s) is above the disk (195 MB/s): with the limiter on both passes it limits nothing the disk does not already
  limit.** The old unbounded CRC pass is gone, but at that value the stream can still take the whole device.
* Time: ≈ 2 x size ÷ limit (*derived*; the sender reads each file twice, both passes on the limiter): 50 GB at 32 MB/s ≈
  52 min, at 50 MB/s ≈ 33 min. The measured production 13–30 min for 47 GB corresponds to a transfer of 47 GB ÷ (13–30 min)
  ≈ 26–60 MB/s and, with the two passes, a **disk read on the sender of 2 x 47 GB ÷ (13–30 min) ≈ 52–120 MB/s, i.e. about
  27–62 % of the 195 MB/s disk** — a large share of the master's read capacity, not all of it, next to its client reads.
* The serve forces a memtable flush at checkpoint creation (a write burst at the start) and pins file deletions for the whole
  transfer (the volume grows with compaction meanwhile; needs headroom, *not measured*).
* The receiver's full key scan is skipped when the snapshot carries the count and the checkpoint's counter agrees
  (f7af5297, the standby and in-cluster rebuild): the receiver no longer spends 570 s of disk reading after the swap, **when
  the master keeps the durable counter**. Otherwise the scan stays (1 scan when the sealed record is valid, ≤ 3 in the
  worst case, `design-rebuild-key-scans.md`).
* A rebuild's effect on the master's latency is the *least measured* item (section 2).

### 1.4 Afterwards: smaller page caches

After the shrink each pod has ≤ 20 GiB of page cache over 50 GB of data and shares a node (and possibly a per-node disk and
network cap) with another pod. This is the steady state of 0: more block-cache misses that miss the page cache too, on the
master's volume, every second. Nothing in the E2E suites runs in this regime (they run on tmpfs, NFS or small local volumes).

### 1.5 Operations that are not in the shrink but run during it

Blob GC compaction (above), the WAL-bound flush (every 256 MB of WAL, `rocksdb-write-stall.md`: 0 stalls at 750 sets/s,
max set 42–148 ms), the lease keeper (3 s), checkpoint/backup jobs (if scheduled: should be paused for the shrink).

## 2. What the existing evidence measures, and what it does not

| evidence | what it measures | recorded numbers | where |
|---|---|---|---|
| `node-ops-switch*` (delete, rolling, rollboth, drain, helm-upgrade, cordon master/replica; tmpfs / nfs / zone variants; continuation delete/cordon) | the handover window per switch; 0 write errors, 0 acknowledged writes missing | window 120–420 ms (one 1032 ms; one 5436 ms before the window fixes); healthy continuation windows held to ≤ 2 s and must show the fast-path line | `handover-window-operator.md`, `continuation-window-implementation.md` §4 |
| `handover-window-*` | window sequence, rollback, lease keeper, fence | as above | `handover-window*.md`, `window-api-reduction.md` |
| `history-continuation-handover-load*` (load, delayed, restart, expired, dropped, V2 crash) | a handover under write/read load; replicas continue without rebuild; window bound | healthy: ≤ 2 s; the fault cases keep the older 20 s class | `design-continuation-window-2s.md`, `window-api-reduction.md` |
| cordon suites (`…-cordon-master`, `-replica`, tmpfs/nfs/zone) | the move's phases, connection release, keep/reseed | a move of a copy took ~3.5 min for 15.9 M items in a test cluster | `spec.md`, `RUNBOOK.md#cordon-move` |
| `scripts/switch_latency_local` (local pair, 6–4 M keys, 7 GB, cache-starved runs) | disk reads after a switch, rebuild time vs limit, prewarm effect | successor reads 12–43 → 140–295 MB/s; rebuild 150–400 s at 6.3 GB; prewarm −68…−100 % reads; **no latency change on local NVMe** (p99 1.7–4.2 ms both) | `switch-latency-analysis.md`, `successor-prewarm.md`, `docs/reports/` |
| `snapshot_reader` benchmark | sender disk read vs limit | peak = limit (was 400 MB/s CRC pass) | `snapshot-read-throttle.md` |
| `write_stall_bench` (5 M x 650 B, 64 MB block cache) | write stalls vs WAL bound, replay time, blob-GC pauses | 0 stalls at ≤ 15k sets/s; max set 42–311 ms; replay ~5 s/GB; `SetOptions` stop ≈ 200 ms on a 100 ms-fsync disk | `rocksdb-write-stall.md` |
| `durable_count_s2_cold_open` (65 M keys, 59.5 GB, cold, after kill -9) | open with counter vs scan | 0.296 s vs 64.6 s (production scan 564–591 s) | `durable-key-count-s2.md` |
| E2E checks of the snapshot-carried count | the receiver skips the scan when the master keeps the counter | pass/fail checks, no timing at scale | f7af5297 |

**Not measured at this data size and disk, and needed before the shrink:**

1. **Cold page cache on a 50 GB copy** with the production disk: the local runs were on NVMe where cold reads cost < 1 ms; no
   run produced a latency change. Every production-latency figure above is an estimate.
2. **A snapshot rebuild's effect on the master's client latency**: only the disk-read volume was measured (R1–R5), on NVMe,
   and before the limiter covered the CRC pass.
3. **The memory halving**: no run lowers the page cache of a copy whose data does not fit; the steady-state hit rate and
   disk read rate at 20 GiB/50 GB are unknown.
4. Volume detach/reattach time and the node-level (two-volume) throughput cap.
5. Client latency (not only the window) *during* the cordon-move phases and the blob-GC passes after a reopen.
6. Whether prewarm gets any budget on a successor whose page cache is full after the memory change.
7. The hot-set size of the production read stream (decides everything in section 4): not readable from existing telemetry; M1 gives a miss proxy, the scaled test the hit ratio at the same ratio, M4 (approved, after a release) the value itself.

## 3. The measurement plan (before production)

### 3.1 What to measure first, on production, read only (no change)

Only reads of metrics, stats, Events and logs that already exist. Nothing is created, restarted or loaded. M0, which needs
a volume and a load, is in 3.1b, not here.

| id | measurement | how | why |
|---|---|---|---|
| M1 | the master's current read profile from what is already collected: disk read MB/s and IOPS of the data device (`node_disk_read_bytes_total`, `node_disk_reads_completed_total`), I/O wait, the page cache the pod holds (`container_memory_cache` against the limit), requests/s and bytes per request (flared stats `cmd_get`, `get_hits`, `bytes_written`), and the **miss proxy**: device read bytes per client read = rate(`node_disk_read_bytes_total` of the data device) ÷ rate(`cmd_get`) | Prometheus over a week incl. peak; read-only queries, no new collection, no key names | a miss proxy that stays flat while the cache shrinks says the hot set fits; it is not a hit ratio |
| M2 | prewarm outcomes of the last handovers | `flare_operator_prewarm_total`, Events, operator log `PREWARM RESULT` | whether 1.2's budget exists at all |
| M3 | `live_count` armed on every pod; `rocksdb_live_wal_bytes`; retained WAL window in minutes | flared stats | decides scan vs counter, catch-up vs rebuild |

### 3.1b A measurement that creates something (explicit user approval first)

| id | measurement | how | why |
|---|---|---|---|
| M0 | the volume's real limits: sequential MB/s, random 4–16 KB IOPS and latency at queue depth 1/8/32, **and the same with two volumes of one node loaded at once** | `fio` on scratch volumes of the same class on a node of the same type **that holds no production data and is outside the production node pool** (a temporary node, or a node of a test pool) | every model below uses 195 MB/s; IOPS decide random faults |

Gate for M0: the user approves the creation and its cost (the temporary node and the volumes, how long they live, who
deletes them). It never runs on a node that holds a flare pod or another production workload, and never on a data volume:
the load must not reach the production volumes, the node's network or the cluster's shared disk throughput. The volumes
and the node are deleted after the run, and their deletion is checked.

What M1 does **not** give, and why: flared exports no block-cache counters and no key-access record, and the node's
`pgmajfault` counts page faults of every process on the node (and file reads through `read(2)` fault nothing — RocksDB reads
SST and blob files with `pread`), so neither a page-cache hit ratio nor a hot-set size can be read from existing telemetry.
They are defined here and measured only where the measurement is allowed:

* **Page-cache hit ratio** (per pod, per 10 s): hit = 1 − *device bytes* ÷ *file bytes*, where *file bytes* = the bytes flared
  asked the file system for (RocksDB statistics: SST block reads that missed the block cache x their block size, plus blob file
  bytes read) and *device bytes* = the bytes the pod's cgroup read from the device (`io.stat` `rbytes` of the data device).
  Both counters must come from the same pod and the same interval. Readahead makes *device bytes* larger than the misses;
  the ratio is therefore a lower bound, and it is compared only between runs with the same readahead setting.
* **Hot-set size** (per hour): the number of distinct keys read in the hour and the sum of their stored sizes, from a key-access
  sample that records a keyed hash of the key (never the key), its size and the time, at 1 in N requests.

Both need something that does not exist in production today (RocksDB statistics exported by flared, and the key-access
sampler). They are measured **in the scaled test and the rehearsal only** (3.2, 3.3), where the build carries them. In
production they are measured only as **M4**, after a release that carries them, with its own approval:

| id | measurement | how | gate |
|---|---|---|---|
| M4 | page-cache hit ratio and hot-set size of the production read stream | the two definitions above; the sampler at 1 in 100 for one hour on one master, then off | user approval of the release that carries the counters and the sampler, of the master, the hour and N; the sampler's CPU and memory cost measured in the scaled test first (≤ 1 % CPU, bounded memory); nothing identifying leaves the pod (hashes with a per-run key, sizes and times only) |

Until M4 exists, the decision of 1.4 uses M1's miss proxy and the scaled test's hit ratio at the same cache-to-data ratio.

### 3.2 A scaled test: same ratios, a quarter to a tenth of the size

Kind (or any single machine) cannot hold 50 GB per copy for 3+ copies. Scale **every extensive quantity by the same factor f**
(f = 1/10 is enough to hold 6 copies in 30 GB and rebuild in minutes), keep the ratios, and compare time in units of
"data ÷ disk bandwidth":

| quantity | production | scaled (f = 1/10) | how it is enforced |
|---|---|---|---|
| keys / data per copy | 72 M / 50 GB | 7.2 M / 5 GB, same value mix (90 % 100 B, 10 % ~6 KB blobs) and key-access skew from M1 | bulk fill (a fill of 65 M keys took > 1 h on the benchmark box; 7 M takes minutes) |
| block cache | 4 GiB | 400 MiB | flared setting |
| pod memory limit | 28 GiB (after) / 56 GiB (before) | 2.8 GiB / 5.6 GiB, page cache ≈ 2 GiB / 5 GiB | **real container memory limit** (page cache is charged to it); node cgroup v2 |
| disk | 195 MB/s, IOPS from M0 | 19.5 MB/s, IOPS x f | `io.max` (rbps/wbps/riops/wiops) on the data volume's block device, per pod |
| snapshot limit | 50 MB/s proposed | 5 MB/s | flared / CR value |
| request rate per master | from M1 | x f, **same read/write mix, same key skew** | load generator |
| clients | a new connection per request, through a load balancer stand-in to a random node (forwarding), as `scripts/switch_latency_local/sw.py` | same | |

Why f can be used: the time constants (cache fill, rebuild, prewarm) are data ÷ bandwidth, so they stay the same; the load
per IOPS stays the same. What does *not* scale: CPU, the kernel's readahead and fault costs, per-operation fixed costs (the
handover window, kubectl calls ~0.2–0.4 s each, volume attach). Those are measured by the E2E suites at their real size, so
the scaled test takes only the I/O-bound parts. **Keep the real CPU per request.**

The scaled test needs a block-device cgroup: it cannot run inside a Pod without `io.max` access. Run it on a dev machine or a
node pool with privileged access. If `io.max` is unavailable, use a loop device on a throttled device, or dm-delay.

### 3.3 The full-size rehearsal (the one that decides)

Only a dedicated environment holds a full copy on the real disk class. **Recommended: a rehearsal cluster of the production
shape, 6 dedicated-pool nodes of the same type and the same volume class, with data restored from a production backup**
(`docs/BACKUP_RESTORE.md`) **or a replica-cluster seed**, 2 partitions x 3 copies, the same CR values (memory, block cache,
history continuation, snapshot limit, WAL bound), a load generator replaying the M1 profile (real key skew, request mix,
rate). The rehearsal runs the real shrink sequence of section 5. It is the only way to see cold 50 GB page caches, a 50 GB
rebuild next to client traffic, a volume move and the 2-pods-per-node disk/network sharing.

**If the rehearsal is not possible, no experiment runs on production by default.** E1 on the current production nodes is a
change (a CR memory limit and pod restarts), with service impact, cost and data-protection risk, and runs only with the
user's explicit approval of each of these gates:

* **scope and window:** one named partition, a named time window outside the peak, the operator on duty;
* **data protection:** a backup of that partition taken just before and **verified restorable** (a restore of it into a
  scratch cluster succeeded and its counts match), or an external copy that is following with lag near 0 — not merely
  "backups are configured";
* **rollback, concrete:** the CR change that restores the previous memory limit, applied the same way (replicas first, a
  master after its handover), with its expected duration; and the stop lines of 3.6 that trigger it;
* **stop:** any stop line of 3.6, an alert, or a request missing its 2 s line ends the experiment and starts the rollback.

An approved production E1 covers **E1 only** (memory halving in steady state). It does not test a cordon move, a reseed or a
rebuild (E3–E7): those are tested only in the scaled test (3.2) or the rehearsal, and a production E1 never replaces them. The
one gate before any node is removed is in section 5, step 0.

### 3.4 Experiments (each one operation at a time, time-matched control)

| id | experiment | procedure | records |
|---|---|---|---|
| E0 | **control**: load only, no operation, same duration as the longest run | steady load 30 min before and the same after each run | the reference for every comparison |
| E1 | memory halving, steady state | one partition, restart its three pods at the new limit, soak 6 h at peak-like load (scaled test: 1 h). In the scaled test or the rehearsal; on production only with the approval and gates of 3.3 | master disk read MB/s, I/O wait, page-cache hit, p50/p99/max per 10 min vs E0 |
| E2 | master handover with a **cold** successor (no prewarm), with prewarm 50 MB/s x 60 s, with an earlier/longer prewarm (e.g. 100 MB/s x 10 min before V1) | the operator's handover under E0 load, on a restarted successor | window, per-request latency per 10 s for 10 min after V2, new master's disk reads |
| E3 | pod restart (replica) with counter armed and with the scan (not armed / killed) | delete a replica; then SIGKILL one | open time, time to synced, disk reads of that pod, latency of the partition's master (it should not move) |
| E4 | keep move of a replica (volume reattach) | cordon its node | time per phase (proxy, release, attach, open, catch-up), cold-cache period, master latency |
| E5 | reseed or rebuild of a replica from the master at the planned limit (50 MB/s), at 25 % and at 100 % of the disk | delete the volume of a replica | rebuild time, master read latency per 10 s during, master disk read, retained-WAL growth, disk growth from the pinned files |
| E6 | E5 with a master handover started in the middle (the operator may refuse; record what it does) and with blob GC on | | whether the rebuild restarts; the latency spike |
| E7 | the full sequence of section 5, once, as a rehearsal | | the same series over the whole sequence |

Repeat each at least 3 times at the full-size rehearsal (5 at the scaled one); report every run, not a mean of means.

### 3.5 Metrics

Client side (a load generator that logs every request with its start time, as `sw.py` does, an *open-loop* schedule so that a
stall is not hidden by the generator being late): per **operation segment** (before / during / after, 10 s buckets):
count, errors (separately), p50, p90, p99, p99.9, **max**, the number of requests over 100 ms and over 2 s.

Server side, sampled every 1 s on the master and the rebuild source/target nodes: disk read and write MB/s and IOPS, I/O wait
and device queue depth/latency (`iostat -x`), the page-cache hit ratio as defined in 3.1 (file bytes vs the cgroup's device
bytes), the M1 miss proxy, flared CPU,
`rocksdb_write_stopped`, `rocksdb_write_stall_micros_total`, `rocksdb_pending_compaction_bytes`,
`rocksdb_running_compactions`, the blob-GC counters, `rocksdb_live_wal_bytes`, snapshot bytes served, prewarm stats,
`curr_connections`, node memory (cgroup `memory.current`, `memory.stat` file/anon, `memory.events` for `high`/`oom_kill`), the
operator's `WINDOW TIMING` and `PREWARM RESULT` lines.

### 3.6 Pass lines and comparison with the control

* **Hard:** 0 errors; 0 acknowledged writes missing; **no request over 2 s** at any time, except that a request in the
  handover window may wait the window, which the E2E bounds at 2 s (so ≤ 2 s total); ≤ 1 handover window per partition at a
  time.
* **Target:** p99 ≤ 100 ms per 10 s bucket in every segment, and not above the E0 control p99 of the same hour by more than
  max(50 %, 20 ms); the number of requests over 100 ms in a segment ≤ 1 % of that segment's requests.
* **Watch (decides whether the next step may start):** the master's disk read ≤ 60 % of the measured read capacity (M0),
  I/O wait ≤ 20 %, queue depth stable (a growing queue is the signal that the requests will go over 2 s), the page-cache hit ratio (3.1; in
  production, where it is not measured, the M1 miss proxy) not falling / not rising after 10 minutes.
* The comparison: the same operation segment against (a) the run's own pre-operation 30 min and (b) E0 at the same
  time of day. Between-run differences below the E0 spread are noise (on a shared host the local runs' pre-switch p99 ranged
  0.7–20 ms with no change in the setup).
* The scaled test's pass criterion is the **shape** (queue grows or not, disk read ÷ capacity, ratio of segment p99 to
  control), not the absolute milliseconds, which are not comparable to production (CPU and kernel costs do not scale).

## 4. Likely degradations, ranked, with the fix to try and its cost

Rank = probability x size of the client-visible effect x how long it lasts. *Estimates marked as such.*

| # | degradation | why (code / evidence) | fix to try | cost / risk |
|---|---|---|---|---|
| 1 | **The master's steady-state read stream misses more after the memory halving** | page cache 50 → ~20 GiB over 50 GB (0, 1.4); no evidence at this ratio | (a) measure first (E1) in the rehearsal, or — only with the user's approval and the gates of 3.3 — on the **current 6 nodes**, one partition at a time, where it is cheap to revert; (b) if the hot set > page cache: more of the 28 GiB to cache (smaller memtables/headroom, check the block-cache vs page-cache split: the page cache holds compressed blocks, so it holds more keys per byte than the block cache), or keep the memory and drop the node count less aggressively (the decision is the user's) | a CR value; (b) is a capacity decision; the risk is finding out after the nodes are gone, hence the order in 5 |
| 2 | **Cold successor after every master handover** (2 partitions x (1–2) handovers) | replicas' caches hold only their own writes; measured 140–295 MB/s cold vs 12–43 warm locally; the whole 195 MB/s disk on production (estimate) | (a) start the prewarm **earlier and larger** than the operator's 60 s/50 MB/s (the op can be sent any time; the successor's disk is idle): e.g. 100 MB/s x 10 min = 6 GB, before the handover is requested; (b) hot-key replay (option C of `successor-prewarm.md`): warms a block per hot key, block cache included, and reaches the hot set regardless of its position in the files; (c) hand over to the replica that has the **largest** warm cache (a not-yet-reduced pod has 56 GiB of cache: during the roll, hand over to those) | (a) operator timing change or a manual `prewarm start`, no new protocol; disk on an idle replica; (b) new code (hot-key log on the master, replay op), a cost on the read path we are protecting |
| 3 | **A snapshot rebuild reads 50 GB from the master that serves the reads** (reseed, or a keep move whose WAL is gone) | source = master; limit above disk in production; forced flush + pinned files; 33–52 min at 50–32 MB/s | (a) set `snapshotBwlimit` to ≈ 25 % of the disk (≈ 50 MB/s) **before** the shrink (the limiter now bounds both reads); (b) one rebuild at a time and only when the master's load is at its low; (c) retain the WAL long enough that a keep move does not need a rebuild (4.5); (d) rate-limit adaptively on the master's I/O wait (new code) | (a) a CR value, 2x slower rebuild (a copy is missing for ~33 min: **an availability, not a latency cost**); (d) code |
| 4 | **A master (or its rebuild source) is moved at the same time as a rebuild/another move** | the source is the master: handing it over mid-rebuild changes the source and pushes cold-cache reads onto the new master while the rebuild also reads; two moves in one partition leave 1 copy | never start a handover or roll of a partition's master while a rebuild of that partition is running; at most one pod of a partition and one cordoned node in flight (`minCopies` 3 already refuses a second move of the partition); choose the removal set so cordon moves move no master (5) | ordering only |
| 5 | **A moved volume cold on the new node, and WAL catch-up beyond the retained history becoming a rebuild (#3)** | keep move: reattach (minutes, not measured) then WAL follow from the cursor; page cache cold for 50 GB | raise the WAL retention (`walSizeLimitMb`, `walTtlSeconds`) for the shrink: at ~75 sets/s per master x ~1 KB ≈ 75 KB/s (estimate), 256 MB ≈ 55 min, so a 10 min attach needs no rebuild; do not make a master from a pod that has just moved until it has been prewarmed; **prewarm the moved pod after it is synced** (it serves nothing, so its disk is free) | a CR value; disk for the archive |
| 6 | **Blob-GC passes and compaction after a reopen on the master** | CompactFiles 0.1–0.7 s per step on the master's volume; `SetOptions` stops sets ~200 ms on a slow-fsync disk | pause the blob-GC loop during the shrink on the master and on the rebuild source (disk growth is the price: check free space first); schedule the passes for the low-traffic window afterwards | needs a switch in the operator/flared config (check which exists: `rocksdb-blob-gc`); disk headroom |
| 7 | **Key-count scan after a restart that was not clean** (570 s of reading every blob of the copy through the page cache of that pod, on production) | counter record or scan (0.3 s vs 570 s) | verify `live_count` is armed and exact on every pod before the first restart (M3); restart gracefully (the clean-shutdown record); keep the memory limit change from causing OOM kills (raise the limit gradually if the first replica shows `oom_kill`); the snapshot-carried count removes the scan after a rebuild when the master keeps the counter | none if armed; arming is the operator's gated step (non-masters first) |
| 8 | **Two pods per node share the node's disk/network caps and CPU; a node holding two masters doubles the read stream per VM** | per-VM aggregate caps are unknown (M0); node-aware placement is a *preference*, never repairs | check M0 with two loaded volumes; put the 2 masters on **different** nodes (`PlacementSpread`, `FlarePlacementNotSpread`); reserve CPU for the pod that is a rebuild receiver | a placement decision before the moves |
| 9 | The window itself (120–420 ms in kind, bound 2 s) | few requests (rate x window) | none first; the remaining ms are the V2 publish and the V1 publish; see `handover-window-operator.md` | low priority: affects ≤ a few requests per handover |
| 10 | Connections: refused connections for a client that reaches a stopped pod; a client's idle connection holding a cordon move (600 s) | preStop drain; `clientIdleTimeoutSeconds` | confirm the drain is on in the production chart; `clientIdleTimeoutSeconds` shortened for the shrink only if the moves are held | per-client closing of idle connections |

What was ruled out as a first suspect: the write path (0 stalls at 20x the goal rate and 750 sets/s per master with the WAL
bound at 256 MB; set max 42–311 ms), the lease/API chatter (kept out of the window by the lease keeper), and a quorum or
fencing cost (the window is bounded and rarely hit).

## 5. The safe order of the shrink

Principle: **do the reversible, informative steps first; take nodes away last; let one thing run at a time; start the next only
when the previous one has passed its watch lines (3.6).**

**Step 0: before anything moves.**
M0–M3 done; `live_count` armed and exact on every pod; `snapshotBwlimit` ≈ 25 % of the disk; WAL retention raised; a backup taken
(`BACKUP_RESTORE.md`), scheduled backups paused; the prewarm Events visible; `PlacementSpread` true.
**The gate (one rule) before step 1 and before any node is removed:** E1–E7 have passed in the scaled test (3.2), **and** E1 at
full size has passed either in the full-size rehearsal (3.3) or — only if no rehearsal is possible — as the user-approved
production E1 with the gates of 3.3. The production E1 replaces E1 only, never E2–E7 (cordon move, reseed, rebuild); if the
scaled E2–E7 have not passed, no node is removed. Choose the **removal set** (the 3 nodes to remove) so that: they hold **no master**
(or the masters are handed over by an ordinary roll in step 2, not by cordon moves); no partition loses more than one copy at a
time and each partition keeps its master and ≥ 2 copies on the staying nodes at any moment; after the move the 3 copies of every
partition are on 3 different nodes and the 2 masters are on different nodes. If the production layout does not allow this (e.g.
all copies of one partition are on the removal set), re-plan with the user before step 1.

**Step 1: memory halving on the current 6 nodes, replicas first, one pod at a time** (the only step that changes the
steady state, and fully reversible while the nodes exist). A replica is deleted (no handover); wait for synced, `live_count`
exact, lag 0, and the cache warm-up (prewarm it by hand after it is synced). Start with the **staying** pods (they must be at
28 GiB before the moved pods land on their nodes: a 56 GiB pod and a 28 GiB pod do not fit 64 GB; *check the pods' requests*). The
pods on removal nodes need no restart: they will be recreated at 28 GiB by their move.

**Step 2: the masters of the staying pods, one partition at a time.** Hand over to a replica that is already at 28 GiB on a staying
node (prewarmed earlier and longer than 60 s, 4 #2 a), then restart the old master as a replica. Soak at peak-like load for
at least a business cycle (a day at the full size, one hour scaled): **gate G1**: the master's disk read ≤ 60 % of the disk, p99 per
10 min within the lines, no queue growth. **If G1 fails, stop: the cluster still has 6 nodes; revert the memory** (the reversible
point). Do the second partition only after G1 for the first.

**Step 3: the cordon moves, one node at a time, replicas only.** For each node of the removal set: cordon it; the pod (a replica) is made a
proxy, released, recreated on its destination (keep, or reseed); wait for synced and prewarmed; **gate G2** per move: master latency
during the move within the lines, `live_count` exact, no rebuild still running, retained WAL did not run out. Do not cordon the next
node until G2. Prefer *keep* (volume reattach) over reseed; a reseed runs at the limit of step 0 and **not while another
partition's rebuild or handover is in progress**, and outside the business peak.

**Step 4: remove the empty nodes** once all moved pods are Ready and synced and the cluster has been through a day at the new layout.

**Order within the master handovers (4 #2, 4 #4):** never roll or hand over a master while a rebuild whose source it is runs; never two
masters at once; after a master handover wait for the new master's disk read to fall back (E2's watch line) before the next operation
on that partition. Order of the two partitions: the one with the lower traffic first.

**Stop lines** (stop the sequence, do not continue, tell the user): any request over 2 s; a growing device queue on a master; a
`oom_kill`; a `live_count` scan on a master's volume; a rebuild that does not finish in 2x the predicted time; `PlacementSpread` false
for a pair that cannot be repaired.

## 6. What is left, and the first thing to do

* The measurement plan above is the work product of this issue; none of it has been run. **First: M1–M3 on production (read
  only, 3.1) and the scaled test (3.2).** M0 (3.1b) and E1 on production (3.3) are changes and wait for the user's approval of
  their gates; the rehearsal is preferred to E1 on production. Their result decides whether anything in 4 #2–#8 is worth building or the node
  count is the issue (4 #1).
* Code that may follow, in the order of expected effect: an earlier/larger prewarm of the successor (operator timing), hot-key
  replay, a rebuild limiter that follows the master's I/O wait, a blob-GC pause switch. None is written; each needs the measurement of
  the row it fixes first.
* Checks of the code worth doing before the rehearsal: that a rebuild's source is always the master (`op_repl_snapshot.cc`,
  `cluster.cc`), what a master handover does to a running rebuild, and that a StatefulSet's requests (not only limits) are lowered
  in the memory change.

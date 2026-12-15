# What degrades web requests around a master switch (beyond the window)

Issue `flare-switch-web-latency`. Base: `fix/handover-window-s4-2` e2134b85 (PR #233; window 120–420 ms in kind).
Production reference (from the issue): on-disk, 47 GB per copy, page cache about 50 GiB, PHP clients that open one
connection per request through a LoadBalancer; the previous switch (window 10.9 s) made 71 of 176 requests wait 3–11 s.

**Read this first: what was and was not measured.** There is no kind, no container runtime and no cgroup control
in the session's Pod, so the operator's ordered handover (the window itself) was **not re-measured**. Everything about
the window below comes from the existing measurements in `docs/handover-window-operator.md` and from the code.
The rest was measured on a local two-node flared pair (below). That setup has a fast NVMe shared with other jobs, so it
**cannot reproduce the production disk (195 MB/s)**: on it, no factor produced a visible degradation above the noise.
What the measurements do give: the rebuild duration and its dependence on the bandwidth limit, the disk-read volume of
the successor, and a structural finding in the snapshot sender (section 3). Per-factor production p99 values are
**estimates from a model**, marked as such.

## 0. Measurement setup (local)

`scripts/switch_latency_local/sw.py` (harness), `an.py`/`sum.py` (analysis), `runall.sh` (the six runs). Raw run
metadata: `docs/reports/switch-latency-2026-12-12/*.json`, summary: `summary.txt`.

* flarei + flared A (master) + flared B (slave), RocksDB on disk, 6 M keys × 1000 B random values (6.3 GB per copy),
  RocksDB block cache 64 MB, WAL follow on (same flags as `scripts/follow_local_pair.py`).
* Load: 8 threads, closed loop, **a new connection per request to a random one of the two nodes** (LB stand-in; a
  non-master forwards to the master), 90 % get / 10 % set, 90 % of reads on a hot 5 % of the keys. Per-request latency
  to CSV. 60 s warm-up, 60 s before the switch, 420 s after. Errored requests (connection refused) are counted
  separately and are not in the percentiles.
* "Cache-starved" runs (R1–R5): a thread drops the page cache of both data directories every 0.5 s
  (`posix_fadvise(DONTNEED)`), so every block-cache miss goes to the device, as when data ≫ cache. R0 does not
  (warm page cache) and is the control.
* Switch: SIGTERM to A (flared tells the index server, B is promoted), A restarted and registered as slave: A then
  rebuilds from B by a **staged snapshot rebuild** (the same code path as the operator's old-master rebuild). This is a
  flarei switch, **not** the operator's window sequence; it is used only to get "B is the new master, A rebuilds from
  B, B's caches are cold".
* Caveat: the host is shared. The pre-switch p99 of the six runs ranges from 0.7 ms (R0, R5) to 20 ms (R4) with no
  change in the setup. Only a run's own pre-switch segment is a valid control; between-run differences of that size
  are noise.

## 1. The window itself and the requests waiting in it (W)

From the existing E2E measurements (`handover-window-operator.md`): window 120–420 ms in kind; the timed steps of
the one slow window of E2E 48906389006 were fence 9 ms, seal 27 ms, sealing 54 ms, V2 commit 0 ms, V2 publish 288 ms.
The V1 publish and the per-target answers were untimed there (timing was added afterwards).

What a request does in the window (code): both writes (`cluster.cc` ~2391, `master_wait_begin`) and reads
(`cluster.cc` 1501) that find no master in the map wait up to `_master_wait_ms` (20 s) for the next map and are then
decided again. So **every request that arrives in the window waits (window length − its arrival offset)**, and none
fails. Number affected ≈ request rate × W. With W = 0.12–0.42 s and the production rate implied by the old data
(176 requests in 10.9 s ≈ 16 req/s) that is 2–7 requests, each delayed ≤ W; p99 over a minute of traffic (≈1000 requests)
is then set by these ≤ 0.42 s waits only if they exceed 1 % of requests (they do not at this rate). **The window is no
longer the dominant factor**; the 3–11 s waits of the old switch are gone.

Headroom to ≤300 ms / 100 ms (S4-4): the remaining ms are the V2 publish (288 ms in the slow sample: the fenced
ConfigMap write that precedes every send, then the sends to the successor and the sealed replicas) and the V1
publish (awaited by all pods inside the window). `handover-window-operator.md` lists as **not done**: V1 to the old
master first, and pre-established connections. Those two are the way to 100 ms; they are code work in the operator and
were not attempted here. A re-measurement of the per-step timing in kind (the `WINDOW TIMING` lines) is still needed
before choosing between them.

## 2. Cold read cache on the successor

Facts from the code:

* The default is master-only reads: `ReadBalanceSpec` defaults `master = 100, slave = 0`
  (`K8s/FlareCluster.lean`), the chart's `readBalance: {}` keeps that, and the operator normalises every node map to
  it. A replica never serves a read, so its block cache holds nothing that reads brought in; its OS page cache holds
  what it wrote (compaction/flush outputs, WAL) and what the follower read.
* A replica's serving of reads is **not read-your-writes safe**. Replication is asynchronous with no ACK
  (`design-continuous-wal-replication.md` §0.2, items 2 and 3: "no bounded staleness", "no latest-read guarantee").
  A WAL-mode replica serves reads only while `head − applied ≤ 1000` positions and the master was observed ≤ 5 s ago
  (§5.3), so staleness is bounded in positions, not zero. A PHP client that writes and then reads through the LB would
  see its own write only if the read lands on the master. With `readBalance.slave > 0` it can miss it.

Measured (local, cache-starved, R1 vs R0): the successor's disk reads after the switch were 140–295 MB/s against
12–43 MB/s before it (R1: 21 → 204; R2: 27 → 248; R3: 12 → 142; R5: 43 → 295; R4: 30 → 144). This is the whole
read stream of the new master hitting the device, plus the rebuild's reads (section 3); the two cannot be separated in
these runs. On the local NVMe it cost nothing visible (p99 equal to the run's own pre-switch value within noise, e.g.
R1 3.9 → 4.2/4.1/4.0 ms). **On a 195 MB/s disk 140–295 MB/s is the whole device**, so this is the credible mechanism
for the production degradation after a switch; the magnitude there is an estimate (a read that misses both caches
costs a device I/O of a few ms to tens of ms on that disk, and the queue grows with the load beyond the disk's IOPS),
not a measurement. The duration is the time to re-fault the hot set into the page cache (hot set ÷ disk bandwidth,
e.g. 5 GB ÷ 195 MB/s ≈ 25 s if the hot set is 5 GB and reads are sequentialised; longer for random 4 KB faults).

Options (cost / risk):

| option | gain | cost | risk |
|---|---|---|---|
| A. Warm the successor's page cache before V1: read-ahead the successor's SST files (`posix_fadvise(WILLNEED)`/sequential read, bounded rate) when a handover is requested or continuously at a low rate | removes the cold start when data ≲ page cache (47 GB vs ≈50 GiB: marginal; works for the hot part) | a flared admin command + operator call; disk reads on a replica (bounded) | none for semantics; competes with the replica's own work, so rate-limit it |
| B. `readBalance.slave > 0` | continuous warm replicas, halves the master's read load | a CR change | **read-your-writes lost** for read-after-write clients (see above); replicas out of the read set when lag > 1000 |
| C. Replay the master's recent read keys on the successor before V1 | warms exactly the hot set, block cache included | needs a hot-key log on the master and a replay op (new code) | low; reads only |

Recommendation: A first (no semantic change), C if A is not enough; B only if the PHP clients do not read after write.

## 3. The old master's staged rebuild reads the new master's disk

Facts from the code (`op_repl_snapshot.cc`, `cluster.cc` 3170, `handler_reconstruction.cc`):

1. The source of every rebuild is **the master** (`master_node_key` of the partition); there is no choice of a
   replica as source.
2. The sender's bandwidth limit is `min(rocksdb-snapshot-bwlimit, receiver's request)`; flared's default is 32768 KB/s
   (`default_rocksdb_snapshot_bwlimit`, "≈ 1/4 of 1 Gbps"). The chart does not set it; the production value of 2 Gbps
   (262144 KB/s) is a deployment value above the disk's 195 MB/s, so it limits nothing the disk does not already limit.
3. **The limit throttles only the second read of each file.** Before streaming a file the sender reads the whole file once
   to compute its CRC-32 (`op_repl_snapshot.cc` 333–346, comment "one extra sequential read"); that read is **not**
   throttled (the `bwlimitter` is applied after each written chunk only). Every byte therefore leaves the disk twice
   (a cached file makes the second read free), and the first pass runs at full disk speed whatever the limit is.
   Consequence: lowering `snapshotBwlimit` alone does **not** bound the disk contention; it only stretches the stream.
4. Neither read uses `posix_fadvise`, so a 47 GB stream through the page cache evicts the new master's hot pages
   (cache pollution) — the same disk's reads then miss.
5. The serve pins file deletions (`disable_file_deletions`) and forces a memtable flush at checkpoint creation
   (a write burst at the start); the pin lasts as long as the transfer (13–30 min in production).

Measured (local, rebuild = A `prepare` → `active`, 6.3 GB):

| run | snapshot limit | rebuild time | B disk read during it |
|---|---|---|---|
| R0 (warm page cache) | 32 MB/s | 398 s | 27 MB/s |
| R1 | 32 MB/s | > 418 s (not done) | 204 MB/s |
| R2 | 262144 KB/s (2 Gbps) | 150 s | 248 MB/s |
| R3 | unlimited | 182 s | 142 MB/s |
| R5 | 8 MB/s | > 418 s (not done) | 295 MB/s |

(R4: not done in 357 s.) Observations: (a) with the limit at or above ≈40 MB/s the rebuild takes 150–180 s = 35–42 MB/s,
so the limit stops being the bottleneck; 47 GB at that speed is ≈ 20 min, which matches the production 13–30 min.
(b) At 8 MB/s the successor's disk read is still 295 MB/s: the CRC pass and the serving reads are not limited by it
(point 3). (c) No run shows a latency change at the switch beyond noise on this NVMe.

Proposals (cost / risk):

| proposal | gain | cost | risk |
|---|---|---|---|
| i. Apply the same limiter to the CRC pass (or send the CRC after the data, as a trailer; protocol change) | the limit then bounds the disk read; halves the burst | small patch for the shared limiter, protocol change for the trailer | the stream gets slower with the limit; staged rebuild takes longer |
| ii. Set `snapshotBwlimit` to ≈25–30 % of the disk (≈50 MB/s of 195) | leaves ≥ 140 MB/s to the serving reads | a deployment value | rebuild 47 GB ≈ 16 min at 50 MB/s (the old master stays without a copy that long: availability of the second copy, not latency) |
| iii. `posix_fadvise(DONTNEED)` on files the sender itself faulted in (check residency first with `mincore`) | the new master's hot pages stay | moderate; must not drop pages that were resident before | wrong implementation drops hot pages |
| iv. Start the rebuild with a delay / at a low-traffic time | moves the contention out of the busy period | operator policy | longer time with one copy |
| v. Source from a replica | removes the contention altogether | needs ≥ 3 copies | only for replicas ≥ 2 |

## 4. Connection effects

* Clients reach the pods through the LB (`flare.gree.net/serving` label selects the pods; per-partition headless
  Services point at the master only for cluster-internal consumers). A request that lands on a node forwards to the
  master; during the window it waits (section 1), so a proxy node is not a failure source.
* The terminating pod's preStop (chart `flare-cluster.yaml`) waits until the node is a proxy with nothing in flight
  and then until no new client connection arrived for 3 s and no request is executing, up to `drainSeconds`. This is
  what keeps a request from hitting a stopped node when the LB lags in dropping the pod.
* Measured (local, SIGTERM to the master with no LB health logic): 63–79 refused connections in the 0.6–2 s in which
  A was down, in every run (about 0.5 % of the requests of those seconds; ≈ 100 % of the requests that picked A).
  Not representative of a switch behind preStop and a serving-label move; it shows the failure that preStop and the label
  removal exist to prevent. A request that gets connection refused is a CONNERR for a PHP client unless it retries.
* **Not understood, one-off finding:** in two of six runs (R2, R4) the old master took ≈ 61 s to stop after SIGTERM
  (flarei promotes the replica only when it has stopped), against 0.6–2 s in the other four. Not investigated here
  (the logs of those runs were overwritten); it is not on the operator's handover path (preStop demotes first) but
  it is on the path of a plain stop/failover and is worth a look.

## 5. Other observations

* The V2 publish writes a fenced ConfigMap before every send (SAF-09); after the window every pod is still sent V2
  and the entry waits for `allApplied`, so there are a few seconds of extra API/map traffic after the window
  (stragglers). Not measured here; no sign of a storm in the code, but the `WINDOW TIMING` lines of a real run are
  the way to check.
* The checkpoint's forced flush on the new master (a write burst at the start of the rebuild) and the pin on file
  deletion (disk grows with compaction for the whole transfer) are not measured.
* fsync spikes at the switch were not measured (the harness does not sample them).

## Status of fix 2 (successor prewarm)

Implemented on `feat/successor-prewarm`: `docs/successor-prewarm.md` (flared `prewarm start|cancel|status`, the operator's
step before V1 with a 60 s bound, measurement and the 195 MB/s model). Option A was chosen over C; the new master's disk
reads in the 60 s after the switch fell from 0.86–1.25 GB to 0.34 GB (2 GB budget) and 0 (all data).

## Ranked fixes

| # | fix | expected gain (production, estimate) | cost | risk |
|---|---|---|---|---|
| 1 | Throttle the CRC pass with the stream's limiter and set the limit to ≈ 25–30 % of the disk (3-i, 3-ii) | removes the unbounded 1st read; keeps ≥ 70 % of the disk for the serving reads during the 13–30 min | small code + deployment value | slower rebuild |
| 2 | Warm the successor's page cache before V1 (2-A), then hot-key replay (2-C) if needed | removes the cold-successor read storm after the switch (the credible cause of the post-switch degradation on a 195 MB/s disk) | new flared op + operator step | low |
| 3 | Do not evict the new master's hot pages while serving a snapshot (3-iii) | keeps the read hit rate during the rebuild | moderate | low if residency is checked |
| 4 | Window 300 → 100 ms: V1 to the old master first, pre-established connections (S4-4) | ≤ 0.3 s per affected request, only 2–7 requests per switch | operator work | medium (fencing logic) |
| 5 | `readBalance.slave > 0` | warm replicas without code | a CR change | read-your-writes lost; not recommended for read-after-write clients |
| 6 | Investigate the 61 s stop of the old master (section 4) | up to 61 s of master absence on a plain stop | investigation | – |

Not implemented: none of the above is a trivial, safe change (the snapshot limit is a deployment value, not a chart
default; the CRC-pass throttle is a sender change with a review cost). No code was changed; this document and the
measurement scripts are the only commits.

## Next measurement (needs kind or a real cluster)

Same harness, with the operator's handover in place of SIGTERM, on a disk limited to ≈195 MB/s (a cgroup `io.max`
or the production class of volume), data larger than memory, load ≈ production request rate, 10+ minutes after the
switch: baseline, 3-i/3-ii, 2-A. Report p50/p99/p99.9/max per 30 s bucket as in `sum.py`.

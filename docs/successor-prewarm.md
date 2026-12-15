# Successor prewarm: warm the successor's page cache before a planned handover

Issue `flare-switch-web-latency`, improvement 2 of `switch-latency-analysis.md` (section 2, option A).
Branch `feat/successor-prewarm` (base `fix/snapshot-read-throttle` 5f105dcb).

## Problem

Reads go to the master only (`readBalance` master = 100), so the successor's block cache holds nothing a read brought
in and its page cache holds only what it wrote. After a planned switch the new master serves the whole read stream from
a cold cache; locally its disk reads went from 12–43 MB/s to 140–295 MB/s. On the production disk (195 MB/s) that is the
whole device.

## What "hot" means here, and the two options evaluated

| | A. read the data CF's files (this change) | C. replay the master's recently read keys |
|---|---|---|
| what it needs | the successor's own file list (`GetColumnFamilyMetaData`) | a hot-key log on the master (a cost on the read path we are protecting) and a replay channel master → successor |
| what it warms | the OS page cache, whole files, in LSM order: L0 (newest first), L1 … Ln, then blob files newest first | exactly the blocks of the keys that were read, in the page cache **and** the block cache |
| bytes read per hot key | file bytes (large; a scattered hot set costs the whole data) | one block |
| failure modes | none for semantics; competes for the replica's disk | a stale/partial log; one more protocol; reads through `Get` take the normal read path locks |
| code | one thread, no protocol change | new log, new op, new replay driver |

Decision: **A** — the simplest, no change on the master's read path, and the benefit is measured below. **C** is the
follow-up if A's coverage is not enough (data ≫ what the bound lets A read; see "Limits"). A does not warm the
block cache (RocksDB, a small LRU in front of the page cache); a block-cache miss that hits the page cache costs a copy
and a decompress, not a device I/O.

## flared: `prewarm start <budget_mb> <deadline_ms> [<rate_kbps>] | cancel | status`

* `src/lib/cache_prewarm.{h,cc}` — the reader (own thread, cancellable). `op_prewarm` — the admin op.
  `storage_rocksdb::prewarm_files()` lists the files, `prewarm_start()` sets the defaults.
* **Rate**: every byte read is charged to a `bwlimitter` (the same one the snapshot sender uses); default
  `kPrewarmDefaultRateKbps` = 51200 (50 MB/s, about a quarter of a 195 MB/s disk). `rate_kbps` 0/absent = the default.
  The successor serves nothing, so its disk is otherwise idle (apply, compaction); a higher rate is possible if the
  disk has room.
* **Argument bounds** (nothing is clamped; above a bound the op answers `CLIENT_ERROR prewarm_out_of_range <arg>`, a
  non-number / sign / empty value `CLIENT_ERROR prewarm_bad_argument <arg>`, checked at parse time before any
  arithmetic): `budget_mb` ≤ 1048576 (1 TiB), `deadline_ms` ≤ 86400000 (24 h), `rate_kbps` ≤ 16777216 (16 GiB/s);
  0 keeps its meaning (block-cache budget / no deadline / default rate). Values ≥ 2^64 are out of range, not wrapped.
  The pacing divisor `rate_kbps * 1024` and `charged * 1000` are computed in 128 bit (`cache_prewarm::pace_due_offset_ms`),
  so no input yields a zero or wrapped divisor (rate 2^54 used to make it 0: SIGFPE); `start()` and `prewarm_start()`
  re-check the bounds (`SERVER_ERROR prewarm_out_of_range`), and `budget_mb * 1 MiB` is formed only from a bounded value.
* **Budget**: `budget_mb` bytes at most (0 = the block cache size), further capped by the node's free memory less a
  256 MB floor (`MemFree`, and the container's `memory.max − memory.current`). Bytes that were already resident are not
  read and are not charged to the budget.
* **Does not evict**: pages are read only into free memory. Per 256 KB chunk, residency is checked (`mincore` on a
  mapping that is never touched) and resident pages are skipped, so the successor's own hot pages are not re-read
  (this keeps them where they are in the LRU, it does not promote them); before a chunk is read the free memory is
  checked and the run ends `aborted/memory` rather than push the node into reclaim. **Fail closed**: the free memory is
  observed before every read (chunk), and when it cannot be observed (`MemFree` and the cgroup both unreadable →
  `system_free_memory() < 0`, or no observer) nothing is read: `prewarm start` is refused (`SERVER_ERROR
  prewarm_memory_unknown`), and a run whose observation becomes unknown stops `aborted/memory_unknown`. Reads use `POSIX_FADV_RANDOM`
  (no kernel read-ahead past the budget).
* **Does not block writes or replication apply**: it opens the files read-only on a thread of its own and takes no
  storage lock while reading (only the metadata read of the file list takes the read side of the whole lock, briefly).
  A file compacted away meanwhile is counted (`files_missing`) and skipped.
* **Time**: `deadline_ms` (0 = none) and `cancel`, both checked before every read and after every throttle charge.
  The run's own throttle sleeps on a condition variable that `cancel` signals, so a cancel does not wait out a sleep.
  **`prewarm cancel` returns after the worker has stopped** (at most 1.5 s; its reply then says `done`/`aborted`,
  reason `cancelled`); a reply that still says `running` means the stop is not confirmed yet and `status` is to be polled.
  The residual I/O of a cancel is the one read already in flight: at most one chunk (256 KB), already issued before the
  flag was seen; no read starts after `cancel` has returned a stopped state. A run in flight refuses a second `start`
  (`SERVER_ERROR prewarm_running`).
* **Stats** (`start`, `cancel`, `status` all answer them): `prewarm_state` idle|running|done|aborted,
  `prewarm_reason` completed|budget (done) or cancelled|deadline|memory|memory_unknown|unsupported (aborted), `bytes_read`,
  `bytes_skipped_cached`, `bytes_budget`, `files_total|done|missing`, `rate_kbps`, `elapsed_ms`.

## operator: before V1 of a planned handover

`Operator/Handovers.lean`, in the pass step of a ledger entry that is still `requested` and whose successor passed the
R3/binding checks:

1. `prewarm start 0 60000` to the successor (budget = flared's default, rate = flared's default, deadline = the bound);
   Every prewarm RPC (start, the status of the wait, cancel and the stop polls) is one `kubectl exec` with a deadline
   of its own (`Kubectl.kubectlBounded`: `timeout` around kubectl, the read inside the pod bounded by the same time),
   never kubectl's usual 30 s wall: `start` and the wait's `status` get min(3 s, time left to the 60 s bound), the cancel
   and the polls get the time left of the 2 s stop bound. A flared that hangs therefore cannot hold V1 past the 60 s
   bound (+ the ≤ 2 s stop bound); an RPC with no answer in time counts as no answer, and a reply that arrives after
   the stop bound is ignored.
2. while the run is `running`, V1 is **not** sent (the entry stays `requested`, so the old master keeps serving, the fast
   loop keeps ticking and renewing the lease); `prewarm status` is read each tick;
3. V1 follows when the run is `done`/`aborted`, or when `HandoverDrive.prewarmBoundMs` (60 s) has passed since the
   start: then `prewarm cancel` is sent and V1 is held until the stop is **observed** (`done`/`aborted`/`idle` in the
   cancel reply or in `prewarm status`, polled every 100 ms) — at most `HandoverDrive.prewarmStopBoundMs` (2 s). Normally
   flared's cancel already returns stopped, so the wait is a few ms. If the stop cannot be confirmed within the 2 s
   (flared hung or unreadable), V1 goes on anyway (the window is not held for a cache), the operator logs `PREWARM STOP
   NOT CONFIRMED …` and counts `flare_operator_prewarm_stop_unconfirmed_total`. **Residual I/O bound**: reads of the
   prewarm overlap the window only in that unconfirmed case, and then by at most the read already in flight (one chunk,
   ≤ 256 KB) plus, if the worker is wedged inside the kernel, nothing more is started by it: the flag is checked before
   every read. In the confirmed case no read overlaps the window. **The window never grows by it** beyond that 2 s
   bound, which is spent before V1 (the old master keeps serving).
4. A successor that cannot be asked (an older flared answers `ERROR`, the reply is unreadable, `prewarm start` refused)
   does not delay V1 at all.

Only planned handovers: every ledger entry is one (rolling, node move, serving off, node guard); a failover has no
entry and never reaches the step. `HandoverDrive.prewarmStep` is the pure decision (tested). Timings are in the
operator log, one line each: `HANDOVER p<N> PREWARM issued to <successor> before V1 …` and
`… PREWARM finished|TIMED OUT (cancelled) after <ms> ms (since start <ms> ms), V1 follows: <state/reason, bytes read,
already cached, budget, files, rate, flared elapsed>`.

The start step of an entry has `Handover.Config.startMs` = 30 s before an unready successor aborts it; the wait does
not count against it (the entry is not stepped while the successor is warming, and a ready successor demotes
regardless of that age). The pod's `terminationGracePeriodSeconds` is `drain + 75 s` in the chart, above the 60 s bound.

## Measurement (local; `scripts/switch_latency_local`, `run_prewarm.sh`, `prewarm_sum.py`)

Setup as `switch-latency-analysis.md` §0 but **4 M keys × 1000 B (7.3 GB per copy)**, block cache 64 MB, 8 closed-loop
threads (90 % get, hot 5 % of keys takes 90 % of the reads, a new connection per request), 60 s warm-up with the
successor's page cache dropped at its end, 60 s before the switch. The page cache is **not** held down (62 GB host
RAM: the data fits, which is the production regime "page cache ≈ data", unlike R1–R5). The old master is
stopped (SIGTERM, flarei promotes B) and **not restarted** (`--no-restart 1`), so B's reads are its own, with no rebuild.
With prewarm, `prewarm start` is issued to B after the 60 s and waited for (≤ 60 s) before the SIGTERM — what the operator
does before V1.

| run | prewarm | wait before V1 | B disk read in the 60 s after it is master | gets p50 / p99 / max (60 s after) |
|---|---|---|---|---|
| base1 | none | – | **1.25 GB** (20 MB/s; 30 MB/s in the first 10 s) | 0.54 / 2.35 / 25.8 ms |
| base2 | none | – | **0.86 GB** (15 MB/s; 33 MB/s in the first 10 s) | 0.43 / 1.75 / 12.3 ms |
| pw1 | budget 2 GB, 50 MB/s | 41 s (2.15 GB read, 0.58 GB already cached) | **0.34 GB** (5.8 MB/s) | 0.50 / 2.37 / 24.1 ms |
| pwfull | budget 5 GB, 128 MB/s | 24.5 s (3.26 GB read, 1.13 GB already cached; all 76 files) | **0.00 GB** | 0.44 / 1.88 / 47.3 ms |

Disk reads after the switch drop by 60–100 % (2 GB = 47 % of the data: −68 % against the mean of the two baselines;
all data: −100 %), as the covered share of the data rises. The prewarm itself read at 52 MB/s (budget exactly met) and
129 MB/s, on the successor, before V1. Raw: `docs/reports/successor-prewarm-2026-12-13/` (`*.json`, `summary.txt`).

**NVMe limitation.** The local disk is NVMe shared with other jobs: even the cold reads (up to 33 MB/s, a tenth of what
the device does) are served in well under a millisecond, so **no latency change is visible**: p99 1.7–2.4 ms and max
12–47 ms in every run, the same as the runs' own pre-switch segment (p99 1.8–2.6 ms). The run-to-run differences
(max 12 ms vs 47 ms) are noise. The result that carries over to production is the **disk read volume**, not the latency.
Errors: 0–1 per run (the connection to the stopped master).

## Model for a 195 MB/s disk (estimate, not measured)

Let H be the data that must be in the page cache for a ≥ 95 % hit, D = 195 MB/s the disk, r the prewarm rate, T the
bound (60 s). After a cold switch the new master's reads miss at the rate of its whole hot stream: measured here
and in `switch-latency-analysis.md` §2, 140–295 MB/s against 12–43 MB/s warm, i.e. above D: the queue at the device
grows until the hot set is in (H ÷ the random-read throughput, 25 s for 5 GB if the reads were sequential, longer when
they are 4–16 KB faults), so per-request waits of 100s of ms to seconds for that time (as the issue observed: 3–11 s).

With prewarm the successor covers C = min(budget, r·T, free memory) before V1 — 3 GB at 50 MB/s·60 s, 7.8 GB at
130 MB/s·60 s. If the files read are the hot ones, the post-switch demand falls to (1 − C/H)·(cold demand) plus the
warm level:

| H (hot data) | r = 50 MB/s, T = 60 s (C = 3 GB) | r = 130 MB/s, T = 60 s (C = 7.8 GB) |
|---|---|---|
| 3 GB | covered: ≈ warm level (12–43 MB/s, ρ ≈ 0.1–0.2), no queue | covered |
| 5 GB | 60 % covered: 56–118 MB/s + warm, ρ ≈ 0.4–0.7, no sustained queue | covered |
| 10 GB | 30 % covered: 98–206 MB/s, ρ ≈ 0.6–1.1, borderline | 78 %: 31–65 MB/s, ρ ≈ 0.3–0.4 |

(ρ = read demand ÷ 195 MB/s; "cold demand" = 140–295 MB/s.) So with the defaults the cold start is removed for a
hot set up to about 3 GB and shortened for larger ones; a higher rate on the successor (its disk is idle) or an earlier
start extends it.

## "Not warmed" is reported as such

A prewarm that ends having read nothing (bytes read = 0) is not a success. When the run ends (or `prewarm start` is
refused) the operator logs `PREWARM RESULT ... prewarm warmed, N B read` or `... not warmed (reason): nothing was read
into the page cache`, emits the Event `FlarePrewarmWarmed` (Normal) / `FlarePrewarmPartial` / `FlarePrewarmNotWarmed`
(Warning), and counts it in `flare_operator_prewarm_total{result="warmed|not_warmed",reason=...}`. Reasons: `budget`,
`memory_floor` (free-memory floor), `memory_unknown`, `already_cached`, `no_files`, `files_gone`, `stopped`,
`refused` (also an older flared without the `prewarm` command), `no_reply`, `other`
(`HandoverDrive.prewarmOutcome`; unit tests in `UnitTestsHandover.prewarmOutcomeResults`). flared is unchanged: it
already reports `prewarm_reason`, `bytes_read` and `bytes_skipped_cached`.

## Limits

* **A reads files, not hot keys.** The order (L0 newest first, then level by level, then blob files) favours recently
  written data. If the hot keys are scattered over all files, covering them means covering the data: with 47 GB per copy
  the 60 s/50 MB/s run reads 3 GB (6 %). In the local harness the hot 5 % is scattered over every file, and the
  result was proportional to coverage. When the production hot set is a small share of a large copy, either start the
  prewarm earlier than the handover (the op can be sent at any time; the operator's bound is
  `HandoverDrive.prewarmBoundMs`) or implement option C (replay of the master's recent read keys), which warms a block per
  hot key (here 200 k keys ≈ 0.8 GB instead of 4.4 GB).
* The block cache is not warmed (see above).
* The 60 s wait is spent before V1 on every planned handover (rolling restarts take up to 60 s longer per node; the
  old master keeps serving meanwhile). There is no switch to turn the step off (no behaviour flags); a successor that cannot be asked, or a bounded wait, already keeps it from delaying the window.
* Linux only (`mincore`); elsewhere the op ends `aborted/unsupported` and V1 is not delayed.

## Tests

* `test/lib/test_cache_prewarm.cc` (cutter): reads cold files into the cache and charges every byte; byte budget and file
  order; every charge ≤ one chunk; the real limiter bounds the measured rate (3 MiB at 2048 KB/s ≈ 1.5 s); cancel (and a
  new run after it); the free memory unknown at the start (nothing read), becoming unknown mid-run (stops), known above
  the floor (reads); cancel during a long throttle sleep (returns promptly, nothing read after it returned), cancel
  while reading, repeated cancel and cancel after done, and a bounded `cancel_and_wait` when a caller's throttle does not
  return; deadline and the refusal of a second start; pages already cached are skipped, not charged and stay
  cached; the free-memory floor stops the run before it reads; a vanished file is counted.
* `test/lib/test_storage_rocksdb.cc`: `test_prewarm_lists_ssts_before_blobs_and_reads_them` (file list over a real DB,
  a run over it); `test_prewarm_is_refused_when_the_free_memory_is_unknown`;
  `test_prewarm_start_refuses_values_above_the_bounds`.
* `test/lib/test_op_prewarm.cc` (cutter): every `prewarm start` argument at 0, the maximum, max + 1, 2^54, 2^63,
  2^64 - 1, ≥ 2^64 and malformed values; `test_cache_prewarm.cc`: `pace_due_offset_ms` at the extremes and `start()`'s refusal.
* `FlareOperatorTests/UnitTestsHandover.lean`, `prewarm:` checks: issued before V1, bounded wait (the wait is exactly the
  bound, never longer), skipped when not planned (failover) or when the successor cannot be asked, command lines and
  reply parsing, the log line; after a cancel V1 is not sent until the stop is observed, and the 2 s bound gives up (logged, counted);
  `prewarm RPC deadline:` checks on a model with a virtual clock (an RPC that never answers, slow answers, answers that
  arrive after the bound are ignored, the wait phase cannot stretch the 60 s bound).

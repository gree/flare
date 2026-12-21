# Release performance comparison (suite `perf-compare`)

Release rule (spec, "release conditions 2"): before an rc is released, response time and resource use must not
move far from the previous rc, and the web service's experience must not be harmed. The previous release's
images and the candidate's run on the same kind cluster shape, with the same config and the same load; the two
results are compared with fixed thresholds.

## Run it

Actions -> E2E Tests -> Run workflow (a manual dispatch; with no `suites` input only the `perf-compare` leg runs):

| input | meaning |
|---|---|
| `perf_image_set` | `both` (previous, then candidate, one run, then the comparison), `candidate`, `previous`, `none` (default: the leg is not in the matrix) |
| `perf_previous_tag` | the previous release's image tag, e.g. `0.1.0-rc81` (`ghcr.io/gree/flare-node-rocksdb` and `flare-operator`); needed for `previous` and `both` |
| `perf_phase_minutes` | minutes of each of the steady and peak phases (default 10) |
| `perf_long_minutes` | minutes of the long phase (default 10; a nightly / manual run sets 60) |

`both` writes `ci-results/perf-compare/` into the artifact: `perf-previous.json`, `perf-candidate.json` (the
measurements), `perf-<set>.md` (one table each), `compare.md` / `compare.json` (the verdicts); the comparison is also
in the job summary, and a FAIL verdict fails the leg. Paste `compare.md` into the release's integration PR.

A missing resource sample fails the comparison (fail closed). Each sampling round records the pods expected, the pods
sampled and every failed sample (pod, round, metric, error); a pod is tried up to 3 times per round before the failure is
recorded. `perf_compare.py` requires every expected pod, in every round, with every metric (cpu counter, working set,
page cache, threads, fds, data dir); a gap gives a FAIL row "resource samples" (for example "pod X missing in N of M
rounds") and that phase's resource and growth checks are not judged, so there is no partial sum. Results without the
round records are still read (the expected pods are those seen in any round); results are made and compared by the same
version.

Two runs (`previous`, then `candidate`) work too; put both JSON files in one directory and run
`python3 scripts/perf_compare.py previous.json candidate.json --md compare.md`. The exit status is 1 on a FAIL.
Thresholds are flags (`--p99-pct 20 --p99-abs-ms 1 --stall-ms 2000 --ops-max-ms 2000 --resource-pct 20
--err-abs 0.001 --growth-rho 0.9 --growth-pct 10`); the defaults are the release rule.

## What runs

2 partitions x 3 copies (6 flared pods), RocksDB on a PVC, the same config for both image sets (nothing only the
candidate knows). The load is the E2E writer in `mix` mode: a new connection for every request, set:get 1:3,
~10 % of the keys with a ~6 KB value and the rest ~100 B, a bounded key space (sets overwrite), 300 commands/s
per flared pod. Phases: `steady` (1x), `peak` (5x), `ops-restart` (graceful delete of partition 0's master under
load), `ops-reload` (SIGHUP of every flared under load), `long` (1x). Per phase it records every request's
latency and reply (the writers' own logs; a log without its END marker is rejected, never read as "no error")
and, every 30 s per pod, CPU, working set, page cache, threads, fds, data directory size and the queue gauges
(`scripts/perf_sample.sh`). The knobs are `FLARE_E2E_PERF_*` (see `Tests/PerfCompare.lean`).

A 5x phase is 9000 requests/s with a new connection each: on a 4-vCPU runner it saturates the CPU. That is the
same for both image sets and it is the comparison that counts; lower `FLARE_E2E_PERF_PEAK` for a smoke run.

## Verdicts (`scripts/perf_compare.py`)

- p99 latency not worse by more than 20 %, unless the difference is within 1 ms.
- No new multi-second stall (a request over 2 s that the previous run did not also have).
- The error rate not higher by more than 0.1 percentage points.
- During a planned operation (`ops-*`) every request within 2 s; the requests over 100 ms are counted and reported.
- CPU, working set, page cache, threads, fds and data directory not higher by more than 20 % (with a small
  absolute floor, so a tiny value is not judged by its percentage).
- No monotonic growth over the long phase (working set, threads, fds, data directory): rank correlation with time
  >= 0.9 and a rise over 10 % between the first and the last quarter. Growth in both runs is a WARN (not new).
- An unreadable measurement or a rejected load log is a WARN / FAIL, never a pass. p50, p99.9, max and the queue
  gauges are reported (INFO).

CI kind numbers establish relative behaviour only (previous vs candidate on the same runner); they approve no
production latency target.

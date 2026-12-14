# Snapshot sender: disk reads under the limiter (flare-switch-web-latency 1, 3)

Change: `snapshot_reader` (src/lib/snapshot_reader.*) does both sender reads of a checkpoint file (CRC pass, stream pass)
and charges every chunk to the one limiter; `POSIX_FADV_SEQUENTIAL` at open; after each chunk is sent, `POSIX_FADV_DONTNEED`
on the pages that were **not** resident (mincore, taken before the first read). Used by `op_repl_snapshot` (rebuild/reseed
serve) and the snapshot-push sender. The wire protocol and the receiver's CRC check (verify before install, mismatch aborts)
are unchanged. A page another reader faults in between the mincore and our read is dropped too (re-read on next use).
The CRC is announced in the FILE header, so it cannot be folded into the stream pass without a protocol change;
the second read is a cache hit, and both are charged.

Measurement (200 MB random file, cold, `/proc/self/io read_bytes` sampled every 0.5 s, local NVMe, one process;
program: reproduces old = fread CRC unlimited + limited stream, new = snapshot_reader):

| limit | variant | total | disk read peak | disk read mean | file pages cached afterwards |
|---|---|---|---|---|---|
| 8 MB/s | old | 24.3 s | 399.6 MB/s (CRC pass) | 8.2 | yes |
| 8 MB/s | new | 47.6 s | 9.4 MB/s | 4.2 | no |
| 50 MB/s | old | 6.9 s | 399.6 MB/s (CRC pass) | 28.5 | yes |
| 50 MB/s | new | 7.6 s | 58.7 MB/s | 25.0 | no |

The old peak is the unlimited CRC pass; the new peak stays at the limit (+ limiter slack up to 0.1 s of burst).
Cost: a rebuild takes about 2 × size ÷ limit (old: size ÷ limit plus an unbounded CRC read). At 32 MB/s (default):
47 GB ≈ 47 min, 300 GB ≈ 5.0 h; at 50 MB/s: 30 min and 3.2 h. The full `scripts/switch_latency_local` run (6 M keys, 7 runs
of ~10 min, fixed binary path) was not repeated.

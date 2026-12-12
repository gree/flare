# Durable live-key count, stage S1 (implementation)

Design: `docs/design-durable-key-count.md` rev3 + E10 (59e84e0b), Q11 = option A
(marker column family + machine-enforced operator gate). This stage is
everything that has to exist BEFORE a counter Merge can be emitted. **Nothing
emits.** `curr_items` is seeded exactly as before (clean-shutdown record or the
exact scan).

## What S1 changes in flared

| Piece | Where | Behaviour |
|---|---|---|
| counter namespace | `src/lib/live_count.h` `is_counter_key`, `storage_rocksdb::is_reserved_key` | every key with the prefix `__flare_live_count` is reserved: not a live item, not counted by the open-time scan, not dumped, not truncated |
| total merge operator | `live_count::int64_add_operator` (`flare_int64_add`) | 8 byte LE int64 add; wrong size / overflow / foreign existing value gives the sticky poison `INT64_MIN`; `PartialMerge` implemented; name and bytes pinned by a test |
| operator on every open path | `_setup_rocksdb_options`, `_open_db` (default family), `open_read_only_all_cfs` (checkpoint probes, `analyze_checkpoint`, `dump_checkpoint`, `checkpoint_binding`, swap verification), `wal_archive::replay` | a Get/iterator over counter operands works on every path (R1) |
| strip on receive | `live_count::strip_batch` (one function) used by `apply_batch`, `apply_batch_with_lsn`; the same predicate `is_counter_op` in `wal_decoder` (WAL follow), `curr_items_delta_handler`, `tombstone_delta_handler`, `tail_rewriter` (snapshot tail, verified again after the rewrite) | every Put / Delete / SingleDelete / Merge on the namespace (shards AND `__flare_live_count_state`) is dropped; any other Merge, any DeleteRange, an unknown column family is refused; the WAL follower lets the dropped operation consume its sequence number |
| WAL archive validator | `wal_archive.cc` `replayable_ops` | accepts exactly the counter-namespace shape; every other Merge and DeleteRange still refused. The replay is sequence-exact (it checks the sequence number after every batch), so it cannot drop an operation: it reproduces the donor's counter physically, with the operator registered. A node never trusts a counter (state needs the local copy id, S2 open rule 5.3) |
| capability report | `src/lib/count_cap.h`, `op_stats.cc` | `STAT count_cap 1` (and `flared_count_cap` in the Prometheus formatter); every shipped Dockerfile carries `LABEL flare.io/count-cap="1"` in its final stage |
| marker column family | `storage_rocksdb::create_count_marker`, `purge_count_namespace_and_prove`, `has_count_marker` | created only through `create_count_marker` (S2 calls it BEFORE its first emission; nothing in S1 does); `_open_db` lists and opens it when a directory has it; the row `required_cap` is the capability a reader needs |
| fail-closed open | `_open_db`, `open_read_only_all_cfs`, `wal_archive::replay` | a marker needing a capability above this binary's, a malformed row, or an unknown column family refuse the open (directory unchanged); the S1 read-only probes and the replay therefore refuse what an old binary could not (E10c: the marker itself does not stop those two in an OLD binary; the gate does) |
| purge -> proof -> drop | `purge_count_namespace_and_prove` | one batch deletes the namespace, every memtable is flushed, a forced bottommost compaction runs, then the proof: no merge operand in any SST (`GetPropertiesOfAllTables`), no Merge record in any live WAL, no counter key visible. Only then `DropColumnFamily`, and the file `COUNT_PURGE_VERIFIED` is written. A failed proof keeps the marker (E10f: dropping it first removes the only guard) |
| offline tools | `flared --count-marker-create DATA_DIR CAP`, `flared --count-purge DATA_DIR` | for the S2 procedure and for `scripts/durable_count_flared_regression.py`; stopped data dir only |

Not in S1 (listed in the report): emission, the open-time read of the counter
(5.3), the floor token (5.7.3 item 3), `STAT count_purge`, the hello `count_cap`
on the wire.

### The hello is not changed on the wire

`repl_dial` is parsed as exactly six words and `repl_dial_ok` as exactly two by
every released binary. Adding `count_cap=` to either would break a mixed
version pair, so S1 does NOT put it on the wire. Standby / follower capability
is established by the image digest (the label) and by the consumer inventory
(`spec.countGate.consumers`), both inputs of the gate. The wire field comes in a
later stage, after every master parses an optional trailing token.

## What S1 changes in the operator

| Piece | Where |
|---|---|
| the gate (pure) | `flare_operator/FlareOperator/StateMachine/CountGate.lean` |
| reader discovery, status writes | `flare_operator/FlareOperator/K8s/CountGateBridge.lean` |
| reconcile step (every 60 s, opt-in), webhook | `Main.lean` `runCountGate`; StatefulSet UPDATE refused while the count is requested ON and the new template names a reader below the floor |
| inputs | `spec.countGate` {`rollbackImage`, `images` (digest -> cap), `consumers`, `inventoryRev`, `inventoryAcceptedRev`, `maxAgeSec`}, `spec.durableCount.enabled` (a request) |
| record | `status.countFloor` {`verifiedCap`, `gate`, `observedAt`, `observedGeneration`, `readers[]`, `unknown[]`, `inventoryRev`, `markerEnforced`} and the condition `DurableCountGate` |

Readers (design 5.7.1): every flared pod (`STAT count_cap` read through the
operator's stats probe, 8 pods per pass, the rest by cached evidence with an
age), the StatefulSet template, the recorded rollback image, every CronJob /
Job / Deployment of the cluster (backup, restore, WAL archive), every
workload of a migration, and the external consumers of the inventory. An image
counts only by DIGEST and only through the digest table; a tag, a digest the
table lacks, an empty rollback image, stats that were not read, stale stats,
stats that contradict the table, a consumer without evidence or that does not
tolerate Merge, an inventory that is not accepted, entries that do not parse,
and evidence gathered for an older spec generation each keep the gate closed,
and the refusal names the reader. `verifiedCap` is the minimum over all readers
(0 while any is unknown).

`markerEnforced` states which reader paths the marker stops (E10):
`flared-open` yes, `readonly-probe` and `wal-replay` no (gate only).

The downgrade state machine (`DowngradeState`: clean -> emitting -> purging ->
purged-verified -> clean) is implemented and tested as a pure function; the
operator refuses a template / rollback image below the floor until every node
reported the purge verified. Its inputs (`STAT count_purge`) arrive with S2.

## Tests

* `test/lib/test_storage_rocksdb.cc` (`test_live_count_*`): operator name/bytes,
  totality and sticky poison (also through flush and compaction), reserved
  namespace, operator on the main and read-only opens (operands in WAL and SST),
  the hostile-batch table of design 9 through `apply_batch`,
  `apply_batch_with_lsn`, the WAL follower and the snapshot-tail rewrite,
  archive shape and replay, the marker (create, reopen, capability enforced by
  the main open, the probes and the replay), the fail-closed open matrix, and
  purge -> proof -> drop including an injected Merge that must keep the marker.
* `flare_operator/FlareOperatorTests/UnitTestsCountGate.lean`: each reader alone
  blocks and is named, floor minimum, refusal while on, template update,
  downgrade, discovery parsing, spec parsing, status JSON.
* `scripts/tests/test_helm_count_gate.py`: chart values reach the spec, the
  render fails without the gate's inputs, the CRD carries the fields, every
  image carries the label of this tree's `count_cap`.
* `scripts/durable_count_flared_regression.py`: real `flared` processes, an OLD
  one (before the marker handling) and the NEW one, against a marker DB.

## Results (2026-12-12, code at ecc685c9)

* RocksDB build, `make check`: 5927 cutter tests, 0 failures (`nix build .#test-flare-rocksdb`, which
  also ran the flare-tests suite: 134/134); non-RocksDB build `.#test-flare`: 4023 tests, 0 failures.
* Operator: `kjob lake build FlareOperator flare_operator flare_e2e flare_unit` ok, `flare_unit` 1462 checks, 0 failed
  (36 of them `count gate`).
* Real `flared` processes, OLD (base 59e84e0b) vs NEW, against a marker DB:
  `docs/durable-key-count-s1-flared-regression.txt` (16 checks, PASS). The OLD main open
  refuses with `Column families not opened: __flare_count_v1` and leaves the directory
  byte-identical; NEW serves it; a marker recording capability 2 is refused by NEW (fail
  closed, directory unchanged, read-only probe refused as well); after the purge proof the
  marker is dropped and OLD opens and serves the same 20 keys.

## Not in S1 (later stages)

* S2: emission behind `durable-count` (write paths of 5.2), the open-time read of the counter and the
  fault matrix (5.3), Stage 1 backfill, scans at swap/switch skipped when `ready`, the node-side floor token
  (5.7.3 item 3), `STAT count_purge` and the operator's purge state machine inputs, the per-consumer
  refusal of a WAL stream (5.7.3 item 4) with `count_cap` on the dial hello, calling `create_count_marker`
  before the first emission.
* S3: online backfill with the 6.3 consumer changes, audit. S4: retire the clean-shutdown record.
* Measurements that need the real write path or real scale: S = 1 / 4 / 16 bench, the 72M-key cold open,
  and the E2E of the purge proof (kind: roll with the count on, kill -9, migration pod, backfill under load).

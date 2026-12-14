# Design: the continuation handover's master-absent window under 2 s

Issue `flare-handover-window-2s`. **Design only: no product code is changed by this document.** The reviewer
confirms the design before anything is implemented.

**Revision 2** (reviewer conditions of 2026-12-14 on revision 1, base `9618a40c`). What changed, by condition:

| # | condition | where it is answered |
|---|---|---|
| 1 | P-A only if the hid is uniquely re-derivable and every abort/rollback after V1 discards it on the successor **and** the replicas; crash/retry E2E; P-B misses the target at 2× | §2.2 "Row 7" (derivation), §2.6 (every path, with code), §4 E2E C1–C6; P-B stated in §2.2, §3 |
| 2 | `promoting` and tick-end writes after the V2 publish only if the durable V2 (row 13) always precedes them and a restart can only re-send the same V2 | §2.2 "Rows 16 and 18", crash table, §4 E2E M1–M4 |
| 3 | the 100 ms sleep may go; a pod list ≤ 1 s old is a destination **hint** only | §2.4, §4 unit U6–U7, E2E H1–H2 |
| 4 | P1: `targetedRetryDue` commits `live + 1` without the gates after `V2 recorded` | §2.7 (fix chosen: recovery re-runs the full gates), crash table, §4 E2E R1–R3 |

Revision 1's estimate table is kept (§3) and updated; every number after §1 is unmeasured.

Base: branch `feat/handover-window-2s` at `3088be68` (the ordinary sequence: gates decided before V1, V1 prewarm,
shorter V2 publish). Measured run: E2E 49226990006, `node-ops-switch-tmpfs-continuation-delete` (history
continuation on, `FLARE_OPERATOR_HISTORY_CONTINUATION=on`, the 100 ms window **off**): window 405 → 6812 ms
(6407 ms). A second run (`node-hc-load`) read 422 → 7460 ms. Related documents: `docs/handover-window.md` (the
previous window job; why it stopped at 4–6 s), `docs/design-handover-window-100ms.md` (the node-side seal design,
behind `FLARE_OPERATOR_HANDOVER_WINDOW`; not used here), `docs/design-handover-history-continuation.md`.

Constraint of this job: **no behaviour flags.** Everything below changes the continuation sequence that runs
when the continuation is on; nothing is added behind a new switch. Test seams (inert in production, like the
existing `FLARE_TEST_*`) are listed where a test needs one.

## 0. Summary

* The 6.4 s is made of (ms, run 49226990006): V1 publish + tick head ≈ 1615, `preparing` write 553, prepare 75,
  binding read 14, `committingReplicas` write 228, gates 1681, `V2 recorded` write 928, targeted send 752,
  `promoting` write 225, and ≈ 270 of an **unlogged status write** before the final publish (§1, row 14),
  final publish 17.
* Five of the six big items are API round trips (`kubectl` processes, 0.2–0.9 s each on that runner); the work
  done on the nodes is ≈ 120 ms in total. The window is a count of sequential API calls.
* Proposed: (A) decide the promotion gates before V1 for the continuation too, and re-check exactly the
  prepare-dependent facts in the window; (B) write the `promoting` ledger entry (and the tick-end write) **after**
  the V2 publish, not before it — the durable V2 (row 13) precedes both; (C) take the 100 ms sleep out of the
  tick between V1 and the prepare, and use a pod list ≤ 1 s old as a **destination hint only**; (D) make the V2
  ConfigMap persist one `kubectl patch`; (E) drop the `preparing` write (**P-A**, recommended on the reviewer's
  two conditions: the hid is re-derivable from the demoting record, and every abort/rollback after V1 discards it
  on the successor and the replicas, §2.2, §2.6); (F) close the existing authority-gate bypass after
  `V2 recorded`: a retry commits only through the full promotion gates (§2.7).
* Expected window: ≈ 1.1 s with (A)–(F) (P-A), ≈ 1.3 s with P-B (`preparing` kept), at the API latencies measured
  in 49226990006. At 2× the API latency it is ≈ 1.9 s with P-A and ≈ 2.2 s with P-B: **P-B misses the target
  at 2× and is not proposed; P-A has little margin.** **Not measured; every number after §1 is an estimate.** The
  floor (three sequential API writes) cannot be lowered without weakening a guarantee (§5).
* Not under 2 s, by design: a window after an operator crash or a leader change (full gates, a repeated prepare
  and, after `V2 recorded`, the full gates in the retry run in it), and any window where the followers' tail or
  the drain is slow (§2.7, §5).

## 1. The timeline

Window = "V1 publish begins" → "V2 published and confirmed" (`HANDOVER p0 master-absent window opens/closes`,
Handovers.lean:2408, 2534). "In" = inside that window. Times: run 49226990006 unless noted; `—` = not logged.
Line numbers: `H` = `Operator/Handovers.lean`, `M` = `Main.lean`, `S` = `StateMachine/Handover.lean`,
`B` = `K8s/Bridge.lean`.

| # | Step | In? | ms | Why it is there (property / crash-recovery point) | Code |
|---|---|---|---|---|---|
| 1 | status write `demoting` | out | 184 | record-then-act: V1 may be on the wire; a restart must finish or roll it back | `recordBeforeSend` H:2215 → `durable` H:1828 |
| 2 | V1 commit in memory, V1 recorded; tick-end write of it | out | — | the version V1 carries is in the ledger before it is published | H:2278-2290, `persist out` H:2388 (precedes `pubStart` H:2406) |
| 3 | prewarm: lease reading, persist of the V1 map, pod list | out (3088be68) | — | SAF-09 (persisted version precedes a publish), lease fence, pod list for the send | `prewarmWindowPublish` M:3039, called H:2405 for **every** sequence |
| 4 | **window opens**; V1 publish (broadcast to pods) | in | ≈ 1400 before 3088be68 (lease + persist + pod list); the broadcast itself 16 (`WINDOW TIMING v…304: sends 16 ms`) | V1 demotes the old master | `publishLiveMapTo` M:2942 |
| 5 | tick head after V1: `IO.sleep 100`, pod listing (`kubectl get pods`), stats of old master and successor, lease prefetch | in | ≈ 215 (1615 − 1400; not logged) | the fast loop re-observes every 100 ms | H:1401-1420, 1555-1583 |
| 6 | `demoting → draining`, fresh drain read, `draining → preparing` | in | 0–20 | drain proof: V1 applied, nothing in flight to the successor, counters unchanged (`drainClean`) | `stepChain` S:570, `step` S:413-452, H:1739 |
| 7 | status write `preparing` (CAS, beside the prepare's reads) | in | 553 | ledger holds `preparing` before the first request that changes anything (`promote_prepare`) | H:1865-1877, `prepareMaySend` |
| 8 | continuation prepare: stats reads (14+11+9), `promote_prepare` 9, old-master re-read 10, `prepare` on replicas 10 | in | 75 | needs L = the old master's last sequence, readable only after V1 (`docs/handover-window.md`) | `continuationPrepare` H:387-535 |
| 9 | read prepared replicas' binding | in | 14 | a replica that changed pod/process/copy is dropped from the continuation | H:1900-1902 |
| 10 | status write `committingReplicas` + `hid`, `prepared`, S, E′, master_id | in | 228 | after any replica commits the handover never goes back to the old master: a restart must know who may commit | `durable e1` H:1924 |
| 11 | V2 promotion commit (gates): Ready read ‖ pod UID + stats, history load, fresh read at the intent, **history intent persist**, UID again, in-memory commit | in | 1681 | the promotion gates (R3 class of the successor, pod/process/copy binding, authoritative-history intent persisted before the map commit) | `commitPromote` H:1932 → `commitChecked` M:3240-3671 |
| 12 | arm on the prepared replicas | in | 3 | a replica commits only for the exact V2 it is armed for | H:1962 |
| 13 | status write `committingReplicas`, V2 recorded | in | 928 | the version the replicas are armed for; without it a restart commits another version | `durable e1` H:1994 |
| 14 | targeted V2 send to the prepared replicas = persist V2 ConfigMap (`kubectl apply`, temp file) ‖ pod list, then broadcast to 1 pod | in | 752 | SAF-09 (persisted version precedes a publish) | `publishLiveMapTo` M:2979 (`updateFlaredConfigMap` B:432), H:2015 |
| 15 | replicas read as committed (polled) | in | 11 | confirm before promoting | H:2065-2074 |
| 16 | status write `promoting`, V2 recorded | in | 225 | record-then-act before the full send | `recordBeforeSend` H:2215 |
| 17 | arm on the successor | in | 8 | the successor commits only for the exact V2 | H:2269 |
| 18 | V2 committed (same version), **tick-end `persist out`** | in | ≈ 270 (inferred) | "the phase that asked for each map is saved before it is published" | H:2278, 2386-2388 |
| 19 | final V2 publish to all pods; window closes | in | 17 | the master is in the map | H:2422, 2534 |
| 20 | `promoting → done`, route, WAL pin release | out | 1258 | — | — |

Row 18 is inferred, not logged: between "promoting map committed" (6525 ms since start) and "window closes" (6812)
there are 287 ms, the publish took 17, and the only other thing the code does there is the unlogged
`persist out` at H:2388 (a `casSave` of an entry that now has `fullSent`). The implementation adds a label to it
(§4) before relying on it.

Totals: rows 4+5+6 = 1615; 7–19 = 4505 + 287 = 4792 (log: `preparing → promoting after 4505 ms`, close at 6812).
Status writes in the window: rows 7, 10, 13, 16, 18 = five CAS patches (the log names four).
The writes cost 225 ms (rows 10, 16: the lease reading from the previous write stands) or 550–930 ms (rows 7, 13:
`casSave` finds no lease reading younger than 1.5 s and reads the lease first, `leaseReusable` H:1340-1344).
Row 13 is slow because the 1681 ms of gates before it made the reading stale.

## 2. Proposed changes, with the safety argument

### 2.1 Promotion gates (row 11, 1681 ms → ≈ 0 on the critical path)

**What the gates do** (M:3240-3671) for a proven handover's successor, in order: Ready read ‖ pod identity then
stats (R3 class, `commitDecision` with the handover exception), authoritative-history load (early, beside),
`readFresh` at the intent (UID + stats again), the intent's **persist** (a `kubectl replace` with the
resourceVersion of the load), pod identity once more, then the in-memory commit. Four `kubectl` calls and the
history write, in sequence.

**3088be68 already decides them before V1 for the ordinary sequence** (`legacyGatesBeforeV1`, H:1159; the
in-window `.fastReread`, M:3162-3232 with `recheck := true`; `HandoverWindow.legacyDecisionStands`). Both are
guarded by `!contOn` (H:1789, H:2113). Reading the gate code, **nothing in the gates depends on the prepare
result in the normal path**: `continuedHistory` (the only consumer of E′ / master_id, M:3357, 3562-3566) is set
only when `fencedOut` is non-empty — a committed replica replacing a stopped successor (H:2105; the sendTargeted
path at H:1930 does not set it). S and E′ are never read by the gates; the history intent holds
`(id, partition, kind, target, binding, fromGen, fromHist, expectedVersion)`, no epoch or sequence
(M:3587). So the same decision can be made before V1 for the continuation, provided the in-window check compares
exactly what the prepare could have changed.

**Before V1** (same tick as the `requested → demoting` step, as `legacyGatesBeforeV1`): decide the gates against
the state V1 will leave (`Handover.apply live e1` with the version `live + 1`, V2's state with `live + 2`), with the
demote reading of the successor, the drain assumed proven, `handoverContinuedHistoryRef := []`. The history
intent is persisted pending (version `live + 2`); the decision is kept in `windowPrecommitRef`
(binding, observation, digest, intent ids, expected version). Make the call independent of `contOn`
(H:1789 drops `!contOn`); precondition unchanged: `act == .send && e1.gen == 0 && successorBinding non-empty`.

**In the window** (row 11, replaced): the commit is taken from the decision only when **all** hold; any other
outcome runs today's full gates (`commitPromote`), unchanged:

| compared | how | why that, and only that |
|---|---|---|
| the entry is the plain continuation | `e1.drainProven && e1.fencedOut.isEmpty && e1.gen == 0` | the exception the decision assumed (proven drain) has happened — V2 is committed only after `draining → preparing`; `fencedOut` ≠ ∅ is the replacement path whose gates read the continued history (E′, master_id) |
| the version V2 takes | `pc.expectedVersion == live + 1` (`legacyDecisionStands`) | the intent was written for that version; a registration in between moves it |
| the cluster map's members | `gateDigest cur ucs` equal | the decision was made on these roles/states/partitions (M:3134-3141 area) |
| the intent is still pending | ids found in the in-memory history store | not dropped, not replaced; the lease holder is the only writer of the record (same argument as `design-handover-window-100ms.md` §4.4) |
| the successor's binding | fresh **pod UID, boot id, copy id** equal to those of the decision | the same pod, process and copy that the pre-V1 reading cleared |
| the successor's reading still allows the commit | `commitDecision (fresh stats) obsN true` | the R3 class after `promote_prepare` is still one the handover accepts; this is the reading that can differ because of the prepare, so it is read **after** it |
| the pod is Ready | read in the same `kubectl get pod` as the UID (`-o jsonpath` of `.metadata.uid` and the Ready condition: one process) | the full gates read Ready fresh; 3088be68's recheck does not — add it there too |

The fresh read is one `kubectl get pod` + one direct stats read, **started beside the `committingReplicas`
write** (row 10) and joined before the commit: the commit is an in-memory change with no effect on any pod, so
"ledger holds the phase before the act" is kept (the write finishes before the commit). Row 9's replica
binding read joins the same `parMap` (the successor is added to it). Critical path: `max(write 225, reads ≈ 150)`.

What stays unchanged and why it is enough: the intent is persisted **before** V1, so in the window there is no
history write (and no resourceVersion race to lose); a failed or refused pre-V1 decision just means the window
runs the full gates as today (3088be68's `fastReread` fallback, which also drops intents a restarted process left
pending, M:3174-3182). Aborts and rollbacks drop the intent: H:1813 (`(winOn || !contOn) && e1.v2.isNone` →
make it unconditional) and H:1538 (`if !contOn then …drop` → unconditional).

Small fix to fold in: the pre-V1 call should remove a pending intent of the same partition/successor that a
crashed process left (`AuthoritativeHistory.windowIntentIds`, S-AH:404) **before** deciding; today the second
`beginIntent` is refused and the window then pays for the full gates.

**Unknown to be verified by the first run, not assumed:** that the successor's binding and `commitDecision` read
the same after `promote_prepare` as before V1 (flared's pending record should be inert until armed,
`design-handover-history-continuation.md` §4-3). If they do not, every window falls back to full gates (safe,
1.7 s slower); the implementation logs the decision's reason per window and the E2E asserts the fast line (§4).

### 2.2 The four status writes (rows 7, 10, 13, 16, plus 18)

Effects that need a ledger entry before them, and why:

| effect | ledger that must hold first | reason |
|---|---|---|
| V1 on the wire | `demoting` (row 1, outside) | restart must roll back or finish |
| `promote_prepare` / `prepare` (pending records, inert, expire at the deadline) | **nothing new** — see below | the records are not authority; a commit needs an `arm`, and `arm` is sent only after row 10 |
| V2 commit (in memory) and anything after | `committingReplicas` + `hid`, `prepared`, S, E′, master_id (row 10) | after any replica commits the handover never goes back; a restart must know the set |
| targeted V2 send / ConfigMap persist | `committingReplicas` + V2 recorded (row 13) | a restart that does not know the version commits another one and the armed replicas refuse it; also the persisted map must not hold a V2 the ledger does not name |
| full V2 publish (successor commits) | `committingReplicas` + V2 recorded (row 13) is **enough** | see row 16 below |

* **Row 16 (`promoting`, V2 recorded) and row 18 (tick-end write) → after the publish.** For a continuation entry
  the ledger state `{committingReplicas, v2 = V2}` and `{promoting, v2 = V2, fullSent = false}` recover the same
  way: `step` maps the first, once every prepared replica reads committed, to `(toPhase promoting, .send)`
  (S:518-519), and the second to `(e, .send)` (S:477) — in both the restart arms the successor (idempotent;
  `refused:no_pending` when it already committed is handled, H:2479-2490, and the entry finishes through the
  `successorArmed = false` path of S:465-466), re-commits the same version (`fixedV`, H:2261-2265) and
  publishes. Replica commit state is read from the replicas (`committedKeys`), not from the ledger. Today's
  crash point "after the targeted send, before row 16" is exactly the first state, so it is already a recovered
  state. The writes move to the place the window-entry path already uses: skip the pre-publish
  `recordBeforeSend` write and the tick-end `persist out` for an entry whose V2 is published in this tick, and
  write it with `status write (after V2)` (H:2536-2537, today `winV2` only). The in-memory `handoverRef` is set
  at the tick end anyway (H:2359, 2588), so the node guard and `frozenKeys` in this process see `promoting`
  immediately. **Saves ≈ 225 + 270 ms.**
  **Condition 2 (the reviewer's): the moved writes are acceptable only if (i) the durable V2 always precedes
  them and (ii) a restart can only re-send the same V2.** (i) is by construction: row 13 (`committingReplicas`,
  `v2 = Some V2`, `durable e1` H:1994) is a precondition of the targeted send (the send is skipped when it fails:
  `e1 := e; act := .none`, H:1996-2000 area), of the replicas' commit and of the successor's arm, and the moved
  writes are issued after the publish in the same tick, so they cannot be reached with V2 unrecorded; a code
  assertion `assert (e1.v2.isSome)` guards the write-after-publish call, and a unit test (U5) pins it. (ii): after
  row 13 the ledger names V2 and the entry holds `hid`, `prepared`, S, E′; every restart arm of the table below
  re-arms with `armCmd hid v2` for the **recorded** V2 (H:1962, 2269: `fixedV`, H:2261-2265) or, when the
  recorded V2 never left (live map lacks it), goes through §2.7's gated retry, which re-arms the replicas for the
  version it then commits (flared refuses an arm once committed, so no replica can hold two versions). A
  restart therefore never commits a version the ledger does not name, and never a second V2 for a replica that has
  committed the first (`refused:no_pending`, H:2479-2490, ends in the same-version re-publish).
  The crash boundaries and what each test asserts are in the table and in §4 M1–M4.
* **Row 7 (`preparing`) — P-A, recommended, on the two conditions below.**
  *P-A: drop the write.* The ledger stays `demoting` through the drain and the prepare; the first write after row 1
  is row 10 (`committingReplicas` + `hid`).
  **Condition (a): the hid is uniquely re-derivable from the demoting record.** `handoverId partition attempt
  demotedMs = "p{partition}-a{attempt}-{demotedMs}"` (HistoryContinuation.lean:113; used at H:390, 755, 1055,
  2209, 2251). `partition` and `attempt` are in the entry from `requested`; `demotedMs := o.nowMs` is set by the
  same `step` that makes `requested → demoting` (S:405-407) and is persisted by row 1 (`recordBeforeSend`,
  `demoting` is written before V1 may leave). Nothing after row 1 changes the three fields except
  `restartAfterDemote` (S:852: `attempt + 1`, `demotedMs := 0`), which therefore must discard **first** (§2.6
  path 9). Uniqueness: two live attempts of one partition differ in `attempt`; two entries of one attempt
  (after a ledger loss) differ in `demotedMs` (a millisecond clock of a leader that has just read the
  ledger). A restarted operator re-derives the same hid from the stored `demoting` entry, so its repeated
  `promote_prepare`/`prepare` is the same idempotent request (`design-handover-history-continuation.md` §4-3).
  `hid` itself stays empty in the ledger until row 10 (`afterPrepare`, S:640-649), exactly as today before the
  prepare returns.
  **Condition (b): after V1, every abort or rollback path discards the derived hid on the successor and the
  replicas, and no pending hid remains.** Today the discard exists only where a ledger `hid` or the
  `rollingBack` branch gives it a trigger (H:2209 gated by `!e1.hid.isEmpty`, H:2251 only for `rollingBack`,
  H:1942/1910/1983 for the prepared set). With P-A `e1.hid` and `e1.prepared` are empty before row 10, so those
  guards would skip the discard. §2.6 enumerates the nine paths after V1 and defines **one function**,
  `discardDerivedHid`, called on each; its targets are **every flared pod in the current pod list** (not only
  `prepared` ∪ slaves: with P-A the operator does not know which replica got `prepare`) — a stale pending on
  a pod that has since left the partition would otherwise stay; the broadcast is idempotent (a pod without the
  pending answers `refused:no_pending`, `discardHistory` H:365-368 logs it) and runs **after** V1′ is sent or
  where V1′ is not sent (pending records are inert without an arm, so the order is free and the rollback's window
  is not lengthened). A discard that is not confirmed everywhere is repeated each tick while the entry is
  `rollingBack`/`aborted` with `v1.isSome` and kept until it is (in memory: `discardedHidRef : (hid → pods)`; after
  a restart it is sent again, idempotent). **The next attempt does not start before the previous hid's discard is
  confirmed on every pod in the list, or the pending's own deadline `demotedMs + handoverMs + pendingGraceMs`
  (S:210) has passed** — so a stale pending never meets the next `promote_prepare` as `another_pending`.
  Residual: a pod unreachable at every try keeps a pending record that is inert (no arm can reference it:
  the next attempt has another hid) and is dropped by flared at the deadline and at its restart
  (`design-handover-history-continuation.md` §4-3, "期限が切れた pending は、起動時と定期的に捨てる"). The E2E
  checks the observable consequence (§4 C1–C6): after the abort/rollback no pod reports a pending for the
  hid and the next attempt's prepare is not `another_pending`.
  *P-B (conservative): keep the write.* It already runs beside the prepare's reads, so what it costs in the window
  is `write − reads ≈ 175 ms` when the lease prefetch (H:1555) has the reading (225 ms patch) and ≈ 500 ms when
  it does not. **P-B is safe, but it is ≈ 2.2 s at 2× the measured API latency (§3), so it misses the 2 s
  target there; it is the fallback if the reviewer rejects P-A, and then the target is met only on a runner whose
  API latency is not worse than the one measured.**
* **Rows 10 and 13 stay two writes.** Merging them needs V2's version before the V2 commit, i.e. a "v2 recorded
  before it is committed" ledger state. That state is dangerous with the existing retry path: a restart with
  `v2 = Some` and a live map that lacks V2 goes to `targetedRetryDue` (S:656), which commits `live + 1`
  **without the promotion gates** (H:2046-2049). That bypass already exists today after a crash between rows 13
  and 14 and is **fixed by this design (§2.7)**, not left in place; merging 10 and 13 stays rejected because it
  would make the state reachable without any crash.
  What is done instead: row 13 becomes cheap (≈ 225 ms) because the 1681 ms gap that made the lease reading
  stale is gone (`leaseReusable`, 1.5 s).
* **Also not proposed: persist V2's ConfigMap beside row 13.** It would save ≈ 225 ms, but it creates the state
  "persisted map holds V2, ledger does not name it": a restart then sees a live map that already promotes the
  successor while the entry is `committingReplicas`, v2 none; `commitPromote` finds nothing to promote, reads that
  as refused and rolls back to the old master with the successor still a master in the map. The window design's
  `adoptLiveV2` (H:1496) would have to be generalised first.

**Crash table, before and after.** "Restart" = the operator or its leader term ends at that point; a new process
reads `status.handovers`, the node-map ConfigMap, the history record and the nodes.

| crash after | ledger (before → after) | restarted operator, before | restarted operator, after |
|---|---|---|---|
| pre-V1 decision, intent pending (new) | `requested` | — (no decision was made) | `requested`: decides again; drops the stale pending intent first (§2.1) |
| row 1 | `demoting`, v1 none | send V1 | same; the decision of the dead process is lost: in-window **full gates** (correct, ≈ 1.7 s slower) |
| V1 published (row 4) | `demoting`, v1 recorded | map version ≥ V1 → `draining` → drained → `preparing` + `.prepare` | same |
| row 7 (before) / nothing (after) | `preparing` → `demoting` | `preparing`: prepare again, idempotent per hid | `demoting`: same path to `preparing`: prepare again, idempotent per derived hid |
| `promote_prepare` sent, before row 10 | `preparing` → `demoting` | prepare again; rollback → discard (H:2247) | prepare again; rollback or abort → **discard the derived hid** (new); old pending expires at the deadline anyway |
| row 10 | `committingReplicas`, v2 none | `.sendTargeted`: re-read bindings, **full gates**, commit, row 13 | same (the decision is in the dead process's memory) |
| gates passed, commit in memory | `committingReplicas`, v2 none | as above | as above (nothing was sent) |
| `V2 recorded` write done (row 13), live map still V1 | `committingReplicas`, v2 recorded | live map = persisted V1: targeted send publishes V1, `targetedCarried` false → `targetedRetryDue` commits `live + 1` **without the gates** (**P1, existing bypass**) | **gated retry (§2.7)**: no in-process gate decision for this V2 → the retry re-runs the full promotion gates for `live + 1`, then arms and commits; a refusal rolls back (no replica committed) — never a commit without the gates |
| persist V2 done, before the send | same | live map = V2 → targeted send carries it | same |
| targeted V2 sent, replicas may have committed | `committingReplicas`, v2 | reads `committedKeys` from the replicas → all committed → `promoting` + `.send` | same |
| row 16 (before) / nothing (after): crash **before** the moved write | `promoting` v2 → `committingReplicas` v2 | `promoting`, `!fullSent` → `.send`: arm successor, publish | `committingReplicas`, replicas read committed → `promoting` + `.send`: same arm and publish, **the same recorded V2** (`fixedV`). **Equivalence is a unit test (U2) and an E2E (M1)** |
| the successor armed (row 17) | same as the previous row | same | same; the arm is idempotent for the same hid/V2 (arm of a committed record answers `refused:no_pending`, H:2479) |
| full V2 published, **before** the tick-end / after-V2 write (the moved write) | `promoting` fullSent (before: tick-end write ran **before** the publish) / `committingReplicas` v2 (after) | `fullSent` set: waits for all pods at V2 + successor master (`done`), the pass re-sends the live map to a pod that missed it | `!fullSent`: `.send` again: arm → `refused:no_pending` (already committed) → the same V2 is re-published, finishes via S:465-466. Slightly more conservative (a re-send), same end state (M2) |
| crash **after** the moved write | `promoting` fullSent | — | recorded; `done` as before (M3) |
| crash while the moved write itself fails (API error) | `committingReplicas` v2 | — | the write is retried next tick (`recordBeforeSend`'s failure branch is not taken: the publish has already happened and is not undone; the entry stays as it was, the in-memory `handoverRef` has `promoting`); the pass re-sends the same V2 at most (M4) |

Rollbacks and aborts: before V2 is committed the in-window decision is dropped with its intent (§2.1); after the
first replica commits there is no rollback (S:521). Neither changes.

### 2.6 Every abort and rollback path after V1, and the discard on each (condition 1)

"After V1" = the ledger entry has `v1.isSome`: V1 may have reached a pod. Before V1 nothing was prepared (the
prepare needs L, readable only after V1), so no path before V1 can leave a pending record. P-A makes the
ledger's `hid`/`prepared` empty until row 10, so each path below must name the **derived** hid
`h = handoverId e.partition e.attempt e.demotedMs` and call `discardDerivedHid ns e` (new, one function; targets
= every flared pod in the pass's pod list; sends `HandoverDrive.discardCmd h`; records the result per pod in
`discardedHidRef`; `discardHistory`, H:365). Ledger state at the abort, then the path:

| # | path (after V1, before V2 is committed unless said) | code | discard today | with P-A |
|---|---|---|---|---|
| 1 | `demoting`/`draining`: successor no longer eligible → `aborted`, `.send` V1′ | S:425-426 | none (no prepare yet, so none needed) **unless** a crashed prepare left a pending (the ledger is `demoting` under P-A) | `discardDerivedHid` after V1′ |
| 2 | successor's pod/process/copy changed since the demote → `aborted` | S:427-428, S:457 (`promoting`, v2 none) | none | same |
| 3 | old master restarted (counters not comparable) → `aborted` | S:429-430 | none | same |
| 4 | not drained in time → `aborted` (`demoting`, `draining`) | S:436-451 | none | same |
| 5 | `preparing`: prepare cannot go on (successor, old master, deadline) → `rollingBack`, V1′ | S:502-508; the prepare's own `fallback` discards on its failure (H:387-394) | only the `rollingBack` branch, `contOn` (H:2247-2252) | the branch calls `discardDerivedHid` (the old call's target list `successor :: slaves ++ prepared` becomes the pod list) |
| 6 | `committingReplicas`, V2 not committed: gates refuse → `rollingBack`, or `aborted` (old master gone) | H:1942-1952 (`discardHistory ns hid (successor :: prepared)`) ; the window-less refusal H:2152-2158 (`aborted`, `.send` V1′, **no discard**) | the first yes, the second no | both: `discardDerivedHid` (the second is a new call) |
| 7 | `committingReplicas`, zero commit proven at the deadline → `rollingBack` | S:532-533 → H:2247-2252 | yes (`rollingBack` branch) | same function |
| 8 | old master pod gone/replaced: `aborted noRollback` (no V1′, `.finish`) from `demoting`/`draining`/`rollingBack` | S:422-424, S:547-548 | none | **new**: `discardDerivedHid` on the `.finish` path (the pending of a crashed prepare would otherwise only expire) |
| 9 | old master terminating, no rollback map: `restartAfterDemote` (attempt + 1, `demotedMs := 0`, `hid := ""`), or `abandonRollback` | H:2208-2214 (`discardHistory` guarded by `contOn && !e1.hid.isEmpty`), S:852, S:861-863 | only if the ledger has a hid | the guard becomes `e1.v1.isSome`; the discard uses the hid of the **old** attempt and runs **before** the entry is reset (`restartAfterDemote` clears the three fields it is derived from) |
| 10 | leader change / operator restart finds `rollingBack`/`aborted` with `v1.isSome` | the same arms of `step`: S:541-550 `rollingBack`, S:551-556 `aborted` | the `rollingBack` branch only | the discard is part of every `.send` of V1′ and of every `.finish` of an entry with `v1.isSome && vBack` unset or noRollback — i.e. it does not depend on a flag from the dead process (derivation needs only the stored entry) |
| 11 | the retry after an abort (`Handover.retryDue` → attempt + 1, H:1266-1283, S:779-807) | the new attempt builds its own hid | n/a | **gated**: the retry's `requested → demoting` waits until `discardedHidRef` shows the previous hid confirmed on every pod of the list, or the pending's deadline `demotedMs + handoverMs + pendingGraceMs` has passed |

After V2 is committed and any replica committed, there is no rollback (S:521-533, "some committed: never back to
the old master") and the pending is consumed by the commit, so nothing is left to discard; a replica dropped from
the continuation (`dropChanged`, H:1900-1912; failed arm, H:1975-1984) already has `discardHistory` of its own.

The `committingReplicas` "dropped, then nothing prepared" exits (H:1909-1913) and the in-window abort (§2.1:
`winCommit (.drop …)`, H:1813, 1538) discard the **gate-intent** (authoritative-history intent), a different record;
they do not replace the above, and both are made unconditional by §2.1.

**Tests for this section** (§4): unit U3 — for each of paths 1–11 the pure decision function returns a discard of
exactly `handoverId p attempt demotedMs` and for the entry shape the path produces (hid and prepared empty);
U4 — path 11 does not open the next attempt while the previous discard is unconfirmed and does once the deadline
passed. E2E C1–C6 crash the operator at each boundary after V1 (before row 10, after `promote_prepare`, between
`promote_prepare` and `prepare` on the replicas, after the prepare but before row 10, after row 10, after the
gates) and then force the abort or rollback; they assert **no pod reports a pending for the hid** (the pods'
`stats` carries `history_pending`: `-` when none, as read by `contReading`, H:1990 area) and that the next
attempt's `promote_prepare` is not `another_pending`.

### 2.7 P1: the retry after `V2 recorded` must pass the gates (condition 4)

**The defect (exists on `9618a40c`, independent of this design).** After row 13 the ledger holds
`{committingReplicas, v2 = V2, hid, prepared}`. If the targeted send does not carry V2 — the live map is still V1
because the process died or the persist/publish was skipped (`targetedCarried` false, H:2011-2015) — the round
takes `Handover.targetedRetryDue` (S:656: `tries < armRetryMax && committingReplicas && hid ≠ "" && v2.isSome &&
some prepared uncommitted`), re-arms the replicas for `live + 1` (H:2036-2040) and **commits `live + 1` with
`Handover.armRetryCommit` + `Handover.apply` inside `stateRef.modifyGet` (H:2046-2050), i.e. a map that makes the
successor master with none of the gates** (Ready, R3 class, pod/process/copy binding, the authoritative-history
intent). A restarted operator reaches it with an empty in-memory state, so the gate decision of the dead process
is not there to rely on; and it is reachable in-process when a registration moved the live map after the V2 commit.

**Two fixes were considered.**

* *Option F1 — recovery re-runs the full gates (chosen).* The retry commits `live + 1` only through
  `commitPromote` (the same gates as row 11 / `commitChecked`, M:3240-3671) with `expectedVersion = liveV + 1`:
  arm for `liveV + 1` (as today), then gates + in-memory commit of exactly `liveV + 1` (the existing check
  `armRetryCommit liveV cur.nodeMapVersion`, S:629, stays as the second half), then `durable e1` (V2 recorded =
  `live + 1`) and send. The history intent of the dead process was written for the old V2; the retry's gates
  persist a new intent for `liveV + 1` (the same step as in the full gates; a stale pending intent of the same
  partition/successor is dropped first, §2.1). A **refusal** is the existing pre-commit refusal: no replica has
  committed (the retry reads `committedKeys` first, H:2030-2034, and a committed replica is left alone), so it
  takes the H:1942-1952 branch: `discardDerivedHid`, `rollingBack`/`aborted`, V1′. If a replica **has** committed
  (the map arrived before the crash), the retry does not run at all (it is "every prepared replica already
  committed", H:2042-2044) and the entry goes on through the `committed ⇒ promoting` arm, whose full publish
  carries the already-committed V2 — no new commit exists to gate.
  Cost: ≈ 1.7 s of gates **in the retry only**; the ordinary window never takes this path (the in-window commit
  already holds a V2 that was gated before it was recorded), so the 2 s target is unaffected.
* *Option F2 — a durable gate-decision proof, checked by the retry (rejected).* A record written **before**
  `V2 recorded` (best: as fields of the same row-13 write, so no extra round trip) binding: the version V2
  (`expectedVersion`), the successor's pod UID, boot id and copy id, the `gateDigest` of the cluster map, the
  intent ids, the decision time; the retry would accept it if the version, binding and digest still match
  and the proof is younger than T. It is invalidated by: a different live version, any registration (digest),
  a successor pod/process/copy change, age, and any abort/rollback of the entry. Reasons against: (1) the proof
  is a **cache of a decision whose inputs are not frozen** — R3 class and Ready are readings, so the retry would
  re-read them anyway (the same reads as the in-window check, ≈ 150 ms) and the proof would only skip the
  intent persist; (2) the proof can become stale in ways we do not enumerate (history record changed by
  another writer, the successor's pending intent expired), and a wrong accept is an authority fault, a wrong
  refusal is only a slower window; (3) it adds a ledger schema field, its JSON round trip and an invalidation
  protocol to every abort path of §2.6; (4) the gain is limited to the **recovery** window, which is excluded
  from the 2 s target anyway (below). F1 has no new durable state and cannot be weaker than the gates.

**What F1 changes in the code.** (a) H:2046-2050: the `stateRef.modifyGet … armRetryCommit` becomes
`commitPromote` on `Handover.apply cur xs` with the version pinned to `liveV + 1` (the version check is kept), the
result checked as at H:1932-1938 (`ok && promoted`); (b) the `tries`/`armRetryMax` bound stays; the gates are
inside the bound, `bound` is the pass's wall limit, which the 1.7 s fits (verify: `armRetryMax`, pass bound);
(c) a refusal in the retry takes the refusal branch of H:1939-1952; (d) a log line
`HANDOVER p{n}: retry commit of v{liveV+1} passed the promotion gates` / `…was refused…`, which the E2E asserts.
No flag: the old no-gates commit is removed, not kept behind one.
**A second site of the same defect, found while enumerating:** the `promoting` full-send retry
(`armRetryDue`, S:616-618; commit at H:2494-2498, `armRetryCommit` + `Handover.apply`, inside the
`reopenUnsentFullSend` loop H:2450-2520) commits `live + 1` for the **successor's own promotion** without the
gates when a registration moved the live map after the V2 commit. It is reachable in-process and, with the
tick-end write moved after the publish (§2.2), also after a restart. The same fix applies: that commit goes through
the gated commit function too. There a refusal cannot roll back (the replicas committed): it takes the
`fencedOut`-style hold (H:2140-2147, `HALTED`, nothing promoted, nothing rolled back, asked again next tick), the
existing behaviour for "gates refused after commits". The implementation puts the commit behind **one function**
(`commitRetryVersion`), and U8 asserts it is the only caller of `armRetryCommit`.

**The recovery window is an exception to the 2 s target.** After an operator crash, a leader change or a skipped
send, the window that follows `V2 recorded` includes: the restart/takeover (leader lease: the E2E's
`leasetakeover` suites already allow it), a tick, the committed-read, the arm, and the full gates
(≈ 1.7 s measured on the continuation in 49226990006, row 11). Expected bound: **takeover time + ≈ 2–3 s**;
unmeasured. It is not claimed to be under 2 s and the E2E suites that kill the operator keep their allowance
(§5). The 2 s target applies to a window run by one operator process without interruption.

**Tests (§4 R1–R3, U8).** R1: crash the operator right after the `V2 recorded` write (seam
`after-v2-recorded`) with the live map still V1; restart; **make the gates refuse** (replace the successor's pod
while the operator is down: binding mismatch) — assert the log has no `committed as v… (retry` line, the
successor is never master in any map the pods hold, the entry ends `aborted`/rolled back to the old master, no
pending hid remains, ACK loss 0. R2: same crash, successor unchanged — assert the retry log shows the gates ran
(`passed the promotion gates`) **before** `V2 committed … (retry`, and the handover completes with the
continuation. R3: the in-process arm — a node registration right after the V2 commit moves the live map; the
retry must run the gates (a unit test models it as `step` + the commit function over a ledger in that state:
U8 asserts that the only function that commits a retry version is the gated one).

### 2.3 Targeted V2 send, 752 ms (row 14)

It waits on three things, in this order (M:2942-3060): the lease fence (free: the reading of row 13's write
stands — but see "row 13 slow" above: when the reading is stale it is `holdLeaseNow`, a renew + read), then
`updateFlaredConfigMap` — write a temp file and run `kubectl apply -f` (a client-side apply: a GET and a PATCH
and the last-applied annotation) — beside the pod list (3088be68 made the list a parallel task, M:2972-2985), then
the broadcast to one pod (≈ 16 ms) and the confirm. The persist is the cost; the poll in row 15 is one read.

* Persist with one request: `kubectl patch configmap <name> --type=merge -p '{"data":{"nodeMap":…}}'` (one round
  trip, no temp file, no annotation), falling back to the existing create/apply on `NotFound` (first build).
  Same stored value, same ordering (persisted before the send, SAF-09). Expected ≈ −1 round trip, 752 → ≈ 350–450.
* The persist and the ledger write of row 13 stay sequential (§2.2). Nothing else is waited on.

### 2.4 V1 publish (row 4) and the tick after it (row 5)

**Does 3088be68's prewarm apply to the continuation? Yes.** `if !v1Sent.isEmpty then prewarm` (H:2405) is
unconditional (the commit message says "in every sequence"); the V1 map's version is the live version at that
point (H:2279 commits V1 in memory first), so `persistedCovers` holds in the publish, the lease reading stands
(`leaseFenceNow`), and `listFlaredPodsRecent` finds the prewarm's list. The ≈ 1400 ms of V1 in 49226990006 (lease
+ ConfigMap write with its `--dry-run` process + pod list, all inside the window) predates 3088be68; what is left
of V1 should be the broadcast (16 ms) plus the hold/gate bookkeeping. **Measure it** — the line is
`WINDOW TIMING: V1 publish took N ms` (H:2430) and `PUBLISH TIMING` (M:3033); the E2E of 3088be68 will show it
for the continuation suites if they were included in the four runs; they were not (the continuation suites are
not in the 12).

Row 5 is **not** covered by the prewarm and is the next largest block that is not an API write on the critical
path of anything but itself: after the V1 publish the loop body is run again, which does `IO.sleep 100` and a
`kubectl get pods` (H:1404-1419) before it reads the old master and decides `draining`. `immediate`
(H:1312, 1402) exists to skip exactly that and is set only by the 100 ms window (H:2553).

* **The 100 ms sleep goes** (reviewer: allowed). `immediate := true` after a V1 publish in the continuation
  sequence (H:1312, 1402). Saves ≈ 100 ms.
* **A pod list up to 1 s old is a HINT for candidate destinations, never evidence** (reviewer condition 3). Rule,
  to be a type, not a comment: the list the tick uses after V1 is `Hint (List PodInfo)` (≤ 1000 ms, the
  prewarm's `listFlaredPodsRecent`), and the only functions that accept a `Hint` are "where to send" ones (the
  pod IP/name for a stats read, `prepare`, the targeted send, the discard of §2.6). It is **not** an input to:
  the drain proof (`drainClean`, `inFlightToSuccessor`, counters — those come from stats read from the
  process that answers), `Ready` (§2.1 reads it in the same `kubectl get pod` as the UID), the UID/binding of the old
  master (`oldSameProcess`, `isOldPod`) or of the successor (`succPod.uid`, `contBinding`), or the identity
  of the master (`oldMaster` = the entry's `oldUid`, compared with a fresh UID). Those are taken from a **fresh**
  read in the same tick: one `kubectl get pods -o …` of the (at most three) pods involved by name — the old
  master, the successor, the prepared replicas — started in parallel with the stats reads, joined before the
  drain proof; or, when it has not finished, the tick uses the full list read (today's behaviour). A hint that
  disagrees with the fresh read (UID differs, pod absent, IP differs, address does not answer, boot/copy id
  from the stats differs from the entry's binding) is discarded and the **full gates** run (the §2.1 fallback);
  a **read failure** of the fresh read is treated the same way (no proof from a hint alone). Consequences: the
  saving is the 100 ms sleep plus the list (≈ 180 ms) only where the fresh read of three named pods is in
  parallel with the stats reads (it adds no sequential round trip: ≈ 0 on the critical path beyond the stats
  reads that were there). The arguments for the two cases the reviewer named: **pod IP reuse** — the stats
  address from the hint may now belong to another pod: the reply carries that pod's boot id and copy id, which
  the binding compares with the entry's; a different pod does not match, so the reading is `mismatch`, not
  `proven`; **pod replacement between the list and the send** — the send (`prepare`, targeted V2, `arm`) goes to
  the hinted IP: it is addressed by the `hid` and the replica's armed record, and a replacement pod has no such
  pending record (`refused:no_pending`/`not_prepared` → dropped from the continuation, H:1975-1984); a replacement
  successor fails `successorChanged` against the fresh UID (S:427-428, 457) and aborts through §2.6 path 2. Tests
  U6–U7 and E2E H1–H2 (§4).

### 2.5 Small items

* The Ready read and the UID in one `kubectl` call (§2.1).
* A `stepTimed` label on the tick-end `persist out` (now after the publish) and on the lease read inside each
  status write, so the next log separates "write" from "lease read before the write" for rows 10, 13, 16/18.

## 3. Expected window after the change

Estimates, **not measured**. Assumptions: a CAS patch with the lease reading standing ≈ 225 ms (rows 10, 16),
`kubectl get` ≈ 180 ms, a node read or send ≈ 10 ms. Ranges are the two runs.

| row | now | after | note |
|---|---|---|---|
| 4 V1 publish | ≈ 1400 (before 3088be68) | ≈ 30–60 | prewarm; unmeasured on the continuation |
| 5 tick head | ≈ 215 | ≈ 30–60 (no sleep; hint list; fresh read of ≤ 3 named pods beside the stats reads) | ≈ 110 if the fresh read is not finished and the full list is read (§2.4) |
| 6 drain | 0–20 | 0–20 | inherent: forwards in flight; grows with write load |
| 7 `preparing` write | 553 / 577 | 0 (P-A) / ≈ 175 (P-B) | P-A plus the discards of §2.6 happen outside the window (after V1′ or on abort) |
| 8 prepare | 75 / 102 | 75–100 | inherent (needs L after V1) |
| 9+10 binding read ‖ `committingReplicas` write | 14 + 228 | ≈ 230 | reads (incl. successor UID/Ready/stats) beside the write |
| 11 gates | 1681 / 1358 | ≈ 0 on the critical path | joined with the row above |
| 12 arm | 3 / 9 | 3–9 | |
| 13 `V2 recorded` write | 928 / 671 | ≈ 225 | lease reading stands |
| 14 targeted send | 752 / 940 | ≈ 350–450 | one-request persist; pod list (hint) beside |
| 15 read after send | 11 | 11 (first read; the loop polls every 150 ms if not committed) | |
| 16 `promoting` write | 225 / 251 | 0 (after the publish; durable V2 of row 13 precedes) | |
| 17 arm successor | 8 | 8 | |
| 18 tick-end write | ≈ 270 | 0 (after the publish) | |
| P1 retry gates (§2.7) | — | 0 in the ordinary window | only the **recovery** window pays ≈ 1700 (full gates), excluded from the target |
| 19 final publish | 17 / 58 | 17–60 | |
| **total** | **6407 / 7038** | **≈ 1.1 s (P-A) · ≈ 1.3 s (P-B)** | |

Sensitivity: the sequential API calls left are `committingReplicas` write, `V2 recorded` write, the V2
persist (and, with P-B, `preparing`). At twice the measured API latency (patch 450, persist ≈ 800) the window is
≈ 1.9 s (P-A) / ≈ 2.2 s (P-B): **P-B misses the 2 s target at 2× API latency; P-A has little margin on a slow API
server.** (Unmeasured: all figures are arithmetic on the two runs of §1.)

Everything in this section is an **estimate**, not a measurement; none of §2's changes has been run. Unmeasured,
and to be read from the first run (the first implementation run reports these before any claim): V1 publish after 3088be68 on the continuation path; the split of the
≈ 215 ms tick head; the lease read inside each write (so the 225 ms assumption); whether the pre-V1 decision is
taken in the window (§2.1); the persist after the one-request change; the unlogged write (row 18).

## 4. Tests

Unit (`FlareOperatorTests/UnitTestsHandoverWindow.lean` and `UnitTestsHandover*.lean`). Names are the new tests:

* U1 `legacyDecisionStands_continuation`: wrong version, changed binding, decision no longer allowed, a Ready
  flip (new field), `fencedOut ≠ ∅`, `¬drainProven` → full gates (extends the 2 existing cases).
* U2 `recovery_equivalence_committing_vs_promoting`: `step cfg {committingReplicas, v2 = V2, prepared ⊆
  committed}` = `(toPhase promoting, .send)` and `step cfg {promoting, v2, hid, ¬fullSent}` = `(e, .send)`,
  followed by the same arm/publish actions in a pure model of the tick, from a ledger JSON round trip; asserts the
  version used is the recorded V2 in both.
* U3 `discard_on_every_abort_path_after_v1`: for each of §2.6 paths 1–11 (the entry shape the path produces,
  `hid = ""`, `prepared = []`) the pure decision returns a discard of exactly `handoverId p attempt demotedMs`
  with the pod-list targets; one entry with V2 committed and a replica committed returns none.
* U4 `retry_waits_for_discard_confirmation`: path 11 does not open attempt n+1 while `discardedHidRef` lacks
  a pod, does when confirmed, and does when `demotedMs + handoverMs + pendingGraceMs` has passed.
* U5 `write_placement_after_publish`: a pure function of `(act, entry, v2Sent)`: no `durable` before the
  publish, exactly one after it, and **never reachable with `v2 = none`** (the assertion of §2.2).
* U6 `hint_never_evidence`: the type-level rule of §2.4 as a test: the drain-proof, Ready, UID/binding and master
  identity functions are given a fresh reading only; a `Hint` stand-in compiles only for the destination
  functions; a mismatching hint (UID, IP, absent pod) → full gates; a failing fresh read → full gates.
* U7 `pod_ip_reuse_and_replacement`: the successor's address in the hint answers with another pod's boot/copy id
  → reading `mismatch` (not `proven`); the fresh UID differs from the entry's → `successorChanged` → abort path 2.
* U8 `retry_commit_only_through_gates`: over a ledger `{committingReplicas, v2 = V2}` with the live map at V1 (and
  over `{promoting, v2, ¬fullSent}` after a registration), the only function that commits a retry version is the
  gated `commitRetryVersion`; with the gate decision "refuse" no version is committed and the entry goes to the
  refusal outcome (rollback before any commit, hold after one); `armRetryCommit` has no other caller.
* U9 `pre_v1_intent_cleanup`: a stale pending intent of the same successor is removed before the new intent
  begins; `expectedVersion = live + 2`; dropped on `aborted`/`rollingBack` also with the continuation on.

E2E (`-f` suites of `reports/e2e-list.txt`, names verbatim).

* **Latency, the target:** `node-ops-switch-tmpfs-continuation-delete`, `node-ops-switch-tmpfs-continuation-cordon-master`,
  with `absentBoundMs` for the continuation set to `HandoverWindow.windowBoundMs` (2000) at `NodeOpsSwitch.lean:279`
  and `continuationWindowBoundMs` (HandoverWindow.lean:122) replaced; the per-request client-latency verdict
  (814c18af) stays. The operator log must show the fast line `promoting map commit (gates decided before V1,
  successor re-read)`, so a silent fallback to the full gates fails the suite.
* **Continuation behaviour, must stay green:** `history-continuation-handover`,
  `history-continuation-handover-follow-off`, `history-continuation-handover-rolling`,
  `history-continuation-handover-load`, `-load-delayed`, `-load-restart`, `-load-expired`, `-load-dropped`,
  `history-continuation-wal-pin-restart`, `history-continuation-recovery-replace`,
  `history-continuation-recovery-unfenced`, `history-continuation-recovery-breakglass`,
  `history-continuation-recovery-operator-restart`.
* **Abort / V1′ / no-V1 cases that share the code:** `node-ops-switch-abortretry`, `-abortexhaust`,
  `-rollbackloss`, `-savefail`, `-leasetakeover`, `-observefail`, `-node-guard` and their `node-ops-switch-tmpfs-…`
  variants (abortretry is the main check of §2.6 path 11: the second attempt's prepare is not `another_pending`).
* **Ordinary sequence of 3088be68** (shared Ready read, one-request persist, intent clean-up):
  `node-ops-switch-delete`, `-rolling`, `-rollboth`, `-drain`, `-helm-upgrade`,
  `node-ops-switch-tmpfs-delete`, `-tmpfs-rolling`, `-tmpfs-rollboth`, `-tmpfs-drain`, `-tmpfs-helm-upgrade`,
  `-tmpfs-cordon-master`.

**New crash/retry E2E.** Seam: the existing `windowSeam` (H:569, `FLARE_TEST_WINDOW_PAUSE_DIR`, inert in production)
gets new names, or the harness kills the operator on a marker log line. Each is a new case of
`NodeOpsSwitch.lean` (tmpfs, history continuation on) unless said.

*C — no pending hid after an abort/rollback (condition 1).* Crash at each boundary after V1, then force an abort
(old master pod restarted / successor deleted) or a rollback (gates refused), restart, finish. Assertions in all:
every pod's `stats` shows `history_pending = -` for the hid; `history discard <hid>` is in the log for the
successor and each replica (or `refused:no_pending`); the next attempt's `promote_prepare` is not
`another_pending`; ACK loss 0; one master.

| id | crash after | then |
|---|---|---|
| C1 | V1 published, before the prepare | successor deleted → abort path 2 |
| C2 | `promote_prepare` sent, `prepare` not | rollback (gates refused by a test seam on the promotion) → path 6 |
| C3 | `prepare` on the replicas done, before row 10 (the P-A state) | old master pod restarted → path 3 |
| C4 | row 10 written, before the gates | rollback → path 6 |
| C5 | gates passed in memory, before row 13 | operator kill, old master terminating → path 9 (`restartAfterDemote`; the hid of the **old** attempt is discarded before the reset) |
| C6 | `prepare` done | old master pod deleted (gone) → path 8 (`noRollback`, `.finish`) |

*M — moved writes (condition 2).* Crash at each boundary, restart, assert end state `done`, exactly one master,
every key present, the committed replica keeps its copy (the continuation holds), **the version the restarted
operator publishes equals the version in the `V2 recorded` write** (log), no second `V2 committed`:

| id | crash | extra assertion |
|---|---|---|
| M1 | after the targeted V2 send, before any `promoting` write | restart goes `committingReplicas → promoting` by the replicas' reading; same arm and publish |
| M2 | after the full V2 publish, before the moved write | `arm → refused:no_pending`, the same V2 re-published, `done` |
| M3 | after the moved write | `done`, nothing re-sent |
| M4 | the moved write fails (API error seam, extends `FLARE_TEST_HANDOVER_SAVE_FAIL_FILE` to the post-publish write) | the entry is not rolled back (V2 is out), the write is retried next tick, ends `done` |

*R — the gated retry (condition 4).* Seam `after-v2-recorded`: pause right after the `V2 recorded` write, live map
still V1.

* R1 `…-retry-refused-without-gates`: kill the operator at the seam; while it is down replace the successor pod
  (binding mismatch); restart. Asserts: **no** `V2 committed as v… (retry` line; no map held by any pod has the
  successor as master; the entry rolls back to the old master (path 6) with the discard; ACK loss 0. (This is
  the test that fails on `9618a40c`: there the retry commits.)
* R2 `…-retry-runs-gates`: same crash, successor unchanged. Asserts `retry commit of v… passed the promotion
  gates` precedes `V2 committed as v… (retry`; the handover completes with the continuation; the window of this
  recovery is logged and reported as an exception (not asserted under 2 s; asserted under the bound of §2.7 only
  after measurement).
* R3 `…-retry-registration`: no crash: a node registration moves the live map between the V2 commit and the
  retry (the harness registers a node at the seam); asserts the in-process retry runs the gates (same log line),
  for the `committingReplicas` retry **and** the `promoting` full-send retry (H:2494).

*H — the hint (condition 3).* H1 `…-hint-pod-ip-reuse`: the harness makes the successor's IP in the hint answer for
another pod (a pod replaced in the window of the list, same IP via the test seam of the pod-list reader);
asserts full gates ran (log), nothing was proven from the hint, the end state is correct (completed or rolled
back, never a handover to the wrong pod). H2 `…-hint-pod-replaced`: the successor pod is replaced between the list
and the send; asserts abort path 2 (`the successor's pod, process or copy changed`), rollback, no pending hid.

Not tested by anything today and needed: that a V1 or V2 publish after a status-write failure does not run ahead
of the ledger — `node-ops-switch-savefail` covers the `demoting` write only; M4 plus a variant for row 13.

## 5. What cannot get under 2 s without weakening a guarantee

* **Three sequential API writes remain in the window**: `committingReplicas` (after the prepare's results exist),
  `V2 recorded` (before V2 may leave), and the V2 ConfigMap persist (SAF-09: the persisted version precedes a
  publish). At the measured latencies that is ≈ 0.7 s; at 2× it is ≈ 1.4 s, and with the ≈ 0.4–0.5 s of reads,
  prepare and sends the window sits at ≈ 1.1–1.9 s. **Under 2 s is expected on the runner that produced the
  numbers; it is not guaranteed on a slower API server.** The only ways to take another ≈ 225 ms each off are the
  three rejected in §2.2: merge rows 10 and 13 (needs a recorded-before-committed V2; opens the no-gates retry
  after a restart), persist V2 beside row 13 (a persisted map the ledger does not name), or reserve V2's version
  and persist its content after the window (the design-100ms §4.3 relaxation of SAF-09). I do not propose any
  of them.
* **A persistent API client** instead of one `kubectl` process per call would cut each of those calls from ≈ 225
  to tens of ms; it is a different change (an HTTP client in the operator, its own failure modes), and it is not
  part of this job.
* **The prepare must follow V1** (L is the old master's last sequence): ≈ 75–100 ms of reads and sends are
  inherent, and a follower still behind L (`tailBehind`, H:448-453, `tailWaitMs`) returns "not decided this tick"
  and costs a loop iteration (≥ 100 ms) each time. Under heavy write load the drain and the tail make the window
  longer than any API-side saving.
* **A window run by a restarted or new leader is not bounded by 2 s**: the decision of the dead process is lost,
  the full gates run (≈ 1.7 s), an unrecorded prepare is repeated and, after `V2 recorded`, the retry runs the full
  gates (§2.7: expected bound takeover time + ≈ 2–3 s, unmeasured). The E2E suites that kill the operator
  (`…-leasetakeover`, `history-continuation-recovery-operator-restart`) keep their existing allowance; this
  design does not claim otherwise.
* **The 100 ms node-side window** (`FLARE_OPERATOR_HANDOVER_WINDOW`) would remove every row above from the window
  (≈ 25–85 ms, `design-handover-window-100ms.md` §7) but is a flared change with a rollout order and is off;
  nothing here depends on it or competes with it. The `windowSeam` / `immediate` mechanisms it uses are reused
  only as test seams and as the loop's "go on at once" flag.

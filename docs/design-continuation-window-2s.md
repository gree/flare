# Design: the continuation handover's master-absent window under 2 s

Issue `flare-handover-window-2s`. **Design only: no product code is changed by this document.** The reviewer
confirms the design before anything is implemented.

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
  the V2 publish, not before it; (C) take the 100 ms sleep and the pod listing out of the tick between V1 and the
  prepare; (D) make the V2 ConfigMap persist one `kubectl patch`; (E) **optionally** drop the `preparing` write
  (reviewer decision, §2.2).
* Expected window: ≈ 1.1 s with (A)–(E), ≈ 1.3 s with (A)–(D) (`preparing` kept), at the API latencies measured in
  49226990006; it stays under 2 s while the three remaining sequential API writes cost up to ≈ 2× what was
  measured. **Not measured; every number after §1 is an estimate.** The floor (three sequential API writes) cannot
  be lowered without weakening a guarantee (§5).
* Not under 2 s, by design: a window after an operator crash or a leader change (full gates and a repeated
  prepare run in it), and any window where the followers' tail or the drain is slow (§5).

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
* **Row 7 (`preparing`) — reviewer decision.**
  *Option P-A (recommended, saves ≈ 175–500 ms): drop the write.* A restart in `demoting`/`draining` re-derives
  the prepare: the handover id is `handoverId partition attempt demotedMs` (H:391), all of which are in the
  row-1 write, and the deadline is `demotedMs + handoverMs + pendingGraceMs`, so a repeated `promote_prepare` /
  `prepare` is the same idempotent request (`design-handover-history-continuation.md` §4-3). What the `preparing`
  write gave beyond that is "a new leader knows pending records exist (discard on rollback)", which is made
  derivable instead: **every rollback or abort that follows a V1 discards the derived hid** on the successor
  and the slaves (idempotent; `refused:no_pending` is fine). Today that discard exists only for
  `rollingBack` (H:2247-2252) and for the terminating-old-master restart (H:2208-2212); P-A adds the
  `aborted` branch with `v1.isSome && !noRollback` — one `discardHistory` call, sent **after** V1′ (pending
  records are inert without an arm, so the order is free and the rollback's window is not lengthened).
  Without a discard a stale pending record only blocks the next attempt's `promote_prepare` until its deadline
  (`another_pending` → that attempt falls back to "no continuation, replicas rebuild"): not a safety issue.
  *Option P-B (conservative): keep the write.* It already runs beside the prepare's reads, so what it costs in
  the window is `write − reads ≈ 175 ms` when the lease prefetch (H:1555) has the reading (225 ms patch) and
  ≈ 500 ms when it does not. Keep it if the reviewer wants the ledger to name the pending records.
* **Rows 10 and 13 stay two writes.** Merging them needs V2's version before the V2 commit, i.e. a "v2 recorded
  before it is committed" ledger state. That state is dangerous with the existing retry path: a restart with
  `v2 = Some` and a live map that lacks V2 goes to `targetedRetryDue` (S:656), which commits `live + 1`
  **without the promotion gates** (H:2046-2049). (That path is already reachable today after a crash between
  rows 13 and 14 — the live map is then the persisted V1 — and is not changed by this design; the reviewer may
  want it looked at separately.) Keeping the in-window commit between the two writes does not widen it.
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
| row 13 | `committingReplicas`, v2 recorded | live map = persisted V1: targeted send publishes V1, `targetedCarried` false → retry commit `live + 1` (see above) | same, unchanged |
| persist V2 done, before the send | same | live map = V2 → targeted send carries it | same |
| targeted V2 sent, replicas may have committed | `committingReplicas`, v2 | reads `committedKeys` from the replicas → all committed → `promoting` + `.send` | same |
| row 16 (before) / nothing (after) | `promoting` v2 → `committingReplicas` v2 | `promoting`, `!fullSent` → `.send`: arm successor, publish | `committingReplicas`, replicas read committed → `promoting` + `.send`: same arm and publish. **Equivalence is a unit test and an E2E (§4)** |
| full V2 published, before the write | `promoting` fullSent (before: tick-end write ran **before** the publish) / `committingReplicas` v2 (after) | `fullSent` set: waits for all pods at V2 + successor master (`done`), the pass re-sends the live map to a pod that missed it | `!fullSent`: `.send` again: arm → `refused:no_pending` (already committed) → the same V2 is re-published, finishes via S:465-466. Slightly more conservative (a re-send), same end state |
| after-V2 write | `promoting` fullSent | — | recorded; `done` as before |

Rollbacks and aborts: before V2 is committed the in-window decision is dropped with its intent (§2.1); after the
first replica commits there is no rollback (S:521). Neither changes.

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

* Set `immediate := true` after a V1 publish in the continuation sequence, and let that iteration use a pod list
  younger than 1 s (the prewarm's, `listFlaredPodsRecent` — the same rule the handover's own sends use). The list
  feeds: `oldSameProcess` (UID of the old pod), `succPod.uid` and `contBinding` (UID half of the bindings),
  `readyKeys`. A pod replaced in the last second is the case to argue: the old master's `oldBoot` and the
  successor's boot/copy ids come from the stats of whichever process answers, and the stats address is the pod
  IP of the list (`directAdminRead`, ≤ 5 s) — a replaced pod does not answer on the old IP, the reading is
  `none`, the drain is not proven and the entry stays; and the in-window recheck (§2.1) reads the UID fresh.
  Saves ≈ 100 ms (sleep) + ≈ 180 ms (list) = ≈ 280 ms. If the reviewer does not accept the stale list, the sleep
  alone (100 ms) is free.

### 2.5 Small items

* The Ready read and the UID in one `kubectl` call (§2.1).
* The `stepTimed` label on the tick-end `persist out` and on the `preparing` lease read (to separate "write" from
  "lease read before the write"), so the next log shows what each of rows 7, 13, 18 spent.

## 3. Expected window after the change

Estimates, **not measured**. Assumptions: a CAS patch with the lease reading standing ≈ 225 ms (rows 10, 16),
`kubectl get` ≈ 180 ms, a node read or send ≈ 10 ms. Ranges are the two runs.

| row | now | after | note |
|---|---|---|---|
| 4 V1 publish | ≈ 1400 (before 3088be68) | ≈ 30–60 | prewarm; unmeasured on the continuation |
| 5 tick head | ≈ 215 | ≈ 30–50 (no sleep, no listing) | or ≈ 110 with the sleep skipped only |
| 6 drain | 0–20 | 0–20 | inherent: forwards in flight; grows with write load |
| 7 `preparing` write | 553 / 577 | 0 (P-A) / ≈ 175 (P-B) | |
| 8 prepare | 75 / 102 | 75–100 | inherent (needs L after V1) |
| 9+10 binding read ‖ `committingReplicas` write | 14 + 228 | ≈ 230 | reads (incl. successor UID/Ready/stats) beside the write |
| 11 gates | 1681 / 1358 | ≈ 0 on the critical path | joined with the row above |
| 12 arm | 3 / 9 | 3–9 | |
| 13 `V2 recorded` write | 928 / 671 | ≈ 225 | lease reading stands |
| 14 targeted send | 752 / 940 | ≈ 350–450 | one-request persist; pod list beside |
| 15 read after send | 11 | 11 (first read; the loop polls every 150 ms if not committed) | |
| 16 `promoting` write | 225 / 251 | 0 (after the publish) | |
| 17 arm successor | 8 | 8 | |
| 18 tick-end write | ≈ 270 | 0 (after the publish) | |
| 19 final publish | 17 / 58 | 17–60 | |
| **total** | **6407 / 7038** | **≈ 1.1 s (P-A) · ≈ 1.3 s (P-B)** | |

Sensitivity: the sequential API calls left are `committingReplicas` write, `V2 recorded` write, the V2
persist (and, with P-B, `preparing`). At twice the measured API latency (patch 450, persist ≈ 800) the window is
≈ 1.9 s (P-A) / ≈ 2.2 s (P-B): P-A has little margin on a slow API server, P-B none.

Unmeasured, and to be read from the first run: V1 publish after 3088be68 on the continuation path; the split of the
≈ 215 ms tick head; the lease read inside each write (so the 225 ms assumption); whether the pre-V1 decision is
taken in the window (§2.1); the persist after the one-request change; the unlogged write (row 18).

## 4. Tests

Unit (`FlareOperatorTests/UnitTestsHandoverWindow.lean` and `UnitTestsHandover*.lean`):

1. `legacyDecisionStands` already has 2 cases; add the continuation's inputs: wrong version, changed binding,
   decision no longer allowed, **and** a Ready flip (new field), `fencedOut ≠ ∅` and `¬drainProven` → full gates.
2. Recovery equivalence: `step cfg {committingReplicas, v2 = V2, prepared ⊆ committed}` equals
   `(toPhase promoting, .send)`, and `step cfg {promoting, v2, hid, ¬fullSent}` equals `(e, .send)`; both
   followed by the same sequence of actions (arm, publish) in a pure model of the tick; the state is reached from
   a ledger JSON round trip.
3. P-A: an `aborted`/`rollingBack` entry with `v1.isSome` and `phase` before V2 yields the discard of
   `handoverId p attempt demotedMs` for the successor and the slaves; one with V2 recorded yields none.
4. Pre-V1 decision: a stale pending intent of the same successor is removed before the intent is begun; the
   decision's `expectedVersion = live + 2`; dropped on `aborted`/`rollingBack` for `contOn` too.
5. The write placement: for an entry whose V2 is published in this tick, no `durable` before the publish and
   exactly one write after it (a pure function of `(act, entry, v2Sent)` next to `recordBeforeSend`).

E2E (`-f` suites of `reports/e2e-list.txt`):

* Latency, the target: `node-ops-switch-tmpfs-continuation-delete`, `…-continuation-cordon-master` with
  `absentBoundMs` for the continuation set to `HandoverWindow.windowBoundMs` (2000) in `NodeOpsSwitch.lean:279`
  and `continuationWindowBoundMs` (HandoverWindow.lean:122) replaced; plus the client-latency verdict (814c18af).
  Assert in the operator log the fast line `promoting map commit (gates decided before V1, successor re-read)`
  for the continuation, so a silent fallback to full gates fails the suite.
* Continuation behaviour (must stay green): `history-continuation-handover`, `-handover-follow-off`,
  `-handover-rolling`, `-handover-load`, `-load-delayed`, `-load-restart`, `-load-expired`, `-load-dropped`,
  `history-continuation-wal-pin-restart`.
* Crash and restart at each moved boundary — new cases (test seam `FLARE_TEST_WINDOW_PAUSE_DIR`'s `windowSeam`,
  H:569, with new names, inert in production; or a kill of the operator on a marker line):
  1. after `promote_prepare`, before row 10 (P-A: ledger `demoting`): the restarted operator re-prepares and the
     handover completes with the continuation; and the same point followed by a rollback: pending records are
     discarded (assert `history discard` for the derived hid), the next attempt's prepare is not `another_pending`;
  2. after the targeted V2 send, before any `promoting` write: restart completes, the successor is the one master,
     the committed replica keeps its copy (extends `history-continuation-recovery-operator-restart`, today
     "during committingReplicas");
  3. after the full V2 publish, before the after-V2 write: restart finishes `done`, no second master, nothing
     re-promoted, every key present;
  4. between the pre-V1 decision and row 1: restart; expected full gates in the window, correct end state.
* The existing abort / V1′ / no-V1 cases, with the continuation on where they run it, and the ordinary ones
  that share the code: `node-ops-switch-abortretry`, `-abortexhaust`, `-rollbackloss`, `-savefail`
  (a failing `demoting` write must leave an idempotent pre-V1 intent), `-leasetakeover`, `-observefail`, and the
  `tmpfs-` variants; `history-continuation-recovery-replace`, `-unfenced`, `-breakglass` (the `fencedOut` path
  must keep taking the full gates).
* The ordinary-sequence suites of 3088be68 (`delete`, `rolling`, `drain`, `tmpfs-rollboth`, `cordon-master`,
  `helm-upgrade`) because the Ready read, the persist change and the intent clean-up are shared.

Not tested by anything today and needed: that a V1 or V2 publish after a status-write failure does not run
ahead of the ledger — `node-ops-switch-savefail` covers the `demoting` write only; add a variant for row 13.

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
  the full gates run (≈ 1.7 s), and an unrecorded prepare is repeated. The E2E suites that kill the operator
  (`…-leasetakeover`, `history-continuation-recovery-operator-restart`) keep their existing allowance; this
  design does not claim otherwise.
* **The 100 ms node-side window** (`FLARE_OPERATOR_HANDOVER_WINDOW`) would remove every row above from the window
  (≈ 25–85 ms, `design-handover-window-100ms.md` §7) but is a flared change with a rollout order and is off;
  nothing here depends on it or competes with it. The `windowSeam` / `immediate` mechanisms it uses are reused
  only as test seams and as the loop's "go on at once" flag.

# The continuation handover's shorter master-absent window — implementation

Issue `flare-handover-continuation-shorten`. Design: `docs/design-continuation-window-2s.md` (revision 2, `ffe112a9`).
This note records what was implemented of it, the reviewer's required conditions (Issue note, 2026-12-15) and the
addendum of kjob `flare-cont-swfail-1` (`fc6ef417`), where each is in the code, which tests pin it, and what was
**not** done. Base: `fc6ef417` (`fix/fullmatrix-2c0e54d8`). No behaviour flag was added; the seams are inert
without their files, as the existing `FLARE_TEST_*` ones.

Implemented: **(A)**, **(B)**, **(D)**, **(E = P-A)**, the P1 extension and the addendum.
Not implemented (not in the reviewer's approved set): **(C)** (the 100 ms sleep and the pod-list hint after V1)
and **(F)** (the gated retry after `V2 recorded`, design §2.7). Both are open; see "Not done" below.

## 1. What a continuation window does now

```
V1 recorded (demoting write) ─ V1 publish ─┐ window opens
  drain proven → preparing  (P-A: NO status write; the lease is confirmed before the first request)
  promote_prepare / prepare (derived hid)
  committingReplicas write (row 10)  ‖  fresh successor read (A)
  V2 commit in memory: fast path (A) else the full gates
  committingReplicas + V2 recorded (row 13)          ← the ledger names V2 here, before ANY publish
  node-map persist (D, one request with a precondition) → targeted V2 send → replicas read committed
  arm the successor → V2 full publish ─┘ window closes
  promoting + tick-end write (B, after the publish)
```

## 2. The reviewer's required conditions

| # | condition | code | tests |
|---|---|---|---|
| 1 | (A) gates decided before V1; in the window only the successor is re-read against the live map version; any mismatch or doubt → full gates; the fast-path line is logged | `Handovers.lean` `runHandovers`: `legacyGatesBeforeV1` is called for the continuation too (the `!contOn` guard is gone) after `winCommit (.drop …)` removes an intent a crashed process left; the `sendTargeted` branch starts `readSuccessorFresh` beside the row-10 write and commits through `winCommit (.fastRereadWith …)`, else `commitPromote`; the promoting branch (`fastReread`) is no longer limited to `!contOn`. `Main.lean` `windowFastCommit` (`pre` parameter): version `expected = live + 1`, map digest, intents pending, the fresh pod UID + boot + copy id (binding), **Ready and not terminating** (new, `HandoverWindow.legacyDecisionStands … ready`), `commitDecision` of the fresh stats. Aborts drop the decision with its intent (`.drop` is no longer `!contOn`/`winOn` only). Log: `HANDOVER pN: promoting map commit (gates decided before V1, successor re-read): fast path taken` only on success; a fallback prints `the gates decided before V1 do not stand: <why>` / `no decision was made before the window` | `UnitTestsContinuationWindow` `fastResults` (version/binding/Ready/decision, order of the reasons, the shape of the entry); E2E: `switchRun` requires the fast-path line of every healthy continuation window (delete, cordon, hc-load) and prints the fallbacks |
| 2 | (B) the `promoting` write and the tick-end write after V2; a resend only after the durable row 13 and only the same V2 | `HandoverDrive.writeAfterV2Publish` (true only when `durableNamesV2` of the confirmed ledger: same partition, attempt, V2); `Handovers.lean` `afterV2`/`deferredV2`/`deferV2`/`postV2`: the `recordBeforeSend` write is skipped, the pre-publish `persist out` is skipped when this tick sends no other V1/V1′, the write is `status write (after V2)` after the publish. `HandoverDrive.fixedVersion` re-publishes the recorded V2 while the live map is at it (the persisted V2 after a restart) | `moveResults` (U2, U5): recovery equivalence of `committingReplicas`+V2 and `promoting`+V2 from the ledger JSON, never a write before the ledger names V2, the exceptions (flag off, window entry, sent full send, no hid) keep the old order; `p1Results` the order write(V2 recorded) < targeted send < full publish < `promoting` write |
| 3 | (D) one patch, CAS-equivalent precondition (resourceVersion), SAF-09, no overwrite of a newer map, create race | `Bridge.lean` `casPersistWith` / `casPersistNodeMap` (`CmOps`): JSON patch `test /metadata/resourceVersion` + `replace /data/nodeMap` (the cached resourceVersion of the last own write: one request); a refusal drops the cache, re-reads and refuses to replace a newer map (`persistMayReplace`); an absent object is `create`d (never applied), `AlreadyExists` reads the winner; the window leader keeps its fenced patch (`writeConfigMapFenced`); the old blind `mergePatchConfigMapData` is removed. Callers publish only after `.ok` (unchanged, SAF-09) | `persistResultsIO` (9 checks against an in-memory ConfigMap: one request in steady state; stale resourceVersion; newer map not overwritten; rival write between read and patch; missing object; both create races; unreadable object) and `seamResults` (`persistMayReplace`) |
| 4 | (E, P-A) no `preparing` write; the derived hid; every abort/rollback after V1 discards it on the successor AND the replicas, or waits | `Handovers.lean`: the `.prepare` branch passes `written := pure true` (no write; the lease check of `continuationPrepare` stays); `HandoverDrive.derivedHid/derivedDiscardDue/derivedDiscardTargets`; `discardDerived` (parallel, every non-terminating pod of the list + the entry's successor/prepared, not the old master, confirmed per pod in `derivedDiscardRef`); the entry loop collects `discardDue` for every `aborted`/`rollingBack` entry after V1 with no committed replica (paths 1–8, 10) and runs it after the tick's map is published (the rollback window is not lengthened); path 8's early `continue` discards inline; path 9: `restartAfterDemote` is applied only after `discardDerived` of the OLD attempt's hid is confirmed (`mayRestartAfterDemote`: or its pending deadline passed); path 11: `Handover.retryDue` is gated by `nextAttemptMayStart`; the old rollback-only discard is replaced | `discardResults`: U3 for every path (entries produced by the real `step` transitions), U4 (next attempt, restart), the targets, the negative cases (before V1, committed replica, window entry) |
| 5 | P1 for each write incl. the moved ones, both modes | `Handovers.lean` `statusWriteSeam` + `persist` (the tick-end write takes the seam, site `tickend`); a seam file may hold several lines | `p1Results` (model of the new order, per mode): demoting, P-A (no `preparing` write at all), committingReplicas (V2 not recorded), V2 recorded, V2 recorded + tick-end both failing, the moved `promoting` write; every publish carries only a V2 the known ledger names, one V2 commit; E2E: `hc-load-swfail-promoting-*` now fail the moved write (`tickend`), `hc-load-swfail-v2rec-tickend-{ambiguous,unpersisted}` are new (V2-recorded AND tick-end write failing together) |

## 3. The addendum (row 13 fails, then the tick-end persist fails)

(a) Every path that publishes or persists the in-memory live map, and what stops a V2 the ledger does not name:

| path | where | stop |
|---|---|---|
| the handover's own fleet publish (`publish "handover"`), the targeted send (`publishTo`) | `Main.lean` `publishLiveMapTo` via `v2Gate` | `v2Gate` → `HandoverDrive.publishGate … (v2Unrecorded mem durable)` = `.skip` while any in-memory entry names a V2 the confirmed ledger does not (before: only `committingReplicas`) |
| the pass's broadcast, the retained retry (`pendingBroadcastRef`), another partition's send | `Main.lean` `reconcileOnceFSM` (`v2Held`), `publishLiveMapTo` | the same gate (`v2Gate none == .skip`); the flag stays and the send follows |
| the V2 ConfigMap persist (the SAF-09 write before a send) | `publishLiveMapTo` | behind the gate (it runs after it) |
| the FSM's observability persist (`UpdateConfigMap`) and the V1 prewarm persist | `Main.lean` `executeEffects`, `prewarmWindowPublish` | `v2NotDurable` skips them (the ConfigMap the next operator loads must not hold it) |
| the successor-hold release (`releaseHeldBack`) and the test seam `armedDropAdvance` | `Handovers.lean` | the first only sets the pending flag (gated at send); the second is a test seam |
| a **node registration's reply** (`node add` / `node sync`, `TcpServer.lean`) | not gated | **residual**: the reply carries the live map to the registering pod only. A prepared replica that registers has restarted and lost its pending record (it cannot commit V2); the registration also bumps the live version, so the pass's snapshot check (`snapshotStillLive`) skips the broadcast. Not closed by this change; the consequence is a lost continuation of that replica, never a second master or an acknowledged-write loss |

The durable view is `handoverDurableRef` (`Base.lean`): the ledger read at load and every CONFIRMED write (`casSave` after the lease re-check, the plain `writeHandovers` successes, the stored ledger read after a refused write). A write that reached the server but whose answer was lost (ambiguous) is **not** in it until a later write of the same entry is confirmed (the seam restores it after the real write). A window entry (`gen > 0`) is exempt: it is written after its V2 publish by design.

(b) `FLARE_TEST_STATUS_WRITE_FAIL_FILE` now covers the tick's own `persist` (`SaveSeam.site = .tickEnd`, token `tickend`) and may hold several lines (`SaveSeam.firstFor`; `once` removes its line). Unit: `seamResults`, `p1Results` (both failing, both modes); E2E: the two `v2rec-tickend` suites.

(c) The V2-recorded write precedes every publish in the shortened window (see §1); `p1Results` asserts the order.

## 4. Where the time was and what to read from a run

The E2E writes `window-breakdown.txt` (the operator's own timed steps of the run: `HANDOVER pN step <label>: N ms`,
`PUBLISH TIMING`, `WINDOW TIMING`, `WINDOW PREWARM`, the window open/close lines) beside `report.txt`, so the
attribution is measured in the run that measures the window. New labels: `status write (preparing…)` is gone,
`status write (tick end)`, `status write (after V2)`, `V2 commit decided before V1, successor re-read`,
`promoting map commit …: fast path taken`.

Healthy continuation windows (`node-ops-switch-tmpfs-continuation-delete`, `…-cordon-master`,
`history-continuation-handover-load`) are held to `HandoverWindow.windowBoundMs` (2 s, was `continuationWindowBoundMs` =
W/2) and must show the fast-path line; the fault cases (`hc-load-dropped`, `hc-load-swfail-*`) keep their old W/2 window
bound and their 20 s latency class.

## 5. Not done

* **(C)** the 100 ms sleep after V1 and the pod-list hint stay (not in the approved set). The estimate of the design
  without it is about 0.2 s longer.
* **(F)** `Handover.targetedRetryDue` and `armRetryDue` still commit `live + 1` without the promotion gates
  (design §2.7). (B) adds no new exposure to it: a restart after the publish finds `committingReplicas` + the same V2
  and re-arms and re-publishes that V2 while the live map is still at it (`fixedVersion`); the version-advance
  path is the one a restart at the old `promoting` write already took.
* Crash/retry E2E of the design (C1–C6, M1–M4, R1–R3, H1–H2) were not written (the brief asks for unit tests of every
  condition and one E2E variant for the addendum).

## Lease keeper out of the window (flare-window-api-reduction)

The leader's lease is renewed by the keeper (every 3 s, `Bridge.renewConfirmed`: read, then a patch
conditional on the holder and the resourceVersion). Its response (holder, `leaseTransitions`) feeds
`LeaseView`; `Bridge.holdLeaseNow` (so `leaseFenceNow`, the fast loop's renew and every publish/commit
fence) answers from the view when more than action 4 s + API upper bound 2 s + skew 1 s + margin 1 s is
left (a window's start also needs its own 2 s), with no API call. A failed or unknown renew, a foreign
holder or another epoch drops the proof; the fence then reads and renews itself (and is not held on a
late, failed or unknown answer). Test seams (`FLARE_TEST_LEASE_KEEPER_DIR`: `stop`, `fail`, `stall`) are
inert without their files; E2E `handover-window-lease-keeper` (K1–K4). The expected change of the
`WINDOW TIMING API` account is that the `get lease` / `patch lease` rounds of the fences leave the
window's rounds; the count is read from a measured run, not concluded from this note.

Window API reduction (ledger token, lease-view formula): see docs/window-api-reduction.md §7 and §8.

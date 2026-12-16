# Fewer K8s API round trips inside the master-absent window — option 1

Issue `flare-window-api-reduction`. Decision: `flare-ci-inputs/decisions/WINDOW-API-REDUCTION-2026-12-15.md`
(option 1: (a), (c), (d), a deadline on every call left in the window). Base: `8ded2314`
(`feat/continuation-window-2s`: the ordinary window, the PR #245 fixes and the continuation window).
Pure decisions: `StateMachine/WindowApi.lean`; the account and the deadline: `K8s/WindowApiLog.lean`;
tests: `FlareOperatorTests/UnitTestsWindowApi.lean`.

The window's minimum length is (serial API calls) x (one call's time). Reviewer's reading of the same
estimate: it is a lower bound, not the longest wait a request can see (lock waits, forward waits and the
propagation of V1 are measured by the E2E apart).

## 0. What is in the window, counted from the code (not measured)

The window opens with the first byte of V1 (`master-absent window opens`) and closes when V2 is confirmed
(or the rollback map is). `WindowApiLog` records every kubectl call made while it is open and logs one
`WINDOW TIMING API` line at the close (serial rounds, calls, each round's time; calls that ran beside each other are one
round). Counts below are the code's, per sequence, before and after this change; the E2E measures them.

| sequence | window API rounds before | after | what each round is |
|---|---|---|---|
| ordinary ordered handover (continuation off) | 5 | 4 | V1 lease fence; `promoting` write ‖ successor re-read ‖ lease read (was: write, then re-read ‖ lease); the tick's own write (`promoting` + V2 intent) before the publish; ConfigMap persist (was: ‖ pod list) |
| continuation (history continuation on) | 7 | 7 | V1 lease fence; row-10 write (lease read, CAS, lease read) ‖ successor re-read; row-13 write (CAS, lease read); persist (was ‖ pod list) |

At 200 ms per call (the production figure) the lower bounds are: ordinary 5 x 0.2 = 1.0 s -> 4 x 0.2 = 0.8 s;
continuation 7 x 0.2 = 1.4 s -> 1.4 s. The continuation's rounds are dominated by the two ledger writes, each of
which is a lease read, the CAS and a lease read again (`casSave`); those are the lease/authority checks of option 2
and of the ledger's own rules, not (a), (c) or (d) (see §5).

## 1. The deadline and the account (reviewer condition 1)

* `WindowApi.apiDeadlineMs` = 2000 ms per call, retries included (= `HandoverWindow.windowBoundMs`: a call longer than
  the whole bound fails the window anyway). `WindowApiLog.bounded` gives a call the deadline while a window is open and
  answers the call's failure value when it is over; outside a window it is the call itself (no task).
  Sites: the V2 publish's lease fence and ConfigMap persist (`Main.lean publishLiveMapTo`), every lease fence of the
  handover (`Handovers.lean`), the ledger writes (`casSave`, `Bridge.writeHandovers` at its three sites), the
  successor re-read (`readSuccessorFresh`), the lease read beside it, the pod list (`Bridge.listFlaredPodsE`) and the
  `kubectl exec` fallback of the admin reads (`Bridge.queryPodStats`).
* Over the deadline the caller gets what it already handles as a failed call: before V1 the step is not taken (the V1
  publish is held for the next pass; no V1 is sent); after V1 the existing continue / rollback path (a ledger write
  that is not confirmed: "the {phase} step is NOT taken this tick", the entry stays as it was and the deadline of the
  handover itself decides; a persist that is not confirmed: the send is held, never published; an unreadable
  successor: the full gates). A call past its deadline is left to finish (it is a kubectl process with its own
  wall): a write that lands later is an ambiguous write, which the ledger handling already models
  (`handoverDurableRef` is set only by a confirmed write).
* An account left open (an abort that sent no rollback map) is closed after 60 s and logged
  (`WindowApiLog.windowMaxOpenMs`): it never keeps the deadlines on for ever.
* The `WINDOW TIMING API` line is in the E2E's `window-breakdown.txt` and on the `WINDOW TIMING API:` event of every healthy switch
  suite (delete, rolling, rollboth, drain, cordon master, continuation delete / cordon); a call that hit its deadline
  fails a healthy suite.

## 2. (a) The pod list taken before the window, a hint

Code: `StateMachine/WindowApi.lean` (`fixSet`, `beforeV1`, `participantsStand`, `hintUsable`);
`Server/TopologyBroadcast.lean` (`WindowHint`, `windowHintRef`, `hintUseRef`, `hintVerifiedRef`, `hintPodsFor`, the
two broadcast functions); `Main.lean` (`prewarmWindowPublish` fixes the set, `publishLiveMapTo` takes no list when the
hint serves); `Handovers.lean` (`windowHintReads`, `windowHintDecide`, `windowHintBeforeV1`, `windowNoFast`, the three
commit sites).

* Before V1 the V1 prewarm lists the pods once (the list it always took) and FIXES the participant set from it: every
  listed pod's key, pod UID and address. Just after it `windowHintBeforeV1` checks the participants the handover was
  decided for (the successor by the UID in its ledger binding, the old master by `oldUid`) against that list: a replaced
  or missing one drops the hint and marks the partition `noFast`: its window takes no fast commit (the full gates run
  and the send lists the pods).
* Before the V2 commit (`.sendTargeted` for the continuation, the fast-commit block for the ordinary and the 100 ms
  window) the required participants (the successor and the prepared / sealed replicas) are read for `stats` at the
  addresses of that list; each reply names its pod (`STAT pod_uid`) and must name the UID fixed before V1
  (`participantsStand`). A reply that names another pod (an address reused), none (flared without the downward API
  variable), or no reply is "unknown": the hint is dropped, the fast commit is refused (the full gates run, the
  precomputed intent is dropped as for any refused fast path) and the send lists the pods.
* A V2 whose participants stand is sent to exactly the fixed set on the fixed list (no `get pods` in the window) and
  ends on the verified participants' answers (the straggler rule of a window send). A pod that is not in the fixed set is
  never a recipient; the send is not `settled`, so the pending flag stays and the pass sends the live map to every pod after
  the window (a pod created after V1 catches up that way, as a pod created just after any send does).
* The hint lives from the prewarm to the close of the window (or the rollback map, which lists the pods), at most
  `hintMaxAgeMs` = 10 s.
* What the check proves and what it does not: the reply is read at the address the list gave; a reply that names the fixed
  UID proves that address still belongs to that pod. It does not prove the pod is Ready or not terminating (that is (d)).

## 3. (c) The V2 intent in the ledger

Code: `Handover.Entry.v2Digest` / `v2Parts` (ledger JSON, absent in older records), `Handover.payloadDigest`
(who is master / slave / proxy of which partition: the members' keys, roles and partitions, SHA-256), `Handover.withIntent`,
`recordSent` (a new V2 version carries no intent until its commit names one), `HandoverDrive.durableNamesV2` (names the
version, the digest and the participants), `HandoverDrive.fixedVersionIntent`, `WindowApi.recover`.

* The promoting status write is made after the V2 publish only for an entry whose V2 the confirmed ledger names
  (version, payload digest, participants): `v2Unrecorded` (which holds every publish and persist) now compares the
  intent, so a V2 with another digest or other participants than the confirmed record is not named. The row-13 write names
  the intent before the persist, the targeted send, the arm and the full publish, as before.
* A resend (after a crash or a takeover) is the same intent only while the live map IS it: `fixedVersionIntent` requires the
  live map at the recorded version AND the recorded digest; otherwise it is the version-advance path, which commits a new
  version and records it before it publishes. The log says which: `the ledger's V2 intent (...) is sent as it is` /
  `does not carry the payload the ledger's V2 intent names`. A record without a digest (older operator) is the version alone.
* Not done for the ordinary sequence: its `promoting` write before the V2 commit stays. Its recovery is "ledger `promoting`, no
  V2: commit again and send"; a ledger that names a V2 that was never persisted has no resend path there (the continuation's
  `fixedVersion` is the only one), and its tick-end write does not hold the publish. Moving the write after the publish needs
  the continuation's gate and resend on the ordinary sequence: a state machine change, not option 1.
* Not done for the continuation: merging row 10 (`committingReplicas`) into row 13 (V2 recorded). A V2 version recorded
  before it is committed makes a restart land in `targetedRetryDue` / `armRetryCommit`, which commit `live + 1` without
  the promotion gates (design §2.7 (F), open): it would route a crash recovery through the ungated commit.

## 4. (d) The successor's identity and the re-read

* `windowFastCommit`: when the flared reply names a pod (`pod_uid`) it must be the one the API read named
  (`WindowApi.uidAgrees`): a reply that names another pod (an address another pod has) is no proof for the successor.
* The ordinary sequence's re-read (pod UID, Ready, deletion, stats), the lease read and the participants' replies are
  now read BESIDE the `promoting` write (`legacyFresh` / `legacyLease` / `legacyHint`), as the continuation already read
  them beside its row-10 write; they are used only after the write is confirmed. One round fewer.
* What stays on the K8s API: the successor's pod UID, its Ready condition and its deletion timestamp (one `get pod`),
  because none of the three can be proven by flared and any of them can change between V1 and V2 (a delete of the successor,
  a readiness loss). It is no longer after the status write in the ordinary sequence, it is beside it. What moved to flared:
  nothing that was an API read before; the identity cross-check above is added.

## 5. Left in the window, and why

| call | reason it stays |
|---|---|
| V1 lease fence | (b): the lease pre-read instead of the fence needs a term fencing design (option 2) |
| ledger writes: lease read, CAS, lease read | the authority record before any publish; the pre-read could reuse the fence's reading and the confirm could overlap the next step: both are lease handling (option 2), reported as candidates |
| ConfigMap persist | (e): SAF-09, persist before send; moving it needs the staged-intent split (option 2) |
| the `get pod` re-read | §4: Ready / deletion / UID are K8s facts, now beside the write |

## 6. Tests

`UnitTestsWindowApi` (all in `flare_unit`): the account (rounds, overlap, order, the evidence's five calls, the line,
the deadline, IO: no window = no record, open/close, overlap, the deadline answering its failure value); `fixSet`,
`beforeV1`, `replyPodUid` / `replyBound`, `participantsStand` (replaced, reused address, unknown, no `pod_uid`, not in
the set), `hintUsable`, `uidAgrees`; the intent (JSON round trip, older record, `durableNamesV2` with another digest or
participants, the gate, `fixedVersionIntent`, `recover`); a crash model of the V2 sequence with a process dying after the
in-memory commit, the ledger record, the persist, the targeted publish, the full publish and the `promoting` write, and the
resuming process (every publish names the ledger's intent, one version, one payload, no second commit once the V2 is
persisted), and two takeovers (a later map; the recorded version with another payload).

E2E (not run here; `flare_e2e --list` only): the healthy switch suites report `WINDOW TIMING API` and fail on a deadline hit;
new fault suites `history-continuation-handover-load-v2crash-{after-v2-record,before-persist,after-persist,after-targeted-publish,after-full-publish}`
(the operator process exits once at that point, `FLARE_TEST_V2_CRASH_FILE`) and `history-continuation-handover-load-hint-replaced`
(a required participant answers as another pod, `FLARE_TEST_WINDOW_HINT_REPLACED_FILE`), CI group `node-ops-switch-hc-load-wapi`.

## 7. The lease view: the budget as a formula, the lease duration and the keeper period

Code: `StateMachine/LeaseView.lean` (`requiredMs`, `requiredForWindowMs`, `startPermille`, `keeperPeriodMs`,
`takeoverWorstMs`, `renewsPerMinuteTenths`), `Bridge.holdLeaseNow` / `leaseFenceNow`, the keeper (`Operator/LeaseKeeper.lean`).
Tests: `UnitTestsLeaseView` ("view formula: ...").

A window skips the lease read and renew only while the keeper's view stands: its identity and epoch (`leaseTransitions`, the
Lease's own counter) are the ones confirmed by a renew's response, `heldUntil` is counted from the START of that call, and
the remainder is more than the requirement. Stale, unknown, failed, foreign or epoch-changed: the view does not stand and the
fence reads and renews itself (before V1: the window is not opened on the view). Nothing extends the view but a confirmed
renew; it is never used after `heldUntil`.

**The requirement** (ms), for a window of `W`:

    R(W) = A + B + S + M + W
    A = 4000   one gated action (the status write's own bound)
    B = 2000   one API call's upper bound (`WindowApi.apiDeadlineMs`)
    S = 1000   clock skew allowance (this process against the Lease's own time)
    M = 1000   the abort / fence margin
    W = 2000   the window's bound (`HandoverWindow.windowBoundMs`)
    R = 10000

The view's API latency is not a term of its own: `heldUntil = sent + D` already starts at the beginning of the renew call.

**The remainder over time.** Lease duration `D`, keeper period `P` (the keeper sleeps `P` after each call), renew call time `L`.
Just after a response arrives the remainder is `D - L`; just before the next one it is `D - P - 2L` (the call that set it was
sent `P + L` before the next one was sent, and that one answers after `L`). It stands while it is above `R`, so the part of time a
window can start on the view alone is

    f = clamp((D - L - R) / (P + L), 0, 1)

and it is 1 exactly when `D - P - 2L > R`, i.e. `L < (D - P - R) / 2`.

| D | P | L = 0.2 s (production) | L = 1 s | L = 2 s (the bound) | takeover after an operator crash | renews / min / cluster (L = 0.2) |
|---|---|---|---|---|---|---|
| 15 s | 3 s (D/5, **current**) | 100% | 100% (needs L < 1 s: 10.0 s = R, not above) | 60% | 11.8 .. 15 s | 18.7 |
| 15 s | 5 s (D/3) | 92% | 67% | 43% | 9.8 .. 15 s | 11.5 |
| 15 s | 2 s | 100% | 100% | 75% | 12.8 .. 15 s | 27.3 |
| 10 s | any | 0% (R = 10 s is not below D) | 0% | 0% | 5 .. 10 s | - |
| 20 s | 4 s | 100% | 100% | 100% (L < 3 s) | 15.8 .. 20 s | 14.3 |

**Cost.** A longer `D` delays the takeover after an operator crash (the failover of the operator): the standby takes the Lease only
when it has run out, so the wait after the crash is the time left of the last renewal, `D - P - L .. D` (plus the standby's own poll
period, about 5 s). `D = 15 s, P = 3 s`: 11.8 .. 15 s; `D = 20 s`: +5 s. A shorter `P` adds API load: each renew is a read and a
conditional patch, so `P = 3 s` is about 19 renews (38 calls) a minute per cluster, `P = 5 s` about 12 (24 calls), `P = 2 s` about 27 (55 calls).

**Chosen: D = 15 s (unchanged), P = 3 s (unchanged; `LeaseView.keeperPeriodMs` now names the `D/5` the leader keeper already used).**
With the production renew call (0.2 s) a window can always start on the view; at the API bound (2 s per renew, a degraded API) 60% of
the time, and otherwise the fence reads and renews, as before this change. No change of the default duration is made. A longer lease is
not needed: the only gain would be the degraded case (`D = 20 s` makes it 100% at L = 2 s) for +5 s of takeover delay, and that is a
trade the operator's owner decides, so it is a **recommendation not taken**: raise `D` to 20 s only if renew calls of 1 s or more are
seen in production (the `LEASE CHECK` and `WINDOW TIMING API` lines show them). A shorter `D` cannot work (`D <= R`).
The first-build wait keeper keeps `D/3` (no window opens while it runs).

## 8. The ledger write's token: the previous own CAS response (reviewer advice (i))

Code: `StateMachine/CasToken.lean` (the flow, with the read, the decision and the patch injected), `Bridge.casHandovers` /
`casPatchOnce` / `casLastWritten`. Tests: `UnitTestsCasToken`.

* The `resourceVersion` in the response of this process's own last SUCCESSFUL ledger CAS (`kubectl patch ... -o jsonpath` of
  `.metadata.resourceVersion`) is the token of the next one: the patch tests `/metadata/resourceVersion` against it (and, for an
  entry of the window's generation, `/status/handoverFence/gen`, as before) and `add`s `/status/handovers`. No `get` first. It is an
  opaque equality token: only the API server compares it; the process never orders or parses it. The ledger the state machine decides
  on (`HandoverDrive.casAllowed`) is the one that write put there; the equal resourceVersion proves nothing changed since.
* A precondition failure (409 / "the request is invalid": the object moved) is never retried as it was: the object is read fresh, the
  entry is decided again on what was read (`casAllowed`), and the patch is built from that reading with a `test` of the value read.
  At most two such readings (`maxFreshAttempts`); a store that keeps changing ends as a refused write, which the callers already
  handle (`refusalMeansStale`: read the stored ledger, rebase, the step is not taken this tick).
* An unknown result (the call timed out, or the window's deadline passed) is not retried by the CAS; the existing read-back resolves
  it (`resolveUnknownWrite`). The token is dropped by every write that was not confirmed, and by this process's own other writes of the
  object (`writeHandovers`, `casFenceGen`: a merge patch does not leave exactly the written ledger). Another writer's write is found
  by the failed precondition.
* A response with no usable resourceVersion gives no token: the next write reads.
* Before this change the cached ledger was tested by VALUE (`test /status/handovers`); that cache read as stale after the object's
  other writes and as any difference of the stored JSON from the written one, which is why the E2E (49533060793) showed
  `get ledger -> patch ledger` on every write. The token does not depend on the form of the stored JSON.

**Expected rounds** (not measured; the E2E measures them): the window's ledger writes ride the token when the previous write of this
process was a confirmed CAS and no other write of the object came between: the ordinary handover's `promoting` write (the pre-V1
`demoting`/`draining` writes of the same handover are the token's source), and both writes of the continuation (row 10 after the
tick's earlier CAS, row 13 after row 10): the `get ledger` call of each is gone from the `WINDOW TIMING API` line; the first write of
a process (or after another writer, e.g. a status condition) still reads once. With the continuation's 7 rounds of §0, each ledger
write's read is part of a round, so the window sheds up to two rounds (continuation) or one (ordinary) when the token holds, the lease
reads shed by the view (§7) come on top.

## 9. The status write's lease proof from the keeper's view (Issue flare-window-leaseview-cas)

Reviewer conditions of 2026-12-16 (all kept; the code is `LeaseView.casProofBefore` / `casKeptByView`, `Bridge.leaseViewCasBefore` /
`leaseViewCasKept`, used by `hoCasSaveInner`):

1. **The view.** It is bound to this process (the keeper's ref), the holder, `leaseTransitions` (the leader tenure) and the Lease UID
   (`metadata.uid` of the renew's own response; a first renew binds it, another UID is a loss, an answer without one proves nothing once
   one is known, a view without a UID gives the status write no proof). It is extended only by a confirmed renew response, `heldUntil`
   counted from the renew's send time on the monotonic clock. A failed, refused, late-timed-out or ambiguous renew, a stopped keeper or a
   test seam that tests the fence drops it; a foreign holder, another epoch or another UID is a loss for good.
2. **Before the CAS.** The view is the proof only while it shows more than the CAS's whole bound (4 s, send to the API's commit and
   response) + the API upper bound 2 s + clock skew 1 s + margin 1 s (8 s), and, once this window wrote under an epoch, that epoch. A
   client timeout is not assumed to stop a late apiserver commit (the API bound is on top). Otherwise: the 1.5 s reading of the previous
   write, otherwise a fresh read, which fails closed when it cannot be read — as before.
3. **After the CAS.** The write goes on only when the view still stands for the next side effect (prepare / publish / history write:
   4 s + 2 s + 1 s + 1 s) at the same epoch AND the same UID as before the CAS; otherwise the lease is read as before and that answer
   decides (`leaseKept`). A takeover right after the CAS is seen by the keeper's next renew (view lost) or by the read.
4. **Unknown outcome.** Unchanged: a CAS that timed out or passed the call deadline is resolved by re-reading the ledger and matching the
   expected row (`hoResolveUnknownWrite`), never by a lease read; nothing is sent in that tick. The commit / publish order is unchanged.
5. **Clocks.** Every decision is on the monotonic clock; skew (1 s) and margin (1 s) are each in the 8 s.

The tick head no longer prefetches the lease beside the stats reads when the view stands for the write (`hoReads`).

Test seam (unset in production): `FLARE_TEST_CAS_AFTER_HOLD_FILE` — while the file exists the status write holds for the ms it names
after the CAS answered, before its lease check (a takeover, a stopped / failing keeper or an expiry in between). E2E (not run here):
`handover-window-lease-keeper` K5 (no lease call in the window's rounds), K6 (the view ages while a CAS is held), K7 (the lease is taken
right after a CAS: nothing sent or committed, the old holder stops); K2–K4 now also pass through the status write's fallback read. A
CAS committed on the server with its answer lost is the status-write seam (`FLARE_TEST_STATUS_WRITE_FAIL_FILE`, `ambiguous`) of the
node-ops-switch savefail suites.

### The reads of the `committingReplicas` write's rounds (what each proves)

In the full-matrix run 49702941403 (hc-load, window 2189 ms) the rounds were: `get pods` 115, `get lease + get pod` 391, `get flarecluster
(ledger)` 225, `patch flarecluster (ledger)` 297, `get lease` 195, `patch flarecluster (ledger)` 110, `get lease + get svc` 285,
`patch svc + patch configmap` 327.

* `get pods` (115 ms): the pass's pod list at the head of the tick that follows V1 (`skipSleep` removes the sleep, not the list). It
  proves each pod's UID, address, Ready and terminating state for the tick's reads and the replicas' bindings. The list taken before V1
  (the prewarm's) is older by the whole V1 publish and the first tick's wait, and a terminating or replaced pod in between must be seen
  by this tick; it is left where it is (starting it beside the V1 broadcast would save at most the broadcast's ~20 ms).
* `get pod` (the successor re-read, `readSuccessorFresh`): the V2 commit's evidence — the successor's UID, Ready and deletion state — read
  BESIDE the ledger write (it is started before the write, used only after the write is confirmed). It must stay after V1 (it is the
  fresh evidence of the commit); it already runs beside another round, and with the view it now overlaps the ledger CAS instead of the
  lease read.
* `get lease` before (`+ get pod`): the tick head's prefetch, and `get lease` after the write: the CAS's two lease reads. Both are
  replaced by the view while it stands (this change).
* `get flarecluster (ledger)` + `patch`: the CAS (token read; 9badcbb1 moves the read before the window).
* `get lease + get svc`: the second CAS's read after its write (replaced by the view) beside the serving Service's read (stays).

**Expected rounds, same run, with this change and 9badcbb1 (estimate from the recorded call times, to be measured):** `get pods` 115;
`get pod` ‖ `patch flarecluster (ledger)` ≈ 300; `patch flarecluster (ledger)` 110; `get svc` ≤ 285; `patch svc + patch configmap` 327 — five rounds,
about 1150 ms of rounds against 1945 ms, so a window of about 1.4 s against 2189 ms. The E2E measures it.

## 10. The view only inside the window (Issue flare-leaseview-window-only)

Since the keeper's view answered `holdLeaseNow` everywhere, the ordinary pass's pre-send fence did
not read the lease after it was deleted and sent (topology-authority #9; a deleted Lease lets another
identity acquire at once). Rules now:

1. **Window only.** The view answers only the window's serial fences (`leaseFenceNow`, the epoch of
   the open / promote_prepare, the status write's CAS proof) and only through the *window scope*
   (`LeaseView.Scope`): the handover loop binds it, at each 100 ms step, to the durable ledger
   entries that are in a window (partition, attempt, phase, handover id) and to the tenure the view
   has (leadership epoch, Lease UID); it is unbound on leaving the loop and expires after 5 s without
   a rebind. `holdLeaseNow` (the ordinary pass's pre-send fence, the self-heal fence, the fast loop's
   renew) never uses the view: a fresh read and a conditional renew; unreadable / NotFound / foreign
   = no send. Outside a window the status write's CAS proof is the lease read as before #248.
2. **Invalidated at once.** A renew answered 404 (read or patch) loses the view for good; a 409, a
   failed or an unknown renew drops the proof; a UID, holder or epoch mismatch is a loss. A Lease
   with another UID (deleted and created again) is not renewed and not adopted by the old tenure.
3. **Tests.** `UnitTestsLeaseViewWindow` (each rule); E2E `hw-keeper-lease-deleted` (K8: Lease deleted
   right after a status write's CAS; the old holder sends and commits nothing after that) next to K7.
   A delayed old map against the new leader's higher generation is refused by flared's fence-gen
   (S-F0..S-F3, `stale_leader`); K7/K8 show the old holder sends none.
4. **Cost.** None in the window: the scope is bound for the window's whole path, so the measured
   window (3 rounds, no renew in the serial path) is unchanged when the keeper is healthy. Outside the
   window a status write reads the lease (one read, as before #248).

## §11 Window-only fence capability; ledger epoch floor (review of PR 252)

* `Bridge.leaseFenceNow` / `holdLeaseNow` ALWAYS do a fresh `getLease` and a conditional renew. Neither the keeper's view
  nor the status write's remembered reading answers them.
* `Bridge.leaseFenceWindow leaseName ns identity caller` is the window-only capability. `caller` is the list of durable
  entries (partition, attempt, phase, handover id: `hoScopeEntries`) the call acts for. The view (and the remembered
  reading) answers only while the bound scope covers every one of them (`LeaseView.scopeCovers`) and the tenure
  (epoch, Lease UID) matches; any other caller reads the lease. `leaseViewEpoch/Proof/CasBefore/CasKept` take the same `caller`.
* Call sites: persistHistory (Main) general; prewarm, V1/V2 publish (`publishLiveMapTo`), targeted V2 publish,
  windowPre, windowTakeover, continuation prepare: window capability; status write CAS proof (`hoCasSaveInner`, caller =
  the partition's durable entry), `hoReads` prefetch, promote_prepare / window open epoch (`leaseViewEpoch`): window capability.
* The leadership generation is `startupGenerationL`: strictly above the highest `leaderEpoch` in the stored handover
  ledger (read at startup; an unreadable ledger exits so the pod restarts; a missing CR counts as 0).

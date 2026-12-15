# The operator's side of the 100 ms master-absent window (S4-2)

Design: `docs/design-handover-window-100ms.md` (revision 3). Node side:
`docs/handover-window-flared.md`. Code: `flare_operator/FlareOperator/StateMachine/HandoverWindowProto.lean`
(pure decisions, unit-tested in `FlareOperatorTests/UnitTestsHandoverWindowProto.lean`) and, for the
reads and sends, `Operator/Handovers.lean` (`windowPre`, `windowSeq`, `windowTakeover`, `windowDiscard`,
`windowRearm`).

**Off by default.** `FLARE_OPERATOR_HANDOVER_WINDOW=on` (with `FLARE_OPERATOR_HISTORY_CONTINUATION=on`)
turns the window sequence on. A handover whose old master or successor does not report
`handover_window_ops 1` and a `pod_uid` (`WindowProto.windowCapable`) keeps the legacy sequence, entry by
entry. Rollout order (design open item iv): **operator first, then flared**; the first generation a node
installs retires every operator that speaks the lines without `g`, so a flared-first rollout is not
possible and the operator-first one needs no flag day (the window stays off until every participant
reports the operations).

## Sequence of one window handover

```
requested ── pre-window (windowPre; time is free)
│   lease confirmed → leader generation g (CAS of status.handoverFence, windowEnsureGen)
│   → node-map ConfigMap carries g (annotation, one CAS) → fence_install g on old master,
│   successor, replicas (barrier: WindowProto.barrierDecision) → open on the successor (E' minted)
│   and the replicas → old master's identity and counter totals recorded in the entry
│   → status.handovers written by the guarded CAS (the entry has gen, hid, V1 intent)
demoting ── V1 (map tagged with g) to every pod
│   WINDOW (windowSeq, right after the V1 publish; the loop does not sleep between the steps):
│   fence_report (waits on the node for V1 and the forwards in flight; retried until 4 s)
│   → re-validation (boot / incarnation / master_id / epoch / dropped / failed, bindings read beside it)
│   → seal on the successor (S, master_id' are its; retried inside the 1 s sealing budget)
│   → seal on the replicas in parallel (S, master_id' from the successor), armed for live version + 1
│   → R4 gate: a partition with replicas needs ≥ 1 sealed replica
promoting ── (S4-3) V2 is committed at once, with no status write and no gates inside the window:
│            the gates were decided before it (below), the node-side open/sealed records carry a
│            restart; re-arm only if the live map moved; V2 tagged (g, hid), sent to every pod
│            (the successor's send is started first); the status write (promoting, V2 recorded)
│            follows the publish
done
```

Any failure inside the window (`tail_behind` of the successor, a refusal, a changed identity, a
re-validation difference, no sealed replica, the budget) is `rollBack`: `rollingBack` → the successor's
`discard g hid` → **V1' only after that discard answered `discarded`/`already`**
(`mayRollBackMap`) → every pod. A discard that does not answer keeps the old master fenced and raises the
alert below; V1' is never sent on a guess.

`stale_leader` from any answer stops the leader (`windowSuperseded`: the process forgets its generation,
the ConfigMap fence is dropped, CRITICAL line). Maps of the window carry `node sync <v> <g> <hid|->`
(`TcpClient.tagMap`): V1 and V1' with `g`, V2 with `g` and the hid; every other map is untagged.

## S4-3: what is inside the window

Only fence → fence_report → re-validation → seal → V2 publish remain. Moved out:

* **the `promoting` status write**: not written before V2 any more. Restart safety is the node side's
  (open / sealed / committed records, the takeover classification below) and the pre-window evidence
  (the `demoting` entry carries hid, gen, binding, V1/V2 intent). The entry is written after the publish
  (`status write (after V2)`); a restart in between finds `demoting` + the node records and takes over.
* **the promotion gates**: `windowPre` ends by deciding them against the state V1 will leave
  (`WinCommitReq.precompute` → `commitChecked … precompute`): the evidence reads, the history store, the
  fresh read of the successor and the history intent's write all run there, with the intent expecting the
  version V2 will take (live + 2). The window's commit is `windowFastCommit`: it checks in memory that the
  cluster map's members are what the decision was made on (`gateDigest`) and that the intents are still
  pending, and commits V2 with the intents' ids. The successor's pod, process and copy are re-read by the
  window's own re-validation. A decision that does not stand is dropped (with its intents) and the ordinary
  gates run at once (the old behaviour, slower). A rollback or an abandoned handover drops it
  (`WinCommitReq.drop`); otherwise the intent's own rule (persisted version ≥ expected, id not carried) does.
* **the ledger write before the publish**: the tick's write of a window's V2 is made after the publish.
* the V2 publish starts the successor's send first (`broadcastFirstKeysRef`); the ConfigMap write of the
  publish (SAF-09 persisted-version fence) stays in front of every send.

Not done: pre-established connections; V1 to the old master first (S4-4) — V1's publish, awaited by all
pods, still sits inside the measured window.

## Fencing points (design P1-1 table)

| side effect | point | here |
|---|---|---|
| flared operations | node, in the exclusive section | every line carries `g` (`WindowProto.*Cmd`, `armLine`, `discardLine`) |
| maps | node map gate | `tagMap` |
| `node-map` ConfigMap | resourceVersion + annotation `flare.gree.net/fence-gen` | `Bridge.installConfigMapGen`, `writeConfigMapFenced` (one JSON patch that tests the resourceVersion; the cache of the last own write makes it one call) |
| ledger entries | the same patch tests `/status/handoverFence/gen == g` | `Bridge.casHandoversWith` (a refusal is re-read; a larger stored generation supersedes the leader instead of a blind retry) |
| ledger entry overwritten by an older generation | `HandoverDrive.casAllowed` | `s.gen > x.gen` refused |

## Takeover and restart (design §5.2)

A running entry whose `gen` this process did not win (`needsTakeover`) is handled first: the process wins a
newer generation, installs it (barrier: the successor must answer, else the entry is `HALTED` and asked
again with its own generation kept), reads the snapshots and classifies with `WindowProto.recover`:

| successor | old master | decision |
|---|---|---|
| committed | – | forward only (V2 to the rest) |
| sealed | gone, or deadline left | go on with V2 (S, master_id', E' from its snapshot; records re-armed) |
| sealed | alive, deadline over | roll back |
| open / none | not at V1 | abandon (discard, nothing to roll back) |
| open / none | at V1 | roll back |
| open / none | unreadable | halt (R3: a handover does not promote; the failover rules decide) |
| unreadable | – | halt, alert, no V1' |
| discarded | – | roll back (or abandon when V1 is not applied) |

## The reviewer's open items

* **CAS contention on the generation**: bounded retry (8 attempts), back-off 25 ms doubling to 800 ms plus
  0–24 ms from the holder identity; a lost CAS re-reads the stored value; on giving up the handover stays
  `requested` (nothing was sent). Two racing leaders always get distinct values (CAS of one object), the
  smaller is fenced — a contended takeover costs time, not safety. (`genRetry`, `genBackoffMs`)
* **The wait while a not-yet-installed pod applies an old V2**: bounded by the next map of the live leader,
  V1' of the rollback (`rollbackPublishMs` = 5 s ≪ `master_wait_ms` = 20 s); the alert is at half the client
  wait (`absentAlertMs` = 10 s).
* **Alert when the successor is unreachable**: after 5 s of silence (`successorSilentAlertMs`) a CRITICAL line
  and the Event `FlareHandoverSuccessorUnreachable`, repeated every 30 s; V1' is not sent meanwhile.
* **Migration from an operator without `g`**: see the top (operator first; legacy lines work until a
  generation is installed; the window is used only when every participant reports it).

## E2E

Suites (`E2E/Tests/HandoverWindowE2E.lean`, registered in `E2E/Main.lean`, groups in
`.github/workflows/e2e-tests.yaml`): `handover-window-pvc`, `handover-window-tmpfs` (window measurement,
5 handovers under load, max / p99 reported), `handover-window-sf0-before-fence-report`,
`handover-window-sf0-before-seal`, `handover-window-sf0-before-v2`, `handover-window-sf1-flared`,
`handover-window-sf1b-partial`, `handover-window-sf1c-sealed`, `handover-window-sf2-map`,
`handover-window-sf3-configmap`, `handover-window-sf4-ledger`, `handover-window-sf5-gen-race`,
`handover-window-sf6-seal-fail`, `handover-window-sf6-promotion-fail`, `handover-window-seal`. The stopped-leader cases use the operator test seam
`FLARE_TEST_WINDOW_PAUSE_DIR` (`pause-<name>` / `reached-<name>`; names `after-lease`,
`before-fence-report`, `before-seal`, `before-v2`, `before-v1prime`); `fail-seal` / `fail-promotion`
(one shot) make the leader's own seal fail / the promotion gates refuse V2 (S-F6).

## Not in this change (see the report)

* plan A: the window still contains the V2 publish's ConfigMap write (SAF-09 fence).
* the replicas' arm after a skipped-and-retried V2 (the armed-send retry re-arms the successor only): a
  replica armed for a version that did not go out leaves the continuation at its deadline (it rebuilds;
  nothing is lost).
* V1 goes to every pod and is awaited before `fence_report` (S4-4: old master first).

## The ledger generation must persist (E2E 48791085697)

`status.handoverFence` (`gen`, `holder`) is part of the FlareCluster CRD
schema (`helm/flare-operator/templates/crds.yaml`). Without it the API server
pruned the value written by the generation CAS, it read back as 0, and the
ledger patch's `test` on `/status/handoverFence/gen` was refused ("request is
invalid"): no ordered handover, then a failover.

- After winning a generation the operator reads it back
  (`WindowProto.readbackOf`). A value that is not the one written is
  `notPersisted`: CRITICAL line, the window is not used by this process
  (`windowLedgerBrokenRef`), and the handover takes the legacy sequence at
  once — before any `fence_install`/`open` is sent. A larger stored value is a
  lost race (retry next tick).
- A ledger write refused with a stored generation *smaller* than the entry's
  is `notPersisted`, not "superseded" (`WindowProto.fencedBy`): the same
  fallback, never a halt of the ordered handover.

## A takeover never rolls back to a replaced old master

`WindowProto.recoverFor` takes whether the old master's pod is still the one the
window opened on (the entry's `oldUid`). A pod replaced under the same name is
another process with its own, possibly empty, copy: V1' would make it the master
and the replicas could not follow it (the record's holder binds the old copy
id). Before the seal the takeover therefore discards the successor's record and
abandons the window (`.oldGone`: aborted, `noRollback`, no V1'); the failover
rules promote a replica. A sealed successor still goes on (it holds every
acknowledged write). A sealed
successor goes on whatever the old master's state: the old rule rolled back when the
old pod was still alive and the demote's 10 s deadline had passed, and V1' then
let a master that was being deleted (its preStop running) accept writes again;
the unreplicated tail it had acknowledged was lost when it exited (S-F1c, S-F3:
4 acknowledged writes missing). The record's own commit deadline is enforced by
flared. `Handover.step` also never sends V1' (rollingBack) to a pod replaced
under the old master's name (aborted, `noRollback`). If the discard is not confirmed the entry halts and is
asked again.

A takeover never rolls back to a terminating old master. When the old master is
fenced (V1 applied), nothing is sealed (or the record was discarded) and its pod has a
deletionTimestamp, V1' would let a master that exits after `drainSeconds` accept
writes again (S-F2: master absent 94 s, failover "NOT LOSS-FREE", CONNERR 2032).
`WindowProto.recover` answers `reHandover` instead: the successor's (and the
replicas') record of the old hid is discarded (confirmed, as for any V1'), then
`windowOpenAll` opens a fresh window under the taking-over leader's generation
(new hid, new E', demote time reset, V1 kept); the ordinary steps then run
fence_report → seal → V2, so writes only wait (no_partition_available / TIMEOUT).
If the fresh window does not open the entry halts and is asked again; when the old
master exits first it is unreadable/gone and the existing loss-free failover rules
decide. The old master unreadable before the seal still halts; not fenced is still
abandoned. The window's own in-leader rollback and the legacy ordered handover's rollback are
guarded the same way (next section); with a live old master they discard the
pending records before V1' and are followed by the retry.

## No rollback map V1' to a terminating or gone old master, on any path

Every sender of V1' goes through one guard in `runHandovers` (the single place
that commits a rollback map: `act == .send` while `Handover.rollbackDue`), right
before the status write and the window's discard. The pods are read again at
that point (the tick's list may predate the deletion; unreadable = nothing is
sent). `Handover.rollbackGuard`: a pod with the old master's name and the
entry's UID that is not terminating gets V1' as before; a **terminating** pod
(deletionTimestamp) never does: the partition is handed over again; a pod that is
not listed under the UID (gone, replaced, unreadable) gets nothing this tick (the
step's own rule, `noRollback` + the failover rules, applies next tick).

**The legacy handover that starts again after its demote (S10, tmpfs).** The legacy
ordered handover (generation 0) that is rolled back to a terminating old master
starts again from `requested` with the next attempt and **V1 kept** (`restartAfterDemote`):
the old master is already the Master/Down placeholder. The `requested` step demanded
the successor's R3 reading `eligible` (`handoverSuccessorOk`), and `eligible` needs a
master in the map (`partitionHasMaster`: an Active one; the placeholder is Down), so
no copy could ever pass: the entry waited `startMs` (30 s), aborted, was handed over
again, three times, and left the partition to the failover once the old pod was gone
(its last resort needs the ex-master read empty or the wait expired). Observed in
E2E 48948502130 / 48948507001 (S10 on tmpfs: the cut makes the first attempt's drain
unclean, the old master's pod stays terminating for its whole preStop drain, the next
leader never reaches "HANDOVER p0 done"); the first attempt's unclean drain is timing
(the PVC variant and 348760a1 passed with a clean one). For such an entry
(`requested`, V1 recorded, no generation) the successor is accepted on the evidence
the history continuation's barrier asks of a replica after V1
(`HandoverDrive.redemoteWhy`, which reuses `HistoryContinuation.excluded`): the old
master's last sequence L is read, the successor's WAL follow cursor equals L with the
same source epoch and master_id, nothing is in flight from the old master to it, no
partial or quarantined copy, no repair pending, an Active Ready slave, a complete
binding, and its class passes the handover's own commit rule
(`PromotionEvidence.handoverCommitAllows`: never forbidden or unknown). A successor
behind L (a follower cut off before the demote) is not accepted: the entry waits, with
the reason in the log (`HANDOVER pN: started again after the demote ... not accepted
yet: why`). The step then demotes again (V1 re-sent, fresh counters) and only a clean
drain promotes (`drainProven`), unchanged. A first attempt, a window entry and every
other phase keep the `eligible` rule or their own sequence. Unit tests:
`UnitTestsHandoverWindowProto` (S10 tmpfs).

**Attempts used up against a terminating, reachable old master (S9).** When every
attempt of an ordered handover aborted (the cut kept the replica from the old master's
last sequence) and the old master's pod is terminating, no V1' is sent, so the map keeps
only its Master/Down placeholder. The replica reads R3 `revalidating` (flared's map names
no master) and has no master to re-validate against, the one-map drain skipped the Down
node, and the partition stayed master-less for the pod's whole grace period even after
the cut was gone (E2E 49255965453, `node-ops-switch-abortexhaust` and `-tmpfs-`: three
aborts, then 90+ s of "history being re-validated against the present master" and
`partitions_masterless`). Now:

* `detectDrainingNodesPure` takes a terminating **Master/Down** node as a drain key
  (nothing else leaves a Master in Down: failover and the dead-node path demote it to a
  Proxy; a node held by a ledger is still left to the ledger, `drainHeldKeys`, and an
  aborted entry that can still be retried holds it).
* Each pass, for a listed, terminating placeholder, `placeholderDrainReadings` reads the
  old master and every Active slave of its partition and asks
  `HandoverDrive.placeholderDrainWhy`: the old master answers and its own role is no
  longer `master` (V1 applied, it writes nothing), the replica's WAL cursor is the old
  master's last sequence (same source epoch and master_id, nothing in flight, Active
  Ready slave, complete binding, no partial / quarantined copy, no repair pending), and
  its class passes the handover's commit rule (never forbidden or unknown: its history
  is the recorded last master's, else it is refused as `rejoining` / `unknown`).
* A replica so proven is judged with the placeholder not counting as the present master
  (`Observed.drainProven`; `classifyWithDrain` lifts only `lagging` to `eligible`) and is
  taken out of the R3-withheld / follow-unfit / follow-unproven lists of that pass. The
  commit reads it again as for any promotion (class, pod UID / boot id / copy id, the
  history intent). Nothing proven, nothing promoted: the placeholder is kept (the drain
  guard's CRITICAL "no promotable successor") and the partition stays as it was.
* The old master is demoted to a live proxy in the same map that promotes the replica
  (`handleDrainWithPromotion`): never two masters.

If the old master's pod is gone instead, nothing here applies (it is no drain key and the
Down placeholder is not dead-detected): the existing rules decide once the pod registers
again as a slave of its partition. The partition then has no master in the map, the
revalidating replica reads `lagging` (the recorded history), and the masterless refill
seats at most one master, holding the lagging copy while the ex-master may return and
logging NOT LOSS-FREE when it is seated after the hold. Unit tests:
`UnitTestsPlaceholderDrain`.

**Unknown old UID.** A ledger entry without `oldUid` (legacy / damaged ledger;
`Entry.fromJson?` yields "") cannot tell a same-name replacement pod from the old
master. It is never "the same incarnation": every comparison of the old identity
(takeover classification, the normal path's `oldSameProcess`, the retry, the
guard's listed check, the terminating check) goes through `Entry.isOldPod`, which
needs a recorded, matching UID. Such an entry therefore never gets V1' (the guard
holds, the takeover abandons the window, the failover rules decide), and an ordered
handover is not started without the pod's UID. E2E: `handover-window-sf7-legacy-old-uid`.

*Proof by process.* A taking-over leader may still prove the old master of such an
entry: the pod of the old master's name answers with the flared boot id
(`reconstruction_boot_id`: time, pid, random — one per process) that the demote
recorded in the entry (`oldBoot`). Equal = the same process; the entry then takes
that pod's UID (`Entry.adoptOldUid`) and the ordinary comparisons apply, so a
terminating old master gets the fresh window (no V1') at once, as with a recorded
UID. Another boot id, no recorded boot id or an unreadable pod prove nothing: the
old master is gone (`oldGone`, design 5.2 "old master lost, before the seal": no
promotion by the handover, no L to seal against, the failover rules decide and
alert NOT LOSS-FREE). In S-F7 the replaced pod is still the terminating original
when the next leader takes over, so the proof holds and the window re-opens.
The adopted entry is written by the ledger's CAS as the same handover: a stored
entry without `oldUid` and the same old master with the proven UID (`adoptsOldUid`,
only while the stored entry is not over; the same attempt's step, or the next
attempt's re-handover under the unchanged V1 with no V2 / V1' sent). Without this the
stored legacy entry refused every write of the adopted one and the fresh window
was never recorded (E2E 48906377732). Each takeover logs `TAKEOVER-CLASSIFY` with the
entry's old master / UID / boot id, the pod listed under that name, the stats read
and the boot id read, and the decision.
The takeover's result (the adopted UID, the re-handover's next attempt) is written by the CAS
before the tick goes on: a second re-handover in the same tick (a refused promotion) would
otherwise propose attempt 3 over the stored attempt 1, which the CAS refuses (E2E 48913416964).
A re-handover (`windowReHandover`) drops, once the successor's discard is confirmed, the history
intent the discarded window's precomputation persisted (`WinCommitReq.drop`, ids from
`AuthoritativeHistory.windowIntentIds`: that partition and that successor only). The old leader
wrote it; left pending it makes `beginIntent` refuse the fresh window's promotion ("partition
already has a pending history intent", E2E 48917523394). The gates are unchanged. Every refusal
of the promotion gates, the rebuild gate or the merge onto the live map logs the gate and its
inputs (`refusePromotion`, `PROMOTION REFUSED (gate: ...)`), and the handover's REFUSED line
carries that text with the attempt, hid, generation and live map version.

Senders of V1' (all end in that one `.send`):

| path | how it reaches the send | guard |
| --- | --- | --- |
| window: fence / re-validation / seal / replica-gate failure | `windowSeq` returns `.rollBack` (`toRollBack`), `rollingBack` | re-handover |
| window: re-arm failure before V2 | `windowRearm` fails, `toRollBack` | re-handover |
| window: V2 refused by the promotion gates (before any replica committed) | `aborted`, `act = send` | re-handover |
| legacy / continuation: prepare failed, no replica committed, successor lost eligibility / changed, old master restarted, V2 refused | `Handover.step` returns `rollingBack` / `aborted` + `.send` | new attempt |
| a resumed `rollingBack` / `aborted` entry (restart, lost lease) | `Handover.step` `.send` | same guard |
| taking-over leader (`windowTakeover`) | `recoverFor` | `reHandover` (unchanged, shares `windowReHandover`) |

`Main.lean` only reads the rollback state (the node-move view, the intent
resolution); it sends nothing. The V2 senders are not rollback maps.

*Window:* `windowReHandover` (the takeover's re-handover, now shared): the old
hid's records are discarded (confirmed), then `windowOpenAll` opens a fresh
window under the entry's current generation for the next candidate (the entry's
successor while its pod is ready, else the pick of a new handover with its binding
read), V1 kept, demote time reset, the attempt + 1; the ordinary steps then run
fence_report, seal and V2. No ready candidate: the entry halts (nothing sent) until
one is ready or the old pod is gone.

*Legacy:* `Handover.restartAfterDemote`: the next attempt from `requested` with
the next candidate (V1 kept; the demote is re-sent idempotently), the aborted
attempt's pending records discarded. With no candidate or the attempts used up the
entry ends `aborted` + `noRollback` (`abandonRollback`): the failover rules seat a
master once the pod is gone, never V1'.

The ledger's CAS (`HandoverDrive.reHandoverAfter`) accepts that next attempt over
a stored `rollingBack` / `aborted` / running entry of the same old pod only when
neither V2 nor V1' was sent and V1 is unchanged; a lower or equal attempt is still
a stale writer.

The history intent a window's precomputation persisted is removed when the
window ends without V2 (`WinCommitReq.drop partition successor`): at a
takeover's rollback/abandon (the intent was written by the process that opened
the window), when an entry becomes aborted/rolling back with no V2, and by the
resolution pass for an intent whose window entry ended without V2. Otherwise it
stays pending and every later promotion of the partition is refused or held.

## A registering node gets the current generation

A pod recreated on an empty volume holds generation 0, and a node at 0 takes any leader's `fence_install`. When a node registers (`node add`) the operator therefore installs the ledger's current generation (`status.handoverFence.gen`) on it before it takes part: the first attempt is waited for (at most 5 s, then the registration is answered), the attempts go on in the background (every 2 s, at most 90 s). Nothing is sent while the ledger holds 0 (the window was never used); a node that already holds a newer generation answers stale, which counts as done. A takeover (B) therefore does not wait for the deleted master's pod: it installs its generation on the pods present after about the lease's expiry, and a pod that appears later receives the ledger's generation when it registers. Until then such a pod answers `refused:not_installed` to every window operation and to a map that would make it master (test_window_pod_without_generation_takes_no_leader_operation_until_installed).

## What lies inside the master-absent window, and what ends it (2026-12-12)

E2E 48906389006 (handover-window-tmpfs, the 2nd handover) measured one window of
5436 ms (bound 2000 ms) from the log markers `window opens: V1 publish begins` to
`window closes: V2 published and confirmed`; the other windows of that run and of
the runs before took 347–680 ms (one 1032 ms). The timed steps inside it summed to
about 0.4 s (fence 9 ms, seal 27 ms, sealing 54 ms, V2 commit 0 ms, V2 publish
288 ms); about 5 s had no timer. Observed: the V1 publish, the tick between the seal
and the V2 commit, and the per-target answers were untimed; every send of that
window was `reply-confirmed=true`, no `[Retry]` and no lease line. Not observed: which
of the untimed steps took the time. Inferred from the code, the steps that can take
seconds inside the window are:

1. the V1 publish's own kubectl calls before its first byte: the lease fence
   (renew-and-read when the status write's reading is older than 1.5 s), the
   ConfigMap write of the map's version (a fenced patch, a re-read on a stale
   resourceVersion, then the `retry` loop with its back-off) and the pod list;
2. the tick between the seal and the V2 commit read the terminating old master
   (`podStatsOf`: a direct read with a 1.5 s budget, then a `kubectl exec` with a 3 s
   `timeout`) although nothing in the step of a `promoting` window entry without V2 uses
   that reading;
3. the broadcast waits for every pod: a target that connects late or answers late
   holds the window for its 3 s connect + 3 s answer deadlines, though only the
   successor and the sealed replicas are needed for the window to end.

The 1032 ms of 5ef1312a is of the same class (it is below the 3 s connect deadline,
so (3) is not excluded there; (1) and (2) are).

### Timing (every in-window step)

`WINDOW TIMING` lines: the V1 publish, the sealing, `sealed -> V2 publish begins`
(the tick's reads, the commit), the V2 publish, and one summary line at the close; per
broadcast the pod list, the hold decision, the sends, the slowest answer and every
target that answered after 300 ms or not at all (`WINDOW TIMING vN: <pod> answered
after N ms`, `did not answer in N ms — abandoned`); `PUBLISH TIMING` for the lease
fence, the persist, the publication gate and the broadcast of each publish;
`WINDOW PREWARM` for the work moved out (below); `read: the successor before the V2
commit` as a step.

### Changes

* Before the window opens, a V1 of a window entry prewarms what its publish needs
  (`prewarmWindowPublish`: lease reading, persisted version, pod list). None of it takes effect
  on a pod; the publish finds the reading standing, the version covered and the listing young,
  and does each again when it does not (fail closed). The master is still the master
  until V1's first byte, so these seconds are not master-absent time; the marker now
  follows them, and `WINDOW PREWARM` reports them.
* The tick before the V2 commit does not read the old master (a `promoting` window entry
  with no V2 recorded: `Handover.step` reads nothing of it there; the fence and the drain
  were proven by `fence_report` and the re-validation).
* A send inside the window ends on its required participants
  (`HandoverWindow.requiredV1` / `requiredV2`, `broadcastRequiredRef`), and waits
  `stragglerMs` (200 ms) more for the others. V1: the old master (its `fence_report`
  waits for V1), the successor and the prepared replicas. V2: the successor (it
  becomes master only on the version it was armed for) and the sealed replicas (the
  records that make the continuation lossless). Not required for V2: the old master —
  fenced under the window's generation, it applied V1 and is leaving — and pods outside
  the window. The version stays `pending` while any pod has not confirmed it (`settled`
  is unchanged), so the pass sends it again to every pod, and
  `done` still needs every pod on V2 (`allApplied`): nothing is dropped, the
  stragglers are retried after the window. A required pod that did not confirm leaves the
  send unconfirmed as before. The retry, the hold of the successor and the rollback
  sends (V1') are unchanged; a send of a mixed tick (a legacy entry among the window's)
  waits for every pod.
* Test seam `FLARE_TEST_BROADCAST_DELAY_FILE` (lines `<pod> <ms>`; unset in production;
  only a window send and only a pod it does not require): the handover-window
  measurement suites delay the old master's V2 by 4 s in every second round and fail
  unless the window stays inside the 2 s bound and the send left that pod to the retry.

### The takeover's early write only carries the won generation

The takeover's result (the re-handover's next attempt, the adopted old UID) is written by the ledger's CAS before the tick goes on, but only when it carries the generation the takeover won (`WindowProto.takeoverResultNeedsWrite`). A result that kept the entry's own, older generation (a halt: asked again next tick) is not written: the generation test would refuse it, and the refusal's re-read (`fencedBy`) would take the taking-over leader itself for a superseded one and drop the generation it just won. S-F4 keeps both rules: A's late write is refused by the generation test, A re-reads once and stops; the takeover's own write carries the larger generation and goes through.

### The takeover converges: the entry follows the stored ledger

E2E 48923547627 (S-F4): A's re-handover (attempt 2) was refused by the generation test (the seam had bumped the ledger's generation), but the in-memory ledger kept it. The stored entry stayed at attempt 1 `demoting` without V1 (V1 is published before the tick's write), every later write proposed attempt 2 (`draining`) or 3 over it and `casAllowed` refused "may not follow", and each tick won a new generation that the stale entry's own refused write then superseded (`fence_report: stale_leader`, generations 12..22).

- A write refused as stale (`HandoverDrive.refusalMeansStale`: the check's refusal, or a failed `test` op of the patch; never a timeout or an unreachable API) re-reads the stored ledger; the tick ends with the stored entry of that partition (`HandoverDrive.rebaseOnStored`). Only the V1 the store never recorded is kept (same old pod, no V2 / V1' sent), because the takeover's classification needs it.
- `reHandoverAfter` lets the next attempt fill a V1 the stored entry lacks; the attempt is still the stored one plus one, another V1 is refused, no other jump is admitted.
- A refusal under the ledger's generation of this very leader is not a supersede (`WindowProto.fencedByOwn`); a larger one still is. S-F4's rule stays: A re-reads once and stops.
- A takeover result that kept the entry's older generation (a halt) ends the tick for that entry (`WindowProto.takeoverGoesOn`): no window operation is sent under a generation the nodes have left. The takeover is asked again next tick under the generation already won. The fence generation is persisted in the ledger before it is installed on any node, so an installed generation is never above the stored one.
- The successor may still hold the orphan record of the fresh window A opened (another hid, E2E 48928106816): flared clears an OPEN record opened under a lower generation when the takeover (generation G, installed) discards the stored entry's hid, so the discard is confirmed at once (`handover-window-flared.md`, *An open record of a lower generation is cleared*). A sealed record of another hid, or one of G itself, is still `refused:other_handover` and the entry halts as before; the operator needs no change.
- The takeover starts from the STORED entry of the partition (read at its start; the in-memory entry of a superseded attempt keeps only its V1), so its re-handover is the stored attempt + 1 (E2E 48931725721: memory attempt 2 over stored attempt 1 made the takeover's attempt 3 a jump). The re-handover is WRITE-AHEAD: its entry (attempt n+1, the hid derived from attempt and demote time, generation G) is written by CAS before any node gets an `open`; when the write fails nothing is opened. A crash or a lost write after the open leaves a stored entry with a hid, no E' and no opened replica; the next tick discards the records under that hid (own generation) and re-handovers with the next attempt (no attempt jump).
- The next leader waits for the lease to run out, but a SIGTERM no longer keeps a deleted leader alive for 30 s. The operator image starts the binary under `tini` (as PID 1 the binary ignored SIGTERM, so a deleted leader kept acting and renewing the lease until the SIGKILL after the 30 s grace period). A lease that has not run out is never taken, whatever the API says about the holder's pod (`LeaseKeeper.mayTakeOver`): a Pod object can be NotFound while its container still runs (force delete, node partition), the old leader keeps acting while its last confirmed lease has time left (`leaseStandingNow`), and no lease transition proves that the nodes' fence precedes every one of its operations. An early takeover on NotFound (6c8b3761) was removed for that reason; the expected cost is up to one lease duration (15 s) more master absence after an operator pod that is killed without a clean SIGTERM.

- A clean SIGTERM releases the lease, so the next leader does not wait for the expiry (S7 / S-F7: a deleted leader left the master handover 15 s without an operator, the master's preStop got no `serving off` reply and clients read CONNERR). The leader installs a SIGTERM handler that only sets a flag (`c/sigterm.c`, `Operator/Sigterm.lean`; without a handler tini's SIGTERM ended the process with the lease still held). From the flag on, every lease fence refuses (`holdLeaseNow` answers not held, `leaseStandingNow` drops its remembered reading: `LeaseKeeper.mayAct`), so no send, history write, handover step or delete is started. At the next boundary BETWEEN passes (a handover is stepped and its ledger saved inside a pass: that state is the one a crash leaves, the ledger rules apply unchanged) the loop's own thread stands the pod label down, releases the lease and exits; nothing else acts, so the old leader does nothing after the release. The release is a patch that tests the observed resourceVersion and the holder, clears the holder, sets `leaseDurationSeconds` 1 and dates the renewal in the past (`leaseTransitions` untouched: the takeover bumps it, the broadcast fence is unchanged). A pass that does not end within 8 s of the signal is abandoned and the process exits without a release; a release that fails (conflict, API down) is retried 3 times and then left to expire. A crash or SIGKILL runs no handler: the lease is still waited out (15 s), as above.
- A takeover that goes on with a SEALED record starts from the stored entry (demoting) and takes the V2 a superseded attempt already committed (E2E 48936537179: S-F1c, S-F2, S-F3, sf0-before-v2). Leader A committed V2 to the live map and was superseded before its promoting write (refused: the ledger's generation moved on), so the stored entry is still demoting without a V2. Taken as it is, the ordinary promoting commit finds the live map already promoting the successor, changes nothing ("refused by the promotion gates"), and the refused promotion aborts and re-handovers every tick (the fresh window's successor is not eligible: it was discarded and re-opened over and over). `WindowProto.adoptLiveV2` records the live version as the entry's V2 when the live map's master of the partition is the successor and its version is above V1; the sealed record stays authoritative (S, master_id', E' from the successor's snapshot), the entry moves to promoting under the won generation and that step is written by CAS (`takeoverGoOnNeedsWrite`: stored demoting -> promoting of the same attempt, higher generation) before the tick goes on, without opening a window. A live map that does not promote the successor (V2 not yet committed) leaves the entry as it is: the ordinary step commits V2 once.

## Switch E2E latency verdicts: the classes (decision 2026-12-15, option A)

* **2 s hard gate** (every request's full wait; default for any suite not listed below): healthy planned
  operations — `node-ops-switch` delete, rolling, rollboth, drain, helm-upgrade, cordon master/replica (tmpfs / nfs / zone
  variants), the continuation delete/cordon, `history-continuation-handover-load*` and the healthy `handover-window-*` cases.
* **Approved fault-injection class** (`faultInjectionSuites` in `E2E/LoadWriter.lean`, one line of reason per suite):
  abortretry (S8), rollbackloss (S8b), savefail (S7), leasetakeover (S10), observefail (S11), abortexhaust (S9), gate (S5); the handover-window stale-leader and own-rollback cases
  (`hw-sf0-*`, `hw-sf1*`, `hw-sf2-map`, `hw-sf3-configmap`, `hw-sf4-ledger`, `hw-sf6-*`, `hw-sf7-legacy-old-uid`); the continuation
  seams `hc-load-delayed`, `-restart`, `-dropped`, `-expired`; and the odd (4 s V2 delay) rounds of `handover-window-measure`
  (per-round class, the even rounds keep 2 s; a failing round no longer stops the 5-round table).
  An acknowledged request must not wait longer than W = 20 s (fail); ACK loss 0 and the error-kind bounds are unchanged;
  every wait over 2 s is reported on the latency line with the class name (count, max). Adding a suite to the class is a
  one-line change of that list; there is no flag.
  The cut scenarios without an error bound of their own (gate S5, abortexhaust S9) hold their error replies to
  `cutScenarioErrorCaps`: only `no_partition_available` (wait ≤ W + 1 s), `CONNERR` (refused connect, ≤ 2 s) and
  `TIMEOUT` (the client's deadline Tc = 30 s against an address the cut black-holes, ≤ 31 s), each sent between the cut
  and the end of the scenario; the count follows from that window and is reported by kind.

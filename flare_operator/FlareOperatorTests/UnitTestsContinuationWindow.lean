/-
  UnitTestsContinuationWindow.lean — the continuation handover's shortened
  master-absent window (docs/design-continuation-window-2s.md, reviewer
  conditions of 2026-12-15): the gates decided before V1 and re-read in the
  window (A), the `promoting` and tick-end writes after the V2 publish (B), the
  ConfigMap persist with a precondition (D), no `preparing` write and the
  discard of the derived handover id on every abort and rollback after V1
  (E, P-A), a status-write failure at EACH write of the new order (P1), and the
  V2 the live map holds before a write names it. Called from UnitTests.run.
-/
import Lean.Data.Json
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.K8s.Bridge

namespace FlareOperator.UnitTestsContinuationWindow

open FlareOperator.Handover

private def fresh : Entry :=
  { partition := 0, oldMaster := "m:12121", successor := "s:12121", startedMs := 1000, phaseMs := 1000 }

private def okObs (now : Nat) : Obs :=
  { nowMs := now, successorEligible := true, oldBoot := some 7, droppedToSuccessor := some 3,
    failedToSuccessor := some 0, inFlightToSuccessor := some 0, oldMapVersion := some 0,
    preFwd := some PreFwd.clearOlder,
    successorBinding := some "u1|b1|c1" }

private def ccfg : Config := { continuation := true }

/-- `sub` occurs in `s`. -/
private def has (s sub : String) : Bool := (s.splitOn sub).length > 1

/-- V1 recorded and drained: the entry `preparing` (P-A: the ledger holds `demoting`). -/
private def demoting : Entry :=
  { fresh with phase := .demoting, demotedMs := 1100, phaseMs := 1100, v1 := some 5, oldBoot := some 7,
               dropped0 := some 3, failed0 := some 0, successorBinding := "u1|b1|c1", drainProven := true }

private def preparing : Entry := { demoting with phase := .preparing }

private def prepared : Entry :=
  afterPrepare preparing 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2")]

private def withV2 : Entry := recordSent prepared 6

private def committedAll : Entry := { withV2 with committed := ["r1:12121"] }

private def allPods : List String := ["m:12121", "s:12121", "r1:12121", "r2:12121"]

-- ═══════════════════════════════════════════════════════════════════════
-- the seam and the gate
-- ═══════════════════════════════════════════════════════════════════════

private def seamResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let p := HandoverDrive.SaveSeam.parse
  r := r ++ [("seam: `tickend` moves a failure from the writes before an act to the tick's own write; without it the seam is at the act",
              (p "committingReplicas ambiguous v2 once tickend").any (·.site == .tickEnd)
                && (p "committingReplicas ambiguous v2 once").any (·.site == .act)
                && (p "promoting unpersisted once tickend").any (fun z => z.once && z.site == .tickEnd && z.phase == .promoting))]
  let e2 : Entry := { withV2 with phase := .committingReplicas }
  r := r ++ [("seam: a write is failed only at the site its seam names, and only for the phase (and V2 state) it names",
              (HandoverDrive.SaveSeam.forWrite (p "committingReplicas unpersisted v2 tickend") .tickEnd [e2]).isSome
                && (HandoverDrive.SaveSeam.forWrite (p "committingReplicas unpersisted v2 tickend") .act [e2]).isNone
                && (HandoverDrive.SaveSeam.forWrite (p "committingReplicas unpersisted v2") .act [e2]).isSome
                && (HandoverDrive.SaveSeam.forWrite (p "committingReplicas unpersisted v2") .tickEnd [e2]).isNone
                && (HandoverDrive.SaveSeam.forWrite (p "committingReplicas unpersisted nov2") .act [e2]).isNone
                && (HandoverDrive.SaveSeam.forWrite (p "preparing unpersisted") .act [e2]).isNone
                && (HandoverDrive.SaveSeam.forWrite none .act [e2]).isNone)]
  -- several lines: the first line that names a seam for the write
  let lines := ["committingReplicas unpersisted v2 once", "committingReplicas ambiguous v2 once tickend", ""]
  r := r ++ [("seam: the file may hold one seam per line (V2 recorded AND the tick's own write failing together): the line used is the one that names the write",
              (HandoverDrive.SaveSeam.firstFor lines .act [e2]).map (·.1) == some 0
                && (HandoverDrive.SaveSeam.firstFor lines .tickEnd [e2]).map (·.1) == some 1
                && (HandoverDrive.SaveSeam.firstFor lines .tickEnd [fresh]).isNone)]
  -- the V2 the live map holds and no confirmed write names
  let ledgerWith := fun (x : Entry) => ({ entries := [x] } : Ledger).entries
  r := r ++ [("gate: an entry that names a V2 the ledger this process knows it wrote does not holds EVERY publish (fleet and targeted); named, it is as before",
              HandoverDrive.publishGate true [{ withV2 with phase := .promoting }] none
                (HandoverDrive.v2Unrecorded [{ withV2 with phase := .promoting }] (ledgerWith prepared)) == .skip
                && HandoverDrive.publishGate true [{ withV2 with phase := .promoting }] (some ["r1:12121"])
                  (HandoverDrive.v2Unrecorded [{ withV2 with phase := .promoting }] (ledgerWith prepared)) == .skip
                && HandoverDrive.publishGate true [{ withV2 with phase := .promoting }] none
                  (HandoverDrive.v2Unrecorded [{ withV2 with phase := .promoting }] (ledgerWith { withV2 with phase := .committingReplicas })) == .all
                && HandoverDrive.publishGate true [{ withV2 with phase := .promoting }] (some ["r1:12121"]) [] == .only ["r1:12121"])]
  r := r ++ [("gate: named means the same partition, attempt and V2: another V2, another attempt or another partition does not name it",
              HandoverDrive.durableNamesV2 [withV2] withV2
                && !HandoverDrive.durableNamesV2 [recordSent prepared 9] withV2
                && !HandoverDrive.durableNamesV2 [{ withV2 with attempt := 2 }] withV2
                && !HandoverDrive.durableNamesV2 [{ withV2 with partition := 3 }] withV2
                && !HandoverDrive.durableNamesV2 [prepared] withV2 && !HandoverDrive.durableNamesV2 [withV2] prepared)]
  r := r ++ [("gate: the 100 ms window's entries (generation > 0) are written after their V2 publish by design and are not asked",
              (HandoverDrive.v2Unrecorded [{ withV2 with phase := .promoting, gen := 3 }] []).isEmpty
                && !(HandoverDrive.v2Unrecorded [{ withV2 with phase := .promoting }] []).isEmpty)]
  r := r ++ [("gate: a held committingReplicas entry still limits a targeted send to its prepared replicas (unchanged), with V2 named",
              HandoverDrive.publishGate true [{ withV2 with phase := .committingReplicas }] (some ["r1:12121", "s:12121"]) [] == .only ["r1:12121"]
                && HandoverDrive.publishGate true [{ withV2 with phase := .committingReplicas }] none [] == .skip
                && HandoverDrive.publishGate false [] (some ["r1:12121"]) [] == .skip)]
  -- every path that publishes or persists the live map asks the same function
  r := r ++ [("gate: with nothing unrecorded the old decisions stand (no entry: everything; unknown ledger: nothing)",
              HandoverDrive.publishGate true [] none [] == .all && HandoverDrive.publishGate true [] (some ["a"]) [] == .only ["a"]
                && HandoverDrive.publishGate false [] none [] == .skip
                && (HandoverDrive.v2Unrecorded [prepared] []).isEmpty)]
  -- (D) the persisted map is replaced by the same or a higher version only
  r := r ++ [("persist: the node-map ConfigMap is replaced by the same or a higher version, never by an older one; an absent or unreadable stored value does not stop it",
              FlareOperator.K8s.Bridge.persistMayReplace 10 (some "version=10\nm:12121 role=1 state=1 partition=0")
                && FlareOperator.K8s.Bridge.persistMayReplace 11 (some "version=10\n")
                && !FlareOperator.K8s.Bridge.persistMayReplace 9 (some "version=10\n")
                && FlareOperator.K8s.Bridge.persistMayReplace 9 none
                && FlareOperator.K8s.Bridge.nodeMapDataVersion "version=42\nx" == 42)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (A) the in-window re-read
-- ═══════════════════════════════════════════════════════════════════════

private def fastResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let stands := fun (a b : Nat) (c d rdy : Bool) => HandoverWindow.legacyDecisionStands a b c d rdy
  r := r ++ [("A: the decision made before V1 stands only for the version it was made for, the same binding, a Ready pod and a reading that still allows the commit",
              (stands 7 6 true true true).isNone && (HandoverWindow.legacyDecisionStands 7 6 true true).isNone
                && (stands 8 6 true true true).isSome && (stands 7 6 false true true).isSome
                && (stands 7 6 true false true).isSome && (stands 7 6 true true false).isSome)]
  r := r ++ [("A: every doubt names why and runs the full gates: version moved, binding changed, pod not Ready (or terminating), commit decision refused",
              (stands 8 6 true true true).any (·.startsWith "the map version moved")
                && (stands 7 6 false true true).any (·.startsWith "the successor's pod, process or copy changed")
                && (stands 7 6 true true false).any (has · "not Ready")
                && (stands 7 6 true false true).any (has · "no longer allows"))]
  r := r ++ [("A: the version check comes first and the Ready check before the commit decision (an unreadable pod is not Ready: fail closed)",
              (stands 8 6 false false false).any (·.startsWith "the map version moved")
                && (stands 7 6 true false false).any (has · "not Ready"))]
  -- the continuation's V2 is taken in the same sequence: the entry after the
  -- prepare commits V2 with the drain proven and no replaced successor
  let (e, a) := step ccfg prepared (okObs 1400)
  r := r ++ [("A: the entry after the prepare asks for the targeted V2 commit with the drain proven and no fenced-out successor (the shape the fast path is taken for)",
              e.phase == .committingReplicas && a == .sendTargeted && e.drainProven && e.fencedOut.isEmpty && !e.successorBinding.isEmpty
                && e.v2.isNone && !e.hid.isEmpty)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (B) the writes after the V2 publish
-- ═══════════════════════════════════════════════════════════════════════

private def jsonRound (x : Entry) : Option Entry :=
  (Ledger.fromJson? ({ entries := [x] } : Ledger).toJson).bind (·.entries.head?)

private def moveResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let promoting : Entry := { committedAll with phase := .promoting }
  let row13 : Entry := { withV2 with phase := .committingReplicas }
  r := r ++ [("B U5: the `promoting` write moves after the V2 publish only when the ledger names the same V2 (the write of committingReplicas + V2), and never before it",
              HandoverDrive.writeAfterV2Publish true .send promoting [row13]
                && !HandoverDrive.writeAfterV2Publish true .send promoting []
                && !HandoverDrive.writeAfterV2Publish true .send promoting [prepared]
                && !HandoverDrive.writeAfterV2Publish true .send promoting [recordSent prepared 9]
                && !HandoverDrive.writeAfterV2Publish true .send promoting [{ row13 with attempt := 2 }]
                && !HandoverDrive.writeAfterV2Publish true .send { promoting with v2 := none } [row13])]
  r := r ++ [("B U5: only the continuation's promoting full send moves: not with the continuation off, not another act, not a sent full send, not without a handover id, not a window entry, not another phase",
              !HandoverDrive.writeAfterV2Publish false .send promoting [row13]
                && !HandoverDrive.writeAfterV2Publish true .none promoting [row13]
                && !HandoverDrive.writeAfterV2Publish true .sendTargeted promoting [row13]
                && !HandoverDrive.writeAfterV2Publish true .send { promoting with fullSent := true } [row13]
                && !HandoverDrive.writeAfterV2Publish true .send { promoting with hid := "" } [row13]
                && !HandoverDrive.writeAfterV2Publish true .send { promoting with gen := 3 } [row13]
                && !HandoverDrive.writeAfterV2Publish true .send { promoting with phase := .rollingBack } [row13])]
  -- U2: the two ledger states a restart can find recover the same way, with the same V2
  let a := jsonRound row13
  let b := jsonRound { promoting with committed := [], fullSent := false }
  let stepA := a.map fun x => step ccfg { x with committed := ["r1:12121"] } (okObs 1500)
  let stepB := b.map fun x => step ccfg x (okObs 1500)
  r := r ++ [("B U2: from the ledger JSON, committingReplicas + V2 (every replica read committed) and promoting + V2 (full send not recorded) both go on to a send of the SAME recorded V2",
              (stepA.map fun (e, ac) => e.phase == .promoting && ac == .send && e.v2 == some 6 && !e.fullSent) == some true
                && (stepB.map fun (e, ac) => e.phase == .promoting && ac == .send && e.v2 == some 6 && !e.fullSent) == some true)]
  r := r ++ [("B U2: the re-sent version is the recorded V2 while the live map is still at it (the persisted V2), else the existing version-advance path; never a version below the record",
              HandoverDrive.fixedVersion true (some 6) 6 == some 6 && HandoverDrive.fixedVersion true (some 6) 7 == none
                && HandoverDrive.fixedVersion true none 6 == none && HandoverDrive.fixedVersion false (some 6) 6 == none)]
  -- an arm answered refused:no_pending (already committed) re-publishes the same V2 and ends through the unarmed path
  let sentFull := recordSent promoting 6
  let allAt6 : List (String × Option Nat) := [("m:12121", some 6), ("s:12121", some 6), ("r1:12121", some 6)]
  let doneObs : Obs := { okObs 1600 with entryVersions := allAt6, successorOwnRole := some "master", successorAlive := true }
  r := r ++ [("B U2: after the re-publish (fullSent, successor unarmed because the arm was refused) the entry finishes on every pod at V2 with the successor master",
              (step ccfg sentFull doneObs).2 == .finish)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (E, P-A) the derived handover id
-- ═══════════════════════════════════════════════════════════════════════

private def discardResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let hid := HistoryContinuation.handoverId 0 1 1100
  r := r ++ [("E: the handover id is derived from the stored entry (partition, attempt, demote time): the prepare's id, and so is the one a restart sends again",
              HandoverDrive.derivedHid demoting == hid && HandoverDrive.derivedHid preparing == hid
                && HandoverDrive.derivedHid prepared == hid && prepared.hid == hid
                && HandoverDrive.derivedHid { demoting with attempt := 2 } != hid
                && HandoverDrive.derivedHid { demoting with demotedMs := 2000 } != hid
                && (jsonRound demoting).map HandoverDrive.derivedHid == some hid)]
  -- the entries the nine paths after V1 produce (the real transitions where the machine decides them)
  let draining : Entry := { demoting with phase := .draining }
  let path (name : String) (e : Entry) : String × Bool :=
    (s!"E U3 {name}: the entry the path produces (hid and prepared empty) is discarded under exactly the derived id, on the successor, every pod of the list and not the old master",
     HandoverDrive.derivedDiscardDue true e && !HandoverDrive.derivedDiscardDue false e
       && e.hid.isEmpty && e.prepared.isEmpty
       && (HandoverDrive.derivedDiscardTargets e allPods).contains e.successor
       && ["r1:12121", "r2:12121"].all (HandoverDrive.derivedDiscardTargets e allPods).contains
       && !(HandoverDrive.derivedDiscardTargets e allPods).contains e.oldMaster
       && HandoverDrive.derivedHid e == hid)
  let notEligible := (step ccfg draining { okObs 1200 with successorEligible := false }).1
  r := r ++ [path "1 (the successor is no longer eligible)" notEligible]
  let changed := (step ccfg draining { okObs 1200 with successorBinding := some "u1|b9|c1" }).1
  r := r ++ [path "2 (the successor's pod, process or copy changed)" changed]
  let restarted := (step ccfg draining { okObs 1200 with oldBoot := some 8 }).1
  r := r ++ [path "3 (the old master restarted)" restarted]
  let notDrained := (step ccfg draining { okObs (1100 + 10000) with inFlightToSuccessor := some 3 }).1
  r := r ++ [path "4 (not drained in time)" notDrained]
  let prepFail := (step ccfg preparing { okObs 1200 with successorEligible := false }).1
  r := r ++ [path "5 (preparing: the prepare cannot go on)" prepFail]
  -- 6: the gates refuse after row 10 (the entry the drive builds), V2 not recorded
  let gatesRefused : Entry := { prepared with phase := .rollingBack, committed := [], reason := "the promotion gates refused the successor: back to the old master" }
  r := r ++ [("E U3 6 (the promotion gates refuse before any replica committed): rolled back with the hid and the prepared set recorded; the derived id equals the recorded one and the discard still goes to every pod of the list",
              HandoverDrive.derivedDiscardDue true gatesRefused && HandoverDrive.derivedHid gatesRefused == gatesRefused.hid
                && (HandoverDrive.derivedDiscardTargets gatesRefused allPods).contains "r1:12121"
                && (HandoverDrive.derivedDiscardTargets gatesRefused ["m:12121"]).contains "r1:12121")]
  let zeroProven := (step ccfg { withV2 with phase := .committingReplicas }
      { okObs (1100 + 10000 + 5) with zeroCommitProven := true, successorAlive := true }).1
  r := r ++ [("E U3 7 (committingReplicas: zero commit proven at the deadline) → rolling back, discarded",
              zeroProven.phase == .rollingBack && HandoverDrive.derivedDiscardDue true zeroProven)]
  let oldGone := (step ccfg draining { okObs 1200 with oldSameProcess := false, successorEligible := false }).1
  r := r ++ [("E U3 8 (the old master's pod is gone: aborted, no rollback, finish) → discarded too",
              oldGone.phase == .aborted && oldGone.noRollback && HandoverDrive.derivedDiscardDue true oldGone)]
  let terminating := { notEligible with phase := .rollingBack }
  r := r ++ [("E U3 9 and 10 (the rollback to a terminating old master, a restarted operator finding rollingBack / aborted with V1): discarded before the entry is reset, from the stored entry alone",
              HandoverDrive.derivedDiscardDue true terminating && HandoverDrive.derivedDiscardDue true notEligible
                && (jsonRound terminating).any (HandoverDrive.derivedDiscardDue true)
                && HandoverDrive.derivedHid (restartAfterDemote terminating "r1:12121" 5000) != hid)]
  -- not due
  r := r ++ [("E U3: nothing is discarded for an entry before V1, one with a replica committed, a window entry, or a plain demoting/committing one",
              !HandoverDrive.derivedDiscardDue true { notEligible with v1 := none }
                && !HandoverDrive.derivedDiscardDue true { zeroProven with committed := ["r1:12121"] }
                && !HandoverDrive.derivedDiscardDue true { notEligible with gen := 3 }
                && !HandoverDrive.derivedDiscardDue true demoting && !HandoverDrive.derivedDiscardDue true withV2
                && !HandoverDrive.derivedDiscardDue true { withV2 with phase := .promoting })]
  r := r ++ [("E U3: the targets are the entry's own successor and prepared replicas and every pod of the list, once each",
              HandoverDrive.derivedDiscardTargets prepared ["s:12121", "r1:12121", "x:12121", "m:12121"] == ["s:12121", "r1:12121", "x:12121"])]
  -- U4: the next attempt
  let abortedAfterV1 := { notEligible with attempt := 1 }
  let cfgC : Config := { continuation := true }
  let deadline := 1100 + cfgC.handoverMs + cfgC.pendingGraceMs
  r := r ++ [("E U4: the next attempt does not start while the previous attempt's id is not confirmed discarded on every pod; it does once confirmed, and once the pending record's own deadline has passed",
              !HandoverDrive.nextAttemptMayStart cfgC abortedAfterV1 false 5000
                && !HandoverDrive.nextAttemptMayStart cfgC abortedAfterV1 false (deadline - 1)
                && HandoverDrive.nextAttemptMayStart cfgC abortedAfterV1 true 5000
                && HandoverDrive.nextAttemptMayStart cfgC abortedAfterV1 false deadline)]
  r := r ++ [("E U4: no wait without the continuation, for an attempt that never sent V1, or for a window entry",
              HandoverDrive.nextAttemptMayStart {} abortedAfterV1 false 5000
                && HandoverDrive.nextAttemptMayStart cfgC { abortedAfterV1 with v1 := none } false 5000
                && HandoverDrive.nextAttemptMayStart cfgC { abortedAfterV1 with gen := 2 } false 5000)]
  r := r ++ [("E U4: an entry started again after its demote is reset only once the old attempt's id is discarded (or its deadline passed)",
              !HandoverDrive.mayRestartAfterDemote cfgC terminating false 5000
                && HandoverDrive.mayRestartAfterDemote cfgC terminating true 5000
                && HandoverDrive.mayRestartAfterDemote cfgC terminating false deadline
                && (restartAfterDemote terminating "r1:12121" 5000).attempt == 2
                && (restartAfterDemote terminating "r1:12121" 5000).demotedMs == 0)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- P1: a status-write failure at EACH write of the new order
-- ═══════════════════════════════════════════════════════════════════════

/-- A model of the continuation's drive around its status writes, in the order of the code:
    `demoting` write → V1; P-A no write → prepare; `committingReplicas` write → V2 commit in memory →
    `committingReplicas` + V2 write → targeted V2 send; replicas committed → arm → V2 full publish →
    the tick's own write (`promoting`, after the publish). `stored` = what the API server holds, `known` =
    the ledger this process knows it wrote (HandoverDrive.durableNamesV2), `mem` = the entry carried to the next
    tick, `lines` = the seam lines still armed, `log` = the events in order. A tick ends with the tick's own
    write of the carried entry when it differs from the known ledger, and with an attempt to publish the live
    map (the periodic broadcast), which the gate decides. -/
private structure CW where
  stored : Entry
  known : Option Entry
  mem : Entry
  live : Nat
  lines : List String := []
  commits : Nat := 0
  log : List String := []
  /-- every publish with whether the ledger the process knows named the V2 the live map held (or none was) -/
  pubs : List (String × Bool) := []

private def cwNamed (w : CW) : Bool :=
  w.mem.v2.isNone || HandoverDrive.durableNamesV2 (w.known.toList) w.mem

private def cwLog (w : CW) (s : String) : CW := { w with log := w.log ++ [s] }

private def cwPub (w : CW) (name : String) : CW :=
  { cwLog w s!"pub:{name}" with pubs := w.pubs ++ [(name, cwNamed w)] }

private def cwWrite (site : HandoverDrive.SeamSite) (w : CW) (x : Entry) : CW × Bool :=
  let hit := HandoverDrive.SaveSeam.firstFor w.lines site [x]
  let (doWrite, ok) := match hit with
    | some (_, z, x') => HandoverDrive.SaveSeam.outcome (some z) x'
    | none => (true, true)
  let lines := match hit with
    | some (i, z, _) => if z.once then (w.lines.zipIdx.filter (·.2 != i)).map (·.1) else w.lines
    | none => w.lines
  let allowed := (HandoverDrive.casAllowed { entries := [w.stored] } x 1).toBool
  let w := cwLog { w with lines } s!"write:{x.phase}{if x.v2.isSome then "+v2" else ""}@{if site == .act then "act" else "end"}:{if ok then "ok" else if doWrite then "ambiguous" else "refused"}"
  let w := if doWrite && allowed then { w with stored := x } else w
  let w := if ok && allowed then { w with known := some x } else w
  (w, ok)

/-- The tick's own write and the periodic broadcast attempt at the end of a tick. -/
private def cwEnd (w : CW) : CW :=
  let w := if w.known == some w.mem then w else (cwWrite .tickEnd w w.mem).1
  -- the periodic broadcast of the live map: the gate decides (`v2Gate`)
  let unrec := HandoverDrive.v2Unrecorded [w.mem] w.known.toList
  match HandoverDrive.publishGate true [w.mem] none unrec with
  | .skip => cwLog w "bcast:held"
  | _ => if w.mem.v2.isSome then cwPub w s!"bcast:{w.live}" else w

private def cwTargeted (w : CW) (e0 e1 : Entry) : CW :=
  if e1.v2.isNone then
    let (w, ok) := cwWrite .act w e1
    if !ok then { w with mem := e0 } else
    let live := w.live + 1
    let e2 := recordSent e1 live
    let w := cwLog { w with live := live, commits := w.commits + 1, mem := e2 } s!"commit:{live}"
    let (w, ok2) := cwWrite .act w e2
    if ok2 then cwPub w s!"V2t:{live}" else w
  else
    let (w, ok) := cwWrite .act w e1
    if ok then cwPub { w with mem := e1 } s!"V2t:{e1.v2.getD 0}" else { w with mem := e0 }

private def cwTick (o : Obs) (w : CW) : CW :=
  let (e1, act) := step ccfg w.mem o
  let w :=
    match act with
    | .send =>
      match e1.phase with
      | .demoting =>
        let (w, ok) := cwWrite .act w e1
        if !ok then w else cwPub { w with mem := recordSent e1 (w.live + 1), live := w.live + 1 } "V1"
      | .promoting =>
        -- B: the write follows the publish when the ledger names the V2
        let after := HandoverDrive.writeAfterV2Publish true act e1 w.known.toList
        let (w, ok) := if after then (w, true) else cwWrite .act w e1
        if !ok then w else
        let e2 := recordSent e1 (e1.v2.getD 0)
        cwPub { w with mem := e2 } s!"V2full:{e1.v2.getD 0}"
      | _ => { w with mem := e1 }
    | .prepare =>
      -- P-A: no write of `preparing`
      let w := cwPub w "prepare"
      let e2 := afterPrepare e1 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2")]
      cwTargeted { w with mem := e2 } e1 e2
    | .sendTargeted => cwTargeted w w.mem e1
    | _ => { w with mem := e1 }
  cwEnd w

private def cwSeams (lines : List String) (start : Entry) (live : Nat) : CW :=
  { stored := start, known := some start, mem := start, live, lines }

private def cwIndex (w : CW) (s : String) : Option Nat := w.log.findIdx? (· == s)

private def p1Results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let count := fun (w : CW) (pfx : String) => (w.pubs.filter fun (n, _) => n.startsWith pfx).length
  -- no publish ever carries a V2 the known ledger does not name
  let allNamed := fun (w : CW) => w.pubs.all (·.2)
  for mode in ["ambiguous", "unpersisted"] do
    -- the write of `demoting`: no V1 in the failing tick, once in the next
    let w1 := cwTick (okObs 1100) (cwSeams [s!"demoting {mode} once"] fresh 4)
    let w2 := cwTick (okObs 1200) w1
    r := r ++ [(s!"P1 ({mode}) demoting write: V1 is not published in the failing tick; the next tick publishes it once",
                count w1 "V1" == 0 && count w2 "V1" == 1 && allNamed w2)]
    -- P-A: there is no write of preparing at all; a seam on it never fires and the prepare goes out in the tick
    let wp := cwTick (okObs 1250) (cwSeams [s!"preparing {mode}", s!"preparing {mode} tickend"] preparing 5)
    r := r ++ [(s!"P1 ({mode}) P-A: no `preparing` status write is made (the prepare is sent on the lease alone, the first write is committingReplicas); a seam on it never fires",
                count wp "prepare" == 1 && !wp.log.any (·.startsWith "write:preparing")
                  && wp.log.any (·.startsWith "write:committingReplicas")
                  && (cwIndex wp "write:committingReplicas@act:ok").isSome)]
    -- row 10: committingReplicas, V2 not yet recorded
    let r10a := cwTick (okObs 1400) (cwSeams [s!"committingReplicas {mode} nov2 once"] prepared 5)
    let r10b := cwTick (okObs 1500) r10a
    r := r ++ [(s!"P1 ({mode}) committingReplicas write (V2 not recorded): no V2 is committed or sent in the failing tick; the next tick commits it once and sends it once",
                r10a.commits == 0 && count r10a "V2" == 0 && r10b.commits == 1 && count r10b "V2t" == 1 && allNamed r10b)]
    -- row 13: V2 recorded
    let r13a := cwTick (okObs 1400) (cwSeams [s!"committingReplicas {mode} v2 once"] prepared 5)
    let r13b := cwTick (okObs 1500) r13a
    r := r ++ [(s!"P1 ({mode}) the V2-recorded write: V2 is committed once, NOTHING is sent in the failing tick (no targeted send, no broadcast), the carried entry names it; the next tick records it and sends it once",
                r13a.commits == 1 && count r13a "V2" == 0 && count r13a "bcast" == 0 && r13a.mem.v2 == some 6
                  && r13b.commits == 1 && count r13b "V2t" == 1 && allNamed r13b)]
    -- the tick's own write after the V2-recorded write fails too (the addendum)
    let bothLines := [s!"committingReplicas {mode} v2 once", s!"committingReplicas {mode} v2 once tickend"]
    let b1 := cwTick (okObs 1400) (cwSeams bothLines prepared 5)
    r := r ++ [(s!"P1 ({mode}) the V2-recorded write AND the tick's own write both fail: the live map holds V2 (v6) and the known ledger does not name it — every publish is held, none carries it",
                b1.commits == 1 && b1.live == 6 && b1.mem.v2 == some 6
                  && !(HandoverDrive.durableNamesV2 b1.known.toList b1.mem)
                  && !(HandoverDrive.v2Unrecorded [b1.mem] b1.known.toList).isEmpty
                  && b1.log.contains "write:committingReplicas+v2@end:ambiguous" == (mode == "ambiguous")
                  && b1.log.contains "write:committingReplicas+v2@end:refused" == (mode == "unpersisted")
                  && count b1 "V2" == 0 && count b1 "bcast" == 0
                  && HandoverDrive.publishGate true [b1.mem] none (HandoverDrive.v2Unrecorded [b1.mem] b1.known.toList) == .skip
                  && HandoverDrive.publishGate true [b1.mem] (some ["r1:12121"]) (HandoverDrive.v2Unrecorded [b1.mem] b1.known.toList) == .skip)]
    let b2 := cwTick (okObs 1500) b1
    r := r ++ [(s!"P1 ({mode}) …and recovers: the next tick writes V2 and only then sends it, once; one V2 commit in all; every publish after a write that names it",
                b2.commits == 1 && count b2 "V2t" == 1 && allNamed b2
                  && (match cwIndex b2 "pub:V2t:6", b2.log.findIdx? (· == "write:committingReplicas+v2@act:ok") with
                      | some p, some wi => wi < p
                      | _, _ => false))]
    -- (B) the moved write: after the V2 publish; its failure is not a rollback and not a second V2
    let m1 := cwTick (okObs 1600) (cwSeams [s!"promoting {mode} once tickend"] { committedAll with phase := .committingReplicas } 6)
    let m2 := cwTick (okObs 1700) m1
    r := r ++ [(s!"P1 ({mode}) the moved `promoting` write (after the V2 publish) fails: V2 was published once, named by the V2-recorded write; the entry is not rolled back; the next tick writes it and publishes no second V2",
                count m1 "V2full" == 1 && allNamed m1 && m1.mem.phase == .promoting && m1.mem.fullSent
                  && m1.known.any (·.phase == .committingReplicas)
                  && count m2 "V2full" == 1 && m2.commits == 0 && allNamed m2
                  && m2.known.any (fun x => x.phase == .promoting && x.fullSent)
                  && (match cwIndex m1 "pub:V2full:6", m1.log.findIdx? (·.startsWith "write:promoting") with
                      | some p, some wi => p < wi
                      | _, _ => false))]
  -- the whole order without a failure: demoting write, V1, prepare (no write), row 10, commit, row 13, V2t, V2full, moved write
  let ok1 := cwTick (okObs 1400) (cwSeams [] prepared 5)
  let ok2 := cwTick (okObs 1500) { ok1 with mem := { ok1.mem with committed := ["r1:12121"] } }
  r := r ++ [("P1 the order without a failure: the V2-recorded write precedes the targeted send, which precedes the full publish, which precedes the `promoting` write",
              (match ok2.log.findIdx? (· == "write:committingReplicas+v2@act:ok"), cwIndex ok2 "pub:V2t:6",
                     cwIndex ok2 "pub:V2full:6", ok2.log.findIdx? (·.startsWith "write:promoting") with
                | some a, some b, some c, some d => a < b && b < c && c < d
                | _, _, _, _ => false)
                && allNamed ok2 && ok2.commits == 1)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (D) the persist with a precondition, against an in-memory ConfigMap
-- ═══════════════════════════════════════════════════════════════════════

open FlareOperator.K8s.Bridge in
/-- An in-memory ConfigMap (resourceVersion, `data.nodeMap`) behind `CmOps`, with the calls it took and an
    optional rival that writes between the operator's read and its next request. -/
private def fakeCm (obj : IO.Ref (Option (Nat × String))) (cache : IO.Ref (Option String))
    (calls : IO.Ref (List String)) (rival : IO.Ref (Option (Nat × String))) : CmOps :=
  { cachedRv := cache.get
    setCachedRv := fun v => cache.set v
    read := do
      calls.modify (· ++ ["read"])
      match ← obj.get with
      | none => pure (.error "Error from server (NotFound): configmaps \"x-node-map\" not found")
      | some (rv, d) => pure (.ok (toString rv, some d))
    patchIf := fun rv d => do
      calls.modify (· ++ ["patch"])
      -- the rival writes first (once): between the operator's read and its request
      if let some (_, rd) := ← rival.get then
        rival.set none
        let cur := (← obj.get).map (·.1) |>.getD 0
        obj.set (some (cur + 1, rd))
      match ← obj.get with
      | none => pure (.error "NotFound")
      | some (orv, _) =>
        if toString orv != rv then pure (.error "the server rejected our request: test failed on /metadata/resourceVersion")
        else do
          obj.set (some (orv + 1, d))
          pure (.ok (toString (orv + 1)))
    create := fun d => do
      calls.modify (· ++ ["create"])
      -- a rival creates it first (once): the create is refused as AlreadyExists
      if let some (_, rd) := ← rival.get then
        rival.set none
        obj.set (some (1, rd))
        pure (.error "Error from server (AlreadyExists): configmaps already exists")
      else match ← obj.get with
        | some _ => pure (.error "AlreadyExists")
        | none => obj.set (some (1, d)); pure (.ok ()) }

private def mapV (v : Nat) : String := s!"version={v}\nm:12121 role=1 state=1 partition=0"

/-- (name, ok) of the persist checks that need IO. -/
def persistResultsIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  let mk := fun (o : Option (Nat × String)) => do
    pure ((← IO.mkRef o), (← IO.mkRef (none : Option String)), (← IO.mkRef ([] : List String)),
          (← IO.mkRef (none : Option (Nat × String))))
  -- steady state: the first write reads then patches, every later one is ONE request with the cached resourceVersion
  let (obj, cache, calls, rival) ← mk (some (5, mapV 8))
  let ops := fakeCm obj cache calls rival
  let a ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 9)
  let c1 ← calls.get
  calls.set []
  let b ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 10)
  let c2 ← calls.get
  r := r ++ [("D: the persist reads once, then every write is ONE request (a patch with the resourceVersion of the last own write)",
              a.toBool && b.toBool && c1 == ["read", "patch"] && c2 == ["patch"] && (← obj.get) == some (7, mapV 10))]
  -- another writer changed the object: the cached resourceVersion is refused, the object is read again and written
  let (obj, cache, calls, rival) ← mk (some (5, mapV 8))
  let ops := fakeCm obj cache calls rival
  let _ ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 9)
  obj.set (some (40, mapV 9))
  calls.set []
  let c ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 10)
  r := r ++ [("D: a stale resourceVersion is refused by the precondition; the object is read again and the same map is written on the fresh one",
              c.toBool && (← calls.get) == ["patch", "read", "patch"] && (← obj.get) == some (41, mapV 10))]
  -- the object holds a NEWER map: never overwritten
  let (obj, cache, calls, rival) ← mk (some (5, mapV 12))
  let ops := fakeCm obj cache calls rival
  let d ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 10)
  r := r ++ [("D: an object that holds a newer map is not overwritten with an older one (an error: the caller holds its publish)",
              !d.toBool && (← obj.get) == some (5, mapV 12) && (← calls.get) == ["read"])]
  -- a rival writes a newer map between the read and the patch: refused by the precondition, read again, still not overwritten
  let (obj, cache, calls, rival) ← mk (some (5, mapV 8))
  let ops := fakeCm obj cache calls rival
  rival.set (some (0, mapV 15))
  let e ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 10)
  r := r ++ [("D: a newer map written between the read and the patch is not overwritten (the precondition refuses, the re-read sees it)",
              !e.toBool && (← obj.get) == some (6, mapV 15))]
  -- … and an older rival write is replaced by the fresh patch
  let (obj, cache, calls, rival) ← mk (some (5, mapV 8))
  let ops := fakeCm obj cache calls rival
  rival.set (some (0, mapV 9))
  let f ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 10)
  r := r ++ [("D: an older rival write between the read and the patch is replaced on the fresh resourceVersion",
              f.toBool && (← obj.get) == some (7, mapV 10) && (← calls.get) == ["read", "patch", "read", "patch"])]
  -- the object does not exist: created, not applied
  let (obj, cache, calls, rival) ← mk none
  let ops := fakeCm obj cache calls rival
  let g ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 3)
  r := r ++ [("D: a missing object is created (never a blind apply); the next write has no cached resourceVersion and reads first",
              g.toBool && (← obj.get) == some (1, mapV 3) && (← calls.get) == ["read", "create"] && (← cache.get).isNone)]
  -- a create race: the rival's newer map wins and is not overwritten; an older one is
  let (obj, cache, calls, rival) ← mk none
  let ops := fakeCm obj cache calls rival
  rival.set (some (0, mapV 30))
  let h ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 3)
  r := r ++ [("D: a create race with a newer map (AlreadyExists) is read and not overwritten",
              !h.toBool && (← obj.get) == some (1, mapV 30) && (← calls.get) == ["read", "create", "read"])]
  let (obj, cache, calls, rival) ← mk none
  let ops := fakeCm obj cache calls rival
  rival.set (some (0, mapV 2))
  let i ← FlareOperator.K8s.Bridge.casPersistWith ops (mapV 3)
  r := r ++ [("D: a create race with an older map is replaced on the fresh resourceVersion",
              i.toBool && (← obj.get) == some (2, mapV 3))]
  -- another error (not NotFound / refusal): nothing is claimed persisted
  let (obj, cache, calls, rival) ← mk (some (5, mapV 8))
  let bad : FlareOperator.K8s.Bridge.CmOps := { fakeCm obj cache calls rival with read := pure (.error "kubectl failed (exit 1): connection refused") }
  let j ← FlareOperator.K8s.Bridge.casPersistWith bad (mapV 10)
  r := r ++ [("D: an unreadable object is an error, never a claimed persist (the publish stays held)",
              !j.toBool && (← obj.get) == some (5, mapV 8))]
  return r

-- ═══════════════════════════════════════════════════════════════════════

set_option maxRecDepth 4096 in
/-- Every check: (name, ok). -/
def results : List (String × Bool) :=
  seamResults ++ fastResults ++ moveResults ++ discardResults ++ p1Results

end FlareOperator.UnitTestsContinuationWindow

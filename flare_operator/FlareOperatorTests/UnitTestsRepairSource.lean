/-
  UnitTestsRepairSource.lean — node map recovery, repair source, ledger observe, pod rows: a part of the checks of UnitTests.lean,
  split out by area so that no single module compiles to a huge C file.
  Called from UnitTests.run, in the order it reports them.
-/
import Lean.Data.Json
import FlareOperator.Migration.Provision
import FlareOperator.Migration.Types
import FlareOperator.Server.TopologyBroadcast
import FlareOperator.Server.PublicationGate
import FlareOperator.StateMachine.TopologyObservation
import FlareOperator.Metrics.Prometheus
import FlareOperator.StateMachine.ReplicaRepair
import FlareOperator.StateMachine.SyncEvidence
import FlareOperator.StateMachine.StatsObservation
import FlareOperator.StateMachine.FollowEvidence
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.NodeMapRecovery
import FlareOperator.K8s.Bridge
import FlareOperator.E2E.TraceMatch
import FlareOperator.E2E.WithheldRetry
import FlareOperator.E2E.Helpers
import FlareOperator.Flare.Protocol
import FlareOperator.E2E.PromotionTimeline
import FlareOperator.E2E.AuthorityTimeline
import FlareOperator.StateMachine.SourceEligibility
import FlareOperator.StateMachine.RebuildConcurrency
import FlareOperator.StateMachine.RedundantCopy
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.AuthoritativeHistory
import FlareOperator.StateMachine.CopyDiscardApproval
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperatorTests.UnitTestsCommon
import FlareOperatorTests.UnitTestsLedger
import FlareOperatorTests.UnitTestsLedgerAdopt
import FlareOperatorTests.UnitTestsActivation

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

def nmGood : String := "version=4294967304\nh:12121 role=0 state=0 partition=0 thread=16 balance=100\ni:12121 role=1 state=0 partition=0 thread=17 balance=50"

def kindOf (d : NodeMapRecovery.Decision) : String := d.kind

def checkNodeMapRecovery (ctx : Ctx) : IO Unit := do
  let proven := NodeMapRecovery.History.provenEmpty "all pods 0/0"
  let ran := NodeMapRecovery.History.seen "lease marker"
  let unk := NodeMapRecovery.History.unknown "pod unreadable"
  check ctx "SAF-09: a valid persisted map is loaded (version and nodes kept)"
    (match NodeMapRecovery.decide (.present nmGood) ran false with
     | .load st => st.nodeMapVersion == 4294967304 && st.nodeMap.length == 2
     | _ => false)
  check ctx "SAF-09: a failed read is retried, never treated as absent (reset and approval do not override)"
    (kindOf (NodeMapRecovery.decide (.failed "timeout") proven false) == "retry"
      && kindOf (NodeMapRecovery.decide (.failed "timeout") ran true true) == "retry")
  check ctx "SAF-09: missing map + a PROVEN new cluster = first build"
    (kindOf (NodeMapRecovery.decide .notFound proven false) == "fresh")
  check ctx "SAF-09: missing map + history = halt; reset accepts a fresh start; approval does NOT"
    (kindOf (NodeMapRecovery.decide .notFound ran false) == "halt"
      && kindOf (NodeMapRecovery.decide .notFound ran true) == "fresh"
      && kindOf (NodeMapRecovery.decide .notFound ran false true) == "halt")
  check ctx "SAF-09: missing map + an UNOBSERVED past + no approval = await (wait, never a first build, never an exit; reset does not change that)"
    (kindOf (NodeMapRecovery.decide .notFound unk false) == "await"
      && kindOf (NodeMapRecovery.decide .notFound unk true) == "await")
  check ctx "SAF-09: an unobserved past + first-build approval for this FlareCluster = first build"
    (kindOf (NodeMapRecovery.decide .notFound unk false true) == "fresh")
  check ctx "SAF-09: an EMPTY map is treated like a missing one"
    (kindOf (NodeMapRecovery.decide (.present "  \n") proven false) == "fresh"
      && kindOf (NodeMapRecovery.decide (.present "") ran false) == "halt"
      && kindOf (NodeMapRecovery.decide (.present "") unk false) == "await")
  -- the wait decision table: ONLY (map missing/empty, past unknown, no approval) waits
  let waits := fun (r : NodeMapRecovery.Read) (h : NodeMapRecovery.History) (reset appr : Bool) =>
    kindOf (NodeMapRecovery.decide r h reset appr) == "await"
  check ctx "first-build wait: waits for exactly (map absent or empty) + unknown history + no correct-UID approval"
    (waits .notFound unk false false && waits (.present "") unk false false && waits (.present " \n") unk false false)
  check ctx "first-build wait: the correct-UID approval ends the wait (first build); it gives no more than the existing unknown -> fresh"
    (kindOf (NodeMapRecovery.decide .notFound unk false true) == "fresh"
      && kindOf (NodeMapRecovery.decide (.present "") unk false true) == "fresh"
      && kindOf (NodeMapRecovery.decide .notFound ran false true) == "halt"
      && kindOf (NodeMapRecovery.decide (.failed "x") unk false true) == "retry")
  check ctx "first-build wait: a failed read, an invalid map and seen history never wait (fail closed as before)"
    (!waits (.failed "timeout") unk false false && !waits (.failed "timeout") unk true false
      && !waits (.present "version=x") unk false false && !waits (.present "version=x") ran false false
      && !waits .notFound ran false false && !waits .notFound ran true false
      && !waits (.present "") ran false false
      && kindOf (NodeMapRecovery.decide (.failed "timeout") unk false false) == "retry"
      && kindOf (NodeMapRecovery.decide (.present "version=x") unk false false) == "halt"
      && kindOf (NodeMapRecovery.decide .notFound ran false false) == "halt")
  check ctx "first-build wait: a proven-new cluster and a valid map never wait"
    (!waits .notFound proven false false && !waits (.present nmGood) unk false false
      && !waits (.present nmGood) proven false false)
  check ctx "first-build wait: the wait outcome does not depend on how often it was evaluated (no count or time limit in the decision)"
    ((List.range 1000).all fun _ => waits .notFound unk false false)
  for (bad, why) in [("h:12121 role=0 state=0 partition=0", "no version line"),
                     ("version=7\nversion=8\nh:12121 role=0 state=0 partition=0", "two version lines"),
                     ("version=x\nh:12121 role=0 state=0 partition=0", "unreadable version"),
                     ("version=7\nh:12121 role=9 state=0 partition=0", "a line that does not parse"),
                     ("version=7\nh:12121 role=0 state=0 partition=0\nh:12121 role=1 state=0 partition=0", "duplicate keys"),
                     ("version=0\nh:12121 role=0 state=0 partition=0", "nodes at version 0")] do
    check ctx s!"SAF-09: an invalid map ({why}) halts, never loads partially"
      (kindOf (NodeMapRecovery.decide (.present bad) ran false) == "halt"
        && kindOf (NodeMapRecovery.decide (.present bad) proven false true) == "halt")
  check ctx "SAF-09: reset accepts discarding an invalid map"
    (kindOf (NodeMapRecovery.decide (.present "version=x") ran true) == "fresh")
  check ctx "SAF-09: only NotFound counts as absent"
    (NodeMapRecovery.classifyRead (.error "Error from server (NotFound): configmaps \"x\" not found") == .notFound
      && NodeMapRecovery.classifyRead (.error "Unable to connect to the server: dial tcp: i/o timeout") == .failed "Unable to connect to the server: dial tcp: i/o timeout"
      && NodeMapRecovery.classifyRead (.error "configmaps \"x\" not found") == .failed "configmaps \"x\" not found"
      && NodeMapRecovery.classifyRead (.ok "x") == .present "x")
  -- history: only positive proof is "new"; any gap is unknown
  -- the FirstBuildApproval status condition (set while waiting, removed after)
  let uid := "9f1c2d3e-0000-4000-8000-123456789abc"
  let patch := (NodeMapRecovery.approvalConditionPatch "flare-x" uid "2026-01-01T00:00:00Z").compress
  check ctx "SAF-09: the FirstBuildApproval condition is Required and its message names the annotation and the UID"
    ((patch.splitOn "\"type\":\"FirstBuildApproval\"").length > 1 && (patch.splitOn "\"status\":\"Required\"").length > 1
      && (patch.splitOn "flare.gree.net/first-build-approved=").length > 1 && (patch.splitOn uid).length > 1
      && ((NodeMapRecovery.approvalMessage "flare-x" uid).splitOn uid).length > 1)
  check ctx "SAF-09: clearing the condition is a merge patch that nulls the conditions (nothing else is written)"
    (NodeMapRecovery.approvalConditionClearPatch.compress == "{\"status\":{\"conditions\":null}}")
  -- the waiting operator's answer: one fixed SERVER_ERROR line, no node, no META, no OK
  let pend := FlareOperator.Flare.serializeResponse FlareOperator.Flare.firstBuildPendingResponse
  check ctx "first-build wait: the pending answer is exactly one SERVER_ERROR line with the token flared waits on"
    (pend == "SERVER_ERROR first_build_approval_pending\r\n")
  check ctx "first-build wait: the pending answer is not an index (no NODE/META/END/OK line) and not the registration refusal"
    ((pend.splitOn "NODE").length == 1 && (pend.splitOn "META").length == 1 && (pend.splitOn "END").length == 1
      && pend != FlareOperator.Flare.serializeOK
      && pend != FlareOperator.Flare.serializeServerError "registration closed: the first-build history record is not written yet")
  let p (n : String) (r : Bool) (v i : Option Nat) : NodeMapRecovery.PodEvidence := { name := n, ready := r, nodeMapVersion := v, currItems := i }
  let isSeen := fun (h : NodeMapRecovery.History) => match h with | .seen _ => true | _ => false
  let isUnk := fun (h : NodeMapRecovery.History) => match h with | .unknown _ => true | _ => false
  let isNew := fun (h : NodeMapRecovery.History) => match h with | .provenEmpty _ => true | _ => false
  let two := [p "a" true (some 0) (some 0), p "b" true (some 0) (some 0)]
  check ctx "SAF-09 history: a Lease marker is enough (even with nothing else observed)"
    (isSeen (NodeMapRecovery.history (.ok (some "17")) false [] 0))
  check ctx "SAF-09 history: a pod with a node map version or data shows history, even if the Lease is unreadable"
    (isSeen (NodeMapRecovery.history (.error "timeout") true [p "a" false (some 9) none] 2)
      && isSeen (NodeMapRecovery.history (.ok none) true [p "a" false none (some 5)] 2))
  check ctx "SAF-09 history: proven new only with the Lease read, every expected pod read, all 0/0"
    (isNew (NodeMapRecovery.history (.ok none) true two 2))
  check ctx "SAF-09 history: an unreadable Lease is unknown, not 'no marker'"
    (isUnk (NodeMapRecovery.history (.error "forbidden") true two 2))
  check ctx "SAF-09 history: a missing stats field is unknown, not 0"
    (isUnk (NodeMapRecovery.history (.ok none) true [p "a" true (some 0) none, p "b" true (some 0) (some 0)] 2))
  check ctx "SAF-09 history: a NotReady unreadable pod is unknown (all flared restarting is not a new cluster)"
    (isUnk (NodeMapRecovery.history (.ok none) true [p "a" false none none, p "b" false none none] 2))
  check ctx "SAF-09 history: no FlareCluster and no flared pods is NOT proven new (PVCs may hold data); a missing CR with pods is unknown too"
    (isUnk (NodeMapRecovery.history (.ok none) true [] 0 true)
      && isUnk (NodeMapRecovery.history (.ok none) true [p "a" false none none] 0 true)
      && isUnk (NodeMapRecovery.history (.error "x") true [] 0 true))
  check ctx "SAF-09 history: fewer pods than the spec expects is unknown; no spec is unknown; no pod list is unknown"
    (isUnk (NodeMapRecovery.history (.ok none) true [p "a" true (some 0) (some 0)] 2)
      && isUnk (NodeMapRecovery.history (.ok none) true two 0)
      && isUnk (NodeMapRecovery.history (.ok none) false [] 2))

def checkRepairSource (ctx : Ctx) : IO Unit := do
  let ok := fun (v : Option String) => v.isNone
  let v := fun (lm le reason : String) =>
    StatsObservation.repairSourceVerdict (.known 0) (some lm) (some "L") (some le) (some "E1") (some reason)
  check ctx "SAF-08 repair source: a master holding data is a valid rebuild source"
    (ok (StatsObservation.repairSourceVerdict (.known 5)))
  check ctx "SAF-08 repair source: an unreadable item count defers"
    (!ok (StatsObservation.repairSourceVerdict .unknown (some "L") (some "L") (some "E1") (some "E1")))
  check ctx "SAF-08 repair source: empty, same lineage AND same source epoch (deleted to empty in the same history) is a valid source"
    (ok (v "L" "E1" "new"))
  check ctx "SAF-08 repair source: empty, same lineage, epoch advanced by a BULK rewrite (flush_all/truncate) is a valid source"
    (ok (v "L" "E2" "bulk"))
  check ctx "SAF-08 repair source: empty, same master_id but epoch advanced by a PROMOTION (an empty copy promoted) defers"
    (!ok (v "L" "E2" "promotion"))
  check ctx "SAF-08 repair source: empty, same master_id, epoch changed for an unknown reason (or a fresh/inherited one) defers"
    (!ok (v "L" "E2" "") && !ok (v "L" "E2" "new") && !ok (v "L" "E2" "inherited")
      && !ok (StatsObservation.repairSourceVerdict (.known 0) (some "L") (some "L") (some "E2") (some "E1")))
  check ctx "SAF-08 repair source: empty under a DIFFERENT lineage defers, even after a bulk rewrite"
    (!ok (v "L2" "E2" "bulk"))
  check ctx "SAF-08 repair source: empty with an incomparable history (lineage or epoch unreadable) defers"
    (!ok (StatsObservation.repairSourceVerdict (.known 0) none (some "L"))
      && !ok (StatsObservation.repairSourceVerdict (.known 0) (some "L") (some "L"))
      && !ok (StatsObservation.repairSourceVerdict (.known 0)))
  -- Rebuild evidence (flared rocksdb_rebuilt_from_*): the replica was last
  -- rebuilt by a clean full dump from (lineage, epoch).
  let ev := fun (lm le reason : String) (fromId fromEp : Option String) =>
    StatsObservation.repairSourceVerdict (.known 0) (some lm) (some "L") (some le) (some "E1") (some reason) fromId fromEp
  check ctx "SAF-08 repair source: empty, promoted epoch, but the replica was REBUILT BY FULL DUMP from exactly this lineage and epoch: valid (deleted to empty since)"
    (ok (ev "L" "E5" "promotion" (some "L") (some "E5")))
  check ctx "SAF-08 repair source: the same master_id but a DIFFERENT history (the evidence names an earlier epoch: an empty copy promoted since) defers"
    (!ok (ev "L" "E6" "promotion" (some "L") (some "E5")))
  check ctx "SAF-08 repair source: evidence under another lineage, missing, or partial defers"
    (!ok (ev "L" "E5" "promotion" (some "L2") (some "E5"))
      && !ok (ev "L" "E5" "promotion" none none)
      && !ok (ev "L" "E5" "promotion" none (some "E5"))
      && !ok (ev "L" "E5" "promotion" (some "L") none))
  check ctx "SAF-08 repair source: evidence never overrides a different lineage of the master itself"
    (!ok (ev "L2" "E5" "promotion" (some "L2") (some "E5")))

/-- A held request whose counter grows: 14 read mid-burst, the other 16 after
    (repair-recreate-stress round 4). -/
def checkHeldGrowth (ctx : Ctx) : IO Unit := do
  let held : Ledger := (resolve (request l1 masterKey slaveKey 14 (sightOut (some 100) (some 1))) state).1
  check ctx "held growth: a requested, not-owned entry's master is read every pass"
    (watchedMasters held == [masterKey])
  check ctx "held growth: a follower-owned entry's master is not read for it"
    (watchedMasters { held with entries := held.entries.map fun e => { e with owned := true } } == [])
  let (lo, _, _) := observe { held with counters := [(counterKey masterKey slaveKey (some 7), 14)], initialized := true } masterKey [(slaveKey, 14)] (some 7)
  let (lg, dg, _) := observe lo masterKey [(slaveKey, 30)] (some 7)
  check ctx "held growth: the counter growing 14 → 30 yields the 16 still unseen" (dg == [(slaveKey, 16)])
  let merged := request lg masterKey slaveKey 16 (sightOut (some 100) (some 1))
  check ctx "held growth: the 16 merge into the open request (30 in one entry)"
    (firstDrops merged == some 30 && merged.entries.length == 1 && firstPhase merged == some .requested)
  check ctx "held growth: the grown request is stale for this pass (no close on the older reading)"
    (staleDests merged [slaveKey] == [slaveKey] && staleDests merged [] == [])
  -- an adopted entry whose counter moved at the close pass is reopened, not closed
  let adopted := advanced adoptA2 (prepObs 100 2 "running" 1)
  let reopened := request adopted masterKey slaveKey 16 (sightOut (some 100) (some 2))
  check ctx "close after re-read: an adopted entry that gained drops returns to requested with all drops"
    (firstPhase reopened == some .requested && firstDrops reopened == some 19
      && staleDests reopened [slaveKey] == [slaveKey])
  check ctx "close after re-read: the stale pass does not close it; the success reading it skipped does not apply"
    ((advance reopened []).2.isEmpty && firstPhase (advance reopened []).1 == some .requested)
  check ctx "counter observation line carries time, master, dest, counter, delta"
    (counterObsLine "T" "m" "d" 30 16 == "[flare-operator] REPLICA REPAIR counter observed at T: master=m dest=d counter=30 delta=16"
      && movedCounters [("d", 30), ("e", 5)] [("d", 16)] == [("d", 30, 16)])

def checkLedgerObserve (ctx : Ctx) : IO Unit := do
  let l0 : ReplicaRepair.Ledger := {}
  -- first observation of a FRESH ledger: non-zero = possibly unrepaired request
  let (l1, d1, f1) := ReplicaRepair.observe l0 "m" [("r1", 4), ("r2", 0)] (some 7)
  check ctx "ledger: a non-zero count at the FIRST observation is a request (possibly unrepaired), not a baseline (CI 37376724850)"
    (d1 == [("r1", 4)] && f1 == ["r1"] && l1.initialized)
  let (l2, d2, f2) := ReplicaRepair.observe l1 "m" [("r1", 4), ("r2", 0)] (some 7)
  check ctx "ledger: the same cumulative value is never requested twice"
    (d2.isEmpty && f2.isEmpty)
  let (l3, d3, _) := ReplicaRepair.observe l2 "m" [("r1", 6)] (some 7)
  check ctx "ledger: an increase in the same process attributes only the difference"
    (d3 == [("r1", 2)])
  let (l4, d4, f4) := ReplicaRepair.observe l3 "m" [("r1", 9)] (some 8)
  check ctx "ledger: a RESTARTED master (new boot id) whose count climbed past the old value is attributed its WHOLE count, and its old-process counters are dropped"
    (d4 == [("r1", 9)] && f4.isEmpty && !(l4.counters.any (fun (k, _) => (k.splitOn "|").getLast? == some "7")))
  let (_, d5, _) := ReplicaRepair.observe l4 "m" [("r1", 2)] (some 8)
  check ctx "ledger: a counter that went DOWN in the same process key is a reset: its count is new drops"
    (d5 == [("r1", 2)])
  let (lb, db, fb) := ReplicaRepair.observe l0 "m" [("r1", 3)] none
  let (_, db2, _) := ReplicaRepair.observe lb "m" [("r1", 3)] none
  check ctx "ledger: without a boot id the counter comparison still works (first sighting requested once)"
    (db == [("r1", 3)] && fb == ["r1"] && db2.isEmpty)
  let (_, dz, fz) := ReplicaRepair.observe l0 "m" [("r1", 0)] (some 1)
  check ctx "ledger: a zero first sighting requests nothing"
    (dz.isEmpty && fz.isEmpty)
  -- the boot id readable on one pass and not on the next (review of 7b414caf)
  let (s1, sd1, _) := ReplicaRepair.observe l0 "m" [("r1", 3)] (some 7)
  let (s2, sd2, _) := ReplicaRepair.observe s1 "m" [("r1", 3)] none
  let (s3, sd3, _) := ReplicaRepair.observe s2 "m" [("r1", 3)] (some 7)
  check ctx "ledger: boot id some -> none -> some with the same value requests once (the pass without it is not accounted)"
    (sd1 == [("r1", 3)] && sd2.isEmpty && s2 == s1 && sd3.isEmpty && s3.counters == s1.counters)
  let (_, sd4, _) := ReplicaRepair.observe s2 "m" [("r1", 5)] (some 7)
  check ctx "ledger: after an unreadable boot id the same process continues from its baseline (only the difference)"
    (sd4 == [("r1", 2)])

/-- Json round trip of a ledger (an operator restart reads `status.replicaRepairs` back). -/
@[noinline] def ledgerRoundTrip (l : ReplicaRepair.Ledger) : ReplicaRepair.Ledger :=
  (ReplicaRepair.Ledger.fromJson? l.toJson).getD l

/-- Boot-id transitions with a restart in between. -/
def checkLedgerObserveBoot (ctx : Ctx) : IO Unit := do
  let l0 : ReplicaRepair.Ledger := {}
  let rt := ledgerRoundTrip
  -- (a) boot-less 10, the master restarts while the boot id is unreadable, then reads 15
  let (a1, ad1, _) := ReplicaRepair.observe l0 "m" [("r1", 10)] none
  let (a2, ad2, _) := ReplicaRepair.observe a1 "m" [("r1", 15)] (some 7)
  let (_, ad3, _) := ReplicaRepair.observe (rt a2) "m" [("r1", 15)] (some 7)
  check ctx "ledger: boot-less 10, then a boot id reads with 15: the WHOLE 15 is requested (not 15 - 10); after an operator restart (Json round trip) the same boot and 15 request nothing"
    (ad1 == [("r1", 10)] && ad2 == [("r1", 15)] && ad3.isEmpty
      && a2.counters == [(counterKey "m" "r1" (some 7), 15)])
  -- (b) boot-less 10, then a boot id reads with the same 10: accepted as a possible duplicate
  let (_, bd1, _) := ReplicaRepair.observe a1 "m" [("r1", 10)] (some 7)
  check ctx "ledger: boot-less 10, then a boot id reads with the same 10: requested once more in full (a possible duplicate repair is accepted over a missed one)"
    (bd1 == [("r1", 10)])
  -- (c) some b 10 -> none 10 -> some b 10
  let (c1, cd1, _) := ReplicaRepair.observe l0 "m" [("r1", 10)] (some 7)
  let (c2, cd2, _) := ReplicaRepair.observe (rt c1) "m" [("r1", 10)] none
  let (c3, cd3, _) := ReplicaRepair.observe (rt c2) "m" [("r1", 10)] (some 7)
  check ctx "ledger: boot id some -> none -> some with the same 10 requests once (the pass without the boot id is not accounted)"
    (cd1 == [("r1", 10)] && cd2.isEmpty && c2 == c1 && cd3.isEmpty && c3 == c1)

/-- An approved empty rebuild (the `.fresh` decision) starts a new lineage: the entries of the old one are voided. -/
def checkLedgerNewLineage (ctx : Ctx) : IO Unit := do
  let old : ReplicaRepair.Ledger :=
    { initialized := true, counters := [(ReplicaRepair.counterKey "m-old" "r2" (some 7), 16)]
      entries := [{ dest := "r2", masterKey := "m-old", nodeKey := some "n2", phase := .demoted 4294967324, drops := 16 },
                  { dest := "r3", masterKey := "m-old", nodeKey := some "n3", phase := .reseated, drops := 16 }] }
  -- no approval: the status ledger is read back as it was (every restart that is not a fresh start)
  check ctx "new lineage: with no approval the ledger restored from the status keeps its old-lineage entries (still held)"
    ((ledgerRoundTrip old).entries.length == 2 && (ledgerRoundTrip old) == old)
  -- approval: voided with a logged reason
  let (v, note) := ReplicaRepair.voidForNewLineage old "first build APPROVED by annotation"
  check ctx "new lineage: the approval voids every old-lineage entry and counter, and says why"
    (v.entries.isEmpty && v.counters.isEmpty && !v.initialized
      && (note.map fun n => containsSub n "VOIDED" && containsSub n "first build APPROVED" && containsSub n "n2 demoted@4294967324") == some true)
  check ctx "new lineage: a ledger with nothing recorded has nothing to void (no note)"
    ((ReplicaRepair.voidForNewLineage {} "x").2.isNone)
  -- restart from the status after the approval keeps the voided state
  check ctx "new lineage: the voided ledger read back from the status after a restart is still void"
    (ledgerRoundTrip v == v && (ledgerRoundTrip v).entries.isEmpty)
  -- the replica can be rebuilt from the NEW master: the new master's drops make a fresh request, planned and resolvable
  let (l1, d1, _) := ReplicaRepair.observe v "m-new" [("r2", 3)] (some 1)
  let l2 := ReplicaRepair.request l1 "m-new" "r2" 3
  check ctx "new lineage: after the void the replica is repaired against the new master (a new request; the old master's entry is gone)"
    (d1 == [("r2", 3)] && l2.entries.length == 1 && l2.entries.all (·.masterKey == "m-new"))

/-- Names containing the key separators `|` and `%`. -/
def checkLedgerObserveNames (ctx : Ctx) : IO Unit := do
  let l0 : ReplicaRepair.Ledger := {}
  let rt := ledgerRoundTrip
  -- (d) destinations `a|b`, `a`, `b` are accounted apart
  let dests := [("a|b", 3), ("a", 4), ("b", 5)]
  let (e1, ed1, _) := ReplicaRepair.observe l0 "m" dests (some 7)
  let (_, ed2, _) := ReplicaRepair.observe (rt e1) "m" dests (some 7)
  check ctx "ledger: destinations `a|b`, `a` and `b` are each accounted (separate counters), and the second pass requests nothing"
    (ed1 == dests && ed2.isEmpty && e1.counters.length == 3)
  let (_, ed3, _) := ReplicaRepair.observe e1 "m" [("a|b", 9), ("a", 4), ("b", 5)] (some 7)
  check ctx "ledger: a rise on `a|b` is attributed to `a|b` alone"
    (ed3 == [("a|b", 6)])
  -- (e) a master key with `|` (and `%`), same as (d)
  let (f1, fd1, _) := ReplicaRepair.observe l0 "m|x%y" dests (some 7)
  let (_, fd2, _) := ReplicaRepair.observe (rt f1) "m|x%y" dests (some 7)
  let (g1, _, _) := ReplicaRepair.observe f1 "m" [("x%y|a", 1)] (some 7)
  let (_, gd2, _) := ReplicaRepair.observe g1 "m|x%y" dests (some 7)
  check ctx "ledger: a master key containing '|' or '%' accounts its destinations apart; another master's counters are neither taken for it nor forgotten by it"
    (fd1 == dests && fd2.isEmpty && gd2.isEmpty && g1.counters.length == 4)
  check ctx "ledger: a name with neither '%' nor '|' keeps its old counter key (host:port)"
    (counterKey "h:1" "r:2" none == "h:1|r:2" && counterKey "h:1" "r:2" (some 7) == "h:1|r:2|7"
      && counterKey "m|x" "a%b" none == "m%7Cx|a%25b")

def checkMasterMoved (ctx : Ctx) : IO Unit := do
  let m := fun (k : String) (e : Nat) (u : String) => ((k, e, u) : FollowEvidence.MasterIdentity)
  check ctx "master moved: first pass (nothing before) is not a move"
    (FollowEvidence.mastersMoved [] [(0, m "n0" 5 "u1")] == [])
  check ctx "master moved: same key, epoch and UID is not a move"
    (FollowEvidence.mastersMoved [(0, m "n0" 5 "u1")] [(0, m "n0" 5 "u1")] == [])
  check ctx "master moved: another key is a move"
    (FollowEvidence.mastersMoved [(0, m "n0" 5 "u1")] [(0, m "n1" 6 "u2")] == [0])
  check ctx "master moved: SAME key with a new registration epoch is a move (L11)"
    (FollowEvidence.mastersMoved [(0, m "n0" 5 "u1")] [(0, m "n0" 9 "u1")] == [0])
  check ctx "master moved: SAME key with a new pod UID is a move (L11)"
    (FollowEvidence.mastersMoved [(0, m "n0" 5 "u1")] [(0, m "n0" 5 "u2")] == [0])
  check ctx "master moved: a partition that gained a master after others were seen is a move; only that partition"
    (FollowEvidence.mastersMoved [(0, m "n0" 5 "u1")] [(0, m "n0" 5 "u1"), (1, m "n2" 5 "u3")] == [1])
  -- review of 5c904b2: a masterless pass must not erase the last identity
  let t0 : FollowEvidence.MasterTrack := {}
  let (mv1, t1) := t0.step [(0, m "n0" 5 "u1")]
  let (mv2, t2) := t1.step []
  let (mv3, _) := t2.step [(0, m "n0" 9 "u2")]
  check ctx "master track: the first observed pass is not a move"
    (mv1 == [] && t1.seeded)
  check ctx "master track: a pass with no master keeps the partition's last identity"
    (mv2 == [] && t2.last == [(0, m "n0" 5 "u1")])
  check ctx "master track: masterless -> the SAME key back with a new epoch and UID is a move (forced follow probe)"
    (mv3 == [0])
  let (mv4, _) := t2.step [(0, m "n0" 5 "u1")]
  check ctx "master track: masterless -> the same identity back is not a move"
    (mv4 == [])
  let (mv5, t5) := t0.step []
  let (mv6, _) := t5.step [(0, m "n0" 5 "u1")]
  check ctx "master track: a first pass with no master at all is observed; a master appearing after it is a move"
    (mv5 == [] && t5.seeded && mv6 == [0])
  let (mv7, t7) := t1.step [(1, m "n2" 5 "u3")]
  check ctx "master track: one partition masterless keeps its identity while another moves"
    (mv7 == [1] && t7.last.lookup 0 == some (m "n0" 5 "u1"))

def checkFollowConfirm (ctx : Ctx) : IO Unit := do
  let off : FollowEvidence.Reading := { complete := true, enabled := some false }
  let on : FollowEvidence.Reading := { complete := true, enabled := some true }
  let torn : FollowEvidence.Reading := { complete := false, enabled := some true }
  let p0 := FollowEvidence.startConfirm [] ["a", "b"] true 3 10
  check ctx "follow confirm: a changed node is re-read every pass although remembered out of the mode"
    (FollowEvidence.shouldProbeWith p0 [("a", false)] "a" 11 30
      && !FollowEvidence.shouldProbe [("a", false)] "a" 11 30
      && !FollowEvidence.shouldProbeWith p0 [("c", false)] "c" 11 30)
  let (p1, e1) := FollowEvidence.stepConfirm p0 [("a", some off), ("b", some on)] 11
  check ctx "follow confirm: the OLD mode keeps it pending (no long wait); the wanted mode confirms"
    (p1.map (·.key) == ["a"] && (p1.head?.map (·.oldSeen)) == some 1
      && e1.length == 1 && (match e1 with | [.confirmed c 11] => c.key == "b" | _ => false))
  let (p2, e2) := FollowEvidence.stepConfirm p1 [("a", some torn)] 12
  check ctx "follow confirm: an unreadable (incomplete) reading is Unknown — neither confirms nor refutes"
    (p2.map (·.key) == ["a"] && (p2.head?.map (·.unknownSeen)) == some 1 && e2.isEmpty)
  let (p3, e3) := FollowEvidence.stepConfirm p2 [] 13
  check ctx "follow confirm: bounded — the budget expires (no unlimited fast poll) and the interval applies again"
    (p3.isEmpty && (match e3 with | [.expired c] => c.key == "a" | _ => false)
      && !FollowEvidence.shouldProbeWith p3 [("a", false)] "a" 14 30)
  check ctx "follow confirm: a new change restarts a pending node with the new wanted mode"
    ((FollowEvidence.startConfirm p1 ["a"] false 5 20).map (fun c => (c.key, c.want, c.left)) == [("a", false, 5)])

def checkPodRows (ctx : Ctx) : IO Unit := do
  let out := "n-0|10.0.0.1|True|n-0|svc|node-a|uid-A|2|\nn-1||False|n-1|svc||uid-B||\nn-2|10.0.0.3|True|n-2|svc|node-a|uid-C|0|2026-10-05T00:00:00Z\nbroken|row\n"
  let pods := FlareOperator.K8s.Bridge.parsePodRows "ns" out
  let find := fun (n : String) => pods.find? (·.name == n)
  check ctx "SAF-08 pod list: Ready, UID and restart count come from the SAME row"
    ((find "n-0").map (fun p => (p.ready, p.uid, p.restarts, p.terminating)) == some (true, "uid-A", some 2, false))
  check ctx "SAF-08 pod list: a Pending pod (no IP, no restart count) keeps its columns aligned; the count stays unobserved"
    ((find "n-1").map (fun p => (p.ready, p.ip, p.uid, p.restarts, p.nodeName)) == some (false, "", "uid-B", none, ""))
  check ctx "SAF-08 pod list: a deletionTimestamp marks the pod Terminating; a malformed row is dropped"
    ((find "n-2").map (·.terminating) == some true && pods.length == 3)
  let out2 := "n-0|10.0.0.1|True|n-0|svc|node-a|uid-A|2||sts-abc\nn-1|10.0.0.2|True|n-1|svc|node-b|uid-B|0||\n"
  let pods2 := FlareOperator.K8s.Bridge.parsePodRows "ns" out2
  check ctx "A0 pod list: the controller-revision-hash column is read (empty when unlabelled)"
    ((pods2.map (·.revision)) == ["sts-abc", ""])

end FlareOperator.UnitTests

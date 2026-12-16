/-
  UnitTestsActivation.lean — reactivation, failover lag hold, ex-master return, attributed rejoin: a part of the checks of UnitTests.lean,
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

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

def activationCrd : FlareClusterView :=
  { metadata := { name := some "unit", «namespace» := some "default" }
    spec := { partitions := 1, replicas := 2 } }

def activationState (st : FlareState) : FlareClusterState :=
  { nodeMap := [("a:12121", node .Master .Active 0 "a"), ("b:12121", node .Slave st 0 "b")],
    nodeMapVersion := 7 }

def isOk : Flare.FlareResponse → Bool
  | .OK => true
  | _ => false

def checkReactivation (ctx : Ctx) : IO Unit := do
  -- CI run 37007523101: the operator's PREPARE-REPAIR activated a replica
  -- while flared was still finishing its reconstruction; flared's own report
  -- was then rejected as 0→0, and it retried the whole reconstruction.
  let s := activationState .Active
  let (s', r) := Reconciler.reconcileStep s activationCrd (.NodeState "b" 12121 .Active)
  check ctx "re-activation of an Active node is acknowledged and changes nothing"
    (isOk r && s'.nodeMap == s.nodeMap && s'.nodeMapVersion == s.nodeMapVersion)
  let (_, rReady) := Reconciler.reconcileStep s activationCrd (.NodeState "a" 12121 .Ready)
  check ctx "an Active master reporting Ready again is acknowledged" (isOk rReady)
  let (sd, rDown) := Reconciler.reconcileStep (activationState .Down) activationCrd (.NodeState "b" 12121 .Active)
  check ctx "a Down node still cannot report itself Active"
    (!isOk rDown && sd.nodeMap == (activationState .Down).nodeMap)
  let (sp, rPrep) := Reconciler.reconcileStep (activationState .Prepare) activationCrd (.NodeState "b" 12121 .Active)
  check ctx "Prepare → Active under an Active master is still applied"
    (isOk rPrep && (sp.lookupNode "b:12121").map (·.state) == some .Active)

def holdNode (r : FlareRole) (st : FlareState) (p : Int) (nm : String) (lmo : Int := -1) : FlareNode :=
  { serverName := nm, serverPort := 12121, role := r, state := st, partition := p, lastMasterOf := lmo }

def containsSub (h n : String) : Bool := (h.splitOn n).length > 1

/-- After failover: the dead master is Proxy/Down (lastMasterOf 0), its only
    follower is Active but unfit (too far behind). -/
def holdState : FlareClusterState :=
  ({ nodeMap := [("m", holdNode .Proxy .Down (-1) "m" 0), ("f", holdNode .Slave .Active 0 "f")],
     nodeMapVersion := 5 } : FlareClusterState).rebuildPartitionMap

def masterOf (s : FlareClusterState) : Option String :=
  (s.nodeMap.find? (fun kv => kv.2.role == FlareRole.Master)).map (·.1)

def checkFailoverLagHold (ctx : Ctx) : IO Unit := do
  -- CI-free reproduction (2026-10-03): without the hold, the refill's
  -- last-resort tier crowned the unfit follower in the pass that failed its
  -- master over, so failoverMaxLag protected nothing.
  check ctx "lag hold off: the refill crowns the unfit follower as before"
    (masterOf (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] ["f"]) == some "f")
  check ctx "lag hold on, ex-master away: the unfit follower is NOT crowned; the partition stays masterless"
    (masterOf (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] ["f"] true) == none)
  check ctx "refill (CI 37777862552 pvc-survival): a key whose evidence is not promotable is never chosen in ANY tier; the refill takes the next candidate instead of starving the partition"
    (masterOf (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] [] false [] ["f"]) == none
      && masterOf (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] [] false [] []) == some "f")
  -- history-masterless (c), 38040348416: two copies marked lastMasterOf, the
  -- record's holder (a person's choice) is "b", map order puts "a" first
  let twoLast : FlareClusterState :=
    ({ holdState with nodeMap := [("a", holdNode .Slave .Prepare 0 "a" 0), ("b", holdNode .Slave .Prepare 0 "b" 0)] }).rebuildPartitionMap
  check ctx "refill: within a tier the RECORDED history holder is preferred over map order; without a holder the order is as before; a holder the tier refuses (blocked) is not chosen for being the holder"
    (masterOf (K8sReconciler.promoteMasterlessPartition twoLast 0 ["a", "b"] [] ["a", "b"] [] false [] [] (some "b")) == some "b"
      && masterOf (K8sReconciler.promoteMasterlessPartition twoLast 0 ["a", "b"] [] ["a", "b"] [] false [] []) == some "a"
      && masterOf (K8sReconciler.promoteMasterlessPartition twoLast 0 ["a", "b"] [] ["a", "b"] [] false [] ["b"] (some "b")) == some "a"
      && masterOf (K8sReconciler.promoteMasterlessPartitions twoLast activationCrd ["a", "b"] [] ["a", "b"] [] false [] [] [] [(0, "b")]) == some "b")
  check ctx "the held partition is reported with its follower"
    (K8sReconciler.heldForExMaster (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] ["f"] true)
      activationCrd ["f"] ["f"] ["f"] == [(0, ["f"])])
  let back : FlareClusterState :=
    ({ holdState with nodeMap := [("m", holdNode .Slave .Prepare 0 "m" 0), ("f", holdNode .Slave .Active 0 "f")] }).rebuildPartitionMap
  check ctx "ex-master back WITH data: it is crowned, not the unfit follower"
    (masterOf (K8sReconciler.promoteMasterlessPartition back 0 ["m", "f"] [] ["m", "f"] ["f"] true) == some "m")
  check ctx "ex-master back and READ empty (known-empty): nothing to wait for, the unfit follower is crowned"
    (masterOf (K8sReconciler.promoteMasterlessPartition back 0 ["m", "f"] [] ["f"] ["f"] true ["m"]) == some "f")
  check ctx "ex-master back but UNREADABLE (neither data-bearing nor known-empty): the hold continues, the unfit follower is NOT crowned (CI 37296281060)"
    (masterOf (K8sReconciler.promoteMasterlessPartition back 0 ["m", "f"] [] ["f"] ["f"] true) == none
      && masterOf (K8sReconciler.promoteMasterlessPartitions back activationCrd ["m", "f"] [] ["f"] ["f"] true [] []) == none
      && !K8sReconciler.exMasterBackEmpty back 0 ["m", "f"] [])
  check ctx "a known-empty reading of a pod that is not live does not end the hold"
    (masterOf (K8sReconciler.promoteMasterlessPartition back 0 ["f"] [] ["f"] ["f"] true ["m"]) == none)
  check ctx "wait budget over (partition in the expired list): the unfit follower is crowned"
    (masterOf (K8sReconciler.promoteMasterlessPartitions holdState activationCrd ["f"] [] ["f"] ["f"] true [0]) == some "f"
      && masterOf (K8sReconciler.promoteMasterlessPartitions holdState activationCrd ["f"] [] ["f"] ["f"] true []) == none)
  let crdHold : K8sReconciler.FlareReconcileState :=
    { followUnfitKeys := ["m", "f"], followHoldEnabled := true, livePodKeys := ["m", "f"], dataBearingKeys := ["m", "f"] }
  check ctx "an ex-master re-seated on its partition is not reported NOT LOSS-FREE, even when probed unfit"
    (K8sReconciler.refillHoldEffects back
      (K8sReconciler.promoteMasterlessPartition back 0 ["m", "f"] [] ["m", "f"] ["f"] true) activationCrd crdHold
      |>.isEmpty)
  let logText := fun (effs : List K8sReconciler.FlareEffect) => String.intercalate "\n" (effs.filterMap fun
    | .Log m => some m
    | _ => none)
  let expiredEffs := K8sReconciler.refillHoldEffects holdState
      (K8sReconciler.promoteMasterlessPartitions holdState activationCrd ["f"] [] ["f"] ["f"] true [0]) activationCrd
      { crdHold with livePodKeys := ["f"], dataBearingKeys := ["f"], followHoldExpiredParts := [0] }
  check ctx "an unfit follower crowned after the wait is reported NOT LOSS-FREE with the EXPIRY reason (accepted-loss policy)"
    (expiredEffs.length == 1 && containsSub (logText expiredEffs) "EXPIRED" && !containsSub (logText expiredEffs) "READ empty")
  let emptyEffs := K8sReconciler.refillHoldEffects back
      (K8sReconciler.promoteMasterlessPartition back 0 ["m", "f"] [] ["f"] ["f"] true ["m"]) activationCrd
      { crdHold with livePodKeys := ["m", "f"], dataBearingKeys := ["f"], knownEmptyKeys := ["m"] }
  check ctx "an unfit follower crowned because the ex-master was READ empty is reported with THAT reason"
    (emptyEffs.length == 1 && containsSub (logText emptyEffs) "READ empty" && !containsSub (logText emptyEffs) "EXPIRED")
  check ctx "a FIT follower is crowned at once with the hold on"
    (masterOf (K8sReconciler.promoteMasterlessPartition holdState 0 ["f"] [] ["f"] [] true) == some "f")

/-- CI 37030725289 sequence: after failover the ex-master entry is
    Proxy/Down, partition -1, lastMasterOf 0; the unfit follower is Active. -/
def holdKeyed : FlareClusterState :=
  ({ nodeMap := [("m:12121", holdNode .Proxy .Down (-1) "m" 0), ("f:12121", holdNode .Slave .Active 0 "f")],
     nodeMapVersion := 5 } : FlareClusterState).rebuildPartitionMap

def checkExMasterReturn (ctx : Ctx) : IO Unit := do
  let (s1, _) := Reconciler.reconcileStep holdKeyed activationCrd (.NodeAdd "m" 12121)
  let m1 := s1.lookupNode "m:12121"
  check ctx "a failed-over ex-master re-registers as a syncing slave of its old partition, keeping lastMasterOf"
    (m1.map (fun n => (n.role == .Slave, n.state == .Prepare, n.partition, n.lastMasterOf)) == some (true, true, 0, 0))
  let s2 := K8sReconciler.assignProxiesPure s1 activationCrd ["m:12121", "f:12121"] [] [] ["f:12121"]
  check ctx "the zombie guard does not promote an excluded (unfit) Active slave"
    (masterOf s2 == none)
  let s3 := K8sReconciler.promoteMasterlessPartition s2 0 ["m:12121", "f:12121"] [] ["m:12121", "f:12121"] ["f:12121", "m:12121"] true
  check ctx "the refill re-seats the returning data-bearing ex-master, not the unfit follower"
    (masterOf s3 == some "m:12121")
  let px : FlareClusterState :=
    ({ nodeMap := [("p:12121", holdNode .Proxy .Active (-1) "p"), ("f:12121", holdNode .Slave .Active 0 "f")],
       nodeMapVersion := 5 } : FlareClusterState).rebuildPartitionMap
  let (pa, _) := Reconciler.autoAssign px activationCrd "p:12121" (holdNode .Proxy .Active (-1) "p") ["p:12121", "f:12121"] [] ["f:12121"]
  check ctx "a proxy is neither crowned over nor used to promote an unfit-only partition (left to the refill)"
    (masterOf pa == none && pa.nodeMap == px.nodeMap)
  let (pb, _) := Reconciler.autoAssign px activationCrd "p:12121" (holdNode .Proxy .Active (-1) "p") ["p:12121", "f:12121"]
  check ctx "without exclusions the zombie guard still promotes the Active slave"
    (masterOf pb == some "f:12121")
  -- CI 38808521263 (pvc-survival 17): master and slave killed together; the
  -- ex-master is back (Slave/Prepare, lastMasterOf 0, data, lagging), the
  -- replica re-registered as a Proxy and reads unknown — both excluded
  let lv : FlareClusterState :=
    ({ nodeMap := [("m:12121", holdNode .Slave .Prepare 0 "m" 0), ("p:12121", holdNode .Proxy .Active (-1) "p")],
       nodeMapVersion := 9 } : FlareClusterState).rebuildPartitionMap
  let lv1 := K8sReconciler.assignProxiesPure lv activationCrd ["m:12121", "p:12121"] [] [] ["m:12121", "p:12121"]
  check ctx "an EXCLUDED proxy is not put in a masterless partition's master slot (the commit would abort it every pass)"
    (masterOf lv1 == none && (lv1.lookupNode "p:12121").map (·.role) == some FlareRole.Proxy)
  let lv2 := K8sReconciler.promoteMasterlessPartition lv1 0 ["m:12121", "p:12121"] [] ["m:12121", "p:12121"] ["m:12121", "p:12121"] true
  check ctx "… so the refill re-seats the returning ex-master with the data"
    (masterOf lv2 == some "m:12121")
  let (pc, _) := Reconciler.autoAssign lv activationCrd "p:12121" (holdNode .Proxy .Active (-1) "p") ["m:12121", "p:12121"] [] ["m:12121"]
  check ctx "a proxy that is NOT excluded still fills the master slot as before"
    (masterOf pc == some "p:12121")
  let act : FlareClusterState :=
    { nodeMap := [("a:12121", holdNode .Master .Active 0 "a"), ("m:12121", holdNode .Slave .Prepare 0 "m" 0)], nodeMapVersion := 7 }
  let (sa, _) := Reconciler.reconcileStep act activationCrd (.NodeState "m" 12121 .Active)
  check ctx "a slave that activates under an Active master drops its lastMasterOf marker"
    ((sa.lookupNode "m:12121").map (·.lastMasterOf) == some (-1))
  -- CI 42569844590 failover-order (a174c3e): a second Prepare master reached
  -- flared in the same map as the first; flared keeps one prepare partition
  -- and neither reconstructed
  let crd3 : FlareClusterView := { activationCrd with spec := { partitions := 3, replicas := 3 } }
  let prep : FlareClusterState :=
    ({ nodeMap := [("a:12121", holdNode .Master .Active 0 "a"), ("b:12121", holdNode .Master .Prepare 1 "b"),
                   ("c:12121", holdNode .Proxy .Active (-1) "c")], nodeMapVersion := 7 } : FlareClusterState).rebuildPartitionMap
  let (pd, _) := Reconciler.autoAssign prep crd3 "c:12121" (holdNode .Proxy .Active (-1) "c") ["a:12121", "b:12121", "c:12121"]
  check ctx "no second new partition master while another partition's master is still Prepare"
    ((pd.lookupNode "c:12121").map (·.role) == some FlareRole.Proxy && pd.nodeMap == prep.nodeMap)
  let prepDone := prep.addNode "b:12121" (holdNode .Master .Active 1 "b")
  let (pe, _) := Reconciler.autoAssign prepDone crd3 "c:12121" (holdNode .Proxy .Active (-1) "c") ["a:12121", "b:12121", "c:12121"]
  check ctx "… once it is Active the next partition gets its (Prepare) master"
    ((pe.lookupNode "c:12121").map (fun n => (n.role, n.state, n.partition)) == some (FlareRole.Master, FlareState.Prepare, 2))

/-- Helpers for checkAttributedRejoin, NOT inlined: as local lambdas the
    classifier and the refill were inlined at every use (1.17M lines of C, a
    CI Lean build past 2 h). -/
@[noinline] def arBind0 : String := PromotionEvidence.bindingFor 0 1 1024

@[noinline] def arObs (h : Option (String × String)) (hasM : Bool) : PromotionEvidence.Observed :=
  { mapPrepare := true, mapActive := false, podReady := true, partitionHasMaster := hasM,
    lastMasterHistory := h, expectedBinding := some arBind0, attributedRejoin := true }

@[noinline] def arClassify (r : String) (h : Option (String × String)) (hasM : Bool := false) : PromotionEvidence.Class :=
  PromotionEvidence.classify (some r) (arObs h hasM)

@[noinline] def arUnknown (c : PromotionEvidence.Class) : Bool := match c with | .unknown _ => true | _ => false
@[noinline] def arForbidden (c : PromotionEvidence.Class) : Bool := match c with | .forbidden _ => true | _ => false

@[noinline] def arRefill (st : FlareClusterState) (hold : Bool) (data excl known blocked : List String) : FlareClusterState :=
  K8sReconciler.promoteMasterlessPartition st 0 ["m:12121", "s:12121"] [] data excl hold known blocked

/-- Decision 2026-10-16 (promotion-proxy-only-copy, 38952942796): a dead
    ex-slave is attributed to its partition ONLY by its persisted record,
    must prove its copy, and is seated only as the masterless last resort.
    The checks of checkAttributedRejoin as data (a pure term: in one IO
    do-block the compiler duplicated the continuation into every match arm,
    1.1M lines of C and a CI Lean build past 2 h). -/
def arChecks : List (String × Bool) :=
  let sl := fun (st : FlareState) => ({ holdNode .Slave st 0 "s" with formerSlaveOf := -1 } : FlareNode)
  let live : FlareClusterState :=
    ({ nodeMap := [("m:12121", holdNode .Master .Active 0 "m"), ("s:12121", holdNode .Slave .Active 0 "s")],
       nodeMapVersion := 5 } : FlareClusterState).rebuildPartitionMap
  let dead := K8sReconciler.handleFailoverWithPromotion live ["s:12121"]
  let ds := dead.lookupNode "s:12121"
  let rt := FlareClusterState.fromNodeMapData (FlareClusterState.serializeNodeMap dead)
  let drained := K8sReconciler.handleDrainWithPromotion { dead with nodeMap := dead.nodeMap.map fun (k, n) => if k == "s:12121" then (k, holdNode .Slave .Active 0 "s") else (k, n) } ["s:12121"]
  let rj := Prod.fst <| Reconciler.reconcileStep dead activationCrd (.NodeAdd "s" 12121)
  let unattributed := dead.addNode "s:12121" { holdNode .Proxy .Down (-1) "s" with formerSlaveOf := -1 }
  let fr := Prod.fst <| Reconciler.reconcileStep unattributed activationCrd (.NodeAdd "s" 12121)
  let repairHeld := dead.addNode "s:12121" { holdNode .Proxy .Active (-1) "s" with formerSlaveOf := -1 }
  let rh := Prod.fst <| Reconciler.reconcileStep repairHeld activationCrd (.NodeAdd "s" 12121)
  let actd : FlareClusterState :=
    { nodeMap := [("a:12121", holdNode .Master .Active 0 "a"), ("s:12121", { holdNode .Slave .Prepare 0 "s" with formerSlaveOf := 0 })], nodeMapVersion := 7 }
  let av := Prod.fst <| Reconciler.reconcileStep actd activationCrd (.NodeState "s" 12121 .Active)
  let bind0 := arBind0
  let good := s!"STAT curr_items 30\r\nSTAT reconstruction_boot_id b1\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rebuild_parked 0\r\nSTAT rocksdb_switch_unresolved 0\r\nSTAT rocksdb_copy_id c1:1\r\nSTAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT rocksdb_partition_binding {bind0}\r\nEND\r\n"
  let em := holdNode .Slave .Prepare 0 "m" 0
  let ar := { holdNode .Slave .Prepare 0 "s" with formerSlaveOf := 0 }
  let st2 : FlareClusterState := ({ nodeMap := [("m:12121", em), ("s:12121", ar)], nodeMapVersion := 9 } : FlareClusterState).rebuildPartitionMap
  let live2 := ["m:12121", "s:12121"]
  let st3 := st2.addNode "t:12121" { holdNode .Proxy .Down (-1) "t" with formerSlaveOf := 0 }
  let seated := arRefill st2 true ["s:12121"] ["s:12121", "m:12121"] ["m:12121"] ["m:12121"]
  let empty0 : FlareClusterState := { nodeMap := [], nodeMapVersion := 1 }
  [
    ("attribution: a dead ACTIVE slave records its partition; a Prepare slave keeps what it had; a master records none",
    (K8sReconciler.deadSlaveOf (sl .Active) == 0 && K8sReconciler.deadSlaveOf (sl .Prepare) == -1
      && K8sReconciler.deadSlaveOf { sl .Prepare with formerSlaveOf := 0 } == 0
      && K8sReconciler.deadSlaveOf (holdNode .Master .Active 0 "m") == -1)),
    ("attribution: the dead-node demotion sets formerSlaveOf for an Active slave",
    (ds.map (fun n => (n.role == .Proxy, n.state == .Down, n.partition, n.formerSlaveOf)) == some (true, true, -1, 0))),
    ("attribution: persisted (slaveOf=) and read back across an operator restart",
    (containsSub (FlareClusterState.serializeNodeMap dead) " slaveOf=0" && ((rt.lookupNode "s:12121").map (·.formerSlaveOf)) == some 0)),
    ("attribution: a DRAINED slave is not attributed (formerSlaveOf -1)",
    (((drained.lookupNode "s:12121").map (·.formerSlaveOf)) == some (-1))),
    ("rejoin: an attributed dead ex-slave re-registers as Slave/Prepare of ITS partition, keeping the record",
    (((rj.lookupNode "s:12121").map fun n => (n.role == .Slave, n.state == .Prepare, n.partition, n.formerSlaveOf)) == some (true, true, 0, 0))),
    ("rejoin: without the record it registers fresh (never attributed by its name)",
    (((fr.lookupNode "s:12121").map (·.partition)) != some 0 || ((fr.lookupNode "s:12121").map (·.role == .Slave)) != some true
      || ((fr.lookupNode "s:12121").map (·.state == .Prepare)) != some true)),
    ("rejoin: a repair-held (live, unattributed) proxy is not rejoined into the partition",
    (((rh.lookupNode "s:12121").map fun n => n.role == .Slave && n.state == .Prepare && n.formerSlaveOf == 0) != some true)),
    ("attribution: activation under an Active master clears it",
    (((av.lookupNode "s:12121").map (·.formerSlaveOf)) == some (-1))),
    ("attributed rejoin: every key proven + the recorded history = lagging (only the held, logged last resort)",
    (arClassify good (some ("M", "2:e")) false == .lagging)),
    ("attributed rejoin: never eligible, not even with R3 eligible and a master present",
    (!(arClassify good (some ("M", "2:e")) true).normal)),
    ("attributed rejoin: a copy-integrity key NOT REPORTED is not proven (held), never read as healthy",
    (["rocksdb_copy_partial 0", "rebuild_in_flight 0", "rebuild_parked 0", "rocksdb_switch_unresolved 0", "rocksdb_copy_identity_consistent 1", "rocksdb_quarantined 0", "rocksdb_copy_id c1:1"].all fun k =>
      arUnknown (arClassify (good.replace s!"STAT {k}\r\n" "") (some ("M", "2:e")) false))),
    ("attributed rejoin: part-way / in flight / parked / switch / identity / quarantine / running are FORBIDDEN",
    (([("rocksdb_copy_partial 0", "rocksdb_copy_partial 1"), ("rebuild_in_flight 0", "rebuild_in_flight 1"), ("rebuild_parked 0", "rebuild_parked 1"),
      ("rocksdb_switch_unresolved 0", "rocksdb_switch_unresolved 1"), ("rocksdb_copy_identity_consistent 1", "rocksdb_copy_identity_consistent 0"),
      ("rocksdb_quarantined 0", "rocksdb_quarantined 1")].all fun (a, b) => arForbidden (arClassify (good.replace a b) (some ("M", "2:e")) false))
      && arForbidden (arClassify (good.replace "STAT curr_items 30" "STAT reconstruction_current_state running\r\nSTAT curr_items 30") (some ("M", "2:e")) false))),
    ("attributed rejoin: another history is FORBIDDEN; no record is held",
    (arForbidden (arClassify good (some ("M", "1:old")) false) && arUnknown (arClassify good none false))),
    ("attributed rejoin: empty, another binding, an unreported binding, a failed reconstruction are held",
    (arUnknown (arClassify (good.replace "curr_items 30" "curr_items 0") (some ("M", "2:e")) false)
      && arUnknown (arClassify (good.replace "partition=0 " "partition=1 ") (some ("M", "2:e")) false)
      && arUnknown (arClassify (good.replace s!"STAT rocksdb_partition_binding {bind0}\r\n" "") (some ("M", "2:e")) false)
      && arUnknown (arClassify (good.replace "STAT curr_items 30" "STAT reconstruction_current_state failed\r\nSTAT curr_items 30") (some ("M", "2:e")) false))),
    ("attributed rejoin: unreadable / incomplete stats are held",
    (arUnknown (PromotionEvidence.classify none (arObs (some ("M", "2:e")) false)) && arUnknown (arClassify (good.replace "END\r\n" "") (some ("M", "2:e")) false))),
    ("the map state of an attributed rejoin: Slave/Prepare in the recorded partition, not its ex-master",
    (PromotionEvidence.isAttributedRejoin true true 0 (-1) 0 && !PromotionEvidence.isAttributedRejoin true false 0 (-1) 0
      && !PromotionEvidence.isAttributedRejoin true true 0 0 0 && !PromotionEvidence.isAttributedRejoin true true 1 (-1) 0)),
    ("refill: the attributed copy (lagging) is seated once the ex-master is READ empty",
    (masterOf (arRefill st2 true ["s:12121"] ["s:12121", "m:12121"] ["m:12121"] ["m:12121"]) == some "s:12121")),
    ("refill: … but held while the ex-master is not read (unread is not empty)",
    (masterOf (arRefill st2 true ["s:12121"] ["s:12121", "m:12121"] [] ["m:12121"]) == none)),
    ("refill: … and seated after the wait expired (accepted-loss policy)",
    (masterOf (arRefill st2 false ["s:12121"] ["s:12121", "m:12121"] [] ["m:12121"]) == some "s:12121")),
    ("refill: a FORBIDDEN / unknown attributed copy is never seated, not even after the wait expired",
    (masterOf (arRefill st2 false ["s:12121"] ["s:12121", "m:12121"] ["m:12121"] ["m:12121", "s:12121"]) == none)),
    ("refill: another attributed copy NOT observed (Down) keeps the wait though the ex-master is read empty",
    (masterOf (arRefill st3 true ["s:12121"] ["s:12121", "m:12121"] ["m:12121"] ["m:12121"]) == none
      && K8sReconciler.unobservedCopies st3 0 live2 ["s:12121"] ["m:12121"] == ["t:12121"])),
    ("refill: … and after the wait expired it is seated",
    (masterOf (arRefill st3 false ["s:12121"] ["s:12121", "m:12121"] ["m:12121"] ["m:12121"]) == some "s:12121")),
    ("refill: the seat clears the attribution",
    (((seated.lookupNode "s:12121").map (·.formerSlaveOf)) == some (-1))),
    ("masterless CRITICAL: also when no copy is registered",
    (containsSub (K8sReconciler.masterlessSummary empty0 0 [] [] [] []) "no copy of the partition")),
    ("masterless CRITICAL: names every copy with what was seen and its class (unread shown as not read, never empty)",
    (let sm := K8sReconciler.masterlessSummary st2 0 [("s:12121", "FORBIDDEN (x)")] live2 [] []
     containsSub sm "s:12121 (not read; FORBIDDEN (x))" && containsSub sm "m:12121 (not read; not classified)")),
    ("masterless CRITICAL: logged on change or after the interval, not every pass",
    (K8sReconciler.masterlessLogDue none "a" 0 60000 && !K8sReconciler.masterlessLogDue (some ("a", 1000)) "a" 30000 60000
      && K8sReconciler.masterlessLogDue (some ("a", 1000)) "b" 30000 60000 && K8sReconciler.masterlessLogDue (some ("a", 1000)) "a" 61000 60000))
  ]

/-- Decision 2026-10-16: see arChecks. -/
def checkAttributedRejoin (ctx : Ctx) : IO Unit := do
  for (n, ok) in arChecks do check ctx n ok

end FlareOperator.UnitTests

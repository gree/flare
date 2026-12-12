/-
  UnitTestsMasterTermVU.lean — facts pinned for the master term fence (P7,
  docs/design-master-term-fence.md rev 6) verifications V-U5 / V-U6 / V-U7
  (docs/master-term-fence-vu567.md). Nothing here is wired into the operator:
  every check reads the CURRENT pure decision code and states what the design
  relies on. A change that breaks one of them changes a premise of §I-2.7 /
  §I-3 O4 / §I-4.2.1 and must update the design first. Called from
  UnitTests.run.
-/
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.Reconciler
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.UnreachableNode
import FlareOperator.Flare.Protocol

namespace FlareOperator.UnitTestsMasterTermVU

open FlareOperator.K8s

private def node (name : String) (role : FlareRole) (st : FlareState) (part : Int) : FlareNode :=
  { serverName := name, serverPort := 12121, role := role, state := st, partition := part }

private def crd (parts replicas : Nat) : FlareClusterView :=
  { metadata := { name := "c" }, spec := { partitions := parts, replicas := replicas } }

private def masters (s : FlareClusterState) : List String :=
  (s.nodeMap.filter fun kv => kv.2.role == FlareRole.Master).map (·.1)

/-- keys that are Master in `after` and were not Master in `before` -/
private def newMasters (before after : FlareClusterState) : List String :=
  (masters after).filter fun k => !(masters before).contains k

/-- the partition's members as the old master M's MAP shows them: the master
    and the slaves of the partition (the member set of §I-3 O4.2 without the
    replication peers) -/
private def mapMembers (s : FlareClusterState) (p : Int) : List String :=
  (s.nodeMap.filter fun kv =>
    (kv.2.role == FlareRole.Master || kv.2.role == FlareRole.Slave) && kv.2.partition == p).map (·.1)

/-- p0: master m, Active slaves s and t, an ex-master x (Proxy, lastMasterOf 0),
    an unrelated proxy z. -/
private def base : FlareClusterState :=
  ({ nodeMap := [("m", node "m" .Master .Active 0), ("s", node "s" .Slave .Active 0),
                 ("t", node "t" .Slave .Active 0),
                 ("x", { node "x" .Proxy .Active (-1) with lastMasterOf := 0 }),
                 ("z", node "z" .Proxy .Active (-1))],
     nodeMapVersion := 9 } : FlareClusterState).rebuildPartitionMap

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let all := ["m", "s", "t", "x", "z"]

  -- ----- V-U6: the set of pure producers of a Master row ------------------
  -- (1) unplanned failover (dead / unreachable / NotReady / pod absent keys)
  let g : K8sReconciler.SuccessorGates := { livePodKeys := all }
  let cand := K8sReconciler.failoverCandidates g base
  let fo := K8sReconciler.handleFailoverWithPromotion cand ["m"]
  r := r ++ [("V-U6 entry: handleFailoverWithPromotion demotes the dead master and promotes ONE Active slave of the same partition",
    newMasters base fo == ["s"] && (mapMembers base 0).contains "s")]
  -- the demote-only variants never create a Master
  r := r ++ [("V-U6 not an entry: handleFailoverPure (demote only) creates no Master",
    (newMasters base (K8sReconciler.handleFailoverPure base ["m"])).isEmpty)]
  r := r ++ [("V-U6 not an entry: demoteDuplicateMasters (duplicate repair) creates no Master",
    let two := base.nodeMap.map fun (k, n) => if k == "s" then (k, { n with role := FlareRole.Master }) else (k, n)
    let fixed := K8sReconciler.demoteDuplicateMasters two
    (fixed.filter fun kv => kv.2.role == FlareRole.Master).length == 1)]
  -- (2) graceful drain of a Terminating master (live proxy, planned)
  let dr := K8sReconciler.handleDrainWithPromotion cand ["m"]
  r := r ++ [("V-U6 entry: handleDrainWithPromotion promotes an Active slave and leaves the master ALIVE (Proxy/Active, not Down)",
    newMasters base dr == ["s"]
      && (dr.lookupNode "m").map (fun n => (n.role == FlareRole.Proxy, n.state == FlareState.Active)) == some (true, true))]
  r := r ++ [("V-U6: the drain guard demotes the master only together with a promotion (no Active slave -> nothing changes)",
    let noSlaves : FlareClusterState :=
      ({ nodeMap := [("m", node "m" .Master .Active 0)], nodeMapVersion := 1 } : FlareClusterState).rebuildPartitionMap
    (K8sReconciler.handleDrainWithPromotion noSlaves ["m"]).lookupNode "m" == noSlaves.lookupNode "m")]
  -- (3) masterless refill
  let masterless := (K8sReconciler.handleFailoverPure base ["m"]).rebuildPartitionMap
  let refill := K8sReconciler.promoteMasterlessPartition masterless 0 all [] ["s", "t", "x"]
  r := r ++ [("V-U6 entry: promoteMasterlessPartition seats a master in a masterless partition",
    (newMasters masterless refill).length == 1)]
  -- (4) registration (TCP) path: autoAssign seats an Active slave over the registering proxy
  let regState := (K8sReconciler.handleFailoverPure base ["m"]).rebuildPartitionMap
  let (asg, assigned) := FlareOperator.Reconciler.autoAssign regState (crd 1 3) "z" (node "z" .Proxy .Active (-1)) all
  r := r ++ [("V-U6 entry (FSM step AfterAssignRoles via assignProxiesPure, committed through commitChecked): autoAssign with the real pod list promotes an Active slave of the masterless partition; the registrant becomes its slave",
    (newMasters regState asg).length == 1 && ((newMasters regState asg).all fun k => k == "s" || k == "t")
      && assigned.role == FlareRole.Slave && assigned.partition == 0)]
  let regTcp := (FlareOperator.Reconciler.reconcileStep regState (crd 1 3) (FlareOperator.Flare.FlareEvent.NodeAdd "w" 12121)).1
  r := r ++ [("V-U6: the TCP registration path (reconcileStep NodeAdd) creates NO Master when p0 has residents (slaves, an ex-master): it registers a Proxy and leaves the seat to the FSM refill",
    (newMasters regState regTcp).isEmpty && (regTcp.lookupNode "w:12121").map (·.role) == some FlareRole.Proxy)]
  let firstTcp := (FlareOperator.Reconciler.reconcileStep ({ nodeMapVersion := 1 } : FlareClusterState) (crd 1 3)
    (FlareOperator.Flare.FlareEvent.NodeAdd "w" 12121)).1
  r := r ++ [("V-U6 entry (NOT through commitChecked, no old master exists): the TCP registration of the FIRST node of an empty cluster seats it P0 master Active at once",
    masters firstTcp == ["w:12121"])]
  let (asg2, assigned2) := FlareOperator.Reconciler.autoAssign
    ({ nodeMap := [("z", node "z" .Proxy .Active (-1))], nodeMapVersion := 1 } : FlareClusterState)
    (crd 1 1) "z" (node "z" .Proxy .Active (-1)) ["z"]
  r := r ++ [("V-U6 entry: autoAssign seats the REGISTRANT itself as master of a masterless partition with no resident (first build; P0 Active at once)",
    masters asg2 == ["z"] && assigned2.state == FlareState.Active)]
  -- (5) planned ordered handover: Handover.apply of the promoting phase
  let he : FlareOperator.Handover.Entry :=
    { partition := 0, oldMaster := "m", successor := "s", phase := FlareOperator.Handover.Phase.promoting }
  let ha := FlareOperator.Handover.apply base he
  r := r ++ [("V-U6 entry: Handover.apply (promoting) makes the successor Master/Active and the old master a Proxy",
    newMasters base ha == ["s"] && (ha.lookupNode "m").map (·.role) == some FlareRole.Proxy)]
  let hrb : FlareOperator.Handover.Entry := { he with phase := FlareOperator.Handover.Phase.rollingBack }
  let demoted := FlareOperator.Handover.apply base { he with phase := FlareOperator.Handover.Phase.demoting }
  r := r ++ [("V-U6 entry (re-master, not a promotion): the rollback map makes the OLD master Master/Active again",
    (demoted.lookupNode "m").map (·.state) == some FlareState.Down
      && ((FlareOperator.Handover.apply demoted hrb).lookupNode "m").map (fun n => (n.role == FlareRole.Master, n.state == FlareState.Active)) == some (true, true))]

  -- ----- V-U5: who can be the new master, against M's member set ----------
  r := r ++ [("V-U5: failover and drain candidates are Active slaves IN the partition's map entry (a node the map does not list as p's slave is never chosen)",
    let withNew := (base.addNode "n" (node "n" .Slave .Active 0)).rebuildPartitionMap
    let staleMap := base   -- M's older map: it does not list n
    let fo2 := K8sReconciler.handleFailoverWithPromotion (K8sReconciler.failoverCandidates { g with livePodKeys := "n" :: all } withNew) ["m"]
    -- the operator CAN promote n (a slave added after M's map): M's map members lack it
    (newMasters withNew fo2).all (fun k => (mapMembers withNew 0).contains k)
      && !((mapMembers staleMap 0).contains "n"))]
  r := r ++ [("V-U5 GAP: the masterless refill's last-resort tier crowns a node that is NOT a master/slave of p in the map (an ex-master x, Proxy with lastMasterOf = p)",
    let onlyX : FlareClusterState :=
      ({ nodeMap := [("x", { node "x" .Proxy .Active (-1) with lastMasterOf := 0 })], nodeMapVersion := 1 } : FlareClusterState).rebuildPartitionMap
    let out := K8sReconciler.promoteMasterlessPartition onlyX 0 ["x"] [] ["x"]
    masters out == ["x"] && !(mapMembers onlyX 0).contains "x")]
  r := r ++ [("V-U5 GAP: the same tier crowns a data-bearing slave still in Prepare (not Active, not probed as Ready)",
    let prep : FlareClusterState :=
      ({ nodeMap := [("s", node "s" .Slave .Prepare 0)], nodeMapVersion := 1 } : FlareClusterState).rebuildPartitionMap
    masters (K8sReconciler.promoteMasterlessPartition prep 0 ["s"] [] ["s"]) == ["s"])]
  r := r ++ [("V-U5: the refill never crowns a node that holds no partition-p link (no lastMasterOf, not p's slave): an unrelated proxy is not a candidate",
    let onlyZ : FlareClusterState :=
      ({ nodeMap := [("z", node "z" .Proxy .Active (-1))], nodeMapVersion := 1 } : FlareClusterState).rebuildPartitionMap
    (masters (K8sReconciler.promoteMasterlessPartition onlyZ 0 ["z"] [] ["z"])).isEmpty)]

  -- ----- V-U7: the probe / streak / guard semantics ------------------------
  let U := FlareOperator.UnreachableNode.step
  r := r ++ [("V-U7: UnreachableNode.step takes only (key, reachable) pairs: the verdict is the same for any transport that yields the same pairs",
    let probed := [("m", false), ("s", true), ("t", true)]
    let a := U [] probed base
    let b := U [] (probed.map fun (k, ok) => (k, ok && true)) base
    a == b)]
  r := r ++ [("V-U7: widening the probed list with a NotReady node that ANSWERS un-trips the guard (so the heartbeat set must not feed `step`: streak set = Ready probes)",
    let readyOnly := U [] [("m", false), ("s", false), ("t", false)] base
    let widened := U [] [("m", false), ("s", false), ("t", false), ("x", true)] base
    readyOnly.guardTripped && !widened.guardTripped)]
  r := r ++ [("V-U7: widening the probed list with a failing non-Ready node can trip a guard that the Ready probes alone would not (same reason)",
    let readyOnly := U [] [("m", true), ("s", false)] base
    let widened := U [] [("m", false), ("s", false)] base
    !readyOnly.guardTripped && widened.guardTripped)]
  r := r ++ [("V-U7: the heartbeat gap does not change the streak: step counts ROUNDS (one per probe), not seconds",
    let v := U [("m", 2)] [("m", false), ("s", true), ("t", true)] base
    v.down == ["m"])]

  -- ----- design numbers (§I-4.2.1): arithmetic the theorems need ----------
  let interval := FlareOperator.UnreachableNode.monitorIntervalSec
  let rpc := FlareOperator.UnreachableNode.monitorReadTimeoutMs / 1000
  let thr := FlareOperator.UnreachableNode.monitorThreshold
  let S := 8; let T := (thr - 1) * interval + 2; let P := 1; let V := 2; let W := 3
  r := r ++ [("design numbers: T = (threshold-1) x interval + 2 = 12 and interval + RPC < S < T < threshold x interval",
    T == 12 && interval + rpc < S && S < T && T < thr * interval)]
  r := r ++ [("design numbers: V >= P + RPC and W >= V + 1 (rev 6 theorems), with the pass period = interval + pass duration (not interval): a pass of more than S - 1 - interval - RPC = 1 s breaks `gap < S - 1` for W",
    V ≥ P + rpc && W ≥ V + 1 && (S - 1) - (interval + rpc) == 1)]
  return r

end FlareOperator.UnitTestsMasterTermVU

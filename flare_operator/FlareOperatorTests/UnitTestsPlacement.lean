/-
  UnitTestsPlacement.lean — checks of StateMachine/Placement.lean and of the
  places that use it (proxy seating, the masterless refill, the failover and
  drain successor, the handover / cordon successor), in their own module.
  Called from UnitTests.run.

  The layout under test: 3 nodes x 2 pods (6 flared pods), 2 partitions x 3
  copies. The rule: a copy of a partition on a node that holds no other copy
  of it, a master on a node that holds no other partition's master — a
  preference, never a requirement.
-/
import FlareOperator.StateMachine.Placement
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.K8sReconciler

namespace FlareOperator.UnitTestsPlacement

open FlareOperator.K8s
open FlareOperator.K8sReconciler
open FlareOperator.Reconciler
open FlareOperator.Placement

private def node (name : String) (role : FlareRole) (st : FlareState) (part : Int) : FlareNode :=
  { serverName := name, serverPort := 12121, role := role, state := st, partition := part }

private def key (n : String) : String := s!"{n}:12121"

/-- pod → node: a1 a2 on node A, b1 b2 on B, c1 c2 on C -/
private def threeNodes : List (String × String) :=
  [(key "a1", "A"), (key "a2", "A"), (key "b1", "B"), (key "b2", "B"), (key "c1", "C"), (key "c2", "C")]

private def crd (parts replicas : Nat) : FlareClusterView :=
  { metadata := { name := "c" }, spec := { partitions := parts, replicas := replicas } }

private def proxies (names : List String) : FlareClusterState :=
  { nodeMap := names.map fun n => (key n, node n .Proxy .Active (-1)) }

private def withRoles (entries : List (String × FlareRole × FlareState × Int)) : FlareClusterState :=
  ({ nodeMap := entries.map fun (n, r, st, p) => (key n, node n r st p) } : FlareClusterState).rebuildPartitionMap

private def roleOf (s : FlareClusterState) (n : String) : Option (FlareRole × Int) :=
  (s.lookupNode (key n)).map fun x => (x.role, x.partition)

private def masterOf (s : FlareClusterState) (p : Int) : Option String :=
  (s.nodeMap.find? fun (_, n) => n.role == .Master && n.state != .Down && n.partition == p).map (·.1)

private def copiesOf (s : FlareClusterState) (p : Int) : List String :=
  (s.nodeMap.filter fun (_, n) => isSeat n && n.partition == p).map (·.1)

private def nodeOfKey (nodes : List (String × String)) (k : Option String) : Option String :=
  k.bind nodes.lookup

private def perms {α : Type} : List α → List (List α)
  | [] => [[]]
  | x :: xs =>
    (perms xs).flatMap fun p =>
      (List.range (p.length + 1)).map fun i => p.take i ++ [x] ++ p.drop i

/-- A fresh cluster: every pod a proxy, in the given order; one assignment
    pass (what the first reconcile after the pods registered does). -/
private def seat (order : List String) (nodes : List (String × String)) (parts replicas : Nat)
    : FlareClusterState :=
  assignProxiesPure (proxies order) (crd parts replicas) (order.map key) [] [] [] nodes

/-- each of the 3 nodes holds exactly one copy of each of the 2 partitions -/
private def perfect (s : FlareClusterState) : Bool :=
  [0, 1].all fun p =>
    let ns := (copiesOf s p).filterMap fun k => threeNodes.lookup k
    ns.length == 3 && ns.eraseDups.length == 3

private def gates (live : List String) : SuccessorGates :=
  { livePodKeys := live.map key, nodes := threeNodes }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let all6 := ["a1", "a2", "b1", "b2", "c1", "c2"]

  -- ── a fresh cluster: seating proxies ────────────────────────────────
  let blind := seat all6 [] 2 3
  r := r ++ [("seat: with no node known (the old behavior) the first two proxies, both on node A, are the two masters — the problem this rule removes",
              (masterOf blind 0).isSome && (masterOf blind 1).isSome
                && nodeOfKey threeNodes (masterOf blind 0) == nodeOfKey threeNodes (masterOf blind 1))]
  let placed := seat all6 threeNodes 2 3
  r := r ++ [("seat: 3 nodes x 2 pods, 2 partitions x 3 copies: every node holds one copy of each partition and the two masters are on different nodes",
              perfect placed
                && nodeOfKey threeNodes (masterOf placed 0) != nodeOfKey threeNodes (masterOf placed 1)
                && (evaluate placed threeNodes 2).ok)]
  let allOrders := perms all6
  r := r ++ [("seat: all 720 registration orders of the 6 pods give the same guarantee (every node one copy of each partition, masters apart)",
              allOrders.length == 720
                && allOrders.all fun o =>
                  let s := seat o threeNodes 2 3
                  perfect s && (evaluate s threeNodes 2).ok && (masterOf s 0).isSome && (masterOf s 1).isSome)]
  -- 2 nodes x 3 pods: 3 copies cannot be on 3 nodes; the seating still completes, the masters stay apart
  let twoNodes : List (String × String) :=
    [(key "a1", "A"), (key "a2", "A"), (key "a3", "A"), (key "b1", "B"), (key "b2", "B"), (key "b3", "B")]
  r := r ++ [("seat: 2 nodes x 3 pods: every partition still gets 3 copies and the 2 masters are on different nodes; the clash that cannot be avoided is not reported",
              (perms ["a1", "a2", "a3", "b1", "b2", "b3"]).all fun o =>
                let s := seat o twoNodes 2 3
                (copiesOf s 0).length == 3 && (copiesOf s 1).length == 3
                  && nodeOfKey twoNodes (masterOf s 0) != nodeOfKey twoNodes (masterOf s 1)
                  && (evaluate s twoNodes 2).ok)]
  -- node unknown for some pods / for all
  let known := threeNodes.filter fun (k, _) => k != key "b2" && k != key "c2"
  let sp := seat all6 known 2 3
  r := r ++ [("seat: pods whose node is not known (Pending) are seated like before; nothing is left without a role",
              (copiesOf sp 0).length == 3 && (copiesOf sp 1).length == 3
                && (masterOf sp 0).isSome && (masterOf sp 1).isSome)]
  r := r ++ [("seat: nodes = [] gives exactly the result of the call without the argument (default)",
              (seat all6 [] 2 3).nodeMap == (assignProxiesPure (proxies all6) (crd 2 3) (all6.map key)).nodeMap)]
  let heldSeat := assignProxiesPure (proxies all6) (crd 2 3) (all6.map key) [] [key "a1", key "a2"] [] threeNodes
  r := r ++ [("seat: pods the assignment leaves alone (Terminating) take no seat and no master seat is held for them: the others are seated, masters apart",
              roleOf heldSeat "a1" == some (.Proxy, -1) && roleOf heldSeat "a2" == some (.Proxy, -1)
                && (masterOf heldSeat 0).isSome && (masterOf heldSeat 1).isSome
                && nodeOfKey threeNodes (masterOf heldSeat 0) != nodeOfKey threeNodes (masterOf heldSeat 1))]

  -- ── a new copy: which partition ─────────────────────────────────────
  -- p0: master a1, slave b1; p1: master b2, slave a2; c1 and c2 are proxies
  let half := withRoles [("a1", .Master, .Active, 0), ("b1", .Slave, .Active, 0),
                         ("b2", .Master, .Active, 1), ("a2", .Slave, .Active, 1),
                         ("c1", .Proxy, .Active, -1), ("c2", .Proxy, .Active, -1)]
  r := r ++ [("copy: a pod on node C (no copy of either) may take both; a pod on A is narrowed to p1 only if A has a p0 copy; unknown nodes narrow nothing",
              preferNodeFreePartitions half threeNodes (key "c1") [0, 1] == [0, 1]
                && preferNodeFreePartitions half threeNodes (key "a2") [0, 1] == [1]
                && preferNodeFreePartitions half threeNodes (key "b1") [0, 1] == [0]
                && preferNodeFreePartitions half [] (key "a2") [0, 1] == [0, 1])]
  let both := withRoles [("a1", .Master, .Active, 0), ("a2", .Master, .Active, 1), ("b1", .Proxy, .Active, -1)]
  r := r ++ [("copy: when every needing partition already has a copy on the pod's node the choice is the old one (a preference, not a requirement)",
              preferNodeFreePartitions both [(key "a1", "A"), (key "a2", "A"), (key "b1", "A")] (key "b1") [0, 1] == [0, 1])]
  let toSeat := withRoles [("a1", .Master, .Active, 0), ("b2", .Master, .Active, 1),
                           ("a2", .Proxy, .Active, -1), ("b1", .Proxy, .Active, -1)]
  r := r ++ [("copy: a proxy on node A (the p0 master's node) is seated as a slave of p1; one on node B (the p1 master's) as a slave of p0; with no node known both go to p0",
              findPartitionNeedingSlavePlaced toSeat 2 2 [] threeNodes (key "a2") == some 1
                && findPartitionNeedingSlavePlaced toSeat 2 2 [] threeNodes (key "b1") == some 0
                && findPartitionNeedingSlavePlaced toSeat 2 2 [] [] (key "a2") == some 0
                && findPartitionNeedingSlavePlaced toSeat 2 2 [] [] (key "b1") == some 0)]
  r := r ++ [("copy: the node-aware choice with no node known is the zone-aware one",
              findPartitionNeedingSlavePlaced toSeat 2 2 [] [] (key "b1")
                == findPartitionNeedingSlaveZoneAware toSeat 2 2 [] (key "b1"))]

  -- ── a promotion: failover and drain successor ───────────────────────
  -- p0: master a1 (dies), slaves b2 (node B hosts the p1 master b1) and c1 (node C)
  -- p1: master b1, slaves c2 and a2
  let healthy := withRoles [("a1", .Master, .Active, 0), ("b2", .Slave, .Active, 0), ("c1", .Slave, .Active, 0),
                            ("b1", .Master, .Active, 1), ("c2", .Slave, .Active, 1), ("a2", .Slave, .Active, 1)]
  let g := gates all6
  let promoted := fun (gs : SuccessorGates) =>
    masterOf (handleFailoverWithPromotion (failoverCandidates gs healthy) [key "a1"]) 0
  r := r ++ [("failover: the master of p0 dies; of its two slaves the one on node C (no other master there) is promoted, not the one on node B (the p1 master's node) that comes first in map order",
              promoted g == some (key "c1")
                && failoverSuccessor (failoverCandidates g healthy) (key "a1") == some (key "c1"))]
  r := r ++ [("failover: with no node known the promotion is the map's first slave, as before",
              promoted { g with nodes := [] } == some (key "b2"))]
  r := r ++ [("failover: a proven-current follower (ranked) is tried first whatever the node — the preference never beats the evidence",
              promoted { g with followRanked := [key "b2"] } == some (key "b2"))]
  r := r ++ [("failover: a slave the gates refuse (unhealthy, promotion-blocked, pod not live) is not promoted even when it is the node-free one; the other is (a preference, not a requirement)",
              promoted { g with unhealthyKeys := [key "c1"] } == some (key "b2")
                && promoted { g with promotionBlocked := [key "c1"] } == some (key "b2")
                && promoted { g with livePodKeys := (all6.filter (· != "c1")).map key } == some (key "b2"))]
  r := r ++ [("failover: standby stays the last resort — the node-free standby slave loses to the non-standby one on the other master's node",
              promoted { g with standby := [key "c1"] } == some (key "b2"))]
  -- the drain: the same shaping on the partition's slave lists
  let shaped := shapeSlavesBySpread healthy.rebuildPartitionMap threeNodes
  r := r ++ [("drain: the partition's slave list is re-ordered node-free first (p0: c1 before b2), the node map is untouched; with no node known nothing changes",
              (shaped.partitionMap.find? (·.1 == 0)).map (·.2.slaves) == some [key "c1", key "b2"]
                && shaped.nodeMap == healthy.nodeMap
                && (shapeSlavesBySpread healthy.rebuildPartitionMap []).partitionMap == healthy.rebuildPartitionMap.partitionMap)]
  r := r ++ [("drain: a drained master's successor on the shaped partition is the node-free slave",
              (shaped.partitionMap.find? (·.1 == 0)).bind (fun (_, part) => findActiveSuccessor shaped part 0) == some (key "c1"))]

  -- ── a promotion: the masterless refill ──────────────────────────────
  let masterless := withRoles [("b2", .Slave, .Active, 0), ("c1", .Slave, .Active, 0),
                               ("b1", .Master, .Active, 1), ("c2", .Slave, .Active, 1), ("a2", .Slave, .Active, 1)]
  let live6 := all6.map key
  let refill := fun (nodes : List (String × String)) (ranked : List String) (live : List String) =>
    masterOf (promoteMasterlessPartition masterless 0 live [] [] [] false [] [] none ranked nodes) 0
  r := r ++ [("refill: p0 has lost its master; the slave on node C is crowned, not the one on node B that holds the p1 master",
              refill threeNodes [] live6 == some (key "c1"))]
  r := r ++ [("refill: with no node known the first Active slave is crowned, as before",
              refill [] [] live6 == some (key "b2"))]
  r := r ++ [("refill: a ranked (newest-data) follower is crowned first whatever the node",
              refill threeNodes [key "b2"] live6 == some (key "b2"))]
  r := r ++ [("refill: the node-free slave's pod is not live → the other one is crowned (a preference only)",
              refill threeNodes [] (live6.filter (· != key "c1")) == some (key "b2"))]
  r := r ++ [("zombie guard: the Active slave on the node-free pod is promoted first; with no node known the first; an excluded (unfit) one never",
              findActiveSlaveForPartition masterless 0 live6 [] [] threeNodes == some (key "c1")
                && findActiveSlaveForPartition masterless 0 live6 [] [] [] == some (key "b2")
                && findActiveSlaveForPartition masterless 0 live6 [] [key "c1"] threeNodes == some (key "b2"))]
  r := r ++ [("zombie guard: a standby slave is still the last resort whatever the node",
              findActiveSlaveForPartition masterless 0 live6 [key "c1"] [] threeNodes == some (key "b2"))]

  -- ── the ordered handover and the cordon move: the successor ─────────
  let slavesP0 := (healthy.partitionMap.find? (·.1 == 0) |>.map (·.2.slaves)).getD []
  let hand := Handover.successorCandidates healthy slavesP0 0 (key "a1") live6 []
  r := r ++ [("handover: the accepted successors of p0 are b2 and c1 in map order; the picker tries c1 (node C) first; with no node known the order is unchanged",
              hand == [key "b2", key "c1"]
                && spreadSlaves healthy threeNodes 0 hand == [key "c1", key "b2"]
                && spreadSlaves healthy [] 0 hand == hand)]
  r := r ++ [("handover / cordon: the pick is the first node-free one; the only candidate left is taken (preferring never blocks); none → none",
              pickSpread healthy threeNodes 0 hand == some (key "c1")
                && pickSpread healthy threeNodes 0 [key "b2"] == some (key "b2")
                && pickSpread healthy threeNodes 0 [] == none
                && pickSpread healthy [] 0 hand == some (key "b2"))]
  let cordonedC := hand.filter fun k => threeNodes.lookup k != some "C"
  r := r ++ [("cordon: with node C cordoned its pods are no successors (the caller filters them); the pick is b2 on node B",
              pickSpread healthy threeNodes 0 cordonedC == some (key "b2"))]

  -- ── detection ───────────────────────────────────────────────────────
  r := r ++ [("detect: a balanced 3 x 2 layout is Spread (True), reason Spread",
              let s := evaluate placed threeNodes 2
              s.ok && s.reason == "Spread" && s.count == 0 && s.nodeCount == 3)]
  let dupCopies := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("c1", .Slave, .Active, 0),
                              ("b1", .Master, .Active, 1), ("c2", .Slave, .Active, 1)]
  -- every other node of the cluster is eligible for every pod (an idealised reach)
  let reachAll := fun (nodes : List (String × String)) =>
    nodes.map fun (k, nd) => (k, ((nodes.map (·.2)).eraseDups.filter (· != nd)))
  let d1 := evaluate dupCopies threeNodes 2 (reachAll threeNodes)
  r := r ++ [("detect: two copies of p0 on node A → False, reason CopiesShareNode, naming partition, node and pods",
              !d1.ok && d1.reason == "CopiesShareNode" && d1.copies == [(0, "A", [key "a1", key "a2"])]
                && d1.masters.isEmpty
                && (d1.message.splitOn "partition 0").length == 2 && (d1.message.splitOn "node A").length == 2)]
  let dupMasters := withRoles [("a1", .Master, .Active, 0), ("b1", .Slave, .Active, 0), ("c1", .Slave, .Active, 0),
                               ("a2", .Master, .Active, 1), ("b2", .Slave, .Active, 1), ("c2", .Slave, .Active, 1)]
  let d2 := evaluate dupMasters threeNodes 2
  r := r ++ [("detect: both masters on node A → False, reason MastersShareNode, with the masters and the node",
              !d2.ok && d2.reason == "MastersShareNode" && d2.copies.isEmpty
                && d2.masters == [("A", [(0, key "a1"), (1, key "a2")])]
                && (d2.message.splitOn "node A").length == 2)]
  let bothBroken := withRoles [("a1", .Master, .Active, 0), ("a2", .Master, .Active, 1), ("c1", .Slave, .Active, 0),
                               ("c2", .Slave, .Active, 1), ("b1", .Slave, .Active, 1), ("a3", .Slave, .Active, 0)]
  let d3 := evaluate bothBroken (threeNodes ++ [(key "a3", "A")]) 2 (reachAll threeNodes)
  r := r ++ [("detect: two copies of p0 on node A and both masters on A → CopiesAndMastersShareNode",
              !d3.ok && d3.reason == "CopiesAndMastersShareNode" && !d3.copies.isEmpty && !d3.masters.isEmpty)]
  r := r ++ [("detect: 2 nodes for 3 copies per partition cannot be spread: not reported (no permanent alert on a small cluster)",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0)])
                  [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")] 1).ok)]
  r := r ++ [("detect: 1 partition, 2 copies, a second node in the cluster, both copies on node A → reported",
              !(evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0)])
                  [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")] 1
                  (reachAll [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")])).ok)]
  r := r ++ [("detect: pods whose node is not known (Pending) and a cluster with no node known are not reported",
              (evaluate dupCopies [] 2).ok
                && (evaluate dupCopies (threeNodes.filter fun (k, _) => k != key "a2") 2).ok)]
  r := r ++ [("detect: a Down corpse and a Proxy hold no copy: not counted",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Down, 0), ("b1", .Slave, .Active, 0),
                                    ("a3", .Proxy, .Active, -1)])
                  [(key "a1", "A"), (key "a2", "A"), (key "a3", "A"), (key "b1", "B")] 1).ok)]
  r := r ++ [("detect: the layout the seating makes is never reported (all 720 orders)",
              allOrders.all fun o => (evaluate (seat o threeNodes 2 3) threeNodes 2).ok)]
  -- ── detection counts the nodes a pod could be run on ───────────────
  -- 3 copies of p0 on A (a1 a2) and B (b1); node C holds no flared pod
  let overlap := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0)]
  let overlapNodes := [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")]
  let nf := fun (n : String) => ({ name := n, cpuM := 4000, memB := 8000000000 } : NodeMove.NodeFact)
  let podF := fun (n nd : String) => ({ name := n, node := nd, cpuM := 100, memB := 1000000 } : NodeMove.PodFact)
  let facts := [podF "a1" "A", podF "a2" "A", podF "b1" "B"]
  let reachWith := fun (nodesC : List NodeMove.NodeFact) =>
    (["a1", "a2", "b1"].map fun n =>
      (key n, NodeMove.placeableNodes nodesC (podF n ((overlapNodes.lookup (key n)).getD "")) facts (.ok [])))
  let withC := fun (c : NodeMove.NodeFact) => reachWith [nf "A", nf "B", c]
  r := r ++ [("detect: 3 copies on A/B, an eligible empty node C → reported (the old node count 2 < 3 hid it)",
              !(evaluate overlap overlapNodes 1 (withC (nf "C"))).ok
                && (evaluate overlap overlapNodes 1).ok)]
  r := r ++ [("detect: node C cordoned / NotReady → not reported",
              (evaluate overlap overlapNodes 1 (withC { nf "C" with unschedulable := true })).ok
                && (evaluate overlap overlapNodes 1 (withC { nf "C" with ready := false })).ok)]
  r := r ++ [("detect: node C with a NoSchedule taint the pod does not tolerate, or too little cpu → not reported",
              (evaluate overlap overlapNodes 1 (withC { nf "C" with taints := [{ key := "dedicated", effect := "NoSchedule" }] })).ok
                && (evaluate overlap overlapNodes 1 (withC { nf "C" with cpuM := 50 })).ok)]
  r := r ++ [("detect: a pod with a claim bound to its node by the volume (reseed / blocked) has no other place: not counted",
              NodeMove.placeableNodes [nf "A", nf "B", nf "C"] (podF "a1" "A") facts
                (.ok [{ claim := "data-a1", volumeName := "pv-a1",
                        pv := .error "unreadable", sc := .error "unreadable" }]) == [])]
  -- 2 masters on A, a different eligible node B (no copy clash: 2 partitions x 2 copies, spread over A B C)
  let twoMasters := withRoles [("a1", .Master, .Active, 0), ("a2", .Master, .Active, 1),
                               ("b1", .Slave, .Active, 0), ("c1", .Slave, .Active, 1)]
  let tmNodes := [(key "a1", "A"), (key "a2", "A"), (key "b1", "B"), (key "c1", "C")]
  let tmFacts := [podF "a1" "A", podF "a2" "A", podF "b1" "B", podF "c1" "C"]
  let tmReach := fun (extra : List NodeMove.NodeFact) =>
    (["a1", "a2"].map fun n =>
      (key n, NodeMove.placeableNodes ([nf "A", nf "B", nf "C"] ++ extra) (podF n "A") tmFacts (.ok [])))
  r := r ++ [("detect: two masters on A with B and C eligible → reported as MastersShareNode",
              let d := evaluate twoMasters tmNodes 2 (tmReach [])
              !d.ok && d.reason == "MastersShareNode")]
  -- masters on A, only node A and B exist and B holds a pod: still 2 nodes for 2 masters → reported;
  -- but a single node cannot spread 2 masters: not reported
  r := r ++ [("detect: both masters on the only node that exists → not reported",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Master, .Active, 1)])
                [(key "a1", "A"), (key "a2", "A")] 2
                (["a1", "a2"].map fun n => (key n, NodeMove.placeableNodes [nf "A"] (podF n "A") [podF "a1" "A", podF "a2" "A"] (.ok [])))).ok)]
  r := r ++ [("detect: the 2 nodes x 3 pods layout (3 copies per partition on 2 nodes, no spare node) is not reported with the reach of the nodes that exist",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0)])
                  overlapNodes 1 (reachWith [nf "A", nf "B"])).ok)]
  r := r ++ [("detect: reach not read → message says so, and the result is the node-count one",
              let d := evaluate overlap overlapNodes 1 [] false
              d.ok && (d.message.splitOn "could not be read").length == 2)]
  -- ── the avoidability is a matching of the partition's own seats ────
  let nodesOf3 := [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")]
  let three := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0)]
  r := r ++ [("matching: two seats that can only be on A, the third could move to C → not reported (the union of nodes is 3, the overlap is not solvable)",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("a3", .Slave, .Active, 0)])
                [(key "a1", "A"), (key "a2", "A"), (key "a3", "B")] 1
                [(key "a3", ["C"])]).ok)]
  r := r ++ [("matching: every seat has another node (a1 and a2 can move to C and D) → reported",
              !(evaluate three nodesOf3 1 [(key "a1", ["C"]), (key "a2", ["C"]), (key "b1", ["C"])]).ok)]
  r := r ++ [("matching: only one of the two seats on A can move → reported (the other stays on A, the third on B... 3 seats need 3 nodes: A, C, B)",
              !(evaluate three nodesOf3 1 [(key "a2", ["C"])]).ok)]
  r := r ++ [("matching: an empty node that is only another partition's reach is not counted",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0),
                                    ("x1", .Master, .Active, 1), ("x2", .Slave, .Active, 1)])
                [(key "a1", "A"), (key "a2", "A"), (key "x1", "B"), (key "x2", "C")] 2
                [(key "x1", ["D"]), (key "x2", ["D"])]).ok)]
  r := r ++ [("matching: nodes of other partitions' pods are not counted (p0 on A only, B holds p1)",
              (evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Master, .Active, 1)])
                [(key "a1", "A"), (key "a2", "A"), (key "b1", "B")] 2).ok)]
  r := r ++ [("matching: clashPods lists every seat of the partition with a clash",
              (clashPods three nodesOf3 1).length == 3)]
  -- masters: the handover can make a slave's node the master's node
  let mm := fun (slaveNodes : List String) =>
    evaluate (withRoles [("a1", .Master, .Active, 0), ("a2", .Master, .Active, 1),
                         ("s1", .Slave, .Active, 0), ("s2", .Slave, .Active, 1)])
      [(key "a1", "A"), (key "a2", "A"), (key "s1", slaveNodes.getD 0 "A"), (key "s2", slaveNodes.getD 1 "A")] 2
  r := r ++ [("matching: both partitions' slaves only on the master's node A → masters not reported",
              (mm ["A", "A"]).masters.isEmpty)]
  r := r ++ [("matching: slaves on other nodes (B, C) → masters on A reported",
              !(mm ["B", "C"]).masters.isEmpty)]
  r := r ++ [("matching: both slaves on node B → reported (one master can go to B, the other stays on A)",
              !(mm ["B", "B"]).masters.isEmpty)]
  r := r ++ [("matching: one slave on B, the other on A → reported (p0's master to B, p1's stays on A)",
              !(mm ["B", "A"]).masters.isEmpty)]
  r := r ++ [("condition: the type is PlacementSpread", conditionType == "PlacementSpread")]
  return r

end FlareOperator.UnitTestsPlacement

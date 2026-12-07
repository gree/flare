/-
  UnitTestsMoveReadiness.lean — the cluster-layout check (StateMachine/
  MoveReadiness.lean: a spare node per zone, claims that can be re-created)
  and the actual-failure record of a move (placeFail, cannotPlace, the
  switch's persistence). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.MoveReadiness

namespace FlareOperator.UnitTestsMoveReadiness

open FlareOperator.K8s
open FlareOperator.NodeMove

private def GiB : Nat := 1073741824
private def zk : String := "topology.kubernetes.io/zone"
private def nd (name zone : String) (cpu : Nat := 4000) (mem : Nat := 8 * GiB) : NodeFact :=
  { name, labels := [(zk, zone), ("kubernetes.io/hostname", name)], cpuM := cpu, memB := mem }
private def fp (name node : String) : PodFact :=
  { name, «namespace» := "ns", node, cpuM := 500, memB := GiB, labels := [("app", "flare")] }
private def mentions (s needle : String) : Bool := (s.splitOn needle).length > 1

private def pvi : PvInfo := { name := "pv1", uid := "pu1", reclaim := "Delete", provisionedBy := "example.csi/disk" }
private def vr : VolRead :=
  { claim := "data-p", uid := "cu1", scName := "fast", volumeName := "pv1", pv := .ok pvi, sc := .ok { provisioner := "example.csi/disk" } }

/-- two zones, each with two flared pods on two nodes and one spare node -/
private def nodes : List NodeFact :=
  [nd "a1" "za", nd "a2" "za", nd "a3" "za", nd "b1" "zb", nd "b2" "zb", nd "b3" "zb"]
private def flared : List PodFact := [fp "p0" "a1", fp "p1" "a2", fp "p2" "b1", fp "p3" "b2"]
private def volsOk : List (String × Except String (List VolRead)) := flared.map fun p => (p.name, .ok [vr])

private def moveBase : Move :=
  { id := "mv1-u1", node := "w1", pod := "p0", podUid := "u1", key := "k0", role := "slave", partition := 0,
    phase := .resyncing, startedMs := 0, phaseMs := 0, volume := "keep" }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let ok := readiness zk nodes flared flared volsOk
  r := r ++ [("readiness: every zone has a spare node and the claims can be re-created -> ready (True)",
              ok.ok && ok.reason == "Ready")]
  -- a zone without a spare node
  let tight := nodes.filter (·.name != "b3")
  let t := readiness zk tight flared flared volsOk
  r := r ++ [("readiness: a zone whose every node holds a flared pod -> NoSpareNode, the message names the zone and what to add",
              !t.ok && t.reason == "NoSpareNode" && mentions t.message "zone zb" && mentions t.message "no spare node"
              && !mentions t.message "zone za")]
  -- spare node cordoned / not Ready / tainted / too small
  let cordoned := nodes.map fun n => if n.name == "b3" then { n with unschedulable := true } else n
  r := r ++ [("readiness: the spare node cordoned -> NoSpareNode (the reason says cordoned)",
              let x := readiness zk cordoned flared flared volsOk
              x.reason == "NoSpareNode" && mentions x.message "cordoned")]
  let notReady := nodes.map fun n => if n.name == "b3" then { n with ready := false } else n
  r := r ++ [("readiness: the spare node not Ready -> NoSpareNode",
              (readiness zk notReady flared flared volsOk).reason == "NoSpareNode")]
  let tainted := nodes.map fun n => if n.name == "b3" then { n with taints := [{ key := "dedicated", effect := "NoSchedule" }] } else n
  r := r ++ [("readiness: the spare node tainted against the pod -> NoSpareNode; a tolerating pod is fine",
              (readiness zk tainted flared flared volsOk).reason == "NoSpareNode"
              && (readiness zk tainted (flared.map fun p => { p with tolerations := [{ key := "dedicated", op := "Exists" }] })
                    flared volsOk).ok)]
  let small := nodes.map fun n => if n.name == "b3" then { n with memB := GiB / 2 } else n
  r := r ++ [("readiness: the spare node's free memory below the pod's request -> NoSpareNode (requests must fit)",
              let x := readiness zk small flared flared volsOk
              x.reason == "NoSpareNode" && mentions x.message "free memory")]
  let busy := flared ++ [{ fp "other" "b3" with memB := 7 * GiB + GiB / 2 }]
  r := r ++ [("readiness: other pods on the spare node use the room -> NoSpareNode",
              (readiness zk nodes flared busy volsOk).reason == "NoSpareNode")]
  -- the spare node of another zone does not count
  r := r ++ [("readiness: a spare node in ANOTHER zone does not make a zone ready",
              let x := readiness zk (nodes.filter (·.name != "b3") ++ [nd "c1" "zc"]) flared flared volsOk
              x.reason == "NoSpareNode" && mentions x.message "zone zb")]
  -- single zone / unlabeled cluster: one group
  let plain := ["n1", "n2", "n3"].map fun n => { name := n, cpuM := 4000, memB := 8 * GiB : NodeFact }
  r := r ++ [("readiness: nodes without a zone label are one group: a spare node there -> ready, none -> NoSpareNode",
              (readiness zk plain [fp "p0" "n1", fp "p1" "n2"] [fp "p0" "n1", fp "p1" "n2"] []).ok
              && (readiness zk (plain.take 2) [fp "p0" "n1", fp "p1" "n2"] [fp "p0" "n1", fp "p1" "n2"] []).reason == "NoSpareNode")]
  -- a flared pod's own node and a finished pod do not hide a spare node
  r := r ++ [("readiness: a Succeeded pod on a node does not use it up",
              (readiness zk nodes flared (flared ++ [{ fp "job" "b3" with done := true, memB := 100 * GiB }]) volsOk).ok)]
  -- storage
  let staticVol : List (String × Except String (List VolRead)) :=
    [("p0", .ok [{ vr with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }])]
  let s := readiness zk nodes flared flared staticVol
  r := r ++ [("readiness: a static (no-provisioner) claim cannot be re-created -> StorageNotReseedable, naming the pod",
              !s.ok && s.reason == "StorageNotReseedable" && mentions s.message "p0" && mentions s.message "no-provisioner")]
  let unreadable : List (String × Except String (List VolRead)) := [("p1", .error "forbidden")]
  r := r ++ [("readiness: volumes that cannot be read are not 'fine' (fail closed)",
              (readiness zk nodes flared flared unreadable).reason == "StorageNotReseedable")]
  let retain : List (String × Except String (List VolRead)) := [("p0", .ok [{ vr with pv := .ok { pvi with reclaim := "Retain" } }])]
  r := r ++ [("readiness: a Retain volume cannot be re-created -> StorageNotReseedable",
              (readiness zk nodes flared flared retain).reason == "StorageNotReseedable")]
  r := r ++ [("readiness: pods without a claim (tmpfs) need no storage finding",
              (readiness zk nodes flared flared (flared.map fun p => (p.name, .ok []))).ok)]
  r := r ++ [("readiness: both findings are in the message, NoSpareNode is the reason",
              let x := readiness zk tight flared flared staticVol
              x.reason == "NoSpareNode" && mentions x.message "zone zb" && mentions x.message "no-provisioner")]
  -- actual failures
  r := r ++ [("cannotPlace: a move whose recreated pod is Unschedulable, or whose volume failed to provision, is flagged; a finished one is not",
              !moveBase.cannotPlace
              && { moveBase with unschedMs := 5 }.cannotPlace
              && { moveBase with placeFail := "no space" }.cannotPlace
              && !{ moveBase with unschedMs := 5, phase := .done }.cannotPlace)]
  r := r ++ [("placeFail and unschedMs survive the JSON record (operator restart)",
              let m := { moveBase with unschedMs := 5, placeFail := "quota exceeded" }
              (Move.fromJson? m.toJson) == some m)]
  let rsRec : Reseed := { phase := .awaitNewClaim, gen := 7, claim := "data-p", claimUid := "cu1", pv := "pv1", pvUid := "pu1" }
  let rsMove : Move := { moveBase with phase := .reseeding, volume := "reseed", rs := some rsRec }
  let claimGone : ReseedObs := { gen := 7, copies := some 2, claim := some none, pv := some (some { uid := "pu1", reclaim := "Retain" }) }
  let withFail := step {} rsMove { nowMs := 9000, nodeCordoned := true, rs := claimGone, provisionFailed := "no capacity" }
  r := r ++ [("reseed S4: ProvisioningFailed is recorded in the move and its reason, nothing is acted on",
              withFail.1.placeFail == "no capacity" && mentions withFail.1.reason "ProvisioningFailed" && withFail.2 == .none
              && withFail.1.cannotPlace)]
  let cleared := step {} withFail.1 { nowMs := 9500, nodeCordoned := true, rs := claimGone }
  r := r ++ [("reseed S4: the failure is cleared when the provisioner no longer reports it",
              cleared.1.placeFail.isEmpty)]
  return r

end FlareOperator.UnitTestsMoveReadiness

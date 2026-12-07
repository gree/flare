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
/-- the claim of a pod in zone `z`: its volume is pinned to the zone and the class provisions there only -/
private def vrZ (z : String) : VolRead :=
  { vr with pv := .ok { pvi with hasAffinity := true, affinity := [[{ key := zk, op := "In", values := [z] }]] },
            sc := .ok { provisioner := "example.csi/disk", allowedTopologies := [[{ key := zk, op := "In", values := [z] }]] } }
private def zoneOfPod (p : PodFact) : String := if p.node.startsWith "a" then "za" else "zb"
private def volsOf (ps : List PodFact) : List (String × Except String (List VolRead)) :=
  ps.map fun p => (p.name, .ok [vrZ (zoneOfPod p)])
private def volsOk : List (String × Except String (List VolRead)) := volsOf flared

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
  let staticVol2 := volsOk.map fun (n, v) => if n == "p0" then (n, (staticVol.head!).2) else (n, v)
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
              let x := readiness zk tight flared flared staticVol2
              x.reason == "NoSpareNode" && mentions x.message "zone zb" && mentions x.message "no-provisioner")]
  -- per pod: the plan's own function decides (no false green)
  -- p1 asks for more than the spare node of its zone has free; p0 fits: one usable pod must not make the zone green
  let big := flared.map fun p => if p.name == "p1" then { p with memB := 6 * GiB } else p
  let nodesBusy := nodes.map fun n => if n.name == "a3" then { n with memB := 4 * GiB } else n
  let fg := readiness zk nodesBusy big big volsOk
  r := r ++ [("readiness: one pod fits the zone's spare node but another does not -> NoSpareNode naming the pod that does not (no false green)",
              !fg.ok && fg.reason == "NoSpareNode" && mentions fg.message "pod p1" && mentions fg.message "zone za"
              && !mentions fg.message "pod p0")]
  -- the pods of one zone differ in their volumes' zone: the spare node of the zone does not serve a pod pinned elsewhere
  let pinned := volsOk.map fun (n, v) => if n == "p0" then (n, .ok [vrZ "zb"]) else (n, v)
  let pn := readiness zk (nodes.filter fun n => n.name != "b3") flared flared pinned
  r := r ++ [("readiness: a pod whose volume is pinned to a zone with no spare node is not served by a spare node elsewhere",
              !pn.ok && pn.reason == "NoSpareNode" && mentions pn.message "pod p0")]
  -- a pod whose nodeAffinity excludes the spare node
  let aff := flared.map fun p => if p.name == "p3" then { p with affinity := [[{ key := "kubernetes.io/hostname", op := "In", values := ["b1", "b2"] }]] } else p
  r := r ++ [("readiness: a pod whose nodeAffinity excludes the spare node -> NoSpareNode naming it",
              let x := readiness zk nodes aff aff volsOk
              !x.ok && mentions x.message "pod p3" && !mentions x.message "pod p2")]
  -- unknown requests: fail closed, for the pod and for the node it would join
  let unk := flared.map fun p => if p.name == "p2" then { p with reqUnknown := "bad quantity" } else p
  r := r ++ [("readiness: a pod whose requests cannot be understood has no place (fail closed), with a claim or without",
              let a := readiness zk nodes unk unk volsOk
              let b := readiness zk nodes unk unk []
              !a.ok && a.reason == "NoSpareNode" && mentions a.message "pod p2" && mentions a.message "cannot be understood"
              && !b.ok && mentions b.message "pod p2")]
  let unkOn := nodes.map fun n => if n.name == "b3" then { n with allocUnknown := "memory allocatable" } else n
  r := r ++ [("readiness: a spare node whose allocatable cannot be understood does not count",
              (readiness zk unkOn flared flared volsOk).reason == "NoSpareNode")]
  let hogOn := flared ++ [{ fp "other" "b3" with reqUnknown := "bad" }]
  r := r ++ [("readiness: a spare node holding a pod with unknown requests does not count",
              (readiness zk nodes flared hogOn volsOk).reason == "NoSpareNode")]
  -- readiness True never meets a blocked plan on the same facts (they share planMove)
  let variants : List (List NodeFact × List PodFact × List PodFact) :=
    [(nodes, flared, flared), (tight, flared, flared), (nodesBusy, big, big), (cordoned, flared, flared), (nodes, flared, busy),
     (nodes, aff, aff), (nodes, unk, unk), (unkOn, flared, flared), (nodes.filter (·.name != "a3"), flared, flared),
     (nodes, flared, flared ++ [{ fp "z1" "a3" with cpuM := 3900 }]), (small, flared, flared)]
  let shares := variants.all fun (ns, fl, pl) =>
    let vs := volsOf fl
    let rd := readiness zk ns fl pl vs
    !rd.ok || fl.all fun p =>
      let cord := ns.map fun n => if n.name == p.node then { n with unschedulable := true } else n
      match (planMove cord p pl ((vs.lookup p.name).getD (.ok []))).choice with
      | .blocked _ => false
      | _ => true
  r := r ++ [("readiness: whenever it is True, the cordon move's plan (same planMove) is not blocked for any flared pod (shared function)",
              shares && variants.any fun (ns, fl, pl) => (readiness zk ns fl pl (volsOf fl)).ok)]
  r := r ++ [("readiness: a keep-only claim (cannot be re-created) is StorageNotReseedable even though a keep node exists",
              let kp := volsOk.map fun (n, v) => if n == "p3" then (n, .ok [{ vrZ "zb" with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }]) else (n, v)
              let x := readiness zk nodes flared flared kp
              !x.ok && x.reason == "StorageNotReseedable" && mentions x.message "p3")]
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

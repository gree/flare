/-
  UnitTestsNodeMoveVolume.lean — checks of the volume plan of the cordon move
  (StateMachine/NodeMove.lean: `assess`, `planMove` — keep / reseed / blocked
  from the nodes, the pod and its claims —, `next`, the keep → reseed switch,
  the reseed steps S0..S6 of `step`). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.NodeMove

namespace FlareOperator.UnitTestsNodeMoveVolume

open FlareOperator.K8s
open FlareOperator.NodeMove

private def cfg : Config := {}
private def rcfg : Config := {}

private def pod (uid : String) (role : FlareRole) (serving : Bool := true) : CurPod :=
  { uid, terminating := false, ready := true, serving, role := some role, active := true, synced := true }

private def obs (now : Nat) (cur : Option CurPod) (cordoned : Bool := true) : Obs :=
  { nowMs := now, nodeCordoned := cordoned, cur }

private def copy (key node : String) : CopyFact :=
  { key, nodeName := node, active := true, sameHistory := true, repairOpen := false, dropIncreased := false }

private def phaseOf (p : Move × Action) : Phase := p.1.phase
private def actOf (p : Move × Action) : Action := p.2
private def rphaseOf (p : Move × Action) : Option RPhase := p.1.rs.map (·.phase)

-- ── a claim and its volume, as `assess` gets them ──────────────────────
private def pvi (name : String := "pv-old") : PvInfo :=
  { name, uid := "pu1", reclaim := "Delete", provisionedBy := "example.csi/disk" }
private def vr (pv : PvInfo := pvi) : VolRead :=
  { claim := "data-c-nodes-0", uid := "cu1", scName := "fast", volumeName := pv.name, pv := .ok pv, sc := .ok { provisioner := "example.csi/disk" } }

private def whyOf (a : Assessment) : String := a.reseedWhy.getD ""
private def has (a : Assessment) (needle : String) : Bool := ((whyOf a).splitOn needle).length > 1

-- ── a reseed move ──────────────────────────────────────────────────────
private def rsv : Reseed :=
  { phase := .verify, gen := 7, claim := "data-c-nodes-0", claimUid := "cu1", pv := "pv-old", pvUid := "pu1" }

private def rmv (p : RPhase) : Move :=
  { id := "mv1-u1", node := "w1", pod := "c-nodes-0", podUid := "u1", key := "k0", role := "slave", partition := 0,
    phase := .reseeding, startedMs := 0, phaseMs := 0, volume := "reseed", rs := some { rsv with phase := p } }

private def cview (uid : String := "cu1") (term : Bool := false) (vol : String := "pv-old") : ClaimView :=
  { uid, terminating := term, volumeName := vol }
private def pview (reclaim : String := "Delete") (uid : String := "pu1") (deleting : Bool := false) : PvView :=
  { uid, reclaim, rv := "5", deleting }

private def ro (copies : Option Nat := some 2) (claim : Option (Option ClaimView) := some (some (cview)))
    (pv : Option (Option PvView) := some (some (pview))) (gen : Nat := 7) : ReseedObs :=
  { gen, copies, claim, pv }

private def robs (now : Nat) (cur : Option CurPod) (r : ReseedObs) : Obs := { obs now cur with rs := r }

private def oldPod : CurPod := pod "u1" .Proxy false
private def retained : ReseedObs := ro (pv := some (some (pview (reclaim := "Retain"))))
private def oldTermObs : ReseedObs := ro (claim := some (some (cview (term := true))))
private def held (p : Move × Action) : Bool := p.1.held && p.2 == .none

-- ── nodes, pods, plans ─────────────────────────────────────────────────
private def GiB : Nat := 1073741824
private def zk : String := "topology.example/zone"
private def nd (name zone : String) (cpu : Nat := 4000) (mem : Nat := 8 * GiB) : NodeFact :=
  { name, labels := [(zk, zone), ("kubernetes.io/hostname", name)], cpuM := cpu, memB := mem }
private def mpod : PodFact :=
  { name := "c-nodes-0", «namespace» := "ns", node := "w1", cpuM := 500, memB := GiB, labels := [("app", "flare")] }
private def zoneAff (z : String) : List (List Req) := [[{ key := zk, op := "In", values := [z] }]]
private def zpv (z : String) : PvInfo := { pvi with hasAffinity := true, affinity := zoneAff z }
private def hostpv : PvInfo :=
  { pvi with localOrHost := true, hasAffinity := true,
             affinity := [[{ key := "kubernetes.io/hostname", op := "In", values := ["w1"] }]] }
private def cordonedNd (name zone : String) : NodeFact := { nd name zone with unschedulable := true }
private def plan (nodes : List NodeFact) (vs : List VolRead) (pod : PodFact := mpod) (placed : List PodFact := []) : MovePlan :=
  planMove nodes pod placed (.ok vs)
private def keepNodes (p : MovePlan) : List String := match p.choice with | .keep ns => ns | _ => []
private def isKeep (p : MovePlan) : Bool := match p.choice with | .keep _ => true | _ => false
private def isReseed (p : MovePlan) : Bool := match p.choice with | .reseed _ _ => true | _ => false
private def blockedWhy (p : MovePlan) : String := match p.choice with | .blocked w => w | _ => ""
private def mentions (s needle : String) : Bool := (s.splitOn needle).length > 1

private def unp : CurPod := { pod "u2" .Proxy false with ready := false, active := false, synced := false, unschedulable := true }
private def kmv : Move :=
  { id := "mv1-u1", node := "w1", pod := "c-nodes-0", podUid := "u1", key := "k0", role := "slave", partition := 0,
    phase := .resyncing, startedMs := 0, phaseMs := 0, volume := "keep", alt := some rsv }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── assess: the reseed conditions (no allowlist) ───────────────────
  let good := assess [vr]
  r := r ++ [("volume: a dynamically provisioned Delete claim may be reseeded (plan records uids and policy), whatever the provisioner",
              match good.plan with
              | some p => p.claim == "data-c-nodes-0" && p.claimUid == "cu1" && p.pv == "pv-old" && p.pvUid == "pu1" && p.origPolicy == "Delete"
              | none => false)]
  r := r ++ [("volume: no storageClassName -> not reseeded",
              (assess [{ vr with scName := "" }]).plan.isNone && has (assess [{ vr with scName := "" }]) "no storageClassName")]
  r := r ++ [("volume: a StorageClass that cannot be read (RBAC denied / missing) -> not reseeded, the reason says so",
              let a := assess [{ vr with sc := .error "forbidden" }]
              a.plan.isNone && has a "could not be read")]
  r := r ++ [("volume: kubernetes.io/no-provisioner (static local volume) -> not reseeded",
              let a := assess [{ vr with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }]
              a.plan.isNone && has a "no-provisioner")]
  r := r ++ [("volume: a PV not provisioned by the class's provisioner -> not reseeded",
              (assess [vr { pvi with provisionedBy := "" }]).plan.isNone
              && (assess [vr { pvi with provisionedBy := "other.csi/x" }]).plan.isNone)]
  r := r ++ [("volume: reclaimPolicy Retain -> not reseeded",
              let a := assess [vr { pvi with reclaim := "Retain" }]
              a.plan.isNone && has a "not Delete")]
  r := r ++ [("volume: an unreadable PV, an unbound claim or two claims -> not reseeded",
              (assess [{ vr with pv := .error "forbidden" }]).plan.isNone
              && (assess [{ vr with volumeName := "" }]).plan.isNone
              && (assess [vr, vr]).plan.isNone)]
  r := r ++ [("volume: a pod with no claim (tmpfs) has nothing to reseed",
              let a := assess []
              !a.hasClaim && a.plan.isNone && a.reseedWhy.isNone)]
  r := r ++ [("volume: the PV JSON is read (annotation, reclaim policy, zone affinity terms, hostname affinity, local)",
              let j := (Lean.Json.parse "{\"metadata\":{\"name\":\"p\",\"uid\":\"u\",\"annotations\":{\"pv.kubernetes.io/provisioned-by\":\"example.csi/disk\"}},\"spec\":{\"persistentVolumeReclaimPolicy\":\"Delete\",\"nodeAffinity\":{\"required\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"topology.example/zone\",\"operator\":\"In\",\"values\":[\"a\"]}]}]}}}}").toOption.getD Lean.Json.null
              let p := PvInfo.ofJson j
              let h := (Lean.Json.parse "{\"spec\":{\"nodeAffinity\":{\"required\":{\"nodeSelectorTerms\":[{\"matchFields\":[{\"key\":\"metadata.name\",\"operator\":\"In\",\"values\":[\"n1\"]}]}]}},\"local\":{\"path\":\"/x\"}}}").toOption.getD Lean.Json.null
              let hp := PvInfo.ofJson h
              p.name == "p" && p.uid == "u" && p.provisionedBy == "example.csi/disk" && p.reclaim == "Delete"
                && p.hasAffinity && !p.localOrHost && p.affinity == zoneAff "a"
                && hp.localOrHost && hp.hasAffinity && termsHold hp.affinity [] "n1" && !termsHold hp.affinity [] "n2")]
  r := r ++ [("volume: the StorageClass JSON is read (provisioner, allowedTopologies)",
              let j := (Lean.Json.parse "{\"provisioner\":\"example.csi/disk\",\"allowedTopologies\":[{\"matchLabelExpressions\":[{\"key\":\"topology.example/zone\",\"values\":[\"a\",\"b\"]}]}]}").toOption.getD Lean.Json.null
              let sc := ScInfo.ofJson j
              sc.provisioner == "example.csi/disk" && sc.allowedTopologies == [[{ key := zk, op := "In", values := ["a", "b"] }]])]
  -- ── quantities, node and pod JSON ──────────────────────────────────
  r := r ++ [("plan: quantities (cpu 100m / 2 / 1.5, memory 128Mi / 1Gi / 1G / 512, rounded up; an exponent is understood too, see the next check)",
              parseQty "100m" 1000 == some 100 && parseQty "2" 1000 == some 2000 && parseQty "1.5" 1000 == some 1500
              && parseQty "128Mi" 1 == some (128 * 1048576) && parseQty "1Gi" 1 == some GiB && parseQty "1G" 1 == some 1000000000
              && parseQty "512" 1 == some 512 && parseQty "1e3" 1 == some 1000 && parseQty "" 1 == none && parseQty "x" 1 == none)]
  r := r ++ [("plan: a node's JSON (Ready, unschedulable, taints, labels, allocatable) is read",
              let j := (Lean.Json.parse "{\"metadata\":{\"name\":\"w2\",\"labels\":{\"topology.example/zone\":\"b\"}},\"spec\":{\"unschedulable\":true,\"taints\":[{\"key\":\"dedicated\",\"value\":\"x\",\"effect\":\"NoSchedule\"}]},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}],\"allocatable\":{\"cpu\":\"3920m\",\"memory\":\"8Gi\",\"pods\":\"50\"}}}").toOption.getD Lean.Json.null
              let n := NodeFact.ofJson j
              n.name == "w2" && n.ready && n.unschedulable && n.taints == [{ key := "dedicated", value := "x", effect := "NoSchedule" }]
                && n.labels == [(zk, "b")] && n.cpuM == 3920 && n.memB == 8 * GiB && n.pods == 50)]
  r := r ++ [("plan: a pod's JSON (requests, init max, tolerations, nodeSelector, required node/pod anti affinity) is read",
              let j := (Lean.Json.parse "{\"metadata\":{\"name\":\"p\",\"namespace\":\"ns\",\"labels\":{\"app\":\"flare\"}},\"spec\":{\"nodeName\":\"w1\",\"containers\":[{\"resources\":{\"requests\":{\"cpu\":\"250m\",\"memory\":\"1Gi\"}}},{\"resources\":{\"requests\":{\"cpu\":\"250m\"}}}],\"initContainers\":[{\"resources\":{\"requests\":{\"cpu\":\"2\"}}}],\"tolerations\":[{\"operator\":\"Exists\"}],\"nodeSelector\":{\"disk\":\"ssd\"},\"affinity\":{\"nodeAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"k\",\"operator\":\"Exists\"}]}]}},\"podAntiAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":[{\"labelSelector\":{\"matchLabels\":{\"app\":\"flare\"}},\"topologyKey\":\"kubernetes.io/hostname\"}]}}},\"status\":{\"phase\":\"Running\"}}").toOption.getD Lean.Json.null
              let p := PodFact.ofJson j
              p.name == "p" && p.«namespace» == "ns" && p.node == "w1" && p.cpuM == 2000 && p.memB == GiB && !p.done
                && p.tolerations.length == 1 && p.nodeSelector == [("disk", "ssd")] && p.affinity.length == 1
                && p.anti == [{ selector := some [{ key := "app", op := "In", values := ["flare"] }], topologyKey := "kubernetes.io/hostname" }])]
  -- ── the plan: keep, reseed, nothing ────────────────────────────────
  let nodesAB := [cordonedNd "w1" "a", nd "w2" "b"]
  r := r ++ [("plan: a zone volume (zone a) and the only other node in zone b -> keep has no node; a dynamic Delete volume reseeds there",
              let p := plan nodesAB [vr (zpv "a")]
              isReseed p && p.choice.nodes == ["w2"])]
  r := r ++ [("plan: zone volume, no free node in its zone and the volume cannot be reseeded (Retain) -> blocked, NOTHING chosen, both reasons given",
              let p := plan nodesAB [vr { zpv "a" with reclaim := "Retain" }]
              let w := blockedWhy p
              !isKeep p && !isReseed p && mentions w "keep:" && mentions w "reseed: not possible" && mentions w "cordoned" && mentions w "nodeAffinity")]
  r := r ++ [("plan: a node in the volume's zone appears -> keep (the plan is made again every pass)",
              let p := plan (nodesAB ++ [nd "w3" "a"]) [vr (zpv "a")]
              isKeep p && keepNodes p == ["w3"] && p.alt.isSome)]
  r := r ++ [("plan: keep wins over reseed when both are possible (the data is reused); the reseed stays as the fallback",
              let p := plan [cordonedNd "w1" "a", nd "w3" "a", nd "w2" "b"] [vr (zpv "a")]
              isKeep p && keepNodes p == ["w3"] && p.alt.isSome && p.reseedNodes.length == 3 - 1)]
  r := r ++ [("plan: a static local volume (node-bound, no-provisioner) -> blocked, not deleted, even with free nodes elsewhere",
              let p := plan [cordonedNd "w1" "a", nd "w2" "a"]
                [{ vr hostpv with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }]
              !isKeep p && !isReseed p && mentions (blockedWhy p) "node-local")]
  r := r ++ [("plan: a volume with no nodeAffinity (network storage) -> keep on any node that can run the pod",
              let p := plan [cordonedNd "w1" "a", nd "w2" "b", nd "w3" "a"] [vr pvi]
              isKeep p && keepNodes p == ["w2", "w3"])]
  r := r ++ [("plan: no claim (tmpfs / emptyDir) -> as before; unreadable volumes -> blocked, never taken for no claim",
              (match (plan nodesAB []).choice with | .noVolume => true | _ => false)
              && (match (planMove nodesAB mpod [] (.error "forbidden")).choice with | .blocked _ => true | _ => false))]
  r := r ++ [("plan: an unreadable PV or an unbound claim -> not keep; the reseed conditions decide",
              !isKeep (plan [nd "w2" "a"] [{ vr pvi with pv := .error "x" }])
              && !isKeep (plan [nd "w2" "a"] [{ vr pvi with volumeName := "" }]))]
  r := r ++ [("plan: reseed nodes follow the StorageClass's allowedTopologies",
              let sc := { provisioner := "example.csi/disk", allowedTopologies := zoneAff "c" : ScInfo }
              let ns := [cordonedNd "w1" "a", nd "w2" "b", nd "w4" "c"]
              let p := plan ns [{ vr (zpv "a") with sc := .ok sc }]
              isReseed p && p.choice.nodes == ["w4"]
              && !isReseed (plan [cordonedNd "w1" "a", nd "w2" "b"] [{ vr (zpv "a") with sc := .ok sc }]))]
  -- node filters (a keep on a volume without affinity: only the node filters decide)
  let one := fun (n : NodeFact) (pod : PodFact) (placed : List PodFact) => keepNodes (plan [cordonedNd "w1" "a", n] [vr pvi] pod placed)
  r := r ++ [("plan: a node that is not Ready, cordoned, or tainted NoSchedule / NoExecute is not a candidate; a tolerated taint is",
              (one { nd "w2" "a" with ready := false } mpod []).isEmpty
              && (one (cordonedNd "w2" "a") mpod []).isEmpty
              && (one { nd "w2" "a" with taints := [{ key := "d", effect := "NoSchedule" }] } mpod []).isEmpty
              && (one { nd "w2" "a" with taints := [{ key := "d", effect := "NoExecute" }] } mpod []).isEmpty
              && (one { nd "w2" "a" with taints := [{ key := "d", effect := "PreferNoSchedule" }] } mpod []) == ["w2"]
              && (one { nd "w2" "a" with taints := [{ key := "d", value := "x", effect := "NoSchedule" }] }
                    { mpod with tolerations := [{ key := "d", value := "x", effect := "NoSchedule" }] } []) == ["w2"]
              && (one { nd "w2" "a" with taints := [{ key := "d", value := "x", effect := "NoSchedule" }] }
                    { mpod with tolerations := [{ key := "d", value := "y", effect := "NoSchedule" }] } []).isEmpty
              && (one { nd "w2" "a" with taints := [{ key := "d", effect := "NoSchedule" }] }
                    { mpod with tolerations := [{ op := "Exists" }] } []) == ["w2"])]
  r := r ++ [("plan: the pod's nodeSelector and required nodeAffinity must match the node",
              (one (nd "w2" "a") { mpod with nodeSelector := [("disk", "ssd")] } []).isEmpty
              && (one { nd "w2" "a" with labels := [("disk", "ssd")] } { mpod with nodeSelector := [("disk", "ssd")] } []) == ["w2"]
              && (one (nd "w2" "a") { mpod with affinity := zoneAff "b" } []).isEmpty
              && (one (nd "w2" "a") { mpod with affinity := zoneAff "a" } []) == ["w2"]
              && (one (nd "w2" "a") { mpod with affinity := [[{ key := "metadata.name", op := "In", values := ["w2"], field := true }]] } []) == ["w2"])]
  r := r ++ [("plan: the requests must fit allocatable minus the pods already placed (cpu, memory, pod count)",
              let other := { mpod with name := "o", node := "w2", cpuM := 3600, memB := GiB }
              (one (nd "w2" "a") mpod [other]).isEmpty
              && (one (nd "w2" "a") mpod [{ other with cpuM := 3500 }]) == ["w2"]
              && (one (nd "w2" "a") mpod [{ other with cpuM := 100, memB := 7 * GiB + GiB / 2 }]).isEmpty
              && (one { nd "w2" "a" with pods := 1 } mpod [{ other with cpuM := 1, memB := 1 }]).isEmpty
              && (one (nd "w2" "a") mpod [{ other with cpuM := 4000, done := true }]) == ["w2"]
              && (one (nd "w2" "a") mpod [{ other with cpuM := 3600, node := "w9" }]) == ["w2"])]
  r := r ++ [("plan: required podAntiAffinity: a node whose topology already holds a matching pod is excluded",
              let anti : AntiTerm := { selector := some [{ key := "app", op := "In", values := ["flare"] }], topologyKey := "kubernetes.io/hostname" }
              let peer := { mpod with name := "c-nodes-1", node := "w2", cpuM := 1, memB := 1 }
              (one (nd "w2" "a") { mpod with anti := [anti] } [peer]).isEmpty
              && (one (nd "w2" "a") { mpod with anti := [anti] } [{ peer with node := "w3" }]) == ["w2"]
              && (one (nd "w2" "a") { mpod with anti := [anti] } [{ peer with labels := [("app", "other")] }]) == ["w2"]
              && (one (nd "w2" "a") { mpod with anti := [anti] } [{ peer with «namespace» := "other" }]) == ["w2"])]
  -- ── next: the plan decides ─────────────────────────────────────────
  let others := [copy "a" "w2", copy "b" "w3"]
  let c0 : Cand := { pod := "c-nodes-0", key := "k0", uid := "u1", node := "w1", role := "slave", partition := 0, others,
                     successor := none, plan := plan [cordonedNd "w1" "a", nd "w3" "a"] [vr (zpv "a")] }
  let l0 : Ledger := {}
  r := r ++ [("next: keep -> a keep move that records the reseed fallback (alt), no reseed record, the nodes in the reason",
              match (next cfg l0 ["w1"] [c0] 1).1 with
              | .start m => m.volume == "keep" && m.rs.isNone && m.alt.isSome && mentions m.reason "w3"
              | .idle => false)]
  r := r ++ [("next: reseed -> a reseed move with the plan recorded",
              match (next cfg l0 ["w1"] [{ c0 with plan := plan nodesAB [vr (zpv "a")] }] 1).1 with
              | .start m => m.volume == "reseed" && (m.rs.map (·.phase)) == some RPhase.verify && (m.rs.map (·.pvUid)) == some "pu1" && m.alt.isNone
              | .idle => false)]
  r := r ++ [("next: blocked -> nothing starts (no proxy, no deleted pod), the pod is reported with the reason",
              let bad := { c0 with plan := plan nodesAB [vr { zpv "a" with reclaim := "Retain" }] }
              match next cfg l0 ["w1"] [bad] 1 with
              | (.idle, bl) => bl.length == 1 && mentions bl.head!.reason "nothing is changed" && mentions bl.head!.reason "keep:"
              | _ => false)]
  r := r ++ [("next: the blocked pod starts by itself once a node appears (same candidate, a new plan)",
              let bad := { c0 with plan := plan nodesAB [vr (zpv "a")] |> fun p => { p with choice := .blocked "no node" } }
              (match (next cfg l0 ["w1"] [bad] 1).1 with | .idle => true | _ => false)
              && (match (next cfg l0 ["w1"] [c0] 1).1 with | .start _ => true | _ => false))]
  r := r ++ [("next: no claim (tmpfs) moves like keep with no alt",
              match (next cfg l0 ["w1"] [{ c0 with plan := {} }] 1).1 with
              | .start m => m.rs.isNone && m.alt.isNone && m.volume == "keep"
              | .idle => false)]
  -- minCopies N-1 pinned (design tests): N counts the moving copy
  r := r ++ [("volume: minCopies 3, this + 2 real: starts; this + 1: refused; minCopies 2 with 1 other: starts",
              (startBlock cfg "slave" ["w1"] [copy "a" "w2", copy "b" "w3"]).isNone
              && (startBlock cfg "slave" ["w1"] [copy "a" "w2"]).isSome
              && (startBlock { cfg with minCopies := 2 } "slave" ["w1"] [copy "a" "w2"]).isNone)]
  -- ── keep -> reseed switch ──────────────────────────────────────────
  let sw0 := step cfg kmv { obs 1000 (some unp) with rs := ro }
  r := r ++ [("switch: the recreated pod becomes Unschedulable -> the time is recorded, nothing else changes",
              sw0.1.unschedMs == 1000 && phaseOf sw0 == .resyncing && actOf sw0 == .none)]
  let kw : Move := { kmv with unschedMs := 1000 }
  r := r ++ [("switch: Unschedulable for less than 60 s -> waits (even if a reseed has nodes)",
              (step cfg kw { obs 60999 (some unp) with rs := ro, altNodes := some 2 }).1 == kw)]
  let sw1 := step cfg kw { obs 61000 (some unp) with rs := ro (gen := 9), altNodes := some 2 }
  r := r ++ [("switch: Unschedulable for 60 s and a reseed has a node -> reseeding at S1 (retainOld), switched, volume reseed, gen recorded; the old PV is kept until S6",
              phaseOf sw1 == .reseeding && rphaseOf sw1 == some RPhase.retainOld && sw1.1.rs.any (fun x => x.switched && x.gen == 9)
              && sw1.1.volume == "reseed" && sw1.1.alt.isNone && actOf sw1 == .none && !sw1.1.stuck)]
  r := r ++ [("switch: the switch time is configurable (unschedSwitchMs)",
              phaseOf (step { cfg with unschedSwitchMs := 5000 } kw { obs 6000 (some unp) with rs := ro, altNodes := some 1 }) == .reseeding)]
  r := r ++ [("switch: a reseed with no node either, or not read, or no fallback -> no switch; the reason says why, the resync deadline still makes it STUCK",
              let a := step cfg kw { obs 61000 (some unp) with rs := ro, altNodes := some 0 }
              let b := step cfg kw { obs 61000 (some unp) with rs := ro }
              let c := step cfg { kw with alt := none } { obs 61000 (some unp) with rs := ro }
              phaseOf a == .resyncing && mentions a.1.reason "no node either"
              && phaseOf b == .resyncing && phaseOf c == .resyncing && mentions c.1.reason "cannot be reseeded"
              && (step cfg { kw with alt := none } { obs (cfg.resyncTimeoutMs + 1) (some unp) with rs := ro }).1.stuck
              && (step cfg kw { obs (cfg.resyncTimeoutMs + 1) (some unp) with rs := ro, altNodes := some 0 }).1.stuck)]
  r := r ++ [("switch: the pod got a node -> the Unschedulable time is cleared; a stuck keep move never switches",
              (step cfg kw { obs 5000 (some { unp with unschedulable := false }) with rs := ro }).1.unschedMs == 0
              && phaseOf (step cfg { kw with stuck := true } { obs 61000 (some unp) with rs := ro, altNodes := some 2 }) == .resyncing)]
  let sv1 : Move := { rmv .retainOld with podUid := "u1", rs := some { rsv with phase := .retainOld, switched := true, switchPodUid := "u2" } }
  r := r ++ [("switch S1: the Unschedulable pod holds the name, the PV is Delete -> retainOld (the old pod u1 is long gone)",
              actOf (step cfg sv1 (robs 62000 (some unp) (ro))) == .reseed .retainOld
              && actOf (step cfg sv1 (robs 62000 none (ro))) == .reseed .retainOld)]
  r := r ++ [("switch S1: the pod got a node meanwhile and the volume is untouched -> back to keep (resyncing), the fallback kept",
              let s := step cfg sv1 (robs 62000 (some { unp with unschedulable := false }) (ro))
              phaseOf s == .resyncing && s.1.rs.isNone && s.1.volume == "keep" && s.1.alt.isSome && actOf s == .none)]
  r := r ++ [("switch S1/S2: a pod that runs while the PV is already Retain -> held, the claim is not deleted",
              let run := some { unp with unschedulable := false }
              held (step cfg sv1 (robs 62000 run retained))
              && held (step cfg { sv1 with rs := some { rsv with phase := .deleteClaim, switched := true, switchPodUid := "u2" } } (robs 62000 run retained)))]
  r := r ++ [("switch S2: PV Retain (fresh), N-1 real copies, the Unschedulable pod -> the claim is deleted",
              actOf (step cfg { sv1 with rs := some { rsv with phase := .deleteClaim, switched := true, switchPodUid := "u2" } } (robs 62000 (some unp) retained)) == .reseed .deleteClaim)]
  r := r ++ [("switch S3/S4: the pod on the claim is not the recorded one -> straight to S4, where it is deleted by its uid while the claim is Terminating",
              rphaseOf (step cfg { sv1 with rs := some { rsv with phase := .deletePod, switched := true, switchPodUid := "u2" } } (robs 62000 (some unp) retained)) == some RPhase.awaitNewClaim
              && actOf (step cfg { sv1 with rs := some { rsv with phase := .awaitNewClaim, switched := true, switchPodUid := "u2" } } (robs 62000 (some unp) oldTermObs)) == .reseed (.deleteStrayPod "u2"))]
  r := r ++ [("switch (CAS): the switch records the uid of the Unschedulable pod it was decided on; another pod (new uid) holding the name later never lets S1/S2 act",
              sw1.1.rs.any (fun x => x.switchPodUid == "u2")
              && held (step cfg sv1 (robs 62000 (some { unp with uid := "u9" }) retained))
              && held (step cfg { sv1 with rs := some { rsv with phase := .deleteClaim, switched := true, switchPodUid := "u2" } }
                        (robs 62000 (some { unp with uid := "u9" }) retained))
              && actOf (step cfg { sv1 with rs := some { rsv with phase := .deleteClaim, switched := true, switchPodUid := "u2" } }
                        (robs 62000 (some { unp with uid := "u9" }) retained)) == .none)]
  r := r ++ [("switch: the record (alt, unschedMs, switched) survives the JSON ledger",
              (match Move.fromJson? kw.toJson with | some m2 => m2 == kw | none => false)
              && (match Move.fromJson? sv1.toJson with | some m2 => m2 == sv1 | none => false))]
  -- ── unserved -> reseeding (never released) ─────────────────────────
  let un : Move := { rmv .verify with phase := .unserved, phaseMs := 4000 }
  let drained := { obs 5000 (some oldPod) with inEndpoints := some false, quietMs := some 10000, currConnections := some 0,
                                               ownProxy := some true, rs := ro }
  let s0 := step rcfg un drained
  r := r ++ [("reseed: unserved with the drain proven -> reseeding S0 (not released: the guard never lets the eviction through)",
              phaseOf s0 == .reseeding && rphaseOf s0 == some RPhase.verify && s0.1.rs.any (·.gen == 7) && s0.1.releasedMs == 5000)]
  r := r ++ [("reseed: a reseeding move's eviction stays held in every step",
              [RPhase.verify, .retainOld, .deleteClaim, .deletePod, .awaitNewClaim, .resync, .releaseOld].all fun p =>
                match guard { moves := [rmv p] } ["w1"] "c-nodes-0" "u1" "w1" false (some FlareRole.Proxy) with
                | .hold _ => true | _ => false)]
  r := r ++ [("reseed: S0 keeps the pod's key held out of assignment until the new pod is resyncing",
              ({ moves := [rmv .verify] } : Ledger).heldKeys == ["k0"] && ({ moves := [rmv .deletePod] } : Ledger).heldKeys == ["k0"]
              && ({ moves := [rmv .awaitNewClaim] } : Ledger).heldKeys == ["k0"]
              && ({ moves := [rmv .resync] } : Ledger).heldKeys.isEmpty && ({ moves := [rmv .releaseOld] } : Ledger).heldKeys.isEmpty)]
  -- ── S0 verify ──────────────────────────────────────────────────────
  let v0 := rmv .verify
  let s0ok := step rcfg v0 (robs 6000 (some oldPod) (ro))
  r := r ++ [("reseed S0: N-1 real copies, uids and policy as recorded -> S1, the count recorded, nothing acted yet",
              rphaseOf s0ok == some RPhase.retainOld && s0ok.1.rs.any (·.copies == 2) && actOf s0ok == .none)]
  r := r ++ [("reseed S0: N-1 not met (1 of 2 needed) -> held, nothing changed, no action",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := some 1)))) && rphaseOf (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := some 1)))) == some RPhase.verify)]
  r := r ++ [("reseed S0: copies that cannot be counted, an unreadable claim or volume -> held",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := none))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (claim := none))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := none)))))]
  r := r ++ [("reseed S0: a claim or PV with another uid, a PV that is no longer Delete -> held",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (claim := some (some (cview (uid := "cu9")))))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := some (some (pview (uid := "pu9")))))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Retain"))))))))]
  r := r ++ [("reseed S0: uncordon cancels (nothing of the volume was touched); the move is cancellable only in S0",
              phaseOf (step rcfg v0 (robs 6000 (some oldPod) (ro)) |> fun _ => step rcfg v0 { robs 6000 (some oldPod) (ro) with nodeCordoned := false }) == .cancelled
              && v0.cancellable && !(rmv .retainOld).cancellable && !(rmv .resync).cancellable)]
  r := r ++ [("reseed S1+: an uncordon does not stop the move (the volume is already changing)",
              phaseOf (step rcfg (rmv .retainOld) { robs 6000 (some oldPod) (ro) with nodeCordoned := false }) == .reseeding)]
  -- ── S1 retainOld ───────────────────────────────────────────────────
  let v1 := rmv .retainOld
  let s1 := step rcfg v1 (robs 6000 (some oldPod) (ro))
  r := r ++ [("reseed S1: the PV is Delete -> action retainOld (same generation: already recorded)", actOf s1 == .reseed .retainOld && s1.1 == v1)]
  let s1g := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
  r := r ++ [("reseed S1: under a NEW leader generation the step is recorded (gen 8) before the action",
              actOf s1g == .reseed .retainOld && s1g.1.rs.any (·.gen == 8) && s1g.1 != v1)]
  r := r ++ [("reseed S1: the PV already Retain -> S2 (idempotent after a restart)",
              rphaseOf (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Retain"))))))) == some RPhase.deleteClaim)]
  r := r ++ [("reseed S1: a PV with another uid, a claim with another uid, an unreadable PV -> held, no action",
              held (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := some (some (pview (uid := "pu9")))))))
              && held (step rcfg v1 (robs 6000 (some oldPod) (ro (claim := some (some (cview (uid := "cu9")))))))
              && held (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := none)))))]
  -- ── S2 deleteClaim ─────────────────────────────────────────────────
  let v2 := rmv .deleteClaim
  r := r ++ [("reseed S2: old PV Retain (read fresh) and N-1 -> action deleteClaim",
              actOf (step rcfg v2 (robs 6000 (some oldPod) retained)) == .reseed .deleteClaim)]
  r := r ++ [("reseed S2 (reviewer): the old PV is NOT Retain -> the claim is not deleted, held",
              held (step rcfg v2 (robs 6000 (some oldPod) (ro)))
              && held (step rcfg v2 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Recycle")))))))
              && held (step rcfg v2 (robs 6000 (some oldPod) (ro (pv := none))))
              && held (step rcfg v2 (robs 6000 (some oldPod) { retained with pv := some none })))]
  r := r ++ [("reseed S2: N-1 fails right before the delete (1 of 2) or cannot be counted -> the claim is not deleted",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with copies := some 1 }))
              && held (step rcfg v2 (robs 6000 (some oldPod) { retained with copies := none })))]
  r := r ++ [("reseed S2: UID mismatch — a claim with another uid is there first -> held, not deleted",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some (some (cview (uid := "cu9"))) })))]
  r := r ++ [("reseed S2: another pod holds the name (uid mismatch) -> the claim is not deleted",
              held (step rcfg v2 (robs 6000 (some (pod "u9" .Proxy false)) retained))
              && held (step rcfg v2 (robs 6000 none retained)))]
  r := r ++ [("reseed S2: the claim is already Terminating or gone -> S3 (a restart after the delete)",
              rphaseOf (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some (some (cview (term := true))) })) == some RPhase.deletePod
              && rphaseOf (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some none })) == some RPhase.deletePod)]
  r := r ++ [("reseed S2: claim and PV both gone -> held (nothing more is done)",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some none, pv := some none })))]
  r := r ++ [("reseed S2: unreadable claim -> not deleted", held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := none })))]
  -- ── S3 deletePod ───────────────────────────────────────────────────
  let v3 := rmv .deletePod
  r := r ++ [("reseed S3: the recorded pod is there -> action deletePod (uid precondition by Main)",
              actOf (step rcfg v3 (robs 6000 (some oldPod) retained)) == .reseed .deletePod)]
  r := r ++ [("reseed S3: the pod is Terminating -> wait; gone or another uid -> S4",
              actOf (step rcfg v3 (robs 6000 (some { oldPod with terminating := true }) retained)) == .none
              && rphaseOf (step rcfg v3 (robs 6000 none retained)) == some RPhase.awaitNewClaim
              && rphaseOf (step rcfg v3 (robs 6000 (some (pod "u2" .Proxy false)) retained)) == some RPhase.awaitNewClaim)]
  -- ── S4 awaitNewClaim ───────────────────────────────────────────────
  let v4 := rmv .awaitNewClaim
  let oldTerm := oldTermObs
  let stray := { pod "u2" .Proxy false with ready := false }
  r := r ++ [("reseed S4: a pod made on the Terminating old claim (another uid, not Ready) is deleted by its uid",
              actOf (step rcfg v4 (robs 6000 (some stray) oldTerm)) == .reseed (.deleteStrayPod "u2"))]
  r := r ++ [("reseed S4: the old pod itself still going, or no pod yet -> wait",
              actOf (step rcfg v4 (robs 6000 (some { oldPod with terminating := true }) oldTerm)) == .none
              && actOf (step rcfg v4 (robs 6000 none oldTerm)) == .none)]
  let newClaim := ro (claim := some (some (cview (uid := "cu2") (vol := "pv-new"))))
  r := r ++ [("reseed S4: a new claim (another uid, another volume) and a new pod -> S5, the new claim recorded",
              let s := step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) newClaim)
              rphaseOf s == some RPhase.resync && s.1.rs.any (fun x => x.newClaimUid == "cu2" && x.newPv == "pv-new"))]
  r := r ++ [("reseed S4: a new claim without a new pod, an unbound one, or no claim yet -> wait",
              rphaseOf (step rcfg v4 (robs 6000 none newClaim)) == some RPhase.awaitNewClaim
              && actOf (step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) (ro (claim := some (some (cview (uid := "cu2") (vol := ""))))))) == .none
              && rphaseOf (step rcfg v4 (robs 6000 none (ro (claim := some none)))) == some RPhase.awaitNewClaim)]
  r := r ++ [("reseed S4: a new claim bound to the OLD volume -> held (stopped; the old volume stays Retain)",
              held (step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) (ro (claim := some (some (cview (uid := "cu2") (vol := "pv-old"))))))))]
  -- ── S5 resync ──────────────────────────────────────────────────────
  let v5 := rmv .resync
  let np := fun (role : FlareRole) (active synced : Bool) => { pod "u2" role false with active, synced }
  r := r ++ [("reseed S5: Active, Ready, synced replica -> the serving label comes back; not synced -> wait",
              actOf (step rcfg v5 (robs 7000 (some (np .Slave true true)) (ro))) == .restoreServing
              && actOf (step rcfg v5 (robs 7000 (some (np .Slave true false)) (ro))) == .none
              && actOf (step rcfg v5 (robs 7000 (some (np .Proxy true true)) (ro))) == .none)]
  r := r ++ [("reseed S5: the new pod serves -> S6; never on a terminating pod",
              rphaseOf (step rcfg v5 (robs 7000 (some { np .Slave true true with serving := true }) (ro))) == some RPhase.releaseOld
              && actOf (step rcfg v5 (robs 7000 (some { np .Slave true true with terminating := true }) (ro))) == .none)]
  -- ── S6 releaseOld ──────────────────────────────────────────────────
  let v6 := rmv .releaseOld
  let kept := ro (copies := some 2) (pv := some (some (pview (reclaim := "Retain"))))
  r := r ++ [("reseed S6: N-1 real copies (the new one counts) and PV Retain -> action restoreDelete",
              actOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) kept)) == .reseed .restoreDelete)]
  r := r ++ [("reseed S6: N-1 fails (1 of 2) or cannot be counted -> the old PV stays Retain, held (FlareReseedOldVolumeKept), no action",
              held (step rcfg v6 (robs 8000 (some (np .Slave true true)) { kept with copies := some 1 }))
              && held (step rcfg v6 (robs 8000 (some (np .Slave true true)) { kept with copies := none })))]
  r := r ++ [("reseed S6 (reviewer): done only after the PV is back to Delete AND gone / being removed",
              let back := ro (pv := some (some (pview (reclaim := "Delete"))))
              phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) back)) == .reseeding
              && actOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) back)) == .none
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some (some (pview (reclaim := "Delete") (deleting := true))))))) == .done
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some none)))) == .done
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) kept)) != .done)]
  r := r ++ [("reseed S6: a PV with another uid, an unreadable PV -> not done",
              held (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some (some (pview (uid := "pu9")))))))
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := none)))) == .reseeding)]
  -- ── deadlines ──────────────────────────────────────────────────────
  let late := step rcfg { rmv .awaitNewClaim with phaseMs := 0 } (robs (rcfg.resyncTimeoutMs + 1) none (ro (claim := some none)))
  r := r ++ [("reseed S4: the new claim / pod never comes -> STUCK after resyncTimeoutSeconds (phase kept, the old PV stays Retain)",
              late.1.stuck && phaseOf late == .reseeding && rphaseOf late == some RPhase.awaitNewClaim
              && ({ moves := [late.1] } : Ledger).active.isNone)]
  let lateHold := step rcfg v0 (robs (rcfg.unservedTimeoutMs + 1) (some oldPod) (ro (copies := some 0)))
  r := r ++ [("reseed S0: held past the deadline -> STUCK; a stuck S0 never advances, even when the copies are back",
              lateHold.1.stuck && actOf lateHold == .none
              && rphaseOf (step rcfg lateHold.1 (robs (rcfg.unservedTimeoutMs + 9) (some oldPod) (ro))) == some RPhase.verify)]
  -- ── restart from each recorded step ────────────────────────────────
  let phases := [RPhase.verify, .retainOld, .deleteClaim, .deletePod, .awaitNewClaim, .resync, .releaseOld]
  r := r ++ [("reseed: every recorded step survives the JSON record (operator restart) and steps the same",
              phases.all fun p =>
                let m := { rmv p with held := true, reason := "x" }
                match Move.fromJson? m.toJson with
                | some m2 => m2 == m && (step rcfg m2 (robs 6000 (some oldPod) retained)).2 == (step rcfg m (robs 6000 (some oldPod) retained)).2
                | none => false)]
  r := r ++ [("reseed: the ledger with a reseed move round-trips; a corrupt step record fails the whole read",
              (match Ledger.fromJson? ({ seq := 1, moves := [rmv .deleteClaim] } : Ledger).toJson with
               | some l => l == { seq := 1, moves := [rmv .deleteClaim] }
               | none => false)
              && (match (Lean.Json.parse "{\"moves\":[{\"id\":\"a\",\"node\":\"n\",\"pod\":\"p\",\"phase\":\"reseeding\",\"reseed\":{\"phase\":\"bogus\"}}]}") with
                  | .ok j => (Ledger.fromJson? j).isNone
                  | .error _ => false))]
  r := r ++ [("reseed: a failed save leaves the old record; stepping it again gives the same step (nothing was advanced)",
              let a := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
              let b := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
              a.1 == b.1 && a.2 == b.2 && a.1 != v1)]
  r := r ++ [("reseed: the move without its step record does nothing",
              let m := { rmv .verify with rs := none }
              actOf (step rcfg m (robs 6000 (some oldPod) (ro))) == .none && (step rcfg m (robs 6000 (some oldPod) (ro))).1.held)]
  -- ── Kubernetes quantities, effective requests (fail closed) ─────────
  let q := fun (x : String) (sc : Nat) => parseQty x sc
  r := r ++ [("quantity: binary suffixes Ki Mi Gi Ti Pi Ei",
              q "1Ki" 1 == some 1024 && q "1Mi" 1 == some (2 ^ 20) && q "1Gi" 1 == some (2 ^ 30) && q "1Ti" 1 == some (2 ^ 40)
              && q "1Pi" 1 == some (2 ^ 50) && q "1Ei" 1 == some (2 ^ 60) && q "10Ki" 1 == some 10240)]
  r := r ++ [("quantity: decimal suffixes k M G T P E (and E is a suffix, not an exponent)",
              q "1k" 1 == some 1000 && q "1M" 1 == some (10 ^ 6) && q "1G" 1 == some (10 ^ 9) && q "1T" 1 == some (10 ^ 12)
              && q "1P" 1 == some (10 ^ 15) && q "1E" 1 == some (10 ^ 18) && q "2k" 1000 == some 2000000)]
  r := r ++ [("quantity: milli / micro / nano round up (500m cpu, 1u and 1n are 1 milli)",
              q "m" 1000 == none && q "500m" 1 == some 1 && q "1500m" 1000 == some 1500 && q "1u" 1000 == some 1
              && q "1n" 1000 == some 1 && q "2500u" 1000 == some 3 && q "1000000u" 1 == some 1 && q "1500m" 1 == some 2)]
  r := r ++ [("quantity: exponent forms 1e3, 1E3, 12e-1, 1e+2, 2.5e2, 0e5",
              q "1e3" 1 == some 1000 && q "1E3" 1 == some 1000 && q "12e-1" 1 == some 2 && q "1e+2" 1 == some 100
              && q "2.5e2" 1 == some 250 && q "0e5" 1 == some 0 && q "1e3" 1000 == some 1000000 && q "129e6" 1 == some 129000000)]
  r := r ++ [("quantity: decimals and signs (0.5, .5, 5., 1.25Gi, +2, 0)",
              q "0.5" 1000 == some 500 && q ".5" 1000 == some 500 && q "5." 1 == some 5 && q "1.25Gi" 1 == some (5 * 2 ^ 28)
              && q "+2" 1000 == some 2000 && q "0" 1 == some 0 && q "0.0001" 1000 == some 1)]
  r := r ++ [("quantity: invalid values are unknown, never 0 (empty, white space, -1, ., 1..2, 1.2.3, 1Gi2, 1ki, 1mi, 1e, 1e+, 1e999, 1 Gi, x, Gi, 1_0)",
              ["", " 1", "1 ", "-1", ".", "1..2", "1.2.3", "1Gi2", "1ki", "1mi", "1e", "1e+", "1e999", "1 Gi", "x", "Gi", "1_0", "+", "--1", "1K"].all
                fun x => (q x 1).isNone)]
  let podJ := fun (spec : String) =>
    PodFact.ofJson ((Lean.Json.parse ("{\"metadata\":{\"name\":\"p\"},\"spec\":" ++ spec ++ "}")).toOption.getD Lean.Json.null)
  let ct := fun (cpu mem : String) => "{\"resources\":{\"requests\":{\"cpu\":\"" ++ cpu ++ "\",\"memory\":\"" ++ mem ++ "\"}}}"
  let sc := fun (cpu mem : String) => "{\"restartPolicy\":\"Always\",\"resources\":{\"requests\":{\"cpu\":\"" ++ cpu ++ "\",\"memory\":\"" ++ mem ++ "\"}}}"
  let f1 := podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "," ++ ct "250m" "1e9" ++ "]}")
  r := r ++ [("requests: containers are summed (exponent memory counted, not zero)",
              f1.reqUnknown.isEmpty && f1.cpuM == 1250 && f1.memB == GiB + 1000000000)]
  let f2 := podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "],\"initContainers\":[" ++ ct "4" "512Mi" ++ "," ++ ct "2" "4Gi" ++ "]}")
  r := r ++ [("requests: a regular init container larger than the containers sets the pod's request (max per resource)",
              f2.reqUnknown.isEmpty && f2.cpuM == 4000 && f2.memB == 4 * GiB)]
  let f3 := podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "],\"initContainers\":[" ++ sc "500m" "256Mi" ++ "," ++ ct "2" "100Mi" ++ "]}")
  r := r ++ [("requests: a sidecar init container (restartPolicy Always) is added to the sum and to the later init containers",
              -- steady: 1 + 0.5 = 1.5 cpu, 1Gi + 256Mi; init: 2 + 0.5 = 2.5 cpu (peak), 100Mi + 256Mi
              f3.reqUnknown.isEmpty && f3.cpuM == 2500 && f3.memB == GiB + 256 * 1048576)]
  let f4 := podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "],\"initContainers\":[" ++ ct "3" "100Mi" ++ "," ++ sc "500m" "2Gi" ++ "]}")
  r := r ++ [("requests: an init container before the sidecar does not carry it; the sidecar still counts in the steady sum",
              f4.reqUnknown.isEmpty && f4.cpuM == 3000 && f4.memB == 3 * GiB)]
  let f5 := podJ ("{\"overhead\":{\"cpu\":\"250m\",\"memory\":\"120Mi\"},\"containers\":[" ++ ct "1" "1Gi" ++ "]}")
  r := r ++ [("requests: spec.overhead is added", f5.reqUnknown.isEmpty && f5.cpuM == 1250 && f5.memB == GiB + 120 * 1048576)]
  r := r ++ [("requests: no requests at all is a real 0 (best effort), not unknown",
              let f := podJ "{\"containers\":[{\"name\":\"a\"}]}"
              f.reqUnknown.isEmpty && f.cpuM == 0 && f.memB == 0)]
  r := r ++ [("requests: an invalid quantity (container, init container, overhead) makes the pod unknown",
              !(podJ ("{\"containers\":[" ++ ct "1" "1Gix" ++ "]}")).reqUnknown.isEmpty
              && !(podJ ("{\"containers\":[" ++ ct "oops" "1Gi" ++ "]}")).reqUnknown.isEmpty
              && !(podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "],\"initContainers\":[" ++ ct "-1" "1Gi" ++ "]}")).reqUnknown.isEmpty
              && !(podJ ("{\"overhead\":{\"cpu\":\"x\"},\"containers\":[" ++ ct "1" "1Gi" ++ "]}")).reqUnknown.isEmpty)]
  r := r ++ [("requests: forms that are not modelled are refused (init restartPolicy other than Always, spec.resources)",
              !(podJ ("{\"containers\":[" ++ ct "1" "1Gi" ++ "],\"initContainers\":[{\"restartPolicy\":\"Never\"}]}")).reqUnknown.isEmpty
              && !(podJ ("{\"resources\":{\"requests\":{\"cpu\":\"1\"}},\"containers\":[" ++ ct "1" "1Gi" ++ "]}")).reqUnknown.isEmpty)]
  -- the plan and the nodes with unknown requests
  let nodeJa := fun (alloc : String) =>
    NodeFact.ofJson ((Lean.Json.parse ("{\"metadata\":{\"name\":\"w9\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}],\"allocatable\":{" ++ alloc ++ "}}}")).toOption.getD Lean.Json.null)
  let nodeJ := fun (cpu mem : String) =>
    nodeJa ("\"cpu\":\"" ++ cpu ++ "\",\"memory\":\"" ++ mem ++ "\",\"pods\":\"110\"")
  r := r ++ [("nodes: allocatable in any valid form is read; an invalid one is unknown and the node is rejected",
              let n := nodeJ "4" "16e9"
              let bad := nodeJ "4" "lots"
              n.allocUnknown.isEmpty && n.cpuM == 4000 && n.memB == 16000000000
              && !bad.allocUnknown.isEmpty && (nodeReject [bad] ({ name := "x" } : PodFact) [] bad).isSome)]
  r := r ++ [("nodes: a missing, null or invalid pods allocatable is unknown (maxPods is a kubelet setting, no default) and the node is rejected",
              let cm := "\"cpu\":\"4\",\"memory\":\"16Gi\""
              let ok := nodeJa (cm ++ ",\"pods\":\"30\"")
              let unk := [nodeJa cm, nodeJa (cm ++ ",\"pods\":null"), nodeJa (cm ++ ",\"pods\":\"many\""),
                          nodeJa (cm ++ ",\"pods\":\"-1\""), nodeJa (cm ++ ",\"pods\":30")]
              ok.allocUnknown.isEmpty && ok.pods == 30
              && unk.all fun n => !n.allocUnknown.isEmpty && (nodeReject [n] ({ name := "x" } : PodFact) [] n).isSome)]
  let nodeA : NodeFact := { name := "n1", cpuM := 4000, memB := 8 * GiB }
  let podA : PodFact := { name := "x", «namespace» := "ns", cpuM := 1000, memB := GiB }
  let hog := podJ ("{\"nodeName\":\"n1\",\"containers\":[" ++ ct "1" "9Gx" ++ "]}")
  let hogOnN1 := { hog with node := "n1" }
  r := r ++ [("plan: a placed pod whose requests are unknown excludes its node (not counted as 0)",
              (nodeReject [nodeA] podA [] nodeA).isNone && (nodeReject [nodeA] podA [hogOnN1] nodeA).isSome)]
  let unkPod : PodFact := { podA with reqUnknown := "bad" }
  let vrOk : VolRead := { claim := "c", uid := "cu", scName := "fast", volumeName := "pv", pv := .ok { name := "pv", uid := "pu", reclaim := "Delete", provisionedBy := "example.csi/disk" }, sc := .ok { provisioner := "example.csi/disk" } }
  r := r ++ [("plan: the pod's own unknown requests make a claim-carrying plan blocked, with the reason (nothing is changed)",
              match (planMove [nodeA] unkPod [] (.ok [vrOk])).choice with
              | .blocked w => decide ((w.splitOn "cannot be understood").length > 1)
              | _ => false)]
  r := r ++ [("plan: the same pod with understood requests has a place (so the block above is the unknown, not the nodes)",
              match (planMove [nodeA] podA [] (.ok [vrOk])).choice with | .keep _ => true | _ => false)]
  return r

end FlareOperator.UnitTestsNodeMoveVolume

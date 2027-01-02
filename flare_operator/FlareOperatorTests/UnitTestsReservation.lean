/-
  UnitTestsReservation.lean — checks of StateMachine/CordonReservation.lean
  (the capacity reservation of a cordon move; design-cordon-reservation §12.1,
  U1..U12, and the extra attempt-key checks the reviewer asked for at approval).
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.CordonReservation
import FlareOperator.E2E.ProxyMoveEvidence

namespace FlareOperator.UnitTestsReservation

open Lean
open FlareOperator.K8s
open FlareOperator.NodeMove
open FlareOperator.CordonReservation

private def GiB : Nat := 1073741824
private def zk : String := "topology.example/zone"

private def js (s : String) : Json := (Json.parse s).toOption.getD Json.null

private def nd (name zone : String) (cpu : Nat := 4000) (mem : Nat := 8 * GiB) : NodeFact :=
  { name, labels := [(zk, zone), ("kubernetes.io/hostname", name)], cpuM := cpu, memB := mem }

private def mpod : PodFact :=
  { name := "c-nodes-0", «namespace» := "ns", node := "w1", cpuM := 1000, memB := 6 * GiB, labels := [("app", "flare"), ("cluster", "c")] }

/-- a flared pod of another partition on `node` -/
private def fpod (name node : String) : PodFact :=
  { name, «namespace» := "ns", node, cpuM := 1000, memB := 6 * GiB, labels := [("app", "flare"), ("cluster", "c")] }

private def rpodFact (node : String) (forPod : String := "c-nodes-0") : PodFact :=
  { name := "c-rsv-u1-1", «namespace» := "ns", node, cpuM := 1000, memB := 6 * GiB,
    labels := [("app", "flare-reservation"), (labelReservation, "c"), (labelFor, forPod)] }


private def pvi : PvInfo := { name := "pv-a", uid := "pu1", reclaim := "Delete", provisionedBy := "example.csi/disk" }
private def zoneAff (z : String) : List (List Req) := [[{ key := zk, op := "In", values := [z] }]]
private def vr (pv : PvInfo) : VolRead :=
  { claim := "data-c-nodes-0", uid := "cu1", scName := "fast", volumeName := pv.name, pv := .ok pv,
    sc := .ok { provisioner := "example.csi/disk" } }
/-- one claim whose volume follows the pod anywhere (keep) -/
private def plainVols : Except String (List VolRead) := .ok [vr pvi]

private def zoneVols (z : String) (reclaim : String := "Delete") : Except String (List VolRead) :=
  .ok [vr { pvi with reclaim, hasAffinity := true, affinity := zoneAff z }]

/-- the source node cordoned, two others full -/
private def baseNodes : List NodeFact :=
  [{ nd "w1" "a" with unschedulable := true }, nd "w2" "a", nd "w3" "a"]
private def basePlaced : List PodFact := [mpod, fpod "c-nodes-1" "w2", fpod "c-nodes-2" "w3"]

private def isTrigger (c : Capacity) : Bool := c == .trigger

private def cfg : Cfg := { enabled := true }

private def copyOn (key node : String) : CopyFact :=
  { key, nodeName := node, active := true, sameHistory := true, repairOpen := false, dropIncreased := false }

private def cand (pod uid : String) : Cand :=
  { pod, key := s!"{pod}-key", uid, node := "w1", role := "slave", partition := 0,
    others := [copyOn "k5" "w5", copyOn "k6" "w6"],
    successor := none, plan := { choice := .blocked "no node" } }

private def ledger0 : Ledger := {}

private def madeLedger (r : Request) : Ledger := match r with | .made l _ => l | _ => {}
private def madeRsv (r : Request) : Option Reservation := match r with | .made _ x => some x | _ => none
private def isSkipped (r : Request) : Bool := match r with | .skipped _ => true | _ => false
private def isNone (r : Request) : Bool := match r with | .none => true | _ => false

private def robs (now : Nat) : RsvObs := { nowMs := now, gen := 3 }
private def rp (phase : String) (node : String := "") : RsvPod := { uid := "ru1", phase, node }

private def phaseOf (p : Reservation × List RsvAction) : RsvPhase := p.1.phase
private def acts (p : Reservation × List RsvAction) : List RsvAction := p.2
private def hasDelete (as : List RsvAction) : Bool := as.any fun a => match a with | .deletePod _ => true | _ => false
private def hasNotify (as : List RsvAction) (k : String) : Bool := as.any fun a => match a with | .notify k' _ => k' == k | _ => false

private def baseR : Reservation :=
  { id := "rv1-uid-c-no", pod := "c-nodes-0", podUid := "uid-c-nodes-0", node := "w1", attempt := 1, tries := 1,
    podName := "c-rsv-uid-c-no-1", phase := .requested, createdMs := 1000, phaseMs := 1000, deadlineMs := 1000 + 1200000 }

private def srcCur : Option CurPodView := some { uid := "uid-c-nodes-0" }
private def primeCur (node : String := "") (unsched : Bool := false) (age : Nat := 0) (viol : Option String := none) :
    Option CurPodView := some { uid := "uid-new", node, unschedulable := unsched, ageMs := age, violation := viol }

/-- an observation of a record whose flared pod is on its node -/
private def o0 (now : Nat) (rpod : Option RsvPod := none) : RsvObs :=
  { robs now with cur := srcCur, rpod }

-- ── P' and the placement fixtures ─────────────────────────────────────
private def spreadHost (skew : Nat := 1) : Spread :=
  { maxSkew := skew, topologyKey := "kubernetes.io/hostname", hard := true,
    selector := some [{ key := "app", op := "In", values := ["flare"] }] }

private def primeP (sp : List Spread := []) : PodFact :=
  { mpod with spread := sp, node := "" }

private def stsJson (rev : String) (gen obsGen : Nat) (mem : String) (extra : String := "") : Json :=
  js ("{\"metadata\":{\"generation\":" ++ toString gen ++ "},\"status\":{\"updateRevision\":\"" ++ rev ++
      "\",\"observedGeneration\":" ++ toString obsGen ++ "},\"spec\":{\"template\":{\"metadata\":{\"labels\":{\"app\":\"flare\",\"cluster\":\"c\"}}," ++
      "\"spec\":{" ++ extra ++ "\"containers\":[{\"name\":\"flared\",\"resources\":{\"requests\":{\"cpu\":\"1\",\"memory\":\"" ++ mem ++ "\"}}}]}}}}")

private def revTmpl (mem : String) : Json :=
  js ("{\"metadata\":{\"labels\":{\"app\":\"flare\",\"cluster\":\"c\"}},\"spec\":{\"containers\":[{\"name\":\"flared\",\"resources\":{\"requests\":{\"cpu\":\"1\",\"memory\":\"" ++ mem ++ "\"}}}]}}")

private def primeOk (r : Except (String × String) PodFact) : Bool := match r with | .ok _ => true | _ => false
private def primeKind (r : Except (String × String) PodFact) : String := match r with | .error (k, _) => k | _ => ""

def proxyResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- E11 (run with both workers drained): a proxy (ex-master) whose claim is node-local is planned like a data pod
  let localNoAff : PvInfo := { pvi with localOrHost := true, hasAffinity := false }
  let localVols : Except String (List VolRead) := .ok [{ vr localNoAff with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }]
  let proxyPlan := planMove baseNodes mpod basePlaced localVols
  let isBlockedPlan := match proxyPlan.choice with | .blocked _ => true | _ => false
  let proxyCand : Cand := { cand "c-nodes-0" "uid-p" with role := "proxy", others := [], plan := proxyPlan }
  let (pstart, pblocked) := next ({} : Config) ({} : Ledger) ["w1"] [proxyCand] 0
  r := r ++ [("reserve U1: a proxy is planned (needsVolumePlan); an unknown role or a pod not movable is not",
              needsVolumePlan true "proxy" && needsVolumePlan true "master" && needsVolumePlan true "slave"
              && !needsVolumePlan true "" && !needsVolumePlan false "proxy")]
  r := r ++ [("reserve U1: a proxy with a node-local claim is blocked, no move starts (it never ends STUCK)",
              isBlockedPlan && (match pstart with | .start _ => false | _ => true) && pblocked.length == 1)]
  let proxyFree := { proxyCand with plan := { choice := .noVolume } }
  r := r ++ [("reserve U1: a proxy without a claim still starts",
              match (next ({} : Config) ({} : Ledger) ["w1"] [proxyFree] 0).1 with | .start _ => true | _ => false)]
  -- E11 harness evidence (FlareOperator.E2E.ProxyMoveEvidence): the start event of THIS move decides, never a reservation alone
  let ev := FlareOperator.E2E.ProxyMoveEvidence.verdict
  let planned := "moving pod p-0 (proxy) off cordoned node w1: started (reseed; nodes w4), request mv2-abc"
  let unplanned := "moving pod p-0 (proxy) off cordoned node w1: started (keep), request mv2-abc"
  let other := "moving pod p-0 (proxy) off cordoned node w1: started (reseed; nodes w4), request mv1-old"
  r := r ++ [("reserve E11 evidence: a start event with a destination for this move id is planned",
              match ev "p-0" "mv2-abc" [planned] with | .ok true => true | _ => false)]
  r := r ++ [("reserve E11 evidence: a start event with no destination is the unplanned move",
              match ev "p-0" "mv2-abc" [unplanned] with | .ok false => true | _ => false)]
  r := r ++ [("reserve E11 evidence: the start reason already rewritten and only a reservation recorded (no start event of this move) is unobserved, not planned",
              match ev "p-0" "mv2-abc" [] with | .error _ => true | _ => false)]
  r := r ++ [("reserve E11 evidence: a planned start event of ANOTHER move id does not stand for this one",
              match ev "p-0" "mv2-abc" [other] with | .error _ => true | _ => false)]
  r := r ++ [("reserve E11 evidence: a move with no id in the record is unobserved",
              match ev "p-0" "" [planned] with | .error _ => true | _ => false)]
  return r

set_option maxRecDepth 20000 in
def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── U1 capacity-only classification ──────────────────────────────────
  r := r ++ [("reserve U1: the virtual node takes the pod, real nodes lack memory -> trigger",
              isTrigger (capacityOnly baseNodes mpod basePlaced plainVols "w1" 0 0))]
  -- a cordoned node carries node.kubernetes.io/unschedulable:NoSchedule (set by the node lifecycle controller); a new node does not
  let unschedTaint : Taint := { key := "node.kubernetes.io/unschedulable", effect := "NoSchedule" }
  let baseTainted := baseNodes.map fun n => if n.name == "w1" then { n with taints := [unschedTaint] } else n
  r := r ++ [("reserve U1: the cordoned source's unschedulable taint is not copied to the new node -> trigger",
              isTrigger (capacityOnly baseTainted mpod basePlaced plainVols "w1" 0 0))]
  -- E11: a second node is cordoned too (it holds the master); the source's own unschedulable taint, the other cordoned node, one full node
  let twoCordoned := [{ nd "w1" "a" with unschedulable := true, taints := [unschedTaint] },
                      { nd "w2" "a" with unschedulable := true, taints := [unschedTaint] }, nd "w3" "a"]
  r := r ++ [("reserve U1: a second cordoned node does not stop the trigger (E11)",
              isTrigger (capacityOnly twoCordoned mpod basePlaced plainVols "w1" 0 0))]
  let poolTainted := baseNodes.map fun n => if n.name == "w1" then { n with taints := [unschedTaint, { key := "dedicated", effect := "NoSchedule" }] } else n
  r := r ++ [("reserve U1: a pool taint of the source is kept on the new node (the pod does not tolerate it) -> no trigger",
              !isTrigger (capacityOnly poolTainted mpod basePlaced plainVols "w1" 0 0))]
  let notReady := [{ nd "w1" "a" with unschedulable := true }, { nd "w2" "a" with ready := false },
                   { nd "w3" "a" with taints := [{ key := "dedicated", effect := "NoSchedule" }] }]
  r := r ++ [("reserve U1: other nodes only NotReady / tainted -> no trigger",
              !isTrigger (capacityOnly notReady mpod [mpod] plainVols "w1" 0 0))]
  let otherZone := [{ nd "w1" "a" with unschedulable := true }, nd "w2" "b", nd "w3" "b"]
  r := r ++ [("reserve U1: full nodes in another zone than the volume's -> no trigger",
              !isTrigger (capacityOnly otherZone mpod basePlaced (zoneVols "a" (reclaim := "Retain")) "w1" 0 0))]
  r := r ++ [("reserve U1: full nodes in the volume's zone -> trigger",
              isTrigger (capacityOnly baseNodes mpod basePlaced (zoneVols "a") "w1" 0 0))]
  let localPv : PvInfo := { pvi with
        localOrHost := true, hasAffinity := true,
        affinity := [[{ key := "kubernetes.io/hostname", op := "In", values := ["w1"] }]] }
  r := r ++ [("reserve U1: a node-local volume never triggers",
              !isTrigger (capacityOnly baseNodes mpod basePlaced (.ok [{ vr localPv with sc := .ok { provisioner := "kubernetes.io/no-provisioner" } }]) "w1" 0 0))]
  r := r ++ [("reserve U1: unreadable volumes never trigger",
              !isTrigger (capacityOnly baseNodes mpod basePlaced (.error "no permission") "w1" 0 0))]
  r := r ++ [("reserve U1: requests not understood never trigger",
              !isTrigger (capacityOnly baseNodes { mpod with reqUnknown := "bad quantity" } basePlaced (.ok [vr pvi]) "w1" 0 0))]
  r := r ++ [("reserve U1: a node with room means the pod has a place -> no trigger",
              !isTrigger (capacityOnly (baseNodes ++ [nd "w4" "a"]) mpod basePlaced plainVols "w1" 0 0))]
  r := r ++ [("reserve U1: a source node whose daemonsets leave too little for the pod does not trigger",
              !isTrigger (capacityOnly baseNodes mpod basePlaced plainVols "w1" 0 (3 * GiB)))]
  let anti : PodFact := { mpod with anti := [{ selector := some [{ key := "app", op := "In", values := ["flare"] }],
                                                topologyKey := "kubernetes.io/hostname" }] }
  r := r ++ [("reserve U1: required hostname anti-affinity: the virtual node (own hostname) still takes the pod",
              isTrigger (capacityOnly baseNodes anti basePlaced plainVols "w1" 0 0)
              && !(capacityNeededNodes baseNodes anti "w1" 0 0).contains vnodeName)]
  -- the candidate is the one `next` starts next
  let c1 := cand "c-nodes-0" "uid-a"
  let c2 : Cand := { cand "c-nodes-1" "uid-b" with plan := { choice := .keep ["w9"] } }
  r := r ++ [("reserve U1: an earlier candidate that can start (plan ok) goes first and asks for nothing",
              (reservationCandidate {} ledger0 ["w1"] [{ c1 with pod := "a-first", plan := { choice := .keep ["w9"] } }, c2]).isNone)]
  r := r ++ [("reserve U1: the blocked candidate that nothing else blocks is the one",
              (reservationCandidate {} ledger0 ["w1"] [c1]).any (·.pod == "c-nodes-0"))]
  r := r ++ [("reserve U1: a candidate blocked for another reason too (not movable) is not it",
              (reservationCandidate {} ledger0 ["w1"] [{ c1 with movable := false }]).isNone)]
  let active : Move := { id := "mv1", node := "w1", pod := "x", podUid := "ux", key := "kx", role := "slave", phase := .proxied }
  r := r ++ [("reserve U1: no candidate while a move is active",
              (reservationCandidate {} { ledger0 with moves := [active] } ["w1"] [c1]).isNone)]
  -- ── U2 the plan with R excluded for its own pod, included for another ─
  let nodes2 := baseNodes ++ [nd "w9" "a"]
  let placed2 := basePlaced ++ [rpodFact "w9"]
  let own := planMove nodes2 mpod (excludeOwnReservation placed2 "c-nodes-0") plainVols
  let other := planMove nodes2 { mpod with name := "c-nodes-3" } (excludeOwnReservation placed2 "c-nodes-3") plainVols
  r := r ++ [("reserve U2: R excluded for its own pod: the plan offers its node",
              (own.candidates nodes2 mpod (excludeOwnReservation placed2 "c-nodes-0")).contains "w9")]
  r := r ++ [("reserve U2: R included for another candidate: its node is not offered (no double count)",
              !(other.candidates nodes2 { mpod with name := "c-nodes-3" } (excludeOwnReservation placed2 "c-nodes-3")).contains "w9")]
  r := r ++ [("reserve U2: with R counted the own pod is blocked",
              (match (planMove nodes2 mpod placed2 plainVols).choice with | .blocked _ => true | _ => false))]
  -- ── U3 the reservation pod ───────────────────────────────────────────
  let live := js "{\"metadata\":{\"name\":\"c-nodes-0\",\"namespace\":\"ns\",\"labels\":{\"app\":\"flare\",\"cluster\":\"c\"}},\"status\":{\"phase\":\"Running\"},\"spec\":{\"schedulerName\":\"custom\",\"imagePullSecrets\":[{\"name\":\"reg\"}],\"tolerations\":[{\"key\":\"dedicated\",\"operator\":\"Equal\",\"value\":\"pool\",\"effect\":\"NoSchedule\"}],\"nodeSelector\":{\"pool\":\"true\"},\"affinity\":{\"nodeAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"arch\",\"operator\":\"In\",\"values\":[\"amd64\"]}]}]}},\"podAntiAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":[{\"topologyKey\":\"kubernetes.io/hostname\",\"labelSelector\":{\"matchLabels\":{\"app\":\"flare\"}}}]}},\"topologySpreadConstraints\":[{\"maxSkew\":1,\"topologyKey\":\"kubernetes.io/hostname\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"labelSelector\":{\"matchLabels\":{\"app\":\"flare\"}}}],\"volumes\":[{\"name\":\"data\",\"persistentVolumeClaim\":{\"claimName\":\"data-c-nodes-0\"}}],\"initContainers\":[{\"name\":\"i\",\"resources\":{\"requests\":{\"cpu\":\"3\",\"memory\":\"1Gi\"}}}],\"containers\":[{\"name\":\"flared\",\"resources\":{\"requests\":{\"cpu\":\"2\",\"memory\":\"4Gi\"}}},{\"name\":\"side\",\"resources\":{\"requests\":{\"cpu\":\"500m\",\"memory\":\"1Gi\"}}}],\"overhead\":{\"cpu\":\"100m\",\"memory\":\"128Mi\"}}}"
  let lpf := PodFact.ofJson live
  r := r ++ [("reserve U3: effective requests: containers + overhead (init below the sum, a larger init wins)",
              lpf.cpuM == 3100 && lpf.memB == 5 * GiB + 128 * 1048576)]
  let rsv : Reservation := { baseR with podName := rsvName "c" "uid-c-nodes-0" 1 }
  let owner : Owner := { name := "c", uid := "cr-uid" }
  let built := buildPodJson cfg "c" "ns" rsv owner live lpf (zoneAff "a")
  let bj := built.toOption.getD Json.null
  let g := fun (path : List String) =>
    (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some bj)).getD Json.null
  let terms := match g ["spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms"] with
    | Json.arr a => a.size | _ => 0
  r := r ++ [("reserve U3: name is deterministic per (cluster, uid, attempt)",
              rsvName "c" "uid-c-nodes-0" 1 == "c-rsv-uid-c-no-1" && g ["metadata", "name"] == Json.str "c-rsv-uid-c-no-1"
              && rsvName "c" "uid-c-nodes-0" 2 != rsvName "c" "uid-c-nodes-0" 1)]
  r := r ++ [("reserve U3: requests are the live pod's effective requests, one container, no limits",
              g ["spec", "containers"] != Json.null
              && (match g ["spec", "containers"] with
                  | Json.arr a => a.size == 1 && a[0]!.getObjValD "resources" == Json.mkObj [("requests", Json.mkObj [("cpu", Json.str "3100m"), ("memory", Json.str (toString lpf.memB))])]
                  | _ => false))]
  r := r ++ [("reserve U3: pod node terms x volume terms (1 x 1 = one term carrying both)",
              terms == 1 && (match g ["spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms"] with
                | Json.arr a => (match a[0]!.getObjValD "matchExpressions" with | Json.arr e => e.size == 2 | _ => false)
                | _ => false))]
  let t3 := fun (n : Nat) => (List.range n).map fun i => ([{ key := "k", op := "In", values := [toString i] }] : List Req)
  r := r ++ [("reserve U3: the product is cut at 16 terms (4 x 4 builds, 5 x 4 does not)",
              (crossTerms (t3 4) (t3 4)).isSome && (crossTerms (t3 5) (t3 4)).isNone
              && (buildPodJson cfg "c" "ns" rsv owner live { lpf with affinity := t3 5 } (t3 4)).toOption.isNone)]
  r := r ++ [("reserve U3: no volumes, no ports, grace 0, restart Always, the reservation priority class",
              g ["spec", "volumes"] == Json.null && g ["spec", "terminationGracePeriodSeconds"] == Json.num 0
              && g ["spec", "restartPolicy"] == Json.str "Always" && g ["spec", "priorityClassName"] == Json.str "flare-reservation")]
  r := r ++ [("reserve U3: tolerations, nodeSelector, spread, anti-affinity, scheduler, pull secrets copied from the live pod",
              g ["spec", "tolerations"] == js "[{\"key\":\"dedicated\",\"operator\":\"Equal\",\"value\":\"pool\",\"effect\":\"NoSchedule\"}]"
              && g ["spec", "nodeSelector"] == js "{\"pool\":\"true\"}"
              && g ["spec", "topologySpreadConstraints"] != Json.null && g ["spec", "schedulerName"] == Json.str "custom"
              && g ["spec", "imagePullSecrets"] != Json.null
              && g ["spec", "affinity", "podAntiAffinity"] != Json.null)]
  r := r ++ [("reserve U3: labels do not match app=flare,cluster=<cr>; owner is the cluster, not a controller; safe-to-evict false",
              g ["metadata", "labels", "app"] == Json.str "flare-reservation"
              && g ["metadata", "labels", "cluster"] == Json.null
              && g ["metadata", "labels", labelFor] == Json.str "c-nodes-0"
              && g ["metadata", "annotations", safeToEvict] == Json.str "false"
              && (match g ["metadata", "ownerReferences"] with
                  | Json.arr a => a.size == 1 && a[0]!.getObjValD "controller" == Json.bool false && a[0]!.getObjValD "uid" == Json.str "cr-uid"
                  | _ => false))]
  r := r ++ [("reserve U3: unreadable requests are not built",
              (buildPodJson cfg "c" "ns" rsv owner live { lpf with reqUnknown := "x" } []).toOption.isNone)]
  let noAff := buildPodJson cfg "c" "ns" rsv owner (js "{\"spec\":{\"containers\":[{\"name\":\"a\"}]}}") { mpod with affinity := [] } (zoneAff "b")
  r := r ++ [("reserve U3: a pod without node terms gets the volume's terms alone (reseed: the class's topology)",
              match noAff with
              | .ok j => (match (j.getObjValD "spec").getObjValD "affinity" with | Json.null => false | _ => true)
              | .error _ => false)]
  -- ── U10 the request: units consumed in the same write, the cap ───────
  let q1 := ledger0.request cfg "c" (cand "c-nodes-0" "uid-a") 1000 3 0
  r := r ++ [("reserve U10: a request records the reservation AND consumes its unit in one ledger",
              (madeLedger q1).reservations.length == 1 && (madeLedger q1).reqHistory.length == 1
              && (madeRsv q1).any (fun x => x.phase == .requested && x.attempt == 1 && x.podName == "c-rsv-uid-a-1"))]
  r := r ++ [("reserve U10: switch off asks for nothing", isNone ({ cfg with enabled := false } |> fun c => ledger0.request c "c" (cand "c-nodes-0" "uid-a") 1000 3 0))]
  r := r ++ [("reserve U10: a live record means no second request", isNone ((madeLedger q1).request cfg "c" (cand "c-nodes-0" "uid-a") 2000 3 0))]
  let capCfg : Cfg := { cfg with maxInFlight := 9, maxPerCluster := 9, maxTotal := 99 }
  let l2 := madeLedger (ledger0.request capCfg "c" (cand "c-nodes-0" "uid-a") 1000 3 0)
  let l3 := madeLedger (l2.request capCfg "c" (cand "c-nodes-1" "uid-b") 2000 3 0)
  let q4 := l3.request capCfg "c" (cand "c-nodes-2" "uid-c") 3000 3 0
  r := r ++ [("reserve U10: the cap on REQUESTS (maxRequestsPerWindow 2): the third request is refused with the cap text, nothing recorded",
              l3.reqHistory.length == 2 && isSkipped q4
              && (match q4 with | .skipped w => (w.splitOn "maxRequestsPerWindow").length > 1 | _ => false))]
  let q5 := l3.request capCfg "c" (cand "c-nodes-2" "uid-c") (3000 + 86400000 + 1) 3 0
  r := r ++ [("reserve U10: the window drops old units: a request after it is made",
              (madeRsv q5).isSome && (madeLedger q5).reqHistory.length == 1)]
  r := r ++ [("reserve U10: another cluster's units are not counted",
              (madeRsv (l3.request capCfg "other" (cand "c-nodes-2" "uid-c") 3000 3 0)).isSome)]
  r := r ++ [("reserve U10: maxInFlight 1: a second candidate waits",
              isSkipped (madeLedger q1 |>.request cfg "c" (cand "c-nodes-1" "uid-b") 2000 3 0))]
  r := r ++ [("reserve U10: maxPerCluster / maxTotal bound the reservation pods",
              isSkipped ((madeLedger q1).request { cfg with maxInFlight := 9, maxPerCluster := 1 } "c" (cand "c-nodes-1" "uid-b") 2000 3 0)
              && isSkipped (ledger0.request { cfg with maxTotal := 4 } "c" (cand "c-nodes-1" "uid-b") 2000 3 4))]
  r := r ++ [("reserve U10: the history survives a JSON round trip and the pruning of a gone record",
              (Ledger.fromJson? (madeLedger q1).toJson).any (fun l => l.reqHistory == (madeLedger q1).reqHistory && l.reservations == (madeLedger q1).reservations)
              && ((madeLedger q1).upsertRsv { (madeRsv q1).getD baseR with phase := .gone, phaseMs := 1000 }
                   |>.pruneReservations (1000 + 700000)).reservations.isEmpty
              && ((madeLedger q1).upsertRsv { (madeRsv q1).getD baseR with phase := .gone, phaseMs := 1000 }
                   |>.pruneReservations (1000 + 700000)).reqHistory.length == 1)]
  r := r ++ [("reserve U10: the priority guard: R must be strictly below the flared pod's priority",
              (priorityGuard (-5) 0).isNone && (priorityGuard 0 0).isSome && (priorityGuard 5 0).isSome)]
  -- the unit is consumed before the pod exists: the pod is only an action of the SAME pass AFTER the write
  r := r ++ [("reserve U10: the record is `requested` with its unit before any pod action exists",
              (madeRsv q1).any (·.phase == .requested) && (madeLedger q1).reqHistory.any (fun u => u.attempt == 1 && u.podUid == "uid-a"))]
  -- ── extra: the attempt key of an earlier attempt is never reused ─────
  let ca := cand "c-nodes-0" "uid-c-nodes-0"
  let ql := ledger0.request capCfg "c" ca 1000 3 0
  let lA := madeLedger ql
  -- uncordon: the record goes gone; then cordon again for the SAME pod uid
  let rA := (madeRsv ql).getD baseR
  let lGone := lA.upsertRsv { rA with phase := .gone, phaseMs := 2000, reason := "uncordoned" }
  let qAgain := lGone.request capCfg "c" ca 3000 3 0
  r := r ++ [("reserve attempts: uncordon then cordon again (same pod uid): a NEW attempt, a new unit, a different pod name",
              (madeRsv qAgain).any (fun x => x.attempt == 2 && x.podName != rA.podName) && (madeLedger qAgain).reqHistory.length == 2)]
  -- the gone record pruned, a new request: the history still names attempt 1 and 2
  let lPruned := ((madeLedger qAgain).upsertRsv { ((madeRsv qAgain).getD baseR) with phase := .gone, phaseMs := 3500 }
                    |>.pruneReservations (3500 + 700000))
  let qThird := lPruned.request { capCfg with maxRequestsPerWindow := 9 } "c" ca (3500 + 700000) 3 0
  r := r ++ [("reserve attempts: a request after the gone record was pruned does not reuse an earlier attempt key",
              lPruned.reservations.isEmpty && (madeRsv qThird).any (·.attempt == 3)
              && (madeLedger qThird).reqHistory.length == 3)]
  -- after a held record, the same
  let lHeld := lA.upsertRsv { rA with phase := .held, phaseMs := 2000, holdUntilMs := 2000 + 3600000, reason := "timeout" }
  r := r ++ [("reserve attempts: a held record stops a new request until its hold is over",
              isNone (lHeld.request capCfg "c" ca 3000 3 0))]
  let qAfterHold := lHeld.request capCfg "c" ca (2000 + 3600000 + 1) 3 0
  r := r ++ [("reserve attempts: after the hold a new request has a new attempt (never the held record's)",
              (madeRsv qAfterHold).any (·.attempt == 2))]
  -- the resume: the very same attempt restored does NOT consume a second unit
  r := r ++ [("reserve attempts: the unit is skipped ONLY for the very same attempt (resume): same key -> unchanged ledger",
              (match lA.consume capCfg "c" ca.uid 1 5000 with | .ok l => l.reqHistory == lA.reqHistory | .error _ => false))]
  r := r ++ [("reserve attempts: any other attempt of the pod counts a unit",
              (match lA.consume capCfg "c" ca.uid 2 5000 with | .ok l => l.reqHistory.length == 2 | .error _ => false)
              && (match lA.consume capCfg "c" "uid-b" 1 5000 with | .ok l => l.reqHistory.length == 2 | .error _ => false)
              && (match lA.consume capCfg "other" ca.uid 1 5000 with | .ok l => l.reqHistory.length == 2 | .error _ => false))]
  r := r ++ [("reserve attempts: a resumed attempt is refused no more even at the cap (it consumes nothing)",
              (match l3.consume capCfg "c" "uid-a" 1 5000 with | .ok l => l.reqHistory.length == 2 | .error _ => false))]
  -- ── U4 the state machine ─────────────────────────────────────────────
  let s1 := rsvStep cfg "c" baseR (o0 1500)
  r := r ++ [("reserve U4: requested, no pod yet -> create (same record, same attempt)",
              phaseOf s1 == .requested && acts s1 == [.create] && s1.1.attempt == 1)]
  let s2 := rsvStep cfg "c" baseR (o0 1500 (some (rp "Pending")))
  r := r ++ [("reserve U4: requested, the pod is there -> waiting (adopted)", phaseOf s2 == .waiting && s2.1.rsvUid == "ru1" && s2.1.deadlineMs == baseR.deadlineMs)]
  let w : Reservation := { baseR with phase := .waiting, rsvUid := "ru1" }
  let s3 := rsvStep cfg "c" w (o0 2000 (some (rp "Pending")))
  r := r ++ [("reserve U4: waiting while pending stays", phaseOf s3 == .waiting && acts s3 == [])]
  let s4 := rsvStep cfg "c" w (o0 2000 (some (rp "Running" "n9")))
  r := r ++ [("reserve U4: waiting -> bound on the node it runs on, notified",
              phaseOf s4 == .bound && s4.1.boundNode == "n9" && hasNotify (acts s4) "NodeReady")]
  let b : Reservation := { w with phase := .bound, boundNode := "n9", phaseMs := 2000 }
  let s5 := rsvStep cfg "c" { b with } { o0 3000 (some (rp "Running" "n9")) with movePhase := some .unserved, cordoned := true }
  r := r ++ [("reserve U4: bound with the room still ok stays (the move runs)", phaseOf s5 == .bound && acts s5 == [])]
  -- handoff: P' exists and the move was released
  let s6 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with cur := primeCur, movePhase := some .deleted }
  r := r ++ [("reserve U4: bound, P' exists after the release -> handoff, R deleted at once",
              phaseOf s6 == .handoff && hasDelete (acts s6))]
  let s7 := rsvStep cfg "c" s6.1 { o0 3100 none with cur := primeCur (node := "n9"), movePhase := some .resyncing }
  r := r ++ [("reserve U4: handoff, R gone -> gone", phaseOf s7 == .gone)]
  -- timeout
  let s8 := rsvStep cfg "c" w (o0 (1000 + 1200000) (some (rp "Pending")))
  r := r ++ [("reserve U4: waiting past the deadline -> held, R deleted, notified, hold set",
              phaseOf s8 == .held && hasDelete (acts s8) && hasNotify (acts s8) "Timeout" && s8.1.holdUntilMs == 1000 + 1200000 + 3600000)]
  r := r ++ [("reserve U4: the timeout text names the cause and the remedy",
              decide ((s8.1.reason.splitOn "add a node by hand").length > 1))]
  r := r ++ [("reserve U4: held for this pod uid: no re-request before its hold is over",
              isNone ({ ledger0 with reservations := [{ s8.1 with podUid := ca.uid }] }.request cfg "c" ca (1000 + 1200000 + 100) 3 0))]
  r := r ++ [("reserve U4: heldNote carries the reason into the blocked text",
              ({ ledger0 with reservations := [{ s8.1 with podUid := "uid-a" }] }.heldNote "uid-a" (1000 + 1200000 + 100)).isSome)]
  -- pre-release loss: attempt 2, then held; post-release loss: gone, no attempt
  let s9 := rsvStep cfg "c" w (o0 2000 none)
  r := r ++ [("reserve U4: waiting, the pod vanished before the release -> attempt 2 (new name, retry)",
              phaseOf s9 == .requested && s9.1.attempt == 2 && s9.1.tries == 2 && s9.1.podName == rsvName "c" "uid-c-nodes-0" 2 && acts s9 == [.retry])]
  let w2 : Reservation := { w with attempt := 2, tries := 2 }
  let s10 := rsvStep cfg "c" w2 (o0 2000 (some { rp "Failed" with terminating := false }))
  r := r ++ [("reserve U4: lost again with maxAttempts 2 -> held (attempts exhausted), no more",
              phaseOf s10 == .held && !(acts s10).contains .retry)]
  let s11 := rsvStep cfg "c" b { o0 3000 none with movePhase := some .released }
  r := r ++ [("reserve U4: lost AFTER the release -> gone, no attempt", phaseOf s11 == .gone && !(acts s11).contains .retry)]
  -- exits
  let s12 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with cordoned := false }
  r := r ++ [("reserve U4: uncordon before released -> gone, R deleted", phaseOf s12 == .gone && hasDelete (acts s12))]
  let s13 := rsvStep cfg "c" w { o0 3000 (some (rp "Pending")) with cur := none }
  r := r ++ [("reserve U4: the pod uid no longer exists -> gone, R deleted", phaseOf s13 == .gone && hasDelete (acts s13))]
  let s14 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with movePhase := some .cancelled }
  r := r ++ [("reserve U4: the move was cancelled -> gone, R deleted", phaseOf s14 == .gone && hasDelete (acts s14))]
  let s15 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with enabled := false }
  r := r ++ [("reserve U4: switch off -> gone, R deleted", phaseOf s15 == .gone && hasDelete (acts s15))]
  let s16 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with cur := primeCur }
  r := r ++ [("reserve U4: the pod was replaced with no release behind it -> gone (not handoff)", phaseOf s16 == .gone)]
  let s17 := rsvStep cfg "c" b (o0 (2000 + 7200000) (some (rp "Running" "n9")))
  r := r ++ [("reserve U4: bound past boundMaxSeconds -> held, deleted, the move is not released",
              phaseOf s17 == .held && hasDelete (acts s17))]
  let s18 := rsvStep cfg "c" { baseR with phase := .held, holdUntilMs := 99999999 } { o0 3000 (some (rp "Pending")) with cordoned := false }
  r := r ++ [("reserve U4: held + uncordon resets the hold (gone)", phaseOf s18 == .gone && hasDelete (acts s18))]
  let s19 := rsvStep cfg "c" baseR { o0 1500 none with stillBlocked := false }
  r := r ++ [("reserve U4: requested, pod missing, no longer blocked -> gone, not recreated", phaseOf s19 == .gone && acts s19 == [])]
  r := r ++ [("reserve U4: a Failed pod in `requested` is a loss, the old one is deleted by uid when still alive",
              (rsvStep cfg "c" baseR (o0 1500 (some (rp "Failed")))).1.attempt == 2)]
  -- ── U5 the released re-check ─────────────────────────────────────────
  let s20 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with roomOk := false, movePhase := some .unserved }
  r := r ++ [("reserve U5: bound, N no longer ok before released -> asks again (attempt+1)", phaseOf s20 == .requested && (acts s20).contains .retry)]
  let s21 := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n9")) with roomOk := false, movePhase := some .released }
  r := r ++ [("reserve U5: after released the plan's room judgement (roomOk/reqMatch) no longer ends R: stays bound until the hand-off (E1 reseed S1)",
              phaseOf s21 == .bound && acts s21 == [])]
  for ph in [NodeMove.Phase.released, .deleted, .resyncing, .reseeding] do
    let sE1 := rsvStep cfg "c" b { o0 3000 (some { rp "Running" "n9" with reqMatch := false }) with roomOk := false, movePhase := some ph }
    r := r ++ [(s!"reserve U5: E1 — old pod released ({repr ph}), reseed in progress, R live: stays bound, nothing deleted",
                phaseOf sE1 == .bound && acts sE1 == [])]
  let s21b := rsvStep cfg "c" b { o0 3000 (some (rp "Running" "n8")) with movePhase := some .reseeding }
  r := r ++ [("reserve U5: released, R moved off the bound node -> gone, never re-requested", phaseOf s21b == .gone && !(acts s21b).contains .retry)]
  let s21c := rsvStep cfg "c" b { o0 3000 none with movePhase := some .reseeding }
  r := r ++ [("reserve U5: released, R gone from the LIST -> gone (P1 negative case kept)", phaseOf s21c == .gone && !(acts s21c).contains .retry)]
  let s21d := rsvStep cfg "c" b { o0 3000 (some (rp "Failed" "n9")) with movePhase := some .reseeding }
  r := r ++ [("reserve U5: released, R Failed -> gone", phaseOf s21d == .gone)]
  let s22 := rsvStep cfg "c" b { o0 3000 (some { rp "Running" "n9" with reqMatch := false }) with movePhase := some .proxied }
  r := r ++ [("reserve U5: R's requests no longer the pod's (template changed) before released -> a new attempt", (acts s22).contains .retry)]
  -- the move side: lost room cancels, a release hold keeps the pod a proxy
  let mv : Move := {
    id := "mv1", node := "w1", pod := "c-nodes-0", podUid := "uid-c-nodes-0", key := "k0", role := "slave",
    partition := 0, phase := .unserved, phaseMs := 0 }
  let cp : CurPod := {
    uid := "uid-c-nodes-0", terminating := false, ready := true, serving := false, role := some .Proxy,
    active := true, synced := true }
  let ob : Obs := {
    nowMs := 5000, nodeCordoned := true, cur := some cp, inEndpoints := some false, quietMs := some 20000,
    currConnections := some 0, ownProxy := some true }
  r := r ++ [("reserve U5: the move releases when drained and nothing holds it",
              (step {} mv ob).1.phase == .released)]
  r := r ++ [("reserve U5: drained but the placement is not verified -> NOT released, a held proxy with the reason",
              (let s := step {} mv { ob with releaseHold := some "unverified: template unreadable" }
               s.1.phase == .unserved && s.2 == .none && (s.1.reason.splitOn "template unreadable").length > 1))]
  r := r ++ [("reserve U5: the room lost before the release -> the move is cancelled (serving label restored later)",
              (step {} mv { ob with roomLost := true }).1.phase == .cancelled
              && (step {} { mv with phase := .pending } { ob with roomLost := true }).1.phase == .cancelled
              && (step {} { mv with phase := .proxied } { ob with roomLost := true }).1.phase == .cancelled)]
  r := r ++ [("reserve U5: roomLost / releaseHold default to off: a move without a reservation is unchanged",
              (step {} mv ob).1.phase == .released && (step {} { mv with phase := .proxied } { ob with cur := some { cp with serving := false } }).1.phase == .unserved)]
  -- ── U6 JSON ──────────────────────────────────────────────────────────
  let withRsv : Ledger := {
    seq := 3, moves := [], blocked := [],
    reservations := [{ baseR with phase := .bound, boundNode := "n9", rsvUid := "ru1", moveId := "mv3-x", gen := 7, reason := "running", holdUntilMs := 5 }],
    reqHistory := [{ cluster := "c", podUid := "uid-c-nodes-0", attempt := 1, atMs := 1000 }] }
  r := r ++ [("reserve U6: reservations and reqHistory survive a JSON round trip",
              (Ledger.fromJson? withRsv.toJson).any (· == withRsv))]
  r := r ++ [("reserve U6: an older record (no reservations key) reads as empty lists",
              (Ledger.fromJson? (js "{\"seq\":2,\"moves\":[],\"blocked\":[]}")).any (fun l => l.reservations.isEmpty && l.reqHistory.isEmpty))]
  r := r ++ [("reserve U6: a ledger without reservations writes no new key (switch off: the record is as before)",
              (({ seq := 1 } : Ledger).toJson.getObjVal? "reservations").toOption.isNone
              && (({ seq := 1 } : Ledger).toJson.getObjVal? "reqHistory").toOption.isNone)]
  r := r ++ [("reserve U6: a malformed reservation fails the whole read (strict, like the moves)",
              (Ledger.fromJson? (js "{\"seq\":2,\"moves\":[],\"reservations\":[{\"id\":\"x\"}]}")).isNone)]
  -- ── U7 the reseed-switch guard ───────────────────────────────────────
  let alt : Reseed := { phase := .verify, claim := "data", claimUid := "cu", pv := "pv", pvUid := "pu" }
  let rmv : Move := { mv with phase := .resyncing, phaseMs := 0, unschedMs := 1000, volume := "keep", alt := some alt }
  let unsched : CurPod := {
    uid := "uid-new", terminating := false, ready := false, serving := false, role := none,
    active := false, synced := false, unschedulable := true }
  let uo : Obs := { nowMs := 70000, nodeCordoned := true, cur := some unsched, altNodes := some 1 }
  r := r ++ [("reserve U7: without a reservation the keep move switches to reseed after unschedSwitchMs (as before)",
              (step {} rmv uo).1.phase == .reseeding)]
  r := r ++ [("reserve U7: while the reservation is in play there is no switch",
              (step {} rmv { uo with rsvInPlay := true }).1.phase == .resyncing)]
  r := r ++ [("reserve U7: counted from the END of the reservation, not from unschedMs",
              (step {} rmv { uo with rsvEndMs := 40000 }).1.phase == .resyncing
              && (step {} rmv { uo with rsvEndMs := 9000 }).1.phase == .reseeding)]
  -- ── U8 the placement of P' ───────────────────────────────────────────
  -- hostnameSpread hard, maxSkew 1: nodes n1 n2 hold a flared pod each, n3 (the new node) holds R only
  let big := fun (n : String) => nd n "a" (cpu := 64000) (mem := 64 * GiB)
  let hn := [big "n1", big "n2", big "n3", { big "w1" with unschedulable := true }]
  let reasonHas := fun (p : Placement) (needle : String) =>
    match p with | .rejected w => decide ((w.splitOn needle).length > 1) | _ => false
  let hostPlaced := [fpod "c-nodes-1" "n1", fpod "c-nodes-2" "n2", mpod, rpodFact "n3"]
  let sp1 := placementCheck hn hostPlaced (primeP [spreadHost]) "n3" []
  r := r ++ [("reserve U8: one flared pod per node, the new node empty (R not counted): P' passes",
              sp1 == .pass)]
  -- R placeable, P' not: every flared node holds one, the cordoned node's domain is empty (0). R (no
  -- flared labels) adds nothing to its own domain: 1 + 0 <= 0 + 1. P' counts itself: 1 + 1 > 0 + 1.
  let oneEach := [fpod "c-nodes-1" "n1", fpod "c-nodes-2" "n2", fpod "c-nodes-3" "n3"]
  let sp2 := placementCheck hn oneEach (primeP [spreadHost]) "n3" []
  r := r ++ [("reserve U8: R placeable but P' not -> rejected by the hard spread, naming it",
              reasonHas sp2 "topologySpreadConstraint")]
  let rAsPod : PodFact := { rpodFact "" with spread := [spreadHost], labels := [("app", "flare-reservation")] }
  r := r ++ [("reserve U8: the same world with R as the incoming pod passes (R does not match the selector)",
              placementCheck hn oneEach rAsPod "n3" [] == .pass)]
  let sp3 := placementCheck hn [fpod "c-nodes-1" "n1", fpod "c-nodes-3" "n3"] (primeP [spreadHost]) "n3" []
  r := r ++ [("reserve U8: P' self-match counted: n3 holds 1, another domain 0, maxSkew 1 -> 2 > 0 + 1 rejected",
              reasonHas sp3 "topologySpreadConstraint")]
  r := r ++ [("reserve U8: positive: skew satisfied with P' counted (maxSkew 2)",
              placementCheck hn [fpod "c-nodes-1" "n1", fpod "c-nodes-3" "n3"] (primeP [spreadHost 2]) "n3" [] == .pass)]
  r := r ++ [("reserve U8: P (the old pod, same name) and every reservation are excluded from the counts",
              placementCheck hn [mpod, rpodFact "n3", { fpod "c-nodes-1" "n1" with done := true }] (primeP [spreadHost]) "n3" [] == .pass
              && (match placementCheck hn [{ mpod with node := "n3" }] (primeP [spreadHost]) "n3" [] with | .pass => true | _ => false))]
  let um := fun (s : String) => (placementCheck hn hostPlaced { primeP [] with unmodelled := [s] } "n3" [])
  r := r ++ [("reserve U8: matchLabelKeys / minDomains / policies / gates / scheduler -> unverified, never released",
              [ "topologySpreadConstraints with matchLabelKeys", "topologySpreadConstraints with minDomains > 1",
                "topologySpreadConstraints with nodeAffinityPolicy Ignore", "schedulerName custom", "scheduling gates" ].all fun s =>
                (match um s with | .unverified "kind-not-modelled" _ => true | _ => false))]
  let fromJsonUnm := (PodFact.ofJson (js "{\"metadata\":{\"name\":\"p\",\"namespace\":\"ns\"},\"status\":{\"phase\":\"Pending\"},\"spec\":{\"schedulerName\":\"x\",\"containers\":[{\"name\":\"a\"}],\"topologySpreadConstraints\":[{\"maxSkew\":1,\"topologyKey\":\"z\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"matchLabelKeys\":[\"pod-template-hash\"]},{\"maxSkew\":1,\"topologyKey\":\"z\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"minDomains\":3},{\"maxSkew\":1,\"topologyKey\":\"z\",\"whenUnsatisfiable\":\"ScheduleAnyway\",\"matchLabelKeys\":[\"x\"]}]}}")).unmodelled
  r := r ++ [("reserve U8: the unmodelled kinds are read from the pod JSON (a soft constraint is not one)",
              fromJsonUnm.length == 3 && (fromJsonUnm.any fun s => (s.splitOn "matchLabelKeys").length > 1)
              && (fromJsonUnm.any fun s => (s.splitOn "minDomains").length > 1) && (fromJsonUnm.any fun s => (s.splitOn "schedulerName").length > 1))]
  r := r ++ [("reserve U8: minDomains 1 and the default policies are modelled",
              (PodFact.ofJson (js "{\"metadata\":{\"name\":\"p\",\"namespace\":\"ns\"},\"status\":{\"phase\":\"Pending\"},\"spec\":{\"containers\":[{\"name\":\"a\"}],\"topologySpreadConstraints\":[{\"maxSkew\":1,\"topologyKey\":\"z\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"minDomains\":1,\"nodeAffinityPolicy\":\"Honor\",\"nodeTaintsPolicy\":\"Ignore\"}]}}")).unmodelled.isEmpty)]
  -- required anti-affinity in both directions
  let selFlare : List Req := [{ key := "app", op := "In", values := ["flare"] }]
  let hostAnti : AntiTerm := { selector := some selFlare, topologyKey := "kubernetes.io/hostname" }
  let incoming := placementCheck hn [fpod "c-nodes-1" "n3"] { primeP [] with anti := [hostAnti] } "n3" []
  r := r ++ [("reserve U8: required anti-affinity of P' against a pod on the node -> rejected",
              reasonHas incoming "podAntiAffinity")]
  let sym := placementCheck hn [{ fpod "c-nodes-1" "n3" with anti := [hostAnti] }] (primeP []) "n3" []
  r := r ++ [("reserve U8: an existing pod's required anti-affinity against P' -> rejected (symmetry)",
              reasonHas sym "podAntiAffinity")]
  r := r ++ [("reserve U8: anti-affinity satisfied -> pass",
              placementCheck hn [{ fpod "c-nodes-1" "n1" with anti := [hostAnti] }] { primeP [] with anti := [hostAnti] } "n3" [] == .pass)]
  -- required podAffinity
  let affT : AntiTerm := { selector := some [{ key := "role", op := "In", values := ["cache"] }], topologyKey := "kubernetes.io/hostname" }
  let cachePod : PodFact := { fpod "cache-0" "n2" with labels := [("role", "cache")] }
  r := r ++ [("reserve U8: required podAffinity not satisfiable on the node -> not passed (rejected)",
              reasonHas (placementCheck hn [cachePod] { primeP [] with podAff := [affT] } "n3" []) "podAffinity")]
  r := r ++ [("reserve U8: required podAffinity satisfied in the node's domain -> pass",
              placementCheck hn [{ cachePod with node := "n3" }] { primeP [] with podAff := [affT] } "n3" [] == .pass)]
  -- the rest of nodeReject for P': free requests, volume terms
  r := r ++ [("reserve U8: free requests are checked for P' on the node (the node holds a pod that is not R)",
              reasonHas (placementCheck hn [{ fpod "x" "n3" with memB := 60 * GiB }] (primeP []) "n3" []) "free memory")]
  r := r ++ [("reserve U8: the volume's placement terms are checked for P'",
              reasonHas (placementCheck hn [] (primeP []) "n3" (zoneAff "b")) "volume"
              && placementCheck hn [] (primeP []) "n3" (zoneAff "a") == .pass)]
  r := r ++ [("reserve U8: a P' whose requests cannot be understood is unverified",
              (match placementCheck hn [] { primeP [] with reqUnknown := "x" } "n3" [] with | .unverified _ _ => true | _ => false))]
  -- ── U12 the template of P' ───────────────────────────────────────────
  let okTr : TemplateRead := { sts := .ok (stsJson "c-5" 4 4 "6Gi"), revisionTemplate := some (revTmpl "6Gi") }
  r := r ++ [("reserve U12: template read, revision known (the revision's template is the one read) -> P' facts",
              primeOk (primeFacts okTr "c-nodes-0" "ns")
              && (match primeFacts okTr "c-nodes-0" "ns" with | .ok f => f.memB == 6 * GiB | .error _ => false))]
  -- (a) the old P would fit but the new template does not: P' facts carry the NEW request, the check rejects
  let bigTr : TemplateRead := { sts := .ok (stsJson "c-6" 5 5 "100Gi"), revisionTemplate := some (revTmpl "100Gi") }
  let bigPrime := (primeFacts bigTr "c-nodes-0" "ns").toOption.getD mpod
  r := r ++ [("reserve U12 (a): the old pod would fit, the NEW template (100Gi) does not -> rejected, not released",
              reasonHas (placementCheck hn [] bigPrime "n3" []) "free memory"
              && placementCheck hn [] mpod "n3" [] == .pass)]
  let spreadExtra := "\"topologySpreadConstraints\":[{\"maxSkew\":1,\"topologyKey\":\"kubernetes.io/hostname\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"labelSelector\":{\"matchLabels\":{\"app\":\"flare\"}}}],"
  let spreadSts := stsJson "c-7" 6 6 "6Gi" spreadExtra
  let spreadRev := js ("{\"metadata\":{\"labels\":{\"app\":\"flare\",\"cluster\":\"c\"}},\"spec\":{" ++ spreadExtra ++
    "\"containers\":[{\"name\":\"flared\",\"resources\":{\"requests\":{\"cpu\":\"1\",\"memory\":\"6Gi\"}}}]}}")
  let spreadTr : TemplateRead := { sts := .ok spreadSts, revisionTemplate := some spreadRev }
  let spreadPrime := (primeFacts spreadTr "c-nodes-0" "ns").toOption.getD mpod
  r := r ++ [("reserve U12 (a): a hard spread added by the new template is judged (rejected) although the old pod has none",
              spreadPrime.spread.length == 1
              && reasonHas (placementCheck hn oneEach spreadPrime "n3" []) "topologySpreadConstraint")]
  -- (b) the GET fails
  r := r ++ [("reserve U12 (b): the GET of the StatefulSet fails -> template-unreadable, no stand-in",
              primeKind (primeFacts { sts := .error "forbidden" } "c-nodes-0" "ns") == "template-unreadable")]
  -- (c) revision unknown
  r := r ++ [("reserve U12 (c): status.updateRevision empty -> revision-unknown",
              primeKind (primeFacts { okTr with sts := .ok (stsJson "" 4 4 "6Gi") } "c-nodes-0" "ns") == "revision-unknown")]
  r := r ++ [("reserve U12 (c): observedGeneration < generation -> revision-unknown",
              primeKind (primeFacts { okTr with sts := .ok (stsJson "c-5" 5 4 "6Gi") } "c-nodes-0" "ns") == "revision-unknown")]
  r := r ++ [("reserve U12 (c): the revision's template cannot be read -> revision-unknown",
              primeKind (primeFacts { okTr with revisionTemplate := none } "c-nodes-0" "ns") == "revision-unknown")]
  r := r ++ [("reserve U12 (c): the template read does not match the revision (changed meanwhile) -> revision-unknown",
              primeKind (primeFacts { okTr with revisionTemplate := some (revTmpl "7Gi") } "c-nodes-0" "ns") == "revision-unknown")]
  r := r ++ [("reserve U12: a StatefulSet with no template is unreadable",
              primeKind (primeFacts { sts := .ok (js "{\"metadata\":{\"generation\":1}}") } "c-nodes-0" "ns") == "template-unreadable")]
  -- both check points: a first read that passes is not reused at the second
  let first := primeFacts okTr "c-nodes-0" "ns"
  let second := primeFacts { sts := .error "timeout" } "c-nodes-0" "ns"
  r := r ++ [("reserve U12: both check points read fresh: OK at the first, failing at the second -> unverified at the second",
              primeOk first && primeKind second == "template-unreadable")]
  -- ── U9 after R's deletion ────────────────────────────────────────────
  let ho : Reservation := { b with phase := .handoff, phaseMs := 3000 }
  let v1 := rsvStep cfg "c" ho { o0 3100 none with cur := primeCur (node := "n3" ) (viol := some "hard spread"), movePhase := some .resyncing }
  r := r ++ [("reserve U9: P' bound in violation -> stop + notify, no new attempt, no create",
              hasNotify (acts v1) "PlacementViolation" && !(acts v1).contains .create && !(acts v1).contains .retry && v1.1.attempt == 1)]
  let v2 := rsvStep cfg "c" ho { o0 40000 none with cur := primeCur (unsched := true) (age := 31000), movePhase := some .resyncing }
  r := r ++ [("reserve U9: P' unbound past stealGrace -> Event only, no second R",
              hasNotify (acts v2) "Stolen" && !(acts v2).contains .create && !(acts v2).contains .retry)]
  let v2b := rsvStep cfg "c" ho { o0 3100 none with cur := primeCur (unsched := true) (age := 5000), movePhase := some .resyncing }
  r := r ++ [("reserve U9: P' unbound within the grace period -> nothing", !hasNotify (acts v2b) "Stolen")]
  let v3 := rsvStep cfg "c" b { o0 3100 (some (rp "Running" "n9")) with cur := primeCur (node := "n9"), movePhase := some .resyncing }
  r := r ++ [("reserve U9: P' bound first (R still there) -> R collected (handoff + delete), not recreated",
              phaseOf v3 == .handoff && hasDelete (acts v3) && !(acts v3).contains .create && !(acts v3).contains .retry)]
  let v4 := rsvStep cfg "c" b { o0 3100 none with cur := primeCur (node := "n9"), movePhase := some .resyncing }
  r := r ++ [("reserve U9: R preempted first (gone) once P' exists -> handoff/collected, never a retry",
              !(acts v4).contains .retry && !(acts v4).contains .create)]
  r := r ++ [("reserve U9: maxAttempts counts only before released: after the release a lost R is never retried, however few tries",
              !(acts (rsvStep cfg "c" { b with tries := 1 } { o0 3000 none with movePhase := some .released })).contains .retry)]
  -- ── review P1: the room is confirmed by a read of THIS pass ──────────────
  let pb : Reservation := { b with rsvUid := "ru1", moveId := "mv1" }
  let okRead : Option (Option RsvPod) := some (some (rp "Running" "n9"))
  r := r ++ [("reserve P1: the pod read in this pass (recorded UID, Running, bound node) confirms the room",
              (roomUnconfirmed pb okRead).isNone)]
  r := r ++ [("reserve P1: the LIST failed -> not confirmed", (roomUnconfirmed pb none).isSome)]
  r := r ++ [("reserve P1: R is gone from the list -> not confirmed", (roomUnconfirmed pb (some none)).isSome)]
  r := r ++ [("reserve P1: another UID / terminating / Pending / another node / not bound -> not confirmed",
              (roomUnconfirmed pb (some (some { rp "Running" "n9" with uid := "other" }))).isSome
              && (roomUnconfirmed pb (some (some { rp "Running" "n9" with terminating := true }))).isSome
              && (roomUnconfirmed pb (some (some (rp "Pending" "n9")))).isSome
              && (roomUnconfirmed pb (some (some (rp "Running" "n8")))).isSome
              && (roomUnconfirmed { pb with rsvUid := "" } okRead).isSome
              && (roomUnconfirmed { pb with phase := .waiting } okRead).isSome)]
  -- ── point 1 is not skipped: room found while R is still requested / waiting does not start the move (E14) ──
  let wb : Reservation := { b with moveId := "" }
  r := r ++ [("reserve point 1: R requested or waiting (no move linked) -> the move does not start, whatever room the planner found",
              (startWaitsForBind { wb with phase := .requested }).isSome && (startWaitsForBind { wb with phase := .waiting }).isSome)]
  r := r ++ [("reserve point 1: R bound (point 1 runs next), held / gone (planned as before) or already linked to a move -> not held back",
              (startWaitsForBind { wb with phase := .bound }).isNone && (startWaitsForBind { wb with phase := .held }).isNone
              && (startWaitsForBind { wb with phase := .gone }).isNone
              && (startWaitsForBind { wb with phase := .waiting, moveId := "mv1" }).isNone)]
  -- the negative case: LIST failed, R gone, the placement on the bound node is possible -> the old pod is kept
  let placementPossible : Option String := none
  let holdOf := fun (rd : Option (Option RsvPod)) =>
    match roomUnconfirmed pb rd with
    | some why => some s!"the reserved room is not confirmed this pass: {why}"
    | none => placementPossible
  r := r ++ [("reserve P1: LIST failed + R gone + placement possible -> releaseHold set, the old pod is kept (not released, no action)",
              (let s := step {} mv { ob with releaseHold := holdOf none }
               s.1.phase == .unserved && s.2 == .none && (s.1.reason.splitOn "not confirmed").length > 1)
              && (let s := step {} mv { ob with releaseHold := holdOf (some none) }
                  s.1.phase == .unserved && s.2 == .none))]
  r := r ++ [("reserve P1: confirmed + placement possible -> the move releases",
              (step {} mv { ob with releaseHold := holdOf okRead }).1.phase == .released)]
  -- ── review P2: P' judged after R is collected ────────────────────────
  let mvR : Move := { mv with phase := .resyncing, id := "mv1" }
  let lP2 : Ledger := { moves := [mvR], reservations := [pb] }
  let hoStep := Ledger.stepReservation cfg "c" lP2 pb { o0 3000 (some (rp "Running" "n9")) with cur := primeCur, movePhase := some .resyncing }
  r := r ++ [("reserve P2: hand-off with P' still Pending -> handoff, watch set, no violation yet",
              hoStep.1.reservations.any (fun x => x.phase == .handoff && x.watch && x.violation.isEmpty))]
  let hoRec := (hoStep.1.reservations.head?).getD pb
  let goneStep := Ledger.stepReservation cfg "c" hoStep.1 hoRec { o0 3100 none with cur := primeCur, movePhase := some .resyncing }
  let goneRec := (goneStep.1.reservations.head?).getD pb
  r := r ++ [("reserve P2: R collected while P' is Pending -> gone, but still watched",
              goneRec.phase == .gone && goneRec.watch)]
  let g2 := Ledger.stepReservation cfg "c" goneStep.1 goneRec { o0 9000 none with cur := primeCur, movePhase := some .resyncing }
  let goneRec2 := (g2.1.reservations.head?).getD pb
  r := r ++ [("reserve P2: gone + P' still Pending -> keeps watching, no second R", goneRec2.phase == .gone && goneRec2.watch && g2.2 == [])]
  -- P' binds after R was collected: an unconfirmed check is read again, not taken as "no violation"
  let unconf := rsvStep cfg "c" goneRec2 { o0 9500 none with cur := some { uid := "uid-new", node := "n3", checked := false }, movePhase := some .resyncing }
  r := r ++ [("reserve P2: P' bound but the check could not be made -> still watched, nothing judged",
              unconf.1.watch && unconf.1.phase == .gone && unconf.1.violation.isEmpty && unconf.2 == [])]
  let okBind := rsvStep cfg "c" goneRec2 { o0 9500 none with cur := primeCur (node := "n3"), movePhase := some .resyncing }
  r := r ++ [("reserve P2: P' bound after R's collection, checked, no violation -> the watch ends", !okBind.1.watch && okBind.2 == [])]
  let viol := Ledger.stepReservation cfg "c" g2.1 goneRec2 { o0 9500 none with cur := primeCur (node := "n3") (viol := some "hard spread"), movePhase := some .resyncing }
  let violRec := (viol.1.reservations.head?).getD pb
  r := r ++ [("reserve P2: P' binds in violation after R's collection -> notice, record held with the violation, no new attempt",
              hasNotify viol.2 "PlacementViolation" && violRec.phase == .held && violRec.violation == "hard spread"
              && !viol.2.contains .create && !viol.2.contains .retry)]
  r := r ++ [("reserve P2: the violation stops the move: stuck, never released",
              viol.1.moves.any (fun m => m.id == "mv1" && m.stuck))]
  let again := rsvStep cfg "c" violRec { o0 9600 none with cur := primeCur (node := "n3") (viol := some "hard spread"), movePhase := some .resyncing }
  r := r ++ [("reserve P2: a held violation stays and is not announced again; an uncordon does not reset it",
              again.1.phase == .held && again.2 == []
              && (rsvStep cfg "c" violRec { o0 9600 none with cordoned := false, cur := srcCur }).1.violation == "hard spread")]
  -- violation -> no further move starts, for 24 h
  let cNext : Cand := { cand "c-nodes-3" "uid-3" with plan := { choice := .keep ["w2"] } }
  let nxt0 := NodeMove.next {} { viol.1 with moves := [] } ["w1"] [cNext] 10000
  r := r ++ [("reserve P2: while the violation holds no move starts, the candidate is blocked with the reason",
              (match nxt0.1 with | .idle => true | _ => false)
              && nxt0.2.any (fun x => x.pod == "c-nodes-3" && (x.reason.splitOn "moves are stopped").length > 1))]
  let nxt1 := NodeMove.next {} { viol.1 with moves := [] } ["w1"] [cNext] (violRec.holdUntilMs + 1)
  let nxtCtl := NodeMove.next {} { moves := [] } ["w1"] [cNext] 10000
  r := r ++ [("reserve P2: control: without a violation the same candidate starts; after the stop window it starts again",
              (match nxtCtl.1 with | .start _ => true | _ => false) && (match nxt1.1 with | .start _ => true | _ => false))]
  -- review of 59f819f5 (P2): the move loop of the same pass must not step the record read before the violation
  let mvOld := (g2.1.moves.find? (·.id == "mv1")).getD mvR
  let mvNow := (viol.1.moves.find? (·.id == "mv1")).getD mvR
  let servingCur : NodeMove.CurPod := { uid := "uid-new", terminating := false, ready := true, serving := true, role := some .Slave, active := true, synced := true }
  let servingObs : NodeMove.Obs := { nowMs := 9500, nodeCordoned := true, cur := some servingCur }
  r := r ++ [("reserve P2 (review of 59f819f5): control: the record read before the violation would step to done and lose STUCK",
              !mvOld.stuck && (let s := NodeMove.step {} mvOld servingObs; s.1.phase == .done && !s.1.stuck))]
  r := r ++ [("reserve P2 (review of 59f819f5): a move stopped by a violation earlier in the same pass is not stepped",
              (viol.1.moveForStep mvOld 9500).isNone)]
  r := r ++ [("reserve P2 (review of 59f819f5): nor in a later pass while the violation holds; after the stop window it is stepped again",
              mvNow.stuck && (viol.1.moveForStep mvNow 9600).isNone
              && (viol.1.moveForStep mvNow (violRec.holdUntilMs + 1)).isSome)]
  r := r ++ [("reserve P2 (review of 59f819f5): the final ledger keeps the move STUCK and starts no next move",
              (viol.1.moves.find? (·.id == "mv1")).any (·.stuck)
              && (match (NodeMove.next {} viol.1 ["w1"] [cNext] 9600).1 with | .idle => true | _ => false))]
  let dlStuck : Move := { mvR with stuck := true, stuckMs := 9000 }
  r := r ++ [("reserve P2 (review of 59f819f5): control: a move stuck for a deadline alone (no violation) is stepped; a finished or missing one is not",
              ({ moves := [dlStuck], reservations := [pb] : Ledger }.moveForStep dlStuck 9600).isSome
              && ({ moves := [{ mvR with phase := .done }] : Ledger }.moveForStep mvR 9600).isNone
              && ({ moves := [] : Ledger }.moveForStep mvR 9600).isNone)]
  -- a gone record that was never handed over is not a watch
  let plainGone : Reservation := { b with phase := .gone, phaseMs := 3000 }
  r := r ++ [("reserve P2: a gone record without a hand-off ignores a bound P' (control)",
              (rsvStep cfg "c" plainGone { o0 9500 none with cur := primeCur (node := "n3") (viol := some "x") }).2 == [])]
  -- pruning: an unresolved watch outlives the usual 10 min, not 24 h
  let watched : Reservation := { plainGone with watch := true }
  r := r ++ [("reserve P2: prune keeps a watched gone record past 10 min, drops it after 24 h; an unwatched one after 10 min",
              ({ reservations := [watched] : Ledger }.pruneReservations (3000 + 700000)).reservations.length == 1
              && ({ reservations := [watched] : Ledger }.pruneReservations (3000 + violationStopMs + 1)).reservations.isEmpty
              && ({ reservations := [plainGone] : Ledger }.pruneReservations (3000 + 700000)).reservations.isEmpty)]
  -- JSON
  let wl : Ledger := { reservations := [{ goneRec2 with violation := "v" }] }
  r := r ++ [("reserve P2: watch and violation survive the ledger JSON; a record without them reads back unchanged",
              (Ledger.fromJson? wl.toJson).any (fun l => l.reservations.any (fun x => x.watch && x.violation == "v"))
              && (Ledger.fromJson? ({ reservations := [pb] } : Ledger).toJson).any (fun l => l.reservations == [pb]))]
  -- ── U11 crash right after R is created ───────────────────────────────
  let rq := (madeRsv ql).getD baseR
  r := r ++ [("reserve U11: the record `requested` with its unit; the pod exists -> the next pass adopts it: waiting, no second unit",
              (let s := Ledger.stepReservation cfg "c" lA rq (o0 1500 (some (rp "Pending")))
               s.1.reservations.any (fun x => x.phase == .waiting && x.deadlineMs == rq.deadlineMs) && s.1.reqHistory.length == 1))]
  r := r ++ [("reserve U11: the pod NOT created yet (stop between the CAS and the create): created once, one unit",
              (let s := Ledger.stepReservation cfg "c" lA rq (o0 1500 none)
               s.2 == [.create] && s.1.reqHistory.length == 1 && s.1.reservations.length == 1))]
  r := r ++ [("reserve U11: the deadline is the original one after a restart (not extended)",
              (let s := Ledger.stepReservation cfg "c" lA rq (o0 1500 (some (rp "Pending")))
               s.1.reservations.any (·.deadlineMs == rq.deadlineMs))
              && (rsvStep cfg "c" rq (o0 (rq.deadlineMs + 1) (some (rp "Pending")))).1.phase == .held)]
  -- a retry consumes its unit in the same write, and is refused at the cap
  let lw := lA.upsertRsv { rq with phase := .waiting, rsvUid := "ru1" }
  let rt := Ledger.stepReservation capCfg "c" lw { rq with phase := .waiting, rsvUid := "ru1" } (o0 2000 none)
  r := r ++ [("reserve U11: a retry consumes the new attempt's unit before its pod is made",
              rt.1.reqHistory.length == 2 && rt.2.contains .retry && rt.1.reservations.any (fun x => x.attempt == 2 && x.phase == .requested))]
  let capped := { lw with reqHistory := lw.reqHistory ++ [{ cluster := "c", podUid := "other", attempt := 1, atMs := 1500 }] }
  let rt2 := Ledger.stepReservation { capCfg with maxRequestsPerWindow := 2 } "c" capped { rq with phase := .waiting, rsvUid := "ru1" } (o0 2000 none)
  r := r ++ [("reserve U11: a retry at the request cap is refused: held with the cap text, no retry action",
              rt2.1.reservations.any (fun x => x.phase == .held && (x.reason.splitOn "maxRequestsPerWindow").length > 1)
              && !rt2.2.contains .retry && hasNotify rt2.2 "Skipped" && rt2.1.reqHistory.length == 2)]
  -- ── phase 2 helpers: the DaemonSet residents of the source node, the volume terms ──
  let dsJson := js "{\"metadata\":{\"name\":\"agent\",\"namespace\":\"obs\",\"ownerReferences\":[{\"kind\":\"DaemonSet\",\"name\":\"agent\"}]},\"status\":{\"phase\":\"Running\"},\"spec\":{\"nodeName\":\"w1\",\"containers\":[{\"name\":\"a\",\"resources\":{\"requests\":{\"cpu\":\"200m\",\"memory\":\"1Gi\"}}}]}}"
  let dsPod := PodFact.ofJson dsJson
  let sysPod : PodFact := { name := "dns", «namespace» := "kube-system", node := "w1", cpuM := 100, memB := GiB }
  r := r ++ [("reserve: a DaemonSet-owned pod is read as a resident; the flared pod and the reservation are not",
              dsPod.daemon && !mpod.daemon
              && daemonRequests [dsPod, sysPod, mpod, rpodFact "w1"] "w1" == (300, 2 * GiB)
              && daemonRequests [dsPod, sysPod] "w9" == (0, 0))]
  r := r ++ [("reserve: volumeTerms: keep -> the PV's terms, reseed -> the class's topology, none -> []",
              volumeTerms (.keep ["w2"]) (zoneVols "a") == zoneAff "a"
              && volumeTerms .noVolume (zoneVols "a") == []
              && volumeTerms (.keep ["w2"]) (.error "x") == [])]
  -- link
  r := r ++ [("reserve: linkMove sets the move id on the live record only",
              (lA.linkMove ca.uid "mv9").reservations.any (·.moveId == "mv9") && !((lA.linkMove "uid-zz" "mv9").reservations.any (·.moveId == "mv9")))]
  return r

end FlareOperator.UnitTestsReservation

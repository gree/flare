/-
  StateMachine/CordonReservation.lean — the pure part of the capacity
  reservation of a cordon move (design: docs/design-cordon-reservation.md,
  revision 3, approved at 115c5ef5; issue flare-cordon-autoscale-reservation).

  A cordon move whose pod has no spare node is `blocked` by `planMove`. When
  that is ONLY a lack of capacity (a fresh node of the source node's shape
  would take the pod) and the chart switch is on, the operator makes one
  reservation Pod that looks to the scheduler and the cluster autoscaler like
  the pod that is to move (requests, volume zone, tolerations, selectors) but
  mounts nothing and is selected by nothing. The autoscaler adds a node; when
  the reservation runs on it the move is planned again counting the room as
  free for this pod only, and it proceeds as before.

  Nothing in this file touches the cluster. Main reads the observations, runs
  `Ledger.request` / `Ledger.stepReservation`, persists the ledger (CAS) and
  only then carries out the returned actions (create / delete the pod, Events).
  Everything the design asks to be decided before an action is decided here:

    * `capacityOnly`      the trigger (§2): the virtual node
    * `reservationCandidate`  the candidate `next` would start next (§2.2)
    * `Ledger.request`    the request unit is consumed in the SAME write that
                          records the reservation, before the pod exists (§5)
    * `buildPodJson`      the reservation Pod, from the live flared pod (§4.1/4.2)
    * `rsvStep`           the state machine of one record (§3, §4.4, §6)
    * `primeFacts` / `placementCheck`  the recreated pod `P'` on the candidate
                          node, before `released` (§4.6): fail closed
-/
import Lean.Data.Json
import FlareOperator.StateMachine.NodeMove

namespace FlareOperator.CordonReservation

open Lean
open FlareOperator.NodeMove

-- ═══════════════════════════════════════════════════════════════════════
-- Configuration
-- ═══════════════════════════════════════════════════════════════════════

/-- chart values `nodeReplacement.reserveCapacity.*` (seconds in the chart, ms here) -/
structure Cfg where
  enabled : Bool := false
  waitTimeoutMs : Nat := 1200000
  maxInFlight : Nat := 1
  maxPerCluster : Nat := 2
  maxTotal : Nat := 4
  /-- attempts of one request chain, only before `released` -/
  maxAttempts : Nat := 2
  /-- cap on reservation REQUESTS per cluster per window (not on nodes) -/
  maxRequestsPerWindow : Nat := 2
  requestWindowMs : Nat := 86400000
  holdMs : Nat := 3600000
  stealGraceMs : Nat := 30000
  boundMaxMs : Nat := 7200000
  priority : Int := -5
  priorityClass : String := "flare-reservation"
  image : String := "registry.k8s.io/pause:3.9"
  deriving Repr

def labelReservation : String := "flare.gree.net/reservation"
def labelFor : String := "flare.gree.net/reservation-for"
def labelAttempt : String := "flare.gree.net/reservation-attempt"
def safeToEvict : String := "cluster-autoscaler.kubernetes.io/safe-to-evict"

/-- a pod of the reservation (the unlabelled placed-pod pages see it too) -/
def isReservationPod (p : PodFact) : Bool := p.labels.any (·.1 == labelReservation)

/-- the reservation made for `pod` -/
def isReservationFor (p : PodFact) (pod : String) : Bool := p.labels.lookup labelFor == some pod

/-- The pods the plan of `pod` counts: its own reservation is NOT counted (the
    room is for it), every other reservation is (it holds its node: no double
    count of the room, §4.4(2)). -/
def excludeOwnReservation (placed : List PodFact) (pod : String) : List PodFact :=
  placed.filter fun p => !isReservationFor p pod

/-- "<cluster>-rsv-<podUid8>-<attempt>": deterministic, so a second creation adopts -/
def rsvName (cluster podUid : String) (attempt : Nat) : String :=
  s!"{cluster}-rsv-{podUid.take 8}-{attempt}"

-- ═══════════════════════════════════════════════════════════════════════
-- The trigger: capacity only (§2.3)
-- ═══════════════════════════════════════════════════════════════════════

inductive Capacity where
  | trigger
  | no (why : String)
  deriving Repr, BEq

def vnodeName : String := "flare-reservation-virtual-node"

/-- the wording of `nodeReject` for a lack of capacity (a bigger pool would help) -/
def capacityReason (w : String) : Bool :=
  w == "without the free cpu the pod requests" || w == "without the free memory the pod requests"
    || w == "full (pod count)" || w == "excluded by the pod's required podAntiAffinity"

/-- A new node of the pool the pod is on: the source node's shape, Ready,
    schedulable, no pods. `dsCpuM` / `dsMemB`: what the source node's
    DaemonSet / kube-system residents request (a new node has them too, §10.1).
    Its hostname label is its own (a hostname anti-affinity must not see the
    pods of the node it copies). -/
def virtualNode (src : NodeFact) (dsCpuM dsMemB : Nat) : NodeFact :=
  { src with
    name := vnodeName, ready := true, unschedulable := false,
    -- the source is cordoned, so the node lifecycle controller put the condition taints
    -- (node.kubernetes.io/unschedulable, not-ready, ...) on it; a new Ready node has none
    -- (pool taints, e.g. a dedicated one, are kept)
    taints := src.taints.filter fun t => !t.key.startsWith "node.kubernetes.io/",
    labels := (src.labels.filter (·.1 != "kubernetes.io/hostname")) ++ [("kubernetes.io/hostname", vnodeName)],
    cpuM := src.cpuM - dsCpuM, memB := src.memB - dsMemB }

/-- Nodes whose pods the capacity-only judgement needs (`podNodesNeeded`, with
    the virtual node counted so its zone's pods are read for a zone term). -/
def capacityNeededNodes (nodes : List NodeFact) (pod : PodFact) (srcNode : String) (dsCpuM dsMemB : Nat) : List String :=
  match nodes.find? (·.name == srcNode) with
  | none => podNodesNeeded nodes pod
  | some s => (podNodesNeeded (nodes ++ [virtualNode s dsCpuM dsMemB]) pod).filter (· != vnodeName)

/-- What the DaemonSet / kube-system residents of `node` request (cpu m, memory B):
    a new node of the pool carries them too (§10.1). Our own pods are not residents. -/
def daemonRequests (placed : List PodFact) (node : String) : Nat × Nat :=
  let rs := placed.filter fun p =>
    !p.done && p.node == node && !isReservationPod p && (p.daemon || p.«namespace» == "kube-system")
  (rs.foldl (fun a p => a + p.cpuM) 0, rs.foldl (fun a p => a + p.memB) 0)

/-- the volume's own placement terms on a node (keep: the PV's; reseed: the class's) -/
private def volumeFits (vols : Except String (List VolRead)) (n : NodeFact) : Bool :=
  match vols with
  | .error _ => false
  | .ok vs =>
    let keepOk := vs.all fun v => match v.pv with
      | .ok p => termsHold p.affinity n.labels n.name
      | .error _ => false
    -- the class's topology counts only where a reseed is possible at all
    let topoOk := (assess vs).plan.isSome && (match vs with
      | [v] => match v.sc with | .ok sc => termsHold sc.allowedTopologies n.labels n.name | .error _ => false
      | _ => false)
    keepOk || topoOk

/-- Is the block of `planMove` ONLY a lack of capacity? All three hold: (1) the
    real nodes block the move; (2) the same plan with the virtual node is not
    blocked and offers it (so taints, selectors, required affinity, requests,
    required anti-affinity and the volume checks pass there); (3) at least one
    REAL node is rejected only for a capacity-class reason and is otherwise
    right for the volume. A cluster whose other nodes are NotReady / tainted /
    in another zone does not qualify. Volumes unreadable, a node-local claim,
    unreadable requests never trigger. -/
def capacityOnly (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact)
    (vols : Except String (List VolRead)) (srcNode : String) (dsCpuM dsMemB : Nat) : Capacity :=
  match nodes.find? (·.name == srcNode) with
  | none => .no s!"the pod's node {srcNode} could not be read"
  | some src =>
    let plan0 := planMove nodes pod placed vols
    match plan0.choice with
    | .blocked _ =>
      let v := virtualNode src dsCpuM dsMemB
      let nodes' := nodes ++ [v]
      let plan1 := planMove nodes' pod placed vols
      match plan1.choice with
      | .blocked w => .no s!"even a new node of this shape would not take the pod: {w}"
      | _ =>
        if !(plan1.candidates nodes' pod placed).contains vnodeName then
          .no "a new node of this shape is not among the nodes the plan offers"
        else
          let real := nodes.filter fun n => n.name != srcNode
          if real.any fun n => match nodeReject nodes pod placed n with
              | some w => capacityReason w && volumeFits vols n
              | none => false
          then .trigger
          else .no "no node is short of capacity only (the others are NotReady, tainted, cordoned or in another zone)"
    | _ => .no "the pod has a place"

-- ═══════════════════════════════════════════════════════════════════════
-- The candidate (§2.2)
-- ═══════════════════════════════════════════════════════════════════════

/-- why a candidate cannot start for a reason OTHER than its plan (as `next`) -/
def otherBlock (cfg : Config) (c : Cand) : Option String :=
  if !c.movable then some "the pod is not Ready or is terminating"
  else if c.role == "master" && c.successor.isNone then
    some "no caught-up replica on an uncordoned node to take the master over"
  else startBlock cfg c.role [c.node] c.others

/-- The candidate `next` would start next when no move is active: the first, in
    its order, that nothing but its plan blocks — and only when its plan is
    blocked. We never buy a node for a move that could not start for another
    reason; an earlier candidate that can start goes first and asks for nothing. -/
def reservationCandidate (cfg : Config) (l : Ledger) (cordoned : List String) (cs : List Cand) : Option Cand :=
  if l.active.isSome then none
  else
    let cands := cs.filter fun c => cordoned.contains c.node
      && !(l.moves.any fun m => m.pod == c.pod && (!m.finished || (m.phase == .done && m.podUid == c.uid)))
    let sorted := (cands.toArray.qsort fun a b =>
      let ra := if a.role == "master" then 1 else 0
      let rb := if b.role == "master" then 1 else 0
      if ra != rb then ra < rb else a.pod < b.pod).toList
    match sorted.find? fun c => (otherBlock cfg c).isNone with
    | some c => (match c.plan.choice with | .blocked _ => some c | _ => none)
    | none => none

-- ═══════════════════════════════════════════════════════════════════════
-- Request units and the request itself (§5)
-- ═══════════════════════════════════════════════════════════════════════

/-- units of `cluster` in the window (atMs ≥ now − window) -/
def _root_.FlareOperator.NodeMove.Ledger.windowUnits (l : Ledger) (cluster : String) (now window : Nat) : List ReqUnit :=
  l.reqHistory.filter fun u => u.cluster == cluster && u.atMs + window >= now

/-- The attempt number of a NEW request for `podUid`: above every attempt the
    history or any record (live, gone, held) names for it. The key
    (cluster, podUid, attempt) of an earlier attempt is therefore never reused:
    an uncordon followed by a cordon, a request after a pruned record. -/
def _root_.FlareOperator.NodeMove.Ledger.nextAttempt (l : Ledger) (cluster podUid : String) : Nat :=
  let a1 := (l.reqHistory.filter fun u => u.cluster == cluster && u.podUid == podUid).map (·.attempt)
  let a2 := (l.reservations.filter fun r => r.podUid == podUid).map (·.attempt)
  ((a1 ++ a2).foldl max 0) + 1

/-- Consume the unit of (cluster, podUid, attempt). The ONLY case that skips
    the consumption is the very same attempt already in the history (a resumed
    attempt, counted once); anything else counts, and past the cap is refused.
    Entries older than the window are dropped by the write that appends. -/
def _root_.FlareOperator.NodeMove.Ledger.consume (cfg : Cfg) (l : Ledger) (cluster podUid : String) (attempt now : Nat) : Except String Ledger :=
  if l.reqHistory.any fun u => u.cluster == cluster && u.podUid == podUid && u.attempt == attempt then .ok l
  else
    let n := (l.windowUnits cluster now cfg.requestWindowMs).length
    if n >= cfg.maxRequestsPerWindow then
      .error s!"capacity reservation not made: {n} reservation request(s) were already made in the last {cfg.requestWindowMs / 3600000} h (reserveCapacity.maxRequestsPerWindow {cfg.maxRequestsPerWindow})"
    else
      let kept := l.reqHistory.filter fun u => u.atMs + cfg.requestWindowMs >= now
      .ok { l with reqHistory := kept ++ [{ cluster, podUid, attempt, atMs := now }] }

def _root_.FlareOperator.NodeMove.Ledger.reqCount (l : Ledger) (cfg : Cfg) (cluster : String) (now : Nat) : Nat :=
  (l.windowUnits cluster now cfg.requestWindowMs).length

def _root_.FlareOperator.NodeMove.Ledger.rsvFor (l : Ledger) (podUid : String) : Option Reservation :=
  l.reservations.find? fun r => r.podUid == podUid && r.phase != .gone

def _root_.FlareOperator.NodeMove.Ledger.upsertRsv (l : Ledger) (r : Reservation) : Ledger :=
  { l with reservations :=
      if l.reservations.any (·.id == r.id) then l.reservations.map (fun x => if x.id == r.id then r else x)
      else l.reservations ++ [r] }

inductive Request where
  | none
  | skipped (why : String)
  /-- the ledger to persist: the unit is consumed and the reservation is
      recorded as `requested`, in one write, before the pod is made -/
  | made (l : Ledger) (r : Reservation)
  deriving Repr

/-- Decide a request for candidate `c` (the trigger of §2 has already been
    judged: switch on, `reservationCandidate`, `capacityOnly`). `othersTotal`:
    reservation pods of the operator's other FlareClusters. -/
def _root_.FlareOperator.NodeMove.Ledger.request (cfg : Cfg) (cluster : String) (l : Ledger) (c : Cand) (now gen othersTotal : Nat) : Request :=
  let existing := l.rsvFor c.uid
  -- a live record, or a held one whose hold is not over, means: nothing new
  if !cfg.enabled || existing.any (fun r => r.live || (r.phase == .held && r.holdUntilMs > now)) then .none
  else
    let inFlight := (l.reservations.filter fun r => r.phase == .requested || r.phase == .waiting).length
    let live := (l.reservations.filter (·.live)).length
    if inFlight >= cfg.maxInFlight then
      .skipped s!"capacity reservation not made: {inFlight} already in flight (reserveCapacity.maxInFlight {cfg.maxInFlight})"
    else if live >= cfg.maxPerCluster then
      .skipped s!"capacity reservation not made: {live} reservation(s) of this cluster exist (reserveCapacity.maxPerCluster {cfg.maxPerCluster})"
    else if live + othersTotal >= cfg.maxTotal then
      .skipped s!"capacity reservation not made: {live + othersTotal} reservation(s) exist in total (reserveCapacity.maxTotal {cfg.maxTotal})"
    else
      let attempt := l.nextAttempt cluster c.uid
      match l.consume cfg cluster c.uid attempt now with
      | .error why => .skipped why
      | .ok l1 =>
        let r : Reservation :=
          { id := s!"rv{l.seq + 1}-{c.uid.take 8}", pod := c.pod, podUid := c.uid, node := c.node, attempt,
            podName := rsvName cluster c.uid attempt, phase := .requested, createdMs := now, phaseMs := now,
            deadlineMs := now + cfg.waitTimeoutMs, gen, reason := "requested" }
        .made (({ l1 with seq := l.seq + 1 } : Ledger).upsertRsv r) r

/-- A held record that stops a new request: its reason extends the candidate's blocked text. -/
def _root_.FlareOperator.NodeMove.Ledger.heldNote (l : Ledger) (podUid : String) (now : Nat) : Option String :=
  (l.reservations.find? fun r => r.podUid == podUid && r.phase == .held && r.holdUntilMs > now).map (·.reason)

/-- Drop the finished records: `gone` after `keepMs`, `held` once its hold is over. -/
def _root_.FlareOperator.NodeMove.Ledger.pruneReservations (l : Ledger) (now : Nat) (keepMs : Nat := 600000) : Ledger :=
  { l with reservations := l.reservations.filter fun r =>
      match r.phase with
      | .gone => now < r.phaseMs + keepMs || (r.watch && now < r.phaseMs + violationStopMs)
      | .held => now < r.holdUntilMs || now < r.phaseMs + keepMs
      | _ => true }

/-- the move started: link the live reservation of its pod -/
def _root_.FlareOperator.NodeMove.Ledger.linkMove (l : Ledger) (podUid moveId : String) : Ledger :=
  { l with reservations := l.reservations.map fun r =>
      if r.podUid == podUid && r.live && r.moveId.isEmpty then { r with moveId } else r }

-- ═══════════════════════════════════════════════════════════════════════
-- Priority guard (§9.1)
-- ═══════════════════════════════════════════════════════════════════════

/-- `R` is made only when its priority is strictly below the flared pod's -/
def priorityGuard (rsvPriority flaredPriority : Int) : Option String :=
  if rsvPriority < flaredPriority then none
  else some s!"the reservation's priority {rsvPriority} is not below the flared pod's priority {flaredPriority}"

-- ═══════════════════════════════════════════════════════════════════════
-- The reservation Pod (§4.1, §4.2)
-- ═══════════════════════════════════════════════════════════════════════

/-- The node terms of the reservation: the cross product of the flared pod's
    required terms and the volume's (OR of AND), cut at 16 (`none`: too many). -/
def crossTerms (podTerms volTerms : List (List Req)) : Option (List (List Req)) :=
  match podTerms, volTerms with
  | [], [] => some []
  | ts, [] => if ts.length > 16 then none else some ts
  | [], vs => if vs.length > 16 then none else some vs
  | ts, vs => if ts.length * vs.length > 16 then none else some (ts.flatMap fun a => vs.map fun b => a ++ b)

def reqToJson (r : Req) : Json :=
  Json.mkObj ([("key", Json.str r.key), ("operator", Json.str r.op)] ++
    (if r.values.isEmpty then [] else [("values", Json.arr (r.values.map Json.str).toArray)]))

def termToJson (t : List Req) : Json :=
  let ex := t.filter (!·.field)
  let fs := t.filter (·.field)
  Json.mkObj ((if ex.isEmpty then [] else [("matchExpressions", Json.arr (ex.map reqToJson).toArray)]) ++
    (if fs.isEmpty then [] else [("matchFields", Json.arr (fs.map reqToJson).toArray)]))

/-- where the Pod is owned: the FlareCluster (not a controller; the cluster's
    deletion garbage-collects it) -/
structure Owner where
  apiVersion : String := "flare.gree.net/v1alpha1"
  kind : String := "FlareCluster"
  name : String
  uid : String
  deriving Repr

private def getj (j : Json) (path : List String) : Json :=
  (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)).getD Json.null

private def optKV (k : String) (j : Json) : List (String × Json) := if j == Json.null then [] else [(k, j)]

/-- The reservation Pod, built from the LIVE flared pod `live` (its facts `pf`):
    the effective requests, tolerations, nodeSelector, required nodeAffinity ×
    the volume's terms, spread and required anti-affinity verbatim (the
    selectors still select the flared pods, which the reservation is not),
    scheduler, image pull secrets. No volumes, no ports, no probes; priority
    class; grace 0; safe-to-evict false. `volTerms`: the PV's nodeAffinity terms
    (keep) or the class's allowedTopologies (reseed); [] = none. -/
def buildPodJson (cfg : Cfg) (cluster ns : String) (r : Reservation) (owner : Owner)
    (live : Json) (pf : PodFact) (volTerms : List (List Req)) : Except String Json := do
  if !pf.reqUnknown.isEmpty then throw s!"the pod's requests cannot be understood ({pf.reqUnknown})"
  let terms ← match crossTerms pf.affinity volTerms with
    | some t => pure t
    | none => throw "the node terms are too many to combine"
  let anti := getj live ["spec", "affinity", "podAntiAffinity", "requiredDuringSchedulingIgnoredDuringExecution"]
  let affinity := Json.mkObj
    ((if terms.isEmpty then [] else
        [("nodeAffinity", Json.mkObj [("requiredDuringSchedulingIgnoredDuringExecution",
            Json.mkObj [("nodeSelectorTerms", Json.arr (terms.map termToJson).toArray)])])]) ++
     (if anti == Json.null then [] else
        [("podAntiAffinity", Json.mkObj [("requiredDuringSchedulingIgnoredDuringExecution", anti)])]))
  let container := Json.mkObj
    [("name", Json.str "reservation"), ("image", Json.str cfg.image),
     ("resources", Json.mkObj [("requests", Json.mkObj
        [("cpu", Json.str s!"{pf.cpuM}m"), ("memory", Json.str s!"{pf.memB}")])]),
     ("securityContext", Json.mkObj
        [("runAsNonRoot", Json.bool true), ("runAsUser", Json.num 65534), ("readOnlyRootFilesystem", Json.bool true),
         ("allowPrivilegeEscalation", Json.bool false)])]
  let spec := Json.mkObj
    ([("containers", Json.arr #[container]), ("restartPolicy", Json.str "Always"),
      ("terminationGracePeriodSeconds", Json.num 0), ("priorityClassName", Json.str cfg.priorityClass),
      ("automountServiceAccountToken", Json.bool false), ("enableServiceLinks", Json.bool false)] ++
     optKV "tolerations" (getj live ["spec", "tolerations"]) ++
     optKV "nodeSelector" (getj live ["spec", "nodeSelector"]) ++
     (if affinity == Json.mkObj [] then [] else [("affinity", affinity)]) ++
     optKV "topologySpreadConstraints" (getj live ["spec", "topologySpreadConstraints"]) ++
     optKV "schedulerName" (getj live ["spec", "schedulerName"]) ++
     optKV "imagePullSecrets" (getj live ["spec", "imagePullSecrets"]))
  return Json.mkObj
    [("apiVersion", Json.str "v1"), ("kind", Json.str "Pod"),
     ("metadata", Json.mkObj
        [("name", Json.str r.podName), ("namespace", Json.str ns),
         ("labels", Json.mkObj [("app", Json.str "flare-reservation"), (labelReservation, Json.str cluster),
            (labelFor, Json.str r.pod), (labelAttempt, Json.str (toString r.attempt))]),
         ("annotations", Json.mkObj [(safeToEvict, Json.str "false")]),
         ("ownerReferences", Json.arr #[Json.mkObj
            [("apiVersion", Json.str owner.apiVersion), ("kind", Json.str owner.kind), ("name", Json.str owner.name),
             ("uid", Json.str owner.uid), ("controller", Json.bool false), ("blockOwnerDeletion", Json.bool false)]])]),
     ("spec", spec)]

/-- The volume terms the reservation (and `P'`) must carry: keep → the PV's
    nodeAffinity, reseed → the StorageClass's allowedTopologies, else none. -/
def volumeTerms (choice : Choice) (vols : Except String (List VolRead)) : List (List Req) :=
  match vols with
  | .error _ => []
  | .ok vs =>
    match choice with
    | .keep _ => vs.flatMap fun v => match v.pv with | .ok p => p.affinity | .error _ => []
    | .reseed _ _ => (match vs with | [v] => (match v.sc with | .ok sc => sc.allowedTopologies | .error _ => []) | _ => [])
    | _ => []

/-- the pod listing path of the reservations of one cluster, for adoption -/
def reservationSelector (cluster : String) : String := s!"{labelReservation}={cluster}"

-- ═══════════════════════════════════════════════════════════════════════
-- The recreated pod P' on the candidate node (§4.6)
-- ═══════════════════════════════════════════════════════════════════════

inductive Placement where
  | pass
  /-- a modelled constraint refuses `P'` on the node -/
  | rejected (why : String)
  /-- the check cannot say: `kind` is template-unreadable / revision-unknown / kind-not-modelled -/
  | unverified (kind why : String)
  deriving Repr, BEq

/-- What was read to build `P'`: the StatefulSet (an error = the GET failed),
    and the template of the ControllerRevision named by `status.updateRevision`
    (none = it could not be read). -/
structure TemplateRead where
  sts : Except String Json
  revisionTemplate : Option Json := none

private def synthPod (tmpl : Json) (name ns : String) : PodFact :=
  PodFact.ofJson (Json.mkObj
    [("metadata", Json.mkObj [("name", Json.str name), ("namespace", Json.str ns),
        ("labels", (getj tmpl ["metadata", "labels"]))]),
     ("spec", getj tmpl ["spec"]), ("status", Json.mkObj [("phase", Json.str "Pending")])])

private def natOf (j : Json) : Option Nat :=
  match j with | Json.num n => n.toString.toNat? | _ => none

/-- The facts of `P'` — ONLY from a template that was read AND whose revision
    is the one the controller will use for `P'`. Never from the old pod (with
    `updateStrategy: OnDelete` the old pod is pre-update). Errors are
    `(kind, why)`: `template-unreadable` (the GET failed, no template) or
    `revision-unknown` (`status.updateRevision` empty, the generation not yet
    observed, the revision's template not readable or not the one read). -/
def primeFacts (tr : TemplateRead) (podName ns : String) : Except (String × String) PodFact :=
  match tr.sts with
  | .error e => .error ("template-unreadable", s!"the StatefulSet could not be read ({e})")
  | .ok sts =>
    let tmpl := getj sts ["spec", "template"]
    let rev := match getj sts ["status", "updateRevision"] with | Json.str s => s | _ => ""
    let gen := natOf (getj sts ["metadata", "generation"])
    let obsGen := natOf (getj sts ["status", "observedGeneration"])
    if tmpl == Json.null then .error ("template-unreadable", "the StatefulSet has no pod template")
    else if rev.isEmpty then .error ("revision-unknown", "status.updateRevision is empty")
    else if (match gen, obsGen with | some g, some o => decide (o < g) | _, _ => true) then
      .error ("revision-unknown", "the StatefulSet's generation is not yet observed by its controller")
    else match tr.revisionTemplate with
      | none => .error ("revision-unknown", s!"the ControllerRevision {rev} could not be read")
      | some rt =>
        let a := synthPod tmpl podName ns
        let b := synthPod rt podName ns
        if a != b then .error ("revision-unknown", s!"the template read is not the template of revision {rev}")
        else .ok a

private def nsMatch (t : AntiTerm) (self : PodFact) (p : PodFact) : Bool :=
  if t.namespaces.isEmpty then p.«namespace» == self.«namespace» else t.namespaces.contains p.«namespace»

private def domainOf (nodes : List NodeFact) (key : String) (nodeName : String) : Option String :=
  (nodes.find? (·.name == nodeName)).bind (·.labels.lookup key)

/-- The recreated pod `prime` on node `target`, in a world where every
    reservation and the old pod (the pod of the same name) are removed and
    `prime` is added. Modelled: node filters and free requests, required
    anti-affinity both ways, required podAffinity, hard topology spread with
    `prime` itself counted (the self-match), the volume's terms. A hard
    constraint of another kind is `unverified`: never released on "R fits". -/
def placementCheck (nodes : List NodeFact) (placed : List PodFact) (prime : PodFact) (target : String)
    (volTerms : List (List Req)) : Placement :=
  if !prime.unmodelled.isEmpty then
    .unverified "kind-not-modelled" s!"the recreated pod has a hard constraint the check does not model: {String.intercalate "; " prime.unmodelled}"
  else if !prime.reqUnknown.isEmpty then
    .unverified "kind-not-modelled" s!"the recreated pod's requests cannot be understood ({prime.reqUnknown})"
  else match nodes.find? (·.name == target) with
  | none => .rejected s!"node {target} no longer exists"
  | some n =>
    let counted := placed.filter fun p => !p.done && !isReservationPod p
      && !(p.name == prime.name && p.«namespace» == prime.«namespace»)
    let matchSel := fun (sel : Option (List Req)) (p : PodFact) =>
      match sel with | some s => s.all (·.holds p.labels "") | none => false
    let nodeTv := fun (key : String) => n.labels.lookup key
    -- 1. node filters, free requests, pod count, required anti-affinity (the incoming pod's)
    match nodeOnlyReject prime n with
    | some w => .rejected s!"node {target} is {w}"
    | none =>
    match nodePodReject nodes prime counted n with
    | some w =>
      if w == "holding a pod whose requests cannot be understood"
      then .unverified "kind-not-modelled" s!"node {target} holds a pod whose requests cannot be understood"
      else .rejected s!"node {target} is {w}"
    | none =>
    -- 2. the existing pods' required anti-affinity against the recreated pod
    let symHit := counted.any fun p =>
      !p.node.isEmpty && p.anti.any fun t =>
        match t.selector, nodeTv t.topologyKey with
        | some sel, some tv =>
          nsMatch t p prime && sel.all (·.holds prime.labels "")
            && domainOf nodes t.topologyKey p.node == some tv
        | _, _ => false
    if symHit then .rejected s!"an existing pod's required podAntiAffinity excludes the recreated pod from node {target}'s domain"
    else if !termsHold volTerms n.labels n.name then .rejected s!"node {target} is outside the volume's placement terms"
    else
    -- 3. required podAffinity
    let affBad := prime.podAff.find? fun t =>
      match t.selector with
      | none => true
      | some sel =>
        match nodeTv t.topologyKey with
        | none => true
        | some tv =>
          let hits := counted.filter fun p => !p.node.isEmpty && nsMatch t prime p && sel.all (·.holds p.labels "")
          let inDomain := hits.any fun p => domainOf nodes t.topologyKey p.node == some tv
          let selfOk := hits.isEmpty && sel.all (·.holds prime.labels "")
          !(inDomain || selfOk)
    if let some t := affBad then .rejected s!"the recreated pod's required podAffinity (topologyKey {t.topologyKey}) is not satisfied on node {target}"
    else
    -- 4. hard topology spread, the recreated pod counted
    let spreadBad := (prime.spread.filter (·.hard)).findSome? fun c =>
      match nodeTv c.topologyKey with
      | none => some s!"node {target} has no label {c.topologyKey} (topologySpreadConstraint)"
      | some tv =>
        let eligible := nodes.filter fun m =>
          (m.labels.lookup c.topologyKey).isSome
            && prime.nodeSelector.all (fun (k, v) => m.labels.lookup k == some v)
            && termsHold prime.affinity m.labels m.name
        let doms := (eligible.filterMap (·.labels.lookup c.topologyKey)).eraseDups
        let count := fun (d : String) =>
          (counted.filter fun p => p.«namespace» == prime.«namespace» && matchSel c.selector p
            && (eligible.any fun m => m.name == p.node && m.labels.lookup c.topologyKey == some d)).length
        let mn := match doms.map count with | [] => 0 | x :: xs => xs.foldl min x
        let self := if matchSel c.selector prime then 1 else 0
        if count tv + self > mn + c.maxSkew then
          some s!"hard topologySpreadConstraint on {c.topologyKey} (maxSkew {c.maxSkew}): with the recreated pod counted, node {target}'s domain {tv} would hold {count tv + self} against a minimum of {mn}"
        else none
    match spreadBad with
    | some w => .rejected w
    | none => .pass

-- ═══════════════════════════════════════════════════════════════════════
-- The state machine of one record (§3, §4.4, §5, §6)
-- ═══════════════════════════════════════════════════════════════════════

/-- the reservation pod as read -/
structure RsvPod where
  uid : String
  /-- Pending / Running / Succeeded / Failed -/
  phase : String
  terminating : Bool := false
  node : String := ""
  /-- its requests are the flared pod's now -/
  reqMatch : Bool := true
  deriving Repr, BEq, Inhabited

/-- the pod now holding the flared pod's name (the old one, or the recreated `P'`) -/
structure CurPodView where
  uid : String
  /-- spec.nodeName ("" = not bound) -/
  node : String := ""
  unschedulable : Bool := false
  ageMs : Nat := 0
  /-- P' bound: the §4.6 check re-run with the real placed pods says it violates a constraint -/
  violation : Option String := none
  /-- P' bound: the check could be made this pass (false = a read failed: neither a violation nor "no
      violation" is known; it is read again) -/
  checked : Bool := true
  deriving Repr, BEq, Inhabited

structure RsvObs where
  nowMs : Nat
  gen : Nat := 0
  /-- reserveCapacity and nodeReplacement are both on -/
  enabled : Bool := true
  rpod : Option RsvPod := none
  /-- the node of the record is still cordoned -/
  cordoned : Bool := true
  cur : Option CurPodView := none
  /-- the phase of the move for the record's pod uid (none = no move) -/
  movePhase : Option Phase := none
  /-- bound: the node is Ready and schedulable and the plan, with R excluded for
      this pod, still offers it (§4.4 b) -/
  roomOk : Bool := true
  /-- requested, pod missing: the candidate is still blocked (a recreate is justified) -/
  stillBlocked : Bool := true
  deriving Repr

inductive RsvAction where
  | create
  | deletePod (uid : String)
  /-- a new attempt: the unit is consumed (CAS) before the pod is made -/
  | retry
  | notify (kind text : String)
  deriving Repr, BEq

/-- P1: the room a reservation-dependent step relies on is confirmed by a read of THIS pass.
    `read`: none = the LIST failed; some none = the list has no such pod; some (some p) = the pod as read.
    none result = confirmed (the recorded UID, Running, not terminating, on the bound node); some = why not:
    the old pod is kept (no start, no release). -/
def roomUnconfirmed (r : Reservation) (read : Option (Option RsvPod)) : Option String :=
  if r.phase != .bound then some s!"the reservation record is {r.phase}, not bound"
  else match read with
    | none => some "the reservation pods could not be listed this pass"
    | some none => some s!"reservation pod {r.podName} is not there"
    | some (some p) =>
      if r.rsvUid.isEmpty || p.uid != r.rsvUid then some s!"reservation pod {r.podName} is not the recorded one (uid {p.uid}, recorded {r.rsvUid})"
      else if p.terminating then some s!"reservation pod {r.podName} is terminating"
      else if p.phase != "Running" then some s!"reservation pod {r.podName} is {p.phase}, not Running"
      else if p.node != r.boundNode then some s!"reservation pod {r.podName} runs on {p.node}, not on {r.boundNode}"
      else none

/-- Point 1 is not skipped: a pod whose reservation is still `requested` / `waiting` (no move linked, no room bound) does
    not start its move although the planner meanwhile finds room (often the node the autoscaler added for `R`, before
    `R` is bound to it). It starts once `R` is bound and point 1 has passed; a record that times out is `held`, and the
    move is planned as before. none = the reservation does not hold the start back; some = why the old pod stays. -/
def startWaitsForBind (r : Reservation) : Option String :=
  if r.moveId.isEmpty && (r.phase == .requested || r.phase == .waiting) then
    some s!"capacity reservation {r.podName} is {r.phase}: the move starts once it is bound and the placement of the recreated pod is checked"
  else none

private def lostPod (p : RsvPod) : Bool := p.terminating || p.phase == "Succeeded" || p.phase == "Failed"

private def movePast (o : RsvObs) : Bool :=
  o.movePhase.any fun p => p == .released || p == .deleted || p == .resyncing || p == .reseeding || p == .done

/-- One step of a record. Pure: the caller persists the returned record (CAS)
    and only then carries out the actions. `retry` returns the record already
    set to the next attempt; `Ledger.stepReservation` consumes its unit. -/
def rsvStep (cfg : Cfg) (cluster : String) (r : Reservation) (o : RsvObs) : Reservation × List RsvAction :=
  let now := o.nowMs
  let del : List RsvAction := match o.rpod with
    | some p => if p.terminating || p.uid.isEmpty then [] else [.deletePod p.uid]
    | none => []
  let gone := fun (why : String) =>
    ({ r with phase := .gone, phaseMs := now, reason := why, gen := o.gen }, del)
  let held := fun (why : String) (extra : List RsvAction) =>
    ({ r with phase := .held, phaseMs := now, holdUntilMs := now + cfg.holdMs, reason := why, gen := o.gen }, del ++ extra)
  let released := movePast o
  let prime := o.cur.filter (·.uid != r.podUid)
  let srcHere := o.cur.any (·.uid == r.podUid)
  -- what is seen of P' after R's room is handed over (§4.4 (4)): never a second R. A bound P' whose check could
  -- not be made stays unjudged (read again, not cached as "no violation"); a violation holds the record (`held`,
  -- `violation` set: the move is stopped and no move starts, see `Ledger.stepReservation`).
  let afterHand := fun (r' : Reservation) (extra : List RsvAction) =>
    match prime with
    | none => (r', extra)
    | some p =>
      if !p.node.isEmpty then
        if !p.checked then (r', extra)
        else match p.violation with
          | some v =>
            ({ r' with phase := .held, phaseMs := now, holdUntilMs := now + violationStopMs, watch := false,
                       violation := v, gen := o.gen,
                       reason := s!"the recreated pod was bound to {p.node} in violation of: {v}" },
             extra ++ [.notify "PlacementViolation" s!"the recreated pod {r.pod} was bound to {p.node} in violation of: {v}; no new reservation is made; the move is stopped (STUCK) and no further move starts for {violationStopMs / 3600000} h"])
          | none => ({ r' with watch := false }, extra)
      else if p.unschedulable && p.ageMs >= cfg.stealGraceMs then
        (r', extra ++ [.notify "Stolen" s!"the recreated pod {r.pod} is still Unschedulable {p.ageMs / 1000} s after its reservation's room was handed over; it is itself the autoscaler's demand, no second reservation is made"])
      else (r', extra)
  let lost : Reservation × List RsvAction :=
    if released then gone "the reservation was lost after the old pod was released; no new attempt"
    else if r.tries < cfg.maxAttempts then
      let a := r.attempt + 1
      ({ r with phase := .requested, attempt := a, tries := r.tries + 1, podName := rsvName cluster r.podUid a,
                rsvUid := "", boundNode := "", phaseMs := now, deadlineMs := now + cfg.waitTimeoutMs, gen := o.gen,
                reason := s!"the reservation pod was lost before the release (attempt {r.attempt}); asking again (attempt {a})" },
       del ++ [.retry])
    else held s!"the reservation was lost {r.tries} time(s) before the release; no more attempts (reserveCapacity.maxAttempts {cfg.maxAttempts})" []
  match r.phase with
  | .gone => if r.watch then afterHand r del else (r, del)
  | .held =>
    if !r.violation.isEmpty then (r, del)
    else if !o.enabled then gone "the reservation switch is off"
    else if !o.cordoned && srcHere then gone "uncordoned: the hold is reset"
    else (r, del)
  | .handoff =>
    if !o.enabled then gone "the reservation switch is off"
    else
      match o.rpod with
      | none => afterHand { r with phase := .gone, phaseMs := now, watch := true, reason := "collected; the recreated pod holds the room", gen := o.gen } []
      | some _ => afterHand r del
  | _ =>
    if !o.enabled then gone "the reservation switch is off"
    else if prime.isSome then
      if released then
        afterHand { r with phase := .handoff, phaseMs := now, gen := o.gen, watch := true,
                           reason := "the recreated pod exists: the reservation is collected (its room is the pod's)" }
          (del ++ [.notify "Released" s!"the recreated pod {r.pod} exists; reservation {r.podName} is deleted and its room is the pod's"])
      else gone "the pod was replaced (not by this move)"
    else if !srcHere then
      if released && o.rpod.any (fun p => !lostPod p) then (r, [])
      else gone (if released then "the old pod is gone and the reservation is lost; nothing is re-requested" else "the pod no longer exists")
    else if o.movePhase == some .cancelled then gone "the move was cancelled"
    else if o.movePhase == some .done then gone "the move is done"
    else if !released && !o.cordoned then gone "uncordoned"
    else match r.phase with
      | .requested =>
        if r.deadlineMs > 0 && now >= r.deadlineMs then
          held s!"capacity reservation timed out after {cfg.waitTimeoutMs / 1000} s (the autoscaler added no node that fits: at its maximum, quota, stockout, or no node group matches the pod); add a node by hand or raise the autoscaler maximum"
            [.notify "Timeout" s!"capacity reservation for {r.pod} timed out"]
        else match o.rpod with
          | some p => if lostPod p then lost else ({ r with phase := .waiting, phaseMs := now, rsvUid := p.uid, gen := o.gen, reason := "waiting for a node" }, [])
          | none => if o.stillBlocked && !released then (r, [.create]) else gone "the candidate is no longer blocked; the reservation is not recreated"
      | .waiting =>
        match o.rpod with
        | none => lost
        | some p =>
          if lostPod p then lost
          else if p.phase == "Running" && !p.node.isEmpty then
            ({ r with phase := .bound, phaseMs := now, boundNode := p.node, rsvUid := p.uid, gen := o.gen,
                      reason := s!"running on {p.node}" },
             [.notify "NodeReady" s!"reservation {r.podName} runs on node {p.node}; the move of {r.pod} is planned again with this room"])
          else if r.deadlineMs > 0 && now >= r.deadlineMs then
            held s!"capacity reservation timed out after {cfg.waitTimeoutMs / 1000} s (the autoscaler added no node that fits: at its maximum, quota, stockout, or no node group matches the pod); add a node by hand or raise the autoscaler maximum"
              [.notify "Timeout" s!"capacity reservation for {r.pod} timed out after {cfg.waitTimeoutMs / 1000} s"]
          else if r.rsvUid != p.uid then ({ r with rsvUid := p.uid }, [])
          else (r, [])
      | .bound =>
        match o.rpod with
        | none => lost
        | some p =>
          -- `reqMatch`/`roomOk` are the plan's judgement BEFORE the release (the plan is the old pod's, with R excluded). Once
          -- the move is past `released` the old pod is being re-seeded (volume Retain, claim deleted ...): the plan changes with
          -- it and no longer says anything about R. R holds the room until the hand-off; only R itself being lost
          -- (terminating/finished, or not on the bound node) ends it.
          if lostPod p || p.node != r.boundNode || (!released && (!p.reqMatch || !o.roomOk)) then lost
          else if now >= r.phaseMs + cfg.boundMaxMs then
            held s!"the reservation was bound for over {cfg.boundMaxMs / 1000} s without the move landing; deleted (the move is not released)" []
          else (r, [])
      | _ => (r, [])

/-- Step a record and write the result into the ledger. A `retry` consumes the
    new attempt's unit HERE (the same write that records the attempt, before
    its pod exists); past the cap the record is held with the cap text. -/
def _root_.FlareOperator.NodeMove.Ledger.stepReservation (cfg : Cfg) (cluster : String) (l : Ledger) (r : Reservation) (o : RsvObs) :
    Ledger × List RsvAction :=
  let (r', acts) := rsvStep cfg cluster r o
  -- a violation just found: the move of this record stops (stuck, never released); `next` starts none while it holds
  let l := if r'.violation.isEmpty || !r.violation.isEmpty then l
    else { l with moves := l.moves.map fun m =>
             if m.id == r.moveId && !r.moveId.isEmpty then m.haltForViolation o.nowMs r'.violation else m }
  if acts.contains .retry then
    match l.consume cfg cluster r'.podUid r'.attempt o.nowMs with
    | .ok l1 => (l1.upsertRsv r', acts)
    | .error why =>
      let h : Reservation := { r' with phase := .held, phaseMs := o.nowMs, holdUntilMs := o.nowMs + cfg.holdMs, reason := why }
      (l.upsertRsv h, (acts.filter fun a => a != .retry) ++ [.notify "Skipped" why])
  else (l.upsertRsv r', acts)

end FlareOperator.CordonReservation

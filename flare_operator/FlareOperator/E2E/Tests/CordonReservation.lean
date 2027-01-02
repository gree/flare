/-
  E2E/Tests/CordonReservation.lean — the cordon capacity reservation
  (docs/design-cordon-reservation.md rev 3 §12, scenarios E1-E18; issue
  flare-cordon-autoscale-reservation).

  kind has no cluster autoscaler, so a FAKE one stands in (`FakeCa`, a loop in
  the test process). The data workers at the end of the list are STANDBY nodes:
  tainted `flare-e2e/standby=true:NoSchedule`, so no flared pod schedules there
  and a cordon of a worker with a pod finds no spare node. The fake CA behaves
  like the real one where the feature depends on it:

  * scale-up: a pod that is Pending and Unschedulable, with a priority at or
    above its expendable cutoff (default -10), makes it take the taint off a
    standby node after `delaySec` (one node per pod, at most `maxNodes` up at a
    time, none when `refuse`);
  * scale-down: a node it released, or a cordoned worker, that holds nothing but
    DaemonSet pods for `scaleDownSec` is tainted again; a node with a pod that
    carries `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` (the
    reservation) is never taken away;
  * it counts what it released (`releasedTotal`), the test reports it.

  The suites run on the FIVE-worker kind (.github/kind/multinode5-standby.yaml, whose last
  two workers register already tainted): three flared pods on three workers, two
  standby. They need kind and cannot run in the build container; CI runs them
  (legs `node-ops-cordon-reservation[-b|-c|-d|-e]`).

  The precondition "no spare node" is decided by `requireNoSpare` from the nodes
  and the pods: a node that is schedulable, not standby-tainted and holds no
  flared pod. (Run 51624039795: every scenario stopped at a "spare node" check
  that used the generic placement's `spare` = every data worker but the two of
  partition 0 — it counted the third pod's worker and the two tainted standby
  nodes, so it failed with the taint holding: the operator's own readiness
  event in the same logs says "2 node(s) tainted flare-e2e/standby:NoSchedule".)
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.ProxyMoveEvidence
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.CordonReservation

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

/-! ## The fake cluster autoscaler -/

structure CaState where
  /-- nodes it may have up at the same time -/
  maxNodes : Nat := 1
  /-- seconds between seeing a pending pod and releasing a node for it -/
  delaySec : Nat := 5
  /-- the expendable-pods priority cutoff: pods below it do not trigger a scale-up -/
  cutoff : Int := -10
  /-- never add a node (the pool is at its maximum / out of stock) -/
  refuse : Bool := false
  scaleDownSec : Nat := 45
  /-- the zone the pending pod requires (its nodeSelector); `none` = zones are not looked at -/
  wantZone : Option String := none
  /-- with `wantZone`: first release a standby node of ANOTHER zone (a node the pod cannot use),
      the right one only after another `delaySec` -/
  wrongFirst : Bool := false
  wrongServed : List String := []
  up : List String := []
  releasedTotal : Nat := 0
  scaledDown : Nat := 0
  seen : List (String × Nat) := []
  served : List String := []
  idle : List (String × Nat) := []
  stop : Bool := false
  deriving Inhabited

initialize caState : IO.Ref CaState ← IO.mkRef {}

def standbyTaint : String := "flare-e2e/standby=true:NoSchedule"

def taintNode (n : String) : IO Unit := discard <| kubectl ["taint", "nodes", n, standbyTaint, "--overwrite"]
def untaintNode (n : String) : IO Unit := discard <| kubectl ["taint", "nodes", n, s!"{standbyTaint}-"]

structure CaPod where
  ns : String
  name : String
  node : String
  prio : Int
  phase : String
  safeToEvict : String
  owner : String
  sched : String

def caPods : IO (List CaPod) := do
  match ← kubectl ["get", "pods", "-A", "-o",
      "jsonpath={range .items[*]}{.metadata.namespace}|{.metadata.name}|{.spec.nodeName}|{.spec.priority}|{.status.phase}|{.metadata.annotations.cluster-autoscaler\\.kubernetes\\.io/safe-to-evict}|{.metadata.ownerReferences[0].kind}|{range .status.conditions[?(@.type==\"PodScheduled\")]}{.status}/{.reason}{end}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok out =>
    return (out.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [ns, n, nd, pr, ph, se, ow, sc] =>
        if n.isEmpty then none
        else some { ns, name := n, node := nd, prio := pr.toInt?.getD 0, phase := ph, safeToEvict := se, owner := ow, sched := sc }
      | _ => none

structure CaNode where
  name : String
  tainted : Bool
  cordoned : Bool
  zone : String := ""

def caNodes : IO (List CaNode) := do
  match ← kubectl ["get", "nodes", "-l", "flare-e2e/data=true", "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.spec.taints[*].key}|{.spec.unschedulable}|{.metadata.labels.topology\\.kubernetes\\.io/zone}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok out =>
    return (out.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [n, t, u, z] => if n.isEmpty then none else some { name := n, tainted := containsSubstr t "flare-e2e/standby", cordoned := u == "true", zone := z }
      | _ => none

/-- One pass of the fake autoscaler. -/
def caStep : IO Unit := do
  let st ← caState.get
  let now ← nowSec
  let pods ← caPods
  let nodes ← caNodes
  -- scale-up
  let pending := pods.filter fun p => p.node.isEmpty && p.phase == "Pending" && containsSubstr p.sched "False/Unschedulable" && p.prio ≥ st.cutoff
  for p in pending do
    let key := s!"{p.ns}/{p.name}"
    let st ← caState.get
    let first := (st.seen.find? (·.1 == key)).map (·.2)
    match first with
    | none => caState.modify fun s => { s with seen := (key, now) :: s.seen }
    | some t0 =>
      if now ≥ t0 + st.delaySec && !st.refuse && !st.served.contains key && st.up.length < st.maxNodes then
        let free := nodes.filter fun n => n.tainted && !st.up.contains n.name
        let wrongPhase := st.wrongFirst && !st.wrongServed.contains key
        let pick : Option CaNode := match st.wantZone with
          | none => free.head?
          | some z => if wrongPhase then free.find? (·.zone != z) else free.find? (·.zone == z)
        match pick with
        | some n =>
          untaintNode n.name
          IO.eprintln s!"# fake-ca: scale-up for {key}: node {n.name} (zone {n.zone}) released{if wrongPhase then " (the wrong zone first)" else ""}"
          if wrongPhase then
            -- the pod stays Pending: the same pod is looked at again after another delay
            caState.modify fun s =>
              { s with up := n.name :: s.up
                       wrongServed := key :: s.wrongServed
                       seen := (key, now) :: s.seen.filter (fun e => e.1 != key)
                       releasedTotal := s.releasedTotal + 1 }
          else
            caState.modify fun s => { s with up := n.name :: s.up, served := key :: s.served, releasedTotal := s.releasedTotal + 1 }
        | none => pure ()
  -- scale-down
  let st ← caState.get
  let candidates := nodes.filter fun n => st.up.contains n.name || (n.cordoned && !n.tainted)
  for n in candidates do
    let resident := pods.filter fun p => p.node == n.name && p.owner != "DaemonSet" && p.phase != "Succeeded" && p.phase != "Failed"
    if resident.isEmpty then
      let st ← caState.get
      match st.idle.find? (·.1 == n.name) with
      | none => caState.modify fun s => { s with idle := (n.name, now) :: s.idle }
      | some (_, t0) =>
        if now ≥ t0 + st.scaleDownSec then
          taintNode n.name
          IO.eprintln s!"# fake-ca: scale-down of {n.name}"
          caState.modify fun s => { s with up := s.up.filter (· != n.name), scaledDown := s.scaledDown + 1, idle := s.idle.filter (·.1 != n.name) }
    else
      caState.modify fun s => { s with idle := s.idle.filter (·.1 != n.name) }

def startCa (init : CaState) : IO Unit := do
  caState.set { init with stop := false }
  let _ ← IO.asTask do
    let mut go := true
    while go do
      try caStep catch e => IO.eprintln s!"# fake-ca step failed: {e}"
      IO.sleep 2000
      go := !(← caState.get).stop

def stopCa : IO Unit := caState.modify fun s => { s with stop := true }

/-! ## Fixture -/

def reserveEnv (waitSec : Nat) : List (String × String) :=
  [("FLARE_NODE_REPLACEMENT_RESERVE_CAPACITY", "on"),
   ("FLARE_NODE_REPLACEMENT_RESERVE_WAIT_TIMEOUT_SECONDS", toString waitSec),
   ("FLARE_NODE_REPLACEMENT_RESERVE_STEAL_GRACE_SECONDS", "30"),
   ("FLARE_NODE_REPLACEMENT_RESERVE_HOLD_SECONDS", "600")]

/-- The pods carry a CLAIM (the default class of kind, local-path: a dynamic provisioner, reclaim
    Delete, a PV pinned to its node — `planMove` plans reseed). Not tmpfs: a pod without a claim is
    `noVolume`, which `planMove` never blocks — the move starts, the pod is deleted and its
    replacement goes Pending, and the fake CA adds a node for THAT pod (run 51662803542: E1 "no
    reservation pod", E2 "the pod was replaced", E10 "a node for a pod below its cutoff" — the
    replacement, priority 0, was above the -3 cutoff, not the reservation at -5). The trigger is
    "today's move is blocked for capacity only", and only a pod with a claim has such a move. -/
def cfgOf (name : String) (env : List (String × String)) (operators : Nat := 1) : ClusterConfig :=
  { name := name, «namespace» := s!"flare-{name}", partitions := 1, replicas := 3,
    debugPod := s!"debug-{name}", storageBackend := "rocksdb", useTmpfs := false, usePvc := true,
    drainSeconds := 60, pdbMaxUnavailable := some 1, multiNode := true,
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    operatorReplicas := operators, operatorEnv := env }

/-- E13 / E18 patch the StatefulSet's pod template. The StatefulSet is OnDelete, but the OPERATOR replaces
    pods whose revision is not the template's (`ROLLING: delete <pod>`): the patched template made it delete a
    pod (run 51708022096: rsv-e13-nodes-2 / rsv-e18-nodes-2), which went Pending against the new template
    (spread / 900Gi) and left a worker with no flared pod, so the spare-node precondition failed
    (and the fake CA scaled up for that pod). With the operator's rolling off the running pods stay, the old
    pod fits and only the recreated pod would not — the situation the scenarios describe. -/
def rollingOff : List (String × String) := [("FLARE_OPERATOR_ROLLING", "off")]

def priorityClassYaml : String :=
"apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: flare-reservation
value: -5
preemptionPolicy: Never
globalDefault: false
description: \"cordon capacity reservation (E2E; the chart renders the same)\"
"

/-- the nodes this suite keeps as standby (set by `prepareStandby`) -/
initialize standbyRef : IO.Ref (List String) ← IO.mkRef []

/-- All data workers but the first three are standby (tainted) BEFORE the cluster is deployed. -/
def prepareStandby (keepActive : Nat := 3) : IO (List String) := do
  let ns ← caNodes
  let names := ns.map (·.name)
  let standby := names.drop keepActive
  for n in standby do taintNode n
  standbyRef.set standby
  return standby

def zoneLabel : String := "topology.kubernetes.io/zone"

/-- label the data workers (in name order) with these zones -/
def labelZones (zones : List String) : IO Unit := do
  let names := (← caNodes).map (·.name)
  for (n, z) in names.zip zones do
    discard <| kubectl ["label", "nodes", n, s!"{zoneLabel}={z}", "--overwrite"]

def resetNodes : IO Unit := do
  for n in ← caNodes do
    if n.cordoned then uncordon n.name
    untaintNode n.name
    discard <| kubectl ["label", "nodes", n.name, s!"{zoneLabel}-"]

/-- Flared pods (the cluster's StatefulSet pods) on each node, from the pods as listed. -/
def flaredOn (c : Ctx) (pods : List CaPod) (node : String) : List String :=
  (pods.filter fun p => p.node == node && p.ns == c.cfg.«namespace» && p.owner == "StatefulSet"
      && p.phase != "Succeeded" && p.phase != "Failed").map (·.name)

/-- Data workers a flared pod could be recreated on right now: schedulable, not standby-tainted,
    holding no flared pod. The scenarios need this to be EMPTY (every worker either holds a
    flared pod or is a tainted standby node). -/
def spareNodes (c : Ctx) : IO (List String) := do
  let nodes ← caNodes
  let pods ← caPods
  return (nodes.filter fun n => !n.tainted && !n.cordoned && (flaredOn c pods n.name).isEmpty).map (·.name)

/-- The precondition of every scenario: there is no spare node. Re-applies the standby taint
    on a standby node that lost it (and holds no pod), waits for it, then decides from the
    nodes and the pods; the answer names every node and why it is or is not a spare. -/
def requireNoSpare (c : Ctx) : IO (Except String Unit) := do
  let mut sp ← spareNodes c
  if !sp.isEmpty then
    let stb ← standbyRef.get
    for n in sp do
      if stb.contains n then taintNode n
    discard <| waitForCondition "the standby taint is applied again" 30 (return (← spareNodes c).isEmpty) (pollMs := 2000)
    sp ← spareNodes c
  if sp.isEmpty then return .ok ()
  let nodes ← caNodes
  let pods ← caPods
  let view := String.intercalate "; " (nodes.map fun n =>
    s!"{n.name}: standby-taint={n.tainted} cordoned={n.cordoned} flared={flaredOn c pods n.name}")
  return .error (notSetUp s!"a spare node exists ({sp}), the standby taint of {← standbyRef.get} is not in place or a node holds no pod [{view}]")

/-- On EVERY failure of a reservation scenario: the operator's move / reserve / blocked / readiness lines,
    the nodes (zone, cordon, taints) and the PV node affinity, so that "no reservation pod" names its reason. -/
def rsvFailureDump (cfg : ClusterConfig) : IO Unit := do
  let logs ← kubectlLogsLabel s!"app={cfg.operatorName}" cfg.«namespace» 30000
  let keep := (logs.splitOn "\n").filter fun l =>
    containsSubstr l "NODE MOVE" || containsSubstr l "NODE RESERVE" || containsSubstr l "blocked"
      || containsSubstr l "NotReady" || containsSubstr l "no node can take over"
  IO.eprintln s!"# --- reservation diagnostics: operator lines (NODE MOVE / NODE RESERVE / blocked / readiness) ---"
  for l in keep.reverse.take 40 |>.reverse do IO.eprintln s!"# [operator] {l.take 600}"
  let nodes ← kubectl ["get", "nodes", "-o", "jsonpath={range .items[*]}{.metadata.name}{\" zone=\"}{.metadata.labels.topology\\.kubernetes\\.io/zone}{\" unschedulable=\"}{.spec.unschedulable}{\" taints=\"}{.spec.taints[*].key}{\"\\n\"}{end}"]
  IO.eprintln s!"# nodes (zone / cordon / taint keys):\n{match nodes with | .ok o => o | .error e => e.take 200}"
  let pvs ← kubectl ["get", "pv", "-o", "jsonpath={range .items[*]}{.metadata.name}{\" claim=\"}{.spec.claimRef.name}{\" nodeAffinity=\"}{.spec.nodeAffinity.required.nodeSelectorTerms}{\"\\n\"}{end}"]
  IO.eprintln s!"# PV node affinity:\n{match pvs with | .ok o => o | .error e => e.take 200}"
  let ops ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "-o", "jsonpath={.items[*].spec.containers[*].env}"]
  IO.eprintln s!"# operator env (switch): {match ops with | .ok o => o.take 1500 | .error e => e.take 200}"

def suiteOf (slug : String) (cfg : ClusterConfig) (ca : CaState) (desc : String) (test : Ctx → IO TestResult)
    (withClass : Bool := true) (zones : List String := []) : TestSuite :=
  let c : Ctx := { cfg, suite := s!"cordon-reservation-{slug}", test := slug }
  { name := s!"cordon-reservation-{slug}"
    setup := do
      resetNodes
      let _ ← prepareStandby
      if !zones.isEmpty then labelZones zones
      if withClass then discard <| kubectlApplyStdin priorityClassYaml
      deployCluster cfg
      discard <| waitClusterSettled cfg
      startCa ca
    teardown := do
      stopCa
      -- the cluster first: resetNodes untaints the standby nodes and uncordons, and a pod still
      -- Pending would land on a node the next scenario must find tainted
      cleanupCluster cfg
      resetNodes
      discard <| kubectl ["delete", "priorityclass", "flare-reservation", "--ignore-not-found"]
    onFailure := do
      dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
      rsvFailureDump cfg
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := desc, run := test c }] }

/-! ## Observations -/

def rsvPods (c : Ctx) : IO (List String) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", "flare.gree.net/reservation", "-o",
      "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
  | .ok o => return (o.splitOn "\n").filter (· != "")
  | .error _ => return []

/-- The reservation pods as LISTed; a failed LIST is `.error` (not measured), never read as "no pod". -/
def rsvPodsRead (c : Ctx) : IO (Except String (List String)) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", "flare.gree.net/reservation", "-o",
      "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
  | .ok o => return .ok ((o.splitOn "\n").filter (· != ""))
  | .error e => return .error e

/-- A LIST read as "the reservation pod is deleted": only a LIST that succeeded with no pod; a failed LIST is not. -/
def rsvListDeleted : Except String (List String) → Bool
  | .ok [] => true
  | _ => false

-- the three readings, checked when this file is built: succeeded and empty / succeeded with a pod / failed
example : rsvListDeleted (.ok []) = true := rfl
example : rsvListDeleted (.ok ["rsv-e10-rsv-1"]) = false := rfl
example : rsvListDeleted (.error "the server is unavailable") = false := rfl

/-- Waits up to `secs` for a LIST that succeeds AND has no reservation pod (only that counts as deleted); a failed
    LIST is retried. none = deleted; some = why not: the pod still there, or (the last LIST failed) not measured.
    The operator writes `held` first and deletes the pod after it in the same pass, and the pod takes its grace period,
    so the pod is waited for, not read once right after `held` (CI 52075398990: E10 read it in between). -/
def waitRsvPodsGone (c : Ctx) (secs : Nat) : IO (Option String) := do
  let last ← IO.mkRef (Except.error "no LIST was made" : Except String (List String))
  let gone ← waitForCondition "the reservation pod is deleted after the timeout" secs do
    let r ← rsvPodsRead c
    last.set r
    return rsvListDeleted r
  if gone then return none
  match ← last.get with
  | .ok l => return some s!"the reservation pod was not deleted at the timeout (still listed: {String.intercalate ", " l})"
  | .error e => return some s!"UNMEASURED: the deletion of the reservation pod could not be confirmed (the last LIST failed: {e})"

def rsvRecords (c : Ctx) : IO String := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.nodeMoves.reservations}"] with
  | .ok o => return o
  | .error _ => return ""

def eventsOf (c : Ctx) (reason : String) : IO String := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", s!"reason={reason}", "-o", "jsonpath={.items[*].message}"] with
  | .ok o => return o
  | .error _ => return ""

def eventCount (c : Ctx) (reason : String) : IO Nat := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", s!"reason={reason}", "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
  | .ok o => return ((o.splitOn "\n").filter (· != "")).length
  | .error _ => return 0

def operatorLogs (c : Ctx) : IO String := kubectlLogsLabel s!"app={c.cfg.operatorName}" c.cfg.«namespace» 30000

def podOf (c : Ctx) (name : String) : IO (Option PodRow) := do
  return (← c.pods).bind (·.find? (·.name == name))

/-- The pod of `name` was replaced (uid changed), runs elsewhere than `oldNode` and is Ready. -/
def movedAway (c : Ctx) (name oldUid oldNode : String) : IO Bool := do
  match ← podOf c name with
  | some p => return p.uid != oldUid && p.node != oldNode && !p.node.isEmpty && p.ready && !p.deleting
  | none => return false

structure Target where
  pod : String
  node : String
  uid : String

/-- A replica of the settled cluster, cordoned (no drain yet). -/
def cordonReplica (c : Ctx) : IO (Except String Target) := do
  match ← c.placement with
  | .error e => return .error e
  | .ok p =>
    match ← requireNoSpare c with
    | .error e => return .error e
    | .ok _ => pure ()
    match ← kubectl ["cordon", p.replica.node] with
    | .error e => return .error (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => return .ok { pod := p.replica.name, node := p.replica.node, uid := p.replica.uid }

def operatorUp (c : Ctx) : IO Bool :=
  waitForCondition "the operator is up and past its grace period" 300 do
    return containsSubstr (← operatorLogs c) "grace period over"

def result (fails : List String) : TestResult :=
  if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- Common start: operator settled, a replica's worker cordoned, a drain running in the background. -/
def startMove (c : Ctx) : IO (Except TestResult (Target × String)) := do
  if !(← operatorUp c) then return .error (.fail (notSetUp "the operator did not finish its startup grace period"))
  match ← cordonReplica c with
  | .error e => return .error (.fail e)
  | .ok t =>
    let stem ← startDrain t.node 900
    return .ok (t, stem)

/-! ## E1 success -/

def e1 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E1: reserveCapacity on, the replica's worker cordoned, no spare node, fake CA releases one standby node"]
    let mut fails : List String := []
    let sawRsv ← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)
    if !sawRsv then fails := fails ++ ["no reservation pod was made for a blocked cordon"]
    -- the old pod serves until the room exists
    let uidNow ← podOf c t.pod
    if let some p := uidNow then
      if p.uid != t.uid && (← caState.get).releasedTotal == 0 then
        fails := fails ++ ["the old pod was replaced before the room existed"]
    let moved ← waitForCondition "the pod runs on the node the CA added" 900 (movedAway c t.pod t.uid t.node)
    if !moved then fails := fails ++ [s!"{t.pod} was not recreated on another node in 900 s"]
    let gone ← waitForCondition "no reservation pod or live record is left" 300 do
      let recs ← rsvRecords c
      return (← rsvPods c).isEmpty && !containsSubstr recs "\"requested\"" && !containsSubstr recs "\"waiting\"" && !containsSubstr recs "\"bound\""
    if !gone then fails := fails ++ ["a reservation pod or live record was left after the move"]
    let ca ← caState.get
    c.event s!"fake CA: released {ca.releasedTotal}, scaled down {ca.scaledDown}"
    if ca.releasedTotal != 1 then fails := fails ++ [s!"the fake CA released {ca.releasedTotal} node(s), 1 expected"]
    if (← eventCount c "FlareCordonReservationCreated") != 1 then fails := fails ++ ["not exactly one FlareCordonReservationCreated event"]
    return result fails

/-! ## E2 switch off -/

def e2 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E2: reserveCapacity OFF (default), the same cordon: no reservation, the move is blocked as before"]
    let mut fails : List String := []
    let blocked ← waitForCondition "FlareCordonMoveBlocked" 180 do
      return containsSubstr (← eventsOf c "FlareCordonMoveBlocked") t.pod
    if !blocked then fails := fails ++ ["no FlareCordonMoveBlocked event for the pod"]
    IO.sleep 60000
    if !(← rsvPods c).isEmpty then fails := fails ++ ["a reservation pod exists with the switch off"]
    if (← caState.get).releasedTotal != 0 then fails := fails ++ ["the fake CA added a node with the switch off"]
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the pod was replaced"]
    | none => fails := fails ++ ["the pod is gone"]
    return result fails

/-! ## E3 no node comes -/

def e3 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E3: the fake CA never adds a node (maxNodes 0), waitTimeout 90 s"]
    let mut fails : List String := []
    let held ← waitForCondition "the record is held" 240 do
      return containsSubstr (← rsvRecords c) "\"held\""
    if !held then fails := fails ++ ["the reservation did not time out into `held`"]
    if let some why ← waitRsvPodsGone c 60 then fails := fails ++ [why]
    if (← eventCount c "FlareCordonReservationTimeout") == 0 then fails := fails ++ ["no FlareCordonReservationTimeout event"]
    let metrics ← operatorLogs c
    if !containsSubstr metrics "NODE RESERVE" then fails := fails ++ ["no NODE RESERVE log line"]
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the old pod was touched"]
    | none => fails := fails ++ ["the old pod is gone"]
    -- a node added by hand lets the move run
    caState.modify fun s => { s with maxNodes := 1 }
    let nodes ← caNodes
    match nodes.find? (·.tainted) with
    | some n => untaintNode n.name
    | none => fails := fails ++ ["no standby node left to add by hand"]
    let moved ← waitForCondition "the move runs on the added node" 900 (movedAway c t.pod t.uid t.node)
    if !moved then fails := fails ++ ["the move did not run after a node was added by hand"]
    return result fails

/-! ## E4 operator restart, E5 leader change -/

def killOperators (c : Ctx) (all : Bool) : IO (Option String) := do
  let ns := c.cfg.«namespace»
  match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
  | .error _ => return none
  | .ok o =>
    let names := (o.splitOn "\n").filter (· != "")
    let mut leader : Option String := none
    for n in names do
      let l ← kubectlLogs n ns 5000
      if containsSubstr l "NODE RESERVE" && containsSubstr l "requested" then leader := some n
    let victims := if all then names else (leader.map ([·])).getD []
    for v in victims do discard <| kubectl ["delete", "pod", v, "-n", ns, "--wait=false"]
    return leader

def e4 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E4: the operator is killed while the reservation waits (the fake CA delay is 60 s)"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      return .fail "no reservation pod"
    let before ← rsvPods c
    discard <| killOperators c true
    discard <| waitForCondition "the new operator is past its grace period" 300 do
      return containsSubstr (← operatorLogs c) "grace period over"
    let after ← rsvPods c
    if after.length > 1 then fails := fails ++ [s!"more than one reservation pod after the restart: {after}"]
    if !before.isEmpty && !after.isEmpty && before.head? != after.head? then
      fails := fails ++ [s!"the reservation pod name changed over the restart ({before} -> {after})"]
    if !(← waitForCondition "the move completes" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not complete after the restart"]
    if (← caState.get).releasedTotal > 1 then fails := fails ++ ["more than one node was added"]
    return result fails

def e5 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E5: two operator replicas; the leader is killed while the reservation waits"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      return .fail "no reservation pod"
    match ← killOperators c false with
    | none => fails := fails ++ [notSetUp "the leader could not be told from the operator logs"]
    | some l => c.event s!"leader {l} killed"
    if (← rsvPods c).length > 1 then fails := fails ++ ["a second reservation pod"]
    if !(← waitForCondition "the move completes under the new leader" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not complete after the leader change"]
    let ca ← caState.get
    c.event s!"fake CA: released {ca.releasedTotal}"
    if ca.releasedTotal > 2 then fails := fails ++ [s!"the fake CA released {ca.releasedTotal} nodes (at most 2 tolerated in the overlap)"]
    if !(← waitForCondition "no reservation is left" 300 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["a reservation pod was left"]
    return result fails

/-! ## E6 uncordon mid-way -/

def e6 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E6: uncordon while the reservation waits (the fake CA delay is 120 s)"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      return .fail "no reservation pod"
    stopDrain t.node
    uncordon t.node
    if !(← waitForCondition "the reservation pod is deleted" 180 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["the reservation pod was not deleted after the uncordon"]
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the pod was replaced after the uncordon"]
    | none => fails := fails ++ ["the pod is gone"]
    if containsSubstr (← operatorLogs c) s!"NODE MOVE started: {t.pod}" then
      fails := fails ++ ["a move started although the node was uncordoned before the room existed"]
    return result fails

/-! ## E7 scale-down interaction -/

def e7 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E7: after the move the fake CA scales the drained node down; the new node stays (safe-to-evict) until the move landed; 4 minutes without a second scale-up"]
    let mut fails : List String := []
    if !(← waitForCondition "the move completes" 900 (movedAway c t.pod t.uid t.node)) then
      return .fail "the move did not complete"
    let up0 := (← caState.get).releasedTotal
    IO.sleep 240000
    let ca ← caState.get
    c.event s!"fake CA after 4 min: released {ca.releasedTotal}, scaled down {ca.scaledDown}"
    if ca.releasedTotal != up0 then fails := fails ++ ["a second scale-up followed the move"]
    if ca.scaledDown == 0 then fails := fails ++ ["the drained node was not scaled down (no loop is expected, but the node should leave)"]
    match ← podOf c t.pod with
    | some p => if !p.ready then fails := fails ++ ["the moved pod is not Ready after the scale-down"]
    | none => fails := fails ++ ["the moved pod is gone"]
    return result fails

/-! ## E9 competitor, E10 preemption and cutoff -/

def competitorYaml (ns : String) : String :=
s!"apiVersion: v1
kind: Pod
metadata:
  name: competitor
  namespace: {ns}
spec:
  nodeSelector:
    flare-e2e/data: \"true\"
  containers:
    - name: c
      image: registry.k8s.io/pause:3.9
      resources:
        requests:
          memory: 256Mi
"

def e9 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E9: a competing pod (priority 0, the same memory request) is created while the reservation is bound"]
    let mut fails : List String := []
    discard <| waitForCondition "the reservation is bound" 300 do
      return containsSubstr (← rsvRecords c) "\"bound\""
    discard <| kubectlApplyStdin (competitorYaml c.cfg.«namespace»)
    discard <| waitForCondition "the move settles (done, or the recreated pod reported)" 600 do
      return (← movedAway c t.pod t.uid t.node)
        || containsSubstr (← eventsOf c "FlareCordonReservationStolen") t.pod
    if (← eventCount c "FlareCordonReservationCreated") > 1 then fails := fails ++ ["a second reservation was made after the room was taken"]
    let cp ← kubectl ["get", "pod", "competitor", "-n", c.cfg.«namespace», "-o", "jsonpath={.spec.nodeName}"]
    let np ← podOf c t.pod
    match cp, np with
    | .ok cn, some p =>
      if !cn.isEmpty && cn == p.node && p.node != t.node && p.uid != t.uid then
        c.event "the competitor and the recreated pod share the new node (it had room for both)"
    | _, _ => pure ()
    discard <| kubectl ["delete", "pod", "competitor", "-n", c.cfg.«namespace», "--ignore-not-found", "--wait=false"]
    return result fails

def e10 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (_, _) =>
    c.conditions ["E10: the fake CA's expendable cutoff (-3) is above the reservation's priority (-5): it ignores the reservation"]
    let mut fails : List String := []
    let held ← waitForCondition "the reservation times out into held" 300 do
      return containsSubstr (← rsvRecords c) "\"held\""
    if !held then fails := fails ++ ["the reservation did not time out although the CA ignores it"]
    if (← caState.get).releasedTotal != 0 then fails := fails ++ ["the CA added a node for a pod below its cutoff"]
    if let some why ← waitRsvPodsGone c 60 then fails := fails ++ [why]
    return result fails

/-! ## E11 cap: two cordoned nodes, E12 CR deleted -/

/-- What the operator recorded and logged about reservations, for a failure message. -/
def rsvDiag (c : Ctx) : IO Unit := do
  let ledger ← match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.nodeMoves}"] with
    | .ok o => pure o
    | .error e => pure s!"(unreadable: {e.take 200})"
  c.event s!"status.nodeMoves: {ledger.take 3000}"
  let logs ← operatorLogs c
  let lines := (logs.splitOn "\n").filter fun l => containsSubstr l "NODE RESERVE" || containsSubstr l "NODE MOVE started"
  c.event s!"operator: {String.intercalate " | " (lines.reverse.take 12).reverse}"
  let lines2 := (logs.splitOn "\n").filter fun l => containsSubstr l "NODE MOVE" || containsSubstr l "blocked" || containsSubstr l "not ready" || containsSubstr l "FlareNodeReplacementNotReady"
  c.event s!"operator (move / blocked / readiness): {String.intercalate " | " (lines2.reverse.take 12).reverse}"
  let nodes ← kubectl ["get", "nodes", "-o", "jsonpath={range .items[*]}{.metadata.name}{\" zone=\"}{.metadata.labels.topology\\.kubernetes\\.io/zone}{\" unsched=\"}{.spec.unschedulable}{\" taints=\"}{.spec.taints[*].key}{\"\\n\"}{end}"]
  c.event s!"nodes: {match nodes with | .ok o => o.take 1500 | .error e => e.take 200}"
  let pvs ← kubectl ["get", "pv", "-o", "jsonpath={range .items[*]}{.metadata.name}{\" claim=\"}{.spec.claimRef.name}{\" affinity=\"}{.spec.nodeAffinity.required.nodeSelectorTerms}{\"\\n\"}{end}"]
  c.event s!"PV node affinity: {match pvs with | .ok o => o.take 2500 | .error e => e.take 200}"

/-- `pod<TAB>reason` of every blocked candidate in the operator's record. -/
def blockedRows (c : Ctx) : IO (List (String × String)) := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .status.nodeMoves.blocked[*]}{.pod}{\"\\t\"}{.reason}{\"\\n\"}{end}"] with
  | .ok o => return ((o.splitOn "\n").filter (· != "")).map fun l =>
      match l.splitOn "\t" with
      | a :: b => (a, String.intercalate "\t" b)
      | [] => (l, "")
  | .error _ => return []

/-- `(pod, id)` of the moves in the operator's record (any phase). -/
def moveRows (c : Ctx) : IO (Option (List (String × String))) := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .status.nodeMoves.moves[*]}{.pod}{\"\\t\"}{.id}{\"\\n\"}{end}"] with
  | .ok o => return some (((o.splitOn "\n").filter (· != "")).map fun l =>
      match l.splitOn "\t" with
      | a :: b => (a, String.intercalate "\t" b)
      | [] => (l, ""))
  | .error _ => return none

/-- The messages of the operator's FlareCordonMoveStarted events, one per line; `none` when unreadable. -/
def moveStartMessages (c : Ctx) : IO (Option (List String)) := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", "reason=FlareCordonMoveStarted", "-o",
      "jsonpath={range .items[*]}{.message}{\"\\n\"}{end}"] with
  | .ok o => return some ((o.splitOn "\n").filter (· != ""))
  | .error _ => return none

/-- The PV of claim `data-<pod>` is pinned to `node` (node-local storage). -/
def claimPinnedTo (pod node : String) : IO Bool := do
  match ← kubectl ["get", "pv", "-o", "jsonpath={range .items[*]}{.spec.claimRef.name}{\" \"}{.spec.nodeAffinity.required.nodeSelectorTerms}{\"\\n\"}{end}"] with
  | .ok o => return (o.splitOn "\n").any fun l => l.startsWith s!"data-{pod} " && containsSubstr l s!"\"{node}\""
  | .error _ => return false

def e11 (c : Ctx) : IO TestResult := do
  if !(← operatorUp c) then return .fail (notSetUp "the operator did not finish its startup grace period")
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    match ← requireNoSpare c with
    | .error e => return .fail e
    | .ok _ => pure ()
    c.conditions ["E11: two workers with a flared pod cordoned and drained at once (the master is handed over and turns into a proxy), maxInFlight 1"]
    let old := p.master
    -- the old master's claim must be node-local: that is what makes its proxy unmovable
    if !(← claimPinnedTo old.name old.node) then
      return .fail (notSetUp s!"the claim data-{old.name} is not pinned to {old.node}")
    let mut fails : List String := []
    let cleanup : IO Unit := do
      stopDrain p.replica.node
      stopDrain old.node
      uncordon old.node
      uncordon p.replica.node
    for n in [p.replica.node, old.node] do
      if let .error e := ← kubectl ["cordon", n] then
        cleanup
        return .fail (notSetUp s!"cordon {n} failed: {e.take 200}")
    -- Both nodes are drained. The drain of the master's node asks the node guard to hand the master over
    -- first; the old master turns into a PROXY whose claim is node-local. Its move must be blocked like a
    -- data pod's (no move started without a plan, which ended STUCK in run 51743291299), so a reservation
    -- is asked for and at most one exists at a time.
    let _ ← startDrain p.replica.node 900
    let _ ← startDrain old.node 900
    let draining (n : String) : IO Bool := do
      let r ← IO.Process.output { cmd := "pgrep", args := #["-f", s!"kubectl drain {n} "] }
      return r.exitCode == 0
    if !(← draining p.replica.node) || !(← draining old.node) then
      cleanup
      return .fail (notSetUp "a background drain did not start")
    -- the precondition of the path under test: the old master is a proxy in the operator's map, same pod (UID)
    let proxied ← waitForCondition s!"{old.name} is handed over and becomes a proxy" 240 do
      let v ← c.nodeView
      return v.any fun e => podOfFqdn e.fqdn == old.name && e.role == 2
    if !proxied then
      rsvDiag c
      cleanup
      return .fail s!"UNOBSERVED (counts as a failure): {old.name} never became a proxy after the drain of {old.node}"
    -- the proxy's move is blocked, for its node-local claim
    let blockedOk ← waitForCondition s!"the proxy {old.name} is blocked (node-local claim)" 180 do
      return (← blockedRows c).any fun (pod, why) => pod == old.name && containsSubstr why "node-local"
    if !blockedOk then
      fails := fails ++ [s!"the proxy {old.name} was never recorded as blocked for its node-local claim: {(← blockedRows c)}"]
    if !(← waitForCondition "a reservation exists" 300 (return !(← rsvPods c).isEmpty)) then
      fails := fails ++ ["no reservation pod"]
    -- observation window: at most one reservation; until a PLANNED move of the proxy starts, the old pod stays (same UID,
    -- same node). "Planned" is proven by the operator's FlareCordonMoveStarted event of THAT move id naming a destination
    -- (the record's reason is rewritten by later phases; a reservation alone proves nothing). No such event = a failure.
    let mut worst := 0
    let mut unread := 0
    let mut planned := false
    let mut pendingMove : Option String := none
    for _ in [0:12] do
      worst := max worst (← rsvPods c).length
      if !planned then
        match ← moveRows c with
        | some ms =>
          if let some (_, mid) := ms.find? (·.1 == old.name) then pendingMove := some mid
        | none => unread := unread + 1
      if let some mid := pendingMove then
        if !planned then
          match ← moveStartMessages c with
          | some msgs =>
            match FlareOperator.E2E.ProxyMoveEvidence.verdict old.name mid msgs with
            | .ok true =>
              planned := true
              c.event s!"a planned move of the proxy started (request {mid}): {msgs.filter (fun m => containsSubstr m s!"request {mid}")}"
            | .ok false =>
              fails := fails ++ [s!"a move of the proxy {old.name} (request {mid}) started without a destination: {msgs}"]
              break
            | .error _ => pure ()   -- the event may lag the record: read again next sample
          | none => unread := unread + 1
      if !planned then
        match ← podOf c old.name with
        | some q =>
          if q.uid != old.uid || q.node != old.node then
            fails := fails ++ [s!"the proxy {old.name} was replaced with no proven planned move (uid {old.uid} -> {q.uid}, node {q.node})"]
            break
        | none => unread := unread + 1
      IO.sleep 5000
    if let some mid := pendingMove then
      if !planned && fails.isEmpty then
        fails := fails ++ [s!"UNOBSERVED (counts as a failure): the move {mid} of the proxy {old.name} has no FlareCordonMoveStarted event naming its destination"]
    if unread > 0 then fails := fails ++ [s!"UNOBSERVED (counts as a failure): {unread} read(s) of the pod or the move record failed in the window"]
    if worst > 1 then fails := fails ++ [s!"{worst} reservation pods at once, 1 expected (maxInFlight)"]
    if !fails.isEmpty then rsvDiag c
    cleanup
    return result fails

def e12 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (_, _) =>
    c.conditions ["E12: the FlareCluster is deleted while the reservation is bound/waiting"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      return .fail "no reservation pod"
    discard <| kubectl ["delete", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "--wait=false"]
    if !(← waitForCondition "the reservation pod is garbage collected (ownerReference)" 300 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["the reservation pod outlived the FlareCluster"]
    return result fails

/-! ## E8 – E18 (design §12.2; review asks) -/

def stsName (c : Ctx) : String := s!"{c.cfg.name}-nodes"

/-- `pod=phase` of the moves in the record -/
def movePhases (c : Ctx) : IO (List (String × String)) := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .status.nodeMoves.moves[*]}{.pod}={.phase}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok o => return (o.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "=" with
      | [p, ph] => if p.isEmpty then none else some (p, ph)
      | _ => none

def movePhaseOf (c : Ctx) (pod : String) : IO (Option String) :=
  return ((← movePhases c).filter (·.1 == pod)).getLast?.map (·.2)

/-- the request units in the record: `podUid/attempt` -/
def reqUnits (c : Ctx) : IO (List String) := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .status.nodeMoves.reqHistory[*]}{.podUid}/{.attempt}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok o => return (o.splitOn "\n").filter (· != "")

def rsvDeadline (c : Ctx) : IO String := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.nodeMoves.reservations[0].deadlineMs}"] with
  | .ok o => return o.trim
  | .error _ => return ""

def moveStarted (c : Ctx) (pod : String) : IO Bool :=
  return containsSubstr (← operatorLogs c) s!"NODE MOVE started: {pod}"

/-- Patch the StatefulSet's pod TEMPLATE (updateStrategy is OnDelete: the running pods stay as they are,
    so the old pod would fit and the new template would not). -/
def patchTemplate (c : Ctx) (jsonPatch : String) : IO (Except String String) :=
  kubectl ["patch", "statefulset", stsName c, "-n", c.cfg.«namespace», "--type=json", "-p", jsonPatch]

/-- Take the StatefulSet away WITHOUT its pods (`--cascade=orphan`): its template can no longer be read.
    The object is saved (what the cluster would need to get it back) in a file. -/
def stsFile (c : Ctx) : String := s!"/tmp/rsv-sts-{c.cfg.name}.json"

def removeSts (c : Ctx) : IO (Except String Unit) := do
  let ns := c.cfg.«namespace»
  match ← hostCmd "sh" ["-c",
      s!"kubectl get statefulset {stsName c} -n {ns} -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.generation,.metadata.managedFields,.status)' > {stsFile c} && test -s {stsFile c}"] with
  | .error e => return .error (notSetUp s!"the StatefulSet could not be saved: {e.take 200}")
  | .ok _ =>
    match ← kubectl ["delete", "statefulset", stsName c, "-n", ns, "--cascade=orphan", "--wait=true"] with
    | .error e => return .error (notSetUp s!"the StatefulSet could not be removed: {e.take 200}")
    | .ok _ => return .ok ()

def restoreSts (c : Ctx) : IO (Except String Unit) := do
  match ← kubectl ["create", "-f", stsFile c] with
  | .ok _ => return .ok ()
  | .error e => return .error s!"the StatefulSet could not be created again: {e.take 200}"

def bindingRsv (c : Ctx) : IO Bool :=
  waitForCondition "the reservation is bound" 900 do
    return containsSubstr (← rsvRecords c) "\"bound\""

/-- E13 / E18 share this: the reservation binds, the recreated pod would not fit, the old pod is kept. -/
def rejectedScenario (c : Ctx) (label : String) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions [label]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      rsvDiag c
      return .fail "no reservation pod"
    if !(← bindingRsv c) then fails := fails ++ ["the reservation did not bind (the room the check judges never came)"]
    let rejected ← waitForCondition "FlareCordonMovePlacementRejected for the pod" 300 do
      return containsSubstr (← eventsOf c "FlareCordonMovePlacementRejected") t.pod
    if !rejected then fails := fails ++ ["no FlareCordonMovePlacementRejected event for the pod"]
    IO.sleep 60000
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the old pod was replaced although the recreated pod would not fit"]
    | none => fails := fails ++ ["the old pod is gone"]
    if ← moveStarted c t.pod then fails := fails ++ ["a move started"]
    if (← movePhaseOf c t.pod) == some "released" then fails := fails ++ ["the move was released"]
    if (← eventCount c "FlareCordonReservationCreated") != 1 then fails := fails ++ ["not exactly one reservation was made (a second node would not help the same skew)"]
    -- the end: the uncordon cancels the move and collects the reservation
    uncordon t.node
    if !(← waitForCondition "the reservation pod is collected" 300 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["the reservation pod was left after the uncordon"]
    return result fails

def e13 (c : Ctx) : IO TestResult := do
  let sk := "[{\"op\":\"add\",\"path\":\"/spec/template/spec/topologySpreadConstraints\",\"value\":[{\"maxSkew\":1,\"topologyKey\":\"topology.kubernetes.io/zone\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"labelSelector\":{\"matchLabels\":{\"cluster\":\"" ++ c.cfg.name ++ "\"}}}]}]"
  match ← patchTemplate c sk with
  | .error e => return .fail (notSetUp s!"the template could not be patched: {e.take 200}")
  | .ok _ =>
    IO.sleep 10000
    rejectedScenario c "E13: the reservation binds on a standby node (zone-a, where two flared pods already are; the other standby node is zone-b and empty), the template now has a hard zone spread (maxSkew 1): the recreated pod would be the third in zone-a against 0"

def e18 (c : Ctx) : IO TestResult := do
  let mem := "[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/resources\",\"value\":{\"requests\":{\"memory\":\"900Gi\"}}}]"
  match ← patchTemplate c mem with
  | .error e => return .fail (notSetUp s!"the template could not be patched: {e.take 200}")
  | .ok _ =>
    IO.sleep 10000
    rejectedScenario c "E18: OnDelete: the old pod has no memory request and fits; the template now requests 900Gi: the check reads the template, not the old pod"

/-- E8: the pods require zone-a; the fake CA releases a zone-b node first (the reservation cannot use it),
    the zone-a node after another delay. -/
def e8 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E8: the flared pods require zone-a; the first node the fake CA adds is zone-b; the right one (zone-a) comes after another delay"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      rsvDiag c
      return .fail "no reservation pod"
    -- the wrong node is there; the reservation must not be bound to it
    let wrongUp ← waitForCondition "the wrong-zone node was added" 180 do
      return (← caState.get).wrongServed.length > 0
    if !wrongUp then fails := fails ++ [notSetUp "the fake CA never added the wrong-zone node"]
    IO.sleep 20000
    let rsvNode ← do
      match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", "flare.gree.net/reservation", "-o", "jsonpath={.items[0].spec.nodeName}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    let nodes ← caNodes
    if let some n := nodes.find? (·.name == rsvNode) then
      if n.zone != "zone-a" then fails := fails ++ [s!"the reservation is on {rsvNode} (zone {n.zone}), not zone-a"]
    if !(← waitForCondition "the pod runs on the zone-a node the CA added" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not complete on the right node"]
    match ← podOf c t.pod with
    | some p =>
      match (← caNodes).find? (·.name == p.node) with
      | some n => if n.zone != "zone-a" then fails := fails ++ [s!"the recreated pod runs in zone {n.zone}"]
      | none => pure ()
    | none => fails := fails ++ ["the pod is gone"]
    let ca ← caState.get
    c.event s!"fake CA: released {ca.releasedTotal} (wrong first), scaled down {ca.scaledDown}"
    if ca.releasedTotal != 2 then fails := fails ++ [s!"the fake CA released {ca.releasedTotal} nodes, 2 expected (the wrong one, then the right one)"]
    if !(← waitForCondition "the wrong-zone node is scaled down" 300 (return (← caState.get).scaledDown > 0)) then
      fails := fails ++ ["the wrong-zone node was not scaled down"]
    if !(← waitForCondition "no reservation pod is left" 300 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["a reservation pod was left"]
    return result fails

/-- E14: the template cannot be read BEFORE the move starts (check point 1). -/
def e14 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E14: the StatefulSet is removed (pods kept) before the reservation binds: the placement of the recreated pod cannot be verified, the move does not start, the old pod stays; the StatefulSet comes back and the move runs"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      rsvDiag c
      return .fail "no reservation pod"
    match ← removeSts c with
    | .error e => return .fail e
    | .ok _ => pure ()
    if !(← bindingRsv c) then
      discard <| restoreSts c
      return .fail "the reservation did not bind"
    let unv ← waitForCondition "FlareCordonMovePlacementUnverified for the pod" 240 do
      return containsSubstr (← eventsOf c "FlareCordonMovePlacementUnverified") t.pod
    if !unv then fails := fails ++ ["no FlareCordonMovePlacementUnverified event for the pod"]
    IO.sleep 30000
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the old pod was replaced while the placement was unverified"]
    | none => fails := fails ++ ["the old pod is gone"]
    if ← moveStarted c t.pod then fails := fails ++ ["a move started while the placement was unverified"]
    if (← eventCount c "FlareCordonReservationCreated") != 1 then fails := fails ++ ["not exactly one reservation was made"]
    match ← restoreSts c with
    | .error e => return .fail (String.intercalate "; " (fails ++ [e]))
    | .ok _ => pure ()
    if !(← waitForCondition "the move runs once the template is readable" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not run after the StatefulSet was readable again"]
    return result fails

/-- E15: the template read worked before the move started and fails right before `released` (check point 2). -/
def e15 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E15: the move starts (the template was readable); the StatefulSet is removed (pods kept) while the move runs, before `released`: the old pod is not released; the StatefulSet comes back and the move completes"]
    let mut fails : List String := []
    -- poll fast: the window between the move's start and its release is short
    let mut cut := false
    let t0 ← nowSec
    repeat
      match ← movePhaseOf c t.pod with
      | some ph =>
        if ph == "handingOver" || ph == "proxied" || ph == "unserved" then
          match ← removeSts c with
          | .error e => return .fail e
          | .ok _ => cut := true
          break
        if ph == "released" || ph == "resyncing" || ph == "done" then break
      | none => pure ()
      if (← nowSec) > t0 + 900 then break
      IO.sleep 500
    if !cut then return .fail (notSetUp s!"the move was already past `unserved` when it was looked at (phase {(← movePhaseOf c t.pod)}); the StatefulSet was not removed in time")
    let phaseAtCut ← movePhaseOf c t.pod
    c.event s!"StatefulSet removed with the move in phase {phaseAtCut}"
    let unv ← waitForCondition "FlareCordonMovePlacementUnverified for the pod" 240 do
      return containsSubstr (← eventsOf c "FlareCordonMovePlacementUnverified") t.pod
    if !unv && phaseAtCut != some "unserved" then
      c.event "the move was cut before `unserved`: the check at the release point had not run yet"
    if !unv then fails := fails ++ [notSetUp "no FlareCordonMovePlacementUnverified event (the move may have been released before the check, see the phase above)"]
    IO.sleep 30000
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then fails := fails ++ ["the old pod was replaced while the placement was unverified"]
    | none => fails := fails ++ ["the old pod is gone"]
    if (← movePhaseOf c t.pod) == some "released" then fails := fails ++ ["the move was released although the placement was unverified"]
    if containsSubstr (← eventsOf c "FlareCordonMoveReleased") t.pod then fails := fails ++ ["a FlareCordonMoveReleased event for the pod"]
    match ← restoreSts c with
    | .error e => return .fail (String.intercalate "; " (fails ++ [e]))
    | .ok _ => pure ()
    if !(← waitForCondition "the move completes once the template is readable" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not complete after the StatefulSet was readable again"]
    return result fails

/-- E16: the leader is stopped right after the reservation pod was created, before `waiting` was persisted. -/
def e16 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E16: the operator is killed (no grace) as soon as the reservation pod exists, before the record says `waiting`: one reservation pod (same name), one request unit, the deadline not extended, the move completes"]
    let mut fails : List String := []
    let mut seen := false
    let t0 ← nowSec
    repeat
      if !(← rsvPods c).isEmpty then
        seen := true
        break
      if (← nowSec) > t0 + 180 then break
      IO.sleep 200
    if !seen then
      rsvDiag c
      return .fail "no reservation pod"
    let before ← rsvPods c
    let ns := c.cfg.«namespace»
    match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
    | .ok o => for v in (o.splitOn "\n").filter (· != "") do discard <| kubectl ["delete", "pod", v, "-n", ns, "--grace-period=0", "--force", "--wait=false"]
    | .error _ => pure ()
    let recAtKill ← rsvRecords c
    let deadline0 ← rsvDeadline c
    c.event s!"record at the kill: {recAtKill.take 400}"
    if containsSubstr recAtKill "\"waiting\"" || containsSubstr recAtKill "\"bound\"" then
      -- the window was missed: not a verdict on the product
      c.event "the record already said waiting/bound at the kill"
      fails := fails ++ [unobservable "the operator was stopped after `waiting` had been persisted (the window right after the creation was missed)"]
    discard <| waitForCondition "the new operator is past its grace period" 300 do
      return containsSubstr (← operatorLogs c) "grace period over"
    let after ← rsvPods c
    -- the fake CA's delay must outlast the operator's startup grace (120 s): with the node released while the
    -- operator was down, the whole flow (waiting, bound, move, hand-off) ran before this look (run 51743291299:
    -- "0 reservation pods", "never reached waiting" — the record was already collected)
    if after.isEmpty && (← movedAway c t.pod t.uid t.node) then
      return .fail (unobservable "the reservation was already collected (the move completed) when the new operator was past its grace period: the node came while the operator was down")
    if after.length != 1 then fails := fails ++ [s!"{after.length} reservation pods after the restart (1 expected): {after}"]
    if before.head? != after.head? then fails := fails ++ [s!"the reservation pod changed ({before} -> {after})"]
    if !(← waitForCondition "the record says waiting or later" 180 do
        let r ← rsvRecords c
        return containsSubstr r "\"waiting\"" || containsSubstr r "\"bound\"" || containsSubstr r "\"handoff\"") then
      fails := fails ++ ["the record never reached `waiting`"]
    let units ← reqUnits c
    if units.length != 1 then fails := fails ++ [s!"{units.length} request unit(s) consumed (1 expected): {units}"]
    let deadline1 ← rsvDeadline c
    if !deadline0.isEmpty && !deadline1.isEmpty && deadline0 != deadline1 then
      fails := fails ++ [s!"the deadline moved over the restart ({deadline0} -> {deadline1})"]
    if !(← waitForCondition "the move completes" 900 (movedAway c t.pod t.uid t.node)) then
      fails := fails ++ ["the move did not complete after the restart"]
    let ca ← caState.get
    c.event s!"fake CA: released {ca.releasedTotal}"
    if ca.releasedTotal > 1 then fails := fails ++ [s!"the fake CA released {ca.releasedTotal} nodes (a duplicate reservation?)"]
    return result fails

/-- E17: the same pod UID is uncordoned and cordoned again: a fresh attempt key. -/
def e17 (c : Ctx) : IO TestResult := do
  match ← startMove c with
  | .error r => return r
  | .ok (t, _) =>
    c.conditions ["E17: uncordon, then cordon the same node (the pod keeps its UID, no move started): a new request with attempt 2, a new reservation pod name, two request units"]
    let mut fails : List String := []
    if !(← waitForCondition "a reservation pod exists" 120 (return !(← rsvPods c).isEmpty)) then
      rsvDiag c
      return .fail "no reservation pod"
    let first ← rsvPods c
    -- the drain of startMove must not outlive the first cordon: after the uncordon the node guard
    -- allows its evictions, the pod is replaced (new UID, Pending on the cordoned node) and there
    -- is no pod left to move (run 51743291299: the UID changed, no move, no second reservation)
    stopDrain t.node
    uncordon t.node
    if !(← waitForCondition "the reservation pod is deleted" 180 (return (← rsvPods c).isEmpty)) then
      fails := fails ++ ["the reservation pod was not deleted after the uncordon"]
    match ← podOf c t.pod with
    | some p => if p.uid != t.uid then return .fail (notSetUp "the pod was replaced; the same UID is the point of the scenario")
    | none => return .fail (notSetUp "the pod is gone")
    discard <| kubectl ["cordon", t.node]
    let _ ← startDrain t.node 900
    if !(← waitForCondition "a second reservation pod exists" 180 do
        let now ← rsvPods c
        return !now.isEmpty && now != first) then
      fails := fails ++ ["no second reservation pod (with another name) after cordoning the same node again"]
      rsvDiag c
    let units ← reqUnits c
    c.event s!"request units: {units}"
    if units.length != 2 then fails := fails ++ [s!"{units.length} request unit(s), 2 expected: {units}"]
    if !units.any (·.endsWith "/1") || !units.any (·.endsWith "/2") then fails := fails ++ [s!"the attempts are not 1 and 2: {units}"]
    if !units.all (·.startsWith t.uid) then fails := fails ++ [s!"a unit is not keyed by the pod UID {t.uid}: {units}"]
    stopDrain t.node
    uncordon t.node
    return result fails

/-! ## Suites -/

def suites : List TestSuite :=
  [ suiteOf "success" (cfgOf "rsv-e1" (reserveEnv 1200)) { maxNodes := 1, delaySec := 10 }
      "E1: a cordon with no spare node: the operator makes one reservation, the fake autoscaler adds a node, the reservation binds, the move runs, the reservation is deleted at the hand-off, the pod runs on the new node, no reservation left, one node added"
      e1
  , suiteOf "off" (cfgOf "rsv-e2" []) { maxNodes := 1 }
      "E2: switch off: no reservation pod and no node added; the move is blocked as before (FlareCordonMoveBlocked), the pod is untouched"
      e2 (withClass := false)
  , suiteOf "timeout" (cfgOf "rsv-e3" (reserveEnv 90)) { maxNodes := 0 }
      "E3: no node ever comes: the reservation is deleted at the timeout, the record is held (Event, log), the old pod is untouched; a node added by hand lets the move run"
      e3
  , suiteOf "operator-restart" (cfgOf "rsv-e4" (reserveEnv 1200)) { maxNodes := 1, delaySec := 60 }
      "E4: the operator is killed while the reservation waits: the same reservation pod (one only), the move completes, one node added"
      e4
  , suiteOf "leader-change" (cfgOf "rsv-e5" (reserveEnv 1200) (operators := 2)) { maxNodes := 1, delaySec := 60 }
      "E5: two operators; the leader is killed while the reservation waits: the new leader adopts it, no second reservation, the move completes, nodes added reported (at most 2 in the overlap)"
      e5
  , suiteOf "uncordon" (cfgOf "rsv-e6" (reserveEnv 1200)) { maxNodes := 1, delaySec := 120 }
      "E6: uncordon while the reservation waits: the reservation is deleted, no move started, the pod untouched"
      e6
  , suiteOf "scale-down" (cfgOf "rsv-e7" (reserveEnv 1200)) { maxNodes := 1, delaySec := 10, scaleDownSec := 45 }
      "E7: after the move the drained node is scaled down, no second scale-up follows in 4 minutes, the moved pod stays Ready"
      e7
  , suiteOf "competitor" (cfgOf "rsv-e9" (reserveEnv 1200)) { maxNodes := 1, delaySec := 10 }
      "E9: a competing pod while the reservation is bound: never a second reservation, the outcome is the recreated pod on the room or a reported Stolen"
      e9
  , suiteOf "cutoff" (cfgOf "rsv-e10" (reserveEnv 90)) { maxNodes := 1, cutoff := -3 }
      "E10: the autoscaler's expendable cutoff is above the reservation's priority: it ignores the reservation, the reservation times out into held, no node is added"
      e10
  , suiteOf "cap" (cfgOf "rsv-e11" (reserveEnv 1200)) { maxNodes := 2, delaySec := 10 }
      "E11: two cordoned nodes at once: at most one reservation pod at any time (maxInFlight 1)"
      e11
  , suiteOf "cr-deleted" (cfgOf "rsv-e12" (reserveEnv 1200)) { maxNodes := 1, delaySec := 120 }
      "E12: the FlareCluster is deleted while the reservation exists: the reservation pod is garbage collected through its ownerReference"
      e12
  , suiteOf "zone" { cfgOf "rsv-e8" (reserveEnv 1200) with dataZone := some "zone-a" } { maxNodes := 2, delaySec := 10, wantZone := some "zone-a", wrongFirst := true }
      "E8: the pods and their reservation require zone-a: the first node the autoscaler adds is zone-b (the reservation does not bind there), the zone-a node comes later and takes the move; the wrong node is scaled down"
      e8 (zones := ["zone-a", "zone-a", "zone-a", "zone-b", "zone-a"])
  , suiteOf "spread-skew" (cfgOf "rsv-e13" (reserveEnv 1200 ++ rollingOff)) { maxNodes := 1, delaySec := 10 }
      "E13: the reservation is placeable but the recreated pod is not (hard zone spread in the new template): the old pod is not released, FlareCordonMovePlacementRejected, no second reservation"
      e13 (zones := ["zone-a", "zone-a", "zone-a", "zone-a", "zone-b"])
  , suiteOf "template-pre-pending" (cfgOf "rsv-e14" (reserveEnv 1200)) { maxNodes := 1, delaySec := 60 }
      "E14: the StatefulSet template cannot be read before the move starts: unverified, the old pod is kept, no move; readable again, the move runs"
      e14
  , suiteOf "template-pre-released" (cfgOf "rsv-e15" (reserveEnv 1200)) { maxNodes := 1, delaySec := 10 }
      "E15: the StatefulSet template cannot be read right before released: unverified, the old pod is not released; readable again, the move completes"
      e15
  , suiteOf "crash-after-create" (cfgOf "rsv-e16" (reserveEnv 1200)) { maxNodes := 1, delaySec := 240 }
      "E16: the operator is killed right after the reservation pod was created, before waiting is persisted: one reservation pod, one request unit, the deadline not extended, the move completes"
      e16
  , suiteOf "recordon" (cfgOf "rsv-e17" (reserveEnv 1200)) { maxNodes := 1, delaySec := 120 }
      "E17: the same pod UID is uncordoned and cordoned again: a fresh attempt key (attempt 2), a second reservation pod, two request units"
      e17
  , suiteOf "template-changed" (cfgOf "rsv-e18" (reserveEnv 1200 ++ rollingOff)) { maxNodes := 1, delaySec := 10 }
      "E18: OnDelete, the old pod fits and the new template (a 900Gi memory request) would not: the check reads the template, the old pod is not released"
      e18 ]

end FlareOperator.E2E.Tests.CordonReservation

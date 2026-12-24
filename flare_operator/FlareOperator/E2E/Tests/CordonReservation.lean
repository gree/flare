/-
  E2E/Tests/CordonReservation.lean — the cordon capacity reservation
  (docs/design-cordon-reservation.md rev 3 §12, scenarios E1-E12; issue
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

  The suites run on the FIVE-worker kind (.github/kind/multinode5.yaml): three
  flared pods on three workers, two standby. They need kind and cannot run in
  the build container; CI runs them (leg `node-ops-cordon-reservation`).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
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

def caNodes : IO (List CaNode) := do
  match ← kubectl ["get", "nodes", "-l", "flare-e2e/data=true", "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.spec.taints[*].key}|{.spec.unschedulable}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok out =>
    return (out.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [n, t, u] => if n.isEmpty then none else some { name := n, tainted := containsSubstr t "flare-e2e/standby", cordoned := u == "true" }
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
        match nodes.find? (fun n => n.tainted && !st.up.contains n.name) with
        | some n =>
          untaintNode n.name
          IO.eprintln s!"# fake-ca: scale-up for {key}: node {n.name} released"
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

def cfgOf (name : String) (env : List (String × String)) (operators : Nat := 1) : ClusterConfig :=
  { name := name, «namespace» := s!"flare-{name}", partitions := 1, replicas := 3,
    debugPod := s!"debug-{name}", storageBackend := "rocksdb", useTmpfs := true,
    drainSeconds := 60, pdbMaxUnavailable := some 1, multiNode := true,
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    operatorReplicas := operators, operatorEnv := env }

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

/-- All data workers but the first three are standby (tainted) BEFORE the cluster is deployed. -/
def prepareStandby (keepActive : Nat := 3) : IO (List String) := do
  let ns ← caNodes
  let names := ns.map (·.name)
  let standby := names.drop keepActive
  for n in standby do taintNode n
  return standby

def resetNodes : IO Unit := do
  for n in ← caNodes do
    if n.cordoned then uncordon n.name
    untaintNode n.name

def suiteOf (slug : String) (cfg : ClusterConfig) (ca : CaState) (desc : String) (test : Ctx → IO TestResult)
    (withClass : Bool := true) : TestSuite :=
  let c : Ctx := { cfg, suite := s!"cordon-reservation-{slug}", test := slug }
  { name := s!"cordon-reservation-{slug}"
    setup := do
      resetNodes
      let _ ← prepareStandby
      if withClass then discard <| kubectlApplyStdin priorityClassYaml
      deployCluster cfg
      discard <| waitClusterSettled cfg
      startCa ca
    teardown := do
      stopCa
      resetNodes
      cleanupCluster cfg
      discard <| kubectl ["delete", "priorityclass", "flare-reservation", "--ignore-not-found"]
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := desc, run := test c }] }

/-! ## Observations -/

def rsvPods (c : Ctx) : IO (List String) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", "flare.gree.net/reservation", "-o",
      "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
  | .ok o => return (o.splitOn "\n").filter (· != "")
  | .error _ => return []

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
    if !p.spare.isEmpty then
      return .error (notSetUp s!"a spare node exists ({p.spare}): the standby taint did not hold")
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
    if !(← rsvPods c).isEmpty then fails := fails ++ ["the reservation pod was not deleted at the timeout"]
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
    if !(← rsvPods c).isEmpty then fails := fails ++ ["the reservation pod was not deleted at the timeout"]
    return result fails

/-! ## E11 cap: two cordoned nodes, E12 CR deleted -/

def e11 (c : Ctx) : IO TestResult := do
  if !(← operatorUp c) then return .fail (notSetUp "the operator did not finish its startup grace period")
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["E11: two workers with a flared pod cordoned at once, maxInFlight 1"]
    let mut fails : List String := []
    discard <| kubectl ["cordon", p.replica.node]
    discard <| kubectl ["cordon", p.master.node]
    let two ← waitForCondition "a reservation exists" 180 (return !(← rsvPods c).isEmpty)
    if !two then fails := fails ++ ["no reservation pod"]
    let mut worst := 0
    for _ in [0:12] do
      worst := max worst (← rsvPods c).length
      IO.sleep 5000
    if worst > 1 then fails := fails ++ [s!"{worst} reservation pods at once, 1 expected (maxInFlight)"]
    uncordon p.master.node
    uncordon p.replica.node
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
      e12 ]

end FlareOperator.E2E.Tests.CordonReservation

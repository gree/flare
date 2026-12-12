/-
  E2E/Tests/NodePlacementSpread.lean — node-aware placement
  (StateMachine/Placement.lean; user decision 2026-12-09, option A).

  3 data workers x 2 flared pods = 2 partitions x 3 copies (multi-node kind,
  .github/kind/multinode.yaml; a hard hostname spread puts two pods on each
  worker, like a production node pool of three). The rule under test:

    - every worker holds exactly one copy of each partition;
    - the two masters are on two different workers;

  at the first seating and again after a master is switched (its pod
  deleted), a replica pod is deleted, and both pods of one worker are deleted
  together (a node outage seen from the operator). The verdict is computed
  here from the pods' own `spec.nodeName` and the operator's map (`node sync`),
  independently of the operator's own detection; the FlareCluster condition
  PlacementSpread is checked as the second witness. The second suite
  (node-ops-placement-domains) checks the DECLARED failure domains on the same
  3 x 2 layout: status.placementDomains, the conditions PlacementRedundant /
  PlacementDomainsKnown / PlacementDomainsMismatch, and the per-partition
  series (3 seats on 3 distinct nodes, none unknown, no zone series for a zone
  that is off). A layout that is not
  settled (a pod missing or not Ready, a copy still preparing) is waited for,
  never judged.

  The repair of a broken layout is not exercised: the operator only reports
  it (RUNBOOK#placement-spread).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.NodePlacementSpread

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def cfg : ClusterConfig :=
  { name := "placement", «namespace» := "flare-placement", partitions := 2, replicas := 3,
    debugPod := "debug-placement", multiNode := true, podsPerWorker := 2,
    -- the same declaration the chart renders for hostnameSpread: hard, zoneSpread: ""
    -- (the E2E pod template has exactly the hostname DoNotSchedule constraint)
    crPlacement := "      - { key: kubernetes.io/hostname, mode: \"hard\" }\n      - { key: topology.kubernetes.io/zone, mode: \"off\" }" }

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "node-ops-placement-spread", test := test }

private def nPods : Nat := cfg.partitions * cfg.replicas

/-- one flared pod with its place in the operator's map -/
private structure Seat where
  pod : String
  node : String
  /-- 0 master, 1 replica (the wire encoding) -/
  role : Nat
  partition : Nat
  deriving Repr

/-- The cluster as the pods and the operator's map show it right now, when it
    is SETTLED: every flared pod exists, Ready, not deleting, none of the
    `gone` UIDs left, every partition has exactly one Active master and
    `replicas` Active copies. `none` otherwise (wait, do not judge). -/
private def settled (c : Ctx) (gone : List String) : IO (Option (List Seat)) := do
  let some ps ← c.pods | return none
  if ps.length != nPods || !ps.all (fun p => p.ready && !p.deleting && !gone.contains p.uid && !p.node.isEmpty) then
    return none
  let v ← c.nodeView
  let mut seats : List Seat := []
  for p in List.range cfg.partitions do
    let copies := v.filter fun e => e.role != 2 && e.state == 0 && e.partition == Int.ofNat p
    let masters := copies.filter (·.role == 0)
    if copies.length != cfg.replicas || masters.length != 1 then return none
    for e in copies do
      match ps.find? (·.name == podOfFqdn e.fqdn) with
      | some pod => seats := seats ++ [{ pod := pod.name, node := pod.node, role := e.role, partition := p }]
      | none => return none
  if seats.length != nPods then return none
  return some seats

private def render (seats : List Seat) : String :=
  String.intercalate "; " (seats.map fun s => s!"p{s.partition}{if s.role == 0 then "M" else "s"}:{s.pod}@{s.node}")

/-- What the rule requires, judged from the pods' nodes and the map only. -/
private def violations (seats : List Seat) : List String := Id.run do
  let mut out : List String := []
  for p in List.range cfg.partitions do
    let ns := (seats.filter (·.partition == p)).map (·.node)
    if ns.eraseDups.length != ns.length then
      out := out ++ [s!"partition {p}: its {ns.length} copies are on {ns.eraseDups.length} node(s) ({ns})"]
  let ms := (seats.filter (·.role == 0)).map (·.node)
  if ms.eraseDups.length != ms.length then
    out := out ++ [s!"the masters are on {ms.eraseDups.length} node(s) for {ms.length} partitions ({ms})"]
  return out

private def workersWith2Pods (c : Ctx) : IO (Except String (List String)) := do
  let ws ← dataWorkers
  let some ps ← c.pods | return .error (notSetUp "the flared pods cannot be listed")
  if ws.length != 3 then return .error (notSetUp s!"{ws.length} schedulable data worker(s), 3 needed")
  if ps.length != nPods then return .error (notSetUp s!"{ps.length} flared pod(s), {nPods} needed")
  for w in ws do
    let n := (ps.filter (·.node == w)).length
    if n != 2 then return .error (notSetUp s!"worker {w} runs {n} flared pod(s), 2 needed (the scheduler's hostname spread)")
  return .ok ws

private def waitSettled (c : Ctx) (what : String) (secs : Nat) (gone : List String := []) : IO (Except String (List Seat)) := do
  discard <| waitForCondition what secs do return (← settled c gone).isSome
  match ← settled c gone with
  | some s => return .ok s
  | none =>
    let ps := (← c.pods).getD []
    let v ← c.nodeView
    return .error (unobservable s!"not settled after {secs}s ({what}): pods {ps.map fun p => s!"{p.name}@{p.node} ready={p.ready} deleting={p.deleting}"}, map {v.map fun e => s!"{e.fqdn} role={e.role} state={e.state} p={e.partition}"}")

/-- the FlareCluster condition PlacementSpread: (status, reason) -/
private def spreadCondition : IO (Option (String × String)) := do
  let q := fun (f : String) => kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace»
    s!"\{.status.conditions[?(@.type==\"PlacementSpread\")].{f}}"
  match ← q "status", ← q "reason" with
  | .ok s, .ok r => return if s.isEmpty then none else some (s, r)
  | _, _ => return none

/-- the condition says Spread/True (it is evaluated every 30 s and a change
    needs two checks) -/
private def conditionTrue : IO (Except String Unit) := do
  let ok ← waitForCondition "condition PlacementSpread True" 150 do
    return (← spreadCondition) == some ("True", "Spread")
  if ok then return .ok ()
  return .error s!"the FlareCluster condition PlacementSpread is {← spreadCondition} (wanted (True, Spread)) while the pods and the map satisfy the rule"

private def deletePod (pod : String) : IO Unit := do
  discard <| kubectl ["delete", "pod", pod, "-n", cfg.«namespace», "--wait=false"]

private def uidsOf (c : Ctx) (names : List String) : IO (List String) := do
  return ((← c.pods).getD []).filterMap fun p => if names.contains p.name then some p.uid else none

/-- Disturb the cluster with `act` (it deletes `victims`), wait until it is
    settled again with every victim a new incarnation, and judge the layout. -/
private def disturb (testName what : String) (victims : List String) (act : IO Unit)
    (extra : List Seat → List Seat → List String := fun _ _ => []) : IO TestResult := do
  let c := ctx testName
  match ← waitSettled c "the cluster is settled before the disturbance" 300 with
  | .error e => return .fail e
  | .ok before =>
    if !(violations before).isEmpty then
      return .fail s!"the layout was already broken before {what}: {violations before} ({render before})"
    let uids ← uidsOf c victims
    act
    match ← waitSettled c s!"settled again after {what}" 420 uids with
    | .error e => return .fail e
    | .ok after =>
      let bad := violations after ++ extra before after
      if !bad.isEmpty then
        return .fail s!"after {what} the rule is broken: {bad}; before: {render before}; after: {render after}"
      match ← conditionTrue with
      | .error e => return .fail e
      | .ok () => return .pass

private def masterOf (seats : List Seat) (p : Nat) : Option Seat :=
  seats.find? fun s => s.role == 0 && s.partition == p

/-- the master of partition `p` is deleted: the partition has a master again
    and the rule holds (the masters stay apart). Who that master is, is not
    judged: the pod went away before a handover could start, so the operator
    crowns whichever copy is promotable by its evidence — a survivor, or the
    new incarnation of the deleted pod when the survivors are still
    re-validating (48189241288: the empty new incarnation was crowned, p1M
    stayed on its worker, the rule held). Node-aware placement only orders the
    candidates the gates admit; it cannot require a particular one. -/
private def switchMaster (p : Nat) : IO TestResult := do
  let c := ctx s!"switch-master-p{p}"
  match ← waitSettled c "settled before choosing the master" 300 with
  | .error e => return .fail e
  | .ok seats =>
    match masterOf seats p with
    | none => return .fail (unobservable s!"no master of partition {p}")
    | some m =>
      disturb s!"switch-master-p{p}" s!"the master of partition {p} ({m.pod}) was deleted" [m.pod]
        (deletePod m.pod)
        (fun _ after => if (masterOf after p).isNone then ["no master"] else [])

/-- a replica is deleted: it returns to its partition's open seat -/
private def deleteReplica : IO TestResult := do
  let c := ctx "delete-replica"
  match ← waitSettled c "settled before choosing the replica" 300 with
  | .error e => return .fail e
  | .ok seats =>
    match seats.find? (·.role == 1) with
    | none => return .fail (unobservable "no replica")
    | some r => disturb "delete-replica" s!"the replica {r.pod} of partition {r.partition} was deleted" [r.pod] (deletePod r.pod)

/-- both pods of one worker are deleted together: the partitions fail over
    and both pods come back as proxies at once and are seated again -/
private def deleteWorkerPods : IO TestResult := do
  let c := ctx "delete-both-pods-of-a-worker"
  match ← waitSettled c "settled before choosing the worker" 300 with
  | .error e => return .fail e
  | .ok seats =>
    -- the worker of the p0 master: it loses a master and a copy of p1
    match masterOf seats 0 with
    | none => return .fail (unobservable "no master of partition 0")
    | some m =>
      let victims := (seats.filter (·.node == m.node)).map (·.pod)
      disturb "delete-both-pods-of-a-worker"
        s!"both pods of worker {m.node} ({victims}) were deleted together" victims
        (do for v in victims do deletePod v)

def suite : TestSuite :=
  { name := "node-ops-placement-spread"
    setup := do
      cleanupCluster cfg
      deployCluster cfg
      let ok ← waitForStable cfg 120
      if !ok then throw (IO.userError "the 3 x 2 cluster did not stabilize")
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "precondition: 3 data workers, 6 flared pods, 2 on each worker"
        run := do
          match ← workersWith2Pods (ctx "precondition") with
          | .ok _ => return .pass
          | .error e => return .fail e },
      { name := "first seating: every worker holds one copy of each partition, the two masters are on different workers, condition PlacementSpread True"
        run := do
          let c := ctx "first-seating"
          match ← waitSettled c "the first seating is settled" 420 with
          | .error e => return .fail e
          | .ok seats =>
            let bad := violations seats
            if !bad.isEmpty then return .fail s!"{bad} ({render seats})"
            match ← conditionTrue with
            | .error e => return .fail e
            | .ok () => return .pass },
      { name := "switch the master of partition 0 (its pod is deleted): the rule still holds, the new master is not on the other master's worker",
        run := switchMaster 0 },
      { name := "switch the master of partition 1 (its pod is deleted): the rule still holds",
        run := switchMaster 1 },
      { name := "a replica pod is deleted: it returns to its partition and the rule holds",
        run := deleteReplica },
      { name := "both pods of one worker are deleted together: both are seated again, the rule holds",
        run := deleteWorkerPods } ] }

/-! ## The declared failure domains (design copy placement 2.1, 5) -/

/-- the operator's /metrics lines starting with `prefix` -/
private def metricLines (prefix_ : String) : IO (List String) := do
  match (← getPodIps s!"app={cfg.operatorName}" cfg.«namespace»).head? with
  | none => return []
  | some ip =>
    match ← execInDebugPod cfg.debugPod cfg.«namespace»
        s!"printf 'GET /metrics HTTP/1.0\\r\\nHost: x\\r\\n\\r\\n' | nc -w 3 {ip} 9090" with
    | .error _ => return []
    | .ok out => return (out.splitOn "\n").map String.trim |>.filter fun l => l.startsWith prefix_ && !l.startsWith "#"

private def lineValue (l : String) : Option Nat :=
  ((l.splitOn " ").getLast?.map fun v => ((v.trim.splitOn ".").headD v.trim)).bind String.toNat?

/-- partition `p`'s series `name` of the node domain -/
private def seriesOf (name : String) (p : Nat) : IO (Option Nat) := do
  let ls ← metricLines s!"flare_operator_placement_{name}\{"
  return (ls.find? fun l => containsSubstr l s!"partition=\"{p}\"" && containsSubstr l "domain=\"node\"").bind lineValue

/-- every partition: 3 located seats on 3 distinct nodes, none unknown -/
private def seriesOk : IO (Except String Unit) := do
  for p in List.range cfg.partitions do
    let seats ← seriesOf "partition_seats" p
    let distinct ← seriesOf "partition_distinct_domains" p
    let unknown ← seriesOf "partition_unknown_seats" p
    if seats != some cfg.replicas || distinct != some cfg.replicas || unknown != some 0 then
      return .error s!"partition {p}: seats {seats}, distinct nodes {distinct}, unknown seats {unknown} (wanted {cfg.replicas}, {cfg.replicas}, 0)"
  let zoneSeries ← metricLines "flare_operator_placement_partition_seats{"
  if zoneSeries.any (containsSubstr · "domain=\"zone\"") then
    return .error "a zone series exists although the zone domain is declared off"
  let unresolvedLines ← metricLines "flare_operator_placement_unresolved{"
  if !unresolvedLines.isEmpty then
    return .error s!"unresolved series exist for a layout with no violation: {unresolvedLines}"
  return .ok ()

private def waitSeriesOk (what : String) : IO (Except String Unit) := do
  let ok ← waitForCondition what 150 do return (← seriesOk) matches .ok ()
  if ok then return .ok ()
  return (← seriesOk)

private def condition (type f : String) : IO String := do
  match ← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace»
      s!"\{.status.conditions[?(@.type==\"{type}\")].{f}}" with
  | .ok s => return s.trim
  | .error _ => return ""

private def waitCondition (type status reason : String) : IO (Except String Unit) := do
  let ok ← waitForCondition s!"condition {type} {status} {reason}" 150 do
    return (← condition type "status") == status && (← condition type "reason") == reason
  if ok then return .ok ()
  return .error s!"condition {type} is {← condition type "status"} {← condition type "reason"} (wanted {status} {reason}): {← condition type "message"}"

def domainsSuite : TestSuite :=
  { name := "node-ops-placement-domains"
    setup := do
      cleanupCluster cfg
      deployCluster cfg
      let ok ← waitForStable cfg 120
      if !ok then throw (IO.userError "the 3 x 2 cluster did not stabilize")
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "precondition: 3 data workers, 6 flared pods, 2 on each worker"
        run := do
          match ← workersWith2Pods (ctx "precondition") with
          | .ok _ => return .pass
          | .error e => return .fail e },
      { name := "spread: every worker holds one copy of each partition, no two copies of a partition on one worker",
        run := do
          let c := { ctx "domains-spread" with suite := "node-ops-placement-domains" }
          match ← waitSettled c "the first seating is settled" 420 with
          | .error e => return .fail e
          | .ok seats =>
            let bad := violations seats
            if !bad.isEmpty then return .fail s!"{bad} ({render seats})"
            let perWorker := seats.map (·.node) |>.eraseDups
            if perWorker.length != 3 then return .fail s!"the copies are on {perWorker.length} worker(s): {render seats}"
            return .pass },
      { name := "the declaration is in the status: origin declared, hostname hard, zone off",
        run := do
          let origin ← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace» "{.status.placementDomains.origin}"
          let doms ← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace» "{.status.placementDomains.domains}"
          let ok ← waitForCondition "status.placementDomains is written" 150 do
            return ((← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace» "{.status.placementDomains.origin}").toOption.map String.trim) == some "declared"
          if !ok then return .fail s!"status.placementDomains.origin is {origin.toOption}, domains {doms.toOption}"
          match ← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace» "{.status.placementDomains.domains}" with
          | .error e => return .fail e
          | .ok d =>
            if containsSubstr d "kubernetes.io/hostname" && containsSubstr d "hard" && containsSubstr d "off" then return .pass
            return .fail s!"status.placementDomains.domains is {d}" },
      { name := "conditions: PlacementRedundant True, PlacementDomainsKnown True, PlacementDomainsMismatch False (the template carries the declared constraint)",
        run := do
          for (t, s, r) in [("PlacementRedundant", "True", "Redundant"), ("PlacementDomainsKnown", "True", "AllLabelled"),
                            ("PlacementDomainsMismatch", "False", "Matches")] do
            match ← waitCondition t s r with
            | .error e => return .fail e
            | .ok () => pure ()
          return .pass },
      { name := "series: every partition has 3 located seats on 3 distinct nodes, no unknown seat, no zone series, nothing unresolved",
        run := do
          match ← waitSeriesOk "the placement series show the spread" with
          | .error e => return .fail e
          | .ok () => return .pass },
      { name := "a replica pod is deleted: the layout and the series recover, PlacementRedundant stays True",
        run := do
          match ← deleteReplica with
          | .pass =>
            match ← waitSeriesOk "the placement series recover" with
            | .error e => return .fail e
            | .ok () =>
              match ← waitCondition "PlacementRedundant" "True" "Redundant" with
              | .error e => return .fail e
              | .ok () => return .pass
          | other => return other } ] }

end FlareOperator.E2E.Tests.NodePlacementSpread

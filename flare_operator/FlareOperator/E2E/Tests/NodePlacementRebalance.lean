/-
  E2E/Tests/NodePlacementRebalance.lean — the automatic placement rebalance
  (StateMachine/Rebalance.lean; design copy placement 8, user decisions D1 / D2).

  3 data workers, 2 partitions x 2 copies + 2 spare proxies (6 flared pods).
  The layout is clashed BY CONSTRUCTION: two of the three workers are tainted
  while the cluster is deployed, so all six pods run on one worker and every copy
  of both partitions (and both masters) is on that worker. The taints are then
  moved (the other two workers open, the first closes) and the two spare proxies
  are re-created: they land on the other workers. The rebalance is held by its
  stop switch (the annotation flare.gree.net/placement-rebalance-paused) while
  this is built, so the test sees the plan BEFORE any move.

  Verdicts (from the pods' own `spec.nodeName` and the operator's map, not from
  the operator's own plan):
    - the plan is published (state Paused, 3 moves, Φ before [2, 1]) and nothing
      moves while it is paused;
    - the stop switch removed, under a write load through the all-pods Service,
      the placement CONVERGES to every partition's copies on different workers
      and the two masters on different workers, one rebuild at a time, no
      partition ever with fewer than its 2 copies, the operator restarted in the
      middle (the plan is resumed from status.placementPlan, no move twice);
    - 0 client errors and 0 acknowledged writes missing from the masters' copies;
    - after convergence NO further plan or move for a quiet window, Φ = 0, the
      condition PlacementRebalance Idle, no unresolved series.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.NodePlacementRebalance

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def cfg : ClusterConfig :=
  { name := "rebalance", «namespace» := "flare-rebalance", partitions := 2, replicas := 2, extraPods := 2,
    debugPod := "debug-rebalance", multiNode := true, podsPerWorker := 2, podSpread := "soft",
    -- the master move is an ordered (lossless) handover, which needs the successor's
    -- complete identity (pod UID, boot id, copy id); only the RocksDB flared reports
    -- the copy id (CI 48996935957: with the default backend the handover of p0 was
    -- held "does not report a complete identity" and aborted after 30 s)
    storageBackend := "rocksdb",
    -- hostname soft (the chart default), zone off; the pod template carries the soft constraint
    crPlacement := "      - { key: kubernetes.io/hostname, mode: \"soft\" }\n      - { key: topology.kubernetes.io/zone, mode: \"off\" }",
    -- short timings so a plan of three moves converges in minutes (the chart's
    -- defaults are 5 passes / 300 s / 600 s cool-down / 300 s notice)
    operatorEnv := [("FLARE_PLACEMENT_REBALANCE_INTERVAL_SECONDS", "2"),
                    ("FLARE_PLACEMENT_REBALANCE_STABLE_PASSES", "3"),
                    ("FLARE_PLACEMENT_REBALANCE_STABLE_SECONDS", "10"),
                    ("FLARE_PLACEMENT_REBALANCE_COOLDOWN_SECONDS", "15"),
                    ("FLARE_PLACEMENT_REBALANCE_NOTICE_SECONDS", "20"),
                    ("FLARE_PLACEMENT_REBALANCE_MOVE_TIMEOUT_SECONDS", "900"),
                    ("FLARE_PLACEMENT_REBALANCE_HALT_BACKOFF_SECONDS", "600"),
                    ("FLARE_PLACEMENT_REBALANCE_RESOLVE_BOUND_SECONDS", "1500")] }

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "node-ops-placement-rebalance", test := test }

private def ns : String := cfg.«namespace»

private def pausedAnnotation : String := "flare.gree.net/placement-rebalance-paused"

private def taint (node : String) : IO Unit :=
  discard <| kubectl ["taint", "nodes", node, "flare-e2e/hold=1:NoSchedule", "--overwrite"]

private def untaint (node : String) : IO Unit :=
  discard <| kubectl ["taint", "nodes", node, "flare-e2e/hold-"]

private def pause (on : Bool) : IO Unit :=
  discard <| kubectl (["annotate", "flarecluster", cfg.name, "-n", ns, "--overwrite"]
    ++ [if on then s!"{pausedAnnotation}=e2e-construction" else s!"{pausedAnnotation}-"])

/-- one seat of the operator's map with the pod's own node -/
private structure Seat where
  pod : String
  node : String
  /-- 0 master, 1 replica -/
  role : Nat
  partition : Nat
  /-- 0 = Active -/
  state : Nat
  deriving Repr, BEq

private def render (seats : List Seat) : String :=
  String.intercalate "; " (seats.map fun s => s!"p{s.partition}{if s.role == 0 then "M" else "s"}:{s.pod}@{s.node}{if s.state == 0 then "" else s!"(state {s.state})"}")

/-- the seats of the map joined to the pods' nodes, and the proxies' pods; `none`
    while the map or the pods cannot be read or a seat has no pod -/
private def layout (c : Ctx) : IO (Option (List Seat × List (String × String))) := do
  let some ps ← c.pods | return none
  let v ← c.nodeView
  if v.isEmpty then return none
  let mut seats : List Seat := []
  let mut proxies : List (String × String) := []
  for e in v do
    match ps.find? (·.name == podOfFqdn e.fqdn) with
    | none => if e.role != 2 then return none
    | some pod =>
      if e.role == 2 then proxies := proxies ++ [(pod.name, pod.node)]
      else if e.partition ≥ 0 then
        seats := seats ++ [{ pod := pod.name, node := pod.node, role := e.role, partition := e.partition.toNat, state := e.state }]
  return some (seats, proxies)

/-- Φ's node component and master component, from the pods' nodes -/
private def clashes (seats : List Seat) : Nat × Nat := Id.run do
  let mut c := 0
  for p in List.range cfg.partitions do
    let ns := (seats.filter (·.partition == p)).map (·.node)
    c := c + (ns.length - ns.eraseDups.length)
  let ms := (seats.filter (·.role == 0)).map (·.node)
  return (c, ms.length - ms.eraseDups.length)

private def planJson : IO (Option Lean.Json) := do
  match ← kubectlGetJsonpath "flarecluster" cfg.name ns "{.status.placementPlan}" with
  | .error _ => return none
  | .ok s => if s.trim.isEmpty then return none else return (Lean.Json.parse s).toOption

private def planNat (j : Lean.Json) (k : String) : Nat := (j.getObjValAs? Nat k).toOption.getD 0
private def planStr (j : Lean.Json) (k : String) : String := (j.getObjValAs? String k).toOption.getD ""

private def condition (type f : String) : IO String := do
  match ← kubectlGetJsonpath "flarecluster" cfg.name ns
      s!"\{.status.conditions[?(@.type==\"{type}\")].{f}}" with
  | .ok s => return s.trim
  | .error _ => return ""

private def operatorPods : IO (List (String × String)) := do
  match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={cfg.operatorName}", "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.metadata.uid}|{.status.phase}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok out => return (out.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [n, u, ph] => if n.isEmpty || ph != "Running" then none else some (n, u)
      | _ => none

private def metricLines (prefix_ : String) : IO (List String) := do
  match (← getPodIps s!"app={cfg.operatorName}" ns).head? with
  | none => return []
  | some ip =>
    match ← execInDebugPod cfg.debugPod ns
        s!"printf 'GET /metrics HTTP/1.0\\r\\nHost: x\\r\\n\\r\\n' | nc -w 3 {ip} 9090" with
    | .error _ => return []
    | .ok out => return (out.splitOn "\n").map String.trim |>.filter fun l => l.startsWith prefix_ && !l.startsWith "#"

private def lineValue (l : String) : Option Nat :=
  ((l.splitOn " ").getLast?.map fun v => ((v.trim.splitOn ".").headD v.trim)).bind String.toNat?

private def uidsOf (c : Ctx) (names : List String) : IO (List String) := do
  return ((← c.pods).getD []).filterMap fun p => if names.contains p.name then some p.uid else none

/-- shared across the tests of the suite: the worker the cluster was built on -/
private def builtOn : IO (Option String) := do
  match ← kubectlGetJsonpath "configmap" "rebalance-e2e-built-on" ns "{.data.node}" with
  | .ok s => return if s.trim.isEmpty then none else some s.trim
  | .error _ => return none

private def writeBuiltOn (node : String) : IO Unit := do
  discard <| kubectl ["create", "configmap", "rebalance-e2e-built-on", "-n", ns, s!"--from-literal=node={node}"]

def suite : TestSuite :=
  { name := "node-ops-placement-rebalance"
    setup := do
      cleanupCluster cfg
      let ws ← dataWorkers
      if ws.length != 3 then throw (IO.userError s!"{ws.length} schedulable data worker(s), 3 needed")
      -- the cluster is built on the first worker only: every copy there
      for w in ws.drop 1 do taint w
      deployCluster cfg
      let ok ← waitForStable cfg 60
      if !ok then throw (IO.userError "the cluster did not stabilize on one worker")
      writeBuiltOn (ws.head!)
      pause true
    teardown := do
      for w in (← dataWorkers) do untaint w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "construction: every copy of both partitions and both masters are on one worker, the other two pods are spare proxies on it too",
        run := do
          let c := ctx "construction"
          let some a ← builtOn | return .fail (notSetUp "the worker the cluster was built on is not recorded")
          let ok ← waitForCondition "the 4 seats are Active on one worker" 300 do
            match ← layout c with
            | some (seats, proxies) =>
              return seats.length == 4 && seats.all (fun s => s.state == 0 && s.node == a) && proxies.length == 2
                && proxies.all (·.2 == a)
            | none => return false
          if !ok then return .fail (notSetUp s!"not built on one worker: {(← layout c).map fun (s, p) => (render s, p)}")
          return .pass },
      { name := "construction: the other workers are opened and closed to the pods, the two spare proxies are re-created and land on them",
        run := do
          let c := ctx "spares"
          let some a ← builtOn | return .fail (notSetUp "no built-on worker")
          let ws ← dataWorkers
          for w in ws do if w != a then untaint w
          taint a
          let some (_, proxies) ← layout c | return .fail (unobservable "the layout cannot be read")
          let uids ← uidsOf c (proxies.map (·.1))
          for (p, _) in proxies do discard <| kubectl ["delete", "pod", p, "-n", ns, "--wait=false"]
          let ok ← waitForCondition "both spare proxies are back, Ready, on another worker" 300 do
            let some ps ← c.pods | return false
            let spares := ps.filter fun p => proxies.any (·.1 == p.name)
            return spares.length == 2 && spares.all fun p => p.ready && !p.deleting && !uids.contains p.uid && !p.node.isEmpty && p.node != a
          untaint a
          if !ok then return .fail (unobservable s!"the spare proxies did not come back off {a}: {(← c.pods).map fun ps => ps.map fun p => s!"{p.name}@{p.node} ready={p.ready}"}")
          let ok2 ← waitForCondition "the spares are registered as proxies, the seats unchanged" 180 do
            match ← layout c with
            | some (seats, prox) => return seats.length == 4 && seats.all (fun s => s.node == a && s.state == 0) && prox.length == 2 && prox.all (·.2 != a)
            | none => return false
          if !ok2 then return .fail (unobservable s!"the layout after the spares moved: {(← layout c).map fun (s, p) => (render s, p)}")
          return .pass },
      { name := "the plan is published before any move: state Paused, 3 moves, Φ before [2,1], the condition says so, and nothing moves while it is paused",
        run := do
          let c := ctx "plan-visible"
          let some a ← builtOn | return .fail (notSetUp "no built-on worker")
          let ok ← waitForCondition "status.placementPlan has a plan and the state Paused" 180 do
            match ← planJson with
            | some j => return planStr j "state" == "Paused" && (j.getObjVal? "plan").toOption.isSome
            | none => return false
          if !ok then return .fail s!"no paused plan: {← planJson}"
          let some j ← planJson | return .fail "status.placementPlan vanished"
          let plan := (j.getObjVal? "plan").toOption.getD Lean.Json.null
          let steps := ((plan.getObjVal? "steps").toOption.bind (·.getArr?.toOption)).map (·.size) |>.getD 0
          let before := ((plan.getObjVal? "phiBefore").toOption.map Lean.Json.compress).getD ""
          if steps != 3 || before != "[2,1]" then
            return .fail s!"the plan has {steps} step(s) and Φ before {before} (wanted 3 and [2,1]): {plan.compress}"
          if (← condition "PlacementRebalance" "reason") != "Paused" then
            return .fail s!"the condition PlacementRebalance is {← condition "PlacementRebalance" "reason"}: {← condition "PlacementRebalance" "message"}"
          -- nothing moves for 60 s while it is paused (the notice period and the stability are long over)
          let some (s0, _) ← layout c | return .fail (unobservable "the layout cannot be read")
          IO.sleep 60000
          let some (s1, _) ← layout c | return .fail (unobservable "the layout cannot be read")
          if s0 != s1 || !(s1.all fun s => s.node == a) then
            return .fail s!"the layout moved while paused: before {render s0}; after {render s1}"
          let done := match ← planJson with | some j => planNat j "stepsDone" | none => 0
          if done != 0 then return .fail s!"{done} step(s) were done while paused"
          return .pass },
      { name := "the stop switch removed under a write load, the placement converges one move at a time (copies never below 2, one rebuild in flight), the operator restarted in the middle",
        run := do
          let c := ctx "converge"
          match ← c.ensureLoadWriter with
          | .error e => return .fail (notSetUp e)
          | .ok () => pure ()
          let peerHost := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"
          if !(← c.startLoad "peer" peerHost 4 50) then return .fail (notSetUp "the write load did not start")
          IO.sleep 10000
          pause false
          c.event "stop switch removed; the plan may start"
          let mut converged := false
          let mut restarted := false
          let mut worstPrepare := 0
          let mut minSeats := 99
          let mut why := ""
          let startedAt ← nowSec
          for _ in [0:450] do
            IO.sleep 2000
            if (← nowSec) > startedAt + 900 then break
            let some (seats, proxies) ← layout c | continue
            -- one rebuild in flight: seats of the map that are not Active (a slave in Prepare)
            let inFlight := (seats.filter fun s => s.state != 0 && s.role == 1).length
            worstPrepare := Nat.max worstPrepare inFlight
            for p in List.range cfg.partitions do
              minSeats := Nat.min minSeats (seats.filter (·.partition == p)).length
            let (cc, mm) := clashes seats
            let done := match ← planJson with | some j => planNat j "stepsDone" | none => 0
            -- the operator is killed once, after the first move was done and before the last
            if !restarted && done ≥ 1 && done < 3 then
              restarted := true
              let ops ← operatorPods
              for (n, _) in ops do discard <| kubectl ["delete", "pod", n, "-n", ns, "--wait=false"]
              c.event s!"operator pod(s) {ops.map (·.1)} deleted after {done} step(s) (a restart mid-plan)"
              let back ← waitForCondition "the operator is back" 240 do
                let now ← operatorPods
                return !now.isEmpty && now.all fun (_, u) => !ops.any (·.2 == u)
              if !back then why := "the operator did not come back"; break
            if seats.length == 4 && seats.all (·.state == 0) && cc == 0 && mm == 0 && proxies.length == 2 then
              converged := true
              break
          let load ← c.stopLoad "peer" 4
          if !why.isEmpty then return .fail (unobservable why)
          if !converged then
            return .fail s!"the placement did not converge: {(← layout c).map fun (s, p) => (render s, p)}; plan {← planJson}"
          if worstPrepare > 1 then return .fail s!"{worstPrepare} rebuilds were in flight at once"
          if minSeats < cfg.replicas then return .fail s!"a partition had {minSeats} seat(s), fewer than its {cfg.replicas} copies"
          if !restarted then return .fail (notSetUp "the operator was not restarted mid-plan (the plan finished too fast to interrupt)")
          let some res := load | return .fail (unobservable "the load log could not be read or failed its integrity check")
          let st := loadStats res
          c.event (st.summary "peer")
          if st.errors != 0 then return .fail s!"{st.errors} client error(s) during the rebalance: {st.errorKinds}"
          -- the acknowledged writes are in the masters' copies (a key lives on the master of its partition)
          let some ps ← c.pods | return .fail (unobservable "the pods cannot be listed")
          let some (seats, _) ← layout c | return .fail (unobservable "the layout cannot be read")
          let acks := (res.recs.filter (·.ack)).map (·.toWrite)
          let mut union : List (String × String) := []
          for m in seats.filter (·.role == 0) do
            match ps.find? (·.name == m.pod) with
            | some pod =>
              match ← c.ownCopy pod.ip with
              | some d => union := union ++ d
              | none => return .fail (unobservable s!"the copy of master {m.pod} cannot be read")
            | none => return .fail (unobservable s!"no pod {m.pod}")
          let miss := missingAcks acks union
          if !miss.isEmpty then
            for w in miss.take 200 do c.art "missing.txt" s!"{w.key}={w.value} acked via {w.ip}"
            return .fail s!"{miss.length} acknowledged write(s) are missing from the masters' copies"
          return .pass },
      { name := "converged: the plan is done, Φ is 0 (series), the condition is Idle, and there is no unresolved series",
        run := do
          -- converged means every copy Active as well: after the master handover the old
          -- master's seat is re-seated as a slave and rebuilds (Prepare), a rebuild still
          -- in flight is not converged (CI 49011368674: nodes-3 was Prepare here)
          let c := ctx "converged"
          let ok ← waitForCondition "the condition PlacementRebalance is Idle and every copy is Active" 180 do
            if (← condition "PlacementRebalance" "reason") != "Idle" then return false
            match ← layout c with
            | some (seats, proxies) => return seats.length == 4 && seats.all (·.state == 0) && proxies.length == 2
            | none => return false
          if !ok then
            return .fail s!"PlacementRebalance is {← condition "PlacementRebalance" "reason"}: {← condition "PlacementRebalance" "message"}; layout {(← layout c).map fun (s, p) => (render s, p)}"
          let phis ← metricLines "flare_operator_placement_rebalance_phi{"
          if phis.isEmpty || !(phis.all fun l => lineValue l == some 0) then
            return .fail s!"the potential is not 0: {phis}"
          let unres ← metricLines "flare_operator_placement_unresolved{"
          if !unres.isEmpty then return .fail s!"unresolved series exist after convergence: {unres}"
          let some j ← planJson | return .fail "no status.placementPlan"
          if planNat j "stepsDone" < 3 then return .fail s!"only {planNat j "stepsDone"} step(s) are recorded as done: {j.compress}"
          return .pass },
      { name := "no oscillation: a quiet window after convergence makes no plan, no move, and the layout stays",
        run := do
          let c := ctx "quiet"
          let some j0 ← planJson | return .fail "no status.placementPlan"
          let some (s0, _) ← layout c | return .fail (unobservable "the layout cannot be read")
          -- 10 x stableSeconds (10) and more: the stability and cool-down windows pass many times over
          IO.sleep 240000
          let some j1 ← planJson | return .fail "no status.placementPlan"
          let some (s1, _) ← layout c | return .fail (unobservable "the layout cannot be read")
          if planNat j1 "plansTotal" != planNat j0 "plansTotal" || planNat j1 "stepsDone" != planNat j0 "stepsDone" then
            return .fail s!"the rebalance acted in the quiet window: before {j0.compress}; after {j1.compress}"
          -- the placement (pod → node, partition, role) must stay; a seat's state is not placement:
          -- Prepare → Active of the same seat is a rebuild finishing, reported but not oscillation
          let place (ss : List Seat) := ss.map fun s => (s.pod, s.node, s.partition, s.role)
          if place s0 != place s1 then return .fail s!"the placement changed in the quiet window: {render s0} -> {render s1}"
          for (a, b) in s0.zip s1 do
            if a.state != b.state then
              if a.state != 0 && b.state == 0 then
                c.event s!"seat {a.pod} went Prepare → Active in the quiet window (a rebuild finishing, not a move)"
              else return .fail s!"a seat left Active in the quiet window (a new rebuild): {render s0} -> {render s1}"
          if planStr j1 "state" != "Idle" then return .fail s!"the state is {planStr j1 "state"}"
          return .pass } ] }

end FlareOperator.E2E.Tests.NodePlacementRebalance

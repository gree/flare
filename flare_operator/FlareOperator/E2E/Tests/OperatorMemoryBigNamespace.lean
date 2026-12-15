/-
  E2E/Tests/OperatorMemoryBigNamespace.lean — the operator container's memory
  with many large pods in the cluster.

  The cordon move's plan and the move-readiness prediction read the pods of
  the nodes that pass the node-only checks for the pod (and of their topology
  domain for an anti-affinity term), `Bridge.readPodsOnNodes`, a page at a
  time; the pods of a cordoned, tainted or not-Ready node are not read. This
  suite's load pods have no nodeSelector, so the scheduler puts them on the
  cluster's nodes, flare workers included: the ones on a candidate node are
  still read (a page at a time), so the bound below still covers the paged
  read of big pods; the ones on the cordoned target are not read. Memory must
  not grow with the number or size of those pods. A local probe against a fake
  kubectl measured the Lean process alone; this measures what the chart's
  memory limit applies to: the whole operator container (the Lean process and
  its kubectl children), in a cluster, with the chart's default limit set on
  the container.

  Flow: a flare cluster (node guard + cordon move on, as the cordon suites) →
  `memory.peak` of the operator container → 300 sleeping pods of ~50 KB of
  annotations each in the same namespace → `memory.peak` → the cordon of a
  worker that holds a flared pod (the move's plan reads the candidate nodes' pods) and
  one move-readiness pass over the candidate nodes' pods → `memory.peak`.

  Verdict (never loosened): the operator container did not restart (an
  OOMKill is a restart), and its peak after planning stays under the chart's
  default limit (helm/flare-operator values.yaml, `resources.limits.memory`)
  minus 20 %. `memory.peak` includes the page cache charged to the container,
  so it is an upper bound of what the OOM killer sees.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.OperatorMemoryBigNamespace

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

/-- the number of sleeping pods, and the size of their annotations -/
def nLoadPods : Nat := 300
def annotationBytes : Nat := 50000

/-- the margin under the chart's limit, in percent -/
def marginPercent : Nat := 20

/-- Kubernetes quantity of bytes (`256Mi`, `1Gi`, `512M`, `1000`); `none` if it is not one. -/
def parseBytes (q : String) : Option Nat :=
  let q := q.trim
  let digits := q.takeWhile Char.isDigit
  let unit := q.drop digits.length
  match digits.toNat? with
  | none => none
  | some n =>
    match unit with
    | "" => some n
    | "Ki" => some (n * 1024)
    | "Mi" => some (n * 1024 * 1024)
    | "Gi" => some (n * 1024 * 1024 * 1024)
    | "K" | "k" => some (n * 1000)
    | "M" => some (n * 1000 * 1000)
    | "G" => some (n * 1000 * 1000 * 1000)
    | _ => none

/-- The top-level `resources.limits.memory` of the chart's values.yaml (the operator's). -/
def chartMemoryLimit (values : String) : Option String := Id.run do
  let mut inResources := false
  let mut inLimits := false
  for l in values.splitOn "\n" do
    if l.startsWith "resources:" then inResources := true; inLimits := false
    else if inResources && !l.isEmpty && !l.startsWith " " && !l.startsWith "#" then inResources := false; inLimits := false
    else if inResources && l.trim == "limits:" then inLimits := true
    else if inResources && inLimits && l.trim.startsWith "memory:" then
      let v := (l.trim.drop "memory:".length).trim
      return some ((v.splitOn " ").headD v).trim
    else if inResources && inLimits && l.startsWith "  " && !l.startsWith "    " && !l.trim.isEmpty then inLimits := false
  return none

/-- the largest peak that passes: the limit minus the margin -/
def threshold (limit : Nat) : Nat := limit * (100 - marginPercent) / 100

private def cfg : ClusterConfig :=
  { name := "opmem", «namespace» := "flare-opmem", partitions := 1, replicas := 2,
    debugPod := "debug-opmem", storageBackend := "rocksdb", useTmpfs := true,
    drainSeconds := 60, pdbMaxUnavailable := some 1, multiNode := true,
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    -- the chart's default, so that an OOMKill here is the one a cluster would see
    operatorMemoryLimit := "256Mi" }

private def ctx : Ctx := { cfg := cfg, suite := "operator-memory-big-namespace", test := "big-namespace" }

private def loadLabel : String := "app=opmem-load"

private def mib (n : Nat) : String := s!"{n / 1048576} MiB"

private def operatorPod : IO (Option String) := do
  match ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "-o",
      "jsonpath={.items[0].metadata.name}"] with
  | .ok o => return if o.trim.isEmpty then none else some o.trim
  | .error _ => return none

/-- (restartCount, last terminated reason) of the operator container -/
private def operatorRestarts : IO (Option (Nat × String)) := do
  match ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "-o",
      "jsonpath={range .items[*]}{.status.containerStatuses[?(@.name==\"flare-operator\")].restartCount}|{.status.containerStatuses[?(@.name==\"flare-operator\")].lastState.terminated.reason}{\"\\n\"}{end}"] with
  | .error _ => return none
  | .ok o =>
    let rows := (o.splitOn "\n").filter (!·.trim.isEmpty)
    let mut n := 0
    let mut reasons : List String := []
    for r in rows do
      match r.splitOn "|" with
      | [c, why] => n := n + c.trim.toNat?.getD 0; if !why.trim.isEmpty then reasons := reasons ++ [why.trim]
      | _ => pure ()
    return some (n, String.intercalate "," reasons)

/-- The cgroup counters of the operator container, read inside it (cgroup v2,
    else v1): peak, current, limit, and the anon / file split of v2. -/
private structure Mem where
  peak : Nat
  current : Nat
  limit : String
  split : String

private def readMem (pod : String) : IO (Except String Mem) := do
  let script := "cg=/sys/fs/cgroup; if [ -f $cg/memory.peak ]; then " ++
    "echo peak=$(cat $cg/memory.peak); echo current=$(cat $cg/memory.current); echo max=$(cat $cg/memory.max); " ++
    "grep -E '^(anon|file) ' $cg/memory.stat | tr ' ' '=' ; " ++
    "else echo peak=$(cat $cg/memory/memory.max_usage_in_bytes); echo current=$(cat $cg/memory/memory.usage_in_bytes); " ++
    "echo max=$(cat $cg/memory/memory.limit_in_bytes); fi"
  match ← kubectl ["exec", "-n", cfg.«namespace», pod, "-c", "flare-operator", "--", "sh", "-c", script] with
  | .error e => return .error s!"memory of {pod} unreadable: {e.take 300}"
  | .ok o =>
    let kv := (o.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "=" with
      | [k, v] => some (k, v)
      | _ => none
    let get := fun k => (kv.find? (·.1 == k)).map (·.2)
    match (get "peak").bind String.toNat?, (get "current").bind String.toNat? with
    | some p, some cur =>
      let sp := String.intercalate " " ((kv.filter fun (k, _) => k == "anon" || k == "file").map fun (k, v) =>
        s!"{k}={(v.toNat?.map mib).getD v}")
      return .ok { peak := p, current := cur, limit := (get "max").getD "?", split := sp }
    | _, _ => return .error s!"memory counters of {pod} did not parse: {o.take 300}"

private def report (c : Ctx) (label : String) (m : Mem) : IO Unit := do
  let line := s!"{label}: peak {m.peak} B ({mib m.peak}), current {mib m.current}, container limit {m.limit} {m.split}"
  c.event line
  c.art "memory.txt" line

private def annotation (i : Nat) : String :=
  let chunk := String.mk (List.replicate 1000 (Char.ofNat (97 + i % 26)))
  String.join (List.replicate (annotationBytes / 5 / 1000) chunk)

private def podYaml (i : Nat) : String :=
  let annos := String.join ((List.range 5).map fun k => s!"    a{k}: \"{annotation (i + k)}\"\n")
  s!"apiVersion: v1
kind: Pod
metadata:
  name: opmem-load-{i}
  namespace: {cfg.«namespace»}
  labels:
    app: opmem-load
  annotations:
{annos}spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: sleep
      image: {cfg.debugImage}
      imagePullPolicy: IfNotPresent
      command: [\"sleep\", \"86400\"]
      resources:
        requests:
          cpu: 1m
          memory: 1Mi
        limits:
          cpu: 10m
          memory: 8Mi
"

private def createLoadPods : IO (Except String Unit) := do
  let batch := 20
  for b in List.range ((nLoadPods + batch - 1) / batch) do
    let ids := (List.range batch).map (b * batch + ·) |>.filter (· < nLoadPods)
    let path := s!"/tmp/opmem-load-{b}.yaml"
    IO.FS.writeFile path (String.intercalate "---\n" (ids.map podYaml))
    let r ← kubectl ["apply", "-f", path]
    try IO.FS.removeFile path catch _ => pure ()
    match r with
    | .error e => return .error s!"creating the load pods (batch {b}): {e.take 300}"
    | .ok _ => pure ()
  return .ok ()

private def countLoadPods (phase : Option String := none) : IO Nat := do
  let sel := match phase with
    | some p => ["--field-selector", s!"status.phase={p}"]
    | none => []
  match ← kubectl (["get", "pods", "-n", cfg.«namespace», "-l", loadLabel, "--no-headers", "-o", "name"] ++ sel) with
  | .ok o => return ((o.splitOn "\n").filter (!·.trim.isEmpty)).length
  | .error _ => return 0

private def deleteLoadPods : IO Unit :=
  discard <| kubectl ["delete", "pods", "-n", cfg.«namespace», "-l", loadLabel, "--wait=false", "--grace-period=0", "--force"]

private def operatorLogs : IO String :=
  kubectlLogsLabel s!"app={cfg.operatorName}" cfg.«namespace» 2000

private def containsSub (s sub : String) : Bool := (s.splitOn sub).length > 1

private def run : IO TestResult := do
  let c := ctx
  -- the limit the peak is judged against: the chart in this checkout
  let chart ← helmChartDir
  let values ← IO.FS.readFile s!"{chart}/values.yaml"
  let some limStr := chartMemoryLimit values
    | return .fail (notSetUp "resources.limits.memory was not found in the chart's values.yaml")
  let some limit := parseBytes limStr
    | return .fail (notSetUp s!"the chart's memory limit {limStr} is not a quantity")
  if parseBytes cfg.operatorMemoryLimit != some limit then
    return .fail (notSetUp s!"the suite runs the operator under {cfg.operatorMemoryLimit}, the chart's default is {limStr}: the suite's limit must follow the chart")
  let bound := threshold limit
  c.conditions [s!"load: {nLoadPods} pods x {annotationBytes} B of annotations; chart limit {limStr} ({limit} B), verdict bound {bound} B ({mib bound}, limit - {marginPercent} %)"]
  let some pod ← operatorPod | return .fail (notSetUp "no operator pod")
  let some (r0, _) ← operatorRestarts | return .fail (unobservable "the operator's restart count is unreadable")
  let .ok m0 ← readMem pod | return .fail (unobservable "the operator's memory is unreadable before the pods")
  report c "before the pods" m0
  -- the load
  match ← createLoadPods with
  | .error e => deleteLoadPods; return .fail (notSetUp e)
  | .ok () => pure ()
  let listed ← waitForCondition s!"{nLoadPods} load pods exist" 300 do return (← countLoadPods) ≥ nLoadPods
  if !listed then
    deleteLoadPods
    return .fail (notSetUp s!"only {← countLoadPods} of {nLoadPods} load pods exist")
  -- let the ones that can run start; a Pending pod is listed all the same
  discard <| waitForCondition "the load pods are scheduled (Pending ones are listed too)" 120 do
    return (← countLoadPods (some "Running")) ≥ nLoadPods
  c.event s!"load pods: {← countLoadPods (some "Running")} Running, {← countLoadPods (some "Pending")} Pending of {nLoadPods}"
  -- the operator's next passes list them (the readiness pass runs every 120 s)
  IO.sleep 30000
  let .ok m1 ← readMem pod | deleteLoadPods; return .fail (unobservable "the operator's memory is unreadable after the pods")
  report c "after the pods" m1
  -- the planning pass: cordon a worker that holds a flared pod
  let some ps ← c.pods | deleteLoadPods; return .fail (unobservable "the flared pods cannot be listed")
  let some target := (ps.find? (·.node != "")).map (·.node)
    | deleteLoadPods; return .fail (notSetUp "no flared pod is on a node")
  c.event s!"cordon {target} (it holds {(ps.filter (·.node == target)).map (·.name)})"
  match ← kubectl ["cordon", target] with
  | .error e => deleteLoadPods; return .fail (notSetUp s!"cordon failed: {e.take 200}")
  | .ok _ => pure ()
  let moveSeen ← waitForCondition "the cordon move planned (NODE MOVE in the operator log)" 240 do
    return containsSub (← operatorLogs) "NODE MOVE"
  c.event s!"cordon move logged: {moveSeen}"
  -- one move-readiness pass over the candidate nodes' pods follows the cordon (every 120 s)
  IO.sleep 130000
  let after ← readMem pod
  let restarts ← operatorRestarts
  uncordon target
  deleteLoadPods
  let gone ← waitForCondition "the load pods are gone" 180 do return (← countLoadPods) == 0
  c.event s!"load pods cleaned up: {gone}"
  match after, restarts with
  | .error e, _ => return .fail (unobservable e)
  | _, none => return .fail (unobservable "the operator's restart count is unreadable after the planning")
  | .ok m2, some (r2, why) =>
    report c "after the planning pass" m2
    let summary := s!"peak before {mib m0.peak}, after the pods {mib m1.peak}, after planning {mib m2.peak}; bound {mib bound} (limit {limStr} - {marginPercent} %); restarts {r0} -> {r2} {why}; cordon move logged {moveSeen}"
    c.art "memory.txt" s!"RESULT {summary}"
    if r2 != r0 then
      return .fail s!"the operator container restarted ({r0} -> {r2}, last termination: {why}): {summary}"
    if !moveSeen then
      return .fail (unobservable s!"no cordon move planning was logged, the planning path may not have run: {summary}")
    if m2.peak > bound then
      return .fail s!"the operator's peak after planning exceeds the chart's limit minus {marginPercent} %: {summary}"
    return .pass

def suite : TestSuite :=
  { name := "operator-memory-big-namespace"
    setup := do
      cleanupCluster cfg
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      deleteLoadPods
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := s!"the operator container stays under the chart's memory limit minus {marginPercent} % with {nLoadPods} pods of {annotationBytes / 1000} KB in the namespace, and does not restart"
        run := run } ] }

end FlareOperator.E2E.Tests.OperatorMemoryBigNamespace

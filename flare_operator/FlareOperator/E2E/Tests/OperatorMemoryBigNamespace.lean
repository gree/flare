/-
  E2E/Tests/OperatorMemoryBigNamespace.lean — the operator container's memory
  with many large pods in the cluster.

  `Bridge.readPlacedPods` lists every pod of the cluster (other workloads'
  too) for the cordon move's plan and the move-readiness prediction. It reads
  a page at a time, so the operator's memory must not grow with the number or
  size of those pods. A local probe against a fake kubectl measured the Lean
  process alone; this measures what the chart's memory limit applies to: the
  whole operator container (the Lean process and its kubectl children), in a
  cluster, with the chart's default limit set on the container.

  Flow: a flare cluster (node guard + cordon move on, as the cordon suites) →
  `memory.peak` of the operator container → 300 sleeping pods of ~50 KB of
  annotations each in the same namespace → `memory.peak` → the cordon of a
  worker that holds a flared pod (the move's plan reads the placed pods) and
  one move-readiness pass over the full list → `memory.peak`.

  A sampler inside the operator container (every ~200 ms: memory.current, the
  memory.stat kinds, and per process VmRSS/VmHWM/RssAnon/threads/command line)
  breaks the peak down into the Lean process and the kubectl children; it is
  diagnostics (events `memory sampler [...]`, artifacts `breakdown.txt` and
  `memory-samples.txt`) and takes no part in the verdict.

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

/-! ### The breakdown sampler (diagnostic only: it never enters the verdict)

`memory.peak` is the cgroup's high-water mark: every process of the operator
container counts (the Lean process, each `kubectl` child and its `timeout`
wrapper, tini), and so does the page cache. A sampler runs inside the container
(`kubectl exec`, plain `sh` over `/proc`, the image has no `ps`) every ~200 ms
and prints one line: `memory.current`, the `memory.stat` kinds, and per process
its name, VmRSS, VmHWM, RssAnon, thread count and command line. The test side
keeps the maximum of each number per phase, so the peak can be read as "the
Lean process itself" + "N kubectl children at once". The sampler's own `sh` and
`sleep` (about 1 MiB each) are counted apart, as `sampler`. -/

private def samplerScript : String := String.intercalate "\n" [
  "cg=/sys/fs/cgroup",
  "[ -f $cg/memory.current ] || { echo NOCGV2; exit 0; }",
  "i=0",
  "while [ $i -lt 4000 ]; do",
  "i=$((i+1))",
  "read -r cur < $cg/memory.current",
  "line=\"S $i cur=$cur\"",
  "while read -r k v; do case $k in anon|file|kernel|kernel_stack|slab|sock|shmem|percpu|pagetables) line=\"$line $k=$v\";; esac; done < $cg/memory.stat",
  "for d in /proc/[0-9]*; do",
  "nm=; rss=0; hwm=0; an=0; th=0",
  "while read -r k v u; do case $k in Name:) nm=$v;; VmRSS:) rss=$v;; VmHWM:) hwm=$v;; RssAnon:) an=$v;; Threads:) th=$v;; esac; done 2>/dev/null < $d/status",
  "[ -n \"$nm\" ] || continue",
  "cmd=; IFS= read -r cmd 2>/dev/null < $d/cmdline",
  "line=\"$line|${d#/proc/}:$nm:$rss:$hwm:$an:$th:$cmd\"",
  "done",
  "echo \"$line\"",
  "sleep 0.2",
  "done"]

/-- a process of the container, from `/proc/PID/status` (kB) -/
private structure Proc where
  nm : String
  rssKb : Nat
  hwmKb : Nat
  anonKb : Nat
  threads : Nat
  cmd : String

private def kindOf (nm : String) : String :=
  if nm == "sh" || nm == "sleep" then "sampler" else nm

/-- the highest value seen per key (`cgroup.anon` in B, `kubectl.rss1_kB` in kB, counts) -/
private def bump (l : List (String × Nat)) (k : String) (v : Nat) : List (String × Nat) :=
  if l.any (·.1 == k) then l.map fun (k', v') => if k' == k then (k', max v v') else (k', v') else l ++ [(k, v)]

private def getm (l : List (String × Nat)) (k : String) : Nat := ((l.find? (·.1 == k)).map (·.2)).getD 0

private structure Agg where
  samples : Nat := 0
  m : List (String × Nat) := []
  /-- the sample with the highest `memory.current` -/
  peakAt : String := ""
  /-- the sample with the most kubectl children at once -/
  kubectlAt : String := ""
  /-- the largest kubectl child -/
  bigKubectl : String := ""

private def sum (l : List Nat) : Nat := l.foldl (· + ·) 0
private def maxOf (l : List Nat) : Nat := l.foldl max 0

private def describeProcs (ps : List Proc) : String :=
  String.intercalate "; " (ps.map fun p => s!"{p.nm} {p.rssKb}kB {(p.cmd.take 70)}")

private def Agg.add (a : Agg) (t cur : Nat) (stat : List (String × Nat)) (procs : List Proc) : Agg := Id.run do
  let mut m := bump a.m "cgroup.current" cur
  for (k, v) in stat do m := bump m s!"cgroup.{k}" v
  for k in (procs.map (kindOf ·.nm)).eraseDups do
    let ps := procs.filter (kindOf ·.nm == k)
    m := bump m s!"{k}.count" ps.length
    m := bump m s!"{k}.rss1_kB" (maxOf (ps.map (·.rssKb)))
    m := bump m s!"{k}.rssSum_kB" (sum (ps.map (·.rssKb)))
    m := bump m s!"{k}.hwm1_kB" (maxOf (ps.map (·.hwmKb)))
    m := bump m s!"{k}.anon1_kB" (maxOf (ps.map (·.anonKb)))
    m := bump m s!"{k}.threads" (maxOf (ps.map (·.threads)))
  let kube := procs.filter (·.nm == "kubectl")
  let mut peakAt := a.peakAt
  if cur > getm a.m "cgroup.current" then
    peakAt := s!"t={t}ms current {mib cur}: {describeProcs procs}"
  let mut kubectlAt := a.kubectlAt
  if kube.length > getm a.m "kubectl.count" then
    kubectlAt := s!"t={t}ms {kube.length} kubectl: {describeProcs kube}"
  let mut big := a.bigKubectl
  if maxOf (kube.map (·.rssKb)) > getm a.m "kubectl.rss1_kB" then
    match kube.find? (·.rssKb == maxOf (kube.map (·.rssKb))) with
    | some p => big := s!"{p.rssKb}kB (VmHWM {p.hwmKb}kB, anon {p.anonKb}kB): {p.cmd.take 120}"
    | none => pure ()
  return { samples := a.samples + 1, m, peakAt, kubectlAt, bigKubectl := big }

/-- `S N cur=B anon=B ... |pid:name:rss:hwm:anon:threads:cmdline|...` -/
private def parseSample (l : String) : Option (Nat × List (String × Nat) × List Proc) :=
  if !l.startsWith "S " then none else
  match l.trim.splitOn "|" with
  | [] => none
  | head :: rest =>
    let kv := (head.splitOn " ").filterMap fun tok =>
      match tok.splitOn "=" with
      | [k, v] => v.toNat?.map (k, ·)
      | _ => none
    match kv.find? (·.1 == "cur") with
    | none => none
    | some (_, cur) =>
      let procs := rest.filterMap fun p =>
        match p.splitOn ":" with
        | _pid :: nm :: rss :: hwm :: an :: th :: cmd => do
          let r ← rss.toNat?
          let h ← hwm.toNat?
          let a ← an.toNat?
          let t ← th.toNat?
          pure { nm, rssKb := r, hwmKb := h, anonKb := a, threads := t, cmd := String.intercalate ":" cmd : Proc }
        | _ => none
      some (cur, kv.filter (·.1 != "cur"), procs)

private structure SamplerState where
  phase : String := "start"
  aggs : List (String × Agg) := []
  samples : Nat := 0
  failed : String := ""

private def SamplerState.update (s : SamplerState) (key : String) (f : Agg → Agg) : SamplerState :=
  if s.aggs.any (·.1 == key) then { s with aggs := s.aggs.map fun (k, a) => if k == key then (k, f a) else (k, a) }
  else { s with aggs := s.aggs ++ [(key, f {})] }

private structure Sampler where
  stop : IO Unit
  state : IO.Ref SamplerState

private def startSampler (c : Ctx) (pod : String) : IO (Option Sampler) := do
  try
    let args : Array String := #["exec", "-n", cfg.«namespace», pod, "-c", "flare-operator", "--", "sh", "-c", samplerScript]
    let child ← IO.Process.spawn { cmd := "kubectl", args := args, stdin := .null, stdout := .piped, stderr := .null }
    let st ← IO.mkRef ({} : SamplerState)
    let t0 ← IO.monoMsNow
    let dir ← c.dir
    let task ← IO.asTask (prio := .dedicated) do
      let h? ← match dir with
        | some d => some <$> IO.FS.Handle.mk s!"{d}/memory-samples.txt" .append
        | none => pure none
      repeat
        let l ← child.stdout.getLine
        if l.isEmpty then break
        if l.startsWith "NOCGV2" then
          st.modify fun s => { s with failed := "no cgroup v2 memory.current in the container" }
          break
        match parseSample l with
        | none => pure ()
        | some (cur, stat, procs) =>
          let t := (← IO.monoMsNow) - t0
          st.modify fun s =>
            let s := { s with samples := s.samples + 1 }
            (s.update s.phase (·.add t cur stat procs)).update "all" (·.add t cur stat procs)
          if let some h := h? then
            let kube := procs.filter (·.nm == "kubectl")
            let lean := procs.filter (·.nm == "flare_operator")
            h.putStrLn s!"{t} cur={cur} {String.intercalate " " (stat.map fun (k, v) => s!"{k}={v}")} kubectl={kube.length}/{sum (kube.map (·.rssKb))}kB lean_rss={sum (lean.map (·.rssKb))}kB procs={procs.length} {(kube.map (·.cmd.take 50))}"
            h.flush
    return some { state := st, stop := do
      try child.kill catch _ => pure ()
      discard <| IO.wait task
      try discard child.wait catch _ => pure () }
  catch e =>
    c.event s!"memory sampler not started: {e}"
    return none

private def mibKb (kb : Nat) : String := s!"{kb / 1024}.{(kb % 1024) * 10 / 1024} MiB"

/-- The phase that just ended: its maxima, as event lines and `breakdown.txt`. -/
private def sampleReport (c : Ctx) (sp : Option Sampler) (key : String) : IO Unit := do
  let some sp := sp | return
  let s ← sp.state.get
  if s.failed != "" then c.event s!"memory sampler [{key}]: {s.failed}"
  let some (_, a) := s.aggs.find? (·.1 == key)
    | c.event s!"memory sampler [{key}]: no sample"; return
  let g := fun k => getm a.m k
  let stat := String.intercalate " " ((a.m.filter (·.1.startsWith "cgroup.") |>.filter (·.1 != "cgroup.current")).map fun (k, v) => s!"{k.drop 7}={mib v}")
  let kinds := (a.m.filter (·.1.endsWith ".count")).map (·.1.dropRight 6)
  c.event s!"memory sampler [{key}]: {a.samples} samples; memory.current max {mib (g "cgroup.current")}; max of each memory.stat kind: {stat}"
  for k in kinds do
    c.event s!"memory sampler [{key}] {k}: max concurrent {g s!"{k}.count"}, largest one RSS {mibKb (g s!"{k}.rss1_kB")} (VmHWM {mibKb (g s!"{k}.hwm1_kB")}, anon {mibKb (g s!"{k}.anon1_kB")}), max summed RSS {mibKb (g s!"{k}.rssSum_kB")}, max threads {g s!"{k}.threads"}"
  c.event s!"memory sampler [{key}] sample at the highest memory.current: {a.peakAt}"
  c.event s!"memory sampler [{key}] sample with the most kubectl children: {a.kubectlAt}"
  c.event s!"memory sampler [{key}] largest kubectl child: {a.bigKubectl}"
  c.art "breakdown.txt" s!"[{key}] samples={a.samples} {String.intercalate " " (a.m.map fun (k, v) => s!"{k}={v}")}"
  c.art "breakdown.txt" s!"[{key}] peak: {a.peakAt}"
  c.art "breakdown.txt" s!"[{key}] kubectl: {a.kubectlAt}"
  c.art "breakdown.txt" s!"[{key}] big kubectl: {a.bigKubectl}"

/-- Close the phase `ended` (report it) and open `next`. -/
private def samplePhase (c : Ctx) (sp : Option Sampler) (ended next : String) : IO Unit := do
  sampleReport c sp ended
  if let some sp := sp then sp.state.modify fun s => { s with phase := next }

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

private def runWith (sp : Option Sampler) : IO TestResult := do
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
  samplePhase c sp "idle-before-pods" "pods-created-to-30s-after"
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
  samplePhase c sp "pods-created-to-30s-after" "cordon-and-planning"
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
  -- one move-readiness pass over the full list follows the cordon (every 120 s)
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
    sampleReport c sp "cordon-and-planning"
    sampleReport c sp "all"
    let summary := s!"peak before {mib m0.peak}, after the pods {mib m1.peak}, after planning {mib m2.peak}; bound {mib bound} (limit {limStr} - {marginPercent} %); restarts {r0} -> {r2} {why}; cordon move logged {moveSeen}"
    c.art "memory.txt" s!"RESULT {summary}"
    if r2 != r0 then
      return .fail s!"the operator container restarted ({r0} -> {r2}, last termination: {why}): {summary}"
    if !moveSeen then
      return .fail (unobservable s!"no cordon move planning was logged, the planning path may not have run: {summary}")
    if m2.peak > bound then
      return .fail s!"the operator's peak after planning exceeds the chart's limit minus {marginPercent} %: {summary}"
    return .pass

private def run : IO TestResult := do
  -- the breakdown sampler runs for the whole test; it is diagnostics only
  let sp ← match ← operatorPod with
    | some pod => startSampler ctx pod
    | none => pure none
  sp.map (·.state.modify fun s => { s with phase := "idle-before-pods" }) |>.getD (pure ())
  try runWith sp
  finally
    if let some sp := sp then sp.stop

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

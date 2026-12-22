/-
  perf-compare: the release performance rule (spec, "release conditions 2").

  Before an rc is released, response time and resource use must not move far from the previous rc, and the
  web service's experience must not be harmed. This suite runs ONE image set (flared + operator) on the same
  kind cluster shape, the same config and the same load, and writes what it measured; the comparison of two
  runs (the previous release's images and the candidate's) is scripts/perf_compare.py.

  Image set, by FLARE_E2E_PERF_SET (the workflow input perf_image_set):
    previous   the released images ghcr.io/gree/flare-node-rocksdb:<FLARE_E2E_PERF_PREV_TAG> and
               ghcr.io/gree/flare-operator:<tag> (pulled, like the upgrade suites' released images)
    candidate  the build under test (flare-node-rocksdb:test, flare-operator:test)
    both       previous, then candidate, one after the other in this run (the same runner)
    both-reversed  candidate, then previous (to see an order effect)
    unset / none: the suite deploys nothing and its tests skip.

  Cluster: 2 partitions x 3 copies (6 flared pods), RocksDB on a PVC, drain preStop, the E2E defaults for
  everything else. Both image sets boot the same extra.conf (perfConf): the hybrid replication production runs
  (identity forward + WAL follow) and one connection limit and listen backlog. Without it the E2E default
  follow lines reached the candidate only (walFollowByDefault skips an image override) and each release kept
  its own compiled max-connection / back-log (128 / 30 before, 8192 / 8192 after), so the two runs differed
  in configuration, not only in code. Every key is one the previous release reads.

  Load (the writer of LoadWriter.lean, mode `mix`): a web service's shape. A new connection for every request
  (clients connect for each use), set:get 1:3, ~10 % of the keys carry a ~6 KB value and the rest ~100 B, a
  bounded key space (sets overwrite, so the data does not grow by design), FLARE_E2E_PERF_RATE commands/s per
  flared pod (300). Half of the writers use partition 0's client Service and half partition 1's. Every request
  is recorded by the writer (send and reply time, reply); a log without its END marker is rejected, not read as
  "no error".

  Phases (each its own artifact entry):
    steady       1x the rate, FLARE_E2E_PERF_PHASE_MIN minutes (10)
    peak         FLARE_E2E_PERF_PEAK x the rate (5), the same minutes
    ops-restart  1x, a graceful delete of the master of partition 0 (handover, restart) under load
    ops-reload   1x, SIGHUP of every flared (a config reload) under load
    long         1x, FLARE_E2E_PERF_LONG_MIN minutes (10; a nightly / manual run sets 60): growth over time

  Per phase: the writers' summaries (latency p50 / p99 / p99.9 / max, errors, requests over 100 ms and 2 s) and,
  every FLARE_E2E_PERF_SAMPLE_SECS (30) per flared pod: cgroup CPU, working set, page cache, threads, fds, data
  directory size, flared_thread_queue_total and the proxy in-flight gauge (scripts/perf_sample.sh).

  Diagnosis records (peak-timeout investigation; every phase, both image sets, same figures):
    runner     scripts/perf_host_sample.py on the machine hosting the kind nodes, every FLARE_E2E_PERF_HOST_SECS (5):
               /proc/stat (all CPUs and each CPU) and /proc/pressure/{cpu,memory,io} (some/full avg10 and total)
    pods       scripts/perf_pod_fast.sh inside every flared pod, every FLARE_E2E_PERF_FAST_SECS (5): cgroup cpu.stat
               (usage, nr_periods, nr_throttled, throttled_usec), flared cmd_get / cmd_set / connections, own_role
    writers    per 30 s: planned slots, sent, skipped, schedule lag (mean / max), peak in flight (LoadWriter.lean);
               requests, over 2 s, TIMEOUT and errors per 30 s (scripts/perf_summarize.py)
  scripts/perf_diag.py turns them into perf-<set>.diag.md (and compares two results).

  Separation of the load generation (off by default, the same for both image sets):
    FLARE_E2E_PERF_ISOLATE=nodes    a multi-node kind cluster: flared on the data workers (2 per worker), the writer
                                    pods on the control-plane node (the workflow's perf_isolate input also pins each
                                    group of nodes to its own CPUs with docker update --cpuset-cpus)
    FLARE_E2E_PERF_WRITER_CPU=Q     every writer pod gets CPU request = limit Q (e.g. 250m): the load generators
                                    cannot take more of the node than that (a late writer shows as schedule lag)

  Result: $FLARE_E2E_PERF_DIR (default ../ci-results/perf-compare)/perf-<set>.json and perf-<set>.md. The test
  passes when every phase ran and every load log was observed; whether the numbers are acceptable is decided by
  perf_compare.py on the two results, not here.

  Knobs (environment): FLARE_E2E_PERF_RATE, _PEAK, _PHASE_MIN, _LONG_MIN, _OPS_SECS (300), _SAMPLE_SECS,
  _WORKER_RATE (100 requests/s per writer), _WORKERS_PER_POD (2 per load in a writer pod), _KEYS (5000 per
  writer), _PREV_TAG, _PREV_REGISTRY (ghcr.io/gree), _DIR, _HOST_SECS (5), _FAST_SECS (5), _ISOLATE, _WRITER_CPU,
  _CPUSETS (a text the workflow sets, recorded in the result).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.PerfRound
import FlareOperator.Kubectl
import Lean.Data.Json

namespace FlareOperator.E2E.Tests.PerfCompare

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def envText (name : String) : IO (Option String) := do
  match (← IO.getEnv name).map String.trim with
  | some v => return if v.isEmpty then none else some v
  | none => return none

private def envNum (name : String) (dflt : Nat) : IO Nat :=
  return ((← envText name).bind String.toNat?).getD dflt

/-- The image sets this run measures, in order (`none` = the suite is off). -/
def selectedSets : IO (List String) := do
  match ← envText "FLARE_E2E_PERF_SET" with
  | some "previous" => return ["previous"]
  | some "candidate" => return ["candidate"]
  | some "both" => return ["previous", "candidate"]
  -- the same two sets in the other order: an order effect (data left by the first set, a warmer runner) shows as a
  -- difference that changes side when the order does
  | some "both-reversed" => return ["candidate", "previous"]
  | _ => return []

/-- The extra.conf both image sets boot with (see the header): production's hybrid replication and one
    connection limit / listen backlog for both releases. -/
private def perfConf : String :=
  "\n".intercalate [
    "repl-identity-forward = true", "repl-follow-enabled = true", "repl-follow-poll-interval-usec = 200000",
    "max-connection = 8192", "back-log = 8192"]

/-- Whether the load generation runs on its own node (FLARE_E2E_PERF_ISOLATE=nodes). -/
def isolateNodes : IO Bool := return (← envText "FLARE_E2E_PERF_ISOLATE") == some "nodes"

/-- The cluster of one image set: the same for both but the images. -/
def perfCfg (set : String) : IO ClusterConfig := do
  let base : ClusterConfig := {
    name := "perf-compare"
    «namespace» := "flare-perf-compare"
    partitions := 2
    replicas := 3
    operatorName := "flare-operator"
    debugPod := "debug-perf-compare"
    storageBackend := "rocksdb"
    usePvc := true
    -- a planned delete drains (the preStop of the chart), as in production
    drainSeconds := 30
    -- room for the 5x phase and the data of the long phase; the same for both image sets
    flaredCpuLimit := "1"
    flaredMemoryLimit := "1Gi"
    flaredMemoryRequest := "512Mi"
    extraFlaredConf := perfConf }
  let base := if (← isolateNodes) then { base with multiNode := true, podsPerWorker := 2 } else base
  if set == "previous" then
    let some tag ← envText "FLARE_E2E_PERF_PREV_TAG"
      | throw (IO.userError "FLARE_E2E_PERF_PREV_TAG (the previous release's image tag) is not set")
    let reg := (← envText "FLARE_E2E_PERF_PREV_REGISTRY").getD "ghcr.io/gree"
    return { base with flaredImageOverride := some s!"{reg}/flare-node-rocksdb:{tag}",
                       operatorImageOverride := some s!"{reg}/flare-operator:{tag}" }
  return base

private def jsonStr (s : String) : String := (Lean.Json.str s).compress

private def ceilDiv (a b : Nat) : Nat := (a + b - 1) / (max b 1)

/-- Writers per load, the rate of each and the writers per pod for `factor` x the per-pod rate. Half of the
    writers per partition Service; a writer pod hosts `perPod` writers of each load (at most 24 pods). -/
private structure Shape where
  workersPerLoad : Nat
  rate : Nat
  perPod : Nat
  pods : Nat

private def shapeFor (flaredPods ratePerPod factor workerRate perPodWanted : Nat) : Shape :=
  let total := ratePerPod * flaredPods * factor
  let workers := max 2 (ceilDiv total (max workerRate 1))
  let perLoad := max 1 (ceilDiv workers 2)
  let perPod := max (max perPodWanted 1) (ceilDiv perLoad 24)
  { workersPerLoad := perLoad, rate := max 1 (ceilDiv total (2 * perLoad)), perPod := perPod, pods := ceilDiv perLoad perPod }

private structure Params where
  ratePerPod : Nat
  peak : Nat
  phaseSecs : Nat
  longSecs : Nat
  opsSecs : Nat
  sampleSecs : Nat
  workerRate : Nat
  perPodWanted : Nat
  keys : Nat
  hostSecs : Nat
  fastSecs : Nat

private def params : IO Params := do
  return { ratePerPod := ← envNum "FLARE_E2E_PERF_RATE" 300
           peak := ← envNum "FLARE_E2E_PERF_PEAK" 5
           phaseSecs := (← envNum "FLARE_E2E_PERF_PHASE_MIN" 10) * 60
           longSecs := (← envNum "FLARE_E2E_PERF_LONG_MIN" 10) * 60
           opsSecs := ← envNum "FLARE_E2E_PERF_OPS_SECS" 300
           sampleSecs := ← envNum "FLARE_E2E_PERF_SAMPLE_SECS" 30
           workerRate := ← envNum "FLARE_E2E_PERF_WORKER_RATE" 100
           perPodWanted := ← envNum "FLARE_E2E_PERF_WORKERS_PER_POD" 2
           keys := ← envNum "FLARE_E2E_PERF_KEYS" 5000
           hostSecs := max 1 (← envNum "FLARE_E2E_PERF_HOST_SECS" 5)
           fastSecs := max 1 (← envNum "FLARE_E2E_PERF_FAST_SECS" 5) }

private def outDir : IO String := return (← envText "FLARE_E2E_PERF_DIR").getD "../ci-results/perf-compare"

private def hostOf (c : Ctx) (p : Nat) : String := s!"{c.cfg.name}-{p}.{c.cfg.«namespace»}.svc.cluster.local"
private def loadPod (c : Ctx) (i : Nat) : String := loadWriterPodN c i

private def flaredPods (c : Ctx) : IO (List String) :=
  getPodNames s!"app=flare,cluster={c.cfg.name}" c.cfg.«namespace»

/-- The helper programs run in the pods are the repository's files (scripts/), read from the checkout the
    E2E binary runs in (cwd flare_operator/). -/
private def readScript (name : String) : IO String := IO.FS.readFile s!"../scripts/{name}"

/-- Put scripts/perf_summarize.py into writer pod `pod`. -/
private def installSummarizer (c : Ctx) (pod src : String) : IO (Except String Unit) := do
  match ← kubectl ["exec", pod, "-n", c.cfg.«namespace», "--", "sh", "-c",
      s!"cat > /tmp/perf_summarize.py <<'PERF_EOF'\n{src}\nPERF_EOF\npython3 -c 'import ast; ast.parse(open(\"/tmp/perf_summarize.py\").read())' && echo PERF_OK"] with
  | .ok o => return if containsSubstr o "PERF_OK" then .ok () else .error s!"the summarizer did not install in {pod}: {o.take 200}"
  | .error e => return .error s!"the summarizer did not install in {pod}: {e.take 200}"

/-- One resource sample of every flared pod: the sample objects and the round's record (expected / sampled /
    failed). A pod that cannot be read is tried up to `maxAttempts` times and then recorded as a failed sample;
    it is never silently left out. -/
private def sampleRound (c : Ctx) (script : String) (pods : List String) (round : Nat) : IO (List String × String) := do
  let mut out : List String := []
  let mut sampled : List String := []
  let mut failed : List PerfRound.SampleFailure := []
  for p in pods do
    let mut got := false
    let mut why := "no attempt"
    for _ in [0:PerfRound.maxAttempts] do
      if !got then
        match ← kubectlLong 25 ["exec", p, "-n", c.cfg.«namespace», "-c", "flared", "--", "sh", "-c", script, "sh",
            toString c.cfg.flarePort, "/data/flare"] with
        | .ok o =>
          match PerfRound.sampleJson p round o with
          | some j => out := out ++ [j]; sampled := sampled ++ [p]; got := true
          | none => why := s!"not a JSON sample: {o.trim.take 100}"
        | .error e => why := e
    if !got then
      c.event s!"resource sample of {p} in round {round} failed after {PerfRound.maxAttempts} attempts: {why.take 100}"
      failed := failed ++ [{ pod := p, round := round, metric := "sample", error := why }]
  return (out, PerfRound.roundJson round pods sampled failed)

/-- The runner sampler of one phase (scripts/perf_host_sample.py, started on this machine): files of the sampler. -/
private structure HostSampler where
  out : String
  stop : String

private def startHostSampler (p : Params) (dir tag : String) (maxSecs : Nat) : IO HostSampler := do
  let out := s!"{dir}/host-{tag}.jsonl"
  let stop := s!"{dir}/host-{tag}.stop"
  discard <| IO.Process.output { cmd := "sh", args := #["-c",
    s!"mkdir -p {dir}; rm -f {out} {stop}; nohup python3 -I ../scripts/perf_host_sample.py {p.hostSecs} {out} {stop} {maxSecs} >/dev/null 2>&1 </dev/null &"] }
  return { out, stop }

/-- Stop the sampler and return its samples (JSON object lines). -/
private def stopHostSampler (p : Params) (h : HostSampler) : IO (List String) := do
  IO.FS.writeFile h.stop "stop"
  IO.sleep (UInt32.ofNat (p.hostSecs * 1000 + 1000))
  try
    let text ← IO.FS.readFile h.out
    return (text.splitOn "\n").filter (·.startsWith "{")
  catch _ => return []

private def fastOut (tag : String) : String := s!"/tmp/perf-fast-{tag}.jsonl"
private def fastStop (tag : String) : String := s!"/tmp/perf-fast-{tag}.stop"

/-- Start the short-interval sampler (scripts/perf_pod_fast.sh) in `pod` unless this phase's one runs there
    (a pod restarted by the phase's operation has a new /tmp and gets a new sampler). -/
private def ensureFast (c : Ctx) (p : Params) (script tag pod : String) (maxSecs : Nat) : IO Unit := do
  let r ← kubectlLong 25 ["exec", pod, "-n", c.cfg.«namespace», "-c", "flared", "--", "sh", "-c",
    s!"[ -f {fastOut tag} ] && exit 0; cat > /tmp/perf_pod_fast.sh <<'PERF_EOF'\n{script}\nPERF_EOF\nnohup bash /tmp/perf_pod_fast.sh {c.cfg.flarePort} {fastOut tag} {fastStop tag} {p.fastSecs} {maxSecs} >/dev/null 2>&1 </dev/null &"]
  if let .error e := r then c.event s!"short-interval sampler of {pod} did not start: {e.take 100}"

/-- Stop the pod's sampler and read its samples: the pod's JSON object (`error` when it cannot be read). -/
private def collectFast (c : Ctx) (tag pod : String) : IO String := do
  match ← kubectlLong 60 ["exec", pod, "-n", c.cfg.«namespace», "-c", "flared", "--", "sh", "-c",
      s!"touch {fastStop tag}; cat {fastOut tag} 2>/dev/null; rm -f {fastOut tag}"] with
  | .ok o =>
    let ls := (o.splitOn "\n").filter (·.startsWith "{")
    return s!"\{\"pod\":{jsonStr pod},\"samples\":[{String.intercalate "," ls}]}"
  | .error e => return s!"\{\"pod\":{jsonStr pod},\"error\":{jsonStr (e.take 200)},\"samples\":[]}"

/-- Stop the loads `names` in writer pods 0..`pods`-1, wait for every worker's END marker and return the
    summary of each pod (a pod whose log is rejected yields a `rejected` object). -/
private def stopAndSummarize (c : Ctx) (names : List String) (pods : Nat) : IO (List String) := do
  let ns := c.cfg.«namespace»
  let all := String.intercalate "," names
  for i in [0:pods] do
    for n in names do
      discard <| kubectl ["exec", loadPod c i, "-n", ns, "--", "sh", "-c", s!"touch /tmp/lw-stop-{n}"]
  let mut out : List String := []
  for i in [0:pods] do
    let pod := loadPod c i
    let mut ended := false
    for _ in [0:60] do
      if !ended then
        match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c",
            "f=0; e=0; for l in " ++ String.intercalate " " (names.map fun n => s!"/tmp/lw-{n}-[0-9]*.log") ++
            "; do [ -f $l ] || continue; f=$((f+1)); [ \"$(tail -n 1 $l | cut -c1-4)\" = \"END \" ] && e=$((e+1)); done; echo $f $e"] with
        | .ok o =>
          match (o.trim.splitOn " ").map String.toNat? with
          | [some f, some e] => if f > 0 && f == e then ended := true else IO.sleep 1000
          | _ => IO.sleep 1000
        | .error _ => IO.sleep 1000
    if !ended then c.event s!"load {all}: not every worker of {pod} wrote its END marker within 60 s"
    match ← kubectlLong 600 ["exec", pod, "-n", ns, "--", "python3", "/tmp/perf_summarize.py", all, "/tmp"] with
    | .ok o => out := out ++ [o.trim]
    | .error e =>
      -- a rejection exits 2 with its reason on stdout; kubectl reports it as an error, so keep what it says
      let reason := (e.take 300)
      out := out ++ [s!"\{\"load\":{jsonStr all},\"rejected\":{jsonStr s!"summarizer in {pod} failed: {reason}"}}"]
    discard <| kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", String.intercalate "; " (names.map fun n => s!"rm -f /tmp/lw-{n}-*.log /tmp/lw-stop-{n}")]
  return out

/-- A planned operation under the load: returns what it did, or why it failed. -/
private abbrev Act := IO (Except String String)

private structure PhaseSpec where
  name : String
  kind : String
  factor : Nat
  secs : Nat
  /-- the operation, started `delay` seconds into the phase; the phase then runs on for `tail` seconds -/
  act : Option (Nat × Act) := none
  tail : Nat := 60

private def restartAct (c : Ctx) (ev : String → IO Unit) : Act := do
  match ← c.roles with
  | some (some master, _) =>
    ev s!"graceful delete of the master of partition 0, {master}"
    match ← kubectlLong 600 ["delete", "pod", master, "-n", c.cfg.«namespace»] with
    | .error e => return .error s!"the delete of {master} failed: {e.take 200}"
    | .ok _ =>
      ev s!"{master} deleted; waiting for the cluster to settle"
      let settled ← waitClusterSettled c.cfg 600 5
      ev s!"cluster settled again: {settled}"
      return if settled then .ok s!"deleted {master}; settled" else .error s!"the cluster did not settle after the delete of {master}"
  | _ => return .error "the master of partition 0 is not known (node sync unreadable)"

private def reloadAct (c : Ctx) (ev : String → IO Unit) : Act := do
  ev "SIGHUP to every flared (config reload)"
  let mut failed : List String := []
  for p in (← flaredPods c) do
    match ← kubectl ["exec", p, "-n", c.cfg.«namespace», "-c", "flared", "--", "kill", "-HUP", "1"] with
    | .ok _ => pure ()
    | .error e => failed := failed ++ [s!"{p}: {e.take 100}"]
  ev s!"reload signalled, {failed.length} failure(s)"
  return if failed.isEmpty then .ok "SIGHUP sent to every flared" else .error s!"SIGHUP failed: {failed}"

/-- One phase: start the loads, sample until the phase is over (and its operation done), stop, summarize.
    Returns the phase's JSON object. -/
private def runPhase (c : Ctx) (p : Params) (sampleScript fastScript set : String) (spec : PhaseSpec) : IO (Except String String) := do
  let shape := shapeFor (c.cfg.partitions * c.cfg.replicas) p.ratePerPod spec.factor p.workerRate p.perPodWanted
  let names := (List.range c.cfg.partitions).map fun i => s!"{spec.name}-p{i}"
  let evs ← IO.mkRef (#[] : Array String)
  let ev := fun (what : String) => do
    c.event what
    evs.modify (·.push s!"\{\"t\":{← epochNow},\"what\":{jsonStr what}}")
  ev s!"phase {spec.name} ({spec.kind}): {spec.factor}x, {c.cfg.partitions} loads x {shape.workersPerLoad} writer(s) x {shape.rate}/s, {shape.perPod} per pod in {shape.pods} writer pod(s), {spec.secs} s"
  -- the diagnosis samplers run for the whole phase: before the loads start, until after they stopped
  let tag := s!"{set}-{spec.name}"
  let maxSecs := spec.secs + 1800 + 600
  let host ← startHostSampler p (← outDir) tag maxSecs
  let pods0 ← flaredPods c
  for pod in pods0 do ensureFast c p fastScript tag pod maxSecs
  for (name, i) in names.zip (List.range names.length) do
    if !(← c.startLoad name (hostOf c i) shape.workersPerLoad shape.rate (spread := true) (mix := true) (perPod := shape.perPod) (keys := p.keys)) then
      discard <| stopAndSummarize c (names.take i) shape.pods
      discard <| stopHostSampler p host
      for pod in pods0 do discard <| collectFast c tag pod
      return .error s!"the load {name} did not start"
  let startEpoch ← epochNow
  let t0 ← IO.monoMsNow
  let pods ← flaredPods c
  let mut samples : List String := []
  let mut rounds : List String := []
  let mut round := 0
  let mut actTask : Option (Task (Except IO.Error (Except String String))) := none
  let mut actStarted := false
  let mut actEnd : Option Nat := none
  let mut actResult : Option (Except String String) := none
  repeat
    let r0 ← IO.monoMsNow
    let el := (r0 - t0) / 1000
    -- start the operation `delay` seconds in
    if let some (delay, act) := spec.act then
      if !actStarted && el ≥ delay then
        actStarted := true
        actTask := some (← IO.asTask act)
      if actStarted && actEnd.isNone then
        if let some t := actTask then
          if ← IO.hasFinished t then
            actEnd := some el
            actResult := some (match ← IO.wait t with | .ok r => r | .error e => .error s!"the operation raised: {e}")
            ev s!"operation finished: {match actResult with | some (.ok d) => d | some (.error d) => s!"FAILED {d}" | none => ""}"
    let opDone := spec.act.isNone || actEnd.isSome
    let end_ := match actEnd with
      | some e => max spec.secs (e + spec.tail)
      | none => spec.secs
    if el ≥ end_ && opDone then break
    -- an operation that never ends does not hold the phase forever
    if el ≥ spec.secs + 1800 then
      ev "the operation did not finish within 30 min after the phase's planned end; the phase is cut"
      break
    for pod in pods do ensureFast c p fastScript tag pod maxSecs
    let (got, rec) ← sampleRound c sampleScript pods round
    samples := samples ++ got
    rounds := rounds ++ [rec]
    round := round + 1
    let spent := (← IO.monoMsNow) - r0
    if spent < p.sampleSecs * 1000 then IO.sleep (p.sampleSecs * 1000 - spent).toUInt32
  let endEpoch ← epochNow
  let actual := ((← IO.monoMsNow) - t0) / 1000
  ev s!"phase {spec.name}: stopping the loads after {actual} s"
  -- the diagnosis records end with the load window (read before the writers' summaries are made)
  let runner ← stopHostSampler p host
  let mut podsFast : List String := []
  for pod in (← flaredPods c) do podsFast := podsFast ++ [← collectFast c tag pod]
  let loads ← stopAndSummarize c names shape.pods
  let opFailed := match actResult with | some (.error d) => some d | _ => none
  let json := s!"\{\"name\":{jsonStr spec.name},\"kind\":{jsonStr spec.kind},\"factor\":{spec.factor},\"secs\":{actual},\"start_epoch\":{startEpoch},\"end_epoch\":{endEpoch},\"writers_per_load\":{shape.workersPerLoad},\"rate_per_writer\":{shape.rate},\"events\":[{String.intercalate "," (← evs.get).toList}],\"runner_secs\":{p.hostSecs},\"runner\":[{String.intercalate "," runner}],\"pods_fast_secs\":{p.fastSecs},\"pods_fast\":[{String.intercalate "," podsFast}],\"loads\":[{String.intercalate "," loads}],\"rounds\":[{String.intercalate "," rounds}],\"samples\":[{String.intercalate "," samples}]}"
  if loads.any (containsSubstr · "\"rejected\"") then
    return .error s!"phase {spec.name}: a load log was rejected (unobserved)\n{json}"
  match opFailed with
  | some d => return .error s!"phase {spec.name}: the planned operation failed: {d}\n{json}"
  | none => return .ok json

/-- Deploy, measure every phase, write the result, clean up. -/
private def runSet (set : String) : IO TestResult := do
  let cfg ← perfCfg set
  let p ← params
  let c : Ctx := { cfg, suite := "perf-compare", test := set }
  cleanupCluster cfg
  deployCluster cfg
  if !(← waitClusterSettled cfg 600 10) then return .fail s!"{set}: the cluster did not settle"
  let sampleScript ← readScript "perf_sample.sh"
  let summarizer ← readScript "perf_summarize.py"
  let fastScript ← readScript "perf_pod_fast.sh"
  let writerCpu ← envText "FLARE_E2E_PERF_WRITER_CPU"
  let peakShape := shapeFor (cfg.partitions * cfg.replicas) p.ratePerPod p.peak p.workerRate p.perPodWanted
  match ← c.ensureLoadWriter peakShape.pods writerCpu with
  | .error e => return .fail s!"{set}: {e}"
  | .ok () => pure ()
  for i in [0:peakShape.pods] do
    match ← installSummarizer c (loadPod c i) summarizer with
    | .error e => return .fail s!"{set}: {e}"
    | .ok () => pure ()
  c.conditions [s!"image set {set}: flared {cfg.flaredImage}, operator {cfg.operatorImageOverride.getD "flare-operator:test"}",
                s!"rate {p.ratePerPod}/s per flared pod, peak {p.peak}x, phase {p.phaseSecs} s, long {p.longSecs} s, mix set:get 1:3, ~10 % 6 KB values, {p.keys} keys per writer, a new connection per request"]
  let specs : List PhaseSpec := [
    { name := "steady", kind := "load", factor := 1, secs := p.phaseSecs },
    { name := "peak", kind := "load", factor := p.peak, secs := p.phaseSecs },
    { name := "ops-restart", kind := "ops", factor := 1, secs := p.opsSecs, act := some (60, restartAct c (fun w => c.event w)), tail := 120 },
    { name := "ops-reload", kind := "ops", factor := 1, secs := 150, act := some (30, reloadAct c (fun w => c.event w)), tail := 60 },
    { name := "long", kind := "long", factor := 1, secs := p.longSecs } ]
  let mut phases : List String := []
  let mut problems : List String := []
  for spec in specs do
    match ← runPhase c p sampleScript fastScript set spec with
    | .ok j => phases := phases ++ [j]
    | .error e =>
      -- keep the phase's data (after the first line) in the result, and carry on with the next phase
      let ls := e.splitOn "\n"
      problems := problems ++ [ls.headD e]
      if let some j := ls[1]? then phases := phases ++ [j]
  let sha := (← IO.getEnv "GITHUB_SHA").getD "local"
  let nproc := (← IO.Process.output { cmd := "nproc" }).stdout.trim
  let isoJson := s!"\{\"mode\":{jsonStr ((← envText "FLARE_E2E_PERF_ISOLATE").getD "none")},\"writer_cpu_limit\":{jsonStr (writerCpu.getD "")},\"cpusets\":{jsonStr ((← envText "FLARE_E2E_PERF_CPUSETS").getD "")},\"runner_nproc\":{jsonStr nproc},\"writer_pods\":{peakShape.pods}}"
  let cfgJson := s!"\{\"partitions\":{cfg.partitions},\"replicas\":{cfg.replicas},\"rate_per_pod\":{p.ratePerPod},\"peak\":{p.peak},\"phase_secs\":{p.phaseSecs},\"long_secs\":{p.longSecs},\"keys_per_writer\":{p.keys},\"flared_cpu_limit\":{jsonStr cfg.flaredCpuLimit},\"flared_memory_limit\":{jsonStr cfg.flaredMemoryLimit},\"isolation\":{isoJson}}"
  let json := s!"\{\"schema\":1,\"image_set\":{jsonStr set},\"flared_image\":{jsonStr cfg.flaredImage},\"operator_image\":{jsonStr (cfg.operatorImageOverride.getD "flare-operator:test")},\"sha\":{jsonStr sha},\"config\":{cfgJson},\"problems\":{(Lean.Json.arr (problems.map Lean.Json.str).toArray).compress},\"phases\":[{String.intercalate "," phases}]}"
  let dir ← outDir
  discard <| IO.Process.output { cmd := "mkdir", args := #["-p", dir] }
  IO.FS.writeFile s!"{dir}/perf-{set}.json" json
  -- the Markdown table of this result (one source of truth: the comparison script)
  let tbl ← IO.Process.output { cmd := "python3", args := #["-I", "../scripts/perf_compare.py", "--table", s!"{dir}/perf-{set}.json"] }
  if tbl.exitCode == 0 then IO.FS.writeFile s!"{dir}/perf-{set}.md" tbl.stdout
  else IO.eprintln s!"# the result table could not be made: {tbl.stderr.take 300}"
  -- the diagnosis report (runner CPU / PSI, writers, pods, rates per 30 s)
  let diag ← IO.Process.output { cmd := "python3", args := #["-I", "../scripts/perf_diag.py", s!"{dir}/perf-{set}.json"] }
  if diag.exitCode == 0 then IO.FS.writeFile s!"{dir}/perf-{set}.diag.md" diag.stdout
  else IO.eprintln s!"# the diagnosis report could not be made: {diag.stderr.take 300}"
  IO.eprintln s!"# perf-compare {set}: result in {dir}/perf-{set}.json"
  c.event s!"result written: {dir}/perf-{set}.json"
  cleanupCluster cfg
  if phases.length < specs.length then return .fail s!"{set}: only {phases.length}/{specs.length} phases produced a result: {problems}"
  if !problems.isEmpty then return .fail s!"{set}: {problems}"
  return .pass

/-- The `i`-th image set of `selectedSets`, so the run order is the order FLARE_E2E_PERF_SET names
    (`both-reversed` measures the candidate first). -/
private def testAt (i : Nat) : TestCase :=
  { name := s!"perf-compare, image set {i + 1} in the order FLARE_E2E_PERF_SET selects (both: previous then candidate; both-reversed: candidate then previous): 2 partitions x 3 copies, a web-shaped load (set:get 1:3, ~10 % 6 KB values, a connection per request) in steady, peak, planned-operation (master delete, config reload) and long phases; per-request latency and per-pod resources recorded to perf-<set>.json"
    run := do
      let some set := (← selectedSets)[i]?
        | return .skip "FLARE_E2E_PERF_SET selects no image set at this position (evaluation only)"
      IO.eprintln s!"# perf-compare: image set {i + 1} is {set}"
      runSet set }

def suite : TestSuite := {
  name := "perf-compare"
  setup := pure ()
  teardown := do
    if !(← selectedSets).isEmpty then
      cleanupCluster (← perfCfg "candidate")
  onFailure := dumpClusterDiagnostics "flare-perf-compare" "app=flare-operator"
  tests := [testAt 0, testAt 1]
}

end FlareOperator.E2E.Tests.PerfCompare

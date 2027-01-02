/-
  seed-load: what a running seed costs the clients and the master (issue flare-rc83-seed-load). A MEASUREMENT for
  manual runs, not a PR check: no pass/fail threshold on any number. A test fails only when the measurement did not
  happen (a serial fallback in an `auto` leg, a seed too short to measure, a missing event, a rejected load log).

  Cluster: the pair of wal-standby-dial (2 partitions x 3 copies on PVCs, one external standby in reverse dial),
  without that suite's test seams, deployed once per method:
    auto  the concurrent seed (the default of flared and of the standby)
    off   the serial seed, the baseline: `--seed-concurrent-wal=off` for flared, `seed_concurrent_wal = off` for the
          standby
  Each partition holds FLARE_E2E_SEEDLOAD_MB (2560) of incompressible 64 KB values. The snapshot bandwidth is the
  default (32 MB/s, charged for the CRC pass and the send), so a transfer lasts about 2 x data / 32 MB/s = 160 s:
  long enough to sample, and far above the 60 s below which a leg is not counted.

  Legs (partition 0, one seed each, under the load of perf-compare's steady 1x: `mix`, a connection per request,
  FLARE_E2E_SEEDLOAD_RATE (300) commands/s per flared pod):
    in-cluster  a replica loses its volume and is rebuilt from the master
    external    the user's reset of the standby's partition: a new seed
    c3          both at once (auto only)

  Every leg: 30 s of warm-up, 300 s before, the seed, 300 s after. The sections are cut by the receivers' log lines
  (`kubectl logs --timestamps`); scripts/seed_load_report.py has the rules. The load writers, the samples and the
  logs use one clock (the kind nodes are containers of the runner). Two kinds of samples:
    gauges    scripts/seed_load_sample.sh, every ~10 s by `kubectl exec`: every flared pod, the standby, the writer
              pods, the runner
    counters  scripts/seed_load_counters.sh, ~2/s by a loop that stays in the target: the master, the writer pods,
              the runner. A catch-up of ~10 s needs them; a leg whose counters do not cover a section fails.

  Result: $FLARE_E2E_SEEDLOAD_DIR (default ../ci-results/seed-load)/seed-load.{md,json} and one <leg>.leg.json per
  leg (the raw events, samples, counters and load partials), rewritten after every leg.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl
import Lean.Data.Json

namespace FlareOperator.E2E.Tests.SeedLoad

open Lean (Json)
open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

private def envNum (name : String) (dflt : Nat) : IO Nat :=
  return (((← IO.getEnv name).map String.trim).bind String.toNat?).getD dflt

private def outDir : IO String := do
  match (← IO.getEnv "FLARE_E2E_SEEDLOAD_DIR").map String.trim with
  | some d => return if d.isEmpty then "../ci-results/seed-load" else d
  | none => return "../ci-results/seed-load"

/-- The dial suite's cluster without its seams (FLARE_TEST_DIAL_SNAPSHOT_DUP opens every snapshot twice) and with the
    resources of a measurement. The CR owns extra.conf (externalFollower), so flared's `off` goes on the command line,
    which the file does not override. -/
private def loadCfg (method : String) : ClusterConfig :=
  { WalStandbyDial.cfg with
    flaredEnv := [],
    flaredArgs := if method == "off" then "--seed-concurrent-wal=off" else "",
    flaredCpuLimit := "1", flaredMemoryLimit := "2Gi", flaredMemoryRequest := "512Mi",
    drainSeconds := 30,
    pvcSize := "10Gi",
    -- the serial seed needs the master's WAL for the whole transfer
    extraFlaredConf := "rocksdb-wal-ttl-seconds = 600\nrocksdb-wal-size-limit-mb = 1024",
    crRocksdbExtra := "    walTtlSeconds: 600\n    walSizeLimitMb: 1024" }

private def ctx (test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := "seed-load", test := test }

private def writerPods : Nat := 5
private def writersPerLoad : Nat := 9
private def writersPerPod : Nat := 2

private def readScript (name : String) : IO String := IO.FS.readFile s!"../scripts/{name}"

private def installScript (c : Ctx) (pod name src : String) : IO (Except String Unit) := do
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c",
      s!"cat > /tmp/{name} <<'SL_EOF'\n{src}\nSL_EOF\npython3 -c 'import ast; ast.parse(open(\"/tmp/{name}\").read())' && echo SL_OK"] with
  | .ok o => return if containsSubstr o "SL_OK" then .ok () else .error s!"{name} did not install in {pod}: {o.take 200}"
  | .error e => return .error s!"{name} did not install in {pod} ({c.test}): {e.take 200}"

/-! ## Data -/

/-- argv: host port keys threads. 64 KB of random bytes per key (RocksDB cannot compress them), every reply read. -/
private def preloadScript : String := "import os, random, socket, sys, threading
host, port, keys, threads = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
pool = os.urandom(1 << 22)
size = 65536
stored = [0] * threads
def run(t):
    s = None
    for i in range(t, keys, threads):
        for attempt in range(5):
            try:
                if s is None:
                    s = socket.create_connection((host, port), timeout=60)
                o = random.randrange(len(pool) - size)
                s.sendall(b'set seedfill_%d 0 0 %d\\r\\n' % (i, size) + pool[o:o + size] + b'\\r\\n')
                r = b''
                while not r.endswith(b'\\r\\n'):
                    d = s.recv(256)
                    if not d:
                        raise OSError('closed')
                    r += d
                if r == b'STORED\\r\\n':
                    stored[t] += 1
                    break
            except OSError:
                s = None
ts = [threading.Thread(target=run, args=(t,)) for t in range(threads)]
for t in ts: t.start()
for t in ts: t.join()
print('DONE %d' % sum(stored))
"

private def duKb (pod : String) : IO Nat := do
  match ← kubectl ["exec", pod, "-n", ns, "-c", "flared", "--", "sh", "-c", "du -sk /data/flare | cut -f1"] with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

private def preload (c : Ctx) (perPartitionMb : Nat) : IO Unit := do
  match ← c.ensureLoadWriter writerPods with
  | .error e => throw (IO.userError e)
  | .ok () => pure ()
  let pod := loadWriterPodN c 0
  match ← installScript c pod "seed_preload.py" preloadScript with
  | .error e => throw (IO.userError e)
  | .ok () => pure ()
  let keys := partitions.length * perPartitionMb * 16
  c.event s!"preload: {keys} keys of 64 KB ({perPartitionMb} MB per partition)"
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c",
      s!"nohup python3 /tmp/seed_preload.py {extHost} {port} {keys} 8 >/tmp/preload.out 2>&1 &"] with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"the preload did not start: {e.take 200}")
  let out ← IO.mkRef ""
  if !(← waitForCondition "the preload finished" 2400 (pollMs := 10000) do
      match ← kubectl ["exec", pod, "-n", ns, "--", "cat", "/tmp/preload.out"] with
      | .ok o => out.set o.trim; return containsSubstr o "DONE" || containsSubstr o "Traceback"
      | .error _ => return false) then
    throw (IO.userError s!"the preload did not finish within 2400 s: {(← out.get).take 300}")
  let stored := (((← out.get).splitOn "DONE ").getLast?.bind (·.trim.toNat?)).getD 0
  if stored * 100 < keys * 99 then throw (IO.userError s!"the preload stored {stored} of {keys} keys: {(← out.get).take 300}")
  if !(← waitForCondition "every flared pod holds its partition" 900 (pollMs := 10000) do
      let mut ok := true
      for p in ← flaredPods do
        ok := ok && (← duKb p) ≥ perPartitionMb * 1024 * 9 / 10
      return ok) then
    throw (IO.userError "a flared pod does not hold 90 % of its partition's data: the replicas did not follow the preload")

/-! ## Samples and log lines -/

private structure Target where
  pod : String
  role : String
  /-- "" = the runner itself -/
  container : String := ""
  port : String := ""
  dataDir : String := ""

/-- `sh args…` in the target (the runner: here). -/
private def shIn (t : Target) (args : List String) (secs : Nat := 25) : IO (Except String String) :=
  if t.role == "runner" then hostCmd "timeout" (["-k", "5", toString secs, "sh"] ++ args)
  else
    let cont := if t.container.isEmpty then [] else ["-c", t.container]
    kubectlLong secs (["exec", t.pod, "-n", ns] ++ cont ++ ["--", "sh"] ++ args)

private def parseSample (t : Target) (line : String) : Option Json :=
  match Json.parse line.trim with
  | .ok j => some ((j.setObjVal! "pod" (Json.str t.pod)).setObjVal! "role" (Json.str t.role))
  | .error _ => none

private def sampleOne (script : String) (t : Target) : IO (Option Json) := do
  match ← shIn t ["-c", script, "sh", t.port, t.dataDir] with
  | .error _ => return none
  | .ok o => return parseSample t o

/-- One sample of every target, taken side by side. -/
private def sampleAll (script : String) (targets : List Target) : IO (List Json) := do
  let tasks ← targets.mapM fun t => IO.asTask (sampleOne script t)
  let mut out : List Json := []
  for t in tasks do
    if let .ok (some j) ← IO.wait t then out := out ++ [j]
  return out

/-! The counter loops (scripts/seed_load_counters.sh), one per leg in the master, the writer pods and the runner. -/

private def counted (targets : List Target) : List Target :=
  targets.filter fun t => t.role == "master" || t.role == "writer" || t.role == "runner"

private def counterOut (leg : String) : String := s!"/tmp/sl-{leg}.jsonl"
private def counterStop (leg : String) : String := s!"/tmp/sl-{leg}.stop"

/-- Start the loops and see each of them print (a loop that prints nothing would leave the whole leg unmeasured). -/
private def startCounters (script leg : String) (targets : List Target) : IO (Except String Unit) := do
  let run := s!"rm -f {counterStop leg}; nohup sh -c \"$1\" sh \"$2\" \"$3\" {counterStop leg} >{counterOut leg} 2>/tmp/sl-{leg}.err </dev/null &"
  for t in counted targets do
    match ← shIn t ["-c", run, "sh", script, t.port, t.dataDir] with
    | .ok _ => pure ()
    | .error e => return .error s!"the counter loop did not start in {t.pod}: {e.take 200}"
  IO.sleep 5000
  for t in counted targets do
    match ← shIn t ["-c", s!"cat {counterOut leg}"] with
    | .error e => return .error s!"the counters of {t.pod} could not be read: {e.take 200}"
    | .ok o =>
      if ((o.splitOn "\n").filterMap (parseSample t)).length < 2 then
        let why := match ← shIn t ["-c", s!"head -c 300 /tmp/sl-{leg}.err"] with | .ok x => x | .error x => x
        return .error s!"the counter loop of {t.pod} printed no samples: {o.take 200} {why.take 300}"
  return .ok ()

private def stopCounters (leg : String) (targets : List Target) : IO Unit := do
  for t in counted targets do
    discard <| shIn t ["-c", s!"touch {counterStop leg}"]

/-- Stop the loops and read what they printed. -/
private def readCounters (leg : String) (targets : List Target) : IO (List Json) := do
  stopCounters leg targets
  IO.sleep 2000
  let mut out : Array Json := #[]
  for t in counted targets do
    match ← shIn t ["-c", s!"cat {counterOut leg}"] 120 with
    | .ok o => out := out ++ ((o.splitOn "\n").filterMap (parseSample t)).toArray
    | .error e => IO.eprintln s!"# the counters of {t.pod} were not read: {e.take 200}"
  return out.toList

private def needles : List String :=
  ["snapshot bootstrap: receiving", "snapshot received into", "staged rebuild DONE", "serves the concurrent WAL",
   "staging copy replayed from the spool", "the spool is replayed", "concurrent-wal = off", "concurrent_wal = off",
   "serial seed", "serial rebuild", "the concurrent seed", "SEEDED from", "seed_aborted"]

/-- The receiver's seed lines of the last 120 s, with their timestamps. -/
private def seedLines (pod : String) : IO (List String) := do
  match ← kubectlLong 60 ["logs", pod, "-n", ns, "--timestamps", "--since=120s"] with
  | .error _ => return []
  | .ok o => return (o.splitOn "\n").filter fun l => needles.any (containsSubstr l ·)

/-! ## One leg -/

private structure LegSpec where
  id : String
  path : String
  method : String
  inCluster : Bool
  external : Bool

private def replicaOfP0 (master_ : String) : IO (Option String) := do
  let sync ← operatorTcpCmd debugPod ns WalStandbyDial.cfg.operatorName WalStandbyDial.cfg.operatorPort "node sync"
  let slaves := (parseNodeSync sync).filter fun e => e.role == 1 && e.partition == 0
  return (slaves.map fun e => podOfFqdn e.fqdn).find? (· != master_)

private def pvcUid (name : String) : IO String := do
  match ← kubectlGetJsonpath "pvc" name ns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

/-- The replica loses its volume and its pod (graceful deletes: the node guard refuses a force delete). Returns the
    check "a new pod on a new claim". -/
private def dropReplica (replica : String) : IO (Except String (IO Bool)) := do
  let claim ← match ← kubectlGetJsonpath "pod" replica ns "{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}" with
    | .ok o => pure o.trim
    | .error _ => pure ""
  if claim == "" then return .error s!"the volume claim of {replica} is unknown"
  let uid0 ← podUid replica
  let pvc0 ← pvcUid claim
  for args in [["delete", "pvc", claim, "-n", ns, "--wait=false"], ["delete", "pod", replica, "-n", ns, "--wait=false"]] do
    match ← kubectl args with
    | .ok _ => pure ()
    | .error e => return .error s!"kubectl {" ".intercalate args} failed: {e.take 200}"
  return .ok do
    let u ← podUid replica
    let pu ← pvcUid claim
    return u != "" && u != uid0 && pu != "" && pu != pvc0 && (← podReady replica)

private def stopLoads (c : Ctx) (names : List String) : IO Unit := do
  for i in [0:writerPods] do
    for n in names do
      discard <| kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c", s!"touch /tmp/lw-stop-{n}"]
  for i in [0:writerPods] do
    discard <| waitForCondition s!"every worker of writer pod {i} wrote its END marker" 60 (pollMs := 1000) do
      match ← kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c",
          "f=0; e=0; for l in " ++ " ".intercalate (names.map fun n => s!"/tmp/lw-{n}-[0-9]*.log") ++
          "; do [ -f $l ] || continue; f=$((f+1)); [ \"$(tail -n 1 $l | cut -c1-4)\" = \"END \" ] && e=$((e+1)); done; echo $f $e"] with
      | .ok o =>
        match (o.trim.splitOn " ").map String.toNat? with
        | [some f, some e] => return f > 0 && f == e
        | _ => return false
      | .error _ => return false

private def removeLoads (c : Ctx) (names : List String) : IO Unit := do
  for i in [0:writerPods] do
    discard <| kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c",
      "; ".intercalate (names.map fun n => s!"rm -f /tmp/lw-{n}-*.log /tmp/lw-stop-{n}")]

/-- The per-section partials of each writer pod. -/
private def summarizeLoads (c : Ctx) (names : List String) (bounds : String) : IO (List Json) := do
  let mut out : List Json := []
  for i in [0:writerPods] do
    let res ← kubectlLong 900 ["exec", loadWriterPodN c i, "-n", ns, "--", "python3", "/tmp/seed_load_summarize.py",
      ",".intercalate names, "/tmp", bounds]
    let j := match res with
      | .ok o => match Json.parse o.trim with
        | .ok (.arr a) => Json.arr a
        | _ => Json.arr (Array.replicate 5 (Json.mkObj [("load", Json.str s!"pod {i}"), ("rejected", Json.str s!"not a summary: {o.take 200}")]))
      | .error e => Json.arr (Array.replicate 5 (Json.mkObj [("load", Json.str s!"pod {i}"), ("rejected", Json.str (e.take 300))]))
    out := out ++ [j]
  return out

private def reportPy (args : List String) : IO IO.Process.Output :=
  IO.Process.output { cmd := "python3", args := (["-I", "../scripts/seed_load_report.py"] ++ args).toArray }

/-- Run one leg and write `<id>.leg.json`. `some why` = the measurement did not happen. -/
private def runLeg (spec : LegSpec) : IO (Option String) := do
  let c := ctx spec.id
  let sampleScript ← readScript "seed_load_sample.sh"
  let dir ← outDir
  discard <| IO.Process.output { cmd := "mkdir", args := #["-p", dir] }
  if !(← waitFollowing "the standby following" 900) then return some (notSetUp "the standby is not following")
  discard <| waitClusterSettled WalStandbyDial.cfg 600 10
  let some (mPod, mIp) ← master 0 | return some (notSetUp "the master of partition 0 is not known")
  let some replica ← replicaOfP0 mPod | return some (notSetUp "partition 0 has no replica in the operator's map")
  let targets : List Target :=
    ((← flaredPods).map fun p =>
      { pod := p, role := if p == mPod then "master" else if p == replica then "replica" else "flared",
        container := "flared", port := toString port, dataDir := "/data/flare" })
    ++ [{ pod := standbyPod, role := "standby", dataDir := "/data" }]
    ++ (List.range writerPods).map (fun i => { pod := loadWriterPodN c i, role := "writer" })
    ++ [{ pod := "runner", role := "runner" }]
  let ratePerPod ← envNum "FLARE_E2E_SEEDLOAD_RATE" 300
  let rate := ratePerPod * (partitions.length * WalStandbyDial.cfg.replicas) / (partitions.length * writersPerLoad)
  let names := partitions.map fun i => s!"{spec.id}-p{i}"
  for (name, i) in names.zip partitions do
    let host := s!"{WalStandbyDial.cfg.name}-{i}.{ns}.svc.cluster.local"
    if !(← c.startLoad name host writersPerLoad rate (spread := true) (mix := true) (perPod := writersPerPod) (keys := 5000)) then
      stopLoads c names
      removeLoads c names
      return some (notSetUp s!"the load {name} did not start")
  match ← startCounters (← readScript "seed_load_counters.sh") spec.id targets with
  | .ok () => pure ()
  | .error e =>
    stopCounters spec.id targets
    stopLoads c names
    removeLoads c names
    return some (notSetUp e)
  let loadStart ← epochNow
  c.event s!"leg {spec.id}: {spec.path}, {spec.method}; master {mPod}, replica {replica}; load {rate}/s x {writersPerLoad} writer(s) x {partitions.length}"
  let samples ← IO.mkRef (#[] : Array Json)
  let lines ← IO.mkRef (#[] : Array (String × String))
  let collect (src pod : String) : IO Unit := do
    for l in ← seedLines pod do
      if !(← lines.get).contains (src, l) then lines.modify (·.push (src, l))
  let seen (src needle : String) : IO Bool :=
    return (← lines.get).any fun (s, l) => s == src && containsSubstr l needle
  let round : IO Unit := do
    let r0 ← IO.monoMsNow
    let got ← sampleAll sampleScript targets
    samples.modify (· ++ got.toArray)
    let spent := (← IO.monoMsNow) - r0
    if spent < 10000 then IO.sleep (10000 - spent).toUInt32
  while (← epochNow) < loadStart + 330 do round
  let attached0 ← statNat mIp "seed_reader_attached_total"
  let seed0 ← seedCount 0
  let trigger ← epochNow
  let mut problem : Option String := none
  let replaced ← IO.mkRef (none : Option (IO Bool))
  let drop : IO (Option String) := do
    match ← dropReplica replica with
    | .ok check => replaced.set (some check); return none
    | .error e => return some e
  if spec.external then
    if !(← resetCopy 0 "e2e-seed-load" (force := true)) then problem := some "the reset of the standby's partition 0 failed"
  if spec.inCluster && problem.isNone then
    if spec.external then
      -- c3: the second serve starts while the first transfers
      let receiving ← waitForCondition "the standby is receiving" 180 (pollMs := 1000) do
        collect "standby" standbyPod
        seen "standby" "snapshot bootstrap: receiving"
      if !receiving then problem := some "the standby never started to receive"
    if problem.isNone then problem ← drop
  c.event s!"leg {spec.id}: the seed is triggered"
  -- until every receiver is done
  let mut caughtUp : Option Nat := none
  let mut replicaDone := !spec.inCluster
  let mut standbyDone := !spec.external
  while problem.isNone && !(replicaDone && standbyDone) do
    if (← epochNow) > trigger + 1800 then
      problem := some s!"the seed was not done 1800 s after the trigger (replica done {replicaDone}, standby done {standbyDone}; standby status {(← status 0).getD "none"})"
    else
      round
      if spec.external then
        collect "standby" standbyPod
        if !standbyDone && (← seen "standby" "SEEDED from") && (← following 0) && (← statusField 0 "seed_stage") == some "none" && (← seedCount 0) > seed0 then
          let head := (← statNat mIp "rocksdb_latest_sequence_number").getD 0
          let cursor := (← statusNat 0 "cursor").getD 0
          -- under load the standby is never AT the head: within a few seconds of writes of it
          if head > 0 && cursor + 2000 ≥ head then
            standbyDone := true
            caughtUp := some (← epochNow)
      if spec.inCluster then
        collect "replica" replica
        if !replicaDone && (← seen "replica" "staged rebuild DONE") then
          if let some check ← replaced.get then
            if ← check then replicaDone := true
  if problem.isNone then
    c.event s!"leg {spec.id}: the seed is done; 300 s after it"
    let done ← epochNow
    while (← epochNow) < done + 305 do
      round
      if spec.external then collect "standby" standbyPod
      if spec.inCluster then collect "replica" replica
  let attached1 ← statNat mIp "seed_reader_attached_total"
  let masterAfter := ((← master 0).map (·.1)).getD ""
  let counters ← readCounters spec.id targets
  stopLoads c names
  let natJ (n : Option Nat) : Json := match n with | some v => Lean.toJson v | none => Json.null
  let legJson (loads : List Json) : Json := Json.mkObj [
    ("leg", Json.str spec.id), ("path", Json.str spec.path), ("method", Json.str spec.method),
    ("receivers", Json.arr (((if spec.inCluster then ["replica"] else []) ++ (if spec.external then ["standby"] else [])).map Json.str).toArray),
    ("load_start", Lean.toJson loadStart), ("trigger", Lean.toJson trigger), ("caught_up", natJ caughtUp),
    ("master_before", Json.str mPod), ("master_after", Json.str masterAfter),
    ("attached_before", natJ attached0), ("attached_after", natJ attached1),
    ("loads", Json.arr loads.toArray)]
  let evs := Json.arr ((← lines.get).map fun (s, l) => Json.mkObj [("src", Json.str s), ("line", Json.str l)])
  let smp := Json.arr (← samples.get)
  let ctr := Json.arr counters.toArray
  let file := s!"{dir}/{spec.id}.leg.json"
  let write (loads : List Json) : IO Unit :=
    IO.FS.writeFile file ((((legJson loads).setObjVal! "lines" evs).setObjVal! "samples" smp).setObjVal! "counters" ctr).compress
  write []
  match problem with
  | some why =>
    removeLoads c names
    return some why
  | none => pure ()
  let b ← reportPy ["bounds", file]
  if b.exitCode != 0 then
    removeLoads c names
    return some s!"the sections could not be cut: {b.stdout.trim.take 300} {b.stderr.trim.take 300}"
  write (← summarizeLoads c names b.stdout.trim)
  removeLoads c names
  let r ← reportPy ["report", dir]
  if r.exitCode != 0 then return some s!"the report failed: {r.stderr.trim.take 300}"
  IO.eprintln s!"# seed-load report:\n{r.stdout}"
  match (r.stdout.splitOn "\n").find? (·.startsWith s!"{spec.id}: ") with
  | some l => return if l == s!"{spec.id}: ok" then none else some s!"not a measurement: {l}"
  | none => return some "the report has no line for this leg"

/-- Deploy one method's cluster, run its legs, clean up. -/
private def runMethod (method : String) (legs : List LegSpec) : IO TestResult := do
  let c := ctx s!"setup-{method}"
  let mb ← envNum "FLARE_E2E_SEEDLOAD_MB" 2560
  let df ← IO.Process.output { cmd := "df", args := #["-h", "/"] }
  c.event s!"runner disk: {df.stdout.trim}"
  try
    setupDialWith (loadCfg method) (beforeRelease := do
      preload c mb
      discard <| sx (if method == "off" then "echo 'seed_concurrent_wal = off' > /data/conf.extra" else "rm -f /data/conf.extra"))
    let summarizer ← readScript "perf_summarize.py"
    let sectioner ← readScript "seed_load_summarize.py"
    for i in [0:writerPods] do
      for (name, src) in [("perf_summarize.py", summarizer), ("seed_load_summarize.py", sectioner)] do
        match ← installScript c (loadWriterPodN c i) name src with
        | .error e => return .fail e
        | .ok () => pure ()
    if !(← waitFollowing "the standby's first seed is done and it follows" 1800) then
      return .fail (notSetUp s!"the standby did not follow after its first seed (status {(← status 0).getD "none"})")
    let mut failed : List String := []
    for leg in legs do
      -- a leg that fails leaves the others to run: each is one measurement
      try
        if let some why ← runLeg leg then
          failed := failed ++ [s!"{leg.id}: {why}"]
          IO.eprintln s!"# leg {leg.id} is not measured: {why}"
          dumpDialState why
          discard <| restartStandby
      catch e =>
        failed := failed ++ [s!"{leg.id}: {e}"]
        IO.eprintln s!"# leg {leg.id} raised: {e}"
        -- its load must not run on into the next leg
        let names := partitions.map fun i => s!"{leg.id}-p{i}"
        stopLoads (ctx leg.id) names
        removeLoads (ctx leg.id) names
        -- and its counter loops on the runner and the pods (they also stop by themselves after an hour)
        let pods := (← flaredPods).map (fun p => ({ pod := p, role := "master", container := "flared" } : Target))
          ++ (List.range writerPods).map (fun i => { pod := loadWriterPodN (ctx leg.id) i, role := "writer" })
          ++ [{ pod := "runner", role := "runner" }]
        stopCounters leg.id pods
    if !failed.isEmpty then
      onFailureDial
      return .fail s!"{failed}"
    return .pass
  finally
    teardownDial

private def legsOf (method : String) : List LegSpec :=
  [{ id := s!"{method}-in-cluster", path := "in-cluster", method := method, inCluster := true, external := false },
   { id := s!"{method}-external", path := "external", method := method, inCluster := false, external := true }]
  ++ (if method == "auto" then [{ id := "auto-c3", path := "c3", method := method, inCluster := true, external := true }] else [])

def suite : TestSuite := {
  name := "seed-load"
  setup := pure ()
  teardown := pure ()
  tests := [
    { name := "seed-load, concurrent seed (auto): client latency and master resources around an in-cluster rebuild, an external seed and both at once; fails only when a leg is not a concurrent-seed measurement", run := runMethod "auto" (legsOf "auto") },
    { name := "seed-load, serial seed (off), the baseline: the same around an in-cluster rebuild and an external seed", run := runMethod "off" (legsOf "off") }
  ]
}

end FlareOperator.E2E.Tests.SeedLoad

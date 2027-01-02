/-
  Kubectl.lean - IO.Process kubectl bridge
  Following Gungnir/Main.lean subprocess pattern
-/

import FlareOperator.K8s.FlareCluster
import FlareOperator.K8s.WindowApiLog
import Lean.Data.Json

namespace FlareOperator.Kubectl

open FlareOperator.K8s

/-- The latest kubectl failure (sequence number, description), for waits
    that need to report why their checks could not observe anything. -/
initialize lastKubectlFailure : IO.Ref (Nat × String) ← IO.mkRef (0, "")

private def noteFailure (msg : String) : IO Unit :=
  lastKubectlFailure.modify fun (n, _) => (n + 1, msg)

/-- The name a recorded call goes by in the window's account: the verb and the
    resource (`get pods`, `patch configmap`, `exec`). -/
def callLabel (args : List String) : String :=
  String.intercalate " " ((args.filter fun a => !a.startsWith "-").take 2)

/-- Run kubectl with given arguments and return stdout or error. -/
def kubectl (args : List String) : IO (Except String String) := do
  try
    -- Hard wall-clock cap on every kubectl subprocess. Without one, a
    -- single hung API call blocked a reconcile iteration for 262 SECONDS
    -- in production — the lease silently expired mid-iteration, a second
    -- operator took over, and both served TCP for the whole hang (the
    -- lease fence only runs at the top of each iteration). Only an OUTER
    -- `timeout` wall (SIGTERM at 30s, SIGKILL at +5s): a per-request
    -- --request-timeout was tried and killed the slow API-group discovery
    -- during CRD cold-start, so every early call failed. The wall alone
    -- bounds true hangs without touching normal request behavior; 30s >
    -- the 15s lease, so a hung renewal costs one extra lease period at
    -- most, which the activation retry rides out.
    --
    -- EXEMPTION: `rollout status` / `wait` block intentionally for up to
    -- their own --timeout (300s in the e2e framework, which shares this
    -- wrapper). Wrapping THOSE in a 30s wall turns a slow-but-healthy
    -- rollout into a false failure. When the caller already bounds the
    -- call itself (rollout/wait, or an explicit --timeout=), skip the
    -- wall and let their timeout govern. The operator reconcile loop never
    -- issues these, so it keeps the 30s hang guard.
    let selfBounded := args.any (fun a =>
      a == "rollout" || a == "wait" || a.startsWith "--timeout")
    let proc := if selfBounded
      then { cmd := "kubectl", args := args.toArray : IO.Process.SpawnArgs }
      else { cmd := "timeout", args := #["-k", "5", "30", "kubectl"] ++ args.toArray }
    -- a call made while a master-absent window is open is recorded (WindowApiLog)
    let result ← FlareOperator.WindowApiLog.timedOutput (callLabel args) proc
    if result.exitCode == 0 then
      return .ok result.stdout
    else if result.exitCode == 124 && !selfBounded then
      let m := s!"kubectl timed out after 30s (args: {args.take 4})"
      noteFailure m
      return .error m
    else
      let m := s!"kubectl failed (exit {result.exitCode}): {result.stderr}"
      noteFailure s!"{m.take 300} (args: {args.take 4})"
      return .error m
  catch e =>
    noteFailure s!"kubectl error: {e} (args: {args.take 4})"
    return .error s!"kubectl error: {e}"

/-- Seconds argument of `timeout` for `ms` milliseconds (GNU timeout takes a fraction: `1.500`). -/
def timeoutSecs (ms : Nat) : String :=
  let r := ms % 1000
  s!"{ms / 1000}.{if r < 10 then "00" else if r < 100 then "0" else ""}{r}"

/-- What a hard-bounded child run came to. -/
structure BoundedRun where
  exitCode : UInt32
  stdout : String
  stderr : String
  /-- the child had to be stopped at the deadline (TERM, or KILL after the grace) -/
  timedOut : Bool
  /-- wall-clock ms from before the spawn to after the reap -/
  elapsedMs : Nat

/-- Time kept back from a budget for starting the `timeout` wrapper and reaping it, so the whole run (spawn and
    reap included) still ends within the budget. -/
def boundedReserveMs (budgetMs : Nat) : Nat := min 50 (budgetMs / 4)

/-- How long a child gets, after SIGTERM, to end by itself before SIGKILL: part of the budget, never added to it. -/
def boundedGraceMs : Nat := 300

/-- `(termAtMs, killAtMs)` of a run with `budgetMs`: TERM at max(budget − grace, budget/2) and KILL at the budget,
    both measured from the start of the child, after the reserve for spawn and reap is taken off. Both ≥ 1 (a
    zero timeout of GNU `timeout` means "no timeout"). -/
def boundedSchedule (budgetMs : Nat) : Nat × Nat :=
  let eff := max (budgetMs - boundedReserveMs budgetMs) 2
  let term := max (max (eff - boundedGraceMs) (eff / 2)) 1
  (term, eff)

/-- Send `sig` (`TERM`/`KILL`) to the process group `pgid` with the shell's built-in `kill` (no `kill` binary is
    needed). A group already gone is not an error. -/
private def signalGroup (sig : String) (pgid : UInt32) : IO Unit := do
  try
    discard <| IO.Process.output { cmd := "sh", args := #["-c", s!"kill -s {sig} -- -{pgid} 2>/dev/null"] }
  catch _ => pure ()

/-- Run `cmd args` and END IT, kill included, within `budgetMs`: the whole child (its own process group, so a
    shell's `sleep` too) gets SIGTERM at max(budget − grace, budget/2) and SIGKILL at the budget; a child that
    ignores TERM is therefore gone at the budget, not a kill grace later. The spawn and the reap are inside the
    budget (`boundedReserveMs`). Any command: kubectl in production, `sh -c …` in the tests.
    The group is signalled here, not by `timeout(1)`: GNU `timeout` signals its process group, but the uutils
    `timeout` (Ubuntu 26.04) signals the direct child only, so a grandchild that kept the output pipe open held
    the run to its own end (the real-process tests took 10 s for a 1 s budget). The run is over when the child
    is reaped AND both pipes are closed (no member of the group holds them). -/
def runBounded (budgetMs : Nat) (cmd : String) (args : List String) : IO BoundedRun := do
  let t0 ← IO.monoMsNow
  let (term, kill) := boundedSchedule budgetMs
  let child ← IO.Process.spawn
    { cmd := cmd, args := args.toArray, stdin := .null, stdout := .piped, stderr := .piped, setsid := true }
  let pgid := child.pid
  let outT ← IO.asTask child.stdout.readToEnd Task.Priority.dedicated
  let errT ← IO.asTask child.stderr.readToEnd Task.Priority.dedicated
  let mut code : Option UInt32 := none
  let mut termSent := false
  let mut killSent := false
  repeat
    if code.isNone then code ← child.tryWait
    if code.isSome && (← IO.hasFinished outT) && (← IO.hasFinished errT) then break
    let dt := (← IO.monoMsNow) - t0
    if !termSent && dt >= term then
      signalGroup "TERM" pgid
      termSent := true
    if !killSent && dt >= kill then
      signalGroup "KILL" pgid
      killSent := true
    IO.sleep 5
  let dt := (← IO.monoMsNow) - t0
  let exitCode := code.getD 137
  let stdout := match outT.get with | .ok s => s | .error _ => ""
  let stderr := match errT.get with | .ok s => s | .error _ => ""
  -- stopped at the deadline: TERM went out and the child did not end cleanly
  let timedOut := termSent && exitCode != 0
  return { exitCode := exitCode, stdout := stdout, stderr := stderr, timedOut := timedOut, elapsedMs := dt }

/-- `kubectl` with a hard wall-clock budget of `timeoutMs` of its own (`runBounded`: the child is gone, kill
    included, within it), instead of `kubectl`'s usual 30 s outer wall: for a call whose caller has a time budget
    smaller than that (the prewarm RPCs of a handover). No answer in time is an `.error`. -/
def kubectlBounded (timeoutMs : Nat) (args : List String) : IO (Except String String) := do
  try
    let result ← runBounded (max timeoutMs 1) "kubectl" args
    if result.exitCode == 0 then
      return .ok result.stdout
    else if result.timedOut then
      return .error s!"kubectl timed out after {timeoutMs} ms (args: {args.take 4})"
    else
      let m := s!"kubectl failed (exit {result.exitCode}): {result.stderr}"
      noteFailure s!"{m.take 300} (args: {args.take 4})"
      return .error m
  catch e =>
    noteFailure s!"kubectl error: {e} (args: {args.take 4})"
    return .error s!"kubectl error: {e}"

/-- Apply a manifest to the cluster by writing it to a temp file and running
    `kubectl apply -f <file>` (argv-direct, no shell).

    This exists so that untrusted data (node names, CRD-supplied config values)
    embedded in the manifest is never interpolated into a `sh -c` string. Building
    a shell command with such data (`kubectl create ... --from-literal=x='{data}'`)
    is a command-injection vector: a node registering as `x';kubectl delete ns …;'`
    would break out of the quoting and run arbitrary commands with the operator's
    ClusterRole.

    We route the manifest through a temp file rather than stdin: Lean's
    `IO.FS.Handle` has no explicit close and piping to `kubectl apply -f -` risks
    a deadlock (the child blocks on stdin EOF while we block on its stdout). A temp
    file sidesteps that entirely and is still shell-free. The file is unlinked in
    a `finally`-style cleanup regardless of the apply result. -/
def kubectlApplyManifest (manifest : String) (verb : String := "apply") : IO (Except String String) := do
  try
    -- Unique-per-call temp path (pid + monotonic clock) to avoid collisions
    -- between concurrent operator goroutines / reconcile ticks.
    let pid ← IO.Process.getPID
    let nowNs ← IO.monoNanosNow
    let tmpPath : System.FilePath := s!"/tmp/flare-operator-manifest-{pid}-{nowNs}.yaml"
    IO.FS.writeFile tmpPath manifest
    let result ← IO.Process.output {
      cmd := "kubectl"
      args := #[verb, "-f", tmpPath.toString]
    }
    -- Best-effort cleanup; ignore errors (e.g. already gone).
    try IO.FS.removeFile tmpPath catch _ => pure ()
    if result.exitCode == 0 then
      return .ok result.stdout
    else
      return .error s!"kubectl {verb} failed (exit {result.exitCode}): {result.stderr}"
  catch e =>
    return .error s!"kubectl {verb} error: {e}"

/-- `kubectlApplyManifest` with a hard wall-clock budget of `timeoutMs` (`runBounded`: the child is gone, kill
    included, within it); for a best-effort write whose caller must not wait on an API that stopped answering.
    The temp file is removed in every case. `cmd` is `kubectl`; a test passes a stand-in. -/
def kubectlApplyManifestBounded (timeoutMs : Nat) (manifest : String) (verb : String := "apply")
    (cmd : String := "kubectl") : IO (Except String String) := do
  let pid ← IO.Process.getPID
  let nowNs ← IO.monoNanosNow
  let tmpPath : System.FilePath := s!"/tmp/flare-operator-manifest-{pid}-{nowNs}.yaml"
  try
    IO.FS.writeFile tmpPath manifest
    let result ← runBounded (max timeoutMs 1) cmd #[verb, "-f", tmpPath.toString].toList
    if result.exitCode == 0 then
      return .ok result.stdout
    else if result.timedOut then
      return .error s!"kubectl {verb} timed out after {timeoutMs} ms"
    else
      return .error s!"kubectl {verb} failed (exit {result.exitCode}): {result.stderr}"
  catch e =>
    return .error s!"kubectl {verb} error: {e}"
  finally
    try IO.FS.removeFile tmpPath catch _ => pure ()

/-- An optional field of a JSON object (none when absent or of another
    type). `noinline`: inlined, every `Except.toOption` of the 26
    `spec.rocksdb` fields became a two-way match with the rest of the
    structure copied into both branches, so compiling the parse doubled with
    every field (16 fields 5 s, 26 more than 200 s). -/
@[noinline] private def optNat (o : Lean.Json) (k : String) : Option Nat :=
  (o.getObjValD k).getNat?.toOption

@[noinline] private def optBool (o : Lean.Json) (k : String) : Option Bool :=
  (o.getObjValD k).getBool?.toOption

/-- `spec.externalFollower` into the spec the extra.conf is rendered from.
    `peers` is an array of IPv4 strings (`[]` = serve none, rendered
    explicitly: a reload ignores an absent key). A block that fails the
    validation the CRD schema also does (not an IPv4 address, duplicate, a
    number beyond flared's int) is IGNORED whole, so a bad value never reaches
    flared's file; absent = nothing rendered. -/
@[noinline] private def withExternalFollower (r : RocksdbConfigSpec) (o : Lean.Json) (uid : String) : RocksdbConfigSpec :=
  let peers : Option (List String) :=
    match o.getObjValD "peers" with
    | .arr a => some (a.toList.map fun j => (j.getStr?.toOption.getD "?"))
    | _ => none
  -- REVERSE DIAL: `dial: [{host, port}]` (`[]` = dial none, rendered explicitly so a removal reaches
  -- flared). The cluster id the hello names is the FlareCluster's UID, written only while something is dialed.
  let dial : Option (List (String × Nat)) :=
    match o.getObjValD "dial" with
    | .arr a => some (a.toList.map fun j =>
        ((j.getObjValD "host").getStr?.toOption.getD "?", (j.getObjValD "port").getNat?.toOption.getD 0))
    | _ => none
  let r' : RocksdbConfigSpec := { r with
    externalFollowerPeers := peers
    externalFollowerMaxFollowers := optNat o "maxFollowers"
    externalFollowerSnapshotBwlimitKbps := optNat o "snapshotBwlimitKbps"
    externalFollowerWalMaxBatches := optNat o "walMaxBatches"
    externalFollowerWalMaxBytes := optNat o "walMaxBytes"
    externalFollowerSnapshotMaxConcurrent := optNat o "snapshotMaxConcurrent"
    externalFollowerDial := dial
    externalFollowerDialIntervalSeconds := optNat o "dialIntervalSeconds"
    externalFollowerClusterId :=
      (match dial with | some (_ :: _) => some uid | _ => none) }
  if r'.externalFollowerValid then r' else r

/-- Parse a FlareClusterView from a Lean.Json object. -/
private def getFlareClusterFromJson (json : Lean.Json) (name ns : String)
    : Except String FlareClusterView := do
  let spec ← json.getObjVal? "spec"
  let partitions := spec.getObjValD "partitions" |>.getNat?.toOption |>.getD 1
  let replicas := spec.getObjValD "replicas" |>.getNat?.toOption |>.getD 1
  let replObj := spec.getObjValD "clusterReplication"
  let repl : ClusterReplicationSpec := {
    enabled := replObj.getObjValD "enabled" |>.getBool?.toOption |>.getD false
    serverName := replObj.getObjValD "serverName" |>.getStr?.toOption |>.getD ""
    port := replObj.getObjValD "port" |>.getNat?.toOption |>.getD 12121
    mode := replObj.getObjValD "mode" |>.getStr?.toOption |>.getD "duplicate"
    concurrency := replObj.getObjValD "concurrency" |>.getNat?.toOption |>.getD 2
    snapshotPush := replObj.getObjValD "snapshotPush" |>.getBool?.toOption |>.getD true
  }
  let rocksdbObj := spec.getObjValD "rocksdb"
  let rocksdb : RocksdbConfigSpec := {
    blockCacheSizeMb := optNat rocksdbObj "blockCacheSizeMb"
    writeBufferSizeMb := optNat rocksdbObj "writeBufferSizeMb"
    maxWriteBufferNumber := optNat rocksdbObj "maxWriteBufferNumber"
    walTtlSeconds := optNat rocksdbObj "walTtlSeconds"
    walSizeLimitMb := optNat rocksdbObj "walSizeLimitMb"
    syncWrites := optBool rocksdbObj "syncWrites"
    blobGc := optBool rocksdbObj "blobGc"
    blobCompactIntervalSeconds := optNat rocksdbObj "blobCompactIntervalSeconds"
    blobCompactPercent := optNat rocksdbObj "blobCompactPercent"
    blobCompactMinMb := optNat rocksdbObj "blobCompactMinMb"
    blobCompactPauseMs := optNat rocksdbObj "blobCompactPauseMs"
    blobCompactMinFreePercent := optNat rocksdbObj "blobCompactMinFreePercent"
    resyncFailureThreshold := optNat rocksdbObj "resyncFailureThreshold"
    walMaxBatchBytes := optNat rocksdbObj "walMaxBatchBytes"
    walSyncBwlimit := optNat rocksdbObj "walSyncBwlimit"
    snapshotBwlimit := optNat rocksdbObj "snapshotBwlimit"
    flushAllEnabled := optBool rocksdbObj "flushAllEnabled"
    walSyncInterval := optNat rocksdbObj "walSyncInterval"
    backupKeep := optNat rocksdbObj "backupKeep"
    readUnavailableError := optBool rocksdbObj "readUnavailableError"
    replIdentityForward := optBool rocksdbObj "replIdentityForward"
    replFollowEnabled := optBool rocksdbObj "replFollowEnabled"
    replFollowPollIntervalUsec := optNat rocksdbObj "replFollowPollIntervalUsec"
    maxTotalThreadQueue := optNat rocksdbObj "maxTotalThreadQueue"
    noreplyWindowLimit := optNat rocksdbObj "noreplyWindowLimit"
    threadPoolSize := optNat rocksdbObj "threadPoolSize"
    proxyConcurrency := optNat rocksdbObj "proxyConcurrency"
    mutexSlot := optNat rocksdbObj "mutexSlot"
    rebuildReserveBytes := optNat rocksdbObj "rebuildReserveBytes"
    clientIdleTimeoutSeconds := optNat rocksdbObj "clientIdleTimeoutSeconds"
    maxConnection := optNat rocksdbObj "maxConnection"
    backLog := optNat rocksdbObj "backLog"
    snapshotAttachPin := optBool rocksdbObj "snapshotAttachPin"
    snapshotServeSlotsInCluster := optNat rocksdbObj "snapshotServeSlotsInCluster"
    snapshotServeSlotsExternal := optNat rocksdbObj "snapshotServeSlotsExternal"
    seedAttachTimeoutMs := optNat rocksdbObj "seedAttachTimeoutMs"
  }
  -- out of flared's bounds (a stale CRD): the four concurrent-seed options are ignored together
  let rocksdb : RocksdbConfigSpec :=
    if rocksdb.seedServeValid then rocksdb
    else { rocksdb with snapshotServeSlotsInCluster := none, snapshotServeSlotsExternal := none,
                        seedAttachTimeoutMs := none }
  let uid := ((json.getObjValD "metadata").getObjValD "uid").getStr?.toOption.getD ""
  let rocksdb := withExternalFollower rocksdb (spec.getObjValD "externalFollower") uid
  -- The circuit breaker knobs were published in the CRD examples and the
  -- Runbook but never parsed — the safety valve silently ran on defaults
  -- regardless of what the user set (external review P1-5).
  let cbObj := spec.getObjValD "circuitBreaker"
  let cbDefault : CircuitBreakerConfig := {}
  let trip := cbObj.getObjValD "tripThresholdPercent" |>.getNat?.toOption |>.getD cbDefault.tripThresholdPercent
  let reset := cbObj.getObjValD "resetThresholdPercent" |>.getNat?.toOption |>.getD cbDefault.resetThresholdPercent
  -- Validation: percentages capped at 100; anti-flap requires
  -- reset > 100 - trip (documented on the struct). Invalid combinations
  -- fall back to the safe defaults rather than a flappy configuration.
  let cb : CircuitBreakerConfig :=
    if trip ≤ 100 && reset ≤ 100 && reset > 100 - trip then
      { enabled := cbObj.getObjValD "enabled" |>.getBool?.toOption |>.getD cbDefault.enabled
        tripThresholdPercent := trip
        resetThresholdPercent := reset
        autoResetEnabled := cbObj.getObjValD "autoResetEnabled" |>.getBool?.toOption |>.getD cbDefault.autoResetEnabled
        minUnavailableToTrip := cbObj.getObjValD "minUnavailableToTrip" |>.getNat?.toOption |>.getD cbDefault.minUnavailableToTrip }
    else
      { cbDefault with
        enabled := cbObj.getObjValD "enabled" |>.getBool?.toOption |>.getD cbDefault.enabled
        autoResetEnabled := cbObj.getObjValD "autoResetEnabled" |>.getBool?.toOption |>.getD cbDefault.autoResetEnabled
        minUnavailableToTrip := cbObj.getObjValD "minUnavailableToTrip" |>.getNat?.toOption |>.getD cbDefault.minUnavailableToTrip }
  let rbObj := spec.getObjValD "readBalance"
  let standbySelectors : List StandbySelector :=
    match rbObj.getObjValD "standby" |>.getArr?.toOption with
    | some arr => arr.toList.map fun j =>
        { podName := j.getObjValD "podName" |>.getStr?.toOption
          zone := j.getObjValD "zone" |>.getStr?.toOption }
    | none => []
  let rb : ReadBalanceSpec := {
    master := rbObj.getObjValD "master" |>.getNat?.toOption |>.getD 100
    slave := rbObj.getObjValD "slave" |>.getNat?.toOption |>.getD 0
    standby := standbySelectors
  }
  .ok {
    metadata := { name := some name, «namespace» := some ns }
    spec := {
      partitions := partitions, replicas := replicas,
      clusterReplication := repl, rocksdb := rocksdb,
      circuitBreaker := cb, readBalance := rb
    }
  }

/-- Get a FlareCluster CR by name and namespace. Returns a minimal view. -/
def getFlareCluster (name ns : String) : IO (Except String FlareClusterView) := do
  let result ← kubectl ["get", "flarecluster", name, "-n", ns, "-o", "json"]
  match result with
  | .error e => return .error e
  | .ok output =>
    match Lean.Json.parse output with
    | .error e => return .error s!"JSON parse error: {e}"
    | .ok json => return getFlareClusterFromJson json name ns

/-- List flared pods matching a label selector. Returns (podName, podIP, port). -/
def listFlaredPods (crName ns : String) : IO (List (String × String × Nat)) := do
  let result ← kubectl ["get", "pods", "-n", ns, "-l", s!"app=flare,cluster={crName}",
                         "-o", "jsonpath={range .items[*]}{.metadata.name} {.status.podIP} 12121{\"\\n\"}{end}"]
  match result with
  | .error _ => return []
  | .ok output =>
    let lines := output.splitOn "\n" |>.filter (· != "")
    return lines.filterMap fun line =>
      let parts := line.splitOn " "
      match parts with
      | [podName, ip, portStr] =>
        match portStr.trim.toNat? with
        | some port => some (podName, ip, port)
        | none => none
      | _ => none

/-- Patch a Service selector to point to a specific pod. -/
def patchServiceSelector (svcName ns podName : String) : IO (Except String Unit) := do
  let patch := s!"\{\"spec\":\{\"selector\":\{\"statefulset.kubernetes.io/pod-name\":\"{podName}\"}}}"
  let result ← kubectl ["patch", "svc", svcName, "-n", ns, "-p", patch]
  match result with
  | .error e => return .error e
  | .ok _ => return .ok ()

/-- List all FlareCluster CRs in a namespace. Returns (name, namespace). -/
def listFlareClusters (ns : String) : IO (Except String (List (String × String))) := do
  let result ← kubectl ["get", "flarecluster", "-n", ns,
                         "-o", "jsonpath={range .items[*]}{.metadata.name} {.metadata.namespace}{\"\\n\"}{end}"]
  match result with
  | .error e => return .error e
  | .ok output =>
    let lines := output.splitOn "\n" |>.filter (· != "")
    let pairs := lines.filterMap fun line =>
      let parts := line.splitOn " "
      match parts with
      | [crName, crNs] => some (crName.trim, crNs.trim)
      | _ => none
    return .ok pairs

end FlareOperator.Kubectl

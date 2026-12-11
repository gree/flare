/-
  E2E/Tests/ClientServingGate.lean — no client request waits on a flared that
  cannot answer (issue flare-client-serving-gate; decision 2026-12-11 S1/S2).

  The production incident: a restarted flared accepted TCP while it opened its
  storage (minutes) and answered nothing, and clients behind the client
  LoadBalancer (pod IPs, selector incl. the serving label) waited ~82 s.

  The client path measured here is `<cluster>-clients-lb`: a Service that
  selects the serving label like the chart's `<cluster>-nodes-external` AND
  publishes not-ready addresses. It stands for a load balancer that health-
  checks by TCP only: a kernel answers the SYN of a flared that does not
  answer requests yet, so such a balancer sends to every pod the selector
  names, Ready or not. Only the serving label keeps a client off a pod; the
  k8s readiness the ordinary ClusterIP Service honours does not.

  Load: 4 writers x 200/s, a new connection per request (the clients' model),
  each request's start and end recorded (E2E/LoadWriter). Per test:
  - 0 errors, 0 acknowledged writes missing on the master and the replica;
  - per-request wait: count over 100 ms, p95, p99, max reported; any request
    over 2 s FAILS (a planned master switch adds its master-absent window to
    the allowance, reported apart: that window is the handover-window
    issue's, not this one's);
  - the idle baseline (same load, no operation) is the reference.

  Scenarios (PVC and tmpfs): idle baseline; delete of the replica; delete of
  the master by the supported path (the node guard refuses the first delete
  as a handover request; the operator hands the partition over; the retried
  delete passes); rolling restart of the StatefulSet (the operator's rolling,
  slaves first, the master after its handover); a flared stopped by the
  kubelet inside its pod (a liveness failure: preStop first, then SIGTERM, the
  pod stays; the storage open of the new flared is delayed 45 s by the test
  seam FLARE_TEST_STORAGE_OPEN_DELAY_FILE) — a PLANNED stop: 0 errors; and a
  hard crash of a flared (SIGABRT by the seam FLARE_TEST_CRASH_FILE, no
  preStop, same slow open) — it cannot be announced: connections must fail
  fast, never hang; errors are allowed and reported, no request may wait
  over 2 s.

  The master-absent window of a handover (the handover-window issue's) is read
  from the operator's log with its wall-clock span. A request that was in
  flight during a window is judged apart (it may wait the window plus 2 s) and
  reported apart; every other request must stay within 2 s, so the window can
  not mask a wait that is this issue's. The total p95/p99/max stays reported.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.AbsentWindow
import FlareOperator.E2E.Tests.NodeOpsSwitch
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.ClientServingGate

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Tests.NodeOpsSwitch
open FlareOperator.Kubectl

/-- the delay file of the flared test seam, on the data volume (it survives a
    container restart; the container's own file system does not) -/
def openDelayFile : String := "/data/open-delay-ms"

def openDelayMs : Nat := 45000

/-- the crash seam's file (the container's own file system: the restarted
    flared must not find it) -/
def crashFile : String := "/tmp/flare-test-crash"

def gateCfg (name : String) (tmpfs : Bool) : ClusterConfig :=
  { NodeOpsSwitch.cfgOf name tmpfs (!tmpfs) with
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    servingOffWaitSeconds := 10,
    flaredEnv := [("FLARE_TEST_STORAGE_OPEN_DELAY_FILE", openDelayFile),
                  ("FLARE_TEST_CRASH_FILE", crashFile)] }

def lbName (c : Ctx) : String := s!"{c.cfg.name}-clients-lb"
def lbHost (c : Ctx) : String := s!"{lbName c}.{c.cfg.«namespace»}.svc.cluster.local"

/-- the client LoadBalancer stand-in: selects the serving label, publishes
    not-ready addresses (a TCP-only health check passes for a starting flared) -/
def lbYaml (c : Ctx) : String :=
  s!"apiVersion: v1
kind: Service
metadata:
  name: {lbName c}
  namespace: {c.cfg.«namespace»}
spec:
  publishNotReadyAddresses: true
  selector:
    app: flare
    cluster: {c.cfg.name}
    flare.gree.net/serving: \"true\"
  ports:
    - port: {c.cfg.flarePort}
      targetPort: flare
      name: flare
"

def servingPods (c : Ctx) : IO (List String) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"app=flare,cluster={c.cfg.name},flare.gree.net/serving=true", "-o", "jsonpath={.items[*].metadata.name}"] with
  | .ok o => return (o.trim.splitOn " ").filter (!·.isEmpty)
  | .error _ => return []

/-- every flared pod Ready, not deleting, and carrying the serving label -/
def allServing (c : Ctx) : IO Bool := do
  let ps := (← c.pods).getD []
  let sv ← servingPods c
  return ps.length == c.cfg.replicas * c.cfg.partitions && ps.all (fun p => p.ready && !p.deleting && sv.contains p.name)

def baselineAct (c : Ctx) (_ : Placement) : IO (Except String String) := do
  discard <| observe c 40 (pure false)
  return .ok "no operation: 40 s of the same load"

/-- `kubectl delete pod` as the operator's node guard supports it: a master's
    first delete is refused as a handover request (`handing the partition
    over`), the operator hands the partition over, and the retried delete is
    allowed once the pod is no longer the master. Anything else refused is an
    error of the test. -/
def deleteAct (target : Placement → PodRow) (c : Ctx) (p : Placement) : IO (Except String String) := do
  let t := target p
  let ns := c.cfg.«namespace»
  match ← kubectlLong 180 ["delete", "pod", t.name, "-n", ns, "--wait=false"] with
  | .ok _ => return .ok s!"delete of {t.name} accepted"
  | .error e =>
    if !containsSubstr e "handing the partition over" then
      return .error s!"delete failed: {e.take 200}"
    for i in [0:60] do
      IO.sleep 3000
      match ← kubectlLong 180 ["delete", "pod", t.name, "-n", ns, "--wait=false"] with
      | .ok _ => return .ok s!"delete of {t.name} accepted after the handover request ({i + 1} retries)"
      | .error _ => pure ()
    return .error s!"the delete of {t.name} was refused as a handover request for 180 s"

def rollingAct (c : Ctx) (_ : Placement) : IO (Except String String) := do
  match ← kubectl ["rollout", "restart", s!"statefulset/{c.cfg.name}-nodes", "-n", c.cfg.«namespace»] with
  | .error e => return .error s!"rollout restart failed: {e.take 200}"
  | .ok _ =>
    if !(← kubectlRolloutStatus s!"statefulset/{c.cfg.name}-nodes" c.cfg.«namespace» 900) then
      return .error "the StatefulSet rollout did not complete within 900 s"
    return .ok "rollout restart complete"

/-- every second for the slow open of a restarted flared: the pod's label and
    readiness (the load runs on). Returns (labelled while not Ready, samples). -/
def watchSlowOpen (c : Ctx) (pod : String) : IO (Nat × Nat) := do
  let mut labelledNotReady := 0
  let mut samples := 0
  for _ in [0:(openDelayMs / 1000 - 5)] do
    let sv ← servingPods c
    let ready ← podContainerReady c pod
    samples := samples + 1
    if sv.contains pod && !ready then labelledNotReady := labelledNotReady + 1
    c.art "window.txt" s!"{← epochNow} {pod} serving={sv.contains pod} containerReady={ready}"
    IO.sleep 1000
  return (labelledNotReady, samples)

/-- a flared stopped by the KUBELET inside its pod (planned: a liveness
    failure — the probe fails while /tmp/flare-test-liveness-fail exists, as
    for a hung flared): preStop runs first (it tells the operator, which takes
    the serving label off, and waits for the client LoadBalancer), then SIGTERM,
    and the container restarts in the SAME pod, which is not Terminating. The
    new flared opens its storage slowly (45 s) and listens only after it. The
    pod must be out of client traffic before the old flared stops and for all
    of the slow open: 0 errors. -/
def plannedRestartAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"echo {openDelayMs} > {openDelayFile}"] with
  | .error e => return .error (notSetUp s!"the delay file could not be written: {e.take 200}")
  | .ok _ => pure ()
  let restarts0 := (← podRestartCount c pod).getD 0
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "touch /tmp/flare-test-liveness-fail"] with
  | .error e => return .error (notSetUp s!"the liveness failure could not be set up in {pod}: {e.take 200}")
  | .ok _ => pure ()
  let restarted ← waitForCondition s!"the container of {pod} stopped by the kubelet and restarted" 300 do
    return (← podRestartCount c pod).getD 0 > restarts0
  if !restarted then return .error (notSetUp "the kubelet did not restart the container")
  let (labelledNotReady, samples) ← watchSlowOpen c pod
  let log ← kubectlLogsLabel s!"statefulset.kubernetes.io/pod-name={pod}" ns 2000
  if !(containsSubstr log "TEST SEAM: opening the storage is delayed") then
    return .error (notSetUp "the restarted flared did not report the open delay (the seam is not in this image?)")
  -- the stop was announced: the operator took the label off at the preStop's
  -- call, not only at a later pass
  let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  if !(containsSubstr opLog s!"serving label cleared on {pod} (its flared announced it is stopping)") then
    return .error s!"the operator never received the stop announcement of {pod}'s preStop"
  if labelledNotReady > 3 then
    return .error s!"the pod {pod} kept the serving label while not Ready in {labelledNotReady} of {samples} samples of its slow open"
  return .ok s!"flared stopped by the kubelet in {pod} (preStop announced); slow open {openDelayMs} ms; {labelledNotReady} of {samples} samples labelled while not Ready"

/-- a HARD CRASH of the replica's flared (SIGABRT at its next connection: no
    preStop, nothing announced) with the same slow open of the new one. The
    old flared's connections end at once and the new one listens only after
    its storage is open, so a client is refused fast and never left waiting;
    until the operator takes the label off (registration of the new flared)
    clients are sent to it and fail — allowed here, bounded: no request over
    2 s (the test's verdict). -/
def crashAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"echo {openDelayMs} > {openDelayFile}"] with
  | .error e => return .error (notSetUp s!"the delay file could not be written: {e.take 200}")
  | .ok _ => pure ()
  let restarts0 := (← podRestartCount c pod).getD 0
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"touch {crashFile}"] with
  | .error e => return .error (notSetUp s!"the crash could not be set up in {pod}: {e.take 200}")
  | .ok _ => pure ()
  let restarted ← waitForCondition s!"the container of {pod} crashed and restarted" 120 do
    return (← podRestartCount c pod).getD 0 > restarts0
  if !restarted then return .error (notSetUp "the container did not crash/restart")
  let (labelledNotReady, samples) ← watchSlowOpen c pod
  return .ok s!"flared crashed in {pod} (SIGABRT); slow open {openDelayMs} ms; {labelledNotReady} of {samples} samples labelled while not Ready"

/-- The wall-clock spans (µs since the epoch) of the master-absent windows in
    the operator's log (read with timestamps); a window that never closed
    lasts to the end of time. -/
def windowSpansUs (c : Ctx) : IO (List (Nat × Nat)) := do
  let log ← match ← kubectl ["logs", "-l", s!"app={c.cfg.operatorName}", "-n", c.cfg.«namespace», "--timestamps", "--tail=60000"] with
    | .ok o => pure o
    | .error _ => pure ""
  let toUs := fun (stamp : String) => do
    match ← hostCmd "date" ["-u", "-d", stamp, "+%s%6N"] with
    | .ok o => pure (o.trim.toNat?)
    | .error _ => pure none
  let mut out := []
  for (o, cl) in AbsentWindow.stampSpans log do
    let some a ← toUs o | continue
    let b ← match cl with
      | some t => pure ((← toUs t).getD 0)
      | none => pure 99999999999999999
    out := out ++ [(a, b)]
  return out

/-- One scenario under the load; `handover`: a master switch is part of it
    (its window is allowed on top of 2 s and reported apart). -/
def gateTest (c : Ctx) (title : String) (handover : Bool)
    (act : Ctx → Placement → IO (Except String String)) (errorsAllowed : Bool := false) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    if !(← waitForCondition "every flared pod is Ready and serving" 300 (allServing c)) then
      return .fail (notSetUp "the operator did not label every pod serving")
    c.conditions [s!"scenario: {title}; 4 x 200/s through {lbName c} (selects the serving label, publishes not-ready addresses: a TCP-only LoadBalancer), a new connection per request"]
    match ← c.ensureLoadWriter with
    | .error e => return .fail (notSetUp e)
    | .ok () => pure ()
    match ← kubectlApplyStdin (lbYaml c) with
    | .error e => return .fail (notSetUp s!"the client LoadBalancer stand-in could not be created: {e.take 200}")
    | .ok _ => pure ()
    if !(← c.startLoad "lb" (lbHost c) 4 200) then return .fail (notSetUp "the load did not start")
    let (ips0, _) ← observe c 10 (pure false)
    c.event s!"{title} starts (master {p.master.name}, replica {p.replica.name})"
    let act ← act c p
    let (opOk, opDetail) := match act with | .ok d => (true, d) | .error d => (false, d)
    c.event s!"operation: ok={opOk} {opDetail}"
    -- everything back: a healthy pair, every pod Ready and serving again
    let (ips1, red) ← observe c 600 (do return (← redundant c none) && (← allServing c))
    c.event s!"redundant and every pod serving again={red}"
    let (ips2, _) ← observe c 10 (pure false)
    let some res ← c.stopLoad "lb" 4
      | return .fail (unobservable "the load log could not be read or failed its integrity check")
    let st := loadStats res
    c.art "report.txt" (st.summary "lb")
    c.event (st.summary "lb")
    -- the master-absent windows of this test's handovers (operator log): the
    -- requests in flight during one are judged and reported apart
    let absent := AbsentWindow.scan (← kubectlLogsLabel s!"app={c.cfg.operatorName}" c.cfg.«namespace» 60000)
    let windowMs := absent.ms.foldl max 0
    let spans ← windowSpansUs c
    let (outside, inWin) := splitByWindows res spans
    let stOut := loadStats outside
    let stIn := loadStats inWin
    c.art "report.txt" s!"handover contribution (apart): master-absent windows {absent.describe}; {inWin.recs.length} request(s) in flight during a window: max {stIn.maxUs / 1000} ms, over 2 s {stIn.over2s}, errors {stIn.errors}; allowance for them {windowMs} ms on top of 2 s"
    c.art "report.txt" (stOut.summary "lb outside the windows")
    c.event s!"requests outside the handover windows: over 100 ms {stOut.over100Ms}, p95 {stOut.p95Us / 1000} ms, p99 {stOut.p99Us / 1000} ms, max {stOut.maxUs / 1000} ms; in a window: {inWin.recs.length}, max {stIn.maxUs / 1000} ms"
    -- acknowledged writes missing on the final master and replica
    let acks : List WriteRec := (res.recs.filter (·.ack)).map (·.toWrite)
    let ps := (← c.pods).getD []
    let roles ← c.roles
    let master := roles.bind (·.1)
    let slaves := ((roles.map (·.2)).getD []).filter fun n => ps.any (·.name == n)
    let copies ← finalCopies c "settled"
    let copyOf := fun (n : String) => (copies.lookup n).join
    let mut missing := 0
    let mut unreadable : List String := []
    for n in (master.toList ++ slaves) do
      match copyOf n with
      | some d => missing := missing + (← recordMissing c n acks d)
      | none => unreadable := unreadable ++ [n]
    let _ := ips0 ++ ips1 ++ ips2
    let mut fails : List String := []
    if !opOk then fails := fails ++ [notSetUp s!"the operation did not complete: {opDetail}"]
    if !red then fails := fails ++ [notSetUp "the cluster did not return to a healthy, fully serving pair"]
    if st.total == 0 then fails := fails ++ [unobservable "the load recorded no request"]
    if st.errors != 0 && !errorsAllowed then fails := fails ++ [s!"{st.errors} request error(s) {st.errorKinds}"]
    if missing != 0 then fails := fails ++ [s!"{missing} acknowledged write(s) missing on the master/replica copies"]
    if !unreadable.isEmpty then fails := fails ++ [unobservable s!"copies not readable: {unreadable}"]
    -- outside the windows: 2 s, whatever the scenario. In a window: the
    -- window plus 2 s (a window the log did not measure counts as unmeasured).
    if let some v := stOut.latencyViolation "lb outside the handover windows" 2000000 then fails := fails ++ [v]
    if let some v := stIn.latencyViolation "lb in a handover window" (2000000 + (if handover then windowMs * 1000 else 0)) then fails := fails ++ [v]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

def suiteFor (tmpfs : Bool) : TestSuite :=
  let short := if tmpfs then "csg-tmpfs" else "csg-pvc"
  let cfg := gateCfg s!"node-{short}" tmpfs
  let suite := s!"client-serving-gate-{if tmpfs then "tmpfs" else "pvc"}"
  let t := fun (n : String) => ({ cfg, suite, test := n } : Ctx)
  { name := suite
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests :=
      [{ name := "G0: idle baseline — the same load, no operation",
         run := gateTest (t "g0-baseline") "idle baseline" false baselineAct },
       { name := "G1: delete of the replica under the client load: no request waits on the replaced pod",
         run := gateTest (t "g1-replica") "kubectl delete pod (replica)" false (deleteAct (·.replica)) },
       { name := "G2: delete of the master (ordered handover) under the client load",
         run := gateTest (t "g2-master") "kubectl delete pod (master)" true (deleteAct (·.master)) },
       { name := "G3: rolling restart of the StatefulSet (the operator's rolling: serving label off before each delete)",
         run := gateTest (t "g3-rolling") "kubectl rollout restart statefulset" true rollingAct },
       { name := "G4: flared stopped by the kubelet inside its pod (preStop, then SIGTERM; a 45 s storage open follows): planned, 0 errors, the pod carries no serving label and no request waits on it",
         run := gateTest (t "g4-planned-restart") "flared stopped by the kubelet in the replica's pod (liveness failure), storage open delayed 45 s" false plannedRestartAct },
       { name := "G5: flared crashes (SIGABRT, nothing announced) with a 45 s storage open after: connections fail fast and never hang (errors allowed, none over 2 s)",
         run := gateTest (t "g5-crash") "flared crashed in the replica's pod, storage open delayed 45 s" false crashAct (errorsAllowed := true) }] }

def suites : List TestSuite := [suiteFor false, suiteFor true]

end FlareOperator.E2E.Tests.ClientServingGate

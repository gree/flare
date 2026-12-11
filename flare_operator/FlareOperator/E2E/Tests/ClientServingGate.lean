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
  the master (ordered handover); rolling restart of the StatefulSet (the
  operator's rolling, slaves first, the master after its handover); a flared
  restarted inside its pod whose storage open is delayed by the test seam
  FLARE_TEST_STORAGE_OPEN_DELAY_FILE (it listens and answers nothing for 45 s).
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

def gateCfg (name : String) (tmpfs : Bool) : ClusterConfig :=
  { NodeOpsSwitch.cfgOf name tmpfs (!tmpfs) with
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    servingOffWaitSeconds := 10,
    flaredEnv := [("FLARE_TEST_STORAGE_OPEN_DELAY_FILE", openDelayFile)] }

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

def deleteAct (target : Placement → PodRow) (c : Ctx) (p : Placement) : IO (Except String String) := do
  let t := target p
  match ← kubectlLong 180 ["delete", "pod", t.name, "-n", c.cfg.«namespace», "--wait=false"] with
  | .ok _ => return .ok s!"delete of {t.name} accepted"
  | .error e => return .error s!"delete failed: {e.take 200}"

def rollingAct (c : Ctx) (_ : Placement) : IO (Except String String) := do
  match ← kubectl ["rollout", "restart", s!"statefulset/{c.cfg.name}-nodes", "-n", c.cfg.«namespace»] with
  | .error e => return .error s!"rollout restart failed: {e.take 200}"
  | .ok _ =>
    if !(← kubectlRolloutStatus s!"statefulset/{c.cfg.name}-nodes" c.cfg.«namespace» 900) then
      return .error "the StatefulSet rollout did not complete within 900 s"
    return .ok "rollout restart complete"

/-- a flared restarted inside its pod with a slow storage open: the replica's
    container gets SIGTERM after the delay file is written; the new flared
    registers, listens and opens nothing for `openDelayMs`. The pod must be
    off the client Service for all of it. -/
def restartAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"echo {openDelayMs} > {openDelayFile}"] with
  | .error e => return .error (notSetUp s!"the delay file could not be written: {e.take 200}")
  | .ok _ => pure ()
  let restarts0 := (← podRestartCount c pod).getD 0
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "kill -TERM 1"] with
  | .error e => return .error (notSetUp s!"flared could not be restarted in {pod}: {e.take 200}")
  | .ok _ => pure ()
  let restarted ← waitForCondition s!"the container of {pod} restarted" 120 do
    return (← podRestartCount c pod).getD 0 > restarts0
  if !restarted then return .error (notSetUp "the container did not restart")
  -- the slow window: every second the pod's label and readiness; the pod is
  -- Not Ready and must be unlabelled (the load runs on)
  let mut labelledNotReady := 0
  let mut samples := 0
  for _ in [0:(openDelayMs / 1000 - 5)] do
    let sv ← servingPods c
    let ready ← podContainerReady c pod
    samples := samples + 1
    if sv.contains pod && !ready then labelledNotReady := labelledNotReady + 1
    c.art "window.txt" s!"{← epochNow} {pod} serving={sv.contains pod} containerReady={ready}"
    IO.sleep 1000
  let log ← kubectlLogsLabel s!"statefulset.kubernetes.io/pod-name={pod}" ns 2000
  if !(containsSubstr log "TEST SEAM: opening the storage is delayed") then
    return .error (notSetUp "the restarted flared did not report the open delay (the seam is not in this image?)")
  -- a label seen on a pod that is not Ready can be the pass that has not yet
  -- removed it; more than a few samples is the gate not working
  if labelledNotReady > 3 then
    return .error s!"the pod {pod} kept the serving label while not Ready in {labelledNotReady} of {samples} samples of its slow open"
  return .ok s!"flared restarted in {pod}; slow open {openDelayMs} ms; {labelledNotReady} of {samples} samples labelled while not Ready"

/-- One scenario under the load; `handover`: a master switch is part of it
    (its window is allowed on top of 2 s and reported apart). -/
def gateTest (c : Ctx) (title : String) (handover : Bool)
    (act : Ctx → Placement → IO (Except String String)) : IO TestResult := do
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
    -- the master-absent windows of this test's handovers (operator log)
    let absent := AbsentWindow.scan (← kubectlLogsLabel s!"app={c.cfg.operatorName}" c.cfg.«namespace» 60000)
    let windowMs := if handover then (absent.ms.foldl max 0) else 0
    c.art "report.txt" s!"handover contribution (apart): master-absent windows {absent.describe}; allowance {windowMs} ms on top of 2 s; requests over 2 s: {st.over2s}, max {st.maxUs / 1000} ms"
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
    if st.errors != 0 then fails := fails ++ [s!"{st.errors} request error(s) {st.errorKinds}"]
    if missing != 0 then fails := fails ++ [s!"{missing} acknowledged write(s) missing on the master/replica copies"]
    if !unreadable.isEmpty then fails := fails ++ [unobservable s!"copies not readable: {unreadable}"]
    if let some v := st.latencyViolation "lb" (2000000 + windowMs * 1000) then fails := fails ++ [v]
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
       { name := "G4: flared restarted inside its pod with a 45 s storage open: the pod carries no serving label, no request waits on it",
         run := gateTest (t "g4-restart") "flared restarted in the replica's pod, storage open delayed 45 s" false restartAct }] }

def suites : List TestSuite := [suiteFor false, suiteFor true]

end FlareOperator.E2E.Tests.ClientServingGate

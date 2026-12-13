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

/-- the file the operator's FLARE_TEST_SERVING_LABEL_FAIL_FILE names: while it
    exists the operator's label patch for a `serving off` fails -/
def labelFailFile : String := "/tmp/serving-label-fail"

/-- the file the operator's FLARE_TEST_SERVING_ADD_DELAY_FILE names: `<pod> <ms>`
    makes the operator's next allowed add of that pod wait `ms` between its
    decision read and its patch (consumed) -/
def addDelayFile : String := "/tmp/serving-add-delay"

def gateCfg (name : String) (tmpfs : Bool) : ClusterConfig :=
  { NodeOpsSwitch.cfgOf name tmpfs (!tmpfs) with
    nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    servingOffWaitSeconds := 10,
    operatorEnv := [("FLARE_TEST_SERVING_LABEL_FAIL_FILE", labelFailFile),
                    ("FLARE_TEST_SERVING_ADD_DELAY_FILE", addDelayFile)],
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
  if !(containsSubstr opLog s!"serving label cleared on {pod} and confirmed by a read back (its flared announced it is stopping)") then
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

/-- Send `serving off <target> <uid>` to the operator's port from inside the
    pod `sender` (its source address is that pod's). Returns the operator's
    reply line (`OK` when it acted, an error line when it refused). -/
def announceFrom (c : Ctx) (sender target uid : String) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let svc := s!"{c.cfg.operatorName}.{ns}.svc.cluster.local"
  match ← kubectl ["exec", "-n", ns, sender, "-c", "flared", "--", "bash", "-c",
      s!"exec 4<>/dev/tcp/{svc}/{c.cfg.operatorPort} && printf 'serving off {target} {uid}\\r\\n' >&4 && timeout 50 head -n1 <&4"] with
  | .ok o => return .ok o.trim
  | .error e => return .error e.trim

/-- the operator refused this stop announcement and changed nothing: the reply
    is not OK, the victim keeps its serving label and the operator logged the
    refusal with `reason` -/
def refusedKeepsLabel (c : Ctx) (reply : Except String String) (victim reason : String) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  match reply with
  | .error e => return .error (notSetUp s!"the announcement could not be sent: {e.take 200}")
  | .ok r =>
    if r.startsWith "OK" then return .error s!"the operator ACCEPTED an announcement it must refuse (reply '{r}')"
    let sv ← servingPods c
    if !sv.contains victim then return .error s!"{victim} lost its serving label after a refused announcement"
    let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
    if !(containsSubstr opLog s!"serving off {victim} refused") || !(containsSubstr opLog reason) then
      return .error s!"the operator did not log the refusal of the announcement for {victim} ({reason})"
    return .ok s!"refused (reply '{r}'), {victim} keeps its label"

/-- (a) a spoofed request: another pod (the master) announces the stop of the
    replica with the replica's real name AND UID. The source address is not the
    replica's: refused; the replica keeps its label and its traffic. -/
def spoofAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let victim := p.replica
  let reply ← announceFrom c p.master.name victim.name victim.uid
  let r ← refusedKeepsLabel c reply victim.name "is not an address of the pod"
  if let .ok _ := r then discard <| observe c 15 (pure false)
  match r with
  | .ok d =>
    if !(← servingPods c).contains victim.name then return .error s!"{victim.name} lost its serving label within 15 s of the refused announcement"
    return .ok s!"spoofed announcement from {p.master.name}: {d}"
  | .error e => return .error e

/-- (b) a request for a pod that is not stopping: the replica itself (right
    name, right UID, its own address) sends it while it is Ready and not
    Terminating and has no stop marker: refused, label and traffic kept. -/
def notStoppingAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let victim := p.replica
  let reply ← announceFrom c victim.name victim.name victim.uid
  let r ← refusedKeepsLabel c reply victim.name "the pod is not stopping"
  if let .ok _ := r then discard <| observe c 15 (pure false)
  match r with
  | .ok d =>
    if !(← servingPods c).contains victim.name then return .error s!"{victim.name} lost its serving label within 15 s of the refused announcement"
    return .ok s!"announcement for a pod that is not stopping: {d}"
  | .error e => return .error e

/-- (c) the same-name re-creation race: the replica is deleted and re-created
    under the same name (a new UID); the OLD incarnation's announcement then
    arrives (sent from the new pod: its name and address are right, only the
    UID is the old one's). It must not take the new incarnation's label. -/
def raceAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let victim := p.replica
  match ← deleteAct (·.replica) c p with
  | .error e => return .error e
  | .ok _ => pure ()
  let recreated ← waitForCondition s!"{victim.name} re-created (a new UID), Ready and serving" 600 do
    let ps := (← c.pods).getD []
    let sv ← servingPods c
    return ps.any fun q => q.name == victim.name && q.uid != victim.uid && q.ready && !q.deleting && sv.contains q.name
  if !recreated then return .error (notSetUp s!"{victim.name} was not re-created and serving again")
  let reply ← announceFrom c victim.name victim.name victim.uid
  match ← refusedKeepsLabel c reply victim.name s!"uid {victim.uid} is not the pod's" with
  | .error e => return .error e
  | .ok d => return .ok s!"the old incarnation's announcement (uid {victim.uid}) after the re-creation: {d}"

/-- (d) the label removal cannot be confirmed: the operator's label patch
    fails (seam file in the operator pod) while the replica's flared is
    stopped by the kubelet inside its pod (preStop, then SIGTERM, the pod
    stays). The operator must NOT answer OK (it logs the unconfirmed removal),
    the preStop must say it was not confirmed, fail readiness and drain as
    usual; the next pass takes the label off (the pod is stopping). Clients:
    no error and no wait beyond the test's bound (the verdict of `gateTest`):
    the flared keeps answering until its SIGTERM, at least
    `servingOffWaitSeconds` after readiness failed. -/
def occurrences (hay needle : String) : Nat := (hay.splitOn needle).length - 1

def labelFailAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  let opPod ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
    | .ok o => pure o.trim
    | .error e => return .error (notSetUp s!"the operator pod could not be found: {e.take 200}")
  -- the operator's log holds every earlier gate of this cluster (the same pod
  -- names were announced and confirmed there): only lines added after this
  -- point count, so each message is compared by its count before and after
  let confirmedMsg := s!"serving label cleared on {pod} and confirmed by a read back"
  let unconfirmedMsg := s!"serving label of {pod} NOT confirmed off"
  let logBefore ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  let confirmed0 := occurrences logBefore confirmedMsg
  let unconfirmed0 := occurrences logBefore unconfirmedMsg
  match ← kubectl ["exec", "-n", ns, opPod, "--", "touch", labelFailFile] with
  | .error e => return .error (notSetUp s!"the label failure could not be set up in {opPod}: {e.take 200}")
  | .ok _ => pure ()
  let restarts0 := (← podRestartCount c pod).getD 0
  let r ← do
    match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "touch /tmp/flare-test-liveness-fail"] with
    | .error e => pure (Except.error (notSetUp s!"the liveness failure could not be set up in {pod}: {e.take 200}"))
    | .ok _ =>
      let restarted ← waitForCondition s!"the container of {pod} stopped by the kubelet and restarted" 300 do
        return (← podRestartCount c pod).getD 0 > restarts0
      if !restarted then pure (Except.error (notSetUp "the kubelet did not restart the container"))
      else pure (Except.ok ())
  discard <| kubectl ["exec", "-n", ns, opPod, "--", "rm", "-f", labelFailFile]
  match r with
  | .error e => return .error e
  | .ok _ => pure ()
  let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  if occurrences opLog unconfirmedMsg <= unconfirmed0 then
    return .error s!"the operator did not report the unconfirmed label removal of {pod}"
  if occurrences opLog confirmedMsg > confirmed0 then
    return .error s!"the operator confirmed a label removal of {pod} while its patch was failing"
  let prev ← match ← kubectl ["logs", pod, "-n", ns, "-c", "flared", "--previous", "--tail=400"] with
    | .ok o => pure o
    | .error _ => pure ""
  if !(containsSubstr prev "the operator did not confirm that the serving label is off") then
    return .error s!"the preStop of {pod} did not report the missing confirmation (it must not report success)"
  if containsSubstr prev "serving label taken off by the operator" then
    return .error s!"the preStop of {pod} reported a confirmed label removal"
  -- readiness failed and the drain ran as usual
  if !(containsSubstr prev "flare preStop: proxy and every forward delivered") && !(containsSubstr prev "forward drain NOT") then
    return .error s!"the preStop of {pod} did not run its drain after the missing confirmation"
  return .ok s!"label patch failing: the operator did not answer OK for {pod}, its preStop reported it, failed readiness and drained"

/-- (e) the operator restarts right after `serving off`, while the container
    restart's preStop is still running (readiness not yet reflected by the
    kubelet) and the new flared's storage open is slow (45 s). Its in-memory
    stop announcement is gone; it must read the pod's own stop marker and not
    put the serving label back before the new incarnation is Ready (and
    registered). Every sample from the confirmed `serving off` until then must
    show the pod WITHOUT the label; afterwards the label returns (the test's
    final wait for every pod serving). -/
def operatorRestartAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  let confirmedMsg := s!"serving label cleared on {pod} and confirmed by a read back"
  let confirmed0 := occurrences (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000) confirmedMsg
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"echo {openDelayMs} > {openDelayFile}"] with
  | .error e => return .error (notSetUp s!"the delay file could not be written: {e.take 200}")
  | .ok _ => pure ()
  let restarts0 := (← podRestartCount c pod).getD 0
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "touch /tmp/flare-test-liveness-fail"] with
  | .error e => return .error (notSetUp s!"the liveness failure could not be set up in {pod}: {e.take 200}")
  | .ok _ => pure ()
  -- the preStop's announcement was answered: the label is off and confirmed
  let announced ← waitForCondition s!"the operator confirmed the label of {pod} off (serving off)" 300 do
    return occurrences (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000) confirmedMsg > confirmed0
  if !announced then return .error (notSetUp "the operator never confirmed the serving off")
  -- the operator pods that are killed now; a line of any other operator pod
  -- is a line of the RESTARTED operator
  let oldOps : List String ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
    | .ok o => pure ((o.trim.splitOn " ").filter (· != ""))
    | .error e => return .error (notSetUp s!"the operator pods could not be listed: {e.take 200}")
  if oldOps.isEmpty then return .error (notSetUp "no operator pod found before the restart")
  -- the operator restarts NOW (all its pods: the one that holds the lease too)
  match ← kubectl ["delete", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--wait=false"] with
  | .error e => return .error (notSetUp s!"the operator could not be restarted: {e.take 200}")
  | .ok _ => pure ()
  c.event s!"the operator was killed right after the serving off of {pod}"
  let mut labelled := 0
  let mut samples := 0
  let mut done := false
  -- the evidence that the RESTARTED operator judged the stopping incarnation
  -- while it was stopping: a refusal of the add, or the reason it was not
  -- even a candidate, in the log of an operator pod that is not one of the
  -- killed ones, seen at a moment the pod was still not (restarted and Ready)
  let refusedMsg := s!"serving label ADD refused for {pod}"
  let skippedMsg := s!"serving label NOT added to {pod} "
  let mut judged : List String := []
  for _ in [0:150] do
    if done then break
    -- the log first, then the pod's state: a line found here and a pod still
    -- not Ready after it were both true before the new flared was Ready
    let logLines ← do
      match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
      | .error _ => pure ([] : List String)
      | .ok o =>
        let mut acc : List String := []
        for op in (o.trim.splitOn " ").filter (fun n => n != "" && !oldOps.contains n) do
          match ← kubectl ["logs", op, "-n", ns, "--tail=60000"] with
          | .ok l => acc := acc ++ ((l.splitOn "\n").filter fun ln => containsSubstr ln refusedMsg || containsSubstr ln skippedMsg)
          | .error _ => pure ()
        pure acc
    let sv ← servingPods c
    let ready ← podContainerReady c pod
    let restarted := decide ((← podRestartCount c pod).getD 0 > restarts0)
    samples := samples + 1
    let bad := sv.contains pod && !(restarted && ready)
    if bad then labelled := labelled + 1
    if !(restarted && ready) then
      for ln in logLines do
        if !judged.contains ln then judged := judged ++ [ln]
    c.art "window.txt" s!"{← epochNow} {pod} serving={sv.contains pod} restarted={restarted} containerReady={ready}{if bad then " VIOLATION" else ""}"
    if restarted && ready then done := true
    else IO.sleep 1000
  if !done then return .error (notSetUp s!"{pod} did not restart and become Ready within the window")
  if labelled != 0 then
    return .error s!"the pod {pod} carried the serving label in {labelled} of {samples} samples after the operator restart, before its new flared was Ready"
  -- the ADD decision really ran after the restart (the pod was a candidate:
  -- Ready, Active, answering) and REFUSED, because of the pod's own record of
  -- the stop; later, after the new flared registered, it ran again and added
  -- (clearing the stale annotation) in ONE patch
  let back ← waitForCondition s!"the serving label of {pod} is back" 180 do
    return (← servingPods c).contains pod
  if !back then return .error s!"{pod} did not get its serving label back after the restart"
  let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  for ln in judged do c.art "judged.txt" ln
  if judged.isEmpty then
    return .error s!"no line of the restarted operator for {pod} was logged before its new flared was Ready ('{refusedMsg}' or '{skippedMsg}...'): the operator's judgement of the stopping incarnation was not observed"
  if !(containsSubstr opLog s!"serving label added to {pod}") then
    return .error s!"the operator did not log the add of the label to {pod} once its new flared was Ready"
  let ann ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.metadata.annotations.flare\\.gree\\.net/serving-stopped}"]
  match ann with
  | .ok a => if !a.trim.isEmpty then return .error s!"{pod} serves again but still carries the stop annotation '{a.trim}'"
  | .error e => return .error (unobservable s!"the annotation of {pod} could not be read: {e.take 200}")
  return .ok s!"operator restarted right after the serving off of {pod}; the label stayed off in all {samples} samples until the new flared was Ready; the restarted operator judged the stopping incarnation before its new flared was Ready ({judged.length} distinct line(s), first: {(judged.headD "").take 220}), then added with the stale stop annotation cleared"

/-- (f) a stop that starts BETWEEN the operator's add decision and its add
    patch. The replica's label is taken off by hand, so the operator's next
    pass decides to ADD it (Ready, Active, answering, no stop record); the test
    seam holds the operator for 15 s after that decision (before its patch).
    In that window the replica's preStop starts the way the chart's does: its
    stop marker is written, then `serving off` is announced (the operator sets
    the serving-stopped annotation in one patch, which changes the pod's
    resourceVersion). The operator's patch tests the version it decided on:
    it must be refused by the API, nothing is added. The label is sampled
    about every 100 ms from the seam's log line to the operator's refusal and
    must never appear. Then the container is really restarted (liveness
    failure): the label comes back by an add that clears the stale annotation. -/
def raceStopAddAct (c : Ctx) (p : Placement) : IO (Except String String) := do
  let ns := c.cfg.«namespace»
  let pod := p.replica.name
  let uid := p.replica.uid
  let opPod ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
    | .ok o => pure o.trim
    | .error e => return .error (notSetUp s!"the operator pod could not be found: {e.take 200}")
  let seamMsg := s!"TEST SEAM: the add patch of {pod} waits"
  let refusedMsg := s!"serving label ADD patch for {pod} was refused by the API"
  let addedMsg := s!"serving label added to {pod}"
  let log0 ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  let seam0 := occurrences log0 seamMsg
  let refused0 := occurrences log0 refusedMsg
  let added0 := occurrences log0 addedMsg
  match ← kubectl ["exec", "-n", ns, opPod, "--", "sh", "-c", s!"echo '{pod} 15000' > {addDelayFile}"] with
  | .error e => return .error (notSetUp s!"the add delay could not be set up in {opPod}: {e.take 200}")
  | .ok _ => pure ()
  -- the label off by hand: the operator's next pass wants to add it back
  match ← kubectl ["label", "pod", pod, "-n", ns, "flare.gree.net/serving-"] with
  | .error e => return .error (notSetUp s!"the label could not be removed by hand: {e.take 200}")
  | .ok _ => pure ()
  let inWindow ← waitForCondition s!"the operator decided to add the label of {pod} and waits (seam)" 120 do
    return occurrences (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000) seamMsg > seam0
  if !inWindow then
    discard <| kubectl ["exec", "-n", ns, opPod, "--", "rm", "-f", addDelayFile]
    return .error (notSetUp "the operator did not reach its add decision for the pod (no seam line)")
  c.event s!"the operator is between its add decision and its patch for {pod}: the preStop's announcement starts now"
  -- the preStop's head, as the chart writes it: the marker, then `serving off`
  let announce ← do
    match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"printf '%s' {uid} > /tmp/flare-serving-off"] with
    | .error e => pure (Except.error (notSetUp s!"the stop marker could not be written in {pod}: {e.take 200}"))
    | .ok _ => announceFrom c pod pod uid
  -- sample about every 100 ms until the operator's patch was refused (or 30 s)
  let mut samples := 0
  let mut labelled := 0
  let mut decided := false
  for i in [0:300] do
    let sv ← servingPods c
    samples := samples + 1
    if sv.contains pod then
      labelled := labelled + 1
      c.art "window.txt" s!"{← epochNow} {pod} serving=true VIOLATION (stopping incarnation)"
    if i % 10 == 9 then
      if occurrences (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000) refusedMsg > refused0 then decided := true
    if decided then break
    IO.sleep 100
  match announce with
  | .error e => return .error e
  | .ok r =>
    if !r.startsWith "OK" then return .error s!"the operator did not answer OK to the stop announcement of {pod} (reply '{r}')"
  if !decided then return .error s!"the operator's add patch for {pod} was not refused by the API within {samples} samples (no '{refusedMsg}' line)"
  -- a few more seconds of samples after the refusal: the next passes must not add it either
  for _ in [0:30] do
    let sv ← servingPods c
    samples := samples + 1
    if sv.contains pod then labelled := labelled + 1
    IO.sleep 100
  let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 60000
  if labelled != 0 then
    return .error s!"the stopping pod {pod} carried the serving label in {labelled} of {samples} samples"
  if occurrences opLog addedMsg > added0 then
    return .error s!"the operator logged an add of the label to {pod} while it was stopping"
  -- the stop becomes real: the container restarts (liveness failure); the
  -- new flared is a new incarnation and the label returns with the stale
  -- annotation cleared
  let restarts0 := (← podRestartCount c pod).getD 0
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "touch /tmp/flare-test-liveness-fail"] with
  | .error e => return .error (notSetUp s!"the liveness failure could not be set up in {pod}: {e.take 200}")
  | .ok _ => pure ()
  let restarted ← waitForCondition s!"the container of {pod} stopped by the kubelet and restarted" 300 do
    return (← podRestartCount c pod).getD 0 > restarts0
  if !restarted then return .error (notSetUp "the kubelet did not restart the container")
  let back ← waitForCondition s!"the serving label of {pod} is back after the restart" 300 do
    return (← servingPods c).contains pod
  if !back then return .error s!"{pod} did not get its serving label back after its container restarted"
  let ann ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.metadata.annotations.flare\\.gree\\.net/serving-stopped}"]
  match ann with
  | .ok a => if !a.trim.isEmpty then return .error s!"{pod} serves again but still carries the stop annotation '{a.trim}'"
  | .error e => return .error (unobservable s!"the annotation of {pod} could not be read: {e.take 200}")
  return .ok s!"stop announced between the operator's add decision and its patch for {pod}: the patch was refused by the API, the label stayed off in all {samples} samples (about every 100 ms), and returned with the annotation cleared after the container restart"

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
         run := gateTest (t "g5-crash") "flared crashed in the replica's pod, storage open delayed 45 s" false crashAct (errorsAllowed := true) },
       { name := "G6: a stop announcement for another pod (its real name and UID, sent from a different pod) is refused: the victim keeps its label and its traffic",
         run := gateTest (t "g6-spoof") "spoofed serving off for the replica, sent from the master's pod" false spoofAct },
       { name := "G7: a stop announcement for a pod that is not stopping is refused: label and traffic kept",
         run := gateTest (t "g7-not-stopping") "serving off for a Ready, not Terminating replica" false notStoppingAct },
       { name := "G8: the old incarnation's announcement after a same-name re-creation does not take the new incarnation's label",
         run := gateTest (t "g8-recreated") "replica deleted and re-created, then the old UID's serving off" false raceAct },
       { name := "G9: the label removal cannot be confirmed (the operator's patch fails): no OK, the preStop reports it, readiness fails and the drain runs; no client error, no request over the bound",
         run := gateTest (t "g9-label-fail") "flared stopped by the kubelet in the replica's pod while the operator's label patch fails" false labelFailAct },
       { name := "G10: the operator restarts right after `serving off` during a container-restart preStop (45 s storage open): the label is not put back until the new flared is Ready; no client error, no request over the bound",
         run := gateTest (t "g10-operator-restart") "operator killed right after the replica's serving off (liveness stop), storage open delayed 45 s" false operatorRestartAct },
       { name := "G11: a stop that starts between the operator's add decision and its add patch (test seam delay): the patch is refused by the API (resourceVersion), the label never appears on the stopping incarnation (sampled every 100 ms), and returns after the container restart",
         run := gateTest (t "g11-stop-add-race") "stop announced inside the operator's add decision-to-patch window (replica)" false raceStopAddAct }] }

def suites : List TestSuite := [suiteFor false, suiteFor true]

end FlareOperator.E2E.Tests.ClientServingGate

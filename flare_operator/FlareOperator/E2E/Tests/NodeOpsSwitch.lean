/-
  E2E/Tests/NodeOpsSwitch.lean — planned master switches under a client-like
  write load (NODE-OPS-NOSTOP-IMPLEMENTATION-PLAN-2026-10-26, stage 1.5;
  issue flare-lossless-switch-paths).

  Target of every planned switch: NO write error the client sees (server
  error, timeout, connection error) and NO acknowledged write missing on the
  final master or the replica; a delay is allowed and is measured.

  Load: 4 writers through the partition Service (the client path) and 2
  through the all-pods Service <cluster>-nodes-external (writes landing on a
  non-master pod take the proxy path), 200 requests/s each, a new connection per
  request (clients connect for each use, a connection lasts seconds at most:
  user decision 2026-10-28), closed loop (one request at a time per writer) — the rate actually achieved
  and the lowest rate in any second are reported with the result.

  Each test also records, so a failure can be attributed and not only
  observed (review of baseline 40298853632):
  - the operation's own result (kubectl exit code, rollout / drain completion)
    and that pods actually moved (UIDs replaced, no flared pod left on a
    drained worker); an operation that did not happen is a precondition
    failure, never a data verdict;
  - which backend pod each failed request was talking to (peer address ->
    pod, from the samples);
  - a timeline every ~2 s: the operator's map (master, replicas), each pod's
    own role / partition / node map version / items / reconstruction state,
    and the CR's replica-repair status;
  - acknowledged writes missing on the replica when the switch settled AND
    again 120 s later (a gap that a repair fills is delayed, not lost).

  Ported from the node-operations harness on safety/saf-10-restore-provenance
  (source f3861b0e77e343079d52b9fa026345d9d211a459, NodeOps.lean switch part).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.AbsentWindow
import FlareOperator.E2E.RestartWindow
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.Kubectl
import Std.Data.HashMap

namespace FlareOperator.E2E.Tests.NodeOpsSwitch

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.RestartWindow
open FlareOperator.Kubectl

/-- 1 partition x 2 replicas, rocksdb, prod-like drain window and PDB, one
    flared pod per data worker; the product's flared defaults. -/
def cfgOf (name : String) (tmpfs pvc : Bool) : ClusterConfig :=
  { name := name, «namespace» := s!"flare-{name}", partitions := 1, replicas := 2,
    debugPod := s!"debug-{name}", storageBackend := "rocksdb", useTmpfs := tmpfs, usePvc := pvc,
    drainSeconds := 60, pdbMaxUnavailable := some 1, multiNode := true }

def svcHost (c : Ctx) : String := s!"{c.cfg.name}-0.{c.cfg.«namespace»}.svc.cluster.local"
private def podHost (c : Ctx) (pod : String) : String := s!"{pod}.{c.cfg.name}-nodes.{c.cfg.«namespace»}.svc.cluster.local"

/-- Redundancy restored: a master and an ACTIVE replica of partition 0, both
    pods Ready and not deleting, on different workers, none on `avoid`, AND the
    replica holds the master's history and is read-eligible (its own
    `rocksdb_source_epoch` equals the master's and `repl_read_source_eligible`
    is 1): a replica left on an older history after a re-promotion under the
    same pod name is not redundancy (baseline 40341355474, S3 -> S4). -/
def redundant (c : Ctx) (avoid : Option String) : IO Bool := do
  let some ps ← c.pods | return false
  let some (some m, rs) ← c.roles | return false
  let v ← c.nodeView
  let activeR := rs.filter fun r => v.any fun e => podOfFqdn e.fqdn == r && e.state == 0
  match ps.find? (·.name == m), activeR.head? with
  | some mp, some r =>
    match ps.find? (·.name == r) with
    | some rp =>
      if !(mp.ready && rp.ready && !mp.deleting && !rp.deleting && mp.node != rp.node
            && some mp.node != avoid && some rp.node != avoid) then return false
      match ← c.stats mp.ip, ← c.stats rp.ip with
      | some mo, some ro =>
        let sameHistory := (statOf mo "rocksdb_source_epoch").isSome && statOf mo "rocksdb_source_epoch" == statOf ro "rocksdb_source_epoch"
        -- a missing or unreadable safety stat is NOT eligible: only an explicit 1 is
        let eligible := statOf ro "repl_read_source_eligible" == some "1"
          && (statOf ro "repl_read_source_state").all (· == "eligible")   -- not revalidating / needs_rebuild
        return sameHistory && eligible
      | _, _ => return false
    | none => return false
  | _, _ => return false

/-- One timeline row: the operator's map, each pod's own view and copy, and
    the CR's replica-repair status. Returns pod ip -> name for attribution. -/
def switchSample (c : Ctx) : IO (List (String × String)) := do
  let t ← epochNow
  let roles ← c.roles
  let pods := (← c.pods).getD []
  let mut own : List String := []
  for p in pods do
    if p.ip.isEmpty then own := own ++ [s!"{p.name}:noip"] else
    match ← c.stats p.ip with
    | none => own := own ++ [s!"{p.name}:unreadable"]
    | some o =>
      let g := fun (k : String) => (statOf o k).getD "?"
      own := own ++ [s!"{p.name}@{p.node}(uid {p.uid.take 8},ready {p.ready},deleting {p.deleting}):own_role={g "own_role"},own_partition={g "own_partition"},map={g "node_map_version"},items={g "curr_items"},recon={g "reconstruction_started"}/{g "reconstruction_completed"},inflight={g "proxy_write_in_flight"},held={g "proxy_write_held"}/{g "proxy_write_held_ms_max"}ms,dropped={g "proxy_write_dropped"},reqs={g "requests_in_progress"}"]
  let repairs ← match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.replicaRepairs}"] with
    | .ok o => pure (if o.trim.isEmpty then "none" else o.trim.take 400)
    | .error _ => pure "unreadable"
  let mapTxt := match roles with
    | none => "map=unreadable"
    | some (m, rs) => s!"master={m.getD "none"} replicas={rs}"
  c.art "timeline.txt" s!"{t} SAMPLE {mapTxt} | {String.intercalate " " own} | repairs={repairs}"
  return pods.filterMap fun p => if p.ip.isEmpty then none else some (p.ip, p.name)

/-- Sample every ~2 s until `done` or `secs` elapse; the ip -> pod table seen. -/
partial def observe (c : Ctx) (secs : Nat) (done : IO Bool) : IO (List (String × String) × Bool) := do
  let deadline := (← nowSec) + secs
  let mut ips : List (String × String) := []
  repeat
    for (ip, n) in ← switchSample c do
      if !(ips.any (·.1 == ip)) then ips := ips ++ [(ip, n)]
    if ← done then return (ips, true)
    if (← nowSec) ≥ deadline then return (ips, false)
    IO.sleep 2000
  return (ips, false)

/-- The operator has finished its startup grace (dead detection and drain
    active): every scenario assumes a settled operator. CI 40653574118 sent
    S6's SIGTERM ~60 s before the grace ended (the setup is slower there), and
    the restarted master was handled as a grace-period rejoin. -/
def operatorSettled (c : Ctx) : IO Bool :=
  waitForCondition "the operator's startup grace period is over" 300 do
    return containsSubstr (← kubectlLogsLabel s!"app={c.cfg.operatorName}" c.cfg.«namespace» 5000) "grace period over"

/-- Final copies: (pod, own copy); an unreadable copy is `none`, never empty. -/
def finalCopies (c : Ctx) (tag : String) : IO (List (String × Option (List (String × String)))) := do
  let ps := (← c.pods).getD []
  let mut out := []
  for p in ps do
    let cp ← if p.ip.isEmpty then pure none else c.ownCopy p.ip
    c.art "copies.txt" s!"{tag} {p.name}@{p.node} {match cp with | some d => s!"{d.length} keys" | none => "UNREADABLE"}"
    out := out ++ [(p.name, cp)]
  return out

def recordMissing (c : Ctx) (who : String) (ws : List WriteRec) (copy : List (String × String)) : IO Nat := do
  let miss := missingAcks ws copy
  for w in miss.take 2000 do c.art "missing.txt" s!"{who} {w.key}={w.value} acked t={w.t} via {w.ip} -> {(copy.lookup w.key).getD "(absent)"}"
  return miss.length

/-- Failed requests per backend pod (peer address -> pod name). -/
private def errorsByPod (ips : List (String × String)) (rs : List LoadRec) : List (String × Nat) := Id.run do
  let mut m : List (String × Nat) := []
  for r in rs.filter (!·.ack) do
    let who := match ips.lookup r.peer with
      | some n => n
      | none => if r.peer == "-" then "(no connection)" else s!"{r.peer}(unknown)"
    m := match m.lookup who with
      | some k => (who, k + 1) :: m.filter (·.1 != who)
      | none => (who, 1) :: m
  return m

inductive SwitchOp where
  /-- `kubectl delete pod` of the master (graceful) -/
  | deleteMaster
  /-- `kubectl rollout restart` of the StatefulSet -/
  | rollingRestart
  /-- `kubectl rollout restart` of the operator Deployment AND the StatefulSet
      at once: a helm-upgrade-like roll of both (not a helm upgrade) -/
  | rollBoth
  /-- `kubectl drain` of the master's worker (Eviction API, PDB honoured) -/
  | drainMaster
  /-- `kubectl delete pod` of the master while the operator cannot save its
      handover ledger (test seam), then a restart of the operator: no
      handover map may be committed before its phase is saved, and the new
      operator completes the switch (review of af85899) -/
  | deleteMasterSaveFail
  /-- `kubectl delete pod` of the master while it is cut from its successor:
      the first handover cannot drain and aborts (rollback), the cut is
      removed, and the retry (attempt 2, L7) completes the switch; the
      one-map drain never takes the master (review of 9c4b2e1) -/
  | deleteMasterAbortRetry
  /-- S8 with the operator's pass ended right after the rollback map V1' was
      published (test seam: a lost lease or a failed API call there): the
      master-absent window must still be closed once by the pass that resumes
      the handover from its ledger, not lost and not logged twice -/
  | deleteMasterRollbackLoss
  /-- `kubectl delete pod` of the master while it is cut from its successor,
      and the operator's lease taken by another identity while the handover
      is in its fast loop: the rest of that pass is skipped (no FSM step,
      rolling or send), the process exits, and the next leader resumes the
      handover from its ledger (review of 262fde9) -/
  | deleteMasterLeaseTakeover
  /-- `kubectl delete pod` of the master while the handover step cannot read
      the pods (test seam) but the FSM can: no drain or promotion while it
      lasts, then the handover completes the switch (review of 67e27eb) -/
  | deleteMasterObserveFail
  /-- `kubectl rollout restart` of the StatefulSet while the old master is cut from its successor (the new replica): the
      rolling's handover of the master aborts on Th and rolls back, the operator pod is deleted right after, and the cut is
      removed once the new operator leads. The planned handover died with the old process: the aborted entry is nobody's
      to retry, and the new operator must close it (2e9cd6f3) so that the rolling goes on and hands the master over later. -/
  | rollingAbortRestart
  /-- a REAL `helm upgrade` of a release installed from the chart as an older
      release shipped it (StatefulSet RollingUpdate) to this chart (OnDelete),
      with a pod template change in the same upgrade (plan A0): the
      StatefulSet controller replaces no pod; the operator replaces them one
      at a time, a master after its ordered handover -/
  | helmUpgrade
  /-- `kubectl cordon` + `kubectl drain` of the master's (or the replica's)
      worker with the node guard and the cordon move on (plan C): the move
      hands the master over (or demotes the replica), takes the pod out of the
      clients' Service and releases it; the drain's evictions are held (429)
      until then. tmpfs only: a local-path PVC cannot leave its node. -/
  | cordonMaster
  | cordonReplica
  deriving BEq, Repr

def SwitchOp.label : SwitchOp → String
  | .deleteMaster => "kubectl delete pod (master)"
  | .rollingRestart => "kubectl rollout restart statefulset"
  | .rollBoth => "operator Deployment + StatefulSet rollout restart together (helm-upgrade-like, not a helm upgrade)"
  | .drainMaster => "kubectl drain of the master's worker"
  | .deleteMasterSaveFail => "kubectl delete pod (master) while the handover ledger cannot be saved, then an operator restart"
  | .deleteMasterAbortRetry => "kubectl delete pod (master) while it is cut from its successor: the handover aborts, then retries after the cut is removed"
  | .deleteMasterRollbackLoss => "kubectl delete pod (master) while it is cut from its successor: the handover aborts, and the operator's pass ends right after the rollback map is published (test seam)"
  | .deleteMasterLeaseTakeover => "kubectl delete pod (master) while it is cut from its successor, and the operator's lease taken by another identity mid-handover"
  | .deleteMasterObserveFail => "kubectl delete pod (master) while the handover step cannot read the pods"
  | .rollingAbortRestart => "kubectl rollout restart statefulset while the old master is cut from its successor: the rolling's handover aborts, the operator restarts, and the new operator closes the orphaned entry so that the rolling completes"
  | .helmUpgrade => "helm upgrade from the RollingUpdate chart to this chart (OnDelete) with a pod template change"
  | .cordonMaster => "kubectl cordon + drain of the master's worker (node guard + cordon move)"
  | .cordonReplica => "kubectl cordon + drain of the replica's worker (node guard + cordon move)"

/-- The file the operator's FLARE_TEST_HANDOVER_PODS_FAIL_FILE names. -/
def podsFailFile : String := "/tmp/handover-pods-fail"

/-- The file the operator's FLARE_TEST_HANDOVER_RB_EXIT_FILE names. -/
def rbExitFile : String := "/tmp/handover-rb-exit"

/-- The file the operator's FLARE_TEST_HANDOVER_SAVE_FAIL_FILE names. -/
def saveFailFile : String := "/tmp/handover-save-fail"

/-- Write errors that a scenario tolerates (reported, never hidden): only
    these kinds, at most `maxCount`, all first-to-last within `maxWindowUs`. -/
structure ErrorBound where
  kinds : List String
  maxCount : Nat
  maxWindowUs : Nat

/-- What S8 (`deleteMasterAbortRetry`) is allowed to do to the writers when its abort refused the rollback map V1' to the terminating
    old master: the operator sends no V1' (d32a0896: the pod's exit would lose the acknowledged writes it took) and hands over again,
    so the partition has no master from V1 until the second handover's V2. The bound is the one of `HandoverWindowE2E` S-F6, the E2E
    of the same commit (kinds, 40 errors, 40 s), narrowed to the one kind seen. It is used only when the scenario observed the
    refusal of V1' in the operator's log; a run whose abort committed V1' keeps 0 errors. -/
def abortNoV1Bound : ErrorBound :=
  { kinds := ["no_partition_available"], maxCount := 40, maxWindowUs := 40000000 }

/-- The errors of both loads against a bound: none when within it, else why not. -/
def ErrorBound.violation (b : ErrorBound) (svc peer : LoadStats) : Option String :=
  let kinds := svc.errorKinds ++ peer.errorKinds
  let bad := kinds.filter fun (k, _) => !(b.kinds.any fun w => containsSubstr k w)
  let count := svc.errors + peer.errors
  let firsts := [svc.firstErrorUs, peer.firstErrorUs].filterMap id
  let lasts := [svc.lastErrorUs, peer.lastErrorUs].filterMap id
  let window := (lasts.max?.getD 0) - (firsts.min?.getD 0)
  if !bad.isEmpty then some s!"error kind(s) outside {b.kinds}: {bad}"
  else if count > b.maxCount then some s!"{count} errors exceed the bound {b.maxCount}"
  else if window > b.maxWindowUs then some s!"errors span {window / 1000000} s, beyond the bound {b.maxWindowUs / 1000000} s"
  else none

/-- W: how long flared waits for a master in the map before a write fails. -/
def writeWaitMs : Nat := 20000

/-- The bound of a planned switch's master-absent window: the window's own 2 s
    (`HandoverWindow.windowBoundMs`) with the 100 ms window and with the history
    continuation (its gates are decided before V1, it has no `preparing` write,
    its ConfigMap persist is one request and its `promoting` write follows the
    V2 publish: docs/design-continuation-window-2s.md; it was W/2 = 10 s from
    seven runs of 6.9-12.4 s); W/2 = 10 s otherwise. The fault-injection cases
    are gated as their own class (20 s) and do not use this bound for a window
    they hold on purpose. -/
def absentBoundMs (cfg : ClusterConfig) : Nat :=
  if cfg.operatorEnv.contains ("FLARE_OPERATOR_HANDOVER_WINDOW", "on")
      || cfg.operatorEnv.contains ("FLARE_OPERATOR_HISTORY_CONTINUATION", "on") then
    HandoverWindow.windowBoundMs
  else writeWaitMs / 2

private def boundLabel (boundMs : Nat) : String :=
  if boundMs == writeWaitMs / 2 then "W/2" else s!"{boundMs} ms"

/-- The master-absent windows of an operator log (pairing and measuring:
    FlareOperator/E2E/AbsentWindow.lean), as a report line: every window,
    rollback ones and unclosed ones included. -/
def absentSummary (sc : AbsentWindow.Scan) (boundMs : Nat := writeWaitMs / 2) : String :=
  let ws := sc.ms
  if sc.windows.isEmpty && sc.unclosed.isEmpty then "master-absent window: no ordered handover window in the operator log"
  else s!"master-absent window per handover ({sc.windows.length} closed of {sc.opened} opened, {sc.unclosed.length} unclosed): max {ws.max?.getD 0} ms, p99 {percentileUs ws 99} ms, each {sc.describe}; bound {boundLabel boundMs} = {boundMs} ms"

/-- The requests whose wait the 2 s ceiling does not hold (named, not widened): the
    ERROR replies that the scenario's own explicit allowance already covers, and nothing else.
    - lease takeover (`errorsAllowed`): the operator is stopped mid-handover, any error;
    - `errorBound`: the kinds of that bound (a held successor commit, the S-F5..S-F7 seams, and S8's
      abort with V1' refused to a terminating old master — `abortNoV1Bound`, d32a0896).
    An acknowledged request is always held to 2 s. -/
def switchLatencyExemption (op : SwitchOp) (bound : Option ErrorBound) : Option LatencyExemption :=
  if op == .deleteMasterLeaseTakeover then
    some { label := "approved: the operator is stopped mid-handover (lease takeover)", anyError := true }
  else match bound with
    | some b => some { label := s!"approved: errors of the scenario's bound {b.kinds} (held successor commit / V1' refused to a terminating old master)", kinds := b.kinds }
    | none => none

structure SwitchObs where
  opOk : Bool
  opDetail : String
  moved : Bool
  movedDetail : String
  svc : LoadStats
  peer : LoadStats
  svcByPod : List (String × Nat)
  peerByPod : List (String × Nat)
  missingMaster : Option Nat
  missingReplica : Option Nat
  missingReplicaLater : Option Nat
  redundant : Bool
  newMaster : Option String
  /-- a safety check of the scenario itself failed (not a precondition) -/
  checkFail : Option String := none
  /-- write errors are reported, not a failure: the operator is away longer
      than the clients' wait (approved category (a), 2026-10-26: errors
      possible, no acknowledged write lost) -/
  errorsAllowed : Bool := false
  /-- errors tolerated within this bound (and reported) -/
  errorBound : Option ErrorBound := none
  /-- peer-path refusals that the test's own restart of a flared explains
      (`splitRestartRefusals`): left out of `peer`, never hidden — counted
      and reported here -/
  restartRefusals : List LoadRec := []
  /-- the restart window they were decided against -/
  restartWindow : Option RestartWindow := none
  /-- the scenario restarts a flared and its own direct probes of the restarted
      pod must have been refused inside the window and tolerated (so the
      tolerance is exercised, not only allowed) -/
  restartProbeRequired : Bool := false
  /-- the probes refused, and how many of them were not tolerated -/
  restartProbeRefused : Nat := 0
  restartProbeLeft : Nat := 0
  restartMeasureWhy : String := ""
  /-- the master-absent windows of every handover of the scenario -/
  absent : AbsentWindow.Scan := {}
  /-- fail on an unclosed window or opens and closes that do not match
      (also for a scenario that holds a step on purpose) -/
  absentPairingChecked : Bool := false
  /-- fail when a window exceeds `absentBoundMs` (off for scenarios that hold a step on purpose) -/
  absentChecked : Bool := false
  /-- the window bound of the cluster (`absentBoundMs`) -/
  absentBoundMs : Nat := writeWaitMs / 2
  /-- the scenario does an ordered handover, so a missing window is a failure -/
  absentRequired : Bool := false
  /-- the client-latency verdict (2 s ceiling) of the LB-path writers; none = held -/
  latencyFail : Option String := none

/-- The target: the operation happened, 0 errors on both loads, 0
    acknowledged writes missing on the final master and on the replica
    (after the 120 s settle), redundancy back. -/
def switchVerdict (o : SwitchObs) : Option String :=
  if !o.opOk then some (notSetUp s!"the operation did not complete: {o.opDetail}")
  else if !o.moved then some (notSetUp s!"no pod moved: {o.movedDetail}")
  else if let some why := o.checkFail then some s!"SAFETY: {why}"
  else if o.restartProbeRequired && (o.restartProbeRefused == 0 || o.restartProbeLeft != 0
      || o.restartRefusals.length < o.restartProbeRefused) then
    some s!"RESTART TOLERANCE: the test's own probes of the restarted pod were refused {o.restartProbeRefused} time(s), {o.restartProbeLeft} of them not tolerated, {o.restartRefusals.length} refusal(s) tolerated in all; window {repr o.restartWindow} {o.restartMeasureWhy} (the tolerance must fire: probes refused > 0, all tolerated, none counted as a failure)"
  else match o.missingMaster, o.missingReplicaLater with
  | none, _ => some (unobservable "the final master's copy could not be read")
  | _, none => some (unobservable "the replica's copy could not be read")
  | some mm, some mr =>
    let errs := o.svc.errors + o.peer.errors
    if mm != 0 || mr != 0 then some s!"DATA: {mm} acknowledged write(s) missing on the final master, {mr} on the replica 120 s after the switch settled ({o.missingReplica} when it settled; see missing.txt); {errs} write error(s)"
    else if errs != 0 && !o.errorsAllowed && (o.errorBound.bind (·.violation o.svc o.peer)).isSome then
      let why := (o.errorBound.bind (·.violation o.svc o.peer)).getD ""
      some s!"WRITE ERRORS beyond the bound of the held commit: {why}; svc {o.svc.errors} {o.svc.errorKinds} by pod {o.svcByPod}, peer {o.peer.errors} {o.peer.errorKinds} by pod {o.peerByPod}"
    else if errs != 0 && !o.errorsAllowed && o.errorBound.isNone then some s!"WRITE ERRORS: {o.svc.errors} on the client path {o.svc.errorKinds} by pod {o.svcByPod}, {o.peer.errors} on the proxy path {o.peer.errorKinds} by pod {o.peerByPod} (a planned switch must only delay)"
    else if let some why := AbsentWindow.violation o.absent o.absentBoundMs
        (o.absentChecked && o.absentRequired) (o.absentChecked || o.absentPairingChecked) o.absentChecked
        (if o.absentChecked || o.absentPairingChecked then some writeWaitMs else none) then
      some s!"MASTER-ABSENT WINDOW: {why}: {absentSummary o.absent o.absentBoundMs} (a planned switch must leave the partition without a master for less than {boundLabel o.absentBoundMs} of the clients' W = {writeWaitMs / 1000} s, and every window must be closed by a confirmed V2 or rollback map, and stay below W itself, the abort/retry ones too)"
    else if !o.redundant then some "redundancy (master + active replica) was not restored within the bound"
    else o.latencyFail.map fun why => s!"CLIENT LATENCY: {why} (a planned operation: target 100 ms, ceiling 2 s)"

/-- `noreplyDeletes`: a third load deletes each key it stored with `noreply`
    (a client's fire-and-forget delete, as on pf-dev 2026-11-09). The master
    forwards those deletes to its replica: a forward that is never answered
    was counted as `proxy_write_failed` for that replica, which made it no
    successor for a cordon move and failed a handover's drain check. -/
private def switchRun (c : Ctx) (op : SwitchOp) (noreplyDeletes : Bool := false) (errorBound : Option ErrorBound := none)
    (absentChecked : Bool := true) (restartWindow : Option (IO.Ref RestartMeasure) := none)
    (cls : Option LatencyClass := none) (absentBound : Option Nat := none) :
    IO (Except String SwitchObs) := do
  match ← c.placement with
  | .error e => return .error e
  | .ok p =>
    -- each test starts from a healthy pair (the previous test may have left a
    -- replica on an older history): wait for it, else it is a precondition failure
    if !(← operatorSettled c) then
      return .error (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .error (notSetUp "the cluster did not start this test with a master and a replica on its history (left by the previous test?)")
    c.conditions [s!"scenario: {op.label} under a client-like load (4 x 200/s via the partition Service, 2 x 200/s via the all-pods Service; a new connection per request, closed loop)"]
    -- one writer pod per writer (4 client-path + 2 all-pods): no source address opens more than ~200 new connections/s
    match ← c.ensureLoadWriter 6 with
    | .error e => return .error (notSetUp e)
    | .ok () => pure ()
    -- the clients' Service selects the serving label the operator puts on
    if c.cfg.nodeReplacement then
      let labelled ← waitForCondition "every flared pod carries the serving label" 120 do
        match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"app=flare,cluster={c.cfg.name},flare.gree.net/serving=true", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => return ((o.trim.splitOn " ").filter (!·.isEmpty)).length == c.cfg.replicas * c.cfg.partitions
        | .error _ => return false
      if !labelled then return .error (notSetUp "the operator did not label every pod serving")
    -- the clients' all-pods Service (the chart's <cluster>-nodes-external):
    -- the writes that land on a non-master pod take the proxy path. A pod's
    -- own DNS name would keep sending to a pod the switch replaces.
    -- (S8 cuts the master from the replica on purpose: a write landing on the
    -- replica could not reach the master for that reason alone, so both loads
    -- go through the partition Service there)
    let peerHost := if op == .deleteMasterAbortRetry || op == .deleteMasterRollbackLoss || op == .deleteMasterLeaseTakeover || op == .rollingAbortRestart then svcHost c
      else s!"{c.cfg.name}-nodes-external.{c.cfg.«namespace»}.svc.cluster.local"
    -- steady-state control: the same writers on the same hosts for latencyControlSecs (120 s: longer than the server's 60 s TIME_WAIT, as long as the operation's load window) with no operation
    let control ← match ← c.latencyControl [("svc", svcHost c, 4, 200), ("peer", peerHost, 2, 200)] latencyControlSecs (spread := true) with
      | .error e => return .error (notSetUp s!"latency control: {e}")
      | .ok r => pure r
    if !(← c.startLoad "svc" (svcHost c) 4 200 (spread := true)) then return .error (notSetUp "the client-path load did not start")
    if !(← c.startLoad "peer" peerHost 2 200 (spread := true)) then return .error (notSetUp "the proxy-path load did not start")
    if noreplyDeletes then
      if !(← c.startLoad "nrdel" (svcHost c) 1 20 (noreplyDelete := true)) then
        return .error (notSetUp "the noreply-delete load did not start")
    let before := (← c.pods).getD []
    let netBefore ← c.snapTcpCounters (before.map (·.name)) 6
    let ctBefore ← c.conntrackSnap
    c.logEndpointSlices "before the operation"
    let opUids := fun (_ : Unit) => do
      match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.uid}"] with
      | .ok o => pure (some ((o.trim.splitOn " ").filter (!·.isEmpty)))
      | .error _ => pure none
    let opBefore ← opUids ()
    let (ips0, _) ← observe c 10 (pure false)
    let ns := c.cfg.«namespace»
    -- this scenario's operator lines start here, just before the operation, at nanosecond
    -- precision: the cases of a suite share one operator, and a window an earlier case held on
    -- purpose (K4, a fault-injection slug) is judged there, not here (full matrix 49815331911: K5
    -- failed on K4's 2210 ms window, its own was 206 ms). No window of an earlier case may still be
    -- open at the boundary (it would close inside this case).
    let runSince := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.%NZ"] }).stdout.trim
    match ← kubectl ["logs", "-l", s!"app={c.cfg.operatorName}", "-n", c.cfg.«namespace», "--tail=-1"] with
    | .ok before =>
      let open0 := (AbsentWindow.scan before).unclosed
      if !open0.isEmpty then
        return .error (notSetUp s!"a master-absent window of an earlier case is still open at this case's start: {open0}")
    | .error e => return .error (notSetUp s!"the operator log could not be read at this case's start ({e})")
    c.event s!"{op.label} starts (master {p.master.name} on {p.master.node})"
    let mut opOk := true
    let mut opDetail := ""
    -- S12: the old leader's own log (pod, `--timestamps`, whole log since the run began), read in full before its pod is deleted
    let mut oldLeader : Option (String × String) := none
    let mut drained : Option String := none
    let mut checkFail : Option String := none
    -- an abort whose operator refused V1' (terminating old master): the writers' bound is `abortNoV1Bound`
    let mut v1Refused := false
    match op with
    | .deleteMaster =>
      match ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
      | .ok _ => opDetail := "delete accepted"
      | .error e => opOk := false; opDetail := s!"delete failed: {e.take 200}"
    | .rollingRestart =>
      match ← kubectl ["rollout", "restart", s!"statefulset/{c.cfg.name}-nodes", "-n", ns] with
      | .ok _ => opDetail := "rollout restart accepted"
      | .error e => opOk := false; opDetail := s!"rollout restart failed: {e.take 200}"
    | .rollBoth =>
      let a ← kubectl ["rollout", "restart", s!"deployment/{c.cfg.operatorName}", "-n", ns]
      let b ← kubectl ["rollout", "restart", s!"statefulset/{c.cfg.name}-nodes", "-n", ns]
      match a, b with
      | .ok _, .ok _ => opDetail := "both rollout restarts accepted"
      | _, _ => opOk := false; opDetail := "a rollout restart failed"
    | .drainMaster =>
      let stem ← startDrain p.master.node 600
      let (_, _) ← observe c 660 (return (← drainResult stem).isSome)
      match ← drainResult stem with
      | some (rc, out) =>
        for l in out.splitOn "\n" do c.art "drain.txt" l
        opDetail := s!"drain rc={rc}"
        if rc != "0" then opOk := false
      | none => opOk := false; opDetail := "drain did not finish within 660 s"
      drained := some p.master.node
    | .helmUpgrade =>
      let stsField := fun (path : String) => do
        match ← kubectl ["get", "statefulset", s!"{c.cfg.name}-nodes", "-n", ns, "-o", s!"jsonpath=\{{path}}"] with
        | .ok o => pure o.trim
        | .error _ => pure ""
      let podRevs := fun (_ : Unit) => do
        match ← kubectl ["get", "pods", "-n", ns, "-l", s!"cluster={c.cfg.name}", "-o",
            "jsonpath={range .items[*]}{.metadata.name}|{.metadata.labels.controller-revision-hash}{\"\\n\"}{end}"] with
        | .ok o => pure ((o.splitOn "\n").filterMap fun l => match l.trim.splitOn "|" with
            | [n, r] => if n.isEmpty then none else some (n, r)
            | _ => none)
        | .error _ => pure []
      let s0 ← stsField ".spec.updateStrategy.type"
      let rev0 ← stsField ".status.updateRevision"
      c.event s!"before the upgrade: updateStrategy {s0}, update revision {rev0}, pods {← podRevs ()}"
      if s0 != "RollingUpdate" then
        checkFail := some s!"the release was not installed from the RollingUpdate chart (updateStrategy {s0})"
      let chart ← helmChartDir
      let t0 ← nowSec
      match ← helmCmd ["upgrade", helmRelease c.cfg, chart, "--namespace", ns, "--reuse-values",
          "--set", "cluster.podLabels.flare-e2e-upgrade=v2"] 300 with
      | .error e => opOk := false; opDetail := s!"helm upgrade failed: {e.take 300}"
      | .ok _ =>
        let _ ← waitForCondition "the StatefulSet has a new update revision" 60 do
          return (← stsField ".status.updateRevision") != rev0
        let s1 ← stsField ".spec.updateStrategy.type"
        let rev1 ← stsField ".status.updateRevision"
        c.event s!"helm upgrade done in {(← nowSec) - t0} s: updateStrategy {s0} -> {s1}, update revision {rev0} -> {rev1}"
        if s1 != "OnDelete" then
          checkFail := some s!"after the upgrade the StatefulSet's updateStrategy is {s1}, not OnDelete"
        if rev1 == rev0 || rev1.isEmpty then
          opOk := false; opDetail := s!"the upgrade made no new pod template revision ({rev0} -> {rev1})"
        else
          -- every pod on the new revision, Ready (the operator's rolling)
          let (_, all) ← observe c 900 (do
            let rs ← podRevs ()
            let ps := (← c.pods).getD []
            return rs.length == c.cfg.partitions * c.cfg.replicas && rs.all (·.2 == rev1)
              && ps.all (fun (r : PodRow) => r.ready && !r.deleting))
          c.event s!"every pod on {rev1} and Ready={all}: {← podRevs ()}"
          if !all then opOk := false; opDetail := s!"the pods did not all reach {rev1} within 900 s"
          else opDetail := s!"helm upgrade: {s0} -> {s1}; every pod replaced onto {rev1}"
          -- the switch order: who deleted each pod, and the master's handover first
          let lines := (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000).splitOn "\n"
          let order := lines.filter fun l => containsSubstr l "ROLLING: deleted" || containsSubstr l "HANDOVER p0 "
          for x in order do c.art "upgrade-order.txt" x
          c.event s!"switch order (operator): {(order.filter (containsSubstr · "ROLLING: deleted")).map fun l => ((l.splitOn "ROLLING: deleted ").getD 1 "").take 60}"
          let mut fails : List String := []
          for b in before do
            let delIdx := lines.findIdx? fun l => containsSubstr l s!"ROLLING: deleted {b.name} (uid {b.uid}"
            if delIdx.isNone then
              fails := fails ++ [s!"{b.name} (uid {b.uid}) was replaced without the operator's rolling delete (by the StatefulSet controller?)"]
            if b.name == p.master.name then
              let hIdx := lines.findIdx? fun l => containsSubstr l "HANDOVER p0 " && containsSubstr l p.master.name
              match hIdx, delIdx with
              | some h, some d => if h > d then fails := fails ++ [s!"the master {b.name} was deleted before its handover"]
              | none, _ => fails := fails ++ [s!"the master {b.name} was replaced without an ordered handover"]
              | _, none => pure ()
          if !fails.isEmpty then
            checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ String.intercalate "; " fails ++ " (see upgrade-order.txt)")
    | .cordonMaster | .cordonReplica =>
      let target := if op == SwitchOp.cordonMaster then p.master else p.replica
      match ← kubectl ["cordon", target.node] with
      | .error e => opOk := false; opDetail := s!"cordon failed: {e.take 200}"
      | .ok _ =>
        c.event s!"cordoned {target.node} ({target.name}); kubectl drain starts at once"
        let stem ← startDrain target.node 600
        let (_, _) ← observe c 660 (return (← drainResult stem).isSome)
        match ← drainResult stem with
        | some (rc, out) =>
          for l in out.splitOn "\n" do c.art "drain.txt" l
          opDetail := s!"drain rc={rc}"
          if rc != "0" then opOk := false
        | none => opOk := false; opDetail := "drain did not finish within 660 s"
        drained := some target.node
        -- the move released the pod, and every eviction before that was held
        let lines := (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000).splitOn "\n"
        for x in lines.filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "NODE GUARD") do c.art "cordon-move.txt" x
        -- a reseed move goes unserved -> reseeding (the operator deletes the
        -- pod itself, after its claim) and is never `released`
        let rel := lines.findIdx? fun l => containsSubstr l s!"NODE MOVE {target.name}@" && (containsSubstr l "-> released" || containsSubstr l "-> reseeding")
        let heldIdx := lines.findIdx? fun l =>
          (containsSubstr l "NODE GUARD: HELD" || containsSubstr l "NODE GUARD: REFUSED") && containsSubstr l s!" {target.name}"
        c.event s!"move released at operator log line {rel}; first held/refused eviction at {heldIdx}"
        match rel, heldIdx with
        | none, _ => checkFail := some s!"no release of {target.name} by the cordon move was logged (see cordon-move.txt)"
        | some _, none => checkFail := some s!"no eviction of {target.name} was held before its release: the drain was not gated (see cordon-move.txt)"
        | some r, some h => if h > r then checkFail := some s!"the first held eviction of {target.name} came after its release (see cordon-move.txt)"
    | .deleteMasterSaveFail =>
      let opNames ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => pure (some ((o.trim.splitOn " ").filter (!·.isEmpty)))
        | .error _ => pure none
      match opNames with
      | some [opPod] =>
        match ← kubectl ["exec", opPod, "-n", ns, "--", "touch", saveFailFile] with
        | .error e => opOk := false; opDetail := s!"could not arm the save failure in {opPod}: {e.take 200}"
        | .ok _ =>
          c.event s!"handover ledger saves fail in {opPod} ({saveFailFile})"
          match ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
          | .error e => opOk := false; opDetail := s!"delete failed: {e.take 200}"
          | .ok _ =>
            -- the operator asks for the demote map and cannot save its phase
            let refused ← waitForCondition "the operator refused a handover map it could not save" 90 do
              return containsSubstr (← kubectlLogs opPod ns 2000) "is NOT committed this tick"
            let logs ← kubectlLogs opPod ns 5000
            for l in (logs.splitOn "\n").filter (fun l => containsSubstr l "HANDOVER") do c.art "operator-before-restart.txt" l
            if !refused then
              opOk := false; opDetail := "delete accepted, but the operator never asked for a handover map (no save was refused within 90 s)"
            else
              if containsSubstr logs "map committed as" then
                checkFail := some s!"the operator {opPod} committed a handover map although its phase could not be saved (see operator-before-restart.txt)"
              c.event s!"save refused, no map committed={!containsSubstr logs "map committed as"}; restarting the operator"
              match ← kubectl ["delete", "pod", opPod, "-n", ns, "--wait=false"] with
              | .ok _ => opDetail := "delete accepted; the save was refused; operator pod deleted"
              | .error e => opOk := false; opDetail := s!"the operator pod could not be deleted: {e.take 200}"
      | other => opOk := false; opDetail := s!"expected exactly one operator pod, saw {other}"
    | .deleteMasterObserveFail =>
      let opNames ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => pure (some ((o.trim.splitOn " ").filter (!·.isEmpty)))
        | .error _ => pure none
      match opNames with
      | some [opPod] =>
        match ← kubectl ["exec", opPod, "-n", ns, "--", "touch", podsFailFile] with
        | .error e => opOk := false; opDetail := s!"could not arm the pods-read failure in {opPod}: {e.take 200}"
        | .ok _ =>
          c.event s!"the handover step's pod reads fail in {opPod} ({podsFailFile})"
          -- a pass that checked the seam before the touch may still list the
          -- pods after the delete (48557377221: it saw the Terminating master
          -- and handed over); delete only once a pass logged the seam
          let engaged ← waitForCondition "the handover step logged its failed pod read" 60 do
            return containsSubstr (← kubectlLogs opPod ns 200) "pods unreadable (TEST SEAM"
          if !engaged then
            discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
            opOk := false; opDetail := "the handover step never logged the failed pod read (the seam did not engage)"
          else
            match ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
            | .error e =>
              discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
              opOk := false; opDetail := s!"delete failed: {e.take 200}"
            | .ok _ =>
              -- held while the handover cannot observe: the FSM sees the
              -- Terminating master and must leave it
              let deferred ← waitForCondition "the drain leaves the Terminating master the handover step did not observe" 60 do
                return containsSubstr (← kubectlLogs opPod ns 3000) "were not observed by this pass's handover step"
              IO.sleep 20000
              let held ← kubectlLogs opPod ns 5000
              for l in (held.splitOn "\n").filter (fun l => containsSubstr l "HANDOVER" || containsSubstr l "graceful drain" || containsSubstr l "PROMOTION committed") do
                c.art "operator-while-unobserved.txt" l
              let oneMapDrain := containsSubstr held "graceful drain: demoting Terminating"
              let promoted := containsSubstr held "PROMOTION committed"
              c.event s!"while unobserved: deferral logged={deferred}, one-map drain={oneMapDrain}, promotion committed={promoted}; reads restored"
              discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
              if !deferred then
                opOk := false; opDetail := "the operator never logged deferring the unobserved Terminating master (the seam may not have engaged)"
              else
                if oneMapDrain || promoted then
                  checkFail := some s!"while the handover step could not observe, the one-map drain={oneMapDrain} / a promotion={promoted} took the master (see operator-while-unobserved.txt)"
                let done ← waitForCondition "the ordered handover completes once the pods are readable" 180 do
                  return containsSubstr (← kubectlLogs opPod ns 20000) "HANDOVER p0 done"
                opDetail := s!"delete accepted; held while unobserved; handover done after reads restored={done}"
                if !done then
                  checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "no handover completed after the pods became readable")
      | other => opOk := false; opDetail := s!"expected exactly one operator pod, saw {other}"
    | .deleteMasterAbortRetry | .deleteMasterRollbackLoss =>
      let opLogs := fun (_ : Unit) => kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000
      -- S8b: the operator's pass ends once, right after the rollback map is published
      if op == .deleteMasterRollbackLoss then
        match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => for opPod in (o.trim.splitOn " ").filter (!·.isEmpty) do
            discard <| kubectl ["exec", opPod, "-n", ns, "--", "touch", rbExitFile]
        | .error _ => pure ()
      let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
      match ← installCuts rules with
      | .error (why, part) => removeCuts part; opOk := false; opDetail := s!"could not cut master <-> replica: {why}"
      | .ok installed =>
        c.event s!"cut {p.master.ip} <-> {p.replica.ip}; deleting the master {p.master.name}"
        let tCut ← IO.monoMsNow
        -- S8b runs with the node guard (see `cfg` below): the first graceful delete of the master is REFUSED as a handover
        -- request, so the old master's pod is not terminating while the handover aborts on Th and V1' goes back to it. Since
        -- d32a0896 (decisions/ABORT-NO-V1-WINDOW-2026-12-14) a deleted old master gets no V1', so the seam after V1' can only
        -- be reached this way. The delete is repeated below once the retried handover is done.
        let guarded := op == .deleteMasterRollbackLoss
        let delRaw ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"]
        let delRes : Except String String := match delRaw with
          | .error e => if guarded && containsSubstr e "handing the partition over" then .ok "" else .error e
          | .ok o => .ok o
        match delRes with
        | .error e => removeCuts installed; opOk := false; opDetail := s!"delete failed: {e.take 200}"
        | .ok _ =>
          -- the abort must be the one under test: V1 sent, the drain to the
          -- cut successor not clean within Th, then the rollback map V1′
          -- committed — and applied by BOTH pods before the cut is healed
          -- (review of 4bdc83b: any "-> aborted" could be a pre-V1 abort, and
          -- the phase line comes before V1′ is even committed)
          let rollbackVersion := fun (l : String) =>
            ((l.splitOn "aborted map committed as v").drop 1).head?.bind fun rest =>
              (rest.takeWhile Char.isDigit).toNat?
          -- S8 deletes the old master's pod: since d32a0896 it ends as the terminating case (no V1'), before it with V1'
          -- committed. Either is accepted; which one happened is read from the operator's log and decides the error bound.
          let eitherAbort := op == .deleteMasterAbortRetry
          let refusedV1 := fun (l : String) => containsSubstr l "is TERMINATING: no rollback map V1'"
          let aborted ← waitForCondition "the first handover aborted from draining on Th, and its rollback map was committed or refused to the terminating old master" 90 (pollMs := 1000) do
            let l ← opLogs ()
            return containsSubstr l "demoting map committed as v" && containsSubstr l "draining -> aborted"
              && containsSubstr l "not drained within"
              && (if eitherAbort then (refusedV1 l || (rollbackVersion l).isSome) else (rollbackVersion l).isSome)
          let vBack := rollbackVersion (← opLogs ())
          let noV1 := eitherAbort && vBack.isNone
          v1Refused := noV1
          let applied ← if noV1 then pure true else match vBack with
            | none => pure false
            | some v => waitForCondition s!"the rollback map v{v} is applied by the old master and the successor" 60 do
                let ver := fun (ip : String) => do
                  return ((← c.stats ip).bind (statOf · "node_map_version")).bind (·.toNat?)
                let a ← ver p.master.ip
                let b ← ver p.replica.ip
                return a.any (· >= v) && b.any (· >= v)
          -- the cut is the length of the master-absent window the writers see: with the old master's pod terminating no V1' goes
          -- back to it and the partition gets a master again only once the cut is gone and a new handover has drained (49157361011:
          -- the cut stayed 33 s and the window was 37 s). It is held only until the abort on Th is seen (polled every second).
          let tAborted ← IO.monoMsNow
          removeCuts installed
          let tHealed ← IO.monoMsNow
          -- how many drains ran into Th while the cut was held (more than one: the harness saw the first abort late, and the
          -- operator handed over again under the same cut)
          let abortsUnderCut := ((← opLogs ()).splitOn "not drained within").length - 1
          c.event s!"{abortsUnderCut} drain(s) ran into Th while the cut was held; first handover aborted on Th={aborted} {(tAborted - tCut) / 1000} s after the cut; rollback map {vBack} applied by both={applied}; cut removed ({(tHealed - tCut) / 1000} s after it was installed; the master-absent window cannot be shorter than that cut plus a new handover)"
          if !aborted || !applied then
            opOk := false; opDetail := s!"the forced abort was not produced as intended (aborted from draining on Th={aborted}, rollback v{vBack} applied by both={applied})"
          else
            -- the new handover's lines (a window's `fresh window under generation`, the legacy sequence's `new ordered handover,
            -- attempt 2 of` after the refusal, `(attempt 2 of` after a rolled-back abort) and its `HANDOVER p0 done` AFTER the last
            -- abort. 49157361011 S8: the operator printed `(new ordered handover, attempt 2 of 3)`, the harness looked for `(attempt 2 of`
            -- and waited 180 s for a handover that had completed; and the `&&` sat inside the last `else`, so a completed handover
            -- was required only there.
            let retried ← waitForCondition (if noV1 then "the handover is made again (a fresh window or attempt 2) and completes" else "the handover is retried (attempt 2) and completes") (if noV1 then 180 else 120) do
              let l ← opLogs ()
              let afterAbort := ((l.splitOn "not drained within").getLast?).getD ""
              let again :=
                if noV1 then containsSubstr l "fresh window under generation" || containsSubstr l "(new ordered handover, attempt 2 of" || containsSubstr l "(attempt 2 of"
                else containsSubstr l "(attempt 2 of"
              return again && containsSubstr afterAbort "HANDOVER p0 done"
            -- the guard allows the old master's delete only once its handover is done: repeat it until accepted
            if guarded && retried then
              let mut accepted := false
              let mut tries := 0
              while !accepted && tries < 60 do
                match ← kubectlLong 60 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
                | .ok _ => accepted := true
                | .error _ => IO.sleep 3000; tries := tries + 1
              if !accepted then
                opOk := false; opDetail := "the old master's delete was never allowed after the retried handover completed"
            let l ← opLogs ()
            for x in (l.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "graceful drain") do c.art "operator-handover.txt" x
            if noV1 && containsSubstr l "aborted map committed as v" then
              checkFail := some "a rollback map V1' was committed in a window whose old master's pod was deleted"
            if containsSubstr l s!"graceful drain: demoting Terminating node(s) to live proxy + promoting replacement(s): [{p.master.name}" then
              checkFail := some "the one-map drain took the master while its handover could still be retried (see operator-handover.txt)"
            if !retried then
              checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "no retry (attempt 2) completed the handover within 120 s after the abort (see operator-handover.txt)")
            opDetail := s!"delete accepted; first handover aborted; retry completed={retried}"
            if op == .deleteMasterRollbackLoss then
              -- the pass that published V1′ ended; the resuming pass closed the window, once
              let closes := (l.splitOn "\n").filter fun x =>
                containsSubstr x "master-absent window closes: rollback published and confirmed"
              let resumed := closes.filter (containsSubstr · "(resumed")
              if !containsSubstr l "TEST SEAM: pass ended after the rollback map was published" then
                opOk := false; opDetail := "the test seam never ended a pass after the rollback map was published (it may not have engaged)"
              else if closes.length != 1 || resumed.length != 1 then
                checkFail := some s!"the interrupted rollback window must be closed exactly once, by the resuming pass: {closes.length} rollback close line(s), {resumed.length} resumed ({closes.take 3})"
    | .rollingAbortRestart =>
      -- The rolling plans the old master's handover only after the old replica is replaced and rebuilt, and that replica is
      -- a new pod with a new address: a cut installed now could not hold. The handover step is held with the pods-read seam
      -- from the start, the cut goes onto the new replica once the rolling has planned the handover, and the seam is
      -- released under the cut: the handover then drains into Th, aborts and rolls back (the old master's pod is not
      -- Terminating, so V1' is committed).
      let opNames ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => pure (some ((o.trim.splitOn " ").filter (!·.isEmpty)))
        | .error _ => pure none
      match opNames with
      | some [opPod] =>
        let opLogs := fun (_ : Unit) => kubectlLogs opPod ns 30000
        let rollbackVersion := fun (l : String) =>
          ((l.splitOn "aborted map committed as v").drop 1).head?.bind fun rest =>
            (rest.takeWhile Char.isDigit).toNat?
        match ← kubectl ["exec", opPod, "-n", ns, "--", "touch", podsFailFile] with
        | .error e => opOk := false; opDetail := s!"could not hold the handover step in {opPod}: {e.take 200}"
        | .ok _ =>
          match ← kubectl ["rollout", "restart", s!"statefulset/{c.cfg.name}-nodes", "-n", ns] with
          | .error e =>
            discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
            opOk := false; opDetail := s!"rollout restart failed: {e.take 200}"
          | .ok _ =>
            let planned ← waitForCondition s!"the rolling planned the handover of the old master {p.master.name} (the replica is replaced and rebuilt)" 900 (pollMs := 2000) do
              -- the decision's label is logged as `ROLLING: waiting (master <pod> is handed over first ...)`
              return containsSubstr (← opLogs ()) s!"ROLLING: waiting (master {p.master.name} is handed over first"
            let newReplica := ((← c.pods).getD []).find? fun (r : PodRow) => r.name != p.master.name && !r.deleting && r.ready
            match planned, newReplica with
            | false, _ =>
              discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
              opOk := false; opDetail := "the rolling never planned the old master's handover within 900 s (the replica was not replaced and rebuilt?)"
            | true, none =>
              discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
              opOk := false; opDetail := "the rolling planned the handover but no Ready replica pod was found to cut"
            | true, some rep =>
              match ← installCuts (podCutRules (← kindNodes) p.master.ip rep.ip) with
              | .error (why, part) =>
                removeCuts part
                discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
                opOk := false; opDetail := s!"could not cut master <-> new replica: {why}"
              | .ok installed =>
                let rules := installed
                c.event s!"rolling planned the handover of {p.master.name}; cut {p.master.ip} <-> {rep.ip} ({rep.name}); releasing the handover step"
                discard <| kubectl ["exec", opPod, "-n", ns, "--", "rm", "-f", podsFailFile]
                -- the abort under test: V1 sent, drain not clean within Th, rollback map V1' committed
                let aborted ← waitForCondition "the rolling's handover aborted from draining on Th and its rollback map was committed" 150 (pollMs := 500) do
                  let l ← opLogs ()
                  return containsSubstr l "demoting map committed as v" && containsSubstr l "draining -> aborted"
                    && containsSubstr l "not drained within" && (rollbackVersion l).isSome
                let vBack := rollbackVersion (← opLogs ())
                -- V1' applied by both pods before the operator goes (it would leave the demoting map in force otherwise); the
                -- retry of the old process is due 5 s after the abort, so this is polled fast
                let applied ← match vBack with
                  | none => pure false
                  | some v => waitForCondition s!"the rollback map v{v} is applied by the old master and the replica" 30 (pollMs := 300) do
                      let ver := fun (ip : String) => do
                        return ((← c.stats ip).bind (statOf · "node_map_version")).bind (·.toNat?)
                      let a ← ver p.master.ip
                      let b ← ver rep.ip
                      return a.any (· >= v) && b.any (· >= v)
                let lOld ← opLogs ()
                for x in (lOld.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "ROLLING") do c.art "operator-old-leader.txt" x
                let retriedBefore := containsSubstr lOld "(attempt 2 of"
                c.event s!"handover aborted on Th={aborted}; rollback map {vBack} applied by both={applied}; the old process had retried already={retriedBefore}; deleting the operator pod {opPod}"
                if !aborted || !applied || retriedBefore then
                  removeCuts rules
                  opOk := false
                  opDetail := s!"the abort was not produced as intended (aborted from draining on Th={aborted}, rollback v{vBack} applied by both={applied}, retried by the old process before the restart={retriedBefore})"
                else
                  -- the old leader's windows (V1 .. V1', the rollback closed by it) are in its log alone and the pod's log goes with
                  -- the pod: read it whole (`--tail=-1`, no line limit, from the run's start) with timestamps before the delete
                  let oldFull ← kubectl ["logs", opPod, "-n", ns, "--timestamps", "--since-time", (runSince.take 19) ++ "Z", "--tail=-1"]
                  match oldFull with
                  | .ok o => oldLeader := some (opPod, AbsentWindow.linesSince runSince o)
                  | .error _ => pure ()
                  -- the plan lives in the process: the old operator goes at once, the cut stays until the new one leads
                  match ← (if oldLeader.isNone then pure (.error "the old leader's log could not be read before the delete" : Except String String)
                           else kubectlLong 60 ["delete", "pod", opPod, "-n", ns, "--force", "--grace-period=0", "--wait=false"]) with
                  | .error e => removeCuts rules; opOk := false; opDetail := s!"the operator pod could not be deleted: {e.take 200}"
                  | .ok _ =>
                    let newOp := fun (_ : Unit) => do
                      match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
                      | .ok o => pure (((o.trim.splitOn " ").filter (!·.isEmpty)).find? (· != opPod))
                      | .error _ => pure none
                    let leads ← waitForCondition "the new operator is the leader" 300 (pollMs := 2000) do
                      match ← newOp () with
                      | some n => return containsSubstr (← kubectlLogs n ns 30000) "entering leader mode"
                      | none => return false
                    let tLead ← IO.monoMsNow
                    removeCuts rules
                    c.event s!"new operator leads={leads}; cut removed"
                    match ← newOp () with
                    | none => opOk := false; opDetail := "no new operator pod was found"
                    | some nOp =>
                      if !leads then
                        opOk := false; opDetail := "the new operator never became the leader within 300 s"
                      else
                        let closeKey := "HANDOVER p0 closed: the aborted handover of"
                        let closed ← waitForCondition "the new leader closes the orphaned aborted entry (is not retried)" 180 (pollMs := 2000) do
                          let l ← kubectlLogs nOp ns 30000
                          return containsSubstr l closeKey && containsSubstr l "is not retried"
                        let lNew ← kubectlLogs nOp ns 30000
                        let closeLine := ((lNew.splitOn "\n").find? fun x => containsSubstr x closeKey).getD ""
                        c.event s!"orphaned entry closed={closed}: {closeLine.take 400}"
                        -- the rolling must go on: the master handed over by a LATER handover, then replaced. The deadline is the
                        -- stall's: planning needs two stable passes and the handover about 10 s, so 600 s from the cut's removal
                        -- is far beyond a rolling that runs (a stalled one waits for ever: busy ledger, never stable)
                        let done ← waitForCondition s!"the rolling goes on: a later handover of {p.master.name} completes (deadline 600 s from the cut's removal)" 600 (pollMs := 3000) do
                          let l ← kubectlLogs nOp ns 30000
                          let afterClose := ((l.splitOn closeKey).drop 1).headD ""
                          return containsSubstr afterClose "HANDOVER p0 done"
                        let lAll ← kubectlLogs nOp ns 30000
                        let tDone ← IO.monoMsNow
                        for x in (lAll.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "ROLLING") do c.art "operator-new-leader.txt" x
                        c.event s!"later handover done={done} ({(tDone - tLead) / 1000} s after the new operator led)"
                        if !closed then
                          checkFail := some s!"the new leader never logged the close of the orphaned aborted entry ('{closeKey} ... is not retried') within 180 s: the rolling stalls (see operator-new-leader.txt)"
                        else if !containsSubstr closeLine "(attempt 1:" then
                          checkFail := some s!"the closed entry is not the first attempt's (the old process retried before it went): {closeLine.take 300}"
                        if !done then
                          checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "no later handover of the master completed within 600 s after the cut was removed (the rolling is stalled)")
                        opDetail := s!"rolling planned the handover; aborted on Th and rolled back; operator restarted under the cut; orphaned entry closed={closed}; later handover done={done}"
      | other => opOk := false; opDetail := s!"expected exactly one operator pod, saw {other}"
    | .deleteMasterLeaseTakeover =>
      let opPodOf := fun (_ : Unit) => do
        match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .ok o => pure ((o.trim.splitOn " ").filter (!·.isEmpty))
        | .error _ => pure []
      let restartsOf := fun (pod : String) => do
        match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.status.containerStatuses[?(@.name==\"flare-operator\")].restartCount}"] with
        | .ok o => pure o.trim.toNat?
        | .error _ => pure none
      let leaseName := s!"{c.cfg.name}-operator-lease"
      match ← opPodOf () with
      | [opPod] =>
        let r0 := (← restartsOf opPod).getD 0
        let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
        match ← installCuts rules with
        | .error (why, part) => removeCuts part; opOk := false; opDetail := s!"could not cut master <-> replica: {why}"
        | .ok installed =>
          c.event s!"cut {p.master.ip} <-> {p.replica.ip}; deleting the master {p.master.name}"
          match ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
          | .error e => removeCuts installed; opOk := false; opDetail := s!"delete failed: {e.take 200}"
          | .ok _ =>
            -- the handover is in its fast loop once V1 is committed (the cut
            -- keeps it draining until Th)
            let demoted ← waitForCondition "the demoting map is committed (the fast loop runs)" 60 do
              return containsSubstr (← kubectlLogs opPod ns 5000) "demoting map committed as v"
            let patch := "{\"spec\":{\"holderIdentity\":\"e2e-foreign-holder\",\"leaseDurationSeconds\":600,\"renewTime\":\"2999-01-01T00:00:00.000000Z\"}}"
            let took ← if demoted then pure ((← kubectlPatch "lease" leaseName ns patch) matches .ok _) else pure false
            c.event s!"handover demoted={demoted}; lease taken by another identity={took}"
            -- the process must notice and exit (the kubelet restarts it)
            let exited ← if took then waitForCondition "the operator exits on the lost lease" 90 do
                return ((← restartsOf opPod).getD 0) > r0
              else pure false
            let prev ← match ← kubectl ["logs", opPod, "-n", ns, "-c", "flare-operator", "--previous", "--tail=20000"] with
              | .ok o => pure o
              | .error _ => pure ""
            for x in (prev.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "PASS STOPPED" || containsSubstr x "LEASE" || containsSubstr x "ROLLING" || containsSubstr x "committed as" || containsSubstr x "graceful drain") do
              c.art "operator-before-takeover.txt" x
            -- authority back (this harness runs one operator replica): the
            -- restarted process waits on the foreign holder until it is gone
            discard <| kubectl ["delete", "lease", leaseName, "-n", ns]
            removeCuts installed
            c.event s!"operator exited={exited}; lease deleted; cut removed"
            if !demoted || !took || !exited then
              opOk := false; opDetail := s!"the takeover was not produced as intended (demoted={demoted}, lease taken={took}, operator exited={exited})"
            else
              -- in the process that lost the lease: from the first report of
              -- the lost authority on, nothing more is decided or sent before
              -- it exits. Which part notices first is timing (47289191648 saw
              -- each of them): the handover's fast loop (a failed renewal,
              -- then PASS STOPPED), the handover's lease fence (the map is
              -- held for retry) or the lease keeper (LOST LEASE: it exits).
              let markers := ["HANDOVER: the lease could not be renewed", "LEASE FENCE (handover)", "LOST LEASE"]
              let found := markers.filterMap fun m =>
                match prev.splitOn m with
                | b :: _ :: _ => some (b.length, m)
                | _ => none
              let first := found.foldl (fun acc x => match acc with
                | some a => if x.1 < a.1 then some x else some a
                | none => some x) none
              match first with
              | none => checkFail := some "the old leader never reported the lost lease (fast loop, lease fence or lease keeper; see operator-before-takeover.txt)"
              | some (pos, m) =>
                let t := prev.drop (pos + m.length)
                let after := if m == "LOST LEASE" then t else (t.splitOn "LOST LEASE").head!
                let acted := ["map committed as", "ROLLING: deleted", "graceful drain:", "), broadcasting"].filter (containsSubstr after ·)
                if m == "HANDOVER: the lease could not be renewed" && !containsSubstr after "PASS STOPPED" then
                  checkFail := some "after the failed renewal the pass did not report that it stopped (see operator-before-takeover.txt)"
                else if !acted.isEmpty then
                  checkFail := some s!"after '{m}' the old leader still acted: {acted} (see operator-before-takeover.txt)"
              let done ← waitForCondition "the next leader finishes the handover from its ledger" 240 do
                return containsSubstr (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000) "HANDOVER p0 done"
              let l ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000
              for x in (l.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "graceful drain" || containsSubstr x "ledger restored") do c.art "operator-handover.txt" x
              -- observed, not reconstructed (the diagnostics keep only a tail of
              -- the operator log: 48948502130 / 48948507001 showed no HANDOVER
              -- line of the takeover): both leaders' whole logs are saved and
              -- the takeover's lines are printed whatever the result, with
              -- the new leader's timestamps
              let lNew ← match ← kubectl ["logs", opPod, "-n", ns, "-c", "flare-operator", "--timestamps", "--tail=-1"] with
                | .ok o => pure o
                | .error _ => pure ""
              let prevAll ← match ← kubectl ["logs", opPod, "-n", ns, "-c", "flare-operator", "--previous", "--timestamps", "--tail=-1"] with
                | .ok o => pure o
                | .error _ => pure ""
              c.art "operator-old-leader-full.txt" prevAll
              c.art "operator-new-leader-full.txt" lNew
              let keys := ["handover", "takeover", "ledger", "lease", "r3", "promotion", "failover", "last resort", "withheld", "went away", "halted", "critical", "map committed", "refused", "window"]
              let seenNew := (lNew.splitOn "\n").filter fun x => keys.any fun k => containsSubstr x.toLower k
              c.art "operator-new-leader-lines.txt" ("\n".intercalate seenNew)
              if seenNew.isEmpty then c.art "operator-handover.txt" "(the new leader's log has no handover / takeover / lease / R3 / promotion line)"
              if !done || checkFail.isSome then
                c.event s!"the next leader's log: {(lNew.splitOn "\n").length} line(s), {seenNew.length} takeover / handover / lease / R3 / promotion line(s); the old leader's log: {(prevAll.splitOn "\n").length} line(s)"
                let seenOld := (prevAll.splitOn "\n").filter fun x => keys.any fun k => containsSubstr x.toLower k
                for x in seenOld.drop (seenOld.length - (min seenOld.length 120)) do c.event s!"old leader: {x.take 600}"
                for x in seenNew.take 300 do c.event s!"new leader: {x.take 600}"
                if seenNew.length > 300 then
                  c.event s!"new leader: ... {seenNew.length - 300} more line(s) in operator-new-leader-lines.txt; the last 100:"
                  for x in (seenNew.drop (seenNew.length - 100)) do c.event s!"new leader: {x.take 600}"
              if !done then
                checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "the next leader did not finish the handover within 240 s (see operator-handover.txt)")
              opDetail := s!"delete accepted; lease taken mid-handover; old leader stopped and exited; handover finished by the next leader={done}"
      | other => opOk := false; opDetail := s!"expected exactly one operator pod, saw {other}"
    c.event s!"operation: ok={opOk} {opDetail}"
    if opOk && (op == .rollingRestart || op == .rollBoth || op == .rollingAbortRestart) then
      let ok ← kubectlRolloutStatus s!"statefulset/{c.cfg.name}-nodes" ns 900
      if !ok then opOk := false; opDetail := opDetail ++ "; statefulset rollout did not complete within 900 s"
      c.event s!"statefulset rollout complete={ok}"
    if opOk && op == .rollBoth then
      let ok ← kubectlRolloutStatus s!"deployment/{c.cfg.operatorName}" ns 600
      let opAfter ← opUids ()
      let replaced := match opBefore, opAfter with
        | some b, some a => !b.isEmpty && !a.isEmpty && b.all (fun u => !a.contains u)
        | _, _ => false
      c.event s!"operator rollout complete={ok}, operator pods replaced={replaced} ({opBefore} -> {opAfter})"
      if !ok then opOk := false; opDetail := opDetail ++ "; operator rollout did not complete within 600 s"
      if !replaced then opOk := false; opDetail := opDetail ++ s!"; operator pods not replaced ({opBefore} -> {opAfter})"
    -- PVC on local-path storage: the volume is pinned to the drained node, so
    -- its pod can only come back there. Check that the drain emptied the node
    -- now, then uncordon so the replacement can schedule and resync (CI
    -- 40811206461: the pod sat Pending 10 min and the check could never pass)
    let mut offAtDrain : Option Bool := none
    if op == .drainMaster && c.cfg.usePvc && c.cfg.storageClass.isNone then
      let now := (← c.pods).getD []
      let off := !(now.any fun (a : PodRow) => some a.node == drained && !a.deleting)
      offAtDrain := some off
      c.event s!"pvc: no flared pod running on {drained} after the drain={off}; uncordoning so the pinned volume's pod can return"
      if let some n := drained then uncordon n
    let (ips1, red) ← observe c 600 (redundant c (if offAtDrain.isSome then none else drained))
    c.event s!"redundancy restored={red}"
    -- redundancy can be reported before the recreated pod is Ready (with
    -- more than two copies through a remaining replica, and also with two);
    -- wait for every pod to be Ready too (42159308670 / 42159654121 sampled it
    -- Pending, 48086674795 a two-copy reseed not yet Ready: 'no pod moved')
    if c.cfg.replicas >= 2 then
      let allReady ← waitForCondition s!"all {c.cfg.replicas} flared pods Ready (the recreated one rebuilt)" 300 do
        let ps := (← c.pods).getD []
        return ps.length == c.cfg.replicas && ps.all fun (r : PodRow) => r.ready && !r.deleting
      c.event s!"all pods Ready={allReady}"
    -- did pods move
    let after := (← c.pods).getD []
    -- replaced = a new incarnation (another UID) that is Ready; a Pending or
    -- missing replacement has not moved
    let uidChanged := fun (n : String) => match before.find? (·.name == n), after.find? (·.name == n) with
      | some b, some a => b.uid != a.uid && a.ready && !a.deleting
      | _, _ => false
    let (moved, movedDetail) := match op with
      | .deleteMaster | .deleteMasterSaveFail | .deleteMasterAbortRetry | .deleteMasterRollbackLoss | .deleteMasterLeaseTakeover | .deleteMasterObserveFail => (uidChanged p.master.name, s!"master pod {p.master.name} replaced={uidChanged p.master.name}")
      | .rollingRestart | .rollBoth | .rollingAbortRestart | .helmUpgrade =>
        let all := before.all fun (b : PodRow) => uidChanged b.name
        (all, s!"every pod replaced={all} ({before.map fun (b : PodRow) => (b.name, uidChanged b.name)})")
      | .cordonMaster | .cordonReplica =>
        let target := if op == SwitchOp.cordonMaster then p.master else p.replica
        let off := !(after.any fun (a : PodRow) => some a.node == drained)
        (off && uidChanged target.name, s!"no flared pod left on {drained}={off}, {target.name} recreated elsewhere={uidChanged target.name}")
      | .drainMaster =>
        match offAtDrain with
        | some off =>
          (off && uidChanged p.master.name, s!"pvc: no flared pod left on {drained} after the drain={off}, master pod RECREATED on its pinned node after uncordon={uidChanged p.master.name} (local-path: a recreation, NOT a relocation to another node; cordon-move acceptance needs migratable storage)")
        | none =>
          let off := !(after.any fun (a : PodRow) => some a.node == drained)
          (off && uidChanged p.master.name, s!"no flared pod left on {drained}={off}, master pod replaced={uidChanged p.master.name}")
    c.event s!"moved={moved}: {movedDetail}"
    let (ips2, _) ← observe c 10 (pure false)
    if let some n := drained then uncordon n
    c.reportTcpCounters "operation" netBefore (← c.snapTcpCounters (((← c.pods).getD []).map (·.name)) 6)
    c.reportConntrack "operation" ctBefore (← c.conntrackSnap)
    c.logEndpointSlices "after the operation"
    let svc? ← c.stopLoad "svc" 4 true
    let peer? ← c.stopLoad "peer" 2 true
    let (some svcRes, some peerRes) := (svc?, peer?)
      | return .error (unobservable "a load log could not be read or failed its integrity check (never counted as 'no error')")
    if noreplyDeletes then
      -- the deletes happened (each follows a STORED set), and the final
      -- master counted none of its forwards to the replica as failed
      let nr? ← c.stopLoad "nrdel" 1
      let sent := (nr?.map fun r => (r.recs.filter (·.ack)).length).getD 0
      let newM0 := (← c.roles).bind (·.1)
      let mIp := (((← c.pods).getD []).find? (fun (r : PodRow) => some r.name == newM0)).map (·.ip)
      let st ← match mIp with
        | some ip => c.stats ip
        | none => pure none
      let failed := st.bind (statOf · "proxy_write_failed")
      c.event s!"noreply deletes sent: {sent}; the final master {newM0} proxy_write_failed={failed}"
      if sent == 0 then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "the noreply-delete load sent no delete")
      else if failed != some "0" then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"the final master counted proxy_write_failed={failed} (noreply forwards counted as failed?)")
    let ips := ips0 ++ ips1 ++ ips2
    -- the master-absent window of each handover, from the operators' logs
    -- `--since-time` is whole seconds at the API: the lines are cut at `runSince` itself
    -- S12 replaces the operator mid-scenario: the old leader's log (read whole before its delete) comes first, then the
    -- log of the pods that are not it; `AbsentWindow.scan` pairs an open of the first with its close in the second
    let opLog ← match oldLeader with
      | some (oldPod, oldLog) =>
        match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
        | .error e => return .error s!"unmeasured: the operator pods could not be listed ({e})"
        | .ok names =>
          let mut acc := oldLog
          for n in (names.trim.splitOn " ").filter (fun n => !n.isEmpty && n != oldPod) do
            match ← kubectl ["logs", n, "-n", c.cfg.«namespace», "--timestamps", "--since-time", (runSince.take 19) ++ "Z", "--tail=-1"] with
            | .ok o => acc := acc ++ "\n" ++ AbsentWindow.linesSince runSince o
            | .error e => return .error s!"unmeasured: the operator log of {n} since {runSince} could not be read ({e})"
          pure acc
      | none =>
        match ← kubectl ["logs", "-l", s!"app={c.cfg.operatorName}", "-n", c.cfg.«namespace», "--timestamps",
            "--since-time", (runSince.take 19) ++ "Z", "--tail=-1"] with
        | .ok o => pure (AbsentWindow.linesSince runSince o)
        | .error e => return .error s!"unmeasured: the operator log since {runSince} could not be read ({e})"
    let absent := AbsentWindow.scan opLog
    c.event (absentSummary absent (absentBound.getD (absentBoundMs c.cfg)))
    -- S12: the old leader's rollback window and the later handover's window, both seen in the joined log
    if op == .rollingAbortRestart && opOk then
      -- the rollback window must be MEASURED: a resumed close (a pass that did not open it) has no known length
      -- (the scan records it as 0 ms), so it would pass W unmeasured — S12 judges the rollback window's W bound
      let rolled := absent.windows.filter fun w => w.kind == .rollback
      let resumed := absent.windows.filter fun w => w.kind == .rollbackResumed
      let later := absent.windows.filter fun w => w.kind == .v2 || w.kind == .done
      if !resumed.isEmpty then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"unmeasured: the rollback window was closed by a pass that did not open it ({resumed.length} resumed close(s)), so its length against W is not known: {absent.describe}")
      else if rolled.isEmpty || later.isEmpty then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"the joined operator log (old leader, then new leader) lacks a measured closed rollback window ({rolled.length}) or the later handover's closed window ({later.length}): {absent.describe}")
    -- the continuation's healthy window is the SHORT one: the promotion gates
    -- were decided before V1 and only the successor was read again in the
    -- window. A silent fallback to the full gates (about 1.7 s longer) must not
    -- pass for it: the operator log names the fast path of every window
    let contOn := c.cfg.operatorEnv.contains ("FLARE_OPERATOR_HISTORY_CONTINUATION", "on") && !c.cfg.operatorEnv.contains ("FLARE_OPERATOR_HANDOVER_WINDOW", "on")
    let fastLines := (opLog.splitOn "\n").filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "gates decided before V1, successor re-read): fast path taken"
    let fallbackLines := (opLog.splitOn "\n").filter fun l => containsSubstr l "the gates decided before V1 do not stand" || containsSubstr l "no decision was made before the window"
    c.event s!"continuation fast-path lines in the operator log: {fastLines.length} (fallbacks to the full gates: {fallbackLines.length})"
    -- the window's breakdown of THIS run, from the operator's own timed steps (every step of the handover
    -- tick, the status writes with their phase, the publishes), so the shortening is attributed in the
    -- same run that measures it
    let breakdown := (opLog.splitOn "\n").filter fun l =>
      (containsSubstr l "HANDOVER" && (containsSubstr l " step " || containsSubstr l "master-absent window"))
        || containsSubstr l "PUBLISH TIMING" || containsSubstr l "WINDOW TIMING" || containsSubstr l "WINDOW PREWARM"
        || containsSubstr l "WINDOW TIMING API" || containsSubstr l "WINDOW HINT"
        || containsSubstr l "TEST SEAM"
    c.art "window-breakdown.txt" (String.intercalate "\n" breakdown)
    -- the serial K8s API rounds each window made (the operator's own account, `WindowApiLog`): reported
    -- for every healthy switch, with the window it was measured in; a call that hit its deadline is a
    -- failure of a healthy window
    let apiLines := AbsentWindow.apiScan opLog
    c.event s!"WINDOW TIMING API: {AbsentWindow.apiDescribe apiLines}"
    let apiLate := AbsentWindow.apiDeadlineLines opLog
    if absentChecked && absentBound.isNone && (op == .deleteMaster || op == .cordonMaster || op == .drainMaster
        || op == .rollingRestart || op == .rollBoth) then
      if apiLines.isEmpty then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ "the operator logged no `WINDOW TIMING API` line: the API calls of the window were not accounted")
      if !apiLate.isEmpty then
        checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"an API call inside the window hit its deadline in a healthy switch: {apiLate.take 2}")
    if contOn && absentChecked && absentBound.isNone && (op == .deleteMaster || op == .cordonMaster) && fastLines.isEmpty then
      checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"the continuation's window did not take the fast path (gates decided before V1, successor re-read): no `fast path taken` line in the operator log; fallbacks to the full gates: {fallbackLines.take 2}")
    -- a handover that was HALTED (a silent successor, no continuation proof)
    -- is no ordinary switch: the scenarios that bound the window must show none
    let halted := (opLog.splitOn "\n").filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "HALTED"
    c.event s!"HALTED handover lines in the operator log: {halted.length}"
    if absentChecked && op != .deleteMasterLeaseTakeover && op != .deleteMasterAbortRetry && op != .deleteMasterRollbackLoss && op != .rollingAbortRestart
        && !halted.isEmpty then
      checkFail := some ((checkFail.map (· ++ "; ")).getD "" ++ s!"the handover was HALTED ({halted.length} line(s), first: {(halted.head?.getD "").take 300})")
    let newM := (← c.roles).bind (·.1)
    let ps := (← c.pods).getD []
    let svcRs := svcRes.recs
    let peerRs := peerRes.recs
    let acks : List WriteRec := ((svcRs ++ peerRs).filter (fun (r : LoadRec) => r.ack)).map (fun (r : LoadRec) => r.toWrite)
    let copies ← finalCopies c "settled"
    let copyOf := fun (cs : List (String × Option (List (String × String)))) (pod : Option String) => pod.bind fun n => (cs.lookup n).join
    -- the replica is read from the node map's slaves of the partition (not
    -- "the first pod that is not the new master": a recreated old master is
    -- a proxy until its copy is rebuilt). With three copies it is the slave
    -- that is not the old master; with two, the old master's recreated pod.
    let slaves := ((← c.roles).map (·.2)).getD []
    let replicaPod : Option String :=
      match slaves.filter (fun n => n != p.master.name && ps.any (·.name == n)) with
      | n :: _ => some n
      | [] => slaves.find? (fun n => ps.any (·.name == n))
    let mm ← match copyOf copies newM with | some d => pure (some (← recordMissing c "master" acks d)) | none => pure none
    let mr ← match copyOf copies replicaPod with | some d => pure (some (← recordMissing c "replica-settled" acks d)) | none => pure none
    -- a gap that a repair fills is delayed, not lost: read the replica again after 120 s
    let mrLater ← if mr == some 0 then pure mr else do
      let (_, _) ← observe c 120 (pure false)
      let copies2 ← finalCopies c "later"
      match copyOf copies2 replicaPod with
      | some d => pure (some (← recordMissing c "replica-later" acks d))
      | none => pure none
    -- the peer refusals of the test's own flared restart, decided on the
    -- writer's clock (the window is stamped with it) and counted apart
    -- (the restarter may still be reading its probe: wait for it, bounded)
    let mut rm : RestartMeasure := {}
    if let some ref := restartWindow then
      rm ← ref.get
      for _ in [0:150] do
        if rm.started && !rm.finished then
          IO.sleep 1000
          rm ← ref.get
    let rw := rm.window
    -- the test's own direct probes of the restarted pod go through the same
    -- split as the peer writers' records (own worker numbers)
    let probes := rm.probes.map fun r => { r with w := r.w + probeWorkerBase }
    let probeRefused := (probes.filter isRefusal).length
    let (restartRefusals, restRecs) := splitRestartRefusals rw 3 (peerRes.recs ++ probes)
    let peerRest := restRecs.filter (·.w < probeWorkerBase)
    let probeLeft := (restRecs.filter fun r => r.w ≥ probeWorkerBase && isRefusal r).length
    if restartWindow.isSome then
      c.event s!"restart window {repr rw} ({rm.why}): {restartRefusals.length} refusal(s) tolerated as the restart's own (cap {(rw.map (refusalCap · 3)).getD 0} for 2 peer writers + 1 probe writer); own probes refused {probeRefused}, not tolerated {probeLeft}; {(peerRes.recs.filter isRefusal).length - (restartRefusals.filter (·.w < probeWorkerBase)).length} peer refusal(s) outside it or over the cap stay errors"
    -- client latency: every LB-path request's full wait (an error's too); the approved exception classes only
    let latBound := if errorBound.isNone && v1Refused then some abortNoV1Bound else errorBound
    let ex := switchLatencyExemption op latBound
    let cls := cls.or (latencyClassOfTest c.test)
    let (svcLat, svcLine, svcViol) := latencyJudge "svc" svcRes ex cls
    let (peerLat, peerLine, peerViol) := latencyJudge "peer" { peerRes with recs := peerRest } ex cls
    let ctlOf := fun (n : String) => (control.lookup n).getD (loadStats { recs := [], windows := [] })
    for l in [svcLine, peerLine, latencyIncrement "svc" svcLat (ctlOf "svc"), latencyIncrement "peer" peerLat (ctlOf "peer")] do
      c.event l
      c.art "latency.txt" l
    let latencyFail := match svcViol, peerViol with
      | none, none => none
      | a, b => some (String.intercalate "; " (a.toList ++ b.toList))
    let o : SwitchObs := { opOk, opDetail, moved, movedDetail, svc := loadStats svcRes, latencyFail,
                           peer := loadStats { peerRes with recs := peerRest },
                           restartRefusals, restartWindow := rw,
                           restartProbeRequired := restartWindow.isSome, restartProbeRefused := probeRefused,
                           restartProbeLeft := probeLeft, restartMeasureWhy := rm.why,
                           svcByPod := errorsByPod ips svcRs, peerByPod := errorsByPod ips peerRs,
                           missingMaster := mm, missingReplica := mr, missingReplicaLater := mrLater,
                           redundant := red, newMaster := newM, checkFail,
                           errorsAllowed := op == SwitchOp.deleteMasterLeaseTakeover,
                           errorBound := if errorBound.isNone && v1Refused then some abortNoV1Bound else errorBound,
                           absent, absentRequired := op == .deleteMaster || op == .rollingRestart || op == .drainMaster,
                           absentChecked := absentChecked && op != .deleteMasterLeaseTakeover && op != .deleteMasterAbortRetry && op != .deleteMasterRollbackLoss && op != .rollingAbortRestart,
                           absentPairingChecked := absentChecked && op != .deleteMasterLeaseTakeover,
                           absentBoundMs := absentBound.getD (absentBoundMs c.cfg) }
    c.art "report.txt" (o.svc.summary "svc")
    c.art "report.txt" (o.peer.summary "peer")
    if restartWindow.isSome then
      c.art "report.txt" s!"refusals tolerated as the flared restart's own (peer writers + own probes {o.restartProbeRefused}): {o.restartRefusals.length} (window {repr o.restartWindow}; {(o.restartRefusals.map (·.t0)).min?.getD 0}..{(o.restartRefusals.map (·.t1)).max?.getD 0} us epoch)"
    c.art "report.txt" (absentSummary absent (absentBound.getD (absentBoundMs c.cfg)))
    return .ok o

/-- Every flared pod of the cluster: name, UID, restart count, container ID
    and its last termination (reason / exitCode / signal / finishedAt). -/
private def podIncarnations (c : Ctx) : IO (List (String × String × String × String × String)) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"cluster={c.cfg.name}", "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.metadata.uid}|{.status.containerStatuses[0].restartCount}|{.status.containerStatuses[0].containerID}|{.status.containerStatuses[0].lastState.terminated.reason}/{.status.containerStatuses[0].lastState.terminated.exitCode}/{.status.containerStatuses[0].lastState.terminated.signal}/{.status.containerStatuses[0].lastState.terminated.finishedAt}{\"\\n\"}{end}"] with
  | .ok o => return (o.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [n, u, r, cid, last] => some (n, u, r, cid, last)
      | _ => none
  | .error _ => return []

def switchTest (c : Ctx) (op : SwitchOp) (noreplyDeletes : Bool := false) (errorBound : Option ErrorBound := none)
    (injectedRestarts : Option (IO.Ref (List String)) := none) (absentChecked : Bool := true)
    (restartWindow : Option (IO.Ref RestartMeasure) := none) (cls : Option LatencyClass := none)
    (absentBound : Option Nat := none) : IO TestResult := do
  -- a flared that restarts INSIDE its pod (same UID) during an operation
  -- that only replaces or keeps pods is no part of the operation
  -- (41278035134: a master's flared died with no log line): recorded before
  -- and after with its last termination, and a broken precondition — told
  -- apart from the data verdict
  let inc0 ← podIncarnations c
  for (n, u, r, cid, last) in inc0 do
    IO.eprintln s!"# [{c.test}] before: {n} uid {u} restarts {r} container {cid} lastState.terminated {last}"
  let run ← switchRun c op noreplyDeletes errorBound absentChecked restartWindow cls absentBound
  let inc1 ← podIncarnations c
  let mut unexpected : List String := []
  -- a restart the test itself injected (history continuation: flared of the
  -- continued replica restarted inside the delayed-successor window)
  let injected ← match injectedRestarts with
    | some ref => ref.get
    | none => pure []
  for (n, u, r, cid, last) in inc1 do
    IO.eprintln s!"# [{c.test}] after: {n} uid {u} restarts {r} container {cid} lastState.terminated {last}"
    match inc0.find? (fun (n0, u0, _, _, _) => n0 == n && u0 == u) with
    | some (_, _, r0, cid0, _) =>
      if (r0 != r || cid0 != cid) && !injected.contains n then
        unexpected := unexpected ++ [s!"{n} (restarts {r0} -> {r}, container {cid0} -> {cid}, lastState.terminated {last})"]
    | none => pure ()
  if !unexpected.isEmpty then
    return .fail s!"PRECONDITION NOT MET: flared restarted inside its pod during {op.label} (no part of the operation): {unexpected} — not a verdict on the switch"
  match run with
  | .error e => return .fail e
  | .ok o =>
    IO.eprintln s!"# [{c.test}] {absentSummary o.absent o.absentBoundMs}"
    IO.eprintln s!"# [{c.test}] {op.label}: operation ok={o.opOk} ({o.opDetail}); moved={o.moved} ({o.movedDetail}); master -> {o.newMaster}; redundancy={o.redundant}; missing on master {o.missingMaster}, on replica {o.missingReplica} when settled and {o.missingReplicaLater} 120 s later; {o.svc.summary "svc"}; errors by pod {o.svcByPod}; {o.peer.summary "peer"}; errors by pod {o.peerByPod}; peer refusals tolerated as the flared restart's own {o.restartRefusals.length}"
    match switchVerdict o with
    | some why => return .fail why
    | none => return .pass

/-- Wall clock now, µs since the epoch (the writers' record times are wall clock on the same host); 0 when unreadable. -/
def wallNowUs : IO Nat := do
  let o ← IO.Process.output { cmd := "date", args := #["+%s%6N"] }
  return if o.exitCode == 0 then o.stdout.trim.toNat?.getD 0 else 0

/-- S5 / S9 (`gateTest`, `abortExhaustTest`): the master is cut from its replica ON PURPOSE (fault
    injection, no planned operation): the approved fault-injection class (`faultInjectionSuites`).
    The latency is reported (with the steady-state control; waits over 2 s counted with the class
    name) and gated at W = 20 s; its error replies are held to
    `cutScenarioErrorCaps` inside the fault window from `faultFromUs` (the cut) to now; returns the violation, which the caller reports once its own log
    verdict has passed. -/
def judgeFaultLatency (c : Ctx) (name : String) (res? : Option LoadResult) (control : List (String × LoadStats))
    (faultFromUs : Nat := 0) : IO (Option String) := do
  match res? with
  | none =>
    c.event s!"latency {name}: the load log could not be read"
    return some (unobservable s!"latency {name}: the load log could not be read")
  | some res =>
    -- Decision 2026-12-15, option A: the 20 s gate holds the acknowledged requests; an error reply
    -- (no_partition_available after W, a connect that times out against the cut master) is judged by
    -- the suite's error bounds, which are unchanged, and is reported on the latency line (count, max).
    -- Every acknowledged request is still held to the class limit.
    let ex : LatencyExemption := { label := "error replies (judged by the error bounds)", anyError := true }
    let (st, line, viol) := latencyJudge name res (some ex) (latencyClassOfTest c.test)
    c.event line
    c.art "latency.txt" line
    -- the error replies left out above are held to the cut scenarios' error bound (review of 0441c02c, P1)
    let errLine := faultErrorLine name res
    c.event errLine
    c.art "latency.txt" errLine
    let toUs ← wallNowUs
    if faultFromUs == 0 || toUs == 0 then
      return some (unobservable s!"fault errors {name}: the fault window's wall-clock time could not be read")
    if let some v := faultErrorViolation { caps := cutScenarioErrorCaps, fromUs := faultFromUs, toUs } res then
      return some s!"FAULT ERRORS: {name}: {v}"
    if let some ctl := control.lookup name then
      let l := latencyIncrement name st ctl
      c.event l
      c.art "latency.txt" l
    return viol.map (s!"CLIENT LATENCY: {·}")

/-- S5 (review of 8d64aaf): the drain gate must not call a drain lossless when
    the old master's forwards to the replica fail. The master is cut from the
    replica (both directions, iptables on the kind nodes) and deleted under a
    write load; its own log (followed while it runs) must carry a NOT LOSSLESS
    / NOT CONFIRMED report from preStop or flared and no lossless claim. This
    is a gate test, not a data verdict (the cut makes the old master's late
    writes undeliverable on purpose). -/
def gateTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions ["S5: the master is cut from the replica, then deleted under a write load; its log must report the drain as NOT lossless"]
    match ← c.ensureLoadWriter 4 with
    | .error e => return .fail (notSetUp e)
    | .ok () => pure ()
    let ns := c.cfg.«namespace»
    let logFile := s!"/tmp/s5-{ns}-{p.master.name}-{← epochNow}.log"
    discard <| IO.Process.output { cmd := "sh", args := #["-c", s!"(kubectl logs -f {p.master.name} -n {ns} -c flared > {logFile} 2>&1 &) >/dev/null 2>&1"] }
    -- and a snapshot every second while the pod exists: a follow can end
    -- early (40729612644: the runner ran out of inotify instances)
    let snapFile := logFile ++ ".snap"
    discard <| IO.Process.output { cmd := "sh", args := #["-c", s!"(while kubectl get pod {p.master.name} -n {ns} -o jsonpath='\{.metadata.uid}' 2>/dev/null | grep -qx {p.master.uid}; do kubectl logs {p.master.name} -n {ns} -c flared > {snapFile}.tmp 2>/dev/null && mv {snapFile}.tmp {snapFile}; sleep 1; done &) >/dev/null 2>&1"] }
    let control ← match ← c.latencyControl [("svc", svcHost c, 4, 200)] latencyControlSecs (spread := true) with
      | .error e => return .fail (notSetUp s!"latency control: {e}")
      | .ok r => pure r
    if !(← c.startLoad "svc" (svcHost c) 4 200 (spread := true)) then return .fail (notSetUp "the load did not start")
    let (_, _) ← observe c 10 (pure false)
    let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
    let faultFromUs ← wallNowUs  -- the fault window opens with the cut
    let installed ← match ← installCuts rules with
      | .ok r => pure r
      | .error (why, part) => removeCuts part; return .fail (notSetUp s!"could not cut master <-> replica: {why}")
    c.event s!"cut {p.master.ip} <-> {p.replica.ip} ({installed.length} rules); deleting the master {p.master.name}"
    discard <| kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"]
    let gone ← waitForCondition s!"the old master pod {p.master.uid} is gone" (c.cfg.drainSeconds + 90) do
      let ps := (← c.pods).getD []
      return !(ps.any fun q => q.uid == p.master.uid)
    removeCuts installed
    c.event s!"old master gone={gone}; cut removed"
    let latViol ← judgeFaultLatency c "svc" (← c.stopLoad "svc" 4 true) control (faultFromUs := faultFromUs)
    let followed ← (try IO.FS.readFile logFile catch _ => pure "")
    let snap ← (try IO.FS.readFile (logFile ++ ".snap") catch _ => pure "")
    -- the longer of the two (both are the same log from its start)
    let log := if snap.length > followed.length then snap else followed
    -- the whole followed log is kept: PVC 40449082661 had a log without any
    -- verdict line, and the file under /tmp was not uploaded to tell why
    c.art "old-master.log" log
    for l in (log.splitOn "\n").filter (fun l => containsSubstr l "preStop" || containsSubstr l "forward drain") do
      c.art "gate.txt" l
    let claimedLossless := containsSubstr log "every forward delivered" || containsSubstr log "shutdown forward drain lossless"
    let reportedNot := containsSubstr log "NOT LOSSLESS" || containsSubstr log "NOT CONFIRMED"
    IO.eprintln s!"# [{c.test}] old master gone={gone}; gate lines {(log.splitOn "\n").filter (fun l => containsSubstr l "preStop" || containsSubstr l "forward drain")}"
    let (_, _) ← observe c 300 (redundant c none)
    if !gone then return .fail (notSetUp "the old master pod did not go away")
    if log.isEmpty then return .fail (unobservable "the old master's log could not be followed")
    if claimedLossless then return .fail "GATE: the drain was reported lossless although the old master's forwards to the replica were cut"
    if !reportedNot then return .fail (unobservable "the old master's log carries no drain verdict at all (NOT LOSSLESS / NOT CONFIRMED)")
    if let some v := latViol then return .fail v
    return .pass

/-- A one-shot memcached client in the load-writer pod: sends `req` to
    host:12121 and prints `REPLY <repr> <seconds>` once a reply line (or the
    `END` of a get) arrived, or the connection ended. -/
private def oneShotScript : String := "import socket, sys, time
t = time.time()
host, req, until_end = sys.argv[1], sys.argv[2].encode().decode('unicode_escape').encode(), sys.argv[3] == '1'
b = b''
try:
    s = socket.create_connection((host, 12121), timeout=150)
    s.settimeout(150)
    s.sendall(req)
    while True:
        d = s.recv(4096)
        if not d:
            break
        b += d
        if (until_end and b.endswith(b'END\\r\\n')) or (not until_end and b.endswith(b'\\r\\n')):
            break
except Exception as e:
    b += ('EXC ' + type(e).__name__).encode()
print('REPLY', repr(b), round(time.time() - t, 1))
"

private def oneShotArgs (c : Ctx) (host req : String) (untilEnd : Bool) : Array String :=
  #["exec", loadWriterPod c, "-n", c.cfg.«namespace», "--", "python3", "-c", oneShotScript, host, req, if untilEnd then "1" else "0"]

/-- S6 (review of 09624ee; spec 14b, reviewer ruling on 2892f75c's full
    matrix): a sync client write whose forward to the replica is held (a cut)
    is answered within W = 20 s of its start with a terminal error — `SERVER_ERROR
    no partition available` or the close of the connection — never STORED, not
    even late: the forward's hold window (60 s) is the internal retry bound, not
    the client's. The master applied the write, so the outcome is unknown to the
    client (no ACK; not an ACK loss). A SIGTERM must not cut the held forward
    off: the master is cut from the replica, a client sends one `set ... sync`,
    flared is sent SIGTERM 5 s later and the cut is removed 40 s after it —
    past the old 30 s stop budget, inside the hold — and the replica must hold
    the value. The client's retry of the same set is then STORED and leaves
    the one value (a set is idempotent: the retry does not add a side effect). -/
def sigtermHoldTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions ["S6: one sync client write waits on a forward held by a master/replica cut; the master gets SIGTERM 5 s later; the cut is removed 40 s after the SIGTERM; the client must get a terminal error (no STORED) within W = 20 s, the replica must hold the value (the held forward survives the SIGTERM), and the client's retry of the same set is STORED and leaves one value"]
    match ← c.ensureLoadWriter with
    | .error e => return .fail (notSetUp e)
    | .ok () => pure ()
    let ns := c.cfg.«namespace»
    let key := s!"s6key{← epochNow}"
    let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
    let installed ← match ← installCuts rules with
      | .ok r => pure r
      | .error (why, part) => removeCuts part; return .fail (notSetUp s!"could not cut master <-> replica: {why}")
    c.event s!"cut {p.master.ip} <-> {p.replica.ip}; sending one sync set of {key} to the master {p.master.name}"
    let client ← IO.Process.spawn { cmd := "kubectl", args := oneShotArgs c p.master.ip s!"set {key} 0 0 5 sync\\r\\nvalue\\r\\n" false,
                                    stdout := .piped, stderr := .piped }
    IO.sleep 5000
    let term ← kubectlLong 30 ["exec", p.master.name, "-n", ns, "-c", "flared", "--", "sh", "-c", "kill -TERM 1"]
    c.event s!"SIGTERM to flared on {p.master.name}: {match term with | .ok _ => "sent" | .error e => s!"failed: {e}"}"
    IO.sleep 40000
    removeCuts installed
    c.event "cut removed (40 s after the SIGTERM)"
    let out ← client.stdout.readToEnd
    let _ ← client.wait
    let reply := ((out.splitOn "\n").find? (fun l => l.startsWith "REPLY")).getD s!"(no reply line: {out.take 200})"
    c.event s!"client: {reply}"
    let (_, _) ← observe c 300 (redundant c none)
    -- the replica's OWN copy (a get through it can be proxied: a replica that
    -- re-validates forwards reads, and a restarted master without a
    -- partition answers a miss — CI 40653574118 read END that way)
    let copy ← c.ownCopy p.replica.ip
    let onReplica := (copy.getD []).any (·.1 == key)
    IO.eprintln s!"# [{c.test}] SIGTERM {match term with | .ok _ => "sent" | .error e => s!"failed ({e})"}; client {reply}; replica's own copy holds the value={onReplica} ({match copy with | some d => s!"{d.length} keys" | none => "UNREADABLE"})"
    if copy.isNone then return .fail (unobservable "the replica's own copy could not be read")
    if term matches .error _ then return .fail (notSetUp "the SIGTERM could not be sent")
    -- 14b: a terminal error within W of the request's start (connect included):
    -- the error reply of 14c or the close/reset of the connection; never STORED
    let secs := (((reply.splitOn " ").getLast?.getD "").splitOn ".")
    let replyMs := (secs.head?.bind (·.toNat?)).getD 999 * 1000 + ((secs[1]?).bind (·.toNat?) |>.getD 0) * 100
    if containsSubstr reply "STORED" then
      return .fail s!"the sync client write was told STORED although its forward was held past W (spec 14b: a terminal error within W, never a late STORED): {reply}"
    if !(containsSubstr reply "SERVER_ERROR no partition available" || containsSubstr reply "REPLY b''" || containsSubstr reply "EXC ") then
      return .fail s!"the sync client write did not end with a terminal error of 14c (SERVER_ERROR no partition available, or the connection closed): {reply}"
    if replyMs > writeWaitMs + 1000 then
      return .fail s!"the sync client write was answered {replyMs} ms after its start, past W = {writeWaitMs} ms (+1 s for the connect): {reply}"
    if !onReplica then return .fail s!"the held forward did not survive the SIGTERM: the replica does not hold {key} after the cut was removed"
    -- the client's retry (the outcome was unknown to it): STORED, and one value
    let retry ← IO.Process.output { cmd := "kubectl", args := oneShotArgs c p.master.ip s!"set {key} 0 0 5 sync\\r\\nvalue\\r\\n" false }
    let retryReply := ((retry.stdout.splitOn "\n").find? (fun l => l.startsWith "REPLY")).getD s!"(no reply line: {retry.stdout.take 200})"
    c.event s!"client retry: {retryReply}"
    if !containsSubstr retryReply "STORED" then
      return .fail s!"the client's retry of the same sync set was not STORED once the pair was healthy: {retryReply}"
    let copy2 ← c.ownCopy p.replica.ip
    let held := (copy2.getD []).filter (·.1 == key)
    if copy2.isNone then return .fail (unobservable "the replica's own copy could not be read after the retry")
    if held.map (·.2) != ["value"] then
      return .fail s!"after the retry the replica holds {held.length} entr(y/ies) of {key} ({held.map (·.2)}), not the one value"
    -- masterless -> the same key re-seated (review of 5c904b2): the restarted
    -- master is re-registered as a slave, the partition has no master for a
    -- few passes, and the same key is promoted again with a new epoch and UID.
    -- The probe must still see that as a master change (forced follow reads of
    -- the surviving replica); before the fix the masterless pass erased the
    -- last identity and nothing was logged (41074726518).
    let lines := (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000).splitOn "\n"
    -- the LAST promotion of that key is the re-seat (an earlier one may be its first seat)
    let reseat := lines.reverse.findIdx? fun l => containsSubstr l "PROMOTION committed" && containsSubstr l p.master.name
    match reseat with
    | some j =>
      let after := lines.drop (lines.length - j)
      if !(after.any (containsSubstr · "master changed on partition(s) [0]")) then
        return .fail s!"{p.master.name} was re-seated after a masterless pass, but the operator did not see a master change on partition 0 (no forced follow probe of the surviving replica)"
    | none =>
      -- the case this checks did not happen: never counted as a pass (review of 7feb0e8)
      return .fail (notSetUp s!"no re-seat of {p.master.name} after the SIGTERM: the masterless pass -> same key back case was not exercised")
    return .pass

/-- S9 (review of 4bdc83b): attempt exhaustion through the real
    orchestration. The master stays cut from its successor, so every handover
    aborts on Th; attempts 2 and 3 must start, and only after the third
    abort may the one-map drain take the master. An orchestration test, not
    a data verdict: the cut makes the old master's forwards undeliverable on
    purpose. -/
def abortExhaustTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions ["S9: the master is cut from its successor and deleted under a write load; the cut stays: three handover attempts abort, then the one-map drain may take the master"]
    let ns := c.cfg.«namespace»
    -- writes keep forwards to the cut successor in flight: without them the
    -- drain is trivially clean and nothing aborts (first local run)
    match ← c.ensureLoadWriter 4 with
    | .error e => return .fail (notSetUp e)
    | .ok () => pure ()
    let control ← match ← c.latencyControl [("svc", svcHost c, 4, 200)] latencyControlSecs (spread := true) with
      | .error e => return .fail (notSetUp s!"latency control: {e}")
      | .ok r => pure r
    if !(← c.startLoad "svc" (svcHost c) 4 200 (spread := true)) then return .fail (notSetUp "the write load did not start")
    let opLogs := fun (_ : Unit) => kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000
    let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
    let faultFromUs ← wallNowUs  -- the fault window opens with the cut
    let installed ← match ← installCuts rules with
      | .ok r => pure r
      | .error (why, part) => removeCuts part; return .fail (notSetUp s!"could not cut master <-> replica: {why}")
    c.event s!"cut {p.master.ip} <-> {p.replica.ip}; deleting the master {p.master.name}"
    match ← kubectlLong 180 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
    | .error e => removeCuts installed; return .fail (notSetUp s!"delete failed: {e.take 200}")
    | .ok _ => pure ()
    let drainLine := s!"graceful drain: demoting Terminating node(s) to live proxy + promoting replacement(s): [{p.master.name}"
    let count := fun (l n : String) => (l.splitOn n).length - 1
    -- an attempt ends in an abort from any phase: attempt 1 from draining,
    -- 2 and 3 from requested (the R3 precheck never demotes towards a copy
    -- that cannot re-validate while it is cut; 998dc30 S9), or, when no
    -- replica is acceptable as the retry falls due, as an abort without a
    -- map (3dcfc5c S9: attempt 3 was never opened and the drain was held)
    let abortMark := "-> aborted after"
    let used ← waitForCondition "three handover attempts aborted" 170 (pollMs := 1000) do
      let l ← opLogs ()
      return count l abortMark >= 3
    -- the old master's pod is terminating, so no attempt sends it V1' (d32a0896; ABORT-NO-V1-WINDOW): the map names no master for the
    -- partition and R3 withholds the replica that cannot re-validate while the cut stays (E2E 49236094375 S9: three aborts, then 170 s
    -- with no drain). The one-map drain therefore takes the master only once the cut is gone; it is healed on the third abort, as
    -- S8 heals on the first, and the drain must still come AFTER the third abort and not before it.
    let tUsed ← IO.monoMsNow
    removeCuts installed
    let done ← if !used then pure false else
      waitForCondition "the one-map drain took the master after the cut was removed" 90 do
        let l ← opLogs ()
        return containsSubstr l drainLine
    c.event s!"three aborts seen={used}; cut removed; one-map drain seen={done} {((← IO.monoMsNow) - tUsed) / 1000} s later"
    let latViol ← judgeFaultLatency c "svc" (← c.stopLoad "svc" 4 true) control (faultFromUs := faultFromUs)
    let l ← opLogs ()
    for x in (l.splitOn "\n").filter (fun x => containsSubstr x "HANDOVER" || containsSubstr x "graceful drain") do c.art "operator-handover.txt" x
    -- order: the drain line comes after the third abort
    let afterThird := match (l.splitOn abortMark).drop 3 with
      | rest :: _ => containsSubstr rest drainLine
      | [] => false
    let beforeThird := match (l.splitOn abortMark).take 3 with
      | parts => parts.any (containsSubstr · drainLine)
    -- the operator's wording of a retry: `(attempt N of M)` after a rolled-back abort, `(new ordered handover, attempt N of M)` after
    -- the refusal of V1' to a terminating old master (the wording the S8 check already accepts)
    let started := fun (n : Nat) => containsSubstr l s!"(attempt {n} of" || containsSubstr l s!"(new ordered handover, attempt {n} of"
    IO.eprintln s!"# [{c.test}] aborts={count l abortMark}, attempt 2 started={started 2}, attempt 3 started={started 3}, drain after the third abort={afterThird}, drain before it={beforeThird}"
    if !done then return .fail "three aborts followed by the one-map drain were not seen (see operator-handover.txt)"
    if !(started 2 && started 3) then
      return .fail "attempt 2 or 3 never started (see operator-handover.txt)"
    if beforeThird then return .fail "the one-map drain took the master before the attempts were used up"
    if !afterThird then return .fail "the one-map drain did not follow the third abort"
    if let some v := latViol then return .fail v
    return .pass

/-- G1 (A0 stage 6b): the node-guard webhook. With the guard on:
    a force delete (grace 0) of the master is refused and the pod stays;
    a StatefulSet scale-down over an ordinal that holds data is refused;
    the delete-override annotation (the pod's UID) lets a force delete of
    the replica through; a graceful delete of the master is refused until
    the ordered handover has moved its partition, then allowed. -/
def nodeGuardTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions ["G1: node guard on; force delete / scale-down refused, override and graceful delete allowed"]
    let ns := c.cfg.«namespace»
    let uidOf := fun (pod : String) => do
      match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    let mut fails : List String := []
    -- 1. force delete of the master: refused, the pod stays
    let mUid ← uidOf p.master.name
    let r1 ← kubectlLong 60 ["delete", "pod", p.master.name, "-n", ns, "--grace-period=0", "--force", "--wait=false"]
    let mUidAfter ← uidOf p.master.name
    c.event s!"force delete of the master: {match r1 with | .ok o => s!"ACCEPTED {o.take 120}" | .error e => s!"refused: {e.take 300}"}"
    match r1 with
    | .ok _ => fails := fails ++ ["the force delete of the master was accepted"]
    | .error e =>
      if !containsSubstr e "flare: a force delete" then fails := fails ++ [s!"the force delete was refused, but not by the node guard: {e.take 200}"]
    if mUidAfter != mUid then fails := fails ++ ["the master pod was replaced after a refused force delete"]
    -- 2. scale-down over the replica's ordinal: refused
    let r2 ← kubectl ["scale", s!"statefulset/{c.cfg.name}-nodes", "-n", ns, "--replicas=1"]
    c.event s!"scale 2 -> 1: {match r2 with | .ok o => s!"ACCEPTED {o.take 120}" | .error e => s!"refused: {e.take 300}"}"
    match r2 with
    | .ok _ =>
      fails := fails ++ ["the scale-down over a data-holding ordinal was accepted"]
      discard <| kubectl ["scale", s!"statefulset/{c.cfg.name}-nodes", "-n", ns, "--replicas=2"]
    | .error e =>
      if !containsSubstr e "flare: scaling" then fails := fails ++ [s!"the scale-down was refused, but not by the node guard: {e.take 200}"]
    -- 2b. (review of 62dddf9) a label removed from the master does not hide
    -- its delete from the guard (no label selector; judged by subdomain)
    let r2b ← match ← kubectl ["label", "pod", p.master.name, "-n", ns, "app-"] with
      | .error e => pure (Except.error s!"(label removal failed: {e.take 200})")
      | .ok _ => kubectlLong 60 ["delete", "pod", p.master.name, "-n", ns, "--grace-period=0", "--force", "--wait=false"]
    discard <| kubectl ["label", "pod", p.master.name, "-n", ns, "--overwrite", "app=flare"]
    let mUid2b ← uidOf p.master.name
    c.event s!"force delete of the master with its app label removed: {match r2b with | .ok o => s!"ACCEPTED {o.take 120}" | .error e => s!"refused: {e.take 300}"}"
    match r2b with
    | .ok _ => fails := fails ++ ["the force delete of the master was accepted once its app label was removed"]
    | .error e =>
      if !containsSubstr e "flare: a force delete" then fails := fails ++ [s!"the force delete of the unlabelled master was refused, but not by the node guard: {e.take 200}"]
    if mUid2b != mUid then fails := fails ++ ["the master pod was replaced after the refused delete of the unlabelled master"]
    -- 2c. (review of 62dddf9) a cascading delete of the StatefulSet is
    -- refused: its garbage collection would delete every pod, the master too
    let stsUid := fun (_ : Unit) => do
      match ← kubectl ["get", "statefulset", s!"{c.cfg.name}-nodes", "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    let sUid ← stsUid ()
    let r2c ← kubectlLong 60 ["delete", "statefulset", s!"{c.cfg.name}-nodes", "-n", ns, "--wait=false"]
    let sUidAfter ← stsUid ()
    c.event s!"cascading delete of the StatefulSet: {match r2c with | .ok o => s!"ACCEPTED {o.take 120}" | .error e => s!"refused: {e.take 300}"}; uid {sUid} -> {sUidAfter}"
    match r2c with
    | .ok _ => fails := fails ++ ["the cascading delete of the StatefulSet was accepted"]
    | .error e =>
      if !containsSubstr e "flare: deleting the flared StatefulSet" then fails := fails ++ [s!"the StatefulSet delete was refused, but not by the node guard: {e.take 200}"]
    if sUidAfter != sUid || (← uidOf p.master.name) != mUid then
      fails := fails ++ ["the StatefulSet or the master pod is gone after the refused cascading delete"]
    if !fails.isEmpty then
      if !(← waitForCondition "the pair is redundant again" 600 (redundant c none)) then
        fails := fails ++ ["the pair did not become redundant again"]
    -- 3. the override lets a force delete of the replica through
    let rUid ← uidOf p.replica.name
    discard <| kubectl ["annotate", "pod", p.replica.name, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={rUid}"]
    let r3 ← kubectlLong 60 ["delete", "pod", p.replica.name, "-n", ns, "--grace-period=0", "--force", "--wait=false"]
    -- judged by the outcome, not kubectl's exit: the API server may run the
    -- delete's admission again on the pod the StatefulSet already recreated
    -- under the same name (a new UID, no override), which is refused as it
    -- should be — the pod the override named is gone either way
    let rUidAfter ← uidOf p.replica.name
    c.event s!"force delete of the replica with the override: {match r3 with | .ok _ => "accepted" | .error e => s!"kubectl error (tail) {e.takeRight 400}"}; uid {rUid} -> {rUidAfter}"
    if rUidAfter == rUid then fails := fails ++ ["the override did not let the force delete of the replica through (the pod is still there)"]
    else if !containsSubstr (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000) s!"allowed DELETE pods {p.replica.name} (uid {rUid}" then
      fails := fails ++ ["the replica was replaced, but the node guard did not log the override allowing it"]
    if !(← waitForCondition "the replica is back and the pair redundant" 600 (redundant c none)) then
      fails := fails ++ ["the pair did not become redundant again after the replica's force delete"]
    -- 4. a graceful delete of the master (review of 9756855): refused first,
    -- the operator hands the partition over, and the retried delete passes
    -- only once the old master is no longer the master — the delete never
    -- precedes the switch
    let r4 ← kubectlLong 60 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"]
    c.event s!"graceful delete of the master (first): {match r4 with | .ok _ => "ACCEPTED" | .error e => s!"refused {e.take 300}"}"
    match r4 with
    | .ok _ => fails := fails ++ ["the first graceful delete of the master was accepted (it must be handed over first)"]
    | .error e =>
      if !containsSubstr e "handing the partition over" then
        fails := fails ++ [s!"the first graceful delete of the master was refused, but not as a handover request: {e.take 200}"]
      else
        let mut accepted := false
        let mut tries := 0
        let mUid4 ← uidOf p.master.name
        while !accepted && tries < 60 do
          IO.sleep 3000
          tries := tries + 1
          match ← kubectlLong 60 ["delete", "pod", p.master.name, "-n", ns, "--wait=false"] with
          | .ok _ => accepted := true
          | .error _ => pure ()
        let opLog ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000
        let lines := opLog.splitOn "\n"
        let doneIdx := lines.findIdx? (containsSubstr · "HANDOVER p0 done")
        let allowIdx := lines.findIdx? fun l => containsSubstr l s!"allowed DELETE pods {p.master.name} (uid {mUid4}"
        c.event s!"graceful delete of the master: accepted after {tries} retries={accepted}; handover done at log line {doneIdx}, delete allowed at line {allowIdx}"
        if !accepted then fails := fails ++ ["the retried graceful delete of the master was never accepted (no handover completed?)"]
        else match doneIdx, allowIdx with
          | some d, some a => if a < d then fails := fails ++ ["the master's delete was allowed before its handover completed"]
          | none, _ => fails := fails ++ ["no handover completed before the master's delete was allowed"]
          | _, none => fails := fails ++ ["the node guard did not log allowing the handed-over master's delete"]
    let logs ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 20000
    for x in (logs.splitOn "\n").filter (fun x => containsSubstr x "NODE GUARD") do c.art "node-guard.txt" x
    IO.eprintln s!"# [{c.test}] node guard: {if fails.isEmpty then "every check held" else String.intercalate "; " fails}"
    if fails.isEmpty then return .pass else return .fail (String.intercalate "; " fails)

/-- the pod's UID and whether it carries the serving label ("" = unreadable) -/
private def podUidServing (c : Ctx) (pod : String) : IO (String × Bool) := do
  match ← kubectl ["get", "pod", pod, "-n", c.cfg.«namespace», "-o",
      "jsonpath={.metadata.uid} {.metadata.labels.flare\\.gree\\.net/serving}"] with
  | .ok o =>
    let ws := (o.trim.splitOn " ").filter (· != "")
    return (ws.head?.getD "", ws.length ≥ 2)
  | .error _ => return ("", false)

/-- C3: the partition has fewer real copies than minCopies (2 vs 3): cordon +
    drain of the replica's worker never starts a move; the drain's evictions
    are held (it times out), the replica keeps its pod, its role and the
    serving label, and the move is reported blocked. Uncordon ends it. -/
def cordonBlockedTest (c : Ctx) (cond : String := "C3: minCopies 3 on a 2-copy pair; cordon + drain (90 s) of the replica's worker")
    (reason : Option String := none) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions [cond]
    let ns := c.cfg.«namespace»
    let (uid0, _) ← podUidServing c p.replica.name
    if uid0.isEmpty then return .fail (notSetUp s!"the uid of {p.replica.name} is unreadable")
    let mut fails : List String := []
    match ← kubectl ["cordon", p.replica.node] with
    | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => pure ()
    let stem ← startDrain p.replica.node 90
    discard <| waitForCondition "the drain ended" 150 (return (← drainResult stem).isSome)
    let drain ← drainResult stem
    match drain with
    | some (rc, out) =>
      for l in out.splitOn "\n" do c.art "drain.txt" l
      c.event s!"drain rc={rc}"
      if rc == "0" then fails := fails ++ ["the drain completed: the eviction of a pod whose move cannot start was allowed"]
    | none => fails := fails ++ ["the drain did not end within 150 s"]
    let (uid1, serving1) ← podUidServing c p.replica.name
    if uid1 != uid0 then fails := fails ++ [s!"{p.replica.name} was replaced ({uid0} -> {uid1})"]
    if !serving1 then fails := fails ++ [s!"{p.replica.name} lost the serving label"]
    let logs ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000
    for x in (logs.splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "NODE GUARD") do c.art "cordon-move.txt" x
    if containsSubstr logs s!"NODE MOVE started: {p.replica.name}" then
      fails := fails ++ [s!"a move of {p.replica.name} started with fewer copies than minCopies"]
    let ev ← match ← kubectl ["get", "events", "-n", ns, "--field-selector", "reason=FlareCordonMoveBlocked", "-o", "jsonpath={.items[*].message}"] with
      | .ok o => pure o
      | .error _ => pure ""
    c.event s!"blocked events: {ev.take 300}"
    if !containsSubstr ev p.replica.name then fails := fails ++ ["no FlareCordonMoveBlocked event names the replica"]
    if let some r := reason then
      if !containsSubstr ev r then fails := fails ++ [s!"the FlareCordonMoveBlocked event does not give the reason \"{r}\""]
    uncordon p.replica.node
    if !(← waitForCondition "the pair is still redundant after the uncordon" 120 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the uncordon"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- C4: uncordon BEFORE the move is released cancels it: the replica, already a
    proxy out of the clients' Service, gets the serving label back, keeps its
    pod (same UID) and is a synced replica again. No drain runs. -/
def cordonCancelTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    c.conditions ["C4: minCopies 2; cordon of the replica's worker, uncordon once the move is proxied (no drain)"]
    let ns := c.cfg.«namespace»
    let (uid0, _) ← podUidServing c p.replica.name
    if uid0.isEmpty then return .fail (notSetUp s!"the uid of {p.replica.name} is unreadable")
    let opLogs := do return (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000)
    match ← kubectl ["cordon", p.replica.node] with
    | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => pure ()
    let proxied ← waitForCondition s!"the move of {p.replica.name} is proxied" 180 do
      return containsSubstr (← opLogs) s!"NODE MOVE {p.replica.name}@{p.replica.node}: pending -> proxied"
    uncordon p.replica.node
    c.event s!"uncordoned {p.replica.node} (move proxied={proxied})"
    if !proxied then return .fail (notSetUp s!"the move of {p.replica.name} never reached proxied within 180 s")
    let logs0 ← opLogs
    if containsSubstr logs0 s!"NODE MOVE {p.replica.name}@{p.replica.node}: unserved -> released" then
      return .fail (notSetUp "the move was released before the uncordon: the cancel case was not exercised")
    let mut fails : List String := []
    let cancelled ← waitForCondition s!"the move of {p.replica.name} is cancelled" 120 do
      return ((← opLogs).splitOn "\n").any fun l =>
        containsSubstr l s!"NODE MOVE {p.replica.name}@{p.replica.node}:" && containsSubstr l "-> cancelled"
    if !cancelled then fails := fails ++ ["no cancel of the move was logged after the uncordon"]
    let back ← waitForCondition s!"{p.replica.name} serves again" 120 do
      return (← podUidServing c p.replica.name).2
    if !back then fails := fails ++ [s!"{p.replica.name} did not get the serving label back"]
    let (uid1, _) ← podUidServing c p.replica.name
    if uid1 != uid0 then fails := fails ++ [s!"{p.replica.name} was replaced ({uid0} -> {uid1}) although the move was cancelled"]
    if !(← waitForCondition "the pair is redundant again" 300 (redundant c none)) then
      fails := fails ++ ["the replica did not become a synced replica again"]
    for x in ((← opLogs).splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "serving label") do c.art "cordon-move.txt" x
    if (← opLogs).splitOn "\n" |>.any (fun l => containsSubstr l s!"NODE MOVE {p.replica.name}@" && containsSubstr l "-> released") then
      fails := fails ++ ["the move was released after the uncordon"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- Common start of C5-C8: the operator settled and a healthy pair. -/
private def cordonPrecond (c : Ctx) : IO (Except String Placement) := do
  match ← c.placement with
  | .error e => return .error e
  | .ok p =>
    if !(← operatorSettled c) then
      return .error (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .error (notSetUp "the cluster did not start this test with a healthy pair")
    return .ok p

/-- C5: the successor cannot catch up (master <-> replica cut): cordon + drain
    of the master's worker. The handover aborts and is never completed, the
    master stays the master on the same pod, the drain's evictions stay held
    (it times out). After the cut is removed and the node uncordoned the pair
    is redundant again. -/
def cordonNoSuccessorTest (c : Ctx) : IO TestResult := do
  match ← cordonPrecond c with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["C5: minCopies 2; master <-> replica cut, then cordon + drain (120 s) of the master's worker"]
    let ns := c.cfg.«namespace»
    let (uid0, _) ← podUidServing c p.master.name
    let rules := podCutRules (← kindNodes) p.master.ip p.replica.ip
    match ← installCuts rules with
    | .error (why, part) => removeCuts part; return .fail (notSetUp s!"could not cut master <-> replica: {why}")
    | .ok installed =>
      let mut fails : List String := []
      try
        -- writes the replica cannot receive: without them the cut leaves it
        -- current and the handover is safe (41211321783: no write was made,
        -- the handover proved the drain and completed)
        let acked ← writeKeys c.cfg.debugPod ns p.master.ip c.cfg.flarePort "c5_cut" 20
        c.event s!"{acked}/20 writes acknowledged by the master during the cut"
        if acked == 0 then return .fail (notSetUp "the master acknowledged no write during the cut")
        match ← kubectl ["cordon", p.master.node] with
        | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
        | .ok _ => pure ()
        let stem ← startDrain p.master.node 120
        discard <| waitForCondition "the drain ended" 180 (return (← drainResult stem).isSome)
        match ← drainResult stem with
        | some (rc, out) =>
          for l in out.splitOn "\n" do c.art "drain.txt" l
          c.event s!"drain rc={rc}"
          if rc == "0" then fails := fails ++ ["the drain completed: the master's eviction was allowed although its successor could not catch up"]
        | none => fails := fails ++ ["the drain did not end within 180 s"]
        let logs ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000
        for x in (logs.splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "HANDOVER" || containsSubstr x "NODE GUARD") do c.art "cordon-move.txt" x
        -- held before it starts (forwards dropped to the successor) or
        -- aborted: either way never done
        if (logs.splitOn "\n").any fun l => containsSubstr l "HANDOVER" && containsSubstr l " done in " then
          fails := fails ++ ["a handover completed although its successor could not catch up"]
        let (uid1, _) ← podUidServing c p.master.name
        if uid1 != uid0 then fails := fails ++ [s!"{p.master.name} was replaced ({uid0} -> {uid1})"]
        match (← c.roles).bind (·.1) with
        | some m => if m != p.master.name then fails := fails ++ [s!"the master moved to {m} although its successor could not catch up"]
        | none => fails := fails ++ ["partition 0 has no master"]
      finally
        removeCuts installed
        uncordon p.master.node
      if !(← waitForCondition "the pair is redundant after the cut and the cordon end" 300 (redundant c none)) then
        fails := fails ++ ["the pair is not redundant after the cut and the cordon were removed"]
      return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- C6: the operator restarts in the middle of a move (replica's worker
    cordoned, move proxied). The new operator resumes the SAME move from
    status.nodeMoves (no second move of the pod), and a drain then completes
    with the pod recreated elsewhere. -/
def cordonOperatorRestartTest (c : Ctx) : IO TestResult := do
  match ← cordonPrecond c with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["C6: minCopies 2; cordon of the replica's worker, the operator pod deleted once the move is proxied, then a drain"]
    let ns := c.cfg.«namespace»
    let (uid0, _) ← podUidServing c p.replica.name
    let opLogs := do return (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000)
    match ← kubectl ["cordon", p.replica.node] with
    | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => pure ()
    let mut fails : List String := []
    try
      let proxied ← waitForCondition s!"the move of {p.replica.name} is proxied" 180 do
        return containsSubstr (← opLogs) s!"NODE MOVE {p.replica.name}@{p.replica.node}: pending -> proxied"
      if !proxied then return .fail (notSetUp s!"the move of {p.replica.name} never reached proxied")
      let before ← opLogs
      for x in (before.splitOn "\n").filter (containsSubstr · "NODE MOVE") do c.art "operator-before.txt" x
      let ids := (before.splitOn "\n").filterMap fun l =>
        if containsSubstr l s!"NODE MOVE started: {p.replica.name}" then (l.splitOn "request ").getLast? else none
      let opPods ← getPodNames s!"app={c.cfg.operatorName}" ns
      for op in opPods do discard <| kubectl ["delete", "pod", op, "-n", ns, "--wait=false"]
      c.event s!"operator pod(s) {opPods} deleted mid-move (request {ids})"
      let back ← waitForCondition "a new operator pod runs" 240 do
        let now ← getPodNames s!"app={c.cfg.operatorName}" ns
        return !now.isEmpty && now.all (!opPods.contains ·) && (← kubectlRolloutStatus s!"deployment/{c.cfg.operatorName}" ns 5)
      if !back then return .fail "no new operator pod came up within 240 s"
      let released ← waitForCondition s!"the new operator releases the move of {p.replica.name}" 300 do
        return containsSubstr (← opLogs) s!"NODE MOVE {p.replica.name}@{p.replica.node}:" && containsSubstr (← opLogs) "-> released"
      let after ← opLogs
      for x in (after.splitOn "\n").filter (containsSubstr · "NODE MOVE") do c.art "operator-after.txt" x
      if !released then fails := fails ++ ["the new operator did not carry the move to released within 300 s"]
      if (after.splitOn "\n").any (containsSubstr · s!"NODE MOVE started: {p.replica.name}") then
        fails := fails ++ ["the new operator started a second move of the pod instead of resuming the recorded one"]
      let stem ← startDrain p.replica.node 300
      discard <| waitForCondition "the drain ended" 360 (return (← drainResult stem).isSome)
      match ← drainResult stem with
      | some (rc, out) =>
        for l in out.splitOn "\n" do c.art "drain.txt" l
        if rc != "0" then fails := fails ++ [s!"the drain did not complete after the release (rc {rc})"]
      | none => fails := fails ++ ["the drain did not end within 360 s"]
      let moved ← waitForCondition s!"{p.replica.name} recreated off {p.replica.node}" 300 do
        let ps := (← c.pods).getD []
        return ps.any fun (r : PodRow) => r.name == p.replica.name && r.uid != uid0 && r.node != p.replica.node && r.ready
      if !moved then fails := fails ++ [s!"{p.replica.name} was not recreated on another worker"]
    finally
      uncordon p.replica.node
    if !(← waitForCondition "the pair is redundant again" 300 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the move"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- C7 (option B, user decision 2026-11-01): both workers that hold a flared
    pod are cordoned at once (no drain), two copies, minCopies 2. A copy on
    ANOTHER cordoned node counts, so the replica's move starts — with the
    warning FlareCordonMoveOnCordonedCopy (its only other copy, the master, is
    on a cordoned node) — and it is recreated on the free third worker. The
    master's move then hands over to it: the replica's pod becomes the
    master. The old master's pod cannot be placed (required anti-affinity,
    the free worker is taken) until the uncordons; then the pair is
    redundant again. -/
def cordonTwoNodesTest (c : Ctx) : IO TestResult := do
  match ← cordonPrecond c with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["C7: minCopies 2; the master's and the replica's workers cordoned together (no drain)"]
    let ns := c.cfg.«namespace»
    let opLogs := do return (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000)
    let (uidR, _) ← podUidServing c p.replica.name
    for n in [p.master.node, p.replica.node] do discard <| kubectl ["cordon", n]
    let mut fails : List String := []
    try
      let events := fun (reason : String) => do
        match ← kubectl ["get", "events", "-n", ns, "--field-selector", s!"reason={reason}", "-o", "jsonpath={.items[*].message}"] with
        | .ok o => pure o
        | .error _ => pure ""
      let warned ← waitForCondition s!"the move of {p.replica.name} starts with the warning" 180 do
        return containsSubstr (← events "FlareCordonMoveOnCordonedCopy") p.replica.name
      c.event s!"warning events: {(← events "FlareCordonMoveOnCordonedCopy").take 400}"
      if !warned then fails := fails ++ [s!"no FlareCordonMoveOnCordonedCopy warning for {p.replica.name} within 180 s (the replica's move did not start, or started without the warning)"]
      let moved ← waitForCondition s!"{p.replica.name} recreated off the cordoned workers" 420 do
        let ps := (← c.pods).getD []
        return ps.any fun (r : PodRow) => r.name == p.replica.name && r.uid != uidR
          && r.node != p.replica.node && r.node != p.master.node && r.ready
      if !moved then fails := fails ++ [s!"{p.replica.name} was not recreated on the free worker within 420 s"]
      let handed ← waitForCondition s!"the master's move hands over to {p.replica.name}" 420 do
        return (← c.roles).bind (·.1) == some p.replica.name
      if !handed then fails := fails ++ [s!"the master did not move to {p.replica.name} (on the uncordoned worker) within 420 s"]
      for x in ((← opLogs).splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "HANDOVER") do c.art "cordon-move.txt" x
    finally
      for n in [p.master.node, p.replica.node] do uncordon n
    if !(← waitForCondition "the pair is redundant again" 420 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the cordons were removed"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- the restart count of the pod's flared container -/
def podRestartCount (c : Ctx) (pod : String) : IO (Option Nat) := do
  match ← kubectl ["get", "pod", pod, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.containerStatuses[0].restartCount}"] with
  | .ok o => return o.trim.toNat?
  | .error _ => return none

/-- the pod's flared container is ready -/
def podContainerReady (c : Ctx) (pod : String) : IO Bool := do
  match ← kubectl ["get", "pod", pod, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.containerStatuses[0].ready}"] with
  | .ok o => return o.trim == "true"
  | .error _ => return false

/-- C9 (review of 09ce11a): the quiet check survives a flared restart. The
    replica's worker is cordoned while a client holds a connection to the
    replica (so the move cannot be released); once its serving label is
    removed, flared is restarted in the pod (its request counter starts at 0)
    and one request is sent to the new process. The move must not be released
    until a full quiet interval (10 s) after that request: the restarted
    process's counter, below the old one, starts the window again. -/
def cordonRestartQuietTest (c : Ctx) : IO TestResult := do
  match ← cordonPrecond c with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["C9: minCopies 2; cordon of the replica's worker with a client connection held, flared restarted after the serving label is removed, one request to the new process (no drain)"]
    let ns := c.cfg.«namespace»
    let opLogs := do return (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000)
    let released := do
      return ((← opLogs).splitOn "\n").any fun l => containsSubstr l s!"NODE MOVE {p.replica.name}@" && containsSubstr l "-> released"
    -- a held client connection keeps curr_connections > 0: never released
    match ← execInDebugPod c.cfg.debugPod ns s!"setsid sh -c 'sleep 900 | nc {p.replica.ip} {c.cfg.flarePort}' >/dev/null 2>&1 < /dev/null &" with
    | .error e => return .fail (notSetUp s!"could not hold a client connection: {e.take 200}")
    | .ok _ => pure ()
    let mut fails : List String := []
    try
      match ← kubectl ["cordon", p.replica.node] with
      | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
      | .ok _ => pure ()
      let unlabeled ← waitForCondition s!"the serving label of {p.replica.name} is removed" 180 do
        return containsSubstr (← opLogs) s!"NODE MOVE {p.replica.name}: serving label removed"
      if !unlabeled then return .fail (notSetUp "the serving label was never removed")
      if ← released then return .fail (notSetUp "the move was released while a client connection was held: the restart case was not exercised")
      let restarts0 := (← podRestartCount c p.replica.name).getD 0
      match ← kubectl ["exec", "-n", ns, p.replica.name, "--", "sh", "-c", "kill -TERM 1"] with
      | .error e => return .fail (notSetUp s!"could not restart flared in {p.replica.name}: {e.take 200}")
      | .ok _ => pure ()
      let back ← waitForCondition s!"flared in {p.replica.name} restarted and answers" 120 do
        let r := (← podRestartCount c p.replica.name).getD 0
        return r > restarts0 && (← podContainerReady c p.replica.name)
      if !back then return .fail (notSetUp "flared did not restart")
      if ← released then
        c.event "released before the request to the new process"
      -- one request to the NEW process, then watch the move every second
      let ok ← memcachedSet c.cfg.debugPod ns p.replica.ip c.cfg.flarePort "c9_after_restart" "v"
      let t0 ← IO.monoMsNow
      c.event s!"request to the restarted flared: stored={ok}"
      let mut releasedAt : Option Nat := none
      for _ in [0:60] do
        if ← released then
          releasedAt := some ((← IO.monoMsNow) - t0)
          break
        IO.sleep 1000
      c.event s!"released {releasedAt.map (s!"{·} ms") |>.getD "not within 60 s"} after the request"
      match releasedAt with
      | some ms => if ms < 8000 then fails := fails ++ [s!"the move was released {ms} ms after a request to the restarted flared (quiet interval 10 s): the old counter baseline hid it"]
      | none => pure ()
      for x in ((← opLogs).splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE") do c.art "cordon-move.txt" x
    finally
      discard <| execInDebugPod c.cfg.debugPod ns "pkill -f 'sleep 900' || true"
      uncordon p.replica.node
    if !(← waitForCondition "the pair is redundant again" 600 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the uncordon"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- C8: the operator is away (scaled to 0): the node guard webhook fails
    closed, so cordon + drain of the replica's worker cannot evict it; the
    replica keeps its pod. The operator comes back and the pair is redundant. -/
def cordonNoOperatorTest (c : Ctx) : IO TestResult := do
  match ← cordonPrecond c with
  | .error e => return .fail e
  | .ok p =>
    c.conditions ["C8: the operator scaled to 0, then cordon + drain (90 s) of the replica's worker"]
    let ns := c.cfg.«namespace»
    let (uid0, _) ← podUidServing c p.replica.name
    match ← kubectl ["scale", "deployment", c.cfg.operatorName, "-n", ns, "--replicas=0"] with
    | .error e => return .fail (notSetUp s!"could not scale the operator to 0: {e.take 200}")
    | .ok _ => pure ()
    let mut fails : List String := []
    try
      let gone ← waitForCondition "the operator pods are gone" 120 do
        return (← getPodNames s!"app={c.cfg.operatorName}" ns).isEmpty
      if !gone then return .fail (notSetUp "the operator pods did not go away")
      match ← kubectl ["cordon", p.replica.node] with
      | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
      | .ok _ => pure ()
      let stem ← startDrain p.replica.node 90
      discard <| waitForCondition "the drain ended" 150 (return (← drainResult stem).isSome)
      match ← drainResult stem with
      | some (rc, out) =>
        for l in out.splitOn "\n" do c.art "drain.txt" l
        c.event s!"drain rc={rc}"
        if rc == "0" then fails := fails ++ ["the drain completed with no operator: the eviction was not refused"]
      | none => fails := fails ++ ["the drain did not end within 150 s"]
      let (uid1, _) ← podUidServing c p.replica.name
      if uid1 != uid0 then fails := fails ++ [s!"{p.replica.name} was evicted with no operator ({uid0} -> {uid1})"]
    finally
      discard <| kubectl ["scale", "deployment", c.cfg.operatorName, "-n", ns, "--replicas=1"]
      uncordon p.replica.node
    discard <| kubectlRolloutStatus s!"deployment/{c.cfg.operatorName}" ns 300
    if !(← waitForCondition "the pair is redundant again" 300 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the operator came back"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-! ## C10: a cordon move that goes stuck (risk B13, flare-risk-cordon-stuck) -/

/-- One move of the FlareCluster's `status.nodeMoves` as the harness reads it. -/
private structure MoveRow where
  id : String
  pod : String
  uid : String
  phase : String
  stuck : Bool
  held : Bool
  reason : String
  deriving Repr

private def MoveRow.label (m : MoveRow) : String :=
  s!"{m.id} {m.pod} (uid {m.uid.take 8}) phase {m.phase} stuck {m.stuck} held {m.held}{if m.reason.isEmpty then "" else s!" ({m.reason.take 300})"}"

/-- `status.nodeMoves.moves` of the cluster's CR (`none` = unreadable). -/
private def nodeMoveRows (c : Ctx) : IO (Option (List MoveRow)) := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .status.nodeMoves.moves[*]}{.id}|{.pod}|{.podUid}|{.phase}|{.stuck}|{.held}|{.reason}{\"\\n\"}{end}"] with
  | .error _ => return none
  | .ok out =>
    return some ((out.splitOn "\n").filterMap fun l =>
      match l.splitOn "|" with
      | i :: p :: u :: ph :: s :: h :: rest =>
        if i.trim.isEmpty then none
        else some ({ id := i.trim, pod := p, uid := u, phase := ph, stuck := s == "true", held := h == "true",
                     reason := String.intercalate "|" rest } : MoveRow)
      | _ => none)

/-- The move of `pod` recorded for the incarnation `uid` (the latest one). -/
private def moveOf (rows : List MoveRow) (pod uid : String) : Option MoveRow :=
  (rows.filter fun r => r.pod == pod && r.uid == uid).getLast?

/-- Log `status.nodeMoves` with a timestamp; the rows read (`[]` = unreadable). -/
private def logMoves (c : Ctx) (tag : String) : IO (List MoveRow) := do
  match ← nodeMoveRows c with
  | none => c.event s!"{tag}: status.nodeMoves unreadable"; return []
  | some rs =>
    c.event s!"{tag}: status.nodeMoves = {if rs.isEmpty then "(none)" else String.intercalate " ; " (rs.map MoveRow.label)}"
    return rs

/-- One operator metric (integer part; gauges render as floats), scraped from
    the operator's /metrics through the debug pod; `none` = unreadable. -/
private def operatorMetric (c : Ctx) (name : String) : IO (Option Nat) := do
  let some ip := ((← getPodIps s!"app={c.cfg.operatorName}" c.cfg.«namespace»).filter (!·.trim.isEmpty)).head? | return none
  match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace» s!"printf 'GET /metrics HTTP/1.0\\r\\nHost: x\\r\\n\\r\\n' | nc -w 3 {ip.trim} 9090" with
  | .error _ => return none
  | .ok out =>
    return (out.splitOn "\n").findSome? fun line =>
      let t := line.trim
      if t.startsWith (name ++ "{") || t.startsWith (name ++ " ") then
        ((t.splitOn " ").getLast?.map fun v => ((v.trim.splitOn ".").headD v.trim)).bind String.toNat?
      else none

/-- (type, message) of the namespace's Events with `reason`. -/
private def eventsOf (c : Ctx) (reason : String) : IO (List (String × String)) := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", s!"reason={reason}", "-o",
      "jsonpath={range .items[*]}{.type}|{.message}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok o =>
    return (o.splitOn "\n").filterMap fun l =>
      match l.splitOn "|" with
      | t :: rest => if t.trim.isEmpty then none else some (t.trim, String.intercalate "|" rest)
      | [] => none

/-- A master and TWO active replicas of partition 0, all Ready and not
    deleting, on three different workers, each replica on the master's
    history and read-eligible (as `redundant`): (master, replica A, replica
    B), the replicas by name. -/
private def trio (c : Ctx) : IO (Option (PodRow × PodRow × PodRow)) := do
  let some ps ← c.pods | return none
  let some (some m, rs) ← c.roles | return none
  let v ← c.nodeView
  let activeR := rs.filter fun r => v.any fun e => podOfFqdn e.fqdn == r && e.state == 0
  let some mp := ps.find? (·.name == m) | return none
  let rps := (activeR.filterMap fun r => ps.find? (·.name == r)).toArray.qsort (fun a b => a.name < b.name) |>.toList
  match rps with
  | [a, b] =>
    let all := [mp, a, b]
    if !(all.all fun p => p.ready && !p.deleting && !p.ip.isEmpty) then return none
    if (all.map (·.node)).eraseDups.length != 3 then return none
    let some mo ← c.stats mp.ip | return none
    for r in [a, b] do
      let some ro ← c.stats r.ip | return none
      let sameHistory := (statOf mo "rocksdb_source_epoch").isSome && statOf mo "rocksdb_source_epoch" == statOf ro "rocksdb_source_epoch"
      let eligible := statOf ro "repl_read_source_eligible" == some "1"
        && (statOf ro "repl_read_source_state").all (· == "eligible")
      if !(sameHistory && eligible) then return none
    return some (mp, a, b)
  | _ => return none

/-- C10 (risk B13, flare-risk-cordon-stuck; review): a cordon move goes STUCK
    on the real path and does not stop the next move. Three copies (a master
    and two replicas, one per worker), minCopies 2, the unserved deadline
    shortened to 60 s for this scenario. A client keeps a TCP connection open
    to replica A, and A's worker is cordoned: the move goes proxied ->
    unserved and cannot be released (curr_connections never drops to 0);
    past 60 s it is marked stuck (phase kept, held), with a Warning
    FlareCordonMoveStuck and flare_operator_cordon_moves_stuck >= 1. A drain
    of that worker is refused (429, it retries and times out) and the pod
    keeps its UID; the move is never released. Replica B's worker is then
    cordoned: a NEW move of B starts and completes (B released, recreated on
    its uncordoned worker and served again) while A's stays stuck. Even with
    the connection closed the stuck move is not released; the uncordon
    cancels it, A gets the serving label back on the same pod, and the
    partition has three synced copies again. A write load runs throughout:
    0 errors, 0 acknowledged writes missing. -/
def cordonStuckTest (c : Ctx) : IO TestResult := do
  if !(← operatorSettled c) then
    return .fail (notSetUp "the operator did not finish its startup grace period")
  let found ← IO.mkRef (none : Option (PodRow × PodRow × PodRow))
  discard <| waitForCondition "a master and two synced replicas on three workers" 300 do
    let t ← trio c
    found.set t
    return t.isSome
  let some (m, ra, rb) ← found.get
    | return .fail (notSetUp "the cluster did not start this test with a master and two synced replicas on three workers")
  let ns := c.cfg.«namespace»
  c.conditions ["C10: 1 partition x 3 copies (master + 2 replicas, one per worker), minCopies 2, FLARE_NODE_REPLACEMENT_UNSERVED_TIMEOUT_SECONDS=60 (nodeReplacement.unservedTimeoutSeconds); a client connection held to replica A, A's worker cordoned (move -> unserved -> stuck), drain (90 s) of A's worker, then replica B's worker cordoned (the next move); the connection closed, the uncordons; write load 2 x 50/s via the partition Service + 1 x 50/s via the all-pods Service",
    s!"master {m.name}@{m.node}; replica A (stuck) {ra.name}@{ra.node} uid {ra.uid}; replica B (next move) {rb.name}@{rb.node} uid {rb.uid}"]
  let opLogs : IO String := kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000
  let logHas := fun (needles : List String) => do
    return ((← opLogs).splitOn "\n").any fun l => needles.all (containsSubstr l ·)
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok () => pure ()
  let labelled ← waitForCondition "every flared pod carries the serving label" 120 do
    match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app=flare,cluster={c.cfg.name},flare.gree.net/serving=true", "-o", "jsonpath={.items[*].metadata.name}"] with
    | .ok o => return ((o.trim.splitOn " ").filter (!·.isEmpty)).length == c.cfg.replicas * c.cfg.partitions
    | .error _ => return false
  if !labelled then return .fail (notSetUp "the operator did not label every pod serving")
  let stuckPeerHost := s!"{c.cfg.name}-nodes-external.{ns}.svc.cluster.local"
  let control ← match ← c.latencyControl [("svc", svcHost c, 2, 50), ("peer", stuckPeerHost, 1, 50)] 30 with
    | .error e => return .fail (notSetUp s!"latency control: {e}")
    | .ok r => pure r
  if !(← c.startLoad "svc" (svcHost c) 2 50) then return .fail (notSetUp "the client-path load did not start")
  if !(← c.startLoad "peer" stuckPeerHost 1 50) then
    return .fail (notSetUp "the proxy-path load did not start")
  -- the held client connection: curr_connections of A never drops to 0. It
  -- sends `version` every 5 s: flared closes a client connection idle for
  -- its client idle timeout (net_read_timeout, 600 s; it was 30 s in the k8s
  -- build when an idle one was closed before the 60 s deadline and the move
  -- was released, 41352662024)
  let holdTag := "flare-e2e-hold-3607"
  let closeHold : IO Unit := do
    discard <| execInDebugPod c.cfg.debugPod ns s!"pkill -f '{holdTag}' ; pkill -f 'nc {ra.ip} {c.cfg.flarePort}' ; true"
  match ← execInDebugPod c.cfg.debugPod ns s!"setsid sh -c ': {holdTag}; while :; do printf \"version\\r\\n\"; sleep 5; done | nc {ra.ip} {c.cfg.flarePort}' >/dev/null 2>&1 < /dev/null &" with
  | .error e => return .fail (notSetUp s!"could not hold a client connection: {e.take 200}")
  | .ok _ => pure ()
  IO.sleep 2000
  let conns := fun (ip : String) => do
    return ((← c.stats ip).bind (statOf · "curr_connections")).getD "unreadable"
  c.event s!"client connection held to {ra.name} ({ra.ip}:{c.cfg.flarePort}); its curr_connections = {← conns ra.ip} (this stats read included)"
  let mut fails : List String := []
  try
    -- 1-3. A's move: unserved, then stuck past the 60 s deadline
    match ← kubectl ["cordon", ra.node] with
    | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => pure ()
    c.event s!"cordoned {ra.node} ({ra.name}) with the client connection held"
    let unserved ← waitForCondition s!"the move of {ra.name} reaches unserved" 240 do
      return (← nodeMoveRows c).any fun rs => (moveOf rs ra.name ra.uid).any (·.phase == "unserved")
    let tUnserved ← IO.monoMsNow
    discard <| logMoves c "unserved"
    if !unserved then return .fail (notSetUp s!"the move of {ra.name} never reached unserved within 240 s")
    let stuck ← waitForCondition s!"the move of {ra.name} is marked stuck" 240 do
      return (← nodeMoveRows c).any fun rs => (moveOf rs ra.name ra.uid).any (·.stuck)
    let tStuck ← IO.monoMsNow
    let rows ← logMoves c "stuck"
    c.event s!"stuck observed {(tStuck - tUnserved) / 1000} s after unserved was observed (deadline 60 s); {ra.name} curr_connections = {← conns ra.ip}"
    if !stuck then
      for x in ((← opLogs).splitOn "\n").filter (containsSubstr · "NODE MOVE") do c.art "cordon-move.txt" x
      return .fail s!"the move of {ra.name} was not marked stuck within 240 s of reaching unserved (unservedTimeoutSeconds 60)"
    if tStuck - tUnserved < 45000 then
      fails := fails ++ [s!"the move was marked stuck {(tStuck - tUnserved) / 1000} s after unserved: before its 60 s deadline"]
    match moveOf rows ra.name ra.uid with
    | none => fails := fails ++ ["the stuck move is not in status.nodeMoves"]
    | some mv =>
      if mv.phase != "unserved" then fails := fails ++ [s!"the stuck move left unserved (phase {mv.phase})"]
      if !mv.held then fails := fails ++ ["the stuck move is not held"]
      if !containsSubstr mv.reason "STUCK in unserved" then fails := fails ++ [s!"the stuck move's reason is not a STUCK in unserved: {mv.reason.take 200}"]
      if !containsSubstr mv.reason "open connection" then fails := fails ++ [s!"the stuck move's reason does not name the open client connection: {mv.reason.take 200}"]
    if !(← logHas [s!"NODE MOVE {ra.name}@{ra.node}: STUCK in unserved"]) then
      fails := fails ++ ["no STUCK line for the move was logged by the operator"]
    let evOk ← waitForCondition s!"a Warning FlareCordonMoveStuck names {ra.name}" 60 do
      return (← eventsOf c "FlareCordonMoveStuck").any fun (t, msg) => t == "Warning" && containsSubstr msg ra.name
    c.event s!"FlareCordonMoveStuck events: {(← eventsOf c "FlareCordonMoveStuck").map (fun (t, msg) => s!"{t}: {msg.take 300}")}"
    if !evOk then fails := fails ++ [s!"no Warning event FlareCordonMoveStuck names {ra.name}"]
    let gaugeOk ← waitForCondition "flare_operator_cordon_moves_stuck >= 1" 60 do
      return (← operatorMetric c "flare_operator_cordon_moves_stuck").any (· ≥ 1)
    c.event s!"flare_operator_cordon_moves_stuck = {← operatorMetric c "flare_operator_cordon_moves_stuck"}"
    if !gaugeOk then fails := fails ++ ["flare_operator_cordon_moves_stuck did not read >= 1"]
    -- 4. the held pod is never released: a drain of its worker is refused
    -- (429: kubectl retries) and times out; the pod keeps its UID
    let stem ← startDrain ra.node 90
    c.event s!"drain of {ra.node} started (timeout 90 s)"
    discard <| waitForCondition "the drain ended" 150 (return (← drainResult stem).isSome)
    match ← drainResult stem with
    | some (rc, out) =>
      for l in out.splitOn "\n" do c.art "drain.txt" l
      let retries := (out.splitOn "\n").filter fun l => containsSubstr l "will retry" && containsSubstr l ra.name
      c.event s!"drain rc={rc}; {retries.length} eviction(s) of {ra.name} refused for a retry; last: {(retries.getLast?.getD "-").take 300}"
      if rc == "0" then fails := fails ++ ["the drain completed: the stuck move's pod was evicted"]
      if retries.length < 2 then fails := fails ++ [s!"only {retries.length} refused-and-retried eviction(s) of {ra.name} in the drain output (429 expected for its whole length)"]
      if !(retries.any (containsSubstr · "phase unserved")) then fails := fails ++ ["the drain's refusals do not name the move's unserved phase"]
    | none => fails := fails ++ ["the drain did not end within 150 s"]
    let (uidA1, servingA1) ← podUidServing c ra.name
    c.event s!"after the drain: {ra.name} uid {uidA1} serving {servingA1}"
    if uidA1 != ra.uid then fails := fails ++ [s!"{ra.name} was replaced or deleted while its move was stuck ({ra.uid} -> {uidA1})"]
    if servingA1 then fails := fails ++ [s!"{ra.name} carries the serving label while its move is stuck"]
    match moveOf ((← logMoves c "after the drain")) ra.name ra.uid with
    | some mv => if mv.phase != "unserved" || !mv.stuck then fails := fails ++ [s!"after the drain the move is {mv.label}, not stuck in unserved"]
    | none => fails := fails ++ ["the stuck move is gone from status.nodeMoves after the drain"]
    -- 5. the next move starts and completes while A's stays stuck
    match ← kubectl ["cordon", rb.node] with
    | .error e => return .fail (notSetUp s!"cordon of the second worker failed: {e.take 200}")
    | .ok _ => pure ()
    c.event s!"cordoned {rb.node} ({rb.name}) while the move of {ra.name} is stuck"
    let started ← waitForCondition s!"a move of {rb.name} starts" 180 do
      return (← nodeMoveRows c).any fun rs => (moveOf rs rb.name rb.uid).isSome
    discard <| logMoves c "next move"
    if !started then
      fails := fails ++ [s!"no move of {rb.name} started within 180 s while the move of {ra.name} was stuck (the stuck move blocked the next one)"]
    else
      let released ← waitForCondition s!"the move of {rb.name} is released" 300 do
        return (← nodeMoveRows c).any fun rs => (moveOf rs rb.name rb.uid).any fun r => ["released", "deleted", "resyncing", "done"].contains r.phase
      discard <| logMoves c "next move released"
      if !released then fails := fails ++ [s!"the move of {rb.name} did not reach released within 300 s"]
      else
        -- the operator deletes the released pod itself (evictWait 60 s); its
        -- replacement cannot be placed while every other worker holds a
        -- flared pod (required anti-affinity) and its own is cordoned
        let gone ← waitForCondition s!"the old pod of {rb.name} is gone" 300 do
          return (← nodeMoveRows c).any fun rs => (moveOf rs rb.name rb.uid).any fun r => ["deleted", "resyncing", "done"].contains r.phase
        discard <| logMoves c "next move deleted"
        if !gone then fails := fails ++ [s!"the released pod {rb.name} was not deleted within 300 s"]
        uncordon rb.node
        c.event s!"uncordoned {rb.node} so the replacement of {rb.name} can be placed"
        let done ← waitForCondition s!"the move of {rb.name} is done" 600 do
          if ← logHas [s!"NODE MOVE {rb.name}@{rb.node}:", "-> done"] then return true
          return (← nodeMoveRows c).any fun rs => (moveOf rs rb.name rb.uid).any (·.phase == "done")
        discard <| logMoves c "next move done"
        if !done then fails := fails ++ [s!"the move of {rb.name} was not done within 600 s"]
    -- A's move is still stuck, its pod still held
    let (uidA2, servingA2) ← podUidServing c ra.name
    match moveOf ((← logMoves c "stuck move after the next move")) ra.name ra.uid with
    | some mv => if mv.phase != "unserved" || !mv.stuck || !mv.held then fails := fails ++ [s!"after the next move the move of {ra.name} is {mv.label}, not stuck and held in unserved"]
    | none => fails := fails ++ ["the stuck move is gone from status.nodeMoves after the next move"]
    if uidA2 != ra.uid || servingA2 then fails := fails ++ [s!"{ra.name} changed while its move was stuck (uid {uidA2}, serving {servingA2})"]
    let g2 ← operatorMetric c "flare_operator_cordon_moves_stuck"
    c.event s!"flare_operator_cordon_moves_stuck = {g2} after the next move"
    if !(g2.any (· ≥ 1)) then fails := fails ++ [s!"flare_operator_cordon_moves_stuck reads {g2} while the move of {ra.name} is stuck"]
    -- 6. the connection closed: a stuck move is still never released
    closeHold
    c.event s!"client connection to {ra.name} closed; curr_connections = {← conns ra.ip} (this stats read included)"
    IO.sleep 30000
    match moveOf ((← logMoves c "30 s after the connection closed")) ra.name ra.uid with
    | some mv => if mv.phase != "unserved" || !mv.stuck then fails := fails ++ [s!"after the connection closed the stuck move became {mv.label}: a stuck move must never be released"]
    | none => fails := fails ++ ["the stuck move is gone from status.nodeMoves after the connection closed"]
    if ← logHas [s!"NODE MOVE {ra.name}@{ra.node}:", "-> released"] then
      fails := fails ++ [s!"the stuck move of {ra.name} was released"]
    -- the uncordon cancels the stuck unserved move; A serves again, same pod
    uncordon ra.node
    c.event s!"uncordoned {ra.node}"
    let cancelled ← waitForCondition s!"the stuck move of {ra.name} is cancelled" 180 do
      return (← nodeMoveRows c).any fun rs => (moveOf rs ra.name ra.uid).any (·.phase == "cancelled")
    discard <| logMoves c "after the uncordon"
    if !cancelled then fails := fails ++ ["the uncordon did not cancel the stuck move"]
    let back ← waitForCondition s!"{ra.name} serves again" 180 do
      return (← podUidServing c ra.name).2
    let (uidA3, _) ← podUidServing c ra.name
    c.event s!"{ra.name} serving label back={back}, uid {uidA3}"
    if !back then fails := fails ++ [s!"{ra.name} did not get the serving label back after the cancel"]
    if uidA3 != ra.uid then fails := fails ++ [s!"{ra.name} was replaced ({ra.uid} -> {uidA3}) although its move was cancelled"]
    let g0 ← waitForCondition "flare_operator_cordon_moves_stuck is 0" 120 do
      return (← operatorMetric c "flare_operator_cordon_moves_stuck") == some 0
    if !g0 then fails := fails ++ [s!"flare_operator_cordon_moves_stuck reads {← operatorMetric c "flare_operator_cordon_moves_stuck"} after the stuck move was cancelled"]
  finally
    closeHold
    uncordon ra.node
    uncordon rb.node
  for x in ((← opLogs).splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE" || containsSubstr x "NODE GUARD" || containsSubstr x "serving label") do c.art "cordon-move.txt" x
  if !(← waitForCondition "a master and two synced replicas again" 600 (return (← trio c).isSome)) then
    fails := fails ++ ["the partition does not have a master and two synced replicas again"]
  -- the write load: 0 errors, no acknowledged write missing
  let svc? ← c.stopLoad "svc" 2
  let peer? ← c.stopLoad "peer" 1
  match svc?, peer? with
  | some svcRes, some peerRes =>
    let ss := loadStats svcRes
    let ps := loadStats peerRes
    c.art "report.txt" (ss.summary "svc")
    c.art "report.txt" (ps.summary "peer")
    c.event (ss.summary "svc")
    c.event (ps.summary "peer")
    if ss.errors + ps.errors > 0 then fails := fails ++ [s!"{ss.errors} + {ps.errors} write errors (svc + peer)"]
    -- client latency: no exception class here (0 errors are required), 2 s ceiling on every request
    let (sl, sLine, sViol) := latencyJudge "svc" svcRes
    let (pl, pLine, pViol) := latencyJudge "peer" peerRes
    for l in [sLine, pLine, latencyIncrement "svc" sl ((control.lookup "svc").getD ss), latencyIncrement "peer" pl ((control.lookup "peer").getD ps)] do
      c.event l
      c.art "latency.txt" l
    for v in sViol.toList ++ pViol.toList do fails := fails ++ [s!"CLIENT LATENCY: {v}"]
    let acks : List WriteRec := ((svcRes.recs ++ peerRes.recs).filter (fun (r : LoadRec) => r.ack)).map (fun (r : LoadRec) => r.toWrite)
    let master := (← c.roles).bind (·.1)
    let copies ← finalCopies c "settled"
    let mut late : List String := []
    for (pod, cp) in copies do
      match cp with
      | none => fails := fails ++ [unobservable s!"the copy of {pod} could not be read"]
      | some d =>
        let n ← recordMissing c pod acks d
        c.event s!"{pod}{if master == some pod then " (master)" else ""}: {n} of {acks.length} acknowledged writes missing"
        if n > 0 then
          if master == some pod then fails := fails ++ [s!"{n} acknowledged writes missing on the master {pod}"]
          else late := late ++ [pod]
    -- a replica gap that a repair fills is delayed, not lost: read it again after 120 s
    if !late.isEmpty then
      IO.sleep 120000
      let copies2 ← finalCopies c "later"
      for pod in late do
        match (copies2.lookup pod).join with
        | none => fails := fails ++ [unobservable s!"the copy of {pod} could not be read 120 s later"]
        | some d =>
          let n ← recordMissing c s!"{pod}-later" acks d
          c.event s!"{pod} 120 s later: {n} acknowledged writes missing"
          if n > 0 then fails := fails ++ [s!"{n} acknowledged writes missing on the replica {pod} 120 s after it settled"]
  | _, _ => fails := fails ++ [unobservable "a load log could not be read or failed its integrity check (never counted as 'no error')"]
  IO.eprintln s!"# [{c.test}] cordon stuck: {if fails.isEmpty then "every check held" else String.intercalate "; " fails}"
  return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- One scenario per suite, each on a FRESH cluster: a scenario that leaves the
    pair broken (e.g. a replica on an older history after S3) no longer makes
    the next one fail on its precondition, and each leg stays well inside the
    job's time limit (runs 40363315500 / 40422801175 were cancelled at 120 min
    with all scenarios in one leg). -/
inductive Scenario where
  | op (o : SwitchOp)
  | gate
  | sigtermHold
  | abortExhaust
  | nodeGuard
  | cordonBlocked
  | cordonCancel
  | cordonNoSuccessor
  | cordonOperatorRestart
  | cordonTwoNodes
  | cordonNoOperator
  | cordonRestartQuiet
  | cordonStuck
  /-- the replica's data is on a node-local PV (kind's local-path) -/
  | cordonPinned
  /-- C1 with a third load of noreply deletes -/
  | cordonMasterNoreply
  /-- keep: volumes whose nodeAffinity names only a zone, a free node in the zone -/
  | cordonKeepZone
  /-- no free node in the volumes' zone (static volumes): nothing is changed
      until a node of the zone appears, then the move runs by itself (keep) -/
  | cordonZoneHold
  /-- reseed: a dynamic Delete class whose volumes are pinned to a zone with no
      free node, the other zone has one -/
  | cordonReseed
  deriving BEq

def Scenario.slug : Scenario → String
  | .op .deleteMaster => "delete"
  | .op .rollingRestart => "rolling"
  | .op .rollBoth => "rollboth"
  | .op .drainMaster => "drain"
  | .op .deleteMasterSaveFail => "savefail"
  | .op .deleteMasterAbortRetry => "abortretry"
  | .op .deleteMasterRollbackLoss => "rollbackloss"
  | .op .deleteMasterLeaseTakeover => "leasetakeover"
  | .op .deleteMasterObserveFail => "observefail"
  | .op .rollingAbortRestart => "rolling-abort-restart"
  | .op .helmUpgrade => "helm-upgrade"
  | .op .cordonMaster => "cordon-master"
  | .op .cordonReplica => "cordon-replica"
  | .gate => "gate"
  | .sigtermHold => "sigterm-hold"
  | .abortExhaust => "abortexhaust"
  | .nodeGuard => "node-guard"
  | .cordonBlocked => "cordon-blocked"
  | .cordonCancel => "cordon-cancel"
  | .cordonNoSuccessor => "cordon-no-successor"
  | .cordonOperatorRestart => "cordon-operator-restart"
  | .cordonTwoNodes => "cordon-two-nodes"
  | .cordonNoOperator => "cordon-no-operator"
  | .cordonRestartQuiet => "cordon-restart-quiet"
  | .cordonStuck => "cordon-stuck"
  | .cordonPinned => "cordon-pinned"
  | .cordonMasterNoreply => "cordon-master-noreply"
  | .cordonKeepZone => "cordon-keep"
  | .cordonReseed => "cordon-reseed"
  | .cordonZoneHold => "cordon-hold"

def Scenario.title : Scenario → String
  | .op .deleteMaster => "(S1) kubectl delete pod of the MASTER under a client-like load: the pod is replaced; 0 write errors, 0 acknowledged writes missing on the final master and replica"
  | .op .rollingRestart => "(S2) rolling restart of the StatefulSet under a client-like load: every pod is replaced; 0 write errors, 0 missing"
  | .op .rollBoth => "(S3) operator Deployment + StatefulSet rollout restart together (helm-upgrade-like, not a helm upgrade) under a client-like load: 0 write errors, 0 missing"
  | .op .drainMaster => "(S4) kubectl drain of the MASTER's worker (no eviction guard) under a client-like load: the drain completes and no flared pod is left there; 0 write errors, 0 missing"
  | .op .deleteMasterAbortRetry => "(S8) kubectl delete pod of the MASTER while it is cut from its successor, under a client-like load: the first handover aborts and either rolls back (V1' committed) or, with the pod terminating (d32a0896), is made again without V1'; the cut is removed, the retry completes; the one-map drain never takes the master; 0 write errors with V1' (bounded no_partition_available only when the operator refused V1': abortNoV1Bound), 0 missing"
  | .op .deleteMasterRollbackLoss => "(S8b) S8 with the operator's pass ended right after the rollback map V1′ is published (a lost lease or failed API call there, test seam), under a client-like load: the rollback still completes and the retry finishes the switch; the master-absent window of the rollback is closed once by the resuming pass (one open, one close, 0 unclosed, below W); 0 write errors, 0 missing"
  | .op .deleteMasterSaveFail => "(S7) kubectl delete pod of the MASTER while the operator cannot save its handover ledger, then an operator restart, under a client-like load: no handover map before its phase is saved; the new operator completes the switch; 0 write errors, 0 missing"
  | .op .deleteMasterObserveFail => "(S11) kubectl delete pod of the MASTER while the operator's handover step cannot read the pods (the FSM can), under a client-like load: the one-map drain does not take the master and nothing is promoted while it lasts; once readable, the ordered handover completes the switch; 0 write errors, 0 missing"
  | .op .rollingAbortRestart => "(S12) rolling restart of the StatefulSet while the old master is cut from its successor, under a client-like load: the rolling's handover of the master aborts on Th and rolls back, the operator restarts (the plan of the handover dies with the process) and the cut is removed once the new operator leads; the new operator closes the orphaned aborted entry ('is not retried') so that the rolling goes on, hands the master over by a later handover and completes within the deadline; 0 write errors, 0 acknowledged writes missing"
  | .op .helmUpgrade => "(H1) REAL helm upgrade of a release installed from the chart with the StatefulSet's RollingUpdate (an older release) to this chart (OnDelete) with a pod template change, under a client-like load: the StatefulSet controller replaces no pod; the operator replaces every pod one at a time, the master after its ordered handover; 0 write errors, 0 missing"
  | .op .deleteMasterLeaseTakeover => "(S10) kubectl delete pod of the MASTER while it is cut from its successor, and the operator's lease taken by another identity mid-handover, under a client-like load: the old leader stops the pass (no FSM step, rolling or send) and exits; the next leader finishes the handover from its ledger; 0 acknowledged writes missing (write errors reported: the operator is away longer than the clients' wait, approved category (a))"
  | .op .cordonMaster => "(C1) kubectl cordon + drain of the MASTER's worker with the node guard and the cordon move under a client-like load: the master is handed over, the pod leaves the clients' Service, the drain's evictions are held until the move releases it, the pod is recreated on another worker; 0 write errors, 0 missing"
  | .op .cordonReplica => "(C2) kubectl cordon + drain of the REPLICA's worker with the node guard and the cordon move under a client-like load: the replica is demoted to a proxy, leaves the clients' Service, its eviction is held until released, and is recreated and resynced on another worker; 0 write errors, 0 missing"
  | .gate => "(S5) the old master is cut from the replica and deleted under a write load: preStop / flared report the drain as NOT lossless, never as lossless (gate test)"
  | .nodeGuard => "(G1) node guard webhook: a force delete of the master and a scale-down over a data-holding ordinal are refused; the delete-override annotation is allowed; a graceful delete of the master is refused until the ordered handover has moved it, then allowed"
  | .abortExhaust => "(S9) the master stays cut from its successor and is deleted: attempts 2 and 3 start, and only after the third abort does the one-map drain take the master (orchestration test, not a data verdict)"
  | .cordonBlocked => "(C3) cordon + drain of the replica's worker with fewer copies than minCopies (2 vs 3): no move starts, the evictions are held (the drain times out), the replica keeps its pod, role and serving label, a FlareCordonMoveBlocked event names it; the pair is redundant after the uncordon"
  | .cordonNoSuccessor => "(C5) cordon + drain of the master's worker while its successor cannot catch up (master <-> replica cut): the handover aborts and never completes, the master stays on the same pod, the evictions are held (the drain times out); redundant again after the cut and the cordon are removed"
  | .cordonOperatorRestart => "(C6) the operator restarts in the middle of a move (replica's worker cordoned, move proxied): the new operator resumes the recorded move (no second move of the pod), a drain then completes and the pod is recreated on another worker; redundant again"
  | .cordonTwoNodes => "(C7) the master's and the replica's workers cordoned together (two copies, minCopies 2): a copy on the other cordoned node counts, so the replica moves first (warning FlareCordonMoveOnCordonedCopy) onto the free worker, then the master hands over to it; redundant again after the cordons are removed"
  | .cordonRestartQuiet => "(C9) flared restarts after the serving label is removed (a client connection held, so not yet released) and gets one request: the move is not released until a full quiet interval after it"
  | .cordonNoOperator => "(C8) the operator is away (scaled to 0): the node guard fails closed, cordon + drain of the replica's worker evicts nothing (the drain fails), the replica keeps its pod; redundant after the operator returns"
  | .cordonStuck => "(C10) a cordon move goes STUCK: a client keeps a connection to replica A, A's worker is cordoned, the move stays unserved and past the 60 s unserved deadline is marked stuck (held, Warning FlareCordonMoveStuck, flare_operator_cordon_moves_stuck >= 1); a drain of A's worker is refused (429) and A keeps its pod; a NEW move of replica B (its worker cordoned next) runs to done meanwhile; the closed connection does not release the stuck move, the uncordon cancels it and A serves again on the same pod; 0 write errors, 0 missing"
  | .cordonPinned => "(C11) static local volumes (no-provisioner class, one per worker, bound to its node): cordon + drain (90 s) of the replica's worker never starts a move — neither keep (no other node holds the volume) nor reseed (a static volume is not re-created) is possible; the drain's evictions are held, the replica keeps its pod and serving label, FlareCordonMoveBlocked says why and nothing was changed; uncordon ends it"
  | .cordonMasterNoreply => "(C12) C1 (kubectl cordon + drain of the MASTER's worker, node guard, cordon move) while a third load deletes each key it stored with noreply (20/s): the forwards of those deletes to the replica are answered and not counted as failed, so the replica is still the move's successor and the handover drains; the move completes, 0 write errors, 0 missing, and the final master's proxy_write_failed is 0"
  | .cordonKeepZone => "(V1) PVs whose nodeAffinity names only a zone, a free worker in that zone (the workers carry the zone label): the operator plans keep; cordon + drain of the replica's worker under a client-like load recreates the replica on another worker ON ITS OWN claim and volume (same claim uid and volume), it comes back with its data; 0 write errors, 0 missing"
  | .cordonZoneHold => "(V4) PVs pinned to a zone with NO free worker in it (static volumes): cordon of the replica's worker changes nothing — the replica keeps its pod (same uid), its serving label and role, no move starts, FlareCordonMoveBlocked says why; when a worker of the zone appears (the spare gets the zone label) the move starts by itself and recreates the replica on its OWN claim and volume there; the pair is redundant again"
  | .cordonReseed => "(V2) a dynamic Delete class (provisioner nfs.csi.k8s.io) whose volumes are pinned to a zone with no free worker, another zone with a free worker: the operator plans reseed by itself (no setting); cordon + drain of the replica's worker under a client-like load deletes the replica's claim after setting the old volume to Retain, the StatefulSet makes a new claim and volume, the partition is copied again and the old volume is released; 0 write errors, 0 missing; only that claim changed"
  | .cordonCancel => "(C4) cordon of the replica's worker, uncordon once its move is proxied: the move is cancelled, the replica gets the serving label back on the same pod and is a synced replica again"
  | .sigtermHold => "(S6) a sync client write held on a cut replica across a SIGTERM (cut removed 40 s after it): the client gets a terminal error within W (no late STORED), the replica holds the value, and a retry is STORED with one value"

/-- Where a scenario's flared data lives. -/
inductive SwitchStorage where
  /-- memory-backed emptyDir: gone with the pod -/
  | tmpfs
  /-- a PVC on kind's default class (local-path: node-local, pinned) -/
  | pvcLocal
  /-- a PVC on network storage (the `flare-nfs` class the node-ops-cordon-pvc
      leg installs): the volume follows the pod to another node -/
  | pvcNfs
  /-- static NFS volumes (class `flare-zone`) whose nodeAffinity names only a
      zone; the data workers carry that zone label -/
  | pvcZone
  /-- pre-made volumes of the dynamic class `flare-nfs` (provisioned-by set,
      Delete) pinned to zone A, which two workers carry; the third worker is
      in zone B -/
  | pvcZoneDyn
  /-- static local volumes (class `flare-static`, no-provisioner), one per
      data worker, bound to that worker -/
  | pvcStatic
  deriving BEq

/-- The network StorageClass the node-ops-cordon-pvc leg installs. -/
def nfsStorageClass : String := "flare-nfs"

private def pinnedCond : String :=
  "C11: static local volumes (flare-static), minCopies 2 on a 2-copy pair; cordon + drain (90 s) of the replica's worker"

/-- The static class and the zone label of the zone suite, and the dynamic NFS
    provisioner (.github/kind/nfs-storage.yaml). -/
def zoneStorageClass : String := "flare-zone"
def nfsProvisioner : String := "nfs.csi.k8s.io"
private def zoneLabel : String := "topology.kubernetes.io/zone"
private def zoneValue : String := "flare-e2e-zone"
private def zoneValueB : String := "flare-e2e-zone-b"
def staticLocalStorageClass : String := "flare-static"

private def zoneVolumeName (cfg : ClusterConfig) (i : Nat) : String := s!"{cfg.«namespace»}-zone-{i}"

/-- Static volumes the claims of the zone suite bind to: NFS (csi-driver-nfs)
    with a nodeAffinity that names ONLY a zone, as a block-storage CSI writes
    it. The data workers get the zone label. One more than the pods need. -/
def createZoneVolumes (cfg : ClusterConfig) (dyn : Bool := false) : IO Unit := do
  -- dyn: the first two workers are zone A (the volumes' zone), the others zone B
  let mut i := 0
  for w in ← dataWorkers do
    let z := if dyn && i >= 2 then zoneValueB else zoneValue
    discard <| kubectl ["label", "node", w, s!"{zoneLabel}={z}", "--overwrite"]
    i := i + 1
  -- dyn: exactly the pods' volumes, so the claim made by a reseed gets a new, dynamic one
  let n := if dyn then cfg.partitions * cfg.replicas else cfg.partitions * cfg.replicas + 1
  -- A static NFS volume mounts <share>/<subDir> as it is: unlike a dynamically
  -- provisioned one, nothing creates the directory, and the mount fails with
  -- "No such file or directory" (pods stuck in ContainerCreating). Make them on
  -- the server first (its export is /exports).
  let dirs := (List.range n).map fun i => s!"/exports/{zoneVolumeName cfg i}"
  match ← kubectl (["exec", "-n", "nfs-server", "deploy/nfs-server", "--", "mkdir", "-p"] ++ dirs) with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"the zone volume directories could not be created on the NFS server: {e}")
  let docs := (List.range n).map fun i =>
    let name := zoneVolumeName cfg i
    s!"apiVersion: v1
kind: PersistentVolume
metadata:
  name: {name}{if dyn then s!"
  annotations:
    pv.kubernetes.io/provisioned-by: {nfsProvisioner}" else ""}
spec:
  capacity:
    storage: {cfg.pvcSize}
  accessModes: [\"ReadWriteOnce\"]
  persistentVolumeReclaimPolicy: {if dyn then "Delete" else "Retain"}
  storageClassName: {if dyn then nfsStorageClass else zoneStorageClass}
  mountOptions: [\"nfsvers=4.1\"]
  csi:
    driver: {nfsProvisioner}
    volumeHandle: nfs-server.nfs-server.svc.cluster.local#/#{name}##
    volumeAttributes:
      server: nfs-server.nfs-server.svc.cluster.local
      share: /
      subDir: {name}
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: {zoneLabel}
              operator: In
              values: [\"{zoneValue}\"]
"
  match ← kubectlApplyManifest (String.intercalate "---\n" docs) with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"the zone volumes could not be created: {e}")

def deleteZoneVolumes (cfg : ClusterConfig) : IO Unit := do
  for i in List.range (cfg.partitions * cfg.replicas + 1) do
    discard <| kubectl ["delete", "pv", zoneVolumeName cfg i, "--ignore-not-found", "--wait=false"]
  for w in ← dataWorkers do
    discard <| kubectl ["label", "node", w, s!"{zoneLabel}-"]

/-- Every claim of the namespace: (name, uid, volume). -/
private def claimRows (c : Ctx) : IO (List (String × String × String)) := do
  match ← kubectl ["get", "pvc", "-n", c.cfg.«namespace», "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.metadata.uid}|{.spec.volumeName}{\"\\n\"}{end}"] with
  | .ok o => return (o.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [n, u, v] => if n.isEmpty then none else some (n, u, v)
      | _ => none
  | .error _ => return []

/-- Static local volumes for C11: a class with no provisioner, and one volume
    per data worker (a directory on that worker, bound to it by its hostname). -/
def createStaticLocalVolumes (cfg : ClusterConfig) : IO Unit := do
  let mut docs : List String := [s!"apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: {staticLocalStorageClass}
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
"]
  let mut i := 0
  for w in ← dataWorkers do
    docs := docs ++ [s!"apiVersion: v1
kind: PersistentVolume
metadata:
  name: {cfg.«namespace»}-static-{i}
spec:
  capacity:
    storage: {cfg.pvcSize}
  accessModes: [\"ReadWriteOnce\"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: {staticLocalStorageClass}
  hostPath:
    path: /var/flare-e2e/{cfg.«namespace»}-static-{i}
    type: DirectoryOrCreate
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [\"{w}\"]
"]
    i := i + 1
  match ← kubectlApplyManifest (String.intercalate "---\n" docs) with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"the static local volumes could not be created: {e}")

def deleteStaticLocalVolumes (cfg : ClusterConfig) : IO Unit := do
  for i in List.range 8 do
    discard <| kubectl ["delete", "pv", s!"{cfg.«namespace»}-static-{i}", "--ignore-not-found", "--wait=false"]
  discard <| kubectl ["delete", "storageclass", staticLocalStorageClass, "--ignore-not-found"]

/-- V1: keep on volumes with a zone-only nodeAffinity. The move
    of the replica (C2 under load: 0 errors, 0 missing) recreates the pod on
    its OWN claim: no claim and no volume changes. -/
def keepZoneTest (c : Ctx) : IO TestResult := do
  let before ← claimRows c
  if before.isEmpty then return .fail (notSetUp "the cluster has no claims")
  for (n, _, v) in before do
    let key ← match ← kubectl ["get", "pv", v, "-o", "jsonpath={.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].key}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    if key != zoneLabel then
      return .fail (notSetUp s!"the volume {v} of claim {n} is not pinned by a zone-only nodeAffinity (key '{key}')")
  c.conditions ["V1: PVs with a zone-only nodeAffinity and a free worker in the zone (keep), minCopies 2 on a 2-copy pair; cordon + drain of the replica's worker under a client-like load"]
  let r ← switchTest c .cordonReplica
  match r with
  | .pass =>
    let after ← claimRows c
    c.event s!"claims before {before} after {after}"
    if before != after then
      return .fail s!"keep changed a claim or its volume: before {before}, after {after}"
    return .pass
  | other => return other

/-- V4: the volumes are pinned to a zone that has no free worker. Cordoning
    the replica's worker changes NOTHING (same pod, serving label, no move,
    FlareCordonMoveBlocked with the reason); when a worker of the zone appears
    (the spare gets the zone label) the move starts by itself, keeps the claim
    and the volume, and the pair is redundant again. -/
def zoneHoldTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    if !(← operatorSettled c) then
      return .fail (notSetUp "the operator did not finish its startup grace period")
    if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
      return .fail (notSetUp "the cluster did not start this test with a healthy pair")
    let some spare := p.spare.head?
      | return .fail (notSetUp "the cluster has no spare data worker")
    let before ← claimRows c
    if before.isEmpty then return .fail (notSetUp "the cluster has no claims")
    c.conditions ["V4: static volumes pinned to a zone, no free worker in it (the spare is taken out of the zone), minCopies 2 on a 2-copy pair; cordon of the replica's worker, then the spare joins the zone"]
    let ns := c.cfg.«namespace»
    let (uid0, serving0) ← podUidServing c p.replica.name
    if uid0.isEmpty || !serving0 then return .fail (notSetUp s!"{p.replica.name} has no readable uid or no serving label before the test")
    let opLogs := do return (← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000)
    discard <| kubectl ["label", "node", spare, s!"{zoneLabel}-"]
    match ← kubectl ["cordon", p.replica.node] with
    | .error e => return .fail (notSetUp s!"cordon failed: {e.take 200}")
    | .ok _ => pure ()
    let mut fails : List String := []
    let blockedEv := fun (_ : Unit) => do
      match ← kubectl ["get", "events", "-n", ns, "--field-selector", "reason=FlareCordonMoveBlocked", "-o", "jsonpath={.items[*].message}"] with
      | .ok o => pure o
      | .error _ => pure ""
    let seen ← waitForCondition "FlareCordonMoveBlocked names the replica" 180 do
      return containsSubstr (← blockedEv ()) p.replica.name
    let ev ← blockedEv ()
    c.event s!"blocked events: {ev.take 400}"
    if !seen then fails := fails ++ ["no FlareCordonMoveBlocked event names the replica"]
    if seen && !containsSubstr ev "keep:" then fails := fails ++ ["the event does not give the keep reason"]
    -- the layout check says so beforehand too: the zone has no spare node
    -- (the condition is read every 2 minutes)
    let readyCond := fun (_ : Unit) => do
      match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", ns, "-o",
          "jsonpath={.status.conditions[?(@.type==\"NodeReplacementReady\")].status}|{.status.conditions[?(@.type==\"NodeReplacementReady\")].reason}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    let notReady ← waitForCondition "the condition NodeReplacementReady is False (NoSpareNode)" 300 do
      return (← readyCond ()) == "False|NoSpareNode"
    c.event s!"NodeReplacementReady: {← readyCond ()}"
    if !notReady then fails := fails ++ [s!"the condition NodeReplacementReady is '{← readyCond ()}', not False|NoSpareNode, while the zone has no spare node"]
    -- nothing changes while it holds
    IO.sleep 40000
    let (uid1, serving1) ← podUidServing c p.replica.name
    if uid1 != uid0 then fails := fails ++ [s!"{p.replica.name} was replaced while the plan held ({uid0} -> {uid1})"]
    if !serving1 then fails := fails ++ [s!"{p.replica.name} lost its serving label while the plan held"]
    if containsSubstr (← opLogs) s!"NODE MOVE started: {p.replica.name}" then
      fails := fails ++ [s!"a move of {p.replica.name} started with no node for its volume"]
    -- a worker of the zone appears: the move starts by itself
    discard <| kubectl ["label", "node", spare, s!"{zoneLabel}={zoneValue}", "--overwrite"]
    let started ← waitForCondition s!"the move of {p.replica.name} starts by itself" 300 do
      return containsSubstr (← opLogs) s!"NODE MOVE started: {p.replica.name}"
    if !started then fails := fails ++ [s!"no move of {p.replica.name} started within 300 s of the zone getting a free worker"]
    let moved ← waitForCondition s!"{p.replica.name} is recreated" 600 do
      let (u, _) ← podUidServing c p.replica.name
      return !u.isEmpty && u != uid0
    if !moved then fails := fails ++ [s!"{p.replica.name} was not recreated within 600 s"]
    let node ← match ← kubectl ["get", "pod", p.replica.name, "-n", ns, "-o", "jsonpath={.spec.nodeName}"] with
      | .ok o => pure o.trim
      | .error _ => pure ""
    c.event s!"{p.replica.name} is on {node} (spare {spare})"
    if moved && node != spare then fails := fails ++ [s!"{p.replica.name} runs on '{node}', not on the worker that joined the zone ({spare})"]
    let after ← claimRows c
    c.event s!"claims before {before} after {after}"
    if before != after then fails := fails ++ [s!"keep changed a claim or its volume: before {before}, after {after}"]
    for x in ((← opLogs).splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE") do c.art "cordon-move.txt" x
    uncordon p.replica.node
    if !(← waitForCondition "the pair is redundant again" 300 (redundant c none)) then
      fails := fails ++ ["the pair is not redundant after the move"]
    return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- V2: the operator plans reseed by itself (volumes pinned to a zone with no
    free worker, a dynamic Delete class, a worker in another zone). The move
    of the replica under load (0 errors, 0 missing) makes a NEW claim and
    volume for the replica only, and the old volume is released. -/
def reseedTest (c : Ctx) : IO TestResult := do
  match ← c.placement with
  | .error e => return .fail e
  | .ok p =>
    let before ← claimRows c
    let claim := s!"data-{p.replica.name}"
    let some (_, uid0, pv0) := before.find? (·.1 == claim)
      | return .fail (notSetUp s!"no claim {claim} before the move: {before}")
    c.conditions ["V2: zone-pinned volumes of a dynamic Delete class (flare-nfs), no free worker in the zone, one in another zone (reseed), minCopies 2 on a 2-copy pair; cordon + drain of the replica's worker under a client-like load"]
    let r ← switchTest c .cordonReplica
    match r with
    | .pass =>
      let after ← claimRows c
      c.event s!"claims before {before} after {after}"
      let mut fails : List String := []
      match after.find? (·.1 == claim) with
      | some (_, uid1, pv1) =>
        if uid1 == uid0 then fails := fails ++ [s!"claim {claim} was not re-created (uid {uid0})"]
        if pv1 == pv0 || pv1.isEmpty then fails := fails ++ [s!"claim {claim} is on volume '{pv1}' (old {pv0})"]
      | none => fails := fails ++ [s!"claim {claim} is gone"]
      for (n, u, v) in before do
        if n != claim && !(after.any fun (n2, u2, v2) => n2 == n && u2 == u && v2 == v) then
          fails := fails ++ [s!"claim {n} changed too"]
      let gone ← waitForCondition s!"the old volume {pv0} is released" 240 do
        match ← kubectl ["get", "pv", pv0, "--ignore-not-found", "-o", "name"] with
        | .ok o => return o.trim.isEmpty
        | .error _ => return false
      if !gone then fails := fails ++ [s!"the old volume {pv0} still exists 240 s after the move"]
      let logs ← kubectlLogsLabel s!"app={c.cfg.operatorName}" c.cfg.«namespace» 30000
      for x in (logs.splitOn "\n").filter (fun x => containsSubstr x "NODE MOVE") do c.art "cordon-move.txt" x
      if !containsSubstr logs s!"FlareCordonMoveStarted" && !containsSubstr logs s!"NODE MOVE started: {p.replica.name}" then
        fails := fails ++ ["the operator log has no start of the replica's move"]
      for step in ["S1:", "S2:", "S3:", "S6:"] do
        if !containsSubstr logs s!"reseed {step}" then fails := fails ++ [s!"the operator log has no 'reseed {step}' line"]
      return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)
    | other => return other

private def scenarioSuite (sc : Scenario) (st : SwitchStorage) : TestSuite :=
  let tmpfs := st == .tmpfs
  let (short, suite) := match st with
    | .tmpfs => (s!"swt-{sc.slug}", s!"node-ops-switch-tmpfs-{sc.slug}")
    | .pvcLocal => (s!"sw-{sc.slug}", s!"node-ops-switch-{sc.slug}")
    | .pvcNfs => (s!"swn-{sc.slug}", s!"node-ops-switch-nfs-{sc.slug}")
    | .pvcZone => (s!"swz-{sc.slug}", s!"node-ops-switch-nfs-zone-{sc.slug}")
    | .pvcZoneDyn => (s!"swd-{sc.slug}", s!"node-ops-switch-nfs-zonedyn-{sc.slug}")
    | .pvcStatic => (s!"sws-{sc.slug}", s!"node-ops-switch-static-{sc.slug}")
  let cfgS := cfgOf s!"node-{short}" tmpfs (!tmpfs)
  let cfg0 := if st == .pvcNfs then { cfgS with storageClass := some nfsStorageClass }
    else if st == .pvcZone then { cfgS with storageClass := some zoneStorageClass }
    else if st == .pvcZoneDyn then { cfgS with storageClass := some nfsStorageClass }
    else if st == .pvcStatic then { cfgS with storageClass := some staticLocalStorageClass }
    else cfgS
  -- S7: the save-failure seam, and a preStop window that outlasts the
  -- operator's restart (its startup is not what S7 measures)
  let cfg := if sc == .op .deleteMasterObserveFail then
      { cfg0 with operatorEnv := [("FLARE_TEST_HANDOVER_PODS_FAIL_FILE", podsFailFile)], drainSeconds := 120 }
    else if sc == .op .deleteMasterSaveFail then
      { cfg0 with operatorEnv := [("FLARE_TEST_HANDOVER_SAVE_FAIL_FILE", saveFailFile)], drainSeconds := 180 }
    else if sc == .op .deleteMasterRollbackLoss then
      { cfg0 with operatorEnv := [("FLARE_TEST_HANDOVER_RB_EXIT_FILE", rbExitFile)], nodeGuard := true }
    -- S12: the handover step is held (pods-read seam) until the cut is in place
    else if sc == .op .rollingAbortRestart then
      { cfg0 with operatorEnv := [("FLARE_TEST_HANDOVER_PODS_FAIL_FILE", podsFailFile)] }
    -- S9: three attempts (Th + rollback + retry delay each) outlast 60 s
    else if sc == .abortExhaust || sc == .op .deleteMasterLeaseTakeover then { cfg0 with drainSeconds := 180 }
    else if sc == .nodeGuard then { cfg0 with nodeGuard := true }
    -- H1: the chart's own release (unique operator name: the chart names
    -- its ClusterRole and binding after it), node guard on as in production
    else if sc == .op .helmUpgrade then
      { cfg0 with operatorName := s!"flare-operator-{short}", nodeGuard := true }
    -- C1/C2: two copies, so minCopies 2 (the accepted risk of a 2-copy pair)
    else if sc == .op .cordonMaster || sc == .op .cordonReplica || sc == .cordonMasterNoreply then
      { cfg0 with nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2 }
    else if sc == .cordonNoSuccessor || sc == .cordonOperatorRestart || sc == .cordonTwoNodes || sc == .cordonNoOperator || sc == .cordonRestartQuiet then
      { cfg0 with nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2 }
    else if sc == .cordonCancel then
      { cfg0 with nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2 }
    -- C10: three copies, so a second move is legal (minCopies 2) while the
    -- first is stuck; the unserved deadline shortened from 1800 s to 60 s
    else if sc == .cordonStuck then
      { cfg0 with replicas := 3, nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
                  operatorEnv := [("FLARE_NODE_REPLACEMENT_UNSERVED_TIMEOUT_SECONDS", "60")] }
    else if sc == .cordonBlocked then
      { cfg0 with nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 3 }
    -- C11: minCopies 2 met, so only the pinned volume blocks the move
    else if sc == .cordonPinned || sc == .cordonKeepZone || sc == .cordonZoneHold || sc == .cordonReseed then
      { cfg0 with nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2 }
    else cfg0
  let c : Ctx := { cfg, suite, test := s!"s-{sc.slug}" }
  { name := suite
    setup := do
      if st == .pvcZone || st == .pvcZoneDyn then createZoneVolumes cfg (dyn := st == .pvcZoneDyn)
      if st == .pvcStatic then createStaticLocalVolumes cfg
      if sc == .op .helmUpgrade then deployHelmCluster cfg (← helmChartRollingUpdate cfg)
      else deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      if sc == .op .helmUpgrade then cleanupHelmCluster cfg
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
      if st == .pvcZone || st == .pvcZoneDyn then deleteZoneVolumes cfg
      if st == .pvcStatic then deleteStaticLocalVolumes cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := sc.title, run := match sc with | .op o => switchTest c o | .gate => gateTest c | .sigtermHold => sigtermHoldTest c | .abortExhaust => abortExhaustTest c | .nodeGuard => nodeGuardTest c | .cordonBlocked => cordonBlockedTest c | .cordonCancel => cordonCancelTest c | .cordonNoSuccessor => cordonNoSuccessorTest c | .cordonOperatorRestart => cordonOperatorRestartTest c | .cordonTwoNodes => cordonTwoNodesTest c | .cordonNoOperator => cordonNoOperatorTest c | .cordonRestartQuiet => cordonRestartQuietTest c | .cordonStuck => cordonStuckTest c | .cordonPinned => cordonBlockedTest c pinnedCond (some "no-provisioner") | .cordonKeepZone => keepZoneTest c | .cordonZoneHold => zoneHoldTest c | .cordonReseed => reseedTest c | .cordonMasterNoreply => switchTest c .cordonMaster (noreplyDeletes := true) }] }

/-- A4 (history continuation, flare-hc-e2e): S1 with three copies and the
    continuation on, under the same client-like load — 0 write errors, 0
    acknowledged writes missing (the S1 verdict) — and the replica that is not
    the successor keeps its copy: its flared log shows `COMMITTED as replica`
    and no staged rebuild after it. -/
def continuationSwitchTest (c : Ctx) (op : SwitchOp := .deleteMaster) : IO TestResult := do
  let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
  let r ← switchTest c op
  match r with
  | .pass =>
    let ns := c.cfg.«namespace»
    let pods ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"cluster={c.cfg.name}", "-o", "jsonpath={.items[*].metadata.name}"] with
      | .ok o => pure ((o.splitOn " ").filter (· != ""))
      | .error e => return .fail s!"pods unreadable: {e}"
    let mut committer : Option String := none
    let mut rebuiltAfter := false
    for n in pods do
      let lg ← match ← kubectl ["logs", "-n", ns, n, "-c", "flared", "--since-time", t0] with
        | .ok o => pure o | .error _ => pure ""
      match lg.splitOn "COMMITTED as replica" with
      | _ :: rest@(_ :: _) =>
        committer := some n
        rebuiltAfter := rebuiltAfter || ((("COMMITTED as replica".intercalate rest).splitOn "staged rebuild may start").length > 1)
      | _ => pure ()
    IO.eprintln s!"# [{c.test}] continuation: committed replica {committer}, staged rebuild after the commit={rebuiltAfter}"
    match committer with
    | none => return .fail "0 errors / 0 missing, but no replica committed the continued history (it rebuilt)"
    | some n => if rebuiltAfter then return .fail s!"{n} started a staged rebuild after committing the continued history" else return .pass
  | other => return other

/-- node-ops-switch-tmpfs-continuation-delete: 3 copies, continuation on. -/
def continuationSwitchSuite : TestSuite :=
  let cfg := { cfgOf "node-swt-cont-delete" true false with
    replicas := 3, operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")] }
  let c : Ctx := { cfg, suite := "node-ops-switch-tmpfs-continuation-delete", test := "s-continuation-delete" }
  { name := "node-ops-switch-tmpfs-continuation-delete"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(A4) kubectl delete pod of the MASTER with three copies and history continuation on, under a client-like load: 0 write errors, 0 acknowledged writes missing, and the replica that is not the successor keeps its copy (COMMITTED as replica, no staged rebuild after it)",
                run := continuationSwitchTest c }] }

/-- The container's memory headroom, bytes: (limit, current) of the flared container's cgroup (v2, else v1);
    `none` = unreadable. This is what `cache_prewarm::system_free_memory` takes as free memory (less
    MemFree, whichever is smaller). -/
private def cgroupMemory (c : Ctx) (pod : String) : IO (Option (Nat × Nat)) := do
  let cmd := "if [ -r /sys/fs/cgroup/memory.max ]; then cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.current; else cat /sys/fs/cgroup/memory/memory.limit_in_bytes /sys/fs/cgroup/memory/memory.usage_in_bytes; fi"
  match ← kubectl ["exec", pod, "-n", c.cfg.«namespace», "-c", "flared", "--", "sh", "-c", cmd] with
  | .error _ => return none
  | .ok o =>
    match (o.splitOn "\n").map String.trim |>.filter (!·.isEmpty) with
    | [l, u] => return (l.toNat?.bind fun l => u.toNat?.map fun u => (l, u))
    | _ => return none

/-- SST files of the pod's data dir (the files a prewarm reads; none = it ends `no_files`, not on the floor). -/
private def sstCount (c : Ctx) (pod : String) : IO Nat := do
  match ← kubectl ["exec", pod, "-n", c.cfg.«namespace», "-c", "flared", "--", "sh", "-c", "find /data/flare -name '*.sst' | wc -l"] with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- The value of the operator's counter line carrying every one of `subs` (a label set), summed; `none` = the metrics
    are unreadable, 0 = no such line yet. -/
private def operatorCounterWith (c : Ctx) (name : String) (subs : List String) : IO (Option Nat) := do
  let some ip := ((← getPodIps s!"app={c.cfg.operatorName}" c.cfg.«namespace»).filter (!·.trim.isEmpty)).head? | return none
  match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace» s!"printf 'GET /metrics HTTP/1.0\\r\\nHost: x\\r\\n\\r\\n' | nc -w 3 {ip.trim} 9090" with
  | .error _ => return none
  | .ok out =>
    if !containsSubstr out "flare_operator_" then return none
    return some <| (out.splitOn "\n").foldl (init := 0) fun acc line =>
      let t := line.trim
      if t.startsWith (name ++ "{") && subs.all (containsSubstr t) then
        acc + (((t.splitOn " ").getLast?.map fun v => ((v.trim.splitOn ".").headD v.trim)).bind String.toNat?).getD 0
      else acc

/-- (type, involved kind, involved name, message) of the namespace's Events with `reason`. -/
private def eventsWithObject (c : Ctx) (reason : String) : IO (List (String × String × String × String)) := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", s!"reason={reason}", "-o",
      "jsonpath={range .items[*]}{.type}|{.involvedObject.kind}|{.involvedObject.name}|{.message}{\"\\n\"}{end}"] with
  | .error _ => return []
  | .ok o =>
    return (o.splitOn "\n").filterMap fun l =>
      match l.splitOn "|" with
      | t :: k :: n :: rest => if t.trim.isEmpty then none else some (t.trim, k.trim, n.trim, String.intercalate "|" rest)
      | _ => none

/-- The memory the flared container may use on the lowest-memory path of the suite: 272Mi (request 256Mi). The
    prewarm's floor is 256 MiB (`kPrewarmMemFloorBytes`) of free memory — the smaller of the host's MemFree and
    the cgroup's `memory.max - memory.current` — so a container whose headroom is below 256 MiB has `budget = 0`
    and the prewarm ends `not warmed (free-memory floor)`. With a 272Mi limit that holds whenever flared's own
    usage (anonymous memory, the page cache of its data dir counted in) is above 16 MiB, which is checked on
    both pods before the handover (a precondition, not assumed). -/
-- 288Mi left 257 MiB of headroom (flared used ~31 MiB, E2E 49487028577): 272Mi leaves ~241 MiB at that use
def lowMemLimit : String := "272Mi"

/-- P1 (review of 147d482a): the successor prewarm's free-memory-floor path, end to end. A pair whose flared
    containers have a 272Mi limit (headroom below the 256 MiB floor, measured on both pods first), a PVC data dir
    and SST files on both (a 1 MB write buffer and a 4 MB pre-fill: without files a prewarm ends `no_files`,
    which is another reason), then `kubectl delete pod` of the master under the client-like load. Held: the
    switch verdict of S1 (0 write errors, 0 acknowledged writes missing, the 2 s client-latency ceiling, the
    master-absent window), plus for the successor: the operator log `PREWARM RESULT ... not warmed (free-memory
    floor)`, an Event FlarePrewarmNotWarmed (Warning) on the FlareCluster with that reason, and
    `flare_operator_prewarm_total{result="not_warmed",reason="memory_floor"}` up by at least 1; the successor was
    not OOM-killed (its restart count is unchanged and it has no OOMKilled termination). -/
def prewarmMemoryFloorTest (c : Ctx) : IO TestResult := do
  let ns := c.cfg.«namespace»
  if !(← operatorSettled c) then return .fail (notSetUp "the operator did not finish its startup grace period")
  if !(← waitForCondition "the pair is redundant with the replica on the master's history" 300 (redundant c none)) then
    return .fail (notSetUp "the cluster did not start this test with a master and a replica on its history")
  let p ← match ← c.placement with
    | .error e => return .fail e
    | .ok p => pure p
  let master := p.master.name
  let succ := p.replica.name
  c.conditions [s!"flared memory limit {lowMemLimit} on a PVC data dir; kubectl delete pod of the master {master}, successor {succ}: the prewarm ends not warmed (free-memory floor), the handover is as for a healthy delete"]
  -- SST files on both pods: a 4 MB pre-fill with a 1 MB write buffer (a prewarm without files ends `no_files`)
  let fill := s!"V=$(head -c 1024 /dev/zero | tr '\\0' x); i=0; while [ $i -lt 4000 ]; do printf 'set prewarm_fill_%s 0 0 1024 noreply\\r\\n%s\\r\\n' $i $V; i=$((i+1)); done | nc -w 5 {svcHost c} {c.cfg.flarePort}"
  match ← execInDebugPod c.cfg.debugPod ns fill with
  | .error e => return .fail (notSetUp s!"the pre-fill failed: {e}")
  | .ok _ => pure ()
  let hasSst ← waitForCondition "the master and the successor each hold an SST file" 120 do
    return (← sstCount c master) > 0 && (← sstCount c succ) > 0
  if !hasSst then return .fail (notSetUp "no SST file on the master and the successor after the pre-fill (a prewarm would end no_files, not on the floor)")
  -- headroom below the floor on both pods, measured now
  let floorBytes := 256 * 1024 * 1024
  for pod in [master, succ] do
    match ← cgroupMemory c pod with
    | none => return .fail (unobservable s!"the cgroup memory of {pod} could not be read")
    | some (lim, cur) =>
      let head := lim - cur
      IO.eprintln s!"# [{c.test}] {pod}: memory.max {lim}, memory.current {cur}, headroom {head} (floor {floorBytes})"
      if lim > 512 * 1024 * 1024 || head >= floorBytes then
        return .fail (notSetUp s!"{pod} has a headroom of {head} B (limit {lim}), not below the {floorBytes} B floor: the memory limit did not take or flared uses too little memory")
  let some restarts0 ← podRestartCount c succ | return .fail (unobservable s!"restart count of {succ} unreadable")
  let some floorBefore ← operatorCounterWith c "flare_operator_prewarm_total" ["result=\"not_warmed\"", "reason=\"memory_floor\""]
    | return .fail (unobservable "the operator's metrics could not be read")
  let r ← switchTest c .deleteMaster
  match r with
  | .pass => pure ()
  | other => return other
  -- the successor was not OOM-killed
  let some restarts1 ← podRestartCount c succ | return .fail (unobservable s!"restart count of {succ} unreadable after the handover")
  let inc ← podIncarnations c
  let oom := inc.filter fun (n, _, _, _, last) => n == succ && containsSubstr last "OOMKilled"
  if restarts1 != restarts0 || !oom.isEmpty then
    return .fail s!"the successor {succ} was restarted or OOM-killed (restarts {restarts0} -> {restarts1}, {oom})"
  let mut fails : List String := []
  -- the operator log: the result line of THIS successor
  let logs ← kubectlLogsLabel s!"app={c.cfg.operatorName}" ns 30000
  let lines := (logs.splitOn "\n").filter fun l => containsSubstr l "PREWARM RESULT"
  for l in lines do IO.eprintln s!"# [{c.test}] operator: {l}"
  -- the operator names the successor by its node key (`<pod>.<service>.<ns>.svc...:<port>`): match the pod name as its first label
  let namesSucc := fun (t : String) => containsSubstr t s!"successor {succ}." || containsSubstr t s!"successor {succ}:"
  if !lines.any (fun l => namesSucc l && containsSubstr l "not warmed (free-memory floor)") then
    fails := fails ++ [s!"the operator log has no `PREWARM RESULT ... successor {succ}: prewarm not warmed (free-memory floor)` line ({lines.length} PREWARM RESULT line(s): {lines})"]
  -- the Event on the FlareCluster
  let evs ← eventsWithObject c "FlarePrewarmNotWarmed"
  for (t, k, n, m) in evs do IO.eprintln s!"# [{c.test}] event FlarePrewarmNotWarmed: {t} {k}/{n}: {m}"
  if !evs.any (fun (t, k, n, m) => t == "Warning" && k == "FlareCluster" && n == c.cfg.name
      && namesSucc m && containsSubstr m "not warmed (free-memory floor)") then
    fails := fails ++ [s!"no Warning Event FlarePrewarmNotWarmed on FlareCluster/{c.cfg.name} for {succ} with `not warmed (free-memory floor)` ({evs})"]
  -- the metric
  match ← operatorCounterWith c "flare_operator_prewarm_total" ["result=\"not_warmed\"", "reason=\"memory_floor\""] with
  | none => fails := fails ++ ["the operator's metrics could not be read after the handover"]
  | some after =>
    IO.eprintln s!"# [{c.test}] flare_operator_prewarm_total\{result=\"not_warmed\",reason=\"memory_floor\"}: {floorBefore} -> {after}"
    if after < floorBefore + 1 then
      fails := fails ++ [s!"flare_operator_prewarm_total\{result=\"not_warmed\",reason=\"memory_floor\"} did not increase ({floorBefore} -> {after})"]
  return if fails.isEmpty then .pass else .fail (String.intercalate "; " fails)

/-- node-ops-switch-prewarm-memory-floor: a PVC data dir, a 272Mi flared limit, a 1 MB write buffer (SST files
    from a small pre-fill). -/
def prewarmMemoryFloorSuite : TestSuite :=
  let cfg := { cfgOf "node-swp-lowmem" false true with
    flaredMemoryLimit := lowMemLimit, flaredMemoryRequest := "256Mi", flaredArgs := "--rocksdb-write-buffer-size-mb 1" }
  let c : Ctx := { cfg, suite := "node-ops-switch-prewarm-memory-floor", test := "s-prewarm-memory-floor" }
  { name := "node-ops-switch-prewarm-memory-floor"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(P1) kubectl delete pod of the MASTER while the successor's container headroom is below the 256 MiB prewarm floor (PVC data dir, 272Mi limit), under a client-like load: the log, the Event FlarePrewarmNotWarmed (Warning) and flare_operator_prewarm_total{not_warmed, memory_floor} say not warmed (free-memory floor); 0 write errors, 0 acknowledged writes missing, the 2 s verdict; the successor is not OOM-killed",
                run := prewarmMemoryFloorTest c }] }

/-- The replica that keeps its copy must keep FOLLOWING across the handover
    under write load (a dev cluster, 200 writes/s of new keys: it committed the
    continued history and was then rebuilt anyway, because a group of the
    follower it had before the commit landed on the new epoch and was refused
    as another history). The S1 verdict of `continuationSwitchTest` (0 write
    errors, 0 acknowledged writes missing) plus, for the replica that
    committed: nothing in its flared log after the commit says a follow apply
    was refused or that it needs a rebuild, the operator opened no replica
    repair for it, it ends `following` with the new master's position, and
    all copies hold the same number of items. -/
def historyCommitDelayFile : String := "/tmp/history-commit-delay"

/- Why the delays below (CI runs 45535925846 and 45549033241): a write is
    held from the demote map until the successor accepts the promotion, and
    fails once that outlasts W = 20 s. With no delay at all that window was
    10.2 s on one run and 17.0 s on the next (every operator pass reads the
    pods under the load and takes 3-4 s), so a 9 s hold passed with 19.6 s
    and then failed with 25.8 s: a hold that is meant to cause no error must
    leave room for the handover itself. The pending record lives until
    demote + 10 s + 30 s; with the restarted replica the successor's commit
    started 20.6 s after the demote, so 22 s of hold crossed it. -/

/-- The log of a pod's flared since `t0`: the previous container's (when it
    was restarted) followed by the current one's. -/
private def flaredLogSince (ns pod t0 : String) : IO String := do
  let prev ← match ← kubectl ["logs", "-n", ns, pod, "-c", "flared", "--previous", "--since-time", t0] with
    | .ok o => pure o | .error _ => pure ""
  let cur ← match ← kubectl ["logs", "-n", ns, pod, "-c", "flared", "--since-time", t0] with
    | .ok o => pure o | .error _ => pure ""
  return prev ++ "\n" ++ cur

/-- Read the poller's log (writer clock) from the load writer pod. -/
private def pollLog (c : Ctx) : IO (List PollRec) := do
  match ← kubectl ["exec", loadWriterPod c, "-n", c.cfg.«namespace», "--", "cat", "/tmp/rpoll.log"] with
  | .ok o => return (o.splitOn "\n").filterMap parsePollLine
  | .error _ => return []

/-- Start the poller (every serving pod's `stats` every ~10 ms on the writers'
    clock, `pollerScript`); false when it could not be started. -/
private def startPoller (c : Ctx) (ips : List String) : IO Bool := do
  let pod := loadWriterPod c
  let ns := c.cfg.«namespace»
  let cmd := s!"cat > /tmp/rpoll.py <<'RP_EOF'\n{pollerScript}RP_EOF\nrm -f /tmp/rpoll-stop /tmp/rpoll.log; nohup python3 /tmp/rpoll.py /tmp/rpoll-stop /tmp/rpoll.log {c.cfg.flarePort} {" ".intercalate ips} >/tmp/rpoll.out 2>&1 &"
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", cmd] with
  | .ok _ => return true
  | .error e => c.event s!"the restart poller could not start: {e.take 200}"; return false

/-- Restart flared (container restart, the pod and its data directory stay)
    of the first pod whose log says it COMMITTED the continued history as a
    replica — i.e. inside the window in which the delayed successor has not
    committed yet. Returns the pod, or none when `stop` was set first. -/
private partial def restartCommitter (c : Ctx) (t0 : String) (stop : IO.Ref Bool)
    (restarted : IO.Ref (List String)) (window : IO.Ref RestartMeasure) : IO (Option String) := do
  if ← stop.get then return none
  let ns := c.cfg.«namespace»
  for p in (← c.pods).getD [] do
    let lg ← match ← kubectl ["logs", "-n", ns, p.name, "-c", "flared", "--since-time", t0] with
      | .ok o => pure o | .error _ => pure ""
    if containsSubstr lg "COMMITTED as replica" then
      -- recorded first: the precondition check of switchTest must expect it
      restarted.set [p.name]
      c.event s!"{p.name} committed the continued history as a replica; restarting its flared inside the successor's delay window"
      -- the window is MEASURED on the load writer's clock by a poller that
      -- reads `stats` of every serving pod every ~10 ms (RestartWindow.lean):
      -- it opens at the last poll the old flared answered and closes at the
      -- first poll the new one answered. The test's own direct probe (a
      -- writer against this pod's IP, same program and records as the peer
      -- writers) runs through it, so the refusals the tolerance explains
      -- exist in every run.
      let others := ((← c.pods).getD []).filter fun q => q.name != p.name && q.ready && !q.deleting && !q.ip.isEmpty
      let otherIps := others.map (·.ip)
      window.modify fun m => { m with started := true }
      let polling ← startPoller c (p.ip :: otherIps)
      let probing ← c.startLoad "rprobe" p.ip 1 100
      -- wait for the first read of the old flared before the TERM
      let mut seenOld := false
      for _ in [0:50] do
        if polling && !seenOld then
          if (← pollLog c).any (fun r => r.ip == p.ip && r.up.isSome) then seenOld := true
          else IO.sleep 200
      let mut termOk := false
      if seenOld && probing then
        match ← kubectl ["exec", "-n", ns, p.name, "-c", "flared", "--", "sh", "-c", "kill -TERM 1"] with
        | .ok _ => termOk := true
        | .error e => c.event s!"restart of flared in {p.name} failed: {e.take 200}"
      else c.event s!"restart of {p.name} not started (poller {polling}, old flared read {seenOld}, probe {probing}): no TERM sent"
      if !termOk then
        discard <| kubectl ["exec", loadWriterPod c, "-n", ns, "--", "sh", "-c", "touch /tmp/rpoll-stop /tmp/lw-stop-rprobe"]
        window.modify fun m => { m with finished := true, why := "the TERM was not sent" }
        return none
      c.event s!"TERM sent to {p.name}; polling every ~10 ms on the writer clock"
      -- until the new flared answers (the old one had been up for minutes)
      let mut recs : List PollRec := []
      let mut meas : Except String RestartWindow := .error "the new flared did not answer within 90 s"
      for _ in [0:180] do
        if (findRestart p.ip recs).isNone then
          IO.sleep 500
          recs ← pollLog c
      meas := measureWindow p.ip otherIps recs
      discard <| kubectl ["exec", loadWriterPod c, "-n", ns, "--", "sh", "-c", "touch /tmp/rpoll-stop"]
      -- the probe ends with the window
      let probeRes ← c.stopLoad "rprobe" 1
      match meas with
      | .ok w =>
        c.event s!"restart window of {p.name}: open {w.openUs} us, close {w.closeUs} us (writer clock), {(w.closeUs - w.openUs) / 1000} ms; {recs.length} polls, other pods {otherIps} answered every one inside it"
        window.modify fun m => { m with window := some w, why := s!"{(w.closeUs - w.openUs) / 1000} ms", pollLines := recs.length }
      | .error why =>
        c.event s!"restart window of {p.name} not measured: {why}: no refusal is tolerated"
        window.modify fun m => { m with why := why, pollLines := recs.length }
      c.art "restart-poll.txt" (String.intercalate "\n" (recs.map fun r => s!"{r.a} {r.b} {r.ip} {r.up}"))
      window.modify fun m => { m with finished := true, probes := (probeRes.map (·.recs)).getD [] }
      return some p.name
  IO.sleep 500
  restartCommitter c t0 stop restarted window

/-- The errors that a held successor commit may cause, and why this bound.
    A write that reaches the partition between the demote and the
    successor's commit waits in the proxy path (pre_proxy_write, W = 20 s)
    and fails TIMEOUT / no_partition_available only when the hold outlasts
    W; the load has 6 closed-loop workers, each blocked at most twice
    (a failed request is followed by one more that can fail the same way).
    So: at most 12 errors, all of those two kinds, and they start no earlier
    than the hold and end with it — first to last within the delay plus the
    client's 30 s request deadline is a loose upper bound; we use delay + 10 s
    (an error is stamped at the request's start, W after which it fails). -/
def heldCommitBound (delaySecs : Nat) : ErrorBound :=
  { kinds := ["TIMEOUT", "no_partition_available"], maxCount := 12, maxWindowUs := (delaySecs + 10) * 1000000 }

/-- The delay EXCEEDS the designed bound (handover Th 10 s + pending grace
    30 s, counted from the demote): the pending record expires, the
    successor is promoted the ordinary way with a new epoch. Safe rebuild of
    the continued replica; the handover must finish as done (the report of
    the silent successor while its commit is held is allowed, any other
    HALTED is not), the third copy comes back. Errors are allowed within a wider bound (the hold
    is longer than W = 20 s for the whole excess) and reported. -/
def heldCommitBoundExceeded (delaySecs : Nat) : ErrorBound :=
  { kinds := ["TIMEOUT", "no_partition_available"], maxCount := 30, maxWindowUs := (delaySecs + 15) * 1000000 }

/-- The directory in the operator's container of its test seam
    FLARE_TEST_ARMED_DROP_DIR (history-continuation-handover-load-dropped). -/
def armedDropDir : String := "/tmp/armed-drop"

/-- The file the operator's FLARE_TEST_STATUS_WRITE_FAIL_FILE names (one seam per line: `PHASE MODE [v2|nov2] [once]
    [tickend]`, HandoverDrive.SaveSeam; `tickend` = the tick's own write and the one after a V2 publish). -/
def statusWriteFailFile : String := "/tmp/status-write-fail"

/-- The file the operator's FLARE_TEST_V2_CRASH_FILE names (the point of the V2 sequence it exits at). -/
def v2CrashFile : String := "/tmp/v2-crash"

/-- The file the operator's FLARE_TEST_WINDOW_HINT_REPLACED_FILE names. -/
def hintReplacedFile : String := "/tmp/window-hint-replaced"

/-- Samples every ~100 ms how many serving pods answer `own_role master` (all pods read in parallel): `worst`
    = the largest count seen on two consecutive samples (one sample alone can straddle a switch: the pods are
    not read at one instant), `samples` = how many were taken. -/
private partial def masterSampler (c : Ctx) (stop : IO.Ref Bool) (worst samples : IO.Ref Nat) (prev : Nat := 0) : IO Unit := do
  if ← stop.get then return
  let ips := ((← c.pods).getD []).filter (fun p => !p.ip.isEmpty && !p.deleting) |>.map (·.ip)
  let tasks ← ips.mapM fun ip => IO.asTask (do pure ((← c.stats ip).bind (statOf · "own_role")))
  let mut n := 0
  for t in tasks do
    if let .ok (some "master") ← IO.wait t then n := n + 1
  samples.modify (· + 1)
  worst.modify (max · (min n prev))
  IO.sleep 100
  masterSampler c stop worst samples n

def continuationLoadTest (c : Ctx) (delaySecs : Nat := 0) (restartInWindow : Bool := false)
    (exceedsBound : Bool := false) (armedDrop : Bool := false) (armedDropNewer : Bool := false)
    (statusFail : Option String := none) (crashAt : Option String := none) (hintReplaced : Bool := false) : IO TestResult := do
  let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
  -- fault injection: the operator's next promoting full broadcast (the one
  -- that carries the version the successor was armed for) leaves the
  -- successor out and the live map advances right after it
  if armedDrop then
    let ns := c.cfg.«namespace»
    let opPod ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
      | .ok o => pure o.trim | .error _ => pure ""
    if opPod.isEmpty then return .fail "no operator pod to arm the test seam in"
    let touchNewer := if armedDropNewer then s!" && touch {armedDropDir}/newer" else ""
    match ← kubectl ["exec", "-n", ns, opPod, "--", "sh", "-c", s!"mkdir -p {armedDropDir} && touch {armedDropDir}/arm{touchNewer}"] with
    | .ok _ => pure ()
    | .error e => return .fail s!"could not arm FLARE_TEST_ARMED_DROP_DIR in {opPod}: {e.take 200}"
  -- status-write failure: the operator's next status write of the named phase (and V2 state) fails once
  -- (FLARE_TEST_STATUS_WRITE_FAIL_FILE, HandoverDrive.SaveSeam); one master per partition is sampled meanwhile
  let stopSample ← IO.mkRef false
  let worstMasters ← IO.mkRef 0
  let sampleCount ← IO.mkRef 0
  let sampler ← if statusFail.isSome || crashAt.isSome || hintReplaced then some <$> IO.asTask (masterSampler c stopSample worstMasters sampleCount) else pure none
  -- the window's V2 sequence: the operator process exits at the named point (once); or the first required
  -- participant answers as another pod at the V2 commit (once). Both are armed in the running operator.
  if crashAt.isSome || hintReplaced then
    let ns := c.cfg.«namespace»
    let opPod ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
      | .ok o => pure o.trim | .error _ => pure ""
    if opPod.isEmpty then return .fail "no operator pod to arm the V2 test seam in"
    let cmd := match crashAt with
      | some pt => s!"printf '%s' '{pt}' > {v2CrashFile}"
      | none => s!"touch {hintReplacedFile}"
    match ← kubectl ["exec", "-n", ns, opPod, "--", "sh", "-c", cmd] with
    | .ok _ => pure ()
    | .error e => return .fail s!"could not arm the V2 test seam in {opPod}: {e.take 200}"
  if let some line := statusFail then
    let ns := c.cfg.«namespace»
    let opPod ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
      | .ok o => pure o.trim | .error _ => pure ""
    if opPod.isEmpty then return .fail "no operator pod to arm the status-write failure seam in"
    -- one seam per line of the file; ` | ` in `line` separates them (two failures together)
    let quoted := String.intercalate " " ((line.splitOn " | ").map fun l => s!"'{l}'")
    match ← kubectl ["exec", "-n", ns, opPod, "--", "sh", "-c", s!"printf '%s\\n' {quoted} > {statusWriteFailFile}"] with
    | .ok _ => pure ()
    | .error e => return .fail s!"could not arm FLARE_TEST_STATUS_WRITE_FAIL_FILE in {opPod}: {e.take 200}"
  -- delayed successor: the suite sets the seam env on every flared; the
  -- file makes the successor's commit wait, so the replica commits first and
  -- the validator (2 s) probes a successor still at the old master_id/epoch
  if delaySecs > 0 then
    for p in (← c.pods).getD [] do
      discard <| kubectl ["exec", "-n", c.cfg.«namespace», p.name, "-c", "flared", "--", "sh", "-c",
        s!"echo {delaySecs} > {historyCommitDelayFile}"]
  let stop ← IO.mkRef false
  let restarted ← IO.mkRef ([] : List String)
  let window ← IO.mkRef ({} : RestartMeasure)
  let restarter ← if restartInWindow then
      some <$> IO.asTask (restartCommitter c t0 stop restarted window)
    else pure none
  let bound : Option ErrorBound :=
    -- a hold within W = 20 s must cause no error; a restarted replica cannot
    -- confirm its commit, so the operator waits the whole handover bound
    -- (Th 10 s) before it promotes and the no-master window outlasts W
    if delaySecs <= 20 && !restartInWindow then none
    else if exceedsBound then some (heldCommitBoundExceeded delaySecs)
    else some (heldCommitBound delaySecs)
  -- the healthy window is held to the window's own 2 s; the fault cases keep the bound they had (W/2) and
  -- their own latency class (20 s)
  let faultCase := armedDrop || statusFail.isSome || crashAt.isSome || hintReplaced
  let r ← switchTest c .deleteMaster (injectedRestarts := some restarted) (errorBound := bound)
    (absentChecked := delaySecs == 0 && !restartInWindow && crashAt.isNone)
    (restartWindow := if restartInWindow then some window else none)
    (absentBound := if faultCase then some (writeWaitMs / 2) else none)
  stop.set true
  stopSample.set true
  if let some t := sampler then discard <| IO.wait t
  if let some line := statusFail then
    if (match r with | .pass => true | _ => false) then
      let ns := c.cfg.«namespace»
      let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--since-time", t0, "--tail=-1"] with
        | .ok o => pure o | .error _ => pure ""
      let lines := opLog.splitOn "\n"
      let seam := lines.filter fun l => containsSubstr l "TEST SEAM: the " && (containsSubstr l "status write of" || containsSubstr l "tick-end write of")
      let seamsArmed := (line.splitOn " | ").length
      let ends := lines.filter fun l => containsSubstr l "HANDOVER" && (containsSubstr l " done in " || containsSubstr l "gave up")
      let halted := lines.filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "HALTED"
      c.art "status-write-fail.txt" s!"seam line `{line}`; seam fired {seam.length}x {seam.take 2}; ends {ends.take 2}; halted {halted.take 2}; masters sampled {← sampleCount.get}, worst (two consecutive samples) {← worstMasters.get}"
      if seam.length < seamsArmed then
        return .fail s!"the status-write failure seam (`{line}`) fired {seam.length}x of {seamsArmed}: a write inside the window was not exercised"
      if (← worstMasters.get) > 1 then
        return .fail s!"two pods answered own_role master on two consecutive samples ({← worstMasters.get} masters) with the status write failing"
      if ends.isEmpty then
        return .fail "the handover ended neither done nor cleanly aborted (no ` done in ` / `gave up` line)"
      if !halted.isEmpty then
        return .fail s!"the handover was HALTED with the status write failing: {halted.take 2}"
  -- the V2 sequence variants: the seam fired, the sequence ended (done or cleanly aborted), at most one master at a
  -- time, the ledger-named V2 is the only one published (the operator names it in its log), nothing HALTED
  if crashAt.isSome || hintReplaced then
    if (match r with | .pass => true | _ => false) then
      let ns := c.cfg.«namespace»
      let cur ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--since-time", t0, "--tail=-1"] with
        | .ok o => pure o | .error _ => pure ""
      -- the log of the container that exited (a crash seam): its last lines are the seam's
      let prev ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--previous", "--since-time", t0, "--tail=-1"] with
        | .ok o => pure o | .error _ => pure ""
      let lines := (prev ++ "\n" ++ cur).splitOn "\n"
      let has := fun (needle : String) => lines.any (containsSubstr · needle)
      let ends := lines.filter fun l => containsSubstr l "HANDOVER" && (containsSubstr l " done in " || containsSubstr l "gave up")
      let halted := lines.filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "HALTED"
      c.art "v2-sequence.txt" s!"crashAt {crashAt}; hintReplaced {hintReplaced}; seam fired {has "TEST SEAM: the process exits at"}/{has "answers as ANOTHER pod"}; ends {ends.take 2}; masters worst {← worstMasters.get} of {← sampleCount.get}"
      if let some pt := crashAt then
        if !has s!"the process exits at {pt} of the V2 sequence" then
          return .fail s!"the crash seam at {pt} did not fire: that point of the V2 sequence was not exercised"
      if hintReplaced then
        if !has "answers as ANOTHER pod" then return .fail "the participant seam did not fire: the V2 commit did not check the participants"
        if !has "WINDOW HINT not used" then return .fail "a participant answered as another pod and the window did not drop the hint (no `WINDOW HINT not used` line)"
        if lines.any (fun l => containsSubstr l "WINDOW HINT: v" && containsSubstr l "fixed before V1") && !has "WINDOW HINT not used" then
          return .fail "the V2 was sent on the hint although a participant was not the pod fixed before V1"
      if (← worstMasters.get) > 1 then
        return .fail s!"two pods answered own_role master on two consecutive samples ({← worstMasters.get} masters)"
      if ends.isEmpty then
        return .fail "the handover ended neither done nor cleanly aborted (no ` done in ` / `gave up` line)"
      if !halted.isEmpty then
        return .fail s!"the handover was HALTED: {halted.take 2}"
  let restartedPod : Option String ← match restarter with
    | some t => match ← IO.wait t with
      | .ok o => pure o
      | .error _ => pure none
    | none => pure none
  if restartInWindow && restartedPod.isNone then
    return .fail "the continued replica's flared was not restarted inside the delayed-successor window: the restart case was not exercised"
  match r with
  | .pass =>
    let ns := c.cfg.«namespace»
    if exceedsBound then
      -- the continuation expired: the handover finished as done (never
      -- HALTED), the replicas were rebuilt, all copies are back
      let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--since-time", t0, "--tail=-1"] with
        | .ok o => pure o | .error _ => pure ""
      let lines := opLog.splitOn "\n"
      -- a successor whose commit is held longer than Th does not answer the
      -- operator's reads: HALTED "does not answer with its binding" is the
      -- designed report for that silence and ends (done) once it answers.
      -- Any other HALTED (e.g. it answers on another epoch before the
      -- deadline) is a real mismatch.
      let halts := lines.filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "HALTED"
      let halted := halts.filter fun l => !containsSubstr l "does not answer with its binding"
      let done := lines.filter fun l => containsSubstr l "HANDOVER" && containsSubstr l " done in "
      let expired := lines.filter fun l => containsSubstr l "the continuation expired"
      c.art "continuation.txt" s!"silent-successor halts {halts.length - halted.length}; other halts {halted.take 3}; done {done.take 2}; expired {expired.take 2}"
      if !halted.isEmpty then
        return .fail s!"the handover was HALTED for a reason other than the silent successor: {halted.take 2}"
      if done.isEmpty then
        return .fail "the handover did not finish as done after the continuation expired"
      if expired.isEmpty then
        return .fail "the continuation did not expire (the successor committed in time): the case above the designed bound was not exercised"
      let settled ← waitForCondition "all three copies are back with the same number of items" 300 do
        let ps := ((← c.pods).getD []).filter (fun p => p.ready && !p.deleting && !p.ip.isEmpty)
        let mut counts : List (Option String) := []
        for p in ps do
          counts := counts ++ [(← c.stats p.ip).bind (statOf · "curr_items")]
        let slaves := ((← c.roles).map (·.2)).getD []
        return ps.length == c.cfg.replicas && counts.all (·.isSome) && counts.eraseDups.length == 1
          && slaves.length + 1 == c.cfg.replicas
      if !settled then
        return .fail "the third copy did not come back (not all copies Active with the same item count) after the continuation expired"
      return .pass
    if armedDrop then
      -- the fault was injected and the successor still continued: the
      -- broadcast started and was not delivered to it, the operator read the
      -- successor (not the broadcast record) before it armed again, and no
      -- continuation expired
      let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--since-time", t0, "--tail=-1"] with
        | .ok o => pure o | .error _ => pure ""
      let lines := opLog.splitOn "\n"
      let has := fun (needle : String) => lines.any (containsSubstr · needle)
      let seam := lines.filter fun l => containsSubstr l "TEST SEAM: the promoting map" && containsSubstr l "WITHOUT the successor"
      let read := lines.filter fun l => containsSubstr l "was broadcast but not confirmed by every pod"
      let reopen := lines.filter fun l => containsSubstr l "did NOT reach it"
      let retry := lines.filter fun l => containsSubstr l "promoting map committed as" && containsSubstr l "(retry"
      let halts := lines.filter fun l => containsSubstr l "HANDOVER" && containsSubstr l "HALTED"
      c.art "armed-drop.txt" s!"seam {seam.take 2}\nread {read.take 2}\nreopen {reopen.take 2}\nretry {retry.take 2}\nhalts {halts.take 2}"
      if seam.isEmpty then
        return .fail "precondition: the test seam did not drop the promoting full send to the successor (not armed, or no armed promoting send): the fault was not injected"
      -- the newer-map variant (review decision, option B): a newer live map that
      -- names the successor master is offered to it while its armed version is
      -- unconfirmed. The successor hold blocks it; the successor's own reading
      -- shows it did not get it; the armed version (re-armed and re-sent)
      -- reaches it; the continuation then completes on the continuation epoch
      -- (no expiry, no HALTED, no fallback to an ordinary promotion)
      if armedDropNewer then
        let offered := lines.filter fun l => containsSubstr l "TEST SEAM: the newer map v" && containsSubstr l "was offered to the successor"
        let some offerLine := offered.head?
          | return .fail "precondition: the newer map was not offered to the successor (the seam's newer variant did not run)"
        let numAfter := fun (l needle : String) =>
          (((l.splitOn needle).drop 1).headD "").takeWhile Char.isDigit |>.toNat?
        let some newerV := numAfter offerLine "the newer map v"
          | return .fail s!"could not read the newer map's version from {offerLine.take 200}"
        let some succV := numAfter offerLine "the successor reads map v"
          | return .fail s!"could not read the successor's map version from {offerLine.take 300}"
        -- the un-armed newer map was blocked from the successor: the operator log says so, and the successor itself reads a map below it
        let blocked := lines.filter fun l => containsSubstr l "SUCCESSOR HOLD: the targeted v" && containsSubstr l s!"v{newerV} is NOT sent to"
        c.art "armed-drop-newer.txt" s!"offered {offerLine.take 300}\nblocked {blocked.take 2}"
        if blocked.isEmpty then
          return .fail s!"the un-armed newer map v{newerV} was not blocked from the successor (no SUCCESSOR HOLD line for it): {offerLine.take 300}"
        if succV >= newerV then
          return .fail s!"the successor reads map v{succV}, the un-armed newer v{newerV} reached it: {offerLine.take 300}"
        if read.any (containsSubstr · "applied") then
          return .fail s!"the successor was read as applied before it was armed again: {read.take 2}"
        -- later maps reach the successor only after the arm is confirmed:
        -- its re-armed version reached it (the handover's own send), and any
        -- release of the hold after the blocked map comes after that
        let idx := fun (pred : String → Bool) => lines.findIdx? pred
        let blockedAt := idx fun l => containsSubstr l "SUCCESSOR HOLD: the targeted v" && containsSubstr l s!"v{newerV} is NOT sent to"
        let reachedAt := idx fun l => containsSubstr l "reached the successor (retry"
        let releasedAt := idx fun l => containsSubstr l "SUCCESSOR HOLD RELEASED"
        match blockedAt, reachedAt with
        | some b, some rch =>
          if rch < b then
            return .fail "the re-armed version reached the successor before the newer map was offered: the race was not exercised"
          if let some rel := releasedAt then
            if rel < rch then
              return .fail "the hold was released before the re-armed version reached the successor"
        | _, _ => return .fail s!"no retried send reached the successor after the blocked map: blocked {blockedAt}, reached {reachedAt}"
      if !read.any (containsSubstr · "undelivered") then
        return .fail s!"the operator did not read the successor as undelivered before re-arming (it must not take a started broadcast for a delivery): {read.take 2}"
      if reopen.isEmpty || retry.isEmpty then
        return .fail s!"the armed send was not reopened and re-sent in the same round: reopen {reopen.take 1}, retry {retry.take 1}"
      if has "the continuation expired" then
        return .fail "the continuation expired: the successor did not continue after the lost delivery"
      if !halts.isEmpty then
        return .fail s!"the handover was HALTED: {halts.take 2}"
      if !has " done in " then
        return .fail "the handover did not finish as done"
    let pods := (← c.pods).getD []
    let mut committer : Option PodRow := none
    let mut afterCommit := ""
    for p in pods do
      let lg ← flaredLogSince ns p.name t0
      match lg.splitOn "COMMITTED as replica" with
      | _ :: rest@(_ :: _) =>
        committer := some p
        afterCommit := "COMMITTED as replica".intercalate rest
      | _ => pure ()
    let some k := committer | return .fail "0 errors / 0 missing, but no replica committed the continued history (it rebuilt)"
    let forbidden := ["follow apply refused", "needs_rebuild", "NEEDS REBUILD", "staged rebuild may start", "source is serving a different history"]
      ++ (if delaySecs > 0 then ["lineage differs", "history differs"] else [])
    let hits := forbidden.filter (containsSubstr afterCommit ·)
    if delaySecs > 0 then
      let mut delayed := false
      for p in pods do
        let lg ← flaredLogSince ns p.name t0
        delayed := delayed || containsSubstr lg "FLARE_TEST_HISTORY_COMMIT_DELAY_FILE"
      if !delayed then
        return .fail "no successor commit was delayed by the test seam: the window under test did not open"
    c.art "continuation.txt" s!"committer {k.name}; after its commit its log contains {hits}"
    if restartInWindow then
      -- the restarted process found the durable evidence (the window was
      -- still open when it opened the database) and the successor committed
      -- after it; the copy was neither rebuilt nor repaired
      if restartedPod != some k.name then
        return .fail s!"the restarted pod {restartedPod} is not the committer {k.name}"
      if !containsSubstr afterCommit "continuation evidence restored" then
        return .fail s!"{k.name} restarted but its new process did not restore the continuation evidence (the window had closed, or the evidence was lost): the case was not exercised or the evidence is not durable"
    if !hits.isEmpty then
      return .fail s!"{k.name} committed the continued history and then logged {hits} (its follower of the old history was not harmless)"
    let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--since-time", t0, "--tail=-1"] with
      | .ok o => pure o | .error _ => pure ""
    let repairs := ((opLog.splitOn "\n").filter fun l => containsSubstr l "REPLICA REPAIR" && containsSubstr l k.name)
    if !repairs.isEmpty then
      return .fail s!"the operator opened a replica repair for {k.name} after it committed: {repairs.take 2}"
    -- the copies settle on the same number of items, and the committer follows
    let settled ← waitForCondition "every Active copy holds the same number of items and the committer follows" 180 do
      let ps := ((← c.pods).getD []).filter (fun p => p.ready && !p.deleting && !p.ip.isEmpty)
      let mut counts : List (Option String) := []
      for p in ps do
        counts := counts ++ [(← c.stats p.ip).bind (statOf · "curr_items")]
      let fs := (← c.stats k.ip).bind (statOf · "repl_follow_state")
      return ps.length == c.cfg.replicas && counts.all (·.isSome) && (counts.eraseDups.length == 1) && fs == some "following"
    if !settled then
      let ps := ((← c.pods).getD []).filter (fun p => !p.ip.isEmpty)
      let mut seen : List (String × Option String × Option String) := []
      for p in ps do
        let st ← c.stats p.ip
        seen := seen ++ [(p.name, st.bind (statOf · "curr_items"), st.bind (statOf · "repl_follow_state"))]
      return .fail s!"the copies did not settle on the same item count with {k.name} following: {seen}"
    return .pass
  | other => return other

/-- history-continuation-handover-load: 3 copies, continuation on, the load of
    A4 (4 x 200/s through the client Service, 2 x 200/s through the all-pods
    Service, a new connection per request) across a graceful delete of the
    master; the remaining replica must keep its copy AND keep following. -/
def continuationLoadSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-load" true false with
    replicas := 3, operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load", test := "hc-load-delete" }
  { name := "history-continuation-handover-load"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER with three copies and history continuation on, under a write load: 0 write errors, 0 acknowledged writes missing, equal item counts, and the replica that is not the successor commits AND keeps following (no follow refusal, no needs_rebuild, no replica repair)",
                run := continuationLoadTest c }] }

/-- history-continuation-handover-load-delayed: the same load and delete, but
    the successor's continuation commit is delayed by 1 s (test seam
    FLARE_TEST_HISTORY_COMMIT_DELAY_FILE), so the replica commits FIRST and
    the read-source validator (every 2 s) probes a successor that still
    reports the old master_id and the superseded epoch. Sizing (measured, CI
    run 45555633369): the successor is armed ~1.4 s before its commit even
    without a hold, so 1 s makes the armed-uncommitted period ~2.4 s, longer
    than one probe interval (2 s). The no-master window is ~17.3-17.6 s with
    no hold (hc-load-delete, 17.6 s without an ack) and a 3 s hold made it
    20.3 s, past the clients' W = 20 s (2 proxy errors); 1 s gives ~18.5 s,
    ~1.5 s under W. The window itself is tracked in
    flare-handover-nomaster-window. Pass: the replica is
    not rebuilt (no NEEDS REBUILD / lineage differs / history differs, no
    replica repair), keeps following after the successor commits, 0 write
    errors, 0 acknowledged writes missing, copies equal. -/
def continuationLoadDelayedSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-loadd" true false with
    replicas := 3, operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    flaredEnv := [("FLARE_TEST_HISTORY_COMMIT_DELAY_FILE", historyCommitDelayFile)] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load-delayed", test := "hc-load-delayed" }
  { name := "history-continuation-handover-load-delayed"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER under a write load with the successor's continuation commit delayed 1 s: the replica commits first, the validator probes the successor still at the old master_id/epoch, and it is not rebuilt, keeps following, 0 write errors, 0 acknowledged writes missing, equal item counts",
                run := continuationLoadTest c 1 }] }

/-- history-continuation-handover-load-restart: the delayed-successor case
    (the successor's continuation commit is held 10 s: inside the designed bound
    of 10 s handover + 30 s pending grace from the demote. With the replica
    restarted the operator promotes only at its handover bound, so the
    no-master window outlasts the clients' 20 s wait and a few
    TIMEOUT / no_partition_available errors are tolerated within `heldCommitBound`) plus a container
    restart of the continued replica's flared inside that window (the pod and
    its data directory stay). The new process must restore the durable
    continuation evidence and not treat the successor still at the old
    master_id/epoch as another history: no rebuild, no replica repair, it keeps
    following after the successor commits, 0 acknowledged writes missing,
    copies equal. The restart itself refuses connections (the pod stays Ready
    while its listener is gone, and the peer writers reach it through the
    all-pods Service): peer-path `ConnectionRefusedError:111` inside the
    measured restart window are counted apart and reported, not errors
    (`splitRestartRefusals`, E2E/RestartWindow.lean); outside it, on the client
    path, or over the cap they fail as before. -/
def continuationLoadRestartSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-loadr" true false with
    replicas := 3, operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    flaredEnv := [("FLARE_TEST_HISTORY_COMMIT_DELAY_FILE", historyCommitDelayFile)] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load-restart", test := "hc-load-restart" }
  { name := "history-continuation-handover-load-restart"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER under a write load with the successor's continuation commit delayed 10 s (inside the designed bound) and flared of the continued replica restarted (container restart, data dir kept) inside that window: the new process restores the durable continuation evidence, is not rebuilt or repaired, keeps following after the successor commits, write errors only as TIMEOUT / no_partition_available from the held commit and within the bound (reported), 0 acknowledged writes missing, equal item counts",
                run := continuationLoadTest c 10 (restartInWindow := true) }] }

/-- history-continuation-handover-load-expired: the successor's commit is
    held 45 s, ABOVE the designed bound (pending deadline = demote + 10 s +
    30 s). flared drops the pending record, the successor is promoted the
    ordinary way with a new epoch, the continued replica is rebuilt safely.
    Pass: the handover finishes as done, all three copies are
    back with equal item counts, 0 acknowledged writes missing; write errors
    only TIMEOUT / no_partition_available within `heldCommitBoundExceeded`. -/
def continuationLoadExpiredSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-loade" true false with
    replicas := 3, operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    flaredEnv := [("FLARE_TEST_HISTORY_COMMIT_DELAY_FILE", historyCommitDelayFile)] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load-expired", test := "hc-load-expired" }
  { name := "history-continuation-handover-load-expired"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER under a write load with the successor's continuation commit delayed 45 s (above the designed bound): the continuation expires, the continued replica is safely rebuilt, the handover finishes as done (a HALTED for the silent successor while its commit is held is allowed, any other is not), all three copies come back, 0 acknowledged writes missing, write errors only TIMEOUT / no_partition_available within the bound (reported)",
                run := continuationLoadTest c 45 (exceedsBound := true) }] }

/-- history-continuation-handover-load-dropped: the same load and delete as
    history-continuation-handover-load, with a fault injected at the
    promoting full send (test seam FLARE_TEST_ARMED_DROP_DIR of the operator,
    unset in production): the broadcast of the version the successor was armed
    for STARTS but is not delivered to the successor (one version only), and
    the live map advances right after it, as a registration's commit does.
    The old record of that broadcast (started) counts as a send; the fix reads
    the successor (still pending below the armed version) before it arms and
    sends again in the same round. Pass: the successor continues (the
    continuation does not expire, no HALTED, the handover is done), 0 write
    errors, 0 acknowledged writes missing, the master-absent window within the
    suite's bound, the replica commits and keeps following (the checks of
    history-continuation-handover-load). -/
def continuationLoadDroppedSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-loadx" true false with
    replicas := 3,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_TEST_ARMED_DROP_DIR", armedDropDir)] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load-dropped", test := "hc-load-dropped" }
  { name := "history-continuation-handover-load-dropped"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER under a write load with the promoting full broadcast not delivered to the successor (test seam: one version) and the live map advancing right after it: the operator reads the successor, arms and sends again in the same round, the continuation does not expire, 0 write errors, 0 acknowledged writes missing, the master-absent window within the bound, the replica commits and keeps following",
                run := continuationLoadTest c (armedDrop := true) },
              { name := "the same with a NEWER live map then offered to the successor alone while its armed version is unconfirmed (test seam): the successor hold blocks it (operator log, and the successor's own map version stays below it), the operator reads the successor as undelivered, arms and sends again, only that armed send reaches it, the continuation completes on the continuation epoch (no expiry, no HALTED, no ordinary promotion), 0 write errors, 0 acknowledged writes missing, the master-absent window within the bound",
                run := continuationLoadTest c (armedDrop := true) (armedDropNewer := true) }] }

/-- history-continuation-handover-load-swfail-*: the same load and delete as history-continuation-handover-load,
    with the operator's status write of one phase made to fail once (test seam
    FLARE_TEST_STATUS_WRITE_FAIL_FILE of the operator, inert without its file; HandoverDrive.SaveSeam), inside the
    master-absent window: `v2rec` = the `committingReplicas` write that records V2, `promoting` = the write that
    now FOLLOWS the full V2 publish (the tick's own write, `tickend`), `v2rec-tickend-*` = the V2-recorded write AND
    the tick's own write of the carried entry failing together (the live map holds a V2 no ledger names: nothing is
    published or persisted until a later write names it); `ambiguous` = the write reaches the API server but the
    operator sees a failure, `unpersisted` = the write is refused. Pass: the seam fired, 0 acknowledged writes missing, 0 write errors, at most one pod
    answering own_role master on any two consecutive samples, the handover ended done (or cleanly aborted), no
    HALTED. Latency is judged as fault injection (`faultInjectionSuites`, slugs `hc-load-swfail-*`). -/
def continuationLoadStatusFailSuite (slug : String) (seamLine : String) : TestSuite :=
  let cfg := { cfgOf s!"node-hc-sw-{slug}" true false with
    replicas := 3,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_TEST_STATUS_WRITE_FAIL_FILE", statusWriteFailFile)] }
  let c : Ctx := { cfg, suite := s!"history-continuation-handover-load-swfail-{slug}", test := s!"hc-load-swfail-{slug}" }
  { name := s!"history-continuation-handover-load-swfail-{slug}"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := s!"kubectl delete pod of the MASTER under a write load with the operator's status write `{seamLine}` failing once inside the master-absent window: no V2 the ledger does not name, at most one master at every sample, 0 acknowledged writes missing, 0 write errors, the handover ends done or aborted cleanly",
                run := continuationLoadTest c (statusFail := some seamLine) }] }

/-- history-continuation-handover-load-v2crash-<point>: the same load and delete as
    history-continuation-handover-load, with the operator process exiting once at a point of the
    window's V2 sequence (test seam FLARE_TEST_V2_CRASH_FILE): `after-v2-record` (the ledger names the V2
    intent, nothing persisted or published), `before-persist` / `after-persist` (the ConfigMap), `after-targeted-publish`
    (V2 reached the prepared replicas only), `after-full-publish` (before the `promoting` write). The
    operator that starts next resumes from the ledger: the V2 intent the ledger names (version, payload digest,
    participants) is sent as it is while the live map is that V2, else the version-advance path commits and
    records before it publishes. Pass: the seam fired, 0 acknowledged writes missing, 0 write errors, at most one
    master at every sample, the handover ended done (or cleanly aborted), no HALTED. Latency is judged as fault
    injection (slug `hc-load-v2crash-<point>`). -/
def continuationLoadCrashSuite (point : String) : TestSuite :=
  let cfg := { cfgOf s!"node-hc-cr-{point}" true false with
    replicas := 3,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_TEST_V2_CRASH_FILE", v2CrashFile)] }
  let c : Ctx := { cfg, suite := s!"history-continuation-handover-load-v2crash-{point}", test := s!"hc-load-v2crash-{point}" }
  { name := s!"history-continuation-handover-load-v2crash-{point}"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := s!"kubectl delete pod of the MASTER under a write load with the operator process exiting once at `{point}` of the window's V2 sequence: the operator that starts next resumes from the ledger (the V2 intent is sent as it is, or the version-advance path records before it publishes), 0 acknowledged writes missing, 0 write errors, at most one master at every sample, the handover ends done or aborted cleanly",
                run := continuationLoadTest c (crashAt := some point) }] }

def continuationLoadCrashSuites : List TestSuite :=
  ["after-v2-record", "before-persist", "after-persist", "after-targeted-publish", "after-full-publish"].map continuationLoadCrashSuite

/-- history-continuation-handover-load-hint-replaced: the same load and delete, with the first required
    participant of the V2 commit answering as ANOTHER pod (test seam FLARE_TEST_WINDOW_HINT_REPLACED_FILE): the
    participants are not the pods fixed before V1, so the window drops the hint (the send lists the pods) and the
    full gates run; the switch is still lossless. Pass: the seam fired, the operator log says `WINDOW HINT not used`,
    0 acknowledged writes missing, 0 write errors, at most one master at every sample, done, no HALTED. -/
def continuationLoadHintReplacedSuite : TestSuite :=
  let cfg := { cfgOf "node-hc-hintrep" true false with
    replicas := 3,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_TEST_WINDOW_HINT_REPLACED_FILE", hintReplacedFile)] }
  let c : Ctx := { cfg, suite := "history-continuation-handover-load-hint-replaced", test := "hc-load-hint-replaced" }
  { name := "history-continuation-handover-load-hint-replaced"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "kubectl delete pod of the MASTER under a write load with a required participant of the V2 commit answering as ANOTHER pod (test seam): the window does not send V2 on the list fixed before V1 (the hint is dropped, the send lists the pods) and the full gates run; 0 acknowledged writes missing, 0 write errors, at most one master at every sample, the handover ends done",
                run := continuationLoadTest c (hintReplaced := true) }] }

def continuationLoadStatusFailSuites : List TestSuite :=
  [ continuationLoadStatusFailSuite "v2rec-ambiguous" "committingReplicas ambiguous v2 once",
    continuationLoadStatusFailSuite "v2rec-unpersisted" "committingReplicas unpersisted v2 once",
    continuationLoadStatusFailSuite "promoting-ambiguous" "promoting ambiguous once tickend",
    continuationLoadStatusFailSuite "promoting-unpersisted" "promoting unpersisted once tickend",
    continuationLoadStatusFailSuite "v2rec-tickend-unpersisted"
      "committingReplicas unpersisted v2 once | committingReplicas unpersisted v2 once tickend",
    continuationLoadStatusFailSuite "v2rec-tickend-ambiguous"
      "committingReplicas ambiguous v2 once | committingReplicas ambiguous v2 once tickend" ]

/-- node-ops-switch-tmpfs-continuation-cordon-master: C1 (cordon + drain of
    the master's worker, the node guard and the cordon move) with three
    copies and the continuation on: the C1 verdict and no rebuild of the
    replica that is not the successor. Runs on the FOUR-worker kind
    (.github/kind/multinode4.yaml): with three, the pod recreated off the
    cordoned worker has nowhere to go (42163244887). -/
def continuationCordonSuite : TestSuite :=
  let cfg := { cfgOf "node-swt-cont-cordon" true false with
    replicas := 3, nodeGuard := true, nodeReplacement := true, nodeReplacementMinCopies := 2,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")] }
  let c : Ctx := { cfg, suite := "node-ops-switch-tmpfs-continuation-cordon-master", test := "s-continuation-cordon-master" }
  { name := "node-ops-switch-tmpfs-continuation-cordon-master"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(A4) kubectl cordon + drain of the MASTER's worker (node guard, cordon move) with three copies and history continuation on, under a client-like load: 0 write errors, 0 acknowledged writes missing, and the replica that is not the successor keeps its copy (COMMITTED as replica, no staged rebuild after it)",
                run := continuationSwitchTest c .cordonMaster }] }

def scenarios : List Scenario := [.op .deleteMaster, .op .rollingRestart, .op .rollBoth, .op .drainMaster, .gate, .sigtermHold, .op .deleteMasterSaveFail, .op .deleteMasterAbortRetry, .op .deleteMasterRollbackLoss, .abortExhaust, .nodeGuard, .op .deleteMasterLeaseTakeover, .op .deleteMasterObserveFail, .op .helmUpgrade]

/-- node-ops-switch-<scenario> (PVC on local-path), node-ops-switch-tmpfs-<scenario>,
    and the cordon move on network storage, node-ops-switch-nfs-<scenario>. -/
def switchSuites : List TestSuite :=
  scenarios.map (fun sc => scenarioSuite sc .pvcLocal) ++ scenarios.map (fun sc => scenarioSuite sc .tmpfs)
    -- the cordon move needs storage that can leave its node: tmpfs, or a PVC
    -- on network storage; on a static local PV (no other node holds it, no re-creation) it is not started (C11)
    ++ [Scenario.op .cordonMaster, .op .cordonReplica, .cordonBlocked, .cordonCancel, .cordonNoSuccessor, .cordonOperatorRestart, .cordonTwoNodes, .cordonNoOperator, .cordonRestartQuiet, .cordonStuck, .cordonMasterNoreply].map (fun sc => scenarioSuite sc .tmpfs)
    ++ [Scenario.op .cordonMaster, .op .cordonReplica].map (fun sc => scenarioSuite sc .pvcNfs)
    -- the operator's plan per pod: keep on a zone volume with a free node,
    -- nothing (then keep once a node of the zone appears), nothing on a static
    -- local volume, reseed when only another zone has a free node
    ++ [scenarioSuite .cordonKeepZone .pvcZone, scenarioSuite .cordonZoneHold .pvcZone,
        scenarioSuite .cordonPinned .pvcStatic, scenarioSuite .cordonReseed .pvcZoneDyn]
    -- the aborted rolling handover whose plan was lost with an operator restart (one suite, PVC on local-path)
    ++ [scenarioSuite (.op .rollingAbortRestart) .pvcLocal]
    ++ [continuationSwitchSuite, continuationCordonSuite, continuationLoadSuite, continuationLoadDelayedSuite, continuationLoadRestartSuite, continuationLoadExpiredSuite, continuationLoadDroppedSuite, prewarmMemoryFloorSuite] ++ continuationLoadStatusFailSuites ++ continuationLoadCrashSuites ++ [continuationLoadHintReplacedSuite]

end FlareOperator.E2E.Tests.NodeOpsSwitch

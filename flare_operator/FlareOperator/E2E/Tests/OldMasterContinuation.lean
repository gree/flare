/-
  E2E/Tests/OldMasterContinuation.lean — the old master continuation of a planned switch (P6; docs/design-old-master-continuation.md,
  section 13.2; flared: storage_rocksdb_leftrejoin.cc, the ops `repl_left_confirm` / `repl_left_installed` / `history left_*`; operator:
  Operator/LeftIo.lean, StateMachine/OldMasterContinuation.lean).

  THESE SUITES NEED THE CONSTANTS APPROVED TO RUN THE CONTINUATION. They are written and registered in the matrix (.github/workflows/
  e2e-tests.yaml, groups `node-ops-left-copy-*`) but the constants are not approved (`Limits.shipped.reviewed = false`), so in production the
  operator marks no window. The suites that run the continuation set the TEST-ONLY seam `FLARE_OPERATOR_TEST_APPROVE_LEFT_LIMITS=1` on the
  per-suite operator (LeftCopy.lean `Limits.testApproved`), with the shorter waits of `FLARE_TEST_LEFT_LIMITS` on the operator and on every flared
  (left_limits.h). That seam is for these tests alone: no manifest, chart or default sets it, and it is not an approval of the constants. The
  suites that must see TODAY's behaviour (`…-limits-missing-off`, `…-unmarked-rollback-unchanged`) run WITHOUT it.

  Every suite: three copies on a PVC (the old master's pod is re-created on the same volume), the history continuation and the 100 ms window on, and
  the S1 switch (`kubectl delete pod` of the master) under the client-like load of `switchTest`: 0 write errors, 0 acknowledged writes missing, never two
  masters. What each adds:

    old-master-continuation-pvc                      the old master is installed as a replica of the new history: no staged rebuild on it,
                                                     `left_guard ok`, the Event FlareOldMasterContinued, the counter
    old-master-continuation-limits-missing-off       no seam: no window is marked, the old master takes today's path (staged rebuild), no
                                                     `left_rejoin_*` stat anywhere, no `left_*` evidence
    old-master-continuation-unmarked-rollback-unchanged  no seam, the abort / retry switch: today's rollback (V1'), no record in the ledger
    old-master-continuation-abort-after-fence-no-release the abort after the fence point: no V1', `abortedAfterFence`, one master at a time
    old-master-continuation-kill-<point>             the old master's process dies at a named point of the install (once per volume): what the next
                                                     open settles, or the grant sent again; never a second master, nothing lost
    old-master-continuation-operator-down-hold-sticky  the operator's grant never comes (test seam): the old master is on HOLD after the wait
                                                     and stays there when the operator is back; nothing rebuilds or discards it by itself
    old-master-continuation-hold-approved-exit       the same HOLD, then a human approval (FlareCopyDiscardApproval left-rebuild): flared accepts it
                                                     once, the freeze ends, the copy is rebuilt the way it is today and never continued
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.Tests.NodeOpsSwitch
import FlareOperator.StateMachine.LeftCopy
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.OldMasterContinuation

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Tests.NodeOpsSwitch
open FlareOperator.Kubectl

/-- The shorter waits of the suites (the production candidates are minutes to hours): the grant wait 60 s, the confirm latch 30 s, a rejoin bound of
    30 min, a pin of 1 h. Read by the operator (LeftCopy.Limits.withOverrides) and by every flared (left_limits.h apply_test_overrides). -/
def testLimits : String :=
  "grant_wait_ms=60000,confirm_ttl_ms=30000,install_margin_ms=5000,rejoin_max_ms=1800000,pin_hard_cap_ms=3600000,pin_lease_ms=900000,grant_ttl_ms=600000"

/-- the file the operator's FLARE_TEST_LEFT_HOLD_FILE names: while it exists no grant is issued or sent (the operator / the API are "down") -/
def holdFile : String := "/tmp/left-hold"

/-- the operator environment of a suite that RUNS the continuation (the test-only approval seam) -/
def runEnv (extra : List (String × String) := []) : List (String × String) :=
  [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_OPERATOR_HANDOVER_WINDOW", "on"),
   (LeftCopy.testApproveEnv, "1"), ("FLARE_TEST_LEFT_LIMITS", testLimits)] ++ extra

/-- the operator environment of a suite that must see today's behaviour: the window and the continuation, no approval seam -/
def offEnv (extra : List (String × String) := []) : List (String × String) :=
  [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_OPERATOR_HANDOVER_WINDOW", "on")] ++ extra

/-- three copies on a PVC (node-local: the old master's pod is re-created on the volume it had) -/
def cfgLeft (name : String) (opEnv : List (String × String)) (flaredEnv : List (String × String) := []) : ClusterConfig :=
  { cfgOf name false true with replicas := 3, operatorEnv := opEnv, flaredEnv := flaredEnv }

-- ═══════════════════════════════════════════════════════════════════════
-- reading the cluster
-- ═══════════════════════════════════════════════════════════════════════

private def statVal (out key : String) : Option String :=
  (out.splitOn "\n").findSome? fun line =>
    let t := (line.trim.replace "\r" "")
    if t.startsWith s!"STAT {key} " then some ((t.drop s!"STAT {key} ".length).trim) else none

private def podStats (c : Ctx) (pod : String) : IO (Option String) := do
  match ← getPodIp pod c.cfg.«namespace» with
  | none => pure none
  | some ip =>
    match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace» s!"printf 'stats\\r\\n' | nc -w 3 {ip} {c.cfg.flarePort}" with
    | .ok o => pure (some o)
    | .error _ => pure none

private def flaredPods (c : Ctx) : IO (List String) :=
  getPodNames s!"cluster={c.cfg.name}" c.cfg.«namespace»

/-- (pod, stats) of every flared pod that answers -/
private def allStats (c : Ctx) : IO (List (String × String)) := do
  let mut out := []
  for p in ← flaredPods c do
    if let some s ← podStats c p then out := out ++ [(p, s)]
  pure out

/-- the pods that report the install of a continuation (`left_rejoin_installed` is not `-`) -/
private def installedPods (c : Ctx) : IO (List (String × String)) := do
  pure ((← allStats c).filterMap fun (p, s) =>
    match statVal s "left_rejoin_installed" with
    | some v => if v == "-" || v.isEmpty then none else some (p, v)
    | none => none)

private def waitInstalled (c : Ctx) (secs : Nat) : IO Bool :=
  waitForCondition "the old master reports the install of its continuation (left_rejoin_installed)" secs do
    pure !(← installedPods c).isEmpty

private def nowIso : IO String :=
  return (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim

private def operatorLogSince (c : Ctx) (since : String) : IO String := do
  match ← kubectl ["logs", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "--since-time", since, "--tail=-1"] with
  | .ok o => pure o
  | .error _ => pure ""

private def eventCount (c : Ctx) (reason : String) : IO Nat := do
  match ← kubectl ["get", "events", "-n", c.cfg.«namespace», "--field-selector", s!"reason={reason}", "-o", "jsonpath={.items[*].reason}"] with
  | .ok o => pure ((o.splitOn " ").filter (· != "")).length
  | .error _ => pure 0

private def ledgerJson (c : Ctx) : IO String := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.handovers}"] with
  | .ok o => pure o
  | .error _ => pure ""

private def nat (s : Option String) : Nat := (s.bind (·.toNat?)).getD 0

/-- the sum, over every pod, of a numeric stat -/
private def sumStat (all : List (String × String)) (key : String) : Nat :=
  all.foldl (fun acc (_, s) => acc + nat (statVal s key)) 0

private def noLeftStats (all : List (String × String)) : Option String :=
  all.findSome? fun (p, s) =>
    let guard := ((statVal s "left_guard").getD "").splitOn ":" |>.headD ""
    if (statVal s "left_rejoin_installed").isSome || (statVal s "left_rejoin_grant").isSome || (statVal s "left_rejoin_last").isSome then
      some s!"{p} reports left_rejoin_* stats"
    else if guard != "ok" && guard != "" then some s!"{p} reports left_guard {guard}"
    else none

/-- The state that decides what became of the old master's copy, printed when a suite waits for a state that does not come (49136553341: the two
    HOLD suites saw "no pod reached HOLD" and the saved logs only had the tail of the operator and of flared): every pod's `left_*` /
    copy / role stats, the operator's lines about the mark, the window, the grant and the replicas since `since`, and the recreated master's flared
    lines about the rejoin, the guard and the rebuild. -/
private def stateDiagnostics (c : Ctx) (since what : String) : IO Unit := do
  for (p, s) in ← allStats c do
    let keep := ((s.splitOn "\n").map (fun l => (l.replace "\r" "").trim)).filter fun l =>
      ["left_", "rocksdb_copy_id", "rocksdb_staged", "rocksdb_latest_sequence_number", "own_role", "own_state", "own_partition", "node_map_version", "epoch", "history"].any fun k =>
        l.startsWith ("STAT " ++ k)
    c.event s!"[{what}] {p}: {String.intercalate "; " keep}"
  let log ← operatorLogSince c since
  let marks := ["marked for the old master", "not marked", "continuation", "grant", "REPLICA REPAIR", "fence point", "HANDOVER", "WINDOW p", "FlareOldMaster", "left_", "staged"]
  let ls := ((log.splitOn "\n").filter fun x => !containsSubstr x "WINDOW TIMING" && !containsSubstr x "DEBUG" && !containsSubstr x "CONTINUOUS REPLICATION" && marks.any (containsSubstr x ·))
  for x in ls.drop (ls.length - 80) do c.event s!"[{what}] operator: {x.take 360}"
  for pod in ← flaredPods c do
    if let .ok o := (← kubectl ["logs", pod, "-n", c.cfg.«namespace», "-c", "flared", "--tail=-1"]) then
      let fl := (o.splitOn "\n").filter fun x =>
        ["left_", "left-", "rejoin", "left guard", "fence", "staged", "rebuild", "demot", "hold"].any (containsSubstr x ·)
      for x in fl.drop (fl.length - 40) do c.event s!"[{what}] {pod} flared: {x.take 300}"

-- ═══════════════════════════════════════════════════════════════════════
-- the suites' tests
-- ═══════════════════════════════════════════════════════════════════════

/-- old-master-continuation-pvc: the S1 switch, then the old master (re-created on its volume) is installed as a replica of the new history. -/
def pvcTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  match ← switchTest c .deleteMaster with
  | .pass => pure ()
  | other => return other
  if !(← waitInstalled c 420) then
    return .fail s!"the switch was clean but no old master reported the install of its continuation within 420 s (operator log: {(← operatorLogSince c t0).splitOn "\n" |>.filter (fun l => containsSubstr l "old master continuation") |>.take 12})"
  let some (pod, inst) := (← installedPods c).head? | return .fail "the install disappeared"
  IO.eprintln s!"# [{c.test}] {pod} installed: {inst}"
  let all ← allStats c
  let some st := all.lookup pod | return .fail s!"{pod} does not answer stats"
  let guard := ((statVal st "left_guard").getD "").splitOn ":" |>.headD ""
  if guard != "ok" then return .fail s!"{pod}: left_guard {guard} after the install (the freeze must end with it)"
  -- the old master's copy was continued, not rebuilt
  if nat (statVal st "rocksdb_staged_switched") != 0 then return .fail s!"{pod}: a staged rebuild switched in (the old master was rebuilt, not continued)"
  -- the continuation completes: the pin owner is released and the Event is raised
  let done ← waitForCondition "the Event FlareOldMasterContinued (the old master is past S and the pin owner released)" 300 do
    pure ((← eventCount c "FlareOldMasterContinued") > 0)
  if !done then return .fail "the old master was installed but the continuation did not complete (no FlareOldMasterContinued)"
  pure .pass

/-- old-master-continuation-limits-missing-off: no approval seam → today's path, no continuation evidence anywhere. -/
def limitsMissingOffTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  match ← switchTest c .deleteMaster with
  | .pass => pure ()
  | other => return other
  let log ← operatorLogSince c t0
  if containsSubstr log "marked for the old master continuation" then return .fail "a window was marked while the constants are not approved"
  let all ← allStats c
  if let some why := noLeftStats all then return .fail why
  if sumStat all "rocksdb_staged_switched" == 0 then
    return .fail "no staged rebuild on any pod: the old master was not rebuilt the way it is today"
  if (← eventCount c "FlareOldMasterContinued") != 0 then return .fail "a continuation completed with the constants not approved"
  pure .pass

/-- old-master-continuation-unmarked-rollback-unchanged: no seam, the abort switch: today's abort, no record of a continuation in the ledger.
    Today's abort of a window whose old master's pod is DELETED is not a rollback: the operator never sends V1' to a terminating old master
    (d32a0896, "is TERMINATING: no rollback map V1'") and hands over again. 49136553341 shows exactly that line for this suite and no V1', so the
    scenario (`deleteMasterAbortTerminating`) states that instead of waiting for a "rollback map committed" that today's operator never writes. -/
def unmarkedRollbackTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  match ← switchTest c .deleteMasterAbortTerminating with
  | .pass => pure ()
  | other => return other
  let led ← ledgerJson c
  if containsSubstr led "leftCopy" then return .fail "the ledger carries a leftCopy record although no window was marked"
  let log ← operatorLogSince c t0
  if containsSubstr log "aborted after the fence point" then return .fail "an unmarked window was treated as marked (aborted after the fence point)"
  if let some why := noLeftStats (← allStats c) then return .fail why
  pure .pass

/-- old-master-continuation-abort-after-fence-no-release: the abort after the fence point sends no V1' and ends `abortedAfterFence`; the old master
    stays fenced (never the master again) and the handover is made again, so the switch only delays. -/
def abortAfterFenceTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  -- the verdict of the switch (one master at a time, 0 acknowledged writes missing) holds whatever the window did; the scenario waits for
  -- the abort past the fence point, then removes the cut and waits for the handover to be made again
  -- the recreated old master stays fenced (never the master again, rebuilt only on approval): it is not Ready by design
  match ← switchTest c .deleteMasterAbortAfterFence (oldMasterMayStayUnready := true) with
  | .pass => pure ()
  | other => return other
  let log ← operatorLogSince c t0
  if !containsSubstr log "aborted after its fence point: no rollback map V1'" then
    return .fail "the window did not abort after its fence point: the scenario did not happen"
  -- R-NR3: no rollback map V1' was committed for this window
  if containsSubstr log "aborted map committed as v" then
    return .fail "a rollback map V1' was committed for a window aborted after its fence point"
  let led ← ledgerJson c
  IO.eprintln s!"# [{c.test}] ledger: {led.take 600}"
  pure .pass

/-- What the injected crash of the OLD MASTER's process is allowed to do to the writers, stated and bounded (never the general rule).
    After the install the old master's pod is a Ready replica of the new history, in the clients' all-pods Service; the test seam
    kills its flared process there. Until the container is back the pod's listener is gone while it is still Ready (the readiness
    probe ejects it after period 5 s x failureThreshold 3), so a connection the Service sends to it is refused: CONNERR, no reply,
    on the all-pods ("peer") path only. This is the same effect RestartWindow.lean explains for a flared restart ("the restart
    itself, not a fault of the switch"; 49120713968: 18 and 19 refusals in 326 / 361 ms, 0 on the client path, in the two suites
    whose crash point is after the install's batch). Allowed: kind CONNERR only, the client path at 0, no more than the writers
    can produce in 20 s (2 writers, one refusal per 20 ms each: RestartWindow.refusalSpacingUs), all within 20 s (the ejection
    plus the restart). The suite also requires that the crash FIRED (a restart of the old master's flared container), so this
    allowance is never used when there was no crash. A planned switch without a crash keeps the rule: 0 errors. -/
def killErrorBound : ErrorBound :=
  { kinds := ["CONNERR"], maxCount := 2 * ((20000000 + 20000 - 1) / 20000 + 1), maxWindowUs := 20000000, peerOnly := true }

/-- the restart count of the flared container of a pod -/
private def flaredRestarts (c : Ctx) (pod : String) : IO Nat := do
  match ← kubectl ["get", "pod", pod, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.containerStatuses[?(@.name==\"flared\")].restartCount}"] with
  | .ok o => pure (o.trim.toNat?.getD 0)
  | .error _ => pure 0

/-- old-master-continuation-kill-<point>: the old master's process dies once at a named point of the install. -/
def killTest (point : String) (c : Ctx) : IO TestResult := do
  match ← switchTest c .deleteMaster (errorBound := some killErrorBound) with
  | .pass => pure ()
  | other => return other
  -- the process died at the point (once), was restarted by the kubelet and the install was settled or granted again: it ends installed
  if !(← waitInstalled c 600) then
    return .fail s!"the old master's process died at {point} but the continuation did not complete (no left_rejoin_installed within 600 s)"
  let some (pod, _) := (← installedPods c).head? | return .fail "the install disappeared"
  let all ← allStats c
  let some st := all.lookup pod | return .fail s!"{pod} does not answer stats"
  let guard := ((statVal st "left_guard").getD "").splitOn ":" |>.headD ""
  if guard != "ok" then return .fail s!"{pod}: left_guard {guard} after the install that died at {point}"
  -- the crash fired (the refusals the bound allows are only explained by it)
  if (← flaredRestarts c pod) == 0 then
    return .fail (notSetUp s!"{pod} reports the install but its flared never restarted: the crash seam at {point} did not fire")
  pure .pass

/-- The human-approved exit of the HOLD (design section 8.2, `FlareCopyDiscardApproval` `left-rebuild`): the operator relays `history left_exit`, flared
    checks the pod, the copy, the window and the frozen state itself and accepts the id once. The freeze ends and the copy takes TODAY's path (a staged
    rebuild), never a continuation. -/
def approvedExit (c : Ctx) (pod : String) (st : String) : IO TestResult := do
  let ns := c.cfg.«namespace»
  let clusterUid := match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
    | .ok u => u.trim
    | .error _ => ""
  let podUid := match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
    | .ok u => u.trim
    | .error _ => ""
  let copy := (statVal st "rocksdb_copy_id").getD ""
  -- stats `left_guard_marker`: "<state> <hid>" ("-" when none)
  let marker := ((statVal st "left_guard_marker").getD "-").splitOn " "
  let hid := match marker with
    | _ :: h :: _ => h
    | _ => ""
  let guardWord := ((statVal st "left_guard").getD "").splitOn ":" |>.headD ""
  if clusterUid.isEmpty || podUid.isEmpty || copy.isEmpty || guardWord.isEmpty then
    return .fail (notSetUp s!"the approval's bindings could not be read (cluster {clusterUid}, pod {podUid}, copy {copy}, guard {guardWord})")
  let expires := (← IO.Process.output { cmd := "date", args := #["-u", "-d", "+1 hour", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
  let apply := fun (nm req : String) => do
    let hidLine := if hid.isEmpty || hid == "-" then "" else s!"\n  leftHid: {hid}"
    discard <| kubectlApplyStdin s!"apiVersion: flare.gree.net/v1alpha1\nkind: FlareCopyDiscardApproval\nmetadata:\n  name: {nm}\n  namespace: {ns}\nspec:\n  clusterUID: {clusterUid}\n  podUID: {podUid}\n  copyId: \"{copy}\"\n  requestId: {req}\n  operation: left-rebuild\n  leftReason: {guardWord}{hidLine}\n  expiresAt: \"{expires}\""
  let phaseOf := fun (nm : String) => do
    match ← kubectl ["get", "flarecopydiscardapproval", nm, "-n", ns, "-o", "jsonpath={.status.phase}|{.status.reason}"] with
    | .ok o => pure o.trim
    | .error _ => pure ""
  let staged0 := nat (statVal st "rocksdb_staged_switched")
  apply "exit-1" "omc-exit-req-1"
  let applied ← waitForCondition "the left-rebuild approval is Applied (flared answered released)" 120 do
    pure ((← phaseOf "exit-1").startsWith "Applied|")
  if !applied then return .fail s!"the approval for the HOLD was not applied: {← phaseOf "exit-1"}"
  -- the freeze ended: the guard is ok again, and the copy takes today's path (a staged rebuild), not a continuation
  let ok ← waitForCondition "the old master's guard is ok again" 120 do
    pure ((← allStats c).any fun (p, s) => p == pod && (((statVal s "left_guard").getD "").splitOn ":").headD "" == "ok")
  if !ok then return .fail s!"{pod}: left_guard is not ok after the approved exit"
  let rebuilt ← waitForCondition "the old master was rebuilt (a staged rebuild switched in) and its pod is Ready" 900 do
    let all ← allStats c
    let ready := match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "jsonpath={.status.conditions[?(@.type==\"Ready\")].status}"] with
      | .ok o => o.trim == "True"
      | .error _ => false
    let switched := match all.lookup pod with
      | some s => nat (statVal s "rocksdb_staged_switched") > staged0
      | none => false
    pure (ready && switched)
  if !rebuilt then return .fail s!"{pod}: after the approved exit no staged rebuild completed"
  let some stEnd := (← allStats c).lookup pod | return .fail s!"{pod} does not answer stats"
  if (statVal stEnd "left_rejoin_installed").any (fun v => v != "-") then return .fail s!"{pod}: the approved exit installed a continuation (it must never continue)"
  if (statVal stEnd "rocksdb_copy_id") == some copy then return .fail s!"{pod}: the copy is the one the approval named: it was not rebuilt"
  -- the id is accepted once: another object with the same request id is refused as already used (Unknown: the operator does not know whether the first was recorded)
  apply "exit-1-again" "omc-exit-req-1"
  let again ← waitForCondition "a repeat of the request id is not applied again" 120 do
    let ph ← phaseOf "exit-1-again"
    pure (ph.startsWith "Unknown|" || ph.startsWith "Refused|")
  if !again then return .fail s!"a repeat of the request id was not refused: {← phaseOf "exit-1-again"}"
  for nm in ["exit-1", "exit-1-again"] do
    discard <| kubectl ["delete", "flarecopydiscardapproval", nm, "-n", ns, "--ignore-not-found"]
  pure .pass

/-- old-master-continuation-operator-down-hold-sticky: the grant never comes → HOLD after the wait; the operator coming back changes nothing. -/
def operatorDownHoldTest (c : Ctx) (approveExit : Bool := false) : IO TestResult := do
  -- the operator's grant steps are held (test seam), as if the operator or the API were down, before anything is switched
  let hold := fun (on : Bool) => do
    let script := if on then s!"touch {holdFile}" else s!"rm -f {holdFile}"
    match ← kubectl ["exec", "-n", c.cfg.«namespace», "deploy/" ++ c.cfg.operatorName, "--", "sh", "-c", script] with
    | .ok _ => pure true
    | .error _ => pure false
  if !(← hold true) then return .fail "the test seam (the grant hold file) could not be set in the operator"
  let t0 ← nowIso
  -- the recreated old master is frozen (HOLD) and so never Ready: that is what this suite checks, not a failure of the switch
  match ← switchTest c .deleteMaster (oldMasterMayStayUnready := true) with
  | .pass => pure ()
  | other => return other
  -- the old master reaches HOLD (no_grant) after the grant wait
  -- the guard word of every pod is logged when it changes: the timeline says what the old master did instead of reaching HOLD
  let seen ← IO.mkRef ([] : List (String × String))
  let held ← waitForCondition "the old master is on HOLD (left_guard hold, no grant)" 420 do
    let all ← allStats c
    let words := all.map fun (p, s) => (p, (statVal s "left_guard").getD "?" ++ " / " ++ (statVal s "left_rejoin_last").getD "-")
    if words != (← seen.get) then
      seen.set words
      c.event s!"guard words: {words}"
    pure (all.any fun (_, s) => ((statVal s "left_guard").getD "").startsWith "hold")
  if !held then
    stateDiagnostics c t0 "no HOLD"
    return .fail "no pod reached HOLD while the grant was held back"
  let before ← allStats c
  let some (pod, st0) := before.find? (fun (_, s) => ((statVal s "left_guard").getD "").startsWith "hold") | return .fail "the HOLD vanished"
  let seq0 := statVal st0 "rocksdb_latest_sequence_number"
  -- the operator is back: the HOLD is sticky; nothing rebuilds or discards the copy, no grant is taken
  if !(← hold false) then return .fail "the hold file could not be removed"
  IO.sleep 90000
  let after ← allStats c
  let some st1 := after.lookup pod | return .fail s!"{pod} does not answer stats"
  if !((statVal st1 "left_guard").getD "").startsWith "hold" then return .fail s!"{pod}: the HOLD did not stay (now {(statVal st1 "left_guard").getD "?"})"
  if statVal st1 "rocksdb_latest_sequence_number" != seq0 then return .fail s!"{pod}: the held copy changed while it was on HOLD"
  if nat (statVal st1 "rocksdb_staged_switched") != nat (statVal st0 "rocksdb_staged_switched") then return .fail s!"{pod}: a rebuild switched in by itself"
  if (statVal st1 "left_rejoin_installed").any (fun v => v != "-") then return .fail s!"{pod}: a continuation was installed after the HOLD"
  if approveExit then return ← approvedExit c pod st1
  pure .pass

-- ═══════════════════════════════════════════════════════════════════════
-- the suites
-- ═══════════════════════════════════════════════════════════════════════

private def suiteOf (name : String) (cfg : ClusterConfig) (run : Ctx → IO TestResult) (title : String) : TestSuite :=
  let c : Ctx := { cfg, suite := name, test := name }
  { name
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := title, run := run c }] }

/-- the points of the install a process can die at (storage_rocksdb_leftrejoin.cc `crash_at`); the env seam takes the dashed form -/
def killPoints : List String := ["before-write", "between-db-and-file", "after-write", "after-memory"]

/-- a short name of a point for the cluster name (namespace names are short) -/
def shortOf (p : String) : String :=
  match p with
  | "before-write" => "bw"
  | "between-db-and-file" => "btw"
  | "after-write" => "aw"
  | "after-memory" => "am"
  | _ => "x"

def suites : List TestSuite :=
  [ suiteOf "old-master-continuation-pvc" (cfgLeft "omc-pvc" (runEnv) [("FLARE_TEST_LEFT_LIMITS", testLimits)]) pvcTest
      "S1 switch: the old master is installed as a replica of the new history (no staged rebuild, guard ok, Event)",
    suiteOf "old-master-continuation-limits-missing-off" (cfgLeft "omc-off" offEnv) limitsMissingOffTest
      "constants not approved: no window is marked, the old master takes today's path, no continuation evidence anywhere",
    suiteOf "old-master-continuation-unmarked-rollback-unchanged" (cfgLeft "omc-unm" offEnv) unmarkedRollbackTest
      "an unmarked window's abort is today's (no V1' to the terminating old master, a new handover), no leftCopy in the ledger",
    suiteOf "old-master-continuation-abort-after-fence-no-release" (cfgLeft "omc-abort" (runEnv) [("FLARE_TEST_LEFT_LIMITS", testLimits)]) abortAfterFenceTest
      "the abort after the fence point: no V1', abortedAfterFence, one master at a time",
    suiteOf "old-master-continuation-operator-down-hold-sticky"
      (cfgLeft "omc-hold" (runEnv [("FLARE_TEST_LEFT_HOLD_FILE", holdFile)]) [("FLARE_TEST_LEFT_LIMITS", testLimits)]) operatorDownHoldTest
      "the operator's grant never comes: HOLD after the wait, sticky, nothing rebuilds or discards the copy by itself",
    suiteOf "old-master-continuation-hold-approved-exit"
      (cfgLeft "omc-exit" (runEnv [("FLARE_TEST_LEFT_HOLD_FILE", holdFile)]) [("FLARE_TEST_LEFT_LIMITS", testLimits)]) (fun c => operatorDownHoldTest c (approveExit := true))
      "a HOLD ends only by a human approval (FlareCopyDiscardApproval left-rebuild): the freeze ends, the copy is rebuilt the way it is today, never continued, the id is used once" ]
  ++ killPoints.map fun p =>
    suiteOf s!"old-master-continuation-kill-{p}"
      (cfgLeft s!"omc-k-{shortOf p}" (runEnv)
        [("FLARE_TEST_LEFT_LIMITS", testLimits), ("FLARE_TEST_REJOIN_CRASH_AT", p), ("FLARE_TEST_REJOIN_CRASH_ONCE_DIR", "/data")])
      (killTest p) s!"the old master's process dies once at {p} of the install: settled or granted again, never a second master"

end FlareOperator.E2E.Tests.OldMasterContinuation

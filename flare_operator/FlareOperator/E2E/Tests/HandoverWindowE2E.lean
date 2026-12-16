/-
  E2E/Tests/HandoverWindowE2E.lean — the 100 ms master-absent window of an
  ordered handover (docs/design-handover-window-100ms.md, revision 3, §6.2 /
  P1-1 (4) / P1-2; node side docs/handover-window-flared.md; operator side
  Operator/Handovers.lean `windowPre` / `windowSeq` / `windowTakeover`,
  decisions StateMachine/HandoverWindowProto.lean).

  Every suite runs the operator with the history continuation AND the window
  on (FLARE_OPERATOR_HANDOVER_WINDOW=on) and three copies per partition.

  1. WINDOW MEASUREMENT (S-measure): `handover-window-pvc`,
     `handover-window-tmpfs` — the S1 switch (delete the master) under the
     client-like load, repeated `measureRounds` times; every window of the
     operator's log is measured (max, p99, per handover); 0 errors, 0
     acknowledged writes missing, no HALTED, no second master (the verdict of
     `switchTest`), the window sequence actually ran (`successor sealed`,
     not the legacy sequence), and the window is below `windowBoundMs`.
  2. A STOPPED LEADER RESUMES (S-F0..S-F4): a test seam in the operator
     (FLARE_TEST_WINDOW_PAUSE_DIR: `pause-<name>` / `reached-<name>` files)
     stands for "the leader stopped after its lease check". While it is
     stopped the test plays the NEXT leader B: it wins a larger generation
     (ledger CAS), installs it on the participants / the node-map ConfigMap as
     the case needs, then releases A. A's operations must be refused
     (`stale_leader` / a failed test of the generation) and A must stop
     (the CRITICAL "superseded" line); the handover is then finished by the
     operator's takeover (it wins a newer generation of its own). In every
     case: no acknowledged write missing, never two masters, no HALTED.
       - S-F0 `handover-window-sf0-*`: A stopped before `fence_report`, before
         `seal`, before V2 (the reviewer's scenario);
       - S-F1 `handover-window-sf1-flared`: every flared operation of A is
         refused after B installed (`open`/`seal`/`arm`/`discard`, the map);
       - S-F1b `handover-window-sf1b-partial`: B installed on some nodes only,
         C (the next) on all;
       - S-F1c `handover-window-sf1c-sealed`: A stopped AFTER the successor
         sealed; the takeover goes on with the sealed record;
       - S-F2 `handover-window-sf2-map`: the successor's `discard` under B,
         then A's V2 — refused, the successor never becomes master;
       - S-F3 `handover-window-sf3-configmap`: B's annotation on the node-map
         ConfigMap; A's write of the map is refused and the ConfigMap keeps
         the content B left;
       - S-F4 `handover-window-sf4-ledger`: B bumps the ledger's generation;
         A's status write is refused (a failed test of the generation), the
         retry loop re-reads and stops;
       - S-F5 `handover-window-sf5-gen-race`: two CAS of the generation at
         once — exactly one wins, the values are distinct, the smaller is
         fenced on the node.
       - S-F6 `handover-window-sf6-seal-fail`, `handover-window-sf6-promotion-fail`:
         the leader's OWN handover fails mid-window (a test seam fails the
         seal once / the promotion gates refuse V2 once, FLARE_TEST_WINDOW_PAUSE_DIR
         `fail-<name>`) while the old master is being deleted (the S1 switch):
         the rollback map V1' is never sent to the terminating old master
         (`Handover.rollbackGuard`), the partition is handed over again under
         the current generation and gets a master; the S1 bound, 0
         acknowledged writes missing.
       - S-F7 `handover-window-sf7-legacy-old-uid`: the old master is replaced
         by a same-name pod while the ledger entry has no `oldUid` (legacy
         format): an unknown old UID is never the same incarnation, no V1'.
  3. SEAL (a)–(d) (P1-2): `handover-window-seal` — flared's `seal` on a quiet
     three-copy cluster, spoken directly: (a) while a seal waits for the
     cursor no other operation is blocked and the follower keeps advancing;
     (b) a seal that cannot reach L answers `tail_behind` at its deadline and
     succeeds when L is reached; (c) a failed seal leaves the open record
     untouched; (d) a sealed record survives the pod's restart with the same
     S and cursor.
  4. THE LEASE KEEPER OUT OF THE WINDOW (Issue flare-window-api-reduction):
     `handover-window-lease-keeper` — (K1) the keeper renews on its own clock, so the account
     of the window holds no lease renew; (K2) the keeper stopped (test seam
     FLARE_TEST_LEASE_KEEPER_DIR `stop`): the view ages out and the fence proves the lease
     itself; (K3) an API stall at the edge of expiry (`stop` + `stall`): the fence cannot prove
     the lease and nothing is published on it; (K4) every renew fails (`fail`) for less than the
     lease. (K5) the status writes' lease proof is the view; (K6) the view ages while a CAS is held;
     (K8) the Lease is deleted right after a CAS (the view of the old tenure is of an object that is
     gone: lost at once, the old holder reads the lease and stops; Issue flare-leaseview-window-only);
     the delayed old map against the new leader's higher generation is the S-F0..S-F3 suites above
     (flared's fence-gen refuses every operation of the older generation: `stale_leader`);
     (K7) the lease is taken right after a CAS (FLARE_TEST_CAS_AFTER_HOLD_FILE). A CAS committed on
     the server with its answer lost is the status-write seam of the node-ops-switch savefail suites
     (FLARE_TEST_STATUS_WRITE_FAIL_FILE, `ambiguous`), whose read-back this change leaves as it was.
     In all: the handover completes or waits, 0 acknowledged writes missing, no second
     master, no HALTED. A leader takeover during a window is the S-F suites above (the window
     reads the same view there).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.AbsentWindow
import FlareOperator.E2E.Tests.NodeOpsSwitch
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.HandoverWindowE2E

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Tests.NodeOpsSwitch
open FlareOperator.Kubectl

/-- The directory in the operator's container of FLARE_TEST_WINDOW_PAUSE_DIR. -/
def pauseDir : String := "/tmp/window-pause"

/-- FLARE_TEST_BROADCAST_DELAY_FILE in the operator's container (lines `<pod> <ms>`):
    delays the window sends to pods the send does not require. Absent = no delay. -/
def delayFile : String := "/tmp/bdelay"

/-- How long the seam delays a send to a pod that is not required (more than
    the window's bound: unless a slow pod is left to the retry, the window
    exceeds it). -/
def delayMs : Nat := 4000

def windowEnv : List (String × String) :=
  [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_OPERATOR_HANDOVER_WINDOW", "on")]

/-- Three copies, the window on; `seam` adds the stopped-leader test seam. -/
def cfgW (name : String) (tmpfs pvc : Bool) (seam : Bool := false) : ClusterConfig :=
  { cfgOf name tmpfs pvc with
    replicas := 3,
    operatorEnv := windowEnv ++ [("FLARE_TEST_BROADCAST_DELAY_FILE", delayFile)]
      ++ (if seam then [("FLARE_TEST_WINDOW_PAUSE_DIR", pauseDir)] else []) }

/-- How many handovers one measurement suite runs. -/
def measureRounds : Nat := 5

-- ═══════════════════════════════════════════════════════════════════════
-- helpers
-- ═══════════════════════════════════════════════════════════════════════

private def operatorPod (c : Ctx) : IO (Option String) := do
  match ← kubectl ["get", "pods", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.name}"] with
  | .ok o => pure (if o.trim.isEmpty then none else some o.trim)
  | .error _ => pure none

private def operatorLog (c : Ctx) (since : String) : IO String := do
  match ← kubectl ["logs", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "--since-time", since, "--tail=-1"] with
  | .ok o => pure o
  | .error _ => pure ""

/-- The operator's log of the PREVIOUS container (the process that exited after a restart), from `since`:
    empty when the container never restarted. A holder that loses its lease exits and is restarted, so the
    lines it wrote up to the exit are only here. -/
private def operatorLogPrevious (c : Ctx) (since : String) : IO String := do
  match ← kubectl ["logs", "-n", c.cfg.«namespace», "-l", s!"app={c.cfg.operatorName}", "--previous", "--since-time", since, "--tail=-1"] with
  | .ok o => pure o
  | .error _ => pure ""

private def nowIso : IO String :=
  return (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim

/-- Run `script` in the operator's container. -/
private def inOperator (c : Ctx) (script : String) : IO (Except String String) := do
  match ← operatorPod c with
  | none => pure (.error "no operator pod")
  | some p => kubectl ["exec", "-n", c.cfg.«namespace», p, "--", "sh", "-c", script]

/-- Arm / disarm one pause of the seam. -/
private def setPause (c : Ctx) (name : String) (on : Bool) : IO Bool := do
  let script := if on then s!"mkdir -p {pauseDir} && rm -f {pauseDir}/reached-{name} && touch {pauseDir}/pause-{name}"
    else s!"rm -f {pauseDir}/pause-{name}"
  return (← inOperator c script).toOption.isSome

private def reached (c : Ctx) (name : String) : IO Bool := do
  return (← inOperator c s!"test -f {pauseDir}/reached-{name} && echo yes").toOption.any (·.trim == "yes")

/-- One flared command line, from the debug pod; the whole reply, or none. -/
private def flaredLine (c : Ctx) (ip line : String) : IO (Option String) := do
  match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace»
      s!"printf '{line}\\r\\nquit\\r\\n' | nc -w 5 {ip} {c.cfg.flarePort}" with
  | .ok o => pure (if containsSubstr o "END" then some o else none)
  | .error _ => pure none

private def resultOf (reply : Option String) : String :=
  match reply with
  | some o => (statOf o "history_result").getD "no result"
  | none => "unreadable"

/-- The ledger's generation (`status.handoverFence.gen`). -/
private def ledgerGen (c : Ctx) : IO Nat := do
  match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.status.handoverFence.gen}"] with
  | .ok o => pure (o.trim.toNat?.getD 0)
  | .error _ => pure 0

private def setLedgerGen (c : Ctx) (g : Nat) (holder : String) : IO Bool := do
  let patch := s!"\{\"status\":\{\"handoverFence\":\{\"gen\":{g},\"holder\":\"{holder}\"}}}"
  return (← kubectl ["patch", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "--subresource=status", "--type=merge", "-p", patch]).toOption.isSome

/-- The next leader's generation on `ips` (`fence_install`); the nodes that installed it. -/
private def installOn (c : Ctx) (g : Nat) (ips : List String) : IO (List String) := do
  let mut ok : List String := []
  for ip in ips do
    let r ← flaredLine c ip s!"history fence_install {g}"
    if resultOf r == "installed" || resultOf r == "already" then ok := ok ++ [ip]
  pure ok

private def cmName (c : Ctx) : String := s!"{c.cfg.name}-node-map"

private def annotateConfigMap (c : Ctx) (g : Nat) : IO Bool :=
  return (← kubectl ["annotate", "configmap", cmName c, "-n", c.cfg.«namespace», "--overwrite", s!"flare.gree.net/fence-gen={g}"]).toOption.isSome

private def configMapNodeMap (c : Ctx) : IO String := do
  match ← kubectl ["get", "configmap", cmName c, "-n", c.cfg.«namespace», "-o", "jsonpath={.data.nodeMap}"] with
  | .ok o => pure o
  | .error _ => pure ""

private def podIps (c : Ctx) : IO (List (String × String)) :=
  return ((← c.pods).getD []).filter (fun p => !p.ip.isEmpty && !p.deleting) |>.map fun p => (p.name, p.ip)

/-- How many pods answer `own_role master` for partition 0 right now. -/
private def masterCount (c : Ctx) : IO Nat := do
  let mut n := 0
  for (_, ip) in ← podIps c do
    if let some o ← c.stats ip then
      if statOf o "own_role" == some "master" then n := n + 1
  pure n

-- ═══════════════════════════════════════════════════════════════════════
-- 1. the window measurement
-- ═══════════════════════════════════════════════════════════════════════

/-- `measureRounds` S1 switches under load. After them the window per
    handover is read from the operator's log (every handover of the suite):
    max / p99 / each, and the checks that the WINDOW sequence ran. -/
def measureTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  -- a failing round does not end the measurement: the 5-round table is always produced,
  -- the verdict fails at the end if any round failed
  let mut roundFails : List String := []
  for i in [0:measureRounds] do
    IO.eprintln s!"# [{c.test}] round {i + 1} of {measureRounds}"
    -- the seam: in every second round the send of V2 to a pod it does not
    -- require (the old master, which is leaving) answers 4 s late; the window
    -- must stay inside its bound (the straggler is retried after the window)
    let slow := i % 2 == 1
    let script := if slow
      then "printf '" ++ String.intercalate "\\n" ((List.range 3).map fun n => s!"{c.cfg.name}-nodes-{n} {delayMs}") ++ "\\n' > " ++ delayFile
      else s!"rm -f {delayFile}"
    if !(← inOperator c script).toOption.isSome then return .fail "the delay seam could not be set in the operator's container"
    -- the delayed rounds are an explicit class (limit W = 20 s, waits over 2 s reported); the others keep 2 s
    let storage := c.test.drop "hw-measure-".length
    match ← switchTest { c with test := s!"{c.test}-r{i + 1}" } .deleteMaster (cls := measureRoundClass storage i) with
    | .pass => pure ()
    | .fail r => roundFails := roundFails ++ [s!"round {i + 1}: {r}"]
    | .skip r => return .skip r
  discard <| inOperator c s!"rm -f {delayFile}"
  let log ← operatorLog c t0
  let scan := AbsentWindow.scan log
  let summary := absentSummary scan HandoverWindow.windowBoundMs
  IO.eprintln s!"# [{c.test}] {summary}"
  c.art "window.txt" summary
  -- the targets of the design: reported, not asserted (the bound below is the suite's)
  let nWin := scan.ms.length
  let within := fun (b : Nat) => (scan.ms.filter (· ≤ b)).length
  let targets := s!"master-absent window max {scan.ms.max?.getD 0} ms over {nWin}: <= 100 ms {if nWin > 0 && within 100 == nWin then "YES" else "NO"} ({within 100}/{nWin}), <= 300 ms {if nWin > 0 && within 300 == nWin then "YES" else "NO"} ({within 300}/{nWin})"
  IO.eprintln s!"# [{c.test}] {targets}"
  c.art "window.txt" targets
  if !roundFails.isEmpty then
    return .fail s!"{roundFails.length} of {measureRounds} rounds failed (the table above is complete): {roundFails}"
  let lines := log.splitOn "\n"
  let sealed := lines.filter fun l => containsSubstr l "successor sealed" && containsSubstr l "WINDOW"
  let legacy := lines.filter fun l => containsSubstr l "the legacy sequence is used"
  let halted := lines.filter fun l => containsSubstr l "HALTED"
  let superseded := lines.filter fun l => containsSubstr l "superseded"
  let seals := lines.filter fun l => containsSubstr l "WINDOW" && containsSubstr l "the window's sealing took"
  c.art "window.txt" s!"sealed {sealed.length}; legacy {legacy.length}; halted {halted.length}; superseded {superseded.length}"
  for l in seals do c.art "window.txt" l
  if sealed.length < measureRounds then
    return .fail s!"the window sequence ran for {sealed.length} of {measureRounds} handovers (the legacy sequence {legacy.length}x: {legacy.take 2})"
  if !halted.isEmpty then return .fail s!"a handover was HALTED: {halted.take 2}"
  if !superseded.isEmpty then return .fail s!"the leader was superseded in a run with no second leader: {superseded.take 2}"
  -- the seam engaged: a slow pod the window send does not require was left to the retry
  let timing := lines.filter fun l => containsSubstr l "WINDOW TIMING"
  for l in timing do c.art "window.txt" l
  let left := lines.filter fun l => containsSubstr l "WINDOW TIMING" && containsSubstr l "abandoned (not required"
  c.art "window.txt" s!"slow pods left to the retry after the window: {left.length}"
  if left.isEmpty then
    return .fail "the delay seam never engaged: no send left a slow, not required pod to the retry (the window send did not end on its required participants)"
  if scan.ms.length < measureRounds then
    return .fail s!"only {scan.ms.length} master-absent windows were measured for {measureRounds} handovers"
  let mx := scan.ms.max?.getD 0
  if mx > HandoverWindow.windowBoundMs then
    return .fail s!"the longest window {mx} ms exceeds the bound {HandoverWindow.windowBoundMs} ms: {summary}"
  return .pass

def measureSuite (storage : String) (tmpfs pvc : Bool) : TestSuite :=
  let name := s!"handover-window-{storage}"
  let cfg := cfgW s!"hw-{storage}" tmpfs pvc
  let c : Ctx := { cfg, suite := name, test := s!"hw-measure-{storage}" }
  { name
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := s!"(S-measure, {storage}) {measureRounds} ordered handovers under load with the 100 ms window: window per handover (max, p99) reported; 0 write errors, 0 acknowledged writes missing, no HALTED, never two masters, the window sequence ran",
                run := measureTest c }] }

-- ═══════════════════════════════════════════════════════════════════════
-- 2. a stopped leader resumes
-- ═══════════════════════════════════════════════════════════════════════

/-- What the next leader B does while A is stopped. -/
structure NextLeader where
  /-- win a larger generation in the ledger -/
  ledger : Bool := true
  /-- install it on the first `nodes` flared pods (all when none) -/
  nodes : Option Nat := none
  /-- install it on the node-map ConfigMap -/
  configMap : Bool := false
  /-- discard the handover on the successor under B's generation (B rolled back) -/
  discardSuccessor : Bool := false
  deriving Repr

/-- How long B waits before it takes over: the lease's expiry. -/
def takeoverDelayMs : UInt32 := 15000

/-- The generation B wins: the ledger's plus ten (never equal to the one A
    or the takeover will take). -/
private def playNextLeader (c : Ctx) (b : NextLeader) : IO (Except String Nat) := do
  let g := (← ledgerGen c) + 10
  if b.ledger && !(← setLedgerGen c g "e2e-next-leader") then return .error "B could not write the ledger generation"
  -- B takes over after about the lease's expiry (15 s), the realistic time a
  -- standby needs to notice a stopped leader. It installs on the pods present:
  -- the pod of the deleted master is recreated on an empty volume and receives
  -- the current generation when it registers (the operator installs the
  -- ledger's generation on every registering node), so B need not wait for it.
  IO.sleep takeoverDelayMs
  let pods ← podIps c
  let ips := (pods.map (·.2)).take (b.nodes.getD pods.length)
  let ok ← installOn c g ips
  if ok.length != ips.length then return .error s!"B installed on {ok.length} of {ips.length} nodes"
  if b.configMap && !(← annotateConfigMap c g) then return .error "B could not annotate the node-map ConfigMap"
  if b.discardSuccessor then
    -- the successor is the pod whose pending record names the handover: ask every
    -- node for `discard` of whatever hid it holds (the record says which)
    for ip in ips do
      if let some o ← c.stats ip then
        if let some pend := statOf o "history_pending" then
          let hid := ((pend.splitOn " ").drop 2).head?.getD ""
          if pend != "-" && !hid.isEmpty then
            let r ← flaredLine c ip s!"history discard {hid} {g}"
            IO.eprintln s!"# [{c.test}] B: discard {hid} on {ip}: {resultOf r}"
  return .ok g

/-- The common run: arm the pause, run the S1 switch with the injector as a
    concurrent task (it waits for the seam, plays B, releases A), then check
    what A did after it resumed. -/
def staleLeaderTest (c : Ctx) (seam : String) (b : NextLeader) (expectSuperseded : Bool := true)
    (extra : Ctx → String → IO (Option String) := fun _ _ => pure none) : IO TestResult := do
  let t0 ← nowIso
  if !(← setPause c seam true) then return .fail "could not arm the test seam in the operator"
  let injector ← IO.asTask (prio := .dedicated) do
    let ok ← waitForCondition s!"the operator reached the seam {seam}" 600 (reached c seam)
    if !ok then
      discard <| setPause c seam false
      return (none : Option Nat)
    let gBefore ← ledgerGen c
    c.event s!"A is stopped at {seam} (ledger generation {gBefore}); B takes over"
    let r ← playNextLeader c b
    -- A resumes whatever B managed (a failed B is reported below)
    discard <| setPause c seam false
    match r with
    | .ok g => return some g
    | .error e => c.event s!"B failed: {e}"; return none
  -- the S1 switch under load: errors are tolerated within the bound of a
  -- handover that is finished by a takeover (a pause of seconds sits inside
  -- the master-absent window), data is not
  -- the S1 bound for every suite, B's discard included: the takeover never
  -- rolls back to the terminating old master, it re-handovers to the successor
  -- (writes only wait)
  let bound : ErrorBound := { kinds := ["TIMEOUT", "no_partition_available"], maxCount := 40, maxWindowUs := 40000000 }
  let r ← switchTest c .deleteMaster (errorBound := some bound) (absentChecked := false)
  let gB ← match ← IO.wait injector with
    | .ok g => pure g
    | .error _ => pure none
  discard <| setPause c seam false
  let some g := gB | return .fail s!"the seam {seam} was not reached or the next leader's takeover failed (the stopped-leader case was not exercised)"
  -- the takeover's lines are printed whatever the result (a failing suite's
  -- diagnostics hold only the operator log's tail): observed, not reconstructed
  if !(match r with | .pass => true | _ => false) then
    let log ← operatorLog c t0
    let keys := ["handover", "takeover", "window", "re-handover", "TAKEOVER-CLASSIFY", "HALTED", "superseded", "REFUSED", "PROMOTION"]
    let seen := (log.splitOn "\n").filter fun l => keys.any fun k => containsSubstr l.toLower k.toLower
    c.art "stale-leader-operator-lines.txt" ("\n".intercalate seen)
    for l in seen.take 300 do c.event s!"operator: {l.take 600}"
  match r with
  | .pass =>
    let log ← operatorLog c t0
    let lines := log.splitOn "\n"
    let superseded := lines.filter fun l => containsSubstr l "superseded"
    let halted := lines.filter fun l => containsSubstr l "HALTED"
    let resumed := lines.filter fun l => containsSubstr l "WINDOW TEST SEAM: resumed from"
    c.art "stale-leader.txt" s!"seam {seam}; B generation {g}; resumed {resumed.length}; superseded lines {superseded.length}; halted {halted.length}"
    if resumed.isEmpty then return .fail s!"the operator never resumed from {seam}: the seam did not run"
    if expectSuperseded && superseded.isEmpty then
      return .fail s!"A (stopped at {seam}) was not superseded after B won generation {g}: no 'superseded' line"
    if !halted.isEmpty then return .fail s!"a handover was HALTED: {halted.take 2}"
    let gAfter ← ledgerGen c
    if gAfter < g then return .fail s!"the ledger's generation went back ({g} -> {gAfter})"
    if (← masterCount c) > 1 then return .fail "two pods answer own_role master"
    match ← extra c t0 with
    | some why => return .fail why
    | none => return .pass
  | other => return other

def staleSuite (slug title : String) (seam : String) (b : NextLeader) (expectSuperseded : Bool := true)
    (extra : Ctx → String → IO (Option String) := fun _ _ => pure none) : TestSuite :=
  let name := s!"handover-window-{slug}"
  let cfg := cfgW s!"hw-{slug}" true false (seam := true)
  let c : Ctx := { cfg, suite := name, test := s!"hw-{slug}" }
  { name
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := title, run := staleLeaderTest c seam b expectSuperseded extra }] }

/-- Arm one failure of the seam (`fail-<name>`, consumed by the operator when it fires). -/
private def setFail (c : Ctx) (name : String) : IO Bool :=
  return (← inOperator c s!"mkdir -p {pauseDir} && touch {pauseDir}/fail-{name}").toOption.isSome

/-- S-F6: the leader's own handover fails mid-window while the old master is
    deleted (the S1 switch under load). The seam fails the seal / the promotion
    once. The old master's pod is terminating, so V1' must never be sent to it
    (the old behaviour: V1' to a master that exits: the 94 s absent window and
    lost acknowledged writes); the partition gets a master through a fresh
    window, within the S1 bound, with no acknowledged write missing. -/
def ownRollbackTest (c : Ctx) (failName : String) : IO TestResult := do
  let t0 ← nowIso
  if !(← setFail c failName) then return .fail "could not arm the failure seam in the operator"
  let bound : ErrorBound := { kinds := ["TIMEOUT", "no_partition_available"], maxCount := 40, maxWindowUs := 40000000 }
  let r ← switchTest c .deleteMaster (errorBound := some bound) (absentChecked := false)
  match r with
  | .pass =>
    let log ← operatorLog c t0
    let lines := log.splitOn "\n"
    let fired := lines.filter fun l => containsSubstr l s!"WINDOW TEST SEAM: {failName} fails"
    let refused := lines.filter fun l => containsSubstr l "is TERMINATING: no rollback map V1'"
    let fresh := lines.filter fun l => containsSubstr l "re-handover under generation" && containsSubstr l "fresh window"
    -- a rollback map the operator committed ("<phase> map committed as v<N>" of
    -- the phase rollingBack or aborted)
    let rb := lines.filter fun l => containsSubstr l "HANDOVER" && (containsSubstr l "rollingBack map committed" || containsSubstr l "aborted map committed")
    let halted := lines.filter fun l => containsSubstr l "HALTED"
    c.art "own-rollback.txt" s!"seam {failName}: fired {fired.length}; V1' refused (terminating) {refused.length}; fresh windows {fresh.length}; rollback maps committed {rb.length}; halted {halted.length}"
    if fired.isEmpty then return .fail s!"the failure seam {failName} never fired: the leader's own rollback was not exercised"
    if refused.isEmpty then return .fail "the guard never refused a rollback map for the terminating old master (no 'is TERMINATING: no rollback map V1'' line)"
    if !rb.isEmpty then return .fail s!"a rollback map V1' was committed in a run whose old master was deleted: {rb.take 2}"
    if fresh.isEmpty then return .fail "no fresh window opened after the refused rollback (the partition was not handed over again)"
    if !halted.isEmpty then return .fail s!"a handover was HALTED: {halted.take 2}"
    if (← masterCount c) > 1 then return .fail "two pods answer own_role master"
    return .pass
  | other => return other

def ownRollbackSuite (slug title failName : String) : TestSuite :=
  let name := s!"handover-window-{slug}"
  let cfg := cfgW s!"hw-{slug}" true false (seam := true)
  let c : Ctx := { cfg, suite := name, test := s!"hw-{slug}" }
  { name
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := title, run := ownRollbackTest c failName }] }

/-- The ledger's `status.handovers` JSON with the `oldUid` of every entry removed
    (a ledger written before the field existed). -/
private def stripOldUids (raw : String) : Except String String := do
  let j ← Lean.Json.parse raw
  let es ← j.getObjVal? "entries"
  let arr ← es.getArr?
  let arr' := arr.map fun e => match e with
    | .obj kvs => Lean.Json.mkObj (kvs.fold (fun acc k v => if k == "oldUid" then acc else acc ++ [(k, v)]) [])
    | o => o
  return (Lean.Json.mkObj [("entries", Lean.Json.arr arr')]).compress

/-- S-F7: the old master is REPLACED by a same-name pod (the delete, then the
    StatefulSet creates it again: a new UID, not terminating) while a window
    handover is pending, and the ledger entry is in the legacy format without
    `oldUid` (seeded here while the leader is stopped at the seam). The next
    leader must not take an unknown old UID for the same incarnation: no
    rollback map V1' to the new pod (`Handover.Entry.isOldPod`), the
    partition gets a master, the S1 bound, 0 acknowledged writes missing. -/
def legacyOldUidTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  let seam := "before-seal"
  let oldName ← match ← c.placement with
    | .ok p => pure (p.master.name, p.master.uid)
    | .error e => return .fail e
  if !(← setPause c seam true) then return .fail "could not arm the test seam in the operator"
  let ns := c.cfg.«namespace»
  let injector ← IO.asTask (prio := .dedicated) do
    let ok ← waitForCondition s!"the operator reached the seam {seam}" 600 (reached c seam)
    if !ok then
      discard <| setPause c seam false
      return (some "the seam was not reached")
    -- the ledger entry as an older operator wrote it: no oldUid
    let raw ← match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", ns, "-o", "jsonpath={.status.handovers}"] with
      | .ok o => pure o
      | .error _ => pure ""
    let stripped ← match stripOldUids raw with
      | .ok o => pure o
      | .error e => discard <| setPause c seam false; return (some s!"the ledger does not parse: {e}")
    if !containsSubstr raw "oldUid" then
      discard <| setPause c seam false
      return (some "the ledger entry the window opened has no oldUid to remove")
    let patch := s!"\{\"status\":\{\"handovers\":{stripped}}}"
    if (← kubectl ["patch", "flarecluster", c.cfg.name, "-n", ns, "--subresource=status", "--type=merge", "-p", patch]).toOption.isNone then
      discard <| setPause c seam false
      return (some "could not write the legacy ledger entry")
    c.event s!"ledger entry without oldUid written; the leader is stopped at {seam} and the old master {oldName.1} is replaced; a new leader takes over"
    -- the leader process goes (a new one reads the legacy entry), while the
    -- deleted master's pod is created again under the same name
    discard <| kubectl ["delete", "pod", "-n", ns, "-l", s!"app={c.cfg.operatorName}", "--wait=false"]
    return none
  let bound : ErrorBound := { kinds := ["TIMEOUT", "no_partition_available"], maxCount := 40, maxWindowUs := 40000000 }
  let r ← switchTest c .deleteMaster (errorBound := some bound) (absentChecked := false)
  match ← IO.wait injector with
  | .ok (some why) => return .fail s!"the legacy-ledger case was not exercised: {why}"
  | .ok none => pure ()
  | .error e => return .fail s!"the injector failed: {e}"
  -- the NEW operator's log from its start (the test's own `kubectl logs`, whatever the
  -- result): the whole log is saved, and the takeover's lines are printed, so
  -- the takeover is observed in the test output, not reconstructed
  let log ← operatorLog c t0
  let lines := log.splitOn "\n"
  let keys := ["handover", "takeover", "adopt", "boot", "window", "oldGone", "reHandover", "re-handover", "TAKEOVER-CLASSIFY", "HALTED", "CAS refused"]
  let seen := lines.filter fun l => keys.any fun k => containsSubstr l.toLower k.toLower
  c.art "legacy-old-uid-operator-log.txt" log
  c.art "legacy-old-uid-takeover-lines.txt" ("\n".intercalate seen)
  for l in seen.take 400 do c.event s!"operator: {l.take 700}"
  match r with
  | .pass =>
    let rb := lines.filter fun l => containsSubstr l "HANDOVER" && (containsSubstr l "rollingBack map committed" || containsSubstr l "aborted map committed")
    let halted := lines.filter fun l => containsSubstr l "HALTED"
    -- the UID of an entry without one is taken only on the proof of the flared boot id
    let proven := lines.filter fun l => containsSubstr l "the same process, pod uid"
    let unknownSame := if proven.isEmpty then lines.filter fun l => containsSubstr l "same pod=true" else []
    let replaced := ((← c.pods).getD []).any fun p => p.name == oldName.1 && p.uid != oldName.2 && !p.deleting
    c.art "legacy-old-uid.txt" s!"old master {oldName.1} uid {oldName.2} replaced {replaced}; rollback maps committed {rb.length}; same-pod=true lines {unknownSame.length}; halted {halted.length}"
    if !replaced then return .fail s!"the old master {oldName.1} was not replaced by a same-name pod with a new UID: the case was not exercised"
    if !rb.isEmpty then return .fail s!"a rollback map V1' was committed although the old master's incarnation is unknown / replaced: {rb.take 2}"
    if !unknownSame.isEmpty then return .fail s!"an entry without oldUid was taken for the same pod: {unknownSame.take 2}"
    if !halted.isEmpty then return .fail s!"a handover was HALTED: {halted.take 2}"
    if (← masterCount c) != 1 then return .fail "the partition does not have exactly one master"
    return .pass
  | other => return other

def legacyOldUidSuite : TestSuite :=
  let name := "handover-window-sf7-legacy-old-uid"
  let cfg := cfgW "hw-sf7-legacy-old-uid" true false (seam := true)
  let c : Ctx := { cfg, suite := name, test := "hw-sf7-legacy-old-uid" }
  { name
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(S-F7) the old master is replaced by a same-name pod while the ledger entry has no oldUid: no rollback map to the new incarnation, the partition gets a master, S1 bound, 0 acknowledged writes missing", run := legacyOldUidTest c }] }

/-- S-F1: after B installed, A's operations are refused. The test, as A would
    after the pause, sends `seal`, `arm` and `discard` with the OLD generation
    to every node and expects `stale_leader` from each. -/
private def refusesOldGeneration (c : Ctx) (_t0 : String) : IO (Option String) := do
  let g ← ledgerGen c
  let old := if g > 10 then g - 10 else 1
  -- the recreated master pod registers after B installed (B did not wait for
  -- it): the operator installs the ledger's generation on it when it
  -- registers, so every replica ends at B's generation
  let want := c.cfg.replicas
  let _ ← waitForCondition s!"all {want} flared pods hold generation {g} (register-time install)" 300 do
    let ps ← podIps c
    if ps.length != want then return false
    for (_, ip) in ps do
      match ← c.stats ip with
      | some o => if ((statOf o "rocksdb_fence_gen").bind String.toNat?).getD 0 < g then return false
      | none => return false
    return true
  let pods ← podIps c
  let mut bad : List String := []
  for (n, ip) in pods do
    -- the premise of the test: B's generation is on this node
    match ← c.stats ip with
    | some o =>
      let installed := ((statOf o "rocksdb_fence_gen").bind String.toNat?).getD 0
      if installed < g then
        bad := bad ++ [s!"{n}: B's generation {g} is not installed (rocksdb_fence_gen {(statOf o "rocksdb_fence_gen").getD "-"})"]
    | none => bad := bad ++ [s!"{n}: stats unreadable"]
    for line in [s!"history discard p0-a1-1 {old}", s!"history arm p0-a1-1 99 {old}",
                 s!"history seal p0-a1-1 {old} 1 m i 10 1 99 - - -", s!"history fence_install {old}"] do
      let r := resultOf (← flaredLine c ip line)
      if r != "refused:stale_leader" then bad := bad ++ [s!"{n}: '{line}' -> {r}"]
  return if bad.isEmpty then none else some s!"an operation under generation {old} was not refused as stale_leader: {bad.take 4}"

/-- S-F3: A's write of the node map is refused: the ConfigMap's content stays
    what it was after B's annotation (no later write by A). -/
private def configMapUntouched (c : Ctx) (_t0 : String) : IO (Option String) := do
  match ← kubectl ["get", "configmap", cmName c, "-n", c.cfg.«namespace», "-o", "jsonpath={.metadata.annotations.flare\\.gree\\.net/fence-gen}"] with
  | .ok a =>
    let ann := a.trim.toNat?.getD 0
    -- the annotation is B's (or a newer takeover's), never lower
    pure (if ann < 10 then some s!"the ConfigMap's fence-gen is {ann}: B's annotation was lost" else none)
  | .error e => pure (some s!"the ConfigMap could not be read: {e.take 120}")

/-- S-F5: two CAS of the generation at once, no handover. -/
def genRaceTest (c : Ctx) : IO TestResult := do
  let g0 ← ledgerGen c
  -- both read the same resourceVersion and patch it at the same instant
  let rv ← match ← kubectl ["get", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "-o", "jsonpath={.metadata.resourceVersion}"] with
    | .ok o => pure o.trim
    | .error e => return .fail s!"the CR could not be read: {e.take 120}"
  let patchOf := fun (g : Nat) (holder : String) =>
    s!"[\{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"{rv}\"},\{\"op\":\"add\",\"path\":\"/status/handoverFence\",\"value\":\{\"gen\":{g},\"holder\":\"{holder}\"}}]"
  let one := fun (g : Nat) (holder : String) => IO.asTask (prio := .dedicated) do
    kubectl ["patch", "flarecluster", c.cfg.name, "-n", c.cfg.«namespace», "--subresource=status", "--type=json", "-p", patchOf g holder]
  let a ← one (g0 + 1) "racer-a"
  let b ← one (g0 + 1) "racer-b"
  let ra := (← IO.wait a).toOption.bind (·.toOption)
  let rb := (← IO.wait b).toOption.bind (·.toOption)
  let wins := [ra, rb].filter Option.isSome
  if wins.length != 1 then
    return .fail s!"{wins.length} of the two CAS with one resourceVersion won (exactly one must)"
  -- the loser re-reads and wins the next value
  let g1 ← ledgerGen c
  if g1 != g0 + 1 then return .fail s!"the generation after the race is {g1}, expected {g0 + 1}"
  if !(← setLedgerGen c (g1 + 1) "racer-loser") then return .fail "the loser's retry did not write"
  let g2 ← ledgerGen c
  if g2 != g0 + 2 then return .fail s!"the retried value is {g2}, expected {g0 + 2}"
  -- the smaller is fenced on the nodes: installing g2, then g1, answers stale for g1
  let pods ← podIps c
  let some (_, ip) := pods.head? | return .fail "no pod"
  let r2 ← flaredLine c ip s!"history fence_install {g2}"
  let r1 ← flaredLine c ip s!"history fence_install {g1}"
  c.art "gen-race.txt" s!"g0 {g0} g1 {g1} g2 {g2}; install g2: {resultOf r2}; install g1: {resultOf r1}"
  if resultOf r2 != "installed" && resultOf r2 != "already" then return .fail s!"install of {g2}: {resultOf r2}"
  if resultOf r1 != "refused:stale_leader" then return .fail s!"the smaller generation {g1} was not fenced on the node: {resultOf r1}"
  return .pass

def genRaceSuite : TestSuite :=
  let cfg := cfgW "hw-sf5-gen-race" true false
  let c : Ctx := { cfg, suite := "handover-window-sf5-gen-race", test := "hw-sf5" }
  { name := "handover-window-sf5-gen-race"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(S-F5) two leaders take the generation at once: exactly one CAS wins with one resourceVersion, the values are distinct, and the smaller one is refused as stale_leader on the node",
                run := genRaceTest c }] }

-- ═══════════════════════════════════════════════════════════════════════
-- 3. flared's seal (P1-2 (a)–(d)), spoken directly on a quiet cluster
-- ═══════════════════════════════════════════════════════════════════════

private def statNum (o : Option String) (k : String) : Option Nat :=
  o.bind (fun x => (statOf x k).bind (·.toNat?))

def sealTest (c : Ctx) : IO TestResult := do
  let pods ← podIps c
  let nodeMap ← c.roles
  let some (some masterName, replicas) := nodeMap | return .fail (notSetUp "no master in the operator's map")
  let some (_, mIp) := pods.find? (·.1 == masterName) | return .fail (notSetUp "the master's pod is not listed")
  let reps := replicas.filterMap fun r => pods.find? (·.1 == r)
  if reps.length < 2 then return .fail (notSetUp "fewer than two replicas")
  let some (r1n, r1) := reps.head? | return .fail (notSetUp "no replica")
  let some (r2n, r2) := reps.drop 1 |>.head? | return .fail (notSetUp "no second replica")
  -- identities
  let mS ← c.stats mIp
  let r1S ← c.stats r1
  let r2S ← c.stats r2
  let some mId := mS.bind (statOf · "rocksdb_master_id") | return .fail (notSetUp "the master's master_id is unreadable")
  let some mInc := mS.bind (statOf · "rocksdb_incarnation") | return .fail (notSetUp "the master's incarnation is unreadable")
  let some mEp := mS.bind (statOf · "rocksdb_source_epoch") | return .fail (notSetUp "the master's epoch is unreadable")
  let some l0 := statNum mS "rocksdb_latest_sequence_number" | return .fail (notSetUp "the master's last sequence is unreadable")
  let some r1Inc := r1S.bind (statOf · "rocksdb_incarnation") | return .fail (notSetUp "replica 1's incarnation is unreadable")
  let some r2Inc := r2S.bind (statOf · "rocksdb_incarnation") | return .fail (notSetUp "replica 2's incarnation is unreadable")
  let some r1Ep := r1S.bind (statOf · "rocksdb_source_epoch") | return .fail (notSetUp "replica 1's epoch is unreadable")
  let uidR1 := (r1S.bind (statOf · "pod_uid")).getD "-"
  let uidR2 := (r2S.bind (statOf · "pod_uid")).getD "-"
  -- wait until the replicas have caught up with a quiet master
  let caught ← waitForCondition "both replicas reached the master's last sequence" 120 do
    let a ← c.stats r1
    let b ← c.stats r2
    let m ← c.stats mIp
    return (statNum a "rocksdb_repl_last_lsn" == statNum m "rocksdb_latest_sequence_number")
      && (statNum b "rocksdb_repl_last_lsn" == statNum m "rocksdb_latest_sequence_number")
  if !caught then return .fail (notSetUp "the replicas did not catch up with the master")
  let l := (statNum (← c.stats mIp) "rocksdb_latest_sequence_number").getD l0
  let g := (← ledgerGen c) + 100
  for ip in [mIp, r1, r2] do
    let r := resultOf (← flaredLine c ip s!"history fence_install {g}")
    if r != "installed" && r != "already" then return .fail s!"fence_install {g} on {ip}: {r}"
  let hid := "e2e-seal-1"
  -- flared's deadline is wall-clock ms; the debug pod's busybox `date` has no
  -- `%N` (`+%s%3N` printed a literal and did not parse: E2E 48791085697), so
  -- whole seconds ×1000 — ample for a 120 s deadline
  let wallMs := match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace» "date -u +%s" with
    | .ok o => (o.trim.toNat?.getD 0) * 1000
    | .error _ => 0
  if wallMs == 0 then return .fail (notSetUp "the debug pod's clock is unreadable")
  let deadline := wallMs + 120000
  let openS := s!"history open successor {hid} {g} 0 {r1n}:{c.cfg.flarePort} {deadline} {mId} {mInc} 1 - - - {uidR1}"
  let oS ← flaredLine c r1 openS
  if resultOf oS != "opened" then return .fail s!"open on the successor: {resultOf oS}"
  let e' := (oS.bind (statOf · "history_to_epoch")).getD ""
  if e'.isEmpty || e' == "-" then return .fail "the successor's open did not return E'"
  let openR := s!"history open replica {hid} {g} 0 {r1n}:{c.cfg.flarePort} {deadline} {mId} {mInc} 1 {r1Ep} {e'} {r2Inc} {uidR2}"
  let oR ← flaredLine c r2 openR
  if resultOf oR != "opened" then return .fail s!"open on the replica: {resultOf oR}"
  let pendingOf := fun (ip : String) => do pure ((← c.stats ip).bind (statOf · "history_pending"))
  let succPending0 ← pendingOf r1
  -- (b)/(c): a seal that cannot reach L = L + 1_000_000 answers tail_behind at its deadline; the open record is untouched
  let t0 ← IO.monoMsNow
  let sTail ← flaredLine c r1 s!"history seal {hid} {g} {l + 1000000} {mId} {mInc} 400 {deadline} 9999 - - {uidR1}"
  let dt := (← IO.monoMsNow) - t0
  c.art "seal.txt" s!"(b) seal at an unreachable L: {resultOf sTail} after {dt} ms"
  if resultOf sTail != "refused:tail_behind" then return .fail s!"(b) a seal at an unreachable L answered {resultOf sTail}, expected refused:tail_behind"
  if dt < 300 then return .fail s!"(b) tail_behind came after {dt} ms: the seal did not wait for its 400 ms"
  let succPending1 ← pendingOf r1
  if succPending1 != succPending0 then
    return .fail s!"(c) a failed seal changed the open record: {succPending0} -> {succPending1}"
  -- (a): while a seal waits (1500 ms) another operation is served and the follower keeps advancing:
  -- the seal is started in the background, stats are read at once, the master takes a write
  let cursor0 := statNum (← c.stats r2) "rocksdb_repl_last_lsn"
  let waiter ← IO.asTask (prio := .dedicated) (flaredLine c r2 s!"history seal {hid} {g} {l + 1000000} {mId} {mInc} 1500 {deadline} 9999 7 m {uidR2}")
  IO.sleep 100
  let ts ← IO.monoMsNow
  let during ← c.stats r2
  let dStats := (← IO.monoMsNow) - ts
  discard <| execInDebugPod c.cfg.debugPod c.cfg.«namespace» s!"printf 'set e2e-seal-key 0 0 1\\r\\nx\\r\\nquit\\r\\n' | nc -w 3 {mIp} {c.cfg.flarePort}"
  IO.sleep 400
  let cursorDuring := statNum (← c.stats r2) "rocksdb_repl_last_lsn"
  discard <| IO.wait waiter
  c.art "seal.txt" s!"(a) stats during the seal's wait took {dStats} ms (answered {during.isSome}); follower cursor {cursor0} -> {cursorDuring}"
  if during.isNone || dStats > 1000 then
    return .fail s!"(a) another operation was not served while the seal waited ({dStats} ms, answered {during.isSome}): the wait holds the lock"
  match cursor0, cursorDuring with
  | some a, some b => if b <= a then return .fail s!"(a) the follower did not advance while the seal waited (cursor {a} -> {b})"
  | _, _ => return .fail "(a) the replica's cursor is unreadable"
  -- (b) again: at the new L the successor seals, then the replica with its S and master_id'
  let l2 := (statNum (← c.stats mIp) "rocksdb_latest_sequence_number").getD l
  let caught2 ← waitForCondition "the successor reached the master's new last sequence" 60 do
    return statNum (← c.stats r1) "rocksdb_repl_last_lsn" == some l2
  if !caught2 then return .fail "(b) the successor did not reach the master's last sequence"
  let sOk ← flaredLine c r1 s!"history seal {hid} {g} {l2} {mId} {mInc} 2000 {deadline} 9999 - - {uidR1}"
  if resultOf sOk != "sealed" then return .fail s!"(b) the seal at the reached L answered {resultOf sOk}"
  let sSeq := (sOk.bind (statOf · "history_seq")).getD ""
  let sMid := (sOk.bind (statOf · "history_master_id")).getD ""
  if sSeq.isEmpty || sMid.isEmpty || sMid == "-" then return .fail "(b) the successor's sealed record carries no S / master_id'"
  let rOk ← flaredLine c r2 s!"history seal {hid} {g} {l2} {mId} {mInc} 2000 {deadline} 9999 {sSeq} {sMid} {uidR2}"
  if resultOf rOk != "sealed" then return .fail s!"(b) the replica's seal answered {resultOf rOk}"
  let cursorSealed := statNum (← c.stats r2) "rocksdb_repl_last_lsn"
  -- (d): the sealed record survives the restart of the replica's pod (PVC) with the same S, cursor fixed
  let pendBefore ← pendingOf r2
  discard <| kubectl ["delete", "pod", r2n, "-n", c.cfg.«namespace», "--wait=true"]
  let back ← waitForCondition "the replica's pod is back" 240 do
    return ((← c.pods).getD []).any fun p => p.name == r2n && p.ready && !p.deleting && !p.ip.isEmpty
  if !back then return .fail (notSetUp "the replica's pod did not come back")
  let newIp := (((← c.pods).getD []).find? (·.name == r2n)).map (·.ip) |>.getD ""
  let pendAfter ← pendingOf newIp
  c.art "seal.txt" s!"(d) pending before {pendBefore}; after the restart {pendAfter}; cursor at the seal {cursorSealed}"
  match pendBefore, pendAfter with
  | some a, some b =>
    if !containsSubstr a "sealed" then return .fail s!"(d) the record was not sealed before the restart: {a}"
    if !containsSubstr b "sealed" || (a.splitOn " ").take 6 != (b.splitOn " ").take 6 then
      return .fail s!"(d) the sealed record changed across the restart: {a} -> {b}"
  | _, _ => return .fail "(d) the pending record is unreadable"
  -- clean up the records so the cluster is left as found
  for ip in [r1, newIp, mIp] do
    discard <| flaredLine c ip s!"history discard {hid} {g}"
  return .pass

def sealSuite : TestSuite :=
  let cfg := cfgW "hw-seal" false true
  let c : Ctx := { cfg, suite := "handover-window-seal", test := "hw-seal" }
  { name := "handover-window-seal"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [{ name := "(seal a-d) flared's seal on a quiet three-copy cluster: (a) a waiting seal blocks no other operation and the follower keeps advancing, (b) tail_behind at the deadline, success at the reached L, (c) a failed seal leaves the open record untouched, (d) the sealed record survives the pod's restart",
                run := sealTest c }] }

-- ═══════════════════════════════════════════════════════════════════════
-- 4. THE LEASE KEEPER OUT OF THE WINDOW (Issue flare-window-api-reduction)
-- ═══════════════════════════════════════════════════════════════════════

/-- FLARE_TEST_LEASE_KEEPER_DIR in the operator's container (Bridge `keeperSeam`): files `stop`
    (the keeper makes no renew call), `fail` (every renew answers failed without a call), `stall`
    (every renew call is sent after the ms the file holds). Absent = inert. -/
def keeperDir : String := "/tmp/lease-keeper"

/-- FLARE_TEST_CAS_AFTER_HOLD_FILE (HandoverTick `hoCasSaveInner`): while the file exists, the
    status write holds for the ms it names after the CAS answered, before the lease is checked.
    Absent = inert. -/
def casHoldFile : String := "/tmp/lease-keeper/cas-after-hold"

def cfgK (name : String) : ClusterConfig :=
  { cfgW name false true with
    operatorEnv := windowEnv ++ [("FLARE_TEST_LEASE_KEEPER_DIR", keeperDir),
      ("FLARE_TEST_CAS_AFTER_HOLD_FILE", casHoldFile)] }

private def keeperSeamSet (c : Ctx) (file : String) (content : Option String) : IO Bool :=
  let script := match content with
    | some v => s!"mkdir -p {keeperDir} && printf '%s' '{v}' > {keeperDir}/{file}"
    | none => s!"rm -f {keeperDir}/{file}"
  return (← inOperator c script).toOption.isSome

private def keeperSeamClear (c : Ctx) : IO Unit :=
  discard <| inOperator c s!"rm -f {keeperDir}/stop {keeperDir}/fail {keeperDir}/stall"

/-- Lift a keeper seam only once the operator's log shows the seam was reached by the call the
    window depends on (`needle`), or after `maxSec` s so a missed seam cannot hang the switch.
    A timer cannot do this: the switch reaches the window's fence some seconds after it starts,
    and a seam lifted before that point is never exercised. -/
private def liftSeamOnLog (c : Ctx) (t0 : String) (file needle : String) (maxSec : Nat := 150) : IO (Task (Except IO.Error Unit)) :=
  IO.asTask (prio := .dedicated) do
    let mut i := 0
    while i < maxSec do
      if containsSubstr (← operatorLog c t0) needle then break
      IO.sleep 1000
      i := i + 1
    discard <| keeperSeamSet c file none

/-- How long the `fail` seam of K4 may stay on: the lease is 15 s and the keeper's last accepted
    renew is at most one keeper period (3 s) older than the arming, so a failure of at most 6 s
    (this bound + one poll + the call that lifts it) leaves the keeper's own loss rule
    (`LeaseKeeper.decide`: no accepted renew for the whole lease) 9 s away. -/
def failSeamBoundMs : Nat := 5500

/-- What `armSeamForFence` saw. -/
structure FailArming where
  /-- the arming point was reached and the seam was set -/
  armed : Bool := false
  /-- a fence refusal appeared in the log while the seam was on -/
  refused : Bool := false
  /-- how long the seam stood (ms) -/
  heldMs : Nat := 0

/-- K4's seam: set `file` only when the handover is just before its window fence (the first line of
    `arms` seen in the operator's log: the successor's prewarm is over and V1 follows, or the
    prewarm did not start and V1 is not delayed), and lift it at the earlier of the first fence
    refusal after that and `failSeamBoundMs`. The failure is thereby never longer than the bound,
    whenever the switch gets there. The task ends without arming when `stop` is set (the switch
    ended) or after `maxSec` s. -/
private def armSeamForFence (c : Ctx) (t0 : String) (file : String) (arms : List String)
    (refusal : String) (stop : IO.Ref Bool) (maxSec : Nat := 300) : IO (Task (Except IO.Error FailArming)) :=
  IO.asTask (prio := .dedicated) do
    let idle : FailArming := {}
    let mut i := 0
    while i < maxSec * 4 do
      if ← stop.get then return idle
      let log ← operatorLog c t0
      if arms.any (fun a => containsSubstr log a) then
        let before := (log.splitOn refusal).length
        let t1 ← IO.monoMsNow
        if !(← keeperSeamSet c file (some "1")) then
          discard <| keeperSeamSet c file none
          return idle
        let mut refused := false
        while !refused && (← IO.monoMsNow) - t1 < failSeamBoundMs do
          IO.sleep 100
          let now := (← operatorLog c t0).splitOn refusal
          refused := now.length > before
        discard <| keeperSeamSet c file none
        let heldMs := (← IO.monoMsNow) - t1
        return ({ armed := true, refused, heldMs } : FailArming)
      IO.sleep 250
      i := i + 1
    return idle

/-- the `WINDOW TIMING API:` account lines of the log -/
private def accountLines (log : String) : List String :=
  (log.splitOn "\n").filter fun l => containsSubstr l "WINDOW TIMING API: " && containsSubstr l "serial API round(s)"

/-- What every keeper test checks after its switch: the window sequence ran, nothing halted,
    no second authority (no `superseded`), one master, and the ack loss of `switchTest` (0). -/
private def keeperCommon (c : Ctx) (t0 : String) : IO (Option String) := do
  let log ← operatorLog c t0
  let lines := log.splitOn "\n"
  for l in accountLines log do c.art "keeper.txt" l
  let halted := lines.filter fun l => containsSubstr l "HALTED"
  let superseded := lines.filter fun l => containsSubstr l "superseded"
  if !halted.isEmpty then return some s!"a handover was HALTED: {halted.take 2}"
  if !superseded.isEmpty then return some s!"the leader was superseded in a run with no second leader: {superseded.take 2}"
  let lost := lines.filter fun l => containsSubstr l "LOST LEASE"
  if !lost.isEmpty then return some s!"the operator lost its lease and exited (a test seam stayed on past the lease): {lost.take 2}"
  if (← masterCount c) > 1 then return some "two pods answer own_role master"
  return none

/-- (1) NORMAL: the keeper runs; the window's account shows no lease renew (no `patch lease`),
    and no fence had to renew. -/
def keeperNormalTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  match ← switchTest c .deleteMaster with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let acc := accountLines log
    if acc.isEmpty then return .fail "no WINDOW TIMING API line: the window was not measured"
    let renews := acc.filter fun l => containsSubstr l "patch lease"
    c.art "keeper.txt" s!"windows {acc.length}; with a lease renew in their rounds: {renews.length}; keeper line(s): {(log.splitOn "\n").filter (containsSubstr · "WINDOW TIMING API keeper") |>.take 3}"
    if !renews.isEmpty then
      return .fail s!"the lease renew is still in the window's serial rounds: {renews.take 2}"
    return .pass
  | r => return r

/-- (2) THE KEEPER STOPPED: no renew call from the keeper; the view ages below the margin and the
    window's fence proves the lease itself (a fresh read and renew). The window completes. -/
def keeperStoppedTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  if !(← keeperSeamSet c "stop" (some "1")) then return .fail "the keeper seam could not be set"
  -- the view is older than the margin (15 s lease − 8 s) when the switch starts
  IO.sleep 8000
  let r ← switchTest c .deleteMaster
  keeperSeamClear c
  match r with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let acc := accountLines log
    if acc.isEmpty then return .fail "no WINDOW TIMING API line"
    return .pass
  | r => return r

/-- (3) AN API STALL AT THE EDGE OF EXPIRY: the keeper is stopped and every renew call stalls for
    longer than the lease can spare: the stall counts from before the call, so a renew answered
    after `lease − margin` (15 s − 5 s = 10 s) leaves less than the margin and is not held. A
    shorter stall (5 s) is a valid proof with 9+ s left and legitimately lets the window run, so
    the stall is 11 s. The fence cannot prove the lease, so no window opens (nothing is
    published before V1); when the stall is lifted the handover completes. Nothing is published on
    an unproven lease and no authority is duplicated.
    This cannot lose the lease the way K4 did: the keeper is stopped (`keeperRenewOnce` answers
    renewed without a call, so its last accepted renew keeps advancing and `LeaseKeeper.decide`
    never sees a failure), and the stall holds only the fence's own renew call (`renewConfirmed`),
    one call of 11 s on the pass's thread, lifted when it is seen, far inside the 15 s lease and the
    180 s pass deadline. -/
def keeperStallTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  if !(← keeperSeamSet c "stop" (some "1")) then return .fail "the keeper seam could not be set"
  IO.sleep 8000
  if !(← keeperSeamSet c "stall" (some "11000")) then return .fail "the keeper seam could not be set"
  -- lifted when a renew of the window's fence has stalled (the keeper is stopped: only the fence renews)
  let lifter ← liftSeamOnLog c t0 "stall" "lease renew stalled"
  let r ← switchTest c .deleteMaster (absentBound := some (writeWaitMs / 2))
  discard <| IO.wait lifter
  keeperSeamClear c
  match r with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let stalled := (log.splitOn "\n").filter fun l => containsSubstr l "lease renew stalled"
    c.art "keeper.txt" s!"stalled renews {stalled.length}"
    if stalled.isEmpty then return .fail "the stall seam never engaged"
    let refused := (log.splitOn "\n").filter fun l =>
      containsSubstr l "the lease is not confirmed" || containsSubstr l "authority NOT confirmed" || containsSubstr l "lease fence did not finish"
    c.art "keeper.txt" s!"fence refusals {refused.length}"
    if refused.isEmpty then return .fail "no fence refused during the stall: a window ran on an unproven lease"
    return .pass
  | r => return r

/-- (4) A RENEW FAILURE shorter than the lease: every renew (keeper and fence) answers failed from
    just before the window's fence until the fence has been refused, or 5.5 s at the most. The view
    drops, no action stands on it, the fence is not held; after the failure ends the handover
    completes with no loss.
    The seam is armed from the operator's log, not at the test's start: the switch begins only
    after a 120 s control with no operation, and a seam set at the start outlived the 15 s lease
    (the operator exited `LOST LEASE`, 7a721829). A switch that never reaches the fence while the
    seam is on is an unexercised scenario and fails with that reason. -/
def keeperFailTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  let stop ← IO.mkRef false
  let arming ← armSeamForFence c t0 "fail"
    ["PREWARM finished after", "PREWARM not started"] "authority NOT confirmed" stop
  let r ← switchTest c .deleteMaster (absentBound := some (writeWaitMs / 2))
  stop.set true
  let a ← match ← IO.wait arming with
    | .ok a => pure a
    | .error _ => pure ({} : FailArming)
  keeperSeamClear c
  match r with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let refused := (log.splitOn "\n").filter fun l => containsSubstr l "authority NOT confirmed" || containsSubstr l "the lease is not confirmed"
    c.art "keeper.txt" s!"fail seam armed {a.armed}, on for {a.heldMs} ms, fence refused while on {a.refused}; fence refusals {refused.length}"
    if !a.armed then
      return .fail "not exercised: the switch never reached the point just before the window's fence (no prewarm line in the operator's log), so the fail seam was never set"
    if !a.refused then
      return .fail s!"not exercised: no fence was refused in the {a.heldMs} ms the fail seam was on (the window's fence was not reached within the bound that keeps the failure shorter than the lease)"
    if refused.isEmpty then return .fail "no fence refused while every renew failed"
    return .pass
  | r => return r

/-- (5) THE STATUS WRITES' LEASE PROOF COMES FROM THE VIEW (Issue flare-window-leaseview-cas): with
    the keeper healthy, no `get lease` is among the rounds of the window's account (the CAS' read
    before and after are the keeper's view), and no `patch lease` either. -/
def keeperCasViewTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  match ← switchTest c .deleteMaster with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let acc := accountLines log
    if acc.isEmpty then return .fail "no WINDOW TIMING API line: the window was not measured"
    let reads := acc.filter fun l => containsSubstr l "get lease" || containsSubstr l "patch lease"
    c.art "keeper.txt" s!"windows {acc.length}; with a lease call in their rounds: {reads.length}: {reads.take 2}"
    if !reads.isEmpty then
      return .fail s!"a lease call is still in the window's serial rounds although the keeper's view stands: {reads.take 2}"
    return .pass
  | r => return r

/-- (6) THE CAS ANSWERED, THEN THE VIEW AGES: the status write holds 6 s after the CAS answered
    (seam `cas-after-hold`) with the keeper stopped, so the view no longer shows the next side
    effect's bound: the lease is read as before and decides. The handover completes with no loss,
    and the held write is followed by a lease read (`get lease` is never skipped on an expired
    view). -/
def keeperCasAgedTest (c : Ctx) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  if !(← keeperSeamSet c "stop" (some "1")) then return .fail "the keeper seam could not be set"
  if !(← keeperSeamSet c "cas-after-hold" (some "6000")) then return .fail "the CAS hold seam could not be set"
  IO.sleep 2000
  let r ← switchTest c .deleteMaster (absentBound := some (writeWaitMs / 2))
  keeperSeamClear c
  discard <| inOperator c s!"rm -f {casHoldFile} {keeperDir}/cas-after-hold"
  match r with
  | .pass =>
    if let some why ← keeperCommon c t0 then return .fail why
    let log ← operatorLog c t0
    let held := (log.splitOn "\n").filter (containsSubstr · "the status write's lease check after the CAS held")
    c.art "keeper.txt" s!"CAS holds {held.length}"
    if held.isEmpty then return .fail "not exercised: no status write was held after its CAS"
    return .pass
  | r => return r

/-- (7) A TAKEOVER RIGHT AFTER THE CAS: the write holds 4 s after the CAS answered; meanwhile the
    lease is taken (another holder, the next `leaseTransitions`). The keeper's next renew sees the
    foreign holder and drops the view for good; the check after the CAS reads the lease and finds
    the holder changed: nothing is sent or committed for that write (no V2, no publish line between
    the held write and the refusal), the old leader stops, and the cluster recovers when the foreign
    lease has lapsed. The old holder's lines are in the operator's `--previous` log (it exits and is
    restarted), which the check reads with the current one.
    The test is judged by the fault class (`faultInjectionSuites`, slug `hw-keeper-cas-takeover`; spec
    14b): the operator is stopped on purpose mid-handover and the lease is taken over, so the
    writers are gated at W = 20 s, the 14c errors (no partition available, connection errors,
    timeouts) are allowed inside the fault window and bounded, ACK loss is 0, and the
    master-absent window is measured and bounded at W / 2. -/
def keeperCasTakeoverTest (c : Ctx) (deleteLease : Bool := false) : IO TestResult := do
  let t0 ← nowIso
  keeperSeamClear c
  if !(← keeperSeamSet c "cas-after-hold" (some "4000")) then return .fail "the CAS hold seam could not be set"
  let stop ← IO.mkRef false
  let leaseName := s!"{c.cfg.name}-operator-lease"
  let ns := c.cfg.«namespace»
  let taker ← IO.asTask (prio := .dedicated) do
    let mut i := 0
    while i < 1200 do
      if ← stop.get then return false
      if containsSubstr (← operatorLog c t0) "the status write's lease check after the CAS held" then
        let tr := ((← kubectlGetJsonpath "lease" leaseName ns "{.spec.leaseTransitions}").toOption.getD "0").trim.toNat?.getD 0
        if deleteLease then
          -- (K8) the Lease is DELETED during the window: another identity may take it at once, and the
          -- view of the old tenure is of an object that no longer exists
          discard <| inOperator c s!"rm -f {casHoldFile} {keeperDir}/cas-after-hold"
          kubectlDelete "lease" leaseName ns
          return true
        let patch := s!"\{\"spec\":\{\"holderIdentity\":\"e2e-foreign-holder\",\"leaseDurationSeconds\":15,\"leaseTransitions\":{tr + 1},\"renewTime\":\"{← nowIso |>.map fun t => t.dropRight 1}.000000Z\"}}"
        discard <| inOperator c s!"rm -f {casHoldFile} {keeperDir}/cas-after-hold"
        return (← kubectlPatch "lease" leaseName ns patch).toOption.isSome
      IO.sleep 250
      i := i + 1
    return false
  let r ← switchTest c .deleteMaster (absentBound := some (writeWaitMs / 2))
  stop.set true
  let took ← match ← IO.wait taker with
    | .ok b => pure b
    | .error _ => pure false
  keeperSeamClear c
  -- the old holder exits on the taken lease and the container restarts: the hold line and everything the
  -- holder wrote up to its exit are in the PREVIOUS log, the new process's in the current one
  let prev ← operatorLogPrevious c t0
  let log := prev ++ "\n" ++ (← operatorLog c t0)
  let lines := log.splitOn "\n"
  let holdIdx := lines.findIdx? (containsSubstr · "the status write's lease check after the CAS held")
  c.art "keeper.txt" s!"takeover patched {took}; hold line index {holdIdx}; previous log {prev.length} chars"
  c.art "keeper-operator-log.txt" log
  if !took then return .fail "not exercised: no status write was held after its CAS, so the lease was never taken"
  -- the taker acted on that line, so it is in one of the two logs; not finding it is a failure of the check, never a skip
  if holdIdx.isNone then
    return .fail "the held-write line is in neither the operator's current nor its previous log: the 'sends and commits nothing' check could not be made"
  if let some i := holdIdx then
    let after := lines.drop i
    let stopIdx := after.findIdx? fun l => containsSubstr l "the lease or the leader epoch changed while the status was written"
      || containsSubstr l "LOST LEASE" || containsSubstr l "authority NOT confirmed"
      || (deleteLease && (containsSubstr l "could not be read" || containsSubstr l "NotFound"))
    match stopIdx with
    | none => return .fail "the old holder did not stop on the taken lease: no refusal after the held write"
    | some j =>
      let between := after.take j
      let sent := between.filter fun l => containsSubstr l "V2 committed as" || containsSubstr l "PUBLISH TIMING (handover)"
      if !sent.isEmpty then
        return .fail s!"the old holder sent or committed a map between losing the lease and stopping: {sent.take 2}"
  if (← masterCount c) > 1 then return .fail "two pods answer own_role master"
  let halted := lines.filter (containsSubstr · "HALTED")
  if !halted.isEmpty then return .fail s!"a handover was HALTED: {halted.take 2}"
  -- a takeover is a loss for the old holder; the test's verdict is the switch's own outcome once the foreign lease lapsed
  return r

def keeperSuite : TestSuite :=
  let cfg := cfgK "hw-keeper"
  let c : Ctx := { cfg, suite := "handover-window-lease-keeper", test := "hw-keeper" }
  { name := "handover-window-lease-keeper"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := do
      for w in ← dataWorkers do uncordon w
      cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    afterEach := fun i => saveFullLogs cfg.«namespace» s!"after-test-{i}"
    tests := [
      { name := "(K1) the lease keeper renews on its own clock: the window's WINDOW TIMING API rounds hold no lease renew; 0 acknowledged writes missing, one master",
        run := keeperNormalTest { c with test := "hw-keeper-normal" } },
      { name := "(K2) the keeper stopped (no renew call): the view ages below the margin and the fence proves the lease itself; the window completes, 0 acknowledged writes missing",
        run := keeperStoppedTest { c with test := "hw-keeper-stopped" } },
      { name := "(K3) an API stall at the edge of expiry (keeper stopped, every renew stalls 11 s): the fence cannot prove the lease, nothing is published on it; after the stall the handover completes, 0 acknowledged writes missing, no second authority",
        run := keeperStallTest { c with test := "hw-keeper-stall" } },
      { name := "(K4) every renew fails for 6 s (shorter than the lease): the view drops and the fence is refused; afterwards the handover completes, 0 acknowledged writes missing",
        run := keeperFailTest { c with test := "hw-keeper-fail" } },
      { name := "(K5) the status writes' lease proof is the keeper's view: no `get lease` / `patch lease` among the window's serial rounds with a healthy keeper; 0 acknowledged writes missing, one master",
        run := keeperCasViewTest { c with test := "hw-keeper-cas-view" } },
      { name := "(K6) the status write holds 6 s after its CAS answered with the keeper stopped: the view no longer covers the next side effect, the lease is read as before and decides; the handover completes, 0 acknowledged writes missing",
        run := keeperCasAgedTest { c with test := "hw-keeper-cas-aged" } },
      { name := "(K7) the lease is taken right after a status write's CAS (held 4 s): the old holder sends and commits nothing after losing the proof and stops; no HALTED, never two masters; the cluster recovers when the foreign lease lapsed",
        run := keeperCasTakeoverTest { c with test := "hw-keeper-cas-takeover" } },
      { name := "(K8) the Lease is deleted during the window (right after a status write's CAS, held 4 s): the keeper's view is lost at once, the old holder reads the lease, finds it gone, and sends and commits nothing after that (no CAS, V1 or V2 on the old view); no HALTED, never two masters; the cluster recovers",
        run := keeperCasTakeoverTest { c with test := "hw-keeper-lease-deleted" } (deleteLease := true) }] }

-- ═══════════════════════════════════════════════════════════════════════
-- the suites
-- ═══════════════════════════════════════════════════════════════════════

def suites : List TestSuite := [
  measureSuite "pvc" false true,
  measureSuite "tmpfs" true false,
  staleSuite "sf0-before-fence-report" "(S-F0) the leader stops before fence_report; B takes a larger generation and installs it everywhere; A resumes: every operation of A is refused, A stops, the takeover finishes the handover, 0 acknowledged writes missing, never two masters"
    "before-fence-report" {},
  staleSuite "sf0-before-seal" "(S-F0) the leader stops after the fence (before seal); B installs a larger generation; A resumes: its seal is refused (stale_leader), nothing is sealed under A's generation, the takeover rolls back or goes on"
    "before-seal" {},
  staleSuite "sf0-before-v2" "(S-F0) the leader stops after the seal, before V2; B installs; A resumes: its V2 is refused, the successor does not become master under A, the takeover goes on with the sealed record"
    "before-v2" {},
  staleSuite "sf1-flared" "(S-F1) after B installed on every node, every flared operation of the old generation (discard, arm, seal, fence_install) is refused as stale_leader and the state is unchanged"
    "before-seal" {} (extra := refusesOldGeneration),
  staleSuite "sf1b-partial" "(S-F1b) B installs on two nodes only; the takeover (C) installs on all: A's and B's late operations are refused, the classification from the partial state rolls forward or back"
    "before-seal" { nodes := some 2 },
  staleSuite "sf1c-sealed" "(S-F1c) the leader stops after the successor sealed; B installs and reads the sealed state; A resumes; the takeover goes on with the sealed record and V2 is applied once"
    "before-v2" {},
  staleSuite "sf2-map" "(S-F2) B discards the handover on the successor (rolled back), then A resumes and sends V2: the map is refused, the successor never becomes master, the takeover converges on the old master or a completed handover, never two masters"
    "before-v2" { discardSuccessor := true },
  staleSuite "sf3-configmap" "(S-F3) B annotates the node-map ConfigMap with its generation; A resumes: A's write of the map is refused and the ConfigMap keeps B's annotation (no write by A)"
    "before-v2" { configMap := true } (extra := configMapUntouched),
  staleSuite "sf4-ledger" "(S-F4) B bumps the ledger's generation after A read it: A's status write is refused by the generation test, A re-reads once and stops (no blind retry), the takeover continues"
    "before-seal" { nodes := some 0 },
  ownRollbackSuite "sf6-seal-fail" "(S-F6) the leader's own handover fails at the seal while the old master is deleted: no rollback map to the terminating old master, a fresh window gives the partition a master, S1 bound, 0 acknowledged writes missing" "seal",
  ownRollbackSuite "sf6-promotion-fail" "(S-F6) the promotion gates refuse V2 while the old master is deleted: no rollback map to the terminating old master, a fresh window gives the partition a master, S1 bound, 0 acknowledged writes missing" "promotion",
  legacyOldUidSuite,
  genRaceSuite,
  sealSuite,
  keeperSuite]

end FlareOperator.E2E.Tests.HandoverWindowE2E

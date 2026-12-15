/-
  UnitTestsRealProc.lean — the hard bound of `Kubectl.runBounded` and of the prewarm RPC budgets, checked with
  REAL subprocesses (the virtual-clock tests in UnitTestsHandover assume an RPC returns within its deadline and
  cannot see a child that ignores SIGTERM). Called from UnitTests.run.
-/
import FlareOperator.Kubectl
import FlareOperator.K8s.Bridge
import FlareOperator.Operator.Handovers
import FlareOperator.StateMachine.HandoverDrive

namespace FlareOperator.UnitTestsRealProc

open FlareOperator

/-- Slack allowed over a budget for the scheduler and the process start (ms). -/
def epsilonMs : Nat := 200

/-- Ignores SIGTERM and sleeps 10 s: only KILL ends it (and its `sleep` child holds the pipe). -/
private def deaf : List String := ["-c", "trap '' TERM; sleep 10"]

private def run (budget : Nat) (script : List String) := Kubectl.runBounded budget "sh" script

/-- Prewarm RPCs answered by `script`; `log` collects (cmd, budget, ms it took). -/
private def env (script : List String) (log : IO.Ref (List (String × Nat × Nat))) :
    HandoverDrive.PrewarmEnv IO where
  rpc := fun ms cmd => do
    let r ← run ms script
    log.modify ((cmd, ms, r.elapsedMs) :: ·)
    pure (if r.timedOut || r.exitCode != 0 then none else some r.stdout)
  nowMs := IO.monoMsNow
  sleepMs := fun ms => IO.sleep ms.toUInt32

def results : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  -- a child that ignores TERM: gone at the budget (kill grace included), reported as a timeout
  let a ← run 1000 deaf
  r := r ++ [(s!"real child ignoring SIGTERM, budget 1000 ms: returns in {a.elapsedMs} ms (≤ budget + {epsilonMs}) and reports timeout",
              a.timedOut && a.exitCode != 0 && a.elapsedMs <= 1000 + epsilonMs)]
  let b ← run 2000 deaf
  r := r ++ [(s!"real child ignoring SIGTERM, budget 2000 ms: returns in {b.elapsedMs} ms (≤ 2000 + {epsilonMs}) and reports timeout",
              b.timedOut && b.elapsedMs <= 2000 + epsilonMs)]
  -- a child that answers after 0.5 s inside 2 s
  let c ← run 2000 ["-c", "sleep 0.5; echo hi"]
  r := r ++ [(s!"real child answering after 0.5 s within 2 s: ok after {c.elapsedMs} ms, not a timeout",
              !c.timedOut && c.exitCode == 0 && c.stdout == "hi\n" && c.elapsedMs >= 450 && c.elapsedMs <= 500 + epsilonMs)]
  -- a child that fails by itself is not a timeout
  let d ← run 2000 ["-c", "echo bad >&2; exit 3"]
  r := r ++ [("real child failing on its own (exit 3): not a timeout, stderr kept", !d.timedOut && d.exitCode == 3 && d.stderr == "bad\n")]
  -- the schedule: TERM before KILL, KILL (with the reserve) within the budget, grace inside the budget
  let sched := [100, 300, 1000, 2000, 3000, 60000].all fun bud =>
    let (t, k) := Kubectl.boundedSchedule bud
    t ≥ 1 && t < k && k + Kubectl.boundedReserveMs bud <= bud && k - t <= Kubectl.boundedGraceMs
  r := r ++ [("runBounded schedule: TERM < KILL, KILL + spawn/reap reserve ≤ budget, kill grace ≤ 300 ms and inside the budget", sched)]
  -- the stop phase with real unresponsive children: cancel and every poll ignore TERM
  let log ← IO.mkRef []
  let t0 ← IO.monoMsNow
  let res ← HandoverDrive.prewarmStopPhase (env deaf log) HandoverDrive.prewarmStopBoundMs HandoverDrive.prewarmStopPollMs
  let dt := (← IO.monoMsNow) - t0
  let l ← log.get
  r := r ++ [(s!"stop phase, real unresponsive children: ends in {dt} ms (≤ 2000 + {epsilonMs}), STOP NOT CONFIRMED, no reply taken; {l.length} RPC(s), none given more than the bound",
              !res.stopped && res.last.isNone && dt <= HandoverDrive.prewarmStopBoundMs + epsilonMs
                && res.waited <= HandoverDrive.prewarmStopBoundMs + epsilonMs
                && l.all (fun (_, ms, took) => ms <= HandoverDrive.prewarmStopBoundMs && took <= ms + epsilonMs))]
  -- stop phase, children that answer `running` slowly (0.3 s each): polled until the bound, still within it
  let log2 ← IO.mkRef []
  let t1 ← IO.monoMsNow
  let res2 ← HandoverDrive.prewarmStopPhase
    (env ["-c", "sleep 0.3; printf 'STAT prewarm_state running\\r\\nEND\\r\\n'"] log2)
    HandoverDrive.prewarmStopBoundMs HandoverDrive.prewarmStopPollMs
  let dt2 := (← IO.monoMsNow) - t1
  r := r ++ [(s!"stop phase, real slow children saying running: gives up in {dt2} ms (≤ 2000 + {epsilonMs}), not confirmed",
              !res2.stopped && dt2 <= HandoverDrive.prewarmStopBoundMs + epsilonMs)]
  -- stop phase, a real child that answers aborted after 0.5 s: confirmed
  let log3 ← IO.mkRef []
  let res3 ← HandoverDrive.prewarmStopPhase
    (env ["-c", "sleep 0.5; printf 'STAT prewarm_state aborted\\r\\nEND\\r\\n'"] log3)
    HandoverDrive.prewarmStopBoundMs HandoverDrive.prewarmStopPollMs
  r := r ++ [(s!"stop phase, real child answering aborted after 0.5 s: stop confirmed after {res3.waited} ms",
              res3.stopped && res3.waited >= 450 && res3.waited <= 500 + epsilonMs)]
  -- start / status caps: a deaf child under the 3 s cap, and under what is left of a nearly spent bound
  let cap := HandoverDrive.prewarmRpcCapMs
  let s1 ← run (HandoverDrive.prewarmRpcDeadline 60000 cap).get! deaf
  r := r ++ [(s!"start/status cap ({cap} ms), real child ignoring SIGTERM: returns in {s1.elapsedMs} ms (≤ cap + {epsilonMs}), timeout",
              s1.timedOut && s1.elapsedMs <= cap + epsilonMs)]
  let s2 ← run (HandoverDrive.prewarmRpcDeadline 800 cap).get! deaf
  r := r ++ [(s!"status with 800 ms of the bound left, real deaf child: returns in {s2.elapsedMs} ms (≤ 800 + {epsilonMs}), timeout",
              s2.timedOut && s2.elapsedMs <= 800 + epsilonMs)]
  -- the manifest call / the prewarm Event against a kubectl that never answers (a stand-in script, never on PATH)
  let dir : System.FilePath := s!"/tmp/flare-evt-test-{← IO.Process.getPID}-{← IO.monoNanosNow}"
  IO.FS.createDirAll dir
  let fake := dir / "kubectl"
  IO.FS.writeFile fake "#!/bin/sh\ntrap '' TERM\nsleep 10\n"
  IO.setAccessRights fake { user := {read := true, write := true, execution := true}, group := {read := true, execution := true}, other := {read := true, execution := true} }
  let budget := 500
  let m0 ← IO.monoMsNow
  let e1 ← Kubectl.kubectlApplyManifestBounded budget "kind: Event" "create" fake.toString
  let dm := (← IO.monoMsNow) - m0
  r := r ++ [(s!"bounded manifest call against a stalled kubectl (budget {budget} ms): error after {dm} ms (< 2 x budget)",
              (match e1 with | .error _ => true | .ok _ => false) && dm < 2 * budget)]
  let myPid ← IO.Process.getPID
  let es ← System.FilePath.readDir "/tmp"
  let leftover := es.any fun en => en.fileName.startsWith s!"flare-operator-manifest-{myPid}-"
  r := r ++ [("bounded manifest call: temp file removed after a timeout", !leftover)]
  let p0 ← IO.monoMsNow
  reportPrewarmOutcome "c" "ns" 3 "succ" (.notWarmed "no data") fake.toString
  let dp := (← IO.monoMsNow) - p0
  r := r ++ [(s!"prewarm outcome with an Event that never answers: returns in {dp} ms (≤ {prewarmEventBoundMs} + {epsilonMs}); the handover goes on to pre-drain / V1, no map write in the step",
              decide (dp <= prewarmEventBoundMs + epsilonMs))]
  IO.FS.removeDirAll dir
  return r

end FlareOperator.UnitTestsRealProc

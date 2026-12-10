/-
  UnitTestsRestartWindow.lean — which refusals of a load the test's own flared
  restart explains (E2E/RestartWindow.lean). Called from UnitTests.run.
-/
import FlareOperator.E2E.RestartWindow

namespace FlareOperator.UnitTestsRestartWindow

open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.RestartWindow

private def rec (w n t0 : Nat) (reply : String) (dur : Nat := 1000) : LoadRec :=
  { w, n, key := s!"k{w}_{n}", value := "v", reply, t0, t1 := t0 + dur, peer := "-", m0 := t0, m1 := t0 + dur }

private def refused (w n t0 : Nat) : LoadRec := rec w n t0 refusedReply

/-- a window of 400 ms at 1000 s on the writer's clock -/
private def win : RestartWindow := { startUs := 1000000000, endUs := 1000400000 }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- the 17 refusals of 48486628207: all inside the window → all tolerated, nothing left
  let inside := (List.range 17).map fun i => refused (i % 2) (i / 2 + 1) (1000100000 + i * 10000)
  let (t, rest) := splitRestartRefusals (some win) 2 inside
  r := r ++ [("restart window: refusals inside the window are tolerated and counted apart", t.length == 17 && rest.isEmpty)]
  -- a refusal outside the window (even by 2 s) still fails
  let outside := [refused 0 1 (1000400000 + 2000000), refused 1 1 (1000000000 - 2000000)]
  let (t2, rest2) := splitRestartRefusals (some win) 2 outside
  r := r ++ [("restart window: refusals outside the window (beyond the slack) stay errors", t2.isEmpty && rest2.length == 2)]
  -- within the slack on either side counts as the window
  let edge := [refused 0 1 (1000000000 - slackUs + 1), refused 1 1 (1000400000 + 1000)]
  let (t3, _) := splitRestartRefusals (some win) 2 edge
  r := r ++ [("restart window: a refusal within the clock slack of the window is tolerated", t3.length == 2)]
  -- a request that starts inside but ends long after is not the restart's
  let (t4, _) := splitRestartRefusals (some win) 2 [rec 0 1 1000100000 refusedReply 5000000]
  r := r ++ [("restart window: a refusal whose request ends beyond the window plus slack stays an error", t4.isEmpty)]
  -- other kinds are never tolerated, inside the window or not
  let kinds := [rec 0 1 1000100000 "TIMEOUT", rec 0 2 1000100000 "CONNERR:ConnectionResetError:104",
                rec 0 3 1000100000 "CONNERR:ConnectionRefusedError:11", rec 0 4 1000100000 "SERVER_ERROR_x"]
  let (t5, rest5) := splitRestartRefusals (some win) 2 kinds
  r := r ++ [("restart window: only ConnectionRefusedError:111 is tolerated, other kinds inside the window stay errors", t5.isEmpty && rest5.length == 4)]
  -- acknowledged records are untouched
  let acks := [rec 0 1 1000100000 "STORED"]
  r := r ++ [("restart window: acknowledged requests stay in the rest", (splitRestartRefusals (some win) 2 acks).2.length == 1)]
  -- no window (no restart, or its end was not observed): nothing tolerated
  let (t6, rest6) := splitRestartRefusals none 2 inside
  r := r ++ [("restart window: with no window nothing is tolerated", t6.isEmpty && rest6.length == 17)]
  -- the cap: 2 writers, 400 ms + 2 x 1 s slack = 2.4 s → 3 s → 2 x (3 x 50 + 1) = 302
  r := r ++ [("restart window: cap = writers x (whole seconds of the widened window x 50 + 1)", refusalCap win 2 == 302)]
  -- more refusals than the cap: the first `cap` are tolerated, the surplus stays an error
  let many := (List.range 400).map fun i => refused 0 (i + 1) (1000000000 + i * 100)
  let (t7, rest7) := splitRestartRefusals (some win) 2 many
  r := r ++ [("restart window: refusals over the cap stay errors (the cap is not a blank cheque)",
              t7.length == 302 && rest7.length == 98 && rest7.all (fun x => t7.all (·.n != x.n)))]
  -- tolerated and rest partition the records
  -- (writer, sequence) is unique in a real log: give each group its own writers
  let mixed := inside ++ [refused 2 1 (1000000000 + 5000000)] ++ [rec 3 1 1000100000 "TIMEOUT", rec 3 2 1000100000 "STORED"]
  let (t8, rest8) := splitRestartRefusals (some win) 2 mixed
  r := r ++ [("restart window: tolerated + rest = all records", t8.length + rest8.length == mixed.length)]
  return r

end FlareOperator.UnitTestsRestartWindow

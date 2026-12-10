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

/-- a window of 400 ms at 1000 s on the writer's clock: open at 1000.000 s, close at 1000.400 s -/
private def win : RestartWindow := { openUs := 1000000000, closeUs := 1000400000 }

private def pr (a b : Nat) (ip : String) (up : Option Nat) : PollRec := { a, b, ip, up }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- the 17 refusals of 48486628207: all inside the window → all tolerated, nothing left
  let inside := (List.range 17).map fun i => refused (i % 2) (i / 2 + 1) (1000100000 + i * 10000)
  let (t, rest) := splitRestartRefusals (some win) 2 inside
  r := r ++ [("restart window: refusals inside the window are tolerated and counted apart", t.length == 17 && rest.isEmpty)]
  -- a refusal outside the window (even by 100 ms) still fails: no 1 s slack any more
  let outside := [refused 0 1 (1000400000 + 100000), refused 1 1 (1000000000 - 100000)]
  let (t2, rest2) := splitRestartRefusals (some win) 2 outside
  r := r ++ [("restart window: refusals 100 ms outside the window stay errors", t2.isEmpty && rest2.length == 2)]
  -- the edges: stamped (t1) at open and at close + slack are in; one µs beyond either is out
  let edge := [rec 0 1 (1000000000 - 1000) refusedReply 1000, rec 1 1 (1000400000 + slackUs - 1000) refusedReply 1000]
  let (t3, _) := splitRestartRefusals (some win) 2 edge
  r := r ++ [("restart window: t1 at open and t1 at close + slack are inside", t3.length == 2)]
  let beyond := [rec 0 1 (1000000000 - 2000) refusedReply 1999, rec 1 1 (1000400000 + slackUs - 1000) refusedReply 1001]
  let (t3b, rest3b) := splitRestartRefusals (some win) 2 beyond
  r := r ++ [("restart window: t1 1 µs before open or 1 µs after close + slack is outside", t3b.isEmpty && rest3b.length == 2)]
  -- a request that started long before the window but was refused inside it is the restart's
  -- (t1 is the connect failure; t0 also covers name resolution)
  let (t4, _) := splitRestartRefusals (some win) 2 [rec 0 1 999000000 refusedReply 1100000]
  r := r ++ [("restart window: judged by the refusal's stamp t1, not by t0", t4.length == 1)]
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
  -- fail closed: inverted (open > close) and empty (open = close) windows tolerate nothing, cap 0
  let inverted : RestartWindow := { openUs := 1000400000, closeUs := 1000000000 }
  let empty : RestartWindow := { openUs := 1000100000, closeUs := 1000100000 }
  let (t6a, rest6a) := splitRestartRefusals (some inverted) 2 inside
  let (t6b, rest6b) := splitRestartRefusals (some empty) 2 inside
  r := r ++ [("restart window: an inverted window tolerates nothing", t6a.isEmpty && rest6a.length == 17 && refusalCap inverted 2 == 0)]
  r := r ++ [("restart window: an empty window (open = close) tolerates nothing", t6b.isEmpty && rest6b.length == 17 && refusalCap empty 2 == 0)]
  -- the cap, in ms: 2 writers, 400 ms + 5 ms slack = 405 ms → ⌈405/20⌉ = 21, +1 → 2 x 22 = 44
  -- (the old whole-second rounding gave 302)
  r := r ++ [("restart window: cap = writers x (⌈(window + slack) / 20 ms⌉ + 1) = 44, not 302", refusalCap win 2 == 44)]
  -- a 0.6 s window, 2 writers: 2 x (⌈605/20⌉ + 1) = 2 x 32 = 64 (was 302)
  r := r ++ [("restart window: a 0.6 s window caps at 64 for 2 writers", refusalCap { openUs := 1000000000, closeUs := 1000600000 } 2 == 64)]
  -- more refusals than the cap: the first `cap` are tolerated, the surplus stays an error
  let many := (List.range 100).map fun i => refused 0 (i + 1) (1000000000 + i * 4000)
  let (t7, rest7) := splitRestartRefusals (some win) 2 many
  r := r ++ [("restart window: refusals over the cap stay errors (the cap is not a blank cheque)",
              t7.length == 44 && rest7.length == 56 && rest7.all (fun x => t7.all (·.n != x.n)))]
  -- tolerated and rest partition the records
  -- (writer, sequence) is unique in a real log: give each group its own writers
  let mixed := inside ++ [refused 2 1 (1000000000 + 5000000)] ++ [rec 3 1 1000100000 "TIMEOUT", rec 3 2 1000100000 "STORED"]
  let (t8, rest8) := splitRestartRefusals (some win) 2 mixed
  r := r ++ [("restart window: tolerated + rest = all records", t8.length + rest8.length == mixed.length)]
  -- the probe's records (worker numbers shifted) and the peer's go through one split
  let probes := (List.range 5).map fun i => refused (probeWorkerBase + 0) (i + 1) (1000100000 + i * 30000)
  let (t9, rest9) := splitRestartRefusals (some win) 3 (inside ++ probes)
  r := r ++ [("restart window: the test's own probe refusals are tolerated with the peer's", t9.length == 22 && rest9.isEmpty)]
  -- the poll: old flared answers (uptime 600), then nothing, then the new one (uptime 0)
  let t := "10.0.0.1"
  let o := "10.0.0.2"
  let polls := [pr 100 110 t (some 600), pr 101 111 o (some 900),
                pr 200 210 t (some 600), pr 201 211 o (some 900),
                pr 300 310 t none, pr 301 311 o (some 900),
                pr 400 410 t none, pr 401 411 o (some 900),
                pr 500 530 t (some 0), pr 501 511 o (some 900)]
  r := r ++ [("restart window: open = START of the last old answer, close = END of the first new answer",
              (findRestart t polls).map (fun w => (w.openUs, w.closeUs)) == some (200, 530))]
  r := r ++ [("restart window: measured when the other pods answered every poll inside it",
              (match measureWindow t [o] polls with | .ok w => w.openUs == 200 && w.closeUs == 530 | .error _ => false))]
  -- another pod that REFUSED inside the window: no window (the refusals could not be attributed)
  let polls2 := polls.map fun p => if p.ip == o && p.a == 301 then { p with up := none, refused := true } else p
  r := r ++ [("restart window: another pod that refused a connect inside the window voids it",
              (match measureWindow t [o] polls2 with | .ok _ => false | .error _ => true))]
  -- another pod that is slow (a read timed out) inside the window still listens: the window holds (48507504516)
  let polls3 := polls.map fun p => if p.ip == o && p.a == 301 then { p with up := none } else p
  r := r ++ [("restart window: another pod that only timed out (listening, slow) inside the window does not void it",
              (match measureWindow t [o] polls3 with | .ok w => w.openUs == 200 && w.closeUs == 530 | .error _ => false))]
  -- another pod never polled inside the window: no window
  r := r ++ [("restart window: another pod not polled inside the window voids it",
              (match measureWindow t ["10.0.0.9"] polls with | .ok _ => false | .error _ => true))]
  -- the new flared never seen, or the old one never seen: no window
  r := r ++ [("restart window: no new answer (or no old one) is no window",
              (findRestart t (polls.take 8)).isNone && (findRestart t (polls.drop 4)).isNone)]
  -- a new answer before any later one cannot invert: first-new close is after the last old open
  r := r ++ [("restart window: parse of a poll line", (parsePollLine "5 9 10.0.0.1 -").map (·.up.isNone) == some true
              && (parsePollLine "5 9 10.0.0.1 77").map (·.up) == some (some 77) && (parsePollLine "junk").isNone
              && (parsePollLine "5 9 10.0.0.1 refused").map (fun p => (p.refused, p.up.isNone)) == some (true, true)
              && (parsePollLine "5 9 10.0.0.1 -").map (·.refused) == some false)]
  return r

end FlareOperator.UnitTestsRestartWindow

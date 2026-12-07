/-
  UnitTestsAbsentWindow.lean — the pairing and the verdict of the
  master-absent windows (E2E/AbsentWindow.lean). Called from UnitTests.run.
-/
import FlareOperator.E2E.AbsentWindow

namespace FlareOperator.UnitTestsAbsentWindow

open FlareOperator.E2E.AbsentWindow

private def opens (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window opens: V1 publish begins (since start {t} ms)"
private def v2 (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window closes: V2 published and confirmed (since start {t} ms; publish took 5 ms)"
private def rb (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window closes: rollback published and confirmed (since start {t} ms; publish took 5 ms)"
private def phase (p : Nat) (t : Nat) (a b : String) : String :=
  s!"[flare-operator] HANDOVER p{p} m-0 -> m-1: {a} -> {b} after 10 ms (since start {t} ms)"
private def lines (ls : List String) : String := "\n".intercalate ls

private def bound : Nat := 10000
private def verdict (sc : Scan) : Option String := violation sc bound true true true

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- normal V2 close
  let n := scan (lines [opens 0 100, phase 0 150 "draining" "promoting", v2 0 400, phase 0 500 "promoting" "done"])
  r := r ++ [("absent window: a V2 close pairs with its open (300 ms), the later done line is no stray",
              n.windows == [{ partition := "0", ms := 300, kind := .v2 }] && n.unclosed.isEmpty
                && n.opened == 1 && n.strayCloses == 0 && (verdict n).isNone)]
  -- V2 not confirmed in its tick: the done line closes it
  let d := scan (lines [opens 0 100, phase 0 900 "promoting" "done"])
  r := r ++ [("absent window: no V2 close line → the promoting -> done line closes the window",
              d.windows == [{ partition := "0", ms := 800, kind := .done }] && (verdict d).isNone)]
  -- rollback close; the abort/rollingBack phase lines do not drop the open
  let b := scan (lines [opens 0 100, phase 0 12000 "draining" "aborted", phase 0 12001 "x" "rollingBack", rb 0 12600])
  r := r ++ [("absent window: a rollback close pairs with the open (the abort phase line does not drop it)",
              b.windows == [{ partition := "0", ms := 12500, kind := .rollback }] && b.unclosed.isEmpty)]
  r := r ++ [("absent window: a rollback window above W/2 fails the verdict",
              (verdict b).any (·.startsWith "a window exceeds"))]
  r := r ++ [("absent window: a fast rollback passes",
              (verdict (scan (lines [opens 0 100, phase 0 300 "draining" "aborted", rb 0 700]))).isNone)]
  -- abort then retry: two windows
  let a := scan (lines [opens 0 100, phase 0 300 "draining" "aborted", rb 0 700,
                        opens 0 2000, v2 0 2400, phase 0 2500 "promoting" "done"])
  r := r ++ [("absent window: abort then retry → two windows (rollback 600, V2 400)",
              a.windows == [{ partition := "0", ms := 600, kind := .rollback }, { partition := "0", ms := 400, kind := .v2 }]
                && a.opened == 2 && (verdict a).isNone)]
  -- unclosed: a rollback that never confirmed
  let u := scan (lines [opens 0 100, phase 0 300 "draining" "aborted", phase 0 301 "aborted" "rollingBack"])
  r := r ++ [("absent window: an open never closed is UNCLOSED and fails (also when a window is missing)",
              u.windows.isEmpty && u.unclosed == [("0", 100)] && (verdict u).any (·.startsWith "UNCLOSED"))]
  -- one closed, a later one unclosed
  let u2 := scan (lines [opens 0 100, v2 0 400, opens 0 1000, phase 0 1100 "draining" "aborted"])
  r := r ++ [("absent window: a closed window does not hide a later unclosed one",
              u2.windows.length == 1 && u2.unclosed == [("0", 1000)] && (verdict u2).any (·.startsWith "UNCLOSED"))]
  -- a second open while one is open: the first never closed
  let u3 := scan (lines [opens 0 100, opens 0 900, v2 0 1200])
  r := r ++ [("absent window: an open over an open window leaves the first UNCLOSED",
              u3.unclosed == [("0", 100)] && u3.windows.length == 1 && u3.opened == 2 && (verdict u3).isSome)]
  -- close without open
  let c := scan (lines [v2 0 400])
  r := r ++ [("absent window: a close without an open is counted and fails the pairing",
              c.windows.isEmpty && c.strayCloses == 1 && (verdict c).isSome)]
  -- two partitions interleaved
  let i := scan (lines [opens 0 100, opens 1 150, v2 1 450, rb 0 900, phase 1 500 "promoting" "done"])
  r := r ++ [("absent window: two partitions interleaved pair by partition",
              i.windows == [{ partition := "1", ms := 300, kind := .v2 }, { partition := "0", ms := 800, kind := .rollback }]
                && i.unclosed.isEmpty && i.opened == 2 && (verdict i).isNone)]
  -- no window = fail when required; not when it is not
  r := r ++ [("absent window: no window at all fails a required scenario",
              (verdict (scan "")).any (·.startsWith "unmeasured") && (violation (scan "") bound false true true).isNone)]
  -- pairing without the bound (a scenario that holds a step on purpose)
  r := r ++ [("absent window: the pairing check alone ignores a long window but not an unclosed one",
              (violation b bound false true false).isNone && (violation u bound false true false).isSome)]
  return r

end FlareOperator.UnitTestsAbsentWindow

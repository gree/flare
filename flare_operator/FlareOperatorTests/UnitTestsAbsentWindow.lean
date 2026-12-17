/-
  UnitTestsAbsentWindow.lean — the pairing and the verdict of the
  master-absent windows (E2E/AbsentWindow.lean). Called from UnitTests.run.
-/
import FlareOperator.E2E.AbsentWindow
import FlareOperator.E2E.LoadWriter
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive

namespace FlareOperator.UnitTestsAbsentWindow

open FlareOperator.E2E.AbsentWindow
open FlareOperator.Handover
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Helpers

private def opens (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window opens: V1 publish begins (since start {t} ms)"
private def v2 (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window closes: V2 published and confirmed (since start {t} ms; publish took 5 ms)"
private def rb (p : Nat) (t : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window closes: rollback published and confirmed (since start {t} ms; publish took 5 ms)"
private def phase (p : Nat) (t : Nat) (a b : String) : String :=
  s!"[flare-operator] HANDOVER p{p} m-0 -> m-1: {a} -> {b} after 10 ms (since start {t} ms)"
private def rbResumed (p : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p} master-absent window closes: rollback published and confirmed (resumed: the window was opened by an earlier pass of another process or leader term; its duration is not measured here)"
private def refusedV1 (p : Nat) : String :=
  s!"[flare-operator] HANDOVER p{p}: the old master m-0 is TERMINATING: no rollback map V1' (it would lose the acknowledged writes the pod's exit takes); handing over again to m-1 (new ordered handover, attempt 2 of 3)"
private def lines (ls : List String) : String := "\n".intercalate ls

private def bound : Nat := 10000
private def verdict (sc : Scan) : Option String := violation sc bound true true true

/-- An aborted, retryable entry nobody retries (`orphanedRetry`): the rolling
    handover whose plan was lost with a restart kept the ledger non-empty and
    rolling waited for ever. -/
private def orphanResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let cfgR : Config := {}
  -- attempt 1 aborted at 1000 after its rollback V1' (vBack), window closed
  let eOrph : Entry := { partition := 0, oldMaster := "m", oldUid := "um", successor := "s", phase := .aborted,
                         v1 := some 43, vBack := some 44, rbWindowClosed := true, phaseMs := 1000, attempt := 1,
                         demotedMs := 900 }
  let tAfter := 1000 + cfgR.retryDelayMs
  r := r ++ [("orphaned retry: an aborted retryable entry, not Terminating, not planned, no cordon move: closed after the retry delay, and nothing holds its old master",
              orphanedRetry cfgR eOrph false false false tAfter
                && drainHeldKeys { entries := ([eOrph].filter fun x => !orphanedRetry cfgR x false false false tAfter) } cfgR == []
                && drainHeldKeys { entries := [eOrph] } cfgR == ["m"])]
  r := r ++ [("orphaned retry: not before the retry delay",
              !orphanedRetry cfgR eOrph false false false (tAfter - 1))]
  r := r ++ [("orphaned retry: a Terminating old master is retried, not closed",
              !orphanedRetry cfgR eOrph true false false tAfter && retryDue cfgR (some eOrph) "m" "um" tAfter)]
  r := r ++ [("orphaned retry: a planned handover is retried, not closed",
              !orphanedRetry cfgR eOrph false true false tAfter)]
  r := r ++ [("orphaned retry: a cordon move's aborted handover is the move's to retry (it counts the attempts), not closed",
              !orphanedRetry cfgR eOrph false false true tAfter)]
  r := r ++ [("orphaned retry: an open rollback window is closed by the step first; only a closed one lets the entry go",
              !orphanedRetry cfgR { eOrph with rbWindowClosed := false } false false false tAfter
                && orphanedRetry cfgR eOrph false false false tAfter)]
  r := r ++ [("orphaned retry: an entry in progress, or with its attempts used up (the drain's), is not an orphaned retry",
              !orphanedRetry cfgR { eOrph with phase := .requested } false false false tAfter
                && !orphanedRetry cfgR { eOrph with phase := .promoting } false false false tAfter
                && !orphanedRetry cfgR { eOrph with attempt := cfgR.maxAttempts } false false false tAfter)]
  -- continuation on: the previous attempt's pending record must be unable to meet a new attempt
  let cfgC : Config := { continuation := true }
  let tPend := eOrph.demotedMs + cfgC.handoverMs + cfgC.pendingGraceMs
  r := r ++ [("orphaned retry (continuation): closed only once the aborted attempt's pending record has expired (a new attempt 1 must not meet it as another_pending)",
              orphanedRetry cfgC eOrph false false false tAfter
                && !HandoverDrive.nextAttemptMayStart cfgC eOrph false tAfter
                && HandoverDrive.nextAttemptMayStart cfgC eOrph false tPend
                && HandoverDrive.nextAttemptMayStart cfgC { eOrph with v1 := none } false tAfter)]
  return r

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
  -- V1' refused to a terminating old master, the handover made again: one absence from the first V1 to the V2 (49157361011 S8)
  let rf := scan (lines [opens 0 391, phase 0 10400 "draining" "aborted", refusedV1 0, opens 0 13214, v2 0 17527, phase 0 18516 "promoting" "done"])
  r := r ++ [("absent window: a re-open after the refusal of V1' is the same absence, measured from the first V1",
              rf.windows == [{ partition := "0", ms := 17136, kind := .v2 }] && rf.unclosed.isEmpty && rf.opened == 1 && (verdict rf).any (·.startsWith "a window exceeds"))]
  -- a re-open without the refusal, or one whose clock went back (another handover), is still the first's UNCLOSED
  let rf2 := scan (lines [opens 0 391, refusedV1 0, opens 0 100, v2 0 400])
  r := r ++ [("absent window: a re-open whose since-start went back after a refusal leaves the first UNCLOSED",
              rf2.unclosed == [("0", 391)] && rf2.opened == 2)]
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
  -- the pass that published V1' was interrupted: the resuming pass closes the window once
  let ri := scan (lines [opens 0 100, phase 0 12000 "draining" "aborted", "HANDOVER: TEST SEAM: pass ended", rbResumed 0])
  r := r ++ [("absent window: an interrupted rollback window closed by the resuming pass is one closed window (resumed, no length)",
              ri.windows == [{ partition := "0", ms := 0, kind := .rollbackResumed }] && ri.unclosed.isEmpty
                && ri.opened == 1 && ri.strayCloses == 0 && (verdict ri).isNone)]
  let rr := scan (lines [opens 0 100, rbResumed 0, rbResumed 0])
  r := r ++ [("absent window: a second resumed close of the same window is a stray and fails (no double close)",
              rr.windows.length == 1 && rr.strayCloses == 1 && (verdict rr).any (·.startsWith "1 window(s) opened"))]
  r := r ++ [("absent window: an interrupted rollback window never resumed is UNCLOSED",
              (verdict (scan (lines [opens 0 100, phase 0 12000 "draining" "aborted", "HANDOVER: TEST SEAM: pass ended"]))).any (·.startsWith "UNCLOSED"))]
  -- the same interruption on the V2 path: no V2 close line, the done line of the resuming pass closes it
  let v2i := scan (lines [opens 0 100, "HANDOVER: TEST SEAM: pass ended", phase 0 900 "promoting" "done"])
  r := r ++ [("absent window: V2 published, pass interrupted before the confirmation: the resuming pass's done line closes it once",
              v2i.windows == [{ partition := "0", ms := 800, kind := .done }] && v2i.unclosed.isEmpty && v2i.strayCloses == 0 && (verdict v2i).isNone)]
  let v2c := scan (lines [opens 0 100, v2 0 500, phase 0 900 "promoting" "done"])
  r := r ++ [("absent window: V2 confirmed in its tick, then the done line: one window, no stray",
              v2c.windows.length == 1 && v2c.strayCloses == 0 && v2c.opened == 1)]
  -- the writers' wait W bounds every window, the abort/retry ones too
  let w := scan (lines [opens 0 100, rb 0 21000])
  r := r ++ [("absent window: a rollback window at or above W fails even with the W/2 margin off",
              (violation w bound false true false (some 20000)).any (·.startsWith "a window reaches W")
                && (violation (scan (lines [opens 0 100, rb 0 11300])) bound false true false (some 20000)).isNone)]
  -- the ledger: the open/close state of the rollback window survives an interruption
  let eRb : Entry := { partition := 0, oldMaster := "m", oldUid := "um", successor := "s", phase := .rollingBack, v1 := some 43, vBack := some 44 }
  let resume := fun (e : Entry) => (Entry.fromJson? e.toJson).getD default
  r := r ++ [("rollback window: V1' published (vBack set, not closed) is open, and still open after the ledger is saved and read by another pass",
              rbCloseDue eRb && rbCloseDue (resume eRb) && !eRb.rbWindowClosed)]
  let cl := markRbClosed (resume eRb)
  r := r ++ [("rollback window: the close is recorded in the ledger and survives the next resume (closed once: not due again)",
              !rbCloseDue cl && !rbCloseDue (resume cl) && (resume cl).rbWindowClosed)]
  -- three passes: publish (interrupted) → resume closes → a second resume does not
  let pass := fun (e : Entry) (n : Nat) => if rbCloseDue e then (markRbClosed e, n + 1) else (e, n)
  let (e1, n1) := pass (resume eRb) 0
  let (e2, n2) := pass (resume e1) n1
  let (_, n3) := pass (resume { e2 with phase := .aborted }) n2
  r := r ++ [("rollback window: publish interrupted, then two resuming passes → exactly one close",
              n1 == 1 && n3 == 1)]
  r := r ++ [("rollback window: aborted-with-vBack (the confirmed-in-next-tick state) is open too; no vBack, or another phase, is not",
              rbCloseDue { eRb with phase := .aborted } && !rbCloseDue { eRb with vBack := none }
                && !rbCloseDue { eRb with phase := .promoting } && !rbCloseDue { eRb with phase := .done })]
  r := r ++ [("rollback window: a ledger saved before the flag existed reads as not closed (one resumed close at the upgrade, never none)",
              (eRb.toJson.getObjVal? "rbWindowClosed").toOption.isNone && rbCloseDue (resume eRb))]
  -- the real transition order of node-ops-switch-rollbackloss: V1' published while the
  -- entry is aborted (Th expired) → pass interrupted → resuming pass (the retry delay has
  -- already passed) → rollback confirmed, window closed → only then the retry (attempt 2)
  let cfgR : Config := {}
  let eAb : Entry := { eRb with phase := .aborted, phaseMs := 1000, attempt := 1 }
  let tLate := 1000 + cfgR.retryDelayMs + 3000
  let eRs := resume eAb
  r := r ++ [("rollback window: an aborted attempt whose rollback window is still open is not retried, even when the retry delay has passed (the retry would replace the entry and lose the close)",
              retryable cfgR eRs && !retryDue cfgR (some eRs) "m" "um" tLate && (retryDecision cfgR (some eRs) "m" "um" tLate 0 (some "s")).isNone)]
  let eCl := markRbClosed eRs
  let eRetry := retryDecision cfgR (some (resume eCl)) "m" "um" tLate 0 (some "s")
  r := r ++ [("rollback window: after the resuming pass closed it (one close), the retry starts: attempt 2 replaces the entry, whose window is not open",
              retryDue cfgR (some (resume eCl)) "m" "um" tLate
                && (eRetry.map (·.attempt)) == some 2 && eRetry.all (fun x => !rbCloseDue x)
                && !retryDue cfgR (some (resume { eAb with rbWindowClosed := true })) "m" "" 0)]
  -- wall-clock spans of the windows (a log read with timestamps)
  let ts := fun (t : String) (l : String) => t ++ " " ++ l
  let sp := stampSpans (lines [ts "2026-12-11T10:00:00.100000000Z" (opens 0 100), ts "2026-12-11T10:00:00.200000000Z" (phase 0 150 "draining" "promoting"),
                               ts "2026-12-11T10:00:05.000000000Z" (v2 0 400), ts "2026-12-11T10:00:05.100000000Z" (phase 0 500 "promoting" "done"),
                               ts "2026-12-11T10:01:00.000000000Z" (opens 1 900), ts "2026-12-11T10:01:08.000000000Z" (rb 1 1000)])
  r := r ++ [("window spans: each open pairs with its close line's stamp; the later done line is no second close",
              sp == [("2026-12-11T10:00:00.100000000Z", some "2026-12-11T10:00:05.000000000Z"),
                     ("2026-12-11T10:01:00.000000000Z", some "2026-12-11T10:01:08.000000000Z")])]
  let sp2 := stampSpans (lines [ts "2026-12-11T10:00:00.000000000Z" (opens 0 100), ts "2026-12-11T10:00:09.000000000Z" (opens 1 200),
                                ts "2026-12-11T10:00:10.000000000Z" (v2 1 900)])
  r := r ++ [("window spans: a window that never closed has no close stamp (it lasts to the end of the log), the other partition's close is its own",
              sp2 == [("2026-12-11T10:00:09.000000000Z", some "2026-12-11T10:00:10.000000000Z"),
                      ("2026-12-11T10:00:00.000000000Z", none)])]
  r := r ++ [("window spans: a log without window lines has none", (stampSpans (lines ["2026-12-11T10:00:00Z [flare-operator] nothing"])).isEmpty)]
  -- the requests of a load apart by the windows (wall µs)
  let mkRec := fun (t0 t1 : Nat) =>
    ({ w := 0, n := 0, key := "k", value := "v", reply := "STORED", t0, t1, peer := "p", m0 := t0, m1 := t1 } : LoadRec)
  let res : LoadResult := { recs := [mkRec 1000000 1050000, mkRec 10000000 15500000, mkRec 14000000 14050000, mkRec 30000000 30050000], windows := [] }
  let (out, inW) := splitByWindows res [(10000000, 15000000)] 1000000
  r := r ++ [("load split: a request in flight during a window (even one that ended after it closed) is in the window; the others are outside",
              out.recs.map (·.t0) == [1000000, 30000000] && inW.recs.map (·.t0) == [10000000, 14000000])]
  let (out2, in2) := splitByWindows res [(10000000, 15000000)] 0
  r := r ++ [("load split: a request that ended before the window opened or began after it closed is outside (margin 0)",
              out2.recs.length == 2 && in2.recs.length == 2
                && (splitByWindows res [(16000000, 17000000)] 0).2.recs.isEmpty)]
  -- the client-latency verdict and its approved exemption
  let mkLat := fun (reply : String) (dur : Nat) =>
    ({ w := 0, n := 0, key := "k", value := "v", reply, t0 := 0, t1 := dur, peer := "p", m0 := 0, m1 := dur } : LoadRec)
  let lres : LoadResult := { recs := [mkLat "STORED" 50000, mkLat "STORED" 150000, mkLat "no_partition_available" 20000000], windows := [] }
  let (_, _, v0) := latencyJudge "svc" lres
  r := r ++ [("latency: no exemption, a request over 2 s fails, with the count over 100 ms and the max reported",
              (v0.any (containsSubstr · "waited 20000 ms")) && (loadStats lres).over100Ms == 2)]
  let exNp : LatencyExemption := { label := "bound", kinds := ["no_partition_available"] }
  let (st1, line1, v1) := latencyJudge "svc" lres (some exNp)
  r := r ++ [("latency: an error of the exempt kind is left out of the 2 s ceiling and reported (count, longest)",
              v1.isNone && st1.total == 2 && st1.over100Ms == 1 && containsSubstr line1 "1 error request(s), longest 20000.0 ms")]
  let lres2 : LoadResult := { recs := [mkLat "STORED" 3000000, mkLat "no_partition_available" 20000000], windows := [] }
  r := r ++ [("latency: an ACKNOWLEDGED request over 2 s is never exempt, whatever the exemption",
              (latencyJudge "svc" lres2 (some exNp)).2.2.isSome
                && (latencyJudge "svc" lres2 (some { label := "any", anyError := true })).2.2.isSome)]
  -- the error bound of the cut scenarios (gate, abortexhaust; review of 0441c02c, P1)
  let mkErr := fun (reply : String) (t0 dur : Nat) =>
    ({ w := 0, n := 0, key := "k", value := "v", reply, t0, t1 := t0 + dur, peer := "p", m0 := t0, m1 := t0 + dur } : LoadRec)
  let rule : FaultErrorRule := { caps := cutScenarioErrorCaps, fromUs := 100000000, toUs := 300000000 }
  let fOk : LoadResult := { recs := [mkErr "STORED" 90000000 1000, mkErr "SERVER_ERROR_no_partition_available" 110000000 20000000,
                                      mkErr "CONNERR" 200000000 1000, mkErr "TIMEOUT" 290000000 30030000], windows := [] }
  r := r ++ [("fault errors: allowed kinds within their waits and inside the fault window pass (an ACK before the cut is not an error)",
              (faultErrorViolation rule fOk).isNone
                && containsSubstr (faultErrorLine "svc" fOk) "3 error reply(ies)")]
  r := r ++ [("fault errors: a kind outside the allowed list fails",
              (faultErrorViolation rule { recs := [mkErr "SERVER_ERROR_x" 150000000 1000], windows := [] }).any (containsSubstr · "outside the allowed"))]
  r := r ++ [("fault errors: each kind is held to its own wait (no_partition_available 21 s, CONNERR 2 s, TIMEOUT 31 s)",
              (faultErrorViolation rule { recs := [mkErr "SERVER_ERROR_no_partition_available" 150000000 21500000], windows := [] }).isSome
                && (faultErrorViolation rule { recs := [mkErr "CONNERR" 150000000 2500000], windows := [] }).isSome
                && (faultErrorViolation rule { recs := [mkErr "TIMEOUT" 150000000 31500000], windows := [] }).isSome
                && (faultErrorViolation rule { recs := [mkErr "TIMEOUT" 150000000 30030000], windows := [] }).isNone)]
  r := r ++ [("fault errors: an error sent before the injection or after the scenario ended fails",
              (faultErrorViolation rule { recs := [mkErr "CONNERR" 99000000 1000], windows := [] }).any (containsSubstr · "outside the fault window")
                && (faultErrorViolation rule { recs := [mkErr "CONNERR" 301000000 1000], windows := [] }).any (containsSubstr · "outside the fault window"))]
  let lres3 : LoadResult := { recs := [mkLat "SERVER_ERROR x" 20000000], windows := [] }
  r := r ++ [("latency: an error of another kind is not exempt; anyError exempts every error kind",
              (latencyJudge "svc" lres3 (some exNp)).2.2.isSome && (latencyJudge "svc" lres3 (some { label := "any", anyError := true })).2.2.isNone)]
  r := r ++ [("latency: the exactly 2 s request passes, 2 s + 1 µs fails",
              (latencyJudge "svc" { recs := [mkLat "STORED" 2000000], windows := [] }).2.2.isNone
                && (latencyJudge "svc" { recs := [mkLat "STORED" 2000001], windows := [] }).2.2.isSome)]
  -- the approved fault-injection class: 20 s for a listed suite, 2 s for any other; the 2 s count is printed for both
  let lres4 : LoadResult := { recs := [mkLat "STORED" 50000, mkLat "STORED" 5000000], windows := [] }
  let lres5 : LoadResult := { recs := [mkLat "STORED" 20000001], windows := [] }
  let judged := fun (test : String) (res : LoadResult) => latencyJudge "svc" res none (latencyClassOfTest test)
  r := r ++ [("latency class: a listed suite (also in a storage variant's test name) is gated at 20 s, an unlisted one at 2 s",
              (latencyClassOfTest "s-abortretry").map (·.limitUs) == some 20000000
                && (latencyClassOfTest "s-gate").isSome && (latencyClassOfTest "s-abortexhaust").isSome && (latencyClassOfTest "s-savefail").isSome
                && (latencyClassOfTest "s-rollbackloss").isSome && (latencyClassOfTest "s-leasetakeover").isSome && (latencyClassOfTest "s-observefail").isSome
                && (latencyClassOfTest "s-delete").isNone && (latencyClassOfTest "s-rolling").isNone && (latencyClassOfTest "s-continuation-delete").isNone
                && (latencyClassOfTest "s-cordon-master").isNone)]
  let hwListed := ["hw-sf0-before-fence-report", "hw-sf0-before-seal", "hw-sf0-before-v2", "hw-sf1-flared", "hw-sf1b-partial", "hw-sf1c-sealed",
    "hw-sf2-map", "hw-sf3-configmap", "hw-sf4-ledger", "hw-sf6-seal-fail", "hw-sf6-promotion-fail", "hw-sf7-legacy-old-uid"]
  let hcListed := ["hc-load-delayed", "hc-load-restart", "hc-load-dropped", "hc-load-expired"]
  r := r ++ [("latency class: every handover-window fault suite and continuation seam is gated at 20 s",
              (hwListed ++ hcListed).all fun t => (latencyClassOfTest t).map (·.limitUs) == some 20000000)]
  r := r ++ [("latency class: the healthy ones (measure undelayed, hc-load delete/plain, continuation A4, seal, gen-race) stay at 2 s",
              ["hw-measure-pvc", "hw-measure-tmpfs", "hw-measure-pvc-r1", "hw-seal", "hw-sf5", "hc-load-delete", "hc-load", "s-continuation-delete", "s-continuation-cordon-master"].all fun t => (latencyClassOfTest t).isNone)]
  r := r ++ [("latency class: handover-window-measure gates the delayed (odd, 0-based) rounds at 20 s and the undelayed ones at 2 s",
              [0, 2, 4].all (fun i => (measureRoundClass "pvc" i).isNone)
                && [1, 3].all (fun i => (measureRoundClass "tmpfs" i).map (·.limitUs) == some 20000000)
                && (latencyJudge "svc" { recs := [mkLat "STORED" 4439000], windows := [] } none (measureRoundClass "pvc" 1)).2.2.isNone
                && (latencyJudge "svc" { recs := [mkLat "STORED" 4439000], windows := [] } none (measureRoundClass "pvc" 2)).2.2.isSome
                && containsSubstr (latencyJudge "svc" { recs := [mkLat "STORED" 4439000], windows := [] } none (measureRoundClass "pvc" 1)).2.1 "waits over 2 s reported 1")]
  r := r ++ [("latency class: a 5 s wait passes in a listed suite and fails in an unlisted one; both print the 2 s count",
              (judged "s-abortretry" lres4).2.2.isNone && (judged "s-delete" lres4).2.2.isSome
                && containsSubstr (judged "s-abortretry" lres4).2.1 "over 2 s 1"
                && containsSubstr (judged "s-delete" lres4).2.1 "over 2 s 1"
                && containsSubstr (judged "s-abortretry" lres4).2.1 "fault-injection class fault-injection (abortretry): waits over 2 s reported 1 (max 5000.0 ms)"
                && !containsSubstr (judged "s-delete" lres4).2.1 "fault-injection class")]
  r := r ++ [("latency class: an acknowledged request over 20 s fails even in a listed suite; exactly 20 s passes",
              (judged "s-abortretry" lres5).2.2.isSome
                && (judged "s-abortretry" { recs := [mkLat "STORED" 20000000], windows := [] }).2.2.isNone)]
  -- the slowest requests are placed on the timeline
  let mkAt := fun (t0 dur : Nat) =>
    ({ w := 1, n := 0, key := "k", value := "v", reply := "STORED", t0, t1 := t0 + dur, peer := "svc", m0 := t0, m1 := t0 + dur } : LoadRec)
  let slowRes : LoadResult := { recs := [mkAt 0 50000, mkAt 28737000123 10175000, mkAt 28740000000 400000, mkAt 28741000000 300000, mkAt 28742000000 200000], windows := [] }
  let (_, slowLine, _) := latencyJudge "svc" slowRes
  r := r ++ [("latency: the line names the three slowest requests (duration, UTC send time, writer, peer) when any waited over 100 ms",
              wallClockUtc 28737000123 == "07:58:57.000"
                && (slowestRecs slowRes.recs).map (fun x => x.m1 - x.m0) == [10175000, 400000, 300000]
                && containsSubstr slowLine "slowest [10175.0 ms sent 07:58:57.000 UTC w1 -> svc STORED (resolve 0.0 ms, connect 0.0 ms, local port 0), 400.0 ms sent"
                && (slowestRecs [mkAt 0 50000]).isEmpty
                && !containsSubstr (latencyJudge "svc" { recs := [mkAt 0 50000], windows := [] }).2.1 "slowest")]
  -- where a slow request's wait went: lookup, connect, reply (a log line of an older writer still parses)
  let split := parseLoadLine "2 7 k v STORED 100 2100100 10.96.1.2 50 2050050 2 2049000 41234"
  r := r ++ [("latency: a record carries the lookup time, the connect time and the local port; one without them parses with zeros",
              (split.map fun x => (x.rd, x.cd, x.lport, x.m1 - x.m0)) == some (2, 2049000, 41234, 2050000)
                && (parseLoadLine "2 7 k v STORED 100 200 10.96.1.2 50 150").map (fun x => (x.rd, x.cd, x.lport)) == some (0, 0, 0)
                && (parseLoadLine "2 7 k v STORED 100 200 10.96.1.2 50 150 1 2").isNone
                && containsSubstr (latencyJudge "svc" { recs := split.toList, windows := [] }).2.1 "(resolve 0.0 ms, connect 2049.0 ms, local port 41234)")]
  r := r ++ [("latency: the increment is signed (operation minus control) and shares are per mille",
              signedMs 5000 2500 == "+2.5 ms" && signedMs 1000 1500 == "-0.5 ms"
                && over100PerMille (loadStats lres) == 666)]
  -- a case's own operator lines: the boundary is the case's start at nanosecond precision
  -- (`--since-time` is whole seconds; reviewer of PR 255)
  let tl := lines ["2026-12-16T15:37:34.999999999Z " ++ v2 0 2210, "2026-12-16T15:37:35.120Z " ++ opens 0 100,
                   "2026-12-16T15:37:35.5Z " ++ v2 0 300, "garbage line"]
  let own := scan (linesSince "2026-12-16T15:37:35.1Z" tl)
  r := r ++ [("case lines: lines before the boundary in the same second are dropped (no stray close of the earlier case), the case's own window pairs",
              own.windows == [{ partition := "0", ms := 200, kind := .v2 }] && own.strayCloses == 0 && own.opened == 1)
    , ("case lines: timestamps compare at nanosecond precision, a boundary or line without a fraction is whole seconds, the timestamp is removed",
              tsKey "2026-12-16T15:37:35Z" == some ("2026-12-16T15:37:35", "000000000")
                && tsKey "2026-12-16T15:37:35.12Z" == some ("2026-12-16T15:37:35", "120000000")
                && tsKey "nope" == none && tsKey "2026-12-16T15:37:35.1234567890Z" == none
                && linesSince "2026-12-16T15:37:35Z" "2026-12-16T15:37:35Z a b" == "a b"
                && linesSince "2026-12-16T15:37:35.000000001Z" "2026-12-16T15:37:35Z a" == ""
                && linesSince "bad" "2026-12-16T15:37:35Z a" == "")]
  -- S12: the old leader's log (read before its pod is deleted), then the new leader's; each process has its own `since start`
  let oldClosed := lines [opens 0 5000, phase 0 5100 "draining" "aborted", rb 0 7000]
  let oldOpen := lines [opens 0 5000, phase 0 5100 "draining" "aborted"]
  let newLater := lines [opens 0 300, v2 0 2300, phase 0 2400 "promoting" "done"]
  let newSlow := lines [opens 0 300, v2 0 20300]
  let hardW := fun (sc : Scan) => violation sc 10000 false true false (some 20000)
  let joined := scan (lines [oldClosed, newLater])
  r := r ++ [("S12 two-process log: the rollback window opened by the old leader is closed by it, the later handover's window opened and closed by the new leader: 2 closed, 0 unclosed, below W",
              joined.windows == [{ partition := "0", ms := 2000, kind := .rollback }, { partition := "0", ms := 2000, kind := .v2 }]
                && joined.unclosed.isEmpty && joined.opened == 2 && joined.strayCloses == 0 && (hardW joined).isNone)
    , ("S12 two-process log: a rollback window left open by the old leader is UNCLOSED (the new leader's open is not its close), the pairing check fails",
              let sc := scan (lines [oldOpen, newLater])
              sc.unclosed == [("0", 5000)] && sc.windows.length == 1 && (hardW sc).any (containsSubstr · "UNCLOSED"))
    , ("S12 two-process log: the old leader's log alone (no new leader's) leaves a rollback window it never saw closed UNCLOSED, and the new leader's log alone leaves the rollback window unseen",
              (hardW (scan oldOpen)).any (containsSubstr · "UNCLOSED") && (scan newLater).windows.all (·.kind != .rollback))
    , ("S12 two-process log: a window of the new leader that reaches W fails the joined check",
              (hardW (scan (lines [oldClosed, newSlow]))).any (containsSubstr · "reaches W"))
    , ("S12 two-process log: the old pass's rollback window closed by the new leader's resumed close line counts as closed",
              let sc := scan (lines [oldOpen, rbResumed 0, newLater])
              sc.unclosed.isEmpty && sc.windows.map (·.kind) == [.rollbackResumed, .v2])]
  return r ++ orphanResults

end FlareOperator.UnitTestsAbsentWindow

/-
  RestartWindow.lean — which connection refusals of a load belong to the
  test's own restart of a flared (pure: the E2E suite and the unit tests both
  use it).

  history-continuation-handover-load-restart restarts the continued replica's
  flared with `kill -TERM 1`. The pod stays Ready (the readiness ejection is
  5 s x 3 by design) while its listener is gone, and the peer writers go
  through the all-pods Service, so a request can land on that pod and be
  refused (`CONNERR:ConnectionRefusedError:111`, no peer address). Those
  refusals are the restart itself, not a fault of the switch. Everything else
  stays under the scenario's own bound.
-/
import FlareOperator.E2E.LoadWriter

namespace FlareOperator.E2E.RestartWindow

open FlareOperator.E2E.NodeOps

/-- The restart of one flared, on the LOAD WRITER's wall clock (µs since the
    epoch: the clock of `LoadRec.t0` / `t1`): from just before the test sent
    the TERM to the first poll that found the new process listening (it
    answers `stats` with an uptime younger than the time since the TERM) and
    its pod Ready. -/
structure RestartWindow where
  startUs : Nat
  endUs : Nat
  deriving Repr, BEq

/-- What a refused connection of the writer looks like. -/
def refusedReply : String := "CONNERR:ConnectionRefusedError:111"

/-- The two clocks (the writer pod's, read around an exec) and the poll
    (a few hundred ms per round) are not exact: a refusal counts as inside
    the window when its whole request lies within it widened by this much on
    each side. -/
def slackUs : Nat := 1000000

/-- After a refused connection the writer sleeps 20 ms before its next
    request (LoadWriter.lean: `time.sleep(0.02)` when broken), so one writer
    can have at most 1000/20 = 50 refusals per second, however high its rate
    (200/s) is. -/
def refusalsPerSecondPerWorker : Nat := 50

/-- The most refusals `workers` writers can have within the window widened by
    the slack, if EVERY request of every writer were refused (the Service
    sends only a share of the connections to the one restarted pod, so the
    real number is lower — 17 in the 311 ms of 48486628207): per worker the
    whole seconds of the widened window (rounded up) x 50, plus the request
    that was already in flight. A count above this is not the restart. -/
def refusalCap (w : RestartWindow) (workers : Nat) : Nat :=
  let widened := (w.endUs - w.startUs) + 2 * slackUs
  let secs := (widened + 999999) / 1000000
  workers * (secs * refusalsPerSecondPerWorker + 1)

/-- A refusal of the writer's own connect (no reply, no peer). -/
def isRefusal (r : LoadRec) : Bool := r.reply == refusedReply

/-- The request lies within the window widened by the slack. -/
def RestartWindow.covers (w : RestartWindow) (r : LoadRec) : Bool :=
  w.startUs - slackUs ≤ r.t0 && r.t1 ≤ w.endUs + slackUs

/-- Split a load's records into the refusals the restart explains and the
    rest. Tolerated: a refusal whose request lies within the window, the first
    `refusalCap` of them in time order; any further one stays in the rest.
    No window (no restart, or one whose end was not observed): nothing is
    tolerated. -/
def splitRestartRefusals (w : Option RestartWindow) (workers : Nat) (recs : List LoadRec) :
    List LoadRec × List LoadRec :=
  match w with
  | none => ([], recs)
  | some w =>
    let cands := (recs.filter fun r => isRefusal r && w.covers r).toArray.qsort (fun a b => a.t0 < b.t0) |>.toList
    let tol := cands.take (refusalCap w workers)
    (tol, recs.filter fun r => !(tol.any fun t => t.w == r.w && t.n == r.n))

end FlareOperator.E2E.RestartWindow

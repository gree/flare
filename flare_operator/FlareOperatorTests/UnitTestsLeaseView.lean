/-
  UnitTestsLeaseView.lean — the lease keeper's view of the lease that the
  master-absent window reads instead of renewing in its serial path (Issue
  flare-window-api-reduction; reviewer conditions 1-4 and the pure side of 5).
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.LeaseView
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.Operator.Base
import FlareOperator.K8s.Bridge
import FlareOperator.K8s.WindowApiLog

namespace FlareOperator.UnitTestsLeaseView

open FlareOperator.LeaseView
open FlareOperator.LeaseKeeper

private def has (s sub : String) : Bool := (s.splitOn sub).length > 1

private def fresh : State := {}

/-- a renew sent at `t`, confirmed for "me" at epoch `e` -/
private def renewedAt (s : State) (t e : Nat) : State := apply s "me" .renewed t 15000 e

-- ═══ condition 1: only a confirmed renew extends heldUntil ═══════════════
private def extendResults : List (String × Bool) :=
  let s1 := renewedAt fresh 1000 4
  [("view 1: nothing proves the lease before a renew was confirmed",
    !stands fresh "me" 0 && remainingMs fresh "me" 0 == none)
  , ("view 1: a confirmed renew sets heldUntil from the time BEFORE the call (sent + duration)",
    s1.heldUntilMs == some 16000 && s1.epoch == some 4 && s1.holder == "me")
  , ("view 1: classify takes the holder and the epoch (leaseTransitions) of the response; a changed resourceVersion is not an input at all",
    classify "me" (some 4) "me" 4 == .renewed && classify "me" none "me" 9 == .renewed
      && classify "me" (some 4) "you" 4 == .otherHolder && classify "me" (some 4) "me" 5 == .epochChanged
      && classify "me" (some 4) "" 4 == .otherHolder)
  , ("view 1: a late answer leaves less, never more (counted from the start of the call)",
    (renewedAt fresh 1000 4).heldUntilMs == some 16000
      && remainingMs (renewedAt fresh 1000 4) "me" 9000 == some 7000)
  , ("view 1: heldUntil never moves back, and only a later confirmed renew moves it forward",
    (renewedAt s1 500 4).heldUntilMs == some 16000 && (renewedAt s1 4000 4).heldUntilMs == some 19000)
  , ("view 1: a failed renew, a foreign holder or another epoch never extend it",
    (apply s1 "me" .failed 9000 15000 4).heldUntilMs == none
      && (apply s1 "me" .otherHolder 9000 15000 4).heldUntilMs == none
      && (apply s1 "me" .epochChanged 9000 15000 5).heldUntilMs == none)
  , ("view 1: the time passing alone does not extend it (reading the view does not renew)",
    remainingMs s1 "me" 1000 == some 15000 && remainingMs s1 "me" 15000 == some 1000 && remainingMs s1 "me" 17000 == some (-1000))
  , ("view 1: a view for another identity proves nothing", !stands s1 "you" 1000)
  , ("view 1: the renew patch tests the holder AND the resourceVersion and replaces only renewTime (never the holder or leaseTransitions)",
    let p := renewPatch "op-1" "777" "2026-12-15T00:00:00.000000Z"
    has p "\"path\":\"/spec/holderIdentity\",\"value\":\"op-1\"" && has p "\"path\":\"/metadata/resourceVersion\",\"value\":\"777\""
      && has p "\"op\":\"replace\",\"path\":\"/spec/renewTime\"" && !has p "leaseTransitions"
      && (p.splitOn "\"op\":\"replace\"").length == 2)]

-- ═══ condition 2: fail closed ════════════════════════════════════════════
private def failClosedResults : List (String × Bool) :=
  let s1 := renewedAt fresh 1000 4
  let failed := apply s1 "me" .failed 4000 15000 0
  let foreign := apply s1 "me" .otherHolder 4000 15000 0
  let moved := apply s1 "me" .epochChanged 4000 15000 5
  [("view 2: a failed renew (or an unknown result: a timeout) drops the proof; the view no longer stands although time is left",
    stands s1 "me" 2000 && !stands failed "me" 2000 && failed.lost.isNone && failed.epoch == some 4)
  , ("view 2: after a failure only a renew whose response proves the lease again brings the view back",
    !stands failed "me" 5000 && stands (renewedAt failed 5000 4) "me" 5000)
  , ("view 2: a foreign holder is a loss: nothing stands on the view, not even a later 'renewed'",
    foreign.lost.isSome && !stands foreign "me" 2000 && !stands (renewedAt foreign 5000 4) "me" 5000)
  , ("view 2: another epoch is a loss: the leader that took over is not this view's authority; a later renew at the new epoch does not revive it",
    moved.lost.isSome && !stands moved "me" 2000 && !stands (renewedAt moved 5000 5) "me" 5000
      && has (moved.lost.getD "") "epoch")
  , ("view 2: a renew that answers at another epoch than the known one is classified as such, whatever the holder says about time",
    classify "me" (some 4) "me" 6 == .epochChanged)
  , ("view 2: the keeper loop treats an epoch change like a lost lease (stop, step down); a failed renew is not a loss while the lease is young",
    decide .epochChanged 0 15000 0 0 == .lost "the leadership epoch changed"
      && decide .failed 4000 15000 0 0 == .keep && decide .failed 15000 15000 0 0 != .keep)]

-- ═══ condition 3: the view is not a fence ════════════════════════════════
private def windowBound : Nat := 2000

private def standResults : List (String × Bool) :=
  let s := renewedAt fresh 0 4
  [("view 3: the margin is the bounded action + the API upper bound + the clock skew + a margin (4 s + 2 s + 1 s + 1 s)",
    requiredMs == 8000 && actionBoundMs + apiUpperBoundMs + skewMs + marginMs == requiredMs)
  , ("view 3: it stands with more than the margin left, and not at the margin or below",
    stands s "me" 6999 && !stands s "me" 7000 && !stands s "me" 7001 && !stands s "me" 14000 && !stands s "me" 15000 && !stands s "me" 20000)
  , ("view 3: a window needs its own length on top: opening one just before heldUntil is refused",
    stands s "me" 4000 0 && !stands s "me" 4000 5000 && stands s "me" 4000 (windowBound - 1000)
      && !stands s "me" 6000 windowBound)
  , ("view 3: every ask is checked against the clock of that moment (one that stood a moment ago may not now)",
    stands s "me" 6000 && !stands s "me" 7500)
  , ("view 3: the epoch it proves is given only while it stands", standingEpoch s "me" 1000 == some 4 && standingEpoch s "me" 9000 == none)]

-- ═══ the pure side of condition 5: the fault sequences ═══════════════════
/-- the keeper renews every `period` ms (sent at multiples), each answering after `rtt`; `ok t` says whether
    the one sent at `t` is confirmed. The view at `nowMs`. -/
private def simulate (period rtt : Nat) (ok : Nat → Bool) (nowMs : Nat) : State := Id.run do
  let mut s := renewedAt fresh 0 4
  let mut t := period
  while t + rtt ≤ nowMs do
    s := if ok t then renewedAt s t 4 else apply s "me" .failed t 15000 0
    t := t + period
  return s

private def faultResults : List (String × Bool) :=
  [("fault: the keeper on schedule (every 3 s, 0.5 s calls): the view stands at every moment, so a window finds no reason to renew",
    (List.range 60).all fun i => stands (simulate 3000 500 (fun _ => true) (i * 1000 + 100)) "me" (i * 1000 + 100))
  , ("fault: renew at the edge of expiry: a renew answered with 7 s left stands for nothing more than a bounded action; with 8 s or less it does not",
    let s := renewedAt fresh 0 4
    stands s "me" 6900 && !stands s "me" 7000)
  , ("fault: the keeper stopped: the view ages out before the lease does, so no action stands on a view that is about to expire (the fence renews itself)",
    let s := simulate 3000 500 (fun _ => true) 10000  -- last renew sent at 9000? (answers by 9500)
    let sStopped := renewedAt fresh 0 4
    stands sStopped "me" 5000 && !stands sStopped "me" 8000 && !stands sStopped "me" 15001 && stands s "me" 10000)
  , ("fault: an API stall (every renew fails or times out): the view drops at the first failure and never comes back by itself",
    let s := simulate 3000 500 (fun t => t < 6000) 30000
    !stands s "me" 30000 && s.lost.isNone && !stands s "me" 7000)
  , ("fault: an API stall that ends: the next confirmed renew proves the lease again, from its own start",
    let s := simulate 3000 500 (fun t => t < 6000 || t ≥ 15000) 20000
    stands s "me" 15600 && s.heldUntilMs == some (18000 + 15000))
  , ("fault: a leader takeover during a window: the epoch the keeper reads differs, so the view is lost for good and the holder 'you' is never this operator's authority",
    let s := renewedAt fresh 0 4
    let t1 := apply s "me" (classify "me" s.epoch "you" 5) 3000 15000 5
    let t2 := apply s "me" (classify "me" s.epoch "me" 5) 3000 15000 5
    t1.lost.isSome && t2.lost.isSome && !stands t1 "me" 3100 && !stands t2 "me" 3100)
  , ("fault: no publish after expiry: past heldUntil nothing stands, whatever happened before",
    (List.range 40).all fun i => !stands (renewedAt fresh 0 4) "me" (15000 + i * 500))]

-- ═══ the Bridge side (IO): what the fence does with the view ═════════════
def resultsIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  let now ← IO.monoMsNow
  let viewRef := FlareOperator.K8s.Bridge.leaseViewRef
  -- a proven view: the fence answers held with NO API call (no kubectl in a unit run: a call would fail)
  viewRef.set (apply fresh "me" .renewed now 15000 4)
  let held ← FlareOperator.K8s.Bridge.holdLeaseNow "no-such-lease" "no-ns" "me"
  r := r ++ [("bridge: a standing view answers the fence without an API call",
              (match held with | .ok true => true | _ => false))]
  r := r ++ [("bridge: the view's epoch is given to the handover while it stands",
              (← FlareOperator.K8s.Bridge.leaseViewEpoch "me") == some 4)]
  -- a window needs more: a view with 9 s left does not stand for a fence of a 2 s window + 8 s
  viewRef.set (apply fresh "me" .renewed (now - 6000) 15000 4)
  r := r ++ [("bridge: a view with 9 s left stands for one action and not for a window's start (8 s + 2 s)",
              (← FlareOperator.K8s.Bridge.leaseViewStands "me") && !(← FlareOperator.K8s.Bridge.leaseViewStands "me" 2000))]
  -- unproven: the fence does not answer held from it (it reads and renews itself; no cluster here: not held)
  viewRef.set (apply (apply fresh "me" .renewed now 15000 4) "me" .failed now 15000 0)
  let h2 ← FlareOperator.K8s.Bridge.holdLeaseNow "no-such-lease" "no-ns" "me"
  r := r ++ [("bridge: after a failed renew the view does not stand and the fence is not held without its own proof",
              (match h2 with | .ok true => false | _ => true))]
  -- lost: the fence is never held from the view
  viewRef.set (apply (renewedAt fresh now 4) "me" .otherHolder now 15000 0)
  r := r ++ [("bridge: a lost view stands for nothing", !(← FlareOperator.K8s.Bridge.leaseViewStands "me"))]
  -- the keeper's calls beside an open window are counted, not rounds
  FlareOperator.WindowApiLog.openWindow
  FlareOperator.WindowApiLog.noteKeeperCall
  FlareOperator.WindowApiLog.noteKeeperCall
  let n ← FlareOperator.WindowApiLog.keeperCallsRef.get
  let rounds := match ← FlareOperator.WindowApiLog.windowApiRef.get with | some (_, cs) => cs.length | none => 99
  FlareOperator.WindowApiLog.windowApiRef.set none
  r := r ++ [("bridge: the keeper's calls beside a window are counted (2) and are not rounds of the account (0)", n == 2 && rounds == 0)]
  viewRef.set {}
  return r

-- ═══ the formula (docs/window-api-reduction.md §7) ═══════════════════════
private def formulaResults : List (String × Bool) :=
  let lease := FlareOperator.leaseDurationSeconds * 1000
  let period := keeperPeriodMs lease
  let win := FlareOperator.HandoverWindow.windowBoundMs
  [("view formula: required = action 4 s + API bound 2 s + skew 1 s + margin 1 s = 8 s, + the window's 2 s = 10 s",
    requiredMs == 8000 && requiredForWindowMs win == 10000)
  , ("view formula: the lease is 15 s and the keeper's period 3 s (a fifth)", lease == 15000 && period == 3000)
  , ("view formula: with a renew call of 0.2 s (production) a window can start on the view at any moment (1000 permille); so with up to 0.9 s",
    startPermille lease period 200 win == 1000 && startPermille lease period 900 win == 1000)
  , ("view formula: with renew calls at the API bound (2 s) only part of the time (600 permille), never more than the formula says",
    startPermille lease period 2000 win == 600)
  , ("view formula: a lease that cannot cover the requirement never starts a window on the view",
    startPermille 10000 period 200 win == 0 && startPermille 10000 period 0 win == 0)
  , ("view formula: the rule agrees with the formula: just before the next response (period + 2 x latency after the call that set it) the view stands iff the formula says so",
    -- a renew sent at 0 (latency 200) heldUntil 15000; the next sent at 3200 answers at 3400: just before it, now = 3399
    let s := apply fresh "me" .renewed 0 lease 4
    stands s "me" 3399 win && !stands s "me" 5000 win && stands s "me" 4999 && !stands s "me" 7001)
  , ("view formula: a shorter period raises the renews and does not change the requirement; a lease of 10 s or less is never enough for a 2 s window",
    renewsPerMinuteTenths 3000 200 == 187 && renewsPerMinuteTenths 5000 200 == 115
      && startPermille 10000 2000 100 win == 0)
  , ("view formula: the standby waits at most the lease after the crash", takeoverWorstMs lease == 15000)]

set_option maxRecDepth 4096 in
def results : List (String × Bool) :=
  extendResults ++ failClosedResults ++ standResults ++ faultResults ++ formulaResults

end FlareOperator.UnitTestsLeaseView

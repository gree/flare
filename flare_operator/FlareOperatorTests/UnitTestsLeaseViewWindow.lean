/-
  UnitTestsLeaseViewWindow.lean — the keeper's lease view is used ONLY inside a master-absent
  window, bound to the durable handover and the tenure; every other fence reads the lease
  (Issue flare-leaseview-window-only; reviewer conditions of 2026-12-16). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.LeaseView
import FlareOperator.K8s.Bridge
import FlareOperator.Operator.HandoverTick

namespace FlareOperator.UnitTestsLeaseViewWindow

open FlareOperator.LeaseView
open FlareOperator.LeaseKeeper

private def renewedU (s : State) (t e : Nat) (u : String) : State := apply s "me" .renewed t 15000 e u
private def entry : ScopeEntry := (1, 2, "demoting", "p1-a2-100")

-- ═══ rule 3: the scope is bound to the durable entry and the tenure ═══════
private def scopeResults : List (String × Bool) :=
  let v := renewedU {} 1000 4 "uid-1"
  let sc := bindScope none v "me" 1000 [entry]
  [("scope 1: a view with a tenure (epoch, Lease UID) and a durable window entry gives a scope of that tenure and entry",
    match sc with | some p => p.epoch == 4 && p.uid == "uid-1" && p.entries == [entry] | none => false)
  , ("scope 1: no durable window entry = no scope (the view stands for nothing)",
    (bindScope none v "me" 1000 []) == none && !scopeAllows (bindScope none v "me" 1000 []) v 1100)
  , ("scope 1: a view with no confirmed renew, no UID, another identity or a loss gives no scope",
    (bindScope none {} "me" 1000 [entry]) == none && (bindScope none (renewedU {} 1000 4 "") "me" 1000 [entry]) == none
      && (bindScope none v "you" 1000 [entry]) == none
      && (bindScope none (apply v "me" .otherHolder 2000 15000 4) "me" 2000 [entry]) == none)
  , ("scope 1: the scope allows the view only while bound, within its time and for the very tenure it was bound to",
    scopeAllows sc v 1100 && !scopeAllows sc v (1000 + scopeTtlMs + 1) && !scopeAllows none v 1100
      && !scopeAllows sc (renewedU {} 1000 5 "uid-1") 1100 && !scopeAllows sc (renewedU {} 1000 4 "uid-2") 1100)
  , ("scope 1: rebinding in the same tenure follows the durable entry (the phase moves on) and keeps the tenure",
    let e2 : ScopeEntry := (1, 2, "promoting", "p1-a2-100")
    match bindScope sc v "me" 3000 [e2] with
    | some p => p.entries == [e2] && p.epoch == 4 && p.uid == "uid-1" && p.untilMs == 3000 + scopeTtlMs
    | none => false)
  , ("scope 1: a scope never moves to another tenure (another epoch or another Lease object): no scope",
    bindScope sc (renewedU {} 1000 5 "uid-1") "me" 2000 [entry] == none
      && bindScope sc (renewedU {} 1000 4 "uid-2") "me" 2000 [entry] == none)
  , ("scope 1: a view that stands (time left) is not enough without the scope: the scope is what lets it answer",
    stands v "me" 1100 && !scopeAllows none v 1100)]

-- ═══ rule 2: invalidation at once ═════════════════════════════════════════
private def invalidateResults : List (String × Bool) :=
  let v := renewedU {} 1000 4 "uid-1"
  let sc := bindScope none v "me" 1000 [entry]
  [("invalidate 1: a renew answered 404 (the Lease is gone) is a loss at once; the scope no longer lets it stand",
    let t := loseObject v "gone"
    t.lost.isSome && t.heldUntilMs == none && !stands t "me" 1100 && !scopeAllows sc t 1100)
  , ("invalidate 1: a loss stays: a later renew of a Lease with the same holder and epoch does not revive the view",
    let t := loseObject v "gone"
    !stands (renewedU t 5000 4 "uid-1") "me" 5100 && !stands (renewedU t 5000 4 "uid-2") "me" 5100)
  , ("invalidate 1: a Lease with another UID than the one the view stands on is another object (a re-created Lease): the old tenure neither renews nor adopts it",
    foreignObject v "uid-2" && !foreignObject v "uid-1" && !foreignObject v "" && !foreignObject {} "uid-2"
      && (let t := renewedU v 5000 4 "uid-2"; t.lost.isSome && !stands t "me" 5100))
  , ("invalidate 1: a view that stands on nothing yet has nothing to lose (the first renew is not a loss)",
    (loseObject {} "gone").lost.isNone)
  , ("invalidate 1: a conflict (409), a failed or an unknown renew drops the proof at once, and the scope no longer lets it stand",
    let t := dropProof v
    let u := apply v "me" .failed 2000 15000 4
    t.heldUntilMs == none && u.heldUntilMs == none && !stands t "me" 1100 && !stands u "me" 2100
      && stands v "me" 1100)
  , ("invalidate 1: a UID / holder / epoch mismatch is a loss",
    (apply v "me" .otherHolder 2000 15000 4).lost.isSome && (apply v "me" .epochChanged 2000 15000 5).lost.isSome
      && (renewedU v 2000 4 "uid-9").lost.isSome)
  , ("invalidate 1: after a loss the view no longer proves the epoch / UID to a status write",
    standingProof (loseObject v "gone") "me" 1100 == none)]

-- ═══ rule 1: outside the window the fence reads the lease (IO) ════════════
/-- Phase rebind (Issue flare-scope-rebind-on-phase): window fences of a working copy that is ahead
    of its durable entry. -/
private def phaseRebindIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  -- the tick's working copy moves on before the next status write (E2E hc-load 49791691053: the
  -- continuation prepare named `preparing` while the scope and the ledger said `demoting`, and read
  -- the lease twice inside the window): a fence of the SAME handover that has only advanced from its
  -- durable entry names that entry; a stale copy, or another handover, still reads the lease
  let dEntry : FlareOperator.Handover.Entry :=
    { partition := 1, oldMaster := "a", successor := "b", attempt := 2, phase := .demoting, demotedMs := 100 }
  let savedDurable ← FlareOperator.handoverDurableRef.get
  FlareOperator.handoverDurableRef.set { entries := [dEntry] }
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.unbindWindow
  FlareOperator.hoBindWindow "me" [dEntry]
  let ahead ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (← FlareOperator.hoCaller { dEntry with phase := .preparing })
  let aheadEp ← FlareOperator.K8s.Bridge.leaseViewEpoch "me" (← FlareOperator.hoCaller { dEntry with phase := .draining })
  r := r ++ [("phase rebind: a working copy that moved forward from its durable entry in this tick (demoting -> draining -> preparing) is covered by the scope of that entry: no API call (the lease does not exist here: a call would fail)",
              (match ahead with | .ok true => true | _ => false) && aheadEp == some 4)]
  let otherAttempt2 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (← FlareOperator.hoCaller { dEntry with phase := .preparing, attempt := 3 })
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.hoBindWindow "me" [dEntry]
  let otherMs ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (← FlareOperator.hoCaller { dEntry with phase := .preparing, demotedMs := 200 })
  r := r ++ [("phase rebind: a working copy of another handover (attempt, handover id) is not covered: it reads the lease",
              (match otherAttempt2 with | .error _ => true | _ => false) && (match otherMs with | .error _ => true | _ => false))]
  -- a copy BEHIND its durable entry (the ledger says promoting, the caller committingReplicas)
  let pEntry : FlareOperator.Handover.Entry := { dEntry with phase := .promoting }
  FlareOperator.handoverDurableRef.set { entries := [pEntry] }
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.hoBindWindow "me" [pEntry]
  let behind ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (← FlareOperator.hoCaller { dEntry with phase := .committingReplicas })
  r := r ++ [("phase rebind: a stale copy behind its durable entry is not covered: it reads the lease",
              (match behind with | .error _ => true | _ => false))]
  -- the caller's own entry still counts when the scope covers it (the scope ahead of the ledger)
  FlareOperator.handoverDurableRef.set { entries := [{ dEntry with phase := .committingReplicas }] }
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.hoBindWindow "me" [pEntry]
  let own2 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (← FlareOperator.hoCaller pEntry)
  r := r ++ [("phase rebind: a caller the scope covers as it is keeps the view (nothing narrower than before)",
              (match own2 with | .ok true => true | _ => false))]
  FlareOperator.handoverDurableRef.set savedDurable
  FlareOperator.K8s.Bridge.leaseViewRef.set {}
  FlareOperator.K8s.Bridge.unbindWindow
  return r

def resultsIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  let now ← IO.monoMsNow
  let v := renewedU {} now 4 "uid-1"
  FlareOperator.K8s.Bridge.leaseViewRef.set v
  FlareOperator.K8s.Bridge.unbindWindow
  -- the ordinary pass's pre-send fence: a standing view does NOT answer; the lease is read (no cluster
  -- here: the read fails) and the pass fails closed
  let h ← FlareOperator.K8s.Bridge.holdLeaseNow "no-such-lease" "no-ns" "me"
  r := r ++ [("outside 1: the ordinary fence does not answer from a standing view: it reads the lease, and an unreadable lease is an error (no send)",
              match h with | .error _ => true | _ => false)]
  let f ← FlareOperator.K8s.Bridge.leaseFenceNow "no-such-lease" "no-ns" "me"
  r := r ++ [("outside 1: with no window scope the shared fence reads the lease too (no view)",
              match f with | .error _ => true | _ => false)]
  r := r ++ [("outside 1: the view gives the epoch, the proof and the CAS proof to nobody outside a window",
              (← FlareOperator.K8s.Bridge.leaseViewEpoch "me" [entry]) == none && (← FlareOperator.K8s.Bridge.leaseViewProof "me" [entry]) == none
                && (← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" [entry] none) == none && !(← FlareOperator.K8s.Bridge.leaseViewCasKept "me" [entry] (4, "uid-1")))]
  -- (the reads above failed, which dropped the proof, as they must: prove the view again)
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  -- inside the window scope: the window's own fence answers from the view, the ordinary one still reads
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let inW ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [entry]
  r := r ++ [("inside 1: the window's fence answers from the view with no API call", match inW with | .ok true => true | _ => false)]
  let ord ← FlareOperator.K8s.Bridge.holdLeaseNow "no-such-lease" "no-ns" "me"
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  r := r ++ [("inside 1: even while a window is bound the ordinary fence (holdLeaseNow) reads the lease",
              match ord with | .error _ => true | _ => false)]
  r := r ++ [("inside 1: the epoch and the CAS proof come from the view inside the scope",
              (← FlareOperator.K8s.Bridge.leaseViewEpoch "me" [entry]) == some 4 && (← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" [entry] none) == some (4, "uid-1"))]
  -- leaving the window: it stands for nothing again
  FlareOperator.K8s.Bridge.unbindWindow
  r := r ++ [("inside 1: leaving the window (unbind) ends it at once", !(← FlareOperator.K8s.Bridge.leaseViewStands "me" [entry]))]
  -- a delete / takeover DURING the window: the view is lost at once; the window's fence reads the lease
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  FlareOperator.K8s.Bridge.leaseViewRef.modify fun s => loseObject s "the Lease object is gone (NotFound)"
  let afterDelete ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [entry]
  r := r ++ [("window fault: after the Lease is deleted during the window the fence no longer answers from the view (it reads: no CAS, no V1, no V2 on a view)",
              (match afterDelete with | .ok true => false | _ => true) && !(← FlareOperator.K8s.Bridge.leaseViewStands "me" [entry])
                && (← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" [entry] none) == none)]
  FlareOperator.K8s.Bridge.leaseViewRef.set v
  FlareOperator.K8s.Bridge.unbindWindow
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  FlareOperator.K8s.Bridge.leaseViewRef.modify fun s => apply s "me" .otherHolder now 15000 4
  let afterTake ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [entry]
  r := r ++ [("window fault: after another identity took the Lease during the window the view is lost and gives no epoch to the old map",
              (match afterTake with | .ok true => false | _ => true) && (← FlareOperator.K8s.Bridge.leaseViewEpoch "me" [entry]) == none)]
  -- the window opens: the scope is bound from the durable entries the status write has just made
  -- persisted (`hoScopeEntries`), not at the next loop step; V1 publish, status writes and V2
  -- publish (the shared fence, the CAS proof before and after) then take the view and call no API
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.unbindWindow
  let openEntry : FlareOperator.Handover.Entry :=
    { partition := 1, oldMaster := "a", successor := "b", attempt := 2, phase := .demoting }
  let closedEntry : FlareOperator.Handover.Entry := { openEntry with partition := 2, phase := .done }
  let se := FlareOperator.hoScopeEntries [openEntry, closedEntry]
  r := r ++ [("window open 1: the scope names the durable entries that are not closed (partition, attempt, phase)",
              se.length == 1 && se.all fun (p, a, ph, _) => p == 1 && a == 2 && ph == "demoting")]
  let before0 ← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" se none
  r := r ++ [("window open 1: with no scope bound the status write's proof is not the view's", before0 == none)]
  FlareOperator.K8s.Bridge.bindWindow "me" se
  let v1 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" se
  let st ← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" se none
  let kept ← FlareOperator.K8s.Bridge.leaseViewCasKept "me" se (4, "uid-1")
  let v2 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" se
  r := r ++ [("window open 1: right after the window's entry is bound the V1 publish, the status writes (before and after the CAS) and the V2 publish take the view and call no API (the lease does not exist here: a call would fail)",
              (match v1 with | .ok true => true | _ => false) && st == some (4, "uid-1") && kept
                && (match v2 with | .ok true => true | _ => false))]
  FlareOperator.K8s.Bridge.unbindWindow
  let o1 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" se
  r := r ++ [("window open 1: the same fences outside a scope read the lease (no view): an unreadable lease is an error",
              (match o1 with | .error _ => true | _ => false))]
  -- the order of the real window (E2E history-continuation-handover-load, continuation on and the
  -- window sequence OFF): entry persisted (`demoting`) -> prewarm fence -> V1 publish -> status
  -- writes -> V2 publish, each through the real functions; the binding does not depend on the
  -- window sequence. A `requested` entry is not in a window; after the window a fresh read.
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.unbindWindow
  let reqEntry : FlareOperator.Handover.Entry := { openEntry with phase := .requested }
  FlareOperator.hoBindWindow "me" [reqEntry]
  let preReq ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (FlareOperator.hoScopeEntries [reqEntry])
  r := r ++ [("replay: before the entry that opens the window is demoting (requested) the fence reads the lease",
              (match preReq with | .error _ => true | _ => false))]
  -- (the read above failed and dropped the proof, as it should: the keeper proves it again)
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.hoBindWindow "me" [openEntry]                       -- the demoting entry is persisted
  let pw ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (FlareOperator.hoScopeEntries [openEntry])          -- prewarm fence
  let pv1 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (FlareOperator.hoScopeEntries [openEntry])         -- V1 publish
  let w1 ← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" (FlareOperator.hoScopeEntries [openEntry]) none                          -- status write
  let w1k ← FlareOperator.K8s.Bridge.leaseViewCasKept "me" (FlareOperator.hoScopeEntries [openEntry]) (4, "uid-1")
  FlareOperator.hoBindWindow "me" [{ openEntry with phase := .committingReplicas }]       -- next entry persisted
  let w2 ← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" (FlareOperator.hoScopeEntries [{ openEntry with phase := .committingReplicas }]) none
  let pv2 ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (FlareOperator.hoScopeEntries [{ openEntry with phase := .committingReplicas }])         -- V2 publish
  r := r ++ [("replay: persisted entry -> prewarm fence -> V1 publish -> status writes -> V2 publish all stand on the view with no API call (the lease does not exist here: a call would fail)",
              (match pw with | .ok true => true | _ => false) && (match pv1 with | .ok true => true | _ => false)
                && w1 == some (4, "uid-1") && w1k && w2 == some (4, "uid-1")
                && (match pv2 with | .ok true => true | _ => false))]
  FlareOperator.hoBindWindow "me" [{ openEntry with phase := .done }]                     -- the window closes
  let after ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" (FlareOperator.hoScopeEntries [{ openEntry with phase := .done }])
  r := r ++ [("replay: after the window (entry closed) the fence reads the lease again",
              (match after with | .error _ => true | _ => false) && !(← FlareOperator.K8s.Bridge.windowScopeBound))]
  -- P1 regression (reviewer, PR 252): the general fence is ALWAYS a fresh read; a window that is
  -- active and bound does not let another call path (persistHistory, a pass's send) take the view;
  -- the window's capability is for the caller's own handover (id, attempt, phase) only
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.unbindWindow
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  FlareOperator.WindowApiLog.openWindow
  let gen1 ← FlareOperator.K8s.Bridge.leaseFenceNow "no-such-lease" "no-ns" "me"
  let gen2 ← FlareOperator.K8s.Bridge.leaseFenceNow "no-such-lease" "no-ns" "me" 100
  r := r ++ [("P1 regression: while a window is active and bound, the general fence (persistHistory, a pass's send) does a fresh read: an unreadable lease is an error, never the view's answer",
              (match gen1 with | .error _ => true | _ => false) && (match gen2 with | .error _ => true | _ => false))]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let own ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [entry]
  r := r ++ [("P1 regression: the window's own capability, for the handover the scope is bound to, answers from the view", match own with | .ok true => true | _ => false)]
  let otherPart ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [(2, 2, "demoting", "p1-a2-100")]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let otherAttempt ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [(1, 3, "demoting", "p1-a2-100")]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let otherPhase ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [(1, 2, "promoting", "p1-a2-100")]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let otherHid ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" [(1, 2, "demoting", "p1-a2-999")]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  let noCaller ← FlareOperator.K8s.Bridge.leaseFenceWindow "no-such-lease" "no-ns" "me" []
  let isErr := fun (x : Except String Bool) => match x with | .error _ => true | _ => false
  r := r ++ [("P1 regression: a caller of another partition, attempt, phase or handover id, or one that names no handover, gets no view: it reads the lease",
              isErr otherPart && isErr otherAttempt && isErr otherPhase && isErr otherHid && isErr noCaller)]
  FlareOperator.K8s.Bridge.leaseViewRef.set (renewedU {} (← IO.monoMsNow) 4 "uid-1")
  FlareOperator.K8s.Bridge.bindWindow "me" [entry]
  r := r ++ [("P1 regression: the view's epoch and CAS proof are given only to the scope's handover",
              (← FlareOperator.K8s.Bridge.leaseViewEpoch "me" [(1, 2, "promoting", "p1-a2-100")]) == none
                && (← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" [(7, 2, "demoting", "x")] none) == none
                && (← FlareOperator.K8s.Bridge.leaseViewCasBefore "me" [entry] none) == some (4, "uid-1"))]
  r := r ++ (← phaseRebindIO)
  FlareOperator.WindowApiLog.windowApiRef.set none
  FlareOperator.K8s.Bridge.leaseViewRef.set {}
  FlareOperator.K8s.Bridge.unbindWindow
  return r

-- ═══ the phase order a working copy may be ahead of its durable entry by ═══
private def phaseResults : List (String × Bool) :=
  let adv := FlareOperator.hoPhaseAdvancesFrom
  [("phase rebind: forward from the durable phase (same phase included) counts",
    adv .demoting .demoting && adv .demoting .draining && adv .demoting .preparing && adv .draining .promoting
      && adv .preparing .committingReplicas && adv .committingReplicas .promoting
      && adv .preparing .rollingBack && adv .committingReplicas .rollingBack)
  , ("phase rebind: backward, out of a rollback, or a closed / requested phase does not",
    !adv .promoting .committingReplicas && !adv .preparing .demoting && !adv .rollingBack .promoting
      && !adv .promoting .rollingBack && !adv .requested .demoting && !adv .demoting .done
      && !adv .done .done && !adv .aborted .aborted && !adv .requested .requested)
  , ("fast loop: the serial renew is due 2 s after the last one, unless the keeper's view stands for the window's handovers",
    FlareOperator.hoFastRenewDue 3000 1000 false && !FlareOperator.hoFastRenewDue 2999 1000 false
      && !FlareOperator.hoFastRenewDue 3000 1000 true && !FlareOperator.hoFastRenewDue 9000 1000 true)]

def results : List (String × Bool) := scopeResults ++ invalidateResults ++ phaseResults

end FlareOperator.UnitTestsLeaseViewWindow

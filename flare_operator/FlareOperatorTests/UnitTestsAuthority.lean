/-
  UnitTestsAuthority.lean — authoritative history and its 2.9 transitions: a part of the checks of UnitTests.lean,
  split out by area so that no single module compiles to a huge C file.
  Called from UnitTests.run, in the order it reports them.
-/
import Lean.Data.Json
import FlareOperator.Migration.Provision
import FlareOperator.Migration.Types
import FlareOperator.Server.TopologyBroadcast
import FlareOperator.Server.PublicationGate
import FlareOperator.StateMachine.TopologyObservation
import FlareOperator.Metrics.Prometheus
import FlareOperator.StateMachine.ReplicaRepair
import FlareOperator.StateMachine.SyncEvidence
import FlareOperator.StateMachine.StatsObservation
import FlareOperator.StateMachine.FollowEvidence
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.NodeMapRecovery
import FlareOperator.K8s.Bridge
import FlareOperator.E2E.TraceMatch
import FlareOperator.E2E.WithheldRetry
import FlareOperator.E2E.Helpers
import FlareOperator.Flare.Protocol
import FlareOperator.E2E.PromotionTimeline
import FlareOperator.E2E.AuthorityTimeline
import FlareOperator.StateMachine.SourceEligibility
import FlareOperator.StateMachine.RebuildConcurrency
import FlareOperator.StateMachine.RedundantCopy
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.AuthoritativeHistory
import FlareOperator.StateMachine.CopyDiscardApproval
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperatorTests.UnitTestsCommon

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

open FlareOperator.AuthoritativeHistory in
def checkAuthoritativeHistory (ctx : Ctx) : IO Unit := do
  let bM : Binding := ⟨"uid-m", "boot-m", "u1:3"⟩
  let bS : Binding := ⟨"uid-s", "boot-s", "u2:1"⟩
  let h2 : Hist := ⟨"M", "2:e"⟩
  let rec0 : Record := { gen := 3, hist := h2, holder := "m", binding := bM, since := "t0", reason := "promotion" }
  let st : Store := { clusterUid := "cu", parts := [(0, .known rec0 none)] }
  let modern := fun (b : Binding) (h : Hist) (empty : Bool) => Seen.modern b h true empty [] ""
  -- (1) establishing a record
  let fresh : Store := { clusterUid := "cu", origin := "first-build" }
  let absent := load "cu" 1 (some none) true
  let cs := [("m", modern bM h2 false), ("s", modern bS h2 false)]
  check ctx "history (1): first build only in a store CREATED as a first build; an absent record with a node map only with the migration approval"
    ((match establish fresh 0 (some "m") cs false "t" with | (_, .recorded 0 r _) => r.reason == "first-build" | _ => false)
      && (establish absent 0 (some "m") cs false "t").2 == .none
      && (match establish absent 0 (some "m") cs true "t" with | (_, .recorded 0 r _) => r.reason == "adopted" | _ => false))
  -- 41579664848: a first build's master read before its flared applied the
  -- role (epoch reason "new") is not recorded; its promotion epoch is
  let csNew := [("m", Seen.modern bM ⟨"M", "1:e"⟩ true true [] "new"), ("s", modern bS ⟨"S", "1:f"⟩ true)]
  let csPromoted := [("m", Seen.modern bM h2 true true [] "promotion"), ("s", modern bS ⟨"S", "1:f"⟩ true)]
  check ctx "history (1): a first build's master still on its copy's initial epoch (reason new) is held, not recorded; after its promotion advanced the epoch the record takes that history; an adoption (a record absent with a node map) is not affected"
    ((match establish fresh 0 (some "m") csNew false "t" with | (s', .held 0 _) => s'.part 0 == none | _ => false)
      && (match establish fresh 0 (some "m") csPromoted false "t" with | (_, .recorded 0 r _) => r.hist == h2 && r.reason == "first-build" | _ => false)
      && (match establish absent 0 (some "m") csNew true "t" with | (_, .recorded 0 r _) => r.reason == "adopted" | _ => false))
  -- 41211110343: the first master restarted before its record and came back a replica
  let pb := fun (u : String) => ({ podUid := some u, bootId := some s!"boot-{u}", copyId := some s!"copy-{u}" } : PromotionEvidence.Binding)
  let empties : List (String × PromotionEvidence.Class × PromotionEvidence.Binding) :=
    [("a", .empty, pb "ua"), ("b", .empty, pb "ub")]
  let intentSt : Store := { fresh with intents := [{ id := "i", partition := 0, kind := "promotion", target := "a", binding := bM, fromGen := 0, fromHist := h2, expectedVersion := 1 }] }
  check ctx "history (1): a first build's partition with no record and no intent whose every copy reads empty, in this pass and again at the commit, is seated as a first build's; a record, an intent, an absent (not first-build) store, a copy that is not empty or has no reading keeps it guarded"
    (firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties empties
      && firstBuildUnrecordedEmptyCandidate fresh 0 ["a", "b"] empties
      && !firstBuildUnrecordedEmpty st 0 ["a", "b"] empties empties
      && !firstBuildUnrecordedEmpty intentSt 0 ["a", "b"] empties empties
      && !firstBuildUnrecordedEmpty absent 0 ["a", "b"] empties empties
      && !firstBuildUnrecordedEmptyCandidate absent 0 ["a", "b"] empties
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] [("a", .empty, pb "ua"), ("b", .eligible, pb "ub")] empties
      && !firstBuildUnrecordedEmptyCandidate fresh 0 ["a", "b"] [("a", .empty, pb "ua"), ("b", .eligible, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] [("a", .empty, pb "ua")] empties
      && !firstBuildUnrecordedEmpty fresh 0 [] empties empties
      && firstBuildUnrecordedEmpty fresh 1 ["a"] empties empties)
  -- review of 89cf9d9: the pass evidence may be stale at the commit
  check ctx "history (1): the first build exception is refused when a copy's pod UID, boot id or copy id changed between the pass reading and the commit read, the commit read is not empty or unreadable, or a binding is incomplete"
    (!firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("a", .empty, { pb "ua" with podUid := some "ua2" }), ("b", .empty, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("a", .empty, { pb "ua" with bootId := some "boot-new" }), ("b", .empty, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("a", .empty, pb "ua"), ("b", .empty, { pb "ub" with copyId := some "copy-new" })]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("a", .eligible, pb "ua"), ("b", .empty, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("a", .unknown "stats unreadable", { podUid := none, bootId := none, copyId := none }), ("b", .empty, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a", "b"] empties [("b", .empty, pb "ub")]
      && !firstBuildUnrecordedEmpty fresh 0 ["a"] [("a", .empty, { pb "ua" with copyId := none })] [("a", .empty, { pb "ua" with copyId := none })])
  check ctx "history (1): a corrupt, foreign or unreadable record is NEVER adopted, approved or not, and never written back"
    ((establish (load "cu" 1 (some (some "garbage")) false) 0 (some "m") cs true "t").2 == .none
      && (establish (load "cu" 1 (some (some (serialize { st with clusterUid := "other" }))) false) 0 (some "m") cs true "t").2 == .none
      && (establish (load "cu" 1 none false) 0 (some "m") cs true "t").2 == .none
      && !writable (load "cu" 1 (some (some "garbage")) false) && !writable (load "cu" 1 none false) && writable absent)
  check ctx "history (1): an UNREADABLE copy is never treated as empty: no adoption until every copy is observed; an empty master while another copy has data or cannot be read is not adopted"
    ((match establish fresh 0 (some "m") [("m", modern bM h2 false), ("s", .unreadable)] false "t" with | (_, .held 0 _) => true | _ => false)
      && (match establish fresh 0 (some "m") [("m", modern bM h2 true), ("s", modern bS h2 false)] false "t" with | (_, .held 0 _) => true | _ => false)
      && othersHaveData [("m", modern bM h2 true), ("s", .unreadable)] "m")
  -- (4) capability
  check ctx "history (4): UNTRACKED only when every copy was observed completely and none is modern; one legacy copy beside a modern one does not untrack; a known partition is never downgraded"
    ((match establish fresh 0 (some "m") [("m", .legacy), ("s", .legacy)] false "t" with | (s', .untracked 0 _) => !s'.tracked 0 | _ => false)
      && (match establish fresh 0 (some "m") [("m", .legacy), ("s", .unreadable)] false "t" with | (s', .held 0 _) => s'.tracked 0 | _ => false)
      && (match establish fresh 0 (some "m") [("m", modern bM h2 false), ("s", .legacy)] false "t" with | (s', .recorded 0 _ _) => s'.tracked 0 | _ => false)
      && (establish st 0 (some "m") [("m", .legacy), ("s", .legacy)] true "t").1 == st)
  check ctx "history (4): an APPROVED untracked partition becomes tracked once EVERY copy is modern; a mix, or no approval, stays untracked"
    (let un : Store := { clusterUid := "cu", parts := [(0, .untracked "rc56")] }
     (match establish un 0 (some "m") cs true "t" with | (s', .recorded 0 r _) => s'.tracked 0 && r.reason == "adopted" | _ => false)
       && (establish un 0 (some "m") [("m", modern bM h2 false), ("s", .legacy)] true "t").1 == un
       && (establish un 0 (some "m") cs false "t").1 == un)
  -- (3) bulk
  let bM2 : Binding := ⟨"uid-m", "boot-m", "u1:4"⟩
  let bM3 : Binding := ⟨"uid-m", "boot-m", "u1:5"⟩
  let h3 : Hist := ⟨"M", "3:bulk"⟩
  check ctx "history (3): bulk is adopted only through flared's persisted chain recorded-copy -> current copy, ending at its epoch with reason bulk"
    ((match bulk st 0 "m" (Seen.modern bM2 h3 true false [⟨"u1:3", "u1:4", "3:bulk"⟩] "bulk") "t" with
      | (s', .recorded 0 r _) => r.gen == 4 && r.binding.copyId == "u1:4" && s'.recorded 0 == some h3 | _ => false)
      && (match bulk st 0 "m" (Seen.modern bM3 ⟨"M", "4:b2"⟩ true false [⟨"u1:3", "u1:4", "3:bulk"⟩, ⟨"u1:4", "u1:5", "4:b2"⟩] "bulk") "t" with
          | (_, .recorded 0 r _) => r.binding.copyId == "u1:5" | _ => false))
  -- (3b) seed
  let bSd : Binding := ⟨"uid-m", "boot-m", "w9:1"⟩
  let hSeed : Hist := ⟨"M", "7:src"⟩
  let seedChain : List Link := [⟨"u1:3", "w9:1", "7:src"⟩]
  check ctx "history (seed): the recorded holder's copy replaced by a seed is followed through the chain recorded-copy -> current copy (reason seed, healthy): gen+1, reason seed"
    (match seed st 0 "m" (Seen.modern bSd hSeed true false seedChain "seed") "t" with
      | (s', .recorded 0 r _) => r.gen == 4 && r.reason == "seed" && r.binding.copyId == "w9:1" && s'.recorded 0 == some hSeed | _ => false)
  check ctx "history (seed): a push whose tail failed (copy discarded, an empty copy took its place) and was then repeated is followed through recorded -> empty -> seeded; without the carried link the walk is not provable"
    ((match seed st 0 "m" (Seen.modern bSd hSeed true false [⟨"u1:3", "e0:1", "9:reset"⟩, ⟨"e0:1", "w9:1", "7:src"⟩] "seed") "t" with
      | (_, .recorded 0 r _) => r.reason == "seed" && r.binding.copyId == "w9:1" | _ => false)
      && (seed st 0 "m" (Seen.modern bSd hSeed true false [⟨"e0:1", "w9:1", "7:src"⟩] "seed") "t").1 == st)
  check ctx "history (seed): a node that is not the recorded holder, a chain that does not reach the current copy, or no chain changes nothing"
    ((seed st 0 "s" (Seen.modern bSd hSeed true false seedChain "seed") "t").1 == st
      && (seed st 0 "m" (Seen.modern bSd hSeed true false [⟨"u9:3", "w9:1", "7:src"⟩] "seed") "t").1 == st
      && (seed st 0 "m" (Seen.modern bSd hSeed true false [] "seed") "t").1 == st)
  check ctx "history (seed): an epoch reason other than seed, a chain ending at another epoch, or an unhealthy copy changes nothing"
    ((seed st 0 "m" (Seen.modern bSd hSeed true false seedChain "inherited") "t").1 == st
      && (seed st 0 "m" (Seen.modern bSd hSeed true false seedChain "bulk") "t").1 == st
      && (seed st 0 "m" (Seen.modern bSd ⟨"M", "8:other"⟩ true false seedChain "seed") "t").1 == st
      && (seed st 0 "m" (Seen.modern bSd hSeed false false seedChain "seed") "t").1 == st)
  check ctx "history (3): the same uuid with N+1 WITHOUT a chain, a gap in the chain (two flushes, one link missing), or a chain not ending at the epoch / reason bulk = a HOLD beside the RETAINED record, never adopted"
    ((match bulk st 0 "m" (Seen.modern bM2 h3 true false [] "bulk") "t" with | (s', .held 0 _) => s'.recorded 0 == some h2 && (s'.held 0).isSome | _ => false)
      && (match bulk st 0 "m" (Seen.modern bM3 ⟨"M", "4:b2"⟩ true false [⟨"u1:4", "u1:5", "4:b2"⟩] "bulk") "t" with | (_, .held 0 _) => true | _ => false)
      && (match bulk st 0 "m" (Seen.modern bM2 h3 true false [⟨"u1:3", "u1:4", "3:bulk"⟩] "promotion") "t" with | (_, .held 0 _) => true | _ => false))
  check ctx "history (3): the ex-master back with an EMPTY DB (new boot / copy, another history) is no bulk of the holder: nothing changes"
    ((bulk st 0 "m" (Seen.modern ⟨"uid-m2", "boot-m2", "u9:1"⟩ ⟨"M2", "5:fresh"⟩ true true [] "new") "t").1 == st)
  -- (5) intents
  let i : Intent := { id := "t-11", partition := 0, kind := "promotion", target := "s", binding := bS, fromGen := 3, fromHist := h2, expectedVersion := 11 }
  let some withI := beginIntent st i | check ctx "history (5): beginIntent on a known partition" false
  check ctx "history (5): a second intent while one is pending, or an intent on an unknown partition, is REFUSED"
    ((beginIntent withI { i with id := "t-12", target := "m" }).isNone && (beginIntent absent i).isNone)
  check ctx "history (5): resolved ONLY when the PERSISTED map carries the intent id: the target master there, same binding, healthy, a new history"
    (match resolveIntent withI i 12 ["t-11"] true (modern bS ⟨"M", "4:promo"⟩ false) "t" with
     | (s', .recorded 0 r _) => r.gen == 4 && r.holder == "s" && s'.intentFor 0 == none | _ => false)
  check ctx "history (5): a later map WITHOUT the id (another update after an uncommitted intent) never completes it: dropped once the expected version is reached, waited for before"
    ((match resolveIntent withI i 12 ["t-10"] true (modern bS ⟨"M", "4:promo"⟩ false) "t" with | (s', .intentDropped 0 _) => s'.recorded 0 == some h2 | _ => false)
      && (resolveIntent withI i 10 [] true (modern bS h2 false) "t").2 == .none)
  check ctx "history (5): carried, but the target is not master there, changed binding, or unhealthy = a HOLD persisted beside the retained record: rebuilds and new intents refused (not only a log)"
    ((match resolveIntent withI i 12 ["t-11"] false (modern bS ⟨"M", "4:p"⟩ false) "t" with | (s', .held 0 _) => s'.recorded 0 == some h2 && (s'.held 0).isSome && (rebuildAllowed s' 0 "m" (modern bM h2 false) (modern bS h2 false)).1 == false && (beginIntent s' i).isNone | _ => false)
      && (match resolveIntent withI i 12 ["t-11"] true (modern ⟨"uid-s", "boot-s2", "u2:1"⟩ ⟨"M", "4:p"⟩ false) "t" with | (_, .held 0 _) => true | _ => false)
      && (match resolveIntent withI i 12 ["t-11"] true (Seen.modern bS ⟨"M", "4:p"⟩ false false [] "") "t" with | (_, .held 0 _) => true | _ => false))
  check ctx "history (5): a handover V2 committed by a version advance (retry, or resumed after an operator restart whose map came from the ConfigMap without the id) carries the intent id: the persisted map resolves the intent instead of dropping it (full matrix 49689041819, hc-load-wapi)"
    (let restored := ["t-1", "t-2"]
     let carried := carryIntentIds restored ["t-11"] ["t-11"]
     carried.contains "t-11" && carried.contains "t-2"
      && carryIntentIds carried ["t-11"] ["t-11"] == carried
      && (match resolveIntent withI i 12 carried true (modern bS ⟨"M", "4:promo"⟩ false) "t" with
          | (_, .recorded 0 r _) => r.holder == "s" | _ => false)
      && (match resolveIntent withI i 12 restored true (modern bS ⟨"M", "4:promo"⟩ false) "t" with
          | (_, .intentDropped 0 _) => true | _ => false))
  -- (2) rebuild source, fresh reads
  check ctx "history (2): a rebuild copies only from the RECORD's holder (its COPY — a restarted process with the same copy is fine, another copy is not — its history, healthy); never while an intent is pending; an empty source only as the recorded copy (CI 37834294217)"
    ((rebuildAllowed st 0 "m" (modern bM h2 false) (modern bS h2 false)).1
      && (rebuildAllowed st 0 "m" (modern ⟨"uid-m", "boot-m2", "u1:3"⟩ h2 false) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (modern ⟨"uid-m", "boot-m2", "u9:1"⟩ h2 false) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (modern bM ⟨"M2", "5:fresh"⟩ false) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (Seen.modern bM h2 false false [] "") (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" .unreadable (modern bS h2 false)).1
      && !(rebuildAllowed withI 0 "s" (modern bS h2 false) (modern bM h2 false)).1
      && (rebuildAllowed st 0 "m" (modern bM h2 true) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (modern bM2 h2 true) (modern bS h2 false)).1
      && (rebuildAllowed st 0 "m" (modern bM h2 true) (modern bS h2 true)).1
      && !(rebuildAllowed absent 0 "m" (modern bM h2 false) (modern bS h2 false)).1
      && (rebuildAllowed { clusterUid := "cu", parts := [(0, .untracked "tch")] } 0 "m" .legacy .legacy).1)
  -- the four paired cases (review 2026-10-09)
  let hold1 := bulk st 0 "m" (Seen.modern bM2 h2 true false [] "bulk") "t"
  check ctx "history pair A: a bulk seen PART-WAY (copy N+1, no receipt yet) keeps the record and holds; the receipt arriving on a later pass adopts it and LIFTS the hold"
    ((hold1.1.recorded 0 == some h2 && (hold1.1.held 0).isSome && !(rebuildAllowed hold1.1 0 "m" (modern bM h2 false) (modern bS h2 false)).1)
      && (match bulk hold1.1 0 "m" (Seen.modern bM2 h3 true false [⟨"u1:3", "u1:4", "3:bulk"⟩] "bulk") "t" with
          | (s', .recorded 0 r _) => r.gen == 4 && s'.held 0 == none | _ => false))
  check ctx "history pair B: a bulk that CRASHED part-way and restarted (new boot, copy N+1, the old epoch, no receipt) stays held with the record retained — never adopted, never forgotten"
    (let crashed := Seen.modern ⟨"uid-m", "boot-m2", "u1:4"⟩ h2 true false [] "promotion"
     let (s', c) := bulk st 0 "m" crashed "t"
     s'.recorded 0 == some h2 && (s'.held 0).isSome && (match c with | .held 0 _ => true | _ => false)
       && (rebind s' 0 "m" crashed).1 == s')
  check ctx "history pair C: a NORMAL restart (same copy id and history, new boot / pod UID, healthy) re-binds the holder; rebuilds from it are allowed again"
    (let restarted := modern ⟨"uid-m9", "boot-m9", "u1:3"⟩ h2 false
     match rebind st 0 "m" restarted with
     | (s', .recorded 0 r _) => r.binding.bootId == "boot-m9" && r.gen == 3 && (rebuildAllowed s' 0 "m" restarted (modern bS h2 false)).1
     | _ => false)
  check ctx "history pair D: an EMPTY DB under the same name (another copy id and history) never re-binds and is no bulk: the record stays, rebuilds from it are refused"
    (let emptyNew := modern ⟨"uid-m9", "boot-m9", "u9:1"⟩ ⟨"M9", "7:new"⟩ true
     (rebind st 0 "m" emptyNew).1 == st && (bulk st 0 "m" emptyNew "t").1 == st
       && !(rebuildAllowed st 0 "m" emptyNew (modern bS h2 false)).1)
  -- 44459609204 node-ops-apiserver-outage A3: the master's flared restarted
  -- under an unchanged map and advanced its epoch (new tenure, no intent)
  let h3p : Hist := ⟨"M", "3:p"⟩
  let resumed := Seen.modern ⟨"uid-m", "boot-m9", "u1:3"⟩ h3p true false [] "promotion"
  check ctx "history resumed master: the holder's SAME copy, still the map's master, on a newer epoch with reason promotion (new boot or not) is the next generation; rebuilds from it are allowed again"
    ((match resumedMaster st 0 "m" (some "m") resumed "t" with
      | (s', .recorded 0 r _) => r.gen == 4 && r.hist == h3p && r.binding.bootId == "boot-m9" && r.reason == "promotion"
          && (rebuildAllowed s' 0 "m" resumed (modern bS h2 false)).1
      | _ => false)
      && !(rebuildAllowed st 0 "m" resumed (modern bS h2 false)).1
      && (match resumedMaster st 0 "m" (some "m") (Seen.modern bM h3p true false [] "promotion") "t" with
          | (_, .recorded 0 r _) => r.gen == 4 | _ => false))
  check ctx "history resumed master REFUSED (nothing changes): not the holder, not the map's master, another copy id, an older or equal or unparsable epoch, a reason other than promotion, unhealthy, a pending intent or a hold"
    ((resumedMaster st 0 "s" (some "s") resumed "t").1 == st
      && (resumedMaster st 0 "m" (some "s") resumed "t").1 == st
      && (resumedMaster st 0 "m" none resumed "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern ⟨"uid-m", "boot-m9", "u1:4"⟩ h3p true false [] "promotion") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM ⟨"M", "1:old"⟩ true false [] "promotion") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM ⟨"M", "2:x"⟩ true false [] "promotion") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM ⟨"M", "x"⟩ true false [] "promotion") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM h3p true false [] "bulk") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM h3p true false [] "") "t").1 == st
      && (resumedMaster st 0 "m" (some "m") (Seen.modern bM h3p false false [] "promotion") "t").1 == st
      && (resumedMaster (st.setHold 0 (some "bulk part-way")) 0 "m" (some "m") resumed "t").1 == st.setHold 0 (some "bulk part-way")
      && (let wi : Store := { st with intents := [{ id := "t-9", partition := 0, kind := "promotion", target := "s", binding := bS, fromGen := 3, fromHist := h2, expectedVersion := 9 }] }
          (resumedMaster wi 0 "m" (some "m") resumed "t").1 == wi))
  -- (6) strict parser
  let full := { withI with origin := "first-build" }
  let txt := serialize full
  check ctx "history (6): round trip; duplicates (cluster, origin, part, intent), unknown reason / kind / code, gen 0, empty tokens, no end = the whole record CORRUPT"
    (parse txt == some full
      && parse (txt.replace "end" "part 0 untracked x\nend") == none
      && parse (txt.replace "end" "cluster cu\nend") == none
      && parse (txt.replace "end" "origin -\nend") == none
      && parse (txt.replace "end" ((txt.splitOn "\n").filter (·.startsWith "intent") |>.headD "" |>.replace "t-11" "t-99") ++ "\nend") == none
      && parse (txt.replace " promotion -\n" " invented -\n") == none
      && (txt.splitOn " promotion -\n").length == 2
      && parse (txt.replace "part 0 known 3 " "part 0 known 0 ") == none
      && parse (txt.replace "cluster cu" "cluster  cu") == none
      && parse (txt.replace "\nend" "") == none
      && parse (txt.replace "unknown" "unknown") == some full
      && (load "cu" 1 (some (some (txt.replace "part 0 known 3 " "part 0 known 0 "))) false).recorded 0 == none)
  -- review of aea6cfd
  let bulkRec : Store := { clusterUid := "cu", parts := [(0, .known { rec0 with reason := "bulk" } none)] }
  check ctx "history P1-3 (CI 37834294217): an EMPTY source that IS the recorded copy with the recorded history is the authoritative state (a proven bulk or plain deletes: empty-source 2); an empty OTHER copy or history is refused, whatever the target"
    ((rebuildAllowed bulkRec 0 "m" (modern bM h2 true) (modern bS h2 false)).1
      && (rebuildAllowed st 0 "m" (modern bM h2 true) (modern bS h2 false)).1
      && (rebuildAllowed st 0 "m" (modern bM h2 true) .unreadable).1
      && !(rebuildAllowed bulkRec 0 "m" (modern ⟨"uid-m", "boot-m", "u9:1"⟩ h2 true) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (modern ⟨"uid-m", "boot-m", "u9:1"⟩ h2 true) (modern bS h2 false)).1
      && !(rebuildAllowed bulkRec 0 "m" (modern bM ⟨"M", "9:z"⟩ true) (modern bS h2 false)).1
      && !(rebuildAllowed st 0 "m" (modern bM ⟨"M", "9:z"⟩ true) (modern bS h2 false)).1)
  let full := "STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u1:3\r\nSTAT reconstruction_boot_id boot-m\r\nSTAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT curr_items 5\r\n"
  check ctx "history P1-4: LEGACY only without ANY newer key; a modern reply missing a needed key, invalid or without a pod UID is UNREADABLE; running / parked / partial are unhealthy"
    (seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT rocksdb_master_id M\r\nEND\r\n") == .legacy
      && seenOfReply "uid-m" (some ((full.replace "STAT rocksdb_copy_id u1:3\r\n" "") ++ "END\r\n")) == .unreadable
      && seenOfReply "uid-m" (some (full ++ "STAT rebuild_parked x\r\nEND\r\n")) == .unreadable
      && seenOfReply "" (some (full ++ "END\r\n")) == .unreadable
      && seenOfReply "uid-m" (some full) == .unreadable
      && seenOfReply "uid-m" (some (full ++ "END\r\n")) == Seen.modern bM h2 true false [] ""
      -- CI 37834294217: a non-RocksDB flared reports R3 but NO copy key = no copy evidence (legacy), not unreadable
      && seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT repl_read_source_reason ok\r\nEND\r\n") == .legacy
      && seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT repl_read_source_state eligible\r\nSTAT rebuild_in_flight 0\r\nEND\r\n") == .unreadable
      && seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_master_id M\r\nEND\r\n") == .unreadable
      && seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT repl_read_source_state eligible\r\n") == .unreadable
      && seenOfReply "uid-m" (some "STAT curr_items 5\r\nSTAT repl_read_source_state bogus\r\nEND\r\n") == .unreadable
      && (match seenOfReply "uid-m" (some (full ++ "STAT reconstruction_current_state running\r\nEND\r\n")) with | .modern _ _ healthy _ _ _ => !healthy | _ => false)
      && (match seenOfReply "uid-m" (some (full ++ "STAT rebuild_parked 1\r\nEND\r\n")) with | .modern _ _ healthy _ _ _ => !healthy | _ => false)
      && (match seenOfReply "uid-m" (some ((full.replace "rocksdb_copy_partial 0" "rocksdb_copy_partial 1") ++ "END\r\n")) with | .modern _ _ healthy _ _ _ => !healthy | _ => false)
      && (match seenOfReply "uid-m" (some (full ++ "STAT rocksdb_bulk_chain u1:2>u1:3@2:e\r\nSTAT rocksdb_source_epoch_reason bulk\r\nEND\r\n")) with
          | .modern _ _ _ _ chain reason => chain == [⟨"u1:2", "u1:3", "2:e"⟩] && reason == "bulk" | _ => false))
  let tchReply := "STAT curr_items 5\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT repl_read_source_reason ok\r\nEND\r\n"
  check ctx "history (CI 37834294217): a first build of a non-RocksDB cluster (R3 keys, no copy key) becomes UNTRACKED (previous behaviour), so its rebuilds are not held as 'not recorded'"
    (let copies := [("m", seenOfReply "uid-m" (some tchReply)), ("s", seenOfReply "uid-s" (some tchReply))]
     match establish fresh 0 (some "m") copies false "t" with
     | (s', .untracked 0 _) => (rebuildAllowed s' 0 "m" ((copies.lookup "m").getD .unreadable) ((copies.lookup "s").getD .unreadable)).1
     | _ => false)
  check ctx "history (cost, CI 741d0c5 / local 0db2229 lease loss): a pass reads only what can change the record — every copy only while a record can be established; the holder of a known record; an intent's target; nothing for untracked / unknown without approval, and those are not observed every pass"
    (need fresh 0 false == .copies && urgent fresh 0 false
      && need { clusterUid := "cu" } 0 false == .nothing
      && need st 0 false == .holder "m" && !urgent st 0 false
      && need withI 0 false != .copies && urgent withI 0 false
      && need { clusterUid := "cu", parts := [(0, .untracked "tch")] } 0 false == .nothing
      && need { clusterUid := "cu", parts := [(0, .untracked "tch")] } 0 true == .copies
      && need absent 0 false == .nothing && need absent 0 true == .copies
      && !urgent { clusterUid := "cu", parts := [(0, .untracked "tch")] } 0 false
      && rebuildNeedsSource st 0 && !rebuildNeedsSource withI 0
      && !rebuildNeedsSource { clusterUid := "cu", parts := [(0, .untracked "tch")] } 0
      && !rebuildNeedsSource absent 0)
  check ctx "history (CI 0db2229 authority 29): an APPROVED adoption with no master in the map adopts only an unambiguous history (every copy healthy, modern, the same history, one last master = holder); never without approval, never on differing histories / an unhealthy or unreadable copy / no or several last masters"
    (let same := [("m", modern bM h2 false), ("s", modern bS h2 false)]
     (match establish absent 0 none same true "t" (some "m") with
       | (s', .recorded 0 r _) => r.holder == "m" && r.reason == "adopted" && s'.recorded 0 == some h2 | _ => false)
     && (establish absent 0 none same false "t" (some "m")).2 == .none
     && (match establish absent 0 none [("m", modern bM h2 false), ("s", modern bS ⟨"M", "9:z"⟩ false)] true "t" (some "m") with | (_, .held 0 _) => true | _ => false)
     && (match establish absent 0 none [("m", modern bM h2 false), ("s", .unreadable)] true "t" (some "m") with | (_, .held 0 _) => true | _ => false)
     && (match establish absent 0 none [("m", Seen.modern bM h2 false false [] ""), ("s", modern bS h2 false)] true "t" (some "m") with | (_, .held 0 _) => true | _ => false)
     && (match establish absent 0 none same true "t" none with | (_, .held 0 _) => true | _ => false)
     && (match establish absent 0 none same true "t" (some "x") with | (_, .held 0 _) => true | _ => false)
     && (match establish fresh 0 none same false "t" (some "m") with | (_, .held 0 _) => true | _ => false))
  check ctx "history (supplement): an intent whose fromGen / fromHist is not the CURRENT record is refused; a record changed under a pending intent = HOLD at resolution"
    ((beginIntent st { i with fromGen := 2 }).isNone && (beginIntent st { i with fromHist := ⟨"M", "1:old"⟩ }).isNone
      && (match resolveIntent (withI.setPart 0 (.known { rec0 with gen := 9 } none)) i 12 ["t-11"] true (modern bS ⟨"M", "4:p"⟩ false) "t" with | (_, .held 0 _) => true | _ => false))
  -- a legacy entry's re-handover after a takeover: the old leader's precomputation
  -- left its intent pending; the fresh window's gates (the SAME gates) refuse
  -- until that intent is dropped with the discarded old hid, then pass
  let stale : Intent := { i with id := "t4294967305-p0-648038" }
  let some withStale := beginIntent st stale | check ctx "history (re-handover): the old leader's intent is begun" false
  let staleIds := windowIntentIds withStale 0 "s"
  let afterDrop : Store := { withStale with intents := withStale.intents.filter fun x => !staleIds.contains x.id }
  check ctx "history (re-handover after a takeover): the fresh window's intent is refused while the old leader's is pending, and begins once the discarded hid's intent is dropped"
    (staleIds == ["t4294967305-p0-648038"]
      && (beginIntent withStale { i with id := "t8589934596-p0-130359" }).isNone
      && (beginIntent afterDrop { i with id := "t8589934596-p0-130359" }).isSome)
  check ctx "history (re-handover after a takeover): the drop names only that partition's and that successor's intents; a real gate failure (a changed record, an unknown partition) still refuses the fresh intent"
    (windowIntentIds withStale 1 "s" == [] && windowIntentIds withStale 0 "m" == []
      && (beginIntent afterDrop { i with id := "t-n", fromGen := 2 }).isNone
      && (beginIntent afterDrop { i with id := "t-n", fromHist := ⟨"M", "1:old"⟩ }).isNone
      && (beginIntent (afterDrop.setPart 0 (.known { rec0 with gen := 9 } none)) { i with id := "t-n" }).isNone
      && (beginIntent absent { i with id := "t-n" }).isNone)
  check ctx "history (supplement): a pending intent's id is NEVER dropped from the committed map (the last 16 otherwise)"
    (let many := (List.range 30).map (s!"t{·}")
     keepTransitions many ["t3"] == ["t3"] ++ (many.drop 14) && (keepTransitions many []).length == 16)
  check ctx "history (supplement): a first build persists no node map until its history record is written; an unreadable record blocks it too"
    (!mapMayBePersisted (some none) false false && mapMayBePersisted (some none) false true
      && mapMayBePersisted (some none) true false && !mapMayBePersisted none true true && mapMayBePersisted (some (some "x")) false false)
  -- the minimal integration: commit -> persisted map -> operator restart (strict
  -- validation) -> restored map -> resolution
  let nS : FlareNode := { serverName := "s", serverPort := 12121, role := .Master, state := .Active, partition := 0 }
  let nM : FlareNode := { serverName := "m", serverPort := 12121, role := .Slave, state := .Prepare, partition := 0 }
  let committed : FlareClusterState := { FlareClusterState.default with nodeMapVersion := 12, nodeMap := [("s:12121", nS), ("m:12121", nM)], transitions := keepTransitions ["t-11"] ["t-11"] }
  let restored := FlareOperator.NodeMapRecovery.validate (FlareClusterState.serializeNodeMap committed)
  check ctx "history P1-2 (integration): a committed map with a transition id survives the persisted format and the STRICT startup validation; the restored map resolves the intent"
    (match restored with
     | .ok pm => pm.transitions == ["t-11"] && pm.nodeMapVersion == 12
         && (match resolveIntent withI i pm.nodeMapVersion pm.transitions ((pm.lookupNode "s:12121").map (·.role) == some .Master) (modern bS ⟨"M", "4:p"⟩ false) "t" with
             | (_, .recorded 0 r _) => r.holder == "s" | _ => false)
     | .error _ => false)
  check ctx "history P1-2: a malformed transition line is rejected by the strict validation"
    (match FlareOperator.NodeMapRecovery.validate ((FlareClusterState.serializeNodeMap committed) ++ "\ntransition=t-11") with | .error _ => true | .ok _ => false)
  check ctx "history: a decision uses the new store only when its write SUCCEEDED"
    (afterWrite st withI true == withI && afterWrite st withI false == st)
  -- the classifier wires REJOINING: another history than the authoritative one is never a candidate
  let b := "STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u:1\r\nSTAT reconstruction_boot_id 7\r\nSTAT rocksdb_master_id M2\r\nSTAT rocksdb_source_epoch 5:fresh\r\n"
  let o : PromotionEvidence.Observed := { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false, lastMasterHistory := some ("M", "2:e") }
  check ctx "classifier: a REJOINING copy (another history than the authoritative one) is FORBIDDEN — empty, eligible to its current source, or not"
    ((match PromotionEvidence.classify (some (b ++ "STAT curr_items 0\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n")) o with | .forbidden _ => true | _ => false)
      && (match PromotionEvidence.classify (some (b ++ "STAT curr_items 9\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nEND\r\n")) o with | .forbidden _ => true | _ => false)
      && (match PromotionEvidence.classify (some (b ++ "STAT curr_items 0\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n")) { o with lastMasterHistory := none } with | .empty => true | _ => false))
  -- forbidden-promotion review (7376469a): the handover-continued exception and the first master
  let contBody := b ++ "STAT curr_items 9\r\nSTAT repl_read_source_eligible 0\r\n"
  let contOk := contBody ++ "END\r\n"
  let contHist := [("k", "M2", "5:fresh")]
  let rebuilding := (b.replace "STAT rebuild_in_flight 0" "STAT rebuild_in_flight 1") ++ "STAT curr_items 9\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n"
  let partialCopy := (b.replace "STAT rocksdb_copy_partial 0" "STAT rocksdb_copy_partial 1") ++ "STAT curr_items 9\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n"
  let oC := { o with continuedHistory := some ("M2", "5:fresh") }
  let isCont := fun (r : Option String) (ob : PromotionEvidence.Observed) => PromotionEvidence.classify r ob == .continued
  let isForb := fun (r : Option String) (ob : PromotionEvidence.Observed) => match PromotionEvidence.classify r ob with | .forbidden _ => true | _ => false
  check ctx "continued: a committed replica holding the recorded-elsewhere history is FORBIDDEN (rejoining) without the proven handover's continued history, and CONTINUED (not forbidden) with it"
    (isForb (some contOk) o && isCont (some contOk) oC && !isForb (some contOk) oC)
  check ctx "continued: only a PROVEN handover's commit accepts `continued`; without the proof, or with another key's / another history's, it is refused"
    (PromotionEvidence.commitDecision (some contOk) oC true
      && !PromotionEvidence.commitDecision (some contOk) oC false
      && !PromotionEvidence.commitDecision (some contOk) o true
      && !PromotionEvidence.commitDecision (some contOk) { o with continuedHistory := some ("M2", "6:other") } true
      && PromotionEvidence.continuedFor "k" contHist == some ("M2", "5:fresh")
      && (PromotionEvidence.continuedFor "other" contHist).isNone
      && !PromotionEvidence.Class.promotable .continued && !PromotionEvidence.Class.normal .continued)
  check ctx "continued: a forbidden marker wins over the continued history (rebuild in flight, partialCopy, incomplete reply) — FORBIDDEN, refused even in a proven handover"
    (isForb (some rebuilding) oC && isForb (some partialCopy) oC
      && !PromotionEvidence.commitDecision (some rebuilding) oC true
      && !PromotionEvidence.commitDecision (some partialCopy) oC true
      && !PromotionEvidence.commitDecision (some (rebuilding.replace "END\r\n" "")) oC true)
  check ctx "continued: a forbidden class (restore provenance, divergence from the recorded history) is refused in a proven handover too — no exception"
    (let restored := (contBody ++ "STAT rocksdb_restored_unverified 1\r\nSTAT rocksdb_partition_binding v1 partition=7 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096\r\nEND\r\n")
     let oB := { oC with expectedBinding := some (PromotionEvidence.bindingFor 0 1 1024) }
     let diverged := (b.replace "STAT rocksdb_master_id M2" "STAT rocksdb_master_id M9") ++ "STAT curr_items 9\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n"
     isForb (some restored) oB && !PromotionEvidence.commitDecision (some restored) oB true
       && isForb (some diverged) oC && !PromotionEvidence.commitDecision (some diverged) oC true)
  -- review of 9afdf49d: `continued` is judged by every check against the continued history, not decided before them
  let nrHist := contBody ++ "STAT repl_read_source_state needs_rebuild\r\nSTAT repl_read_source_reason history differs: copy 5:fresh, master k 5:fresh\r\nEND\r\n"
  let nrOther := contBody ++ "STAT repl_read_source_state needs_rebuild\r\nSTAT repl_read_source_reason history differs: copy 5:fresh, master k 9:other\r\nEND\r\n"
  let nrNoReason := contBody ++ "STAT repl_read_source_state needs_rebuild\r\nEND\r\n"
  let nrApply := contBody ++ "STAT repl_read_source_state needs_rebuild\r\nSTAT repl_follow_last_reason apply_error\r\nSTAT repl_read_source_reason history differs: copy 5:fresh, master k 9:other\r\nEND\r\n"
  let refused := fun (r : String) (ob : PromotionEvidence.Observed) =>
    !isCont (some r) ob && !PromotionEvidence.commitDecision (some r) ob true && !PromotionEvidence.commitDecision (some r) ob false
  check ctx "continued: a matching continued history does NOT bypass R3 needs_rebuild — forbidden against the continued history itself (R3 compared it with h), held with no reason; a needs_rebuild that compared the copy with another history stays CONTINUED"
    (isForb (some nrHist) oC && refused nrHist oC
      && !isForb (some nrNoReason) oC && refused nrNoReason oC
      && isCont (some nrOther) oC && PromotionEvidence.commitDecision (some nrOther) oC true)
  check ctx "continued: a matching continued history does NOT bypass an unsound follow reason (needs_rebuild + apply_error is FORBIDDEN, refused in a proven handover)"
    (isForb (some nrApply) oC && refused nrApply oC)
  -- A3c (E2E 151476192414): the committed replica replaces the force-deleted, recreated-empty successor `s`,
  -- which the live map still names Active master; the replica declared needs_rebuild against it
  -- ("lineage differs: copy M2, master s <other lineage>", follow reason master_id_mismatch)
  let nrSucc := contBody ++ "STAT repl_read_source_state needs_rebuild\r\nSTAT repl_follow_last_reason master_id_mismatch\r\nSTAT repl_read_source_reason lineage differs: copy M2, master s 52387489\r\nEND\r\n"
  let presentOf := fun (ms : List (String × Bool)) (proven : Bool) (fenced : List String) =>
    { oC with partitionHasMaster := PromotionEvidence.presentMasterAtCommit ms proven fenced }
  check ctx "replacement: the replaced successor (still Master/Active in the live map) is no present master for the R3 markers — the committed replica that declared needs_rebuild against it is CONTINUED and accepted in the proven handover; counting it (the old gate) was FORBIDDEN (A3c)"
    (isForb (some nrSucc) (presentOf [("s", true)] true [])
      && !PromotionEvidence.commitDecision (some nrSucc) (presentOf [("s", true)] true []) true
      && isCont (some nrSucc) (presentOf [("s", true)] true ["s"])
      && PromotionEvidence.commitDecision (some nrSucc) (presentOf [("s", true)] true ["s"]) true)
  check ctx "replacement: only the proven handover's replaced successor is excepted — another Active master, an unproven commit, or a successor that is not the replaced one still counts; the old master's Down placeholder is excepted only in a proven handover"
    (PromotionEvidence.presentMasterAtCommit [("s", true), ("x", true)] true ["s"]
      && PromotionEvidence.presentMasterAtCommit [("s", true)] false ["s"]
      && PromotionEvidence.presentMasterAtCommit [("s", true)] true ["other"]
      && PromotionEvidence.presentMasterAtCommit [("old", false)] false []
      && !PromotionEvidence.presentMasterAtCommit [("old", false)] true []
      && !PromotionEvidence.presentMasterAtCommit [] false []
      && !PromotionEvidence.presentMasterAtCommit [("s", true)] true ["s"]
      && isForb (some nrSucc) (presentOf [("s", true), ("x", true)] true ["s"])
      && !PromotionEvidence.commitDecision (some nrSucc) (presentOf [("s", true)] false ["s"]) false)
  let attrBody := contBody ++ "STAT rebuild_parked 0\r\nSTAT rocksdb_switch_unresolved 0\r\nSTAT rocksdb_partition_binding "
  let attrOk := attrBody ++ PromotionEvidence.bindingFor 0 1 1024 ++ "\r\nEND\r\n"
  let oA := { oC with attributedRejoin := true, expectedBinding := some (PromotionEvidence.bindingFor 0 1 1024) }
  check ctx "continued: an UNPROVEN attributed rejoin holding the continued history is held, not continued (no binding / another binding / unreported integrity / follow apply_error); a PROVEN one is continued"
    (refused contOk oA
      && refused (attrBody ++ PromotionEvidence.bindingFor 3 1 1024 ++ "\r\nEND\r\n") oA
      && refused (attrOk.replace "STAT rebuild_parked 0\r\n" "") oA
      && refused (attrOk.replace "END\r\n" "STAT repl_follow_last_reason apply_error\r\nEND\r\n") oA
      && isCont (some attrOk) oA && PromotionEvidence.commitDecision (some attrOk) oA true
      && !PromotionEvidence.commitDecision (some attrOk) oA false)
  -- first master of a new partition
  let fm := fun (r : String) => PromotionEvidence.firstMasterAllows (PromotionEvidence.parseStats r) (PromotionEvidence.bindingFor 0 1 1024)
  let fd := fun (r : String) (ob : PromotionEvidence.Observed) => PromotionEvidence.firstMasterDecision (some r) ob (PromotionEvidence.bindingFor 0 1 1024)
  check ctx "first master: a candidate whose copy carries a forbidden marker is REFUSED (rebuild in flight, partialCopy, quarantine)"
    ((fm rebuilding).isSome && (fm partialCopy).isSome
      && (fm ((b.replace "STAT rocksdb_quarantined 0" "STAT rocksdb_quarantined 1") ++ "STAT curr_items 0\r\nEND\r\n")).isSome)
  check ctx "first master: a copy that is FORBIDDEN by the recorded history of its partition (rejoining another history) is REFUSED though no marker is set; with no record it is allowed"
    ((fm contOk).isNone && (fd contOk o).isSome && (fd contOk { o with lastMasterHistory := none }).isNone
      && (fd rebuilding { o with lastMasterHistory := none }).isSome)
  check ctx "first master: a clean copy is allowed as before; an incomplete reply is not"
    ((fm (b ++ "STAT curr_items 0\r\nEND\r\n")).isNone && (fm (b ++ "STAT curr_items 0\r\n")).isSome)

end FlareOperator.UnitTests

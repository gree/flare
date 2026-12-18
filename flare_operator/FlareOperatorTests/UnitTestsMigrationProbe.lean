/-
  UnitTestsMigrationProbe.lean — migration forward gate, index probe, snapshot push, stdin, writer program: a part of the checks of UnitTests.lean,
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
import FlareOperator.E2E.LoadWriter

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

open FlareOperator.Migration in
/-- FlareMigration forward gate (2026-10-11): equal key counts alone moved
    Duplicating → Forwarding, the first client-visible step (the source then
    proxies every client read/write to the target). -/
def checkMigrationForwardGate (ctx : Ctx) : IO Unit := do
  let open_ := FlareOperator.Migration.MigPhase.Duplicating
  let spec : FlareOperator.Migration.MigSpec := { source := "s", target := { name := "t" } }
  let mk (pod : String) (rep : Bool) (loss sc : Nat) (st : String) (boot : Nat := 1000) (uid : String := s!"{pod}-uid")
      : FlareOperator.Migration.SrcCounters :=
    { pod, podUid := uid, boot, replicating := rep, loss, seedCompleted := sc, seedState := st }
  let base := [mk "m0" false 3 0 "none", mk "m1" false 0 0 "none"]
  let done := [mk "m0" true 3 1 "completed_dump", mk "m1" true 0 1 "completed_snapshot_push"]
  -- the old behaviour, now refused: converged counts, nothing else
  check ctx "migration: equal counts alone (no seed evidence, loss unknown, no approval) do NOT switch to forward"
    ((migStep spec open_ { convergedTicks := 6, sourceKeys := 10, targetKeys := 10 }).2 == .none)
  -- the V approval (bound line) and the live masters this tick
  let attempt := "mig-uid/123"
  let sN : NodeIdent := { pod := "s0", podUid := "s0-uid", boot := 1000, masterId := "mid-a", copyId := "copy-a:1", epoch := "1:ep-a", seq := "500" }
  let dN : NodeIdent := { pod := "d0", podUid := "d0-uid", boot := 2000, masterId := "mid-a", copyId := "copy-d:1", epoch := "1:ep-a", seq := "700" }
  let bind := s!"attempt={attempt}|src=s0,s0-uid,1000,mid-a,copy-a:1,1:ep-a,500|dst=d0,d0-uid,2000,mid-a,copy-d:1,1:ep-a,700"
  let appr := s!"v=1|verdict=MATCH|verified_at=5000|{bind}"
  -- every source pod's APPLIED state (any role): duplicate before, forward after
  let pr (pod mode : String) (settled : Bool := true) (rep : Bool := true) : PodRepl :=
    { pod, replicating := rep, mode, inFlight := if settled then 0 else 1, enqueued := 0, terminal := 0 }
  let dup := some [pr "s0" "duplicate", pr "s1" "duplicate"]
  let fwd := some [pr "s0" "forward", pr "s1" "forward"]
  let ok : MigObs := { convergedTicks := 6, seedCompleted := true, loss := .clean, attemptId := attempt,
                       srcIdent := some [sN], dstIdent := some [dN], now := some 5100, sourcePods := dup }
  let withA := { spec with forwardApproval := appr }
  check ctx "migration: counts + seed + clean loss but NO approval → held (counts are not a verification)"
    ((migStep spec open_ ok).2 == .none)
  check ctx "migration: approveForward=true alone (a boolean) → held, and the hold says it is not accepted"
    ((migStep { spec with approveForward := true } open_ ok).2 == .none
      && ((forwardHold { spec with approveForward := true } ok).getD "").startsWith "approveForward is a boolean")
  check ctx "migration: counts + seed + clean loss + a V MATCH approval equal to the live masters → switchForward"
    (migStep withA open_ ok == (.Forwarding, .switchForward))
  check ctx "migration: approved, but loss counted since the attempt → held"
    ((migStep withA open_ { ok with loss := .lost 1 }).2 == .none)
  check ctx "migration: approved, but loss Unknown → held"
    ((migStep withA open_ { ok with loss := .unknown "x" }).2 == .none)
  check ctx "migration: approved, clean, but seed not completed → held"
    ((migStep withA open_ { ok with seedCompleted := false }).2 == .none)
  -- negatives on the approval itself
  check ctx "approval: a DIFFERENT / UNKNOWN verdict, another format version or no verified_at → refused"
    ((migStep { spec with forwardApproval := s!"v=1|verdict=DIFFERENT|verified_at=5000|{bind}" } open_ ok).2 == .none
      && (migStep { spec with forwardApproval := s!"v=1|verdict=UNKNOWN|verified_at=5000|{bind}" } open_ ok).2 == .none
      && (migStep { spec with forwardApproval := s!"v=2|verdict=MATCH|verified_at=5000|{bind}" } open_ ok).2 == .none
      && (migStep { spec with forwardApproval := bind } open_ ok).2 == .none)
  check ctx "approval: a MATCH from ANOTHER attempt (stale result, or an approval reused on a recreated migration) → refused"
    ((migStep withA open_ { ok with attemptId := "mig-uid-2/123" }).2 == .none
      && (migStep withA open_ { ok with attemptId := "" }).2 == .none)
  check ctx "approval: same count but a WRONG VALUE written on the target after the MATCH (target position moved) → refused"
    ((migStep withA open_ { ok with dstIdent := some [{ dN with seq := "701" }] }).2 == .none)
  check ctx "approval: a write on the source after the MATCH → refused"
    ((migStep withA open_ { ok with srcIdent := some [{ sN with seq := "501" }] }).2 == .none)
  check ctx "approval: source restarted / target restarted / target pod replaced after the MATCH → refused"
    ((migStep withA open_ { ok with srcIdent := some [{ sN with boot := 1500 }] }).2 == .none
      && (migStep withA open_ { ok with dstIdent := some [{ dN with boot := 2600 }] }).2 == .none
      && (migStep withA open_ { ok with dstIdent := some [{ dN with podUid := "new" }] }).2 == .none)
  check ctx "approval: target re-seeded (copy / history / epoch changed) after the MATCH → refused"
    ((migStep withA open_ { ok with dstIdent := some [{ dN with copyId := "copy-e:1" }] }).2 == .none
      && (migStep withA open_ { ok with dstIdent := some [{ dN with epoch := "2:ep-b" }] }).2 == .none)
  check ctx "approval: a master unreadable this tick, or no clock → refused (fail closed)"
    ((migStep withA open_ { ok with dstIdent := none }).2 == .none
      && (migStep withA open_ { ok with srcIdent := none }).2 == .none
      && (migStep withA open_ { ok with now := none }).2 == .none)
  check ctx "approval: older than the max age, or verified in the future of the source clock → refused"
    ((migStep withA open_ { ok with now := some (5000 + approvalMaxAgeSeconds + 1) }).2 == .none
      && (migStep withA open_ { ok with now := some 4000 }).2 == .none
      && (migStep withA open_ { ok with now := some (5000 + approvalMaxAgeSeconds) }).2 == .switchForward)
  check ctx "approval: a binding naming one master twice cannot cover a second, unverified master → refused"
    ((migStep { spec with forwardApproval := s!"v=1|verdict=MATCH|verified_at=5000|attempt={attempt}|src=s0,s0-uid,1000,mid-a,copy-a:1,1:ep-a,500;s0,s0-uid,1000,mid-a,copy-a:1,1:ep-a,500|dst=d0,d0-uid,2000,mid-a,copy-d:1,1:ep-a,700" }
        open_ { ok with srcIdent := some [sN, { sN with pod := "s1" }] }).2 == .none)
  -- the same line scripts/tests/test_verify_copy.py GOLDEN prints: change both together
  let golden := "v=1|verdict=MATCH|verified_at=1800000030|attempt=mig-uid/123|src=s0,s0-uid,1799999000,mid-a,copy-a:1,1:ep-a,500|dst=d0,d0-uid,1799999000,mid-a,copy-a:1,1:ep-a,500"
  let gS : NodeIdent := { pod := "s0", podUid := "s0-uid", boot := 1799999000, masterId := "mid-a", copyId := "copy-a:1", epoch := "1:ep-a", seq := "500" }
  let gD : NodeIdent := { gS with pod := "d0", podUid := "d0-uid" }
  check ctx "approval golden: the comparator's MATCH line parses and holds against the masters it names"
    (approvalHold golden { attemptId := "mig-uid/123", srcIdent := some [gS], dstIdent := some [gD], now := some 1800000100 } == none
      && (approvalHold golden { attemptId := "mig-uid/124", srcIdent := some [gS], dstIdent := some [gD], now := some 1800000100 }).isSome)
  check ctx "approval: one use — the approval a forward switch was already issued with is refused in Duplicating"
    ((migStep withA open_ { ok with consumedApproval := appr }).2 == .none
      && ((forwardHold withA { ok with consumedApproval := appr }).getD "").endsWith "(one use)"
      && (migStep withA open_ { ok with consumedApproval := "v=1|verdict=MATCH|verified_at=1|other" }).2 == .switchForward)
  check ctx "approval: Forwarding re-checks the consumed approval itself (consumption does not block the post-apply check)"
    ((migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd, consumedApproval := appr }).1 == .AwaitingCutover)
  -- post-apply recheck (the switch window)
  check ctx "Forwarding: forward applied and the approval still matches → AwaitingCutover"
    ((migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd }).1 == .AwaitingCutover)
  check ctx "Forwarding: forward applied but a write landed between the switch check and the apply → stays Forwarding"
    ((migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd, srcIdent := some [{ sN with seq := "502" }] }).1 == .Forwarding
      && (migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd, dstIdent := some [{ dN with seq := "702" }] }).1 == .Forwarding)
  check ctx "Forwarding: not applied yet → stays Forwarding; a boolean cannot advance it either"
    ((migStep withA .Forwarding ok).1 == .Forwarding
      && (migStep { spec with approveForward := true } .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd }).1 == .Forwarding)
  check ctx "Forwarding: after a hold, a NEW MATCH bound to the current positions advances it"
    ((migStep { spec with forwardApproval := s!"v=1|verdict=MATCH|verified_at=5050|attempt={attempt}|src=s0,s0-uid,1000,mid-a,copy-a:1,1:ep-a,502|dst=d0,d0-uid,2000,mid-a,copy-d:1,1:ep-a,700" }
        .Forwarding { ok with sourceForwardApplied := true, sourcePods := fwd, srcIdent := some [{ sN with seq := "502" }] }).1 == .AwaitingCutover)
  -- the switch window (2026-10-12): forward acts on the pod a client hits;
  -- the rendered config is not what pods apply
  check ctx "switch precondition: a source pod not in duplicate mode / not replicating / with forwards in flight / unreadable → no switch"
    ((migStep withA open_ { ok with sourcePods := some [pr "s0" "duplicate", pr "s1" "forward"] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := some [pr "s0" "duplicate", pr "s1" "duplicate" (rep := false)] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := some [pr "s0" "duplicate" (settled := false), pr "s1" "duplicate"] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := none }).2 == .none
      && (migStep withA open_ { ok with sourcePods := some [] }).2 == .none
      && ((forwardHold withA { ok with sourcePods := some [pr "s0" "duplicate", pr "s1" "forward"] }).getD "").startsWith "switch precondition")
  check ctx "Forwarding: forward RENDERED but a pod still applies duplicate (mixed modes) / forwards in flight / unreadable → stays Forwarding"
    ((migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := some [pr "s0" "forward", pr "s1" "duplicate"] }).1 == .Forwarding
      && (migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := some [pr "s0" "forward", pr "s1" "forward" (settled := false)] }).1 == .Forwarding
      && (migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := none }).1 == .Forwarding
      && ((forwardAppliedHold withA { ok with sourceForwardApplied := true, sourcePods := some [pr "s0" "forward", pr "s1" "duplicate"] }).getD "").startsWith "forward mode is rendered but not yet applied")
  check ctx "crash between the CR patch and the status patch: Duplicating with forward rendered OR any pod applying forward → Forwarding, no re-issue; abort refused"
    (migStep withA open_ { ok with sourceForwardApplied := true } == (.Forwarding, .none)
      && migStep withA open_ { ok with sourcePods := some [pr "s0" "duplicate", pr "s1" "forward"] } == (.Forwarding, .none)
      && (migStep { withA with abort := true } open_ { ok with sourcePods := some [pr "s0" "duplicate", pr "s1" "forward"] }).2 != .doAbort
      && (migStep { withA with abort := true } open_ { ok with sourceForwardApplied := true }).2 != .doAbort
      && (migStep { withA with abort := true } open_ ok).2 == .doAbort)
  -- strict stats parsing (review 2026-10-12): the old reader summed
  -- getD-0 counters, so END + on + duplicate alone read as drained
  let st (lines : List String) : String := String.join (lines.map (· ++ "\r\n")) ++ "END\r\n"
  -- real flared output carries stats with EMPTY values (E2E 38215512251:
  -- "STAT repl_follow_source " made every real reply untrusted)
  let sbase := ["STAT pid 7", "STAT repl_follow_source ", "STAT reconstruction_last_success_source ",
                "STAT cluster_replication on", "STAT cluster_replication_mode duplicate"]
  let gauge (n : Nat) := s!"STAT cluster_replication_forward_in_flight {n}"
  let cn (k : String) (n : String) := s!"STAT cluster_replication[{k}] {n}"
  let settledOf (out : String) : Option Bool := (podReplOf "s0" out).map PodRepl.settled
  let parsed0 (outs : List String) : Option (List PodRepl) := outs.mapM (podReplOf "s0")
  check ctx "podReplOf counterexamples that the old reader called drained: no in-flight gauge / non-numeric counter / a name twice / unknown counter / END not last / malformed line → unreadable"
    (podReplOf "s0" (st sbase) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_enqueued" "abc"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_enqueued" "-1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_enqueued" "2", cn "forward_enqueued" "0"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, gauge 0])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_new_outcome" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0]) ++ "STAT late 1\r\n") == none
      && podReplOf "s0" ((st (sbase ++ [gauge 0])).replace "END\r\n" "") == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, "garbage"])) == none
      && podReplOf "s0" (st (sbase ++ ["STAT cluster_replication_forward_in_flight x"])) == none
      && podReplOf "s0" (st ["STAT cluster_replication on", gauge 0]) == none
      && podReplOf "s0" (st [gauge 0]) == none
      && podReplOf "s0" (st ["STAT cluster_replication maybe", gauge 0]) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, "STAT repl_follow_source x"])) == none
      && podReplOf "s0" (st ["STAT  cluster_replication on", gauge 0]) == none)
  check ctx "podReplOf: in flight > 0 is never settled, whatever the counters say (queued but not yet counted enqueued; answered but not released)"
    (settledOf (st (sbase ++ [gauge 1])) == some false
      && settledOf (st (sbase ++ [gauge 1, cn "forward_enqueued" "3", cn "forward_applied" "3"])) == some false
      && settledOf (st (sbase ++ [gauge 0])) == some true
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "3", cn "forward_applied" "3"])) == some true)
  check ctx "podReplOf: every terminal path counts — dropped_stopping / dropped_retries (missing before: such a pod never read as drained) and the rest"
    (settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "2", cn "forward_dropped_stopping" "1", cn "forward_dropped_retries" "1"])) == some true
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "9", cn "forward_applied" "1", cn "forward_noop_set_not_stored" "1",
           cn "forward_missing_touch_not_found" "1", cn "forward_failed_set_server_error" "1", cn "forward_dropped_abandoned" "1",
           cn "forward_dropped_down" "1", cn "forward_dropped_stopping" "1", cn "forward_dropped_retries" "1", cn "forward_dropped_unknown_op" "1"])) == some true)
  check ctx "podReplOf: with nothing in flight the counters must be EQUAL — more outcomes than forwards (double count / foreign counter) or fewer (an unaccounted path) is not drained; non-terminal counters are not outcomes"
    (settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "forward_applied" "2"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "2", cn "forward_applied" "1"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_applied" "1"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "forward_dropped_unqueued" "1"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "forward_retried" "1"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "forward_server_error_retried" "1"])) == some false
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "forward_applied" "1", cn "seed_completed" "4", cn "forward_dropped_unqueued" "3", cn "forward_retried" "2"])) == some true)
  -- the same literal as the cutter test test_foreign_outcome_counters_are_the_gate_set
  let answeredLit := "forward_applied,forward_failed_delete_client_error,forward_failed_delete_end,forward_failed_delete_error,forward_failed_delete_exists,forward_failed_delete_found,forward_failed_delete_none,forward_failed_delete_not_stored,forward_failed_delete_ok,forward_failed_delete_server_error,forward_failed_delete_stored,forward_failed_delete_touched,forward_failed_set_client_error,forward_failed_set_deleted,forward_failed_set_end,forward_failed_set_error,forward_failed_set_exists,forward_failed_set_found,forward_failed_set_none,forward_failed_set_not_found,forward_failed_set_ok,forward_failed_set_server_error,forward_failed_set_touched,forward_failed_touch_client_error,forward_failed_touch_deleted,forward_failed_touch_end,forward_failed_touch_error,forward_failed_touch_exists,forward_failed_touch_found,forward_failed_touch_none,forward_failed_touch_not_stored,forward_failed_touch_server_error,forward_failed_touch_stored,forward_missing_touch_not_found,forward_noop_delete_not_found,forward_noop_set_not_stored".splitOn ","
  check ctx "forwardAnsweredCounters is exactly the 36 names flared's foreign_outcome_counter can produce (literal shared with the cutter test)"
    (answeredLit.length == 36 && forwardAnsweredCounters.length == 36
      && answeredLit.all forwardAnsweredCounters.contains && forwardAnsweredCounters.all answeredLit.contains)
  check ctx "podReplOf: names of a known SHAPE but outside the exact set are unknown → not trusted (no prefix match): an op never sent, an answer that is not a failure for that op, an unknown answer, a new seed counter"
    (podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_failed_get_server_error" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_noop_set_stored" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_failed_set_stored" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_failed_set_bogus" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_missing_set_not_found" "1"])) == none
      && podReplOf "s0" (st (sbase ++ [gauge 0, cn "seed_new" "1"])) == none
      && (podReplOf "s0" (st (sbase ++ [gauge 0, cn "forward_failed_touch_not_stored" "1", cn "seed_snapshot_push_disabled" "1"]))).isSome)
  check ctx "podReplOf: seed_noop_not_stored (a dump key the destination already held at the same or a newer version) is a known non-terminal counter: trusted, not an outcome of a forward"
    (settledOf (st (sbase ++ [gauge 0, cn "seed_noop_not_stored" "272", cn "seed_completed" "1"])) == some true
      && settledOf (st (sbase ++ [gauge 0, cn "forward_enqueued" "1", cn "seed_noop_not_stored" "1"])) == some false
      && forwardNonTerminal "seed_noop_not_stored" && !forwardTerminal "seed_noop_not_stored")
  check ctx "podReplOf: a forward answered and counted BEFORE forward_enqueued is (a very fast queue) reads in flight 1, enqueued 0, outcome 1 → held as in flight, never as 'more outcomes'"
    (settledOf (st (sbase ++ [gauge 1, cn "forward_applied" "1"])) == some false
      && ((podsHold "duplicate" (parsed0 [st (sbase ++ [gauge 1, cn "forward_applied" "1"])])).getD "").endsWith "in flight")
  check ctx "podReplOf: off needs no mode; mode and gauge read back"
    (podReplOf "s0" (st ["STAT cluster_replication off", gauge 0]) == some { pod := "s0", replicating := false, mode := "", inFlight := 0, enqueued := 0, terminal := 0 }
      && (podReplOf "s0" (st (sbase ++ [gauge 2]))).map (·.inFlight) == some 2
      && (podReplOf "s0" ((st (sbase ++ [gauge 0])).replace "\r\n" "\n")).isSome)
  -- the gate fed by PARSED replies (the stats path the controller uses)
  let parsed (outs : List String) : Option (List PodRepl) := outs.mapM (podReplOf "s0")
  let dupOk := st (sbase ++ [gauge 0, cn "forward_enqueued" "5", cn "forward_applied" "5"])
  check ctx "switch gate on parsed replies: a pod with a forward in flight, an old-format reply, or disagreeing counters → no switch and stays Forwarding; all drained → switch"
    ((migStep withA open_ { ok with sourcePods := parsed [dupOk, st (sbase ++ [gauge 1, cn "forward_enqueued" "5", cn "forward_applied" "5"])] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := parsed [dupOk, st sbase] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := parsed [dupOk, st (sbase ++ [gauge 0, cn "forward_enqueued" "5", cn "forward_applied" "4"])] }).2 == .none
      && (migStep withA open_ { ok with sourcePods := parsed [dupOk, dupOk] }).2 != .none
      && ((podsHold "duplicate" (parsed [st (sbase ++ [gauge 3])])).getD "").endsWith "in flight"
      && (migStep withA .Forwarding { ok with sourceForwardApplied := true, sourcePods := parsed [st ["STAT cluster_replication on", "STAT cluster_replication_mode forward", gauge 1]] }).1 == .Forwarding)
  -- loss over the whole attempt
  check ctx "migration loss: unchanged counters over the attempt → clean"
    (lossVerdict base (some done) == .clean)
  check ctx "migration loss: a counter moved (also one counted during the seed) → lost n"
    (lossVerdict base (some [mk "m0" true 5 1 "completed_dump", mk "m1" true 1 1 "completed_dump"]) == .lost 3)
  check ctx "migration loss: no baseline → Unknown"
    (match lossVerdict [] (some done) with | .unknown _ => true | _ => false)
  check ctx "migration loss: baseline read while replication was already on → Unknown"
    (match lossVerdict [mk "m0" true 3 0 "none", mk "m1" false 0 0 "none"] (some done) with | .unknown _ => true | _ => false)
  check ctx "migration loss: a source master restarted (start time moved) → Unknown, not clean"
    (match lossVerdict base (some [mk "m0" true 0 1 "completed_dump" (boot := 2000), mk "m1" true 0 1 "completed_dump"]) with
      | .unknown _ => true | _ => false)
  check ctx "migration loss: pod replaced (same name, new UID) → Unknown"
    (match lossVerdict base (some [mk "m0" true 3 1 "completed_dump" (uid := "new"), mk "m1" true 0 1 "completed_dump"]) with
      | .unknown _ => true | _ => false)
  check ctx "migration loss: a counter went down → Unknown"
    (match lossVerdict base (some [mk "m0" true 2 1 "completed_dump", mk "m1" true 0 1 "completed_dump"]) with
      | .unknown _ => true | _ => false)
  check ctx "migration loss: a master unreadable → Unknown"
    (match lossVerdict base none with | .unknown _ => true | _ => false)
  check ctx "migration loss: start time within rounding (±1 s) is the same process"
    (lossVerdict base (some [mk "m0" true 3 1 "completed_dump" (boot := 1001), mk "m1" true 0 1 "completed_dump" (boot := 999)]) == .clean)
  -- seed of THIS attempt
  check ctx "migration seed: completed on every master, counter above the baseline → completed"
    (seedCompletedSince base (some done))
  check ctx "migration seed: state completed_* from an EARLIER attempt (counter not above the baseline) → not completed"
    (!seedCompletedSince [mk "m0" false 3 1 "completed_dump", mk "m1" false 0 1 "completed_dump"] (some done))
  check ctx "migration seed: one master failed_transfer → not completed"
    (!seedCompletedSince base (some [mk "m0" true 3 1 "completed_dump", mk "m1" true 0 1 "failed_transfer"]))
  check ctx "migration seed: restarted master → not completed"
    (!seedCompletedSince base (some [mk "m0" true 3 1 "completed_dump" (boot := 5000), mk "m1" true 0 1 "completed_dump"]))
  -- dwell counted only while Duplicating
  check ctx "migration dwell: 0 = 0 during Provisioning does not pre-load converged ticks"
    (nextConvergedTicks .Provisioning 5 (some 0) (some 0) == 0
      && nextConvergedTicks .Duplicating 5 (some 0) (some 0) == 6
      && nextConvergedTicks .Duplicating 5 (some 3) (some 2) == 0
      && nextConvergedTicks .Duplicating 5 none (some 2) == 0)
  -- abort after the forward switch
  check ctx "migration: abort in Forwarding / AwaitingCutover is refused (the target holds acknowledged writes)"
    ((migStep { spec with abort := true } .Forwarding {}).2 != .doAbort
      && (migStep { spec with abort := true } .AwaitingCutover {}).2 != .doAbort
      && (migStep { spec with abort := true } .Duplicating {}).2 == .doAbort)
  -- the V binding alone
  check ctx "V binding: live masters equal to what was verified, same attempt → no hold"
    (forwardBindingHold bind attempt [sN] [dN] == none)
  check ctx "V binding: a verification from another attempt (stale, or the approval reused) → hold"
    ((forwardBindingHold bind "s0 s0-uid 1791799999 0 0 0 none" [sN] [dN]).isSome)
  check ctx "V binding: a write after the scan (source position moved) → hold"
    ((forwardBindingHold bind attempt [{ sN with seq := "501" }] [dN]).isSome)
  check ctx "V binding: a write on the target after the scan → hold"
    ((forwardBindingHold bind attempt [sN] [{ dN with seq := "701" }]).isSome)
  check ctx "V binding: source restarted after the scan → hold"
    ((forwardBindingHold bind attempt [{ sN with boot := 1500 }] [dN]).isSome)
  check ctx "V binding: target replaced (new pod UID) after the scan → hold"
    ((forwardBindingHold bind attempt [sN] [{ dN with podUid := "new" }]).isSome)
  check ctx "V binding: target re-seeded (copy / history changed) → hold"
    ((forwardBindingHold bind attempt [sN] [{ dN with copyId := "copy-e:1" }]).isSome
      && (forwardBindingHold bind attempt [sN] [{ dN with masterId := "mid-z" }]).isSome)
  check ctx "V binding: a master added or missing → hold"
    ((forwardBindingHold bind attempt [sN, { sN with pod := "s1" }] [dN]).isSome
      && (forwardBindingHold bind attempt [] [dN]).isSome)
  check ctx "V binding: malformed → hold"
    ((forwardBindingHold "attempt=x|src=|dst=" attempt [sN] [dN]).isSome
      && (forwardBindingHold "garbage" attempt [sN] [dN]).isSome)
  check ctx "migration baseline: serialize/parse round trip; malformed → none"
    (parseBaseline (serializeBaseline base) == some base && parseBaseline "m0 u x 0 1 2 none" == none
      && parseBaseline "" == some [])

private def hasSub (s sub : String) : Bool := (s.splitOn sub).length > 1

open FlareOperator.E2E.Helpers FlareOperator.Flare in
/-- SAF-09 "index served" is judged only by a positive `node sync` answer
    (flare-first-build-no-crashloop): a pending operator is NOT serving. -/
def checkIndexProbe (ctx : Ctx) : IO Unit := do
  let served (raw : String) := classifyIndexProbe raw == .served
  let pending := serializeResponse firstBuildPendingResponse
  let n1 : FlareNode := { serverName := "a-0.svc", serverPort := 12121, role := .Master, state := .Active, partition := 0 }
  let n2 : FlareNode := { serverName := "a-1.svc", serverPort := 12121, role := .Slave, state := .Active, partition := 0 }
  -- negative control: the operator's own pending answer, and its shell wrapping
  check ctx "index probe: the operator's first-build pending answer is NOT served"
    (!served pending)
  check ctx "index probe: pending answer through the probe wrapper is observed as not serving (some false)"
    (indexProbeState (pending ++ "\n\nPROBE_END\n") == some false)
  -- positive control: a normal index answer, with and without nodes
  check ctx "index probe: a normal index answer (NODE lines + END) is served"
    (served (serializeNodeList [n1, n2]))
  check ctx "index probe: an index with no nodes yet (END alone) is served"
    (served "END\r\n")
  check ctx "index probe: a normal answer through the probe wrapper is observed as serving (some true)"
    (indexProbeState (serializeNodeList [n1, n2] ++ "\nPROBE_END\n") == some true)
  -- fail closed
  check ctx "index probe: a bare connect (empty answer) is not served"
    (!served "" && !served "\n")
  check ctx "index probe: a connect with silence through the wrapper is not serving (some false)"
    (indexProbeState "\nPROBE_END\n" == some false)
  check ctx "index probe: SERVER_ERROR of any other kind is not served"
    (!served "SERVER_ERROR out of memory\r\n" && !served "ERROR\r\n")
  check ctx "index probe: an answer without END (cut off / timeout) is not served"
    (!served "NODE a-0.svc 12121 0 0 0 0 1\r\n")
  check ctx "index probe: a garbled or unknown answer is not served"
    (!served "garbage\r\nEND\r\n" && !served "NODE a b c\r\nEND\r\n" && !served "VERSION 1.0\r\n")
  check ctx "index probe: a pending answer followed by END is not served"
    (!served (pending ++ "END\r\n"))
  check ctx "index probe: an unreachable pod or a probe that did not run is not observed (none)"
    (indexProbeState "UNREACHABLE\n" == none && indexProbeState "" == none)

open FlareOperator.K8s.Bridge in
/-- Opt-in cross-cluster snapshot-push switch (default unchanged). -/
def checkSnapshotPushSwitch (ctx : Ctx) : IO Unit := do
  let r : FlareOperator.K8s.ClusterReplicationSpec := { enabled := true, serverName := "dst", mode := "duplicate" }
  let dflt := renderFlaredExtraConf {} (some r)
  check ctx "snapshot-push switch: default renders exactly the old replication block (no new line)"
    (dflt == "cluster-replication = true\ncluster-replication-server-name = dst\ncluster-replication-server-port = 12121\ncluster-replication-mode = duplicate\ncluster-replication-concurrency = 2")
  check ctx "snapshot-push switch: opt-in false renders cluster-replication-snapshot-push = false"
    (renderFlaredExtraConf {} (some { r with snapshotPush := false }) == dflt ++ "\ncluster-replication-snapshot-push = false")
  check ctx "snapshot-push switch: replication off renders only the explicit false (the switch is not rendered)"
    (renderFlaredExtraConf {} none == "cluster-replication = false")
  -- item 1 (2026-10-13): a DESTINATION with replication off but the switch
  -- false renders it (flared then refuses an incoming push)
  -- (the operator renders a disabled replication through the `none` path
  -- with the CR's switch: 05eee82 per-key-only 6 showed the switch dropped
  -- when only the `some` path carried it)
  check ctx "snapshot-push switch: replication OFF with snapshotPush false renders the switch (destination refuses pushes)"
    (renderFlaredExtraConf {} none false == "cluster-replication = false\ncluster-replication-snapshot-push = false")
  check ctx "snapshot-push switch: replication off with the default renders exactly the old line"
    (renderFlaredExtraConf {} none true == "cluster-replication = false")
  -- review 2026-10-13 finding 1: an unreadable source CR stops the plan
  let srcView (push : Bool) : FlareOperator.K8s.FlareClusterView :=
    { metadata := {}, spec := { clusterReplication := { snapshotPush := push } } }
  check ctx "migration plan: an UNREADABLE source CR is an error (no default that accepts pushes), not ({}, true)"
    (match FlareOperator.Migration.Provision.sourceSettings (.error "Forbidden") with
     | .error e => hasSub e "Forbidden" && hasSub e "nothing of the target applied"
     | .ok _ => false)
  check ctx "migration plan: a readable per-key-only source gives the target snapshotPush false"
    (match FlareOperator.Migration.Provision.sourceSettings (.ok (srcView false)) with
     | .ok (_, push) => push == false
     | .error _ => false)
  check ctx "migration plan: a readable default source gives the target the default"
    (match FlareOperator.Migration.Provision.sourceSettings (.ok (srcView true)) with
     | .ok (_, push) => push == true
     | .error _ => false)
  -- FlareMigration gives a per-key-only source's switch to the target
  let plan : FlareOperator.Migration.Provision.TargetPlan := {
    migName := "m", ns := "ns", targetName := "tgt", partitions := 1, replicas := 2,
    persistenceSize := "1Gi", drainSeconds := 30, flaredImage := "f", operatorImage := "o",
    serviceAccount := "sa", rocksdb := {} }
  let pk := { plan with snapshotPush := false }
  check ctx "migration target of a default source: no replication block, the target config is the old one"
    (!hasSub (FlareOperator.Migration.Provision.flareClusterYaml plan) "clusterReplication" &&
     !hasSub (FlareOperator.Migration.Provision.configMapYaml plan) "snapshot-push")
  check ctx "migration target of a per-key-only source: CR carries enabled false + snapshotPush false, its first config refuses pushes"
    (hasSub (FlareOperator.Migration.Provision.flareClusterYaml pk) "\n  clusterReplication:\n    enabled: false\n    snapshotPush: false" &&
     hasSub (FlareOperator.Migration.Provision.configMapYaml pk) "cluster-replication-snapshot-push = false")
  -- the target operator renders the same config from that CR (first SIGHUP a no-op)
  check ctx "migration target config equals what the target operator renders from the target CR (replication off, switch false)"
    (hasSub (FlareOperator.Migration.Provision.configMapYaml pk)
      (String.intercalate "\n    " ((renderFlaredExtraConf {} none false).splitOn "\n")) &&
     !hasSub (FlareOperator.Migration.Provision.configMapYaml pk) "cluster-replication-server-name")

/-- `kubectlApplyStdin` (wal-standby-dial, CI 47836258726): the YAML of a pod whose script holds
    `printf 'a\nb'` reached kubectl with its single quotes eaten and `\n` turned into `n`, so the
    standby's conf was garbage and it never ran. The shell command must hand the YAML over byte for byte. -/
def checkApplyStdin (ctx : Ctx) : IO Unit := do
  let yaml := "args:\n  - |\n      printf 'mode = dial\\nlisten = 0.0.0.0:12131\\n' $cid\n      echo \"it's $x\"\n"
  for sh in ["sh", "bash"] do
    let out ← IO.Process.output { cmd := sh, args := #["-c", FlareOperator.E2E.Helpers.applyStdinShell yaml "cat"] }
    check ctx s!"{sh}: the YAML of a pod script with single quotes and printf escapes reaches the sink unchanged"
      (out.exitCode == 0 && out.stdout == yaml ++ "\n")

/-- The load-writer program, rendered by the harness's own install command, parses as Python and, run against a
    local fake memcached-like server, resolves, connects, sends requests and writes its log and address file. -/
def checkLoadWriterProgram (ctx : Ctx) : IO Unit := do
  let dir := s!"/tmp/lw-unit-{← IO.monoNanosNow}"
  IO.FS.createDirAll dir
  let inst ← IO.Process.output { cmd := "sh", args := #["-c", FlareOperator.E2E.NodeOps.loadWriterInstallCmd (dir ++ "/lw.py")] }
  check ctx "load writer: the rendered program installs and parses as Python (the harness's own install command)"
    (inst.exitCode == 0 && inst.stdout.trim == "LW_OK")
  if inst.exitCode != 0 then return
  let srv := r#"import socket, sys, threading
l = socket.socket()
l.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
l.bind(('127.0.0.1', 0))
open(sys.argv[1], 'w').write(str(l.getsockname()[1]))
l.listen(64)
def h(c):
    f = c.makefile('rb')
    while True:
        ln = f.readline()
        if not ln or ln.startswith(b'quit'):
            break
        if ln.startswith(b'set '):
            f.readline()
            c.sendall(b'STORED\r\n')
    c.close()
while True:
    c, _ = l.accept()
    threading.Thread(target=h, args=(c,), daemon=True).start()
"#
  IO.FS.writeFile (dir ++ "/srv.py") srv
  let run := s!"cd {dir} && (python3 srv.py {dir}/port & echo $! > srv.pid) && for i in 1 2 3 4 5 6 7 8 9 10; do [ -s port ] && break; sleep 0.2; done && (python3 lw.py unit localhost $(cat port) 2 u 50 per-request 0 > out.txt 2>&1 & echo $! > lw.pid) && sleep 3 && touch /tmp/lw-stop-unit && sleep 1.5; kill $(cat srv.pid) 2>/dev/null; rm -f /tmp/lw-stop-unit; cat /tmp/lw-unit-0.log | head -3; tail -n1 /tmp/lw-unit-0.log; cat /tmp/lw-unit-addr-0.txt; cat out.txt"
  let o ← IO.Process.output { cmd := "sh", args := #["-c", run] }
  let ok := FlareOperator.E2E.Helpers.containsSubstr o.stdout "START " && FlareOperator.E2E.Helpers.containsSubstr o.stdout " STORED " && FlareOperator.E2E.Helpers.containsSubstr o.stdout "END "
    && FlareOperator.E2E.Helpers.containsSubstr o.stdout "ADDR host=localhost first=127.0.0.1 last=127.0.0.1 changes=0"
  check ctx s!"load writer: the rendered program resolves, connects, stores against a fake server, writes the log and the address file ({o.stdout.take 300}{o.stderr.take 200})" ok

/-- The `mix` mode of the load writer (the perf-compare load): set:get 1:3, a bounded key space, ~10 % of the keys
    with a 6000-byte value, the rest 100 bytes; a get answers HIT or MISS, which count as acknowledged, and the
    log parses back with the sequence and END marker the harness insists on. -/
def checkLoadWriterMix (ctx : Ctx) : IO Unit := do
  let dir := s!"/tmp/lw-unit-mix-{← IO.monoNanosNow}"
  IO.FS.createDirAll dir
  let inst ← IO.Process.output { cmd := "sh", args := #["-c", FlareOperator.E2E.NodeOps.loadWriterInstallCmd (dir ++ "/lw.py")] }
  if inst.exitCode != 0 then
    check ctx "load writer mix: the program installs" false
    return
  let srv := r#"import socket, sys, threading
store = {}
l = socket.socket()
l.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
l.bind(('127.0.0.1', 0))
open(sys.argv[1], 'w').write(str(l.getsockname()[1]))
l.listen(64)
def h(c):
    f = c.makefile('rb')
    while True:
        ln = f.readline()
        if not ln or ln.startswith(b'quit'):
            break
        p = ln.split()
        if p[0] == b'set':
            store[p[1]] = f.read(int(p[4]) + 2)[:-2]
            c.sendall(b'STORED\r\n')
        elif p[0] == b'get':
            v = store.get(p[1])
            c.sendall(b'END\r\n' if v is None else b'VALUE ' + p[1] + b' 0 ' + str(len(v)).encode() + b'\r\n' + v + b'\r\nEND\r\n')
    c.close()
while True:
    c, _ = l.accept()
    threading.Thread(target=h, args=(c,), daemon=True).start()
"#
  IO.FS.writeFile (dir ++ "/srv.py") srv
  let run := s!"cd {dir} && (python3 srv.py {dir}/port & echo $! > srv.pid) && for i in 1 2 3 4 5 6 7 8 9 10; do [ -s port ] && break; sleep 0.2; done && (python3 lw.py unitmix 127.0.0.1 $(cat port) 2 u 200 mix 0 40 > out.txt 2>&1 & echo $! > lw.pid) && sleep 3 && touch /tmp/lw-stop-unitmix && sleep 1.5; kill $(cat srv.pid) 2>/dev/null; rm -f /tmp/lw-stop-unitmix; cat /tmp/lw-unitmix-0.log; cat out.txt"
  let o ← IO.Process.output { cmd := "sh", args := #["-c", run] }
  match FlareOperator.E2E.NodeOps.parseLoadLog 0 o.stdout with
  | .error why => check ctx s!"load writer mix: the log is accepted by the harness's parser ({why}; {o.stderr.take 200})" false
  | .ok (rs, _) =>
    let sets := rs.filter (·.reply == "STORED")
    let hits := rs.filter (·.reply == "HIT")
    let big := sets.filter (·.value == "s6000")
    let small := sets.filter (·.value == "s100")
    check ctx s!"load writer mix: {rs.length} requests, {sets.length} sets, {hits.length} hits; every request acknowledged (STORED, HIT or MISS)"
      (rs.length > 100 && rs.all (·.ack) && !hits.isEmpty)
    check ctx s!"load writer mix: about one request in four is a set ({sets.length}/{rs.length}) and sets carry 6000 or 100 bytes ({big.length}/{small.length})"
      (sets.length * 5 > rs.length && sets.length * 3 < rs.length && !big.isEmpty && !small.isEmpty && big.length + small.length == sets.length
        && big.length * 4 < small.length)
    let keys := (rs.map (·.key)).eraseDups
    check ctx s!"load writer mix: the key space is bounded (at most 40 keys per worker, {keys.length} seen)" (keys.length ≤ 80)
    check ctx "load writer mix: a HIT and a MISS are acknowledged replies, a TIMEOUT is not"
      ({ w := 0, n := 1, key := "k", value := "g100", reply := "HIT", t0 := 0, t1 := 0, peer := "-", m0 := 0, m1 := 0 : FlareOperator.E2E.NodeOps.LoadRec }.ack
       && { w := 0, n := 1, key := "k", value := "g100", reply := "MISS", t0 := 0, t1 := 0, peer := "-", m0 := 0, m1 := 0 : FlareOperator.E2E.NodeOps.LoadRec }.ack
       && !{ w := 0, n := 1, key := "k", value := "g100", reply := "TIMEOUT", t0 := 0, t1 := 0, peer := "-", m0 := 0, m1 := 0 : FlareOperator.E2E.NodeOps.LoadRec }.ack)

end FlareOperator.UnitTests

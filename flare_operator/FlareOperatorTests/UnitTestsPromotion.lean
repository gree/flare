/-
  UnitTestsPromotion.lean — promotion evidence, source eligibility: a part of the checks of UnitTests.lean,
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

-- ─── promotion by reason (decision 2026-10-08) ────────────────────────────

def checkPromotionEvidence (ctx : Ctx) : IO Unit := do
  let base := "STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u:1\r\nSTAT reconstruction_boot_id 7\r\nSTAT curr_items 60\r\nSTAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\n"
  let reply := fun (extra : String) => some (base ++ extra ++ "END\r\n")
  let obs : PromotionEvidence.Observed := {
    mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false
    lastMasterHistory := some ("M", "2:e") }
  let cls := fun (r : Option String) (o : PromotionEvidence.Observed) => PromotionEvidence.classify r o
  -- the PAIR: the same copy, the same history; only whether a copy is in flight differs
  check ctx "promotion by reason: a healthy copy of the last master's history, merely behind (R3 not bound) is LAGGING — a last resort may seat it"
    (cls (reply "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\n") { obs with mapPrepare := true, mapActive := false } == .lagging)
  check ctx "promotion by reason: the same copy while a rebuild is in flight is FORBIDDEN, wait or not"
    (match cls (some ((base.replace "rebuild_in_flight 0" "rebuild_in_flight 1") ++ "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\nEND\r\n")) { obs with mapPrepare := true, mapActive := false } with
      | .forbidden _ => true | _ => false)
  check ctx "promotion by reason: a merging dump left part-way, identity disagreement, quarantine, needs_rebuild are FORBIDDEN"
    ((match cls (some ((base.replace "rocksdb_copy_partial 0" "rocksdb_copy_partial 1") ++ "END\r\n")) obs with | .forbidden _ => true | _ => false)
      && (match cls (some ((base.replace "rocksdb_copy_identity_consistent 1" "rocksdb_copy_identity_consistent 0") ++ "END\r\n")) obs with | .forbidden _ => true | _ => false)
      && (match cls (some ((base.replace "rocksdb_quarantined 0" "rocksdb_quarantined 1") ++ "END\r\n")) obs with | .forbidden _ => true | _ => false)
      && (match cls (reply "STAT repl_read_source_state needs_rebuild\r\nSTAT repl_read_source_eligible 0\r\n") { obs with partitionHasMaster := true } with | .forbidden _ => true | _ => false))
  -- user decision 2026-10-09: the ex-master came back EMPTY; the healthy
  -- copy of the recorded history, merely behind, is the one to promote
  let nr := fun (extra : String) => reply ("STAT repl_read_source_state needs_rebuild\r\nSTAT repl_read_source_eligible 0\r\n" ++ extra)
  let vsEmpty := "STAT repl_read_source_reason history differs: copy 2:e, master n-0.svc:12121 5:fresh\r\n"
  check ctx "needs_rebuild (1): R3 compared the copy with a DIFFERENT, later history (the empty returning ex-master); the copy is the recorded last master's: LAGGING (last resort, NOT LOSS-FREE)"
    (cls (nr vsEmpty) obs == .lagging
      && cls (nr "STAT repl_read_source_reason lineage differs: copy M, master n-0.svc:12121 Z\r\n") obs == .lagging)
  check ctx "needs_rebuild (2): the same shape with an unhealthy or unfinished copy stays FORBIDDEN (partial, quarantine, identity, switch unresolved, in flight, parked, running, corrupted, follow apply error)"
    ([("rocksdb_copy_partial 0", "rocksdb_copy_partial 1"), ("rocksdb_quarantined 0", "rocksdb_quarantined 1"),
      ("rocksdb_copy_identity_consistent 1", "rocksdb_copy_identity_consistent 0"), ("rebuild_in_flight 0", "rebuild_in_flight 1")].all (fun (a, b) =>
        match cls (some ((base.replace a b) ++ "STAT repl_read_source_state needs_rebuild\r\n" ++ vsEmpty ++ "END\r\n")) obs with | .forbidden _ => true | _ => false)
      && ["STAT rocksdb_switch_unresolved 1\r\n", "STAT rebuild_parked 1\r\n", "STAT reconstruction_current_state running\r\n",
          "STAT rocksdb_corrupted 1\r\n", "STAT repl_follow_last_reason apply_error\r\n", "STAT repl_follow_last_reason generations_unavailable\r\n"].all (fun x =>
        match cls (nr (vsEmpty ++ x)) obs with | .forbidden _ => true | _ => false))
  check ctx "needs_rebuild: compared with the RECORDED history itself, or the copy is not the recorded history = FORBIDDEN (a real divergence)"
    ((match cls (nr "STAT repl_read_source_reason history differs: copy 2:e, master n-1.svc:12121 2:e\r\n") obs with | .forbidden _ => true | _ => false)
      && (match cls (some ((base.replace "rocksdb_source_epoch 2:e" "rocksdb_source_epoch 1:old") ++ "STAT repl_read_source_state needs_rebuild\r\n" ++ vsEmpty ++ "END\r\n")) obs with | .forbidden _ => true | _ => false))
  check ctx "needs_rebuild: no recorded history, or a reason that does not name what was compared = UNKNOWN (held), never empty or lagging"
    ((match cls (nr vsEmpty) { obs with lastMasterHistory := none, isLastMasterHolder := true } with | .unknown _ => true | _ => false)
      && (match cls (nr "STAT repl_read_source_reason something else\r\n") obs with | .unknown _ => true | _ => false)
      && (match cls (nr "") obs with | .unknown _ => true | _ => false))
  check ctx "promotion by reason: re-validation against a PRESENT master is forbidden; the master's going does not turn it into a pass — only the RECORDED last master's history is lagging"
    ((match cls (reply "STAT repl_read_source_state revalidating\r\nSTAT repl_read_source_eligible 0\r\n") { obs with partitionHasMaster := true } with | .forbidden _ => true | _ => false)
      && cls (reply "STAT repl_read_source_state revalidating\r\nSTAT repl_read_source_eligible 0\r\n") obs == .lagging
      && (match cls (reply "STAT repl_read_source_state revalidating\r\nSTAT repl_read_source_eligible 0\r\n") { obs with lastMasterHistory := none, isLastMasterHolder := true } with | .unknown _ => true | _ => false)
      && (match cls (some ((base.replace "rocksdb_source_epoch 2:e" "rocksdb_source_epoch 9:x") ++ "STAT repl_read_source_state revalidating\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n")) obs with | .forbidden _ => true | _ => false))
  check ctx "promotion by reason: a parked rebuild or a running reconstruction is FORBIDDEN (the copy was never completed)"
    ((match cls (reply "STAT repl_read_source_eligible 0\r\nSTAT rebuild_parked 1\r\n") obs with | .forbidden _ => true | _ => false)
      && (match cls (reply "STAT repl_read_source_eligible 0\r\nSTAT reconstruction_current_state running\r\n") obs with | .forbidden _ => true | _ => false))
  check ctx "promotion by reason: at commit the candidate is classified AGAIN — the same process and copy turning forbidden, or eligible turning lagging, aborts"
    ((PromotionEvidence.reclassifyAllows .eligible .eligible).1
      && (PromotionEvidence.reclassifyAllows .lagging .lagging).1
      && !(PromotionEvidence.reclassifyAllows .lagging (cls (some ((base.replace "rebuild_in_flight 0" "rebuild_in_flight 1") ++ "STAT repl_read_source_eligible 0\r\nEND\r\n")) obs)).1
      && !(PromotionEvidence.reclassifyAllows .eligible (cls (reply "STAT repl_read_source_state revalidating\r\nSTAT repl_read_source_eligible 0\r\n") obs)).1
      && !(PromotionEvidence.reclassifyAllows .eligible .lagging).1)
  check ctx "promotion by reason: another history, or no record of the last master's, is UNKNOWN (held) — the ex-master's own copy is NOT presumed known (it may have come back empty)"
    ((match cls (some ((base.replace "rocksdb_source_epoch 2:e" "rocksdb_source_epoch 9:x") ++ "STAT repl_read_source_eligible 0\r\nEND\r\n")) obs with | .forbidden _ => true | _ => false)
      && (match cls (reply "STAT repl_read_source_eligible 0\r\n") { obs with lastMasterHistory := none } with | .unknown _ => true | _ => false)
      && (match cls (reply "STAT repl_read_source_eligible 0\r\n") { obs with lastMasterHistory := none, isLastMasterHolder := true } with | .unknown _ => true | _ => false))
  check ctx "promotion by reason: unreadable or incomplete is UNKNOWN; a bound eligible Active copy is ELIGIBLE while its partition HAS a master"
    ((match cls none obs with | .unknown _ => true | _ => false)
      && (match cls (some base) obs with | .unknown _ => true | _ => false)
      && cls (reply "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\n") { obs with partitionHasMaster := true } == .eligible)
  -- history-tracking 10 (38687661051): the PAIR — the same bound R3 reading
  -- is eligible against a present master and NOT once the partition is
  -- masterless (a stale binding: R3 keeps it while its master is unreachable)
  let bound := reply "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT repl_follow_last_reason peer_unreachable\r\n"
  check ctx "history-tracking 10: a STALE R3 eligible (masterless partition) is not eligible — the recorded last master's history = LAGGING (held, logged last resort only)"
    (cls bound obs == .lagging && cls bound { obs with partitionHasMaster := true } == .eligible)
  check ctx "history-tracking 10: a stale R3 eligible with NO recorded history, or no reported history, is UNKNOWN (held) — being disconnected is not by itself 'same history'"
    ((match cls bound { obs with lastMasterHistory := none } with | .unknown _ => true | _ => false)
      && (match cls (some ((base.replace "STAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\n" "") ++ "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nEND\r\n")) obs with | .unknown _ => true | _ => false))
  check ctx "history-tracking 10: a stale R3 eligible does not override FORBIDDEN (another history = rejoining; rebuild in flight; partial; quarantine)"
    ((match cls (some ((base.replace "rocksdb_source_epoch 2:e" "rocksdb_source_epoch 9:x") ++ "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nEND\r\n")) obs with | .forbidden _ => true | _ => false)
      && [("rebuild_in_flight 0", "rebuild_in_flight 1"), ("rocksdb_copy_partial 0", "rocksdb_copy_partial 1"), ("rocksdb_quarantined 0", "rocksdb_quarantined 1")].all (fun (a, b) =>
        match cls (some ((base.replace a b) ++ "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nEND\r\n")) obs with | .forbidden _ => true | _ => false))
  check ctx "history-tracking 10: at commit the stale-eligible copy is classified the same way (lagging = lagging); a non-reading pass refuses it (commitTimeAllows)"
    ((PromotionEvidence.reclassifyAllows (cls bound obs) (cls bound obs)).1
      && !(PromotionEvidence.reclassifyAllows .eligible (cls bound obs)).1
      && !PromotionEvidence.commitTimeAllows (cls bound obs))
  check ctx "promotion by reason: LEGACY is not unconditional — Prepare, NotReady or a running reconstruction is not legacy-promotable"
    (cls (some "STAT curr_items 60\r\nEND\r\n") { obs with mapActive := true, podReady := true } == .legacy
      && (match cls (some "STAT curr_items 60\r\nEND\r\n") { obs with mapPrepare := true, mapActive := false } with | .unknown _ => true | _ => false)
      && (match cls (some "STAT curr_items 60\r\nEND\r\n") { obs with podReady := false } with | .unknown _ => true | _ => false)
      && (match cls (some "STAT curr_items 60\r\nSTAT reconstruction_current_state running\r\nEND\r\n") obs with | .forbidden _ => true | _ => false))
  check ctx "promotion by reason: a backend without copy evidence (tch) is decided by the narrow legacy rule, not held as unknown"
    (cls (some "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\nSTAT curr_items 60\r\nEND\r\n") { obs with lastMasterHistory := none } == .legacy
      && cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT curr_items 60\r\nEND\r\n") { obs with partitionHasMaster := true } == .eligible
      -- masterless: the stale R3 binding is not used; the narrow legacy rule decides (tch has no WAL follower)
      && cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT curr_items 60\r\nEND\r\n") obs == .legacy
      && (match cls (some "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\nSTAT curr_items 60\r\nEND\r\n") { obs with mapPrepare := true, mapActive := false } with | .unknown _ => true | _ => false)
      && (match cls (some "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state needs_rebuild\r\nSTAT curr_items 60\r\nEND\r\n") obs with | .forbidden _ => true | _ => false))
  check ctx "promotion by reason (review 2026-10-08): the ONLY unread promotion is the first master of a partition no copy has held"
    (PromotionEvidence.firstMasterOfNewPartition true [(true, 0, -1), (true, 0, -1)] 1
      && !PromotionEvidence.firstMasterOfNewPartition true [(true, 0, -1), (true, 1, -1)] 1
      && !PromotionEvidence.firstMasterOfNewPartition true [(true, 0, -1), (false, -1, 1)] 1
      && !PromotionEvidence.firstMasterOfNewPartition false [(true, 0, -1)] 1
      && !PromotionEvidence.firstMasterOfNewPartition true [] (-1))
  check ctx "promotion by reason: an existing copy read at commit passes only as a normal promotion (not lagging, forbidden or unknown)"
    (PromotionEvidence.commitTimeAllows .eligible && PromotionEvidence.commitTimeAllows .legacy
      && !PromotionEvidence.commitTimeAllows .lagging && !PromotionEvidence.commitTimeAllows (.forbidden "x")
      && !PromotionEvidence.commitTimeAllows (.unknown "x"))
  -- review 2026-10-08 (counterexamples run with lake env lean --stdin)
  let rv := { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false, lastMasterHistory := none : PromotionEvidence.Observed }
  check ctx "promotion by reason (review CE-a): quarantined / part-way markers are FORBIDDEN before any legacy rule (not legacy)"
    (match cls (some "STAT rocksdb_quarantined 1\r\nSTAT rocksdb_copy_partial 1\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .forbidden _ => true | _ => false)
  check ctx "promotion by reason (review CE-b): a running reconstruction is FORBIDDEN even with eligible=1 and no copy evidence (tch)"
    (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT reconstruction_current_state running\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .forbidden _ => true | _ => false)
  check ctx "promotion by reason (review CE-c): a reported but INVALID value is UNKNOWN, not read as unreported"
    (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_copy_id copy-1\r\nSTAT rocksdb_copy_identity_consistent invalid\r\nSTAT rocksdb_copy_partial invalid\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .unknown _ => true | _ => false)
  check ctx "promotion by reason: an invalid eligible / state / items / running value is UNKNOWN; a parked rebuild is FORBIDDEN on tch and legacy-shaped replies too"
    ((match cls (some "STAT repl_read_source_eligible yes\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .unknown _ => true | _ => false)
      && (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state bogus\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .unknown _ => true | _ => false)
      && (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT curr_items x\r\nEND\r\n") rv with | .unknown _ => true | _ => false)
      && (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT reconstruction_current_state walking\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .unknown _ => true | _ => false)
      && (match cls (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rebuild_parked 1\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .forbidden _ => true | _ => false)
      && (match cls (some "STAT rebuild_in_flight 1\r\nSTAT curr_items 60\r\nEND\r\n") rv with | .forbidden _ => true | _ => false))
  check ctx "promotion by reason: a reply with ANY newer key is never downgraded to legacy (a lone rocksdb_copy_id is not legacy)"
    (cls (some "STAT rocksdb_copy_id c:1\r\nSTAT curr_items 60\r\nEND\r\n") rv != .legacy
      && cls (some "STAT curr_items 60\r\nEND\r\n") rv == .legacy)
  check ctx "promotion by reason (review P1): an unresolved copy switch is FORBIDDEN; an invalid value for it is unknown"
    ((match cls (reply "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_switch_unresolved 1\r\n") obs with | .forbidden _ => true | _ => false)
      && (match cls (reply "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_switch_unresolved x\r\n") obs with | .unknown _ => true | _ => false))
  -- round 2: the real older RocksDB formats stay legacy
  let rc56 := "STAT curr_items 60\r\nSTAT rocksdb_master_id old-master-id\r\nSTAT rocksdb_repl_last_lsn 12\r\nSTAT rocksdb_latest_sequence_number 12\r\nEND\r\n"
  let rc65 := "STAT curr_items 60\r\nSTAT reconstruction_boot_id 9\r\nSTAT reconstruction_current_state succeeded\r\nSTAT rocksdb_master_id old-master-id\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT rocksdb_incarnation 1\r\nEND\r\n"
  check ctx "promotion by reason (review round 2): a v0.1.0-rc56 / rc65-shaped RocksDB reply (master id, source epoch, reconstruction state — no R3 or copy-retention key) is LEGACY when Active, Ready, idle"
    (cls (some rc56) rv == .legacy && cls (some "STAT rocksdb_master_id old-master-id\r\nSTAT curr_items 60\r\nEND\r\n") rv == .legacy
      && cls (some rc65) rv == .legacy)
  check ctx "promotion by reason (review round 2): ... but an rc65 reply with a running reconstruction is FORBIDDEN, and Prepare / NotReady stay unknown"
    ((match cls (some (rc65.replace "succeeded" "running")) rv with | .forbidden _ => true | _ => false)
      && (match cls (some rc65) { rv with mapPrepare := true, mapActive := false } with | .unknown _ => true | _ => false)
      && (match cls (some rc65) { rv with podReady := false } with | .unknown _ => true | _ => false))
  -- round 2: the restarted-promotion timeline (copy-identity 11), pure
  let vk := "n-0.c-nodes.ns.svc.cluster.local:12121"
  let opOk := s!"2026-10-08T04:31:10.865924356Z [flare-operator] PROMOTION EVIDENCE (by reason, this pass): [{vk}=eligible [boot 77]]\n2026-10-08T04:31:19.227312668Z [flare-operator] PROMOTION committed: [{vk} (pod incarnation)]\n"
  let flOk := "2026-10-08T04:31:08.269441822Z [NTC] storage open\n2026-10-08T04:31:08.271249906Z [NTC] read source BOUND to m\n2026-10-08T04:31:08.272974136Z [NTC] node activated\n"
  let tl := fun (o f b : String) => match FlareOperator.E2E.PromotionTimeline.judge o f vk b with | .ok _ => true | .error _ => false
  check ctx "timeline (review round 2): fresh eligible evidence of the current process, read after its activation and binding and before the commit, passes"
    (tl opOk flOk "77")
  check ctx "timeline (review round 2): lines WITHOUT timestamps are not accepted"
    (!tl s!"[flare-operator] PROMOTION EVIDENCE (by reason, this pass): [{vk}=eligible [boot 77]]\n[flare-operator] PROMOTION committed: [{vk}]\n" flOk "77"
      && !tl opOk "[NTC] read source BOUND to m\n[NTC] node activated\n" "77")
  check ctx "timeline (review round 2): a reading logged only AFTER the commit is not accepted"
    (!tl s!"2026-10-08T04:31:19.227312668Z [flare-operator] PROMOTION committed: [{vk}]\n2026-10-08T04:31:20.000000000Z [flare-operator] PROMOTION EVIDENCE (by reason, this pass): [{vk}=eligible [boot 77]]\n" flOk "77")
  check ctx "timeline (review round 2): an activation/binding AFTER the reading (the reading was of an earlier process), a missing activation, or another boot id is not accepted"
    (!tl opOk "2026-10-08T04:31:12.000000000Z [NTC] read source BOUND to m\n2026-10-08T04:31:12.100000000Z [NTC] node activated\n" "77"
      && !tl opOk "2026-10-08T04:31:08.271249906Z [NTC] read source BOUND to m\n" "77"
      && !tl opOk flOk "78")
  let hoEl := s!"2026-10-08T04:31:10.000000000Z [flare-operator] PROMOTION EVIDENCE (handover demote, the successor's own R3 reading): {vk}=eligible [boot 77] binding u|77|c\n"
  let hoLag := fun (boot : String) => s!"2026-10-08T04:31:15.000000000Z [flare-operator] PROMOTION EVIDENCE (read at commit, a pass that did not read the candidates): {vk}=lagging (same history) [boot {boot}]\n2026-10-08T04:31:15.100000000Z [flare-operator] promotion of {vk}: lagging (same history) at commit, accepted for an ordered handover whose drain was proven clean\n2026-10-08T04:31:16.000000000Z [flare-operator] PROMOTION committed: [{vk}]\n"
  check ctx "timeline (a8b9793 matrix, SAF-08): an ordered handover's lagging commit read stands on the eligible demote-time reading of the same boot"
    (tl (hoEl ++ hoLag "77") flOk "77")
  check ctx "timeline: ... but not without an eligible reading of that boot before it, nor when the commit read another boot, nor without the handover acceptance"
    (!tl (hoLag "77") flOk "77"
      && !tl (hoEl.replace "boot 77" "boot 76" ++ hoLag "77") flOk "77"
      && !tl (hoEl ++ hoLag "78") flOk "77"
      && !tl (hoEl ++ (hoLag "77").replace "accepted for an ordered handover" "x") flOk "77")
  check ctx "timeline (review round 2): timestamps of different precision compare as instants, not as text"
    (FlareOperator.E2E.PromotionTimeline.parseTs "2026-10-08T04:31:08.5Z x" == some ("2026-10-08T04:31:08.500000000", "x")
      && FlareOperator.E2E.PromotionTimeline.parseTs "[flare-operator] x" == none
      && FlareOperator.E2E.PromotionTimeline.parseTs "2026-10-08T04:31:08Z x" == some ("2026-10-08T04:31:08.000000000", "x"))
  -- topology-authority test 8 (CI 48990037068): the merged timeline and its verdict
  check ctx "authority timeline: epoch milliseconds, across a day and a leap-year boundary"
    (FlareOperator.E2E.AuthorityTimeline.toMs "1970-01-01T00:00:01.500000000" == some 1500
      && (FlareOperator.E2E.AuthorityTimeline.toMs "2026-12-13T00:00:00.100000000").bind (fun b => (FlareOperator.E2E.AuthorityTimeline.toMs "2026-12-12T23:59:59.900000000").map (b - ·)) == some 200
      && (FlareOperator.E2E.AuthorityTimeline.toMs "2024-03-01T00:00:00.000000000").bind (fun b => (FlareOperator.E2E.AuthorityTimeline.toMs "2024-02-28T00:00:00.000000000").map (b - ·)) == some (2 * 86400000))
  let opS := "2026-12-12T10:00:05.000000000Z [flare-operator] TEST BARRIER: released (v7)\n2026-12-12T10:00:00.000000000Z [flare-operator] TEST BARRIER: holding (v7)\nno stamp here\n"
  let mg := FlareOperator.E2E.AuthorityTimeline.merge [("op", opS), ("pod", "2026-12-12T10:00:03.500Z [NTC] x\n")]
  check ctx "authority timeline: streams merge in time order and unstamped lines are dropped"
    (mg.map (·.1) == ["2026-12-12T10:00:00.000000000", "2026-12-12T10:00:03.500000000", "2026-12-12T10:00:05.000000000"]
      && mg.length == 3)
  check ctx "authority timeline: the excerpt keeps only lines within the window of the pivot"
    ((FlareOperator.E2E.AuthorityTimeline.excerpt mg "2026-12-12T10:00:04.000000000" 1).length == 2
      && (FlareOperator.E2E.AuthorityTimeline.excerpt mg "2026-12-12T10:00:04.000000000" 5).length == 3
      && (FlareOperator.E2E.AuthorityTimeline.excerpt mg "not a timestamp" 5).isEmpty)
  let ops := fun (xs : List String) => (FlareOperator.E2E.AuthorityTimeline.merge [("op", String.intercalate "\n" xs)])
  let fenceLine := "2026-12-12T10:00:05.100Z [flare-operator] LEASE FENCE: the lease was not confirmed — suppressing topology broadcast (v6 → v7); held for retry"
  let relLine := "2026-12-12T10:00:05.000Z [flare-operator] TEST BARRIER: released (v7)"
  let lostLine := fun (t : String) => s!"2026-12-12T10:00:{t}Z [flare-operator] LOST LEASE -- exiting (another holder has the lease)"
  let vd := fun (xs : List String) => FlareOperator.E2E.AuthorityTimeline.verdict (ops xs) 7
  let has := fun (hay n : String) => (hay.splitOn n).length > 1
  let AT := fun (log : String) => FlareOperator.E2E.AuthorityTimeline.heldPassFenced log 7
  check ctx "authority check: the fence and the held version on ONE line pass"
    (AT "x\n[flare-operator] LEASE FENCE: suppressing topology broadcast (v6 → v7); held for retry\ny")
  check ctx "authority check: the fence and the held version on SEPARATE lines are rejected (review of 8773f6ae)"
    (!AT "[flare-operator] LEASE FENCE: suppressing topology broadcast (v5 → v6)\n[flare-operator] topology changed (v6 → v7), broadcasting")
  check ctx "authority check: a re-send of the committed map (v7 → v7) is not the held pass's fence"
    (!AT "[flare-operator] LEASE FENCE: suppressing topology broadcast (v7 → v7)")
  check ctx "authority check: a fence of another version is rejected"
    (!AT "[flare-operator] LEASE FENCE: suppressing topology broadcast (v6 → v70)")
  let far := fun (xs : List String) => FlareOperator.E2E.AuthorityTimeline.fenceAfterRelease (ops xs) 7
  check ctx "authority check: the held pass's fence after its release is accepted; before it, rejected; no release, unknown"
    (far [relLine, fenceLine] == some true
      && far ["2026-12-12T10:00:04.000Z [flare-operator] LEASE FENCE: suppressing topology broadcast (v6 → v7)", relLine] == some false
      && far [fenceLine] == none)
  let fenceAt := fun (t : String) => s!"2026-12-12T10:00:05.{t}Z [flare-operator] LEASE FENCE: suppressing topology broadcast (v6 → v7); held for retry"
  let relAt := fun (t : String) => s!"2026-12-12T10:00:05.{t}Z [flare-operator] TEST BARRIER: released (v7)"
  check ctx "authority check: within one millisecond, a fence BEFORE the release (by nanoseconds) is rejected"
    (far [fenceAt "000100200", relAt "000100900"] == some false)
  check ctx "authority check: within one millisecond, a fence AFTER the release (by nanoseconds) is accepted"
    (far [relAt "000100200", fenceAt "000100900"] == some true)
  check ctx "authority check: a fence with the same stamp as the release does not show the order and is rejected"
    (far [relAt "000100500", fenceAt "000100500"] == some false)
  check ctx "authority verdict: a fence for the held version is reported as logged"
    (has (vd [relLine, fenceLine]) "fence for v7 logged")
  check ctx "authority verdict: LOST LEASE before the release names the keeper race, not a pass that failed to fence"
    (has (vd [lostLine "04.000", relLine]) "BEFORE the release")
  check ctx "authority verdict: released and no fence, no loss: the pass did not fence"
    (has (vd [relLine]) "the pass did not fence")
  check ctx "authority verdict: released, then lost the lease, still no fence line: reported as a missing fence line"
    (has (vd [relLine, lostLine "06.000"]) "did not log the fence")
  check ctx "authority verdict: a fence for another version is not accepted"
    (has (FlareOperator.E2E.AuthorityTimeline.verdict (ops [relLine, fenceLine.replace "v7" "v9"]) 7) "the pass did not fence")
  check ctx "authority verdict: an empty stream says so"
    (has (vd []) "missing")
  let idle := PromotionEvidence.successorIdle
  check ctx "rolling / node guard (review of ba85535): a caught-up successor is idle by its own markers and R3 eligible, or a pre-R3 flared holding data"
    (idle (some "STAT repl_read_source_eligible 1\r\nSTAT curr_items 5\r\nEND\r\n")
      && idle (some "STAT curr_items 5\r\nSTAT reconstruction_current_state succeeded\r\nEND\r\n"))
  check ctx "rolling / node guard (review of ba85535): a reconstruction running, a rebuild in flight or parked, eligible 0, empty, incomplete or unreadable is not a caught-up successor"
    (!idle (some "STAT curr_items 5\r\nSTAT reconstruction_current_state running\r\nEND\r\n")
      && !idle (some "STAT curr_items 5\r\nSTAT rebuild_in_flight 1\r\nEND\r\n")
      && !idle (some "STAT repl_read_source_eligible 1\r\nSTAT rebuild_in_flight 1\r\nEND\r\n")
      && !idle (some "STAT repl_read_source_eligible 1\r\nSTAT rebuild_parked 1\r\nEND\r\n")
      && !idle (some "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state revalidating\r\nEND\r\n")
      && !idle (some "STAT repl_read_source_eligible 0\r\nEND\r\n")
      && !idle (some "STAT curr_items 0\r\nEND\r\n")
      && !idle (some "STAT reconstruction_current_state succeeded\r\nEND\r\n")
      && !idle (some "STAT repl_read_source_eligible 1\r\n")
      && !idle none)
  let fullB := PromotionEvidence.bindingOf (some "u") (some "STAT reconstruction_boot_id 7\r\nSTAT rocksdb_copy_id c:1\r\nEND\r\n")
  check ctx "handover / node guard / rolling master delete (review of ba85535): only eligible with a complete binding; legacy, lagging, empty or an incomplete identity is refused"
    (PromotionEvidence.handoverAccepts .eligible fullB
      && !PromotionEvidence.handoverAccepts .legacy fullB
      && !PromotionEvidence.handoverAccepts .lagging fullB
      && !PromotionEvidence.handoverAccepts .empty fullB
      && !PromotionEvidence.handoverAccepts .eligible { fullB with copyId := none })
  check ctx "handover precheck: a legacy reply holding data classifies legacy (refused), and with a reconstruction running it is forbidden (refused)"
    (let rv : PromotionEvidence.Observed := { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := true, lastMasterHistory := none }
     let legacyReply := "STAT curr_items 5\r\nSTAT reconstruction_current_state succeeded\r\nEND\r\n"
     PromotionEvidence.classify (some legacyReply) rv == .legacy
       && !PromotionEvidence.handoverAccepts (PromotionEvidence.classify (some legacyReply) rv) (PromotionEvidence.bindingOf (some "u") (some legacyReply))
       && (match PromotionEvidence.classify (some (legacyReply.replace "succeeded" "running")) rv with | .forbidden _ => true | _ => false))
  check ctx "handover binding (review of ba85535): complete only with pod UID, boot id and copy id all reported"
    ((PromotionEvidence.bindingOf (some "u") (some "STAT reconstruction_boot_id 7\r\nSTAT rocksdb_copy_id c:1\r\nEND\r\n")).complete
      && !(PromotionEvidence.bindingOf (some "u") (some "STAT reconstruction_boot_id 7\r\nEND\r\n")).complete
      && !(PromotionEvidence.bindingOf (some "u") (some "STAT rocksdb_copy_id c:1\r\nEND\r\n")).complete
      && !(PromotionEvidence.bindingOf none (some "STAT reconstruction_boot_id 7\r\nSTAT rocksdb_copy_id c:1\r\nEND\r\n")).complete
      && !(PromotionEvidence.bindingOf (some "u") (some "STAT reconstruction_boot_id 7\r\nSTAT rocksdb_copy_id \r\nEND\r\n")).complete)
  let b := PromotionEvidence.bindingOf (some "uid-1") (reply "")
  check ctx "promotion by reason: the commit refuses when the pod, the flared process or the copy changed since the reading, or it was not read"
    ((PromotionEvidence.commitAllows (some .eligible) b b).1
      && !(PromotionEvidence.commitAllows (some .eligible) b { b with podUid := some "uid-2" }).1
      && !(PromotionEvidence.commitAllows (some .eligible) b { b with bootId := some "8" }).1
      && !(PromotionEvidence.commitAllows (some .eligible) b { b with copyId := some "u:2" }).1
      && !(PromotionEvidence.commitAllows none b b).1
      && !(PromotionEvidence.commitAllows (some (.forbidden "x")) b b).1)

-- ─── R3: source eligibility (operator side) ──────────────────────────────

open FlareOperator.SourceEligibility in
def checkSourceEligibility (ctx : Ctx) : IO Unit := do
  check ctx "R3: a slave reporting eligible=0 is withheld from promotion; eligible=1 and an explicit pre-R3 reply are not"
    (withheld [("a", .eligible 0), ("b", .eligible 1), ("c", .legacy)] == ["a"])
  check ctx "R3 (decision 2026-10-07): an unreadable or incomplete reply is WITHHELD this pass"
    (withheld [("a", .unknown), ("b", .eligible 1)] == ["a"]
      && classifyReply none == .unknown
      && classifyReply (some "STAT repl_read_source_eligible 1\r\n") == .unknown)
  check ctx "R3: a complete reply is classified by its keys; legacy only when it EXPLICITLY predates R3"
    (classifyReply (some "STAT repl_read_source_eligible 1\r\nEND\r\n") == .eligible 1
      && classifyReply (some "STAT repl_read_source_eligible 0\r\nEND\r\n") == .eligible 0
      && classifyReply (some "STAT curr_items 5\r\nEND\r\n") == .legacy
      && classifyReply (some "STAT rocksdb_copy_id u:1\r\nEND\r\n") == .unknown
      && classifyReply (some "STAT repl_read_source_state revalidating\r\nEND\r\n") == .unknown)
  check ctx "R3: a promotion is possible with a masterless partition, a missing pod, an unhealthy node or a terminating master"
    (promotionRisk true false [] [] [] && promotionRisk false true [] [] []
      && promotionRisk false false ["x"] [] [] && promotionRisk false false [] ["m"] ["m"])
  check ctx "R3: a terminating SLAVE alone or a healthy cluster is not a promotion pass"
    (!promotionRisk false false [] ["s"] ["m"] && !promotionRisk false false [] [] ["m"])
  check ctx "R3: needs_rebuild becomes a rebuild request with flared's reason; other states do not"
    (rebuildRequests [("a", some "needs_rebuild", some "history differs"), ("b", some "revalidating", none),
                      ("c", some "eligible", none), ("d", none, none), ("e", some "needs_rebuild", none)]
      == [("a", "history differs"), ("e", "the copy's source changed lineage or history")])

end FlareOperator.UnitTests

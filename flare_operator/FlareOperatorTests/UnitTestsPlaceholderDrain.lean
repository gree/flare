/-
  UnitTestsPlaceholderDrain.lean — S9 (E2E 49255965453, node-ops-switch-abortexhaust):
  the ordered handover used up its attempts against a master that is cut off from
  its successor and being deleted. V1 was sent and no V1' goes to a terminating
  master (d32a0896), so the partition keeps the old master's Master/Down
  placeholder; the replica reads R3 `revalidating` (the map names no master), the
  one-map drain never saw the Down placeholder, and the partition stayed
  master-less for the pod's whole grace period. The drain now takes the
  placeholder, on a proof that is the handover's own barrier evidence.
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperator.StateMachine.K8sReconciler

namespace FlareOperator.UnitTestsPlaceholderDrain

open FlareOperator FlareOperator.K8s

private def node (r : FlareRole) (st : FlareState) (p : Int) (nm : String) : FlareNode :=
  { serverName := nm, serverPort := 12121, role := r, state := st, partition := p }

private def mk := "m:12121"
private def sk := "s:12121"

/-- The live map of a healthy pair, and the same map after the handover's V1
    (the old master only a Master/Down placeholder). -/
private def livePair : FlareClusterState :=
  ({ nodeMap := [(mk, node .Master .Active 0 "m"), (sk, node .Slave .Active 0 "s")], nodeMapVersion := 7 } : FlareClusterState).rebuildPartitionMap

private def exhausted : Handover.Entry :=
  { partition := 0, oldMaster := mk, successor := sk, oldUid := "uo", phase := .aborted, noRollback := true, attempt := 3, v1 := some 8 }

private def placeholderMap : FlareClusterState :=
  (Handover.apply livePair { exhausted with phase := .demoting, noRollback := false }).rebuildPartitionMap

private def masterOf (st : FlareClusterState) : Option String :=
  (st.nodeMap.filter fun kv => kv.2.role == FlareRole.Master && kv.2.partition == 0).map Prod.fst |>.head?

private def masterCount (st : FlareClusterState) : Nat :=
  K8sReconciler.countMastersFor 0 st.nodeMap

/-- The replica's `stats` while the map names no master: R3 `revalidating`,
    eligible 0, the copy of the history M / 2:e. -/
private def revalidatingReply (state : String := "revalidating") (extra : String := "") (epoch : String := "2:e") (elig : Nat := 0) : String :=
  s!"STAT curr_items 30\r\nSTAT reconstruction_boot_id b1\r\nSTAT repl_read_source_eligible {elig}\r\nSTAT repl_read_source_state {state}\r\nSTAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rebuild_parked 0\r\nSTAT rocksdb_switch_unresolved 0\r\nSTAT rocksdb_copy_id c1:1\r\nSTAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch {epoch}\r\n{extra}END\r\n"

private def obsWith (hasMaster proven : Bool) (hist : Option (String × String)) : PromotionEvidence.Observed :=
  { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := hasMaster,
    lastMasterHistory := hist, drainProven := proven }

private def recorded : Option (String × String) := some ("M", "2:e")

private def src : HistoryContinuation.SourceObs :=
  { latestSeq := some 500, epoch := some "2:e", masterId := some "M", boot := some 77 }

private def repl : HistoryContinuation.ReplicaObs :=
  { key := sk, bindingAtStart := some "u|b|c", bindingNow := some "u|b|c", cursor := some 500, followState := some "idle",
    epoch := some "2:e", masterId := some "M", inFlightFromOld := some 0, activeSlave := true, ready := true, r3Eligible := true }

private def isForbidden : PromotionEvidence.Class → Bool | .forbidden _ => true | _ => false
private def isUnknown : PromotionEvidence.Class → Bool | .unknown _ => true | _ => false

@[noinline] def classChecks : List (String × Bool) :=
  let rv := some (revalidatingReply)
  [
    ("S9: with the Master/Down placeholder counted as the present master the revalidating copy is FORBIDDEN (R3, history being re-validated): no promotion without the proof, as before",
      isForbidden (PromotionEvidence.classify rv (obsWith true false recorded))
        && isForbidden (PromotionEvidence.classifyWithDrain rv (obsWith true false recorded))),
    ("S9: judged against no Active master it is `lagging` (the recorded last master's history): the refill's last resort only, never a normal drain candidate; the proof flag alone changes nothing while it is not set",
      PromotionEvidence.classify rv (obsWith false false recorded) == .lagging
        && PromotionEvidence.classifyWithDrain rv (obsWith false false recorded) == .lagging
        && !(PromotionEvidence.Class.normal .lagging)),
    ("S9: proven against the terminating old master (barrier evidence) the same copy is `eligible`, the normal candidate the one-map drain takes",
      PromotionEvidence.classifyWithDrain rv (obsWith false true recorded) == .eligible
        && PromotionEvidence.Class.normal .eligible),
    ("S9: the proof never lifts a history that is not the last master's: another recorded history is refused (rejoining) and none recorded stays `unknown` (held); neither is promotable",
      !(PromotionEvidence.classifyWithDrain rv (obsWith false true (some ("M", "3:other")))).promotable
        && !(PromotionEvidence.classifyWithDrain rv (obsWith false true (some ("other", "2:e")))).promotable
        && isUnknown (PromotionEvidence.classifyWithDrain rv (obsWith false true none))),
    ("S9: the proof never lifts a forbidden copy: needs_rebuild, a quarantined / partial copy, a rebuild in flight, an unreadable or incomplete reply",
      isForbidden (PromotionEvidence.classifyWithDrain (some (revalidatingReply "needs_rebuild")) (obsWith true true recorded))
        && isForbidden (PromotionEvidence.classifyWithDrain (some (revalidatingReply "revalidating" "STAT rocksdb_quarantined 1\r\n")) (obsWith true true recorded))
        && !(PromotionEvidence.classifyWithDrain none (obsWith false true recorded)).promotable
        && !(PromotionEvidence.classifyWithDrain (some "STAT curr_items 30\r\n") (obsWith false true recorded)).promotable),
    ("S9: an eligible reading is not changed by the proof flag (only `lagging` is lifted)",
      PromotionEvidence.classifyWithDrain (some (revalidatingReply "eligible" "" "2:e" 1)) (obsWith true true recorded) == .eligible
        && PromotionEvidence.classify (some (revalidatingReply "eligible" "" "2:e" 1)) (obsWith true false recorded) == .eligible)
  ]

@[noinline] def proofChecks : List (String × Bool) :=
  let ok := HandoverDrive.placeholderDrainWhy (some "proxy") true src repl
  [
    ("S9 proof: the old master answers and is no longer the master, the copy's WAL cursor is its last sequence (same epoch and master_id, nothing in flight, Active Ready, passing class) is accepted",
      ok.isNone && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with followState := some "following" }).isNone),
    ("S9 proof: the old master still reporting itself the master, or unreadable, proves nothing (the demote map is not applied on it, or it cannot be read)",
      (HandoverDrive.placeholderDrainWhy (some "master") true src repl).isSome
        && (HandoverDrive.placeholderDrainWhy none true src repl).isSome),
    ("S9 proof: a copy behind the old master's last sequence (the cut-off follower), on another epoch or master_id, with forwards in flight or unreadable, not following, or without a cursor is NOT accepted",
      (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with cursor := some 499 }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with cursor := none }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with epoch := some "1:e" }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with masterId := some "X" }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with inFlightFromOld := some 2 }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with inFlightFromOld := none }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with followState := some "disconnected" }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with followState := some "needs_rebuild", needsRebuild := true }).isSome),
    ("S9 proof: a forbidden / unknown class, a copy that is not an Active Ready slave, a partial or quarantined copy, a pending repair, an unreadable binding and an unreadable last sequence are NOT accepted",
      (HandoverDrive.placeholderDrainWhy (some "proxy") false src repl).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with activeSlave := false }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with ready := false }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with partialCopy := true }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with quarantined := true }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with repairPending := true }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true src { repl with bindingNow := none }).isSome
        && (HandoverDrive.placeholderDrainWhy (some "proxy") true { src with latestSeq := none } repl).isSome)
  ]

@[noinline] def mapChecks : List (String × Bool) :=
  let drained := K8sReconciler.handleDrainWithPromotion placeholderMap ["m:12121"]
  let again := K8sReconciler.handleDrainWithPromotion drained ["m:12121"]
  let lonely : FlareClusterState :=
    (({ nodeMap := [(mk, node .Master .Active 0 "m")], nodeMapVersion := 7 } : FlareClusterState).rebuildPartitionMap)
  let lonelyPh := (Handover.apply (lonely.addNode sk (node .Slave .Prepare 0 "s")) { exhausted with phase := .demoting, noRollback := false }).rebuildPartitionMap
  let drainedNone := K8sReconciler.handleDrainWithPromotion lonelyPh ["m:12121"]
  [
    ("S9: the V1 map leaves the old master as the partition's Master/Down placeholder",
      (placeholderMap.lookupNode mk).map (fun n => (n.role == .Master, n.state == .Down, n.partition)) == some (true, true, 0)
        && masterCount placeholderMap == 1),
    ("S9: the exhausted entry (three attempts, aborted, no rollback) no longer holds the drain; a retryable one still does (the drain is not the fallback while a lossless handover can be tried)",
      Handover.drainHeldKeys { entries := [exhausted] } {} == []
        && Handover.drainHeldKeys { entries := [{ exhausted with attempt := 1, noRollback := false, vBack := some 9 }] } {} == [mk]
        && !Handover.retryable {} exhausted),
    ("S9 (E2E 49266930311): an aborted attempt with V1 sent and no V1' (the terminating old master: the re-handover is due next pass) with attempts left HOLDS the placeholder out of the drain, attempts 1 and 2 as much as the entry in progress; at the third (used up), or once the rollback is given up (noRollback), it does not",
      let ab := { exhausted with noRollback := false, attempt := 1 }
      Handover.drainHeldKeys { entries := [ab] } {} == [mk]
        && Handover.drainHeldKeys { entries := [{ ab with attempt := 2 }] } {} == [mk]
        && Handover.drainHeldKeys { entries := [{ ab with attempt := 3 }] } {} == []
        && Handover.drainHeldKeys { entries := [{ ab with noRollback := true }] } {} == []
        && !Handover.retryable {} ab
        && K8sReconciler.detectDrainingNodesPure placeholderMap
            ([mk].filter (!(Handover.drainHeldKeys { entries := [ab] } {}).contains ·)) == []),
    ("S9: a terminating Master/Down placeholder is a drain key (it was skipped as a Down node: the partition stayed master-less for the pod's whole grace period)",
      K8sReconciler.detectDrainingNodesPure placeholderMap [mk] == [mk]),
    ("S9: only a TERMINATING placeholder: a placeholder whose pod is not terminating (a planned handover's, held by its ledger) or gone is not drained; neither is any other Down node (a Proxy/Down corpse, a Slave/Down) nor a Proxy",
      K8sReconciler.detectDrainingNodesPure placeholderMap [] == []
        && K8sReconciler.detectDrainingNodesPure
            ({ nodeMap := [("p:12121", node .Proxy .Down (-1) "p"), ("d:12121", node .Slave .Down 0 "d"), ("x:12121", node .Proxy .Active (-1) "x")],
               nodeMapVersion := 1 } : FlareClusterState) ["p:12121", "d:12121", "x:12121"] == []),
    ("S9 drain: the proven replica takes the master and the old master becomes a LIVE proxy in the same map: one master, never two",
      masterOf drained == some sk && masterCount drained == 1
        && (drained.lookupNode mk).map (fun n => (n.role == .Proxy, n.state == .Active, n.partition)) == some (true, true, -1)
        && (drained.lookupNode sk).map (fun n => (n.role == .Master, n.state == .Active, n.balance)) == some (true, true, 100)),
    ("S9 drain: the drain is idempotent (the next pass finds the old master a proxy): still one master",
      masterOf again == some sk && masterCount again == 1),
    ("S9 drain: with no successor the placeholder is kept (not demoted for nothing) and reported as blocked",
      (drainedNone.lookupNode mk).map (·.role) == some FlareRole.Master
        && K8sReconciler.drainBlockedKeys drainedNone [mk] == [mk]),
    ("S9 drain: a successor the pass left out (unfit / unproven: the drain's candidate lists) is not promoted; the placeholder stays",
      let shaped := K8sReconciler.shapePromotionCandidates [sk] [] [] placeholderMap.rebuildPartitionMap
      let d := K8sReconciler.handleDrainWithPromotion shaped ["m:12121"]
      masterOf d == some mk && (d.lookupNode mk).map (·.state) == some FlareState.Down)
  ]

/-- The old master is GONE (its pod deleted and not yet re-registered): the placeholder is no drain key, and
    the existing failover rules for an unreachable master apply. -/
@[noinline] def goneChecks : List (String × Bool) :=
  let rv := some (revalidatingReply)
  -- the pod is gone: the node is a Slave/Prepare again once it re-registers; the map names no master
  let gone : FlareClusterState :=
    ({ nodeMap := [(mk, { node .Slave .Prepare 0 "m" with lastMasterOf := 0 }), (sk, node .Slave .Active 0 "s")], nodeMapVersion := 9 } : FlareClusterState).rebuildPartitionMap
  let seatedBy := fun (hold : Bool) (blocked : List String) =>
    masterOf (K8sReconciler.promoteMasterlessPartition gone 0 [mk, sk] [] [sk] [sk] hold [] blocked)
  [
    ("S9 gone: the Master/Down placeholder of a pod that is not listed is no drain key and not dead-detected (Down): nothing demotes or promotes it until the old master registers again",
      K8sReconciler.detectDrainingNodesPure placeholderMap [] == []
        && K8sReconciler.detectDeadNodesPure placeholderMap [sk] == []),
    ("S9 gone: with no master in the map and the old master's history recorded, the revalidating copy is `lagging` (never forbidden for a master that is not there): the refill's logged last resort, held while the ex-master may return",
      PromotionEvidence.classify rv (obsWith false false recorded) == .lagging
        && seatedBy true [] == none),
    ("S9 gone: after the hold (the ex-master did not return) exactly ONE master is seated, and a blocked copy is never seated",
      seatedBy false [] == some sk && masterCount (K8sReconciler.promoteMasterlessPartition gone 0 [mk, sk] [] [sk] [sk] false [] []) == 1
        && seatedBy false [sk] == none)
  ]

def results : List (String × Bool) :=
  classChecks ++ proofChecks ++ mapChecks ++ goneChecks

end FlareOperator.UnitTestsPlaceholderDrain

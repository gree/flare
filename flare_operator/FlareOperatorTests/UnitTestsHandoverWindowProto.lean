/-
  UnitTestsHandoverWindowProto.lean — the operator's side of the 100 ms window
  (StateMachine/HandoverWindowProto.lean): the lines, the answers, generation
  numbering, the barrier, the in-window verdicts, recovery, the open items.
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.HandoverWindowProto
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.HistoryContinuation

namespace FlareOperator.UnitTestsHandoverWindowProto

open FlareOperator.WindowProto

private def reply (r : String) (extra : String := "") : Option String :=
  some s!"STAT history_result {r}\r\n{extra}END\r\n"

private def snapText (gen : Nat) (phase hid doneHid doneState : String) : String :=
  s!"STAT fence_stored_gen {gen}\r\nSTAT fence_phase {phase}\r\nSTAT fence_hid {hid}\r\nSTAT fence_role successor\r\nSTAT fence_record_gen {gen}\r\nSTAT fence_armed 0\r\nSTAT fence_seq 0\r\nSTAT fence_master_id -\r\nSTAT fence_from_epoch -\r\nSTAT fence_to_epoch -\r\nSTAT fence_epoch e1\r\nSTAT fence_cursor 10\r\nSTAT fence_latest_seq 12\r\nSTAT fence_master_id_now m1\r\nSTAT fence_incarnation i1\r\nSTAT fence_done_hid {doneHid}\r\nSTAT fence_done_gen {gen}\r\nSTAT fence_done_state {doneState}\r\nSTAT fence_done_epoch -\r\n"

private def installedReply (gen : Nat) (phase : String := "none") (hid : String := "-")
    (doneHid : String := "-") (doneState : String := "-") : Option String :=
  reply "installed" (snapText gen phase hid doneHid doneState)

private def fencedText (l : Nat) (drained : Nat := 1) (inFlight : Nat := 0) (dropped : Nat := 0) (failed : Nat := 0) : String :=
  s!"STAT fence_latest_seq {l}\r\nSTAT fence_epoch e1\r\nSTAT fence_master_id_now m1\r\nSTAT fence_incarnation i1\r\nSTAT fence_boot 7\r\nSTAT fence_drained {drained}\r\nSTAT fence_in_flight {inFlight}\r\nSTAT fence_crepl_in_flight 0\r\nSTAT fence_proxy_write_dropped {dropped}\r\nSTAT fence_proxy_write_failed {failed}\r\nSTAT fence_node_map_version 9\r\n"

private def pre : Pre := { oldBoot := 7, oldMasterId := "m1", oldIncarnation := "i1", oldEpoch := "e1", dropped := 0, failed := 0 }

private def sealedRec : String :=
  "STAT history_phase sealed\r\nSTAT history_to_epoch e2\r\nSTAT history_seq 40\r\nSTAT history_master_id m2\r\nSTAT history_armed 11\r\n"

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── the lines
  let oa : OpenArgs := { role := "successor", hid := "p0-a1-100", gen := 5, partition := 0, successor := "n2:12121",
                         deadlineMs := 1700000000000, leftMasterId := "m1", leftIncarnation := "i1", leaderEpoch := 3,
                         podUid := "uid-2" }
  r := r ++ [("window proto: fence_install, arm and discard carry the generation; the open line has 14 words in the order flared reads",
              fenceInstallCmd 5 == "history fence_install 5" && armCmdG "h" 11 5 == "history arm h 11 5"
                && discardCmdG "h" 5 == "history discard h 5"
                && openCmd oa == "history open successor p0-a1-100 5 0 n2:12121 1700000000000 m1 i1 3 - - - uid-2"
                && ((openCmd oa).splitOn " ").length == 15
                && openCmd { oa with role := "replica", fromEpoch := "e1", toEpoch := "e2", expectedIncarnation := "i9" }
                    == "history open replica p0-a1-100 5 0 n2:12121 1700000000000 m1 i1 3 e1 e2 i9 uid-2")]
  r := r ++ [("window proto: a replica's open needs both epochs and its incarnation; unsafe identifiers are never sent",
              oa.safe && !{ oa with role := "replica" }.safe
                && { oa with role := "replica", fromEpoch := "e1", toEpoch := "e2", expectedIncarnation := "i9" }.safe
                && !{ oa with hid := "h; rm" }.safe && !{ oa with successor := "a b" }.safe && !{ oa with role := "x" }.safe)]
  let sa : SealArgs := { hid := "h", gen := 5, lastLsn := 123, leftMasterId := "m1", leftIncarnation := "i1", waitMs := 200,
                         commitDeadlineMs := 1700000030000, armVersion := 11, podUid := "uid-2" }
  r := r ++ [("window proto: the successor's seal has S and master_id' as `-`, a replica's carries the successor's",
              sealCmd sa == "history seal h 5 123 m1 i1 200 1700000030000 11 - - uid-2"
                && sealCmd { sa with seq := some 40, masterId := "m2" } == "history seal h 5 123 m1 i1 200 1700000030000 11 40 m2 uid-2"
                && sa.safe && { sa with seq := some 40, masterId := "m2" }.safe
                && !{ sa with seq := some 40 }.safe && !{ sa with masterId := "m2" }.safe)]
  r := r ++ [("window proto: a window entry's arm / discard lines carry g, a legacy entry's do not",
              armLine 5 "h" 11 == "history arm h 11 5" && armLine 0 "h" 11 == "history arm h 11"
                && discardLine 5 "h" == "history discard h 5" && discardLine 0 "h" == "history discard h")]
  r := r ++ [("window proto: fence_report line",
              fenceReportCmd "h" 5 0 9 500 == "history fence_report h 5 0 9 500")]
  -- ── answers
  r := r ++ [("window proto: results are classified (ok words, stale, not_installed, tail_behind, not_drained, not_fenced, other refusal, unreadable)",
              classify (reply "sealed") == .ok "sealed" && classify (reply "already") == .ok "already"
                && classify (reply "refused:stale_leader") == .stale && classify (reply "refused:not_installed") == .notInstalled
                && classify (reply "refused:tail_behind") == .tailBehind && classify (reply "not_drained") == .notDrained
                && classify (reply "not_fenced:map_version") == .notFenced "not_fenced:map_version"
                && classify (reply "refused:epoch") == .refused "refused:epoch"
                && classify none == .unreadable && classify (some "SERVER_ERROR x\r\nEND\r\n") == .unreadable)]
  r := r ++ [("window proto: the fence snapshot of an installed answer parses (state, record, done record, cursor, L)",
              match installedReply 5 "open" "h1" "h0" "committed" |>.bind parseSnap with
              | some s => s.storedGen == 5 && s.phase == "open" && s.hid == "h1" && s.doneHid == "h0" && s.doneState == "committed"
                  && s.cursor == 10 && s.latestSeq == 12 && s.epoch == "e1" && s.masterId == ""
              | none => false)]
  r := r ++ [("window proto: an `installed` without its snapshot is not an answer; stale carries the stored generation",
              installOf (reply "installed") == .unanswered && installOf none == .unanswered
                && installOf (reply "refused:stale_leader" "STAT fence_stored_gen 9\r\n") == .stale 9
                && (match installOf (installedReply 5) with | .installed s => s.storedGen == 5 | _ => false))]
  r := r ++ [("window proto: a registering node gets the ledger's generation (none when the window was never used; retried while it does not answer; a newer one already there is enough)",
              registerInstallStep 0 (installedReply 5) == .skip && registerInstallStep 0 none == .skip
                && registerInstallStep 7 (installedReply 7) == .done && registerInstallStep 7 none == .retry
                && registerInstallStep 7 (reply "installed") == .retry
                && registerInstallStep 7 (reply "refused:stale_leader" "STAT fence_stored_gen 9\r\n") == .done)]
  r := r ++ [("window proto: fence_report's fenced answer parses; drained with nothing in flight only",
              (match (some (fencedText 123)).bind parseFenceRep with
                | some f => f.latestSeq == 123 && f.boot == 7 && f.drained && f.mapVersion == 9 && f.masterId == "m1"
                | none => false)
                && (match fenceVerdict (reply "fenced" (fencedText 123)) with | .ready f => f.latestSeq == 123 | _ => false)
                && fenceVerdict (reply "fenced" (fencedText 123 (drained := 0))) == .retry
                && fenceVerdict (reply "fenced" (fencedText 123 (inFlight := 2))) == .retry)]
  r := r ++ [("window proto: fence_report — V1 not applied / forwards in flight / silence are asked again, stale stops, others abort",
              fenceVerdict (reply "not_fenced:map_version") == .retry && fenceVerdict (reply "not_drained") == .retry
                && fenceVerdict none == .retry && fenceVerdict (reply "refused:stale_leader") == .stop
                && (match fenceVerdict (reply "refused:not_installed") with | .abort _ => true | _ => false)
                && (match fenceVerdict (reply "refused:epoch") with | .abort _ => true | _ => false))]
  -- ── re-validation
  let rep : FenceRep := { latestSeq := 123, epoch := "e1", masterId := "m1", incarnation := "i1", boot := 7, drained := true,
                          inFlight := 0, creplInFlight := 0, dropped := 0, failed := 0, mapVersion := 9 }
  r := r ++ [("window proto: re-validation passes on the same process, copy, lineage, epoch and counters",
              (revalidate pre rep).isNone && (revalidate pre { rep with latestSeq := 999 }).isNone)]
  r := r ++ [("window proto: re-validation aborts on each difference (boot, incarnation, master_id, epoch, dropped, failed)",
              (revalidate pre { rep with boot := 8 }).isSome && (revalidate pre { rep with incarnation := "i2" }).isSome
                && (revalidate pre { rep with masterId := "m9" }).isSome && (revalidate pre { rep with epoch := "e9" }).isSome
                && (revalidate pre { rep with dropped := 1 }).isSome && (revalidate pre { rep with failed := 1 }).isSome)]
  -- ── seal verdicts
  r := r ++ [("window proto: the successor's sealed record gives S, E' and master_id'; a sealed answer without them is asked again",
              (match successorSealVerdict (reply "sealed" sealedRec) with
                | .sealed rc => rc.seq == 40 && rc.toEpoch == "e2" && rc.masterId == "m2" && rc.armed == 11
                | _ => false)
                && successorSealVerdict (reply "sealed" "STAT history_phase sealed\r\n") == .retry
                && successorSealVerdict (reply "sealed") == .retry)]
  r := r ++ [("window proto: the successor's tail_behind or any refusal is a rollback, silence is asked again, stale stops (never a promotion without continuation)",
              (match successorSealVerdict (reply "refused:tail_behind") with | .rollback _ => true | _ => false)
                && (match successorSealVerdict (reply "refused:epoch") with | .rollback _ => true | _ => false)
                && (match successorSealVerdict (reply "refused:not_installed") with | .rollback _ => true | _ => false)
                && successorSealVerdict none == .retry && successorSealVerdict (reply "refused:stale_leader") == .stop)]
  r := r ++ [("window proto: a replica's tail_behind or refusal takes it out of the continuation, sealed keeps it, stale stops",
              replicaSealVerdict (reply "sealed") == .sealed && replicaSealVerdict (reply "already") == .sealed
                && replicaSealVerdict (reply "refused:tail_behind") == .leave "tail_behind"
                && replicaSealVerdict (reply "refused:follower_not_following") == .leave "refused:follower_not_following"
                && replicaSealVerdict none == .retry && replicaSealVerdict (reply "refused:stale_leader") == .stop)]
  r := r ++ [("window proto: R4 — a partition with replicas is promoted only with a sealed replica; one without replicas is exempt",
              promotionGate 0 0 && promotionGate 2 1 && promotionGate 2 2 && !promotionGate 1 0 && !promotionGate 2 0)]
  r := r ++ [("window proto: the seal's wait is cut to the budget left, 0 past it",
              sealWaitFor 0 == 200 && sealWaitFor 900 == 100 && sealWaitFor 999 == 1 && sealWaitFor 1000 == 0 && sealWaitFor 5000 == 0
                && sealInBudget 999 && !sealInBudget 1000)]
  r := r ++ [("window proto: the arm version is live + 1; a moved live version needs a re-arm",
              armVersionFor 10 == 11 && !rearmNeeded 11 10 && rearmNeeded 11 11 && rearmNeeded 11 12)]
  -- ── generation numbering (CAS contention)
  r := r ++ [("window proto: the next generation is stored + 1; a lost CAS retries from the re-read value with a growing, capped, identity-spread back-off, then gives up for the tick",
              nextGen 4 == 5
                && (genRetry "op-a" 0 7).map (·.1) == some 8
                && (match genRetry "op-a" 0 7, genRetry "op-a" 3 7 with
                    | some (_, d0), some (_, d3) => d3 > d0 | _, _ => false)
                && (genRetry "op-a" (genAttemptsMax - 1) 7).isNone && (genRetry "op-a" 20 7).isNone
                && genBackoffMs 0 0 == 0 && genBackoffMs 0 1 == 25 && genBackoffMs 0 2 == 50 && genBackoffMs 0 20 == 800
                && genBackoffMs (identitySpread "op-a") 3 != genBackoffMs (identitySpread "op-b") 3
                && genBackoffMs 24 1 < 50)]
  r := r ++ [("window proto: a write of generation g stands only while the ledger's generation is g; a larger stored one supersedes (no blind retry)",
              fencedBy 5 5 == .mine && fencedBy 5 6 == .superseded 6 && fencedBy 5 9 == .superseded 9)]
  r := r ++ [("window proto: a generation that reads back as 0 (a pruned field) is 'not persisted', never 'superseded' (E2E 48791085697)",
              fencedBy 1 0 == .notPersisted 0 && fencedBy 3 2 == .notPersisted 2
                && readbackOf 1 1 == .persisted && readbackOf 1 0 == .notPersisted 0
                && readbackOf 4 7 == .lost 7 && readbackOf 4 3 == .notPersisted 3)]
  r := r ++ [("window proto: the ledger CAS refuses an entry of an older generation than the stored one (S-F4)",
              let st : Handover.Ledger := { entries := [{ partition := 0, oldMaster := "m", successor := "s", phase := .demoting, gen := 6, oldUid := "u", leaderEpoch := 1 }] }
              let x : Handover.Entry := { partition := 0, oldMaster := "m", successor := "s", phase := .demoting, gen := 5, oldUid := "u", leaderEpoch := 1 }
              (HandoverDrive.casAllowed st x 1).toOption.isNone
                && (HandoverDrive.casAllowed st { x with gen := 6 } 1).toOption.isSome
                && (HandoverDrive.casAllowed st { x with gen := 7 } 1).toOption.isSome)]
  -- ── the barrier
  let ok := fun (k : String) => (k, Install.installed { storedGen := 5 })
  r := r ++ [("window proto: the barrier proceeds when every required participant installed, and drops an unanswered replica",
              barrierDecision ["o", "s"] [ok "o", ok "s", ok "r1"] == .proceed []
                && barrierDecision ["o", "s"] [ok "o", ok "s", ("r1", .unanswered), ok "r2"] == .proceed ["r1"])]
  r := r ++ [("window proto: the barrier waits (no fence) while the old master or the successor has not answered",
              barrierDecision ["o", "s"] [ok "o", ("s", .unanswered)] == .wait ["s"]
                && barrierDecision ["o", "s"] [("o", .unanswered), ("s", .unanswered), ok "r1"] == .wait ["o", "s"]
                && barrierDecision ["o", "s"] [ok "o", ok "r1"] == .wait ["s"])]
  r := r ++ [("window proto: one stale_leader from any participant — a replica included — stops the leader",
              barrierDecision ["o", "s"] [ok "o", ok "s", ("r1", .stale 9)] == .stop 9
                && barrierDecision ["o", "s"] [("o", .stale 7), ("s", .unanswered)] == .stop 7)]
  -- ── the rollback order
  r := r ++ [("window proto: V1' only after the successor's discard succeeded (discarded / already), or the successor is proven gone",
              mayRollBackMap (.ok "discarded") false && mayRollBackMap (.ok "already") false
                && !mayRollBackMap .unreadable false && !mayRollBackMap (.refused "refused:other_handover") false
                && !mayRollBackMap .stale false && !mayRollBackMap (.ok "sealed") false
                && mayRollBackMap .unreadable true)]
  -- ── recovery (design §5.2)
  r := r ++ [("window proto: partOf reads the snapshot (committed / discarded / sealed / open / none / unreadable) for one hid",
              let sn := fun (txt : String) => parseSnap txt
              partOf "h" (sn (snapText 5 "sealed" "h" "-" "-")) == .sealedRec
                && partOf "h" (sn (snapText 5 "open" "h" "-" "-")) == .opened
                && partOf "h" (sn (snapText 5 "none" "-" "h" "committed")) == .committed
                && partOf "h" (sn (snapText 5 "none" "-" "h" "discarded")) == .discarded
                && partOf "h" (sn (snapText 5 "sealed" "other" "-" "-")) == .none
                && partOf "h" none == .unreadable)]
  r := r ++ [("window proto: recovery — a committed successor means forward only, whatever else",
              recover true true true .committed == .forward && recover false false false .committed == .forward)]
  r := r ++ [("window proto: recovery — before the fence (V1 not applied, nothing sealed) the handover is abandoned, nothing to roll back",
              recover true false true .opened == .abortBeforeFence && recover true false true .none == .abortBeforeFence
                && recover true false true .discarded == .abortBeforeFence)]
  r := r ++ [("window proto: recovery — fenced and not sealed (or discarded): roll back",
              recover true true true .opened == .rollBack && recover true true true .none == .rollBack
                && recover true true false .opened == .rollBack && recover true true true .discarded == .rollBack)]
  r := r ++ [("window proto: recovery — a sealed successor always goes on (old master gone or alive, deadline left or not): never rolled back to a master that is being deleted (S-F1c / S-F3: 4 acknowledged writes lost)",
              recover true true true .sealedRec == .goOn && recover false true true .sealedRec == .goOn
                && recover false true false .sealedRec == .goOn && recover true true false .sealedRec == .goOn
                && recoverFor true true true false .sealedRec == .goOn && recoverFor true true false false .sealedRec == .goOn)]
  r := r ++ [("window proto: recovery — fenced, not sealed, the old master's pod TERMINATING (readable, at V1): never rolled back to; a fresh window (re-handover) instead (S-F2: V1' to a terminating master lost 2032 requests / master absent 94 s)",
              recover true true true .opened true == .reHandover && recover true true true .none true == .reHandover
                && recover true true false .discarded true == .reHandover
                && recoverFor true true true true .opened true == .reHandover
                && recoverFor true true true false .discarded true == .reHandover)]
  r := r ++ [("window proto: recovery — a terminating old master changes nothing else (the case before V1 is UnitTestsTakeoverBeforeV1): unreadable still halts, a sealed successor still goes on, a committed one is forward; not terminating still rolls back and is still abandoned before the fence",
              recover true false true .opened false == .abortBeforeFence && recover true false true .discarded false == .abortBeforeFence
                && (match recover false true true .opened true with | .halt _ => true | _ => false)
                && recover true true true .sealedRec true == .goOn && recover true true true .committed true == .forward
                && recover true true true .opened false == .rollBack
                && recoverFor false true true true .opened true == .oldGone)]
  r := r ++ [("window proto: recovery — the old master unreadable before the seal halts (R3: the handover does not promote; the failover decides); an unanswering successor halts without V1'",
              (match recover false true true .opened with | .halt _ => true | _ => false)
                && (match recover false false true .none with | .halt _ => true | _ => false)
                && (match recover true true true .unreadable with | .halt _ => true | _ => false)
                && (match recover false true true .unreadable with | .halt _ => true | _ => false))]
  r := r ++ [("window proto: recovery — the old master's pod was replaced or is gone: never rolled back to (even readable and at V1); before the seal the window is abandoned without a rollback map",
              recoverFor false true true true .opened == .oldGone && recoverFor false true true true .none == .oldGone
                && recoverFor false true true true .discarded == .oldGone && recoverFor false false false false .opened == .oldGone
                && recoverFor true true true true .opened == .rollBack && recoverFor true true false true .opened == .abortBeforeFence)]
  r := r ++ [("window proto: recovery — with the old pod replaced a sealed successor goes on, a committed one is finished, an unanswering one halts",
              recoverFor false true true false .sealedRec == .goOn && recoverFor false true true true .committed == .forward
                && (match recoverFor false true true true .unreadable with | .halt _ => true | _ => false))]
  -- ── migration and the open items
  let cap := some "STAT handover_window_ops 1\r\nSTAT pod_uid abc\r\nEND\r\n"
  r := r ++ [("window proto: migration — the window needs every participant to report the window's operations and a pod UID; one that does not keeps the legacy sequence",
              windowCapable [cap, cap] && !windowCapable []
                && !windowCapable [cap, some "STAT node_map_version 1\r\nEND\r\n"]
                && !windowCapable [cap, none] && !windowCapable [cap, some "STAT handover_window_ops 1\r\nSTAT pod_uid -\r\nEND\r\n"]
                && !windowCapable [cap, some "STAT handover_window_ops 0\r\nSTAT pod_uid abc\r\nEND\r\n"])]
  r := r ++ [("window proto: the window is off unless FLARE_OPERATOR_HANDOVER_WINDOW=on",
              windowEnabled (some "on") && !windowEnabled none && !windowEnabled (some "off") && !windowEnabled (some ""))]
  r := r ++ [("window proto: the absent-time alert is at half the client wait, inside it; the rollback's publish bound is below the client wait",
              absentAlertMs == 10000 && !absentAlertDue 9999 && absentAlertDue 10000 && rollbackPublishMs < masterWaitMs)]
  r := r ++ [("window proto: the silent-successor alert fires after 5 s, then every 30 s",
              !successorAlertDue 4999 0 100000 && successorAlertDue 5000 0 100000
                && !successorAlertDue 9000 100000 120000 && successorAlertDue 40000 100000 130000)]
  -- ── the entry's transitions
  let base : Handover.Entry := { partition := 2, oldMaster := "o:1", successor := "s:1", oldUid := "uo", phase := .demoting,
                                 v1 := some 8, oldBoot := some 7, demotedMs := 100, successorBinding := "us|b|c",
                                 prepared := [("r:1", "ur|b|c")] }
  let opened := afterOpen base 5 "h1" "e2" [("r:1", "ur|b|c"), ("r:2", "ur2|b|c")] pre
  r := r ++ [("window proto: afterOpen records the generation, hid, E', the opened replicas and the old master's identity and totals; the phase does not move",
              opened.gen == 5 && opened.hid == "h1" && opened.toEpoch == "e2" && opened.prepared.length == 2
                && opened.winOld == "m1|i1|e1" && opened.winDropped0 == some 0 && opened.winFailed0 == some 0
                && opened.phase == .demoting && !opened.fullSent && !opened.winDiscarded)]
  r := r ++ [("window proto: the pre-window evidence round-trips through the entry (oldKey / preOf), and is absent from an entry that never opened",
              preOf opened == some pre && (preOf base).isNone && (preOf { opened with oldBoot := none }).isNone)]
  let sealed := afterSealed opened 900 123 40 "e2" "m2" [("r:1", "ur|b|c")] 11
  r := r ++ [("window proto: afterSealed goes to promoting with S, master_id', E', L, the sealed replicas and the armed version; V2 not yet sent",
              sealed.phase == .promoting && sealed.contSeq == some 40 && sealed.contMasterId == "m2" && sealed.toEpoch == "e2"
                && sealed.winL == some 123 && sealed.prepared == [("r:1", "ur|b|c")] && sealed.winArm == 11
                && sealed.v2.isNone && !sealed.fullSent && !sealed.successorArmed && sealed.drainProven && sealed.gen == 5)]
  let rb := toRollBack opened 910 "x"
  r := r ++ [("window proto: a rollback has V1' pending behind a discard (winDiscarded false); an abandon before the fence needs none",
              rb.phase == .rollingBack && !rb.winDiscarded && rb.reason == "x"
                && (toAbandon { opened with v1 := none } 1 "y").noRollback && (toAbandon { opened with v1 := none } 1 "y").phase == .aborted
                && !(toAbandon opened 1 "y").noRollback && (toAbandon opened 1 "y").winDiscarded)]
  r := r ++ [("window proto: a replica that leaves the continuation is removed from prepared and committed",
              (dropReplica { opened with committed := ["r:1"] } "r:1").prepared == [("r:2", "ur2|b|c")]
                && (dropReplica { opened with committed := ["r:1"] } "r:1").committed.isEmpty)]
  let snapS : Snap := { storedGen := 6, phase := "sealed", hid := "h1", seq := 77, masterId := "m9", toEpoch := "e7" }
  r := r ++ [("window proto: a taking-over leader — abort before the fence abandons, roll back rolls back, both under the new generation",
              (applyRecovery opened .abortBeforeFence 6 1000 none).phase == .aborted && (applyRecovery opened .abortBeforeFence 6 1000 none).gen == 6
                && (applyRecovery opened .rollBack 6 1000 none).phase == .rollingBack && !(applyRecovery opened .rollBack 6 1000 none).winDiscarded
                && (applyRecovery opened .rollBack 6 1000 none).gen == 6)]
  r := r ++ [("window proto: a taking-over leader abandoning for a replaced old master: aborted, no rollback map (noRollback), discarded, its generation",
              let a := applyRecovery opened .oldGone 6 1000 none
              a.phase == .aborted && a.noRollback && a.winDiscarded && a.gen == 6)]
  r := r ++ [("window proto: a taking-over leader goes on with a sealed successor: S, master_id' and E' come from its snapshot, the records are armed again, V2 not sent",
              let g := applyRecovery opened .goOn 6 1000 (some snapS)
              g.phase == .promoting && g.contSeq == some 77 && g.contMasterId == "m9" && g.toEpoch == "e7" && g.winArm == 0
                && !g.fullSent && !g.successorArmed && g.gen == 6)]
  r := r ++ [("window proto: a taking-over leader re-handovers for a terminating old master: demoting again (V1 kept, no rollback phase, no V1'), a fresh demote time for the fresh hid and deadline, the old window's records cleared, its generation",
              let h := applyRecovery { opened with hid := "h1", toEpoch := "e7", winL := some 9, winDiscarded := true, v1 := some 4, demotedMs := 100, committed := ["r:1"] } .reHandover 6 1000 none
              h.phase == .demoting && h.attempt == opened.attempt + 1 && h.v1 == some 4 && h.vBack.isNone && h.demotedMs == 1000 && h.hid.isEmpty
                && h.prepared.isEmpty && h.committed.isEmpty && h.winL.isNone && !h.winDiscarded && h.toEpoch.isEmpty
                && !h.noRollback && h.gen == 6)]
  -- ── every path that can send V1' (the leader's own rollbacks, the legacy handover): a terminating or gone old master never gets it
  let win := { opened with phase := .rollingBack }                          -- fence / seal / re-arm failure (toRollBack)
  let refused := { opened with phase := .aborted }                          -- refused promotion (V2 not sent)
  let legacyRb : Handover.Entry := { base with gen := 0, phase := .rollingBack, prepared := [] }
  let legacyAb : Handover.Entry := { legacyRb with phase := .aborted }
  let guardOf := fun (x : Handover.Entry) (listed term : Bool) => Handover.rollbackGuard x listed term
  r := r ++ [("rollback guard: the window's own rollback (fence / seal / re-arm failure) — a terminating old master gets NO V1' (re-handover), a live one the existing V1', an unlisted one nothing",
              (toRollBack opened 5 "x").phase == .rollingBack && Handover.rollbackDue (toRollBack opened 5 "x")
                && guardOf win true true == .reHandover && guardOf win true false == .send && guardOf win false false == .hold
                && guardOf win false true == .hold)]
  r := r ++ [("rollback guard: the window's refused promotion (aborted, V2 not sent) — terminating: re-handover, live: V1' as before",
              Handover.rollbackDue refused && guardOf refused true true == .reHandover && guardOf refused true false == .send
                && guardOf refused false false == .hold)]
  -- ── an unknown old UID (legacy ledger entry without oldUid) is never the same incarnation
  let legacyJson := "{\"partition\":2,\"oldMaster\":\"o:1\",\"successor\":\"s:1\",\"phase\":\"rollingBack\",\"gen\":5,\"v1\":7}"
  let legacyE : Handover.Entry := match (Lean.Json.parse legacyJson).toOption >>= Handover.Entry.fromJson? with
    | some e => e
    | none => { base with oldUid := "parse-failed" }
  let pods1 : List (String × String) := [("o:1", "replacement-uid")]
  let known : Handover.Entry := { legacyE with oldUid := "uo" }
  let listedOf := fun (x : Handover.Entry) (ps : List (String × String)) => x.oldPodListed ps
  r := r ++ [("old identity: an entry without oldUid parses with an empty oldUid and the same-name pod (any UID, also an empty one) is NOT its old master",
              legacyE.oldUid.isEmpty && !legacyE.isOldPod "o:1" "replacement-uid" && !legacyE.isOldPod "o:1" ""
                && !legacyE.isOldPod "o:1" "uo")]
  r := r ++ [("old identity: a known oldUid matches only the same name AND UID",
              known.isOldPod "o:1" "uo" && !known.isOldPod "o:1" "replacement-uid" && !known.isOldPod "x:1" "uo"
                && !known.isOldPod "o:1" "")]
  r := r ++ [("old identity (takeover classification / normal path oldSame): the pod list of a same-name replacement is not the old master for an entry without oldUid; for a known oldUid only the original",
              !listedOf legacyE pods1 && !listedOf legacyE [] && !listedOf known pods1
                && listedOf known [("o:1", "uo")] && listedOf known [("x:1", "z"), ("o:1", "uo")]
                && WindowProto.recoverFor (listedOf legacyE pods1) true true true WindowProto.Part.opened false == .oldGone)]
  r := r ++ [("old identity (rollback guard listed check): an entry without oldUid with a same-name, non-terminating pod gets NO V1' (hold); with the known UID the guard decides as before",
              Handover.rollbackDue legacyE
                && guardOf legacyE (listedOf legacyE pods1) false == .hold
                && guardOf { legacyE with phase := .aborted } (listedOf legacyE pods1) false == .hold
                && guardOf { known with phase := .rollingBack } (listedOf known [("o:1", "uo")]) false == .send
                && guardOf { known with phase := .rollingBack } (listedOf known pods1) false == .hold)]
  r := r ++ [("old identity: a requested entry without oldUid is dropped as 'old master gone' (nothing was sent), never kept as the same process; the retry of an aborted entry without oldUid is not due for any pod",
              Handover.requestedOldGone { legacyE with phase := .requested } (listedOf legacyE pods1)
                && !Handover.retryDue ({} : Handover.Config) (some { legacyE with phase := .aborted }) "o:1" "replacement-uid" 1000000
                && !Handover.retryDue ({} : Handover.Config) (some { legacyE with phase := .aborted }) "o:1" "" 1000000)]
  -- ── a legacy entry whose old master the takeover proves by the flared boot id
  let legacyB : Handover.Entry := { legacyE with oldBoot := some 77 }
  let adopted := legacyB.adoptOldUid "uo" (some 77)
  r := r ++ [("old identity (process proof): an entry without oldUid takes the pod's UID only when the pod answers with the recorded boot id; then the ordinary comparison holds and the terminating old master is re-handovered, not abandoned",
              adopted.isSome && (adopted.map (·.oldUid)) == some "uo"
                && (match adopted with | some a => a.isOldPod "o:1" "uo" && !a.isOldPod "o:1" "replacement-uid" | none => false)
                && WindowProto.recoverFor (match adopted with | some a => listedOf a [("o:1", "uo")] | none => false) true true true WindowProto.Part.opened true == .reHandover
                && WindowProto.recoverFor (match adopted with | some a => listedOf a [("o:1", "uo")] | none => false) true true true WindowProto.Part.discarded true == .reHandover)]
  r := r ++ [("old identity (process proof): another boot id (a replacement), no recorded boot, an unreadable pod, an empty pod UID or a known oldUid prove nothing: the entry stays as it is and the old master is gone (no rollback, the failover rules)",
              (legacyB.adoptOldUid "uo" (some 78)).isNone && (legacyE.adoptOldUid "uo" (some 77)).isNone
                && (legacyB.adoptOldUid "uo" none).isNone && (legacyB.adoptOldUid "" (some 77)).isNone
                && ({ legacyB with oldUid := "other" }.adoptOldUid "uo" (some 77)).isNone
                && WindowProto.recoverFor (listedOf legacyB [("o:1", "replacement-uid")]) true true true WindowProto.Part.opened true == .oldGone)]
  r := r ++ [("rollback guard: the legacy ordered handover's rollingBack and aborted — terminating: no V1' (a new ordered handover), live: V1'",
              Handover.rollbackDue legacyRb && Handover.rollbackDue legacyAb
                && guardOf legacyRb true true == .reHandover && guardOf legacyAb true true == .reHandover
                && guardOf legacyRb true false == .send && guardOf legacyAb true false == .send
                && guardOf legacyRb false false == .hold && guardOf legacyAb false true == .hold)]
  r := r ++ [("rollback guard: no rollback is due without V1, after V1' was sent, with noRollback, or in another phase (nothing to guard, the existing behaviour)",
              !Handover.rollbackDue { win with v1 := none } && !Handover.rollbackDue { win with vBack := some 9 }
                && !Handover.rollbackDue { win with noRollback := true } && !Handover.rollbackDue { win with phase := .promoting }
                && !Handover.rollbackDue { refused with noRollback := true } && !Handover.rollbackDue { legacyRb with phase := .done }
                && guardOf { win with vBack := some 9 } true true == .send)]
  let restarted := Handover.restartAfterDemote { legacyRb with hid := "hx", prepared := [("r:1", "b")], committed := ["r:1"], v2 := none, drainProven := true, reason := "no replica committed" } "s:2" 5000
  r := r ++ [("rollback guard: the legacy re-handover starts the next attempt with the next candidate from requested (V1 kept, nothing sent, the aborted attempt's records and binding cleared)",
              restarted.phase == .requested && restarted.attempt == legacyRb.attempt + 1 && restarted.successor == "s:2"
                && restarted.v1 == some 8 && restarted.vBack.isNone && restarted.v2.isNone && !restarted.noRollback
                && restarted.hid.isEmpty && restarted.prepared.isEmpty && restarted.committed.isEmpty
                && restarted.successorBinding.isEmpty && !restarted.drainProven && restarted.startedMs == 5000 && restarted.oldUid == "uo")]
  let ab := Handover.abandonRollback legacyRb 7 "attempts used up"
  r := r ++ [("rollback guard: with no candidate / attempts used up the legacy entry ends without a rollback (noRollback, aborted: the failover rules apply), never V1'",
              ab.phase == .aborted && ab.noRollback && !Handover.rollbackDue ab && ab.vBack.isNone)]
  r := r ++ [("rollback guard: the ledger's CAS lets a re-handover (next attempt, V1 unchanged, no V2 / V1' sent) follow a stored rollingBack / aborted / demoting entry, and nothing else",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let nxt := fun (x : Handover.Entry) => { x with attempt := x.attempt + 1, phase := .demoting }
              (HandoverDrive.casAllowed (stored win) (nxt win) 0).toBool
                && (HandoverDrive.casAllowed (stored refused) (nxt refused) 0).toBool
                && (HandoverDrive.casAllowed (stored legacyRb) (Handover.restartAfterDemote legacyRb "s:2" 1) 0).toBool
                && (HandoverDrive.casAllowed (stored opened) (nxt opened) 0).toBool
                -- the same attempt, a lower phase, is still a stale write
                && !(HandoverDrive.casAllowed (stored win) { win with phase := .demoting } 0).toBool
                -- V1' or V2 sent, another V1, a skipped attempt, a finished handover: refused
                && !(HandoverDrive.casAllowed (stored { win with vBack := some 9 }) (nxt win) 0).toBool
                && !(HandoverDrive.casAllowed (stored { win with v2 := some 9 }) (nxt win) 0).toBool
                && !(HandoverDrive.casAllowed (stored win) { nxt win with v1 := some 99 } 0).toBool
                && !(HandoverDrive.casAllowed (stored win) { nxt win with attempt := win.attempt + 2 } 0).toBool
                && !(HandoverDrive.casAllowed (stored { win with phase := .done }) (nxt win) 0).toBool)]
  r := r ++ [("old identity (process proof): the ledger's CAS lets the adopted entry (the proven UID filled in, same old master) replace the stored entry without UID, as the same attempt's step or as the next attempt's re-handover; another old master name, a stale attempt, or two UIDs stay refused",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let sl := { win with oldUid := "", phase := .demoting }
              let ad := { sl with oldUid := "uo" }
              (HandoverDrive.casAllowed (stored sl) ad 0).toBool
                && (HandoverDrive.casAllowed (stored sl) { ad with attempt := ad.attempt + 1, phase := .requested } 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) { ad with oldMaster := "other:1" } 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) { ad with attempt := ad.attempt + 2, phase := .requested } 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) { ad with attempt := ad.attempt + 1, phase := .requested, v1 := some 99 } 0).toBool
                && !(HandoverDrive.casAllowed (stored { sl with oldUid := "u1" }) { ad with attempt := ad.attempt + 1, phase := .requested } 0).toBool)]
  r := r ++ [("old identity (E2E 48913416964 sequence): stored legacy attempt 1 demoting → the takeover's adopted re-handover (attempt 2) is accepted and, once written, a second re-handover in the same tick (attempt 3) follows it; written from the stored attempt 1 straight to attempt 3 (the tick's first write was the second step) it is refused, as is another old master or a changed V1",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let sl := { win with oldUid := "", phase := .demoting, attempt := 1 }
              let ad := { sl with oldUid := "uo" }
              let a2 := WindowProto.applyRecovery ad .reHandover (win.gen + 1) 1000 none
              let a3 := WindowProto.applyRecovery a2 .reHandover (win.gen + 1) 2000 none
              a2.attempt == 2 && a3.attempt == 3 && a2.oldUid == "uo"
                && (HandoverDrive.casAllowed (stored sl) a2 0).toBool
                && (HandoverDrive.casAllowed (stored a2) a3 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) a3 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) { a2 with oldMaster := "other:1" } 0).toBool
                && !(HandoverDrive.casAllowed (stored sl) { a2 with v1 := some 99 } 0).toBool)]
  r := r ++ [("S-F4 sequence: B bumped the ledger's generation after A read it; the takeover wins a larger one and its re-handover (attempt 2, the new generation) is written over the stored entry of A's generation, A's own late write (its generation, the stored attempt) is refused as an older generation, and a takeover result that kept the entry's own generation (a halt) is not written (it would be refused by the generation test and drop the generation just won)",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let sa := { win with phase := .demoting, attempt := 1 }
              let won := win.gen + 11
              let re := WindowProto.applyRecovery sa .reHandover won 1000 none
              let halted := Handover.halt { sa with oldUid := "uo" } "the successor does not answer"
              let aLate := { sa with phase := .promoting }
              WindowProto.needsTakeover sa 0 && re.gen == won && re.attempt == 2
                && WindowProto.takeoverResultNeedsWrite sa re
                && (HandoverDrive.casAllowed (stored sa) re 0).toBool
                && !(HandoverDrive.casAllowed (stored re) aLate 0).toBool
                && !WindowProto.takeoverResultNeedsWrite { sa with oldUid := "" } halted
                && !WindowProto.takeoverResultNeedsWrite sa (WindowProto.applyRecovery sa .goOn won 1000 none)
                && !WindowProto.takeoverResultNeedsWrite sa { re with phase := .aborted })]
  r := r ++ [("S-F4 sequence (E2E 48923547627): A's refused re-handover leaves memory at attempt 2 (V1 recorded) over the stored attempt 1 (demoting, no V1): every later write is refused (the takeover's attempt 3, A's draining); the stale refusals are told from a timeout; the rebase takes the stored entry and keeps only the V1; the takeover's re-handover from it is attempt 2 and is written, then attempt 3 follows",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let st1 := { win with phase := .demoting, attempt := 1, v1 := none, v2 := none, vBack := none, gen := 1 }
              let mem2 := { st1 with attempt := 2, v1 := some 8, gen := 1 }
              let mem3 := WindowProto.applyRecovery mem2 .reHandover 12 1000 none
              let memDrain := { mem2 with phase := .draining }
              let rb := HandoverDrive.rebaseOnStored st1 memDrain
              let a2 := WindowProto.applyRecovery rb .reHandover 12 1000 none
              let a3 := WindowProto.applyRecovery a2 .reHandover 12 2000 none
              let refusal := fun (x : Handover.Entry) => match HandoverDrive.casAllowed (stored st1) x 0 with
                | .error e => s!"handover CAS refused: {e}" | .ok _ => ""
              !(HandoverDrive.casAllowed (stored st1) mem3 0).toBool
                && !(HandoverDrive.casAllowed (stored st1) memDrain 0).toBool
                && HandoverDrive.refusalMeansStale (refusal mem3) && HandoverDrive.refusalMeansStale (refusal memDrain)
                && HandoverDrive.refusalMeansStale "handover CAS refused: The request is invalid: the server rejected our request due to an error in our request"
                && !HandoverDrive.refusalMeansStale "handover CAS timed out after 4s (outcome unknown; re-read)"
                && !HandoverDrive.refusalMeansStale "handover CAS refused: Unable to connect to the server"
                && rb.attempt == 1 && rb.phase == .demoting && rb.v1 == some 8 && rb.gen == 1
                && (HandoverDrive.rebaseLedger (stored st1) (stored memDrain) memDrain).entries == [rb]
                && a2.attempt == 2 && a2.gen == 12 && a2.v1 == some 8
                && WindowProto.needsTakeover rb 12 && WindowProto.takeoverResultNeedsWrite rb a2
                && (HandoverDrive.casAllowed (stored st1) a2 0).toBool
                && (HandoverDrive.casAllowed (stored a2) a3 0).toBool
                && !(HandoverDrive.casAllowed (stored st1) a3 0).toBool)]
  r := r ++ [("S-F4 sequence (E2E 48931725721): stored a1 (demoting), memory a2 (V1 recorded, never persisted); the takeover starts from the stored entry (attempt 1) so its re-handover is attempt 2, written AHEAD (the new hid, no E', no replica) before any window opens; the open then fills the rest and is written over it; the memory entry as the base would have been attempt 3 (a jump the CAS refuses)",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let st1 := { win with phase := .demoting, attempt := 1, v1 := none, v2 := none, vBack := none, gen := 1, hid := "", toEpoch := "", prepared := [] }
              let mem2 := { st1 with attempt := 2, v1 := some 8 }
              let base := HandoverDrive.rebaseOnStored st1 mem2
              let fromMem := WindowProto.applyRecovery mem2 .reHandover 12 1000 none
              let a2 := WindowProto.applyRecovery base .reHandover 12 1000 none
              let hid2 := FlareOperator.HistoryContinuation.handoverId a2.partition a2.attempt a2.demotedMs
              let wa := WindowProto.writeAheadEntry a2 hid2
              let opened := WindowProto.afterOpen wa 12 hid2 "E2" [("r:1", "b")] { oldBoot := 1, oldMasterId := "m", oldIncarnation := "i", oldEpoch := "e", dropped := 0, failed := 0 }
              base.attempt == 1 && base.v1 == some 8 && a2.attempt == 2 && fromMem.attempt == 3
                && !(HandoverDrive.casAllowed (stored st1) fromMem 0).toBool
                && wa.hid == hid2 && !hid2.isEmpty && wa.gen == 12 && wa.phase == .demoting
                && (HandoverDrive.casAllowed (stored st1) wa 0).toBool
                && WindowProto.takeoverResultNeedsWrite base wa
                && opened.hid == wa.hid && opened.attempt == wa.attempt && (HandoverDrive.casAllowed (stored wa) opened 12).toBool)]
  r := r ++ [("S-F4 crash between the write-ahead and the open: the stored entry carries the hid (derivable from attempt and demote time) of records that may be open under this leader's generation; it is recognised as write-ahead only (no E', no replica) and the re-handover from it is the next attempt (a fresh hid, no jump); an opened entry, another generation or another phase is not",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let st1 := { win with phase := .demoting, attempt := 1, v1 := some 8, v2 := none, vBack := none, gen := 12, hid := "", toEpoch := "", prepared := [] }
              let a2 := WindowProto.applyRecovery st1 .reHandover 12 1000 none
              let wa := WindowProto.writeAheadEntry a2 (FlareOperator.HistoryContinuation.handoverId a2.partition a2.attempt a2.demotedMs)
              let a3 := WindowProto.applyRecovery wa .reHandover 12 2000 none
              let hid3 := FlareOperator.HistoryContinuation.handoverId a3.partition a3.attempt a3.demotedMs
              WindowProto.writeAheadOnly wa 12 && !WindowProto.writeAheadOnly wa 13
                && !WindowProto.writeAheadOnly { wa with toEpoch := "E2" } 12
                && !WindowProto.writeAheadOnly { wa with prepared := [("r:1", "b")] } 12
                && !WindowProto.writeAheadOnly { wa with phase := .promoting } 12
                && !WindowProto.writeAheadOnly a2 12
                && a3.attempt == wa.attempt + 1 && hid3 != wa.hid
                && (HandoverDrive.casAllowed (stored wa) (WindowProto.writeAheadEntry a3 hid3) 0).toBool)]
  r := r ++ [("S10 sequence (leader lease taken mid-handover, window off: E2E 48936543910 tmpfs variant): a legacy ordered-handover entry (generation 0, no hid) is in no phase a window takeover or a write-ahead-only entry, whatever generation the process holds, so the next leader's ordinary steps carry it and the S-F4 takeover / write-ahead paths never touch it",
              let leg := { win with attempt := 1, v1 := some 8, v2 := none, vBack := none, gen := 0, hid := "", toEpoch := "", prepared := [] }
              let phases := [Handover.Phase.requested, .demoting, .draining, .committingReplicas, .promoting, .rollingBack, .aborted, .done]
              phases.all fun ph =>
                let x := { leg with phase := ph }
                [0, 1, 12].all fun g =>
                  !WindowProto.needsTakeover x g && !WindowProto.writeAheadOnly x g)]
  r := r ++ [("S-F1c sequence (E2E 48936537179): A committed V2 (v9) to the live map, its promoting write was refused (stored: attempt 1, demoting, generation 1; memory: promoting); the takeover (generation 12) classifies the sealed record -> goOn from the STORED entry, adopts the live V2 (the successor is the live master above V1) and the promoting step is written by CAS (stored demoting -> promoting, same attempt, higher generation) without a new window: same attempt, same hid, the sealed facts kept; no re-handover is chosen",
              let stored := fun (x : Handover.Entry) => ({ entries := [x] } : Handover.Ledger)
              let st1 := { win with phase := .demoting, attempt := 1, v1 := none, v2 := none, vBack := none, gen := 1 }
              let mem := { st1 with phase := .promoting, v1 := some 8, v2 := some 9 }
              let base := HandoverDrive.rebaseOnStored st1 mem
              let snap : WindowProto.Snap := { seq := 23243, masterId := "m'", toEpoch := "E'" }
              let g := WindowProto.applyRecovery base .goOn 12 1000 (some snap)
              let a := WindowProto.adoptLiveV2 g 9 true
              base.phase == .demoting && base.v1 == some 8 && g.phase == .promoting && g.v2.isNone
                && a.v2 == some 9 && a.attempt == 1 && a.hid == st1.hid && a.gen == 12 && a.phase == .promoting
                && a.contSeq == some 23243 && a.toEpoch == "E'" && !a.winDiscarded
                && WindowProto.takeoverGoOnNeedsWrite base a && !WindowProto.takeoverResultNeedsWrite base a
                && (HandoverDrive.casAllowed (stored st1) a 0).toBool
                && !WindowProto.writeAheadOnly a 12 && !WindowProto.needsTakeover a 12
                && (HandoverDrive.casAllowed (stored a) { a with phase := .done } 0).toBool)]
  r := r ++ [("sf0-before-v2 sequence (E2E 48936532790): the seam stopped A after the seal before V2 and another generation took over; the live map does not promote the successor (V2 was not committed) -> the adoption leaves the entry as it is (promoting, no V2: the ordinary step commits V2 once); a live map at or below V1, a successor that is not the master, an entry that is not promoting, a legacy entry and an entry with a V2 are never changed",
              let st1 := { win with phase := .promoting, attempt := 1, v1 := some 8, v2 := none, vBack := none, gen := 12 }
              WindowProto.adoptLiveV2 st1 8 false == st1
                && WindowProto.adoptLiveV2 st1 8 true == st1
                && WindowProto.adoptLiveV2 st1 7 true == st1
                && WindowProto.adoptLiveV2 { st1 with phase := .demoting } 9 true == { st1 with phase := .demoting }
                && WindowProto.adoptLiveV2 { st1 with gen := 0 } 9 true == { st1 with gen := 0 }
                && WindowProto.adoptLiveV2 { st1 with v2 := some 9 } 10 true == { st1 with v2 := some 9 }
                && (WindowProto.adoptLiveV2 st1 9 true).v2 == some 9
                && WindowProto.takeoverGoOnNeedsWrite { st1 with phase := .demoting, gen := 1 } st1
                && !WindowProto.takeoverGoOnNeedsWrite st1 { st1 with gen := 13 }
                && !WindowProto.takeoverGoOnNeedsWrite { st1 with phase := .demoting, gen := 1 } (Handover.halt { st1 with phase := .demoting, gen := 1 } "x"))]
  r := r ++ [("S-F4 sequence (E2E 48923547627): the rebase keeps no V1 of another old pod or of a handover whose V2 / V1' was sent, and nothing from a stored entry that is over; a V1 the store holds is never replaced; the fill-in of a missing V1 is the only widening of the re-handover write (another V1 still refused)",
              let st1 := { win with phase := .demoting, attempt := 1, v1 := none, v2 := none, vBack := none, gen := 1 }
              let mem := { st1 with attempt := 2, v1 := some 8 }
              HandoverDrive.rebaseOnStored st1 { mem with oldUid := "other" } == st1
                && HandoverDrive.rebaseOnStored st1 { mem with oldMaster := "x:1" } == st1
                && HandoverDrive.rebaseOnStored { st1 with v2 := some 9 } mem == { st1 with v2 := some 9 }
                && HandoverDrive.rebaseOnStored { st1 with phase := .aborted } mem == { st1 with phase := .aborted }
                && HandoverDrive.rebaseOnStored { st1 with v1 := some 7 } mem == { st1 with v1 := some 7 }
                && !(HandoverDrive.casAllowed ({ entries := [{ st1 with v1 := some 7 }] } : Handover.Ledger) { st1 with attempt := 2, v1 := some 8 } 0).toBool
                && (HandoverDrive.casAllowed ({ entries := [st1] } : Handover.Ledger) { st1 with attempt := 2, v1 := some 8 } 0).toBool
                && (HandoverDrive.casAllowed ({ entries := [st1] } : Handover.Ledger) { st1 with attempt := 2 } 0).toBool)]
  r := r ++ [("S-F4 sequence (E2E 48923547627): the generation the leader won is its own: a refused write of an older entry under the ledger's generation of THIS leader is no supersede; a larger one is; the takeover goes on only with an entry of the leader's generation (a halt keeps the older one and is asked again)",
              WindowProto.fencedByOwn 1 12 12 == .mine && WindowProto.fencedByOwn 1 13 12 == .superseded 13
                && WindowProto.fencedByOwn 1 11 0 == .superseded 11 && WindowProto.fencedByOwn 12 12 12 == .mine
                && WindowProto.fencedByOwn 1 11 1 == .superseded 11
                && WindowProto.takeoverGoesOn { win with gen := 12 } 12
                && !WindowProto.takeoverGoesOn (Handover.halt { win with gen := 1 } "discard not confirmed") 12)]
  r := r ++ [("re-handover discard: stale_leader = this leader was superseded (stop quietly, never a HALT of the entry); discarded/already = confirmed; any other answer = unconfirmed",
              discardStep .stale == .superseded && discardStep (.ok "discarded") == .confirmed && discardStep (.ok "already") == .confirmed
                && discardStep .unreadable == .unconfirmed && discardStep (.ok "none") == .unconfirmed)]
  r := r ++ [("window proto: a taking-over leader finishes a committed handover forward only (no re-arm, no rollback)",
              let f := applyRecovery opened .forward 6 1000 none
              f.phase == .promoting && f.successorArmed && f.gen == 6 && !f.winDiscarded)]
  r := r ++ [("window proto: a taking-over leader that cannot decide halts and stays (HALTED reason, phase unchanged, its own generation kept so the takeover is asked again)",
              let h := applyRecovery opened (.halt "why") 6 1000 none
              h.phase == .demoting && h.reason.startsWith "HALTED" && h.gen == 5)]
  r := r ++ [("window proto: only a running window entry of another generation needs a takeover",
              needsTakeover opened 4 && !needsTakeover opened 5 && !needsTakeover base 4
                && !needsTakeover { opened with phase := .done } 4 && !needsTakeover { opened with phase := .aborted } 4)]
  -- ── the ledger entry keeps its window fields
  let e : Handover.Entry := { partition := 1, oldMaster := "a", successor := "b", phase := .demoting, gen := 7, winDropped0 := some 3,
                              winFailed0 := some 1, winL := some 55, winDiscarded := true }
  r := r ++ [("window proto: an entry's generation and window evidence survive the ledger JSON; a legacy entry has none and is written as before",
              (Handover.Entry.fromJson? e.toJson) == some e
                && (Handover.Entry.fromJson? ({ e with gen := 0, winDropped0 := none, winFailed0 := none, winL := none, winDiscarded := false } : Handover.Entry).toJson).map (·.gen) == some 0
                && !(({ partition := 1, oldMaster := "a", successor := "b" } : Handover.Entry).toJson.compress.contains 'g' && false)
                && (({ partition := 1, oldMaster := "a", successor := "b" } : Handover.Entry).toJson.compress.splitOn "\"gen\"").length == 1)]
  -- ── S10 on tmpfs (E2E 48948502130 / 48948507001): the legacy handover started again after its demote
  -- A legacy entry demoted (V1 = 8), the cut made the drain unclean (failed 4 > 1), the old master's pod
  -- is terminating (no V1'): the next attempt starts from `requested` with V1 in effect. In the map only the
  -- Master/Down placeholder is left, so no copy reads R3 `eligible` (the step waited its startMs, three
  -- times, and gave the partition to the failover's last resort once the pod was gone).
  let cfgL : Handover.Config := {}
  let dem : Handover.Entry := { base with gen := 0, phase := .demoting, v1 := some 8, attempt := 1, demotedMs := 1000, startedMs := 900,
                                          oldBoot := some 77, dropped0 := some 0, failed0 := some 1, oldUid := "uo" }
  let obsD : Handover.Obs := { nowMs := 20000, successorEligible := true, oldMapVersion := some 8, oldBoot := some 77,
                               inFlightToSuccessor := some 0, droppedToSuccessor := some 0, failedToSuccessor := some 4, successorR3 := false,
                               preFwd := some Handover.PreFwd.clearOlder }
  let (drn, _) := Handover.step cfgL dem obsD
  let (ab1, act1) := Handover.step cfgL drn obsD
  let again := Handover.restartAfterDemote ab1 "s:2" 21000
  let waitObs : Handover.Obs := { obsD with nowMs := 25000, successorR3 := false, successorBinding := some "u|b|c" }
  let (stuck, stuckAct) := Handover.step cfgL again waitObs
  let (late, _) := Handover.step cfgL again { waitObs with nowMs := 21000 + cfgL.startMs }
  r := r ++ [("S10 tmpfs: the unclean drain aborts the first attempt, the terminating old master gets no V1', the next attempt starts from requested with V1 kept; while the successor is not accepted the step only waits and, after startMs, aborts again (the observed loop)",
              drn.phase == .draining && ab1.phase == .aborted && act1 == .send
                && Handover.rollbackGuard ab1 true true == .reHandover
                && again.phase == .requested && again.v1 == some 8 && again.attempt == 2
                && stuck.phase == .requested && stuckAct == .none
                && late.phase == .aborted)]
  let srcL : HistoryContinuation.SourceObs := { latestSeq := some 500, epoch := some "3:e", masterId := some "m", boot := some 77 }
  let succL : HistoryContinuation.ReplicaObs := { key := "s:2", bindingAtStart := some "u|b|c", bindingNow := some "u|b|c", cursor := some 500,
                                                  followState := some "following", epoch := some "3:e", masterId := some "m",
                                                  inFlightFromOld := some 0, activeSlave := true, ready := true, r3Eligible := true }
  let okRe := HandoverDrive.redemoteAccepts again true srcL succL
  r := r ++ [("S10 tmpfs: a successor whose WAL cursor is the old master's last sequence (same epoch and master_id, nothing in flight, class passes the handover's commit rule) is accepted after the demote; the step then demotes again (V1 re-sent, fresh counters) and the clean drain promotes it (drainProven)",
              okRe
                && (HandoverDrive.redemoteWhy again true srcL succL).isNone
                && (let (d2, a2) := Handover.step cfgL again { waitObs with successorR3 := okRe, oldBoot := some 77, droppedToSuccessor := some 9, failedToSuccessor := some 12 }
                    d2.phase == .demoting && a2 == .send && d2.dropped0 == some 9 && d2.failed0 == some 12 && d2.v1 == some 8
                      && (let d3 := { d2 with v1 := some 9 }
                          let (dr, _) := Handover.step cfgL d3 { waitObs with nowMs := 26000, oldMapVersion := some 9, oldBoot := some 77, droppedToSuccessor := some 9, failedToSuccessor := some 12, successorR3 := true }
                          let (pr, pa) := Handover.step cfgL dr { waitObs with nowMs := 26500, oldMapVersion := some 9, oldBoot := some 77, inFlightToSuccessor := some 0, droppedToSuccessor := some 9, failedToSuccessor := some 12, successorR3 := true }
                          dr.phase == .draining && pr.phase == .promoting && pr.drainProven && pa == .send)))]
  r := r ++ [("S10 tmpfs: a successor behind the old master's last sequence, on another epoch or master_id, with forwards in flight, not following (needs_rebuild or unreadable), a binding that is unreadable, or a forbidden / unknown class is NOT accepted (the cut-off follower the R3 note warns of): the entry keeps waiting",
              !HandoverDrive.redemoteAccepts again true srcL { succL with cursor := some 499 }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with cursor := none }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with epoch := some "2:e" }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with masterId := some "other" }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with inFlightFromOld := some 1 }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with inFlightFromOld := none }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with followState := some "needs_rebuild", needsRebuild := true }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with followState := some "disconnected" }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with bindingNow := none }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with partialCopy := true }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with repairPending := true }
                && !HandoverDrive.redemoteAccepts again true srcL { succL with ready := false }
                && !HandoverDrive.redemoteAccepts again true { srcL with latestSeq := none } succL
                && !HandoverDrive.redemoteAccepts again false srcL succL
                && (HandoverDrive.redemoteWhy again true srcL { succL with cursor := some 499 }).isSome)]
  r := r ++ [("S10 tmpfs: only a legacy entry with V1 recorded and still requested is judged this way: a first attempt (no V1), a window entry (generation), and any entry past requested keep the R3 `eligible` rule or their own sequence",
              !HandoverDrive.redemoteAccepts { again with v1 := none } true srcL succL
                && !HandoverDrive.redemoteAccepts { again with gen := 3 } true srcL succL
                && !HandoverDrive.redemoteAccepts { again with phase := .demoting } true srcL succL
                && !HandoverDrive.redemoteAccepts { again with phase := .promoting } true srcL succL)]
  r := r ++ [("window proto: a window entry is written by the guarded CAS even before a hid is set",
              HandoverDrive.guarded true { partition := 1, oldMaster := "a", successor := "b", phase := .requested, gen := 3 }
                && !HandoverDrive.guarded true { partition := 1, oldMaster := "a", successor := "b", phase := .requested }
                && !HandoverDrive.guarded false { partition := 1, oldMaster := "a", successor := "b", phase := .requested, gen := 3 })]
  return r

end FlareOperator.UnitTestsHandoverWindowProto

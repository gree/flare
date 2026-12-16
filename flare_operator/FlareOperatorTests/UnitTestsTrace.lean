/-
  UnitTestsTrace.lean — E2E trace match, standby token, activation order, restore provenance: a part of the checks of UnitTests.lean,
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

-- ─── E2E evidence harness (TraceMatch): ambiguous input never passes ─────

open FlareOperator.E2E.TraceMatch in
private def tdec (seq : Nat) (conn key decision reason : String) : String :=
  s!"[1][NTC][cluster.cc:1544-_trace_read] read-trace seq={seq} conn={conn} key={key} via=client decision={decision} reason={reason} target=n0:12121 partition=0 own_role=slave own_state=active map_version=7 boot_id=1"

private def tans (seq : Nat) (conn key result reason : String) : String :=
  s!"[1][NTC][cluster.cc:1564-trace_read_result] read-trace-result seq={seq} conn={conn} key={key} via=client result={result} reason={reason}"

open FlareOperator.E2E.TraceMatch in
def checkTraceParse (ctx : Ctx) : IO Unit := do
  let all := ["init_mark_r0", "init_0", "init_1", "init_2"]
  let out := "END\r\nVALUE init_0 0 5\r\nval_0\r\nEND\r\nSERVER_ERROR read unavailable\r\nEND\r\n"
  check ctx "trace: replies parsed per key; an explicit error is err:, not a miss"
    (parseGetReplies all out == some [("init_mark_r0", "miss"), ("init_0", "=val_0"), ("init_1", "err:SERVER_ERROR read unavailable"), ("init_2", "miss")])
  check ctx "trace: fewer replies than GETs (cut off) is not observed"
    (parseGetReplies all "END\r\nVALUE init_0 0 5\r\nval_0\r\nEND\r\n" == none)
  check ctx "trace: a VALUE line without its data and END is not observed"
    (parseGetReplies ["k"] "VALUE k 0 5\r\n" == none)

open FlareOperator.E2E.TraceMatch in
def checkTraceMatch (ctx : Ctx) : IO Unit := do
  -- round 0 on conn A; a forwarded read of the same key on the peer's
  -- connection P; round 1 REUSES port A with its own marker
  let log := String.intercalate "\n" [
    tdec 1 "10.0.0.9:40000" "init_mark_r0" "local" "slave_guard_allowed", tans 2 "10.0.0.9:40000" "init_mark_r0" "miss" "local",
    tdec 3 "10.0.0.2:5555" "init_0" "local" "master", tans 4 "10.0.0.2:5555" "init_0" "miss" "local",
    tdec 5 "10.0.0.9:40000" "init_0" "local" "slave_guard_allowed", tans 6 "10.0.0.9:40000" "init_0" "hit" "local",
    tdec 7 "10.0.0.9:40000" "init_1" "proxy" "own_slave_balance_0", tans 8 "10.0.0.9:40000" "init_1" "unavailable" "forward_failed",
    tdec 9 "10.0.0.9:40000" "init_mark_r1" "local" "slave_guard_allowed", tans 10 "10.0.0.9:40000" "init_mark_r1" "miss" "local",
    tdec 11 "10.0.0.9:40000" "init_0" "local" "slave_guard_allowed", tans 12 "10.0.0.9:40000" "init_0" "miss" "local"]
  let tr := readTraces log
  let r0 := tracesAfterMarker tr "init_mark_r0"
  let r1 := tracesAfterMarker tr "init_mark_r1"
  let t0 := (r0.lookup "init_0").getD {}
  let t1 := (r0.lookup "init_1").getD {}
  let t10 := (r1.lookup "init_0").getD {}
  check ctx "trace: the same key on another connection (a forwarded read) is not matched"
    (t0.answer.map (traceField · "seq") == some "6" && !t0.ambiguous)
  check ctx "trace: a reused port is split at its next marker (round 0 does not take round 1's line)"
    (r0.length == 2 && t10.answer.map (traceField · "seq") == some "12")
  check ctx "trace: correct value with a local hit line is ok and local"
    (classifyAnswer "=val_0" "=val_0" t0 == .ok && answeredLocally t0)
  check ctx "trace: a failed forward answered END is a MASKED MISS, not ok and not availability"
    (classifyAnswer "=val_1" "miss" t1 == .maskedMiss)
  check ctx "trace: a real local miss of a present key is a data error from the own copy"
    (classifyAnswer "=val_0" "miss" t10 == .wrongLocal)
  check ctx "trace: an explicit error reply is refused (availability)"
    (classifyAnswer "=val_0" "err:SERVER_ERROR read unavailable" t0 == .refused)
  check ctx "trace: a legitimately absent key answered miss is ok"
    (classifyAnswer "miss" "miss" t10 == .ok)
  let fwd : KeyTrace := { decision := some (tdec 1 "c" "k" "proxy" "follow_guard"), answer := some (tans 2 "c" "k" "miss" "forwarded") }
  check ctx "trace: a wrong answer after forwarding is a data error of the forwarded-to node"
    (classifyAnswer "=v" "miss" fwd == .wrongForwarded)
  -- review 2026-10-13 finding 3: the acceptance's final copy check
  let ex := [("acc_0", "=v0"), ("acc_1", "miss")]
  let locHit : KeyTrace := { decision := some (tdec 1 "c" "acc_0" "local" "slave_guard_allowed"), answer := some (tans 2 "c" "acc_0" "hit" "local") }
  let locMiss : KeyTrace := { decision := some (tdec 3 "c" "acc_1" "local" "slave_guard_allowed"), answer := some (tans 4 "c" "acc_1" "miss" "local") }
  let pxHit : KeyTrace := { decision := some (tdec 1 "c" "acc_0" "proxy" "own_slave_balance_0"), answer := some (tans 2 "c" "acc_0" "hit" "forwarded") }
  let pxMiss : KeyTrace := { decision := some (tdec 3 "c" "acc_1" "proxy" "own_slave_balance_0"), answer := some (tans 4 "c" "acc_1" "miss" "forwarded") }
  check ctx "local copy: every key correct and answered from the replica's own copy passes"
    (judgeLocalCopy ex (some [("acc_0", "=v0"), ("acc_1", "miss")]) [("acc_0", locHit), ("acc_1", locMiss)]).isEmpty
  check ctx "local copy: correct answers PROXIED to the master fail (availability, not the copy)"
    ((judgeLocalCopy ex (some [("acc_0", "=v0"), ("acc_1", "miss")]) [("acc_0", pxHit), ("acc_1", pxMiss)]).length == 2)
  check ctx "local copy: a corrupted local value fails"
    ((judgeLocalCopy ex (some [("acc_0", "=CORRUPT"), ("acc_1", "miss")]) [("acc_0", locHit), ("acc_1", locMiss)]).length == 1)
  check ctx "local copy: a deleted key resurrected locally fails"
    ((judgeLocalCopy ex (some [("acc_0", "=v0"), ("acc_1", "=old")]) [("acc_0", locHit), ("acc_1", { locMiss with answer := some (tans 4 "c" "acc_1" "hit" "local") })]).length == 1)
  check ctx "local copy: absent == absent WITHOUT a trace is not a pass (None==None)"
    ((judgeLocalCopy ex (some [("acc_0", "=v0"), ("acc_1", "miss")]) [("acc_0", locHit)]).length == 1)
  check ctx "local copy: an unobserved round, a short reply set or nothing to check fail closed"
    (!(judgeLocalCopy ex none []).isEmpty && !(judgeLocalCopy ex (some [("acc_0", "=v0")]) [("acc_0", locHit)]).isEmpty &&
     !(judgeLocalCopy [] (some []) []).isEmpty)
  check ctx "local copy: an explicit error is not a match"
    ((judgeLocalCopy ex (some [("acc_0", "err:SERVER_ERROR x"), ("acc_1", "miss")]) [("acc_0", locHit), ("acc_1", locMiss)]).length == 1)
  -- review 2026-10-13 round 11: ACCEPTANCE's required observation fails
  -- closed — every field obtained on both sides, a 0 is a value
  let stS := fun (boot recon dump applied : String) =>
    s!"STAT pid 1\r\nSTAT curr_items 28\r\nSTAT reconstruction_started {recon}\r\nSTAT reconstruction_boot_id {boot}\r\nSTAT repl_applied_lsn {applied}\r\nSTAT rocksdb_master_id mid-r\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT rocksdb_copy_id copy-r\r\nSTAT rocksdb_latest_sequence_number {applied}\r\nSTAT rocksdb_wal_fallback_to_dump {dump}\r\nSTAT repl_follow_source_epoch 2:e\r\nEND\r\n"
  let stM := "STAT curr_items 28\r\nSTAT reconstruction_started 0\r\nSTAT reconstruction_boot_id 77\r\nSTAT repl_applied_lsn 0\r\nSTAT rocksdb_master_id mid-m\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT rocksdb_copy_id copy-m\r\nSTAT rocksdb_latest_sequence_number 183\r\nSTAT rocksdb_wal_fallback_to_dump 0\r\nEND\r\n"
  let podS := "uid-s|10.0.0.2|containerd://cs|0"
  let podM := "uid-m|10.0.0.1|containerd://cm|0"
  let mk (sStats sPod : Option String) (mStats mPod : Option String) : AccObs :=
    { replica := NodeObs.parse "10.0.0.2" sStats sPod, master := NodeObs.parse "10.0.0.1" mStats mPod }
  let o0 := mk (some (stS "55" "2" "1" "158")) (some podS) (some stM) (some podM)
  let o1 := mk (some (stS "55" "2" "1" "183")) (some podS) (some stM) (some podM)
  check ctx "acceptance obs: complete, unchanged, cursor forward passes (zeros are values)"
    ((o0.missing "b").isEmpty && (judgeNoRebuild "b" "a" o0 o1).isEmpty && caughtUp o1 && !caughtUp o0)
  check ctx "acceptance obs: stats unreadable on BOTH sides is not 'no rebuild' (none == none)"
    (!(judgeNoRebuild "b" "a" (mk none (some podS) none (some podM)) (mk none (some podS) none (some podM))).isEmpty)
  check ctx "acceptance obs: pod read failed on both sides (uid/containerID/restartCount) fails"
    (!(judgeNoRebuild "b" "a" (mk (some (stS "55" "2" "1" "158")) none (some stM) none) (mk (some (stS "55" "2" "1" "183")) none (some stM) none)).isEmpty)
  -- each required field absent (removed from the reply) fails on its own
  let fields := ["reconstruction_started", "reconstruction_boot_id", "repl_applied_lsn", "rocksdb_master_id",
    "rocksdb_source_epoch", "rocksdb_copy_id", "rocksdb_latest_sequence_number", "rocksdb_wal_fallback_to_dump", "curr_items",
    "repl_follow_source_epoch"]
  let drop := fun (out f : String) => String.intercalate "\r\n" ((out.splitOn "\r\n").filter (fun l => !l.startsWith s!"STAT {f} "))
  let eachFails := fields.all fun f =>
    let after := mk (some (drop (stS "55" "2" "1" "183") f)) (some podS) (some (drop stM f)) (some podM)
    let replicaOnly := mk (some (drop (stS "55" "2" "1" "183") f)) (some podS) (some stM) (some podM)
    !(judgeNoRebuild "b" "a" o0 after).isEmpty && !(judgeNoRebuild "b" "a" o0 replicaOnly).isEmpty &&
      ((judgeNoRebuild "b" "a" o0 replicaOnly).any (fun p => (p.splitOn f).length > 1))
  check ctx "acceptance obs: every required stats field, when missing, fails and is named"
    eachFails
  check ctx "acceptance obs: a reconstruction counter that cannot be read after the rebuild fails (not 'unchanged')"
    (!(judgeNoRebuild "b" "a" o0 (mk (some (drop (stS "56" "3" "1" "183") "reconstruction_started")) (some podS) (some stM) (some podM))).isEmpty)
  check ctx "acceptance obs: parse failures fail (non-digit counter, empty identity, garbage pod read)"
    (!(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "x2" "1" "183")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some ((stS "55" "2" "1" "183").replace "rocksdb_copy_id copy-r" "rocksdb_copy_id ")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some "uid-s|10.0.0.2|") (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some "uid-s|10.0.0.2||0") (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some "uid-s|10.0.0.2|containerd://cs|-1") (some stM) (some podM))).isEmpty)
  check ctx "acceptance obs: stats read from another address than the pod's fail (not bound to the pod)"
    (!(o0.replica.missing.isEmpty && (NodeObs.parse "10.0.0.9" (some (stS "55" "2" "1" "158")) (some podS)).missing.isEmpty))
  check ctx "acceptance obs: a rebuild, a dump fallback, a new process, a new copy, a restart, a recreation, a history change each fail"
    (!(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "3" "1" "183")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "2" "183")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "56" "2" "1" "183")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some ((stS "55" "2" "1" "183").replace "copy-r" "copy-r2")) (some podS) (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some "uid-s|10.0.0.2|containerd://cs2|1") (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some "uid-s2|10.0.0.2|containerd://cs|0") (some stM) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some podS) (some (stM.replace "2:e" "3:f")) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some (stS "55" "2" "1" "183")) (some podS) (some (stM.replace "mid-m" "mid-x")) (some podM))).isEmpty &&
     !(judgeNoRebuild "b" "a" o0 (mk (some ((stS "55" "2" "1" "183").replace "repl_follow_source_epoch 2:e" "repl_follow_source_epoch 1:old")) (some podS) (some stM) (some podM))).isEmpty)
  check ctx "acceptance obs: the cursor going back fails; caughtUp needs both item counts (never none == none)"
    (!(judgeNoRebuild "b" "a" o1 o0).isEmpty &&
     !caughtUp (mk (some (drop (stS "55" "2" "1" "183") "curr_items")) (some podS) (some (drop stM "curr_items")) (some podM)))
  -- review of d311227 (P1): the large-value follow test fails closed — a
  -- head or cursor that was not read is never 0, a count is not a copy
  check ctx "big value: reaching the head needs the cursor AND the head read (an unread cursor is not ≥ 0)"
    (reachedHead o1 183 && !reachedHead o1 184 && !reachedHead o0 183 &&
     !reachedHead (mk (some (drop (stS "55" "2" "1" "183") "repl_applied_lsn")) (some podS) (some stM) (some podM)) 0 &&
     !reachedHead (mk none (some podS) none (some podM)) 0)
  check ctx "big value: the cursor must pass the large batch between two complete observations"
    ((crossedBatch o0 o1 170).isEmpty && !(crossedBatch o0 o1 184).isEmpty && !(crossedBatch o0 o1 150).isEmpty &&
     !(crossedBatch o0 (mk (some (drop (stS "55" "2" "1" "183") "repl_applied_lsn")) (some podS) (some stM) (some podM)) 170).isEmpty &&
     !(crossedBatch (mk none (some podS) none (some podM)) o1 170).isEmpty)
  check ctx "big value: STORED / DELETED must be a reply line; unobserved, NOT_FOUND, errors and mentions fail"
    (acked "DELETED" (some "DELETED\r\n") && !acked "DELETED" none && !acked "DELETED" (some "NOT_FOUND\r\n") &&
     !acked "DELETED" (some "SERVER_ERROR not DELETED\r\n") && !acked "DELETED" (some "") &&
     acked "STORED" (some "STORED\r\n") && !acked "STORED" (some "NOT_STORED\r\n"))
  let h64 := String.mk (List.replicate 64 'a')
  check ctx "big value: the generated value's report needs a size and a 64-hex sha256 (no default)"
    (parseDigestReport s!"5242880\n{h64}  /tmp/accbig\n" == some (5242880, h64) &&
     parseDigestReport "" == none && parseDigestReport s!"{h64}  /tmp/accbig\n" == none &&
     parseDigestReport s!"x\n{h64}  /tmp/accbig\n" == none && parseDigestReport "5242880\nabc  /tmp/accbig\n" == none &&
     parseDigestReport s!"5242880\n{h64}  /tmp/accbig\nextra\n" == none)
  let bigLoc : KeyTrace := { decision := some (tdec 1 "c" "accbig_value" "local" "slave_guard_allowed"), answer := some (tans 2 "c" "accbig_value" "hit" "local") }
  let bigPx : KeyTrace := { decision := some (tdec 1 "c" "accbig_value" "proxy" "own_slave_balance_0"), answer := some (tans 2 "c" "accbig_value" "hit" "forwarded") }
  let want := [("accbig_value", digestAnswer h64 5242880)]
  check ctx "big value: the local copy is compared by content AND size, and a proxied answer fails"
    ((judgeLocalCopy want (some [("accbig_value", s!"=sha256:{h64}:5242880")]) [("accbig_value", bigLoc)]).isEmpty &&
     (judgeLocalCopy want (some [("accbig_value", s!"=sha256:{h64}:5242879")]) [("accbig_value", bigLoc)]).length == 1 &&
     (judgeLocalCopy want (some [("accbig_value", s!"=sha256:{String.mk (List.replicate 64 'b')}:5242880")]) [("accbig_value", bigLoc)]).length == 1 &&
     (judgeLocalCopy want (some [("accbig_value", s!"=sha256:{h64}:5242880")]) [("accbig_value", bigPx)]).length == 1 &&
     (judgeLocalCopy want (some [("accbig_value", "miss")]) [("accbig_value", { bigLoc with answer := some (tans 2 "c" "accbig_value" "miss" "local") })]).length == 1)

-- ─── E2E wal-standby-follow: "the standby is not a node" matches whole names only ──

open FlareOperator.E2E.Helpers in
def checkStandbyTokenMatch (ctx : Ctx) : IO Unit := do
  let ns := "flare-wal-standby"
  let node := fun (h : String) (port : Nat) => ({ fqdn := h, port := port, role := 1, state := 0, partition := 0, balance := 0 } : NodeSyncEntry)
  let cluster := [node s!"walsb-nodes-0.walsb-nodes.{ns}.svc.cluster.local" 12121,
                  node s!"walsb-nodes-1.walsb-nodes.{ns}.svc.cluster.local" 12121]
  -- the namespace holds the pod name: not a match (the false positive of the first run)
  check ctx "standby: the pod name inside the namespace is not the standby" (!(cluster.any (isStandbyEntry · "wal-standby" "10.0.0.5")))
  check ctx "standby: the namespace in a node name is not a token match" (!(namesPod s!"NODE walsb-nodes-0.walsb-nodes.{ns}.svc.cluster.local 12121" "wal-standby"))
  check ctx "standby: the namespace in a log line is not a token match" (!(namesPod s!"[pod/x] -n {ns} reconcile" "wal-standby"))
  -- the standby itself is found, on any port
  check ctx "standby: an entry with the pod's IP is the standby" (isStandbyEntry (node "10.0.0.5" 12121) "wal-standby" "10.0.0.5")
  check ctx "standby: an entry with the pod's IP on another port is the standby" (isStandbyEntry (node "10.0.0.5" 9999) "wal-standby" "10.0.0.5")
  check ctx "standby: an entry named by the pod is the standby" (isStandbyEntry (node s!"wal-standby.{ns}.svc.cluster.local" 12121) "wal-standby" "10.0.0.5")
  check ctx "standby: an entry with the bare pod name is the standby" (isStandbyEntry (node "wal-standby" 12121) "wal-standby" "10.0.0.5")
  check ctx "standby: the pod name as a token is found" (namesPod s!"connect wal-standby.{ns}.svc:1" "wal-standby")
  check ctx "standby: the bare pod name is found" (namesPod "peer wal-standby" "wal-standby")
  -- IPs: another address that merely contains it is not the standby
  check ctx "standby: 10.0.0.5 is not inside 10.0.0.50" (!(namesIp "NODE 10.0.0.50 12121" "10.0.0.5"))
  check ctx "standby: 10.0.0.5 is not inside 110.0.0.5" (!(namesIp "from 110.0.0.5:1" "10.0.0.5"))
  check ctx "standby: 10.0.0.5 is found with a port" (namesIp "from 10.0.0.5:4000" "10.0.0.5")
  check ctx "standby: 10.0.0.5 is found at the end of a sentence" (namesIp "peer 10.0.0.5." "10.0.0.5")
  check ctx "standby: an empty name matches nothing" (!(namesPod "anything" ""))

open FlareOperator.E2E.TraceMatch in
def checkTraceAmbiguity (ctx : Ctx) : IO Unit := do
  let c := "10.0.0.9:40001"
  let base := [tdec 1 c "init_mark_r0" "local" "x", tdec 2 c "init_0" "local" "slave_guard_allowed"]
  let dup := readTraces (String.intercalate "\n" (base ++ [tans 3 c "init_0" "hit" "local", tans 4 c "init_0" "hit" "local"]))
  let missing := readTraces (String.intercalate "\n" base)
  let truncated := readTraces (String.intercalate "\n" (base ++ ["[1][NTC] read-trace-result seq=3 conn=" ++ c ++ " key=init_0 via=client result=hi"]))
  let markerTwice := readTraces (String.intercalate "\n" (base ++ [tans 3 c "init_0" "hit" "local", tdec 4 "10.0.0.9:40002" "init_mark_r0" "local" "x"]))
  let contra := readTraces (String.intercalate "\n" (base ++ [tans 3 c "init_0" "miss" "local"]))
  let noMarker := readTraces (String.intercalate "\n" [tdec 2 c "init_0" "local" "x", tans 3 c "init_0" "hit" "local"])
  let cls := fun (tr : List String) (a : String) => classifyAnswer "=val_0" a (((tracesAfterMarker tr "init_mark_r0").lookup "init_0").getD {})
  check ctx "trace: a duplicated answer line is ambiguous" (cls dup "=val_0" == .ambiguous)
  check ctx "trace: a missing answer line is untraced" (cls missing "=val_0" == .untraced)
  check ctx "trace: a truncated answer line is ambiguous" (cls truncated "=val_0" == .ambiguous)
  check ctx "trace: a marker seen twice makes its round ambiguous" (cls markerTwice "=val_0" == .ambiguous)
  check ctx "trace: a value reply with a 'miss' answer line contradicts: ambiguous" (cls contra "=val_0" == .ambiguous)
  check ctx "trace: without its marker no GET is matched (untraced)" (cls noMarker "=val_0" == .untraced)
  check ctx "trace: none of the ambiguous inputs classifies as ok"
    ([cls dup "=val_0", cls missing "=val_0", cls truncated "=val_0", cls markerTwice "=val_0", cls contra "=val_0", cls noMarker "=val_0"].all (· != .ok))

open FlareOperator.E2E.TraceMatch in
def checkActivationOrder (ctx : Ctx) : IO Unit := do
  let n := fun (i : Nat) => s!"empty-source-nodes-{i}.empty-source-nodes.flare-empty-source.svc.cluster.local:12121"
  let acc := fun (v i : Nat) => s!"[NTC] node map accepted (version {v}, 3 entries); own role=slave state=prepare balance=0 partition=0; masters: 0={n i}/active"
  let dump := fun (i : Nat) => s!"[NTC] starting dump operation (master={n i}, partition=0)"
  let chk := fun (i v : Nat) => s!"[NTC] activation source check passed (attempt 1): source {n i} is the partition's master in the map read at version {v} (now {v}); copy master_id x, source epoch e"
  let act := fun (i : Nat) => s!"[NTC] node activated (attempt 1) on the copy from {n i} (map version now 9)"
  let stop := s!"[WRN] activation STOPPED before attempt 1: the partition's master is now {n 1}, not the source {n 2}"
  let old := "empty-source-nodes-2"
  check ctx "containsSubstr (linear rewrite): same answers — empty needle, start, end, absent, longer needle, multibyte text"
    (FlareOperator.E2E.Helpers.containsSubstr "abc" "" && FlareOperator.E2E.Helpers.containsSubstr "abc" "ab"
      && FlareOperator.E2E.Helpers.containsSubstr "abc" "bc" && !FlareOperator.E2E.Helpers.containsSubstr "abc" "bd"
      && !FlareOperator.E2E.Helpers.containsSubstr "ab" "abc" && FlareOperator.E2E.Helpers.containsSubstr "再構築 held by X" "held by"
      && FlareOperator.E2E.Helpers.containsSubstr "a再b" "再b" && !FlareOperator.E2E.Helpers.containsSubstr "a再b" "再c"
      && FlareOperator.E2E.Helpers.containsSubstr "aaab" "aab")
  check ctx "waitForCondition (review): a check starts only before the deadline; a hold AFTER it is late (not OK); at the deadline OK still counts; a miss at or after it is a timeout"
    (FlareOperator.E2E.Helpers.mayStartCheck 999 1000 && !FlareOperator.E2E.Helpers.mayStartCheck 1000 1000
      && FlareOperator.E2E.Helpers.waitStep true 1000 1000 == .ok
      && FlareOperator.E2E.Helpers.waitStep true 1001 1000 == .late
      && FlareOperator.E2E.Helpers.waitStep false 1000 1000 == .timeout
      && FlareOperator.E2E.Helpers.waitStep false 999 1000 == .again)
  -- R4 receiver filter (review): flared's real versioned line (cluster.cc
  -- log_notice format) and the older lines are kept; unrelated lines are not
  let realAccept := "2026-10-06T10:11:12.123456789Z [140239964415680][NTC][cluster.cc:1289-_reconstruct_node_partition_map] node map accepted (version 4294967390, 3 entries); own role=slave state=active balance=50 partition=0; masters: 0=continuous-replication-nodes-0.continuous-replication-nodes.flare-continuous-replication.svc.cluster.local:12121/active"
  check ctx "R4 receiver filter: the versioned 'node map accepted' line is kept (it was dropped before), with node_balance / node sync / role shift lines; an unrelated line is not"
    (receiverMapLine realAccept
      && receiverMapLine "[NTC] shifting node_role (node_key=x, old_role=slave, old_partition=0, new_role=master, new_partition=0)"
      && receiverMapLine "[NTC] node_balance changed 50 -> 0"
      && receiverMapLine "[NTC] read source BOUND to m (epoch e)"
      && !receiverMapLine "[NTC] storage open")
  let hold := "[NTC] activation attempt 1 held by FLARE_TEST_ACTIVATION_HOLD_FILE"
  let newPodName := "empty-source-nodes-1"
  check ctx "activation precondition (review round 3): held, then the new map accepted, then STOPPED (no held line after the acceptance is needed) — holds"
    (heldAcrossNewMap [dump 2, hold, hold, acc 415 1, stop] newPodName == none)
  check ctx "activation precondition (review round 3): the CI 37731207056 shape (activated on the old map, then accepted), no hold before the acceptance, no acceptance — NOT met"
    ((heldAcrossNewMap [dump 2, hold, chk 2 410, act 2, acc 415 1] newPodName).isSome
      && (heldAcrossNewMap [dump 2, acc 415 1, hold] newPodName).isSome
      && (heldAcrossNewMap [dump 2, hold] newPodName).isSome
      && (heldAcrossNewMap [dump 2, acc 415 1] newPodName).isSome)
  let new := "empty-source-nodes-1"
  -- CI 37438962871 test 4, shortened
  let ci := [acc 408 2, dump 2, acc 415 1, stop, dump 1, chk 1 435, act 1, acc 442 1]
  check ctx "activation: CI 37438962871 (old copy STOPPED after the new map, new copy checked then activated) passes"
    (judgeActivation ci old new).isPass
  check ctx "activation: the old copy activated AFTER accepting the new map is a bug"
    (match judgeActivation [dump 2, acc 415 1, chk 2 410, act 2] old new with | .bug _ => true | _ => false)
  check ctx "activation: the old source validated against the new map's version is a bug"
    (match judgeActivation [dump 2, acc 415 1, chk 2 415, act 2] old new with | .bug _ => true | _ => false)
  check ctx "activation: the old copy activated BEFORE accepting the new map is undecided, not a pass"
    (match judgeActivation [dump 2, chk 2 408, act 2, acc 415 1] old new with | .undecided _ => true | _ => false)
  check ctx "activation: no line accepting the new map is undetermined"
    (match judgeActivation [dump 1, chk 1 435, act 1] old new with | .undetermined _ => true | _ => false)
  check ctx "activation: activating without a passing check of that copy is a bug"
    (match judgeActivation [acc 415 1, dump 1, act 1] old new with | .bug _ => true | _ => false)
  check ctx "activation: a new dump after the last passing check, then activation, is a bug"
    (match judgeActivation [acc 415 1, dump 1, chk 1 420, dump 1, act 1] old new with | .bug _ => true | _ => false)
  check ctx "activation: no activation in the window is undetermined"
    (match judgeActivation [acc 415 1, dump 1, chk 1 420] old new with | .undetermined _ => true | _ => false)
  check ctx "activation: a passing check without a map version is undetermined"
    (match judgeActivation [acc 415 1, dump 2, "[NTC] activation source check passed (attempt 1): source " ++ n 2 ++ " is the partition's master", act 1] old new with | .undetermined _ => true | _ => false)

-- ─── authoritative history (user direction 2026-10-09) ───────────────────

open PromotionEvidence in
/-- Restore provenance (restore-isolated 5): the binding the operator expects
    is the one flared builds from the META the operator serves; a restored
    copy only for exactly its binding, an unbound restored copy never; a bound
    live copy never for another partition index / routing rule, but across a
    partition COUNT change. -/
def checkRestoreProvenance (ctx : Ctx) : IO Unit := do
  let (_, metaResp) := Reconciler.reconcileStep FlareClusterState.default { metadata := { name := "c" }, spec := { partitions := 1, replicas := 2 } } .Meta
  let metaLines := match metaResp with | .End ls => ls | _ => []
  check ctx "restore provenance: bindingFor uses exactly the routing layout the operator serves in META (size / jenkins / modular / hint 1 / virtual 4096)"
    (metaLines.contains s!"META partition-size {FlareClusterState.default.partitionSize}"
      && metaLines.contains "META key-hash-algorithm jenkins" && metaLines.contains "META partition-type modular"
      && metaLines.contains "META partition-modular-hint 1" && metaLines.contains "META partition-modular-virtual 4096"
      && bindingFor 0 1 1024 == "v1 partition=0 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096"
      && (parseBinding (bindingFor 3 4 1024)).isSome
      && (parseBinding "v1 partition=0").isNone && (parseBinding "v2 partition=0 partitions=1 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096").isNone
      && (parseBinding "v1 partition=0 partition=0 size=1024 hash=jenkins resolver=modular hint=1 virtual=4096").isNone)
  let p0n1 := bindingFor 0 1 1024
  let p1n2 := bindingFor 1 2 1024
  let p0n2 := bindingFor 0 2 1024
  check ctx "restore provenance: a RESTORED copy only for its binding's partition and routing rule (P1 of 2 into a 1-partition P0: refused; another hash: refused; unbound: refused; the COUNT is not compared); a LIVE copy is never in conflict (its partition is the operator's decision)"
    ((bindingConflict (some p1n2) (some 1) p0n1).isSome
      && (bindingConflict (some (p0n1.replace "jenkins" "simple")) (some 1) p0n1).isSome
      && (bindingConflict (some "-") (some 1) p0n1).isSome
      && (bindingConflict none (some 1) p0n1).isSome
      && (bindingConflict (some "garbage") (some 1) p0n1).isSome
      && (bindingConflict (some p0n1) (some 1) p0n1).isNone
      && (bindingConflict (some p0n2) (some 1) p0n1).isNone
      && (bindingConflict (some p1n2) (some 0) p0n1).isNone
      && (bindingConflict (some "garbage") (some 0) p0n1).isNone
      && (bindingConflict none none p0n1).isNone)
  let base := "STAT curr_items 25\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u1:2\r\nSTAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\n"
  let obs : Observed := { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false, lastMasterHistory := none, expectedBinding := some p0n1 }
  let cls := fun (extra : String) => classify (some (base ++ extra ++ "END\r\n")) obs
  check ctx "restore provenance in the classifier: another partition's restored copy is FORBIDDEN (before any history rule); its own restored copy and a live copy bound elsewhere are not forbidden for that reason; an invalid restored flag is unknown"
    ((match cls s!"STAT rocksdb_partition_binding {p1n2}\r\nSTAT rocksdb_restored_unverified 1\r\n" with | .forbidden w => (w.splitOn "restore provenance").length > 1 | _ => false)
      && (match cls "STAT rocksdb_partition_binding -\r\nSTAT rocksdb_restored_unverified 1\r\n" with | .forbidden _ => true | _ => false)
      && (match cls s!"STAT rocksdb_partition_binding {p0n1}\r\nSTAT rocksdb_restored_unverified 1\r\n" with | .forbidden w => (w.splitOn "restore provenance").length == 1 | _ => true)
      && (match cls s!"STAT rocksdb_partition_binding {p1n2}\r\nSTAT rocksdb_restored_unverified 0\r\n" with | .forbidden w => (w.splitOn "restore provenance").length == 1 | _ => true)
      && (match cls "STAT rocksdb_restored_unverified x\r\n" with | .unknown _ => true | _ => false)
      && (match classify (some (base ++ s!"STAT rocksdb_partition_binding {p1n2}\r\nSTAT rocksdb_restored_unverified 1\r\nEND\r\n")) { obs with expectedBinding := none } with | .forbidden w => (w.splitOn "restore provenance").length == 1 | _ => true))

open FlareOperator.AuthoritativeHistory in
/-- authority 29 as a PURE state transition (restored map -> both pods
    re-register -> history adoption -> classification), through the real
    functions. It states WHEN the recovery is automatic and when it is held
    (safe, needs a human); it is NOT a claim about why the CI failure happened. -/
def checkAuthority29Transitions (ctx : Ctx) : IO Unit := do
  let crd2 : FlareClusterView := { metadata := { name := "ci" }, spec := { partitions := 1, replicas := 2 } }
  let mk := fun (n : String) (r : FlareRole) (st : FlareState) (lmo : Int) =>
    (s!"{n}:12121", ({ serverName := n, serverPort := 12121, role := r, state := st, partition := 0, lastMasterOf := lmo } : FlareNode))
  let restored := ({ nodeMap := [mk "a" .Master .Active (-1), mk "b" .Slave .Active (-1)] } : FlareClusterState).rebuildPartitionMap
  let (s1, _) := Reconciler.reconcileStep restored crd2 (.NodeAdd "a" 12121)
  let (s2, _) := Reconciler.reconcileStep s1 crd2 (.NodeAdd "b" 12121)
  let node := fun (st : FlareClusterState) (n : String) => st.lookupNode s!"{n}:12121"
  check ctx "authority 29 transition: after both pods re-register the restored map has NO master; both copies are Slave/Prepare; exactly the ex-master carries lastMasterOf"
    ((s2.nodeMap.all fun (_, n) => n.role == FlareRole.Slave && n.state == FlareState.Prepare)
      && ((node s2 "a").map (·.lastMasterOf)) == some 0 && ((node s2 "b").map (·.lastMasterOf)) == some (-1))
  let stats := fun (mid ep cid boot : String) =>
    s!"STAT curr_items 30\r\nSTAT reconstruction_boot_id {boot}\r\nSTAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state revalidating\r\nSTAT repl_read_source_reason the master went\r\nSTAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rebuild_parked 0\r\nSTAT rocksdb_switch_unresolved 0\r\nSTAT rocksdb_copy_id {cid}\r\nSTAT rocksdb_master_id {mid}\r\nSTAT rocksdb_source_epoch {ep}\r\nEND\r\n"
  let absentStore := load "uid" 1 (some none) true
  let sa := seenOfReply "ua" (some (stats "M" "2:e" "ca:1" "ba"))
  let sbSame := seenOfReply "ub" (some (stats "M" "2:e" "cb:1" "bb"))
  let sbOther := seenOfReply "ub" (some (stats "M" "1:old" "cb:1" "bb"))
  let lastMasterOf := fun (st : FlareClusterState) => match (st.nodeMap.filter fun (_, n) => n.lastMasterOf == 0).map Prod.fst with | [x] => some x | _ => none
  let obs := fun (h : Option (String × String)) => ({ mapPrepare := true, mapActive := false, podReady := false, partitionHasMaster := false, lastMasterHistory := h } : PromotionEvidence.Observed)
  check ctx "authority 29 transition: AUTOMATIC recovery when every copy is read and holds ONE history, with the approval: the record is adopted from the last master, and then the copies classify as promotable (lagging, same history) instead of 'not recorded'"
    ((match establish absentStore 0 none [("a:12121", sa), ("b:12121", sbSame)] true "t" (lastMasterOf s2) with
        | (_, .recorded 0 r _) => r.holder == "a:12121" && r.hist == ⟨"M", "2:e"⟩ | _ => false)
      && (PromotionEvidence.classify (some (stats "M" "2:e" "cb:1" "bb")) (obs (some ("M", "2:e")))).label == "lagging (same history)"
      && (PromotionEvidence.classify (some (stats "M" "2:e" "cb:1" "bb")) (obs none)).promotable == false)
  check ctx "authority 29 transition: HELD (safe; a human decides) — differing histories, no approval, two last masters (a map saved while a demoted ex-master was still Prepare); HELD only until read — an unreadable copy (RBAC) is adopted once it is read again"
    ((match establish absentStore 0 none [("a:12121", sa), ("b:12121", sbOther)] true "t" (lastMasterOf s2) with | (_, .held 0 _) => true | _ => false)
      && (establish absentStore 0 none [("a:12121", sa), ("b:12121", sbSame)] false "t" (lastMasterOf s2)).2 == .none
      && (let twoLast := ({ nodeMap := [mk "a" .Slave .Prepare 0, mk "b" .Slave .Prepare 0] } : FlareClusterState)
          match establish absentStore 0 none [("a:12121", sa), ("b:12121", sbSame)] true "t" (lastMasterOf twoLast) with | (_, .held 0 _) => true | _ => false)
      && (match establish absentStore 0 none [("a:12121", sa), ("b:12121", .unreadable)] true "t" (lastMasterOf s2) with | (_, .held 0 _) => true | _ => false)
      && (match establish absentStore 0 none [("a:12121", sa), ("b:12121", sbSame)] true "t" (lastMasterOf s2) with | (_, .recorded 0 _ _) => true | _ => false))
  -- the HOLD's recovery (RUNBOOK #history-held-masterless): a PERSON names the
  -- copy to keep; the operator never picks one by itself
  let differing := [("a:12121", sa), ("b:12121", sbOther)]
  let twoLast := ({ nodeMap := [mk "a" .Slave .Prepare 0, mk "b" .Slave .Prepare 0] } : FlareClusterState)
  let emptyB := seenOfReply "ub" (some ((stats "M" "9:new" "cb:9" "bb").replace "STAT curr_items 30" "STAT curr_items 0"))
  check ctx "authority 29 hold recovery: a copy CHOSEN by a person (differing histories, or two last masters) is adopted with its own history as the holder; the held states before the choice stay held"
    ((match adoptChosen absentStore 0 none differing "b:12121" "t" with
        | (s', .recorded 0 r _) => r.holder == "b:12121" && r.hist == ⟨"M", "1:old"⟩ && s'.recorded 0 == some ⟨"M", "1:old"⟩ | _ => false)
      && (match establish absentStore 0 none [("a:12121", sa), ("b:12121", sbSame)] true "t" (lastMasterOf twoLast) with
          | (st', .held 0 _) => (match adoptChosen st' 0 none [("a:12121", sa), ("b:12121", sbSame)] "a:12121" "t" with
              | (_, .recorded 0 r _) => r.holder == "a:12121" | _ => false)
          | _ => false))
  check ctx "authority 29 hold recovery REFUSED (stays held, reason given): a copy not read, a chosen copy not among the copies, an unhealthy or EMPTY chosen copy while another holds data; no effect with a master in the map or a known record"
    ((match adoptChosen absentStore 0 none [("a:12121", sa), ("b:12121", .unreadable)] "a:12121" "t" with | (_, .held 0 _) => true | _ => false)
      && (match adoptChosen absentStore 0 none differing "c:12121" "t" with | (_, .held 0 _) => true | _ => false)
      && (match adoptChosen absentStore 0 none [("a:12121", sa), ("b:12121", emptyB)] "b:12121" "t" with | (_, .held 0 w) => (w.splitOn "EMPTY").length > 1 | _ => false)
      && (match adoptChosen absentStore 0 none [("a:12121", sa), ("b:12121", seenOfReply "ub" (some ((stats "M" "1:old" "cb:1" "bb").replace "rocksdb_quarantined 0" "rocksdb_quarantined 1")))] "b:12121" "t" with | (_, .held 0 _) => true | _ => false)
      && (adoptChosen absentStore 0 (some "a:12121") differing "b:12121" "t").2 == .none
      && (match adoptChosen absentStore 0 none differing "b:12121" "t" with
          | (s', _) => (adoptChosen s' 0 none differing "a:12121" "t").2 == .none))

end FlareOperator.UnitTests

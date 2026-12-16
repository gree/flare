/-
  UnitTestsEvidence.lean — SyncEvidence, StatsObservation, FollowEvidence: a part of the checks of UnitTests.lean,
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
import FlareOperatorTests.UnitTestsLedger

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

-- ── SyncEvidence (SAF-03) ────────────────────────────────────────────

open FlareOperator.SyncEvidence in
def ep : Episode := { nodeKey := slaveKey, masterKey := masterKey }

open FlareOperator.SyncEvidence in
def rd (boot cid : Option Nat) (st : Option String) (lsid : Option Nat) (src : Option String)
    (sId mId : Option String) (sLsn mSeq : Option Nat) (rocks : Option Bool) : Reading :=
  { bootId := boot, currentId := cid, currentState := st, lastSuccessId := lsid, lastSuccessSource := src,
    slaveMasterId := sId, masterId := mId, slaveLsn := sLsn, masterSeq := mSeq, masterIsRocksdb := rocks }

-- A good RocksDB record: #1 succeeded from the master, lineage A, cursor seeded.
open FlareOperator.SyncEvidence in
def goodR : Reading := rd (some 100) (some 1) (some "succeeded") (some 1) (some masterKey) (some "A") (some "A") (some 990) (some 1000) (some true)

open FlareOperator.SyncEvidence in
def isActivate : Verdict → Bool | .activate _ => true | _ => false
open FlareOperator.SyncEvidence in
def isWait : Verdict → Bool | .wait _ => true | _ => false
open FlareOperator.SyncEvidence in
def isSourceChanged : Verdict → Bool | .sourceChanged _ => true | _ => false

open FlareOperator.SyncEvidence in
def checkEpisodes (ctx : Ctx) : IO Unit := do
  let e1 := reconcileEpisodes [] [(slaveKey, masterKey)]
  check ctx "a Slave/Prepare node under an Active master starts an episode"
    (e1.map (·.nodeKey) == [slaveKey] && e1.map (·.cycles) == [0])
  let e2 := reconcileEpisodes e1 [(slaveKey, masterKey)]
  check ctx "the same source keeps the episode and counts the pass"
    (e2.map (·.cycles) == [1])
  let e3 := reconcileEpisodes e2 [(slaveKey, "other:12121")]
  check ctx "a different master between passes restarts the episode"
    (e3.map (·.masterKey) == ["other:12121"] && e3.map (·.cycles) == [0] && e3.map (·.masterId) == [none])
  check ctx "a node no longer Slave/Prepare ends its episode"
    ((reconcileEpisodes e2 []).isEmpty)

open FlareOperator.SyncEvidence in
def checkJudgeRefusals (ctx : Ctx) : IO Unit := do
  check ctx "a changed master key is a source change, not a wait"
    (isSourceChanged (judge ep "other:12121" goodR).2)
  let (pinned, _) := judge ep masterKey goodR
  check ctx "the master lineage is pinned at first sight"
    (pinned.masterId == some "A")
  check ctx "a changed master lineage is a source change"
    (isSourceChanged (judge pinned masterKey { goodR with slaveMasterId := some "B", masterId := some "B" }).2)
  check ctx "an unreadable record is refused"
    (isWait (judge ep masterKey { goodR with currentId := none }).2)
  check ctx "no reconstruction in this process (#0) is refused even with a near cursor"
    (isWait (judge ep masterKey { goodR with currentId := some 0, lastSuccessId := some 0, currentState := some "none", slaveLsn := some 999 }).2)
  check ctx "the latest reconstruction RUNNING is refused (past success is not the current copy)"
    (isWait (judge ep masterKey { goodR with currentId := some 2, currentState := some "running", lastSuccessId := some 1 }).2)
  check ctx "the latest reconstruction FAILED after an earlier success is refused (store may be partial)"
    (isWait (judge ep masterKey { goodR with currentId := some 2, currentState := some "failed", lastSuccessId := some 1 }).2)
  check ctx "the latest reconstruction ABORTED is refused"
    (isWait (judge ep masterKey { goodR with currentId := some 2, currentState := some "aborted", lastSuccessId := some 1 }).2)
  check ctx "a success from a DIFFERENT source than the current master is refused"
    (isWait (judge ep masterKey { goodR with lastSuccessSource := some "former:12121" }).2)
  check ctx "reviewer input (round 1): same lineage, slave LSN 0, master 10000 → refused (cursor not seeded)"
    (isWait (judge ep masterKey { goodR with slaveLsn := some 0, masterSeq := some 10000 }).2)
  check ctx "a lineage mismatch is refused"
    (isWait (judge ep masterKey { goodR with slaveMasterId := some "Z" }).2)
  check ctx "a cursor AHEAD of the head is refused"
    (isWait (judge ep masterKey { goodR with slaveLsn := some 1001 }).2)
  check ctx "RocksDB with lineage missing → refused (truncated reply)"
    (isWait (judge ep masterKey { goodR with slaveMasterId := none, masterId := none }).2)
  check ctx "RocksDB with cursor missing → refused"
    (isWait (judge ep masterKey { goodR with slaveLsn := none, masterSeq := none }).2)
  check ctx "an INCOMPLETE master stats reply (backend unknown) is refused"
    (isWait (judge ep masterKey { goodR with masterIsRocksdb := none }).2)

open FlareOperator.SyncEvidence in
def checkJudgeAcceptance (ctx : Ctx) : IO Unit := do
  check ctx "RocksDB: latest #1 succeeded from the current master, lineage matches, cursor seeded → activate"
    (isActivate (judge ep masterKey goodR).2)
  check ctx "a FAR-behind but seeded cursor does not block (proximity is not the test)"
    (isActivate (judge ep masterKey { goodR with slaveLsn := some 10, masterSeq := some 1000000 }).2)
  check ctx "non-RocksDB backend (complete reply, no rocksdb keys) activates on the record alone"
    (isActivate (judge ep masterKey (rd (some 100) (some 1) (some "succeeded") (some 1) (some masterKey) none none none none (some false))).2)
  -- Review item 3 (second round): "failure then success" — #1 failed, #2 succeeded.
  check ctx "failure then success: #2 succeeded after #1 failed → activate (counters 2/1 would have said IN FLIGHT)"
    (isActivate (judge ep masterKey { goodR with currentId := some 2, lastSuccessId := some 2 }).2)
  check ctx "abort then success: #2 succeeded after #1 was aborted → activate"
    (isActivate (judge ep masterKey { goodR with currentId := some 2, lastSuccessId := some 2, currentState := some "succeeded" }).2)
  check ctx "after a restart, the new process's own #1 success activates"
    (isActivate (judge ep masterKey { goodR with bootId := some 200 }).2)
  let (afterChange, v1) := judge (ep.restart masterKey) masterKey { goodR with lastSuccessSource := some "old:12121", slaveMasterId := some "OLD", masterId := some "NEW" }
  check ctx "after a source change a success from the OLD master is refused"
    (isWait v1)
  check ctx "once a success from the new master (matching lineage) is recorded it activates"
    (isActivate (judge afterChange masterKey { goodR with currentId := some 2, lastSuccessId := some 2, slaveMasterId := some "NEW", masterId := some "NEW" }).2)

-- ── StatsObservation (SAF-04 / SAF-06) ───────────────────────────────

open FlareOperator.StatsObservation in
def isAct : EmptyMasterVerdict → Bool | .act => true | _ => false
open FlareOperator.StatsObservation in
def isSkip : EmptyMasterVerdict → Bool | .skip _ => true | _ => false

open FlareOperator.StatsObservation in
def checkStatsObservation (ctx : Ctx) : IO Unit := do
  -- parse
  check ctx "a well-formed curr_items line parses to known"
    (parseCurrItems "STAT curr_items 42\r\nEND" == Items.known 42)
  check ctx "a blank reply (dropped/reset connection) is unknown, not known 0"
    (parseCurrItems "" == Items.unknown)
  check ctx "a reply that omits curr_items is unknown"
    (parseCurrItems "STAT cmd_get 5\r\nEND" == Items.unknown)
  check ctx "a non-numeric curr_items is unknown"
    (parseCurrItems "STAT curr_items nan" == Items.unknown)
  check ctx "a genuine zero is known 0, distinct from unknown"
    (parseCurrItems "STAT curr_items 0" == Items.known 0 && Items.known 0 != Items.unknown)
  -- verdict
  check ctx "known-0 master with a known data-bearing slave → act"
    (isAct (emptyMasterVerdict (Items.known 0) (Items.known 15)))
  check ctx "a nonzero master is never empty"
    (isSkip (emptyMasterVerdict (Items.known 3) (Items.known 15)))
  check ctx "an UNKNOWN master is never treated as empty (the SAF-04 defect)"
    (isSkip (emptyMasterVerdict Items.unknown (Items.known 15)))
  check ctx "a known-0 master with an UNKNOWN slave does not delete (no confirmed successor)"
    (isSkip (emptyMasterVerdict (Items.known 0) Items.unknown))
  check ctx "both empty → skip (nothing to hand over)"
    (isSkip (emptyMasterVerdict (Items.known 0) (Items.known 0)))
  -- successor revalidation over the live map
  let mk := masterKey
  let sk := slaveKey
  check ctx "successor still valid when it is a data-bearing Active slave in the master's partition"
    (successorStillValid state mk sk [sk])
  check ctx "successor INVALID when it is not in the data-bearing set (a resync just demoted its data)"
    (successorStillValid state mk sk [] == false)
  let demotedState : FlareClusterState :=
    { state with nodeMap := [(mk, node .Master .Active 0 "n0.svc"), (sk, node .Proxy .Active (-1) "n1.svc")] }
  check ctx "successor INVALID when it was demoted to Proxy in the same tick"
    (successorStillValid demotedState mk sk [sk] == false)
  let noMaster : FlareClusterState :=
    { state with nodeMap := [(mk, node .Slave .Active 0 "n0.svc"), (sk, node .Slave .Active 0 "n1.svc")] }
  check ctx "successor INVALID when the target is no longer an Active master (leadership lost)"
    (successorStillValid noMaster mk sk [sk] == false)
  -- 4a52e0d empty-source: a slave under replica repair missed the master's
  -- writes (deletes dropped towards it); it is no comparand / successor
  let threeState : FlareClusterState :=
    { state with nodeMap := [(mk, node .Master .Active 0 "n0.svc"), (sk, node .Slave .Active 0 "n1.svc"),
                             ("n2:12121", node .Slave .Active 0 "n2.svc")] }
  check ctx "self-heal comparand: a slave with a replica repair pending is skipped; another clean slave is taken; none when all are under repair"
    ((selfHealComparand state 0 (some [])).map (·.1) == some sk
      && (selfHealComparand state 0 (some [sk])).isNone
      && (selfHealComparand threeState 0 (some [sk])).map (·.1) == some "n2:12121"
      && (selfHealComparand threeState 1 (some [])).isNone)
  check ctx "self-heal comparand (review of 7738d8f): an unavailable repair ledger gives no comparand, with or without a repair it might hold (fail closed)"
    ((selfHealComparand state 0 none).isNone && (selfHealComparand threeState 0 none).isNone)
  check ctx "self-heal successor gate (review of 698d77b): unavailable ledger → not clean; its own repair → not clean; another replica's repair → clean (a clean comparand exists); no repairs → clean"
    (successorRepairClean none sk == false
      && successorRepairClean (some [sk]) sk == false
      && successorRepairClean (some ["n2:12121"]) sk == true
      && (selfHealComparand threeState 0 (some ["n2:12121"])).map (·.1) == some sk
      && successorRepairClean (some []) sk == true)

def okB : Except String Unit → Bool | .ok _ => true | .error _ => false

open FlareOperator.StatsObservation in
def checkDeleteGate (ctx : Ctx) : IO Unit := do
  let ok := EmptyMasterVerdict.act
  check ctx "delete gate: fresh verdict act, successor valid, UID stable, lease held → delete"
    (okB (deleteGate ok true true true true))
  check ctx "delete gate: operator LOST THE LEASE → refuse (item 5)"
    (okB (deleteGate ok true true true false) == false)
  check ctx "delete gate: target pod UID changed across the observation (replaced) → refuse"
    (okB (deleteGate ok true true false true) == false)
  check ctx "delete gate: successor invalid on the post-read map → refuse"
    (okB (deleteGate ok false true true true) == false)
  check ctx "delete gate: fresh verdict is skip → refuse regardless of the rest"
    (okB (deleteGate (.skip "unknown") true true true true) == false)
  check ctx "delete gate: refusal reasons name the failing check"
    (match deleteGate ok true true true false with | .error r => (r.splitOn "lease").length > 1 | .ok _ => false)


-- ===========================================================================
-- SAF-10c: FollowEvidence — purpose-specific eligibility, Unknown handling,
-- failover ranking; and the FSM-side shaping / read withholding.
-- ===========================================================================

def fb : FollowEvidence.Bounds := {}   -- fresh 5 s, read lag 1000, promotion lag 100
def fm : FollowEvidence.MasterReading := { complete := true, epoch := some "2:abc", head := some 1000 }
def fmUnreadable : FollowEvidence.MasterReading := {}
def fmNoEpoch : FollowEvidence.MasterReading := { complete := true, head := some 1000 }

/-- A follower reading: `st` state, `applied` position, `seenAgo` seconds
    since the master's position was observed (node clock 1000). -/
def fr (st : String) (applied : Nat) (seenAgo : Nat := 0) (ep : String := "2:abc")
    : FollowEvidence.Reading :=
  { complete := true, enabled := some true, state := some st, sourceEpoch := some ep,
    appliedLsn := some applied, sourceLsn := some 1000, sourceObservedAt := some (1000 - seenAgo),
    lastProgressAt := some 1000, nodeTime := some 1000 }
def frOff : FollowEvidence.Reading := { complete := true, enabled := some false, state := some "idle" }
def frCut : FollowEvidence.Reading := {}
def frNoState : FollowEvidence.Reading := { complete := true, enabled := some true }

def judgeR (r : FollowEvidence.Reading) (m : FollowEvidence.MasterReading := fm) :=
  FollowEvidence.judge .read fb r m
def judgeP (r : FollowEvidence.Reading) (m : FollowEvidence.MasterReading := fm) :=
  FollowEvidence.judge .promote fb r m
def hasWord (v : FollowEvidence.Verdict) (w : String) : Bool := (v.reason.splitOn w).length > 1

def checkFollowJudge (ctx : Ctx) : IO Unit := do
  check ctx "an unreadable reply is Unknown for reads and promotion (never healthy, never unfit)"
    ((judgeR frCut).isUnknown && (judgeP frCut).isUnknown
      && FollowEvidence.unfitReason frCut (some "2:abc") == none)
  check ctx "a complete reply with the mode off is not-in-mode: this module has no say"
    (match judgeR frOff, judgeP frOff with | .notInMode _, .notInMode _ => true | _, _ => false)
  check ctx "a complete reply in the mode without a state is Unknown"
    ((judgeR frNoState).isUnknown)
  check ctx "following, same epoch, fresh, caught up: eligible for reads and promotion"
    ((judgeR (fr "following" 1000)).isEligible && (judgeP (fr "following" 1000)).isEligible)
  check ctx "disconnected is ineligible (not unfit): resuming is the follower's job, but nothing is proven"
    (!(judgeR (fr "disconnected" 1000)).isEligible && !(judgeR (fr "disconnected" 1000)).isUnknown
      && FollowEvidence.unfitReason (fr "disconnected" 1000) (some "2:abc") == none)
  check ctx "following another epoch is ineligible AND unfit (a copy of another history)"
    (hasWord (judgeR (fr "following" 1000 0 "1:old")) "another history"
      && (FollowEvidence.unfitReason (fr "following" 1000 0 "1:old") (some "2:abc")).isSome)
  check ctx "a stale observation (6 s > 5 s) is ineligible; 5 s is still fresh"
    (hasWord (judgeR (fr "following" 1000 6)) "stale" && (judgeR (fr "following" 1000 5)).isEligible)
  check ctx "clock rollback cannot turn an old observation into fresh evidence"
    ((judgeR { fr "following" 1000 with sourceObservedAt := some 1001 }).isUnknown)
  check ctx "lag 500: within the read bound (1000) but over the promotion bound (100)"
    ((judgeR (fr "following" 500)).isEligible && hasWord (judgeP (fr "following" 500)) "bound")
  check ctx "lag exactly at the promotion bound is eligible"
    ((judgeP (fr "following" 900)).isEligible)
  check ctx "an applied position AHEAD of the master's head is ineligible (another sequence space)"
    (hasWord (judgeR (fr "following" 1100)) "ahead")
  check ctx "an unreadable master, or a master without a source epoch, makes the verdict Unknown"
    ((judgeR (fr "following" 1000) fmUnreadable).isUnknown && (judgeR (fr "following" 1000) fmNoEpoch).isUnknown)
  check ctx "needs_rebuild, initial_sync and idle are unfit; following the master's epoch is not"
    ((FollowEvidence.unfitReason (fr "needs_rebuild" 1000) (some "2:abc")).isSome
      && (FollowEvidence.unfitReason (fr "initial_sync" 1000) (some "2:abc")).isSome
      && (FollowEvidence.unfitReason (fr "idle" 1000) (some "2:abc")).isSome
      && FollowEvidence.unfitReason (fr "following" 1000) (some "2:abc") == none)
  check ctx "survival uses the promotion bound"
    ((FollowEvidence.judge .survive fb (fr "following" 900) fm).isEligible
      && !(FollowEvidence.judge .survive fb (fr "following" 500) fm).isEligible)

def cNodes : List (String × Int × Option FollowEvidence.Reading) :=
  [("a", 0, some (fr "following" 900)), ("b", 0, some (fr "following" 1000)),
   ("c", 0, some (fr "disconnected" 1000)), ("d", 0, some (fr "needs_rebuild" 1000)),
   ("e", 0, some frOff), ("f", 0, some frCut), ("g", 0, none)]

def cls1 := FollowEvidence.classify fb [] cNodes [(0, fm)]

def checkFollowClassify (ctx : Ctx) : IO Unit := do
  check ctx "ranked = proven-current followers, highest applied position first"
    (cls1.1.ranked == ["b", "a"])
  check ctx "disconnected and never-observed nodes are unproven; only needs_rebuild is unfit"
    (cls1.1.unproven == ["c", "f", "g"] && cls1.1.unfit == ["d"]
      && cls1.1.readWithheld == ["c", "d", "f", "g"])
  check ctx "operator cold start withholds unknown replicas but preserves explicit non-WAL policy"
    (!cls1.1.readWithheld.contains "e" && cls1.1.readWithheld.contains "f"
      && cls1.1.readWithheld.contains "g" && cls1.1.unproven.contains "f")
  let recovered := FollowEvidence.classify fb cls1.2.1
    [("f", 0, some (fr "following" 1000)), ("g", 0, some frOff)] [(0, fm)]
  check ctx "fresh catch-up or confirmed non-WAL mode restores eligibility after cold-start withholding"
    (recovered.1.readWithheld == [] && recovered.1.ranked == ["f"])
  let cutAgain := FollowEvidence.classify fb recovered.2.1
    [("f", 0, some frCut), ("g", 0, none)] [(0, fm)]
  check ctx "a recovered WAL follower is withheld on the next stats failure without marking its copy unfit"
    (cutAgain.1.readWithheld == ["f"] && cutAgain.1.unfit == [])
  check ctx "the mode memory records what was readable: a-d in the mode, e out, f and g unchanged"
    (cls1.2.1.lookup "a" == some true && cls1.2.1.lookup "d" == some true
      && cls1.2.1.lookup "e" == some false && cls1.2.1.lookup "f" == none && cls1.2.1.lookup "g" == none)
  let cls2 := FollowEvidence.classify fb [("f", true), ("g", true)] cNodes [(0, fm)]
  check ctx "a node remembered in the mode that is unreadable or not probed is Unknown: unproven and withheld, never unfit"
    (cls2.1.unproven.contains "f" && cls2.1.unproven.contains "g"
      && cls2.1.readWithheld.contains "f" && cls2.1.readWithheld.contains "g"
      && !cls2.1.unfit.contains "f" && !cls2.1.unfit.contains "g")
  let cls3 := FollowEvidence.classify fb [] cNodes []
  check ctx "without a master reading nothing is proven: no ranked, following nodes unproven and withheld"
    (cls3.1.ranked == [] && cls3.1.unproven.contains "a" && cls3.1.readWithheld.contains "a"
      && cls3.1.unfit == ["d"])
  -- SAF-08: a reply from a different flared process than last pass is Unknown.
  let withBoot := fun (r : FollowEvidence.Reading) (b : Nat) => { r with bootId := some b }
  let (m1, boots1) := FollowEvidence.markProcessChanges []
    [("b", 0, some (withBoot (fr "following" 1000) 7))]
  check ctx "SAF-08: a node seen for the first time is not marked (an operator restart does not withhold everyone)"
    (m1.all (fun (_, _, r?) => !((r?.map (·.processChanged)).getD false)) && boots1 == [("b", 7)])
  let (m2, boots2) := FollowEvidence.markProcessChanges boots1
    [("b", 0, some (withBoot (fr "following" 1000) 8))]
  let c2 := FollowEvidence.classify fb [("b", true)] m2 [(0, fm)]
  check ctx "SAF-08: a changed boot id makes an otherwise eligible follower Unknown: withheld and not promotable"
    (c2.1.readWithheld == ["b"] && c2.1.unproven == ["b"] && c2.1.ranked == [] && c2.1.unfit == [])
  let (m3, _) := FollowEvidence.markProcessChanges boots2
    [("b", 0, some (withBoot (fr "following" 1000) 8))]
  let c3 := FollowEvidence.classify fb [("b", true)] m3 [(0, fm)]
  check ctx "SAF-08: the second consistent reading of the new process restores eligibility"
    (c3.1.readWithheld == [] && c3.1.ranked == ["b"])
  let (_, boots4) := FollowEvidence.markProcessChanges [("b", 8), ("z", 3)]
    [("b", 0, none)]
  check ctx "SAF-08: an unprobed node keeps its last boot id; a node no longer listed is forgotten"
    (boots4 == [("b", 8)])
  let (m5, _) := FollowEvidence.markProcessChanges [("e", 1)] [("e", 0, some (withBoot frOff 2))]
  check ctx "SAF-08: a process change of a node out of the mode keeps the legacy policy"
    (!(FollowEvidence.classify fb [("e", false)] m5 [(0, fm)]).1.readWithheld.contains "e")
  let farBehind : FollowEvidence.Reading := { fr "disconnected" 1000 with sourceLsn := some 500000, appliedLsn := some 1000 }
  check ctx "failover bound: a follower more backlog than the bound behind is unfit (no failover promotion)"
    ((FollowEvidence.unfitReason farBehind (some "2:abc") 100000).isSome
      && (FollowEvidence.unfitReason farBehind (some "2:abc") 0).isNone)
  let nearBehind : FollowEvidence.Reading := { fr "disconnected" 1000 with sourceLsn := some 50000, appliedLsn := some 1000 }
  check ctx "failover bound: a follower within the bound stays a last-resort candidate (unproven, not unfit)"
    ((FollowEvidence.unfitReason nearBehind (some "2:abc") 100000).isNone)
  let clsFar := FollowEvidence.classify { fb with failoverMaxLag := 100000 } [("b", true)] [("b", 0, some farBehind)] [(0, fm)]
  check ctx "failover bound: classify lists the far-behind follower as unfit"
    (clsFar.1.unfit == ["b"] && clsFar.1.ranked == [])
  check ctx "probe policy: in the mode every tick; out of the mode every interval; never read: now"
    (FollowEvidence.shouldProbe [("x", true)] "x" 7 30 && !FollowEvidence.shouldProbe [("x", false)] "x" 7 30
      && FollowEvidence.shouldProbe [("x", false)] "x" 60 30 && FollowEvidence.shouldProbe [] "x" 7 30)
  let (changed, now) := FollowEvidence.changedSummaries [("a", (cls1.2.2.head?.map (·.summary)).getD "")] cls1.2.2
  check ctx "only changed judgements are reported; the summaries are carried forward"
    (!(changed.map Prod.fst).contains "a" && (changed.map Prod.fst).contains "b" && now.length == cls1.2.2.length)

def s3 : FlareClusterState :=
  ({ nodeMap := [("m", node .Master .Active 0 "m"), ("s1", node .Slave .Active 0 "s1"),
                 ("s2", node .Slave .Active 0 "s2"), ("s3", node .Slave .Active 0 "s3"),
                 ("dn", node .Slave .Down 0 "dn")],
     nodeMapVersion := 1 } : FlareClusterState).rebuildPartitionMap

def slavesOf (s : FlareClusterState) : List String :=
  ((s.partitionMap.find? (·.1 == 0)).map (·.2.slaves)).getD []

def checkFollowShaping (ctx : Ctx) : IO Unit := do
  let shaped := K8sReconciler.shapePromotionCandidates ["s2"] ["s3"] [] s3
  check ctx "shaping: excluded removed, ranked first, the rest in map order; nodeMap untouched"
    (slavesOf shaped == ["s3", "s1", "dn"] && shaped.nodeMap == s3.nodeMap)
  check ctx "shaping: unproven go last; empty lists are the identity"
    (slavesOf (K8sReconciler.shapePromotionCandidates [] [] ["s1"] s3) == ["s2", "s3", "dn", "s1"]
      && (K8sReconciler.shapePromotionCandidates [] [] [] s3).partitionMap == s3.partitionMap)
  check ctx "the successor search sees the shaped order (proven follower first)"
    ((shaped.partitionMap.find? (·.1 == 0)).bind (fun (_, p) => K8sReconciler.findActiveSuccessor shaped p 0) == some "s3")
  check ctx "drain shaping (unfit ++ unproven excluded) can leave NO successor: the guard then keeps the master"
    (slavesOf (K8sReconciler.shapePromotionCandidates ["s1", "s2", "s3", "dn"] [] [] s3) == [])
  let held := K8sReconciler.withholdReads ["s1", "m", "dn"] s3.nodeMap
  check ctx "withholding: a listed Slave gets balance 0; master, Down corpse and unlisted slaves untouched; keys preserved"
    ((held.lookup "s1").map (·.balance) == some 0 && (held.lookup "m").map (·.balance) == some 100
      && (held.lookup "dn") == s3.nodeMap.lookup "dn" && (held.lookup "s2").map (·.balance) == some 100
      && held.map Prod.fst == s3.nodeMap.map Prod.fst)
  check ctx "the masterless refill skips an excluded (unfit) Active slave"
    (let noMaster : FlareClusterState := { s3 with nodeMap := s3.nodeMap.filter (·.1 != "m") }
     let refilled := K8sReconciler.promoteMasterlessPartition noMaster 0 ["s1", "s2", "s3"] [] [] ["s1"]
     (refilled.nodeMap.find? (fun kv => kv.2.role == FlareRole.Master)).map (·.1) == some "s2")
  check ctx "the masterless refill passes over a BLOCKED (not promotable) Active slave and seats the next one (blocked is a hard exclusion, unlike unfit)"
    (let noMaster : FlareClusterState := { s3 with nodeMap := s3.nodeMap.filter (·.1 != "m") }
     let refilled := K8sReconciler.promoteMasterlessPartition noMaster 0 ["s1", "s2", "s3"] [] [] [] false [] ["s1"]
     (refilled.nodeMap.find? (fun kv => kv.2.role == FlareRole.Master)).map (·.1) == some "s2")
  check ctx "classify reports a follower that declared needs_rebuild, with flared's reason"
    (let r := { fr "needs_rebuild" 1000 with lastReason := some "epoch_mismatch" }
     (FollowEvidence.classify fb [] [("d", 0, some r)] [(0, fm)]).1.needsRebuild == [("d", "epoch_mismatch")])
  check ctx "requestRebuild adds one un-owned, resolved request per node and is idempotent; plan then demotes it"
    (let (l1, a1) := requestRebuild empty masterKey slaveKey
     let (l2, a2) := requestRebuild l1 masterKey slaveKey
     a1 && !a2 && l2.entries.length == 1
       && (l1.entries.head?.map (fun e => e.nodeKey == some slaveKey && !e.owned && e.drops == 0)) == some true
       && ((plan l1 true "").2.map Prod.fst) == [slaveKey])
  check ctx "requestRebuild adds nothing for a node that already has an (owned) entry"
    (let owned := holdOwned (resolve (request empty masterKey slaveKey 1) state).1 slaveKey (some 5) (some ownEp)
     !(requestRebuild owned masterKey slaveKey).2)
  -- The two routes to a rebuild request RACE (design §5.4): a drop counted
  -- for the node (refused forwards after an epoch change) and the
  -- follower's own needs_rebuild. In either order there is exactly one
  -- entry, un-owned, resolved to the node, demoted once by plan.
  check ctx "race: drop request first, then the follower's declaration → one entry, drops kept, one demotion"
    (let l1 := (resolve (request empty masterKey slaveKey 2) state).1
     let (l2, added) := requestRebuild l1 masterKey slaveKey
     !added && l2.entries.length == 1 && (l2.entries.head?.map (·.drops)) == some 2
       && ((plan l2 true "").2.map Prod.fst) == [slaveKey])
  check ctx "race: the follower's declaration first, then a drop → one entry with the drops added, one demotion"
    (let (l1, added) := requestRebuild empty masterKey slaveKey
     let l2 := (resolve (request l1 masterKey slaveKey 3) state).1
     added && l2.entries.length == 1 && (l2.entries.head?.map (·.drops)) == some 3
       && (l2.entries.head?.map (·.owned)) == some false
       && ((plan l2 true "").2.map Prod.fst) == [slaveKey])
  check ctx "race: a drop on an OWNED entry and the follower's declaration in the same pass → hand-over, single un-owned request"
    (let owned := holdOwned (resolve (request empty masterKey slaveKey 1) state).1 slaveKey (some 5) (some ownEp)
     let (afterAdv, steps) := advanceOwnedAll owned [(slaveKey, rebuild)]
     let (l2, added) := requestRebuild afterAdv masterKey slaveKey
     steps.map (·.2) == [.handedOver] && !added && l2.entries.length == 1
       && (l2.entries.head?.map (·.owned)) == some false
       && ((plan l2 true "").2.map Prod.fst) == [slaveKey])
  check ctx "deleteGate: an unproven surviving follower refuses the delete"
    (match StatsObservation.deleteGate .act true false true true with
     | .error r => (r.splitOn "continuous-replication").length > 1
     | .ok _ => false)

end FlareOperator.UnitTests

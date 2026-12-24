/-
  UnitTestsCopyRetention.lean — rebuild concurrency, history continuation, redundant copy, stale R3 refill, dead master promote: a part of the checks of UnitTests.lean,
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
import FlareOperatorTests.UnitTestsActivation

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

-- ─── copy retention §10: rebuild concurrency ──────────────────────────────

open FlareOperator.RebuildConcurrency in
def checkRebuildConcurrency (ctx : Ctx) : IO Unit := do
  let st := fun (l : List (String × FlareNode)) => ({ nodeMap := l } : FlareClusterState).rebuildPartitionMap
  let m0 := ("m0", holdNode .Master .Active 0 "m0")
  let m1 := ("m1", holdNode .Master .Active 1 "m1")
  let before := st [m0, m1, ("a", holdNode .Proxy .Active (-1) "a"), ("b", holdNode .Proxy .Active (-1) "b"),
    ("c", holdNode .Proxy .Active (-1) "c")]
  -- the pass assigns three proxies as rebuilding slaves at once
  let after := st [m0, m1, ("a", holdNode .Slave .Prepare 0 "a"), ("b", holdNode .Slave .Prepare 0 "b"),
    ("c", holdNode .Slave .Prepare 1 "c")]
  let d := gate before after 1 1
  check ctx "rebuild concurrency: one new rebuild is admitted, the others stay Proxy (cluster limit 1)"
    (d.held.map Prod.fst == ["b", "c"]
      && ((d.state.lookupNode "a").map (·.role)) == some FlareRole.Slave
      && ((d.state.lookupNode "b").map (·.role)) == some FlareRole.Proxy
      && ((d.state.lookupNode "c").map (·.role)) == some FlareRole.Proxy
      && ((d.state.lookupPartition 0).map (·.slaves)) == some ["a"])
  let d2 := gate before after 1 2
  check ctx "rebuild concurrency: per partition 1 — a second rebuild in the same partition is held, another partition's is admitted"
    (d2.held.map Prod.fst == ["b"] && ((d2.state.lookupNode "c").map (·.role)) == some FlareRole.Slave)
  let busy := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Proxy .Active (-1) "a")]
  let busyAfter := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Slave .Prepare 0 "a")]
  check ctx "rebuild concurrency: a rebuild already in the map counts (also after an operator restart: the map is persisted)"
    ((gate busy busyAfter 1 1).held.map Prod.fst == ["a"])
  let idle := st [m0, m1, ("a", holdNode .Proxy .Active (-1) "a")]
  let idleAfter := st [m0, m1, ("a", holdNode .Slave .Prepare 0 "a")]
  check ctx "rebuild concurrency: a node reporting a running reconstruction in its stats counts as well"
    ((gate idle idleAfter 1 1 ["y"]).held.map Prod.fst == ["a"] && (gate idle idleAfter 1 1).held.isEmpty)
  -- 41278035134: a proxy whose OWN reconstruction still reports running is
  -- not held by itself; another node's running rebuild still holds it
  check ctx "rebuild concurrency: a node's own running reconstruction does not hold its own new assignment (another node's does)"
    ((gate idle idleAfter 1 1 ["a"]).held.isEmpty
      && ((gate idle idleAfter 1 1 ["a"]).state.lookupNode "a").map (·.role) == some FlareRole.Slave
      && (gate idle idleAfter 1 1 ["a", "y"]).held.map Prod.fst == ["a"])
  -- R7 (review 2026-10-08): a member the MAP has Active but whose stats
  -- report a running reconstruction counts — for the cluster and for its
  -- partition — and stops new assignments and resumes
  let actBefore := st [m0, m1, ("z", holdNode .Slave .Active 1 "z"), ("a", holdNode .Proxy .Active (-1) "a")]
  let actAfter := st [m0, m1, ("z", holdNode .Slave .Active 1 "z"), ("a", holdNode .Slave .Prepare 0 "a")]
  let samePartAfter := st [m0, m1, ("z", holdNode .Slave .Active 1 "z"), ("a", holdNode .Slave .Prepare 1 "a")]
  check ctx "rebuild concurrency (R7): a map=Active member running a reconstruction holds another partition's new assignment (cluster limit 1)"
    ((gate actBefore actAfter 1 1 ["z"]).held.map Prod.fst == ["a"] && (gate actBefore actAfter 1 1).held.isEmpty)
  check ctx "rebuild concurrency (R7): ... and its own partition's new assignment even with room in the cluster (partition limit 1)"
    ((gate actBefore samePartAfter 1 2 ["z"]).held.map Prod.fst == ["a"] && (gate actBefore samePartAfter 1 2).held.isEmpty)
  let parkState := st [m0, m1, ("x", holdNode .Slave .Prepare 0 "x"), ("z", holdNode .Slave .Active 1 "z")]
  check ctx "rebuild concurrency (R7): a parked rebuild is NOT resumed while a map=Active member runs a reconstruction"
    (resumeCandidate parkState 1 1 ["x"] ["z"] == none && resumeCandidate parkState 1 1 ["x"] [] == some "x")
  -- round 2: contradictory observations — a FRESH running / unknown reading
  -- wins over an older parked one; a fresh parked-idle reading frees the slot
  let rep := fun (body : String) => some (body ++ "END\r\n")
  check ctx "rebuild concurrency (review round 3): parked=1 with in_flight / snapshot_serving MISSING is unknown (not parked-idle) — the reviewer's reply"
    (obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT reconstruction_current_state running\r\n") == .unknown
      && obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT rebuild_in_flight 0\r\nSTAT reconstruction_current_state running\r\n") == .unknown)
  check ctx "rebuild concurrency (review round 3): parked=1 with in_flight / serving INVALID is unknown; an explicit 0 for both is parked-idle"
    (obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT rebuild_in_flight x\r\nSTAT rocksdb_snapshot_serving 0\r\n") == .unknown
      && obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_snapshot_serving 2\r\n") == .unknown
      && obsOfReply (some true) (rep "STAT rebuild_parked yes\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_snapshot_serving 0\r\n") == .unknown
      && obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_snapshot_serving 0\r\nSTAT reconstruction_current_state running\r\n") == .parkedIdle)
  check ctx "rebuild concurrency (review round 3): running / in flight / idle; an invalid reconstruction state is unknown; absent only when confirmed; no reply or no END is unknown"
    (obsOfReply (some true) (rep "STAT reconstruction_current_state running\r\n") == .running
      && obsOfReply (some true) (rep "STAT rebuild_parked 1\r\nSTAT rebuild_in_flight 1\r\n") == .running
      && obsOfReply (some true) (rep "STAT rebuild_in_flight 1\r\n") == .running
      && obsOfReply (some true) (rep "STAT reconstruction_current_state succeeded\r\nSTAT rebuild_parked 0\r\n") == .idle
      && obsOfReply (some true) (rep "STAT reconstruction_current_state walking\r\n") == .unknown
      && obsOfReply (some false) none == .absent
      && obsOfReply none none == .unknown
      && obsOfReply (some true) none == .unknown
      && obsOfReply (some true) (some "STAT rebuild_parked 0\r\n") == .unknown)
  check ctx "rebuild concurrency (round 2): an older parked key re-read as running or unknown is NOT subtracted; one re-read as parked-idle is; one not re-read keeps its standing"
    (reconcile ["x", "y", "w"] [("x", .running), ("y", .unknown), ("v", .parkedIdle)] == (["x", "y"], ["w", "v"]))
  let pBefore := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Proxy .Active (-1) "a")]
  let pAfter := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Slave .Prepare 0 "a")]
  check ctx "rebuild concurrency (round 2): a key both parked (stale) and running (fresh) holds the cluster slot; it is not resumed"
    ((gate pBefore pAfter 1 1 ["x"] ["x"]).held.map Prod.fst == ["a"]
      && (gate pBefore pAfter 1 1 [] ["x"]).held.isEmpty
      && resumeCandidate pBefore 1 1 ["x"] ["x"] == none)
  -- not gated: a rejoining member (Slave before) and a master reconstruction
  let rejoinBefore := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("r", holdNode .Slave .Down 0 "r")]
  let rejoinAfter := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("r", holdNode .Slave .Prepare 0 "r")]
  check ctx "rebuild concurrency: a rejoining Slave is never turned back into a Proxy (it may hold the only data)"
    ((gate rejoinBefore rejoinAfter 1 1).held.isEmpty)
  let mBefore := st [("p", holdNode .Proxy .Active (-1) "p"), ("x", holdNode .Slave .Prepare 1 "x"), m1]
  let mAfter := st [("p", holdNode .Master .Prepare 0 "p"), ("x", holdNode .Slave .Prepare 1 "x"), m1]
  check ctx "rebuild concurrency: a master reconstruction is not gated (the partition needs a master)"
    ((gate mBefore mAfter 1 1).held.isEmpty)
  -- a parked rebuild with nothing in flight gives back its cluster slot AND
  -- its partition's slot (a dev cluster, 2026-11-05: a replica parked on no_space
  -- with its old copy held the partition's slot against an empty replica)
  let parkedBefore := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Proxy .Active (-1) "a"),
    ("b", holdNode .Proxy .Active (-1) "b")]
  let parkedAfter := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Slave .Prepare 0 "a"),
    ("b", holdNode .Slave .Prepare 1 "b")]
  check ctx "rebuild concurrency: a parked idle rebuild frees the cluster slot (a in P0 admitted; b waits for the cluster limit, not for x)"
    ((gate parkedBefore parkedAfter 1 1 [] ["x"]).held == [("b", "the cluster already has 1 running rebuild(s) (limit 1)")]
      && (gate parkedBefore parkedAfter 1 1).held.map Prod.fst == ["a", "b"])
  let sameBefore := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("b", holdNode .Proxy .Active (-1) "b")]
  let sameAfter := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("b", holdNode .Slave .Prepare 1 "b")]
  check ctx "rebuild concurrency: a parked idle rebuild frees its PARTITION's slot (b in P1 admitted beside parked x); a running x still holds it"
    ((gate sameBefore sameAfter 1 1 [] ["x"]).held.isEmpty
      && ((gate sameBefore sameAfter 1 1 [] ["x"]).state.lookupNode "b").map (·.role) == some FlareRole.Slave
      && (gate sameBefore sameAfter 1 1).held.map Prod.fst == ["b"]
      && (gate sameBefore sameAfter 1 1 ["x"] ["x"]).held.map Prod.fst == ["b"])
  let twoParked := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("b", holdNode .Slave .Prepare 1 "b")]
  check ctx "rebuild concurrency: of two parked rebuilds in one partition one is resumed (the other parked one holds no slot); none while one of them runs"
    (resumeCandidate twoParked 1 1 ["x", "b"] == some "x"
      && resumeCandidate twoParked 1 1 ["x"] == none
      && resumeCandidate twoParked 1 1 ["x", "b"] ["b"] == none)
  let resumeState := st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x"), ("a", holdNode .Slave .Prepare 0 "a")]
  check ctx "rebuild concurrency: a parked rebuild is resumed only when no other rebuild runs (it takes its slot again)"
    (resumeCandidate resumeState 1 1 ["x"] == none
      && resumeCandidate resumeState 1 1 ["x", "a"] == some "x"
      && resumeCandidate (st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x")]) 1 1 ["x"] == some "x"
      && resumeCandidate (st [m0, m1, ("x", holdNode .Slave .Prepare 1 "x")]) 1 1 ["x"] ["y"] == none)

-- ─── history continuation across an ordered handover (A3) ──────────────

open FlareOperator.HistoryContinuation in
def checkHistoryContinuation (ctx : Ctx) : IO Unit := do
  let src : SourceObs := { latestSeq := some 100, epoch := some "7:e", masterId := some "M", boot := some 1 }
  let ok : ReplicaObs := {
    key := "r1", bindingAtStart := some "u/1/c", bindingNow := some "u/1/c", cursor := some 100,
    followState := some "following", epoch := some "7:e", masterId := some "M", inFlightFromOld := some 0,
    activeSlave := true, ready := true, r3Eligible := true }
  check ctx "history continuation: a replica whose follow cursor is the old master's last sequence (same epoch, master_id, binding, nothing in flight) is prepared"
    (excluded src (some 100) (some 100) ok == none)
  check ctx "history continuation: a cursor behind or ahead of L, or unreadable, excludes it"
    ((excluded src (some 100) (some 100) { ok with cursor := some 99 }).isSome
      && (excluded src (some 100) (some 100) { ok with cursor := some 101 }).isSome
      && (excluded src (some 100) (some 100) { ok with cursor := none }).isSome)
  check ctx "history continuation: L moved between the readings (or unreadable) excludes every replica"
    ((excluded src (some 99) (some 100) ok).isSome && (excluded src (some 100) none ok).isSome
      && (excluded { src with latestSeq := some 101 } (some 100) (some 100) ok).isSome)
  check ctx "history continuation: follow off / disconnected / needs_rebuild excludes it (it rebuilds as before); idle at the barrier with the cursor at L does not"
    ((excluded src (some 100) (some 100) { ok with followState := none }).isSome
      && (excluded src (some 100) (some 100) { ok with followState := some "disconnected" }).isSome
      && (excluded src (some 100) (some 100) { ok with needsRebuild := true }).isSome
      && (excluded src (some 100) (some 100) { ok with followState := some "idle" }).isNone)
  check ctx "history continuation: another epoch or master_id, or the old master's unreadable, excludes it"
    ((excluded src (some 100) (some 100) { ok with epoch := some "6:x" }).isSome
      && (excluded src (some 100) (some 100) { ok with masterId := some "N" }).isSome
      && (excluded { src with epoch := none } (some 100) (some 100) { ok with epoch := none }).isSome)
  check ctx "history continuation: a forward still in flight from the old master (or unreadable) excludes it"
    ((excluded src (some 100) (some 100) { ok with inFlightFromOld := some 1 }).isSome
      && (excluded src (some 100) (some 100) { ok with inFlightFromOld := none }).isSome)
  check ctx "history continuation: another pod/process/copy, not Ready, not Active, not R3, partial, quarantine or a pending repair excludes it"
    ((excluded src (some 100) (some 100) { ok with bindingNow := some "u/2/c" }).isSome
      && (excluded src (some 100) (some 100) { ok with bindingAtStart := none }).isSome
      && (excluded src (some 100) (some 100) { ok with ready := false }).isSome
      && (excluded src (some 100) (some 100) { ok with activeSlave := false }).isSome
      && (excluded src (some 100) (some 100) { ok with r3Eligible := false }).isSome
      && (excluded src (some 100) (some 100) { ok with partialCopy := true }).isSome
      && (excluded src (some 100) (some 100) { ok with quarantined := true }).isSome
      && (excluded src (some 100) (some 100) { ok with repairPending := true }).isSome)
  let (prep, out) := partition src (some 100) (some 100) [ok, { ok with key := "r2", cursor := some 98 }, { ok with key := "r3" }]
  check ctx "history continuation: partition keeps map order and says why the others rebuild"
    (prep == ["r1", "r3"] && out.map Prod.fst == ["r2"])
  check ctx "history continuation: the pin is released only when every prepared replica is past S (an unreadable cursor keeps it)"
    (releaseReady 100 ["r1", "r3"] [("r1", some 101), ("r3", some 105)]
      && !releaseReady 100 ["r1", "r3"] [("r1", some 101), ("r3", some 100)]
      && !releaseReady 100 ["r1", "r3"] [("r1", some 101), ("r3", none)]
      && !releaseReady 100 ["r1", "r3"] [("r1", some 101)]
      && releaseReady 100 [] [])
  check ctx "history continuation: the handover id binds partition, attempt and demote time"
    (handoverId 0 2 1700 == "p0-a2-1700" && handoverId 0 2 1700 != handoverId 0 3 1700)

-- ─── copy retention §7: discard approvals ───────────────────────────────

open FlareOperator.RedundantCopy in
def checkRedundantCopy (ctx : Ctx) : IO Unit := do
  let nd := fun (name : String) (role : FlareRole) (st : FlareState) (part : Int) =>
    ({ serverName := name, serverPort := 12121, role := role, state := st, partition := part } : FlareNode)
  -- partition 0: master m, Active slave s2 (another pod), and s1 whose rebuild is parked
  let st : FlareClusterState :=
    { nodeMap := [("m:1", nd "m" .Master .Active 0), ("s1:1", nd "s1" .Slave .Prepare 0), ("s2:1", nd "s2" .Slave .Active 0)],
      partitionMap := [(0, { master := some "m:1", slaves := ["s1:1", "s2:1"] })], nodeMapVersion := 9 }
  let other : Other :=
    { key := "s2:1", podUid := "U2", active := true, sameHistory := true, repairOpen := false,
      consistent := some 1, quarantined := some 0, dropped := some 0, failed := some 0, followOk := true }
  let f : Facts :=
    { key := "s1:1", podUid := "U1", copyId := "c-1:1", flaredMapVersion := some 9, consistent := some 1, quarantined := some 0,
      others := [other], candidates := [], attempt := some 4, masterOk := true, partitionBusy := false,
      switchUnresolved := some 0, formerMaster := false, ownSameHistory := true }
  let kept := fun (v : Verdict) => match v with | .keep _ => true | _ => false
  -- no word yet: a reason that may pass in seconds (Main sends nothing; flared waits, then goes on)
  let held := fun (v : Verdict) => match v with | .wait _ => true | _ => false
  let stS2Prepare : FlareClusterState := { st with nodeMap := st.nodeMap.map fun (k, n) => if k == "s2:1" then (k, { n with state := .Prepare }) else (k, n) }
  check ctx "redundant copy: the master and an Active same-history slave on another pod → grant, bound to the pod, copy and map version"
    (decide st f == .grant "U1" "c-1:1" 9 4)
  check ctx "redundant copy: only the master is left (no other slave Active in the map) → keep at once; a slave Active in the map whose stats are not gathered yet → wait"
    (kept (decide stS2Prepare f) && kept (decide stS2Prepare { f with others := [] })
      && held (decide st { f with others := [] }) && held (decide st { f with others := [{ other with key := "m:1" }] }))
  check ctx "redundant copy: a masterless partition keeps the copy (it may be the last data)"
    (kept (decide { st with nodeMap := st.nodeMap.map fun (k, n) => if k == "m:1" then (k, { n with role := .Slave }) else (k, n) } f)
      && kept (decide { st with nodeMap := st.nodeMap.map fun (k, n) => if k == "m:1" then (k, { n with state := .Down }) else (k, n) } f))
  check ctx "redundant copy: the other copy has another history, an open repair, a new drop, the same pod UID, an unproven follow, or is not Active → keep"
    (kept (decide st { f with others := [{ other with sameHistory := false }] })
      && kept (decide st { f with others := [{ other with repairOpen := true }] })
      && kept (decide st { f with others := [{ other with dropped := some 1 }] })
      && kept (decide st { f with others := [{ other with failed := some 3 }] })
      && kept (decide st { f with others := [{ other with podUid := "U1" }] })
      && held (decide st { f with others := [{ other with podUid := "" }] })
      && kept (decide st { f with others := [{ other with followOk := false }] })
      && held (decide st { f with others := [{ other with active := false }] })
      && kept (decide { st with nodeMap := st.nodeMap.map fun (k, n) => if k == "s2:1" then (k, { n with state := .Prepare }) else (k, n) } f))
  check ctx "redundant copy: a promotion candidate, the master itself, an Active slave and a node outside the map are kept"
    (kept (decide st { f with candidates := ["s1:1"] })
      && kept (decide st { f with key := "m:1" })
      && kept (decide st { f with key := "s2:1", others := [{ other with key := "s1:1" }] })
      && kept (decide st { f with key := "zz:1" }))
  check ctx "redundant copy: quarantined, inconsistent or unreported copies, an unknown pod UID or copy id, a malformed token → keep"
    (kept (decide st { f with quarantined := some 1 }) && held (decide st { f with quarantined := none })
      && kept (decide st { f with consistent := some 0 }) && held (decide st { f with consistent := none })
      && held (decide st { f with podUid := "" }) && held (decide st { f with copyId := "" })
      && kept (decide st { f with copyId := "c-1:1; rm -rf /" }) && kept (decide st { f with copyId := "a b" }))
  check ctx "redundant copy: flared's map version must equal the operator's (stale, missing → wait: a restarted node's version has not arrived yet, E2E 51318987973)"
    (held (decide st { f with flaredMapVersion := some 8 }) && held (decide st { f with flaredMapVersion := none })
      && decide { st with nodeMapVersion := 10 } { f with flaredMapVersion := some 10 } == .grant "U1" "c-1:1" 10 4)
  check ctx "redundant copy: missing telemetry of the other copy fails closed (its identity / quarantine not reported, the master's dropped / failed counters for it not reported) → keep"
    (held (decide st { f with others := [{ other with consistent := none }] })
      && kept (decide st { f with others := [{ other with consistent := some 0 }] })
      && held (decide st { f with others := [{ other with quarantined := none }] })
      && kept (decide st { f with others := [{ other with quarantined := some 1 }] })
      && held (decide st { f with others := [{ other with dropped := none }] })
      && held (decide st { f with others := [{ other with failed := none }] })
      && held (decide st { f with others := [{ other with dropped := none, failed := none, consistent := none, quarantined := none }] }))
  check ctx "redundant copy: no baseline — drops counted before the operator looked (or before it restarted) still keep the copy; only zero since the master's flared started grants"
    (kept (decide st { f with others := [{ other with dropped := some 27, failed := some 0 }] })
      && kept (decide st { f with others := [{ other with dropped := some 0, failed := some 454 }] })
      && decide st { f with others := [{ other with dropped := some 0, failed := some 0 }] } == .grant "U1" "c-1:1" 9 4)
  check ctx "redundant copy: one clean copy among others grants; a clean copy that is not Active does not"
    (decide st { f with others := [{ other with failed := some 1 }, { other with key := "s2:1" }] } == .grant "U1" "c-1:1" 9 4
      && held (decide st { f with others := [{ other with active := false }] }))
  check ctx "redundant copy: the keep reason names the missing or non-zero evidence"
    (match decide st { f with others := [{ other with failed := none }] } with
     | .wait w => (w.splitOn "stats are not read").length > 1 | _ => false)
  check ctx "redundant copy: the grant carries the attempt flared reported; an unreported attempt keeps the copy"
    (decide st { f with attempt := some 7 } == .grant "U1" "c-1:1" 9 7 && held (decide st { f with attempt := none }))
  check ctx "redundant copy: a master that is not healthy (not Ready, terminating, stats unread) keeps the copy"
    (held (decide st { f with masterOk := false }))
  check ctx "redundant copy: a partition with a handover, promotion, node move or another discard in flight keeps the copy (exclusive per partition)"
    (kept (decide st { f with partitionBusy := true }))
  check ctx "redundant copy: an unresolved copy switch (or one not reported) keeps the copy"
    (kept (decide st { f with switchUnresolved := some 1 }) && held (decide st { f with switchUnresolved := none }))
  check ctx "redundant copy: a former master of the partition is discarded only with the master's history; branched or unknown history (an unplanned switch) is protected"
    (kept (decide st { f with formerMaster := true, ownSameHistory := false })
      && decide st { f with formerMaster := true, ownSameHistory := true } == .grant "U1" "c-1:1" 9 4
      && decide st { f with formerMaster := false, ownSameHistory := false } == .grant "U1" "c-1:1" 9 4)
  check ctx "redundant copy: the only other copy being the master itself or a slave that is not Active (no second copy) keeps the copy"
    (held (decide st { f with others := [{ other with active := false }, { other with key := "m:1" }] })
      && kept (decide stS2Prepare { f with others := [{ other with active := false }, { other with key := "m:1" }] }))
  check ctx "redundant copy: a keep names the guard that failed"
    ((match decide st { f with partitionBusy := true } with | .keep w => (w.splitOn "open").length > 1 | _ => false)
      && (match decide st { f with formerMaster := true, ownSameHistory := false } with | .keep w => (w.splitOn "unplanned").length > 1 | _ => false)
      && (match decide st { f with switchUnresolved := some 1 } with | .keep w => (w.splitOn "unresolved").length > 1 | _ => false))
  -- the early path: a node that was never parked but rebuilds the first time is judged the same way
  check ctx "redundant copy: the early verdict (before the first rebuild) is the same decision as the parked one"
    (decide st f == .grant "U1" "c-1:1" 9 4)
  check ctx "redundant copy: a keep names why (logged only when it changes)"
    (match decide stS2Prepare f with | .keep w => w.length > 0 | _ => false)
  -- a transient reason never ends in a plain resume; a final reason is not held back by one
  check ctx "redundant copy: a final reason (master only, masterless, master itself, candidate, reported bad) keeps at once even while a transient one is also present"
    (kept (decide stS2Prepare { f with flaredMapVersion := some 3, masterOk := false, attempt := none })
      && kept (decide st { f with candidates := ["s1:1"], flaredMapVersion := none })
      && kept (decide st { f with consistent := some 0, flaredMapVersion := some 3 })
      && kept (decide st { f with partitionBusy := true, flaredMapVersion := some 3 })
      && kept (decide st { f with copyId := "a b" }))
  check ctx "redundant copy: each transient reason alone gives wait, never keep or grant; it settles to a grant once read"
    (held (decide st { f with flaredMapVersion := some 8 }) && held (decide st { f with masterOk := false })
      && held (decide st { f with podUid := "" }) && held (decide st { f with copyId := "" })
      && held (decide st { f with attempt := none }) && held (decide st { f with switchUnresolved := none })
      && held (decide st { f with others := [{ other with consistent := none }] })
      && decide st { f with flaredMapVersion := some 9 } == .grant "U1" "c-1:1" 9 4)
  check ctx "redundant copy: the E2E 51318987973 case — a restarted node (Prepare) whose map version is behind, the master and another slave healthy → wait, then grant when the version arrives"
    (held (decide { st with nodeMapVersion := 10 } f) && decide { st with nodeMapVersion := 10 } { f with flaredMapVersion := some 10 } == .grant "U1" "c-1:1" 10 4)

open FlareOperator.CopyDiscardApproval in
def checkCopyDiscardApproval (ctx : Ctx) : IO Unit := do
  let a : Approval := {
    name := "a1"
    clusterUID := "C"
    podUID := "P1"
    copyId := "u:2"
    requestId := "r1"
    operation := "discard-retained"
    expiresAt := "2026-10-08T00:00:00Z" }
  let pods := fun (u : String) => if u == "P1" then some "nodes-1" else none
  let now := "2026-10-07T12:00:00Z"
  check ctx "approval: a valid approval for this cluster's pod is sent to that pod"
    (CopyDiscardApproval.decide a "C" now pods == .send "nodes-1")
  check ctx "approval: another cluster's approval is left alone; a decided one is not sent again"
    (CopyDiscardApproval.decide a "OTHER" now pods == .skip && CopyDiscardApproval.decide { a with phase := "Applied" } "C" now pods == .skip
      && CopyDiscardApproval.decide { a with phase := "Unknown" } "C" now pods == .skip)
  check ctx "approval: expired, unknown operation, malformed tokens and a replaced pod are not sent"
    (CopyDiscardApproval.decide { a with expiresAt := "2026-10-07T11:59:59Z" } "C" now pods == .expire
      && (match CopyDiscardApproval.decide { a with operation := "legacy-in-place" } "C" now pods with | .refuse _ => true | _ => false)
      && (match CopyDiscardApproval.decide { a with copyId := "u:2; rm -rf /" } "C" now pods with | .refuse _ => true | _ => false)
      && (match CopyDiscardApproval.decide { a with podUID := "P2" } "C" now pods with | .refuse _ => true | _ => false)
      && (match CopyDiscardApproval.decide { a with expiresAt := "2026-10-08" } "C" now pods with | .refuse _ => true | _ => false))
  check ctx "approval: flared's answer classifies; no complete answer stays Pending (resent; flared answers a repeat from its record)"
    (CopyDiscardApproval.classify (some "applied") == ("Applied", "applied") && (CopyDiscardApproval.classify (some "already:applied")).1 == "Applied"
      && (CopyDiscardApproval.classify (some "refused:copy_changed")).1 == "Refused" && (CopyDiscardApproval.classify (some "already:refused:no_such_copy")).1 == "Refused"
      && (CopyDiscardApproval.classify (some "already:started")).1 == "Unknown" && (CopyDiscardApproval.classify (some "failed")).1 == "Failed"
      && (CopyDiscardApproval.classify none).1 == "Pending")
  check ctx "approval: the reply is read only when it ended with END"
    (CopyDiscardApproval.parseReply "STAT copy_discard_result applied\r\nEND\r\n" == some "applied"
      && CopyDiscardApproval.parseReply "STAT copy_discard_result applied\r\n" == none)

-- ─── history-tracking 10: a stale R3 binding through every refill tier ────

/-- The masterless refill driven by the REAL classifier, the way Main feeds
    it: non-normal classes are excluded (with the unfit followers) and
    non-promotable ones blocked. history-tracking 10 / 38687661051. -/
private def staleR3Refill (st : FlareClusterState) (replies : List (String × String))
    (live dataBearing knownEmpty : List String) (expired : List Nat := [])
    (lastHist : Option (String × String) := some ("M", "2:e")) (untracked : Option String := none)
    : Option String × List String :=
  let obs : PromotionEvidence.Observed :=
    { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
      lastMasterHistory := lastHist, untrackedLastMaster := untracked,
      untrackedLastMasterReadEmpty := match untracked with
        | some m => knownEmpty.contains m
        | none => false }
  let classes := replies.map fun (k, r) =>
    let n? := st.lookupNode k
    (k, PromotionEvidence.classify (some r) { obs with
      mapPrepare := (n?.map (fun (n : FlareNode) => n.state)) == some FlareState.Prepare,
      mapActive := (n?.map (fun (n : FlareNode) => n.state)) == some FlareState.Active })
  let excl := classes.filterMap fun (k, c) => if c.normal then none else some k
  let blocked := classes.filterMap fun (k, c) => if c.promotable then none else some k
  let after := K8sReconciler.promoteMasterlessPartitions st activationCrd live [] dataBearing excl true expired knownEmpty blocked
  let rs : K8sReconciler.FlareReconcileState :=
    { followUnfitKeys := excl, followHoldEnabled := true, followHoldExpiredParts := expired,
      livePodKeys := live, dataBearingKeys := dataBearing, knownEmptyKeys := knownEmpty }
  (masterOf after, (K8sReconciler.refillHoldEffects st after activationCrd rs).filterMap fun
    | .Log m => some m
    | _ => none)

def checkStaleR3Refill (ctx : Ctx) : IO Unit := do
  let copy := fun (items : Nat) (extra : String) =>
    s!"STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u:1\r\nSTAT reconstruction_boot_id 7\r\nSTAT curr_items {items}\r\n" ++ extra ++ "END\r\n"
  -- the follower cut off from its master: R3 still BOUND (decide_source keeps it)
  let fStale := copy 30 "STAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\nSTAT repl_follow_last_reason peer_unreachable\r\n"
  -- the ex-master back on its PVC with every write (same history)
  let mData := copy 50 "STAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\n"
  -- the ex-master back EMPTY (a new history of its own)
  let mEmpty := copy 0 "STAT rocksdb_master_id M2\r\nSTAT rocksdb_source_epoch 5:x\r\nSTAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\n"
  -- the ex-master back with data but a copy left part-way (not healthy)
  let mPartial := (mData.replace "rocksdb_copy_partial 0" "rocksdb_copy_partial 1")
  let back : FlareClusterState :=
    ({ holdState with nodeMap := [("m", holdNode .Slave .Prepare 0 "m" 0), ("f", holdNode .Slave .Active 0 "f")] }).rebuildPartitionMap
  let nlf := fun (ls : List String) => ls.any (containsSub · "PROMOTION NOT LOSS-FREE")
  let held := fun (ls : List String) => ls.any (containsSub · "has NO master")
  let (cM, cL) := staleR3Refill back [("m", mData), ("f", fStale)] ["m", "f"] ["m", "f"] []
  check ctx "history-tracking 10 (C): the ex-master back WITH every write is crowned, not the cut-off follower whose R3 binding is stale; no false NOT LOSS-FREE"
    (cM == some "m" && !nlf cL)
  let (aM, aL) := staleR3Refill back [("m", mEmpty), ("f", fStale)] ["m", "f"] ["f"] ["m"]
  check ctx "history-tracking 10 (A): the ex-master back READ EMPTY: the follower is still seated (availability, the permitted last resort) and logged NOT LOSS-FREE with that reason"
    (aM == some "f" && nlf aL && aL.any (containsSub · "READ empty"))
  let (bM, bL) := staleR3Refill holdState [("f", fStale)] ["f"] ["f"] []
  check ctx "history-tracking 10 (B): the ex-master AWAY: the follower is HELD (CRITICAL, no master) — the wait is not bypassed"
    (bM == none && held bL && !nlf bL)
  let (eM, eL) := staleR3Refill holdState [("f", fStale)] ["f"] ["f"] [] [0]
  check ctx "history-tracking 10 (B, wait over): the follower is seated and logged NOT LOSS-FREE with the EXPIRY reason"
    (eM == some "f" && nlf eL && eL.any (containsSub · "EXPIRED"))
  let (pM, pL) := staleR3Refill back [("m", mPartial), ("f", fStale)] ["m", "f"] ["m", "f"] []
  check ctx "history-tracking 10: an ex-master back with data but an unhealthy copy (part-way) is NOT crowned by name; the follower stays held until the ex-master is usable or the wait ends"
    (pM == none && held pL)
  let (pxM, pxL) := staleR3Refill back [("m", mPartial), ("f", fStale)] ["m", "f"] ["m", "f"] [] [0]
  check ctx "history-tracking 10: ... and after the wait the follower is seated NOT LOSS-FREE (never the unhealthy ex-master)"
    (pxM == some "f" && nlf pxL)
  let (uM, _) := staleR3Refill holdState [("f", copy 30 "STAT repl_read_source_eligible 1\r\nSTAT repl_read_source_state eligible\r\n")] ["f"] ["f"] [] [0]
  check ctx "history-tracking 10: a stale-eligible follower whose history cannot be told is UNKNOWN: never seated, not even after the wait"
    (uM == none)

/-- The untracked (legacy-upgrade) cases of the stale-R3 refill: a function of
    their own so the generated C of checkStaleR3Refill stays small enough for
    cc1 (one function held 12.7 GB at -O3). -/
def checkStaleR3RefillUntracked (ctx : Ctx) : IO Unit := do
  let copy := fun (items : Nat) (extra : String) =>
    s!"STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u:1\r\nSTAT reconstruction_boot_id 7\r\nSTAT curr_items {items}\r\n" ++ extra ++ "END\r\n"
  let mEmpty := copy 0 "STAT rocksdb_master_id M2\r\nSTAT rocksdb_source_epoch 5:x\r\nSTAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\n"
  let back : FlareClusterState :=
    ({ holdState with nodeMap := [("m", holdNode .Slave .Prepare 0 "m" 0), ("f", holdNode .Slave .Active 0 "f")] }).rebuildPartitionMap
  let nlf := fun (ls : List String) => ls.any (containsSub · "PROMOTION NOT LOSS-FREE")
  let held := fun (ls : List String) => ls.any (containsSub · "has NO master")
  -- upgrade from rc56 on tmpfs (decision 2026-10-16, CI 38714646714): the
  -- partition is UNTRACKED (its master was a legacy flared: no history can be
  -- recorded) and the replica was validated against that master itself, a
  -- legacy peer (no epoch). Stale bound (eligible) or re-validating: LAGGING —
  -- the held, logged last resort. Fails on 57d37a1 (unknown, never seated).
  let fLegacy := fun (state : String) (src : String) (ep : String) =>
    copy 2450 s!"STAT rocksdb_master_id N1\r\nSTAT rocksdb_source_epoch 1:n1\r\nSTAT repl_read_source_eligible {if state == "eligible" then 1 else 0}\r\nSTAT repl_read_source_state {state}\r\nSTAT repl_read_source {src}\r\nSTAT repl_read_source_epoch {ep}\r\nSTAT repl_read_source_reason x\r\n"
  for state in ["eligible", "revalidating"] do
    let f := fLegacy state "m" ""
    let (lM, lL) := staleR3Refill back [("m", mEmpty), ("f", f)] ["m", "f"] ["f"] ["m"] [] none (some "m")
    check ctx s!"untracked upgrade ({state}): the ex-master (a legacy master) back READ EMPTY: the replica it validated is seated as the last resort, logged NOT LOSS-FREE (READ empty)"
      (lM == some "f" && nlf lL && lL.any (containsSub · "READ empty"))
    let (hM, hL) := staleR3Refill holdState [("f", f)] ["f"] ["f"] [] [] none (some "m")
    let (xM, xL) := staleR3Refill holdState [("f", f)] ["f"] ["f"] [] [0] none (some "m")
    check ctx s!"untracked upgrade ({state}): the ex-master AWAY: HELD, then seated NOT LOSS-FREE only after the wait (EXPIRED)"
      (hM == none && held hL && !nlf hL && xM == some "f" && nlf xL && xL.any (containsSub · "EXPIRED"))
  let never := fun (f : String) (untracked : Option String) =>
    (staleR3Refill back [("m", mEmpty), ("f", f)] ["m", "f"] ["f"] ["m"] [0] none untracked).1 == none
  check ctx "untracked upgrade: still UNKNOWN (never seated, not even after the wait) when the binding names ANOTHER node, the source had a history epoch, the partition is not untracked, or the copy is empty"
    (never (fLegacy "eligible" "x" "") (some "m") && never (fLegacy "eligible" "m" "3:k") (some "m")
      && never (fLegacy "eligible" "m" "") none
      && PromotionEvidence.classify (some ((fLegacy "eligible" "m" "").replace "curr_items 2450" "curr_items 0"))
          { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
            lastMasterHistory := none, untrackedLastMaster := some "m" } != .lagging)
  -- 62dddf9 40981436327 (rc56 upgrade 9): a held copy's R3 readings are logged
  let det := PromotionEvidence.r3DetailOf (some ((fLegacy "needs_rebuild" "m" "3:k").replace "reason x" "reason history differs: copy 1:n1, master m 3:k"))
  check ctx "promotion evidence: the readings line of a copy not promotable names R3's state, source, source epoch, reason, its history and items"
    (containsSub det "state=needs_rebuild" && containsSub det "source=m" && containsSub det "sourceEpoch=3:k"
      && containsSub det "reason=history differs: copy 1:n1, master m 3:k" && containsSub det "copy=N1/1:n1" && containsSub det "items=2450"
      && PromotionEvidence.r3DetailOf none == "no reply")
  -- with a master present nothing changes: the same reading is eligible
  check ctx "untracked upgrade: with a master present the same bound reading is ELIGIBLE (the rule is masterless-only)"
    (PromotionEvidence.classify (some (fLegacy "eligible" "m" ""))
      { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := true,
        lastMasterHistory := none, untrackedLastMaster := some "m" } == .eligible)
  -- ddf24f6 41103383413 (rc56 upgrade 9): the ex-master came back EMPTY with a
  -- new lineage and R3 re-validated the replica against it before the refill:
  -- needs_rebuild "lineage differs ... master m <new>". Only the source
  -- changed, so the copy keeps the legacy rule (held last resort, NOT LOSS-FREE).
  let fRebuilt := fun (src reason : String) =>
    (fLegacy "needs_rebuild" src "").replace "reason x" s!"reason {reason}"
  let rb := fRebuilt "m" "lineage differs: copy N1, master m M2"
  let (rM, rL) := staleR3Refill back [("m", mEmpty), ("f", rb)] ["m", "f"] ["f"] ["m"] [] none (some "m")
  check ctx "untracked upgrade (needs_rebuild against the ex-master back READ EMPTY): the replica is seated as the last resort, logged NOT LOSS-FREE (READ empty)"
    (rM == some "f" && nlf rL && rL.any (containsSub · "READ empty"))
  let (rhM, rhL) := staleR3Refill holdState [("f", rb)] ["f"] ["f"] [] [] none (some "m")
  check ctx "untracked upgrade (needs_rebuild against the ex-master): the ex-master AWAY: HELD, not seated before the wait"
    (rhM == none && held rhL && !nlf rhL)
  -- review of 0cf9d43: the rule needs the ex-master READ EMPTY this pass; the
  -- replica's own R3 reading alone never says the ex-master's copy is gone
  let mData := copy 50 "STAT rocksdb_master_id M\r\nSTAT rocksdb_source_epoch 2:e\r\nSTAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\n"
  let (axM, axL) := staleR3Refill holdState [("f", rb)] ["f"] ["f"] [] [0] none (some "m")
  check ctx "untracked upgrade (needs_rebuild against the ex-master): the ex-master AWAY (emptiness not observed): never seated, not even after the wait"
    (axM == none && !nlf axL)
  let (dM, _) := staleR3Refill back [("m", mData), ("f", rb)] ["m", "f"] ["m", "f"] [] [0] none (some "m")
  check ctx "untracked upgrade (needs_rebuild against the ex-master): the ex-master back WITH data (not read empty): the replica is never seated NOT LOSS-FREE, not even after the wait"
    (dM != some "f")
  let (uxM, _) := staleR3Refill back [("f", rb)] ["m", "f"] ["f"] [] [0] none (some "m")
  check ctx "untracked upgrade (needs_rebuild against the ex-master): the ex-master live but UNREADABLE: never seated, not even after the wait"
    (uxM == none)
  check ctx "untracked upgrade (needs_rebuild against the ex-master): the classifier says lagging only with the ex-master read empty"
    (PromotionEvidence.classify (some rb)
        { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
          lastMasterHistory := none, untrackedLastMaster := some "m", untrackedLastMasterReadEmpty := true } == .lagging
      && PromotionEvidence.classify (some rb)
        { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
          lastMasterHistory := none, untrackedLastMaster := some "m" } != .lagging)
  check ctx "untracked upgrade: needs_rebuild stays UNKNOWN (never seated, not even after the wait) when it compared with ANOTHER node, compared a history, the source had an epoch, or the partition is not untracked"
    (never (fRebuilt "x" "lineage differs: copy N1, master x M2") (some "m")
      && never (fRebuilt "m" "lineage differs: copy N1, master x M2") (some "m")
      && never (fRebuilt "m" "history differs: copy 1:n1, master m 5:x") (some "m")
      && never ((fLegacy "needs_rebuild" "m" "5:x").replace "reason x" "reason lineage differs: copy N1, master m M2") (some "m")
      && never rb none)

-- ─── a recreated EMPTY master vs. the revalidating copies that hold the data ──

/-- node-ops-placement-spread 48189241288: a master pod deleted without the
    node guard came back empty under the same name before any tick saw it
    gone. It re-registers as Slave/Prepare with lastMasterOf; the Active
    slaves, whose map has no master now, read `revalidating`. On a backend
    without copy evidence that is `unknown` (never promoted) while the empty
    pod is `empty` (promotable). With data in the partition the refill must
    not crown the empty pod over them, whether or not their data was read. -/
def checkRecreatedEmptyMaster (ctx : Ctx) : IO Unit := do
  let rev := fun (items : Nat) =>
    s!"STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state revalidating\r\nSTAT curr_items {items}\r\nEND\r\n"
  let kEmpty := "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\nSTAT curr_items 0\r\nEND\r\n"
  let st := fun (g : FlareState) =>
    ({ holdState with nodeMap := [("m", holdNode .Slave .Prepare 0 "m" 0), ("f", holdNode .Slave .Active 0 "f"),
                                  ("g", holdNode .Slave g 0 "g")] }).rebuildPartitionMap
  let obs : PromotionEvidence.Observed :=
    { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
      lastMasterHistory := some ("M", "2:e") }
  check ctx "recreated empty master: the empty pod is promotable (empty), the revalidating copies are not (unknown)"
    (PromotionEvidence.classify (some kEmpty) obs == .empty
      && (match PromotionEvidence.classify (some (rev 30)) obs with | .unknown _ => true | _ => false))
  let live := ["m", "f", "g"]
  let replies := [("m", kEmpty), ("f", rev 30), ("g", rev 30)]
  let (aM, _) := staleR3Refill (st .Active) replies live ["f", "g"] ["m"] []
  check ctx "recreated empty master: both slaves read WITH data: the empty pod is not crowned"
    (aM == none)
  let (bM, _) := staleR3Refill (st .Active) replies live ["f"] ["m"] []
  check ctx "recreated empty master: one slave read with data, one unread: not crowned"
    (bM == none)
  let (cM, _) := staleR3Refill (st .Active) replies live [] ["m"] []
  check ctx "recreated empty master: the Active slaves are live but UNREAD (not read empty): the empty pod waits for them"
    (cM == none)
  let (dM, _) := staleR3Refill (st .Active) replies live [] ["m", "f"] []
  check ctx "recreated empty master: one slave read empty, the other still unread: not crowned"
    (dM == none)
  let (eM, _) := staleR3Refill (st .Active) [("m", kEmpty), ("f", rev 0), ("g", rev 0)] live [] ["m", "f", "g"] []
  check ctx "recreated empty master: every copy READ empty (a cluster with no data): the empty pod is crowned as before"
    (eM == some "m")
  let (fM, _) := staleR3Refill (st .Prepare) [("m", kEmpty), ("f", rev 0)] live [] ["m", "f"] []
  check ctx "recreated empty master: an unread PREPARE slave (mid-rebuild, never probed) does not hold it: no deadlock"
    (fM == some "m")
  let (gM, _) := staleR3Refill (st .Active) replies ["m", "f"] [] ["m", "f"] []
  check ctx "recreated empty master: a slave whose pod is gone is not 'unread live' (dead detection and the data guard own that case)"
    (gM == some "m")

-- ─── a dead master does not hold its revalidating slaves (2026-12-09) ──────

/-- The refill as Main feeds it when the partition's last master is (`dead`) or
    is not confirmed dead: the real classifier with `masterDead`, the released
    keys (lagging by `Stats.deadMasterRelease`), the log lines. -/
private def deadMasterRefill (st : FlareClusterState) (replies : List (String × String))
    (live dataBearing knownEmpty : List String) (dead : Bool) (ranked : List String := [])
    (ready : String → Bool := fun _ => true) : Option String × List String :=
  let obs : PromotionEvidence.Observed :=
    { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
      lastMasterHistory := some ("M", "2:e"), masterDead := dead }
  let judged := replies.map fun (k, r) =>
    let n? := st.lookupNode k
    let o := { obs with
      mapPrepare := (n?.map (fun (n : FlareNode) => n.state)) == some FlareState.Prepare,
      mapActive := (n?.map (fun (n : FlareNode) => n.state)) == some FlareState.Active,
      podReady := ready k }
    (k, PromotionEvidence.classify (some r) o,
      (PromotionEvidence.classify (some r) o == PromotionEvidence.Class.lagging) && (PromotionEvidence.parseStats r).deadMasterRelease o)
  let excl := judged.filterMap fun (k, c, _) => if c.normal then none else some k
  let blocked := judged.filterMap fun (k, c, _) => if c.promotable then none else some k
  let released := judged.filterMap fun (k, _, r) => if r then some k else none
  let after := K8sReconciler.promoteMasterlessPartitions st activationCrd live [] dataBearing excl true [] knownEmpty blocked
    [] ranked (releasedKeys := released)
  let rs : K8sReconciler.FlareReconcileState :=
    { followUnfitKeys := excl, followHoldEnabled := true, deadMasterReleasedKeys := released,
      livePodKeys := live, dataBearingKeys := dataBearing, knownEmptyKeys := knownEmpty }
  (masterOf after, (K8sReconciler.refillHoldEffects st after activationCrd rs).filterMap fun
    | .Log m => some m
    | _ => none)

def checkDeadMasterPromote (ctx : Ctx) : IO Unit := do
  let rev := fun (items : Nat) =>
    s!"STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state revalidating\r\nSTAT curr_items {items}\r\nEND\r\n"
  let kEmpty := "STAT repl_read_source_eligible 0\r\nSTAT repl_read_source_state none\r\nSTAT curr_items 0\r\nEND\r\n"
  let st := fun (slaves : List String) =>
    ({ holdState with nodeMap := ([("m", holdNode .Slave .Prepare 0 "m" 0)]
        ++ slaves.map (fun k => (k, holdNode .Slave .Active 0 k))) }).rebuildPartitionMap
  let live := ["m", "f", "g"]
  let nlf := fun (ls : List String) => ls.any (containsSub · "PROMOTION NOT LOSS-FREE")
  let dead := fun (ls : List String) => ls.any (containsSub · "CONFIRMED DEAD")
  -- the master's pod UID changed: the empty new pod is not promoted, the slave with data is
  let (aM, aL) := deadMasterRefill (st ["f"]) [("m", kEmpty), ("f", rev 30)] live ["f"] ["m"] true
  check ctx "dead master (incarnation gone), empty new pod + revalidating slave with data: the slave is promoted at once"
    (aM == some "f")
  check ctx "dead master: the promotion is logged NOT LOSS-FREE and names the dead master"
    (nlf aL && dead aL)
  -- the old master is alive (same incarnation): the #217 wait stays
  let (bM, bL) := deadMasterRefill (st ["f"]) [("m", kEmpty), ("f", rev 30)] live ["f"] ["m"] false
  check ctx "old master alive (same UID, not Down): the revalidating slave is not promoted, nor the empty pod"
    (bM == none && !nlf bL)
  -- the slave could not be read / has no data / is not Ready
  let (cM, _) := deadMasterRefill (st ["f"]) [("m", kEmpty), ("f", "STAT curr_items 30\r\n")] live [] ["m"] true
  check ctx "dead master, the slave's stats were incomplete (unread): not promoted (the #217 wait for unread slaves)"
    (cM == none)
  let obsD : PromotionEvidence.Observed :=
    { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false,
      lastMasterHistory := some ("M", "2:e"), masterDead := true }
  check ctx "dead master, the revalidating slave holds no data: not released (the empty-partition rules decide)"
    (match PromotionEvidence.classify (some (rev 0)) obsD with
      | .unknown _ => true
      | _ => false)
  let (eM, _) := deadMasterRefill (st ["f"]) [("m", kEmpty), ("f", rev 30)] live ["f"] ["m"] true [] (fun k => k != "f")
  check ctx "dead master, the slave pod is not Ready: not promoted"
    (eM == none)
  -- two slaves: the existing order decides
  let (fM, _) := deadMasterRefill (st ["f", "g"]) [("m", kEmpty), ("f", rev 30), ("g", rev 30)] live ["f", "g"] ["m"] true
  check ctx "dead master, two slaves with data and no proven order: map order" (fM == some "f")
  let (gM, _) := deadMasterRefill (st ["f", "g"]) [("m", kEmpty), ("f", rev 30), ("g", rev 30)] live ["f", "g"] ["m"] true ["g", "f"]
  check ctx "dead master, two slaves with data: the proven order (largest applied position) decides" (gM == some "g")
  let (hM, _) := deadMasterRefill (st ["f", "g"]) [("m", kEmpty), ("f", rev 30), ("g", rev 30)] live ["f", "g"] ["m"] false ["g", "f"]
  check ctx "old master alive, two slaves: nobody is promoted" (hM == none)
  -- the death judgement
  let last : Option (String × Nat × String) := some ("m", 7, "uid-1")
  check ctx "death: the pod is gone" (PromotionEvidence.masterIncarnationGone last (some 7) false none false)
  check ctx "death: another pod UID under the same name" (PromotionEvidence.masterIncarnationGone last (some 7) false (some "uid-2") false)
  check ctx "death: the node re-registered (another registration epoch)" (PromotionEvidence.masterIncarnationGone last (some 9) false (some "uid-1") false)
  check ctx "death: the map has the node Down (dead detection, stuck-Down)" (PromotionEvidence.masterIncarnationGone last (some 7) true (some "uid-1") false)
  check ctx "no death: same pod, same epoch, not Down (a blip, a single unanswered probe)"
    (!PromotionEvidence.masterIncarnationGone last (some 7) false (some "uid-1") false)
  check ctx "no death: never seen by this process (operator restart)"
    (!PromotionEvidence.masterIncarnationGone none (some 7) true none false)
  check ctx "no death: a Terminating pod (ordered handover placeholder)"
    (!PromotionEvidence.masterIncarnationGone last (some 7) true (some "uid-1") true)

  -- a promotion is never held back by a redundant discard's lock (SAF-08, E2E 51534377126)
  let locks : List (Int × String × Nat × Nat) := [(0, "n0", 1, 0), (1, "n3", 2, 0), (0, "n4", 3, 0)]
  let (yl, kl) := RedundantCopy.splitLocksForPromotion locks [0]
  check ctx "promotion in partition 0: both of its discard locks yield, the other partition's stays"
    (yl.map (·.2.1) == ["n0", "n4"] && kl.map (·.2.1) == ["n3"])
  let (yl2, kl2) := RedundantCopy.splitLocksForPromotion locks []
  check ctx "no promotion: no lock yields" (yl2.isEmpty && kl2.length == 3)

end FlareOperator.UnitTests

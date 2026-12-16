/-
  Operator/HandoverContinuation.lean - the history continuation's prepare (continuationPrepare)
  (split out of Handovers.lean; the code is unchanged).
-/
import FlareOperator.Operator.HandoverSupport

namespace FlareOperator

open FlareOperator.K8s
open FlareOperator.K8s.Bridge
open FlareOperator.Flare
open FlareOperator.Reconciler
open FlareOperator.Kubectl
open FlareOperator.Server
open FlareOperator.Metrics.Prometheus
open FlareOperator.Metrics.HttpServer
open FlareOperator.Health.HealthCheck

/-- The prepare of an entry in `preparing` (addendum 2 §2, design §4-2/3):
    reads the old master's last sequence L, then every remaining replica's
    fresh stats (twice: the binding at the start and now), then L again;
    `HistoryContinuation.partition` decides who is eligible; the successor
    gets `promote_prepare` and each eligible replica `prepare`. Returns the
    entry recorded with `afterPrepare` (committingReplicas, also with no
    replica besides the successor prepared; promoting without continuation
    only when the successor itself cannot be prepared), or `none` = not
    decided this tick (a read or send failed: asked again next tick, the
    requests are idempotent per hid; the deadline rolls it back). Nothing
    here changes any active state, and no orphan_purge is ever sent.
    `written` is the outcome of the status write of `preparing`, started
    before this call and awaited just before the first request that changes
    anything (`promote_prepare`): the reads run beside the write, no send
    waits for less than it did. The paths that return before that point
    (`fallback`'s discards excepted: idempotent, nothing to undo) send
    nothing; the caller awaits the write and drops the result when it failed. -/
def continuationPrepare (ns : String) (st : FlareClusterState) (e : Handover.Entry)
    (pods : List Bridge.PodInfo) (repairDests : List String) (now deadlineMono : Nat)
    (written : IO Bool) (lease : IO Bool) (leaseName identity : String) : IO (Option Handover.Entry) := do
  let hid := HistoryContinuation.handoverId e.partition e.attempt e.demotedMs
  let tag := s!"HISTORY CONTINUATION p{e.partition} {hid}"
  let fallback : String → List String → IO (Option Handover.Entry) := fun why discard => do
    discardHistory ns hid discard
    IO.eprintln s!"[flare-operator] {tag}: {why}; no continuation, the replicas rebuild as before"
    pure (some (Handover.afterPrepare e now "" 0 "" "" []))
  let slaves := match st.partitionMap.find? (fun (i, _) => i == e.partition) with
    | some (_, part) => part.slaves.filter (· != e.successor)
    | none => []
  let keys := e.successor :: slaves
  -- the old master's first reading and every replica's reading at the start
  -- do not depend on each other (one round); the replicas' barrier readings
  -- follow them, then the old master's second reading
  let (oBefore, start) ← stepTimed tag "reads: old master + replicas (start binding)" do
    let rs ← parMap (none :: keys.map some) fun
      | none => do pure (none, ← podCmdOf e.oldMaster ns "stats")
      | some k => do pure (some k, ← podCmdOf k ns "stats")
    let ob := ((rs.find? (·.1.isNone)).map (·.2)).getD none
    pure (ob, rs.filterMap fun (k, o) => k.map fun k => (k, contBinding pods k o))
  let replies0 ← stepTimed tag "reads: replicas (barrier)" do
    parMap keys fun k => do pure (k, ← podCmdOf k ns "stats")
  let oAfter0 ← stepTimed tag "read: old master (after the barrier)" (podCmdOf e.oldMaster ns "stats")
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let lBefore := oBefore.bind (statNat · "rocksdb_latest_sequence_number")
  -- one barrier reading (every replica, then the old master) judged: the
  -- observations, the old master's reading and the replicas the tail wait
  -- is for. `quiet` skips the per-replica log line (the in-tick re-reads).
  let judge : Bool → List (String × Option String) → Option String →
      IO (List HistoryContinuation.ReplicaObs × HistoryContinuation.SourceObs × List HistoryContinuation.ReplicaObs) :=
    fun quiet replies oAfter => do
    let mut obsList : List HistoryContinuation.ReplicaObs := []
    for (k, out) in replies do
      let cls ← handoverSuccessorClass st k out
      let sts := (out.map PromotionEvidence.parseStats).getD {}
      let fs := out.bind (statStr · "repl_follow_state")
      if !quiet then
        IO.eprintln s!"[flare-operator] {tag}: barrier reading of {k}: R3 {cls.label}, follow {fs.getD "unreadable"}, cursor {(out.bind (statNat · "rocksdb_repl_last_lsn")).map toString |>.getD "?"}, epoch {(out.bind (statStr · "rocksdb_source_epoch")).getD "?"}"
      obsList := obsList ++ [{
        key := k, bindingAtStart := (start.lookup k).getD none, bindingNow := contBinding pods k out,
        cursor := out.bind (statNat · "rocksdb_repl_last_lsn"), followState := fs,
        needsRebuild := fs == some "needs_rebuild",
        epoch := out.bind (statStr · "rocksdb_source_epoch"), masterId := out.bind (statStr · "rocksdb_master_id"),
        inFlightFromOld := oAfter.bind (statDest · "proxy_write_in_flight" k),
        activeSlave := (st.lookupNode k).any fun n =>
          n.role == FlareRole.Slave && n.partition == Int.ofNat e.partition && n.state == FlareState.Active,
        -- at the barrier (after V1) every copy of the partition reads
        -- `lagging` (the partition has only the Master/Down placeholder):
        -- the same reading the handover's own promotion gate accepts
        -- (PromotionEvidence.handoverCommitAllows), never forbidden / unknown
        -- (42120599042: "the successor is not continued (not R3 eligible)")
        ready := readyKeys.contains k, r3Eligible := PromotionEvidence.handoverCommitAllows cls,
        partialCopy := sts.copyPartial == some 1, quarantined := sts.quarantined == some 1,
        repairPending := repairDests.contains k }]
    let src : HistoryContinuation.SourceObs := {
      latestSeq := oAfter.bind (statNat · "rocksdb_latest_sequence_number"),
      epoch := oAfter.bind (statStr · "rocksdb_source_epoch"),
      masterId := oAfter.bind (statStr · "rocksdb_master_id"),
      boot := oAfter.bind (statNat · "reconstruction_boot_id") }
    -- under load the followers are a few sequences behind L at V1; flared
    -- keeps a running follower on its demoted source, so they drain that
    -- finite tail: wait for it (bounded) before deciding (42163241045: the
    -- successor's cursor 16808 vs L 16838, decided at once, no continuation)
    let behind : List HistoryContinuation.ReplicaObs := match src.latestSeq with
      | some _ => obsList.filter (HistoryContinuation.tailBehind src lBefore src.latestSeq)
      | none => []
    pure (obsList, src, behind)
  let (obs0, src0, behind0) ← judge false replies0 oAfter0
  let mut replies := replies0
  let mut oAfter := oAfter0
  let mut obsList := obs0
  let mut src := src0
  let mut behind := behind0
  -- the window is open: a lagging barrier does not end the tick (its status
  -- write and the next tick cost ~1 s inside the window). The same readings
  -- are asked again every 25 ms, at most `barrierPollBudgetMs` (the seal
  -- budget, the tail wait and the handover deadline left; the lease fence
  -- follows), and every reading is judged by the same conditions: a replica
  -- is accepted only when it is not behind and `partition` accepts it. Not
  -- caught up in the budget: the old path below (tick end, asked next tick).
  if src.boot == e.oldBoot && !behind.isEmpty && now < e.phaseMs + HandoverDrive.tailWaitMs then
    -- `now` is the tick's clock; the time since then is already spent
    let spent := (← IO.monoMsNow) - now
    let tailLeft := (e.phaseMs + HandoverDrive.tailWaitMs - now) - spent
    let deadlineLeft := (deadlineMono - HandoverDrive.pendingGraceMs - now) - spent
    let budget := HistoryContinuation.barrierPollBudgetMs tailLeft deadlineLeft
    IO.eprintln s!"[flare-operator] {tag}: waiting in this tick (up to {budget} ms) for {behind.map (fun (r : HistoryContinuation.ReplicaObs) => r.key)} to reach the old master's last sequence {src.latestSeq.getD 0} (their follow cursors {behind.map (fun (r : HistoryContinuation.ReplicaObs) => r.cursor)})"
    let (last, caught) ← HistoryContinuation.pollBarrier IO.monoMsNow (fun ms => IO.sleep ms.toUInt32) budget
      (do
        let rs ← parMap keys fun k => do pure (k, ← podCmdOf k ns "stats")
        let oa ← podCmdOf e.oldMaster ns "stats"
        let (o, s, b) ← judge true rs oa
        pure (rs, oa, o, s, b))
      (fun (_, _, _, s, b) => b.isEmpty || s.boot != e.oldBoot)
      (replies, oAfter, obsList, src, behind)
    let (rs, oa, o, s, b) := last
    replies := rs; oAfter := oa; obsList := o; src := s; behind := b
    if caught then
      -- the final reading is logged like the first (the barrier the decision is made on)
      let _ ← judge false rs oa
      IO.eprintln s!"[flare-operator] {tag}: the lagging replica(s) reached the old master's last sequence inside the tick"
  let lAfter := src.latestSeq
  if src.boot != e.oldBoot then
    return (← fallback "the old master restarted (or its process is unreadable)" [])
  if !behind.isEmpty && now < e.phaseMs + HandoverDrive.tailWaitMs then
    IO.eprintln s!"[flare-operator] {tag}: waiting for {behind.map (fun (r : HistoryContinuation.ReplicaObs) => r.key)} to reach the old master's last sequence {lAfter.getD 0} (their follow cursors {behind.map (fun (r : HistoryContinuation.ReplicaObs) => r.cursor)})"
    return none
  let some succObs := obsList.find? (·.key == e.successor)
    | fallback "the successor could not be read" []
  if let some why := HistoryContinuation.excluded src lBefore lAfter succObs then
    return (← fallback s!"the successor is not continued ({why})" [])
  let (ok, no) := HistoryContinuation.partition src lBefore lAfter (obsList.filter (·.key != e.successor))
  for (k, why) in no do
    IO.eprintln s!"[flare-operator] {tag}: {k} is not continued ({why}); it rebuilds"
  if !(HandoverDrive.safeArg hid && HandoverDrive.safeArg e.successor) then
    return (← fallback "an identifier is not safe to send" [])
  -- the status write of `preparing` ran beside the reads above (it is
  -- awaited here): no request that changes anything goes out before it is
  -- confirmed (HandoverWindow.prepareMaySend), as when it came first
  let wrote ← written
  if !wrote then
    IO.eprintln s!"[flare-operator] {tag}: the status write of this phase was not confirmed; nothing is prepared this tick"
    return none
  let leaseOk ← lease
  if !HandoverWindow.prepareMaySend wrote leaseOk then
    IO.eprintln s!"[flare-operator] {tag}: the lease was not confirmed; nothing is prepared this tick"
    return none
  let deadline := HandoverDrive.wallDeadline (← Bridge.wallMs) now deadlineMono
  -- F1 (design-wal-standby-chain §6): the fence evidence for an external
  -- follower. The old master was demoted at V1, so its last sequence L, boot,
  -- incarnation and master_id must read the same before and after the
  -- replicas' barrier (and again after the successor's prepare, below).
  let fenceOf := fun (o : Option String) =>
    match o.bind (statNat · "rocksdb_latest_sequence_number"), o.bind (statNat · "reconstruction_boot_id"),
          o.bind (statStr · "rocksdb_incarnation"), o.bind (statStr · "rocksdb_master_id") with
    | some l, some b, some i, some m => some ({ lastLsn := l, boot := b, incarnation := i, masterId := m } : HandoverDrive.FenceReading)
    | _, _, _, _ => none
  let fence := HandoverDrive.fenceStable (fenceOf oBefore) (fenceOf oAfter)
  -- the lease's generation (transitions) of the operator driving this handover
  let leaseTenure ← match ← Bridge.leaseViewEpoch identity (hoScopeEntries [e]) with
    | some ep => pure ep
    | none =>
    match ← Bridge.leaseStandingNow identity with
    | some l => pure l.transitions
    | none =>
      match ← Bridge.getLease leaseName ns with
      | .ok l => pure (if l.holderIdentity == identity && !l.expired then l.transitions else 0)
      | .error _ => pure 0
  let leaderEpoch ← if leaseTenure == 0 then pure 0 else Bridge.ledgerEpochNow leaseTenure
  let cmd := match HandoverDrive.promotePrepareCmdFenced hid e.partition e.successor deadline fence leaderEpoch with
    | some c => c
    | none => HandoverDrive.promotePrepareCmd hid e.partition e.successor deadline
  let prOpt ← stepTimed tag "promote_prepare on the successor" (podCmdOf e.successor ns cmd)
  let some pr := prOpt
    | IO.eprintln s!"[flare-operator] {tag}: the successor's promote_prepare reply was unreadable; asked again" *> pure none
  let some (toEpoch, seq, masterId) := HandoverDrive.parsePromote pr
    | fallback s!"the successor refused promote_prepare ({(HandoverDrive.historyResult pr).getD "no result"})" [e.successor]
  -- the old master must not have moved since the fence (a prepare that
  -- carried evidence is thrown away; the replicas rebuild as before)
  if fence.isSome then
    let oAfter2 ← stepTimed tag "read: old master (after the successor's prepare)" (podCmdOf e.oldMaster ns "stats")
    if HandoverDrive.fenceStable fence (fenceOf oAfter2) == none then
      return (← fallback "the old master moved after the successor's prepare (L, boot or identity changed)" [e.successor])
  -- the eligible replicas' prepare requests go out at once (each is its own
  -- pod; a failed one is discarded on that pod only, as before)
  let sent ← stepTimed tag s!"prepare on {ok.length} replica(s)" do
    parMap ok fun k => do
      let some ob := obsList.find? (·.key == k) | pure (none : Option (String × String))
      let out := (replies.lookup k).getD none
      match ob.bindingNow, ob.epoch, out.bind (statStr · "rocksdb_incarnation") with
      | some b, some fromEp, some inc =>
        if !(HandoverDrive.safeArg k && HandoverDrive.safeArg fromEp && HandoverDrive.safeArg toEpoch
              && HandoverDrive.safeArg masterId && HandoverDrive.safeArg inc) then
          IO.eprintln s!"[flare-operator] {tag}: {k} is not prepared (an identifier is not safe to send); it rebuilds"
          pure none
        else
          let reply ← podCmdOf k ns (HandoverDrive.prepareCmd hid e.partition e.successor fromEp toEpoch seq masterId deadline inc)
          if HandoverDrive.resultOk (reply.bind HandoverDrive.historyResult) then
            pure (some (k, b))
          else
            IO.eprintln s!"[flare-operator] {tag}: {k} did not prepare ({((reply.bind HandoverDrive.historyResult)).getD "unreadable"}); it rebuilds"
            let _ ← podCmdOf k ns (HandoverDrive.discardCmd hid)
            pure none
      | _, _, _ =>
        IO.eprintln s!"[flare-operator] {tag}: {k} is not prepared (binding, epoch or incarnation unreadable); it rebuilds"
        pure none
  let prepared : List (String × String) := sent.filterMap id
  -- the successor's own prepare stands: no other replica (2 copies) or none
  -- that could prepare still continues, the others rebuild
  if prepared.isEmpty then
    IO.eprintln s!"[flare-operator] {tag}: no replica besides the successor was prepared; the successor continues alone"
  IO.eprintln s!"[flare-operator] {tag}: prepared {e.successor} (E'={toEpoch}, S={seq}, master_id={masterId}) and {prepared.map (·.1)} (L={lAfter.getD 0}, deadline {deadline})"
  return some (Handover.afterPrepare e now hid seq toEpoch masterId prepared)

end FlareOperator

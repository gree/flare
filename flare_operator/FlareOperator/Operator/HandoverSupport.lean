/-
  Operator/HandoverSupport.lean - the handover drive's shared pieces: the successor checks, pod reads and
  commands, the window hint, the placeholder-drain / armed-send readings, the
  held-back and WAL-pin releases
  (split out of Handovers.lean; the code is unchanged).
-/
import FlareOperator.Operator.Base
import FlareOperator.Operator.Fence
import FlareOperator.StateMachine.HandoverWindowProto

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

/-- A prewarm that ended (or was refused): the operator log, a Kubernetes Event and the metric say "warmed" or
    "not warmed (reason)" — a run that read nothing is never reported as a success. -/
def prewarmEventBoundMs : Nat := 1000

/-- The Event is best effort and bounded: an API that stops answering must not hold the handover (pre-drain, V1)
    past the prewarm's own bound. `kubectlCmd` is a test seam. -/
def reportPrewarmOutcome (crName ns : String) (partition : Nat) (successor : String) (o : HandoverDrive.PrewarmOutcome)
    (kubectlCmd : String := "kubectl") : IO Unit := do
  notePrewarmOutcome o.metricReason
  let msg := s!"p{partition} successor {successor}: prewarm {o.describe}"
  IO.eprintln s!"[flare-operator] HANDOVER p{partition} PREWARM RESULT {msg}"
  Bridge.emitEvent crName ns (match o with | .warmed _ none => "FlarePrewarmWarmed" | .warmed _ _ => "FlarePrewarmPartial" | .notWarmed _ => "FlarePrewarmNotWarmed") msg
    (match o with | .warmed _ none => false | _ => true) (some prewarmEventBoundMs) kubectlCmd

/-- The recorded (authoritative) history of partition `p`, from the loaded
    store: what "the same history" means for a lagging copy. -/
def recordedHistory (p : Int) : IO (Option (String × String)) := do
  if p < 0 then return none
  match ← historyStoreRef.get with
  | none => return none
  | some st => return (st.recorded p.toNat).map fun h => (h.masterId, h.epoch)

/-- The history intent ids a handover's V2 must carry, and every pending id:
    `(ids of the partition's pending intents for the successor, all pending ids)`.
    The ordinary commit adds them (Main: `keepTransitions (cur.transitions ++ ids)`);
    a V2 committed by a version advance (the retry after the live map moved, or the
    send resumed by the operator that starts after a crash) must carry them too,
    else the persisted V2 names no id, `resolveIntent` drops the intent as never
    committed, the recorded holder stays the old master, and the rebuild of the
    old master's pod is held for good (full matrix 49689041819,
    node-ops-switch-hc-load-wapi: a third copy never came back). -/
def v2IntentIds (partition : Nat) (successor : String) : IO (List String × List String) := do
  match ← historyStoreRef.get with
  | none => return ([], [])
  | some st => return (AuthoritativeHistory.windowIntentIds st partition successor, st.intents.map (·.id))

/-- `cs` with the V2's intent ids added to its transitions (`v2IntentIds`), kept by
    the commit's own rule (`keepTransitions`: the last 16 and every pending id). -/
def withV2IntentIds (cs : FlareClusterState) (idsPending : List String × List String) : FlareClusterState :=
  let (ids, pending) := idsPending
  if ids.isEmpty then cs
  else { cs with transitions := AuthoritativeHistory.carryIntentIds cs.transitions ids pending }

/-- The partition's last master (the map's lastMasterOf, exactly one) when the
    partition is explicitly UNTRACKED: the source a legacy-bound copy must
    name to be `lagging` (PromotionEvidence.legacyCopyOfUntrackedLastMaster). -/
def untrackedLastMaster (cs : FlareClusterState) (p : Int) : IO (Option String) := do
  if p < 0 then return none
  match ← historyStoreRef.get with
  | none => return none
  | some st =>
    if st.tracked p.toNat then return none
    match (cs.nodeMap.filter fun kv => kv.2.lastMasterOf == p).map Prod.fst with
    | [k] => return some k
    | _ => return none

/-- The handover's own precheck of a successor (review of ba85535): the
    promotion path's classification (markers, history, map; the old master is
    still the present master) must be `eligible`, and the binding (pod UID,
    boot id, copy id) complete. The node guard and rolling require the same
    before a master's delete: a successor the handover would refuse is no
    successor (a pre-R3 / pre-copy-identity flared included: fail closed). -/
def handoverSuccessorClass (cs : FlareClusterState) (k : String) (reply : Option String) :
    IO PromotionEvidence.Class := do
  match cs.lookupNode k with
  | none => pure (PromotionEvidence.Class.unknown "not in the map")
  | some n =>
    let part : Int := n.partition
    let nPartsB ← desiredPartitionsRef.get
    let obs : PromotionEvidence.Observed := {
      mapPrepare := n.state == FlareState.Prepare
      mapActive := n.state == FlareState.Active
      podReady := true
      -- an ACTIVE master only: during the demote the partition has the old
      -- master as a Master/Down placeholder, and a copy current to the last
      -- write then reads `revalidating` — `lagging` by design
      -- (handoverCommitAllows), not `forbidden` (42124876046: every copy read
      -- "history being re-validated against the present master" at the
      -- continuation barrier)
      partitionHasMaster := cs.nodeMap.any fun kv =>
        kv.2.role == FlareRole.Master && kv.2.state == FlareState.Active && kv.2.partition == part
      lastMasterHistory := ← recordedHistory part
      isLastMasterHolder := part ≥ 0 && n.lastMasterOf == part
      expectedBinding := if part ≥ 0 then some (PromotionEvidence.bindingFor part.toNat nPartsB cs.partitionSize) else none
      untrackedLastMaster := ← untrackedLastMaster cs part
      attributedRejoin := PromotionEvidence.isAttributedRejoin (n.role == FlareRole.Slave) (n.state == FlareState.Prepare) n.partition n.lastMasterOf n.formerSlaveOf }
    pure (PromotionEvidence.classify reply obs)

def handoverSuccessorOk (cs : FlareClusterState) (k podUid : String) (reply : Option String) : IO Bool := do
  let cls ← handoverSuccessorClass cs k reply
  return PromotionEvidence.handoverAccepts cls (PromotionEvidence.bindingOf (some podUid) reply)

/-- The successor a handover of `oldMaster` takes now: the first Active slave
    of the partition (map order) that the precheck accepts this tick, else
    the first Active slave (the handover then waits on it in `requested`).
    The order is the map's, with the slaves on a node that holds no other
    partition's master first.
    Map order alone picked a slave whose flared had just restarted while the
    other one was ready (1f92e17 copy-identity 2: the old master's pod was
    gone before the restarted one read eligible). -/
def pickHandoverSuccessor (cs : FlareClusterState) (part : FlarePartition) (partIdx : Int)
    (oldMaster : String) (pods : List Bridge.PodInfo) (repairDests : List String) (ns : String) : IO (Option String) := do
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  -- among the slaves the precheck may accept, one on a node that holds no other
  -- partition's master is tried first (Placement); the precheck and every
  -- safety condition are unchanged, only the order
  let cands := Placement.spreadSlaves cs (Bridge.podNodes pods) partIdx
    (Handover.successorCandidates cs part.slaves partIdx oldMaster readyKeys repairDests)
  for k in cands do
    let some sp := pods.find? fun p => p.toNodeKey == k | continue
    let .ok out ← Bridge.queryPodStats sp.name ns "stats" | continue
    if ← handoverSuccessorOk cs k sp.uid (some out) then return some k
  -- none accepted now: the first candidate (the handover waits on it in
  -- `requested` and re-picks), else the map's first Active slave
  return cands.head? <|> K8sReconciler.findActiveSuccessor cs part partIdx

/-- The pod UID, boot id and copy id of a reading, as the handover ledger
    records its successor's (Handover.Entry.successorBinding). -/
def handoverBinding (b : PromotionEvidence.Binding) : String :=
  let dash := "-"
  let u := b.podUid.getD dash
  let t := b.bootId.getD dash
  let c := b.copyId.getD dash
  s!"{u}|{t}|{c}"

/-- The ordered handover's commit exception holds only for the successor's
    pod, process and copy that were read eligible when the demote started. -/
def handoverBindingHolds (k : String) (b : PromotionEvidence.Binding) : IO Bool := do
  return (← handoverCommitBindingRef.get).any fun (s, rec) => s == k && !rec.isEmpty
    && rec == handoverBinding b

/-- A complete `stats` reply of the pod behind `key`, or none. -/
def podStatsOf (key ns : String) : IO (Option String) := do
  match ← Bridge.queryPodStats (extractPodName key) ns "stats" with
  | .ok out => pure (if statsReplyComplete out then some out else none)
  | .error _ => pure none

/-- The successor `k` read fresh for the commit of a V2 whose gates were decided
    before V1 (`SuccessorRead`): ONE `kubectl get pod` (UID, the Ready condition,
    the deletion timestamp) beside the direct `stats` read of the pod. Nothing
    here is a hint: an unreadable part is `none` / not ready, and the commit
    then runs the full gates. -/
def readSuccessorFresh (k ns : String) : IO SuccessorRead :=
  -- a deadline inside the window: unreadable = not Ready, and the commit runs the full gates
  WindowApiLog.bounded "successor re-read" { uid := none, ready := false, reply := none, startedMs := 0 } do
  let t0 ← IO.monoMsNow
  let podTask ← IO.asTask (prio := .dedicated) (kubectl ["get", "pod", extractPodName k, "-n", ns,
    "--ignore-not-found=true", "-o",
    "jsonpath={.metadata.uid}|{.status.conditions[?(@.type==\"Ready\")].status}|{.metadata.deletionTimestamp}"])
  let reply ← match ← Bridge.queryPodStats (extractPodName k) ns "stats" with
    | .ok o => pure (some o)
    | .error _ => pure none
  let (uid, ready) := match podTask.get with
    | .ok (.ok o) =>
      match o.trim.splitOn "|" with
      | [u, r, d] => (if u.trim.isEmpty then none else some u.trim, r.trim == "True" && d.trim.isEmpty)
      | _ => (none, false)
    | _ => (none, false)
  pure { uid, ready, reply, startedMs := t0 }

/-- `name[dest]` of a per-destination flared counter. flared always sends the
    total `name` after the per-destination lines, so with the total present
    an absent destination is 0; without it the value is unknown. -/
def statDest (out name dest : String) : Option Nat :=
  match statNat out s!"{name}[{dest}]" with
  | some n => some n
  | none => if (statNat out name).isSome then some 0 else none

/-- The boot id of a recorded successor binding (`uid|boot|copy`). -/
def bindingBoot (b : String) : String := ((b.splitOn "|").drop 1).head?.getD ""

/-- The evidence the V2 gate reads, from the SUCCESSOR's stats reply (one
    reply = one snapshot of its counters) and the old master's (its release and
    its process age). `bound` is the successor binding the demote recorded and
    `v1` the version of the map that demoted the old master.
    - the reply must be complete and carry the total `proxy_pre_in_flight` (a
      flared without the statistic is `none`: not known);
    - it must be of the bound boot (`reconstruction_boot_id` = the binding's)
      and show a map of version `v1` or more applied BEFORE its counts were taken
      (`proxy_pre_map_version`);
    - `ordered`: the successor's reply was read before the old master's (the
      caller guarantees it; see `PreFwd.orderedReads`);
    - the old master judges a marked pre by the mark when ITS reply carries
      `proxy_pre_in_flight`; a complete reply without it is an older release;
      no complete reply: unknown. -/
def preFwdOf (succOut oldOut : Option String) (oldMaster bound : String) (v1 : Option Nat) (ordered : Bool := false) : Option Handover.PreFwd :=
  match succOut with
  | none => none
  | some out =>
    if !statsReplyComplete out then none else
    match statDest out "proxy_pre_in_flight" oldMaster with
    | none => none
    | some n =>
      let sameBoot := match statNat out "reconstruction_boot_id" with
        | some b => !bound.isEmpty && toString b == bindingBoot bound
        | none => false
      -- the version the flared read BEFORE it took its pre counts (not the later
      -- `node_map_version`: a V1 applied after the counts were taken proves nothing)
      let v1Applied := match v1, statNat out "proxy_pre_map_version" with
        | some a, some b => b >= a
        | _, _ => false
      let oldMarkAware := match oldOut with
        | some o => if statsReplyComplete o then some (statNat o "proxy_pre_in_flight").isSome else none
        | none => none
      -- uptime counts whole seconds: the upper bound of the process age
      let oldAgeMs := (oldOut.bind (statNat · "uptime")).map fun u => (u + 1) * 1000
      some { sameBoot, v1Applied, orderedReads := ordered, inFlight := n,
             unanswered := (statNat out s!"proxy_pre_unanswered[{oldMaster}]").getD 0,
             unansweredAgeMs := statNat out s!"proxy_pre_unanswered_age_ms[{oldMaster}]",
             oldAgeMs, oldMarkAware }

/-- TEST SEAM (E2E only, never set in production): FLARE_TEST_PRE_GATE_OFF=on makes
    the pre-forward evidence read as clear, i.e. the drain proof is the one of the
    releases before the pre gate. The control of the mixed-release E2E: it shows
    what the gate prevents. -/
def preGateOff : IO Bool := do
  return (← IO.getEnv "FLARE_TEST_PRE_GATE_OFF") == some "on"

/-- The evidence the drain proof uses (`preFwdOf`, or clear when the seam is on). -/
def preFwdEvidence (succOut oldOut : Option String) (oldMaster bound : String) (v1 : Option Nat) (ordered : Bool := false) : IO (Option Handover.PreFwd) := do
  if ← preGateOff then
    return some Handover.PreFwd.clearOlder
  return preFwdOf succOut oldOut oldMaster bound v1 ordered

-- ═══════════════════════════════════════════════════════════════════════
-- HISTORY CONTINUATION (docs/design-handover-history-continuation.md,
-- addenda 1-3; off unless FLARE_OPERATOR_HISTORY_CONTINUATION=on)
-- ═══════════════════════════════════════════════════════════════════════

def historyContinuationOn : IO Bool := do
  return (← IO.getEnv "FLARE_OPERATOR_HISTORY_CONTINUATION") == some "on"

/-- Addendum 11 (ordering hole): the gate every publish of the live map goes
    through. Off = no gate (the map goes out as before). On: while a handover
    entry is in committingReplicas the live map holds V2 and only the armed
    prepared replicas may get it (HandoverDrive.publishGate). -/
def v2Gate (keys : Option (List String)) : IO HandoverDrive.Gate := do
  if !(← historyContinuationOn) then
    return match keys with | none => .all | some ks => .only ks
  let mem := (← handoverRef.get).entries
  -- an entry that names a V2 the ledger this process knows it wrote does not
  -- (the V2 is in the live map, the write that records it failed) holds every
  -- publish: nothing leaves before the ledger names the version
  let unrecorded := HandoverDrive.v2Unrecorded mem (← handoverDurableRef.get).entries
  return HandoverDrive.publishGate (← handoverLoadedRef.get) mem keys unrecorded

/-- The live map holds a V2 no confirmed ledger write names: it is neither
    published nor persisted (the ConfigMap the next operator loads included). -/
def v2NotDurable : IO Bool := do
  if !(← historyContinuationOn) then return false
  return !(HandoverDrive.v2Unrecorded (← handoverRef.get).entries (← handoverDurableRef.get).entries).isEmpty

/-- A complete reply of a flared command line (`stats` is one of them), or
    none (unreadable is never a value). -/
def podCmdOf (key ns cmd : String) : IO (Option String) := do
  match ← Bridge.queryPodStats (extractPodName key) ns cmd with
  | .ok out => pure (if statsReplyComplete out then some out else none)
  | .error _ => pure none

/-- `podCmdOf` with a deadline of its own (the whole exec ends within `timeoutMs`; none = no answer in time). -/
def podCmdBounded (key ns cmd : String) (timeoutMs : Nat) : IO (Option String) := do
  match ← Bridge.queryPodStatsBounded (extractPodName key) ns cmd timeoutMs with
  | .ok out => pure (if HandoverDrive.prewarmReplyComplete out then some out else none)
  | .error _ => pure none

/-- The prewarm RPCs to `key` as the stop phase sees them (real clock, real sleep). -/
def prewarmEnvOf (key ns : String) : HandoverDrive.PrewarmEnv IO where
  rpc := fun ms cmd => podCmdBounded key ns cmd ms
  nowMs := IO.monoMsNow
  sleepMs := fun ms => IO.sleep ms.toUInt32

/-- Runs `f` on every element at once (one task each) and returns the results
    in the order of `xs`; the exec calls of different pods do not depend on
    each other. -/
def parMap {α β : Type} (xs : List α) (f : α → IO β) : IO (List β) :=
  Parallel.parMapIO xs f

/-- `act`, with the ms it took logged as one step of the handover tick. -/
def stepTimed {α : Type} (tag label : String) (act : IO α) : IO α := do
  let t0 ← IO.monoMsNow
  let r ← act
  IO.eprintln s!"[flare-operator] {tag} step {label}: {(← IO.monoMsNow) - t0} ms"
  pure r

/-- (a) The `stats` reply of each required participant of a V2 (the successor
    and the prepared / sealed replicas), read beside the commit's other work.
    The replies name the pod they came from (`pod_uid`); read at the addresses
    the list taken before V1 gave (the direct admin reads), a reply that names
    the fixed pod proves that address still belongs to it. -/
def windowHintReads (ns : String) (required : List String) : IO (List (String × Option String)) := do
  let rs ← Parallel.parMapIO required fun k => do pure (k, ← podCmdOf k ns "stats")
  -- TEST SEAM (FLARE_TEST_WINDOW_HINT_REPLACED_FILE, unset in production: one getEnv): while the
  -- file exists the first required participant answers as another pod would (once: the file is removed)
  match ← IO.getEnv "FLARE_TEST_WINDOW_HINT_REPLACED_FILE" with
  | some f =>
    if ← System.FilePath.pathExists f then
      try IO.FS.removeFile f catch _ => pure ()
      IO.eprintln "[flare-operator] TEST SEAM: the first required participant answers as ANOTHER pod (FLARE_TEST_WINDOW_HINT_REPLACED_FILE)"
      pure (rs.map fun (k, r) => if k == (rs.head?.map (·.1)).getD "" then (k, some "STAT pod_uid replaced-by-test\r\nEND\r\n") else (k, r))
    else pure rs
  | none => pure rs

/-- (a) The participants of this V2 are shown to be the pods fixed before V1
    (`WindowApi.participantsStand`: every required key is in the fixed set and
    its reply names the fixed pod UID): the V2 send takes the list fixed before
    V1 (`hintUseRef`). A replaced, missing or unknown participant: the hint is
    dropped, the send lists the pods, and the answer is `false` — the caller
    does not take the fast commit (the full gates run). -/
def windowHintDecide (tag : String) (replies : List (String × Option String)) : IO Bool := do
  match ← windowHintRef.get with
  | none =>
    hintUseRef.set false
    pure false
  | some h =>
    match WindowApi.participantsStand h.parts replies with
    | none =>
      hintUseRef.set true
      hintVerifiedRef.set (replies.map (·.1))
      IO.eprintln s!"[flare-operator] {tag}: WINDOW HINT: the required participants {replies.map (·.1)} are the pods fixed before V1; V2 is sent on that list"
      pure true
    | some why =>
      hintUseRef.set false
      hintVerifiedRef.set []
      windowHintRef.set none
      IO.eprintln s!"[flare-operator] {tag}: WINDOW HINT not used: {why}; the send lists the pods and the full gates run"
      pure false

/-- The window closes: the account is logged and the hint is dropped. -/
def windowClosed (tag : String) : IO Unit := do
  WindowApiLog.closeWindow tag
  hintUseRef.set false
  hintVerifiedRef.set []
  windowHintRef.set none

/-- (a) Just before V1: the participants the handover was decided for (the
    successor and the old master, by the pod UIDs the ledger entry recorded)
    are the pods the list taken right before V1 shows. Not so (replaced or
    missing): the hint is dropped and the partition takes no fast commit (the
    full gates run in the window). -/
def windowHintBeforeV1 (entries : List Handover.Entry) : IO Unit := do
  let h? ← windowHintRef.get
  for x in entries do
    let expected : List (String × String) :=
      [(x.successor, Handover.bindingUid x.successorBinding)]
      ++ (if x.oldUid.isEmpty then [] else [(x.oldMaster, x.oldUid)])
    let bad := match h? with
      | none => some "no participant set could be fixed from the list taken before V1"
      | some h => WindowApi.beforeV1 h.parts (expected.filter fun (_, u) => !u.isEmpty)
    if let some why := bad then
      windowNoFastRef.modify (· ++ [x.partition])
      windowHintRef.set none
      hintUseRef.set false
      IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: WINDOW HINT: {why}; the window takes no fast commit and lists the pods (the full gates run)"

/-- the partition's window takes no fast commit (see `windowHintBeforeV1`) -/
def windowNoFast (partition : Nat) : IO Bool := do
  pure ((← windowNoFastRef.get).contains partition)

/-- The pod UID, boot id and copy id of `key` as read now (`uid|boot|copy`,
    the entry's binding strings); none when the pod or any part is missing. -/
def contBinding (pods : List Bridge.PodInfo) (k : String) (out : Option String) : Option String :=
  match pods.find? (·.toNodeKey == k), out with
  | some p, some o =>
    let b := PromotionEvidence.bindingOf (some p.uid) (some o)
    if b.complete then some (handoverBinding b) else none
  | _, _ => none

/-- One prepared replica read fresh (binding, pending, epoch, master_id,
    node_map_version). -/
def contReading (pods : List Bridge.PodInfo) (k ns : String) : IO HandoverDrive.Reading := do
  let out ← podCmdOf k ns "stats"
  pure { binding := contBinding pods k out, pending := out.bind (statRest · "history_pending"),
         epoch := out.bind (statStr · "rocksdb_source_epoch"),
         masterId := out.bind (statStr · "rocksdb_master_id"),
         version := out.bind (statNat · "node_map_version") }

/-- The last reason logged per partition for the placeholder drain (a line only
    when it changes). -/
initialize placeholderDrainLogRef : IO.Ref (List (Nat × String)) ← IO.mkRef []

/-- The one-map drain of a terminating, still reachable old master that is only
    the partition's Master/Down placeholder (`HandoverDrive.placeholderDrainWhy`):
    for every Active slave of such a partition, `none` = proven against the old
    master on this read, `some why` = not (yet). The old master's own `stats`
    and the replica's are read here; the candidate's class is judged with the
    placeholder not counting as a master (`handoverSuccessorClass`, as the
    handover's own precheck). Nothing here promotes: the proof is only the
    reason the drain may take the replica, which the commit then reads again
    (the class, the binding, the history intent). `held` = nodes under a
    ledger's hold (a replica repair pending is not accepted). -/
def placeholderDrainReadings (cs : FlareClusterState) (pods : List Bridge.PodInfo) (ns : String)
    (held : List String) : IO (List (String × Option String)) := do
  let mut out : List (String × Option String) := []
  for (ok, old) in cs.nodeMap do
    if old.role != FlareRole.Master || old.state != FlareState.Down || old.partition < 0 then continue
    -- the old master's pod is listed and terminating (alive inside its preStop
    -- window): any other placeholder is the failover's, never this drain's
    match pods.find? (·.toNodeKey == ok) with
    | none => continue
    | some op =>
      if !op.terminating then continue
      let oldOut ← podStatsOf ok ns
      let src : HistoryContinuation.SourceObs := {
        latestSeq := oldOut.bind (statNat · "rocksdb_latest_sequence_number"),
        epoch := oldOut.bind (statStr · "rocksdb_source_epoch"),
        masterId := oldOut.bind (statStr · "rocksdb_master_id"),
        boot := oldOut.bind (statNat · "reconstruction_boot_id") }
      let oldRole := oldOut.bind (statStr · "own_role")
      let readyK := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
      for (k, n) in cs.nodeMap do
        if n.role != FlareRole.Slave || n.state != FlareState.Active || n.partition != old.partition then continue
        let succOut ← podStatsOf k ns
        let cls ← handoverSuccessorClass cs k succOut
        let classOk := PromotionEvidence.handoverCommitAllows cls
        let sts := (succOut.map PromotionEvidence.parseStats).getD {}
        let fs := succOut.bind (statStr · "repl_follow_state")
        let bnd := contBinding pods k succOut
        let r : HistoryContinuation.ReplicaObs := {
          key := k, bindingAtStart := bnd, bindingNow := bnd,
          cursor := succOut.bind (statNat · "rocksdb_repl_last_lsn"), followState := fs,
          needsRebuild := fs == some "needs_rebuild",
          epoch := succOut.bind (statStr · "rocksdb_source_epoch"), masterId := succOut.bind (statStr · "rocksdb_master_id"),
          inFlightFromOld := oldOut.bind (statDest · "proxy_write_in_flight" k),
          activeSlave := true, ready := readyK.contains k, r3Eligible := classOk,
          partialCopy := sts.copyPartial == some 1, quarantined := sts.quarantined == some 1,
          repairPending := held.contains k }
        let why := HandoverDrive.placeholderDrainWhy oldRole classOk src r
        let line := match why with
          | none => s!"[flare-operator] PLACEHOLDER DRAIN p{old.partition}: {k} ({cls.label}) is proven against the terminating old master {ok} (not the master any more, its last sequence is the copy's cursor, same epoch and master_id, nothing in flight): the one-map drain may take it"
          | some w => s!"[flare-operator] PLACEHOLDER DRAIN p{old.partition}: {k} ({cls.label}) is not accepted against the terminating old master {ok} yet: {w}"
        let prev := (← placeholderDrainLogRef.get).lookup old.partition.toNat
        if prev != some line then
          IO.eprintln line
          placeholderDrainLogRef.modify fun l => (old.partition.toNat, line) :: l.filter (·.1 != old.partition.toNat)
        out := out ++ [(k, why)]
  return out

/-- Did the promoting map the successor was armed for (`av`) reach it? The
    broadcast of a version is recorded when it STARTS; the versions every pod
    confirmed are recorded apart. A version that started but was not confirmed
    may have missed the successor (its delivery failed or was delayed, and the
    live map moved on), so the successor itself is read: `history_pending`
    and `node_map_version` (HandoverDrive.armedDelivery). Only a successor that
    still holds its pending record unarmed for `av`, or below `av`, did not
    get it. A successor with no pending record committed (flared removes the
    record on the commit and refuses any later arm with `refused:no_pending`):
    that is NOT an unsent map, nothing is armed or sent again. Unreadable (two
    tries): left as sent, as before. -/
def armedSendReached (pods : List Bridge.PodInfo) (ns : String) (x : Handover.Entry) (av : Nat) : IO Bool := do
  let started ← broadcastVersionsRef.get
  let confirmed ← confirmedBroadcastsRef.get
  let mut rd : Option HandoverDrive.Reading := none
  if started.contains av && !confirmed.contains av then
    for i in [0:2] do
      if rd.isNone then
        if i > 0 then IO.sleep 200
        let r ← contReading pods x.successor ns
        if r.pending.isSome then rd := some r
    let seen := match rd with
      | some r => s!"{reprStr (HandoverDrive.armedDelivery x.hid av r)} (pending {r.pending.getD "?"}, map v{r.version.getD 0})"
      | none => "unreadable (left as sent)"
    IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the promoting map v{av} was broadcast but not confirmed by every pod; the successor {x.successor} reads: {seen}"
  pure (HandoverDrive.armedSendDelivered x.hid av started confirmed rd)

/-- THE SUCCESSOR HOLD (review decision, option B; the hook of
    `successorHoldRef`, asked by every full and targeted send of a node map).
    The node keys a send of `version` leaves out: the successors of the
    continuations in `promoting` whose armed send is not confirmed applied BY
    THE SUCCESSOR ITSELF (HandoverDrive.holdVerdict). The ledger is the
    persisted `status.handovers` (the operator reads it back after a restart
    or a leader change, and publication waits for it: `v2Gate`), so the hold
    is derived, not remembered. A successor that is not readable stays held.
    Delay is the cost; nothing here falls back to an ordinary promotion. -/
def successorHolds (ns : String) (version : Nat) : IO (List String) := do
  if !(← historyContinuationOn) then return []
  let cfg : Handover.Config := { continuation := true }
  let now ← IO.monoMsNow
  let ents := (← handoverRef.get).entries
  let own ← handoverOwnSendsRef.get
  let mut readings : List (String × HandoverDrive.Reading) := []
  for k in (HandoverDrive.holdReadKeys cfg now ents own version).eraseDups do
    let r ← contReading [] k ns
    if r.pending.isSome then readings := readings ++ [(k, r)]
  let held := HandoverDrive.heldSuccessors cfg now ents own readings version
  for e in ents do
    let rd := readings.lookup e.successor
    match HandoverDrive.holdVerdict cfg now e (own.contains (e.successor, version)) version rd with
    | .notHeld => pure ()
    | v =>
      let seen := match rd with
        | some r => s!"pending {r.pending.getD "?"}, map v{r.version.getD 0}"
        | none => "not read"
      IO.eprintln s!"[flare-operator] SUCCESSOR HOLD p{e.partition}: send of v{version} to {e.successor}: {reprStr v} (successor reads: {seen})"
  pure held

/-- The successors held by the persisted ledger alone (no reading): the pass
    does not re-send the map for their sake while they are held. -/
def heldSuccessorKeys : IO (List String) := do
  if !(← historyContinuationOn) then return []
  let cfg : Handover.Config := { continuation := true }
  pure (HandoverDrive.holdKeysPersisted cfg (← IO.monoMsNow) (← handoverRef.get).entries)

/-- Runs the handover's own publish with the sends it makes to its successors
    named (they are the one map a held successor is sent). -/
def withOwnSends {α : Type} (xs : List (String × Nat)) (act : IO α) : IO α := do
  handoverOwnSendsRef.set xs
  broadcastFirstKeysRef.set (xs.map (·.1))
  try act finally
    handoverOwnSendsRef.set []
    broadcastFirstKeysRef.set []

/-- Runs a publish with the window's required participants named
    (`broadcastRequiredRef`: the send ends on their answers). -/
def withRequired {α : Type} (ks : Option (List String)) (act : IO α) : IO α := do
  broadcastRequiredRef.set ks
  try act finally broadcastRequiredRef.set none

/-- The pass, once per pass and only while a send was withheld from a held
    successor (`heldBackRef`): reads the successor again (one `stats` per held
    successor, no broadcast) and, once nothing holds it back any more — it
    confirmed it applied the armed version, or the handover left `promoting`
    (done, aborted, rolled back) or its pending record expired — owes it the
    live map: the pending flag is set, so the next send of the pass publishes
    it to every pod. While it is still held nothing is sent for its sake, so
    the hold costs one read per pass, not a re-broadcast. -/
def releaseHeldBack (stateRef : IO.Ref FlareClusterState) (pendingBroadcastRef : IO.Ref (Option Nat))
    (ns : String) : IO Unit := do
  let some hb ← heldBackRef.get | return
  let live := (← stateRef.get).nodeMapVersion
  let held ← successorHolds ns live
  if held.isEmpty then
    heldBackRef.set none
    pendingBroadcastRef.modify fun p => some (p.getD live)
    IO.eprintln s!"[flare-operator] SUCCESSOR HOLD RELEASED: nothing holds a successor back any more (applied, or the handover left promoting, or its pending record expired); v{live} (v{hb} was withheld) is published to every pod now"

/-- TEST SEAM (FLARE_TEST_ARMED_DROP_DIR, a directory in the operator's
    container; unset in production: one getEnv). When `<dir>/arm` exists and
    this tick's promoting full send armed a successor, the arm file is
    consumed and the NEXT full broadcast does not send to that successor (one
    version only: the delivery to it is lost, the broadcast is unconfirmed).
    `armedDropAdvance` then moves the live map by one version, as a
    registration's commit does (the version moves, the content does not), and
    writes `<dir>/dropped` (the proof the broadcast went out without the
    successor and the map moved after it). -/
def armedDropArm (successors : List String) : IO (Option String) := do
  match ← IO.getEnv "FLARE_TEST_ARMED_DROP_DIR" with
  | none => pure none
  | some dir =>
    let arm : System.FilePath := dir ++ "/arm"
    if !(← arm.pathExists) then pure none
    else
      try IO.FS.removeFile arm catch _ => pure ()
      broadcastDropKeysRef.set successors
      IO.eprintln s!"[flare-operator] TEST SEAM: the next full broadcast skips the armed successor {successors} (FLARE_TEST_ARMED_DROP_DIR)"
      pure (some dir)

def armedDropAdvance (stateRef : IO.Ref FlareClusterState) (dir : String) (armed : List (Nat × Nat))
    (crName ns : String) (successors : List String) : IO Unit := do
  broadcastDropKeysRef.set []
  let v ← stateRef.modifyGet fun cur => (cur.nodeMapVersion + 1, { cur with nodeMapVersion := cur.nodeMapVersion + 1 })
  try IO.FS.writeFile (dir ++ "/dropped") s!"{armed}\n" catch _ => pure ()
  IO.eprintln s!"[flare-operator] TEST SEAM: the promoting map {armed} went out WITHOUT the successor and the live map advanced to v{v} after it (a registration's effect)"
  -- `<dir>/newer`: the advanced (newer) map is then OFFERED to the successor
  -- alone, as a pass's broadcast would reach it before the operator armed it
  -- again: a map above its armed version, naming it master. Without the hold
  -- the successor takes the ordinary promotion on it (history_on_promotion
  -- commits on the exact armed version only: 48488183997). The successor hold
  -- must block it; the line records what the successor itself reads after.
  let newer : System.FilePath := dir ++ "/newer"
  if ← newer.pathExists then
    try IO.FS.removeFile newer catch _ => pure ()
    let st ← stateRef.get
    let ok ← broadcastTopologyToPods crName ns st.nodeMapVersion st.getNodes successors
    for k in successors do
      let r ← contReading [] k ns
      IO.eprintln s!"[flare-operator] TEST SEAM: the newer map v{st.nodeMapVersion} was offered to the successor {k} alone (sent={ok}); the successor reads map v{r.version.getD 0}, pending {r.pending.getD "?"}"

/-- close lines of the rollback windows whose ledger record is not persisted yet -/
initialize pendingCloseRef : IO.Ref (List String) ← IO.mkRef []
/-- WAL pins of finished continuations still to release (memory only: the
    pin's own deadline and the free-space floor release it after a restart). -/
initialize releaseDueRef : IO.Ref (List HandoverDrive.ReleaseDue) ← IO.mkRef []
/-- hids whose consumed break-glass was finished (approval id recorded,
    annotations removed) by this process -/
initialize fenceFinishedRef : IO.Ref (List String) ← IO.mkRef []

/-- `wal_pin release <hid>` to the new master once every continued replica's
    cursor passed S (idempotent: `already` is as good as `released`). -/
def runWalPinReleases (ns : String) : IO Unit := do
  let due ← releaseDueRef.get
  if due.isEmpty then return
  let now ← IO.monoMsNow
  let mut keep : List HandoverDrive.ReleaseDue := []
  for d in due do
    if now >= d.untilMs then
      IO.eprintln s!"[flare-operator] WAL PIN {d.hid}: not released by the operator in time; flared's own deadline releases it"
      continue
    let mut cursors : List (String × Option Nat) := []
    for k in d.prepared do
      cursors := cursors ++ [(k, (← podCmdOf k ns "stats").bind (statNat · "rocksdb_repl_last_lsn"))]
    if HistoryContinuation.releaseReady d.seq d.prepared cursors then
      match ← podCmdOf d.master ns (HandoverDrive.releaseCmd d.hid) with
      | some r =>
        let res := HandoverDrive.statLine r "wal_pin_result"
        if res == some "released" || res == some "already" then
          IO.eprintln s!"[flare-operator] WAL PIN {d.hid}: released on {d.master} ({res.getD ""}); every continued replica is past S={d.seq}"
        else
          IO.eprintln s!"[flare-operator] WAL PIN {d.hid}: release answered {res.getD "nothing"}; retried"
          keep := keep ++ [d]
      | none => keep := keep ++ [d]
    else keep := keep ++ [d]
  releaseDueRef.set keep

/-- `history discard <hid>` to every pod in `keys` (idempotent; a pending
    that is not there answers a refusal, which is fine). -/
def discardHistory (ns hid : String) (keys : List String) : IO Unit := do
  for k in keys.eraseDups do
    let r ← podCmdOf k ns (HandoverDrive.discardCmd hid)
    IO.eprintln s!"[flare-operator] HISTORY CONTINUATION: discard {hid} on {k}: {(r.bind HandoverDrive.historyResult).getD "unreadable"}"

/-- The durable handover entries a window scope is bound to (partition, attempt, phase, handover
    id): every entry that is not closed. -/
def hoScopeEntries (entries : List Handover.Entry) : List LeaseView.ScopeEntry :=
  entries.filterMap fun e =>
    -- `requested` is not in a window yet (nothing has been demoted); a closed entry is not either
    if e.phase == .requested || e.phase == .done || e.phase == .aborted then none
    else some (e.partition, e.attempt, e.phase.toString,
      if e.hid.isEmpty then HistoryContinuation.handoverId e.partition e.attempt e.demotedMs else e.hid)

/-- The tick's working copy of a handover reaches `now` FORWARD from the phase `durable` its persisted
    entry is in, with no status write between (demoting → draining → preparing → committingReplicas
    → promoting; draining → promoting without continuation; demoting … committingReplicas →
    rollingBack). The same phase counts. A copy BEHIND its durable entry (a stale caller), or a
    closed or `requested` phase, does not. -/
def hoPhaseAdvancesFrom (durable now : Handover.Phase) : Bool :=
  let rank : Handover.Phase → Option Nat
    | .demoting => some 1 | .draining => some 2 | .preparing => some 3
    | .committingReplicas => some 4 | .promoting => some 5 | _ => none
  if durable == now then durable != .requested && durable != .done && durable != .aborted
  else if now == .rollingBack then (rank durable).any (· ≤ 4)
  else match rank durable, rank now with
    | some d, some n => d < n
    | _, _ => false

/-- The scope entries a window fence names for the handover `e` it acts for. `e` itself when the
    scope covers it. Otherwise, when `e` is the tick's working copy of a persisted entry of the SAME
    handover (partition, attempt, handover id) and has only moved forward from it in this tick, the
    persisted entry: the scope is bound to what is durable, and within one tick the copy advances
    (demoting → draining → preparing) before the next status write. A caller of another handover,
    or one behind its durable entry, names `e` and reads the lease. -/
def hoCallerEntries (sc : Option LeaseView.Scope) (durable : List Handover.Entry) (e : Handover.Entry) :
    List LeaseView.ScopeEntry :=
  let mine := hoScopeEntries [e]
  if LeaseView.scopeCovers sc mine then mine
  else match mine with
    | [(p, a, _, hid)] =>
      let same := fun (y : Handover.Entry) => match hoScopeEntries [y] with
        | [(p', a', _, hid')] => p' == p && a' == a && hid' == hid && hoPhaseAdvancesFrom y.phase e.phase
        | _ => false
      match durable.find? same with
      | some y => hoScopeEntries [y]
      | none => mine
    | _ => mine

/-- The fast loop renews the lease itself (in series with its steps) 2 s after its last renew,
    unless the keeper's view stands for the handovers in a window now (it is renewed beside the
    loop and proves the lease). -/
def hoFastRenewDue (nowMs renewedMs : Nat) (viewStands : Bool) : Bool :=
  nowMs ≥ renewedMs + 2000 && !viewStands

/-- `hoCallerEntries` on the bound window scope and the persisted ledger now. -/
def hoCaller (e : Handover.Entry) : IO (List LeaseView.ScopeEntry) :=
  return hoCallerEntries (← Bridge.windowScopeRef.get) (← handoverDurableRef.get).entries e

end FlareOperator

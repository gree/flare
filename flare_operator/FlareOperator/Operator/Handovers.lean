/-
  Operator/Handovers.lean - the ordered handover drive (runHandovers),
  history continuation (prepare / arm / release) and the successor
  checks, split out of Main.lean.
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
  let leaderEpoch ← match ← Bridge.leaseViewEpoch identity with
    | some ep => pure ep
    | none =>
    match ← Bridge.leaseStandingNow identity with
    | some l => pure l.transitions
    | none =>
      match ← Bridge.getLease leaseName ns with
      | .ok l => pure (if l.holderIdentity == identity && !l.expired then l.transitions else 0)
      | .error _ => pure 0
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

-- ═══════════════════════════════════════════════════════════════════════
-- THE 100 MS WINDOW (docs/design-handover-window-100ms.md, revision 3; the
-- node side: docs/handover-window-flared.md). Off unless
-- FLARE_OPERATOR_HANDOVER_WINDOW=on (and the history continuation is on):
-- then a handover whose participants all speak the window's lines runs
--   pre-window  : lease, leader generation (CAS of the ledger), the ConfigMap
--                 fence, `fence_install` barrier, `open` on the successor and
--                 the replicas, the old master's identity and counters
--   window      : V1 → fence_report → re-validation → seal (successor, then
--                 the replicas in parallel) → V2
--   after       : the ordinary promoting steps
-- and every other handover (a participant without the operations) keeps the
-- legacy sequence. The pure decisions are StateMachine/HandoverWindowProto.lean.
-- ═══════════════════════════════════════════════════════════════════════

/-- This process's leader generation (0 = none won yet). -/
initialize windowGenRef : IO.Ref Nat ← IO.mkRef 0
/-- (wall ms, mono ms) taken together before the window: flared's wall-clock
    deadlines are computed from it without a `date` call inside the window. -/
initialize windowAnchorRef : IO.Ref (Nat × Nat) ← IO.mkRef (0, 0)
/-- partition → (first ms the successor was silent, last alert ms) -/
initialize windowSilentRef : IO.Ref (List (Nat × (Nat × Nat))) ← IO.mkRef []

/-- how long an `open` record lives before flared drops it by itself (design
    §3.3: shorter than the handover's own deadline: a stale open must not
    block the partition's next handover for long) -/
def windowOpenTtlMs : Nat := 30000

/-- TEST SEAM (FLARE_TEST_WINDOW_PAUSE_DIR, unset in production): the E2E's
    stand-in for a stopped leader. When `<dir>/pause-<name>` exists the drive
    writes `<dir>/reached-<name>` and waits (≤ 120 s) for the pause file to
    disappear; the test starts the next leader meanwhile (S-F0..S-F5). -/
def windowSeam (name : String) : IO Unit := do
  match ← IO.getEnv "FLARE_TEST_WINDOW_PAUSE_DIR" with
  | none => pure ()
  | some dir =>
    let pause : System.FilePath := s!"{dir}/pause-{name}"
    if ← pause.pathExists then
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: paused at {name}"
      try IO.FS.writeFile s!"{dir}/reached-{name}" "1" catch _ => pure ()
      let t0 ← IO.monoMsNow
      while (← pause.pathExists) && (← IO.monoMsNow) < t0 + 120000 do
        IO.sleep 20
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: resumed from {name}"

/-- TEST SEAM (FLARE_TEST_WINDOW_PAUSE_DIR, unset in production): while
    `<dir>/fail-<name>` exists the named step of the leader's own window fails
    as a real failure would (`seal`: the successor is not sealed;
    `promotion`: the promotion gates refuse V2) — the leader's own in-window
    rollback (S-F6). -/
def windowFailSeam (name : String) : IO Bool := do
  match ← IO.getEnv "FLARE_TEST_WINDOW_PAUSE_DIR" with
  | none => pure false
  | some dir =>
    let f : System.FilePath := s!"{dir}/fail-{name}"
    let on ← f.pathExists
    if on then
      -- one shot: the re-handover's fresh window must not fail the same way
      try IO.FS.removeFile f catch _ => pure ()
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: {name} fails (fail-{name}, once)"
    pure on

/-- Set when the ledger object did not keep a generation this process won
    (the field is pruned, or the object is not writable that way): the window
    is not used any more in this process — every handover takes the legacy
    sequence at once (an ordered handover, never a failover). A restart
    (a fixed CRD) tries again. -/
initialize windowLedgerBrokenRef : IO.Ref (Option String) ← IO.mkRef none

/-- The leader generation: this process's, or a new one won by a CAS of the
    ledger object (`status.handoverFence`). A lost CAS is re-read and retried
    with the bounded back-off of `WindowProto.genRetry`; none = not won this
    tick (nothing was sent; the handover stays as it was). -/
def windowEnsureGen (crName ns identity : String) : IO (Option Nat) := do
  let g ← windowGenRef.get
  if g > 0 then return some g
  let mut attempt := 0
  for _ in [0:WindowProto.genAttemptsMax] do
    match ← Bridge.readFenceGen crName ns with
    | .error e =>
      IO.eprintln s!"[flare-operator] WINDOW: the generation could not be read ({e})"
      return none
    | .ok (cur, rv) =>
      let want := WindowProto.nextGen cur
      match ← Bridge.casFenceGen crName ns rv want identity with
      | .ok true =>
        -- read back what the CAS wrote: a generation the stored object does
        -- not carry cannot fence a single ledger write
        match ← Bridge.readFenceGen crName ns with
        | .error e =>
          IO.eprintln s!"[flare-operator] WINDOW: the generation written could not be read back ({e}); left for the next tick"
          return none
        | .ok (back, _) =>
          match WindowProto.readbackOf want back with
          | .persisted =>
            windowGenRef.set want
            IO.eprintln s!"[flare-operator] WINDOW: leader generation {want} won (attempt {attempt + 1}, previous {cur})"
            return some want
          | .lost back =>
            IO.eprintln s!"[flare-operator] WINDOW: generation {want} was overtaken (stored {back}); left for the next tick"
            return none
          | .notPersisted back =>
            let why := s!"generation {want} was written but reads back {back}: status.handoverFence is not kept by the FlareCluster CRD (pruned?)"
            windowLedgerBrokenRef.set (some why)
            IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: {why}; the window is NOT used by this process, handovers take the legacy sequence"
            return none
      | .ok false =>
        match WindowProto.genRetry identity attempt cur with
        | some (_, delay) =>
          IO.eprintln s!"[flare-operator] WINDOW: generation CAS lost (stored {cur}); retry {attempt + 2} in {delay} ms"
          attempt := attempt + 1
          IO.sleep delay.toUInt32
        | none =>
          IO.eprintln s!"[flare-operator] WINDOW: generation CAS lost {attempt + 1} times; left for the next tick"
          return none
      | .error e =>
        IO.eprintln s!"[flare-operator] WINDOW: generation CAS outcome unknown ({e}); re-read next tick"
        return none
  return none

/-- This leader was superseded (a participant, the ledger or the ConfigMap
    carries a larger generation): the process forgets its generation and
    stops window work; the next window handover wins a new one only if the
    lease still holds. -/
def windowSuperseded (why : String) : IO Unit := do
  windowGenRef.set 0
  Bridge.configMapFenceGenRef.set 0
  IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: this leader was superseded ({why}); no further window operation is sent under its generation"

/-- `fence_install g` on `keys` (parallel); the barrier's verdict. -/
def windowInstall (ns : String) (g : Nat) (required keys : List String) :
    IO (WindowProto.Barrier × List (String × WindowProto.Install)) := do
  let rs ← parMap keys fun k => do
    pure (k, WindowProto.installOf (← podCmdOf k ns (WindowProto.fenceInstallCmd g)))
  pure (WindowProto.barrierDecision required rs, rs)

/-- One attempt of the register-time install: the ledger's current generation
    on the node `key` (`fence_install`). -/
def registerInstallOnce (crName ns key : String) : IO WindowProto.RegisterInstall := do
  match ← Bridge.readFenceGen crName ns with
  | .error e =>
    IO.eprintln s!"[flare-operator] WINDOW: register-time install on {key}: the generation could not be read ({e.take 120})"
    return .retry
  | .ok (g, _) =>
    if g == 0 then return .skip
    let reply ← podCmdOf key ns (WindowProto.fenceInstallCmd g)
    let r := WindowProto.registerInstallStep g reply
    if r == .done then
      IO.eprintln s!"[flare-operator] WINDOW: generation {g} installed on the registering node {key}"
    return r

/-- A node that registers (`node add`) holds the ledger's current generation
    before it takes part: a node recreated on an empty volume starts at 0 and
    would otherwise accept an old leader's `fence_install`. The first attempt
    is waited for (at most `waitMs`, then the registration is answered); the
    node may still be starting, so the attempts go on in the background
    (every 2 s, at most 90 s). -/
def registerInstall (crName ns key : String) (waitMs : Nat := 5000) : IO Unit := do
  let t ← IO.asTask (prio := .dedicated) do
    for i in [0:45] do
      match ← registerInstallOnce crName ns key with
      | .retry => IO.sleep 2000
      | _ => return
      if i + 1 == 45 then
        IO.eprintln s!"[flare-operator] WINDOW: the current generation could not be installed on {key} (no answer in 90 s)"
  let t0 ← IO.monoMsNow
  while !(← IO.hasFinished t) && (← IO.monoMsNow) < t0 + waitMs do
    IO.sleep 20

/-- The result of the pre-window steps. -/
inductive WindowPre where
  /-- all steps done: the entry carries the generation, hid, E', the opened replicas -/
  | ready (e : Handover.Entry)
  /-- a participant does not speak the window (or an identity is unreadable): the legacy sequence -/
  | legacy (why : String)
  /-- not now (a read, the lease, the CAS or an answer is missing): asked again next tick -/
  | wait (why : String)
  /-- superseded: stop -/
  | stopped

/-- `discard` on `keys` under `g` (parallel): the successor's answer first
    decides whether V1' may go (`WindowProto.mayRollBackMap`), the others are
    best effort. Returns the successor's result. -/
def windowDiscard (ns : String) (e : Handover.Entry) (g : Nat) (others : List String) : IO WindowProto.Res := do
  let line := WindowProto.discardLine g e.hid
  let rs ← parMap (e.successor :: others.eraseDups.filter (· != e.successor)) fun k => do
    pure (k, ← podCmdOf k ns line)
  for (k, r) in rs do
    IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: discard on {k}: {((r.bind HandoverDrive.historyResult)).getD "unreadable"}"
  match rs.lookup e.successor with
  | some r => pure (WindowProto.classify r)
  | none => pure .unreadable

/-- The alert of a successor that does not answer (design open item iii):
    CRITICAL line + Event once it has been silent for `successorSilentAlertMs`,
    repeated every `successorAlertRepeatMs`. `answered` clears it. -/
def windowSuccessorSilence (crName ns : String) (partition : Nat) (answered : Bool) (why : String) : IO Unit := do
  let now ← IO.monoMsNow
  let cur ← windowSilentRef.get
  if answered then
    windowSilentRef.set (cur.filter (·.1 != partition))
  else
    let (since, last) := (cur.lookup partition).getD (now, 0)
    if WindowProto.successorAlertDue (now - since) last now then
      IO.eprintln s!"[flare-operator] CRITICAL: WINDOW p{partition}: the successor has not answered for {now - since} ms ({why}); the old master is fenced and V1' is NOT sent until the successor's discard is confirmed — the partition has no master"
      Bridge.emitEvent crName ns "FlareHandoverSuccessorUnreachable" s!"p{partition}: the successor does not answer for {now - since} ms; the master-absent window is open ({why})" true
      windowSilentRef.set ((partition, (since, now)) :: cur.filter (·.1 != partition))
    else if (cur.lookup partition).isNone then
      windowSilentRef.set ((partition, (since, last)) :: cur)

/-- THE OPEN of a window (successor, then the replicas in parallel) under the
    generation `g`, whose `fence_install` barrier has passed: a fresh handover
    id from the entry's attempt and demote time, E' minted by the successor's
    open. Shared by the pre-window steps and by a taking-over leader that
    re-handovers (`windowTakeover`: the old master is Terminating). -/
def windowOpenAll (ns identity leaseName : String) (e : Handover.Entry) (g : Nat) (pods : List Bridge.PodInfo)
    (pre : WindowProto.Pre) (replicas : List String) (statOf : String → Option String) : IO WindowPre := do
  let tag := s!"WINDOW p{e.partition}"
  let hid := HistoryContinuation.handoverId e.partition e.attempt e.demotedMs
  if !(HandoverDrive.safeArg hid && HandoverDrive.safeArg e.successor) then
    return .wait "an identifier is not safe to send"
  -- the anchor for flared's wall-clock deadlines
  let wall ← Bridge.wallMs
  let mono ← IO.monoMsNow
  windowAnchorRef.set (wall, mono)
  -- the lease's generation (flared requires a non-zero one on the successor's open)
  let leaderEpoch ← match ← Bridge.leaseViewEpoch identity with
    | some ep => pure ep
    | none =>
    match ← Bridge.leaseStandingNow identity with
    | some l => pure l.transitions
    | none =>
      match ← Bridge.getLease leaseName ns with
      | .ok l => pure (if l.holderIdentity == identity && !l.expired then l.transitions else 0)
      | .error _ => pure 0
  if leaderEpoch == 0 then return .wait "the lease's generation is unreadable"
  let succUid := ((pods.find? (·.toNodeKey == e.successor)).map (·.uid)).getD ""
  let oa : WindowProto.OpenArgs := {
    role := "successor", hid, gen := g, partition := e.partition, successor := e.successor,
    deadlineMs := wall + windowOpenTtlMs, leftMasterId := pre.oldMasterId, leftIncarnation := pre.oldIncarnation,
    leaderEpoch, podUid := succUid }
  if !oa.safe then return .wait "an identifier of the open line is not safe to send"
  let sr ← stepTimed tag "open on the successor" (podCmdOf e.successor ns (WindowProto.openCmd oa))
  let succRes := WindowProto.classify sr
  let some srec := (match succRes with | .ok _ => sr.bind WindowProto.parseRec | _ => none)
    | match succRes with
      | .stale => do windowSuperseded "the successor refused open: stale_leader"; return .stopped
      | r => do
        let _ ← windowDiscard ns { e with hid, gen := g } g replicas
        return .wait s!"the successor's open was not accepted ({repr r})"
  if srec.toEpoch.isEmpty then return .wait "the successor's open did not return E'"
  -- the replicas, in parallel (E' from the successor; their own epoch and incarnation)
  let opened ← stepTimed tag s!"open on {replicas.length} replica(s)" do
    parMap replicas fun k => do
      let out := statOf k
      match out.bind (statStr · "rocksdb_source_epoch"), out.bind (statStr · "rocksdb_incarnation"), contBinding pods k out,
            (pods.find? (·.toNodeKey == k)).map (·.uid) with
      | some fromEp, some inc, some b, some uid =>
        let ra : WindowProto.OpenArgs := { oa with
          role := "replica", fromEpoch := fromEp, toEpoch := srec.toEpoch, expectedIncarnation := inc, podUid := uid }
        if !ra.safe then pure (k, none)
        else
          let r ← podCmdOf k ns (WindowProto.openCmd ra)
          match WindowProto.classify r with
          | .ok _ => pure (k, some b)
          | other =>
            IO.eprintln s!"[flare-operator] {tag}: {k} did not open ({repr other}); it rebuilds"
            pure (k, none)
      | _, _, _, _ => pure (k, none)
  let openedOk : List (String × String) := opened.filterMap fun (k, b) => b.map fun bb => (k, bb)
  let lost := opened.filter (·.2.isNone) |>.map (·.1)
  if !lost.isEmpty then
    let _ ← parMap lost fun k => podCmdOf k ns (WindowProto.discardLine g hid)
  IO.eprintln s!"[flare-operator] {tag}: opened {e.successor} (E'={srec.toEpoch}) and {openedOk.map (·.1)} under generation {g}; hid {hid}"
  return .ready (WindowProto.afterOpen { e with successorBinding := e.successorBinding } g hid srec.toEpoch openedOk pre)


/-- THE PRE-WINDOW STEPS (before V1 is sent; time does not matter here). -/
def windowPre (crName ns identity leaseName : String) (st : FlareClusterState) (e : Handover.Entry)
    (pods : List Bridge.PodInfo) (repairDests : List String) : IO WindowPre := do
  let tag := s!"WINDOW p{e.partition}"
  let part? := st.partitionMap.find? (fun (i, _) => i == e.partition)
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let replicaKeys := match part? with
    | some (_, part) => part.slaves.filter fun k =>
        k != e.successor && k != e.oldMaster && readyKeys.contains k && !repairDests.contains k
          && (st.lookupNode k).any fun n => n.role == FlareRole.Slave && n.partition == Int.ofNat e.partition && n.state == FlareState.Active
    | none => []
  let keys := e.oldMaster :: e.successor :: replicaKeys
  let stats ← parMap keys fun k => do pure (k, ← podCmdOf k ns "stats")
  let statOf := fun (k : String) => (stats.lookup k).getD none
  -- migration: the old master and the successor must speak the window; a
  -- replica that does not is simply left out (it rebuilds)
  if !WindowProto.windowCapable [statOf e.oldMaster, statOf e.successor] then
    return .legacy "the old master or the successor does not report the window's operations and a pod UID"
  let podUidOk := fun (k : String) => match pods.find? (·.toNodeKey == k), (statOf k).bind (statStr · "pod_uid") with
    | some p, some u => !p.uid.isEmpty && p.uid == u
    | _, _ => false
  if !podUidOk e.oldMaster || !podUidOk e.successor then
    return .wait "the pod UID a participant reports differs from the API's (or is unreadable)"
  let replicas := replicaKeys.filter fun k => WindowProto.windowCapable [statOf k] && podUidOk k
  -- the old master's identity and counter totals: what the re-validation compares
  let some oldOut := statOf e.oldMaster | return .wait "the old master's stats are unreadable"
  let pre? : Option WindowProto.Pre := do
    let boot ← statNat oldOut "reconstruction_boot_id"
    pure { oldBoot := boot, oldMasterId := ← statStr oldOut "rocksdb_master_id",
           oldIncarnation := ← statStr oldOut "rocksdb_incarnation", oldEpoch := ← statStr oldOut "rocksdb_source_epoch",
           dropped := ← statNat oldOut "proxy_write_dropped", failed := ← statNat oldOut "proxy_write_failed" }
  let some pre := pre? | return .wait "the old master does not report its identity and forward counters"
  -- the lease, then the generation
  if let some why ← windowLedgerBrokenRef.get then return .legacy why
  -- a window is not opened on a lease that would not outlast it: the view must show the
  -- window's own bound on top of one action's (LeaseView rule 3)
  match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceNow leaseName ns identity HandoverWindow.windowBoundMs) with
  | .ok true => pure ()
  | _ => return .wait "the lease is not confirmed"
  windowSeam "after-lease"
  let some g ← windowEnsureGen crName ns identity
    | match ← windowLedgerBrokenRef.get with
      | some why => return .legacy why
      | none => return .wait "the leader generation was not won"
  match ← Bridge.installConfigMapGen s!"{crName}-node-map" ns g with
  | .ok true => pure ()
  | .ok false =>
    windowSuperseded "the node-map ConfigMap carries a larger fence-gen"
    return .stopped
  | .error err => return .wait s!"the node-map ConfigMap fence was not installed ({err})"
  -- the barrier
  let (verdict, _) ← stepTimed tag s!"fence_install g={g} on {keys.length} participant(s)" (windowInstall ns g [e.oldMaster, e.successor] (e.oldMaster :: e.successor :: replicas))
  match verdict with
  | .stop stored =>
    windowSuperseded s!"a participant has generation {stored} > {g}"
    return .stopped
  | .wait missing => return .wait s!"{missing} did not answer fence_install; the window does not begin"
  | .proceed dropped =>
    let replicas := replicas.filter fun k => !dropped.contains k
    if !dropped.isEmpty then IO.eprintln s!"[flare-operator] {tag}: {dropped} did not answer fence_install; they rebuild (left out of the continuation)"
    return ← windowOpenAll ns identity leaseName e g pods pre replicas statOf

/-- The in-window result. -/
inductive WindowSeq where
  | sealed (e : Handover.Entry)
  | rollBack (e : Handover.Entry)
  | stopped
  /-- nothing decided (V1 not applied yet / nothing readable): asked again -/
  | again

/-- THE WINDOW: fence_report → re-validation → seal (successor, then replicas
    in parallel). Everything it needs was read before the window; the only
    reads are the participants' answers. `liveV` is the live map's version
    (the records are armed for liveV + 1: V2). The caller commits and sends
    V2 on `.sealed`, and discards then sends V1' on `.rollBack`. -/
def windowSeq (ns : String) (e : Handover.Entry) (pods : List Bridge.PodInfo) (liveV : IO Nat)
    (now : Nat) : IO WindowSeq := do
  let tag := s!"WINDOW p{e.partition} {e.hid}"
  let g := e.gen
  let some pre := WindowProto.preOf e | return .rollBack (WindowProto.toRollBack e now "the pre-window evidence is missing from the entry")
  let some v1 := e.v1 | return .again
  let t0 ← IO.monoMsNow
  windowSeam "before-fence-report"
  -- the binding re-validation reads run beside the old master's report
  let bindTask ← IO.asTask (prio := .dedicated) do
    parMap (e.successor :: e.prepared.map (·.1)) fun k => do pure (k, contBinding pods k (← podCmdOf k ns "stats"))
  -- fence_report: V1 applied, no forward in flight, L — waited for on the node
  let mut repM : Option WindowProto.FenceRep := none
  let mut verdictAbort : Option String := none
  let mut spins := 0
  while repM.isNone && verdictAbort.isNone && spins < 400 do
    spins := spins + 1
    let r ← podCmdOf e.oldMaster ns (WindowProto.fenceReportCmd e.hid g e.partition v1 WindowProto.fenceWaitMs)
    match WindowProto.fenceVerdict r with
    | .ready x => repM := some x
    | .retry =>
      if (← IO.monoMsNow) - t0 > 4000 then verdictAbort := some "the old master was not fenced and drained within 4 s"
      else IO.sleep 2
    | .stop => windowSuperseded "fence_report: stale_leader"; return .stopped
    | .abort why => verdictAbort := some why
  let some rep := repM
    | return .rollBack (WindowProto.toRollBack e now (verdictAbort.getD "the old master was not fenced"))
  IO.eprintln s!"[flare-operator] {tag}: fenced at L={rep.latestSeq} after {(← IO.monoMsNow) - t0} ms"
  -- re-validation: the old master's report, the participants' bindings
  if let some why := WindowProto.revalidate pre rep then
    return .rollBack (WindowProto.toRollBack { e with winL := some rep.latestSeq } now s!"re-validation: {why}")
  let binds := match bindTask.get with | .ok b => b | .error _ => []
  if binds.isEmpty || (binds.lookup e.successor).bind id != some e.successorBinding then
    return .rollBack (WindowProto.toRollBack e now "re-validation: the successor's pod, process or copy changed (or is unreadable)")
  let changed := e.prepared.filter fun (k, b) => (binds.lookup k).bind id != some b
  let mut cur := e
  for (k, _) in changed do
    IO.eprintln s!"[flare-operator] {tag}: replica {k} changed (or is unreadable) since it opened; it leaves the continuation"
    cur := WindowProto.dropReplica cur k
  if !changed.isEmpty then
    let _ ← parMap (changed.map (·.1)) fun k => podCmdOf k ns (WindowProto.discardLine g e.hid)
  windowSeam "before-seal"
  if ← windowFailSeam "seal" then
    return .rollBack (WindowProto.toRollBack cur now "TEST SEAM: the successor's seal failed")
  -- seal: the successor first (S and master_id' are its), then the replicas
  let (wall0, mono0) ← windowAnchorRef.get
  let commitDeadline := wall0 + ((← IO.monoMsNow) - mono0) + 40000
  let armV := WindowProto.armVersionFor (← liveV)
  let succUid := ((pods.find? (·.toNodeKey == e.successor)).map (·.uid)).getD ""
  let sa : WindowProto.SealArgs := {
      hid := e.hid, gen := g, lastLsn := rep.latestSeq, leftMasterId := rep.masterId,
      leftIncarnation := rep.incarnation, waitMs := WindowProto.sealWaitMs, commitDeadlineMs := commitDeadline,
      armVersion := armV, podUid := succUid }
  if !sa.safe then return .rollBack (WindowProto.toRollBack cur now "an identifier of the seal line is not safe to send")
  let mut sealedRec : Option WindowProto.Rec := none
  let mut failure : Option String := none
  let mut silent := false
  while sealedRec.isNone && failure.isNone do
    let since := (← IO.monoMsNow) - t0
    if !WindowProto.sealInBudget since then
      failure := some "the successor's seal did not complete within the sealing budget"
    else
      let r ← podCmdOf e.successor ns (WindowProto.sealCmd { sa with waitMs := WindowProto.sealWaitFor since })
      match WindowProto.successorSealVerdict r with
      | .sealed rc => sealedRec := some rc
      | .rollback why => failure := some why
      | .stop => windowSuperseded "the successor refused seal: stale_leader"; return .stopped
      | .retry => silent := r.isNone; IO.sleep 2
  let some rc := sealedRec
    | return .rollBack (WindowProto.toRollBack cur now (failure.getD "the successor was not sealed"))
  IO.eprintln s!"[flare-operator] {tag}: successor sealed (S={rc.seq}, master_id'={rc.masterId}, E'={rc.toEpoch}) {(← IO.monoMsNow) - t0} ms after the fence"
  -- the replicas, in parallel; each retries inside the budget
  let ra := { sa with seq := some rc.seq, masterId := rc.masterId }
  let results ← parMap (cur.prepared.map (·.1)) fun k => do
    let uid := ((pods.find? (·.toNodeKey == k)).map (·.uid)).getD ""
    let mut out : Option WindowProto.ReplSeal := none
    while out.isNone do
      let since := (← IO.monoMsNow) - t0
      if !WindowProto.sealInBudget since then out := some (.leave "the seal did not complete within the sealing budget")
      else
        let r ← podCmdOf k ns (WindowProto.sealCmd { ra with waitMs := WindowProto.sealWaitFor since, podUid := uid })
        match WindowProto.replicaSealVerdict r with
        | .retry => IO.sleep 2
        | v => out := some v
    pure (k, out.getD (.leave "no answer"))
  if results.any fun (_, v) => v == .stop then
    windowSuperseded "a replica refused seal: stale_leader"
    return .stopped
  let sealedKeys := results.filterMap fun (k, v) => if v == .sealed then some k else none
  for (k, v) in results do
    if let .leave why := v then
      IO.eprintln s!"[flare-operator] {tag}: replica {k} leaves the continuation ({why}); it rebuilds"
  let leavers := results.filterMap fun (k, v) => match v with | .leave _ => some k | _ => none
  if !leavers.isEmpty then
    let _ ← parMap leavers fun k => podCmdOf k ns (WindowProto.discardLine g e.hid)
  if !WindowProto.promotionGate cur.prepared.length sealedKeys.length then
    return .rollBack (WindowProto.toRollBack cur now "no replica sealed: a successor lost after V2 would lose the acknowledged tail (R4)")
  let sealed := cur.prepared.filter fun (k, _) => sealedKeys.contains k
  IO.eprintln s!"[flare-operator] {tag}: sealed {sealedKeys}; the window's sealing took {(← IO.monoMsNow) - t0} ms; V2 (v{armV}) follows"
  windowSeam "before-v2"
  return .sealed (WindowProto.afterSealed cur now rep.latestSeq rc.seq rc.toEpoch rc.masterId sealed armV)

/-- Arm the successor and the sealed replicas again for `version` (the live
    map moved between the seal and the V2 commit). The successor must take
    it; a replica that does not leaves the continuation. -/
def windowRearm (ns : String) (e : Handover.Entry) (version : Nat) : IO (Option Handover.Entry) := do
  let line := WindowProto.armLine e.gen e.hid version
  let rs ← parMap (e.successor :: e.prepared.map (·.1)) fun k => do
    pure (k, HandoverDrive.armOk ((← podCmdOf k ns line).bind HandoverDrive.historyResult))
  if !((rs.lookup e.successor).getD false) then return none
  let bad := rs.filter (fun (k, ok) => k != e.successor && !ok) |>.map (·.1)
  let e' := bad.foldl WindowProto.dropReplica e
  if !bad.isEmpty then
    let _ ← parMap bad fun k => podCmdOf k ns (WindowProto.discardLine e.gen e.hid)
  pure (some { e' with winArm := version })

/-- RE-HANDOVER: the old master's pod is terminating (deletionTimestamp), so
    the rollback map V1' is never sent to it (a rollback to it re-creates the
    master-absent / acknowledged-write-loss class: its preStop drain ends with
    the pod's exit). The window's records under the old hid are discarded (the
    successor's `discard` makes its commit impossible for ever; it must be
    confirmed), then a fresh window (open, fence_report, seal, V2) opens under
    the generation `g` for the candidate `succ` (the entry's successor, or the
    next live one when that is gone). Nothing is sent to the old master but the
    window's own fence_report. Used by a taking-over leader and by the leader's
    own rollback paths. `e` is the entry as it stands (old hid, its records);
    none = superseded (stop). -/
def windowReHandover (crName ns identity leaseName tag : String) (e : Handover.Entry) (g now : Nat)
    (pods : List Bridge.PodInfo) (succ : String) (winCommit : WinCommitReq → IO Bool)
    (persist : Handover.Entry → IO Bool) : IO (Option Handover.Entry) := do
  let e' := { WindowProto.applyRecovery e .reHandover g now none with successor := succ }
  let res ← windowDiscard ns e g (e.prepared.map (·.1))
  -- stale_leader: this leader was superseded (a taking-over leader owns the
  -- partition): it stops, it must not halt the entry nor persist anything
  if WindowProto.discardStep res == .superseded then
    windowSuperseded "discard: stale_leader"
    return none
  let ok := WindowProto.discardStep res == .confirmed
  windowSuccessorSilence crName ns e.partition ok s!"discard {repr res}"
  if !ok then
    return some (Handover.halt e s!"the successor's discard is not confirmed ({repr res}): no fresh window yet (and no V1' to a terminating old master)")
  -- the discard is confirmed: the old window's commit is impossible for ever, so
  -- the history intent its precomputation persisted (by the leader that opened
  -- it, perhaps another process) is not pending any more; left, it refuses
  -- every promotion of the partition ("already has a pending history intent")
  -- until the next pass's observation drops it
  let _ ← winCommit (.drop e.partition e.successor)
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let replicas := e.prepared.map (·.1) |>.filter fun k => readyKeys.contains k && k != succ
  let stats ← parMap (e.oldMaster :: succ :: replicas) fun k => do pure (k, ← podCmdOf k ns "stats")
  let statOf := fun (k : String) => (stats.lookup k).getD none
  let some oldOut := statOf e.oldMaster
    | return some (Handover.halt e "re-handover: the old master's stats are unreadable (the failover rules apply when it goes)")
  let pre? : Option WindowProto.Pre := do
    let boot ← statNat oldOut "reconstruction_boot_id"
    pure { oldBoot := boot, oldMasterId := ← statStr oldOut "rocksdb_master_id",
           oldIncarnation := ← statStr oldOut "rocksdb_incarnation", oldEpoch := ← statStr oldOut "rocksdb_source_epoch",
           dropped := ← statNat oldOut "proxy_write_dropped", failed := ← statNat oldOut "proxy_write_failed" }
  let some pre := pre?
    | return some (Handover.halt e "re-handover: the old master does not report its identity and forward counters")
  -- another successor: its pod, process and copy (the binding the window's
  -- re-validation compares) are read now
  let e' ← if succ == e.successor then pure (some e') else
    pure ((contBinding pods succ (statOf succ)).map fun b => { e' with successorBinding := b })
  let some e' := e'
    | return some (Handover.halt e s!"re-handover: the candidate {succ} does not report a complete binding")
  -- WRITE-AHEAD: the re-handover's entry (the next attempt, the new hid, this
  -- generation) is in the ledger BEFORE a record is opened on any node; when the
  -- write fails nothing is opened (E2E 48931725721: a window opened before the
  -- write was left behind and its hid lost). A crash after the open leaves the
  -- entry with its hid: the next tick discards the records by it.
  let wa := WindowProto.writeAheadEntry e' (HistoryContinuation.handoverId e'.partition e'.attempt e'.demotedMs)
  if !(← persist wa) then
    return some (Handover.halt e s!"re-handover: the entry of attempt {wa.attempt} was not written; no fresh window is opened")
  match ← windowOpenAll ns identity leaseName e' g pods pre replicas statOf with
  | .ready ew =>
    IO.eprintln s!"[flare-operator] {tag}: re-handover under generation {g}: fresh window {ew.hid} for {succ} (the old master {e.oldMaster} is terminating: no V1')"
    pure (some ew)
  | .stopped => return none
  | .legacy why | .wait why =>
    -- the entry keeps its own generation: asked again next tick (the old
    -- hid is discarded; the next takeover classifies it as discarded)
    pure (some (Handover.halt e s!"re-handover: the fresh window did not open ({why})"))

/-- A taking-over leader (design §5.2): a window entry whose generation this
    process did not win. It wins its own, installs it on the participants,
    reads their snapshots and classifies (`WindowProto.recover`). The entry
    comes back with the decision applied; the ordinary steps then carry it. -/
def windowTakeover (crName ns identity leaseName : String) (e : Handover.Entry)
    (pods : List Bridge.PodInfo) (now : Nat) (winCommit : WinCommitReq → IO Bool)
    (persist : Handover.Entry → IO Bool) : IO (Option Handover.Entry) := do
  let tag := s!"WINDOW p{e.partition} {e.hid}"
  match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceNow leaseName ns identity) with
  | .ok true => pure ()
  | _ =>
    IO.eprintln s!"[flare-operator] {tag}: takeover waits (the lease is not confirmed)"
    return none
  let some g ← windowEnsureGen crName ns identity | return none
  match ← Bridge.installConfigMapGen s!"{crName}-node-map" ns g with
  | .ok true => pure ()
  | .ok false => windowSuperseded "the node-map ConfigMap carries a larger fence-gen"; return none
  | .error err => IO.eprintln s!"[flare-operator] {tag}: takeover: the ConfigMap fence was not installed ({err})"; return none
  let keys := e.oldMaster :: e.successor :: e.prepared.map (·.1)
  let (verdict, rs) ← windowInstall ns g [e.successor] keys
  match verdict with
  | .stop stored => windowSuperseded s!"a participant has generation {stored} > {g}"; return none
  | .wait _ =>
    -- the successor does not answer: no V1' (it may hold a sealed record or a V2)
    windowSuccessorSilence crName ns e.partition false "fence_install unanswered"
    return some (Handover.halt e "the successor does not answer fence_install: no V1' while it may hold a sealed record or a V2")
  | .proceed _ =>
    windowSuccessorSilence crName ns e.partition true ""
    let snapOf := fun (k : String) => match rs.lookup k with | some (.installed s) => some s | _ => none
    let oldOut ← podStatsOf e.oldMaster ns
    let oldReadable := oldOut.isSome
    -- an entry without oldUid (legacy): the pod's UID cannot tell the old
    -- master from a replacement, but the process can — the boot id the demote
    -- recorded. Proven: the entry takes that pod's UID (the ordinary checks
    -- follow); not proven: it is not the same incarnation (no rollback)
    let bootNow := oldOut.bind (statNat · "reconstruction_boot_id")
    let listed := pods.find? (·.toNodeKey == e.oldMaster)
    IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: entry old master {e.oldMaster} uid '{e.oldUid}' boot {repr e.oldBoot} attempt {e.attempt} phase {e.phase}; pod listed under that name: {listed.map fun p => s!"uid {p.uid} terminating={p.terminating} ready={p.ready}"}; stats read: {if oldOut.isSome then "ok" else "none (unreadable)"}, reconstruction_boot_id {repr bootNow}"
    let e ← match e.oldUid.isEmpty, listed with
      | true, some p =>
        match e.adoptOldUid p.uid bootNow with
        | some e' =>
          IO.eprintln s!"[flare-operator] {tag}: the entry has no old pod UID; {e.oldMaster} answers with the flared boot id of the demote ({repr e.oldBoot}): the same process, pod uid {p.uid} recorded"
          pure e'
        | none =>
          IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: not adopted (boot of the demote {repr e.oldBoot}, boot now {repr bootNow}, pod uid '{p.uid}'): not the same incarnation"
          pure e
      | true, none =>
        IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: not adopted: no pod is listed under {e.oldMaster}"
        pure e
      | _, _ => pure e
    let oldAtV1 := match e.v1, oldOut.bind (statNat · "node_map_version") with
      | some v1, some ov => ov ≥ v1
      | _, _ => false
    let deadlineLeft := now < e.demotedMs + 10000
    let part := WindowProto.partOf e.hid (snapOf e.successor)
    -- the old master's pod is the one the window opened on, or it was replaced /
    -- is gone (a replaced pod is another process with its own, possibly empty,
    -- copy: never rolled back to)
    let oldSame := pods.any (fun p => e.isOldPod p.toNodeKey p.uid)
    -- the old master's pod has a deletionTimestamp: its preStop answers for at
    -- most drainSeconds and the pod then exits (a rollback to it loses what it
    -- acknowledges meanwhile and has not replicated)
    let oldTerminating := pods.any (fun p => p.toNodeKey == e.oldMaster && p.terminating)
    let r := WindowProto.recoverFor oldSame oldReadable oldAtV1 deadlineLeft part oldTerminating
    IO.eprintln s!"[flare-operator] {tag}: takeover under generation {g}: successor {repr part}, old master readable={oldReadable} at V1={oldAtV1} same pod={oldSame} terminating={oldTerminating} -> {repr r}"
    let e' := WindowProto.applyRecovery e r g now (snapOf e.successor)
    -- abandoning / rolling back: the participants' records go (the successor's
    -- discard decides whether V1' may follow)
    match r with
    | .reHandover =>
      -- the old master's pod is terminating: no V1'; the old hid's records go,
      -- then a fresh window opens under this generation
      windowReHandover crName ns identity leaseName tag e g now pods e.successor winCommit persist
    | .abortBeforeFence | .rollBack | .oldGone =>
      let res ← windowDiscard ns e' g (e'.prepared.map (·.1))
      let ok := WindowProto.mayRollBackMap res false
      windowSuccessorSilence crName ns e.partition ok s!"discard {repr res}"
      if r == .oldGone && !ok then
        -- the entry stays as it was (its own generation): asked again next tick
        pure (some (Handover.halt e s!"the successor's discard is not confirmed ({repr res}): the handover is not abandoned yet"))
      else
        -- the window will not commit V2: the intent its precomputation
        -- persisted (by the process that opened the window, not this one)
        -- must not stay pending, or it blocks every later promotion of the
        -- partition
        if ok then let _ ← winCommit (.drop e.partition e.successor)
        pure (some { e' with winDiscarded := ok })
    | _ => pure (some e')

/-- THE ORDINARY SEQUENCE's promotion gates, decided before V1 (see the call). -/
def legacyGatesBeforeV1 (stateRef : IO.Ref FlareClusterState) (winCommit : WinCommitReq → IO Bool)
    (e1 : Handover.Entry) (succUid : String) : IO Unit := do
  let live ← stateRef.get
  let v1State := { Handover.apply live e1 with nodeMapVersion := live.nodeMapVersion + 1 }
  let ucsP := { Handover.apply v1State { e1 with phase := .promoting, drainProven := true } with
                nodeMapVersion := live.nodeMapVersion + 2 }
  handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
  handoverContinuedHistoryRef.set []
  let okP ← stepTimed s!"HANDOVER p{e1.partition}" "promotion gates (decided before V1)" <|
    winCommit (.precompute (some (e1.successor, succUid)) v1State ucsP)
  if !okP then
    IO.eprintln s!"[flare-operator] HANDOVER p{e1.partition}: the promotion gates could not be decided before V1; they run in the window"

/-- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, unset in production; see
    HandoverDrive.SaveSeam): the seam that fails the ledger write `xs` at
    `site` (the writes before an act, or the tick's own persist), with the
    entry it applies to. `once` consumes the line it used (the file with its
    last line). -/
def statusWriteSeam (site : HandoverDrive.SeamSite) (xs : List Handover.Entry) :
    IO (Option (HandoverDrive.SaveSeam × Handover.Entry)) := do
  match ← IO.getEnv "FLARE_TEST_STATUS_WRITE_FAIL_FILE" with
  | none => pure none
  | some f =>
    if !(← System.FilePath.pathExists f) then return none
    let lines := (← IO.FS.readFile f).splitOn "\n"
    match HandoverDrive.SaveSeam.firstFor lines site xs with
    | some (i, z, x) =>
      if z.once then
        -- only the line used goes; the file goes with its last line
        let rest := (lines.zipIdx.filter fun (l, j) => j != i && !l.trim.isEmpty).map (·.1)
        try
          if rest.isEmpty then IO.FS.removeFile f else IO.FS.writeFile f (String.intercalate "\n" rest ++ "\n")
        catch _ => pure ()
      pure (some (z, x))
    | none => pure none

/-- The pods a derived discard goes to besides the entry's own: every non-terminating
    pod of the list that is a copy of the partition (a terminating pod takes its
    pending record with it; other partitions' pods never held one). -/
def discardPodKeys (pods : List Bridge.PodInfo) (st : FlareClusterState) (partition : Nat) : List String :=
  let slaves := match st.partitionMap.find? (fun (i, _) => i == partition) with
    | some (_, part) => part.slaves
    | none => []
  (pods.filter fun p => !p.terminating && slaves.contains p.toNodeKey).map (·.toNodeKey)

/-- `history discard` of the derived handover id `hid` (P-A: no ledger field
    names it) on `keys`, in parallel. True = every one answered with a result
    (`ok`, or a refusal such as `no_pending`: the record is not there); an
    unreadable answer is not a confirmation. The confirmed pods are kept in
    `derivedDiscardRef`; a discard is repeated each tick until it is. -/
def discardDerived (ns hid : String) (keys : List String) : IO Bool := do
  let done := ((← derivedDiscardRef.get).lookup hid).getD []
  let todo := keys.filter fun k => !done.contains k
  if todo.isEmpty then return true
  let rs ← parMap todo fun k => do pure (k, ← podCmdOf k ns (HandoverDrive.discardCmd hid))
  let mut now := done
  for (k, r) in rs do
    let res := r.bind HandoverDrive.historyResult
    IO.eprintln s!"[flare-operator] HISTORY CONTINUATION: discard {hid} on {k}: {res.getD "unreadable"} (derived handover id)"
    -- only an answer that says the record is gone confirms (`failed:*` and an unreadable reply do not)
    if res.any (fun v => v == "discarded" || v == "already" || v == "refused:no_pending" || v == "refused:other_handover") then now := now ++ [k]
  derivedDiscardRef.modify fun l => (hid, now.eraseDups) :: l.filter (·.1 != hid) |>.take 64
  return keys.all now.contains

set_option maxRecDepth 2048 in
/-- One handover pass, BEFORE the FSM (like replica repair part 1): start a
    handover for every Terminating Active master that has an Active slave,
    read the observations, step each handover once and commit the map a step
    asks for directly to stateRef (its version is recorded as V1 / V2 / V1′).
    Returns the successors held out of assignment and the old masters held
    out of the one-map drain while their handover runs. The FSM's own drain leaves the old master alone from V1 on (a
    Down node is not drained; after V2 it is a Proxy). `publish` sends the
    live map at once (the pass's lease, persist and publication fences);
    `commitPromote` commits V2 through the pass's promotion gates (true =
    nothing refused it); `route` points the partition Services at the
    masters of the live map; `renew` renews this pod's lease (the fast loop
    can outlast a lease period: it must not starve the leader loop's
    renewal). -/
def runHandovers (crName ns : String) (stateRef : IO.Ref FlareClusterState)
    (repairLed : ReplicaRepair.Ledger) (publish : String → IO Bool)
    (commitPromote : Option (String × String) → FlareClusterState → IO Bool)
    (route : IO Unit) (renew : IO Bool) (publishTo : String → List String → IO Bool)
    (leaseName identity : String) (prewarm : IO Unit) (winCommit : WinCommitReq → IO Bool) : IO (List String) := do
  let contOn ← historyContinuationOn
  -- the 100 ms window's sequence (off unless FLARE_OPERATOR_HANDOVER_WINDOW=on; needs the continuation)
  let winOn := contOn && WindowProto.windowEnabled (← IO.getEnv "FLARE_OPERATOR_HANDOVER_WINDOW")
  -- addendum 4 §2 / 5: while a continuation commits or its V2 is out, only
  -- the handover promotes in that partition (continuation on only)
  let frozen := fun (l : Handover.Ledger) => do
    if !contOn then return ([] : List String)
    let st ← stateRef.get
    return Handover.frozenKeys l fun p => match st.partitionMap.find? (fun (i, _) => i == p) with
      | some (_, part) => part.slaves
      | none => []
  -- set below from this pass's pod read; an early return leaves `none` (no
  -- observation: the FSM's drain then leaves every Terminating master)
  handoverSeenAliveRef.set none
  if !(← handoverLoadedRef.get) then
    match ← Bridge.readHandovers crName ns with
    | .ok l =>
      handoverRef.set (l.getD {})
      handoverDurableRef.set (l.getD {})
      handoverLoadedRef.set true
      if let some l := l then
        IO.eprintln s!"[flare-operator] handover ledger restored: {l.summary}"
    | .error e =>
      IO.eprintln s!"[flare-operator] WARNING: handover ledger unreadable ({e}); planned master switches take the one-map drain this pass"
      return []
  -- a ledger with a continuation entry is saved only by the guarded CAS
  -- (inside the tick loop below), never by this plain write
  if (← handoverDirtyRef.get) && !(contOn && (← handoverRef.get).entries.any (HandoverDrive.guarded true)) then
    match ← Bridge.writeHandovers crName ns (← handoverRef.get) with
    | .ok _ =>
      handoverDurableRef.set (← handoverRef.get)
      handoverDirtyRef.set false
    | .error e => IO.eprintln s!"[flare-operator] WARNING: handover ledger still unsaved ({e})"
  let led0 ← handoverRef.get
  let cfg : Handover.Config := { continuation := contOn }
  -- TEST SEAM (FLARE_TEST_HANDOVER_PODS_FAIL_FILE, unset in production):
  -- while the named file exists, this read fails as an API error would
  let podsSeam ← match ← IO.getEnv "FLARE_TEST_HANDOVER_PODS_FAIL_FILE" with
    | some f => System.FilePath.pathExists f
    | none => pure false
  let podsRead ← if podsSeam then pure (Except.error "TEST SEAM: FLARE_TEST_HANDOVER_PODS_FAIL_FILE is present")
    else Bridge.listFlaredPodsE crName ns
  let pods ← match podsRead with
    | .ok ps => pure ps
    | .error e =>
      IO.eprintln s!"[flare-operator] handover: pods unreadable ({e}); handovers held this pass"
      return Handover.blockedKeys led0 ++ Handover.drainHeldKeys led0 cfg ++ (← frozen led0)
  let now ← IO.monoMsNow
  let state0 ← stateRef.get
  let mut led := led0
  let repairDests0 := repairLed.entries.filterMap (·.nodeKey)
  handoverSeenAliveRef.set (some ((pods.filter fun p => !p.terminating).filterMap fun p =>
    let k := p.toNodeKey
    if (state0.lookupNode k).any (fun n => n.role == FlareRole.Master && n.state == FlareState.Active) then some k else none))
  -- planned handovers still wanted: the same pod, still the Active master,
  -- and its handover not given up
  -- (modify: the node guard adds to it from the webhook's thread)
  plannedHandoverRef.modify fun l => l.filter fun (k, u) =>
    pods.any (fun p => p.toNodeKey == k && p.uid == u && !p.terminating)
      && (state0.lookupNode k).any (fun n => n.role == FlareRole.Master && n.state == FlareState.Active)
      && !(led0.entries.any fun e => e.oldMaster == k && e.oldUid == u && e.phase == .aborted && !Handover.retryable cfg e)
  let planned ← plannedHandoverRef.get
  -- start
  for p in pods do
    if !p.terminating && !(planned.any fun (k, u) => k == p.toNodeKey && u == p.uid) then continue
    let k := p.toNodeKey
    match state0.lookupNode k with
    | some n =>
      -- a master on a flared from before the handover can never be handed
      -- over (no boot id / forward counters): no handover is opened for it,
      -- which would only hold the drain for its three attempts (~105 s)
      let legacy ← if n.role == FlareRole.Master && p.terminating then
          Handover.oldMasterPredatesHandover <$> podStatsOf k ns
        else pure false
      if legacy then
        IO.eprintln s!"[flare-operator] HANDOVER: master {k} runs a flared from before the ordered handover; no handover is opened (the drain takes it, NOT loss-free)"
      else if n.role == FlareRole.Master && n.state == FlareState.Active && n.partition >= 0 then
        let pIdx := n.partition.toNat
        -- a new handover, or the retry of one that aborted and rolled back
        -- (same old master pod, after the retry delay, attempts left): L7 —
        -- the lossless handover is tried again before the one-map drain
        let prev := Handover.find? led pIdx
        -- (P-A) the next attempt does not start before the previous attempt's
        -- derived handover id is discarded on every pod (or its pending
        -- record's own deadline has passed): it would meet it as `another_pending`
        let retryDue0 := Handover.retryDue cfg prev k p.uid now
        let discardOk ← match prev with
          | some pe =>
            if retryDue0 && contOn then
              let hid := HandoverDrive.derivedHid pe
              let confirmed := (← derivedDiscardRef.get).lookup hid |>.any fun ks =>
                (HandoverDrive.derivedDiscardTargets pe (discardPodKeys pods state0 pe.partition)).all ks.contains
              pure (HandoverDrive.nextAttemptMayStart cfg pe confirmed now)
            else pure true
          | none => pure true
        if retryDue0 && !discardOk then
          IO.eprintln s!"[flare-operator] HANDOVER p{pIdx} {k}: the next attempt waits: the previous attempt's handover id {(prev.map HandoverDrive.derivedHid).getD ""} is not yet discarded on every pod"
        let retry := retryDue0 && discardOk
        if prev.isNone || retry then
          match state0.partitionMap.find? (fun (i, _) => i == pIdx) with
          | some (_, part) =>
            let succ? ← pickHandoverSuccessor state0 part n.partition k pods repairDests0 ns
            match Handover.retryDecision cfg prev k p.uid now pIdx succ? with
            | some e' =>
              led := Handover.upsert led e'
              if e'.phase == .requested then
                IO.eprintln s!"[flare-operator] HANDOVER requested: partition {pIdx} master {k} is Terminating; successor {e'.successor}{if retry then s!" (attempt {e'.attempt} of {cfg.maxAttempts}, after: {(prev.map (·.reason)).getD ""})" else ""}"
              else
                -- a due retry with no acceptable successor uses up its attempt
                -- (else the retryable entry holds the drain indefinitely)
                IO.eprintln s!"[flare-operator] HANDOVER p{pIdx} {k}: retry due, no replica the handover accepts -> aborted after 0 ms without a map (attempt {e'.attempt} of {cfg.maxAttempts}){if Handover.retryable cfg e' then "" else "; attempts used up, the one-map drain applies"}"
            | none => pure ()
          | none => pure ()
    | none => pure ()
  -- step. A handover in transit (V1 sent, not yet promoted or rolled back)
  -- does not wait for the next pass: its maps are published here as soon as
  -- they are committed, and its entries are re-observed every 100 ms until
  -- none is in transit or the bound passes (local kind 2026-10-28: one step
  -- per pass meant one step per ~8 s, and the drain was judged once, after
  -- Th had run out).
  let repairDests := repairLed.entries.filterMap (·.nodeKey)
  let bound := now + cfg.handoverMs + 5000
  let mut pods := pods
  let mut out : Handover.Ledger := {}
  let mut first := true
  let mut routed := false
  -- partitions (with start) whose ROLLBACK map (V1') this process published:
  -- only the time of the close line comes from it. WHETHER the window is still
  -- open is the ledger's (vBack + rbWindowClosed: Handover.rbCloseDue), so a
  -- lost lease / failed API call / restart does not lose it; a close of a
  -- window this process did not open is logged as "resumed" (no duration).
  let mut rbOpen : List (Nat × Nat) := []
  -- close lines of this tick: logged only once the ledger that records them
  -- is persisted (pendingCloseRef carries them over a failed save)
  let mut closeLines : List String := []
  let mut renewedMs ← IO.monoMsNow
  let mut lastTargeted : Nat := 0
  -- the window's next step (V2) follows the seal at once: no sleep, no pod
  -- listing between them (the pods read at the start of the pass stand)
  let mut immediate := false
  -- the continuation's V1 was confirmed: the next tick starts without the
  -- loop's 100 ms sleep (the pod list is still read again, as for any tick)
  let mut skipSleep := false
  -- the window's own clock (log only): when the seal finished, and the V1
  -- publish's duration, to attribute what lies between V1 and V2
  let mut sealedAtMs : Option Nat := none
  let mut v1PubMs : Nat := 0
  let mut sealMs : Nat := 0
  if !(← releaseDueRef.get).isEmpty then runWalPinReleases ns
  -- The status write of a continuation phase (design addendum 3 §1): CAS
  -- BEFORE the send, with the lease bound (heldUntil − now ≥ 4 s + 1 s; the
  -- CAS is cut at min(4 s, heldUntil − now − 1 s)), the entry stamped with
  -- this leader's epoch (the lease's transitions), and — after the answer —
  -- the lease re-checked (still the holder, same epoch, time left). Any
  -- failure, refusal or unknown outcome = false = nothing is sent this tick;
  -- the next tick reads the status again (the CAS is idempotent).
  let epochRef ← IO.mkRef (0 : Nat)
  let leaseSeenRef ← IO.mkRef (none : Option Bridge.LeaseInfo)
  -- the ledger as the stored one says after a refused write (see casSave)
  let rebaseRef ← IO.mkRef (none : Option Handover.Ledger)
  -- the leadership epoch the window's earlier writes of this pass were made under
  -- (none = no write yet): a reading of another epoch is never reused
  let epochKnownRef ← IO.mkRef (none : Option Nat)
  -- the write that has been sent and not answered (the CAS in flight), cleared when it answers
  let casInFlightRef ← IO.mkRef (none : Option Handover.Entry)
  -- the unknown outcome of a CAS (a timeout, or the call deadline) is read back and resolved
  -- before the step goes on (condition 2): landed = the write was done and its reply was lost;
  -- not landed = it was not (or a later write replaced it). Either way nothing is sent in this
  -- tick for it, and the stored ledger is what the next tick starts from.
  let resolveUnknownWrite : Handover.Ledger → Handover.Entry → String → IO Unit := fun l x why => do
    let stored? ← match ← WindowApiLog.bounded "ledger read-back (unknown CAS)" (Except.error "deadline") (Bridge.readHandovers crName ns) with
      | .ok (some st) => pure (some st)
      | .ok none => pure (some ({} : Handover.Ledger))
      | .error _ => pure none
    match HandoverDrive.resolveUnknown stored? x with
    | .unreadable =>
      handoverDirtyRef.set true
      IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the {x.phase} write's outcome is unknown ({why}) and the ledger could not be read back; nothing is sent, the next tick reads it again"
    | r =>
      if let some st := stored? then
        handoverDurableRef.set st
        if r == .notLanded then rebaseRef.modify fun rb => some (HandoverDrive.rebaseLedger st (rb.getD l) x)
      IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the {x.phase} write's outcome was unknown ({why}); read back: {if r == .landed then "it landed (the reply was lost)" else "it did not land"}; nothing is sent in this tick"
  let casSaveInner : Handover.Ledger → Handover.Entry → IO Bool := fun l x => do
    let no := fun (why : String) => do
      IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: {why}; the {x.phase} step is NOT taken this tick"
      pure false
    -- the lease as the previous write of this tick confirmed it, its read
    -- started less than 1.5 s ago, stands in for a fresh read (the time left
    -- is leaseRemainingAt: the floor's +1 s and the time since the read was
    -- started are taken off; the read after this write still confirms the holder)
    let t0 ← IO.monoMsNow
    let seen ← leaseSeenRef.get
    let knownEp ← epochKnownRef.get
    let sig ← Sigterm.requested
    -- the reading stands in only while this operator holds, the epoch is the one the window's
    -- writes were made under, and the time left (minus skew and margin) exceeds the CAS bound
    let l1r ← match seen with
      | some li =>
        let remSeen := HandoverDrive.leaseRemainingAt li.leaseDurationSeconds li.ageSeconds li.startedMs t0
        if LeaseKeeper.mayAct sig
            && HandoverDrive.leaseReuseAllowed identity li.holderIdentity li.expired knownEp li.transitions remSeen
        then pure (Except.ok li)
        else Bridge.getLease leaseName ns
      | none => Bridge.getLease leaseName ns
    leaseSeenRef.set none
    match l1r with
    | .error err => no s!"the lease could not be read ({err})"
    | .ok l1 =>
      let rem : Int := HandoverDrive.leaseRemainingAt l1.leaseDurationSeconds l1.ageSeconds l1.startedMs t0
      if l1.holderIdentity != identity || l1.expired then no "this operator does not hold the lease"
      else match HandoverDrive.casBound rem with
        | none => no s!"the lease has {rem} s left, less than the {HandoverDrive.casMarginSec} s the status write needs"
        | some bound =>
          let ep := l1.transitions
          let stamp := fun (y : Handover.Entry) => if HandoverDrive.guarded true y then { y with leaderEpoch := ep } else y
          casInFlightRef.set (some (stamp x))
          let casRes ← Bridge.casHandovers crName ns (stamp x) { entries := l.entries.map stamp } ep bound
          casInFlightRef.set none
          match casRes with
          | .error err =>
            if HandoverDrive.casOutcomeUnknown err then resolveUnknownWrite l (stamp x) err
            -- a window entry's write is refused when the ledger's generation
            -- moved on: re-read it (never a blind retry) and, when it is larger
            -- than this entry's, this leader is superseded and stops
            if x.gen > 0 then
              match ← Bridge.readFenceGen crName ns with
              | .ok (stored, _) =>
                match WindowProto.fencedByOwn x.gen stored (← windowGenRef.get) with
                | .mine => pure ()
                | .superseded _ =>
                  windowSuperseded s!"the ledger's generation is {stored}, this entry's {x.gen}"
                | .notPersisted _ =>
                  -- not a newer leader: the object lost the generation
                  let why := s!"the ledger's generation is {stored}, this entry's {x.gen}: the generation is not kept"
                  windowLedgerBrokenRef.set (some why)
                  windowGenRef.set 0
                  Bridge.configMapFenceGenRef.set 0
                  IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: {why}; the window is NOT used by this process"
              | .error _ => pure ()
            -- a refused write: the in-memory entry is not what the ledger
            -- holds. The stored ledger is read again and the tick ends with
            -- the stored entry (attempt numbering and phase follow it), not
            -- with the entry this process kept (E2E 48923547627)
            if HandoverDrive.refusalMeansStale err then
              match ← Bridge.readHandovers crName ns with
              | .ok (some stored) =>
                -- what the API server holds, as just read
                handoverDurableRef.set stored
                rebaseRef.modify fun r => some (HandoverDrive.rebaseLedger stored (r.getD l) x)
                IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the write was refused; the entry is taken from the stored ledger (stored: {(Handover.find? stored x.partition).map fun s => s!"attempt {s.attempt}, {s.phase}, generation {s.gen}"}; kept in memory: attempt {x.attempt}, {x.phase}, generation {x.gen})"
              | _ => pure ()
            no s!"the status was not written ({err})"
          | .ok _ =>
            match ← Bridge.getLease leaseName ns with
            | .error err => no s!"the lease could not be confirmed after the write ({err})"
            | .ok l2 =>
              if HandoverDrive.leaseKept identity l2.holderIdentity l2.expired ep l2.transitions
                  (HandoverDrive.leaseRemainingAt l2.leaseDurationSeconds l2.ageSeconds l2.startedMs (← IO.monoMsNow)) then
                epochRef.set ep
                epochKnownRef.set (some ep)
                leaseSeenRef.set (some l2)
                -- confirmed: the ledger the API server holds is this one
                handoverDurableRef.set { entries := l.entries.map stamp }
                -- the confirmation after the write also serves the publishes
                -- and the history write that follow within 1.5 s
                Bridge.rememberLease identity l2
                handoverDirtyRef.set false
                pure true
              else no "the lease or the leader epoch changed while the status was written"
  -- inside the window the write (lease read, CAS, lease read) has the call deadline;
  -- past it the step is not taken, as for a refused write. A CAS that was sent and
  -- did not answer by then is an unknown outcome: it is read back and resolved here,
  -- before the caller goes on (the call itself is left to finish; its `test` op
  -- refuses a late landing over a later write)
  let casSave : Handover.Ledger → Handover.Entry → IO Bool := fun l x => do
    casInFlightRef.set none
    let r ← WindowApiLog.bounded "status write (CAS)" false (casSaveInner l x)
    if !r then
      if let some w ← casInFlightRef.get then
        casInFlightRef.set none
        resolveUnknownWrite l w "the call deadline passed before the CAS answered"
    pure r
  repeat
    if !first && immediate then
      immediate := false
    else if !first then
      if skipSleep then skipSleep := false else IO.sleep 100
      -- local kind 2026-10-28 (S8): an abort, its rollback and the pass
      -- around it outlasted the 15 s lease; the lease expired and the next
      -- maps were fenced. Renew every 2 s; on a lost lease stop here.
      if (← IO.monoMsNow) >= renewedMs + 2000 then
        if !(← renew) then
          IO.eprintln "[flare-operator] HANDOVER: the lease could not be renewed (not the holder, or the API refused); the fast loop stops and the rest of this pass is skipped — the leader loop decides"
          passLeaseLostRef.set true
          break
        renewedMs ← IO.monoMsNow
      match ← Bridge.listFlaredPodsE crName ns with
      | .ok ps => pods := ps
      | .error e =>
        IO.eprintln s!"[flare-operator] handover: pods unreadable ({e}); the next pass continues"
        break
    first := false
    let now ← IO.monoMsNow
    let before := led
    out := {}
    let mut sent := false
    -- the partitions whose V1 (demote) / V2 (promoting) map this tick commits,
    -- with their start: the master-absent window is logged at the publish
    let mut v1Sent : List (Nat × Nat) := []
    let mut v2Sent : List (Nat × Nat) := []
    let mut vbSent : List (Nat × Nat) := []
    -- (partition, version) the successor was armed for in this tick's
    -- promoting full send (the version the commit carried)
    let mut armedSends : List (Nat × Nat) := []
    -- the promoting full sends of continuations this tick commits, as
    -- (successor, version): the one map a held successor is sent (own sends)
    let mut ownSends : List (String × Nat) := []
    let mut transit := false
    prewarmIssuedRef.modify (·.filter fun (p, k, _) => led.entries.any fun e => e.partition == p && e.successor == k && e.phase == .requested)
    -- (P-A) entries that ended this tick aborted / rolling back after V1: the
    -- records a prepare may have left go under the derived handover id, after
    -- this tick's map is out
    let mut discardDue : List Handover.Entry := []
    -- (B) partitions whose `promoting` write is made after the V2 publish
    let mut deferredV2 : List Nat := []
    for e in led.entries do
      let st ← stateRef.get
      -- the 100 ms window: a running window handover whose generation this
      -- process did not win is classified by a taking-over leader first
      -- (design §5.2); it waits (kept as it is) until the takeover can run
      -- the write-ahead entry of a re-handover whose open never completed (a
      -- crash or a lost write between the entry and the open): the records may be
      -- open under its hid on the nodes — discarded by that hid, then the next
      -- attempt (a fresh hid) is written ahead and opened
      let e ← if contOn && WindowProto.writeAheadOnly e (← windowGenRef.get) && !(← handoverDirtyRef.get) then do
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: the entry was written ahead of a window that never completed; its records are discarded by this hid and the partition is handed over again"
          let persistWA := fun (x : Handover.Entry) => do
            let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
              y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
            casSave l x
          match ← windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e.hid}" e e.gen now pods e.successor winCommit persistWA with
          | some ew => pure ew
          | none =>
            out := { entries := out.entries ++ [e] }
            transit := true
            continue
        else pure e
      let e ← if contOn && WindowProto.needsTakeover e (← windowGenRef.get) then do
          -- The takeover starts from the STORED entry, never from the
          -- in-memory one of a superseded attempt (E2E 48931725721: memory
          -- attempt 2 over the stored attempt 1 made the takeover's attempt 3 a
          -- jump the CAS refused). The stored ledger is read now; unreadable =
          -- asked again next tick.
          let base? ← match ← Bridge.readHandovers crName ns with
            | .ok (some stored) =>
              match Handover.find? stored e.partition with
              | some sx =>
                let b := HandoverDrive.rebaseOnStored sx e
                if b.attempt != e.attempt || b.phase != e.phase then
                  IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover starts from the stored entry (attempt {sx.attempt}, {sx.phase}, generation {sx.gen}), not the one kept in memory (attempt {e.attempt}, {e.phase}, generation {e.gen})"
                pure (some b)
              | none => pure (some e)
            | .ok none => pure (some e)
            | .error err =>
              IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover waits (the stored ledger could not be read: {err.take 200})"
              pure none
          let some e := base?
            | out := { entries := out.entries ++ [e] }
              transit := true
              continue
          let persistWA := fun (x : Handover.Entry) => do
            let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
              y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
            casSave l x
          -- a stored write-ahead entry of this leader's generation (its open never
          -- completed): no takeover to win, its records go by its hid
          let res ← if WindowProto.writeAheadOnly e (← windowGenRef.get) then
              windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e.hid}" e e.gen now pods e.successor winCommit persistWA
            else windowTakeover crName ns identity leaseName e pods now winCommit persistWA
          match res with
          | some e0' =>
            -- the V2 a superseded attempt committed to the live map (its write
            -- was refused: the stored entry is still demoting) is this entry's V2
            let stNow ← stateRef.get
            let e' := WindowProto.adoptLiveV2 e0' stNow.nodeMapVersion
              ((stNow.lookupNode e0'.successor).any (·.role == FlareRole.Master))
            if e'.v2 != e0'.v2 then
              IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: the live map v{stNow.nodeMapVersion} already promotes {e'.successor} (the V2 of the superseded attempt): the takeover goes on with the sealed record and records it as V2; no new window, no abort"
            -- The takeover's result (the adopted old UID, the re-handover's
            -- next attempt) is written BEFORE the tick goes on: the ledger's
            -- CAS follows the stored entry one step at a time, and the tick
            -- can take a second step (a refused promotion re-handovers again)
            -- before its first write (E2E 48913416964: stored attempt 1,
            -- proposed attempt 3). Not written: the entry stays as stored,
            -- the takeover is asked again next tick.
            if WindowProto.takeoverResultNeedsWrite e e' || WindowProto.takeoverGoOnNeedsWrite e e' then
              let l : Handover.Ledger := { entries := out.entries ++ [e'] ++ (led.entries.filter fun y =>
                y.partition != e'.partition && !(out.entries.any (·.partition == y.partition))) }
              if ← casSave l e' then pure e'
              else
                IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover's result (attempt {e.attempt} -> {e'.attempt}, generation {e.gen} -> {e'.gen}) was not written; the entry stays as stored, the takeover is asked again next tick"
                out := { entries := out.entries ++ [e] }
                transit := true
                continue
            else if WindowProto.takeoverGoesOn e' (← windowGenRef.get) then pure e'
            else
              -- a result that kept the entry's older generation (a halt): the
              -- ordinary steps would send window operations under it to nodes
              -- that hold this leader's own — asked again next tick
              IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover is not decided this tick ({e'.reason}); the entry stays as stored"
              out := { entries := out.entries ++ [e] }
              transit := true
              continue
          | none =>
            out := { entries := out.entries ++ [e] }
            transit := true
            continue
        else pure e
      -- the old master's pod is still the one the handover started with: a
      -- pod replaced under the same name is another process (its counters and
      -- its copy are not the old master's)
      let oldSameProcess := pods.any (fun p => e.isOldPod p.toNodeKey p.uid)
      -- an aborted handover stays as a marker until its old master's pod is
      -- gone (the one-map drain takes over; no second handover is started for it)
      if e.phase == .aborted && !oldSameProcess then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} closed: the old master {e.oldMaster} is gone"
        let _ ← winCommit (.drop e.partition e.successor)
        -- (P-A) the records a prepare of this attempt may have left go
        if HandoverDrive.derivedDiscardDue contOn e then
          let _ ← discardDerived ns (HandoverDrive.derivedHid e) (HandoverDrive.derivedDiscardTargets e (discardPodKeys pods st e.partition))
        continue
      -- nothing was sent and the old master's pod is gone or replaced: the
      -- failover of this pass decides, with the successor no longer held
      if Handover.requestedOldGone e oldSameProcess then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} dropped: the old master {e.oldMaster} is gone before a map was sent; the failover decides and {e.successor} is no longer held"
        continue
      -- the one-map drain took it before a map was sent
      if e.phase == .requested && (st.lookupNode e.oldMaster).any (·.role == FlareRole.Proxy) then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} dropped: {e.oldMaster} was drained without it"
        continue
      -- the two reads are independent and each is a kubectl exec (seconds
      -- under load): they run side by side, the tick pays for one
      -- (committingReplicas asks nothing of the old master's own counters:
      -- its terminating pod's exec is not paid for in every tick of the wait)
      -- the lease the entry's status writes will check is read beside them
      -- (a write that finds no reading < 1.5 s old reads it itself)
      let leaseTask ← if HandoverDrive.leasePrefetch contOn e && !(← do
            -- a reading the write would reuse needs no second one beside the reads
            match ← leaseSeenRef.get with
            | some li => pure (HandoverDrive.leaseReuseAllowed identity li.holderIdentity li.expired (← epochKnownRef.get) li.transitions
                (HandoverDrive.leaseRemainingAt li.leaseDurationSeconds li.ageSeconds li.startedMs (← IO.monoMsNow)))
            | none => pure false) then
          some <$> IO.asTask (prio := .dedicated) (Bridge.getLease leaseName ns)
        else pure none
      -- a window entry that waits for its V2 commit (promoting, V2 not yet
      -- recorded) needs no reading of the old master: the step reads nothing
      -- of it (the old master was fenced and drained by `windowSeq`, whose
      -- reports are the evidence), and its terminating pod's answer is the
      -- slow one (a direct read that times out falls back to an exec)
      let oldRead := !(e.phase == .committingReplicas || (e.phase == .promoting && e.gen > 0 && e.v2.isNone))
      let tHead0 ← IO.monoMsNow
      let oldTask ← IO.asTask (prio := .dedicated)
        (if oldRead then podStatsOf e.oldMaster ns else pure none)
      let succOut ← if e.phase == .promoting && e.gen > 0 && e.v2.isNone then
          stepTimed s!"WINDOW p{e.partition}" "read: the successor before the V2 commit" (podStatsOf e.successor ns)
        else podStatsOf e.successor ns
      let oldOut ← match oldTask.get with
        | .ok o => pure o
        | .error _ => pure none
      if e.phase == .demoting && e.gen == 0 then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} step tick head reads (old master and successor stats, side by side; the first tick after V1): {(← IO.monoMsNow) - tHead0} ms"
      if let some lt := leaseTask then
        if let .ok (.ok li) := lt.get then leaseSeenRef.set (some li)
      let mut versions : List (String × Option Nat) := []
      -- every pod's version is needed only to confirm a promote or rollback
      let needAll := (e.phase == .promoting && !(e.gen > 0 && e.v2.isNone)) || e.phase == .aborted || e.phase == .rollingBack
      for p in pods do
        if p.ip.isEmpty || !needAll then continue
        let o ← if p.toNodeKey == e.oldMaster then pure oldOut
                else if p.toNodeKey == e.successor then pure succOut
                else podStatsOf p.toNodeKey ns
        versions := versions ++ [(p.toNodeKey, o.bind (statNat · "node_map_version"))]
      let succPod := pods.find? (·.toNodeKey == e.successor)
      -- history continuation: each prepared replica read fresh and bound
      -- (addendum 3 §2): committed only with the same binding, no pending,
      -- epoch = toEpoch, master_id and a map version ≥ V2
      let mut contReads : List (String × HandoverDrive.Reading) := []
      if contOn && e.phase == .committingReplicas then
        for (k, _) in e.prepared do
          contReads := contReads ++ [(k, ← contReading pods k ns)]
      -- R3 / SAF-08: the successor is judged by the promotion path's own
      -- classification (markers, history, map and pod; review of ba85535:
      -- not just the R3 key), and only `eligible` may start a demote; the
      -- binding (pod, process, copy) must be complete — a pre-R3 or
      -- pre-copy-identity flared cannot prove it is the same copy at the
      -- commit, so it is never handed over losslessly (fail closed)
      let succCls ← if e.phase == .requested then handoverSuccessorClass st e.successor succOut
        else pure (PromotionEvidence.Class.unknown "not read after the demote")
      -- a handover started again after its demote (the old master's pod is
      -- terminating: no V1', V1 stays) has only the old master's Master/Down
      -- placeholder in the map: no copy can read `eligible` against it. The
      -- successor is then accepted on the barrier's evidence (its WAL cursor
      -- is the old master's last sequence, same epoch and master_id, nothing
      -- in flight) and the handover's own class rule, never on `eligible`
      let redemoted := e.phase == .requested && e.v1.isSome && e.gen == 0
      let redemoteWhy : Option String ← if !redemoted || succCls == .eligible then pure none else do
        let sts := (succOut.map PromotionEvidence.parseStats).getD {}
        let src : HistoryContinuation.SourceObs := {
          latestSeq := oldOut.bind (statNat · "rocksdb_latest_sequence_number"),
          epoch := oldOut.bind (statStr · "rocksdb_source_epoch"),
          masterId := oldOut.bind (statStr · "rocksdb_master_id"),
          boot := oldOut.bind (statNat · "reconstruction_boot_id") }
        let fs := succOut.bind (statStr · "repl_follow_state")
        let bnd := contBinding pods e.successor succOut
        let readyK := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
        let r : HistoryContinuation.ReplicaObs := {
          key := e.successor, bindingAtStart := bnd, bindingNow := bnd,
          cursor := succOut.bind (statNat · "rocksdb_repl_last_lsn"), followState := fs,
          needsRebuild := fs == some "needs_rebuild",
          epoch := succOut.bind (statStr · "rocksdb_source_epoch"), masterId := succOut.bind (statStr · "rocksdb_master_id"),
          inFlightFromOld := oldOut.bind (statDest · "proxy_write_in_flight" e.successor),
          activeSlave := (st.lookupNode e.successor).any fun n =>
            n.role == FlareRole.Slave && n.partition == Int.ofNat e.partition && n.state == FlareState.Active,
          ready := readyK.contains e.successor, r3Eligible := PromotionEvidence.handoverCommitAllows succCls,
          partialCopy := sts.copyPartial == some 1, quarantined := sts.quarantined == some 1,
          repairPending := repairDests.contains e.successor }
        pure (HandoverDrive.redemoteWhy e (PromotionEvidence.handoverCommitAllows succCls) src r)
      let succR3 := succCls == .eligible || (redemoted && redemoteWhy.isNone)
      let succBinding := match succPod, succOut with
        | some sp, some out =>
          let b := PromotionEvidence.bindingOf (some sp.uid) (some out)
          if b.complete then some (handoverBinding b) else none
        | _, _ => none
      let readyNow := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
      let succEligible := (Handover.successorCandidates st [e.successor] (Int.ofNat e.partition) e.oldMaster
        readyNow repairDests).contains e.successor
      let unsentV2s ← v2UnsentRef.get
      let obs : Handover.Obs := {
        nowMs := now, successorEligible := succEligible, oldSameProcess,
        oldMapVersion := oldOut.bind (statNat · "node_map_version"),
        oldBoot := oldOut.bind (statNat · "reconstruction_boot_id"),
        inFlightToSuccessor := oldOut.bind (statDest · "proxy_write_in_flight" e.successor),
        droppedToSuccessor := oldOut.bind (statDest · "proxy_write_dropped" e.successor),
        failedToSuccessor := oldOut.bind (statDest · "proxy_write_failed" e.successor),
        entryVersions := versions,
        successorOwnRole := succOut.bind (statStr · "own_role"),
        successorR3 := succR3,
        successorBinding := succBinding,
        committedKeys := HandoverDrive.committedKeys e contReads,
        zeroCommitProven := HandoverDrive.zeroProven e contReads,
        -- a complete reply with the binding the demote recorded (addendum 4)
        successorAlive := !e.successorBinding.isEmpty && succBinding == some e.successorBinding
          && (succOut.map statsReplyComplete).getD false,
        successorEpoch := succOut.bind (statStr · "rocksdb_source_epoch"),
        v2Unsent := match e.v2 with
          | some v2 => unsentV2s.contains (e.partition, v2)
          | none => false }
      -- still requested and this successor is not accepted now: another
      -- Active slave the precheck accepts takes its place (nothing was sent)
      if e.phase == .requested && (!succEligible || !succR3 || succBinding.isNone) then
        if let some (_, part) := st.partitionMap.find? (fun (i, _) => i == e.partition) then
          if let some alt ← pickHandoverSuccessor st part (Int.ofNat e.partition) e.oldMaster pods repairDests ns then
            if alt != e.successor && (← handoverSuccessorOk st alt ((pods.find? (·.toNodeKey == alt)).map (·.uid) |>.getD "") (← podStatsOf alt ns)) then
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: successor {e.successor} is not accepted now ({succCls.label}); {alt} is, and takes its place"
              out := { entries := out.entries ++ [{ e with successor := alt }] }
              -- the fast loop ticks again at once (the new successor is ready)
              transit := true
              continue
      let mut heldMsg : Option String := none
      if e.phase == .requested && !succEligible then
        -- not even a candidate (replaced, not Ready, repair pending, not an
        -- Active slave) and no other slave accepted (the re-pick above):
        -- logged like the drain's own safe stop (CI 40858711976, copy-identity 13)
        heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} is not an Active, Ready slave without a pending repair and no other slave is accepted; the master is kept (no demote)"
      else if redemoted && succEligible && !succR3 then
        heldMsg := some s!"[flare-operator] HANDOVER p{e.partition}: started again after the demote (old master {e.oldMaster} is terminating, V1 stays, no rollback map): {e.successor} reads {succCls.label} and is not accepted yet: {redemoteWhy.getD "?"}"
      else if e.phase == .requested && succEligible && !succR3 then
        heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} reads {succCls.label}; the master is kept (no demote) until it reads eligible"
      else if e.phase == .requested && succEligible && succBinding.isNone then
        heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} does not report a complete identity (pod UID, boot id, copy id); no lossless handover without it"
      -- logged once per change of the reason, per partition
      let prevHeld := ((← handoverHeldLogRef.get).lookup e.partition)
      match heldMsg with
      | some m =>
        if prevHeld != some m then
          IO.eprintln m
          handoverHeldLogRef.modify fun l => (e.partition, m) :: l.filter (·.1 != e.partition)
      | none =>
        if prevHeld.isSome then handoverHeldLogRef.modify (·.filter (·.1 != e.partition))
      -- addendum 5: a silent successor of an open continuation is stopped
      -- only if its kubelet confirmed it (recorded by the node guard in
      -- status.handoverStops for this very pod UID); copied into the entry
      let e ← if contOn && e.successorStopped.isEmpty && !obs.successorAlive
            && (e.phase == .committingReplicas || (e.phase == .promoting && e.v2.isSome)) then do
          let uid := Handover.bindingUid e.successorBinding
          match ← Bridge.readHandoverStops crName ns with
          | .ok (_, stops) =>
            if !uid.isEmpty && stops.contains (e.successor, uid) then
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the kubelet confirmed the stop of the successor {e.successor} (uid {uid})"
              pure { e with successorStopped := uid }
            else pure e
          | .error err =>
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the recorded stops could not be read ({err}); the successor's stop stays unconfirmed"
            pure e
        else pure e
      -- addenda 6–9: a person's break-glass for this halted handover — the
      -- value, the webhook's receipt (HMAC), this hid and the successor's
      -- binding, an approval id not used before; consumed once (fencedBy,
      -- saved with the ledger; the annotations go on a later tick)
      let e ← if contOn && e.fencedBy.isEmpty && !obs.successorAlive && !Handover.successorStopConfirmed e
            && !e.hid.isEmpty && e.reason.startsWith "HALTED"
            && (e.phase == .committingReplicas || (e.phase == .promoting && e.v2.isSome)) then do
          match ← Fence.readInputs crName ns with
          | .ok (some value, receipt, recent) =>
            let key := (← Fence.ensureKey ns).getD ByteArray.empty
            match HandoverFence.consume key e.hid e.successorBinding false recent value receipt (← utcNowIso) with
            | .ok f =>
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: break-glass {f.value} by {f.username} (uid {f.userUid}, review {f.reviewUid}) consumed: the successor {e.successor} is declared stopped"
              Bridge.emitEvent crName ns "FlareHandoverFenced" s!"p{e.partition} {e.hid}: {f.username} declared the successor {e.successor} stopped ({f.value})" true
              pure { e with fencedBy := (HandoverFence.FencedBy.toJson f).compress }
            | .error why =>
              IO.eprintln s!"[flare-operator] {if receipt.isNone then "CRITICAL: " else ""}HANDOVER p{e.partition}: the handover-fenced value {value} is not used: {why}"
              pure e
          | .ok (none, _, _) => pure e
          | .error err =>
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the handover-fenced annotation could not be read ({err.take 200})"
            pure e
        else pure e
      -- the consumed fence is in the stored ledger: record the approval id
      -- and remove the annotations (once per process and hid)
      if !e.fencedBy.isEmpty && !(← fenceFinishedRef.get).contains e.hid && !(← handoverDirtyRef.get)
          && (Handover.find? (← handoverRef.get) e.partition).any (·.fencedBy == e.fencedBy) then
        if let some v := (Lean.Json.parse e.fencedBy).toOption.bind HandoverFence.FencedBy.fromJson? |>.bind (fun f => HandoverFence.parseValue? f.value) then
          Fence.finish crName ns v.approvalId
        fenceFinishedRef.modify (e.hid :: ·)
      -- SUCCESSOR PREWARM (docs/switch-latency-analysis.md, improvement 2): a PLANNED handover (every ledger
      -- entry is one; a failover has none) asks the successor to read its hot files into the page cache
      -- BEFORE V1, and waits for it at most prewarmBoundMs; on a timeout it goes on and the successor is
      -- as warm as it got (the window is never longer for it). Reads and the wait are in `requested`, so
      -- the old master keeps serving; the FSM is not stepped meanwhile (V1 is the step that ends `requested`).
      if e.phase == .requested && succEligible && succR3 && succBinding.isSome && oldSameProcess then
        let mine := (← prewarmIssuedRef.get).find? fun (p, k, _) => p == e.partition && k == e.successor
        let issuedMs := mine.bind (·.2.2)
        let unavailable := mine.isSome && issuedMs.isNone
        -- every RPC has a deadline of its own, never past what is left of the bound it belongs to: a flared that
        -- hangs cannot hold the tick (or V1) for kubectl's 30 s wall
        let reply ← match issuedMs with
          | some t0 =>
            match HandoverDrive.prewarmRpcDeadline (HandoverDrive.prewarmBoundMs - ((← IO.monoMsNow) - t0)) HandoverDrive.prewarmRpcCapMs with
            | some d => podCmdBounded e.successor ns HandoverDrive.prewarmStatusCmd d
            | none => pure none
          | none => pure none
        let finished := HandoverDrive.prewarmFinished (reply.bind HandoverDrive.prewarmState)
        let setIssued := fun (v : Option Nat) =>
          prewarmIssuedRef.modify fun l => (e.partition, e.successor, v) :: l.filter fun (p, _, _) => p != e.partition
        match HandoverDrive.prewarmStep true e.phase unavailable issuedMs finished now HandoverDrive.prewarmBoundMs with
        | .issue =>
          let r ← podCmdBounded e.successor ns HandoverDrive.prewarmCmd HandoverDrive.prewarmRpcCapMs
          let st := r.bind HandoverDrive.prewarmState
          if st == some "running" || HandoverDrive.prewarmFinished st then
            setIssued (some now)
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM issued to {e.successor} before V1 (bound {HandoverDrive.prewarmBoundMs} ms): {HandoverDrive.prewarmSummary r}"
            out := { entries := out.entries ++ [e] }
            transit := true
            continue
          else
            setIssued none
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM not started on {e.successor} ({HandoverDrive.prewarmSummary r}); V1 is not delayed"
            reportPrewarmOutcome crName ns e.partition e.successor (.notWarmed (HandoverDrive.prewarmRefusal r))
        | .wait =>
          out := { entries := out.entries ++ [e] }
          transit := true
          continue
        | .proceed =>
          if let some t0 := issuedMs then
            -- timed out: stop the run, and send V1 only after the stop is OBSERVED (flared's cancel returns once
            -- the worker has stopped; the status is polled for at most prewarmStopBoundMs). Past the bound V1 goes
            -- on, logged and counted: at most the one chunk already being read can overlap the window.
            let mut last := reply
            let mut stopped := finished
            let mut waited := 0
            if !finished then
              let res ← HandoverDrive.prewarmStopPhase (prewarmEnvOf e.successor ns)
                HandoverDrive.prewarmStopBoundMs HandoverDrive.prewarmStopPollMs
              if res.last.isSome then last := res.last
              stopped := res.stopped
              waited := res.waited
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM {if finished then "finished" else "TIMED OUT (cancelled)"} after {now - t0} ms (since start {now - e.startedMs} ms), V1 follows: {HandoverDrive.prewarmSummary last}"
            if !stopped then
              prewarmStopUnconfirmedRef.modify (· + 1)
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM STOP NOT CONFIRMED on {e.successor} within {HandoverDrive.prewarmStopBoundMs} ms (waited {waited} ms); V1 goes on, at most one chunk read (256 KB) can overlap the window"
            else if !finished then
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM stop confirmed on {e.successor} after {waited} ms"
            reportPrewarmOutcome crName ns e.partition e.successor (HandoverDrive.prewarmOutcome last)
            setIssued none
      -- PRE-DRAIN: a V1 about to start (the step would send it) waits, outside
      -- the master-absent window and while the old master keeps serving, for
      -- its backlog of forwards to the successor (a successor just recreated
      -- and catching up) to fall below `preDrainThreshold`, re-read every
      -- 100 ms, up to `preDrainBoundMs` or until the backlog stops falling and the
      -- successor's applied cursor stops advancing for `preDrainStallMs` (then V1 goes on as without it). Only
      -- a precondition: the drain proof in the window, Th and the promotion
      -- gates are untouched. Whatever this tick read before a wait (successor
      -- class, binding, baselines, the gates decided below) is stale after it,
      -- so a tick that waited ends here and the next one reads and decides
      -- everything afresh; V1 starts on a tick that took no wait read.
      if e.phase == .requested && e.v1.isNone && (Handover.step cfg e obs).2 == .send then
        let tickStart ← IO.monoMsNow
        let prior := (← preDrainRef.get).find? fun (p, s, _, _, _, _, _, _) => p == e.partition && s == e.startedMs
        let t0 := match prior with | some (_, _, t, _, _, _, _, _) => t | none => tickStart
        let firstN := match prior with | some (_, _, _, f, _, _, _, _) => f | none => obs.inFlightToSuccessor.getD 0
        let best0 : Handover.PreDrainBest := match prior with
          | some (_, _, _, _, b, bt, _, _) => (b, bt)
          | none => (firstN, tickStart)
        let succCursor := fun (out : Option String) => out.bind (statNat · "rocksdb_repl_last_lsn")
        let firstCursor := succCursor succOut
        let cursor0 : Handover.PreDrainCursor := match prior with
          | some (_, _, _, _, _, _, c, ct) => (c, ct)
          | none => (firstCursor, tickStart)
        let (d, lastN, reads, best, curs) ← Handover.preDrainReads obs.inFlightToSuccessor t0 best0 firstCursor cursor0 IO.monoMsNow
          (do pure ((← podStatsOf e.oldMaster ns).bind (statDest · "proxy_write_in_flight" e.successor)))
          (do pure (succCursor (← podStatsOf e.successor ns)))
          (IO.sleep Handover.drainRereadMs.toUInt32) (do pure ((← IO.monoMsNow) < tickStart + 1500))
        let waited := (← IO.monoMsNow) - t0
        let showN := fun (x : Option Nat) => match x with | some n => toString n | none => "unreadable"
        if d == .wait || reads > 0 then
          if prior.isNone then
            IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} above {Handover.preDrainThreshold} before V1 (successor cursor {showN firstCursor}); the old master keeps serving, re-read every {Handover.drainRereadMs} ms (bound {Handover.preDrainBoundMs} ms)"
          preDrainRef.modify fun l => (e.partition, e.startedMs, t0, firstN, best.1, best.2, curs.1, curs.2) :: l.filter (·.1 != e.partition)
          out := { entries := out.entries ++ [e] }
          transit := true
          continue
        if prior.isSome then
          if d == .bound then
            IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: bound {Handover.preDrainBoundMs} ms reached, in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}; V1 goes on as without a pre-drain (the window drains)"
          else if d == .stalled then
            IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}, no new low and no cursor advance for {Handover.preDrainStallMs} ms (lowest {best.1}): the backlog is not falling and the successor is not catching up (forwards to a successor that does not answer?); V1 goes on as without a pre-drain (the window drains)"
          else
            IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}"
          preDrainRef.modify (·.filter (·.1 != e.partition))
      -- V1 observed applied: the drain is read at once on a fresh reading of
      -- the old master, not a whole tick (pods, both execs, sleep) later
      -- while the drain is not proven the old master is read again every
      -- 100 ms (one exec, no pods list) for up to 1.5 s of this tick, then the
      -- tick goes on (lease renewal, the other partitions) and re-enters
      let rereadStart ← IO.monoMsNow
      let rereadFirst ← IO.mkRef true
      let lastPending ← IO.mkRef ""
      let (e1, act, mid) ← Handover.stepRereads cfg e obs (fun eMid => do
        if eMid.phase != e.phase && (← rereadFirst.get) then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {e.phase} -> {eMid.phase} after {now - e.phaseMs} ms (since start {now - e.startedMs} ms); the drain is read now"
        rereadFirst.set false
        let o2 ← stepTimed s!"HANDOVER p{e.partition}" "drain read (old master's stats)" (podStatsOf e.oldMaster ns)
        let obs2 : Handover.Obs := { obs with
          nowMs := ← IO.monoMsNow,
          oldMapVersion := o2.bind (statNat · "node_map_version"),
          oldBoot := o2.bind (statNat · "reconstruction_boot_id"),
          inFlightToSuccessor := o2.bind (statDest · "proxy_write_in_flight" e.successor),
          droppedToSuccessor := o2.bind (statDest · "proxy_write_dropped" e.successor),
          failedToSuccessor := o2.bind (statDest · "proxy_write_failed" e.successor) }
        -- not proven on this reading: why, with the numbers, once per change
        let why := Handover.drainPending eMid obs2
        if !why.isEmpty && why != (← lastPending.get) then
          lastPending.set why
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: drain not proven at {obs2.nowMs - eMid.demotedMs} ms after the demote (re-read every {Handover.drainRereadMs} ms, bound {cfg.handoverMs} ms): {why}"
        pure obs2) (IO.sleep Handover.drainRereadMs.toUInt32) (do pure ((← IO.monoMsNow) < rereadStart + 1500))
      let mut e := match mid with | some m => m | none => e
      -- the 100 ms window's pre-window steps, before V1 goes out: lease,
      -- generation, ConfigMap fence, barrier, open. A participant that does
      -- not speak the window leaves this handover on the legacy sequence;
      -- anything not ready keeps it requested (asked again, the start bound rules)
      let mut e1 := e1
      let mut act := act
      if winOn && e.phase == .requested && e1.phase == .demoting && act == .send && e1.gen == 0 then
        match ← stepTimed s!"HANDOVER p{e.partition}" "window pre-steps" <| windowPre crName ns identity leaseName st e1 pods repairDests with
        | .ready ew =>
          e1 := ew
          -- the promotion gates of V2 are decided now, against the state V1 will
          -- leave, so that nothing but a cheap re-validation is left for the
          -- window (a decision that does not stand later is dropped and the
          -- ordinary gates run then)
          let live ← stateRef.get
          let v1State := { Handover.apply live ew with nodeMapVersion := live.nodeMapVersion + 1 }
          let ucsP := { Handover.apply v1State { ew with phase := .promoting, drainProven := true } with
                        nodeMapVersion := live.nodeMapVersion + 2 }
          handoverCommitBindingRef.set [(ew.successor, ew.successorBinding)]
          handoverContinuedHistoryRef.set []
          handoverFencedOutRef.set []
          let okP ← stepTimed s!"HANDOVER p{e.partition}" "window pre-steps: promotion gates (before the window)" <|
            winCommit (.precompute (some (ew.successor, (succPod.map (·.uid)).getD "")) v1State ucsP)
          if !okP then
            IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the promotion gates could not be decided before the window; they run inside it"
        | .legacy why =>
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the legacy sequence is used ({why})"
        | .wait why =>
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: not started this tick ({why})"
          e1 := e
          act := .none
        | .stopped =>
          e1 := e
          act := .none
      -- THE ORDINARY SEQUENCE's promotion gates, decided before V1 on the same
      -- evidence (the demote reading of the successor, the state V1 leaves, the
      -- drain assumed proven: V2 is committed only after the drain is, and
      -- with the continuation off no continued history applies). The window
      -- then re-reads the successor once and commits; anything that differs
      -- runs the full gates as before (`.fastReread`)
      if e.phase == .requested && e1.phase == .demoting && act == .send && e1.gen == 0
          && !e1.successorBinding.isEmpty then
        -- a pending intent a crashed process (or an abort whose drop was lost)
        -- left for this partition and successor would refuse the decision
        let _ ← winCommit (.drop e1.partition e1.successor)
        legacyGatesBeforeV1 stateRef winCommit e1 ((succPod.map (·.uid)).getD "")
      if e.phase == .requested && e1.phase == .demoting then
        let demoteBoot := (PromotionEvidence.bindingOf none succOut).bootId.getD "?"
        -- the reading the drain then proves current (SAF-08: the successor's
        -- own process; the commit accepts the handover exception only for it)
        IO.eprintln s!"[flare-operator] PROMOTION EVIDENCE (handover demote, the successor's own R3 reading): {e.successor}={succCls.label} [boot {demoteBoot}] binding {e1.successorBinding}"
      -- a halted handover (addendum 4 §1 / 5 §2): CRITICAL and an Event once
      -- per reason; it resumes by the same rules once the successor answers
      -- or its kubelet confirms the stop
      if e1.reason.startsWith "HALTED" && e1.reason != e.reason then
        IO.eprintln s!"[flare-operator] CRITICAL: HANDOVER p{e.partition} {e.oldMaster} -> {e.successor} ({e1.phase}): {e1.reason}"
        Bridge.emitEvent crName ns "FlareHandoverSuccessorUnfenced" s!"p{e.partition} {e1.phase}: {e1.reason}" true
      if e1.phase != e.phase then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {e.phase} -> {e1.phase} after {now - e.phaseMs} ms (since start {now - e.startedMs} ms){if e1.reason.isEmpty || e1.reason == e.reason then "" else s!" — {e1.reason}"}"
        if e1.phase == .aborted then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} observed at the abort: successor eligible={succEligible}, old master same pod={oldSameProcess}, old map v={obs.oldMapVersion} (V1 {e.v1}), boot {obs.oldBoot} (start {e.oldBoot}), in flight={obs.inFlightToSuccessor}, dropped={obs.droppedToSuccessor} (start {e.dropped0}), failed={obs.failedToSuccessor} (start {e.failed0})"
      -- the phase the line above reported: a later step of this tick (the
      -- prepare, the targeted send and its short reading that goes on to
      -- promoting) moves the entry on without that line, so the change is
      -- reported once more where the tick ends
      -- a window that ends without V2 (aborted / rolling back, no V2 sent): the
      -- history intent its precomputation persisted is not pending any more
      if e1.v2.isNone && e1.phase != e.phase
          && (e1.phase == .aborted || e1.phase == .rollingBack) then
        let _ ← winCommit (.drop e.partition e.successor)
      let loggedPhase := e1.phase
      let loggedPhaseMs := e.phaseMs
      -- V2 promotes an existing copy: it goes through the pass's promotion
      -- commit (fresh evidence, pod identity, the authoritative-history
      -- intent persisted before the map). A refused V2 is not retried
      -- blindly: before promoting the handover rolls back to the old master
      -- (or, with the old master gone, leaves the partition to the failover
      -- rules).
      -- DURABILITY: a map is committed only after the ledger holds the phase
      -- that asks for it (its version is recorded afterwards; a restart in
      -- between finds the phase with no version and sends the map again).
      -- Not saved = nothing committed this tick: the entry stays as it was.
      let durable := fun (x : Handover.Entry) => stepTimed s!"HANDOVER p{x.partition}" s!"status write ({x.phase}{if x.v2.isSome then ", V2 recorded" else ""})" do
        -- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, unset in production;
        -- see HandoverDrive.SaveSeam): the write of one phase is reported as
        -- failed, either after it was performed (ambiguous) or without it
        let seam ← statusWriteSeam .act [x]
        let (doWrite, seamOk) := HandoverDrive.SaveSeam.outcome (seam.map (·.1)) x
        let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
          y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
        if !seamOk then
          if doWrite then
            -- performed, the answer lost: the operator does not know it is there
            let known ← handoverDurableRef.get
            let _ ← (if HandoverDrive.guarded contOn x then casSave l x else do
              let r ← WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
              pure r.toBool)
            handoverDurableRef.set known
          handoverDirtyRef.set true
          IO.eprintln s!"[flare-operator] TEST SEAM: the {x.phase} status write of p{x.partition} {if doWrite then "was performed and is reported as failed (ambiguous)" else "is refused (unpersisted)"} (FLARE_TEST_STATUS_WRITE_FAIL_FILE); its {x.phase} step is NOT taken this tick"
          pure false
        else
        if HandoverDrive.guarded contOn x then casSave l x else
        -- TEST SEAM (FLARE_TEST_HANDOVER_SAVE_FAIL_FILE, unset in
        -- production): while the named file exists in this container, the
        -- save fails as an API error would (node-ops-switch-*-savefail)
        let seamFail ← match ← IO.getEnv "FLARE_TEST_HANDOVER_SAVE_FAIL_FILE" with
          | some f => System.FilePath.pathExists f
          | none => pure false
        let saved ← if seamFail then pure (Except.error "TEST SEAM: FLARE_TEST_HANDOVER_SAVE_FAIL_FILE is present")
          else WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
        match saved with
        | .ok _ =>
          handoverDurableRef.set l
          handoverDirtyRef.set false
          pure true
        | .error err =>
          handoverDirtyRef.set true
          IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the ledger could not be saved ({err}); its {x.phase} map is NOT committed this tick"
          pure false
      -- history continuation: .prepare — the phase is written first (CAS),
      -- then the reads and sends; nothing active changes
      if act == .prepare && e1.gen > 0 then
        -- a window entry: the in-window sequence (the V1 tick's own run did
        -- not finish: asked again here, every operation is idempotent)
        match ← windowSeq ns e1 pods (do pure (← stateRef.get).nodeMapVersion) now with
        | .sealed e' => e1 := e'; act := .send
        | .rollBack e' => e1 := e'; act := .send
        | .stopped => e1 := e; act := .none
        | .again => e1 := e; act := .none
      else if act == .prepare then
        -- (P-A) No status write of `preparing`: the ledger stays `demoting`
        -- through the drain and the prepare, and the handover id the prepare
        -- uses is derived from the stored entry (partition, attempt, demote
        -- time: `HandoverDrive.derivedHid`), so a restart sends the same
        -- idempotent requests. The pending records a prepare leaves are inert
        -- (a commit needs an `arm`, sent only after the write of
        -- `committingReplicas`); every abort or rollback after V1 discards
        -- them under the derived id (`discardDerived`). The lease is still
        -- confirmed before the first request that changes anything.
        let written : IO Bool := pure true
        let prepared ← stepTimed s!"HANDOVER p{e.partition}" "continuation prepare (all)" <| continuationPrepare ns st e1 pods repairDests now (e.demotedMs + cfg.handoverMs + HandoverDrive.pendingGraceMs) written
          (do match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceNow leaseName ns identity) with | .ok held => pure held | .error _ => pure false) leaseName identity
        -- the write is awaited whatever the prepare returned (a path that
        -- sent nothing may not have reached it); a write not confirmed drops
        -- the result: the entry stays as it was
        match HandoverWindow.prepareResult (← written) prepared with
        | some e' =>
          e1 := e'
          -- prepared: V2 is committed and sent to the prepared replicas
          -- in this same tick (the step of committingReplicas without V2
          -- asks for exactly that whatever the reading; it only waited
          -- for the next tick). With no replica prepared the entry is
          -- promoting and the ordinary send below takes it.
          if e'.phase == .committingReplicas && e'.v2.isNone then
            act := .sendTargeted
            e := e'
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared; V2 is committed in this tick"
          else act := .none
        | none =>
          if !(← written) then e1 := e
          act := .none
      -- .sendTargeted — V2 to the prepared replicas only (addendum 1/2/3):
      -- their binding is read again first; a replica that changed is dropped
      -- (CAS) and, in the same process, told to discard; V2 is committed
      -- through the promotion gates like the promoting path and recorded
      -- (CAS) before it is sent to the replicas not yet confirmed committed
      if act == .sendTargeted then
        let hid := e1.hid
        let nowB : List (String × Option String) ← stepTimed s!"HANDOVER p{e.partition}" "read: prepared replicas' binding" do
          parMap e1.prepared fun (k, _) => do pure (k, contBinding pods k (← podCmdOf k ns "stats"))
        let (eDrop, dropped) := HandoverDrive.dropChanged e1 nowB
        let mut proceed := true
        if !dropped.isEmpty then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared replica(s) {dropped.map (·.1)} changed pod, process or copy (or are unreadable) since the prepare: dropped from the continuation (they rebuild)"
          if (← durable eDrop) then
            e1 := eDrop
            for (k, same) in dropped do
              if same then
                discardHistory ns hid [k]
            -- none left after V2: promoting with the hid kept (the successor's
            -- own prepare stands, it is armed by the promoting send); before
            -- V2 the entry stays and commits V2 for the successor alone
            if e1.prepared.isEmpty && e1.phase != .committingReplicas then
              act := .send
              proceed := false
          else
            e1 := e
            act := .none
            proceed := false
        if proceed then
          let mut justCommitted := false
          if e1.v2.isNone then
            -- (A) the promotion gates of V2 were decided before V1 (the same
            -- evidence, against the state V1 leaves, with the drain assumed
            -- proven). In the window only the successor is read again, beside
            -- the ledger write that precedes the commit: its pod UID, boot and
            -- copy id (the binding), its Ready condition and its stats (the
            -- reading the commit decision is made on), against the live map's
            -- version, the cluster map's members and the intents still
            -- pending. Anything that differs, or cannot be read, runs the full
            -- gates (`windowFastCommit`: fail closed).
            let fastPossible := e1.gen == 0 && e1.drainProven && e1.fencedOut.isEmpty && !e1.successorBinding.isEmpty
              && !(← windowNoFast e.partition)
            let freshTask ← if fastPossible then
                some <$> IO.asTask (prio := .dedicated) (readSuccessorFresh e1.successor ns)
              else pure none
            -- (a) the required participants' own replies, read beside the ledger write
            let hintTask ← if fastPossible && (← windowHintRef.get).isSome then
                some <$> IO.asTask (prio := .dedicated) (windowHintReads ns (e1.successor :: e1.prepared.map (·.1)))
              else pure none
            if !(← durable e1) then
              e1 := e
              act := .none
              proceed := false
            else
              let before ← stateRef.get
              handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
              -- (a) before the V2 commit: the participants are the pods fixed before V1, else the full gates
              let hintStands ← match hintTask with
                | some t => match t.get with
                  | .ok rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
                  | .error _ => hintUseRef.set false; pure false
                | none => pure true
              let fastDone ← match freshTask with
                | some t =>
                  let d ← if !hintStands then pure false else
                    stepTimed s!"HANDOVER p{e.partition}" "V2 commit decided before V1, successor re-read" <|
                      winCommit (.fastRereadWith (Handover.apply before e1) t)
                  if d then
                    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map commit (gates decided before V1, successor re-read): fast path taken"
                  pure d
                | none => pure false
              -- the gates decided before V1 left an intent pending: a commit that did not use it drops it first
              if !fastDone then let _ ← winCommit (.drop e1.partition e1.successor)
              let ok ← if fastDone then pure true else
                stepTimed s!"HANDOVER p{e.partition}" "V2 promotion commit (gates)" <|
                  commitPromote (if e1.drainProven then some (e1.successor, (succPod.map (·.uid)).getD "") else none) (Handover.apply before e1)
              let after ← stateRef.get
              let promoted := (after.lookupNode e1.successor).any (·.role == FlareRole.Master)
                && after.nodeMapVersion != before.nodeMapVersion
              if ok && promoted then
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 committed as v{after.nodeMapVersion} (promotion gates passed); it goes to the prepared replicas first"
                e1 := Handover.recordSent e1 after.nodeMapVersion
                -- (c) the ledger names the exact V2 intent: version, payload digest, participants
                e1 := Handover.withIntent e1 (Handover.payloadDigest after) (e1.successor :: e1.prepared.map (·.1))
                justCommitted := true
                -- the gate sees this V2 (unrecorded until a confirmed write) before any other entry sends
                handoverRef.modify fun l => Handover.upsert l e1
              else
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the promotion of {e1.successor} was REFUSED by the promotion gates (before any replica committed): {(← promotionRefusalRef.get).trim.replace "[flare-operator] " ""} (gate ok={ok}, promoted={promoted}, attempt {e1.attempt}, hid {e1.hid})"
                discardHistory ns hid (e1.successor :: e1.prepared.map (·.1))
                if oldSameProcess then
                  e1 := { e1 with phase := .rollingBack, phaseMs := now, committed := [],
                                  reason := "the promotion gates refused the successor: back to the old master" }
                  act := .send
                else
                  e1 := { e1 with phase := .aborted, phaseMs := now, noRollback := true,
                                  reason := "the promotion gates refused the successor and the old master is gone: the failover rules apply" }
                  act := .finish
                proceed := false
          let mut targets := (e1.prepared.map (·.1)).filter fun k => !e1.committed.contains k
          if proceed then
            -- addendum 11: each prepared replica not yet committed is armed
            -- for this exact V2 (idempotent) BEFORE the map goes to it; one
            -- whose arm fails is dropped by CAS (it rebuilds) — unless a
            -- fresh read shows it committed
            if !targets.isEmpty && e1.v2.isSome && contOn && (justCommitted || now >= lastTargeted + 1000) then
              if let some v2 := e1.v2 then
                -- the arm requests go to the replicas at once; the fresh reading
                -- after a refused one follows on that replica's own task
                let armed ← stepTimed s!"HANDOVER p{e.partition}" s!"arm on {targets.length} prepared replica(s)" do
                  parMap targets fun k => do
                    let r ← podCmdOf k ns (HandoverDrive.armCmd hid v2)
                    let res := r.bind HandoverDrive.historyResult
                    if HandoverDrive.armOk res then pure (k, res, (none : Option HandoverDrive.Reading))
                    else pure (k, res, some (← contReading pods k ns))
                let mut failed : List String := []
                for (k, res, rd?) in armed do
                  if let some rd := rd? then
                    match e1.prepared.lookup k with
                    | some b =>
                      if rd.committed e1 b v2 then
                        e1 := { e1 with committed := (e1.committed ++ [k]).eraseDups }
                      else
                        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: arm of {hid} for v{v2} on {k} answered {res.getD "nothing"}: dropped from the continuation (it rebuilds)"
                        failed := failed ++ [k]
                    | none => pure ()
                if !failed.isEmpty then
                  let eArm := HandoverDrive.dropPrepared e1 failed
                  if (← durable eArm) then
                    e1 := eArm
                    discardHistory ns hid failed
                    if e1.phase != .committingReplicas then
                      act := .send
                      proceed := false
                  else
                    proceed := false
                    act := .none
                targets := (e1.prepared.map (·.1)).filter fun k => !e1.committed.contains k
          let mut advance := false
          if proceed then
            if !targets.isEmpty && e1.v2.isSome && (justCommitted || now >= lastTargeted + 1000) then
              if (← durable e1) then
                v2CrashPoint "after-v2-record"
                lastTargeted := now
                -- a send SKIPPED because the live map moved (a registration
                -- after the V2 commit) never went out: the replicas stay
                -- armed for a version that will not be published, and the
                -- deadline must not read that as "no replica committed".
                -- The round arms the replicas again for live + 1, commits
                -- exactly that version only if the live map has not moved
                -- since, records it (CAS) and sends again, through the same
                -- fences, at most `armRetryMax` times while the pass's bound
                -- allows. A send that still did not go out stays unsent
                -- (Obs.v2Unsent: no rollback for it, the next round retries).
                let mut okSend := false
                let mut published := false
                let mut tries := 0
                let mut go := true
                let mut sendNow := true
                while go do
                  go := false
                  if sendNow then
                    let n0 ← targetedSendCountRef.get
                    okSend ← stepTimed s!"HANDOVER p{e.partition}" "targeted V2 send" <| publishTo "handover (prepared replicas)" targets
                    v2CrashPoint "after-targeted-publish"
                    let v2Now := e1.v2.getD 0
                    -- started with V2 itself: a send that started with another
                    -- version (the live map moved before it) is not V2
                    published := HandoverDrive.targetedCarried v2Now n0 (← targetedSendCountRef.get) (← targetedResultsRef.get).head?
                    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 sent to the prepared replicas {targets}: reply-confirmed={okSend} carried-v{v2Now}={published}"
                    if published then
                      v2UnsentRef.modify (·.filter (· != (e.partition, v2Now)))
                    else
                      v2UnsentRef.modify fun l => if l.contains (e.partition, v2Now) then l else ((e.partition, v2Now) :: l).take 32
                      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the targeted V2 (v{v2Now}) was NOT published (skipped, held, or sent as another version: the live map moved or a gate held it); it is not read as refused"
                  if !published && Handover.targetedRetryDue e1 tries && (← IO.monoMsNow) < bound then
                    tries := tries + 1
                    -- a replica that already committed the old V2 (its map
                    -- arrived: a started delivery the operator had not read yet)
                    -- is read first and left alone: it is not re-armed (flared
                    -- refuses an arm once committed) and not sent again
                    let fresh ← parMap targets fun k => do pure (k, ← contReading pods k ns)
                    e1 := HandoverDrive.confirmCommitted e1 fresh
                    targets := targets.filter fun k => !e1.committed.contains k
                    let liveV := (← stateRef.get).nodeMapVersion
                    let armedAll ← stepTimed s!"HANDOVER p{e.partition}" s!"arm on {targets.length} prepared replica(s) (retry)" do
                      parMap targets fun k => do
                        let r ← podCmdOf k ns (HandoverDrive.armCmd hid (liveV + 1))
                        pure (HandoverDrive.armOk (r.bind HandoverDrive.historyResult))
                    if targets.isEmpty then
                      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: every prepared replica already committed the V2 it was armed for ({e1.committed}): nothing is armed or sent again"
                    else if !armedAll.all id then
                      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the retry's arm of {hid} for v{liveV + 1} was refused on a prepared replica; the next tick handles it"
                    else
                      let xs := e1
                      let committed ← stateRef.modifyGet fun cur =>
                        match Handover.armRetryCommit liveV cur.nodeMapVersion with
                        | some v => (some v, { Handover.apply cur xs with nodeMapVersion := v })
                        | none => (none, cur)
                      match committed with
                      | none =>
                        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map moved again before the retry's commit (armed for v{liveV + 1}, nothing committed); armed again"
                        sendNow := false
                        go := true
                      | some v =>
                        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 committed as v{v} (retry {tries}, armed for v{liveV + 1}); it goes to the prepared replicas"
                        v2UnsentRef.modify fun l => ((e.partition, v) :: l.filter (·.1 != e.partition)).take 32
                        e1 := { e1 with v2 := some v }
                        if (← durable e1) then
                          sendNow := true
                          go := true
                -- the replicas' commit is read at a short interval right here
                -- (same predicate as the tick's reading), not a tick later: a
                -- tick is the pods list, the stats reads and the status write
                let pollStart ← IO.monoMsNow
                let mut pending := if published then targets else []
                let mut polls := 0
                while !pending.isEmpty && polls < 12 && (← IO.monoMsNow) < pollStart + 2500 do
                  if polls > 0 then IO.sleep 150
                  polls := polls + 1
                  let rs ← parMap pending fun k => do pure (k, ← contReading pods k ns)
                  e1 := HandoverDrive.confirmCommitted e1 rs
                  pending := pending.filter fun k => !e1.committed.contains k
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared replicas read after the send ({polls} reading(s), {(← IO.monoMsNow) - pollStart} ms): committed {e1.committed}"
                if HandoverDrive.allCommitted e1 then
                  e1 := Handover.toPhase e1 .promoting (← IO.monoMsNow)
                  advance := true
              else
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 is recorded; it is sent to the prepared replicas once the status write succeeds"
            act := if advance then .send else .none
      -- (the write is its own statement: an action inside the condition of an
      -- `if` is run before the condition, so it was made in every tick)
      -- (a window entry is not written here: the node-side open/sealed records and
      -- the intent decided before the window carry a restart; the entry is written
      -- after V2, design revision 3 §S4-3)
      -- (d) the ordinary sequence's fast commit re-reads the successor (its pod, Ready, deletion,
      -- stats), the lease and the required participants' own replies BESIDE the `promoting`
      -- write, not after it: three reads that depend on nothing the write does. The commit
      -- uses them only after the write is confirmed; a write that is not drops them.
      let legacyFastCand := act == .send && e1.phase == .promoting && e1.v2.isNone && e1.gen == 0
        && e1.drainProven && e1.fencedOut.isEmpty && !(← windowNoFast e.partition)
      let legacyFresh ← if legacyFastCand then
          some <$> IO.asTask (prio := .dedicated) (readSuccessorFresh e1.successor ns)
        else pure none
      let legacyLease ← if legacyFastCand then
          some <$> IO.asTask (prio := .dedicated) (WindowApiLog.bounded "lease read" (.error "deadline") (Bridge.getLease leaseName ns))
        else pure none
      let legacyHint ← if legacyFastCand && (← windowHintRef.get).isSome then
          some <$> IO.asTask (prio := .dedicated) (windowHintReads ns [e1.successor])
        else pure none
      if HandoverDrive.recordBeforeCommit act e1 && e1.gen == 0 then
        if !(← durable e1) then
          (e1, act) := HandoverDrive.afterWrite false e e1 act
      -- a window entry: the records were armed for the live version + 1 at
      -- the seal; if the live map moved since, they are armed again now (a
      -- successor that cannot be armed is rolled back, not promoted)
      if act == .send && e1.gen > 0 && e1.phase == .promoting && e1.v2.isNone then
        let liveNow := (← stateRef.get).nodeMapVersion
        if WindowProto.rearmNeeded e1.winArm liveNow then
          match ← stepTimed s!"HANDOVER p{e.partition}" "window re-arm (the live map moved)" (windowRearm ns e1 (WindowProto.armVersionFor liveNow)) with
          | some e' => e1 := e'
          | none =>
            IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the successor could not be armed again for v{WindowProto.armVersionFor liveNow}; rolling back"
            e1 := WindowProto.toRollBack e1 now "the successor could not be armed for the version V2 takes"
      if act == .send && e1.phase == .promoting && e1.v2.isNone then
        let before ← stateRef.get
        -- the lossless exception only after a drain proven clean
        handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
        handoverFencedOutRef.set (if e1.fencedOut.isEmpty then [] else [e1.fencedOut])
        handoverContinuedHistoryRef.set (if !e1.fencedOut.isEmpty && !e1.contMasterId.isEmpty && !e1.toEpoch.isEmpty
          then [(e1.successor, e1.contMasterId, e1.toEpoch)] else [])
        -- a window entry: the gates were decided before the window; only the
        -- cheap re-validation runs here (false = the ordinary gates)
        let seamRefuse ← if e1.gen > 0 then windowFailSeam "promotion" else pure false
        let noFast ← windowNoFast e.partition
        let fastDone ← if e1.gen > 0 && !seamRefuse && !noFast then
            -- (a) before the V2 commit the required participants (the successor and the sealed
            -- replicas) are shown to be the pods fixed before V1; else the full gates
            let hintStands ← if (← windowHintRef.get).isSome then
                match ← windowHintReads ns (e1.successor :: e1.prepared.map (·.1)) with
                | rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
              else pure true
            if !hintStands then pure false else
            stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates decided before the window)" <|
              winCommit (.fast (Handover.apply before e1))
          else if e1.gen == 0 && e1.drainProven && e1.fencedOut.isEmpty && !noFast then
            -- the lease, the successor and the participants were read beside the `promoting`
            -- write above: the reading stands in for the publish's own renew-and-read
            -- while it is younger than `leaseReuseMs` (`leaseStandingNow`: this
            -- operator the holder, not expired, time to spare — nobody else can
            -- take the lease before it expires)
            let hintStands ← match legacyHint with
              | some t => match t.get with
                | .ok rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
                | .error _ => hintUseRef.set false; pure false
              | none => pure true
            let done ← if !hintStands then pure false else
              stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates decided before V1, successor re-read)" <|
                match legacyFresh with
                | some t => winCommit (.fastRereadWith (Handover.apply before e1) t)
                | none => winCommit (.fastReread (Handover.apply before e1))
            if let some lt := legacyLease then
              if let .ok (.ok li) := lt.get then Bridge.rememberLease identity li
            if done then
              IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map commit (gates decided before V1, successor re-read): fast path taken"
            pure done
          else pure false
        if !fastDone && !seamRefuse then let _ ← winCommit (.drop e1.partition e1.successor)
        let ok ← if seamRefuse then pure false else if fastDone then pure true else
          stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates)" <|
            commitPromote (if e1.drainProven then some (e1.successor, (succPod.map (·.uid)).getD "") else none) (Handover.apply before e1)
        let after ← stateRef.get
        let promoted := (after.lookupNode e1.successor).any (·.role == FlareRole.Master)
          && after.nodeMapVersion != before.nodeMapVersion
        if ok && promoted then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map committed as v{after.nodeMapVersion} (promotion gates passed)"
          sent := true
          v2Sent := v2Sent ++ [(e.partition, e.startedMs)]
          e1 := Handover.recordSent e1 after.nodeMapVersion
          e1 := Handover.withIntent e1 (Handover.payloadDigest after) (e1.successor :: e1.prepared.map (·.1))
          -- the window's V2 carries the generation and the handover id (flared
          -- lets a node become master only for a sealed record of that hid);
          -- it IS the full send: the records were armed by the seal
          if e1.gen > 0 then
            Server.tagMap after.nodeMapVersion e1.gen e1.hid
            e1 := { e1 with fullSent := true, successorArmed := true }
            -- the successor is sent this version by the handover itself (the
            -- hold of an armed successor lets the handover's own send through),
            -- and a send that did not reach it reopens the full send
            ownSends := ownSends ++ [(e1.successor, after.nodeMapVersion)]
            armedSends := armedSends ++ [(e.partition, after.nodeMapVersion)]
          act := .none
        else
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the promotion of {e1.successor} was REFUSED by the promotion gates: {(← promotionRefusalRef.get).trim.replace "[flare-operator] " ""} (gate ok={ok}, promoted={promoted}, attempt {e1.attempt}, hid {e1.hid}, gen {e1.gen}, live map v{before.nodeMapVersion} -> v{after.nodeMapVersion}, window arm {e1.winArm})"
          if !e1.fencedOut.isEmpty then
            -- a replacement after commits: never back to the old master (the
            -- committed replicas refuse its epoch); held, asked again next tick
            let why := s!"HALTED: the promotion gates refused {e1.successor}, the committed replica replacing the stopped successor {e1.fencedOut}: nothing is promoted, nothing rolled back"
            if e1.reason != why then
              IO.eprintln s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: {why}"
              Bridge.emitEvent crName ns "FlareHandoverSuccessorUnfenced" s!"p{e.partition}: {why}" true
            e1 := { e1 with reason := why }
            act := .none
          else if oldSameProcess then
            e1 := { e1 with phase := .aborted, phaseMs := now, reason := "the promotion gates refused the successor" }
            act := .send
          else
            e1 := { e1 with phase := .aborted, phaseMs := now, noRollback := true,
                            reason := "the promotion gates refused the successor and the old master is gone: the failover rules apply" }
            act := .finish
      -- EVERY path that can send the rollback map V1' passes here (the leader's
      -- own in-window rollback after a fence / seal / re-arm failure, the
      -- refused promotion, the legacy ordered handover's abort): V1' makes the
      -- old master the master again, and a pod with a deletionTimestamp exits
      -- after its preStop drain, taking what it acknowledged meanwhile with
      -- it (the 94 s master-absent / ACK-loss class). Fail closed: only a
      -- listed, live old master gets V1'; a terminating one is never rolled
      -- back to, the partition is handed over again to the next live,
      -- caught-up candidate (the window: `windowReHandover` under the current
      -- generation; the legacy sequence: a new ordered handover). The pods are
      -- read again right here (the tick's list may predate the deletion).
      if act == .send && Handover.rollbackDue e1 then
        let fresh ← Bridge.listFlaredPodsE crName ns
        let (listed, term, freshPods) := match fresh with
          | .ok ps => (ps.any (fun p => e1.isOldPod p.toNodeKey p.uid),
                       ps.any (fun p => p.toNodeKey == e1.oldMaster && p.terminating), ps)
          | .error _ => (false, false, pods)
        match Handover.rollbackGuard e1 listed term with
        | .send => pure ()
        | .hold =>
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: no rollback map V1' this tick: the old master {e1.oldMaster}'s pod is not listed under its UID (gone, replaced or unreadable); the entry's own rules apply next tick"
          act := .none
        | .reHandover =>
          -- the next live, caught-up candidate: the entry's own successor while
          -- its pod is ready, else the pick of a new handover
          let succ? ← do
            let ok := fun (k : String) => freshPods.any fun p => p.toNodeKey == k && p.ready && !p.terminating
            if ok e1.successor then pure (some e1.successor) else
            match st.partitionMap.find? (fun (i, _) => i == e1.partition) with
            | some (_, part) =>
              let c ← pickHandoverSuccessor st part (Int.ofNat e1.partition) e1.oldMaster freshPods repairDests ns
              pure (c.filter ok)
            | none => pure none
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the old master {e1.oldMaster} is TERMINATING: no rollback map V1' (it would lose the acknowledged writes the pod's exit takes); handing over again to {succ?.getD "(no live candidate)"} ({if e1.gen > 0 then "fresh window under generation " ++ toString e1.gen else s!"new ordered handover, attempt {e1.attempt + 1} of {cfg.maxAttempts}"})"
          match succ? with
          | none =>
            -- nothing to hand over to: V1' is NOT sent; the entry stays (asked
            -- again next tick) until a candidate is ready or the pod is gone
            e1 := Handover.halt e1 "the old master is terminating and no live, caught-up candidate exists: no rollback map"
            act := .none
          | some succ =>
            if e1.gen > 0 then
              match ← windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e1.hid}" e1 e1.gen now freshPods succ winCommit (fun x => durable x) with
              | some ew => e1 := ew
              | none => e1 := e
              act := .none
            else if e1.attempt >= cfg.maxAttempts then
              e1 := Handover.abandonRollback e1 now "the old master is terminating, no rollback map, and the attempts are used up: the failover rules apply"
              act := .finish
            else
              -- (P-A) the OLD attempt's handover id is discarded (it is derived
              -- from the fields `restartAfterDemote` clears) before the entry is
              -- reset; not confirmed on every pod = the entry waits (its pending
              -- record's own deadline ends the wait)
              let confirmed ← if contOn then
                  discardDerived ns (HandoverDrive.derivedHid e1) (HandoverDrive.derivedDiscardTargets e1 (discardPodKeys freshPods st e1.partition))
                else pure true
              if HandoverDrive.mayRestartAfterDemote cfg e1 confirmed now then
                e1 := Handover.restartAfterDemote e1 succ now
              else
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the new attempt waits: the discard of the handover id {HandoverDrive.derivedHid e1} is not confirmed on every pod yet"
              act := .none
      -- (B) a continuation's `promoting` entry whose V2 the ledger already names
      -- (the write of `committingReplicas` + V2 precedes the targeted send, the
      -- arm and every publish) is written AFTER its V2 full publish
      let liveNow ← stateRef.get
      let liveNowV := liveNow.nodeMapVersion
      let liveDigest := if act == .send && e1.v2.isSome then Handover.payloadDigest liveNow else ""
      -- (only the recorded V2 itself: the live map is at its version AND has its payload digest;
      -- if the live map moved, the full send takes a new version and is written first)
      let afterV2 := HandoverDrive.writeAfterV2Publish contOn act e1 (← handoverDurableRef.get).entries
        && HandoverDrive.fixedVersionIntent true e1 liveNowV liveDigest == e1.v2
      if afterV2 then
        deferredV2 := deferredV2 ++ [e1.partition]
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the status write of promoting is made after the V2 publish (the ledger names V2 v{e1.v2.getD 0} already)"
      if HandoverDrive.recordBeforeSend act && !afterV2 then
        if !(← durable e1) then
          -- the window's pre-steps opened records the ledger never got to name:
          -- they are discarded now (else the next tick's hid meets another_pending)
          if e1.gen > 0 && e.gen == 0 then
            let _ ← windowDiscard ns e1 e1.gen (e1.prepared.map (·.1))
          (e1, act) := HandoverDrive.afterWrite false e e1 act
      -- the 100 ms window: V1' goes only after the successor's `discard`
      -- (under the entry's generation) succeeded — that makes the handover's
      -- commit impossible for ever, so a V2 that a stopped leader still holds
      -- cannot make a second master. Unconfirmed = nothing is sent this tick.
      if act == .send && e1.gen > 0 && e1.v1.isSome && e1.vBack.isNone && !e1.noRollback && !e1.winDiscarded
          && (e1.phase == .rollingBack || e1.phase == .aborted) then
        windowSeam "before-v1prime"
        let res ← stepTimed s!"HANDOVER p{e.partition}" "window discard (before V1')" <|
          windowDiscard ns e1 e1.gen (e1.prepared.map (·.1) ++ ((match st.partitionMap.find? (fun (i, _) => i == e.partition) with
            | some (_, part) => part.slaves
            | none => [])))
        if res == .stale then
          windowSuperseded "discard: stale_leader"
          e1 := e
          act := .none
        else if WindowProto.mayRollBackMap res false then
          windowSuccessorSilence crName ns e.partition true ""
          let _ ← winCommit (.drop e.partition e.successor)
          e1 := { e1 with winDiscarded := true }
        else
          windowSuccessorSilence crName ns e.partition false s!"discard {repr res}"
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the successor's discard is not confirmed ({repr res}); V1' is NOT sent (asked again next tick)"
          act := .none
      -- rolling back or aborting after V1: the pending records go under the
      -- derived handover id, after the map is out (`discardDue`, below)
      -- addendum 11: before the promoting full send that follows a
      -- continuation, the successor is armed for V2 (a refusal is logged and
      -- the ordinary promotion goes on: it advances its epoch, the committed
      -- replicas rebuild, no data is lost). That send carries V2 itself (no
      -- new version) while the live map is still V2: the successor commits
      -- only on the exact version it was armed for.
      let contFull := act == .send && contOn && e1.phase == .promoting && !e1.hid.isEmpty && !e1.fullSent
      let liveSt ← stateRef.get
      let liveV := liveSt.nodeMapVersion
      let fixedV : Option Nat := HandoverDrive.fixedVersionIntent contFull e1 liveV (if contFull then Handover.payloadDigest liveSt else "")
      if contFull then
        if let some v2 := e1.v2 then
          let sendV := match fixedV with | some v => v | none => liveV + 1
          if let some fv := fixedV then
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the ledger's V2 intent (v{fv}, payload {e1.v2Digest.take 8}, participants {e1.v2Parts}) is sent as it is: the live map is that V2; nothing is committed again"
          else if e1.v2 == some liveV && !e1.v2Digest.isEmpty then
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map is at v{liveV} but does not carry the payload the ledger's V2 intent names ({e1.v2Digest.take 8}): it is not resent as that V2; the version-advance path commits and records before it publishes"
          let r ← stepTimed s!"HANDOVER p{e.partition}" "arm on the successor" <| podCmdOf e1.successor ns (WindowProto.armLine e1.gen e1.hid sendV)
          let res := r.bind HandoverDrive.historyResult
          if HandoverDrive.armOk res then
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: successor {e1.successor} armed for v{sendV} (V2 = v{v2}; {res.getD ""})"
            e1 := { e1 with successorArmed := true }
          else
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: arm of {e1.hid} for v{sendV} on the successor {e1.successor} answered {res.getD "nothing"}: the ordinary promotion goes on (it advances its epoch; committed replicas rebuild)"
      let armedV := match fixedV with | some fv => fv | none => liveV + 1
      let contArmed := contFull && e1.successorArmed
      let e2 ← if act == .send then do
          let v ← stateRef.modifyGet fun cur =>
            let v := match fixedV with
              | some fv => if cur.nodeMapVersion == fv then fv else cur.nodeMapVersion + 1
              | none => cur.nodeMapVersion + 1
            (v, { Handover.apply cur e1 with nodeMapVersion := v })
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: {e1.phase} map committed as v{v}"
          -- a window handover's V1 / V1' carry its generation (flared refuses
          -- a map of an older one)
          if e1.gen > 0 then Server.tagMap v e1.gen ""
          sent := true
          if e1.phase == .demoting then v1Sent := v1Sent ++ [(e.partition, e.startedMs)]
          if e1.phase == .promoting then v2Sent := v2Sent ++ [(e.partition, e.startedMs)]
          -- the rollback map (V1'): a window that V1 opened closes when it is confirmed
          if e1.v1.isSome && e1.vBack.isNone
              && (e1.phase == .rollingBack || (e1.phase == .aborted && !e1.noRollback)) then
            vbSent := vbSent ++ [(e.partition, e.startedMs)]
            rbOpen := rbOpen.filter (·.1 != e.partition) ++ [(e.partition, e.startedMs)]
            -- the rollback map lists the pods: the hint of the window that is rolled back is dropped
            hintUseRef.set false
            hintVerifiedRef.set []
            windowHintRef.set none
          -- the armed version must be the committed one: the live map moved
          -- between the arm and this commit otherwise, and the successor
          -- would wait for a version that never goes out (kept unsent: the
          -- next step arms for the new live version)
          -- the successor hold lets the handover's own send through: the full
          -- send armed for exactly this version, or the ordinary promotion
          -- after a refused arm; a version other than the armed one is held
          if contFull && (!contArmed || v == armedV) then ownSends := ownSends ++ [(e1.successor, v)]
          if contArmed then
            if v == armedV then armedSends := armedSends ++ [(e.partition, armedV)]
            else IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map moved before the promoting map was committed (armed v{armedV}, committed v{v}): the full send is not recorded; the successor is armed again for the version published next"
          pure (if contArmed && v != armedV then { e1 with successorArmed := false } else Handover.recordSent e1 v)
        else pure e1
      if e2.phase != loggedPhase then
        let nowMs ← IO.monoMsNow
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {loggedPhase} -> {e2.phase} after {nowMs - loggedPhaseMs} ms (since start {nowMs - e.startedMs} ms)"
      -- a rollback map not confirmed in its own tick is confirmed now (every
      -- pod applied it): its window closes, once (the ledger flag)
      let rbClose := act == .finish && Handover.rbCloseDue e
      let e2 ← if rbClose then do
          let t ← IO.monoMsNow
          let line := match rbOpen.lookup e.partition with
            | some st0 => s!"[flare-operator] HANDOVER p{e.partition} master-absent window closes: rollback published and confirmed (since start {t - st0} ms; confirmed after the publish tick)"
            | none => s!"[flare-operator] HANDOVER p{e.partition} master-absent window closes: rollback published and confirmed (resumed: the window was opened by an earlier pass of another process or leader term; its duration is not measured here)"
          closeLines := closeLines ++ [line]
          rbOpen := rbOpen.filter (·.1 != e.partition)
          windowClosed s!"p{e.partition} (rollback)"
          pure (Handover.markRbClosed e2)
        else pure e2
      if HandoverDrive.derivedDiscardDue contOn e2 then discardDue := discardDue ++ [e2]
      if act == .finish then
        if e2.phase == .done then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} done in {now - e.startedMs} ms: {e.successor} is the master; {e.oldMaster} is a proxy"
          -- (a window whose V2 publish was not confirmed in its own tick closes here: its account is logged once)
          windowClosed s!"p{e.partition} (done)"
          -- the new master still holds the WAL pin: released once the
          -- continued replicas passed S (see runWalPinReleases)
          if contOn && !e2.hid.isEmpty then
            if let some sq := e2.contSeq then
              let keysDue := if e2.committed.isEmpty then e2.prepared.map Prod.fst else e2.committed
              let due : HandoverDrive.ReleaseDue :=
                { hid := e2.hid, master := e2.successor, seq := sq, prepared := keysDue, untilMs := now + 300000 }
              releaseDueRef.modify (· ++ [due])
          continue
        -- a planned handover (the pod not Terminating) that gave up: the old
        -- master keeps serving; its delete stays refused (no marker kept)
        let oldTerminating := pods.any fun p => e2.isOldPod p.toNodeKey p.uid && p.terminating
        if e2.phase == .aborted && !oldTerminating && !Handover.retryable cfg e2 then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the planned handover of {e2.oldMaster} gave up ({e2.reason}); it stays the master and is not deleted"
          continue
        if e2.v1.isNone then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} not started ({e2.reason}); the one-map drain applies"
      else if e2.phase != .requested then
        transit := true
      -- the leader epoch the guarded write carried (casSave stamps it too)
      let ep ← epochRef.get
      let e2 := if ep > 0 && HandoverDrive.guarded contOn e2 then { e2 with leaderEpoch := ep } else e2
      out := { entries := out.entries ++ [e2] }
    -- a refused write of this tick: the entry is the stored one (casSave),
    -- and nothing of this tick is written over it
    let rebased ← rebaseRef.modifyGet fun r => (r, none)
    if let some rb := rebased then
      out := rb
      handoverDirtyRef.set false
    led := out
    -- the node guard reads the ledger between ticks (a promote map committed
    -- here shows the old master as a proxy before the handover is done)
    handoverRef.set out
    -- the ledger is saved; the close lines it records are logged after the
    -- save only (a failed save keeps them for the next successful one; if the
    -- process is gone by then, the persisted ledger still says "open" and the
    -- resuming process logs the close — once either way)
    let persist : Handover.Ledger → IO Bool := fun l => do
      -- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, `tickend`): the tick's own
      -- write (the one that carries an entry the write before its act could
      -- not, and the one after a V2 publish) is reported as failed, performed
      -- (ambiguous) or not
      let seam ← statusWriteSeam .tickEnd l.entries
      let doWrite := match seam with
        | some (z, x) => (HandoverDrive.SaveSeam.outcome (some z) x).1
        | none => true
      let known ← handoverDurableRef.get
      let saved ← if !doWrite then pure (Except.error "TEST SEAM: the tick-end write is refused (unpersisted)")
        else do
          -- a ledger with a continuation entry is saved by the guarded CAS
          let r ← match l.entries.find? (HandoverDrive.guarded contOn) with
            | some gx => do
              let ok ← casSave l gx
              pure (if ok then (Except.ok () : Except String Unit) else .error "the guarded status write did not complete")
            | none => do
              let w ← WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
              if let .ok _ := w then handoverDurableRef.set l
              pure w
          match seam with
          | some (z, x) =>
            handoverDurableRef.set known
            IO.eprintln s!"[flare-operator] TEST SEAM: the tick-end write of the ledger (entry p{x.partition} {x.phase}{if x.v2.isSome then ", V2 recorded" else ""}) was performed and is reported as failed (ambiguous) (FLARE_TEST_STATUS_WRITE_FAIL_FILE, tickend)"
            pure (Except.error "TEST SEAM: the tick-end write is reported as failed (ambiguous)")
          | none => pure r
      if !doWrite then
        if let some (_, x) := seam then
          IO.eprintln s!"[flare-operator] TEST SEAM: the tick-end write of the ledger (entry p{x.partition} {x.phase}{if x.v2.isSome then ", V2 recorded" else ""}) is refused (unpersisted) (FLARE_TEST_STATUS_WRITE_FAIL_FILE, tickend)"
      match saved with
      | .ok _ =>
        handoverDirtyRef.set false
        let pend ← pendingCloseRef.modifyGet fun p => (p, [])
        for ln in pend do IO.eprintln ln
        pure true
      | .error e =>
        handoverDirtyRef.set true
        IO.eprintln s!"[flare-operator] WARNING: could not persist the handover ledger ({e}); will retry: {l.summary}"
        pure false
    pendingCloseRef.modify (· ++ closeLines)
    -- the versions just sent and the other phase changes (the phase that
    -- asked for each map was saved before it was committed)
    -- a window's V2 is written AFTER it is published (the node-side records and the
    -- intent decided before the window carry a restart in between)
    let winV2 := v2Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen > 0
    -- (B) a continuation's V2 (the ledger names it already) is written after its
    -- publish too — unless this tick also sends another entry's V1 / V1' (their
    -- record precedes their publish, and the tick's write carries it)
    let deferV2 := !deferredV2.isEmpty && v1Sent.isEmpty && vbSent.isEmpty
      && (HandoverDrive.v2Unrecorded out.entries (← handoverDurableRef.get).entries).isEmpty
      && deferredV2.all fun p => v2Sent.any (·.1 == p)
    let postV2 := winV2 || deferV2
    if !postV2 && rebased.isNone && HandoverDrive.tickEndWriteNeeded before out (← handoverDirtyRef.get) then
      let _ ← stepTimed "HANDOVER" "status write (tick end)" (persist out)
    if sent then
      -- the master-absent window (E2E NodeOpsSwitch reads these lines: E2E/AbsentWindow.lean):
      -- it opens when the demote map V1 starts to be published (it can first
      -- take effect on a pod from here) and closes when the promoting map V2's
      -- publication has completed and every pod confirmed it, or when the
      -- ROLLBACK map (V1') has (here, or at the tick that sees every pod on it)
      -- the window's participants (the node keys whose answers end a send inside
      -- it) and the V1 prewarm, before the window opens (see prewarmWindowPublish)
      let winV1 := v1Sent.filterMap fun (p, _) =>
        (out.entries.find? (·.partition == p)).bind fun x => if x.gen > 0 then some x else none
      let winV2Ent := armedSends.filterMap fun (p, _) =>
        (out.entries.find? (·.partition == p)).bind fun x => if x.gen > 0 then some x else none
      let allWin := (v1Sent.length == winV1.length) && (armedSends.length == winV2Ent.length) && winOn
      -- the lease reading, the persisted map and the pod list are taken before
      -- the window opens whichever sequence this is (V1 is the first send
      -- that takes effect on a pod; nothing here does)
      if !v1Sent.isEmpty then prewarm
      -- (a) the participants the handover was decided for are the pods the list taken just before V1 shows
      if !v1Sent.isEmpty then
        windowHintBeforeV1 (v1Sent.filterMap fun (p, _) => out.entries.find? (·.partition == p))
      -- the account of the window's API calls opens with its first byte (WindowApiLog)
      if !v1Sent.isEmpty then WindowApiLog.openWindow
      let pubStart ← IO.monoMsNow
      for (p, st0) in v1Sent do
        IO.eprintln s!"[flare-operator] HANDOVER p{p} master-absent window opens: V1 publish begins (since start {pubStart - st0} ms)"
      if let some t := sealedAtMs then if !v2Sent.isEmpty then
        IO.eprintln s!"[flare-operator] WINDOW TIMING: sealed -> V2 publish begins: {pubStart - t} ms (the tick's reads, the V2 commit and the tick head)"
      let required : Option (List String) :=
        if allWin && (!winV1.isEmpty || !winV2Ent.isEmpty) then
          some ((winV1.flatMap fun x => HandoverWindow.requiredV1 x.oldMaster x.successor (x.prepared.map (·.1)))
            ++ (winV2Ent.flatMap fun x => HandoverWindow.requiredV2 x.successor (x.prepared.map (·.1)))).eraseDups
        else none
      if let some ks := required then
        IO.eprintln s!"[flare-operator] WINDOW: this send ends on the answers of {ks} (the others get {HandoverWindow.stragglerMs} ms more and are retried after the window)"
      -- TEST SEAM (FLARE_TEST_ARMED_DROP_DIR): this broadcast leaves the armed
      -- successor out, and the round waits for the live map to advance
      let dropDir ← if armedSends.isEmpty then pure none else
        armedDropArm (armedSends.filterMap fun (p, _) => out.entries.find? (·.partition == p) |>.map (·.successor))
      let confirmed0 ← withRequired required (withOwnSends ownSends (publish "handover"))
      if !armedSends.isEmpty then v2CrashPoint "after-full-publish"
      let mut confirmed := confirmed0
      if let some dir := dropDir then
        armedDropAdvance stateRef dir armedSends crName ns
          (armedSends.filterMap fun (p, _) => out.entries.find? (·.partition == p) |>.map (·.successor))
      let pubEnd ← IO.monoMsNow
      if !v1Sent.isEmpty then
        v1PubMs := pubEnd - pubStart
        IO.eprintln s!"[flare-operator] WINDOW TIMING: V1 publish took {v1PubMs} ms (confirmed={confirmed})"
        -- the ordinary sequence: V1 reached every pod (the old master's reply
        -- included); the drain is read at once, not after the loop's sleep and
        -- a new pod list (the pass's list stands, as in the window's own steps)
        if confirmed && !winOn && !contOn
            && v1Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen == 0 && x.phase == .demoting then
          immediate := true
        -- the continuation sequence without a window generation (gen 0): the prepare's
        -- reads follow V1 and its barrier waits on the old master's drain, so
        -- the sleep before the tick head is master-less time (49554220651:
        -- 183 ms from V1 confirmed to the head's reads)
        if confirmed && contOn
            && v1Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen == 0 && x.phase == .demoting then
          skipSleep := true
      -- an armed version that was never delivered to the successor is not a
      -- sent map: it commits only on that exact version, and nothing else
      -- would arm it again. Two cases: the publish never started (SKIPPED
      -- because the live map moved after the commit, or HELD), or it started
      -- and was not confirmed by every pod and the successor's own reading
      -- shows it missed it (`armedSendReached`). The send is reopened here and
      -- the loop's next round (bounded by `bound`, as every round is) arms it
      -- for the version really published. A version that reached the
      -- successor, or that it already committed, stays sent.
      if !armedSends.isEmpty then
        let mut reached : List (Nat × Nat) := []
        for (p, av) in armedSends do
          if let some x := out.entries.find? (·.partition == p) then
            if ← armedSendReached pods ns x av then reached := reached ++ [(p, av)]
        let sentFor := fun (p : Nat) (av : Nat) => if reached.contains (p, av) then [av] else []
        let reopened := armedSends.filter fun (p, av) =>
          out.entries.any fun x => x.partition == p && x != Handover.reopenUnsentFullSend x av (sentFor p av)
        if !reopened.isEmpty then
          out := { entries := out.entries.map fun x =>
            match reopened.find? (·.1 == x.partition) with
            | some (_, av) => Handover.reopenUnsentFullSend x av (sentFor x.partition av)
            | none => x }
          led := out
          handoverRef.set out
          for (p, av) in reopened do
            IO.eprintln s!"[flare-operator] HANDOVER p{p}: the promoting map v{av} the successor was armed for did NOT reach it (never published: skipped or held; or broadcast but not delivered to it: the live map moved on); the full send is reopened and the successor is armed again for the version published next"
          let _ ← persist out
          -- the same round arms and sends again (at most `armRetryMax`
          -- times, while the pass's bound allows): a skip is caused by a
          -- registration, and waiting for the next round (its reads and
          -- status write) cost ~3 s each. Each try arms the successor for
          -- live + 1, commits only if the live map is still where the arm
          -- looked (else nothing is committed and the next try arms again),
          -- and publishes through the same fences (lease, persisted version,
          -- publication gate, live-map check). What is not published stays
          -- reopened: the next round takes over, as above.
          let mut todo := reopened.map (·.1)
          let mut tries := 0
          while !todo.isEmpty && Handover.armRetryInBound tries (← IO.monoMsNow) bound do
            tries := tries + 1
            let mut commits : List (Nat × Nat) := []
            let mut gone : List Nat := []
            for p in todo do
              let some x := out.entries.find? (·.partition == p) | continue
              if !Handover.armRetryDue x (tries - 1) then continue
              let liveV := (← stateRef.get).nodeMapVersion
              let r ← stepTimed s!"HANDOVER p{p}" "arm on the successor (retry)" <| podCmdOf x.successor ns (WindowProto.armLine x.gen x.hid (liveV + 1))
              let res := r.bind HandoverDrive.historyResult
              if res == some "refused:no_pending" then
                -- flared removes the pending record when it commits: the
                -- successor committed the version it was armed for (the map
                -- reached it after all). The send is put back as sent, nothing
                -- is armed or promoted again; the epoch check rules as usual
                IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retry's arm of {x.hid} on {x.successor} answered refused:no_pending: it already committed the armed version (or its record expired); the full send is kept as sent, not armed or promoted again"
                let x2 := { x with fullSent := true, successorArmed := true }
                out := { entries := out.entries.map fun y => if y.partition == p then x2 else y }
                led := out
                handoverRef.set out
                gone := gone ++ [p]
                continue
              if !HandoverDrive.armOk res then
                IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retry's arm of {x.hid} for v{liveV + 1} on {x.successor} answered {res.getD "nothing"}; the next round arms it again"
                continue
              let committed ← stateRef.modifyGet fun cur =>
                match Handover.armRetryCommit liveV cur.nodeMapVersion with
                | some v => (some v, { Handover.apply cur x with nodeMapVersion := v })
                | none => (none, cur)
              match committed with
              | none =>
                IO.eprintln s!"[flare-operator] HANDOVER p{p}: the live map moved again before the retry's commit (armed for v{liveV + 1}, nothing committed); armed again"
              | some v =>
                IO.eprintln s!"[flare-operator] HANDOVER p{p}: promoting map committed as v{v} (retry {tries}, armed for v{liveV + 1})"
                let x2 := Handover.recordSent { x with successorArmed := true } v
                out := { entries := out.entries.map fun y => if y.partition == p then x2 else y }
                led := out
                handoverRef.set out
                commits := commits ++ [(p, v)]
            if !commits.isEmpty then
              confirmed ← withOwnSends (commits.filterMap fun (p, v) =>
                  (out.entries.find? (·.partition == p)).map fun y => (y.successor, v)) (publish "handover")
              -- the same evidence as for the first send: a retried map counts
              -- as sent when every pod confirmed it or the successor's reading
              -- does not say it missed it
              let mut reachedNow : List Nat := []
              for (p, v) in commits do
                if let some y := out.entries.find? (·.partition == p) then
                  if ← armedSendReached pods ns y v then reachedNow := reachedNow ++ [p]
              out := { entries := out.entries.map fun y =>
                match commits.find? (·.1 == y.partition) with
                | some (_, v) => Handover.reopenUnsentFullSend y v (if reachedNow.contains y.partition then [v] else [])
                | none => y }
              led := out
              handoverRef.set out
              todo := todo.filter fun p => !reachedNow.contains p
              for (p, v) in commits do
                if reachedNow.contains p then
                  IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retried promoting map v{v} reached the successor (retry {tries})"
            todo := todo.filter fun p => !gone.contains p
          if !todo.isEmpty then
            IO.eprintln s!"[flare-operator] HANDOVER {todo}: the promoting full send is still not published after {tries} retries; the next round arms it again"
          let _ ← persist out
      for (p, st0) in v2Sent do
        if confirmed then
          IO.eprintln s!"[flare-operator] HANDOVER p{p} master-absent window closes: V2 published and confirmed (since start {pubEnd - st0} ms; publish took {pubEnd - pubStart} ms)"
          IO.eprintln s!"[flare-operator] WINDOW TIMING p{p}: V1 publish {v1PubMs} ms, sealing {sealMs} ms, sealed -> V2 publish begins {match sealedAtMs with | some t => pubStart - t | none => 0} ms, V2 publish {pubEnd - pubStart} ms"
          windowClosed s!"p{p}"
      if postV2 && (out != before || (← handoverDirtyRef.get)) then
        let _ ← stepTimed "HANDOVER" "status write (after V2)" (persist out)
      -- the 100 ms window: V1 is out. The old master is fenced and drained on
      -- its own node (`fence_report`), re-validated, and the successor and the
      -- replicas are sealed — then the loop goes on at once with V2
      if winOn then
        for (p, _) in v1Sent do
          match out.entries.find? (·.partition == p) with
          | some x =>
            if x.gen > 0 && x.phase == .demoting then
              match ← windowSeq ns x pods (do pure (← stateRef.get).nodeMapVersion) (← IO.monoMsNow) with
              | .sealed e' | .rollBack e' =>
                sealedAtMs := some (← IO.monoMsNow)
                sealMs := (← IO.monoMsNow) - pubEnd
                out := { entries := out.entries.map fun y => if y.partition == p then e' else y }
                led := out
                handoverRef.set out
                immediate := true
              | .stopped | .again => pure ()
          | none => pure ()
      -- TEST SEAM (FLARE_TEST_HANDOVER_RB_EXIT_FILE, unset in production):
      -- while the named file exists, the pass ends right after the rollback
      -- map V1' was published, as a lost lease or a failed API call would
      -- (the file is removed: once). The window's close is then the
      -- ledger's, logged by the pass that resumes (node-ops-switch-rollbackloss)
      if !vbSent.isEmpty then
        if let some f ← IO.getEnv "FLARE_TEST_HANDOVER_RB_EXIT_FILE" then
          if ← System.FilePath.pathExists f then
            IO.FS.removeFile f
            IO.eprintln s!"[flare-operator] HANDOVER: TEST SEAM: pass ended after the rollback map was published (FLARE_TEST_HANDOVER_RB_EXIT_FILE); the window's close is left to the next pass"
            handoverRef.set out
            return Handover.blockedKeys out ++ Handover.drainHeldKeys out cfg ++ (← frozen out)
      if confirmed && !vbSent.isEmpty then
        -- the rollback map was confirmed in its own tick: close the window,
        -- recorded in the ledger first (the line follows the save)
        let ps := vbSent.filter fun (p, _) => out.entries.any fun x => x.partition == p && Handover.rbCloseDue x
        if !ps.isEmpty then
          out := { entries := out.entries.map fun x =>
            if ps.any (·.1 == x.partition) && Handover.rbCloseDue x then Handover.markRbClosed x else x }
          led := out
          handoverRef.set out
          pendingCloseRef.modify (· ++ ps.map fun (p, st0) =>
            s!"[flare-operator] HANDOVER p{p} master-absent window closes: rollback published and confirmed (since start {pubEnd - st0} ms; publish took {pubEnd - pubStart} ms)")
          for (p, _) in ps do rbOpen := rbOpen.filter (·.1 != p)
          windowClosed "(rollback)"
          let _ ← persist out
      -- a promotion published: the partition Service goes to the new master
      -- now, not a pass later (local kind 2026-10-28: per-request clients got
      -- ECONNREFUSED for ~1.3 s after the old master's preStop ended)
      if !routed && out.entries.any (fun x => x.phase == .promoting && x.v2.isSome) then
        route
        routed := true
    -- (P-A) the discards of this tick's aborted / rolled-back entries (idempotent;
    -- repeated on later ticks until every pod confirmed)
    for x in discardDue do
      let hid := HandoverDrive.derivedHid x
      let ok ← discardDerived ns hid (HandoverDrive.derivedDiscardTargets x (discardPodKeys pods (← stateRef.get) x.partition))
      if !ok then
        IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the discard of the handover id {hid} is not confirmed on every pod yet; it is sent again next tick (the next attempt waits)"
    if !transit || now >= bound then break
  handoverRef.set out
  handoverActiveRef.set (out.entries.any fun e => e.phase != .aborted)
  return Handover.blockedKeys out ++ Handover.drainHeldKeys out cfg ++ (← frozen out)

initialize rollingStablePassesRef : IO.Ref Nat ← IO.mkRef 0
initialize rollingLastRef : IO.Ref String ← IO.mkRef ""


end FlareOperator

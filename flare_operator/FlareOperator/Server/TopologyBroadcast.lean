/-
  Server/TopologyBroadcast.lean - Orchestrate topology updates to all flared pods

  When nodeMapVersion changes, the operator must actively push the updated
  topology to ALL flared nodes by connecting to their listening port 12121.

  This module:
  1. Queries K8s for current pod list with IPs
  2. Spawns concurrent tasks to each pod's port 12121
  3. Sends "node sync <version>" with full node list
  4. Continues even if some pods fail (logs errors)

  Reference: C++ src/lib/cluster.cc::_broadcast() → queue_node_sync
-/

import FlareOperator.K8s.Bridge
import FlareOperator.Server.TcpClient
import FlareOperator.K8s.FlareCluster
import FlareOperator.StateMachine.WindowApi

namespace FlareOperator.Server

open FlareOperator.K8s
open FlareOperator.K8s.Bridge

-- ===========================================================================
-- Broadcast Orchestration
-- ===========================================================================

/-- Broadcast topology update to all flared pods in parallel.

    This function:
    1. Gets current pod list from K8s (with live IP addresses)
    2. Spawns concurrent tasks to each pod's port 12121
    3. Sends "node sync <version>" with complete node list to each pod
    4. Logs success/failure per pod

    The port is hardcoded to 12121 (flared's protocol listening port).
    This matches C++ flarei's behavior where the coordinator actively
    pushes topology changes to all nodes via queue_node_sync. -/
def pendingTopologyAfterAttempt (previous : Option Nat) (version : Nat)
    (confirmed : Bool) : Option Nat :=
  if confirmed then none else some (previous.getD version)

/-- A pass may send the map it read only while the LIVE map still carries that
    version. A registration answered by the TCP server between the pass's read
    and its send advances the live map (`addNode` bumps the version) while the
    pass's snapshot omits the new node; the new node holds its registration
    reply as version 0, so it ACCEPTS the older snapshot and removes itself.
    CI 38081479454 (history-firstbuild): the master registered at
    21:08:55.80, the retried 0-node v4294967296 reached it at 55.95, it left
    its role, was re-seated at 21:09:04 with a NEW source epoch, and the
    first-build record (taken at the old epoch) then held every rebuild of
    the replica for the rest of the test. When this is false the send is
    skipped and stays pending: the next pass publishes the live map. -/
def snapshotStillLive (snapshotVersion liveVersion : Nat) : Bool :=
  snapshotVersion == liveVersion

/-! ## Durable authority (SAF-09)

The broadcast version carries the leadership generation in its high 32 bits
(`generation * 2^32 + counter`). flared ignores any map older than the one it
holds, so a recipient that has heard generation g rejects every map of a
generation below g. That fence fails if a new leader can take a LOWER
generation than one already issued, and it could: the generation came from the
Lease's `transitions`, which restarts from 0 when the Lease is deleted and
recreated. A deposed leader still inside its check/send window then outranks
the new leader at every node that heard it.

The operator-owned durable record is the persisted node map (`{cr}-node-map`):
it holds the highest version this cluster's operators have committed. A new
leader process therefore takes a generation strictly above that record's,
whatever the Lease says, and a version is sent only once it is persisted, so
the record is never behind what any node has seen. Recipients' reported
versions are NOT used: an arbitrary recipient's high number is not authority. -/

def generationUnit : Nat := 4294967296

/-- Generation for a new leader process. -/
def startupGeneration (leaseTransitions resumedVersion : Nat) : Nat :=
  max leaseTransitions (resumedVersion / generationUnit + 1)

/-- The generation of a new leader process that has also read the handover ledger: strictly above
    the highest leader epoch stored in it (`HandoverDrive.maxLedgerEpoch`), so no entry an earlier
    leader wrote can refuse this leader's writes (the ledger's `casAllowed`), whatever the Lease
    (deleted and re-created) or the persisted map says. -/
def startupGenerationL (leaseTransitions resumedVersion maxLedgerEpoch : Nat) : Nat :=
  max (startupGeneration leaseTransitions resumedVersion) (maxLedgerEpoch + 1)

/-- First version of a new leader process. -/
def startupVersion (leaseTransitions resumedVersion : Nat) : Nat :=
  startupGeneration leaseTransitions resumedVersion * generationUnit

/-- First version of a new leader process of `startupGenerationL`. -/
def startupVersionL (leaseTransitions resumedVersion maxLedgerEpoch : Nat) : Nat :=
  startupGenerationL leaseTransitions resumedVersion maxLedgerEpoch * generationUnit

theorem startupGenerationL_gt_ledger (t r m : Nat) : m < startupGenerationL t r m := by
  unfold startupGenerationL
  exact Nat.lt_of_lt_of_le (Nat.lt_succ_self m) (Nat.le_max_right _ _)

theorem startupGenerationL_ge (t r m : Nat) : startupGeneration t r ≤ startupGenerationL t r m :=
  Nat.le_max_left _ _

/-- Every version a new leader issues is above every persisted version, so
    no map it sends can be older than one an earlier leader committed —
    whatever happened to the Lease. -/
theorem startupVersion_gt_resumed (t r : Nat) : r < startupVersion t r := by
  unfold startupVersion startupGeneration generationUnit
  have h : r < (r / 4294967296 + 1) * 4294967296 := by
    have := Nat.lt_mul_div_succ r (show 0 < 4294967296 by decide)
    rw [Nat.mul_comm] at this
    exact this
  exact Nat.lt_of_lt_of_le h (Nat.mul_le_mul_right _ (Nat.le_max_right _ _))

/-- A new leader's generation also never goes below the Lease's own count. -/
theorem startupGeneration_ge_lease (t r : Nat) : t ≤ startupGeneration t r :=
  Nat.le_max_left _ _

/-- A version may be sent only when the durable record already holds it. -/
def persistedCovers (persistedVersion sendVersion : Nat) : Bool :=
  sendVersion ≤ persistedVersion

/-- Why a reconcile pass pushes the committed map. The pass sends exactly
    when `any` holds; the record is logged with every send so a test (and an
    incident reader) can tell WHICH reason carried a given push instead of
    inferring it from the absence of other lines. In a fresh process
    `pending` is seeded with the committed version (startup republish); the
    topology audit can also set it when a recipient reports an older map. -/
structure BroadcastTriggers where
  versionMoved : Bool
  pending : Option Nat
  repairHeld : Nat
  activeNotReady : Nat
  deriving Repr, BEq

def BroadcastTriggers.any (t : BroadcastTriggers) : Bool :=
  t.versionMoved || t.pending.isSome || t.repairHeld > 0 || t.activeNotReady > 0

/-- Only the pending flag, nothing else, asks for this send. -/
def BroadcastTriggers.pendingOnly (t : BroadcastTriggers) : Bool :=
  t.pending.isSome && !t.versionMoved && t.repairHeld == 0 && t.activeNotReady == 0

def BroadcastTriggers.label (t : BroadcastTriggers) : String :=
  let p := match t.pending with | some v => s!"v{v}" | none => "none"
  s!"versionMoved={t.versionMoved} pending={p} repairHeld={t.repairHeld} activeNotReady={t.activeNotReady}"

/-- TEST SEAM state (set only by the handover's `FLARE_TEST_ARMED_DROP_DIR`
    seam, empty in production): node keys the NEXT full broadcast does not
    send to; read and cleared by that broadcast, so it drops one version. -/
initialize broadcastDropKeysRef : IO.Ref (List String) ← IO.mkRef []

/-- Node keys the broadcast starts its sends with (the handover's successor: the
    one pod whose application of the map ends the master-absent window). Set
    around the handover's own publish only. -/
initialize broadcastFirstKeysRef : IO.Ref (List String) ← IO.mkRef []

/-- The node keys whose answers end the handover window's map send
    (`HandoverWindow.requiredV1` / `requiredV2`); the others get
    `HandoverWindow.stragglerMs` more and are retried after the window by the
    pending flag. Set around the window's own V1 / V2 publish only (none =
    every target counts, as always). -/
initialize broadcastRequiredRef : IO.Ref (Option (List String)) ← IO.mkRef none

/-- THE WINDOW'S POD LIST HINT (StateMachine/WindowApi.lean, rule 2): the pods
    the window's sends go to, fixed from the list taken just before V1
    (`parts`: key, pod UID, address), with that list itself (`pods`) and the
    mono ms its call started. Set by the V1 prewarm. A send of V2 uses it in
    place of a fresh listing only while `hintUseRef` says the required
    participants were shown to be the same pods before the V2 commit
    (`Handovers.windowHintDecide`); the recipients are then exactly the fixed
    set, and the send is NOT `settled` (the pass sends the live map to every
    other pod after the window). -/
structure WindowHint where
  parts : List WindowApi.Part
  pods : List Bridge.PodInfo
  listedMs : Nat

initialize windowHintRef : IO.Ref (Option WindowHint) ← IO.mkRef none

/-- The participants were verified for this V2: the next window send takes the hint. -/
initialize hintUseRef : IO.Ref Bool ← IO.mkRef false

/-- The keys that were verified for it (the successor and the prepared / sealed
    replicas): the participants a send on the hint must reach and whose answers
    end it, as the required set of a window send does. -/
initialize hintVerifiedRef : IO.Ref (List String) ← IO.mkRef []

/-- The partitions whose participants were found changed before V1 (or whose
    hint could not be fixed): no fast commit for them, the full gates run. -/
initialize windowNoFastRef : IO.Ref (List Nat) ← IO.mkRef []

/-- The pods of the hint a send may use: the hint is in use, young enough, and
    holds every key the send needs; the pods are those of the fixed set. -/
def hintPodsFor (needed : List String) : IO (Option (List Bridge.PodInfo)) := do
  if !(← hintUseRef.get) then return none
  let verified ← hintVerifiedRef.get
  let needed := if needed.isEmpty then verified else needed
  if needed.isEmpty then return none
  match ← windowHintRef.get with
  | none => return none
  | some h =>
    if WindowApi.hintUsable h.listedMs (← IO.monoMsNow) h.parts needed then
      return some (h.pods.filter fun p => h.parts.any fun q => q.key == p.toNodeKey && q.uid == p.uid)
    else return none

/-- TEST SEAM (FLARE_TEST_BROADCAST_DELAY_FILE, unset in production: one
    getEnv per broadcast). Lines `<pod name> <ms>`: the send to that pod is
    delayed by ms, as a slow or silent target would. Only a window send (one
    with a required set) and only a pod that is NOT required by it: a required
    pod's answer is never delayed, and no other broadcast is. -/
def broadcastDelays (required : Option (List String)) (pods : List Bridge.PodInfo) : IO (List (String × Nat)) := do
  match ← IO.getEnv "FLARE_TEST_BROADCAST_DELAY_FILE" with
  | none => pure []
  | some _ => if required.isNone then pure [] else
    let some f ← IO.getEnv "FLARE_TEST_BROADCAST_DELAY_FILE" | pure []
    try
      let ls := ((← IO.FS.readFile f).splitOn "\n").map String.trim |>.filter (· != "")
      pure (ls.filterMap fun l =>
        match l.splitOn " " with
        | [n, ms] =>
          match ms.toNat?, pods.find? (·.name == n) with
          | some m, some p => if required.any (·.contains p.toNodeKey) then none else some (n, m)
          | _, _ => none
        | _ => none)
    catch _ => pure []

/-- THE SUCCESSOR HOLD (review decision, option B). Every send of a node map
    (`sendNodeSyncToNode` is called only from the two broadcast functions
    below) first asks this hook which node keys must NOT get `version`: the
    armed successor of a history continuation until it has itself confirmed
    that it applied the armed version. Set by Main at startup
    (`Handovers.successorHolds`). The default holds nothing; an error inside the
    hook is the hook's to turn into "held" (it fails closed). -/
initialize successorHoldRef : IO.Ref (String → Nat → IO (List String)) ← IO.mkRef (fun _ _ => pure [])

/-- The newest version a send withheld from a held successor (`none` = nothing
    is owed). The reconcile pass sends the live map again once the hold is
    released; until then it does not re-send for the successor's sake. -/
initialize heldBackRef : IO.Ref (Option Nat) ← IO.mkRef none

def noteHeldBack (v : Nat) : IO Unit :=
  heldBackRef.modify fun p => some (max v (p.getD 0))

/-- What a full broadcast did: `confirmed` = EVERY pod reply-confirmed it (a
    withheld successor makes it false: a held successor's broadcast is not
    confirmed by every pod); `settled` = every pod that was sent it
    reply-confirmed, i.e. nothing to retry for the pods that were sent it;
    `withheld` = the node keys the hold left out. -/
structure BroadcastOutcome where
  confirmed : Bool
  settled : Bool
  withheld : List String := []
  /-- the required participants (`broadcastRequiredRef`) all confirmed; the
      same as `confirmed` when no required set was given -/
  requiredConfirmed : Bool := false
  /-- the send went to the window's fixed set on the hint, not to a fresh listing -/
  usedHint : Bool := false

def broadcastTopologyToAllPods (crName ns : String) (version : Nat) (nodes : List FlareNode)
    (recentPods : Bool := false) : IO BroadcastOutcome := do
  let t0 ← IO.monoMsNow
  let required ← broadcastRequiredRef.get
  -- Get current pod list with IP addresses from K8s (`recentPods`: the
  -- handover's sends take a listing younger than HandoverWindow.podsListMaxAgeMs)
  -- a window's V2 whose participants were verified takes the list fixed before V1
  -- (no pod list inside the window); any other send lists as before
  let hinted ← hintPodsFor (required.getD [])
  let pods ← match hinted with
    | some ps => pure ps
    | none => match ← (if recentPods then listFlaredPodsRecent crName ns else listFlaredPodsE crName ns) with
      | .ok ps => pure ps
      | .error e =>
        IO.eprintln s!"[TopologyBroadcast] Pod list unavailable; delivery unconfirmed: {e}"
        return { confirmed := false, settled := false }
  -- on the hint the participants that were verified end the send, as a window's required set does
  let required ← if required.isNone && hinted.isSome then do pure (some (← hintVerifiedRef.get)) else pure required
  if hinted.isSome then
    IO.eprintln s!"[TopologyBroadcast] WINDOW HINT: v{version} goes to the {pods.length} pod(s) fixed before V1 (no pod list in the window); the other pods get the live map from the pass after the window"

  if pods.isEmpty then
    IO.eprintln "[TopologyBroadcast] No pods found to broadcast to"
    return { confirmed := nodes.isEmpty, settled := nodes.isEmpty }

  let tList ← IO.monoMsNow
  IO.eprintln s!"[TopologyBroadcast] Broadcasting node sync v{version} ({nodes.length} nodes) to {pods.length} pods"

  -- Fan out per pod: one unreachable target (e.g. a just-recreated pod's
  -- old IP still in the list) must not delay the others or the caller —
  -- combined with the TcpClient 3s connect deadline this bounds the whole
  -- broadcast to ~3s instead of minutes of serialized kernel timeouts.
  -- Note: Terminating pods are INTENTIONALLY included (graceful drain sends
  -- the demotion map to the still-alive leaving pod); the deadline is what
  -- distinguishes "Terminating but reachable" from "gone".
  -- TEST SEAM (spec 13 E2E). Unset in production, this is one getEnv per
  -- broadcast: pods named in the file FLARE_TEST_BROADCAST_SKIP_FILE (one per
  -- line) are not sent the map, so that node stays on the map it has — the
  -- duplicate-master claim the audit must detect. The skip is unconfirmed.
  let skipFile ← match ← IO.getEnv "FLARE_TEST_BROADCAST_SKIP_FILE" with
    | some f =>
      try pure (((← IO.FS.readFile f).splitOn "\n").map String.trim |>.filter (· != ""))
      catch _ => pure []
    | none => pure []
  -- one version only (FLARE_TEST_ARMED_DROP_DIR): the keys are consumed here
  let dropKeys ← broadcastDropKeysRef.modifyGet fun l => (l, [])
  -- the successor hold: a held successor is not sent this version
  let held ← (← successorHoldRef.get) ns version
  let heldPods := pods.filter fun p => held.contains p.toNodeKey
  let tHold ← IO.monoMsNow
  if !heldPods.isEmpty then
    noteHeldBack version
    IO.eprintln s!"[TopologyBroadcast] SUCCESSOR HOLD: v{version} is NOT sent to {heldPods.map (·.name)} (its armed version is not confirmed applied by the successor itself); everyone else gets it"
  let skip := skipFile ++ (pods.filter fun p => dropKeys.contains p.toNodeKey).map (·.name)
  if !skip.isEmpty then
    IO.eprintln s!"[TopologyBroadcast] TEST SEAM: not sending v{version} to {skip}"
  let firstKeys ← broadcastFirstKeysRef.get
  let targets := pods.filter (fun p => !skip.contains p.name && !held.contains p.toNodeKey)
  let targets := targets.filter (fun p => firstKeys.contains p.toNodeKey) ++ targets.filter (fun p => !firstKeys.contains p.toNodeKey)
  let tSend ← IO.monoMsNow
  let delays ← broadcastDelays required pods
  if !delays.isEmpty then IO.eprintln s!"[TopologyBroadcast] TEST SEAM: sends delayed {delays} (FLARE_TEST_BROADCAST_DELAY_FILE)"
  let tasks ← targets.mapM fun pod =>
    IO.asTask (prio := .dedicated) do
      if let some (_, ms) := delays.find? (·.1 == pod.name) then IO.sleep ms.toUInt32
      let ok ← sendNodeSyncToNode pod.ip 12121 version nodes
      pure (ok, (← IO.monoMsNow) - tSend)
  let skippedAny := pods.any (fun p => skip.contains p.name)
  let deadline := tSend + 15000
  -- Belt over TcpClient's own deadlines: the broadcast runs synchronously
  -- in the reconcile loop, so NOTHING here may wait unboundedly (one stuck
  -- pod froze the loop for 22 min live). 15s >> connect(3s)+sends(3s each).
  -- Inside a window (`required` set) the wait ends `stragglerMs` after the
  -- last REQUIRED target answered: one slow or silent pod cannot stretch the
  -- master-absent window; it is retried by the pending flag.
  let isReq := fun (p : Bridge.PodInfo) => required.any (·.contains p.toNodeKey)
  let mut requiredDoneAt : Option Nat := none
  let mut abandoned := false
  repeat
    let mut all := true
    let mut reqAll := true
    for (t, pod) in tasks.zip targets do
      if !(← IO.hasFinished t) then
        all := false
        if isReq pod then reqAll := false
    let now ← IO.monoMsNow
    if reqAll && required.isSome && requiredDoneAt.isNone then requiredDoneAt := some now
    if HandoverWindow.sendMayStop required all requiredDoneAt now then
      abandoned := !all
      break
    if now >= deadline then
      abandoned := !all
      break
    IO.sleep 5
  let mut confirmed := true
  let mut confirmedKeys : List String := []
  let mut slowest : Option (String × Nat) := none
  for (t, pod) in tasks.zip targets do
    if (← IO.hasFinished t) then
      match t.get with
      | .ok (ok, ms) =>
        confirmed := confirmed && ok
        if ok then confirmedKeys := confirmedKeys ++ [pod.toNodeKey]
        if slowest.all (fun (_, m) => ms > m) then slowest := some (pod.name, ms)
        if ms >= 300 || !ok then
          IO.eprintln s!"[TopologyBroadcast] WINDOW TIMING v{version}: {pod.name}{if isReq pod then " (required)" else ""} answered after {ms} ms, reply-confirmed={ok}"
      | .error e =>
        confirmed := false
        IO.eprintln s!"[TopologyBroadcast] send task failed: {e}"
    else
      confirmed := false
      IO.eprintln s!"[TopologyBroadcast] WINDOW TIMING v{version}: {pod.name}{if isReq pod then " (required)" else ""} did not answer in {(← IO.monoMsNow) - tSend} ms — abandoned{if abandoned && required.isSome then " (not required: retried after the window by the pending flag)" else " (bounded broadcast)"}"

  if skippedAny then confirmed := false
  -- on the hint the pods outside the fixed set were not sent: nothing is settled
  if hinted.isSome then confirmed := false
  let settled := confirmed
  let reqOk := (heldPods.isEmpty) && !skippedAny &&
    HandoverWindow.requiredConfirmed required confirmedKeys confirmed
  if !heldPods.isEmpty then confirmed := false
  let tEnd ← IO.monoMsNow
  IO.eprintln s!"[TopologyBroadcast] Broadcast attempt complete (v{version}); all targets reply-confirmed={confirmed}{if heldPods.isEmpty then "" else " (a held successor was left out)"}{if required.isSome then s!"; required participants confirmed={reqOk}" else ""}"
  IO.eprintln s!"[TopologyBroadcast] WINDOW TIMING v{version}: pod list {tList - t0} ms, hold decision {tHold - tList} ms, sends {tEnd - tSend} ms{match slowest with | some (n, m) => s!" (slowest answer {n} {m} ms)" | none => ""}, total {tEnd - t0} ms"
  return { confirmed, settled, withheld := heldPods.map (·.toNodeKey), requiredConfirmed := reqOk, usedHint := hinted.isSome }

/-- Send the map ONLY to the pods whose node key is in `keys` (history
    continuation, docs/design-handover-history-continuation.md addendum 2:
    the prepared replicas get V2 before the successor). Same bounds as the
    full broadcast. `true` only when every listed key was found among the
    pods and every send was reply-confirmed; a key with no pod is
    unconfirmed (the caller re-reads before it advances). -/
def broadcastTopologyToPods (crName ns : String) (version : Nat) (nodes : List FlareNode)
    (keys : List String) (recentPods : Bool := false) : IO Bool := do
  if keys.isEmpty then return true
  -- the successor hold (see successorHoldRef): a held successor among `keys`
  -- is not sent this version
  let held ← (← successorHoldRef.get) ns version
  let heldKeys := keys.filter held.contains
  if !heldKeys.isEmpty then
    noteHeldBack version
    IO.eprintln s!"[TopologyBroadcast] SUCCESSOR HOLD: the targeted v{version} is NOT sent to {heldKeys} (its armed version is not confirmed applied by the successor itself)"
  let keys := keys.filter fun k => !held.contains k
  if keys.isEmpty then return false
  let hinted ← hintPodsFor keys
  let pods ← match hinted with
    | some ps => pure ps
    | none => match ← (if recentPods then listFlaredPodsRecent crName ns else listFlaredPodsE crName ns) with
      | .ok ps => pure ps
      | .error e =>
        IO.eprintln s!"[TopologyBroadcast] Pod list unavailable; targeted delivery unconfirmed: {e}"
        return false
  if hinted.isSome then
    IO.eprintln s!"[TopologyBroadcast] WINDOW HINT: the targeted v{version} goes to {keys} on the list fixed before V1 (no pod list in the window)"
  -- TEST SEAM (as in broadcastTopologyToAllPods; unset in production): pods
  -- named in FLARE_TEST_BROADCAST_SKIP_FILE are not sent this map either
  -- (history-continuation recovery E2E: V2 reaches only some prepared
  -- replicas). The skip leaves the delivery unconfirmed.
  let skip ← match ← IO.getEnv "FLARE_TEST_BROADCAST_SKIP_FILE" with
    | some f =>
      try pure (((← IO.FS.readFile f).splitOn "\n").map String.trim |>.filter (· != ""))
      catch _ => pure []
    | none => pure []
  let skipped := pods.filter fun p => keys.contains p.toNodeKey && skip.contains p.name
  if !skipped.isEmpty then
    IO.eprintln s!"[TopologyBroadcast] TEST SEAM: not sending the targeted v{version} to {skipped.map (·.name)}"
  let targets := pods.filter fun p => keys.contains p.toNodeKey && !skip.contains p.name
  let missing := keys.filter fun k => !targets.any (·.toNodeKey == k) && !skipped.any (·.toNodeKey == k)
  IO.eprintln s!"[TopologyBroadcast] Targeted node sync v{version} to {targets.map (·.name)}{if missing.isEmpty then "" else s!" (no pod for {missing})"}"
  let tasks ← targets.mapM fun pod =>
    IO.asTask (prio := .dedicated) (sendNodeSyncToNode pod.ip 12121 version nodes)
  let deadline := (← IO.monoMsNow) + 15000
  let mut confirmed := missing.isEmpty && skipped.isEmpty && heldKeys.isEmpty
  for t in tasks do
    let mut finished := false
    for _ in [0:3000] do
      if (← IO.hasFinished t) then
        finished := true
        break
      if (← IO.monoMsNow) >= deadline then break
      IO.sleep 5
    if finished then
      match t.get with
      | .ok ok => confirmed := confirmed && ok
      | .error e =>
        confirmed := false
        IO.eprintln s!"[TopologyBroadcast] targeted send task failed: {e}"
    else
      confirmed := false
      IO.eprintln "[TopologyBroadcast] WARNING: targeted send task exceeded 15s — abandoning it"
  IO.eprintln s!"[TopologyBroadcast] Targeted attempt complete (v{version}); reply-confirmed={confirmed}"
  return confirmed

end FlareOperator.Server

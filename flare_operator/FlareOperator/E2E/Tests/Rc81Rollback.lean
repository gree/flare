/-
  E2E/Tests/Rc81Rollback.lean — data and configuration written by this build stay usable by the previous
  release, on the running cluster: the rollback path of issues flare-rc82-rollback-compat and
  flare-rc83-rollback-rc82. The previous release is `FLARE_E2E_PREV_TAG` (default 0.1.0-rc82; 0.1.0-rc81 can be
  given), used for the flared image, the operator image, the image judgement and the log labels alike.

  What the single-binary round trip (scripts/rc81_rc82_roundtrip.py) cannot show, these suites do on kind:

  suite prev-rollback (R0, R1, R1S, R2): one partition, three replicas, PVC, write load.
    R0  the cluster is created by the RELEASED operator and flared (ghcr.io/gree/*:<tag>, pulled): a
        fixed key set (some deleted: tombstones) is written; the images are the old ones.
    R1  mixed rolling UP: the operator is raised to this build and the flared image of the StatefulSet
        follows (OnDelete: the operator replaces one pod at a time) while a load writes. At every poll the
        pods' images and roles are read; at the first moments of each mixed kind - (A) an old master with
        a rebuilt new slave and (B) a new master with an old slave still in place - every Ready copy's
        dump is read: no reserved key in it, the fixed keys present. Both kinds must occur (else the test
        reports that it did not set up: a roll that never mixes proves nothing). The operator moves the master
        last, so kind B does not come by itself: when the roll stands in kind A with a slave still on the source
        image, a planned handover is started (graceful deletes of the master, up to 4 trials; see `rollWatch`).
        The clusters on released images run with the WAL-follow lines production has (`followConf`): the history
        continuation needs them. Requests over 2 s are listed with their send time against the timeline. At the end: every copy
        has the same curr_items, the same dump, every ACKed write is on every copy.
    R1S the concurrent seed (new in rc83: rc82 and older neither offer nor answer the seed token) on the data
        the previous release wrote: a PVC roll catches replicas up from the WAL and takes no full copy, so one
        replica's volume is deleted on the all-new cluster under load. Its log and the master's counters must show
        the concurrent path (reader attached, spool replayed past the checkpoint, no fall back to serial); R2 then
        rolls this copy back to the previous release.
    R2  rollback: a planned handover on the new cluster (the handover-done record and the count record
        are written), then, under load, the operator and the flared image go back, pod by pod, by
        the old operator's own rolling. Per mixed moment and at the end: curr_items equals the dump's
        count on every copy, copies equal, no reserved key (`\001flare.*`, `__flare_*`) in a dump, in a
        `get` of the reserved names or in `stats`, every ACKed write (of R1 and R2) present, no flared
        container restarted, no open error in the old pods' logs, and the old release's tombstone counter (the live
        count of the metadata family) equals a scan of it on every copy after the WAL-replicated batches.

  suites prev-rollback-standby-old / prev-rollback-standby-new (S0..S4): an external standby both ways,
    on the cluster and standby pod of wal-standby-dial:
    standby-old: masters of this build, standby pod on the released image;
    standby-new: masters and operator of the released images, standby pod of this build.
    The concurrent seed cannot run in either pair (one side does not know the token); the versions of that are
    asserted by wal-standby-seed-old-master / -old-standby and are not repeated here.
    S0  the standby seeds once from a data set of several MB (the snapshot is transferred in slices),
        one "seed from" per partition, no hold; the copies equal.
    S1  follow under write load: every ACKed write on the standby, copies equal, no reserved key.
    S2  reconnect (stop and start of the follower) under load: the cursor continues, no new snapshot, no hold.
    S3  a planned handover of a master under load: the standby continues (continued_count +1), no snapshot,
        no hold, copies equal.
    The old masters run with the follow lines production has (`followConf`; the harness does not add them to a
    released image): without them a handover cannot continue the history and the standby holds, with the old release's own
    standby as well. In standby-new the masters are old: their tombstone counter must equal a scan after every phase.

  A released image that cannot be pulled, or a container that is not recreated from the image asked for,
  is reported as `not set up` with that reason, never as a pass.

  The kind pods cannot be run from a kjob pod: the CI dispatch of these suites is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.E2E.Tests.WalStandbyUpgrade
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.Rc81Rollback

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

/-! ## Images -/

/-- The previous release's flared (the same image the standby upgrade suite uses). -/
def oldFlared : String := WalStandbyUpgrade.oldImage
/-- The previous release's operator: the same tag. -/
def oldOperator : String := s!"ghcr.io/gree/flare-operator:{WalStandbyUpgrade.prevTag}"
private def prevRel : String := WalStandbyUpgrade.prevRel
/-- This build's images (loaded into kind by the workflow). -/
def newFlared : String := "flare-node-rocksdb:test"
def newOperator : String := "flare-operator:test"

/-- A published release image (this build's are the local `:test` ones). -/
def isOld (image : String) : Bool := image.startsWith "ghcr.io/gree/"

/-- "rc82" for a released image, "new" for this build's: from the image itself, so that a suite pinned to
    another release (wal-pre-gate-mixed) is labelled with what it runs. -/
def relLabel (image : String) : String :=
  if isOld image then WalStandbyUpgrade.relOfTag ((image.splitOn ":").getLast?.getD image) else "new"

/-! ## Reserved names -/

/-- The first byte of the metadata-family key of the handover-done and count records. -/
private def ctl1 : Char := Char.ofNat 1

/-- A key that is bookkeeping of the server, never a user's: the control-byte names and the `__flare_` ones. -/
private def isReservedKey (k : String) : Bool :=
  k.startsWith "__flare_" || k.front == ctl1

def reservedKeys (copy : List (String × String)) : List String :=
  (copy.filter fun (k, _) => isReservedKey k).map (·.1)

/-- What a user's `get` of the reserved names must not return (nor any of them appear in `stats`). -/
private def reservedGetCmd : String :=
  "printf 'get __flare_repl_handover_done __flare_count_record __flare_live_count __flare_live_count_state\\r\\nget \\001flare.handover_done \\001flare.count_record\\r\\nstats\\r\\nquit\\r\\n'"

def readReservedLeak (c : Ctx) (ip : String) : IO (Option String) := do
  match ← execInDebugPod c.cfg.debugPod c.cfg.«namespace» s!"{reservedGetCmd} | nc -w 10 {ip} {c.cfg.flarePort}" with
  | .error e => return some (unobservable s!"get/stats of {ip}: {e.take 120}")
  | .ok o =>
    if containsSubstr o "VALUE " then return some s!"a get of a reserved name returned a value on {ip}: {(o.take 200).replace "\r\n" " | "}"
    if containsSubstr o "__flare_" || containsSubstr o "handover_done" || containsSubstr o "flare.count_record" then
      return some s!"stats on {ip} names a reserved key"
    return none

def sameCopy (a b : List (String × String)) : Bool :=
  let (m, e) := WalStandbyDial.diffCopies a b
  m == 0 && e == 0

/-! ## Observing the rolling cluster -/

structure PodObs where
  name : String
  ip : String
  image : String
  ready : Bool
  role : String
  state : String
  items : Option Nat

def podImageOf (ns pod : String) : IO String := do
  match ← kubectlGetJsonpath "pod" pod ns "{.spec.containers[0].image}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def restartsOf (ns pod : String) : IO Nat := do
  match ← kubectlGetJsonpath "pod" pod ns "{.status.containerStatuses[0].restartCount}" with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

def observe (c : Ctx) : IO (List PodObs) := do
  let ns := c.cfg.«namespace»
  let rows := (← c.pods).getD []
  let mut out : List PodObs := []
  for p in rows do
    let image ← podImageOf ns p.name
    let mut role := "?"
    let mut state := "?"
    let mut items : Option Nat := none
    if p.ready && !p.ip.isEmpty then
      if let some st ← c.stats p.ip then
        role := (statOf st "own_role").getD "?"
        state := (statOf st "own_state").getD "?"
        items := (statOf st "curr_items").bind (·.toNat?)
    out := out ++ [{ name := p.name, ip := p.ip, image := image, ready := p.ready && !p.deleting, role := role, state := state, items := items }]
  return out

def obsLine (o : PodObs) : String :=
  s!"{o.name}:{relLabel o.image}:{o.role}/{o.state}:ready={o.ready}:items={o.items.getD 0}"

/-- The kind of mix: (A) the master still on the source image and a rebuilt slave on the target;
    (B) the master on the target image and a slave still on the source. -/
def mixKind (toNew : Bool) (obs : List PodObs) : Option Char :=
  let onTarget := fun (o : PodObs) => if toNew then !isOld o.image else isOld o.image
  let master := obs.find? fun o => o.ready && o.role == "master" && o.state == "active"
  match master with
  | none => none
  | some m =>
    let slaves := obs.filter fun o => o.ready && o.role == "slave"
    if !onTarget m && slaves.any onTarget then some 'A'
    else if onTarget m && slaves.any (fun o => !onTarget o) then some 'B'
    else none

private def rolled (toNew : Bool) (obs : List PodObs) (n : Nat) : Bool :=
  obs.length == n && obs.all fun o =>
    o.ready && (if toNew then !isOld o.image else isOld o.image) && (o.role == "master" || o.role == "slave")
    && o.state == "active"

/-- A Ready copy's dump at a mixed moment: no reserved key, and the fixed keys (written before the
    roll, not touched by the load) present when the copy has loaded (curr_items at least their number).
    `none` = held. Pods that are replaced during the read are skipped (reported), not failed. -/
private def midCheck (c : Ctx) (label : String) (obs : List PodObs) (fixed : List (String × String)) : IO (Option String) := do
  for o in obs do
    if o.ready && !o.ip.isEmpty then
      if let some why ← readReservedLeak c o.ip then
        if !containsSubstr why "UNOBSERVABLE" then return some s!"{label}: {o.name} ({o.image}): {why}"
      match ← c.ownCopy o.ip with
      | none => c.event s!"{label}: the dump of {o.name} could not be read (the pod may be replaced); skipped"
      | some copy =>
        let res := reservedKeys copy
        if !res.isEmpty then
          return some s!"{label}: {o.name} ({o.image}) lists reserved key(s) in its dump: {res.take 3}"
        let loaded := (o.items.getD 0) ≥ fixed.length
        if loaded || o.role == "master" then
          let lost := WalStandbyDial.diffCopies fixed copy
          if lost.1 != 0 then
            return some s!"{label}: {o.name} ({o.image}, {o.role}) lacks {lost.1} of the {fixed.length} fixed keys"
        c.event s!"{label}: {o.name} {o.image} {o.role}: dump {copy.length} keys, curr_items {o.items.getD 0}, no reserved key"
  return none

/-! ## Convergence and the final comparison -/

private def livePodIps (c : Ctx) : IO (List (String × String)) := do
  return ((← c.pods).getD []).filterMap fun p => if p.ready && !p.deleting && !p.ip.isEmpty then some (p.name, p.ip) else none

/-- The tombstone counter against a scan, on one copy: `none` = equal (or the counter is not known yet). -/
private def tombstoneCheck (c : Ctx) (pod ip : String) : IO (Option String) := do
  let ns := c.cfg.«namespace»
  let some st ← c.stats ip | return some (unobservable s!"stats of {pod}")
  if (statOf st "repl_tombstones_known") != some "1" then
    c.event s!"{pod}: tombstone counter not known (repl_tombstones_known {(statOf st "repl_tombstones_known").getD "-"})"
    return none
  let live := (statOf st "repl_tombstones").bind (·.toNat?)
  match ← execInDebugPod c.cfg.debugPod ns s!"printf 'stats tombstones\\r\\nquit\\r\\n' | nc -w 60 {ip} {c.cfg.flarePort}" with
  | .error e => return some (unobservable s!"stats tombstones of {pod}: {e.take 100}")
  | .ok o =>
    let scan := (statOf o "repl_tombstones").bind (·.toNat?)
    c.event s!"{pod}: tombstones live counter {live} / scan {scan}"
    if live.isNone || scan.isNone then return some (unobservable s!"{pod}: tombstone figures not readable ({(o.take 80).replace "\r\n" " "})")
    if live != scan then return some s!"{pod}: the live tombstone counter {live.getD 0} differs from a scan {scan.getD 0} of the metadata family"
    return none

/-- Every Ready copy: same curr_items as the master, curr_items = the dump's key count, equal dumps, no reserved
    key, every ACKed write on every copy, the tombstone counters consistent. -/
def finalCompare (c : Ctx) (label : String) (nPods : Nat) (acked : List WriteRec) : IO (Option String) := do
  let converged ← waitForCondition s!"{label}: every copy has the master's curr_items" 420 do
    let obs ← observe c
    let ms := obs.filter fun o => o.role == "master" && o.state == "active"
    match ms.head? with
    | none => return false
    | some m =>
      return obs.length == nPods && obs.all fun o => o.ready && o.items == m.items && o.items.isSome
  if !converged then return some s!"{label}: the copies did not reach the same curr_items ({(← observe c).map obsLine})"
  let obs ← observe c
  let some m := obs.find? fun o => o.role == "master" && o.state == "active" | return some (unobservable "no master")
  let some mc ← c.ownCopy m.ip | return some (unobservable s!"the master's dump of {m.name}")
  c.event s!"{label}: master {m.name} {m.image}: {mc.length} keys in the dump, curr_items {m.items.getD 0}"
  for o in obs do
    if let some why ← readReservedLeak c o.ip then return some s!"{label}: {o.name}: {why}"
    let some copy ← c.ownCopy o.ip | return some (unobservable s!"the dump of {o.name}")
    if !(reservedKeys copy).isEmpty then return some s!"{label}: {o.name} ({o.image}) lists reserved keys {(reservedKeys copy).take 3}"
    if copy.length != o.items.getD 0 then
      return some s!"{label}: {o.name} ({o.image}): curr_items {o.items.getD 0} but the dump lists {copy.length} keys"
    if !sameCopy mc copy then
      let (miss, extra) := WalStandbyDial.diffCopies mc copy
      return some s!"{label}: {o.name} ({o.image}) differs from the master {m.name}: {miss} missing or other value, {extra} extra"
    let lost := missingAcks acked copy
    if !lost.isEmpty then
      return some s!"{label}: {lost.length} ACKed write(s) missing on {o.name} ({o.image}); first {(lost.head?.map (·.key)).getD "?"}"
    if let some why ← tombstoneCheck c o.name o.ip then
      if !containsSubstr why "UNOBSERVABLE" then return some s!"{label}: {why}"
  c.event s!"{label}: {obs.length} copies equal, {acked.length} ACKed writes present on each"
  return none

/-! ## The rolling cluster -/

/-- The WAL-follow lines of the chart default (cluster.rocksdb: replIdentityForward, replFollowEnabled). A cluster on a
    released image does not get them from the harness (`walFollowByDefault`: an older release keeps its own
    defaults, which are off), but the history continuation needs the replicas to follow: without them a handover
    rebuilds the replicas and an external standby holds (`not_continued`). The suites that run the released
    images set them explicitly, as production does. The keys and the CR fields exist in rc81 and rc82. -/
def followConf : String :=
  "repl-identity-forward = true\nrepl-follow-enabled = true\nrepl-follow-poll-interval-usec = 200000"
def followCr : String :=
  "    replIdentityForward: true\n    replFollowEnabled: true\n    replFollowPollIntervalUsec: 200000"

def rbCfg : ClusterConfig := {
  name := "prev-rb"
  «namespace» := "flare-prev-rb"
  partitions := 1
  replicas := 3
  operatorName := "flare-operator"
  debugPod := "debug-prev-rb"
  storageBackend := "rocksdb"
  usePvc := true
  drainSeconds := 20
  flaredMemoryLimit := "1Gi"
  flaredMemoryRequest := "512Mi"
  -- the 100 ms window: the rc81 operator ignores it; the rc82 operator knows it too, so with rc82 as the previous
  -- release its handovers may also take the window sequence
  operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_OPERATOR_HANDOVER_WINDOW", "on")]
  -- R1S: the snapshot of a few MB takes some seconds, so the WAL reader attaches while the serve is running; the
  -- hold (a test seam of this build's rebuild, unknown to older releases) leaves WAL in the spool to replay
  extraFlaredConf := followConf ++ "\nrocksdb-snapshot-bwlimit = 256"
  reserveInCr := true
  crRocksdbExtra := followCr ++ "\n    snapshotBwlimit: 256"
  flaredEnv := [("FLARE_TEST_REBUILD_SEED_REPLAY_HOLD_MS", "20000")]
  -- the node guard turns the master's graceful delete into the ordered handover
  nodeGuard := true
  flaredImageOverride := some oldFlared
  operatorImageOverride := some oldOperator
}

private def rbNs : String := rbCfg.«namespace»
private def rbCtx (test : String) : Ctx := { cfg := rbCfg, suite := "prev-rollback", test := test }
private def rbHost : String := s!"{rbCfg.name}-0.{rbNs}.svc.cluster.local"

/-- Why the released images cannot be used (set by the setup); every test then reports not set up. -/
initialize rbMissing : IO.Ref (Option String) ← IO.mkRef none
/-- The keys written before the roll (the deleted ones left out) and what the loads ACKed, across R1 and R2. -/
initialize rbFixed : IO.Ref (List (String × String)) ← IO.mkRef []
initialize rbAcked : IO.Ref (List WriteRec) ← IO.mkRef []
initialize rbUp : IO.Ref Bool ← IO.mkRef false

def pullFailure (ns : String) : IO (Option String) := do
  match ← kubectl ["get", "pods", "-n", ns, "-o", "jsonpath={range .items[*]}{.metadata.name}={.status.containerStatuses[*].state.waiting.reason} {end}"] with
  | .ok o =>
    if containsSubstr o "ImagePull" || containsSubstr o "ErrImage" then return some o.trim else return none
  | .error _ => return none

private def rbSetup : IO Unit := do
  rbMissing.set none
  rbFixed.set []
  rbAcked.set []
  rbUp.set false
  try
    deployCluster rbCfg
    discard <| waitClusterSettled rbCfg 300
  catch e =>
    match ← pullFailure rbNs with
    | some why => rbMissing.set (some s!"the released images ({oldFlared}, {oldOperator}) cannot be pulled ({why})")
    | none => throw e
  if (← rbMissing.get).isNone then
    if let some why ← pullFailure rbNs then
      rbMissing.set (some s!"the released images cannot be pulled ({why})")

private def rbNotThere : IO (Option TestResult) := do
  match ← rbMissing.get with
  | some why => return some (.fail (notSetUp why))
  | none => return none

def masterIp (c : Ctx) : IO (Option (String × String)) := do
  match findMasterFqdn (← c.nodeView) 0 with
  | none => return none
  | some f =>
    let pod := podOfFqdn f
    match ← getPodIp pod c.cfg.«namespace» with
    | some ip => return some (pod, ip)
    | none => return none

/-- The Deployment/StatefulSet image changes asked for must have been taken over by the pods (a container
    that is not recreated from the image asked for would make every later check a check of the old build). -/
def setImages (c : Ctx) (op flared : String) : IO (Option String) := do
  let ns := c.cfg.«namespace»
  match ← kubectl ["set", "image", s!"deployment/{c.cfg.operatorName}", "-n", ns, s!"flare-operator={op}"] with
  | .error e => return some s!"the operator image could not be set to {op}: {e.take 200}"
  | .ok _ => pure ()
  if !(← kubectlRolloutStatus s!"deployment/{c.cfg.operatorName}" ns 300) then
    return some s!"the operator did not roll to {op}"
  let up ← waitForCondition "the operator answers node sync" 180 do
    return !(← c.nodeView).isEmpty
  if !up then return some "the operator never answered node sync after its image change"
  let opImg := (← kubectlGetJsonpath "deployment" c.cfg.operatorName ns "{.spec.template.spec.containers[?(@.name==\"flare-operator\")].image}").toOption.getD ""
  if opImg.trim != op then return some (notSetUp s!"the operator Deployment runs '{opImg.trim}', expected {op}")
  -- the StatefulSet update goes through the operator's admission webhook (failurePolicy Fail); right after the
  -- operator's own roll its Service can still point at no ready endpoint (50505981373: "failed calling webhook"),
  -- so a webhook-call failure is retried for up to 120 s, as a GitOps sync would; any other error fails at once
  let mut lastErr := ""
  for _ in [0:24] do
    match ← kubectl ["set", "image", s!"statefulset/{c.cfg.name}-nodes", "-n", ns, s!"flared={flared}"] with
    | .ok _ => return none
    | .error e =>
      lastErr := e
      if !containsSubstr e "failed calling webhook" then
        return some s!"the flared image could not be set to {flared}: {e.take 600}"
      c.event s!"the flared image change was refused by an unreachable webhook; retrying in 5 s: {e.take 600}"
      IO.sleep 5000
  return some s!"the flared image could not be set to {flared} (the webhook stayed unreachable for 120 s): {lastErr.take 600}"

def podUidOf (ns pod : String) : IO String := do
  match ← kubectlGetJsonpath "pod" pod ns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

/-! ## A slave that stops following

A slave that stays Ready and slave/active while its master moves on is the failure a copy comparison at the
end of the roll does not see (the roll replaces the pod and the copies are equal again). So every poll compares
each Active slave's curr_items with the master's: a slave whose count has not risen over `stallPolls` polls in a
row while the master is more than `stallGap` items ahead has stopped following. The failure names what the slave
reports about its follow (state, source, epoch, pending history), which is what tells the causes apart. -/

structure SlaveTrack where
  name : String
  image : String
  ip : String
  items : Nat
  stuck : Nat

/-- items the master must be ahead by, and polls (4 s apart, plus the reads) the slave must not move for -/
def stallGap : Nat := 100
def stallPolls : Nat := 3

private def followReport (c : Ctx) (ip : String) : IO String := do
  match ← c.stats ip with
  | none => return "stats unreadable"
  | some st =>
    let keys := ["own_role", "own_state", "node_map_version", "repl_follow_state", "repl_follow_last_reason", "repl_follow_source",
      "repl_follow_source_epoch", "rocksdb_source_epoch", "rocksdb_master_id", "repl_applied_lsn", "repl_source_lsn",
      "repl_read_source_state", "history_pending", "rocksdb_fence_gen", "proxy_write_dropped", "proxy_write_failed"]
    return String.intercalate ", " (keys.map fun k => s!"{k}={(statOf st k).getD "-"}")

/-- Update the tracks from one poll; `some why` when an Active slave has stopped following. -/
private def stallStep (c : Ctx) (obs : List PodObs) (tracks : List SlaveTrack) : IO (List SlaveTrack × Option String) := do
  let master := obs.find? fun o => o.ready && o.role == "master" && o.state == "active" && o.items.isSome
  match master with
  | none => return ([], none)
  | some m =>
    let mItems := m.items.getD 0
    let mut next : List SlaveTrack := []
    let mut why : Option String := none
    for o in obs do
      if o.ready && o.role == "slave" && o.state == "active" then
        if let some s := o.items then
          let prev := tracks.find? fun t => t.name == o.name && t.image == o.image && t.ip == o.ip
          let stuck := match prev with
            | some t => if s ≤ t.items && mItems > s + stallGap then t.stuck + 1 else 0
            | none => 0
          if stuck == 1 then
            c.event s!"slave {o.name} ({relLabel o.image}) did not move while master {m.name} is at {mItems} (slave {s})"
          if stuck ≥ stallPolls && why.isNone then
            why := some s!"slave {o.name} ({o.image}) stopped following: curr_items {s} for {stuck + 1} polls while master {m.name} ({m.image}) went to {mItems}; slave: {← followReport c o.ip}; master: {← followReport c m.ip}"
          next := next ++ [{ name := o.name, image := o.image, ip := o.ip, items := s, stuck := stuck }]
    return (next, why)

/-- A new slave's process (boot id) and how many reconstructions (replica rebuilds) it had started when last seen. -/
structure RebuildTrack where
  name : String
  boot : String
  started : Nat

/-- The rollback must continue the history on the new slaves (the old operator's prepare is accepted once the
    new leader generation is quiet), never rebuild them: an Active new slave of the same process that started a
    reconstruction since the last poll was rebuilt instead of continuing. Pods are told apart by their boot id, so a
    pod the roll recreated starts a new track. -/
private def rebuildStep (c : Ctx) (obs : List PodObs) (tracks : List RebuildTrack) : IO (List RebuildTrack × Option String) := do
  let mut next : List RebuildTrack := []
  let mut why : Option String := none
  for o in obs do
    if o.ready && !isOld o.image && o.role == "slave" && o.state == "active" then
      if let some st ← c.stats o.ip then
        let boot := (statOf st "reconstruction_boot_id").getD ""
        let started := ((statOf st "reconstruction_started").bind (·.toNat?)).getD 0
        if let some t := tracks.find? fun t => t.name == o.name && t.boot == boot then
          if started > t.started && why.isNone then
            why := some s!"the new slave {o.name} started a reconstruction ({t.started} -> {started}) during the rollback: it was rebuilt, not continued; {← followReport c o.ip}"
        next := next ++ [{ name := o.name, boot := boot, started := started }]
  return (next, why)

/-- Roll to the target and watch it: the mixed kinds seen (A, B), checked while they stand.

    The operator replaces the slaves first and the master last, so by itself the roll shows kind A (master on the
    source image, a rebuilt slave on the target) but never kind B (master on the target image, a slave still on the
    source): the master moves only when no slave is left on the source. To make B happen, when the roll stands in A
    with another slave still on the source, a planned handover is started by graceful deletes of the master (the node
    guard turns them into the ordered handover, as in `plannedSwitchRb`). The successor is the operator's choice: if it
    is a slave on the target, the new master is on the target and the slave left on the source makes B (the old master's
    pod is recreated on the target image, as the template names it); if it is the slave on the source, the
    state is A again and the next trial follows (at most `maxInject` handovers). A roll that never showed both kinds
    still ends as "not set up", never as a pass. -/
private def rollWatch (c : Ctx) (toNew : Bool) (fixed : List (String × String)) : IO (Except String (Bool × Bool)) := do
  let nPods := c.cfg.partitions * c.cfg.replicas
  let ns := c.cfg.«namespace»
  let maxInject := 4
  let mut seenA := 0
  let mut seenB := 0
  let mut finished := false
  let mut injected := 0
  let mut pending : Option (String × String) := none
  let mut tracks : List SlaveTrack := []
  let mut rtracks : List RebuildTrack := []
  let t0 ← IO.monoMsNow
  let mut polls := 0
  while !finished && ((← IO.monoMsNow) - t0) < 1800000 do
    polls := polls + 1
    let obs ← observe c
    let opImg := ((← kubectlGetJsonpath "deployment" c.cfg.operatorName ns "{.spec.template.spec.containers[?(@.name==\"flare-operator\")].image}").toOption.getD "").trim
    c.art "timeline.txt" s!"{← utcNow} POLL operator={relLabel opImg} {obs.map obsLine}"
    let kind := mixKind toNew obs
    let (tracks', stalled) ← stallStep c obs tracks
    tracks := tracks'
    if let some why := stalled then return .error why
    if !toNew then
      let (rt, rebuilt) ← rebuildStep c obs rtracks
      rtracks := rt
      if let some why := rebuilt then return .error why
    match kind with
    | some k =>
      let n := if k == 'A' then seenA else seenB
      if n < 3 then
        c.event s!"mixed kind {k} ({if k == 'A' then "master on the source image, slave on the target" else "master on the target image, slave on the source"}): {obs.map obsLine}"
        if let some why ← midCheck c s!"mixed-{k}-{n + 1}" obs fixed then return .error why
      if k == 'A' then seenA := seenA + 1 else seenB := seenB + 1
    | none => pure ()
    let onTarget := fun (o : PodObs) => if toNew then !isOld o.image else isOld o.image
    -- the handover in progress: the graceful delete is repeated until the master's pod is replaced
    if let some (m, uid0) := pending then
      let u ← podUidOf ns m
      if u != uid0 then
        c.event s!"the injected handover moved the master away from {m}"
        pending := none
      else
        discard <| kubectl ["delete", "pod", m, "-n", ns, "--wait=false"]
    else if seenB == 0 && injected < maxInject && kind == some 'A'
        && obs.all (·.ready) && obs.length == nPods
        && (obs.filter fun o => o.role == "slave" && !onTarget o).length ≥ 1 then
      if let some m := obs.find? fun o => o.role == "master" && o.state == "active" then
        injected := injected + 1
        let uid0 ← podUidOf ns m.name
        c.event s!"injected planned handover {injected}/{maxInject}: the master {m.name} is deleted gracefully while a slave is still on the source image ({obs.map obsLine})"
        discard <| kubectl ["delete", "pod", m.name, "-n", ns, "--wait=false"]
        pending := some (m.name, uid0)
    if rolled toNew obs nPods then
      finished := true
    else
      IO.sleep 4000
  if !finished then
    return .error s!"the roll did not finish within 30 min (last: {(← observe c).map obsLine})"
  c.event s!"roll finished after {polls} polls; mixed polls seen: kind A {seenA}, kind B {seenB}; handovers injected {injected}"
  return .ok (seenA > 0, seenB > 0)

/-- The requests that waited over 2 s (the planned-operation ceiling) with their send time (UTC, to be read against
    the timeline's POLL / EVENT lines: which pods, which operator, were in place) and what they waited for. -/
private def reportSlow (c : Ctx) (name : String) (res : LoadResult) : IO Unit := do
  let slow := res.recs.filter fun r => r.m1 - r.m0 > 2000000
  c.event s!"{name}: {slow.length} request(s) over 2 s"
  for r in slow.take 8 do
    c.event s!"{name}: a request waited {(r.m1 - r.m0) / 1000} ms, sent {wallClockUtc r.t0} UTC -> {r.peer} {r.reply} (resolve {r.rd / 1000} ms, connect {r.cd / 1000} ms)"

/-- Which way each pod's current process got its copy, as its log says (a replaced container's log is gone).
    Reporting only: a PVC roll normally takes no full copy, so the concurrent seed does not run in it (R1S). -/
private def reportCopyPaths (c : Ctx) (label : String) : IO Unit := do
  for pod in (← c.pods).getD [] do
    let lines := (← kubectlLogs pod.name c.cfg.«namespace» 200000).splitOn "\n"
    let hits := lines.filter fun l =>
      containsSubstr l "seed: " || containsSubstr l "staged rebuild" || containsSubstr l "reconstruction via"
    if hits.isEmpty then
      c.event s!"{label}: {pod.name}: no copy or catch-up line in the log: no full copy, the concurrent seed did not run"
    else
      for l in hits.take 8 do
        c.event s!"{label}: {pod.name}: {l.take 300}"

private def startRbLoad (c : Ctx) (name : String) : IO (Option String) := do
  match ← c.ensureLoadWriter with
  | .error e => return some (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad name rbHost 2 40) then return some (notSetUp "the write load did not start")
  return none

private def r0 : IO TestResult := do
  if let some r ← rbNotThere then return r
  let c := rbCtx "r0-prev-cluster"
  let ns := rbNs
  for pod in (← c.pods).getD [] do
    let img ← podImageOf ns pod.name
    if img != oldFlared then return .fail (notSetUp s!"{pod.name} runs {img}, expected {oldFlared}")
  let opImg := ((← kubectlGetJsonpath "deployment" rbCfg.operatorName ns "{.spec.template.spec.containers[?(@.name==\"flare-operator\")].image}").toOption.getD "").trim
  if opImg != oldOperator then return .fail (notSetUp s!"the operator runs '{opImg}', expected {oldOperator}")
  let some (mPod, mIp) ← masterIp c | return .fail (notSetUp "no master")
  c.conditions [s!"{prevRel} operator {oldOperator}, flared {oldFlared}", s!"master {mPod}"]
  let n := 200
  let stored ← writeKeys rbCfg.debugPod ns mIp rbCfg.flarePort "pre" n
  if stored < n then return .fail (notSetUp s!"only {stored}/{n} fixed keys stored on {prevRel}")
  -- deletions leave tombstones in the metadata family
  let del := 20
  discard <| execInDebugPod rbCfg.debugPod ns
    s!"(awk 'BEGIN\{for(i=0;i<{del};i++) printf \"delete pre_%d\\r\\n\", i}'; sleep 2) | nc -w 30 {mIp} {rbCfg.flarePort}"
  let fixed := (List.range n).filter (· ≥ del) |>.map fun i => (s!"pre_{i}", s!"val_{i}")
  rbFixed.set fixed
  let ok ← waitForCondition s!"{prevRel} copies equal" 120 do
    let obs ← observe c
    let ms := obs.filter fun o => o.role == "master"
    return obs.length == 3 && (match ms.head? with
      | some m => m.items == some (n - del) && obs.all (·.items == m.items)
      | none => false)
  if !ok then return .fail s!"the {prevRel} copies do not hold {n - del} items ({(← observe c).map obsLine})"
  c.event s!"{prevRel} baseline: {n - del} fixed keys on 3 copies"
  return .pass

private def r1 : IO TestResult := do
  if let some r ← rbNotThere then return r
  let c := rbCtx "r1-mixed-rolling-up"
  let fixed ← rbFixed.get
  if fixed.isEmpty then return .fail (notSetUp "R0 did not write the fixed keys")
  if let some why ← startRbLoad c "r1" then return .fail why
  IO.sleep 10000
  if let some why ← setImages c newOperator newFlared then
    discard <| c.stopLoad "r1" 2
    return .fail why
  c.event "operator raised to this build, flared image of the StatefulSet raised: the operator's OnDelete rolling starts"
  let r ← rollWatch c true fixed
  IO.sleep 15000
  let some res ← c.stopLoad "r1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := WalStandbyDial.ackedOf res
  rbAcked.set acked
  match r with
  | .error why => return .fail why
  | .ok (a, b) =>
    c.event s!"{(loadStats res).summary "r1"}"
    reportSlow c "r1" res
    reportCopyPaths c "r1"
    if acked.length < 400 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
    -- the final state is compared first: a data difference is a verdict, a roll that never mixed is not
    if let some why ← finalCompare c "R1 end" 3 (acked ++ []) then
      return .fail why
    for pod in (← c.pods).getD [] do
      if (← podImageOf rbNs pod.name) != newFlared then return .fail s!"{pod.name} is not on {newFlared} after the roll"
    rbUp.set true
    if !a then return .fail (notSetUp "the roll never showed an old master with a new slave (kind A): the mixed state was not checked")
    if !b then return .fail (notSetUp "the roll never showed a new master with an old slave (kind B): the mixed state was not checked")
    return .pass

/-- Store the values that make R1S's snapshot transfer long enough for the WAL reader to attach to it
    (`snapshotBwlimit` of the cluster): keys `from..to-1` of 2000 random letters, not compressible to nothing.
    At most 2 MB per exec (the kubectl wrapper ends a call after 30 s). -/
private def bulkFill («from» «to» : Nat) : IO Nat := do
  let cmd := s!"(awk 'BEGIN\{srand(); p=\"\"; for(j=0;j<22000;j++) p=p sprintf(\"%c\", 97+int(rand()*26)); for(i={«from»};i<{«to»};i++)\{v=substr(p, 1+int(rand()*20000), 2000); printf \"set seedfill_%d 0 0 2000\\r\\n%s\\r\\n\", i, v}}'; sleep 2) | nc -w 20 {rbHost} {rbCfg.flarePort} | grep -c STORED"
  match ← execInDebugPod rbCfg.debugPod rbNs cmd with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

private def pvcUidOf (name : String) : IO String := do
  match ← kubectlGetJsonpath "pvc" name rbNs "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def numAfter (line marker : String) : Option Nat :=
  match line.splitOn marker with
  | _ :: rest :: _ => (rest.takeWhile Char.isDigit).toNat?
  | _ => none

private def statNatAt (c : Ctx) (ip key : String) : IO (Option Nat) := do
  return (← c.stats ip).bind fun st => (statOf st key).bind (·.toNat?)

private def r1s : IO TestResult := do
  if let some r ← rbNotThere then return r
  let c := rbCtx "r1s-concurrent-seed"
  let ns := rbNs
  if !(← rbUp.get) then return .fail (notSetUp "R1 did not bring the cluster to this build")
  let some (mPod, mIp) ← masterIp c | return .fail (notSetUp "no master")
  let some replica := (← observe c).find? fun o => o.ready && o.role == "slave" && o.name != mPod
    | return .fail (notSetUp "no replica")
  let filled := (← bulkFill 0 750) + (← bulkFill 750 1500)
  if filled < 1400 then return .fail (notSetUp s!"only {filled}/1500 fill values stored: the transfer would be too short")
  let some attached0 ← statNatAt c mIp "seed_reader_attached_total"
    | return .fail (unobservable s!"seed_reader_attached_total of {mPod}")
  let timeouts0 := (← statNatAt c mIp "seed_attach_timeout_total").getD 0
  let pvc ← match ← kubectlGetJsonpath "pod" replica.name ns "{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}" with
    | .ok o => pure o.trim
    | .error _ => pure ""
  if pvc == "" then return .fail (notSetUp s!"the volume claim of {replica.name} is unknown")
  let uid0 ← podUidOf ns replica.name
  let pvcUid0 ← pvcUidOf pvc
  if let some why ← startRbLoad c "r1s" then return .fail why
  c.event s!"replica {replica.name} loses its volume {pvc} under write load; master {mPod}, attached readers {attached0}"
  for args in [["delete", "pvc", pvc, "-n", ns, "--wait=false"], ["delete", "pod", replica.name, "-n", ns, "--wait=false"]] do
    match ← kubectl args with
    | .ok _ => pure ()
    | .error e =>
      discard <| c.stopLoad "r1s" 2
      return .fail (notSetUp s!"kubectl {" ".intercalate args} failed: {e.take 200}")
  let rebuilt ← waitForCondition s!"{replica.name} is recreated on a new claim and its rebuild is done" 600 (pollMs := 2000) do
    let u ← podUidOf ns replica.name
    let pu ← pvcUidOf pvc
    if u == "" || u == uid0 || pu == "" || pu == pvcUid0 then return false
    return containsSubstr (← kubectlLogs replica.name ns 200000) "staged rebuild DONE"
  let some res ← c.stopLoad "r1s" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := (← rbAcked.get) ++ WalStandbyDial.ackedOf res
  rbAcked.set acked
  let lines := (← kubectlLogs replica.name ns 200000).splitOn "\n"
  for l in (lines.filter fun l => containsSubstr l "seed: " || containsSubstr l "staged ").take 12 do
    c.event s!"r1s: {replica.name}: {l.take 300}"
  if !rebuilt then return .fail s!"{replica.name} did not log `staged rebuild DONE` on a new claim within 600 s"
  if !(lines.any (containsSubstr · "the master serves the concurrent WAL")) then
    return .fail "the rebuilt replica never started the WAL reader: the concurrent seed was not used"
  if lines.any (containsSubstr · "back to the serial rebuild") then
    return .fail "the concurrent seed fell back to the serial rebuild"
  let cp := lines.findSome? fun l => if containsSubstr l "staged snapshot: checkpoint sequence" then numAfter l "checkpoint sequence " else none
  let replayed := lines.findSome? fun l => if containsSubstr l "staging copy replayed from the spool" then numAfter l "cursor " else none
  match cp, replayed with
  | some cpSeq, some cur =>
    if cur <= cpSeq then return .fail s!"the spool replay ended at {cur}, not past the checkpoint {cpSeq}"
  | _, _ => return .fail "the replica's log has no checkpoint or no spool replay line"
  let attached1 := (← statNatAt c mIp "seed_reader_attached_total").getD 0
  let timeouts1 := (← statNatAt c mIp "seed_attach_timeout_total").getD 0
  c.event s!"concurrent seed used: readers attached {attached0} -> {attached1}; attach timeouts {timeouts0} -> {timeouts1}; checkpoint {cp}, cursor after the spool replay {replayed}"
  if attached1 <= attached0 then return .fail "the master counted no attached WAL reader"
  if timeouts1 != timeouts0 then return .fail "the master's attach window timed out"
  if let some why ← finalCompare c "R1S end" 3 acked then return .fail why
  return .pass

/-- A planned handover on the new cluster: graceful deletes of the master until the node guard lets the pod go. -/
private def plannedSwitchRb (c : Ctx) : IO Bool := do
  let ns := c.cfg.«namespace»
  let some (m0, _) ← masterIp c | return false
  let uid0 ← match ← kubectlGetJsonpath "pod" m0 ns "{.metadata.uid}" with | .ok o => pure o.trim | .error _ => pure ""
  c.event s!"the master {m0} is deleted gracefully (the node guard starts the handover)"
  let gone ← waitForCondition s!"the master {m0} is deleted after its handover" 300 do
    discard <| kubectl ["delete", "pod", m0, "-n", ns, "--wait=false"]
    let u ← match ← kubectlGetJsonpath "pod" m0 ns "{.metadata.uid}" with | .ok o => pure o.trim | .error _ => pure ""
    return u != uid0
  if !gone then return false
  let moved ← waitForCondition "another pod is the master" 300 do
    match ← masterIp c with
    | some (q, _) => return q != m0
    | none => return false
  if moved then discard <| waitClusterSettled c.cfg 300
  return moved

private def openErrorNeedles : List String :=
  ["Failed to open", "failed to open", "Unable to open", "unknown column family", "Column family not found",
   "Corruption", "Invalid argument", "storage open failed", "cannot open"]

private def r2 : IO TestResult := do
  if let some r ← rbNotThere then return r
  let c := rbCtx "r2-rollback-to-prev"
  let fixed ← rbFixed.get
  if !(← rbUp.get) then return .fail (notSetUp "R1 did not bring the cluster to this build")
  -- the handover on this build: the handover-done record and the count record are written by it
  if !(← plannedSwitchRb c) then return .fail (notSetUp "the planned handover on this build did not move the master")
  let hLogs ← do
    let mut n := 0
    for pod in (← c.pods).getD [] do
      match ← kubectl ["logs", "-n", rbNs, pod.name, "-c", "flared", "--tail=-1"] with
      | .ok o => if containsSubstr o "handover" then n := n + 1
      | .error _ => pure ()
    pure n
  c.event s!"handover on this build done; {hLogs} pod log(s) mention a handover"
  -- the rollback happens later than the last leader operation of this build: the leader generation it installed
  -- must have been quiet for the time flared waits before an old-form (rc81) operator retires it (60 s)
  IO.sleep 75000
  if let some why ← startRbLoad c "r2" then return .fail why
  IO.sleep 10000
  if let some why ← setImages c oldOperator oldFlared then
    discard <| c.stopLoad "r2" 2
    return .fail why
  c.event s!"operator and flared image back to {prevRel}: the {prevRel} operator's OnDelete rolling replaces the pods one at a time"
  let r ← rollWatch c false fixed
  IO.sleep 15000
  let some res ← c.stopLoad "r2" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := (← rbAcked.get) ++ WalStandbyDial.ackedOf res
  match r with
  | .error why => return .fail why
  | .ok (a, b) =>
    c.event s!"{(loadStats res).summary "r2"}"
    reportSlow c "r2" res
    reportCopyPaths c "r2"
    if (WalStandbyDial.ackedOf res).length < 400 then return .fail (notSetUp s!"only {(WalStandbyDial.ackedOf res).length} ACKed writes under the rollback")
    -- no container restarted, no open error in an old pod's log
    for pod in (← c.pods).getD [] do
      if (← podImageOf rbNs pod.name) != oldFlared then return .fail s!"{pod.name} is not on {oldFlared} after the rollback"
      if (← restartsOf rbNs pod.name) != 0 then
        return .fail s!"{pod.name} ({prevRel}) restarted its container: {(← kubectl ["logs", "-n", rbNs, pod.name, "-c", "flared", "--previous", "--tail=30"]).toOption.getD ""}"
      for flag in [[], ["--previous"]] do
        match ← kubectl (["logs", "-n", rbNs, pod.name, "-c", "flared", "--tail=-1"] ++ flag) with
        | .ok o =>
          for l in o.splitOn "\n" do
            if openErrorNeedles.any (containsSubstr l ·) then
              return .fail s!"{pod.name} ({prevRel}) logged an open/storage error: {l.take 300}"
        | .error _ => pure ()
    if let some why ← finalCompare c "R2 end" 3 acked then return .fail why
    if !a then return .fail (notSetUp "the rollback never showed a new master with an old slave (kind A): the mixed state was not checked")
    if !b then return .fail (notSetUp "the rollback never showed an old master with a new slave (kind B): the mixed state was not checked")
    return .pass

def rollingSuite : TestSuite := {
  name := "prev-rollback"
  setup := rbSetup
  onFailure := dumpClusterDiagnostics rbNs s!"app={rbCfg.operatorName}"
  teardown := cleanupCluster rbCfg
  tests := [
    { name := s!"R0: the cluster made by the released operator and flared ({prevRel}) holds a fixed key set, some deleted: three equal copies on {prevRel} images", run := r0 },
    { name := s!"R1: mixed rolling up under write load ({prevRel} -> this build, OnDelete one pod at a time): in the old-master/new-slave and the new-master/old-slave states every copy's dump has no reserved key and the fixed keys; at the end curr_items, dumps, ACKed writes and tombstone counters agree on every copy", run := r1 },
    { name := s!"R1S: on the data written by {prevRel}, a replica that lost its volume is rebuilt under write load with the concurrent seed (its log and the master's counters say so), and every copy agrees", run := r1s },
    { name := s!"R2: after a handover on this build, rollback to {prevRel} under write load (operator and flared one pod at a time): per mixed state and at the end curr_items = dump count, copies equal, no reserved key in dump / get / stats, every ACKed write present, no container restart, no open error, tombstone counter = scan", run := r2 }
  ]
}

/-! ## An external standby, both ways -/

/-- Why the released images cannot be used for this direction. -/
initialize sbMissing : IO.Ref (Option String) ← IO.mkRef none
initialize sbBefore : IO.Ref (List (Nat × Nat × Nat)) ← IO.mkRef []

private def sbCtx (suite test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := suite, test := test }

private def fillKeys : Nat := 6000

/-- Several MB written before the standby is released, so that its first seed is a transfer of many slices;
    some deleted (tombstones). Runs while the standby is held. -/
private def prefill : IO Unit := do
  let ns := WalStandbyDial.ns
  let dbg := WalStandbyDial.debugPod
  for p in WalStandbyDial.partitions do
    if let some (_, mIp) ← WalStandbyDial.master p then
      let cmd := s!"(awk 'BEGIN\{v=sprintf(\"%1000s\",\"x\"); for(i=0;i<{fillKeys};i++) printf \"set fill{p}_%d 0 0 1000\\r\\n%s\\r\\n\", i, v}'; sleep 3) | nc -w 120 {mIp} {WalStandbyDial.port} | grep -c STORED"
      let r ← execInDebugPod dbg ns cmd
      IO.println s!"  prefill p{p}: {r.toOption.getD "?"} STORED"
      discard <| execInDebugPod dbg ns
        s!"(awk 'BEGIN\{for(i=0;i<100;i++) printf \"delete fill{p}_%d\\r\\n\", i}'; sleep 2) | nc -w 30 {mIp} {WalStandbyDial.port}"

private def sbSetup (mastersOld standbyOld : Bool) : IO Unit := do
  sbMissing.set none
  sbBefore.set []
  let c : ClusterConfig :=
    if mastersOld then
      { WalStandbyDial.cfg with
          flaredImageOverride := some oldFlared
          operatorImageOverride := some oldOperator
          extraFlaredConf := WalStandbyDial.cfg.extraFlaredConf ++ "\n" ++ followConf
          crRocksdbExtra := WalStandbyDial.cfg.crRocksdbExtra ++ "\n" ++ followCr }
    else WalStandbyDial.cfg
  try
    WalStandbyDial.setupDialWith c (beforeRelease := prefill)
      (image? := if standbyOld then some (oldFlared, "IfNotPresent") else none)
  catch e =>
    let sb ← kubectlGetJsonpath "pod" WalStandbyDial.standbyPod WalStandbyDial.ns "{.status.containerStatuses[0].state.waiting.reason}"
    let sbWhy := (sb.toOption.getD "").trim
    if standbyOld && (containsSubstr sbWhy "ImagePull" || containsSubstr sbWhy "ErrImage") then
      sbMissing.set (some s!"the old standby image {oldFlared} cannot be pulled ({sbWhy})")
    else
      match ← pullFailure WalStandbyDial.ns with
      | some why => sbMissing.set (some s!"a released image cannot be pulled ({why})")
      | none => throw e

private def sbThere : IO (Option TestResult) := do
  match ← sbMissing.get with
  | some why => return some (.fail (notSetUp why))
  | none => return none

/-- Masters of both partitions: the live tombstone counter equals a scan (old masters: the metadata family
    that this build's batches reach through the WAL). -/
private def mastersTombstones (c : Ctx) : IO (Option String) := do
  for p in WalStandbyDial.partitions do
    match ← WalStandbyDial.master p with
    | none => return some (unobservable s!"no master of partition {p}")
    | some (pod, ip) =>
      if let some why ← tombstoneCheck c pod ip then
        if !containsSubstr why "UNOBSERVABLE" then return some why
  return none

/-- verifyEqual of wal-standby-dial, with the reserved keys looked for in both copies. -/
private def sbVerify (c : Ctx) (acked : List WriteRec) : IO (Option String) := do
  if !(← WalStandbyDial.waitCaughtUp 420) then
    return some s!"the standby did not reach the masters' positions (p0 {(← WalStandbyDial.status 0).getD "none"}; p1 {(← WalStandbyDial.status 1).getD "none"})"
  if !(← WalStandbyDial.stopStandby) then return some "the follower did not stop"
  let mut union : List (String × String) := []
  let mut bad : Option String := none
  for p in WalStandbyDial.partitions do
    let sc ← WalStandbyDial.standbyCopy p
    let some (_, mIp) ← WalStandbyDial.master p | bad := some (unobservable s!"no master of partition {p}")
    if bad.isNone then
      match ← c.ownCopy mIp, sc with
      | some mc, some scopy =>
        let (missing, extra) := WalStandbyDial.diffCopies mc scopy
        c.event s!"partition {p}: master {mc.length} keys, standby {scopy.length} keys; missing {missing}, extra {extra}"
        if missing != 0 || extra != 0 then
          bad := some s!"partition {p}: the standby's copy differs from the master's: {missing} missing or with another value, {extra} extra"
        else if !(reservedKeys mc).isEmpty || !(reservedKeys scopy).isEmpty then
          bad := some s!"partition {p}: a reserved key is listed (master {(reservedKeys mc).take 2}, standby {(reservedKeys scopy).take 2})"
        union := union ++ scopy
      | _, _ => bad := some (unobservable s!"a copy of partition {p} could not be read")
  WalStandbyDial.startStandby
  if let some why := bad then return some why
  let lost := missingAcks acked union
  c.event s!"ACKed writes {acked.length}, missing on the standby {lost.length}"
  if !lost.isEmpty then
    return some s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  return none

private def loadAndVerify (c : Ctx) (name : String) (secs : Nat) : IO TestResult := do
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad name WalStandbyDial.extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep (secs * 1000).toUInt32
  let some res ← c.stopLoad name 2 | return .fail (unobservable "the load's log could not be read")
  let acked := WalStandbyDial.ackedOf res
  if acked.length < 300 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  if let some why ← sbVerify c acked then return .fail why
  return .pass

private def s0 (suite : String) : IO TestResult := do
  if let some r ← sbThere then return r
  let c := sbCtx suite "s0-seed"
  let img := ((← kubectlGetJsonpath "pod" WalStandbyDial.standbyPod WalStandbyDial.ns "{.spec.containers[0].image}").toOption.getD "").trim
  c.event s!"standby image {img}; flared: {((← WalStandbyDial.sx "flared --version 2>&1 | head -1").toOption.getD "?").trim}"
  if !(← WalStandbyDial.waitFollowing "the standby seeded and following (both partitions)" 600) then
    return .fail s!"the standby is not following (p0 {(← WalStandbyDial.status 0).getD "none"}; p1 {(← WalStandbyDial.status 1).getD "none"})"
  let mut rows : List (Nat × Nat × Nat) := []
  for p in WalStandbyDial.partitions do
    if (← WalStandbyDial.seedCount p) != 1 then return .fail s!"partition {p}: seed_count {← WalStandbyDial.seedCount p}, expected 1"
    let lines ← WalStandbyDial.logCount s!"partition {p}: seed from"
    if lines != 1 then return .fail s!"partition {p}: {lines} \"seed from\" line(s), expected 1"
    if (← WalStandbyDial.heldNow p) then return .fail s!"partition {p}: held after the seed ({(← WalStandbyDial.statusField p "hold_reason").getD "-"})"
    rows := rows ++ [(p, 1, 0)]
  sbBefore.set rows
  c.event s!"{fillKeys} keys of 1000 bytes per partition were transferred; snapshot receive lines in the standby log: {← WalStandbyDial.logCount "snapshot bootstrap: receiving"}"
  if let some why ← sbVerify c [] then return .fail why
  return .pass

private def s1 (suite : String) : IO TestResult := do
  if let some r ← sbThere then return r
  if (← sbBefore.get).isEmpty then return .fail (notSetUp "S0 did not seed")
  let c := sbCtx suite "s1-follow-under-load"
  loadAndVerify c "s1" 30

private def s2 (suite : String) : IO TestResult := do
  if let some r ← sbThere then return r
  let rows ← sbBefore.get
  if rows.isEmpty then return .fail (notSetUp "S0 did not seed")
  let c := sbCtx suite "s2-reconnect-from-cursor"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "s2" WalStandbyDial.extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  let mut cursors : List (Nat × Nat) := []
  for p in WalStandbyDial.partitions do
    cursors := cursors ++ [(p, (← WalStandbyDial.statusNat p "cursor").getD 0)]
  let seeds0 ← WalStandbyDial.logCount "seed from"
  if !(← WalStandbyDial.restartStandby) then
    discard <| c.stopLoad "s2" 2
    return .fail "the follower did not stop"
  let ok ← WalStandbyDial.waitFollowing "the follower following again after its restart" 240
  IO.sleep 10000
  let some res ← c.stopLoad "s2" 2 | return .fail (unobservable "the load's log could not be read")
  if !ok then return .fail s!"not following after the reconnect (p0 {(← WalStandbyDial.status 0).getD "none"}; p1 {(← WalStandbyDial.status 1).getD "none"})"
  for (p, seeds, _) in rows do
    if (← WalStandbyDial.seedCount p) != seeds then return .fail s!"partition {p}: the reconnect took a snapshot (seed_count {← WalStandbyDial.seedCount p})"
    if (← WalStandbyDial.heldNow p) then return .fail s!"partition {p}: held after the reconnect"
  if (← WalStandbyDial.logCount "seed from") != seeds0 then return .fail "a \"seed from\" line appeared after the reconnect"
  for (p, cur0) in cursors do
    let cur := (← WalStandbyDial.statusNat p "cursor").getD 0
    c.event s!"partition {p}: cursor {cur0} -> {cur}"
    if cur0 == 0 || cur < cur0 then return .fail s!"partition {p}: the cursor did not continue from {cur0} (now {cur})"
  let acked := WalStandbyDial.ackedOf res
  if acked.length < 300 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  match ← sbVerify c acked with
  | some why => return .fail why
  | none => return .pass

private def s3 (suite : String) (mastersOld : Bool) : IO TestResult := do
  if let some r ← sbThere then return r
  let rows ← sbBefore.get
  if rows.isEmpty then return .fail (notSetUp "S0 did not seed")
  let c := sbCtx suite "s3-handover-follow"
  if !(← WalStandbyDial.waitFollowing "the standby following" 180) then return .fail "the standby is not following"
  if !(← WalStandbyDial.waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let cont0 := (← WalStandbyDial.statusNat 0 "continued_count").getD 0
  let seed0 ← WalStandbyDial.seedCount 0
  let some (m0, _) ← WalStandbyDial.master 0 | return .fail (notSetUp "no master of partition 0")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "s3" WalStandbyDial.extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 10000
  let moved ← WalStandbyDial.plannedSwitch c 0 m0
  let continued ← waitForCondition "the standby continued on the new master" 300 do
    return (← WalStandbyDial.following 0) && (← WalStandbyDial.statusNat 0 "continued_count").getD 0 > cont0
  IO.sleep 10000
  let some res ← c.stopLoad "s3" 2 | return .fail (unobservable "the load's log could not be read")
  if !moved then return .fail (notSetUp s!"the master did not move away from {m0}")
  if !continued then
    return .fail s!"the standby did not continue after the handover ({if mastersOld then prevRel else "new"} masters; status {(← WalStandbyDial.status 0).getD "none"})"
  if (← WalStandbyDial.seedCount 0) != seed0 then return .fail s!"the handover took a snapshot (seed_count {seed0} -> {← WalStandbyDial.seedCount 0})"
  if (← WalStandbyDial.heldNow 0) then return .fail s!"the standby holds after the handover ({(← WalStandbyDial.statusField 0 "hold_reason").getD "-"})"
  let acked := WalStandbyDial.ackedOf res
  if acked.length < 300 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  if let some why ← sbVerify c acked then return .fail why
  -- the masters' tombstone counters after the handover and the replicated batches
  if mastersOld then
    if let some why ← mastersTombstones c then return .fail why
  return .pass

private def tombstonesTest (suite : String) : IO TestResult := do
  if let some r ← sbThere then return r
  let c := sbCtx suite "s4-master-tombstone-counters"
  if let some why ← mastersTombstones c then return .fail why
  return .pass

private def standbySuite (name : String) (mastersOld standbyOld : Bool) (title : String) : TestSuite := {
  name := name
  setup := sbSetup mastersOld standbyOld
  onFailure := WalStandbyDial.onFailureDial
  teardown := WalStandbyDial.teardownDial
  tests := [
    { name := s!"S0: {title} seeds once from several MB (slices) and follows: seed_count 1, one \"seed from\" per partition, no hold, copies equal, no reserved key", run := s0 name },
    { name := s!"S1: {title} follows under write load: every ACKed write on the standby, copies equal", run := s1 name },
    { name := s!"S2: {title} reconnects from its cursor under load: no new snapshot, no hold, the cursor does not go back, copies equal", run := s2 name },
    { name := s!"S3: {title} keeps following through a planned handover under load: continued_count +1, no snapshot, no hold, copies equal", run := s3 name mastersOld },
    { name := s!"S4: {title}: the masters' tombstone counters equal a scan (old masters read; this build's masters are read by prev-rollback)", run := tombstonesTest name }
  ]
}

/-- New masters, old standby. -/
def standbyOldSuite : TestSuite :=
  standbySuite "prev-rollback-standby-old" false true s!"the standby of the previous release ({prevRel}) on this build's masters"

/-- Old masters and operator, new standby. -/
def standbyNewSuite : TestSuite :=
  standbySuite "prev-rollback-standby-new" true false s!"the standby of this build on the previous release's masters ({prevRel})"

def suites : List TestSuite := [rollingSuite, standbyOldSuite, standbyNewSuite]

end FlareOperator.E2E.Tests.Rc81Rollback

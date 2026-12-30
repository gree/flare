/-
  E2E/Tests/WalStandbyUpgrade.lean — an external standby upgraded from the previous release continues
  from its cursor, without a new snapshot (issue flare-standby-upgrade-no-reseed; docs/RUNBOOK.md
  "Upgrading an external standby").

  The previous release is `FLARE_E2E_PREV_TAG` (default 0.1.0-rc82). The standby's own records
  (STANDBY_STATE, STANDBY_LATCH, STANDBY_HOLD, STANDBY_RESET_*) are written by wal_standby.cc /
  wal_standby_policy.h, which changed since both rc81 and rc82, so what the suite shows on the running
  pair is that the new process reads what the old one wrote:

  - the OLD build is the published release image ghcr.io/gree/flare-node-rocksdb:<tag> (the same
    mechanism as continuous-replication-upgrade: a released image, pulled IfNotPresent), used as the
    standby pod's image. The masters are of THIS build (the cluster's own image): the masters' version is
    not the subject, and a standby is upgraded while its masters already are (the operator order of the
    release notes: masters first, then the standbys).
  - the standby pod is the one of wal-standby-dial (same cluster, same dial, same load writer); the
    upgrade is a stop of the follower (SIGTERM, as a service stop), the image of the pod set to the build
    under test (the package replaced) and the follower started again with the same data directory and
    the same configuration, while the write load keeps running.

  U0  the standby on the previous release seeds once and follows: seed_count 1, "seed from" once per partition, latch,
      no hold; the masters' snapshot_count for it recorded.
  U1  under write load the follower is stopped, the image is replaced by this build, the follower is
      started again: following within a bound, NO new snapshot (no "seed from" line in the new
      process's log, seed_count and seed_seq of STANDBY_STATE unchanged, the masters' snapshot_count
      unchanged), no hold (status hold 0, no STANDBY_HOLD, no HOLD_COPY line), the cursor continues from
      where it was (never below it, then above it), and at the end each copy equals its master's with
      every ACKed write present.
  U2  a second restart of this build (the clean close of the first one left its own records in the
      database) also continues: no snapshot, no hold, equal.

  Not claimed: a downgrade back to the previous release (docs/RUNBOOK.md: it needs a reset).

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyUpgrade

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

/-- The image tag of the previous release this suite and the rollback suites compare against:
    `FLARE_E2E_PREV_TAG`, default 0.1.0-rc82 (the release an rc83 user upgrades from). -/
initialize prevTag : String ← do
  return ((← IO.getEnv "FLARE_E2E_PREV_TAG").map String.trim).filter (· != "") |>.getD "0.1.0-rc82"

/-- "rc82" of "0.1.0-rc82", for test names and log lines. -/
def relOfTag (tag : String) : String := (tag.splitOn "-").getLast?.getD tag
def prevRel : String := relOfTag prevTag

/-- The previous release, as published (see publish-images.yaml). -/
def oldImage : String := s!"ghcr.io/gree/flare-node-rocksdb:{prevTag}"

private def uns : String := WalStandbyDial.cfg.«namespace»
private def ctx (test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := "wal-standby-upgrade", test := test }

/-- Why the old build is not there (set by the setup); every test then reports it as not set up. -/
initialize oldBuildMissing : IO.Ref (Option String) ← IO.mkRef none

/-- Per partition: (seed_count, seed_seq) of STANDBY_STATE and the follower's cursor, and the masters'
    snapshot_count for this standby, before the upgrade. -/
initialize before : IO.Ref (List (Nat × Nat × Nat × Nat × Nat)) ← IO.mkRef []
/-- U1 replaced the standby's image with this build (U2 restarts THIS build; without it U2 would see the old release's process). -/
initialize upgraded : IO.Ref Bool ← IO.mkRef false

private def setup : IO Unit := do
  oldBuildMissing.set none
  -- the released image must be pullable by the cluster; the standby pod is made from it
  try
    setupDialWith cfg (image? := some (oldImage, "IfNotPresent"))
  catch e =>
    let image ← kubectlGetJsonpath "pod" standbyPod uns "{.status.containerStatuses[0].state.waiting.reason}"
    let why := match image with
      | .ok o => o.trim
      | .error _ => ""
    if containsSubstr why "ImagePull" || containsSubstr why "ErrImage" then
      oldBuildMissing.set (some s!"the old build {oldImage} cannot be pulled ({why})")
    else
      throw e

private def notThere : IO (Option TestResult) := do
  match ← oldBuildMissing.get with
  | some why => return some (.fail (notSetUp why))
  | none => return none

private def podImage : IO String := do
  match ← kubectlGetJsonpath "pod" standbyPod uns "{.spec.containers[0].image}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def restartCountOf : IO Nat := do
  match ← kubectlGetJsonpath "pod" standbyPod uns "{.status.containerStatuses[0].restartCount}" with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

private def holdFileExists (p : Nat) : IO Bool := do
  match ← sx s!"[ -e /data/p{p}/STANDBY_HOLD ] && echo yes || echo no" with
  | .ok o => return containsSubstr o "yes"
  | .error _ => return false

private def stateNat (p : Nat) (key : String) : IO Nat :=
  return ((← stateField p key).bind (·.toNat?)).getD 0

private def seedLines (p : Nat) : IO Nat := logCount s!"partition {p}: seed from"

private def snapshotsOf (p : Nat) : IO Nat := do
  let sIp ← standbyIp
  match ← master p with
  | some (_, mIp) => return (← dialStat mIp sIp "snapshot_count").getD 0
  | none => return 0

private def pidNow : IO String := do
  match ← sx "cat /data/pid 2>/dev/null" with
  | .ok o => return o.trim
  | .error _ => return ""

/-- This process (not the one before the restart) is up and has written a status of every partition. -/
private def freshFollower (oldPid : String) : IO Bool := do
  let pid ← pidNow
  if pid == "" || pid == oldPid then return false
  match ← sx s!"kill -0 {pid} 2>/dev/null && echo up || echo down" with
  | .ok o =>
    if !containsSubstr o "up" then return false
    let mut ok := true
    for p in partitions do
      match ← sx s!"find /data/p{p}/STANDBY_STATUS -newer /data/pid 2>/dev/null | grep -c STANDBY_STATUS" with
      | .ok n => ok := ok && n.trim == "1"
      | .error _ => ok := false
    return ok
  | .error _ => return false

/-- The same follower restarted as a service restart: stop (SIGTERM), start. `none` = it did. -/
private def serviceRestart : IO (Option String) := do
  let oldPid ← pidNow
  if !(← stopStandby) then return some "the follower did not stop"
  startStandby
  let ok ← waitForCondition "the restarted follower is up and writes its status" 180 do
    startStandby
    freshFollower oldPid
  return if ok then none else some "the follower did not come up again"

/-- The package upgrade: the follower is stopped, the pod's image becomes the build under test (the
    container is recreated from it, /data stays), the follower is started with the same directory and conf. -/
private def upgradePackage (newImage : String) : IO (Option String) := do
  let oldPid ← pidNow
  let r0 ← restartCountOf
  if !(← stopStandby) then return some "the follower did not stop"
  match ← kubectl ["set", "image", s!"pod/{standbyPod}", "-n", uns, s!"standby={newImage}"] with
  | .error e => return some s!"the image could not be replaced: {e.take 300}"
  | .ok _ => pure ()
  let recreated ← waitForCondition "the standby container is recreated from the new image" 240 do
    return (← restartCountOf) > r0 && (← sx "echo up").toOption.isSome
  if !recreated then return some "the container was not recreated after the image change"
  let ok ← waitForCondition "the upgraded follower is up and writes its status" 240 do
    startStandby
    freshFollower oldPid
  return if ok then none else some "the upgraded follower did not come up"

private def u0 : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx "u0-prev-seed"
  let img ← podImage
  if img != oldImage then return .fail (notSetUp s!"the standby pod runs {img}, expected {oldImage}")
  c.event s!"standby image {img}; flared: {((← sx "flared --version 2>&1 | head -1").toOption.getD "?").trim}"
  if !(← waitFollowing s!"the {prevRel} standby seeded and following (both partitions)" 480) then
    return .fail s!"the {prevRel} standby is not following (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  let mut rows : List (Nat × Nat × Nat × Nat × Nat) := []
  for p in partitions do
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count is {← seedCount p}, expected 1"
    if (← seedLines p) < 1 then return .fail s!"partition {p}: no \"seed from\" line on the {prevRel} standby"
    if (← holdFileExists p) then return .fail s!"partition {p}: a hold on the {prevRel} standby before the upgrade"
    let snaps ← snapshotsOf p
    if snaps < 1 then return .fail (notSetUp s!"partition {p}: the master counts no snapshot for the standby")
    rows := rows ++ [(p, 1, ← stateNat p "seed_seq", 0, snaps)]
  before.set rows
  c.event s!"before the upgrade: {rows}"
  return .pass

private def u1 : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx "u1-upgrade-under-load"
  let rows ← before.get
  if rows.isEmpty then return .fail (notSetUp "U0 did not record the state before the upgrade")
  let (newImage, _) ← standbyImage WalStandbyDial.cfg
  if newImage == oldImage then return .fail (notSetUp "the new image is the old one")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "u1" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 25000
  -- the cursor just before the stop (the follower writes it into its status every 2 s)
  -- under a running load the cursor is never exactly at the masters' heads at one sample (the status is written every
  -- 2 s), so "caught up" is not a precondition here: the old follower must be following on both partitions, and the
  -- cursor recorded below is a lower bound that the upgraded process must pass (verifyEqual checks the catch-up at the end)
  if !(← waitFollowing s!"the {prevRel} standby following under load" 180) then
    discard <| c.stopLoad "u1" 2
    return .fail (notSetUp s!"the {prevRel} standby is not following under load (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})")
  let mut cursors : List (Nat × Nat) := []
  for p in partitions do
    cursors := cursors ++ [(p, (← statusNat p "cursor").getD 0)]
  c.event s!"cursors when the {prevRel} follower is stopped (at least): {cursors}"
  match ← upgradePackage newImage with
  | some why =>
    discard <| c.stopLoad "u1" 2
    return .fail why
  | none => pure ()
  upgraded.set true
  c.event s!"upgraded to {← podImage}; flared: {((← sx "flared --version 2>&1 | head -1").toOption.getD "?").trim}"
  let ok ← waitFollowing "the upgraded standby following (both partitions)" 180
  if !ok then
    discard <| c.stopLoad "u1" 2
    return .fail s!"the upgraded standby is not following within 180 s (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  IO.sleep 20000
  let some res ← c.stopLoad "u1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 800 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  for (p, seeds0, seq0, _, snaps0) in rows do
    if (← seedCount p) != seeds0 then return .fail s!"partition {p}: seed_count {← seedCount p} after the upgrade, was {seeds0}: a snapshot was taken"
    if (← stateNat p "seed_seq") != seq0 then return .fail s!"partition {p}: seed_seq changed from {seq0} to {← stateNat p "seed_seq"}: the copy was replaced"
    if (← seedLines p) != 0 then return .fail s!"partition {p}: the upgraded process logged \"seed from\" ({← seedLines p} line(s))"
    if (← snapshotsOf p) != snaps0 then return .fail s!"partition {p}: the master's snapshot_count for the standby moved from {snaps0} to {← snapshotsOf p}"
    if (← heldNow p) || (← holdFileExists p) then return .fail s!"partition {p}: the upgraded standby holds ({(← statusField p "hold_reason").getD "-"})"
  if (← logCount "HOLD_COPY") != 0 then return .fail "the upgraded process logged HOLD_COPY"
  c.event "the concurrent seed is not used by this upgrade: the upgraded process took no seed at all (no \"seed from\" line, seed_count and seed_seq unchanged), it continued from its cursor"
  -- continued, not restarted: the cursor moved on from where the old follower was (the load kept running)
  for (p, cur0) in cursors do
    let cur := (← statusNat p "cursor").getD 0
    c.event s!"partition {p}: seed_seq {← stateNat p "seed_seq"}, cursor {cur0} -> {cur}"
    if cur0 == 0 || cur <= cur0 then return .fail s!"partition {p}: the cursor did not continue from {cur0} (now {cur})"
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

private def u2 : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx "u2-second-restart"
  let rows ← before.get
  if rows.isEmpty then return .fail (notSetUp "U0 did not record the state before the upgrade")
  if !(← upgraded.get) then return .fail (notSetUp "U1 did not upgrade the standby to this build")
  let mut cursors : List (Nat × Nat) := []
  for p in partitions do
    cursors := cursors ++ [(p, (← statusNat p "cursor").getD 0)]
  if let some why ← serviceRestart then return .fail why
  if !(← waitFollowing "this build following again after its own restart" 180) then
    return .fail s!"not following after a restart of this build (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  for (p, seeds0, seq0, _, snaps0) in rows do
    if (← seedCount p) != seeds0 || (← stateNat p "seed_seq") != seq0 || (← seedLines p) != 0 then
      return .fail s!"partition {p}: a restart of this build took a snapshot (seed_count {← seedCount p}, \"seed from\" lines {← seedLines p})"
    if (← snapshotsOf p) != snaps0 then return .fail s!"partition {p}: the master's snapshot_count moved to {← snapshotsOf p}"
    if (← heldNow p) || (← holdFileExists p) then return .fail s!"partition {p}: held after a restart of this build"
  for (p, before0) in cursors do
    if let some now := ← statusNat p "cursor" then
      if now < before0 then return .fail s!"partition {p}: the cursor went back from {before0} to {now}"
  c.event s!"cursors before {cursors}"
  match ← verifyEqual c [] with
  | some why => return .fail why
  | none => return .pass

def suite : TestSuite := {
  name := "wal-standby-upgrade"
  setup := setup
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := s!"U0: the standby of the previous release ({prevRel}) seeds once and follows the masters of this build: seed_count 1, one \"seed from\" per partition, no hold", run := u0 },
    { name := "U1: under write load the standby is upgraded to this build (stop, package replaced, start, same data directory and conf): it follows within 180 s with no new snapshot and no hold, the cursor continues, the copies equal the masters' and every ACKed write is present", run := u1 },
    { name := "U2: a second restart of this build also continues: no snapshot, no hold, the cursor does not go back, the copies equal the masters'", run := u2 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyUpgrade

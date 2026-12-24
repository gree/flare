/-
  E2E/Tests/WalStandbyMixedSeed.lean — the concurrent seed across versions (issue flare-rebuild-wal-retention, PR 5 of
  docs/design-concurrent-seed.md; §9.2 C8 mixed versions and C9 counts, §8 the table of pairs).

  The previous release's images are pulled as the perf-compare legs pull a previous tag (they are not loaded into kind):
  `FLARE_E2E_SEED_PREV_TAG` (default 0.1.0-rc82; registry `FLARE_E2E_PERF_PREV_REGISTRY`, default ghcr.io/gree) names
  ghcr.io/gree/flare-node-rocksdb:<tag>. The pair is the one of wal-standby-dial (reverse dial, two partitions, the same
  standby pod and load writer); the transfer is NOT throttled here: an old master cannot keep the WAL of a long transfer
  by definition (§8), so what is shown is that every pair seeds and ends equal, and which path each pair took.

  Suite wal-standby-seed-old-master (the previous release's masters, this build's operator and standby):
    M1 (C8) the offer of the new standby is ignored: the seed completes SERIALLY (the log says `seed: master has no
        concurrent WAL`, no spool is ever reported), one new snapshot, no hold, the copies equal the masters' under load.
    M2 (C9) after the seed and the catch-up the standby holds exactly as many keys as the master reports (curr_items).
  Suite wal-standby-seed-old-standby (this build's masters, the previous release's standby):
    N1 (C8) no token: the master serves with the whole-serve pin and attaches no reader (seed_reader_attached_total and
        seed_attach_open do not move), the seed completes, nothing stays pinned, the copies equal the masters'.
    N2 (C9) the key counts are equal after the catch-up.

  The kind pods cannot be run from a kjob pod: the CI dispatch of these suites is the coder's (group wal-follow-seed-mixed).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyMixedSeed

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

/-- The previous release's flared image: `FLARE_E2E_SEED_PREV_TAG` (default 0.1.0-rc82) of the registry of the perf legs. -/
def previousImage : IO String := do
  let tag := ((← IO.getEnv "FLARE_E2E_SEED_PREV_TAG").map String.trim).filter (· != "") |>.getD "0.1.0-rc82"
  let reg := ((← IO.getEnv "FLARE_E2E_PERF_PREV_REGISTRY").map String.trim).filter (· != "") |>.getD "ghcr.io/gree"
  return s!"{reg}/flare-node-rocksdb:{tag}"

/-- The dial suite's cluster, on the previous release's flared (the CR carries no key of this release). -/
def oldMasterCfg (image : String) : ClusterConfig :=
  { WalStandbyDial.cfg with flaredImageOverride := some image }

private def ctx (suite test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := suite, test := test }

/-- The previous image must be pullable by the cluster; otherwise the suite is NOT SET UP, not failed. -/
private def pullProblem : IO (Option String) := do
  let w ← kubectlGetJsonpath "pod" standbyPod ns "{.status.containerStatuses[0].state.waiting.reason}"
  match w with
  | .ok o => if containsSubstr o "ImagePull" || containsSubstr o "ErrImage" then return some o.trim else return none
  | .error _ => return none

private def setupOldMaster : IO Unit := do
  let img ← previousImage
  IO.println s!"  masters on {img}"
  setupDialWith (oldMasterCfg img)

private def setupOldStandby : IO Unit := do
  let img ← previousImage
  IO.println s!"  standby on {img}"
  setupDialWith WalStandbyDial.cfg (image? := some (img, "IfNotPresent"))

private def ready : IO (Option String) := do
  if let some why ← pullProblem then return some (notSetUp s!"the previous release's image cannot be pulled ({why})")
  if !(← waitFollowing "the standby following" 300) then return some "the standby is not following"
  if !(← waitCaughtUp 180) then return some (notSetUp "the standby is not at the masters' positions")
  return none

private def startLoadOrFail (c : Ctx) (tag : String) : IO (Option String) := do
  match ← c.ensureLoadWriter with
  | .error e => return some (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad tag extHost 2 40) then return some (notSetUp "the write load did not start")
  return none

private def watched (run : IO TestResult) : IO TestResult := do
  let r ← run
  if let .fail why := r then dumpDialState why
  return r

/-- A new seed of partition 0 (the copy is reset on purpose) under write load, until the standby follows again:
    the highest `spool_bytes` seen (0 = no reader ever ran), the highest attach-pin age on the master, and the
    load's result. -/
private def seedUnderLoad (c : Ctx) (tag : String) (mIp : String) :
    IO (Except String (Nat × Nat × LoadResult)) := do
  if let some why ← startLoadOrFail c tag then return .error why
  let seed0 ← seedCount 0
  if !(← resetCopy 0 s!"e2e-mixed-{tag}" (force := true)) then
    discard <| c.stopLoad tag 2
    return .error "the copy could not be reset"
  let maxSpool ← IO.mkRef (0 : Nat)
  let maxPin ← IO.mkRef (0 : Nat)
  let done ← waitForCondition "the seed ends (following, one new snapshot)" 900 (pollMs := 500) do
    maxSpool.modify (max · ((← statusNat 0 "spool_bytes").getD 0))
    maxPin.modify (max · ((← statNat mIp "snapshot_serve_pin_seconds").getD 0))
    return (← following 0) && (← seedCount 0) == seed0 + 1
  let some res ← c.stopLoad tag 2 | return .error "the load's log could not be read"
  if !done then return .error s!"the seed did not finish (status {(← status 0).getD "none"})"
  return .ok (← maxSpool.get, ← maxPin.get, res)

/-- The standby's copy of partition 0 has as many keys as the master reports. -/
private def countsEqual (mIp : String) : IO (Option String) := do
  if !(← waitCaughtUp 180) then return some "the standby did not catch up"
  let some items := (← statNat mIp "curr_items") | return some (unobservable "the master's curr_items is not readable")
  let some copy ← standbyCopy 0 | return some (unobservable "the standby's copy could not be dumped")
  if copy.length != items then
    return some s!"the standby holds {copy.length} keys, the master reports curr_items {items}"
  return none

/-! ## old master × new standby -/

private def m1 : IO TestResult := do
  let c := ctx "wal-standby-seed-old-master" "m1-serial-seed"
  if let some why ← ready then return .fail why
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let serial0 ← logCount "seed: master has no concurrent WAL"
  let purged0 ← logCount "lsn_purged"
  match ← seedUnderLoad c "m1" mIp with
  | .error why => return .fail why
  | .ok (spool, _, res) =>
    c.event s!"spool peak {spool} bytes; {(ackedOf res).length} ACKed writes"
    if spool != 0 then return .fail "the standby reported a spool: a reader ran against a master without the capability"
    if (← logCount "seed: master has no concurrent WAL") <= serial0 then
      return .fail "the standby did not log `seed: master has no concurrent WAL`: the serial path was not taken"
    if (← logCount "lsn_purged") != purged0 then return .fail "the follower answered lsn_purged after the seed"
    if (← heldNow 0) || !(← following 0) then
      return .fail s!"the standby is held or not following ({(← statusField 0 "hold_reason").getD "-"})"
    match ← verifyEqual c (ackedOf res) with
    | some why => return .fail why
    | none => return .pass

private def m2 : IO TestResult := do
  if let some why ← ready then return .fail why
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  match ← countsEqual mIp with
  | some why => return .fail why
  | none => return .pass

/-! ## new master × old standby -/

private def n1 : IO TestResult := do
  let c := ctx "wal-standby-seed-old-standby" "n1-whole-serve-pin"
  if let some why ← ready then return .fail why
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let attached0 := (← statNat mIp "seed_reader_attached_total").getD 0
  match ← seedUnderLoad c "n1" mIp with
  | .error why => return .fail why
  | .ok (_, _, res) =>
    let attached1 := (← statNat mIp "seed_reader_attached_total").getD 0
    c.event s!"readers attached {attached0} -> {attached1}; {(ackedOf res).length} ACKed writes"
    if attached1 != attached0 then return .fail "a WAL reader attached for a standby that offered no token"
    if (← statNat mIp "seed_attach_open").getD 0 != 0 then return .fail "an attach registry entry is open for a serve without a token"
    if (← statNat mIp "snapshot_serve_pins_held").getD 1 != 0 then return .fail "the master still holds a serve pin after the seed"
    if (← heldNow 0) || !(← following 0) then return .fail "the standby is held or not following"
    match ← verifyEqual c (ackedOf res) with
    | some why => return .fail why
    | none => return .pass

private def n2 : IO TestResult := do
  if let some why ← ready then return .fail why
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  match ← countsEqual mIp with
  | some why => return .fail why
  | none => return .pass

def oldMasterSuite : TestSuite := {
  name := "wal-standby-seed-old-master"
  setup := setupOldMaster
  onFailure := onFailureDial
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster WalStandbyDial.cfg
  tests := [
    { name := "M1 (C8): the previous release's masters ignore the new standby's offer: the seed is serial (no spool, `seed: master has no concurrent WAL`), one new snapshot, no hold, the copies equal the masters' under load", run := watched m1 },
    { name := "M2 (C9): after the serial seed and the catch-up the standby holds as many keys as the master's curr_items", run := watched m2 }
  ]
}

def oldStandbySuite : TestSuite := {
  name := "wal-standby-seed-old-standby"
  setup := setupOldStandby
  onFailure := onFailureDial
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster WalStandbyDial.cfg
  tests := [
    { name := "N1 (C8): the previous release's standby offers no token: this build's master serves with the whole-serve pin and attaches no reader, nothing stays pinned, the seed completes and the copies equal the masters'", run := watched n1 },
    { name := "N2 (C9): after the seed and the catch-up the standby holds as many keys as the master's curr_items", run := watched n2 }
  ]
}

def suites : List TestSuite := [oldMasterSuite, oldStandbySuite]

end FlareOperator.E2E.Tests.WalStandbyMixedSeed

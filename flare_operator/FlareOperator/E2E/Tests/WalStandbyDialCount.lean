/-
  E2E/Tests/WalStandbyDialCount.lean — the receiver's key count when the masters keep NO durable counter
  (issue flare-rc82-rollback-compat; the suite name is kept so its CI group stays).

  Why this is not the "carried count" suite any more. The snapshot can carry the live-key count of its checkpoint
  only where the master keeps the durable counter. This release never arms that counter by itself (an operator of
  the previous release never does either, and a data directory the counter touched is not readable by the previous
  release's flared), so no pod of this suite reports `durable_count ready` and the snapshot carries no count. The
  earlier version of this suite REQUIRED every pod to report `durable_count ready` and could not be set up. The
  carried path is covered by unit tests (the snapshot's count and its confirmation by the checkpoint's counter);
  it is not reachable from the operator of this release, so no E2E check of it is kept here — it is not "passed
  silently": nothing in this suite claims it.

  What is checked instead: with the counter NOT armed, a receiver of a snapshot that carries no count scans every
  key and ends with the exact count.

  The cluster is the one of wal-standby-dial (same names, same standby pod, the helpers are shared); the suites
  run one after the other and each setup removes the namespace.

  C0  no flared pod reports `durable_count ready` (the precondition of this suite; otherwise it is NOT SET UP);
      the standby seeds both partitions: it logs the full key scan for each ("snapshot install scanned every
      key"), no "counts from the snapshot" line, and the counts it scanned equal the masters' curr_items.
  C1  data first (write load, then quiet), the user's reset of both partitions: each new snapshot is received
      with a full scan (delta of the scan lines >= 2, no carried-count line), the counts scanned equal the
      masters' curr_items, and the copies equal the masters' (dump compare).
  C2  the in-cluster receiver: a replica loses its volume (its PVC is deleted with the pod), is rebuilt from the
      master's snapshot (rocksdb_snapshot_bootstrap > 0; the WAL reconstruction is switched off by the test seam
      so the rebuild is a snapshot), its log has the full scan (the staging copy's exact-scan line after the
      "snapshot received" line: this receiver does not go through swap_in_snapshot) and no carried-count line,
      and its curr_items equals the master's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyDialCount

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Tests.WalStandbyDial
open FlareOperator.Kubectl

/-- the cluster of wal-standby-dial, the counter NOT armed; the reconstruction test seam makes an empty replica's
    rebuild a snapshot (the in-cluster receiver) -/
def armedCfg : ClusterConfig :=
  { cfg with flaredEnv := cfg.flaredEnv ++ [("FLARE_TEST_DISABLE_WAL_RECONSTRUCTION", "1")] }

private def suiteName : String := "wal-standby-dial-count"

private def ctx (test : String) : Ctx := { cfg := armedCfg, suite := suiteName, test := test }

/-- the receiver's log lines (the markers are the ones of src/lib/storage_rocksdb.cc, swap_in_snapshot) -/
private def carriedMark : String := "curr_items: counts from the snapshot"
private def scanMark : String := "curr_items: snapshot install scanned every key"
private def scanFailedMark : String := "snapshot install: the exact key scan failed"

private def countOf (lines : List String) (needle : String) : Nat :=
  (lines.filter (containsSubstr · needle)).length

private def sorted (xs : List Nat) : List Nat := (xs.toArray.qsort (· < ·)).toList

private def watched (run : IO TestResult) : IO TestResult := do
  let r ← run
  if let .fail why := r then dumpDialState why
  return r

/-- no flared pod keeps the durable counter (this release never arms it); anything else is NOT SET UP -/
private def requireUnarmed : IO (Option String) := do
  let st ← durableCountStates armedCfg
  if st.length != armedCfg.partitions * armedCfg.replicas then
    return some (notSetUp s!"not every flared pod answered stats: {st}")
  if st.any (fun (_, v) => v == some "ready") then
    return some (notSetUp s!"a pod keeps the durable counter (this release must not arm it): durable_count of the pods {st}")
  return none

/-- the masters' curr_items, sorted -/
private def masterItems : IO (Option (List Nat)) := do
  let mut acc := []
  for p in partitions do
    let some (_, mIp) ← master p | return none
    let some n ← statNat mIp "curr_items" | return none
    acc := acc ++ [n]
  return some (sorted acc)

/-- the live-key numbers of the "snapshot install scanned every key: N live key(s)" lines, after the first `skip` of them -/
private def scannedValues (lines : List String) (skip : Nat) : List Nat :=
  ((lines.filter (containsSubstr · scanMark)).drop skip).filterMap fun l =>
    match l.splitOn "scanned every key: " with
    | [_, rest] => (rest.takeWhile Char.isDigit).toNat?
    | _ => none

/-- the in-cluster receiver installs the snapshot as a staging copy (handler_reconstruction, _staged_rebuild), not
    through swap_in_snapshot: its full scan is the "curr_items seeded by an exact scan: N live key(s)" line of the
    staging open, the first such line after the last "snapshot received into" line (the lines before it are the
    open of the empty volume) -/
private def receivedMark : String := "snapshot received into ["
private def stagedScanMark : String := "curr_items seeded by an exact scan: "

private def stagedScanValue (lines : List String) : Option Nat :=
  let after := (lines.reverse.takeWhile (fun l => !containsSubstr l receivedMark)).reverse
  if after.length == lines.length then none else
  (after.find? (containsSubstr · stagedScanMark)).bind fun l =>
    match l.splitOn stagedScanMark with
    | [_, rest] => (rest.takeWhile Char.isDigit).toNat?
    | _ => none

/-- every new snapshot install scanned (no count was carried), and the scanned counts equal the masters' curr_items -/
private def checkScanned (c : Ctx) (lines : List String) (carried0 scan0 failed0 : Nat) : IO (Option String) := do
  if countOf lines carriedMark != carried0 then
    return some s!"a count was taken from the snapshot ({countOf lines carriedMark - carried0} time(s)) although no master keeps the durable counter"
  if countOf lines scanMark < scan0 + partitions.length then
    return some s!"the standby received {partitions.length} snapshot(s) that carry no count, yet scanned every key {countOf lines scanMark - scan0} time(s)"
  if countOf lines scanFailedMark != failed0 then return some "a snapshot install's key scan failed"
  let some items ← masterItems | return some (unobservable "a master's curr_items could not be read")
  let scanned := sorted (scannedValues lines scan0)
  c.event s!"counts scanned at the installs {scanned}; the masters' curr_items {items}"
  if scanned != items then
    return some s!"the counts the standby scanned {scanned} differ from the masters' curr_items {items}"
  return none

private def c0 : IO TestResult := do
  let c := ctx "c0-unarmed-seed-scans"
  if let some why ← requireUnarmed then return .fail why
  if !(← waitFollowing "the standby seeded and following (both partitions)" 420) then
    return .fail s!"the standby is not following (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  for p in partitions do
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count is {← seedCount p}, expected 1 after the first seed"
  let lines ← standbyLines
  match ← checkScanned c lines 0 0 0 with
  | some why => return .fail why
  | none => return .pass

private def c1 : IO TestResult := do
  let c := ctx "c1-reset-with-data-scans"
  if let some why ← requireUnarmed then return .fail why
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "c1" extHost 2 20) then return .fail (notSetUp "the write load did not start")
  IO.sleep 20000
  let some res ← c.stopLoad "c1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 300 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  if !(← waitCaughtUp 420) then return .fail (notSetUp "the standby is not at the masters' positions")
  -- quiet from here on: the masters' counts are the counts at the checkpoints of the new snapshots
  IO.sleep 5000
  let lines0 ← standbyLines
  let carried0 := countOf lines0 carriedMark
  let scan0 := countOf lines0 scanMark
  let failed0 := countOf lines0 scanFailedMark
  let seeds0 ← partitions.mapM seedCount
  for p in partitions do
    if !(← resetCopy p "e2e-count-carried" (force := true)) then return .fail s!"the reset of partition {p} failed"
  let reseeded ← waitForCondition "both partitions took a new snapshot" 420 do
    let mut ok := true
    for (p, s0) in partitions.zip seeds0 do
      ok := ok && (← seedCount p) > s0
    return ok && (← allFollowing)
  if !reseeded then return .fail s!"the standby did not take a new snapshot of both partitions (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  match ← checkScanned c (← standbyLines) carried0 scan0 failed0 with
  | some why => return .fail why
  | none => pure ()
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

private def pvcOf (pod : String) : IO String := do
  match ← kubectlGetJsonpath "pod" pod ns "{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def pvcUid (pvc : String) : IO String := do
  match ← kubectlGetJsonpath "pvc" pvc ns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def c2 : IO TestResult := do
  let c := ctx "c2-in-cluster-rebuild-scans"
  if let some why ← requireUnarmed then return .fail why
  let some (some mPod, slaves) ← c.roles | return .fail (notSetUp "the operator's map has no master of partition 0")
  let some sPod := slaves.head? | return .fail (notSetUp "partition 0 has no replica")
  let some mIp ← getPodIp mPod ns | return .fail (notSetUp "no IP for the master")
  let mItems := (← statNat mIp "curr_items").getD 0
  if mItems == 0 then return .fail (notSetUp "the master holds no data: the rebuilt copy would have nothing to count")
  let uid0 ← podUid sPod
  let pvc ← pvcOf sPod
  if pvc == "" then return .fail (notSetUp s!"the PVC of {sPod} is unknown")
  let pvcUid0 ← pvcUid pvc
  c.event s!"the replica {sPod} loses its volume {pvc} (the master {mPod} keeps {mItems} keys)"
  discard <| kubectl ["delete", "pvc", pvc, "-n", ns, "--wait=false"]
  discard <| kubectl ["delete", "pod", sPod, "-n", ns, "--wait=false"]
  let replaced ← waitForCondition s!"{sPod} is replaced and Ready on a new volume" 600 do
    let u ← podUid sPod
    return u != "" && u != uid0 && (← podReady sPod) && (← pvcUid pvc) != "" && (← pvcUid pvc) != pvcUid0
  if !replaced then return .fail (notSetUp s!"the replica {sPod} was not replaced on a new volume")
  let rebuilt ← waitForCondition s!"{sPod} is rebuilt from a snapshot and holds the master's keys" 900 do
    match ← getPodIp sPod ns, ← getPodIp mPod ns with
    | some sIp, some mIp2 =>
      return (← statNat sIp "rocksdb_snapshot_bootstrap").getD 0 > 0
        && (← statNat sIp "curr_items") == (← statNat mIp2 "curr_items") && (← statNat sIp "curr_items") != some 0
    | _, _ => return false
  let some sIp ← getPodIp sPod ns | return .fail (unobservable s!"no IP for {sPod}")
  if !rebuilt then
    if (← statNat sIp "rocksdb_snapshot_bootstrap").getD 0 == 0 then
      return .fail (notSetUp s!"{sPod} was not rebuilt from a snapshot (rocksdb_snapshot_bootstrap 0): the in-cluster receiver was not exercised")
    return .fail s!"{sPod} did not reach the master's key count (replica {(← statNat sIp "curr_items").getD 0}, master {(← statNat mIp "curr_items").getD 0})"
  discard <| waitClusterSettled armedCfg
  let lines := (← kubectlLogs sPod ns 200000).splitOn "\n"
  let taken := scannedValues lines 0 ++ (stagedScanValue lines).toList
  c.event s!"{sPod}: counts scanned at the install {taken}; carried-count lines {countOf lines carriedMark}; master curr_items {(← statNat mIp "curr_items").getD 0}"
  if taken.isEmpty then
    return .fail s!"{sPod} was rebuilt from a snapshot that carries no count, yet its log has no full-scan line"
  if countOf lines carriedMark != 0 then return .fail s!"{sPod} took a count from the snapshot although the master keeps no durable counter"
  if countOf lines scanFailedMark != 0 then return .fail s!"the snapshot install's key scan failed on {sPod}"
  if taken.getLast? != some mItems then
    return .fail s!"{sPod} scanned the count {taken} at the install, the master's curr_items was {mItems}"
  if (← statNat sIp "curr_items") != (← statNat mIp "curr_items") then
    return .fail s!"curr_items of {sPod} ({(← statNat sIp "curr_items").getD 0}) differs from the master's ({(← statNat mIp "curr_items").getD 0})"
  return .pass

def setup : IO Unit := do
  setupDialWith armedCfg do
    -- the standby is still held: its first seed meets masters that keep no counter
    discard <| waitClusterSettled armedCfg

def suite : TestSuite := {
  name := suiteName
  setup := setup
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := "C0: masters that keep no durable counter (none durable_count ready): the standby's first seed scans every key, takes no count from the snapshot, and the scanned counts equal the masters' curr_items", run := watched c0 },
    { name := "C1: with data, the user's reset of both partitions: each new snapshot is received with a full scan (no carried count), the scanned counts equal the masters' curr_items, and the copies equal the masters'", run := watched c1 },
    { name := "C2: an in-cluster replica that lost its volume is rebuilt from the master's snapshot with a full scan (no carried count): curr_items equals the master's", run := watched c2 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyDialCount

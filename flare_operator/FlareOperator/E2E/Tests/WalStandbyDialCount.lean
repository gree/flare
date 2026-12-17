/-
  E2E/Tests/WalStandbyDialCount.lean — the count carried with the snapshot, on masters that KEEP the durable
  counter (issue flare-seed-skip-count-scan).

  The snapshot carries the live-key count of its checkpoint, and a receiver uses it (no full key scan) only when
  the checkpoint's own durable counter confirms it. Where the master keeps no counter the snapshot carries none
  and the receiver scans as before; the other suites' conditional checks cover that fallback. A kind cluster
  never arms the counter by itself, so those checks alone never reach the carried path: this suite exists to
  REQUIRE it, for both receivers.

  How the masters are armed. The counter is opt-in. `armedCfg` sets `countArmed`: `deployCluster` resolves the
  digest of the loaded flared image from the kind nodes, runs the StatefulSet from that digest reference and puts
  `spec.countGate` (digest table with count_cap 2, rollback image, the external standby as an inventoried
  consumer, inventory accepted) into the CR, as an operator does. The operator's gate then opens, it arms every
  pod (replicas first, a master when the rest of its partition is ready) and the rolling restarts each pod once to
  build its counter. The setup waits until EVERY flared pod reports `durable_count ready`, before the standby is
  released; if that does not happen the suite is NOT SET UP and fails (it never passes as "not applicable").

  The cluster is the one of wal-standby-dial (same names, same standby pod, the helpers are shared); the suites
  run one after the other and each setup removes the namespace.

  C0  every flared pod and both masters report durable_count ready; the standby, which was released only after
      that, seeds both partitions: it logs "counts from the snapshot" for each, no full-scan line, no rejected
      count, and the counts it took equal the masters' curr_items.
  C1  data first (write load, then quiet), the user's reset of both partitions: each new snapshot is received with
      the carried count (delta of the "counts from the snapshot" lines >= 2, 0 full-scan lines, 0 rejected
      counts), the counts taken equal the masters' curr_items, and the copies equal the masters' (dump compare).
  C2  the in-cluster receiver: a replica loses its volume (its PVC is deleted with the pod), is rebuilt from the
      master's snapshot (rocksdb_snapshot_bootstrap > 0; the WAL reconstruction is switched off by the test seam
      so the rebuild is a snapshot) and its log has "counts from the snapshot" and no full-scan line, and its
      curr_items equals the master's, which keeps the counter (durable_count ready).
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

/-- the cluster of wal-standby-dial with the counter armed; the reconstruction test seam makes an empty replica's
    rebuild a snapshot (the in-cluster receiver of the carried count) -/
def armedCfg : ClusterConfig :=
  { cfg with countArmed := true,
             flaredEnv := cfg.flaredEnv ++ [("FLARE_TEST_DISABLE_WAL_RECONSTRUCTION", "1")] }

private def suiteName : String := "wal-standby-dial-count"

private def ctx (test : String) : Ctx := { cfg := armedCfg, suite := suiteName, test := test }

/-- the receiver's log lines (the markers are the ones of src/lib/storage_rocksdb.cc, swap_in_snapshot) -/
private def carriedMark : String := "curr_items: counts from the snapshot"
private def scanMark : String := "curr_items: snapshot install scanned every key"
private def rejectedMark : String := "is not confirmed by the checkpoint's own counter"
private def scanFailedMark : String := "snapshot install: the exact key scan failed"

private def countOf (lines : List String) (needle : String) : Nat :=
  (lines.filter (containsSubstr · needle)).length

/-- the live-key numbers of the "counts from the snapshot: N live key(s)" lines, after the first `skip` of them -/
private def carriedValues (lines : List String) (skip : Nat) : List Nat :=
  ((lines.filter (containsSubstr · carriedMark)).drop skip).filterMap fun l =>
    match l.splitOn "counts from the snapshot: " with
    | [_, rest] => (rest.takeWhile Char.isDigit).toNat?
    | _ => none

private def sorted (xs : List Nat) : List Nat := (xs.toArray.qsort (· < ·)).toList

private def watched (run : IO TestResult) : IO TestResult := do
  let r ← run
  if let .fail why := r then dumpDialState why
  return r

/-- every flared pod and both masters keep the durable counter; anything else is NOT SET UP -/
private def requireArmed : IO (Option String) := do
  let st ← durableCountStates armedCfg
  if st.length != armedCfg.partitions * armedCfg.replicas || !st.all (fun (_, v) => v == some "ready") then
    return some (notSetUp s!"the masters do not all keep the durable counter: durable_count of the pods {st}")
  for p in partitions do
    let some (mPod, mIp) ← master p | return some (notSetUp s!"no master of partition {p}")
    if (← statStr mIp "durable_count") != some "ready" then
      return some (notSetUp s!"the master {mPod} of partition {p} does not report durable_count ready")
  return none

/-- the masters' curr_items, sorted -/
private def masterItems : IO (Option (List Nat)) := do
  let mut acc := []
  for p in partitions do
    let some (_, mIp) ← master p | return none
    let some n ← statNat mIp "curr_items" | return none
    acc := acc ++ [n]
  return some (sorted acc)

/-- the counts of the new carried lines equal the masters' curr_items, and nothing was scanned or rejected -/
private def checkCarried (c : Ctx) (lines : List String) (carried0 scan0 rejected0 failed0 : Nat) : IO (Option String) := do
  let carried := countOf lines carriedMark
  if carried < carried0 + partitions.length then
    return some s!"the standby received {partitions.length} snapshot(s) from masters that keep the durable counter, yet took the counts from the snapshot {carried - carried0} time(s): it scanned"
  if countOf lines scanMark != scan0 then
    return some s!"the standby scanned every key at a snapshot install ({countOf lines scanMark - scan0} full-scan line(s)) although the masters keep the durable counter"
  if countOf lines rejectedMark != rejected0 then
    return some s!"the count carried with the snapshot was not confirmed by the checkpoint's own counter ({countOf lines rejectedMark - rejected0} time(s)), so the standby scanned"
  if countOf lines scanFailedMark != failed0 then return some "a snapshot install's key scan failed"
  let some items ← masterItems | return some (unobservable "a master's curr_items could not be read")
  let taken := sorted (carriedValues lines carried0)
  c.event s!"counts taken from the snapshots {taken}; the masters' curr_items {items}"
  if taken != items then
    return some s!"the counts the standby took from the snapshots {taken} differ from the masters' curr_items {items}"
  return none

private def c0 : IO TestResult := do
  let c := ctx "c0-armed-seed-carries-the-count"
  if let some why ← requireArmed then return .fail why
  if !(← waitFollowing "the standby seeded and following (both partitions)" 420) then
    return .fail s!"the standby is not following (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  for p in partitions do
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count is {← seedCount p}, expected 1 after the first seed"
  let lines ← standbyLines
  match ← checkCarried c lines 0 0 0 0 with
  | some why => return .fail why
  | none => return .pass

private def c1 : IO TestResult := do
  let c := ctx "c1-reset-with-data-carries-the-count"
  if let some why ← requireArmed then return .fail why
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
  let rejected0 := countOf lines0 rejectedMark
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
  match ← checkCarried c (← standbyLines) carried0 scan0 rejected0 failed0 with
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
  let c := ctx "c2-in-cluster-rebuild-carries-the-count"
  if let some why ← requireArmed then return .fail why
  let some (some mPod, slaves) ← c.roles | return .fail (notSetUp "the operator's map has no master of partition 0")
  let some sPod := slaves.head? | return .fail (notSetUp "partition 0 has no replica")
  let some mIp ← getPodIp mPod ns | return .fail (notSetUp "no IP for the master")
  if (← statStr mIp "durable_count") != some "ready" then
    return .fail (notSetUp s!"the master {mPod} does not report durable_count ready")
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
  let taken := carriedValues lines 0
  c.event s!"{sPod}: counts from the snapshot {taken}; full-scan lines {countOf lines scanMark}; rejected {countOf lines rejectedMark}; master curr_items {(← statNat mIp "curr_items").getD 0}"
  if taken.isEmpty then
    return .fail s!"{sPod} was rebuilt from a snapshot of a master that keeps the durable counter, yet it did not take the counts from the snapshot: it scanned every key"
  if countOf lines scanMark != 0 then return .fail s!"{sPod} scanned every key at the snapshot install although the master keeps the durable counter"
  if countOf lines rejectedMark != 0 then return .fail s!"the count carried with the snapshot was not confirmed by the checkpoint's own counter on {sPod}"
  if countOf lines scanFailedMark != 0 then return .fail s!"the snapshot install's key scan failed on {sPod}"
  if taken.getLast? != some mItems then
    return .fail s!"{sPod} took the count {taken} from the snapshot, the master's curr_items was {mItems}"
  if (← statNat sIp "curr_items") != (← statNat mIp "curr_items") then
    return .fail s!"curr_items of {sPod} ({(← statNat sIp "curr_items").getD 0}) differs from the master's ({(← statNat mIp "curr_items").getD 0})"
  return .pass

def setup : IO Unit := do
  setupDialWith armedCfg do
    -- the standby is still held: its first seed already meets masters that keep the counter
    if !(← waitDurableCountReady armedCfg 2400) then
      let st ← durableCountStates armedCfg
      dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
      throw (IO.userError (notSetUp s!"the pods did not all reach durable_count ready: {st}"))
    discard <| waitClusterSettled armedCfg

def suite : TestSuite := {
  name := suiteName
  setup := setup
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := "C0: masters that keep the durable counter (every pod durable_count ready, required): the standby's first seed takes the counts from the snapshot, no full scan, counts equal the masters' curr_items", run := watched c0 },
    { name := "C1: with data, the user's reset of both partitions: each new snapshot's count is used (no scan, none rejected), equals the master's curr_items, and the copies equal the masters'", run := watched c1 },
    { name := "C2: an in-cluster replica that lost its volume is rebuilt from the master's snapshot with the carried count: counts-from-the-snapshot logged, no full scan, curr_items equals the master's", run := watched c2 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyDialCount

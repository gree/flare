/-
  E2E/Tests/WalStandbySeedSpace.lean — the external standby's seed from masters that have no room for a concurrent seed
  (issue flare-standby-seed-space; docs/design-concurrent-seed.md §4.2).

  The pair is the one of wal-standby-dial (reverse dial, two partitions, the same standby pod), with the masters' data on a
  tmpfs of 384 Mi and rocksdb-rebuild-reserve-bytes of 288 Mi. About 80 MB of incompressible values per partition are
  written before the standby is released. A concurrent seed is then refused on every master, before the checkpoint:
  free (at most 384 Mi - the copy) < floor (288 Mi) + estimate (the copy), which holds for any copy above 48 MiB.
  The classic serial seed (a request without a seed token) is not admitted on space, so the standby must complete with it.

  S1  both masters refuse the offer ("snapshot serve refused (busy, space)"), the standby gives the concurrent seed up,
      offers no token on the next attempt, is seeded and follows; each partition's copy has the master's number of items,
      and the status counts seed_aborted source_no_space.
      (Without the fix the standby offers a token on every attempt and never follows.)

  A suite of its own: the tmpfs and the reserve would refuse every concurrent seed that wal-standby-seed tests.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbySeedSpace

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

private def reserveBytes : Nat := 288 * 1024 * 1024

/-- The dial suite's cluster (its name and namespace: the standby pod's helpers use them), with the data on a small tmpfs
    and a reserve that leaves no room for a concurrent seed once the data is written. -/
def spaceCfg : ClusterConfig :=
  { WalStandbyDial.cfg with
    replicas := 2,
    usePvc := false, useTmpfs := true, tmpfsSize := "384Mi",
    -- the tmpfs is charged to the pod's memory
    flaredMemoryLimit := "768Mi", flaredMemoryRequest := "256Mi",
    drainSeconds := 0, operatorEnv := [], nodeGuard := false, flaredEnv := [],
    rebuildReserveBytes := some reserveBytes,
    extraFlaredConf :=
      "rocksdb-write-buffer-size-mb = 4\nrocksdb-wal-ttl-seconds = 60\nrocksdb-wal-size-limit-mb = 16\nrocksdb-block-cache-size-mb = 16",
    crRocksdbExtra := "    writeBufferSizeMb: 4\n    walTtlSeconds: 60\n    walSizeLimitMb: 16\n    blockCacheSizeMb: 16" }

private def keys : Nat := 3200
private def valueBytes : Nat := 50000

private def ctx (test : String) : Ctx := { cfg := spaceCfg, suite := "wal-standby-seed-space", test := test }

/-- Keys `start` .. `start + count - 1` with one incompressible value of `valueBytes` (RocksDB compresses per block, so a
    repeated random value keeps its size), through the cluster's entry point. The STORED count. -/
private def writeChunk (start count : Nat) : IO Nat := do
  let raw := valueBytes * 3 / 4
  let cmd := s!"v=$(head -c {raw} /dev/urandom | base64 | tr -d '\\n'); len=$(printf %s \"$v\" | wc -c); (awk -v s={start} -v m={count} -v v=\"$v\" -v n=\"$len\" 'BEGIN\{for(i=s;i<s+m;i++) printf \"set space_%d 0 0 %d\\r\\n%s\\r\\n\", i, n, v; printf \"quit\\r\\n\"}'; sleep 1) | nc -w 10 {extHost} {port} | grep -c STORED"
  match ← execInDebugPod debugPod ns cmd with
  | .ok o => return o.trim.toNat?.getD 0
  | .error e =>
    IO.eprintln s!"# the write of the keys from {start} failed: {e.take 200}"
    return 0

/-- The data, written before the standby is released, so that its first seed already meets it. -/
private def preload : IO Unit := do
  let chunk := 100
  let mut stored := 0
  let mut start := 0
  while start < keys do
    let count := min chunk (keys - start)
    let mut n ← writeChunk start count
    -- a set is idempotent: a chunk cut short is written once more
    if n < count then n ← writeChunk start count
    stored := stored + n
    start := start + count
  IO.println s!"# preload: {stored} of {keys} keys of {valueBytes} bytes stored"
  if stored < keys then
    throw (IO.userError s!"the preload stored only {stored} of {keys} keys")

private def setup : IO Unit := setupDialWith spaceCfg (beforeRelease := preload)

/-- The status line's `seed_aborted=reason:n,...` of partition `p`, for one reason. -/
private def abortedOf (p : Nat) (reason : String) : IO Nat := do
  let some v ← statusField p "seed_aborted" | return 0
  let hit := (v.splitOn ",").findSome? fun item =>
    match item.splitOn ":" with
    | [r, n] => if r == reason then n.toNat? else none
    | _ => none
  return hit.getD 0

/-- The master's lines that refuse a serve for space. -/
private def refusals (mPod : String) : IO (List String) := do
  return ((← kubectlLogs mPod ns 200000).splitOn "\n").filter (containsSubstr · "snapshot serve refused (busy, space)")

/-- The number of items in the standby's database of partition `p` (the follower must be stopped). -/
private def standbyItems (p : Nat) : IO (Option Nat) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", ns, "--", "sh", "-c",
      s!"flared --dump-checkpoint /data/p{p}/flare.rocksdb > /data/dump.p{p} 2>/dev/null && tail -n 1 /data/dump.p{p} | grep -q '^END' && \{ grep -c '^VALUE ' /data/dump.p{p}; rm -f /data/dump.p{p}; }"] with
  | .ok o => return o.trim.toNat?
  | .error _ => return none

private def s1 : IO TestResult := do
  let c := ctx "s1-no-room"
  let mut masters : List (Nat × String × String) := []
  for p in partitions do
    let some (mPod, mIp) ← master p | return .fail (notSetUp s!"the master of partition {p} is not known")
    masters := masters ++ [(p, mPod, mIp)]
  let followed ← waitFollowing "the standby seeded and following" 900
  -- what the masters refused, first: it says whether the precondition held, however the seed ended
  let mut refused : List (Nat × Nat) := []
  for (p, mPod, _) in masters do
    let ls ← refusals mPod
    refused := refused ++ [(p, ls.length)]
    c.event s!"partition {p}: master {mPod} refused {ls.length} serve(s) for space; first: {(ls.head?.getD "-").trim}"
    if ls.isEmpty then
      return .fail (notSetUp s!"the master of partition {p} never refused a serve for space: the concurrent seed fitted")
    if !(ls.any (containsSubstr · "before the checkpoint")) then
      return .fail s!"the master of partition {p} refused only after the checkpoint, not on the estimate"
  if !followed then
    return .fail s!"the standby did not follow after the masters' refusals {refused} (status p0: {(← status 0).getD "none"}; p1: {(← status 1).getD "none"})"
  let lines ← standbyLines
  for p in partitions do
    let some given := findFrom lines s!"partition {p}: the concurrent seed is given up: the source has no room" 0
      | return .fail s!"partition {p}: the standby did not log that the concurrent seed is given up for lack of room"
    let serial := findFrom lines s!"partition {p}: seed: the source had no room for a concurrent seed (busy space" (given + 1)
    let some at_ := serial | return .fail s!"partition {p}: no next attempt without a seed token was logged after the refusal"
    if !(containsSubstr (lines.getD at_ "") "no seed token, the classic serial seed") then
      return .fail s!"partition {p}: the next attempt is not the classic serial seed: {lines.getD at_ ""}"
    let n ← abortedOf p "source_no_space"
    c.event s!"partition {p}: seed_aborted source_no_space {n}; status {(← status p).getD "none"}"
    if n < 1 then return .fail s!"partition {p}: the status does not count seed_aborted source_no_space"
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count {← seedCount p}, expected 1"
    if (← heldNow p) then return .fail s!"partition {p}: the standby is held ({(← statusField p "hold_reason").getD "-"})"
  if !(← waitCaughtUp 300) then
    return .fail s!"the standby did not reach the masters' positions (status p0: {(← status 0).getD "none"}; p1: {(← status 1).getD "none"})"
  if !(← stopStandby) then return .fail "the follower did not stop"
  let mut total := 0
  let mut bad : Option String := none
  for (p, _, mIp) in masters do
    let mine ← standbyItems p
    let theirs ← statNat mIp "curr_items"
    c.event s!"partition {p}: items master {theirs}, standby {mine}"
    match theirs, mine with
    | some m, some s =>
      total := total + m
      if m != s then bad := some s!"partition {p}: the standby has {s} items, the master {m}"
    | _, _ => bad := some (unobservable s!"the item counts of partition {p} could not be read")
  startStandby
  if let some why := bad then return .fail why
  if total != keys then return .fail s!"the masters hold {total} items, {keys} were written"
  return .pass

def suite : TestSuite := {
  name := "wal-standby-seed-space"
  setup := setup
  onFailure := onFailureDial
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster spaceCfg
  tests := [
    { name := "S1: masters on a small tmpfs with no room for a concurrent seed refuse it on the estimate; the standby offers no token on the next attempt, is seeded by the classic serial seed and follows with the masters' item counts; seed_aborted source_no_space is counted", run := s1 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbySeedSpace

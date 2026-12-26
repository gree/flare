/-
  E2E/Tests/WalStandbyConcurrentSeed.lean — the external standby receives the snapshot and the WAL at the same time
  (issue flare-rebuild-wal-retention, PR 3 of docs/design-concurrent-seed.md; §9.2 C1, C3, C4, C5, C6, C7).

  The pair is the one of wal-standby-dial (reverse dial, two partitions, the same standby pod and load writer), with the
  time ratios of the production failure kept at kind scale (§9.2): the masters' WAL is kept for 60 s and 64 MB
  (rocksdb-wal-ttl-seconds, rocksdb-wal-size-limit-mb), and a seed is made to last several times that by the standby's own
  snapshot_bwlimit_kbps (read at start, as T7/T13 of wal-standby-dial do), under a write load.

  Seams (inert unless the variable is set; flared of the standby pod, see WalStandbyDial.standbyScript):
    FLARE_TEST_SEED_SPOOL_SLOW_FILE=/data/seed-slow            the number of ms each spool segment write waits (a stopped reader)
    FLARE_TEST_SEED_REPLAY_BARRIER_FILE=/data/seed-replay-barrier   the replay waits while the file exists

  C1  a transfer ≥ 3 × the WAL TTL under load: the seed completes and the standby follows with no lsn_purged, one new
      snapshot and no hold; the spool held WAL during the transfer; the master's attach pin is far shorter than the transfer
      and nothing is pinned afterwards. (On the code before this change the TTL passes during the serve, the pin is lifted
      at its end and the follower's first request answers lsn_purged -> HOLD: the 12/17 failure.)
  C3  during an external seed an in-cluster rebuild (a replica of the same partition on an empty volume) is served by the
      same master concurrently: the replica is Ready again while the external seed is still transferring, and the master
      never answered the in-cluster class busy.
  C4  a reader that stops for longer than the TTL: the seed ends at once with seed_wal_lost, WHILE the transfer runs (not
      after the commit); the live copy, its cursor and its seed_seq are untouched; with the stall lifted the retry completes.
  C5  the receiver restarts in the middle of the transfer (a later seed): the staging directory and the spool are removed,
      the live copy is as it was, the next attempt takes a new checkpoint and completes.
  C6  the receiver restarts during the replay: STANDBY_STATE still names the spool, the restarted process resumes from it
      (no new snapshot, no hold) and the copy equals the master's; no ACKed write is missing.
  C7  a master switch during the seed, planned (graceful handover) and unplanned (the pod is killed): the seed aborts, nothing
      is committed from it, and the standby seeds again from the new master and ends equal to it.

  C2  (in-cluster rebuild, PR 4) a replica that lost its volume is rebuilt from the master under a write load with the
      reader: the master saw an attached reader (and no attach timeout), the replica's log shows the spool replayed
      past the checkpoint before it caught up, the rebuild is DONE, the replica equals its master and no ACKed write is
      missing; the master's pin ended at the attach (nothing held afterwards).

  Not covered here: C2 for the pull standby, C8 (mixed versions) and C9 (counts), PR 5. The first-seed
  variant of C5 is the existing first-seed restart rule (docs/WAL_STANDBY_FOLLOW.md §4.1).

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyConcurrentSeed

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

/-- The dial suite's cluster with the production time ratios at kind scale: WAL kept 60 s / 64 MB. -/
def seedCfg : ClusterConfig :=
  { WalStandbyDial.cfg with
    -- the in-cluster rebuild waits this long before its first replay round (C2): the WAL of the transfer and of the
    -- scan then sits in the spool, so the replay has something to do
    flaredEnv := WalStandbyDial.cfg.flaredEnv ++ [("FLARE_TEST_REBUILD_SEED_REPLAY_HOLD_MS", "20000")],
    extraFlaredConf :=
      "rocksdb-write-buffer-size-mb = 4\nrocksdb-wal-ttl-seconds = 60\nrocksdb-wal-size-limit-mb = 64\nrocksdb-block-cache-size-mb = 64",
    crRocksdbExtra := "    writeBufferSizeMb: 4\n    walTtlSeconds: 60\n    walSizeLimitMb: 64\n    blockCacheSizeMb: 64" }

/-- The WAL TTL of the masters above, in seconds. -/
private def walTtlS : Nat := 60

private def ctx (test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := "wal-standby-seed", test := test }

/-- Store `n` keys of `len` random letters (not compressible to nothing) through the cluster's entry point, in batches of
    at most 1000 keys / 2 MB per exec (the kubectl wrapper ends a call after 30 s). The STORED count. -/
private def bulkWrite (keyPrefix : String) (n len : Nat) : IO Nat := do
  let mut stored := 0
  let mut start := 0
  while start < n do
    let cnt := min 1000 (n - start)
    let cmd := s!"(awk 'BEGIN\{srand(); p=\"\"; for(j=0;j<{len}+20000;j++) p=p sprintf(\"%c\", 97+int(rand()*26)); for(i={start};i<{start + cnt};i++)\{v=substr(p, 1+int(rand()*20000), {len}); printf \"set {keyPrefix}_%d 0 0 {len}\\r\\n%s\\r\\n\", i, v}}'; sleep 2) | nc -w 20 {extHost} {port} | grep -c STORED"
    match ← execInDebugPod debugPod ns cmd with
    | .ok o => stored := stored + o.trim.toNat?.getD 0
    | .error _ => pure ()
    start := start + cnt
  return stored

/-- The copy the standby takes in this suite must be big enough for the throttle to make a transfer last minutes:
    `snapshot_bwlimit_kbps` has a floor of 1 KB/s, and the dial suite's copy (55 KB) is transferred in 30 s at that floor
    (CI 51669764674: C1's seed took 32 s, C4's 66 s, so no test of this suite had the long transfer it needs). About 3 MB
    of values, written before the standby is released, so its first seed already sees them. -/
private def preload : IO Unit := do
  let stored ← bulkWrite "seedfill" 1500 2000
  IO.println s!"# preload: {stored} of 1500 keys of 2000 bytes stored"
  if stored < 1400 then
    throw (IO.userError s!"the preload stored only {stored} of 1500 keys: the copy would be too small for a long transfer")

private def setup : IO Unit := setupDialWith seedCfg (beforeRelease := preload)

/-! ## What the tests share -/

/-- The follower's configuration for the next start: the throttle (KB/s) and any extra lines. -/
private def writeConf (kbps : Nat) (extra : String := "") : IO Unit :=
  discard <| sx s!"printf 'snapshot_bwlimit_kbps = {kbps}\\n{extra}' > /data/conf.extra"

/-- The throttle, the seams and the barrier removed again. -/
private def lift : IO Unit :=
  discard <| sx "rm -f /data/conf.extra /data/seed-slow /data/seed-replay-barrier"

/-- A throttle (KB/s) that makes the transfer of the standby's current copy last about `seconds` (the transfer is shorter
    than bytes / rate by what the throttle does not count, so callers ask for about twice what they need). -/
private def kbpsFor (seconds : Nat) : IO Nat := do
  -- `snapshot_bytes` is a counter of the running process: 0 after any restart until a seed completes in it (CI 51758305569:
  -- every test after C3 started from a standby the failed test had restarted, got 0, and so the 1 KB/s floor: C4 and C6
  -- never finished their transfers). The size of the copy on disk is the same quantity and survives a restart.
  let counted := (← statusNat 0 "snapshot_bytes").getD 0
  let bytes ← if counted > 0 then pure counted else do
    match ← sx "du -sk /data/p0 2>/dev/null | cut -f1" with
    | .ok o => pure ((o.trim.toNat?.getD 0) * 1024)
    | .error _ => pure 0
  return max 1 (bytes / 1024 / seconds)

/-- The follower restarted with `writeConf` and following again. -/
private def restartWith (kbps : Nat) (extra : String := "") : IO Bool := do
  writeConf kbps extra
  discard <| restartStandby
  waitFollowing "the standby following with the throttle" 300

private def startReceive : IO Bool := do
  discard <| resetCopy 0 "e2e-concurrent-seed" (force := true)
  waitForCondition "the standby is receiving (seed_stage transfer)" 180 (pollMs := 500) do
    return (← statusField 0 "seed_stage") == some "transfer"

/-- How many attempts ended with `reason` (the status line's `seed_aborted=reason:n,...`). -/
private def abortedOf (reason : String) : IO Nat := do
  let some v ← statusField 0 "seed_aborted" | return 0
  let hit := (v.splitOn ",").findSome? fun item =>
    match item.splitOn ":" with
    | [r, n] => if r == reason then n.toNat? else none
    | _ => none
  return hit.getD 0

private def spoolNow : IO Nat := return ((← statusNat 0 "spool_bytes").getD 0)

/-- The WAL reader runs: the status carries `spool_bytes=` exactly while a spool exists (the number is 0 until the master's
    WAL has something to say, so a test without a write load cannot ask for bytes). -/
private def readerRunning : IO Bool := return containsSubstr ((← status 0).getD "") "spool_bytes="

private def spoolDirs : IO (List String) := do
  match ← sx "ls -d /data/p0/seed-spool-* 2>/dev/null" with
  | .ok o => return (o.splitOn "\n").map String.trim |>.filter (· != "")
  | .error _ => return []

private def holdFileThere (p : Nat) : IO Bool := do
  match ← sx s!"[ -e /data/p{p}/STANDBY_HOLD ] && echo yes || echo no" with
  | .ok o => return containsSubstr o "yes"
  | .error _ => return false

/-- Run until `stop` holds or `timeoutSec` passed; every `pollMs` the sampler runs. -/
private def sampleUntil (what : String) (timeoutSec : Nat) (stop : IO Bool) (sample : IO Unit) : IO Bool :=
  waitForCondition what timeoutSec (pollMs := 500) do
    sample
    stop

private def seedDone (seed0 : Nat) : IO Bool := do
  return (← statusField 0 "seed_stage") == some "none" && (← following 0) && (← seedCount 0) == seed0 + 1

private def startLoadOrFail (c : Ctx) (tag : String) : IO (Option String) := do
  match ← c.ensureLoadWriter with
  | .error e => return some (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad tag extHost 2 40) then return some (notSetUp "the write load did not start")
  return none

/-- The standby is following and at the masters' positions, the copy's size is known. -/
private def ready : IO (Option String) := do
  if !(← waitFollowing "the standby following" 300) then return some "the standby is not following"
  if !(← waitCaughtUp 180) then return some (notSetUp "the standby is not at the masters' positions")
  return none

/-- The logs of every flared pod (the current container and the one before a restart) into the test's artifact folder:
    a test that restarts or deletes a pod (C3 deletes a replica, C7 restarts the master) would otherwise take the lines of
    the earlier tests with it (CI 51758305569: the master's log started at C7's restart, C3-C6 were lost). Also taken
    before a test deletes a pod, by `saveLogs` directly. -/
private def saveLogs (test tag : String) : IO Unit := do
  let c := ctx test
  let some d ← c.dir | return
  for pod in ← flaredPods do
    for (suffix, extra) in [("", ([] : List String)), (".previous", ["--previous"])] do
      match ← kubectl (["logs", pod, "-n", ns, "--timestamps"] ++ extra) with
      | .ok o => IO.FS.writeFile s!"{d}/pod-{pod}-{tag}{suffix}.log" o
      | .error _ => pure ()

/-- On a failed test: the standby's and the master's state. -/
private def watched (test : String) (run : IO TestResult) : IO TestResult := do
  saveLogs test "start"
  let r ← run
  saveLogs test "end"
  lift
  if let .fail why := r then
    dumpDialState why
    -- a failed test leaves the standby throttled and in the middle of a seed, and the master's serve slot busy: the next
    -- test must start from a standby that follows (CI 51669764674: C5-C7 all started from phase=retry, "busy")
    discard <| restartStandby
    if !(← waitFollowing "the standby following again after the failed test" 900) then
      IO.eprintln "# the standby did not follow again after the failed test: the next tests start from its state as it is"
  return r

/-! ## C1 -/

/-- Ask the master at `ip` for a snapshot and throw it away: its checkpoint flushes every column family, so RocksDB
    switches to a new WAL file and the older ones can be archived and, a TTL later, purged. Without it the master of this
    suite never flushes after the seed's own checkpoint (the load is far below the 4 MB memtables), the WAL the reader
    stands in stays the LIVE one, which the TTL does not apply to, and a stopped reader loses nothing (CI 51784405518:
    every slice after a 180 s stall was served). True = a snapshot was streamed. -/
private def rollWal (ip : String) : IO Bool := do
  -- stdin stays open while the snapshot streams: nc half-closes on EOF, and a serve ends when its receiver hangs up
  -- inside the CRC pass (9692bd26), so the count was always short (CI 51798988163: "0 WAL switches" while the WAL did switch)
  match ← execInDebugPod debugPod ns s!"(printf 'repl_snapshot\\r\\n'; sleep 8) | nc -w 10 {ip} {port} | wc -c" with
  | .ok o => return o.trim.toNat?.getD 0 > 1000
  | .error _ => return false

private def c1 : IO TestResult := do
  let c := ctx "c1-long-transfer"
  if let some why ← ready then return .fail why
  let kbps ← kbpsFor 500
  if !(← restartWith kbps) then return .fail "the standby did not follow after the restart with the throttle"
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  if let some why ← startLoadOrFail c "c1" then return .fail why
  let seed0 ← seedCount 0
  let purged0 ← logCount "lsn_purged"
  let t0 ← IO.monoMsNow
  if !(← startReceive) then
    discard <| c.stopLoad "c1" 2
    return .fail (notSetUp s!"the standby never reported seed_stage transfer (status {(← status 0).getD "none"})")
  let maxSpool ← IO.mkRef (0 : Nat)
  let maxPin ← IO.mkRef (0 : Nat)
  let sawReader ← IO.mkRef false
  -- the master's WAL moves on during the transfer (a WAL file switch every 20 s), so the TTL can purge what the reader
  -- has passed: without it the WAL the reader stands in stays the live one and the check below cannot fail (CI 51784405518)
  let rolls ← IO.mkRef (0 : Nat)
  let rolledAt ← IO.mkRef (0 : Nat)
  let done ← sampleUntil "the seed ends (following, seed_stage none)" 1500 (seedDone seed0) do
    let now ← IO.monoMsNow
    if now - (← rolledAt.get) ≥ 20000 then
      rolledAt.set now
      if ← rollWal mIp then rolls.modify (· + 1)
    maxSpool.modify (max · (← spoolNow))
    maxPin.modify (max · ((← statNat mIp "snapshot_serve_pin_seconds").getD 0))
    if containsSubstr (((← status 0).getD "")) "spool_bytes=" then sawReader.set true
  let took := ((← IO.monoMsNow) - t0) / 1000
  let some res ← c.stopLoad "c1" 2 | return .fail (unobservable "the load's log could not be read")
  if !done then return .fail s!"the seed did not finish (status {(← status 0).getD "none"})"
  let acked := ackedOf res
  if (← rolls.get) < 3 then
    return .fail (notSetUp s!"only {← rolls.get} WAL switches on the master during the transfer: the TTL had nothing to purge")
  c.event s!"{← rolls.get} WAL switches on the master; transfer {took} s (WAL TTL {walTtlS} s); spool peak {← maxSpool.get} bytes; master pin peak {← maxPin.get} s; {acked.length} ACKed writes"
  if took < 3 * walTtlS then
    return .fail (notSetUp s!"the seed took {took} s: not 3 x the WAL TTL ({walTtlS} s), the production ratio is not met")
  if !(← sawReader.get) || (← maxSpool.get) == 0 then
    return .fail "the standby never reported a spool during the transfer: the WAL reader did not run (no concurrent seed)"
  if (← logCount "lsn_purged") != purged0 then
    return .fail "the follower answered lsn_purged after the seed: the WAL of the transfer was not kept (the failure this change removes)"
  if (← heldNow 0) || (← holdFileThere 0) then
    return .fail s!"the standby is held ({(← statusField 0 "hold_reason").getD "-"})"
  if (← seedCount 0) != seed0 + 1 then return .fail s!"seed_count {seed0} -> {← seedCount 0}: expected exactly one new snapshot"
  -- the master pinned for the attach window only, not for the transfer
  if (← maxPin.get) * 3 > took then
    return .fail s!"the master's pin lasted {← maxPin.get} s of a {took} s transfer: it is held for the whole serve"
  if (← statNat mIp "snapshot_serve_pins_held").getD 1 != 0 then return .fail "the master still holds a serve pin after the seed"
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

/-! ## C2 (in-cluster) -/

/-- The first run of digits after `marker` in `line`. -/
private def numAfter (line marker : String) : Option Nat :=
  match line.splitOn marker with
  | _ :: rest :: _ => (rest.takeWhile Char.isDigit).toNat?
  | _ => none

private def pvcUidOf (name : String) : IO String := do
  match ← kubectlGetJsonpath "pvc" name ns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

private def c2 : IO TestResult := do
  let c := ctx "c2-in-cluster"
  if !(← waitFollowing "the standby following" 300) then return .fail (notSetUp "the standby is not following")
  let some (mPod, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let sync ← operatorTcpCmd debugPod ns seedCfg.operatorName seedCfg.operatorPort "node sync"
  let slaves := (parseNodeSync sync).filter fun e => e.role == 1 && e.partition == 0
  let some replica := (slaves.head?.map fun e => (e.fqdn.splitOn ".").headD e.fqdn)
    | return .fail (notSetUp "partition 0 has no replica in the operator's map")
  if replica == mPod then return .fail (notSetUp "the replica is the master")
  let attached0 := (← statNat mIp "seed_reader_attached_total").getD 0
  let timeouts0 := (← statNat mIp "seed_attach_timeout_total").getD 0
  if let some why ← startLoadOrFail c "c2" then return .fail why
  let uid0 ← podUid replica
  -- the claim the pod really mounts, and a graceful delete: the node guard refuses a force delete (grace 0) of a replica
  -- (CI 51775299649: "NODE GUARD: REFUSED DELETE ... a force delete (grace period 0) of a replica", the pod was never replaced)
  let pvc ← match ← kubectlGetJsonpath "pod" replica ns "{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}" with
    | .ok o => pure o.trim
    | .error _ => pure ""
  if pvc == "" then
    discard <| c.stopLoad "c2" 2
    return .fail (notSetUp s!"the volume claim of {replica} is unknown")
  let pvcUid0 ← pvcUidOf pvc
  c.event s!"replica {replica} of partition 0 loses its volume {pvc} under write load; the master has attached readers {attached0}"
  for args in [["delete", "pvc", pvc, "-n", ns, "--wait=false"], ["delete", "pod", replica, "-n", ns, "--wait=false"]] do
    match ← kubectl args with
    | .ok _ => pure ()
    | .error e =>
      discard <| c.stopLoad "c2" 2
      return .fail (notSetUp s!"kubectl {" ".intercalate args} failed: {e.take 200}")
  let maxPin ← IO.mkRef (0 : Nat)
  let readyAgain ← waitForCondition s!"the replica {replica} is recreated and Ready" 600 (pollMs := 1000) do
    maxPin.modify (max · ((← statNat mIp "snapshot_serve_pin_seconds").getD 0))
    let u ← podUid replica
    let pu ← pvcUidOf pvc
    return u != "" && u != uid0 && pu != "" && pu != pvcUid0 && (← podReady replica)
  let some res ← c.stopLoad "c2" 2 | return .fail (unobservable "the load's log could not be read")
  if !readyAgain then return .fail s!"the replica {replica} did not become Ready again"
  let acked := ackedOf res
  -- the master served a reader of this rebuild, and its attach window did not time out
  let attached1 := (← statNat mIp "seed_reader_attached_total").getD 0
  let timeouts1 := (← statNat mIp "seed_attach_timeout_total").getD 0
  c.event s!"readers attached {attached0} -> {attached1}; attach timeouts {timeouts0} -> {timeouts1}; pin peak {← maxPin.get} s; {acked.length} ACKed writes"
  if attached1 <= attached0 then
    return .fail "the master saw no attached WAL reader: the rebuild was the serial one (no concurrent seed)"
  if timeouts1 != timeouts0 then
    return .fail s!"the master's attach window timed out {timeouts1 - timeouts0} time(s): the reader did not attach"
  if (← statNat mIp "snapshot_serve_pins_held").getD 1 != 0 || (← statNat mIp "seed_attach_open").getD 1 != 0 then
    return .fail "the master still holds a serve pin or an open attach window after the rebuild"
  -- the replica's own account: the spool was replayed past the checkpoint, and the rebuild is DONE
  let lines := ((← kubectlLogs replica ns 200000).splitOn "\n")
  let cp := (lines.findSome? fun l => if containsSubstr l "staged snapshot: checkpoint sequence" then numAfter l "checkpoint sequence " else none)
  let replayed := (lines.findSome? fun l => if containsSubstr l "staging copy replayed from the spool" then numAfter l "cursor " else none)
  c.event s!"replica log: checkpoint {cp}, cursor after the spool replay {replayed}"
  if !(lines.any (containsSubstr · "the master serves the concurrent WAL")) then
    return .fail "the replica never started the WAL reader (no capability seen)"
  match cp, replayed with
  | some cpSeq, some cur =>
    if cur <= cpSeq then
      return .fail s!"the spool replay ended at {cur}, not past the checkpoint {cpSeq}: nothing was read concurrently"
  | _, _ => return .fail "the replica's log has no checkpoint or no spool replay line"
  if !(lines.any (containsSubstr · "staged rebuild DONE")) then
    return .fail "the replica's log has no `staged rebuild DONE`"
  -- the replica equals its master (the load is stopped; wait for the last writes to arrive), no ACKed write is missing
  let some rIp ← getPodIp replica ns | return .fail (unobservable "the replica has no IP")
  let eq ← waitForCondition "the replica's copy equals the master's" 180 (pollMs := 2000) do
    match ← c.ownCopy mIp, ← c.ownCopy rIp with
    | some mc, some rc => let (miss, extra) := diffCopies mc rc; return miss == 0 && extra == 0
    | _, _ => return false
  if !eq then return .fail "the rebuilt replica's copy differs from the master's"
  let mut union : List (String × String) := []
  for p in partitions do
    let some (_, ip) ← master p | return .fail (unobservable s!"no master of partition {p}")
    let some copy ← c.ownCopy ip | return .fail (unobservable s!"the copy of partition {p} could not be read")
    union := union ++ copy
  let lost := missingAcks acked union
  c.event s!"ACKed writes {acked.length}, missing in the cluster {lost.length}"
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) are missing after the rebuild (first: {(lost.head?.map (·.key)).getD "?"})"
  return .pass

/-! ## C3 -/


private def c3 : IO TestResult := do
  let c := ctx "c3-slot"
  if let some why ← ready then return .fail why
  let kbps ← kbpsFor 500
  if !(← restartWith kbps) then return .fail "the standby did not follow after the restart with the throttle"
  let some (mPod, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let sync ← operatorTcpCmd debugPod ns seedCfg.operatorName seedCfg.operatorPort "node sync"
  let slaves := (parseNodeSync sync).filter fun e => e.role == 1 && e.partition == 0
  let some replica := (slaves.head?.map fun e => (e.fqdn.splitOn ".").headD e.fqdn)
    | return .fail (notSetUp "partition 0 has no replica in the operator's map")
  if replica == mPod then return .fail (notSetUp "the replica is the master")
  let busy0 := (← statNat mIp "snapshot_serve_slot_busy_total.in_cluster").getD 0
  if !(← startReceive) then return .fail (notSetUp "the standby never reported seed_stage transfer")
  if (← statNat mIp "snapshot_serve_serving.external").getD 0 != 1 then
    return .fail (notSetUp "the master does not report an external serve in progress")
  -- the replica loses its volume and is recreated: its boot reconstruction is an in-cluster rebuild from the master
  let uid0 ← podUid replica
  -- the claim the pod really mounts (as the in-cluster rebuild test of wal-standby-dial reads it), and its UID: the
  -- replacement is proven by a new pod on a NEW claim. CI 51669764674: the replica's log was the first start's (checkpoint
  -- sequence 11, an empty copy) 35 minutes later, i.e. the pod had not been replaced, and the failed deletes were discarded.
  let pvc ← match ← kubectlGetJsonpath "pod" replica ns "{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}" with
    | .ok o => pure o.trim
    | .error _ => pure ""
  if pvc == "" then return .fail (notSetUp s!"the volume claim of {replica} is unknown")
  let pvcUid0 ← pvcUidOf pvc
  c.event s!"replica {replica} of partition 0 loses its volume {pvc} while the external seed is transferring"
  saveLogs "c3-slot" "before-delete"
  for args in [["delete", "pvc", pvc, "-n", ns, "--wait=false"], ["delete", "pod", replica, "-n", ns, "--wait=false"]] do
    match ← kubectl args with
    | .ok _ => pure ()
    | .error e => return .fail (notSetUp s!"kubectl {" ".intercalate args} failed: {e.take 200}")
  let both ← IO.mkRef false
  let ready_ ← waitForCondition s!"the replica {replica} is recreated on a new volume and Ready" 600 (pollMs := 1000) do
    let ext := (← statNat mIp "snapshot_serve_serving.external").getD 0
    let inc := (← statNat mIp "snapshot_serve_serving.in_cluster").getD 0
    if ext == 1 && inc == 1 then both.set true
    let u ← podUid replica
    let pu ← pvcUidOf pvc
    return u != "" && u != uid0 && pu != "" && pu != pvcUid0 && (← podReady replica)
  let stage ← statusField 0 "seed_stage"
  lift
  if !ready_ then return .fail s!"the replica {replica} did not become Ready again"
  let busy1 := (← statNat mIp "snapshot_serve_slot_busy_total.in_cluster").getD 0
  c.event s!"both classes served at once: {← both.get}; seed_stage when the replica was Ready: {stage.getD "-"}; in-cluster busy {busy0} -> {busy1}"
  if busy1 != busy0 then
    return .fail s!"the master answered the in-cluster class busy {busy1 - busy0} time(s) while an external seed was running"
  if !(← both.get) && stage != some "transfer" then
    return .fail (notSetUp "the external seed ended before the rebuild: the two serves did not overlap, nothing is shown")
  -- the external seed finishes (the throttle is lifted by the restart) and the standby ends equal
  discard <| restartStandby
  if !(← waitFollowing "the standby following after its seed" 900) then
    return .fail s!"the standby is not following (status {(← status 0).getD "none"})"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

/-! ## C4 -/


private def c4 : IO TestResult := do
  let c := ctx "c4-reader-behind"
  if let some why ← ready then return .fail why
  -- the transfer is long, and every spool segment write waits 3 x the WAL TTL: a reader that has stopped
  let kbps ← kbpsFor 900
  discard <| sx s!"echo {3 * walTtlS * 1000} > /data/seed-slow"
  -- the stalled segment write must outlast the master's WAL, not the spool's own disk guard: seed_spool_max_lag_s
  -- (120 s by default) is shorter than the 3 x TTL stall and ended every attempt with spool_disk_slow first (CI 51775299649)
  if !(← restartWith kbps s!"seed_spool_max_lag_s = {3 * walTtlS + 600}\\n") then
    return .fail "the standby did not follow after the restart with the throttle"
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let seed0 ← seedCount 0
  let seq0 := ((← stateField 0 "seed_seq").bind (·.toNat?)).getD 0
  let cursor0 := (← statusNat 0 "cursor").getD 0
  let aborted0 ← abortedOf "seed_wal_lost"
  if let some why ← startLoadOrFail c "c4" then return .fail why
  if !(← startReceive) then
    discard <| c.stopLoad "c4" 2
    return .fail (notSetUp "the standby never reported seed_stage transfer")
  let t0 ← IO.monoMsNow
  let stillTransferring ← IO.mkRef false
  -- the master's WAL moves past the stalled reader: a WAL file switch every 20 s (the TTL purge needs a switch after the
  -- reader's position, the TTL since that file's last write, and a later switch to run it)
  let rolls ← IO.mkRef (0 : Nat)
  let rolledAt ← IO.mkRef (0 : Nat)
  let ended ← sampleUntil "the seed is aborted with seed_wal_lost" 600 (do return (← abortedOf "seed_wal_lost") > aborted0) do
    if (← statusField 0 "seed_stage") == some "transfer" then stillTransferring.set true
    let now ← IO.monoMsNow
    if now - (← rolledAt.get) ≥ 20000 then
      rolledAt.set now
      if ← rollWal mIp then rolls.modify (· + 1)
  let took := ((← IO.monoMsNow) - t0) / 1000
  discard <| c.stopLoad "c4" 2
  if !ended then
    let n ← rolls.get
    let why := s!"the seed was not aborted with seed_wal_lost within 600 s ({n} WAL switches on the master, status {(← status 0).getD "none"})"
    -- fewer than the purge needs: the master's WAL never had a chance to move past the reader
    return .fail (if n < 3 then notSetUp why else why)
  c.event s!"{← rolls.get} WAL switches on the master; aborted after {took} s; the transfer was still running at a sample: {← stillTransferring.get}"
  -- promptly: while the transfer was still running (the throttle is charged for the sender's CRC pass and the send
  -- alike: about 600 s for this copy), never after the commit
  if took > 330 then return .fail s!"the abort came after {took} s: not before the end of the transfer"
  if (← seedCount 0) != seed0 then return .fail s!"seed_count {seed0} -> {← seedCount 0}: a snapshot was committed from the aborted seed"
  if ((← stateField 0 "seed_seq").bind (·.toNat?)).getD 0 != seq0 && (← stateField 0 "phase") == some "following" then
    return .fail "the live copy's seed_seq moved: the aborted seed touched the copy"
  if (← statusNat 0 "cursor").getD 0 < cursor0 then return .fail "the cursor went back"
  -- the stall lifted: the user's request is still there and the next attempt completes
  lift
  discard <| restartStandby
  if !(← waitFollowing "the standby following after the retry" 900) then
    return .fail s!"the standby did not seed again (status {(← status 0).getD "none"})"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

/-! ## C5 -/

private def c5 : IO TestResult := do
  let c := ctx "c5-restart-mid-transfer"
  if let some why ← ready then return .fail why
  let kbps ← kbpsFor 500
  if !(← restartWith kbps) then return .fail "the standby did not follow after the restart with the throttle"
  let seq0 := ((← stateField 0 "seed_seq").bind (·.toNat?)).getD 0
  let seed0 ← seedCount 0
  if !(← startReceive) then return .fail (notSetUp "the standby never reported seed_stage transfer")
  let spooled ← waitForCondition "the WAL reader runs (a spool is reported)" 120 (pollMs := 500) readerRunning
  if !spooled then return .fail s!"the standby never reported a spool: no WAL reader (status {(← status 0).getD "none"})"
  let dirs ← spoolDirs
  if dirs.isEmpty then return .fail "no spool directory while the transfer runs"
  c.event s!"restart in the middle of the transfer; spool directories {dirs}"
  -- the masters' sequence must move for "a new checkpoint" to be visible: a checkpoint of an idle master has the sequence
  -- of the one before (CI 51758305569: seed_seq 64750 -> 64750 although a new seed was taken, seed_count 4 -> 5)
  let marked ← bulkWrite "c5mark" 50 200
  if marked < 40 then return .fail (notSetUp s!"only {marked} of 50 marker keys were stored")
  -- a seed that never reached its commit leaves the live copy exactly as it was (the staging copy and the spool are the
  -- attempt's own)
  if !(← stopStandby) then return .fail "the follower did not stop"
  lift
  startStandby
  let up ← waitForCondition "the restarted follower writes its status" 120 do
    return (← status 0).isSome
  if !up then return .fail "the restarted follower did not write a status"
  -- the old attempt's directory is gone as soon as the process runs again (a new attempt names its own)
  let gone ← waitForCondition "the old spool directory is removed" 60 do
    return !(← spoolDirs).any (dirs.contains ·) || (← spoolDirs).isEmpty
  if !gone then return .fail s!"the spool directory of the interrupted attempt is still there: {← spoolDirs}"
  if (← seedCount 0) != seed0 && (← stateField 0 "phase") == some "following" then
    return .fail "a snapshot was committed by the interrupted attempt"
  -- the request is still pending (the copy was not proven again): the next attempt takes a NEW checkpoint
  if !(← waitFollowing "the standby following after the next attempt" 900) then
    return .fail s!"the standby did not seed again (status {(← status 0).getD "none"})"
  let seq1 := ((← stateField 0 "seed_seq").bind (·.toNat?)).getD 0
  c.event s!"seed_seq {seq0} -> {seq1}; seed_count {seed0} -> {← seedCount 0}"
  if seq1 <= seq0 then return .fail s!"the new attempt did not take a new checkpoint (seed_seq {seq0} -> {seq1})"
  if !(← spoolDirs).isEmpty then return .fail s!"a spool directory is left after the seed: {← spoolDirs}"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

/-! ## C6 -/

private def c6 : IO TestResult := do
  let c := ctx "c6-restart-during-replay"
  if let some why ← ready then return .fail why
  let kbps ← kbpsFor 150
  discard <| sx "touch /data/seed-replay-barrier"
  if !(← restartWith kbps) then return .fail "the standby did not follow after the restart with the throttle"
  let seed0 ← seedCount 0
  if let some why ← startLoadOrFail c "c6" then return .fail why
  if !(← startReceive) then
    discard <| c.stopLoad "c6" 2
    return .fail (notSetUp "the standby never reported seed_stage transfer")
  -- the transfer commits, the replay waits at the barrier with the reader running
  let named ← waitForCondition "STANDBY_STATE names the spool (committed, replay pending)" 900 (pollMs := 500) do
    return ((← stateField 0 "spool").isSome) && (← stateField 0 "phase") == some "following"
  if !named then
    discard <| c.stopLoad "c6" 2
    return .fail s!"the record never named a spool (status {(← status 0).getD "none"}, state {(← stateText 0).replace "\n" " | "})"
  let attempt := ((← stateField 0 "spool")).getD ""
  let replayBytes := (← statusNat 0 "spool_replay_bytes").getD 0
  c.event s!"committed with spool {attempt}; spool_replay_bytes {replayBytes}; restart now"
  if !(← stopStandby) then
    discard <| c.stopLoad "c6" 2
    return .fail "the follower did not stop"
  if (← stateField 0 "spool") != some attempt then
    discard <| c.stopLoad "c6" 2
    return .fail "the record lost the spool at the stop (a durable record of the spool is the restart rule)"
  if !(← spoolDirs).any (containsSubstr · attempt) then
    discard <| c.stopLoad "c6" 2
    return .fail "the spool directory is gone at the stop"
  startStandby
  let resumed ← waitForCondition "the restarted follower resumes from the spool" 180 do
    return (← logCount "restart during the replay") ≥ 1
  if !resumed then
    discard <| c.stopLoad "c6" 2
    return .fail "the restarted follower did not log the resume of the spool"
  -- the replay proceeds once the barrier is gone
  discard <| sx "rm -f /data/seed-replay-barrier"
  let drained ← waitForCondition "the record no longer names the spool" 300 (pollMs := 500) do
    return (← stateField 0 "spool").isNone && (← following 0)
  let some res ← c.stopLoad "c6" 2 | return .fail (unobservable "the load's log could not be read")
  if !drained then return .fail s!"the replay did not finish after the restart (status {(← status 0).getD "none"})"
  lift
  if (← seedCount 0) != seed0 + 1 then return .fail s!"seed_count {seed0} -> {← seedCount 0}: the restart took another snapshot"
  if (← heldNow 0) || (← holdFileThere 0) then return .fail s!"the standby is held ({(← statusField 0 "hold_reason").getD "-"})"
  if (← spoolDirs).any (containsSubstr · attempt) then return .fail "the spool directory is left after the replay"
  match ← verifyEqual c (ackedOf res) with
  | some why => return .fail why
  | none => return .pass

/-! ## C7 -/

/-- A seed in transfer is interrupted by `switch`; the standby then seeds once more, from the new master. -/
private def switchDuringSeed (c : Ctx) (tag : String) (switch : String → IO Bool) : IO TestResult := do
  if let some why ← ready then return .fail why
  let kbps ← kbpsFor 500
  if !(← restartWith kbps) then return .fail "the standby did not follow after the restart with the throttle"
  let some (m0, _) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  let seed0 ← seedCount 0
  let seeded0 ← logCount "SEEDED from"
  if !(← startReceive) then return .fail (notSetUp "the standby never reported seed_stage transfer")
  let spooled ← waitForCondition "the WAL reader runs (a spool is reported)" 120 (pollMs := 500) readerRunning
  if !spooled then return .fail s!"the standby never reported a spool: no WAL reader (status {(← status 0).getD "none"})"
  let failed0 ← logCount "the concurrent seed ends"
  if !(← switch m0) then
    lift
    return .fail (notSetUp s!"the master switch ({tag}) did not complete")
  -- the seed was aborted by the switch with a named reason, and nothing was committed from it
  let aborted ← waitForCondition "the concurrent seed ends" 240 do
    return (← logCount "the concurrent seed ends") > failed0 || (← logCount "snapshot bootstrap failed mid-stream") > 0
  if !aborted then
    lift
    return .fail "the seed was not aborted by the master switch"
  if (← logCount "SEEDED from") != seeded0 then
    lift
    return .fail "a snapshot was committed from the aborted seed"
  c.event s!"{tag}: aborted; status {(← status 0).getD "none"}"
  -- the pending request takes ONE new snapshot from the new master (as T7 of wal-standby-dial)
  lift
  discard <| restartStandby
  if !(← waitFollowing "the standby following the new master" 900) then
    return .fail s!"the standby did not seed again from the new master (status {(← status 0).getD "none"})"
  if (← seedCount 0) != seed0 + 1 then return .fail s!"seed_count {seed0} -> {← seedCount 0}: expected exactly one new seed"
  if (← heldNow 0) then return .fail s!"the standby is held ({(← statusField 0 "hold_reason").getD "-"})"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

private def c7planned : IO TestResult :=
  switchDuringSeed (ctx "c7a-planned-switch") "planned" fun m0 => do
    plannedSwitch (ctx "c7a-planned-switch") 0 m0

private def c7unplanned : IO TestResult :=
  switchDuringSeed (ctx "c7b-unplanned-switch") "unplanned" fun _ => do
    bounceMaster 0

def suite : TestSuite := {
  name := "wal-standby-seed"
  setup := setup
  onFailure := onFailureDial
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster seedCfg
  tests := [
    { name := "C1: a transfer of at least 3 x the WAL TTL under write load: the standby follows with no lsn_purged and no hold, exactly one new snapshot, the spool held WAL, the master's pin is the attach window only; the copies equal the masters'", run := watched "c1-long-transfer" c1 },
    { name := "C2: a replica that lost its volume is rebuilt from the master under write load with the WAL reader: the master saw an attached reader, the spool was replayed past the checkpoint, the rebuild is DONE, the replica equals its master and no ACKed write is missing, the master holds no pin afterwards", run := watched "c2-incluster-rebuild" c2 },
    { name := "C3: an in-cluster rebuild of a replica of the same partition is served by the master while the external seed transfers: the replica is Ready before the external seed ends and the master never answered the in-cluster class busy", run := watched "c3-slot" c3 },
    { name := "C4: a reader that stops for longer than the WAL TTL ends the seed with seed_wal_lost while the transfer still runs: nothing committed, the live copy and its seed_seq untouched, the retry completes", run := watched "c4-reader-behind" c4 },
    { name := "C5: the receiver restarts in the middle of the transfer: the old spool is removed, the live copy is as it was, the next attempt takes a new checkpoint and completes", run := watched "c5-restart-mid-transfer" c5 },
    { name := "C6: the receiver restarts during the replay: the record still names the spool, the restarted follower resumes from it, no new snapshot, no hold, the copies equal the masters' and no ACKed write is missing", run := watched "c6-restart-during-replay" c6 },
    { name := "C7a: a planned master switch during the seed aborts it (nothing committed) and the standby seeds once from the new master", run := watched "c7a-planned-switch" c7planned },
    { name := "C7b: the master pod is killed during the seed: the seed aborts (nothing committed) and the standby seeds once from the new master", run := watched "c7b-unplanned-switch" c7unplanned }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyConcurrentSeed

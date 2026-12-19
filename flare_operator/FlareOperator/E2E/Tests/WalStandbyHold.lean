/-
  E2E/Tests/WalStandbyHold.lean — an external standby never replaces its copy by itself
  (issue flare-standby-reseed-policy; docs/WAL_STANDBY_FOLLOW.md "HOLD_COPY";
  design decisions/STANDBY-RESEED-POLICY-2026-12-08.md, "採用").

  The standby is the LAST copy of the data. It takes ONE snapshot by itself: the first one, while the
  durable first-seed latch (STANDBY_LATCH, next to the database, never in it) is absent and the copy is
  empty. Every other case in which it cannot prove its copy is the one it followed (an unplanned failover,
  a master rebuilt empty under the same FlareCluster, a receipt that is not complete, a seed that was
  interrupted) is HOLD_COPY: the copy is not touched, nothing is applied, the reason is recorded
  (STANDBY_HOLD, STANDBY_STATUS hold=1, STANDBY_METRICS) and only the user's explicit
  `flared --wal-standby-reset` takes a new snapshot.

  Built on the cluster, the standby pod (reverse dial, no cluster DNS) and the helpers of
  WalStandbyDial.lean (made public there): 2 partitions x 3 replicas, rocksdb on a PVC, a
  LoadWriter, and the pod `wal-standby-dial` running `flared --wal-standby-follow` in mode dial.

  H0  the first seed: both partitions seed once, STANDBY_LATCH exists, status latch=1 hold=0,
      STANDBY_METRICS has hold 0 and a time-based RPO estimate.
  H1  a first seed that is interrupted (the first snapshot is throttled with snapshot_bwlimit_kbps and the
      standby is SIGKILLed during the transfer; not set up if the restart did not land there) and restarted
      resumes the seed BY ITSELF (issue flare-first-seed-restart-hold): no hold, no reset, STANDBY_PROVEN
      written, following with the master's copy. (A wiped directory with no latch seeds by itself.)
  H1b after the first proven seed nothing changed: a restart in the middle of a LATER re-seed (STANDBY_STATE
      `seeding` next to the proven record) holds (reason interrupted_snapshot), "seed from" does not appear
      again, the latch stays; only the user's reset seeds, and the copy then equals the master's. Reset
      without a reason, and a reset of a partition that is not held without --force, are refused and change
      nothing.
  H2  an unplanned failover (the master pod is force-deleted with the node guard's delete-override): the
      standby holds partition 0 (hold_kind unplanned_failover), partition 1 keeps following, the copy is
      byte-for-byte what it was (dumped twice, with new writes in between), seed_count and the seed log do
      not change, the alert metrics are there (flare_standby_hold 1, flare_standby_hold_info with the
      kind, a rpo estimate that grows), and a restart of the standby keeps the hold.
  H3  the user's reset of the held partition takes a new snapshot: following again, hold 0, reset_count 1,
      STANDBY_RESET_LOG records it (who, why, the held reason, the cursor that was replaced), the hold and
      request files are gone, and the copy equals the master's.
  H4  the same CR, EVERY copy lost (all PVCs and all pods deleted at once) and NO approval: the operator
      mints no empty master (it reports the masterless partitions), nothing dials the standby, the
      standby takes no snapshot and the dump of each copy is the same as before the loss.
  H5  the user then approves an empty rebuild under the same CR (the operator stopped, node map, history
      record and Lease deleted, the first build of this UID approved, FLARE_NODE_MAP_RESET=1, then every
      flared pod and PVC made new so that they register with the fresh operator): empty
      masters are seated and dial the standby with the same cluster_id (checked: hello received); the
      standby holds both partitions and does NOT overwrite its copy: the dump of each copy is the same
      as before the loss.
  H6  the user's reset of both partitions takes the new masters' snapshots: following, equal to each
      master with every ACKed write of the new cluster.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyHold

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

private def hns : String := WalStandbyDial.cfg.«namespace»
private def ctx (test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := "wal-standby-hold", test := test }

/-! ## Reading the standby -/

private def fileExists (path : String) : IO Bool := do
  match ← sx s!"[ -e {path} ] && echo yes || echo no" with
  | .ok o => return containsSubstr o "yes"
  | .error _ => return false

private def catFile (path : String) : IO String := do
  match ← sx s!"cat {path} 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

private def metricsText (p : Nat) : IO String := catFile s!"/data/p{p}/STANDBY_METRICS"

/-- The value of `name{partition="p"}` in STANDBY_METRICS. -/
private def metric (p : Nat) (name : String) : IO (Option Int) := do
  let key := s!"{name}\{partition=\"{p}\"} "
  let line := ((← metricsText p).splitOn "\n").find? (·.startsWith key)
  return line.bind fun l => (l.drop key.length).trim.toInt?

private def seedLogCount (p : Nat) : IO Nat := logCount s!"partition {p}: seed from"

/-- Stop the follower, dump partition `p`'s database, start it again. -/
private def copyOf (p : Nat) : IO (Option (List (String × String))) := do
  if !(← stopStandby) then return none
  let c ← standbyCopy p
  startStandby
  return c

private def holdReason (p : Nat) : IO String := return (← statusField p "hold_reason").getD "-"
private def holdKind (p : Nat) : IO String := return (← statusField p "hold_kind").getD "-"

/-- Why the standby is not in the state a test needs, for a failure message. -/
private def standbyBrief : IO String := do
  return s!"p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"}"

/-- Flows that end with every partition following and equal to its master: the follower is running,
    caught up, dumped and compared (verifyEqual of WalStandbyDial). -/
private def equalToMasters (c : Ctx) (acked : List WriteRec) : IO (Option String) :=
  verifyEqual c acked

/-- The FlareCluster's UID now (a recreated CR would have another one). -/
private def clusterUidNow : IO String := do
  match ← kubectlGetJsonpath "flarecluster" WalStandbyDial.cfg.name hns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

/-! ## Tests -/

private def h0 : IO TestResult := do
  let c := ctx "h0-first-seed-latch"
  if !(← waitFollowing "the standby seeded and following (both partitions)" 480) then
    return .fail s!"the standby is not following ({← standbyBrief})"
  for p in partitions do
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count is {← seedCount p}, expected 1"
    if !(← fileExists s!"/data/p{p}/STANDBY_LATCH") then
      return .fail s!"partition {p}: STANDBY_LATCH does not exist after the first seed"
    if (← statusField p "latch") != some "1" || (← statusField p "hold") != some "0" then
      return .fail s!"partition {p}: the status does not say latch=1 hold=0: {(← status p).getD "none"}"
    if (← fileExists s!"/data/p{p}/STANDBY_HOLD") then return .fail s!"partition {p}: a hold file exists on a healthy standby"
  -- the monitoring surface (written every status_interval_s)
  let ok ← waitForCondition "STANDBY_METRICS has the state of both partitions" 60 do
    let mut all := true
    for p in partitions do
      all := all && (← metric p "flare_standby_hold") == some 0 && (← metric p "flare_standby_latch") == some 1
        && ((← metric p "flare_standby_rpo_estimate_seconds").getD (-1)) ≥ 0
    return all
  if !ok then return .fail s!"STANDBY_METRICS does not show hold 0 / latch 1 / an RPO estimate: {(← metricsText 0).take 400}"
  c.event "latch written, no hold, metrics present for both partitions"
  return .pass

private def h1 : IO TestResult := do
  let c := ctx "h1-first-seed-restart-resumes"
  if !(← waitFollowing "the standby following" 300) then return .fail s!"the standby is not following ({← standbyBrief})"
  -- 1. a fresh directory for partition 1 (no latch, no state, no database), its first seed throttled so that it is still
  --    transferring when the process is restarted
  if !(← stopStandby) then return .fail (notSetUp "the follower did not stop")
  --    (4 KB/s, a sleep of some 3–10 s per file, under the 30 s read timeout: the partition's snapshot is only
  --    some 10–40 KB here, and at 16 KB/s it was over before the check
  --    could see the transfer: 50505981373, 50520748714)
  discard <| sx "rm -rf /data/p1 && mkdir -p /data/p1; printf 'snapshot_bwlimit_kbps = 4\\n' > /data/conf.extra"
  let seeds0 ← seedLogCount 1
  let recv0 ← logCount "snapshot bootstrap: receiving"
  startStandby
  let receiving ← waitForCondition "the first snapshot of partition 1 is being received" 300 do
    return (← seedLogCount 1) > seeds0 && (← logCount "snapshot bootstrap: receiving") > recv0
  if !receiving then
    discard <| sx "rm -f /data/conf.extra"
    return .fail (notSetUp s!"the first seed of a wiped directory did not start by itself ({← standbyBrief})")
  if !(← fileExists "/data/p1/STANDBY_LATCH") then
    discard <| sx "rm -f /data/conf.extra"
    return .fail "the first seed started but STANDBY_LATCH was not written before it"
  if (← stateField 1 "phase") != some "seeding" || (← fileExists "/data/p1/STANDBY_PROVEN") then
    discard <| sx "rm -f /data/conf.extra"
    return .fail (notSetUp s!"the restart would not land during the first transfer: {(← stateText 1).replace "\n" " | "}")
  -- 2. the restart during the transfer (a crash, with the bandwidth changed: the throttle is lifted)
  let seedsMid ← seedLogCount 1
  let resumed0 ← logCount "partition 1: the first seed is resumed on its own"
  discard <| sx "rm -f /data/conf.extra; kill -9 $(cat /data/pid) 2>/dev/null; true"
  -- 3. no HOLD: the seed is taken again by itself and the standby ends following with the masters' counts
  let done ← waitForCondition "partition 1 seeds again by itself and follows" 600 do
    return (← following 1) && (← following 0)
  if !done then return .fail s!"the standby did not resume the interrupted first seed ({← standbyBrief})"
  if (← heldNow 1) || (← fileExists "/data/p1/STANDBY_HOLD") then
    return .fail s!"the restart during the first seed held partition 1 ({← holdReason 1})"
  if (← logCount "partition 1: the first seed is resumed on its own") <= resumed0 then
    let p1 := (← standbyLines).filter (fun l => containsSubstr l "partition 1:" || containsSubstr l "STANDBY")
    IO.println s!"  the standby's partition 1 lines (last 40):\n    {"\n    ".intercalate (p1.drop (p1.length - 40))}"
    return .fail "the log does not say that the first seed was resumed on its own"
  if (← seedLogCount 1) <= seedsMid then return .fail "no new `seed from` line for partition 1 after the restart"
  if !(← fileExists "/data/p1/STANDBY_PROVEN") then return .fail "the first seed is proven but STANDBY_PROVEN was not written"
  if (← statusNat 1 "reset_count").getD 0 != 0 then return .fail "a reset was recorded: the user did nothing"
  c.event "the restart during the first transfer resumed the seed by itself: following, no hold, no reset"
  match ← equalToMasters c [] with
  | some why => return .fail why
  | none => return .pass

/-- After the first proven seed the policy is unchanged: a restart in the middle of a LATER re-seed holds (the on-disk
    state of that crash: STANDBY_STATE `seeding` next to a proven record), the refusals, and only the user's reset seeds. -/
private def h1b : IO TestResult := do
  let c := ctx "h1b-later-reseed-restart-holds"
  if !(← waitFollowing "the standby following" 300) then return .fail s!"the standby is not following ({← standbyBrief})"
  if !(← fileExists "/data/p1/STANDBY_PROVEN") then return .fail (notSetUp "partition 1 has no STANDBY_PROVEN (H1 did not leave a proven seed)")
  -- 1. the crash in the middle of a later re-seed: the directory is proven, the state says seeding
  if !(← stopStandby) then return .fail (notSetUp "the follower did not stop")
  discard <| sx "sed -i 's/^phase following$/phase seeding/' /data/p1/STANDBY_STATE"
  if (← stateField 1 "phase") != some "seeding" then
    startStandby
    return .fail (notSetUp s!"the state of partition 1 could not be set to seeding: {(← stateText 1).replace "\n" " | "}")
  let seedsMid ← seedLogCount 1
  startStandby
  let isHeld ← waitForCondition "partition 1 holds its (interrupted) copy after the restart" 300 (heldNow 1)
  if !isHeld then return .fail s!"the restarted standby did not hold partition 1 ({← standbyBrief})"
  c.event s!"held: reason {← holdReason 1}, kind {← holdKind 1}"
  if (← holdReason 1) != "interrupted_snapshot" then
    return .fail s!"partition 1 is held for `{← holdReason 1}`, expected interrupted_snapshot"
  -- 2. it does not seed by itself, however long it waits (the re-seed interval is 5 s)
  IO.sleep 40000
  if (← seedLogCount 1) != seedsMid then return .fail "the restarted standby started a seed by itself after a proven seed"
  if !(← heldNow 1) || (← stateField 1 "phase") != some "seeding" then
    return .fail s!"the hold or the record changed by itself: {(← status 1).getD "none"}"
  if !(← fileExists "/data/p1/STANDBY_LATCH") || !(← fileExists "/data/p1/STANDBY_HOLD") then
    return .fail "the latch or the hold file is gone"
  -- partition 0 was not affected
  if !(← following 0) then return .fail s!"partition 0 stopped following ({← standbyBrief})"
  -- 3. the refusals: no reason, and a partition that is not held (without --force)
  let noReason ← sx "flared --wal-standby-reset /data/standby.conf 1 '' 2>&1; echo rc=$?"
  if !(containsSubstr (noReason.toOption.getD "") "rc=2") then
    return .fail s!"a reset without a reason was not refused with exit 2: {(noReason.toOption.getD "").trim.take 200}"
  let notHeld ← sx "flared --wal-standby-reset /data/standby.conf 0 e2e-not-held 2>&1; echo rc=$?"
  if !(containsSubstr (notHeld.toOption.getD "") "rc=3") then
    return .fail s!"a reset of a partition that is not held was not refused with exit 3: {(notHeld.toOption.getD "").trim.take 200}"
  if (← fileExists "/data/p0/STANDBY_RESET_REQUEST") || (← fileExists "/data/p1/STANDBY_RESET_REQUEST") then
    return .fail "a refused reset left a request file"
  -- 4. the user's reset
  if !(← resetCopy 1 "e2e-first-seed-interrupted") then return .fail "the reset command failed"
  let done ← waitForCondition "partition 1 is seeded again after the reset" 480 do
    return (← following 1) && !(← heldNow 1) && (← statusNat 1 "reset_count").getD 0 == 1
  if !done then return .fail s!"the reset did not take a new snapshot ({← standbyBrief})"
  if (← fileExists "/data/p1/STANDBY_HOLD") || (← fileExists "/data/p1/STANDBY_RESET_REQUEST") then
    return .fail "the hold or request file is left after the reset"
  match ← equalToMasters c [] with
  | some why => return .fail why
  | none => return .pass

/-- Partition 0 holds after an unplanned failover; the state is left for H3. -/
private def h2 : IO TestResult := do
  let c := ctx "h2-unplanned-failover-holds"
  if !(← waitFollowing "the standby following" 300) then return .fail s!"the standby is not following ({← standbyBrief})"
  if !(← waitCaughtUp 240) then return .fail (notSetUp "the standby is not at the masters' positions")
  let seed0 ← seedCount 0
  let seeds0 ← seedLogCount 0
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "h2" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 12000
  -- the crash: the node guard refuses a force delete of a master unless the pod's own UID is in the annotation
  let ok ← killMasterNoSettle 0
  IO.sleep 20000
  let some res ← c.stopLoad "h2" 2 | return .fail (unobservable "the load's log could not be read")
  if !ok then return .fail (notSetUp "the master pod was not replaced")
  if (ackedOf res).length < 300 then return .fail (notSetUp s!"only {(ackedOf res).length} ACKed writes")
  if !(← waitForCondition "partition 0 holds its copy" 300 (heldNow 0)) then
    return .fail s!"the standby did not hold after an unplanned failover ({← standbyBrief})"
  c.event s!"held: reason {← holdReason 0}, kind {← holdKind 0}, cursor {(← statusNat 0 "cursor").getD 0}"
  if (← holdKind 0) != "unplanned_failover" then
    return .fail s!"partition 0 is held as `{← holdKind 0}` (reason {← holdReason 0}), expected unplanned_failover"
  if (← statusField 0 "phase") != some "hold" then return .fail s!"the phase is not `hold`: {(← status 0).getD "none"}"
  if (← heldNow 1) then return .fail "partition 1 was held too (its master did not change)"
  -- nothing replaced the copy
  if (← seedCount 0) != seed0 || (← seedLogCount 0) != seeds0 then
    return .fail s!"the held standby took a snapshot by itself (seed_count {seed0} -> {← seedCount 0}, `seed from` lines {seeds0} -> {← seedLogCount 0})"
  -- the alert surface
  let shown ← waitForCondition "STANDBY_METRICS says hold 1 with its kind" 60 do
    let t ← metricsText 0
    return (← metric 0 "flare_standby_hold") == some 1
      && containsSubstr t "flare_standby_hold_info{partition=\"0\",kind=\"unplanned_failover\""
  if !shown then return .fail s!"STANDBY_METRICS does not show the hold: {(← metricsText 0).take 600}"
  let rpo1 := (← metric 0 "flare_standby_rpo_estimate_seconds").getD (-1)
  let cursor1 := (← statusNat 0 "cursor").getD 0
  -- the copy: byte-for-byte the same twice, with new writes on the master in between
  let some copyA ← copyOf 0 | return .fail (unobservable "the held copy could not be dumped")
  if !(← c.startLoad "h2b" extHost 2 10) then return .fail (notSetUp "the second write load did not start")
  IO.sleep 12000
  discard <| c.stopLoad "h2b" 2
  IO.sleep 5000
  let some copyB ← copyOf 0 | return .fail (unobservable "the held copy could not be dumped again")
  let (missing, extra) := diffCopies copyA copyB
  c.event s!"the held copy: {copyA.length} keys, then {copyB.length} keys; differences {missing} + {extra}"
  if copyA.isEmpty then return .fail (notSetUp "the standby's copy of partition 0 is empty")
  if missing != 0 || extra != 0 || copyA.length != copyB.length then
    return .fail s!"the held copy changed ({missing} changed or missing, {extra} extra)"
  if (← statusNat 0 "cursor").getD 0 != cursor1 then return .fail "the held copy's cursor moved"
  -- time-based RPO grows while the copy is held
  let rpo2 := (← metric 0 "flare_standby_rpo_estimate_seconds").getD (-1)
  c.event s!"rpo estimate {rpo1} s -> {rpo2} s"
  if rpo2 <= rpo1 then return .fail s!"the RPO estimate does not grow while the copy is held ({rpo1} -> {rpo2})"
  -- the hold survives a restart
  if !(← restartStandby) then return .fail "the follower did not stop"
  if !(← waitForCondition "partition 0 is still held after the restart" 120 (heldNow 0)) then
    return .fail s!"a restart released the hold ({← standbyBrief})"
  if (← seedCount 0) != seed0 then return .fail "a restart took a snapshot of a held copy"
  return .pass

private def h3 : IO TestResult := do
  let c := ctx "h3-user-reset"
  -- the hold comes back after H2's restart (a new master's hello is held for up to 30 s first): wait, bounded
  if !(← waitForCondition "partition 0 is held (left by H2)" 120 (heldNow 0)) then
    return .fail (notSetUp "partition 0 is not held (H2 did not leave the hold)")
  let seed0 ← seedCount 0
  -- right after H2's restart the status line can show the hold before its reason and cursor are filled in:
  -- read them once both are there (bounded), they are what the reset log must record
  discard <| waitForCondition "the held status shows its reason and cursor" 60 do
    return (← holdReason 0) != "-" && (← holdReason 0) != "" && (← statusNat 0 "cursor").getD 0 > 0
  let heldWhy ← holdReason 0
  let heldCursor := (← statusNat 0 "cursor").getD 0
  c.event s!"held before the reset: reason {heldWhy}, cursor {heldCursor}"
  if !(← resetCopy 0 "e2e-after-failover") then return .fail "the reset command failed"
  if (← statusField 0 "reset_pending") != some "1" && (← heldNow 0) then
    c.event "reset_pending not seen yet (the follower had not picked the request up)"
  let done ← waitForCondition "partition 0 takes a new snapshot after the reset" 480 do
    return (← following 0) && !(← heldNow 0) && (← statusNat 0 "reset_count").getD 0 == 1
  if !done then return .fail s!"the reset did not take a new snapshot ({← standbyBrief})"
  if (← seedCount 0) != seed0 + 1 then return .fail s!"seed_count {seed0} -> {← seedCount 0}, expected one new snapshot"
  if (← fileExists "/data/p0/STANDBY_HOLD") || (← fileExists "/data/p0/STANDBY_RESET_REQUEST") then
    return .fail "the hold or the request file is left after the reset"
  if !(← fileExists "/data/p0/STANDBY_LATCH") then return .fail "the latch is gone after the reset"
  let log ← catFile "/data/p0/STANDBY_RESET_LOG"
  c.event s!"reset log: {log.trim}"
  if !(containsSubstr log "partition=0" && containsSubstr log "reason=e2e-after-failover" && containsSubstr log "was_held=1"
      && containsSubstr log s!"held_reason={heldWhy}" && containsSubstr log s!"held_cursor={heldCursor}") then
    return .fail s!"STANDBY_RESET_LOG does not record the reset (who, why, the held reason and cursor): {log.trim}"
  if !(← waitForCondition "the metrics say hold 0 again" 60 do return (← metric 0 "flare_standby_hold") == some 0) then
    return .fail "STANDBY_METRICS still says hold 1 after the reset"
  match ← equalToMasters c [] with
  | some why => return .fail why
  | none => return .pass

/-- Every copy of the cluster is lost (PVCs and pods), the CR is unchanged: the same FlareCluster UID. -/
private def loseEveryCopy : IO Bool := do
  let pods ← flaredPods
  let mut uids : List (String × String) := []
  for pod in pods do
    uids := uids ++ [(pod, ← podUid pod)]
    -- the node guard refuses a force delete of a master; the pod's own UID is its explicit exception
    discard <| kubectl ["annotate", "pod", pod, "-n", hns, "--overwrite", s!"flare.gree.net/delete-override={← podUid pod}"]
  discard <| kubectl ["delete", "pvc", "--all", "-n", hns, "--wait=false"]
  discard <| kubectl (["delete", "pod"] ++ pods ++ ["-n", hns, "--force", "--grace-period=0", "--wait=false"])
  waitForCondition "every flared pod is replaced and Ready" 900 do
    let mut ok := !uids.isEmpty
    for (pod, uid0) in uids do
      let u ← podUid pod
      ok := ok && u != "" && u != uid0 && (← podReady pod)
    return ok

/-- What the standby holds right now, per partition: the dump and the seed count. -/
private def copiesNow : IO (Option (List (Nat × List (String × String)) × List (Nat × Nat))) := do
  let mut copies : List (Nat × List (String × String)) := []
  let mut seeds : List (Nat × Nat) := []
  for p in partitions do
    let some cp ← copyOf p | return none
    copies := copies ++ [(p, cp)]
    seeds := seeds ++ [(p, ← seedCount p)]
  return some (copies, seeds)

/-- The copies the standby held before the loss (H4 leaves them for H5). -/
initialize beforeLossRef : IO.Ref (List (Nat × List (String × String)) × List (Nat × Nat)) ← IO.mkRef ([], [])

/-- The held (or untouched) copy of every partition is what it was before the loss. -/
private def sameAsBeforeLoss (c : Ctx) : IO (Option String) := do
  let (before, seed0) ← beforeLossRef.get
  for (p, cp) in before do
    if (← seedCount p) != (seed0.lookup p).getD 0 then return some s!"partition {p}: seed_count changed"
    let some after ← copyOf p | return some (unobservable s!"the copy of partition {p} could not be dumped")
    let (missing, extra) := diffCopies cp after
    c.event s!"partition {p}: {cp.length} keys before the loss, {after.length} now; differences {missing} + {extra}"
    if missing != 0 || extra != 0 || cp.length != after.length then
      return some s!"partition {p}: the copy is not what it was before the loss ({missing} changed or missing, {extra} extra)"
  return none

/-- H4: every copy of the cluster is lost (all PVCs and pods) under the SAME CR and the user does not approve
    a rebuild. The operator mints no empty master (the history record and the node map survive, the empty copies
    are not the recorded history), so no master dials the standby: nothing reaches it and its copy is untouched. -/
private def h4 : IO TestResult := do
  let c := ctx "h4-every-copy-lost-no-approval"
  if !(← waitFollowing "the standby following" 300) then return .fail s!"the standby is not following ({← standbyBrief})"
  if !(← waitCaughtUp 240) then return .fail (notSetUp "the standby is not at the masters' positions")
  let some state ← copiesNow | return .fail (unobservable "a copy of the standby could not be dumped")
  for (p, cp) in state.1 do
    if cp.isEmpty then return .fail (notSetUp s!"the standby's copy of partition {p} is empty before the loss")
  beforeLossRef.set state
  let seeds0 := (← seedLogCount 0) + (← seedLogCount 1)
  let uid0 ← clusterUidNow
  c.event s!"copies before the loss: {state.1.map fun (p, cp) => s!"p{p} {cp.length} keys"}; deleting every PVC and every pod at once"
  if !(← loseEveryCopy) then return .fail (notSetUp "the pods were not all replaced")
  if (← clusterUidNow) != uid0 then return .fail (notSetUp "the FlareCluster was recreated: not the same CR")
  -- safety: without the user's approval the operator seats no empty master (it says so) ...
  let masterless ← waitForCondition "the operator reports a partition with no master" 180 do
    return containsSubstr (← kubectlLogsLabel s!"app={cfg.operatorName}" ns 400) "has NO master"
  if !masterless then return .fail (notSetUp s!"the operator did not report a masterless partition")
  IO.sleep 60000
  if ← waitClusterSettled cfg 30 0 then
    return .fail "a master per partition came back without any approval: the operator minted an empty master"
  -- ... so nothing dialed the standby: it has no new snapshot and its copy is byte for byte what it was
  if (← seedLogCount 0) + (← seedLogCount 1) != seeds0 then return .fail "the standby took a snapshot without a master"
  c.event s!"the standby with no master: partition 0 {(← statusField 0 "phase").getD "?"}, partition 1 {(← statusField 1 "phase").getD "?"}"
  match ← sameAsBeforeLoss c with
  | some why => return .fail why
  | none => return .pass

/-- The user's explicit approval to rebuild the cluster EMPTY under the same CR (RUNBOOK #node-map-lost: no copy,
    "accept a fresh start deliberately"): the operator is stopped, the node map, the history record and the Lease
    (the memory of the old cluster) are deleted, the first build of THIS FlareCluster (its UID) is approved and
    FLARE_NODE_MAP_RESET=1 is set; the operator then starts fresh. Its pods must register with it (flared
    registers once, at its start), so every flared pod and PVC is made new too; the first build then seats empty
    masters, which dial the standby with the same cluster_id. (The `approved=` of the operator's history log is
    the migration approval, a different annotation; a first build needs none.) -/
private def approveEmptyRebuild (c : Ctx) : IO Bool := do
  let op := cfg.operatorName
  discard <| kubectl ["scale", "deployment", op, "-n", hns, "--replicas=0"]
  let down ← waitForCondition "the operator pod is gone" 180 do
    match ← kubectl ["get", "pods", "-n", hns, "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
    | .ok out => return !(out.splitOn "\n").any (·.startsWith op)
    | .error _ => return false
  if !down then return false
  kubectlDelete "configmap" s!"{cfg.name}-node-map" hns
  kubectlDelete "configmap" s!"{cfg.name}-history" hns
  kubectlDelete "lease" s!"{cfg.name}-operator-lease" hns
  approveFirstBuild cfg
  discard <| kubectl ["set", "env", s!"deployment/{op}", "-n", hns, "FLARE_NODE_MAP_RESET=1"]
  c.event "approved: node map, history and Lease deleted, first build of this UID approved, FLARE_NODE_MAP_RESET=1"
  discard <| kubectl ["scale", "deployment", op, "-n", hns, "--replicas=1"]
  if !(← kubectlRolloutStatus s!"deployment/{op}" hns 240) then return false
  -- flared registers with the operator once, at its start: the pods that ran under the old map are unknown to
  -- the fresh operator (nodes=0, no copy of any partition), so the empty rebuild also makes every pod new
  -- (empty PVCs): they register with the fresh operator, every copy reads empty and the first build seats
  -- the masters (RUNBOOK #first-build-exception)
  c.event "the operator is fresh: rebuilding every flared pod and PVC empty so that they register with it"
  loseEveryCopy

/-- Which condition of `waitClusterSettled` did not hold: pods ready, registered, every node Active, a master per
    partition, every node seated as master or slave (a Proxy is not). Named so that a failure says what was missing. -/
private def unsettledBrief : IO String := do
  let numPods := cfg.partitions * cfg.replicas
  let ready := match ← kubectlGetJsonpath "statefulset" s!"{cfg.name}-nodes" cfg.«namespace» "{.status.readyReplicas}" with
    | .ok v => v.toNat?.getD 0
    | .error _ => 0
  let entries := parseNodeSync (← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync")
  let seated := entries.filter fun e => (e.role == 0 || e.role == 1) && e.state == 0
  let conds := [
    (decide (ready < numPods), s!"pods ready {ready}/{numPods}"),
    (decide (entries.length < numPods), s!"registered {entries.length}/{numPods}"),
    (!entries.all (·.state == 0), s!"not Active {(entries.filter (·.state != 0)).length}"),
    (decide (countMasters entries < cfg.partitions), s!"masters {countMasters entries}/{cfg.partitions}"),
    (decide (seated.length < numPods), s!"seated as master or slave {seated.length}/{numPods} (the rest are proxies or not Active)")]
  let unmet := (conds.filter (·.1)).map (·.2)
  return s!"unmet: {if unmet.isEmpty then "none at the last read" else String.intercalate "; " unmet}; nodes={entries.length} masters={countMasters entries}"

/-- H5: the user approves an empty rebuild under the same CR. Empty masters are seated, dial the standby (same
    cluster_id) and the standby HOLDS both partitions: it does not overwrite its copy with them. -/
private def h5 : IO TestResult := do
  let c := ctx "h5-approved-empty-rebuild-holds"
  if (← beforeLossRef.get).1.isEmpty then return .fail (notSetUp "H4 left no record of the copies before the loss")
  let seeds0 := (← seedLogCount 0) + (← seedLogCount 1)
  let hello0 ← partitions.mapM fun p => do return (p, (← statusNat p "last_hello_unix").getD 0)
  if !(← approveEmptyRebuild c) then return .fail (notSetUp "the operator did not come back after the approval")
  if !(← waitClusterSettled cfg 600 10) then
    return .fail (notSetUp s!"the cluster did not settle after the user approved the empty rebuild: {← unsettledBrief} ({← standbyBrief})")
  let log ← kubectlLogsLabel s!"app={cfg.operatorName}" ns 3000
  c.event s!"operator: {(log.splitOn "\n").filter (containsSubstr · "node map: starting fresh") |>.take 1}"
  -- the precondition: an empty master dialed the standby (the standby saw a hello after the approval)
  let dialed ← waitForCondition "an empty master dials the standby (hello received)" 300 do
    let mut ok := true
    for p in partitions do
      ok := ok && ((← statusNat p "last_hello_unix").getD 0) > (hello0.lookup p).getD 0
    return ok
  if !dialed then return .fail (notSetUp s!"no empty master dialed the standby ({← standbyBrief})")
  for p in partitions do
    if !(← waitForCondition s!"partition {p} holds its copy" 480 (heldNow p)) then
      return .fail s!"partition {p} did not hold when its master was rebuilt empty under the same CR ({← standbyBrief})"
    c.event s!"partition {p}: held, reason {← holdReason p}, kind {← holdKind p}"
  -- a hold that came late would still be too late if a seed had already replaced the copy
  IO.sleep 30000
  if (← seedLogCount 0) + (← seedLogCount 1) != seeds0 then
    return .fail "the standby took a snapshot of the rebuilt master by itself"
  let restored0 ← partitions.mapM fun p => do return (p, (← logCount s!"partition {p}: HOLD_COPY restored"))
  match ← sameAsBeforeLoss c with
  | some why => return .fail why
  | none => pure ()
  -- the dumps restarted the follower: from its first status line on it says hold 1 and phase hold for both partitions, before any
  -- hello (the file it read is STANDBY_HOLD; E2E 47994914891 saw `phase=starting hold=0` of partition 1 as the first line of the
  -- restarted process: written before that partition's thread had read the record). Every read of a 20 s window is checked.
  let restarted ← waitForCondition "the restarted follower has restored the hold of every partition from its record" 240 do
    let mut ok := true
    for p in partitions do
      ok := ok && (← logCount s!"partition {p}: HOLD_COPY restored") > (restored0.lookup p).getD 0
    return ok
  if !restarted then return .fail s!"the restarted follower did not restore the hold from STANDBY_HOLD ({← standbyBrief})"
  for _ in List.range 40 do
    for p in partitions do
      let line := (← status p).getD "none"
      if kv line "hold" != some "1" || kv line "phase" != some "hold" then
        return .fail s!"partition {p}: a restarted follower's status is not hold 1 / phase hold: {line.take 400}"
      if !(← fileExists s!"/data/p{p}/STANDBY_HOLD") then return .fail s!"partition {p}: STANDBY_HOLD is gone after the restart"
    IO.sleep 500
  c.event "after the restart every status read of both partitions said hold 1, phase hold; the hold record was restored from its file"
  if (← seedLogCount 0) + (← seedLogCount 1) != seeds0 then
    return .fail "a restarted follower took a snapshot of a held copy"
  for p in partitions do
    if !(← heldNow p) then return .fail s!"partition {p} left the hold by itself after a dump/restart"
    if (← metric p "flare_standby_hold") != some 1 then return .fail s!"partition {p}: the metrics do not say hold 1"
  -- the reset variable is a one-time acceptance: remove it (the operator restarts and loads its map)
  discard <| kubectl ["set", "env", s!"deployment/{cfg.operatorName}", "-n", hns, "FLARE_NODE_MAP_RESET-"]
  discard <| kubectlRolloutStatus s!"deployment/{cfg.operatorName}" hns 240
  discard <| waitClusterSettled cfg 300 10
  return .pass

private def h6 : IO TestResult := do
  let c := ctx "h6-reset-after-rebuild"
  for p in partitions do
    if !(← heldNow p) then return .fail (notSetUp s!"partition {p} is not held (H5 did not leave the hold)")
  -- a seed needs a master that has a position: write to the new cluster first
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "h5" extHost 2 20) then return .fail (notSetUp "the write load did not start")
  IO.sleep 20000
  let some res ← c.stopLoad "h5" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 100 then return .fail (notSetUp s!"only {acked.length} ACKed writes on the new cluster")
  for p in partitions do
    if !(← resetCopy p "e2e-after-rebuild") then return .fail s!"the reset of partition {p} failed"
  let done ← waitForCondition "both partitions take their new snapshots" 600 do
    let mut ok := true
    for p in partitions do
      ok := ok && (← following p) && !(← heldNow p) && (← statusNat p "reset_count").getD 0 ≥ 1
    return ok
  if !done then return .fail s!"the reset did not take new snapshots ({← standbyBrief})"
  match ← equalToMasters c acked with
  | some why => return .fail why
  | none => return .pass

def suite : TestSuite := {
  name := "wal-standby-hold"
  setup := setupDial
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := "H0: both partitions seed once over the dial: the first-seed latch exists, no hold, the metrics show hold 0 and an RPO estimate", run := h0 },
    { name := "H1: a restart during the FIRST seed (throttled, killed mid-transfer) resumes the seed by itself: no hold, no reset, following, the copy equals the master's", run := h1 },
    { name := "H1b: after the first proven seed a restart in the middle of a later re-seed still holds (interrupted_snapshot); the refusals (no reason, not held); only the user's reset seeds, and the copy equals the master's", run := h1b },
    { name := "H2: an unplanned failover (master force-deleted with the delete-override) holds partition 0: copy and seed_count unchanged, the alert metrics are there, the hold survives a restart", run := h2 },
    { name := "H3: the user's reset of the held partition takes a new snapshot: following, hold cleared, the reset recorded, the copy equals the master's", run := h3 },
    { name := "H4: the same CR with every copy lost (PVCs and pods) and no approval: no master is made, nothing dials the standby, its copy is untouched", run := h4 },
    { name := "H5: the user approves an empty rebuild under the same CR: an empty master dials the standby, which holds both partitions and does not overwrite its copy", run := h5 },
    { name := "H6: the user's reset of both partitions takes the new masters' snapshots: equal, every ACKed write on the standby", run := h6 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyHold

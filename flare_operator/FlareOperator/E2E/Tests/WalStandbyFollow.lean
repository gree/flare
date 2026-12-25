/-
  E2E/Tests/WalStandbyFollow.lean — the external standby follower on kind
  (issue flare-wal-standby-replayer, F2; docs/WAL_STANDBY_FOLLOW.md).

  What is real here: a REAL cluster (deployCluster: 1 partition x 2 replicas, rocksdb on a PVC,
  production-like replication, a SMALL WAL archive: 2 MB write buffer, 4 MB archive cap, 60 s TTL)
  under a client-like write load (LoadWriter: every write is recorded with its reply), and ONE
  extra pod, `wal-standby`, that runs the product's own `flared --wal-standby-follow` from the
  flared image. The standby is OUTSIDE the node map: no StatefulSet, no `node` command, the
  operator never contacts it, nothing connects to it. It reaches the master by itself: it asks
  `stats nodes` on the cluster's client Service for the Active master of partition 0 and connects
  out to its 12121 (`repl_sync_wal`, `repl_snapshot`, `stats`).

  The pod's script is a tiny service manager (`while true; flared ...; done`, a pid file, a pause
  file) so a test can kill the follower the way a crash would (SIGKILL), stop it cleanly to read
  its database (`flared --dump-checkpoint` on the data directory) and let it start again, as a
  systemd unit with Restart= does. The follower's state is on an emptyDir that survives the
  container's restarts inside the pod.

  The standby's database is compared with the master's copy (`dump`, key, value) after the load
  has stopped and the standby's cursor has reached the master's position:

  T1  seed and follow: the standby seeds itself with repl_snapshot (STANDBY_STATE `following`,
      seed_count 1), the node map still has the cluster's own two nodes only, and under a
      60 s write load every ACKed write is on the standby with its value (0 missing) and the
      standby's copy equals the master's.
  T2  restart resumes without a re-seed: the follower is SIGKILLed three times under load and
      comes back each time; seed_count and the follower's identity do not change, no fail-closed
      stop is recorded, and the copies are equal afterwards (no write missing, no key extra).
  T3  a PLANNED master switch (F1: the master pod is deleted gracefully under load; the operator's
      ordered handover commits the history continuation) does NOT end the chain: the standby
      reads the continuation evidence (`repl_continuation`), switches to the new master in one
      batch and goes on from the successor's sequence. seed_count does not change, no fail-closed
      stop is recorded, continued_count is +1, the copies are equal and every ACKed write is
      present (no gap, no duplicate, no other chain).
  T4  lsn_purged: the follower is held while the master writes far more than its WAL archive
      holds; when it is let go the master answers lsn_purged, the follower fails closed with
      reason lsn_purged, re-seeds (seed_count +1) and is equal to the master afterwards.
  T5  the standby never became a node: the operator's map still has exactly the cluster's
      nodes, none of them is the standby, and the operator's log never names it.
  T6  a network cut between the standby and the master (packets dropped on every kind node,
      both directions) under write load, kept for 35 s and restored: the cursor does not move
      while cut, seed_count and the identity do not change, no fail-closed stop is recorded,
      the standby catches up from its durable cursor and the copies are equal (0 missing).

  T7  a planned switch the follower did NOT follow to the end (stopped while the master keeps writing,
      started after the handover): its position is behind the old master's last sequence when it
      starts. If the old master (a proxy now) is still there, the follower reads the old chain's
      tail from it (the nodes `stats nodes` names) and continues exactly once with no snapshot; if
      the old pod is already replaced, it HOLDS (behind_old_last) and its copy is untouched until
      the user's reset. Either way it never re-seeds by itself, and ends equal to the new master.
  T8  the follower is SIGKILLed twice around a planned switch (while the old master drains, and
      right after the new one is master): it restarts from its durable state, still continues
      without a snapshot (seed_count unchanged, continued_count +1 once: never twice), and the
      copies are equal with every ACKed write present.

  T9  a handover that ABORTS: the old master is cut from every replica (iptables, as node-ops S8),
      its drain is not clean within Th and the operator commits the rollback map. While the
      rollback is applied the follower must not switch chains (no CONTINUES, no FAIL CLOSED,
      seed_count and its epoch unchanged). After the cut is removed the retried handover
      completes and the follower continues exactly once, with no re-seed, and the copies are
      equal with every ACKed write present.

  An unplanned failover, a crash of the successor and a rebuild leave no continuation evidence
  for the follower either (design-wal-standby-chain §8); they are proved by the cutter tests
  (test_wal_standby_policy, test_storage_rocksdb) and the handover suite (history-continuation).

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyFollow

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

def cfg : ClusterConfig :=
  { name := "walsb", «namespace» := "flare-wal-standby", partitions := 1, replicas := 3,
    debugPod := "debug-wal-standby", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walsb",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    -- a preStop drain window, as in production: a graceful delete of the master makes the
    -- operator promote the replica DURING the window (T3). A force delete does not switch: the
    -- StatefulSet recreates the same pod on its PVC before the operator declares it dead.
    drainSeconds := 60,
    -- F1: a planned master switch is an ordered handover with history continuation (the node
    -- guard refuses the first graceful delete of the master and starts it). Three replicas: the
    -- successor and a remaining replica are both continued, which the handover requires.
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    nodeGuard := true,
    -- a SMALL archive: the size cap binds, so a held follower loses its position (T4)
    extraFlaredConf :=
      "rocksdb-write-buffer-size-mb = 2\nrocksdb-wal-ttl-seconds = 60\nrocksdb-wal-size-limit-mb = 4\nrocksdb-block-cache-size-mb = 64" }

private def ns : String := cfg.«namespace»
private def debugPod : String := cfg.debugPod
private def port : Nat := cfg.flarePort
private def standbyPod : String := "wal-standby"
private def extHost : String := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "wal-standby-follow", test := test }

/-! ## The standby pod -/

/-- The standby's configuration: it finds the master through the client Service (`stats nodes`).
    Requests are bounded; the re-seed pause is short so a test does not wait a minute. -/
private def standbyConf : String := s!"discovery = {extHost}:12121
max_batches = 500
max_response_bytes = 1048576
poll_interval_ms = 100
retry_initial_ms = 500
retry_max_ms = 5000
reseed_min_interval_s = 5
status_interval_s = 2
block_cache_mb = 32
write_buffer_mb = 16
[partition 0]
data_dir = /data/p0
"

/-- A tiny service manager, as `Restart=on-failure` would be: the follower runs in the
    background (its pid is in /data/pid), the exit is logged in /data/exits and it is started
    again unless /data/pause exists. -/
private def standbyScript : String := s!"mkdir -p /data/p0
cat > /data/standby.conf <<EOF
{standbyConf}EOF
while true; do
  if [ -f /data/pause ]; then sleep 1; continue; fi
  flared --wal-standby-follow /data/standby.conf &
  echo $! > /data/pid
  wait $!
  echo \"exit $? $(date +%s)\" >> /data/exits
  sleep 1
done
"

private def indentBlock (s : String) (n : Nat) : String :=
  String.intercalate "\n" (((s.splitOn "\n").filter (· != "")).map fun l => "".pushn ' ' n ++ l)

private def standbyPodYaml (image pull : String) : String := s!"apiVersion: v1
kind: Pod
metadata:
  name: {standbyPod}
  namespace: {ns}
  labels:
    app: wal-standby
spec:
  restartPolicy: Never
  containers:
    - name: standby
      image: {image}
      imagePullPolicy: {pull}
      command: [\"sh\", \"-c\"]
      args:
        - |
{indentBlock standbyScript 10}
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      emptyDir: \{}
"

/-- A command in the standby pod. -/
private def sx (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", ns, "--", "sh", "-c", cmd]

/-- `key=value` of the follower's status line. -/
private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

/-- The follower's last status line (STANDBY_STATUS), `none` = not written yet. -/
private def status : IO (Option String) := do
  match ← sx "cat /data/p0/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (key : String) : IO (Option String) := do
  return (← status).bind fun l => kv l key

private def statusNat (key : String) : IO (Option Nat) := do
  return (← statusField key).bind (·.toNat?)

/-- A field of the durable record (STANDBY_STATE), `none` = no record. -/
private def stateField (key : String) : IO (Option String) := do
  match ← sx "cat /data/p0/STANDBY_STATE 2>/dev/null" with
  | .ok o =>
    return ((o.splitOn "\n").map (·.trim)).findSome? fun l =>
      if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none
  | .error _ => return none

private def seedCount : IO (Option Nat) := do
  return (← stateField "seed_count").bind (·.toNat?)

private def following : IO Bool := do
  return (← stateField "phase") == some "following"

/-- Lines in /data/exits: how many times the follower process ended. -/
private def exitCount : IO Nat := do
  match ← sx "wc -l < /data/exits 2>/dev/null || echo 0" with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- Hold the follower: it is not started again, and the running one is stopped (`TERM`). -/
private def stopStandby : IO Bool := do
  discard <| sx "touch /data/pause; kill -TERM $(cat /data/pid) 2>/dev/null; true"
  waitForCondition "the follower process is gone" 90 do
    match ← sx "kill -0 $(cat /data/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

private def startStandby : IO Unit :=
  discard <| sx "rm -f /data/pause"

/-- How many lines of the container's log (every restart of the follower) contain `s`. -/
private def loggedCount (s : String) : IO Nat := do
  return (((← kubectlLogs standbyPod ns 100000).splitOn "\n").filter (containsSubstr · s)).length

/-- Switches applied, over every restart of the follower process. -/
private def continuesLogged : IO Nat := loggedCount "the chain CONTINUES"

/-- Fail-closed decisions, over every restart of the follower process. -/
private def failclosedLogged : IO Nat := loggedCount "FAIL CLOSED"

/-- The follower's decision lines over every restart (fail-closed reasons, switches, seeds, the old
    chain's tail, state-file advances), last 14: what a failed restart test needs to say why. -/
private def decisionLog : IO String := do
  let keys := ["FAIL CLOSED", "CONTINUES", "seed from", "old chain's tail", "state file is advanced", "FATAL", "cannot"]
  let ls := ((← kubectlLogs standbyPod ns 100000).splitOn "\n").filter fun l => keys.any (containsSubstr l ·)
  return " | ".intercalate (ls.drop (ls.length - 14))

/-- A crash: SIGKILL, no clean stop. The pod's script starts it again. -/
private def killStandby : IO Unit :=
  discard <| sx "kill -9 $(cat /data/pid) 2>/dev/null; true"

/-! ## HOLD_COPY (STANDBY-RESEED-POLICY)

A follower that can no longer prove its copy is the one it followed does not take a snapshot by itself: it HOLDS
the copy (nothing applied, seed_count unchanged, `hold=1` in the status) and waits for the user's reset. The
tests that used to wait for the automatic re-seed now check the hold and then do what the operator does. -/

private def heldNow : IO Bool := do
  return (← statusField "hold") == some "1"

/-- The user's reset of partition 0 (`flared --wal-standby-reset`): the only way a held copy is replaced. -/
private def resetCopy (reason : String) : IO Bool := do
  match ← sx s!"flared --wal-standby-reset /data/standby.conf 0 {reason} 2>&1" with
  | .ok o =>
    IO.println s!"  reset: {o.trim.replace "\n" " | "}"
    return true
  | .error e =>
    IO.eprintln s!"# the reset command failed: {e.trim.take 400}"
    return false

/-- The follower must HOLD (the copy untouched: seed_count `seed0`, still held after a pause longer than the
    re-seed interval), then the user's reset starts the new snapshot. `none` = done, else what is wrong. -/
private def holdThenReset (c : Ctx) (seed0 : Nat) (reason : String) : IO (Option String) := do
  if !(← waitForCondition "the standby holds its copy" 300 heldNow) then
    return some s!"the follower did not hold (status {(← status).getD "none"})"
  let held := (← statusField "hold_reason").getD "-"
  c.event s!"HOLD_COPY: reason {held}, kind {(← statusField "hold_kind").getD "-"}, cursor {(← statusNat "cursor").getD 0}"
  IO.sleep 15000
  if (← seedCount) != some seed0 || !(← heldNow) then
    return some s!"the held follower changed its copy or left the hold by itself (seed_count {seed0} -> {(← seedCount)}, status {(← status).getD "none"})"
  if (← statusField "phase") != some "hold" then
    return some s!"the held follower's phase is not `hold`: {(← status).getD "none"}"
  if !(← resetCopy reason) then return some "the reset command failed"
  return none

/-! ## The cluster -/

private def statsOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'stats\\r\\n' | nc -w 3 {ip} {port}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (ip key : String) : IO (Option Nat) := do
  return (← statsOf ip).bind fun o => (statOf o key).bind (·.toNat?)

/-- The master's stats lines that say whether something pins the WAL archive (a serve pin, an open attach window, a WAL pin) and
how big the live WAL / archive is: dumped when T4's archive did not roll over, so the failure shows whether a pin is held. -/
private def pinStatsDump (ip : String) : IO String := do
  let some o ← statsOf ip | return "(the master's stats could not be read)"
  let wanted := ["snapshot_serve_pins_held", "snapshot_serve_pin_seconds", "seed_attach_open", "seed_attach_timeout_total",
    "rocksdb_snapshot_serving", "wal_pin_", "rocksdb_live_wal_bytes", "wal_archive", "archive"]
  let lines := (o.splitOn "\n").map String.trimRight |>.filter fun l => wanted.any (containsSubstr l ·)
  return if lines.isEmpty then "(no matching stats lines)" else String.intercalate "; " (lines.map fun l => (l.replace "STAT " ""))

/-- (master pod, master ip) of partition 0 in the operator's map. -/
private def master : IO (Option (String × String)) := do
  let sync ← operatorTcpCmd debugPod ns cfg.operatorName cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) 0 with
  | none => return none
  | some f =>
    let pod := podOfFqdn f
    match ← getPodIp pod ns with
    | some ip => return some (pod, ip)
    | none => return none

/-- Every key and value of a database in the `dump` framing (the master's `dump` and
    `flared --dump-checkpoint` frame alike): `none` = no END (not a complete dump). -/
private def parseDump (out : String) : Option (List (String × String)) := Id.run do
  let mut acc : List (String × String) := []
  let mut pending : Option String := none
  let mut ended := false
  for raw in out.splitOn "\n" do
    let l := (raw.replace "\r" "").trim
    match pending with
    | some k =>
      acc := (k, l) :: acc
      pending := none
    | none =>
      if l.startsWith "VALUE " then pending := ((l.splitOn " ").drop 1).head?
      else if l == "END" then ended := true
  return if ended then some acc.reverse else none

/-- The standby's copy, read from its files while the follower is held. -/
private def standbyCopy : IO (Option (List (String × String))) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", ns, "--", "sh", "-c",
      "flared --dump-checkpoint /data/p0/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

/-- (missing on the standby or another value, extra on the standby) -/
private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

/-- The standby has applied everything the master has: its cursor reached the master's position
    and it is following. -/
private def waitCaughtUp (timeoutSec : Nat) : IO Bool :=
  waitForCondition "the standby at the master's position" timeoutSec do
    match ← master with
    | none => return false
    | some (_, ip) =>
      let head := (← statNat ip "rocksdb_latest_sequence_number").getD 0
      let cursor := (← statusNat "cursor").getD 0
      let phase := (← statusField "phase").getD "?"
      return head > 0 && cursor ≥ head && phase == "following"

/-- After a load has stopped: the standby catches up, is held, and its database is compared
    with the master's copy; the follower is started again. `none` = the two copies are equal
    and every ACKed write is on the standby; otherwise what is wrong. -/
private def verifyEqual (c : Ctx) (acked : List WriteRec) : IO (Option String) := do
  if !(← waitCaughtUp 300) then
    return some s!"the standby did not reach the master's position (status: {(← status).getD "none"})"
  if !(← stopStandby) then return some "the follower did not stop"
  let copy ← standbyCopy
  startStandby
  let some (_, mIp) ← master | return some (unobservable "no master in the operator's map")
  let some mCopy ← c.ownCopy mIp | return some (unobservable "the master's copy could not be read")
  let some sCopy := copy | return some (unobservable "the standby's database could not be read")
  let (missing, extra) := diffCopies mCopy sCopy
  let lost := missingAcks acked sCopy
  c.event s!"copies: master {mCopy.length} keys, standby {sCopy.length} keys; missing on the standby {missing}, extra on the standby {extra}; ACKed writes {acked.length}, missing {lost.length}"
  if !lost.isEmpty then
    return some s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  if missing != 0 || extra != 0 then
    return some s!"the standby's copy differs from the master's: {missing} missing or with another value, {extra} extra"
  return none

private def waitFollowing (what : String) (timeoutSec : Nat) : IO Bool :=
  waitForCondition what timeoutSec do
    return (← following) && (← statusField "phase") == some "following"

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-! ## Tests -/

private def t1 : IO TestResult := do
  let c := ctx "t1-seed-and-follow"
  if !(← waitFollowing "the standby seeded and following" 300) then
    return .fail s!"the standby did not seed (state {(← stateField "phase").getD "none"}, status {(← status).getD "none"})"
  match ← seedCount with
  | some 1 => pure ()
  | other => return .fail s!"seed_count is {other}, expected 1 after the first seed"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t1" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 60000
  let some res ← c.stopLoad "t1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 500 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none =>
    if (← seedCount) != some 1 then return .fail "the follower re-seeded although nothing changed"
    return .pass

private def t2 : IO TestResult := do
  let c := ctx "t2-restart-resumes"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  let some seed0 ← seedCount | return .fail "no durable record"
  let inc0 ← stateField "local_incarnation"
  let epoch0 ← stateField "epoch"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t2" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  for i in [0:3] do
    IO.sleep 15000
    let exits0 ← exitCount
    killStandby
    c.event s!"follower killed (SIGKILL) #{i + 1}"
    let back ← waitForCondition "the follower ran again" 90 do
      return (← exitCount) > exits0 && (← statusField "phase") == some "following"
    if !back then
      discard <| c.stopLoad "t2" 2
      return .fail s!"the follower did not come back after kill #{i + 1} (status {(← status).getD "none"})"
  IO.sleep 15000
  let some res ← c.stopLoad "t2" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none =>
    if (← seedCount) != some seed0 then
      return .fail s!"a restart re-seeded: seed_count {seed0} -> {(← seedCount)}"
    if (← stateField "local_incarnation") != inc0 || (← stateField "epoch") != epoch0 then
      return .fail "the follower's identity changed across the restarts"
    let fc := (← statusNat "failclosed_count").getD 0
    if fc != 0 then
      return .fail s!"the restarted follower failed closed {fc} time(s) (reason {(← statusField "failclosed_reason").getD "?"})"
    return .pass

/-- A planned switch: graceful deletes of the master repeated until the node guard lets the pod go
    (the first is refused and starts the ordered handover), then the new master and a settled
    cluster. `false` = the master did not move. -/
private def plannedSwitch (c : Ctx) (m0 : String) : IO Bool := do
  let uid0 ← match ← kubectlGetJsonpath "pod" m0 ns "{.metadata.uid}" with
    | .ok o => pure o.trim | .error _ => pure ""
  c.event s!"the master {m0} is deleted gracefully (the node guard starts the handover; preStop drain {cfg.drainSeconds} s)"
  let gone ← waitForCondition s!"the master {m0} is deleted after its handover" 300 do
    discard <| kubectl ["delete", "pod", m0, "-n", ns, "--wait=false"]
    match ← kubectlGetJsonpath "pod" m0 ns "{.metadata.uid}" with
    | .ok o => return o.trim != uid0
    | .error _ => return true
  if !gone then return false
  let moved ← waitForCondition "another pod is the master" 300 do
    match ← master with
    | some (p, _) => return p != m0
    | none => return false
  if moved then discard <| waitClusterSettled cfg
  return moved

private def t3 : IO TestResult := do
  let c := ctx "t3-planned-switch"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  let some seed0 ← seedCount | return .fail "no durable record"
  let cont0 := (← statusNat "continued_count").getD 0
  let fc0 := (← statusNat "failclosed_count").getD 0
  let some (m0, _) ← master | return .fail (notSetUp "no master in the operator's map")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t3" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 20000
  let moved ← plannedSwitch c m0
  IO.sleep 30000
  let some res ← c.stopLoad "t3" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if !moved then
    return .fail (notSetUp s!"the master did not move away from {m0}: no planned switch happened")
  -- the chain CONTINUES: no new snapshot, one continuation, nothing failed closed
  let continued ← waitForCondition "the standby continued on the new master" 300 do
    return (← following) && (← statusNat "continued_count").getD 0 > cont0 && (← statusField "phase") == some "following"
  if !continued then
    return .fail s!"the standby did not continue after the planned switch (seed_count {seed0} -> {(← seedCount)}, continued_count {cont0} -> {(← statusNat "continued_count")}, status {(← status).getD "none"})"
  if (← seedCount) != some seed0 then
    return .fail s!"a planned switch re-seeded: seed_count {seed0} -> {(← seedCount)} (reason {(← statusField "failclosed_reason").getD "-"})"
  if (← statusNat "continued_count") != some (cont0 + 1) then
    return .fail s!"continued_count is {(← statusNat "continued_count")}, expected {cont0 + 1}"
  if (← statusNat "failclosed_count").getD 0 != fc0 then
    return .fail s!"the standby failed closed during a planned switch (reason {(← statusField "failclosed_reason").getD "-"})"
  c.event s!"continued: hid {(← statusField "continued_hid").getD "-"}"
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

/-- One paced stream of sets on `ip`: `ticks` ticks of 100 ms, `perTick` sets each. -/
private def streamWindow (ip pfx : String) (start perTick ticks : Nat) : IO Nat := do
  let awk := "awk -v s=" ++ toString start ++ " -v n=" ++ toString perTick ++ " -v t=" ++ toString ticks
    ++ " -v p=" ++ pfx
    ++ " 'BEGIN{k=s; for(i=0;i<t;i++){for(j=0;j<n;j++){printf \"set %s%d 0 0 16\\r\\n%016d\\r\\n\", p, k%200000, k; k++}; fflush(); system(\"sleep 0.1\")}}'"
  let cmd := "(" ++ awk ++ "; sleep 3) | nc -w 40 " ++ ip ++ " " ++ toString port ++ " | grep -c STORED"
  let secs := ticks / 10 + 60
  match ← hostCmd "timeout" ["-k", "5", toString secs, "kubectl", "exec", debugPod, "-n", ns, "--", "sh", "-c", cmd] with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- The master no longer serves `cursor`: asked without an identity it answers lsn_purged. -/
private def purged (ip : String) (cursor : Nat) : IO Bool := do
  match ← execInDebugPod debugPod ns s!"printf 'repl_sync_wal {cursor} - - 1 1\\r\\n' | nc -w 5 {ip} {port}" with
  | .ok o => return containsSubstr o "lsn_purged"
  | .error _ => return false

private def t4 : IO TestResult := do
  let c := ctx "t4-lsn-purged"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 120) then return .fail (notSetUp "the standby is not at the master's position")
  let some seed0 ← seedCount | return .fail "no durable record"
  let cursor0 := (← statusNat "cursor").getD 0
  if cursor0 == 0 then return .fail (notSetUp "the follower has no cursor")
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  -- hold the follower, then write far more than the archive holds
  if !(← stopStandby) then return .fail "the follower did not stop"
  let mut isPurged := false
  for round in [0:6] do
    if !isPurged then
      let ts ← (List.range 4).mapM fun i =>
        IO.asTask (streamWindow mIp (String.singleton (Char.ofNat (97 + i))) 0 500 100)
      let mut stored := 0
      for t in ts do
        stored := stored + (match ← IO.wait t with | .ok v => v | .error _ => 0)
      c.event s!"round {round + 1}: {stored} STORED while the follower is held at {cursor0}"
      -- the archive is looked at every 30 s (60 s TTL)
      for _ in [0:4] do
        if !isPurged then
          IO.sleep 15000
          isPurged ← purged mIp cursor0
  if !isPurged then
    let pins ← pinStatsDump mIp
    c.event s!"master pin stats at the failed precondition: {pins}"
    startStandby
    return .fail (notSetUp s!"the master still serves the follower's position {cursor0} after the writes: the archive did not roll over; master stats: {pins}")
  startStandby
  if let some why ← holdThenReset c seed0 "e2e-lsn-purged" then return .fail why
  let reseeded ← waitForCondition "the standby re-seeded after lsn_purged" 480 do
    return (← following) && (← seedCount).getD 0 > seed0 && (← statusField "phase") == some "following"
  if !reseeded then
    return .fail s!"the standby did not re-seed (seed_count {seed0} -> {(← seedCount)}, status {(← status).getD "none"})"
  let reason := (← statusField "failclosed_reason").getD "-"
  c.event s!"fail-closed reason: {reason}"
  if reason != "lsn_purged" then return .fail s!"the follower stopped for `{reason}`, expected lsn_purged"
  match ← verifyEqual c [] with
  | some why => return .fail why
  | none => return .pass

private def t5 : IO TestResult := do
  let sync ← operatorTcpCmd debugPod ns cfg.operatorName cfg.operatorPort "node sync"
  let entries := parseNodeSync sync
  let some ip ← getPodIp standbyPod ns | return .fail (notSetUp "the standby pod has no IP")
  if entries.length != cfg.partitions * cfg.replicas then
    return .fail s!"the operator's map has {entries.length} node(s), expected {cfg.partitions * cfg.replicas}:\n{sync.take 400}"
  if entries.any (isStandbyEntry · standbyPod ip) || namesIp sync ip || namesPod sync standbyPod then
    return .fail s!"the standby ({standbyPod}, {ip}) is in the operator's map:\n{sync.take 400}"
  let opLog ← kubectlLogsLabel s!"app={cfg.operatorName}" ns 5000
  if namesPod opLog standbyPod || namesIp opLog ip then
    return .fail "the operator's log names the standby"
  return .pass

/-- T6: the network between the standby and the master is cut under write load, kept cut for a
    while and restored. The follower must not re-seed: it keeps its durable cursor, retries,
    and catches up from it. (The cut is shorter than the archive's TTL on purpose: the position
    must still be served when the network is back, otherwise a re-seed would be the right answer.) -/
private def t6 : IO TestResult := do
  let c := ctx "t6-network-cut-resumes"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  if !(← waitCaughtUp 120) then return .fail (notSetUp "the standby is not at the master's position")
  let some seed0 ← seedCount | return .fail "no durable record"
  let inc0 ← stateField "local_incarnation"
  let epoch0 ← stateField "epoch"
  let fc0 := (← statusNat "failclosed_count").getD 0
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let some sIp ← getPodIp standbyPod ns | return .fail (notSetUp "the standby pod has no IP")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t6" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  let rules := podCutRules (← kindNodes) sIp mIp
  match ← installCuts rules with
  | .error (why, done) =>
    removeCuts done
    discard <| c.stopLoad "t6" 2
    return .fail (notSetUp s!"the network cut could not be installed: {why}")
  | .ok _ => pure ()
  c.event s!"network cut: standby {sIp} <-> master {mIp} (both directions, every node)"
  IO.sleep 5000
  let cursorCut := (← statusNat "cursor").getD 0
  let headCut := (← statNat mIp "rocksdb_latest_sequence_number").getD 0
  IO.sleep 30000
  let cursorEnd := (← statusNat "cursor").getD 0
  let headEnd := (← statNat mIp "rocksdb_latest_sequence_number").getD 0
  let mut hits := 0
  for r in rules do
    hits := hits + (← cutCounter r).getD 0
  removeCuts rules
  c.event s!"network restored: cursor {cursorCut} -> {cursorEnd} while cut, master position {headCut} -> {headEnd}, {hits} packet(s) dropped"
  -- the cut was real: packets were dropped, the master moved on, the standby could not follow
  if hits == 0 then
    discard <| c.stopLoad "t6" 2
    return .fail (notSetUp "the cut dropped no packet: it was not on the standby's path")
  if headEnd <= cursorEnd then
    discard <| c.stopLoad "t6" 2
    return .fail (notSetUp s!"the master did not move ahead of the standby during the cut (cursor {cursorEnd}, master {headEnd})")
  if cursorEnd > cursorCut + 1000 then
    discard <| c.stopLoad "t6" 2
    return .fail (notSetUp s!"the standby still advanced during the cut ({cursorCut} -> {cursorEnd})")
  IO.sleep 15000
  let some res ← c.stopLoad "t6" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  -- caught up from the durable cursor, no re-seed, same identity, no fail-closed stop
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none =>
    if (← seedCount) != some seed0 then
      return .fail s!"the network cut caused a re-seed: seed_count {seed0} -> {(← seedCount)}"
    if (← stateField "local_incarnation") != inc0 || (← stateField "epoch") != epoch0 then
      return .fail "the follower's identity changed across the network cut"
    let fc := (← statusNat "failclosed_count").getD 0
    if fc != fc0 then
      return .fail s!"the network cut made the follower fail closed ({fc0} -> {fc}, reason {(← statusField "failclosed_reason").getD "?"})"
    return .pass

/-- T7: the follower is held (not following the old master to its end) across a planned switch. -/
private def t7 : IO TestResult := do
  let c := ctx "t7-behind-old-last"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  let some seed0 ← seedCount | return .fail "no durable record"
  let cont0 := (← statusNat "continued_count").getD 0
  let some (m0, _) ← master | return .fail (notSetUp "no master in the operator's map")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t7" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 10000
  -- held: the old master keeps writing, the follower's position falls behind its last sequence
  if !(← stopStandby) then return .fail "the follower did not stop"
  -- the status counters live in the follower's memory and restart at 0: the log is the evidence
  let contLog0 ← continuesLogged
  IO.sleep 10000
  let moved ← plannedSwitch c m0
  startStandby
  IO.sleep 15000
  let some res ← c.stopLoad "t7" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if !moved then return .fail (notSetUp s!"the master did not move away from {m0}")
  -- Two safe outcomes, decided by timing: the old master (a proxy now) is still there when the follower
  -- starts, so it reads the old tail and continues exactly once; or the old pod is already replaced, the tail
  -- is unreadable, and it HOLDS (behind_old_last) with its copy untouched until the user's reset. Never a
  -- snapshot by itself.
  let outcome ← waitForCondition "the follower continued or holds" 300 do
    return ((← following) && (← continuesLogged) > contLog0) || (← heldNow)
  if !outcome then
    return .fail s!"the follower that was behind neither continued nor held (status {(← status).getD "none"})"
  if (← heldNow) then
    c.event s!"the old tail was not readable when the follower started: it holds ({(← statusField "hold_reason").getD "-"})"
    if (← continuesLogged) != contLog0 then
      return .fail "the follower continued and then held"
    if let some why ← holdThenReset c seed0 "e2e-behind-old-last" then return .fail why
    if !(← waitForCondition "the standby following after the user's reset" 300 do
        return (← following) && (← seedCount).getD 0 > seed0) then
      return .fail s!"the user's reset did not take a new snapshot (status {(← status).getD "none"})"
  else
    c.event "the follower read the old master's tail and continued"
    if (← continuesLogged) != contLog0 + 1 then
      return .fail s!"the chain continued {(← continuesLogged) - contLog0} times (exactly once expected)"
    if (← seedCount).getD 0 != seed0 then
      return .fail s!"the follower took a snapshot (seed_count {seed0} -> {(← seedCount)})"
  let _ := cont0
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

/-- T8: the follower is SIGKILLed around a planned switch. -/
private def t8 : IO TestResult := do
  let c := ctx "t8-restart-around-switch"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  let some seed0 ← seedCount | return .fail "no durable record"
  let some epoch0 ← stateField "epoch" | return .fail "no durable epoch"
  -- the counters in the status line live in the follower's memory and start
  -- at 0 after each kill: the durable state and the container's log (which
  -- keeps every restart's lines) are the evidence here
  let cont0 ← continuesLogged
  let fc0 ← failclosedLogged
  let some (m0, _) ← master | return .fail (notSetUp "no master in the operator's map")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t8" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  -- a kill while the old master drains, a second right after the new master is in the map
  let killer ← IO.asTask do
    IO.sleep 8000
    killStandby
  let moved ← plannedSwitch c m0
  killStandby
  discard <| IO.wait killer
  IO.sleep 30000
  let some res ← c.stopLoad "t8" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if !moved then return .fail (notSetUp s!"the master did not move away from {m0}")
  let continued ← waitForCondition "the standby continued on the new master" 300 do
    return (← following) && (← stateField "epoch") != some epoch0 && (← statusField "phase") == some "following"
  if !continued then
    return .fail s!"the standby did not continue after the restarts (seed_count {seed0} -> {(← seedCount)}, epoch {epoch0} -> {(← stateField "epoch")}, FAIL CLOSED lines {fc0} -> {(← failclosedLogged)}, status {(← status).getD "none"}; decisions: {← decisionLog}"
  if (← seedCount) != some seed0 then
    return .fail s!"a restart around a planned switch re-seeded: seed_count {seed0} -> {(← seedCount)} (FAIL CLOSED lines {fc0} -> {(← failclosedLogged)}); decisions: {← decisionLog}"
  if (← continuesLogged) != cont0 + 1 then
    return .fail s!"the switch was applied {(← continuesLogged) - cont0} time(s) (expected exactly once: never twice)"
  if (← failclosedLogged) != fc0 then
    return .fail s!"the restarted follower failed closed ({(← failclosedLogged) - fc0} FAIL CLOSED line(s); decisions: {← decisionLog}"
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none => return .pass

/-- T9: a handover that ABORTS (the old master cut from every replica, so its drain is not clean
    within Th, and the operator commits the rollback map) leaves no continuation evidence: the
    follower must not switch chains on it. It keeps following the old master's chain (no CONTINUES
    line, no FAIL CLOSED, seed_count unchanged) while the rollback map is applied; after the cut
    is removed the retried handover completes and the follower continues exactly once; the copies
    are equal with every ACKed write present. -/
private def t9 : IO TestResult := do
  let c := ctx "t9-abort-rollback"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  let some seed0 ← seedCount | return .fail "no durable record"
  let some epoch0 ← stateField "epoch" | return .fail "no durable epoch"
  let cont0 ← continuesLogged
  let fc0 ← failclosedLogged
  let some (m0, mip) ← master | return .fail (notSetUp "no master in the operator's map")
  let peers := (← getPodIps s!"cluster={cfg.name}" ns).filter (· != mip)
  if peers.isEmpty then return .fail (notSetUp "no replica pod IPs")
  let nodes ← kindNodes
  let rules := peers.foldl (fun acc ip => acc ++ podCutRules nodes mip ip) []
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t9" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  let opLogs := fun (_ : Unit) => kubectlLogsLabel s!"app={cfg.operatorName}" ns 20000
  match ← installCuts rules with
  | .error (why, part) =>
    removeCuts part
    discard <| c.stopLoad "t9" 2
    return .fail (notSetUp s!"could not cut the master from its replicas: {why}")
  | .ok installed =>
    c.event s!"cut {mip} <-> {peers}; deleting the master {m0} (the node guard starts the handover)"
    -- one graceful delete: the node guard refuses it and starts the handover
    discard <| kubectl ["delete", "pod", m0, "-n", ns, "--wait=false"]
    let rollbackVersion := fun (l : String) =>
      ((l.splitOn "aborted map committed as v").drop 1).head?.bind fun rest =>
        (rest.takeWhile Char.isDigit).toNat?
    let aborted ← waitForCondition "the handover aborted from draining on Th and its rollback map was committed" 120 do
      let l ← opLogs ()
      return containsSubstr l "demoting map committed as v" && containsSubstr l "draining -> aborted"
        && containsSubstr l "not drained within" && (rollbackVersion l).isSome
    let vBack := rollbackVersion (← opLogs ())
    let applied ← match vBack with
      | none => pure false
      | some v => waitForCondition s!"the rollback map v{v} is applied by the old master" 60 do
          return ((← statNat mip "node_map_version").getD 0) >= v
    -- the abort window: give the follower time to see the rollback before the cut is removed
    IO.sleep 15000
    let contAbort ← continuesLogged
    let fcAbort ← failclosedLogged
    let seedAbort ← seedCount
    let epochAbort ← stateField "epoch"
    removeCuts installed
    c.event s!"aborted={aborted}, rollback v{vBack} applied by the old master={applied}; during the abort: CONTINUES {cont0} -> {contAbort}, FAIL CLOSED {fc0} -> {fcAbort}, seed_count {seed0} -> {seedAbort}, epoch {epoch0} -> {epochAbort}; cut removed"
    if !aborted || !applied then
      discard <| c.stopLoad "t9" 2
      return .fail (notSetUp s!"the forced abort was not produced (aborted from draining on Th={aborted}, rollback v{vBack} applied={applied})")
    if contAbort != cont0 then
      discard <| c.stopLoad "t9" 2
      return .fail s!"the follower switched chains on an ABORTED handover ({contAbort - cont0} CONTINUES line(s) before the retry)"
    if seedAbort != some seed0 || fcAbort != fc0 then
      discard <| c.stopLoad "t9" 2
      return .fail s!"the follower re-seeded or failed closed during the abort (seed_count {seed0} -> {seedAbort}, FAIL CLOSED {fc0} -> {fcAbort})"
    if epochAbort != some epoch0 then
      discard <| c.stopLoad "t9" 2
      return .fail s!"the follower's chain changed during the abort: epoch {epoch0} -> {epochAbort}"
    -- the retry continues the history only when the successor follows the old master's WAL
    -- again (the cut disconnected it): wait for every replica to follow before the retry
    let rejoined ← waitForCondition "every replica follows the old master's WAL again" 180 do
      let mut ok := true
      for ip in peers do
        let st := (← statsOf ip).bind (statOf · "repl_follow_state")
        ok := ok && st == some "following"
      return ok
    let moved ← plannedSwitch c m0
    IO.sleep 30000
    let some res ← c.stopLoad "t9" 2 | return .fail (unobservable "the load's log could not be read")
    let acked := ackedOf res
    if !moved then return .fail (notSetUp s!"the retried handover did not move the master away from {m0}")
    -- what the retry was: a continued history (the new master's epoch reason) or not
    let some (_, nip) ← master | return .fail (unobservable "no master after the retry")
    let reason := (← statsOf nip).bind (statOf · "rocksdb_source_epoch_reason")
    c.event s!"replicas following again before the retry={rejoined}; the new master's epoch reason {reason}"
    let settled ← waitForCondition "the standby follows the new master's chain (or holds its copy)" 300 do
      return ((← following) && (← stateField "epoch") != some epoch0 && (← statusField "phase") == some "following") || (← heldNow)
    if !settled then
      return .fail s!"the standby is not following the new master after the retry (seed_count {seed0} -> {(← seedCount)}, FAIL CLOSED {fc0} -> {(← failclosedLogged)}, status {(← status).getD "none"})"
    if reason == some "continued" then
      -- a continued retry: the chain continues exactly once, no re-seed, no hold
      if (← heldNow) then
        return .fail s!"the follower held its copy on a continued handover (hold_reason {(← statusField "hold_reason").getD "-"})"
      if (← seedCount) != some seed0 then
        return .fail s!"the retried (continued) handover re-seeded: seed_count {seed0} -> {(← seedCount)}"
      if (← continuesLogged) != cont0 + 1 then
        return .fail s!"the switch was applied {(← continuesLogged) - cont0} time(s) (expected exactly once, after the retry)"
      if (← failclosedLogged) != fc0 then
        return .fail s!"the follower failed closed around the abort and a continued retry ({(← failclosedLogged) - fc0} FAIL CLOSED line(s))"
    else
      -- the retry did not continue the history (e.g. the successor had not rejoined): the
      -- follower must NOT continue (no evidence) and re-seeds, fail closed
      if !rejoined then
        c.event "the replicas had not rejoined: the retry is a handover without continuation"
      if (← continuesLogged) != cont0 then
        return .fail s!"the follower continued on a handover without continuation (epoch reason {reason})"
      -- the copy is held, not replaced by itself: seed_count unchanged until the user's reset
      if let some why ← holdThenReset c seed0 "e2e-no-continuation" then return .fail why
      if !(← waitForCondition "the standby follows the new master after the reset" 480 do
          return (← following) && (← seedCount).getD 0 > seed0 && (← statusField "phase") == some "following" && !(← heldNow)) then
        return .fail s!"the standby did not take a new snapshot after the reset (status {(← status).getD "none"})"
    match ← verifyEqual c acked with
    | some why => return .fail why
    | none => return .pass

def suite : TestSuite := {
  name := "wal-standby-follow"
  setup := do
    cleanupCluster cfg
    deployCluster cfg
    discard <| waitClusterSettled cfg
    let (image, pull) ← standbyImage cfg
    match ← kubectlApplyStdin (standbyPodYaml image pull) with
    | .ok _ => pure ()
    | .error e => throw (IO.userError s!"the standby pod could not be created: {e.take 300}")
    if !(← kubectlWaitReady s!"pod/{standbyPod}" ns 180) then
      throw (IO.userError "the standby pod did not become Ready")
    -- which build follows: the OS and every shared library the follower needs (a single
    -- binary needs only glibc; the cluster image also names its librocksdb)
    let osr ← kubectl ["exec", standbyPod, "-n", ns, "--", "sh", "-c",
      "grep PRETTY_NAME /etc/os-release; ldd \"$(command -v flared)\" | sed 's/ (0x.*//'; true"]
    IO.println s!"  standby image {image}: {(match osr with | .ok o => o | .error e => e).trim.replace "\n" " | "}"
  onFailure := do
    dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
    IO.eprintln s!"# standby status: {(← status).getD "none"}"
    IO.eprintln s!"# standby state: {(← sx "cat /data/p0/STANDBY_STATE 2>&1; echo; cat /data/exits 2>&1").toOption.getD ""}"
    -- the periodic status line floods the tail; the decisions (FAIL CLOSED,
    -- CONTINUES, re-seed, restarts) are the other lines
    let full ← kubectlLogs standbyPod ns 20000
    let decisions := (full.splitOn "\n").filter (fun l => (l.splitOn "-run] standby partition=").length ≤ 1)
    IO.eprintln s!"# standby log (without the periodic status line, last 150): {"\n".intercalate (decisions.drop (decisions.length - 150))}"
    IO.eprintln s!"# standby log (tail 40): {(← kubectlLogs standbyPod ns 40)}"
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster cfg
  tests := [
    { name := "T1: the standby seeds with repl_snapshot and follows under load: every ACKed write is on it (0 missing) and its copy equals the master's", run := t1 },
    { name := "T2: the follower is killed (SIGKILL) under load: it resumes from its durable cursor without a re-seed and the copies are equal", run := t2 },
    { name := "T3: a planned master switch (ordered handover) does not end the chain: the standby continues on the new master without a snapshot, the copies are equal (0 missing)", run := t3 },
    { name := "T4: lsn_purged: the held follower finds its position purged, fails closed, re-seeds and is equal to the master", run := t4 },
    { name := "T5: the standby never became a node: it is not in the operator's map and the operator never names it", run := t5 },
    { name := "T6: the network between the standby and the master is cut under load and restored: no re-seed, the standby catches up from its durable cursor, the copies are equal (0 missing)", run := t6 },
    { name := "T7: a follower that was behind at a planned switch continues once from the old master's tail, or holds until the user's reset when the tail is gone; never a snapshot by itself; equal to the new master", run := t7 },
    { name := "T8: the follower is killed around a planned switch: it still continues without a snapshot, exactly once, and the copies are equal (0 missing)", run := t8 },
    { name := "T9: a handover that aborts and rolls back (master cut from its replicas) never continues the follower's chain; the retried handover continues it exactly once, no re-seed, the copies are equal (0 missing)", run := t9 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyFollow

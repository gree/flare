/-
  E2E/Tests/WalStandbyCaps.lean — the server-side caps for EXTERNAL followers, shown with the
  real follower (issue flare-wal-standby-boundary; src/lib/external_follower.h,
  docs/WAL_STANDBY_FOLLOW.md).

  The cluster is the one of wal-standby-follow (1 partition x 2 replicas, rocksdb on a PVC), and
  two extra pods run the product's own `flared --wal-standby-follow`: `wal-cap-a` and `wal-cap-b`.
  Neither is in the node map. Their pod addresses and the caps come from the FlareCluster CR
  (issue flare-cr-external-follower-peers), NOT from `extraFlaredConf`: both pods are created
  first (held by a pause file, so the addresses are known), then the cluster is deployed with

      spec.externalFollower:
        peers: [<A>, <B>]
        maxFollowers: 1
        walMaxBatches: 100            (the follower itself asks for 500)
        snapshotMaxConcurrent: 1
        snapshotBwlimitKbps: 1024     (KB/s)

  and the OPERATOR writes the external-follower-* lines into extra.conf (the CR carries a rocksdb
  block, so the operator owns the file) and SIGHUPs the pods.

  T0  the operator's extra.conf carries the lines from the CR, the master exports the per-follower
      series of both configured peers (ever_contacted 0) and the chart's externalFollower alert
      rules render (scripts/tests/test_helm_external_follower_*.py, run by the CI job).
  T10 (last) a change of the CR (maxFollowers 1 -> 2 -> 1) reaches the mounted extra.conf and
      flared's reload without recreating any pod (same UIDs, restartCount 0).

  T1  snapshot bandwidth: about 20 MB are written to the master first, then follower A is let go.
      It seeds with repl_snapshot; the master's per-follower stats give the bytes and the seconds
      of that serve, and bytes / seconds stays within the cap (measured, logged).
  T2  per-response cap: A is held, ~4000 sets are written (more than 100 batches by far), A is let
      go. It catches up with 0 missing / 0 extra keys, in at least backlog/(2 x cap) responses
      (the master's wal_requests for A), although it asks for 500 per request. While it was held
      its last-contact age grew.
  T3  the per-follower stats: cursor_lsn, source_lsn, lag, last_contact_age_sec, wal_requests,
      snapshot_count, snapshot_bytes of A are present and agree with the follower's own status.
  T4  max-followers: B is let go for the same partition. The master refuses it
      (external_follower.<B>.wal_refused grows), B never follows, while A keeps following under a
      write load (cursor advances, same identity, no fail-closed stop, copies equal).
  T5  in-cluster replicas are unaffected: the replica's follow state is `following` at the
      master's position, no reconstruction started since the suite began, the operator logged no
      repair, and the replica is not an external follower record.

  T6  never-contacted peers: B (refused, never made contact) is exported with ever_contacted 0
      and a contact age; A stopped -> its age grows, ever_contacted stays 1; the master's pod is
      recreated and BEFORE A reconnects /metrics shows both peers with ever_contacted 0 (no stale
      healthy value); A reconnects -> ever_contacted 1. (alerts FlareExternalFollowerNoContact /
      FlareExternalFollowerNeverContacted)

  T7  a replica's /metrics has no per-peer external follower series (only the node gauge
      flare_node_external_follower_master 0), while the master has them.
  T8  master switch: the new master exports the series with ages counted from ITS promotion (not
      from the flared start of that long-running pod) and master 1; the old master's pod, now a
      replica, exports none and master 0. (the alerts are limited to master == 1)
  T9  a snapshot served slowly (the data dir of A is wiped, the seed is throttled by the
      bandwidth cap): while it runs the master's snapshot_active is 1 and A's age is 0 with
      ever_contacted 1 (so FlareExternalFollowerNeverContacted/NoContact cannot match); it is
      judged by the values, not by an alert firing.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyCaps

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def walBatchCap : Nat := 100
private def snapshotKbps : Nat := 1024

private def baseConf : String :=
  "rocksdb-write-buffer-size-mb = 4\nrocksdb-wal-ttl-seconds = 600\nrocksdb-wal-size-limit-mb = 256\nrocksdb-block-cache-size-mb = 64"

/-- The configuration without the standbys' addresses (they are known after their pods exist). -/
def cfg : ClusterConfig :=
  { name := "walcap", «namespace» := "flare-wal-standby-caps", partitions := 1, replicas := 2,
    debugPod := "debug-wal-caps", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walcap",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    -- a preStop drain window, as in production: without it a graceful delete of the master is
    -- the same as a force delete (the StatefulSet recreates the pod on its PVC and it is the
    -- master again), and T8 never sees a switch
    drainSeconds := 60,
    extraFlaredConf := baseConf,
    -- the CR owns extra.conf (it carries externalFollower): the startup-only options of
    -- `baseConf` and the follow lines and the reserve must be in the CR too, or the operator's
    -- first rewrite drops them from the file
    reserveInCr := true,
    crRocksdbExtra := "    writeBufferSizeMb: 4\n    walTtlSeconds: 600\n    walSizeLimitMb: 256\n    blockCacheSizeMb: 64" }

/-- `spec.externalFollower` of the suite (the lines are indented 4 spaces under it). -/
private def crExternalFollowerYaml (aIp bIp : String) (maxFollowers : Nat) : String :=
  s!"    peers: [{aIp}, {bIp}]\n    maxFollowers: {maxFollowers}\n    walMaxBatches: {walBatchCap}\n    snapshotMaxConcurrent: 1\n    snapshotBwlimitKbps: {snapshotKbps}"

private def ns : String := cfg.«namespace»
private def debugPod : String := cfg.debugPod
private def port : Nat := cfg.flarePort
private def podA : String := "wal-cap-a"
private def podB : String := "wal-cap-b"
private def extHost : String := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "wal-standby-caps", test := test }

/-- The replica's reconstruction counter when the suite began. -/
initialize reconBaseline : IO.Ref Nat ← IO.mkRef 0

/-! ## The standby pods (held until a test lets them go) -/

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

/-- Same service manager as wal-standby-follow, but it starts HELD (/data/pause). -/
private def standbyScript : String := s!"mkdir -p /data/p0
touch /data/pause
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

private def standbyPodYaml (pod image pull : String) : String := s!"apiVersion: v1
kind: Pod
metadata:
  name: {pod}
  namespace: {ns}
  labels:
    app: wal-standby-caps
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

private def sx (pod cmd : String) : IO (Except String String) :=
  kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", cmd]

private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

private def status (pod : String) : IO (Option String) := do
  match ← sx pod "cat /data/p0/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (pod key : String) : IO (Option String) := do
  return (← status pod).bind fun l => kv l key

private def statusNat (pod key : String) : IO (Option Nat) := do
  return (← statusField pod key).bind (·.toNat?)

private def stateField (pod key : String) : IO (Option String) := do
  match ← sx pod "cat /data/p0/STANDBY_STATE 2>/dev/null" with
  | .ok o =>
    return ((o.splitOn "\n").map (·.trim)).findSome? fun l =>
      if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none
  | .error _ => return none

private def following (pod : String) : IO Bool := do
  return (← stateField pod "phase") == some "following" && (← statusField pod "phase") == some "following"

/-- The user's reset of partition 0 (`flared --wal-standby-reset`): the only way a held copy is replaced. -/
private def resetCopy (pod reason : String) : IO Bool := do
  match ← sx pod s!"flared --wal-standby-reset /data/standby.conf 0 {reason} 2>&1" with
  | .ok o =>
    IO.println s!"  reset {pod}: {o.trim.replace "\n" " | "}"
    return true
  | .error e =>
    IO.eprintln s!"# the reset of {pod} failed: {e.trim.take 400}"
    return false

/-- What an ordinary switch or restart of the master (no history continuation: no preparing phase, no arm) does
    to an external standby since ba9ddb0e: it HOLDS its copy with a reason (it never takes a snapshot by itself),
    and the user's reset takes the new one. The hold is checked here, so that a change of that behaviour fails
    at the switch and not later as a precondition; the follower ends `following` for the next test.
    `none` = done, else what is wrong. -/
private def holdThenReset (c : Ctx) (pod reason : String) : IO (Option String) := do
  let held ← waitForCondition s!"{pod} holds its copy" 300 do
    return (← statusField pod "hold") == some "1" && (← statusField pod "phase") == some "hold"
  if !held then
    return some s!"{pod} did not hold after the ordinary switch (status {(← status pod).getD "none"})"
  let hr := (← statusField pod "hold_reason").getD ""
  c.event s!"{pod} HOLDS after the switch: reason {if hr.isEmpty then "-" else hr}, kind {(← statusField pod "hold_kind").getD "-"}"
  if hr.isEmpty then return some s!"{pod} holds without a reason (status {(← status pod).getD "none"})"
  if !(← resetCopy pod reason) then return some s!"the reset of {pod} failed"
  if !(← waitForCondition s!"{pod} follows after the user's reset" 480 (following pod)) then
    return some s!"{pod} did not take a new snapshot after the reset (status {(← status pod).getD "none"})"
  return none

private def stopStandby (pod : String) : IO Bool := do
  discard <| sx pod "touch /data/pause; kill -TERM $(cat /data/pid) 2>/dev/null; true"
  waitForCondition s!"the follower in {pod} is gone" 90 do
    match ← sx pod "kill -0 $(cat /data/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

private def startStandby (pod : String) : IO Unit :=
  discard <| sx pod "rm -f /data/pause"

/-! ## The cluster -/

private def statsOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'stats\\r\\n' | nc -w 3 {ip} {port}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (ip key : String) : IO (Option Nat) := do
  return (← statsOf ip).bind fun o => (statOf o key).bind (·.toNat?)

private def statStr (ip key : String) : IO (Option String) := do
  return (← statsOf ip).bind fun o => statOf o key

/-- The master's /metrics (port 9150). -/
private def metricsOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'GET /metrics HTTP/1.0\\r\\n\\r\\n' | nc -w 3 {ip} 9150" with
  | .ok o => return if containsSubstr o "flare_node_" then some o else none
  | .error _ => return none

/-- A field of the master's per-follower block for `peer`. -/
private def efStat (mIp peer field : String) : IO (Option Nat) :=
  statNat mIp s!"external_follower.{peer}.{field}"

private def master : IO (Option (String × String)) := do
  let sync ← operatorTcpCmd debugPod ns cfg.operatorName cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) 0 with
  | none => return none
  | some f =>
    let pod := podOfFqdn f
    match ← getPodIp pod ns with
    | some ip => return some (pod, ip)
    | none => return none

/-- The master, waited for: during a handover the map has no master for a few seconds. -/
private def waitMaster (timeoutSec : Nat := 180) : IO (Option (String × String)) := do
  discard <| waitForCondition "a master in the operator's map" timeoutSec do
    return (← master).isSome
  master

/-- Delete a pod gracefully and wait until it was replaced (another UID) and a master is seated. -/
private def deleteAndReplace (pod : String) : IO (Option (String × String)) := do
  let uid0 := match ← kubectlGetJsonpath "pod" pod ns "{.metadata.uid}" with
    | .ok u => u.trim
    | .error _ => ""
  discard <| kubectl ["delete", "pod", pod, "-n", ns, "--wait=false"]
  discard <| waitForCondition s!"{pod} replaced" 300 do
    match ← kubectlGetJsonpath "pod" pod ns "{.metadata.uid}" with
    | .ok u => return u.trim != "" && u.trim != uid0
    | .error _ => return false
  discard <| waitClusterSettled cfg
  waitMaster

/-- (replica pod, replica ip): the cluster's other node. -/
private def replica (masterPod : String) : IO (Option (String × String)) := do
  let pod := if masterPod == s!"{cfg.name}-nodes-0" then s!"{cfg.name}-nodes-1" else s!"{cfg.name}-nodes-0"
  match ← getPodIp pod ns with
  | some ip => return some (pod, ip)
  | none => return none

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

private def standbyCopy (pod : String) : IO (Option (List (String × String))) := do
  match ← hostCmd "timeout" ["-k", "5", "300", "kubectl", "exec", pod, "-n", ns, "--", "sh", "-c",
      "flared --dump-checkpoint /data/p0/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

/-- The follower's cursor reached the master's position and it is following. -/
private def waitCaughtUp (pod : String) (timeoutSec : Nat) : IO Bool :=
  waitForCondition s!"{pod} at the master's position" timeoutSec do
    match ← master with
    | none => return false
    | some (_, ip) =>
      let head := (← statNat ip "rocksdb_latest_sequence_number").getD 0
      let cursor := (← statusNat pod "cursor").getD 0
      return head > 0 && cursor ≥ head && (← statusField pod "phase") == some "following"

/-- The follower has caught up, is held, and its database is compared with the master's; it is
    let go again. `none` = equal (0 missing, 0 extra). -/
private def verifyEqual (c : Ctx) (pod : String) : IO (Option String) := do
  if !(← waitCaughtUp pod 300) then
    return some s!"{pod} did not reach the master's position (status: {(← status pod).getD "none"})"
  if !(← stopStandby pod) then return some "the follower did not stop"
  let copy ← standbyCopy pod
  startStandby pod
  let some (_, mIp) ← master | return some (unobservable "no master in the operator's map")
  let some mCopy ← c.ownCopy mIp | return some (unobservable "the master's copy could not be read")
  let some sCopy := copy | return some (unobservable "the standby's database could not be read")
  let (missing, extra) := diffCopies mCopy sCopy
  c.event s!"copies: master {mCopy.length} keys, {pod} {sCopy.length} keys; missing {missing}, extra {extra}"
  if missing != 0 || extra != 0 then
    return some s!"the copy of {pod} differs from the master's: {missing} missing or with another value, {extra} extra"
  return none

/-- A paced stream of sets on `ip`: `ticks` ticks of 100 ms, `perTick` sets of `valBytes` random-looking
    bytes each (so they do not compress away); the number of STORED replies. -/
private def streamSets (ip pfx : String) (start perTick ticks valBytes : Nat) : IO Nat := do
  let words := valBytes / 16
  let awk := "awk -v s=" ++ toString start ++ " -v n=" ++ toString perTick ++ " -v t=" ++ toString ticks
    ++ " -v w=" ++ toString words ++ " -v p=" ++ pfx
    ++ " 'BEGIN{srand(s+7); k=s; for(i=0;i<t;i++){for(j=0;j<n;j++){v=sprintf(\"%016d\", k); for(x=0;x<w;x++) v=v sprintf(\"%08x%08x\", rand()*4294967296, rand()*4294967296); printf \"set %s%d 0 0 %d\\r\\n%s\\r\\n\", p, k, length(v), v; k++}; fflush(); system(\"sleep 0.1\")}}'"
  let cmd := "(" ++ awk ++ "; sleep 3) | nc -w 60 " ++ ip ++ " " ++ toString port ++ " | grep -c STORED"
  let secs := ticks / 10 + 90
  match ← hostCmd "timeout" ["-k", "5", toString secs, "kubectl", "exec", debugPod, "-n", ns, "--", "sh", "-c", cmd] with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- `streams` parallel streams; the total STORED. -/
private def writeSets (ip pfx : String) (streams perTick ticks valBytes : Nat) : IO Nat := do
  let ts ← (List.range streams).mapM fun i =>
    IO.asTask (streamSets ip (pfx ++ String.singleton (Char.ofNat (97 + i))) 0 perTick ticks valBytes)
  let mut total := 0
  for t in ts do
    total := total + (match ← IO.wait t with | .ok v => v | .error _ => 0)
  return total

private def peerIp (pod : String) : IO String := do
  return ((← getPodIp pod ns).getD "")

private def ipOnly (pod : String) : IO (Except String String) := do
  match ← getPodIp pod ns with
  | some ip => return .ok ip
  | none => return .error s!"{pod} has no IP"

/-! ## Tests -/

/-- T1: seed under the snapshot bandwidth cap. -/
private def t1 : IO TestResult := do
  let c := ctx "t1-snapshot-bandwidth"
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let aIp ← peerIp podA
  let stored ← writeSets mIp "pre" 4 50 100 1008
  c.event s!"preload: {stored} sets of ~1 KB written to the master"
  if stored < 15000 then return .fail (notSetUp s!"only {stored} preload writes were STORED")
  startStandby podA
  if !(← waitForCondition s!"{podA} seeded and following" 900 (following podA)) then
    return .fail s!"{podA} did not seed (state {(← stateField podA "phase").getD "none"}, status {(← status podA).getD "none"})"
  let count := (← efStat mIp aIp "snapshot_count").getD 0
  let bytes := (← efStat mIp aIp "snapshot_bytes").getD 0
  let secs := (← efStat mIp aIp "snapshot_last_seconds").getD 0
  let ms := (← statusNat podA "snapshot_last_ms").getD 0
  let kbps := if secs == 0 then 0 else bytes / 1024 / secs
  c.event s!"seed of {podA}: {bytes} bytes in {secs} s (master) / {ms} ms (follower) = {kbps} KB/s; cap {snapshotKbps} KB/s; snapshot_count {count}"
  if count != 1 then return .fail s!"the master counted {count} snapshot serve(s) for {podA}, expected 1"
  if bytes < 4 * 1024 * 1024 then
    return .fail (notSetUp s!"the seed was only {bytes} bytes: too small to measure a {snapshotKbps} KB/s cap")
  if secs < 3 then
    return .fail s!"{bytes} bytes were served in {secs} s ({kbps} KB/s or faster): the {snapshotKbps} KB/s cap did not bound the seed"
  -- whole-second timing: allow a quarter over the cap
  if kbps * 4 > snapshotKbps * 5 then
    return .fail s!"the seed ran at {kbps} KB/s, over the {snapshotKbps} KB/s cap"
  -- the preload is on the standby
  if !(← waitCaughtUp podA 300) then return .fail "the standby did not reach the master's position after the seed"
  return .pass

/-- T2: a backlog bigger than a response is caught up in bounded responses. -/
private def t2 : IO TestResult := do
  let c := ctx "t2-per-response-cap"
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let aIp ← peerIp podA
  if !(← following podA) then return .fail "the standby is not following"
  if !(← waitCaughtUp podA 120) then return .fail (notSetUp "the standby is not at the master's position")
  if !(← stopStandby podA) then return .fail "the follower did not stop"
  let req0 := (← efStat mIp aIp "wal_requests").getD 0
  let stored ← writeSets mIp "bl" 1 40 100 100
  c.event s!"backlog: {stored} sets written while {podA} is held"
  if stored < 3000 then
    startStandby podA
    return .fail (notSetUp s!"only {stored} backlog writes were STORED")
  -- the master's view of a held follower: the last contact gets older
  let age := (← efStat mIp aIp "last_contact_age_sec").getD 0
  c.event s!"last_contact_age_sec of {podA} while held: {age}"
  if age < 8 then
    startStandby podA
    return .fail s!"last_contact_age_sec is {age} after the follower was held for the whole backlog write"
  let reqHeld := (← efStat mIp aIp "wal_requests").getD 0
  startStandby podA
  match ← verifyEqual c podA with
  | some why => return .fail why
  | none => pure ()
  let req1 := (← efStat mIp aIp "wal_requests").getD 0
  let responses := req1 - reqHeld
  let needed := stored / walBatchCap / 2
  c.event s!"catch-up of {stored} batches: {responses} wal requests (held {req0}→{reqHeld}, end {req1}); cap {walBatchCap}, the follower asks for 500; at least {needed} expected"
  if responses < needed then
    return .fail s!"the backlog of {stored} batches was served in {responses} response(s): the cap of {walBatchCap} per response was not applied (at least {needed})"
  return .pass

/-- T3: the per-follower stats. -/
private def t3 : IO TestResult := do
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let aIp ← peerIp podA
  if !(← waitCaughtUp podA 120) then return .fail (notSetUp "the standby is not at the master's position")
  IO.sleep 3000
  let some out ← statsOf mIp | return .fail (unobservable "the master's stats could not be read")
  let get (f : String) : Option Nat := (statOf out s!"external_follower.{aIp}.{f}").bind (·.toNat?)
  let need := ["cursor_lsn", "source_lsn", "lag", "last_contact_age_sec", "wal_requests", "lsn_purged",
    "snapshot_count", "snapshot_failed", "snapshot_refused", "snapshot_bytes", "snapshot_seconds", "snapshot_last_seconds"]
  let absent := need.filter fun f => (get f).isNone
  if !absent.isEmpty then return .fail s!"the master's stats lack external_follower.{aIp}.{absent}"
  let cursor := (get "cursor_lsn").getD 0
  let lag := (get "lag").getD 0
  let age := (get "last_contact_age_sec").getD 99
  let head := (← statNat mIp "rocksdb_latest_sequence_number").getD 0
  let own := (← statusNat podA "cursor").getD 0
  (ctx "t3-stats").event s!"stats of {aIp}: cursor {cursor} lag {lag} last contact {age} s ago, requests {(get "wal_requests").getD 0}, snapshots {(get "snapshot_count").getD 0} ({(get "snapshot_bytes").getD 0} bytes); master position {head}, follower's cursor {own}"
  if cursor == 0 || cursor > head then return .fail s!"cursor_lsn {cursor} is not a position of the master (head {head})"
  if own < cursor then return .fail s!"the follower's own cursor {own} is behind the master's record of it {cursor}"
  if lag > 1000 then return .fail s!"a caught-up follower shows lag {lag}"
  -- the same record is exported as Prometheus metrics, labelled by follower
  let some m ← metricsOf mIp | return .fail (unobservable "the master's /metrics could not be read")
  for name in ["cursor_lsn", "lag_lsn", "last_contact_age_seconds", "snapshots_total"] do
    if !containsSubstr m (s!"flare_node_external_follower_{name}" ++ "{partition=") then
      return .fail s!"/metrics lacks flare_node_external_follower_{name}"
  if !containsSubstr m s!"follower=\"{aIp}\"" then return .fail s!"/metrics has no sample for follower {aIp}"
  if age > 5 then return .fail s!"last_contact_age_sec is {age} for a follower polling every 100 ms"
  if (get "snapshot_count").getD 0 != 1 || (get "snapshot_bytes").getD 0 == 0 then
    return .fail "snapshot_count / snapshot_bytes do not show the one seed"
  if (statOf out "external_followers").bind (·.toNat?) != some 2 then
    -- B has not made contact yet in this order: only A, or both once T4 ran; accept 1 here
    if (statOf out "external_followers").bind (·.toNat?) != some 1 then
      return .fail s!"external_followers is {(statOf out "external_followers").getD "absent"}"
  return .pass

/-- T4: a second external follower beyond max-followers is refused, the first keeps following. -/
private def t4 : IO TestResult := do
  let c := ctx "t4-max-followers"
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let aIp ← peerIp podA
  let bIp ← peerIp podB
  if !(← following podA) then return .fail "the first standby is not following"
  let seed0 := (← stateField podA "seed_count").getD "?"
  let inc0 ← stateField podA "local_incarnation"
  let fc0 := (← statusNat podA "failclosed_count").getD 0
  let cur0 := (← statusNat podA "cursor").getD 0
  startStandby podB
  c.event s!"{podB} ({bIp}) let go; the cap is 1 follower, {aIp} is the active one"
  -- keep A busy while B is refused
  let writer ← IO.asTask (writeSets mIp "mf" 1 40 300 100)
  let refused ← waitForCondition s!"the master refuses {bIp}" 120 do
    return (← efStat mIp bIp "wal_refused").getD 0 ≥ 3
  let stored := (match ← IO.wait writer with | .ok v => v | .error _ => 0)
  c.event s!"{stored} sets written meanwhile"
  if !refused then return .fail s!"the master did not refuse {bIp} (wal_refused {(← efStat mIp bIp "wal_refused")})"
  if (← following podB) then return .fail s!"{podB} follows although the cap is one follower"
  if ((← statusNat podB "cursor").getD 0) != 0 && (← stateField podB "phase") == some "following" then
    return .fail s!"{podB} has a cursor"
  let bSeeds := (← efStat mIp bIp "snapshot_count").getD 0
  if bSeeds != 0 then return .fail s!"the master served {bSeeds} snapshot(s) to the refused follower"
  -- A kept following
  if (← statusNat podA "cursor").getD 0 ≤ cur0 then return .fail s!"{podA}'s cursor did not move ({cur0})"
  if !(← following podA) then return .fail s!"{podA} stopped following"
  if (← stateField podA "seed_count").getD "?" != seed0 || (← stateField podA "local_incarnation") != inc0 then
    return .fail s!"{podA} re-seeded or changed identity while {podB} was refused"
  if (← statusNat podA "failclosed_count").getD 0 != fc0 then
    return .fail s!"{podA} failed closed while {podB} was refused (reason {(← statusField podA "failclosed_reason").getD "?"})"
  match ← verifyEqual c podA with
  | some why => return .fail why
  | none => pure ()
  -- the refused follower holds nothing of the master's data and the slot is still A's
  if (← efStat mIp aIp "wal_refused").getD 0 != 0 then return .fail s!"the master refused the first follower {aIp}"
  discard <| stopStandby podB
  return .pass

/-- T5: the in-cluster replica is not an external follower and is not repaired. -/
private def t5 : IO TestResult := do
  let some (mPod, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let some (_, rIp) ← replica mPod | return .fail (notSetUp "no replica pod")
  let ok ← waitForCondition "the replica follows at the master's position" 120 do
    let head := (← statNat mIp "rocksdb_latest_sequence_number").getD 0
    let applied := (← statNat rIp "repl_applied_lsn").getD 0
    return (← statStr rIp "repl_follow_state") == some "following" && applied ≥ head
  if !ok then
    return .fail s!"the replica is not following at the master's position (state {(← statStr rIp "repl_follow_state").getD "?"}, applied {(← statNat rIp "repl_applied_lsn").getD 0}, head {(← statNat mIp "rocksdb_latest_sequence_number").getD 0})"
  let recon := (← statNat rIp "reconstruction_started").getD 0
  let recon0 ← reconBaseline.get
  if recon != recon0 then return .fail s!"the replica started {recon - recon0} reconstruction(s) during the suite"
  let opLog ← kubectlLogsLabel s!"app={cfg.operatorName}" ns 20000
  let repairs := (opLog.splitOn "\n").filter fun l =>
    containsSubstr l "REPLICA REPAIR" || containsSubstr l "REBUILD" || containsSubstr l "reseat"
  if !repairs.isEmpty then return .fail s!"the operator logged {repairs.length} repair/rebuild/reseat line(s)"
  if (← statsOf mIp).any (fun o => containsSubstr o s!"external_follower.{rIp}.") then
    return .fail s!"the in-cluster replica {rIp} is counted as an external follower"
  (ctx "t5-in-cluster").event s!"replica {rIp}: following, reconstruction_started {recon} (baseline {recon0}), no repair line in the operator's log"
  return .pass

/-- The value of `flare_node_external_follower_<name>{...follower="<peer>"...}` in a /metrics text. -/
private def efMetric (m name peer : String) : Option Nat :=
  ((m.splitOn "\n").find? fun l =>
    l.startsWith (s!"flare_node_external_follower_{name}" ++ "{") && containsSubstr l s!"follower=\"{peer}\"")
    |>.bind fun l => ((l.splitOn " ").getLast?).bind (·.trim.toNat?)

/-- T6: a configured peer is exported even when it never made contact, also right after the
    master's flared restarted: stop the standby, see the contact age grow; restart the master and
    see the series for both peers (never contacted) BEFORE the standby reconnects, then see it
    reconnect. This is the condition of FlareExternalFollowerNoContact / FlareExternalFollowerNeverContacted. -/
private def t6 : IO TestResult := do
  let c := ctx "t6-never-contacted"
  let some (mPod, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  let aIp ← peerIp podA
  let bIp ← peerIp podB
  if !(← waitCaughtUp podA 120) then return .fail (notSetUp "the standby is not at the master's position")
  -- B was refused in T4 and never made contact: its series exists and says so
  let some m0 ← metricsOf mIp | return .fail (unobservable "the master's /metrics could not be read")
  if efMetric m0 "ever_contacted" aIp != some 1 then return .fail s!"ever_contacted of the following {aIp} is {repr (efMetric m0 "ever_contacted" aIp)}"
  if efMetric m0 "ever_contacted" bIp != some 0 then return .fail s!"no ever_contacted 0 series for the never-contacted peer {bIp}"
  if (efMetric m0 "last_contact_age_seconds" bIp).isNone then return .fail s!"no last_contact_age_seconds series for the never-contacted peer {bIp}"
  -- the standby stops: the age grows past a few seconds while ever_contacted stays 1
  if !(← stopStandby podA) then return .fail "the follower did not stop"
  let grew ← waitForCondition "the contact age of the stopped standby grows" 120 do
    match ← metricsOf mIp with
    | some m => return (efMetric m "last_contact_age_seconds" aIp).getD 0 ≥ 10 && efMetric m "ever_contacted" aIp == some 1
    | none => return false
  if !grew then return .fail s!"the contact age of the stopped standby {aIp} did not grow in /metrics"
  c.event s!"stopped {aIp}: age grows, ever_contacted 1; never-contacted {bIp}: ever_contacted 0, age {(efMetric m0 "last_contact_age_seconds" bIp).getD 0}"
  -- the master's pod is recreated (with the drain window the replica takes over by a handover);
  -- the standby is still held. Whichever node is master afterwards started its term just now.
  let some (_, mIp2) ← deleteAndReplace mPod | return .fail (notSetUp "no master after the restart")
  let seen ← waitForCondition "the restarted master exports both configured peers as never contacted" 180 do
    match ← metricsOf mIp2 with
    | some m =>
      return efMetric m "ever_contacted" aIp == some 0 && efMetric m "ever_contacted" bIp == some 0
        && (efMetric m "last_contact_age_seconds" aIp).isSome && (efMetric m "last_contact_age_seconds" bIp).isSome
    | none => return false
  if !seen then
    return .fail s!"after the master restarted, /metrics has no never-contacted series for the configured peers {aIp} and {bIp}"
  -- no stale 'healthy' value: the old contact is gone
  let some m1 ← metricsOf mIp2 | return .fail (unobservable "the restarted master's /metrics could not be read")
  if efMetric m1 "ever_contacted" aIp == some 1 then return .fail s!"the restarted master still shows {aIp} as contacted before it reconnected"
  -- the standby comes back and the series turns to contacted
  startStandby podA
  let back ← waitForCondition "the standby reconnects to the restarted master" 300 do
    match ← metricsOf mIp2 with
    | some m => return efMetric m "ever_contacted" aIp == some 1
    | none => return false
  if !back then return .fail s!"{aIp} did not reconnect to the restarted master"
  -- the restart is an ordinary handover: the standby holds (epoch_mismatch) until the user's reset
  if let some why ← holdThenReset c podA "e2e-caps-t6" then return .fail why
  return .pass

/-- Whether a /metrics text carries any per-peer external follower series. -/
private def hasPeerSeries (m : String) : Bool :=
  containsSubstr m ("flare_node_external_follower_ever_contacted" ++ "{")
    || containsSubstr m ("flare_node_external_follower_last_contact_age_seconds" ++ "{")

/-- The node gauge `flare_node_external_follower_<name> <n>` of a /metrics text. -/
private def nodeGauge (m name : String) : Option Nat :=
  ((m.splitOn "\n").find? fun l => l.startsWith s!"flare_node_external_follower_{name} ")
    |>.bind fun l => ((l.splitOn " ").getLast?).bind (·.trim.toNat?)

/-- T7: a replica exports no per-peer series; the master does. -/
private def t7 : IO TestResult := do
  let some (mPod, mIp) ← waitMaster | return .fail (notSetUp "no master in the operator's map")
  let some (rPod, rIp) ← replica mPod | return .fail (notSetUp "no replica pod")
  let some mm ← metricsOf mIp | return .fail (unobservable "the master's /metrics could not be read")
  let some rm ← metricsOf rIp | return .fail (unobservable "the replica's /metrics could not be read")
  if nodeGauge mm "master" != some 1 || !hasPeerSeries mm then
    return .fail s!"the master {mPod} does not export master 1 with per-peer series"
  if nodeGauge rm "master" != some 0 then
    return .fail s!"the replica {rPod} exports flare_node_external_follower_master {repr (nodeGauge rm "master")}, expected 0"
  if hasPeerSeries rm then return .fail s!"the replica {rPod} exports per-peer external follower series"
  if (← statsOf rIp).any (fun o => containsSubstr o "external_follower.") then
    return .fail s!"the replica {rPod} has external_follower.<peer> stats"
  (ctx "t7-replica-no-series").event s!"{rPod}: master 0, no per-peer series; {mPod}: master 1, series present"
  return .pass

/-- T8: after a master switch the new master counts from its promotion, the old one exports nothing. -/
private def t8 : IO TestResult := do
  let c := ctx "t8-master-switch"
  let some (m1Pod, m1Ip) ← waitMaster | return .fail (notSetUp "no master in the operator's map")
  -- T6 restarted the master, so the replica re-seeds from it first; until it follows again it is
  -- not a promotable successor and deleting the master only brings the same pod back as master
  let some (_, rIp) ← replica m1Pod | return .fail (notSetUp "no replica pod")
  let promotable ← waitForCondition "the replica follows at the master's position" 300 do
    let head := (← statNat m1Ip "rocksdb_latest_sequence_number").getD 0
    let applied := (← statNat rIp "repl_applied_lsn").getD 0
    return (← statStr rIp "repl_follow_state") == some "following" && applied ≥ head
  if !promotable then
    return .fail (notSetUp s!"the replica is not following the master (state {(← statStr rIp "repl_follow_state").getD "?"}): no promotable successor")
  let bIp ← peerIp podB
  let t0 ← IO.monoMsNow
  discard <| kubectl ["delete", "pod", m1Pod, "-n", ns, "--wait=false"]
  let switched ← waitForCondition "another node became the master" 240 do
    match ← master with
    | some (p, _) => return p != m1Pod
    | none => return false
  if !switched then return .fail (notSetUp s!"the master {m1Pod} was not replaced by the other node")
  let some (m2Pod, m2Ip) ← master | return .fail (notSetUp "no master after the switch")
  let seen ← waitForCondition "the new master exports the configured peers" 180 do
    match ← metricsOf m2Ip with
    | some m => return nodeGauge m "master" == some 1 && (efMetric m "last_contact_age_seconds" bIp).isSome
    | none => return false
  if !seen then return .fail s!"the new master {m2Pod} does not export the per-peer series"
  let some m ← metricsOf m2Ip | return .fail (unobservable "the new master's /metrics could not be read")
  let elapsed := ((← IO.monoMsNow) - t0) / 1000
  -- B never made contact: its age is the time since the promotion, not since the start of the pod
  let ageB := (efMetric m "last_contact_age_seconds" bIp).getD 99999
  c.event s!"new master {m2Pod}: age of never-contacted {bIp} {ageB} s; {elapsed} s since the old master was deleted"
  if ageB > elapsed + 10 then
    return .fail s!"the never-contacted age {ageB} s on the new master exceeds the time since the switch ({elapsed} s): the clock did not start at promotion"
  if efMetric m "ever_contacted" bIp != some 0 then
    return .fail s!"ever_contacted of {bIp} on the new master is {repr (efMetric m "ever_contacted" bIp)}, expected 0"
  -- the old master's pod comes back as a replica and exports nothing
  let m1Back ← waitForCondition s!"{m1Pod} is back and reports its role" 300 do
    match ← getPodIp m1Pod ns with
    | some ip => return (← metricsOf ip).any fun x => (nodeGauge x "master").isSome
    | none => return false
  if !m1Back then return .fail (unobservable s!"{m1Pod} did not come back with /metrics")
  let some ip1 ← getPodIp m1Pod ns | return .fail (unobservable s!"{m1Pod} has no IP")
  let some om ← metricsOf ip1 | return .fail (unobservable s!"{m1Pod}'s /metrics could not be read")
  if nodeGauge om "master" != some 0 then
    return .fail s!"the old master {m1Pod} exports master {repr (nodeGauge om "master")} after the switch"
  if hasPeerSeries om then return .fail s!"the old master {m1Pod} still exports per-peer series"
  -- the switch is an ordinary handover: the standby holds until the user's reset
  if let some why ← holdThenReset c podA "e2e-caps-t8" then return .fail why
  return .pass

/-- T9: a long snapshot serve counts as contact: snapshot_active 1, age 0, ever_contacted 1. -/
private def t9 : IO TestResult := do
  let c := ctx "t9-snapshot-active"
  let aIp ← peerIp podA
  -- a fresh seed of A whatever its state (following or held): stop it and wipe its data dir (the latch goes too)
  if !(← stopStandby podA) then return .fail "the follower did not stop"
  discard <| sx podA "rm -rf /data/p0/* && mkdir -p /data/p0"
  let some (_, mIp) ← master | return .fail (notSetUp "no master in the operator's map")
  startStandby podA
  let active ← waitForCondition "the master serves the snapshot (snapshot_active 1)" 180 do
    match ← metricsOf mIp with
    | some m => return nodeGauge m "snapshot_active" == some 1
    | none => return false
  if !active then return .fail s!"snapshot_active never became 1 while {podA} was seeded"
  -- sample while the serve (throttled by the bandwidth cap) is running
  let mut samples := 0
  let mut bad : Option String := none
  for _ in List.range 4 do
    match ← metricsOf mIp with
    | some m =>
      if nodeGauge m "snapshot_active" == some 1 then
        samples := samples + 1
        if efMetric m "last_contact_age_seconds" aIp != some 0 || efMetric m "ever_contacted" aIp != some 1 then
          bad := some s!"during the snapshot: age {repr (efMetric m "last_contact_age_seconds" aIp)}, ever_contacted {repr (efMetric m "ever_contacted" aIp)}"
    | none => pure ()
    IO.sleep 2000
  c.event s!"{samples} sample(s) with snapshot_active 1"
  if let some why := bad then return .fail why
  if samples == 0 then return .fail (notSetUp "the snapshot ended before it could be sampled")
  -- after the serve the age counts from its end
  let done ← waitForCondition "the snapshot serve ended" 600 do
    match ← metricsOf mIp with
    | some m => return nodeGauge m "snapshot_active" == some 0
    | none => return false
  if !done then return .fail "snapshot_active stayed 1"
  return .pass

/-- The extra.conf the flared pods mount (the master's). -/
private def mountedConf (pod : String) : IO String := do
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", "cat /etc/flared/extra.conf"] with
  | .ok o => return o
  | .error _ => return ""

/-- T0: the CR's lines are in the file the operator owns, and flared took them (per-peer series). -/
private def t0 : IO TestResult := do
  let c := ctx "t0-cr-peers"
  let aIp ← peerIp podA
  let bIp ← peerIp podB
  let some (mPod, mIp) ← waitMaster | return .fail (notSetUp "no master in the operator's map")
  let landed ← waitForCondition "the master's mounted extra.conf carries the CR's external follower lines" 240 do
    let conf ← mountedConf mPod
    return containsSubstr conf s!"external-follower-peers = {aIp},{bIp}"
      && containsSubstr conf "external-follower-max-followers = 1"
      && containsSubstr conf s!"external-follower-wal-max-batches = {walBatchCap}"
      && containsSubstr conf "external-follower-snapshot-max-concurrent = 1"
      && containsSubstr conf s!"external-follower-snapshot-bwlimit = {snapshotKbps}"
  if !landed then
    return .fail s!"the operator never wrote the CR's lines into extra.conf; the file is: {(← mountedConf mPod).replace "\n" " | "}"
  -- the startup-only options the operator took over from extraFlaredConf are still in the file
  let conf ← mountedConf mPod
  for k in ["rocksdb-write-buffer-size-mb = 4", "rocksdb-wal-ttl-seconds = 600", "repl-follow-enabled = true"] do
    if !containsSubstr conf k then return .fail s!"the operator's extra.conf lost `{k}`: {conf.replace "\n" " | "}"
  -- flared took the list from the SIGHUP: a series per configured peer, never contacted yet
  let seen ← waitForCondition "the master exports both configured peers" 240 do
    match ← metricsOf mIp with
    | some m => return (efMetric m "ever_contacted" aIp).isSome && (efMetric m "ever_contacted" bIp).isSome
    | none => return false
  if !seen then return .fail s!"the master {mPod} does not export the per-follower series of {aIp} and {bIp}: flared did not take the peers from the CR"
  c.event s!"the master {mPod} serves peers {aIp},{bIp} from the CR"
  return .pass

/-- T10: a CR change is applied by the reload; no pod is recreated. -/
private def t10 : IO TestResult := do
  let c := ctx "t10-cr-change"
  let aIp ← peerIp podA
  let bIp ← peerIp podB
  let some (mPod, _) ← waitMaster | return .fail (notSetUp "no master in the operator's map")
  let pods := [s!"{cfg.name}-nodes-0", s!"{cfg.name}-nodes-1"]
  let ids : IO (List String) := pods.mapM fun p => do
    match ← kubectlGetJsonpath "pod" p ns "{.metadata.uid}/{.status.containerStatuses[0].restartCount}" with
    | .ok u => return u.trim
    | .error _ => return "?"
  let before ← ids
  let patch := fun (n : Nat) =>
    kubectl ["patch", "flarecluster", cfg.name, "-n", ns, "--type", "merge",
      "-p", s!"\{\"spec\":\{\"externalFollower\":\{\"maxFollowers\":{n}}}}"]
  for n in [2, 1] do
    match ← patch n with
    | .error e => return .fail s!"could not patch maxFollowers to {n}: {e}"
    | .ok _ => pure ()
    let landed ← waitForCondition s!"the mounted extra.conf carries maxFollowers {n}" 240 do
      return containsSubstr (← mountedConf mPod) s!"external-follower-max-followers = {n}"
    if !landed then return .fail s!"the operator never wrote external-follower-max-followers = {n}"
    -- flared logs the change when it reloads
    let reloaded ← waitForCondition s!"flared reloaded maxFollowers {n}" 240 do
      return containsSubstr (← kubectlLogs mPod ns 3000) s!"external_follower_max_followers: {if n == 2 then 1 else 2} -> {n}"
    if !reloaded then return .fail s!"flared did not log the reload of external_follower_max_followers to {n}"
  -- the peers, and so the series, are untouched by a change of another field
  let conf ← mountedConf mPod
  if !containsSubstr conf s!"external-follower-peers = {aIp},{bIp}" then
    return .fail s!"the patch of maxFollowers dropped the peers: {conf.replace "\n" " | "}"
  let after ← ids
  c.event s!"pods before {before}, after {after}"
  if before != after then return .fail s!"a pod was recreated or restarted by the CR change: {before} -> {after}"
  return .pass

def suite : TestSuite := {
  name := "wal-standby-caps"
  setup := do
    cleanupCluster cfg
    discard <| kubectl ["delete", "pod", podA, podB, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    -- both standby pods first (held), so that their addresses can go into the master's options
    let _ ← waitForCondition s!"namespace {ns} not Terminating" 60 do
      match ← kubectl ["get", "namespace", ns, "-o", "jsonpath={.status.phase}"] with
      | .ok phase => return (phase.trim != "Terminating")
      | .error _ => return true
    discard <| kubectl ["create", "namespace", ns]
    let _ ← waitForCondition s!"default ServiceAccount in {ns}" 120 do
      match ← kubectl ["get", "serviceaccount", "default", "-n", ns, "-o", "jsonpath={.metadata.name}"] with
      | .ok name => return (name.trim == "default")
      | .error _ => return false
    let (image, pull) ← standbyImage cfg
    IO.println s!"  standby image {image}"
    for p in [podA, podB] do
      match ← kubectlApplyStdin (standbyPodYaml p image pull) with
      | .ok _ => pure ()
      | .error e => throw (IO.userError s!"the standby pod {p} could not be created: {e.take 300}")
      if !(← kubectlWaitReady s!"pod/{p}" ns 180) then
        throw (IO.userError s!"the standby pod {p} did not become Ready")
    let some aIp ← getPodIp podA ns | throw (IO.userError "no IP for the first standby")
    let some bIp ← getPodIp podB ns | throw (IO.userError "no IP for the second standby")
    deployCluster { cfg with crExternalFollower := crExternalFollowerYaml aIp bIp 1 }
    discard <| waitClusterSettled cfg
    if let some (mPod, _) ← master then
      if let some (_, rIp) ← replica mPod then
        reconBaseline.set ((← statNat rIp "reconstruction_started").getD 0)
  onFailure := do
    dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
    for p in [podA, podB] do
      IO.eprintln s!"# {p} status: {(← status p).getD "none"}"
      IO.eprintln s!"# {p} log: {(← kubectlLogs p ns 100)}"
    if let some (_, mIp) ← master then
      IO.eprintln s!"# master external followers: {((← statsOf mIp).getD "").splitOn "\n" |>.filter (containsSubstr · "external_follower") |> String.intercalate " | "}"
  teardown := do
    discard <| kubectl ["delete", "pod", podA, podB, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster cfg
  tests := [
    { name := "T0: the operator writes the CR's external follower lines into extra.conf and the master exports both configured peers", run := t0 },
    { name := "T1: the snapshot bandwidth cap bounds the seed of an external follower (measured)", run := t1 },
    { name := "T2: a per-response cap smaller than the backlog: the follower catches up in several bounded responses, 0 missing", run := t2 },
    { name := "T3: the per-follower stats show cursor, lag, last contact and snapshot count", run := t3 },
    { name := "T4: a second external follower beyond max-followers is refused while the first keeps following", run := t4 },
    { name := "T5: the in-cluster replica is unaffected: it keeps following, no repair, not an external follower", run := t5 },
    { name := "T6: a configured peer that never made contact (or after the master restarted) is exported as never contacted, and a stopped one's age grows", run := t6 },
    { name := "T7: a replica exports no per-peer external follower series", run := t7 },
    { name := "T8: after a master switch the new master counts from its promotion and the old master exports nothing", run := t8 },
    { name := "T9: a long snapshot serve is contact: snapshot_active 1, age 0, ever_contacted 1", run := t9 },
    { name := "T10: a change of spec.externalFollower reaches extra.conf and the reload without recreating a pod", run := t10 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyCaps

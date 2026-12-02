/-
  E2E/Tests/WalStandbyRestore.lean — rebuilding a NEW cluster from the external standby
  (issue flare-wal-standby-restore, F4; docs/WAL_STANDBY_FOLLOW.md §8).

  A real source cluster (1 partition x 2 replicas, rocksdb on PVCs) is written under a client-like
  load (LoadWriter: every write recorded with its reply) while the product's own
  `flared --wal-standby-follow` runs in one extra pod (outside the node map, as in the
  wal-standby-follow suite). The follower is stopped at the master's position, the WHOLE source
  cluster is deleted (StatefulSet, pods, PVCs, operator), a NEW FlareCluster is built (own
  namespace, own UID, first build approved by the setup), and the standby's copy is pushed into it
  with `flared --wal-standby-restore` (repl_snapshot_push) from the standby pod.

  T1  seed and load: under a 40 s write load every ACKed write is on the standby; the follower is
      stopped at the master's position (its cursor and key count are recorded).
  T2  the whole source cluster is deleted: no pod, no PVC, no StatefulSet of it is left.
  T3  the new cluster is built from nothing: every pod Active, a master for the partition, and
      every copy EMPTY (curr_items 0), as the restore requires.
  T4  `flared --wal-standby-restore` pushes the standby's copy: exit 0, `result=pushed`, the cursor
      it reports is the recorded one, and the standby's own files are unchanged (state, cursor).
  T5  contents: the new master's copy equals the standby's key for key and value for value, every
      ACKed write of the source is in it, and the replica's copy equals the master's.
  T6  the new cluster serves: a new write load is ACKed, replicates (every ACK is on the replica,
      the copies are equal) and the first-build cluster keeps exactly its own nodes.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyRestore

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def commonConf : String :=
  "rocksdb-write-buffer-size-mb = 2\nrocksdb-wal-ttl-seconds = 60\nrocksdb-wal-size-limit-mb = 4\nrocksdb-block-cache-size-mb = 64"

/-- The source cluster. -/
def srcCfg : ClusterConfig :=
  { name := "walrs", «namespace» := "flare-wal-restore-src", partitions := 1, replicas := 2,
    debugPod := "debug-wal-restore-src", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walrs",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

/-- The NEW cluster: same partition count, another namespace, another name (so another UID). -/
def newCfg : ClusterConfig :=
  { name := "walrn", «namespace» := "flare-wal-restore-new", partitions := 1, replicas := 2,
    debugPod := "debug-wal-restore-new", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walrn",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

private def srcNs : String := srcCfg.«namespace»
private def newNs : String := newCfg.«namespace»
private def standbyPod : String := "wal-standby"
private def srcHost : String := s!"{srcCfg.name}-nodes-external.{srcNs}.svc.cluster.local"
private def newHost : String := s!"{newCfg.name}-nodes-external.{newNs}.svc.cluster.local"

private def ctxOf (cfg : ClusterConfig) (test : String) : Ctx :=
  { cfg := cfg, suite := "wal-standby-restore", test := test }

/-- What the tests hand to each other: the source's ACKed writes, the standby's cursor and copy. -/
initialize ackedRef : IO.Ref (List WriteRec) ← IO.mkRef []
initialize cursorRef : IO.Ref Nat ← IO.mkRef 0
initialize standbyCopyRef : IO.Ref (List (String × String)) ← IO.mkRef []

/-! ## The standby pod (as in wal-standby-follow) -/

private def standbyConf : String := s!"discovery = {srcHost}:12121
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

private def standbyPodYaml : String := s!"apiVersion: v1
kind: Pod
metadata:
  name: {standbyPod}
  namespace: {srcNs}
  labels:
    app: wal-standby
spec:
  restartPolicy: Never
  containers:
    - name: standby
      image: {srcCfg.flaredImage}
      imagePullPolicy: {pullPolicyFor srcCfg.flaredImageOverride}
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

private def sx (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c", cmd]

private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

private def status : IO (Option String) := do
  match ← sx "cat /data/p0/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (key : String) : IO (Option String) := do
  return (← status).bind fun l => kv l key

private def statusNat (key : String) : IO (Option Nat) := do
  return (← statusField key).bind (·.toNat?)

private def stateText : IO String := do
  match ← sx "cat /data/p0/STANDBY_STATE 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

private def stateField (key : String) : IO (Option String) := do
  return ((← stateText).splitOn "\n" |>.map (·.trim)).findSome? fun l =>
    if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none

private def stopStandby : IO Bool := do
  discard <| sx "touch /data/pause; kill -TERM $(cat /data/pid) 2>/dev/null; true"
  waitForCondition "the follower process is gone" 90 do
    match ← sx "kill -0 $(cat /data/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

/-! ## Reading a cluster -/

private def statsOf (cfg : ClusterConfig) (ip : String) : IO (Option String) := do
  match ← execInDebugPod cfg.debugPod cfg.«namespace» s!"printf 'stats\\r\\n' | nc -w 3 {ip} {cfg.flarePort}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (cfg : ClusterConfig) (ip key : String) : IO (Option Nat) := do
  return (← statsOf cfg ip).bind fun o => (statOf o key).bind (·.toNat?)

/-- (pod, ip) of every node of `cfg` in its operator's map; the master's first. -/
private def nodesOf (cfg : ClusterConfig) : IO (List (String × String × Bool)) := do
  let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
  let mut out : List (String × String × Bool) := []
  for e in parseNodeSync sync do
    let pod := podOfFqdn e.fqdn
    if let some ip ← getPodIp pod cfg.«namespace» then
      out := out ++ [(pod, ip, e.role == 0)]
  return out

private def masterIp (cfg : ClusterConfig) : IO (Option String) := do
  let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) 0 with
  | none => return none
  | some f => getPodIp (podOfFqdn f) cfg.«namespace»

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
  match ← kubectlLong 300 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      "flared --dump-checkpoint /data/p0/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-! ## Tests -/

private def t1 : IO TestResult := do
  let c := ctxOf srcCfg "t1-seed-and-load"
  let seeded ← waitForCondition "the standby seeded and following" 300 do
    return (← stateField "phase") == some "following" && (← statusField "phase") == some "following"
  if !seeded then
    return .fail s!"the standby did not seed (status {(← status).getD "none"})"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "r1" srcHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 40000
  let some res ← c.stopLoad "r1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 500 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  let caught ← waitForCondition "the standby at the master's position" 300 do
    let some ip ← masterIp srcCfg | return false
    let head := (← statNat srcCfg ip "rocksdb_latest_sequence_number").getD 0
    let cursor := (← statusNat "cursor").getD 0
    return head > 0 && cursor ≥ head && (← statusField "phase") == some "following"
  if !caught then return .fail s!"the standby did not reach the master's position (status {(← status).getD "none"})"
  if !(← stopStandby) then return .fail "the follower did not stop"
  let cursor := (← statusNat "cursor").getD 0
  let some copy ← standbyCopy | return .fail (unobservable "the standby's database could not be read")
  let lost := missingAcks acked copy
  c.event s!"standby: cursor {cursor}, {copy.length} keys; ACKed writes {acked.length}, missing on the standby {lost.length}"
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  ackedRef.set acked
  cursorRef.set cursor
  standbyCopyRef.set copy
  return .pass

private def t2 : IO TestResult := do
  if (← cursorRef.get) == 0 then return .fail (notSetUp "T1 did not leave a standby position")
  -- the whole source cluster: StatefulSet and pods, the operator, the PVCs
  cleanupCluster srcCfg
  let gone ← waitForCondition "no pod and no PVC of the source cluster" 180 do
    let pods ← kubectl ["get", "pods", "-n", srcNs, "-l", s!"cluster={srcCfg.name}", "-o", "name"]
    let pvcs ← kubectl ["get", "pvc", "-n", srcNs, "-o", "name"]
    let podsGone := match pods with | .ok o => o.trim.isEmpty | .error _ => false
    let pvcsGone := match pvcs with | .ok o => !containsSubstr o srcCfg.name | .error _ => false
    return podsGone && pvcsGone
  if !gone then return .fail "the source cluster's pods or PVCs are still there"
  -- the standby pod stays (it is not part of the cluster)
  match ← sx "test -d /data/p0/flare.rocksdb && echo present" with
  | .ok o => if containsSubstr o "present" then return .pass else return .fail "the standby's data is gone"
  | .error e => return .fail (unobservable s!"the standby pod is not reachable: {e.take 200}")

private def t3 : IO TestResult := do
  deployCluster newCfg
  let settled ← waitClusterSettled newCfg 300
  if !settled then return .fail (notSetUp "the new cluster did not settle")
  let nodes ← nodesOf newCfg
  if nodes.length != newCfg.partitions * newCfg.replicas then
    return .fail (notSetUp s!"the new cluster has {nodes.length} node(s) in its map")
  for (pod, ip, _) in nodes do
    let n := (← statNat newCfg ip "curr_items").getD 999999
    if n != 0 then return .fail (notSetUp s!"{pod} holds {n} item(s): not an empty first build")
  return .pass

private def t4 : IO TestResult := do
  let c := ctxOf newCfg "t4-restore-push"
  let cursor := ← cursorRef.get
  let stateBefore ← stateText
  c.event s!"flared --wal-standby-restore -> {newHost}:12121"
  match ← kubectlLong 900 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      s!"flared --wal-standby-restore /data/standby.conf {newHost}:12121 2>/tmp/restore.err; echo \"exit=$?\""] with
  | .error e => return .fail s!"the restore command could not be run: {e.take 300}"
  | .ok out =>
    c.event s!"restore output: {out.trim.take 600}"
    if !containsSubstr out "exit=0" then
      let err := (← sx "tail -c 1500 /tmp/restore.err").toOption.getD ""
      return .fail s!"the restore did not exit 0: {out.trim.take 300}\n{err}"
    let line := ((out.splitOn "\n").map (·.trim)).find? (·.startsWith "restore partition=0 ")
    match line with
    | none => return .fail s!"no result line for partition 0: {out.trim.take 300}"
    | some l =>
      if kv l "result" != some "pushed" then return .fail s!"partition 0 was not pushed: {l}"
      if kv l "cursor" != some (toString cursor) then
        return .fail s!"the pushed cursor is {(kv l "cursor").getD "?"}, the standby held {cursor}"
  -- the standby's own record and position are untouched by the restore
  if (← stateText) != stateBefore then return .fail "the standby's STANDBY_STATE changed during the restore"
  return .pass

private def t5 : IO TestResult := do
  let c := ctxOf newCfg "t5-contents"
  let acked ← ackedRef.get
  let sCopy ← standbyCopyRef.get
  let ok ← waitClusterSettled newCfg 300
  if !ok then c.event "the new cluster did not settle in time; the contents decide"
  let some mIp ← masterIp newCfg | return .fail "the new cluster has no master after the restore"
  -- the replicas receive the same copy from the master's fan-out; give them a moment to settle
  let some mCopy ← c.ownCopy mIp | return .fail (unobservable "the new master's copy could not be read")
  let (missing, extra) := diffCopies sCopy mCopy
  let lost := missingAcks acked mCopy
  c.event s!"standby {sCopy.length} keys, new master {mCopy.length} keys; missing on the new master {missing}, extra {extra}; ACKed writes {acked.length}, missing {lost.length}"
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) of the source are not in the new cluster (first: {(lost.head?.map (·.key)).getD "?"})"
  if missing != 0 || extra != 0 then
    return .fail s!"the new master differs from the standby: {missing} missing or with another value, {extra} extra"
  for (pod, ip, isMaster) in ← nodesOf newCfg do
    if !isMaster then
      let equal ← waitForCondition s!"{pod}'s copy equals the master's" 180 do
        match ← c.ownCopy ip with
        | some rc => return diffCopies mCopy rc == (0, 0)
        | none => return false
      if !equal then return .fail s!"the replica {pod} does not hold the master's copy"
  return .pass

private def t6 : IO TestResult := do
  let c := ctxOf newCfg "t6-serves-and-replicates"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "r2" newHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 25000
  let some res ← c.stopLoad "r2" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 200 then return .fail s!"the new cluster ACKed only {acked.length} writes"
  let some mIp ← masterIp newCfg | return .fail "the new cluster has no master"
  let some mCopy ← c.ownCopy mIp | return .fail (unobservable "the master's copy could not be read")
  let lost := missingAcks acked mCopy
  if !lost.isEmpty then return .fail s!"{lost.length} new ACKed write(s) are not on the master"
  -- the old (restored) keys are still all there
  let old := missingAcks (← ackedRef.get) mCopy
  if !old.isEmpty then return .fail s!"{old.length} restored key(s) vanished under the new writes"
  for (pod, ip, isMaster) in ← nodesOf newCfg do
    if !isMaster then
      let equal ← waitForCondition s!"{pod} replicates the new writes" 180 do
        match ← c.ownCopy ip with
        | some rc => return diffCopies mCopy rc == (0, 0) && (missingAcks acked rc).isEmpty
        | none => return false
      if !equal then return .fail s!"the replica {pod} does not equal the master after the new writes"
  if (← nodesOf newCfg).length != newCfg.partitions * newCfg.replicas then
    return .fail "the new cluster's map has other nodes than its own"
  return .pass

def suite : TestSuite := {
  name := "wal-standby-restore"
  setup := do
    cleanupCluster newCfg
    cleanupCluster srcCfg
    deployCluster srcCfg
    discard <| waitClusterSettled srcCfg
    match ← kubectlApplyStdin standbyPodYaml with
    | .ok _ => pure ()
    | .error e => throw (IO.userError s!"the standby pod could not be created: {e.take 300}")
    if !(← kubectlWaitReady s!"pod/{standbyPod}" srcNs 180) then
      throw (IO.userError "the standby pod did not become Ready")
  onFailure := do
    dumpClusterDiagnostics newNs s!"app={newCfg.operatorName}"
    IO.eprintln s!"# standby status: {(← status).getD "none"}"
    IO.eprintln s!"# standby state: {(← stateText)}"
    IO.eprintln s!"# standby restore stderr: {(← sx "tail -c 2000 /tmp/restore.err 2>&1").toOption.getD ""}"
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", srcNs, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster newCfg
    cleanupCluster srcCfg
  tests := [
    { name := "T1: the standby follows the source under load: every ACKed write is on it; the follower is stopped at the master's position", run := t1 },
    { name := "T2: the whole source cluster (pods, PVCs, operator) is deleted", run := t2 },
    { name := "T3: a new cluster is built from nothing: every copy is empty", run := t3 },
    { name := "T4: flared --wal-standby-restore pushes the standby's copy into the new cluster; the standby's own record is unchanged", run := t4 },
    { name := "T5: the new cluster equals the standby key for key and value for value, holds every ACKed write, and its replica equals the master", run := t5 },
    { name := "T6: the new cluster serves writes and replicates them; the restored keys stay", run := t6 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyRestore

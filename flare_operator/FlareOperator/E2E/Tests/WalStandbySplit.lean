/-
  E2E/Tests/WalStandbySplit.lean — a standby split by partition: one follower PROCESS per partition, each with
  its own configuration and its own data_dir on its own volume, restored into a new cluster from the
  separate configurations (issue flare-standby-split; docs/WAL_STANDBY_FOLLOW.md "partition ごとの process").

  A real source cluster (2 partitions x 2 replicas, rocksdb on PVCs) is written under a client-like load
  (LoadWriter). In ONE extra pod (outside the node map) two `flared --wal-standby-follow` processes run:
  process 0 with /data0/standby.conf (only `[partition 0]`, data_dir /data0/p0) and process 1 with
  /data1/standby.conf (only `[partition 1]`, data_dir /data1/p1); /data0 and /data1 are two volumes, the way
  two disks would be. Each configuration states `cluster_partitions = 2`, the partition count of the cluster
  a restore goes to. The whole source cluster is then deleted and a NEW 2-partition FlareCluster is built.

  T1  the two processes are two processes with two data_dirs (nothing of the other partition in either), and
      each follows its own partition under a 40 s write load; the union of the two copies holds every ACKed
      write; both are stopped at the masters' positions (cursors and copies recorded).
  T2  the whole source cluster is deleted.
  T3  the new cluster is built from nothing: a master per partition, every copy EMPTY.
  T4  fail closed, nothing is pushed: (a) a configuration with only partition 1 and WITHOUT cluster_partitions
      exits 2 (the partitions must be 0..n-1 unless the count is stated); (b) cluster_partitions = 3 against
      the new 2-partition cluster is refused by the destination (partition_count_mismatch, exit != 0).
      Both new masters stay empty.
  T5  PART of the partitions from this configuration: `--wal-standby-restore /data0/standby.conf` pushes
      partition 0 only (exit 0, the recorded cursor); partition 1's new master stays empty.
  T6  the other partition from the OTHER configuration (process 1, as another host would): exit 0 and
      `result=pushed` with its cursor; each new master equals the standby copy of its partition key for key,
      every ACKed write is in the new cluster, replicas equal masters.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbySplit

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def commonConf : String :=
  "rocksdb-write-buffer-size-mb = 2\nrocksdb-wal-ttl-seconds = 60\nrocksdb-wal-size-limit-mb = 4\nrocksdb-block-cache-size-mb = 64"

/-- The source cluster. -/
def srcCfg : ClusterConfig :=
  { name := "walss", «namespace» := "flare-wal-split-src", partitions := 2, replicas := 2,
    debugPod := "debug-wal-split-src", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walss",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

/-- The NEW cluster: same partition count, another namespace, another name (so another UID). -/
def newCfg : ClusterConfig :=
  { name := "walsn", «namespace» := "flare-wal-split-new", partitions := 2, replicas := 2,
    debugPod := "debug-wal-split-new", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walsn",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

private def srcNs : String := srcCfg.«namespace»
private def newNs : String := newCfg.«namespace»
private def standbyPod : String := "wal-standby-split"
private def srcHost : String := s!"{srcCfg.name}-nodes-external.{srcNs}.svc.cluster.local"
private def newHost : String := s!"{newCfg.name}-nodes-external.{newNs}.svc.cluster.local"

private def ctxOf (cfg : ClusterConfig) (test : String) : Ctx :=
  { cfg := cfg, suite := "wal-standby-split", test := test }

private def parts : List Nat := [0, 1]

initialize ackedRef : IO.Ref (List WriteRec) ← IO.mkRef []
initialize cursorsRef : IO.Ref (List Nat) ← IO.mkRef []
initialize standbyCopiesRef : IO.Ref (List (List (String × String))) ← IO.mkRef []

/-! ## The standby pod: one process per partition, one volume per process -/

/-- The configuration of the process that follows partition `i`. -/
private def confOf (i : Nat) : String := s!"discovery = {srcHost}:12121
cluster_partitions = 2
max_batches = 500
max_response_bytes = 1048576
poll_interval_ms = 100
retry_initial_ms = 500
retry_max_ms = 5000
reseed_min_interval_s = 5
status_interval_s = 2
block_cache_mb = 32
write_buffer_mb = 16
[partition {i}]
data_dir = /data{i}/p{i}
"

private def standbyScript : String := s!"mkdir -p /data0/p0 /data1/p1
cat > /data0/standby.conf <<EOF
{confOf 0}EOF
cat > /data1/standby.conf <<EOF
{confOf 1}EOF
for i in 0 1; do
  (
    while true; do
      if [ -f /data$i/pause ]; then sleep 1; continue; fi
      flared --wal-standby-follow /data$i/standby.conf &
      echo $! > /data$i/pid
      wait $!
      echo \"exit $? $(date +%s)\" >> /data$i/exits
      sleep 1
    done
  ) &
done
wait
"

private def indentBlock (s : String) (n : Nat) : String :=
  String.intercalate "\n" (((s.splitOn "\n").filter (· != "")).map fun l => "".pushn ' ' n ++ l)

private def standbyPodYaml (image pull : String) : String := s!"apiVersion: v1
kind: Pod
metadata:
  name: {standbyPod}
  namespace: {srcNs}
  labels:
    app: wal-standby-split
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
        - name: disk0
          mountPath: /data0
        - name: disk1
          mountPath: /data1
  volumes:
    - name: disk0
      emptyDir: \{}
    - name: disk1
      emptyDir: \{}
"

private def sx (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c", cmd]

private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

private def status (p : Nat) : IO (Option String) := do
  match ← sx s!"cat /data{p}/p{p}/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (p : Nat) (key : String) : IO (Option String) := do
  return (← status p).bind fun l => kv l key

private def statusNat (p : Nat) (key : String) : IO (Option Nat) := do
  return (← statusField p key).bind (·.toNat?)

private def stateText (p : Nat) : IO String := do
  match ← sx s!"cat /data{p}/p{p}/STANDBY_STATE 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

private def stateField (p : Nat) (key : String) : IO (Option String) := do
  return ((← stateText p).splitOn "\n" |>.map (·.trim)).findSome? fun l =>
    if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none

private def stopProcess (p : Nat) : IO Bool := do
  discard <| sx s!"touch /data{p}/pause; kill -TERM $(cat /data{p}/pid) 2>/dev/null; true"
  waitForCondition s!"the follower process {p} is gone" 90 do
    match ← sx s!"kill -0 $(cat /data{p}/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

/-! ## Reading a cluster -/

private def statsOf (cfg : ClusterConfig) (ip : String) : IO (Option String) := do
  match ← execInDebugPod cfg.debugPod cfg.«namespace» s!"printf 'stats\\r\\n' | nc -w 3 {ip} {cfg.flarePort}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (cfg : ClusterConfig) (ip key : String) : IO (Option Nat) := do
  return (← statsOf cfg ip).bind fun o => (statOf o key).bind (·.toNat?)

/-- (pod, ip, is master, partition) of every node of `cfg` in its operator's map. -/
private def nodesOf (cfg : ClusterConfig) : IO (List (String × String × Bool × Nat)) := do
  let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
  let mut out : List (String × String × Bool × Nat) := []
  for e in parseNodeSync sync do
    let pod := podOfFqdn e.fqdn
    if let some ip ← getPodIp pod cfg.«namespace» then
      out := out ++ [(pod, ip, e.role == 0, e.partition.toNat)]
  return out

private def masterIp (cfg : ClusterConfig) (p : Nat) : IO (Option String) := do
  let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) p with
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

/-- The standby's copy of partition `p`, read from its own data_dir while its process is held. -/
private def standbyCopy (p : Nat) : IO (Option (List (String × String))) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      s!"flared --dump-checkpoint /data{p}/p{p}/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-- Run the product's restore with the configuration `conf` from the standby pod; (exit code, stdout, stderr). -/
private def runRestore (conf : String) (extra : String := "") : IO (Option (Nat × String × String)) := do
  match ← kubectlLong 900 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      s!"flared --wal-standby-restore {conf} {newHost}:12121 {extra} >/tmp/restore.out 2>/tmp/restore.err; echo \"exit=$?\""] with
  | .error _ => return none
  | .ok o =>
    let code := ((o.splitOn "exit=").getLast?.getD "").trim.toNat?.getD 999
    let out := (← sx "cat /tmp/restore.out").toOption.getD ""
    let err := (← sx "tail -c 1500 /tmp/restore.err").toOption.getD ""
    return some (code, out, err)

/-- Items in the master of partition `p` of the new cluster (unreadable counts as non-empty). -/
private def newMasterItems (p : Nat) : IO Nat := do
  match ← masterIp newCfg p with
  | some ip => return (← statNat newCfg ip "curr_items").getD 999999
  | none => return 999999

private def newItems : IO (List (String × Nat)) := do
  let mut out := []
  for (pod, ip, _, _) in ← nodesOf newCfg do
    out := out ++ [(pod, (← statNat newCfg ip "curr_items").getD 999999)]
  return out

/-! ## Tests -/

private def t1 : IO TestResult := do
  let c := ctxOf srcCfg "t1-two-processes-follow-under-load"
  -- two processes, two configurations, two data_dirs on two volumes; nothing of the other partition in either
  let pid0 := ((← sx "cat /data0/pid").toOption.getD "").trim
  let pid1 := ((← sx "cat /data1/pid").toOption.getD "").trim
  if pid0 == "" || pid1 == "" || pid0 == pid1 then
    return .fail s!"the followers are not two processes (pids `{pid0}` / `{pid1}`)"
  for p in parts do
    let other := 1 - p
    match ← sx s!"test ! -e /data{p}/p{other} && test ! -e /data{other}/p{p} && test $(grep -c '^\\[partition' /data{p}/standby.conf) = 1 && echo separate" with
    | .ok o => if !containsSubstr o "separate" then return .fail s!"the data of process {p} is not separate from the other's"
    | .error e => return .fail (unobservable s!"the standby pod is not reachable: {e.take 200}")
  let seeded ← waitForCondition "both processes seeded and following their partition" 300 do
    let mut all := true
    for p in parts do
      if (← stateField p "phase") != some "following" || (← statusField p "phase") != some "following" then all := false
    return all
  if !seeded then
    return .fail s!"the standby did not seed (status {(← status 0).getD "none"} / {(← status 1).getD "none"})"
  for p in parts do
    if (← statusField p "partition") != some (toString p) then
      return .fail s!"process {p} reports another partition: {(← status p).getD "none"}"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "s1" srcHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 40000
  let some res ← c.stopLoad "s1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 500 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  let caught ← waitForCondition "each process at its master's position" 300 do
    let mut all := true
    for p in parts do
      let some ip ← masterIp srcCfg p | return false
      let head := (← statNat srcCfg ip "rocksdb_latest_sequence_number").getD 0
      let cursor := (← statusNat p "cursor").getD 0
      if !(head > 0 && cursor ≥ head && (← statusField p "phase") == some "following") then all := false
    return all
  if !caught then return .fail s!"the standby did not reach the masters' positions (status {(← status 0).getD "none"} / {(← status 1).getD "none"})"
  for p in parts do
    if !(← stopProcess p) then return .fail s!"the follower process {p} did not stop"
  let mut cursors : List Nat := []
  let mut copies : List (List (String × String)) := []
  for p in parts do
    cursors := cursors ++ [(← statusNat p "cursor").getD 0]
    let some copy ← standbyCopy p | return .fail (unobservable s!"the standby's database of partition {p} could not be read")
    if copy.length < 20 then return .fail (notSetUp s!"partition {p} holds only {copy.length} key(s) on the standby")
    copies := copies ++ [copy]
  let lost := missingAcks acked (copies.foldl (· ++ ·) [])
  c.event s!"standby: cursors {cursors}, keys {copies.map (·.length)}; ACKed writes {acked.length}, missing on the standby {lost.length}"
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  ackedRef.set acked
  cursorsRef.set cursors
  standbyCopiesRef.set copies
  return .pass

private def t2 : IO TestResult := do
  if (← cursorsRef.get).isEmpty then return .fail (notSetUp "T1 did not leave a standby position")
  cleanupCluster srcCfg
  let gone ← waitForCondition "no pod and no PVC of the source cluster" 180 do
    let pods ← kubectl ["get", "pods", "-n", srcNs, "-l", s!"cluster={srcCfg.name}", "-o", "name"]
    let pvcs ← kubectl ["get", "pvc", "-n", srcNs, "-o", "name"]
    let podsGone := match pods with | .ok o => o.trim.isEmpty | .error _ => false
    let pvcsGone := match pvcs with | .ok o => !containsSubstr o srcCfg.name | .error _ => false
    return podsGone && pvcsGone
  if !gone then return .fail "the source cluster's pods or PVCs are still there"
  match ← sx "test -d /data0/p0/flare.rocksdb && test -d /data1/p1/flare.rocksdb && echo present" with
  | .ok o => if containsSubstr o "present" then return .pass else return .fail "the standby's data is gone"
  | .error e => return .fail (unobservable s!"the standby pod is not reachable: {e.take 200}")

private def t3 : IO TestResult := do
  deployCluster newCfg
  if !(← waitClusterSettled newCfg 300) then return .fail (notSetUp "the new cluster did not settle")
  let nodes ← nodesOf newCfg
  if nodes.length != newCfg.partitions * newCfg.replicas then
    return .fail (notSetUp s!"the new cluster has {nodes.length} node(s) in its map")
  for p in parts do
    if (← masterIp newCfg p).isNone then return .fail (notSetUp s!"no master for partition {p}")
  for (pod, n) in ← newItems do
    if n != 0 then return .fail (notSetUp s!"{pod} holds {n} item(s): not an empty first build")
  return .pass

/-- Fail closed: a configuration that cannot say where its partitions land pushes nothing. -/
private def t4 : IO TestResult := do
  let c := ctxOf newCfg "t4-refused-nothing-pushed"
  -- (a) only partition 1 and no cluster_partitions: the partitions must be 0..n-1
  discard <| sx "grep -v '^cluster_partitions' /data1/standby.conf > /tmp/no-count.conf"
  let some (codeA, outA, errA) ← runRestore "/tmp/no-count.conf" | return .fail "the restore command could not be run"
  c.event s!"(a) exit={codeA} stderr=[{errA.trim.take 300}]"
  if codeA != 2 then return .fail s!"(a) the restore exited {codeA}, not 2 (usage: the partitions are not 0..n-1)"
  if !containsSubstr errA "cluster_partitions" then return .fail s!"(a) the refusal does not name cluster_partitions: {errA.trim.take 300}"
  if containsSubstr outA "result=pushed" then return .fail s!"(a) something was pushed: {outA.trim.take 300}"
  -- (b) a stated count that is not the new cluster's: the destination refuses
  discard <| sx "sed 's/^cluster_partitions.*/cluster_partitions = 3/' /data0/standby.conf > /tmp/count3.conf"
  let some (codeB, outB, errB) ← runRestore "/tmp/count3.conf" | return .fail "the restore command could not be run"
  c.event s!"(b) exit={codeB} stdout=[{outB.trim.take 300}] stderr=[{errB.trim.take 300}]"
  if codeB == 0 then return .fail "(b) a restore with another partition count than the new cluster's exited 0"
  if containsSubstr outB "result=pushed" then return .fail s!"(b) something was pushed: {outB.trim.take 300}"
  for (pod, n) in ← newItems do
    if n != 0 then return .fail s!"{pod} holds {n} item(s) after the refused restores: something was pushed"
  return .pass

/-- Part of the partitions from this configuration. -/
private def t5 : IO TestResult := do
  let c := ctxOf newCfg "t5-restore-partition-0-from-its-own-configuration"
  let cursors ← cursorsRef.get
  let some (code, out, err) ← runRestore "/data0/standby.conf" | return .fail "the restore command could not be run"
  c.event s!"restore exit={code} stdout=[{out.trim.take 600}]"
  if code != 0 then return .fail s!"the restore did not exit 0 (exit={code}): {out.trim.take 300}\n{err}"
  let line := ((out.splitOn "\n").map (·.trim)).find? (·.startsWith "restore partition=0 ")
  match line with
  | none => return .fail s!"no result line for partition 0: {out.trim.take 300}"
  | some l =>
    if kv l "result" != some "pushed" then return .fail s!"partition 0 was not pushed: {l}"
    if kv l "cursor" != some (toString (cursors.getD 0 0)) then
      return .fail s!"partition 0: the pushed cursor is {(kv l "cursor").getD "?"}, the standby held {cursors.getD 0 0}"
  if containsSubstr out "partition=1" then return .fail s!"the restore of process 0 touched partition 1: {out.trim.take 300}"
  if (← newMasterItems 0) == 0 then return .fail "the new master of partition 0 is still empty after its push"
  if (← newMasterItems 1) != 0 then return .fail "the new master of partition 1 holds data: only partition 0 was pushed"
  return .pass

/-- The replicas' follow state and node map, for a failure message: pod, partition, role, follow state. -/
private def replicaDiag (nodes : List (String × String × Bool × Nat)) : IO String := do
  let mut parts : List String := []
  for (pod, ip, isMaster, part) in nodes do
    let fs := (← statsOf newCfg ip).bind (fun o => statOf o "repl_follow_state")
    parts := parts ++ [s!"{pod} p{part} {if isMaster then "master" else "replica"} follow={fs.getD "?"}"]
  return String.intercalate "; " parts

/-- The (pod, partition, role) assignment of a node map snapshot, for the log. -/
private def replicaPlacement (nodes : List (String × String × Bool × Nat)) : String :=
  ", ".intercalate (nodes.map fun (pod, _, m, p) => s!"{pod}=p{p}/{if m then "master" else "replica"}")

/-- Whether every replica equals the master of the partition it belongs to NOW (one node map snapshot per call binds each
    replica to its partition and that partition's master, and must be unchanged after the comparison: after a restore the replica repair can rebuild a replica into the other
    partition), is following, and each partition has its expected replicas. `none` = yes, else why not. -/
private def replicasMatchNow (c : Ctx) : IO (Option String) := do
  -- one snapshot of the node map binds every replica to its partition AND to
  -- that partition's master (no second read of the master: a replica moved
  -- by repair between two reads would mix an old assignment with a new
  -- master), and the snapshot must still hold after the comparison
  let nodes ← nodesOf newCfg
  for p in parts do
    let n := (nodes.filter fun (_, _, isMaster, part) => part == p && !isMaster).length
    if n != newCfg.replicas - 1 then
      return some s!"partition {p} has {n} replica(s), expected {newCfg.replicas - 1}"
  for (pod, ip, isMaster, part) in nodes do
    if !isMaster then
      let some (_, mIp, _, _) := nodes.find? (fun (_, _, m, q) => m && q == part)
        | return some s!"no master for partition {part} (of {pod})"
      let some mCopy ← c.ownCopy mIp | return some s!"the master copy of partition {part} could not be read"
      let some rc ← c.ownCopy ip | return some s!"the copy of {pod} could not be read"
      let (missing, extra) := diffCopies mCopy rc
      if missing != 0 || extra != 0 then
        return some s!"{pod} (partition {part}) differs from its master: {missing} missing or other value, {extra} extra"
      let fs := (← statsOf newCfg ip).bind (fun o => statOf o "repl_follow_state")
      if fs != some "following" then
        return some s!"{pod} (partition {part}) equals its master but its follow state is {fs.getD "?"}"
  let after ← nodesOf newCfg
  if after != nodes then
    return some s!"the node map changed during the comparison (before {replicaPlacement nodes}, after {replicaPlacement after}); compared again"
  return none

/-- The other partition from the other configuration (as another host would). -/
private def t6 : IO TestResult := do
  let c := ctxOf newCfg "t6-restore-partition-1-from-the-other-configuration"
  let cursors ← cursorsRef.get
  let acked ← ackedRef.get
  let sCopies ← standbyCopiesRef.get
  let some (code, out, err) ← runRestore "/data1/standby.conf" | return .fail "the restore command could not be run"
  c.event s!"restore exit={code} stdout=[{out.trim.take 600}]"
  if code != 0 then return .fail s!"the restore did not exit 0 (exit={code}): {out.trim.take 300}\n{err}"
  let line := ((out.splitOn "\n").map (·.trim)).find? (·.startsWith "restore partition=1 ")
  match line with
  | none => return .fail s!"no result line for partition 1: {out.trim.take 300}"
  | some l =>
    if kv l "result" != some "pushed" then return .fail s!"partition 1 was not pushed: {l}"
    if kv l "cursor" != some (toString (cursors.getD 1 0)) then
      return .fail s!"partition 1: the pushed cursor is {(kv l "cursor").getD "?"}, the standby held {cursors.getD 1 0}"
  if !(← waitClusterSettled newCfg 300) then c.event "the new cluster did not settle in time; the contents decide"
  let mut allMaster : List (String × String) := []
  for p in parts do
    let some mIp ← masterIp newCfg p | return .fail s!"the new cluster has no master for partition {p} after the restore"
    let some mCopy ← c.ownCopy mIp | return .fail (unobservable s!"the new master's copy of partition {p} could not be read")
    let sCopy := sCopies.getD p []
    let (missing, extra) := diffCopies sCopy mCopy
    c.event s!"partition {p}: standby {sCopy.length} keys, new master {mCopy.length} keys; missing {missing}, extra {extra}"
    if missing != 0 || extra != 0 then
      return .fail s!"partition {p}: the new master differs from the standby: {missing} missing or with another value, {extra} extra"
    allMaster := allMaster ++ mCopy
  -- replicas: each against the master of the partition it belongs to now, re-read on every check
  let whyRef ← IO.mkRef (none : Option String)
  let equal ← waitForCondition "every replica equals its current partition's master and follows it" 180 do
    let w ← replicasMatchNow c
    whyRef.set w
    return w.isNone
  if !equal then
    return .fail s!"a replica does not hold its current master's copy ({(← whyRef.get).getD "?"}); node map: {← replicaDiag (← nodesOf newCfg)}"
  let lost := missingAcks acked allMaster
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) of the source are not in the new cluster (first: {(lost.head?.map (·.key)).getD "?"})"
  -- the standby's own records were not changed by either restore
  for p in parts do
    if (← stateField p "phase") != some "following" then return .fail s!"the record of process {p} changed during the restore"
  return .pass

def suite : TestSuite := {
  name := "wal-standby-split"
  setup := do
    cleanupCluster newCfg
    cleanupCluster srcCfg
    deployCluster srcCfg
    discard <| waitClusterSettled srcCfg
    let (image, pull) ← standbyImage srcCfg
    match ← kubectlApplyStdin (standbyPodYaml image pull) with
    | .ok _ => pure ()
    | .error e => throw (IO.userError s!"the standby pod could not be created: {e.take 300}")
    if !(← kubectlWaitReady s!"pod/{standbyPod}" srcNs 180) then
      throw (IO.userError "the standby pod did not become Ready")
  onFailure := do
    dumpClusterDiagnostics newNs s!"app={newCfg.operatorName}"
    IO.eprintln s!"# standby status: {(← status 0).getD "none"} / {(← status 1).getD "none"}"
    IO.eprintln s!"# standby restore stderr: {(← sx "tail -c 2000 /tmp/restore.err 2>&1").toOption.getD ""}"
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", srcNs, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster newCfg
    cleanupCluster srcCfg
  tests := [
    { name := "T1: two follower processes (own configuration, own data_dir on its own volume) follow one partition each under load: every ACKed write is on them", run := t1 },
    { name := "T2: the whole source cluster (pods, PVCs, operator) is deleted", run := t2 },
    { name := "T3: a new 2-partition cluster is built from nothing: every copy is empty", run := t3 },
    { name := "T4: a subset without cluster_partitions (exit 2) and a wrong cluster_partitions (refused by the destination) push NOTHING", run := t4 },
    { name := "T5: process 0's configuration restores partition 0 only (cluster_partitions = 2); partition 1's new master stays empty", run := t5 },
    { name := "T6: the other configuration restores partition 1; each new master equals the standby's partition, every ACKed write is there, replicas equal masters", run := t6 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbySplit

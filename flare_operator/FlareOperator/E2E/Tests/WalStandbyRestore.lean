/-
  E2E/Tests/WalStandbyRestore.lean — rebuilding a NEW cluster from the external standby
  (issue flare-wal-standby-restore, F4; docs/WAL_STANDBY_FOLLOW.md §9).

  A real source cluster (2 partitions x 2 replicas, rocksdb on PVCs) is written under a client-like
  load (LoadWriter: every write recorded with its reply) while the product's own
  `flared --wal-standby-follow` runs in one extra pod (outside the node map, as in the
  wal-standby-follow suite) and follows BOTH partitions. The follower is stopped at the masters'
  positions, the WHOLE source cluster is deleted (StatefulSet, pods, PVCs, operator), a NEW
  FlareCluster is built (own namespace, own UID, first build approved by the setup), and the
  standby's copies are pushed into it with `flared --wal-standby-restore` (repl_snapshot_push) from
  the standby pod.

  T1  seed and load: under a 40 s write load every ACKed write is on the standby (both partitions
      hold data); the follower is stopped at the masters' positions (cursors and copies recorded).
  T2  the whole source cluster is deleted: no pod, no PVC, no StatefulSet of it is left.
  T3  the new cluster is built from nothing: every pod Active, a master per partition, and every
      copy EMPTY (curr_items 0), as the restore requires.
  T4  (a) partition 1's standby record is made not match its database; the restore exits 3 and
      pushes NOTHING (not even the valid partition 0, which is judged first): both new masters stay
      empty. The record is put back afterwards.
  T5  (c) the restore pushes both partitions: exit 0, `result=pushed` for each with its recorded
      cursor, and the standby's own records are unchanged.
  T6  contents: each new master's copy equals the standby's copy of that partition key for key and
      value for value, every ACKed write of the source is in the new cluster, replicas equal masters.
  T7  the new cluster serves: a new write load is ACKed, replicates, the restored keys stay.
  T8  (b) a NEW cluster that took ONE write is refused: the restore exits 6 and pushes nothing, a
      raw `repl_snapshot_push ... restore=1` to the master that holds the key (and, after the key
      is deleted, to the same master that holds nothing but has a write history) is answered
      `SERVER_ERROR restore_destination_not_empty`, and the key and its value did not change.

  T9  (d) the restore of partition 0 is throttled (snapshot_bwlimit_kbps) and a client keeps writing to
      a fresh new cluster from the moment the destination master reports `rocksdb_restore_reserved 1`:
      at least one write is refused (SERVER_ERROR, not STORED), every STORED write is on a master after
      the restore, the standby's partition 0 is complete, and the refused keys can be written afterwards.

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
  { name := "walrs", «namespace» := "flare-wal-restore-src", partitions := 2, replicas := 2,
    debugPod := "debug-wal-restore-src", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walrs",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

/-- The NEW cluster: same partition count, another namespace, another name (so another UID). -/
def newCfg : ClusterConfig :=
  { name := "walrn", «namespace» := "flare-wal-restore-new", partitions := 2, replicas := 2,
    debugPod := "debug-wal-restore-new", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-walrn",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    extraFlaredConf := commonConf }

private def srcNs : String := srcCfg.«namespace»
private def newNs : String := newCfg.«namespace»
private def standbyPod : String := "wal-standby"
private def srcHost : String := s!"{srcCfg.name}-nodes-external.{srcNs}.svc.cluster.local"
private def newHost : String := s!"{newCfg.name}-nodes-external.{newNs}.svc.cluster.local"

/-- Remove a cluster so that the next one in the same namespace is a first build: the operator
    pod that is still terminating after `cleanupCluster` can write the node map ConfigMap and
    renew the Lease once more, and a node map without its history record is HELD by the next
    operator (never treated as a first build). Wait until no operator or flared pod of the old
    cluster is left, then delete those objects again. -/
private def cleanupForRebuild (cfg : ClusterConfig) : IO Unit := do
  let ns := cfg.«namespace»
  cleanupCluster cfg
  discard <| waitForCondition s!"no pod of {cfg.name} left in {ns}" 180 do
    match ← kubectl ["get", "pods", "-n", ns, "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] with
    | .ok out =>
      return !(out.splitOn "\n").any fun p =>
        p.startsWith cfg.operatorName || p.startsWith s!"{cfg.name}-nodes-"
    | .error _ => return false
  kubectlDelete "configmap" s!"{cfg.name}-node-map" ns
  kubectlDelete "configmap" s!"{cfg.name}-history" ns
  kubectlDelete "lease" s!"{cfg.name}-operator-lease" ns

private def ctxOf (cfg : ClusterConfig) (test : String) : Ctx :=
  { cfg := cfg, suite := "wal-standby-restore", test := test }

/-- What the tests hand to each other: the source's ACKed writes, the standby's cursor and copy. -/
initialize ackedRef : IO.Ref (List WriteRec) ← IO.mkRef []
initialize cursorsRef : IO.Ref (List Nat) ← IO.mkRef []
initialize standbyCopiesRef : IO.Ref (List (List (String × String))) ← IO.mkRef []
initialize stateBeforeRef : IO.Ref (List String) ← IO.mkRef []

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
[partition 1]
data_dir = /data/p1
"

private def standbyScript : String := s!"mkdir -p /data/p0 /data/p1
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
  namespace: {srcNs}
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

private def sx (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c", cmd]

private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

private def parts : List Nat := List.range srcCfg.partitions

private def status (p : Nat) : IO (Option String) := do
  match ← sx s!"cat /data/p{p}/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (p : Nat) (key : String) : IO (Option String) := do
  return (← status p).bind fun l => kv l key

private def statusNat (p : Nat) (key : String) : IO (Option Nat) := do
  return (← statusField p key).bind (·.toNat?)

private def stateText (p : Nat) : IO String := do
  match ← sx s!"cat /data/p{p}/STANDBY_STATE 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

private def stateField (p : Nat) (key : String) : IO (Option String) := do
  return ((← stateText p).splitOn "\n" |>.map (·.trim)).findSome? fun l =>
    if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none

private def statesText : IO (List String) := parts.mapM stateText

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

/-- (pod, ip, is master, partition) of every node of `cfg` in its operator's map. -/
/-- (pod, ip, master?, partition) of every registered node. The partition stays an
    `Int`: a proxy's is -1, and `toNat` made it partition 0, so a proxy (or a pod that
    was one when the map was read) was compared as partition 0's replica (full
    matrix 49689041819, T6). -/
private def nodesOf (cfg : ClusterConfig) : IO (List (String × String × Bool × Int)) := do
  let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
  let mut out : List (String × String × Bool × Int) := []
  for e in parseNodeSync sync do
    let pod := podOfFqdn e.fqdn
    if let some ip ← getPodIp pod cfg.«namespace» then
      out := out ++ [(pod, ip, e.role == 0, e.partition)]
  return out

/-- The slaves of partition `p` in the map now (a proxy is in none). -/
private def replicasOf (cfg : ClusterConfig) (p : Nat) : IO (List (String × String)) := do
  return ((← nodesOf cfg).filter fun (_, _, isMaster, part) => part == Int.ofNat p && !isMaster).map fun (pod, ip, _, _) => (pod, ip)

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

/-- The standby's copy of partition `p`, read from its files while the follower is held. -/
private def standbyCopy (p : Nat) : IO (Option (List (String × String))) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      s!"flared --dump-checkpoint /data/p{p}/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-- Run the product's restore from the standby pod; (exit code, stdout, stderr). -/
private def runRestore (extra : String := "") : IO (Option (Nat × String × String)) := do
  match ← kubectlLong 900 ["exec", standbyPod, "-n", srcNs, "--", "sh", "-c",
      s!"flared --wal-standby-restore /data/standby.conf {newHost}:12121 {extra} >/tmp/restore.out 2>/tmp/restore.err; echo \"exit=$?\""] with
  | .error _ => return none
  | .ok o =>
    let code := ((o.splitOn "exit=").getLast?.getD "").trim.toNat?.getD 999
    let out := (← sx "cat /tmp/restore.out").toOption.getD ""
    let err := (← sx "tail -c 1500 /tmp/restore.err").toOption.getD ""
    return some (code, out, err)

/-- Items in every node of the new cluster (a node that cannot be read counts as non-empty). -/
private def newItems : IO (List (String × Nat)) := do
  let mut out := []
  for (pod, ip, _, _) in ← nodesOf newCfg do
    out := out ++ [(pod, (← statNat newCfg ip "curr_items").getD 999999)]
  return out

/-! ## Tests -/

private def t1 : IO TestResult := do
  let c := ctxOf srcCfg "t1-seed-and-load"
  let seeded ← waitForCondition "the standby seeded and following (every partition)" 300 do
    let mut all := true
    for p in parts do
      if (← stateField p "phase") != some "following" || (← statusField p "phase") != some "following" then all := false
    return all
  if !seeded then
    return .fail s!"the standby did not seed (status {(← status 0).getD "none"} / {(← status 1).getD "none"})"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "r1" srcHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 40000
  let some res ← c.stopLoad "r1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 500 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  let caught ← waitForCondition "the standby at every master's position" 300 do
    let mut all := true
    for p in parts do
      let some ip ← masterIp srcCfg p | return false
      let head := (← statNat srcCfg ip "rocksdb_latest_sequence_number").getD 0
      let cursor := (← statusNat p "cursor").getD 0
      if !(head > 0 && cursor ≥ head && (← statusField p "phase") == some "following") then all := false
    return all
  if !caught then return .fail s!"the standby did not reach the masters' positions (status {(← status 0).getD "none"} / {(← status 1).getD "none"})"
  if !(← stopStandby) then return .fail "the follower did not stop"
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
  stateBeforeRef.set (← statesText)
  return .pass

private def t2 : IO TestResult := do
  if (← cursorsRef.get).isEmpty then return .fail (notSetUp "T1 did not leave a standby position")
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
  match ← sx "test -d /data/p0/flare.rocksdb && test -d /data/p1/flare.rocksdb && echo present" with
  | .ok o => if containsSubstr o "present" then return .pass else return .fail "the standby's data is gone"
  | .error e => return .fail (unobservable s!"the standby pod is not reachable: {e.take 200}")

private def t3 : IO TestResult := do
  deployCluster newCfg
  let settled ← waitClusterSettled newCfg 300
  if !settled then return .fail (notSetUp "the new cluster did not settle")
  let nodes ← nodesOf newCfg
  if nodes.length != newCfg.partitions * newCfg.replicas then
    return .fail (notSetUp s!"the new cluster has {nodes.length} node(s) in its map")
  for p in parts do
    if (← masterIp newCfg p).isNone then return .fail (notSetUp s!"no master for partition {p}")
  for (pod, n) in ← newItems do
    if n != 0 then return .fail (notSetUp s!"{pod} holds {n} item(s): not an empty first build")
  return .pass

/-- (a) a later partition's record does not match its database: nothing is pushed. -/
private def t4 : IO TestResult := do
  let c := ctxOf newCfg "t4-later-partition-refused-nothing-pushed"
  let stateBefore ← stateText 1
  discard <| sx "cp /data/p1/STANDBY_STATE /data/p1/STANDBY_STATE.bak && sed -i 's/^local_incarnation .*/local_incarnation CORRUPT/' /data/p1/STANDBY_STATE"
  if (← stateField 1 "local_incarnation") != some "CORRUPT" then
    return .fail (notSetUp "the record of partition 1 could not be changed")
  let r ← runRestore
  -- put the record back whatever happened
  discard <| sx "cp /data/p1/STANDBY_STATE.bak /data/p1/STANDBY_STATE"
  let some (code, out, err) := r | return .fail "the restore command could not be run"
  c.event s!"restore exit={code} stdout=[{out.trim.take 300}] stderr=[{err.trim.take 400}]"
  if (← stateText 1) != stateBefore then return .fail (notSetUp "the record of partition 1 was not put back")
  if code != 3 then return .fail s!"the restore exited {code}, not 3 (a copy that does not match its record)"
  if containsSubstr out "result=pushed" then return .fail s!"something was pushed: {out.trim.take 300}"
  if !containsSubstr err "partition 1" then return .fail s!"the refusal does not name partition 1: {err.trim.take 300}"
  for (pod, n) in ← newItems do
    if n != 0 then return .fail s!"{pod} holds {n} item(s) after a refused restore: something was pushed"
  return .pass

/-- (c) the restore pushes both partitions. -/
private def t5 : IO TestResult := do
  let c := ctxOf newCfg "t5-restore-push"
  let cursors ← cursorsRef.get
  let before ← stateBeforeRef.get
  c.event s!"flared --wal-standby-restore -> {newHost}:12121"
  let some (code, out, err) ← runRestore | return .fail "the restore command could not be run"
  c.event s!"restore exit={code} stdout=[{out.trim.take 600}]"
  if code != 0 then return .fail s!"the restore did not exit 0 (exit={code}): {out.trim.take 300}\n{err}"
  for p in parts do
    let line := ((out.splitOn "\n").map (·.trim)).find? (·.startsWith s!"restore partition={p} ")
    match line with
    | none => return .fail s!"no result line for partition {p}: {out.trim.take 300}"
    | some l =>
      if kv l "result" != some "pushed" then return .fail s!"partition {p} was not pushed: {l}"
      if kv l "cursor" != some (toString (cursors.getD p 0)) then
        return .fail s!"partition {p}: the pushed cursor is {(kv l "cursor").getD "?"}, the standby held {cursors.getD p 0}"
  -- the standby's own records are untouched by the restore
  if (← statesText) != before then return .fail "a STANDBY_STATE changed during the restore"
  return .pass

/-- Up to 20 keys of `a` that `b` lacks or holds with another value. -/
private def sampleKeys (a b : List (String × String)) : List String :=
  let bi : Std.HashMap String String := b.foldl (fun h (k, v) => h.insert k v) {}
  ((a.filter fun (k, v) => bi.get? k != some v).map (·.1)).take 20

private def statLines (o : String) : String :=
  String.intercalate "\n" (((o.splitOn "\n").map (fun l => (l.replace "\r" "").trim)).filter fun l =>
    ["follow", "lsn", "repair", "corrupt", "wal_"].any (containsSubstr l ·))

/-- One comparison of a replica with a master's copy, as a line: counts and sample keys both ways. -/
private def compareLine (label : String) (m r : List (String × String)) : String :=
  let (missing, extra) := diffCopies m r
  s!"{label}: master {m.length} keys, replica {r.length} keys; missing {missing} (e.g. {sampleKeys m r}), extra {extra} (e.g. {sampleKeys r m})"

private def t6 : IO TestResult := do
  let c := ctxOf newCfg "t6-contents"
  let acked ← ackedRef.get
  let sCopies ← standbyCopiesRef.get
  let ok ← waitClusterSettled newCfg 300
  if !ok then c.event "the new cluster did not settle in time; the contents decide"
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
    -- the partition's replicas are read from the map on every poll (a pod that
    -- joins as a proxy is seated as a slave seconds later), and the partition
    -- must have all of them (replicas - 1) before the copies decide
    let want := newCfg.replicas - 1
    let lastSeen ← IO.mkRef ""
    let equal ← waitForCondition s!"partition {p} has {want} replica(s), each holding the master's copy" 180 do
      let rs ← replicasOf newCfg p
      if rs.length != want then
        lastSeen.set s!"partition {p} has {rs.length} replica(s) in the map: {rs.map (·.1)}"
        return false
      let mut all := true
      for (pod, ip) in rs do
        match ← c.ownCopy ip with
        | some rc =>
          if diffCopies mCopy rc != (0, 0) then
            lastSeen.set (compareLine pod mCopy rc)
            all := false
        | none =>
          lastSeen.set s!"{pod}'s copy could not be read"
          all := false
      return all
    if !equal then
      let sync ← operatorTcpCmd newCfg.debugPod newNs newCfg.operatorName newCfg.operatorPort "node sync"
      c.event s!"T6 DIAG partition {p}: {← lastSeen.get}; node sync: {sync.trim.take 2000}"
      return .fail s!"partition {p}: its replicas did not hold the master's copy within 180 s ({← lastSeen.get})"
  let lost := missingAcks acked allMaster
  if !lost.isEmpty then
    return .fail s!"{lost.length} ACKed write(s) of the source are not in the new cluster (first: {(lost.head?.map (·.key)).getD "?"})"
  return .pass

/-- What T7 records when it fails, before the cluster is deleted: the differences, every pod's
    role/state, the follow/lsn/repair stats of every node, the operator's repair lines and the tail
    of every pod log. -/
private def t7Diagnose (c : Ctx) (why : String) : IO Unit := do
  c.event s!"T7 DIAG begin: {why}"
  let sync ← operatorTcpCmd newCfg.debugPod newNs newCfg.operatorName newCfg.operatorPort "node sync"
  c.event s!"T7 DIAG node sync (fqdn port role state partition balance): {sync.trim.take 3000}"
  let nodes ← nodesOf newCfg
  for p in parts do
    let some mIp := (nodes.find? fun (_, _, m, part) => m && part == Int.ofNat p).map (·.2.1)
      | c.event s!"T7 DIAG partition {p}: no master"; continue
    let mCopy ← c.ownCopy mIp
    for (pod, ip, isMaster, part) in nodes do
      if part == Int.ofNat p then
        match ← statsOf newCfg ip with
        | some o => c.event s!"T7 DIAG {pod} (partition {p}, master={isMaster}) stats: {statLines o}"
        | none => c.event s!"T7 DIAG {pod} stats unreadable"
        if !isMaster then
          match mCopy, ← c.ownCopy ip with
          | some m, some r => c.event s!"T7 DIAG {compareLine s!"partition {p} {pod}" m r}"
          | _, _ => c.event s!"T7 DIAG partition {p} {pod}: a copy could not be read"
  let opLog ← kubectlLogsLabel "app=flare-operator" newNs 3000
  let repairLines := ((opLog.splitOn "\n").filter fun l =>
    containsSubstr l "REPLICA REPAIR" || containsSubstr l "repair-ledger" || containsSubstr l "repair ledger")
  c.event s!"T7 DIAG operator repair lines ({repairLines.length}): {String.intercalate "\n" (repairLines.take 100)}"
  for (pod, _, _, _) in nodes do
    c.event s!"T7 DIAG log of {pod} (last 300 lines):\n{← kubectlLogs pod newNs 300}"
  c.event "T7 DIAG end"

/-- A replica must equal its master's copy: the master is read again every poll (a write may still
    be in flight), and when the wait runs out both the first and the last comparison are reported. -/
private def t7ReplicaEquals (c : Ctx) (pod ip mIp : String) (first : List (String × String)) : IO Bool := do
  let ok ← waitForCondition s!"{pod} replicates the new writes" 180 do
    match ← c.ownCopy mIp, ← c.ownCopy ip with
    | some m, some rc => return diffCopies m rc == (0, 0)
    | _, _ => return false
  if ok then return true
  match ← c.ownCopy mIp, ← c.ownCopy ip with
  | some m, some rc =>
    c.event s!"T7 {compareLine s!"{pod} vs the master's copy read before the wait" first rc}"
    c.event s!"T7 {compareLine s!"{pod} vs the master's copy read after the wait" m rc}"
  | _, _ => c.event s!"T7 {pod}: a copy could not be read after the wait"
  return false

private def t7Run (c : Ctx) : IO TestResult := do
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "r2" newHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 25000
  let some res ← c.stopLoad "r2" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 200 then return .fail s!"the new cluster ACKed only {acked.length} writes"
  let old ← ackedRef.get
  for p in parts do
    let some mIp ← masterIp newCfg p | return .fail s!"the new cluster has no master for partition {p}"
    let some mCopy ← c.ownCopy mIp | return .fail (unobservable "the master's copy could not be read")
    for (pod, ip, isMaster, part) in ← nodesOf newCfg do
      if part == Int.ofNat p && !isMaster then
        if !(← t7ReplicaEquals c pod ip mIp mCopy) then
          return .fail s!"the replica {pod} does not equal the master after the new writes"
  -- every new and every restored ACKed write is somewhere in the cluster
  let mut all : List (String × String) := []
  for p in parts do
    let some mIp ← masterIp newCfg p | return .fail "no master"
    let some mCopy ← c.ownCopy mIp | return .fail (unobservable "the master's copy could not be read")
    all := all ++ mCopy
  if !(missingAcks acked all).isEmpty then return .fail "a new ACKed write is not on a master"
  if !(missingAcks old all).isEmpty then return .fail "a restored key vanished under the new writes"
  if (← nodesOf newCfg).length != newCfg.partitions * newCfg.replicas then
    return .fail "the new cluster's map has other nodes than its own"
  return .pass

private def t7 : IO TestResult := do
  let c := ctxOf newCfg "t7-serves-and-replicates"
  let r ← t7Run c
  match r with
  | .pass => pure ()
  | _ => t7Diagnose c "T7 did not pass"
  return r

/-- (b) a new cluster that took one write is refused, and nothing in it changes. -/
private def t8 : IO TestResult := do
  let c := ctxOf newCfg "t8-non-empty-destination-refused"
  -- a fresh new cluster (the previous one now holds the restore)
  cleanupForRebuild newCfg
  deployCluster newCfg
  if !(← waitClusterSettled newCfg 300) then return .fail (notSetUp "the second new cluster did not settle")
  for (pod, n) in ← newItems do
    if n != 0 then return .fail (notSetUp s!"{pod} holds {n} item(s): not an empty first build")
  let key := "e2e-nonempty-key"
  match ← execInDebugPod newCfg.debugPod newNs
      s!"printf 'set {key} 0 0 5\\r\\nhello\\r\\nquit\\r\\n' | nc -w 3 {newHost} {newCfg.flarePort}" with
  | .ok o => if !containsSubstr o "STORED" then return .fail (notSetUp s!"the single write was not stored: {o.trim.take 100}")
  | .error e => return .fail (notSetUp s!"the single write failed: {e.take 100}")
  -- the master that holds the key
  let mut holder : Option (Nat × String) := none
  for p in parts do
    if let some ip ← masterIp newCfg p then
      if (← statNat newCfg ip "curr_items").getD 0 == 1 then holder := some (p, ip)
  let some (hp, hip) := holder | return .fail (notSetUp "no master holds the written key")
  let some before ← c.ownCopy hip | return .fail (unobservable "the master's copy could not be read")
  if before != [(key, "hello")] then return .fail (notSetUp s!"the master's copy is not the written key: {before.length} key(s)")
  -- the product's restore refuses before pushing anything (the early diagnosis, then the receiver's judgement)
  let some (code, out, err) ← runRestore | return .fail "the restore command could not be run"
  c.event s!"restore exit={code} stdout=[{out.trim.take 300}] stderr=[{err.trim.take 400}]"
  if code != 6 then return .fail s!"the restore exited {code}, not 6 (destination not empty): {out.trim.take 200} {err.trim.take 300}"
  if containsSubstr out "result=pushed" then return .fail "something was pushed into a non-empty cluster"
  -- the receiver itself refuses a marked request (what the client's check does not replace)
  let raw := s!"printf 'repl_snapshot_push {hp} {newCfg.partitions} 0 restore=1\\r\\n' | nc -w 5 {hip} {newCfg.flarePort}"
  match ← execInDebugPod newCfg.debugPod newNs raw with
  | .ok o => if !containsSubstr o "SERVER_ERROR restore_destination_not_empty" then
      return .fail s!"the receiver did not refuse the restore push: {o.trim.take 200}"
  | .error e => return .fail (unobservable s!"the raw push could not be sent: {e.take 200}")
  -- the key and its value did not change
  let some after ← c.ownCopy hip | return .fail (unobservable "the master's copy could not be read")
  if after != before then return .fail s!"the master's copy changed: {after.length} key(s)"
  -- a destination that holds nothing but ever took a write is refused as well
  discard <| execInDebugPod newCfg.debugPod newNs
    s!"printf 'delete {key}\\r\\nquit\\r\\n' | nc -w 3 {newHost} {newCfg.flarePort}"
  if (← statNat newCfg hip "curr_items").getD 999 != 0 then return .fail (notSetUp "the key was not deleted")
  match ← execInDebugPod newCfg.debugPod newNs raw with
  | .ok o => if !containsSubstr o "SERVER_ERROR restore_destination_not_empty" then
      return .fail s!"a master with a write history accepted a restore push: {o.trim.take 200}"
  | .error e => return .fail (unobservable s!"the raw push could not be sent: {e.take 200}")
  -- the product's restore still pushes nothing (the receiver's judgement of partition {hp} is asked first)
  let some (code2, out2, _) ← runRestore | return .fail "the restore command could not be run"
  if code2 != 6 then return .fail s!"after the delete the restore exited {code2}, not 6: {out2.trim.take 200}"
  if containsSubstr out2 "result=pushed" then return .fail "something was pushed into a cluster that took a write"
  for (pod, n) in ← newItems do
    if n != 0 then return .fail s!"{pod} holds {n} item(s) after the refused restores"
  return .pass

/-- (d) a restore whose transfer is long, while a client keeps writing to the new cluster: a write
    during the reservation is refused (never ACKed), every ACKed write survives, writes work after. -/
private def t9 : IO TestResult := do
  let c := ctxOf newCfg "t9-writes-during-the-restore-transfer"
  cleanupForRebuild newCfg
  deployCluster newCfg
  if !(← waitClusterSettled newCfg 300) then return .fail (notSetUp "the third new cluster did not settle")
  for (pod, n) in ← newItems do
    if n != 0 then return .fail (notSetUp s!"{pod} holds {n} item(s): not an empty first build")
  let some m0 ← masterIp newCfg 0 | return .fail (notSetUp "no master for partition 0")
  -- a slow transfer: the same conf plus a bandwidth limit (KiB/s) on the sender
  discard <| sx "(echo 'snapshot_bwlimit_kbps = 100'; cat /data/standby.conf) > /data/restore-slow.conf; rm -f /tmp/r9.exit"
  discard <| sx s!"nohup sh -c 'flared --wal-standby-restore /data/restore-slow.conf {newHost}:12121 0 >/tmp/r9.out 2>/tmp/r9.err; echo $? >/tmp/r9.exit' >/dev/null 2>&1 &"
  -- the writer: wait for the destination master of partition 0 to report the reservation, then keep
  -- writing 200 keys (about 0.2 s apart) through the service; one line per write: `key reply`
  let writer := s!"n=0; while [ $n -lt 900 ]; do r=$(printf 'stats\\r\\nquit\\r\\n' | nc -w 2 {m0} {newCfg.flarePort} | tr -d '\\r' | grep rocksdb_restore_reserved); case \"$r\" in *' 1') break;; esac; n=$((n+1)); sleep 0.2; done; echo gate=$n; i=0; while [ $i -lt 200 ]; do i=$((i+1)); printf 'set rk-%s 0 0 3\\r\\nabc\\r\\nquit\\r\\n' $i | nc -w 3 {newHost} {newCfg.flarePort} | tr -d '\\r' | head -1 | sed \"s/^/rk-$i /\"; sleep 0.2; done"
  let some out := (← kubectlLong 600 ["exec", newCfg.debugPod, "-n", newNs, "--", "sh", "-c", writer]).toOption
    | return .fail (unobservable "the writer did not run")
  let lines := ((out.splitOn "\n").map (·.trim)).filter (·.startsWith "rk-")
  let stored := (lines.filter (containsSubstr · " STORED")).map (·.takeWhile (· != ' '))
  let refused := lines.filter (containsSubstr · "SERVER_ERROR")
  c.event s!"writes {lines.length}: stored {stored.length}, refused {refused.length}; {(out.splitOn "\n").headD ""}"
  -- the restore finishes
  let finished ← waitForCondition "the slow restore finished" 600 do
    match ← sx "cat /tmp/r9.exit 2>/dev/null" with
    | .ok o => return !o.trim.isEmpty
    | .error _ => return false
  if !finished then return .fail "the restore did not finish"
  let code := ((← sx "cat /tmp/r9.exit").toOption.getD "").trim.toNat?.getD 999
  let rout := (← sx "cat /tmp/r9.out").toOption.getD ""
  if code != 0 then return .fail s!"the restore exited {code}: {rout.trim.take 200} {((← sx "tail -c 600 /tmp/r9.err").toOption.getD "")}"
  if !containsSubstr rout "result=pushed" then return .fail s!"partition 0 was not pushed: {rout.trim.take 200}"
  -- a write during the reservation was refused (the window was real), and a refusal is not a store
  if refused.isEmpty then return .fail "no write was refused while the restore held the destination (the transfer was too short to test)"
  -- every ACKed write is in the new cluster after the restore, and the standby's partition 0 is all there
  let some copy0 := (← standbyCopiesRef.get)[0]? | return .fail (notSetUp "no standby copy of partition 0")
  let _ ← waitClusterSettled newCfg 300
  let mut all : List (String × String) := []
  for p in parts do
    let some mIp ← masterIp newCfg p | return .fail s!"no master for partition {p} after the restore"
    let some mCopy ← c.ownCopy mIp | return .fail (unobservable "the master's copy could not be read")
    all := all ++ mCopy
  let present := all.map (·.1)
  let gone := stored.filter fun k => !present.contains k
  if !gone.isEmpty then return .fail s!"{gone.length} ACKed (STORED) write(s) vanished (first: {gone.headD "?"})"
  let lostRestored := copy0.filter fun (k, v) => all.find? (·.1 == k) != some (k, v)
  if !lostRestored.isEmpty then return .fail s!"{lostRestored.length} restored key(s) of partition 0 are missing or changed"
  -- after the restore every write succeeds, including the keys that were refused
  for l in refused.take 20 do
    let key := l.takeWhile (· != ' ')
    match ← execInDebugPod newCfg.debugPod newNs
        s!"printf 'set {key} 0 0 3\\r\\nabc\\r\\nquit\\r\\n' | nc -w 3 {newHost} {newCfg.flarePort}" with
    | .ok o => if !containsSubstr o "STORED" then return .fail s!"a write after the restore was not stored: {key} {o.trim.take 100}"
    | .error e => return .fail (unobservable s!"a write after the restore failed: {e.take 100}")
  return .pass

def suite : TestSuite := {
  name := "wal-standby-restore"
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
    IO.eprintln s!"# standby state: {(← statesText)}"
    IO.eprintln s!"# standby restore stderr: {(← sx "tail -c 2000 /tmp/restore.err 2>&1").toOption.getD ""}"
  teardown := do
    discard <| kubectl ["delete", "pod", standbyPod, "-n", srcNs, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster newCfg
    cleanupCluster srcCfg
  tests := [
    { name := "T1: the standby follows both partitions under load: every ACKed write is on it; the follower is stopped at the masters' positions", run := t1 },
    { name := "T2: the whole source cluster (pods, PVCs, operator) is deleted", run := t2 },
    { name := "T3: a new 2-partition cluster is built from nothing: every copy is empty", run := t3 },
    { name := "T4: a later partition's record does not match its database: exit 3, NOTHING is pushed (the new cluster stays empty)", run := t4 },
    { name := "T5: flared --wal-standby-restore pushes both partitions; the standby's own records are unchanged", run := t5 },
    { name := "T6: each new master equals the standby's partition key for key and value for value, holds every ACKed write; replicas equal masters", run := t6 },
    { name := "T7: the new cluster serves writes and replicates them; the restored keys stay", run := t7 },
    { name := "T8: a new cluster that took one write is refused (exit 6, receiver: restore_destination_not_empty, also after the key is deleted); its key is unchanged", run := t8 },
    { name := "T9: a client writes to the new cluster during a slow restore transfer: refused while reserved (never ACKed), every ACKed write survives, writes succeed after", run := t9 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyRestore

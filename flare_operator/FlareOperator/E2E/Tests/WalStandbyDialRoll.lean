/-
  E2E/Tests/WalStandbyDialRoll.lean — the reverse-dial external standby through a WHOLE-CLUSTER pod
  replacement under write load (issue flare-standby-push; docs/WAL_STANDBY_FOLLOW.md §7.2;
  suites wal-standby-dial-roll-p1, wal-standby-dial-roll-p2, wal-standby-dial-cordon-p2).

  The cluster, the standby pod (no cluster DNS, reached only by the masters' dial) and the helpers are
  those of WalStandbyDial.lean (the private ones are copied here, parameterised by the suite's `Env`).

  roll   With the standby following and LoadWriter running (2 writers x 150/s through the all-pods
         Service, i.e. across every partition), the flared pod template is changed (memory limit
         2Gi -> 3Gi, as an operator would when resizing): the operator's ordered rolling replaces every
         pod and hands every master over. The standby is sampled every ~1.5 s for the whole roll:
         STANDBY_STATE (phase, seed_count, validity), STANDBY_STATUS (phase, continued_count, cursor,
         connected_from) and the master's latest sequence number. Asserted: the live copy is never a
         partial one (STANDBY_STATE always complete and `seeding`/`following`; a `following` record is
         never paired with a `seeding`/`reseed_wait` status for long; the cursor of an unchanged copy
         never goes backwards; seed_count never decreases). After the roll: the standby follows, per
         partition its copy equals the master's, every ACKed write is on it and the master reports
         dial_connected 1.
  cordon (partitions 2, memory-backed volumes, so the moved pod's volume is re-seeded from its peer):
         kubectl cordon + drain of the node of the partition-0 master under the same load (node guard
         and cordon move on), the move completes, the same assertions.

  Reported (stderr and report.txt of the test's artifact directory), per partition: continuations
  (continued_count delta), tail drains (retire_drained delta), holds (HOLD_COPY lines of the standby log, with
  their reasons) and re-seeds (seed_count delta), FAIL CLOSED lines, and the longest time the standby lagged
  the master (not following, or more than `lagOps` sequence numbers behind) as seen by the samples.

  Judged (tail drain, design STANDBY-REVERSE-DIAL-V4): a planned switch with the normal grace must be
  CONTINUED by the old master's tail: HOLD 0 and no re-seed in the whole operation, at least one continuation
  (a master moved), and a tail drain for every continuation. A hold is reported with its reason (and is still
  initialized by the user's reset so that the final comparison runs) but fails the test: the target of this
  suite is 0.

  The kind pods cannot be run from a kjob pod: the CI dispatch of these suites is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyDialRoll

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

/-- One suite's parameters. -/
structure Env where
  cfg : ClusterConfig
  suite : String
  parts : List Nat

private def listenPort : Nat := 12131
private def standbyPod : String := "wal-standby-dial"
/-- A sample counts as lagging when the standby is more than this many sequence numbers behind. -/
private def lagOps : Nat := 2000
/-- The memory limit the roll changes the pods to (the cluster starts at 2Gi). -/
private def rolledMemory : String := "3Gi"

private def Env.ns (e : Env) : String := e.cfg.«namespace»
private def Env.extHost (e : Env) : String := s!"{e.cfg.name}-nodes-external.{e.ns}.svc.cluster.local"
private def Env.ctx (e : Env) (test : String) : Ctx := { cfg := e.cfg, suite := e.suite, test := test }

private def baseCfg (name short : String) (partitions : Nat) : ClusterConfig :=
  { name := name, «namespace» := s!"flare-{short}", partitions := partitions, replicas := 3,
    debugPod := s!"debug-{short}", storageBackend := "rocksdb", usePvc := true,
    operatorName := s!"flare-operator-{short}",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    drainSeconds := 60,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    nodeGuard := true,
    -- the CR owns extra.conf (it carries externalFollower): the startup-only options must be in it too
    extraFlaredConf :=
      "rocksdb-write-buffer-size-mb = 4\nrocksdb-wal-ttl-seconds = 600\nrocksdb-wal-size-limit-mb = 256\nrocksdb-block-cache-size-mb = 64",
    reserveInCr := true,
    crRocksdbExtra := "    writeBufferSizeMb: 4\n    walTtlSeconds: 600\n    walSizeLimitMb: 256\n    blockCacheSizeMb: 64" }

def rollEnv (partitions : Nat) : Env :=
  let short := s!"wsd-roll-p{partitions}"
  { cfg := baseCfg s!"walroll{partitions}" short partitions, suite := s!"wal-standby-dial-roll-p{partitions}",
    parts := List.range partitions }

/-- Two partitions x two copies, one pod per data worker (a fifth worker is free for the pod recreated off
    the cordoned one: .github/kind/multinode5.yaml), memory-backed volumes. -/
def cordonEnv : Env :=
  { cfg := { baseCfg "walcord" "wsd-cordon-p2" 2 with
      replicas := 2, usePvc := false, useTmpfs := true, tmpfsSize := "512Mi", multiNode := true,
      pdbMaxUnavailable := some 1, nodeReplacement := true, nodeReplacementMinCopies := 2 },
    suite := "wal-standby-dial-cordon-p2", parts := [0, 1] }

/-- The FlareCluster's UID (the standby's cluster_id), read once the cluster exists. -/
initialize clusterUid : IO.Ref String ← IO.mkRef ""

/-! ## The standby pod -/

/-- Held until /data/cluster_id exists and /data/pause is gone; the configuration is rewritten at every
    start. -/
private def standbyScript (e : Env) : String :=
  let dirs := String.intercalate " " (e.parts.map fun p => s!"/data/p{p}")
  let secs := String.join (e.parts.map fun p => s!"[partition {p}]\\ndata_dir = /data/p{p}\\n")
  s!"mkdir -p {dirs}
touch /data/pause
while true; do
  if [ -f /data/pause ] || [ ! -s /data/cluster_id ]; then sleep 1; continue; fi
  allow=$(cat /data/allow_from 2>/dev/null || echo 10.0.0.0/8)
  cid=$(cat /data/cluster_id)
  \{
    printf 'mode = dial\\nlisten = 0.0.0.0:12131\\ncluster_id = %s\\nallow_from = %s\\n' $cid $allow
    printf 'max_batches = 500\\nmax_response_bytes = 1048576\\npoll_interval_ms = 100\\nretry_initial_ms = 500\\nretry_max_ms = 5000\\nreseed_min_interval_s = 5\\nstatus_interval_s = 2\\nblock_cache_mb = 32\\nwrite_buffer_mb = 16\\n'
    cat /data/conf.extra 2>/dev/null
    printf '{secs}'
  } > /data/standby.conf
  flared --wal-standby-follow /data/standby.conf &
  echo $! > /data/pid
  wait $!
  echo \"exit $? $(date +%s)\" >> /data/exits
  sleep 1
done
"

private def indentBlock (s : String) (n : Nat) : String :=
  String.intercalate "\n" (((s.splitOn "\n").filter (· != "")).map fun l => "".pushn ' ' n ++ l)

/-- No Service, no headless Service, no cluster DNS: dnsPolicy None with one nameserver that nothing
    answers on. On a multi-node cluster it runs on the control-plane, off every data worker (a drain of
    a data worker must not meet it). -/
private def standbyPodYaml (e : Env) (image pull : String) : String :=
  let place := if e.cfg.multiNode then
    "\n  nodeSelector:\n    node-role.kubernetes.io/control-plane: \"\"\n  tolerations:\n    - key: node-role.kubernetes.io/control-plane\n      operator: Exists\n      effect: NoSchedule"
  else ""
  s!"apiVersion: v1
kind: Pod
metadata:
  name: {standbyPod}
  namespace: {e.ns}
  labels:
    app: wal-standby-dial
spec:
  restartPolicy: Never
  dnsPolicy: None
  dnsConfig:
    nameservers: [\"192.0.2.1\"]{place}
  containers:
    - name: standby
      image: {image}
      imagePullPolicy: {pull}
      command: [\"sh\", \"-c\"]
      args:
        - |
{indentBlock (standbyScript e) 10}
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      emptyDir: \{}
"

private def sx (e : Env) (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", e.ns, "--", "sh", "-c", cmd]

private def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

/-- The follower's last status line of partition `p`. -/
private def status (e : Env) (p : Nat) : IO (Option String) := do
  match ← sx e s!"cat /data/p{p}/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

private def statusField (e : Env) (p : Nat) (key : String) : IO (Option String) := do
  return (← status e p).bind fun l => kv l key

private def statusNat (e : Env) (p : Nat) (key : String) : IO (Option Nat) := do
  return (← statusField e p key).bind (·.toNat?)

private def stateText (e : Env) (p : Nat) : IO String := do
  match ← sx e s!"cat /data/p{p}/STANDBY_STATE 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

private def stateFieldOf (txt key : String) : Option String :=
  ((txt.splitOn "\n").map (·.trim)).findSome? fun l =>
    if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none

private def seedCount (e : Env) (p : Nat) : IO Nat :=
  return ((stateFieldOf (← stateText e p) "seed_count").bind (·.toNat?)).getD 0

private def following (e : Env) (p : Nat) : IO Bool := do
  return stateFieldOf (← stateText e p) "phase" == some "following" && (← statusField e p "phase") == some "following"

private def allFollowing (e : Env) : IO Bool := do
  let mut ok := true
  for p in e.parts do
    ok := ok && (← following e p)
  return ok

private def waitFollowing (e : Env) (what : String) (timeoutSec : Nat) : IO Bool :=
  waitForCondition what timeoutSec (allFollowing e)

private def stopStandby (e : Env) : IO Bool := do
  discard <| sx e "touch /data/pause; kill -TERM $(cat /data/pid) 2>/dev/null; true"
  waitForCondition "the follower process is gone" 90 do
    match ← sx e "kill -0 $(cat /data/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

private def startStandby (e : Env) : IO Unit :=
  discard <| sx e "rm -f /data/pause"

private def logCount (e : Env) (needle : String) : IO Nat := do
  return (((← kubectlLogs standbyPod e.ns 200000).splitOn "\n").filter (containsSubstr · needle)).length

private def standbyIp (e : Env) : IO String := do
  return ((← getPodIp standbyPod e.ns).getD "")

/-! ## The cluster -/

private def statsOf (e : Env) (ip : String) : IO (Option String) := do
  match ← execInDebugPod e.cfg.debugPod e.ns s!"printf 'stats\\r\\n' | nc -w 3 {ip} {e.cfg.flarePort}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (e : Env) (ip key : String) : IO (Option Nat) := do
  return (← statsOf e ip).bind fun o => (statOf o key).bind (·.toNat?)

/-- (master pod, master ip) of partition `p` in the operator's map. -/
private def master (e : Env) (p : Nat) : IO (Option (String × String)) := do
  let sync ← operatorTcpCmd e.cfg.debugPod e.ns e.cfg.operatorName e.cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) p with
  | none => return none
  | some f =>
    let pod := podOfFqdn f
    match ← getPodIp pod e.ns with
    | some ip => return some (pod, ip)
    | none => return none

private def dialStat (e : Env) (mIp sIp field : String) : IO (Option Nat) :=
  statNat e mIp s!"external_follower.{sIp}:{listenPort}.{field}"

private def podNode (e : Env) (pod : String) : IO String := do
  match ← kubectlGetJsonpath "pod" pod e.ns "{.spec.nodeName}" with
  | .ok o => return o.trim
  | .error _ => return ""

/-! ## Copies -/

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

private def standbyCopy (e : Env) (p : Nat) : IO (Option (List (String × String))) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", e.ns, "--", "sh", "-c",
      s!"flared --dump-checkpoint /data/p{p}/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

private def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

/-- Every partition's standby has applied what its master has and follows. -/
private def waitCaughtUp (e : Env) (timeoutSec : Nat) : IO Bool :=
  waitForCondition "the standby at every master's position" timeoutSec do
    let mut ok := true
    for p in e.parts do
      match ← master e p with
      | none => ok := false
      | some (_, ip) =>
        let head := (← statNat e ip "rocksdb_latest_sequence_number").getD 0
        let cursor := (← statusNat e p "cursor").getD 0
        ok := ok && head > 0 && cursor ≥ head && (← following e p)
    return ok

/-- After a load: the standby catches up, is held, and each partition's database is compared with its
    master's copy; the follower is started again. `none` = equal and every ACKed write is on the standby. -/
private def verifyEqual (e : Env) (c : Ctx) (acked : List WriteRec) : IO (Option String) := do
  if !(← waitCaughtUp e 420) then
    let mut st := ""
    for p in e.parts do st := st ++ s!"p{p}: {(← status e p).getD "none"}; "
    return some s!"the standby did not reach the masters' positions ({st})"
  if !(← stopStandby e) then return some "the follower did not stop"
  let mut union : List (String × String) := []
  let mut bad : Option String := none
  for p in e.parts do
    let sc ← standbyCopy e p
    let some (_, mIp) ← master e p | bad := some (unobservable s!"no master of partition {p}")
    if bad.isNone then
      match ← c.ownCopy mIp, sc with
      | some mc, some scopy =>
        let (missing, extra) := diffCopies mc scopy
        c.event s!"partition {p}: master {mc.length} keys, standby {scopy.length} keys; missing {missing}, extra {extra}"
        if missing != 0 || extra != 0 then
          bad := some s!"partition {p}: the standby's copy differs from the master's: {missing} missing or with another value, {extra} extra"
        union := union ++ scopy
      | _, _ => bad := some (unobservable s!"a copy of partition {p} could not be read")
  startStandby e
  if let some why := bad then return some why
  let lost := missingAcks acked union
  c.event s!"ACKed writes {acked.length}, missing on the standby {lost.length}"
  if !lost.isEmpty then
    return some s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  return none

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-! ## Samples -/

/-- One partition at one sample. -/
structure PS where
  p : Nat
  /-- monotonic ms -/
  t : Nat
  /-- STANDBY_STATE is complete (`end` line) with a known phase -/
  stateOk : Bool
  statePhase : String
  seed : Nat
  statusPhase : String
  cont : Nat
  cursor : Nat
  head : Option Nat
  connectedFrom : String
  deriving Repr

private def parseChunk (t : Nat) (head : Option Nat) (chunk : String) : Option PS :=
  match chunk.splitOn "@@STATUS" with
  | [a, b] =>
    let lines := a.splitOn "\n"
    match (lines.headD "").trim.toNat? with
    | none => none
    | some p =>
      let stateTxt := "\n".intercalate (lines.drop 1)
      let phase := (stateFieldOf stateTxt "phase").getD ""
      let ended := ((stateTxt.splitOn "\n").map (·.trim)).any (· == "end")
      let st := (b.splitOn "\n").map (·.trim) |>.find? (·.startsWith "standby ")
      let sf := fun k => (st.bind fun l => kv l k)
      some { p, t, stateOk := ended && (phase == "seeding" || phase == "following"), statePhase := phase,
             seed := ((stateFieldOf stateTxt "seed_count").bind (·.toNat?)).getD 0,
             statusPhase := (sf "phase").getD "", cont := ((sf "continued_count").bind (·.toNat?)).getD 0,
             cursor := ((sf "cursor").bind (·.toNat?)).getD 0, head, connectedFrom := (sf "connected_from").getD "" }
  | _ => none

/-- One reading of every partition: the standby's two files in one exec, the master's head by its stats. -/
private def sampleOnce (e : Env) : IO (List PS) := do
  let t ← IO.monoMsNow
  let cmd := s!"for p in {" ".intercalate (e.parts.map toString)}; do echo \"@@P $p\"; cat /data/p$p/STANDBY_STATE 2>/dev/null; echo @@STATUS; cat /data/p$p/STANDBY_STATUS 2>/dev/null; echo; done"
  match ← sx e cmd with
  | .error _ => return []
  | .ok out =>
    let mut r : List PS := []
    for chunk in (out.splitOn "@@P ").drop 1 do
      let pnum := ((chunk.splitOn "\n").headD "").trim.toNat?
      let head ← match pnum with
        | some p => do
          match ← master e p with
          | some (_, ip) => statNat e ip "rocksdb_latest_sequence_number"
          | none => pure none
        | none => pure none
      if let some s := parseChunk t head chunk then r := r ++ [s]
    return r

/-- Violations of "the live copy is never a partial one", from the samples in order. -/
private def violations (e : Env) (ss : List (List PS)) : List String := Id.run do
  let mut out : List String := []
  for p in e.parts do
    let seq := (ss.map fun l => l.find? (·.p == p)).filterMap id
    -- 1. the record is always complete
    for s in seq do
      if !s.stateOk then
        out := out ++ [s!"partition {p}: STANDBY_STATE incomplete or of unknown phase `{s.statePhase}` at {s.t} ms"]
    -- 2. a `following` record is not paired with a seeding status for long (the status line is written every
    --    2 s: one or two samples are the status lagging the record)
    let mut run := 0
    let mut worst := 0
    for s in seq do
      if s.statePhase == "following" && (s.statusPhase == "seeding" || s.statusPhase == "reseed_wait") then
        run := run + 1
        if run > worst then worst := run
      else run := 0
    if worst > 4 then
      out := out ++ [s!"partition {p}: STANDBY_STATE `following` while STANDBY_STATUS said seeding/reseed_wait for {worst} samples in a row"]
    -- 3. an unchanged, following copy never goes backwards; seed_count never decreases
    let mut prev : Option PS := none
    for s in seq do
      if let some q := prev then
        if s.seed < q.seed then
          out := out ++ [s!"partition {p}: seed_count went {q.seed} -> {s.seed}"]
        if s.seed == q.seed && q.statePhase == "following" && s.statePhase == "following"
            && q.statusPhase == "following" && s.statusPhase == "following" && s.cursor < q.cursor then
          out := out ++ [s!"partition {p}: the cursor of an unchanged copy went backwards {q.cursor} -> {s.cursor} (seed_count {s.seed})"]
      prev := some s
  return out

/-- Longest lag, in ms (first lagging sample to the next sample that is not lagging, or the last one),
    and the largest gap in sequence numbers seen, per partition. A sample whose master head could not be
    read does not end or start a lag by itself. -/
private def lagOf (seq : List PS) : Nat × Nat := Id.run do
  let mut longest := 0
  let mut maxGap := 0
  let mut start : Option Nat := none
  let mut lastT := 0
  for s in seq do
    lastT := s.t
    let fol := s.statePhase == "following" && s.statusPhase == "following"
    let gap := match s.head with | some h => some (h - s.cursor) | none => none
    if let some g := gap then if fol && g > maxGap then maxGap := g
    let lagging : Option Bool := match gap with
      | some g => some (!fol || g > lagOps)
      | none => if fol then none else some true
    match lagging with
    | some true => if start.isNone then start := some s.t
    | some false =>
      if let some st := start then
        if s.t - st > longest then longest := s.t - st
        start := none
    | none => pure ()
  if let some st := start then
    if lastT - st > longest then longest := lastT - st
  return (longest, maxGap)

/-! ## The scenarios -/

private def registration (e : Env) : IO TestResult := do
  let c := e.ctx "t0-registration-and-seed"
  let sIp ← standbyIp e
  let uid ← clusterUid.get
  if sIp == "" || uid == "" then return .fail (notSetUp "no standby IP or cluster UID")
  if !(← waitFollowing e "the standby seeded and following (every partition)" 480) then
    let mut st := ""
    for p in e.parts do st := st ++ s!"p{p}: {(← status e p).getD "none"}; "
    return .fail s!"the standby is not following ({st})"
  for p in e.parts do
    let some (mPod, mIp) ← master e p | return .fail (notSetUp s!"no master of partition {p}")
    let up ← waitForCondition s!"the master {mPod} counts its dial connection" 60 do
      return (← dialStat e mIp sIp "dial_connected") == some 1
    if !up then return .fail s!"the master {mPod} of partition {p} does not report dial_connected 1 for {sIp}"
  c.event s!"every master dials {sIp}:{listenPort}; the standby follows"
  return .pass

/-- Every flared pod on revision `rev`, Ready and not deleting. -/
private def allOnRevision (e : Env) (rev : String) : IO Bool := do
  match ← kubectl ["get", "pods", "-n", e.ns, "-l", s!"cluster={e.cfg.name}", "-o",
      "jsonpath={range .items[*]}{.metadata.labels.controller-revision-hash}|{.status.conditions[?(@.type==\"Ready\")].status}|{.metadata.deletionTimestamp}{\"\\n\"}{end}"] with
  | .error _ => return false
  | .ok out =>
    let rows := (out.splitOn "\n").filterMap fun l =>
      match l.trim.splitOn "|" with
      | [r, ready, del] => some (r, ready, del)
      | _ => none
    return rows.length == e.cfg.partitions * e.cfg.replicas && rows.all fun (r, ready, del) => r == rev && ready == "True" && del.isEmpty

private def stsRevision (e : Env) : IO String := do
  match ← kubectlGetJsonpath "statefulset" s!"{e.cfg.name}-nodes" e.ns "{.status.updateRevision}" with
  | .ok o => return o.trim
  | .error _ => return ""

/-- The disturbance of the roll scenario: the pod template's memory limit changes. -/
private def changeTemplate (e : Env) : IO (Except String String) :=
  kubectl ["patch", "statefulset", s!"{e.cfg.name}-nodes", "-n", e.ns, "-p",
    s!"\{\"spec\":\{\"template\":\{\"spec\":\{\"containers\":[\{\"name\":\"flared\",\"resources\":\{\"limits\":\{\"memory\":\"{rolledMemory}\"}}}]}}}}"]

/-- The disturbance of the cordon scenario: cordon + drain of the partition-0 master's node. Returns the
    node and a description; the node is uncordoned by the caller. -/
private def cordonMove (e : Env) (c : Ctx) : IO (Except String String) := do
  let some (mPod, _) ← master e 0 | return .error (notSetUp "no master of partition 0")
  let node ← podNode e mPod
  if node == "" then return .error (notSetUp s!"the node of {mPod} is unknown")
  match ← kubectl ["cordon", node] with
  | .error err => return .error s!"cordon of {node} failed: {err.take 200}"
  | .ok _ =>
    c.event s!"cordoned {node} (the master {mPod} of partition 0); kubectl drain starts at once"
    let stem ← startDrain node 900
    let done ← waitForCondition "the drain finished" 960 do
      return (← drainResult stem).isSome
    let res ← drainResult stem
    discard <| kubectl ["uncordon", node]
    if !done then return .error (notSetUp s!"the drain of {node} did not finish within 960 s")
    match res with
    | some (rc, out) =>
      c.art "drain.txt" out
      if rc != "0" then return .error (notSetUp s!"drain of {node} rc={rc}")
      -- the master's pod left the node
      let left ← waitForCondition s!"no flared pod runs on {node} and every pod is Ready" 600 do
        let some ps ← c.pods | return false
        return ps.length == e.cfg.partitions * e.cfg.replicas
          && ps.all (fun (r : PodRow) => r.ready && !r.deleting && r.node != node)
      if !left then return .error (notSetUp s!"the cluster did not settle off {node}")
      return .ok s!"drained {node} (master {mPod})"
    | none => return .error (notSetUp "the drain left no result")

/-- STANDBY-RESEED-POLICY: a partition whose copy cannot be proven is HELD, not re-seeded by the standby. A planned
    handover under write load leaves the old master's tail out of reach until the tail drain exists (a separate
    work item), so a hold is what this suite records; the user's reset then takes the new snapshot. -/
private def heldNow (e : Env) (p : Nat) : IO Bool := do
  return (← statusField e p "hold") == some "1"

private def resetCopy (e : Env) (p : Nat) (reason : String) : IO Bool := do
  match ← sx e s!"flared --wal-standby-reset /data/standby.conf {p} {reason} 2>&1" with
  | .ok o =>
    IO.println s!"  reset p{p}: {o.trim.replace "\n" " | "}"
    return true
  | .error err =>
    IO.eprintln s!"# the reset of partition {p} failed: {err.trim.take 400}"
    return false

private def operationRun (e : Env) (cordon : Bool) : IO TestResult := do
  let c := e.ctx (if cordon then "t1-cordon-under-load" else "t1-roll-under-load")
  let sIp ← standbyIp e
  if !(← waitFollowing e "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp e 240) then return .fail (notSetUp "the standby is not at the masters' positions")
  match ← c.ensureLoadWriter with
  | .error err => return .fail (notSetUp err)
  | .ok _ => pure ()
  if cordon then
    let labelled ← waitForCondition "every flared pod carries the serving label" 180 do
      match ← kubectl ["get", "pods", "-n", e.ns, "-l", s!"app=flare,cluster={e.cfg.name},flare.gree.net/serving=true", "-o", "jsonpath={.items[*].metadata.name}"] with
      | .ok o => return ((o.trim.splitOn " ").filter (!·.isEmpty)).length == e.cfg.replicas * e.cfg.partitions
      | .error _ => return false
    if !labelled then return .fail (notSetUp "the operator did not label every pod serving")
  -- baselines
  let mut seed0 : List (Nat × Nat) := []
  let mut cont0 : List (Nat × Nat) := []
  for p in e.parts do
    seed0 := seed0 ++ [(p, ← seedCount e p)]
    cont0 := cont0 ++ [(p, (← statusNat e p "continued_count").getD 0)]
  let fc0 ← logCount e "FAIL CLOSED"
  let holds0 ← logCount e "HOLD_COPY ("
  let mut drain0 : List (Nat × Nat) := []
  for p in e.parts do
    drain0 := drain0 ++ [(p, (← statusNat e p "retire_drained").getD 0)]
  let rev0 ← stsRevision e
  c.conditions [s!"standby: dial, no cluster DNS; scenario {if cordon then "cordon + drain of the partition-0 master's node" else s!"pod template change (memory limit 2Gi -> {rolledMemory}), the operator's rolling"} under 2 x 150/s via {e.extHost}"]
  if !(← c.startLoad "roll" e.extHost 2 150) then return .fail (notSetUp "the write load did not start")
  let obs ← startObserver (sampleOnce e) 1500
  IO.sleep 15000
  let tOp ← IO.monoMsNow
  let mut opDetail := ""
  let mut opErr : Option String := none
  if cordon then
    match ← cordonMove e c with
    | .ok d => opDetail := d
    | .error err => opErr := some err
  else
    match ← changeTemplate e with
    | .error err => opErr := some s!"the template patch failed: {err.take 200}"
    | .ok _ =>
      let _ ← waitForCondition "the StatefulSet has a new update revision" 60 do
        return (← stsRevision e) != rev0
      let rev1 ← stsRevision e
      if rev1 == rev0 || rev1.isEmpty then opErr := some (notSetUp s!"the patch made no new revision ({rev0})")
      else
        let rolled ← waitForCondition s!"every pod replaced onto {rev1}" 2400 (allOnRevision e rev1)
        if !rolled then opErr := some (notSetUp s!"the pods did not all reach {rev1} within 2400 s")
        else opDetail := s!"every pod replaced onto {rev1} (was {rev0})"
  let tOpEnd ← IO.monoMsNow
  discard <| waitClusterSettled e.cfg 300
  -- keep writing and sampling past the end of the operation
  IO.sleep 20000
  let sampled ← obs.finish
  let some res ← c.stopLoad "roll" 2 | return .fail (unobservable "the load's log could not be read")
  let samples := match sampled with | .ok l => l | .error _ => []
  if let .error why := sampled then return .fail (unobservable why)
  c.event s!"operation: {opDetail}{opErr.getD ""} ({(tOpEnd - tOp) / 1000} s); {samples.length} samples"
  -- the operator's rolling (report)
  if !cordon then
    let lines := (← kubectlLogsLabel s!"app={e.cfg.operatorName}" e.ns 50000).splitOn "\n"
    let deleted := (lines.filter (containsSubstr · "ROLLING: deleted")).length
    let handovers := (lines.filter (containsSubstr · "HANDOVER")).length
    c.event s!"operator log: {deleted} ROLLING deletes, {handovers} HANDOVER lines"
  let acked := ackedOf res
  -- the report
  let mut rep : List String := [s!"suite {e.suite}: {if cordon then "cordon move" else "pod template roll"}, partitions {e.cfg.partitions}, operation {(tOpEnd - tOp) / 1000} s, {samples.length} samples (period ~1.5 s), ACKed writes {acked.length}"]
  let mut totalConts := 0
  let mut totalDrains := 0
  let mut totalReseeds := 0
  for p in e.parts do
    let seq := (samples.map fun l => l.find? (·.p == p)).filterMap id
    let seedNow ← seedCount e p
    let contNow := (← statusNat e p "continued_count").getD 0
    let reseeds := seedNow - (seed0.lookup p).getD 0
    let conts := contNow - (cont0.lookup p).getD 0
    let drains := ((← statusNat e p "retire_drained").getD 0) - (drain0.lookup p).getD 0
    totalConts := totalConts + conts
    totalDrains := totalDrains + drains
    totalReseeds := totalReseeds + reseeds
    let (lag, gap) := lagOf seq
    let froms := (seq.map (·.connectedFrom)).eraseDups
    let held ← heldNow e p
    let holdWhy := (← statusField e p "hold_reason").getD "-"
    rep := rep ++ [s!"partition {p}: held at the end {held} (reason {holdWhy}, kind {(← statusField e p "hold_kind").getD "-"}), continuations {conts}, tail drains {drains}, re-seeds {reseeds}, longest lag {lag / 1000}.{(lag % 1000) / 100} s (lagging = not following or > {lagOps} sequence numbers behind), largest gap {gap}, masters connected from {froms.length}: {froms}"]
  let fcNow ← logCount e "FAIL CLOSED"
  let holdsNow ← logCount e "HOLD_COPY ("
  let holdLines := (((← kubectlLogs standbyPod e.ns 200000).splitOn "\n").filter (containsSubstr · "HOLD_COPY (")).drop holds0
  let holdWhy := holdLines.map fun l => (((l.splitOn "HOLD_COPY (").drop 1).headD "").takeWhile (· != ')')
  rep := rep ++ [s!"FAIL CLOSED lines in the standby log during the run: {fcNow - fc0}",
    s!"planned switches seen as continuations {totalConts}, tail drains {totalDrains}, HOLD_COPY {holdsNow - holds0} (target 0), re-seeds {totalReseeds}",
    s!"HOLD_COPY lines: {holdWhy}"]
  for l in rep do
    IO.eprintln s!"# REPORT {l}"
    c.art "report.txt" l
  for s in samples do
    for q in s do
      c.art "samples.txt" s!"t={q.t} p={q.p} state={q.statePhase}/{q.stateOk} seed={q.seed} status={q.statusPhase} cont={q.cont} cursor={q.cursor} head={q.head.getD 0} from={q.connectedFrom}"
  if let some err := opErr then return .fail err
  if samples.length < 10 then return .fail (unobservable s!"only {samples.length} samples during the operation")
  let vs := violations e samples
  for v in vs do c.art "violations.txt" v
  if !vs.isEmpty then
    return .fail s!"the live copy was observed in a partial or inconsistent state: {"; ".intercalate (vs.take 5)} ({vs.length} violation(s), see violations.txt)"
  if acked.length < 1000 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  -- a held partition is recorded (above) and initialized by the user so that equality is still checked; it fails the
  -- test below: planned switches with the normal grace are continued by the old master's tail (HOLD 0)
  for p in e.parts do
    if (← heldNow e p) then
      c.event s!"partition {p} is held (reason {(← statusField e p "hold_reason").getD "-"}); the user's reset takes a new snapshot"
      if !(← resetCopy e p "roll-handover-tail") then return .fail s!"the reset of partition {p} failed"
  if !(← waitFollowing e "the standby following after the operation" 480) then
    return .fail s!"the standby is not following after the operation (p0 {(← status e 0).getD "none"})"
  for p in e.parts do
    let some (mPod, mIp) ← master e p | return .fail (unobservable s!"no master of partition {p}")
    let up ← waitForCondition s!"the master {mPod} counts its dial connection" 120 do
      return (← dialStat e mIp sIp "dial_connected") == some 1
    if !up then return .fail s!"the master {mPod} of partition {p} does not report dial_connected 1"
  if let some why ← verifyEqual e c acked then return .fail why
  -- the judgement of the tail drain: no hold and no re-seed through the whole operation, every continuation by a drained tail
  if holdsNow != holds0 then
    return .fail s!"the standby held its copy during a planned {if cordon then "cordon move" else "roll"}: {holdsNow - holds0} HOLD_COPY ({holdWhy}); the old master's tail was not handed over (target 0)"
  if totalReseeds != 0 then
    return .fail s!"the standby took {totalReseeds} new snapshot(s) during a planned operation"
  if totalConts == 0 then
    return .fail (unobservable s!"no master moved as the standby saw it (continuations 0, tail drains {totalDrains}): the scenario did not exercise a handover")
  if totalDrains < totalConts then
    return .fail s!"{totalConts} continuation(s) but only {totalDrains} tail drain(s): a chain was continued without the old master's tail"
  return .pass

/-- `spec.externalFollower` of the suite (the lines are indented 4 spaces under it). -/
private def crExternalFollowerYaml (sIp : String) : String :=
  s!"    peers: [{sIp}]\n    dial:\n      - host: {sIp}\n        port: {listenPort}\n    dialIntervalSeconds: 2"

def mkSuite (e : Env) (cordon : Bool) (title : String) : TestSuite := {
  name := e.suite
  setup := do
    cleanupCluster e.cfg
    discard <| kubectl ["delete", "pod", standbyPod, "-n", e.ns, "--ignore-not-found", "--force", "--grace-period=0"]
    let _ ← waitForCondition s!"namespace {e.ns} not Terminating" 60 do
      match ← kubectl ["get", "namespace", e.ns, "-o", "jsonpath={.status.phase}"] with
      | .ok phase => return (phase.trim != "Terminating")
      | .error _ => return true
    discard <| kubectl ["create", "namespace", e.ns]
    let _ ← waitForCondition s!"default ServiceAccount in {e.ns}" 120 do
      match ← kubectl ["get", "serviceaccount", "default", "-n", e.ns, "-o", "jsonpath={.metadata.name}"] with
      | .ok name => return (name.trim == "default")
      | .error _ => return false
    let (image, pull) ← standbyImage e.cfg
    IO.println s!"  standby image {image}"
    -- the standby first (held): its address goes into the CR
    match ← kubectlApplyStdin (standbyPodYaml e image pull) with
    | .ok _ => pure ()
    | .error err => throw (IO.userError s!"the standby pod could not be created: {err.take 300}")
    if !(← kubectlWaitReady s!"pod/{standbyPod}" e.ns 180) then
      throw (IO.userError "the standby pod did not become Ready")
    let some sIp ← getPodIp standbyPod e.ns | throw (IO.userError "no IP for the standby")
    deployCluster { e.cfg with crExternalFollower := crExternalFollowerYaml sIp }
    discard <| waitClusterSettled e.cfg
    -- its cluster_id is the FlareCluster's UID, which exists now: release the standby
    let uid ← match ← kubectlGetJsonpath "flarecluster" e.cfg.name e.ns "{.metadata.uid}" with
      | .ok o => pure o.trim
      | .error err => throw (IO.userError s!"the FlareCluster's UID could not be read: {err.take 200}")
    if uid == "" then throw (IO.userError "the FlareCluster has no UID")
    clusterUid.set uid
    discard <| sx e s!"printf '{uid}' > /data/cluster_id; rm -f /data/pause"
  onFailure := do
    dumpClusterDiagnostics e.ns s!"app={e.cfg.operatorName}"
    for p in e.parts do
      IO.eprintln s!"# standby p{p} status: {(← status e p).getD "none"}"
      IO.eprintln s!"# standby p{p} state: {(← stateText e p).replace "\n" " | "}"
    let full ← kubectlLogs standbyPod e.ns 20000
    let decisions := (full.splitOn "\n").filter (fun l => (l.splitOn "-run] standby partition=").length ≤ 1)
      |>.filter (fun l => !containsSubstr l "WAL sync completed")
    IO.eprintln s!"# standby log (without status and WAL lines, last 200): {"\n".intercalate (decisions.drop (decisions.length - 200))}"
    for p in e.parts do
      if let some (_, mIp) ← master e p then
        IO.eprintln s!"# master p{p} external followers: {((← statsOf e mIp).getD "").splitOn "\n" |>.filter (containsSubstr · "external_follower") |> String.intercalate " | "}"
  teardown := do
    for n in ← dataWorkers do discard <| kubectl ["uncordon", n]
    discard <| kubectl ["delete", "pod", standbyPod, "-n", e.ns, "--ignore-not-found", "--force", "--grace-period=0"]
    cleanupCluster e.cfg
  tests := [
    { name := "T0: the masters dial the standby (no cluster DNS) and it seeds and follows every partition", run := registration e },
    { name := title, run := operationRun e cordon }
  ]
}

def rollSuite (partitions : Nat) : TestSuite :=
  mkSuite (rollEnv partitions) false
    s!"T1: partitions {partitions}: the pod template changes (memory limit) and the operator's rolling replaces every pod and hands every master over under write load: the live copy is never partial (sampled), the standby ends equal to each master with every ACKed write and dial_connected 1; continuations, re-seeds and the longest lag are reported"

def cordonSuite : TestSuite :=
  mkSuite cordonEnv true
    "T1: partitions 2, memory-backed volumes: cordon + drain of a partition master's node under write load, the move completes: the live copy is never partial (sampled), the standby ends equal to each master with every ACKed write and dial_connected 1; continuations, re-seeds and the longest lag are reported"

def suites : List TestSuite := [rollSuite 1, rollSuite 2, cordonSuite]

end FlareOperator.E2E.Tests.WalStandbyDialRoll

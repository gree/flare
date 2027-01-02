/-
  E2E/Tests/WalStandbyDial.lean — the external standby in REVERSE-DIAL mode on kind
  (issue flare-standby-push; docs/WAL_STANDBY_FOLLOW.md §7.2; design STANDBY-REVERSE-DIAL §10).

  What is real here: a REAL cluster (deployCluster: 2 partitions x 3 replicas, rocksdb on a PVC,
  production-like replication, ordered handover with history continuation) under a client-like
  write load (LoadWriter), and ONE extra pod, `wal-standby-dial`, that runs the product's own
  `flared --wal-standby-follow` with `mode = dial`. The pod is OUTSIDE the cluster the way an external
  host is: no Service, no headless Service, and no cluster DNS (dnsPolicy None, one nameserver
  nothing answers on). It never connects to the cluster. The CR lists its address in
  `spec.externalFollower.peers` and `dial`; the partition masters connect to it (port 12131) with
  `repl_dial`, and over that connection it pulls WAL, probes `stats`, and asks for snapshots
  (`repl_snapshot_request`, answered by a second connection from the master).

  The pod's script is the tiny service manager of wal-standby-follow (pid file, pause file, exit
  log), with two additions: it waits for /data/cluster_id (the FlareCluster's UID, which exists only
  after the cluster is deployed, while the pod's IP is needed in the CR: so the pod starts HELD) and
  it regenerates /data/standby.conf at every start from /data/cluster_id, /data/allow_from and
  /data/conf.extra (a test appends lines such as `snapshot_bwlimit_kbps = 16`).

  Test seams (inert in production): masters: FLARE_TEST_DIAL_CLOSE_DELAY_FILE,
  FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE (a test creates the file in every flared pod) and
  FLARE_TEST_DIAL_SNAPSHOT_DUP=1 (every snapshot request opens two connections, for the whole suite);
  the standby: FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE=/data/barrier (first word `before_lock` or
  `in_lock` holds the snapshot commit at that point; /data/barrier.reached.<point> says it is held).

  T0  registration: the operator writes external-follower-dial / -dial-interval-ms / -cluster-id into
      extra.conf; the standby (no cluster DNS) is adopted by both partitions' masters
      (status mode=dial, connected_from = the master, dial_connected 1 on the master).
  T1  (design §10 item 1) both partitions seed (seed_count 1) and follow under a 40 s write load:
      per partition the standby's copy equals the master's, every ACKed write is on the standby.
  T2  (item 2, tail drain) a planned handover UNDER WRITE LOAD with the standby following continues the
      chain: the demoted master does not close its connection, it retires (fixes S, hands over the tail,
      TAIL_END, the standby's repl_retired_ack), the new master's hello is held until then: no snapshot
      (seed_count unchanged), continued_count +1, retire_drained +1, no fail-closed, no HOLD, copies equal,
      0 ACKed writes missing.
  T3  (item 3) the partition-0 master pod is force-deleted under load: the new master dials, the
      standby catches up (a re-seed is accepted: a restarted master has a new epoch and leaves no
      continuation evidence), copies equal, 0 ACKed writes missing, dial_connected 1 again.
  T4  (item 4) double-hello window: the old master's close is delayed (seam) across a planned switch:
      the standby keeps the new master's connection, the old master never evicts it; data equal.
  T5  (item 5) 60 s of write load across both partitions: 0 ACKed writes missing, copies equal. (The
      restore from a standby copy is unchanged and is proved by wal-standby-restore.)
  T6  (items 5a, 5b) a re-seed is pending on the old master (snapshot delay seam) while a planned
      switch happens: after the new master's hello is adopted, a late snapshot connection of the old
      history (forged from the debug pod with the old identity) is refused at acceptance, and the
      standby ends equal to the NEW master.
  T7  (item 5c) a switch while a (throttled) snapshot of the USER'S RESET is being received: the receive is
      aborted by the master's loss and nothing is committed from it (no SEEDED line between the abort and
      the new session's adoption). The user's request stays until a new copy is proven (STANDBY-RESEED-POLICY:
      a seed that is interrupted inside the process is tried again), so the standby takes ONE new snapshot
      from the new master: seed_count seed0+1 exactly (not +2), reset_count +1, no hold, equal. (A seed that
      is interrupted and then restarted WITHOUT a pending user request holds: wal-standby-hold H1.)
  T8  (item 5e) the commit barrier: (a) held before the critical section while a new hello is adopted:
      the commit is dropped by the token check, the live copy's cursor does not move; (b) held inside
      it: the new hello waits, the commit finishes first (SEEDED before the next adoption); copies
      equal after both.
  T9  (item 5d) duplicate snapshot connections (seam): one is accepted, the other refused; a late
      connection of the previous attempt is refused and changes nothing.
  T10 (item 6) a connection from outside allow_from is closed unread; a hello with another cluster_id
      is refused; the standby is adopted again when both are restored.
  T11 (item 7) removing `dial` from the CR (`dial: []`) stops the connections without recreating a
      pod; putting it back is adopted again and the standby catches up.
  T13 (rc82) the progress of a throttled seed is visible on both sides: while the standby receives the
      snapshot, the master's `snapshot_active` is 1 and its live work for the standby (`snapshot_checked_bytes`
      + `snapshot_sent_bytes`: the serve reads every file twice, a CRC pass then the stream) is above 0 and grows
      between two samples (total named, started set), and the standby's status says
      `seed_stage=transfer` with `seed_received_bytes` growing too. After the transfer the standby's stages
      only move forward (transfer, verify, restore, count, follow-catchup; a stage shorter than the poll
      is not seen), and when it follows again the stage is `none` and the master's live numbers are 0.
      A transfer too short to sample twice is NOT SET UP, never a pass.

  The kind pods cannot be run from a kjob pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyDial

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def closeDelayFile : String := "/tmp/dial-close-delay"
private def snapDelayFile : String := "/tmp/dial-snap-delay"
private def sessionReadFile : String := "/tmp/dial-session-read-ms"

def cfg : ClusterConfig :=
  { name := "waldial", «namespace» := "flare-wal-standby-dial", partitions := 2, replicas := 3,
    debugPod := "debug-wal-dial", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-waldial",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    drainSeconds := 60,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    nodeGuard := true,
    flaredEnv := [("FLARE_TEST_DIAL_CLOSE_DELAY_FILE", closeDelayFile),
                  ("FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE", snapDelayFile),
                  ("FLARE_TEST_DIAL_SESSION_READ_MS_FILE", sessionReadFile),
                  ("FLARE_TEST_DIAL_SNAPSHOT_DUP", "1")],
    -- the CR owns extra.conf (it carries externalFollower): the startup-only options must be in it too
    extraFlaredConf :=
      "rocksdb-write-buffer-size-mb = 4\nrocksdb-wal-ttl-seconds = 600\nrocksdb-wal-size-limit-mb = 256\nrocksdb-block-cache-size-mb = 64",
    reserveInCr := true,
    crRocksdbExtra := "    writeBufferSizeMb: 4\n    walTtlSeconds: 600\n    walSizeLimitMb: 256\n    blockCacheSizeMb: 64" }

def ns : String := cfg.«namespace»
def debugPod : String := cfg.debugPod
def port : Nat := cfg.flarePort
def standbyPod : String := "wal-standby-dial"
def listenPort : Nat := 12131
def extHost : String := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"
def partitions : List Nat := [0, 1]

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "wal-standby-dial", test := test }

/-- The FlareCluster's UID (the standby's cluster_id), read once the cluster exists. -/
initialize clusterUid : IO.Ref String ← IO.mkRef ""

/-! ## The standby pod -/

/-- Held until /data/cluster_id exists and /data/pause is gone; the configuration is rewritten at every
    start. -/
def standbyScript : String := "mkdir -p /data/p0 /data/p1
touch /data/pause
while true; do
  if [ -f /data/pause ] || [ ! -s /data/cluster_id ]; then sleep 1; continue; fi
  allow=$(cat /data/allow_from 2>/dev/null || echo 10.0.0.0/8)
  cid=$(cat /data/cluster_id)
  {
    printf 'mode = dial\\nlisten = 0.0.0.0:12131\\ncluster_id = %s\\nallow_from = %s\\n' $cid $allow
    printf 'max_batches = 500\\nmax_response_bytes = 1048576\\npoll_interval_ms = 100\\nretry_initial_ms = 500\\nretry_max_ms = 5000\\nreseed_min_interval_s = 5\\nstatus_interval_s = 2\\nblock_cache_mb = 32\\nwrite_buffer_mb = 16\\n'
    cat /data/conf.extra 2>/dev/null
    printf '[partition 0]\\ndata_dir = /data/p0\\n[partition 1]\\ndata_dir = /data/p1\\n'
  } > /data/standby.conf
  FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE=/data/barrier FLARE_TEST_SEED_SPOOL_SLOW_FILE=/data/seed-slow FLARE_TEST_SEED_REPLAY_BARRIER_FILE=/data/seed-replay-barrier flared --wal-standby-follow /data/standby.conf &
  echo $! > /data/pid
  wait $!
  echo \"exit $? $(date +%s)\" >> /data/exits
  sleep 1
done
"

private def indentBlock (s : String) (n : Nat) : String :=
  String.intercalate "\n" (((s.splitOn "\n").filter (· != "")).map fun l => "".pushn ' ' n ++ l)

/-- No Service, no headless Service, no cluster DNS: dnsPolicy None with one nameserver that nothing
    answers on. -/
def standbyPodYaml (image pull : String) : String := s!"apiVersion: v1
kind: Pod
metadata:
  name: {standbyPod}
  namespace: {ns}
  labels:
    app: wal-standby-dial
spec:
  restartPolicy: Never
  dnsPolicy: None
  dnsConfig:
    nameservers: [\"192.0.2.1\"]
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

def sx (cmd : String) : IO (Except String String) :=
  kubectl ["exec", standbyPod, "-n", ns, "--", "sh", "-c", cmd]

def kv (line key : String) : Option String :=
  ((line.splitOn " ").filter (!·.isEmpty)).findSome? fun t =>
    if t.startsWith s!"{key}=" then some (t.drop (key.length + 1)) else none

/-- The follower's last status line of partition `p`. -/
def status (p : Nat) : IO (Option String) := do
  match ← sx s!"cat /data/p{p}/STANDBY_STATUS 2>/dev/null" with
  | .ok o => let t := o.trim; return if t.startsWith "standby " then some t else none
  | .error _ => return none

def statusField (p : Nat) (key : String) : IO (Option String) := do
  return (← status p).bind fun l => kv l key

def statusNat (p : Nat) (key : String) : IO (Option Nat) := do
  return (← statusField p key).bind (·.toNat?)

def stateText (p : Nat) : IO String := do
  match ← sx s!"cat /data/p{p}/STANDBY_STATE 2>/dev/null" with
  | .ok o => return o
  | .error _ => return ""

def stateField (p : Nat) (key : String) : IO (Option String) := do
  return ((← stateText p).splitOn "\n" |>.map (·.trim)).findSome? fun l =>
    if l.startsWith s!"{key} " then some (l.drop (key.length + 1)) else none

def seedCount (p : Nat) : IO Nat :=
  return ((← stateField p "seed_count").bind (·.toNat?)).getD 0

def following (p : Nat) : IO Bool := do
  return (← stateField p "phase") == some "following" && (← statusField p "phase") == some "following"

def allFollowing : IO Bool := do
  let mut ok := true
  for p in partitions do
    ok := ok && (← following p)
  return ok

def waitFollowing (what : String) (timeoutSec : Nat) : IO Bool :=
  waitForCondition what timeoutSec allFollowing

def stopStandby : IO Bool := do
  discard <| sx "touch /data/pause; kill -TERM $(cat /data/pid) 2>/dev/null; true"
  waitForCondition "the follower process is gone" 90 do
    match ← sx "kill -0 $(cat /data/pid) 2>/dev/null && echo up || echo down" with
    | .ok o => return containsSubstr o "down"
    | .error _ => return false

def startStandby : IO Unit :=
  discard <| sx "rm -f /data/pause"

def restartStandby : IO Bool := do
  let ok ← stopStandby
  startStandby
  return ok

/-- The user's initialization of partition `p` (`flared --wal-standby-reset`): the only way a copy is replaced by a
    new snapshot now (STANDBY-RESEED-POLICY). `force` is for a partition that is not held. -/
def resetCopy (p : Nat) (reason : String) (force : Bool := false) : IO Bool := do
  match ← sx s!"flared --wal-standby-reset /data/standby.conf {p} {reason}{if force then " --force" else ""} 2>&1" with
  | .ok o =>
    IO.println s!"  reset p{p}: {o.trim.replace "\n" " | "}"
    return true
  | .error e =>
    IO.eprintln s!"# the reset of partition {p} failed: {e.trim.take 400}"
    return false

def heldNow (p : Nat) : IO Bool := do
  return (← statusField p "hold") == some "1"

/-- Make the standby take a new snapshot although it holds a good copy: the user's reset (with --force), as an
    operator would to initialize it. The follower keeps running; the request stays until the new copy is proven. -/
private def forceReseed (ps : List Nat) : IO Bool := do
  let mut ok := true
  for p in ps do
    ok := ok && (← resetCopy p "e2e-force-reseed" (force := true))
  return ok

/-- After a master restart or a pod replacement the standby HOLDS its copy (a restarted master has a new epoch and
    leaves no continuation evidence, and the standby never replaces a copy by itself): wait for the hold, then do
    what the operator does, the user's reset. Nothing to do when the partition was not held (it followed). -/
private def resetIfHeld (p : Nat) (reason : String) (timeoutSec : Nat := 240) : IO Bool := do
  discard <| waitForCondition s!"partition {p} is held" timeoutSec (heldNow p)
  if (← heldNow p) then
    IO.println s!"  partition {p} held: {(← statusField p "hold_reason").getD "-"} ({(← statusField p "hold_kind").getD "-"})"
    return ← resetCopy p reason
  return true

def standbyLines : IO (List String) := do
  return (← kubectlLogs standbyPod ns 200000).splitOn "\n"

def logCount (needle : String) : IO Nat := do
  return ((← standbyLines).filter (containsSubstr · needle)).length

private def adoptedCount : IO Nat := logCount "reverse dial: partition 0 adopted from"

private def failclosedLogged : IO Nat := logCount "FAIL CLOSED"

/-- Index of the first line at or after `from` that contains `needle`. -/
def findFrom (ls : List String) (needle : String) (from_ : Nat) : Option Nat :=
  ((ls.enum.drop from_).find? fun (_, l) => containsSubstr l needle).map (·.1)

def waitLogGrows (needle : String) (base : Nat) (timeoutSec : Nat) : IO Bool :=
  waitForCondition s!"the standby log has more `{needle}` than {base}" timeoutSec do
    return (← logCount needle) > base

def standbyIp : IO String := do
  return ((← getPodIp standbyPod ns).getD "")

/-! ## The cluster -/

def statsOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'stats\\r\\n' | nc -w 3 {ip} {port}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

def statNat (ip key : String) : IO (Option Nat) := do
  return (← statsOf ip).bind fun o => (statOf o key).bind (·.toNat?)

def statStr (ip key : String) : IO (Option String) := do
  return (← statsOf ip).bind fun o => statOf o key

/-- (master pod, master ip) of partition `p` in the operator's map. -/
def master (p : Nat) : IO (Option (String × String)) := do
  let sync ← operatorTcpCmd debugPod ns cfg.operatorName cfg.operatorPort "node sync"
  match findMasterFqdn (parseNodeSync sync) p with
  | none => return none
  | some f =>
    let pod := podOfFqdn f
    match ← getPodIp pod ns with
    | some ip => return some (pod, ip)
    | none => return none

def dialStat (mIp sIp field : String) : IO (Option Nat) :=
  statNat mIp s!"external_follower.{sIp}:{listenPort}.{field}"

def podUid (pod : String) : IO String := do
  match ← kubectlGetJsonpath "pod" pod ns "{.metadata.uid}" with
  | .ok o => return o.trim
  | .error _ => return ""

def podReady (pod : String) : IO Bool := do
  match ← kubectlGetJsonpath "pod" pod ns "{.status.conditions[?(@.type==\"Ready\")].status}" with
  | .ok o => return o.trim == "True"
  | .error _ => return false

/-- Every flared pod of the cluster. -/
def flaredPods : IO (List String) := getPodNames s!"cluster={cfg.name}" ns

private def setSeam (file : String) (on : Bool) : IO Unit := do
  for p in ← flaredPods do
    discard <| kubectl ["exec", p, "-n", ns, "--", "sh", "-c", if on then s!"touch {file}" else s!"rm -f {file}"]

/-- The file names the control connection's read deadline in ms (a seam); empty `ms` removes it. -/
private def setSessionRead (ms : Option Nat) : IO Unit := do
  for p in ← flaredPods do
    discard <| kubectl ["exec", p, "-n", ns, "--", "sh", "-c",
      match ms with | some v => s!"echo {v} > {sessionReadFile}" | none => s!"rm -f {sessionReadFile}"]

/-- How many times the masters logged the end of a reverse-dial session, over every flared pod. -/
private def sessionEnds : IO Nat := do
  let mut n := 0
  for p in ← flaredPods do
    n := n + (((← kubectlLogs p ns 200000).splitOn "\n").filter (containsSubstr · "reverse dial to ")
      |>.filter (containsSubstr · "the connection ended")).length
  return n

private def mountedConf (pod : String) : IO String := do
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", "cat /etc/flared/extra.conf"] with
  | .ok o => return o
  | .error _ => return ""

/-- Everything that says why the standby is not (or no longer) following, on stderr: the standby's
    process state, configuration, exit log, log tail and per-partition STANDBY_STATUS/STANDBY_STATE,
    and for every flared pod its role, `external_follower.*` stats, extra.conf and dial log lines.
    Printed when a test fails, so a CI run that is later cut off by its time limit still has it. -/
def dumpDialState (why : String) : IO Unit := do
  IO.eprintln s!"# --- wal-standby-dial state: {why} ---"
  let sline (label cmd : String) : IO Unit := do
    let out := match ← sx cmd with
      | .ok o => o
      | .error e => s!"(unreadable: {e.take 200})"
    IO.eprintln s!"# standby {label}: {out.replace "\n" " | "}"
  sline "process" "ps -eo pid,etime,args | grep -E 'flared|sleep' | grep -v grep; ls -l /data /data/p0 /data/p1 2>&1"
  sline "pause/cluster_id/allow_from" "ls -l /data/pause /data/cluster_id /data/allow_from 2>&1; cat /data/cluster_id 2>&1"
  sline "exits" "cat /data/exits 2>&1"
  sline "standby.conf" "cat /data/standby.conf 2>&1"
  sline "listening" "(ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | head -20"
  for p in partitions do
    IO.eprintln s!"# standby p{p} STANDBY_STATUS: {(← status p).getD "none"}"
    IO.eprintln s!"# standby p{p} STANDBY_STATE: {(← stateText p).replace "\n" " | "}"
  let full ← kubectlLogs standbyPod ns 400
  let lines := full.splitOn "\n"
  IO.eprintln s!"# standby log (tail 120 of {lines.length}):\n{"\n".intercalate (lines.drop (lines.length - 120))}"
  -- the session events (hello, hold, adoption, a session that ended) are rare next to the WAL sync lines that fill
  -- the tail: read further back and keep only those, so that the order of a hello and the old session's end is seen
  -- with kubectl's timestamps: the flared log lines carry none
  let longer := (match ← kubectl ["logs", standbyPod, "-n", ns, "--tail=20000", "--timestamps"] with
    | .ok o => o
    | .error e => s!"(unreadable: {e.take 200})").splitOn "\n"
  let events := longer.filter fun l => !containsSubstr l "WAL sync completed" &&
    ["reverse dial", "hold", "held", "adopt", "session", "retir", "timed out", "refused", "closed"].any (containsSubstr l ·)
  IO.eprintln s!"# standby session events (last 80 of {events.length}, from the last {longer.length} log lines):\n{"\n".intercalate (events.drop (events.length - 80))}"
  let sIp ← standbyIp
  for pod in ← flaredPods do
    let podIp := (← getPodIp pod ns).getD ""
    let st := ((← statsOf podIp).getD "").splitOn "\n" |>.filter fun l =>
      containsSubstr l "external_follower" || containsSubstr l "STAT role" || containsSubstr l "STAT state"
    IO.eprintln s!"# flared {pod} ({podIp}) stats: {" | ".intercalate (st.map String.trim)}"
    IO.eprintln s!"# flared {pod} extra.conf: {(← mountedConf pod).replace "\n" " | "}"
    let lg ← kubectlLogs pod ns 3000
    let dl := (lg.splitOn "\n").filter (containsSubstr · "reverse dial")
    IO.eprintln s!"# flared {pod} reverse-dial log (last 15 of {dl.length}): {" | ".intercalate (dl.drop (dl.length - 15))}"
  for p in partitions do
    if let some (mPod, mIp) ← master p then
      let ef := ((← statsOf mIp).getD "").splitOn "\n" |>.filter (containsSubstr · "external_follower")
      IO.eprintln s!"# master p{p} {mPod} ({mIp}) stats external_follower.* (standby {sIp}): {" | ".intercalate (ef.map String.trim)}"
    else
      IO.eprintln s!"# master p{p}: none in the operator's map"

/-- Delete the master of `p` without waiting: the StatefulSet recreates it (a restarted master has a new
    source epoch and dials with a new hello). Returns once the pod is replaced and Ready. -/
def killMasterNoSettle (p : Nat) : IO Bool := do
  let some (m0, _) ← master p | return false
  let uid0 ← podUid m0
  -- The node guard refuses a force delete (grace 0) of a master: it skips the preStop and the ordered
  -- handover. The pod's own UID in the delete-override annotation is the guard's explicit exception, and
  -- this is the crash the test wants. (Without it the delete was refused, the UID never changed and every
  -- caller reported "the master pod was not replaced".)
  discard <| kubectl ["annotate", "pod", m0, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={uid0}"]
  match ← kubectl ["delete", "pod", m0, "-n", ns, "--force", "--grace-period=0", "--wait=false"] with
  | .ok _ => pure ()
  | .error e => IO.eprintln s!"# force delete of {m0} failed: {e.trim.take 400}"
  waitForCondition s!"the master pod {m0} is replaced and Ready" 300 do
    let u ← podUid m0
    return u != "" && u != uid0 && (← podReady m0)

def bounceMaster (p : Nat) : IO Bool := do
  if !(← killMasterNoSettle p) then return false
  discard <| waitClusterSettled cfg
  return (← master p).isSome

/-- A planned switch: graceful deletes of the master of `p` until the node guard lets the pod go, then a
    new master and a settled cluster. -/
def plannedSwitch (c : Ctx) (p : Nat) (m0 : String) : IO Bool := do
  let uid0 ← podUid m0
  c.event s!"the master {m0} of partition {p} is deleted gracefully (the node guard starts the handover)"
  let gone ← waitForCondition s!"the master {m0} is deleted after its handover" 300 do
    discard <| kubectl ["delete", "pod", m0, "-n", ns, "--wait=false"]
    return (← podUid m0) != uid0
  if !gone then return false
  let moved ← waitForCondition "another pod is the master" 300 do
    match ← master p with
    | some (q, _) => return q != m0
    | none => return false
  if moved then discard <| waitClusterSettled cfg
  return moved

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

def standbyCopy (p : Nat) : IO (Option (List (String × String))) := do
  match ← kubectlLong 300 ["exec", standbyPod, "-n", ns, "--", "sh", "-c",
      s!"flared --dump-checkpoint /data/p{p}/flare.rocksdb 2>/dev/null"] with
  | .ok o => return parseDump o
  | .error _ => return none

def diffCopies (m f : List (String × String)) : Nat × Nat :=
  let fi : Std.HashMap String String := f.foldl (fun h (k, v) => h.insert k v) {}
  let mi : Std.HashMap String String := m.foldl (fun h (k, v) => h.insert k v) {}
  ((m.filter fun (k, v) => fi.get? k != some v).length, (f.filter fun (k, _) => !mi.contains k).length)

/-- Every partition's standby has applied what its master has and follows. -/
def waitCaughtUp (timeoutSec : Nat) : IO Bool :=
  waitForCondition "the standby at every master's position" timeoutSec do
    let mut ok := true
    for p in partitions do
      match ← master p with
      | none => ok := false
      | some (_, ip) =>
        let head := (← statNat ip "rocksdb_latest_sequence_number").getD 0
        let cursor := (← statusNat p "cursor").getD 0
        ok := ok && head > 0 && cursor ≥ head && (← following p)
    return ok

/-- After a load: the standby catches up, is held, and each partition's database is compared with its
    master's copy; the follower is started again. `none` = equal and every ACKed write is on the standby. -/
def verifyEqual (c : Ctx) (acked : List WriteRec) : IO (Option String) := do
  if !(← waitCaughtUp 420) then
    return some s!"the standby did not reach the masters' positions (status p0: {(← status 0).getD "none"}; p1: {(← status 1).getD "none"})"
  if !(← stopStandby) then return some "the follower did not stop"
  let mut union : List (String × String) := []
  let mut bad : Option String := none
  for p in partitions do
    let sc ← standbyCopy p
    let some (_, mIp) ← master p | bad := some (unobservable s!"no master of partition {p}")
    if bad.isNone then
      match ← c.ownCopy mIp, sc with
      | some mc, some scopy =>
        let (missing, extra) := diffCopies mc scopy
        c.event s!"partition {p}: master {mc.length} keys, standby {scopy.length} keys; missing {missing}, extra {extra}"
        if missing != 0 || extra != 0 then
          bad := some s!"partition {p}: the standby's copy differs from the master's: {missing} missing or with another value, {extra} extra"
        union := union ++ scopy
      | _, _ => bad := some (unobservable s!"a copy of partition {p} could not be read")
  startStandby
  if let some why := bad then return some why
  let lost := missingAcks acked union
  c.event s!"ACKed writes {acked.length}, missing on the standby {lost.length}"
  if !lost.isEmpty then
    return some s!"{lost.length} ACKed write(s) are not on the standby (first: {(lost.head?.map (·.key)).getD "?"})"
  return none

def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

/-- A line sent to the standby's listener from inside the cluster (a forged master). -/
private def forge (line : String) : IO Unit := do
  let ip ← standbyIp
  discard <| execInDebugPod debugPod ns s!"printf '{line}\\r\\n' | nc -w 3 {ip} {listenPort}"

/-- Session number of the last adoption of partition 0 in the standby's log. -/
private def lastSession : IO Nat := do
  let ls := (← standbyLines).filter (containsSubstr · "reverse dial: partition 0 adopted from")
  match ls.getLast? with
  | none => return 0
  | some l =>
    let rest := ((l.splitOn "(session ").drop 1).headD ""
    return (rest.takeWhile Char.isDigit).toNat?.getD 0

def identityOf (ip : String) : IO (Option (String × String × String)) := do
  match ← statStr ip "rocksdb_source_epoch", ← statStr ip "rocksdb_incarnation", ← statStr ip "rocksdb_master_id" with
  | some e, some i, some m => return some (e.trim, i.trim, m.trim)
  | _, _, _ => return none

private def connectedFrom (p : Nat) : IO String :=
  return ((← statusField p "connected_from").getD "")

/-! ## Tests -/

private def t0 : IO TestResult := do
  let c := ctx "t0-dial-registration"
  let sIp ← standbyIp
  let uid ← clusterUid.get
  if sIp == "" || uid == "" then return .fail (notSetUp "no standby IP or cluster UID")
  -- the standby has no cluster DNS
  let resolv := (← sx "cat /etc/resolv.conf").toOption.getD ""
  if !containsSubstr resolv "192.0.2.1" || containsSubstr resolv "cluster.local" then
    return .fail s!"the standby pod has the cluster's DNS: {resolv.replace "\n" " | "}"
  let resolved := (← sx s!"getent hosts {extHost} >/dev/null 2>&1 && echo resolved || echo unresolved").toOption.getD ""
  if containsSubstr resolved "unresolved" == false then
    return .fail s!"the standby resolved a cluster service name ({extHost})"
  for p in partitions do
    let some (mPod, _) ← master p | return .fail (notSetUp s!"no master of partition {p}")
    let landed ← waitForCondition s!"extra.conf of {mPod} carries the dial lines" 240 do
      let conf ← mountedConf mPod
      return containsSubstr conf s!"external-follower-dial = {sIp}:{listenPort}"
        && containsSubstr conf "external-follower-dial-interval-ms = 2000"
        && containsSubstr conf s!"external-follower-cluster-id = {uid}"
    if !landed then
      return .fail s!"the operator never wrote the CR's dial lines into extra.conf of {mPod}: {(← mountedConf mPod).replace "\n" " | "}"
  if !(← waitFollowing "the standby seeded and following (both partitions)" 420) then
    return .fail s!"the standby is not following (p0 {(← status 0).getD "none"}; p1 {(← status 1).getD "none"})"
  for p in partitions do
    let some (mPod, mIp) ← master p | return .fail (notSetUp s!"no master of partition {p}")
    if (← statusField p "mode") != some "dial" then
      return .fail s!"partition {p}: the status line does not say mode=dial: {(← status p).getD "none"}"
    let from_ ← connectedFrom p
    if !from_.startsWith mIp then
      return .fail s!"partition {p}: connected_from is `{from_}`, expected the master {mPod} at {mIp}"
    let up ← waitForCondition s!"the master {mPod} counts its dial connection" 60 do
      return (← dialStat mIp sIp "dial_connected") == some 1
    if !up then return .fail s!"the master {mPod} of partition {p} does not report dial_connected 1 for {sIp}"
  c.event s!"both masters dial {sIp}:{listenPort}; the standby has no cluster DNS"
  return .pass

private def t1 : IO TestResult := do
  let c := ctx "t1-seed-and-follow"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  for p in partitions do
    if (← seedCount p) != 1 then return .fail s!"partition {p}: seed_count is {← seedCount p}, expected 1 after the first seed"
  -- the snapshot carries the master's count at the checkpoint: where a master keeps the durable counter (ready), the
  -- standby takes the count from the snapshot instead of scanning every key
  let mut countersReady := true
  for p in partitions do
    let some (_, mip) ← master p | return .fail (notSetUp s!"no master of partition {p}")
    if (← statStr mip "durable_count") != some "ready" then countersReady := false
  if countersReady then
    let carried ← logCount "counts from the snapshot"
    if carried < partitions.length then
      return .fail s!"every master keeps the durable counter, yet the standby took the counts from the snapshot {carried} time(s) for {partitions.length} seeded partition(s): it scanned"
  else
    c.event "the masters do not all keep the durable counter: the counts-from-the-snapshot check is not applicable"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t1" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 40000
  let some res ← c.stopLoad "t1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 500 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  match ← verifyEqual c acked with
  | some why => return .fail why
  | none =>
    for p in partitions do
      if (← seedCount p) != 1 then return .fail s!"partition {p} re-seeded although nothing changed"
    return .pass

private def t2 : IO TestResult := do
  let c := ctx "t2-planned-handover-under-load"
  if !(← waitFollowing "the standby following" 120) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let seed0 ← seedCount 0
  let cont0 := (← statusNat 0 "continued_count").getD 0
  let drained0 := (← statusNat 0 "retire_drained").getD 0
  let fc0 ← failclosedLogged
  let holds0 ← logCount "HOLD_COPY ("
  let some (m0, _) ← master 0 | return .fail (notSetUp "no master of partition 0")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  -- the handover happens WHILE the master takes writes: the standby is behind by the writes of the last poll, the
  -- old master's tail is what makes the chain continue without a snapshot
  if !(← c.startLoad "t2" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 10000
  let moved ← plannedSwitch c 0 m0
  let continued ← waitForCondition "the standby continued on the new master" 300 do
    return (← following 0) && (← statusNat 0 "continued_count").getD 0 > cont0
  IO.sleep 10000
  let some res ← c.stopLoad "t2" 2 | return .fail (unobservable "the load's log could not be read")
  if !moved then return .fail (notSetUp s!"the master did not move away from {m0}")
  let acked := ackedOf res
  c.event s!"{loadStats res |>.summary "t2"}"
  if acked.length < 300 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  if !continued then
    return .fail s!"the standby did not continue after the planned handover under load (seed_count {seed0} -> {← seedCount 0}, hold {(← statusField 0 "hold").getD "-"} {(← statusField 0 "hold_reason").getD "-"}, status {(← status 0).getD "none"})"
  if (← seedCount 0) != seed0 then
    return .fail s!"a planned handover under load re-seeded: seed_count {seed0} -> {← seedCount 0} (reason {(← statusField 0 "failclosed_reason").getD "-"})"
  if (← heldNow 0) || (← logCount "HOLD_COPY (") != holds0 then
    return .fail s!"a planned handover under load held the copy ({(← statusField 0 "hold_reason").getD "-"}): the old master's tail was not handed over"
  if (← failclosedLogged) != fc0 then return .fail "the standby failed closed during a planned handover"
  if (← statusNat 0 "continued_count").getD 0 != cont0 + 1 then
    return .fail s!"the chain was continued {(← statusNat 0 "continued_count").getD 0 - cont0} time(s), expected once"
  if (← statusNat 0 "retire_drained").getD 0 != drained0 + 1 then
    return .fail s!"the old master's tail was not read to its end and acknowledged exactly once (retire_drained {drained0} -> {(← statusNat 0 "retire_drained").getD 0}; retire_holds {(← statusNat 0 "retire_holds").getD 0}, retire_hold_timeouts {(← statusNat 0 "retire_hold_timeouts").getD 0})"
  if (← statusNat 0 "retire_hold_timeouts").getD 0 != 0 then
    return .fail "the new master's hello was adopted by the hold's time limit, not after the old tail"
  verifyEqual c acked >>= fun | some why => return .fail why | none => return .pass

private def t3 : IO TestResult := do
  let c := ctx "t3-master-pod-deleted"
  if !(← waitFollowing "the standby following" 180) then return .fail "the standby is not following"
  let sIp ← standbyIp
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t3" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  let ok ← bounceMaster 0
  IO.sleep 20000
  let some res ← c.stopLoad "t3" 2 | return .fail (unobservable "the load's log could not be read")
  if !ok then return .fail (notSetUp "the master pod was not replaced")
  let acked := ackedOf res
  -- the restarted master has a new epoch and no continuation evidence: the standby holds its copy (the dedicated
  -- suite wal-standby-hold checks the hold itself); the user's reset takes the new snapshot
  if !(← resetIfHeld 0 "t3-master-restart") then return .fail "the reset of partition 0 failed"
  if !(← waitFollowing "the standby following the restarted master" 480) then
    return .fail s!"the standby did not recover (status {(← status 0).getD "none"})"
  let some (_, mIp) ← master 0 | return .fail (unobservable "no master after the restart")
  let up ← waitForCondition "the master counts its dial connection again" 120 do
    return (← dialStat mIp sIp "dial_connected") == some 1
  if !up then return .fail "dial_connected is not 1 on the restarted master"
  verifyEqual c acked >>= fun | some why => return .fail why | none => return .pass

private def t4 : IO TestResult := do
  let c := ctx "t4-double-hello"
  if !(← waitFollowing "the standby following" 180) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let some (m0, _) ← master 0 | return .fail (notSetUp "no master of partition 0")
  let retired0 ← logCount "not adopted (retired_identity)"
  setSeam closeDelayFile true
  let moved ← plannedSwitch c 0 m0
  if !moved then
    setSeam closeDelayFile false
    return .fail (notSetUp s!"the master did not move away from {m0}")
  let some (_, nIp) ← master 0 | return .fail (unobservable "no master after the switch")
  let onNew ← waitForCondition "the standby is connected to the new master" 120 do
    return (← connectedFrom 0).startsWith nIp
  if !onNew then
    setSeam closeDelayFile false
    return .fail s!"the standby is not on the new master {nIp}: connected_from {← connectedFrom 0}"
  -- the old master (its close is delayed) must never take the connection back
  for _ in [0:6] do
    IO.sleep 5000
    if !(← connectedFrom 0).startsWith nIp then
      setSeam closeDelayFile false
      return .fail s!"the old master evicted the new master's connection: connected_from {← connectedFrom 0}"
  c.event s!"retired-identity refusals during the window: {(← logCount "not adopted (retired_identity)") - retired0}"
  setSeam closeDelayFile false
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following the new master"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

private def t5 : IO TestResult := do
  let c := ctx "t5-load-no-loss"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "t5" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 60000
  let some res ← c.stopLoad "t5" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  if acked.length < 800 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  verifyEqual c acked >>= fun | some why => return .fail why | none => return .pass

private def t6 : IO TestResult := do
  let c := ctx "t6-late-snapshot"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let uid ← clusterUid.get
  let some (m0, mIp0) ← master 0 | return .fail (notSetUp "no master of partition 0")
  let some (e0, i0, mid0) ← identityOf mIp0 | return .fail (unobservable "the old master's identity could not be read")
  let gen0 ← lastSession
  let seed0 ← seedCount 0
  let seeds0 ← logCount "seed from"
  setSeam snapDelayFile true
  discard <| forceReseed [0]
  if !(← waitLogGrows "seed from" seeds0 120) then
    setSeam snapDelayFile false
    return .fail (notSetUp "the standby did not start a re-seed")
  let moved ← plannedSwitch c 0 m0
  if !moved then
    setSeam snapDelayFile false
    return .fail (notSetUp s!"the master did not move away from {m0}")
  let some (_, nIp) ← master 0 | return .fail (unobservable "no master after the switch")
  let onNew ← waitForCondition "the new master's hello is adopted" 180 do
    return (← connectedFrom 0).startsWith nIp
  if !onNew then
    setSeam snapDelayFile false
    return .fail s!"the new master was not adopted: connected_from {← connectedFrom 0}"
  -- a late snapshot connection of the OLD history, after the new hello: refused at acceptance
  let ident0 ← logCount "refused (identity_mismatch)"
  forge s!"repl_dial_snapshot 0 {uid} {e0} {i0} {mid0} {gen0} a0-1"
  if !(← waitLogGrows "refused (identity_mismatch)" ident0 30) then
    setSeam snapDelayFile false
    return .fail "the late snapshot connection of the old master was not refused (identity_mismatch)"
  setSeam snapDelayFile false
  let reseeded ← waitForCondition "the standby re-seeded from the new master" 480 do
    return (← following 0) && (← seedCount 0) > seed0
  if !reseeded then return .fail s!"the standby did not re-seed on the new session (status {(← status 0).getD "none"})"
  c.event s!"refusals of snapshot connections in the log: {← logCount "snapshot connection of partition 0"}"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

private def t7 : IO TestResult := do
  let c := ctx "t7-switch-while-receiving"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  -- the throttle is read at start: restart the follower with it before the user's reset
  discard <| sx "printf 'snapshot_bwlimit_kbps = 16\\n' > /data/conf.extra"
  discard <| restartStandby
  if !(← waitFollowing "the standby following with the throttle" 300) then
    discard <| sx "rm -f /data/conf.extra"
    return .fail "the standby did not follow after the restart with the throttle"
  let seed0 ← seedCount 0
  let reset0 := (← statusNat 0 "reset_count").getD 0
  let recv0 ← logCount "snapshot bootstrap: receiving"
  discard <| forceReseed [0]
  if !(← waitLogGrows "snapshot bootstrap: receiving" recv0 180) then
    discard <| sx "rm -f /data/conf.extra"
    return .fail (notSetUp "the standby never started receiving a snapshot")
  let failed0 ← logCount "snapshot bootstrap failed mid-stream"
  let seeded0 ← logCount "SEEDED from"
  let base ← standbyLines
  if !(← bounceMaster 0) then
    discard <| sx "rm -f /data/conf.extra"
    return .fail (notSetUp "the master pod was not replaced")
  let aborted ← waitLogGrows "snapshot bootstrap failed mid-stream" failed0 180
  if !aborted then
    discard <| sx "rm -f /data/conf.extra"
    return .fail "the receive was not aborted by the switch"
  -- the user's request is still there: the standby takes ONE new snapshot, from the new master (the retry of a seed
  -- inside the process); lift the throttle so that it can finish
  discard <| sx "rm -f /data/conf.extra"
  discard <| restartStandby
  if !(← waitFollowing "the standby following the new session" 600) then
    return .fail s!"the standby did not re-seed (status {(← status 0).getD "none"})"
  -- nothing was committed from the aborted receive: between the abort and the first adoption of the NEW master there is no SEEDED
  let after ← standbyLines
  let abortIdx := (findFrom after "snapshot bootstrap failed mid-stream" base.length).getD base.length
  let adoptIdx := (findFrom after "reverse dial: partition 0 adopted from" abortIdx).getD after.length
  let early := after.enum.filter fun (i, l) => i > abortIdx && i < adoptIdx && containsSubstr l "SEEDED from"
  if !early.isEmpty then return .fail "a snapshot was committed from the aborted receive"
  if (← logCount "SEEDED from") != seeded0 + 1 then
    return .fail s!"expected exactly one new snapshot (the user's reset, on the new master), the log has {(← logCount "SEEDED from") - seeded0}"
  if (← seedCount 0) != seed0 + 1 then
    return .fail s!"seed_count {seed0} -> {← seedCount 0}: expected exactly one new seed (the user's reset completing on the new master)"
  if (← heldNow 0) then
    return .fail s!"the standby is held ({(← statusField 0 "hold_reason").getD "-"}) although the user's request is what took the new snapshot"
  if (← statusNat 0 "reset_count").getD 0 != reset0 + 1 then
    return .fail s!"reset_count {reset0} -> {(← statusNat 0 "reset_count").getD 0}: the user's reset did not finish exactly once"
  c.event s!"the aborted receive committed nothing; the user's reset completed on the new master (seed_count {seed0} -> {← seedCount 0})"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

private def t8 : IO TestResult := do
  let c := ctx "t8-commit-barrier"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  -- (a) held before the critical section: the new hello is adopted first, the token check drops the commit
  discard <| sx "rm -f /data/barrier.reached.*; printf 'before_lock\\n' > /data/barrier"
  let seed0 ← seedCount 0
  discard <| forceReseed [0]
  let held ← waitForCondition "the commit is held before the lock" 180 do
    match ← sx "[ -f /data/barrier.reached.before_lock ] && echo yes || echo no" with
    | .ok o => return containsSubstr o "yes"
    | .error _ => return false
  if !held then
    discard <| sx "rm -f /data/barrier"
    return .fail (notSetUp "the commit never reached the barrier")
  let cursor0 := (← statusNat 0 "cursor").getD 0
  let base ← standbyLines
  let adopted0 ← adoptedCount
  if !(← bounceMaster 0) then
    discard <| sx "rm -f /data/barrier"
    return .fail (notSetUp "the master pod was not replaced")
  let newHello ← waitLogGrows "reverse dial: partition 0 adopted from" adopted0 180
  discard <| sx "rm -f /data/barrier"
  if !newHello then return .fail "the new master's hello was not adopted while the commit was held"
  let dropped ← waitForCondition "the commit is dropped by the token check" 120 do
    return (← logCount "is dropped at the commit: a newer session was adopted") > 0
  if !dropped then return .fail "the held commit was not dropped by the token check"
  let after ← standbyLines
  let dropIdx := (findFrom after "is dropped at the commit: a newer session was adopted" base.length).getD after.length
  let between := (after.enum.filter fun (i, l) => i ≥ base.length && i < dropIdx
      && (containsSubstr l "restore completed" || containsSubstr l "SEEDED from"))
  if !between.isEmpty then return .fail "the dropped commit still changed the copy (restore completed / SEEDED before the drop)"
  -- the user's request is still pending, so the new session's snapshot follows the drop within a second: the live
  -- seed_count and cursor are not read at the drop (they race with that snapshot); the log order above shows that
  -- nothing was committed before the drop, and the request ends in exactly one new seed (as in T7)
  c.event s!"cursor while held {cursor0}"
  if !(← waitFollowing "the standby re-seeded on the new session" 480) then
    return .fail s!"the standby did not re-seed after the drop (status {(← status 0).getD "none"})"
  if (← seedCount 0) != seed0 + 1 then
    return .fail s!"seed_count {seed0} -> {← seedCount 0}: expected exactly one new seed (the user's reset, on the new master), none from the dropped commit"
  match ← verifyEqual c [] with
  | some why => return .fail why
  | none => pure ()
  -- (b) held inside the critical section: a new hello waits for the commit, the commit finishes first
  discard <| sx "rm -f /data/barrier.reached.*; printf 'commit_lock_timeout_ms = 120000\\n' > /data/conf.extra; printf 'in_lock\\n' > /data/barrier"
  discard <| forceReseed [0]
  let held2 ← waitForCondition "the commit is held inside the lock" 180 do
    match ← sx "[ -f /data/barrier.reached.in_lock ] && echo yes || echo no" with
    | .ok o => return containsSubstr o "yes"
    | .error _ => return false
  if !held2 then
    discard <| sx "rm -f /data/barrier /data/conf.extra"
    return .fail (notSetUp "the commit never reached the in-lock barrier")
  let base2 := (← standbyLines).length
  let ok2 ← killMasterNoSettle 0
  discard <| sx "rm -f /data/barrier"
  if !ok2 then
    discard <| sx "rm -f /data/conf.extra"
    return .fail (notSetUp "the master pod was not replaced")
  let seededFirst ← waitForCondition "the held commit finished (SEEDED)" 180 do
    return ((← standbyLines).enum.any fun (i, l) => i ≥ base2 && containsSubstr l "SEEDED from" && containsSubstr l "(reverse dial)")
  if !seededFirst then
    discard <| sx "rm -f /data/conf.extra"
    return .fail "the commit held inside the lock did not finish"
  let after2 ← standbyLines
  -- the commit's work under the lock ends with "restore completed" (the swap, logged inside the critical section); the
  -- SEEDED line is written after the lock is released, so a hello that was waiting for the lock is adopted (and logged)
  -- between the two, in either order with SEEDED. The adoption must come after the swap, never before it.
  let restoreIdx := (after2.enum.find? fun (i, l) => i ≥ base2 && containsSubstr l "restore completed").map (·.1)
  let adoptIdx := (after2.enum.find? fun (i, l) => i ≥ base2 && containsSubstr l "reverse dial: partition 0 adopted from").map (·.1)
  discard <| sx "rm -f /data/conf.extra"
  let early : Option String := match adoptIdx, restoreIdx with
    | some a, some r => if a < r then some "a new hello was adopted before the held commit finished" else none
    | some _, none => some "a new hello was adopted but the held commit never completed its swap"
    | none, _ => none
  -- the recovery below runs even when the order was wrong: a held standby must not cascade into the next tests
  discard <| waitClusterSettled cfg
  -- the copy just committed was of the master that was killed: the new master has a new epoch, so the standby holds it
  let resetOk ← resetIfHeld 0 "t8-in-lock-commit" 120
  let following ← if resetOk then waitFollowing "the standby following" 480 else pure false
  if let some why := early then return .fail why
  if !resetOk then return .fail "the reset of partition 0 failed"
  if !following then
    return .fail s!"the standby is not following after the in-lock commit (status {(← status 0).getD "none"})"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

private def t9 : IO TestResult := do
  let c := ctx "t9-duplicate-snapshot"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  let uid ← clusterUid.get
  let dup0 ← logCount "refused (duplicate)"
  let none0 ← logCount "refused (no_attempt)"
  let acc0 ← logCount "snapshot connection of partition 0 from"
  let seedB ← seedCount 0
  discard <| forceReseed [0]
  -- the new seed must be counted: `following` alone is true before the reset is picked up, and a reseed that starts
  -- after that wait changed the copy during the late-connection check below (51726108162)
  let reseeded ← waitForCondition "the standby re-seeded" 300 do
    return (← seedCount 0) > seedB && (← allFollowing)
  if !reseeded then return .fail s!"the standby did not re-seed (status {(← status 0).getD "none"})"
  let refused := (← logCount "refused (duplicate)") + (← logCount "refused (no_attempt)")
  if refused <= dup0 + none0 then
    return .fail s!"the second snapshot connection of the attempt was not refused (log has {acc0} earlier connection lines)"
  -- a late connection of the previous attempt: parse its id from the accepted line
  let ls := (← standbyLines).filter (containsSubstr · "snapshot connection of partition 0 from")
    |>.filter (containsSubstr · "accepted (session ")
  let some last := ls.getLast? | return .fail (unobservable "no accepted snapshot connection in the log")
  let attempt := ((((last.splitOn "attempt ").drop 1).headD "").takeWhile fun ch => ch != ')')
  let some (_, mIp) ← master 0 | return .fail (unobservable "no master of partition 0")
  let some (e, i, mid) ← identityOf mIp | return .fail (unobservable "the master's identity could not be read")
  let gen ← lastSession
  let seed0 ← seedCount 0
  let cursor0 := (← statusNat 0 "cursor").getD 0
  let late0 := (← logCount "refused (attempt_mismatch)") + (← logCount "refused (no_attempt)")
  forge s!"repl_dial_snapshot 0 {uid} {e} {i} {mid} {gen} {attempt}"
  let refusedLate ← waitForCondition "the late connection of the previous attempt is refused" 30 do
    return (← logCount "refused (attempt_mismatch)") + (← logCount "refused (no_attempt)") > late0
  if !refusedLate then return .fail "the late connection of the previous attempt was not refused"
  c.event s!"previous attempt {attempt} refused"
  if (← seedCount 0) != seed0 || !(← following 0) then return .fail "the refused connection changed the standby's copy"
  if (← statusNat 0 "cursor").getD 0 < cursor0 then return .fail "the standby's cursor went backwards"
  return .pass

private def t10 : IO TestResult := do
  let c := ctx "t10-allow-from-and-cluster-id"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  let sIp ← standbyIp
  let uid ← clusterUid.get
  let some (_, mIp) ← master 0 | return .fail (notSetUp "no master of partition 0")
  -- outside allow_from
  let out0 ← logCount "outside allow_from"
  let fail0 := (← dialStat mIp sIp "dial_failures").getD 0
  discard <| sx "printf '192.0.2.0/24\\n' > /data/allow_from"
  discard <| restartStandby
  if !(← waitLogGrows "outside allow_from" out0 120) then
    discard <| sx "rm -f /data/allow_from"
    return .fail "a connection from outside allow_from was not refused"
  let failing ← waitForCondition "the master counts failed dials" 120 do
    return (← dialStat mIp sIp "dial_connected") == some 0 && (← dialStat mIp sIp "dial_failures").getD 0 > fail0
  discard <| sx "rm -f /data/allow_from"
  if !failing then return .fail "the master did not see its dials fail while allow_from excluded it"
  discard <| restartStandby
  if !(← waitFollowing "the standby adopted again" 300) then return .fail "the standby did not follow again after allow_from was restored"
  -- another cluster's id
  let cm0 ← logCount "refused (cluster_mismatch)"
  discard <| sx "printf 'not-this-cluster' > /data/cluster_id"
  discard <| restartStandby
  let refused ← waitLogGrows "refused (cluster_mismatch)" cm0 120
  discard <| sx s!"printf '{uid}' > /data/cluster_id"
  if !refused then return .fail "a hello naming another cluster was not refused"
  discard <| restartStandby
  if !(← waitFollowing "the standby adopted again" 300) then return .fail "the standby did not follow again after cluster_id was restored"
  c.event "allow_from and cluster_id refusals seen; following again"
  return .pass

private def t11 : IO TestResult := do
  let c := ctx "t11-remove-dial"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  let sIp ← standbyIp
  let pods ← flaredPods
  let ids : IO (List String) := pods.mapM fun p => do
    match ← kubectlGetJsonpath "pod" p ns "{.metadata.uid}/{.status.containerStatuses[0].restartCount}" with
    | .ok u => return u.trim
    | .error _ => return "?"
  let before ← ids
  match ← kubectl ["patch", "flarecluster", cfg.name, "-n", ns, "--type", "merge",
      "-p", "{\"spec\":{\"externalFollower\":{\"dial\":[]}}}"] with
  | .error e => return .fail s!"could not patch dial to []: {e}"
  | .ok _ => pure ()
  let stopped ← waitForCondition "the masters stop dialing and the standby loses its connection" 300 do
    let mut ok := true
    for p in partitions do
      if let some (_, mIp) ← master p then
        ok := ok && ((← dialStat mIp sIp "dial_connected").getD 0) == 0
      ok := ok && (← statusField p "phase") == some "waiting_hello"
    return ok
  if !stopped then return .fail s!"the connections did not stop after dial: [] (p0 {(← status 0).getD "none"})"
  let after ← ids
  if before != after then return .fail s!"a pod was recreated or restarted by the CR change: {before} -> {after}"
  match ← kubectl ["patch", "flarecluster", cfg.name, "-n", ns, "--type", "merge",
      "-p", s!"\{\"spec\":\{\"externalFollower\":\{\"dial\":[\{\"host\":\"{sIp}\",\"port\":{listenPort}}]}}}"] with
  | .error e => return .fail s!"could not restore dial: {e}"
  | .ok _ => pure ()
  if !(← waitFollowing "the standby adopted again and following" 480) then
    return .fail s!"the standby did not follow again after dial was restored (status {(← status 0).getD "none"})"
  if !(← waitCaughtUp 300) then return .fail "the standby did not catch up after dial was restored"
  c.event s!"pods before and after the CR change: {before} / {← ids}"
  return .pass

/-- The order of the seed stages in the status line (`seed_stage`); `none` is after everything. -/
private def seedStageRank (s : String) : Option Nat :=
  match s with
  | "transfer" => some 0
  | "verify" => some 1
  | "restore" => some 2
  | "count" => some 3
  | "follow-catchup" => some 4
  | "none" => some 5
  | _ => none

private def t13 : IO TestResult := do
  let c := ctx "t13-seed-progress"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let sIp ← standbyIp
  let some (_, mIp) ← master 0 | return .fail (notSetUp "the master of partition 0 is not known")
  -- the throttle is read at start (as in T7)
  discard <| sx "printf 'snapshot_bwlimit_kbps = 8\\n' > /data/conf.extra"
  discard <| restartStandby
  let lift : IO Unit := do
    discard <| sx "rm -f /data/conf.extra"
  if !(← waitFollowing "the standby following with the throttle" 300) then
    lift
    return .fail "the standby did not follow after the restart with the throttle"
  let seed0 ← seedCount 0
  discard <| forceReseed [0]
  let inTransfer ← waitForCondition "the standby is receiving (seed_stage transfer)" 180 (pollMs := 500) do
    return (← statusField 0 "seed_stage") == some "transfer"
  if !inTransfer then
    lift
    return .fail (notSetUp s!"the standby never reported seed_stage transfer (status {(← status 0).getD "none"})")
  -- the first sample: the master has done some work for this standby (checked by the CRC passes + sent) and
  -- says a serve is active. Every file is read twice (CRC pass, then the stream): the live work is
  -- checked + sent out of 2 x total, and it moves during a CRC pass too, when nothing is sent
  let sample : IO (Option (Nat × Nat × Nat × Nat × Nat × Nat × Nat)) := do
    let active ← statNat mIp "external_follower_snapshot_active"
    let sent ← dialStat mIp sIp "snapshot_sent_bytes"
    let checked ← dialStat mIp sIp "snapshot_checked_bytes"
    let total ← dialStat mIp sIp "snapshot_total_bytes"
    let started ← dialStat mIp sIp "snapshot_started_seconds"
    let recv ← statusNat 0 "seed_received_bytes"
    let stage ← statusField 0 "seed_stage"
    match active, sent, checked, total, started, recv, stage with
    | some a, some s, some k, some t, some st, some r, some "transfer" =>
      return if a == 1 && k + s > 0 then some (k + s, s, k, t, st, r, a) else none
    | _, _, _, _, _, _, _ => return none
  let first ← IO.mkRef (none : Option (Nat × Nat × Nat × Nat × Nat × Nat × Nat))
  let got1 ← waitForCondition "the master's checked + sent bytes are above 0 while the serve is active" 120 (pollMs := 500) do
    let s ← sample
    first.set s
    return s.isSome
  if !got1 then
    lift
    return .fail (notSetUp s!"no sample of a running transfer: master {(← statNat mIp "external_follower_snapshot_active")} sent {(← dialStat mIp sIp "snapshot_sent_bytes")} checked {(← dialStat mIp sIp "snapshot_checked_bytes")}, standby {(← status 0).getD "none"}")
  let some (work1, sent1, checked1, total1, started1, recv1, _) ← first.get | return .fail "internal: no first sample"
  IO.sleep 3000
  let some (work2, sent2, checked2, _, _, recv2, _) ← sample
    | do
      lift
      return .fail (notSetUp s!"the transfer was too short to sample twice (the first sample was checked {checked1} sent {sent1}); status {(← status 0).getD "none"}")
  if work2 <= work1 then
    lift
    return .fail s!"the master's checked + sent bytes did not increase between two samples while snapshot_active was 1 (checked {checked1} sent {sent1} -> checked {checked2} sent {sent2})"
  -- the standby sees only the stream: what it received keeps up with what the master sent. Both numbers are
  -- reported with a delay (the master's at most once a second, the standby's STANDBY_STATUS every status interval,
  -- 2 s here, from a number updated once a second), and either side can be ahead at one sample (50242092050: the
  -- standby had 1274 bytes while the master still said 0). So the check is: within 6 s the standby has received at
  -- least what the master had sent at the second sample (a real check: a standby that stops counting fails it)
  if sent2 > 0 then
    let caught ← waitForCondition "the standby's seed_received_bytes reaches the master's sent bytes" 6 (pollMs := 500) do
      return ((← statusNat 0 "seed_received_bytes").getD 0) >= sent2
    if !caught then
      lift
      return .fail s!"the standby's seed_received_bytes did not reach the master's sent bytes within 6 s (master sent {sent1} -> {sent2}; standby received {recv1} -> {(← statusNat 0 "seed_received_bytes").getD 0})"
  if started1 == 0 then
    lift
    return .fail "snapshot_started_seconds is 0 while a serve is active"
  if total1 > 0 && (sent2 > total1 || checked2 > total1) then
    lift
    return .fail s!"sent {sent2} or checked {checked2} is above the total {total1}"
  c.event s!"master checked {checked1} -> {checked2}, sent {sent1} -> {sent2} of {total1} bytes (work {work1} -> {work2} of 2 x total); the standby received {recv1} -> {recv2}"
  -- the transfer ends (the throttle stays: it is the whole transfer); the stages after it only move forward
  let lastRank ← IO.mkRef (0 : Nat)
  let seen ← IO.mkRef ([] : List String)
  let backwards ← IO.mkRef (none : Option String)
  let done ← waitForCondition "the seed ends (following, seed_stage none)" 1500 (pollMs := 300) do
    match ← statusField 0 "seed_stage" with
    | none => return false
    | some st =>
      match seedStageRank st with
      | none => backwards.set (some s!"unknown seed_stage {st}")
      | some r =>
        if r < (← lastRank.get) then backwards.set (some s!"seed_stage went back to {st}")
        lastRank.set (max r (← lastRank.get))
        if !((← seen.get).contains st) then seen.modify (· ++ [st])
      return st == "none" && (← following 0) && (← seedCount 0) == seed0 + 1
  lift
  discard <| restartStandby
  if let some why ← backwards.get then return .fail why
  if !done then return .fail s!"the seed did not finish (status {(← status 0).getD "none"})"
  c.event s!"stages seen in order: {← seen.get}"
  -- nothing in flight on the master any more
  let ended ← waitForCondition "the master's live numbers are back to 0" 60 do
    return (← dialStat mIp sIp "snapshot_sent_bytes") == some 0
      && (← dialStat mIp sIp "snapshot_checked_bytes") == some 0
      && (← statNat mIp "external_follower_snapshot_active") == some 0
  if !ended then return .fail "the master's snapshot_sent_bytes / snapshot_checked_bytes / snapshot_active did not return to 0 after the transfer"
  if !(← waitFollowing "the standby following again" 600) then return .fail "the standby did not follow after the seed"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

/-- `spec.externalFollower` of the suite (the lines are indented 4 spaces under it). -/
def crExternalFollowerYaml (sIp : String) : String :=
  s!"    peers: [{sIp}]\n    dial:\n      - host: {sIp}\n        port: {listenPort}\n    dialIntervalSeconds: 2"

/-- Set when T0 fails: the standby never followed, so every later test would only wait out its own
    timeout (T1..T11 took over an hour in one run and the job's limit cut the suite off before its
    diagnostics). -/
initialize registrationFailed : IO.Ref Bool ← IO.mkRef false

/-- Runs a test; a failure prints the standby/master state at that moment, and a failed T0 makes the
    tests after it fail at once. -/
private def watched (isT0 : Bool) (run : IO TestResult) : IO TestResult := do
  if !isT0 && (← registrationFailed.get) then
    return .fail "T0 failed (the standby was never adopted and following): not waiting again, see the state printed there"
  let r ← run
  if let .fail why := r then
    dumpDialState why
    if isT0 then registrationFailed.set true
  return r

/-- The suite's setup for a cluster configured as `c` (the suite's `cfg`, or that with the durable counter
    armed): `armed` is what runs between the cluster settling and the standby's release (the standby is held
    until then, so its first seed already meets what `armed` set up). `image?`: the standby pod's (image, pull
    policy) when a suite starts it from another build than the default one (the upgrade suite: a released image). -/
def setupDialWith (c : ClusterConfig) (beforeRelease : IO Unit := pure ())
    (image? : Option (String × String) := none) : IO Unit := do
  cleanupCluster c
  discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
  let _ ← waitForCondition s!"namespace {ns} not Terminating" 60 do
    match ← kubectl ["get", "namespace", ns, "-o", "jsonpath={.status.phase}"] with
    | .ok phase => return (phase.trim != "Terminating")
    | .error _ => return true
  discard <| kubectl ["create", "namespace", ns]
  let _ ← waitForCondition s!"default ServiceAccount in {ns}" 120 do
    match ← kubectl ["get", "serviceaccount", "default", "-n", ns, "-o", "jsonpath={.metadata.name}"] with
    | .ok name => return (name.trim == "default")
    | .error _ => return false
  let (image, pull) ← match image? with
    | some ip => pure ip
    | none => standbyImage cfg
  IO.println s!"  standby image {image}"
  -- the standby first (held): its address goes into the CR
  match ← kubectlApplyStdin (standbyPodYaml image pull) with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"the standby pod could not be created: {e.take 300}")
  if !(← kubectlWaitReady s!"pod/{standbyPod}" ns 180) then
    throw (IO.userError "the standby pod did not become Ready")
  let some sIp ← getPodIp standbyPod ns | throw (IO.userError "no IP for the standby")
  deployCluster { c with crExternalFollower := crExternalFollowerYaml sIp }
  discard <| waitClusterSettled c
  beforeRelease
  -- its cluster_id is the FlareCluster's UID, which exists now: release the standby
  let uid ← match ← kubectlGetJsonpath "flarecluster" cfg.name ns "{.metadata.uid}" with
    | .ok o => pure o.trim
    | .error e => throw (IO.userError s!"the FlareCluster's UID could not be read: {e.take 200}")
  if uid == "" then throw (IO.userError "the FlareCluster has no UID")
  clusterUid.set uid
  discard <| sx s!"printf '{uid}' > /data/cluster_id; rm -f /data/pause"
  registrationFailed.set false

def setupDial : IO Unit := setupDialWith cfg

/-- T12: a seed longer than the control connection's read deadline completes (the deadline is 10 s here by the seam;
    in production 1 h). Phase A: a slow transfer. Phase B: a fast transfer and a standby silent for more than twice the
    deadline before it commits (the load of a large copy: after the transfer the standby sends nothing until its first
    repl_sync_wal). The throttle (8 KB/s) makes the seed several times the deadline: at 16 KB/s against 20 s the
    seed of this data set took 21.7 s, under twice the deadline (E2E 49987590508: precondition not met). The standby is silent on the control connection while it receives, so without the fix the
    master ends the session at the deadline and the seed starts over. -/
private def t12 : IO TestResult := do
  let c := ctx "t12-seed-longer-than-the-session-read-deadline"
  if !(← waitFollowing "the standby following" 300) then return .fail "the standby is not following"
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions")
  let deadlineMs : Nat := 10000
  discard <| sx "printf 'snapshot_bwlimit_kbps = 8\\n' > /data/conf.extra"
  discard <| restartStandby
  if !(← waitFollowing "the standby following with the throttle" 300) then
    discard <| sx "rm -f /data/conf.extra"
    return .fail "the standby did not follow after the restart with the throttle"
  setSessionRead (some deadlineMs)
  let seed0 ← seedCount 0
  let recv0 ← logCount "snapshot bootstrap: receiving"
  let ends0 ← sessionEnds
  let t0 ← IO.monoMsNow
  discard <| forceReseed [0]
  let done ← waitForCondition "the throttled seed completes and the standby follows" 900 do
    return (← following 0) && (← seedCount 0) > seed0
  let took := (← IO.monoMsNow) - t0
  let ends1 ← sessionEnds
  let recv1 ← logCount "snapshot bootstrap: receiving"
  setSessionRead none
  discard <| sx "rm -f /data/conf.extra"
  discard <| restartStandby
  if !done then
    return .fail s!"the seed did not complete (status {(← status 0).getD "none"}); session ends in the masters' logs {ends0} -> {ends1}, receive attempts {recv1 - recv0}"
  if took < 2 * deadlineMs then
    return .fail (notSetUp s!"the seed took {took} ms, not longer than the {deadlineMs} ms read deadline twice: nothing was proved")
  c.event s!"the seed took {took} ms against a {deadlineMs} ms read deadline"
  if recv1 - recv0 != 1 then
    return .fail s!"the snapshot was attempted {recv1 - recv0} times (expected 1: the seed must not start over)"
  if ends1 != ends0 then
    return .fail s!"a master logged {ends1 - ends0} session end(s) (\"the connection ended\") while the snapshot was received"
  if !(← waitFollowing "the standby following again" 300) then return .fail "the standby did not follow after the throttle was lifted"
  -- phase B: a SHORT transfer (no throttle) followed by a silent standby (the commit is held before the lock,
  -- where the standby has asked its last pre-commit request and says nothing until the load is done) for longer
  -- than twice the deadline: transfer + load exceed the deadline, the transfer alone does not
  if !(← waitCaughtUp 180) then return .fail (notSetUp "the standby is not at the masters' positions (phase B)")
  setSessionRead (some deadlineMs)
  let seedB ← seedCount 0
  let recvB ← logCount "snapshot bootstrap: receiving"
  let endsB ← sessionEnds
  discard <| sx "rm -f /data/barrier.reached.*; printf 'before_lock\\n' > /data/barrier"
  let tB ← IO.monoMsNow
  discard <| forceReseed [0]
  let heldB ← waitForCondition "the transferred copy waits before its commit" 300 do
    match ← sx "[ -f /data/barrier.reached.before_lock ] && echo yes || echo no" with
    | .ok o => return containsSubstr o "yes"
    | .error _ => return false
  let transferMs := (← IO.monoMsNow) - tB
  if !heldB then
    discard <| sx "rm -f /data/barrier"
    setSessionRead none
    return .fail (notSetUp "the commit never reached the barrier (phase B)")
  if transferMs >= deadlineMs then
    discard <| sx "rm -f /data/barrier"
    setSessionRead none
    return .fail (notSetUp s!"the transfer alone took {transferMs} ms, not under the {deadlineMs} ms read deadline: transfer + load would prove nothing")
  -- the load: silent for more than twice the deadline
  IO.sleep (UInt32.ofNat (2 * deadlineMs + 5000))
  let waitedMs := (← IO.monoMsNow) - tB
  discard <| sx "rm -f /data/barrier"
  let doneB ← waitForCondition "the seed completes after the slow load and the standby follows" 300 do
    return (← following 0) && (← seedCount 0) > seedB
  let endsB1 ← sessionEnds
  let recvB1 ← logCount "snapshot bootstrap: receiving"
  setSessionRead none
  if !doneB then
    return .fail s!"the seed did not complete after a {waitedMs} ms silent load (status {(← status 0).getD "none"}); session ends {endsB} -> {endsB1}, receive attempts {recvB1 - recvB}"
  c.event s!"transfer {transferMs} ms, silent load until {waitedMs} ms, against a {deadlineMs} ms read deadline"
  if recvB1 - recvB != 1 then
    return .fail s!"the snapshot was attempted {recvB1 - recvB} times (expected 1: a silent load must not restart the seed)"
  if endsB1 != endsB then
    return .fail s!"a master logged {endsB1 - endsB} session end(s) (\"the connection ended\") while the standby loaded the copy"
  if !(← waitFollowing "the standby following after the slow load" 300) then return .fail "the standby did not follow after the slow load"
  verifyEqual c [] >>= fun | some why => return .fail why | none => return .pass

def onFailureDial : IO Unit := do
  dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
  for p in partitions do
    IO.eprintln s!"# standby p{p} status: {(← status p).getD "none"}"
    IO.eprintln s!"# standby p{p} state: {(← stateText p).replace "\n" " | "}"
  let full ← kubectlLogs standbyPod ns 20000
  let decisions := (full.splitOn "\n").filter (fun l => (l.splitOn "-run] standby partition=").length ≤ 1)
    |>.filter (fun l => !containsSubstr l "WAL sync completed")
  IO.eprintln s!"# standby log (without status and WAL lines, last 200): {"\n".intercalate (decisions.drop (decisions.length - 200))}"
  for p in partitions do
    if let some (_, mIp) ← master p then
      IO.eprintln s!"# master p{p} external followers: {((← statsOf mIp).getD "").splitOn "\n" |>.filter (containsSubstr · "external_follower") |> String.intercalate " | "}"

def teardownDial : IO Unit := do
  discard <| kubectl ["delete", "pod", standbyPod, "-n", ns, "--ignore-not-found", "--force", "--grace-period=0"]
  cleanupCluster cfg

def suite : TestSuite := {
  name := "wal-standby-dial"
  setup := setupDial
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := "T0: the CR's dial lines reach extra.conf and the masters of both partitions dial the standby, which has no cluster DNS (mode=dial, connected_from, dial_connected 1)", run := watched true t0 },
    { name := "T1: both partitions seed over the dial and follow under write load: every ACKed write is on the standby and each copy equals its master's", run := watched false t1 },
    { name := "T2: a planned handover under write load continues the chain over the dial without a snapshot: the old master hands over its tail (retire_drained +1), continued_count +1, no hold, no ACKed write missing, the copies are equal", run := watched false t2 },
    { name := "T3: the master pod is deleted under load: the new master dials, the standby catches up, the copies are equal and no ACKed write is missing", run := watched false t3 },
    { name := "T4: the old master's close is delayed across a planned switch: the standby keeps the new master's connection and is equal", run := watched false t4 },
    { name := "T5: 60 s of write load across both partitions: 0 ACKed writes missing on the standby, copies equal", run := watched false t5 },
    { name := "T6: a late snapshot connection of an old master is refused after the new hello is adopted; the standby ends equal to the new master", run := watched false t6 },
    { name := "T7: a switch while the user's reset is being received aborts the receive (nothing committed from it); the pending request then takes exactly one new snapshot from the new master", run := watched false t7 },
    { name := "T8: the commit barrier: a hello adopted before the critical section drops the commit (copy, cursor, state unchanged); a hello during it waits for the commit to finish", run := watched false t8 },
    { name := "T9: duplicate snapshot connections of one attempt: one accepted, one refused; a late connection of the previous attempt is refused and changes nothing", run := watched false t9 },
    { name := "T10: a connection from outside allow_from and a hello of another cluster are refused; the standby is adopted again when restored", run := watched false t10 },
    { name := "T11: dial: [] in the CR stops the connections without recreating a pod; restoring it is adopted again and the standby catches up", run := watched false t11 },
    { name := "T12: a seed longer than the control connection's read deadline (shortened by a seam) completes: one snapshot attempt, no session end on the master, the standby follows; also across a silent load after a short transfer", run := watched false t12 },
    { name := "T13: a throttled seed shows its progress on both sides: the master's live sent bytes grow while snapshot_active is 1, the standby's seed_stage is transfer with growing received bytes, the later stages only move forward and both sides are back to 0 / none at the end", run := watched false t13 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyDial

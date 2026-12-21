/-
  E2E/Tests/WalPreForwardFlip.lean — a client write a replica passed on to the master it knew, held by
  that node until the roles have flipped, is never applied as a replica's copy (wal-standby-follow T9,
  full matrix 50575272362; fix bfa9b589: the forward is marked pre on the wire).

  The T9 order, produced on purpose instead of by luck: a replica S passes a client write on to the
  master M (marked pre); the forward waits; the roles flip (S, or the other replica, is the master and M a
  replica); then M decides the forward. Before the fix M judged it by the sender's role in ITS map (L4,
  cluster.cc pre_proxy_write): the sender was the master now, so M applied it as the master's change and
  answered STORED. The sender never applied it, the new master never had it, and M's rebuild dropped it.

  The seam (flared, FLARE_TEST_PRE_HOLD_FILE and FLARE_TEST_PRE_HOLD_PREFIX, inert unless both are set):
  while the file exists on the receiving node, a forward marked pre whose key starts with the prefix waits
  in pre_proxy_write BEFORE the node looks at its own role. The test creates the file on the master M, sends
  one probe write to each replica (their forwards stop at M), flips the roles with a planned switch (the
  node guard's ordered handover), removes the file once M's own map names another master, and reads what
  the probes were answered and where the keys are.

  Three rounds, each on top of the T9 abort (the master is cut from every replica, the handover aborts on
  Th and its rollback map is committed; the cut is removed, every replica follows again) and then the
  retried switch with the probes held. FLARE_OPERATOR_HISTORY_CONTINUATION=on, three copies, a write load
  (2 x 30/s) through the all-pods Service the whole time.

  Passes when, in every round:
    - the seam held the probes (M's log), the abort and the rollback happened, the retried switch moved the
      master away from M, and the new master's epoch reason is `continued` (continuation worked);
    - a probe answered STORED is on the new master and on every other node's copy, the recreated old
      master's included (a key a client was told is stored is never only on a node that rebuilds); a probe
      answered with an error left no copy on one node only: the copies of the nodes agree on it;
    - no ACKed write of the load is missing from any copy.
  And over the three rounds at least one probe is answered STORED (a suite that only refuses every held
  write proves nothing: the path through STORED must have been taken).

  master-wait-msec = 90000 and net-read-timeout = 120: the held forward lives through the switch (W = 20 s
  and the 30 s read timeout of an opened connection would end it first). A suite of its own for that.

  The kind pods cannot be run from a build pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalPreForwardFlip

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl

private def holdFile : String := "/tmp/pre-hold"
private def holdPrefix : String := "t10hold_"

def cfg : ClusterConfig :=
  { name := "pfflip", «namespace» := "flare-pre-flip", partitions := 1, replicas := 3,
    debugPod := "debug-pre-flip", storageBackend := "rocksdb", usePvc := true,
    operatorName := "flare-operator-pfflip",
    flaredMemoryLimit := "2Gi", flaredMemoryRequest := "1Gi", flaredCpuLimit := "2",
    -- as wal-standby-follow: a preStop drain window, the node guard's ordered handover with history
    -- continuation, three replicas (the successor and a remaining replica are both continued)
    drainSeconds := 60,
    operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")],
    nodeGuard := true,
    flaredEnv := [("FLARE_TEST_PRE_HOLD_FILE", holdFile), ("FLARE_TEST_PRE_HOLD_PREFIX", holdPrefix)],
    extraFlaredConf :=
      "master-wait-msec = 90000\nnet-read-timeout = 120\nrocksdb-write-buffer-size-mb = 2\nrocksdb-wal-ttl-seconds = 3600\nrocksdb-wal-size-limit-mb = 256\nrocksdb-block-cache-size-mb = 64" }

private def ns : String := cfg.«namespace»
private def debugPod : String := cfg.debugPod
private def port : Nat := cfg.flarePort

private def ctx (test : String) : Ctx := { cfg := cfg, suite := "wal-pre-forward-flip", test := test }

private def statsOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'stats\\r\\n' | nc -w 3 {ip} {port}" with
  | .ok o => return if containsSubstr o "END" then some o else none
  | .error _ => return none

private def statNat (ip key : String) : IO (Option Nat) := do
  return (← statsOf ip).bind fun o => (statOf o key).bind (·.toNat?)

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

/-- `master`, asked again every 2 s for up to `secs`: right after an abort or a switch the deleted pod may
    still be on its way back (no IP yet) or the operator busy (50629778504 asked once after the abort and
    read "no master" while the rollback map named the old master active). -/
private def masterWithin (secs : Nat) : IO (Option (String × String)) := do
  let mut found : Option (String × String) := none
  for _ in [0:secs / 2] do
    if found.isNone then
      found ← master
      if found.isNone then IO.sleep 2000
  return found

/-- The master of partition 0 in the map of the node at `ip` itself (what that node decides by). -/
private def masterInViewOf (ip : String) : IO (Option String) := do
  match ← execInDebugPod debugPod ns s!"printf 'node sync\\r\\n' | nc -w 3 {ip} {port}" with
  | .ok o => return (findMasterFqdn (parseNodeSync o) 0).map podOfFqdn
  | .error _ => return none

private def flaredLog (pod : String) : IO String := do
  match ← kubectl ["logs", pod, "-n", ns, "-c", "flared", "--tail=50000"] with
  | .ok o => return o
  | .error _ => return ""

/-- The master of partition 0 in the last map the pod logged as accepted ("node map accepted ...;
    masters: 0=<fqdn>/<state>"), as a pod name; none = no such line, or no master in it. -/
private def lastMapMasterOf (pod : String) : IO (Option String) := do
  let lines := ((← flaredLog pod).splitOn "\n").filter (containsSubstr · "node map accepted")
  match lines.getLast? with
  | some l =>
    match (l.splitOn "masters: 0=")[1]? with
    | some rest => if rest.startsWith "/" then return none else return some (podOfFqdn ((rest.splitOn "/").headD ""))
    | none => return none
  | none => return none

/-- The current master and its two replicas, all following it: three distinct pod IPs, the master's among
    them, both others `following`, and the master and the IP set read again unchanged afterwards. none = not
    (yet) such a set. -/
private def followingSet : IO (Option (String × String × List String)) := do
  let some (m, mip) ← master | return none
  let ips := (← getPodIps s!"cluster={cfg.name}" ns).eraseDups
  if ips.length != 3 || !ips.contains mip then return none
  let peers := ips.filter (· != mip)
  for ip in peers do
    if ((← statsOf ip).bind (statOf · "repl_follow_state")) != some "following" then return none
  let some (m', mip') ← master | return none
  let ips' := (← getPodIps s!"cluster={cfg.name}" ns).eraseDups
  if m' != m || mip' != mip || ips'.length != ips.length || !ips'.all ips.contains then return none
  return some (m, mip, peers)

private def setHold (pod : String) (on : Bool) : IO Bool := do
  let cmd := if on then s!"touch {holdFile}" else s!"rm -f {holdFile}"
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", cmd] with
  | .ok _ => return true
  | .error _ => return false

/-- One `set` sent to the node at `ip` in the background (the debug pod keeps the connection open until the
    answer comes: up to 100 s); its first answer line is written to /tmp/<key>.out. -/
private def probeStart (ip key value : String) : IO Bool := do
  let len := value.length
  let script := s!"(printf 'set {key} 0 0 {len}\\r\\n{value}\\r\\n'; sleep 100) | nc {ip} {port} 2>/dev/null | head -1 | tr -d '\\r' > /tmp/{key}.out"
  match ← execInDebugPod debugPod ns s!"rm -f /tmp/{key}.out; nohup sh -c '{script.replace "'" "'\\''"}' >/dev/null 2>&1 &" with
  | .ok _ => return true
  | .error _ => return false

private def probeAnswer (key : String) : IO String := do
  match ← execInDebugPod debugPod ns s!"cat /tmp/{key}.out 2>/dev/null; true" with
  | .ok o => return o.trim
  | .error _ => return ""

private def valueIn (copy : List (String × String)) (key : String) : Option String :=
  (copy.find? (·.1 == key)).map (·.2)

private structure Probe where
  key : String
  value : String
  via : String       -- the replica the client wrote to
  answer : String := ""

private def round (c : Ctx) (r : Nat) : IO (Except String Nat) := do
  let some (m0, mip) ← masterWithin 60 | return .error (notSetUp "no master in the operator's map (asked for 60 s)")
  let ips := (← getPodIps s!"cluster={cfg.name}" ns)
  let peers := ips.filter (· != mip)
  if peers.length < 2 then return .error (notSetUp s!"fewer than two replica pod IPs ({peers})")
  let nodes ← kindNodes
  let rules := peers.foldl (fun acc ip => acc ++ podCutRules nodes mip ip) []
  let opLogs := fun (_ : Unit) => kubectlLogsLabel s!"app={cfg.operatorName}" ns 20000
  -- 1. the T9 abort: the master cut from every replica, one graceful delete (the node guard starts the
  --    handover), the drain is not clean within Th, the operator commits the rollback map
  let opBefore := (← opLogs ())
  let abortedBefore := ((opBefore.splitOn "draining -> aborted").length) - 1
  match ← installCuts rules with
  | .error (why, part) =>
    removeCuts part
    return .error (notSetUp s!"could not cut the master from its replicas: {why}")
  | .ok installed =>
    c.event s!"round {r}: cut {mip} <-> {peers}; deleting the master {m0} (the node guard starts the handover)"
    discard <| kubectl ["delete", "pod", m0, "-n", ns, "--wait=false"]
    let aborted ← waitForCondition "the handover aborted from draining on Th and its rollback map was committed" 150 do
      let l ← opLogs ()
      return ((l.splitOn "draining -> aborted").length) - 1 > abortedBefore && containsSubstr l "not drained within"
    IO.sleep 15000
    removeCuts installed
    c.event s!"round {r}: aborted={aborted}; cut removed"
    if !aborted then return .error (notSetUp "the forced abort was not produced")
  -- the retry continues the history only when the replicas follow the CURRENT master's WAL: the deleted old
  -- master is still Terminating, so the operator may retry the handover and promote another pod before this
  -- wait ends (e54d447e 50708362729 round 3: nodes-2 was promoted after the abort and the wait kept asking it,
  -- the new master, to follow). The set that passed (master, its two replicas) is the one the probes use
  let setRef ← IO.mkRef (none : Option (String × String × List String))
  let rejoined ← waitForCondition "the current master's two replicas follow its WAL (three distinct pods, read twice)" 240 do
    let fs ← followingSet
    setRef.set fs
    return fs.isSome
  let some (m1, m1ip, peers1) ← setRef.get | return .error (notSetUp s!"the replicas did not follow again after the abort (rejoined={rejoined})")
  -- the replicas route the probes by THEIR map: the operator's answer can name m1 while a replica still
  -- decides by another map (3d2060d5 50702466658 round 2: both replicas found m1 "a proxy now" and routed the
  -- probes to the master in force, so no pre forward reached m1). Wait until every other pod accepted a map
  -- naming m1 as the master
  let others := ([0, 1, 2].map fun i => s!"{cfg.name}-nodes-{i}").filter (· != m1)
  let agreed ← waitForCondition s!"every replica's own map names {m1} as the master" 90 do
    let mut ok := true
    for p in others do
      ok := ok && (← lastMapMasterOf p) == some m1
    return ok
  if !agreed then
    let mut views : List (String × Option String) := []
    for p in others do
      views := views ++ [(p, ← lastMapMasterOf p)]
    -- a replica with no readable map line is not a map race: not observable, not retried
    if views.any (·.2.isNone) then
      return .error (unobservable s!"a replica's accepted map could not be read from its log: {views}")
    return .error (notSetUp s!"the replicas' own maps did not name {m1} as the master (the map was still changing): {views}")
  -- the set is the same just before the probes are sent (a pod that came back or another master in the
  -- meantime: produced again, nothing was sent yet)
  match ← followingSet with
  | some (m, mip, ps) =>
    if m != m1 || mip != m1ip || ps.length != peers1.length || !ps.all peers1.contains then
      return .error (notSetUp s!"the master or its replicas changed before any probe was sent ({m1} -> {m})")
  | none => return .error (notSetUp s!"the master or its replicas changed before any probe was sent (no following set)")
  -- 2. hold the pre forwards of the probe keys at the master, and send one probe through each replica
  if !(← setHold m1 true) then return .error (notSetUp s!"the hold file could not be created on {m1}")
  let stamp ← IO.monoMsNow
  let probes : List Probe := (peers1.take 2).zipIdx.map fun (ip, i) =>
    { key := s!"{holdPrefix}r{r}_{i}_{stamp}", value := s!"held-{r}-{i}-{stamp}", via := ip }
  for p in probes do
    if !(← probeStart p.via p.key p.value) then
      discard <| setHold m1 false
      return .error (notSetUp s!"probe {p.key} could not be sent")
  let held ← waitForCondition "the master holds the pre forward of every probe" 60 do
    let l ← flaredLog m1
    return probes.all fun p => containsSubstr l s!"is held before its role decision (key={p.key}"
  c.event s!"round {r}: master {m1} holds the probes={held}"
  if !held then
    discard <| setHold m1 false
    return .error (notSetUp s!"the seam did not hold the probes at {m1} (a forward marked pre never arrived)")
  -- 3. the retried switch; the hold is released when the old master's OWN map names another master
  let uid0 ← match ← kubectlGetJsonpath "pod" m1 ns "{.metadata.uid}" with
    | .ok o => pure o.trim | .error _ => pure ""
  let moved ← waitForCondition s!"the master moves away from {m1}" 300 do
    discard <| kubectl ["delete", "pod", m1, "-n", ns, "--wait=false"]
    match ← master with
    | some (p, _) => return p != m1
    | none => return false
  let seenSlave ← if !moved then pure false else
    waitForCondition s!"{m1}'s own map names another master" 60 (pollMs := 500) do
      -- what m1 decides by: the masters of the last map it accepted (its log line "node map accepted ...;
      -- masters: 0=<fqdn>/<state>"). A `node sync` to the flared port is not answered with a map
      -- (50631834013: m1 accepted a map naming nodes-2 at 14:00:57, the query never saw it)
      if (← masterInViewOf m1ip).any (· != m1) then return true
      let lines := ((← flaredLog m1).splitOn "\n").filter (containsSubstr · "node map accepted")
      match lines.getLast? with
      | some l =>
        match (l.splitOn "masters: 0=")[1]? with
        | some rest => return !(rest.startsWith s!"{m1}.") && !rest.startsWith "/"
        | none => return false
      | none => return false
  c.event s!"round {r}: master moved={moved}, {m1} sees another master={seenSlave}; the hold is released"
  let released ← setHold m1 false
  if !moved || !seenSlave || !released then
    return .error (notSetUp s!"the retried switch did not flip the roles under the hold (moved={moved}, old master sees it={seenSlave}, released={released})")
  -- 4. the probes' answers (the clients wait at most 100 s)
  let _ ← waitForCondition "every probe is answered" 100 (pollMs := 1000) do
    let mut done := true
    for p in probes do
      done := done && !(← probeAnswer p.key).isEmpty
    return done
  let mut answered : List Probe := []
  for p in probes do
    answered := answered ++ [{ p with answer := ← probeAnswer p.key }]
  -- the old master's pod is recreated by its StatefulSet after the handover
  let gone ← waitForCondition s!"{m1} is recreated" 300 do
    discard <| kubectl ["delete", "pod", m1, "-n", ns, "--wait=false"]
    match ← kubectlGetJsonpath "pod" m1 ns "{.metadata.uid}" with
    | .ok o => return o.trim != uid0
    | .error _ => return true
  discard <| waitClusterSettled cfg
  let some (m2, m2ip) ← masterWithin 120 | return .error (unobservable "no master after the switch (asked for 120 s)")
  if m2 == m1 || !gone then return .error (notSetUp s!"the master did not move away from {m1} (now {m2}, recreated={gone})")
  let reason := (← statsOf m2ip).bind (statOf · "rocksdb_source_epoch_reason")
  c.event s!"round {r}: new master {m2}, epoch reason {reason}; answers: {answered.map fun p => s!"{p.key} -> {p.answer}"}"
  if reason != some "continued" then
    return .error s!"the retried switch did not continue the history (epoch reason {reason}): the continuation this suite is about did not work"
  -- 5. where are the probes
  let all ← getPodIps s!"cluster={cfg.name}" ns
  if all.eraseDups.length != 3 then return .error (unobservable s!"expected three distinct pod IPs for the copies, got {all}")
  let mut copies : List (String × List (String × String)) := []
  for ip in all do
    let some cp ← c.ownCopy ip | return .error (unobservable s!"the copy at {ip} could not be read")
    copies := copies ++ [(ip, cp)]
  let mut stored := 0
  for p in answered do
    let holders := copies.filter fun (_, cp) => valueIn cp p.key == some p.value
    c.event s!"round {r}: probe {p.key} answered [{p.answer}], present on {holders.length} of {copies.length} copies"
    if p.answer == "STORED" then
      stored := stored + 1
      if holders.length != copies.length then
        let without := (copies.filter fun (_, cp) => valueIn cp p.key != some p.value).map (·.1)
        return .error s!"round {r}: the probe {p.key} was answered STORED but is not on every copy (missing at {without}; new master {m2ip}): an ACKed write only some nodes have is lost when they rebuild"
    else
      -- an error answer: the write is un-acknowledged; whatever the nodes hold, they must agree
      if holders.length != 0 && holders.length != copies.length then
        return .error s!"round {r}: the probe {p.key} was answered [{p.answer}] and the copies disagree about it ({holders.length} of {copies.length} have it)"
  return .ok stored

private def ackedOf (res : LoadResult) : List WriteRec :=
  (res.recs.filter (·.ack)).map (·.toWrite)

private def t10 : IO TestResult := do
  let c := ctx "t10-held-pre-flip"
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  let extHost := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"
  if !(← c.startLoad "t10" extHost 2 30) then return .fail (notSetUp "the write load did not start")
  IO.sleep 15000
  let mut storedTotal := 0
  for r in [1, 2, 3] do
    -- the forced abort needs a forward of the old master in flight while it is cut; a handover whose drain
    -- read 0 in flight completes instead (50635307837 round 1: "draining -> preparing after 0 ms"). That
    -- round proves nothing either way: settle and produce it again, at most three attempts per round
    let mut outcome : Except String Nat := .error (notSetUp "no attempt")
    for _ in [0:3] do
      let again := match outcome with
        | .error why => containsSubstr why "the forced abort was not produced" || containsSubstr why "no attempt"
            || containsSubstr why "did not name" || containsSubstr why "before any probe was sent"
        | .ok _ => false
      if again then
        if containsSubstr (match outcome with | .error w => w | .ok _ => "") "the forced abort was not produced" then
          c.event s!"round {r}: the forced abort was not produced (the drain was clean); the cluster settles and the round is tried again"
          discard <| waitClusterSettled cfg
          IO.sleep 15000
        else if containsSubstr (match outcome with | .error w => w | .ok _ => "") "did not name"
            || containsSubstr (match outcome with | .error w => w | .ok _ => "") "before any probe was sent" then
          -- the map was still changing BEFORE any probe was sent (nothing was written in this attempt);
          -- settle and produce the round again. A round whose probes were sent is never retried
          c.event s!"round {r}: not set up ({match outcome with | .error w => w | .ok _ => ""}); the cluster settles and the round is tried again"
          discard <| waitClusterSettled cfg
          IO.sleep 15000
        outcome ← round c r
    match outcome with
    | .error why =>
      discard <| c.stopLoad "t10" 2
      return .fail why
    | .ok n => storedTotal := storedTotal + n
  IO.sleep 20000
  let some res ← c.stopLoad "t10" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := ackedOf res
  -- every copy holds every ACKed write of the load
  let finalIps ← getPodIps s!"cluster={cfg.name}" ns
  if finalIps.eraseDups.length != 3 then return .fail (unobservable s!"expected three distinct pod IPs for the copies, got {finalIps}")
  for ip in finalIps do
    let some cp ← c.ownCopy ip | return .fail (unobservable s!"the copy at {ip} could not be read")
    let lost := missingAcks acked cp
    c.event s!"load: ACKed {acked.length}, missing at {ip}: {lost.length}"
    if !lost.isEmpty then
      return .fail s!"{lost.length} ACKed write(s) of the load are missing at {ip} (first: {(lost.head?.map (·.key)).getD "?"})"
  c.event s!"held probes answered STORED over the three rounds: {storedTotal}"
  if storedTotal == 0 then
    return .fail (notSetUp "no held write was answered STORED in any round: only refusals were seen, the path through STORED was not exercised")
  return .pass

def suite : TestSuite := {
  name := "wal-pre-forward-flip"
  setup := do
    cleanupCluster cfg
    deployCluster cfg
    discard <| waitClusterSettled cfg
  onFailure := do
    dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
  teardown := do
    cleanupCluster cfg
  tests := [
    { name := "T10: a client write held by the old master (marked pre, stopped before its role decision) until the roles flipped, three times over an abort-rollback-retry: an answered STORED is on every copy (the new master's and the recreated old master's), an error leaves the copies agreeing, no ACKed write of the load is missing, and the continuation worked", run := t10 }
  ]
}

end FlareOperator.E2E.Tests.WalPreForwardFlip

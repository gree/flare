/-
  E2E/Tests/WalPreGateMixed.lean — the planned handover of a master that is still the previous release
  (rc81) to a successor of this build (rc82) never promotes the successor while a client write the
  successor passed on to the old master may still be applied there (wal-standby-follow T9 in a mixed
  update; the V2 gate of the operator, `Handover.preForwardClear`).

  The first update from rc81 to rc82 replaces the slaves first and the master last, by a planned
  handover: the successor is rc82, the old master is rc81. An rc81 flared judges a client write passed on
  to it (a "pre" forward) by its sender's role in its OWN map: a forward that reaches it after the
  successor was promoted is taken for a replica's copy of the new master's change, answered STORED, and
  the new master never has it. The gate keeps the promote back until the successor's forwards to the old
  master are settled: nothing queued or held toward it (proxy_pre_in_flight[old master] = 0) and no attempt
  that ended unanswered, unless the old master's process is newer than that send. No time releases it.

  The seam (flared, FLARE_TEST_PRE_SEND_HOLD_FILE / FLARE_TEST_PRE_SEND_HOLD_PREFIX, inert unless both are
  set): while the file exists on the successor's node, a forward marked pre whose key starts with the prefix
  waits AFTER the check that its destination is the master and BEFORE its first byte is sent. The file is on
  the PVC (/data), so a pod the roll recreates keeps it. The probes (`set pghold_...`) are sent through every
  pod by name while the roll runs; the ones that arrive at an rc82 slave are held there.

  suite wal-pre-gate-mixed (G0..G2), the cluster created by the RELEASED operator and flared (rc81; the images
  pinned to rc81; the way to run them is that of prev-rollback):
    G0  the rc81 cluster stands with three copies, the hold file is on every node, the images are rc81.
    G1  the images are raised to this build under a write load (operator and flared; the OnDelete roll
        replaces the slaves, then the master by a planned handover) while probes are held at the rc82
        slaves. The handover to an rc82 successor must NOT promote while the probes are held: the
        operator aborts it on Th and rolls back (at least two aborts, over 30 s from the first sign that a
        probe is held: a hold longer than any fixed time does not open the gate), the master stays the rc81
        pod, there is no "-> promoting" in the operator's log, the held probes are in the successor's
        proxy_pre_in_flight. If the first handover promoted a successor that held nothing the suite reports
        that it did not set up (a race of the roll), if one that held a probe it FAILS.
    G2  the hold is released after a rollback: the held forwards go to the old master (the master again),
        which answers them (confirmed answers), and only after that a retry of the handover promotes. The roll
        finishes on rc82 images; every probe answered STORED is on every copy; no ACKed write of the load
        is missing from any copy (ACK loss 0).

  Start order (no race between the roll and the probes): the operator runs with FLARE_OPERATOR_ROLLING=off, the
  images are raised, the two slaves are replaced by hand, probes are sent until EVERY rc82 slave reports a
  held forward, and only then the roll is turned on (the planned handover of the master follows).

  suite wal-pre-gate-mixed-stop (G0, G1S; its own CI job): the same start, the hold kept over the third
  attempt: three aborts, promotes 0, the roll stops, CRITICAL + Event FlareHandoverPreUnconfirmed, the rc81 pod
  stays the master (same process, no new handover) for a further 90 s. G2 (release after a rollback) stays in
  wal-pre-gate-mixed.

  master-wait-msec = 90000 and net-read-timeout = 300: a held probe's client and its idle connection live
  through the hold (W = 20 s and the 30 s read timeout would end them first).

  A released image that cannot be pulled is `not set up`, never a pass. The kind pods cannot be run from a
  build pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.E2E.Tests.Rc81Rollback
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalPreGateMixed

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.E2E.Tests.Rc81Rollback
open FlareOperator.Kubectl

/-- Pinned, NOT `FLARE_E2E_PREV_TAG`: what this suite tests (an old master that judges a forwarded write by the
    sender's role) is rc81's; an rc82 master judges the mark and needs no gate. -/
private def rc81Flared : String := "ghcr.io/gree/flare-node-rocksdb:0.1.0-rc81"
private def rc81Operator : String := "ghcr.io/gree/flare-operator:0.1.0-rc81"

private def holdFile : String := "/data/pre-send-hold"
private def holdPrefix : String := "pghold_"

def cfg : ClusterConfig := {
  name := "pgmix"
  «namespace» := "flare-pre-gate-mixed"
  partitions := 1
  replicas := 3
  operatorName := "flare-operator"
  debugPod := "debug-pgmix"
  storageBackend := "rocksdb"
  usePvc := true
  drainSeconds := 20
  flaredMemoryLimit := "1Gi"
  flaredMemoryRequest := "512Mi"
  -- the roll is off until a probe is held at BOTH rc82 slaves (g1 raises the images, replaces the slaves by
  -- hand, checks the holds, then turns the roll on): no race between the roll and the probes
  operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on"), ("FLARE_OPERATOR_HANDOVER_WINDOW", "on"), ("FLARE_OPERATOR_ROLLING", "off")]
  flaredEnv := [("FLARE_TEST_PRE_SEND_HOLD_FILE", holdFile), ("FLARE_TEST_PRE_SEND_HOLD_PREFIX", holdPrefix)]
  extraFlaredConf := followConf ++ "\nmaster-wait-msec = 90000\nnet-read-timeout = 300"
  reserveInCr := true
  crRocksdbExtra := followCr
  nodeGuard := true
  flaredImageOverride := some rc81Flared
  operatorImageOverride := some rc81Operator
}

private def ns : String := cfg.«namespace»
private def debugPod : String := cfg.debugPod
private def port : Nat := cfg.flarePort
private def ctx (test : String) : Ctx := { cfg := cfg, suite := "wal-pre-gate-mixed", test := test }
private def extHost : String := s!"{cfg.name}-nodes-external.{ns}.svc.cluster.local"
-- the pod's own name in the StatefulSet's headless Service (50641744486 / 50644048323 sent every probe to
-- "{cfg.name}-{i}.{ns}...", a name nothing answers: no probe ever reached a pod, so none was held)
private def podHost (i : Nat) : String := s!"{cfg.name}-nodes-{i}.{cfg.name}-nodes.{ns}.svc.cluster.local"

/-- Why the released images cannot be used (set by the setup). -/
initialize pgMissing : IO.Ref (Option String) ← IO.mkRef none
/-- The probes sent so far: (key, value, pod index it was sent through). -/
initialize pgProbes : IO.Ref (List (String × String × Nat)) ← IO.mkRef []
initialize pgAcked : IO.Ref (List WriteRec) ← IO.mkRef []
/-- G1 left the roll mid-way with the hold on and `held` true; G2 continues from there. -/
initialize pgHeldFrom : IO.Ref (Option (String × Nat)) ← IO.mkRef none

private def setup : IO Unit := do
  pgMissing.set none
  pgProbes.set []
  pgAcked.set []
  pgHeldFrom.set none
  cleanupCluster cfg
  try
    deployCluster cfg
    discard <| waitClusterSettled cfg 300
  catch e =>
    match ← pullFailure ns with
    | some why => pgMissing.set (some s!"the released images ({rc81Flared}, {rc81Operator}) cannot be pulled ({why})")
    | none => throw e
  if (← pgMissing.get).isNone then
    if let some why ← pullFailure ns then
      pgMissing.set (some s!"the released images cannot be pulled ({why})")

private def notThere : IO (Option TestResult) := do
  match ← pgMissing.get with
  | some why => return some (.fail (notSetUp why))
  | none => return none

private def operatorLog : IO String :=
  kubectlLogsLabel s!"app={cfg.operatorName}" ns 30000

private def occurrences (hay needle : String) : Nat := (hay.splitOn needle).length - 1

private def flaredLog (pod : String) : IO String := do
  match ← kubectl ["logs", pod, "-n", ns, "-c", "flared", "--tail=50000"] with
  | .ok o => return o
  | .error _ => return ""

private def setHold (pod : String) (on : Bool) : IO Bool := do
  let cmd := if on then s!"touch {holdFile}" else s!"rm -f {holdFile}"
  match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", cmd] with
  | .ok _ => return true
  | .error _ => return false

private def probeStart (host key value : String) : IO Bool := do
  let len := value.length
  let script := s!"(printf 'set {key} 0 0 {len}\\r\\n{value}\\r\\n'; sleep 150) | nc {host} {port} 2>/dev/null | head -1 | tr -d '\\r' > /tmp/{key}.out"
  match ← execInDebugPod debugPod ns s!"rm -f /tmp/{key}.out; nohup sh -c '{script.replace "'" "'\\''"}' >/dev/null 2>&1 &" with
  | .ok _ => return true
  | .error _ => return false

private def probeAnswer (key : String) : IO String := do
  match ← execInDebugPod debugPod ns s!"cat /tmp/{key}.out 2>/dev/null; true" with
  | .ok o => return o.trim
  | .error _ => return ""

private def valueIn (copy : List (String × String)) (key : String) : Option String :=
  (copy.find? (·.1 == key)).map (·.2)

private def statNatOf (c : Ctx) (ip key : String) : IO (Option Nat) := do
  return (← c.stats ip).bind fun st => (statOf st key).bind (·.toNat?)

/-- The slaves on this build's image that are Ready, as (pod name, ip, index). -/
private def newSlaves (obs : List PodObs) : List PodObs :=
  obs.filter fun o => o.ready && o.role == "slave" && !isOld o.image && !o.ip.isEmpty

private def podIndex (name : String) : Nat :=
  ((name.splitOn "-").getLast?.bind (·.toNat?)).getD 0

private def g0 : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx "g0-rc81-cluster"
  for pod in (← c.pods).getD [] do
    let img ← podImageOf ns pod.name
    if img != rc81Flared then return .fail (notSetUp s!"{pod.name} runs {img}, expected {rc81Flared}")
    if !(← setHold pod.name true) then return .fail (notSetUp s!"the hold file could not be created on {pod.name}")
  let opImg := ((← kubectlGetJsonpath "deployment" cfg.operatorName ns "{.spec.template.spec.containers[?(@.name==\"flare-operator\")].image}").toOption.getD "").trim
  if opImg != rc81Operator then return .fail (notSetUp s!"the operator runs '{opImg}', expected {rc81Operator}")
  let some (mPod, mIp) ← masterIp c | return .fail (notSetUp "no master")
  let n := 100
  let stored ← writeKeys debugPod ns mIp port "pre" n
  if stored < n then return .fail (notSetUp s!"only {stored}/{n} fixed keys stored on rc81")
  let ok ← waitForCondition "rc81 copies equal" 120 do
    let obs ← observe c
    let ms := obs.filter fun o => o.role == "master"
    return obs.length == 3 && (match ms.head? with
      | some m => m.items == some n && obs.all (·.items == m.items)
      | none => false)
  if !ok then return .fail s!"the rc81 copies do not hold {n} items ({(← observe c).map obsLine})"
  c.event s!"rc81 baseline: master {mPod}, {n} keys on 3 copies, the hold file on every node"
  return .pass

/-- Replace the old slave `name` by hand (rolling is off): the StatefulSet recreates it on this build's image;
    waits until it is Ready as a slave on that image. -/
private def replaceSlave (c : Ctx) (name : String) : IO Bool := do
  -- the delete goes through the operator's node guard webhook (failurePolicy Fail): right after the operator's
  -- own roll its Service can point at no ready endpoint, and a refused delete leaves the old pod in place
  -- (815fb2b2 50715923747: the result was discarded and pgmix-nodes-1 stayed the original rc81 pod until the
  -- wait timed out; a refusal by the unreachable webhook is the likely cause, its message was not kept).
  -- A webhook-call failure is retried until an absolute 120 s deadline; any other refusal is reported
  let uid0 ← podUidOf ns name
  if uid0.isEmpty then
    c.event s!"the UID of {name} could not be read before its delete; not deleted"
    return false
  let deadline := (← IO.monoMsNow) + 120000
  let mut deleted := false
  while !deleted && (← IO.monoMsNow) < deadline do
    -- never delete a pod that was already replaced (an earlier delete may have gone through)
    let cur ← podUidOf ns name
    if cur.isEmpty then
      -- not readable (or the pod is between objects): read again, never delete blind
      IO.sleep 2000
    else if cur != uid0 then
      deleted := true
    else
      match ← kubectl ["delete", "pod", name, "-n", ns, "--wait=false"] with
      | .ok _ => deleted := true
      | .error e =>
        -- retryable: the webhook not reachable, or the node guard holding until the operator is ready
        -- (6c227d05 50738223025: "the operator has not finished reading the cluster yet" right after its roll)
        if containsSubstr e "failed calling webhook" || containsSubstr e "has not finished reading the cluster"
            || containsSubstr e "does not hold the lease" then
          c.event s!"the delete of {name} was refused for now (webhook unreachable or operator not ready); retrying in 5 s: {e.take 300}"
          IO.sleep 5000
        else
          c.event s!"the delete of {name} was refused: {e.take 600}"
          return false
  if !deleted then
    c.event s!"the delete of {name} was refused by an unreachable webhook for 120 s"
    return false
  waitForCondition s!"{name} is back as a Ready slave on this build" 300 (pollMs := 3000) do
    let cur ← podUidOf ns name
    if cur.isEmpty || cur == uid0 then return false
    let obs ← observe c
    return obs.length == cfg.replicas && obs.all (·.ready)
      && (obs.find? fun o => o.name == name).any fun o => o.role == "slave" && !isOld o.image && !o.ip.isEmpty

/-- G1 (`stop` false): the hold lasts over two aborts. `stop` true: it lasts over the third attempt too — the
    attempts are used up with the pre-forward gate never clear: nothing is promoted, rolling stops, the old
    master stays the master, CRITICAL + FlareHandoverPreUnconfirmed. -/
private def g1Impl (stop : Bool) : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx (if stop then "g1s-three-aborts-stop" else "g1-gate-holds-while-a-forward-is-held")
  match ← c.ensureLoadWriter with
  | .error e => return .fail (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad "g1" extHost 2 40) then return .fail (notSetUp "the write load did not start")
  IO.sleep 10000
  if let some why ← setImages c newOperator newFlared then
    discard <| c.stopLoad "g1" 2
    return .fail why
  c.event "operator and flared image raised to this build with the roll OFF: the slaves are replaced by hand, probes are held at both rc82 slaves, only then the roll (the planned handover of the master) is turned on"
  let some (oldMaster, _) ← masterIp c | return .fail (notSetUp "no master")
  let oldUid ← podUidOf ns oldMaster
  let t0 ← IO.monoMsNow
  let mut probes : List (String × String × Nat) := []
  let mut firstHeld : Option Nat := none
  let mut seq := 0
  for o in (← observe c).filter fun o => o.role == "slave" && isOld o.image do
    if !(← replaceSlave c o.name) then
      discard <| c.stopLoad "g1" 2
      return .fail (notSetUp s!"{o.name} did not come back as a Ready slave on this build")
  -- a probe held at EVERY rc82 slave before the roll is allowed to start
  let mut heldAll := false
  let tStage ← IO.monoMsNow
  while !heldAll && ((← IO.monoMsNow) - tStage) < 240000 do
    for i in [0:cfg.replicas] do
      seq := seq + 1
      let key := s!"{holdPrefix}g1_{i}_{seq}"
      let value := s!"held-{i}-{seq}"
      if ← probeStart (podHost i) key value then probes := probes ++ [(key, value, i)]
    IO.sleep 3000
    let slaves := newSlaves (← observe c)
    let mut n := 0
    for o in slaves do
      if containsSubstr (← flaredLog o.name) "TEST SEAM: a pre forward is held before it is sent" then n := n + 1
    heldAll := slaves.length ≥ 2 && n == slaves.length
  if !heldAll then
    pgProbes.set probes
    discard <| c.stopLoad "g1" 2
    return .fail (notSetUp "no probe was held at both rc82 slaves before the roll (the roll was not started)")
  firstHeld := some (← IO.monoMsNow)
  c.event "a probe is held at every rc82 slave: the roll is turned on"
  discard <| kubectl ["set", "env", s!"deployment/{cfg.operatorName}", "-n", ns, "FLARE_OPERATOR_ROLLING=on"]
  if !(← kubectlRolloutStatus s!"deployment/{cfg.operatorName}" ns 300) then
    pgProbes.set probes
    discard <| c.stopLoad "g1" 2
    return .fail (notSetUp "the operator did not roll after the roll was turned on")
  let mut injected := 0
  let mut pending : Option String := none
  let mut stopProbing := false
  let mut verdict : Option TestResult := none
  let mut ready := false
  while verdict.isNone && !ready && ((← IO.monoMsNow) - t0) < 1500000 do
    let obs ← observe c
    let opLog ← operatorLog
    let demotes := occurrences opLog "requested -> demoting"
    let aborts := occurrences opLog "draining -> aborted"
    let promotes := occurrences opLog "-> promoting"
    c.art "timeline.txt" s!"{← utcNow} POLL demotes={demotes} aborts={aborts} promotes={promotes} {obs.map obsLine}"
    if demotes > 0 then stopProbing := true
    -- probes through every pod by name: the ones that reach an rc82 slave are held there, an rc81 pod just
    -- passes them on (or applies them): nothing to track
    if !stopProbing then
      for i in [0:cfg.replicas] do
        seq := seq + 1
        let key := s!"{holdPrefix}g1_{i}_{seq}"
        let value := s!"held-{i}-{seq}"
        if ← probeStart (podHost i) key value then probes := probes ++ [(key, value, i)]
    -- the seam holds a probe at an rc82 slave: its log says so
    if firstHeld.isNone then
      for o in newSlaves obs do
        if containsSubstr (← flaredLog o.name) "TEST SEAM: a pre forward is held before it is sent" then
          if firstHeld.isNone then
            firstHeld := some (← IO.monoMsNow)
            c.event s!"{o.name} (rc82) holds a pre forward before its send"
    -- the master moved before the gate had a reason to hold: what was promoted?
    if promotes > 0 && demotes > 0 then
      let m := obs.find? fun o => o.role == "master" && o.state == "active"
      let mName := (m.map (·.name)).getD "?"
      let heldThere := containsSubstr (← flaredLog mName) "TEST SEAM: a pre forward is held before it is sent"
      if heldThere then
        verdict := some (.fail s!"the handover was promoted ({promotes} promote line(s)) although {mName} held a client write toward the old master {oldMaster}: the gate did not hold V2 back")
      else
        verdict := some (.fail (notSetUp s!"the first handover promoted {mName}, which held no probe (a race of the roll: the probes were not yet held at the successor); aborts so far {aborts}"))
    -- both slaves on this build, the old master still rc81: the planned handover (the roll does it itself;
    -- a graceful delete of the master starts it if the roll has not)
    else if verdict.isNone then
      let m := obs.find? fun o => o.role == "master" && o.state == "active"
      if let some mo := m then
        let slavesNew := (newSlaves obs).length
        if isOld mo.image && slavesNew ≥ 2 && firstHeld.isSome && obs.all (·.ready) && injected < 1 && demotes == 0 then
          injected := injected + 1
          c.event s!"both slaves on this build and a probe is held: the master {mo.name} is deleted gracefully (the node guard starts the handover)"
          discard <| kubectl ["delete", "pod", mo.name, "-n", ns, "--wait=false"]
          pending := some mo.name
        else if pending.isSome && demotes > 0 then
          pending := none
        -- the evidence: two aborts, more than 30 s after a probe was first seen held, no promote
        if let some th := firstHeld then
          let elapsed := (← IO.monoMsNow) - th
          if stop then
            if aborts ≥ 3 && promotes == 0 then ready := true
          else if aborts ≥ 2 && elapsed > 30000 && promotes == 0 then
            ready := true
          else if aborts ≥ 3 then
            verdict := some (.fail (notSetUp "the handover was aborted three times (the attempts are used up) before the hold could be released: the release case cannot be shown"))
    if verdict.isNone && !ready then IO.sleep 2000
  pgProbes.set probes
  if let some v := verdict then
    discard <| c.stopLoad "g1" 2
    return v
  if !ready then
    discard <| c.stopLoad "g1" 2
    return .fail (notSetUp "no held probe at an rc82 slave and two aborted handovers were seen within 25 min")
  -- the evidence at the moment of the verdict
  let obs ← observe c
  let some mo := obs.find? fun o => o.role == "master" && o.state == "active"
    | return .fail (unobservable "no master after the aborts")
  if mo.name != oldMaster || !isOld mo.image then
    return .fail s!"the master is {mo.name} ({mo.image}) after two aborted handovers, expected the rc81 pod {oldMaster}"
  let mut heldCount := 0
  for o in newSlaves obs do
    let inFlight := (← statNatOf c o.ip "proxy_pre_in_flight").getD 0
    c.event s!"{o.name}: proxy_pre_in_flight {inFlight}"
    heldCount := heldCount + inFlight
  if heldCount == 0 then
    return .fail (notSetUp "no rc82 slave reports a queued pre forward (proxy_pre_in_flight 0) at the end of the hold")
  let opLog ← operatorLog
  c.event s!"the gate held V2 back: aborts {occurrences opLog "draining -> aborted"}, promotes {occurrences opLog "-> promoting"}, pre-forward pending lines {occurrences opLog "proxy_pre_in_flight[old master]"}"
  if !stop then
    pgHeldFrom.set (some (oldMaster, occurrences opLog "-> promoting"))
    -- the load goes on into G2
    return .pass
  -- three attempts used up with the hold on: the entry is a pre-gate hold. CRITICAL + Event, nothing promoted,
  -- rolling stopped (no new handover, the old master pod is neither deleted nor replaced), it stays the master
  let demotes3 := occurrences opLog "requested -> demoting"
  let seen ← waitForCondition "the CRITICAL line and the FlareHandoverPreUnconfirmed Event" 120 (pollMs := 3000) do
    let evs := (← kubectl ["get", "events", "-n", ns]).toOption.getD ""
    return containsSubstr evs "FlareHandoverPreUnconfirmed" && containsSubstr (← operatorLog) "CRITICAL: p0: the handover of"
  if !seen then
    discard <| c.stopLoad "g1" 2
    return .fail s!"after the third aborted attempt with the hold on there is no FlareHandoverPreUnconfirmed Event and CRITICAL line (aborts {occurrences opLog "draining -> aborted"})"
  -- a quiet minute and a half: rolling does not start another handover, nothing is promoted, the old master pod stays
  IO.sleep 90000
  let opLog2 ← operatorLog
  let obs2 ← observe c
  discard <| c.stopLoad "g1" 2
  let some m2 := obs2.find? fun o => o.role == "master" && o.state == "active"
    | return .fail (unobservable "no master after the pre-gate hold")
  if occurrences opLog2 "-> promoting" > 0 then
    return .fail "a handover was promoted although the pre-forward gate was never clear"
  if m2.name != oldMaster || !isOld m2.image || (← podUidOf ns oldMaster) != oldUid then
    return .fail s!"the old master {oldMaster} is not the same rc81 master process after the hold ({m2.name}, {m2.image}): a promotion path took it"
  if occurrences opLog2 "requested -> demoting" > demotes3 then
    return .fail "rolling started another handover after the attempts were used up with the gate not clear"
  c.event s!"pre-gate hold: {oldMaster} stays the master (same pod), promotes 0, no new handover, Event FlareHandoverPreUnconfirmed + CRITICAL"
  return .pass

private def g1 : IO TestResult := g1Impl false
private def g1s : IO TestResult := g1Impl true

private def g2 : IO TestResult := do
  if let some r ← notThere then return r
  let c := ctx "g2-release-then-promote"
  let some (oldMaster, promotes0) ← pgHeldFrom.get | return .fail (notSetUp "G1 did not leave the hold in place")
  let probes ← pgProbes.get
  -- the rollback of the last abort has to be in place (the old master is the master again) before the
  -- held forwards go to it
  let back ← waitForCondition s!"{oldMaster} is the master again" 60 (pollMs := 1000) do
    match ← masterIp c with
    | some (p, _) => return p == oldMaster
    | none => return false
  if !back then
    discard <| c.stopLoad "g1" 2
    return .fail (notSetUp s!"{oldMaster} is not the master in the operator's map to release the hold to")
  c.event s!"the hold is released on every node ({oldMaster} is the master)"
  for pod in (← c.pods).getD [] do
    discard <| setHold pod.name false
  let releaseAt ← IO.monoMsNow
  -- the held forwards are sent to the old master and answered; only a retry of the handover after that may promote
  let promoted ← waitForCondition "a retry of the handover promotes an rc82 successor after the release" 600 (pollMs := 2000) do
    match ← masterIp c with
    | some (p, _) => return p != oldMaster
    | none => return false
  let opLog ← operatorLog
  if !promoted then
    discard <| c.stopLoad "g1" 2
    return .fail s!"after the release no handover promoted a successor within 10 min (aborts {occurrences opLog "draining -> aborted"}, promotes {occurrences opLog "-> promoting"})"
  if occurrences opLog "-> promoting" <= promotes0 then
    return .fail (unobservable "the master moved but the operator log shows no promote after the release")
  let sinceRelease := ((← IO.monoMsNow) - releaseAt) / 1000
  c.event s!"promoted {sinceRelease} s after the release"
  -- the answers of the held probes (the clients wait up to 150 s): STORED where the old master answered
  let _ ← waitForCondition "every probe is answered" 150 (pollMs := 2000) do
    let mut done := true
    for (k, _, _) in probes do
      done := done && !(← probeAnswer k).isEmpty
    return done
  discard <| waitClusterSettled cfg 600
  -- the roll goes on to the end on this build
  let rolledOk ← waitForCondition "every pod is on this build's image" 900 (pollMs := 5000) do
    let obs ← observe c
    return obs.length == cfg.replicas * cfg.partitions && obs.all fun o => o.ready && !isOld o.image
  IO.sleep 15000
  let some res ← c.stopLoad "g1" 2 | return .fail (unobservable "the load's log could not be read")
  let acked := WalStandbyDial.ackedOf res
  pgAcked.set acked
  c.event s!"load: ACKed {acked.length}"
  if acked.length < 400 then return .fail (notSetUp s!"only {acked.length} ACKed writes")
  if !rolledOk then return .fail (notSetUp s!"the roll did not finish on this build's images ({(← observe c).map obsLine})")
  -- every probe answered STORED is on every copy of every node; the others: the copies agree on them
  let obs ← observe c
  let mut stored := 0
  let mut copies : List (String × List (String × String)) := []
  for o in obs do
    let some cp ← c.ownCopy o.ip | return .fail (unobservable s!"the copy at {o.name} could not be read")
    copies := copies ++ [(o.name, cp)]
  for (k, v, _) in probes do
    let ans ← probeAnswer k
    let holders := copies.filter fun (_, cp) => valueIn cp k == some v
    if ans == "STORED" then
      stored := stored + 1
      if holders.length != copies.length then
        let without := (copies.filter fun (_, cp) => valueIn cp k != some v).map (·.1)
        return .fail s!"the probe {k} was answered STORED but is missing at {without}: an ACKed write the new master does not have"
    else if holders.length != 0 && holders.length != copies.length then
      return .fail s!"the probe {k} was answered [{ans}] and the copies disagree about it ({holders.length} of {copies.length} have it)"
  c.event s!"probes: {probes.length} sent, {stored} answered STORED, all of those on {copies.length} copies"
  if stored == 0 then
    return .fail (notSetUp "no held probe was answered STORED: the release (a confirmed answer, then the promote) was not exercised")
  if let some why ← finalCompare c "G2 end" (cfg.replicas * cfg.partitions) acked then return .fail why
  return .pass

/-- The 3-attempts stop case, a separate suite (its own CI job): G0 then G1S. -/
def stopSuite : TestSuite := {
  name := "wal-pre-gate-mixed-stop"
  setup := setup
  onFailure := do
    dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
  teardown := cleanupCluster cfg
  tests := [
    { name := "G0: the cluster made by the released operator and flared (rc81) holds three equal copies, the hold file is on every node", run := g0 },
    { name := "G1S: the first update under write load with client writes held at both rc82 slaves (the roll starts only after that): three aborted handovers, promotes 0, the roll stops, the Event FlareHandoverPreUnconfirmed and the CRITICAL line, the rc81 pod stays the master (same process) for a further minute and a half", run := g1s }
  ]
}

def suite : TestSuite := {
  name := "wal-pre-gate-mixed"
  setup := setup
  onFailure := do
    dumpClusterDiagnostics ns s!"app={cfg.operatorName}"
  teardown := cleanupCluster cfg
  tests := [
    { name := "G0: the cluster made by the released operator and flared (rc81) holds three equal copies, the hold file is on every node", run := g0 },
    { name := "G1: the first update (rc81 -> this build) under write load with client writes held at the rc82 slaves before they are sent to the rc81 master: the handover to an rc82 successor is aborted and rolled back at least twice over more than 30 s, never promoted; the master stays the rc81 pod; the held forwards are in proxy_pre_in_flight", run := g1 },
    { name := "G2: the hold released after a rollback: the held writes are answered by the old master, only then a retry of the handover promotes; the roll ends on this build, every held write answered STORED is on every copy, no ACKed write of the load is missing, the copies are equal", run := g2 }
  ]
}

end FlareOperator.E2E.Tests.WalPreGateMixed

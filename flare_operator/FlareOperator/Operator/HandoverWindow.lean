/-
  Operator/HandoverWindow.lean - the 100 ms handover window: pre-window steps, the window's sequence,
  re-arm, re-handover and takeover
  (split out of Handovers.lean; the code is unchanged).
-/
import FlareOperator.Operator.HandoverSupport

namespace FlareOperator

open FlareOperator.K8s
open FlareOperator.K8s.Bridge
open FlareOperator.Flare
open FlareOperator.Reconciler
open FlareOperator.Kubectl
open FlareOperator.Server
open FlareOperator.Metrics.Prometheus
open FlareOperator.Metrics.HttpServer
open FlareOperator.Health.HealthCheck

-- ═══════════════════════════════════════════════════════════════════════
-- THE 100 MS WINDOW (docs/design-handover-window-100ms.md, revision 3; the
-- node side: docs/handover-window-flared.md). Off unless
-- FLARE_OPERATOR_HANDOVER_WINDOW=on (and the history continuation is on):
-- then a handover whose participants all speak the window's lines runs
--   pre-window  : lease, leader generation (CAS of the ledger), the ConfigMap
--                 fence, `fence_install` barrier, `open` on the successor and
--                 the replicas, the old master's identity and counters
--   window      : V1 → fence_report → re-validation → seal (successor, then
--                 the replicas in parallel) → V2
--   after       : the ordinary promoting steps
-- and every other handover (a participant without the operations) keeps the
-- legacy sequence. The pure decisions are StateMachine/HandoverWindowProto.lean.
-- ═══════════════════════════════════════════════════════════════════════

/-- This process's leader generation (0 = none won yet). -/
initialize windowGenRef : IO.Ref Nat ← IO.mkRef 0
/-- (wall ms, mono ms) taken together before the window: flared's wall-clock
    deadlines are computed from it without a `date` call inside the window. -/
initialize windowAnchorRef : IO.Ref (Nat × Nat) ← IO.mkRef (0, 0)
/-- partition → (first ms the successor was silent, last alert ms) -/
initialize windowSilentRef : IO.Ref (List (Nat × (Nat × Nat))) ← IO.mkRef []

/-- how long an `open` record lives before flared drops it by itself (design
    §3.3: shorter than the handover's own deadline: a stale open must not
    block the partition's next handover for long) -/
def windowOpenTtlMs : Nat := 30000

/-- TEST SEAM (FLARE_TEST_WINDOW_PAUSE_DIR, unset in production): the E2E's
    stand-in for a stopped leader. When `<dir>/pause-<name>` exists the drive
    writes `<dir>/reached-<name>` and waits (≤ 120 s) for the pause file to
    disappear; the test starts the next leader meanwhile (S-F0..S-F5). -/
def windowSeam (name : String) : IO Unit := do
  match ← IO.getEnv "FLARE_TEST_WINDOW_PAUSE_DIR" with
  | none => pure ()
  | some dir =>
    let pause : System.FilePath := s!"{dir}/pause-{name}"
    if ← pause.pathExists then
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: paused at {name}"
      try IO.FS.writeFile s!"{dir}/reached-{name}" "1" catch _ => pure ()
      let t0 ← IO.monoMsNow
      while (← pause.pathExists) && (← IO.monoMsNow) < t0 + 120000 do
        IO.sleep 20
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: resumed from {name}"

/-- TEST SEAM (FLARE_TEST_WINDOW_PAUSE_DIR, unset in production): while
    `<dir>/fail-<name>` exists the named step of the leader's own window fails
    as a real failure would (`seal`: the successor is not sealed;
    `promotion`: the promotion gates refuse V2) — the leader's own in-window
    rollback (S-F6). -/
def windowFailSeam (name : String) : IO Bool := do
  match ← IO.getEnv "FLARE_TEST_WINDOW_PAUSE_DIR" with
  | none => pure false
  | some dir =>
    let f : System.FilePath := s!"{dir}/fail-{name}"
    let on ← f.pathExists
    if on then
      -- one shot: the re-handover's fresh window must not fail the same way
      try IO.FS.removeFile f catch _ => pure ()
      IO.eprintln s!"[flare-operator] WINDOW TEST SEAM: {name} fails (fail-{name}, once)"
    pure on

/-- Set when the ledger object did not keep a generation this process won
    (the field is pruned, or the object is not writable that way): the window
    is not used any more in this process — every handover takes the legacy
    sequence at once (an ordered handover, never a failover). A restart
    (a fixed CRD) tries again. -/
initialize windowLedgerBrokenRef : IO.Ref (Option String) ← IO.mkRef none

/-- The leader generation: this process's, or a new one won by a CAS of the
    ledger object (`status.handoverFence`). A lost CAS is re-read and retried
    with the bounded back-off of `WindowProto.genRetry`; none = not won this
    tick (nothing was sent; the handover stays as it was). -/
def windowEnsureGen (crName ns identity : String) : IO (Option Nat) := do
  let g ← windowGenRef.get
  if g > 0 then return some g
  let mut attempt := 0
  for _ in [0:WindowProto.genAttemptsMax] do
    match ← Bridge.readFenceGen crName ns with
    | .error e =>
      IO.eprintln s!"[flare-operator] WINDOW: the generation could not be read ({e})"
      return none
    | .ok (cur, rv) =>
      let want := WindowProto.nextGen cur
      match ← Bridge.casFenceGen crName ns rv want identity with
      | .ok true =>
        -- read back what the CAS wrote: a generation the stored object does
        -- not carry cannot fence a single ledger write
        match ← Bridge.readFenceGen crName ns with
        | .error e =>
          IO.eprintln s!"[flare-operator] WINDOW: the generation written could not be read back ({e}); left for the next tick"
          return none
        | .ok (back, _) =>
          match WindowProto.readbackOf want back with
          | .persisted =>
            windowGenRef.set want
            IO.eprintln s!"[flare-operator] WINDOW: leader generation {want} won (attempt {attempt + 1}, previous {cur})"
            return some want
          | .lost back =>
            IO.eprintln s!"[flare-operator] WINDOW: generation {want} was overtaken (stored {back}); left for the next tick"
            return none
          | .notPersisted back =>
            let why := s!"generation {want} was written but reads back {back}: status.handoverFence is not kept by the FlareCluster CRD (pruned?)"
            windowLedgerBrokenRef.set (some why)
            IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: {why}; the window is NOT used by this process, handovers take the legacy sequence"
            return none
      | .ok false =>
        match WindowProto.genRetry identity attempt cur with
        | some (_, delay) =>
          IO.eprintln s!"[flare-operator] WINDOW: generation CAS lost (stored {cur}); retry {attempt + 2} in {delay} ms"
          attempt := attempt + 1
          IO.sleep delay.toUInt32
        | none =>
          IO.eprintln s!"[flare-operator] WINDOW: generation CAS lost {attempt + 1} times; left for the next tick"
          return none
      | .error e =>
        IO.eprintln s!"[flare-operator] WINDOW: generation CAS outcome unknown ({e}); re-read next tick"
        return none
  return none

/-- This leader was superseded (a participant, the ledger or the ConfigMap
    carries a larger generation): the process forgets its generation and
    stops window work; the next window handover wins a new one only if the
    lease still holds. -/
def windowSuperseded (why : String) : IO Unit := do
  windowGenRef.set 0
  Bridge.configMapFenceGenRef.set 0
  IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: this leader was superseded ({why}); no further window operation is sent under its generation"

/-- `fence_install g` on `keys` (parallel); the barrier's verdict. -/
def windowInstall (ns : String) (g : Nat) (required keys : List String) :
    IO (WindowProto.Barrier × List (String × WindowProto.Install)) := do
  let rs ← parMap keys fun k => do
    pure (k, WindowProto.installOf (← podCmdOf k ns (WindowProto.fenceInstallCmd g)))
  pure (WindowProto.barrierDecision required rs, rs)

/-- One attempt of the register-time install: the ledger's current generation
    on the node `key` (`fence_install`). -/
def registerInstallOnce (crName ns key : String) : IO WindowProto.RegisterInstall := do
  match ← Bridge.readFenceGen crName ns with
  | .error e =>
    IO.eprintln s!"[flare-operator] WINDOW: register-time install on {key}: the generation could not be read ({e.take 120})"
    return .retry
  | .ok (g, _) =>
    if g == 0 then return .skip
    let reply ← podCmdOf key ns (WindowProto.fenceInstallCmd g)
    let r := WindowProto.registerInstallStep g reply
    if r == .done then
      IO.eprintln s!"[flare-operator] WINDOW: generation {g} installed on the registering node {key}"
    return r

/-- A node that registers (`node add`) holds the ledger's current generation
    before it takes part: a node recreated on an empty volume starts at 0 and
    would otherwise accept an old leader's `fence_install`. The first attempt
    is waited for (at most `waitMs`, then the registration is answered); the
    node may still be starting, so the attempts go on in the background
    (every 2 s, at most 90 s). -/
def registerInstall (crName ns key : String) (waitMs : Nat := 5000) : IO Unit := do
  let t ← IO.asTask (prio := .dedicated) do
    for i in [0:45] do
      match ← registerInstallOnce crName ns key with
      | .retry => IO.sleep 2000
      | _ => return
      if i + 1 == 45 then
        IO.eprintln s!"[flare-operator] WINDOW: the current generation could not be installed on {key} (no answer in 90 s)"
  let t0 ← IO.monoMsNow
  while !(← IO.hasFinished t) && (← IO.monoMsNow) < t0 + waitMs do
    IO.sleep 20

/-- The result of the pre-window steps. -/
inductive WindowPre where
  /-- all steps done: the entry carries the generation, hid, E', the opened replicas -/
  | ready (e : Handover.Entry)
  /-- a participant does not speak the window (or an identity is unreadable): the legacy sequence -/
  | legacy (why : String)
  /-- not now (a read, the lease, the CAS or an answer is missing): asked again next tick -/
  | wait (why : String)
  /-- superseded: stop -/
  | stopped

/-- `discard` on `keys` under `g` (parallel): the successor's answer first
    decides whether V1' may go (`WindowProto.mayRollBackMap`), the others are
    best effort. Returns the successor's result. -/
def windowDiscard (ns : String) (e : Handover.Entry) (g : Nat) (others : List String) : IO WindowProto.Res := do
  let line := WindowProto.discardLine g e.hid
  let rs ← parMap (e.successor :: others.eraseDups.filter (· != e.successor)) fun k => do
    pure (k, ← podCmdOf k ns line)
  for (k, r) in rs do
    IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: discard on {k}: {((r.bind HandoverDrive.historyResult)).getD "unreadable"}"
  match rs.lookup e.successor with
  | some r => pure (WindowProto.classify r)
  | none => pure .unreadable

/-- The alert of a successor that does not answer (design open item iii):
    CRITICAL line + Event once it has been silent for `successorSilentAlertMs`,
    repeated every `successorAlertRepeatMs`. `answered` clears it. -/
def windowSuccessorSilence (crName ns : String) (partition : Nat) (answered : Bool) (why : String) : IO Unit := do
  let now ← IO.monoMsNow
  let cur ← windowSilentRef.get
  if answered then
    windowSilentRef.set (cur.filter (·.1 != partition))
  else
    let (since, last) := (cur.lookup partition).getD (now, 0)
    if WindowProto.successorAlertDue (now - since) last now then
      IO.eprintln s!"[flare-operator] CRITICAL: WINDOW p{partition}: the successor has not answered for {now - since} ms ({why}); the old master is fenced and V1' is NOT sent until the successor's discard is confirmed — the partition has no master"
      Bridge.emitEvent crName ns "FlareHandoverSuccessorUnreachable" s!"p{partition}: the successor does not answer for {now - since} ms; the master-absent window is open ({why})" true
      windowSilentRef.set ((partition, (since, now)) :: cur.filter (·.1 != partition))
    else if (cur.lookup partition).isNone then
      windowSilentRef.set ((partition, (since, last)) :: cur)

/-- THE OPEN of a window (successor, then the replicas in parallel) under the
    generation `g`, whose `fence_install` barrier has passed: a fresh handover
    id from the entry's attempt and demote time, E' minted by the successor's
    open. Shared by the pre-window steps and by a taking-over leader that
    re-handovers (`windowTakeover`: the old master is Terminating). -/
def windowOpenAll (ns identity leaseName : String) (e : Handover.Entry) (g : Nat) (pods : List Bridge.PodInfo)
    (pre : WindowProto.Pre) (replicas : List String) (statOf : String → Option String) : IO WindowPre := do
  let tag := s!"WINDOW p{e.partition}"
  let hid := HistoryContinuation.handoverId e.partition e.attempt e.demotedMs
  if !(HandoverDrive.safeArg hid && HandoverDrive.safeArg e.successor) then
    return .wait "an identifier is not safe to send"
  -- the anchor for flared's wall-clock deadlines
  let wall ← Bridge.wallMs
  let mono ← IO.monoMsNow
  windowAnchorRef.set (wall, mono)
  -- the lease's generation (flared requires a non-zero one on the successor's open)
  let leaseTenure ← match ← Bridge.leaseViewEpoch identity (hoScopeEntries [e]) with
    | some ep => pure ep
    | none =>
    match ← Bridge.leaseStandingNow identity with
    | some l => pure l.transitions
    | none =>
      match ← Bridge.getLease leaseName ns with
      | .ok l => pure (if l.holderIdentity == identity && !l.expired then l.transitions else 0)
      | .error _ => pure 0
  let leaderEpoch ← if leaseTenure == 0 then pure 0 else Bridge.ledgerEpochNow leaseTenure
  if leaderEpoch == 0 then return .wait "the lease's generation is unreadable"
  let succUid := ((pods.find? (·.toNodeKey == e.successor)).map (·.uid)).getD ""
  let oa : WindowProto.OpenArgs := {
    role := "successor", hid, gen := g, partition := e.partition, successor := e.successor,
    deadlineMs := wall + windowOpenTtlMs, leftMasterId := pre.oldMasterId, leftIncarnation := pre.oldIncarnation,
    leaderEpoch, podUid := succUid }
  if !oa.safe then return .wait "an identifier of the open line is not safe to send"
  let sr ← stepTimed tag "open on the successor" (podCmdOf e.successor ns (WindowProto.openCmd oa))
  let succRes := WindowProto.classify sr
  let some srec := (match succRes with | .ok _ => sr.bind WindowProto.parseRec | _ => none)
    | match succRes with
      | .stale => do windowSuperseded "the successor refused open: stale_leader"; return .stopped
      | r => do
        let _ ← windowDiscard ns { e with hid, gen := g } g replicas
        return .wait s!"the successor's open was not accepted ({repr r})"
  if srec.toEpoch.isEmpty then return .wait "the successor's open did not return E'"
  -- the replicas, in parallel (E' from the successor; their own epoch and incarnation)
  let opened ← stepTimed tag s!"open on {replicas.length} replica(s)" do
    parMap replicas fun k => do
      let out := statOf k
      match out.bind (statStr · "rocksdb_source_epoch"), out.bind (statStr · "rocksdb_incarnation"), contBinding pods k out,
            (pods.find? (·.toNodeKey == k)).map (·.uid) with
      | some fromEp, some inc, some b, some uid =>
        let ra : WindowProto.OpenArgs := { oa with
          role := "replica", fromEpoch := fromEp, toEpoch := srec.toEpoch, expectedIncarnation := inc, podUid := uid }
        if !ra.safe then pure (k, none)
        else
          let r ← podCmdOf k ns (WindowProto.openCmd ra)
          match WindowProto.classify r with
          | .ok _ => pure (k, some b)
          | other =>
            IO.eprintln s!"[flare-operator] {tag}: {k} did not open ({repr other}); it rebuilds"
            pure (k, none)
      | _, _, _, _ => pure (k, none)
  let openedOk : List (String × String) := opened.filterMap fun (k, b) => b.map fun bb => (k, bb)
  let lost := opened.filter (·.2.isNone) |>.map (·.1)
  if !lost.isEmpty then
    let _ ← parMap lost fun k => podCmdOf k ns (WindowProto.discardLine g hid)
  IO.eprintln s!"[flare-operator] {tag}: opened {e.successor} (E'={srec.toEpoch}) and {openedOk.map (·.1)} under generation {g}; hid {hid}"
  return .ready (WindowProto.afterOpen { e with successorBinding := e.successorBinding } g hid srec.toEpoch openedOk pre)


/-- THE PRE-WINDOW STEPS (before V1 is sent; time does not matter here). -/
def windowPre (crName ns identity leaseName : String) (st : FlareClusterState) (e : Handover.Entry)
    (pods : List Bridge.PodInfo) (repairDests : List String) : IO WindowPre := do
  let tag := s!"WINDOW p{e.partition}"
  let part? := st.partitionMap.find? (fun (i, _) => i == e.partition)
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let replicaKeys := match part? with
    | some (_, part) => part.slaves.filter fun k =>
        k != e.successor && k != e.oldMaster && readyKeys.contains k && !repairDests.contains k
          && (st.lookupNode k).any fun n => n.role == FlareRole.Slave && n.partition == Int.ofNat e.partition && n.state == FlareState.Active
    | none => []
  let keys := e.oldMaster :: e.successor :: replicaKeys
  let stats ← parMap keys fun k => do pure (k, ← podCmdOf k ns "stats")
  let statOf := fun (k : String) => (stats.lookup k).getD none
  -- migration: the old master and the successor must speak the window; a
  -- replica that does not is simply left out (it rebuilds)
  if !WindowProto.windowCapable [statOf e.oldMaster, statOf e.successor] then
    return .legacy "the old master or the successor does not report the window's operations and a pod UID"
  let podUidOk := fun (k : String) => match pods.find? (·.toNodeKey == k), (statOf k).bind (statStr · "pod_uid") with
    | some p, some u => !p.uid.isEmpty && p.uid == u
    | _, _ => false
  if !podUidOk e.oldMaster || !podUidOk e.successor then
    return .wait "the pod UID a participant reports differs from the API's (or is unreadable)"
  let replicas := replicaKeys.filter fun k => WindowProto.windowCapable [statOf k] && podUidOk k
  -- the old master's identity and counter totals: what the re-validation compares
  let some oldOut := statOf e.oldMaster | return .wait "the old master's stats are unreadable"
  let pre? : Option WindowProto.Pre := do
    let boot ← statNat oldOut "reconstruction_boot_id"
    pure { oldBoot := boot, oldMasterId := ← statStr oldOut "rocksdb_master_id",
           oldIncarnation := ← statStr oldOut "rocksdb_incarnation", oldEpoch := ← statStr oldOut "rocksdb_source_epoch",
           dropped := ← statNat oldOut "proxy_write_dropped", failed := ← statNat oldOut "proxy_write_failed" }
  let some pre := pre? | return .wait "the old master does not report its identity and forward counters"
  -- the lease, then the generation
  if let some why ← windowLedgerBrokenRef.get then return .legacy why
  -- a window is not opened on a lease that would not outlast it: the view must show the
  -- window's own bound on top of one action's (LeaseView rule 3)
  match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceWindow leaseName ns identity (hoScopeEntries [e]) HandoverWindow.windowBoundMs) with
  | .ok true => pure ()
  | _ => return .wait "the lease is not confirmed"
  windowSeam "after-lease"
  let some g ← windowEnsureGen crName ns identity
    | match ← windowLedgerBrokenRef.get with
      | some why => return .legacy why
      | none => return .wait "the leader generation was not won"
  match ← Bridge.installConfigMapGen s!"{crName}-node-map" ns g with
  | .ok true => pure ()
  | .ok false =>
    windowSuperseded "the node-map ConfigMap carries a larger fence-gen"
    return .stopped
  | .error err => return .wait s!"the node-map ConfigMap fence was not installed ({err})"
  -- the barrier
  let (verdict, _) ← stepTimed tag s!"fence_install g={g} on {keys.length} participant(s)" (windowInstall ns g [e.oldMaster, e.successor] (e.oldMaster :: e.successor :: replicas))
  match verdict with
  | .stop stored =>
    windowSuperseded s!"a participant has generation {stored} > {g}"
    return .stopped
  | .wait missing => return .wait s!"{missing} did not answer fence_install; the window does not begin"
  | .proceed dropped =>
    let replicas := replicas.filter fun k => !dropped.contains k
    if !dropped.isEmpty then IO.eprintln s!"[flare-operator] {tag}: {dropped} did not answer fence_install; they rebuild (left out of the continuation)"
    return ← windowOpenAll ns identity leaseName e g pods pre replicas statOf

/-- The in-window result. -/
inductive WindowSeq where
  | sealed (e : Handover.Entry)
  | rollBack (e : Handover.Entry)
  | stopped
  /-- nothing decided (V1 not applied yet / nothing readable): asked again -/
  | again

/-- THE WINDOW: fence_report → re-validation → seal (successor, then replicas
    in parallel). Everything it needs was read before the window; the only
    reads are the participants' answers. `liveV` is the live map's version
    (the records are armed for liveV + 1: V2). The caller commits and sends
    V2 on `.sealed`, and discards then sends V1' on `.rollBack`. -/
def windowSeq (ns : String) (e : Handover.Entry) (pods : List Bridge.PodInfo) (liveV : IO Nat)
    (now : Nat) : IO WindowSeq := do
  let tag := s!"WINDOW p{e.partition} {e.hid}"
  let g := e.gen
  let some pre := WindowProto.preOf e | return .rollBack (WindowProto.toRollBack e now "the pre-window evidence is missing from the entry")
  let some v1 := e.v1 | return .again
  let t0 ← IO.monoMsNow
  windowSeam "before-fence-report"
  -- the binding re-validation reads run beside the old master's report
  let bindTask ← IO.asTask (prio := .dedicated) do
    parMap (e.successor :: e.prepared.map (·.1)) fun k => do pure (k, contBinding pods k (← podCmdOf k ns "stats"))
  -- fence_report: V1 applied, no forward in flight, L — waited for on the node
  let mut repM : Option WindowProto.FenceRep := none
  let mut verdictAbort : Option String := none
  let mut spins := 0
  while repM.isNone && verdictAbort.isNone && spins < 400 do
    spins := spins + 1
    let r ← podCmdOf e.oldMaster ns (WindowProto.fenceReportCmd e.hid g e.partition v1 WindowProto.fenceWaitMs)
    match WindowProto.fenceVerdict r with
    | .ready x => repM := some x
    | .retry =>
      if (← IO.monoMsNow) - t0 > 4000 then verdictAbort := some "the old master was not fenced and drained within 4 s"
      else IO.sleep 2
    | .stop => windowSuperseded "fence_report: stale_leader"; return .stopped
    | .abort why => verdictAbort := some why
  let some rep := repM
    | return .rollBack (WindowProto.toRollBack e now (verdictAbort.getD "the old master was not fenced"))
  IO.eprintln s!"[flare-operator] {tag}: fenced at L={rep.latestSeq} after {(← IO.monoMsNow) - t0} ms"
  -- re-validation: the old master's report, the participants' bindings
  if let some why := WindowProto.revalidate pre rep then
    return .rollBack (WindowProto.toRollBack { e with winL := some rep.latestSeq } now s!"re-validation: {why}")
  let binds := match bindTask.get with | .ok b => b | .error _ => []
  if binds.isEmpty || (binds.lookup e.successor).bind id != some e.successorBinding then
    return .rollBack (WindowProto.toRollBack e now "re-validation: the successor's pod, process or copy changed (or is unreadable)")
  let changed := e.prepared.filter fun (k, b) => (binds.lookup k).bind id != some b
  let mut cur := e
  for (k, _) in changed do
    IO.eprintln s!"[flare-operator] {tag}: replica {k} changed (or is unreadable) since it opened; it leaves the continuation"
    cur := WindowProto.dropReplica cur k
  if !changed.isEmpty then
    let _ ← parMap (changed.map (·.1)) fun k => podCmdOf k ns (WindowProto.discardLine g e.hid)
  windowSeam "before-seal"
  if ← windowFailSeam "seal" then
    return .rollBack (WindowProto.toRollBack cur now "TEST SEAM: the successor's seal failed")
  -- seal: the successor first (S and master_id' are its), then the replicas
  let (wall0, mono0) ← windowAnchorRef.get
  let commitDeadline := wall0 + ((← IO.monoMsNow) - mono0) + 40000
  let armV := WindowProto.armVersionFor (← liveV)
  let succUid := ((pods.find? (·.toNodeKey == e.successor)).map (·.uid)).getD ""
  let sa : WindowProto.SealArgs := {
      hid := e.hid, gen := g, lastLsn := rep.latestSeq, leftMasterId := rep.masterId,
      leftIncarnation := rep.incarnation, waitMs := WindowProto.sealWaitMs, commitDeadlineMs := commitDeadline,
      armVersion := armV, podUid := succUid }
  if !sa.safe then return .rollBack (WindowProto.toRollBack cur now "an identifier of the seal line is not safe to send")
  let mut sealedRec : Option WindowProto.Rec := none
  let mut failure : Option String := none
  let mut silent := false
  while sealedRec.isNone && failure.isNone do
    let since := (← IO.monoMsNow) - t0
    if !WindowProto.sealInBudget since then
      failure := some "the successor's seal did not complete within the sealing budget"
    else
      let r ← podCmdOf e.successor ns (WindowProto.sealCmd { sa with waitMs := WindowProto.sealWaitFor since })
      match WindowProto.successorSealVerdict r with
      | .sealed rc => sealedRec := some rc
      | .rollback why => failure := some why
      | .stop => windowSuperseded "the successor refused seal: stale_leader"; return .stopped
      | .retry => silent := r.isNone; IO.sleep 2
  let some rc := sealedRec
    | return .rollBack (WindowProto.toRollBack cur now (failure.getD "the successor was not sealed"))
  IO.eprintln s!"[flare-operator] {tag}: successor sealed (S={rc.seq}, master_id'={rc.masterId}, E'={rc.toEpoch}) {(← IO.monoMsNow) - t0} ms after the fence"
  -- the replicas, in parallel; each retries inside the budget
  let ra := { sa with seq := some rc.seq, masterId := rc.masterId }
  let results ← parMap (cur.prepared.map (·.1)) fun k => do
    let uid := ((pods.find? (·.toNodeKey == k)).map (·.uid)).getD ""
    let mut out : Option WindowProto.ReplSeal := none
    while out.isNone do
      let since := (← IO.monoMsNow) - t0
      if !WindowProto.sealInBudget since then out := some (.leave "the seal did not complete within the sealing budget")
      else
        let r ← podCmdOf k ns (WindowProto.sealCmd { ra with waitMs := WindowProto.sealWaitFor since, podUid := uid })
        match WindowProto.replicaSealVerdict r with
        | .retry => IO.sleep 2
        | v => out := some v
    pure (k, out.getD (.leave "no answer"))
  if results.any fun (_, v) => v == .stop then
    windowSuperseded "a replica refused seal: stale_leader"
    return .stopped
  let sealedKeys := results.filterMap fun (k, v) => if v == .sealed then some k else none
  for (k, v) in results do
    if let .leave why := v then
      IO.eprintln s!"[flare-operator] {tag}: replica {k} leaves the continuation ({why}); it rebuilds"
  let leavers := results.filterMap fun (k, v) => match v with | .leave _ => some k | _ => none
  if !leavers.isEmpty then
    let _ ← parMap leavers fun k => podCmdOf k ns (WindowProto.discardLine g e.hid)
  if !WindowProto.promotionGate cur.prepared.length sealedKeys.length then
    return .rollBack (WindowProto.toRollBack cur now "no replica sealed: a successor lost after V2 would lose the acknowledged tail (R4)")
  let sealed := cur.prepared.filter fun (k, _) => sealedKeys.contains k
  IO.eprintln s!"[flare-operator] {tag}: sealed {sealedKeys}; the window's sealing took {(← IO.monoMsNow) - t0} ms; V2 (v{armV}) follows"
  windowSeam "before-v2"
  return .sealed (WindowProto.afterSealed cur now rep.latestSeq rc.seq rc.toEpoch rc.masterId sealed armV)

/-- Arm the successor and the sealed replicas again for `version` (the live
    map moved between the seal and the V2 commit). The successor must take
    it; a replica that does not leaves the continuation. -/
def windowRearm (ns : String) (e : Handover.Entry) (version : Nat) : IO (Option Handover.Entry) := do
  let line := WindowProto.armLine e.gen e.hid version
  let rs ← parMap (e.successor :: e.prepared.map (·.1)) fun k => do
    pure (k, HandoverDrive.armOk ((← podCmdOf k ns line).bind HandoverDrive.historyResult))
  if !((rs.lookup e.successor).getD false) then return none
  let bad := rs.filter (fun (k, ok) => k != e.successor && !ok) |>.map (·.1)
  let e' := bad.foldl WindowProto.dropReplica e
  if !bad.isEmpty then
    let _ ← parMap bad fun k => podCmdOf k ns (WindowProto.discardLine e.gen e.hid)
  pure (some { e' with winArm := version })

/-- RE-HANDOVER: the old master's pod is terminating (deletionTimestamp), so
    the rollback map V1' is never sent to it (a rollback to it re-creates the
    master-absent / acknowledged-write-loss class: its preStop drain ends with
    the pod's exit). The window's records under the old hid are discarded (the
    successor's `discard` makes its commit impossible for ever; it must be
    confirmed), then a fresh window (open, fence_report, seal, V2) opens under
    the generation `g` for the candidate `succ` (the entry's successor, or the
    next live one when that is gone). Nothing is sent to the old master but the
    window's own fence_report. Used by a taking-over leader and by the leader's
    own rollback paths. `e` is the entry as it stands (old hid, its records);
    none = superseded (stop). -/
def windowReHandover (crName ns identity leaseName tag : String) (e : Handover.Entry) (g now : Nat)
    (pods : List Bridge.PodInfo) (succ : String) (winCommit : WinCommitReq → IO Bool)
    (persist : Handover.Entry → IO Bool) : IO (Option Handover.Entry) := do
  let e' := { WindowProto.applyRecovery e .reHandover g now none with successor := succ }
  let res ← windowDiscard ns e g (e.prepared.map (·.1))
  -- stale_leader: this leader was superseded (a taking-over leader owns the
  -- partition): it stops, it must not halt the entry nor persist anything
  if WindowProto.discardStep res == .superseded then
    windowSuperseded "discard: stale_leader"
    return none
  let ok := WindowProto.discardStep res == .confirmed
  windowSuccessorSilence crName ns e.partition ok s!"discard {repr res}"
  if !ok then
    return some (Handover.halt e s!"the successor's discard is not confirmed ({repr res}): no fresh window yet (and no V1' to a terminating old master)")
  -- the discard is confirmed: the old window's commit is impossible for ever, so
  -- the history intent its precomputation persisted (by the leader that opened
  -- it, perhaps another process) is not pending any more; left, it refuses
  -- every promotion of the partition ("already has a pending history intent")
  -- until the next pass's observation drops it
  let _ ← winCommit (.drop e.partition e.successor)
  let readyKeys := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let replicas := e.prepared.map (·.1) |>.filter fun k => readyKeys.contains k && k != succ
  let stats ← parMap (e.oldMaster :: succ :: replicas) fun k => do pure (k, ← podCmdOf k ns "stats")
  let statOf := fun (k : String) => (stats.lookup k).getD none
  let some oldOut := statOf e.oldMaster
    | return some (Handover.halt e "re-handover: the old master's stats are unreadable (the failover rules apply when it goes)")
  let pre? : Option WindowProto.Pre := do
    let boot ← statNat oldOut "reconstruction_boot_id"
    pure { oldBoot := boot, oldMasterId := ← statStr oldOut "rocksdb_master_id",
           oldIncarnation := ← statStr oldOut "rocksdb_incarnation", oldEpoch := ← statStr oldOut "rocksdb_source_epoch",
           dropped := ← statNat oldOut "proxy_write_dropped", failed := ← statNat oldOut "proxy_write_failed" }
  let some pre := pre?
    | return some (Handover.halt e "re-handover: the old master does not report its identity and forward counters")
  -- another successor: its pod, process and copy (the binding the window's
  -- re-validation compares) are read now
  let e' ← if succ == e.successor then pure (some e') else
    pure ((contBinding pods succ (statOf succ)).map fun b => { e' with successorBinding := b })
  let some e' := e'
    | return some (Handover.halt e s!"re-handover: the candidate {succ} does not report a complete binding")
  -- WRITE-AHEAD: the re-handover's entry (the next attempt, the new hid, this
  -- generation) is in the ledger BEFORE a record is opened on any node; when the
  -- write fails nothing is opened (E2E 48931725721: a window opened before the
  -- write was left behind and its hid lost). A crash after the open leaves the
  -- entry with its hid: the next tick discards the records by it.
  let wa := WindowProto.writeAheadEntry e' (HistoryContinuation.handoverId e'.partition e'.attempt e'.demotedMs)
  if !(← persist wa) then
    return some (Handover.halt e s!"re-handover: the entry of attempt {wa.attempt} was not written; no fresh window is opened")
  match ← windowOpenAll ns identity leaseName e' g pods pre replicas statOf with
  | .ready ew =>
    IO.eprintln s!"[flare-operator] {tag}: re-handover under generation {g}: fresh window {ew.hid} for {succ} (the old master {e.oldMaster} is terminating: no V1')"
    pure (some ew)
  | .stopped => return none
  | .legacy why | .wait why =>
    -- the entry keeps its own generation: asked again next tick (the old
    -- hid is discarded; the next takeover classifies it as discarded)
    pure (some (Handover.halt e s!"re-handover: the fresh window did not open ({why})"))

/-- A taking-over leader (design §5.2): a window entry whose generation this
    process did not win. It wins its own, installs it on the participants,
    reads their snapshots and classifies (`WindowProto.recover`). The entry
    comes back with the decision applied; the ordinary steps then carry it. -/
def windowTakeover (crName ns identity leaseName : String) (e : Handover.Entry)
    (pods : List Bridge.PodInfo) (now : Nat) (winCommit : WinCommitReq → IO Bool)
    (persist : Handover.Entry → IO Bool) : IO (Option Handover.Entry) := do
  let tag := s!"WINDOW p{e.partition} {e.hid}"
  match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceWindow leaseName ns identity (hoScopeEntries [e])) with
  | .ok true => pure ()
  | _ =>
    IO.eprintln s!"[flare-operator] {tag}: takeover waits (the lease is not confirmed)"
    return none
  let some g ← windowEnsureGen crName ns identity | return none
  match ← Bridge.installConfigMapGen s!"{crName}-node-map" ns g with
  | .ok true => pure ()
  | .ok false => windowSuperseded "the node-map ConfigMap carries a larger fence-gen"; return none
  | .error err => IO.eprintln s!"[flare-operator] {tag}: takeover: the ConfigMap fence was not installed ({err})"; return none
  let keys := e.oldMaster :: e.successor :: e.prepared.map (·.1)
  let (verdict, rs) ← windowInstall ns g [e.successor] keys
  match verdict with
  | .stop stored => windowSuperseded s!"a participant has generation {stored} > {g}"; return none
  | .wait _ =>
    -- the successor does not answer: no V1' (it may hold a sealed record or a V2)
    windowSuccessorSilence crName ns e.partition false "fence_install unanswered"
    return some (Handover.halt e "the successor does not answer fence_install: no V1' while it may hold a sealed record or a V2")
  | .proceed _ =>
    windowSuccessorSilence crName ns e.partition true ""
    let snapOf := fun (k : String) => match rs.lookup k with | some (.installed s) => some s | _ => none
    let oldOut ← podStatsOf e.oldMaster ns
    let oldReadable := oldOut.isSome
    -- an entry without oldUid (legacy): the pod's UID cannot tell the old
    -- master from a replacement, but the process can — the boot id the demote
    -- recorded. Proven: the entry takes that pod's UID (the ordinary checks
    -- follow); not proven: it is not the same incarnation (no rollback)
    let bootNow := oldOut.bind (statNat · "reconstruction_boot_id")
    let listed := pods.find? (·.toNodeKey == e.oldMaster)
    IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: entry old master {e.oldMaster} uid '{e.oldUid}' boot {repr e.oldBoot} attempt {e.attempt} phase {e.phase}; pod listed under that name: {listed.map fun p => s!"uid {p.uid} terminating={p.terminating} ready={p.ready}"}; stats read: {if oldOut.isSome then "ok" else "none (unreadable)"}, reconstruction_boot_id {repr bootNow}"
    let e ← match e.oldUid.isEmpty, listed with
      | true, some p =>
        match e.adoptOldUid p.uid bootNow with
        | some e' =>
          IO.eprintln s!"[flare-operator] {tag}: the entry has no old pod UID; {e.oldMaster} answers with the flared boot id of the demote ({repr e.oldBoot}): the same process, pod uid {p.uid} recorded"
          pure e'
        | none =>
          IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: not adopted (boot of the demote {repr e.oldBoot}, boot now {repr bootNow}, pod uid '{p.uid}'): not the same incarnation"
          pure e
      | true, none =>
        IO.eprintln s!"[flare-operator] TAKEOVER-CLASSIFY {tag}: not adopted: no pod is listed under {e.oldMaster}"
        pure e
      | _, _ => pure e
    let oldAtV1 := match e.v1, oldOut.bind (statNat · "node_map_version") with
      | some v1, some ov => ov ≥ v1
      | _, _ => false
    let deadlineLeft := now < e.demotedMs + 10000
    let part := WindowProto.partOf e.hid (snapOf e.successor)
    -- the old master's pod is the one the window opened on, or it was replaced /
    -- is gone (a replaced pod is another process with its own, possibly empty,
    -- copy: never rolled back to)
    let oldSame := pods.any (fun p => e.isOldPod p.toNodeKey p.uid)
    -- the old master's pod has a deletionTimestamp: its preStop answers for at
    -- most drainSeconds and the pod then exits (a rollback to it loses what it
    -- acknowledges meanwhile and has not replicated)
    let oldTerminating := pods.any (fun p => p.toNodeKey == e.oldMaster && p.terminating)
    let r := WindowProto.recoverFor oldSame oldReadable oldAtV1 deadlineLeft part oldTerminating
    IO.eprintln s!"[flare-operator] {tag}: takeover under generation {g}: successor {repr part}, old master readable={oldReadable} at V1={oldAtV1} same pod={oldSame} terminating={oldTerminating} -> {repr r}"
    let e' := WindowProto.applyRecovery e r g now (snapOf e.successor)
    -- abandoning / rolling back: the participants' records go (the successor's
    -- discard decides whether V1' may follow)
    match r with
    | .reHandover =>
      -- the old master's pod is terminating: no V1'; the old hid's records go,
      -- then a fresh window opens under this generation
      windowReHandover crName ns identity leaseName tag e g now pods e.successor winCommit persist
    | .abortBeforeFence | .rollBack | .oldGone =>
      let res ← windowDiscard ns e' g (e'.prepared.map (·.1))
      let ok := WindowProto.mayRollBackMap res false
      windowSuccessorSilence crName ns e.partition ok s!"discard {repr res}"
      if r == .oldGone && !ok then
        -- the entry stays as it was (its own generation): asked again next tick
        pure (some (Handover.halt e s!"the successor's discard is not confirmed ({repr res}): the handover is not abandoned yet"))
      else
        -- the window will not commit V2: the intent its precomputation
        -- persisted (by the process that opened the window, not this one)
        -- must not stay pending, or it blocks every later promotion of the
        -- partition
        if ok then let _ ← winCommit (.drop e.partition e.successor)
        pure (some { e' with winDiscarded := ok })
    | _ => pure (some e')

end FlareOperator

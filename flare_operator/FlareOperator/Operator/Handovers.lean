/-
  Operator/Handovers.lean - the ordered handover drive (runHandovers: the pass and its tick loop; the entry's
  stages are in HandoverTick), the tick driver; the successor checks, history continuation and window live in
  HandoverSupport / HandoverContinuation / HandoverWindow (split out of Main.lean).
-/
import FlareOperator.Operator.HandoverSupport
import FlareOperator.Operator.HandoverContinuation
import FlareOperator.Operator.HandoverWindow
import FlareOperator.Operator.HandoverTick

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

set_option maxRecDepth 2048 in
/-- One handover pass, BEFORE the FSM (like replica repair part 1): start a
    handover for every Terminating Active master that has an Active slave,
    read the observations, step each handover once and commit the map a step
    asks for directly to stateRef (its version is recorded as V1 / V2 / V1′).
    Returns the successors held out of assignment and the old masters held
    out of the one-map drain while their handover runs. The FSM's own drain leaves the old master alone from V1 on (a
    Down node is not drained; after V2 it is a Proxy). `publish` sends the
    live map at once (the pass's lease, persist and publication fences);
    `commitPromote` commits V2 through the pass's promotion gates (true =
    nothing refused it); `route` points the partition Services at the
    masters of the live map; `renew` renews this pod's lease (the fast loop
    can outlast a lease period: it must not starve the leader loop's
    renewal). `moveOwners` = the old masters (key, uid) an unfinished cordon
    move owns, none while the move record is not known in this process. -/
def runHandovers (crName ns : String) (stateRef : IO.Ref FlareClusterState)
    (repairLed : ReplicaRepair.Ledger) (publish : List LeaseView.ScopeEntry → String → IO Bool)
    (commitPromote : Option (String × String) → FlareClusterState → IO Bool)
    (route : IO Unit) (renew : IO Bool) (publishTo : List LeaseView.ScopeEntry → String → List String → IO Bool)
    (leaseName identity : String) (prewarm : List LeaseView.ScopeEntry → IO Unit) (winCommit : WinCommitReq → IO Bool)
    (moveOwners : Option (List (String × String))) : IO (List String) := do
  let contOn ← historyContinuationOn
  -- the 100 ms window's sequence (off unless FLARE_OPERATOR_HANDOVER_WINDOW=on; needs the continuation)
  let winOn := contOn && WindowProto.windowEnabled (← IO.getEnv "FLARE_OPERATOR_HANDOVER_WINDOW")
  -- addendum 4 §2 / 5: while a continuation commits or its V2 is out, only
  -- the handover promotes in that partition (continuation on only)
  let frozen := fun (l : Handover.Ledger) => do
    if !contOn then return ([] : List String)
    let st ← stateRef.get
    return Handover.frozenKeys l fun p => match st.partitionMap.find? (fun (i, _) => i == p) with
      | some (_, part) => part.slaves
      | none => []
  -- set below from this pass's pod read; an early return leaves `none` (no
  -- observation: the FSM's drain then leaves every Terminating master)
  handoverSeenAliveRef.set none
  if !(← handoverLoadedRef.get) then
    match ← Bridge.readHandovers crName ns with
    | .ok l =>
      handoverRef.set (l.getD {})
      handoverDurableRef.set (l.getD {})
      handoverLoadedRef.set true
      if let some l := l then
        IO.eprintln s!"[flare-operator] handover ledger restored: {l.summary}"
    | .error e =>
      -- fail closed: the ledger may hold a pre-forward hold (`preBlocked`). No
      -- observation (`handoverSeenAliveRef` none) leaves every Terminating
      -- master to the next pass, and rolling stops (`handoverActiveRef`)
      IO.eprintln s!"[flare-operator] CRITICAL: handover ledger unreadable ({e}); no master is taken by the one-map drain and rolling is stopped until it can be read (it may hold a pre-forward hold)"
      handoverActiveRef.set true
      return []
  -- a ledger with a continuation entry is saved only by the guarded CAS
  -- (inside the tick loop below), never by this plain write
  if (← handoverDirtyRef.get) && !(contOn && (← handoverRef.get).entries.any (HandoverDrive.guarded true)) then
    match ← Bridge.writeHandovers crName ns (← handoverRef.get) with
    | .ok _ =>
      handoverDurableRef.set (← handoverRef.get)
      handoverDirtyRef.set false
    | .error e => IO.eprintln s!"[flare-operator] WARNING: handover ledger still unsaved ({e})"
  let led0 ← handoverRef.get
  let cfg : Handover.Config := { continuation := contOn }
  -- TEST SEAM (FLARE_TEST_HANDOVER_PODS_FAIL_FILE, unset in production):
  -- while the named file exists, this read fails as an API error would
  let podsSeam ← match ← IO.getEnv "FLARE_TEST_HANDOVER_PODS_FAIL_FILE" with
    | some f => System.FilePath.pathExists f
    | none => pure false
  let podsRead ← if podsSeam then pure (Except.error "TEST SEAM: FLARE_TEST_HANDOVER_PODS_FAIL_FILE is present")
    else Bridge.listFlaredPodsE crName ns
  let pods ← match podsRead with
    | .ok ps => pure ps
    | .error e =>
      IO.eprintln s!"[flare-operator] handover: pods unreadable ({e}); handovers held this pass"
      return Handover.blockedKeys led0 ++ Handover.drainHeldKeys led0 cfg ++ (← frozen led0)
  let now ← IO.monoMsNow
  let state0 ← stateRef.get
  let mut led := led0
  let repairDests0 := repairLed.entries.filterMap (·.nodeKey)
  handoverSeenAliveRef.set (some ((pods.filter fun p => !p.terminating).filterMap fun p =>
    let k := p.toNodeKey
    if (state0.lookupNode k).any (fun n => n.role == FlareRole.Master && n.state == FlareState.Active) then some k else none))
  -- planned handovers still wanted: the same pod, still the Active master,
  -- and its handover not given up
  -- (modify: the node guard adds to it from the webhook's thread)
  plannedHandoverRef.modify fun l => l.filter fun (k, u) =>
    pods.any (fun p => p.toNodeKey == k && p.uid == u && !p.terminating)
      && (state0.lookupNode k).any (fun n => n.role == FlareRole.Master && n.state == FlareState.Active)
      && !(led0.entries.any fun e => e.oldMaster == k && e.oldUid == u && e.phase == .aborted && !Handover.retryable cfg e)
  let planned ← plannedHandoverRef.get
  -- start
  for p in pods do
    if !p.terminating && !(planned.any fun (k, u) => k == p.toNodeKey && u == p.uid) then continue
    let k := p.toNodeKey
    match state0.lookupNode k with
    | some n =>
      -- a master on a flared from before the handover can never be handed
      -- over (no boot id / forward counters): no handover is opened for it,
      -- which would only hold the drain for its three attempts (~105 s)
      let legacy ← if n.role == FlareRole.Master && p.terminating then
          Handover.oldMasterPredatesHandover <$> podStatsOf k ns
        else pure false
      if legacy then
        IO.eprintln s!"[flare-operator] HANDOVER: master {k} runs a flared from before the ordered handover; no handover is opened (the drain takes it, NOT loss-free)"
      else if n.role == FlareRole.Master && n.state == FlareState.Active && n.partition >= 0 then
        let pIdx := n.partition.toNat
        -- a new handover, or the retry of one that aborted and rolled back
        -- (same old master pod, after the retry delay, attempts left): L7 —
        -- the lossless handover is tried again before the one-map drain
        let prev := Handover.find? led pIdx
        -- (P-A) the next attempt does not start before the previous attempt's
        -- derived handover id is discarded on every pod (or its pending
        -- record's own deadline has passed): it would meet it as `another_pending`
        let retryDue0 := Handover.retryDue cfg prev k p.uid now
        let discardOk ← match prev with
          | some pe =>
            if retryDue0 && contOn then
              let hid := HandoverDrive.derivedHid pe
              let confirmed := (← derivedDiscardRef.get).lookup hid |>.any fun ks =>
                (HandoverDrive.derivedDiscardTargets pe (discardPodKeys pods state0 pe.partition)).all ks.contains
              pure (HandoverDrive.nextAttemptMayStart cfg pe confirmed now)
            else pure true
          | none => pure true
        if retryDue0 && !discardOk then
          IO.eprintln s!"[flare-operator] HANDOVER p{pIdx} {k}: the next attempt waits: the previous attempt's handover id {(prev.map HandoverDrive.derivedHid).getD ""} is not yet discarded on every pod"
        let retry := retryDue0 && discardOk
        if prev.isNone || retry then
          match state0.partitionMap.find? (fun (i, _) => i == pIdx) with
          | some (_, part) =>
            let succ? ← pickHandoverSuccessor state0 part n.partition k pods repairDests0 ns
            match Handover.retryDecision cfg prev k p.uid now pIdx succ? with
            | some e' =>
              led := Handover.upsert led e'
              if e'.phase == .requested then
                IO.eprintln s!"[flare-operator] HANDOVER requested: partition {pIdx} master {k} is Terminating; successor {e'.successor}{if retry then s!" (attempt {e'.attempt} of {cfg.maxAttempts}, after: {(prev.map (·.reason)).getD ""})" else ""}"
              else
                -- a due retry with no acceptable successor uses up its attempt
                -- (else the retryable entry holds the drain indefinitely)
                IO.eprintln s!"[flare-operator] HANDOVER p{pIdx} {k}: retry due, no replica the handover accepts -> aborted after 0 ms without a map (attempt {e'.attempt} of {cfg.maxAttempts}){if Handover.retryable cfg e' then "" else "; attempts used up, the one-map drain applies"}"
            | none => pure ()
          | none => pure ()
    | none => pure ()
  -- step. A handover in transit (V1 sent, not yet promoted or rolled back)
  -- does not wait for the next pass: its maps are published here as soon as
  -- they are committed, and its entries are re-observed every 100 ms until
  -- none is in transit or the bound passes (local kind 2026-10-28: one step
  -- per pass meant one step per ~8 s, and the drain was judged once, after
  -- Th had run out).
  let repairDests := repairLed.entries.filterMap (·.nodeKey)
  let bound := now + cfg.handoverMs + 5000
  let mut pods := pods
  let mut first := true
  let mut renewedMs ← IO.monoMsNow
  let mut acc : HoAcc := { led := led }
  if !(← releaseDueRef.get).isEmpty then runWalPinReleases ns
  let epochRef ← IO.mkRef (0 : Nat)
  let leaseSeenRef ← IO.mkRef (none : Option Bridge.LeaseInfo)
  -- the ledger as the stored one says after a refused write (see casSave)
  let rebaseRef ← IO.mkRef (none : Option Handover.Ledger)
  -- the leadership epoch the window's earlier writes of this pass were made under
  -- (none = no write yet): a reading of another epoch is never reused
  let epochKnownRef ← IO.mkRef (none : Option Nat)
  -- the write that has been sent and not answered (the CAS in flight), cleared when it answers
  let casInFlightRef ← IO.mkRef (none : Option Handover.Entry)
  let hc : HoCtx :=
    { crName := crName
      ns := ns
      stateRef := stateRef
      publish := publish
      commitPromote := commitPromote
      route := route
      renew := renew
      publishTo := publishTo
      leaseName := leaseName
      identity := identity
      prewarm := prewarm
      winCommit := winCommit
      contOn := contOn
      winOn := winOn
      cfg := cfg
      epochRef := epochRef
      leaseSeenRef := leaseSeenRef
      rebaseRef := rebaseRef
      epochKnownRef := epochKnownRef
      casInFlightRef := casInFlightRef }
  repeat
    if !first && acc.immediate then
      acc := { acc with immediate := false }
    else if !first then
      if acc.skipSleep then acc := { acc with skipSleep := false } else IO.sleep 100
      -- local kind 2026-10-28 (S8): an abort, its rollback and the pass
      -- around it outlasted the 15 s lease; the lease expired and the next
      -- maps were fenced. Renew every 2 s; on a lost lease stop here.
      -- inside a master-absent window the keeper's view, bound to these handovers, proves the
      -- lease without a serial round (E2E hc-load 49817687336: this renew was the window's
      -- only get/patch lease); when it does not stand the loop renews as before
      if hoFastRenewDue (← IO.monoMsNow) renewedMs (← Bridge.leaseViewStands identity (hoScopeEntries acc.led.entries)) then
        if !(← renew) then
          IO.eprintln "[flare-operator] HANDOVER: the lease could not be renewed (not the holder, or the API refused); the fast loop stops and the rest of this pass is skipped — the leader loop decides"
          passLeaseLostRef.set true
          break
        renewedMs ← IO.monoMsNow
      match ← Bridge.listFlaredPodsE crName ns with
      | .ok ps => pods := ps
      | .error e =>
        IO.eprintln s!"[flare-operator] handover: pods unreadable ({e}); the next pass continues"
        break
    first := false
    let now ← IO.monoMsNow
    let tk : HoTick := { now := now, pods := pods, led := acc.led, repairDests := repairDests, bound := bound,
                         planned := planned, moveOwners := moveOwners }
    acc := { acc with out := {}, transit := false, sent := false, v1Sent := [], v2Sent := [], vbSent := [], armedSends := [], ownSends := [], discardDue := [], deferredV2 := [] }
    prewarmIssuedRef.modify (·.filter fun (p, k, _) => tk.led.entries.any fun e => e.partition == p && e.successor == k && e.phase == .requested)
    -- the keeper's lease view stands only inside the master-absent window, bound to the durable
    -- handover entries (partition, attempt, phase, hid) that are in one and to the tenure; with
    -- no window entry there is no scope and every fence reads the lease (LeaseView.Scope)
    hoBindWindow hc.identity tk.led.entries
    for e in tk.led.entries do
      let st ← stateRef.get
      let (a1, r1) ← hoTakeover hc tk acc e
      acc := a1
      let some e := r1 | continue
      -- the old master's pod is still the one the handover started with: a
      -- pod replaced under the same name is another process (its counters and
      -- its copy are not the old master's)
      let oldSameProcess := pods.any (fun p => e.isOldPod p.toNodeKey p.uid)
      if ← hoDropCheck hc tk st e oldSameProcess then continue
      let (a2, r2) ← hoReads hc tk st acc e oldSameProcess
      acc := a2
      let some rd := r2 | continue
      let e ← hoStopFence hc tk rd e
      let (a3, skip3) ← hoPrewarm hc tk acc rd e
      acc := a3
      if skip3 then continue
      let (a4, skip4) ← hoPreDrain hc tk acc rd e
      acc := a4
      if skip4 then continue
      let s ← hoStepOne hc tk rd e
      let s ← hoPrepare hc tk rd s
      let (a5, s) ← hoSendTargeted hc tk acc rd s
      acc := a5
      let (a6, s) ← hoPromote hc tk acc rd s
      acc := a6
      let s ← hoRollbackGuard hc tk acc rd s
      let (a7, s) ← hoBeforeSend hc tk acc rd s
      acc := a7
      let (a8, e2) ← hoSendMap hc tk acc rd s
      acc := a8
      acc ← hoFinish hc tk acc rd s e2
    let (aT, stop) ← hoTickEnd hc tk acc
    acc := aT
    if stop then
      Bridge.unbindWindow
      return Handover.blockedKeys acc.out ++ Handover.drainHeldKeys acc.out cfg ++ (← frozen acc.out)
    if !acc.transit || now >= bound then break
  Bridge.unbindWindow
  handoverRef.set acc.out
  handoverActiveRef.set (acc.out.entries.any fun e => e.phase != .aborted)
  handoverPreBlockedRef.set (acc.out.entries.filter Handover.preBlocked).length
  return Handover.blockedKeys acc.out ++ Handover.drainHeldKeys acc.out cfg ++ (← frozen acc.out)

initialize rollingStablePassesRef : IO.Ref Nat ← IO.mkRef 0
initialize rollingLastRef : IO.Ref String ← IO.mkRef ""


end FlareOperator
/-
  Operator/HandoverTick.lean - the per-entry stages of the ordered handover drive (`runHandovers`' tick loop,
  cut into top-level defs: each takes the pass's context, the tick's values and the loop's accumulator
  explicitly and returns them; the code is the loop body's, moved unchanged, in the order it ran).
-/
import FlareOperator.Operator.HandoverSupport
import FlareOperator.Operator.HandoverContinuation
import FlareOperator.Operator.HandoverWindow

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

/-- The replacement-refusal TEST SEAM decision (pure). `refuseSet`/`refuseExists`: the old env
    FLARE_TEST_REPLACEMENT_REFUSE_FILE is set / its file exists (refuse while it exists).
    `unlessSet`/`unlessExists`: FLARE_TEST_REPLACEMENT_REFUSE_UNLESS_FILE is set / its file exists
    (refuse while it does NOT exist: a pod created later refuses by default). Neither set = never. -/
def replacementRefuseDecide (refuseSet refuseExists unlessSet unlessExists : Bool) : Bool :=
  (refuseSet && refuseExists) || (unlessSet && !unlessExists)

/-- THE ORDINARY SEQUENCE's promotion gates, decided before V1 (see the call). -/
def legacyGatesBeforeV1 (stateRef : IO.Ref FlareClusterState) (winCommit : WinCommitReq → IO Bool)
    (e1 : Handover.Entry) (succUid : String) : IO Unit := do
  let live ← stateRef.get
  let v1State := { Handover.apply live e1 with nodeMapVersion := live.nodeMapVersion + 1 }
  let ucsP := { Handover.apply v1State { e1 with phase := .promoting, drainProven := true } with
                nodeMapVersion := live.nodeMapVersion + 2 }
  handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
  handoverCommitSupersedeRef.set []
  handoverContinuedHistoryRef.set []
  let okP ← stepTimed s!"HANDOVER p{e1.partition}" "promotion gates (decided before V1)" <|
    winCommit (.precompute (some (e1.successor, succUid)) v1State ucsP)
  if !okP then
    IO.eprintln s!"[flare-operator] HANDOVER p{e1.partition}: the promotion gates could not be decided before V1; they run in the window"

/-- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, unset in production; see
    HandoverDrive.SaveSeam): the seam that fails the ledger write `xs` at
    `site` (the writes before an act, or the tick's own persist), with the
    entry it applies to. `once` consumes the line it used (the file with its
    last line). -/
def statusWriteSeam (site : HandoverDrive.SeamSite) (xs : List Handover.Entry) :
    IO (Option (HandoverDrive.SaveSeam × Handover.Entry)) := do
  match ← IO.getEnv "FLARE_TEST_STATUS_WRITE_FAIL_FILE" with
  | none => pure none
  | some f =>
    if !(← System.FilePath.pathExists f) then return none
    let lines := (← IO.FS.readFile f).splitOn "\n"
    match HandoverDrive.SaveSeam.firstFor lines site xs with
    | some (i, z, x) =>
      if z.once then
        -- only the line used goes; the file goes with its last line
        let rest := (lines.zipIdx.filter fun (l, j) => j != i && !l.trim.isEmpty).map (·.1)
        try
          if rest.isEmpty then IO.FS.removeFile f else IO.FS.writeFile f (String.intercalate "\n" rest ++ "\n")
        catch _ => pure ()
      pure (some (z, x))
    | none => pure none

/-- The pods a derived discard goes to besides the entry's own: every non-terminating
    pod of the list that is a copy of the partition (a terminating pod takes its
    pending record with it; other partitions' pods never held one). -/
def discardPodKeys (pods : List Bridge.PodInfo) (st : FlareClusterState) (partition : Nat) : List String :=
  let slaves := match st.partitionMap.find? (fun (i, _) => i == partition) with
    | some (_, part) => part.slaves
    | none => []
  (pods.filter fun p => !p.terminating && slaves.contains p.toNodeKey).map (·.toNodeKey)

/-- `history discard` of the derived handover id `hid` (P-A: no ledger field
    names it) on `keys`, in parallel. True = every one answered with a result
    (`ok`, or a refusal such as `no_pending`: the record is not there); an
    unreadable answer is not a confirmation. The confirmed pods are kept in
    `derivedDiscardRef`; a discard is repeated each tick until it is. -/
def discardDerived (ns hid : String) (keys : List String) : IO Bool := do
  let done := ((← derivedDiscardRef.get).lookup hid).getD []
  let todo := keys.filter fun k => !done.contains k
  if todo.isEmpty then return true
  let rs ← parMap todo fun k => do pure (k, ← podCmdOf k ns (HandoverDrive.discardCmd hid))
  let mut now := done
  for (k, r) in rs do
    let res := r.bind HandoverDrive.historyResult
    IO.eprintln s!"[flare-operator] HISTORY CONTINUATION: discard {hid} on {k}: {res.getD "unreadable"} (derived handover id)"
    -- only an answer that says the record is gone confirms (`failed:*` and an unreadable reply do not)
    if res.any (fun v => v == "discarded" || v == "already" || v == "refused:no_pending" || v == "refused:other_handover") then now := now ++ [k]
  derivedDiscardRef.modify fun l => (hid, now.eraseDups) :: l.filter (·.1 != hid) |>.take 64
  return keys.all now.contains

/-- What one handover pass holds fixed (its arguments, its switches and the refs of its status writes);
    the per-entry stages below take it instead of closing over `runHandovers`' locals. -/
structure HoCtx where
  crName : String
  ns : String
  stateRef : IO.Ref FlareClusterState
  publish : List LeaseView.ScopeEntry → String → IO Bool
  commitPromote : Option (String × String) → FlareClusterState → IO Bool
  route : IO Unit
  renew : IO Bool
  publishTo : List LeaseView.ScopeEntry → String → List String → IO Bool
  leaseName : String
  identity : String
  prewarm : List LeaseView.ScopeEntry → IO Unit
  winCommit : WinCommitReq → IO Bool
  contOn : Bool
  winOn : Bool
  cfg : Handover.Config
  epochRef : IO.Ref Nat
  leaseSeenRef : IO.Ref (Option Bridge.LeaseInfo)
  rebaseRef : IO.Ref (Option Handover.Ledger)
  epochKnownRef : IO.Ref (Option Nat)
  casInFlightRef : IO.Ref (Option Handover.Entry)

/-- Bind the keeper view's window scope to the entries a status write has just made durable (or the
    tick holds now): the window's own fences (V1 publish, status writes, V2 publish) take the view
    from the moment the entry that opens the window is persisted, not at the next 100 ms step. With
    no open entry (one in `demoting` or later, whichever sequence made it) there is no scope and every fence reads the lease. -/
def hoBindWindow (identity : String) (entries : List Handover.Entry) : IO Unit :=
  Bridge.bindWindow identity (hoScopeEntries entries)

/-- What one tick of the fast loop holds fixed while its entries are stepped. -/
structure HoTick where
  now : Nat
  pods : List Bridge.PodInfo
  led : Handover.Ledger
  repairDests : List String
  bound : Nat
  /-- the planned handovers (key, uid) of this pass -/
  planned : List (String × String) := []
  /-- the old masters (key, uid) an unfinished cordon move owns; none = the
      move record is not known yet in this process (nothing is closed as orphaned) -/
  moveOwners : Option (List (String × String)) := none

/-- What the entries of a pass build up (the old `let mut`s of `runHandovers`): the `out` ... `deferredV2`
    fields are the tick's own (reset at its start), the rest live through the pass. -/
structure HoAcc where
  /-- the ledger this tick builds -/
  led : Handover.Ledger := {}
  out : Handover.Ledger := {}
  transit : Bool := false
  sent : Bool := false
  -- the partitions (with start) whose V1 (demote) / V2 (promoting) / V1' (rollback) map this tick commits,
  -- with their start: the master-absent window is logged at the publish
  v1Sent : List (Nat × Nat) := []
  v2Sent : List (Nat × Nat) := []
  vbSent : List (Nat × Nat) := []
  -- (partition, version) the successor was armed for in this tick's
  -- promoting full send (the version the commit carried)
  armedSends : List (Nat × Nat) := []
  -- the promoting full sends of continuations this tick commits, as
  -- (successor, version): the one map a held successor is sent (own sends)
  ownSends : List (String × Nat) := []
  -- (P-A) entries that ended this tick aborted / rolling back after V1: the
  -- records a prepare may have left go under the derived handover id, after
  -- this tick's map is out
  discardDue : List Handover.Entry := []
  -- (B) partitions whose `promoting` write is made after the V2 publish
  deferredV2 : List Nat := []
  -- partitions (with start) whose ROLLBACK map (V1') this process published:
  -- only the time of the close line comes from it. WHETHER the window is still
  -- open is the ledger's (vBack + rbWindowClosed: Handover.rbCloseDue), so a
  -- lost lease / failed API call / restart does not lose it; a close of a
  -- window this process did not open is logged as "resumed" (no duration).
  rbOpen : List (Nat × Nat) := []
  -- close lines of this tick: logged only once the ledger that records them
  -- is persisted (pendingCloseRef carries them over a failed save)
  closeLines : List String := []
  lastTargeted : Nat := 0
  -- the window's next step (V2) follows the seal at once: no sleep, no pod
  -- listing between them (the pods read at the start of the pass stand)
  immediate : Bool := false
  -- the continuation's V1 was confirmed: the next tick starts without the
  -- loop's 100 ms sleep (the pod list is still read again, as for any tick)
  skipSleep : Bool := false
  -- the window's own clock (log only): when the seal finished, and the V1
  -- publish's duration, to attribute what lies between V1 and V2
  sealedAtMs : Option Nat := none
  v1PubMs : Nat := 0
  sealMs : Nat := 0
  routed : Bool := false

/-- What the reads of one entry's tick head decided (immutable for the rest of its step). -/
structure HoRd where
  st : FlareClusterState
  oldSameProcess : Bool
  succOut : Option String
  oldOut : Option String
  succPod : Option Bridge.PodInfo
  succCls : PromotionEvidence.Class
  succEligible : Bool
  succR3 : Bool
  succBinding : Option String
  obs : Handover.Obs

/-- The entry as its step moves it: `e` the entry, `e1` its step result, `act` what is done with the map,
    and the phase / time the phase-change line reports where the step ends. -/
structure HoStep where
  e : Handover.Entry
  e1 : Handover.Entry
  act : Handover.Action
  loggedPhase : Handover.Phase
  loggedPhaseMs : Nat


set_option maxRecDepth 2048 in
-- The status write of a continuation phase (design addendum 3 §1): CAS
-- BEFORE the send, with the lease bound (heldUntil − now ≥ 4 s + 1 s; the
-- CAS is cut at min(4 s, heldUntil − now − 1 s)), the entry stamped with
-- this leader's epoch (the lease's transitions), and — after the answer —
-- the lease re-checked (still the holder, same epoch, time left). Any
-- failure, refusal or unknown outcome = false = nothing is sent this tick;
-- the next tick reads the status again (the CAS is idempotent).
-- the unknown outcome of a CAS (a timeout, or the call deadline) is read back and resolved
-- before the step goes on (condition 2): landed = the write was done and its reply was lost;
-- not landed = it was not (or a later write replaced it). Either way nothing is sent in this
-- tick for it, and the stored ledger is what the next tick starts from.
def hoResolveUnknownWrite (hc : HoCtx) (l : Handover.Ledger) (x : Handover.Entry) (why : String) : IO Unit := do
  let crName := hc.crName
  let ns := hc.ns
  let rebaseRef := hc.rebaseRef
  let stored? ← match ← WindowApiLog.bounded "ledger read-back (unknown CAS)" (Except.error "deadline") (Bridge.readHandovers crName ns) with
    | .ok (some st) => pure (some st)
    | .ok none => pure (some ({} : Handover.Ledger))
    | .error _ => pure none
  match HandoverDrive.resolveUnknown stored? x with
  | .unreadable =>
    handoverDirtyRef.set true
    IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the {x.phase} write's outcome is unknown ({why}) and the ledger could not be read back; nothing is sent, the next tick reads it again"
  | r =>
    if let some st := stored? then
      handoverDurableRef.set st
      if r == .notLanded then rebaseRef.modify fun rb => some (HandoverDrive.rebaseLedger st (rb.getD l) x)
    IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the {x.phase} write's outcome was unknown ({why}); read back: {if r == .landed then "it landed (the reply was lost)" else "it did not land"}; nothing is sent in this tick"

set_option maxRecDepth 2048 in
def hoCasSaveInner (hc : HoCtx) (l : Handover.Ledger) (x : Handover.Entry) : IO Bool := do
  let crName := hc.crName
  let ns := hc.ns
  let leaseName := hc.leaseName
  let identity := hc.identity
  let epochRef := hc.epochRef
  let leaseSeenRef := hc.leaseSeenRef
  let rebaseRef := hc.rebaseRef
  let epochKnownRef := hc.epochKnownRef
  let casInFlightRef := hc.casInFlightRef
  let no := fun (why : String) => do
    IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: {why}; the {x.phase} step is NOT taken this tick"
    pure false
  -- the lease proof BEFORE the CAS, in this order: (1) the lease keeper's view (LeaseView: bound
  -- to this process, the Lease UID, the holder and the epoch, extended only by a renew's
  -- response counted from its send time) while it shows more than the CAS's whole bound + the
  -- API upper bound + skew + margin and, once this window wrote, the epoch of its earlier writes;
  -- (2) the reading the previous write of this tick left, its read started less than 1.5 s ago
  -- (the time left is leaseRemainingAt: the floor's +1 s and the time since the read was started
  -- are taken off); (3) a fresh read (fail closed when it cannot be read). A view that does not
  -- stand (unproven, lost, too old, a test seam) = (2)/(3), as before.
  let t0 ← IO.monoMsNow
  let seen ← leaseSeenRef.get
  let knownEp ← epochKnownRef.get
  let sig ← Sigterm.requested
  -- the view proves only for the handover this write is of, at the phase it is durable in
  let durableEntries := (← handoverDurableRef.get).entries.filter (·.partition == x.partition)
  let caller := hoScopeEntries durableEntries
  let viewBefore ← Bridge.leaseViewCasBefore identity caller knownEp
  -- the reading stands in only while this operator holds, the epoch is the one the window's
  -- writes were made under, and the time left (minus skew and margin) exceeds the CAS bound
  let l1r : Option (Except String Bridge.LeaseInfo) ← match viewBefore with
    | some _ => pure none
    | none =>
      match seen with
      | some li =>
        let remSeen := HandoverDrive.leaseRemainingAt li.leaseDurationSeconds li.ageSeconds li.startedMs t0
        if LeaseKeeper.mayAct sig
            && HandoverDrive.leaseReuseAllowed identity li.holderIdentity li.expired knownEp li.transitions remSeen
        then pure (some (Except.ok li))
        else some <$> Bridge.getLease leaseName ns
      | none => some <$> Bridge.getLease leaseName ns
  leaseSeenRef.set none
  -- what the lease proves for this write: the leader epoch and the CAS's bound (s), or why not
  let proof : Except String (Nat × Nat) :=
    match viewBefore, l1r with
    | some (e, _), _ => .ok (e, HandoverDrive.casMaxBoundSec)
    | none, some (.error err) => .error s!"the lease could not be read ({err})"
    | none, some (.ok l1) =>
      let rem : Int := HandoverDrive.leaseRemainingAt l1.leaseDurationSeconds l1.ageSeconds l1.startedMs t0
      if l1.holderIdentity != identity || l1.expired then .error "this operator does not hold the lease"
      else match HandoverDrive.casBound rem with
        | none => .error s!"the lease has {rem} s left, less than the {HandoverDrive.casMarginSec} s the status write needs"
        | some bound => .ok (l1.transitions, bound)
    | none, none => .error "the lease could not be read"
  match proof with
  | .error why => no why
  | .ok (ep, bound) =>
      do
        -- the ledger ranks leaders by the monotone leadership generation; `ep` (the Lease's
        -- transitions) stays the tenure the lease checks compare
        let lep ← Bridge.ledgerEpochNow ep
        let stamp := fun (y : Handover.Entry) => if HandoverDrive.guarded true y then { y with leaderEpoch := lep } else y
        casInFlightRef.set (some (stamp x))
        let casRes ← Bridge.casHandovers crName ns (stamp x) { entries := l.entries.map stamp } lep bound
        casInFlightRef.set none
        match casRes with
        | .error err =>
          if HandoverDrive.casOutcomeUnknown err then hoResolveUnknownWrite hc l (stamp x) err
          -- a window entry's write is refused when the ledger's generation
          -- moved on: re-read it (never a blind retry) and, when it is larger
          -- than this entry's, this leader is superseded and stops
          if x.gen > 0 then
            match ← Bridge.readFenceGen crName ns with
            | .ok (stored, _) =>
              match WindowProto.fencedByOwn x.gen stored (← windowGenRef.get) with
              | .mine => pure ()
              | .superseded _ =>
                windowSuperseded s!"the ledger's generation is {stored}, this entry's {x.gen}"
              | .notPersisted _ =>
                -- not a newer leader: the object lost the generation
                let why := s!"the ledger's generation is {stored}, this entry's {x.gen}: the generation is not kept"
                windowLedgerBrokenRef.set (some why)
                windowGenRef.set 0
                Bridge.configMapFenceGenRef.set 0
                IO.eprintln s!"[flare-operator] CRITICAL: WINDOW: {why}; the window is NOT used by this process"
            | .error _ => pure ()
          -- a refused write: the in-memory entry is not what the ledger
          -- holds. The stored ledger is read again and the tick ends with
          -- the stored entry (attempt numbering and phase follow it), not
          -- with the entry this process kept (E2E 48923547627)
          if HandoverDrive.refusalMeansStale err then
            match ← Bridge.readHandovers crName ns with
            | .ok (some stored) =>
              -- what the API server holds, as just read
              handoverDurableRef.set stored
              rebaseRef.modify fun r => some (HandoverDrive.rebaseLedger stored (r.getD l) x)
              IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the write was refused; the entry is taken from the stored ledger (stored: {(Handover.find? stored x.partition).map fun s => s!"attempt {s.attempt}, {s.phase}, generation {s.gen}"}; kept in memory: attempt {x.attempt}, {x.phase}, generation {x.gen})"
            | _ => pure ()
          no s!"the status was not written ({err})"
        | .ok _ =>
          -- TEST SEAM (FLARE_TEST_CAS_AFTER_HOLD_FILE, unset in production): the CAS answered; the
          -- write holds for the ms the file names before the lease is checked (a takeover, a
          -- keeper that stops or fails, or an expiry in between)
          if let some f ← IO.getEnv "FLARE_TEST_CAS_AFTER_HOLD_FILE" then
            if ← System.FilePath.pathExists f then
              let ms := ((← IO.FS.readFile f).trim.toNat?).getD 0
              IO.eprintln s!"[flare-operator] TEST SEAM: the status write's lease check after the CAS held {ms}ms (FLARE_TEST_CAS_AFTER_HOLD_FILE)"
              IO.sleep ms.toUInt32
          -- the lease proof AFTER the CAS: the view still stands for the next side effect (its
          -- bound + the API upper bound + skew + margin) at the same epoch and Lease UID as
          -- before the CAS; otherwise the lease is read as before and that answer decides
          let kept ← match viewBefore with
            | some pb => Bridge.leaseViewCasKept identity caller pb
            | none => pure false
          if kept then
            epochRef.set ep
            epochKnownRef.set (some ep)
            handoverDurableRef.set { entries := l.entries.map stamp }
            handoverDirtyRef.set false
            pure true
          else
          match ← Bridge.getLease leaseName ns with
          | .error err => no s!"the lease could not be confirmed after the write ({err})"
          | .ok l2 =>
            if HandoverDrive.leaseKept identity l2.holderIdentity l2.expired ep l2.transitions
                (HandoverDrive.leaseRemainingAt l2.leaseDurationSeconds l2.ageSeconds l2.startedMs (← IO.monoMsNow)) then
              epochRef.set ep
              epochKnownRef.set (some ep)
              leaseSeenRef.set (some l2)
              -- confirmed: the ledger the API server holds is this one
              handoverDurableRef.set { entries := l.entries.map stamp }
              -- the confirmation after the write also serves the publishes
              -- and the history write that follow within 1.5 s
              Bridge.rememberLease identity l2
              handoverDirtyRef.set false
              pure true
            else no "the lease or the leader epoch changed while the status was written"

set_option maxRecDepth 2048 in
-- inside the window the write (lease read, CAS, lease read) has the call deadline;
-- past it the step is not taken, as for a refused write. A CAS that was sent and
-- did not answer by then is an unknown outcome: it is read back and resolved here,
-- before the caller goes on (the call itself is left to finish; its `test` op
-- refuses a late landing over a later write)
def hoCasSave (hc : HoCtx) (l : Handover.Ledger) (x : Handover.Entry) : IO Bool := do
  let casInFlightRef := hc.casInFlightRef
  casInFlightRef.set none
  let r ← WindowApiLog.bounded "status write (CAS)" false (hoCasSaveInner hc l x)
  if !r then
    if let some w ← casInFlightRef.get then
      casInFlightRef.set none
      hoResolveUnknownWrite hc l w "the call deadline passed before the CAS answered"
  pure r

set_option maxRecDepth 2048 in
-- V2 promotes an existing copy: it goes through the pass's promotion
-- commit (fresh evidence, pod identity, the authoritative-history
-- intent persisted before the map). A refused V2 is not retried
-- blindly: before promoting the handover rolls back to the old master
-- (or, with the old master gone, leaves the partition to the failover
-- rules).
-- DURABILITY: a map is committed only after the ledger holds the phase
-- that asks for it (its version is recorded afterwards; a restart in
-- between finds the phase with no version and sends the map again).
-- Not saved = nothing committed this tick: the entry stays as it was.
-- (`led`: the tick's ledger, `out`: the entries stepped so far in this tick)
def hoDurable (hc : HoCtx) (led out : Handover.Ledger) (x : Handover.Entry) : IO Bool :=
  stepTimed s!"HANDOVER p{x.partition}" s!"status write ({x.phase}{if x.v2.isSome then ", V2 recorded" else ""})" do
  let crName := hc.crName
  let ns := hc.ns
  let contOn := hc.contOn
  -- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, unset in production;
  -- see HandoverDrive.SaveSeam): the write of one phase is reported as
  -- failed, either after it was performed (ambiguous) or without it
  let seam ← statusWriteSeam .act [x]
  let (doWrite, seamOk) := HandoverDrive.SaveSeam.outcome (seam.map (·.1)) x
  let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
    y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
  if !seamOk then
    if doWrite then
      -- performed, the answer lost: the operator does not know it is there
      let known ← handoverDurableRef.get
      let _ ← (if HandoverDrive.guarded contOn x then hoCasSave hc l x else do
        let r ← WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
        pure r.toBool)
      handoverDurableRef.set known
    handoverDirtyRef.set true
    IO.eprintln s!"[flare-operator] TEST SEAM: the {x.phase} status write of p{x.partition} {if doWrite then "was performed and is reported as failed (ambiguous)" else "is refused (unpersisted)"} (FLARE_TEST_STATUS_WRITE_FAIL_FILE); its {x.phase} step is NOT taken this tick"
    pure false
  else
  if HandoverDrive.guarded contOn x then do
    let ok ← hoCasSave hc l x
    if ok then hoBindWindow hc.identity l.entries
    pure ok
  else
  -- TEST SEAM (FLARE_TEST_HANDOVER_SAVE_FAIL_FILE, unset in
  -- production): while the named file exists in this container, the
  -- save fails as an API error would (node-ops-switch-*-savefail)
  let seamFail ← match ← IO.getEnv "FLARE_TEST_HANDOVER_SAVE_FAIL_FILE" with
    | some f => System.FilePath.pathExists f
    | none => pure false
  let saved ← if seamFail then pure (Except.error "TEST SEAM: FLARE_TEST_HANDOVER_SAVE_FAIL_FILE is present")
    else WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
  match saved with
  | .ok _ =>
    handoverDurableRef.set l
    handoverDirtyRef.set false
    pure true
  | .error err =>
    handoverDirtyRef.set true
    IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the ledger could not be saved ({err}); its {x.phase} map is NOT committed this tick"
    pure false

set_option maxRecDepth 2048 in
-- the ledger is saved; the close lines it records are logged after the
-- save only (a failed save keeps them for the next successful one; if the
-- process is gone by then, the persisted ledger still says "open" and the
-- resuming process logs the close — once either way)
def hoPersist (hc : HoCtx) (l : Handover.Ledger) : IO Bool := do
  let crName := hc.crName
  let ns := hc.ns
  let contOn := hc.contOn
  let casSave := hoCasSave hc
  -- TEST SEAM (FLARE_TEST_STATUS_WRITE_FAIL_FILE, `tickend`): the tick's own
  -- write (the one that carries an entry the write before its act could
  -- not, and the one after a V2 publish) is reported as failed, performed
  -- (ambiguous) or not
  let seam ← statusWriteSeam .tickEnd l.entries
  let doWrite := match seam with
    | some (z, x) => (HandoverDrive.SaveSeam.outcome (some z) x).1
    | none => true
  let known ← handoverDurableRef.get
  let saved ← if !doWrite then pure (Except.error "TEST SEAM: the tick-end write is refused (unpersisted)")
    else do
      -- a ledger with a continuation entry is saved by the guarded CAS
      let r ← match l.entries.find? (HandoverDrive.guarded contOn) with
        | some gx => do
          let ok ← casSave l gx
          pure (if ok then (Except.ok () : Except String Unit) else .error "the guarded status write did not complete")
        | none => do
          let w ← WindowApiLog.bounded "status write" (.error "deadline") (Bridge.writeHandovers crName ns l)
          if let .ok _ := w then handoverDurableRef.set l
          pure w
      match seam with
      | some (z, x) =>
        handoverDurableRef.set known
        IO.eprintln s!"[flare-operator] TEST SEAM: the tick-end write of the ledger (entry p{x.partition} {x.phase}{if x.v2.isSome then ", V2 recorded" else ""}) was performed and is reported as failed (ambiguous) (FLARE_TEST_STATUS_WRITE_FAIL_FILE, tickend)"
        pure (Except.error "TEST SEAM: the tick-end write is reported as failed (ambiguous)")
      | none => pure r
  if !doWrite then
    if let some (_, x) := seam then
      IO.eprintln s!"[flare-operator] TEST SEAM: the tick-end write of the ledger (entry p{x.partition} {x.phase}{if x.v2.isSome then ", V2 recorded" else ""}) is refused (unpersisted) (FLARE_TEST_STATUS_WRITE_FAIL_FILE, tickend)"
  match saved with
  | .ok _ =>
    handoverDirtyRef.set false
    hoBindWindow hc.identity l.entries
    let pend ← pendingCloseRef.modifyGet fun p => (p, [])
    for ln in pend do IO.eprintln ln
    pure true
  | .error e =>
    handoverDirtyRef.set true
    IO.eprintln s!"[flare-operator] WARNING: could not persist the handover ledger ({e}); will retry: {l.summary}"
    pure false

set_option maxRecDepth 2048 in
-- the 100 ms window: a running window handover whose generation this
-- process did not win is classified by a taking-over leader first
-- (design §5.2); it waits (kept as it is) until the takeover can run
-- the write-ahead entry of a re-handover whose open never completed (a
-- crash or a lost write between the entry and the open): the records may be
-- open under its hid on the nodes — discarded by that hid, then the next
-- attempt (a fresh hid) is written ahead and opened
-- (stage 1 of an entry's step: the window's write-ahead and takeover; none = the entry is done for this tick)
def hoTakeover (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (e : Handover.Entry) : IO (HoAcc × Option Handover.Entry) := do
  let crName := hc.crName
  let ns := hc.ns
  let stateRef := hc.stateRef
  let leaseName := hc.leaseName
  let identity := hc.identity
  let winCommit := hc.winCommit
  let contOn := hc.contOn
  let now := tk.now
  let pods := tk.pods
  let led := tk.led
  let mut out := ac.out
  let mut transit := ac.transit
  let casSave := hoCasSave hc
  let e ← if contOn && WindowProto.writeAheadOnly e (← windowGenRef.get) && !(← handoverDirtyRef.get) then do
      IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: the entry was written ahead of a window that never completed; its records are discarded by this hid and the partition is handed over again"
      let persistWA := fun (x : Handover.Entry) => do
        let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
          y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
        casSave l x
      match ← windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e.hid}" e e.gen now pods e.successor winCommit persistWA with
      | some ew => pure ew
      | none =>
        out := { entries := out.entries ++ [e] }
        transit := true
        return ({ ac with out := out, transit := transit }, none)
    else pure e
  let e ← if contOn && WindowProto.needsTakeover e (← windowGenRef.get) then do
      -- The takeover starts from the STORED entry, never from the
      -- in-memory one of a superseded attempt (E2E 48931725721: memory
      -- attempt 2 over the stored attempt 1 made the takeover's attempt 3 a
      -- jump the CAS refused). The stored ledger is read now; unreadable =
      -- asked again next tick.
      let base? ← match ← Bridge.readHandovers crName ns with
        | .ok (some stored) =>
          match Handover.find? stored e.partition with
          | some sx =>
            let b := HandoverDrive.rebaseOnStored sx e
            if b.attempt != e.attempt || b.phase != e.phase then
              IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover starts from the stored entry (attempt {sx.attempt}, {sx.phase}, generation {sx.gen}), not the one kept in memory (attempt {e.attempt}, {e.phase}, generation {e.gen})"
            pure (some b)
          | none => pure (some e)
        | .ok none => pure (some e)
        | .error err =>
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover waits (the stored ledger could not be read: {err.take 200})"
          pure none
      let some e := base?
        | out := { entries := out.entries ++ [e] }
          transit := true
          return ({ ac with out := out, transit := transit }, none)
      let persistWA := fun (x : Handover.Entry) => do
        let l : Handover.Ledger := { entries := out.entries ++ [x] ++ (led.entries.filter fun y =>
          y.partition != x.partition && !(out.entries.any (·.partition == y.partition))) }
        casSave l x
      -- a stored write-ahead entry of this leader's generation (its open never
      -- completed): no takeover to win, its records go by its hid
      let res ← if WindowProto.writeAheadOnly e (← windowGenRef.get) then
          windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e.hid}" e e.gen now pods e.successor winCommit persistWA
        else windowTakeover crName ns identity leaseName e pods now winCommit persistWA
      match res with
      | some e0' =>
        -- the V2 a superseded attempt committed to the live map (its write
        -- was refused: the stored entry is still demoting) is this entry's V2
        let stNow ← stateRef.get
        let e' := WindowProto.adoptLiveV2 e0' stNow.nodeMapVersion
          ((stNow.lookupNode e0'.successor).any (·.role == FlareRole.Master))
        if e'.v2 != e0'.v2 then
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition} {e.hid}: the live map v{stNow.nodeMapVersion} already promotes {e'.successor} (the V2 of the superseded attempt): the takeover goes on with the sealed record and records it as V2; no new window, no abort"
        -- The takeover's result (the adopted old UID, the re-handover's
        -- next attempt) is written BEFORE the tick goes on: the ledger's
        -- CAS follows the stored entry one step at a time, and the tick
        -- can take a second step (a refused promotion re-handovers again)
        -- before its first write (E2E 48913416964: stored attempt 1,
        -- proposed attempt 3). Not written: the entry stays as stored,
        -- the takeover is asked again next tick.
        if WindowProto.takeoverResultNeedsWrite e e' || WindowProto.takeoverGoOnNeedsWrite e e' then
          let l : Handover.Ledger := { entries := out.entries ++ [e'] ++ (led.entries.filter fun y =>
            y.partition != e'.partition && !(out.entries.any (·.partition == y.partition))) }
          if ← casSave l e' then pure e'
          else
            IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover's result (attempt {e.attempt} -> {e'.attempt}, generation {e.gen} -> {e'.gen}) was not written; the entry stays as stored, the takeover is asked again next tick"
            out := { entries := out.entries ++ [e] }
            transit := true
            return ({ ac with out := out, transit := transit }, none)
        else if WindowProto.takeoverGoesOn e' (← windowGenRef.get) then pure e'
        else
          -- a result that kept the entry's older generation (a halt): the
          -- ordinary steps would send window operations under it to nodes
          -- that hold this leader's own — asked again next tick
          IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the takeover is not decided this tick ({e'.reason}); the entry stays as stored"
          out := { entries := out.entries ++ [e] }
          transit := true
          return ({ ac with out := out, transit := transit }, none)
      | none =>
        out := { entries := out.entries ++ [e] }
        transit := true
        return ({ ac with out := out, transit := transit }, none)
    else pure e
  return ({ ac with out := out, transit := transit }, some e)

set_option maxRecDepth 2048 in
-- the old master's pod is still the one the handover started with: a
-- pod replaced under the same name is another process (its counters and
-- its copy are not the old master's)
-- (stage 2: true = the entry is dropped / closed, nothing more is done for it this tick)
def hoDropCheck (hc : HoCtx) (tk : HoTick) (st : FlareClusterState) (e : Handover.Entry) (oldSameProcess : Bool) : IO Bool := do
  let ns := hc.ns
  let winCommit := hc.winCommit
  let contOn := hc.contOn
  let pods := tk.pods
  -- an aborted handover stays as a marker until its old master's pod is
  -- gone (the one-map drain takes over; no second handover is started for it)
  if e.phase == .aborted && !oldSameProcess then
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} closed: the old master {e.oldMaster} is gone"
    let _ ← winCommit (.drop e.partition e.successor)
    -- (P-A) the records a prepare of this attempt may have left go
    if HandoverDrive.derivedDiscardDue contOn e then
      let _ ← discardDerived ns (HandoverDrive.derivedHid e) (HandoverDrive.derivedDiscardTargets e (discardPodKeys pods st e.partition))
    return true
  -- still `requested` and the old master's pod is gone or replaced: the
  -- failover of this pass decides, with the successor no longer held
  if Handover.requestedOldGone e oldSameProcess then
    let sent := if e.v1.isNone then "before a map was sent" else "before the handover started again after its demote (V1 was sent)"
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} dropped: the old master {e.oldMaster} is gone {sent}; the failover decides and {e.successor} is no longer held"
    return true
  -- the one-map drain took it before a map was sent
  if e.phase == .requested && (st.lookupNode e.oldMaster).any (·.role == FlareRole.Proxy) then
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} dropped: {e.oldMaster} was drained without it"
    return true
  -- no map sent yet (`v1` unset) and the map no longer names the old master
  -- the partition's Active master (re-registered as a slave by a replaced pod,
  -- removed): the failover decides
  if Handover.requestedOldNotMaster e (Handover.activeMasterIn st) then
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} dropped: the map no longer names {e.oldMaster} the partition's Active master before a map was sent; the failover decides and {e.successor} is no longer held"
    return true
  -- an aborted handover nobody retries (not Terminating, not planned, no
  -- cordon move owns it — e.g. a rolling one whose plan was lost with a
  -- restart) is closed: it kept rolling busy and the old master held for
  -- ever. Not before the previous attempt's pending record can no longer
  -- meet a new attempt (P-A, the retry's own rule, with no confirmation)
  if let some owners := tk.moveOwners then
    let terminating := pods.any fun p => e.isOldPod p.toNodeKey p.uid && p.terminating
    let planned := tk.planned.any fun (k, u) => e.isOldPod k u
    let moveOwned := owners.any fun (k, u) => e.isOldPod k u
    if Handover.orphanedRetry hc.cfg e terminating planned moveOwned tk.now
        && HandoverDrive.nextAttemptMayStart hc.cfg e false tk.now then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} closed: the aborted handover of {e.oldMaster} (attempt {e.attempt}: {e.reason}) is not retried (the pod is not Terminating, the handover is not planned and no cordon move owns it); {e.oldMaster} stays the master"
      let _ ← winCommit (.drop e.partition e.successor)
      if HandoverDrive.derivedDiscardDue contOn e then
        let _ ← discardDerived ns (HandoverDrive.derivedHid e) (HandoverDrive.derivedDiscardTargets e (discardPodKeys pods st e.partition))
      return true
  return false

set_option maxRecDepth 2048 in
-- (stage 3: the tick head's reads and the observation; none = the entry's successor was replaced, ticks again)
def hoReads (hc : HoCtx) (tk : HoTick) (st : FlareClusterState) (ac : HoAcc) (e : Handover.Entry) (oldSameProcess : Bool) : IO (HoAcc × Option HoRd) := do
  let ns := hc.ns
  let leaseName := hc.leaseName
  let identity := hc.identity
  let contOn := hc.contOn
  let leaseSeenRef := hc.leaseSeenRef
  let epochKnownRef := hc.epochKnownRef
  let now := tk.now
  let pods := tk.pods
  let repairDests := tk.repairDests
  let mut out := ac.out
  let mut transit := ac.transit
  -- the two reads are independent and each is a kubectl exec (seconds
  -- under load): they run side by side, the tick pays for one
  -- (committingReplicas asks nothing of the old master's own counters:
  -- its terminating pod's exec is not paid for in every tick of the wait)
  -- the lease the entry's status writes will check is read beside them
  -- (a write that finds no reading < 1.5 s old reads it itself; none while the keeper's view stands)
  let leaseTask ← if HandoverDrive.leasePrefetch contOn e
      -- the keeper's view stands for the write's lease proof (LeaseView): no reading is needed
      && (← Bridge.leaseViewCasBefore identity (← hoCaller e) (← epochKnownRef.get)).isNone
      && !(← do
        -- a reading the write would reuse needs no second one beside the reads
        match ← leaseSeenRef.get with
        | some li => pure (HandoverDrive.leaseReuseAllowed identity li.holderIdentity li.expired (← epochKnownRef.get) li.transitions
            (HandoverDrive.leaseRemainingAt li.leaseDurationSeconds li.ageSeconds li.startedMs (← IO.monoMsNow)))
        | none => pure false) then
      some <$> IO.asTask (prio := .dedicated) (Bridge.getLease leaseName ns)
    else pure none
  -- a window entry that waits for its V2 commit (promoting, V2 not yet
  -- recorded) needs no reading of the old master: the step reads nothing
  -- of it (the old master was fenced and drained by `windowSeq`, whose
  -- reports are the evidence), and its terminating pod's answer is the
  -- slow one (a direct read that times out falls back to an exec)
  let oldRead := !(e.phase == .committingReplicas || (e.phase == .promoting && e.gen > 0 && e.v2.isNone))
  let tHead0 ← IO.monoMsNow
  -- a draining entry's pre-forward evidence compares the successor's unanswered
  -- age with the old master's process age: the successor is read FIRST and the
  -- old master after it, so the two readings can only differ toward "not
  -- retired" (`PreFwd.orderedReads`). Every other phase reads them side by side.
  let sequential := e.phase == .draining
  let oldTask ← if sequential then pure none else do
    let t ← IO.asTask (prio := .dedicated) (if oldRead then podStatsOf e.oldMaster ns else pure (none : Option String))
    pure (some t)
  let succOut ← if e.phase == .promoting && e.gen > 0 && e.v2.isNone then
      stepTimed s!"WINDOW p{e.partition}" "read: the successor before the V2 commit" (podStatsOf e.successor ns)
    else podStatsOf e.successor ns
  let oldOut ← match oldTask with
    | some t => match t.get with
      | .ok o => pure o
      | .error _ => pure none
    | none => if oldRead then podStatsOf e.oldMaster ns else pure none
  if e.phase == .demoting && e.gen == 0 then
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} step tick head reads (old master and successor stats, side by side; the first tick after V1): {(← IO.monoMsNow) - tHead0} ms"
  if let some lt := leaseTask then
    if let .ok (.ok li) := lt.get then leaseSeenRef.set (some li)
  let mut versions : List (String × Option Nat) := []
  -- every pod's version is needed only to confirm a promote or rollback
  let needAll := (e.phase == .promoting && !(e.gen > 0 && e.v2.isNone)) || e.phase == .aborted || e.phase == .rollingBack
  for p in pods do
    if p.ip.isEmpty || !needAll then continue
    let o ← if p.toNodeKey == e.oldMaster then pure oldOut
            else if p.toNodeKey == e.successor then pure succOut
            else podStatsOf p.toNodeKey ns
    versions := versions ++ [(p.toNodeKey, o.bind (statNat · "node_map_version"))]
  let succPod := pods.find? (·.toNodeKey == e.successor)
  -- history continuation: each prepared replica read fresh and bound
  -- (addendum 3 §2): committed only with the same binding, no pending,
  -- epoch = toEpoch, master_id and a map version ≥ V2
  let mut contReads : List (String × HandoverDrive.Reading) := []
  if contOn && e.phase == .committingReplicas then
    for (k, _) in e.prepared do
      contReads := contReads ++ [(k, ← contReading pods k ns)]
  -- R3 / SAF-08: the successor is judged by the promotion path's own
  -- classification (markers, history, map and pod; review of ba85535:
  -- not just the R3 key), and only `eligible` may start a demote; the
  -- binding (pod, process, copy) must be complete — a pre-R3 or
  -- pre-copy-identity flared cannot prove it is the same copy at the
  -- commit, so it is never handed over losslessly (fail closed)
  let succCls ← if e.phase == .requested then handoverSuccessorClass st e.successor succOut
    else pure (PromotionEvidence.Class.unknown "not read after the demote")
  -- a handover started again after its demote (the old master's pod is
  -- terminating: no V1', V1 stays) has only the old master's Master/Down
  -- placeholder in the map: no copy can read `eligible` against it. The
  -- successor is then accepted on the barrier's evidence (its WAL cursor
  -- is the old master's last sequence, same epoch and master_id, nothing
  -- in flight) and the handover's own class rule, never on `eligible`
  let redemoted := e.phase == .requested && e.v1.isSome && e.gen == 0
  let redemoteWhy : Option String ← if !redemoted || succCls == .eligible then pure none else do
    let sts := (succOut.map PromotionEvidence.parseStats).getD {}
    let src : HistoryContinuation.SourceObs := {
      latestSeq := oldOut.bind (statNat · "rocksdb_latest_sequence_number"),
      epoch := oldOut.bind (statStr · "rocksdb_source_epoch"),
      masterId := oldOut.bind (statStr · "rocksdb_master_id"),
      boot := oldOut.bind (statNat · "reconstruction_boot_id") }
    let fs := succOut.bind (statStr · "repl_follow_state")
    let bnd := contBinding pods e.successor succOut
    let readyK := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
    let r : HistoryContinuation.ReplicaObs := {
      key := e.successor, bindingAtStart := bnd, bindingNow := bnd,
      cursor := succOut.bind (statNat · "rocksdb_repl_last_lsn"), followState := fs,
      needsRebuild := fs == some "needs_rebuild",
      epoch := succOut.bind (statStr · "rocksdb_source_epoch"), masterId := succOut.bind (statStr · "rocksdb_master_id"),
      inFlightFromOld := oldOut.bind (statDest · "proxy_write_in_flight" e.successor),
      activeSlave := (st.lookupNode e.successor).any fun n =>
        n.role == FlareRole.Slave && n.partition == Int.ofNat e.partition && n.state == FlareState.Active,
      ready := readyK.contains e.successor, r3Eligible := PromotionEvidence.handoverCommitAllows succCls,
      partialCopy := sts.copyPartial == some 1, quarantined := sts.quarantined == some 1,
      repairPending := repairDests.contains e.successor }
    pure (HandoverDrive.redemoteWhy e (PromotionEvidence.handoverCommitAllows succCls) src r)
  let succR3 := succCls == .eligible || (redemoted && redemoteWhy.isNone)
  let succBinding := match succPod, succOut with
    | some sp, some out =>
      let b := PromotionEvidence.bindingOf (some sp.uid) (some out)
      if b.complete then some (handoverBinding b) else none
    | _, _ => none
  let readyNow := (pods.filter fun p => p.ready && !p.terminating).map Bridge.PodInfo.toNodeKey
  let succEligible := (Handover.successorCandidates st [e.successor] (Int.ofNat e.partition) e.oldMaster
    readyNow repairDests).contains e.successor
  let unsentV2s ← v2UnsentRef.get
  let obs : Handover.Obs := {
    nowMs := now, successorEligible := succEligible, oldSameProcess,
    oldMapVersion := oldOut.bind (statNat · "node_map_version"),
    oldBoot := oldOut.bind (statNat · "reconstruction_boot_id"),
    inFlightToSuccessor := oldOut.bind (statDest · "proxy_write_in_flight" e.successor),
    droppedToSuccessor := oldOut.bind (statDest · "proxy_write_dropped" e.successor),
    failedToSuccessor := oldOut.bind (statDest · "proxy_write_failed" e.successor),
    preFwd := ← preFwdEvidence succOut oldOut e.oldMaster e.successorBinding e.v1 sequential,
    entryVersions := versions,
    successorOwnRole := succOut.bind (statStr · "own_role"),
    successorR3 := succR3,
    successorBinding := succBinding,
    committedKeys := HandoverDrive.committedKeys e contReads,
    zeroCommitProven := HandoverDrive.zeroProven e contReads,
    -- a complete reply with the binding the demote recorded (addendum 4)
    successorAlive := !e.successorBinding.isEmpty && succBinding == some e.successorBinding
      && (succOut.map statsReplyComplete).getD false,
    successorEpoch := succOut.bind (statStr · "rocksdb_source_epoch"),
    v2Unsent := match e.v2 with
      | some v2 => unsentV2s.contains (e.partition, v2)
      | none => false }
  -- still requested and this successor is not accepted now: another
  -- Active slave the precheck accepts takes its place (nothing was sent)
  if e.phase == .requested && (!succEligible || !succR3 || succBinding.isNone) then
    if let some (_, part) := st.partitionMap.find? (fun (i, _) => i == e.partition) then
      if let some alt ← pickHandoverSuccessor st part (Int.ofNat e.partition) e.oldMaster pods repairDests ns then
        if alt != e.successor && (← handoverSuccessorOk st alt ((pods.find? (·.toNodeKey == alt)).map (·.uid) |>.getD "") (← podStatsOf alt ns)) then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: successor {e.successor} is not accepted now ({succCls.label}); {alt} is, and takes its place"
          out := { entries := out.entries ++ [{ e with successor := alt }] }
          -- the fast loop ticks again at once (the new successor is ready)
          transit := true
          return ({ ac with out := out, transit := transit }, none)
  let mut heldMsg : Option String := none
  if e.phase == .requested && !succEligible then
    -- not even a candidate (replaced, not Ready, repair pending, not an
    -- Active slave) and no other slave accepted (the re-pick above):
    -- logged like the drain's own safe stop (CI 40858711976, copy-identity 13)
    heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} is not an Active, Ready slave without a pending repair and no other slave is accepted; the master is kept (no demote)"
  else if redemoted && succEligible && !succR3 then
    heldMsg := some s!"[flare-operator] HANDOVER p{e.partition}: started again after the demote (old master {e.oldMaster} is terminating, V1 stays, no rollback map): {e.successor} reads {succCls.label} and is not accepted yet: {redemoteWhy.getD "?"}"
  else if e.phase == .requested && succEligible && !succR3 then
    heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} reads {succCls.label}; the master is kept (no demote) until it reads eligible"
  else if e.phase == .requested && succEligible && succBinding.isNone then
    heldMsg := some s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: draining master {e.oldMaster} has NO promotable successor yet — {e.successor} does not report a complete identity (pod UID, boot id, copy id); no lossless handover without it"
  -- logged once per change of the reason, per partition
  let prevHeld := ((← handoverHeldLogRef.get).lookup e.partition)
  match heldMsg with
  | some m =>
    if prevHeld != some m then
      IO.eprintln m
      handoverHeldLogRef.modify fun l => (e.partition, m) :: l.filter (·.1 != e.partition)
  | none =>
    if prevHeld.isSome then handoverHeldLogRef.modify (·.filter (·.1 != e.partition))
  return ({ ac with out := out, transit := transit }, some { st := st, oldSameProcess := oldSameProcess, succOut := succOut, oldOut := oldOut, succPod := succPod, succCls := succCls, succEligible := succEligible, succR3 := succR3, succBinding := succBinding, obs := obs })

set_option maxRecDepth 2048 in
-- (stage 4: the kubelet-confirmed stop and the break-glass fence of a silent successor)
def hoStopFence (hc : HoCtx) (_tk : HoTick) (rd : HoRd) (e : Handover.Entry) : IO Handover.Entry := do
  let crName := hc.crName
  let ns := hc.ns
  let contOn := hc.contOn
  let obs := rd.obs
  -- addendum 5: a silent successor of an open continuation is stopped
  -- only if its kubelet confirmed it (recorded by the node guard in
  -- status.handoverStops for this very pod UID); copied into the entry
  let e ← if contOn && e.successorStopped.isEmpty && !obs.successorAlive
        && (e.phase == .committingReplicas || (e.phase == .promoting && e.v2.isSome)) then do
      let uid := Handover.bindingUid e.successorBinding
      match ← Bridge.readHandoverStops crName ns with
      | .ok (_, stops) =>
        if !uid.isEmpty && stops.contains (e.successor, uid) then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the kubelet confirmed the stop of the successor {e.successor} (uid {uid})"
          pure { e with successorStopped := uid }
        else pure e
      | .error err =>
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the recorded stops could not be read ({err}); the successor's stop stays unconfirmed"
        pure e
    else pure e
  -- addenda 6–9: a person's break-glass for this halted handover — the
  -- value, the webhook's receipt (HMAC), this hid and the successor's
  -- binding, an approval id not used before; consumed once (fencedBy,
  -- saved with the ledger; the annotations go on a later tick)
  let e ← if contOn && e.fencedBy.isEmpty && !obs.successorAlive && !Handover.successorStopConfirmed e
        && !e.hid.isEmpty && e.reason.startsWith "HALTED"
        && (e.phase == .committingReplicas || (e.phase == .promoting && e.v2.isSome)) then do
      match ← Fence.readInputs crName ns with
      | .ok (some value, receipt, recent) =>
        let key := (← Fence.ensureKey ns).getD ByteArray.empty
        match HandoverFence.consume key e.hid e.successorBinding false recent value receipt (← utcNowIso) with
        | .ok f =>
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: break-glass {f.value} by {f.username} (uid {f.userUid}, review {f.reviewUid}) consumed: the successor {e.successor} is declared stopped"
          Bridge.emitEvent crName ns "FlareHandoverFenced" s!"p{e.partition} {e.hid}: {f.username} declared the successor {e.successor} stopped ({f.value})" true
          pure { e with fencedBy := (HandoverFence.FencedBy.toJson f).compress }
        | .error why =>
          IO.eprintln s!"[flare-operator] {if receipt.isNone then "CRITICAL: " else ""}HANDOVER p{e.partition}: the handover-fenced value {value} is not used: {why}"
          pure e
      | .ok (none, _, _) => pure e
      | .error err =>
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the handover-fenced annotation could not be read ({err.take 200})"
        pure e
    else pure e
  -- the consumed fence is in the stored ledger: record the approval id
  -- and remove the annotations (once per process and hid)
  if !e.fencedBy.isEmpty && !(← fenceFinishedRef.get).contains e.hid && !(← handoverDirtyRef.get)
      && (Handover.find? (← handoverRef.get) e.partition).any (·.fencedBy == e.fencedBy) then
    if let some v := (Lean.Json.parse e.fencedBy).toOption.bind HandoverFence.FencedBy.fromJson? |>.bind (fun f => HandoverFence.parseValue? f.value) then
      Fence.finish crName ns v.approvalId
    fenceFinishedRef.modify (e.hid :: ·)
  return e

set_option maxRecDepth 2048 in
-- (stage 5: the successor prewarm before V1; true = the entry waits, ticks again)
def hoPrewarm (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (e : Handover.Entry) : IO (HoAcc × Bool) := do
  let crName := hc.crName
  let ns := hc.ns
  let now := tk.now
  let mut out := ac.out
  let mut transit := ac.transit
  let oldSameProcess := rd.oldSameProcess
  let succEligible := rd.succEligible
  let succR3 := rd.succR3
  let succBinding := rd.succBinding
  -- SUCCESSOR PREWARM (docs/switch-latency-analysis.md, improvement 2): a PLANNED handover (every ledger
  -- entry is one; a failover has none) asks the successor to read its hot files into the page cache
  -- BEFORE V1, and waits for it at most prewarmBoundMs; on a timeout it goes on and the successor is
  -- as warm as it got (the window is never longer for it). Reads and the wait are in `requested`, so
  -- the old master keeps serving; the FSM is not stepped meanwhile (V1 is the step that ends `requested`).
  if e.phase == .requested && succEligible && succR3 && succBinding.isSome && oldSameProcess then
    let mine := (← prewarmIssuedRef.get).find? fun (p, k, _) => p == e.partition && k == e.successor
    let issuedMs := mine.bind (·.2.2)
    let unavailable := mine.isSome && issuedMs.isNone
    -- every RPC has a deadline of its own, never past what is left of the bound it belongs to: a flared that
    -- hangs cannot hold the tick (or V1) for kubectl's 30 s wall
    let reply ← match issuedMs with
      | some t0 =>
        match HandoverDrive.prewarmRpcDeadline (HandoverDrive.prewarmBoundMs - ((← IO.monoMsNow) - t0)) HandoverDrive.prewarmRpcCapMs with
        | some d => podCmdBounded e.successor ns HandoverDrive.prewarmStatusCmd d
        | none => pure none
      | none => pure none
    let finished := HandoverDrive.prewarmFinished (reply.bind HandoverDrive.prewarmState)
    let setIssued := fun (v : Option Nat) =>
      prewarmIssuedRef.modify fun l => (e.partition, e.successor, v) :: l.filter fun (p, _, _) => p != e.partition
    match HandoverDrive.prewarmStep true e.phase unavailable issuedMs finished now HandoverDrive.prewarmBoundMs with
    | .issue =>
      let r ← podCmdBounded e.successor ns HandoverDrive.prewarmCmd HandoverDrive.prewarmRpcCapMs
      let st := r.bind HandoverDrive.prewarmState
      if st == some "running" || HandoverDrive.prewarmFinished st then
        setIssued (some now)
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM issued to {e.successor} before V1 (bound {HandoverDrive.prewarmBoundMs} ms): {HandoverDrive.prewarmSummary r}"
        out := { entries := out.entries ++ [e] }
        transit := true
        return ({ ac with out := out, transit := transit }, true)
      else
        setIssued none
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM not started on {e.successor} ({HandoverDrive.prewarmSummary r}); V1 is not delayed"
        reportPrewarmOutcome crName ns e.partition e.successor (.notWarmed (HandoverDrive.prewarmRefusal r))
    | .wait =>
      out := { entries := out.entries ++ [e] }
      transit := true
      return ({ ac with out := out, transit := transit }, true)
    | .proceed =>
      if let some t0 := issuedMs then
        -- timed out: stop the run, and send V1 only after the stop is OBSERVED (flared's cancel returns once
        -- the worker has stopped; the status is polled for at most prewarmStopBoundMs). Past the bound V1 goes
        -- on, logged and counted: at most the one chunk already being read can overlap the window.
        let mut last := reply
        let mut stopped := finished
        let mut waited := 0
        if !finished then
          let res ← HandoverDrive.prewarmStopPhase (prewarmEnvOf e.successor ns)
            HandoverDrive.prewarmStopBoundMs HandoverDrive.prewarmStopPollMs
          if res.last.isSome then last := res.last
          stopped := res.stopped
          waited := res.waited
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM {if finished then "finished" else "TIMED OUT (cancelled)"} after {now - t0} ms (since start {now - e.startedMs} ms), V1 follows: {HandoverDrive.prewarmSummary last}"
        if !stopped then
          prewarmStopUnconfirmedRef.modify (· + 1)
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM STOP NOT CONFIRMED on {e.successor} within {HandoverDrive.prewarmStopBoundMs} ms (waited {waited} ms); V1 goes on, at most one chunk read (256 KB) can overlap the window"
        else if !finished then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} PREWARM stop confirmed on {e.successor} after {waited} ms"
        reportPrewarmOutcome crName ns e.partition e.successor (HandoverDrive.prewarmOutcome last)
        setIssued none
  return ({ ac with out := out, transit := transit }, false)

set_option maxRecDepth 2048 in
-- (stage 6: the pre-drain before V1; true = the entry waited, ticks again)
def hoPreDrain (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (e : Handover.Entry) : IO (HoAcc × Bool) := do
  let ns := hc.ns
  let cfg := hc.cfg
  let mut out := ac.out
  let mut transit := ac.transit
  let succOut := rd.succOut
  let obs := rd.obs
  -- PRE-DRAIN: a V1 about to start (the step would send it) waits, outside
  -- the master-absent window and while the old master keeps serving, for
  -- its backlog of forwards to the successor (a successor just recreated
  -- and catching up) to fall below `preDrainThreshold`, re-read every
  -- 100 ms, up to `preDrainBoundMs` or until the backlog stops falling and the
  -- successor's applied cursor stops advancing for `preDrainStallMs` (then V1 goes on as without it). Only
  -- a precondition: the drain proof in the window, Th and the promotion
  -- gates are untouched. Whatever this tick read before a wait (successor
  -- class, binding, baselines, the gates decided below) is stale after it,
  -- so a tick that waited ends here and the next one reads and decides
  -- everything afresh; V1 starts on a tick that took no wait read.
  if e.phase == .requested && e.v1.isNone && (Handover.step cfg e obs).2 == .send then
    let tickStart ← IO.monoMsNow
    let prior := (← preDrainRef.get).find? fun (p, s, _, _, _, _, _, _) => p == e.partition && s == e.startedMs
    let t0 := match prior with | some (_, _, t, _, _, _, _, _) => t | none => tickStart
    let firstN := match prior with | some (_, _, _, f, _, _, _, _) => f | none => obs.inFlightToSuccessor.getD 0
    let best0 : Handover.PreDrainBest := match prior with
      | some (_, _, _, _, b, bt, _, _) => (b, bt)
      | none => (firstN, tickStart)
    let succCursor := fun (out : Option String) => out.bind (statNat · "rocksdb_repl_last_lsn")
    let firstCursor := succCursor succOut
    let cursor0 : Handover.PreDrainCursor := match prior with
      | some (_, _, _, _, _, _, c, ct) => (c, ct)
      | none => (firstCursor, tickStart)
    let (d, lastN, reads, best, curs) ← Handover.preDrainReads obs.inFlightToSuccessor t0 best0 firstCursor cursor0 IO.monoMsNow
      (do pure ((← podStatsOf e.oldMaster ns).bind (statDest · "proxy_write_in_flight" e.successor)))
      (do pure (succCursor (← podStatsOf e.successor ns)))
      (IO.sleep Handover.drainRereadMs.toUInt32) (do pure ((← IO.monoMsNow) < tickStart + 1500))
    let waited := (← IO.monoMsNow) - t0
    let showN := fun (x : Option Nat) => match x with | some n => toString n | none => "unreadable"
    if d == .wait || reads > 0 then
      if prior.isNone then
        IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} above {Handover.preDrainThreshold} before V1 (successor cursor {showN firstCursor}); the old master keeps serving, re-read every {Handover.drainRereadMs} ms (bound {Handover.preDrainBoundMs} ms)"
      preDrainRef.modify fun l => (e.partition, e.startedMs, t0, firstN, best.1, best.2, curs.1, curs.2) :: l.filter (·.1 != e.partition)
      out := { entries := out.entries ++ [e] }
      transit := true
      return ({ ac with out := out, transit := transit }, true)
    if prior.isSome then
      if d == .bound then
        IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: bound {Handover.preDrainBoundMs} ms reached, in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}; V1 goes on as without a pre-drain (the window drains)"
      else if d == .stalled then
        IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}, no new low and no cursor advance for {Handover.preDrainStallMs} ms (lowest {best.1}): the backlog is not falling and the successor is not catching up (forwards to a successor that does not answer?); V1 goes on as without a pre-drain (the window drains)"
      else
        IO.eprintln s!"[flare-operator] PRE-DRAIN p{e.partition}: in_flight {firstN} -> {showN lastN} in {waited} ms, successor cursor {showN firstCursor} -> {showN curs.1}"
      preDrainRef.modify (·.filter (·.1 != e.partition))
  return ({ ac with out := out, transit := transit }, false)

set_option maxRecDepth 2048 in
-- (stage 7: the FSM step with its drain re-reads, the window's pre-steps and the promotion gates decided before V1)
def hoStepOne (hc : HoCtx) (tk : HoTick) (rd : HoRd) (e : Handover.Entry) : IO HoStep := do
  let crName := hc.crName
  let ns := hc.ns
  let stateRef := hc.stateRef
  let leaseName := hc.leaseName
  let identity := hc.identity
  let winCommit := hc.winCommit
  let winOn := hc.winOn
  let cfg := hc.cfg
  let now := tk.now
  let pods := tk.pods
  let repairDests := tk.repairDests
  let st := rd.st
  let oldSameProcess := rd.oldSameProcess
  let succOut := rd.succOut
  let succPod := rd.succPod
  let succCls := rd.succCls
  let succEligible := rd.succEligible
  let obs := rd.obs
  -- V1 observed applied: the drain is read at once on a fresh reading of
  -- the old master, not a whole tick (pods, both execs, sleep) later
  -- while the drain is not proven the old master is read again every
  -- 100 ms (one exec, no pods list) for up to 1.5 s of this tick, then the
  -- tick goes on (lease renewal, the other partitions) and re-enters
  let rereadStart ← IO.monoMsNow
  let rereadFirst ← IO.mkRef true
  let lastPending ← IO.mkRef ""
  let (e1, act, mid) ← Handover.stepRereads cfg e obs (fun eMid => do
    if eMid.phase != e.phase && (← rereadFirst.get) then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {e.phase} -> {eMid.phase} after {now - e.phaseMs} ms (since start {now - e.startedMs} ms); the drain is read now"
    rereadFirst.set false
    -- the successor's pre-forward evidence toward the old master is read with
    -- every drain reading (draining only: the gate is checked there), BEFORE the
    -- old master's stats: the unanswered age and the old process age are then
    -- compared with the age read first (`PreFwd.orderedReads`)
    let s2 ← if eMid.phase == .draining then stepTimed s!"HANDOVER p{e.partition}" "drain read (successor's pre-forward stats)" (podStatsOf e.successor ns) else pure none
    let o2 ← stepTimed s!"HANDOVER p{e.partition}" "drain read (old master's stats)" (podStatsOf e.oldMaster ns)
    let pre2 ← if eMid.phase == .draining then preFwdEvidence s2 o2 e.oldMaster e.successorBinding e.v1 true else pure obs.preFwd
    let obs2 : Handover.Obs := { obs with
      preFwd := pre2,
      nowMs := ← IO.monoMsNow,
      oldMapVersion := o2.bind (statNat · "node_map_version"),
      oldBoot := o2.bind (statNat · "reconstruction_boot_id"),
      inFlightToSuccessor := o2.bind (statDest · "proxy_write_in_flight" e.successor),
      droppedToSuccessor := o2.bind (statDest · "proxy_write_dropped" e.successor),
      failedToSuccessor := o2.bind (statDest · "proxy_write_failed" e.successor) }
    -- not proven on this reading: why, with the numbers, once per change
    let why := Handover.drainPending eMid obs2
    if !why.isEmpty && why != (← lastPending.get) then
      lastPending.set why
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: drain not proven at {obs2.nowMs - eMid.demotedMs} ms after the demote (re-read every {Handover.drainRereadMs} ms, bound {cfg.handoverMs} ms): {why}"
    pure obs2) (IO.sleep Handover.drainRereadMs.toUInt32) (do pure ((← IO.monoMsNow) < rereadStart + 1500))
  let mut e := match mid with | some m => m | none => e
  -- the 100 ms window's pre-window steps, before V1 goes out: lease,
  -- generation, ConfigMap fence, barrier, open. A participant that does
  -- not speak the window leaves this handover on the legacy sequence;
  -- anything not ready keeps it requested (asked again, the start bound rules)
  let mut e1 := e1
  let mut act := act
  if winOn && e.phase == .requested && e1.phase == .demoting && act == .send && e1.gen == 0 then
    match ← stepTimed s!"HANDOVER p{e.partition}" "window pre-steps" <| windowPre crName ns identity leaseName st e1 pods repairDests with
    | .ready ew =>
      e1 := ew
      -- the promotion gates of V2 are decided now, against the state V1 will
      -- leave, so that nothing but a cheap re-validation is left for the
      -- window (a decision that does not stand later is dropped and the
      -- ordinary gates run then)
      let live ← stateRef.get
      let v1State := { Handover.apply live ew with nodeMapVersion := live.nodeMapVersion + 1 }
      let ucsP := { Handover.apply v1State { ew with phase := .promoting, drainProven := true } with
                    nodeMapVersion := live.nodeMapVersion + 2 }
      handoverCommitBindingRef.set [(ew.successor, ew.successorBinding)]
      handoverContinuedHistoryRef.set []
      handoverFencedOutRef.set []
      handoverCommitSupersedeRef.set []
      let okP ← stepTimed s!"HANDOVER p{e.partition}" "window pre-steps: promotion gates (before the window)" <|
        winCommit (.precompute (some (ew.successor, (succPod.map (·.uid)).getD "")) v1State ucsP)
      if !okP then
        IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the promotion gates could not be decided before the window; they run inside it"
    | .legacy why =>
      IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the legacy sequence is used ({why})"
    | .wait why =>
      IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: not started this tick ({why})"
      e1 := e
      act := .none
    | .stopped =>
      e1 := e
      act := .none
  -- THE ORDINARY SEQUENCE's promotion gates, decided before V1 on the same
  -- evidence (the demote reading of the successor, the state V1 leaves, the
  -- drain assumed proven: V2 is committed only after the drain is, and
  -- with the continuation off no continued history applies). The window
  -- then re-reads the successor once and commits; anything that differs
  -- runs the full gates as before (`.fastReread`)
  if e.phase == .requested && e1.phase == .demoting && act == .send && e1.gen == 0
      && !e1.successorBinding.isEmpty then
    -- a pending intent a crashed process (or an abort whose drop was lost)
    -- left for this partition and successor would refuse the decision
    let _ ← winCommit (.drop e1.partition e1.successor)
    legacyGatesBeforeV1 stateRef winCommit e1 ((succPod.map (·.uid)).getD "")
  if e.phase == .requested && e1.phase == .demoting then
    let demoteBoot := (PromotionEvidence.bindingOf none succOut).bootId.getD "?"
    -- the reading the drain then proves current (SAF-08: the successor's
    -- own process; the commit accepts the handover exception only for it)
    IO.eprintln s!"[flare-operator] PROMOTION EVIDENCE (handover demote, the successor's own R3 reading): {e.successor}={succCls.label} [boot {demoteBoot}] binding {e1.successorBinding}"
  -- a halted handover (addendum 4 §1 / 5 §2): CRITICAL and an Event once
  -- per reason; it resumes by the same rules once the successor answers
  -- or its kubelet confirms the stop
  if e1.reason.startsWith "HALTED" && e1.reason != e.reason then
    IO.eprintln s!"[flare-operator] CRITICAL: HANDOVER p{e.partition} {e.oldMaster} -> {e.successor} ({e1.phase}): {e1.reason}"
    Bridge.emitEvent crName ns "FlareHandoverSuccessorUnfenced" s!"p{e.partition} {e1.phase}: {e1.reason}" true
  if e1.phase != e.phase then
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {e.phase} -> {e1.phase} after {now - e.phaseMs} ms (since start {now - e.startedMs} ms){if e1.reason.isEmpty || e1.reason == e.reason then "" else s!" — {e1.reason}"}"
    if e1.phase == .aborted then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} observed at the abort: successor eligible={succEligible}, old master same pod={oldSameProcess}, old map v={obs.oldMapVersion} (V1 {e.v1}), boot {obs.oldBoot} (start {e.oldBoot}), in flight={obs.inFlightToSuccessor}, dropped={obs.droppedToSuccessor} (start {e.dropped0}), failed={obs.failedToSuccessor} (start {e.failed0})"
  -- the phase the line above reported: a later step of this tick (the
  -- prepare, the targeted send and its short reading that goes on to
  -- promoting) moves the entry on without that line, so the change is
  -- reported once more where the tick ends
  -- a window that ends without V2 (aborted / rolling back, no V2 sent): the
  -- history intent its precomputation persisted is not pending any more
  if e1.v2.isNone && e1.phase != e.phase
      && (e1.phase == .aborted || e1.phase == .rollingBack) then
    let _ ← winCommit (.drop e.partition e.successor)
  let loggedPhase := e1.phase
  let loggedPhaseMs := e.phaseMs
  return { e := e, e1 := e1, act := act, loggedPhase := loggedPhase, loggedPhaseMs := loggedPhaseMs }

set_option maxRecDepth 2048 in
-- V2 promotes an existing copy: it goes through the pass's promotion
-- commit (fresh evidence, pod identity, the authoritative-history
-- intent persisted before the map). A refused V2 is not retried
-- blindly: before promoting the handover rolls back to the old master
-- (or, with the old master gone, leaves the partition to the failover
-- rules).
-- (stage 8: the continuation's prepare)
def hoPrepare (hc : HoCtx) (tk : HoTick) (rd : HoRd) (sp : HoStep) : IO HoStep := do
  let ns := hc.ns
  let stateRef := hc.stateRef
  let leaseName := hc.leaseName
  let identity := hc.identity
  let cfg := hc.cfg
  let now := tk.now
  let pods := tk.pods
  let repairDests := tk.repairDests
  let st := rd.st
  let mut e := sp.e
  let mut e1 := sp.e1
  let mut act := sp.act
  -- history continuation: .prepare — the phase is written first (CAS),
  -- then the reads and sends; nothing active changes
  if act == .prepare && e1.gen > 0 then
    -- a window entry: the in-window sequence (the V1 tick's own run did
    -- not finish: asked again here, every operation is idempotent)
    match ← windowSeq ns e1 pods (do pure (← stateRef.get).nodeMapVersion) now with
    | .sealed e' => e1 := e'; act := .send
    | .rollBack e' => e1 := e'; act := .send
    | .stopped => e1 := e; act := .none
    | .again => e1 := e; act := .none
  else if act == .prepare then
    -- (P-A) No status write of `preparing`: the ledger stays `demoting`
    -- through the drain and the prepare, and the handover id the prepare
    -- uses is derived from the stored entry (partition, attempt, demote
    -- time: `HandoverDrive.derivedHid`), so a restart sends the same
    -- idempotent requests. The pending records a prepare leaves are inert
    -- (a commit needs an `arm`, sent only after the write of
    -- `committingReplicas`); every abort or rollback after V1 discards
    -- them under the derived id (`discardDerived`). The lease is still
    -- confirmed before the first request that changes anything.
    let written : IO Bool := pure true
    let prepared ← stepTimed s!"HANDOVER p{e.partition}" "continuation prepare (all)" <| continuationPrepare ns st e1 pods repairDests now (e.demotedMs + cfg.handoverMs + HandoverDrive.pendingGraceMs) written
      (do match ← WindowApiLog.bounded "lease fence" (.error "deadline") (Bridge.leaseFenceWindow leaseName ns identity (← hoCaller e1)) with | .ok held => pure held | .error _ => pure false) leaseName identity
    -- the write is awaited whatever the prepare returned (a path that
    -- sent nothing may not have reached it); a write not confirmed drops
    -- the result: the entry stays as it was
    match HandoverWindow.prepareResult (← written) prepared with
    | some e' =>
      e1 := e'
      -- prepared: V2 is committed and sent to the prepared replicas
      -- in this same tick (the step of committingReplicas without V2
      -- asks for exactly that whatever the reading; it only waited
      -- for the next tick). With no replica prepared the entry is
      -- promoting and the ordinary send below takes it.
      if e'.phase == .committingReplicas && e'.v2.isNone then
        act := .sendTargeted
        e := e'
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared; V2 is committed in this tick"
      else act := .none
    | none =>
      if !(← written) then e1 := e
      act := .none
  return { sp with e := e, e1 := e1, act := act }

set_option maxRecDepth 2048 in
-- (stage 9: V2 to the prepared replicas only)
def hoSendTargeted (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (sp : HoStep) : IO (HoAcc × HoStep) := do
  let ns := hc.ns
  let stateRef := hc.stateRef
  let commitPromote := hc.commitPromote
  let publishTo := hc.publishTo
  let winCommit := hc.winCommit
  let contOn := hc.contOn
  let now := tk.now
  let pods := tk.pods
  let bound := tk.bound
  let out := ac.out
  let mut lastTargeted := ac.lastTargeted
  let oldSameProcess := rd.oldSameProcess
  let succPod := rd.succPod
  let e := sp.e
  let mut e1 := sp.e1
  let mut act := sp.act
  let durable := hoDurable hc tk.led out
  -- .sendTargeted — V2 to the prepared replicas only (addendum 1/2/3):
  -- their binding is read again first; a replica that changed is dropped
  -- (CAS) and, in the same process, told to discard; V2 is committed
  -- through the promotion gates like the promoting path and recorded
  -- (CAS) before it is sent to the replicas not yet confirmed committed
  if act == .sendTargeted then
    let hid := e1.hid
    let nowB : List (String × Option String) ← stepTimed s!"HANDOVER p{e.partition}" "read: prepared replicas' binding" do
      parMap e1.prepared fun (k, _) => do pure (k, contBinding pods k (← podCmdOf k ns "stats"))
    let (eDrop, dropped) := HandoverDrive.dropChanged e1 nowB
    let mut proceed := true
    if !dropped.isEmpty then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared replica(s) {dropped.map (·.1)} changed pod, process or copy (or are unreadable) since the prepare: dropped from the continuation (they rebuild)"
      if (← durable eDrop) then
        e1 := eDrop
        for (k, same) in dropped do
          if same then
            discardHistory ns hid [k]
        -- none left after V2: promoting with the hid kept (the successor's
        -- own prepare stands, it is armed by the promoting send); before
        -- V2 the entry stays and commits V2 for the successor alone
        if e1.prepared.isEmpty && e1.phase != .committingReplicas then
          act := .send
          proceed := false
      else
        e1 := e
        act := .none
        proceed := false
    if proceed then
      let mut justCommitted := false
      if e1.v2.isNone then
        -- (A) the promotion gates of V2 were decided before V1 (the same
        -- evidence, against the state V1 leaves, with the drain assumed
        -- proven). In the window only the successor is read again, beside
        -- the ledger write that precedes the commit: its pod UID, boot and
        -- copy id (the binding), its Ready condition and its stats (the
        -- reading the commit decision is made on), against the live map's
        -- version, the cluster map's members and the intents still
        -- pending. Anything that differs, or cannot be read, runs the full
        -- gates (`windowFastCommit`: fail closed).
        let fastPossible := e1.gen == 0 && e1.drainProven && e1.fencedOut.isEmpty && !e1.successorBinding.isEmpty
          && !(← windowNoFast e.partition)
        let freshTask ← if fastPossible then
            some <$> IO.asTask (prio := .dedicated) (readSuccessorFresh e1.successor ns)
          else pure none
        -- (a) the required participants' own replies, read beside the ledger write
        let hintTask ← if fastPossible && (← windowHintRef.get).isSome then
            some <$> IO.asTask (prio := .dedicated) (windowHintReads ns (e1.successor :: e1.prepared.map (·.1)))
          else pure none
        if !(← durable e1) then
          e1 := e
          act := .none
          proceed := false
        else
          let before ← stateRef.get
          handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
          handoverCommitSupersedeRef.set []
          -- (a) before the V2 commit: the participants are the pods fixed before V1, else the full gates
          let hintStands ← match hintTask with
            | some t => match t.get with
              | .ok rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
              | .error _ => hintUseRef.set false; pure false
            | none => pure true
          let fastDone ← match freshTask with
            | some t =>
              let d ← if !hintStands then pure false else
                stepTimed s!"HANDOVER p{e.partition}" "V2 commit decided before V1, successor re-read" <|
                  winCommit (.fastRereadWith (Handover.apply before e1) t)
              if d then
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map commit (gates decided before V1, successor re-read): fast path taken"
              pure d
            | none => pure false
          -- the gates decided before V1 left an intent pending: a commit that did not use it drops it first
          if !fastDone then let _ ← winCommit (.drop e1.partition e1.successor)
          let ok ← if fastDone then pure true else
            stepTimed s!"HANDOVER p{e.partition}" "V2 promotion commit (gates)" <|
              commitPromote (if e1.drainProven then some (e1.successor, (succPod.map (·.uid)).getD "") else none) (Handover.apply before e1)
          let after ← stateRef.get
          let promoted := (after.lookupNode e1.successor).any (·.role == FlareRole.Master)
            && after.nodeMapVersion != before.nodeMapVersion
          if ok && promoted then
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 committed as v{after.nodeMapVersion} (promotion gates passed); it goes to the prepared replicas first"
            e1 := Handover.recordSent e1 after.nodeMapVersion
            -- (c) the ledger names the exact V2 intent: version, payload digest, participants
            e1 := Handover.withIntent e1 (Handover.payloadDigest after) (e1.successor :: e1.prepared.map (·.1))
            justCommitted := true
            -- the gate sees this V2 (unrecorded until a confirmed write) before any other entry sends
            handoverRef.modify fun l => Handover.upsert l e1
          else
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the promotion of {e1.successor} was REFUSED by the promotion gates (before any replica committed): {(← promotionRefusalRef.get).trim.replace "[flare-operator] " ""} (gate ok={ok}, promoted={promoted}, attempt {e1.attempt}, hid {e1.hid})"
            discardHistory ns hid (e1.successor :: e1.prepared.map (·.1))
            if oldSameProcess then
              e1 := { e1 with phase := .rollingBack, phaseMs := now, committed := [],
                              reason := "the promotion gates refused the successor: back to the old master" }
              act := .send
            else
              e1 := { e1 with phase := .aborted, phaseMs := now, noRollback := true,
                              reason := "the promotion gates refused the successor and the old master is gone: the failover rules apply" }
              act := .finish
            proceed := false
      let mut targets := (e1.prepared.map (·.1)).filter fun k => !e1.committed.contains k
      if proceed then
        -- addendum 11: each prepared replica not yet committed is armed
        -- for this exact V2 (idempotent) BEFORE the map goes to it; one
        -- whose arm fails is dropped by CAS (it rebuilds) — unless a
        -- fresh read shows it committed
        if !targets.isEmpty && e1.v2.isSome && contOn && (justCommitted || now >= lastTargeted + 1000) then
          if let some v2 := e1.v2 then
            -- the arm requests go to the replicas at once; the fresh reading
            -- after a refused one follows on that replica's own task
            let armed ← stepTimed s!"HANDOVER p{e.partition}" s!"arm on {targets.length} prepared replica(s)" do
              parMap targets fun k => do
                let r ← podCmdOf k ns (HandoverDrive.armCmd hid v2)
                let res := r.bind HandoverDrive.historyResult
                if HandoverDrive.armOk res then pure (k, res, (none : Option HandoverDrive.Reading))
                else pure (k, res, some (← contReading pods k ns))
            let mut failed : List String := []
            for (k, res, rd?) in armed do
              if let some rd := rd? then
                match e1.prepared.lookup k with
                | some b =>
                  if rd.committed e1 b v2 then
                    e1 := { e1 with committed := (e1.committed ++ [k]).eraseDups }
                  else
                    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: arm of {hid} for v{v2} on {k} answered {res.getD "nothing"}: dropped from the continuation (it rebuilds)"
                    failed := failed ++ [k]
                | none => pure ()
            if !failed.isEmpty then
              let eArm := HandoverDrive.dropPrepared e1 failed
              if (← durable eArm) then
                e1 := eArm
                discardHistory ns hid failed
                if e1.phase != .committingReplicas then
                  act := .send
                  proceed := false
              else
                proceed := false
                act := .none
            targets := (e1.prepared.map (·.1)).filter fun k => !e1.committed.contains k
      let mut advance := false
      if proceed then
        if !targets.isEmpty && e1.v2.isSome && (justCommitted || now >= lastTargeted + 1000) then
          if (← durable e1) then
            v2CrashPoint "after-v2-record"
            lastTargeted := now
            -- a send SKIPPED because the live map moved (a registration
            -- after the V2 commit) never went out: the replicas stay
            -- armed for a version that will not be published, and the
            -- deadline must not read that as "no replica committed".
            -- The round arms the replicas again for live + 1, commits
            -- exactly that version only if the live map has not moved
            -- since, records it (CAS) and sends again, through the same
            -- fences, at most `armRetryMax` times while the pass's bound
            -- allows. A send that still did not go out stays unsent
            -- (Obs.v2Unsent: no rollback for it, the next round retries).
            let mut okSend := false
            let mut published := false
            let mut tries := 0
            let mut go := true
            let mut sendNow := true
            while go do
              go := false
              if sendNow then
                let n0 ← targetedSendCountRef.get
                okSend ← stepTimed s!"HANDOVER p{e.partition}" "targeted V2 send" <| publishTo (← hoCaller e1) "handover (prepared replicas)" targets
                v2CrashPoint "after-targeted-publish"
                let v2Now := e1.v2.getD 0
                -- started with V2 itself: a send that started with another
                -- version (the live map moved before it) is not V2
                published := HandoverDrive.targetedCarried v2Now n0 (← targetedSendCountRef.get) (← targetedResultsRef.get).head?
                IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 sent to the prepared replicas {targets}: reply-confirmed={okSend} carried-v{v2Now}={published}"
                if published then
                  v2UnsentRef.modify (·.filter (· != (e.partition, v2Now)))
                else
                  v2UnsentRef.modify fun l => if l.contains (e.partition, v2Now) then l else ((e.partition, v2Now) :: l).take 32
                  IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the targeted V2 (v{v2Now}) was NOT published (skipped, held, or sent as another version: the live map moved or a gate held it); it is not read as refused"
              if !published && Handover.targetedRetryDue e1 tries && (← IO.monoMsNow) < bound then
                tries := tries + 1
                -- a replica that already committed the old V2 (its map
                -- arrived: a started delivery the operator had not read yet)
                -- is read first and left alone: it is not re-armed (flared
                -- refuses an arm once committed) and not sent again
                let fresh ← parMap targets fun k => do pure (k, ← contReading pods k ns)
                e1 := HandoverDrive.confirmCommitted e1 fresh
                targets := targets.filter fun k => !e1.committed.contains k
                let liveV := (← stateRef.get).nodeMapVersion
                let armedAll ← stepTimed s!"HANDOVER p{e.partition}" s!"arm on {targets.length} prepared replica(s) (retry)" do
                  parMap targets fun k => do
                    let r ← podCmdOf k ns (HandoverDrive.armCmd hid (liveV + 1))
                    pure (HandoverDrive.armOk (r.bind HandoverDrive.historyResult))
                if targets.isEmpty then
                  IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: every prepared replica already committed the V2 it was armed for ({e1.committed}): nothing is armed or sent again"
                else if !armedAll.all id then
                  IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the retry's arm of {hid} for v{liveV + 1} was refused on a prepared replica; the next tick handles it"
                else
                  let xs := e1
                  let ids ← v2IntentIds xs.partition xs.successor
                  let committed ← stateRef.modifyGet fun cur =>
                    match Handover.armRetryCommit liveV cur.nodeMapVersion with
                    | some v => (some v, withV2IntentIds { Handover.apply cur xs with nodeMapVersion := v } ids)
                    | none => (none, cur)
                  match committed with
                  | none =>
                    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map moved again before the retry's commit (armed for v{liveV + 1}, nothing committed); armed again"
                    sendNow := false
                    go := true
                  | some v =>
                    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 committed as v{v} (retry {tries}, armed for v{liveV + 1}); it goes to the prepared replicas"
                    v2UnsentRef.modify fun l => ((e.partition, v) :: l.filter (·.1 != e.partition)).take 32
                    e1 := { e1 with v2 := some v }
                    if (← durable e1) then
                      sendNow := true
                      go := true
            -- the replicas' commit is read at a short interval right here
            -- (same predicate as the tick's reading), not a tick later: a
            -- tick is the pods list, the stats reads and the status write
            let pollStart ← IO.monoMsNow
            let mut pending := if published then targets else []
            let mut polls := 0
            while !pending.isEmpty && polls < 12 && (← IO.monoMsNow) < pollStart + 2500 do
              if polls > 0 then IO.sleep 150
              polls := polls + 1
              let rs ← parMap pending fun k => do pure (k, ← contReading pods k ns)
              e1 := HandoverDrive.confirmCommitted e1 rs
              pending := pending.filter fun k => !e1.committed.contains k
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: prepared replicas read after the send ({polls} reading(s), {(← IO.monoMsNow) - pollStart} ms): committed {e1.committed}"
            if HandoverDrive.allCommitted e1 then
              e1 := Handover.toPhase e1 .promoting (← IO.monoMsNow)
              advance := true
          else
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: V2 is recorded; it is sent to the prepared replicas once the status write succeeds"
        act := if advance then .send else .none
  return ({ ac with lastTargeted := lastTargeted }, { sp with e1 := e1, act := act })

set_option maxRecDepth 2048 in
-- (stage 10: the promotion commit of the ordinary and the window sequence)
def hoPromote (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (sp : HoStep) : IO (HoAcc × HoStep) := do
  let crName := hc.crName
  let ns := hc.ns
  let stateRef := hc.stateRef
  let commitPromote := hc.commitPromote
  let leaseName := hc.leaseName
  let identity := hc.identity
  let winCommit := hc.winCommit
  let now := tk.now
  let out := ac.out
  let mut sent := ac.sent
  let mut v2Sent := ac.v2Sent
  let mut armedSends := ac.armedSends
  let mut ownSends := ac.ownSends
  let oldSameProcess := rd.oldSameProcess
  let succPod := rd.succPod
  let e := sp.e
  let mut e1 := sp.e1
  let mut act := sp.act
  let durable := hoDurable hc tk.led out
  -- (the write is its own statement: an action inside the condition of an
  -- `if` is run before the condition, so it was made in every tick)
  -- (a window entry is not written here: the node-side open/sealed records and
  -- the intent decided before the window carry a restart; the entry is written
  -- after V2, design revision 3 §S4-3)
  -- (d) the ordinary sequence's fast commit re-reads the successor (its pod, Ready, deletion,
  -- stats), the lease and the required participants' own replies BESIDE the `promoting`
  -- write, not after it: three reads that depend on nothing the write does. The commit
  -- uses them only after the write is confirmed; a write that is not drops them.
  let legacyFastCand := act == .send && e1.phase == .promoting && e1.v2.isNone && e1.gen == 0
    && e1.drainProven && e1.fencedOut.isEmpty && !(← windowNoFast e.partition)
  let legacyFresh ← if legacyFastCand then
      some <$> IO.asTask (prio := .dedicated) (readSuccessorFresh e1.successor ns)
    else pure none
  let legacyLease ← if legacyFastCand then
      some <$> IO.asTask (prio := .dedicated) (WindowApiLog.bounded "lease read" (.error "deadline") (Bridge.getLease leaseName ns))
    else pure none
  let legacyHint ← if legacyFastCand && (← windowHintRef.get).isSome then
      some <$> IO.asTask (prio := .dedicated) (windowHintReads ns [e1.successor])
    else pure none
  if HandoverDrive.recordBeforeCommit act e1 && e1.gen == 0 then
    if !(← durable e1) then
      (e1, act) := HandoverDrive.afterWrite false e e1 act
  -- a window entry: the records were armed for the live version + 1 at
  -- the seal; if the live map moved since, they are armed again now (a
  -- successor that cannot be armed is rolled back, not promoted)
  if act == .send && e1.gen > 0 && e1.phase == .promoting && e1.v2.isNone then
    let liveNow := (← stateRef.get).nodeMapVersion
    if WindowProto.rearmNeeded e1.winArm liveNow then
      match ← stepTimed s!"HANDOVER p{e.partition}" "window re-arm (the live map moved)" (windowRearm ns e1 (WindowProto.armVersionFor liveNow)) with
      | some e' => e1 := e'
      | none =>
        IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the successor could not be armed again for v{WindowProto.armVersionFor liveNow}; rolling back"
        e1 := WindowProto.toRollBack e1 now "the successor could not be armed for the version V2 takes"
  if act == .send && e1.phase == .promoting && e1.v2.isNone then
    let before ← stateRef.get
    -- the lossless exception only after a drain proven clean
    handoverCommitBindingRef.set [(e1.successor, e1.successorBinding)]
    handoverFencedOutRef.set (if e1.fencedOut.isEmpty then [] else [e1.fencedOut])
    handoverCommitSupersedeRef.set (if e1.fencedOut.isEmpty then [] else [(e1.successor, e1.partition, e1.fencedOut)])
    handoverContinuedHistoryRef.set (if !e1.fencedOut.isEmpty && !e1.contMasterId.isEmpty && !e1.toEpoch.isEmpty
      then [(e1.successor, e1.contMasterId, e1.toEpoch)] else [])
    -- a window entry: the gates were decided before the window; only the
    -- cheap re-validation runs here (false = the ordinary gates)
    let seamRefuse ← if e1.gen > 0 then windowFailSeam "promotion" else pure false
    -- TEST SEAM (unset in production): the promotion gates refuse the REPLACEMENT of a
    -- stopped successor (its V3), every tick, like a refusal that stands (815fb2b2 A3b).
    -- _REFUSE_FILE: refuse while the file exists; _REFUSE_UNLESS_FILE: refuse while it does
    -- NOT exist (a pod created later, e.g. a new leader, refuses by default)
    let seamRefuse ← if seamRefuse || e1.fencedOut.isEmpty then pure seamRefuse else
      let refuseFile ← IO.getEnv "FLARE_TEST_REPLACEMENT_REFUSE_FILE"
      let unlessFile ← IO.getEnv "FLARE_TEST_REPLACEMENT_REFUSE_UNLESS_FILE"
      let refuseExists ← match refuseFile with
        | some f => (System.FilePath.mk f).pathExists
        | none => pure false
      let unlessExists ← match unlessFile with
        | some f => (System.FilePath.mk f).pathExists
        | none => pure true
      if replacementRefuseDecide refuseFile.isSome refuseExists unlessFile.isSome unlessExists then
        IO.eprintln s!"[flare-operator] TEST SEAM: the promotion gates refuse the replacement {e1.successor} of {e1.fencedOut} (FLARE_TEST_REPLACEMENT_REFUSE_FILE / _UNLESS_FILE)"
        pure true
      else pure false
    let noFast ← windowNoFast e.partition
    let fastDone ← if e1.gen > 0 && !seamRefuse && !noFast then
        -- (a) before the V2 commit the required participants (the successor and the sealed
        -- replicas) are shown to be the pods fixed before V1; else the full gates
        let hintStands ← if (← windowHintRef.get).isSome then
            match ← windowHintReads ns (e1.successor :: e1.prepared.map (·.1)) with
            | rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
          else pure true
        if !hintStands then pure false else
        stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates decided before the window)" <|
          winCommit (.fast (Handover.apply before e1))
      else if e1.gen == 0 && e1.drainProven && e1.fencedOut.isEmpty && !noFast then
        -- the lease, the successor and the participants were read beside the `promoting`
        -- write above: the reading stands in for the publish's own renew-and-read
        -- while it is younger than `leaseReuseMs` (`leaseStandingNow`: this
        -- operator the holder, not expired, time to spare — nobody else can
        -- take the lease before it expires)
        let hintStands ← match legacyHint with
          | some t => match t.get with
            | .ok rs => windowHintDecide s!"HANDOVER p{e.partition}" rs
            | .error _ => hintUseRef.set false; pure false
          | none => pure true
        let done ← if !hintStands then pure false else
          stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates decided before V1, successor re-read)" <|
            match legacyFresh with
            | some t => winCommit (.fastRereadWith (Handover.apply before e1) t)
            | none => winCommit (.fastReread (Handover.apply before e1))
        if let some lt := legacyLease then
          if let .ok (.ok li) := lt.get then Bridge.rememberLease identity li
        if done then
          IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map commit (gates decided before V1, successor re-read): fast path taken"
        pure done
      else pure false
    if !fastDone && !seamRefuse then let _ ← winCommit (.drop e1.partition e1.successor)
    let ok ← if seamRefuse then pure false else if fastDone then pure true else
      stepTimed s!"HANDOVER p{e.partition}" "promoting map commit (gates)" <|
        commitPromote (if e1.drainProven then some (e1.successor, (succPod.map (·.uid)).getD "") else none) (Handover.apply before e1)
    handoverCommitSupersedeRef.set []
    let after ← stateRef.get
    let promoted := (after.lookupNode e1.successor).any (·.role == FlareRole.Master)
      && after.nodeMapVersion != before.nodeMapVersion
    if ok && promoted then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: promoting map committed as v{after.nodeMapVersion} (promotion gates passed)"
      sent := true
      v2Sent := v2Sent ++ [(e.partition, e.startedMs)]
      e1 := Handover.recordSent e1 after.nodeMapVersion
      e1 := Handover.withIntent e1 (Handover.payloadDigest after) (e1.successor :: e1.prepared.map (·.1))
      -- the window's V2 carries the generation and the handover id (flared
      -- lets a node become master only for a sealed record of that hid);
      -- it IS the full send: the records were armed by the seal
      if e1.gen > 0 then
        Server.tagMap after.nodeMapVersion e1.gen e1.hid
        e1 := { e1 with fullSent := true, successorArmed := true }
        -- the successor is sent this version by the handover itself (the
        -- hold of an armed successor lets the handover's own send through),
        -- and a send that did not reach it reopens the full send
        ownSends := ownSends ++ [(e1.successor, after.nodeMapVersion)]
        armedSends := armedSends ++ [(e.partition, after.nodeMapVersion)]
      act := .none
    else
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the promotion of {e1.successor} was REFUSED by the promotion gates: {(← promotionRefusalRef.get).trim.replace "[flare-operator] " ""} (gate ok={ok}, promoted={promoted}, attempt {e1.attempt}, hid {e1.hid}, gen {e1.gen}, live map v{before.nodeMapVersion} -> v{after.nodeMapVersion}, window arm {e1.winArm})"
      if !e1.fencedOut.isEmpty then
        -- a replacement after commits: never back to the old master (the
        -- committed replicas refuse its epoch); held, asked again next tick
        let why := s!"HALTED: the promotion gates refused {e1.successor}, the committed replica replacing the stopped successor {e1.fencedOut}: nothing is promoted, nothing rolled back"
        if e1.reason != why then
          IO.eprintln s!"[flare-operator] CRITICAL: HANDOVER p{e.partition}: {why}"
          Bridge.emitEvent crName ns "FlareHandoverSuccessorUnfenced" s!"p{e.partition}: {why}" true
        e1 := { e1 with reason := why }
        act := .none
      else if oldSameProcess then
        e1 := { e1 with phase := .aborted, phaseMs := now, reason := "the promotion gates refused the successor" }
        act := .send
      else
        e1 := { e1 with phase := .aborted, phaseMs := now, noRollback := true,
                        reason := "the promotion gates refused the successor and the old master is gone: the failover rules apply" }
        act := .finish
  return ({ ac with sent := sent, v2Sent := v2Sent, ownSends := ownSends, armedSends := armedSends }, { sp with e1 := e1, act := act })

set_option maxRecDepth 2048 in
-- (stage 11: every path that can send the rollback map V1' passes the guard)
def hoRollbackGuard (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (sp : HoStep) : IO HoStep := do
  let crName := hc.crName
  let ns := hc.ns
  let leaseName := hc.leaseName
  let identity := hc.identity
  let winCommit := hc.winCommit
  let contOn := hc.contOn
  let cfg := hc.cfg
  let now := tk.now
  let pods := tk.pods
  let repairDests := tk.repairDests
  let out := ac.out
  let st := rd.st
  let e := sp.e
  let mut e1 := sp.e1
  let mut act := sp.act
  let durable := hoDurable hc tk.led out
  -- EVERY path that can send the rollback map V1' passes here (the leader's
  -- own in-window rollback after a fence / seal / re-arm failure, the
  -- refused promotion, the legacy ordered handover's abort): V1' makes the
  -- old master the master again, and a pod with a deletionTimestamp exits
  -- after its preStop drain, taking what it acknowledged meanwhile with
  -- it (the 94 s master-absent / ACK-loss class). Fail closed: only a
  -- listed, live old master gets V1'; a terminating one is never rolled
  -- back to, the partition is handed over again to the next live,
  -- caught-up candidate (the window: `windowReHandover` under the current
  -- generation; the legacy sequence: a new ordered handover). The pods are
  -- read again right here (the tick's list may predate the deletion).
  if act == .send && Handover.rollbackDue e1 then
    let fresh ← Bridge.listFlaredPodsE crName ns
    let (listed, term, freshPods) := match fresh with
      | .ok ps => (ps.any (fun p => e1.isOldPod p.toNodeKey p.uid),
                   ps.any (fun p => p.toNodeKey == e1.oldMaster && p.terminating), ps)
      | .error _ => (false, false, pods)
    match Handover.rollbackGuard e1 listed term with
    | .send => pure ()
    | .hold =>
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: no rollback map V1' this tick: the old master {e1.oldMaster}'s pod is not listed under its UID (gone, replaced or unreadable); the entry's own rules apply next tick"
      act := .none
    | .reHandover =>
      -- the next live, caught-up candidate: the entry's own successor while
      -- its pod is ready, else the pick of a new handover
      let succ? ← do
        let ok := fun (k : String) => freshPods.any fun p => p.toNodeKey == k && p.ready && !p.terminating
        if ok e1.successor then pure (some e1.successor) else
        match st.partitionMap.find? (fun (i, _) => i == e1.partition) with
        | some (_, part) =>
          let c ← pickHandoverSuccessor st part (Int.ofNat e1.partition) e1.oldMaster freshPods repairDests ns
          pure (c.filter ok)
        | none => pure none
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the old master {e1.oldMaster} is TERMINATING: no rollback map V1' (it would lose the acknowledged writes the pod's exit takes); handing over again to {succ?.getD "(no live candidate)"} ({if e1.gen > 0 then "fresh window under generation " ++ toString e1.gen else s!"new ordered handover, attempt {e1.attempt + 1} of {cfg.maxAttempts}"})"
      match succ? with
      | none =>
        -- nothing to hand over to: V1' is NOT sent; the entry stays (asked
        -- again next tick) until a candidate is ready or the pod is gone
        e1 := Handover.halt e1 "the old master is terminating and no live, caught-up candidate exists: no rollback map"
        act := .none
      | some succ =>
        if e1.gen > 0 then
          match ← windowReHandover crName ns identity leaseName s!"WINDOW p{e.partition} {e1.hid}" e1 e1.gen now freshPods succ winCommit (fun x => durable x) with
          | some ew => e1 := ew
          | none => e1 := e
          act := .none
        else if e1.attempt >= cfg.maxAttempts then
          e1 := Handover.abandonRollback e1 now "the old master is terminating, no rollback map, and the attempts are used up: the failover rules apply"
          act := .finish
        else
          -- (P-A) the OLD attempt's handover id is discarded (it is derived
          -- from the fields `restartAfterDemote` clears) before the entry is
          -- reset; not confirmed on every pod = the entry waits (its pending
          -- record's own deadline ends the wait)
          let confirmed ← if contOn then
              discardDerived ns (HandoverDrive.derivedHid e1) (HandoverDrive.derivedDiscardTargets e1 (discardPodKeys freshPods st e1.partition))
            else pure true
          if HandoverDrive.mayRestartAfterDemote cfg e1 confirmed now then
            e1 := Handover.restartAfterDemote e1 succ now
          else
            IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the new attempt waits: the discard of the handover id {HandoverDrive.derivedHid e1} is not confirmed on every pod yet"
          act := .none
  return { sp with e1 := e1, act := act }

set_option maxRecDepth 2048 in
-- (stage 12: the write before the map, the deferred V2 write and the window's discard before V1')
def hoBeforeSend (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (sp : HoStep) : IO (HoAcc × HoStep) := do
  let crName := hc.crName
  let ns := hc.ns
  let stateRef := hc.stateRef
  let winCommit := hc.winCommit
  let contOn := hc.contOn
  let out := ac.out
  let mut deferredV2 := ac.deferredV2
  let st := rd.st
  let e := sp.e
  let mut e1 := sp.e1
  let mut act := sp.act
  let durable := hoDurable hc tk.led out
  -- (B) a continuation's `promoting` entry whose V2 the ledger already names
  -- (the write of `committingReplicas` + V2 precedes the targeted send, the
  -- arm and every publish) is written AFTER its V2 full publish
  let liveNow ← stateRef.get
  let liveNowV := liveNow.nodeMapVersion
  let liveDigest := if act == .send && e1.v2.isSome then Handover.payloadDigest liveNow else ""
  -- (only the recorded V2 itself: the live map is at its version AND has its payload digest;
  -- if the live map moved, the full send takes a new version and is written first)
  let afterV2 := HandoverDrive.writeAfterV2Publish contOn act e1 (← handoverDurableRef.get).entries
    && HandoverDrive.fixedVersionIntent true e1 liveNowV liveDigest == e1.v2
  if afterV2 then
    deferredV2 := deferredV2 ++ [e1.partition]
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the status write of promoting is made after the V2 publish (the ledger names V2 v{e1.v2.getD 0} already)"
  if HandoverDrive.recordBeforeSend act && !afterV2 then
    if !(← durable e1) then
      -- the window's pre-steps opened records the ledger never got to name:
      -- they are discarded now (else the next tick's hid meets another_pending)
      if e1.gen > 0 && e.gen == 0 then
        let _ ← windowDiscard ns e1 e1.gen (e1.prepared.map (·.1))
      (e1, act) := HandoverDrive.afterWrite false e e1 act
  -- the 100 ms window: V1' goes only after the successor's `discard`
  -- (under the entry's generation) succeeded — that makes the handover's
  -- commit impossible for ever, so a V2 that a stopped leader still holds
  -- cannot make a second master. Unconfirmed = nothing is sent this tick.
  if act == .send && e1.gen > 0 && e1.v1.isSome && e1.vBack.isNone && !e1.noRollback && !e1.winDiscarded
      && (e1.phase == .rollingBack || e1.phase == .aborted) then
    windowSeam "before-v1prime"
    let res ← stepTimed s!"HANDOVER p{e.partition}" "window discard (before V1')" <|
      windowDiscard ns e1 e1.gen (e1.prepared.map (·.1) ++ ((match st.partitionMap.find? (fun (i, _) => i == e.partition) with
        | some (_, part) => part.slaves
        | none => [])))
    if res == .stale then
      windowSuperseded "discard: stale_leader"
      e1 := e
      act := .none
    else if WindowProto.mayRollBackMap res false then
      windowSuccessorSilence crName ns e.partition true ""
      let _ ← winCommit (.drop e.partition e.successor)
      e1 := { e1 with winDiscarded := true }
    else
      windowSuccessorSilence crName ns e.partition false s!"discard {repr res}"
      IO.eprintln s!"[flare-operator] WINDOW p{e.partition}: the successor's discard is not confirmed ({repr res}); V1' is NOT sent (asked again next tick)"
      act := .none
  return ({ ac with deferredV2 := deferredV2 }, { sp with e1 := e1, act := act })

set_option maxRecDepth 2048 in
-- (stage 13: the arm of the successor and the commit of the map this entry's phase asks for)
def hoSendMap (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (_rd : HoRd) (sp : HoStep) : IO (HoAcc × Handover.Entry) := do
  let ns := hc.ns
  let stateRef := hc.stateRef
  let contOn := hc.contOn
  let mut sent := ac.sent
  let mut v1Sent := ac.v1Sent
  let mut v2Sent := ac.v2Sent
  let mut vbSent := ac.vbSent
  let mut armedSends := ac.armedSends
  let mut ownSends := ac.ownSends
  let mut rbOpen := ac.rbOpen
  let e := sp.e
  let mut e1 := sp.e1
  let act := sp.act
  -- rolling back or aborting after V1: the pending records go under the
  -- derived handover id, after the map is out (`discardDue`, below)
  -- addendum 11: before the promoting full send that follows a
  -- continuation, the successor is armed for V2 (a refusal is logged and
  -- the ordinary promotion goes on: it advances its epoch, the committed
  -- replicas rebuild, no data is lost). That send carries V2 itself (no
  -- new version) while the live map is still V2: the successor commits
  -- only on the exact version it was armed for.
  let contFull := act == .send && contOn && e1.phase == .promoting && !e1.hid.isEmpty && !e1.fullSent
  let liveSt ← stateRef.get
  let liveV := liveSt.nodeMapVersion
  let fixedV : Option Nat := HandoverDrive.fixedVersionIntent contFull e1 liveV (if contFull then Handover.payloadDigest liveSt else "")
  if contFull then
    if let some v2 := e1.v2 then
      let sendV := match fixedV with | some v => v | none => liveV + 1
      if let some fv := fixedV then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the ledger's V2 intent (v{fv}, payload {e1.v2Digest.take 8}, participants {e1.v2Parts}) is sent as it is: the live map is that V2; nothing is committed again"
      else if e1.v2 == some liveV && !e1.v2Digest.isEmpty then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map is at v{liveV} but does not carry the payload the ledger's V2 intent names ({e1.v2Digest.take 8}): it is not resent as that V2; the version-advance path commits and records before it publishes"
      let r ← stepTimed s!"HANDOVER p{e.partition}" "arm on the successor" <| podCmdOf e1.successor ns (WindowProto.armLine e1.gen e1.hid sendV)
      let res := r.bind HandoverDrive.historyResult
      if HandoverDrive.armOk res then
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: successor {e1.successor} armed for v{sendV} (V2 = v{v2}; {res.getD ""})"
        e1 := { e1 with successorArmed := true }
      else
        IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: arm of {e1.hid} for v{sendV} on the successor {e1.successor} answered {res.getD "nothing"}: the ordinary promotion goes on (it advances its epoch; committed replicas rebuild)"
  let armedV := match fixedV with | some fv => fv | none => liveV + 1
  let contArmed := contFull && e1.successorArmed
  let e2 ← if act == .send then do
      -- a V2 carries the successor's pending history intent ids (v2IntentIds)
      let ids ← if e1.phase == .promoting then v2IntentIds e1.partition e1.successor else pure ([], [])
      let v ← stateRef.modifyGet fun cur =>
        let v := match fixedV with
          | some fv => if cur.nodeMapVersion == fv then fv else cur.nodeMapVersion + 1
          | none => cur.nodeMapVersion + 1
        (v, withV2IntentIds { Handover.apply cur e1 with nodeMapVersion := v } ids)
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: {e1.phase} map committed as v{v}"
      -- a window handover's V1 / V1' carry its generation (flared refuses
      -- a map of an older one)
      if e1.gen > 0 then Server.tagMap v e1.gen ""
      sent := true
      if e1.phase == .demoting then v1Sent := v1Sent ++ [(e.partition, e.startedMs)]
      if e1.phase == .promoting then v2Sent := v2Sent ++ [(e.partition, e.startedMs)]
      -- the rollback map (V1'): a window that V1 opened closes when it is confirmed
      if e1.v1.isSome && e1.vBack.isNone
          && (e1.phase == .rollingBack || (e1.phase == .aborted && !e1.noRollback)) then
        vbSent := vbSent ++ [(e.partition, e.startedMs)]
        rbOpen := rbOpen.filter (·.1 != e.partition) ++ [(e.partition, e.startedMs)]
        -- the rollback map lists the pods: the hint of the window that is rolled back is dropped
        hintUseRef.set false
        hintVerifiedRef.set []
        windowHintRef.set none
      -- the armed version must be the committed one: the live map moved
      -- between the arm and this commit otherwise, and the successor
      -- would wait for a version that never goes out (kept unsent: the
      -- next step arms for the new live version)
      -- the successor hold lets the handover's own send through: the full
      -- send armed for exactly this version, or the ordinary promotion
      -- after a refused arm; a version other than the armed one is held
      if contFull && (!contArmed || v == armedV) then ownSends := ownSends ++ [(e1.successor, v)]
      if contArmed then
        if v == armedV then armedSends := armedSends ++ [(e.partition, armedV)]
        else IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the live map moved before the promoting map was committed (armed v{armedV}, committed v{v}): the full send is not recorded; the successor is armed again for the version published next"
      pure (if contArmed && v != armedV then { e1 with successorArmed := false } else Handover.recordSent e1 v)
    else pure e1
  return ({ ac with sent := sent, v1Sent := v1Sent, v2Sent := v2Sent, vbSent := vbSent, rbOpen := rbOpen, ownSends := ownSends, armedSends := armedSends }, e2)

/-- The last pre-gate hold announced, per (partition, old pod UID, attempt): the
    CRITICAL line and the Event are made once per hold, not every pass. -/
initialize preBlockedAnnouncedRef : IO.Ref (List (Nat × String × Nat)) ← IO.mkRef []

/-- An aborted handover whose pre-forward gate never confirmed and whose attempts
    are used up: nothing takes the old master (`Handover.preBlocked`); rolling
    stops (the entry stays in the ledger) and a person decides. CRITICAL log and
    a Warning Event, once per hold; the held count is exported as a gauge. -/
def hoAnnouncePreBlocked (hc : HoCtx) (e : Handover.Entry) (terminating : Bool) : IO Unit := do
  let key := (e.partition, e.oldUid, e.attempt)
  if (← preBlockedAnnouncedRef.get).contains key then return
  preBlockedAnnouncedRef.modify (key :: ·)
  let msg := s!"p{e.partition}: the handover of {e.oldMaster} aborted (attempt {e.attempt}: {e.reason}) with the successor's pre forwards to the old master (an older release) NOT proven harmless; the old master is NOT taken by any promotion path while its process lives{if terminating then " (it is Terminating: its preStop keeps the process alive, the hold ends when the pod is gone)" else ""}; rolling is stopped; a person decides (RUNBOOK #handover-pre-unconfirmed)"
  IO.eprintln s!"[flare-operator] CRITICAL: {msg}"
  Bridge.emitEvent hc.crName hc.ns "FlareHandoverPreUnconfirmed" msg true

set_option maxRecDepth 2048 in
-- (stage 14: the phase-change line, the close of a finished handover and the entry into the tick's ledger)
def hoFinish (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (rd : HoRd) (sp : HoStep) (e2 : Handover.Entry) : IO HoAcc := do
  let contOn := hc.contOn
  let cfg := hc.cfg
  let epochRef := hc.epochRef
  let now := tk.now
  let pods := tk.pods
  let mut out := ac.out
  let mut transit := ac.transit
  let mut discardDue := ac.discardDue
  let mut rbOpen := ac.rbOpen
  let mut closeLines := ac.closeLines
  let e := sp.e
  let act := sp.act
  let loggedPhase := sp.loggedPhase
  let loggedPhaseMs := sp.loggedPhaseMs
  let casSave := hoCasSave hc
  if e2.phase != loggedPhase then
    let nowMs ← IO.monoMsNow
    IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} {e.oldMaster} -> {e.successor}: {loggedPhase} -> {e2.phase} after {nowMs - loggedPhaseMs} ms (since start {nowMs - e.startedMs} ms)"
  -- a rollback map not confirmed in its own tick is confirmed now (every
  -- pod applied it): its window closes, once (the ledger flag)
  let rbClose := act == .finish && Handover.rbCloseDue e
  let e2 ← if rbClose then do
      let t ← IO.monoMsNow
      let line := match rbOpen.lookup e.partition with
        | some st0 => s!"[flare-operator] HANDOVER p{e.partition} master-absent window closes: rollback published and confirmed (since start {t - st0} ms; confirmed after the publish tick)"
        | none => s!"[flare-operator] HANDOVER p{e.partition} master-absent window closes: rollback published and confirmed (resumed: the window was opened by an earlier pass of another process or leader term; its duration is not measured here)"
      closeLines := closeLines ++ [line]
      rbOpen := rbOpen.filter (·.1 != e.partition)
      windowClosed s!"p{e.partition} (rollback)"
      pure (Handover.markRbClosed e2)
    else pure e2
  if HandoverDrive.derivedDiscardDue contOn e2 then discardDue := discardDue ++ [e2]
  if act == .finish then
    if Handover.preBlocked e2 && !Handover.retryable cfg e2 then
      hoAnnouncePreBlocked hc e2 (pods.any fun p => e2.isOldPod p.toNodeKey p.uid && p.terminating)
    if e2.phase == .done then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} done in {now - e.startedMs} ms: {e.successor} is the master; {e.oldMaster} is a proxy"
      -- (a window whose V2 publish was not confirmed in its own tick closes here: its account is logged once)
      windowClosed s!"p{e.partition} (done)"
      -- the new master still holds the WAL pin: released once the
      -- continued replicas passed S (see runWalPinReleases)
      if contOn && !e2.hid.isEmpty then
        if let some sq := e2.contSeq then
          let keysDue := if e2.committed.isEmpty then e2.prepared.map Prod.fst else e2.committed
          let due : HandoverDrive.ReleaseDue :=
            { hid := e2.hid, master := e2.successor, seq := sq, prepared := keysDue, untilMs := now + 300000 }
          releaseDueRef.modify (· ++ [due])
      return { ac with out := out, transit := transit, closeLines := closeLines, rbOpen := rbOpen, discardDue := discardDue }
    -- a planned handover (the pod not Terminating) that gave up: the old
    -- master keeps serving; its delete stays refused (no marker kept)
    let oldTerminating := pods.any fun p => e2.isOldPod p.toNodeKey p.uid && p.terminating
    if e2.phase == .aborted && !oldTerminating && !Handover.retryable cfg e2 then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition}: the planned handover of {e2.oldMaster} gave up ({e2.reason}); it stays the master and is not deleted"
      -- a pre-gate hold stays in the ledger (`keptAfterGaveUp`): its old master is
      -- held out of the one-map drain and rolling stays busy (announced above)
      if !Handover.keptAfterGaveUp e2 then
        return { ac with out := out, transit := transit, closeLines := closeLines, rbOpen := rbOpen, discardDue := discardDue }
    if e2.v1.isNone then
      IO.eprintln s!"[flare-operator] HANDOVER p{e.partition} not started ({e2.reason}); the one-map drain applies"
  else if e2.phase != .requested then
    transit := true
  -- the leader epoch the guarded write carried (casSave stamps it too)
  let ep ← epochRef.get
  let lep ← Bridge.ledgerEpochNow ep
  let e2 := if ep > 0 && HandoverDrive.guarded contOn e2 then { e2 with leaderEpoch := lep } else e2
  out := { entries := out.entries ++ [e2] }
  return { ac with out := out, transit := transit, closeLines := closeLines, rbOpen := rbOpen, discardDue := discardDue }

set_option maxRecDepth 2048 in
-- (tick end: an armed promoting map the successor never got is armed and sent again, within the pass's bound)
def hoArmedRetry (hc : HoCtx) (tk : HoTick) (ac : HoAcc) (out0 led0 : Handover.Ledger) (confirmed0 : Bool) : IO (Handover.Ledger × Handover.Ledger × Bool) := do
  let ns := hc.ns
  let stateRef := hc.stateRef
  let publish := hc.publish
  let pods := tk.pods
  let bound := tk.bound
  let armedSends := ac.armedSends
  let mut out := out0
  let mut led := led0
  let mut confirmed := confirmed0
  let persist := hoPersist hc
  if !armedSends.isEmpty then
    let mut reached : List (Nat × Nat) := []
    for (p, av) in armedSends do
      if let some x := out.entries.find? (·.partition == p) then
        if ← armedSendReached pods ns x av then reached := reached ++ [(p, av)]
    let sentFor := fun (p : Nat) (av : Nat) => if reached.contains (p, av) then [av] else []
    let reopened := armedSends.filter fun (p, av) =>
      out.entries.any fun x => x.partition == p && x != Handover.reopenUnsentFullSend x av (sentFor p av)
    if !reopened.isEmpty then
      out := { entries := out.entries.map fun x =>
        match reopened.find? (·.1 == x.partition) with
        | some (_, av) => Handover.reopenUnsentFullSend x av (sentFor x.partition av)
        | none => x }
      led := out
      handoverRef.set out
      for (p, av) in reopened do
        IO.eprintln s!"[flare-operator] HANDOVER p{p}: the promoting map v{av} the successor was armed for did NOT reach it (never published: skipped or held; or broadcast but not delivered to it: the live map moved on); the full send is reopened and the successor is armed again for the version published next"
      let _ ← persist out
      -- the same round arms and sends again (at most `armRetryMax`
      -- times, while the pass's bound allows): a skip is caused by a
      -- registration, and waiting for the next round (its reads and
      -- status write) cost ~3 s each. Each try arms the successor for
      -- live + 1, commits only if the live map is still where the arm
      -- looked (else nothing is committed and the next try arms again),
      -- and publishes through the same fences (lease, persisted version,
      -- publication gate, live-map check). What is not published stays
      -- reopened: the next round takes over, as above.
      let mut todo := reopened.map (·.1)
      let mut tries := 0
      while !todo.isEmpty && Handover.armRetryInBound tries (← IO.monoMsNow) bound do
        tries := tries + 1
        let mut commits : List (Nat × Nat) := []
        let mut gone : List Nat := []
        for p in todo do
          let some x := out.entries.find? (·.partition == p) | continue
          if !Handover.armRetryDue x (tries - 1) then continue
          let liveV := (← stateRef.get).nodeMapVersion
          let r ← stepTimed s!"HANDOVER p{p}" "arm on the successor (retry)" <| podCmdOf x.successor ns (WindowProto.armLine x.gen x.hid (liveV + 1))
          let res := r.bind HandoverDrive.historyResult
          if res == some "refused:no_pending" then
            -- flared removes the pending record when it commits: the
            -- successor committed the version it was armed for (the map
            -- reached it after all). The send is put back as sent, nothing
            -- is armed or promoted again; the epoch check rules as usual
            IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retry's arm of {x.hid} on {x.successor} answered refused:no_pending: it already committed the armed version (or its record expired); the full send is kept as sent, not armed or promoted again"
            let x2 := { x with fullSent := true, successorArmed := true }
            out := { entries := out.entries.map fun y => if y.partition == p then x2 else y }
            led := out
            handoverRef.set out
            gone := gone ++ [p]
            continue
          if !HandoverDrive.armOk res then
            IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retry's arm of {x.hid} for v{liveV + 1} on {x.successor} answered {res.getD "nothing"}; the next round arms it again"
            continue
          let ids ← v2IntentIds x.partition x.successor
          let committed ← stateRef.modifyGet fun cur =>
            match Handover.armRetryCommit liveV cur.nodeMapVersion with
            | some v => (some v, withV2IntentIds { Handover.apply cur x with nodeMapVersion := v } ids)
            | none => (none, cur)
          match committed with
          | none =>
            IO.eprintln s!"[flare-operator] HANDOVER p{p}: the live map moved again before the retry's commit (armed for v{liveV + 1}, nothing committed); armed again"
          | some v =>
            IO.eprintln s!"[flare-operator] HANDOVER p{p}: promoting map committed as v{v} (retry {tries}, armed for v{liveV + 1})"
            let x2 := Handover.recordSent { x with successorArmed := true } v
            out := { entries := out.entries.map fun y => if y.partition == p then x2 else y }
            led := out
            handoverRef.set out
            commits := commits ++ [(p, v)]
        if !commits.isEmpty then
          confirmed ← withOwnSends (commits.filterMap fun (p, v) =>
              (out.entries.find? (·.partition == p)).map fun y => (y.successor, v)) (publish (hoScopeEntries out.entries) "handover")
          -- the same evidence as for the first send: a retried map counts
          -- as sent when every pod confirmed it or the successor's reading
          -- does not say it missed it
          let mut reachedNow : List Nat := []
          for (p, v) in commits do
            if let some y := out.entries.find? (·.partition == p) then
              if ← armedSendReached pods ns y v then reachedNow := reachedNow ++ [p]
          out := { entries := out.entries.map fun y =>
            match commits.find? (·.1 == y.partition) with
            | some (_, v) => Handover.reopenUnsentFullSend y v (if reachedNow.contains y.partition then [v] else [])
            | none => y }
          led := out
          handoverRef.set out
          todo := todo.filter fun p => !reachedNow.contains p
          for (p, v) in commits do
            if reachedNow.contains p then
              IO.eprintln s!"[flare-operator] HANDOVER p{p}: the retried promoting map v{v} reached the successor (retry {tries})"
        todo := todo.filter fun p => !gone.contains p
      if !todo.isEmpty then
        IO.eprintln s!"[flare-operator] HANDOVER {todo}: the promoting full send is still not published after {tries} retries; the next round arms it again"
      let _ ← persist out
  return (out, led, confirmed)

set_option maxRecDepth 2048 in
-- (the tick's end: the ledger save, the publish of the maps sent, the window's seal and the rollback's close; true = the pass ends here)
def hoTickEnd (hc : HoCtx) (tk : HoTick) (ac : HoAcc) : IO (HoAcc × Bool) := do
  let crName := hc.crName
  let ns := hc.ns
  let stateRef := hc.stateRef
  let publish := hc.publish
  let route := hc.route
  let prewarm := hc.prewarm
  let contOn := hc.contOn
  let winOn := hc.winOn
  let rebaseRef := hc.rebaseRef
  let pods := tk.pods
  let mut out := ac.out
  let sent := ac.sent
  let v1Sent := ac.v1Sent
  let v2Sent := ac.v2Sent
  let vbSent := ac.vbSent
  let armedSends := ac.armedSends
  let ownSends := ac.ownSends
  let discardDue := ac.discardDue
  let deferredV2 := ac.deferredV2
  let mut rbOpen := ac.rbOpen
  let closeLines := ac.closeLines
  let mut immediate := ac.immediate
  let mut skipSleep := ac.skipSleep
  let mut sealedAtMs := ac.sealedAtMs
  let mut v1PubMs := ac.v1PubMs
  let mut sealMs := ac.sealMs
  let mut routed := ac.routed
  let mut led := ac.led
  let casSave := hoCasSave hc
  let persist := hoPersist hc
  let before := tk.led
  -- a refused write of this tick: the entry is the stored one (casSave),
  -- and nothing of this tick is written over it
  let rebased ← rebaseRef.modifyGet fun r => (r, none)
  if let some rb := rebased then
    out := rb
    handoverDirtyRef.set false
  led := out
  -- the node guard reads the ledger between ticks (a promote map committed
  -- here shows the old master as a proxy before the handover is done)
  handoverRef.set out
  -- the ledger is saved; the close lines it records are logged after the
  -- save only (a failed save keeps them for the next successful one; if the
  -- process is gone by then, the persisted ledger still says "open" and the
  -- resuming process logs the close — once either way)
  pendingCloseRef.modify (· ++ closeLines)
  -- the versions just sent and the other phase changes (the phase that
  -- asked for each map was saved before it was committed)
  -- a window's V2 is written AFTER it is published (the node-side records and the
  -- intent decided before the window carry a restart in between)
  let winV2 := v2Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen > 0
  -- (B) a continuation's V2 (the ledger names it already) is written after its
  -- publish too — unless this tick also sends another entry's V1 / V1' (their
  -- record precedes their publish, and the tick's write carries it)
  let deferV2 := !deferredV2.isEmpty && v1Sent.isEmpty && vbSent.isEmpty
    && (HandoverDrive.v2Unrecorded out.entries (← handoverDurableRef.get).entries).isEmpty
    && deferredV2.all fun p => v2Sent.any (·.1 == p)
  let postV2 := winV2 || deferV2
  if !postV2 && rebased.isNone && HandoverDrive.tickEndWriteNeeded before out (← handoverDirtyRef.get) then
    let _ ← stepTimed "HANDOVER" "status write (tick end)" (persist out)
  if sent then
    -- the master-absent window (E2E NodeOpsSwitch reads these lines: E2E/AbsentWindow.lean):
    -- it opens when the demote map V1 starts to be published (it can first
    -- take effect on a pod from here) and closes when the promoting map V2's
    -- publication has completed and every pod confirmed it, or when the
    -- ROLLBACK map (V1') has (here, or at the tick that sees every pod on it)
    -- the window's participants (the node keys whose answers end a send inside
    -- it) and the V1 prewarm, before the window opens (see prewarmWindowPublish)
    let winV1 := v1Sent.filterMap fun (p, _) =>
      (out.entries.find? (·.partition == p)).bind fun x => if x.gen > 0 then some x else none
    let winV2Ent := armedSends.filterMap fun (p, _) =>
      (out.entries.find? (·.partition == p)).bind fun x => if x.gen > 0 then some x else none
    let allWin := (v1Sent.length == winV1.length) && (armedSends.length == winV2Ent.length) && winOn
    -- the lease reading, the persisted map and the pod list are taken before
    -- the window opens whichever sequence this is (V1 is the first send
    -- that takes effect on a pod; nothing here does)
    -- the scope stands from here (the entry that opens the window is durable): the prewarm's
    -- fence, the V1 publish and the window's status writes answer from the keeper view
    hoBindWindow hc.identity out.entries
    if !v1Sent.isEmpty && !(← Bridge.windowScopeBound) then Bridge.noteScopeAbsent "V1 prewarm"
    if !v1Sent.isEmpty then prewarm (hoScopeEntries out.entries)
    -- (a) the participants the handover was decided for are the pods the list taken just before V1 shows
    if !v1Sent.isEmpty then
      windowHintBeforeV1 (v1Sent.filterMap fun (p, _) => out.entries.find? (·.partition == p))
    -- the account of the window's API calls opens with its first byte (WindowApiLog)
    if !v1Sent.isEmpty then WindowApiLog.openWindow
    let pubStart ← IO.monoMsNow
    for (p, st0) in v1Sent do
      IO.eprintln s!"[flare-operator] HANDOVER p{p} master-absent window opens: V1 publish begins (since start {pubStart - st0} ms)"
    if let some t := sealedAtMs then if !v2Sent.isEmpty then
      IO.eprintln s!"[flare-operator] WINDOW TIMING: sealed -> V2 publish begins: {pubStart - t} ms (the tick's reads, the V2 commit and the tick head)"
    let required : Option (List String) :=
      if allWin && (!winV1.isEmpty || !winV2Ent.isEmpty) then
        some ((winV1.flatMap fun x => HandoverWindow.requiredV1 x.oldMaster x.successor (x.prepared.map (·.1)))
          ++ (winV2Ent.flatMap fun x => HandoverWindow.requiredV2 x.successor (x.prepared.map (·.1)))).eraseDups
      else none
    if let some ks := required then
      IO.eprintln s!"[flare-operator] WINDOW: this send ends on the answers of {ks} (the others get {HandoverWindow.stragglerMs} ms more and are retried after the window)"
    -- TEST SEAM (FLARE_TEST_ARMED_DROP_DIR): this broadcast leaves the armed
    -- successor out, and the round waits for the live map to advance
    let dropDir ← if armedSends.isEmpty then pure none else
      armedDropArm (armedSends.filterMap fun (p, _) => out.entries.find? (·.partition == p) |>.map (·.successor))
    let confirmed0 ← withRequired required (withOwnSends ownSends (publish (hoScopeEntries out.entries) "handover"))
    if !armedSends.isEmpty then v2CrashPoint "after-full-publish"
    let mut confirmed := confirmed0
    if let some dir := dropDir then
      armedDropAdvance stateRef dir armedSends crName ns
        (armedSends.filterMap fun (p, _) => out.entries.find? (·.partition == p) |>.map (·.successor))
    let pubEnd ← IO.monoMsNow
    if !v1Sent.isEmpty then
      v1PubMs := pubEnd - pubStart
      IO.eprintln s!"[flare-operator] WINDOW TIMING: V1 publish took {v1PubMs} ms (confirmed={confirmed})"
      -- the ordinary sequence: V1 reached every pod (the old master's reply
      -- included); the drain is read at once, not after the loop's sleep and
      -- a new pod list (the pass's list stands, as in the window's own steps)
      if confirmed && !winOn && !contOn
          && v1Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen == 0 && x.phase == .demoting then
        immediate := true
      -- the continuation sequence without a window generation (gen 0): the prepare's
      -- reads follow V1 and its barrier waits on the old master's drain, so
      -- the sleep before the tick head is master-less time (49554220651:
      -- 183 ms from V1 confirmed to the head's reads)
      if confirmed && contOn
          && v1Sent.any fun (p, _) => out.entries.any fun x => x.partition == p && x.gen == 0 && x.phase == .demoting then
        skipSleep := true
    -- an armed version that was never delivered to the successor is not a
    -- sent map: it commits only on that exact version, and nothing else
    -- would arm it again. Two cases: the publish never started (SKIPPED
    -- because the live map moved after the commit, or HELD), or it started
    -- and was not confirmed by every pod and the successor's own reading
    -- shows it missed it (`armedSendReached`). The send is reopened here and
    -- the loop's next round (bounded by `bound`, as every round is) arms it
    -- for the version really published. A version that reached the
    -- successor, or that it already committed, stays sent.
    let (outR, ledR, confirmedR) ← hoArmedRetry hc tk ac out led confirmed
    out := outR
    led := ledR
    confirmed := confirmedR
    for (p, st0) in v2Sent do
      if confirmed then
        IO.eprintln s!"[flare-operator] HANDOVER p{p} master-absent window closes: V2 published and confirmed (since start {pubEnd - st0} ms; publish took {pubEnd - pubStart} ms)"
        IO.eprintln s!"[flare-operator] WINDOW TIMING p{p}: V1 publish {v1PubMs} ms, sealing {sealMs} ms, sealed -> V2 publish begins {match sealedAtMs with | some t => pubStart - t | none => 0} ms, V2 publish {pubEnd - pubStart} ms"
        windowClosed s!"p{p}"
    if postV2 && (out != before || (← handoverDirtyRef.get)) then
      let _ ← stepTimed "HANDOVER" "status write (after V2)" (persist out)
    -- the 100 ms window: V1 is out. The old master is fenced and drained on
    -- its own node (`fence_report`), re-validated, and the successor and the
    -- replicas are sealed — then the loop goes on at once with V2
    if winOn then
      for (p, _) in v1Sent do
        match out.entries.find? (·.partition == p) with
        | some x =>
          if x.gen > 0 && x.phase == .demoting then
            match ← windowSeq ns x pods (do pure (← stateRef.get).nodeMapVersion) (← IO.monoMsNow) with
            | .sealed e' | .rollBack e' =>
              sealedAtMs := some (← IO.monoMsNow)
              sealMs := (← IO.monoMsNow) - pubEnd
              out := { entries := out.entries.map fun y => if y.partition == p then e' else y }
              led := out
              handoverRef.set out
              immediate := true
            | .stopped | .again => pure ()
        | none => pure ()
    -- TEST SEAM (FLARE_TEST_HANDOVER_RB_EXIT_FILE, unset in production):
    -- while the named file exists, the pass ends right after the rollback
    -- map V1' was published, as a lost lease or a failed API call would
    -- (the file is removed: once). The window's close is then the
    -- ledger's, logged by the pass that resumes (node-ops-switch-rollbackloss)
    if !vbSent.isEmpty then
      if let some f ← IO.getEnv "FLARE_TEST_HANDOVER_RB_EXIT_FILE" then
        if ← System.FilePath.pathExists f then
          IO.FS.removeFile f
          IO.eprintln s!"[flare-operator] HANDOVER: TEST SEAM: pass ended after the rollback map was published (FLARE_TEST_HANDOVER_RB_EXIT_FILE); the window's close is left to the next pass"
          handoverRef.set out
          return ({ ac with out := out, led := led, immediate := immediate, skipSleep := skipSleep, sealedAtMs := sealedAtMs, v1PubMs := v1PubMs, sealMs := sealMs, routed := routed, rbOpen := rbOpen }, true)
    if confirmed && !vbSent.isEmpty then
      -- the rollback map was confirmed in its own tick: close the window,
      -- recorded in the ledger first (the line follows the save)
      let ps := vbSent.filter fun (p, _) => out.entries.any fun x => x.partition == p && Handover.rbCloseDue x
      if !ps.isEmpty then
        out := { entries := out.entries.map fun x =>
          if ps.any (·.1 == x.partition) && Handover.rbCloseDue x then Handover.markRbClosed x else x }
        led := out
        handoverRef.set out
        pendingCloseRef.modify (· ++ ps.map fun (p, st0) =>
          s!"[flare-operator] HANDOVER p{p} master-absent window closes: rollback published and confirmed (since start {pubEnd - st0} ms; publish took {pubEnd - pubStart} ms)")
        for (p, _) in ps do rbOpen := rbOpen.filter (·.1 != p)
        windowClosed "(rollback)"
        let _ ← persist out
    -- a promotion published: the partition Service goes to the new master
    -- now, not a pass later (local kind 2026-10-28: per-request clients got
    -- ECONNREFUSED for ~1.3 s after the old master's preStop ended)
    if !routed && out.entries.any (fun x => x.phase == .promoting && x.v2.isSome) then
      route
      routed := true
  -- (P-A) the discards of this tick's aborted / rolled-back entries (idempotent;
  -- repeated on later ticks until every pod confirmed)
  for x in discardDue do
    let hid := HandoverDrive.derivedHid x
    let ok ← discardDerived ns hid (HandoverDrive.derivedDiscardTargets x (discardPodKeys pods (← stateRef.get) x.partition))
    if !ok then
      IO.eprintln s!"[flare-operator] HANDOVER p{x.partition}: the discard of the handover id {hid} is not confirmed on every pod yet; it is sent again next tick (the next attempt waits)"
  return ({ ac with out := out, led := led, immediate := immediate, skipSleep := skipSleep, sealedAtMs := sealedAtMs, v1PubMs := v1PubMs, sealMs := sealMs, routed := routed, rbOpen := rbOpen }, false)

end FlareOperator

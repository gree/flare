/-
  StateMachine/NodeMove.lean — the operator side of the cordon move
  (flare-cordon-proactive-move; design: flare-ci-inputs/decisions/
  NODE-OPS-NOSTOP-IMPLEMENTATION-PLAN-2026-10-26.md section C).

  A Node turns unschedulable (cordon). For each flared pod on it, one at a
  time, the operator

    pending ── (master) ask the ordered handover for a successor on another node
       │       (replica) demote to a proxy
       ▼
    handingOver ── the handover finished: the pod is a proxy
       ▼
    proxied ── remove the serving label (the client Service selects it)
       ▼
    unserved ── wait: the pod's address left the EndpointSlice, no new
       │        connection for a while, no open connection (bounded: then
       │        HOLD as a proxy, alert, never delete; past
       │        unservedTimeoutMs: STUCK, see below)
       ▼
    released ── written ONLY by the operator (CAS). From here no cancel.
       │        The node guard lets an eviction / delete of THIS pod through
       │        (and the operator deletes it itself after a grace)
       ▼
    deleted ── the old pod is gone
       ▼
    resyncing ── the recreated pod (other node) is seated as a replica of its
       │         partition; when Active + synced it gets the serving label back
       │         (past resyncTimeoutMs: STUCK, see below)
       ▼
    done          cancelled: uncordon before `released` (generation + 1; the
                  serving label is restored only AFTER this was persisted)

  STUCK (risk B13, flare-risk-cordon-stuck): `unserved` and `resyncing` (and
  `released` / `deleted`, waiting for the old pod to leave the API and the
  replacement to appear — a pod left Terminating counts too; same deadline
  as `resyncing`) wait
  for something outside the operator (a client that keeps its connection; a
  recreated pod that never syncs). Only one move runs at a time, so before
  this a move waiting there stopped every later move for ever. Past the
  phase's deadline the move is marked `stuck` (a flag, the phase is kept):
  it is reported (status, log, Event, gauge, alert) and no longer counts as
  THE active move, so the next candidate may start. That next move's safety
  does not rest on the stuck one: startBlock counts real copies only, and
  the stuck move's pod holds none (a proxy in `unserved`; a deleted pod and
  a not-yet-synced replacement in `deleted` / `resyncing`). A stuck move never advances
  to `released` (its pod stays held by the node guard, which allows only a
  `released` move) and never becomes the active move again; it still steps
  for its harmless exits: an uncordon cancels a stuck `unserved` move, and a
  stuck `resyncing` move whose pod finally syncs gets its label back (done).

  The whole record is `status.nodeMoves`, written with a compare-and-swap on
  the FlareCluster's resourceVersion, so an operator restart resumes from it
  and the node guard's `admitted` write and the operator's `released` /
  `cancelled` write exclude each other: whichever commits first wins.

  VOLUME PLAN (design CORDON-KEEP-PRECHECK-2026-12-08 v4, on top of
  NODE-REPLACEMENT-VOLUME-POLICY-2026-12-07). There is no setting: before a pod
  is deleted or made a proxy, `planMove` looks at the nodes and the pod's
  volumes and picks, per pod,

    keep    the pod is recreated on its own PVC (data reused, no copy) when a
            node exists that is Ready, schedulable, not tainted against the
            pod, matches its nodeSelector / required nodeAffinity / the PV's
            nodeAffinity, has the free requests and passes the required
            podAntiAffinity;
    reseed  otherwise, when the claim passes the reseed conditions (`assess`:
            one claim, a dynamic provisioner, provisioned-by, reclaim Delete)
            and a node exists (same filters, the StorageClass's
            allowedTopologies instead of the PV's nodeAffinity): the claim is
            deleted and re-provisioned (`reseeding`, S0..S6, `RPhase`);
    blocked neither: NOTHING is changed (the pod is not deleted, not made a
            proxy); the reason is in status.nodeMoves.blocked, an Event and
            FlareCordonMoveBlocked, and the plan is made again every pass (a
            node that appears starts the move by itself).

  A keep move whose recreated pod stays Unschedulable for
  `unschedSwitchMs` while a reseed is possible switches to reseed at S1 (the
  old PV is kept Retain until S6); otherwise the resync deadline makes it
  STUCK as before. A pod with no claim (tmpfs / emptyDir) moves as before.

  reseeding: replaces `released`..`done` for a reseed move. Every step is
  recorded (the Move, with the leader generation) BEFORE its action runs, the
  actions carry UID preconditions, the old PV is made `Retain` first and the
  disk is released only at S6 after a fresh N-1 real-copy check:

    S0 verify        fresh N-1 real copies, claim/PV UIDs and policy as recorded
    S1 retainOld     old PV -> Retain (resourceVersion patch)
    S2 deleteClaim   old PV re-read fresh and still Retain, N-1 again, then the
                     claim is deleted (uid precondition)
    S3 deletePod     the old pod is deleted (uid precondition)
    S4 awaitNewClaim the StatefulSet makes a new claim (another uid, another
                     PV) and pod; a pod stuck on the Terminating old claim is
                     deleted (uid precondition)
    S5 resync        as `resyncing`: the new pod is a synced replica
    S6 releaseOld    N-1 real copies (the new one counts) re-checked, the old
                     PV goes back to Delete; done when the PV is gone / being
                     removed by its provisioner

  Anything that does not match the record, or cannot be read, stops the move
  (`held`, nothing further is changed) and is re-evaluated every pass.

  Everything here is pure; Main reads the observations and carries out the
  action a step asks for AFTER the step's new state is persisted.
-/
import Lean.Data.Json
import FlareOperator.K8s.FlareCluster

namespace FlareOperator.NodeMove

open FlareOperator.K8s

inductive Phase where
  | pending
  | handingOver
  | proxied
  | unserved
  | released
  | deleted
  | resyncing
  /-- reseed move only (replaces released..done): `Move.rs` holds the step -/
  | reseeding
  | done
  | cancelled
  deriving Repr, BEq, Inhabited

def Phase.isFinal : Phase → Bool
  | .done | .cancelled => true
  | _ => false

def Phase.toString : Phase → String
  | .pending => "pending"
  | .handingOver => "handingOver"
  | .proxied => "proxied"
  | .unserved => "unserved"
  | .released => "released"
  | .deleted => "deleted"
  | .resyncing => "resyncing"
  | .reseeding => "reseeding"
  | .done => "done"
  | .cancelled => "cancelled"

instance : ToString Phase := ⟨Phase.toString⟩

def Phase.fromString? : String → Option Phase
  | "pending" => some .pending
  | "handingOver" => some .handingOver
  | "proxied" => some .proxied
  | "unserved" => some .unserved
  | "released" => some .released
  | "deleted" => some .deleted
  | "resyncing" => some .resyncing
  | "reseeding" => some .reseeding
  | "done" => some .done
  | "cancelled" => some .cancelled
  | _ => none

/-- the label the client Service selects on (chart: `<name>-nodes-external`) -/
def servingLabel : String := "flare.gree.net/serving"

/-- the steps of a reseed (design S0..S6); the recorded step is the one to run next -/
inductive RPhase where
  | verify
  | retainOld
  | deleteClaim
  | deletePod
  | awaitNewClaim
  | resync
  | releaseOld
  deriving Repr, BEq, Inhabited

def RPhase.toString : RPhase → String
  | .verify => "verify"
  | .retainOld => "retainOld"
  | .deleteClaim => "deleteClaim"
  | .deletePod => "deletePod"
  | .awaitNewClaim => "awaitNewClaim"
  | .resync => "resync"
  | .releaseOld => "releaseOld"

instance : ToString RPhase := ⟨RPhase.toString⟩

def RPhase.fromString? : String → Option RPhase
  | "verify" => some .verify
  | "retainOld" => some .retainOld
  | "deleteClaim" => some .deleteClaim
  | "deletePod" => some .deletePod
  | "awaitNewClaim" => some .awaitNewClaim
  | "resync" => some .resync
  | "releaseOld" => some .releaseOld
  | _ => none

/-- What a reseed move recorded at its start and keeps updating. -/
structure Reseed where
  phase : RPhase := .verify
  /-- the leader generation (Lease transitions) the step was recorded under -/
  gen : Nat := 0
  claim : String := ""
  claimUid : String := ""
  pv : String := ""
  pvUid : String := ""
  /-- the old PV's reclaimPolicy when the move started (always Delete) -/
  origPolicy : String := "Delete"
  /-- real copies counted by the last S0 check -/
  copies : Nat := 0
  newClaimUid : String := ""
  newPv : String := ""
  /-- a keep move that switched to reseed: the pod holding the name is the
      recreated, Unschedulable one (it never ran), not the recorded pod -/
  switched : Bool := false
  /-- a switched move: the uid of the Unschedulable recreated pod the switch
      was decided on; the steps run only while that very pod holds the name -/
  switchPodUid : String := ""
  deriving Repr, BEq, Inhabited

/-- The baseline of a moving pod's client request counter for the quiet
    check: the counter, the operator's own share of it, when it last grew,
    and the flared process it was read from (reconstruction_boot_id). -/
structure QuietBase where
  total : Nat
  own : Nat
  lastIncrease : Nat
  boot : String
  deriving Repr, BEq, Inhabited

/-- One reading of the counter. The counter is process-local (flared starts it
    at 0): another boot id, or a counter below the baseline, is another
    process — the quiet window starts again (review of 09ce11a: a restarted
    flared's requests stayed below the old count and never reset it). Growth
    beyond the operator's own share also starts it again. -/
def quietStep (prev : Option QuietBase) (total own : Nat) (boot : String) (now : Nat) : QuietBase :=
  let li := match prev with
    | none => now
    | some b =>
      if b.boot != boot || total < b.total || own < b.own then now
      else if total - b.total > own - b.own then now
      else b.lastIncrease
  { total, own, lastIncrease := li, boot }

structure Config where
  /-- partitions need at least this many real copies, the moving one included -/
  minCopies : Nat := 3
  /-- unserved → hold after this (the pod stays a proxy, alert, never deleted) -/
  drainWaitMs : Nat := 120000
  /-- no client request (client_requests; total_connections on an older flared) for this long -/
  quietMs : Nat := 10000
  /-- released → the operator deletes the pod itself after this -/
  evictWaitMs : Nat := 60000
  /-- unserved → STUCK after this (0 = no deadline): the move stops being
      the active one, the pod stays a held proxy (risk B13) -/
  unservedTimeoutMs : Nat := 1800000
  /-- resyncing → STUCK after this (0 = no deadline): the recreated pod never
      became an Active, synced Slave; the move stops being the active one -/
  resyncTimeoutMs : Nat := 1800000
  /-- handover attempts before the move holds -/
  maxHandoverAttempts : Nat := 3
  retryDelayMs : Nat := 5000
  /-- keep: the recreated pod Unschedulable this long → reseed (when possible) -/
  unschedSwitchMs : Nat := 60000
  deriving Repr

structure Move where
  /-- request id: new for every move of a pod -/
  id : String
  /-- bumped by every cancel; `released`/`admitted` bind to (id, generation) -/
  generation : Nat := 1
  node : String
  pod : String
  podUid : String
  /-- the pod's flared node key -/
  key : String
  /-- the pod's role when the move started: "master" / "slave" / "proxy" -/
  role : String
  partition : Int := -1
  phase : Phase := .pending
  /-- master: the node key of the replica that takes over -/
  successor : String := ""
  reason : String := ""
  /-- unserved: the wait bound passed (the pod is held as a proxy; alert) -/
  held : Bool := false
  /-- past its phase's deadline (unserved / resyncing; risk B13): no longer
      the active move, never released; kept across phase changes -/
  stuck : Bool := false
  /-- when it was marked stuck (wall ms) -/
  stuckMs : Nat := 0
  /-- handover attempts so far (master) -/
  attempts : Nat := 0
  /-- AdmissionReview uid the guard last wrote with its allow (audit) -/
  admittedUid : String := ""
  /-- cancelled: the serving label has been put back (or never left) -/
  restored : Bool := false
  startedMs : Nat := 0
  phaseMs : Nat := 0
  releasedMs : Nat := 0
  /-- how long it waited in `unserved` before its release (ms): the client
      Service leaving the pod and its client connections closing (an idle
      persistent client keeps one open up to flared's client idle timeout) -/
  unservedMs : Nat := 0
  /-- the volume policy the move started under ("keep" / "reseed") -/
  volume : String := "keep"
  /-- reseed move: the recorded steps (some from the start, until done) -/
  rs : Option Reseed := none
  /-- keep move: the reseed that was possible at the start (the fallback of the
      switch); none = not possible -/
  alt : Option Reseed := none
  /-- keep move: since when the recreated pod is Unschedulable (0 = it is not) -/
  unschedMs : Nat := 0
  /-- reseed move: the provisioner's last ProvisioningFailed message for the new
      claim ("" = none): an actual failure the plan could not predict -/
  placeFail : String := ""
  deriving Repr, BEq, Inhabited

/-- A pod that cannot be moved now (under minCopies, ...): what is shown. -/
structure Blocked where
  pod : String
  node : String
  reason : String
  deriving Repr, BEq, Inhabited

/-- The phases of a capacity reservation (design-cordon-reservation §3). -/
inductive RsvPhase where
  | requested
  | waiting
  | bound
  | handoff
  | held
  | gone
  deriving Repr, BEq, Inhabited

def RsvPhase.toString : RsvPhase → String
  | .requested => "requested"
  | .waiting => "waiting"
  | .bound => "bound"
  | .handoff => "handoff"
  | .held => "held"
  | .gone => "gone"

instance : ToString RsvPhase := ⟨RsvPhase.toString⟩

def RsvPhase.fromString? : String → Option RsvPhase
  | "requested" => some .requested
  | "waiting" => some .waiting
  | "bound" => some .bound
  | "handoff" => some .handoff
  | "held" => some .held
  | "gone" => some .gone
  | _ => none

/-- A reservation Pod that asks the cluster autoscaler for a node: the record
    is written (CAS) BEFORE the pod is made. Keyed by the flared pod and its UID. -/
structure Reservation where
  /-- "rv<seq>-<podUid8>" -/
  id : String
  pod : String
  podUid : String
  node : String
  /-- "" until the move starts -/
  moveId : String := ""
  /-- the key of the request unit; NEVER reused for another request of the pod UID -/
  attempt : Nat := 1
  /-- attempts of this request chain (a retry before `released` adds one) -/
  tries : Nat := 1
  /-- "<cluster>-rsv-<podUid8>-<attempt>" -/
  podName : String
  phase : RsvPhase := .requested
  createdMs : Nat := 0
  phaseMs : Nat := 0
  deadlineMs : Nat := 0
  /-- the node the reservation runs on ("" until bound) -/
  boundNode : String := ""
  /-- the uid of the reservation pod once seen (deletes carry it as a precondition) -/
  rsvUid : String := ""
  /-- the leader generation that wrote the step -/
  gen : Nat := 0
  reason : String := ""
  /-- held: no new request for this pod before it -/
  holdUntilMs : Nat := 0
  /-- after the hand-off: the recreated pod is still being watched (its bind is not judged yet). Survives
      `gone`: a `P'` that stays Pending and binds after `R` is collected is still checked -/
  watch : Bool := false
  /-- the recreated pod was bound in violation of a constraint (the text); moves are stopped while it holds -/
  violation : String := ""
  deriving Repr, BEq, Inhabited

/-- how long a detected placement violation stops the moves (ms): 24 h from the detection -/
def violationStopMs : Nat := 86400000

/-- One consumed request unit (the cap on reservation REQUESTS, §5). -/
structure ReqUnit where
  cluster : String
  podUid : String
  attempt : Nat
  atMs : Nat
  deriving Repr, BEq, Inhabited

/-- Live reservations: a pod may exist for them -/
def Reservation.live (r : Reservation) : Bool :=
  r.phase == .requested || r.phase == .waiting || r.phase == .bound || r.phase == .handoff

structure Ledger where
  /-- the next request id number -/
  seq : Nat := 0
  moves : List Move := []
  blocked : List Blocked := []
  /-- capacity reservations (off by default: empty, and not written when empty) -/
  reservations : List Reservation := []
  /-- the request units of the window (§5) -/
  reqHistory : List ReqUnit := []
  deriving Repr, BEq, Inhabited

/-- the plan was right on paper but the cluster could not place the move:
    the recreated pod is Unschedulable, or the new volume failed to provision
    (status, Event, gauge, alert FlareCordonMoveCannotPlace) -/
def Move.cannotPlace (m : Move) : Bool :=
  !m.phase.isFinal && (m.unschedMs > 0 || !m.placeFail.isEmpty)

/-- Finished and nothing left to do (a cancelled move still owes the serving label). -/
def Move.finished (m : Move) : Bool :=
  m.phase == .done || (m.phase == .cancelled && m.restored)

/-- A recreated pod was bound in violation of a constraint and its record is still within the stop window:
    no further move starts (design §4.4 (4), conservative; the text says why). -/
def Ledger.violationHalt (l : Ledger) (now : Nat) : Option String :=
  (l.reservations.find? fun r => !r.violation.isEmpty && now < r.holdUntilMs).map fun r =>
    s!"moves are stopped: the recreated pod {r.pod} was bound in violation of a constraint ({r.violation}); no further move starts until {violationStopMs / 3600000} h after it, or until the record is cleared by hand"

/-- The record of `m0` to step in the move loop of a pass: the ledger's LATEST one, since the reservation step earlier in
    the same pass may have stopped the move for a violation (`haltForViolation`). none = no transition and no action
    this pass: the move is gone or finished, it was stopped earlier in this very pass (`m0`, read at the start of the
    pass, was not stuck), or it is stuck while a violation of its reservation holds (`violationStopMs`, or until the
    record is cleared by hand). A move stuck for a deadline alone is stepped as before. -/
def Ledger.moveForStep (l : Ledger) (m0 : Move) (now : Nat) : Option Move :=
  match l.moves.find? (·.id == m0.id) with
  | none => none
  | some m =>
    if m.finished then none
    else if m.stuck && !m0.stuck then none
    else if m.stuck && l.reservations.any (fun r => r.moveId == m.id && !r.violation.isEmpty && now < r.holdUntilMs) then none
    else some m

/-- THE running move (one at a time). A stuck move is not it: it waits on
    something outside the operator, holds no copy, and is never released, so
    it does not stop the next move (risk B13). -/
def Ledger.active (l : Ledger) : Option Move := l.moves.find? fun m => !m.finished && !m.stuck

/-- moves past their phase's deadline, not finished (status / gauge / alert) -/
def Ledger.stuckMoves (l : Ledger) : List Move := l.moves.filter fun m => !m.finished && m.stuck

def Ledger.forPod (l : Ledger) (pod : String) : Option Move :=
  l.moves.find? fun m => m.pod == pod && !m.finished

/-- a pod's serving label is not put back by the generic label pass while
    this holds (a move owns it) -/
def Ledger.ownsLabel (l : Ledger) (pod : String) : Bool := (l.forPod pod).isSome

def Ledger.upsert (l : Ledger) (m : Move) : Ledger :=
  { l with moves := if l.moves.any (·.id == m.id) then l.moves.map (fun x => if x.id == m.id then m else x)
                    else l.moves ++ [m] }

/-- the finished moves are kept for the audit, the last few only -/
def Ledger.trim (l : Ledger) (keep : Nat := 6) : Ledger :=
  let fin := l.moves.filter (·.finished)
  let drop := fin.length - keep
  let dropIds := (fin.take drop).map (·.id)
  { l with moves := l.moves.filter fun m => !dropIds.contains m.id }

/-- Keys held out of the map's assignment while a move runs: the pod that is
    being emptied must not be seated again as a replica by the pass that
    sees its partition short of one (it is demoted ON PURPOSE), and the
    successor waits for the handover's promotion. -/
def Ledger.heldKeys (l : Ledger) : List String :=
  l.moves.foldl (fun acc m =>
    if m.finished then acc
    else match m.phase with
      -- a slave is demoted while its move is still pending (step: .demote):
      -- held from then on, or the same pass seats it again as a replica
      -- (41136280524 C2: demoted every pass, never proxied)
      | .pending =>
        (if m.successor.isEmpty then acc else acc ++ [m.successor]) ++ (if m.role == "slave" then [m.key] else [])
      | .handingOver => (if m.successor.isEmpty then acc else acc ++ [m.successor]) ++ [m.key]
      | .proxied | .unserved | .released => acc ++ [m.key]
      | .deleted => acc ++ [m.key]
      -- the pod is deleted and its volume re-provisioned: held until the new
      -- pod is seated (S5 on, like resyncing)
      | .reseeding =>
        (match m.rs with
         | some r => if r.phase == .resync || r.phase == .releaseOld then acc else acc ++ [m.key]
         | none => acc ++ [m.key])
      | .resyncing | .done | .cancelled => acc) []

-- ═══════════════════════════════════════════════════════════════════════
-- Real copies (plan C.5)
-- ═══════════════════════════════════════════════════════════════════════

/-- One copy of a partition as Main read it. -/
structure CopyFact where
  key : String
  nodeName : String
  /-- Active in the map and its pod Ready, not Terminating -/
  active : Bool
  /-- same history as the master: copy identity consistent, same lineage and
      source epoch (StatsObservation.repairSourceVerdict says none) -/
  sameHistory : Bool
  /-- a replica repair is open for it -/
  repairOpen : Bool
  /-- the master dropped / failed writes to it since the ledger started -/
  dropIncreased : Bool
  deriving Repr, BEq, Inhabited

/-- A copy is on the master's history only when BOTH report the same
    `rocksdb_master_id` and `rocksdb_source_epoch` — a value missing on
    either side is not a match (two missing values compared equal: risk
    B14) — and the copy is not reported inconsistent or quarantined. -/
def sameHistoryOf (mMasterId mEpoch cMasterId cEpoch : Option String)
    (consistent quarantined : Option Nat) : Bool :=
  consistent != some 0 && quarantined != some 1
    && (match mMasterId, cMasterId with | some a, some b => a == b | _, _ => false)
    && (match mEpoch, cEpoch with | some a, some b => a == b | _, _ => false)

/-- Copies that still count while the pods of the `excluded` nodes are away:
    on another node, Active, same history, no open repair, no new drop.
    `next` excludes the moving pod's node only (user decision 2026-11-01, C7
    option B): a copy on ANOTHER cordoned node counts — the node guard holds
    that pod's eviction until its own move is released, and one move runs at
    a time, so it stays while this one is away. -/
def realCopies (excluded : List String) (cs : List CopyFact) : Nat :=
  (cs.filter fun c => !c.nodeName.isEmpty && !excluded.contains c.nodeName
    && c.active && c.sameHistory && !c.repairOpen && !c.dropIncreased).length

/-- A move that may start, but every real copy left while it runs is on
    ANOTHER cordoned node (C7 option B): allowed, with a warning (user
    2026-11-01) — that node is about to be drained too. -/
def leavesOnlyCordoned (cordoned : List String) (node : String) (others : List CopyFact) : Bool :=
  realCopies [node] others > 0 && realCopies cordoned others == 0

/-- Why a pod may NOT be moved now, or none. `movingCopy` = the pod itself
    holds a copy of the partition (master / replica); `others` are the other
    copies of the partition. The partition keeps `real` copies while this one
    is away and must still have `minCopies` counting the moving copy. -/
def startBlock (cfg : Config) (role : String) (excluded : List String) (others : List CopyFact) : Option String :=
  if role == "proxy" then none
  else
    let real := realCopies excluded others
    let need := cfg.minCopies - 1
    if real < 1 then
      some s!"no other real copy of the partition would remain (0 of {others.length} other copies are Active, on another node, with the same history, without an open repair); not started — it starts when one is"
    else if real < need then
      some s!"only {real} real copy(ies) would remain besides this one; nodeReplacement.minCopies is {cfg.minCopies} (needs {need}); not started — add a copy or lower minCopies (an accepted risk)"
    else none

-- ═══════════════════════════════════════════════════════════════════════
-- One step
-- ═══════════════════════════════════════════════════════════════════════

/-- The pod now named like the move's pod (it may be the recreated one). -/
structure CurPod where
  uid : String
  terminating : Bool
  ready : Bool
  serving : Bool
  role : Option FlareRole
  /-- Active in the map -/
  active : Bool
  /-- the replica is synced: eligible read source (R3) -/
  synced : Bool
  /-- Pending, not scheduled: PodScheduled=False, reason Unschedulable -/
  unschedulable : Bool := false
  deriving Repr, BEq, Inhabited

inductive HandoverView where
  /-- no handover entry for the partition -/
  | none
  | running
  | aborted (why : String)
  deriving Repr, BEq, Inhabited

/-- the claim as read now (reseed) -/
structure ClaimView where
  uid : String
  terminating : Bool
  volumeName : String
  deriving Repr, BEq, Inhabited

/-- a PersistentVolume as read now (reseed) -/
structure PvView where
  uid : String
  reclaim : String
  /-- metadata.resourceVersion: the patch of the policy is conditional on it -/
  rv : String := ""
  /-- has a deletionTimestamp: the provisioner is removing it -/
  deleting : Bool := false
  deriving Repr, BEq, Inhabited

/-- What a reseed step reads FRESH for the pass (none = unreadable; an inner
    none = not found). Never a value kept from an earlier pass. -/
structure ReseedObs where
  /-- the leader generation now (Lease transitions) -/
  gen : Nat := 0
  /-- real copies of the partition: S0/S2 besides the moving pod, S6 with the
      new copy; none = could not be counted -/
  copies : Option Nat := none
  claim : Option (Option ClaimView) := none
  pv : Option (Option PvView) := none
  deriving Repr, BEq, Inhabited

structure Obs where
  nowMs : Nat
  nodeCordoned : Bool
  cur : Option CurPod := none
  handover : HandoverView := .none
  /-- the successor is the partition's master in the map -/
  successorIsMaster : Bool := false
  /-- the pod's address is in an EndpointSlice of the client Service (none = unread) -/
  inEndpoints : Option Bool := none
  /-- how long no client request arrived (none = unread) -/
  quietMs : Option Nat := none
  currConnections : Option Nat := none
  /-- flared's own view (stats own_role) says proxy (none = unread) -/
  ownProxy : Option Bool := none
  rs : ReseedObs := {}
  /-- reseed S4/S5: the provisioner's ProvisioningFailed message for the new
      claim while it is unbound ("" = none, or not read) -/
  provisionFailed : String := ""
  /-- keep move: nodes a reseed could use now (planned again by Main once the
      recreated pod has been Unschedulable long enough; none = not read) -/
  altNodes : Option Nat := none
  /-- capacity reservation (design-cordon-reservation): the room the move
      relies on was lost before `released` (R evicted / preempted, the node went
      wrong); the move goes back (cancel) and the room is asked for again -/
  roomLost : Bool := false
  /-- capacity reservation: the move is not released while this is set (the
      placement of the recreated pod on the candidate node is not verified, or
      refused; §4.6); the text is the reason -/
  releaseHold : Option String := none
  /-- the move's reservation is in `requested` / `waiting` / `bound` / `handoff` (§4.5) -/
  rsvInPlay : Bool := false
  /-- the move's reservation ended (phaseMs of a `gone` / `held` record; 0 = none) -/
  rsvEndMs : Nat := 0
  deriving Repr

/-- what a reseed step asks Main to do AFTER its record was written -/
inductive RAction where
  /-- old PV -> Retain, patch conditional on the resourceVersion just read -/
  | retainOld
  /-- re-read the old PV, only if it is still Retain delete the claim (uid precondition) -/
  | deleteClaim
  | deletePod
  /-- a pod made while the old claim is Terminating (uid precondition) -/
  | deleteStrayPod (uid : String)
  /-- old PV back to Delete (resourceVersion patch) -/
  | restoreDelete
  deriving Repr, BEq, Inhabited

def RAction.label : RAction → String
  | .retainOld => "retainOld"
  | .deleteClaim => "deleteClaim"
  | .deletePod => "deletePod"
  | .deleteStrayPod u => s!"deleteStrayPod({u})"
  | .restoreDelete => "restoreDelete"

inductive Action where
  | none
  | requestHandover
  | demote
  | removeServing
  | restoreServing
  | deletePod
  | reseed (a : RAction)
  deriving Repr, BEq, Inhabited

def Action.label : Action → String
  | .none => "none"
  | .requestHandover => "requestHandover"
  | .demote => "demote"
  | .removeServing => "removeServing"
  | .restoreServing => "restoreServing"
  | .deletePod => "deletePod"
  | .reseed a => s!"reseed:{a.label}"

/-- `stuck` is kept: a stuck move never becomes the active move again (another
    may be running by then; two would break "one move at a time"). -/
private def goto (m : Move) (p : Phase) (now : Nat) (why : String := "") : Move :=
  { m with phase := p, phaseMs := now, reason := why, held := false }

private def roleLabel : Option FlareRole → String
  | some .Master => "master"
  | some .Slave => "slave"
  | some .Proxy => "proxy"
  | none => "none"

/-- the phase's deadline has passed (0 = none) -/
private def pastDeadline (m : Move) (now limit : Nat) : Bool :=
  limit > 0 && now >= m.phaseMs + limit

/-- mark the move stuck in its phase, with the reason -/
private def markStuck (m : Move) (now : Nat) (why : String) : Move :=
  { m with stuck := true, stuckMs := now,
           reason := s!"STUCK in {m.phase} for {(now - m.phaseMs) / 1000} s — {why}" }

/-- the recreated pod was bound in violation: the move stops here (a stuck move is never released and is not the
    active move; `Ledger.violationHalt` keeps the next one from starting) -/
def Move.haltForViolation (m : Move) (now : Nat) (why : String) : Move :=
  if m.finished || m.stuck then m else markStuck m now s!"the recreated pod was bound in violation of a constraint ({why}); the move is stopped"

/-- uncordon: cancel (generation + 1). The serving label is put back by a
    LATER step, once this is persisted. -/
private def cancel (m : Move) (now : Nat) (why : String) : Move :=
  { goto m .cancelled now why with generation := m.generation + 1 }

def Obs.podPresent (o : Obs) (m : Move) : Bool := o.cur.any (·.uid == m.podUid)

/-- All three proofs that the client Service no longer sends to the pod. -/
def drained (cfg : Config) (o : Obs) : Bool :=
  o.ownProxy == some true && o.inEndpoints == some false && (o.quietMs.any (· >= cfg.quietMs)) && o.currConnections == some 0

/-- why the drain is not proven yet (status / alert text) -/
def drainWhy (cfg : Config) (o : Obs) : String :=
  let p := match o.ownProxy with
    | some true => "own_role proxy"
    | some false => "own_role is not proxy yet"
    | none => "own_role unreadable"
  let a := match o.inEndpoints with
    | some false => "address left the EndpointSlice"
    | some true => "address still in the EndpointSlice"
    | none => "EndpointSlice unreadable"
  let b := match o.quietMs with
    | some q => if q >= cfg.quietMs then "no client requests" else s!"last client request {q} ms ago (needs {cfg.quietMs})"
    | none => "client_requests unreadable"
  let c := match o.currConnections with
    | some 0 => "no open connections"
    | some n => s!"{n} open connection(s)"
    | none => "curr_connections unreadable"
  s!"{p}; {a}; {b}; {c}"

/-- N-1 real copies are enough (rc80 startBlock: `minCopies - 1`, and never fewer than 1) -/
def copiesEnough (cfg : Config) (n : Nat) : Bool := n >= 1 && n >= cfg.minCopies - 1

private def rhold (m : Move) (why : String) : Move := { m with held := true, reason := why }

/-- One step of a reseed (S0..S6). Same contract as `step`: Main persists the
    returned move (CAS) and only then carries out the action. A step that has
    to act under another leader generation than the one recorded is recorded
    again first. Unreadable or mismatching facts never advance and never act:
    the move is held (and looked at again next pass). -/
def reseedStep (cfg : Config) (m : Move) (rs : Reseed) (o : Obs) : Move × Action :=
  let now := o.nowMs
  let ro := o.rs
  let enter := fun (p : RPhase) (rs' : Reseed) =>
    ({ m with phase := .reseeding, rs := some { rs' with phase := p, gen := ro.gen }, phaseMs := now,
              held := false, reason := s!"reseed step {p}" } : Move)
  -- record the generation before an action under a new leader
  let act := fun (a : RAction) =>
    ((if rs.gen != ro.gen then { m with rs := some { rs with gen := ro.gen } } else m), Action.reseed a)
  let podSame := o.podPresent m
  -- a switched move: the name is held by the recreated pod that never ran
  -- (Unschedulable), or by none; any other pod may hold the volume's data
  let podOk := if rs.switched then o.cur.all (fun c => c.unschedulable && c.uid == rs.switchPodUid) else podSame
  match rs.phase with
  | .verify =>
    if !o.nodeCordoned then (cancel m now "the node was uncordoned before the volume was touched", .none)
    else if !podSame then (cancel m now "the pod went away before the volume was touched", .none)
    else if m.stuck then (m, .none)
    else match ro.copies, ro.claim, ro.pv with
      | some n, some (some c), some (some v) =>
        if c.uid != rs.claimUid || c.terminating || c.volumeName != rs.pv then
          (rhold m s!"reseed S0: claim {rs.claim} is not the one recorded (uid {c.uid}, volume {c.volumeName}); nothing was changed", .none)
        else if v.uid != rs.pvUid then
          (rhold m s!"reseed S0: volume {rs.pv} is not the one recorded (uid {v.uid}); nothing was changed", .none)
        else if v.reclaim != rs.origPolicy then
          (rhold m s!"reseed S0: volume {rs.pv} has reclaimPolicy {v.reclaim}, not {rs.origPolicy}: the reseed conditions do not hold; nothing was changed", .none)
        else if !copiesEnough cfg n then
          (rhold m s!"reseed S0: only {n} real copy(ies) besides this pod; nodeReplacement.minCopies is {cfg.minCopies} (needs {cfg.minCopies - 1}); the pod stays a proxy (uncordon to cancel)", .none)
        else (enter .retainOld { rs with copies := n }, .none)
      | _, _, _ => (rhold m "reseed S0: the copies, the claim or the volume could not be read; nothing was changed", .none)
  | .retainOld =>
    if m.stuck then (m, .none)
    else if !podOk then
      match ro.pv with
      -- switched, nothing changed yet, and the recreated pod got a node after
      -- all: back to keep (the volume was never touched)
      | some (some v) =>
        if rs.switched && v.reclaim == rs.origPolicy then
          ({ m with phase := .resyncing, rs := none, volume := "keep", alt := some { rs with switched := false, phase := .verify },
                    phaseMs := now, held := false, unschedMs := 0,
                    reason := "the recreated pod was scheduled before the volume was touched; back to keep" }, .none)
        else (rhold m "reseed S1: the pod is not the one recorded; the volume is not touched", .none)
      | _ => (rhold m "reseed S1: the pod is not the one recorded; the volume is not touched", .none)
    else match ro.claim, ro.pv with
      | some (some c), some (some v) =>
        if v.uid != rs.pvUid then (rhold m s!"reseed S1: volume {rs.pv} is not the one recorded (uid {v.uid})", .none)
        else if c.uid != rs.claimUid then (rhold m s!"reseed S1: claim {rs.claim} has another uid ({c.uid}); the volume is not touched", .none)
        else if v.reclaim == "Retain" then (enter .deleteClaim rs, .none)
        else if v.reclaim == rs.origPolicy then act .retainOld
        else (rhold m s!"reseed S1: volume {rs.pv} has reclaimPolicy {v.reclaim}", .none)
      | _, _ => (rhold m "reseed S1: the claim or the volume could not be read", .none)
  | .deleteClaim =>
    if m.stuck then (m, .none)
    else if !podOk then (rhold m "reseed S2: another pod holds the name before the claim was deleted; the claim is not deleted", .none)
    else match ro.claim, ro.pv with
      | some none, some (some v) =>
        if v.uid != rs.pvUid then (rhold m s!"reseed S2: volume {rs.pv} is not the one recorded (uid {v.uid})", .none)
        else (enter .deletePod rs, .none)
      | some none, some none =>
        (rhold m s!"reseed S2: claim {rs.claim} and volume {rs.pv} are both gone; nothing more is done", .none)
      | some (some c), some (some v) =>
        if c.uid != rs.claimUid then
          (rhold m s!"reseed S2: a claim {rs.claim} with another uid ({c.uid}) is there first; the old claim is not deleted", .none)
        else if v.uid != rs.pvUid then (rhold m s!"reseed S2: volume {rs.pv} is not the one recorded (uid {v.uid})", .none)
        else if c.terminating then (enter .deletePod rs, .none)
        -- the reviewer's rule: the claim goes only while the old PV is Retain
        -- (read fresh now, and again by Main right before the delete)
        else if v.reclaim != "Retain" then
          (rhold m s!"reseed S2: volume {rs.pv} has reclaimPolicy {v.reclaim}, not Retain; the claim is not deleted", .none)
        else match ro.copies with
          | some n =>
            if copiesEnough cfg n then act .deleteClaim
            else (rhold m s!"reseed S2: only {n} real copy(ies) besides this pod now (needs {cfg.minCopies - 1}); the claim is not deleted", .none)
          | none => (rhold m "reseed S2: the real copies could not be counted; the claim is not deleted", .none)
      | _, _ => (rhold m "reseed S2: the claim or the volume could not be read; the claim is not deleted", .none)
  | .deletePod =>
    match o.cur with
    | none => (enter .awaitNewClaim rs, .none)
    | some c =>
      if c.uid != m.podUid then (enter .awaitNewClaim rs, .none)
      else if c.terminating then (m, .none)
      else act .deletePod
  | .awaitNewClaim =>
    match ro.claim with
    | some (some c) =>
      if c.uid == rs.claimUid then
        -- the old claim is still Terminating (pvc-protection): a pod the
        -- StatefulSet made meanwhile is stuck on it and goes
        match o.cur with
        | some p => if p.uid != m.podUid && !p.ready then act (.deleteStrayPod p.uid) else (m, .none)
        | none => (m, .none)
      else if c.volumeName.isEmpty then (m, .none)
      else if c.volumeName == rs.pv then
        (rhold m s!"reseed S4: the new claim {rs.claim} is bound to the OLD volume {rs.pv}; stopped (the old volume stays Retain)", .none)
      else match o.cur with
        | some p =>
          if p.uid != m.podUid then (enter .resync { rs with newClaimUid := c.uid, newPv := c.volumeName }, .none)
          else (m, .none)
        | none => (m, .none)
    | _ => (m, .none)
  | .resync =>
    match o.cur with
    | none => (m, .none)
    | some c =>
      if c.uid == m.podUid then (m, .none)
      else if !c.terminating && c.serving then (enter .releaseOld rs, .none)
      else if !c.terminating && c.ready && c.active && c.synced && c.role == some FlareRole.Slave then (m, .restoreServing)
      else (m, .none)
  | .releaseOld =>
    match ro.pv with
    | some none => ({ goto m .done now with rs := some { rs with phase := .releaseOld, gen := ro.gen } }, .none)
    | some (some v) =>
      if v.uid != rs.pvUid then
        (rhold m s!"reseed S6: volume {rs.pv} is not the one recorded (uid {v.uid}); left as it is", .none)
      else if v.reclaim == "Delete" then
        if v.deleting then ({ goto m .done now with rs := some { rs with phase := .releaseOld, gen := ro.gen } }, .none)
        else ({ m with reason := s!"reseed S6: volume {rs.pv} is back to Delete; waiting for its provisioner to release the disk" }, .none)
      else if v.reclaim == "Retain" then
        match ro.copies with
        | some n =>
          if copiesEnough cfg n then act .restoreDelete
          else (rhold m s!"reseed S6: only {n} real copy(ies) now (the new one counted; needs {cfg.minCopies - 1}); the old volume {rs.pv} is KEPT (Retain), its disk is not released", .none)
        | none => (rhold m s!"reseed S6: the real copies could not be counted; the old volume {rs.pv} is KEPT (Retain)", .none)
      else (rhold m s!"reseed S6: volume {rs.pv} has reclaimPolicy {v.reclaim}; left as it is", .none)
    | none => (m, .none)

/-- One step of the move. Pure: Main persists the new move (CAS) and then
    carries out the action. Unreadable observations never advance a phase. -/
def step (cfg : Config) (m : Move) (o : Obs) : Move × Action :=
  let now := o.nowMs
  match m.phase with
  | .pending =>
    if !o.nodeCordoned then (cancel m now "the node was uncordoned before the move started", .none)
    else if o.roomLost then (cancel m now "the reserved room was lost before the move started", .none)
    else if o.cur.isNone || !o.podPresent m then
      (cancel m now "the pod was replaced or removed before the move started", .none)
    else if m.role == "master" then
      ({ goto m .handingOver now with attempts := 1 }, .requestHandover)
    else if m.role == "slave" then
      if o.cur.any (·.role == some FlareRole.Proxy) then (goto m .proxied now, .none)
      else (m, .demote)
    else (goto m .proxied now, .none)
  | .handingOver =>
    let proxy := o.cur.any (·.role == some FlareRole.Proxy)
    if o.roomLost then (cancel m now "the reserved room was lost before the handover finished", .none)
    else if !o.podPresent m then
      (cancel m now "the pod went away during the handover", .none)
    else if proxy && o.successorIsMaster then
      -- finished: continue the move, or (uncordoned meanwhile) end it
      if o.nodeCordoned then (goto m .proxied now, .none)
      else (cancel m now "the node was uncordoned while the handover ran", .none)
    else match o.handover with
      | .running => (m, .none)
      | .aborted why =>
        if m.attempts >= cfg.maxHandoverAttempts then
          ({ m with held := true, reason := s!"the handover aborted {m.attempts} time(s) (last: {why}); held — the pod stays a master" }, .none)
        else if now >= m.phaseMs + cfg.retryDelayMs then
          ({ m with attempts := m.attempts + 1, phaseMs := now, reason := s!"retrying after: {why}" }, .requestHandover)
        else (m, .none)
      | .none =>
        if !o.nodeCordoned then (cancel m now "the node was uncordoned before the handover started", .none)
        else if o.cur.any (·.role == some FlareRole.Master) then (m, .requestHandover)
        else (m, .none)
  | .proxied =>
    if !o.nodeCordoned then (cancel m now "the node was uncordoned", .none)
    else if o.roomLost then (cancel m now "the reserved room was lost before the release", .none)
    else if !o.podPresent m then (cancel m now "the pod went away", .none)
    else if o.cur.any (·.serving) then (m, .removeServing)
    else (goto m .unserved now, .none)
  | .unserved =>
    if !o.nodeCordoned then (cancel m now "the node was uncordoned", .none)
    else if !o.podPresent m then (cancel m now "the pod went away", .none)
    else if o.roomLost && !m.stuck then (cancel m now "the reserved room was lost before the release", .none)
    else if o.cur.any (·.serving) then (m, .removeServing)
    -- stuck: never released (the guard keeps holding the pod); only an
    -- uncordon (cancel) or the pod going away ends it
    else if m.stuck then (m, .none)
    -- reserved room: drained, but the placement of the recreated pod is not
    -- confirmed (design §4.6): the pod is NOT released, it stays a held proxy
    else if drained cfg o && o.releaseHold.isSome && !pastDeadline m now cfg.unservedTimeoutMs then
      ({ m with reason := s!"drained, not released: {o.releaseHold.getD ""}" }, .none)
    else if drained cfg o && o.releaseHold.isNone then
      match m.rs with
      -- a reseed move never reaches `released`: the pod is deleted by the
      -- operator itself, after its claim (S3), and the guard keeps holding it
      | some r0 =>
        let g := goto m .reseeding now
        ({ g with releasedMs := now, unservedMs := now - m.phaseMs,
                  rs := some { r0 with phase := RPhase.verify, gen := o.rs.gen } }, .none)
      | none => ({ goto m .released now with releasedMs := now, unservedMs := now - m.phaseMs }, .none)
    else if pastDeadline m now cfg.unservedTimeoutMs then
      (markStuck { m with held := true } now
        s!"the client Service still reaches the pod ({drainWhy cfg o}); held as a proxy, never released; the next move may start", .none)
    else if now >= m.phaseMs + cfg.drainWaitMs then
      ({ m with held := true,
                reason := s!"the client Service still reaches the pod after {cfg.drainWaitMs / 1000} s ({drainWhy cfg o}); held as a proxy, nothing is deleted" }, .none)
    else ({ m with reason := drainWhy cfg o }, .none)
  | .released =>
    -- no cancel from here: the move completes. A pod that stays Terminating
    -- (a finalizer, a dead kubelet) counts against the resync deadline: the
    -- move is then stuck, so later moves are not stopped behind it (review of
    -- 8e76e5b); it keeps its actions and still completes if the pod goes.
    if !o.podPresent m then (goto m .deleted now, .none)
    else if !m.stuck && pastDeadline m now cfg.resyncTimeoutMs then
      (markStuck m now s!"the released pod {m.pod} (uid {m.podUid}) is still there (terminating {o.cur.any (·.terminating)}); the next move may start", .none)
    else if o.cur.any (·.terminating) then (m, .none)
    else if now >= m.releasedMs + cfg.evictWaitMs then (m, .deletePod)
    else (m, .none)
  | .deleted =>
    -- waiting for the old pod to go and the replacement to appear counts
    -- against the resync deadline (a StatefulSet that never recreates the pod,
    -- or an old pod left Terminating on the API, would otherwise stop every
    -- later move here: risk B13, review of 8e76e5b)
    let stuckNow := !m.stuck && pastDeadline m now cfg.resyncTimeoutMs
    match o.cur with
    | some c =>
      if c.uid != m.podUid then (goto m .resyncing now, .none)
      else if stuckNow then
        (markStuck m now s!"the old pod {m.pod} (uid {m.podUid}) is still on the API (terminating {c.terminating}); no replacement yet; the next move may start", .none)
      else (m, .none)
    | none =>
      if stuckNow then
        (markStuck m now s!"no pod named {m.pod} has been recreated; the next move may start", .none)
      else (m, .none)
  | .resyncing =>
    let stuckNow := !m.stuck && pastDeadline m now cfg.resyncTimeoutMs
    match o.cur with
    | none =>
      if stuckNow then (markStuck m now s!"no pod named {m.pod} has come back; the next move may start", .none)
      else (m, .none)
    | some c =>
      if c.uid == m.podUid then (goto m .deleted now, .none)  -- the old pod again (it was still going)
      -- never label a terminating pod
      else if !c.terminating && c.serving then (goto m .done now, .none)
      else if !c.terminating && c.ready && c.active && c.synced && c.role == some FlareRole.Slave then (m, .restoreServing)
      -- keep: the recreated pod finds no node (a volume or a node that went
      -- away after the plan): reseed when that is possible, else the deadline
      else if !m.stuck && !c.terminating && c.unschedulable && m.unschedMs == 0 then
        ({ m with unschedMs := now }, .none)
      else if m.unschedMs > 0 && !c.unschedulable then ({ m with unschedMs := 0 }, .none)
      -- §4.5: never while the move's reservation is in play; counted from its end
      else if !m.stuck && !c.terminating && c.unschedulable && !o.rsvInPlay
          && now >= (max m.unschedMs o.rsvEndMs) + cfg.unschedSwitchMs
          && m.alt.isSome && o.altNodes.any (· > 0) then
        let alt := m.alt.getD {}
        ({ m with phase := .reseeding, volume := "reseed", alt := none, unschedMs := 0, phaseMs := now, held := false,
                  rs := some { alt with phase := .retainOld, gen := o.rs.gen, switched := true, switchPodUid := c.uid },
                  reason := s!"the recreated pod {m.pod} has been Unschedulable for {(now - m.unschedMs) / 1000} s; switching to reseed" }, .none)
      -- the old pod is gone already: a stuck resyncing move has no data
      -- action left; it still finishes (label back, done) if the pod syncs
      else if stuckNow then
        (markStuck m now
          s!"the recreated pod {m.pod} (uid {c.uid}) is not an Active, Ready, synced Slave (ready {c.ready}, active {c.active}, synced {c.synced}, terminating {c.terminating}, role {roleLabel c.role}); the next move may start", .none)
      else if !m.stuck && !c.terminating && c.unschedulable && m.unschedMs > 0 && !o.rsvInPlay
          && now >= (max m.unschedMs o.rsvEndMs) + cfg.unschedSwitchMs then
        let note := s!"the recreated pod {m.pod} has been Unschedulable for over {cfg.unschedSwitchMs / 1000} s; " ++
          (if m.alt.isNone then "its volume cannot be reseeded (the resync deadline makes the move STUCK)"
           else if o.altNodes.isNone then "a reseed is being planned"
           else "a reseed has no node either (the resync deadline makes the move STUCK)")
        if note == m.reason then (m, .none) else ({ m with reason := note }, .none)
      else (m, .none)
  | .reseeding =>
    match m.rs with
    | none => (rhold m "reseeding without a record of its steps; nothing is done", .none)
    | some rs =>
      let (m1, a0) := reseedStep cfg m rs o
      -- an actual failure the plan could not predict: shown, never acted on
      let m1 := if m1.phase == .reseeding && (rs.phase == .awaitNewClaim || rs.phase == .resync) then
          { m1 with placeFail := o.provisionFailed,
                    reason := if o.provisionFailed.isEmpty || m1.held then m1.reason
                              else s!"ProvisioningFailed for the new volume of claim {rs.claim}: {o.provisionFailed}" }
        else m1
      let a := a0
      -- past the deadline the move stops being THE running move (risk B13);
      -- S0..S2 hold no copy beyond the proxy, S3.. wait for the cluster
      let limit := if rs.phase == .verify || rs.phase == .retainOld || rs.phase == .deleteClaim
        then cfg.unservedTimeoutMs else cfg.resyncTimeoutMs
      if !m1.stuck && m1.phase == .reseeding && a == .none && m1.rs.any (·.phase == rs.phase)
          && pastDeadline m now limit then
        (markStuck m1 now s!"reseed step {rs.phase} is not finished (the pod's volume is kept; see the reason above); the next move may start", .none)
      else (m1, a)
  | .cancelled =>
    if m.restored then (m, .none)
    else match o.cur with
      | none => ({ m with restored := true }, .none)
      | some c =>
        if c.serving || c.terminating then ({ m with restored := !c.terminating || c.serving }, .none)
        else if c.ready then (m, .restoreServing)
        else (m, .none)
  | .done => (m, .none)

-- ═══════════════════════════════════════════════════════════════════════
-- The plan: what a pod's data may do, and where (nothing is changed first)
-- ═══════════════════════════════════════════════════════════════════════

open Lean in
private def jstr (j : Json) (path : List String) : String :=
  let r := path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)
  match r with
  | some (Json.str x) => x
  | _ => ""

open Lean in
private def jhas (j : Json) (path : List String) : Bool :=
  (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)).any (· != Json.null)

open Lean in
/-- the value at `path`, `null` when absent -/
private def jat (j : Json) (path : List String) : Json :=
  (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)).getD Json.null

open Lean in
private def jlist (j : Json) : List Json :=
  match j with
  | Json.arr a => a.toList
  | _ => []

open Lean in
private def jstrs (j : Json) : List String :=
  (jlist j).filterMap fun v => match v with | Json.str x => some x | _ => none

open Lean in
/-- an object of strings (labels, nodeSelector) -/
private def jpairs (j : Json) : List (String × String) :=
  match j.getObj? with
  | .ok kvs => kvs.fold (fun acc k v => match v with | Json.str x => acc ++ [(k, x)] | _ => acc) []
  | .error _ => []

/-- one requirement of a node selector term / label selector -/
structure Req where
  key : String
  /-- In NotIn Exists DoesNotExist Gt Lt -/
  op : String
  values : List String := []
  /-- matchFields (metadata.name) rather than a label -/
  field : Bool := false
  deriving Repr, BEq, Inhabited

def Req.holds (r : Req) (labels : List (String × String)) (name : String) : Bool :=
  let v := if r.field then (if r.key == "metadata.name" then some name else none) else labels.lookup r.key
  match r.op with
  | "In" => v.any (r.values.contains ·)
  | "NotIn" => !(v.any (r.values.contains ·))
  | "Exists" => v.isSome
  | "DoesNotExist" => v.isNone
  | "Gt" => match v.bind String.toInt?, r.values.head?.bind String.toInt? with
    | some a, some b => decide (a > b) | _, _ => false
  | "Lt" => match v.bind String.toInt?, r.values.head?.bind String.toInt? with
    | some a, some b => decide (a < b) | _, _ => false
  | _ => false

/-- node selector terms: ORed, a term's requirements ANDed; an empty list is no
    constraint, an empty term matches nothing (Kubernetes) -/
def termsHold (ts : List (List Req)) (labels : List (String × String)) (name : String) : Bool :=
  ts.isEmpty || ts.any fun t => !t.isEmpty && t.all (·.holds labels name)

open Lean in
def Req.ofJson (field : Bool) (j : Json) : Req :=
  { key := jstr j ["key"], op := jstr j ["operator"], values := jstrs (jat j ["values"]), field }

open Lean in
/-- nodeSelectorTerms → terms -/
def termsOfJson (j : Json) : List (List Req) :=
  (jlist j).map fun t =>
    (jlist (jat t ["matchExpressions"])).map (Req.ofJson false) ++ (jlist (jat t ["matchFields"])).map (Req.ofJson true)

structure Taint where
  key : String
  value : String := ""
  effect : String
  deriving Repr, BEq, Inhabited

structure Toleration where
  key : String := ""
  /-- Equal (default) / Exists -/
  op : String := "Equal"
  value : String := ""
  effect : String := ""
  deriving Repr, BEq, Inhabited

def Toleration.tolerates (t : Toleration) (x : Taint) : Bool :=
  (t.effect.isEmpty || t.effect == x.effect)
    && (if t.key.isEmpty then t.op == "Exists" else t.key == x.key && (t.op == "Exists" || t.value == x.value))

/-- all ASCII digits, at least one (`String.toNat?` also takes `_`) -/
private def digitsNat? (s : String) : Option Nat :=
  if s.isEmpty || !s.all Char.isDigit then none else s.toNat?

/-- a Kubernetes quantity ("100m", "2", "1500Mi", "1G", "0.5", "1e3", "+2",
    "12E6", "5u", "100n") times `scale`, rounded up. The grammar is the
    apimachinery one: [+-] digits [. digits] then a binary suffix (Ki..Ei), a
    decimal suffix (n u m k M G T P E) or an exponent (e/E [+-] digits). `none`
    = not a valid quantity (also a negative one, an empty string, white space,
    an exponent beyond ±40): the caller must not take it for 0. -/
def parseQty (s : String) (scale : Nat) : Option Nat :=
  let cs := s.toList
  let body := match cs with | '+' :: r => some r | '-' :: _ => none | r => some r
  match body with
  | none => none
  | some body =>
    let ip := body.takeWhile Char.isDigit
    let r1 := body.dropWhile Char.isDigit
    let (fp, r2) := match r1 with
      | '.' :: r => (r.takeWhile Char.isDigit, r.dropWhile Char.isDigit)
      | r => ([], r)
    if ip.isEmpty && fp.isEmpty then none
    else
      let digits := String.mk (ip ++ fp)
      let fl := fp.length
      -- the value is n / 10^fl * mn / md * 10^ex
      let mult : Option (Nat × Nat × Int) := match String.mk r2 with
        | "" => some (1, 1, 0) | "n" => some (1, 10 ^ 9, 0) | "u" => some (1, 10 ^ 6, 0) | "m" => some (1, 1000, 0)
        | "k" => some (1000, 1, 0) | "M" => some (10 ^ 6, 1, 0) | "G" => some (10 ^ 9, 1, 0)
        | "T" => some (10 ^ 12, 1, 0) | "P" => some (10 ^ 15, 1, 0) | "E" => some (10 ^ 18, 1, 0)
        | "Ki" => some (2 ^ 10, 1, 0) | "Mi" => some (2 ^ 20, 1, 0) | "Gi" => some (2 ^ 30, 1, 0)
        | "Ti" => some (2 ^ 40, 1, 0) | "Pi" => some (2 ^ 50, 1, 0) | "Ei" => some (2 ^ 60, 1, 0)
        | _ =>
          match r2 with
          | c :: rest =>
            if c == 'e' || c == 'E' then
              let (neg, ds) := match rest with | '-' :: d => (true, d) | '+' :: d => (false, d) | d => (false, d)
              (digitsNat? (String.mk ds)).bind fun e =>
                if e > 40 then none else some (1, 1, if neg then -(e : Int) else (e : Int))
            else none
          | [] => none
      match digitsNat? digits, mult with
      | some n, some (mn, md, ex) =>
        let num := n * mn * (if ex > 0 then 10 ^ ex.toNat else 1)
        let den := 10 ^ fl * md * (if ex < 0 then 10 ^ (-ex).toNat else 1)
        some ((num * scale + den - 1) / den)
      | _, _ => none

/-- a required podAntiAffinity term (the labelSelector none = matches no pod) -/
structure AntiTerm where
  selector : Option (List Req) := none
  topologyKey : String
  namespaces : List String := []
  deriving Repr, BEq, Inhabited

/-- a `topologySpreadConstraints` entry (only what the placement check of the
    recreated pod models; anything else is in `PodFact.unmodelled`) -/
structure Spread where
  maxSkew : Nat := 1
  topologyKey : String
  /-- DoNotSchedule (hard) -/
  hard : Bool := true
  selector : Option (List Req) := none
  deriving Repr, BEq, Inhabited

/-- A pod as the plan needs it: the pod that moves (every field), or one that
    is already placed (labels, node, requests). -/
structure PodFact where
  name : String
  «namespace» : String := ""
  node : String := ""
  /-- Succeeded / Failed: holds nothing -/
  done : Bool := false
  labels : List (String × String) := []
  cpuM : Nat := 0
  memB : Nat := 0
  /-- non-empty: the requests could not be understood (an invalid quantity, a
      form this does not model); cpuM / memB are then NOT to be used -/
  reqUnknown : String := ""
  tolerations : List Toleration := []
  nodeSelector : List (String × String) := []
  /-- required nodeAffinity (terms) -/
  affinity : List (List Req) := []
  anti : List AntiTerm := []
  /-- required podAffinity (placement check of the recreated pod) -/
  podAff : List AntiTerm := []
  /-- topologySpreadConstraints -/
  spread : List Spread := []
  /-- hard constraints of a kind the placement check does not model (matchLabelKeys,
      minDomains > 1, a non-default node inclusion policy, a scheduling gate, a
      resource claim, a scheduler other than the default one ...): the check fails closed -/
  unmodelled : List String := []
  /-- owned by a DaemonSet (a new node has such pods too: the capacity-only
      judgement subtracts them from the virtual node) -/
  daemon : Bool := false
  deriving Repr, BEq, Inhabited

open Lean in
/-- one resource of one container: absent = 0, present and not a valid
    quantity = none -/
private def containerReq (c : Json) (k : String) (scale : Nat) : Option Nat :=
  match jat c ["resources", "requests", k] with
  | Json.null => some 0
  | Json.str q => parseQty q scale
  | _ => none

open Lean in
/-- A pod's effective request of one resource, as the scheduler computes it:
    max(sum of the containers + the restartable init containers (sidecars,
    restartPolicy Always), each init container + the sidecars started before
    it) + spec.overhead. A restartPolicy other than Always on an init
    container is a form this does not know: none. -/
private def effectiveReq (j : Json) (k : String) (scale : Nat) : Option Nat := do
  let mut sum := 0
  for c in jlist (jat j ["spec", "containers"]) do
    sum := sum + (← containerReq c k scale)
  let mut sidecars := 0
  let mut peak := 0
  for c in jlist (jat j ["spec", "initContainers"]) do
    let r ← containerReq c k scale
    match jat c ["restartPolicy"] with
    | Json.null => peak := max peak (r + sidecars)
    | Json.str "Always" => sidecars := sidecars + r; peak := max peak sidecars
    | _ => none
  let oh ← match jat j ["spec", "overhead", k] with
    | Json.null => some 0
    | Json.str q => parseQty q scale
    | _ => none
  return max (sum + sidecars) peak + oh

open Lean in
/-- a `kubectl get pod -o json` (or one item of a list) -/
def PodFact.ofJson (j : Json) : PodFact :=
  let cpu := effectiveReq j "cpu" 1000
  let mem := effectiveReq j "memory" 1
  let unknown :=
    if jhas j ["spec", "resources"] then "pod-level spec.resources is not modelled"
    else if cpu.isNone then "a cpu request or overhead is not a valid quantity (or an init container has an unknown restartPolicy)"
    else if mem.isNone then "a memory request or overhead is not a valid quantity (or an init container has an unknown restartPolicy)"
    else ""
  let aff := jat j ["spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms"]
  let antiTerms := jlist (jat j ["spec", "affinity", "podAntiAffinity", "requiredDuringSchedulingIgnoredDuringExecution"])
  let phase := jstr j ["status", "phase"]
  let selOf := fun (sel : Json) => if sel == Json.null then none
          else some ((jpairs (jat sel ["matchLabels"])).map (fun (k, v) => ({ key := k, op := "In", values := [v] } : Req))
                     ++ (jlist (jat sel ["matchExpressions"])).map (Req.ofJson false))
  let affTerm : Json → AntiTerm := fun t =>
    { selector := selOf (jat t ["labelSelector"]), topologyKey := jstr t ["topologyKey"],
      namespaces := jstrs (jat t ["namespaces"]) }
  let podAffTerms := jlist (jat j ["spec", "affinity", "podAffinity", "requiredDuringSchedulingIgnoredDuringExecution"])
  let spreads := jlist (jat j ["spec", "topologySpreadConstraints"])
  let sched := jstr j ["spec", "schedulerName"]
  let termUnmodelled := fun (ts : List Json) (what : String) =>
    ts.filterMap fun t =>
      if jhas t ["namespaceSelector"] || jhas t ["matchLabelKeys"] || jhas t ["mismatchLabelKeys"]
      then some s!"{what} with namespaceSelector / matchLabelKeys / mismatchLabelKeys" else none
  let unmodelled : List String :=
    (if sched.isEmpty || sched == "default-scheduler" then [] else [s!"schedulerName {sched}"])
    ++ (if (jlist (jat j ["spec", "schedulingGates"])).isEmpty then [] else ["scheduling gates"])
    ++ (if (jlist (jat j ["spec", "resourceClaims"])).isEmpty then [] else ["resource claims"])
    ++ (spreads.filterMap fun c =>
        if jstr c ["whenUnsatisfiable"] == "DoNotSchedule" then
          (if jhas c ["matchLabelKeys"] then some "topologySpreadConstraints with matchLabelKeys"
           else if (match jat c ["minDomains"] with | Json.num n => n.toString != "1" | _ => false) then some "topologySpreadConstraints with minDomains > 1"
           else if jstr c ["nodeAffinityPolicy"] == "Ignore" then some "topologySpreadConstraints with nodeAffinityPolicy Ignore"
           else if jstr c ["nodeTaintsPolicy"] == "Honor" then some "topologySpreadConstraints with nodeTaintsPolicy Honor"
           else none)
        else none)
    ++ termUnmodelled podAffTerms "required podAffinity"
    ++ termUnmodelled antiTerms "required podAntiAffinity"
  { name := jstr j ["metadata", "name"], «namespace» := jstr j ["metadata", "namespace"],
    podAff := podAffTerms.map affTerm, unmodelled,
    daemon := (jlist (jat j ["metadata", "ownerReferences"])).any fun o => jstr o ["kind"] == "DaemonSet",
    spread := spreads.map fun c =>
      { maxSkew := (match jat c ["maxSkew"] with | Json.num n => n.toString.toNat?.getD 1 | _ => 1),
        topologyKey := jstr c ["topologyKey"], hard := jstr c ["whenUnsatisfiable"] == "DoNotSchedule",
        selector := selOf (jat c ["labelSelector"]) },
    node := jstr j ["spec", "nodeName"], done := phase == "Succeeded" || phase == "Failed",
    labels := jpairs (jat j ["metadata", "labels"]),
    cpuM := cpu.getD 0, memB := mem.getD 0, reqUnknown := unknown,
    tolerations := (jlist (jat j ["spec", "tolerations"])).map fun t =>
      { key := jstr t ["key"], op := (let o := jstr t ["operator"]; if o.isEmpty then "Equal" else o),
        value := jstr t ["value"], effect := jstr t ["effect"] },
    nodeSelector := jpairs (jat j ["spec", "nodeSelector"]),
    affinity := termsOfJson aff,
    anti := antiTerms.map fun t =>
      let sel := jat t ["labelSelector"]
      { selector := if sel == Json.null then none
          else some ((jpairs (jat sel ["matchLabels"])).map (fun (k, v) => ({ key := k, op := "In", values := [v] } : Req))
                     ++ (jlist (jat sel ["matchExpressions"])).map (Req.ofJson false)),
        topologyKey := jstr t ["topologyKey"], namespaces := jstrs (jat t ["namespaces"]) } }

open Lean in
private def vErr (p msg : String) : Except String Unit := throw s!"{p}: {msg}"

open Lean in
/-- `j` is an object -/
private def vObj (p : String) (j : Json) : Except String Unit :=
  match j with | Json.obj _ => pure () | _ => vErr p "is not an object"

open Lean in
/-- an optional member: absent (or null) is fine, present is checked by `f` -/
private def vOpt (j : Json) (p k : String) (f : String → Json → Except String Unit) : Except String Unit :=
  match jat j [k] with
  | Json.null => pure ()
  | v => f s!"{p}.{k}" v

open Lean in
/-- a required member: absent is an error, present is checked by `f` -/
private def vReq (j : Json) (p k : String) (f : String → Json → Except String Unit) : Except String Unit :=
  match jat j [k] with
  | Json.null => vErr s!"{p}.{k}" "is missing"
  | v => f s!"{p}.{k}" v

open Lean in
private def vStr (p : String) (j : Json) : Except String Unit :=
  match j with | Json.str _ => pure () | _ => vErr p "is not a string"

open Lean in
/-- an object whose values are all strings (labels, nodeSelector, quantities) -/
private def vStrMap (p : String) (j : Json) : Except String Unit := do
  let Json.obj kvs := j | vErr p "is not an object"
  kvs.fold (fun acc k v => do
    acc
    match v with
    | Json.str _ => pure ()
    | _ => vErr s!"{p}.{k}" "is not a string") (pure ())

open Lean in
/-- an array, each element checked by `f` -/
private def vArr (p : String) (j : Json) (f : String → Json → Except String Unit) : Except String Unit := do
  let Json.arr a := j | vErr p "is not an array"
  let mut i := 0
  for x in a do
    f s!"{p}[{i}]" x
    i := i + 1

open Lean in
/-- an object of quantities: every value a string; cpu and memory (what the plan
    reads) must also parse -/
private def vQuantities (p : String) (j : Json) : Except String Unit := do
  vStrMap p j
  for (k, scale) in [("cpu", 1000), ("memory", 1)] do
    match jat j [k] with
    | Json.str q => if (parseQty q scale).isNone then vErr s!"{p}.{k}" s!"{q} is not a valid quantity"
    | _ => pure ()

open Lean in
/-- {key string, operator string, values string array (optional)} -/
private def vReqJson (p : String) (j : Json) : Except String Unit := do
  vObj p j
  vReq j p "key" vStr
  vReq j p "operator" vStr
  vOpt j p "values" fun q v => vArr q v (fun q' x => vStr q' x)

open Lean in
/-- a label selector: matchLabels a string map, matchExpressions requirements -/
private def vSelector (p : String) (j : Json) : Except String Unit := do
  vObj p j
  vOpt j p "matchLabels" vStrMap
  vOpt j p "matchExpressions" fun q v => vArr q v vReqJson

open Lean in
private def vContainer (p : String) (j : Json) : Except String Unit := do
  vObj p j
  vReq j p "name" vStr
  vOpt j p "restartPolicy" vStr
  vOpt j p "resources" fun q r => do
    vObj q r
    vOpt r q "requests" vQuantities
    vOpt r q "limits" vStrMap

open Lean in
private def vToleration (p : String) (j : Json) : Except String Unit := do
  vObj p j
  for k in ["key", "operator", "value", "effect"] do
    vOpt j p k vStr

open Lean in
private def vAntiTerm (p : String) (j : Json) : Except String Unit := do
  vObj p j
  vOpt j p "labelSelector" vSelector
  vReq j p "topologyKey" vStr
  vOpt j p "namespaces" fun q v => vArr q v (fun q' x => vStr q' x)

open Lean in
private def vNodeTerm (p : String) (j : Json) : Except String Unit := do
  vObj p j
  vOpt j p "matchExpressions" fun q v => vArr q v vReqJson
  vOpt j p "matchFields" fun q v => vArr q v vReqJson

open Lean in
/-- One pod item of a list (or a `kubectl get pod -o json`), checked before it
    becomes a `PodFact`: what Kubernetes always sends must be there (metadata
    name and namespace, spec.containers, status.phase), what it legitimately
    omits (nodeName of an unscheduled pod, resources, initContainers, overhead,
    affinity, tolerations, nodeSelector, labels) may be absent, and what is
    present must have the type the plan reads it as, down to the quantities and
    the selectors. `PodFact.ofJson` alone turns a missing or mistyped field into
    an empty value (no requests, no anti-affinity): that must not reach a plan.
    The error names the field path. -/
def PodFact.validate (j : Json) : Except String Unit := do
  vObj "pod" j
  vReq j "pod" "metadata" fun p m => do
    vObj p m
    vReq m p "name" vStr
    vReq m p "namespace" vStr
    vOpt m p "labels" vStrMap
  vReq j "pod" "spec" fun p sp => do
    vObj p sp
    vReq sp p "containers" fun q cs => do
      match cs with
      | Json.arr a => if a.isEmpty then vErr q "is empty"
      | _ => pure ()
      vArr q cs vContainer
    vOpt sp p "nodeName" vStr
    vOpt sp p "initContainers" fun q cs => vArr q cs vContainer
    vOpt sp p "overhead" vQuantities
    vOpt sp p "nodeSelector" vStrMap
    vOpt sp p "tolerations" fun q ts => vArr q ts vToleration
    vOpt sp p "affinity" fun q a => do
      vObj q a
      vOpt a q "nodeAffinity" fun q2 na => do
        vObj q2 na
        vOpt na q2 "requiredDuringSchedulingIgnoredDuringExecution" fun q3 r => do
          vObj q3 r
          vOpt r q3 "nodeSelectorTerms" fun q4 ts => vArr q4 ts vNodeTerm
      vOpt a q "podAntiAffinity" fun q2 pa => do
        vObj q2 pa
        vOpt pa q2 "requiredDuringSchedulingIgnoredDuringExecution" fun q3 ts => vArr q3 ts vAntiTerm
  vReq j "pod" "status" fun p st => do
    vObj p st
    vReq st p "phase" vStr

open Lean in
/-- A pod, validated first: an error (never a pod with defaulted fields) when
    the JSON is not a complete, well-typed pod. -/
def PodFact.ofJsonChecked (j : Json) : Except String PodFact := do
  PodFact.validate j
  return PodFact.ofJson j

open Lean in
/-- One page of a pod list (`kubectl get --raw /api/v1/pods?limit=..`): the
    pods of the page and the continue token ("" = the last page). Each page is
    turned into facts and dropped, so the memory of a listing is one page, not
    every pod of the cluster. A PodList is recognised by `kind == "PodList"`
    and `apiVersion == "v1"`: the API server's list response always carries
    both, so a body without them (a Status error object, a proxy's reply, a
    truncated body) is not a list, and is never taken for an empty one. Every
    item is validated (`PodFact.validate`); the first violation rejects the
    whole page, naming the item index and the field path. -/
def PodFact.pageOfJson (j : Json) : Except String (List PodFact × String) := do
  let Json.obj _ := j | throw "the page is not a JSON object"
  match jat j ["kind"] with
  | Json.str "PodList" => pure ()
  | Json.str k => throw s!"the page is a {k}, not a PodList"
  | Json.null => throw "the page has no kind (not a PodList)"
  | _ => throw "the page's kind is not a string"
  match jat j ["apiVersion"] with
  | Json.str "v1" => pure ()
  | Json.str v => throw s!"the page's apiVersion is {v}, not v1"
  | Json.null => throw "the page has no apiVersion"
  | _ => throw "the page's apiVersion is not a string"
  let items ← match jat j ["items"] with
    | Json.arr a => pure a
    | _ => throw "the page has no items array"
  let cont ← match jat j ["metadata"] with
    | Json.obj _ =>
      match jat j ["metadata", "continue"] with
      | Json.null => pure ""
      | Json.str c => pure c
      | _ => throw "the page's metadata.continue is not a string"
    | _ => throw "the page has no metadata object"
  let mut facts : Array PodFact := #[]
  let mut i := 0
  for it in items do
    match PodFact.ofJsonChecked it with
    | .ok f => facts := facts.push f
    | .error e => throw s!"item {i}: {e}"
    i := i + 1
  return (facts.toList, cont)

/-- A node as the plan needs it -/
structure NodeFact where
  name : String
  ready : Bool := true
  unschedulable : Bool := false
  taints : List Taint := []
  labels : List (String × String) := []
  /-- allocatable -/
  cpuM : Nat := 0
  memB : Nat := 0
  pods : Nat := 110
  /-- non-empty: the allocatable could not be understood -/
  allocUnknown : String := ""
  deriving Repr, BEq, Inhabited

open Lean in
def NodeFact.ofJson (j : Json) : NodeFact :=
  let cpu := parseQty (jstr j ["status", "allocatable", "cpu"]) 1000
  let mem := parseQty (jstr j ["status", "allocatable", "memory"]) 1
  let podsJ := jat j ["status", "allocatable", "pods"]
  -- maxPods is a kubelet setting: a missing or unreadable pod count is unknown, never a default
  let pods := match podsJ with | Json.str x => digitsNat? x | _ => none
  { name := jstr j ["metadata", "name"],
    ready := (jlist (jat j ["status", "conditions"])).any fun c => jstr c ["type"] == "Ready" && jstr c ["status"] == "True",
    unschedulable := jat j ["spec", "unschedulable"] == Json.bool true,
    taints := (jlist (jat j ["spec", "taints"])).map fun t =>
      { key := jstr t ["key"], value := jstr t ["value"], effect := jstr t ["effect"] },
    labels := jpairs (jat j ["metadata", "labels"]),
    cpuM := cpu.getD 0, memB := mem.getD 0, pods := pods.getD 0,
    allocUnknown := if cpu.isNone then "cpu allocatable" else if mem.isNone then "memory allocatable"
      else if pods.isNone then "pods allocatable" else "" }

/-- a PersistentVolume as the start decision needs it -/
structure PvInfo where
  name : String
  uid : String
  reclaim : String
  /-- annotation pv.kubernetes.io/provisioned-by ("" = absent) -/
  provisionedBy : String := ""
  /-- spec.local or spec.hostPath -/
  localOrHost : Bool := false
  /-- spec.nodeAffinity.required present -/
  hasAffinity : Bool := false
  /-- its nodeSelectorTerms -/
  affinity : List (List Req) := []
  deriving Repr, BEq, Inhabited

open Lean in
/-- a `kubectl get pv -o json` -/
def PvInfo.ofJson (v : Json) : PvInfo :=
  { name := jstr v ["metadata", "name"], uid := jstr v ["metadata", "uid"],
    reclaim := jstr v ["spec", "persistentVolumeReclaimPolicy"],
    provisionedBy := jstr v ["metadata", "annotations", "pv.kubernetes.io/provisioned-by"],
    localOrHost := jhas v ["spec", "local"] || jhas v ["spec", "hostPath"],
    hasAffinity := jhas v ["spec", "nodeAffinity", "required"],
    affinity := termsOfJson (jat v ["spec", "nodeAffinity", "required", "nodeSelectorTerms"]) }

/-- a StorageClass: its provisioner and the zones it provisions in -/
structure ScInfo where
  provisioner : String
  /-- allowedTopologies (terms of In requirements; none = anywhere) -/
  allowedTopologies : List (List Req) := []
  deriving Repr, BEq, Inhabited

open Lean in
def ScInfo.ofJson (j : Json) : ScInfo :=
  { provisioner := jstr j ["provisioner"],
    allowedTopologies := (jlist (jat j ["allowedTopologies"])).map fun t =>
      (jlist (jat t ["matchLabelExpressions"])).map fun e =>
        ({ key := jstr e ["key"], op := "In", values := jstrs (jat e ["values"]) } : Req) }

open Lean in
def PvView.ofJson (v : Json) : PvView :=
  { uid := jstr v ["metadata", "uid"], reclaim := jstr v ["spec", "persistentVolumeReclaimPolicy"],
    rv := jstr v ["metadata", "resourceVersion"], deleting := !(jstr v ["metadata", "deletionTimestamp"]).isEmpty }

open Lean in
def ClaimView.ofJson (v : Json) : ClaimView :=
  { uid := jstr v ["metadata", "uid"], terminating := !(jstr v ["metadata", "deletionTimestamp"]).isEmpty,
    volumeName := jstr v ["spec", "volumeName"] }

/-- One claim of the pod, with what was read about its volume and class. An
    `.error` is a read that failed (API error, no permission, not found). -/
structure VolRead where
  claim : String
  uid : String := ""
  scName : String := ""
  volumeName : String := ""
  pv : Except String PvInfo
  /-- the claim's StorageClass -/
  sc : Except String ScInfo

structure Assessment where
  hasClaim : Bool := false
  reseedWhy : Option String := none
  plan : Option Reseed := none
  deriving Repr

def staticProvisioner : String := "kubernetes.io/no-provisioner"

/-- May the claims of one pod be reseeded, and why not. The conditions of the
    design, in order: a claim that fails any of them (or cannot be read) is
    never deleted. No allowlist: a dynamic provisioner that provisioned the
    volume and a Delete policy are what make a deleted claim re-created. -/
def assess (vs : List VolRead) : Assessment :=
  let r : Except String Reseed :=
    match vs with
    | [] => .error ""
    | _ :: _ :: _ => .error "the pod has more than one claim"
    | [v] =>
      if v.scName.isEmpty then .error s!"claim {v.claim} has no storageClassName"
      else match v.sc with
      | .error e => .error s!"StorageClass {v.scName} of claim {v.claim} could not be read ({e})"
      | .ok sc =>
        if sc.provisioner == staticProvisioner then
          .error s!"StorageClass {v.scName} is {staticProvisioner} (a static local volume is not re-created)"
        else match v.pv with
        | .error e => .error s!"the volume of claim {v.claim} could not be read ({e})"
        | .ok p =>
          if v.volumeName.isEmpty then .error s!"claim {v.claim} is not bound to a volume"
          else if p.provisionedBy != sc.provisioner then
            .error s!"volume {p.name} was not provisioned dynamically by {sc.provisioner} (provisioned-by is \"{p.provisionedBy}\")"
          else if p.reclaim != "Delete" then
            .error s!"volume {p.name} has reclaimPolicy {p.reclaim}, not Delete (a deleted claim would leave it Released)"
          else if v.uid.isEmpty || p.uid.isEmpty then .error s!"the uid of claim {v.claim} or volume {p.name} is unknown"
          else .ok { claim := v.claim, claimUid := v.uid, pv := p.name, pvUid := p.uid, origPolicy := p.reclaim }
  { hasClaim := !vs.isEmpty,
    reseedWhy := match r with | .error e => if vs.isEmpty then none else some e | .ok _ => none,
    plan := match r with | .ok p => some p | .error _ => none }

/-- (a) Why `n` cannot run the (recreated) pod by the node and the pod alone,
    whatever else runs in the cluster: the pod's requests understood, the
    node's allocatable understood, Ready, not cordoned, taints, nodeSelector,
    required nodeAffinity. No other pod is read for this. -/
def nodeOnlyReject (pod : PodFact) (n : NodeFact) : Option String :=
  [ if !pod.reqUnknown.isEmpty then some s!"checked without the pod's requests ({pod.reqUnknown})" else none,
    if !n.allocUnknown.isEmpty then some s!"with an allocatable that cannot be understood ({n.allocUnknown})" else none,
    if !n.ready then some "not Ready" else none,
    if n.unschedulable then some "cordoned (unschedulable)" else none,
    (n.taints.find? fun t => (t.effect == "NoSchedule" || t.effect == "NoExecute")
        && !pod.tolerations.any (·.tolerates t)).map fun t => s!"tainted {t.key}:{t.effect}, which the pod does not tolerate",
    if pod.nodeSelector.all (fun (k, v) => n.labels.lookup k == some v) then none else some "not matching the pod's nodeSelector",
    if termsHold pod.affinity n.labels n.name then none else some "not matching the pod's nodeAffinity" ].findSome? id

/-- (b) Why `n` cannot run the pod by the pods placed in the cluster: free
    requests (allocatable minus the requests of the pods placed there), the
    pod count, required podAntiAffinity. `placed` must hold the pods of `n`
    and, for an anti-affinity term, those of every node in `n`'s topology
    domain (`podNodesNeeded`); pods elsewhere are not looked at. -/
def nodePodReject (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact) (n : NodeFact) : Option String :=
  let here := placed.filter fun p => !p.done && p.node == n.name && !(p.name == pod.name && p.«namespace» == pod.«namespace»)
  let usedCpu := here.foldl (fun a p => a + p.cpuM) 0
  let usedMem := here.foldl (fun a p => a + p.memB) 0
  let antiHit := pod.anti.any fun t =>
    match t.selector, n.labels.lookup t.topologyKey with
    | some sel, some tv =>
      placed.any fun p =>
        !p.done && !p.node.isEmpty && !(p.name == pod.name && p.«namespace» == pod.«namespace»)
          && (if t.namespaces.isEmpty then p.«namespace» == pod.«namespace» else t.namespaces.contains p.«namespace»)
          && sel.all (·.holds p.labels "")
          && ((nodes.find? (·.name == p.node)).bind (·.labels.lookup t.topologyKey)) == some tv
    | _, _ => false
  [ if here.any (!·.reqUnknown.isEmpty) then some "holding a pod whose requests cannot be understood" else none,
    if usedCpu + pod.cpuM > n.cpuM then some "without the free cpu the pod requests" else none,
    if usedMem + pod.memB > n.memB then some "without the free memory the pod requests" else none,
    if here.length + 1 > n.pods then some "full (pod count)" else none,
    if antiHit then some "excluded by the pod's required podAntiAffinity" else none ].findSome? id

/-- Why `n` cannot run the (recreated) pod, whatever its volume: Ready, not
    cordoned, taints, nodeSelector, required nodeAffinity (`nodeOnlyReject`),
    then free requests, the pod count, required podAntiAffinity
    (`nodePodReject`). `placed` are the pods of the nodes `podNodesNeeded`
    names (every pod of the cluster is also fine). -/
def nodeReject (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact) (n : NodeFact) : Option String :=
  match nodeOnlyReject pod n with
  | some w => some w
  | none => nodePodReject nodes pod placed n

/-- The nodes whose pods `nodePodReject` needs for `pod`, given the nodes that
    passed `nodeOnlyReject`: those nodes themselves, and for each required
    pod anti-affinity term (with a selector) every node that has the same
    value of the term's topologyKey as one of them (a zone term: the whole
    zone). Names only of nodes in `nodes`. -/
def podNodesNeeded (nodes : List NodeFact) (pod : PodFact) : List String :=
  let cands := nodes.filter fun n => (nodeOnlyReject pod n).isNone
  let domain := pod.anti.flatMap fun t =>
    match t.selector with
    | none => []
    | some _ =>
      let tvs := cands.filterMap (·.labels.lookup t.topologyKey)
      (nodes.filter fun m => match m.labels.lookup t.topologyKey with
        | some v => tvs.contains v
        | none => false).map (·.name)
  (cands.map (·.name) ++ domain).eraseDups

/-- "2 node(s) cordoned; 1 node(s) tainted ..." -/
def groupReasons (rs : List String) : String :=
  if rs.isEmpty then "no node could be read"
  else String.intercalate "; " (rs.eraseDups.map fun r => s!"{rs.count r} node(s) {r}")

/-- what a pod's data will do -/
inductive Choice where
  /-- no claim (tmpfs / emptyDir): recreated as before -/
  | noVolume
  /-- the claim is reused; the nodes it can come back on -/
  | keep (nodes : List String)
  /-- the claim is re-created from the master; the nodes it can come back on -/
  | reseed (plan : Reseed) (nodes : List String)
  /-- neither: nothing is changed -/
  | blocked (why : String)
  deriving Repr

structure MovePlan where
  choice : Choice := .noVolume
  /-- keep chosen and the reseed conditions hold: the fallback of the switch -/
  alt : Option Reseed := none
  /-- the nodes a reseed could use (empty when the reseed conditions fail) -/
  reseedNodes : List String := []
  deriving Repr

/-- The plan, made BEFORE a pod is deleted or made a proxy (pure; read again
    every pass). keep first (the data is reused, nothing is copied), then
    reseed, else blocked with both reasons. `vols` = the pod's claims as read
    (`.error`: not readable, never taken for "no claim"). -/
private def planMoveCore (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact)
    (vols : Except String (List VolRead)) : MovePlan :=
  match vols with
  | .error e => { choice := .blocked s!"its volumes could not be read ({e})" }
  | .ok [] => { choice := .noVolume }
  | .ok vs =>
    let asm := assess vs
    let keepBlock : Option String := vs.findSome? fun v =>
      match v.pv with
      | .error e => some s!"its claim {v.claim} or its volume could not be read ({e})"
      | .ok p =>
        if v.volumeName.isEmpty then some s!"its claim {v.claim} is not bound to a volume"
        else if p.localOrHost && !p.hasAffinity then some s!"its claim {v.claim} is on node-local volume {p.name}"
        else none
    let keepRej := fun (n : NodeFact) =>
      match nodeReject nodes pod placed n with
      | some w => some w
      | none => vs.findSome? fun v => match v.pv with
        | .ok p => if termsHold p.affinity n.labels n.name then none else some s!"outside volume {p.name}'s nodeAffinity"
        | .error _ => none
    let keepNodes := if keepBlock.isSome then [] else (nodes.filter fun n => (keepRej n).isNone).map (·.name)
    let keepWhy := match keepBlock with
      | some w => w
      | none =>
        let g := groupReasons (nodes.filterMap keepRej)
        match vs.findSome? (fun (v : VolRead) => match v.pv with | .ok p => if p.localOrHost then some (v.claim, p.name) else none | .error _ => none) with
        | some (c, pn) => s!"its claim {c} is on node-local volume {pn} (it follows no pod to another node); {g}"
        | none => g
    let topo := match vs with
      | [v] => match v.sc with | .ok sc => sc.allowedTopologies | .error _ => []
      | _ => []
    let reseedRej := fun (n : NodeFact) =>
      match nodeReject nodes pod placed n with
      | some w => some w
      | none => if termsHold topo n.labels n.name then none else some "outside the StorageClass's allowedTopologies"
    let reseedNodes := (nodes.filter fun n => (reseedRej n).isNone).map (·.name)
    let reseedWhy := match asm.plan, asm.reseedWhy with
      | some _, _ => groupReasons (nodes.filterMap reseedRej)
      | none, some w => w
      | none, none => "its claim cannot be assessed"
    let rn := if asm.plan.isSome then reseedNodes else []
    if !keepNodes.isEmpty then { choice := .keep keepNodes, alt := asm.plan, reseedNodes := rn }
    else match asm.plan with
      | some p => if !reseedNodes.isEmpty then { choice := .reseed p reseedNodes, reseedNodes := rn }
                  else { choice := .blocked s!"no node can take over its data. keep: {keepWhy}. reseed: {reseedWhy}" }
      | none => { choice := .blocked s!"no node can take over its data. keep: {keepWhy}. reseed: not possible ({reseedWhy})" }

def planMove (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact)
    (vols : Except String (List VolRead)) : MovePlan :=
  match vols with
  | .ok (_ :: _) =>
    if !pod.reqUnknown.isEmpty then
      { choice := .blocked s!"its resource requests cannot be understood ({pod.reqUnknown}), so no node can be checked; nothing is changed" }
    else planMoveCore nodes pod placed vols
  | _ => planMoveCore nodes pod placed vols

/-- The nodes a plan offers: the keep nodes and the reseed nodes; for a pod
    without a claim every node that passes `nodeReject`; none when blocked.
    Shared by the move and the readiness check. -/
def MovePlan.candidates (plan : MovePlan) (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact) : List String :=
  match plan.choice with
  | .noVolume => (nodes.filter fun n => (nodeReject nodes pod placed n).isNone).map (·.name)
  | .blocked _ => []
  | .keep ns => (ns ++ plan.reseedNodes).eraseDups
  | .reseed _ ns => (ns ++ plan.reseedNodes).eraseDups

/-- The nodes a pod could be run on besides the one it is on, by the move's own
    plan (`planMove`; the same keep conditions: Ready, schedulable, taints,
    nodeSelector, required nodeAffinity, required podAntiAffinity, free
    requests, and the volume's nodeAffinity). A pod without a claim: every
    node that passes `nodeReject`; a pod whose claim is kept: the keep nodes.
    A pod that is bound to its node by its data (the claim cannot follow:
    `reseed` / `blocked`) has no other place: none. Shared by the readiness
    check's plan and node-aware placement's "could this be avoided". -/
def placeableNodes (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact)
    (vols : Except String (List VolRead)) : List String :=
  let plan := planMove nodes pod placed vols
  match plan.choice with
  | .noVolume => plan.candidates nodes pod placed
  | .keep ns => ns
  | _ => []

/-- Whether the volume plan (keep / reseed / blocked) is made for a candidate.
    A proxy is planned too: it has no data of its own, but its recreated pod
    needs a node its claim can reach — with a node-local claim and no plan the
    move started, the pod was Unschedulable and the move ended STUCK. A pod
    whose role is unknown is not planned (it is not movable). -/
def needsVolumePlan (movable : Bool) (role : String) : Bool :=
  movable && (role == "master" || role == "slave" || role == "proxy")

/-- A flared pod on a cordoned node, with what the start decision needs. -/
structure Cand where
  pod : String
  key : String
  uid : String
  node : String
  role : String
  partition : Int
  /-- the other copies of its partition -/
  others : List CopyFact
  /-- master: the replica that takes over (an uncordoned, caught-up Active Slave) -/
  successor : Option String
  /-- Terminating / not Ready pods are not moved -/
  movable : Bool := true
  /-- what its data will do (keep / reseed / nothing) -/
  plan : MovePlan := {}
  deriving Repr

inductive Start where
  | idle
  | start (m : Move)
  deriving Repr

/-- the method of a plan, for the move and its announcement -/
def Choice.method : Choice → String
  | .reseed _ _ => "reseed"
  | _ => "keep"

def Choice.nodes : Choice → List String
  | .keep ns => ns
  | .reseed _ ns => ns
  | _ => []

/-- Start the next move if none is active: slaves before masters (a master's
    handover is the more disruptive step, so the replicas of its partition
    are settled first), ties by pod name. Candidates that cannot start are
    reported (blocked) and skipped; they stay held by the node guard, and
    NOTHING is changed for them (no proxy, no deleted pod, no claim). -/
def next (cfg : Config) (l : Ledger) (cordoned : List String) (cs : List Cand) (nowMs : Nat)
    : Start × List Blocked :=
  -- a done move for the same UID means the observation is stale (a moved pod
  -- comes back with a new UID); a cancelled one may start again (new request)
  let cands := cs.filter fun c => cordoned.contains c.node
    && !(l.moves.any fun m => m.pod == c.pod && (!m.finished || (m.phase == .done && m.podUid == c.uid)))
  let sorted := (cands.toArray.qsort fun a b =>
    let ra := if a.role == "master" then 1 else 0
    let rb := if b.role == "master" then 1 else 0
    if ra != rb then ra < rb else a.pod < b.pod).toList
  let why : Cand → Option String := fun c =>
    if !c.movable then some "the pod is not Ready or is terminating"
    else match c.plan.choice with
      | .blocked w => some s!"{w}; nothing is changed, the plan is made again every pass (uncordon to keep it here)"
      | _ =>
        if c.role == "master" && c.successor.isNone then
          some "no caught-up replica on an uncordoned node to take the master over"
        else startBlock cfg c.role [c.node] c.others
  let halt := l.violationHalt nowMs
  let why : Cand → Option String := fun c => match halt with | some h => some h | none => why c
  let blocked := sorted.filterMap fun c => (why c).map fun w => ({ pod := c.pod, node := c.node, reason := w } : Blocked)
  if (l.active).isSome then (.idle, blocked)
  else match sorted.find? (fun c => (why c).isNone) with
    | none => (.idle, blocked)
    | some c =>
      let ch := c.plan.choice
      (.start { id := s!"mv{l.seq + 1}-{c.uid.take 8}", node := c.node, pod := c.pod, podUid := c.uid,
                key := c.key, role := c.role, partition := c.partition, phase := .pending,
                successor := c.successor.getD "", startedMs := nowMs, phaseMs := nowMs,
                reason := s!"started ({ch.method}{if ch.nodes.isEmpty then "" else s!"; nodes {String.intercalate ", " (ch.nodes.take 4)}"})",
                volume := ch.method,
                rs := match ch with | .reseed p _ => some p | _ => none,
                alt := match ch with | .keep _ => c.plan.alt | _ => none },
       blocked.filter fun b => b.pod != c.pod)

-- ═══════════════════════════════════════════════════════════════════════
-- The node guard (plan C.6)
-- ═══════════════════════════════════════════════════════════════════════

inductive Guard where
  /-- the pod has no move and is not on a cordoned node: the usual rules -/
  | unrelated
  /-- refuse, retry later (429) -/
  | hold (why : String)
  /-- allow, after writing `admitted` for this move (CAS) -/
  | permit (m : Move)
  deriving Repr, BEq, Inhabited

/-- What the guard does with the eviction / delete of a pod. `podUid`, its
    serving label and node come from the review; `cordoned` from the Nodes. -/
def guard (l : Ledger) (cordoned : List String) (podName podUid podNode : String) (podServing : Bool)
    (podRole : Option FlareRole) : Guard :=
  match l.forPod podName with
  | some m =>
    if m.phase != .released then
      .hold s!"flare: pod {podName} is being moved off node {m.node} (phase {m.phase}{if m.reason.isEmpty then "" else s!": {m.reason}"}); eviction is held until it is released"
    else if m.podUid != podUid then
      .hold s!"flare: the move {m.id} is for another incarnation of {podName} (uid {m.podUid}, this one {podUid})"
    else if podServing then
      .hold s!"flare: pod {podName} carries the serving label again; the move {m.id} does not release it"
    else if !(cordoned.contains m.node && podNode == m.node) then
      .hold s!"flare: node {m.node} is no longer cordoned (or the pod is elsewhere); the move {m.id} does not release the pod"
    else .permit m
  | none =>
    -- every flared pod on a cordoned node is moved, a proxy too: it still
    -- serves clients until the move takes it out of their Service. A proxy's
    -- move is never blocked (startBlock), it only waits for its turn
    -- (41200478947 C1: the master just handed over was a proxy with its move
    -- not yet started, and "a proxy holds no data" let its eviction through)
    if cordoned.contains podNode then
      .hold s!"flare: node {podNode} is cordoned and the cordon move of {podName} has not been released (not started: waiting for its turn{if podRole == some FlareRole.Proxy then "" else " or for enough real copies"}, see status.nodeMoves)"
    else .unrelated

/-- Record the AdmissionReview uid the guard is about to allow with. -/
def Ledger.admit (l : Ledger) (m : Move) (reviewUid : String) : Ledger :=
  l.upsert { m with admittedUid := reviewUid }

/-- uncordon: may this move still be cancelled? (After `released` it may not.) -/
def Move.cancellable (m : Move) : Bool :=
  match m.phase with
  | .pending | .handingOver | .proxied | .unserved => true
  -- S0 only reads: nothing of the volume is changed yet
  | .reseeding => m.rs.any (·.phase == .verify)
  | _ => false

-- ═══════════════════════════════════════════════════════════════════════
-- Persistence (FlareCluster status.nodeMoves)
-- ═══════════════════════════════════════════════════════════════════════

open Lean in
def Reseed.toJson (r : Reseed) : Json :=
  Json.mkObj [("phase", Json.str r.phase.toString), ("gen", Json.num r.gen), ("claim", Json.str r.claim),
    ("claimUid", Json.str r.claimUid), ("pv", Json.str r.pv), ("pvUid", Json.str r.pvUid),
    ("origPolicy", Json.str r.origPolicy), ("copies", Json.num r.copies),
    ("newClaimUid", Json.str r.newClaimUid), ("newPv", Json.str r.newPv), ("switched", Json.bool r.switched),
    ("switchPodUid", Json.str r.switchPodUid)]

open Lean in
/-- strict: a record of steps that does not parse fails the whole ledger read
    (the operator then touches nothing and leaves the old PV as it is) -/
def Reseed.fromJson? (j : Json) : Option Reseed := do
  let s := fun (k : String) => (j.getObjValAs? String k).toOption
  let phase ← (s "phase") >>= RPhase.fromString?
  pure { phase, gen := ((j.getObjValAs? Nat "gen").toOption).getD 0, claim := (s "claim").getD "",
         claimUid := (s "claimUid").getD "", pv := (s "pv").getD "", pvUid := (s "pvUid").getD "",
         origPolicy := (s "origPolicy").getD "Delete", copies := ((j.getObjValAs? Nat "copies").toOption).getD 0,
         newClaimUid := (s "newClaimUid").getD "", newPv := (s "newPv").getD "",
         switched := ((j.getObjValAs? Bool "switched").toOption).getD false,
         switchPodUid := (s "switchPodUid").getD "" }

open Lean in
def Move.toJson (m : Move) : Json :=
  Json.mkObj ([("id", Json.str m.id), ("generation", Json.num m.generation), ("node", Json.str m.node),
    ("pod", Json.str m.pod), ("podUid", Json.str m.podUid), ("key", Json.str m.key), ("role", Json.str m.role),
    ("partition", Json.num m.partition), ("phase", Json.str m.phase.toString),
    ("successor", Json.str m.successor), ("reason", Json.str m.reason), ("held", Json.bool m.held),
    ("attempts", Json.num m.attempts), ("admittedUid", Json.str m.admittedUid),
    ("restored", Json.bool m.restored), ("stuck", Json.bool m.stuck), ("stuckMs", Json.num m.stuckMs),
    ("startedMs", Json.num m.startedMs),
    ("phaseMs", Json.num m.phaseMs), ("releasedMs", Json.num m.releasedMs), ("unservedMs", Json.num m.unservedMs),
    ("volume", Json.str m.volume), ("unschedMs", Json.num m.unschedMs), ("placeFail", Json.str m.placeFail)] ++
    (match m.rs with
     | some r => [("reseed", Reseed.toJson r)]
     | none => []) ++
    (match m.alt with
     | some r => [("alt", Reseed.toJson r)]
     | none => []))

open Lean in
def Move.fromJson? (j : Json) : Option Move := do
  let s := fun (k : String) => (j.getObjValAs? String k).toOption
  let n := fun (k : String) => (j.getObjValAs? Nat k).toOption
  let id ← s "id"
  let node ← s "node"
  let pod ← s "pod"
  let phase ← (s "phase") >>= Phase.fromString?
  let rs ← match j.getObjVal? "reseed" with
    | .ok r => (Reseed.fromJson? r).map some
    | .error _ => some none
  let alt ← match j.getObjVal? "alt" with
    | .ok r => (Reseed.fromJson? r).map some
    | .error _ => some none
  pure { id, node, pod, phase,
         generation := (n "generation").getD 1, podUid := (s "podUid").getD "", key := (s "key").getD "",
         role := (s "role").getD "", partition := (j.getObjValAs? Int "partition").toOption.getD (-1),
         successor := (s "successor").getD "", reason := (s "reason").getD "",
         held := (j.getObjValAs? Bool "held").toOption.getD false, attempts := (n "attempts").getD 0,
         admittedUid := (s "admittedUid").getD "", restored := (j.getObjValAs? Bool "restored").toOption.getD false,
         stuck := (j.getObjValAs? Bool "stuck").toOption.getD false, stuckMs := (n "stuckMs").getD 0,
         startedMs := (n "startedMs").getD 0, phaseMs := (n "phaseMs").getD 0, releasedMs := (n "releasedMs").getD 0,
         unservedMs := (n "unservedMs").getD 0, volume := (s "volume").getD "keep",
         unschedMs := (n "unschedMs").getD 0, placeFail := (s "placeFail").getD "", rs := rs, alt := alt }

open Lean in
def Reservation.toJson (r : Reservation) : Json :=
  Json.mkObj ([("id", Json.str r.id), ("pod", Json.str r.pod), ("podUid", Json.str r.podUid), ("node", Json.str r.node),
    ("moveId", Json.str r.moveId), ("attempt", Json.num r.attempt), ("tries", Json.num r.tries),
    ("podName", Json.str r.podName), ("phase", Json.str r.phase.toString), ("createdMs", Json.num r.createdMs),
    ("phaseMs", Json.num r.phaseMs), ("deadlineMs", Json.num r.deadlineMs), ("boundNode", Json.str r.boundNode),
    ("rsvUid", Json.str r.rsvUid), ("gen", Json.num r.gen), ("reason", Json.str r.reason),
    ("holdUntilMs", Json.num r.holdUntilMs)] ++
    (if r.watch then [("watch", Json.bool true)] else []) ++
    (if r.violation.isEmpty then [] else [("violation", Json.str r.violation)]))

open Lean in
def Reservation.fromJson? (j : Json) : Option Reservation := do
  let s := fun (k : String) => (j.getObjValAs? String k).toOption
  let n := fun (k : String) => (j.getObjValAs? Nat k).toOption
  let id ← s "id"
  let pod ← s "pod"
  let podName ← s "podName"
  let phase ← (s "phase") >>= RsvPhase.fromString?
  pure { id, pod, podName, phase, podUid := (s "podUid").getD "", node := (s "node").getD "",
         moveId := (s "moveId").getD "", attempt := (n "attempt").getD 1, tries := (n "tries").getD 1,
         createdMs := (n "createdMs").getD 0, phaseMs := (n "phaseMs").getD 0,
         deadlineMs := (n "deadlineMs").getD 0, boundNode := (s "boundNode").getD "",
         rsvUid := (s "rsvUid").getD "", gen := (n "gen").getD 0, reason := (s "reason").getD "",
         holdUntilMs := (n "holdUntilMs").getD 0,
         watch := (j.getObjValAs? Bool "watch").toOption.getD false, violation := (s "violation").getD "" }

open Lean in
def ReqUnit.toJson (u : ReqUnit) : Json :=
  Json.mkObj [("cluster", Json.str u.cluster), ("podUid", Json.str u.podUid), ("attempt", Json.num u.attempt),
    ("atMs", Json.num u.atMs)]

open Lean in
def ReqUnit.fromJson? (j : Json) : Option ReqUnit := do
  let cluster ← (j.getObjValAs? String "cluster").toOption
  let podUid ← (j.getObjValAs? String "podUid").toOption
  let attempt ← (j.getObjValAs? Nat "attempt").toOption
  let atMs ← (j.getObjValAs? Nat "atMs").toOption
  pure { cluster, podUid, attempt, atMs }

open Lean in
def Ledger.toJson (l : Ledger) : Json :=
  Json.mkObj ([("seq", Json.num l.seq), ("moves", Json.arr (l.moves.map Move.toJson).toArray),
    ("blocked", Json.arr (l.blocked.map fun b =>
      Json.mkObj [("pod", Json.str b.pod), ("node", Json.str b.node), ("reason", Json.str b.reason)]).toArray)] ++
    -- written only when there is something: a cluster with the switch off keeps its record as it was
    (if l.reservations.isEmpty then [] else [("reservations", Json.arr (l.reservations.map Reservation.toJson).toArray)]) ++
    (if l.reqHistory.isEmpty then [] else [("reqHistory", Json.arr (l.reqHistory.map ReqUnit.toJson).toArray)]))

open Lean in
/-- Strict, like the other ledgers: one malformed move fails the whole read. -/
def Ledger.fromJson? (j : Json) : Option Ledger := do
  let moves ← match j.getObjVal? "moves" with
    | .ok (Json.arr a) => a.toList.mapM Move.fromJson?
    | .ok _ => none
    | .error _ => some []
  let blocked := match j.getObjVal? "blocked" with
    | .ok (Json.arr a) => a.toList.filterMap fun b =>
        match (b.getObjValAs? String "pod").toOption, (b.getObjValAs? String "node").toOption with
        | some pod, some node => some ({ pod, node, reason := (b.getObjValAs? String "reason").toOption.getD "" } : Blocked)
        | _, _ => none
    | _ => []
  let reservations ← match j.getObjVal? "reservations" with
    | .ok (Json.arr a) => a.toList.mapM Reservation.fromJson?
    | .ok _ => none
    | .error _ => some []
  let reqHistory ← match j.getObjVal? "reqHistory" with
    | .ok (Json.arr a) => a.toList.mapM ReqUnit.fromJson?
    | .ok _ => none
    | .error _ => some []
  pure { seq := (j.getObjValAs? Nat "seq").toOption.getD 0, moves, blocked, reservations, reqHistory }

def Ledger.summary (l : Ledger) : String :=
  match l.moves.filter (!·.finished) with
  | [] => if l.blocked.isEmpty then "no node moves" else s!"no node move running; {l.blocked.length} blocked"
  | ms => String.intercalate "; " <| ms.map fun m =>
      s!"{m.pod}@{m.node} {m.phase}{if m.stuck then " STUCK" else ""} g{m.generation}{if m.reason.isEmpty then "" else s!" ({m.reason})"}"

end FlareOperator.NodeMove

/-
  StateMachine/Handover.lean — the ordered handover of a planned master
  switch (flare-lossless-handover; design:
  flare-ci-inputs/decisions/HANDOVER-DESIGN-rc68.md).

  A Terminating master used to be switched in ONE map: old master → Proxy,
  successor → Master, sent to every pod in parallel. Nothing ordered the
  two pods' application of it, so a write could be applied by the old master
  after the successor already served as master (two masters, a version
  collision), or the old master could stop with forwards to the successor
  still queued (acknowledged writes missing on the new master).

  Here the switch is three maps, each confirmed before the next:

    requested ── V1: old master Master/Down (the partition keeps no master,
         │       writes wait for one — flared W), successor stays Slave
         ▼
    demoting ── the old master reports node_map_version ≥ V1
         ▼
    draining ── the old master has nothing in flight to the successor and
         │       dropped / failed to it nothing since the start
         ▼
    promoting ── V2: successor Master/Active, old master Proxy; every pod
         │       that can take a write reports ≥ V2 and the successor reports
         ▼       own_role=master
    done

  Abort (only before promoting): the bound passed, the successor stopped
  being eligible, or the old master restarted (its counters are not
  comparable). V1′ puts the old master back as Master/Active; the writes
  waiting for a master go to it.

  Everything here is pure; Main reads the observations and sends the maps.
-/
import Lean.Data.Json
import FlareOperator.K8s.FlareCluster
import FlareOperator.StateMachine.HandoverFence
import FlareOperator.StateMachine.WindowApi
import FlareOperator.Crypto.Sha256

namespace FlareOperator.Handover

open FlareOperator.K8s

inductive Phase where
  | requested
  | demoting
  | draining
  | promoting
  | done
  | aborted
  /-- history continuation (docs/design-handover-history-continuation.md
      addendum 2): the successor and the eligible replicas are prepared -/
  | preparing
  /-- V2 went (or goes) to the prepared replicas only; they commit on it -/
  | committingReplicas
  /-- no replica committed (proven): V1' and discards, nothing else -/
  | rollingBack
  deriving Repr, BEq, Inhabited

def Phase.toString : Phase → String
  | .requested => "requested"
  | .demoting => "demoting"
  | .draining => "draining"
  | .promoting => "promoting"
  | .done => "done"
  | .aborted => "aborted"
  | .preparing => "preparing"
  | .committingReplicas => "committingReplicas"
  | .rollingBack => "rollingBack"

instance : ToString Phase := ⟨Phase.toString⟩

def Phase.fromString? : String → Option Phase
  | "requested" => some .requested
  | "demoting" => some .demoting
  | "draining" => some .draining
  | "promoting" => some .promoting
  | "done" => some .done
  | "aborted" => some .aborted
  | "preparing" => some .preparing
  | "committingReplicas" => some .committingReplicas
  | "rollingBack" => some .rollingBack
  | _ => none

/-- A phase in which the old master is master/down in the maps sent. -/
def Phase.oldIsDown : Phase → Bool
  | .demoting | .draining | .preparing | .committingReplicas => true
  | _ => false

/-- One handover, per partition. -/
structure Entry where
  partition : Nat
  oldMaster : String
  successor : String
  /-- the old master's pod (UID) when the handover started: a pod replaced
      under the same name is another process, never rolled back to -/
  oldUid : String := ""
  /-- the old master's pod was gone or replaced mid-way: no rollback map (it
      would make the new, possibly empty, process the master) -/
  noRollback : Bool := false
  /-- the promotion follows a drain proven clean (old master at ≥ V1, the
      same process, nothing in flight to the successor, no new drop or
      failure). Only such a promotion may use the lossless exception of the
      promotion gate (PromotionEvidence.handoverCommitAllows); a promotion
      after the old master's pod went away was not drained and takes the
      normal rules. -/
  drainProven : Bool := false
  /-- 1 for the first handover of this old master's pod, +1 for each retry
      after an abort (Config.maxAttempts) -/
  attempt : Nat := 1
  phase : Phase := .requested
  /-- node map versions of the demote / promote / rollback maps once sent -/
  v1 : Option Nat := none
  v2 : Option Nat := none
  vBack : Option Nat := none
  /-- the old master's process (reconstruction_boot_id) when the counters
      below were read: another process = counters not comparable -/
  oldBoot : Option Nat := none
  /-- the old master's proxy_write_dropped / failed to the successor when the
      handover started (the drain must not add to them) -/
  dropped0 : Option Nat := none
  failed0 : Option Nat := none
  /-- the successor's pod UID, process (boot id) and copy id when it was read
      R3 eligible and the demote started: the drain proves currency only for
      this process and copy, so another one aborts the handover and the
      commit accepts the handover exception only for it (review of the
      a8b9793 matrix: SAF-08 / R3 Unknown) -/
  successorBinding : String := ""
  startedMs : Nat := 0
  /-- when the demote started (Th is measured from here) -/
  demotedMs : Nat := 0
  phaseMs : Nat := 0
  reason : String := ""
  /-- history continuation: the handover id, the successor's prepared S,
      E' and master_id, the prepared replicas with their binding at the
      prepare, the replicas whose commit was confirmed (binding, epoch,
      master_id, map version, no pending), the leader epoch that wrote
      this entry, and whether V2 went to every pod (after the targeted
      send to the prepared replicas) -/
  hid : String := ""
  contSeq : Option Nat := none
  toEpoch : String := ""
  contMasterId : String := ""
  prepared : List (String × String) := []
  committed : List String := []
  leaderEpoch : Nat := 0
  fullSent : Bool := false
  /-- addendum 5: the successor pod (UID) whose removal its kubelet
      confirmed (recorded by the node guard): only this proves the
      successor's process stopped — NotFound or another UID does not
      (force delete, a partitioned node) -/
  successorStopped : String := ""
  /-- addendum 2 §3 / 4 §2: the original successor replaced by a committed
      replica after its kubelet-confirmed stop; no map makes it Master again
      in this handover (it is a proxy in V3) -/
  fencedOut : String := ""
  /-- addenda 6–9: the break-glass consumed for this handover (the compact
      JSON of HandoverFence.FencedBy: value, who, review uid, when); a
      person declared the silent successor stopped or cut off. Used once;
      kept for the audit. -/
  fencedBy : String := ""
  /-- the successor was armed for this continuation's V2 (the promoting
      full send): it commits E' = toEpoch at promotion, so the completion
      also requires that epoch (an arm refusal promotes it the ordinary
      way, with a new epoch) -/
  successorArmed : Bool := false
  /-- the master-absent window of the ROLLBACK map (V1') was closed in the
      operator's log (every pod confirmed V1'). Kept in the ledger, with
      vBack, so that a window left open by a lost lease or a failed API call
      is closed by whoever resumes the handover, once (see `rbCloseDue`) -/
  rbWindowClosed : Bool := false
  /-- the 100 ms window protocol (docs/design-handover-window-100ms.md,
      revision 3): the leader generation `g` this handover runs under
      (0 = the legacy sequence, no generation on any line), the old master's
      TOTAL proxy_write_dropped / failed when the participants were opened
      (the re-validation after `fence_report` compares totals), L as
      `fence_report` returned it, and whether the successor's `discard`
      succeeded (the only thing that lets V1' go out) -/
  gen : Nat := 0
  winDropped0 : Option Nat := none
  winFailed0 : Option Nat := none
  winL : Option Nat := none
  winDiscarded : Bool := false
  /-- the old master's `master_id|incarnation|epoch` when the participants were
      opened, and the map version the sealed records are armed for -/
  winOld : String := ""
  winArm : Nat := 0
  /-- the V2 INTENT the ledger names with `v2` (StateMachine/WindowApi.lean, rule 3):
      the digest of the payload map that was committed (who is master of which
      partition) and the participants it was committed for (the successor and
      the prepared / sealed replicas). Empty = an older record: the version alone. -/
  v2Digest : String := ""
  v2Parts : List String := []
  /-- the pre-forward gate (`preForwardClear`) was NOT clear when a handover of
      this old master pod aborted while draining: a client write the successor
      passed to the old master (an older release) may still be applied there as
      a replica's copy. Persistent: kept by every later attempt and by the
      aborted entry, which then holds the old master out of the one-map drain
      for as long as its process lives (`preBlocked`). A person decides. -/
  preUnconfirmed : Bool := false
  deriving Repr, Inhabited, BEq

structure Ledger where
  entries : List Entry := []
  deriving Repr, Inhabited, BEq

structure Config where
  /-- Th: demote → promote must be reached within this (else abort) -/
  handoverMs : Nat := 10000
  /-- how long `requested` may wait for its preconditions -/
  startMs : Nat := 30000
  /-- handovers of one old master pod, the first included: an abort that
      rolled back (the old master serves again) is retried after
      `retryDelayMs` while attempts remain (L7: the one-map drain is not
      the fallback while a lossless handover can still be tried) -/
  maxAttempts : Nat := 3
  retryDelayMs : Nat := 5000
  /-- history continuation (docs/design-handover-history-continuation.md):
      after a clean drain, prepare the successor and the eligible replicas
      so they keep their copies instead of rebuilding -/
  continuation : Bool := false
  /-- how long a prepared (pending) history outlives the handover's own
      deadline (= HandoverDrive.pendingGraceMs): after
      demotedMs + handoverMs + pendingGraceMs flared drops the pending
      record by itself and a successor promoted later takes a NEW epoch -/
  pendingGraceMs : Nat := 30000
  deriving Repr

/-- What the SUCCESSOR's flared reports about the client writes it passed on
    to the old master (pre forwards), read together with the old master's own
    stats. An old master that is still an older release (rc81) applies a pre
    that reaches it AFTER V2 as a replica's copy (the successor is the master
    by then; its L4 check) and answers STORED, and the new master has nothing
    (T9). No time bound is safe: the older release judges a pre only after it
    was received and locked, and its master-wait timer starts after that check,
    so a forward held in a TCP buffer, before the receive or behind a lock can
    be applied at any later time. What proves it harmless is an ANSWER
    (nothing of that attempt is left) or the RETIREMENT of the process that
    could still receive it (it started after the attempt was sent). -/
structure PreFwd where
  /-- the reading is of the bound process (same boot id as the successor
      binding the demote recorded) -/
  sameBoot : Bool := false
  /-- the successor's map version was read BEFORE its counts, in the same reply
      (`proxy_pre_map_version`), and it is V1 or more: from then on it sends no
      new client write to the old master, and what was sent under an older map
      is in the counts. A version read after the counts proves nothing about
      them (the counts could be of the old map) -/
  v1Applied : Bool := false
  /-- the successor's stats were read BEFORE the old master's: the unanswered
      age is then read no later than the old master's process age, so comparing
      them can only err toward "not retired". The reverse order (or reads side
      by side, or a gap that cannot be told) can take an old master that
      restarted after the attempt for one that did not, by the read skew -/
  orderedReads : Bool := false
  /-- `proxy_pre_in_flight[old master]`: queued or sent and not settled (a
      forward held before its send counts) -/
  inFlight : Nat := 0
  /-- `proxy_pre_unanswered[old master]`: attempts that may have been sent and
      ended with no answer, since the successor's process started (every
      attempt counts, also one a later attempt of the same write answered) -/
  unanswered : Nat := 0
  /-- `proxy_pre_unanswered_age_ms[old master]`: ms since the LAST of them was sent -/
  unansweredAgeMs : Option Nat := none
  /-- the old master's process age in ms (its `uptime`, rounded up), read with
      the successor's counts; none = not readable -/
  oldAgeMs : Option Nat := none
  /-- the old master judges a marked pre by the mark (its stats carry
      `proxy_pre_in_flight`, a release with the T9 fix); `some false` = an older
      release (rc81); none = not readable: unknown, treated as older -/
  oldMarkAware : Option Bool := none
  deriving Repr, BEq

/-- An old release as the old master, the bound boot, V1 applied, nothing
    queued and nothing unanswered: the clear reading (tests, the control seam). -/
def PreFwd.clearOlder : PreFwd := { sameBoot := true, v1Applied := true, orderedReads := true, oldMarkAware := some false }

/-- Slack (ms) between the age of the old master's process and the age of the
    last unanswered send: the two are read one after the other and `uptime`
    counts whole seconds. It is read skew, not a wait: nothing is released by
    time. -/
def preRetireSlackMs : Nat := 5000

/-- Every unanswered attempt to the old master was sent BEFORE the old master's
    process started, so none can still be received by it. -/
def preUnansweredRetired (p : PreFwd) : Bool :=
  p.unanswered == 0 ||
    (p.orderedReads &&
      (match p.unansweredAgeMs, p.oldAgeMs with
        | some age, some old => old + preRetireSlackMs < age
        | _, _ => false))

/-- The pre-forward evidence allows V2.
    - `none` (no reading, or one that is not of the bound process and of a map
      that applied V1): never clear (fail closed).
    - the old master is a release that judges a marked pre by the mark: the
      successor's pre forwards cannot be taken for a replica's copy there, the
      gate is not needed;
    - otherwise (an older release, or one that cannot be told): nothing queued
      or held toward it, and every attempt that ended unanswered is retired. -/
def preForwardClear : Option PreFwd → Bool
  | none => false
  | some p =>
    p.sameBoot && p.v1Applied &&
      (match p.oldMarkAware with
        | some true => true
        | some false => p.inFlight == 0 && preUnansweredRetired p
        | none => false)

/-- Why the pre-forward evidence does not allow V2 yet ("" = it does). -/
def preForwardPending (p : Option PreFwd) : String :=
  match p with
  | none => "the successor's pre-forward statistics are not readable (an older flared or no reply)"
  | some p =>
    if preForwardClear (some p) then "" else
    String.intercalate ", " (
      (if p.sameBoot then [] else ["the successor's boot is not the bound one (unconfirmed)"]) ++
      (if p.v1Applied then [] else ["the successor has not shown V1 applied before its pre counts were taken"]) ++
      (match p.oldMarkAware with
        | some true => []
        | none => ["the old master's release is unknown (treated as older)"]
        | some false =>
          (if p.inFlight == 0 then [] else [s!"proxy_pre_in_flight[old master]={p.inFlight}"]) ++
          (if p.unanswered == 0 || p.orderedReads then [] else ["the old master was not read after the successor (the ages cannot be compared)"]) ++
          (if preUnansweredRetired p then [] else
            [s!"{p.unanswered} pre attempt(s) to the old master ended unanswered (last sent {(p.unansweredAgeMs.map toString).getD "?"} ms ago) and the old master's process (age {(p.oldAgeMs.map toString).getD "?"} ms) is not newer"])))

/-- What Main observed this pass for one entry. `none` = not readable now;
    an unreadable value never advances a phase. -/
structure Obs where
  nowMs : Nat
  /-- the old master's pod is still the one the handover started with (same
      UID); false once it is gone or replaced under the same name -/
  oldSameProcess : Bool := true
  /-- the successor is still an eligible successor: an Active Slave of the
      partition, its pod Ready and not Terminating, no replica repair pending -/
  successorEligible : Bool
  oldMapVersion : Option Nat := none
  oldBoot : Option Nat := none
  inFlightToSuccessor : Option Nat := none
  droppedToSuccessor : Option Nat := none
  failedToSuccessor : Option Nat := none
  /-- the successor's pre-forward evidence toward the old master (read from the
      SUCCESSOR's stats); none = not readable: V2 waits (fail closed) -/
  preFwd : Option PreFwd := none
  /-- node_map_version reported by every pod that can take a client write
      (including the old master and the successor) -/
  entryVersions : List (String × Option Nat) := []
  successorOwnRole : Option String := none
  /-- the successor's own R3 reading this tick is eligible (or a complete
      pre-R3 reply): required before the demote, never inferred -/
  successorR3 : Bool := true
  /-- the successor's binding (pod UID, boot id, copy id) read this tick;
      none = unreadable -/
  successorBinding : Option String := none
  /-- history continuation (read by Main this tick, each bound to the
      prepared binding): replicas whose commit is confirmed, and whether
      EVERY prepared replica was read fresh and still holds its pending
      (no commit — addendum 4 §1; unreadable is never zero) -/
  committedKeys : List String := []
  zeroCommitProven : Bool := false
  /-- the successor answered this tick with a complete reply and the SAME
      binding (pod UID, boot id, copy id) the demote recorded: the process
      that may hold V2 is alive and reachable (addendum 4) -/
  successorAlive : Bool := false
  /-- the successor's rocksdb_source_epoch read this tick -/
  successorEpoch : Option String := none
  /-- this process saw the targeted V2 send to the prepared replicas SKIPPED
      (the live map moved after the commit: nothing went out) and has not
      published it since. False = unknown or sent: a restart forgets it, and
      the deadline then rules as it always did. -/
  v2Unsent : Bool := false
  deriving Repr

/-- What Main does after a step. -/
inductive Action where
  | none
  /-- send the map with this entry's current phase applied (and record the
      version it got with `recordSent`) -/
  | send
  | finish
  /-- history continuation: prepare the successor and the eligible replicas
      (Main reads, prepares and records with `afterPrepare`) -/
  | prepare
  /-- send V2 to the prepared replicas only -/
  | sendTargeted
  deriving Repr, BEq

/-- The counters to the successor have not grown since the start, and the
    process is the same one. Unknown = not proven. -/
def drainClean (e : Entry) (o : Obs) : Bool :=
  match e.oldBoot, o.oldBoot, e.dropped0, o.droppedToSuccessor, e.failed0, o.failedToSuccessor with
  | some b0, some b, some d0, some d, some f0, some f => b0 == b && d <= d0 && f <= f0
  | _, _, _, _, _, _ => false

/-- The slaves of a partition that may succeed `oldMaster` before their own
    precheck (R3 eligible, complete binding) is read: an Active Slave of the
    partition in the map, its pod Ready and not Terminating, no replica
    repair pending. Map order. The handover's per-tick successor check and
    the successor picker share it (review of 92a73e6: the picker ignored the
    repair ledger and kept choosing a slave the check refused). -/
def successorCandidates (s : FlareClusterState) (slaves : List String) (partIdx : Int) (oldMaster : String)
    (readyKeys repairDests : List String) : List String :=
  slaves.filter fun k =>
    k != oldMaster && readyKeys.contains k && !repairDests.contains k
      && (s.lookupNode k).any fun n => n.role == FlareRole.Slave && n.partition == partIdx && n.state == FlareState.Active

/-- The old master's flared reports what the drain proof needs: its process
    (reconstruction_boot_id) and the per-destination forward counters (a
    `proxy_write_failed` line is always present since they exist). A complete
    reply without them is a flared from a release before the handover (rc68
    and older): it can never be handed over losslessly (CI 40846298380: the
    rc56 master's handover asked for them on every attempt). `none` /
    incomplete = not known (false). -/
def oldMasterCanHandOver (reply : Option String) : Bool :=
  match reply with
  | none => false
  | some out =>
    let lines := (out.splitOn "\n").map fun l => (l.replace "\r" "").trim
    lines.contains "END" && lines.any (·.startsWith "STAT reconstruction_boot_id ")
      && lines.any (·.startsWith "STAT proxy_write_failed ")
      && lines.any (·.startsWith "STAT proxy_write_in_flight ")

/-- The old master's reply is complete and has NEITHER of the two forward
    gauges this release always reports (proxy_write_in_flight,
    proxy_write_failed): a flared from an older release. A reply with only
    one of them, or without END, is not classified as older (it is a modern
    reply that is incomplete: fail closed, wait) (review of 7ae666c). -/
def oldMasterPredatesHandover (reply : Option String) : Bool :=
  match reply with
  | none => false
  | some out =>
    let lines := (out.splitOn "\n").map fun l => (l.replace "\r" "").trim
    lines.contains "END" && !lines.any (·.startsWith "STAT proxy_write_failed ")
      && !lines.any (·.startsWith "STAT proxy_write_in_flight ")

/-- The Terminating masters the FSM's one-map drain must leave to the next
    pass. `seenAlive` = the Active masters the handover step saw not
    Terminating this pass; `none` = that step had no pod observation (ledger
    or pods unreadable): then every Terminating Active master is left, fail
    closed (review of 67e27eb: an empty list let the FSM's own later read
    drain a master the handover never saw). -/
def drainDeferred (seenAlive : Option (List String)) (terminating activeMasters : List String) : List String :=
  match seenAlive with
  | some seen => terminating.filter seen.contains
  | none => terminating.filter activeMasters.contains

def allApplied (vs : List (String × Option Nat)) (v : Nat) : Bool :=
  !vs.isEmpty && vs.all fun (_, r) => match r with | some x => x >= v | none => false

/-- The successor read now is another pod, process or copy than the one the
    demote was started for. Unreadable is not a change (it does not advance
    anything either). -/
def successorChanged (e : Entry) (o : Obs) : Bool :=
  match o.successorBinding with
  | some b => !e.successorBinding.isEmpty && b != e.successorBinding
  | none => false

def toPhase (e : Entry) (p : Phase) (now : Nat) (why : String := "") : Entry :=
  { e with phase := p, phaseMs := now, reason := if why.isEmpty then e.reason else why }

/-- The pod UID of a recorded binding (`uid|boot|copy`). -/
def bindingUid (b : String) : String := (b.splitOn "|").head?.getD ""

/-- The consumed break-glass (`fencedBy`, HandoverFence.FencedBy as JSON)
    names the successor `binding`. -/
def fenceNames (fencedBy binding : String) : Bool :=
  !fencedBy.isEmpty && !binding.isEmpty &&
    match Lean.Json.parse fencedBy with
    | .ok j => match (HandoverFence.FencedBy.fromJson? j).bind (fun f => HandoverFence.parseValue? f.value) with
      | some v => v.binding == binding
      | none => false
    | .error _ => false

/-- The successor's stop is proven: its kubelet confirmed the removal of
    the very pod the demote recorded (addendum 5 §1). -/
def successorStopConfirmed (e : Entry) : Bool :=
  (!e.successorStopped.isEmpty && !e.successorBinding.isEmpty
    && bindingUid e.successorBinding == e.successorStopped)
  -- or a person's break-glass that names THIS successor's binding (it was
  -- checked against the hid when consumed; after a replacement it no
  -- longer names the new successor)
  || fenceNames e.fencedBy e.successorBinding

/-- Addendum 2 §3: the first committed replica (prepared order = map order)
    replaces a successor whose stop is proven. It holds the old master's
    history up to L and nothing after (no master since H), so promoting it
    loses no write; it has no successor pending, so its promotion advances
    the epoch as usual (not a continuation: `hid` is cleared) and the other
    committed replicas rebuild. The original successor is fenced out (a
    proxy in this map, V3). -/
def replaceSuccessor (e : Entry) (now : Nat) : Option Entry :=
  match e.prepared.find? (fun (k, _) => e.committed.contains k) with
  | some (k, b) =>
    some { toPhase e .promoting now s!"the successor {e.successor} stopped (its kubelet confirmed it): {k}, committed to the continued history, replaces it (the other committed replicas rebuild)" with
      successor := k, successorBinding := b, fencedOut := e.successor,
      successorStopped := "", v2 := none, fullSent := false, successorArmed := false,
      hid := "", prepared := [], committed := [] }
  | none => none

/-- Stay in the phase and say why (addendum 4 §1 / 5 §2): nothing is
    promoted and nothing rolled back; writes wait (W). Main logs a reason
    that starts with "HALTED" as CRITICAL once and emits an Event. -/
def halt (e : Entry) (why : String) : Entry :=
  { e with reason := s!"HALTED: {why}" }

/-- How long past its deadline a committingReplicas entry whose targeted V2 was
    never published (skipped) is kept before the deadline rules (`Obs.v2Unsent`). -/
def unsentGraceMs : Nat := 6000

/-- A demoting entry whose V1 was already sent and whose old master is not
    known to have applied it (its map version is older than V1, or unreadable):
    the old master (rc81) may still pass client writes to the successor, whose
    pre forwards to it were never counted. Not marked once the old master is
    seen on V1 or later. `abortMid` marks it only when the pre-forward gate is
    not clear, as for draining: an old master that judges a marked pre by the
    mark (rc82) needs no gate and is never marked. -/
def v1SentOldNotOnIt (e : Entry) (o : Obs) : Bool :=
  match e.v1 with
  | none => false
  | some v1 => match o.oldMapVersion with
    | some ov => ov < v1
    | none => true

/-- An abort of a handover whose old master process is still the bound one. A
    draining handover that aborts while the pre-forward gate is not clear leaves
    the successor's pre forwards unproven harmless: `preUnconfirmed` records it
    (and keeps an earlier attempt's record). -/
def abortMid (e : Entry) (o : Obs) (why : String) : Entry :=
  { toPhase e .aborted o.nowMs why with
      preUnconfirmed := e.preUnconfirmed || (e.phase == .draining && !preForwardClear o.preFwd)
        || (e.phase == .demoting && v1SentOldNotOnIt e o && !preForwardClear o.preFwd) }

/-- One step of one entry. Pure: the caller sends a map for `.send` and then
    records its version with `recordSent`. -/
def step (cfg : Config) (e : Entry) (o : Obs) : Entry × Action :=
  match e.phase with
  | .requested =>
    if !o.oldSameProcess then
      (toPhase e .aborted o.nowMs "the old master pod went away before the handover started", .finish)
    else
    let ready := o.successorEligible && o.successorR3 && o.successorBinding.isSome && o.oldBoot.isSome
                   && o.droppedToSuccessor.isSome && o.failedToSuccessor.isSome
    if ready then
      ({ toPhase e .demoting o.nowMs with
          demotedMs := o.nowMs, successorBinding := o.successorBinding.getD "",
          oldBoot := o.oldBoot, dropped0 := o.droppedToSuccessor, failed0 := o.failedToSuccessor }, .send)
    else if o.nowMs >= e.startedMs + cfg.startMs then
      -- never demoted: nothing to roll back; the old drain path takes over
      (toPhase e .aborted o.nowMs "the successor did not become eligible (or the old master's counters were unreadable) in time", .finish)
    else (e, .none)
  | .demoting | .draining =>
    let expired := o.nowMs >= e.demotedMs + cfg.handoverMs
    let restarted := match e.oldBoot, o.oldBoot with
      | some b0, some b => b0 != b
      | _, _ => false
    if !o.oldSameProcess then
      -- the old master is gone (or replaced): nothing is left to drain and
      -- nothing may be rolled back to. Its unsent forwards are lost with it.
      if o.successorEligible then
        (toPhase e .promoting o.nowMs "the old master pod went away mid-handover: the successor is promoted without the drain (NOT loss-free)", .send)
      else
        ({ toPhase e .aborted o.nowMs "the old master pod went away mid-handover and the successor is not eligible: no rollback (the failover rules apply)" with noRollback := true }, .finish)
    else if !o.successorEligible then
      (abortMid e o "the successor is no longer eligible", .send)
    else if successorChanged e o then
      (abortMid e o "the successor's pod, process or copy changed since the demote", .send)
    else if restarted then
      (toPhase e .aborted o.nowMs "the old master restarted (its counters are not comparable)", .send)
    -- progress before the bound: a step observed complete is taken even when
    -- the observation came after Th (local kind 2026-10-28: under load one
    -- tick took ~3 s, the drain was clean at the first read past 10 s, and
    -- the handover aborted into the one-map drain)
    else if e.phase == .demoting then
      match e.v1, o.oldMapVersion with
      | some v1, some ov =>
        if ov >= v1 then (toPhase e .draining o.nowMs, .none)
        else if expired then (abortMid e o s!"not drained within {cfg.handoverMs} ms ({e.phase})", .send)
        else (e, .none)
      | none, _ => (e, .send)       -- V1 not recorded as sent yet: send it
      | _, none =>
        if expired then (abortMid e o s!"not drained within {cfg.handoverMs} ms ({e.phase})", .send)
        else (e, .none)
    else
      if o.inFlightToSuccessor == some 0 && drainClean e o && preForwardClear o.preFwd then
        if cfg.continuation then
          ({ toPhase e .preparing o.nowMs with drainProven := true }, .prepare)
        else
          ({ toPhase e .promoting o.nowMs with drainProven := true }, .send)
      else if expired then (abortMid e o s!"not drained within {cfg.handoverMs} ms ({e.phase})", .send)
      else (e, .none)
  | .promoting =>
    match e.v2 with
    | none =>
      if successorChanged e o then
        (toPhase e .aborted o.nowMs "the successor's pod, process or copy changed before the promote", .send)
      else (e, .send)
    | some v2 =>
      -- after a continuation the V2 so far went to the prepared replicas
      -- only: now the successor and every other pod (same version)
      -- continuation on: done only for THE successor (the recorded binding)
      -- and, when it was armed, on the continued epoch (review of 6dfdc2f:
      -- a replacement pod reporting V2 and master is not the successor)
      let epochOk := !e.successorArmed || (!e.toEpoch.isEmpty && o.successorEpoch == some e.toEpoch)
      let sameSuccessor := !cfg.continuation || (o.successorAlive && epochOk)
      -- the continuation EXPIRED: the pending deadline passed before the
      -- successor committed, so flared dropped the record and the
      -- successor was promoted the ordinary way with a new epoch. That is
      -- not a continued history (the copies of the continued replicas are
      -- rebuilt by the normal repair): the handover itself is complete.
      -- Before the deadline, or with an unreadable epoch, a mismatch is
      -- still a real one (halted below).
      let expiredNormal := cfg.continuation && e.successorArmed && !epochOk
        && o.nowMs >= e.demotedMs + cfg.handoverMs + cfg.pendingGraceMs
        && o.successorAlive && (o.successorEpoch.any fun ep => ep != e.toEpoch)
      if !e.hid.isEmpty && !e.fullSent then (e, .send)
      else if expiredNormal && allApplied o.entryVersions v2 && o.successorOwnRole == some "master" then
        (toPhase e .done o.nowMs "the continuation expired (pending deadline passed): the successor was promoted the ordinary way; the replicas rebuild", .finish)
      else if allApplied o.entryVersions v2 && o.successorOwnRole == some "master" && sameSuccessor then
        (toPhase e .done o.nowMs, .finish)
      -- addendum 4 §2: after V2 went to the successor it may already be
      -- the master; no other replica is promoted unless its stop is
      -- confirmed by its kubelet (then a committed replica replaces it, or,
      -- with none committed, the failover rules take the partition)
      -- (history continuation only: off, the failover rules decide as before)
      else if cfg.continuation && o.nowMs >= e.phaseMs + cfg.handoverMs && !o.successorAlive then
        if successorStopConfirmed e then
          match replaceSuccessor e o.nowMs with
          | some e' => (e', .send)
          | none => ({ toPhase e .aborted o.nowMs s!"the successor {e.successor} stopped after V2 (its kubelet confirmed it) and no replica committed: the failover rules apply" with noRollback := true }, .finish)
        else
          (halt e s!"V2 went to the successor {e.successor}, which does not answer with its binding (its stop is not confirmed by its kubelet): no other replica is promoted", .none)
      -- an expired continuation is never this halt: the successor is already on
      -- the ordinary promotion's epoch and only waits to be the master with V2
      -- applied everywhere (done above as soon as both hold)
      else if cfg.continuation && o.nowMs >= e.phaseMs + cfg.handoverMs && !epochOk && !expiredNormal then
        (halt e s!"the successor {e.successor} answers with its binding but not on the continued epoch {e.toEpoch} ({o.successorEpoch.getD "unreadable"}): not done, no other replica is promoted", .none)
      else (e, .none)
  | .preparing =>
    -- Main prepares in the same tick it gets .prepare and records the
    -- result with afterPrepare; a restart in this phase prepares again
    -- (prepare is idempotent per hid)
    let expired := o.nowMs >= e.demotedMs + cfg.handoverMs
    if !o.oldSameProcess || !o.successorEligible || successorChanged e o || expired then
      -- nothing is active anywhere yet: drop the pending records, back to
      -- the old master (V1')
      ({ toPhase e .rollingBack o.nowMs "the handover could not be prepared (successor, old master or deadline)" with committed := [] }, .send)
    else (e, .prepare)
  | .committingReplicas =>
    -- a V2 that never went out (its send was SKIPPED) proves nothing about
    -- the replicas: the deadline does not roll the handover back for it
    -- until `unsentGraceMs` later; the round re-arms and re-sends meanwhile
    let expired := o.nowMs >= e.demotedMs + cfg.handoverMs
      && !(o.v2Unsent && o.nowMs < e.demotedMs + cfg.handoverMs + unsentGraceMs)
    let e := { e with committed := (e.committed ++ o.committedKeys.filter (fun k => e.prepared.any (·.1 == k))).eraseDups }
    if e.v2.isNone then (e, .sendTargeted)
    else if e.prepared.all (fun (k, _) => e.committed.contains k) then
      (toPhase e .promoting o.nowMs, .send)
    else if expired then
      if !e.committed.isEmpty then
        -- some committed: never back to the old master (addendum 2 §3)
        if o.successorAlive then
          -- the uncommitted ones rebuild later
          (toPhase e .promoting o.nowMs s!"{e.prepared.length - e.committed.length} prepared replica(s) not confirmed committed in time: they rebuild", .send)
        else if successorStopConfirmed e then
          match replaceSuccessor e o.nowMs with
          | some e' => (e', .send)
          | none => (halt e "no committed replica to replace the stopped successor", .none)
        else
          (halt e s!"{e.committed.length} replica(s) committed and the successor {e.successor} does not answer with its binding (its stop is not confirmed by its kubelet): nothing is promoted, nothing rolled back", .none)
      else if o.zeroCommitProven then
        ({ toPhase e .rollingBack o.nowMs "no prepared replica committed (proven) within the deadline" with committed := [] }, .send)
      else if o.successorAlive then
        -- unknown, but the successor (clean at H) answers with its binding:
        -- it is safe in every case (addendum 4 §1)
        (toPhase e .promoting o.nowMs "commits unknown at the deadline: the prepared successor is promoted", .send)
      else
        (halt e s!"commits unknown at the deadline and the successor {e.successor} does not answer with its binding: nothing is promoted, nothing rolled back", .none)
    else (e, .sendTargeted)
  | .rollingBack =>
    match e.vBack with
    | none =>
      -- V1' makes the old master the master again: not for a pod that was
      -- replaced under the same name (another process, possibly empty, that
      -- would accept writes the failover then loses)
      if !o.oldSameProcess then
        ({ toPhase e .aborted o.nowMs "the old master pod was replaced or went away before the rollback map: no rollback (the failover rules apply)" with noRollback := true }, .finish)
      else (e, .send)
    | some vb => if allApplied o.entryVersions vb then (toPhase e .aborted o.nowMs "rolled back to the old master", .finish) else (e, .none)
  | .aborted =>
    -- a rollback map was due (V1 was sent, the old master still the same
    -- process): wait until every pod has it
    if e.v1.isNone || e.noRollback then (e, .finish)
    else match e.vBack with
      | none => (e, .send)
      | some vb => if allApplied o.entryVersions vb then (e, .finish) else (e, .none)
  | .done => (e, .finish)

/-- `step`, without a tick boundary between "V1 applied" and the drain check.
    The step demoting → draining only says the old master reports ≥ V1; the
    drain (nothing in flight, counters unchanged) must then be read AFTER
    that observation (flared reports the in-flight count before the map
    version, so the same reply proves nothing). `fresh` reads the old master
    again — only when the step just moved demoting → draining — and the entry
    is stepped once more on that reading. Every drain check, the bound (Th)
    and the abort rules are the ones of `step`; a failed or unreadable fresh
    reading leaves the entry draining for the next tick. Returns the
    intermediate (draining) entry too, for the caller's log. -/
def stepChain {m : Type → Type} [Monad m] (cfg : Config) (e : Entry) (o : Obs) (fresh : Entry → m Obs) :
    m (Entry × Action × Option Entry) := do
  let (e1, a1) := step cfg e o
  if e.phase == .demoting && e1.phase == .draining && a1 == .none then
    let o2 ← fresh e1
    let (e2, a2) := step cfg e1 o2
    return (e2, a2, some e1)
  else
    return (e1, a1, none)

/-- The interval (ms) at which a draining entry's drain evidence is read
    again while it is not proven (the handover fast loop's cadence). -/
def drainRereadMs : Nat := 100

/-- What the drain proof still lacks on this reading (empty = nothing: the
    same conditions as `step`'s drain check, which is what decides). The
    numbers are the old master's `proxy_write_in_flight[successor]`, the
    map version it applies (V1 recorded) and its dropped / failed counters
    against the baseline taken at the demote. -/
def drainPending (e : Entry) (o : Obs) : String :=
  let num := fun (x : Option Nat) => match x with | some n => toString n | none => "unreadable"
  let parts : List String :=
    (match o.inFlightToSuccessor with
      | some 0 => []
      | x => [s!"proxy_write_in_flight[{e.successor}]={num x}"]) ++
    (match e.dropped0, o.droppedToSuccessor with
      | some d0, some d => if d <= d0 then [] else [s!"proxy_write_dropped grew {d0} -> {d}"]
      | _, _ => ["proxy_write_dropped unreadable"]) ++
    (match e.failed0, o.failedToSuccessor with
      | some f0, some f => if f <= f0 then [] else [s!"proxy_write_failed grew {f0} -> {f}"]
      | _, _ => ["proxy_write_failed unreadable"]) ++
    (match e.oldBoot, o.oldBoot with
      | some b0, some b => if b0 == b then [] else [s!"boot id {b0} -> {b}"]
      | _, _ => ["boot id unreadable"]) ++
    (let w := preForwardPending o.preFwd
     if w.isEmpty then [] else [w])
  if parts.isEmpty then "" else
    s!"{String.intercalate ", " parts}; map version applied {num o.oldMapVersion} (V1 {num e.v1})"

/-- The backlog of forwards to the successor (the old master's
    `proxy_write_in_flight[successor]`) below which V1 may start. The window's
    own drain waits for whatever is queued at V1; the backlog of a successor
    that was just recreated and is catching up drained at ~7500/s in the
    observed run, so 1000 forwards cost the window ~130 ms at most and a
    steady-state queue of a loaded master stays below it. -/
def preDrainThreshold : Nat := 1000

/-- The bound (ms) of the wait for that backlog before V1. -/
def preDrainBoundMs : Nat := 30000

/-- How long (ms) the backlog may go without a new lowest reading, while the
    successor's own cursor is flat as well, before the wait is given up (the
    cursor advancing is progress too: a successor just recreated has a flat
    backlog while it catches up, tmpfs-b S3 of full matrix 49465237416). A backlog that is draining sets new lows all the time
    (the observed fall of a recreated successor: 11709 -> 2519 -> small); one
    that does not (forwards hanging on a successor that is cut off from the old
    master, E2E 49421327888 node-ops-switch-rollbackloss: 30 s waited with the
    cut held, V1 34 s after the delete instead of at once) is not going to
    fall by waiting, and the window's own drain and Th decide as without a
    pre-drain. -/
def preDrainStallMs : Nat := 3000

/-- What the pre-V1 drain decides on one reading. -/
inductive PreDrain where
  | proceed  -- the backlog is small (or unreadable: the window's drain decides): start V1
  | wait     -- above the threshold, falling, the bound has not passed: the old master keeps serving, read again
  | bound    -- still above it at the bound: go on as without a pre-drain (V1 + the window's drain, Th unchanged)
  | stalled  -- above it and not falling for `preDrainStallMs`: go on as without a pre-drain
  deriving BEq, Repr

/-- The lowest reading so far and when (ms) it was taken. -/
abbrev PreDrainBest := Nat × Nat

/-- The highest reading of the successor's applied cursor
    (`rocksdb_repl_last_lsn`) so far and when (ms) it was first seen. -/
abbrev PreDrainCursor := Option Nat × Nat

/-- The pre-drain's decision. A precondition for starting V1 later only: it
    changes neither the drain proof, Th nor the promotion gates. `best` is the
    lowest reading so far (`preDrainNote` keeps it). -/
def preDrain (inFlight : Option Nat) (waitedMs : Nat) (stalledMs : Nat := 0) : PreDrain :=
  match inFlight with
  | none => .proceed
  | some n =>
    if n <= preDrainThreshold then .proceed
    else if waitedMs >= preDrainBoundMs then .bound
    else if stalledMs >= preDrainStallMs then .stalled
    else .wait

/-- Take a reading into the lowest-so-far record: a reading below the lowest
    is progress and restarts the stall clock; any other keeps it. -/
def preDrainNote (best : PreDrainBest) (reading : Option Nat) (nowMs : Nat) : PreDrainBest :=
  match reading with
  | some n => if n < best.1 then (n, nowMs) else best
  | none => best

/-- Take a cursor reading: a reading above the highest is progress (and the
    first readable one is the baseline); unreadable or not higher keeps it. -/
def preDrainNoteCursor (best : PreDrainCursor) (reading : Option Nat) (nowMs : Nat) : PreDrainCursor :=
  match reading, best.1 with
  | some n, some b => if n > b then (some n, nowMs) else best
  | some n, none => (some n, nowMs)
  | none, _ => best

/-- How long (ms) neither signal moved: the backlog set no new low and the
    successor's cursor did not advance. -/
def preDrainStalledFor (best : PreDrainBest) (cur : PreDrainCursor) (nowMs : Nat) : Nat :=
  nowMs - max best.2 cur.2

/-- Read the backlog again every `drainRereadMs` while the decision is `wait`
    (`more` ends the reads for this tick, its own budget; the count is capped
    by the bound / interval). Returns the decision, the last reading, the
    number of fresh readings taken, the lowest-so-far record and the highest
    successor cursor record (`freshCursor`, read with each backlog reading); a caller that
    took any must decide again on a fresh pass (everything else it read before
    the wait is stale). -/
def preDrainReads {m : Type → Type} [Monad m] (first : Option Nat) (startMs : Nat) (best0 : PreDrainBest)
    (firstCursor : Option Nat) (cursor0 : PreDrainCursor)
    (now : m Nat) (fresh : m (Option Nat)) (freshCursor : m (Option Nat)) (pause : m Unit) (more : m Bool) :
    m (PreDrain × Option Nat × Nat × PreDrainBest × PreDrainCursor) := do
  let mut cur := first
  let mut reads := 0
  let mut fuel := preDrainBoundMs / drainRereadMs + 1
  let mut best := preDrainNote best0 first (← now)
  let mut curs := preDrainNoteCursor cursor0 firstCursor (← now)
  let mut d := preDrain cur ((← now) - startMs) (preDrainStalledFor best curs (← now))
  while d == .wait && fuel > 0 do
    fuel := fuel - 1
    if !(← more) then break
    pause
    cur ← fresh
    let c ← freshCursor
    reads := reads + 1
    best := preDrainNote best cur (← now)
    curs := preDrainNoteCursor curs c (← now)
    d := preDrain cur ((← now) - startMs) (preDrainStalledFor best curs (← now))
  return (d, cur, reads, best, curs)

/-- `stepChain`, and while the entry stays draining with nothing to send (the
    drain not proven on the reading) the old master is read again after
    `pause` (a short interval) instead of waiting for the next tick: each
    re-read is `fresh` and one `step` — the same reads, the same conditions,
    the same bound (Th: `step` aborts past it) and no state change of its own.
    `more` lets the caller end the re-reads (its own time budget; the next
    tick resumes them); the count is also capped by Th / `drainRereadMs`. -/
def stepRereads {m : Type → Type} [Monad m] (cfg : Config) (e : Entry) (o : Obs)
    (fresh : Entry → m Obs) (pause : m Unit) (more : m Bool) :
    m (Entry × Action × Option Entry) := do
  let (e1, a1, mid) ← stepChain cfg e o fresh
  let mut cur := e1
  let mut act := a1
  let mut fuel := cfg.handoverMs / drainRereadMs + 1
  while cur.phase == .draining && act == .none && fuel > 0 do
    fuel := fuel - 1
    if !(← more) then break
    pause
    let o2 ← fresh cur
    let (e2, a2) := step cfg cur o2
    cur := e2
    act := a2
  return (cur, act, mid)

/-- The digest of a payload map: who is master / slave / proxy of which
    partition (the members' keys, roles and partitions, in key order). It is what
    a V2 means, and does not move with fields that change without a new version. -/
def payloadDigest (s : FlareClusterState) : String :=
  let rows := (s.nodeMap.map fun (k, n) => s!"{k}|{repr n.role}|{n.partition}").toArray.qsort (· < ·) |>.toList
  let h := Crypto.sha256 (String.intercalate "\n" rows).toUTF8
  (Crypto.toHex h).take 32

/-- The V2 intent an entry carries (the version, the payload digest, the
    participants), when it holds a V2. -/
def Entry.intent (e : Entry) : Option WindowApi.Intent :=
  e.v2.map fun v => { version := v, digest := e.v2Digest, participants := e.v2Parts }

/-- The entry's V2 was committed for this payload and these participants: the
    intent the ledger names with it. -/
def withIntent (e : Entry) (digest : String) (parts : List String) : Entry :=
  { e with v2Digest := digest, v2Parts := parts }

/-- Record the version a `.send` was published with. A new V2 version carries no
    intent until the commit that made it names one (`withIntent`). -/
def recordSent (e : Entry) (version : Nat) : Entry :=
  match e.phase with
  | .demoting | .draining => if e.v1.isNone then { e with v1 := some version } else e
  | .promoting =>
    if e.v2.isNone then { e with v2 := some version, v2Digest := "", v2Parts := [] }
    else if !e.hid.isEmpty && !e.fullSent then { e with fullSent := true }
    else e
  | .committingReplicas => if e.v2.isNone then { e with v2 := some version, v2Digest := "", v2Parts := [] } else e
  | .rollingBack => if e.vBack.isNone then { e with vBack := some version } else e
  | .aborted => if e.v1.isSome && e.vBack.isNone && !e.noRollback then { e with vBack := some version } else e
  | _ => e

/-- The promoting full send of a continuation was armed on the successor for
    `armedV` and marked sent (`recordSent`), but that version was never
    broadcast (`sent` = the versions broadcast): the publish was SKIPPED
    because the live map moved on (a registration), or HELD. The successor
    commits only on exactly `armedV`, which now never comes, so the send is
    reopened: `fullSent` false and the arm forgotten, and the next step sends
    again, arming the successor for the version actually published (flared
    replaces an uncommitted arm). A version that was broadcast stays sent
    (delivery is retried as before). -/
def reopenUnsentFullSend (e : Entry) (armedV : Nat) (sent : List Nat) : Entry :=
  if e.phase == .promoting && !e.hid.isEmpty && e.fullSent && !sent.contains armedV then
    { e with fullSent := false, successorArmed := false }
  else e

/-- How many times one round re-arms and re-sends a promoting full send whose
    armed version was skipped, before it falls back to the reopen (the next
    round arms it again). -/
def armRetryMax : Nat := 3

/-- The reopened promoting full send of a continuation (`reopenUnsentFullSend`)
    is retried within the same round: the entry holds the promotion (V2
    recorded), has not sent its full map, and its successor is not armed. At
    most `armRetryMax` tries. -/
def armRetryDue (e : Entry) (tries : Nat) : Bool :=
  tries < armRetryMax && e.phase == .promoting && !e.hid.isEmpty && e.v2.isSome
    && !e.fullSent && !e.successorArmed

/-- Whether the same round still tries the reopened send again: the FIRST try
    always (the pass's bound must not turn one skipped version into a whole
    round of delay: 48543787294 test 6 reached the bound just before the
    retry, 0 tries, and the next round cost ~2.7 s of master-less window); the
    later ones only while the pass's bound allows. Each try is itself bounded
    (one arm, one publish through the usual fences). -/
def armRetryInBound (tries nowMs boundMs : Nat) : Bool :=
  tries < armRetryMax && (tries == 0 || nowMs < boundMs)

/-- The version a retry commits, armed for `armedFor + 1` while the live map
    was at `armedFor`: it is committed only when the live map is still there
    (a registration between the arm and the commit bumps it, and the arm then
    names a version that will not go out: no commit, the next try arms again).
    The commit is always exactly the version the successor was armed for. -/
def armRetryCommit (armedFor live : Nat) : Option Nat :=
  if live == armedFor then some (armedFor + 1) else none

/-- Record the prepare (Main): the successor's S / E' / master_id and the
    prepared replicas with their binding. The successor's own prepare makes
    the continuation: with no other replica prepared (a 2-copy partition)
    `prepared` is empty and the entry still goes to `committingReplicas`
    with its handover id, V2 is committed, nothing is sent to a replica and
    the promoting step arms the successor, which commits the continued
    history (an external standby follows it). An empty `hid` = the successor
    itself could not be prepared: no continuation, promote as before (the
    pending successor record is dropped by Main). -/
def afterPrepare (e : Entry) (now : Nat) (hid : String) (seq : Nat) (toEpoch masterId : String)
    (prepared : List (String × String)) : Entry :=
  let e := { e with hid, contSeq := some seq, toEpoch, contMasterId := masterId, prepared, committed := [] }
  if hid.isEmpty then { toPhase e .promoting now "the successor could not be prepared: no continuation, the replicas rebuild" with hid := "" }
  else toPhase e .committingReplicas now

/-- The targeted V2 send to the prepared replicas was SKIPPED (not published):
    the entry is in committingReplicas with V2 recorded and a handover id, and
    the round has retries left (`armRetryMax`). Each try arms the replicas for
    live + 1 and commits it as `armRetryCommit` does. -/
def targetedRetryDue (e : Entry) (tries : Nat) : Bool :=
  tries < armRetryMax && e.phase == .committingReplicas && !e.hid.isEmpty && e.v2.isSome
    && e.prepared.any fun (k, _) => !e.committed.contains k

/-- The map an entry's phase asks for, applied to `s`. Requested / aborted
    without V1 change nothing. -/
def apply (s : FlareClusterState) (e : Entry) : FlareClusterState :=
  match s.lookupNode e.oldMaster, s.lookupNode e.successor with
  | some old, some succ =>
    match e.phase with
    | .demoting | .draining | .preparing =>
      -- the partition keeps the old master as its master/down placeholder:
      -- flared preserves the partition with no master, writes wait (W)
      s.addNode e.oldMaster { old with role := FlareRole.Master, state := FlareState.Down,
                                       partition := Int.ofNat e.partition }
    | .promoting | .done | .committingReplicas =>
      let s := s.addNode e.oldMaster { old with role := FlareRole.Proxy, state := FlareState.Active,
                                                partition := -1, formerSlaveOf := -1 }
      -- V3: the replaced successor is never Master again in this handover
      let s := match (if e.fencedOut.isEmpty then none else s.lookupNode e.fencedOut) with
        | some f => s.addNode e.fencedOut { f with role := FlareRole.Proxy, state := FlareState.Active,
                                                   partition := -1, formerSlaveOf := -1 }
        | none => s
      let s := s.addNode e.successor { succ with role := FlareRole.Master, state := FlareState.Active,
                                                 partition := Int.ofNat e.partition, balance := 100 }
      let slaves := match s.partitionMap.find? (fun (i, _) => i == e.partition) with
        | some (_, p) => p.slaves.filter (fun k => k != e.successor && k != e.fencedOut)
        | none => []
      s.setPartition e.partition { master := some e.successor, slaves := slaves }
    | .rollingBack =>
      s.addNode e.oldMaster { old with role := FlareRole.Master, state := FlareState.Active,
                                       partition := Int.ofNat e.partition }
    | .aborted =>
      if e.v1.isSome && !e.noRollback then
        s.addNode e.oldMaster { old with role := FlareRole.Master, state := FlareState.Active,
                                         partition := Int.ofNat e.partition }
      else s
    | .requested => s
  | _, _ => s

/-- The version a V2 commit takes its +1 from, for the check of a decision made
    before V1: the LIVE map's own version. Never `(apply live e).nodeMapVersion`:
    `apply` sets nodes with `addNode`, which bumps the version once per node, so
    the applied state of a promotion is two ahead of the live map and the check
    read "the map version moved" in a window where nothing had moved (E2E
    49236305457: decided for v…306, "V2 would be v…308", the 1.8 s of ordinary
    gates ran inside the window). The commit itself merges onto the live map and
    advances it by one. -/
def commitBaseVersion (live : FlareClusterState) : Nat := live.nodeMapVersion

/-- A handover still `requested` (no map sent) whose old master's pod is gone
    or replaced: nothing is left to hand over and nothing to undo, so the
    entry is dropped before this pass's failover. Kept, it held its successor
    out of the failover (`blockedKeys`), and the failover then seated another
    copy — one the spread would have put behind it (48417530156,
    node-ops-placement-spread 6: the successor on a free node was held, the
    copy beside the other partition's master was seated). -/
def requestedOldGone (e : Entry) (oldSameProcess : Bool) : Bool :=
  e.phase == .requested && !oldSameProcess

/-- Keys the masterless refill / failover must not promote while a handover
    runs: the successor waits for the drain, then the handover promotes it. -/
def blockedKeys (l : Ledger) : List String :=
  (l.entries.filter fun e => e.phase == .requested || e.phase.oldIsDown).map (·.successor)

/-- Addendum 4 §2 / 5: while a continuation commits or a V2 is out, the
    partition's copies are not promoted by the failover or the refill —
    only the handover promotes (its successor, or a committed replica after
    the successor's kubelet-confirmed stop). `slavesOf` = the partition's
    slaves in the live map. -/
def frozenKeys (l : Ledger) (slavesOf : Nat → List String) : List String :=
  -- a replacement (fencedOut) is frozen before its V3 too: the failover
  -- must not pick another copy meanwhile (42150306213 tried one)
  (l.entries.filter fun e => e.phase == .committingReplicas
      || (e.phase == .promoting && (e.v2.isSome || !e.fencedOut.isEmpty))).foldl
    -- the old master too: it was demoted by V1 and V2 is committed (or a replacement is pending), so
    -- the refill's ex-master tier (lastMasterOf) must not crown it back over the continued history
    -- (review of acb7dca3: with the slaves held, that tier was the next candidate)
    (fun acc e => acc ++ (e.successor :: e.oldMaster :: (if e.fencedOut.isEmpty then [] else [e.fencedOut])) ++ slavesOf e.partition) []
    |>.eraseDups

/-- The rollback map V1' was published (vBack recorded) and its window's close
    line is not logged yet. Derived from the ledger entry alone: the open
    state survives a leader loss, an API failure or a restart (reconstructed
    from vBack + the persisted flag, no process-local list). Whether every pod
    confirmed V1' is the caller's check (the `.finish` action, or the publish). -/
def rbCloseDue (e : Entry) : Bool :=
  (e.phase == .rollingBack || e.phase == .aborted) && e.vBack.isSome && !e.rbWindowClosed

/-- The close line of the entry's rollback window is (about to be) logged:
    record it so it is not logged again. -/
def markRbClosed (e : Entry) : Entry := { e with rbWindowClosed := true }

/-- An aborted handover that rolled back (or never sent a map) and may be
    tried again for the same old master pod. -/
def retryable (cfg : Config) (e : Entry) : Bool :=
  e.phase == .aborted && !e.noRollback && e.attempt < cfg.maxAttempts
    && (e.v1.isNone || e.vBack.isSome)

/-- A retry that is due finds no successor the handover accepts: the attempt
    is used up as aborted without sending a map (3dcfc5c S9: the cut kept
    the replica's history unvalidated, no attempt 3 was opened, and the
    retryable entry held the drain with no end). After the last attempt the
    one-map drain takes the master, as after any exhausted handover. -/
def noSuccessorAttempt (e : Entry) (now : Nat) : Entry :=
  { e with attempt := e.attempt + 1, phase := .aborted, v1 := none, v2 := none, vBack := none,
           drainProven := false, successorBinding := "", startedMs := now, phaseMs := now,
           reason := s!"attempt {e.attempt + 1}: no replica the handover accepts (eligible, complete binding) when the retry was due" }

/-- The pod `(key, uid)` is KNOWN to be the incarnation the handover opened on:
    the entry's `oldUid` is recorded (non-empty), and name and UID both match.
    An entry without an old UID (a legacy / damaged ledger: `Entry.fromJson?`
    defaults it to "") can never tell a replacement (same name, new UID, not
    terminating) from the original: it is NOT the same incarnation — fail
    closed, no rollback map V1' and no "still the old master" decision by name
    alone. -/
def Entry.isOldPod (e : Entry) (key uid : String) : Bool :=
  !e.oldUid.isEmpty && !uid.isEmpty && e.oldMaster == key && e.oldUid == uid

/-- An entry without an old UID, whose old master the taking-over leader can
    PROVE is the same process: the pod of the old master's name (`podUid`)
    answers with the flared boot id the demote recorded (`oldBoot`; time, pid
    and a random part: a replacement is another process and reads another
    one). The proof is the process's own identity, not the name: the entry
    then records that pod's UID and every later comparison (`isOldPod`) is the
    ordinary one. No recorded boot, an unreadable pod or another boot id: the
    entry stays as it is (not the same incarnation). -/
def Entry.adoptOldUid (e : Entry) (podUid : String) (bootNow : Option Nat) : Option Entry :=
  match e.oldBoot, bootNow with
  | some b0, some b => if e.oldUid.isEmpty && !podUid.isEmpty && b0 == b then some { e with oldUid := podUid } else none
  | _, _ => none

/-- Some pod of `pods` (key, uid) is the old master's known incarnation. -/
def Entry.oldPodListed (e : Entry) (pods : List (String × String)) : Bool :=
  pods.any fun (k, u) => e.isOldPod k u

/-- The retry of the aborted entry `prev` of partition's old master pod
    (`k`, `uid`) is due: it is retryable, is for this same pod, and the retry
    delay has passed, and the rollback window of the aborted attempt is closed
    (or was never opened): the attempt's entry is replaced by the retry's, so a
    window still open in the ledger (`rbCloseDue`) must be closed by the step
    first. Otherwise the replacement loses the window's close line for good
    (E2E 47955967062: the retry, due 5 s after the abort, replaced the entry
    before the resuming pass could close the interrupted rollback's window). -/
def retryDue (cfg : Config) (prev : Option Entry) (k uid : String) (now : Nat) : Bool :=
  match prev with
  | some e => retryable cfg e && !rbCloseDue e && e.isOldPod k uid
                && now >= e.phaseMs + cfg.retryDelayMs
  | none => false

/-- An aborted entry whose pre-forward gate was never confirmed: while the old
    master's process lives it may still apply a pre forward of the successor as a
    replica's copy, so NO promotion path may take the master (not the one-map
    drain after the attempts are used up, not another leader, not a Terminating
    pod: its preStop keeps the old process alive). The entry is dropped only when
    the old master's pod is gone (`hoDropCheck`: the process is retired) or a
    person removes it. -/
def preBlocked (e : Entry) : Bool :=
  e.phase == .aborted && e.preUnconfirmed

/-- A planned (not Terminating) handover that gave up: its entry is kept in the
    tick's ledger (so its old master stays held and rolling stays busy) only
    when it is a pre-gate hold; otherwise it is not kept (no marker). -/
def keptAfterGaveUp (e : Entry) : Bool := preBlocked e

/-- An aborted, still `retryable` entry nobody will retry. The start step
    retries only for a Terminating old master or a planned handover
    (`plannedHandoverRef`), and a cordon move retries its own (`moveOwned`).
    The planned list lives in the process: after a restart or a leader change
    an aborted rolling handover is in neither, and its entry kept the ledger
    non-empty — rolling then waits for ever (`busyNow`) and never plans the
    handover again; the entry also held its old master out of the drain
    (`drainHeldKeys`). It is closed once the retry delay has passed and its
    rollback window is closed (`rbCloseDue`); the old master stays the master,
    and whoever wants the switch asks again (a new attempt). -/
def orphanedRetry (cfg : Config) (e : Entry) (terminating planned moveOwned : Bool) (now : Nat) : Bool :=
  retryable cfg e && !rbCloseDue e && !terminating && !planned && !moveOwned
    && !preBlocked e && now >= e.phaseMs + cfg.retryDelayMs

/-- What the start step does for the Active master `k` (pod `uid`) of
    partition `pIdx`, given the partition's previous entry `prev` and the
    successor `succ?` the IO picked (only asked for when `prev` is none or
    the retry is due): a new entry (attempt 1, or the previous attempt + 1
    in `.requested`), the used-up attempt of a retry that found no successor
    (`noSuccessorAttempt`), or `none` (nothing to do). -/
def retryDecision (cfg : Config) (prev : Option Entry) (k uid : String) (now pIdx : Nat)
    (succ? : Option String) : Option Entry :=
  let retry := retryDue cfg prev k uid now
  if prev.isNone || retry then
    match succ? with
    | some succ =>
      some { partition := pIdx, oldMaster := k, successor := succ, oldUid := uid,
             attempt := (prev.map (·.attempt + 1)).getD 1, startedMs := now, phaseMs := now,
             preUnconfirmed := prev.any (·.preUnconfirmed) }
    | none => if retry then prev.map (noSuccessorAttempt · now) else none
  else none

/-- A rollback map (V1') is due: V1 was sent (the old master is the
    master/down placeholder), no V2 and no V1' went out, and the entry still
    wants the old master back (`rollingBack`, or `aborted` without
    `noRollback`). -/
def rollbackDue (e : Entry) : Bool :=
  e.v1.isSome && e.vBack.isNone && !e.noRollback && (e.phase == .rollingBack || e.phase == .aborted)

/-- What may be done with a due rollback map. -/
inductive RollbackGuard where
  /-- the old master's pod is the one the handover started with and is not
      terminating: V1' goes (the existing behaviour) -/
  | send
  /-- the old master's pod is terminating (deletionTimestamp: its preStop
      answers for at most drainSeconds, then it exits; what it acknowledges
      meanwhile and has not replicated is lost): NEVER V1'; the partition is
      handed over again to a live, caught-up candidate -/
  | reHandover
  /-- the old master's pod is gone or replaced (not listed under the entry's
      UID): no V1'; nothing is sent this tick, the step's own rule (no
      rollback to another process, the failover rules) applies next tick -/
  | hold
  deriving Repr, BEq

/-- The decision of every path that can send V1' (the leader's in-window
    rollback after a fence / seal / re-arm failure, the refused promotion,
    the legacy ordered handover's abort): `listed` = a pod with the old
    master's name AND the entry's UID exists, `terminating` = that pod has a
    deletionTimestamp. A fail-closed decision: only a listed, live pod gets
    V1'. -/
def rollbackGuard (e : Entry) (listed terminating : Bool) : RollbackGuard :=
  if !rollbackDue e then .send
  else if !listed then .hold
  else if terminating then .reHandover
  else .send

/-- The legacy (non-window) ordered handover, rolled back to a terminating
    old master: no V1'; the handover starts again from `requested` with the
    next attempt and the candidate `succ` (V1 stays: the old master is
    already the down placeholder and the demote is re-sent idempotently). Any
    record the aborted attempt prepared is dropped (the caller discards the
    nodes' pending records). -/
def restartAfterDemote (e : Entry) (succ : String) (now : Nat) : Entry :=
  { e with attempt := e.attempt + 1, successor := succ, phase := .requested, phaseMs := now, startedMs := now,
           demotedMs := 0, vBack := none, v2 := none, drainProven := false, successorBinding := "",
           oldBoot := none, dropped0 := none, failed0 := none, hid := "", contSeq := none, toEpoch := "",
           contMasterId := "", prepared := [], committed := [], fullSent := false, successorArmed := false,
           fencedOut := "", successorStopped := "", rbWindowClosed := false,
           reason := s!"attempt {e.attempt + 1}: the old master is terminating, so no rollback map: handed over again to {succ} (after: {e.reason})" }

/-- The legacy rollback to a terminating old master found no candidate (or
    the attempts are used up): no V1', the entry ends without a rollback
    (the failover rules seat a master once the pod is gone). -/
def abandonRollback (e : Entry) (now : Nat) (why : String) : Entry :=
  { toPhase e .aborted now why with noRollback := true }

/-- An aborted attempt whose V1 went out and whose rollback V1' has not: the
    old master is the Master/Down placeholder and the entry is still to be
    driven by the handover (V1' while the pod lives, else a new ordered
    handover, `rollbackGuard`), attempts left. Not `retryable` (that needs
    the rollback done), but the same orchestration: between the abort and the
    next pass's re-handover the one-map drain must not take the placeholder
    (E2E 49266930311 S9: the drain line after attempts 1 and 2). -/
def reHandoverPending (cfg : Config) (e : Entry) : Bool :=
  rollbackDue e && e.attempt < cfg.maxAttempts

/-- The aborted entry still holds its old master from the one-map drain. -/
def drainRetained (cfg : Config) (e : Entry) : Bool :=
  retryable cfg e || reHandoverPending cfg e || preBlocked e

/-- Old masters the one-map drain must leave alone: their handover is in
    progress (requested … promoting), or aborted and still to be retried.
    Once the attempts are used up the drain gets the master back (the old
    behaviour, logged as not loss-free). -/
def drainHeldKeys (l : Ledger) (cfg : Config := {}) : List String :=
  (l.entries.filter fun e => e.phase == .requested || e.phase.oldIsDown || e.phase == .promoting
      || drainRetained cfg e).map (·.oldMaster)

/-- A handover still `requested` that has sent no map (`v1` unset) and whose old master is no longer the
    Active master of its partition in the map `isMaster` reads (re-registered as
    a slave, drained to a proxy, removed): nothing is left to hand over, so the
    failover decides. The pod list the handover started from can be older than
    the map: a replaced pod can register again during the same pass
    (51726108162, node-ops-placement-spread 4: the old pod was still read
    Terminating, the map already named it a slave, and the successor held on a
    free node let the failover seat the copy beside the other master).

    `requested` alone does not mean that no map was sent: `restartAfterDemote`
    (the old master terminating, so no V1') goes back to `requested` with V1
    out and keeps `v1`; there the map names the old master master/down because
    this handover demoted it (E2E 52367042204 S8 / S9 / S10: the entry was
    dropped and the one-map drain took the master). `v1` is the record, kept in
    the ledger across leaders. `attempt` is not: a retry after V1' is a new
    entry with `v1` unset, its old master the Active master again, so the rule
    above applies to it too. -/
def requestedOldNotMaster (e : Entry) (isMaster : String → Nat → Bool) : Bool :=
  e.phase == .requested && e.v1.isNone && !isMaster e.oldMaster e.partition

/-- `isMaster` read from a map: the key is the Active master of the partition. -/
def activeMasterIn (s : FlareClusterState) (key : String) (partition : Nat) : Bool :=
  (s.lookupNode key).any fun n =>
    n.role == FlareRole.Master && n.state == FlareState.Active && n.partition == Int.ofNat partition

/-- The successors `blockedKeys` holds only for a handover that
    `requestedOldNotMaster` makes moot: the failover may take them this pass.
    A key another entry still holds (blocked, drain-held) stays held. -/
def staleRequestedSuccessors (l : Ledger) (cfg : Config) (isMaster : String → Nat → Bool)
    : List String :=
  let (stale, live) := l.entries.partition fun e => requestedOldNotMaster e isMaster
  let stillHeld := blockedKeys { l with entries := live } ++ drainHeldKeys l cfg
  ((stale.map (·.successor)).filter (!stillHeld.contains ·)).eraseDups

/-- Old masters a running handover owns: the plain drain path leaves them. -/
def ownedMasters (l : Ledger) : List String :=
  (l.entries.filter fun e => e.phase != .done && !(e.phase == .aborted && e.v1.isNone)).map (·.oldMaster)

def find? (l : Ledger) (partition : Nat) : Option Entry :=
  l.entries.find? (·.partition == partition)

def upsert (l : Ledger) (e : Entry) : Ledger :=
  { entries := e :: l.entries.filter (·.partition != e.partition) }

def remove (l : Ledger) (partition : Nat) : Ledger :=
  { entries := l.entries.filter (·.partition != partition) }

/-- An ordered handover from pod `uid` at `key` is still running (not done,
    not aborted): the node guard refuses its delete although the map may
    already show it as a proxy. An entry without an old UID (an older or a
    damaged ledger: `Entry.fromJson?` defaults it to "") or a request
    without one matches every pod at `key` — fail closed (review of
    3dcfc5c); only a KNOWN different UID (a recreated pod) is not held. -/
def Ledger.unfinishedFor (l : Ledger) (key uid : String) : Bool :=
  l.entries.any fun e =>
    e.oldMaster == key && (e.oldUid.isEmpty || uid.isEmpty || e.oldUid == uid)
      && e.phase != .done && e.phase != .aborted

-- ═══════════════════════════════════════════════════════════════════════
-- Persistence (FlareCluster status.handovers)
-- ═══════════════════════════════════════════════════════════════════════

open Lean in
private def optNat (k : String) (v : Option Nat) : List (String × Json) :=
  match v with | some n => [(k, Json.num n)] | none => []

open Lean in
def Entry.toJson (e : Entry) : Json :=
  Json.mkObj <|
    ([("partition", Json.num e.partition), ("oldMaster", Json.str e.oldMaster),
      ("successor", Json.str e.successor), ("phase", Json.str e.phase.toString),
      ("oldUid", Json.str e.oldUid), ("noRollback", Json.bool e.noRollback),
      ("drainProven", Json.bool e.drainProven), ("attempt", Json.num e.attempt),
      ("startedMs", Json.num e.startedMs), ("demotedMs", Json.num e.demotedMs),
      ("phaseMs", Json.num e.phaseMs), ("successorBinding", Json.str e.successorBinding),
      ("reason", Json.str e.reason)] : List (String × Json))
    ++ optNat "v1" e.v1 ++ optNat "v2" e.v2 ++ optNat "vBack" e.vBack
    ++ (if e.v2.isSome && !e.v2Digest.isEmpty then
        [("v2Digest", Json.str e.v2Digest), ("v2Parts", Json.arr (e.v2Parts.map Json.str).toArray)] else [])
    ++ optNat "oldBoot" e.oldBoot ++ optNat "dropped0" e.dropped0 ++ optNat "failed0" e.failed0
    ++ (if e.hid.isEmpty then [] else
        [("hid", Json.str e.hid),
         ("prepared", Json.arr (e.prepared.map fun (k, b) => Json.mkObj [("key", Json.str k), ("binding", Json.str b)]).toArray),
         ("committed", Json.arr (e.committed.map Json.str).toArray),
         ("fullSent", Json.bool e.fullSent)] ++ optNat "contSeq" e.contSeq)
    -- the continuation (E' and the master id of the history the committed replicas
    -- hold) outlives `hid`: a replacement (`replaceSuccessor`) clears `hid` but the
    -- promoted committed replica is still judged against exactly this history, by a
    -- new leader as by this one
    ++ (if e.toEpoch.isEmpty then [] else [("toEpoch", Json.str e.toEpoch)])
    ++ (if e.contMasterId.isEmpty then [] else [("contMasterId", Json.str e.contMasterId)])
    ++ [("leaderEpoch", Json.num e.leaderEpoch)]
    ++ (if e.successorStopped.isEmpty then [] else [("successorStopped", Json.str e.successorStopped)])
    ++ (if e.fencedOut.isEmpty then [] else [("fencedOut", Json.str e.fencedOut)])
    ++ (if e.fencedBy.isEmpty then [] else [("fencedBy", Json.str e.fencedBy)])
    ++ (if e.successorArmed then [("successorArmed", Json.bool true)] else [])
    ++ (if e.rbWindowClosed then [("rbWindowClosed", Json.bool true)] else [])
    ++ (if e.preUnconfirmed then [("preUnconfirmed", Json.bool true)] else [])
    ++ (if e.gen == 0 then [] else [("gen", Json.num e.gen)])
    ++ optNat "winDropped0" e.winDropped0 ++ optNat "winFailed0" e.winFailed0 ++ optNat "winL" e.winL
    ++ (if e.winDiscarded then [("winDiscarded", Json.bool true)] else [])
    ++ (if e.winOld.isEmpty then [] else [("winOld", Json.str e.winOld)])
    ++ (if e.winArm == 0 then [] else [("winArm", Json.num e.winArm)])

open Lean in
def Entry.fromJson? (j : Json) : Option Entry := do
  let partition ← (j.getObjValAs? Nat "partition").toOption
  let oldMaster ← (j.getObjValAs? String "oldMaster").toOption
  let successor ← (j.getObjValAs? String "successor").toOption
  let phase ← (j.getObjValAs? String "phase").toOption >>= Phase.fromString?
  let o := fun (k : String) => (j.getObjValAs? Nat k).toOption
  pure { partition, oldMaster, successor, phase,
         oldUid := (j.getObjValAs? String "oldUid").toOption.getD "",
         noRollback := (j.getObjValAs? Bool "noRollback").toOption.getD false,
         drainProven := (j.getObjValAs? Bool "drainProven").toOption.getD false,
         attempt := (o "attempt").getD 1,
         v1 := o "v1", v2 := o "v2", vBack := o "vBack",
         oldBoot := o "oldBoot", dropped0 := o "dropped0", failed0 := o "failed0",
         startedMs := (o "startedMs").getD 0, demotedMs := (o "demotedMs").getD 0,
         phaseMs := (o "phaseMs").getD 0,
         successorBinding := (j.getObjValAs? String "successorBinding").toOption.getD "",
         reason := (j.getObjValAs? String "reason").toOption.getD "",
         hid := (j.getObjValAs? String "hid").toOption.getD "",
         contSeq := o "contSeq",
         toEpoch := (j.getObjValAs? String "toEpoch").toOption.getD "",
         contMasterId := (j.getObjValAs? String "contMasterId").toOption.getD "",
         prepared := match j.getObjVal? "prepared" with
           | .ok (Json.arr a) => a.toList.filterMap fun x =>
               match (x.getObjValAs? String "key").toOption, (x.getObjValAs? String "binding").toOption with
               | some k, some b => some (k, b)
               | _, _ => none
           | _ => [],
         committed := match j.getObjVal? "committed" with
           | .ok (Json.arr a) => a.toList.filterMap fun x => (x.getStr?).toOption
           | _ => [],
         leaderEpoch := (o "leaderEpoch").getD 0,
         fullSent := (j.getObjValAs? Bool "fullSent").toOption.getD false,
         successorStopped := (j.getObjValAs? String "successorStopped").toOption.getD "",
         fencedOut := (j.getObjValAs? String "fencedOut").toOption.getD "",
         fencedBy := (j.getObjValAs? String "fencedBy").toOption.getD "",
         successorArmed := (j.getObjValAs? Bool "successorArmed").toOption.getD false,
         rbWindowClosed := (j.getObjValAs? Bool "rbWindowClosed").toOption.getD false,
         preUnconfirmed := (j.getObjValAs? Bool "preUnconfirmed").toOption.getD false,
         gen := (o "gen").getD 0, winDropped0 := o "winDropped0", winFailed0 := o "winFailed0",
         winL := o "winL", winDiscarded := (j.getObjValAs? Bool "winDiscarded").toOption.getD false,
         winOld := (j.getObjValAs? String "winOld").toOption.getD "", winArm := (o "winArm").getD 0,
         v2Digest := (j.getObjValAs? String "v2Digest").toOption.getD "",
         v2Parts := match j.getObjVal? "v2Parts" with
           | .ok (Json.arr a) => a.toList.filterMap fun x => (x.getStr?).toOption
           | _ => [] }

open Lean in
def Ledger.toJson (l : Ledger) : Json :=
  Json.mkObj [("entries", Json.arr (l.entries.map Entry.toJson).toArray)]

open Lean in
/-- Strict: one malformed entry fails the whole ledger (the caller then holds
    the handovers unavailable instead of forgetting one mid-way). -/
def Ledger.fromJson? (j : Json) : Option Ledger := do
  let entries ← match j.getObjVal? "entries" with
    | .ok (Json.arr a) => a.toList.mapM Entry.fromJson?
    | .ok _ => none
    | .error _ => some []
  pure { entries }

def Ledger.summary (l : Ledger) : String :=
  if l.entries.isEmpty then "no handovers"
  else String.intercalate "; " <| l.entries.map fun e =>
    s!"p{e.partition} {e.oldMaster} -> {e.successor} {e.phase}{if e.reason.isEmpty then "" else s!" ({e.reason})"}"

end FlareOperator.Handover

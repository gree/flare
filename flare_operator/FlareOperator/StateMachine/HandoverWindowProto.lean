/-
  HandoverWindowProto.lean — the pure decisions of the operator's side of the
  100 ms master-absent window (docs/design-handover-window-100ms.md, revision 3;
  the node side is docs/handover-window-flared.md).

  What lives here (each used by Operator/WindowDrive.lean, each fixed by the
  unit checks in FlareOperatorTests/UnitTestsHandoverWindowProto.lean):

  1. THE LINES flared answers (`fence_install`, `open`, `fence_report`, `seal`,
     `arm`, `discard`, all carrying the leader generation `g`) and the parse of
     their answers, including the fence snapshot.
  2. GENERATION NUMBERING by compare-and-swap of the ledger object: the value
     won is unique and increases; a lost CAS is retried with a bounded,
     identity-spread back-off (open item "CAS contention").
  3. THE BARRIER: every participant has `g` installed (and answers with its
     state) before the first side effect; one `stale_leader` stops the leader
     for good; an unanswered required participant means the window does not
     begin.
  4. THE IN-WINDOW SEQUENCE: fence_report → re-validation → seal (successor,
     then the replicas) → V2: the verdict of each reply, what a `tail_behind`
     means (successor: roll back; replica: leave the continuation), and the
     promotion gate on sealed replicas.
  5. RECOVERY (design §5.2): a leader that takes over classifies the
     participants' snapshots into proceed / roll back / halt.
  6. THE OPEN ITEMS the reviewer left, as numbers with their reasons: the wait
     while a not-yet-installed pod applies an old V2, the alert when the
     successor is unreachable, and the migration from an operator without `g`.
-/

import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.Handover

namespace FlareOperator.WindowProto

open FlareOperator.HandoverDrive (safeArg statLine historyResult)

-- ═══════════════════════════════════════════════════════════════════════
-- 1. the lines and their answers
-- ═══════════════════════════════════════════════════════════════════════

/-- `-` for an empty optional argument (flared reads `-` as "not given"). -/
def dash (s : String) : String := if s.isEmpty then "-" else s

def fenceInstallCmd (g : Nat) : String := s!"history fence_install {g}"

/-- The identifiers on one `open` line (all but the numbers must be `safeArg`). -/
structure OpenArgs where
  role : String            -- "successor" | "replica"
  hid : String
  gen : Nat
  partition : Nat
  successor : String
  deadlineMs : Nat         -- flared's wall clock
  leftMasterId : String
  leftIncarnation : String
  leaderEpoch : Nat
  fromEpoch : String := ""
  toEpoch : String := ""
  expectedIncarnation : String := ""
  podUid : String := ""
  deriving Repr, BEq

def OpenArgs.safe (a : OpenArgs) : Bool :=
  safeArg a.hid && safeArg a.successor && safeArg a.leftMasterId && safeArg a.leftIncarnation
    && (a.role == "successor" || a.role == "replica")
    && (a.fromEpoch.isEmpty || safeArg a.fromEpoch) && (a.toEpoch.isEmpty || safeArg a.toEpoch)
    && (a.expectedIncarnation.isEmpty || safeArg a.expectedIncarnation)
    && (a.podUid.isEmpty || safeArg a.podUid)
    && (a.role == "successor" || (!a.fromEpoch.isEmpty && !a.toEpoch.isEmpty && !a.expectedIncarnation.isEmpty))

def openCmd (a : OpenArgs) : String :=
  s!"history open {a.role} {a.hid} {a.gen} {a.partition} {a.successor} {a.deadlineMs} {a.leftMasterId} {a.leftIncarnation} {a.leaderEpoch} {dash a.fromEpoch} {dash a.toEpoch} {dash a.expectedIncarnation} {dash a.podUid}"

def fenceReportCmd (hid : String) (g partition v1 waitMs : Nat) : String :=
  s!"history fence_report {hid} {g} {partition} {v1} {waitMs}"

/-- What a `seal` carries. `seq` / `masterId` empty = the successor's own
    (flared decides S and master_id'); a replica gets the successor's. -/
structure SealArgs where
  hid : String
  gen : Nat
  lastLsn : Nat
  leftMasterId : String
  leftIncarnation : String
  waitMs : Nat
  commitDeadlineMs : Nat
  armVersion : Nat
  seq : Option Nat := none
  masterId : String := ""
  podUid : String := ""
  deriving Repr, BEq

def SealArgs.safe (a : SealArgs) : Bool :=
  safeArg a.hid && safeArg a.leftMasterId && safeArg a.leftIncarnation
    && (a.masterId.isEmpty || safeArg a.masterId) && (a.podUid.isEmpty || safeArg a.podUid)
    && (a.seq.isSome == !a.masterId.isEmpty)

def sealCmd (a : SealArgs) : String :=
  s!"history seal {a.hid} {a.gen} {a.lastLsn} {a.leftMasterId} {a.leftIncarnation} {a.waitMs} {a.commitDeadlineMs} {a.armVersion} {match a.seq with | some s => toString s | none => "-"} {dash a.masterId} {dash a.podUid}"

def armCmdG (hid : String) (version g : Nat) : String := s!"history arm {hid} {version} {g}"
def discardCmdG (hid : String) (g : Nat) : String := s!"history discard {hid} {g}"

/-- The command line carries the generation when the entry has one (0 = the
    legacy line: flared refuses it once a generation is installed). -/
def armLine (gen : Nat) (hid : String) (version : Nat) : String :=
  if gen == 0 then HandoverDrive.armCmd hid version else armCmdG hid version gen

def discardLine (gen : Nat) (hid : String) : String :=
  if gen == 0 then HandoverDrive.discardCmd hid else discardCmdG hid gen

/-- The kinds of `history_result` the window cares about. -/
inductive Res where
  | ok (word : String)       -- installed / already / opened / sealed / armed / discarded / fenced
  | stale                    -- refused:stale_leader — this leader must stop
  | notInstalled             -- refused:not_installed — install first
  | tailBehind               -- refused:tail_behind (seal; the record stays open)
  | notDrained               -- fence_report: forwards still in flight
  | notFenced (why : String) -- not_fenced:map_version / still_master
  | refused (why : String)   -- any other refusal
  | unreadable               -- no complete reply: the outcome is unknown
  deriving Repr, BEq

def okWords : List String :=
  ["installed", "already", "opened", "sealed", "armed", "discarded", "fenced"]

def classify (reply : Option String) : Res :=
  match reply.bind historyResult with
  | none => .unreadable
  | some r =>
    if okWords.contains r then .ok r
    else if r == "refused:stale_leader" then .stale
    else if r == "refused:not_installed" then .notInstalled
    else if r == "refused:tail_behind" then .tailBehind
    else if r == "not_drained" then .notDrained
    else if r.startsWith "not_fenced" then .notFenced r
    else .refused r

def Res.isOk : Res → Bool | .ok _ => true | _ => false

/-- The fence snapshot of an `installed` / `already` answer (the state of the
    participant at the moment its generation was fixed: stable from then on,
    only the leader of that generation changes it). -/
structure Snap where
  storedGen : Nat := 0
  /-- none | open | sealed | unreadable (flared's `fence_phase`) -/
  phase : String := "none"
  hid : String := ""
  role : String := ""
  recordGen : Nat := 0
  armed : Nat := 0
  seq : Nat := 0
  masterId : String := ""
  fromEpoch : String := ""
  toEpoch : String := ""
  epoch : String := ""
  cursor : Nat := 0
  latestSeq : Nat := 0
  masterIdNow : String := ""
  incarnation : String := ""
  doneHid : String := ""
  doneGen : Nat := 0
  /-- committed | discarded | "" -/
  doneState : String := ""
  doneEpoch : String := ""
  deriving Repr, BEq

private def undash (s : String) : String := if s == "-" then "" else s

def parseSnap (out : String) : Option Snap := do
  let n := fun (k : String) => (statLine out k).bind (·.toNat?)
  let s := fun (k : String) => (statLine out k).map undash |>.getD ""
  let storedGen ← n "fence_stored_gen"
  let phase ← statLine out "fence_phase"
  pure { storedGen, phase, hid := s "fence_hid", role := s "fence_role",
         recordGen := (n "fence_record_gen").getD 0, armed := (n "fence_armed").getD 0,
         seq := (n "fence_seq").getD 0, masterId := s "fence_master_id",
         fromEpoch := s "fence_from_epoch", toEpoch := s "fence_to_epoch", epoch := s "fence_epoch",
         cursor := (n "fence_cursor").getD 0, latestSeq := (n "fence_latest_seq").getD 0,
         masterIdNow := s "fence_master_id_now", incarnation := s "fence_incarnation",
         doneHid := s "fence_done_hid", doneGen := (n "fence_done_gen").getD 0,
         doneState := s "fence_done_state", doneEpoch := s "fence_done_epoch" }

/-- `fence_report`'s `fenced` answer. -/
structure FenceRep where
  latestSeq : Nat
  epoch : String
  masterId : String
  incarnation : String
  boot : Nat
  drained : Bool
  inFlight : Nat
  creplInFlight : Nat
  dropped : Nat
  failed : Nat
  mapVersion : Nat
  deriving Repr, BEq

def parseFenceRep (out : String) : Option FenceRep := do
  let n := fun (k : String) => (statLine out k).bind (·.toNat?)
  let s := fun (k : String) => (statLine out k).map undash
  pure { latestSeq := ← n "fence_latest_seq", epoch := ← s "fence_epoch", masterId := ← s "fence_master_id_now",
         incarnation := ← s "fence_incarnation", boot := ← n "fence_boot",
         drained := (← n "fence_drained") == 1, inFlight := ← n "fence_in_flight",
         creplInFlight := (n "fence_crepl_in_flight").getD 0,
         dropped := ← n "fence_proxy_write_dropped", failed := ← n "fence_proxy_write_failed",
         mapVersion := ← n "fence_node_map_version" }

/-- A successor's `opened` / `already` or `sealed` / `already` record: E', S,
    master_id' (`history_to_epoch`, `history_seq`, `history_master_id`) and
    the phase flared reports. -/
structure Rec where
  phase : String
  toEpoch : String
  seq : Nat
  masterId : String
  armed : Nat
  deriving Repr, BEq

def parseRec (out : String) : Option Rec := do
  let phase ← statLine out "history_phase"
  pure { phase, toEpoch := (statLine out "history_to_epoch").map undash |>.getD "",
         seq := ((statLine out "history_seq").bind (·.toNat?)).getD 0,
         masterId := (statLine out "history_master_id").map undash |>.getD "",
         armed := ((statLine out "history_armed").bind (·.toNat?)).getD 0 }

-- ═══════════════════════════════════════════════════════════════════════
-- 2. generation numbering by CAS of the ledger object
-- ═══════════════════════════════════════════════════════════════════════

/-- The value a takeover tries to write. -/
def nextGen (stored : Nat) : Nat := stored + 1

/-- Attempts of one takeover before the handover is left for the next tick
    (nothing was sent: the handover stays `requested`). Two leaders racing
    get distinct values anyway (the CAS is on the one object); the loser's
    value is simply smaller and is fenced, so a contested takeover costs time,
    not safety. -/
def genAttemptsMax : Nat := 8

/-- Back-off before attempt `attempt` (0 = the first, no wait): exponential
    from 25 ms, capped at 800 ms, plus a spread of 0–24 ms taken from the
    holder identity so that two operators do not retry in step. -/
def genBackoffMs (identitySpread attempt : Nat) : Nat :=
  if attempt == 0 then 0
  else Nat.min 800 (25 * 2 ^ Nat.min (attempt - 1) 5) + identitySpread % 25

/-- A cheap deterministic number from the identity (for the spread). -/
def identitySpread (identity : String) : Nat :=
  identity.foldl (fun h c => (h * 31 + c.toNat) % 1000003) 7

/-- After a CAS that was refused: the stored generation (re-read) decides.
    `some g` = try to take `g`; `none` = give up this tick. -/
def genRetry (identity : String) (attempt storedNow : Nat) : Option (Nat × Nat) :=
  if attempt + 1 < genAttemptsMax then
    some (nextGen storedNow, genBackoffMs (identitySpread identity) (attempt + 1))
  else none

/-- A status / ledger write of a window entry stands only while the ledger's
    generation is the entry's own: a larger one means a newer leader took
    over (stop, never retry blindly); a smaller one means the generation the
    CAS "won" is not in the stored object (a CRD that prunes
    `status.handoverFence`, 2026-12: E2E 48791085697) — the ledger cannot
    fence, so the window is not used (the legacy sequence), it is NOT a
    newer leader. -/
inductive Fenced where
  | mine
  | superseded (stored : Nat)
  | notPersisted (stored : Nat)
  deriving Repr, BEq

def fencedBy (entryGen stored : Nat) : Fenced :=
  if stored == entryGen then .mine
  else if stored > entryGen then .superseded stored
  else .notPersisted stored

/-- `fencedBy` for the leader that holds generation `mine` (0 = none): a ledger
    generation that is this leader's OWN is no newer leader — the entry the
    write carried is older (a takeover result not written yet), and the
    leader must not take itself for superseded and drop the generation it won
    (E2E 48923547627: a new generation every tick, each superseded at once by
    the stale entry's refused write). -/
def fencedByOwn (entryGen stored mine : Nat) : Fenced :=
  if mine > 0 && stored == mine && stored > entryGen then .mine else fencedBy entryGen stored

/-- What a read-back after the generation CAS says. The CAS tested the
    resourceVersion and wrote `want`; the stored value must be `want`
    (a larger one: a newer leader already took over, retry next tick;
    a smaller one: the write did not persist, the ledger cannot fence). -/
inductive Readback where
  | persisted
  | lost (stored : Nat)
  | notPersisted (stored : Nat)
  deriving Repr, BEq

def readbackOf (want stored : Nat) : Readback :=
  if stored == want then .persisted
  else if stored > want then .lost stored
  else .notPersisted stored

-- ═══════════════════════════════════════════════════════════════════════
-- 3. the barrier
-- ═══════════════════════════════════════════════════════════════════════

/-- One participant's answer to `fence_install g`. -/
inductive Install where
  | installed (snap : Snap)
  | stale (stored : Nat)
  | unanswered
  deriving Repr, BEq

def installOf (reply : Option String) : Install :=
  match classify reply with
  | .ok _ => match reply.bind parseSnap with
    | some s => .installed s
    | none => .unanswered       -- an `installed` without its snapshot decides nothing
  | .stale => .stale ((reply.bind (fun r => (statLine r "fence_stored_gen").bind (·.toNat?))).getD 0)
  | _ => .unanswered

inductive Barrier where
  /-- every required participant installed; `dropped` are optional ones that did not answer -/
  | proceed (dropped : List String)
  /-- a newer leader exists: stop (no retry, no further side effect) -/
  | stop (stored : Nat)
  /-- a required participant did not answer: the window does not begin this tick -/
  | wait (missing : List String)
  deriving Repr, BEq

/-- `required` = the old master and the successor; replicas are optional (one
    that does not answer is left out of the continuation: it rebuilds, as it
    does when its `open` fails). A `stale_leader` from ANY participant stops
    the leader. -/
def barrierDecision (required : List String) (replies : List (String × Install)) : Barrier :=
  match replies.findSome? (fun (_, r) => match r with | .stale g => some g | _ => none) with
  | some g => .stop g
  | none =>
    let unanswered := replies.filterMap fun (k, r) => match r with | .unanswered => some k | _ => none
    let missingRequired := required.filter fun k =>
      !(replies.any fun (k', r) => k' == k && match r with | .installed _ => true | _ => false)
    if !missingRequired.isEmpty then .wait missingRequired
    else .proceed (unanswered.filter fun k => !required.contains k)

-- ═══════════════════════════════════════════════════════════════════════
-- 4. the in-window sequence
-- ═══════════════════════════════════════════════════════════════════════

/-- What the operator does when a node registers (`node add`) and the ledger
    holds generation `ledger`: a node created on an empty volume holds no
    generation (0) and would accept any leader's `fence_install`, so before it
    takes part the current generation is installed on it. `ledger` 0 = the
    window was never used (nothing to install). `.retry`: the node did not
    answer yet (it is starting); a `stale` answer means the node already holds
    a newer generation, which is as good. -/
inductive RegisterInstall where
  | skip
  | done
  | retry
  deriving Repr, BEq

def registerInstallStep (ledger : Nat) (reply : Option String) : RegisterInstall :=
  if ledger == 0 then .skip
  else match installOf reply with
    | .installed _ => .done
    | .stale _ => .done
    | .unanswered => .retry

/-- What the window has to see before it may start (migration, open item iv):
    every participant reports the window's operations and a pod UID. The
    operator is rolled out FIRST (it speaks the legacy lines until a
    generation is installed on a node); a flared that does not report
    `handover_window_ops 1` keeps the handover on the legacy sequence. -/
def windowCapable (stats : List (Option String)) : Bool :=
  !stats.isEmpty && stats.all fun o => match o with
    | some out => statLine out "handover_window_ops" == some "1"
        && (match statLine out "pod_uid" with | some u => u != "-" && !u.isEmpty | none => false)
    | none => false

/-- `FLARE_OPERATOR_HANDOVER_WINDOW=on` turns the window sequence on (it needs
    the history continuation); off = the legacy sequence, nothing changes. -/
def windowEnabled (env : Option String) : Bool := env == some "on"

/-- The window's own budgets (ms): `fence_report` waits for the forwards in
    flight at most `fenceWaitMs` on the node; `seal` waits for the cursor at
    most `sealWaitMs` per call and the whole sealing is retried until
    `sealBudgetMs` after the fence (the design's R3: a `tail_behind` older than
    this is a rollback). -/
def fenceWaitMs : Nat := 300
def sealWaitMs : Nat := 200
def sealBudgetMs : Nat := 1000

/-- The pre-window evidence the re-validation compares against. -/
structure Pre where
  oldBoot : Nat
  oldMasterId : String
  oldIncarnation : String
  oldEpoch : String
  dropped : Nat
  failed : Nat
  deriving Repr, BEq

inductive Fence where
  | ready (rep : FenceRep)
  | retry                          -- V1 not applied yet / forwards in flight: ask again
  | stop                           -- stale_leader
  | abort (why : String)
  deriving Repr, BEq

/-- The verdict of one `fence_report` reply. `not_fenced:*` and `not_drained`
    are asked again (V1 is on its way; the forwards are finishing); anything
    else that is not `fenced` aborts into the rollback. -/
def fenceVerdict (reply : Option String) : Fence :=
  match classify reply with
  | .ok _ =>
    match reply.bind parseFenceRep with
    | some rep => if rep.drained && rep.inFlight == 0 && rep.creplInFlight == 0 then .ready rep else .retry
    | none => .retry
  | .notDrained | .notFenced _ | .unreadable => .retry
  | .stale => .stop
  | .notInstalled => .abort "the old master has no generation installed"
  | .refused w => .abort s!"fence_report refused ({w})"
  | .tailBehind => .abort "fence_report answered tail_behind"

/-- The re-validation after the old master's report: the same process, copy,
    lineage and epoch as before the window, and nothing dropped or failed in
    the meantime. One difference aborts (nothing was sealed: the rollback). -/
def revalidate (pre : Pre) (rep : FenceRep) : Option String :=
  if rep.boot != pre.oldBoot then some "the old master restarted"
  else if rep.incarnation != pre.oldIncarnation then some "the old master's copy changed"
  else if rep.masterId != pre.oldMasterId then some "the old master's master_id changed"
  else if rep.epoch != pre.oldEpoch then some "the old master's epoch changed"
  else if rep.dropped > pre.dropped then some "forwards to a replica were dropped"
  else if rep.failed > pre.failed then some "forwards to a replica failed"
  else none

/-- What a seal answer means for the SUCCESSOR. -/
inductive SuccSeal where
  | sealed (rec : Rec)
  | rollback (why : String)
  | retry                          -- unreadable: asked again (idempotent), within the budget
  | stop
  deriving Repr, BEq

def successorSealVerdict (reply : Option String) : SuccSeal :=
  match classify reply with
  | .ok _ =>
    match reply.bind parseRec with
    | some r => if r.phase == "sealed" && !r.masterId.isEmpty && !r.toEpoch.isEmpty then .sealed r else .retry
    | none => .retry
  | .tailBehind => .rollback "the successor did not reach the old master's last sequence (tail_behind)"
  | .stale => .stop
  | .unreadable => .retry
  | .notInstalled => .rollback "the successor has no generation installed"
  | .refused w => .rollback s!"the successor's seal was refused ({w})"
  | .notDrained | .notFenced _ => .rollback "the successor's seal answered a fence_report word"

/-- What a seal answer means for a REPLICA: sealed (keeps the continuation) or
    leaves it (the data of an ACK'd write is on the successor, nothing is
    lost). A stale leader stops. -/
inductive ReplSeal where
  | sealed
  | leave (why : String)
  | retry
  | stop
  deriving Repr, BEq

def replicaSealVerdict (reply : Option String) : ReplSeal :=
  match classify reply with
  | .ok _ => .sealed
  | .stale => .stop
  | .unreadable => .retry
  | .tailBehind => .leave "tail_behind"
  | .notInstalled => .leave "not_installed"
  | .refused w => .leave w
  | .notDrained | .notFenced _ => .leave "unexpected answer"

/-- R4: a partition with replicas may be promoted only with at least one
    sealed replica (else a successor lost after V2 loses the ACK'd tail). A
    partition that never had a replica besides the successor is exempt. -/
def promotionGate (replicasConfigured sealedReplicas : Nat) : Bool :=
  replicasConfigured == 0 || sealedReplicas ≥ 1

/-- Inside the sealing budget (ms since the fence)? -/
def sealInBudget (sinceFenceMs : Nat) : Bool := sinceFenceMs < sealBudgetMs

/-- The seal's `wait_ms` for a call made `sinceFenceMs` after the fence: the
    per-call wait, cut to what the budget has left (never 0 while inside). -/
def sealWaitFor (sinceFenceMs : Nat) : Nat :=
  if sealInBudget sinceFenceMs then Nat.max 1 (Nat.min sealWaitMs (sealBudgetMs - sinceFenceMs)) else 0

/-- The version a seal arms the records for (and V2 must then be): the live
    map's version plus one, taken when the seal is sent. If the live version
    moves before V2 is committed the records are armed again (`rearmNeeded`). -/
def armVersionFor (liveVersion : Nat) : Nat := liveVersion + 1

def rearmNeeded (armedFor liveNow : Nat) : Bool := armVersionFor liveNow != armedFor

-- ═══════════════════════════════════════════════════════════════════════
-- 5. rollback order and recovery (design §5.2)
-- ═══════════════════════════════════════════════════════════════════════

/-- V1' may be sent only after the successor's `discard` succeeded (it makes
    the hid's commit impossible for ever), or when the successor is proven
    permanently gone AND its binding no longer matches. A discard that did not
    answer is retried; no V1' meanwhile (the successor could restart and
    take an old V2). -/
def mayRollBackMap (discardResult : Res) (successorProvenGone : Bool) : Bool :=
  match discardResult with
  | .ok w => w == "discarded" || w == "already"
  | _ => successorProvenGone

/-- What a re-handover's discard answer means: `stale_leader` = this leader was
    superseded (a newer leader owns the partition: stop quietly, nothing is
    persisted or halted by it); confirmed = the fresh window may open;
    anything else = unconfirmed (halt, asked again). -/
inductive DiscardStep where
  | superseded | confirmed | unconfirmed
  deriving Repr, BEq

def discardStep (res : Res) : DiscardStep :=
  match res with
  | .stale => .superseded
  | r => if mayRollBackMap r false then .confirmed else .unconfirmed

/-- A participant's state as a recovering leader reads it from the snapshot
    (`hid` = the handover being recovered). -/
inductive Part where
  | none               -- no record of this hid
  | opened
  | sealedRec
  | committed
  | discarded
  | unreadable
  deriving Repr, BEq

def partOf (hid : String) (s : Option Snap) : Part :=
  match s with
  | none => .unreadable
  | some sn =>
    if sn.doneHid == hid && sn.doneState == "committed" then .committed
    else if sn.doneHid == hid && sn.doneState == "discarded" then .discarded
    else if sn.hid == hid && sn.phase == "sealed" then .sealedRec
    else if sn.hid == hid && sn.phase == "open" then .opened
    else .none

inductive Recovery where
  /-- the old master is not fenced and nothing is sealed: discard all, nothing to roll back -/
  | abortBeforeFence
  /-- fenced, not sealed (or discarded): discard the successor, then V1' -/
  | rollBack
  /-- the successor is sealed and V2 was not applied: go on with the V2 of the
      entry (its deadline still stands) -/
  | goOn
  /-- a successor committed: forward only — the remaining pods get V2, the
      replicas' commit is confirmed -/
  | forward
  /-- the old master's pod is TERMINATING (deletionTimestamp) and the window was
      interrupted before V1 (not fenced, nothing sealed), or:
      fenced (V1 applied), not sealed, and the old master's pod is TERMINATING
      (deletionTimestamp: its preStop answers for at most drainSeconds, then it
      exits): V1' is never sent to it — it would serve again and lose its
      unreplicated tail when it exits. The successor's record is discarded and
      a FRESH window (open → fence → fence_report → seal → V2) starts under the
      taking-over leader's generation; writes only wait. When the old master
      goes before it completes, the failover rules decide. Before V1 the entry
      stays `demoting` with `v1 = none`: the ordinary step then sends V1 (a V1
      the interrupted leader sent but nobody applied is refused by the
      generation the takeover installed on every participant first). -/
  | reHandover
  /-- fenced or not, nothing sealed, and the old master's POD was replaced or is
      gone (another process under the same name, with its own, possibly empty,
      copy): discard the successor's record, send NO rollback map (it would
      make the new process the master) and leave the partition to the failover
      rules -/
  | oldGone
  /-- nothing is decided: the old master cannot be read before the seal
      (R3: a partition is not promoted by a handover; the failover rules
      decide) or the successor does not answer (alert, no V1') -/
  | halt (why : String)
  deriving Repr, BEq

/-- `oldReadable` = the old master answered; `oldAtV1` = its map version ≥ V1;
    `deadlineLeft` = the handover's own deadline has not passed. -/
def recover (oldReadable oldAtV1 _deadlineLeft : Bool) (succ : Part) (oldTerminating : Bool := false) : Recovery :=
  match succ with
  | .committed => .forward
  | .unreadable => .halt "the successor does not answer: no V1' while it may still hold a sealed record or a V2"
  | .discarded =>
    if oldAtV1 then (if oldReadable && oldTerminating then .reHandover else .rollBack)
    else if oldReadable && oldTerminating then .reHandover
    else .abortBeforeFence
  | .sealedRec =>
    -- sealed at L: the successor holds every ACK'd write and the old master is
    -- fenced; going on is safe whether the old master is gone or alive. Never
    -- rolled back here: V1' would let a master that is being deleted (its
    -- preStop still running) accept writes again, and its unreplicated tail
    -- is lost when it exits (S-F1c / S-F3: 4 acknowledged writes missing). The
    -- demote's own deadline (`deadlineLeft`) is not the record's: the sealed
    -- record carries its own commit deadline, which flared enforces (an
    -- expired record cannot be armed or committed, and the entry's own
    -- rollback path then applies).
    .goOn
  | .opened | .none =>
    if !oldReadable then .halt "the old master cannot be read before the seal (not promoted by the handover; the failover rules decide)"
    else if oldAtV1 then (if oldTerminating then .reHandover else .rollBack)
    -- not fenced, but the pod is being deleted: it cannot wait for the
    -- one-map drain (a startup grace or a busy pass may hold that back, and the
    -- pod's preStop ends at its own bound): the planned delete is carried on
    -- by a fresh window, V1 not yet sent (E2E 49721868340, K7)
    else if oldTerminating then .reHandover
    else .abortBeforeFence

/-- `recover` for a taking-over leader that knows whether the old master's pod is
    still the one the window opened on (`oldSame`; the entry's `oldUid`). A
    replaced / gone old master is never rolled back to (V1' would make the new,
    possibly empty, process the master and strand the replicas): before the
    seal the window is abandoned without a rollback map; a sealed successor
    goes on (it holds every acknowledged write). -/
def recoverFor (oldSame oldReadable oldAtV1 deadlineLeft : Bool) (succ : Part) (oldTerminating : Bool := false) : Recovery :=
  if oldSame then recover oldReadable oldAtV1 deadlineLeft succ oldTerminating
  else match succ with
    | .opened | .none | .discarded => .oldGone
    | .sealedRec => .goOn
    | _ => recover false false deadlineLeft succ

-- ═══════════════════════════════════════════════════════════════════════
-- 6. the open items, as numbers
-- ═══════════════════════════════════════════════════════════════════════

/-- Client wait for a master: flared's `master_wait_ms` (default 20 000). -/
def masterWaitMs : Nat := 20000

/-- (ii) A pod that was not installed may apply an old V2 (a stale leader's);
    the clients routed through it then wait for the next map. The wait is
    bounded by the next map the live leader publishes: the V1' of the rollback
    (published within `rollbackPublishMs` of the decision) — so the apparent
    wait is below `masterWaitMs` as long as the rollback is published within
    this many ms. The alert fires when the master-absent time passes half of
    the client wait. -/
def rollbackPublishMs : Nat := 5000
def absentAlertMs : Nat := masterWaitMs / 2

def absentAlertDue (absentMs : Nat) : Bool := absentMs ≥ absentAlertMs

/-- (iii) The successor does not answer while the old master is fenced: no
    V1' (see `mayRollBackMap`), so the partition has no master. The alert
    (CRITICAL line + Event) fires after this many ms of silence — well inside
    the clients' wait — and repeats every `successorAlertRepeatMs`. -/
def successorSilentAlertMs : Nat := 5000
def successorAlertRepeatMs : Nat := 30000

def successorAlertDue (silentMs lastAlertMs nowMs : Nat) : Bool :=
  silentMs ≥ successorSilentAlertMs && (lastAlertMs == 0 || nowMs ≥ lastAlertMs + successorAlertRepeatMs)

-- ═══════════════════════════════════════════════════════════════════════
-- 7. the entry's transitions (pure; Operator/WindowDrive.lean only reads and sends)
-- ═══════════════════════════════════════════════════════════════════════

open FlareOperator.Handover (Entry Phase)

/-- `master_id|incarnation|epoch` of the old master as the window records it. -/
def oldKey (masterId incarnation epoch : String) : String := s!"{masterId}|{incarnation}|{epoch}"

def oldParts (e : Entry) : Option (String × String × String) :=
  match e.winOld.splitOn "|" with
  | [m, i, ep] => some (m, i, ep)
  | _ => none

/-- The pre-window evidence of an entry (none when it was not recorded). -/
def preOf (e : Entry) : Option Pre := do
  let (m, i, ep) ← oldParts e
  pure { oldBoot := ← e.oldBoot, oldMasterId := m, oldIncarnation := i, oldEpoch := ep,
         dropped := ← e.winDropped0, failed := ← e.winFailed0 }

/-- The entry after the pre-window steps: the generation, the handover id,
    E' (the successor's open minted it), the replicas that opened (with their
    binding), the old master's identity and counter totals. The phase does not
    move: the demote (V1) follows in the same tick. -/
def afterOpen (e : Entry) (gen : Nat) (hid toEpoch : String) (opened : List (String × String))
    (pre : Pre) : Entry :=
  { e with gen, hid, toEpoch, prepared := opened, committed := [],
           winOld := oldKey pre.oldMasterId pre.oldIncarnation pre.oldEpoch,
           winDropped0 := some pre.dropped, winFailed0 := some pre.failed,
           winL := none, winDiscarded := false, winArm := 0, contSeq := none, contMasterId := "",
           fullSent := false, successorArmed := false }

/-- The entry after the seal succeeded: the successor's S and master_id', the
    replicas that sealed, L, the version the records are armed for. The next
    step is the ordinary promoting send (V2 to every pod, the successor in
    it); the status write of the phase is the record before that send. -/
def afterSealed (e : Entry) (now : Nat) (l seq : Nat) (toEpoch masterId : String)
    (sealed : List (String × String)) (armV : Nat) : Entry :=
  { Handover.toPhase e .promoting now with
      winL := some l, contSeq := some seq, toEpoch, contMasterId := masterId,
      prepared := sealed, committed := [], winArm := armV, drainProven := true,
      fullSent := false, successorArmed := false, v2 := none }

/-- The entry after a failed window: back to the old master. The discard is
    still to be confirmed (`winDiscarded` false) before V1' goes. -/
def toRollBack (e : Entry) (now : Nat) (why : String) : Entry :=
  { Handover.toPhase e .rollingBack now why with winDiscarded := false, committed := [] }

/-- A window that ends before the fence (nothing is demoted): nothing to roll
    back. -/
def toAbandon (e : Entry) (now : Nat) (why : String) : Entry :=
  { Handover.toPhase e .aborted now why with noRollback := e.v1.isNone, winDiscarded := true }

/-- A replica that left the continuation. -/
def dropReplica (e : Entry) (k : String) : Entry :=
  { e with prepared := e.prepared.filter (·.1 != k), committed := e.committed.filter (· != k) }

/-- A taking-over leader's decision applied to the entry. `snap` is the
    successor's snapshot (for a sealed record's S, master_id', E'); `gen` the
    new leader's generation. -/
def applyRecovery (e0 : Entry) (r : Recovery) (gen now : Nat) (succ : Option Snap) : Entry :=
  let e := { e0 with gen }
  match r with
  | .abortBeforeFence => toAbandon e now "the handover was abandoned by a new leader (nothing was fenced)"
  | .rollBack => toRollBack e now "a new leader rolls the handover back (fenced, not sealed)"
  | .oldGone =>
    { Handover.toPhase e .aborted now "a new leader abandons the handover: the old master's pod was replaced or is gone (no rollback to another process; the failover rules apply)"
        with noRollback := true, winDiscarded := true }
  | .reHandover =>
    -- back to the demoting phase (V1 stays: the old master is fenced) with a
    -- fresh demote time, so the fresh window gets its own handover id and its
    -- own deadline; the open (`windowOpenAll`) fills the new hid, E' and the
    -- opened replicas
    { Handover.toPhase e .demoting now "a new leader re-handovers: the old master's pod is terminating, so no rollback to it (a fresh window)" with
        attempt := e.attempt + 1, demotedMs := now, hid := "", prepared := [], committed := [], winL := none, winDiscarded := false,
        winArm := 0, contSeq := none, contMasterId := "", fullSent := false, successorArmed := false,
        v2 := none, toEpoch := "" }
  | .goOn =>
    let e := match succ with
      | some sn => { e with contSeq := some sn.seq, toEpoch := if sn.toEpoch.isEmpty then e.toEpoch else sn.toEpoch,
                            contMasterId := sn.masterId }
      | none => e
    -- the records are armed again by the new generation before V2 goes
    { Handover.toPhase e .promoting now "a new leader goes on with the sealed handover" with
        winArm := 0, successorArmed := false, fullSent := false, drainProven := true }
  | .forward =>
    { Handover.toPhase e .promoting now "a new leader finishes the committed handover (forward only)" with
        successorArmed := true }
  -- a halt keeps the entry's OWN generation: the takeover is asked again next tick
  | .halt why => Handover.halt e0 s!"{why}"

/-- Does an entry of a window handover need a takeover (a generation of its
    own) before this process acts on it? Only a running one whose generation
    this process did not win. -/
def needsTakeover (e : Entry) (myGen : Nat) : Bool :=
  e.gen > 0 && e.phase != .done && e.phase != .aborted && e.gen != myGen

/-- Does the takeover's result `e'` of the stored entry `e` go to the ledger's
    CAS before the tick goes on? Only an entry that carries the generation the
    takeover won (`applyRecovery` / the fresh window stamp it) and a next step
    of the handover (the re-handover's attempt, the adopted old UID). A result
    that kept the entry's OWN generation (a halt: asked again next tick) is
    never written: its generation is older than the ledger's, the generation
    test would refuse it, and the refusal's re-read would take the taking-over
    leader itself for a superseded one and drop the generation it just won
    (the takeover would start over every tick). -/
def takeoverResultNeedsWrite (e e' : Entry) : Bool :=
  e'.gen > 0 && e'.gen != e.gen && (e'.attempt != e.attempt || e'.oldUid != e.oldUid)
    && e'.phase != .aborted

/-- The takeover that goes on with a sealed record (or forward) moves the stored
    entry from demoting to promoting under the generation it won: that step is
    written by the CAS before the tick goes on (the stored demoting -> promoting
    of the same attempt is allowed; no window is opened). -/
def takeoverGoOnNeedsWrite (e e' : Entry) : Bool :=
  e'.gen > 0 && e'.gen != e.gen && e'.attempt == e.attempt && e'.phase == .promoting && e.phase != .promoting

/-- A takeover that goes on with a SEALED record (or forward) starts from the
    stored entry (demoting): the V2 a superseded attempt committed to the live
    map before its write was refused (E2E 48936537179: S-F1c, S-F2, S-F3,
    sf0-before-v2) is in no stored entry. The live map already promotes the
    successor (a version above V1): that version is the entry's V2 — the
    ordinary promoting commit would find nothing to change ("refused"), abort
    and re-handover every tick. A live map that does not promote the successor
    leaves the entry as it is (V2 is committed by the ordinary step). -/
def adoptLiveV2 (e : Entry) (liveVersion : Nat) (succIsMaster : Bool) : Entry :=
  if e.gen > 0 && e.phase == .promoting && e.v2.isNone && succIsMaster
      && (match e.v1 with | some v1 => v1 < liveVersion | none => true) then
    { e with v2 := some liveVersion }
  else e

/-- Does the tick go on with the takeover's result `e'`? Only an entry that
    carries the generation this leader holds: a result that kept the entry's
    older generation (a halt: asked again next tick) would send window
    operations under that generation to nodes that hold the leader's own
    (`fence_report: stale_leader` — the leader superseded by itself). -/
def takeoverGoesOn (e' : Entry) (myGen : Nat) : Bool := e'.gen == myGen

/-- The re-handover's ledger entry written AHEAD of the fresh window's open
    (E2E 48931725721: the window was opened on the nodes, the write then
    failed, and the next tick lost track of its hid): the next attempt with the
    hid the open will use (`HistoryContinuation.handoverId` of the attempt and
    the demote time, so it is derivable from the entry alone). The open fills
    the rest (E', the opened replicas). -/
def writeAheadEntry (e' : Entry) (hid : String) : Entry := { e' with hid }

/-- Is `e` the write-ahead entry of a re-handover whose open never completed
    (a hid, the leader's generation, the demoting phase, and no E' and no
    opened replica: `afterOpen` fills them)? The records may be open on the
    nodes under its hid; the next tick discards them by that hid and re-handovers
    (the next attempt), never trusts them. -/
def writeAheadOnly (e : Entry) (myGen : Nat) : Bool :=
  e.gen > 0 && e.gen == myGen && e.phase == .demoting && !e.hid.isEmpty && e.toEpoch.isEmpty && e.prepared.isEmpty

end FlareOperator.WindowProto

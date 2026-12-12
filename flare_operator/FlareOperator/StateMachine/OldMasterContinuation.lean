/-
  StateMachine/OldMasterContinuation.lean — the operator's side of the old master continuation
  (docs/design-old-master-continuation.md rev 12, stage 2). Pure decisions; Operator/Handovers.lean
  only reads, sends and writes the ledger.

  What is here, by the design's sections:

    1. THE LINES flared answers: P0 (`history left_pending`), the marked `fence_report` (F1..F5),
       `left_pending_cancel`, the seal's `left_copy_id d01_map_version d01`, `wal_pin release … left:<id>`.
    2. THE MARK (13.3, 3.5): `markDecision` — the window carries the continuation mark only when EVERY
       precondition holds: a valid reviewed constants table, the window itself, both flared binaries
       speak it, the old master's copy id (consistent), the successor binding (master_id, incarnation,
       copy id, still the one the entry recorded, same lineage), the successor's WAL pin free. Anything
       else falls back to the existing path (an unmarked window: nothing changes anywhere). P0 must then
       be CONFIRMED (copy_state `left_pending`, marker `pending`) before the fence point may be recorded.
    3. THE FENCE POINT and R-NR (4.2.1b.2): the demoting entry's write is the fence point. From there
       V1' is never sent for the window (`guardRollback`), an abort ends in `abortedAfterFence`, the
       left-fenced old master is never promoted by the operator (`leftFencedKeys`, `classifyGuarded`).
       Before the fence point the P0 record is taken back by `left_pending_cancel` (`cancelDue`).
    4. d01 (3.1.1): recomputed from the operator's OWN reads (the ledger's H0 binding and the fence
       report's L), checked against the report's identity, and handed to the seal; the successor
       recomputes it from raw items and refuses on a mismatch.
    5. THE RECORD (3.1.2): the successor's record v2 read back and re-checked (R-D1..R-D4: every
       written-back binding item against the ledger, d01 and d2 recomputed from raw items, the table of
       allowed changes), the pin owner confirmed, then the GRANT (H3): the continuing follower is
       attached; anything that does not hold falls back to the existing rebuild / discard-before-copy.
    6. RESTART (`resume`): at every ledger state, with the old master's own reading: continue, take the
       P0 back (before the fence only), keep the fence (never release), or fall back. Never a second
       master: no action of any state releases the old master.

  INERT. `Limits.shipped` is not reviewed, so `markDecision` with it always says `limitsNotApproved`;
  nothing in the operator ever sets a mark. The unit checks hand the decisions a table of their own.
-/
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverWindowProto
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperator.StateMachine.LeftCopy
import FlareOperator.StateMachine.LeftDigest

namespace FlareOperator.LeftContinuation

open FlareOperator.LeftCopy
open FlareOperator.Handover (Entry Phase)
open FlareOperator.HandoverDrive (safeArg statLine historyResult)
open FlareOperator.Crypto (toHex fromHex?)

-- ═══════════════════════════════════════════════════════════════════════
-- 1. the lines
-- ═══════════════════════════════════════════════════════════════════════

/-- Every identifier the continuation puts on a flared line. -/
def _root_.FlareOperator.LeftCopy.LeftCopy.safe (l : LeftCopy) : Bool :=
  safeArg l.hid && safeArg l.fromEpoch && safeArg l.leftCopyId && safeArg l.leftMasterId
    && safeArg l.leftIncarnation && safeArg l.succMasterId && safeArg l.succIncarnation
    && safeArg l.succCopyId && l.gen > 0 && l.leaderEpoch > 0

/-- P0 (design 4.1), sent to the old master before the window's fence: its copy_state becomes
    `left_pending` and its marker `pending`, in one step, before L is decided. -/
def leftPendingCmd (l : LeftCopy) : String :=
  s!"history left_pending {l.hid} {l.gen} {l.partition} {l.leaderEpoch} {l.mapVersion} {l.fromEpoch} {l.leftCopyId} {l.leftMasterId} {l.leftIncarnation} {l.succMasterId} {l.succIncarnation} {l.succCopyId}"

/-- The marked `fence_report` (F1..F5: the write gate, L, the durable marker, only then the answer). -/
def fenceReportMarkedCmd (l : LeftCopy) (v1 waitMs : Nat) : String :=
  s!"history fence_report {l.hid} {l.gen} {l.partition} {v1} {waitMs} marked {l.leaderEpoch} {l.mapVersion} {l.fromEpoch} {l.leftCopyId} {l.leftMasterId} {l.leftIncarnation} {l.succMasterId} {l.succIncarnation} {l.succCopyId}"

/-- Takes P0 back; it exists for a window that ended BEFORE the fence only. -/
def leftPendingCancelCmd (hid : String) (gen : Nat) : String := s!"history left_pending_cancel {hid} {gen}"

/-- Releases the old master's WAL pin owner on the successor. -/
def pinReleaseLeftCmd (hid copyId : String) : String := s!"wal_pin release {hid} left:{copyId}"

/-- What P0 answered. `pending` / `already` is the only success; anything else is a failure and the
    window runs unmarked (the P0 that may have been half done is taken back). -/
inductive P0Res where
  | ok
  | refused (why : String)
  | unreadable
  deriving Repr, BEq

def p0Res (reply : Option String) : P0Res :=
  match reply.bind historyResult with
  | some "pending" => .ok
  | some "already" => .ok
  | some w => .refused w
  | none => .unreadable

/-- P0 counts as CONFIRMED only when the old master's own stats show what P0 is supposed to have made:
    the marker `pending <hid>` and the copy_state `left_pending`. The reply alone does not count. -/
def p0Confirmed (l : LeftCopy) (stats : Option String) : Bool :=
  match stats with
  | none => false
  | some out =>
    statLine out "left_guard_marker" == some s!"pending {l.hid}"
      && statLine out "left_guard_copy_state" == some "left_pending"
      && statLine out "left_guard" == some "ok"

/-- What `left_pending_cancel` answered. -/
inductive CancelRes where
  /-- the record is back to `serving` (or it already was) -/
  | done
  /-- the fence was begun: nothing is undone any more (R-NR) -/
  | fenceStarted
  /-- another window's marker is there, or the copy is not in a state that says anything about this
      one: no claim is made about it -/
  | otherWindow
  | refused (why : String)
  | unreadable
  deriving Repr, BEq

def cancelRes (reply : Option String) : CancelRes :=
  match reply.bind historyResult with
  | some "cancelled" => .done
  | some "already" => .done
  | some "refused:fence_started" => .fenceStarted
  | some "refused:other_window" => .otherWindow
  | some w => .refused w
  | none => .unreadable

/-- The marked fence report's answer: it must say the marker is durable (F4 before F5). -/
def markerDurable (reply : String) : Bool := statLine reply "fence_marker_durable" == some "1"

-- ═══════════════════════════════════════════════════════════════════════
-- 2. the mark
-- ═══════════════════════════════════════════════════════════════════════

/-- Everything the mark decision reads (all of it the operator's own reads, taken before the window). -/
structure MarkInputs where
  /-- the window sequence is on, a generation is won (> 0) and the lease's generation is read (> 0) -/
  windowOn : Bool
  gen : Nat
  leaderEpoch : Nat
  /-- the live map's version at H0 (d01 binds it) -/
  mapVersion : Nat
  hid : String
  partition : Nat
  /-- the old master's `master_id|incarnation|epoch` as the window records it (`WindowProto.Pre`) -/
  oldMasterId : String
  oldIncarnation : String
  oldEpoch : String
  /-- the old master's stats: `left_guard` (the capability: a flared with the guard), `rocksdb_copy_id`,
      `rocksdb_copy_identity_consistent` -/
  oldGuard : Option String
  oldCopyId : Option String
  oldCopyConsistent : Option Bool
  /-- the successor's: the same capability key, its binding, and its WAL pin (`wal_pin_state`) -/
  succGuard : Option String
  succMasterId : Option String
  succIncarnation : Option String
  succCopyId : Option String
  succPinState : Option String
  /-- the successor's pod, process and copy are still the entry's recorded binding -/
  succBindingHolds : Bool
  deriving Repr, Inhabited

/-- Why a window is NOT marked. In the order the checks are made; the first failing one is the answer. -/
inductive MarkFail where
  | limitsNotApproved (why : String)
  | notWindow
  | leaseGenerationMissing
  | oldNotCapable
  | succNotCapable
  | oldCopyIdMissing
  | oldCopyInconsistent
  | oldBindingIncomplete
  | succBindingIncomplete
  | succBindingChanged
  | lineageDiffers
  | succPinBusy
  | unsafeArgument
  deriving Repr, BEq

def MarkFail.label : MarkFail → String
  | .limitsNotApproved w => s!"the constants table is not approved ({w})"
  | .notWindow => "not a window handover"
  | .leaseGenerationMissing => "the lease's generation is unreadable"
  | .oldNotCapable => "the old master does not report the old master guard"
  | .succNotCapable => "the successor does not report the old master guard"
  | .oldCopyIdMissing => "the old master reports no copy id"
  | .oldCopyInconsistent => "the old master's copy identity records disagree"
  | .oldBindingIncomplete => "the old master's identity is incomplete"
  | .succBindingIncomplete => "the successor's identity (master_id, incarnation, copy id) is incomplete"
  | .succBindingChanged => "the successor's pod, process or copy is not the one the entry recorded"
  | .lineageDiffers => "the successor does not share the old master's master_id"
  | .succPinBusy => "the successor already holds a WAL pin"
  | .unsafeArgument => "an identifier is not safe to put on a flared line"

private def guardOk (g : Option String) : Bool := g == some "ok"

/-- THE MARK DECISION. `limits` is the constants table (production: `Limits.shipped`, which is not
    approved; the unit checks pass their own). `ok` = every precondition holds and the ledger record
    is born `eligible` (P0 not sent yet). -/
def markDecision (limits : Limits) (i : MarkInputs) : Except MarkFail LeftCopy :=
  if let some why := limits.invalidWhy then .error (.limitsNotApproved why)
  else if !i.windowOn || i.gen == 0 then .error .notWindow
  else if i.leaderEpoch == 0 then .error .leaseGenerationMissing
  else if !guardOk i.oldGuard then .error .oldNotCapable
  else if !guardOk i.succGuard then .error .succNotCapable
  else match i.oldCopyId with
    | none => .error .oldCopyIdMissing
    | some oc =>
    if oc.isEmpty || oc == "-" then .error .oldCopyIdMissing
    else if i.oldCopyConsistent != some true then .error .oldCopyInconsistent
    else if i.oldMasterId.isEmpty || i.oldIncarnation.isEmpty || i.oldEpoch.isEmpty then .error .oldBindingIncomplete
    else match i.succMasterId, i.succIncarnation, i.succCopyId with
      | some sm, some si, some sc =>
        if sm.isEmpty || si.isEmpty || sc.isEmpty || sm == "-" || si == "-" || sc == "-" then .error .succBindingIncomplete
        else if !i.succBindingHolds then .error .succBindingChanged
        else if sm != i.oldMasterId then .error .lineageDiffers
        else if i.succPinState != some "none" then .error .succPinBusy
        else
          let l : LeftCopy :=
            { hid := i.hid, partition := i.partition, gen := i.gen, leaderEpoch := i.leaderEpoch,
              mapVersion := i.mapVersion, fromEpoch := i.oldEpoch, leftCopyId := oc,
              leftMasterId := i.oldMasterId, leftIncarnation := i.oldIncarnation,
              succMasterId := sm, succIncarnation := si, succCopyId := sc }
          if l.safe then .ok l else .error .unsafeArgument
      | _, _, _ => .error .succBindingIncomplete

/-- The window carries the mark: a record for THIS handover id that is still going on. A fresh window
    (another hid, `windowReHandover`) never does, whatever record the entry still holds. -/
def marked (e : Entry) : Bool :=
  match e.leftCopy with
  | some l => l.hid == e.hid && l.state.live
  | none => false

/-- The record exists for this hid and the fence point is recorded, in whatever state it ended. -/
def fenceRecorded (e : Entry) : Bool :=
  match e.leftCopy with
  | some l => l.hid == e.hid && l.fenceIntent
  | none => false

/-- The entry after P0 was confirmed: the record is attached, `p0`. -/
def withP0 (e : Entry) (l : LeftCopy) : Entry := { e with leftCopy := some { l with state := .p0 } }

/-- A window of the entry may go on to its fence point only with a confirmed P0 (or no mark at all). -/
def mayRecordFence (e : Entry) : Bool :=
  match e.leftCopy with
  | none => true
  | some l => l.hid != e.hid || l.state == .p0

/-- THE FENCE POINT: the demoting entry's write. From the write on the old master may be fenced, so
    the record says so (`fenceIntent`) before V1 can leave. An entry that is not marked is unchanged. -/
def atFencePoint (e : Entry) : Entry :=
  match e.leftCopy with
  | some l =>
    if l.hid == e.hid && l.state == .p0 then { e with leftCopy := some { l with state := .fenced, fenceIntent := true } }
    else e
  | none => e

-- ═══════════════════════════════════════════════════════════════════════
-- 3. R-NR: no V1' after the fence point, an abort ends fenced
-- ═══════════════════════════════════════════════════════════════════════

/-- V1' (and any other release) must never be sent for this entry: the fence point is recorded for
    this window (R-NR1). The conservative reading includes an entry whose V1 was already sent. -/
def noRelease (e : Entry) : Bool :=
  match e.leftCopy with
  | some l => l.hid == e.hid && (l.fenceIntent || (l.state != .cancelled && l.state != .eligible && l.state != .p0 && e.v1.isSome))
  | none => false

/-- The rollback guard of every path that can send V1'. An unmarked window (or one before its fence
    point) is exactly `Handover.rollbackGuard`. A window after its fence point never gets `.send`: a
    live old master is "handed over again" (R-NR3 iv: discard the successor's record, a fresh window
    or halt; the old master stays fenced), one that is not listed is held as before. -/
def guardRollback (e : Entry) (listed terminating : Bool) : Handover.RollbackGuard :=
  if !noRelease e then Handover.rollbackGuard e listed terminating
  else if !Handover.rollbackDue e then .send
  else if !listed then .hold
  else .reHandover

/-- The entry after a window ended after its fence point: no V1' ever, the record says so (R-NR3 iii). -/
def afterFenceAbort (e : Entry) (why : String) : Entry :=
  match e.leftCopy with
  | some l =>
    if l.hid == e.hid && l.state.live then
      { e with leftCopy := some { l with state := .abortedAfterFence, fenceIntent := true }, reason := s!"{e.reason}{if e.reason.isEmpty then "" else "; "}{why}" }
    else e
  | none => e

/-- Keys the operator keeps out of assignment: an old master whose window ended after the fence
    (it stays fenced, R-NR3 v) while that entry is kept. Added to the held keys of the pass. -/
def leftFencedKeys (l : Handover.Ledger) : List String :=
  (l.entries.filter fun e => match e.leftCopy with
      | some lc => lc.hid == e.hid && (lc.state == .abortedAfterFence || (lc.fenceIntent && (match lc.state with | .fallback _ => true | _ => false)))
      | none => false).map (·.oldMaster)

/-- The state word of a `left_guard` stat. flared prints `<state>` alone for a copy that is ok and `<state>:<why>` for the rest
    (`fenced:fenced`, `hold:hold:no_grant`, `broken:<why>`): the state is what stands before the first colon. -/
def guardWord (guardStat : String) : String := (guardStat.splitOn ":").headD guardStat

/-- The old master's `left_guard` states that say it is (being) fenced or broken: it is not a
    promotion candidate, whatever the ledger says (the flared side refuses it too). The word is compared, not the whole
    string: a real flared reports `fenced:fenced`, and a test against the bare word alone would let a fenced old master through. -/
def leftGuardForbids (guardStat : String) : Bool :=
  let w := guardWord guardStat
  w == "fenced" || w == "undecided" || w == "hold" || w == "broken" || w == "unknown"

/-- `PromotionEvidence.classify`, then the old master guard: a copy that reports it is fenced is
    forbidden as a promotion candidate (R-NR on the operator's side). A reply without the key (an
    older flared, every unmarked world) is judged exactly as before. -/
def classifyGuarded (reply : Option String) (o : PromotionEvidence.Observed) : PromotionEvidence.Class :=
  let cls := PromotionEvidence.classify reply o
  match reply.bind (statLine · "left_guard") with
  | some g => if leftGuardForbids g then .forbidden s!"old master guard: {g} (R-NR: a fenced old master is never promoted)" else cls
  | none => cls

-- ═══════════════════════════════════════════════════════════════════════
-- 3b. before the fence point: the cancel
-- ═══════════════════════════════════════════════════════════════════════

/-- The P0 record is to be taken back: the record exists, the fence point was never recorded, and the
    window is over (aborted, abandoned, replaced by another hid) or never got to its fence point. -/
def cancelDue (e : Entry) : Bool :=
  match e.leftCopy with
  | some l => !l.fenceIntent && (l.state == .eligible || l.state == .p0) && l.state.live
      && (e.phase == .aborted || e.phase == .done || l.hid != e.hid)
  | none => false

/-- A cancel that has to be sent although the entry lost the record (the write that would have stored
    it failed): by the record's own binding. -/
def cancelFor (l : LeftCopy) : String := leftPendingCancelCmd l.hid l.gen

/-- The entry after the cancel's answer. `fenceStarted` is the old master telling that the fence was
    begun after all: the record turns into `abortedAfterFence` (nothing is undone, R-NR). -/
def afterCancel (e : Entry) (r : CancelRes) : Entry :=
  match e.leftCopy with
  | some l =>
    match r with
    | .done | .otherWindow => { e with leftCopy := some { l with state := .cancelled } }
    | .fenceStarted => { e with leftCopy := some { l with state := .abortedAfterFence, fenceIntent := true } }
    | .refused _ | .unreadable => e
  | none => e

/-- A P0 marker of another handover id on the old master, with no ledger entry of this partition that
    names it: the window that wrote it never recorded its fence point (the operator died after P0).
    The cancel of that hid heals it (the next marked window's P0 would overwrite it as well). -/
def orphanP0 (oldStats : Option String) (ledgerHids : List String) : Option String :=
  match oldStats.bind (statLine · "left_guard_marker") with
  | some m =>
    match m.splitOn " " with
    | ["pending", hid] => if ledgerHids.contains hid then none else some hid
    | _ => none
  | none => none

-- ═══════════════════════════════════════════════════════════════════════
-- 4. d01 from the operator's own reads, and the marked seal
-- ═══════════════════════════════════════════════════════════════════════

/-- d01's items (3.1.1) as the operator knows them: the record's H0 binding and L. -/
def d01Items (l : LeftCopy) (lastLsn : Nat) : LeftDigest.D01 :=
  { hid := l.hid, partition := l.partition, gen := l.gen, leaderEpoch := l.leaderEpoch,
    mapVersion := l.mapVersion, fromEpoch := l.fromEpoch, lastLsn, leftCopyId := l.leftCopyId,
    leftMasterId := l.leftMasterId, leftIncarnation := l.leftIncarnation, succMasterId := l.succMasterId,
    succIncarnation := l.succIncarnation, succCopyId := l.succCopyId }

/-- What the seal of a window carries for the continuation. `unmarked why`: the successor is sealed the
    ordinary way (a v1 record, the old master is not continued — it stays fenced and is rebuilt on
    approval). -/
inductive SealPlan where
  | marked (leftCopyId : String) (mapVersion : Nat) (d01 : String)
  | unmarked (why : String)
  deriving Repr, BEq

/-- The seal plan after the marked `fence_report` answered `rep`. d01 is recomputed from the operator's
    own reads; the report's identity must be the bound old master's. -/
def sealPlan (e : Entry) (rep : WindowProto.FenceRep) (markerIsDurable : Bool) : SealPlan :=
  match e.leftCopy with
  | none => .unmarked "no mark"
  | some l =>
    if l.hid != e.hid || l.state != .fenced then .unmarked "the record is not in the fenced state"
    else if !markerIsDurable then .unmarked "the fence report does not say the marker is durable"
    else if rep.masterId != l.leftMasterId then .unmarked "the fence report's master_id is not the bound old master's"
    else if rep.incarnation != l.leftIncarnation then .unmarked "the fence report's incarnation is not the bound old master's"
    else if rep.epoch != l.fromEpoch then .unmarked "the fence report's epoch is not E"
    else if rep.latestSeq == 0 then .unmarked "L is 0"
    else .marked l.leftCopyId l.mapVersion (d01Items l rep.latestSeq).hex

/-- The entry after the marked fence report: L and d01 are recorded. (A seal that is then plain
    leaves the record in `fallback`.) -/
def afterFenceReport (e : Entry) (rep : WindowProto.FenceRep) (p : SealPlan) : Entry :=
  match e.leftCopy, p with
  | some l, .marked _ _ d01 => { e with leftCopy := some { l with lastLsn := some rep.latestSeq, d01 } }
  | some l, .unmarked why => { e with leftCopy := some { l with state := .fallback s!"seal:{why}", lastLsn := some rep.latestSeq } }
  | none, _ => e

/-- The successor's answer to a marked seal: the continuation's own refusal means the successor
    recomputed d01 from raw items and did not agree (`refused:d01_mismatch`), which is a fallback of
    the CONTINUATION (the window itself rolls back as any refused seal does). -/
def sealRefusedByD01 (reply : Option String) : Bool :=
  match reply.bind historyResult with
  | some w => w.startsWith "refused:d01" || w.startsWith "refused:left_" || w == "refused:chain_broken"
  | none => false

/-- The entry after the successor sealed with the marked arguments. -/
def afterSealed (e : Entry) : Entry :=
  match e.leftCopy with
  | some l => if l.state == .fenced && l.d01 != "" then { e with leftCopy := some { l with state := .sealed } } else e
  | none => e

-- ═══════════════════════════════════════════════════════════════════════
-- 5. the successor's record, the pin owner, the grant
-- ═══════════════════════════════════════════════════════════════════════

/-- The record v2 as `repl_continuation` prints it (`CONTINUATION v1 … completed [follower <inc>] v2 <partition>
    <gen> <left_copy_id> <copy_id'> <committed_at_ms> <prev_digest> <d2>`). -/
structure Rec where
  hid : String
  fromEpoch : String
  toEpoch : String
  seq : Nat
  leftMasterId : String
  leftIncarnation : String
  masterId : String
  incarnation : String
  lastLsn : Nat
  caughtUp : Bool
  leaderEpoch : Nat
  mapVersion : Nat
  completed : Bool
  partition : Nat
  gen : Nat
  leftCopyId : String
  copyId : String
  committedAtMs : Nat
  prevDigest : String
  d2 : String
  deriving Repr, BEq

/-- The record line (after `CONTINUATION `). `none` = not a v2 record (a v1 record: the old master is
    not continued) or malformed. -/
def parseRecord (line : String) : Option Rec :=
  let t := (line.splitOn " ").filter (· != "")
  match t with
  | "v1" :: hid :: fromE :: toE :: seq :: lm :: li :: mid :: inc :: l :: cu :: le :: mv :: comp :: rest =>
    let rest := match rest with | "follower" :: _ :: r => r | r => r
    match rest with
    | ["v2", part, gen, lcid, cid, at_, prev, d2] => do
      pure { hid, fromEpoch := fromE, toEpoch := toE, seq := ← seq.toNat?, leftMasterId := lm, leftIncarnation := li,
             masterId := mid, incarnation := inc, lastLsn := ← l.toNat?, caughtUp := cu == "1",
             leaderEpoch := ← le.toNat?, mapVersion := ← mv.toNat?, completed := comp == "completed",
             partition := ← part.toNat?, gen := ← gen.toNat?, leftCopyId := lcid, copyId := cid,
             committedAtMs := ← at_.toNat?, prevDigest := prev, d2 }
    | _ => none
  | _ => none

/-- The record line of a probe reply (`CONTINUATION <record>`). -/
def recordLineOf (reply : String) : Option String :=
  (reply.splitOn "\n").findSome? fun l =>
    let t := (l.replace "\r" "").trim
    if t.startsWith "CONTINUATION " then some (t.drop "CONTINUATION ".length) else none

/-- d2 recomputed from the record's own raw items (3.1.1: nothing is taken from the digest it carries). -/
def Rec.d2Items (r : Rec) : Option LeftDigest.D2 := do
  let d01 ← fromHex? r.prevDigest
  if d01.size != 32 then none
  pure { d01, hid := r.hid, partition := r.partition, gen := r.gen, leaderEpoch := r.leaderEpoch,
         fromEpoch := r.fromEpoch, lastLsn := r.lastLsn, leftCopyId := r.leftCopyId,
         leftMasterId := r.leftMasterId, leftIncarnation := r.leftIncarnation, toEpoch := r.toEpoch,
         seq := r.seq, caughtUp := r.caughtUp, completed := r.completed, masterId := r.masterId,
         incarnation := r.incarnation, copyId := r.copyId, mapVersionC := r.mapVersion,
         committedAtMs := r.committedAtMs }

def Rec.d2Hex? (r : Rec) : Option String := r.d2Items.map (·.hex)

/-- What the operator checks of the record before a grant: R-D1 (every re-stated item against the
    ledger, item by item), R-D2 (d01 recomputed), R-D3 (the table of changes the commit may make), R-D4
    (d2 recomputed over the whole record). `liveVersion` = the live map's version, `notBeforeMs` = the
    handover's own start on flared's clock, `nowMs` = flared's clock now. `Except` carries the reason
    (`h2_field_mismatch:<item>` is the design's name). -/
def checkRecord (l : LeftCopy) (limits : Limits) (liveVersion notBeforeMs nowMs : Nat) (r : Rec) : Except String Unit :=
  let mm := fun (item : String) => Except.error s!"h2_field_mismatch:{item}"
  if r.hid != l.hid then mm "hid"
  else if r.partition != l.partition then mm "partition"
  else if r.gen != l.gen then mm "gen"
  else if r.leaderEpoch != l.leaderEpoch then mm "leader_epoch"
  else if r.fromEpoch != l.fromEpoch then mm "from_epoch"
  else if some r.lastLsn != l.lastLsn then mm "last_lsn"
  else if r.leftCopyId != l.leftCopyId then mm "left_copy_id"
  else if r.leftMasterId != l.leftMasterId then mm "left_master_id"
  else if r.leftIncarnation != l.leftIncarnation then mm "left_incarnation"
  else if r.masterId != l.succMasterId then mm "master_id"
  else if r.incarnation != l.succIncarnation then mm "incarnation"
  else if r.copyId != l.succCopyId then mm "copy_id"
  else if r.prevDigest != l.d01 then .error "chain_broken:d01"
  else match r.lastLsn, (d01Items l r.lastLsn).hex == r.prevDigest, r.d2Hex? with
    | _, false, _ => .error "chain_broken:d01_recompute"
    | _, _, none => .error "chain_broken:d2_unreadable"
    | _, _, some d2 =>
      if d2 != r.d2 then .error "chain_broken:d2"
      else if !r.completed then .error "not_completed"
      else if !r.caughtUp then .error "not_caught_up"
      else if r.seq == 0 || r.lastLsn == 0 then .error "bad_record"
      else if r.toEpoch.isEmpty || r.toEpoch == r.fromEpoch then .error "bad_record:epochs"
      else if (!l.toEpoch.isEmpty) && r.toEpoch != l.toEpoch then mm "to_epoch"
      else if r.mapVersion < l.mapVersion || r.mapVersion > liveVersion then mm "map_version_c"
      else if r.committedAtMs < notBeforeMs || r.committedAtMs > nowMs + limits.clockSkewMs then mm "committed_at_ms"
      else .ok ()

/-- The successor's `stats` say the old master's WAL pin owner is taken on this hid and copy id
    (`wal_pin_left_owner`, `wal_pin_left_hid`), and not lost. -/
def pinOwnerTaken (l : LeftCopy) (succStats : Option String) : Bool :=
  match succStats with
  | none => false
  | some out =>
    statLine out "wal_pin_left_owner" == some l.leftCopyId && statLine out "wal_pin_left_hid" == some l.hid
      && (statLine out "wal_pin_left_lost").getD "0" == "0"

/-- The entry after the record was read back and held up: E', S, d2 are recorded. -/
def afterRecorded (e : Entry) (r : Rec) : Entry :=
  match e.leftCopy with
  | some l =>
    { e with leftCopy := some { l with state := .recorded, toEpoch := r.toEpoch, seq := some r.seq, d2 := r.d2,
                                       committedAtMs := r.committedAtMs, mapVersionC := r.mapVersion } }
  | none => e

/-- The old master's own reading, once it was re-created: what it says of itself. `guard` is the state WORD (`guardWord`). -/
structure OldObs where
  copyId : Option String
  copyConsistent : Option Bool
  guard : Option String
  marker : Option String
  latest : Option Nat
  /-- the map assigns it Master of this partition (it must never be) -/
  assignedMaster : Bool
  deriving Repr, Inhabited

/-- What the grant decision is given. -/
structure GrantInputs where
  nowMs : Nat
  /-- the lease's generation and the live map version now -/
  leaderEpoch : Nat
  mapVersion : Nat
  /-- the successor still is E', the same process and copy (a fresh read of it) -/
  succEpoch : Option String
  succMasterId : Option String
  succIncarnation : Option String
  succCopyId : Option String
  succStats : Option String
  old : OldObs
  deriving Repr, Inhabited

/-- Every way the continuation ends in the existing path. Each is a fallback: the old master is not
    attached; it is rebuilt / discarded before copy as today (a fenced copy only on approval). -/
inductive GrantNo where
  | notRecorded
  | oldCopyChanged
  | oldGuardNotFenced
  | oldAssignedMaster
  | succChanged
  | pinOwnerMissing
  | leaderEpochChanged
  | mapVersionBehind
  | latestNotL
  | expired
  deriving Repr, BEq

def GrantNo.label : GrantNo → String
  | .notRecorded => "the record is not verified"
  | .oldCopyChanged => "the old master's copy id is not the bound one"
  | .oldGuardNotFenced => "the old master does not report itself fenced"
  | .oldAssignedMaster => "the map assigns the old master as Master"
  | .succChanged => "the successor is not E' / the same process and copy"
  | .pinOwnerMissing => "the successor does not hold the old master's pin owner"
  | .leaderEpochChanged => "the lease's generation changed"
  | .mapVersionBehind => "the map moved behind the record"
  | .latestNotL => "the old master's latest sequence is not L"
  | .expired => "past the rejoin bound"

inductive Grant where
  /-- the grant (H3): id, `dg` (hex), the expiry on flared's clock, the map version it was issued under -/
  | issue (id dg : String) (expiresMs mapVersion : Nat)
  /-- not yet: the old master has not been re-created / is not reading yet -/
  | wait (why : String)
  /-- the continuation ends here; the existing rebuild applies -/
  | fallback (why : GrantNo)
  deriving Repr, BEq

/-- THE GRANT DECISION (design 3.5, 6). Every mismatch is a fallback; nothing is guessed. A grant is for
    one record, one lease generation and one map version, and has a lifetime. -/
def grantDecision (limits : Limits) (l : LeftCopy) (g : GrantInputs) : Grant :=
  if l.state != .recorded then .fallback .notRecorded
  else if g.nowMs > l.committedAtMs + limits.leftRejoinMaxMs then .fallback .expired
  else if g.leaderEpoch != l.leaderEpoch then .fallback .leaderEpochChanged
  else if g.mapVersion < l.mapVersionC then .fallback .mapVersionBehind
  else if g.succEpoch != some l.toEpoch || g.succMasterId != some l.succMasterId
      || g.succIncarnation != some l.succIncarnation || g.succCopyId != some l.succCopyId then .fallback .succChanged
  else if !pinOwnerTaken l g.succStats then .fallback .pinOwnerMissing
  else match g.old.copyId with
    | none => .wait "the old master's copy id is not readable yet"
    | some c =>
    if c != l.leftCopyId then .fallback .oldCopyChanged
    else if g.old.assignedMaster then .fallback .oldAssignedMaster
    else if g.old.guard.isNone then .wait "the old master is not reading yet"
    else if !(g.old.guard == some "fenced") then .fallback .oldGuardNotFenced
    else if g.old.latest != l.lastLsn then .fallback .latestNotL
    else
      let id := s!"{l.hid}:{g.leaderEpoch}:{g.mapVersion}"
      match l.d2.isEmpty, fromHexOpt l.d2 with
      | true, _ => .fallback .notRecorded
      | _, none => .fallback .notRecorded
      | _, some d2 =>
        let expires := Nat.min (g.nowMs + limits.grantTtlMs) (l.committedAtMs + limits.leftRejoinMaxMs)
        let dg : LeftDigest.Dg := { d2, grantId := id, leaderEpoch := g.leaderEpoch, mapVersion := g.mapVersion,
                                    expiresMs := expires, leftCopyId := l.leftCopyId, hid := l.hid }
        .issue id dg.hex expires g.mapVersion
where
  fromHexOpt (s : String) : Option ByteArray := (fromHex? s).bind fun b => if b.size == 32 then some b else none

/-- The entry after the grant decision. -/
def afterGrant (e : Entry) (g : Grant) : Entry :=
  match e.leftCopy with
  | some l =>
    match g with
    | .issue id dg exp mv => { e with leftCopy := some { l with state := .granted, grantId := id, dg, grantExpiresMs := exp, grantMapVersion := mv } }
    | .fallback why => { e with leftCopy := some { l with state := .fallback why.label } }
    | .wait _ => e
  | none => e

/-- The grant line flared reads. (The flared command is stage 3's; the line is fixed here so the
    ledger's `dg` is what the old master recomputes.) -/
def leftRejoinGrantCmd (l : LeftCopy) : String :=
  s!"history left_rejoin_grant {l.hid} {l.gen} {l.grantId} {l.d2} {l.dg} {l.grantExpiresMs} {l.leaderEpoch} {l.grantMapVersion} {l.leftCopyId}"

-- ═══════════════════════════════════════════════════════════════════════
-- 6. restart of the operator at each step
-- ═══════════════════════════════════════════════════════════════════════

/-- What a restarted operator finds of the old master's own (stats) reading, plus whether the ledger
    still holds the entry. -/
structure ResumeObs where
  /-- the old master's copy id and guard now (none = unreadable) -/
  oldCopyId : Option String
  oldGuard : Option String
  /-- the entry is still running (a window phase before done / aborted) -/
  entryRunning : Bool
  deriving Repr, Inhabited

/-- What the restarted operator does with a record. `keepFenced` is the ordinary window recovery
    (`WindowProto.recover`) under the V1' guard: it never releases the old master. -/
inductive Resume where
  | proceed
  | cancelP0
  | keepFenced
  | fallback (why : String)
  | done
  deriving Repr, BEq

/-- THE RESUME DECISION. No result releases the old master (there is none that does: the only action
    that undoes anything is `cancelP0`, and only while the fence point was never recorded). -/
def resume (l : LeftCopy) (o : ResumeObs) : Resume :=
  match l.state with
  | .cancelled | .caughtUp => .done
  | .abortedAfterFence => .keepFenced
  | .fallback _ => if l.fenceIntent then .keepFenced else .done
  | .eligible | .p0 =>
    if l.fenceIntent then .keepFenced
    else if o.entryRunning then .proceed
    else .cancelP0
  | .fenced | .sealed | .recorded | .granted | .installed =>
    -- from the fence point on: the copy must still be the bound one, else the continuation ends
    if !l.fenceIntent then .fallback "the record is past the fence without a fence point"
    else match o.oldCopyId with
      | some c => if c != l.leftCopyId then .fallback "the old master's copy id is not the bound one" else .keepFenced
      | none => .keepFenced

/-- A ledger entry that has ended (`done`) is kept while its continuation goes on: the record is still to be read back
    (`sealed`), then the grant and the follower's catch-up live in it (`recorded` / `granted` / `installed`); every other ended
    entry is dropped as before. -/
def keepAfterDone (e : Entry) : Bool :=
  match e.leftCopy with
  | some l => e.phase == .done && l.hid == e.hid
      && (l.state == .sealed || l.state == .recorded || l.state == .granted || l.state == .installed)
  | none => false

-- ═══════════════════════════════════════════════════════════════════════
-- 7. stage 3: the decisions of the I/O steps (Operator/LeftIo.lean sends, reads and writes the ledger)
-- ═══════════════════════════════════════════════════════════════════════

/-- The successor's probe (design 6): its identity, the record it committed for the window and the first batch above S.
    `copy` asks flared for the two extra lines (`COPY`, `REASON`). -/
def probeCmd (fromEpoch : String) : String := s!"repl_continuation {fromEpoch} copy"

structure Probe where
  epoch : String
  latest : Nat
  incarnation : String
  masterId : String
  copyId : String
  /-- `continued` only after a continuation commit -/
  reason : String
  /-- the v2 record, when the reply carried one that parses -/
  record : Option Rec
  /-- when there is none: what the reply said (`absent`, `stale`, `other_from_epoch`, `unreadable`, `v1`) -/
  recordWhy : String
  nextBase : Option Nat
  deriving Repr, BEq

private def cleanLines (reply : String) : List String :=
  (reply.splitOn "\n").map (fun l => (l.replace "\r" "").trim) |>.filter (· != "")

/-- A whole probe reply: EPOCH, COPY, REASON and CONTINUATION are all required (a reply from a flared that does not know `copy` has no
    COPY / REASON line and is not taken: the old master is then not continued). -/
def parseProbe (reply : String) : Option Probe := do
  let ls := cleanLines reply
  let epochL ← ls.find? (·.startsWith "EPOCH ")
  let copyL ← ls.find? (·.startsWith "COPY ")
  let reasonL ← ls.find? (·.startsWith "REASON ")
  let contL ← ls.find? (·.startsWith "CONTINUATION ")
  match epochL.splitOn " ", copyL.splitOn " ", reasonL.splitOn " " with
  | ["EPOCH", e, lat, inc, mid], ["COPY", c], ["REASON", r] =>
    let latest ← lat.toNat?
    let text := contL.drop "CONTINUATION ".length
    let (record, why) : Option Rec × String :=
      if text.startsWith "none" then (none, ((text.splitOn " ").getD 1 "absent"))
      else match parseRecord text with
        | some rc => (some rc, "")
        | none => (none, if text.startsWith "v1 " && !(text.splitOn " ").contains "v2" then "v1" else "unreadable")
    let next := (ls.find? (·.startsWith "NEXT ")).bind fun l => (l.drop 5).trim.toNat?
    pure { epoch := e, latest, incarnation := inc, masterId := mid, copyId := c, reason := r, record, recordWhy := why, nextBase := next }
  | _, _, _ => none

/-- What the record step decides after it read the successor. -/
inductive RecordRes where
  /-- the record held up (R-D1..R-D4) and the pin owner is taken: the entry is `recorded` -/
  | recorded (r : Rec)
  /-- nothing decided (not readable yet, or the record is not there yet): asked again -/
  | wait (why : String)
  /-- the continuation ends here; the existing rebuild applies -/
  | fallback (why : String)
  deriving Repr, BEq

/-- THE RECORD STEP (design 3.1.2, R-D1..R-D4 on the operator's side, and 7.2's pin owner). `toEpoch` is the E' the seal returned (the
    entry's). Anything that is not exactly the window's own record, from exactly the successor the window bound, ends the continuation. -/
def recordDecision (limits : Limits) (l : LeftCopy) (toEpoch : String) (liveVersion notBeforeMs nowMs : Nat)
    (succStats : Option String) (probe : Option Probe) : RecordRes :=
  match probe with
  | none => .wait "the successor's probe is not readable"
  | some p =>
    if p.epoch != toEpoch then .fallback s!"the successor is at {p.epoch}, not at E' {toEpoch}"
    else if p.masterId != l.succMasterId || p.incarnation != l.succIncarnation || p.copyId != l.succCopyId then
      .fallback "the successor's master_id, incarnation or copy id is not the one the window bound"
    else if p.reason != "continued" then .fallback s!"the successor's epoch did not come from a continuation ({p.reason})"
    else match p.record with
      | none => if p.recordWhy == "absent" || p.recordWhy == "unreadable" then .wait s!"the successor has no readable record ({p.recordWhy})"
                else .fallback s!"the successor's record is not this window's v2 record ({p.recordWhy})"
      | some r =>
        match checkRecord l limits liveVersion notBeforeMs nowMs r with
        | .error why => .fallback why
        | .ok _ => if !pinOwnerTaken l succStats then .fallback "the successor does not hold the old master's WAL pin owner" else .recorded r

/-- The old master's reading for the grant decision, from its `stats`. A `none` stats is an old master that is not readable yet. -/
def oldObsOf (stats : Option String) (assignedMaster : Bool) : OldObs :=
  { copyId := stats.bind (statLine · "rocksdb_copy_id"),
    copyConsistent := (stats.bind (statLine · "rocksdb_copy_identity_consistent")).map (· == "1"),
    guard := (stats.bind (statLine · "left_guard")).map guardWord,
    marker := stats.bind (statLine · "left_guard_marker"),
    latest := (stats.bind (statLine · "rocksdb_latest_sequence_number")).bind (·.toNat?),
    assignedMaster }

/-- The grant decision's inputs from this tick's reads. `succ` is the successor's probe (its identity now), `succStats` its stats. -/
def grantInputsOf (nowMs leaderEpoch mapVersion : Nat) (succ : Option Probe) (succStats : Option String) (old : OldObs) : GrantInputs :=
  { nowMs, leaderEpoch, mapVersion, succEpoch := succ.map (·.epoch), succMasterId := succ.map (·.masterId),
    succIncarnation := succ.map (·.incarnation), succCopyId := succ.map (·.copyId), succStats, old }

/-- The grant line to the old master: the entry's own, sent after the entry that says `granted` was written. -/
def sendGrantCmd (l : LeftCopy) : String := leftRejoinGrantCmd l

/-- Takes the grant back (best effort: it does not reach every old master and is never the safety argument; flared's confirm latch and the
    guard are). -/
def revokeCmd (l : LeftCopy) : String := s!"history left_rejoin_revoke {l.hid} {l.grantId}"

/-- Renews the old master's pin owner for the grant it was confirmed for. -/
def pinRenewCmd (l : LeftCopy) : String := s!"wal_pin renew {l.hid} left:{l.leftCopyId} {l.grantId} {l.d2}"

/-- What the old master says of its install: `left_rejoin_installed <hid> <grant_id> <E> <E'> <copy_id>` (H5), `-` when none. -/
structure InstalledRec where
  hid : String
  grantId : String
  fromEpoch : String
  toEpoch : String
  copyId : String
  deriving Repr, BEq

def installedOf (stats : Option String) : Option InstalledRec :=
  match (stats.bind (statLine · "left_rejoin_installed")).map (·.splitOn " ") with
  | some [h, g, f, t, c] => some { hid := h, grantId := g, fromEpoch := f, toEpoch := t, copyId := c }
  | _ => none

/-- The grant the old master holds: `left_rejoin_grant <hid> <grant_id> live|consumed|revoked`, `-` when none. -/
def heldGrantOf (stats : Option String) : Option (String × String × String) :=
  match (stats.bind (statLine · "left_rejoin_grant")).map (·.splitOn " ") with
  | some [h, g, st] => some (h, g, st)
  | _ => none

inductive GrantedAct where
  /-- the old master reports the install of THIS grant: `installed` -/
  | installed
  /-- the lifetime ended without an install: the grant is taken back and the continuation ends -/
  | expired
  /-- the old master reports a HOLD / broken / unknown guard: it is frozen for good, the continuation ends (a human's approval is the exit) -/
  | held (why : String)
  | pinLost
  /-- the old master does not hold this grant (it restarted, or never got it): send it again -/
  | resend
  | wait
  deriving Repr, BEq

/-- THE GRANTED STEP's decision from the two readings (`none` = not readable now). Never a decision on an unreadable reading: it waits. -/
def grantedAct (l : LeftCopy) (nowMs : Nat) (old succ : Option String) : GrantedAct :=
  if (installedOf old).any (fun i => i.hid == l.hid && i.grantId == l.grantId) then .installed
  else if (succ.bind (statLine · "wal_pin_left_lost")).any (· != "0") then .pinLost
  else match (old.bind (statLine · "left_guard")).map guardWord with
    | some "hold" => .held "the old master reports HOLD"
    | some "broken" => .held "the old master reports its evidence broken"
    | some "unknown" => .held "the old master reports no record of what it is"
    | _ =>
      if nowMs ≥ l.grantExpiresMs then .expired
      else if old.isNone then .wait
      else match heldGrantOf old with
        | some (h, g, st) => if h == l.hid && g == l.grantId && st == "live" then .wait else .resend
        | none => .resend

inductive InstalledAct where
  /-- the old master's cursor is past S, its guard is ok and it is at E': the pin owner is released and the record is `caughtUp` -/
  | caughtUp
  /-- the old master left E' (another switch) or its guard is not ok: the continuation ends, the existing path applies -/
  | reswitched (why : String)
  | pinLost
  | timedOut
  | wait
  deriving Repr, BEq

/-- THE INSTALLED STEP's decision: monitoring until the old master has passed S (the same "past S" the replicas' pin release uses). -/
def installedAct (limits : Limits) (l : LeftCopy) (nowMs : Nat) (old succ : Option String) : InstalledAct :=
  if nowMs > l.committedAtMs + limits.leftRejoinMaxMs then .timedOut
  else if (succ.bind (statLine · "wal_pin_left_lost")).any (· != "0") then .pinLost
  else match old with
    | none => .wait
    | some o =>
      let guard := ((statLine o "left_guard").map guardWord).getD ""
      if guard != "ok" then .reswitched s!"the old master's guard is {if guard.isEmpty then "unreadable" else guard}"
      else if statLine o "rocksdb_source_epoch" != some l.toEpoch then .reswitched "the old master is no longer at E'"
      else match (statLine o "rocksdb_repl_last_lsn").bind (·.toNat?), l.seq with
        | some cursor, some s => if cursor > s then .caughtUp else .wait
        | _, _ => .wait

/-- Releases nothing it does not own: the old master's owner on the successor, once the old master is past S. -/
def releaseOk (reply : Option String) : Bool :=
  match reply.bind (statLine · "wal_pin_result") with
  | some "released" | some "already" => true
  | _ => false

/-- THE NEXT HANDOVER WAITS (design 3.5): while this entry is kept for a grant that is not used yet, a new handover of the same partition is
    not started, up to `leftGrantWaitMs` from when the record began to be kept. After that it starts and the grant is taken back
    (`revokeOnNext`). `installed` does not hold a handover (the old master is a Prepare replica then, never a successor candidate). -/
def deferNext (limits : Limits) (e : Entry) (nowMs : Nat) : Bool :=
  match e.leftCopy with
  | some l => e.phase == .done && l.hid == e.hid && (l.state == .sealed || l.state == .recorded || l.state == .granted)
      && l.keptSinceMs != 0 && nowMs < l.keptSinceMs + limits.leftGrantWaitMs
  | none => false

/-- The command that takes a grant back when the next handover starts over a kept entry: only for a grant that was issued. -/
def revokeOnNext (e : Entry) : Option String :=
  match e.leftCopy with
  | some l => if e.phase == .done && l.hid == e.hid && l.state == .granted && !l.grantId.isEmpty then some (revokeCmd l) else none
  | none => none

/-- The continued history of an old master that was installed (E' at S): the (node key, master_id, E') the promotion evidence reads as
    `continuedFor` (a proven handover's commit may name it). Only while the catch-up goes on. -/
def leftContinuedHistory (l : Handover.Ledger) : List (String × String × String) :=
  l.entries.filterMap fun e => match e.leftCopy with
    | some lc => if e.phase == .done && lc.hid == e.hid && lc.state == .installed && !e.contMasterId.isEmpty && !lc.toEpoch.isEmpty
        then some (e.oldMaster, e.contMasterId, lc.toEpoch) else none
    | none => none

/-- The entry starts to be kept: the clock of every wait of the I/O steps. -/
def startKeeping (e : Entry) (nowMs : Nat) : Entry :=
  match e.leftCopy with
  | some l => if l.keptSinceMs == 0 then { e with leftCopy := some { l with keptSinceMs := nowMs } } else e
  | none => e

/-- The record is in a state the I/O steps have nothing more to do with (ended: `caughtUp`, fallback, cancelled, aborted after the fence). -/
def ended (l : LeftCopy) : Bool := !l.state.live

/-- An Event / alert for a change of the record's state: (reason, message, warning). `none` = nothing to say. -/
def transitionEvent (partition : Nat) (before after : State) : Option (String × String × Bool) :=
  if before == after then none
  else match after with
    | .caughtUp => some ("FlareOldMasterContinued", s!"p{partition}: the old master was continued (installed as a replica of the new history, no rebuild)", false)
    | .fallback why => some ("FlareOldMasterContinuationFallback", s!"p{partition}: the old master is NOT continued ({why}); the existing rebuild / discard-before-copy applies, a fenced copy only on a human's approval", true)
    | .abortedAfterFence => some ("FlareOldMasterAbortedAfterFence", s!"p{partition}: the window ended after the old master was fenced; it stays fenced, no release is sent (a fresh window or a failover decides the master)", true)
    | _ => none

/-- A HOLD of the old master (its own sticky freeze, from its stats): the alert text. `write_after_fence` is CRITICAL. -/
def holdEvent (partition : Nat) (hid guard : String) : Option (String × String × Bool) :=
  if guardWord guard == "hold" then
    some ("FlareOldMasterHold", s!"p{partition} window {hid}: the old master is on HOLD ({guard}); it stays frozen, nothing continues or discards it without a human's approval", true)
  else none

end FlareOperator.LeftContinuation

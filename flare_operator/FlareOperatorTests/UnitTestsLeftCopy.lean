/-
  UnitTestsLeftCopy.lean — the operator's side of the old master continuation (P6 stage 2):
  StateMachine/LeftDigest.lean, LeftCopy.lean and OldMasterContinuation.lean. Called from UnitTests.run.

  The decisions are handed a constants table of the test's own (`goodLimits`): the shipped table is
  not approved, so the production decisions never mark a window, and that is checked too.
-/
import FlareOperator.StateMachine.OldMasterContinuation

namespace FlareOperator.UnitTestsLeftCopy

open FlareOperator
open FlareOperator.LeftCopy
open FlareOperator.LeftContinuation
open FlareOperator.Handover (Entry Phase)
open FlareOperator.Crypto (sha256 toHex fromHex?)

/-- The golden file flared's cutter reads (test/lib/left_digest_golden.txt, written by the python reference). -/
def goldenText : String := include_str "left_digest_golden.txt"

def goldenLines : List (List String) :=
  (goldenText.splitOn "\n").filterMap fun l =>
    let t := l.trim
    if t.isEmpty || t.startsWith "#" then none else some (t.splitOn "|")

/-- every golden line reproduced: (name, ok) -/
def goldenResults : List (String × Bool) :=
  let rows := goldenLines
  let bad := rows.filter fun r =>
    match r with
    | [kind, _name, items, hex] =>
      if kind == "sha256" then toHex (sha256 items.toUTF8) != hex
      else (LeftDigest.goldenHex kind (items.splitOn ",")) != some hex
    | _ => true
  let kinds := fun (k : String) => (rows.filter fun r => r.head? == some k).length
  [("golden: every line of the flared golden file is reproduced by the Lean encoder ("
      ++ toString rows.length ++ " lines, bad: " ++ toString (bad.map (·.take 2)) ++ ")", bad.isEmpty && rows.length == 55),
   ("golden: the file covers d01 (15), d2 (21), dg (8), copy_state (8) and the sha256 vectors (3)",
      kinds "d01" == 15 && kinds "d2" == 21 && kinds "dg" == 8 && kinds "copy_state" == 8 && kinds "sha256" == 3)]

private def goldenHexOf (kind name : String) : Option String :=
  (goldenLines.find? fun r => r.take 2 == [kind, name]).bind fun r => r.getLast?

/-- the golden file's base items as the typed structures the operator uses -/
def d01Base : LeftDigest.D01 :=
  { hid := "hid-1", partition := 7, gen := 3, leaderEpoch := 9, mapVersion := 12, fromEpoch := "E1", lastLsn := 1000,
    leftCopyId := "uuid-a:2", leftMasterId := "master-a", leftIncarnation := "inc-a", succMasterId := "master-a",
    succIncarnation := "inc-s", succCopyId := "uuid-s:5" }

def d2Base : LeftDigest.D2 :=
  { d01 := d01Base.digest, hid := "hid-1", partition := 7, gen := 3, leaderEpoch := 9, fromEpoch := "E1", lastLsn := 1000,
    leftCopyId := "uuid-a:2", leftMasterId := "master-a", leftIncarnation := "inc-a", toEpoch := "E2", seq := 1000,
    caughtUp := true, completed := true, masterId := "master-a", incarnation := "inc-s", copyId := "uuid-s:5",
    mapVersionC := 10, committedAtMs := 1700000000000 }

def dgBase : LeftDigest.Dg :=
  { d2 := d2Base.digest, grantId := "grant-1", leaderEpoch := 3, mapVersion := 10, expiresMs := 1700000600000,
    leftCopyId := "uuid-a:2", hid := "hid-1" }

def csBase : LeftDigest.CopyState :=
  { copyId := "uuid-a:2", kind := "serving", epoch := "E1", gen := 3, hid := "-", seqBefore := 1000, nOps := 1 }

def digestResults : List (String × Bool) :=
  [("digest: the typed d01 / d2 / dg / copy_state of the golden base are the golden digests",
      some d01Base.hex == goldenHexOf "d01" "base" && some d2Base.hex == goldenHexOf "d2" "base"
        && some dgBase.hex == goldenHexOf "dg" "base" && some csBase.hex == goldenHexOf "copy_state" "base"),
   ("digest: one item of d01 changed gives another digest (13 of 13)",
      let v := [{ d01Base with hid := "hid-1x" }, { d01Base with partition := 8 }, { d01Base with gen := 4 },
        { d01Base with leaderEpoch := 10 }, { d01Base with mapVersion := 13 }, { d01Base with fromEpoch := "E1x" },
        { d01Base with lastLsn := 1001 }, { d01Base with leftCopyId := "uuid-a:2x" },
        { d01Base with leftMasterId := "master-ax" }, { d01Base with leftIncarnation := "inc-ax" },
        { d01Base with succMasterId := "master-ax" }, { d01Base with succIncarnation := "inc-sx" },
        { d01Base with succCopyId := "uuid-s:5x" }]
      v.length == 13 && v.all fun x => x.hex != d01Base.hex),
   ("digest: a copy id one generation later is another d01 (a re-used evidence of an older generation does not match)",
      { d01Base with leftCopyId := "uuid-a:3" }.hex != d01Base.hex),
   ("digest: the kinds are domain separated (the same items under another prefix never collide)",
      toHex (LeftDigest.digestOf LeftDigest.prefixD2 d01Base.items) != d01Base.hex
        && toHex (LeftDigest.digestOf LeftDigest.prefixDg d01Base.items) != d01Base.hex),
   ("digest: d2 and dg commit to the digest below them (d01 / d2 changed => d2 / dg changed)",
      { d2Base with d01 := { d01Base with lastLsn := 1001 }.digest }.hex != d2Base.hex
        && { dgBase with d2 := { d2Base with seq := 1001 }.digest }.hex != dgBase.hex)]

-- ═══════════════════════════════════════════════════════════════════════
-- fixtures
-- ═══════════════════════════════════════════════════════════════════════

/-- a reviewed, valid table of the test's own (NOT the shipped one) -/
def goodLimits : Limits :=
  { reviewed := true, leftPinLeaseMs := 1800000, leftPinHardCapMs := 21600000, leftRejoinMaxMs := 21600000,
    leftGrantWaitMs := 600000, confirmTtlMs := 30000, installMarginMs := 10000, clockSkewMs := 60000,
    leftProbeDeadlineMs := 30000, maxPinBytes := 1000000000, aMinBytesPerSec := 1000000, grantTtlMs := 1800000 }

def goodInputs : MarkInputs :=
  { windowOn := true, gen := 3, leaderEpoch := 9, mapVersion := 12, hid := "hid-1", partition := 7,
    oldMasterId := "master-a", oldIncarnation := "inc-a", oldEpoch := "E1",
    oldGuard := some "ok", oldCopyId := some "uuid-a:2", oldCopyConsistent := some true,
    succGuard := some "ok", succMasterId := some "master-a", succIncarnation := some "inc-s",
    succCopyId := some "uuid-s:5", succPinState := some "none", succBindingHolds := true }

def lc0 : LeftCopy :=
  match markDecision goodLimits goodInputs with
  | .ok l => l
  | .error _ => default

private def entryBase : Entry :=
  { partition := 7, oldMaster := "ns/old", successor := "ns/succ", oldUid := "uid-old", phase := .demoting,
    hid := "hid-1", gen := 3, v1 := some 11, leaderEpoch := 9, toEpoch := "E2" }

private def withLc (e : Entry) (l : LeftCopy) : Entry := { e with leftCopy := some l }

private def ent (state : State) (fence : Bool) (phase : Phase) : Entry :=
  { entryBase with phase, leftCopy := some { lc0 with state, fenceIntent := fence } }

def markResults : List (String × Bool) :=
  let fails : List (String × (MarkInputs → MarkInputs) × MarkFail) := [
    ("the window sequence is off", fun i => { i with windowOn := false }, .notWindow),
    ("no generation won", fun i => { i with gen := 0 }, .notWindow),
    ("the lease's generation is unreadable", fun i => { i with leaderEpoch := 0 }, .leaseGenerationMissing),
    ("the old master has no guard (an older flared)", fun i => { i with oldGuard := none }, .oldNotCapable),
    ("the old master's guard is not ok", fun i => { i with oldGuard := some "fenced" }, .oldNotCapable),
    ("the successor has no guard", fun i => { i with succGuard := none }, .succNotCapable),
    ("the old master reports no copy id", fun i => { i with oldCopyId := none }, .oldCopyIdMissing),
    ("the old master's copy id is the dash", fun i => { i with oldCopyId := some "-" }, .oldCopyIdMissing),
    ("the old master's copy id is empty", fun i => { i with oldCopyId := some "" }, .oldCopyIdMissing),
    ("the old master's copy identity is inconsistent", fun i => { i with oldCopyConsistent := some false }, .oldCopyInconsistent),
    ("the old master's copy identity is unreadable", fun i => { i with oldCopyConsistent := none }, .oldCopyInconsistent),
    ("the old master's master_id is missing", fun i => { i with oldMasterId := "" }, .oldBindingIncomplete),
    ("the old master's incarnation is missing", fun i => { i with oldIncarnation := "" }, .oldBindingIncomplete),
    ("the old master's epoch is missing", fun i => { i with oldEpoch := "" }, .oldBindingIncomplete),
    ("the successor's master_id is missing", fun i => { i with succMasterId := none }, .succBindingIncomplete),
    ("the successor's incarnation is missing", fun i => { i with succIncarnation := some "" }, .succBindingIncomplete),
    ("the successor's copy id is missing", fun i => { i with succCopyId := none }, .succBindingIncomplete),
    ("the successor's copy id is the dash", fun i => { i with succCopyId := some "-" }, .succBindingIncomplete),
    ("the successor is not the entry's recorded binding", fun i => { i with succBindingHolds := false }, .succBindingChanged),
    ("the successor has another master_id", fun i => { i with succMasterId := some "master-b" }, .lineageDiffers),
    ("the successor holds a WAL pin", fun i => { i with succPinState := some "active" }, .succPinBusy),
    ("the successor's pin state is unreadable", fun i => { i with succPinState := none }, .succPinBusy),
    ("an identifier has a blank in it", fun i => { i with oldCopyId := some "uuid a:2" }, .unsafeArgument),
    ("the hid is not safe", fun i => { i with hid := "hid 1" }, .unsafeArgument)]
  let failRows := fails.map fun (name, f, want) =>
    (s!"mark: falls back when {name}", match markDecision goodLimits (f goodInputs) with | .error w => w == want | .ok _ => false)
  [("mark: every precondition holds => the window is marked, the record is born eligible with the bound identities",
      match markDecision goodLimits goodInputs with
      | .ok l => l.state == .eligible && !l.fenceIntent && l.hid == "hid-1" && l.leftCopyId == "uuid-a:2"
          && l.succCopyId == "uuid-s:5" && l.fromEpoch == "E1" && l.mapVersion == 12 && l.leaderEpoch == 9
          && l.leftMasterId == "master-a" && l.succMasterId == "master-a"
      | .error _ => false),
   ("mark: INERT — with the table this operator ships (not reviewed) no window is ever marked",
      match markDecision Limits.shipped goodInputs with | .error (.limitsNotApproved _) => true | _ => false),
   ("mark: the shipped table is not approved (valid false, continuationApproved false)",
      !Limits.shipped.valid && !continuationApproved && Limits.shipped.reviewed == false),
   ("limits: a table that is partial / out of range / not reviewed counts as no table",
      [{ goodLimits with reviewed := false }, { goodLimits with maxPinBytes := 0 }, { goodLimits with aMinBytesPerSec := 0 },
       { goodLimits with leftPinLeaseMs := 0 }, { goodLimits with grantTtlMs := 0 },
       { goodLimits with leftRejoinMaxMs := goodLimits.leftPinHardCapMs + 1 },
       { goodLimits with leftPinLeaseMs := goodLimits.leftPinHardCapMs + 1 },
       { goodLimits with installMarginMs := goodLimits.confirmTtlMs },
       { goodLimits with grantTtlMs := goodLimits.leftRejoinMaxMs + 1 }].all (!·.valid) && goodLimits.valid),
   ("mark: every failing precondition is its own reason (" ++ toString fails.length ++ " of them, none marks)",
      fails.length ≥ 20 && fails.all fun (_, f, _) => match markDecision goodLimits (f goodInputs) with | .ok _ => false | .error _ => true),
   ("mark: a failure never depends on which table is given when the table is approved (same reason with another valid table)",
      fails.all fun (_, f, want) => match markDecision { goodLimits with leftPinLeaseMs := 60000 } (f goodInputs) with
        | .error w => w == want | .ok _ => false)]
  ++ failRows

-- ═══════════════════════════════════════════════════════════════════════
-- the lines
-- ═══════════════════════════════════════════════════════════════════════

private def sealA : WindowProto.SealArgs :=
  { hid := "h", gen := 2, lastLsn := 9, leftMasterId := "m", leftIncarnation := "i", waitMs := 200,
    commitDeadlineMs := 5, armVersion := 4 }

private def sealM : WindowProto.SealArgs := { sealA with podUid := "u", left := some ("uuid-a:2", 12, "ab") }

private def wordCount (s : String) : Nat := (s.splitOn " ").length

def wireResults : List (String × Bool) :=
  let l := { lc0 with state := .p0 }
  [("wire: P0 is the 13-word `left_pending` flared reads",
      leftPendingCmd l == "history left_pending hid-1 3 7 9 12 E1 uuid-a:2 master-a inc-a master-a inc-s uuid-s:5"
        && wordCount (leftPendingCmd l) == 14),
   ("wire: the marked fence_report has the 16 arguments flared tests for (`marked` plus the nine bound items)",
      fenceReportMarkedCmd l 11 300 == "history fence_report hid-1 3 7 11 300 marked 9 12 E1 uuid-a:2 master-a inc-a master-a inc-s uuid-s:5"
        && wordCount (fenceReportMarkedCmd l 11 300) == 17),
   ("wire: the cancel carries the hid and the generation",
      leftPendingCancelCmd "hid-1" 3 == "history left_pending_cancel hid-1 3"),
   ("wire: the owner release names the hid and left:<copy_id>",
      pinReleaseLeftCmd "hid-1" "uuid-a:2" == "wal_pin release hid-1 left:uuid-a:2"),
   ("wire: an unmarked seal is the line it always was (no extra word)",
      WindowProto.sealCmd sealA == "history seal h 2 9 m i 200 5 4 - - -"),
   ("wire: a marked seal appends left_copy_id, the map version and d01 (three words)",
      WindowProto.sealCmd sealM == "history seal h 2 9 m i 200 5 4 - - u uuid-a:2 12 ab" && sealM.safe
        && !{ sealM with seq := some 3, masterId := "x" }.safe),
   ("wire: P0 answers — pending and already succeed, a refusal or silence does not",
      p0Res (some "STAT history_result pending\r\nEND\r\n") == .ok && p0Res (some "STAT history_result already\r\nEND\r\n") == .ok
        && p0Res (some "STAT history_result refused:fenced\r\nEND\r\n") == .refused "refused:fenced"
        && p0Res none == .unreadable && p0Res (some "garbage\r\n") == .unreadable),
   ("wire: cancel answers — cancelled / already = done, fence_started = the fence was begun, other_window, refusals, silence",
      cancelRes (some "STAT history_result cancelled\r\nEND\r\n") == .done && cancelRes (some "STAT history_result already\r\nEND\r\n") == .done
        && cancelRes (some "STAT history_result refused:fence_started\r\nEND\r\n") == .fenceStarted
        && cancelRes (some "STAT history_result refused:other_window\r\nEND\r\n") == .otherWindow
        && cancelRes (some "STAT history_result refused:no_p0\r\nEND\r\n") == .refused "refused:no_p0" && cancelRes none == .unreadable),
   ("wire: the marker-durable word of the fence report",
      markerDurable "STAT fence_marker_durable 1\r\nEND\r\n" && !markerDurable "STAT fence_marker_durable 0\r\n"
        && !markerDurable "STAT fence_latest_seq 5\r\n")]

-- ═══════════════════════════════════════════════════════════════════════
-- P0, the fence point, R-NR, the cancel
-- ═══════════════════════════════════════════════════════════════════════

private def p0Stats (_hid guard cs marker : String) : String :=
  s!"STAT left_guard {guard}\r\nSTAT left_guard_marker {marker}\r\nSTAT left_guard_copy_state {cs}\r\nEND\r\n"

private def allPhases : List Phase :=
  [.requested, .demoting, .draining, .promoting, .done, .aborted, .preparing, .committingReplicas, .rollingBack]

private def allStates : List State :=
  [.eligible, .p0, .fenced, .sealed, .recorded, .granted, .installed, .caughtUp, .cancelled, .abortedAfterFence, .fallback "x"]

def fenceResults : List (String × Bool) :=
  let l := { lc0 with state := .p0 }
  let eNone : Entry := { entryBase with leftCopy := none }
  let rollBack := fun (e : Entry) => { e with phase := .rollingBack }
  -- every (state, fence, phase) of a record of this window: after the fence point V1' is never `.send`
  let combos := allStates.flatMap fun s => [true, false].flatMap fun f => allPhases.flatMap fun p =>
    [true, false].flatMap fun listed => [true, false].map fun term => (s, f, p, listed, term)
  let leaks := combos.filter fun (s, f, p, listed, term) =>
    let e := ent s f p
    Handover.rollbackDue e && noRelease e && guardRollback e listed term == .send
  let sameAsToday := combos.filter fun (s, f, p, listed, term) =>
    let e := ent s f p
    !noRelease e && guardRollback e listed term != Handover.rollbackGuard e listed term
  [("P0: confirmed only by the old master's own stats (marker `pending <hid>`, copy_state left_pending, guard ok)",
      p0Confirmed l (some (p0Stats "hid-1" "ok" "left_pending" "pending hid-1"))
        && !p0Confirmed l (some (p0Stats "hid-1" "ok" "serving" "pending hid-1"))
        && !p0Confirmed l (some (p0Stats "hid-1" "ok" "left_pending" "pending hid-2"))
        && !p0Confirmed l (some (p0Stats "hid-1" "ok" "left_pending" "fenced hid-1"))
        && !p0Confirmed l (some (p0Stats "hid-1" "broken" "left_pending" "pending hid-1"))
        && !p0Confirmed l (some "STAT left_guard ok\r\nEND\r\n") && !p0Confirmed l none),
   ("fence point: an unconfirmed P0 (eligible) cannot go to its fence point; a confirmed one can; an unmarked entry always can",
      !mayRecordFence (withLc entryBase { lc0 with state := .eligible }) && mayRecordFence (withLc entryBase l)
        && mayRecordFence eNone && !mayRecordFence (withLc entryBase { lc0 with state := .fallback "x" })),
   ("fence point: the demoting write records the fence (p0 -> fenced, fenceIntent); nothing else moves it",
      (match (atFencePoint (withLc entryBase l)).leftCopy with
        | some x => x.state == .fenced && x.fenceIntent | none => false)
        && atFencePoint eNone == eNone && atFencePoint (withLc entryBase { l with state := .eligible }) == withLc entryBase { l with state := .eligible }
        && atFencePoint (withLc { entryBase with hid := "hid-2" } l) == withLc { entryBase with hid := "hid-2" } l),
   ("R-NR: after the fence point V1' is never sent — " ++ toString combos.length ++ " combinations of state, phase, listed, terminating: none sends",
      leaks.isEmpty && combos.length ≥ 400),
   ("R-NR: an entry that is not past its fence point is judged exactly by Handover.rollbackGuard (the unmarked path is untouched)",
      sameAsToday.isEmpty
        && allPhases.all fun p => [true, false].all fun li => [true, false].all fun te =>
          guardRollback { eNone with phase := p } li te == Handover.rollbackGuard { eNone with phase := p } li te),
   ("R-NR: a rollback due on a fenced window with a live old master is handed over again, never rolled back to; not listed = held",
      let e := rollBack (ent .fenced true .rollingBack)
      guardRollback e true false == .reHandover && guardRollback e true true == .reHandover
        && guardRollback e false false == .hold && guardRollback e false true == .hold),
   ("R-NR: a rollback of a window whose V1 was sent counts as past the fence even if the record lost the intent",
      noRelease (ent .sealed false .rollingBack) && !noRelease (ent .p0 false .rollingBack)
        && !noRelease { (ent .p0 false .rollingBack) with v1 := none } && noRelease (ent .abortedAfterFence true .aborted)),
   ("R-NR: another hid is not this window — a fresh window carries no mark and the old record forbids nothing for it",
      let e := { (ent .fenced true .demoting) with hid := "hid-2" }
      !marked e && !noRelease e && guardRollback { e with phase := .rollingBack } true false == .send),
   ("R-NR: an abort after the fence point ends in abortedAfterFence and keeps the old master out of assignment",
      let e := afterFenceAbort (ent .sealed true .rollingBack) "seal failed"
      (match e.leftCopy with | some x => x.state == .abortedAfterFence && x.fenceIntent | none => false)
        && leftFencedKeys { entries := [e] } == ["ns/old"]
        && leftFencedKeys { entries := [ent .sealed true .demoting] } == []
        && afterFenceAbort eNone "x" == eNone
        && afterFenceAbort (ent .cancelled false .aborted) "x" == ent .cancelled false .aborted),
   ("R-NR: the old master's own guard states forbid it as a promotion candidate (fenced, undecided, hold, broken, unknown); ok and absent do not",
      ["fenced", "undecided", "hold:x", "broken:pending_marker_at_open", "unknown:no_record"].all leftGuardForbids
        && !leftGuardForbids "ok" && !leftGuardForbids "fence_started_is_not_a_state"),
   ("R-NR: classifyGuarded forbids a fenced reply and judges every other reply exactly as PromotionEvidence.classify",
      let o : PromotionEvidence.Observed :=
        { mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := true, lastMasterHistory := none }
      let withG := fun (g : String) => some s!"STAT left_guard {g}\r\nSTAT rocksdb_copy_id u:1\r\nEND\r\n"
      let plain := some "STAT rocksdb_copy_id u:1\r\nEND\r\n"
      (match classifyGuarded (withG "fenced") o with | .forbidden _ => true | _ => false)
        && (match classifyGuarded (withG "broken:x") o with | .forbidden _ => true | _ => false)
        && classifyGuarded (withG "ok") o == PromotionEvidence.classify (withG "ok") o
        && classifyGuarded plain o == PromotionEvidence.classify plain o
        && classifyGuarded none o == PromotionEvidence.classify none o)]

def cancelResults : List (String × Bool) :=
  let p0 := { lc0 with state := .p0 }
  [("cancel: due only for a record that never reached its fence point and whose window is over (aborted, done, another hid)",
      cancelDue (withLc { entryBase with phase := .aborted } p0) && cancelDue (withLc { entryBase with phase := .aborted } { lc0 with state := .eligible })
        && cancelDue (withLc { entryBase with phase := .done } p0) && cancelDue (withLc { entryBase with hid := "hid-2" } p0)
        && !cancelDue (withLc { entryBase with phase := .requested } p0)
        && !cancelDue (withLc { entryBase with phase := .aborted } { p0 with fenceIntent := true })
        && !cancelDue (withLc { entryBase with phase := .aborted } { p0 with state := .fenced })
        && !cancelDue (withLc { entryBase with phase := .aborted } { p0 with state := .cancelled })
        && !cancelDue { entryBase with leftCopy := none }),
   ("cancel: never due after the fence point, in any state of a record that carries the fence intent (all states x all phases)",
      allStates.all fun s => allPhases.all fun p => !cancelDue (ent s true p)),
   ("cancel: the answer decides — done / other window = cancelled; the fence was begun = abortedAfterFence (nothing undone); a refusal or silence keeps the record",
      let e := withLc { entryBase with phase := .aborted } p0
      (match (afterCancel e .done).leftCopy with | some x => x.state == .cancelled | none => false)
        && (match (afterCancel e .otherWindow).leftCopy with | some x => x.state == .cancelled | none => false)
        && (match (afterCancel e .fenceStarted).leftCopy with | some x => x.state == .abortedAfterFence && x.fenceIntent | none => false)
        && afterCancel e (.refused "x") == e && afterCancel e .unreadable == e),
   ("cancel: a record the ledger lost is still taken back by its own binding",
      cancelFor p0 == "history left_pending_cancel hid-1 3"),
   ("cancel: an orphan P0 marker (no ledger entry names its hid) is cancelled by that hid; a ledger-known hid or any other marker is left",
      orphanP0 (some (p0Stats "x" "ok" "left_pending" "pending hid-9")) ["hid-1"] == some "hid-9"
        && orphanP0 (some (p0Stats "x" "ok" "left_pending" "pending hid-1")) ["hid-1"] == none
        && orphanP0 (some (p0Stats "x" "fenced" "left_pending" "fenced hid-9")) [] == none
        && orphanP0 (some "STAT left_guard ok\r\nEND\r\n") [] == none && orphanP0 none [] == none)]

-- ═══════════════════════════════════════════════════════════════════════
-- d01 and the seal
-- ═══════════════════════════════════════════════════════════════════════

def fenceRep (l : LeftCopy) : WindowProto.FenceRep :=
  { latestSeq := 1000, epoch := l.fromEpoch, masterId := l.leftMasterId, incarnation := l.leftIncarnation, boot := 5,
    drained := true, inFlight := 0, creplInFlight := 0, dropped := 0, failed := 0, mapVersion := 11 }

def sealResults : List (String × Bool) :=
  let fl := { lc0 with state := .fenced, fenceIntent := true }
  let e := withLc entryBase fl
  let rep := fenceRep fl
  let goldenLc : LeftCopy := { fl with hid := "hid-1", partition := 7, gen := 3, leaderEpoch := 9, mapVersion := 12 }
  [("d01: recomputed from the operator's own reads (the record's H0 binding and L) it is the golden d01",
      (d01Items goldenLc 1000).hex == d01Base.hex && some (d01Items goldenLc 1000).hex == goldenHexOf "d01" "base"),
   ("seal: the plan carries the old master's copy id, the map version and that d01",
      sealPlan e rep true == .marked "uuid-a:2" 12 d01Base.hex),
   ("seal: the plan is unmarked when the marker is not durable",
      match sealPlan e rep false with | .unmarked _ => true | _ => false),
   ("seal: the plan is unmarked when the report is not the bound old master's (master_id / incarnation / epoch / L = 0)",
      [{ rep with masterId := "other" }, { rep with incarnation := "other" }, { rep with epoch := "E0" }, { rep with latestSeq := 0 }].all
        fun r => match sealPlan e r true with | .unmarked _ => true | _ => false),
   ("seal: the plan is unmarked unless the record is in the fenced state of this hid",
      allStates.all fun s => s == .fenced || (match sealPlan (withLc entryBase { fl with state := s }) rep true with | .unmarked _ => true | _ => false)),
   ("seal: another hid's record is not this window's",
      match sealPlan (withLc { entryBase with hid := "hid-2" } fl) rep true with | .unmarked _ => true | _ => false),
   ("seal: the fence report records L and d01; an unmarked plan turns the record into a fallback (the old master is not continued)",
      (match (afterFenceReport e rep (sealPlan e rep true)).leftCopy with
        | some x => x.lastLsn == some 1000 && x.d01 == d01Base.hex && x.state == .fenced | none => false)
        && (match (afterFenceReport e rep (.unmarked "x")).leftCopy with
          | some x => (match x.state with | .fallback _ => true | _ => false) && x.fenceIntent | none => false)),
   ("seal: the successor's own d01 refusal is recognised (fallback of the continuation, not of the window)",
      sealRefusedByD01 (some "STAT history_result refused:d01_mismatch\r\nEND\r\n")
        && !sealRefusedByD01 (some "STAT history_result sealed\r\nEND\r\n") && !sealRefusedByD01 (some "STAT history_result refused:tail_behind\r\nEND\r\n")
        && !sealRefusedByD01 none),
   ("seal: sealed only from fenced with a d01",
      (match (afterSealed (withLc entryBase { fl with d01 := "ab" })).leftCopy with | some x => x.state == .sealed | none => false)
        && afterSealed e == e && afterSealed (withLc entryBase { fl with state := .p0, d01 := "ab" }) == withLc entryBase { fl with state := .p0, d01 := "ab" })]

-- ═══════════════════════════════════════════════════════════════════════
-- the record, the pin owner, the grant
-- ═══════════════════════════════════════════════════════════════════════

def sealedLc : LeftCopy :=
  { lc0 with state := .sealed, fenceIntent := true, lastLsn := some 1000, d01 := (d01Items lc0 1000).hex, toEpoch := "E2" }

/-- the record flared writes at the commit of the window (from the operator's own reads of the binding) -/
def goodRec : Rec :=
  let r : Rec :=
    { hid := "hid-1", fromEpoch := "E1", toEpoch := "E2", seq := 1000, leftMasterId := "master-a", leftIncarnation := "inc-a",
      masterId := "master-a", incarnation := "inc-s", lastLsn := 1000, caughtUp := true, leaderEpoch := 9, mapVersion := 13,
      completed := true, partition := 7, gen := 3, leftCopyId := "uuid-a:2", copyId := "uuid-s:5",
      committedAtMs := 1700000000000, prevDigest := (d01Items lc0 1000).hex, d2 := "" }
  { r with d2 := r.d2Hex?.getD "" }

private def recLine (r : Rec) : String :=
  s!"v1 {r.hid} {r.fromEpoch} {r.toEpoch} {r.seq} {r.leftMasterId} {r.leftIncarnation} {r.masterId} {r.incarnation} {r.lastLsn} {if r.caughtUp then 1 else 0} {r.leaderEpoch} {r.mapVersion} {if r.completed then "completed" else "pending"} v2 {r.partition} {r.gen} {r.leftCopyId} {r.copyId} {r.committedAtMs} {r.prevDigest} {r.d2}"

/-- the same record with one item changed and d2 recomputed over the changed record (an attacker who also fixes d2) -/
private def reseal (r : Rec) : Rec := { r with d2 := r.d2Hex?.getD "" }

private def checkOk (r : Rec) : Bool :=
  match checkRecord sealedLc goodLimits 20 1699999999000 1700000001000 r with | .ok _ => true | .error _ => false

private def checkWhy (r : Rec) : String :=
  match checkRecord sealedLc goodLimits 20 1699999999000 1700000001000 r with | .ok _ => "ok" | .error w => w

def pinStats (owner hid lost : String) : String :=
  s!"STAT wal_pin_state active\r\nSTAT wal_pin_left_owner {owner}\r\nSTAT wal_pin_left_hid {hid}\r\nSTAT wal_pin_left_lost {lost}\r\nEND\r\n"

def recordResults : List (String × Bool) :=
  let mism := fun (name : String) (r : Rec) => (name, checkWhy (reseal r) == s!"h2_field_mismatch:{name}")
  let items : List (String × Bool) := [
    mism "hid" { goodRec with hid := "hid-2" }, mism "partition" { goodRec with partition := 8 }, mism "gen" { goodRec with gen := 4 },
    mism "leader_epoch" { goodRec with leaderEpoch := 10 }, mism "from_epoch" { goodRec with fromEpoch := "E0" },
    mism "last_lsn" { goodRec with lastLsn := 1001 }, mism "left_copy_id" { goodRec with leftCopyId := "uuid-a:3" },
    mism "left_master_id" { goodRec with leftMasterId := "master-z" }, mism "left_incarnation" { goodRec with leftIncarnation := "inc-z" },
    mism "master_id" { goodRec with masterId := "master-z" }, mism "incarnation" { goodRec with incarnation := "inc-z" },
    mism "copy_id" { goodRec with copyId := "uuid-s:6" }, mism "to_epoch" { goodRec with toEpoch := "E3" },
    mism "map_version_c" { goodRec with mapVersion := 11 }, mism "map_version_c" { goodRec with mapVersion := 21 },
    mism "committed_at_ms" { goodRec with committedAtMs := 1699999998999 }, mism "committed_at_ms" { goodRec with committedAtMs := 1700000061001 }]
  [("record: the record flared writes at the commit (its own v2 line) parses and holds up (the positive case)",
      parseRecord (recLine goodRec) == some goodRec && checkOk goodRec),
   ("record: a v1 record (no v2 tail), a short line and a line with a non-number are not a continuation record",
      (parseRecord "v1 hid-1 E1 E2 1000 m i m i 1000 1 9 13 completed").isNone && (parseRecord "v1 x").isNone
        && (parseRecord (recLine goodRec |>.replace " 1000 master-a" " xx master-a")).isNone),
   ("record: the follower word flared adds in a probe does not hide the v2 tail",
      parseRecord ((recLine goodRec).replace " v2 " " follower inc-f v2 ") == some goodRec),
   ("record: the probe reply's CONTINUATION line is found",
      recordLineOf s!"EPOCH E2 5 inc master\r\nCONTINUATION {recLine goodRec}\r\nNEXT 5\r\nEND\r\n" == some (recLine goodRec)
        && (recordLineOf "CONTINUATION none absent\r\nEND\r\n").map (fun s => (parseRecord s).isNone) == some true
        && (recordLineOf "EPOCH E2\r\nEND\r\n").isNone),
   ("record: d2 recomputed from the record's raw items is the digest the record carries; a record whose d2 was not recomputed is chain_broken",
      goodRec.d2Hex? == some goodRec.d2 && checkWhy { goodRec with d2 := "00" ++ (goodRec.d2.drop 2) } == "chain_broken:d2"
        && checkWhy { goodRec with seq := 1001 } == "chain_broken:d2"),
   ("record: d01 of the record is recomputed from the ledger's binding; a prev_digest that is not it is chain_broken even with d2 recomputed",
      checkWhy (reseal { goodRec with prevDigest := (d01Items lc0 999).hex }) == "chain_broken:d01"),
   ("record: every written-back binding item and commit item is checked one at a time, d2 recomputed or not (" ++ toString items.length ++ " items)",
      items.all (·.2))]
  ++ [("record: the table of changes — completed, caught up, S and L positive, E' differs from E",
      checkWhy (reseal { goodRec with completed := false }) == "not_completed" && checkWhy (reseal { goodRec with caughtUp := false }) == "not_caught_up"
        && checkWhy (reseal { goodRec with seq := 0 }) == "bad_record" && checkWhy (reseal { goodRec with toEpoch := "E1" }) == "bad_record:epochs"
        && checkWhy (reseal { goodRec with toEpoch := "" }) == "bad_record:epochs"),
      ("record: the successor re-minted master_id (cursor > seq branch) is a mismatch of master_id — the continuation does not go on",
        checkWhy (reseal { goodRec with masterId := "master-minted" }) == "h2_field_mismatch:master_id")]

def grantResults : List (String × Bool) :=
  let rl : LeftCopy := (match (afterRecorded (withLc entryBase sealedLc) goodRec).leftCopy with | some x => x | none => default)
  let ok : GrantInputs :=
    { nowMs := 1700000100000, leaderEpoch := 9, mapVersion := 13, succEpoch := some "E2", succMasterId := some "master-a",
      succIncarnation := some "inc-s", succCopyId := some "uuid-s:5", succStats := some (pinStats "uuid-a:2" "hid-1" "0"),
      old := { copyId := some "uuid-a:2", copyConsistent := some true, guard := some "fenced", marker := some "fenced hid-1",
               latest := some 1000, assignedMaster := false } }
  let no := fun (f : GrantInputs → GrantInputs) (want : GrantNo) => grantDecision goodLimits rl (f ok) == .fallback want
  [("record: afterRecorded writes E', S, d2, the commit time and the commit's map version; the state is recorded",
      rl.state == .recorded && rl.toEpoch == "E2" && rl.seq == some 1000 && rl.d2 == goodRec.d2
        && rl.committedAtMs == 1700000000000 && rl.mapVersionC == 13),
   ("pin: the owner is taken when the successor reports left:<copy_id> for this hid and no loss",
      pinOwnerTaken rl (some (pinStats "uuid-a:2" "hid-1" "0")) && !pinOwnerTaken rl (some (pinStats "uuid-a:3" "hid-1" "0"))
        && !pinOwnerTaken rl (some (pinStats "uuid-a:2" "hid-2" "0")) && !pinOwnerTaken rl (some (pinStats "uuid-a:2" "hid-1" "1"))
        && !pinOwnerTaken rl (some (pinStats "-" "-" "0")) && !pinOwnerTaken rl (some "STAT wal_pin_state none\r\nEND\r\n") && !pinOwnerTaken rl none),
   ("grant: every precondition holds => issued, with a deterministic id, the dg of the golden construction and a bounded life",
      match grantDecision goodLimits rl ok with
      | .issue id dg exp mv =>
        id == "hid-1:9:13" && mv == 13 && exp == 1700000100000 + goodLimits.grantTtlMs && dg.length == 64
          && dg == ({ d2 := (fromHex? goodRec.d2).getD default, grantId := id, leaderEpoch := 9, mapVersion := 13, expiresMs := exp,
                      leftCopyId := "uuid-a:2", hid := "hid-1" } : LeftDigest.Dg).hex
      | _ => false),
   ("grant: a grant is never longer than the rejoin bound counted from the commit",
      match grantDecision goodLimits rl { ok with nowMs := 1700000000000 + goodLimits.leftRejoinMaxMs - 1000 } with
      | .issue _ _ exp _ => exp == 1700000000000 + goodLimits.leftRejoinMaxMs | _ => false),
   ("grant: falls back past the rejoin bound", no (fun g => { g with nowMs := 1700000000000 + goodLimits.leftRejoinMaxMs + 1 }) .expired),
   ("grant: falls back when the lease's generation changed", no (fun g => { g with leaderEpoch := 10 }) .leaderEpochChanged),
   ("grant: falls back when the map is behind the record", no (fun g => { g with mapVersion := 12 }) .mapVersionBehind),
   ("grant: falls back when the successor is not E' / the same master_id, incarnation, copy",
      no (fun g => { g with succEpoch := some "E3" }) .succChanged && no (fun g => { g with succEpoch := none }) .succChanged
        && no (fun g => { g with succMasterId := some "m" }) .succChanged && no (fun g => { g with succIncarnation := some "i" }) .succChanged
        && no (fun g => { g with succCopyId := some "c:1" }) .succChanged),
   ("grant: falls back without the pin owner", no (fun g => { g with succStats := some (pinStats "-" "-" "0") }) .pinOwnerMissing
      && no (fun g => { g with succStats := none }) .pinOwnerMissing),
   ("grant: falls back when the old master's copy id is not the bound one (a re-created copy at the same sequence)",
      no (fun g => { g with old := { g.old with copyId := some "uuid-a:3" } }) .oldCopyChanged
        && no (fun g => { g with old := { g.old with copyId := some "uuid-b:2" } }) .oldCopyChanged),
   ("grant: falls back when the old master does not report itself fenced, or is assigned Master, or is not at L",
      no (fun g => { g with old := { g.old with guard := some "ok" } }) .oldGuardNotFenced
        && no (fun g => { g with old := { g.old with guard := some "broken:x" } }) .oldGuardNotFenced
        && no (fun g => { g with old := { g.old with assignedMaster := true } }) .oldAssignedMaster
        && no (fun g => { g with old := { g.old with latest := some 1001 } }) .latestNotL
        && no (fun g => { g with old := { g.old with latest := some 999 } }) .latestNotL
        && no (fun g => { g with old := { g.old with latest := none } }) .latestNotL),
   ("grant: waits (does not decide) while the old master has not been re-created / read",
      (match grantDecision goodLimits rl { ok with old := { ok.old with copyId := none } } with | .wait _ => true | _ => false)
        && (match grantDecision goodLimits rl { ok with old := { ok.old with guard := none } } with | .wait _ => true | _ => false)),
   ("grant: only from the recorded state — every other state falls back (notRecorded)",
      allStates.all fun s => s == .recorded || grantDecision goodLimits { rl with state := s } ok == .fallback .notRecorded),
   ("grant: the record is the ledger's afterGrant: issued => granted with id, dg, expiry; a fallback => the fallback state with the reason; wait keeps it",
      let e := withLc entryBase rl
      (match (afterGrant e (grantDecision goodLimits rl ok)).leftCopy with
        | some x => x.state == .granted && x.grantId == "hid-1:9:13" && x.dg.length == 64 && x.grantExpiresMs > 0 && x.grantMapVersion == 13 | none => false)
        && (match (afterGrant e (grantDecision goodLimits rl { ok with leaderEpoch := 10 })).leftCopy with
          | some x => x.state == .fallback "the lease's generation changed" | none => false)
        && afterGrant e (.wait "x") == e),
   ("grant: the line carries what the old master recomputes (id, d2, dg, expiry, generation, map version, copy id)",
      let g := { rl with state := .granted, grantId := "G", dg := "DG", grantExpiresMs := 7, grantMapVersion := 13 }
      leftRejoinGrantCmd g == s!"history left_rejoin_grant hid-1 3 G {goodRec.d2} DG 7 9 13 uuid-a:2")]

-- ═══════════════════════════════════════════════════════════════════════
-- restart at every step
-- ═══════════════════════════════════════════════════════════════════════

def resumeResults : List (String × Bool) :=
  let same : ResumeObs := { oldCopyId := some "uuid-a:2", oldGuard := some "fenced", entryRunning := true }
  let obsList : List ResumeObs := [same, { same with entryRunning := false }, { same with oldCopyId := some "uuid-z:1" },
    { same with oldCopyId := none }, { same with oldGuard := none }, { same with oldGuard := some "broken:x" }]
  -- (state, fenceIntent) as the ledger can hold them: the intent is written with the fence state, so a
  -- record at or past `fenced` carries it; the table also takes the impossible combinations
  let acts := allStates.flatMap fun s => [true, false].flatMap fun f => obsList.map fun o =>
    (s, f, o, resume { lc0 with state := s, fenceIntent := f } o)
  let rolledBackLeak := acts.filter fun (_, f, _, a) =>
    -- no combination that is past its fence point may ask for the P0 to be taken back
    f && a == .cancelP0
  [("resume: before the fence point a running entry goes on, a finished / vanished one takes P0 back",
      resume { lc0 with state := .p0 } { same with entryRunning := true } == .proceed
        && resume { lc0 with state := .eligible } { same with entryRunning := true } == .proceed
        && resume { lc0 with state := .p0 } { same with entryRunning := false } == .cancelP0
        && resume { lc0 with state := .eligible } { same with entryRunning := false } == .cancelP0),
   ("resume: from the fence point on the old master is kept fenced and never released, whatever the entry's state",
      [State.fenced, .sealed, .recorded, .granted, .installed].all fun s =>
        obsList.all fun o => match resume { lc0 with state := s, fenceIntent := true } o with
          | .keepFenced => true | .fallback _ => o.oldCopyId != some "uuid-a:2" | _ => false),
   ("resume: a changed copy id after the fence point ends the continuation (fallback); the same or an unreadable one goes on",
      (match resume { lc0 with state := .recorded, fenceIntent := true } { same with oldCopyId := some "uuid-z:1" } with | .fallback _ => true | _ => false)
        && resume { lc0 with state := .recorded, fenceIntent := true } same == .keepFenced
        && resume { lc0 with state := .recorded, fenceIntent := true } { same with oldCopyId := none } == .keepFenced),
   ("resume: a record past the fence without its fence point is a fallback (an inconsistent ledger is not trusted)",
      (match resume { lc0 with state := .sealed, fenceIntent := false } same with | .fallback _ => true | _ => false)),
   ("resume: ended records need nothing; an aborted-after-fence record stays fenced",
      resume { lc0 with state := .cancelled } same == .done && resume { lc0 with state := .caughtUp } same == .done
        && resume { lc0 with state := .abortedAfterFence, fenceIntent := true } same == .keepFenced
        && resume { lc0 with state := .fallback "x", fenceIntent := true } same == .keepFenced
        && resume { lc0 with state := .fallback "x" } same == .done),
   ("resume: NEVER a second master — over " ++ toString acts.length ++ " (state, intent, reading) cases no record at or past its fence point asks for anything but keep-fenced / fallback / done",
      rolledBackLeak.isEmpty && acts.length ≥ 60),
   ("resume: the ledger entry survives a restart byte for byte (JSON round trip at every state) and decides the same",
      allStates.all fun s =>
        let e := ent s (s != .eligible && s != .p0 && s != .cancelled) .demoting
        match Handover.Entry.fromJson? e.toJson with
        | some e' => e' == e && (match e.leftCopy, e'.leftCopy with
            | some a, some b => resume a same == resume b same | _, _ => false)
        | none => false),
   ("resume: every state of the record survives the string form (and an unknown state fails the entry)",
      allStates.all (fun s => State.fromString? s.toString == some s) && (State.fromString? "bogus").isNone),
   ("resume: an ended entry is kept while the grant / catch-up goes on (recorded, granted, installed) and dropped otherwise",
      keepAfterDone (ent .recorded true .done) && keepAfterDone (ent .granted true .done) && keepAfterDone (ent .installed true .done)
        && !keepAfterDone (ent .caughtUp true .done) && !keepAfterDone (ent (.fallback "x") true .done)
        && !keepAfterDone (ent .abortedAfterFence true .done) && !keepAfterDone (ent .recorded true .promoting)
        && !keepAfterDone entryBase)]

-- ═══════════════════════════════════════════════════════════════════════
-- the ledger entry
-- ═══════════════════════════════════════════════════════════════════════

def ledgerResults : List (String × Bool) :=
  let full : LeftCopy :=
    { lc0 with state := .granted, fenceIntent := true, lastLsn := some 1000, d01 := "aa", toEpoch := "E2", seq := some 7, d2 := "bb",
               committedAtMs := 11, mapVersionC := 13, grantId := "G", grantExpiresMs := 99, grantMapVersion := 13, dg := "cc" }
  let e := withLc entryBase full
  let plain : Entry := { entryBase with leftCopy := none }
  let bad := fun (j : Lean.Json) => (Handover.Entry.fromJson? j).isNone
  [("ledger: an entry with a leftCopy round-trips through its JSON (every field)",
      Handover.Entry.fromJson? e.toJson == some e),
   ("ledger: an entry without a leftCopy serializes with no leftCopy key at all (every window today) and reads back equal",
      (plain.toJson.compress.splitOn "leftCopy").length == 1 && Handover.Entry.fromJson? plain.toJson == some plain),
   ("ledger: the whole ledger round-trips with a marked and an unmarked entry",
      let l : Handover.Ledger := { entries := [e, { plain with partition := 8 }] }
      Handover.Ledger.fromJson? l.toJson == some l),
   ("ledger: a leftCopy that is present but unreadable fails the entry (strict, like the rest of the ledger)",
      bad (e.toJson.setObjVal! "leftCopy" (Lean.Json.str "x"))
        && bad (e.toJson.setObjVal! "leftCopy" (Lean.Json.mkObj [("hid", Lean.Json.str "h")])))]

def results : List (String × Bool) :=
  goldenResults ++ digestResults ++ markResults ++ wireResults ++ fenceResults ++ cancelResults ++ sealResults
    ++ recordResults ++ grantResults ++ resumeResults ++ ledgerResults

end FlareOperator.UnitTestsLeftCopy

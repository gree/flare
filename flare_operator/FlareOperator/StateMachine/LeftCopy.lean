/-
  StateMachine/LeftCopy.lean — the operator's ledger record of one old master continuation
  (`status.handovers[].leftCopy`, docs/design-old-master-continuation.md 3.5) and the reviewed
  constants table (13.3). Types and JSON only; the decisions are in OldMasterContinuation.lean.

  INERT: the constants below are PLACEHOLDERS (`reviewed := false`), so `Limits.valid` is false and
  `continuationApproved` is false. The operator never marks a window while that holds; the unit
  checks force a mark by handing the decisions a table of their own. An entry without a `leftCopy`
  serializes exactly as before.

  The record is a hard fact of the entry, not a flag of a window: it names the handover id it was
  made for (`hid`). A fresh window (another hid) carries no mark, whatever the record says
  (design R-NR3 iv-a: a fresh window after a fence is never marked).
-/
import Lean.Data.Json

namespace FlareOperator.LeftCopy

open Lean

-- ═══════════════════════════════════════════════════════════════════════
-- the reviewed constants (13.3): the flared side is src/lib/left_limits.h
-- ═══════════════════════════════════════════════════════════════════════

structure Limits where
  /-- false = NOT YET APPROVED -/
  reviewed : Bool
  leftPinLeaseMs : Nat
  leftPinHardCapMs : Nat
  leftRejoinMaxMs : Nat
  leftGrantWaitMs : Nat
  confirmTtlMs : Nat
  installMarginMs : Nat
  clockSkewMs : Nat
  leftProbeDeadlineMs : Nat
  maxPinBytes : Nat
  aMinBytesPerSec : Nat
  /-- the lifetime of a grant (design 3.5: default 30 min, within `leftRejoinMaxMs`) -/
  grantTtlMs : Nat
  deriving Repr, BEq

/-- The table this operator ships. THE VALUES ARE PLACEHOLDERS (the candidates of the design, nothing
    measured); `reviewed` is false. A change is a code change that goes through review and approval. -/
def Limits.shipped : Limits :=
  { reviewed := false
    leftPinLeaseMs := 30 * 60 * 1000
    leftPinHardCapMs := 6 * 3600 * 1000
    leftRejoinMaxMs := 6 * 3600 * 1000
    leftGrantWaitMs := 10 * 60 * 1000
    confirmTtlMs := 30 * 1000
    installMarginMs := 10 * 1000
    clockSkewMs := 60 * 1000
    leftProbeDeadlineMs := 30 * 1000
    maxPinBytes := 0
    aMinBytesPerSec := 0
    grantTtlMs := 30 * 60 * 1000 }

/-- A table counts only when it is reviewed, every limit is set and the orderings hold; otherwise it
    counts as no table at all (none of it takes effect). `none` = valid, `some why` = not. -/
def Limits.invalidWhy (t : Limits) : Option String :=
  if !t.reviewed then some "not reviewed"
  else if t.leftPinLeaseMs == 0 || t.leftPinHardCapMs == 0 || t.leftRejoinMaxMs == 0 || t.leftGrantWaitMs == 0
      || t.confirmTtlMs == 0 || t.installMarginMs == 0 || t.clockSkewMs == 0 || t.leftProbeDeadlineMs == 0
      || t.maxPinBytes == 0 || t.aMinBytesPerSec == 0 || t.grantTtlMs == 0 then some "a limit is not set"
  else if t.leftRejoinMaxMs > t.leftPinHardCapMs then some "left_rejoin_max_ms exceeds left_pin_hard_cap_ms"
  else if t.leftPinLeaseMs > t.leftPinHardCapMs then some "left_pin_lease_ms exceeds left_pin_hard_cap_ms"
  else if t.installMarginMs ≥ t.confirmTtlMs then some "install_margin_ms must be smaller than confirm_ttl_ms"
  else if t.grantTtlMs > t.leftRejoinMaxMs then some "the grant lifetime exceeds left_rejoin_max_ms"
  else none

def Limits.valid (t : Limits) : Bool := t.invalidWhy.isNone

/-- true only when the shipped table is reviewed and valid. It is not. -/
def continuationApproved : Bool := Limits.shipped.valid

/-- THE TEST-ONLY SEAM (stage 3, for the E2E suites of design 13.2, which need the continuation to RUN before the
    constants are approved): the shipped table with `reviewed := true` and the two admission limits the placeholders leave unset
    given values. It is NEVER what production uses: `Limits.current` returns it only when the process environment carries
    `FLARE_OPERATOR_TEST_APPROVE_LEFT_LIMITS=1`, a variable that no manifest, chart or default sets. It is a seam for the tests of the
    feature, not an approval: approving the constants is a code change (`Limits.shipped`) that goes through the review and the user. -/
def Limits.testApproved : Limits :=
  { Limits.shipped with reviewed := true, maxPinBytes := 1000000000, aMinBytesPerSec := 1000000 }

/-- the environment variable of the test-only seam (unset in production) -/
def testApproveEnv : String := "FLARE_OPERATOR_TEST_APPROVE_LEFT_LIMITS"

/-- The test-only overrides of the E2E suites (`FLARE_TEST_LEFT_LIMITS`, the same variable flared's `left_limits.h` reads): `key=value` pairs,
    comma separated. Keys: pin_lease_ms, pin_hard_cap_ms, rejoin_max_ms, grant_wait_ms, confirm_ttl_ms, install_margin_ms, clock_skew_ms,
    grant_ttl_ms. Applied whole or not at all, and the result must still be a valid table (the orderings hold): anything else gives `none`. -/
def Limits.withOverrides (t : Limits) (spec : String) : Option Limits := do
  let items := (spec.splitOn ",").filter (· != "")
  let r ← items.foldlM (init := t) fun acc item =>
    match item.splitOn "=" with
    | [k, v] =>
      match v.toNat? with
      | some n =>
        if n == 0 then none
        else match k with
          | "pin_lease_ms" => some { acc with leftPinLeaseMs := n }
          | "pin_hard_cap_ms" => some { acc with leftPinHardCapMs := n }
          | "rejoin_max_ms" => some { acc with leftRejoinMaxMs := n }
          | "grant_wait_ms" => some { acc with leftGrantWaitMs := n }
          | "confirm_ttl_ms" => some { acc with confirmTtlMs := n }
          | "install_margin_ms" => some { acc with installMarginMs := n }
          | "clock_skew_ms" => some { acc with clockSkewMs := n }
          | "grant_ttl_ms" => some { acc with grantTtlMs := n }
          | _ => none
      | none => none
    | _ => none
  if r.valid then some r else none

/-- Which table the decisions of THIS process use: the shipped one, unless the test seam is switched on (and then, optionally, with the
    shorter waits of `FLARE_TEST_LEFT_LIMITS`: they change nothing while the seam is off). -/
def Limits.current : IO Limits := do
  match ← IO.getEnv testApproveEnv with
  | some "1" =>
    match ← IO.getEnv "FLARE_TEST_LEFT_LIMITS" with
    | some spec => pure ((Limits.testApproved.withOverrides spec).getD Limits.testApproved)
    | none => pure Limits.testApproved
  | _ => pure Limits.shipped

-- ═══════════════════════════════════════════════════════════════════════
-- the ledger record
-- ═══════════════════════════════════════════════════════════════════════

/-- The steps of one continuation, in order. `fenceIntent` (a field of the record, not a state) says
    whether the fence point passed, whatever state the record is in now. -/
inductive State where
  /-- decided to mark; P0 (`left_pending`) is not confirmed yet -/
  | eligible
  /-- P0 confirmed: the old master's copy_state is `left_pending`, its marker `pending` -/
  | p0
  /-- the fence point (V1 intent) is recorded; the old master may be fenced -/
  | fenced
  /-- the successor accepted the seal with left_copy_id and d01 -/
  | sealed
  /-- V2 committed; the record read back, d2 recomputed from raw items, the pin owner confirmed -/
  | recorded
  | granted
  | installed
  | caughtUp
  /-- before the fence: the P0 record was taken back (`left_pending_cancel`) -/
  | cancelled
  /-- after the fence point the window aborted: the old master stays fenced (R-NR3) -/
  | abortedAfterFence
  /-- a precondition or evidence failed after the mark: the old master is NOT continued; the existing
      rebuild / discard-before-copy applies (a human's approval for a fenced copy) -/
  | fallback (why : String)
  deriving Repr, BEq, Inhabited

def State.toString : State → String
  | .eligible => "eligible" | .p0 => "p0" | .fenced => "fenced" | .sealed => "sealed"
  | .recorded => "recorded" | .granted => "granted" | .installed => "installed"
  | .caughtUp => "caughtUp" | .cancelled => "cancelled" | .abortedAfterFence => "abortedAfterFence"
  | .fallback w => s!"fallback:{w}"

def State.fromString? (s : String) : Option State :=
  match s with
  | "eligible" => some .eligible | "p0" => some .p0 | "fenced" => some .fenced | "sealed" => some .sealed
  | "recorded" => some .recorded | "granted" => some .granted | "installed" => some .installed
  | "caughtUp" => some .caughtUp | "cancelled" => some .cancelled
  | "abortedAfterFence" => some .abortedAfterFence
  | _ => if s.startsWith "fallback:" then some (.fallback (s.drop 9)) else none

/-- A state in which the continuation still goes on (not ended either way). -/
def State.live : State → Bool
  | .eligible | .p0 | .fenced | .sealed | .recorded | .granted | .installed => true
  | _ => false

structure LeftCopy where
  hid : String
  partition : Nat
  gen : Nat
  leaderEpoch : Nat
  /-- the map version H0 binds (d01's `map_version`) -/
  mapVersion : Nat
  /-- E, the old master's source epoch -/
  fromEpoch : String
  /-- the old master's copy id (with its generation), master_id and incarnation, as the operator read
      them before the window -/
  leftCopyId : String
  leftMasterId : String
  leftIncarnation : String
  /-- the successor's binding before its commit -/
  succMasterId : String
  succIncarnation : String
  succCopyId : String
  state : State := .eligible
  /-- the fence point is recorded: from here V1' is never sent for this window (R-NR1) -/
  fenceIntent : Bool := false
  /-- L, as the old master's marked `fence_report` returned it, and d01 (hex) recomputed from the
      operator's own reads -/
  lastLsn : Option Nat := none
  d01 : String := ""
  /-- the successor's record as read back: E', S, d2 (hex), commit time, the map version at commit -/
  toEpoch : String := ""
  seq : Option Nat := none
  d2 : String := ""
  committedAtMs : Nat := 0
  mapVersionC : Nat := 0
  /-- the grant (H3): one use, with a lifetime -/
  grantId : String := ""
  grantExpiresMs : Nat := 0
  /-- the live map version the grant was issued under (dg binds it) -/
  grantMapVersion : Nat := 0
  dg : String := ""
  /-- the operator's wall clock when the handover ended and this record began to be kept for the grant / the catch-up (0 = not kept yet);
      every wait of the I/O steps counts from it, so a restart of the operator does not restart a wait -/
  keptSinceMs : Nat := 0
  /-- the wall clock of the last grant send, so a grant that did not arrive is sent again at a bounded rate -/
  grantSentMs : Nat := 0
  deriving Repr, BEq, Inhabited

open Lean in
def LeftCopy.toJson (l : LeftCopy) : Json :=
  let optN := fun (k : String) (v : Option Nat) => match v with | some n => [(k, Json.num n)] | none => []
  Json.mkObj <|
    [("hid", Json.str l.hid), ("partition", Json.num l.partition), ("gen", Json.num l.gen),
     ("leaderEpoch", Json.num l.leaderEpoch), ("mapVersion", Json.num l.mapVersion),
     ("fromEpoch", Json.str l.fromEpoch), ("leftCopyId", Json.str l.leftCopyId),
     ("leftMasterId", Json.str l.leftMasterId), ("leftIncarnation", Json.str l.leftIncarnation),
     ("succMasterId", Json.str l.succMasterId), ("succIncarnation", Json.str l.succIncarnation),
     ("succCopyId", Json.str l.succCopyId), ("state", Json.str l.state.toString)]
    ++ (if l.fenceIntent then [("fenceIntent", Json.bool true)] else [])
    ++ optN "lastLsn" l.lastLsn
    ++ (if l.d01.isEmpty then [] else [("d01", Json.str l.d01)])
    ++ (if l.toEpoch.isEmpty then [] else [("toEpoch", Json.str l.toEpoch)])
    ++ optN "seq" l.seq
    ++ (if l.d2.isEmpty then [] else [("d2", Json.str l.d2)])
    ++ (if l.committedAtMs == 0 then [] else [("committedAtMs", Json.num l.committedAtMs)])
    ++ (if l.mapVersionC == 0 then [] else [("mapVersionC", Json.num l.mapVersionC)])
    ++ (if l.grantId.isEmpty then [] else
        [("grantId", Json.str l.grantId), ("grantExpiresMs", Json.num l.grantExpiresMs),
         ("grantMapVersion", Json.num l.grantMapVersion), ("dg", Json.str l.dg)])
    ++ (if l.keptSinceMs == 0 then [] else [("keptSinceMs", Json.num l.keptSinceMs)])
    ++ (if l.grantSentMs == 0 then [] else [("grantSentMs", Json.num l.grantSentMs)])

open Lean in
def LeftCopy.fromJson? (j : Json) : Option LeftCopy := do
  let s := fun (k : String) => (j.getObjValAs? String k).toOption
  let n := fun (k : String) => (j.getObjValAs? Nat k).toOption
  pure { hid := ← s "hid", partition := ← n "partition", gen := ← n "gen", leaderEpoch := ← n "leaderEpoch",
         mapVersion := ← n "mapVersion", fromEpoch := ← s "fromEpoch", leftCopyId := ← s "leftCopyId",
         leftMasterId := ← s "leftMasterId", leftIncarnation := ← s "leftIncarnation",
         succMasterId := ← s "succMasterId", succIncarnation := ← s "succIncarnation",
         succCopyId := ← s "succCopyId", state := ← (s "state").bind State.fromString?,
         fenceIntent := (j.getObjValAs? Bool "fenceIntent").toOption.getD false,
         lastLsn := n "lastLsn", d01 := (s "d01").getD "", toEpoch := (s "toEpoch").getD "",
         seq := n "seq", d2 := (s "d2").getD "", committedAtMs := (n "committedAtMs").getD 0,
         mapVersionC := (n "mapVersionC").getD 0, grantId := (s "grantId").getD "",
         grantExpiresMs := (n "grantExpiresMs").getD 0,
         grantMapVersion := (n "grantMapVersion").getD 0, dg := (s "dg").getD "",
         keptSinceMs := (n "keptSinceMs").getD 0, grantSentMs := (n "grantSentMs").getD 0 }

end FlareOperator.LeftCopy

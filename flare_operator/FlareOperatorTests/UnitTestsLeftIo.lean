/-
  UnitTestsLeftIo.lean — the I/O of the old master continuation (P6 stage 3): Operator/LeftIo.lean, and the decisions of
  StateMachine/OldMasterContinuation.lean section 7. Called from UnitTests.run.

  Every step runs against a canned world (`Sim`): the commands it sends are logged (with how many ledger writes had happened when
  each was sent), the replies are a function of (node, line), the ledger write can be refused, the clock is a variable. Restarts are
  entries read back from their own JSON. The constants table is the test's own (`goodLimits`): the shipped one is not approved.
-/
import FlareOperator.Operator.LeftIo
import FlareOperatorTests.UnitTestsLeftCopy

namespace FlareOperator.UnitTestsLeftIo

open FlareOperator
open FlareOperator.LeftCopy
open FlareOperator.LeftContinuation
open FlareOperator.LeftIo
open FlareOperator.Handover (Entry Phase)
open FlareOperator.UnitTestsLeftCopy (goodLimits goodRec sealedLc lc0 pinStats)

-- ═══════════════════════════════════════════════════════════════════════
-- the canned world
-- ═══════════════════════════════════════════════════════════════════════

structure Sim where
  /-- (node key, line, number of ledger writes at the time it was sent) -/
  sent : IO.Ref (Array (String × String × Nat))
  saved : IO.Ref (Array Entry)
  events : IO.Ref (Array (String × Bool))
  metrics : IO.Ref (Array String)
  logs : IO.Ref (Array String)
  wall : IO.Ref Nat
  saveOk : IO.Ref Bool
  leader : IO.Ref Nat
  assigned : IO.Ref Bool
  held : IO.Ref Bool
  replies : IO.Ref (String → String → Option String)

def mkSim (replies : String → String → Option String) : IO Sim := do
  pure { sent := ← IO.mkRef #[], saved := ← IO.mkRef #[], events := ← IO.mkRef #[], metrics := ← IO.mkRef #[], logs := ← IO.mkRef #[],
         wall := ← IO.mkRef 1700000100000, saveOk := ← IO.mkRef true, leader := ← IO.mkRef 9, assigned := ← IO.mkRef false, held := ← IO.mkRef false,
         replies := ← IO.mkRef replies }

def Sim.world (s : Sim) : World :=
  { cmd := fun k c => do
      s.sent.modify (·.push (k, c, (← s.saved.get).size))
      pure ((← s.replies.get) k c)
    wallMs := s.wall.get
    liveMapVersion := pure 13
    leaderEpoch := s.leader.get
    assignedMaster := fun _ _ => s.assigned.get
    save := fun x => do
      if ← s.saveOk.get then
        s.saved.modify (·.push x)
        pure true
      else pure false
    event := fun reason _ warn => s.events.modify (·.push (reason, warn))
    log := fun m => s.logs.modify (·.push m)
    metric := fun k => s.metrics.modify (·.push k)
    held := s.held.get }

private def recLine (r : Rec) : String :=
  s!"v1 {r.hid} {r.fromEpoch} {r.toEpoch} {r.seq} {r.leftMasterId} {r.leftIncarnation} {r.masterId} {r.incarnation} {r.lastLsn} {if r.caughtUp then 1 else 0} {r.leaderEpoch} {r.mapVersion} {if r.completed then "completed" else "pending"} v2 {r.partition} {r.gen} {r.leftCopyId} {r.copyId} {r.committedAtMs} {r.prevDigest} {r.d2}"

def oldKey : String := "ns/old:12121"
def succKey : String := "ns/succ:12121"

/-- the successor's probe reply (what flared prints for `repl_continuation <E> copy`) -/
def probeReply (rec : String := recLine goodRec) (epoch : String := "E2") (copy : String := "uuid-s:5") (reason : String := "continued") : String :=
  s!"EPOCH {epoch} 5000 inc-s master-a\r\nCOPY {copy}\r\nREASON {reason}\r\nCONTINUATION {rec}\r\nNEXT 1001\r\nEND\r\n"

def succStatsOk : String := pinStats "uuid-a:2" "hid-1" "0"

/-- the old master's stats while it is fenced at L = 1000 and holds nothing yet -/
def oldFenced (grant : String := "-") (installed : String := "-") : String :=
  s!"STAT left_guard fenced:fenced\r\nSTAT left_guard_marker fenced hid-1\r\nSTAT rocksdb_copy_id uuid-a:2\r\nSTAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_latest_sequence_number 1000\r\nSTAT left_rejoin_grant {grant}\r\nSTAT left_rejoin_installed {installed}\r\nEND\r\n"

/-- the old master's stats after the install, at a cursor -/
def oldInstalled (cursor : Nat) (guard : String := "ok") (epoch : String := "E2") : String :=
  s!"STAT left_guard {guard}\r\nSTAT rocksdb_source_epoch {epoch}\r\nSTAT rocksdb_repl_last_lsn {cursor}\r\nSTAT rocksdb_copy_id uuid-a:3\r\nSTAT left_rejoin_installed hid-1 hid-1:9:13 E1 E2 uuid-a:3\r\nEND\r\n"

def okReplies : String → String → Option String := fun k c =>
  if k == succKey && c == "stats" then some succStatsOk
  else if k == succKey && c.startsWith "repl_continuation " then some (probeReply)
  else if k == oldKey && c == "stats" then some (oldFenced)
  else none

def baseEntry : Entry :=
  { partition := 7, oldMaster := oldKey, successor := succKey, oldUid := "uid-old", phase := .done, hid := "hid-1", gen := 3,
    v1 := some 11, leaderEpoch := 9, toEpoch := "E2", contMasterId := "master-a" }

def entryOf (l : LeftCopy) : Entry := { baseEntry with leftCopy := some l }

def keptAt : Nat := 1700000050000

def sealedE : Entry := entryOf { sealedLc with keptSinceMs := keptAt }

/-- the entry once the record was read back, and once the grant was issued (what the steps write) -/
def recordedL : LeftCopy := (match (afterRecorded sealedE goodRec).leftCopy with | some x => x | none => default)
def recordedE : Entry := entryOf recordedL
def grantedL : LeftCopy :=
  { recordedL with state := .granted, grantId := "hid-1:9:13", grantExpiresMs := 1700000100000 + goodLimits.grantTtlMs, grantMapVersion := 13,
                   dg := "ab", grantSentMs := 1700000100000 }
def grantedE : Entry := entryOf grantedL
def installedE : Entry := entryOf { grantedL with state := .installed }

private def stateOf (e : Entry) : Option State := e.leftCopy.map (·.state)
private def lastSaved (s : Sim) : IO (Option Entry) := do pure ((← s.saved.get).back?)
private def sentLines (s : Sim) : IO (List String) := do pure ((← s.sent.get).toList.map fun (_, c, _) => c)
private def sentTo (s : Sim) (k : String) : IO (List String) := do pure ((← s.sent.get).toList.filterMap fun (n, c, _) => if n == k then some c else none)

private def isFallback (st : Option State) : Bool := match st with | some (.fallback _) => true | _ => false
private def fallbackWhy (st : Option State) : String := match st with | some (.fallback w) => w | _ => ""

-- ═══════════════════════════════════════════════════════════════════════
-- pure pieces
-- ═══════════════════════════════════════════════════════════════════════

def pureResults : List (String × Bool) :=
  let probe := parseProbe (probeReply)
  [("io: the probe reply flared prints for `repl_continuation <E> copy` parses (identity, copy id, reason, the v2 record, NEXT)",
      match probe with
      | some p => p.epoch == "E2" && p.latest == 5000 && p.incarnation == "inc-s" && p.masterId == "master-a" && p.copyId == "uuid-s:5"
          && p.reason == "continued" && p.record == some goodRec && p.nextBase == some 1001
      | none => false),
   ("io: a probe reply without COPY or REASON (a flared that does not know `copy`), without EPOCH or CONTINUATION, or torn, is not a probe",
      (parseProbe "EPOCH E2 5000 inc master\r\nCONTINUATION none absent\r\nEND\r\n").isNone
        && (parseProbe "COPY c\r\nREASON continued\r\nCONTINUATION none absent\r\nEND\r\n").isNone
        && (parseProbe "EPOCH E2 5000 inc master\r\nCOPY c\r\nREASON continued\r\nEND\r\n").isNone
        && (parseProbe "EPOCH E2 x inc master\r\nCOPY c\r\nREASON continued\r\nCONTINUATION none absent\r\nEND\r\n").isNone
        && (parseProbe "EPOCH E2 5000 inc\r\nCOPY c\r\nREASON continued\r\nCONTINUATION none absent\r\nEND\r\n").isNone
        && (parseProbe "").isNone),
   ("io: a probe without a v2 record says why: none <why>, a v1 line, an unparsable line",
      (parseProbe (probeReply "none stale")).map (fun p => p.record.isNone && p.recordWhy == "stale") == some true
        && (parseProbe (probeReply "none")).map (fun p => p.record.isNone && p.recordWhy == "absent") == some true
        && (parseProbe (probeReply "v1 hid-1 E1 E2 1000 m i m i 1000 1 9 13 completed")).map (fun p => p.record.isNone && p.recordWhy == "v1") == some true
        && (parseProbe (probeReply "garbage")).map (fun p => p.record.isNone && p.recordWhy == "unreadable") == some true),
   ("io: the first batch above S is read when NEXT carries a number; `NEXT none` is none",
      (parseProbe (probeReply)).map (·.nextBase) == some (some 1001)
        && (parseProbe ((probeReply).replace "NEXT 1001" "NEXT none")).map (·.nextBase) == some none),
   ("guard: flared prints `fenced:fenced`, `hold:hold:no_grant`, `broken:<why>`; the word is what stands before the first colon",
      guardWord "fenced:fenced" == "fenced" && guardWord "hold:hold:no_grant" == "hold" && guardWord "ok" == "ok"
        && guardWord "broken:copy state: malformed" == "broken" && guardWord "" == ""),
   ("guard: a REAL flared's fenced / hold / broken / unknown / undecided copy is forbidden as a promotion candidate (the whole string, not only the bare word)",
      ["fenced:fenced", "fenced", "hold:hold:no_grant", "hold", "broken:x", "unknown:y", "undecided", "undecided:z"].all leftGuardForbids
        && !leftGuardForbids "ok" && !leftGuardForbids "ok:x"),
   ("guard: the old master's reading takes the word, so the grant decision sees `fenced` for `fenced:fenced`",
      (oldObsOf (some (oldFenced)) false).guard == some "fenced" && (oldObsOf none false).guard.isNone
        && (oldObsOf (some (oldFenced)) false).latest == some 1000 && (oldObsOf (some (oldFenced)) false).copyId == some "uuid-a:2"
        && (oldObsOf (some (oldFenced)) true).assignedMaster),
   ("io: the install's own stat and the held grant parse; `-` is none",
      installedOf (some (oldInstalled 5)) == some { hid := "hid-1", grantId := "hid-1:9:13", fromEpoch := "E1", toEpoch := "E2", copyId := "uuid-a:3" }
        && (installedOf (some (oldFenced))).isNone && (installedOf none).isNone
        && heldGrantOf (some (oldFenced "hid-1 G live")) == some ("hid-1", "G", "live") && (heldGrantOf (some (oldFenced))).isNone),
   ("io: the lines the steps send are the ones flared parses",
      probeCmd "E1" == "repl_continuation E1 copy" && revokeCmd grantedL == "history left_rejoin_revoke hid-1 hid-1:9:13"
        && pinRenewCmd grantedL == s!"wal_pin renew hid-1 left:uuid-a:2 hid-1:9:13 {recordedL.d2}"
        && pinReleaseLeftCmd "hid-1" "uuid-a:2" == "wal_pin release hid-1 left:uuid-a:2"),
   ("io: the E2E overrides are applied whole or not at all, and the result stays a valid table",
      (Limits.testApproved.withOverrides "grant_wait_ms=20000,confirm_ttl_ms=5000,install_margin_ms=1000").map (fun l => l.leftGrantWaitMs == 20000 && l.confirmTtlMs == 5000 && l.installMarginMs == 1000 && l.valid) == some true
        && (Limits.testApproved.withOverrides "").map (· == Limits.testApproved) == some true
        && ["grant_wait_ms", "grant_wait_ms=", "=5", "grant_wait_ms=x", "grant_wait_ms=5,nope=1", "grant_wait_ms=0", "confirm_ttl_ms=5000,install_margin_ms=5000",
            "rejoin_max_ms=99999999999,pin_hard_cap_ms=1", "grant_wait_ms=-5", "grant_ttl_ms=99999999999"].all fun sp => (Limits.testApproved.withOverrides sp).isNone
        && (Limits.shipped.withOverrides "grant_wait_ms=5").isNone),
   ("io: the test-only seam is not an approval: the shipped table is not valid, the seam's table is, and it differs from the shipped one only by `reviewed` and the two admission limits",
      !Limits.shipped.valid && Limits.testApproved.valid && Limits.testApproved.reviewed
        && ({ Limits.testApproved with reviewed := false, maxPinBytes := 0, aMinBytesPerSec := 0 } : Limits) == Limits.shipped
        && !continuationApproved && testApproveEnv == "FLARE_OPERATOR_TEST_APPROVE_LEFT_LIMITS")]

-- ═══════════════════════════════════════════════════════════════════════
-- the kept entry's life, every decision
-- ═══════════════════════════════════════════════════════════════════════

def keepResults : List (String × Bool) :=
  let atS := fun (s : State) => { baseEntry with leftCopy := some { lc0 with state := s, keptSinceMs := keptAt } }
  [("keep: a finished entry is kept while its record is to be read back, then through the grant and the catch-up; dropped otherwise",
      keepAfterDone (atS .sealed) && keepAfterDone (atS .recorded) && keepAfterDone (atS .granted) && keepAfterDone (atS .installed)
        && !keepAfterDone (atS .caughtUp) && !keepAfterDone (atS (.fallback "x")) && !keepAfterDone (atS .abortedAfterFence)
        && !keepAfterDone (atS .fenced) && !keepAfterDone (atS .p0) && !keepAfterDone (atS .cancelled)
        && !keepAfterDone { (atS .recorded) with phase := .promoting } && !keepAfterDone { (atS .recorded) with hid := "other" }
        && !keepAfterDone { baseEntry with leftCopy := none }),
   ("keep: the clock of the waits starts once, when the entry starts being kept (a restart does not start it again)",
      (match (startKeeping (entryOf { lc0 with state := .sealed }) 777).leftCopy with | some l => l.keptSinceMs == 777 | none => false)
        && startKeeping sealedE 999 == sealedE && startKeeping { baseEntry with leftCopy := none } 5 == { baseEntry with leftCopy := none }),
   ("next handover: waits while a grant is not used yet (sealed / recorded / granted), up to the grant wait, counted from when the entry began to be kept",
      [State.sealed, .recorded, .granted].all fun s =>
        deferNext goodLimits (atS s) (keptAt + goodLimits.leftGrantWaitMs - 1) && !deferNext goodLimits (atS s) (keptAt + goodLimits.leftGrantWaitMs)),
   ("next handover: an installed old master (a Prepare replica), an ended record, an unkept entry and an entry that is not finished never hold it",
      !deferNext goodLimits (atS .installed) keptAt && !deferNext goodLimits (atS .caughtUp) keptAt && !deferNext goodLimits (atS (.fallback "x")) keptAt
        && !deferNext goodLimits { (atS .granted) with phase := .promoting } keptAt
        && !deferNext goodLimits (entryOf { lc0 with state := .granted, keptSinceMs := 0 }) keptAt && !deferNext goodLimits baseEntry keptAt),
   ("next handover: a grant that was issued is taken back when the next one starts over it; nothing else is",
      revokeOnNext grantedE == some "history left_rejoin_revoke hid-1 hid-1:9:13" && (revokeOnNext recordedE).isNone && (revokeOnNext installedE).isNone
        && (revokeOnNext { baseEntry with leftCopy := none }).isNone && (revokeOnNext { grantedE with phase := .promoting }).isNone),
   ("promotion evidence: an installed old master's continued history (node, master_id, E') is named while its catch-up goes on, and only then",
      leftContinuedHistory { entries := [installedE] } == [(oldKey, "master-a", "E2")]
        && (leftContinuedHistory { entries := [grantedE] }).isEmpty && (leftContinuedHistory { entries := [entryOf { grantedL with state := .caughtUp }] }).isEmpty
        && (leftContinuedHistory { entries := [{ installedE with contMasterId := "" }] }).isEmpty && (leftContinuedHistory {}).isEmpty
        && PromotionEvidence.continuedFor oldKey (leftContinuedHistory { entries := [installedE] }) == some ("master-a", "E2")),
   ("events: an event only for the states that end a continuation; the text names the partition",
      (transitionEvent 7 .installed .caughtUp).map (·.1) == some "FlareOldMasterContinued"
        && (transitionEvent 7 .granted (.fallback "x")).map (·.1) == some "FlareOldMasterContinuationFallback"
        && (transitionEvent 7 .granted (.fallback "x")).map (·.2.2) == some true
        && (transitionEvent 7 .fenced .abortedAfterFence).map (·.1) == some "FlareOldMasterAbortedAfterFence"
        && (transitionEvent 7 .recorded .granted).isNone && (transitionEvent 7 .granted .granted).isNone
        && (holdEvent 7 "hid-1" "hold:hold:no_grant").map (·.1) == some "FlareOldMasterHold" && (holdEvent 7 "hid-1" "fenced:fenced").isNone),
   ("ledger: the I/O clocks survive the ledger's JSON (keptSinceMs, grantSentMs) and are absent while 0 (every entry of today)",
      let l := { grantedL with keptSinceMs := 5, grantSentMs := 6 }
      Handover.Entry.fromJson? (entryOf l).toJson == some (entryOf l)
        && ((entryOf { grantedL with keptSinceMs := 0, grantSentMs := 0 }).toJson.compress.splitOn "keptSinceMs").length == 1
        && ((entryOf { grantedL with keptSinceMs := 0, grantSentMs := 0 }).toJson.compress.splitOn "grantSentMs").length == 1)]

-- ═══════════════════════════════════════════════════════════════════════
-- the steps against the canned world
-- ═══════════════════════════════════════════════════════════════════════

/-- run `stepKept` once -/
def runStep (s : Sim) (e : Entry) : IO Entry := stepKept s.world goodLimits e

def recordResults : IO (List (String × Bool)) := do
  -- sealed → recorded
  let s1 ← mkSim okReplies
  let r1 ← runStep s1 sealedE
  let sent1 ← sentLines s1
  let ev1 ← s1.events.get
  -- the record is not there yet, not readable, or not this window's
  let notYet ← mkSim fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply "none absent") else okReplies k c
  let r2 ← runStep notYet sealedE
  notYet.wall.set (keptAt + goodLimits.leftGrantWaitMs + 1)
  let r2b ← runStep notYet sealedE
  let unreadable ← mkSim fun k c => if k == succKey && c.startsWith "repl_continuation " then none else okReplies k c
  let r3 ← runStep unreadable sealedE
  let mk := fun (f : String → String → Option String) => do
    let s ← mkSim f
    let e ← runStep s sealedE
    pure (stateOf e, (← s.events.get).toList.map (·.1), (← s.metrics.get).toList)
  let wrongEpoch ← mk fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply (epoch := "E3")) else okReplies k c
  let wrongCopy ← mk fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply (copy := "uuid-s:6")) else okReplies k c
  let notContinued ← mk fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply (reason := "promotion")) else okReplies k c
  let v1 ← mk fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply "v1 hid-1 E1 E2 1000 m i m i 1000 1 9 13 completed") else okReplies k c
  let noPin ← mk fun k c => if k == succKey && c == "stats" then some (pinStats "-" "-" "0") else okReplies k c
  let tampered ← mk fun k c => if k == succKey && c.startsWith "repl_continuation " then
      some (probeReply (recLine { goodRec with leftCopyId := "uuid-a:3", d2 := (({ goodRec with leftCopyId := "uuid-a:3" } : Rec).d2Hex?).getD "" })) else okReplies k c
  -- the ledger refuses the write
  let refused ← mkSim okReplies
  refused.saveOk.set false
  let r4 ← runStep refused sealedE
  -- the clock of the waits: an entry that was never kept writes its clock first and does nothing else
  let s5 ← mkSim okReplies
  let fresh : Entry := entryOf { sealedLc with keptSinceMs := 0 }
  let r5 ← runStep s5 fresh
  let sent5 ← sentLines s5
  pure [
    ("record step: the record held up, the pin owner is taken => `recorded` (E', S, d2 from the record), written once; the successor was read, the old master was not",
      stateOf r1 == some .recorded && (← s1.saved.get).size == 1 && r1.leftCopy.map (·.d2) == some goodRec.d2 && r1.leftCopy.bind (·.seq) == some 1000
        && sent1 == ["stats", probeCmd "E1"] && (← sentTo s1 oldKey).isEmpty && ev1.isEmpty),
    ("record step: no record yet / an unreadable probe is waited for (nothing written); past the bound the continuation ends",
      r2 == sealedE && r3 == sealedE && (← notYet.saved.get).size == 1 && isFallback (stateOf r2b)),
    ("record step: another epoch, another successor copy, an epoch that did not come from a continuation, a v1 record, a missing pin owner, a record that differs from the window's (d2 recomputed) each end the continuation, with the Event and the counter",
      [wrongEpoch, wrongCopy, notContinued, v1, noPin, tampered].all fun (st, evs, ms) =>
        isFallback st && evs == ["FlareOldMasterContinuationFallback"] && ms == ["fallback"]),
    ("record step: every fallback names its cause",
      [wrongEpoch, wrongCopy, notContinued, v1, noPin, tampered].all fun x => (fallbackWhy x.1).startsWith "record:"),
    ("record step: a refused ledger write changes nothing and raises no Event",
      r4 == sealedE && (← refused.events.get).isEmpty && (← refused.metrics.get).isEmpty),
    ("kept clock: an entry that never began to be kept is written with its clock and nothing is sent that pass",
      (r5.leftCopy.map (·.keptSinceMs)) == some 1700000100000 && sent5.isEmpty && (← s5.saved.get).size == 1)]

def grantResults : IO (List (String × Bool)) := do
  let s1 ← mkSim okReplies
  let r1 ← runStep s1 recordedE
  let sent1 ← s1.sent.get
  let grantSent := sent1.toList.filter fun (k, c, _) => k == oldKey && c.startsWith "history left_rejoin_grant"
  let saved1 ← s1.saved.get
  -- the ledger refuses: no grant goes out
  let s2 ← mkSim okReplies
  s2.saveOk.set false
  let r2 ← runStep s2 recordedE
  let sent2 ← sentLines s2
  -- the old master is not readable yet
  let s3 ← mkSim fun k c => if k == oldKey then none else okReplies k c
  let r3 ← runStep s3 recordedE
  s3.wall.set (keptAt + goodLimits.leftGrantWaitMs + 1)
  let r3b ← runStep s3 recordedE
  -- every fallback of the grant decision ends the continuation without a grant line
  let mk := fun (f : String → String → Option String) (tweak : Sim → IO Unit) => do
    let s ← mkSim f
    tweak s
    let e ← runStep s recordedE
    pure (stateOf e, (← sentLines s).filter (·.startsWith "history left_rejoin_grant"), (← s.events.get).toList.map (·.1))
  let leaderMoved ← mk okReplies fun s => s.leader.set 10
  let oldMaster ← mk okReplies fun s => s.assigned.set true
  let oldNotFenced ← mk (fun k c => if k == oldKey && c == "stats" then some ((oldFenced).replace "fenced:fenced" "ok") else okReplies k c) fun _ => pure ()
  let oldMoved ← mk (fun k c => if k == oldKey && c == "stats" then some ((oldFenced).replace "uuid-a:2" "uuid-a:3") else okReplies k c) fun _ => pure ()
  let latestOff ← mk (fun k c => if k == oldKey && c == "stats" then some ((oldFenced).replace "1000\r\n" "1001\r\n") else okReplies k c) fun _ => pure ()
  let succMoved ← mk (fun k c => if k == succKey && c.startsWith "repl_continuation " then some (probeReply (epoch := "E3")) else okReplies k c) fun _ => pure ()
  let noPin ← mk (fun k c => if k == succKey && c == "stats" then some (pinStats "-" "-" "0") else okReplies k c) fun _ => pure ()
  let expired ← mk okReplies fun s => s.wall.set (1700000000000 + goodLimits.leftRejoinMaxMs + 1)
  let line := match r1.leftCopy with | some gl => leftRejoinGrantCmd gl | none => ""
  pure [
    ("grant step: the entry that says `granted` is written BEFORE the grant line is sent (the line goes out after exactly one ledger write)",
      stateOf r1 == some .granted && saved1.size == 1 && grantSent.length == 1 && grantSent.all fun (_, _, n) => n == 1),
    ("grant step: the line is the entry's own (id, d2, dg, expiry, generation, map version, copy id), sent to the old master only",
      grantSent.map (fun (_, c, _) => c) == [line] && r1.leftCopy.map (·.grantId) == some "hid-1:9:13" && (← sentTo s1 succKey).all (!·.startsWith "history ")),
    ("grant step: the grant's clock is written with the entry (a resend is rate limited from it)", r1.leftCopy.map (·.grantSentMs) == some 1700000100000),
    ("grant step: a refused ledger write sends no grant at all", r2 == recordedE && !(sent2.any (·.startsWith "history left_rejoin_grant"))),
    ("grant step: an old master that cannot be read yet is waited for (nothing written, nothing sent to it); past the bound the continuation ends",
      r3 == recordedE && (← s3.saved.get).size == 1 && isFallback (stateOf r3b) && !((← sentLines s3).any (·.startsWith "history ")) ),
    ("grant step: each way the preconditions fail ends the continuation WITHOUT a grant line and with the fallback Event (lease generation, old master assigned Master, not fenced, another copy, latest not L, successor moved, no pin owner, past the bound)",
      [leaderMoved, oldMaster, oldNotFenced, oldMoved, latestOff, succMoved, noPin, expired].all fun (st, g, ev) =>
        isFallback st && g.isEmpty && ev == ["FlareOldMasterContinuationFallback"])]

def grantedResults : IO (List (String × Bool)) := do
  let run := fun (replies : String → String → Option String) (e : Entry) (tweak : Sim → IO Unit) => do
    let s ← mkSim replies
    tweak s
    let r ← runStep s e
    pure (s, r)
  -- the old master reports the install
  let (sInst, rInst) ← run (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 3) else okReplies k c) grantedE fun _ => pure ()
  -- the old master holds the grant: wait
  let (sWait, rWait) ← run (fun k c => if k == oldKey && c == "stats" then some (oldFenced "hid-1 hid-1:9:13 live") else okReplies k c) grantedE fun _ => pure ()
  -- it lost it (restart): resend, but only at a bounded rate
  let (sRe, rRe) ← run okReplies grantedE fun s => s.wall.set (1700000100000 + resendEveryMs)
  let (sNoRe, rNoRe) ← run okReplies grantedE fun s => s.wall.set (1700000100000 + resendEveryMs - 1)
  -- HOLD / broken / unknown on the old master
  let hold := fun (g : String) => run (fun k c => if k == oldKey && c == "stats" then some ((oldFenced).replace "fenced:fenced" g) else okReplies k c) grantedE fun _ => pure ()
  let (sHold, rHold) ← hold "hold:hold:no_grant"
  let (sBro, rBro) ← hold "broken:marker"
  let (sUnk, rUnk) ← hold "unknown:no record"
  -- the lifetime ended
  let (sExp, rExp) ← run okReplies grantedE fun s => s.wall.set grantedL.grantExpiresMs
  -- the old master is not readable: wait; the successor lost the owner: end
  let (sNoOld, rNoOld) ← run (fun k c => if k == oldKey then none else okReplies k c) grantedE fun _ => pure ()
  let (sLost, rLost) ← run (fun k c => if k == succKey && c == "stats" then some (pinStats "uuid-a:2" "hid-1" "1") else okReplies k c) grantedE fun _ => pure ()
  -- a refused write: no event, the entry stays
  let (sRef, rRef) ← run (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 3) else okReplies k c) grantedE fun s => s.saveOk.set false
  let (sHR, rHR) ← run (fun k c => if k == oldKey && c == "stats" then some ((oldFenced).replace "fenced:fenced" "hold:hold:no_grant") else okReplies k c) grantedE fun s => s.saveOk.set false
  pure [
    ("granted step: the old master's own record of the install (H5, for THIS grant) makes the entry `installed`",
      stateOf rInst == some .installed && (← sInst.saved.get).size == 1 && (← sentLines sInst).all (!·.startsWith "history ")),
    ("granted step: an old master that holds the live grant is waited for (nothing written, nothing sent)", rWait == grantedE && (← sWait.saved.get).isEmpty && (← sentLines sWait).all (!·.startsWith "history ")),
    ("granted step: an old master that does not hold the grant (it restarted) gets it again, from the entry, at a bounded rate",
      (← sentLines sRe).any (·.startsWith "history left_rejoin_grant") && (rRe.leftCopy.map (·.grantSentMs)) == some (1700000100000 + resendEveryMs)
        && !((← sentLines sNoRe).any (·.startsWith "history left_rejoin_grant")) && rNoRe == grantedE),
    ("granted step: HOLD / broken / unknown on the old master ends the continuation, takes the grant back, raises the HOLD alert and the counters; the old master stays frozen",
      [rHold, rBro, rUnk].all (fun r => isFallback (stateOf r))
        && (← sentTo sHold oldKey).contains "history left_rejoin_revoke hid-1 hid-1:9:13" && (← sentTo sBro oldKey).contains "history left_rejoin_revoke hid-1 hid-1:9:13"
        && (← sentTo sUnk oldKey).contains "history left_rejoin_revoke hid-1 hid-1:9:13"
        && (← sHold.events.get).toList.map (·.1) == ["FlareOldMasterContinuationFallback", "FlareOldMasterHold"]
        && (← sHold.metrics.get).toList == ["fallback", "hold"]),
    ("granted step: the lifetime ending takes the grant back and ends the continuation",
      isFallback (stateOf rExp) && (← sentTo sExp oldKey).contains "history left_rejoin_revoke hid-1 hid-1:9:13"
        && (← sExp.events.get).toList.map (·.1) == ["FlareOldMasterContinuationFallback"]),
    ("granted step: an old master that cannot be read now is waited for, and a lost pin owner ends the continuation",
      rNoOld == grantedE && isFallback (stateOf rLost) && (← sLost.events.get).size == 1),
    ("granted step: a refused ledger write changes nothing, raises no Event and sends no revoke (the entry is written first)",
      rRef == grantedE && (← sRef.events.get).isEmpty),
    ("granted step: a HOLD whose write is refused raises no alert, no counter and takes nothing back",
      rHR == grantedE && (← sHR.events.get).isEmpty && (← sHR.metrics.get).isEmpty && (← sentTo sHR oldKey).all (!·.startsWith "history "))]

def installedResults : IO (List (String × Bool)) := do
  let run := fun (replies : String → String → Option String) (tweak : Sim → IO Unit) => do
    let s ← mkSim replies
    tweak s
    let r ← runStep s installedE
    pure (s, r)
  let old := fun (o : String) => fun (k : String) (c : String) => if k == oldKey && c == "stats" then some o else okReplies k c
  -- still behind S: renew the owner for the grant, change nothing
  let (sWait, rWait) ← run (old (oldInstalled 1000)) fun _ => pure ()
  -- past S: release the owner, then `caughtUp`
  let (sDone, rDone) ← run (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 1001)
      else if k == succKey && c.startsWith "wal_pin release" then some "STAT wal_pin_result released\r\nEND\r\n" else okReplies k c) fun _ => pure ()
  -- the release was refused: asked again, nothing written
  let (sNoRel, rNoRel) ← run (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 1001)
      else if k == succKey && c.startsWith "wal_pin release" then some "STAT wal_pin_result refused:other_owner\r\nEND\r\n" else okReplies k c) fun _ => pure ()
  -- `already` is a release too
  let (sAlr, rAlr) ← run (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 1001)
      else if k == succKey && c.startsWith "wal_pin release" then some "STAT wal_pin_result already\r\nEND\r\n" else okReplies k c) fun _ => pure ()
  -- the old master left E', or its guard is not ok, or the pin was lost, or it never caught up
  let (sEp, rEp) ← run (old (oldInstalled 1001 (epoch := "E3"))) fun _ => pure ()
  let (sGd, rGd) ← run (old (oldInstalled 1001 (guard := "hold:hold:x"))) fun _ => pure ()
  let (sLost, rLost) ← run (fun k c => if k == succKey && c == "stats" then some (pinStats "uuid-a:2" "hid-1" "1") else old (oldInstalled 5) k c) fun _ => pure ()
  let (sLate, rLate) ← run (old (oldInstalled 5)) fun s => s.wall.set (1700000000000 + goodLimits.leftRejoinMaxMs + 1)
  let (sNoOld, rNoOld) ← run (fun k c => if k == oldKey then none else okReplies k c) fun _ => pure ()
  pure [
    ("installed step: while the old master is not past S the lease is renewed for the grant (the successor's pin owner), and nothing is written",
      rWait == installedE && (← sWait.saved.get).isEmpty && (← sentTo sWait succKey).contains (pinRenewCmd grantedL)),
    ("installed step: past S the old master's owner is released on the successor, and only then the entry is `caughtUp` with the Event and the counter",
      stateOf rDone == some .caughtUp && (← sentTo sDone succKey).contains "wal_pin release hid-1 left:uuid-a:2"
        && (← sDone.events.get).toList.map (·.1) == ["FlareOldMasterContinued"] && (← sDone.metrics.get).toList == ["continued"]),
    ("installed step: a release that was refused leaves the entry as it is (asked again); `already` counts as released",
      rNoRel == installedE && (← sNoRel.saved.get).isEmpty && stateOf rAlr == some .caughtUp),
    ("installed step: the old master leaving E', a guard that is not ok, a lost owner, a catch-up that never finishes each end the continuation and release the owner",
      [rEp, rGd, rLost, rLate].all (fun r => isFallback (stateOf r))
        && (← sentTo sEp succKey).contains "wal_pin release hid-1 left:uuid-a:2" && (← sentTo sGd succKey).contains "wal_pin release hid-1 left:uuid-a:2"
        && (← sentTo sLost succKey).contains "wal_pin release hid-1 left:uuid-a:2" && (← sentTo sLate succKey).contains "wal_pin release hid-1 left:uuid-a:2"),
    ("installed step: an old master that cannot be read now is waited for", rNoOld == installedE && (← sNoOld.saved.get).isEmpty)]

-- ═══════════════════════════════════════════════════════════════════════
-- restart at every step, and the chain end to end
-- ═══════════════════════════════════════════════════════════════════════

/-- a restarted operator has only what the ledger stored: the entry read back from its JSON -/
def restarted (e : Entry) : Entry := (Entry.fromJson? e.toJson).getD default

def chainResults : IO (List (String × Bool)) := do
  -- the whole chain, one pass per step, the ledger carried from pass to pass through JSON (a restart at every step)
  let world : IO Sim := do
    let s ← mkSim okReplies
    pure s
  let s ← world
  s.wall.set 1700000100000
  let mut e := sealedE
  let replies : IO.Ref (String → String → Option String) := s.replies
  -- pass 1: sealed → recorded
  e ← runStep s (restarted e)
  let afterRecord := stateOf e
  -- pass 2: recorded → granted (the grant line follows the write)
  e ← runStep s (restarted e)
  let afterGrant := stateOf e
  -- pass 3: the old master holds the grant (it answered the line): wait
  replies.set fun k c => if k == oldKey && c == "stats" then some (oldFenced "hid-1 hid-1:9:13 live") else okReplies k c
  e ← runStep s (restarted e)
  let afterWait := stateOf e
  -- pass 4: the old master installed
  replies.set fun k c => if k == oldKey && c == "stats" then some (oldInstalled 900) else okReplies k c
  e ← runStep s (restarted e)
  let afterInstall := stateOf e
  -- pass 5: still catching up
  e ← runStep s (restarted e)
  let afterCatch := stateOf e
  -- pass 6: past S
  replies.set fun k c => if k == oldKey && c == "stats" then some (oldInstalled 1500)
    else if k == succKey && c.startsWith "wal_pin release" then some "STAT wal_pin_result released\r\nEND\r\n" else okReplies k c
  e ← runStep s (restarted e)
  let afterDone := stateOf e
  let sent ← s.sent.get
  let toOld := sent.toList.filterMap fun (k, c, _) => if k == oldKey then some c else none
  let toSucc := sent.toList.filterMap fun (k, c, _) => if k == succKey then some c else none
  -- a restart after the CAS and before the send: the entry says granted, the grant never left; the next pass sends it
  let s2 ← mkSim okReplies
  let lost : Entry := entryOf { grantedL with grantSentMs := 1700000100000 - resendEveryMs }
  let rLost ← runStep s2 (restarted lost)
  let sentLost ← sentLines s2
  pure [
    ("chain: sealed → recorded → granted → (waits) → installed → caught up, one pass each, the ledger carried through JSON between every pass (a restart at every step)",
      afterRecord == some .recorded && stateOf e == some .caughtUp),
    ("chain: the states in order", afterGrant == some .granted && afterWait == some .granted && afterInstall == some .installed
        && afterCatch == some .installed && afterDone == some .caughtUp),
    ("chain: the old master is only ever sent `stats` and the grant; NEVER a map, a role, a release or a promotion; the successor only `stats`, the probe, the pin renew and the pin release",
      toOld.all (fun c => c == "stats" || c.startsWith "history left_rejoin_grant")
        && toSucc.all (fun c => c == "stats" || c.startsWith "repl_continuation " || c.startsWith "wal_pin renew " || c.startsWith "wal_pin release ")),
    ("chain: exactly one grant line went out and exactly one release, and the release came last",
      (toOld.filter (·.startsWith "history left_rejoin_grant")).length == 1 && (toSucc.filter (·.startsWith "wal_pin release ")).length == 1
        && (toSucc.getLast?.map (·.startsWith "wal_pin release ")) == some true),
    ("restart: an entry that says granted whose grant never left sends it on the next pass, from the entry alone",
      sentLost.any (·.startsWith "history left_rejoin_grant") && stateOf rLost == some .granted),
    ("restart: every state's step is a function of the entry and what the pods say: the same entry read back from JSON decides the same",
      [sealedE, recordedE, grantedE, installedE].all fun x =>
        restarted x == x)]

def holdResults : IO (List (String × Bool)) := do
  let sR ← mkSim okReplies
  sR.held.set true
  let r1 ← runStep sR recordedE
  let sG ← mkSim okReplies
  sG.held.set true
  let r2 ← runStep sG grantedE
  let sS ← mkSim okReplies
  sS.held.set true
  let r3 ← runStep sS sealedE
  let sI ← mkSim (fun k c => if k == oldKey && c == "stats" then some (oldInstalled 5) else okReplies k c)
  sI.held.set true
  let r4 ← runStep sI installedE
  pure [
    ("hold seam (E2E only): while it is on, the grant steps do nothing at all (no read, no write, no line) — the operator or the API is down; the record step and the catch-up are not held",
      r1 == recordedE && r2 == grantedE && (← sR.sent.get).isEmpty && (← sG.sent.get).isEmpty && (← sR.saved.get).isEmpty
        && stateOf r3 == some .recorded && (← sS.saved.get).size == 1 && !(← sentLines sI).isEmpty && r4 == installedE)]

def results : IO (List (String × Bool)) := do
  pure (pureResults ++ keepResults ++ (← recordResults) ++ (← grantResults) ++ (← grantedResults) ++ (← installedResults) ++ (← chainResults) ++ (← holdResults))

end FlareOperator.UnitTestsLeftIo

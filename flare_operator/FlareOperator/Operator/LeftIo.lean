/-
  Operator/LeftIo.lean — the I/O of the old master continuation (docs/design-old-master-continuation.md, stage 3).
  The decisions are in StateMachine/OldMasterContinuation.lean (section 7); this file sends the lines, reads the answers and writes the
  ledger, one step per kept entry per pass:

      sealed   → read the successor (`repl_continuation <E> copy`, its stats): the record is re-checked (R-D1..R-D4) and the pin owner
                 confirmed → `recorded`, or the continuation ends (`fallback`)
      recorded → the grant decision from the old master's own reading and the successor's: CAS the ledger (`granted`), THEN send the
                 grant line (`history left_rejoin_grant`) — an entry that says granted is never behind a grant that was sent
      granted  → the old master's stats say whether it installed (`installed`), whether it holds the grant (else it is sent again),
                 whether it is on HOLD, or the lifetime ended (the grant is taken back: `left_rejoin_revoke`, best effort)
      installed→ monitor the catch-up; the pin owner's lease is renewed for the grant (`wal_pin renew`); past S → `wal_pin release
                 <hid> left:<copy_id>` → `caughtUp`

  Every failure to read is a wait; every mismatch is a fallback to the existing rebuild / discard-before-copy; nothing here ever releases
  the old master or promotes it, and nothing sends a map. The whole thing is behind the entry's mark, which the operator sets only with
  an approved constants table (or the test-only seam of LeftCopy.lean).

  All of the world goes through `World`, so the unit checks run every step against canned replies and a ledger that can refuse a write.
-/
import FlareOperator.StateMachine.OldMasterContinuation

namespace FlareOperator.LeftIo

open FlareOperator.LeftCopy
open FlareOperator.LeftContinuation
open FlareOperator.Handover (Entry Phase)
open FlareOperator.HandoverDrive (statLine historyResult)

/-- What the steps need from the world. `cmd key line` is one command to the flared behind the node key (`none` = no whole answer);
    `save` writes the ledger with this entry in it (a compare-and-swap; `false` = not written, and then nothing is sent for it). -/
structure World where
  cmd : String → String → IO (Option String)
  wallMs : IO Nat
  liveMapVersion : IO Nat
  leaderEpoch : IO Nat
  /-- the map assigns this node Master of the partition -/
  assignedMaster : String → Nat → IO Bool
  save : Entry → IO Bool
  event : String → String → Bool → IO Unit
  log : String → IO Unit
  /-- one tick of a process-wide counter: `continued`, `fallback`, `hold` -/
  metric : String → IO Unit
  /-- TEST SEAM (E2E only, never set in production): true while the file of FLARE_TEST_LEFT_HOLD_FILE exists. The grant steps then do nothing at
      all, as if the operator or the API were down: the old master gets no grant (the sticky HOLD of design 8.2). -/
  held : IO Bool := pure false

/-- a grant that did not arrive is sent again at most this often -/
def resendEveryMs : Nat := 5000

/-- Writes `after` when it differs from `before`; the events of its state change follow a successful write only. -/
private def commit (w : World) (before after : Entry) : IO Entry := do
  if after == before then return before
  if ← w.save after then
    match before.leftCopy, after.leftCopy with
    | some b, some a =>
      if let some (reason, msg, warn) := transitionEvent after.partition b.state a.state then
        w.event reason msg warn
        match a.state with
        | .caughtUp => w.metric "continued"
        | .fallback _ => w.metric "fallback"
        | _ => pure ()
    | _, _ => pure ()
    return after
  return before

private def setState (e : Entry) (s : State) : Entry :=
  match e.leftCopy with
  | some l => { e with leftCopy := some { l with state := s } }
  | none => e

private def withL (e : Entry) (f : LeftCopy → LeftCopy) : Entry :=
  match e.leftCopy with
  | some l => { e with leftCopy := some (f l) }
  | none => e

/-- the successor and the old master read together (one reading each, never one answer for both) -/
private def read2 (w : World) (e : Entry) : IO (Option String × Option String) := do
  let old ← w.cmd e.oldMaster "stats"
  let succ ← w.cmd e.successor "stats"
  pure (old, succ)

/-- SEALED (the window ended): the record is read back and re-checked. -/
def recordStep (w : World) (limits : Limits) (e : Entry) (l : LeftCopy) (now : Nat) : IO Entry := do
  let succStats ← w.cmd e.successor "stats"
  let probe := (← w.cmd e.successor (probeCmd l.fromEpoch)).bind parseProbe
  let live ← w.liveMapVersion
  match recordDecision limits l e.toEpoch live 0 now succStats probe with
  | .recorded r => commit w e (afterRecorded e r)
  | .fallback why =>
    w.log s!"old master continuation p{e.partition}: the record does not hold up ({why}); the old master is not continued"
    commit w e (setState e (.fallback s!"record:{why}"))
  | .wait why =>
    if now > l.keptSinceMs + limits.leftGrantWaitMs then
      commit w e (setState e (.fallback s!"record:{why} (not readable within the bound)"))
    else pure e

/-- RECORDED: the grant decision, then CAS, then the line. -/
def grantStep (w : World) (limits : Limits) (e : Entry) (l : LeftCopy) (now : Nat) : IO Entry := do
  let (old, succStats) ← read2 w e
  let probe := (← w.cmd e.successor (probeCmd l.fromEpoch)).bind parseProbe
  let assigned ← w.assignedMaster e.oldMaster e.partition
  let leaderEpoch ← w.leaderEpoch
  let mapVersion ← w.liveMapVersion
  let g := grantInputsOf now leaderEpoch mapVersion probe succStats (oldObsOf old assigned)
  let d := grantDecision limits l g
  match d with
  | .wait why =>
    if now > l.keptSinceMs + limits.leftGrantWaitMs then
      commit w e (setState e (.fallback s!"grant: the old master was not ready ({why}) within the bound"))
    else pure e
  | .fallback why =>
    w.log s!"old master continuation p{e.partition}: no grant ({why.label}); the old master is not continued"
    commit w e (afterGrant e d)
  | .issue _ _ _ _ =>
    -- the entry that says granted is written BEFORE the grant is sent
    let e1 := withL (afterGrant e d) fun x => { x with grantSentMs := now }
    let e2 ← commit w e e1
    if e2 == e then return e
    match e2.leftCopy with
    | some gl =>
      let r ← w.cmd e.oldMaster (sendGrantCmd gl)
      w.log s!"old master continuation p{e.partition}: grant {gl.grantId} sent to {e.oldMaster}: {(r.bind historyResult).getD "no answer"}"
    | none => pure ()
    pure e2

/-- GRANTED: has the old master installed, is it on HOLD, did the grant run out; or does it need the grant again. -/
def grantedStep (w : World) (limits : Limits) (e : Entry) (l : LeftCopy) (now : Nat) : IO Entry := do
  let (old, succ) ← read2 w e
  let endIt := fun (why : String) => do
    -- the entry that says the continuation ended is written FIRST; then the grant is taken back, best effort: flared's latch and guard
    -- are the safety, this only tidies. A refused write sends nothing (the next pass decides again)
    let e' ← commit w e (setState e (.fallback why))
    if e' != e then
      let _ ← w.cmd e.oldMaster (revokeCmd l)
    pure e'
  match grantedAct l now old succ with
  | .installed => commit w e (setState e .installed)
  | .expired => endIt "the grant ran out before the old master installed"
  | .held why =>
    let e' ← endIt why
    -- the HOLD alert follows the write that records it (a refused write raises nothing, and nothing twice)
    if e' != e then
      if let some (reason, msg, warn) := holdEvent e.partition l.hid ((old.bind (statLine · "left_guard")).getD "hold") then
        w.event reason msg warn
        w.metric "hold"
    pure e'
  | .pinLost => endIt "the successor lost the old master's WAL pin owner"
  | .resend =>
    if now ≥ l.grantSentMs + resendEveryMs then
      let r ← w.cmd e.oldMaster (sendGrantCmd l)
      w.log s!"old master continuation p{e.partition}: grant {l.grantId} sent again to {e.oldMaster}: {(r.bind historyResult).getD "no answer"}"
      commit w e (withL e fun x => { x with grantSentMs := now })
    else pure e
  | .wait => pure e

/-- INSTALLED: monitor the catch-up; renew the owner's lease; past S, release the owner. -/
def installedStep (w : World) (limits : Limits) (e : Entry) (l : LeftCopy) (now : Nat) : IO Entry := do
  let (old, succ) ← read2 w e
  let release := fun (_ : Unit) => w.cmd e.successor (pinReleaseLeftCmd l.hid l.leftCopyId)
  let endIt := fun (why : String) => do
    let e' ← commit w e (setState e (.fallback why))
    if e' != e then
      let _ ← release ()
    pure e'
  match installedAct limits l now old succ with
  | .caughtUp =>
    let r ← release ()
    if releaseOk r then commit w e (setState e .caughtUp)
    else
      w.log s!"old master continuation p{e.partition}: the old master is past S but the pin owner was not released ({(r.bind (statLine · "wal_pin_result")).getD "no answer"}); asked again"
      pure e
  | .reswitched why => endIt s!"after the install: {why}"
  | .pinLost => endIt "after the install: the successor lost the old master's WAL pin owner"
  | .timedOut => endIt "after the install: the old master did not catch up within the rejoin bound"
  | .wait =>
    -- the lease is renewed for the grant the old master was confirmed for (bounded by the owner's absolute cap)
    let _ ← w.cmd e.successor (pinRenewCmd l)
    pure e

/-- ONE PASS over a kept entry (phase `done`, a record that goes on). Returns the entry as it stands afterwards. The clock of every wait
    starts when the entry first starts being kept (it is written with the first change). -/
def stepKept (w : World) (limits : Limits) (e : Entry) : IO Entry := do
  let some l := e.leftCopy | return e
  if l.hid != e.hid || !l.state.live || e.phase != .done then return e
  let now ← w.wallMs
  if l.keptSinceMs == 0 then
    -- the clock of the waits: written first, so a restart of the operator does not start them again
    let e1 := startKeeping e now
    let e2 ← commit w e e1
    if e2 == e then return e
    return e2
  match l.state with
  | .sealed => recordStep w limits e l now
  | .recorded => if ← w.held then pure e else grantStep w limits e l now
  | .granted => if ← w.held then pure e else grantedStep w limits e l now
  | .installed => installedStep w limits e l now
  | _ => pure e

end FlareOperator.LeftIo

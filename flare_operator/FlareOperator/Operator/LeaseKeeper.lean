/-
  Operator/LeaseKeeper.lean - the leader lease renewed on its own clock, not
  once per reconcile pass (flare-operator-slow-reconcile).

  The lease lasts 15 s. The loop used to renew it once at the top of each
  pass, so a pass longer than 15 s let it lapse: the standby took it over
  (generation + 1) and this process saw another holder and exited
  (`LOST LEASE -- exiting`, every 10-15 min under a production bulk fill, passes of
  18-31 s). The keeper renews every `periodMs` (a third of the lease) while a
  pass runs.

  Safety (what is NOT changed):
  * the keeper only RENEWS, and only when the holder is still this identity
    (`renewLease` tests `spec.holderIdentity`; a standby's takeover tests the
    resourceVersion, so they cannot both succeed). It never acquires and never
    touches `leaseTransitions`, the leadership generation that fences every
    broadcast version. Another holder seen = lost = the process exits, as it
    always did.
  * the broadcast fences stay: `holdLeaseNow` before every topology send and
    commit still renews and confirms with a margin, on the pass's own thread.
  * a transient API failure is not a loss while the last renewal is younger
    than the lease; after that the lease may be someone else's, so the keeper
    reports lost (fail closed) as the old loop did on the first failure.
  * a pass that never ends must not keep leadership for ever: once the pass
    has run longer than `passDeadlineMs` the keeper stops and reports lost.
-/

namespace FlareOperator.LeaseKeeper

inductive Renewal where
  /-- This identity holds the lease and the renew was accepted. -/
  | renewed
  /-- Another identity holds it (or the lease is not ours any more). -/
  | otherHolder
  /-- The lease could not be read or the renew failed (API slow or down), or the
      result is unknown (the call timed out: it may have landed late). -/
  | failed
  /-- This identity holds it but the leadership epoch (`leaseTransitions`)
      is not the one known: a takeover happened in between. -/
  | epochChanged
  deriving BEq, Repr, Inhabited

inductive Verdict where
  | keep
  | lost (why : String)
  deriving BEq, Repr

/-- One keeper decision. `sinceOkMs` = time since the last accepted renewal;
    `passAgeMs` = how long the running pass has been going (0 when none). -/
def decide (r : Renewal) (sinceOkMs leaseMs passAgeMs passDeadlineMs : Nat) : Verdict :=
  if passDeadlineMs > 0 && passAgeMs > passDeadlineMs then
    .lost s!"the pass has run {passAgeMs}ms, past its {passDeadlineMs}ms deadline; leadership is not held for a pass that does not end"
  else match r with
    | .renewed => .keep
    | .otherHolder => .lost "another holder has the lease"
    | .epochChanged => .lost "the leadership epoch changed"
    | .failed =>
      if sinceOkMs ≥ leaseMs then .lost s!"no renew was accepted for {sinceOkMs}ms (the lease is {leaseMs}ms)"
      else .keep

/-- Handoff of the first-build wait (NodeMapRecovery.await): while the process
    waits, a keeper of its own renews the lease; when the wait ends the normal
    loop only starts renewing after initialisation (server start, ledger
    load, ...). The wait keeper therefore stops only when the normal loop's
    first renew was ACCEPTED (holder checked, as `decide` does): a failed or
    foreign result does not end it, so there is no gap in the lease. -/
def handsOver (r : Renewal) : Bool := r == .renewed

/-- The keeper loop. `renew` makes one renew attempt; `now` is a monotonic
    clock (ms); `passStart` is the start of the running pass (none = between
    passes); `sleep` waits; `done` ends the loop (tests); `onLost` is told once
    and the loop ends. `lastOk` is the time of the last accepted renewal (the
    caller renewed just before starting the keeper).

    A loop, not a recursion: the recursive form compiled to calls that never
    returned (run → its continuations → run), so every renew left 416 bytes
    on the keeper thread's stack. Renewing every 3-4.5 s, the 8 MiB stack ran
    out after 16-26 hours: the kubectl child forked from that thread overflowed
    before its exec ("Stack overflow detected"), the renews failed, and the
    process lost the lease or died in pthread_create (SIGSEGV). -/
def run (renew : IO Renewal) (now : IO Nat) (passStart : IO (Option Nat))
    (sleep : Nat → IO Unit) (done : IO Bool) (onLost : String → IO Unit)
    (leaseMs periodMs passDeadlineMs : Nat) (lastOk : Nat) : IO Unit := do
  let mut lastOk := lastOk
  repeat
    if ← done then return
    sleep periodMs
    if ← done then return
    let r ← renew
    let t ← now
    if r == .renewed then lastOk := t
    let passAge := match ← passStart with
      | some s => t - s
      | none => 0
    match decide r (t - lastOk) leaseMs passAge passDeadlineMs with
    | .keep => pure ()
    | .lost why => onLost why; return

/-- A lease changes hands only when it has run out. The holder's pod object
    being NotFound does not prove its process stopped (force delete, node
    partition), and the old leader keeps acting while its last confirmed lease
    has time left, so no pod-state shortcut may start a new leader earlier:
    after the expiry the old leader has stopped acting (leaseStandingNow) and
    the nodes' generation fence refuses it besides. -/
def mayTakeOver (own holder : String) (expired : Bool) : Bool :=
  expired && own != holder


/-! ## Clean shutdown: release the lease (SIGTERM)

On a clean SIGTERM the leader stops acting FIRST and then gives the lease up,
so a standby takes it at once instead of after the 15 s expiry:

1. the signal sets a flag only (c/sigterm.c); from then on every lease fence
   (`holdLeaseNow`, `leaseStandingNow`) answers "not held" (`mayAct`), so no
   topology send, history write, handover step or delete is started;
2. the keeper keeps renewing (the lease stays ours, so the generation fence
   stays valid) until the pass thread reaches a boundary BETWEEN passes: a
   handover is stepped and its ledger saved inside a pass, so a pass that
   ended is the same state a crash leaves (the ledger rules of
   Operator/Handovers apply unchanged);
3. on that thread (nothing else acts any more) the pod label goes to standby,
   then the lease is released with the observed resourceVersion and the
   holder tested, then the process exits;
4. a pass that has not ended `termBoundMs` after the signal is abandoned: the
   process exits WITHOUT releasing (the lease expires as after a crash,
   leaseStandingNow's margin already holds the old leader off), as it does
   when the release itself fails.

A release never touches `leaseTransitions`: the takeover that follows bumps
it, the broadcast fence is unchanged. -/

/-- The leader's pass bound after a SIGTERM: well inside the lease (15 s) and
    the pod's 30 s grace. -/
def termBoundMs : Nat := 8000

inductive TermStep where
  /-- a pass is still running and the bound is not reached -/
  | wait
  /-- at a boundary: stand by, release, exit -/
  | release
  /-- the bound passed in a pass: exit without releasing -/
  | giveUp
  deriving BEq, Repr

def termWatch (sinceTermMs boundMs : Nat) (atBoundary : Bool) : TermStep :=
  if atBoundary then .release
  else if sinceTermMs ≥ boundMs then .giveUp
  else .wait

/-- A gated action (send, write, delete, handover step) may start only while no
    SIGTERM was seen. -/
def mayAct (terminating : Bool) : Bool := !terminating

/-- Release only a lease that still names this identity (a standby that took
    it already owns it; releasing would clear ITS holder). -/
def mayRelease (own holder : String) : Bool := own != "" && own == holder

/-- The JSON patch of a release: tests the observed resourceVersion and the
    holder, clears the holder, shortens the duration to 1 s and dates the
    renewal `past` (an RFC 3339 time well before now) so that the lease reads
    as expired to a standby at once. leaseTransitions is left alone. -/
def releasePatch (identity resourceVersion past : String) : String :=
  s!"[\{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"{resourceVersion}\"},\{\"op\":\"test\",\"path\":\"/spec/holderIdentity\",\"value\":\"{identity}\"},\{\"op\":\"replace\",\"path\":\"/spec/holderIdentity\",\"value\":\"\"},\{\"op\":\"replace\",\"path\":\"/spec/leaseDurationSeconds\",\"value\":1},\{\"op\":\"replace\",\"path\":\"/spec/renewTime\",\"value\":\"{past}\"}]"

end FlareOperator.LeaseKeeper

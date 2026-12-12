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
  /-- The lease could not be read or the renew failed (API slow or down). -/
  | failed
  deriving BEq, Repr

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
    caller renewed just before starting the keeper). -/
partial def run (renew : IO Renewal) (now : IO Nat) (passStart : IO (Option Nat))
    (sleep : Nat → IO Unit) (done : IO Bool) (onLost : String → IO Unit)
    (leaseMs periodMs passDeadlineMs : Nat) (lastOk : Nat) : IO Unit := do
  if ← done then return
  sleep periodMs
  if ← done then return
  let r ← renew
  let t ← now
  let lastOk := if r == .renewed then t else lastOk
  let passAge := match ← passStart with
    | some s => t - s
    | none => 0
  match decide r (t - lastOk) leaseMs passAge passDeadlineMs with
  | .keep => run renew now passStart sleep done onLost leaseMs periodMs passDeadlineMs lastOk
  | .lost why => onLost why

/-- The operator pods of one Deployment are named `<deployment>-<hash>-<suffix>`
    (the identity is the pod's hostname). A lease holder is "of this
    deployment" only when it has that shape and the same `<deployment>` part
    as this pod: a foreign identity (anything else that wrote the lease) is
    never taken for a pod that is gone. -/
def sameDeployment (own holder : String) : Bool :=
  let o := own.splitOn "-"
  let h := holder.splitOn "-"
  o.length ≥ 3 && h.length == o.length && own != holder
    && o.take (o.length - 2) == h.take (h.length - 2)
    && (h.getLast?.getD "") != "" && (h.dropLast.getLast?.getD "") != ""

/-- The lease of a holder that is certainly not running any more may be taken
    before it expires: the holder is an operator pod of this deployment and
    the API answered NotFound for its pod (a pod object is deleted only after
    its containers ended; pod names are never reused). Any other answer
    (error, timeout, the pod listed, even terminating) is "not gone": the
    lease runs out as before. The takeover itself stays the resourceVersion
    test-and-set, and the nodes' generation fence still refuses a leader that
    were somehow alive. -/
def takeableWhileHolderGone (own holder : String) (podReadNotFound : Bool) : Bool :=
  podReadNotFound && sameDeployment own holder

end FlareOperator.LeaseKeeper

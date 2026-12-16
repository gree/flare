/-
  StateMachine/LeaseView.lean — the leader's own view of its lease, kept by the
  lease keeper (Issue flare-window-api-reduction; reviewer conditions of
  2026-12-15), so that the master-absent window does not renew the lease in
  its serial path.

  The view says: "this identity held the lease at epoch E until `heldUntilMs`
  (a monotonic time)". Rules, each fixed by unit tests (UnitTestsLeaseView):

  1. ONLY A CONFIRMED RENEW EXTENDS IT. `heldUntilMs` is set from the start of
     a renew whose RESPONSE named this identity as the holder and the epoch
     (`spec.leaseTransitions`; never the resourceVersion) the view already
     knows. The start of the call counts, not its end: a late answer leaves
     less, never more. Nothing else extends it (no timer, no read, no
     request).
  2. FAIL CLOSED. A failed renew, an unknown result (the call timed out: it
     may have landed late), a foreign holder or a changed epoch drops the
     proof (`unproven`): no action stands on the view until a renew's response
     proves the lease again (the view) or the caller proves it itself by a
     fresh read and renew. A foreign holder or a changed epoch is a loss
     (`lost`, sticky): nothing stands on the view for good.
  3. THE VIEW IS NOT A FENCE. It stands in for a renew only while the time
     left is more than the bounded action, the API's upper bound, the clock
     skew and a margin (`requiredMs`); a window needs its own length on top
     (`extraMs`). A window is never opened just before `heldUntilMs`, and each
     publish and commit asks again.
-/
import FlareOperator.Operator.LeaseKeeper

namespace FlareOperator.LeaseView

open FlareOperator.LeaseKeeper

/-- One gated action's own time bound (ms): one API call of the status write. -/
def actionBoundMs : Nat := 4000
/-- The longest one API call inside a window waits for (`WindowApi.apiDeadlineMs`). -/
def apiUpperBoundMs : Nat := 2000
/-- The allowance for the clock difference between this process and the lease's own time. -/
def skewMs : Nat := 1000
/-- The margin kept on top. -/
def marginMs : Nat := 1000

/-- What must be left of the lease for the view to stand in for a renew. -/
def requiredMs : Nat := actionBoundMs + apiUpperBoundMs + skewMs + marginMs

/-- The keeper's period: a fifth of the lease (the leader loop's keeper; docs/window-api-reduction.md §7). -/
def keeperPeriodMs (leaseMs : Nat) : Nat := leaseMs / 5

/-- What must be left at the start of a window of `windowMs` (the formula of
    docs/window-api-reduction.md §7): the bounded action + the API's upper bound + the clock
    skew + the abort / fence margin + the window's own bound. -/
def requiredForWindowMs (windowMs : Nat) : Nat := requiredMs + windowMs

/-- The part of time (permille) a window of `windowMs` can start on the view alone, for a lease
    of `leaseMs`, a keeper period of `periodMs` and one renew call taking `latencyMs`.
    The view is `leaseMs - latency` just after a renew's response and `leaseMs - period - 2 x
    latency` just before the next one (heldUntil counts from the start of the call, the
    keeper sleeps its period after each call): it stands while that is more than the
    requirement, so the part is (lease - latency - required) / (period + latency), within 0..1. -/
def startPermille (leaseMs periodMs latencyMs windowMs : Nat) : Nat :=
  let req := requiredForWindowMs windowMs
  if leaseMs < latencyMs + req + 1 then 0
  else min 1000 ((leaseMs - latencyMs - req) * 1000 / (periodMs + latencyMs))

/-- The longest a standby waits for a crashed leader's lease, counted from the crash, in ms
    (the lease just renewed): the duration. The shortest is `duration - period - latency`. -/
def takeoverWorstMs (leaseMs : Nat) : Nat := leaseMs

/-- Renews per minute per cluster (each renew is a read and a conditional patch) for a
    renew call taking `latencyMs`, in tenths. -/
def renewsPerMinuteTenths (periodMs latencyMs : Nat) : Nat := 600000 / (periodMs + latencyMs)

structure State where
  /-- the identity the proof is for (empty = none yet) -/
  holder : String := ""
  /-- the leadership epoch (`leaseTransitions`) the view knows -/
  epoch : Option Nat := none
  /-- the UID of the Lease object the proof is for (empty = not known): a lease deleted and
      created again is another object, whatever its holder and epoch say -/
  uid : String := ""
  /-- monotonic ms until which a confirmed renew proves the lease; none = unproven -/
  heldUntilMs : Option Nat := none
  /-- a foreign holder or another epoch was seen: nothing stands on the view again -/
  lost : Option String := none
  deriving Repr, BEq, Inhabited

/-- What a renew's RESPONSE (or the read before a conditional renew) says. -/
def classify (identity : String) (known : Option Nat) (holder : String) (epoch : Nat) : Renewal :=
  if holder != identity then .otherHolder
  else match known with
    | some e => if e == epoch then .renewed else .epochChanged
    | none => .renewed

/-- One renew result applied. `sentMs`: the monotonic time BEFORE the renew was
    sent; `durationMs`: the lease's duration; `epoch`: from the response. -/
def apply (s : State) (identity : String) (r : Renewal) (sentMs durationMs : Nat) (epoch : Nat)
    (uid : String := "") : State :=
  if s.lost.isSome then s
  else match r with
    | .renewed =>
      let fresh := sentMs + durationMs
      -- the Lease object's UID is bound by the first confirmed renew; another UID is another
      -- object (a loss), and an answer without one proves nothing once a UID is known
      if !s.uid.isEmpty && !uid.isEmpty && s.uid != uid then
        { s with heldUntilMs := none, lost := some s!"the Lease object changed (uid {s.uid}, now {uid})" }
      else if !s.uid.isEmpty && uid.isEmpty then { s with heldUntilMs := none }
      else
        { s with holder := identity, epoch := some epoch, uid := if uid.isEmpty then s.uid else uid,
                 heldUntilMs := some (match s.heldUntilMs with | some u => max u fresh | none => fresh) }
    | .otherHolder => { s with heldUntilMs := none, lost := some "another holder has the lease" }
    | .epochChanged => { s with heldUntilMs := none, lost := some s!"the leadership epoch changed (was {s.epoch.getD 0}, now {epoch})" }
    | .failed => { s with heldUntilMs := none }

/-- Time left (ms) at `nowMs`; none = unproven or lost. -/
def remainingMs (s : State) (identity : String) (nowMs : Nat) : Option Int :=
  if s.lost.isSome || s.holder != identity then none
  else s.heldUntilMs.map fun u => (u : Int) - nowMs

/-- The view stands in for a renew: proven for this identity, not lost, and
    more left than `requiredMs + extraMs`. -/
def stands (s : State) (identity : String) (nowMs : Nat) (extraMs : Nat := 0) : Bool :=
  match remainingMs s identity nowMs with
  | some rem => rem > ((requiredMs + extraMs : Nat) : Int)
  | none => false

/-- The JSON patch of a renew (rule 4 of the reviewer's conditions): conditional on
    the holder AND on the resourceVersion read with the holder and the epoch.
    It never touches `leaseTransitions` or the holder. -/
def renewPatch (identity resourceVersion now : String) : String :=
  s!"[\{\"op\":\"test\",\"path\":\"/spec/holderIdentity\",\"value\":\"{identity}\"},\{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"{resourceVersion}\"},\{\"op\":\"replace\",\"path\":\"/spec/renewTime\",\"value\":\"{now}\"}]"

/-- The epoch the view proves now (the leader epoch the ledger writes compare). -/
def standingEpoch (s : State) (identity : String) (nowMs : Nat) (extraMs : Nat := 0) : Option Nat :=
  if stands s identity nowMs extraMs then s.epoch else none

/-- The proof the view gives now: the epoch AND the Lease UID it is bound to (a UID is
    required: a view without one proves nothing to the status write's fence). -/
def standingProof (s : State) (identity : String) (nowMs : Nat) (extraMs : Nat := 0) : Option (Nat × String) :=
  if s.uid.isEmpty then none
  else (standingEpoch s identity nowMs extraMs).map fun e => (e, s.uid)

-- ═══════════════════════════════════════════════════════════════════════
-- the lease proof of a status write (CAS) from the view (Issue flare-window-leaseview-cas;
-- reviewer conditions of 2026-12-16, docs/window-api-reduction.md §9)
-- ═══════════════════════════════════════════════════════════════════════

/-- The longest the CAS takes, whole: its own bound (`HandoverDrive.casMaxBoundSec`, 4 s) —
    sending to the API's commit and response; a late commit of a call that was given up is
    NOT excluded by the client's timeout, so the lease is also to outlast `apiUpperBoundMs`. -/
def casWholeBoundMs : Nat := 4000

/-- What the view must show BEFORE the CAS: its whole bound + the API upper bound + the
    clock skew + a margin. (`requiredMs` is exactly that sum with the action = the CAS.) -/
def beforeCasRequiredMs : Nat := casWholeBoundMs + apiUpperBoundMs + skewMs + marginMs

/-- What the view must show AFTER the CAS, for the next side effect (a prepare, a map publish,
    the history write): its bound + the API upper bound + skew + margin. -/
def afterCasRequiredMs : Nat := actionBoundMs + apiUpperBoundMs + skewMs + marginMs

/-- The view's proof before a CAS: it stands for `beforeCasRequiredMs`, and (when the window
    already wrote under an epoch: `knownEpoch`) its epoch is that one. None = read the lease
    as before (and fail closed when that cannot be read). -/
def casProofBefore (s : State) (identity : String) (nowMs : Nat) (knownEpoch : Option Nat) : Option (Nat × String) :=
  match standingProof s identity nowMs (beforeCasRequiredMs - requiredMs) with
  | some (e, u) => if knownEpoch.all (· == e) then some (e, u) else none
  | none => none

/-- After the CAS answered (`before`: the proof taken before it): the view still stands for the
    next side effect, at the same epoch AND the same Lease UID. Anything else = None = the lease
    is read as before, and the answer of that read decides. -/
def casKeptByView (s : State) (identity : String) (nowMs : Nat) (before : Nat × String) : Bool :=
  match standingProof s identity nowMs (afterCasRequiredMs - requiredMs) with
  | some p => p == before
  | none => false

-- ═══════════════════════════════════════════════════════════════════════
-- the view is used ONLY inside a master-absent window, bound to the durable handover and the
-- tenure (Issue flare-leaseview-window-only; reviewer conditions of 2026-12-16)
-- ═══════════════════════════════════════════════════════════════════════

/-- How long one binding of the window scope stands without being renewed by the handover loop
    (it binds again at each 100 ms step and unbinds on leaving the loop; this only bounds a
    scope that nobody unbound). -/
def scopeTtlMs : Nat := 5000

/-- One durable handover the window scope is for: partition, attempt, phase, handover id. -/
abbrev ScopeEntry := Nat × Nat × String × String

/-- The window scope: the durable entries (from the ledger) that are in a window, and the
    TENURE (leadership epoch and Lease UID) the view had when they were bound. The view stands
    only through it. -/
structure Scope where
  epoch : Nat
  uid : String
  entries : List ScopeEntry
  untilMs : Nat
  deriving Repr, BEq, Inhabited

/-- Bind (or rebind) the scope to the durable `entries` of a window. Nothing to bind, or a
    view that names no tenure (no confirmed renew yet, lost) = no scope. A scope never moves to
    another tenure: if the view's epoch or Lease UID is not the scope's, there is no scope. -/
def bindScope (prev : Option Scope) (s : State) (identity : String) (nowMs : Nat)
    (entries : List ScopeEntry) : Option Scope :=
  if entries.isEmpty || s.lost.isSome || s.holder != identity || s.uid.isEmpty then none
  else match s.epoch with
    | none => none
    | some e =>
      match prev with
      | some p => if p.epoch == e && p.uid == s.uid then some { p with entries, untilMs := nowMs + scopeTtlMs } else none
      | none => some { epoch := e, uid := s.uid, entries, untilMs := nowMs + scopeTtlMs }

/-- The scope lets the view stand now: bound, not past its time, and the view is of the very
    tenure (epoch, Lease UID) the scope was bound to. -/
def scopeAllows (sc : Option Scope) (s : State) (nowMs : Nat) : Bool :=
  match sc with
  | none => false
  | some p => !p.entries.isEmpty && nowMs ≤ p.untilMs && s.lost.isNone && s.epoch == some p.epoch && s.uid == p.uid

/-- The scope is for THIS caller: the caller names the durable handover entries it acts for
    (partition, attempt, phase, handover id) and every one of them is among the scope's. A caller
    that names none, or a handover/phase the scope was not bound to, is not covered: its fence
    reads the lease. -/
def scopeCovers (sc : Option Scope) (caller : List ScopeEntry) : Bool :=
  match sc with
  | none => false
  | some p => !caller.isEmpty && caller.all p.entries.contains

/-- A Lease that cannot be read because it does not exist, or a renew answered 404: the object
    this view stands on is gone. Whoever creates it again is another tenure (the Lease is a new
    object): a loss, sticky, the view never stands again (a view without a tenure yet has
    nothing to lose). -/
def loseObject (s : State) (why : String) : State :=
  if s.uid.isEmpty || s.lost.isSome then s
  else { s with heldUntilMs := none, lost := some why }

/-- The Lease object the read names is not the one the view stands on (a deleted Lease created
    again): the old tenure never renews or adopts it. -/
def foreignObject (s : State) (uid : String) : Bool := !s.uid.isEmpty && !uid.isEmpty && s.uid != uid

/-- A renew refused (404 / 409 / other error): the proof is dropped at once. -/
def dropProof (s : State) : State := { s with heldUntilMs := none }

end FlareOperator.LeaseView

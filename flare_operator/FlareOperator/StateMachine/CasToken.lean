/-
  StateMachine/CasToken.lean — the token of the ledger's next compare-and-swap
  (Issue flare-window-api-reduction; reviewer advice of 2026-12-15, (i)).

  A ledger write used to be "get the object, patch it". The resourceVersion in
  the response of this process's own last SUCCESSFUL ledger CAS is the token of
  the next one: the patch tests `/metadata/resourceVersion` against it, so the
  write is made only if the object is exactly as that response left it, and the
  ledger the state machine decides on is the one that write put there. Rules
  (each fixed by UnitTestsCasToken):

  1. THE TOKEN IS AN OPAQUE EQUALITY TOKEN. It is only compared for equality by
     the API server; nothing orders it, parses it or derives anything from it.
     A response without one (or with an odd one) gives no token.
  2. ONLY A CONFIRMED CAS GIVES ONE. A refused, failed or unknown CAS drops it.
  3. A PRECONDITION FAILURE (the object moved: another write, or this process's
     own write of the object elsewhere) is never retried as it was: the object is
     read fresh, the state machine decides again on what was read
     (`HandoverDrive.casAllowed`), and the patch is built from that reading. At most
     `maxFreshAttempts` such readings; then the write is refused.
  4. AN UNKNOWN RESULT (the call timed out, or its deadline passed) is not
     retried by the CAS at all: the caller reads the ledger back and resolves it.
-/
import FlareOperator.StateMachine.Handover

namespace FlareOperator.CasToken

open FlareOperator

/-- The token: the ledger this process wrote and the resourceVersion that write answered with. -/
structure Token where
  /-- `ns/cr` -/
  id : String
  ledger : Handover.Ledger
  rv : String

/-- What a reading of the object gives the fresh path. -/
structure Fresh where
  stored : Handover.Ledger
  /-- the stored `status.handovers` as read (none = absent) -/
  raw : Option Lean.Json

/-- What the patch's precondition is: the token's resourceVersion, or the stored
    value as read (`raw`, none = absent). -/
inductive Pre where
  | token (rv : String)
  | value (raw : Option Lean.Json)

/-- What one patch call came to. -/
inductive Sent where
  /-- applied; `rv` = the resourceVersion the response named (none = none usable) -/
  | ok (rv : Option String)
  /-- timed out or past its deadline: the outcome is unknown -/
  | unknown (err : String)
  /-- a `test` op failed or the object moved: nothing was written -/
  | precondition (err : String)
  /-- any other failure (the API is unreachable, ...) -/
  | other (err : String)

/-- At most this many fresh readings (and so patches built from a reading) per write. -/
def maxFreshAttempts : Nat := 2

/-- A resourceVersion taken from a response: non-empty, no whitespace. -/
def tokenOf? (out : String) : Option String :=
  let t := out.trim
  if t.isEmpty || t.any Char.isWhitespace then none else some t

private def has (s sub : String) : Bool := (s.splitOn sub).length > 1

/-- Does a failed call's message say that a precondition (`test` op, resourceVersion)
    did not hold? (The API answers an invalid / conflicting request.) -/
def isPrecondition (stderr : String) : Bool :=
  has stderr "request is invalid" || has stderr "rejected our request" || has stderr "Conflict"
    || has stderr "the object has been modified" || has stderr "Precondition"

/-- A patch call's result as `Sent`. -/
def classify (exitCode : UInt32) (stdout stderr : String) : Sent :=
  if exitCode == 0 then .ok (tokenOf? stdout)
  else if exitCode == 124 then .unknown "handover CAS timed out (outcome unknown; re-read)"
  else if isPrecondition stderr then .precondition stderr.trim
  else .other stderr.trim

private def confirmed (id : String) (new : Handover.Ledger) (rv : Option String) :
    Except String Unit × Option Token :=
  (.ok (), rv.map fun r => { id := id, ledger := new, rv := r })

/-- The fresh path: read, decide on what was read, patch with the value read.
    `left` readings remain. -/
def fresh (id : String) (new : Handover.Ledger)
    (decide : Handover.Ledger → Except String Unit)
    (read : IO (Except String Fresh)) (send : Pre → IO Sent) :
    Nat → IO (Except String Unit × Option Token)
  | 0 => pure (.error "handover CAS refused: the stored record kept changing (request is invalid)", none)
  | k + 1 => do
    match ← read with
    | .error e => pure (.error e, none)
    | .ok f =>
      match decide f.stored with
      | .error e => pure (.error s!"handover CAS refused: {e}", none)
      | .ok _ =>
        match ← send (.value f.raw) with
        | .ok rv => pure (confirmed id new rv)
        | .unknown e => pure (.error e, none)
        | .precondition e =>
          if k == 0 then pure (.error s!"handover CAS refused: {e}", none)
          else fresh id new decide read send k
        | .other e => pure (.error s!"handover CAS refused: {e}", none)

/-- One write. `tok`: the token for this object (none = none). `decide`: the state
    machine's check of the entry against a stored ledger. `read`: a fresh reading.
    `send`: one patch with the given precondition. Returns the verdict and the
    token to keep (none after anything but a confirmed write). Errors carry the
    text the callers match on ("handover CAS refused: ..." / "handover CAS timed out"). -/
def write (id : String) (tok : Option Token) (new : Handover.Ledger)
    (decide : Handover.Ledger → Except String Unit)
    (read : IO (Except String Fresh))
    (send : Pre → IO Sent) : IO (Except String Unit × Option Token) := do
  match tok with
  | some t =>
    if t.id != id then fresh id new decide read send maxFreshAttempts
    else match decide t.ledger with
      | .error e => pure (.error s!"handover CAS refused: {e}", none)
      | .ok _ =>
        match ← send (.token t.rv) with
        | .ok rv => pure (confirmed id new rv)
        | .unknown e => pure (.error e, none)
        | .precondition _ => fresh id new decide read send maxFreshAttempts
        | .other e => pure (.error s!"handover CAS refused: {e}", none)
  | none => fresh id new decide read send maxFreshAttempts

end FlareOperator.CasToken

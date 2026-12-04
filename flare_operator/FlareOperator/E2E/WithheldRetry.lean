/-
  What proves that a map the lease fence withheld was not lost
  (topology-authority, "lease unreadable"). Unit-tested in UnitTests.lean.

  The withheld flag (`pendingBroadcastRef`) lives in the operator's memory. A
  deleted lease is never recreated by the running process: the keeper reports
  it lost once no renew has been accepted for a lease duration, and the
  process exits (`LOST LEASE -- exiting`). Two outcomes are both correct:
  * the process survives (the lease is readable again in time): the SAME
    process retries, and its retry line names a pending version ≤ the
    withheld one and publishes one ≥ it (`retryCovers`);
  * the process exits: the flag dies with it, and the restarted leader
    publishes under a HIGHER leadership generation (the high 32 bits of every
    version), which supersedes anything the old generation withheld. No retry
    line can name the old version then — the new process has no memory of it.
-/

namespace FlareOperator.E2E.WithheldRetry

private def contains (s sub : String) : Bool := (s.splitOn sub).length > 1

/-- Leadership generation carried in the high 32 bits of a broadcast version. -/
def generation (v : Nat) : Nat := v / 4294967296

/-- Some `retrying an unconfirmed topology send (pending vP; publishing vQ)`
    line with P ≤ held ≤ Q: a retry whose pending flag was set no later than
    the withheld pass and whose published map subsumes it. -/
def retryCovers (log : String) (held : Nat) : Bool :=
  (log.splitOn "\n").any fun l =>
    match (l.splitOn "retrying an unconfirmed topology send (pending v").getLast? with
    | none => false
    | some rest =>
      if !contains l "retrying an unconfirmed topology send (pending v" then false
      else
        let p := (rest.takeWhile Char.isDigit).toNat?
        let q := ((rest.splitOn "publishing v").getLast?.map (·.takeWhile Char.isDigit)).bind (·.toNat?)
        match p, q with
        | some p, some q => p ≤ held && held ≤ q
        | _, _ => false

/-- The withheld version `held` was superseded by a restarted leader: the
    survivor holds a map of a strictly higher generation. Equal or lower
    generation is NOT superseding (it could be the held map itself or an
    older one). -/
def supersededByNewGeneration (held : Nat) (survivorVersion : Option Nat) : Bool :=
  match survivorVersion with
  | some v => generation v > generation held
  | none => false

/-- The withheld map was delivered in a provable way. A process that was
    restarted since the fence (`restarted`) cannot retry (its memory is gone):
    the survivor must hold a higher-generation map. A process that survived
    must show the retry line that covers `held`. -/
def withheldDelivered (restarted : Bool) (log : String) (held : Nat)
    (survivorVersion : Option Nat) : Bool :=
  if restarted then supersededByNewGeneration held survivorVersion
  else retryCovers log held

end FlareOperator.E2E.WithheldRetry

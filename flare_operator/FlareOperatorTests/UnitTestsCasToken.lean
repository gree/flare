/-
  UnitTestsCasToken.lean — the ledger CAS with the token of the previous own
  response (StateMachine/CasToken; Issue flare-window-api-reduction, reviewer
  advice (i)). A model of the API server: the object has a resourceVersion
  that every write moves; a patch with a precondition that does not hold is
  refused and writes nothing. Called from UnitTests.run.
-/
import FlareOperator.StateMachine.CasToken
import FlareOperator.StateMachine.HandoverDrive

namespace FlareOperator.UnitTestsCasToken

open FlareOperator
open FlareOperator.CasToken

private def entry (phase : Handover.Phase) : Handover.Entry :=
  { partition := 0, oldMaster := "m", successor := "s", phase := phase, gen := 0, oldUid := "u", leaderEpoch := 1 }

private def led (phase : Handover.Phase) : Handover.Ledger := { entries := [entry phase] }

/-- the server: stored ledger, resourceVersion; what the caller did -/
structure Srv where
  stored : Handover.Ledger := {}
  rv : Nat := 100
  reads : Nat := 0
  sends : List String := []
  /-- every patch answers "the object moved" (a writer that never stops) -/
  stormy : Bool := false
  /-- the next patch's reply is lost: it lands and answers a timeout -/
  lose : Bool := false

private def run (srv : IO.Ref Srv) (tok : Option Token) (x : Handover.Entry) : IO (Except String Unit × Option Token) := do
  let new : Handover.Ledger := { entries := [x] }
  let read : IO (Except String Fresh) := do
    srv.modify fun s => { s with reads := s.reads + 1 }
    let s ← srv.get
    return .ok { stored := s.stored, raw := some s.stored.toJson }
  let send : Pre → IO Sent := fun pre => do
    let s ← srv.get
    let (holds, tag) := match pre with
      | .token rv => (rv == toString s.rv, s!"token:{rv}")
      | .value _ => (true, "value")
    srv.modify fun s => { s with sends := s.sends ++ [tag] }
    if s.stormy || !holds then return .precondition "the server rejected our request: the request is invalid"
    srv.modify fun s => { s with stored := new, rv := s.rv + 1 }
    if s.lose then
      srv.modify fun s => { s with lose := false }
      return .unknown "handover CAS timed out after 4s (outcome unknown; re-read)"
    return .ok (some (toString (s.rv + 1)))
  write "ns/cr" tok new (fun st => HandoverDrive.casAllowed st x 1) read send

private def okR (r : Except String Unit × Option Token) : Bool := match r.1 with | .ok _ => true | .error _ => false
private def errStarts (r : Except String Unit × Option Token) (p : String) : Bool :=
  match r.1 with | .error e => e.startsWith p | .ok _ => false

def resultsIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  -- ── token reuse
  let srv ← IO.mkRef ({ stored := led .requested } : Srv)
  let r1 ← run srv none (entry .demoting)
  let s1 ← srv.get
  r := r ++ [("cas token: a write without a token reads the object once and patches with the value read",
    okR r1 && s1.reads == 1 && s1.sends == ["value"] && r1.2.map (·.rv) == some "101")]
  let r2 ← run srv r1.2 (entry .draining)
  let s2 ← srv.get
  r := r ++ [("cas token: the next write rides the previous response's resourceVersion: no read, one patch with the token",
    okR r2 && s2.reads == 1 && s2.sends == ["value", "token:101"] && r2.2.map (·.rv) == some "102"
      && s2.stored == led .draining)]
  let r3 ← run srv r2.2 (entry .promoting)
  let s3 ← srv.get
  r := r ++ [("cas token: a chain of writes costs one read in all",
    okR r3 && s3.reads == 1 && s3.sends.length == 3)]
  -- ── 409: the object moved
  srv.modify fun s => { s with rv := s.rv + 7 }   -- a foreign write
  let r4 ← run srv r3.2 (entry .done)
  let s4 ← srv.get
  r := r ++ [("cas token: a precondition failure reads the object fresh and patches with the value read, never the same patch again",
    okR r4 && s4.reads == 2 && s4.sends.drop 3 == ["token:103", "value"] && r4.2.isSome)]
  -- the state machine decides again on what was read: a stored phase ahead refuses, nothing is written
  let srv5 ← IO.mkRef ({ stored := led .promoting, rv := 5 } : Srv)
  let tok5 : Token := { id := "ns/cr", ledger := led .requested, rv := "4" }   -- the object moved on to a later phase
  let r5 ← run srv5 (some tok5) (entry .demoting)
  let s5 ← srv5.get
  r := r ++ [("cas token: after a 409 the fresh reading is decided again (the stored phase is ahead): refused, one patch only, nothing written, no token",
    errStarts r5 "handover CAS refused" && s5.sends == ["token:4"] && s5.reads == 1 && s5.stored == led .promoting && r5.2.isNone)]
  -- ── bounded retry
  let srv6 ← IO.mkRef ({ stored := led .requested, stormy := true } : Srv)
  let r6 ← run srv6 (some { id := "ns/cr", ledger := led .requested, rv := "100" }) (entry .demoting)
  let s6 ← srv6.get
  r := r ++ [("cas token: a store that keeps changing is retried a bounded number of times (one token patch + two fresh readings), then refused",
    errStarts r6 "handover CAS refused" && s6.reads == maxFreshAttempts && s6.sends.length == 1 + maxFreshAttempts
      && s6.sends.drop 1 == ["value", "value"] && r6.2.isNone && s6.stored == led .requested)]
  -- ── unknown result
  let srv7 ← IO.mkRef ({ stored := led .requested, lose := true } : Srv)
  let tok7 : Token := { id := "ns/cr", ledger := led .requested, rv := "100" }
  let r7 ← run srv7 (some tok7) (entry .demoting)
  let s7 ← srv7.get
  r := r ++ [("cas token: an unknown result (timeout) is returned as it is: no second patch, no read here (the caller reads back), the token is dropped",
    errStarts r7 "handover CAS timed out" && s7.sends == ["token:100"] && s7.reads == 0 && r7.2.isNone)]
  let srv8 ← IO.mkRef ({ stored := led .requested, lose := true } : Srv)
  let r8 ← run srv8 none (entry .demoting)
  let s8 ← srv8.get
  r := r ++ [("cas token: an unknown result on the fresh path is not retried either",
    errStarts r8 "handover CAS timed out" && s8.sends == ["value"] && s8.reads == 1 && r8.2.isNone)]
  -- ── a token of another object is no token
  let srv9 ← IO.mkRef ({ stored := led .requested } : Srv)
  let r9 ← run srv9 (some { tok7 with id := "ns/other" }) (entry .demoting)
  let s9 ← srv9.get
  r := r ++ [("cas token: the token of another object is not used", okR r9 && s9.sends == ["value"] && s9.reads == 1)]
  -- ── the token is not ordered or parsed: any other string is only compared
  let srv10 ← IO.mkRef ({ stored := led .requested, rv := 100 } : Srv)
  let r10 ← run srv10 (some { tok7 with rv := "099" }) (entry .demoting)
  let s10 ← srv10.get
  r := r ++ [("cas token: the token is an equality token (an older-looking value is just a different one: refused by the server, read fresh)",
    okR r10 && s10.sends == ["token:099", "value"] && s10.reads == 1)]
  return r

def results : List (String × Bool) :=
  [ ("cas token: a response's resourceVersion is a token only when it is one word",
      tokenOf? "12345\n" == some "12345" && tokenOf? "" == none && tokenOf? "1 2" == none && tokenOf? "  \n" == none)
  , ("cas token: a patch call's result: 0 = confirmed with the token, 124 = unknown, a failed test = precondition, anything else = other",
      (match classify 0 "77" "" with | .ok (some "77") => true | _ => false)
      && (match classify 0 "" "" with | .ok none => true | _ => false)
      && (match classify 124 "" "" with | .unknown e => e.startsWith "handover CAS timed out" | _ => false)
      && (match classify 1 "" "the server rejected our request due to an error in our request" with | .precondition _ => true | _ => false)
      && (match classify 1 "" "Operation cannot be fulfilled: Conflict" with | .precondition _ => true | _ => false)
      && (match classify 1 "" "Unable to connect to the server" with | .other _ => true | _ => false))
  , ("cas token: what the callers read as a stale ledger (HandoverDrive.refusalMeansStale) is still read from a refused write",
      HandoverDrive.refusalMeansStale "handover CAS refused: the stored phase promoting is ahead of demoting"
        && !HandoverDrive.refusalMeansStale "handover CAS timed out after 4s (outcome unknown; re-read)") ]

end FlareOperator.UnitTestsCasToken

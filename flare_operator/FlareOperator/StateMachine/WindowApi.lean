/-
  WindowApi.lean — the pure decisions behind fewer K8s API round trips inside
  the master-absent window (docs/window-api-reduction.md; Issue
  flare-window-api-reduction, option 1 of the 2026-12-15 decision).

  The window's minimum length is (serial API calls) x (one call's time). Four
  rules, each fixed by unit tests (UnitTestsWindowApi):

  1. THE ACCOUNT. Every API call made while a window is open is recorded with
     its start and end; calls that ran beside each other are ONE serial round.
     The count of rounds and each call's time are logged when the window closes
     (`WINDOW TIMING API`). Every call left inside the window has a deadline
     (`apiDeadlineMs`, retries included): over it, a call before V1 aborts the
     handover step and a call after V1 takes the existing safe continue /
     rollback path (its caller already handles the failure of the call).

  2. THE FIXED PARTICIPANT SET (a). The pods a window's map sends may go to
     are fixed BEFORE V1, from the pod list taken just before it (`fixSet`:
     key, pod UID, address of every listed pod). V2 is sent to exactly those
     pods, on that list (a HINT, not a fresh listing), and only when the
     required participants are shown to be the same pods: just before V1
     (`beforeV1`) and before the V2 commit, against the pod UID the pod
     itself reports (`participantsStand`; the `stats` reply carries
     `pod_uid`). A replaced, missing or unknown participant means the hint is
     not used and the fast commit is refused: the existing full gates run, and
     the send lists the pods. A pod that is not in the fixed set is never a
     recipient of the hint; it is sent the live map by the pass after the
     window (the pending flag stays).

  3. THE V2 INTENT (c). A V2 that the ledger names is named by its version,
     the digest of the payload map and the participants it was committed
     for (`Intent`). The ledger names it before any publish; a resend after a
     crash is the same intent (`resendMatches`): the live map at the recorded
     version must have the recorded digest, else nothing is resent for it.

  4. THE SUCCESSOR'S IDENTITY (d). The flared `stats` reply names the pod it
     runs in (`pod_uid`). `replyBound` accepts a reply only for the expected
     pod; a reply that names another pod (an address reused by another pod)
     or none is not a proof.
-/
namespace FlareOperator.WindowApi

/-- The deadline of ONE API call inside the window (ms), retries included. A
    call that takes longer than the window's whole bound is a failed window
    anyway (`HandoverWindow.windowBoundMs`). -/
def apiDeadlineMs : Nat := 2000

/-- How old the hint (the pod list taken just before V1) may be when a send of
    the window uses it (ms). The hint is a list of recipients, not a proof of
    anything: the required participants are checked against their own replies. -/
def hintMaxAgeMs : Nat := 10000

-- ═══════════════════════════════════════════════════════════════════════
-- 1. the account
-- ═══════════════════════════════════════════════════════════════════════

structure Call where
  label : String
  startMs : Nat
  endMs : Nat
  /-- false = the call hit its deadline (its result was not waited for) -/
  inTime : Bool := true
  deriving Repr, BEq

/-- insertion by start time (the lists are a handful of calls) -/
private def insertByStart (c : Call) : List Call → List Call
  | [] => [c]
  | d :: ds => if c.startMs ≤ d.startMs then c :: d :: ds else d :: insertByStart c ds

def sortByStart (cs : List Call) : List Call := cs.foldl (fun acc c => insertByStart c acc) []

/-- The serial rounds: calls whose intervals overlap ran beside each other and
    are one round. Each round is (start, end, labels). -/
def rounds (cs : List Call) : List (Nat × Nat × List String) :=
  (sortByStart cs).foldl (fun acc c =>
    match acc.reverse with
    | (s, e, ls) :: rest =>
      if c.startMs < e then (rest.reverse ++ [(s, max e c.endMs, ls ++ [c.label])])
      else acc ++ [(c.startMs, c.endMs, [c.label])]
    | [] => [(c.startMs, c.endMs, [c.label])]) []

def serialCount (cs : List Call) : Nat := (rounds cs).length

/-- The time the serial rounds took (the sum of the rounds' own lengths). -/
def serialMs (cs : List Call) : Nat :=
  (rounds cs).foldl (fun a (s, e, _) => a + (e - s)) 0

def callLine (c : Call) : String :=
  s!"{c.label} {c.endMs - c.startMs} ms{if c.inTime then "" else " (DEADLINE)"}"

/-- The one line the window's close logs: how many serial rounds and calls, and
    each call with its time. -/
def summary (windowMs : Nat) (cs : List Call) : String :=
  let rs := rounds cs
  let late := (cs.filter (!·.inTime)).length
  s!"WINDOW TIMING API: {rs.length} serial API round(s), {cs.length} call(s) in a window of {windowMs} ms (the rounds took {serialMs cs} ms{if late == 0 then "" else s!"; {late} call(s) hit the {apiDeadlineMs} ms deadline"}): "
    ++ String.intercalate "; " (rs.map fun (s, e, ls) =>
        let ms := e - s
        s!"[{String.intercalate " + " ls} {ms} ms]")

-- ═══════════════════════════════════════════════════════════════════════
-- 2. the fixed participant set
-- ═══════════════════════════════════════════════════════════════════════

/-- A pod as the list taken just before V1 shows it: the node key, the pod UID
    and the address the send uses. -/
structure Part where
  key : String
  uid : String
  ip : String
  deriving Repr, BEq

/-- The fixed set: every listed pod that can be a recipient (it has a UID and an
    address). `required` keys must all be in it, each once; else the set is not
    fixed and names the first key that is missing. -/
def fixSet (required : List String) (listed : List Part) : Except String (List Part) :=
  let usable := listed.filter fun p => !p.key.isEmpty && !p.uid.isEmpty && !p.ip.isEmpty
  match required.find? fun k => !usable.any (·.key == k) with
  | some k => .error s!"{k} is not listed with a pod UID and an address"
  | none => .ok usable

/-- Just before V1: each (key, the UID the ledger entry / the earlier reading
    recorded for it) must be in the fixed set with that UID. `none` = it
    stands; `some why` = a participant was replaced or is missing. -/
def beforeV1 (fixed : List Part) (expected : List (String × String)) : Option String :=
  match expected.find? fun (k, u) => !fixed.any (fun p => p.key == k && p.uid == u) with
  | some (k, _) => some s!"{k} is not the pod the handover was decided for (replaced, or missing from the list taken before V1)"
  | none => none

/-- The pod a flared `stats` reply names (`pod_uid`), `none` when the line is
    absent, empty or `-` (flared without the downward API variable). -/
def replyPodUid (reply : Option String) : Option String :=
  match reply with
  | none => none
  | some r =>
    let line := (r.splitOn "\n").find? fun l => (l.trim.replace "\r" "").startsWith "STAT pod_uid "
    match line with
    | none => none
    | some l =>
      let v := ((l.trim.replace "\r" "").drop "STAT pod_uid ".length).trim
      if v.isEmpty || v == "-" then none else some v

/-- A reply proves the pod it came from only when it names the expected one. A
    reply that names another pod (an address another pod now has) or none is
    not a proof (`false`). -/
def replyBound (expectedUid : String) (reply : Option String) : Bool :=
  !expectedUid.isEmpty && replyPodUid reply == some expectedUid

/-- The reply and the API read agree on the pod: a reply that names a pod (`pod_uid`)
    names the one the API read (`k8sUid`) did. A reply that names none (flared
    without the downward API variable) leaves the API read as the proof, as before. -/
def uidAgrees (k8sUid : Option String) (reply : Option String) : Bool :=
  match replyPodUid reply with
  | none => true
  | some u => k8sUid == some u

/-- The successor's re-read is fresh for the commit: it was started no longer than the
    call deadline before (a read that timed out has no start and is never fresh). -/
def readFresh (startedMs nowMs : Nat) : Bool :=
  startedMs > 0 && startedMs ≤ nowMs && nowMs - startedMs ≤ apiDeadlineMs

/-- Before the V2 commit: every required participant (key, its own reply) must
    be in the fixed set and its reply must name the fixed UID. An unreadable or
    unbound reply is "unknown" and does not stand. -/
def participantsStand (fixed : List Part) (needed : List (String × Option String)) : Option String :=
  match needed.find? fun (k, r) =>
      match fixed.find? (·.key == k) with
      | some p => !replyBound p.uid r
      | none => true with
  | some (k, _) =>
    if fixed.any (·.key == k) then
      some s!"{k}: its reply does not name the pod the window was fixed for (replaced, restarted elsewhere, or unreadable)"
    else some s!"{k} is not in the participant set fixed before V1"
  | none => none

/-- The hint serves a send when it is young enough and every key the send needs
    is in the fixed set. -/
def hintUsable (listedMs nowMs : Nat) (fixed : List Part) (needed : List String) : Bool :=
  listedMs ≤ nowMs && nowMs < listedMs + hintMaxAgeMs && !fixed.isEmpty
    && needed.all fun k => fixed.any (·.key == k)

-- ═══════════════════════════════════════════════════════════════════════
-- 3. the V2 intent
-- ═══════════════════════════════════════════════════════════════════════

/-- What the ledger names for a V2 before any publish. -/
structure Intent where
  version : Nat
  digest : String
  participants : List String
  deriving Repr, BEq

/-- An intent recorded by an older operator has no digest: it is the version
    alone, as before (it cannot be checked, and is not loosened). -/
def Intent.hasDigest (i : Intent) : Bool := !i.digest.isEmpty

/-- The payload of a resend: the recorded intent is resent only while the live
    map is at its version AND has its digest. No digest recorded = the version
    check alone, as before. -/
def resendMatches (i : Intent) (liveVersion : Nat) (liveDigest : String) : Bool :=
  liveVersion == i.version && (!i.hasDigest || liveDigest == i.digest)

/-- The ledger names the V2 an in-memory entry holds: the same version, digest
    and participants (a confirmed record, not one the write of which is
    unknown). An older record without a digest names the version alone. -/
def namesIntent (recorded held : Intent) : Bool :=
  recorded.version == held.version
    && (!recorded.hasDigest || (recorded.digest == held.digest && recorded.participants == held.participants))

/-- What the leader that finds the ledger's V2 intent (after a crash, or taking over from
    another leader) does with it: `resendSame` publishes the SAME V2 again (nothing is
    committed: the live map already holds it), `advance` takes the version-advance path
    that commits and records before it publishes. A V2 is only ever resent, never
    committed a second time, and only the one the ledger names. -/
inductive Recovery where
  | resendSame (version : Nat)
  | advance
  deriving Repr, BEq

def recover (recorded : Option Intent) (liveVersion : Nat) (liveDigest : String) : Recovery :=
  match recorded with
  | some i => if resendMatches i liveVersion liveDigest then .resendSame i.version else .advance
  | none => .advance

end FlareOperator.WindowApi

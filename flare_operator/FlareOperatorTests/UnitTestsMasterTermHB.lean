/-
  UnitTestsMasterTermHB.lean — pinning model for the master term fence (P7,
  docs/design-master-term-fence.md rev 8) §I-3 O3.1 / O4.2 and §I-2.7: what
  counts as operator-reachability evidence for the settle and the resume
  check. NOTHING here is wired into the operator or flared: the types below
  are a pure model of the decision the design specifies, so the design's
  claims are executable before the code exists. Called from UnitTests.run.

  The flared side (the handler order: validate, update operator_seen_at,
  then reply) is described in §I-7.2 (6) as cutter tests; `NodeModel` below
  is only a model of that order so the operator-side check can be shown to
  reject a node that replies first.
-/
import FlareOperator.StateMachine.UnreachableNode

namespace FlareOperator.UnitTestsMasterTermHB

/-- what the operator knows of a node's heartbeat capability (stats `lease_cap`) -/
inductive Cap | capable | legacy | unknown
  deriving BEq, Repr

/-- the reply to one RPC the operator sent (a heartbeat or a `version` probe) -/
inductive Reply
  /-- `HB <epoch> <seq> <applied_map_version> <operator_seen_age_ms|-> ...` -/
  | hb (epoch seq : Nat) (ageMs : Option Nat)
  | opError
  | version
  | malformed
  | timeout
  deriving BEq, Repr

/-- the operator's RPC deadline (ms): the same 1 s as the probe -/
def rpcMs : Nat := FlareOperator.UnreachableNode.monitorReadTimeoutMs

/-- §I-3 O3.1: a valid HB echoes the epoch and seq that were sent and carries an
    `operator_seen_age_ms` measured AFTER the update (<= the RPC deadline) -/
def validHb (epoch seq : Nat) : Reply → Bool
  | .hb e q (some age) => e == epoch && q == seq && age ≤ rpcMs
  | _ => false

/-- liveness for the unreachable-node streak (§I-3 O3 "reached"): unchanged from
    today for legacy/unknown nodes; a capable node must answer a valid HB -/
def reached (cap : Cap) (epoch seq : Nat) (r : Reply) : Bool :=
  match cap, r with
  | .capable, r => validHb epoch seq r
  | _, .version => true
  | _, .opError => true
  | _, r => validHb epoch seq r

/-- evidence that the node updated `operator_seen_at` (settle / hb_since / resume) -/
def freshEvidence (epoch seq : Nat) (r : Reply) : Bool := validHb epoch seq r

/-- §I-2.7 `hb_since`: the first time of the current run of fresh rounds; a
    non-fresh round or a gap >= S - RPC resets it to `now` -/
def sMs : Nat := 8000
def wMs : Nat := 3000

structure Hb where
  since : Nat
  lastOk : Option Nat
  deriving BEq, Repr

def stepHb (h : Hb) (now : Nat) (fresh : Bool) : Hb :=
  if !fresh then { since := now, lastOk := none }
  else match h.lastOk with
    | none => { since := now, lastOk := some now }
    | some t => if now - t ≥ sMs - rpcMs then { since := now, lastOk := some now }
                else { h with lastOk := some now }

/-- §I-2.7: when must the operator wait for the settle before promoting X? -/
def settleRequired (cap : Cap) (_gateOpen : Bool) : Bool :=
  match cap with
  | .capable => true
  | .unknown => true
  | .legacy => false

def settleOk (cap : Cap) (gateOpen : Bool) (h : Hb) (now : Nat) : Bool :=
  !settleRequired cap gateOpen || (now - h.since ≥ wMs && h.lastOk.isSome)

/-- reply of the old master M's `repl_lease_query` poll for one member (§I-3 O4.2) -/
inductive Q
  | ok (ageMs : Option Nat)   -- valid OPSEEN; none = never seen = infinite
  | opError                   -- a legacy flared does not know the op
  | malformed
  | timeout
  deriving BEq, Repr

/-- O4.2 (a)(b): resume only when EVERY member gave a valid OPSEEN and all ages >= S -/
def resumeOk (members : List Q) : Bool :=
  members.all fun q => match q with
    | .ok none => true
    | .ok (some a) => a ≥ sMs
    | _ => false

/-- the flared side of §I-3 O3.1 as an order of events. `replyFirst` is the bug
    the reviewer feared: the age in the reply is read before the update. -/
structure NodeModel where
  seenAtMs : Option Nat   -- operator_seen_at in the node's boottime ms
  deriving BEq, Repr

/-- validate -> update -> reply (the contract): the reply's age is measured after the store -/
def handleHb (n : NodeModel) (now : Nat) (argsOk : Bool) (epoch seq : Nat) : NodeModel × Reply :=
  if !argsOk then (n, .opError)
  else let n' : NodeModel := { seenAtMs := some now }
       (n', .hb epoch seq (some (now - (n'.seenAtMs.getD now))))

/-- reply -> update (violates the contract): the age is that of the PREVIOUS update -/
def handleHbReplyFirst (n : NodeModel) (now : Nat) (epoch seq : Nat) : NodeModel × Reply :=
  let age := match n.seenAtMs with | some t => some (now - t) | none => none
  ({ seenAtMs := some now }, .hb epoch seq age)

def sendCap (cap : Cap) : String := match cap with | .legacy => "version" | _ => "hb"

/-- candidate's cap classification from a stats read (§I-3 O3.1) -/
def classify (statsRead : Bool) (leaseCap : Option Nat) : Cap :=
  if !statsRead then .unknown
  else match leaseCap with
    | some n => if n ≥ 1 then .capable else .legacy
    | none => .legacy

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let e := 7; let q := 42

  -- (HB-1) op_error: reached (legacy liveness) but never fresh evidence
  r := r ++ [("HB-1: an unsupported-op `op_error` is NOT fresh evidence (settle / hb_since / resume)",
    !(freshEvidence e q .opError))]
  r := r ++ [("HB-1: `op_error` from a LEGACY node still counts as reached for the streak (liveness unchanged from today)",
    reached .legacy e q .opError && reached .unknown e q .opError)]
  r := r ++ [("HB-1: `op_error` from a node that CLAIMS lease_cap is a contract violation: neither fresh nor reached",
    !(reached .capable e q .opError) && !(freshEvidence e q .opError))]
  r := r ++ [("HB-1: a `VERSION` reply (the old probe) is liveness only, never fresh evidence",
    reached .legacy e q .version && !(freshEvidence e q .version) && !(reached .capable e q .version))]
  r := r ++ [("HB-1: malformed / timeout are neither fresh nor reached",
    !(freshEvidence e q .malformed) && !(freshEvidence e q .timeout)
      && !(reached .capable e q .timeout) && !(reached .legacy e q .malformed))]
  r := r ++ [("HB-1: freshEvidence implies reached for every reply shape (the converse does not hold)",
    [Reply.hb e q (some 0), .opError, .version, .malformed, .timeout].all fun x =>
      !(freshEvidence e q x) || reached .capable e q x)
    ]
  -- hb_since consequences
  r := r ++ [("HB-1: an `op_error` round resets hb_since: the settle restarts after an unsupported answer",
    let h0 : Hb := { since := 0, lastOk := some 5000 }
    let h1 := stepHb h0 10000 (freshEvidence e q .opError)
    h1.since == 10000 && h1.lastOk == none && !(settleOk .capable true h1 12000))]

  -- (HB-2) a reply without the UPDATED age does not count
  r := r ++ [("HB-2: an HB without an age field does not count",
    !(freshEvidence e q (.hb e q none)))]
  r := r ++ [("HB-2: an HB whose age is older than the RPC deadline (updated before an earlier round, not this one) does not count",
    !(freshEvidence e q (.hb e q (some (rpcMs + 1)))) && !(freshEvidence e q (.hb e q (some 5000))))]
  r := r ++ [("HB-2: the boundary: age = RPC deadline counts, +1 ms does not",
    freshEvidence e q (.hb e q (some rpcMs)) && !(freshEvidence e q (.hb e q (some (rpcMs + 1)))))]
  r := r ++ [("HB-2: an HB echoing another epoch or another seq (a late reply of an earlier round) does not count (HB-7)",
    !(freshEvidence e q (.hb (e + 1) q (some 0))) && !(freshEvidence e q (.hb e (q + 1) (some 0))))]

  -- (HB-3) update-before-response ordering (flared contract, modelled)
  let n0 : NodeModel := { seenAtMs := some 1000 }   -- last update 20 s ago
  let (n1, ok) := handleHb n0 21000 true e q
  r := r ++ [("HB-3: validate -> update -> reply: the reply is valid, carries age 0 and operator_seen_at is updated",
    freshEvidence e q ok && n1.seenAtMs == some 21000 && ok == .hb e q (some 0))]
  let (_, bad) := handleHbReplyFirst n0 21000 e q
  r := r ++ [("HB-3: a node that replies BEFORE updating reports the OLD age (20 s): the operator rejects it",
    bad == .hb e q (some 20000) && !(freshEvidence e q bad))]
  let (_, badNever) := handleHbReplyFirst { seenAtMs := none } 21000 e q
  r := r ++ [("HB-3: a node that replies before the FIRST update reports no age: rejected",
    badNever == .hb e q none && !(freshEvidence e q badNever))]
  let (n2, err) := handleHb n0 21000 false e q
  r := r ++ [("HB-3: bad arguments -> op_error and operator_seen_at is NOT updated (the case the reviewer named)",
    err == .opError && n2 == n0 && !(freshEvidence e q err))]
  r := r ++ [("HB-3: after a valid HB, a poll by M (age since the update) is fresh: age 3 s < S; after 8 s of silence the same node reads stale",
    let a := 24000 - 21000; let b := 30000 - 21000
    a < sMs && b ≥ sMs)]

  -- (HB-4) a legacy member blocks resume
  r := r ++ [("HB-4: all members answer a valid stale OPSEEN -> resume",
    resumeOk [.ok (some 9000), .ok none, .ok (some 8000)])]
  r := r ++ [("HB-4: ONE legacy member (`op_error` to repl_lease_query) is unknown -> no resume, whatever the others say",
    !(resumeOk [.ok (some 9000), .opError, .ok none]))]
  r := r ++ [("HB-4: malformed / timeout member -> no resume; a fresh member (age < S) -> no resume",
    !(resumeOk [.ok (some 9000), .malformed]) && !(resumeOk [.ok (some 9000), .timeout])
      && !(resumeOk [.ok (some 9000), .ok (some (sMs - 1))]))]

  -- (HB-5) mixed-version settle fallback
  r := r ++ [("HB-5: a capable successor needs the settle, in either gate state (not satisfied -> not a candidate)",
    settleRequired .capable true && settleRequired .capable false
      && !(settleOk .capable true { since := 20000, lastOk := some 20000 } 21000))]
  r := r ++ [("HB-5: a capable successor with W seconds of continuous valid HB passes",
    settleOk .capable true { since := 20000, lastOk := some 22900 } 23000)]
  r := r ++ [("HB-5: an UNKNOWN-capability successor needs the settle (fail closed) and cannot get it from op_error rounds",
    settleRequired .unknown true && !(settleOk .unknown true { since := 20000, lastOk := none } 99000))]
  r := r ++ [("HB-5: a LEGACY successor needs no settle (gate closed or open): rule 12 promotion is not blocked by an HB it can never answer",
    settleOk .legacy false { since := 0, lastOk := none } 0 && settleOk .legacy true { since := 0, lastOk := none } 0)]
  -- the fallback is safe only together with HB-4: a legacy successor X is a member of M's map -> M's poll gets op_error
  r := r ++ [("HB-5: the waiver is paired with HB-4: with a legacy successor in M's member set M never resumes, so the settle has nothing to protect",
    let membersOfM := [Q.ok (some 9000), Q.opError]   -- the legacy successor + another stale slave
    !(resumeOk membersOfM) && !(settleRequired .legacy true))]
  -- a mixed roll: every combination of (gate, cap) leaves at least one promotable candidate when a legacy/unknown-resolved one exists
  r := r ++ [("HB-5: a mixed roll never blocks a promotion forever: a legacy-only set of live candidates is promotable (no settle) and a capable one after W",
    let caps := [Cap.legacy, Cap.capable, Cap.legacy]
    let stuck : Hb := { since := 99000, lastOk := none }
    caps.any fun c => settleOk c false stuck 100000)]
  r := r ++ [("HB-5: the settle for a capable candidate follows hb_since: one non-fresh round resets it, W of fresh rounds restores it",
    let h0 : Hb := { since := 0, lastOk := some 0 }
    let h1 := stepHb h0 5000 true     -- gap 5 s < S - RPC = 7 s: continues
    let h2 := stepHb h1 10000 false   -- a miss
    let h3 := stepHb h2 15000 true
    let h4 := stepHb h3 20000 true
    h1.since == 0 && h2.since == 10000 && h3.since == 15000 && h4.since == 15000
      && settleOk .capable true h4 20000 == true && !(settleOk .capable true h3 15000))]
  r := r ++ [("HB-5: a gap >= S - RPC between two successful rounds also resets hb_since (a stalled operator tick)",
    let h1 := stepHb { since := 0, lastOk := some 0 } 7000 true
    h1.since == 7000)]

  -- (HB-6) capability classification and what is sent
  r := r ++ [("HB-6: stats read with lease_cap >= 1 -> capable; read without lease_cap (or 0) -> legacy; stats not read -> unknown",
    classify true (some 1) == .capable && classify true (some 0) == .legacy
      && classify true none == .legacy && classify false none == .unknown && classify false (some 1) == .unknown)]
  r := r ++ [("HB-6: the heartbeat is sent to capable and unknown nodes, the old `version` probe to legacy nodes (no op_error is provoked)",
    sendCap .capable == "hb" && sendCap .unknown == "hb" && sendCap .legacy == "version")]

  -- (HB-7) the streak input is unchanged: legacy liveness feeds UnreachableNode.step exactly as today
  r := r ++ [("HB-7: the (key, reached) pairs given to UnreachableNode.step for a legacy node equal today's probe verdicts (VERSION / op_error = reached, anything else = not)",
    [Reply.version, .opError, .malformed, .timeout].map (reached .legacy e q) == [true, true, false, false])]
  return r

end FlareOperator.UnitTestsMasterTermHB

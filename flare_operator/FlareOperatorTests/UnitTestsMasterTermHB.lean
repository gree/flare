/-
  UnitTestsMasterTermHB.lean — pinning model for the master term fence (P7,
  docs/design-master-term-fence.md rev 9) §I-3 O3.1 / O4.2 and §I-2.7: what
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
  /-- `HB <seen_epoch> <seen_seq> <applied_map_version> <operator_seen_age_ms|-> ...`
      (rev 9, P2): `epoch`/`seq` are the node's STORED last-seen key (read from
      the store after the update), NOT an echo of the request -/
  | hb (epoch seq : Nat) (ageMs : Option Nat)
  | opError
  | version
  | malformed
  | timeout
  deriving BEq, Repr

/-- the operator's RPC deadline (ms): the same 1 s as the probe -/
def rpcMs : Nat := FlareOperator.UnreachableNode.monitorReadTimeoutMs

/-- §I-3 O3.1 (rev 9): a valid HB carries the node's STORED last-seen key and
    it equals (this epoch, this seq), and an `operator_seen_age_ms` measured in the
    same snapshot (<= the RPC deadline) -/
def validHb (epoch seq : Nat) : Reply → Bool
  | .hb e q (some age) => e == epoch && q == seq && age ≤ rpcMs
  | _ => false

/-- rev 8's check, kept only to show the hole: it accepted the request's own
    (epoch, seq) echoed back plus age <= 1 s, which a node that replies BEFORE
    updating passes whenever the previous HB was <= 1 s ago -/
def validHbRev8Echo (epoch seq : Nat) (requestEcho : Nat × Nat) : Reply → Bool
  | .hb _ _ (some age) => requestEcho == (epoch, seq) && age ≤ rpcMs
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
  | .legacy => true   -- rev 10: no waiver (see `UnitTestsMasterTermRace` RC-5..RC-9); a legacy node cannot satisfy it

/-- rev 9: besides W of continuous valid HB, the LAST valid HB must be recent
    (`now - lastOk < S - RPC`). Found by the explicit-interleaving model
    (`UnitTestsMasterTermRace` RC-4): without it a node whose HBs stopped long
    ago still passes with an old `since`. -/
def settleOk (cap : Cap) (gateOpen : Bool) (h : Hb) (now : Nat) : Bool :=
  !settleRequired cap gateOpen
    || (now - h.since ≥ wMs && match h.lastOk with | some t => now - t < sMs - rpcMs | none => false)

/-- reply of the old master M's `repl_lease_query` poll for one member (§I-3 O4.2) -/
inductive Q
  | ok (ageMs : Option Nat)   -- valid OPSEEN; none = never seen = infinite
  | opError                   -- a legacy flared does not know the op
  | malformed
  | timeout
  deriving BEq, Repr

/-- O4.2 (a)(b): resume only when EVERY member gave a valid OPSEEN and all ages >= S.
    rev 10: `OPSEEN -` (the node has not seen the operator since its own boot = never) is UNKNOWN,
    not stale (`UnitTestsMasterTermRace` RC-5/RC-6: a restarted X must not let M resume). -/
def resumeOk (members : List Q) : Bool :=
  members.all fun q => match q with
    | .ok none => false
    | .ok (some a) => a ≥ sMs
    | _ => false

/-- the flared side of §I-3 O3.1 as an order of events. The node keeps ONE
    struct {key = (epoch, seq), at} written together by the update (a mutex /
    seqlock in C++: key and `at` are never seen torn). `key` only grows
    (lexicographic max) so concurrent HBs and a late older-seq HB cannot move
    it backwards; `at` is the arrival time of the latest HB of any seq (a late
    older-seq HB is still real contact from an operator = safe side). -/
structure NodeModel where
  seenAtMs : Option Nat            -- operator_seen_at in the node's boottime ms
  key : Option (Nat × Nat)         -- stored last-seen (epoch, seq)
  deriving BEq, Repr

def keyMax (a : Option (Nat × Nat)) (b : Nat × Nat) : Nat × Nat :=
  match a with
  | none => b
  | some (e, q) => if e > b.1 || (e == b.1 && q ≥ b.2) then (e, q) else b

/-- the reply is built from the STORED values, in one snapshot after the update -/
def snapshotReply (n : NodeModel) (now : Nat) : Reply :=
  match n.key, n.seenAtMs with
  | some (e, q), some t => .hb e q (some (now - t))
  | _, _ => .malformed

/-- validate -> update (store key = max, at = now) -> reply from the store (the contract) -/
def handleHb (n : NodeModel) (now : Nat) (argsOk : Bool) (epoch seq : Nat) : NodeModel × Reply :=
  if !argsOk then (n, .opError)
  else let n' : NodeModel := { seenAtMs := some now, key := some (keyMax n.key (epoch, seq)) }
       (n', snapshotReply n' now)

/-- reply -> update (violates the contract): the reply is built from the store as
    it was BEFORE this request (its key and age are those of an earlier HB) -/
def handleHbReplyFirst (n : NodeModel) (now : Nat) (epoch seq : Nat) : NodeModel × Reply :=
  let n' : NodeModel := { seenAtMs := some now, key := some (keyMax n.key (epoch, seq)) }
  (n', snapshotReply n now)

def sendCap (cap : Cap) : String := match cap with | .legacy => "version" | _ => "hb"

/-- what the operator read from `stats` of a node (rev 9, P1-b). A flared that
    returns `ERROR` for an unknown opcode CANNOT be told from one that returns
    `ERROR` for bad arguments (src/lib/op.cc:73 and op_error.cc:67 both send
    `result_error` = "ERROR", op.h:169), so legacy is identified by `stats` only:
    the `version` line (op_stats.cc:154) predates `lease_cap`. -/
inductive Stats
  | failed                              -- connect / timeout / no END
  | noVersion                           -- read, but no `version` line (truncated / not flared stats)
  | ok (leaseCap : Option Nat)          -- read with the `version` line
  deriving BEq, Repr

/-- classification from one stats read; `ageMs` = how old the read is -/
def classify (st : Stats) (ageMs : Nat := 0) (maxAgeMs : Nat := 10000) : Cap :=
  if ageMs > maxAgeMs then .unknown
  else match st with
    | .failed => .unknown
    | .noVersion => .unknown
    | .ok (some n) => if n ≥ 1 then .capable else .legacy
    | .ok none => .legacy

/-- what a reply to an HB we sent does to the classification. ONLY a valid HB
    (positive proof: only an implementation of the contract can produce the stored
    key) upgrades. `ERROR` / `version` / malformed / timeout never change it. -/
def reclassify (cap : Cap) (epoch seq : Nat) (r : Reply) : Cap :=
  if validHb epoch seq r then .capable else cap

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

  -- (HB-3) update-before-response ordering (flared contract, modelled). The node
  -- replies with its STORED (epoch, seq) and the age of the same snapshot.
  let n0 : NodeModel := { seenAtMs := some 1000, key := some (e, q - 1) }   -- last update 20 s ago, seq q-1
  let (n1, ok) := handleHb n0 21000 true e q
  r := r ++ [("HB-3: validate -> update -> reply from the store: the reply is valid, carries the stored key (e, q) and age 0, operator_seen_at is updated",
    freshEvidence e q ok && n1.seenAtMs == some 21000 && n1.key == some (e, q) && ok == .hb e q (some 0))]
  let (_, bad) := handleHbReplyFirst n0 21000 e q
  r := r ++ [("HB-3: a node that replies BEFORE updating reports the OLD stored key (e, q-1) and the OLD age (20 s): rejected",
    bad == .hb e (q - 1) (some 20000) && !(freshEvidence e q bad))]
  let (_, badNever) := handleHbReplyFirst { seenAtMs := none, key := none } 21000 e q
  r := r ++ [("HB-3: a node that replies before the FIRST update has no stored key: rejected",
    badNever == .malformed && !(freshEvidence e q badNever))]
  let (n2, err) := handleHb n0 21000 false e q
  r := r ++ [("HB-3: bad arguments -> op_error and operator_seen_at / the stored key are NOT updated (the case the reviewer named)",
    err == .opError && n2 == n0 && !(freshEvidence e q err))]
  r := r ++ [("HB-3: after a valid HB, a poll by M (age since the update) is fresh: age 3 s < S; after 8 s of silence the same node reads stale",
    let a := 24000 - 21000; let b := 30000 - 21000
    a < sMs && b ≥ sMs)]

  -- (HB-3b, rev 9 P2) THIS request updated it: stored == (this epoch, this seq)
  let nPrev : NodeModel := { seenAtMs := some 20500, key := some (e, q - 1) }   -- a previous HB 0.5 s ago
  let (_, badPrev) := handleHbReplyFirst nPrev 21000 e q
  r := r ++ [("HB-3b: THE REVIEWER'S CASE: the previous HB was 0.5 s ago (age <= 1 s); a node that replies before updating passes rev 8's echo+age check but is REJECTED by the stored-key check",
    validHbRev8Echo e q (e, q) badPrev && !(freshEvidence e q badPrev) && badPrev == .hb e (q - 1) (some 500))]
  let (nU, goodPrev) := handleHb nPrev 21000 true e q
  r := r ++ [("HB-3b: the same node with the contract order: key (e, q), age 0: accepted, and the previous HB's seq no longer matches",
    freshEvidence e q goodPrev && nU.key == some (e, q) && !(freshEvidence e (q - 1) goodPrev))]
  -- a node that never updates the key (update skipped / a stub) never matches a NEW seq
  r := r ++ [("HB-3b: a stale seen state (older key, any age) never matches a new seq: every seq below q is rejected for q",
    [0, 1, q - 1].all fun k => !(freshEvidence e q (.hb e k (some 0))))]
  r := r ++ [("HB-3b: an older EPOCH's stored key never matches (a restarted operator's seq counter cannot collide with an old epoch's)",
    !(freshEvidence e q (.hb (e - 1) q (some 0))) && !(freshEvidence e q (.hb (e + 1) q (some 0))))]
  -- concurrent HBs of the same epoch: A = seq 5, B = seq 6, both updated before either reply is built
  let nc : NodeModel := { seenAtMs := none, key := none }
  let (nA, _) := handleHb nc 1000 true e 5
  let (nB, replyB) := handleHb nA 1000 true e 6
  let replyA_late := snapshotReply nB 1000        -- A's reply built after B's update
  r := r ++ [("HB-3b: CONCURRENT HBs (seq 5, 6 interleaved): the node stores the MAX key (6); A's late reply carries 6 -> rejected for seq 5 (conservative: A retries with a new seq), B's reply is accepted for seq 6",
    nB.key == some (e, 6) && !(freshEvidence e 5 replyA_late) && freshEvidence e 6 replyB && freshEvidence e 6 replyA_late)]
  -- the other order: A's reply is built BEFORE B's update
  let (nA2, replyA) := handleHb nc 1000 true e 5
  let (nB2, replyB2) := handleHb nA2 1000 true e 6
  r := r ++ [("HB-3b: CONCURRENT, other interleaving (A replied before B updated): A accepted for 5, B for 6; the key never moves back",
    freshEvidence e 5 replyA && freshEvidence e 6 replyB2 && nB2.key == some (e, 6))]
  -- a LATE older-seq HB: the key does not move backwards, `at` is still contact
  let (nL, replyL) := handleHb nB2 1500 true e 3
  r := r ++ [("HB-3b: a LATE older-seq HB (seq 3 after 6) refreshes `at` (real contact: safe side) but the key stays (e, 6): its reply is rejected for seq 3",
    nL.key == some (e, 6) && nL.seenAtMs == some 1500 && !(freshEvidence e 3 replyL))]
  -- another epoch (a new leader) takes over the key: lexicographic max
  let (nE, _) := handleHb nB2 2000 true (e + 1) 1
  r := r ++ [("HB-3b: a NEWER epoch's first HB (e+1, seq 1) replaces the key (lexicographic max); the older epoch's late HB then no longer matches and does not move it",
    nE.key == some (e + 1, 1) && (handleHb nE 2100 true e 99).1.key == some (e + 1, 1))]

  -- (HB-4) a legacy member blocks resume
  r := r ++ [("HB-4: all members answer a valid stale OPSEEN (real age >= S) -> resume",
    resumeOk [.ok (some 9000), .ok (some 8000), .ok (some 60000)])]
  r := r ++ [("HB-4 (rev 10): a member that reports never-seen (`OPSEEN -`, restarted since the operator's last HB) is unknown -> no resume; rev 9 counted it as stale",
    !(resumeOk [.ok (some 9000), .ok none, .ok (some 8000)]) && !(resumeOk [.ok none]))]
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
  r := r ++ [("HB-5 (rev 10): a LEGACY successor needs the settle like everyone else (no waiver) and can never satisfy it: its HB answer is op_error, so hb_since only resets and lastOk stays none",
    settleRequired .legacy true && settleRequired .legacy false
      && !(settleOk .legacy false { since := 0, lastOk := none } 99000)
      && !(settleOk .legacy true { since := 0, lastOk := none } 99000)
      && (stepHb (stepHb { since := 0, lastOk := none } 5000 false) 10000 false).lastOk.isNone)]
  -- the waiver is gone: HB-4 (a legacy member blocks M's resume) is a second, independent layer, not the reason for promotion
  r := r ++ [("HB-5 (rev 10): a legacy member still blocks M's resume (HB-4) but promotion does not rely on it any more",
    let membersOfM := [Q.ok (some 9000), Q.opError]   -- the legacy successor + another stale slave
    !(resumeOk membersOfM) && settleRequired .legacy true)]
  -- availability cost of dropping the waiver: a legacy-only set of candidates is held; it becomes promotable when a pod restarts as the new image
  r := r ++ [("HB-5 (rev 10): the cost: a legacy-only candidate set is held (masterless) until a candidate is capable; a mixed roll ends it",
    let stuck : Hb := { since := 99000, lastOk := none }
    let held := [Cap.legacy, Cap.legacy].all fun c => !(settleOk c false stuck 100000)
    let restarted : Hb := { since := 96000, lastOk := some 99500 }   -- restarted as the new image, valid HB for >= W
    held && settleOk Cap.capable false restarted 100000)]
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

  -- (HB-6) capability classification (rev 9, P1-b: ONLY stats identifies legacy) and what is sent
  r := r ++ [("HB-6: stats read WITH `version` and lease_cap >= 1 -> capable; with `version` and no (or 0) lease_cap -> legacy",
    classify (.ok (some 1)) == .capable && classify (.ok (some 0)) == .legacy && classify (.ok none) == .legacy)]
  r := r ++ [("HB-6: stats failed, or read WITHOUT the `version` line (partial / not flared stats) -> unknown, never legacy",
    classify .failed == .unknown && classify .noVersion == .unknown)]
  r := r ++ [("HB-6: a stats read older than the freshness bound (10 s) is unknown whatever it said",
    classify (.ok none) 10001 == .unknown && classify (.ok (some 1)) 10001 == .unknown
      && classify (.ok none) 10000 == .legacy)]
  r := r ++ [("HB-6: the heartbeat is sent to capable and unknown nodes, the old `version` probe to legacy nodes (no ERROR is provoked)",
    sendCap .capable == "hb" && sendCap .unknown == "hb" && sendCap .legacy == "version")]
  -- the reviewer's P1-b: an ERROR never classifies
  r := r ++ [("HB-6: an `ERROR` (op_error) reply to an HB NEVER changes the classification: an unknown node stays unknown (the bad-argument ERROR is the same bytes as the unknown-opcode ERROR)",
    reclassify .unknown e q .opError == .unknown && reclassify .capable e q .opError == .capable
      && reclassify .legacy e q .opError == .legacy)]
  r := r ++ [("HB-6: malformed / timeout / VERSION replies never classify either; only a VALID HB (stored key == (epoch, seq)) upgrades unknown to capable",
    [Reply.malformed, .timeout, .version, .opError].all (fun x => reclassify .unknown e q x == .unknown)
      && reclassify .unknown e q (.hb e q (some 0)) == .capable
      && reclassify .unknown e q (.hb e (q + 1) (some 0)) == .unknown)]
  r := r ++ [("HB-6: a node whose stats say `lease_cap >= 1` but answers ERROR to a well-formed HB stays capable-by-stats and is a CONTRACT VIOLATION: not reached, not fresh, never legacy",
    reclassify (classify (.ok (some 1))) e q .opError == .capable
      && !(reached .capable e q .opError) && !(freshEvidence e q .opError))]
  r := r ++ [("HB-6: an unknown node is never a settle-free candidate: ERROR rounds keep it blocked at any time",
    let h : Hb := stepHb { since := 0, lastOk := none } 30000 (freshEvidence e q .opError)
    settleRequired (reclassify .unknown e q .opError) true && !(settleOk (reclassify .unknown e q .opError) true h 99000))]
  -- the recency of the settle (race model RC-4): W of HB are not enough if the last one is old
  r := r ++ [("HB-6b: settle needs the LAST valid HB to be recent (< S - RPC): since 0, last 10 s ago -> not ok at 10 s even though now - since >= W",
    !(settleOk .capable true { since := 0, lastOk := some 0 } 10000)
      && settleOk .capable true { since := 0, lastOk := some 4000 } 10000)]

  -- (HB-7) the streak input is unchanged: legacy liveness feeds UnreachableNode.step exactly as today
  r := r ++ [("HB-7: the (key, reached) pairs given to UnreachableNode.step for a legacy node equal today's probe verdicts (VERSION / op_error = reached, anything else = not)",
    [Reply.version, .opError, .malformed, .timeout].map (reached .legacy e q) == [true, true, false, false])]
  return r

end FlareOperator.UnitTestsMasterTermHB

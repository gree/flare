/-
  UnitTestsMasterTermRace.lean — an explicit-interleaving model of the master
  term fence race (P7, docs/design-master-term-fence.md rev 9, §I-2.8 / §I-3
  O4.2 / §I-4.2.2). NOTHING here is wired into the operator or flared.

  The model is ONE partition with an old master M, an old slave S (always in
  M's map, never reached by the operator, always answers `stale`), and a new
  node X that the operator adds to the partition at map version 1 (M's map
  is version 0 until M acks version 1). The operator can be restarted at any
  time (in-memory state lost, persisted state kept). Every interleaving of
  the following events is explored by breadth first search over the whole
  state space (time bounded at `maxT`), and the safety predicate

      bad := M can accept a write now  AND  X is master now

  is checked in every reachable state:

    tick        time += 1
    cutM        the operator loses M for good (M still serves clients)
    addX        the operator adds X to p: mapV := 1 and lastAdded[X] := 1 in
                the SAME persisted commit (one ConfigMap CAS)
    hbM         (linked) M applies the current map, its lease is renewed, the
                operator reads the ack (applied_map_version) into memory
    persistAck  the operator persists the acked version (lagging write)
    restart     operator restart / leader change: in-memory state is lost
    hbX         operator heartbeat to X (X.operator_seen_at := now)
    probeFailM  one failed probe of M (>= 5 s after the previous probe or the
                last successful hbM: the 5 s interval, same tick as the lease)
    pollM       M's resume check (O4.2) after its lease expired
    promoteX    the operator promotes X (missed >= 3 probes, settle, gate)

  The gate is a parameter so the SAME search shows that the rev 8 gate (the
  current map when M's ack is unknown) is unsafe and that the rev 9 gate
  (persisted lower bound of M's acked version + persisted lastAdded) is safe.
-/
import Std.Data.HashSet
import Std.Data.HashMap
import FlareOperator.StateMachine.UnreachableNode

namespace FlareOperator.UnitTestsMasterTermRace

def tLease : Nat := 12     -- T (lease_ms / 1000)
def sSec   : Nat := 8      -- S
def vSec   : Nat := 2      -- V
def wSec   : Nat := 3      -- W
def gapSec : Nat := 7      -- S - RPC: a longer gap between two HBs resets hb_since
def maxT   : Nat := 40     -- bound of the exploration

structure St where
  now : Nat
  linked : Bool                 -- the operator reaches M
  mapV : Nat                    -- persisted: current map version
  lastAddedX : Option Nat       -- persisted (same commit as mapV): version X joined p
  floorP : Option Nat           -- persisted lower bound of M's acked version
  ackM : Option Nat             -- in memory: M's acked version (lost by restart)
  mApplied : Nat                -- M's applied map version
  mLease : Nat                  -- M's lease deadline
  mResume : Nat                 -- M's resume deadline (0 = none)
  hbSince : Option Nat          -- in memory
  hbLast : Option Nat           -- in memory (= X.operator_seen_at as the operator knows it)
  xSeen : Option Nat            -- X's operator_seen_at (X's own state; survives restart)
  missM : Nat                   -- in memory: consecutive failed probes of M
  lastProbe : Nat
  xMaster : Bool
  -- rev 10: the image of X and its restarts (only moved when `Cfg.xEvents`)
  xCapable : Bool               -- X runs the new image (HB / lease_cap / OPSEEN); false = legacy
  bootN : Nat                   -- X's boot nonce (saturating count of restarts)
  clsT : Option Nat             -- in memory: time of the last stats read that classified X as legacy
  hbNonce : Option Nat          -- in memory: X's boot nonce as of the start of the current HB streak
  deriving BEq, Hashable, Repr

inductive Gate
  /-- rev 8: M's acked version if known, otherwise the current map -/
  | rev8CurrentMap
  /-- rev 9: persisted lastAdded[X] <= max(persisted floor, in-memory ack); none -> not a candidate -/
  | rev9Persisted
  /-- rev 9 without the persisted floor: only the in-memory ack (fail closed after restart) -/
  | rev9MemoryOnly
  deriving BEq

structure Cfg where
  gate : Gate
  recency : Bool        -- the settle also requires now - hb_last < S - RPC (rev 9)
  /-- rev 10: events of X's image and restart (legacy stats read, restart as the new image,
      boot nonce change). false = the rev 9 model exactly. -/
  xEvents : Bool := false
  /-- X starts as a legacy (old image) pod -/
  startLegacy : Bool := false
  /-- rev 9 waiver: a successor classified legacy by a stats read at most `waiverTtl` s ago needs no settle -/
  waiver : Bool := false
  waiverTtl : Nat := 10
  /-- rev 10 (b): a node that has not seen the operator since its own boot answers "never";
      the resume check treats that as UNKNOWN (no resume), not as stale -/
  neverUnknown : Bool := false
  /-- the operator restarts the hb streak when X's boot nonce in the HB reply changes -/
  nonceReset : Bool := false
  deriving BEq

def init : St :=
  { now := 0, linked := true, mapV := 0, lastAddedX := none, floorP := some 0, ackM := some 0
  , mApplied := 0, mLease := tLease, mResume := 0, hbSince := none, hbLast := none
  , xSeen := none, missM := 0, lastProbe := 0, xMaster := false
  , xCapable := true, bootN := 0, clsT := none, hbNonce := none }

def mWrites (s : St) : Bool := s.now < s.mLease || s.now < s.mResume

def bad (s : St) : Bool := mWrites s && s.xMaster

/-- age (seconds) of X's operator_seen_at as X reports it; none = never seen = infinite -/
def xStale (s : St) : Bool :=
  match s.xSeen with | none => true | some t => s.now - t ≥ sSec

/-- M's resume check over the members of M's APPLIED map (S always; X once M applied
    version 1). O4.2 (b): X must be stale; (c): once X is master it reports its
    higher serving term in `seen_term`, so M does not resume (O5: higher term). -/
def pollOk (c : Cfg) (s : St) : Bool :=
  if s.mApplied ≥ 1 then
    -- a legacy X answers ERROR to repl_lease_query: unknown, never a resume (O4.2 (a))
    s.xCapable && (if c.neverUnknown then s.xSeen.isSome else true) && xStale s && !s.xMaster
  else true

def settleOk (c : Cfg) (s : St) : Bool :=
  match s.hbSince, s.hbLast with
  | some a, some l => s.now - a ≥ wSec && (!c.recency || s.now - l < gapSec)
  | _, _ => false

def gateOk (c : Cfg) (s : St) : Bool :=
  match c.gate with
  | .rev8CurrentMap =>
      match s.ackM with
      | some a => match s.lastAddedX with | some t => t ≤ a | none => false
      | none => s.mapV ≥ 1                    -- the substitution the reviewer rejected
  | .rev9Persisted =>
      let fl := match s.floorP, s.ackM with
        | some f, some a => some (max f a) | some f, none => some f
        | none, some a => some a | none, none => none
      match s.lastAddedX, fl with | some t, some f => t ≤ f | _, _ => false
  | .rev9MemoryOnly =>
      match s.lastAddedX, s.ackM with | some t, some a => t ≤ a | _, _ => false

/-- state-space reduction: forget how long ago a time stamp is once the answer of every
    guard that reads it can no longer change (stale since >= S, hb gap >= S - RPC, settle
    age >= W, probe spacing >= 5, expired leases). Guards are monotone in `now`, so this is
    exact, not an approximation. -/
def norm (c : Cfg) (s : St) : St :=
  let clampLo (t : Nat) (k : Nat) : Nat := max t (s.now - k)
  { s with
    xSeen := s.xSeen.map (clampLo · sSec)
    hbLast := s.hbLast.map (clampLo · gapSec)
    hbSince := s.hbSince.map (clampLo · wSec)
    clsT := s.clsT.map (clampLo · (c.waiverTtl + 1))
    lastProbe := clampLo s.lastProbe 5
    mLease := if s.mLease ≤ s.now then 0 else s.mLease
    mResume := if s.mResume ≤ s.now then 0 else s.mResume }

def stepHb (c : Cfg) (s : St) : St :=
  if !s.xCapable then
    -- legacy X: ERROR, not a valid HB: reached but no freshness evidence; the streak is lost
    { s with hbSince := none, hbNonce := none }
  else
    let since := match s.hbSince, s.hbLast with
      | some a, some l => if s.now - l ≥ gapSec then some s.now else some a
      | _, _ => some s.now
    let nonceChanged := c.nonceReset && (match s.hbNonce with | some n => n != s.bootN | none => false)
    let since := if nonceChanged then some s.now else since
    { s with xSeen := some s.now, hbLast := some s.now, hbSince := since, hbNonce := some s.bootN }

/-- settle, or the rev 9 waiver for a successor the operator classified legacy -/
def promoteOk (c : Cfg) (s : St) : Bool :=
  settleOk c s ||
    (c.waiver && match s.clsT with | some t => s.now - t ≤ c.waiverTtl | none => false)

/-- all successors of `s` (one per enabled event), with the event's name -/
def succs (c : Cfg) (s : St) : List (String × St) := Id.run do
  let mut r : List (String × St) := []
  let pollRes : St := if pollOk c s then { s with mResume := s.now + vSec } else { s with mResume := 0 }
  if s.now < maxT then r := r ++ [("tick", { s with now := s.now + 1 })]
  if s.xMaster then
    -- only M's side can still matter once X is master (X's role never goes back in this model)
    if s.now ≥ s.mLease then r := r ++ [("pollM", pollRes)]
    return r
  if s.linked then r := r ++ [("cutM", { s with linked := false })]
  if s.mapV = 0 then r := r ++ [("addX", { s with mapV := 1, lastAddedX := some 1 })]
  if s.linked then
    r := r ++ [("hbM", { s with mApplied := s.mapV, mLease := s.now + tLease, ackM := some s.mapV, missM := 0, lastProbe := s.now })]
  match s.ackM with
  | some a => if (s.floorP.getD 0 < a) || s.floorP.isNone then r := r ++ [("persistAck", { s with floorP := some a })]
  | none => pure ()
  r := r ++ [("restart", { s with ackM := none, hbSince := none, hbLast := none, missM := 0, clsT := none, hbNonce := none })]
  r := r ++ [("hbX", stepHb c s)]
  if c.xEvents then
    -- stats read of X: a legacy X is classified legacy (waiver input), a capable one clears it
    r := r ++ [("statsX", { s with clsT := if s.xCapable then none else some s.now })]
    -- X's pod restarts (as the new image: legacy -> capable): operator_seen_at is in memory, so it
    -- is "never" again; the boot nonce changes; the operator's streak is NOT cleared by this alone
    if s.bootN < 2 then
      r := r ++ [("restartX", { s with xCapable := true, bootN := s.bootN + 1, xSeen := none })]
  if !s.linked && s.now ≥ s.lastProbe + 5 then
    r := r ++ [("probeFailM", { s with missM := s.missM + 1, lastProbe := s.now })]
  if s.now ≥ s.mLease then r := r ++ [("pollM", pollRes)]
  if s.missM ≥ 3 && promoteOk c s && gateOk c s then r := r ++ [("promoteX", { s with xMaster := true })]
  return r

/-- breadth first over every interleaving. Returns (states visited, the first bad
    state with the event trace that reaches it) -/
def init0 (c : Cfg) : St := { init with xCapable := !c.startLegacy }

def explore (c : Cfg) : Nat × Option (St × List String) := Id.run do
  let mut seen : Std.HashMap St (Option (St × String)) := Std.HashMap.emptyWithCapacity 4096
  seen := seen.insert (init0 c) none
  let mut frontier : Array St := #[init0 c]
  let mut count := 1
  for _ in [0:200] do
    if frontier.isEmpty then break
    let mut next : Array St := #[]
    for s in frontier do
      if bad s then
        -- rebuild the trace
        let mut tr : List String := []
        let mut cur := s
        for _ in [0:400] do
          match seen.getD cur none with
          | none => break
          | some (par, ev) => tr := ev :: tr; cur := par
        return (count, some (s, tr))
      for (ev, t0) in succs c s do
        let t := norm c t0
        if !seen.contains t then
          seen := seen.insert t (some (s, ev))
          count := count + 1
          next := next.push t
    frontier := next
  return (count, none)

/-- is some state with `xMaster` reachable (the search is not vacuous) -/
def reaches (c : Cfg) (goal : St → Bool) : Bool := Id.run do
  let mut seen : Std.HashSet St := Std.HashSet.emptyWithCapacity 4096
  seen := seen.insert (init0 c)
  let mut frontier : Array St := #[init0 c]
  for _ in [0:200] do
    if frontier.isEmpty then break
    let mut next : Array St := #[]
    for s in frontier do
      if goal s then return true
      for (_, t0) in succs c s do
        let t := norm c t0
        if !seen.contains t then
          seen := seen.insert t
          next := next.push t
    frontier := next
  return false

def reachesPromotion (c : Cfg) : Bool := reaches c (·.xMaster)

def traceStr : Option (St × List String) → String
  | none => "none"
  | some (s, tr) => s!"{(repr s).pretty 100000} via {tr}"

def cfgRev9 : Cfg := { gate := .rev9Persisted, recency := true }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- (RC-0) the constants are the design's
  r := r ++ [("RC-0: constants: T=12 S=8 V=2 W=3, W >= V+1, V = 2 s poll + RPC, gap = S - RPC",
    tLease == 12 && sSec == 8 && vSec == 2 && wSec == 3 && wSec ≥ vSec + 1
      && gapSec == sSec - FlareOperator.UnreachableNode.monitorReadTimeoutMs / 1000)]
  -- (RC-1) the race the reviewer described is found when the gate is rev 8's
  let (n8, cex8) := explore { gate := .rev8CurrentMap, recency := true }
  r := r ++ [("RC-1: NEGATIVE CONTROL (rev 8 gate: the current map when M's ack is unknown): the search FINDS a double-write state (M cut, X added, operator restart, M resumes, X promoted)",
    cex8.isSome && n8 > 100)]
  r := r ++ [(s!"trace(rev8) {traceStr cex8}", true)]
  r := r ++ [("RC-1: the counterexample is the reviewer's: M still applied version 0, X is in the map at version 1, ack unknown (restart), X promoted while M writes",
    match cex8 with
    | some (s, _) => s.mApplied == 0 && s.mapV == 1 && s.ackM.isNone && s.xMaster && mWrites s
    | none => false)]
  -- (RC-2) rev 9: persisted lower bound + persisted lastAdded: no interleaving is bad
  let (n9, cex9) := explore cfgRev9
  r := r ++ [(s!"trace(rev9) {traceStr cex9}", true)]
  r := r ++ [("RC-2: rev 9 gate (persisted ack floor + persisted lastAdded, one commit with the map): NO interleaving of restart / addX / hbM / persistAck / hbX / probe / pollM / promote reaches a double write",
    cex9.isNone && n9 > 1000)]
  r := r ++ [("RC-2: the search is not vacuous: rev 9 still reaches a promotion (X added, M acked version 1, persisted)",
    reachesPromotion cfgRev9)]
  -- (RC-3) the memory-only variant is safe too (fail closed) — the persisted floor is availability, not safety
  let (_, cexM) := explore { gate := .rev9MemoryOnly, recency := true }
  r := r ++ [("RC-3: without the persisted floor the gate is still safe (fail closed after a restart): the persisted floor exists for availability",
    cexM.isNone)]
  -- (RC-4) the settle needs recency (found by this search: rev 8's settleOk had no recency check)
  let (_, cexR) := explore { gate := .rev9Persisted, recency := false }
  r := r ++ [("RC-4: NEGATIVE CONTROL (settle without `now - hb_last < S - RPC`, as rev 8's settleOk): the search FINDS a double write; the recency check is needed",
    cexR.isSome)]
  -- ===== rev 10: X's image restart (legacy -> new image), the stats read, the boot nonce =====
  -- RC-5 control: the rev 9 waiver (legacy successor needs no settle; X "never seen" = stale)
  let c5 : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true, startLegacy := true, waiver := true }
  let (n5, cex5) := explore c5
  r := r ++ [(s!"trace(rev9 waiver) {traceStr cex5}", true)]
  r := r ++ [(s!"RC-5: NEGATIVE CONTROL (rev 9 waiver: stats says legacy, X restarts as the new image, M's poll sees a never-seen = stale X, X promoted without settle): the search FINDS a double write ({n5} states)",
    cex5.isSome)]
  -- RC-6 control: the hole is not specific to the waiver: a capable X that restarts between two HBs
  let c6 : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true }
  let (n6, cex6) := explore c6
  r := r ++ [(s!"trace(capable restart, settle only) {traceStr cex6}", true)]
  r := r ++ [(s!"RC-6: NEGATIVE CONTROL (option (a) alone: no waiver, but never-seen = stale): a CAPABLE X restarting inside the HB streak also reaches a double write ({n6} states)",
    cex6.isSome)]
  -- RC-7: the boot nonce alone (operator side streak reset) does not close it either: M's poll
  -- runs between X's restart and the operator's next HB, so the operator learns too late
  let c7 : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true, startLegacy := true, nonceReset := true }
  let (n7, cex7) := explore c7
  r := r ++ [(s!"trace(a + nonce reset) {traceStr cex7}", true)]
  r := r ++ [(s!"RC-7: NEGATIVE CONTROL (option (a) + operator-side boot-nonce streak reset, never-seen = stale): still a double write ({n7} states): the operator learns of the restart only at its next HB, after M's poll",
    cex7.isSome)]
  -- RC-8 control: option (b) (never = unknown) with the rev 9 waiver (stats age <= 10 s) kept
  let c8 : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true, startLegacy := true, waiver := true, neverUnknown := true }
  let (n8b, cex8b) := explore c8
  r := r ++ [(s!"trace(b + waiver ttl 10) {traceStr cex8b}", true)]
  r := r ++ [(s!"RC-8: NEGATIVE CONTROL ((b) with the waiver kept, stats age <= 10 s): still a double write ({n8b} states): X restarts, one HB makes it fresh, goes stale 8 s after the last HB while the stale classification is still inside its 10 s age",
    cex8b.isSome)]
  -- RC-9 THE CHOSEN RULE (rev 10): (a) no waiver + (b) never-seen = unknown
  let c9 : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true, startLegacy := true, neverUnknown := true }
  let (n9b, cex9b) := explore c9
  r := r ++ [(s!"trace(a+b, X starts legacy) {traceStr cex9b}", true)]
  r := r ++ [(s!"RC-9: CHOSEN RULE (a)+(b): X starts legacy; interleavings of stats read, restart as the new image (boot nonce change), HB before/after M's poll, operator restart, probe, promote, M's resume poll, cutM, addX, persist: NO double write ({n9b} states)",
    cex9b.isNone && n9b > 1000000)]
  let c9c : Cfg := { c9 with startLegacy := false }
  let (n9c, cex9c) := explore c9c
  r := r ++ [(s!"trace(a+b, X starts capable) {traceStr cex9c}", true)]
  r := r ++ [(s!"RC-9c: CHOSEN RULE (a)+(b): X starts capable and restarts (also inside the HB streak): NO double write ({n9c} states)",
    cex9c.isNone && n9c > 1000000)]
  -- the search is not vacuous: the chosen rule still promotes (capable X) and M still resumes (availability)
  r := r ++ [("RC-9d: not vacuous: the chosen rule still reaches a promotion of a capable X (also after a restart of X)", reachesPromotion c9c)]
  r := r ++ [("RC-9d: not vacuous: with a legacy start the chosen rule promotes only after X restarted as the new image and settled",
    reaches c9 (fun s => s.xMaster && s.xCapable && s.bootN ≥ 1))]
  r := r ++ [("RC-9d: a legacy X is never promoted (the rule has no waiver): no reachable state with X master and X legacy",
    !(reaches c9 (fun s => s.xMaster && !s.xCapable)))]
  r := r ++ [("RC-9d: availability of M's resume is kept: M resumes when X was seen by the operator before and has been silent >= S (whole-operator outage)",
    reaches c9c (fun s => s.now < s.mResume && s.mApplied ≥ 1 && s.xSeen.isSome))]
  -- (b) as a table: what M's poll does for X's report
  let base : St := { init with mApplied := 1, now := 30 }
  let neverC : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true, neverUnknown := true }
  let rev9C : Cfg := { gate := .rev9Persisted, recency := true, xEvents := true }
  r := r ++ [("RC-9e: poll table (b): X reports never-seen -> unknown (no resume); rev 9 treated it as stale (resume)",
    !(pollOk neverC { base with xSeen := none }) && pollOk rev9C { base with xSeen := none })]
  r := r ++ [("RC-9e: poll table (b): X seen the operator before the outage and is silent >= S -> stale, M resumes (rule 12 keep serving); seen < S ago -> no resume",
    pollOk neverC { base with xSeen := some 20 } && !(pollOk neverC { base with xSeen := some 23 }))]
  r := r ++ [("RC-9e: poll table: a legacy X (ERROR) never lets M resume, in both rules",
    !(pollOk neverC { base with xSeen := some 1, xCapable := false }) && !(pollOk rev9C { base with xSeen := some 1, xCapable := false }))]
  r := r ++ [("RC-9e: a legacy X's HB answer is no freshness evidence: it clears the streak (never settles)",
    (stepHb neverC { base with xCapable := false, hbSince := some 1, hbLast := some 2 }).hbSince.isNone)]
  return r

end FlareOperator.UnitTestsMasterTermRace

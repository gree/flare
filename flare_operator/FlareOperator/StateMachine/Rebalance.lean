/-
  StateMachine/Rebalance.lean — the automatic placement rebalance (design copy
  placement 8; user decisions D1 "master/slave swaps are allowed, planned, never
  loop, the placement converges" and D2). Pure: everything here is a function of
  its arguments; Main reads the observations, persists the record
  (`status.placementPlan`) BEFORE it acts, and acts.

  What it plans. Only moves made of operations the operator already has, each
  keeping every partition's real copies at or above their current number at
  every instant:

    seat      a spare proxy `dst` is seated as one more slave of partition p
              (the copies are now c+1), it syncs, and only then the colocated
              slave `src` is demoted to a proxy (back to c). No data is thrown
              away before the new copy is Active and synced.
    handover  a master `src` hands over to its Active slave `dst` through the
              ordered lossless handover (Handover.lean); no data moves. The
              handover leaves the old master a PROXY (not a slave), so a handover
              alone takes a copy away until a repair rebuilds one (CI 49005486721:
              a partition had one seat for 33 s). The move therefore seats a spare
              proxy `extra` as one more slave first (the copies are c+1), waits
              until it is Active and synced, and only then asks the handover
              (c copies again, the old master the new spare).

  The potential Φ = (C, Z, M) of 8.2, in the rank of the declaration (hard above
  soft, hostname above zone inside a mode, M last):
    C  node clashes      Σp (seats p − distinct nodes of p)
    Z  zone shortfall    Σp (min(seats p, nz) − distinct zones of p), nz = the
                         zones the cluster's pods are on
    M  master clashes    (masters on a node) − (distinct nodes holding a master)
  A move is planned only if it STRICTLY decreases Φ lexicographically (a lateral
  move is never planned), so a run of moves cannot cycle and cannot be longer
  than the number of Φ values. After a move the planner replans from what is
  observed; there is never a second move before the first is complete and the
  cluster has been steady and unchanged for `stablePasses` passes and
  `stableMs`, plus a cool-down.

  The record is the plan, its cursor and the bounds. Each step of the executor
  decides from the OBSERVED layout (before / in flight / after), so a restarted
  operator or a new leader resumes the plan, or abandons it when the layout is
  none of those: a move is never applied twice and two moves never overlap.
-/
import Lean.Data.Json
import FlareOperator.StateMachine.AssignSeats

namespace FlareOperator.Rebalance

open FlareOperator.K8s
open FlareOperator.PlacementAssign (Domains levelOrder)

/-! ## The layout -/

inductive Role where
  | master | slave | proxy
  deriving Repr, BEq, Inhabited

/-- One flared pod as the planner sees it. A Down entry is not a pod (the caller
    leaves it out). `active`: Active in the node map and the pod Ready (a Prepare
    slave is a seat that is not Active). `node` / `zone`: the value of the
    declared hostname / zone domain, `none` = unknown (a Pending pod, a missing
    label): a pod with an unknown value is neutral and never a move's target. -/
structure Pod where
  key : String
  node : Option String := none
  zone : Option String := none
  role : Role := .proxy
  partition : Nat := 0
  active : Bool := true
  deriving Repr, BEq, Inhabited

def Pod.isSeat (p : Pod) : Bool := p.role != .proxy

def seatsOf (pods : List Pod) : List Pod := pods.filter (·.isSeat)

def partitionsOf (pods : List Pod) : List Nat := ((seatsOf pods).map (·.partition)).eraseDups

private def distinctCount (l : List String) : Nat := l.eraseDups.length

/-- C: copies of a partition on one node, over all partitions -/
def nodeShortfall (pods : List Pod) : Nat :=
  (partitionsOf pods).foldl (init := 0) fun acc p =>
    let ns := ((seatsOf pods).filter (·.partition == p)).filterMap (·.node)
    acc + (ns.length - distinctCount ns)

/-- how many distinct zones the cluster's pods (spares too) are on -/
def zonesObserved (pods : List Pod) : Nat := distinctCount (pods.filterMap (·.zone))

/-- Z: a partition's copies in fewer zones than the cluster has (and than it has
    copies); a single observed zone is satisfied by definition (2.1.5) -/
def zoneShortfall (pods : List Pod) : Nat :=
  let nz := zonesObserved pods
  (partitionsOf pods).foldl (init := 0) fun acc p =>
    let zs := ((seatsOf pods).filter (·.partition == p)).filterMap (·.zone)
    let k := Nat.min zs.length nz
    acc + (k - Nat.min (distinctCount zs) k)

/-- M: masters on a node that holds another master -/
def masterShortfall (pods : List Pod) : Nat :=
  let ms := (pods.filter (·.role == .master)).filterMap (·.node)
  ms.length - distinctCount ms

abbrev Phi := List Nat

/-- Φ in the declared rank; a component of an `off` domain is not there, with
    every domain off Φ is empty and there is nothing to plan -/
def phi (d : Domains) (pods : List Pod) : Phi :=
  (levelOrder d).map (fun isHost => if isHost then nodeShortfall pods else zoneShortfall pods)
    ++ (if d.hostname != .off then [masterShortfall pods] else [])

/-- strict lexicographic order on equal-length lists -/
def lexLt : List Nat → List Nat → Bool
  | a :: as, b :: bs => a < b || (a == b && lexLt as bs)
  | _, _ => false

def Phi.positive (p : Phi) : Bool := p.any (· > 0)

/-- the layout as one string, independent of the input order -/
def digest (pods : List Pod) : String :=
  let rows := pods.map fun p =>
    s!"{p.key}:{match p.role with | .master => "M" | .slave => "S" | .proxy => "P"}{p.partition}:{p.active}:{p.node.getD "-"}:{p.zone.getD "-"}"
  String.intercalate "," (rows.toArray.qsort (· < ·)).toList

/-- a short stable name of a layout (FNV-1a 64 over its digest, in hex): what the
    record keeps instead of the whole digest -/
def digestId (pods : List Pod) : String :=
  let h := (digest pods).foldl (init := (14695981039346656037 : UInt64)) fun acc ch =>
    (acc ^^^ (UInt64.ofNat ch.toNat)) * 1099511628211
  let digits := "0123456789abcdef".toList
  String.mk ((List.range 16).reverse.map fun i => digits.getD ((h.toNat >>> (4 * i)) % 16) '0')

/-! ## Moves -/

inductive Kind where
  | seat | handover
  deriving Repr, BEq, Inhabited

structure Move where
  kind : Kind
  partition : Nat
  /-- seat: the colocated slave that is retired; handover: the old master -/
  src : String
  /-- seat: the spare proxy that is seated; handover: the successor slave -/
  dst : String
  /-- handover: the spare proxy seated as one more slave BEFORE the handover (the
      old master becomes a proxy, so without it the partition would lose a copy);
      seat: unused -/
  extra : String := ""
  deriving Repr, BEq, Inhabited

def Move.key (m : Move) : String :=
  s!"{match m.kind with | .seat => "seat" | .handover => "handover"}|{m.partition}|{m.src}|{m.dst}|{m.extra}"

/-- seats before handovers when the Φ they lead to is equal: fewer master moves -/
def Move.rank (m : Move) : Nat := match m.kind with | .seat => 0 | .handover => 1

/-- the proxy the move seats as a slave first -/
def Move.seatKey (m : Move) : String := match m.kind with | .seat => m.dst | .handover => m.extra

def Move.label (m : Move) : String :=
  match m.kind with
  | .seat => s!"partition {m.partition}: seat {m.dst} as a slave, then retire {m.src}"
  | .handover =>
    s!"partition {m.partition}: seat {m.extra} as one more slave, then hand the master over from {m.src} to {m.dst}"

/-- the layout when the move is complete -/
def apply (pods : List Pod) (m : Move) : List Pod :=
  pods.map fun x =>
    match m.kind with
    | .seat =>
      if x.key == m.dst then { x with role := .slave, partition := m.partition, active := true }
      else if x.key == m.src then { x with role := .proxy, partition := 0, active := true }
      else x
    | .handover =>
      if x.key == m.dst then { x with role := .master }
      else if x.key == m.src then { x with role := .proxy, partition := 0, active := true }
      else if x.key == m.extra then { x with role := .slave, partition := m.partition, active := true }
      else x

/-- the layout while a move is in flight: the new copy exists, the old one is
    not yet retired / not yet handed over (c + 1 copies) -/
def applyAdd (pods : List Pod) (m : Move) (active : Bool) : List Pod :=
  pods.map fun x =>
    if x.key == m.seatKey then { x with role := .slave, partition := m.partition, active } else x

private def find (pods : List Pod) (k : String) : Option Pod := pods.find? (·.key == k)

def activeCopies (pods : List Pod) (p : Nat) : Nat :=
  (pods.filter fun x => x.isSeat && x.partition == p && x.active).length

def activeMaster (pods : List Pod) (p : Nat) : Bool :=
  pods.any fun x => x.role == .master && x.partition == p && x.active

/-- Every copy of the cluster is Active (no Prepare slave, no rebuild: one
    rebuild in flight at a time, and none while anything is not Active). -/
def steady (pods : List Pod) : Bool := pods.all fun x => !x.isSeat || x.active

/-- Can the move start now (8.1): steady, the partition keeps its master and at
    least `minCopies` Active copies, the pods concerned are what the move says. -/
def eligible (minCopies : Nat) (pods : List Pod) (m : Move) : Bool :=
  steady pods && activeMaster pods m.partition && activeCopies pods m.partition ≥ minCopies &&
  match m.kind with
  | .seat =>
    (find pods m.dst).any (fun x => x.role == .proxy && x.active && x.node.isSome)
    && (find pods m.src).any (fun x => x.role == .slave && x.active && x.partition == m.partition)
  | .handover =>
    (find pods m.src).any (fun x => x.role == .master && x.active && x.partition == m.partition)
    && (find pods m.dst).any (fun x => x.role == .slave && x.active && x.partition == m.partition)
    && m.extra != m.src && m.extra != m.dst
    && (find pods m.extra).any (fun x => x.role == .proxy && x.active && x.node.isSome)

structure Config where
  d : Domains := {}
  /-- a partition needs this many Active copies (master included) for a move -/
  minCopies : Nat := 2
  /-- the most moves in one plan -/
  maxMoves : Nat := 8
  stablePasses : Nat := 5
  stableMs : Nat := 300000
  cooldownMs : Nat := 600000
  /-- a plan is shown this long before its first step -/
  noticeMs : Nat := 300000
  /-- one move (seat, sync, retire / a handover) may take this long -/
  moveTimeoutMs : Nat := 1800000
  /-- more discards than this within an hour halt the rebalance -/
  maxDiscards : Nat := 3
  haltBackoffMs : Nat := 3600000
  /-- a violation open this long (clock stopped by 8.7) is BoundExceeded -/
  resolveBoundMs : Nat := 1800000
  /-- executed moves remembered for the undo check -/
  historyDepth : Nat := 16

/-- Every move that strictly lowers Φ, with the Φ it leads to. -/
def candidates (c : Config) (pods : List Pod) : List (Move × Phi) :=
  let before := phi c.d pods
  let seats := seatsOf pods
  let spares := pods.filter fun x => x.role == .proxy && x.active && x.node.isSome
  let seatMoves := (seats.filter (·.role == .slave)).flatMap fun s =>
    spares.map fun q => ({ kind := .seat, partition := s.partition, src := s.key, dst := q.key } : Move)
  let hoMoves := (seats.filter (·.role == .master)).flatMap fun m =>
    (seats.filter fun s => s.role == .slave && s.partition == m.partition).flatMap fun s =>
      spares.map fun q =>
        ({ kind := .handover, partition := m.partition, src := m.key, dst := s.key, extra := q.key } : Move)
  (seatMoves ++ hoMoves).filterMap fun mv =>
    if !eligible c.minCopies pods mv then none
    else
      let after := phi c.d (apply pods mv)
      if lexLt after before then some (mv, after) else none

/-- The best strictly improving move: the lowest Φ, ties by the move's key. The
    key is unique to a move, so the order is total and the answer does not
    depend on the order of `pods`. -/
def nextMove (c : Config) (pods : List Pod) : Option (Move × Phi) :=
  (candidates c pods).foldl (init := none) fun acc cand =>
    match acc with
    | none => some cand
    | some best =>
      let better :=
        lexLt cand.2 best.2 ||
        (cand.2 == best.2 && (cand.1.rank < best.1.rank || (cand.1.rank == best.1.rank && cand.1.key < best.1.key)))
      if better then some cand else some best

/-- The plan from `pods`: the moves in order (each planned on the layout the
    previous ones lead to), at most `maxMoves`; `true` = it was cut there while
    more improvement exists. -/
def plan (c : Config) (pods : List Pod) : List Move × Bool := Id.run do
  let mut cur := pods
  let mut out : List Move := []
  for _ in [0:c.maxMoves] do
    match nextMove c cur with
    | none => break
    | some (m, _) =>
      out := out ++ [m]
      cur := apply cur m
  return (out, (nextMove c cur).isSome)

/-! ## The record (`status.placementPlan`) -/

inductive StepState where
  | pending | started | seated | done
  deriving Repr, BEq, Inhabited

def StepState.toString : StepState → String
  | .pending => "pending" | .started => "started" | .seated => "seated" | .done => "done"

def StepState.ofString : String → Option StepState
  | "pending" => some .pending | "started" => some .started
  | "seated" => some .seated | "done" => some .done | _ => none

structure Step where
  move : Move
  state : StepState := .pending
  startedMs : Nat := 0
  deriving Repr, BEq, Inhabited

structure Plan where
  id : String
  /-- the layout the plan was computed from -/
  digest : String
  phiBefore : Phi
  phiTarget : Phi
  steps : List Step
  createdMs : Nat
  noticeUntilMs : Nat
  /-- cut at `maxMoves` while more improvement exists -/
  truncated : Bool := false
  deriving Repr, BEq, Inhabited

structure Record where
  plan : Option Plan := none
  seq : Nat := 0
  /-- the layouts left by executed moves, newest first (the undo check) -/
  history : List String := []
  /-- wall times (ms) of the plans abandoned recently -/
  discards : List Nat := []
  /-- the rebalance is halted: reason, until (wall ms) -/
  halted : Option (String × Nat) := none
  /-- reason and since (wall ms) of the layout that is NOT being resolved:
      LocalOptimum / Halted / BoundExceeded -/
  unresolved : Option (String × Nat) := none
  stepsDone : Nat := 0
  plansTotal : Nat := 0
  discardsTotal : Nat := 0
  lastDoneMs : Nat := 0
  /-- how long a violation has been open with the cluster allowed to act (ms) -/
  clockMs : Nat := 0
  lastTickMs : Nat := 0
  /-- Idle / Planned / Executing / Waiting / Paused / Unresolved, with the reason -/
  state : String := "Idle"
  reason : String := ""
  deriving Repr, BEq, Inhabited

private def indexed {α : Type} (l : List α) : List (Nat × α) :=
  (l.foldl (init := (0, ([] : List (Nat × α)))) fun (i, acc) x => (i + 1, acc ++ [(i, x)])).2

/-- the step in progress (the first that is not done) -/
def Plan.cursor? (pl : Plan) : Option (Nat × Step) :=
  (indexed pl.steps).find? fun (_, s) => s.state != .done

def Plan.complete (pl : Plan) : Bool := pl.steps.all (·.state == .done)

/-! ### JSON -/

open Lean (Json)

def Move.toJson (m : Move) : Json :=
  Json.mkObj [("kind", Json.str (match m.kind with | .seat => "seat" | .handover => "handover")),
    ("partition", Json.num m.partition), ("src", Json.str m.src), ("dst", Json.str m.dst),
    ("extra", Json.str m.extra)]

def Move.ofJson? (j : Json) : Option Move := do
  let k ← (j.getObjValAs? String "kind").toOption
  let kind ← if k == "seat" then some Kind.seat else if k == "handover" then some Kind.handover else none
  let partition ← (j.getObjValAs? Nat "partition").toOption
  let src ← (j.getObjValAs? String "src").toOption
  let dst ← (j.getObjValAs? String "dst").toOption
  -- a plan of an older release has no `extra`: its handover is not asked (see the executor)
  let extra := (j.getObjValAs? String "extra").toOption.getD ""
  some { kind, partition, src, dst, extra }

private def natsJson (l : List Nat) : Json := Json.arr (l.toArray.map (fun (n : Nat) => (Json.num n : Json)))

private def natsOf? (j : Json) : Option (List Nat) := do
  let a ← j.getArr?.toOption
  a.toList.mapM fun x => x.getNat?.toOption

def Step.toJson (s : Step) : Json :=
  Json.mkObj [("move", s.move.toJson), ("state", Json.str s.state.toString), ("startedMs", Json.num s.startedMs)]

def Step.ofJson? (j : Json) : Option Step := do
  let move ← Move.ofJson? (← (j.getObjVal? "move").toOption)
  let state ← StepState.ofString (← (j.getObjValAs? String "state").toOption)
  let startedMs := (j.getObjValAs? Nat "startedMs").toOption.getD 0
  some { move, state, startedMs }

def Plan.toJson (p : Plan) : Json :=
  Json.mkObj [("id", Json.str p.id), ("digest", Json.str p.digest), ("phiBefore", natsJson p.phiBefore),
    ("phiTarget", natsJson p.phiTarget), ("steps", Json.arr (p.steps.toArray.map Step.toJson)),
    ("createdMs", Json.num p.createdMs), ("noticeUntilMs", Json.num p.noticeUntilMs),
    ("truncated", Json.bool p.truncated)]

def Plan.ofJson? (j : Json) : Option Plan := do
  let id ← (j.getObjValAs? String "id").toOption
  let digest ← (j.getObjValAs? String "digest").toOption
  let phiBefore ← natsOf? (← (j.getObjVal? "phiBefore").toOption)
  let phiTarget ← natsOf? (← (j.getObjVal? "phiTarget").toOption)
  let stepsJ ← (← (j.getObjVal? "steps").toOption).getArr?.toOption
  let steps ← stepsJ.toList.mapM Step.ofJson?
  some { id, digest, phiBefore, phiTarget, steps,
         createdMs := (j.getObjValAs? Nat "createdMs").toOption.getD 0,
         noticeUntilMs := (j.getObjValAs? Nat "noticeUntilMs").toOption.getD 0,
         truncated := (j.getObjValAs? Bool "truncated").toOption.getD false }

def Record.toJson (r : Record) : Json :=
  Json.mkObj ([("seq", Json.num r.seq), ("history", Json.arr (r.history.toArray.map Json.str)),
    ("discards", natsJson r.discards), ("stepsDone", Json.num r.stepsDone),
    ("plansTotal", Json.num r.plansTotal), ("discardsTotal", Json.num r.discardsTotal),
    ("lastDoneMs", Json.num r.lastDoneMs), ("clockMs", Json.num r.clockMs),
    ("lastTickMs", Json.num r.lastTickMs), ("state", Json.str r.state), ("reason", Json.str r.reason)]
    ++ (match r.plan with | some p => [("plan", p.toJson)] | none => [])
    ++ (match r.halted with
        | some (why, u) => [("halted", Json.mkObj [("reason", Json.str why), ("untilMs", Json.num u)])]
        | none => [])
    ++ (match r.unresolved with
        | some (why, s) => [("unresolved", Json.mkObj [("reason", Json.str why), ("sinceMs", Json.num s)])]
        | none => []))

/-- the record as it was persisted; anything unreadable is "no record" (the
    layout is then judged afresh, never trusted) -/
def Record.ofJson? (j : Json) : Option Record := do
  let nat := fun (k : String) => (j.getObjValAs? Nat k).toOption.getD 0
  let plan := match (j.getObjVal? "plan").toOption with
    | some pj => Plan.ofJson? pj
    | none => none
  -- a plan that is present but unreadable must not be silently dropped into
  -- "no plan" while its step may be in flight: the whole record is refused
  if (j.getObjVal? "plan").toOption.isSome && plan.isNone then none else
  let halted := (j.getObjVal? "halted").toOption.bind fun h =>
    match (h.getObjValAs? String "reason").toOption, (h.getObjValAs? Nat "untilMs").toOption with
    | some w, some u => some (w, u) | _, _ => none
  let unresolved := (j.getObjVal? "unresolved").toOption.bind fun h =>
    match (h.getObjValAs? String "reason").toOption, (h.getObjValAs? Nat "sinceMs").toOption with
    | some w, some s => some (w, s) | _, _ => none
  some { plan, seq := nat "seq",
         history := ((j.getObjVal? "history").toOption.bind (·.getArr?.toOption)).map
           (fun a => a.toList.filterMap fun x => x.getStr?.toOption) |>.getD [],
         discards := ((j.getObjVal? "discards").toOption.bind natsOf?).getD [],
         halted, unresolved, stepsDone := nat "stepsDone", plansTotal := nat "plansTotal",
         discardsTotal := nat "discardsTotal", lastDoneMs := nat "lastDoneMs",
         clockMs := nat "clockMs", lastTickMs := nat "lastTickMs",
         state := ((j.getObjValAs? String "state").toOption).getD "Idle",
         reason := ((j.getObjValAs? String "reason").toOption).getD "" }

/-! ## The executor -/

/-- what the operator observes besides the layout -/
inductive HO where
  /-- no handover entry for the step's partition -/
  | none
  | running
  | done
  | aborted
  deriving Repr, BEq, Inhabited

/-- Stability of the planner's input: the digest has been the same for
    `passes` consecutive passes and `sinceMs` (the caller's memory; a restart
    starts it afresh, which only delays). -/
structure Stability where
  digest : String := ""
  passes : Nat := 0
  sinceMs : Nat := 0
  deriving Repr, BEq, Inhabited

def Stability.update (s : Stability) (d : String) (nowMs : Nat) : Stability :=
  if s.digest == d then { s with passes := s.passes + 1 }
  else { digest := d, passes := 1, sinceMs := nowMs }

def Stability.stable (c : Config) (s : Stability) (nowMs : Nat) : Bool :=
  s.passes ≥ c.stablePasses && nowMs ≥ s.sinceMs + c.stableMs

structure Obs where
  nowMs : Nat
  pods : List Pod
  /-- a condition of 8.7 holds (reason): a node move or cordon, a rolling update
      or chart upgrade, a handover / repair / failover that is not the plan's
      own, a drain, a NotReady node, the breaker, an emergency pause -/
  closed : Option String := none
  /-- the stop switch: the annotation's value -/
  paused : Option String := none
  stable : Bool := true
  handover : HO := .none
  /-- pods whose copy is verified in sync (repl_read_source_eligible) -/
  synced : List String := []

inductive Action where
  | none
  /-- seat the proxy `key` as a slave of the partition -/
  | seat (key : String) (partition : Nat)
  /-- demote the slave `key` of the partition to a proxy -/
  | retire (key : String) (partition : Nat)
  /-- ask the ordered handover: partition, old master, successor -/
  | handover (partition : Nat) (src dst : String)
  deriving Repr, BEq, Inhabited

private def discardRec (c : Config) (r : Record) (now : Nat) (why : String) : Record :=
  let recent := (r.discards.filter fun t => now < t + 3600000) ++ [now]
  let r := { r with plan := none, discards := recent, discardsTotal := r.discardsTotal + 1 }
  if recent.length > c.maxDiscards then
    { r with halted := some (s!"the plan was discarded {recent.length} times within an hour (last: {why})", now + c.haltBackoffMs) }
  else { r with reason := s!"plan discarded: {why}" }

private def haltRec (c : Config) (r : Record) (now : Nat) (why : String) : Record :=
  { r with halted := some (why, now + c.haltBackoffMs) }

private def setStep (pl : Plan) (i : Nat) (s : Step) : Plan :=
  { pl with steps := (indexed pl.steps).map fun (j, x) => if j == i then s else x }

/-- The ordered handover may be asked: the master and the successor are Active,
    and the extra copy is an Active slave of the partition, so the partition has
    `minCopies + 1` Active copies and has `minCopies` again once the old master is
    a proxy. -/
def handoverGate (c : Config) (pods : List Pod) (m : Move) : Bool :=
  (find pods m.src).any (fun x => x.role == .master && x.active && x.partition == m.partition)
  && (find pods m.dst).any (fun x => x.role == .slave && x.active && x.partition == m.partition)
  && (find pods m.extra).any (fun x => x.role == .slave && x.active && x.partition == m.partition)
  && activeCopies pods m.partition ≥ c.minCopies + 1

/-- the persisted record after a pass and the single action it asks for -/
def step (c : Config) (r0 : Record) (o : Obs) : Record × Action :=
  let now := o.nowMs
  let phiNow := phi c.d o.pods
  let violated := phiNow.positive
  -- the bound's clock runs while the cluster is allowed to act (8.7 stops it)
  let delta := if r0.lastTickMs == 0 || now < r0.lastTickMs then 0 else Nat.min (now - r0.lastTickMs) 120000
  let clock :=
    if !violated then 0 else if o.closed.isNone then r0.clockMs + delta else r0.clockMs
  let r1 : Record := { r0 with clockMs := clock, lastTickMs := now }
  -- a halt ends after its backoff: the plan is dropped, the layout is judged afresh
  let r1 := match r1.halted with
    | some (_, until_) => if now ≥ until_ then { r1 with halted := none, plan := none, discards := [] } else r1
    | none => r1
  let finish := fun (r : Record) (act : Action) (st why : String) =>
    let unresolved :=
      match r.halted with
      | some _ => some ("Halted", match r.unresolved with | some ("Halted", s) => s | _ => now)
      | none =>
        if violated && r.clockMs > c.resolveBoundMs then
          some ("BoundExceeded", match r.unresolved with | some ("BoundExceeded", s) => s | _ => now)
        else match r.unresolved with
          | some ("LocalOptimum", s) => if violated then some ("LocalOptimum", s) else none
          | _ => none
    ({ r with unresolved := unresolved, state := st, reason := why }, act)
  -- a halted rebalance acts on nothing
  match r1.halted with
  | some (why, _) => finish r1 .none "Unresolved" s!"Halted: {why}"
  | none =>
  let blocked : Option String :=
    match o.closed with
    | some w => some w
    | none => if !o.stable then some "the layout has not been unchanged long enough" else none
  -- ── no plan in progress: compute one ───────────────────────────────────
  let startNew := fun (r : Record) =>
    if !violated then
      finish { r with plan := none, unresolved := none } .none "Idle" "every declared domain is satisfied"
    else
      match blocked with
      | some w => finish r .none "Waiting" w
      | none =>
        let (moves, trunc) := plan c o.pods
        -- the undo check: the plan stops before the first move that would lead back
        -- to a layout an earlier move left (each move is judged on the layout the
        -- ones before it lead to, so what remains is still a consistent plan)
        let moves := (moves.foldl (init := (o.pods, ([] : List Move), false)) fun (cur, acc, stop) m =>
          let nxt := apply cur m
          if stop || r.history.contains (digestId nxt) then (cur, acc, true) else (nxt, acc ++ [m], false)).2.1
        match moves with
        | [] =>
          let why := "no move that strictly lowers the potential is possible (not enough spare proxies, a longer chain would be needed, or the move would undo an earlier one)"
          finish { r with plan := none, unresolved := some ("LocalOptimum", match r.unresolved with | some ("LocalOptimum", s) => s | _ => now) }
            .none "Unresolved" why
        | _ =>
          let final := moves.foldl apply o.pods
          let seq := r.seq + 1
          let pl : Plan :=
            { id := s!"plan-{seq}", digest := digestId o.pods, phiBefore := phiNow, phiTarget := phi c.d final,
              steps := moves.map (fun m => ({ move := m } : Step)), createdMs := now,
              noticeUntilMs := now + c.noticeMs, truncated := trunc }
          finish { r with plan := some pl, seq, plansTotal := r.plansTotal + 1, unresolved := none }
            .none "Planned" s!"{pl.id}: {moves.length} move(s) planned, the first starts in {c.noticeMs / 1000} s"
  match r1.plan with
  | none => startNew r1
  | some pl =>
  match pl.cursor? with
  | none =>
    -- finished: a new plan only after the cool-down
    if violated && now < r1.lastDoneMs + c.cooldownMs then
      finish { r1 with plan := some pl } .none "Waiting" "cool-down after the last move"
    else startNew { r1 with plan := none }
  | some (i, st) =>
    let mv := st.move
    let timedOut := st.state != .pending && now > st.startedMs + c.moveTimeoutMs
    let inPlan := fun (r : Record) (p : Plan) => { r with plan := some p }
    let dstNow := find o.pods mv.dst
    let srcNow := find o.pods mv.src
    let wait := fun (why : String) =>
      finish (inPlan r1 pl) .none (if o.paused.isSome && st.state == .pending then "Paused" else "Executing") why
    match mv.kind, st.state with
    -- ── seat: not started ────────────────────────────────────────────────
    | .seat, .pending =>
      -- already done (a pass that was not recorded): the layout is the "after"
      if (srcNow.any fun x => x.role == .proxy) && (dstNow.any fun x => x.role == .slave && x.partition == mv.partition && x.active) then
        let pl' := setStep pl i { st with state := .done }
        finish (inPlan { r1 with stepsDone := r1.stepsDone + 1, lastDoneMs := now, clockMs := 0 } pl') .none "Executing"
          s!"{mv.label} was already done"
      else if !eligible c.minCopies o.pods mv then
        -- the layout is none of before / after: abandon (never repair a plan)
        if o.closed.isSome || !(steady o.pods) then
          finish (inPlan r1 pl) .none "Waiting" (o.closed.getD "a copy is not Active")
        else finish (discardRec c r1 now s!"the layout no longer matches the plan ({mv.label})") .none "Waiting" "plan discarded: the layout changed"
      else if let some why := o.paused then
        finish (inPlan r1 pl) .none "Paused" s!"paused: {why}"
      else if let some why := blocked then
        finish (inPlan r1 pl) .none "Waiting" why
      else if now < pl.noticeUntilMs then
        finish (inPlan r1 pl) .none "Planned" s!"{pl.id}: notice period, no move starts for {c.noticeMs / 1000} s after the plan was made"
      else if now < r1.lastDoneMs + c.cooldownMs then
        finish (inPlan r1 pl) .none "Waiting" "cool-down after the last move"
      else
        let pl' := setStep pl i { st with state := .started, startedMs := now }
        finish (inPlan { r1 with history := (digestId o.pods :: r1.history).take c.historyDepth } pl')
          (.seat mv.dst mv.partition) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.label}"
    -- ── seat: the new slave was asked for ────────────────────────────────
    | .seat, .started =>
      if timedOut then
        finish (haltRec c (inPlan r1 pl) now s!"{mv.label}: the new copy was not Active and synced within {c.moveTimeoutMs / 1000} s") .none "Unresolved" "move timeout"
      else match dstNow with
        | some x =>
          if x.role == .slave && x.partition == mv.partition then
            if x.active && o.synced.contains mv.dst then
              let pl' := setStep pl i { st with state := .seated }
              -- the old copy goes only while the partition keeps `minCopies` Active
              -- copies without it (the new copy counted)
              if activeCopies o.pods mv.partition ≥ c.minCopies + 1 then
                finish (inPlan r1 pl') (.retire mv.src mv.partition) "Executing"
                  s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.dst} is Active and synced; retiring {mv.src}"
              else
                finish (inPlan r1 pl') .none "Executing"
                  s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.dst} is Active and synced; {mv.src} stays until the partition has {c.minCopies + 1} Active copies"
            else wait s!"{pl.id} step {i + 1}/{pl.steps.length}: waiting for {mv.dst} to sync"
          else if x.role == .proxy then
            -- the seat was not applied (or lost): ask again, nothing else changed
            if x.active && x.node.isSome && (srcNow.any fun s => s.role == .slave && s.partition == mv.partition) && steady o.pods then
              finish (inPlan r1 pl) (.seat mv.dst mv.partition) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: seat asked again"
            else wait "waiting for the target proxy to be Active"
          else finish (discardRec c r1 now s!"{mv.dst} took another role") .none "Waiting" "plan discarded"
        | none => finish (discardRec c r1 now s!"{mv.dst} is gone") .none "Waiting" "plan discarded"
    -- ── seat: the new copy is in, retire the old one ─────────────────────
    | .seat, .seated =>
      if (srcNow.any fun x => x.role == .proxy) then
        let pl' := setStep pl i { st with state := .done }
        finish (inPlan { r1 with stepsDone := r1.stepsDone + 1, lastDoneMs := now, clockMs := 0 } pl') .none "Executing"
          s!"{pl.id} step {i + 1}/{pl.steps.length} done: {mv.label}"
      else if timedOut then
        finish (haltRec c (inPlan r1 pl) now s!"{mv.label}: the old copy was not retired within {c.moveTimeoutMs / 1000} s") .none "Unresolved" "move timeout"
      else if (dstNow.any fun x => x.role == .slave && x.partition == mv.partition && x.active)
          && (srcNow.any fun x => x.role == .slave && x.partition == mv.partition)
          && activeCopies o.pods mv.partition ≥ c.minCopies + 1 then
        finish (inPlan r1 pl) (.retire mv.src mv.partition) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: retiring {mv.src} again"
      else if srcNow.isNone || (dstNow.any fun x => !(x.role == .slave && x.partition == mv.partition)) then
        finish (discardRec c r1 now s!"{mv.src} or {mv.dst} changed during the retire") .none "Waiting" "plan discarded"
      else wait "waiting for the new copy to be Active"
    -- ── handover ─────────────────────────────────────────────────────────
    -- The ordered handover leaves the old master a proxy, so the move first seats
    -- `extra` as one more slave (state started), and asks the handover only when
    -- it is Active and synced (state seated): the copies are c+1 before and c after.
    | .handover, .pending =>
      if (dstNow.any fun x => x.role == .master && x.partition == mv.partition && x.active) then
        let pl' := setStep pl i { st with state := .done }
        finish (inPlan { r1 with stepsDone := r1.stepsDone + 1, lastDoneMs := now, clockMs := 0 } pl') .none "Executing"
          s!"{mv.label} was already done"
      else if mv.extra.isEmpty then
        -- a plan of an older release: its handover would leave the partition a copy short
        finish (discardRec c r1 now s!"the handover has no spare to seat first ({mv.label})") .none "Waiting" "plan discarded: no spare for the extra copy"
      else if !eligible c.minCopies o.pods mv then
        if o.closed.isSome || !(steady o.pods) then
          finish (inPlan r1 pl) .none "Waiting" (o.closed.getD "a copy is not Active")
        else finish (discardRec c r1 now s!"the layout no longer matches the plan ({mv.label})") .none "Waiting" "plan discarded: the layout changed"
      else if let some why := o.paused then
        finish (inPlan r1 pl) .none "Paused" s!"paused: {why}"
      else if let some why := blocked then
        finish (inPlan r1 pl) .none "Waiting" why
      else if now < pl.noticeUntilMs then
        finish (inPlan r1 pl) .none "Planned" s!"{pl.id}: notice period, no move starts for {c.noticeMs / 1000} s after the plan was made"
      else if now < r1.lastDoneMs + c.cooldownMs then
        finish (inPlan r1 pl) .none "Waiting" "cool-down after the last move"
      else
        let pl' := setStep pl i { st with state := .started, startedMs := now }
        finish (inPlan { r1 with history := (digestId o.pods :: r1.history).take c.historyDepth } pl')
          (.seat mv.extra mv.partition) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.label}"
    | .handover, .started =>
      if (dstNow.any fun x => x.role == .master && x.partition == mv.partition) && o.handover != .running then
        let pl' := setStep pl i { st with state := .done }
        finish (inPlan { r1 with stepsDone := r1.stepsDone + 1, lastDoneMs := now, clockMs := 0 } pl') .none "Executing"
          s!"{pl.id} step {i + 1}/{pl.steps.length} done: {mv.label}"
      else if timedOut then
        finish (haltRec c (inPlan r1 pl) now s!"{mv.label}: the extra copy was not Active and synced within {c.moveTimeoutMs / 1000} s") .none "Unresolved" "move timeout"
      else match find o.pods mv.extra with
        | some x =>
          if x.role == .slave && x.partition == mv.partition then
            if x.active && o.synced.contains mv.extra then
              let pl' := setStep pl i { st with state := .seated }
              if handoverGate c o.pods mv && o.closed.isNone then
                finish (inPlan r1 pl') (.handover mv.partition mv.src mv.dst) "Executing"
                  s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.extra} is Active and synced; handing the master over"
              else
                finish (inPlan r1 pl') .none "Executing"
                  s!"{pl.id} step {i + 1}/{pl.steps.length}: {mv.extra} is Active and synced; the handover waits for its gates"
            else wait s!"{pl.id} step {i + 1}/{pl.steps.length}: waiting for {mv.extra} to sync"
          else if x.role == .proxy then
            if x.active && x.node.isSome && (srcNow.any fun s => s.role == .master && s.partition == mv.partition) && steady o.pods then
              finish (inPlan r1 pl) (.seat mv.extra mv.partition) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: seat asked again"
            else wait "waiting for the target proxy to be Active"
          else finish (discardRec c r1 now s!"{mv.extra} took another role") .none "Waiting" "plan discarded"
        | none => finish (discardRec c r1 now s!"{mv.extra} is gone") .none "Waiting" "plan discarded"
    | .handover, _ =>
      if (dstNow.any fun x => x.role == .master && x.partition == mv.partition) && o.handover != .running then
        let pl' := setStep pl i { st with state := .done }
        finish (inPlan { r1 with stepsDone := r1.stepsDone + 1, lastDoneMs := now, clockMs := 0 } pl') .none "Executing"
          s!"{pl.id} step {i + 1}/{pl.steps.length} done: {mv.label}"
      else if timedOut then
        finish (haltRec c (inPlan r1 pl) now s!"{mv.label}: not complete within {c.moveTimeoutMs / 1000} s") .none "Unresolved" "move timeout"
      else match o.handover with
        | .running => wait "the ordered handover is running"
        | .aborted => finish (discardRec c r1 now "the ordered handover was aborted (it left the master where it was)") .none "Waiting" "plan discarded"
        | .done => finish (discardRec c r1 now "the handover finished but the successor is not the master") .none "Waiting" "plan discarded"
        | .none =>
          -- the request was not recorded as an entry (not started, or lost): ask again,
          -- but only while the partition has the extra copy Active (c+1 copies)
          if handoverGate c o.pods mv && o.closed.isNone then
            finish (inPlan r1 pl) (.handover mv.partition mv.src mv.dst) "Executing" s!"{pl.id} step {i + 1}/{pl.steps.length}: handover asked again"
          else wait "waiting for the handover's gates"
    | _, _ => finish (inPlan r1 pl) .none "Executing" ""

/-! ## Unresolved reasons for the series -/

/-- The reason the placement series report for a partition whose violation is
    avoidable (`PlacementDomains.unresolved`): none while a plan is noticed,
    running or waiting inside the bound — a fixable violation under a plan does
    not page. -/
def Record.reasonForSeries (r : Record) : Option String := r.unresolved.map (·.1)

end FlareOperator.Rebalance

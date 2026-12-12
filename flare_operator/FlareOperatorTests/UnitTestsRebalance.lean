/-
  UnitTestsRebalance.lean — checks of StateMachine/Rebalance.lean (design copy
  placement 8, section 10): Φ strictly decreases on every move of every small
  layout, the planner reaches a fixpoint without a repeated state, the plan is a
  function of the layout (input order does not matter), the executor does one
  move at a time with every partition keeping its copies, the bounds halt with a
  reason, a restart resumes (or abandons) the plan from the record, and the
  gates, the pause and the undo check hold. Called from UnitTests.run.
-/
import FlareOperator.StateMachine.Rebalance

namespace FlareOperator.UnitTestsRebalance

open FlareOperator.K8s
open FlareOperator.PlacementAssign (Domains)
open FlareOperator.Rebalance

private def lcg (s : Nat) : Nat := (s * 6364136223846793005 + 1442695040888963407) % 18446744073709551616
private def pick (s : Nat) (n : Nat) : Nat := (s / 65536) % n

private def softSoft : Domains := { hostname := .soft, zone := .soft }
private def hardHost : Domains := { hostname := .hard, zone := .off }
private def hardZone : Domains := { hostname := .off, zone := .hard }
private def softHardZone : Domains := { hostname := .soft, zone := .hard }

/-- pods named p0.. on nodes `nodes[i / perNode]` (zones by node), in the given states -/
private def mkPods (nodes : List String) (zoneOf : String → Option String) (perNode : Nat)
    (states : List (Role × Nat)) : List Pod :=
  (states.zipIdx.map fun ((r, p), i) =>
    let nd := nodes.getD (i / perNode) "?"
    ({ key := s!"p{i}", node := some nd, zone := zoneOf nd, role := r, partition := p } : Pod))

private def stateChoices (parts : Nat) : List (Role × Nat) :=
  [(.proxy, 0)] ++ (List.range parts).flatMap fun p => [(.master, p), (.slave, p)]

private partial def allStates (parts : Nat) : Nat → List (List (Role × Nat))
  | 0 => [[]]
  | n + 1 => (allStates parts n).flatMap fun rest => (stateChoices parts).map (· :: rest)

/-- a layout a cluster can be in: every partition with a seat has exactly one master -/
private def valid (parts : Nat) (states : List (Role × Nat)) : Bool :=
  (List.range parts).all fun p =>
    let ms := (states.filter fun (r, q) => r == .master && q == p).length
    let ss := (states.filter fun (r, q) => r == .slave && q == p).length
    ms ≤ 1 && (ss == 0 || ms == 1)

private def seatCount (pods : List Pod) (p : Nat) : Nat := ((seatsOf pods).filter (·.partition == p)).length

/-- permutations of a list (small lists only) -/
private partial def perms {α : Type} [BEq α] : List α → List (List α)
  | [] => [[]]
  | l => l.foldl (init := []) fun acc x => acc ++ (perms (l.erase x)).map (x :: ·)

private def cfgOf (d : Domains) : Config := { d }

/-- one run of the planner to its fixpoint: every Φ on the way, whether a state
    repeated, whether a partition ever had fewer copies, whether the end has no
    improving move -/
private structure Run where
  chain : List Phi
  repeated : Bool
  copiesKept : Bool
  fixpoint : Bool
  steps : Nat
  final : List Pod

private def runPlanner (c : Config) (pods : List Pod) : Run := Id.run do
  let parts := partitionsOf pods
  let mut cur := pods
  let mut chain := [phi c.d pods]
  let mut seen := [digest pods]
  let mut repeated := false
  let mut kept := true
  let mut steps := 0
  let mut fix := false
  for _ in [0:200] do
    match nextMove c cur with
    | none => fix := true; break
    | some (m, after) =>
      -- the copies while the move is in flight: the new copy exists before the old one goes
      let mid := applyAdd cur m false
      if parts.any fun p => seatCount mid p < seatCount pods p then kept := false
      let next := apply cur m
      if parts.any fun p => seatCount next p != seatCount pods p then kept := false
      if phi c.d next != after then kept := false
      if seen.contains (digest next) then repeated := true
      seen := seen ++ [digest next]
      chain := chain ++ [after]
      cur := next
      steps := steps + 1
  return { chain, repeated, copiesKept := kept, fixpoint := fix, steps, final := cur }

private def strictlyDecreasing : List Phi → Bool
  | a :: b :: rest => lexLt b a && strictlyDecreasing (b :: rest)
  | _ => true

/-! ## The executor, driven by a model of the operator -/

private structure Sim where
  pods : List Pod
  st : Record
  now : Nat
  actions : List Action := []
  hoPending : Option Move := none
  /-- the layout is judged afresh from JSON on every pass -/
  maxInFlight : Nat := 0
  floorOk : Bool := true
  decreasing : Bool := true
  lastPhi : Option Phi := none

private def simCfg (d : Domains) : Config :=
  { d, stablePasses := 1, stableMs := 0, cooldownMs := 3000, noticeMs := 2000, moveTimeoutMs := 20000,
    haltBackoffMs := 50000, resolveBoundMs := 60000, maxMoves := 8 }

/-- one pass: the observation, the step, persist (through JSON when `restart`), act.
    `closed` / `paused`: the gates this pass; `neverSync`: a seated copy never
    becomes Active; `crashAfterPersist`: the record is kept but the action is not done -/
private def pass (c : Config) (s : Sim) (restart : Bool) (closed : Option String := none)
    (paused : Option String := none) (neverSync : Bool := false) (crashAfterPersist : Bool := false)
    (initial : List Pod) : Sim := Id.run do
  let rec0 := if restart then (Record.ofJson? s.st.toJson).getD {} else s.st
  -- a handover asked earlier completes now
  let (pods, ho) := match s.hoPending with
    | some mv => (apply s.pods mv, HO.done)
    | none => (s.pods, HO.none)
  let syncedKeys := (pods.filter fun x => x.role == .slave && x.active).map (·.key)
  let obs : Obs := { nowMs := s.now, pods := pods, closed := closed, paused := paused, handover := ho, synced := syncedKeys }
  let (r', act) := step c rec0 obs
  let mut pods' := pods
  let mut hoP : Option Move := none
  let mut acts := s.actions
  if !crashAfterPersist then
    match act with
    | .seat k p =>
      pods' := pods.map fun x => if x.key == k then { x with role := .slave, partition := p, active := false } else x
      acts := acts ++ [act]
    | .retire k _ =>
      pods' := pods.map fun x => if x.key == k then { x with role := .proxy, partition := 0, active := true } else x
      acts := acts ++ [act]
    | .handover p a b =>
      hoP := some { kind := .handover, partition := p, src := a, dst := b }
      acts := acts ++ [act]
    | .none => pure ()
  -- a copy that was seated a pass ago is Active now (its sync took one pass)
  let justSeated := match act with | .seat k _ => [k] | _ => []
  if !neverSync then
    pods' := pods'.map fun x => if x.isSeat && !x.active && !justSeated.contains x.key then { x with active := true } else x
  let inFlight := match r'.plan with
    | some pl => (pl.steps.filter fun st => st.state == .started || st.state == .seated).length
    | none => 0
  let parts := partitionsOf initial
  let floorOk := s.floorOk && parts.all fun p => activeCopies pods' p ≥ activeCopies initial p
  let phiNow := phi c.d pods'
  -- Φ never rises between two settled layouts; while a copy is being seated a node may be
  -- shared for a moment (the extra copy of a handover goes to a spare on a node of the partition)
  let dec := s.decreasing && (inFlight > 0 || match s.lastPhi with | some l => !lexLt l phiNow | none => true)
  let inFlightMax := Nat.max s.maxInFlight inFlight
  return { s with
    pods := pods'
    st := r'
    now := s.now + 1000
    actions := acts
    hoPending := hoP
    maxInFlight := inFlightMax
    floorOk := floorOk
    decreasing := dec
    lastPhi := if inFlight > 0 then s.lastPhi else some phiNow }

private def runPasses (c : Config) (initial : List Pod) (n : Nat) (restart : Bool)
    (every : Nat → Sim → Sim := fun _ s => s) : Sim := Id.run do
  let mut s : Sim := { pods := initial, st := {}, now := 1000 }
  for i in [0:n] do
    s := pass c (every i s) restart (initial := initial)
  return s

private def nodes3 : List String := ["A", "B", "C"]
private def zone3 (n : String) : Option String := some (if n == "C" then "z2" else "z1")
private def noZone (_ : String) : Option String := none

private def pod (key : String) (node : String) (r : Role) (p : Nat) (active : Bool := true) (zone : Option String := none) : Pod :=
  { key, node := some node, zone, role := r, partition := p, active }

/-- the E2E layout: two partitions x two copies all on node A, two spares on B and C -/
private def e2eLayout : List Pod :=
  [pod "m0" "A" .master 0, pod "s0" "A" .slave 0, pod "m1" "A" .master 1, pod "s1" "A" .slave 1,
   pod "x" "B" .proxy 0, pod "y" "C" .proxy 0]

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── Φ ──────────────────────────────────────────────────────────────────
  r := r ++ [("Φ: all copies of two partitions on one node is (C, M) = (2, 1) for a hostname-only declaration",
              phi hardHost e2eLayout == [2, 1])]
  r := r ++ [("Φ: every domain off has no component", phi { hostname := .off, zone := .off } e2eLayout == [])]
  r := r ++ [("Φ: a hard zone above a soft hostname comes first in the rank",
              phi softHardZone e2eLayout == [0, 2, 1])]
  r := r ++ [("Φ: an unknown node is neutral (no clash counted)",
              phi hardHost [pod "a" "A" .master 0, { key := "b", node := none, role := .slave, partition := 0 }] == [0, 0])]
  r := r ++ [("Φ: a single observed zone is no zone shortfall",
              phi softSoft [pod "a" "A" .master 0 (zone := some "z"), pod "b" "B" .slave 0 (zone := some "z")] == [0, 0, 0])]
  r := r ++ [("lexLt: lexicographic and strict", lexLt [0, 5] [1, 0] && !lexLt [1, 0] [1, 0] && !lexLt [1, 0] [0, 9])]
  -- ── the planner, every layout of 3 nodes x 2 pods, 2 partitions ───────────
  let configs : List (String × Domains × (String → Option String)) :=
    [("hostname soft + zone soft, zones z1 z1 z2", softSoft, zone3), ("hostname hard only", hardHost, noZone),
     ("zone hard only, zones z1 z1 z2", hardZone, zone3), ("hostname soft + zone hard", softHardZone, zone3)]
  let layouts := (allStates 2 6).filter (valid 2)
  for (name, d, zf) in configs do
    let mut decOk := true
    let mut repOk := true
    let mut keptOk := true
    let mut fixOk := true
    let mut stepsOk := true
    let mut detOk := true
    let mut moved := 0
    for sts in layouts do
      let pods := mkPods nodes3 zf 2 sts
      let run := runPlanner (cfgOf d) pods
      if !strictlyDecreasing run.chain then decOk := false
      if run.repeated then repOk := false
      if !run.copiesKept then keptOk := false
      if !run.fixpoint then fixOk := false
      if run.steps > 20 then stepsOk := false
      if run.steps > 0 then moved := moved + 1
      -- the plan is a function of the layout, not of the order of the pods
      let p1 := plan (cfgOf d) pods
      if plan (cfgOf d) pods.reverse != p1 || plan (cfgOf d) (pods.drop 2 ++ pods.take 2) != p1 then detOk := false
    r := r ++ [(s!"planner [{name}]: Φ strictly decreases at every move of all {layouts.length} layouts ({moved} need moves)", decOk)]
    r := r ++ [(s!"planner [{name}]: no layout state repeats within a run (no cycle)", repOk)]
    r := r ++ [(s!"planner [{name}]: every partition keeps its copies before, during and after every move", keptOk)]
    r := r ++ [(s!"planner [{name}]: every run ends at a fixpoint (no improving move) within a bound", fixOk && stepsOk)]
    r := r ++ [(s!"planner [{name}]: the plan does not depend on the order of the pods", detOk)]
  -- ── larger seeded layouts: 4 nodes x 2 pods, 3 partitions ───────────────
  let mut bigDec := true
  let mut bigRep := true
  let mut bigKept := true
  let mut bigFix := true
  for i in [0:300] do
    let mut sts : List (Role × Nat) := []
    let mut seed := lcg (i * 7919 + 13)
    for _ in [0:8] do
      seed := lcg seed
      sts := sts ++ [(stateChoices 3).getD (pick seed 7) (.proxy, 0)]
    if valid 3 sts then
      let pods := mkPods ["A", "B", "C", "D"] (fun n => some (if n == "A" || n == "B" then "z1" else "z2")) 2 sts
      let run := runPlanner (cfgOf softSoft) pods
      if !strictlyDecreasing run.chain then bigDec := false
      if run.repeated then bigRep := false
      if !run.copiesKept then bigKept := false
      if !run.fixpoint then bigFix := false
  r := r ++ [("planner: 4 nodes x 2 pods, 3 partitions, 2 zones, 300 seeded layouts: strictly decreasing, no repeat, copies kept, fixpoint",
              bigDec && bigRep && bigKept && bigFix)]
  -- ── reaching the target, local optimum ──────────────────────────────────
  let e2e := runPlanner (cfgOf hardHost) e2eLayout
  r := r ++ [("the E2E layout (2 partitions x 2 copies on A, spares on B and C) converges to Φ = (0, 0) in 3 moves",
              e2e.final.length == 6 && phi hardHost e2e.final == [0, 0] && e2e.steps == 3)]
  let noSpare := runPlanner (cfgOf hardHost)
    [pod "m0" "A" .master 0, pod "s0" "A" .slave 0, pod "z" "A" .proxy 0]
  r := r ++ [("a clash with no spare proxy elsewhere is a local optimum: no move, Φ unchanged",
              noSpare.steps == 0 && phi hardHost noSpare.final == [1, 0])]
  let partly := (plan (cfgOf hardHost) e2eLayout)
  r := r ++ [("plan: the three moves are two seats then the handover (copy phase before the master phase)",
              partly.1.map (·.kind) == [.seat, .seat, .handover] && !partly.2)]
  let cut := plan { (cfgOf hardHost) with maxMoves := 2 } e2eLayout
  r := r ++ [("bound: a plan is cut at maxMoves and says it was cut", cut.1.length == 2 && cut.2)]
  r := r ++ [("a lateral move is never planned: a layout at its optimum has no move",
              (plan (cfgOf hardHost) e2e.final).1.isEmpty)]
  r := r ++ [("no move while any copy is not Active (a Prepare slave anywhere)",
              (plan (cfgOf hardHost) (e2eLayout.map fun x => if x.key == "s1" then { x with active := false } else x)).1.isEmpty)]
  r := r ++ [("no move for a partition with fewer than minCopies Active copies",
              (plan { (cfgOf hardHost) with minCopies := 3 } e2eLayout).1.isEmpty)]
  r := r ++ [("a spare whose node is unknown is never a target",
              (plan (cfgOf hardHost) (e2eLayout.map fun x => if x.role == .proxy then { x with node := none } else x)).1.isEmpty)]
  r := r ++ [("a spare that is not Active is never a target",
              (plan (cfgOf hardHost) (e2eLayout.map fun x => if x.role == .proxy then { x with active := false } else x)).1.isEmpty)]
  -- ── the executor ────────────────────────────────────────────────────────
  let c := simCfg hardHost
  let sim := runPasses c e2eLayout 80 false
  r := r ++ [("executor: converges to Φ = (0, 0) with the moves done one at a time",
              phi hardHost sim.pods == [0, 0] && decide (sim.maxInFlight ≤ 1) && sim.st.stepsDone == 3)]
  r := r ++ [("executor: Φ never rises and no partition is below its Active copies at any pass", sim.decreasing && sim.floorOk)]
  r := r ++ [("executor: 3 seats (two moves and the handover's extra copy), 2 retires, 1 handover were issued",
              (sim.actions.filter fun a => match a with | .seat .. => true | _ => false).length == 3
              && (sim.actions.filter fun a => match a with | .retire .. => true | _ => false).length == 2
              && (sim.actions.filter fun a => match a with | .handover .. => true | _ => false).length == 1)]
  r := r ++ [("executor: no first move before the notice period", match runPasses c e2eLayout 1 false with
              | s => s.actions.isEmpty && s.st.state == "Planned")]
  -- quiet after convergence: no new plan, no action, for a long time
  let quiet := (List.range 600).foldl (init := sim) fun s _ => pass c s false (initial := e2eLayout)
  r := r ++ [("no oscillation: 600 passes after convergence issue no action and make no plan",
              quiet.actions.length == sim.actions.length && quiet.st.plansTotal == sim.st.plansTotal
              && quiet.st.state == "Idle")]
  -- restart: the record goes through JSON and a fresh executor on every pass
  let simR := runPasses c e2eLayout 80 true
  r := r ++ [("restart: persisting and reloading the record every pass gives the same moves and the same end",
              simR.actions == sim.actions && simR.pods == sim.pods && simR.st.stepsDone == 3)]
  -- crash between persist and act: the action is asked again, never twice
  let mut crashOk := true
  for k in [0:12] do
    let mut s : Sim := { pods := e2eLayout, st := {}, now := 1000 }
    for i in [0:100] do
      let crash := (i + k) % 9 == 0 && true
      s := pass c s true (crashAfterPersist := crash) (initial := e2eLayout)
    if phi hardHost s.pods != [0, 0] || !s.floorOk || s.maxInFlight > 1 then crashOk := false
  r := r ++ [("restart: a crash after persisting and before acting never loses or doubles a move (12 phases)", crashOk)]
  -- resume at every cursor / state: abandon only when the layout matches none of before / in flight / after
  let mid := runPasses c e2eLayout 14 false
  let resumed := (List.range 80).foldl (init := ({ mid with st := (Record.ofJson? mid.st.toJson).getD {} } : Sim))
    fun s _ => pass c s true (initial := e2eLayout)
  r := r ++ [("restart mid-plan: a fresh executor resumes from the record and finishes", phi hardHost resumed.pods == [0, 0])]
  let planned := runPasses c e2eLayout 1 false
  let target := (planned.st.plan.bind fun pl => pl.steps.head?.map (·.move.dst)).getD ""
  let foreignPods := planned.pods.map fun (x : Pod) =>
    if x.key == target then { x with role := .slave, partition := 1 } else x
  let foreign : Sim := { planned with pods := foreignPods, st := (Record.ofJson? planned.st.toJson).getD {} }
  let afterForeign := pass { c with noticeMs := 0 } foreign true (initial := e2eLayout)
  r := r ++ [("restart: a layout that is none of before / in flight / after discards the plan (once), never repairs it",
              target != "" && afterForeign.st.discardsTotal == 1 && afterForeign.st.plan.isNone && afterForeign.actions.isEmpty)]
  r := r ++ [("record: a plan that cannot be read refuses the whole record",
              (Record.ofJson? (Lean.Json.mkObj [("plan", Lean.Json.str "x")])).isNone)]
  -- bounds and halting
  let stuck := (List.range 60).foldl (init := ({ pods := e2eLayout, st := {}, now := 1000 } : Sim))
    fun s _ => pass c s false (neverSync := true) (initial := e2eLayout)
  r := r ++ [("halt: a copy that never syncs halts the rebalance with the reason (MoveTimeout) and Unresolved=Halted",
              stuck.st.halted.isSome && (stuck.st.unresolved.map (·.1)) == some "Halted"
              && (stuck.st.state == "Unresolved")
              && (stuck.actions.filter fun a => match a with | .retire .. => true | _ => false).isEmpty)]
  let stuckActs := stuck.actions.length
  let stuck2 := (List.range 10).foldl (init := stuck) fun s _ => pass c s false (neverSync := true) (initial := e2eLayout)
  r := r ++ [("halt: nothing more is done during the backoff", stuck2.actions.length == stuckActs && stuck2.st.halted.isSome)]
  let stuck3 := (List.range 40).foldl (init := stuck2) fun s _ => pass c s false (neverSync := true) (initial := e2eLayout)
  r := r ++ [("halt: after the backoff the halt ends and the plan is dropped (the layout is judged afresh)",
              stuck3.st.halted.isNone && stuck3.st.plan.isNone && stuck3.st.discards.isEmpty)]
  -- bound exceeded: a layout nobody can fix, the clock runs while allowed
  let noSp := [pod "m0" "A" .master 0, pod "s0" "A" .slave 0]
  let cb := { simCfg hardHost with resolveBoundMs := 10000 }
  let lo := (List.range 8).foldl (init := ({ pods := noSp, st := {}, now := 1000 } : Sim)) fun s _ => pass cb s false (initial := noSp)
  r := r ++ [("unresolved: no move possible is LocalOptimum", (lo.st.unresolved.map (·.1)) == some "LocalOptimum")]
  let bx := (List.range 30).foldl (init := ({ pods := noSp, st := {}, now := 1000 } : Sim)) fun s _ => pass cb s false (initial := noSp)
  r := r ++ [("unresolved: open longer than the bound is BoundExceeded", (bx.st.unresolved.map (·.1)) == some "BoundExceeded")]
  let held := (List.range 30).foldl (init := ({ pods := noSp, st := {}, now := 1000 } : Sim))
    fun s _ => pass cb s false (closed := some "a node is cordoned") (initial := noSp)
  r := r ++ [("unresolved: the bound's clock does not run while a condition of 8.7 holds (no plan, no reason, clock 0)",
              held.st.clockMs == 0 && held.st.unresolved.isNone && held.st.state == "Waiting")]
  let healed := pass cb { bx with pods := [pod "m0" "A" .master 0, pod "s0" "B" .slave 0] } false (initial := noSp)
  r := r ++ [("unresolved: cleared (and the clock reset) as soon as the layout satisfies the declaration",
              healed.st.unresolved.isNone && healed.st.clockMs == 0)]
  -- discards halt: the plan is invalidated by a foreign change after each of its first passes
  let mut dsc : Sim := { pods := e2eLayout, st := {}, now := 1000 }
  for i in [0:40] do
    let xState : Pod → Pod := fun x =>
      if x.key == "x" then (if i % 3 == 1 then { x with role := .slave, partition := 1 } else { x with role := .proxy, partition := 0 }) else x
    dsc := { dsc with pods := dsc.pods.map xState }
    dsc := pass c dsc false (initial := e2eLayout)
  r := r ++ [("halt: more than maxDiscards (3) discards within an hour halt the rebalance, with the reason and Unresolved=Halted",
              dsc.st.discardsTotal == 4 && dsc.st.halted.isSome && (dsc.st.unresolved.map (·.1)) == some "Halted")]
  -- gates
  let gated := (List.range 40).foldl (init := ({ pods := e2eLayout, st := {}, now := 1000 } : Sim))
    fun s _ => pass c s false (closed := some "a node move is running") (initial := e2eLayout)
  r := r ++ [("gates: while a condition of 8.7 holds no step starts", gated.actions.isEmpty)]
  let paused := (List.range 40).foldl (init := ({ pods := e2eLayout, st := {}, now := 1000 } : Sim))
    fun s _ => pass c s false (paused := some "maintenance") (initial := e2eLayout)
  r := r ++ [("pause: the plan is shown (Paused) and no step starts", paused.actions.isEmpty
              && paused.st.plan.isSome && paused.st.state == "Paused")]
  let resumedP := (List.range 60).foldl (init := paused) fun s _ => pass c s true (initial := e2eLayout)
  r := r ++ [("pause: removing the switch resumes the recorded plan", phi hardHost resumedP.pods == [0, 0])]
  -- a running step finishes under a pause
  let startedAt := (List.range 40).find? fun n =>
    match (runPasses c e2eLayout (n + 1) false).st.plan with
    | some pl => pl.steps.any (·.state == .started)
    | none => false
  let midRun := runPasses c e2eLayout ((startedAt.getD 0) + 1) false
  let pausedMid := (List.range 10).foldl (init := midRun) fun s _ => pass c s false (paused := some "m") (initial := e2eLayout)
  let newActs := pausedMid.actions.drop midRun.actions.length
  r := r ++ [("pause: a step that already started is carried through (its copy is mid-rebuild), and no other step starts",
              startedAt.isSome && (newActs.filter fun a => match a with | .retire .. => true | _ => false).length == 1
              && (newActs.filter fun a => match a with | .seat .. => true | .handover .. => true | _ => false).isEmpty)]
  -- unstable input: no plan
  let unstable := (List.range 20).foldl (init := ({ pods := e2eLayout, st := {}, now := 1000 } : Sim)) fun s _ =>
    let rec0 := s.st
    let (r', a) := step c rec0 { nowMs := s.now, pods := s.pods, stable := false }
    { s with st := r', now := s.now + 1000, actions := s.actions ++ (if a == .none then [] else [a]) }
  r := r ++ [("hysteresis: an input that is never stable makes no plan and no move", unstable.actions.isEmpty && unstable.st.plan.isNone)]
  let fl := ({} : Stability)
  let flap := (List.range 20).foldl (init := fl) fun s i => s.update (if i % 2 == 0 then "a" else "b") (i * 1000)
  r := r ++ [("hysteresis: a flapping digest never becomes stable", !(flap.stable { stablePasses := 3, stableMs := 0 } 100000))]
  let settle := (List.range 5).foldl (init := fl) fun s i => s.update "a" (i * 1000)
  r := r ++ [("hysteresis: stable after stablePasses identical passes and stableMs",
              settle.stable { stablePasses := 5, stableMs := 4000 } 10000 && !settle.stable { stablePasses := 6, stableMs := 4000 } 10000
              && !settle.stable { stablePasses := 5, stableMs := 20000 } 10000)]
  -- the undo check: a move that returns to a layout left earlier is refused
  let after1 := apply e2eLayout (plan (cfgOf hardHost) e2eLayout).1.head!
  let undo := step { (cfgOf hardHost) with stablePasses := 1, stableMs := 0 }
    { ({} : Record) with history := [digestId after1] } { nowMs := 5000, pods := e2eLayout }
  r := r ++ [("undo: a plan whose first move leads back to a layout left earlier is refused (LocalOptimum), not planned",
              undo.1.plan.isNone && (undo.1.unresolved.map (·.1)) == some "LocalOptimum")]
  let after2 := apply after1 (plan (cfgOf hardHost) after1).1.head!
  let undo2 := step { (cfgOf hardHost) with stablePasses := 1, stableMs := 0 }
    { ({} : Record) with history := [digestId after2] } { nowMs := 5000, pods := e2eLayout }
  r := r ++ [("undo: a plan is cut before the first move that would lead back, and what remains is one consistent plan",
              (match undo2.1.plan with
               | some pl => pl.steps.length == 1 && pl.steps.all (fun s => !(digestId (apply after1 s.move) == digestId after2))
               | none => false))]
  -- all arrival orders of the E2E layout give one plan
  let basePlan := plan (cfgOf hardHost) e2eLayout
  let orders := (perms e2eLayout)
  r := r ++ [("planner: all 720 orders of the pods give the same plan", orders.all fun o => plan (cfgOf hardHost) o == basePlan)]
  -- the old copy is retired only while the partition keeps its Active copies without it
  let thr : List Pod :=
    [pod "m" "A" .master 0, pod "s1" "A" .slave 0, pod "s2" "B" .slave 0 (active := false), pod "n" "C" .slave 0]
  let thrMove : Move := { kind := .seat, partition := 0, src := "s1", dst := "n" }
  let thrStep : Step := { move := thrMove, state := .started, startedMs := 1000 }
  let thrPlan : Plan := {
    id := "plan-1"
    digest := ""
    phiBefore := [1, 0]
    phiTarget := [0, 0]
    steps := [thrStep]
    createdMs := 0
    noticeUntilMs := 0 }
  let thrC := { simCfg hardHost with minCopies := 3 }
  let thr1 := step thrC { ({} : Record) with plan := some thrPlan } { nowMs := 2000, pods := thr, synced := ["n"] }
  r := r ++ [("retire: with a third copy not Active the old copy is NOT retired (Active copies without it would be below minCopies), the step waits",
              thr1.2 == .none && (thr1.1.plan.bind fun pl => pl.steps.head?.map (·.state)) == some .seated)]
  let thr2 := step thrC thr1.1 { nowMs := 3000, pods := thr, synced := ["n"] }
  r := r ++ [("retire: still not while the copy is not Active; no timeout yet",
              thr2.2 == .none && thr2.1.halted.isNone)]
  let thr3 := step thrC thr2.1 { nowMs := 4000, pods := thr.map (fun x => if x.key == "s2" then { x with active := true } else x), synced := ["n"] }
  r := r ++ [("retire: once the third copy is Active the old copy is retired", thr3.2 == .retire "s1" 0)]
  -- CI 48996935957 (node-ops-placement-rebalance): both masters on one node, the copies already
  -- spread (Φ = [0, 1]); the plan is the one handover. It is aborted (the old master stays), the
  -- plan is discarded, and the record then stays Waiting for as long as a gate is closed. The
  -- gate that held it was the aborted-but-retryable ledger entry nobody retried
  -- (Handover.orphanedRetry closes it): once the gate is open the rebalance plans afresh.
  let hoLayout := [pod "m0" "A" .master 0, pod "s0" "B" .slave 0, pod "m1" "A" .master 1, pod "s1" "C" .slave 1,
                   pod "x" "A" .proxy 0, pod "y" "A" .proxy 0]
  let hc := simCfg hardHost
  let mut rc : Record := {}
  let mut nowH := 1000
  let mut actH : Action := .none
  for _ in List.range 20 do
    if actH == .none then
      let (r', a) := step hc rc { nowMs := nowH, pods := hoLayout }
      rc := r'
      actH := a
      nowH := nowH + 1000
  -- the master move first seats a spare as one more slave (the old master becomes a proxy)
  let extraKey := match actH with | .seat k _ => k | _ => ""
  r := r ++ [("handover abort: Φ is [0, 1] and the plan's move seats a spare first (the handover leaves the old master a proxy)",
              phi hardHost hoLayout == [0, 1] && (match actH with | .seat .. => true | _ => false) && extraKey != "")]
  let hoSeated := hoLayout.map fun x => if x.key == extraKey then { x with role := .slave, partition := 0 } else x
  let (rcAsk, actAsk) := step hc rc { nowMs := nowH, pods := hoSeated, synced := [extraKey] }
  r := r ++ [("handover abort: once the extra copy is Active and synced the ordered handover is asked",
              (match actAsk with | .handover .. => true | _ => false) && rcAsk.stepsDone == 0)]
  nowH := nowH + 1000
  let (rcAb, actAb) := step hc rcAsk { nowMs := nowH, pods := hoSeated, handover := .aborted }
  r := r ++ [("handover abort: an aborted handover discards the plan and asks nothing",
              actAb == .none && rcAb.plan.isNone && rcAb.discardsTotal == 1)]
  let mut rcW := rcAb
  let mut waitOk := true
  for _ in List.range 30 do
    nowH := nowH + 1000
    let (r', a) := step hc rcW { nowMs := nowH, pods := hoSeated, closed := some "a handover, a replica repair or a held pod is in progress" }
    rcW := r'
    if a != .none || r'.state != "Waiting" || r'.plan.isSome then waitOk := false
  r := r ++ [("handover abort: while the gate stays closed the record stays Waiting, no plan, no move (the observed end state)",
              waitOk)]
  let mut rcF := rcW
  let mut againAct := false
  for _ in List.range 30 do
    nowH := nowH + 1000
    let (r', a) := step hc rcF { nowMs := nowH, pods := hoSeated }
    rcF := r'
    if a != .none then againAct := true
  r := r ++ [("handover abort: once the gate is open the rebalance plans again and acts again",
              againAct)]
  -- CI 49005486721 (node-ops-placement-rebalance, test 16): the move "hand the master over from
  -- m0 to its slave" was asked on a partition with exactly its two copies. The ordered handover
  -- leaves the old master a PROXY, so the partition went to ONE seat (located seats 1 < 2 for
  -- 33 s, until a replica repair rebuilt a slave). After the two seat moves of the E2E plan the
  -- layout was:
  let afterSeats := [pod "m0" "A" .master 0, pod "n4" "B" .slave 0, pod "m1" "A" .master 1, pod "n5" "C" .slave 1,
                     pod "o2" "A" .proxy 0, pod "o3" "A" .proxy 0]
  let hoStep : Step := { move := { kind := .handover, partition := 0, src := "m0", dst := "n4", extra := "o3" }, state := .pending }
  let hoPlan : Plan := { id := "plan-1", digest := "", phiBefore := [0, 1], phiTarget := [0, 0], steps := [hoStep],
                         createdMs := 0, noticeUntilMs := 0 }
  let hoMove := hoStep.move
  -- the model of a handover is the real one: the successor is master, the old master a proxy
  r := r ++ [("handover: the old master is a proxy after it (the layout model says so), so a handover alone costs a copy",
              seatCount (apply afterSeats { hoMove with extra := "" }) 0 == 1
              && seatCount (apply afterSeats hoMove) 0 == 2)]
  -- the plan of an older release (no extra copy) is not carried out: no handover is asked
  let oldPlan : Plan := { hoPlan with steps := [{ hoStep with move := { hoMove with extra := "" } }] }
  let (rcOld, actOld) := step hc { ({} : Record) with plan := some oldPlan } { nowMs := 5000, pods := afterSeats }
  r := r ++ [("handover: a plan whose handover has no spare to seat first is discarded and asks nothing",
              actOld == .none && rcOld.plan.isNone && rcOld.discardsTotal == 1)]
  -- the first action of the step is the seat of the extra copy, never the handover
  let (rcS, actS) := step hc { ({} : Record) with plan := some hoPlan } { nowMs := 5000, pods := afterSeats }
  r := r ++ [("handover: the step starts by seating the extra copy (3 copies), not by the handover", actS == .seat "o3" 0)]
  -- while the extra copy is not Active and synced: nothing more is asked
  let seatedNotActive := afterSeats.map fun x => if x.key == "o3" then { x with role := .slave, partition := 0, active := false } else x
  let (_, actW1) := step hc rcS { nowMs := 6000, pods := seatedNotActive }
  let seatedActive := afterSeats.map fun x => if x.key == "o3" then { x with role := .slave, partition := 0 } else x
  let (_, actW2) := step hc rcS { nowMs := 6000, pods := seatedActive }
  r := r ++ [("handover: no handover while the extra copy is in Prepare, or Active but not yet verified in sync",
              actW1 == .none && actW2 == .none)]
  let (rcH, actH1) := step hc rcS { nowMs := 6000, pods := seatedActive, synced := ["o3"] }
  r := r ++ [("handover: the handover is asked when the extra copy is Active and synced (3 Active copies)",
              actH1 == .handover 0 "m0" "n4" && (rcH.plan.bind fun pl => pl.steps.head?.map (·.state)) == some .seated)]
  -- the gate holds again at the next pass if the request was lost: the extra copy must still be there
  let (_, actLost) := step hc rcH { nowMs := 7000, pods := afterSeats }
  r := r ++ [("handover: a lost request is asked again only while the extra copy is an Active slave",
              actLost == .none)]
  let (_, actAgain) := step hc rcH { nowMs := 7000, pods := seatedActive }
  r := r ++ [("handover: a lost request is asked again while it is (the restarted operator resumes in the seated phase)",
              actAgain == .handover 0 "m0" "n4")]
  -- the operator restarted after the seat: the record (through JSON) resumes, the seat is not asked twice
  let (rcR, actR) := step hc ((Record.ofJson? rcS.toJson).getD {}) { nowMs := 6000, pods := seatedNotActive }
  r := r ++ [("handover: a restart while the extra copy syncs resumes the same step and does not seat again",
              actR == .none && rcR.plan.isSome && rcR.discardsTotal == 0)]
  -- the whole E2E sequence with a handover that really demotes the old master: no pass below the copies
  let real := runPasses hc e2eLayout 80 true
  r := r ++ [("handover: the E2E sequence with the real handover keeps every partition at 2 Active copies at every pass",
              real.floorOk && phi hardHost real.pods == [0, 0] && real.st.stepsDone == 3)]
  -- JSON round trip of a plan
  let (rec1, _) := step (simCfg hardHost) {} { nowMs := 1000, pods := e2eLayout }
  r := r ++ [("record: JSON round trip keeps the plan, its steps and the counters",
              (Record.ofJson? rec1.toJson) == some rec1 && rec1.plan.isSome)]
  return r

end FlareOperator.UnitTestsRebalance

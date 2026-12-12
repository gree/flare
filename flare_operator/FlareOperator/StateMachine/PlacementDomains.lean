/-
  StateMachine/PlacementDomains.lean — what the declared failure domains say
  about the layout (design copy placement 2.1, 5, 8.8): the per-partition
  series, the conditions PlacementRedundant / PlacementDomainsKnown, the
  `unresolved` rule and the compatibility of a CR without the declaration.
  Pure and read-only: nothing here changes a pod, a claim or a role.

  Only DECLARED domains (mode != off) have series, conditions or alerts. A seat
  whose value in a domain is unknown (a Pending pod, a node without the label)
  is not counted in `seats` / `distinct_domains` but is counted in
  `unknown_seats`, so a consumer can never take "the known seats are colocated"
  for "all copies are colocated" (D6).

  `unresolved` is a raw violation that the automatic rebalance (Rebalance.lean)
  does not resolve: `NoValidPlacement` when no layout of the observed nodes
  avoids it, else the rebalance's own reason: LocalOptimum (no move that
  strictly lowers the potential exists), Halted (a plan was discarded too often
  or a move timed out) or BoundExceeded (the violation outlived
  resolveBoundSeconds). While a plan is noticed, running or waiting inside its
  bound there is no reason, and a fixable violation under it is not emitted.
-/
import FlareOperator.K8s.FlareCluster
import FlareOperator.StateMachine.Placement
import FlareOperator.StateMachine.Rebalance

namespace FlareOperator.PlacementDomains

open FlareOperator.K8s
open FlareOperator.Placement

/-- a declared domain as the series name it: `node` (hostname) or `zone` -/
structure Domain where
  name : String
  key : String
  mode : DomainMode
  deriving Repr, BEq

/-- the declared domains that are not `off`, hostname first -/
def declared (p : PlacementSpec) : List Domain :=
  (if p.hostname != .off then [{ name := "node", key := hostnameKey, mode := p.hostname }] else [])
  ++ (if p.zone != .off then [{ name := "zone", key := zoneKey, mode := p.zone }] else [])

/-- the effective list as status.placementDomains shows it (the `off` ones too) -/
def effective (p : PlacementSpec) : List (String × String) :=
  [(hostnameKey, p.hostname.toString), (zoneKey, p.zone.toString)]

def specMessage (p : PlacementSpec) : String :=
  let list := String.intercalate ", " ((effective p).map fun (k, m) => s!"{k}={m}")
  if p.declared then s!"declared: {list}"
  else s!"defaulted (spec.placement.failureDomains is absent; upgrade the chart to declare it): {list}"

/-- one partition in one domain -/
structure Series where
  partition : Nat
  domain : String
  /-- located seats (value known) -/
  seats : Nat
  /-- seats whose value is unknown -/
  unknown : Nat
  /-- distinct known values among the located seats -/
  distinct : Nat
  deriving Repr, BEq

/-- Per-partition series of one domain. `values`: pod key → value of the domain
    (no entry = unknown). Emitted for every partition with at least one seat of
    any kind (Master / Slave, not Down); `distinct` is meaningful only when
    `seats >= 1` (the exporter leaves the series out otherwise). -/
def series (state : FlareClusterState) (values : List (String × String)) (domain : String)
    (numPartitions : Nat) : List Series :=
  (List.range numPartitions).filterMap fun p =>
    let seatKeys := state.nodeMap.filter fun (_, n) => isSeat n && n.partition == Int.ofNat p
    if seatKeys.isEmpty then none
    else
      let known := seatKeys.filterMap fun (k, _) => values.lookup k
      some { partition := p, domain, seats := known.length, unknown := seatKeys.length - known.length,
             distinct := known.eraseDups.length }

/-- how many distinct values of the domain the cluster's pods are on (`nd`, 2.1.5) -/
def observedValues (values : List (String × String)) : Nat :=
  (values.map (·.2)).eraseDups.length

/-- the raw violation of the design (section 5): at least 2 located seats, no
    unknown seat, fewer distinct values than the declaration wants. For the node
    domain every repeat counts; for a zone only when the cluster has more than
    one zone (`nd`, 2.1.5: a single observed zone is satisfied by definition). -/
def Series.shortfall (s : Series) (nd : Nat) : Nat :=
  if s.domain == "zone" then (Nat.min s.seats nd) - Nat.min s.distinct (Nat.min s.seats nd)
  else s.seats - Nat.min s.seats s.distinct

/-- every located seat on ONE value with at least 2 seats and none unlocated: the
    configuration in which that value's loss takes the whole partition (D4) -/
def Series.allOnOne (s : Series) : Bool := s.seats ≥ 2 && s.unknown == 0 && s.distinct == 1

/-- an `unresolved` sample: partition, domain, mode, reason -/
structure Unresolved where
  partition : Nat
  domain : String
  mode : String
  reason : String
  deriving Repr, BEq

/-- Which raw violations are emitted as `unresolved` (design 5, rev 5):
    never for a partition with an unknown seat (D6); `hard`: every violation;
    `soft`: only when it is avoidable, except the hostname domain's
    all-copies-on-one-node configuration, which is emitted whatever the mode and
    even when no layout avoids it (D4). `avoidable p`: some assignment of the
    observed nodes avoids p's violation (`Placement.evaluate`; for a zone, more
    than one zone exists). The reason is `NoValidPlacement` when it is not
    avoidable, else `rebal` (the rebalance's reason; `none` = a plan is under
    way and the violation is not emitted). -/
def unresolved (d : Domain) (ss : List Series) (nd : Nat) (avoidable : Nat → Bool)
    (rebal : Option String := some "LocalOptimum") : List Unresolved :=
  ss.filterMap fun s =>
    if s.unknown > 0 || s.shortfall nd == 0 then none
    else
      let avoid := avoidable s.partition
      let emit :=
        match d.mode with
        | .hard => true
        | .soft => avoid || (d.name == "node" && s.allOnOne)
        | .off => false
      -- a violation that a plan can fix is not unresolved until the plan gives up
      let reason := if avoid then rebal else some "NoValidPlacement"
      match reason with
      | some why =>
        if emit then
          some { partition := s.partition, domain := d.name, mode := d.mode.toString, reason := why }
        else none
      | none => none

/-! ## Conditions -/

/-- `PlacementRedundant`: status, reason, message — for the node domain -/
def redundantCondition (ss : List Series) : String × String × String :=
  let lose := ss.filter (·.allOnOne)
  let degrade := ss.filter fun s => s.unknown == 0 && s.seats ≥ 3 && s.distinct ≥ 2 && s.distinct < s.seats
  let unk := ss.filter fun s => s.unknown > 0 && s.seats + s.unknown ≥ 2
  let names := fun (l : List Series) => String.intercalate ", " (l.map fun s => toString s.partition)
  if !lose.isEmpty then
    ("False", "NodeLossWouldLoseData",
      s!"every copy of partition(s) {names lose} is on one node: that node's loss loses the partition")
  else if !degrade.isEmpty then
    ("False", "NodeLossWouldDegrade",
      s!"partition(s) {names degrade} have two or more copies on one node: that node's loss takes more than one copy")
  else if !unk.isEmpty then
    ("Unknown", "SeatsUnlocated",
      "partition(s) " ++ String.intercalate ", " (unk.map fun s => s!"{s.partition} ({s.seats} of {s.seats + s.unknown} seats located)")
        ++ ": a seat's node is not known yet, so the redundancy cannot be judged")
  else ("True", "Redundant", "a node loss leaves a copy of every partition, on a different node for every copy")

/-- `PlacementDomainsKnown`: `missing` = (domain key, number of scheduled pods
    whose node lacks that label, up to 10 node names) for the declared domains -/
def knownCondition (missing : List (String × Nat × List String)) : String × String × String :=
  let bad := missing.filter (·.2.1 > 0)
  if bad.isEmpty then ("True", "AllLabelled", "every pod's node has the declared domain label(s)")
  else
    ("False", "LabelMissing",
      String.intercalate "; " (bad.map fun (k, n, nodes) =>
        s!"{n} pod(s) are on nodes without the label {k} ({String.intercalate ", " nodes})"))

/-- the pods whose node is known (scheduled) but has no value for the domain -/
def unknownPods (scheduled : List (String × String)) (values : List (String × String)) : List (String × String) :=
  scheduled.filter fun (k, _) => (values.lookup k).isNone

/-! ## Metrics (section 5)

One sample = (metric name without the prefix, labels beyond `cluster`, value).
The exporter prints them as `flare_operator_placement_<name>`; the operator
rebuilds the whole list every pass, so a partition that is gone leaves no series
that could keep an alert alive. -/

abbrev Sample := String × String × Float

private def lbl (p : Nat) (d : String) : String := s!"partition=\"{p}\",domain=\"{d}\""

/-- Samples of the declared domains. `values d`: pod key → value of domain `d`
    (named `node` / `zone`); `scheduled`: pod key → node of every pod that has one;
    `avoidable d p`: the violation of partition `p` in domain `d` can be avoided.
    - `partition_seats`: located seats (only for partitions with a located seat);
    - `partition_distinct_domains`: the same condition;
    - `partition_unknown_seats`: for every partition with a seat, also 0 (D6);
    - `multicopy_min_distinct_domains`: min over partitions with >= 2 located
      seats; ABSENT when there is none (a single-copy partition has r = 1 by
      definition and would pin the minimum at 1);
    - `unavoidable`: 1 when some partition has a violation no layout avoids;
    - `unresolved`: the rule of `unresolved` (reason: NoValidPlacement or the rebalance's);
    - `domain_unknown_pods`: scheduled pods whose node lacks the label. -/
def samples (doms : List Domain) (state : FlareClusterState) (numPartitions : Nat)
    (values : String → List (String × String)) (scheduled : List (String × String))
    (avoidable : String → Nat → Bool) (rebal : Option String := some "LocalOptimum") : List Sample :=
  doms.flatMap fun d =>
    let vs := values d.name
    let ss := series state vs d.name numPartitions
    let nd := observedValues vs
    let located := ss.filter (·.seats ≥ 1)
    let multi := (ss.filter fun s => s.seats ≥ 2).map (·.distinct)
    let unres := unresolved d ss nd (avoidable d.name) rebal
    located.flatMap (fun s => [
      ("partition_seats", lbl s.partition d.name, s.seats.toFloat),
      ("partition_distinct_domains", lbl s.partition d.name, s.distinct.toFloat)])
    ++ ss.map (fun s => ("partition_unknown_seats", lbl s.partition d.name, s.unknown.toFloat))
    ++ (match multi.min? with
        | some m => [("multicopy_min_distinct_domains", s!"domain=\"{d.name}\"", m.toFloat)]
        | none => [])
    ++ [("unavoidable", s!"domain=\"{d.name}\"",
         if ss.any (fun s => s.unknown == 0 && s.shortfall nd > 0 && !avoidable d.name s.partition) then 1.0 else 0.0)]
    ++ unres.map (fun u => ("unresolved",
         s!"partition=\"{u.partition}\",domain=\"{u.domain}\",mode=\"{u.mode}\",reason=\"{u.reason}\"", 1.0))
    ++ [("domain_unknown_pods", s!"domain=\"{d.name}\"", (unknownPods scheduled vs).length.toFloat)]

/-- The rebalance's own series (design 8.8): the state as a one-hot gauge, the
    plan's size, the steps done, the plans discarded (cumulative, from the
    persisted record so a restart does not reset them) and the potential. -/
def rebalanceSamples (r : Rebalance.Record) (phiNow : List Nat) : List Sample :=
  let states := ["Idle", "Planned", "Executing", "Waiting", "Paused", "Unresolved"]
  states.map (fun st => ("rebalance_state", s!"state=\"{st}\"", if r.state == st then 1.0 else 0.0))
  ++ [("rebalance_plan_steps", "", ((r.plan.map fun (pl : Rebalance.Plan) => pl.steps.length).getD 0).toFloat),
      ("rebalance_steps_done_total", "", r.stepsDone.toFloat),
      ("rebalance_plans_total", "", r.plansTotal.toFloat),
      ("rebalance_discards_total", "", r.discardsTotal.toFloat)]
  ++ (phiNow.zipIdx.map fun (v, i) => ("rebalance_phi", s!"level=\"{i}\"", v.toFloat))

/-! ## Template drift (2.1.2) -/

/-- The pod template's topologySpreadConstraints as (topologyKey,
    whenUnsatisfiable) against the declaration: one line per disagreement. The
    operator follows the declaration and never edits the template. -/
def templateMismatches (p : PlacementSpec) (constraints : List (String × String)) : List String :=
  [(hostnameKey, p.hostname), (zoneKey, p.zone)].filterMap fun (k, m) =>
    let got := constraints.lookup k
    match m, got with
    | .off, none => none
    | .off, some w => some s!"{k}: declared off but the pod template has a constraint ({w})"
    | .soft, some "ScheduleAnyway" => none
    | .hard, some "DoNotSchedule" => none
    | _, none => some s!"{k}: declared {m.toString} but the pod template has no constraint"
    | _, some w => some s!"{k}: declared {m.toString} but the pod template says {w}"

end FlareOperator.PlacementDomains

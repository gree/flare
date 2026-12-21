/-
  StateMachine/DuplicateMaster.lean — a node that claims to be the master of a
  partition whose master in the DISTRIBUTED node map is another node (spec 13,
  user decision 2026-10-31: inconsistency is not tolerated).

  Every node gets the same node map, so such a claim means the node runs on a
  map other than the one the operator committed (it missed the push, or it is
  ahead of it). The topology audit already re-sends the map to a node that is
  behind; when the claim still stands after flarei's detection time
  (monitor_threshold x monitor_interval, 15 s, the same wait as for an
  unreachable node, StateMachine/UnreachableNode) the node joins the unhealthy
  list and is treated as down (proxy). The map's master is left as it is.

  Only a node on a map version OTHER than the committed one (the audit's
  verdict behind or ahead) can conflict: on the current map its view is the
  operator's own (spec 13: "配った版と違う版で master を名乗るノード").

  Pure: Main reads the claim from the audit's `stats` reply and keeps the
  first-seen times. Nothing is decided while the operator reaches no node
  (UnreachableNode's guard): then the evidence itself is suspect.
-/
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.UnreachableNode

namespace FlareOperator.DuplicateMaster

open FlareOperator.K8s

/-- How long a conflicting claim must stand before the node is treated as
    down: flarei's monitor_threshold x monitor_interval (15 s). -/
def holdMs : Nat :=
  FlareOperator.UnreachableNode.monitorThreshold * FlareOperator.UnreachableNode.monitorIntervalSec * 1000

private def statValue (reply key : String) : Option String :=
  (reply.splitOn "\n").findSome? fun line =>
    match (line.trim.replace "\r" "").splitOn " " with
    | ["STAT", k, v] => if k == key then some v else none
    | _ => none

/-- The (role, partition) a node reports about itself (`own_role`,
    `own_partition` in its `stats`); none when either is missing. -/
def ownClaim (reply : String) : Option (String × Int) := do
  let role ← statValue reply "own_role"
  let part ← (statValue reply "own_partition").bind String.toInt?
  return (role, part)

/-- The claim names this node master of a partition whose master in the
    committed map is a DIFFERENT node. A claim the map agrees with, a
    partition the map has no master for, or any other role is no conflict. -/
def conflicts (state : FlareClusterState) (key : String) (claim : String × Int) : Bool :=
  claim.1 == "master" && claim.2 ≥ 0 &&
    state.nodeMap.any (fun (k, n) => k != key && n.role == FlareRole.Master && n.partition == claim.2)

/-- One audit sample of `key` at `nowMs`: the first-seen times of standing
    conflicts after it, and whether `key` is now to be treated as down.
    `claim` none (unreadable) keeps what was known; no conflict clears it. -/
def step (firstSeen : List (String × Nat)) (key : String) (conflict : Option Bool) (nowMs : Nat)
    : List (String × Nat) × Bool :=
  match conflict with
  -- an unreadable sample keeps what was known but decides nothing: the down
  -- needs a READ claim still standing after holdMs, not an old first-seen
  -- time (risk B11: an unreadable node was made down on no new evidence)
  | none => (firstSeen, false)
  | some false => (firstSeen.filter (·.1 != key), false)
  | some true =>
    match firstSeen.lookup key with
    | some t => (firstSeen, nowMs ≥ t + holdMs)
    | none => (firstSeen ++ [(key, nowMs)], false)

/-- Keep only the keys still in the node map: a node removed (pod gone,
    scaled down) is no claim and no down any more — left in, it kept the
    gauges up for ever and stayed in the unhealthy list (review of 2596f25). -/
def prune (state : FlareClusterState) (firstSeen : List (String × Nat)) (down : List String)
    : List (String × Nat) × List String :=
  (firstSeen.filter fun (k, _) => (state.lookupNode k).isSome,
   down.filter fun k => (state.lookupNode k).isSome)

/-- The partitions (>= 0) that have more than one Master in the map, with the
    masters. One partition has one master (spec 13). -/
def duplicateMasterPartitions (state : FlareClusterState) : List (Int × List String) :=
  let parts := (state.nodeMap.filterMap fun (_, n) =>
    if n.role == FlareRole.Master && n.partition ≥ 0 then some n.partition else none).eraseDups
  parts.filterMap fun p =>
    let ms := (state.nodeMap.filter fun (_, n) => n.role == FlareRole.Master && n.partition == p).map Prod.fst
    if ms.length > 1 then some (p, ms) else none

/-- A candidate map (before it is persisted or distributed) that gives a
    partition more than one Master which the live map did not already give it
    more than one (a duplicate already in the live map is not made the reason
    to freeze every later map; the candidate must not ADD to it): the
    offending partitions with their masters. -/
def introducedDuplicateMasters (cur cand : FlareClusterState) : List (Int × List String) :=
  let before := duplicateMasterPartitions cur
  (duplicateMasterPartitions cand).filter fun (p, ms) =>
    match before.lookup p with
    | some ms0 => !(ms.all ms0.contains)
    | none => true

end FlareOperator.DuplicateMaster

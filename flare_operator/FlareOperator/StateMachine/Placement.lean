/-
  StateMachine/Placement.lean — which POD (which Kubernetes node) a copy or a
  master is given, so that one node failure takes the fewest copies and at most
  one master (design NODE-AWARE-PLACEMENT, user decision 2026-12-09: the
  operator reads the pods' nodes and prefers; a broken layout is reported, never
  repaired by itself).

  The rule (a PREFERENCE, never a requirement):
    - a copy of partition p goes to a pod on a node that holds no other copy of p;
    - the master of p goes to a pod on a node that holds no master of another
      partition.
  When no candidate satisfies the preference the choice is the one made before
  (map order). The safety conditions (live, Active, promotion evidence, ranked
  order, minCopies) are decided by the callers and are not touched here: this
  module only ORDERS or NARROWS candidates the callers already accept, and only
  inside one tier of theirs.

  `nodes` is pod key → Kubernetes node name (`Bridge.podNodes`). A key without
  an entry (node not known: Pending pod, kind without node info, tests) has no
  preference, and with `nodes = []` every function here is the identity.

  Detection (`evaluate`) is read-only: the FlareCluster condition
  `PlacementSpread`, an Event, a gauge and the alert come from it. Nothing in
  this file changes a pod, a claim or a role.
-/
import FlareOperator.K8s.FlareCluster
import FlareOperator.Flare.Protocol
import FlareOperator.StateMachine.NodeMove

namespace FlareOperator.Placement

open FlareOperator.K8s
open FlareOperator.Flare

/-- pod key → Kubernetes node name -/
abbrev NodeOf := List (String × String)

def nodeOf (nodes : NodeOf) (key : String) : Option String := nodes.lookup key

/-- A seat of a partition: a Master or Slave that is not Down. A Proxy holds no
    copy; a Down entry is a corpse whose pod is gone. -/
def isSeat (n : FlareNode) : Bool :=
  (n.role == FlareRole.Master || n.role == FlareRole.Slave) && n.state != FlareState.Down
    && n.partition ≥ 0

/-- the nodes of the other seats of partition `p` (`except` = the key itself) -/
def seatNodes (state : FlareClusterState) (nodes : NodeOf) (p : Int) (except : String) : List String :=
  state.nodeMap.filterMap fun (k, n) =>
    if k != except && isSeat n && n.partition == p then nodeOf nodes k else none

/-- the pod `key` is on a node that already holds another copy of `p` -/
def sharesNodeWithCopy (state : FlareClusterState) (nodes : NodeOf) (key : String) (p : Int) : Bool :=
  match nodeOf nodes key with
  | none => false
  | some nd => (seatNodes state nodes p key).contains nd

/-- the nodes of the masters of partitions other than `p` -/
def masterNodes (state : FlareClusterState) (nodes : NodeOf) (p : Int) : List String :=
  state.nodeMap.filterMap fun (k, n) =>
    if n.role == FlareRole.Master && n.state != FlareState.Down && n.partition != p
    then nodeOf nodes k else none

/-- the pod `key` is on a node that holds the master of another partition than `p` -/
def hostsOtherMaster (state : FlareClusterState) (nodes : NodeOf) (key : String) (p : Int) : Bool :=
  match nodeOf nodes key with
  | none => false
  | some nd => (masterNodes state nodes p).contains nd

/-- stable: the elements with `good` first, the rest after, each in its order -/
def preferFirst {α : Type} (good : α → Bool) (l : List α) : List α :=
  l.filter good ++ l.filter (fun x => !good x)

theorem preferFirst_length {α : Type} (good : α → Bool) (l : List α) :
    (preferFirst good l).length = l.length := by
  unfold preferFirst
  induction l with
  | nil => rfl
  | cons hd tl ih =>
    simp only [List.filter_cons]
    cases good hd <;> simp_all <;> omega

/-! ## A new copy: which partition a proxy is seated in -/

/-- Of the partitions short of a slave, those where the candidate's node holds
    no other copy; all of them when there is none (or the node is unknown). -/
def preferNodeFreePartitions (state : FlareClusterState) (nodes : NodeOf) (key : String)
    (needing : List Nat) : List Nat :=
  let free := needing.filter fun p => !sharesNodeWithCopy state nodes key (Int.ofNat p)
  if free.isEmpty then needing else free

theorem sharesNodeWithCopy_blind (state : FlareClusterState) (key : String) (p : Int) :
    sharesNodeWithCopy state [] key p = false := by
  simp [sharesNodeWithCopy, nodeOf, List.lookup]

/-- With no node known the narrowing is the identity (the old behavior). -/
theorem preferNodeFreePartitions_blind (state : FlareClusterState) (key : String) (needing : List Nat) :
    preferNodeFreePartitions state [] key needing = needing := by
  simp [preferNodeFreePartitions, sharesNodeWithCopy_blind]

/-! ## Which proxy is seated first (a fresh cluster, a total restart) -/

/-- The order the proxy assignment walks the node map in: the proxies that sit
    on a node holding no master, one per node, first; everything else after, in
    its order (`skip`: proxies the assignment leaves alone, e.g. Terminating).
    With nothing known (`nodes = []`) the order is unchanged. The
    first masterless partition is seated with the first proxy walked, so the
    masters of a new cluster land on different nodes. -/
def spreadProxyOrder (nodes : NodeOf) (state : FlareClusterState) (skip : List String)
    (l : List (String × FlareNode)) : List (String × FlareNode) :=
  if nodes.isEmpty then l
  else
    let masterHosts := masterNodes state nodes (-1)
    let (good, _) := l.foldl (init := (([] : List (String × FlareNode)), ([] : List String)))
      fun (acc, taken) kv =>
        if kv.2.role != FlareRole.Proxy || kv.2.state == FlareState.Down || skip.contains kv.1 then (acc, taken)
        else match nodeOf nodes kv.1 with
          | none => (acc ++ [kv], taken)
          | some nd =>
            if masterHosts.contains nd || taken.contains nd then (acc, taken)
            else (acc ++ [kv], taken ++ [nd])
    good ++ l.filter fun kv => !good.any (·.1 == kv.1)

/-! ## A promotion: which of the accepted successors -/

/-- the keys of `slaves` (candidates of partition `p`) on a node that holds no
    master of another partition first; the order inside each group unchanged -/
def spreadSlaves (state : FlareClusterState) (nodes : NodeOf) (p : Int) (slaves : List String)
    : List String :=
  preferFirst (fun k => !hostsOtherMaster state nodes k p) slaves

/-- every partition's slave list in that order (partitionMap only, like the
    standby and follow-evidence shapings: no promotion function changes) -/
def shapeSlavesBySpread (s : FlareClusterState) (nodes : NodeOf) : FlareClusterState :=
  if nodes.isEmpty then s
  else { s with partitionMap := s.partitionMap.map fun (idx, part) =>
    (idx, { part with slaves := spreadSlaves s nodes (Int.ofNat idx) part.slaves }) }

theorem shapeSlavesBySpread_nodeMap (s : FlareClusterState) (nodes : NodeOf) :
    (shapeSlavesBySpread s nodes).nodeMap = s.nodeMap := by
  unfold shapeSlavesBySpread
  split <;> rfl

/-- a slave of a shaped list was in the original list of that partition -/
theorem spreadSlaves_mem (s : FlareClusterState) (nodes : NodeOf) (p : Int) (l : List String)
    (k : String) (h : k ∈ spreadSlaves s nodes p l) : k ∈ l := by
  unfold spreadSlaves preferFirst at h
  simp only [List.mem_append, List.mem_filter] at h
  rcases h with h | h <;> exact h.1

/-- the first of `keys` (accepted successors, in the caller's order) that sits on
    a node with no other master; else the first -/
def pickSpread (state : FlareClusterState) (nodes : NodeOf) (p : Int) (keys : List String)
    : Option String :=
  (spreadSlaves state nodes p keys).head?

/-! ## Detection (read-only) -/

/-- pod key → the nodes the pod could be run on besides its own
    (`NodeMove.placeableNodes`; empty / absent = none known) -/
abbrev Reach := List (String × List String)

/-- What the layout breaks. `copies`: partition, node, the pods of that
    partition on it. `masters`: node, (partition, pod) of the masters on it. -/
structure Spread where
  copies : List (Nat × String × List String) := []
  masters : List (String × List (Nat × String)) := []
  /-- how many distinct nodes the cluster's pods are on or could be run on -/
  nodeCount : Nat := 0
  /-- false: the nodes a pod could move to could not be read; the judgement used
      only the nodes the pods are on -/
  reachKnown : Bool := true
  deriving Repr, BEq

def Spread.ok (s : Spread) : Bool := s.copies.isEmpty && s.masters.isEmpty

def Spread.count (s : Spread) : Nat := s.copies.length + s.masters.length

private def groupBy {α : Type} (key : α → String) (l : List α) : List (String × List α) :=
  l.foldl (init := []) fun acc x =>
    let k := key x
    if acc.any (·.1 == k) then acc.map fun (k', xs) => if k' == k then (k', xs ++ [x]) else (k', xs)
    else acc ++ [(k, [x])]

/-- the clashes before "could it be avoided": copies of one partition on one
    node, masters on one node (pods whose node is unknown are left out) -/
private def rawClashes (state : FlareClusterState) (nodes : NodeOf) (numPartitions : Nat)
    : List (Nat × String × List String) × List (String × List (Nat × String)) :=
  let placed := state.nodeMap.filterMap fun (k, n) =>
    if isSeat n then (nodeOf nodes k).map fun nd => (k, n, nd) else none
  let copies := (List.range numPartitions).flatMap fun p =>
    let ofP := placed.filter fun (_, n, _) => n.partition == Int.ofNat p
    (groupBy (fun (_, _, nd) => nd) ofP).filterMap fun (nd, xs) =>
      if xs.length ≥ 2 then some (p, nd, xs.map fun (k, _, _) => k) else none
  let mastersPlaced := placed.filter fun (_, n, _) => n.role == FlareRole.Master
  let masters := (groupBy (fun (_, _, nd) => nd) mastersPlaced).filterMap fun (nd, xs) =>
    if xs.length ≥ 2 then some (nd, xs.map fun (k, n, _) => (n.partition.toNat, k)) else none
  (copies, masters)

/-- the nodes seat `k` could be on: where it is, plus where it could be run -/
private def candidates (nodes : NodeOf) (reach : Reach) (k : String) : List String :=
  ((nodeOf nodes k).toList ++ (reach.lookup k).getD []).eraseDups

/-- Kuhn's augmenting path: seat `i` tries the nodes `nds`; a node taken by
    another seat is kept if that seat can move to one it has not tried yet.
    Returns the new owners and the nodes visited. -/
private partial def augment (arr : Array (List String)) (nds : List String) (i : Nat)
    (owner : List (String × Nat)) (visited : List String)
    : Option (List (String × Nat)) × List String :=
  match nds with
  | [] => (none, visited)
  | nd :: rest =>
    if visited.contains nd then augment arr rest i owner visited
    else
      let visited := nd :: visited
      match owner.lookup nd with
      | none => (some ((nd, i) :: owner), visited)
      | some j =>
        match augment arr (arr.getD j []) j owner visited with
        | (some o, v) => (some ((nd, i) :: o.filter (·.1 != nd)), v)
        | (none, v) => augment arr rest i owner v

/-- every seat (its candidate nodes) can be given a node of its own, all
    different: a perfect matching of seats to nodes -/
def hasDistinctAssignment (cands : List (List String)) : Bool := Id.run do
  let arr := cands.toArray
  let mut owner : List (String × Nat) := []
  for i in [0:arr.size] do
    match augment arr (arr.getD i []) i owner [] with
    | (some o, _) => owner := o
    | (none, _) => return false
  return true

/-- the seats of partition `p` whose node is known -/
private def placedSeats (state : FlareClusterState) (nodes : NodeOf) (p : Int) : List String :=
  (state.nodeMap.filter fun (k, n) => isSeat n && n.partition == p && (nodeOf nodes k).isSome).map (·.1)

/-- the placed masters -/
private def placedMasters (state : FlareClusterState) (nodes : NodeOf) : List (String × FlareNode) :=
  state.nodeMap.filter fun (k, n) => isSeat n && n.role == FlareRole.Master && (nodeOf nodes k).isSome

/-- the nodes of the Active slaves of partition `p`: where a handover could make
    the master -/
private def successorNodes (state : FlareClusterState) (nodes : NodeOf) (p : Int) : List String :=
  state.nodeMap.filterMap fun (k, n) =>
    if n.role == FlareRole.Slave && n.state == FlareState.Active && n.partition == p
    then nodeOf nodes k else none

/-- the keys of the pods `evaluate` needs the reach of: every seat of a
    partition with copies on one node, every master when masters share a node -/
def clashPods (state : FlareClusterState) (nodes : NodeOf) (numPartitions : Nat) : List String :=
  let (cs, ms) := rawClashes state nodes numPartitions
  (cs.flatMap (fun (p, _, _) => placedSeats state nodes (Int.ofNat p))
    ++ (if ms.isEmpty then [] else (placedMasters state nodes).map (·.1))).eraseDups

/-- The pods of the cluster that share what they must not.
    - two or more copies (Master / Slave, not Down) of one partition on one node;
    - two or more masters on one node.
    A clash is reported only where it could be avoided, i.e. where the pods
    concerned can be given nodes that are all different:
    - copies of partition p: every seat of p (Master / Slave, not Down, node
      known) gets a node of its own, out of the node it is on and the nodes it
      could be run on (`reach`, from `NodeMove.placeableNodes`: Ready,
      schedulable, taints, nodeSelector, nodeAffinity, podAntiAffinity, free
      requests, the volume's nodeAffinity). Only p's seats count, not the nodes
      of other partitions' pods.
    - masters: every master gets a node of its own out of the node it is on, the
      nodes it could be run on, and the nodes of the Active slaves of its
      partition (a handover could make that copy the master). Conservative: the
      move the operator would make may differ, a clash is not reported when no
      such assignment exists.
    Pods whose node is unknown are left out (no false alarm while a pod is
    Pending); with no node known at all the result is empty. With `reach = []`
    only the nodes the pods are on (and the slaves' nodes for masters) count. -/
def evaluate (state : FlareClusterState) (nodes : NodeOf) (numPartitions : Nat)
    (reach : Reach := []) (reachKnown : Bool := true) : Spread :=
  let podNodes := (nodes.map (·.2)).eraseDups
  let (copies, masters) := rawClashes state nodes numPartitions
  let copyClashes := copies.filter fun (p, _, _) =>
    hasDistinctAssignment ((placedSeats state nodes (Int.ofNat p)).map (candidates nodes reach))
  let ms := placedMasters state nodes
  let masterClashes :=
    if hasDistinctAssignment (ms.map fun (k, n) =>
        (candidates nodes reach k ++ successorNodes state nodes n.partition).eraseDups)
    then masters else []
  let reachOf := fun (ks : List String) => ks.flatMap fun k => (reach.lookup k).getD []
  let nodeCount := (podNodes ++ reachOf (state.nodeMap.map (·.1))).eraseDups.length
  { copies := copyClashes, masters := masterClashes, nodeCount, reachKnown }

/-- `PlacementSpread` condition: type, status, reason, message -/
def conditionType : String := "PlacementSpread"

def Spread.reason (s : Spread) : String :=
  if s.ok then "Spread"
  else if s.masters.isEmpty then "CopiesShareNode"
  else if s.copies.isEmpty then "MastersShareNode"
  else "CopiesAndMastersShareNode"

def Spread.message (s : Spread) : String :=
  (if s.ok then
    s!"every partition's copies and every master are on different nodes ({s.nodeCount} node(s))"
  else
    let cs := s.copies.map fun (p, nd, ks) =>
      s!"partition {p}: copies {String.intercalate ", " ks} are all on node {nd}"
    let ms := s.masters.map fun (nd, xs) =>
      s!"masters {String.intercalate ", " (xs.map fun (p, k) => s!"p{p}:{k}")} are all on node {nd}"
    String.intercalate "; " (cs ++ ms))
  ++ (if s.reachKnown then ""
      else " (the nodes the pods could move to could not be read: judged by the nodes the pods are on only, so a clash an empty node could avoid may not be shown)")

end FlareOperator.Placement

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

/-- What the layout breaks. `copies`: partition, node, the pods of that
    partition on it. `masters`: node, (partition, pod) of the masters on it. -/
structure Spread where
  copies : List (Nat × String × List String) := []
  masters : List (String × List (Nat × String)) := []
  /-- how many distinct nodes carry a flared pod of the cluster -/
  nodeCount : Nat := 0
  deriving Repr, BEq

def Spread.ok (s : Spread) : Bool := s.copies.isEmpty && s.masters.isEmpty

def Spread.count (s : Spread) : Nat := s.copies.length + s.masters.length

private def groupBy {α : Type} (key : α → String) (l : List α) : List (String × List α) :=
  l.foldl (init := []) fun acc x =>
    let k := key x
    if acc.any (·.1 == k) then acc.map fun (k', xs) => if k' == k then (k', xs ++ [x]) else (k', xs)
    else acc ++ [(k, [x])]

/-- The pods of the cluster that share what they must not.
    - two or more copies (Master / Slave, not Down) of one partition on one node;
    - two or more masters on one node.
    A clash is reported only where it could be avoided: the cluster's pods are
    on at least as many nodes as the partition has copies (resp. as there are
    masters). Pods whose node is unknown are left out (no false alarm while a
    pod is Pending); with no node known at all the result is empty. -/
def evaluate (state : FlareClusterState) (nodes : NodeOf) (numPartitions : Nat) : Spread :=
  let placed := state.nodeMap.filterMap fun (k, n) =>
    if isSeat n then (nodeOf nodes k).map fun nd => (k, n, nd) else none
  let nodeCount := (nodes.map (·.2)).eraseDups.length
  let copyClashes := (List.range numPartitions).flatMap fun p =>
    let ofP := placed.filter fun (_, n, _) => n.partition == Int.ofNat p
    let seats := state.nodeMap.filter fun (_, n) => isSeat n && n.partition == Int.ofNat p
    if nodeCount < seats.length then []
    else (groupBy (fun (_, _, nd) => nd) ofP).filterMap fun (nd, xs) =>
      if xs.length ≥ 2 then some (p, nd, xs.map fun (k, _, _) => k) else none
  let mastersPlaced := placed.filter fun (_, n, _) => n.role == FlareRole.Master
  let masterClashes :=
    if nodeCount < (state.nodeMap.filter fun (_, n) => isSeat n && n.role == FlareRole.Master).length then []
    else (groupBy (fun (_, _, nd) => nd) mastersPlaced).filterMap fun (nd, xs) =>
      if xs.length ≥ 2 then some (nd, xs.map fun (k, n, _) => (n.partition.toNat, k)) else none
  { copies := copyClashes, masters := masterClashes, nodeCount }

/-- `PlacementSpread` condition: type, status, reason, message -/
def conditionType : String := "PlacementSpread"

def Spread.reason (s : Spread) : String :=
  if s.ok then "Spread"
  else if s.masters.isEmpty then "CopiesShareNode"
  else if s.copies.isEmpty then "MastersShareNode"
  else "CopiesAndMastersShareNode"

def Spread.message (s : Spread) : String :=
  if s.ok then
    s!"every partition's copies and every master are on different nodes ({s.nodeCount} node(s))"
  else
    let cs := s.copies.map fun (p, nd, ks) =>
      s!"partition {p}: copies {String.intercalate ", " ks} are all on node {nd}"
    let ms := s.masters.map fun (nd, xs) =>
      s!"masters {String.intercalate ", " (xs.map fun (p, k) => s!"p{p}:{k}")} are all on node {nd}"
    String.intercalate "; " (cs ++ ms)

end FlareOperator.Placement

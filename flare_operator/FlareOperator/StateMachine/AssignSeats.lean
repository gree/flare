/-
  StateMachine/AssignSeats.lean — `assignSeats`: which waiting proxy is seated
  in which open seat, as ONE min-cost flow whose cost is lexicographic (design
  copy placement 4.1; declared failure domains 2.1).

  Master spread is not a level here: a slave seat on a node that holds another
  partition's master is, for every partition but that master's own, the same
  cost, and the master's own partition is already a node clash (level 1). It is
  decided where the master is chosen (`Placement.spreadProxyOrder`, the
  promotion and handover successor preference).

  Cost, highest first (every level is a weight larger than the largest possible
  total of all the levels below, so a gain in a lower level never pays for a
  loss in a higher one):
    1. the declared domains, hard above soft, hostname above zone inside a mode:
         - hostname: a new seat of partition p on a node that already holds a
           seat of p (held, or assigned in the same call) costs one unit;
         - zone: a new seat of p in a zone that already holds a seat of p
           (copies minus distinct zones, over ALL copies of p, not only the
           master) costs one unit;
    2. a deterministic tie-break: the lexicographically smallest assignment in
       (proxy order, partition order). It makes the optimum UNIQUE, so the result
       is a function of the input and nothing else.
  A proxy left without a seat (more proxies than open seats) costs more than every
  level together: the seats are always filled ("assign anyway", design 5) and the
  clash-free proxies win the seats.

  Only declared domains count. A mode `off`, or a value that is unknown for a pod
  (Pending, a node without the label), makes every arc of that domain cost 0: no
  preference for or against (design 2.1.3). A seat held by a pod whose value is
  unknown is not counted in that domain either.

  The function never moves a held seat. With no value known for any pod (or
  every domain off) all arcs cost 0 and the result is the old greedy one: the
  first proxy gets the first open partition (`assignSeats_blind` is tested; the
  identity of the old behaviour is also checked in the unit tests).

  Above `sizeBound` (proxies x partitions) the exact optimum is skipped and the
  greedy order is used: a preference, never a safety step.
-/
import FlareOperator.K8s.FlareCluster
import Std.Data.HashMap

namespace FlareOperator.PlacementAssign

open FlareOperator.K8s

/-- a proxy waiting for a seat; `node` / `zone`: the value of the declared
    hostname / zone domain, `none` = unknown -/
structure Pod where
  key : String
  node : Option String := none
  zone : Option String := none
  deriving Repr, BEq, Inhabited

/-- a seat that exists (Master / Slave, not Down): never moved -/
structure Held where
  partition : Nat
  node : Option String := none
  zone : Option String := none
  deriving Repr, BEq

/-- the declaration the cost is built from -/
structure Domains where
  hostname : DomainMode := .soft
  zone : DomainMode := .soft
  deriving Repr, BEq

/-- the levels of 2.1.4 as a list of (is the hostname level, weight rank): hard
    modes first, hostname before zone inside a mode; `off` absent -/
def levelOrder (d : Domains) : List Bool :=
  let hardFirst := (if d.hostname == .hard then [true] else []) ++ (if d.zone == .hard then [false] else [])
  let soft := (if d.hostname == .soft then [true] else []) ++ (if d.zone == .soft then [false] else [])
  hardFirst ++ soft

/-! ## A small min-cost flow (successive shortest paths, Bellman-Ford) -/

structure Graph where
  n : Nat := 0
  to : Array Nat := #[]
  cap : Array Nat := #[]
  cost : Array Int := #[]
  adj : Array (Array Nat) := #[]

def Graph.newVertex (g : Graph) : Graph × Nat :=
  ({ g with n := g.n + 1, adj := g.adj.push #[] }, g.n)

/-- the forward edge is `e` (even), its residual twin `e + 1` -/
def Graph.addEdge (g : Graph) (u v cap : Nat) (c : Nat) : Graph × Nat :=
  let e := g.to.size
  ({ g with
      to := (g.to.push v).push u
      cap := (g.cap.push cap).push 0
      cost := (g.cost.push (Int.ofNat c)).push (-(Int.ofNat c))
      adj := (g.adj.modify u (·.push e)).modify v (·.push (e + 1)) }, e)

/-- Bellman-Ford on the residual graph: the edge each vertex was reached by.
    The original costs are all >= 0, so there is no negative cycle to begin with
    and shortest-path augmentation never creates one. -/
def Graph.shortest (g : Graph) (s t : Nat) : Option (Array (Option Nat)) := Id.run do
  let mut dist : Array (Option Int) := Array.replicate g.n none
  let mut pred : Array (Option Nat) := Array.replicate g.n none
  dist := dist.set! s (some 0)
  for _ in [0:g.n + 1] do
    let mut changed := false
    for u in [0:g.n] do
      match dist[u]! with
      | none => pure ()
      | some du =>
        for e in g.adj[u]! do
          if g.cap[e]! > 0 then
            let v := g.to[e]!
            let nd := du + g.cost[e]!
            match dist[v]! with
            | some dv => if nd < dv then
                dist := dist.set! v (some nd); pred := pred.set! v (some e); changed := true
            | none =>
                dist := dist.set! v (some nd); pred := pred.set! v (some e); changed := true
    if !changed then break
  if (dist[t]!).isNone then return none else return some pred

/-- push flow along shortest paths until none is left (each path carries one unit:
    every source arc has capacity 1) -/
def Graph.minCostFlow (g : Graph) (s t : Nat) (maxUnits : Nat) : Graph := Id.run do
  let mut g := g
  for _ in [0:maxUnits] do
    match g.shortest s t with
    | none => break
    | some pred =>
      let mut v := t
      for _ in [0:g.n + 1] do
        if v == s then break
        match pred[v]! with
        | none => break
        | some e =>
          g := { g with cap := (g.cap.modify e (· - 1)).modify (e ^^^ 1) (· + 1) }
          v := g.to[e ^^^ 1]!
  return g

/-! ## The assignment -/

/-- default size bound (proxies x open partitions) above which the greedy order
    replaces the exact optimum -/
def sizeBound : Nat := 4000

private def distinct (l : List Nat) : List Nat :=
  (l.foldl (init := ([] : List Nat)) fun acc x => if acc.contains x then acc else acc ++ [x])

private def sortNat (l : List Nat) : List Nat := (l.toArray.qsort (· < ·)).toList

/-- the open seats as (partition, number of open seats), partition ascending -/
def openCounts (opens : List Nat) : List (Nat × Nat) :=
  (sortNat (distinct opens)).map fun p => (p, opens.count p)

/-- the old choice, one proxy after the other, as the fallback above the size
    bound: the first open partition where the proxy's node holds no seat of it
    (held, or given in this call), else the first open partition -/
def greedy (pods : List Pod) (held : List Held) (opens : List Nat) : List (String × Nat) :=
  let (_, _, out) := pods.foldl (init := (opens, ([] : List (Nat × String)), ([] : List (String × Nat))))
    fun (left, given, out) x =>
      match left with
      | [] => (left, given, out)
      | first :: _ =>
        let clashFree := left.filter fun p =>
          match x.node with
          | none => true
          | some v => !(held.any fun h => h.partition == p && h.node == some v)
              && !(given.any fun (q, nd) => q == p && nd == v)
        let p := (clashFree.head?).getD first
        (left.erase p, given ++ (x.node.map fun v => (p, v)).toList, out ++ [(x.key, p)])
  out

/-- graph under construction: the flow network and the gadget vertices made so far -/
private structure Build where
  g : Graph := {}
  gad : Std.HashMap String Nat := {}

/-- the gadget `key` (made on first use): `cnt` parallel unit arcs to `target`, the
    first free unless the domain value already holds a seat of the partition
    (`heldHere`), every further one `w` -/
private def Build.gadget (b : Build) (key : String) (target cnt : Nat) (heldHere : Bool) (w : Nat)
    : Build × Nat :=
  match b.gad[key]? with
  | some v => (b, v)
  | none =>
    let (g, v) := b.g.newVertex
    let g := (List.range cnt).foldl (init := g) fun g j =>
      (g.addEdge v target 1 (if j == 0 && !heldHere then 0 else w)).1
    ({ g := g, gad := b.gad.insert key v }, v)

/-- Assign `pods` (in this order) to the open seats `opens` (a partition appears
    once per open seat). Returns the new seats only: (pod key, partition).
    Total and deterministic. A pod without a seat (more pods than seats) is not in
    the result. -/
def assignSeats (d : Domains) (pods : List Pod) (held : List Held) (opens : List Nat)
    (bound : Nat := sizeBound) : List (String × Nat) :=
  let m := pods.length
  let ps := openCounts opens
  if m == 0 || ps.isEmpty then []
  else if m * ps.length > bound then greedy pods held opens
  else Id.run do
    let r := ps.length + 3
    -- weights: tie-break < lowest declared level < ... < unseated
    let wTie := r ^ (m + 2)
    let levels := levelOrder d
    let mut w := (m + 1) * wTie
    let mut nodeW := 0
    let mut zoneW := 0
    for isHost in levels.reverse do
      if isHost then nodeW := w else zoneW := w
      w := w * (m + 1)
    let top := w
    let (g1, src) := ({} : Graph).newVertex
    let (g2, snk) := g1.newVertex
    let mut b : Build := { g := g2 }
    let mut podV : Array Nat := #[]
    for _ in pods do
      let (g', v) := b.g.newVertex
      b := { b with g := g' }
      podV := podV.push v
    let mut tV : Std.HashMap Nat Nat := {}
    for (p, c) in ps do
      let (g', v) := b.g.newVertex
      let (g', _) := g'.addEdge v snk c 0
      b := { b with g := g' }
      tV := tV.insert p v
    for i in [0:m] do
      let (g', _) := b.g.addEdge src podV[i]! 1 0
      -- not seated: above every level together, earlier proxies seated first
      let (g', _) := g'.addEdge podV[i]! snk 1 (top + r * r ^ (m - i))
      b := { b with g := g' }
    -- (proxy index, partition, its first edge)
    let mut firstEdge : Array (Nat × Nat × Nat) := #[]
    for i in [0:m] do
      let x := pods[i]!
      for (p, _) in ps do
        let rank := (ps.findIdx? (·.1 == p)).getD 0
        let tie := rank * r ^ (m - i)
        let tp := tV.getD p 0
        let (b1, afterNode) :=
          match x.zone with
          | some z =>
            if zoneW > 0 then
              b.gadget s!"z|{z}|{p}" tp (pods.filter fun (q : Pod) => q.zone == some z).length (held.any fun h => h.partition == p && h.zone == some z) zoneW
            else (b, tp)
          | none => (b, tp)
        let (b2, first) :=
          match x.node with
          | some nd =>
            if nodeW > 0 then
              b1.gadget s!"n|{nd}|{x.zone.getD ""}|{p}" afterNode (pods.filter fun (q : Pod) => q.node == some nd).length (held.any fun h => h.partition == p && h.node == some nd) nodeW
            else (b1, afterNode)
          | none => (b1, afterNode)
        b := b2
        let (g', e) := b.g.addEdge podV[i]! first 1 tie
        b := { b with g := g' }
        firstEdge := firstEdge.push (i, p, e)
    let g := b.g.minCostFlow src snk m
    -- read the flow back: a proxy's partition is the choice whose first edge carries it
    let mut out : List (String × Nat) := []
    for i in [0:m] do
      for (i', p, e) in firstEdge do
        if i' == i && g.cap[e ^^^ 1]! > 0 then
          out := out ++ [(pods[i]!.key, p)]
    return out

end FlareOperator.PlacementAssign

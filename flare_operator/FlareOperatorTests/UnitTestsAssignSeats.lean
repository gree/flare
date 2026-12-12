/-
  UnitTestsAssignSeats.lean — checks of StateMachine/AssignSeats.lean
  (design copy placement 4.1 / section 10): the assignment on every arrival
  order, a dead end of the old greedy choice, exhaustive lexicographic
  optimality on small instances, the 10x size, node shortage, all copies on one
  node, unknown labels, declared domains. Called from UnitTests.run.
-/
import FlareOperator.StateMachine.AssignSeats

namespace FlareOperator.UnitTestsAssignSeats

open FlareOperator.K8s
open FlareOperator.PlacementAssign

/-- a small deterministic generator (seeded, no IO) -/
private def lcg (s : Nat) : Nat := (s * 6364136223846793005 + 1442695040888963407) % 18446744073709551616

private def pick (s : Nat) (n : Nat) : Nat := (s / 65536) % n

private def pod (k : String) (nd : Option String) (z : Option String := none) : Pod :=
  { key := k, node := nd, zone := z }

private def hold (p : Nat) (nd : Option String) (z : Option String := none) : Held :=
  { partition := p, node := nd, zone := z }

private def hardHost : Domains := { hostname := .hard, zone := .off }
private def hostOnly : Domains := { hostname := .soft, zone := .off }
private def bothSoft : Domains := { hostname := .soft, zone := .soft }
private def allOff : Domains := { hostname := .off, zone := .off }

/-- the clashes of a finished layout: (partition, node) pairs holding 2 or more seats -/
private def nodeClashes (seats : List (Nat × String)) : Nat :=
  let keys := (seats.foldl (init := ([] : List (Nat × String))) fun acc x => if acc.contains x then acc else acc ++ [x])
  keys.foldl (init := 0) fun n k => n + ((seats.filter (· == k)).length - 1)

/-- permutations of a list (small lists only) -/
private partial def perms {α : Type} [BEq α] : List α → List (List α)
  | [] => [[]]
  | l => l.foldl (init := []) fun acc x =>
      acc ++ (perms (l.erase x)).map (x :: ·)

/-- seat the pods in `order` one at a time, only the first assignment of the plan
    applied, the rest replanned (the operator seats one proxy per pass) -/
private def seatOneByOne (d : Domains) (order : List Pod) (held : List Held) (opens : List Nat)
    : List Held × List Nat :=
  let (h, o, _) := order.foldl (init := (held, opens, order)) fun (h, o, waiting) x =>
    let plan := assignSeats d waiting h o
    let waiting := waiting.filter (·.key != x.key)
    match plan.lookup x.key with
    | none => (h, o, waiting)
    | some p => (h ++ [hold p x.node x.zone], o.erase p, waiting)
  (h, o)

/-- the old greedy choice for the pod arriving now: first open partition where its
    node holds no seat, else the first -/
private def oldGreedyOneByOne (order : List Pod) (held : List Held) (opens : List Nat)
    : List Held :=
  let (h, _) := order.foldl (init := (held, opens)) fun (h, o) x =>
    match o with
    | [] => (h, o)
    | first :: _ =>
      let free := o.filter fun p => !(h.any fun s => s.partition == p && s.node == x.node && x.node.isSome)
      let p := (free.head?).getD first
      (h ++ [hold p x.node x.zone], o.erase p)
  h

private def layout (h : List Held) : List (Nat × String) :=
  h.filterMap fun s => s.node.map fun n => (s.partition, n)

/-! ### brute force of the lexicographic cost -/

/-- the cost vector of an assignment `sigma` (one `Option Nat` per pod): the
    levels of `levelOrder` in order, master spread, then the tie-break vector
    (partition rank, or past the last rank for an unseated pod) -/
private def costOf (d : Domains) (pods : List Pod) (held : List Held) (ps : List Nat)
    (sigma : List (Option Nat)) : List Nat :=
  let seated := (pods.zip sigma).filterMap fun (x, o) => o.map fun p => (x, p)
  let nodeRep := Id.run do
    let mut tot := 0
    let keys := (seated.filterMap fun (x, p) => x.node.map fun v => (v, p))
    let distinctKeys := keys.foldl (init := ([] : List (String × Nat))) fun a k => if a.contains k then a else a ++ [k]
    for (v, p) in distinctKeys do
      let n := (keys.filter (· == (v, p))).length
      let hasHeld := held.any fun h => h.partition == p && h.node == some v
      tot := tot + (if hasHeld then n else n - 1)
    return tot
  let zoneRep := Id.run do
    let mut tot := 0
    let keys := (seated.filterMap fun (x, p) => x.zone.map fun v => (v, p))
    let distinctKeys := keys.foldl (init := ([] : List (String × Nat))) fun a k => if a.contains k then a else a ++ [k]
    for (v, p) in distinctKeys do
      let n := (keys.filter (· == (v, p))).length
      let hasHeld := held.any fun h => h.partition == p && h.zone == some v
      tot := tot + (if hasHeld then n else n - 1)
    return tot
  let unseated := sigma.filter (·.isNone) |>.length
  let levels := (levelOrder d).map fun isHost => if isHost then nodeRep else zoneRep
  let r := ps.length
  unseated :: levels ++ sigma.map fun o =>
    match o with
    | some p => (ps.findIdx? (· == p)).getD 0
    | none => r

private def lexLt : List Nat → List Nat → Bool
  | [], _ => false
  | _ :: _, [] => false
  | a :: as, b :: bs => a < b || (a == b && lexLt as bs)

/-- every assignment of the pods to the open seats (each seat once, a pod may stay
    unseated) as `Option Nat` per pod -/
private def allAssignments : Nat → List Nat → List (List (Option Nat))
  | 0, _ => [[]]
  | m + 1, left =>
    -- the first pod stays unseated, or takes one of the (distinct) open partitions
    let distinctLeft := left.foldl (init := ([] : List Nat)) fun a p => if a.contains p then a else a ++ [p]
    (allAssignments m left).map (none :: ·)
      ++ distinctLeft.flatMap fun p => (allAssignments m (left.erase p)).map (some p :: ·)

private def bruteBest (d : Domains) (pods : List Pod) (held : List Held) (opens : List Nat)
    : List (Option Nat) :=
  let ps := (opens.foldl (init := ([] : List Nat)) fun a p => if a.contains p then a else a ++ [p])
  let ps := (ps.toArray.qsort (· < ·)).toList
  let cands := allAssignments pods.length opens
  let (best, _) := cands.foldl (init := (([] : List (Option Nat)), ([] : List Nat))) fun (b, bc) a =>
    let c := costOf d pods held ps a
    if b.isEmpty || lexLt c bc then (a, c) else (b, bc)
  best

private def asVec (pods : List Pod) (res : List (String × Nat)) : List (Option Nat) :=
  pods.map fun x => res.lookup x.key

/-- instances from the generator: 3 partitions, nodes A B C (zones z1 z1 z2, one
    node sometimes unlabelled), a few held seats, up to 5 proxies -/
private def genInstance (seed : Nat) : List Pod × List Held × List Nat :=
  let nodes := ["A", "B", "C"]
  let zoneOf := fun (v : String) => if v == "A" || v == "B" then some "z1" else some "z2"
  let s0 := lcg seed
  let m := 2 + pick s0 4
  let (pods, s1) := (List.range m).foldl (init := (([] : List Pod), lcg s0)) fun (acc, s) i =>
    let s := lcg s
    let nd := nodes[pick s 3]!
    let known := pick (lcg s) 6 != 0
    (acc ++ [pod s!"x{i}" (if known then some nd else none) (if known then zoneOf nd else none)], lcg (lcg s))
  let (held, s2) := (List.range (pick s1 4)).foldl (init := (([] : List Held), lcg s1)) fun (acc, s) _ =>
    let s := lcg s
    let nd := nodes[pick s 3]!
    (acc ++ [hold (pick (lcg s) 3) (some nd) (zoneOf nd)], lcg (lcg (lcg s)))
  let (opens, _) := (List.range m).foldl (init := (([] : List Nat), s2)) fun (acc, s) _ =>
    let s := lcg s
    (acc ++ [pick s 3], s)
  -- open seats: between 1 and m + 1 of them
  (pods, held, opens.take (1 + pick s2 (m + 1)))

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let nodesOf := fun (k : String) => some (k.take 1)
  -- 3 nodes x 2 pods, 2 partitions x 3 copies, nothing held
  let six := ["a1", "a2", "b1", "b2", "c1", "c2"].map fun k => pod k (nodesOf (k.toUpper)) none
  let orders := perms six
  r := r ++ [("assignSeats: 720 arrival orders → 720 orders tried", orders.length == 720)]
  let mut bad := 0
  let mut badNodes := 0
  for o in orders do
    let (h, left) := seatOneByOne hardHost o [] [0, 0, 0, 1, 1, 1]
    if nodeClashes (layout h) != 0 then bad := bad + 1
    if !left.isEmpty then bad := bad + 1
    -- every node holds one copy of each partition
    for nd in ["A", "B", "C"] do
      if ((layout h).filter (fun (_, n) => n == nd)).length != 2 then badNodes := badNodes + 1
  r := r ++ [("assignSeats: every arrival order of 3 nodes x 2 pods seats no two copies of a partition on one node", bad == 0)]
  r := r ++ [("assignSeats: ...and every node holds two copies, one of each partition", badNodes == 0)]
  -- the dead end of the one-pod greedy choice
  let held0 := [hold 0 (some "A"), hold 1 (some "C")]
  let dead := [pod "y" (some "B"), pod "x" (some "C")]
  let g := oldGreedyOneByOne dead held0 [0, 1]
  r := r ++ [("dead end: the old greedy choice (y first) puts x on C beside partition 1's copy", nodeClashes (layout g) == 1)]
  let (h, _) := seatOneByOne hardHost dead held0 [0, 1]
  r := r ++ [("dead end: assignSeats seats the same arrival with no clash", nodeClashes (layout h) == 0)]
  -- exhaustive lexicographic optimality
  let doms := [("hard host + soft zone", { hostname := .hard, zone := .soft : Domains }),
               ("soft host + hard zone", { hostname := .soft, zone := .hard : Domains }),
               ("soft + soft", bothSoft), ("host only", hostOnly),
               ("zone only", { hostname := .off, zone := .soft : Domains })]
  for (nm, d) in doms do
    let mut mismatches := 0
    let mut checked := 0
    for i in [0:60] do
      let (pods, held, opens) := genInstance (i * 7919 + 13)
      let want := bruteBest d pods held opens
      let got := asVec pods (assignSeats d pods held opens)
      checked := checked + 1
      if want != got then mismatches := mismatches + 1
    r := r ++ [(s!"lexicographic optimality (brute force, {nm}): {checked} instances, {mismatches} differ", mismatches == 0)]
  -- a maximum clean matching in two forms, one zone-diverse and one not: A and B are in
  -- zone z1, C in z2; two seats of one partition, three proxies A B C: a matching-only
  -- choice would take A and B
  let pz := [pod "A" (some "nA") (some "z1"), pod "B" (some "nB") (some "z1"), pod "C" (some "nC") (some "z2")]
  let rz := assignSeats bothSoft pz [] [0, 0]
  r := r ++ [("zone: the zone-diverse maximum matching is chosen (C and one of A / B)",
              rz.length == 2 && rz.lookup "C" == some 0 && (rz.lookup "A").isSome != (rz.lookup "B").isSome)]
  -- node dominates zone: a zone-diverse layout with a node clash loses to a zone-poor one without
  let hold1 := [hold 0 (some "nA") (some "z1")]
  let rn := assignSeats { hostname := .hard, zone := .soft } [pod "P" (some "nA") (some "z1"), pod "Q" (some "nB") (some "z1")] hold1 [0]
  r := r ++ [("ranking: a node-clean zone repeat beats a node clash (hard host over soft zone)", rn == [("Q", 0)])]
  let rz2 := assignSeats { hostname := .soft, zone := .hard } [pod "P" (some "nA") (some "z1"), pod "Q" (some "nB") (some "z2")] hold1 [0]
  r := r ++ [("ranking: hard zone above soft host (the cross-zone pod wins)", rz2 == [("Q", 0)])]
  let rz3 := assignSeats { hostname := .soft, zone := .hard } [pod "P" (some "nA") (some "z2"), pod "Q" (some "nB") (some "z1")] hold1 [0]
  r := r ++ [("ranking: hard zone above soft host (a node clash is taken for the other zone)", rz3 == [("P", 0)])]
  -- blindness
  let blind := [pod "p" none, pod "q" none, pod "s" none]
  r := r ++ [("blind: no value known → the first pod gets the first open partition (old order)",
              assignSeats bothSoft blind [] [0, 0, 1] == [("p", 0), ("q", 0), ("s", 1)])]
  let offAll := [pod "p" (some "A"), pod "q" (some "A"), pod "s" (some "A")]
  r := r ++ [("blind: every domain off → the same as no value",
              assignSeats allOff offAll [hold 0 (some "A")] [0, 0, 1] == [("p", 0), ("q", 0), ("s", 1)])]
  r := r ++ [("blind: nothing to seat or nothing open → []",
              assignSeats bothSoft [] [] [0] == [] && assignSeats bothSoft blind [] [] == [])]
  -- unknown value: neutral, not counted as a clash, not seen as a seat
  let unk := assignSeats hardHost [pod "u" none, pod "v" (some "B")] [hold 0 (some "B")] [0, 1]
  r := r ++ [("unknown: the unlocated pod takes the seat beside the copy on B, the located one avoids B",
              unk == [("u", 0), ("v", 1)])]
  r := r ++ [("unknown: a held seat without a node is no clash for any node",
              assignSeats hardHost [pod "v" (some "B")] [hold 0 none] [0] == [("v", 0)])]
  -- unavoidable: 2 nodes, 3 copies, 2 partitions, 6 pods (3 + 3)
  let two := ["a1", "a2", "a3", "b1", "b2", "b3"].map fun k => pod k (nodesOf k.toUpper) none
  let (h2, left2) := seatOneByOne hardHost two [] [0, 0, 0, 1, 1, 1]
  let d0 := (layout h2).filter (·.1 == 0) |>.map (·.2) |>.eraseDups |>.length
  let d1 := (layout h2).filter (·.1 == 1) |>.map (·.2) |>.eraseDups |>.length
  r := r ++ [("node shortage: 2 nodes, 3 copies each: every pod is seated (assign anyway)", h2.length == 6 && left2.isEmpty)]
  r := r ++ [("node shortage: each partition is on 2 distinct nodes (the minimum clash)", d0 == 2 && d1 == 2 && nodeClashes (layout h2) == 2)]
  -- all copies on one node
  let one := (List.range 4).map fun i => pod s!"o{i}" (some "A")
  let ro := assignSeats hardHost one [] [0, 0, 1, 1]
  r := r ++ [("one node: every copy is seated anyway", ro.length == 4)]
  -- 10x: 20 partitions x 3 copies on 6 nodes x 10 pods, 3 seeded orders
  let nodes6 := ["n0", "n1", "n2", "n3", "n4", "n5"]
  let pods60 := (List.range 60).map fun i => pod s!"q{i}" (some nodes6[i % 6]!) (some (if i % 6 < 3 then "z1" else "z2"))
  let opens60 := (List.range 60).map (· / 3)
  let mut tenXBad := 0
  for seed in [1, 2, 3] do
    -- shuffle by sorting on a keyed hash
    let keyed := pods60.map fun x => (lcg (lcg (seed * 1000 + x.key.length * 37 + (x.key.drop 1).toNat!)), x)
    let sorted := (keyed.toArray.qsort (fun a b => a.1 < b.1)).toList.map (·.2)
    let res := assignSeats bothSoft sorted [] opens60
    let layoutX := res.filterMap fun (k, p) => (sorted.find? (·.key == k)).bind fun x => x.node.map fun n => (p, n)
    if res.length != 60 || nodeClashes layoutX != 0 then tenXBad := tenXBad + 1
  r := r ++ [("10x: 20 partitions x 3 copies on 6 nodes x 10 pods, 3 random orders: all seated, no node clash", tenXBad == 0)]
  -- replan consistency: the plan minus the applied first assignment is the next plan
  let mut replanBad := 0
  for i in [0:40] do
    let (pods, held, opens) := genInstance (i * 104729 + 5)
    let plan := assignSeats bothSoft pods held opens
    match pods with
    | [] => pure ()
    | x :: rest =>
      match plan.lookup x.key with
      | none => pure ()
      | some p =>
        let next := assignSeats bothSoft rest (held ++ [hold p x.node x.zone]) (opens.erase p)
        if next != plan.filter (·.1 != x.key) then replanBad := replanBad + 1
  r := r ++ [("replan: applying only the first assignment and replanning reproduces the rest of the plan (40 instances)", replanBad == 0)]
  -- size bound: the greedy fallback still seats every pod
  let gr := assignSeats hardHost six [] [0, 0, 0, 1, 1, 1] (bound := 0)
  r := r ++ [("size bound: above the bound the greedy order seats every pod", gr.length == 6)]
  -- stickiness: the held seats are not part of the answer
  r := r ++ [("held seats are never returned (only new seats)",
              (assignSeats hardHost [pod "n" (some "C")] [hold 0 (some "A"), hold 0 (some "B")] [0]).length == 1)]
  return r

end FlareOperator.UnitTestsAssignSeats

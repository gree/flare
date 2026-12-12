# Design: copy placement across nodes and zones

Issue: flare-copy-placement. Base: `origin/feature/lossless-switch` (f3fdd85a).
Status: design only. No production code is changed by this document.

## 0. Summary

- **What exists.** `StateMachine/Placement.lean` (user decision 2026-12-09,
  option A) already orders choices by node: a new slave goes to a partition
  where its node holds no other copy, a promotion / handover successor prefers a
  node with no other partition's master, and the condition `PlacementSpread`
  with the alert `FlarePlacementNotSpread` (warning) reports a layout that
  breaks the rule where it could be avoided. The operator never repairs a layout
  (spec.md "Node-aware placement", RUNBOOK#placement-spread).
- **What this design adds**, for the cost-driven layout of 2 pods per node
  (2 partitions x 3 copies = 6 pods on 3 nodes) and its 10x version:
  1. a total assignment function (`assignSeats`) instead of a one-pod greedy
     choice, so the preference cannot dead-end when a perfect layout exists;
  2. node and zone ranked as one lexicographic key, over all copies of the
     partition (today zone looks only at the master);
  3. an explicit answer for "no node-free seat exists": assign anyway
     (availability), raise a CRITICAL alert when a partition can lose
     redundancy to one node failure, and publish a redundancy figure;
  4. a **cheap rebalance**, the one new behaviour that changes data placement,
     which the 2026-12-09 decision ruled out ("never repairs by itself"). It
     needs a user decision (section 9, D1).
- **Safety is never traded for placement** (section 7): placement only orders or
  narrows candidates the existing gates (R3 eligibility, lossless handover,
  `minCopies`, promotion evidence) already accept.

## 1. Problem

The chart's `hostnameSpread` is one constraint, `maxSkew: 1` on
`kubernetes.io/hostname` with a selector over **all** flared pods of the cluster
(`helm/flare-operator/templates/flare-cluster.yaml`, ~281). The scheduler
therefore balances pod **counts** per node: 6 pods on 3 nodes end as exactly
2/2/2 (3/2/1 has skew 2). It knows nothing about partitions, because the pods
of one StatefulSet are identical and a pod gets its partition from the
operator at runtime (the pod's role is a row in the operator's node map, not a
pod property).

With 1 pod per node every pod-level spread is also a copy-level spread. With 2
pods per node it is not: whether node N holds two copies of partition 0
depends on which pods the operator seated in partition 0. Two copies on one
node means one node failure removes two of three copies (or master + slave of
a 2-copy partition: the partition is gone). The same holds at 10x (e.g. 20
partitions x 3 copies = 60 pods on 6 nodes, 10 pods per node).

## 2. Model

- A **seat** is a Master or Slave entry of the node map that is not Down and has
  `partition >= 0` (`Placement.isSeat`). A Proxy holds no copy.
- `node(pod)` is `spec.nodeName` (`Bridge.podNodes`); `zone(node)` is the
  `topology.kubernetes.io/zone` label (`Bridge.podZones`). Unknown node
  (Pending pod, tests, kind without info) means no preference, as today.
- **Durability rule (hard goal).** For every partition p, the seats of p are on
  pairwise different nodes. Redundancy of p is
  `r(p) = number of distinct nodes among p's seats` (and `rz(p)` for zones). A
  single node failure leaves `copies(p) - (copies of p on that node)` copies.
- **Master spread (soft goal).** Masters of different partitions on different
  nodes. This is load and blast radius (one node failure fails over as few
  partitions as possible), not durability.
- Key observation: **promotion does not change which nodes a partition's copies
  are on.** It only changes which seat is the master. So durability is decided
  only by *seat-to-pod assignment* (initial, slave seating, rebuild/replacement
  seating, moves). Failover and handover successor choice affect only master
  spread.

## 3. Where the operator must take node and zone into account

| Decision | Code today | Node/zone use today | Changes proposed |
|---|---|---|---|
| Initial assignment (first masters of a fresh cluster / total restart) | `assignProxiesPure` order via `Placement.spreadProxyOrder` | masters on different nodes first | keep (node only; zone does not matter for master spread) |
| Slave seating after a pod (re)joins | `findPartitionNeedingSlavePlaced` = `preferNodeFreePartitions` then `pickZoneAware` (Reconciler.lean) | node-free partitions first; zone compares only the **master's** zone | replace the per-pod greedy with `assignSeats` (section 4); zone key over all copies |
| Promotion candidate on failover | `failoverSuccessor` tie-break `hostsOtherMaster` (K8sReconciler ~1486), `shapeSlavesBySpread` (~1125, ~1856) | master spread only, only inside ties after ranked/evidence tiers | keep; no change (does not affect durability) |
| Ordered handover successor | `Handovers.pickHandoverSuccessor` -> `Placement.spreadSlaves` over `Handover.successorCandidates` | master spread, order only | keep |
| Rebuild / replacement target | `ReplicaRepair` rebuilds the follower **in place** (same pod, no target choice). A lost pod comes back through the StatefulSet scheduler, then is seated as in the slave row | none beyond slave seating | the new pod is a proxy and goes through `assignSeats`; no separate code |
| Node move (cordon) | `NodeMove.placeableNodes` / `startBlock`: node chosen by the scheduler under filters; `Placement.evaluate` reuses `placeableNodes` as "reach" | does not forbid landing on a node that holds another copy of the same partition | add the partition's other copies' nodes as a **preference** to the move's re-creation check and to the "can be avoided" computation; never a new block (section 6.3) |
| Detection | `Placement.evaluate`, condition `PlacementSpread`, warning alert after 30 min | copies / masters sharing a node, only where avoidable | add redundancy figure and CRITICAL class (section 5) |
| Zones | `partitionsInSingleZone`, `findZoneRepairSwap` (slave swap, steady state, >= 2 slaves) | already a repair swap for zones | reuse as the model for the node swap (section 8) |

## 4. The assignment function

Today a joining proxy picks among partitions needing a slave, one pod at a time.
That cannot dead-end only if every earlier choice was lucky. Example: nodes
A, B, C each with two pods; seat the pods in an unlucky order after a partial
failure and the last pod can be left with only partitions whose copy is already
on its node.

### 4.1 Function

```
assignSeats
  (pods     : List (PodKey x Node x Zone?))      -- live proxies and seats, with locations
  (seats    : List (PartitionId x CopyIndex))    -- open seats: partitions short of a copy
  (current  : List (PodKey x PartitionId))       -- fixed seats (masters, Active slaves, Prepare slaves)
  : List (PodKey x PartitionId)                   -- new seats only
```

Pure, total, deterministic (ties by map order, as today). It never moves a
`current` seat. It is a bipartite assignment between the proxies to be seated
and the open seats, with cost, solved by augmenting paths (the operator already
has Kuhn's matching in `Placement.hasDistinctAssignment`):

1. **Hard-preferred feasibility:** an edge (proxy x, seat of p) is *clean* iff
   `node(x)` holds no seat of p among `current` and no other assigned seat of
   p. Find a maximum matching over clean edges (so the dead end of greedy is
   avoided: the matching reshuffles which proxy takes which partition).
2. **Remaining proxies** (matching incomplete) are assigned on non-clean edges,
   choosing the partition whose conflicting node holds the fewest copies of it
   (never two beyond what is forced).
3. **Lexicographic cost among clean matchings:** (a) fewer partitions whose
   seats share a zone, i.e. maximise distinct zones over *all* copies of p, not
   only vs. the master; (b) masters on distinct nodes (only for the masterless
   refill); (c) map order.

Seating happens one proxy per tick today because each seat needs a safe
transition (Prepare -> reconstruct -> Active). `assignSeats` is computed over
the whole set of waiting proxies each tick and **only the first assignment is
applied**; the rest is a plan that keeps the choice consistent between ticks
(otherwise the one-at-a-time application re-introduces greedy behaviour).

### 4.2 Existence guarantee (the "valid assignment always exists" claim)

Let nodes have `n_v` pods each, there be P partitions with `c` copies each, and
`sum n_v = P*c` (all pods seated, nothing Pending). Seating is a 0/1 matrix with
row sums `n_v` and column sums `c`. By Gale-Ryser it exists iff
`k*c <= sum_v min(n_v, k)` for k = 1..P. The right side is concave in k and
equal to `P*c` at k = P when every `n_v <= P`, so the condition holds for all k
(a concave function above the chord). Hence:

> **If no node holds more than P pods (P = partition count) and all pods are
> seated, a layout with no two copies of a partition on one node exists.**
> 2 partitions x 3 copies, 6 pods, 3 nodes at 2 each: `2 <= 2`, so every node
> holds exactly one copy of each partition. 10x: 20 partitions, 60 pods on 6
> nodes: `10 <= 20`.

The chart's `maxSkew: 1` produces `n_v = ceil(pods / nodes)` or less, so under
that constraint the guarantee holds whenever `pods/nodes <= P`, which is the
normal case. Because existing seats are sticky (changing one costs a rebuild),
existence of *a* layout does not mean the *current* seats can be completed:
that is what the matching (4.1, step 1) and, if it still fails, the rebalance
(section 8) deal with.

### 4.3 Limits

- The guarantee needs the scheduler to spread pods. With `hostnameSpread: soft`
  (default) the scheduler may violate maxSkew; use `hard` in production
  (already advised in values.yaml).
- Pods that are Pending or have an unknown node are not assigned a preference;
  they get seated on the first tick their node is known (a proxy that is
  seated before its node is known would defeat the rule; the seating step waits
  one tick for `nodeName` of a Running pod, which is always set once Running).
- PVs bound to a node (local or zonal volumes) pin a pod to a node: the pod's
  node is an input, not a choice. The assignment adapts to where pods are.

## 5. When no node-free seat exists

Cases: fewer nodes than copies (a node was lost and its pods cannot be
rescheduled elsewhere, or 2 nodes for 3 copies), or an unlucky leftover that
the matching cannot fix (section 4.2).

**Decision: assign anyway, report loudly.** Argument:

1. A copy on a shared node is strictly better than no copy. Waiting leaves the
   pod a Proxy; the partition runs with fewer copies than it could, until the
   missing node returns. That is the larger durability loss, and it also
   removes read capacity. Co-location only costs the *correlated* failure of
   two copies, which is a lower-probability event than the lost redundancy
   already present.
2. Waiting is not safe for the operator's own machinery: handover and cordon
   move need a real extra copy (`minCopies`); refusing to seat blocks them.
3. The existing rule is already a preference (RUNBOOK#placement-spread), the
   warning exists, and the user decision of 2026-12-09 chose "report, do not
   block". This design keeps that decision for assignment.
4. What waiting would buy: no state where one node holds every copy of a
   partition (for `replicas: 2`, the lost-partition case). That is a real
   risk, but a hard stop converts a possible future node failure into a certain
   present loss of capacity, so it stays a preference, and the case is
   escalated to a CRITICAL alert (below) for a person to decide.

Surfaced state (all new, all read-only, nothing changes a pod):

| Signal | Value |
|---|---|
| `status.conditions[PlacementSpread]` | already exists; add per-partition `r(p)` to the message |
| `status.conditions[PlacementRedundant]` (new) | `False` reason `NodeLossWouldLoseData` when some partition has `r(p) < minCopiesToSurvive` where survive means >= 1 copy left after the worst single node loss, i.e. all seats of p on one node; `False` reason `NodeLossWouldDegrade` when `r(p) < copies(p)` but >= 2 |
| metric `flare_operator_placement_min_distinct_nodes{cluster}` | min over partitions of `r(p)` |
| metric `flare_operator_placement_unavoidable{cluster}` | 1 when clashes exist and no assignment avoids them (section 4 reports `avoidable=false`) |
| alert `FlarePlacementNotSpread` | stays warning; also fires for the unavoidable case after 30 min, "wait for a node" in the runbook |
| alert `FlarePlacementRedundancyLost` (new) | **critical**, `for: 5m`, when `min_distinct_nodes < 2` for a partition with >= 2 seats (all copies on one node: a node failure is a full partition outage) |

Today `evaluate` reports only *avoidable* clashes (so a 3-copy partition on 2
nodes is silent). Keep that for the warning (no flapping while waiting for a
node), but the CRITICAL alert and `min_distinct_nodes` use the **raw** state:
it is true regardless of avoidability, because the risk exists either way.

## 6. Interaction with Kubernetes scheduling

The operator does not choose nodes: it never creates pods (the StatefulSet
does) and a pod's node is the scheduler's. Options:

1. **Role assignment by node (preferred, this design).** The operator reads
   where pods landed and chooses which partition each pod holds.
   - No scheduler integration, no extra privileges, works with any storage.
   - Survives pod re-creation, node loss, and chart changes.
   - Limits: it can only choose *within the layout the scheduler produced*.
     With 6 pods on 3 nodes at 2 per node a valid assignment always exists
     (4.2). With a bad layout (3/3/0, or 4/2 after a node loss, or Pending
     pods) it may not; then section 5.
2. **Per-partition labels / affinity.** Not possible with one StatefulSet: the
   pod template is shared and a pod's partition is runtime state. Per-partition
   StatefulSets would give `podAntiAffinity` per partition, but they break the
   operator's model (one `<name>-nodes` set, ordinal-independent roles, slave
   renumbering after a failover) and the partition of a pod must move when a
   copy is reseated. Rejected.
3. **Move/delete pods to fix placement.** Pod deletion cannot choose a node;
   the scheduler may return it to the same node. The only controlled move is the
   existing cordon move (`NodeMove`), which is triggered by an operator-visible
   cordon and is expensive (volume re-creation). Used only as the last resort
   inside the rebalance, and only as the cordon move already works (6.3).

A cheap scheduler-side help that fits with option 1: keep `hostnameSpread`
(equal pods per node), which is the premise of 4.2. Add the chart value
`minDomains` (= expected node count) when `hostnameSpread: hard`, so that a
cluster with fewer nodes than expected does not silently pack 4/2 (with
`DoNotSchedule` the surplus pods stay Pending instead; this trades availability
for spread, so leave it unset by default and document it).

### 6.3 Cordon moves

`NodeMove.placeableNodes` filters by readiness, taints, affinity, resources
and volume. Add one more input: nodes that hold another seat of the same
partition are `avoid` nodes. They are not removed from the plan (no new
block); a move whose only destinations are avoid nodes proceeds and the result
is reported by the placement condition. A move that has an avoid-free
destination stays unchanged because the scheduler picks the node: the
operator can only make the preferred node the only one *possible* by a temporary
pod-level constraint, which it does not do. So the move's effect here is the
detection and seating, not the destination.

## 7. Safety interplay

Placement **never relaxes**: R3 eligibility, lossless handover, promotion
evidence and ranked follower order, `minCopies`, the node guard, PDB, the
"a master confirmed dead is not waited for" rule. Concretely:

- Placement is applied after those gates, to the set they accepted, as an
  **ordering/narrowing inside one tier**: `preferFirst`, `preferNodeFreePartitions`,
  `spreadSlaves` all return a permutation or non-empty subset of their input
  (existing lemmas `preferFirst_length`, `spreadSlaves_mem`).
- `assignSeats` must keep that shape: its output is a seat choice among those
  the current seating step already allows (a proxy may be seated into any
  needing partition today), and with no location known it is the identity
  (`assignSeats ... [] = current behaviour`, to be proved like
  `preferNodeFreePartitions_blind`).
- A promotion is never changed to satisfy placement: a failover successor that
  is less spread but the only one eligible is taken; a handover waits for its
  accepted successor rather than a spread one.
- A rebalance step (section 8) uses only existing safe operations and is
  skipped while any gate is closed.

## 8. Rebalance

A layout that arises from failures (node loss then return) is not fixed by the
preference alone: copies stay where they are. The 2026-12-09 decision made the
operator report only. Proposal (decision D1 below): allow the operator to
correct a layout **only when it is cheap**.

**Cheap** = all of the following:

1. the move is a **role change that copies no data**: an ordered handover to a
   replica that already holds the copy (fixes *master* spread, zero data
   moved), or
2. a **slave swap** between two Active slaves of different partitions (the
   existing `applyZoneRepairSwap` shape, which costs two rebuilds) only when
   (a) the partition's other copies are Active and in sync, (b) there are at
   least 2 other Active copies of each of the two partitions, so no partition
   drops below `minCopies` (the swap keeps master + one Active slave for each),
   (c) steady state: no Prepare node, no handover or move in flight, no open
   repair (this also throttles to one in flight), (d) the data size to
   reconstruct is below `placement.rebalanceMaxBytes` (default: rebuild
   estimated under 5 min on the measured copy rate; unset size = not cheap),
   (e) inside an optional low-load window, and (f) the swap strictly reduces
   the number of clashes (never a lateral move), found by `assignSeats` over
   the whole cluster.

Order of preference: handover for master spread (free) first, swap for copy
spread second. Never a pod delete or cordon move from the rebalance (the
scheduler decides where a deleted pod lands; section 6). Not cheap: reported,
not touched (as today). Default **off** (`placement.rebalance: off | masters |
copies`) and always preceded by `PlacementSpread=False` for 2 checks in a row
(the existing debounce).

## 9. Decisions needed from the user

- **D1 (changes the 2026-12-09 decision):** allow the cheap rebalance above?
  Options: off (today); masters only (handover, no data copy); masters + slave
  swap. Recommendation: masters first (zero-copy, reversible); swap behind the
  flag after one release of evidence. Without D1 nothing in section 8 is built.
- **D2:** CRITICAL alert `FlarePlacementRedundancyLost` for "all seats of a
  partition on one node" (a warning alert today). Recommendation: yes.
- **D3:** `minDomains` chart value (default unset). Recommendation: add, off.

Sections 3-7 need no decision (they extend an accepted preference and are
read-only elsewhere).

## 10. Tests

### Unit (Lean, `FlareOperatorTests`)

`assignSeats`:
- 3 nodes x 2 pods, P=2, c=3, every arrival order (all 6! orderings of seating
  pods one by one with only the first assignment applied): no seat pairs two
  copies on one node; each node has one copy of each partition.
- Dead-end case: a state where the greedy `findPartitionNeedingSlavePlaced`
  dead-ends and `assignSeats` does not (regression for 4.1).
- 10x: P=20, c=3, 6 nodes x 10 pods, random orders (seeded): no clash,
  `Placement.evaluate` ok.
- Unavoidable: 2 nodes, c=3: all pods are seated (assign anyway), the clash
  count is the minimum (each partition on 2 distinct nodes), `evaluate`
  reports it, `min_distinct_nodes = 2`.
- All copies of one partition on one node: CRITICAL signal computed.
- Blindness: `nodes = []` gives the old result (theorem).
- Zone: 2 zones, key over all copies, node still dominant over zone.
- Stickiness: `current` seats never change.
- Safety: output seats are a subset of what the seating gate accepts; promotion
  functions unchanged (the existing `*_blind` and `*_mem` lemmas still hold).
- Rebalance planner: picks a swap only under conditions (a)-(f); none when any
  fails; a swap strictly reduces `Spread.count`.

### kind E2E (extends `E2E/Tests/NodePlacementSpread.lean`, 3 workers x 2 pods)

- **Assignment:** at first seating and after each event, every node holds one
  copy of each partition (verdict from pods' `spec.nodeName` and the node map,
  independent of the operator, as today). Add: staggered pod start (hold one
  pod's scheduling) so seating order differs from ordinal order.
- **Node drain / failure:** cordon + drain one worker (both pods leave): each
  partition keeps >= 2 of 3 copies on distinct nodes, no write loss, and
  `PlacementRedundant` stays True; with the node returned the pods are seated
  without a clash. Then take the node out for good (taint): 6 pods on 2
  nodes (3/3): every partition has copies on 2 nodes, `PlacementSpread`
  reports `unavoidable`, the warning (not critical) is raised, and the cluster
  still serves.
- **Rebalance (only with D1):** force a clash (pre-seat two copies of one
  partition on one worker by deleting pods in a chosen order with a held
  scheduler), enable `placement.rebalance=masters`: masters spread via
  handover with no rebuild; with `copies`: one swap, two rebuilds, no
  partition below `minCopies` during it, and the clash count falls to zero.
- A rebalance never runs while a handover/move is in flight or a copy is
  Prepare.

## 11. Implementation order (after review)

1. `assignSeats` (pure) + unit tests + blindness theorem; wire into seating
   behind the existing behaviour for `nodes = []`.
2. `PlacementRedundant` condition, metrics, alert (D2).
3. kind E2E additions for assignment and drain.
4. D1 rebalance planner, then its E2E.

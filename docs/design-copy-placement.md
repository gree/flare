# Design: copy placement across nodes and zones

Issue: flare-copy-placement. Base: `origin/feature/lossless-switch` (f3fdd85a).
Status: design only. No production code is changed by this document.
Revision 2: alert metric restricted to multi-copy partitions (5); assignment
redefined as a lexicographic min-cost flow (4.1); D1 gate stated (9, 11).
Revision 3 (user decisions D1-D3, 2026-12-12): automatic rebalance designed as a
planned, convergent process (8: potential function, termination and target
proofs, no-undo, hysteresis, one step at a time, plan in CR status, pause);
the CRITICAL alert repositioned as "not resolved by the rebalance" (5, 8.8);
`minDomains` added, default off (6).
Revision 4 (user requirement, 2026-12-12): zone handling is **declared, never
inferred from node labels**. The chart's `zoneSpread` / `hostnameSpread` (already
used for the pods' topologySpreadConstraints) are passed to the FlareCluster as
`spec.placement.failureDomains`; cost, assignment, rebalance, metrics, alerts and
logs consider only declared domains, and `hard` / `soft` decide how strongly
(2.1, and its effects in 3-5, 8, 9-11).
Revision 5 (review of rev 4): (D6) a partition with any **unknown** seat in a
domain has its redundancy condition **Unknown**: the critical alert is
suppressed and a warning is raised instead, critical only when the *known*
seats prove all copies are colocated (2.1.3, 5, 8.8); (D4) an actual node-loss
data-loss configuration (all copies of a multi-copy partition on one value of
the hostname domain) is **critical regardless of soft/hard**; soft only makes
"preference not yet resolved" a warning (2.1.4, 5, 8.8, 9; default, pending user
confirmation); (D5) a compatibility table for CR without the field vs Helm
explicit `off` vs explicit `soft`/`hard`, with the transitions (2.1.2).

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
  4. an **automatic rebalance**, the one new behaviour that changes data
     placement (the 2026-12-09 decision said "never repairs by itself"; the
     user allowed it on 2026-12-12, D1, on condition that it never loops, is
     planned, and converges). Section 8: it executes only moves that strictly
     decrease a lexicographic potential, one step at a time, from a plan
     recorded in the CR status.
- **Declared failure domains (rev 4).** What to spread over is configuration:
  `spec.placement.failureDomains`, rendered from the same chart values as the
  pods' topologySpreadConstraints (2.1). A domain with mode `off` (e.g. zone in a
  single-AZ cluster) is invisible to cost, rebalance, metrics, alerts and logs;
  `soft` is a preference that is acted on only when avoidable and only warns (the one exception: all copies of a partition on one node pages in any hostname mode, D4);
  `hard` must be met when possible and pages (critical) when it cannot be.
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
- A **failure domain** is a node label key with a declared mode (2.1). The value
  of domain `d` for a pod is the label `d.key` of the node the pod runs on
  (`Bridge.podNodes` gives the node; `Bridge.podZones` generalises to
  `podDomainValue key`). For `kubernetes.io/hostname` this is the label value, not
  `spec.nodeName`, so the operator and the scheduler (which spreads on the same
  key) agree on what "the same domain" means. Unknown value (Pending pod, node
  without the label, tests, kind without labels) means **unknown**: no
  preference and no cost in that domain (2.1.3), as today for an unknown node.
- **Durability rule (hard goal).** For every partition p, the seats of p are on
  pairwise different nodes. Redundancy of p is
  `r(p) = number of distinct nodes among p's seats` (and `rz(p)` for zones). A
  single node failure leaves `copies(p) - (copies of p on that node)` copies.
  The rule exists for each declared domain `d` with `mode != off`: `r_d(p)` is
  the number of distinct values of `d` among p's seats (`r(p)` is the hostname
  one). A domain that is not declared, or is `off`, has no rule.
- **Master spread (soft goal).** Masters of different partitions on different
  nodes (hostname domain; absent when hostname is `off`). This is load and blast radius (one node failure fails over as few
  partitions as possible), not durability.
- Key observation: **promotion does not change which nodes a partition's copies
  are on.** It only changes which seat is the master. So durability is decided
  only by *seat-to-pod assignment* (initial, slave seating, rebuild/replacement
  seating, moves). Failover and handover successor choice affect only master
  spread.

### 2.1 Declared failure domains (rev 4)

Zone handling is **not inferred**. The operator never decides "this cluster is
multi-zone" from the presence of `topology.kubernetes.io/zone` on nodes, and it
never decides "single-zone" from its absence. The cluster's configuration says
which failure domains to spread over, and the operator follows it. Labels only
supply the *values* of a domain that was declared.

**2.1.1 The declaration (one source).** The chart already has two values that
render the pods' `topologySpreadConstraints` (`helm/flare-operator/templates/
flare-cluster.yaml`, ~281): `cluster.zoneSpread` and `cluster.hostnameSpread`,
each `""` / `soft` / `hard`. They are reused as they are and passed into the
FlareCluster spec:

```yaml
spec:
  placement:
    failureDomains:
      - { key: kubernetes.io/hostname,      mode: hard }   # off | soft | hard
      - { key: topology.kubernetes.io/zone, mode: off  }
```

A chart helper `flare-operator.failureDomains` maps the cluster values to this
list (`""` -> `off`, `soft` -> `soft`, `hard` -> `hard`) and is used by **both**
the `topologySpreadConstraints` block and `spec.placement.failureDomains`, so
the scheduler and the operator read one source: a domain is spread by the
scheduler (a constraint exists) exactly when its mode is not `off`, with
`whenUnsatisfiable` `DoNotSchedule` for `hard` and `ScheduleAnyway` for `soft`.
Any other value of the two chart values fails the render (today any non-`hard`
string means soft; this strict check is the only behaviour change of the chart
values and goes in the upgrade note).

Single-zone / multi-zone / hostname, in these terms:

| Cluster | `zoneSpread` | `hostnameSpread` | Meaning |
|---|---|---|---|
| single AZ (all nodes in one zone) | `""` | `hard` or `soft` | spread over nodes only; zone is never a cost |
| multi-AZ | `soft` or `hard` | `hard` or `soft` | spread over nodes and zones |
| hostname-only, no zone concept | `""` | `soft` / `hard` | same as single AZ |
| nothing declared | `""` | `""` | no placement rule at all (the operator does not look at nodes) |

Schema: the CRD `key` is an enum of the two supported keys
(`kubernetes.io/hostname`, `topology.kubernetes.io/zone`; extendable), `mode` an
enum; duplicate keys are rejected by the CRD validation / webhook. List order has
no meaning; rank is fixed by 2.1.4.

**2.1.2 Defaults and existing clusters.**

- A FlareCluster **without** `spec.placement.failureDomains` (created by an older
  chart or by hand) is treated as the chart defaults:
  `[{hostname, soft}, {zone, soft}]`. That is what the operator does today (node
  preference always, zone preference whenever zone values are known), so
  upgrading the operator alone changes no placement behaviour; only the
  single-zone noise goes (2.1.5). The effective list and its origin
  (`declared` / `defaulted`) are published in `status.placementDomains`.
- A Helm upgrade renders the list from the values the release already has: a
  release with `zoneSpread: ""` becomes zone `off` (the intent that value always
  had for the scheduler), a release on the defaults becomes `soft` / `soft`,
  `hostnameSpread: hard` stays `hard`.
- Upgrade order: CRD (new optional field), operator, then the CR through the
  chart. An old operator ignores the field; a new operator without the field uses
  the defaults above. No pod or data change at upgrade.
- **Compatibility table (D5).** What the operator does, by how the CR got its
  declaration (`origin` in `status.placementDomains`):

| Source of the CR | Effective list | Origin | Scheduler (template) | Operator behaviour |
|---|---|---|---|---|
| Old CR / hand-made, **no field**, any operator-only upgrade | `[hostname soft, zone soft]` | `defaulted` | whatever the old chart rendered (not read) | as before rev 4: node and zone preferences act, warnings only for avoidable violations; single-AZ noise gone (2.1.5). Critical only for an actual all-copies-on-one-node loss (D4). No `PlacementDomainsMismatch` is raised for a defaulted list (there is no declaration to compare); the status message says "defaulted, upgrade the chart to declare" |
| Helm upgrade, `zoneSpread: ""`, `hostnameSpread` unset | `[hostname soft, zone off]` | `declared` | hostname `ScheduleAnyway`, no zone constraint | zone invisible everywhere (no zone cost, move, series, log, alert); node as `soft` |
| Helm upgrade, `zoneSpread: ""`, `hostnameSpread: hard` | `[hostname hard, zone off]` | `declared` | hostname `DoNotSchedule` | node `hard`; zone invisible |
| Helm upgrade, explicit `zoneSpread: soft` / `hard` | zone `soft` / `hard` | `declared` | zone `ScheduleAnyway` / `DoNotSchedule` | zone is a level (ranked by 2.1.4); `nd = 1` gives no work in a single AZ |
| Helm upgrade, value other than `""`/`soft`/`hard` (e.g. `Hard`, `none`) | render fails | - | unchanged | nothing applied; upgrade note lists the strict check |

Transitions of one cluster (each is a change of the effective list, observed by the
operator on its next reconcile; **no change moves a pod or data by itself**):

| From -> to | What happens |
|---|---|
| no field (`defaulted` soft/soft) -> chart renders the same values explicitly | effective list equal; `Phi`, plan and metrics unchanged; only `origin` flips to `declared`; drift check starts |
| `defaulted` or zone `soft` -> zone `off` (`zoneSpread: ""`) | zone level leaves `Phi`; a plan that used a zone swap is discarded by the 8.3.4 validation and recomputed after `stablePasses`; zone series, `FlarePlacementDomainUnknown` and zone warnings disappear at the next reconcile; the zone constraint is removed from the template (chart), which is a StatefulSet rolling update, during which 8.7 pauses the rebalance |
| zone `off` -> `soft` / `hard` | zone level enters `Phi`; zone-poor layouts become candidates and may be planned after the stable period (never in a single AZ, 2.1.5); the template gains the constraint (rolling update, 8.7) |
| `soft` -> `hard` (either domain) | level re-ranked above soft levels; the plan is recomputed; the `BoundExceeded` clock for a violation that was only a warning starts **at the change**, not at the earlier violation; a node `hard` template change `ScheduleAnyway -> DoNotSchedule` may leave pods Pending (the chart's trade, 2.1.4) |
| `hard` -> `soft` | zone: critical alert resolves; node: the data-loss critical stays (D4) while `r = 1` holds; impossible-violation reports go silent; the plan is recomputed |
| any -> hostname `off` | node level leaves `Phi`, no node series, **no node-loss critical (there is no rule)**; documented as an explicit opt-out, shown in `status.placementDomains` |
| new operator -> old operator (downgrade) | field ignored; old behaviour (node and zone preference, warning only) |

- **Drift check.** The pod template in the CR carries the rendered
  `topologySpreadConstraints`. If they disagree with the declaration (CR edited
  by hand), the operator follows the **declaration** and sets condition
  `PlacementDomainsMismatch` (warning class, naming the key and the two modes).
  It never edits the template. The check runs only for `origin = declared`.

**2.1.3 Missing labels: unknown, never guessed.** For a declared domain with
mode `soft` or `hard`, a pod whose node lacks the key has an **unknown** value in
that domain. Unknown is not "its own zone", not `""`, not the node name:

- it adds no cost to `C`, `Z` or `M` of that domain, and its assignment arcs for
  that domain cost 0 (neutral: no preference for or against);
- a seat with an unknown value is excluded from that domain's `seats` and
  `distinct_domains` series, **but it is counted** in the new
  `partition_unknown_seats` (5), so no consumer can mistake "known seats are
  colocated" for "all copies are colocated" (rev 5, D6);
- **no move is planned on the strength of it**: a chain whose strict decrease of
  `Phi` depends on an unknown-valued pod is not planned, and an unknown-valued
  pod is never the reason a violation is called "avoidable";
- the condition `PlacementDomainsKnown` is `False` with reason `LabelMissing`
  naming the domain key and the nodes (cut to 10), the gauge
  `flare_operator_placement_domain_unknown_pods{cluster,domain}` is non-zero, and
  the warning alert `FlarePlacementDomainUnknown` fires after 15 min. Other
  domains are unaffected: a missing zone label does not stop node-level moves.

**Unknown-safe rule (rev 5, D6).** For a partition and a declared domain, if **any**
seat of the partition has an unknown value, the redundancy of that partition in
that domain is **Unknown**, whatever the mode and whatever the known seats show
(e.g. two known seats on node A and one unlabelled seat: the third copy may be on
node B). Then: the `PlacementRedundant` condition is `Unknown` reason
`SeatsUnlocated` for that partition (message: known / total seats); the operator
emits **no** `placement_unresolved` series for it; the critical alert cannot fire
(its expression requires `unknown_seats == 0`, 8.8); a warning
`FlarePlacementRedundancyUnknown` fires after 15 min (it is what remains of the
page while the label is missing; the same cause is also listed by
`FlarePlacementDomainUnknown`). The critical alert fires only when the **known**
seats prove all copies colocated, that is when there is **no** unknown seat and
`r_d(p) = 1` with `seats >= 2`. The price is accepted: a permanently unlabelled
node silences the critical for the partitions that touch it and leaves the
warning, which is the right alarm for a configuration error. (Chosen over
reconciling total vs known seats in the expression: one explicit series is easier
to test and to read in the runbook.)

**2.1.4 What a mode does.**

| | `off` | `soft` | `hard` |
|---|---|---|---|
| Scheduler constraint (chart) | none | `ScheduleAnyway` | `DoNotSchedule` |
| In `Phi` (`C` / `Z` / `M`), seat assignment (4.1) | no (level absent) | yes, ranked after every `hard` level | yes, ranked first |
| Rebalance (8) acts on it | never | only when a better layout exists (avoidable); never for an impossible one | when a better layout exists; the impossible case is reported |
| Metrics (5) | no series | series; `unresolved` for avoidable violations, and for hostname also the data-loss configuration even when impossible | series; `unresolved` for avoidable and impossible |
| Alerts | none | warning `FlarePlacementNotSpread` for avoidable violations only; **critical only for the data-loss configuration of the hostname domain** (all copies of a multi-copy partition on one node, unresolved; D4), never for a zone | critical `FlarePlacementRedundancyLost` when unresolved or impossible (node or zone) |
| Log "every copy of partition N is in one zone" | none | one INFO line per change, only when avoidable | WARNING, as today |

How `hard` and `soft` differ for the assignment: both are lexicographic levels,
**hard-mode levels rank above soft-mode levels**, and inside a mode the fixed
order is hostname above zone (a node's durability before an AZ's). The seating
step still **never blocks** on either: a pod with no clean seat is seated anyway
(section 5, availability first). So `hard` means: must be met whenever a placement
that meets it exists (it dominates every soft goal and the rebalance works to
restore it), and impossible-or-unresolved is an alarm. `soft` means a preference
that gives way to any hard level and to feasibility, and is reported only if a
better layout was reachable. (The scheduler's `DoNotSchedule` may keep pods
Pending: that trade is the chart's, made when `hard` was chosen.)

**2.1.5 Repeats are counted against what exists.** For a declared domain the
repeat count of a partition is the *shortfall* `min(seats(p), nd) - distinct_d(p)`,
where `nd` is the number of distinct known values of the domain among the nodes
that host the cluster's pods. With one observed zone (a single-AZ cluster that
nevertheless declared zone `soft`, e.g. the defaults) `nd = 1` and the shortfall
is 0 for every partition: no cost, no move, no alert, no "one zone" log. This is
not inference: the declaration is honoured and found satisfied by the only zone
there is. Rev 3's `seats - distinct` differs by a constant for a fixed `nd`, so
the optimum of 4.1 is unchanged. (Node repeats keep rev 3's raw definition: fewer
nodes than copies is the `NoValidPlacement` case of 8.8.)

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
| Zones | `partitionsInSingleZone`, `findZoneRepairSwap` (slave swap, steady state, >= 2 slaves), the log "every copy of partition N is in one zone" (K8sReconciler ~1929) | always on when zone labels exist | gate all three on the **declared** zone mode (2.1): `off` disables detection, swap and log; `soft` logs at INFO and only when avoidable; `hard` keeps the WARNING. The swap is the model for, and is subsumed by, the planned swap (section 8) |
| Declared domains | none: node and zone were always assumed | n/a | `spec.placement.failureDomains` (2.1) decides which of these rows apply at all |

## 4. The assignment function

Today a joining proxy picks among partitions needing a slave, one pod at a time.
That cannot dead-end only if every earlier choice was lucky. Example: nodes
A, B, C each with two pods; seat the pods in an unlucky order after a partial
failure and the last pod can be left with only partitions whose copy is already
on its node.

### 4.1 Function

```
assignSeats
  (domains  : List (Key x Mode))                  -- declared failure domains (2.1); off = absent
  (pods     : List (PodKey x Node x (Key -> Value?)))  -- live proxies and seats; unknown value = none
  (seats    : List (PartitionId x CopyIndex))    -- open seats: partitions short of a copy
  (current  : List (PodKey x PartitionId))       -- fixed seats (masters, Active slaves, Prepare slaves)
  : List (PodKey x PartitionId)                   -- new seats only
```

Pure, total, deterministic. The declaration is an input; the function never
reads node labels to decide what to spread over. It never moves a `current` seat. It is an
assignment of the proxies to be seated (m of them) to the open seats, solved as
**one min-cost flow** whose cost encodes the objectives lexicographically.
(Kuhn's matching alone maximises only the *number* of clean edges; it gives no
guarantee about zone diversity or master spread among the maximum matchings, so
it is not the procedure. `Placement.hasDistinctAssignment` stays what it is, a
feasibility check.)

Network (all capacities integer, all costs natural numbers):

- source -> proxy x (cap 1, cost 0);
- proxy x -> gadget `(node(x), p)` for each partition p with an open seat
  (cap 1, cost 0; for a masterless refill the arc into the master seat of p
  carries the level-2 cost below);
- node gadget `(v, p)` -> zone gadget `(zone(v), p)`: parallel arcs of
  increasing marginal cost. The first unit costs 0 if `v` holds no seat of p in
  `current`, else `B3`; every further unit costs `B3`. (Convex marginals, so the
  flow takes the cheap unit first: this is "no two seats of p on one node,
  counting current seats", expressed without a pairwise constraint);
- zone gadget `(z, p)` -> partition sink `t_p`: the j-th unit (counting the seats
  of p already in z in `current`) costs `B2 * (j - 1)`. Total over p is
  `copies - distinct zones`, so minimising it maximises distinct zones over
  **all** copies of p, not only against the master. With the zone domain `off`, or
  no known zone value (`Zone? = none`), all arcs cost 0; units beyond the number
  of observed zones cost 0 (the shortfall of 2.1.5);
- master spread (only seats created by the masterless refill): the arc into a
  master seat costs `B1` when the node already hosts another partition's
  master (current, or assigned earlier in the same flow through a node-level
  convex gadget as above);
- `t_p` -> sink: cap = number of open seats of p, cost 0.

Costs are lexicographic **levels**, one per *declared* domain with
`mode != off`, ranked by 2.1.4 (every `hard` domain first, then the `soft` ones;
hostname before zone inside a mode), plus master spread (only when the hostname
domain is declared) and a level 0 tie-break. The text below names them `B3` node
clash, `B2` zone, `B1` master spread, the ranking for hostname `hard` / `soft`
with zone `soft`; with another declaration the same construction applies with the
levels re-ranked, and a level whose domain is `off` is not built (its arcs cost
0, the `Zone? = none` case). A pod whose value for a domain is unknown has all
arcs of that domain at cost 0 (2.1.3). The tie-break is `sum_i seatRank(sigma(x_i)) * R^(m-i)` over the
proxies in map order (`R` = number of open seats + 1, `x_i` the i-th proxy).
Each weight is chosen larger than the largest possible total of all lower
levels (`B1 > R^(m+1)`, `B2 > ` max level-1 total, `B3 > ` max level-2 total;
all are computable from m, the seat count and the partition count), so a
cheaper higher level always wins regardless of the lower ones. All quantities are `Nat`, which is
unbounded in Lean, so no overflow argument is needed. Level 0 makes the
optimum **unique**: the lexicographically smallest assignment in (proxy order,
seat order) among the optimal ones, i.e. deterministic ties by map order, as
today.

Guarantees (these are the spec, and the tests of section 10 check them):

1. **Clean-maximum is kept.** The number of node clashes is minimal over *all*
   assignments (level `B3` dominates), which is equivalent to the clean matching
   having maximum cardinality. If a clash-free assignment exists, the result has
   none.
2. **Within the clash-minimal assignments**, the number of zone repeats
   (copies minus distinct zones, summed over partitions) is minimal.
3. **Within those**, master-spread clashes are minimal, then ties are broken
   as above.
4. Order of the three objectives is strict: a gain in a lower level never
   pays for a loss in a higher one.

Complexity: m <= number of waiting proxies (at 10x: <= 60; typically 1 to 6).
The graph has `V = O(m + N*P + Z*P + P)` and `E = O(m*P)` arcs for N nodes,
Z zones, P partitions. Successive shortest augmenting paths (Bellman-Ford/SPFA on the residual graph;
original costs are >= 0, so no negative cycle exists initially and none is
created by shortest-path augmentation) cost `O(m * V * E)`: at 10x about
`60 * 400 * 1300 ~ 3*10^7` basic steps in the worst case, per reconcile tick,
and far less in practice (SPFA). Hungarian on an expanded cost matrix is an
equivalent alternative; the flow form is chosen because the "no second seat of
p on a node" rule is not a per-edge cost, and the convex arcs express it
exactly. If the operator's per-tick budget is ever a concern, skip the optimum
and fall back to the greedy order when `m*E` exceeds a configured bound; the
fallback is a preference, never a safety step.

Seating happens one proxy per tick today because each seat needs a safe
transition (Prepare -> reconstruct -> Active). `assignSeats` is computed over
the whole set of waiting proxies each tick and **only the first assignment (in
proxy map order) is applied**; the rest is a plan. Because the level-0 optimum is
unique and the other costs depend on the applied seat only through `current`,
the tail of the optimum is the optimum of the residual problem, so the next
tick's replan reproduces the rest (a test, section 10). The one-at-a-time
application therefore does not reintroduce greedy behaviour.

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
that is what the min-cost assignment (4.1, which minimises clashes) and, if it still fails, the rebalance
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
the assignment cannot fix (section 4.2).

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
| `status.conditions[PlacementSpread]` | already exists; add per-partition `r(p)` to the message; evaluated per **declared** domain (`off` domains are not mentioned) |
| `status.placementDomains`, conditions `PlacementDomainsKnown`, `PlacementDomainsMismatch` (new, 2.1) | effective declaration and origin; unknown values (label missing); template vs declaration drift |
| `status.conditions[PlacementRedundant]` (new) | `False` reason `NodeLossWouldLoseData` when some partition with >= 2 located seats, **none unknown**, has `r(p) = 1` (the known seats are all the seats and all on one node); `Unknown` reason `SeatsUnlocated` when some partition has an unknown seat and is not otherwise proven (rev 5, D6); `False` reason `NodeLossWouldDegrade` when `2 <= r(p) < seats(p)` and no unknown seat. Precedence: LoseData > Degrade > Unknown (a partition with a known-and-proven loss elsewhere is still reported) |
| metric `flare_operator_placement_partition_unknown_seats{cluster,partition,domain}` (rev 5, D6) | number of seats of p (Master/Slave, not Down, `partition >= 0`) whose value of `domain` is **unknown**; emitted (also as 0) for every partition with >= 1 seat of any kind in a declared non-`off` domain. `seats + unknown_seats` is the total |
| metric `flare_operator_placement_partition_seats{cluster,partition,domain}` | number of **located** seats of p (Master/Slave, not Down, `partition >= 0`, value of `domain` known). Series exist **only for declared domains with mode != off** (`domain` is `node` or `zone`; a single-zone cluster with zone `off` has no zone series at all) |
| metric `flare_operator_placement_partition_distinct_domains{cluster,partition,domain}` (rev 4: the former `..._distinct_nodes`, now `domain="node"`) | `r_d(p)`; **emitted only for partitions with >= 1 located seat** (no series for an empty partition) |
| metric `flare_operator_placement_multicopy_min_distinct_domains{cluster,domain}` | min of `r_d(p)` over partitions with **>= 2** located seats; **absent** when no partition has 2 seats. Summary for dashboards only, not used by an alert |
| metric `flare_operator_placement_unavoidable{cluster,domain}` | 1 when clashes exist and no assignment avoids them (section 4 reports `avoidable=false`) |
| alert `FlarePlacementNotSpread` | stays warning; **soft** domains: avoidable violations only (an unavoidable soft violation is silent); **hard** domains: also the unavoidable case after 30 min, "wait for a node" in the runbook |
| metric `flare_operator_placement_unresolved{cluster,partition,domain,mode,reason}` (new, 8.8) | 1 for a partition in raw violation of a declared domain that the automatic rebalance could not resolve (`NoValidPlacement`, `LocalOptimum`, `Halted`, `BoundExceeded`). `mode` is the domain's declared mode. **Never emitted for a partition with `unknown_seats > 0` in that domain** (rev 5, D6). A `soft` domain emits it only for an **avoidable** violation (a soft impossibility is not a violation, 2.1.4), with one exception (rev 5, D4): in the **hostname** domain a partition with >= 2 seats **all on one node** is emitted whatever the mode and even when impossible, because that is an actual node-loss data-loss configuration |
| alert `FlarePlacementRedundancyUnknown` (new, rev 5) | warning, `for: 15m`: `partition_unknown_seats > 0` for a partition that has >= 1 other seat; the redundancy cannot be judged until the label (or the pod's node) is known |
| metric `flare_operator_placement_domain_unknown_pods{cluster,domain}`, alert `FlarePlacementDomainUnknown` (new, 2.1.3) | pods whose node lacks the declared key; warning after 15 min |
| alert `FlarePlacementRedundancyLost` (new) | **critical**, `for: 5m`: a raw violation (this table) **that the rebalance could not resolve within the bound**, or for which no valid placement exists, in (a) the **hostname** domain in **any mode** (all copies on one node is the data-loss configuration; D4, default decided by the user on 2026-12-12) or (b) a **`hard`** zone domain; **only for partitions with no unknown seat** (D6). Final expression in 8.8; the raw expression below is its conjunct |

The old single gauge `placement_min_distinct_nodes` (a minimum over *all*
partitions) is **dropped from this design**: a partition with one seat has
`r = 1` by definition and would make the cluster-wide minimum 1 no matter what
the multi-copy partitions look like, so no threshold on it can express "a
partition with >= 2 seats is all on one node". The per-partition series carry
the condition, and the multi-copy minimum is restricted by construction.

Raw violation (PromQL; since rev 3 this is a conjunct of the alert in 8.8, which
adds `flare_operator_placement_unresolved == 1`; the table below classifies the
raw violation, and "fires" means "fires once the rebalance has not resolved it"):

```
flare_operator_placement_partition_distinct_domains < 2
  and on (cluster, partition, domain)
flare_operator_placement_partition_seats >= 2
  and on (cluster, partition, domain)
flare_operator_placement_partition_unknown_seats == 0
```

The series exist only for declared non-`off` domains, so a single-zone cluster
with zone `off` cannot produce a zone violation: there is nothing to evaluate.
Rows of the table below are for `domain="node"`; the zone rows are the same
with `domain="zone"`, plus: **a zone with one observed value is no violation**
(`nd = 1`, 2.1.5: the operator then emits no `unresolved` series for it).

(`for: 5m` applies to the alert of 8.8.) The operator rebuilds both gauge families from scratch each
reconcile (a partition that disappears loses its series; no stale value keeps an
alert alive). Seats with an unknown node are excluded from both gauges, so a
Pending or just-started pod never produces `r = 1` by itself.

| Case (located seats of p, by node) | seats | `r(p)` | Alert? |
|---|---|---|---|
| positive: 2 seats, both on A (any hostname mode) | 2 | 1 | **fires** (D4) |
| positive: 3 seats, all on A (`replicas: 2`) | 3 | 1 | **fires** |
| positive: 3 seats on A, A, A while another partition is fine | 3 | 1 | **fires** for that partition only (`partition` label) |
| negative: single-copy partition on A (1 seat) | 1 | 1 | no (`seats >= 2` fails). The removed cluster-wide min would have been 1 here |
| negative: empty partition (0 seats, e.g. all Down) | 0 | no series | no |
| negative: single-copy partition on A **and** a healthy 3-copy partition (A, B, C) | 1 / 3 | 1 / 3 | no; with a cluster-wide min the healthy partition is also "1" and a real clash elsewhere would be masked or confused |
| negative: 3 seats on A, A, B | 3 | 2 | no (critical); `PlacementRedundant=False NodeLossWouldDegrade`, warning class |
| negative: 2 seats, A and an unlocated (Pending) pod | 1 located, 1 unknown | 1 | no (`seats >= 2` fails; `unknown_seats = 1`); `RedundancyUnknown` warning after 15 min |
| negative (rev 5, D6): 3 seats, two located on A, A, one unlabelled/unlocated | 2 located, 1 unknown | 1 | **no**: the unknown copy may be on another node; `PlacementRedundant=Unknown SeatsUnlocated`, warning `RedundancyUnknown` after 15 min. Without `unknown_seats == 0` this row would page falsely |
| positive after the label arrives: the same 3 seats resolve to A, A, A | 3 | 1 | **fires** (no unknown seat; known seats prove it) |
| negative: same 3 seats resolve to A, A, B | 3 | 2 | no |
| negative: one of 3 seats Down, the other two on A and B | 2 | 2 | no |

Today `evaluate` reports only *avoidable* clashes (so a 3-copy partition on 2
nodes is silent). Keep that for the warning (no flapping while waiting for a
node), but the CRITICAL alert and the `partition_*` gauges use the **raw** state:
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
`minDomains` (D3, decided 2026-12-12: **added, default off**; = expected node
count) used when `hostnameSpread: hard`, so that a cluster with fewer nodes than
expected does not silently pack 4/2 (with `DoNotSchedule` the surplus pods stay
Pending instead; this trades availability for spread, so it is unset by default
and documented). Rendered into the constraint only when set; with
`hostnameSpread: soft` it is ignored (Kubernetes requires `DoNotSchedule` for
`minDomains`), and the chart fails the render if it is set with `soft`. Chart
render tests: unset renders no `minDomains`; set + hard renders it; set + soft
fails.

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
  (`assignSeats ... [] = current behaviour`, and the same with every domain
  `off`, to be proved like `preferNodeFreePartitions_blind`).
- A promotion is never changed to satisfy placement: a failover successor that
  is less spread but the only one eligible is taken; a handover waits for its
  accepted successor rather than a spread one.
- A rebalance step (section 8) is a choice among existing safe operations
  (ordered handover, slave swap), each still passing its own gate at execution
  time; R3, lossless handover and `minCopies` are never loosened, and a step is
  skipped, never forced, while any gate is closed.

## 8. Automatic rebalance (rev 3)

Everything in this section acts on **declared** domains only (2.1): `Phi` has a
component for a domain exactly when its mode is not `off`, with the ranking of
2.1.4; a `soft` domain is rebalanced only when a strictly better layout exists
(avoidable), a `hard` one likewise and is additionally alarmed when it cannot be
(8.8).

A layout that arises from failures (node loss then return) is not fixed by the
preference alone: copies stay where they are. User decision D1 (2026-12-12):
the operator **may swap masters and slaves automatically**, but swaps must not
loop, must be planned, and the placement must converge. This section replaces
the rev-2 "cheap rebalance behind a flag" (there is no `placement.rebalance`
behaviour flag any more; only the caps in 8.6 are tunable, plus the stop switch
in 8.5).

The rebalance is **a planner over safe operations that already exist**. It
invents no new way to change a pod. Everything it does is one of:

- **(a) master move**: an ordered handover to a slave that already holds the
  copy (`Handovers`, lossless, no data moved);
- **(b) slave swap**: two Active slaves of different partitions exchange
  partitions, i.e. each is re-seated and rebuilt (the existing
  `applyZoneRepairSwap` shape, two rebuilds).

### 8.1 Cheap (the only moves ever planned)

A move is planned only if all of the following hold in the observed state:

1. steady state: no Prepare node, no handover / node move / repair in flight,
   no drain, no rolling update (8.7);
2. every partition touched keeps at least `minCopies` copies and **at least 2
   other Active in-sync copies** (master + one slave) during the move;
3. (b) only: the data to reconstruct is within `placement.rebalanceMaxBytes`
   (default: estimated under 5 min on the measured copy rate; unknown size =
   not cheap);
4. at most one rebuild in flight per cluster (8.4).

Anything else is not planned: it is reported (conditions and alert, section 5)
and waits.

### 8.2 Potential function and convergence

State `S` is the set of seats (pod, partition, role) with the pods' nodes and
zones. Define

```
Phi(S) = ( C(S), Z(S), M(S) )        -- compared lexicographically, each in Nat
C = sum_p ( seats(p) - distinct_nodes(p) )        node clashes (durability)
Z = sum_p ( min(seats(p), nz) - distinct_zones(p) )   zone shortfall (2.1.5)
M = (#partitions with a located master) - (distinct nodes holding a master)
```

(Rev 4: `Phi` is built from the declared domains only, in the rank of 2.1.4. The
display order `(C, Z, M)` is the common case hostname > zone. A component of an
`off` domain is the constant 0 and is not computed; with every domain `off`,
`Phi = (0)` and the plan is empty. Locations unknown for a domain contribute 0
to its component (2.1.3). Each of the proofs below holds componentwise for any
fixed ranking, because they use only that the order is a finite lexicographic
one.)

(`C`, `Z`, `M` are exactly the three cost levels of 4.1, evaluated on the whole
state; the min-cost flow of 4.1 on all seats gives `Phi_min`.) `Phi` is
bounded below by `(0,0,0)` and above by `(Cmax, Zmax, Mmax)` for a given
cluster, so the order on its values is a finite well-order of length at most
`(Cmax+1)(Zmax+1)(Mmax+1)`.

**Rule 1 (strict decrease).** A *chain* (below) is executed only if
`Phi(S after) < Phi(S before)` strictly. A lateral move (equal `Phi`) is never
planned, even if the new layout "looks nicer"; the tie-break of level 0 in 4.1
is used to choose among equal moves, never to justify one.

**Chain.** One handover is a chain of length 1. A single slave swap is a chain
of length 1. Some improvements need a rotation (3 pods p->q->r->p) or a master
path (p moves to a node that already hosts a master only because q moves on):
each step alone is lateral, the whole is strictly decreasing. A chain is
therefore a short ordered list of steps (at most `placement.maxChain`, default
3 steps) that is decided and recorded as one unit: `Phi` must strictly decrease
between chain boundaries, and a started chain is completed forward before
anything else (8.4). Every step of a chain is individually safe (8.1); only the
*value* of `Phi` inside a chain may be lateral.

**Theorem 1 (termination).** Between two external events (a pod or node state
change, a new seat), the rebalance executes finitely many chains.
*Proof.* Each executed chain strictly decreases `Phi` (Rule 1); `Phi` takes
values in a finite well-ordered set; each chain has at most `maxChain` steps. So
the number of executed steps is at most `maxChain * (Cmax+1)(Zmax+1)(Mmax+1)`.
Within the sequence no state repeats (a repeat would need an increase), hence no
move is undone and nothing oscillates. QED.

**Theorem 2 (the target is reached when reachable).** Let `sigma*` be the unique
minimum of the lexicographic min-cost flow of 4.1 over the whole state with the
masters fixed (copy phase) and `sigma` the current seating. The difference
`sigma* - sigma` is a flow that decomposes into cycles `C_1..C_k` (each cycle
re-seats the pods on it; a cycle of length 2 is a swap). Then:
(i) every cycle has cost `<= 0`. Reason: `sigma* - C_j` is also feasible (drop
one cycle of the optimal flow), so optimality of `sigma*` gives
`cost(C_j) <= 0` (the arcs of the cost network are linear, convex gadgets fill
the cheap arc first, so the layout cost `Phi` of a layout never exceeds the
linear cost of any flow that represents it);
(ii) applying a cycle with negative cost strictly decreases `Phi`
(`Phi(sigma + C) <= Phi(sigma) + cost(C) < Phi(sigma)`), so each such cycle is
a legal chain by Rule 1; cycles of cost 0 are skipped;
(iii) after all negative cycles are applied, `Phi = Phi(sigma*) = Phi_min`,
because `Phi(sigma*) = Phi(sigma) + sum cost(C_j)` and the zero cycles add 0.
So **if every negative cycle has length <= `maxChain` and passes 8.1, the
rebalance ends exactly at the optimum value `Phi_min`** (not necessarily at the
same seats as `sigma*`: zero-cost differences, i.e. the level-0 tie-break, are
not worth a rebuild and are never moved). The master phase is the same argument
on the partition-to-node master choice (paths instead of cycles, executed from
the sink end so that only the last handover is strict; a chain). If a needed
cycle is longer than `maxChain`, or fails 8.1, the layout is a local optimum:
that is the "could not be resolved" state of 8.8, reported, not forced.

*Limit stated honestly:* the copy phase never changes a master's seat. A clash
that involves a master pod and cannot be removed by re-seating slaves alone is
left to the alert. (Possible extension, not in this revision: a handover first
makes the clashing copy a slave.)

**Phases.** Plan order is fixed: first copy phase (`C`, `Z` levels, slave swaps),
then master phase (`M` level, handovers). A handover changes neither `C` nor
`Z`; a slave swap changes no master. So the lexicographic order is respected
by phase order.

### 8.3 No oscillation, determinism, hysteresis

1. **Never undo.** Within one run Theorem 1 gives it. Across runs (an external
   event raised `Phi` in between), the operator keeps the last `H` executed
   chains (default 16) in `status.placementPlan.history` with the state digest
   before each; a candidate chain whose result digest equals one of them is
   rejected (tabu). A rejection makes the layout "unresolved" (8.8) instead of
   a ping-pong.
2. **Deterministic.** The plan is a pure function of the observed state: the
   unique optimum of 4.1 (level-0 tie-break), cycles decomposed in a fixed order
   (by least pod key), chains ordered by `(Phi gain desc, bytes asc, first pod
   key)`. Two leaders given the same state compute the same plan; the input is
   sorted before use, so the pod listing order does not matter.
3. **Hysteresis (act on stable observations only).** The planner input is
   digested (seats, pod -> node, pod Ready, node Ready/cordon, in-flight
   operations). A plan is computed, and a chain started, only when the digest
   has been **identical for `placement.stablePasses` consecutive passes**
   (default 5) **and** at least `placement.stableSeconds` (default 300 s). Any
   change resets the counter. After each completed chain the same stability is
   required again, plus a cool-down `placement.cooldownSeconds` (default 600 s).
   Pods restarting or a node flapping NotReady/Ready therefore keep resetting
   the counter and produce **no move**; the rebalance does not chase them.
4. **Plan validity.** Before each step the operator compares the observed state
   with the state the plan expects. Mismatch = the plan is discarded (not
   repaired), the counter restarts, and a new plan is computed from a stable
   state. Discards are counted: more than `placement.maxDiscards` (default 3)
   within one hour backs the rebalance off exponentially (up to 6 h) and marks
   the layout unresolved (8.8).

### 8.4 A plan, one move at a time

The operator computes the plan (ordered list of chains, each a list of steps),
publishes it, and executes **one step at a time**:

- a step starts only when the previous one is complete (pod Active, copy in
  sync, no Prepare) and the cluster is steady (8.1, 8.3);
- **one rebuild in flight per cluster**; between chains a cool-down (8.3);
- the plan recorded in the CR (8.5) names the **step in progress**; a started
  chain is finished forward (an abandoned half-chain would leave a lateral
  state with no strict decrease, and replanning from it could pick the
  inverse);
- any safety condition closing (8.1 condition fails, minCopies at risk, a node
  guard refusal, breaker tripped, drain/rolling starting) **stops** execution at
  a step boundary (a rebuild already running is left to finish; it is a normal
  repair). When the conditions hold again and the observed state matches the
  plan's expectation, execution **resumes** from the recorded step; otherwise
  the plan is discarded (8.3.4);
- a step is never forced: each move is one of the safe operations, taken only
  if its own gate (R3, lossless handover, `minCopies`) accepts it at that time.
  A refusal leaves the plan waiting, not retrying in a loop (backoff per step,
  exponential, 10 min to 2 h).

**Leader change.** The plan, its cursor and its history live in the FlareCluster
status (8.5), not in operator memory. A new leader reads it and, per step,
decides from the *observed* state: state equals the step's "before" (not yet
started: start it), "after" (done: advance the cursor), or the step's in-flight
marker (a Prepare / handover that exists in the node map: wait). Anything else
is a mismatch (discard). The node map stays the authority; the plan is advisory
and cannot double-apply a move (the "started" mark is written before the action
and every operation it triggers is idempotent on observed state).

### 8.5 What the operator sees, and how to pause

- `status.placementPlan`:
  `{ id, digest, phiBefore, phiTarget, phase, steps: [{ chain, kind, pods,
  partitions, bytes, expectedPhi, state: pending|started|done }], cursor,
  startedAt, history[H], discards, unresolved: { reason, since } }`.
- Condition `PlacementRebalance`: `Idle`, `Planned` (computed, notice period),
  `Executing`, `Waiting` (reason: unstable input, cool-down, a gate, a drain),
  `Paused`, `Unresolved`.
- Events (kubectl describe): `PlacementPlanComputed` (with `Phi` before/target,
  number of chains, total bytes), `PlacementStepStarted`,
  `PlacementStepCompleted`, `PlacementPlanDiscarded`, `PlacementPlanPaused`.
- **Notice before the first move:** a plan is published as `Planned` and no
  step starts for `placement.planNoticeSeconds` (default 300 s) after
  publication, so a person can read it and pause.
- **Pause / resume.** The repo has no placement-specific pause. `spec.paused`
  freezes migration phases only and the circuit breaker is a failover
  mechanism; neither is reused (different meaning, wrong blast radius).
  Proposal: the annotation `flare.gree.net/placement-rebalance-paused:
  "<reason>"` on the FlareCluster (`kubectl annotate flarecluster NAME
  flare.gree.net/placement-rebalance-paused=maintenance`; remove with
  `...paused-`). It is a stop switch, not a behaviour flag: it never enables
  anything, and the default (absent) is the designed behaviour. While present,
  the operator starts no step; a step already running finishes (its pod is
  mid-rebuild and cannot be abandoned safely); `PlacementRebalance=Paused` and
  the Event are shown; the annotation value is copied into the condition. The
  alert of 5 is **not** silenced by a pause (8.8). Documented in RUNBOOK
  (placement-rebalance).

### 8.6 Caps (chart values, defaults chosen to be conservative)

`placement.rebalanceMaxBytes`, `placement.maxChain` (3), `placement.stablePasses`
(5), `placement.stableSeconds` (300), `placement.cooldownSeconds` (600),
`placement.planNoticeSeconds` (300), `placement.maxDiscards` (3),
`placement.resolveBoundSeconds` (1800, 8.8), optional `placement.window` (low-load
window; outside it nothing starts, existing plans stay `Waiting`). None of
them disables the rebalance; setting `rebalanceMaxBytes: 0` makes every swap
"not cheap" and so leaves only handovers, which is an operator's explicit
choice, shown in the condition.

### 8.7 Interaction with drains, cordon moves and rolling updates

The rebalance **pauses** (starts nothing, keeps its plan `Waiting`, resets the
stability counter) while any of these is true:

- a node move (cordon) or `NodeMove` is in flight, or any node hosting flared
  pods is cordoned / draining / NotReady;
- a StatefulSet rolling update, an operator-driven roll (`spec.paused`-style
  phases, migration) or a chart upgrade is in progress;
- a handover, repair, Prepare node or failover is open;
- the circuit breaker is tripped or the cluster is `EmergencyPaused`.

These mechanisms win: they never wait for the rebalance, and the rebalance never
starts a pod deletion or cordon move itself (the scheduler decides where a
deleted pod lands; section 6). When they end, the stable-pass counter starts
from zero, then the plan is validated (8.3.4) or recomputed. A drain naturally
changes the layout; the rebalance then optimises the layout that the drain and
the return produced, once stable.

### 8.8 Unresolved placement and the CRITICAL alert (D2)

The rebalance cannot always converge. The layout is **unresolved** (reason in
`status.placementPlan.unresolved`) when:

- `NoValidPlacement`: no assignment avoids the violation (fewer nodes than
  copies, section 4.2 does not apply; or fewer observed zones than needed);
  nothing to plan. Raised for `hard` domains, and for the hostname domain in any
  mode when the partition has all its seats on one node (D4); for other `soft`
  cases it is not a violation and is silent (2.1.4);
- `LocalOptimum`: the only improving chains are longer than `maxChain` or are
  not cheap (8.1) or are rejected as undo (8.3.1);
- `Halted`: the plan was discarded more than `maxDiscards` times (inputs keep
  changing) or a step keeps being refused;
- `BoundExceeded`: a raw violation (below) has lasted longer than
  `placement.resolveBoundSeconds` since the **last stable observation or the end
  of the last drain/rolling/move** (the clock does not run while 8.7 holds, with
  a ceiling of 6 h), whatever the reason, including `Paused`.

Alert `FlarePlacementRedundancyLost` stays **critical** but its meaning changes
(D2, rev 5): *a partition with >= 2 located seats, **no unknown seat**, all in
one value of (a) the **hostname** domain in **any mode** (an actual node-loss
data-loss configuration) or (b) a **`hard`** zone domain, that the automatic
rebalance could not resolve within the bound, or for which no valid placement
exists.* `soft` only decides whether "preference not yet resolved" (avoidable
violation, or `r >= 2` but not ideal) is a warning: `FlarePlacementNotSpread`
covers it and a `soft` zone never pages. (Consequence worth knowing: with the
chart default `hostnameSpread: soft` a default install does page when every copy
of a partition is on one node and the rebalance cannot fix it, which is the
intent; rev 4 would not have. D4 was decided by the user on 2026-12-12.) A
partition with an unknown seat is judged **Unknown**, never critical (D6, 2.1.3).
A fixable violation under a running or noticed plan does not page.
The operator exports a new gauge
`flare_operator_placement_unresolved{cluster,partition,domain,mode,reason}` (1 for the
partitions that meet both the raw violation and an unresolved reason; series
rebuilt every reconcile). Final expression (the rev-2 raw conditions remain
as conjuncts, so the table of section 5 still holds for the violation part):

```
(
    flare_operator_placement_unresolved{domain="node"} == 1
  or
    flare_operator_placement_unresolved{domain!="node", mode="hard"} == 1
)
  and on (cluster, partition, domain) flare_operator_placement_partition_distinct_domains < 2
  and on (cluster, partition, domain) flare_operator_placement_partition_seats >= 2
  and on (cluster, partition, domain) flare_operator_placement_partition_unknown_seats == 0
```

with `for: 5m`. The runbook (placement-rebalance) lists the reason values and
the action: `NoValidPlacement` add / restore a node; `LocalOptimum` / `Halted`
read the plan and Events, pause if needed, fix by hand (cordon move);
`BoundExceeded` + `Paused`: resume. The warning `FlarePlacementNotSpread`
stays for avoidable clashes still being worked on, and `FlarePlacementRedundancyUnknown`
points at a missing label or an unlocated pod (fix the label; the critical is
re-evaluated once every seat is located).

Exports: `flare_operator_placement_rebalance_state{cluster,state}`,
`..._plan_steps_total`, `..._steps_done_total`, `..._discards_total`.

### 8.9 Implementation notes (part 2: the rebalance, as built)

The rebalance is `StateMachine/Rebalance.lean` (pure) wired in `Main.lean`
(`runPlacementRebalance`). Where it is narrower than 8.1-8.8, deliberately:

- **A move is a chain of length 1 of two kinds**: *seat* (a spare proxy on a
  better node is seated as one more slave; once Active and verified in sync the
  colocated slave is demoted to a proxy: c + 1 copies in between, never below c,
  no data thrown away before the new copy is in) and *handover* (the existing
  ordered lossless handover). The two-rebuild *swap* of 8.0(b) is not used: it
  takes a copy of two partitions below their count while they rebuild. The price
  is that a slave move needs a **spare proxy** on the better node (a pod beyond
  partitions x replicas); without one the layout is a `LocalOptimum`. Rotations
  (`maxChain` > 1) are not built; Theorem 2's "reaches Phi_min" holds for what
  single moves reach, and the rest is reported as `LocalOptimum`, never forced.
- **Φ** is exactly 8.2 in the declared rank (a list: the declared domains, hard
  above soft, hostname above zone, then M when the hostname domain is declared).
  The planner takes the best strictly improving move (lowest Φ after, ties by the
  move's key), so it does not depend on the order of the pods.
  `UnitTestsRebalance` proves, over every layout of 3 nodes x 2 pods with 2
  partitions (2,815 layouts x 4 declarations) and 300 seeded 4 x 2 x 3 layouts,
  that Φ strictly decreases at every move, that no layout repeats, that every
  partition keeps its copies before, during and after a move, that a run ends at a
  fixpoint, and that the plan is independent of the order of the pods.
- **The record** is `status.placementPlan` (JSON, written by compare-and-swap
  BEFORE the action; the action is idempotent on the observed layout). Each pass
  reads it with the layout: a step is `pending` (before: start it), `started` /
  `seated` (in flight: wait, or ask again if the layout shows the request was
  lost), or the layout shows its "after" (done); anything else abandons the plan
  (`discards`). More than `maxDiscards` an hour, a move past `moveTimeoutSeconds`
  halt it for `haltBackoffSeconds`. The undo check keeps the layouts that
  executed moves left (`history`) and cuts a plan before a move that would return
  to one.
- **Gates (8.7)** are computed by the operator each pass: a cordoned node with a
  flared pod, an unfinished cordon move, a rolling update (pods off the update
  revision), the circuit breaker, an unloaded handover ledger, any handover /
  replica repair / held pod, and, in the planner itself, any copy that is not
  Active. The stability of the input (`stablePasses`, `stableSeconds`) and the
  notice period are applied before a plan is made and before the first move.
- **Not built**: `rebalanceMaxBytes` (a slave move is a rebuild of one copy while
  the old one still serves; the cost cap is the one rebuild in flight and the
  move timeout), `placement.window`, exponential per-step backoff (a refusal is
  asked again on the next pass; the move timeout bounds it).
- **Unresolved reasons**: `NoValidPlacement` (nothing to plan) is decided where it
  was; `LocalOptimum`, `Halted`, `BoundExceeded` come from the record. A
  violation under a noticed, running or waiting plan inside its bound has no
  `unresolved` series, so it does not page. The warning
  `FlarePlacementRebalanceUnresolved` (30 min) shows a stop without paging; the
  critical stays D4's.

## 9. Decisions

Recorded by the user on 2026-12-12:

- **D1: decided.** Automatic master/slave swaps are allowed, provided they do
  not loop, are planned, and the placement converges. Design: section 8.
  The rev-2 gate is lifted; the flag `placement.rebalance` is not introduced.
  Step 4 of section 11 may proceed once this revision is reviewed.
- **D2: decided.** The CRITICAL alert stays, repositioned as "violation that
  the automatic rebalance could not resolve within the bound, or no valid
  placement exists" (8.8).
- **D3: decided.** Add chart value `minDomains`, default off (section 6).

Requirement of 2026-12-12 (rev 4, not a choice among options): zone handling
is declared by configuration, not inferred from labels (2.1).

Choices made in rev 4 and rev 5, all decided by the user on 2026-12-12
(each stays cheap to change):

- **D4 (changed in rev 5 on review; decided by the user on 2026-12-12): an
  actual node-loss data-loss configuration is critical regardless of mode.**
  All copies of a multi-copy partition on one value of the declared hostname
  domain (and no unknown seat), unresolved after the bound or impossible, pages
  critical for `soft` and `hard` alike. `soft` only turns the *preference not yet
  resolved* (avoidable violation, or `r >= 2` but not ideal) into a warning;
  `hard` additionally pages for a zone and for impossibility of a non-loss
  violation. Reason: the goal is "do not put copies of a partition on one node"
  and "a node loss must not lose data"; the chart default for hostname is `soft`,
  so rev 4's "soft never pages" would leave a default install silent about the
  very state the feature exists to prevent. A single-AZ cluster on the defaults
  stays quiet (zone `soft` never pages, `nd = 1` has no shortfall). Alternative
  A (rev 4): `soft` never pages; requires `hostnameSpread: hard` to be stated as
  a production requirement and a default change. Alternative B: also page for
  `soft` zone repeats; rejected (a zone preference is not a data-loss state).
  Reversible: it is an alert expression and the `unresolved` emission rule, no
  data or CRD change.
- **D5 (decided by the user on 2026-12-12): a CR without the field uses the chart defaults (`soft` / `soft`)**, i.e.
  today's behaviour, instead of `off` (compatibility and transitions: table in
  2.1.2). Reason: an upgrade of the operator alone
  must not silently stop placement work; the single-zone noise is removed by
  counting against observed zones (2.1.5), and an explicit `""` (zone `off`) is
  the real fix.
- **D6 (decided by the user on 2026-12-12): missing label = unknown, with a condition, not an error and not
  `hard`-blocking** (2.1.3). Rev 5: a partition with **any** unknown seat has
  Unknown redundancy in that domain; critical is suppressed (via
  `partition_unknown_seats == 0` and no `unresolved` emission) and a warning
  `FlarePlacementRedundancyUnknown` is raised; critical only when the known
  seats are all the seats and prove colocation.

Sections 3-7 need no further decision.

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
  reports it, each `partition_distinct_domains{domain="node"}` series is 2 and the critical alert does not fire.
- Alert metrics (section 5 table, one test per row): positive (2 seats on A;
  3 seats on A; one bad partition among healthy ones gives the series only for
  that `partition`) and negative (single-copy partition; empty partition has no
  `distinct_domains` series; single-copy + healthy 3-copy; A,A,B; Pending
  seat excluded; one Down). Rev 5 rows: 2 seats on A + 1 unlocated seat gives
  `unknown_seats = 1` and **no** firing (promtool, also with the label arriving
  later: A, A, A fires after `for`, A, A, B does not); `unknown_seats` is 0 for
  fully located partitions and the alert still fires for them.
  `multicopy_min_distinct_domains` is absent with only
  single-copy partitions.
- Alert (8.8), promtool rule test (`promtool test rules`) on
  `placement_unresolved` + the two raw series: fires only when the raw violation
  holds **and** an unresolved reason is present for 5 m; does not fire for a
  raw violation with a running plan (no `unresolved` series), does not fire for
  an unresolved series whose partition is not a violation, and fires for
  `NoValidPlacement` and for `BoundExceeded` while `Paused`.
- **D4 modes (rev 5).** Hostname `soft`, `hard`: all copies of a 2-copy
  partition on one node and unresolved: critical fires in both (promtool, `for:
  5m`), `PlacementRedundant=False NodeLossWouldLoseData`; hostname `soft`, 3 seats
  on A, A, B: warning only in both modes; hostname `off`: no series, no alert;
  zone `soft` with all seats in one observed-multi zone: warning, never
  critical; zone `hard`: critical. A `soft` impossible case with `r >= 2` is
  silent; with `r = 1` and >= 2 seats it raises `NoValidPlacement` and fires.
- **D6 unknown seats (rev 5).** Property test over random layouts with random
  unknown seats: the critical expression fires for a partition only if
  `unknown_seats = 0`; `PlacementRedundant` is `Unknown SeatsUnlocated` exactly
  when some partition has an unknown seat and none is proven lost;
  `RedundancyUnknown` fires after 15 m and clears when the label arrives; no
  `unresolved` series for a partition with an unknown seat.
- Lexicographic optimality (brute force over small instances: enumerate all
  assignments of m <= 6 proxies and compare): minimal node clashes, then
  minimal zone repeats, then minimal master clashes, then the smallest
  (proxy order, seat order). Include an instance where a maximum clean matching
  exists in two forms, one zone-diverse and one not, and a Kuhn-only choice
  would pick the non-diverse one: `assignSeats` must pick the diverse one.
- Replan consistency: applying only the first assignment and replanning
  reproduces the tail of the previous plan, for random instances (seeded).
- Blindness: `nodes = []` gives the old result (theorem).
- Zone: 2 zones, key over all copies, node still dominant over zone (a
  zone-diverse layout with one node clash loses to a zone-poor layout with none).
- Stickiness: `current` seats never change.
- Safety: output seats are a subset of what the seating gate accepts; promotion
  functions unchanged (the existing `*_blind` and `*_mem` lemmas still hold).

Rebalance planner (8):
- **Termination, exhaustive.** Enumerate every state up to symmetry for
  `N <= 4` nodes, `P <= 3` partitions, `c <= 3`, up to 2 pods per node, 1 or 2
  zones, every choice of masters. For each, run the planner-executor model
  (`plan`, apply one chain, observe, replan) to a fixpoint and assert: (1)
  `Phi` strictly decreases at every chain boundary; (2) the run ends within the
  bound of Theorem 1; (3) no state digest repeats within the run.
- **Target reached.** With `maxChain = infinity` and 8.1 satisfied, the final
  `Phi` equals `Phi_min` of 4.1 on the same state (Theorem 2), for every state
  of the exhaustive set. With `maxChain = 2`, the cases that end above
  `Phi_min` are exactly those whose every improving cycle is longer than 2, and
  they report `LocalOptimum` (a rotation instance is included).
- **No undo.** For every executed chain in every run, the next states never
  contain the chain's inverse; the tabu check rejects an inverse injected into
  a candidate list after an external event raised `Phi`.
- **Determinism.** The same state gives byte-identical plans; shuffling the
  pod / seat input order does not change the plan; two simulated leaders on the
  same state agree on every step.
- **Lateral moves are never planned:** states with `Phi = Phi_min` produce an
  empty plan even when seats differ from `sigma*` (level-0 only).
- **Cheap conditions:** a swap is planned only under 8.1 (1)-(4); none when any
  fails (one test per condition); a chain never takes a partition below
  `minCopies` at any step.
- **Hysteresis (model-based).** An input trace that flaps (pod restart, node
  NotReady/Ready) with a period shorter than `stablePasses` yields no step over a
  long trace (property test, seeded traces); a trace that settles yields the plan
  after exactly `stablePasses` passes and `stableSeconds`.
- **Plan record and resume.** For a plan serialised to status and a restarted
  executor (leader change) at every cursor position and at every of
  before / in-flight / after states: no step is applied twice, none skipped; a
  mismatching state discards the plan; discards > `maxDiscards` back off and set
  `Halted`.
- **Pauses.** While any of the 8.7 conditions or the pause annotation holds, no
  step starts (one test per condition); a running step is not abandoned; the
  alert-side `BoundExceeded` clock stops during 8.7 and runs while `Paused`.
- **Rate limit.** At most one rebuild in flight; cool-down respected between
  chains.

Declared domains (2.1, rev 4):
- **Single-zone config produces no zone work.** Declaration `[hostname hard,
  zone off]` with nodes labelled `zone=a` / `zone=b` / `zone=c` (labels exist,
  but are not declared): the assignment, `Phi`, the plan and the metrics are
  identical to those of a zone-less cluster; no zone series, no
  `FlarePlacementNotSpread` / `RedundancyLost` for zones, no
  `PlacementDomainsMismatch`; the log "every copy of partition N is in one
  zone" is not emitted even when every copy of a partition is in one zone
  (property test over random layouts: output equals that of the same layout with
  zone labels removed). A single-zone cluster on the defaults (`zone soft`, all
  nodes `zone=a`): `nd = 1`, shortfall 0, no move, no alert, no WARNING.
- **Multi-zone config spreads.** `[hostname hard, zone soft]` and `[hostname
  soft, zone hard]`, 2 zones: `assignSeats` spreads copies over all zones where a
  node-clean layout allows (the zone-diverse maximum-matching case of the
  lexicographic test), the rebalance plans a zone swap for a layout with
  a zone repeat that a cycle fixes, and reaches `Phi_min`; with zone `hard` the
  critical alert fires for "all seats of partition 0 in one zone" only when no
  fixing plan exists or after the bound, with zone `soft` only the warning.
- **Declared hostname-only.** `[hostname hard]` with no zone entry and with
  `[hostname hard, zone off]` are the same declaration: no zone component in
  `Phi`, no zone series. `[hostname off, zone soft]`: no node level, no `M`, no
  node series.
- **Ranking.** `[hostname soft, zone hard]`: a zone-diverse layout with one node
  clash beats a zone-poor layout with none (hard above soft); with the modes
  swapped the result inverts. Equal modes: hostname above zone.
- **hard vs soft.** An impossible violation (1 node, c = 2; 1 zone with
  zone `hard`) raises `NoValidPlacement` and the critical alert for `hard` and is
  silent for `soft`; an avoidable violation is planned for both; a `soft`
  violation never raises the critical alert even when unresolved (promtool).
  The seating step still seats (never blocks) in every mode.
- **Missing labels.** A declared zone with a subset of nodes lacking the label:
  those pods are neutral (arcs 0, excluded from series, no chain relies on them),
  `PlacementDomainsKnown=False LabelMissing`, `domain_unknown_pods > 0`, the
  warning after 15 min; node-level moves for the same cluster are still planned.
  All nodes lacking the label: no zone move at all, same condition. Compare with
  the zone domain `off`: no condition (nothing was declared).
- **Defaults and mapping.** Absent `placement` = `[hostname soft, zone soft]` with
  origin `defaulted`; `Phi` and the plan equal those of the explicit equivalent.
  Chart render tests for the 3 x 3 matrix of `zoneSpread` x `hostnameSpread`
  (`""`, `soft`, `hard`): a topology constraint exists iff the mode is not `off`,
  its `whenUnsatisfiable` is `DoNotSchedule` iff `hard`, and the rendered
  `failureDomains` equals the same values (the two come from one helper); an
  unknown value fails the render. Drift: a hand-edited template with the zone
  constraint removed but zone `hard` declared yields `PlacementDomainsMismatch`
  and the operator still follows the declaration.
- **Compatibility and transitions (rev 5, 2.1.2).** One test per row of both
  tables: no-field CR gives the defaulted list, origin `defaulted`, no mismatch
  condition; chart zone `""` renders zone `off`; the transitions
  (`defaulted -> explicit` equal `Phi`; `soft -> off` discards a zone plan and
  clears zone series; `off -> soft` in a single AZ yields no work; `soft -> hard`
  restarts the bound clock; `hard -> soft` resolves a zone critical but not a
  hostname data-loss critical; hostname `-> off` removes the node series), all
  with no pod or data change by the operator.
- Existing-cluster compatibility: the pre-rev-4 unit tests (no declaration) pass
  unchanged under the defaults.

### kind E2E (extends `E2E/Tests/NodePlacementSpread.lean`, 3 workers x 2 pods)

- **Assignment:** at first seating and after each event, every node holds one
  copy of each partition (verdict from pods' `spec.nodeName` and the node map,
  independent of the operator, as today). Add: staggered pod start (hold one
  pod's scheduling) so seating order differs from ordinal order.
- **Node drain / failure:** cordon + drain one worker (both pods leave): each
  partition keeps >= 2 of 3 copies on distinct nodes, no write loss, and
  `PlacementRedundant` stays True; with the node returned the pods are seated
  without a clash. The rebalance does nothing while the drain runs (8.7). Then
  take the node out for good (taint): 6 pods on 2 nodes (3/3): every partition
  has copies on 2 nodes, `PlacementSpread` reports `unavoidable`, the warning
  is raised, and the critical alert fires with reason `NoValidPlacement` only
  when a partition has all its seats on one node; the cluster still serves.
- **Converge from a clashed placement:** force a clash (pre-seat two copies of
  one partition on one worker by deleting pods in a chosen order with a held
  scheduler). Assert: `status.placementPlan` appears (`Planned`, notice
  period) before any move; the plan executes one step at a time (observed
  rebuild count never > 1 in flight); no partition is below `minCopies` during
  it; masters move by handover without rebuild; `Phi` reaches `(0,0,0)` (verdict
  from pods and node map); after convergence **no further moves occur for a
  window of 10 x `stableSeconds`** (no new plan, history length unchanged).
- **Flapping does not loop:** while a clash is planned, flap a node
  (`kubectl cordon/uncordon` or stop/start kubelet) and restart pods with a
  period shorter than `stableSeconds`: no step starts and no plan is
  discarded in a loop; stop the flapping and the plan executes and converges.
- **Pause:** annotate `placement-rebalance-paused`: no step starts, a running
  step finishes, condition `Paused`; remove: it resumes from the recorded
  cursor. Kill the operator leader mid-plan: the new leader resumes without
  repeating or skipping a step.
- A rebalance never runs while a handover/move is in flight or a copy is
  Prepare.
- **Declared domains** (workers are labelled `topology.kubernetes.io/zone`
  by the test, since kind has none):
  - single zone: all 3 workers `zone=a`, chart `zoneSpread: ""`: forced clashes
    are fixed over nodes only; no zone plan, series or alert; the operator log
    has no "every copy ... in one zone" line;
  - multi-zone: workers in zones `a`, `a`, `b`, `zoneSpread: soft` / `hard`:
    copies end spread over both zones where nodes allow, `Phi` reaches its
    minimum, no loop (10 x `stableSeconds` quiet);
  - hostname-only: `zoneSpread: ""` with zone labels present: zone differences
    are ignored (a zone-poor but node-clean layout is left alone);
  - missing label: zone declared `soft` and one worker unlabelled:
    `PlacementDomainsKnown=False`, no move based on that worker, nothing else
    stops; a partition with a copy on that worker is `Unknown` and cannot raise
    the critical alert (rev 5);
  - node-loss critical in `soft`: hostname `soft`, force all copies of one
    partition on one worker with the others unschedulable: the critical alert
    fires (D4); with `hard` also.

## 11. Implementation order (after review)

1. `assignSeats` (pure) + unit tests + blindness theorem; wire into seating
   behind the existing behaviour for `nodes = []`.
1b. Declared domains (2.1): CRD field `placement.failureDomains`, chart helper
   and its render tests, the operator reading the declaration, the defaulting
   rule, the zone gate on `partitionsInSingleZone` / `findZoneRepairSwap` / the
   log. Small and independent; it can ship before `assignSeats` and already
   removes the single-zone log noise.
2. `PlacementRedundant` condition, per-partition metrics, `placement_unresolved`
   and the alert (D2, 8.8).
3. kind E2E additions for assignment and drain.
4. Rebalance (D1 decided): `Phi` and the planner as pure functions with the
   exhaustive tests (termination, target, no-undo, determinism) **before** any
   executor; then status plan record + conditions + Events (read-only, plan
   published but not executed); then the executor, the pause annotation and
   the 8.7 gates; then the E2E. The planner-only step can ship first and gives
   the operator the plan visibility before anything is executed.
5. `minDomains` chart value (D3), unset by default, documented.

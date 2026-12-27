# Design: a cordon move reserves its destination capacity, so the cluster autoscaler adds a node

**Revision 3** (review of 911d01ef). Changes against revision 2. **P1**: the placement check of `P'` never
substitutes the old pod `P` for an unreadable StatefulSet template; an unreadable template, or an unknown revision used
to build `P'`, is `unverified` (old pod kept, Event + metric), at both check points (before `pending` and right before
`released`), with negative cases in unit and E2E (§4.6, §8, §11, §12). **P2**: the "nodes added" cap is renamed and
defined as a cap on reservation **requests**, consumed by a CAS on the record **before** `R` is created; a resumed
attempt is not counted twice; the history of the window is kept in the record; the real bound on nodes is the pool's
maximum size, a separate limit; `nodesSeen` is removed (§3, §4.4, §5, §8, §10, §11, §12, §14). Everything the
reviewer accepted (§4.4, §14 Q1–Q6) is kept.

**Revision 2** (review of 70fa414f). Changes against revision 1: the placement of the recreated pod `P'` is evaluated
before `released`, including hard topology spread with `P'` itself added (§4.6, new; review finding P1); a `P'` that is
already bound wrongly is not retried, an unbound `P'` is its own demand and gets no second reservation, a leader stop
is no longer claimed to give a one-pass overlap, and the cap on reservations is separated from a cap on nodes added
(§4.4, §5, §6; P2); the review questions are decided (§14); the node-capacity precondition is its own section (§10.1).

Issue `flare-cordon-autoscale-reservation` (rc83). **Design only: no product code is changed by this document.** The
reviewer confirms the design before anything is implemented.

Base: `origin/feature/lossless-switch` at `a8fcf0a7` (rc82). Everything below names the code it builds on
(`flare_operator/FlareOperator/...`); every number that is not read from the code or from the facts in §10 is a
proposal, not a measurement.

## 0. Summary

* Today a cordon move whose pod has **no spare node** is `blocked` by `planMove` (`StateMachine/NodeMove.lean`,
  `Choice.blocked`): nothing is changed, the old pod keeps serving, the plan is made again every pass, and the
  operator waits for a human to add a node (Event `FlareCordonMoveBlocked`, `NoSpareNode` in the readiness check).
* New: when that block is **only a lack of capacity** (a fresh node of the source node's own shape would take the
  pod), and the switch is on, the operator creates one **reservation Pod** that looks, to the scheduler and the
  cluster autoscaler (CA), like the pod that is to move (requests, zone of the volume, tolerations, node
  selector/affinity) but mounts nothing and is selected by nothing. The CA sees an unschedulable pod and adds a
  node. When the node is Ready and the reservation is running on it, the move is planned again **counting the
  reservation as free room for this pod only**, and then proceeds exactly as today (handover, proxy, unserved,
  release, delete). **A running reservation is not proof that the recreated pod `P'` can be placed**: before
  `released` the operator evaluates every `DoNotSchedule` constraint (hard topology spread, required anti-affinity,
  the rest) for `P'` itself on the candidate node (§4.6), and keeps the old pod, with an Event and a metric, when a
  constraint kind is not modelled. The reservation is deleted at the moment the recreated pod exists and needs the
  room.
* The old pod is never touched until the room exists: the reservation phase happens **before** `pending`, in the
  place where the move is `blocked` today. No new state is added to a running move except a link to its
  reservation and a guard on the unschedulable→reseed switch.
* Off by default. Bounded (caps, timeout, bounded re-tries). Reservation records are in `status.nodeMoves`
  (CAS-written like the moves), so a restart or a leader change adopts or deletes them.

## 1. Where it builds on existing code

| what | where | use |
|---|---|---|
| The plan, made before anything is changed | `planMove`, `MovePlan`, `Choice.blocked`, `MovePlan.candidates` | the trigger and the re-check |
| Why a node cannot take a pod | `nodeReject` = `nodeOnlyReject` (Ready, cordon, taints, nodeSelector, required nodeAffinity) + `nodePodReject` (free cpu / memory, pod count, required podAntiAffinity) | the exact classification of "lack of capacity" |
| The readiness check (`NoSpareNode`, message "N node(s) without the free cpu the pod requests") | `StateMachine/MoveReadiness.lean` `podFindings` / `readiness` | text only; the trigger does not use the condition |
| The plan's pod facts (`PodFact`) | `Bridge.readPodFact`, `planMoveCore` | extended with topology spread and the flared labels for the `P'` check (§4.6) |
| Starting a move, one at a time; blocked candidates are reported and skipped | `NodeMove.next`, `Ledger.active`, `Blocked` | the reservation is requested for the candidate `next` would start next |
| Recreated pod Unschedulable (`unschedMs`), switch to reseed after `unschedSwitchMs` | `step` (resyncing), `Move.cannotPlace`, `Main.lean` ~478, ~517 | guard (§4.5) |
| The record, CAS-written before an action, restart/leader safe | `Ledger`, `Bridge.casNodeMoves`, `runNodeMoves` in `Main.lean` | the reservation record |
| Pod listing used by the operator | `Bridge.flaredPodsPath` = `labelSelector app=flare,cluster=<cr>`; the placed-pod pages use no label (`livePodSelector`: not Succeeded/Failed) | the reservation must not match the first and must be seen by the second |
| Config from chart values by environment | `nodeReplacementCfg` (`FLARE_NODE_REPLACEMENT_*`), chart `deployment.yaml` | the switch and the numbers |
| Metrics / alerts | `Metrics/Prometheus.lean`, `templates/prometheusrule.yaml` (`cordon_move_blocked`, `cordon_move_cannot_place`, ...) | new gauges, new alert |

Two facts from the code that shape the design:

1. **A blocked candidate has no `Move`.** `next` only returns `Blocked` entries for it. The reservation therefore
   needs its own record (§3), keyed by the pod and its UID, not a field of a move.
2. **`hostnameSpread` is a `topologySpreadConstraints` entry** (`templates/flare-cluster.yaml`, `whenUnsatisfiable`
   `DoNotSchedule` for `hard`), not a `podAntiAffinity`. `PodFact` models required `podAntiAffinity` only; today's plan
   does not model topology spread. In the production pool the rejection that the plan sees is memory (and cpu), not
   spread. **Revision 1 left this as an out-of-scope gap; it is not**: the reservation `R` does not carry the flared
   labels, so `R` is invisible to the spread count, while `P'` carries them and counts itself. `R` Running on a node
   therefore proves nothing about `P'` on that node (§4.6 closes this before `released`).

## 2. Trigger (exact)

A reservation is **requested** for a candidate `c` (a flared pod on a cordoned node) in a pass when **all** hold:

1. `reserveCapacity` is on (§7) and `nodeReplacement.enabled` is on.
2. `c` is the candidate `next` would start next: it is movable, no move is `active`, and `startBlock` (minCopies /
   real copies) and, for a master, the successor check pass. We never buy a node for a move that could not start
   for another reason. (So at most one candidate asks at a time; this is also the in-flight bound, §5.)
3. `planMove` (the real nodes, the pod's own volumes) returns `.blocked`, **and** the blocked reason is capacity
   only. Capacity-only is decided by a **virtual node**:
   * `vnode` = the pod's current node, as read, with `unschedulable := false`, with **no pods** on it, the same
     labels / taints / allocatable. (A new node of the pool the pod is on has the same shape; the CA's node group
     template is the same idea.)
   * `planMove (nodes ++ [vnode]) c placed vols` must not be `.blocked` and its candidates must contain `vnode`.
     This runs `nodeReject` (taints, nodeSelector, required nodeAffinity, free requests, pod count, required
     podAntiAffinity) and the volume checks (keep: the PV's nodeAffinity; reseed: the StorageClass's
     `allowedTopologies`) against the virtual node.
   * and at least one **real** node is rejected only for a capacity-class reason of `nodeReject` /
     `planMoveCore`: `without the free cpu the pod requests`, `without the free memory the pod requests`,
     `full (pod count)`, `excluded by the pod's required podAntiAffinity`, `already holds a flared pod` (the same
     wording `podFindings` uses). A cluster whose only other nodes are NotReady / tainted / wrong-zone does **not**
     qualify: a bigger pool would not be asked for by a reservation that no real node's state suggests.
   * Not capacity (never triggers): volumes unreadable, claim not bound / node-local, requests not understood
     (`reqUnknown`), `no node can take over its data` where the virtual node is also rejected.
4. No reservation record for this pod UID is `held` (timed out / exhausted; §5) and the caps allow one.
5. The **steady-state `NoSpareNode` warning** (`readiness`, no cordon) never reaches this code: the trigger starts
   from a candidate on a cordoned node, which only exists after a real cordon.

**Not a trigger: the recreated pod is already Unschedulable** (`Move.cannotPlace`, `unschedMs > 0`, the gauge
`cordon_move_cannot_place`). Then the pod is already pending and the CA sees it; a reservation would be counted a
second time (§4.4). The operator's own knowledge "cannot place" for requirement 1 is therefore the **blocked**
state of `planMove` with the capacity-only classification above (the "N node(s) without the free cpu the pod
requests" message is that state's text); the post-delete cannot-place state keeps today's handling (§8 row 12).
*Decided (Q1): this reading is kept (§14).*

## 3. The reservation record and where it is persisted

`Ledger` (`status.nodeMoves`) gets a second list, `reservations`, written with the same CAS
(`Bridge.casNodeMoves`) **before** the action it describes, as for `Reseed` steps. Unknown JSON keys are ignored
by `Ledger.fromJson?`, so an older operator reading a newer record drops nothing it needs; a newer operator reading
a record without the list has an empty list.

```
Reservation {
  id        : String   -- "rv<seq>-<podUid8>"; seq from Ledger.seq
  pod       : String   -- the flared pod (name)
  podUid    : String   -- its UID: a recreated pod is another candidate
  node      : String   -- its cordoned node
  moveId    : String   -- "" until the move starts
  attempt   : Nat      -- 1 .. maxAttempts
  podName   : String   -- deterministic: "<cluster>-rsv-<podUid8>-<attempt>"
  phase     : requested | waiting | bound | handoff | held | gone
  createdMs, phaseMs, deadlineMs : Nat   -- wall clock (as the moves)
  boundNode : String   -- node the reservation runs on ("" until bound)
  gen       : Nat      -- leader generation that wrote the step
  reason    : String
  holdUntilMs : Nat    -- held: no new request for this pod before it
}
```

The request budget (§5) lives in the ledger next to the list, not in one `Reservation`, so that pruning a `gone` /
`held` record does not erase the history of the window:

```
ReqUnit { cluster : String, podUid : String, attempt : Nat, atMs : Nat }
Ledger.reqHistory : List ReqUnit   -- one entry per consumed request unit; entries older than
                                   -- requestWindowSeconds are dropped by the CAS that appends a new one
```

A `ReqUnit` is keyed by (`cluster`, `podUid`, `attempt`): that key is what makes a resumed attempt idempotent (§5).
`nodesSeen` (used in revision 2 but never defined) is **removed**: no record keeps a node list. The number of nodes
the feature may have caused is only **observed** (a gauge computed from the cluster's node list, §5, §11); it is not
state the operator decides on.

* **Name**: deterministic per (cluster, pod UID, attempt). A second creation attempt gets `AlreadyExists` and
  adopts; there is never a second pod for the same attempt. A new attempt has a new name, so a stale `Terminating`
  pod of attempt n can never be adopted as attempt n+1.
* **Owner**: `ownerReferences` → the FlareCluster (`controller: false`, `blockOwnerDeletion: false`): the cluster's
  deletion garbage-collects it even if the operator is gone.
* **Labels** (distinct from the flared ones, §4.1): `app=flare-reservation`,
  `flare.gree.net/reservation=<cluster>`, `flare.gree.net/reservation-for=<pod name>`,
  `flare.gree.net/reservation-attempt=<n>`. `app=flare` and `cluster=<cr>` are **not** set.
* **Restart / leader change**: the new leader reads the record and lists pods by
  `labelSelector flare.gree.net/reservation=<cluster>` (§6 "adoption"). The record and the pod are reconciled every
  pass, so the order of "pod created, record not yet written" cannot leak: the record is written first, so the pod
  can only exist **with** a record, or be an orphan of a record that was lost (cluster object deleted and recreated
  → ownerReference GC removes it).

## 4. The reservation Pod

### 4.1 Spec (built from the live flared pod, not from a template)

Source: the pod's own live spec (`Bridge.readPodFact` already reads requests, tolerations, nodeSelector, nodeAffinity,
anti-affinity), plus the pod's `spec.topologySpreadConstraints`, `schedulerName`, `imagePullSecrets` (not parsed by
`PodFact` today; the build reads them from the same JSON).

| field | value | why |
|---|---|---|
| `resources.requests` | `cpu`, `memory` = the flared pod's **effective** request (`effectiveReq`: sum of containers, init, sidecars, overhead), one container; no limits | "same cpu/memory as flared"; the CA bin-packs by requests. Re-read from the live pod at creation, so a changed StatefulSet (56Gi → 28Gi) is followed |
| container | `registry.k8s.io/pause`-class image (chart value `reservation.image`), no command, no ports, no probes, `securityContext` non-root read-only, `automountServiceAccountToken: false` | does nothing; a private registry is a chart value |
| `tolerations` | the flared pod's (verbatim) | same pool taints (`dedicated=<pool>`) |
| `nodeSelector` | the flared pod's | same pool labels |
| `affinity.nodeAffinity` required | each of the flared pod's terms **AND** the volume's terms (cross product, §4.2); no preferred terms | the PVC's zone, the pool |
| `topologySpreadConstraints` | the flared pod's, verbatim (selectors unchanged) | see below |
| `podAntiAffinity` | the flared pod's required terms, verbatim (selector unchanged) | see below |
| volumes | **none** (no PVC, no emptyDir) | never binds or attaches the volume of the pod that is still running |
| `priorityClassName` | the chart's PriorityClass (§4.3) | |
| `terminationGracePeriodSeconds` | 0 | the room is free at once when it is deleted or preempted |
| `restartPolicy` | `Always` | a finished reservation would free the room by itself |
| annotations | `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` (§9.2) | |
| `schedulerName` | the flared pod's | a custom scheduler sees both alike |
| namespace | the FlareCluster's | quota and PodSecurity of that namespace apply (§8 row 6) |

*Spread and anti-affinity are copied unchanged on purpose.* Their `labelSelector` still selects the **flared** pods
(`app=flare,cluster=<cr>`), which the reservation does not carry, so the reservation is not counted by them and
does not count itself. For the reservation as the incoming pod they say "the node must not already be over-skewed /
hold a flared pod", which a fresh node satisfies; on the existing nodes they are never the reason it is pending
(capacity is). For the real flared pod `P'` later, the reservation is invisible to its spread count (R is not
`app=flare`), so `P'` sees the new node as an empty domain. **That is an expectation, not a proof**: `R` is placed
without counting itself, `P'` counts itself, so a constraint that admitted `R` can reject `P'` (e.g. skew: the
domain count 1 after adding `P'` against a minimum domain that is not 0). Hence §4.6; nothing in §4.1 is evidence
that `P'` fits. Existing flared pods' anti-affinity terms select `app=flare`, so they do not repel the
reservation either.

### 4.2 The volume's zone

* **keep** plan: each `PvInfo.affinity` (already read by `planMoveCore`) is `required.nodeSelectorTerms`: an OR of
  AND-terms. The reservation's required nodeAffinity is the **cross product** with the flared pod's own terms: for
  every pair (pod term, PV term) one term whose expressions are the union. Bounded: the product is cut at 16 terms
  (more, and the reservation is not made: reason `the node terms are too many to combine`, no trigger).
* **reseed** plan: the StorageClass's `allowedTopologies` (already read: `topo` in `planMoveCore`) replace the PV's
  terms.
* No claim (tmpfs): no volume term, and no trigger: `planMove` gives such a pod `noVolume`, which is never blocked
  (the move starts, the pod is deleted, the replacement goes Pending — today's behaviour, only the
  `NodeReplacementNotReady` warning). The reservation fires exactly when today's move is `blocked`, so only for a pod
  with a claim; the E2E harness therefore runs on claims (local-path: reseed plan).
* A PV with no affinity (a network SSD that follows the pod anywhere) adds no term.
  The zone is therefore chosen by the PV's own affinity (e.g. one zone), which is what pins the CA to the right
  node group; a node group in another zone cannot satisfy the reservation (§9.4).

### 4.3 Priority: expendable cutoff and preemption

* Chart ships `templates/priorityclass.yaml`: `flare-reservation`, `value: reservation.priority` (default **-5**),
  `preemptionPolicy: Never`, `globalDefault: false`, description. `-5` is above the CA's default
  `--expendable-pods-priority-cutoff` (**-10**), so the CA does **not** ignore the pod; it is below every ordinary
  pod (0), so it is also below the flared pods. Chart `values.yaml` documents: **the value must be ≥ the
  autoscaler's cutoff** and **< the flared pods' priority**; `helm template` fails if the value is above 0 or below
  `-10` (a lower cutoff in the CA is a conscious override of `reservation.priority`, with the comment saying so).
* `preemptionPolicy: Never`: the reservation never evicts anything to get a place (it only waits for a node).
* It **can be preempted** by any higher-priority pod (that is the point of the low value). That is wanted for the
  flared pod (§4.4); another workload's higher-priority pending pod could also take it (§8 row 8).
* The PriorityClass is cluster-scoped. If the chart cannot create it (no right), the operator refuses to create a
  reservation without `priorityClassName` resolving (a read check, `reason: PriorityClass missing`) and says so.

### 4.4 No double counting, no stealing (the argument)

The room exists once, as a **bound reservation Pod** `R` on the new node `N`. Four moments:

1. **Scale-up (R pending, `P` still on the old node, `P'` does not exist).** The CA sees one pending pod `R`
   → one node. There is no second pod of the same demand (the old pod is running; the recreated pod is made only
   after the release). No double count at scale-up.
2. **R bound on `N`.** The move is planned again with R **excluded from `placed` for this pod's plan** (matched by
   `flare.gree.net/reservation-for == pod`) and **included for every other candidate** (it is a pod on `N` with
   requests, listed by the unlabelled placed-pod pages). The plan now offers `N`. Another candidate's plan
   cannot offer `N` (R holds it): within the operator nothing counts the room twice. Outside it, another
   workload's pending pod cannot be bound to `N` either (the scheduler counts R's requests): R is the guard.
3. **`P` is deleted (`released`→`deleted`, as today); the StatefulSet recreates `P'`** (the operator does not
   create it). `P'` is Pending and, if R still holds `N`, Unschedulable. In the pass that sees `P'` (a new UID,
   `PodScheduled=False`) the operator **deletes R** (phase `handoff`, written first). From then the room is free
   for `P'` only if `P'` wins it:
   * `P'` is already in the scheduler's queue (it was created before R's deletion; deleting an assigned pod
     re-queues the unschedulable pods), at the flared priority (≥ 0), above anything that waits on a default
     priority ≤ 0 pod created later, and above every reservation.
   * **Backup if the operator does nothing** (down, leader change, slow): `P'` has higher priority than R, so the
     scheduler **preempts** R itself (`PreemptLowerPriority`, the flared pod's default policy) and nominates `N`
     for `P'`, which keeps the room against other lower-priority pods in the meantime. Both paths free exactly R's
     room, once.
   * **CA while `P'` is pending and R holds `N`**: for the seconds between `P'` creation and R's removal the CA
     could see `P'` as demand that fits no node. In the normal case the window is the operator pass that sees `P'`
     (a few seconds, against a CA scan interval of 10 s). **Not guaranteed**: if the operator is slow, stopped or
     changes leader, `R` stays while `P'` exists (the overlap then lasts until the next leader's first pass, or
     until the scheduler preempts `R`, whichever is first); a leader stop does **not** give a one-pass overlap and
     the design does not claim it. If a node is added anyway it is an extra node that the CA's scale-down removes
     after `scale-down-unneeded-time`. What the design bounds is the number of **reservation requests** (§5), not the
     time of the overlap and not the number of nodes: the real bound on nodes is the pool's maximum size (§5
     "requests vs nodes", observed by the gauge `..._nodes_added`). Decided (Q2): `R`
     is **not** released before the old pod is released/deleted, so "R deleted when `P'` exists" stays and this short
     overlap is accepted, with the handling of (4).
4. **Watch `P'` after `R` is deleted; no second reservation.** The operator reads `P'` (new UID) every pass and
   decides by what it sees; none of the cases creates another `R`:
   * **`P'` bound (`spec.nodeName`) to a node that passes the §4.6 check (re-run with the real placed pods, `P'`
     itself added):** as today, then Running (`resyncing`).
   * **`P'` already bound in violation of a constraint** (a custom scheduler, a plugin the plan does not model, a
     skew the §4.6 check did not foresee): recreating `R` does not move a bound pod. **Stop and notify**: Event
     `FlareCordonMovePlacementViolation` (Warning, once), metric `flare_operator_cordon_move_placement_violation`,
     log line; the record becomes `held` (reason says which constraint); **no new attempt**. The move stays in
     `resyncing` and follows today's STUCK path (`resyncTimeoutMs`, `FlareCordonMoveStuck`).
     *(Review P1/P2, rev3.1.)* The check does not stop at the hand-off: the record keeps `watch` (also after `gone`,
     up to 24 h) until `P'` is bound and judged, so a `P'` that stays Pending and binds after `R` is collected is
     still checked; a failed read of `P'` is read again, never cached as "no violation". A violation is connected to
     the stop: the move is marked STUCK at once (`FlareCordonMoveStuck`), and `NodeMove.next` starts **no further
     move for 24 h** (conservative: the placement model was wrong for this cluster); the stop is the record's
     `violation` field. Before `pending` and right before `released`, the old pod additionally needs a same-pass
     read of `R` (recorded UID, Running, not terminating, on the bound node); a failed LIST or a mismatch keeps it.
   * **`P'` unbound (Pending/Unschedulable):** `P'` is itself pending demand for the CA, with the same requests
     and zone as `R` had. **Do not add a second `R` after 30 s** (or ever): that would ask the CA for the same room
     twice. The operator only reports (Event `FlareCordonReservationStolen`, Warning, once, after
     `stealGraceSeconds`; gauge `..._steals`) and the existing `cannotPlace` path (§4.5, §8 row 12) applies.
   * **`P'` bound first (it won the room before `R` was collected), or `R` was preempted/evicted first:** just
     **collect `R`** (delete if still there, record `gone`) and **do not recreate it**. A `R` that is missing after
     `P'` exists is never "a missing pod to be re-requested" (§6).
   `maxAttempts` therefore counts only attempts **before `released`** (an `R` that was evicted, preempted, or on a
   node that went wrong while the old pod is still serving); after `released` there is no attempt, because the old
   pod is already gone (this is the one place where requirement 5 cannot hold; the reason the handoff is short and
   the reason §4.6 runs before `released`).

Requirement 5 ("the old pod stays until the new node is Ready **and** placement is re-confirmed") holds as
follows: the old pod is released only after (a) R is **running** on `N`, which implies the kubelet reported `N`
Ready and the scheduler accepted all constraints; (b) the operator's own plan, run again with R excluded, offers
`N` (taints, selector, affinity, free requests, anti-affinity, volume zone) **and** `N` is still Ready and
schedulable, **and** (b′) the §4.6 placement check for `P'` itself on `N` passes (R Running is necessary, never
sufficient); (c) all are re-checked in the pass that writes `released`, not only when the move started
(the existing `released` write is the CAS point). If (b) fails then (R unbound, `N` NotReady / cordoned / tainted /
R evicted) before `released`: the move is **not** released; it goes back to the pre-move state if it is still
`pending`/`handingOver`/`proxied`/`unserved` (cancel via the normal abort path: today's "cannot continue" handling
of the move: the serving label is restored as for a cancel) and the reservation is re-requested (attempt+1, bounded).
*Detail for the implementation phase: the re-check runs in `released`'s guard, before the pod is deleted.*

### 4.5 Guard: no reseed switch while a reservation is in play

`step` switches a keep move whose recreated pod has been Unschedulable for `unschedSwitchMs` (60 s) to reseed,
deleting the claim. During `handoff` and a pre-release re-attempt this must not happen: the pod is Unschedulable by design for
a few seconds, and a reseed needs a node as well. Change (implementation): while the move has a reservation in
`handoff`/`requested`/`waiting`/`bound`, `unschedSwitchMs` is measured from the end of the reservation (its
`phaseMs`), never from `unschedMs`. After the reservation is `gone` the existing `cannotPlace` path applies
unchanged; `P'` pending is the CA's demand then (§4.4(4)).

### 4.6 Placement check for `P'` before `released` (review finding P1)

`released` is written only if the operator has evaluated, for the **recreated pod `P'` on the candidate node `N`**, all
scheduling constraints that can refuse it, in a world where **`R` is removed, the old pod `P` is removed (it is deleted
at `released`), and `P'` is added**.

* **`P'` as the scheduler will see it.** Labels, namespace, `topologySpreadConstraints`, affinity, tolerations,
  nodeSelector, requests: taken from the StatefulSet's **current pod template** (what the controller will create),
  read by a GET in the pass that runs the check. `PodFact` gets the flared labels and `topologySpreadConstraints` for
  this (today it has neither).
* **No substitution of the old pod `P` for `P'` (revision 3; finding P1).** Revision 2 fell back to the live `P` when
  the template could not be read. That is wrong with `updateStrategy: OnDelete`: `P` is **pre-update** (built from an
  older revision), so a new template that raised the requests or added a hard spread would be judged on stale facts,
  and the move could go to `released` although `P'` would not fit. The facts of `P'` therefore come **only** from a
  template that was read **and** whose revision is known to be the one the controller will use for `P'`:
  * the GET of the StatefulSet fails (error, timeout, not found, forbidden), **or**
  * the revision used to build `P'` is unknown: `status.updateRevision` is empty, the StatefulSet's `generation` is
    not yet observed (`status.observedGeneration` < `metadata.generation`), or the template read does not hash to
    `status.updateRevision` (the ControllerRevision cannot be read or does not match), **or**
  * `P`'s `controller-revision-hash` differs from `status.updateRevision` and the update revision's template cannot be
    read (so nothing says what `P'` will be),

  then the result is **`unverified`** (reason `template unreadable` / `revision unknown`): the **old pod is kept**,
  `released` is not written, and the move is not started; Event `FlareCordonMovePlacementUnverified` (Warning, once
  per pod and reason; the text names the template read error or the unknown revision), metric
  `flare_operator_cordon_move_placement_unverified{reason=...}`, log line. It is never decided by "the old `P` would
  fit". A `P` whose revision equals the update revision is **not** a fallback: it is then a pod built from the very
  template that was read, and the template is still the source (the GET must still have succeeded). The check is
  repeated each pass (the template may become readable), without a new reservation and without consuming a request
  unit (§5).
* **Counted pods**: all non-terminal pods of the namespace (the unlabelled placed-pod pages), minus `P`, minus
  every reservation `R` of this cluster, **plus `P'`**.
* **Modelled `DoNotSchedule` kinds**:
  1. `topologySpreadConstraints` with `whenUnsatisfiable: DoNotSchedule`: for each, domains = values of
     `topologyKey` over nodes that satisfy the constraint's node inclusion policy (default: `nodeAffinityPolicy:
     Honor`, `nodeTaintsPolicy: Ignore`); `count(d)` = counted pods matching its `labelSelector` in domain `d`;
     **`P'` matches or not by its own labels** (a match adds 1 to the candidate's domain: the self-match). Passes iff
     `count(domain of N) − min over domains (or 0 when fewer domains than minDomains) ≤ maxSkew`, with the added `P'`
     in `count`. Only the default policies, no `matchLabelKeys`, no `minDomains` unless equal to 1 are modelled
     (anything else is "not modelled").
  2. required `podAntiAffinity` (already in `nodePodReject`), now also for `P'` as the incoming pod **and** the
     existing pods' anti-affinity terms against `P'` (symmetry).
  3. required `podAffinity` (new: the term must be satisfied by a counted pod in the domain of `N`).
  4. the rest of `nodeReject` (Ready, cordon, taints, nodeSelector, required nodeAffinity, free cpu / memory, pod
     count) re-run for `P'`, and the volume placement (keep: the PV's nodeAffinity; reseed: `allowedTopologies`).
* **Not modelled → fail closed.** A hard constraint of a kind outside this list (e.g. `matchLabelKeys`, a non-default
  node inclusion policy, a scheduling gate, a resource claim, a `schedulerName` other than the default scheduler)
  makes the result `unverified`: **the old pod is kept, `released` is not written**; Event
  `FlareCordonMovePlacementUnverified` (Warning, once per pod and reason, naming the constraint), metric
  `flare_operator_cordon_move_placement_unverified`, log line. It is never released on the argument "R fits".
  The check runs at **two points**: (1) **before `pending`** (the move does not start when `P'` could not be placed on
  `N`; while `R` is still `requested` / `waiting` the move does not start either, even when room appears meanwhile —
  typically the node the autoscaler added for `R`, before `R` is bound to it — so point 1 is never skipped; a record
  that times out is `held` and the move is planned as before), and (2) **right before `released`**, in `released`'s guard, with a **fresh read** of the template and revision
  (the template may have changed while `R` waited or the move ran; a result computed at point 1 is never reused at
  point 2). `unverified` at either point keeps the old pod; at point 2 the move is held in its pre-`released` state (it
  is not cancelled by `unverified` alone, and `R` stays until the move is cancelled or the template is readable
  again; the bound `boundMaxSeconds` of §5 applies).
* **Result `rejected`** (a modelled constraint refuses `P'` on `N`, e.g. skew): old pod kept, no release, the
  reservation is `held` with the constraint as the reason (not re-requested: a second node would not help the same
  skew), Event `FlareCordonMovePlacementRejected` (Warning), metric, STUCK-free: the move simply does not proceed and
  is reported as `blocked` with that text.
* **Observed after the fact**: §4.4(4), the bound-in-violation case, is the safety net for what the check cannot know;
  it never retries.

## 5. Bounds, timeout, caps

All chart values (seconds), read as `FLARE_NODE_REPLACEMENT_RESERVE_*`:

| value | default | meaning |
|---|---|---|
| `reserveCapacity.enabled` | `false` | master switch (§7) |
| `reserveCapacity.waitTimeoutSeconds` | 1200 | `requested`/`waiting` → `held` (node never comes). Chosen above a typical node provisioning (minutes) and a CA `--max-node-provision-time` of 15 min; **measure on the pool and set** |
| `reserveCapacity.maxInFlight` | 1 | reservations in `requested`/`waiting` at once (the move is one at a time, so 1 is the natural bound; the cap protects against a bug) |
| `reserveCapacity.maxPerCluster` | 2 | reservations of any phase (`bound`/`handoff` of the running move, plus one of a stuck move) per FlareCluster |
| `reserveCapacity.maxTotal` | 4 | across all FlareClusters of the operator (a counted `kubectl get pods -l flare.gree.net/reservation` read) |
| `reserveCapacity.maxAttempts` | 2 | per pod UID: first + one re-try, **only before `released`** (R preempted/evicted, node turned out wrong); none after (§4.4(4)) |
| `reserveCapacity.maxRequestsPerWindow` | 2 | **cap on reservation REQUESTS** per cluster in `requestWindowSeconds` (below). It bounds the demand the operator creates; it is **not** a cap on nodes. A request beyond it is `blocked` with the cap text |
| `reserveCapacity.requestWindowSeconds` | 86400 | the window of the request cap |
| `reserveCapacity.holdSeconds` | 3600 | after `held`, no new reservation for this pod UID before it (otherwise every pass would buy again); an uncordon + cordon (a new candidate request) resets it |
| `reserveCapacity.stealGraceSeconds` | 30 | §4.4(4): only after it is `P'` reported as not placed; it triggers no reservation |

* **Requests vs nodes (two different limits; revision 3, finding P2).** Revision 2 called
  `maxNodesAddedPerWindow` a cap on nodes and counted the requests that reached `waiting`. That bounds neither
  nodes nor requests: `R` and `P'` can both be pending (two scale-ups), and a leader stop right after `R` is created
  but before `waiting` is persisted leaves an `R` that no count saw. Now:
  * `maxInFlight` / `maxPerCluster` / `maxTotal` cap the **reservation pods** alive at once.
  * `maxRequestsPerWindow` caps the **reservation requests** (each is a demand on the autoscaler that the operator
    itself creates) per cluster per `requestWindowSeconds`. It is the only thing the operator can bound about the
    autoscaler's behaviour.
  * **The real bound on nodes is the pool's maximum size** (the CA's node group maximum, §10). It is a separate limit,
    owned by the cluster's operator of the pool, not by this feature; this design neither enforces nor replaces it. A
    request unit does not equal a node: one request can add 0 nodes (CA at max, no fit) or 1, and `P'` pending beside
    `R` (§4.4(3)) or a pod that later vanishes can add a node no request counts. So the worst-case node count is
    stated as "bounded by the pool maximum", and "requests ≤ `maxRequestsPerWindow`" is stated separately.
  * **A request unit is consumed by a CAS on the record BEFORE `R` is created.** The sequence for an attempt is:
    1. decide to request (§2 holds); 2. one CAS (`Bridge.casNodeMoves`) appends a `ReqUnit(cluster, podUid, attempt,
    now)` to `Ledger.reqHistory` **and** writes the `Reservation` in `requested` (the same write; fails if the count
    of units in the window is already `maxRequestsPerWindow`: then the candidate is `blocked` with the cap text and
    nothing is created); 3. only after that CAS succeeded, create the pod `R`; 4. the next write sets `waiting`.
    So there is no instant at which `R` exists and no unit was consumed. A crash or leader stop between 2 and 3 or
    between 3 and 4 leaves a unit consumed and at most one `R`, which the next leader adopts (§6).
  * **A resumed attempt counts once.** The key of a unit is (`cluster`, `podUid`, `attempt`). A new leader that finds a
    `requested`/`waiting` record for that key (pod created or not, §6 "restart") **resumes it and never appends a
    second unit**: the CAS in step 2 is skipped when a unit with the same key is already in the history (idempotent).
    A **new** attempt (attempt+1 after a pre-release loss) is a new key and consumes a new unit; so does a re-request
    after `held`.
  * **History of the window in the record.** `Ledger.reqHistory` (§3) keeps one entry per consumed unit and survives
    pruning of `gone`/`held` reservations and restarts; the count of the window is the number of entries with
    `atMs` ≥ now − `requestWindowSeconds`. Older entries are dropped by the CAS that appends the next one.
  * What the design **decides** (so can bound): at most one request per move (one move at a time), at most
    `maxAttempts` requests per pod UID, at most `maxRequestsPerWindow` per cluster per window, none after `released`
    (§4.4(4)). What it only **observes**: gauge `flare_operator_cordon_reservation_nodes_added` (nodes of the cluster
    with `creationTimestamp` ≥ the earliest unit in the window that ever hosted `R` or a flared pod of the moved pod's
    StatefulSet; computed from the node and pod lists, no record field) and the CA's own scale-up events.
* **Timeout**: `waiting` past `deadlineMs` (CA at max, quota, stockout, no node group fits) → the reservation Pod
  is deleted (the demand is withdrawn so the CA does not keep trying forever), the record is `held` until
  `holdUntilMs`, the candidate stays `blocked` with the reason text extended:
  `capacity reservation timed out after N s (the autoscaler added no node that fits: at its maximum, quota,
  stockout, or no node group matches the pod); add a node by hand or raise the autoscaler maximum`.
  Notification: Event `FlareCordonReservationTimeout` (Warning, once per record), gauge
  `flare_operator_cordon_reservation_held`, log line `NODE RESERVE <pod>: TIMEOUT ...`, alert (§11).
  Nothing else changes: the old pod is still serving, the move was never started, a manual node addition is picked
  up by the normal pass (the plan stops being blocked).
* **Cap reached**: no reservation; the candidate stays `blocked` with `capacity reservation not made: <cap>`;
  Event `FlareCordonReservationSkipped` (once).
* **Not stuck-forever**: `bound` holds the node idle. It is bounded by the move: `bound` → the move starts in the
  same or next pass (nothing else delays it but `next`'s one-at-a-time rule); a **stuck** move keeps its
  reservation (the old pod is a held proxy, never released, the room is what it will need if the clients ever
  leave) but it counts against `maxPerCluster`, and `bound` has its own ceiling `boundMaxSeconds` (default 7200)
  after which it is deleted and the move is **not** released (it was already blocked from releasing by §4.4(c)
  when the room disappears; the next `pending` pass re-requests, bounded by `maxAttempts`/hold).

## 6. Clean-up in every exit (and adoption)

Each pass reconciles the record against the pods listed by `flare.gree.net/reservation=<cluster>`:

| situation | action |
|---|---|
| the candidate's node is no longer cordoned (**uncordon**) before `released` | delete R, record `gone` (reason `uncordoned`) in the same pass that cancels/never starts the move |
| the move is `done` | R is already gone (deleted at handoff); delete any leftover, record `gone` |
| the move is `cancelled` / aborted (any reason, `held` handover) | delete R, `gone` |
| the pod UID in the record no longer exists (pod replaced, deleted by a human) | delete R, `gone` |
| `reserveCapacity` switched off, or `nodeReplacement.enabled` off | delete every R of this cluster (pods with the label), clear the records |
| timeout / pre-release attempts exhausted | delete R, record `held` (§5) |
| operator **restart** | the record is read; each R pod is matched to its record by the name and the labels; a pod with no record (orphan) is deleted; a record whose pod is missing is recreated **only** if the candidate is still blocked, no `P'` exists, the move is not `released`, and the phase is `requested`/`waiting` (its deadline is the original `deadlineMs`: a restart does not extend it), else `gone` |
| **leader change** | as restart (the record is the lease holder's CAS write; `gen` shows who wrote it; a pass that cannot confirm the lease writes and deletes nothing, as `runNodeMoves` does today). **A stop of the leader does not bound the overlap to one pass**: `R` and `P'` can coexist until the new leader's first confirmed pass; the new leader sees `P'` exists and collects `R` first (phase `handoff`), without recreating it, before anything else (§4.4(3), (4)) |
| the FlareCluster is **deleted** | ownerReference garbage collection removes the pods |
| two operators briefly active (split brain) | creation is idempotent by name; deletion only of pods whose labels name this cluster; every write is under the lease check; the CAS on `status.nodeMoves` makes the second writer fail |
| a reservation Pod terminating / Failed (evicted, node failure) | `waiting`/`bound` **before `released`**: treated as "pod missing": recreated with the next attempt (a new name), bounded by `maxAttempts`. After `released`, or once `P'` exists: just `gone`, never recreated (§4.4(4)) |

Deletes use a UID precondition (the record keeps the pod's UID once seen) so a pod re-created under the same name
by anything else is never deleted by this path.

## 7. Switch and documentation

* Chart: `nodeReplacement.reserveCapacity.enabled` (default `false`) and the numbers of §5 → env
  `FLARE_NODE_REPLACEMENT_RESERVE_CAPACITY=on|off` and `FLARE_NODE_REPLACEMENT_RESERVE_*`.
* **Chart switch only** (decided, Q3). There is **no** CR field in this work (no `spec.cordonMove.reserveCapacity`,
  no schema change); a per-cluster opt-in may be revisited later as its own change.
* `docs/RUNBOOK.md`, section "Cordon moves the pods off a node": a new subsection "A cordon with no spare node:
  capacity reservation" with how to turn it on/off, what the operator creates (`kubectl get pods -l
  flare.gree.net/reservation`), how to read the status, the timeout alert, what to do on a timeout, how to delete
  a reservation by hand (a manual delete of a reservation in `waiting` is treated as a missing pod: re-requested as attempt+1
  within `maxAttempts`), the CA settings it depends on (§9) and the
  RBAC it adds. Also `docs/RUNBOOK.md` "FlareCordonMoveBlocked": a pointer.
* RBAC (`clusterrole.yaml`): `pods` gets `create` (today `get list watch delete patch`); `priorityclasses`
  `get` (to check the class exists). Pod creation is limited by the operator's code to its one function; the
  namespace's PodSecurity / quota still apply.

## 8. Failure modes

| # | failure | effect | handling |
|---|---|---|---|
| 1 | CA at its maximum / quota / stockout / no node group matches the pod | R stays Pending | `waitTimeoutSeconds` → R deleted, `held`, Event + gauge + alert; manual node add still works |
| 2 | node comes up in **another zone** | R cannot bind (volume zone term, §4.2); CA may have added a useless node | R stays pending → timeout; the useless node is removed by the CA's scale-down (R does not sit on it); documented in §9.4 |
| 3 | node Ready but **tainted**/labelled differently than the pod needs | R not bound (it has the same tolerations/selector) | same as 1; the node is not used by the move |
| 4 | `N` goes NotReady after R bound, before `released` | R unbound/evicted by the taint manager | §4.4(c): the move is not released; re-attempt bounded |
| 5 | operator restart / leader change mid-reservation | record + pod reconciled (§6) | no duplicate (deterministic name), deadline kept |
| 6 | namespace quota or PodSecurity rejects the Pod create | create fails | record `held` at once with the API's message (Event); no loop (`holdSeconds`) |
| 7 | **steal** after R is deleted (another pod takes the room) | `P'` Pending past `stealGraceSeconds` | Event + gauge only; **no second R** (`P'` is the CA's demand); existing `cannotPlace` path (§4.4(4)) |
| 8 | a higher-priority pod of another workload preempts R while it waits or after it is bound | R gone | treated as "R missing" (§6 last row): recreated, bounded by `maxAttempts`; the room it held went to a pod with higher priority (by priority rules the cluster's owner chose) |
| 9 | the CA scales up **twice** (R and `P'` both pending at once) | one extra node | normally one pass, but **not guaranteed** (leader stop, slow operator; §4.4(3)); the nodes are bounded by the pool maximum, the requests by `maxRequestsPerWindow` (§5), the extra node is removed by scale-down, observed by `..._nodes_added`; E2E `E5` measures the count |
| 10 | the CA scales the new node **down** while R is bound and the move has not landed | would lose the room | R has `safe-to-evict: "false"` (§9.2): the CA does not remove a node it cannot drain |
| 11 | the move is held/stuck for hours with R bound | an idle node is paid for | `boundMaxSeconds`, `maxPerCluster`, gauge, ticket alert on `held`; documented cost |
| 12 | `R` runs on `N` but `P'` would not be placeable there (hard `hostnameSpread`/`zoneSpread` skew with `P'` counted, required anti-affinity, a kind the plan does not model) | `P'` would be Unschedulable or bound wrongly **after the old pod is gone** | **in scope (rev 2)**: §4.6 evaluates `P'` on `N` before `released`; rejected or unmodelled → old pod kept, Event + metric, never released. A bound-in-violation `P'` is stop-and-notify (§4.4(4)); an unbound one is the existing `cannotPlace` path |
| 13 | the flared StatefulSet changes its requests (or labels, spread) while R waits | R has the old size; `P'` has the new template | R is rebuilt from the live pod each attempt; a mismatch at `bound` (R's requests ≠ the pod's) is a re-attempt (before `released`); §4.6 uses the current template, read afresh at both check points |
| 14 | the pod to move disappears / changes UID | record orphan | §6 |
| 15 | an operator version without this feature after a rollback | the pods and records stay | the old operator lists `app=flare,cluster=` only and never sees R; R pods carry the owner reference and the record is ignored; a `kubectl delete pod -l flare.gree.net/reservation=<cluster>` removes them (RUNBOOK); the `bound` node then idles until the CA removes it |
| 17 | the StatefulSet template cannot be read (GET fails) or the revision used to build `P'` is unknown, with `updateStrategy: OnDelete` and an old `P` that would still fit | the new template may need more or a hard spread that `P` does not show | **`unverified`** (§4.6): the old pod is kept, never substituted for `P'`; Event + metric `placement_unverified{reason}`; at both check points (before `pending`, right before `released`); no new request unit is consumed |
| 18 | the operator stops right after `R` is created, before `waiting` is persisted | `R` exists with a record in `requested`; one unit already consumed | the next leader resumes the same attempt (same key, no second unit), adopts `R` by name, writes `waiting` (§5, §6) |
| 16 | the `PriorityClass` is missing | R would be created at priority 0 (default) | **never**: the operator checks the class exists before creating and refuses (reason in the blocked text) |

## 9. Interaction with the cluster autoscaler

1. **Priority −5: stated and checked** (decided, Q5). The invariant is
   `CA expendable cutoff ≤ reservation.priority < flared pod priority`.
   * `−5 ≥ −10`: the CA's default `--expendable-pods-priority-cutoff` is −10, so the CA does **not** ignore `R`
     (pods below the cutoff are ignored and trigger no scale-up).
   * `−5 < 0`: the flared pod's priority is 0 (no `priorityClassName`; to be confirmed on the pool), so `P'` may
     preempt `R` (§4.4(3)) and no ordinary pod is below `R`.
   * **Checks**: `helm template` fails unless `reservation.caExpendableCutoff` (chart value, default −10, to be set
     to what the autoscaler really runs with) `≤ reservation.priority < reservation.flaredPriority` (chart value,
     default 0). At create time the operator also reads the live flared pod's `spec.priority` and the class's
     value, and **refuses to create `R`** (Event `FlareCordonReservationSkipped`, reason names both numbers) if
     `R`'s priority is not strictly below the flared pod's. The operator cannot read the CA's flags, so the cutoff
     side is the chart check plus the runbook line "when the cutoff is raised, raise `reservation.priority`" and an
     E2E assertion on the fake CA (E10). A CA with a cutoff above −5 would ignore `R`; that shows as `held` by timeout
     (§8 row 1), never as a silent success.
2. **Scale-down.** CA removes a node when its utilization is under the threshold (default 0.5) for
   `scale-down-unneeded-time` and every pod on it is evictable.
   * *Reserved-but-empty new node* `N` with R bound: R requests 56 Gi of 58.7 (utilization ≈ 95 %; with the planned
     28 Gi, ≈ 48 %, **under** 0.5), so utilization alone does **not** protect it at 28 Gi.
     `safe-to-evict: "false"` on R makes the node not removable while R exists; that is the deliberate use of the
     annotation: it holds the node from "node Ready" until the move lands and is removed at handoff.
   * *After handoff*, `P'` on `N` is a flared pod: the node guard refuses (429) an eviction of a flared pod that
     has no `released` move, so the CA's drain of `N` fails and the node stays (this is how every node of the
     pool is protected today).
   * *The drained old node `A`* (cordoned, then empty after `P` was deleted): the CA removes empty / unneeded
     nodes; a cordoned node is a candidate. Pool 7 → 6, within `min 6`. **No ping-pong**: `A` is cordoned (nothing
     is scheduled on it), the reservation is gone, no reservation is requested without a cordon + blocked
     candidate; removing `A` does not create a pending pod. If a human uncordons `A` before the CA removes it,
     the pool has 7 nodes and 6 pods; the CA removes one unneeded node after `scale-down-unneeded-time`; the
     move's trigger is not met (no cordon), so nothing re-adds it: no loop.
   * *Next cordon of another node `B`* with `A` still present but cordoned: `B`'s pod has no spare node (`A` is
     cordoned, `N` holds `P'`): a new reservation, a new node. This is the intended behaviour, and is bounded by
     the caps and by the one-move-at-a-time rule.
   * `scale-down-delay-after-add` (default 10 min) keeps the CA from removing nodes right after a scale-up
     anyway; the design does not rely on it.
3. **`P'` after the handoff** has no `safe-to-evict` annotation of its own (the StatefulSet is not changed by this
   work). **Decided (Q4): no blanket `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` on the flared pod
   template**; the node guard (429 for a flared pod without a `released` move) stays the protection. Only `R`
   carries the annotation.
4. **A node in another zone.** The CA picks a node group by simulating R on each group's template; R's volume-zone
   term excludes a group in another zone, so a correct CA adds a node in the volume's zone. A multi-zone group
   with "balance similar node groups" may place R's node in the zone the CA picks for the template, which still
   satisfies R's affinity (the simulation fails otherwise). The wrong-zone case is only a CA misconfiguration:
   R stays pending, the timeout fires (§8 row 2).
5. **CA scale-up delay and backoff.** After a failed scale-up the CA backs the node group off (default up to 5
   min..30 min); a timeout shorter than that is useless; hence `waitTimeoutSeconds` 1200 as the proposal.
6. The reservation's label and name carry no environment names. Pause-image and PriorityClass names are
   configurable.

## 10. The production pool (read-only facts; nothing is changed)

The facts as given for the production pool: a dedicated node pool (taint `dedicated=<pool>`,
label `<pool placement label>=true`), one zone, 8 vCPU / 64 GB nodes with allocatable
58.7 GiB, cluster autoscaler on with minimum 6 and maximum 14 (temporary; planned back to 8); flared requests cpu 4
/ memory 56 Gi (28 Gi planned), `hostnameSpread: hard`, PVCs `Retain` on a zonal network SSD class.

Suitability:

* **Trigger fits.** With 6 nodes and 6 pods, cordoning one leaves 5 nodes each at 56 of 58.7 GiB: every one is
  rejected by `without the free memory the pod requests`; the virtual node (the cordoned node's shape, empty) takes
  the pod: capacity-only. Today that is `blocked`; with the switch on, one reservation is made.
* **One pod per node at 28 Gi is a precondition, not a given**: see §10.1 (the rule and the values to fill in).
* **Zone.** One zone: the volume's zone term equals the pool's zone; the CA's only node group is the right one.
* **Taint / label.** R carries `dedicated=<pool>` toleration and the pool label as nodeSelector/affinity (copied
  from the pod), so it can only trigger **that** pool; it will not make the CA scale another pool.
* **Headroom.** min 6 / max 14: up to 8 extra nodes. `maxPerCluster` 2 caps the reservation pods; the **node** cap
  (§5, `maxRequestsPerWindow` 2) caps the **requests** the operator makes in a window; the real bound on nodes is the pool maximum (14). Back at max 8 (6 + 2) it still
  fits one move + one stuck move's reservation; a third cordon in a row waits for a human (as today), with the
  timeout/hold text.
* **Cost.** One extra 8 vCPU node for the duration of a move (minutes to tens of minutes), then the drained
  cordoned node is removed by the CA.
* **Requests.** R must request exactly what the flared pod requests (4 / 56 Gi); on a change to 28 Gi the next
  reservation follows (§8 row 13).
* **PV `Retain`** only matters to the reseed path; keep reuses the claim and R mounts nothing.

### 10.1 Precondition: the node must hold the pod and the reservation's successor (values to fill from the cluster)

Replaces the single line "2 × 28 Gi < 58.7 Gi" of revision 1. Before the requests are lowered to 2 × 28 Gi per node
(or any change that lets two flared-sized requests share one node), check **separately**, from the live cluster; the
design records the rule, not the numbers:

| check | rule | value (fill in) |
|---|---|---|
| memory | `allocatable.memory` of one pool node **minus** the memory requests of every resident non-flared pod (daemonsets, system pods, agents) ≥ 2 × the flared request (28 Gi) | allocatable = ___; residents = ___; free = ___ |
| cpu | `allocatable.cpu` minus the resident cpu requests ≥ 2 × the flared cpu request (4) | allocatable = ___; residents = ___; free = ___ |
| hard spread | the flared pods' `hostnameSpread` / zone spread, `maxSkew`, `minDomains`, node inclusion policy: does it still allow one per node (and, if two per node are intended, does it allow it)? Evaluated with `P'` counted (§4.6) | maxSkew = ___; policy = ___ |
| pool minimum | the node group's minimum count against pods + moves: at the minimum, a cordon removes a node from the room (`min` = ___; pods = ___; nodes after a cordon = ___) | min = ___; max = ___ |

* The CPU check usually decides: nominal 8 vCPU is not allocatable; read `allocatable.cpu` and the resident cpu
  requests. Whichever of the four is the limit decides whether a node holds one or two flared pods; if only the spread
  keeps it at one, that is a placement change for the reviewer, now visible to the plan (§4.6) rather than a gap.
* The same four checks feed the capacity-only trigger (§2): the virtual node is "the node's shape, empty"; the
  precondition says what "empty" must still leave for the system pods. Daemonset pods of the new node are **not**
  in `vnode`'s pod list today: the trigger subtracts the residents of the source node that are daemonset/system
  (owner kind `DaemonSet`, or in `kube-system`) from its `allocatable` when building `vnode`, so that a node that
  would not fit the pod after its daemonsets is not requested.
* If a check fails, the feature stays off for that pool (chart value), and the failed row is the reason in the
  runbook.

## 11. Metrics, Events, alerts

Gauges (same style as `cordon_move_*`):

* `flare_operator_cordon_reservations` — reservations in any live phase (0..`maxPerCluster`)
* `flare_operator_cordon_reservation_waiting_seconds` — age of the oldest `requested`/`waiting` reservation
* `flare_operator_cordon_reservation_held` — records `held` (timed out / exhausted / refused)
* `flare_operator_cordon_reservation_steals` — `P'` unbound after `stealGraceSeconds` (this process; resets with a
  restart; for the E2E and the alert text, not an SLO)
* `flare_operator_cordon_reservation_requests` — request units consumed in the current window (0..`maxRequestsPerWindow`; §5)
* `flare_operator_cordon_reservation_nodes_added` — **observed** nodes of the cluster that appeared after the first unit of the window and ever hosted `R` or a flared pod (§5); an observation, not a cap
* `flare_operator_cordon_move_placement_unverified{reason}` (reason `template-unreadable`, `revision-unknown`,
  `kind-not-modelled`), `..._placement_rejected`, `..._placement_violation` — §4.6,
  §4.4(4): a constraint kind not modelled, a modelled constraint refused `P'`, `P'` bound in violation

Events (on the FlareCluster, once per record phase via the existing `announce`): `FlareCordonReservationCreated`
(Normal), `...NodeReady` (Normal), `...Released` (Normal), `...Stolen` (Warning), `...Timeout` (Warning),
`...Skipped` (Warning; cap / class missing / priority not below the flared pod's / create refused), and on the move
(Warning): `FlareCordonMovePlacementUnverified`, `...PlacementRejected`, `...PlacementViolation`. Logs: `NODE RESERVE <pod>@<node>: <phase> ...`.
`status.nodeMoves.reservations[].reason` is the human text.

Alert (`templates/prometheusrule.yaml`, inside the existing `if` that guards the cordon rules, so it is absent
wherever PrometheusRule is disabled): `FlareCordonReservationTimeout`,
`expr: flare_operator_cordon_reservation_held > 0`, `for: 0m`, severity `warning` (ticket), annotation text pointing
at RUNBOOK. It does not exist when the chart's `reserveCapacity.enabled` is false.

## 12. Test plan

### 12.1 Unit (Lean, `FlareOperatorTests`, next to `UnitTestsMoveReadiness.lean`)

* U1 capacity-only classification: virtual node placeable + a real node rejected for memory → trigger; real nodes
  only NotReady/tainted/other zone → no trigger; node-local volume / unreadable volume / `reqUnknown` → no trigger.
* U2 the plan with R excluded for its own pod and included for another candidate (no double count on `N`).
* U3 reservation pod build: requests = `effectiveReq` (init/sidecar/overhead cases), PV terms × pod terms
  cross product (and the 16-term cut), reseed topology, no volumes, labels not matching `app=flare,cluster=`,
  deterministic name, ownerReference.
* U4 reservation state machine: requested→waiting→bound→handoff→gone; timeout→held→no re-request before
  `holdUntilMs`; pre-release loss→attempt 2→attempt cap→held; post-release loss → gone, no attempt; caps (in-flight / per cluster / total); uncordon / pod UID
  change / cancel / switch off → gone; restart with and without the pod; orphan pod deleted.
* U5 `released` re-check (R unbound, `N` NotReady) → not released, re-request (before `released` only).
* U8 `P'` placement check (§4.6), **negative case: `R` placeable, `P'` not**: `hostnameSpread` hard / `maxSkew` 1,
  other domains at count 1 and a domain at 0 elsewhere, `P'` matches the selector → `rejected` although the same
  plan with `R` (no flared labels) passes; same with `R` placeable and `P'` self-matching. Positive: skew
  satisfied with `P'` counted. `P` and `R` are excluded from the counts. Unmodelled kind (`matchLabelKeys`,
  `minDomains` > 1, non-default policy, required `podAffinity` not satisfiable, a custom `schedulerName`) →
  `unverified`, never released. Required anti-affinity in both directions.
* U9 after `R` deletion: `P'` bound in violation → stop + notify, **no new attempt**; `P'` unbound → no second `R`,
  Event only; `P'` bound first / `R` preempted first → `R` collected, not recreated; `maxAttempts` counted only
  before `released`.
* U10 request cap (`maxRequestsPerWindow`): the unit is consumed by the CAS **before** `R` is created (a failed CAS creates
  nothing); the cap refuses the request beyond it with the cap text; **a resumed attempt (same cluster/UID/attempt) does
  not consume a second unit**, a new attempt does; the window drops old entries and survives pruning of `gone` records
  and a JSON round trip; and the priority guard (`R` priority ≥ the flared pod's → refused).
* U11 **crash / leader stop right after `R` is created (before `waiting` is persisted)**: record `requested` + unit
  consumed + pod exists → the next pass adopts the pod by name, no second pod, no second unit, `waiting` written, the
  deadline is the original one; same with the pod **not** created yet (stop between the CAS and the create): created
  once, one unit.
* U12 `P'` template reads (§4.6), **negative cases at both check points**, with `updateStrategy: OnDelete`:
  (a) the old `P` would fit but the **new template would not** (it raised the requests / added a hard spread / hard
  anti-affinity) → `rejected` (template read, revision known), never released; (b) **the GET of the template fails**
  while the old `P` would fit → `unverified` (`template-unreadable`), old pod kept, no `released`, no `pending`;
  (c) `status.updateRevision` empty, `observedGeneration` < `generation`, or the template not matching
  `updateRevision` → `unverified` (`revision-unknown`). Each of (a)–(c) is run **before `pending`** and **right before
  `released`** (the template is read OK at the first point and changes or fails at the second: the first result is
  not reused). Positive: the template read, revision known, `P'` fits → passes; no pod is ever used as a stand-in.
* U6 JSON round trip of `reservations` (and old records without it).
* U7 the reseed-switch guard (§4.5).

### 12.2 E2E on kind (no real CA)

kind cannot run a real CA. **A fake autoscaler** lives in the test harness (`E2E/`), a loop running next to the
test (same style as other helper loops in `E2E/Tests`):

* The kind cluster is created with `N` extra **standby workers** (labelled like the data workers, e.g.
  `flare-e2e/data=true`), each **tainted** `fake-ca/standby:NoSchedule` and carrying
  the zone label of its choice. A standby node does not run any test pod (no toleration).
* *Scale-up*: when the loop sees a **Pending, Unschedulable pod whose `priority >= -10` and that has no
  `nominatedNodeName`**, it picks a standby node a simulation (the same filter the CA does: tolerations ∪ the
  standby taint removed, nodeSelector, required nodeAffinity incl. zone, free requests) accepts, waits
  `provisionDelay` (test parameter), and **removes the taint** (the node "joins"). Maximum: `maxNodes` standby
  nodes may be released (CA at max).
* *Scale-down*: a released node that holds no non-DaemonSet pod for `unneededTime` and no pod with
  `safe-to-evict: "false"` is **re-tainted** (and cordoned) = removed; this is what makes the add/remove loop
  testable (E7).
* Node-in-another-zone: a standby node with a different zone label is offered first (test E8).

Scenarios (each asserts the old pod's uptime / the client's availability as the existing C-series do, and that
no reservation pod is left):

| # | scenario | assert |
|---|---|---|
| E1 | success: cordon with no spare node, switch on | `planMove` was blocked; R created; fake CA releases a standby node; R binds; the move runs; R deleted at handoff; `P'` bound to the new node; move `done`; cordoned node's pod gone; 0 reservations; the old pod served until `released` |
| E2 | switch off (default) | cordon with no spare node: no R, `FlareCordonMoveBlocked` as today (regression) |
| E3 | node never comes (fake CA `maxNodes`=0, short `waitTimeout`) | R deleted at the timeout; record `held`; Event + gauge; alert's expr true; old pod untouched; a node added by hand afterwards makes the move start and finish |
| E4 | operator restart mid-`waiting` and mid-`bound` (kill the operator pod) | one R only (same name), deadline not extended, the move completes |
| E5 | leader change mid-reservation (2 operator replicas, kill the leader), including during the handoff | the new leader adopts; no second R; `R` is collected without being recreated once `P'` exists (the overlap may last more than one pass: assert it ends at the new leader's first pass); the number of nodes the fake CA released is **reported** and ≤ the fake CA's maximum (1 expected, 2 tolerated only in the overlap case; `..._nodes_added` matches), while the request units stay ≤ `maxRequestsPerWindow` (a different count) |
| E6 | uncordon mid-way (in `waiting`, in `bound`, before `released`) | R deleted; the move cancelled/never started; node count back (the fake CA's scale-down removes the released node when empty) |
| E7 | scale-down interaction | after E1 the fake CA re-taints the drained old node and the bound-then-empty reservation node is **not** removed before the move landed (safe-to-evict); no second scale-up follows; node count settles at +0 net after the old node leaves (no loop) over a 5-minute window |
| E8 | node comes up in another zone first | R does not bind there; the fake CA's wrong node is later scaled down; the right one binds, or the timeout fires |
| E9 | a competing pending pod (same constraints, priority 0, created just before `P'`) | either `P'` wins (preemption / ordering) and the competitor stays Pending, or `P'` stays Pending (Event `...Stolen`, **no second R**, the existing `cannotPlace` path); never both bound to the room |
| E10 | R preempted by a higher-priority pod while `waiting`, and the fake CA configured with a cutoff above `R`'s priority | preempted: R recreated (attempt 2) within the caps; cutoff above: the fake CA ignores `R`, timeout → `held` (§9.1) |
| E11 | cap: two cordoned nodes at once | one reservation in flight; the second candidate waits `blocked` with the cap text until the first move is done |
| E12 | CR deleted while R is `bound` | R garbage-collected through the ownerReference |
| E13 | **negative: `R` placeable, `P'` not** (hard `hostnameSpread`/zone spread with `maxSkew` that `P'` itself exceeds on the new node; kind: a standby node in a domain where the count is already at the skew limit) | `R` binds and runs; the §4.6 check rejects; **the old pod is not released**, no `released` in the record, Event `FlareCordonMovePlacementRejected`, metric > 0; the old pod serves throughout; no second `R`; `R` collected at the end |
| E14 | a hard constraint kind the operator does not model (e.g. `matchLabelKeys`) | `R` runs; Event `...PlacementUnverified`; old pod kept; never released |
| E15 | `P'` bound in violation (a test scheduler binds it wrongly after release) | Event `...PlacementViolation`; no second `R`; move on the STUCK path |
| E16 | **negative, both check points: the old `P` would fit, the new template would not** (the StatefulSet is `OnDelete`; its template is updated after `P` was created to request more memory than the candidate node has free, or to add a hard `hostnameSpread`, in one run before `pending`, in another while `R` waits and the move is running up to just before `released`) | the check evaluates the template, not `P`: `rejected`; **the old pod is not released**, the move does not start (first run) / is held before `released` (second run); Event `...PlacementRejected`; the old pod serves throughout |
| E17 | **negative, both check points: the GET of the StatefulSet template fails** (the test RBAC/fault injection makes the read return an error; once before `pending`, once right before `released` after a successful earlier read) | `unverified` (`template-unreadable`): the old pod is kept, no `pending` (first) / no `released` (second); Event `...PlacementUnverified` and the metric > 0; when the read works again the next pass decides |
| E18 | **leader stop right after `R` is created (before `waiting` is persisted)**: kill the leader at the injected point | the new leader resumes the same attempt: one `R` (same name), **one request unit** in `reqHistory`, `waiting` written, the deadline not extended; the requests counted ≤ `maxRequestsPerWindow`; the move completes or times out normally; the number of nodes the fake CA released is reported (not asserted as a request count) |

The E2E needs: the standby workers and the fake-CA loop in `E2E/Setup.lean` (config), the switch passed as chart
values (`nodeReplacement.reserveCapacity.enabled=true`), a short `waitTimeout`, the PriorityClass from the chart.
Whether the existing kind setup can host the extra workers (`hostnameSpread=hard` already needs a worker per pod,
see `E2E/Tests/WebhookTls.lean`) is to be checked first in the implementation phase.

## 13. Phases of the implementation (after this design is approved)

1. Pure part: `Reservation` type, JSON, `capacityOnly`, build of the pod JSON, state machine step, unit tests
   (U1–U7, U10–U12). No cluster access.
2. Operator: `runNodeMoves` calls (read pods by label, create/delete with UID precondition, CAS records), the
   `released` re-check, metrics/Events, RBAC, chart (switch, PriorityClass, values, alert), env.
3. E2E harness (fake CA) and scenarios E1–E18; RUNBOOK; PR.

## 14. Decisions (answers to the review questions of revision 1)

1. **Trigger** (Q1): capacity-only **and** an actual cordon move (§2). Kept; the post-delete Unschedulable state is
   not a trigger.
2. **Overlap** (Q2): `R` is **not** released before the old pod is released/deleted; "R deleted when `P'` exists"
   stays. The short overlap is accepted with the handling of §4.4(3)–(4): no second `R`, collect `R` when `P'`
   bound first or `R` was preempted first, no claim that a leader stop gives a one-pass overlap, and (revision 3) a cap on reservation
   **requests**, consumed by a CAS before `R` is created (§5); the real bound on nodes is the pool's maximum size, not
   this cap.
3. **CR field** (Q3): chart switch only for now (§7).
4. **`safe-to-evict`** (Q4): no blanket annotation on the flared pod template (§9.3).
5. **Defaults** (Q5): off by default; 1200 s timeout, 2 attempts (before `released` only), 2 per cluster, priority
   −5 accepted; −5 is stated and checked to be ≥ the CA expendable cutoff and < the flared pod's priority (§9.1).
6. **Capacity precondition** (Q6): before 2 × 28 Gi per node, a separate precondition section (§10.1): allocatable
   minus resident pods, cpu requests, hard spread and the pool minimum checked separately; values to be filled from
   the cluster.

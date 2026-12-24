# Design: a cordon move reserves its destination capacity, so the cluster autoscaler adds a node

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
  release, delete). The reservation is deleted at the moment the recreated pod exists and needs the room.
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
   `DoNotSchedule` for `hard`), not a `podAntiAffinity`. `PodFact` models required `podAntiAffinity` only; the plan
   does not model topology spread (pre-existing gap, §8 row 12). In the production pool the rejection that the plan sees is
   memory (and cpu), not spread.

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
*Review question 1 asks the reviewer to confirm this reading.*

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
hold a flared pod", which a fresh node satisfies; on the existing six nodes they are never the reason it is pending
(capacity is). For the real flared pod `P'` later, the reservation is invisible to its spread count (R is not
`app=flare`), so `P'` sees the new node as an empty domain, which is what makes `P'` land on it under `hard`
hostname spread. Existing flared pods' anti-affinity terms select `app=flare`, so they do not repel the
reservation either.

### 4.2 The volume's zone

* **keep** plan: each `PvInfo.affinity` (already read by `planMoveCore`) is `required.nodeSelectorTerms`: an OR of
  AND-terms. The reservation's required nodeAffinity is the **cross product** with the flared pod's own terms: for
  every pair (pod term, PV term) one term whose expressions are the union. Bounded: the product is cut at 16 terms
  (more, and the reservation is not made: reason `the node terms are too many to combine`, no trigger).
* **reseed** plan: the StorageClass's `allowedTopologies` (already read: `topo` in `planMoveCore`) replace the PV's
  terms.
* No claim (tmpfs): no volume term.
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
     could see `P'` as demand that fits no node. The window is one operator pass (≤ a few seconds) against a CA
     scan interval of 10 s; if a node is added anyway, it is an extra node that the CA's scale-down removes after
     `scale-down-unneeded-time` (its cost is bounded by the caps, §5; E2E E5 counts the nodes the fake autoscaler released). The design does not claim this
     window is zero; it claims it is one pass and self-correcting. *Review question 2.*
4. **Detect a steal.** After R is deleted the operator watches `P'`: it must be **bound** (`spec.nodeName` set) to
   a node that passes `nodeReject` for it (re-run with the real placed pods, `P'` itself excluded) and, later, be
   Running as today's `resyncing` already requires. If `P'` is not bound within `stealGraceSeconds` (default 30),
   or is bound to a node that violates a constraint (an anomaly: custom scheduler), the room was taken or the
   placement is wrong: the reservation moves `handoff` → `bound`-equivalent **new attempt** (attempt+1, new name,
   `requested`), bounded by `maxAttempts` (default 2). The move stays in `deleted`/`resyncing` (the old pod is
   already gone at this point: this is the one place where the "old pod stays" rule (requirement 5) cannot hold,
   and the reason the handoff is deliberately this short). After `maxAttempts` the reservation is `held` and the
   move follows today's STUCK path (`resyncTimeoutMs`, `FlareCordonMoveStuck`, Event, alert).

Requirement 5 ("the old pod stays until the new node is Ready **and** placement is re-confirmed") holds as
follows: the old pod is released only after (a) R is **running** on `N`, which implies the kubelet reported `N`
Ready and the scheduler accepted all constraints; (b) the operator's own plan, run again with R excluded, offers
`N` (taints, selector, affinity, free requests, anti-affinity, volume zone) **and** `N` is still Ready and
schedulable; (c) both are re-checked in the pass that writes `released`, not only when the move started
(the existing `released` write is the CAS point). If (b) fails then (R unbound, `N` NotReady / cordoned / tainted /
R evicted) before `released`: the move is **not** released; it goes back to the pre-move state if it is still
`pending`/`handingOver`/`proxied`/`unserved` (cancel via the normal abort path: today's "cannot continue" handling
of the move: the serving label is restored as for a cancel) and the reservation is re-requested (attempt+1, bounded).
*Detail for the implementation phase: the re-check runs in `released`'s guard, before the pod is deleted.*

### 4.5 Guard: no reseed switch while a reservation is in play

`step` switches a keep move whose recreated pod has been Unschedulable for `unschedSwitchMs` (60 s) to reseed,
deleting the claim. During `handoff` and a re-attempt this must not happen: the pod is Unschedulable by design for
a few seconds, and a reseed needs a node as well. Change (implementation): while the move has a reservation in
`handoff`/`requested`/`waiting`/`bound`, `unschedSwitchMs` is measured from the end of the reservation (its
`phaseMs`), never from `unschedMs`.

## 5. Bounds, timeout, caps

All chart values (seconds), read as `FLARE_NODE_REPLACEMENT_RESERVE_*`:

| value | default | meaning |
|---|---|---|
| `reserveCapacity.enabled` | `false` | master switch (§7) |
| `reserveCapacity.waitTimeoutSeconds` | 1200 | `requested`/`waiting` → `held` (node never comes). Chosen above a typical node provisioning (minutes) and a CA `--max-node-provision-time` of 15 min; **measure on the pool and set** |
| `reserveCapacity.maxInFlight` | 1 | reservations in `requested`/`waiting` at once (the move is one at a time, so 1 is the natural bound; the cap protects against a bug) |
| `reserveCapacity.maxPerCluster` | 2 | reservations of any phase (`bound`/`handoff` of the running move, plus one of a stuck move) per FlareCluster |
| `reserveCapacity.maxTotal` | 4 | across all FlareClusters of the operator (a counted `kubectl get pods -l flare.gree.net/reservation` read) |
| `reserveCapacity.maxAttempts` | 2 | per pod UID: first + one re-try after a steal / a node that turned out wrong |
| `reserveCapacity.holdSeconds` | 3600 | after `held`, no new reservation for this pod UID before it (otherwise every pass would buy again); an uncordon + cordon (a new candidate request) resets it |
| `reserveCapacity.stealGraceSeconds` | 30 | §4.4 |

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
| timeout / steal exhausted | delete R, record `held` (§5) |
| operator **restart** | the record is read; each R pod is matched to its record by the name and the labels; a pod with no record (orphan) is deleted; a record whose pod is missing is recreated if the candidate is still blocked and the phase is `requested`/`waiting` (its deadline is the original `deadlineMs`: a restart does not extend it), else `gone` |
| **leader change** | as restart (the record is the lease holder's CAS write; `gen` shows who wrote it; a pass that cannot confirm the lease writes and deletes nothing, as `runNodeMoves` does today) |
| the FlareCluster is **deleted** | ownerReference garbage collection removes the pods |
| two operators briefly active (split brain) | creation is idempotent by name; deletion only of pods whose labels name this cluster; every write is under the lease check; the CAS on `status.nodeMoves` makes the second writer fail |
| a reservation Pod terminating / Failed (evicted, node failure) | `waiting`/`bound`: treated as "pod missing": recreated with the next attempt (a new name), bounded by `maxAttempts` |

Deletes use a UID precondition (the record keeps the pod's UID once seen) so a pod re-created under the same name
by anything else is never deleted by this path.

## 7. Switch and documentation

* Chart: `nodeReplacement.reserveCapacity.enabled` (default `false`) and the numbers of §5 → env
  `FLARE_NODE_REPLACEMENT_RESERVE_CAPACITY=on|off` and `FLARE_NODE_REPLACEMENT_RESERVE_*`.
* Per cluster, optional: `spec.cordonMove.reserveCapacity: true|false|absent` (CR, absent = follow the chart); a CR
  can opt in/out one cluster without changing the others. Both must be on, or the CR value `false` wins.
  *Review question 3 asks whether the CR field is worth its schema change; the chart switch alone is the minimum.*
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
| 7 | **steal** after R is deleted (another pod takes the room) | `P'` Pending past `stealGraceSeconds` | new attempt, bounded; then STUCK path (§4.4) |
| 8 | a higher-priority pod of another workload preempts R while it waits or after it is bound | R gone | treated as "R missing" (§6 last row): recreated, bounded by `maxAttempts`; the room it held went to a pod with higher priority (by priority rules the cluster's owner chose) |
| 9 | the CA scales up **twice** (R and `P'` both pending at once) | one extra node | window of one pass (§4.4(3)); bounded; removed by scale-down; E2E `E5` measures it |
| 10 | the CA scales the new node **down** while R is bound and the move has not landed | would lose the room | R has `safe-to-evict: "false"` (§9.2): the CA does not remove a node it cannot drain |
| 11 | the move is held/stuck for hours with R bound | an idle node is paid for | `boundMaxSeconds`, `maxPerCluster`, gauge, ticket alert on `held`; documented cost |
| 12 | the plan believes a node fits but the scheduler refuses (hard `hostnameSpread`/`zoneSpread`, a scheduler plugin the plan does not model): recreated `P'` Unschedulable | existing `cannotPlace` path (60 s → reseed, or STUCK) | **out of scope** of the reservation: `P'` is already visible to the CA; unchanged. A follow-up may teach `PodFact` topology spread; listed, not done here |
| 13 | the flared StatefulSet changes its requests while R waits | R has the old size | R is rebuilt from the live pod each attempt; a mismatch at `bound` (R's requests ≠ the pod's) is a re-attempt |
| 14 | the pod to move disappears / changes UID | record orphan | §6 |
| 15 | an operator version without this feature after a rollback | the pods and records stay | the old operator lists `app=flare,cluster=` only and never sees R; R pods carry the owner reference and the record is ignored; a `kubectl delete pod -l flare.gree.net/reservation=<cluster>` removes them (RUNBOOK); the `bound` node then idles until the CA removes it |
| 16 | the `PriorityClass` is missing | R would be created at priority 0 (default) | **never**: the operator checks the class exists before creating and refuses (reason in the blocked text) |

## 9. Interaction with the cluster autoscaler

1. **Expendable cutoff.** `reservation.priority` ≥ the CA's `--expendable-pods-priority-cutoff` (default -10). The
   chart's default -5 passes; a CA configured with a higher cutoff (e.g. 0) would ignore the pod, so the chart
   value must be raised with it (documented; `helm template` checks the range 0 > p ≥ -10 by default). The
   operator logs the priority it saw on the created pod.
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
   work). *Open (review question 4)*: adding `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` to the
   flared pod template through the chart (`podAnnotations`) would make the pool immune to a CA drain by
   configuration instead of by the node guard alone; it is a separate, user-visible change (a StatefulSet roll),
   so it is not part of this work.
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
* **One pod per node holds at 28 Gi only if cpu says so.** 2 × 28 Gi = 56 Gi < 58.7 Gi, so memory would admit two
  pods per node; cpu 2 × 4 = 8 equals the nominal vCPU, which is above the node's allocatable cpu (always below 8
  after system reservation; **to verify on the pool**: read `allocatable.cpu`). If it is true, one flared pod per
  node stays enforced by cpu and by the hard hostname spread; if not, only the spread keeps it, which the plan does
  not model (§8 row 12) and the sizing change to 28 Gi is a placement change the reviewer should look at
  separately.
* **Zone.** One zone: the volume's zone term equals the pool's zone; the CA's only node group is the right one.
* **Taint / label.** R carries `dedicated=<pool>` toleration and the pool label as nodeSelector/affinity (copied
  from the pod), so it can only trigger **that** pool; it will not make the CA scale another pool.
* **Headroom.** min 6 / max 14: up to 8 extra nodes. `maxPerCluster` 2 means the operator itself asks for at most 2
  at once. Back at max 8 (6 + 2) it still fits one move + one stuck move's reservation; a third cordon in a
  row waits for a human (as today), with the timeout/hold text.
* **Cost.** One extra 8 vCPU node for the duration of a move (minutes to tens of minutes), then the drained
  cordoned node is removed by the CA.
* **Requests.** R must request exactly what the flared pod requests (4 / 56 Gi); on a change to 28 Gi the next
  reservation follows (§8 row 13).
* **PV `Retain`** only matters to the reseed path; keep reuses the claim and R mounts nothing.

## 11. Metrics, Events, alerts

Gauges (same style as `cordon_move_*`):

* `flare_operator_cordon_reservations` — reservations in any live phase (0..`maxPerCluster`)
* `flare_operator_cordon_reservation_waiting_seconds` — age of the oldest `requested`/`waiting` reservation
* `flare_operator_cordon_reservation_held` — records `held` (timed out / exhausted / refused)
* `flare_operator_cordon_reservation_steals` — steals detected (this process; resets with a restart; for the E2E and
  the alert text, not an SLO)

Events (on the FlareCluster, once per record phase via the existing `announce`): `FlareCordonReservationCreated`
(Normal), `...NodeReady` (Normal), `...Released` (Normal), `...Stolen` (Warning), `...Timeout` (Warning),
`...Skipped` (Warning; cap / class missing / create refused). Logs: `NODE RESERVE <pod>@<node>: <phase> ...`.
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
  `holdUntilMs`; steal→attempt 2→attempt cap→held; caps (in-flight / per cluster / total); uncordon / pod UID
  change / cancel / switch off → gone; restart with and without the pod; orphan pod deleted.
* U5 `released` re-check (R unbound, `N` NotReady) → not released, re-request.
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
| E5 | leader change mid-reservation (2 operator replicas, kill the leader) | the new leader adopts; no second R; a steal-free landing; the count of nodes the fake CA released is 1 (no double count) |
| E6 | uncordon mid-way (in `waiting`, in `bound`, before `released`) | R deleted; the move cancelled/never started; node count back (the fake CA's scale-down removes the released node when empty) |
| E7 | scale-down interaction | after E1 the fake CA re-taints the drained old node and the bound-then-empty reservation node is **not** removed before the move landed (safe-to-evict); no second scale-up follows; node count settles at +0 net after the old node leaves (no loop) over a 5-minute window |
| E8 | node comes up in another zone first | R does not bind there; the fake CA's wrong node is later scaled down; the right one binds, or the timeout fires |
| E9 | a competing pending pod (same constraints, priority 0, created just before `P'`) | either `P'` wins (preemption / ordering) and the competitor stays Pending, or a steal is detected and attempt 2 is requested; never both bound to the room; bounded |
| E10 | R preempted by a higher-priority pod while `waiting` | R recreated (attempt 2) within the caps |
| E11 | cap: two cordoned nodes at once | one reservation in flight; the second candidate waits `blocked` with the cap text until the first move is done |
| E12 | CR deleted while R is `bound` | R garbage-collected through the ownerReference |

The E2E needs: the standby workers and the fake-CA loop in `E2E/Setup.lean` (config), the switch passed as chart
values (`nodeReplacement.reserveCapacity.enabled=true`), a short `waitTimeout`, the PriorityClass from the chart.
Whether the existing kind setup can host the extra workers (`hostnameSpread=hard` already needs a worker per pod,
see `E2E/Tests/WebhookTls.lean`) is to be checked first in the implementation phase.

## 13. Phases of the implementation (after this design is approved)

1. Pure part: `Reservation` type, JSON, `capacityOnly`, build of the pod JSON, state machine step, unit tests
   (U1–U7). No cluster access.
2. Operator: `runNodeMoves` calls (read pods by label, create/delete with UID precondition, CAS records), the
   `released` re-check, metrics/Events, RBAC, chart (switch, PriorityClass, values, alert), env.
3. E2E harness (fake CA) and scenarios E1–E12; RUNBOOK; PR.

## 14. Review questions

1. Is "the operator's cannot-place knowledge" (requirement 1) satisfied by the **blocked, capacity-only** state of
   `planMove` (§2), with the post-delete Unschedulable state deliberately not a trigger?
2. §4.4(3): the one-pass window in which `P'` is pending while R still holds `N` can add a node twice. Accept it
   (bounded, self-correcting), or require that the operator delete R **before** it deletes `P`, giving up
   "R deleted when `P'` is created" (then the room is free for a longer window, the steal risk is larger)?
3. A per-cluster CR field `spec.cordonMove.reserveCapacity` besides the chart switch: wanted?
4. Add `safe-to-evict: "false"` to the flared pod template (§9.3), as a separate change?
5. Defaults: `waitTimeoutSeconds` 1200, `maxAttempts` 2, `maxPerCluster` 2, priority -5.
6. The pool's allocatable cpu (§10): verify by the reviewer/operator side before the sizing change to 28 Gi.

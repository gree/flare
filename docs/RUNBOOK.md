# Flare Operator Runbook

## Upgrading a release (READ THIS FIRST) {#upgrading}

The CRDs live in `templates/crds.yaml`, gated by `crds.install` — **not** in
Helm's install-only `crds/` dir. So whoever owns them (`crds.install=true`)
carries schema changes on `helm upgrade`; the old trap where `helm upgrade`
silently skipped CRDs (and patches to new fields like rocksdb/circuitBreaker
were PRUNED) is gone. Which release owns the CRDs depends on the layout:

- **Standalone / single cluster** (`crds.install=true`, the default): `helm
  upgrade` applies CRD schema changes in-band. Nothing extra to do.
- **Multi-cluster / multi-operator**: a dedicated `flare-crds` release owns the
  CRDs and every instance runs `crds.install=false`. **Upgrade `flare-crds`
  FIRST, then the instances** — an instance upgrade cannot carry a schema
  change. See [Multi-cluster CRD ownership](#multi-cluster-crd-ownership).

Standalone upgrade:

```bash
# Helm >= 3.14: the new chart's defaults, then the release's values on top
helm upgrade flare ./helm/flare-operator -n flare-system --reset-then-reuse-values \
  --set image.tag=<version> --set cluster.image.tag=<version>
# or pass the release's values file explicitly (no --reuse-values):
helm upgrade flare ./helm/flare-operator -n flare-system -f <values.yaml> \
  --set image.tag=<version> --set cluster.image.tag=<version>
# CRDs upgrade in-band because crds.install defaults to true.
```

From rc82, read [From rc82 to rc83](#upgrade-rc82-rc83) first.

**Do not use `--reuse-values` for the first upgrade from rc68 or older.** It
builds on the old release's values and ignores the new chart's defaults. The
values added since rc68 (`nodeGuard`, `nodeReplacement`, `legacyMasterSwitch`)
are then missing: the templates that read them fail to render, or render
with the node guard and the cordon move off. Check the rendered result
before applying (`helm template` / `helm diff`): the operator Deployment has
`FLARE_NODE_GUARD=on` and the `<release>-flare-operator-node-guard-<ns>`
ValidatingWebhookConfiguration exists.

**What the upgrade does to the flared pods.** The flared StatefulSet uses
`updateStrategy: OnDelete`: applying the chart replaces no pod. The operator
replaces the pods that are not on the StatefulSet's update revision, one at a
time, the highest ordinal first and a master last through the ordered
handover, and only while every partition has its master and its replicas
Active, Ready and caught up (details: [node guard](#node-guard)). Follow it in
the operator log:

```bash
kubectl -n <ns> logs deploy/<release>-flare-operator | grep 'ROLLING:'
#   ROLLING: delete <pod> (...)                 one pod replaced
#   ROLLING: waiting (...)                      why it is not replacing now
#   ROLLING: idle (every pod is on the update revision)   done
kubectl -n <ns> get sts <cluster>-nodes -o jsonpath='{.status.updateRevision}'
kubectl -n <ns> get pods -l app=flare -L controller-revision-hash
```

It is done when every flared pod's `controller-revision-hash` equals the
update revision. To stop it, set `FLARE_OPERATOR_ROLLING=off` in the
operator's `env` (values `env:`); pods are then replaced by hand, one at a
time, with graceful deletes ([node guard](#node-guard)). With `replicas: 1`
(no replica) a master has nobody to hand over to: rolling waits on it and
the master is not replaced.

**Under ArgoCD server-side apply (`ServerSideApply=true`), own
`updateStrategy` first.** A StatefulSet created by an rc68-or-older chart
holds `updateStrategy.rollingUpdate.partition: 0`, a default the API server
filled in that no field manager owns. Server-side apply removes only fields
its manager owns, so applying the new chart (`type: OnDelete`, no
`rollingUpdate`) keeps `rollingUpdate` and the StatefulSet is refused:
`spec.updateStrategy.rollingUpdate: Invalid value: …: only allowed for
updateStrategy 'RollingUpdate'` (the ArgoCD diff shows it as an error). Do it
in two syncs:

1. Read the live value first and copy it exactly (it is not always 0):

   ```bash
   kubectl -n <ns> get sts <cluster>-nodes -o jsonpath-as-json='{.spec.updateStrategy}'
   # [
   #     {
   #         "rollingUpdate": {
   #             "partition": 0
   #         },
   #         "type": "RollingUpdate"
   #     }
   # ]
   ```

   (`jsonpath-as-json` prints JSON, wrapped in a list; the output above is
   from kubectl 1.36.3. Plain `jsonpath` prints this map as JSON or as
   `map[…]` depending on the kubectl version.) pf-dev had `partition: 0`.

   Patch the flared StatefulSet in the overlay with that value
   (`updateStrategy: {type: RollingUpdate, rollingUpdate: {partition: <live
   value>}}`) and nothing else: keep the chart version, the images and every
   other value as they are, so this sync carries no other change. Before
   syncing, the diff (ArgoCD diff, or a server dry-run) must show no change
   to the StatefulSet's `spec` — in particular none to `updateStrategy` and
   none to the pod `template`. **If it shows any, stop and find out why**: the
   strategy is still `RollingUpdate`, and with `partition: 0` every ordinal is
   up for update, so a template change synced now replaces the pods by the
   StatefulSet controller (no handover, the master included) before the move
   to `OnDelete`. After the sync, check that `metadata.generation` did not
   change, that no pod was replaced, and that `managedFields` shows ArgoCD's
   manager owning `updateStrategy.type` and `rollingUpdate.partition`.
2. Remove that patch together with the chart upgrade and sync. ArgoCD drops
   the `rollingUpdate` it owns and the strategy becomes `OnDelete`; check
   `spec.updateStrategy` is `{"type":"OnDelete"}` before the operator starts
   replacing pods (`ROLLING:` in its log).

pf-dev did this for rc70 (moc2-k8s #10343, then #10332). helm's three-way
merge does not need it.

**First upgrade from rc68 or older: `legacyMasterSwitch`.** A master running
an rc68-or-older flared cannot be handed over without possible loss, so by
default the operator does not replace it: rolling waits with
`ROLLING: waiting (master … runs a flared from before the ordered handover …)`
and the node guard refuses its delete. To accept that risk for this upgrade:

1. Upgrade with `--set legacyMasterSwitch=true` (operator env
   `FLARE_OPERATOR_LEGACY_MASTER_SWITCH=allow`).
2. Wait out the operator's startup grace (`FLARE_STARTUP_GRACE_SECONDS`,
   default 120 s, counted from when it became leader). Until then the log
   says `… it is replaced only after the operator's startup grace, when the
   drain is active` and nothing is deleted.
3. Each such master is then deleted for the drain's promotion, only while a
   caught-up replica exists (`ROLLING: delete … NOT loss-free`). Writes the
   master acknowledged but had not forwarded can be lost.
4. Once every flared pod runs the new release (`ROLLING: idle (every pod is
   on the update revision)`), upgrade again with `legacyMasterSwitch=false`.

See also [Upgrading from rc68 or older](#node-guard) under the node guard.

**The default copy count is now 3 (`cluster.replicas`, was 2).** A release
that never set `cluster.replicas` gets one more flared pod per partition on
this upgrade (memory and pods x1.5); the new pods join as replicas and
rebuild from their masters. To keep 2 copies, set `cluster.replicas: 2`
before upgrading — cordon moves are then blocked unless
`nodeReplacement.minCopies: 2` ([cordon moves](#cordon-move)). A release that
sets it already (pf-dev) is unchanged.

**The webhook during an upgrade.** The node guard judges StatefulSet UPDATEs
too (`failurePolicy: Fail`). An update that does not reduce `replicas` is
allowed, but while no operator leader answers (for example the operator
Deployment is rolling in the same upgrade) the call itself fails and Helm
reports `failed calling webhook "statefulsets.node-guard.flare.gree.net"`.
Run the same upgrade again once the operator is Ready.

Verify the schema took: `kubectl patch flarecluster <name> --dry-run=server
--type=merge -p '{"spec":{"circuitBreaker":{"tripThresholdPercent":50}}}'`
must NOT warn about unknown fields.

**Argo CD with server-side diff: a new chart DEFAULT on the CR breaks the
sync.** Argo CD dry-runs the new FlareCluster against the CRD that is
installed now, before it applies anything. When the new chart both adds a
field to the CRD and fills it by default (rc64: `spec.rocksdb.maxTotalThreadQueue:
200000`), the dry run against the old CRD fails with `field not declared in
schema`, the app is stuck in a comparison error, and the CRD never gets
installed. Roll in two steps: first the new version with the field removed
from the CR (a kustomize JSON patch `op: remove`; a values `null` is not
enough, the chart renders `spec.rocksdb` with `toYaml` and keeps the key),
then drop the patch once the new CRD is in. Check the PR's diff report for
the instance before merging (pf-dev PR moc2-k8s#9362).

### From rc82 to rc83 {#upgrade-rc82-rc83}

**Before you start.**

- Every flared pod is `1/1`, the last `ROLLING:` line is `idle (…)` (or there is
  none), no `HANDOVER` is running, and `status.nodeMoves` has no move other than
  `done` / `cancelled`.
- **No rebuild is parked** (`flare_node_rebuild_parked` is 0 on every pod). The
  rc83 operator grants a copy discard only to a flared that reports its rebuild
  attempt, and an rc82 flared does not. A parked rc82 replica is then only
  resumed without a discard. It stays not Ready, and rolling waits for it.
  Replace it as in [A rebuild parked on `no_space`](#rebuild-no-space), step 2.
  The same applies if an rc82 replica parks during the upgrade. (Read from the
  code; no test covers this pair.)
- Do **not** add the new `cluster.rocksdb` keys (below) in this upgrade. An rc82
  flared rejects a config file with an unknown key: a reload fails and a restart
  does not start.
- Take a backup (docs/BACKUP_RESTORE.md).

**What changes in behaviour.**

- **A redundant copy is discarded before the rebuild, not only when it parks.**
  On by default. rc82 discarded a copy only for a rebuild parked on `no_space`.
  In rc83 a rebuilding replica that holds keys waits up to 30 s for the
  operator's verdict. If the partition has a master and another Active replica
  of the master's history, its copy is wiped **before** the new one arrives
  (`REDUNDANT COPY DISCARD GRANTED before the first rebuild: …`). The rebuild
  then needs room for one copy plus the reserve. If the rebuild fails after
  that, this replica is empty until a later attempt succeeds. Turn it off with
  `FLARE_OPERATOR_REDUNDANT_COPY_DISCARD=off` in the operator's `env`. It needs
  `FLARE_POD_UID` on the flared pods; the rc82 chart already sets it, an older
  chart does not. Details: [#rebuild-no-space](#rebuild-no-space).
- **Concurrent seed.** A full copy now reads the master's WAL while the snapshot
  arrives. Both ends must run rc83: master and rebuilding replica in the
  cluster, master and standby outside it. Any other pair copies serially, as
  before ([the table](#standby-seed-switches)). An rc82 standby with an rc83
  master keeps the whole-serve pin.
- **The operator's lease keeper.** rc83 fixes a fault of the rc82 one: after
  many hours of renewals the leader could lose the Lease or crash.

**What is new in the CR and the chart.**

| item | default | note |
|---|---|---|
| `spec.rocksdb.snapshotAttachPin`, `snapshotServeSlotsInCluster`, `snapshotServeSlotsExternal`, `seedAttachTimeoutMs` | unset (flared: on, 1, 1, 120000) | new CRD fields. Set them only after every pod runs rc83 ([#standby-seed-switches](#standby-seed-switches)) |
| `nodeReplacement.reserveCapacity.*` | off | [capacity reservation](#cordon-reservation). On, it also creates the PriorityClass `flare-reservation` (cluster-scoped) |
| `monitoring.prometheusRule.concurrentSeed.enabled` | off | the concurrent seed alerts |
| ClusterRole | always | adds `pods` `create`, `priorityclasses` `get`, `controllerrevisions` `get`. With `rbac.create=false`, add them yourself |

**Order.**

1. Multi-cluster layout only: upgrade `flare-crds` first ([above](#upgrading)).
2. `helm upgrade` with the rc83 chart and both image tags (`0.1.0-rc83`). The
   chart brings the CRD and the ClusterRole, so upgrade it, not only the images.
   The operator Deployment rolls; the operator then replaces the flared pods one
   at a time, masters last.
3. Check (below).
4. External standbys, one host at a time
   ([#standby-upgrade](#standby-upgrade)).
5. Only then, if wanted, set the new `cluster.rocksdb` keys.

**Check.**

```bash
kubectl -n <ns> logs deploy/<release>-flare-operator | grep -E 'ROLLING:|REDUNDANT COPY'
kubectl -n <ns> get pods -l app=flare \
  -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl -n <ns> get flarecluster <name> -o jsonpath='{.status.conditions}'
```

Done: `ROLLING: idle (every pod is on the update revision)`, every pod Ready on
the rc83 image. On PVC a rolling upgrade usually catches replicas up from the
WAL and takes no full copy, so the seed counters may stay 0. After a full copy
between two rc83 pods the master's `seed_reader_attached_total` has risen.

**What is tested.** E2E `prev-rollback` R1 raises the operator, then the flared
image, from rc82 under write load (PVC, 1 partition, 3 copies, images set with
`kubectl`). `wal-standby-upgrade` upgrades a following standby;
`wal-standby-seed-old-master` / `-old-standby` run the mixed seed pairs. Not
verified: an rc82 → rc83 upgrade through `helm upgrade`, or on tmpfs.

### Rolling a release back {#rollback}

**A `helm rollback` to rc68 or older is not loss-free.** The rc68 chart has
no `updateStrategy`, so the StatefulSet goes back to the Kubernetes default
`RollingUpdate`, and the node-guard webhook is removed. The StatefulSet
controller then replaces EVERY flared pod itself, highest ordinal first,
masters included, with no ordered handover: each master goes through the
drain's promotion, and acknowledged writes it had not forwarded can be lost.
On tmpfs every replaced pod also reseeds its copy. Nothing stops it: the
webhook is gone, and the StatefulSet controller is a trusted requester anyway.

Before any rollback:

- No cordon move in progress: `kubectl get flarecluster <name> -o
  jsonpath='{.status.nodeMoves}'` shows no move other than `done` /
  `cancelled` (uncordon and wait, or let the moves finish).
- No handover running (`HANDOVER` in the operator log) and no rolling in
  progress (the last `ROLLING:` line is `idle (…)`).
- Take a backup (docs/BACKUP_RESTORE.md).

Prefer, when only the operator has to go back: keep the new chart and roll
back only the operator image, with the features it does not have turned off.

```bash
helm upgrade flare ./helm/flare-operator -n <ns> --reset-then-reuse-values \
  --set image.tag=<old version> \
  --set nodeGuard.enabled=false --set nodeReplacement.enabled=false
```

The StatefulSet stays `OnDelete`, so no flared pod is replaced. An rc68 or
older operator does not replace pods (it has no rolling) and does not serve
the webhook, so `nodeGuard.enabled=false` is required (otherwise every delete
and eviction of the release's flared pods is refused); the chart
refuses `nodeReplacement.enabled` without the guard. Any flared change after
that is by hand: graceful deletes, one pod at a time, a master last. This
combination is not exercised by a test.

The node map format is unchanged since rc68. For an operator older than the
history record, see
[Rolling the operator back past the history record](#history-record).

### Going back from rc83 to rc82 {#rollback-rc82}

Do the checks of [Rolling a release back](#rollback) first. Also wait until no
replica is rebuilding.

**Take these out while everything is still rc83.**

1. **Remove** `snapshotAttachPin`, `snapshotServeSlotsInCluster`,
   `snapshotServeSlotsExternal` and `seedAttachTimeoutMs` from
   `cluster.rocksdb` / `spec.rocksdb` (reused Helm values keep a key that was
   given with `--set`: pass `--set cluster.rocksdb.<key>=null`). Removing is required:
   `snapshotAttachPin: false` still writes a key, and **an rc82 flared does not
   start with a key it does not know.** Check that no `rocksdb-snapshot-attach-pin`,
   `rocksdb-snapshot-serve-slots-*` or `seed-*` line is left, hand-added ones too:

   ```bash
   kubectl -n <ns> get configmap <cluster>-config -o jsonpath='{.data.extra\.conf}'
   ```

2. Set `nodeReplacement.reserveCapacity.enabled: false` and wait until
   `kubectl get pods -n <ns> -l flare.gree.net/reservation` is empty. An rc82
   operator never sees these pods.

`snapshotAttachPin: false` and `seed-concurrent-wal = off` are for a problem
with the concurrent seed **while you stay on rc83**
([#standby-seed-switches](#standby-seed-switches)). They are not a step of this
rollback.

**Roll back.** Keep the rc83 chart and CRDs and put back both image tags. This
is closest to what is tested:

```bash
helm upgrade <release> ./helm/flare-operator -n <ns> --reset-then-reuse-values \
  --set image.tag=0.1.0-rc82 --set cluster.image.tag=0.1.0-rc82
```

The rc82 operator replaces the flared pods one at a time. A `helm rollback` to
the rc82 chart also removes the new CRD fields and RBAC; it is not tested.

**What rc82 does with what rc83 left.**

- `copy.discarded` (a discard that was cut short): rc82 knows the marker. It
  finishes the wipe at start, and the copy is not promotable until a verified
  copy is switched in. Do not delete the file.
- Redundant discard: back to parked rebuilds only. An rc83 flared that still
  waits for a verdict gets none from the rc82 operator and goes on after 30 s.
- `rebuild-spool-*` directories: rc83 removes them when an attempt ends and at
  process start. rc82 does not know them. One left on a PVC by an rc83 flared
  that was killed mid-rebuild stays and uses disk.
- Serves: an rc82 master keeps the whole-serve pin. An rc83 standby with rc82
  masters copies serially; it may stay on rc83.

**Taking an external standby back to rc82 too** (only if needed; not tested in
place). First check `STANDBY_STATE` of every partition: `phase following` and
**no `spool` line** (an rc82 standby cannot read a state file with that line).
Remove `seed_concurrent_wal`, `seed_spool_dir`, `seed_spool_max_bytes`,
`seed_spool_max_lag_s` and `seed_reader_max_bps` from `standby.conf`: an rc82
standby does not start with a key it does not know.

**What is tested.** E2E `prev-rollback` R2: after the upgrade and one full copy
by concurrent seed, the operator and flared images go back to rc82 under write
load; every acknowledged write is on every copy, the copies are equal, no
reserved key shows and no flared restarts (PVC, 1 partition, 3 copies).
`prev-rollback-standby-old` / `-new`: an rc82 standby with rc83 masters, and an
rc83 standby with rc82 masters (follow, reconnect, planned handover). The suites
take the tag from `FLARE_E2E_PREV_TAG` (default `0.1.0-rc82`). Not covered:
tmpfs, several partitions, `helm rollback`, the new `rocksdb` keys, cordon
moves or reservations, and an in-place downgrade of a standby.

## On-call overview {#on-call}

On-call procedures for the Lean-operator-managed Flare cluster. Alert names
match `helm/flare-operator/templates/prometheusrule.yaml` (the chart's rules).
`deploy/monitoring/prometheus-rules.yaml` holds only five of them
(MasterMissing, CircuitBreakerTripped, PrepareStuck, OperatorAbsent,
DeadNodeChurn); use the chart's rules.

Quick orientation:
- Control plane = the operator (leader-elected, FSM tick every 5s). Data
  plane = flared pods (StatefulSet `<cluster>-nodes`). **The data plane keeps
  serving with its last topology even if the operator dies** — control-plane
  incidents are urgent but not instant data outages.
- The operator's view: `printf 'node sync\r\n' | nc <operator-svc> 12120`
  (roles: 0=master 1=slave 2=proxy; states: 0=active 1=prepare 2=down).
  A TCP connect on 12120 does not mean the index is served: while the operator
  waits for the first-build approval it answers every request with
  `SERVER_ERROR first_build_approval_pending`. The index is served only if
  `node sync` returns NODE lines ending in `END` (the SAF-09 E2E checks use
  exactly this).
- Useful log greps (operator): `CIRCUIT BREAKER TRIPPED`, `LEASE CHECK`,
  `LEASE FENCE`, `WARNING: node .* Prepare`, `Promoting Slave`,
  `topology changed` ([lease check](#lease-check) explains the two LEASE
  lines).
- flared data-plane greps: `reconstruction via WAL`, `truncate skipped`,
  `truncating local storage`, `master_id`.

---

## FlareMasterMissing (critical) {#master-missing}

A partition has no Active master → its key range takes no writes.

1. `node sync` (above): which partition, and what state is its former
   master in?
2. Normal failover takes < 60s after dead detection. If the alert fired,
   something blocked it:
   - **Startup grace**: within ~120s of an operator (re)start dead detection
     is off by design. If the operator just restarted, expect self-heal at
     grace end; don't intervene before that.
   - **Circuit breaker tripped** → follow [circuit-breaker](#circuit-breaker).
   - **No promotable replica** (`No Slave available for promotion` in logs):
     the partition's slaves are dead/Prepare. If pods exist with PVC data,
     they will re-register and be re-assigned; if data is lost on all
     replicas → restore from backup (docs/BACKUP_RESTORE.md).
3. Verify recovery: `node sync` shows an Active master per partition AND a
   test write succeeds through it.

## FlareMasterRefusesToServe (critical) {#master-refuses}

Meaning: the node map makes this pod a master, but flared refuses to act as
one (`stats`: `promotion_refused 1`; flared log `PROMOTION REFUSED by this
node: <reason>`). Reads and writes for its partition fail. `FlareMasterMissing`
does NOT fire (the map has a master). The value is read from the node itself;
an unreachable node is not reported here (see `up` / FlareNodeUnhealthy).

Reasons (in the log): the copy is being rebuilt / parked / part-way /
quarantined / its identity records disagree, or a RESTORED copy of another
partition / without a partition binding (RUNBOOK#restore-refused).

Do: read the reason. A transient one (a rebuild finishing) clears when the
node is re-mapped; a restored copy of the wrong partition needs the right
backup. Nothing is promoted or removed automatically because of this alert.

## FlareCircuitBreakerTripped (critical) {#circuit-breaker}

≥ the configured fraction (default 50%) of Active nodes died at once —
suspected AZ event. The operator INTENTIONALLY pauses failover (mass
promotion during an AZ flap causes more damage than it fixes). Surviving
nodes keep serving their partitions.

1. Confirm scope: `kubectl get pods -o wide` — is a zone/nodepool gone?
   Check cloud/AZ status.
2. **Do nothing to the operator.** It re-evaluates every 5s and resumes
   automatically once the dead fraction drops below the threshold (pods
   rescheduling back is usually enough). The old log text demanding an
   operator restart was wrong and has been removed.
3. If capacity will NOT return (permanent zone loss): scale the StatefulSet
   so the surviving fraction exceeds the threshold, or (measured decision)
   lower `spec.circuitBreaker.tripThresholdPercent` to let failover proceed
   with the replicas that remain. Expect reconstruction load after resume.
4. Post-incident: verify one Active master per partition and PVC data
   intact (spot-check keys), then review
   `flare_operator_dead_nodes_detected_total`.

## FlarePrepareStuck (warning) {#prepare-stuck}

A node has been reconstructing (Prepare) beyond the watchdog threshold
(~1h). Prepare nodes never serve and are exempt from dead detection, so
nothing else will surface this.

1. Identify the pod (operator log line names it) and read its flared logs:
   look for `reconstruction via full dump`, connection errors to its source,
   or a silent stall.
2. Large datasets legitimately take hours — check `curr_items` growth via
   `printf 'stats\r\n' | nc <pod-ip> 12121`. Growing → leave it alone.
3. Genuinely stalled (source died mid-copy, no progress): delete the pod.
   It re-registers and reconstruction restarts against the current master.
   With a PVC and matching lineage the WAL path makes the retry incremental.

## FlareOperatorAbsent (critical) {#operator-down}

No operator metrics. Data plane still serves, but failover/scaling/config
propagation are dead.

1. `kubectl -n flare-system get pods -l app=flare-operator` — CrashLoop?
   Check logs; `lease lost` exits are normal single restarts (Deployment
   restarts it; a standby replica takes the lease if replicaCount ≥ 2).
2. After recovery the operator reloads state from the `<cluster>-node-map`
   ConfigMap; the cluster shape must NOT churn (verified by the
   operator-restart e2e). A fresh 120s dead-detection grace follows — factor
   it into any concurrent incident.
3. While no operator leader answers, the node guard fails closed for the
   release's own objects: deletes and evictions of its flared pods
   (`kubectl drain` of their nodes included) and changes of its StatefulSet
   are refused. Other pods and StatefulSets of the namespace are not affected
   (the webhooks' `matchConditions`). See
   [The operator is down](#node-guard-operator-down).

## `LEASE CHECK: authority NOT confirmed` (mid-pass lease check) {#lease-check}

The leader renews its 15 s lease at the top of every pass, but a pass can
outlast it. So right before each action that only the leader may take — a
topology broadcast, a write of the authoritative history, a step of an
ordered handover (and a rolling or cordon-move delete), the empty-master
self-heal delete — the operator re-checks the lease **now**
(`holdLeaseNow`, `StateMachine/LeaseFence.lean`): it reads the lease and
renews it. The lease counts as held only when

- the lease still names this pod as holder, **and**
- the renew succeeded, **and**
- at least 5 s of the 15 s lease are left, counted from **before** the renew
  was sent (the renew must answer within 10 s).

A failed or late renew is **not** held: the read before it is no evidence
once the call took that long, and a standby may have taken the lease
meanwhile. The gated action is then skipped and retried on the next pass;
nothing is lost, it is only delayed. Logs:

```
LEASE CHECK: authority NOT confirmed — the renew took <ms>ms, less than 5000ms of the 15s lease left; the gated action is skipped
LEASE CHECK: authority NOT confirmed — the renew failed after <ms>ms (<error>); the gated action is skipped
```

followed by the caller's line, e.g. `LEASE FENCE: the lease was not confirmed
(…) — suppressing topology broadcast (vA → vB); held for retry`,
`LEASE FENCE (<why>): the lease was not confirmed (…); v<N> held for retry`,
`CRITICAL: the authoritative history is NOT written: this pod's lease was not
confirmed …`, `ROLLING: the lease could not be confirmed …` or `NODE MOVE:
the lease could not be confirmed …`. A `LEASE FENCE` line **without** a
`LEASE CHECK` line just before it means the lease read named another holder
(a real leadership change: expect `LOST LEASE -- exiting` at the next loop
top and a restart, see [operator-down](#operator-down)) or the lease could
not be read at all (`lease fence …: getLease failed (…)` just before it).

What it means operationally: almost always a **slow kube API** (the renew is
one PATCH). The leader normally keeps its lease — it renews again at the top
of the next pass — so a single line is harmless. **Repeated lines** mean the
API server answers slower than ~10 s: while it lasts, map broadcasts,
history writes and handovers stay held (the data plane keeps serving the last
map), so failovers are delayed. There is no metric and no alert for it; check
the apiserver (latency, throttling, etcd) and the operator pod's network.
Do not restart the operator for it: a new leader faces the same API.

## FlareDeadNodeChurn (warning) {#dead-node-churn}

Repeated dead-node detections without a breaker trip: usually crash-looping
flared pods (OOM, bad storage) or node pressure. Check pod restart counts
and events; fix the underlying cause. Churn is safe for data (promotion
only ever selects live, data-bearing replicas) but each cycle costs
reconstruction bandwidth.

## FlareNodeUnhealthy (critical) {#node-unhealthy}

A node's POD IS PRESENT but it stopped being Ready long enough that the
operator treated it as dead and failed over. The gauge
(`flare_operator_nodes_unhealthy`) counts NotReady nodes only: a Ready node
the operator cannot connect to is
[FlareNodeUnreachableFromOperator](#node-unreachable) instead. This is NOT a rescheduling
event — the pod is there, so the flared PROCESS is broken: segfault (the
container restarts under the same pod name and IP), a hang, or a wedge.
Before this detection existed the operator's only liveness signal was pod
existence, so such a node stayed Active indefinitely: the master kept
proxying writes into a dead socket and a crashed MASTER got no failover.

1. Which node, and did the container restart?
   `kubectl -n <ns> get pods -o wide` — a non-zero RESTARTS with
   `lastState.terminated.exitCode` 139 (SIGSEGV) or 137 (OOMKill) tells you
   which. Read that pod's previous logs: `kubectl logs <pod> -c flared
   --previous`.
2. Confirm the failover landed: `node sync` shows an Active master for the
   partition, and the promoted node is the data-bearing one.
3. Recovery is automatic — the container restarts (kubelet liveness is a
   tcpSocket probe, ~30s), flared re-registers, goes Prepare, catches up via
   WAL, and returns Active. If it does not, see
   [node-down-stuck](#node-down-stuck).
3b. **If the log says the master was KEPT** (`CRITICAL: master <key> is NOT
   SERVING or UNREACHABLE … has NO reachable promotable successor — kept as
   master`), the partition has no replica to promote, so the
   operator deliberately did not demote it: demoting would only make the
   partition masterless sooner and break the returning process's clean
   rejoin. Note `FlareMasterMissing` will NOT fire here (the map still shows
   a master) — this alert is the signal. The partition serves nothing until
   that process comes back; if it will not, restore from backup
   (docs/BACKUP_RESTORE.md). Standing fix: run the partition with a replica.
4. **Check for divergence caused by the outage**: while the node was dead the
   master dropped the writes it could not forward. Look at
   `flare_node_proxy_write_dropped` on the master over the incident window
   (see [proxy-write-dropped](#proxy-write-dropped)).
5. If the exit code was 139, capture the log line before the crash and file
   it — flared should not segfault.

## FlareNodeUnreachableFromOperator (critical) {#node-unreachable}

The operator cannot open a TCP connection to a node that K8s still reports
Ready. The node may well be serving clients — what is broken is at least the
**operator→pod path**, so topology pushes are not landing and that node
keeps running on whatever map it last received. Since spec 12 the operator
also acts on it (below): the alert's summary says when it did not fail the
node over (a master kept without a reachable successor, or the guard: no node
reachable).

Nothing else sees the path itself: the readiness probe runs inside the pod
(kubelet asking flared about itself) and the operator's stats probes travel
through the API server, so both stay green.

**What the operator does (spec 12, as the EC2 index server does).**

- **Probe.** At most once per 5 s, the operator lists the flared pods and
  opens a TCP connection to port 12121 of every Ready, non-Terminating pod of
  that same listing and asks for its `version` (1 s in all for the connect
  and the `VERSION …` answer): a flared that accepts connections but does
  not answer (wedged, stopped) fails the probe like an unreachable one. If the
  listing fails, nothing is probed and nothing is decided that round
  (`reachability: pod listing failed (...) — no probe and no down decision
  this round`). A failure streak belongs to one pod UID: a recreated pod
  starts from zero.
- **Down after 3 failed probes in a row** (~15 s), for an Active master or
  slave:
  - a **slave** is marked down (proxy) and the rebuild path builds another
    copy: `UNREACHABLE: <key> (<role>) failed 3 consecutive operator probes —
    marked down (proxy) …`;
  - a **master** is marked down only when the failover itself would promote
    a successor (`UNREACHABLE: master <key> failed 3 consecutive operator
    probes — marked down if a reachable slave of its partition can be
    promoted, otherwise kept as master …`). The decision and the promotion
    use the same candidate list (`K8sReconciler.failoverCandidates`): an
    Active slave of the partition whose pod is present, not itself
    unhealthy, unreachable or down, with no replica repair held on it, not a
    follower known unfit (continuous-replication evidence, R3 source
    eligibility 0 or unreadable, a promotion-evidence class other than
    eligible / legacy / empty, pod not Ready) and not promotion-blocked. An
    unproven follower or a standby slave still counts (tried last; an
    unproven one is logged `PROMOTION NOT LOSS-FREE`). The masterless
    refill's choices (a Prepare or data-bearing last resort, the history
    holder) do not count: the refill commits after the demotion, so a
    refusal there would leave the partition without a master. Without a
    successor the master is **kept**: `CRITICAL: master <key> is NOT SERVING
    or UNREACHABLE … has NO reachable promotable successor — kept as
    master`.
    **Exception, the lag hold:** a follower excluded only as unfit (live,
    holding data, not repair-held, not promotion-blocked) is the
    [failover lag hold](#failover-lag-hold)'s case. The master is marked
    down, the partition is reported `has NO master` while the ex-master's
    wait runs, and the follower is seated `NOT LOSS-FREE` when the wait
    expires. Keeping the master would never start that wait.
  - **What the check cannot see:** the refusals the commit makes from fresh
    reads (R3 unreadable at commit, the successor's pod / boot / copy
    changed since it was read, a different classification at commit, the
    authoritative history not KNOWN, HELD, an intent pending or not
    persistable). Each aborts the whole pass (`CRITICAL: PROMOTION ABORTED
    for <key>: … nothing from this pass is committed`), the demotion
    included: the old master stays master in the map and the next pass
    decides again. The partition is not left masterless, but it serves
    nothing while the aborts repeat; the abort message, not the "kept"
    message, is then the signal.
  - Down nodes go through the same dead detection as NotReady ones, so the
    [circuit breaker](#circuit-breaker) applies to them too.
- **Guard: no node reachable.** When every probed node fails, the fault is
  taken to be on the operator's side (API, network): nothing is marked down,
  no master is promoted, and every streak restarts. Log:
  `CRITICAL: the operator cannot reach ANY of the N flare node(s) it probed …
  NO node is marked down and no master is promoted (alert only) until a node
  answers`. The gauge `flare_operator_no_node_reachable` is 1 meanwhile and
  the alert `FlareOperatorReachesNoNode` fires after 2 min (spec 12: alert
  only). Check the operator pod's network and the API server first; the flare
  nodes themselves are probably fine.
- **Back again.** A node marked down for unreachability that answers the
  latest probe round again is restarted (graceful pod delete) after 3
  passes, not after the stuck-down wait: `REACHABLE AGAIN: <key> … restarted
  now to re-register`. The restart has the same gates as the stuck-down
  recovery ([node-down-stuck](#node-down-stuck)): every partition has an
  Active master and the breaker is not tripped. The pod re-registers, goes
  Prepare and catches up.

While the path is cut the operator logs, about every 30 s, `CRITICAL: node
<key> is READY but the OPERATOR cannot connect to it (<n> consecutive probes,
~<s>s) …`.

**The alert.** `flare_operator_nodes_unreachable` counts the Active masters
and slaves with at least one failed probe in a row. A node marked down
(proxy) leaves the count, so with `for: 5m` the alert means a node stayed
unreachable WITHOUT being failed over: typically a master kept for lack of a
promotable successor (or failover paused by the circuit breaker).

**A demoted master that is cut off keeps its old map.** It never receives
the map that demoted it, so clients that still reach it can keep writing to
it until it is restarted — when it answers again (3 passes) or by the
stuck-down recovery (`FLARE_DOWN_RESTART_CYCLES`). Those writes are not on
the new master. Fix the path quickly, or delete that pod (step 5).

1. Establish which side is broken. From the operator pod:
   `kubectl -n <ns> exec deploy/<release>-flare-operator -- sh -c 'timeout 3
   bash -c "</dev/tcp/<pod-ip>/12121" && echo ok'`. Then try the same from a
   different pod in the namespace. If only the operator fails, suspect its
   node's networking or a NetworkPolicy.
2. Check whether the node is actually serving: `printf 'stats\r\n' | nc
   <pod-ip> 12121` from a debug pod, and look at its request rate.
3. Compare what that node believes with what the operator committed:
   `printf 'stats nodes\r\n' | nc <pod-ip> 12121` versus
   `kubectl -n <ns> get cm <cluster>-node-map -o jsonpath='{.data.nodeMap}'`.
   A mismatch confirms it is running on a stale map.
4. Fix the path (CNI, NetworkPolicy, node networking). Once it answers, a
   node that was marked down is restarted automatically (above); one that
   was kept receives the next topology push.
5. If the path cannot be fixed quickly and the node's role is wrong in a way
   that matters (it believes it is master for a partition someone else now
   masters), delete that pod gracefully — it re-registers with a clean view.
   A master that was KEPT is the partition's only master: do not delete it
   unless its data is on another copy or a backup.

## FlareNodeDownStuck (warning) {#node-down-stuck}

A node sits Down while its pod is alive. Down does not clear itself: the
operator only re-seats a node that RE-REGISTERS, and while the committed map
says Down the readiness probe keeps failing (it asks flared for its own
Active state), so only a fresh flared process breaks the loop.

The operator restarts such a pod itself (graceful delete, one per pass, a
Down proxy only), but only when **every partition already has an Active
master** and the circuit breaker is not tripped — deleting a pod on a tmpfs
cluster erases that node's copy, so the gate exists to never destroy the
last one. Log: `STUCK-DOWN RECOVERY: <key> has been Down with its pod present
for <n> ticks …`. When:

- after `FLARE_DOWN_RESTART_CYCLES` passes (default 60, about 5 min at the
  normal 5 s pass; passes run every ~100 ms while a handover is in flight,
  so it can come sooner);
- after 3 passes for a node marked down because the operator could not reach
  it ([node-unreachable](#node-unreachable)) or for a
  [duplicate master claim](#duplicate-master), once it answers the latest
  probe round again (`REACHABLE AGAIN: …`).

This alert firing for 15 min means the gate is holding (or the node is still
unreachable and the restart did not bring it back).

1. Why is the gate closed? `node sync` — is a partition masterless
   ([master-missing](#master-missing)), or is the breaker tripped
   ([circuit-breaker](#circuit-breaker))? Fix that first; the restart then
   happens on its own.
2. If you must act manually, confirm another node holds the partition's data
   (`printf 'stats\r\n' | nc <pod-ip> 12121`, compare `curr_items`) BEFORE
   deleting the Down pod.
3. Never delete both replicas of a partition on a tmpfs cluster.

## A node claims a master the map gives to another node (spec 13) {#duplicate-master}

Every node receives the same node map, so a node that says it is the master
of a partition whose master in the committed map is ANOTHER node runs on a
different map: it missed the push, or it is ahead of the operator. Two
masters of one partition take writes that diverge, so the operator does not
tolerate it.

**What the operator does.** The topology audit reads each node's `stats`
(one node per pass, in turn) and compares its `own_role` / `own_partition`
with the committed map. Only a node that reports a map version OTHER than
the committed one (audit verdict behind or ahead) can conflict.

1. First sighting: `CRITICAL: <key> claims to be a MASTER the committed map
   v<N> gives to another node (reports v<M>); the map is re-sent, and it is
   treated as down if the claim still stands in 15 s`. A node that is behind
   is sent the map again. From then on that node is read every pass.
2. Still claiming after 15 s: `DUPLICATE MASTER: <key> still claims a master
   the committed map gives to another node after 15 s -> treated as down
   (proxy); the map's master is kept`. The node joins the same dead
   detection as an unreachable one ([node-unreachable](#node-unreachable)).
   While its stats cannot be read, the first sighting is kept but nothing is
   decided: the down needs a reading that still shows the claim after 15 s.
3. It is restarted (graceful delete) once it answers the operator's probe,
   after 3 passes, under the stuck-down gates
   ([node-down-stuck](#node-down-stuck)); the new process re-registers and
   gets the current map. `DUPLICATE MASTER: <key> no longer claims a
   conflicting master role` when a later reading agrees.

Nothing is decided while the operator reaches no node (the
[spec 12 guard](#node-unreachable)). A flared that does not report
`own_role` / `own_partition` is never judged. The gauges
`flare_operator_duplicate_master_claims` (pending claims) and
`flare_operator_duplicate_master_down` (nodes down for one, until restarted)
drive the alert `FlareDuplicateMaster` (1 min); the operator log lines are
`claims to be a MASTER` and `DUPLICATE MASTER`. For a node that is ahead the audit also logs
`[TopologyAudit] CRITICAL: recipient <key> reports newer authority … the map
generation is not changed for it (a duplicate master claim is judged
separately, see DUPLICATE MASTER)` — that line is about the generation only;
the duplicate-master check above still applies.

Do:

1. `node sync` and the node's `printf 'stats nodes\r\n' | nc <pod-ip> 12121`:
   which node is the map's master, and which map version does the claimant
   hold?
2. A node that is ahead of the operator points at a competing leader or a
   rewritten map: follow [Topology observation](#topology-observation) step
   4 and keep the evidence.
3. Writes the claimant took while it acted as master are not on the map's
   master. Compare `curr_items` and sample keys before deciding whether
   anything has to be carried over by hand.

## FlareResyncFailing (critical) {#resync-failing}

A node's reconstruction keeps failing and it has passed
`rocksdb-resync-failure-threshold` consecutive failures.

flared *would* take itself out of service here, and for years its log said
it had — but that path (`request_down_node`) enqueues to a controller thread
only the standalone index process runs. Under this operator it fails
silently, so **nothing takes the node out of service**. It keeps its role
and, if it is a master, keeps serving whatever data it has. The log now says
so plainly; this alert is the signal.

1. Read the node's flared log for why the resync fails: WAL purged
   (`rocksdb_wal_sync_lsn_purged`), master_id mismatch, CRC mismatch, or a
   connection error to its source. Each points somewhere different.
2. Decide whether it is serving. `printf 'stats nodes\r\n' | nc <pod-ip>
   12121` for its role, and `curr_items` versus its peers.
3. Take it out yourself if it is a replica: delete that pod so it
   reconstructs from scratch. If it is a master with a healthy replica,
   deleting it hands over through the drain path.
4. If a master has NO replica, do not delete it — that is the last copy.
   Trigger a backup first (docs/BACKUP_RESTORE.md), then decide.

## FlareReplicaDivergence (warning) {#replica-divergence}

A replica's key count has differed from its master's by more than 0.5% for
half an hour. Live replication is op-level proxying with no per-write
acknowledgement, so a write the master could not forward is simply gone from
that replica until it reconstructs — this gauge is the only routine
comparison of the two copies.

It is a coarse signal on purpose: equal counts do not prove equal content,
and a small transient gap is normal (writes in flight, expiry timing). A gap
that persists for 30 minutes is not.

1. Get the real numbers: `printf 'stats\r\n' | nc <pod-ip> 12121` on the
   master and on each replica; compare `curr_items`.
2. Establish the direction. A replica with MORE keys is usually expired
   residue (pre-rc58 the expire reaper deleted only on the master); a
   replica with FEWER keys means it missed writes — check
   `flare_node_proxy_write_dropped` on the master
   ([proxy-write-dropped](#proxy-write-dropped)) and whether that replica had
   a [node-unhealthy](#node-unhealthy) episode.
3. Sample the content before assuming: pick keys via `dump_key <partition>
   <partition_size>` (use the cluster's REAL partition count — a wrong
   partition_size crashed a node pre-rc57) and `gets` the same keys on both
   sides, comparing value size and CAS.
4. Repair by making the replica reconstruct: delete the REPLICA's pod, never
   the master's. On a PVC cluster the WAL path makes it incremental; on tmpfs
   it is a full reseed. Verify the counts converge afterwards.

## FlareReplicaFollowLag / FlareReplicaNotFollowing (warning) {#replica-follow}

Per-replica signals from the replica's own `/metrics`:

- `flare_node_repl_follow_lag`: the source position minus the applied position.
- `flare_node_repl_follow_info{state,source,epoch}`: the follower's state and
  the source it is following.

`flare_operator_node_role{pod,partition,role,state}` says which pod the
operator has as master and slave.

1. **Lag above 1000 for 5 min.** The replica is withheld from reads, so
   clients go to the master. Check write rate against follow throughput, and
   check the network between the replica and its master. The sustained
   evaluation measured lag 0 at 900 writes/s, and a deficit at 2000 writes/s
   on kind with flared at 500m CPU (lag 0 at 2000 writes/s with 2 cores), so
   check the replica's CPU throttling first. A lag that keeps growing means the follower cannot keep up. Find
   the cause before the master's WAL cap purges the history, which turns this
   into a rebuild (`needs_rebuild`, reason `lsn_purged`).
2. **Not following for 15 min.** Read `state` and `repl_follow_last_reason`
   in the replica's `stats`.
   - `disconnected`: the replica cannot reach its source.
   - `needs_rebuild`: the operator should already be rebuilding it; see
     FlareResyncFailing if it is not.
   - `initial_sync` for a long time: a large initial copy. Compare against
     the expected copy time for the data size.
3. Do not delete the pod as a first step. On tmpfs that deletes its data. On
   PVC it forces a reconstruction that following would have avoided.

## FlareProxyWriteDropped (critical) {#proxy-write-dropped}

A master GAVE UP forwarding writes to a replica: `queue_proxy_write`
exhausted its retries and dropped the op. The client was already told the
write succeeded (the master's own write did succeed), so **that replica now
silently diverges until it reconstructs**. Live replication is op-level
proxying with no per-write acknowledgement, so this counter is the only
signal — see docs/STPA-node-state.md (gap G1).

1. Scope it: `increase(flare_node_proxy_write_dropped[1h])` per pod, and
   correlate with the replica's health over the same window (a
   [node-unhealthy](#node-unhealthy) event, a pod restart, or a network
   incident).
2. With continuous replication on (the chart default) the replica follows
   the master's WAL, and a dropped forward is applied from it: the replica
   repair request is closed under the follower, nothing is rebuilt. Check
   `repl_follow_state` is `following` and `flare_node_repl_follow_lag` falls
   back to about 0; FlareReplicaNotFollowing / FlareReplicaFollowLag cover a
   follower that does not. With it off, the operator's replica repair
   rebuilds the replica. If neither happens, force a clean copy: delete the
   REPLICA's pod (never the master's), then watch it go Prepare → Active. On
   a PVC cluster the WAL path makes this incremental; on tmpfs it is a full
   reseed. A drop backlog older than the master's WAL retention
   (`walSizeLimitMb` / `walTtlSeconds`) cannot be filled from the WAL: the
   replica declares `needs_rebuild` (`lsn_purged`) and is rebuilt once.
3. Verify convergence: `curr_items` on master and replica should agree
   (allow a small lag for in-flight writes).
4. If drops recur without a node incident, suspect the network path
   (cross-AZ / peering) and check the master's flared log for the
   `proxy write DROPPED` lines — they name the destination and the key.

## FlareDrainNoSuccessor (critical) {#drain-no-successor}

A Terminating (draining) master has NO promotable slave. The operator keeps
it as master so it serves until the very end of its grace period (demoting
early would only make the partition masterless sooner), but **when the pod
dies the partition loses its only data-bearing node and no automation can
prevent it** — pod deletion cannot be cancelled (deletionTimestamp is
irreversible). Typical trigger: deleting/evicting a partition's master and
slave together (manual both-pod delete, node drain with co-located replicas,
`rollout restart` of a 1p×2r StatefulSet).

You have roughly the preStop window (`cluster.drainSeconds`, default 60s):

1. **Trigger a final backup NOW** so the reseed rewinds minutes, not an hour:
   `printf 'backup\r\n' | nc <master-pod-ip> 12121` (the backup CronJob's
   runner does the S3 upload of the freshest checkpoint on its next run; if
   time allows, fire the CronJob manually:
   `kubectl create job --from=cronjob/<cluster>-backup drain-final -n <ns>`).
2. If a slave is mid-reconstruction (Prepare), it may still reach Active in
   time — watch `node sync`; promotion happens automatically if it does.

What happens after the pod dies:
- **PVC cluster**: the same-name pod returns with its data; `lastMasterOf`
  re-promotes it. Recovery is automatic, the alert clears itself.
- **tmpfs cluster**: the pod returns EMPTY; backupBootstrap reseeds from the
  newest S3 backup (up to `backupBootstrap.maxAgeSeconds` old) and everything
  written since that backup is LOST. The final backup from step 1 is what
  bounds the loss.

The end-state (masterless partition) also fires
[FlareMasterMissing](#master-missing); this alert is the EARLY warning while
the doomed master is still alive and a final backup is still possible.

## Partition held for its ex-master (failover lag bound) {#failover-lag-hold}

Log line: `CRITICAL: partition N has NO master: its only data-bearing copy
[...] is unfit ... waiting for the ex-master to return`. Also fires
[FlareMasterMissing](#master-missing).

The master died while its follower was further behind than
`FLARE_FOLLOW_FAILOVER_MAX_LAG` (operator env, default 100000 positions), or
had declared its copy unusable. Promoting it would discard everything it
never received, so the operator leaves the partition WITHOUT a master and
waits for the ex-master. Writes to the partition fail meanwhile.

- **PVC cluster**: the same-name pod returns with its data and is master
  again; the follower then rebuilds or catches up from it. Nothing to do
  unless the pod cannot come back (node lost, PVC stuck): fix that first.
- **tmpfs cluster**: the ex-master returns empty, so there is nothing to
  wait for and the follower is seated at once (logged `PROMOTION NOT
  LOSS-FREE ... LAST RESORT`).
- **The wait is bounded**: after `FLARE_FOLLOW_FAILOVER_WAIT_SECONDS` (default
  300, counted from the first pass that sees the partition masterless, so
  about one minute more in all: 117 s for a 60 s wait on CI) the
  follower is seated anyway with the same NOT LOSS-FREE line. A write it
  never received is not in its copy; whether any exists is NOT measured. Set the variable to 0 to never wait (the behaviour
  before 2026-10-03); raise it where losing writes is worse than a longer
  write outage.

To shorten the outage by hand, accepting the loss, set the variable lower
and restart the operator.

**A dead ex-slave that comes back (decision 2026-10-16).** A slave that
died while Active keeps its partition in the persisted node map
(`slaveOf=P` on its line in `<cluster>-node-map`). When it re-registers it
rejoins that partition as Slave/Prepare — never by its name, and never a
copy that was repair-held, drained or mid-reconstruction (those carry no
`slaveOf`). It can be seated only by the masterless refill under the rule
above, and only after its own report proves its copy: every copy-integrity
key reported healthy (`rocksdb_copy_partial 0`, `rebuild_in_flight 0`,
`rebuild_parked 0`, `rocksdb_switch_unresolved 0`,
`rocksdb_copy_identity_consistent 1`, `rocksdb_quarantined 0`, a copy id),
not empty, `rocksdb_partition_binding` exactly the partition's, the
partition's RECORDED history, no failed / aborted reconstruction. Missing
proof = `unknown (attributed rejoin: ...)`, held; a forbidden marker or
another history = FORBIDDEN, never seated, not even after the wait. An
ex-master read empty ends the wait only when every other copy of the
partition was observed (read with data or read empty); a copy that is Down
or unread keeps it until the wait expires.

While a partition has no master the operator logs, on change and at most
once a minute, `CRITICAL: partition P has NO master
(flare_operator_partitions_masterless): copies: ...` with what was seen of
each copy and its class, also when there is no copy or every copy is
forbidden (FlareMasterMissing fires from the same gauge).

## A master pod died without a handover: the slave is promoted at once {#dead-master-promote}

Log lines: `PROMOTION NOT LOSS-FREE (pending): partition P's master is
CONFIRMED DEAD ...`, then `PROMOTION NOT LOSS-FREE: <slave> was seated by
the masterless refill ... the partition's master is CONFIRMED DEAD`; Event
`FlareDeadMasterPromotion` (Warning) on the FlareCluster, emitted after the
node map that seats the slave is persisted and naming that slave only (the
`(pending)` line lists candidates, which may not all be seated). The existing alert
on `PROMOTION NOT LOSS-FREE` fires.

A master pod that is deleted without the node guard (`kubectl delete pod
--force --grace-period=0`, a node failure) can come back under the same name
before any pass sees it gone. The pod is new and, on tmpfs, empty. The
surviving slaves read `re-validating` (their map has no master to validate
against), which on a backend without copy evidence is `unknown`: never a
promotion candidate. Since #217 the empty pod is not promoted either while a
slave may hold the data, so before this change the partition stayed without
a master (writes failed, CRITICAL log) until a person acted.

Decision 2026-12-09: **no waiting time when the master is known dead.** The
operator promotes the slave at once, in the same pass, when ALL of these hold:

1. The partition has no master in the map, and this operator process saw the
   partition's last Active master (its node key, registration epoch and pod
   UID are remembered through masterless passes).
2. That master is **confirmed dead**: its pod is gone; or the pod under that
   name has another UID (the pod was replaced); or the node re-registered
   (another registration epoch: a new flared process); or the map has it
   `Down` (the existing dead detection: NotReady streak, stuck-Down
   restart). A Terminating pod is an ordered handover and never counts.
3. The slave is Active in the map, its pod is Ready, it read `re-validating`
   with data (`curr_items` > 0), no forbidden marker, and is not the empty
   new incarnation. It is judged `lagging` and seated by the refill's logged
   last resort without the wait for the ex-master. With several such slaves
   the existing order decides: the proven order (largest applied position
   of the last master's epoch), then the recorded history holder, then map
   order.

What does **not** promote: a master that is alive (same pod UID, same
registration epoch, not Down) even if it did not answer a probe or the
network blipped: that is not a death, so there is never a second master; a
slave whose stats could not be read, that is not Ready, or that holds no
data (#217: the partition waits for it, and dead detection ends the wait
for a slave that stays NotReady); the empty new incarnation of the master
(never promoted over a slave with data); an operator that has just started
and has not yet seen the master (it falls back to the earlier behaviour:
the partition waits).

**What can be lost.** The promotion is NOT LOSS-FREE: a write the old master
had acknowledged but not yet forwarded to the slave (asynchronous
replication) is not in the slave's copy. The slave holds everything it
received. After the promotion the partition accepts writes again and the
old master's pod, when it is back, rebuilds as a slave from the new master.

## A master's flared restarted: its replica rebuilds {#master-restart-rebuild}

Log lines: the master's `node add` re-registers it as `Slave P<n> (Prepare)`,
then `PROMOTION of a LAGGING copy: <master> — a last resort` and, on the
replica, `read source NEEDS REBUILD: history differs`.

When a master's flared container restarts by itself (crash, OOM, a SIGTERM
that did not come from the operator), the operator cannot tell a zombie
from a restart over TCP, so it registers the returning process as a
Prepare slave and leaves the master decision to the next reconcile pass.
That pass re-seats the copy that holds the data, usually the same pod.
Seating a master always starts a new history (source epoch). A replica bound
to the old history therefore rebuilds from the master once.

- **Data**: none is lost. The master kept its copy and is seated again.
- **Cost**: one full rebuild of each replica of that partition, and a short
  window without a master (writes to the partition fail until the re-seat).
- **Expected**: the master's epoch moves by exactly one. Older builds could
  advance it twice while applying one map (`source epoch advanced` twice);
  that was a flared defect, fixed together with L11. It did not cause an
  extra rebuild.
- **Avoid it**: restart flared pods through the node guard
  ([#node-guard](#node-guard)), which hands the master over first.

## A rebuild slows the new master's reads: the snapshot read limit {#snapshot-read-limit}

The source of a rebuild is the master. The sender reads every checkpoint file twice (a CRC-32 pass that is announced in
the file header, then the stream). Since `flare-switch-web-latency` **both reads are charged to the same limiter**,
`rocksdb-snapshot-bwlimit` (KB/s, chart/CR `snapshotBwlimit`), so the limit now bounds the **disk read rate** of the
sender, and the stream (a second read, from disk again because the CRC pass drops what it read) runs at the same rate: **a rebuild takes about
`2 × copy size ÷ limit`**. (Before, only the stream was limited: a rebuild took about `copy size ÷ limit`, with the CRC pass at full disk speed
on top. The rebuild is therefore about twice as slow at an unchanged setting; that is the price of the disk bound.)
The sender also reads with
`POSIX_FADV_SEQUENTIAL` and drops (`POSIX_FADV_DONTNEED`), chunk by chunk in both passes, only the pages its own read brought in, so the hot pages of
the serving master stay cached (Linux only; residency is recorded with `mincore` once, before the CRC pass; each non-resident byte is therefore read twice from disk, which the 2× time already counts).
The integrity check is unchanged: the receiver verifies each file's CRC before it installs anything, a mismatch aborts.

* **Default: 32768 KB/s (32 MB/s)** — kept. That is already about 15–30 % of a typical 100–200 MB/s volume, so the
  rule "about 25–30 % of the disk" needs no new default; no new setting exists. Set it explicitly only to move it.
* **What to set**: about 25–30 % of the volume's measured sequential read rate (50 MB/s = 51200 for a 195 MB/s disk).
  A value above the disk's rate (the 2 Gbps = 262144 KB/s deployment value) limits nothing: the rebuild then takes the
  whole disk of the new master for its duration. The external-follower cap and the receiver's request still apply as a minimum.
* **Rebuild time at 32768 / 51200 KB/s** (`2 × size ÷ limit`, one copy): 47 GB ≈ 47 min / 30 min; 300 GB ≈ 5.0 h / 3.2 h.
  The old master has no second copy that long (availability of the copy, not request latency). Raise the limit only if the
  disk has room; `rocksdb_snapshot_bwlimit` in `stats` shows the value in force.
* The same limiter now also governs the snapshot-push sender (cross-cluster seed).

## A seed holds the master's files only until the WAL reader attaches: the attach pin and the serve slots {#seed-attach-pin}

Master side of the concurrent seed (`docs/design-concurrent-seed.md` §4). A receiver that offers a seed token
(`repl_snapshot <bwlimit> seed <token>`) is served with the **attach pin**: file deletions are held from before the checkpoint
until the receiver's WAL reader has been served its first slice from the checkpoint sequence (`repl_sync_wal ... seed <token>`
with `lsn == cp_seq`), or `seed-attach-timeout-ms`, or the serve ends, whichever is first; released exactly once. A request without a
token (an older receiver, the push, `capture`) keeps the **whole-serve pin** as before. Receivers of this release send the
token: an in-cluster rebuild ([its reader](#rebuild-seed-spool)) and an external standby ([its seed](#standby-seed-spool)).

| option (ini / extra.conf, dynamic) | default | meaning |
|---|---|---|
| `rocksdb-snapshot-attach-pin` | `on` | `off` = every serve keeps the whole-serve pin and answers the plain header (the rollback) |
| `seed-attach-timeout-ms` | 120000 (1..600000) | longest the attach pin is held without the reader attaching; then the pin is released and the serve goes on (the reader, if it comes late, may get `lsn_purged`, never a silent gap) |
| `rocksdb-snapshot-serve-slots-in-cluster` | 1 (1..16) | attach serves to cluster peers at once; a further one is answered `busy` |
| `rocksdb-snapshot-serve-slots-external` | 1 (1..16) | the same for external followers (a class of its own: an external seed no longer blocks an in-cluster rebuild) |

A serve that keeps the whole-serve pin takes every slot (it is alone on the node, as before). An attach serve is also admitted only when
`free >= rocksdb-rebuild-reserve-bytes + sum(checkpoint size of the serves running) + its checkpoint size`; otherwise `SERVER_ERROR busy space`
(the requester waits and retries as for `busy`). Other answers: `seed_unknown` (a `repl_sync_wal` whose token names no live serve; the reader
stops and the seed fails closed), `seed_token_invalid` (a token that is not 32 hex characters), `seed_token_in_use`.

Metrics (stats / `flare_node_*`): `snapshot_serve_pin_seconds` (the longest pin held now, else the last one released: alert when it stays above `seed-attach-timeout-ms`),
`snapshot_serve_slot_busy_total{class="in_cluster|external"}`, `snapshot_serve_space_busy_total`, `seed_attach_timeout_total` (a reader that did not attach in time),
`seed_attach_open`, and the attached readers `seed_reader_{slices,batches,bytes,attached,unknown}_total`.

## A planned switch waits up to 60 s: the successor prewarm {#successor-prewarm}

Before V1 of a planned handover (rolling, node move, serving off, node guard) the operator sends `prewarm start 0 60000`
to the successor and holds V1 until the run is done or 60 s have passed (the old master keeps serving). The successor
reads its SST/blob files into the page cache at 50 MB/s, within the smaller of the block cache size and its free memory
(less 256 MB), skipping pages already cached. Operator log, one line each: `HANDOVER p<N> PREWARM issued …` and
`PREWARM finished | TIMED OUT (cancelled) after <ms> ms …` with the bytes read; after a cancel V1 waits (≤ 2 s) until the
successor's run is observed stopped, and `PREWARM STOP NOT CONFIRMED …` /
`flare_operator_prewarm_stop_unconfirmed_total` say it was not (then at most one 256 KB read can overlap the window).
A flared that cannot observe its free memory refuses the prewarm (`prewarm_memory_unknown`). It never runs on a failover, and a
successor that cannot be asked does not delay V1. There is no switch to turn it off; the wait is bounded. By hand:
`prewarm status | cancel | start <budget_mb> <deadline_ms> [<rate_kbps>]` on a flared (`STAT prewarm_*`). Details and limits
(the hot set larger than what 60 s reads): `docs/successor-prewarm.md`.

## A replica's rebuild parked on `no_space` (tmpfs) {#rebuild-no-space}

**What you see.** The operator now handles the usual case itself. Normally it
does so before the rebuild receives anything, so nothing parks: a rebuilding
replica that holds keys waits up to 30 s (`FLARE_REBUILD_VERDICT_WAIT_SEC`) for
the verdict (`REDUNDANT COPY WAITING: …` while a reason may still pass). You see:

- **The operator log:** `REDUNDANT COPY DISCARD GRANTED before the first rebuild: <pod key> (…)`, or for a rebuild that had already parked `REDUNDANT COPY DISCARD GRANTED (parked for room): <pod key> (…)`.
- **Its flared log:** `REDUNDANT COPY DISCARDED on the operator's word: copy <id> …; the rebuild starts into the room it freed`.
- **Then** the pod rebuilds from the master and becomes `1/1`. Stats
  `rebuild_redundant_discards` is 1 on that pod. `rocksdb_copy_discarded` is 1
  from the wipe until the new copy is switched in, then 0.

**When it stays parked.** Only when the operator keeps the copy. These are the
signs:

- **A pod stays not Ready** (`0/1`), and the map shows it as Slave P<n> (Prepare).
- **Its flared log:**

  ```
  source is serving a different history (epoch_mismatch …)
  CRITICAL: rebuild_blocked=no_space — need <N> bytes (source copy <C> + reserve <R>), available <A>; the live copy is KEPT …
  reconstruction PARKED (rebuild_blocked=no_space)
  ```

- **Its metrics:** `flare_node_rebuild_parked 1` and `flare_node_rebuild_blocked_info{reason="no_space"} 1`.
- **The operator log:** `parked rebuilds (blocked, nothing in flight; their cluster and partition slots are free): [<pod>]`, and from time to time `REBUILD RESUMED: <pod>`, which parks again. It also says why the copy is kept:
  `REDUNDANT COPY KEPT: <pod key> — <why>; its rebuild is resumed without a discard`
  (logged when the reason changes). A node that refuses a grant is logged as
  `REDUNDANT COPY DISCARD for <pod key> was REFUSED by the node (<reason>)`.
- **The master's `proxy_write_refused_rebuilding[<pod>]` rises** (metric
  `flare_node_proxy_write_refused_rebuilding`). The master forwards writes to the
  parked slave and the slave refuses them with `SERVER_ERROR rebuild pending`,
  because its copy holds another history. This is expected and nothing is
  lost: each refused change comes back through the rebuild's catch-up. It is
  not counted in `proxy_write_failed`, not held, and not dropped. If
  `proxy_write_failed[<pod>]` rises instead, the forward was refused for
  another reason, or the master's map still shows the pod Active (an older
  flared on either side counts it as failed): treat that as a real failure.

**Why.**

- The replica holds a full copy of an old history. This happens when it was
  rebuilt from a master that then handed over, for example the replica the
  rolling update replaced first. History continuation is off, so the new
  master's history starts anew and the replica cannot follow it.
- A rebuild that keeps the old copy receives the new one beside it, so it
  needs room for the copy and the reserve. On tmpfs that is memory, and room for two copies is
  usually not there. On pf-dev, 2026-11-10: it needed 7.43 GB (copy 5.02 GB +
  reserve 2.42 GB) with 3.38 GB free in an 8 GiB tmpfs.
- flared never discards a copy on its own (it sees only itself). The operator
  tells it when the copy is redundant (before the first rebuild attempt,
  whatever the room): the partition has a master and at least
  one other Active slave of the master's history on another Pod
  ([spec](spec.md)). If that is not so, or the operator's switch is off, the
  rebuild parks and stays parked. A resume checks the space again and parks
  again.

**Why the operator keeps it (`KEPT: <why>`).**

- **Only the master is left, or no Active master:** the copy may be the last
  data. A masterless partition takes its new master from a node that holds
  data.
- **The other slave is not yet a real copy.** Any one of these keeps the copy:
  - it has another history;
  - a replica repair is open for it;
  - it is not proven current (continuous replication);
  - its copy identity or quarantine state is not reported;
  - the master's `proxy_write_dropped[<it>]` or `proxy_write_failed[<it>]` is
    not reported or is not 0. These counters are counted since the master's
    flared started, not since the operator looked, so drops from before an
    operator restart still count.

  When a slave has old drops or failures, the operator never grants. Use the
  manual delete below while the partition still has its master and another
  Active slave.
- **The node is a promotion candidate:** a handover or node-move successor, a
  pinned successor, or the copy a person chose to keep.
- **The copy is quarantined or its identity is inconsistent:** those need a
  `FlareCopyDiscardApproval`.
- **A binding does not match:** the Pod UID changed during the read, or flared's
  node map version differs from the operator's. The operator decides again on
  the next pass; it does not wait out the 5 minute resume backoff once the
  copy becomes grantable.
- **The switch is off:** `FLARE_OPERATOR_REDUNDANT_COPY_DISCARD=off`.
- **The pod has no `FLARE_POD_UID`** (a chart older than this change): flared
  refuses with `refused:pod_uid_unknown`.

**Effect.**

- No data is lost.
- The partition has one usable copy fewer until the rebuild finishes.
- The master's `proxy_write_refused_rebuilding[<pod>]` rises for that slave
  while it is parked (expected). `proxy_write_failed[<pod>]` no longer rises for
  it, so a rise there is a real failure.

**Do.** Look at the operator log first: `GRANTED` means wait (a rebuild of 5 GB
took about 1 to 2 minutes on pf-dev); `KEPT` says why.

1. If the log says `KEPT` and the partition still has its master and at least
   one other Active slave of the current history (the other slave's
   `curr_items` matches the master's, its pod is `1/1`), the reason is one of
   the transient ones above. Wait one or two passes; if it stays, or the
   operator's switch is off, delete the parked pod by hand (step 2).
2. Delete the parked pod gracefully: `kubectl delete pod <pod> -n <ns>`, with
   no `--force`.
   - It is a proxy before it stops ([what that
     does](#graceful-delete-proxy-first)).
   - Its tmpfs is freed, and the new pod rebuilds from the master. This
     took about 1 to 2 minutes for 5 GB on pf-dev.
3. Check that it becomes `1/1` with the master's `curr_items`, and that the
   master's `proxy_write_refused_rebuilding[<pod>]` stops rising.

If the master is the only usable copy left, do **not** delete the parked pod.
Its old copy may be the last data besides the master's, because a masterless
partition takes its new master from a node that holds data. Wait instead, or
give the pod more room (`tmpfs.sizeLimit` together with the memory limit, see
[#sizing](#sizing)).

**A crash during the discard.** flared writes `copy.discarded` before it wipes
the copy. After a crash it finishes the wipe when it starts, and the emptied
copy is not promotable (`promotion_forbidden`) until a verified copy has been
switched in. Do not remove the file by hand.

**Later.** Turning on history continuation
(`FLARE_OPERATOR_HISTORY_CONTINUATION=on`, with WAL follow on) removes the
usual cause: the replicas keep their copies across a planned master switch.

## Operator will not start: node map missing, invalid or unreadable {#node-map-lost}

At startup the operator reads `<cluster>-node-map` (ConfigMap) and decides
(SAF-09):

| Log line | Meaning | The operator |
|---|---|---|
| `loaded N nodes from ConfigMap` | normal | runs |
| `node map: starting fresh — first build: ... proven new` | no map; the Lease was read without a marker AND every expected flared pod reports node map 0 and 0 items | runs |
| `node map: starting fresh — first build APPROVED by annotation` | no map, the past could not be observed, and this FlareCluster carries a first-build approval | runs, then consumes the approval |
| `node map: retrying ... cannot be told from a loss` | no map, and the past could not be observed (Lease unreadable, a pod unreadable or missing a field, fewer pods than the spec) | retries 12 × 5 s, then exits 2; never starts fresh |
| `node map: retrying in 5 s ... reading the node map failed` | API error, timeout or forbidden | retries 12 × 5 s, then exits 2 (the pod restarts) |
| `CRITICAL: the node map is missing but the cluster ran before` | the map is gone while the Lease marker or a flared pod shows history | exits 3, stays down |
| `CRITICAL: the persisted node map is invalid` | content does not parse strictly | exits 3, stays down |

While the operator is down, **flared keeps serving with its last topology**.
Writes and reads continue. No failover happens and no topology changes are
applied.

1. **Failed read.** Fix API access or RBAC (`configmaps` get/update in the
   operator's ClusterRole). The operator then loads the map by itself.
2. **Missing or invalid map.** Restore the ConfigMap from a copy if you have
   one (key `nodeMap`, format `version=N` plus one line per node). The
   operator loads it on its next restart.
3. **No copy.** Set `FLARE_NODE_MAP_RESET=1` on the operator Deployment to
   accept a fresh start deliberately, then remove the variable. On a fresh
   start the operator rebuilds the map from the nodes' registrations: check
   every partition's master afterwards (`node sync`). A version gap with
   flared is handled by the leadership generation (SAF-09). The reset never
   overrides a failed read.

**First install, and approving a first build.** On a brand-new cluster
flared cannot answer stats until the operator serves, so the operator cannot
prove the cluster is new and waits in the "cannot be told from a loss" state.
Approve the first build of THIS FlareCluster, bound to its own UID:

```bash
kubectl annotate flarecluster <name> -n <ns> \
  flare.gree.net/first-build-approved=$(kubectl get flarecluster <name> -n <ns> -o jsonpath='{.metadata.uid}')
```

- The approval is one-shot. Once the first map is persisted, the operator
  removes the annotation and reads it back. If the annotation is still
  there, it logs CRITICAL and retries on every persist.
- A recreated FlareCluster has a new UID, so an old approval does not apply
  to it.
- An approval never overrides history the operator *can* see. If the map is
  missing while the Lease marker or a pod shows the cluster ran, the operator
  halts; only `FLARE_NODE_MAP_RESET=1` accepts a fresh start then.
- Blue/green migration approves the target cluster it provisions. The E2E
  setup approves each cluster it deploys.
- A first build (proven new or approved) creates the history record
  `<cluster>-history` with `origin first-build`. Only such a record allows the
  first-build exception for a partition that was never recorded
  ([First-build exception](#first-build-exception)).

Automatic reconstruction of a lost map from the nodes is not implemented yet.

## Replacing a node with corrupt data {#replace-corrupt}

To service out a node whose local data looks corrupt and rebuild it from a
healthy peer.

**CRITICAL — wipe the local data first.** `kubectl delete pod` alone keeps
the PVC, so the corrupt RocksDB comes back. Worse, WAL-first reconstruction
sees the intact `__flare_repl_last_lsn`/`__flare_repl_master_id` and applies
only the delta *on top of the corruption* — it does not repair it. You must
empty the node so it falls back to a full dump from a healthy master
(`last_lsn=0` → WAL path skipped → full dump with the gated truncate). While
rebuilding, the node is Prepare / balance 0 and serves no reads, so the
corrupt copy is never exposed.

**Case A — a SLAVE is corrupt** (its partition still has a healthy master):

```bash
CTX="--context <ctx>"; NS=flare-system
kubectl $CTX -n $NS exec default-nodes-<N> -- sh -c 'rm -rf /data/flare/flare.rocksdb'
kubectl $CTX -n $NS delete pod default-nodes-<N>       # restarts empty → full dump from master
```
Wait for the operator to report `P=0` again. (To recycle the whole volume
instead: `delete pod` → `delete pvc data-default-nodes-<N>` → `delete pod`;
the StatefulSet recreates an empty PVC and pod.)

**Case B — a MASTER is corrupt.** Promote a healthy slave FIRST, or the
other slaves rebuild from the corrupt master and the corruption spreads:

```bash
# 1) confirm the partition has a healthy Active slave (stats nodes / node sync)
# 2) graceful delete → operator promotes a live, data-bearing slave (zombie guard)
kubectl $CTX -n $NS delete pod default-nodes-<masterN>
# 3) once the old master rejoins as a slave, wipe + restart it (as Case A)
kubectl $CTX -n $NS exec default-nodes-<masterN> -- sh -c 'rm -rf /data/flare/flare.rocksdb'
kubectl $CTX -n $NS delete pod default-nodes-<masterN>
```

**Case C — every copy of a partition is corrupt.** There is no healthy peer
to rebuild from; restore from a checkpoint (see Backup / Restore below).

Safety: the full dump only ever pulls from a healthy master, and the #14
truncate gate refuses to truncate toward an empty/not-newer source, so a
wipe-and-rebuild cannot cascade emptiness; promotion always picks a
data-bearing Active slave.

## Storage corruption alerts {#storage-corruption}

Three alerts from flared's own `/metrics`:

| Alert | Fires on | Meaning |
|---|---|---|
| `FlareStorageCorruption` (critical) | `flare_node_rocksdb_corrupted == 1` for 1 min | a RocksDB write returned Corruption, or the periodic checksum check (`VerifyChecksum`) failed; flared latched `rocksdb_corrupted 1` |
| `FlareStorageCorruptionRecurring` (warning) | `increase(flare_node_rocksdb_corruption_detected[1h]) > 0` | new detections in the last hour, also on a pod that has since recovered (the latch is clear again) |
| `FlareReplicationCrcMismatch` (warning) | `increase(flare_node_rocksdb_wal_sync_crc_mismatch[1h]) > 0` | a WAL sync or snapshot-push batch failed its CRC-32 check and was rejected before it was applied |

flared log lines: `STORAGE CORRUPTION detected at <where>: … -> latching
corrupted`, `STORAGE CORRUPTION found by periodic verify: …`, `WAL sync
batch CRC mismatch at LSN … -> aborting sync before apply (transport
corruption; falling back to full dump)`, `snapshot push: WAL tail batch CRC
mismatch …`.

A corrupt copy is never chosen for promotion (the operator's promotion
evidence rejects it: `the copy is flagged corrupted`).

A snapshot push whose WAL tail fails after the swap is discarded by the
receiver (`CRITICAL: the pushed snapshot was swapped in but its WAL tail
failed (…): discarding the part-way copy`); until then, and if the discard
fails, the copy reports `rocksdb_copy_partial 1` and is never promoted.
The source falls back to the dump; no manual action is needed.
Design: design-continuous-wal-replication.md §3.9 (E).

**FlareStorageCorruption on a REPLICA.** On its next reconstruction a
corrupt replica moves its copy aside (`quarantine-…` in the data dir, never
deleted) and reseeds from the master (log `local storage is corrupted ->
moving it aside (quarantine) before reseed`). The fastest trigger is a
graceful `kubectl delete pod <replica>`. If one quarantined copy is already
kept, it stops instead (`rebuild_blocked=quarantine_full`, nothing moved or
deleted): inspect and discard the old quarantine with a
`FlareCopyDiscardApproval`, or follow [replace-corrupt](#replace-corrupt)
Case A.

**FlareStorageCorruption on a MASTER.** Its data may be the last copy and
writes to it fail. Do not wipe it. Confirm a replica is Active and holds the
data (`curr_items`, sample keys), then hand the master over with a graceful
delete through the [node guard](#node-guard) and rebuild the old master as a
replica: [replace-corrupt](#replace-corrupt) Case B. With no healthy replica,
take what a backup holds: Case C.

**FlareStorageCorruptionRecurring.** Repeated detections on one pod point at
its volume or host: move the pod off that node (cordon it, see
[cordon-move](#cordon-move)) or replace the volume.

**FlareReplicationCrcMismatch.** Nothing was written from the bad batch; the
replica falls back to a full dump. Recurrence points at the network between
the two pods or at the source's volume: check which source the replica
follows and whether the mismatches follow one source or one path.

## Backup / Restore

See docs/BACKUP_RESTORE.md for the full procedures (tier-1 checkpoints,
S3 tier-2, single-partition vs multi-partition restore and its caveats).

### Every copy of the cluster is lost: rebuild from the external standby {#standby-restore}

When a `flared --wal-standby-follow` standby exists (docs/WAL_STANDBY_FOLLOW.md)
and no copy of the source cluster is left, build a NEW FlareCluster (same
partition count, first build approved with its own UID, replication off), stop
the follower and run `flared --wal-standby-restore CONFIG HOST:12121` against
the new cluster. It pushes each partition's proven copy with
`repl_snapshot_push`; the new master adopts the history and fans it out to its
replicas. Writes the old cluster acknowledged after the standby's last `cursor`
are not in the standby. Verify counts and contents before switching clients.
Steps, exit codes, retries and the comparison with the other paths:
docs/WAL_STANDBY_FOLLOW.md §9.

### Register a WAL standby (external follower) through the CR {#register-standby}

A standby (`flared --wal-standby-follow`, docs/WAL_STANDBY_FOLLOW.md) is not in
the node map, so each master must be told its address. The operator owns
flared's `extra.conf` whenever the CR carries a `spec.rocksdb` block, so a
hand-edited line is overwritten. Set it in the CR (chart:
`cluster.externalFollower`):

```
kubectl -n NS patch flarecluster NAME --type merge -p \
  '{"spec":{"externalFollower":{"peers":["10.0.0.5"],"maxFollowers":1,"snapshotBwlimitKbps":51200}}}'
```

1. `peers`: the standby's IPv4 address as the master sees it (no port, no CIDR,
   no host name). Every address of a multi-standby setup goes in one list.
2. The operator rewrites `extra.conf` and sends SIGHUP; no pod restarts. Check
   `kubectl -n NS exec NAME-nodes-0 -- cat /etc/flared/extra.conf` for the
   `external-follower-*` lines (kubelet propagates a ConfigMap in up to ~90 s),
   then the master's `:9150/metrics`: `flare_node_external_follower_ever_contacted`
   exists for each peer (0 until it connects).
3. Start the standby. `ever_contacted` becomes 1 and `..._lag_lsn` shrinks.
4. Alerts: `monitoring.prometheusRule.externalFollower.enabled=true` (needs
   `monitoring.prometheusRule.enabled`).
5. To stop serving every standby set `peers: []`. Removing the block only drops
   the line; a running flared keeps its old list until it restarts.

An invalid address is refused by the CRD schema; a spec that bypassed it is
ignored by the operator (no line is written). Optional caps: `walMaxBatches`,
`walMaxBytes`, `snapshotMaxConcurrent`.

### Register a WAL standby that the cluster dials (reverse dial) {#register-standby-dial}

For a standby outside the cluster that cannot resolve the cluster's pod names
(docs/WAL_STANDBY_FOLLOW.md §7.2): the partition master connects OUT to it and
the standby pulls over that connection.

1. Standby: `mode = dial`, `listen = 0.0.0.0:PORT`, `cluster_id = <UID of the
   FlareCluster>` (`kubectl get flarecluster NAME -o jsonpath='{.metadata.uid}'`),
   `allow_from = <CIDR of the nodes the masters dial from>`; no `discovery`.
   Start it before registering it (a master that cannot connect backs off up to 60 s).
2. CR: add the standby's address to `peers` AND to `dial`:
   `kubectl -n NS patch flarecluster NAME --type merge -p '{"spec":{"externalFollower":{"peers":["10.0.0.5"],"dial":[{"host":"10.0.0.5","port":12131}]}}}'`
   (a `dial` host that is not in `peers` is refused). No pod restarts.
3. Check: the master's `:9150/metrics` has
   `flare_node_external_follower_dial_connected{follower="10.0.0.5:12131"} 1` (the dial destination, host:port: one series per standby process), and
   `STANDBY_STATUS` of the standby shows `mode=dial connected_from=...`. A rising
   `..._dial_failures_total` means the master cannot reach the standby (route,
   `allow_from`, `cluster_id`, the standby is down).
4. To stop: `dial: []` (the connection closes at once; the pods are not touched).

### Watch a standby seed: how far, how fast, how long {#standby-seed-progress}

A first seed of a large copy takes hours and then a load of its own (verify,
restore, the curr_items scan). Both sides say where it is
(docs/WAL_STANDBY_FOLLOW.md §6 and §8).

On the **master** (per standby, labels `partition`, `follower`; the live gauges
are 0 when no transfer is running):

The serve reads every file **twice**, both reads charged to the same bandwidth
limit: first a CRC pass over the whole file (nothing is sent; `_checked_bytes`
moves), then the stream (`_sent_bytes`, bytes written to the standby, moves).
So the work is `checked + sent` out of `2 x total`. `_sent_bytes` alone is flat
during every file's CRC pass; do not read a flat `_sent_bytes` as a stall.

```promql
# bytes/s of work of the transfer now (snapshot_bytes_total only grows when a transfer ENDS: not for this)
deriv((flare_node_external_follower_snapshot_checked_bytes + flare_node_external_follower_snapshot_sent_bytes)[2m:])

# percent done
100 * (flare_node_external_follower_snapshot_checked_bytes + flare_node_external_follower_snapshot_sent_bytes)
  / (2 * (flare_node_external_follower_snapshot_total_bytes > 0))

# seconds left at the rate of the last 5 minutes
(2 * flare_node_external_follower_snapshot_total_bytes
  - flare_node_external_follower_snapshot_checked_bytes - flare_node_external_follower_snapshot_sent_bytes)
  / (deriv((flare_node_external_follower_snapshot_checked_bytes + flare_node_external_follower_snapshot_sent_bytes)[5m:]) > 0)

# running for
time() - (flare_node_external_follower_snapshot_started_seconds > 0)
```

Use `deriv` (or `rate` with a window of several scrapes) on the `checked + sent` sum (a subquery, as above):
it goes back to 0 when a transfer ends, so a `rate()` over a window that
contains the end reads a reset as a counter would. `snapshot_active` (node
level) is 1 while a serve runs.

On the **standby**: `grep seed_ <data_dir>/STANDBY_STATUS` (or the `standby
partition=N` log line) prints the stage and the numbers:

```
seed_stage=transfer seed_received_bytes=1048576000 seed_total_bytes=2097152000 seed_percent=50 seed_rate_mb_s=10.0 seed_eta_seconds=100
```

`seed_rate_mb_s` is over the last minute and `seed_eta_seconds` the time the
transfer still needs at that rate. The standby sees only the stream: it does
not see the master's CRC passes, so its rate is the stream rate over a window
that also holds those pauses, and the ETA is an estimate only (it reads the
bytes still to receive, not the master's remaining CRC reads; use the master's
`checked + sent` of 2 x total above for the work as a whole) (-1 = unknown, for example a master that
predates the size in the header: `seed_total_bytes=0`). After `transfer` the
stage moves `verify` → `restore` → `count` → `follow-catchup` → `none`. A long
`count` is the curr_items scan of the installed copy, not a hang: look at
`seed_stage_started_unix`. The same on the standby host's textfile metrics:
`flare_standby_seed_received_bytes`, `flare_standby_seed_total_bytes`,
`flare_standby_seed_stage{stage="…"}`:

```promql
rate(flare_standby_seed_received_bytes[5m])
(flare_standby_seed_total_bytes - flare_standby_seed_received_bytes) / rate(flare_standby_seed_received_bytes[5m])
```

### A WAL standby is held (HOLD_COPY): `FlareStandbyHoldCopy` (critical) {#standby-hold}

The external standby (docs/WAL_STANDBY_FOLLOW.md §4) is the last copy of the
data, so it never replaces its copy by itself. Except for its very first
snapshot, anything it cannot prove (an unplanned failover, a master rebuilt
empty under the same FlareCluster, an incomplete handover receipt, an
interrupted seed, `lsn_purged`) makes it HOLD: the copy is kept untouched,
nothing is applied, and **new writes are not reaching the standby** until you
decide. The RPO is growing (`flare_standby_rpo_estimate_seconds`).

1. **Read why.** On the standby host: `STANDBY_STATUS` of the partition
   (`phase=hold hold_reason=… hold_kind=… hold_since_unix=…`) or
   `cat DATA_DIR/STANDBY_HOLD` (reason, the epoch / master_id / cursor of the copy
   that was held, the source). The log has a `HOLD_COPY (...)` line.
2. **Decide: is the held copy worth more than the master's?**
   - `unplanned_failover` after a master crash or restart: the master is the
     authority again; the only thing the held copy may have that the new master
     lacks is a write the old master acknowledged and the new one never got. If
     that matters, dump the held copy first (stop the follower:
     `flared --dump-checkpoint DATA_DIR/flare.rocksdb`, or copy DATA_DIR away) and
     compare with the master's `dump`; then reset.
   - The master was rebuilt EMPTY or restored from an old backup under the same
     FlareCluster (the same UID, so `cluster_id` still matches): **do not reset.**
     The held copy may be the only good one. Rebuild the cluster from it
     ([standby-restore](#standby-restore)) or restore the master first.
   - `receipt_mismatch`, `cursor_unservable`, `wire_fault`, `local_record`: the
     standby could not prove its copy; the master is normally right. Check why
     (the reason says which binding or record is missing) before resetting.
3. **Initialize (re-seed) the partition**, only when 2. says the master's copy
   should replace the standby's. One partition at a time:
   ```
   flared --wal-standby-reset /etc/flare-standby/standby.conf PARTITION "why: <one line, e.g. the ticket>"
   ```
   The reason is required and is recorded (`STANDBY_RESET_LOG`). The follower may
   keep running: it takes a new snapshot of the master, replaces the copy and, when
   the new copy is proven, removes `STANDBY_HOLD` and the request.
   `STANDBY_STATUS` shows `reset_pending=1` until then, then `reset_count` rises and
   the alert resolves by itself. If the process is stopped, the request waits in
   `DATA_DIR/STANDBY_RESET_REQUEST` and is acted on at the next start. A partition
   that is not held needs `--force` (it replaces a copy that is being followed).
4. Verify: `STANDBY_STATUS` `phase=following`, `hold=0`, `lag_lsn` shrinking, and
   `snapshots`/`seed_count` up by one.

A restart during the FIRST seed (a new directory, the first snapshot still
running, e.g. to change the bandwidth) does not hold: no copy of that directory
was ever proven, so the standby takes the seed again by itself (log `the first
seed is resumed on its own`, reason `first_seed_resume`). After the first proven
seed (`STANDBY_PROVEN`) a restart in the middle of a later re-seed still holds,
with the reason `interrupted_snapshot`, until you reset it. Only a latch
written by the directory's own first seed (`origin first_seed`) can mean "never
proven"; a proof file that cannot be read (not just absent), a latch back-filled
for a directory that already had a state (`origin backfill`, or a latch lost
while `STANDBY_STATE` says seeding) all hold. A directory whose
latch was written by an older build (`FLARE_STANDBY_LATCH 1`) is not known to be
unproven, so its interrupted first seed holds too: reset it (nothing is lost:
the copy is empty or partial). A directory that is meant to start from nothing
(a new standby host) has to be empty INCLUDING `STANDBY_LATCH` and
`STANDBY_PROVEN`: with no latch and an empty copy the first seed is automatic.

**Planned switches are not supposed to hold the standby.** A demoted master
keeps its connection to the standby and hands over the rest of its WAL (the
tail drain, docs/WAL_STANDBY_FOLLOW.md §7.2), so a node replacement, a pod
roll or a cordon move continues the chain (`continued_count` +1, `retire_drained`
+1 in `STANDBY_STATUS`, `hold=0`). When the tail is not handed over the master
exports `flare_node_external_follower_retire_limit_exceeded_total` (alert
`FlareExternalFollowerRetireLimit`, critical) and the standby holds with the
reason of the receipt (`behind_old_last` and the like): read the old master's
log (`retiring ended without the standby's ack (<reason>)`: `deadline` the
standby read too slowly or not at all, `pin_bytes` the WAL kept grew past
`external-follower-retire-pin-bytes`, `lsn_gap` the standby was farther than
`external-follower-retire-max-lsn` from the master, `conn_error` the standby or
the route died, `other` the pod was deleted or the process stopped first) and
fix that (the standby host, the route, `allow_from`) before the next switch.
Then decide as above. The switch itself is never delayed by the standby: the
retiring ends by itself within `external-follower-retire-drain-ms` (30 s) and the
pod's preStop does not wait for it. The standby keeps a new master's hello
waiting for the tail for at most `retire_drain_timeout_ms` (30 s); a slow standby
therefore delays only its own continuation.

Other standby alerts (examples in docs/WAL_STANDBY_FOLLOW.md §8.2):
`FlareStandbySourceGone` / `FlareStandbyRpoBudgetExceeded` (no contact or no
progress for longer than the RPO budget: the master is unreachable, the route or
`allow_from`/`cluster_id` changed, or the follower is down: nothing is held, it
retries), `FlareStandbyLagging` (warning: slower than the writes).

### An external standby's seed: the spool, and the reasons it ends {#standby-seed-spool}

A new standby seed against a master of this release reads the WAL while the snapshot arrives
(docs/WAL_STANDBY_FOLLOW.md §5.1, docs/design-concurrent-seed.md). What to look at:

* `STANDBY_STATUS` of the partition: `seed_stage=transfer` with `spool_bytes` growing is the reader at work; after the
  commit `seed_stage=spool-replay` with `spool_replay_bytes` falling to 0 is the replay; then the normal follow.
  A master of an older release answers without the capability and the seed is serial (log line `seed: master has no
  concurrent WAL`); `seed_concurrent_wal = off` does the same on purpose.
* `STANDBY_STATE` names `spool <attempt>` between the commit and the end of the replay. A restart in that time resumes
  from the spool (log `restart during the replay: the spool ... is resumed`); it takes **no** snapshot. A following
  standby that is only upgraded has no `spool` line and is not re-seeded.
* A seed that ends is counted: `seed_aborted=<reason>:<n>` in the status line, `flare_standby_seed_aborted_total{reason}`.
* A concurrent seed that cannot start (no room for the spool beside the files, checked at the header and at the first FILE;
  the reader cannot be started) or whose master's serve ends before the reader attached (a small snapshot) is not a failure:
  the seed goes on as the classic serial one, nothing is counted, and the log says `back to the classic serial seed` with the
  reason. The serial seed has no spool: the follower needs the WAL after the checkpoint from the master's own retention.

| reason | meaning | what to do |
|---|---|---|
| `seed_wal_lost` | the master purged the reader's position (the reader stopped for longer than `rocksdb-wal-ttl-seconds`, or the archive grew past `rocksdb-wal-size-limit-mb`: full spool, slow disk, stalled receiver) | raise the spool cap or use a faster disk (`seed_spool_dir`), lower `snapshot_bwlimit_kbps`, give the master a larger `rocksdb-wal-ttl-seconds` / `rocksdb-wal-size-limit-mb`; the request is still there and the next attempt takes a new checkpoint |
| `spool_disk_slow` | a batch stayed in memory longer than `seed_spool_max_lag_s`: the disk cannot keep up with the WAL | faster disk for the spool, `seed_spool_dir` |
| `source_changed`, `epoch_mismatch`, `checkpoint_identity`, `source_retired`, `source_lost`, `seed_unknown` | a master switch (planned: the retiring master; unplanned: the connection) or a change of identity during the seed | nothing is committed; the next attempt seeds from the new master (a held copy needs `--wal-standby-reset` as before) |
| `seam_gap`, `seam_overlap`, `crc_mismatch`, `bad_batch`, `wire_fault`, `unknown_reply` | the stream broke a rule (a hole, a corrupt batch, an unexpected reply) | the seed is refused and retried; report it if it repeats |
| `source_no_space` | the master has no room for a concurrent seed's serve (`busy space`; it logs `snapshot serve refused (busy, space)`) | nothing: the next attempts are the serial seed. Keep the master's `rocksdb-wal-ttl-seconds` / `rocksdb-wal-size-limit-mb` large enough for the whole transfer, or free room on the master |
| `spool_io`, `spool_dirty` | the spool could not be written, or its directory holds something that is not an attempt's | check the disk and the directory |
| HOLD with `seed_spool_replay:<reason>` | a spool segment failed its checksum, a hole, or an apply refusal during the replay: the copy holds a valid prefix | `flared --wal-standby-reset` as for any hold; the spool directory is left in place for diagnosis until the next seed or start |

#### The master's side, the two switches and the rollback {#standby-seed-switches}

Two switches, one on each side; **no ordering is needed** between the chart/operator, the masters and the standbys (any pair of versions is safe).

| master | receiver | result |
|---|---|---|
| old | old | as before |
| old | new | the receiver's offer is ignored; the seed is serial (standby log `seed: master has no concurrent WAL`); a transfer longer than the WAL's life still ends in `lsn_purged` (HOLD), as before |
| new | old | no token: the master keeps the **whole-serve pin** (the old behaviour); `flare_node_snapshot_serve_pin_seconds` is as long as the transfer (alert `FlareSnapshotServePinLong`) |
| new | new | concurrent: the pin lasts only the attach window |

* Master (`spec.rocksdb`, chart `cluster.rocksdb`; the operator writes them into `extra.conf`, dynamic, no pod restarts; **set them only when every pod runs a release that knows the keys**, an earlier flared rejects an unknown key):
  `snapshotAttachPin` (`rocksdb-snapshot-attach-pin`, default true), `snapshotServeSlotsInCluster` / `snapshotServeSlotsExternal` (`rocksdb-snapshot-serve-slots-in-cluster|external`, 1..16, default 1 each),
  `seedAttachTimeoutMs` (`seed-attach-timeout-ms`, 1..600000, default 120000). Unset writes nothing.
* Receiver: `seed_concurrent_wal = auto|off` in the standby's `standby.conf` (default `auto`; `off` = the serial seed). It is the standby's own file (`packaging/flare-standby/standby.conf.example`), not the CR.
* **Rollback** (a problem with the concurrent seed on the masters): set `spec.rocksdb.snapshotAttachPin: false`. Every serve keeps the whole-serve pin again, whatever the receiver offers; a reload applies it, running serves
  keep their state, the next serve is the old one. Per standby: `seed_concurrent_wal = off` and a restart of that standby. Neither loses data; the cost is the old failure mode (a transfer longer than the WAL's life ends in `lsn_purged`).

| master signal | meaning | what to do |
|---|---|---|
| `flare_node_snapshot_serve_pin_seconds` long (alert `FlareSnapshotServePinLong`) | a serve holds the pin for the whole transfer: an older receiver, or `snapshotAttachPin: false` | upgrade the standby / set the attach pin back on; until then the archive and compaction inputs pile up on the master |
| `flare_node_snapshot_serve_slot_busy_total{class}` (`in_cluster` / `external`) | a serve was refused: the slot of its class was taken, or the free space did not cover the serves running plus this one (`busy space` in the master's log) | the requester retries; raise `snapshotServeSlots*` only with the disk and the sender's `snapshotBwlimit` in mind, or free space |
| `flare_node_seed_attach_timeout_total` (alert `FlareSeedAttachTimeout`) | the receiver's WAL reader was not served its first slice within `seedAttachTimeoutMs`: the pin was released, the serve went on; the receiver then likely ends with `seed_wal_lost` | check the receiver's connection (a stuck dial connection, a receiver that took the header and died); raise the timeout only if the header-to-connect time is really long |

Alerts: chart `monitoring.prometheusRule.concurrentSeed.enabled` (inside `monitoring.prometheusRule.enabled`): the three master signals above and the receiver's `flare_standby_seed_spool_bytes`
(`spoolBytes` threshold, off at 0), `flare_standby_seed_spool_full_seconds`, `flare_standby_seed_reader_lag_seconds`, `flare_standby_seed_aborted_total{reason}` (table above).

### An in-cluster rebuild's WAL reader (concurrent seed, PR 4) {#rebuild-seed-spool}

A replica that is rebuilt from its master (`staged rebuild`) against a master of this release reads the master's WAL into a
spool beside the staging copy while the snapshot arrives, replays it onto the staging copy, and only then runs the usual
catch-up to L1, the verify, the seal and the switch (docs/design-concurrent-seed.md §6.1). What to look at, on the rebuilding node:

* log: `seed: the master serves the concurrent WAL (checkpoint N, B bytes): the reader starts, spool <data dir>/rebuild-spool-<attempt>`,
  then `staging copy replayed from the spool (converged): cursor M`. A master of an older release answers without the capability:
  `seed: the master has no concurrent WAL: the serial rebuild`; `seed-concurrent-wal = off` does the same on purpose.
* stats and `/metrics` while the reader runs: `seed_spool_bytes` (`flare_node_seed_spool_bytes`), `seed_reader_lag_seconds`
  (`flare_node_seed_reader_lag_seconds`); an attempt that ends without a proven handoff is counted
  `seed_aborted_total.<reason>` (`flare_node_seed_aborted_total{reason}`) with the reasons of the table above (the replay
  reasons are the standby's `seed_spool_replay` ones: `spool_corrupt`, `seam_gap`, `apply:*`).
* a master without room for the concurrent seed's serve (`busy space`; the master logs `snapshot serve refused (busy,
  space)`): the node logs `the concurrent seed is given up: the source has no room for it`, counts
  `seed_aborted_total.source_no_space`, and the next attempts are the serial rebuild (no seed token) until a
  reconstruction completes or the source changes. No action is needed.
  An **external standby** does the same (pull and reverse dial): it logs `the concurrent seed is given up: the source
  has no room for it`, `STANDBY_STATUS` shows `seed_aborted=source_no_space:<n>`
  (`flare_standby_seed_aborted_total{reason="source_no_space"}`), and the next attempts are the classic serial seed
  (log `no seed token, the classic serial seed`) until a seed is proven, the source changes, or the process restarts.
  The serial seed needs the master's WAL retention to cover the whole transfer.
* options (dynamic, every node): `seed-concurrent-wal = auto|off`, `seed-wal-spool-max-bytes` (0 = auto: min(free - files - 1 GiB,
  25 % of the device, 256 GiB); a RAM-backed data dir: a tenth of the memory room), `seed-spool-max-lag-s` (120),
  `seed-wal-reader-max-bps` (64 MiB/s). These are flared options with **no CR
  or chart field**, and the operator writes `extra.conf` from the CR, so a line
  added by hand is lost at its next write. To stop the concurrent seed from the
  CR, use `snapshotAttachPin: false` on the serving side.
* every way an attempt ends removes the spool (`rebuild-spool-*` in the data dir; a process start removes what a crashed one
  left). The live copy is never touched before the switch, as before. A failed attempt is retried with a new checkpoint (the
  serial dump is NOT the fallback for a reader that failed).
* no room for the spool, a reader that cannot be started, or a serve that ended before the reader attached: the attempt is
  not refused and not counted; it goes on as the serial rebuild (log `back to the serial rebuild` with the reason) and
  catches up from the checkpoint. Only the files' own space check parks the rebuild as `no_space`.
* a reader that stops quietly because the master's serve has ended is not a failure: what it received is replayed and the
  catch-up to L1 asks the master for the rest, from the master's own retention (`rocksdb-wal-ttl-seconds`,
  `rocksdb-wal-size-limit-mb`), as every catch-up does.

### Upgrade an external standby to a new release {#standby-upgrade}

A following standby (`flared --wal-standby-follow`, docs/WAL_STANDBY_FOLLOW.md) is
upgraded in place. It continues from its durable cursor: **no snapshot is taken
and nothing is held**, because what it keeps on disk is read the same way by the
new release. Compatibility checked against `v0.1.0-rc82` (suite
`wal-standby-upgrade` runs it under write load against the previous release,
`FLARE_E2E_PREV_TAG`, default rc82; set it to `0.1.0-rc81` to run it against rc81).
The table below was written for rc81 (rc82 already writes and reads the format-2
latch):

| On disk | rc81 -> this release | this release -> rc81 |
|---|---|---|
| `STANDBY_STATE` (`FLARE_STANDBY 1`), `STANDBY_HOLD`, `STANDBY_RESET_REQUEST`, `STANDBY_RESET_LOG`, `STANDBY_STATUS`/`STANDBY_METRICS` | same format, read as before | same format |
| `STANDBY_LATCH` (`FLARE_STANDBY_LATCH 1`) | same format | same format (a release that writes format 2 is read by rc81 as a latch that exists: it never seeds by itself, a following copy continues) |
| the database (RocksDB) and its cursor, epoch, master id and incarnation keys | opened as is; no column family or key is added unless the durable count is armed (`DURABLE_COUNT_ARMED`, never set by a standby). A clean stop writes one reserved key `__flare_count_record` | **not accepted without a reset**: rc81 does not know that key (it shows as a user key in a dump and in the count), and a directory whose durable count was armed (count marker column family) is refused at open |
| the conf (`standby.conf`) | no option removed or renamed | accepted |

**Procedure** (one host at a time; the masters are upgraded first, the standbys
after, and a master of the new release serves an rc81 standby as before):

1. Check it is healthy first: `STANDBY_STATUS` of every partition `phase=following`,
   `hold=0`, `lag_lsn` small. Note `seed_count` (also in `STANDBY_STATE`) and the
   `cursor`.
2. Install the new package (`apt install ./flare-standby_<version>_amd64.deb`). The
   package restarts the active units itself (`systemctl try-restart`: SIGTERM, up to
   `TimeoutStopSec` 60 s, then the new binary with the same conf and data
   directories). Without a package: stop the process (SIGTERM, wait for it to
   exit), replace the binary, start it with the same conf. Never `kill -9`
   and never delete or edit any file in the data directory.
3. Check, within a minute or two: `STANDBY_STATUS` `phase=following` and `hold=0`
   for every partition, `cursor` at or above the one noted and moving, `lag_lsn`
   back to what it was, **`seed_count` unchanged** and no `seed from` line in the
   journal since the restart, the master's
   `flare_node_external_follower_snapshots_total` for this standby unchanged.
4. Do not reset (`--wal-standby-reset`) a standby that continues: it replaces a good copy.

**If it holds** (`STANDBY_STATUS hold=1`, `STANDBY_HOLD` has the reason): follow
[the hold procedure](#standby-hold). A following standby never needs a new snapshot
for an upgrade, of any release. The one case that holds is **a directory written by
rc81 (or older) that is still in its first seed** (`phase=seeding`): its latch is the
old format, which cannot show that no copy was ever proven there, so it holds with
`interrupted_snapshot` (fail closed). It happens once, on the upgrade from rc81: wait
for the seed to finish before upgrading (`phase=following`), or accept the one reset,
which loses nothing because the copy is empty or partial. From rc82 on, the latch
records that it was written by the directory's own first seed, and a restart or an
upgrade during the first seed takes the seed again by itself (no hold, no reset).
A directory that does not continue for any
other reason is a finding: keep the directory, do not reset, report it with
`STANDBY_STATE`, `STANDBY_HOLD` and the journal.

**Downgrade.** For rc83 back to rc82, see
[Going back from rc83 to rc82](#rollback-rc82). Going back to an older release (rc81 or earlier) after the new one
has run is **not supported on the same directory**: the old release does not know
the keys and column families of the new one (table above). Downgrade means a new
seed: stop the follower, move the data directory aside (keep it until the new copy
is proven), start the old release on an empty directory (the first seed is automatic
when `STANDBY_LATCH` is absent too) or use `--wal-standby-reset`. Keep the old
`.deb` of the release you may need to go back to.

### FlareBackupStale (warning) {#backup-stale}

The chart's alert `FlareBackupStale` fires when
`time() - flare_node_rocksdb_last_backup_epoch > 172800` (2 days) for 30 min;
flared exports the metric itself on its `/metrics`. Tune the threshold to
twice your backup interval.

### WAL archive alerts {#wal-archive}

`kubectl logs deploy/<cluster>-wal-archive -c upload` (decisions: which base,
which master, why a new base) and `-c follow` (the follower's reason, e.g.
`lsn_purged`, `incarnation_changed`).

- **FlareWalArchiveBehind.** A chain is followed but archived data is older
  than `rpoAlertSeconds`. The follower cannot reach the master or reads too
  slowly (follow log), or uploads fail (upload log, credentials). Nothing is
  lost while the master lives; the risk is the size of an all-copy loss.
- **FlareWalArchiveNeedsBase.** The chain ended (master switch, copy replaced,
  history change, retention exceeded) and no new base has arrived for 30 min.
  Check the backup Jobs (`<cluster>-backup-wal-*`): a failed backup is the
  usual cause. Until a base arrives a restore reaches only the old chain's
  end. Run the backup by hand if needed:
  `kubectl create job --from=cronjob/<cluster>-backup <cluster>-backup-manual`.
- **FlareWalArchiveUploadFailing.** Segments stay on the archiver's emptyDir
  and are retried; they are lost if the archiver pod is deleted meanwhile.

- **A restore stuck with `backup-wal-replay: REFUSED`.** The archive holds
  history the replay cannot reach (its summary line: `gap=1`, `conflict=1` or
  `corrupt_beyond>0`). Look at the segments named in the init log before
  deciding. To restore up to `last_lsn` and lose the rest, set
  `backup-bootstrap-wal-accept-incomplete: "true"` in `<cluster>-flags`; the
  next init attempt publishes it with an `INCOMPLETE archive accepted`
  warning. Set it back to `"false"` afterwards.

Turning the archive off (`walArchive.enabled: false`) deletes the Deployment;
segments already uploaded stay and remain usable for restore.

### An in-place restore keeps the copy it replaces {#restore-in-place}

A restore into a pod that has a live copy does NOT remove it:

1. The hook (`flare-restore-hook`) checks provenance and **capacity**: the
   backup's size plus a reserve (`FLARE_RESTORE_RESERVE_BYTES`, default 64 MiB)
   must be free in the data dir. On tmpfs that is memory — room for two copies.
   Not enough = refused (`RESTORE.refused.reason`), the live copy is served.
2. It copies the backup next to the live copy (`restore-incoming-<ts>`, then
   `staging-restore-<ts>`) and names it in `RESTORE.switch`. An incomplete
   `restore-incoming-*` (a copy that failed) is left in place — remove it by
   hand once you have checked it.
3. flared, at start, switches it in with the copy switch: the live copy becomes
   `retained-restore-<ts>`. Log: `in-place restore ... RETAINED as ...`.
4. The retained copy is **never deleted automatically** (it has no switch
   record). Discard it only with a `FlareCopyDiscardApproval` after the
   restored copy is verified (master of its partition, data checked).

Stops (nothing moved or removed, CRITICAL in the log): `RESTORE.switch`
naming a copy that does not exist (renamed `RESTORE.switch.failed`, the live
copy is served); a live copy whose `COPY_ID` cannot be read (flared does not
start — move the live copy aside by hand, or remove `RESTORE.switch` to keep
it). A crash during the switch is resolved at the next start from what exists
on disk.

Open decisions (not implemented; fail-closed until decided): whether a
verified restore may ever delete its retained copy automatically; who may roll
an in-place restore back; old backups without a partition binding (refused).

### A restore refused for its provenance {#restore-refused}

Symptoms: the pod log has `flare-restore-hook: CRITICAL: RESTORE REFUSED: …`
and the data dir has `RESTORE.refused` + `RESTORE.refused.reason`; or flared
logs `PROMOTION REFUSED by this node: … RESTORED copy …` and `stats` shows
`promotion_refused 1`, `rocksdb_restored_unverified 1`.

Meaning: the backup is not the data of the partition / routing rule it was
put into (`rocksdb_partition_binding` names where it came from), or it was taken
before partition bindings existed and cannot be verified (after an upgrade:
take a backup with the new release first — a `backupBootstrap` from an older
backup is refused the same way). With a live copy the
hook kept it and flared serves it; without one the pod does not start (the
marker stays). Nothing was replaced.

Do: pick the backup of the right partition (`<cluster>/latest/p<N>/` keyed by
partition — check `flared --checkpoint-binding <dir>` on it), remove the
`RESTORE.refused*` files, and restore again. A backup without a binding is not
restorable on this release (take a new backup). Do NOT delete
`__flare_partition_binding` or edit the marker to force it: that is exactly the
mix-up the check prevents (keys of another partition served as this one's).
A master that refuses this way is not counted by
`flare_operator_partitions_masterless`; it raises FlareMasterRefusesToServe
(`flare_node_promotion_refused`) instead — writes to the partition fail
meanwhile.

## Enabling continuous replication on an existing cluster {#enable-follow}

**On by default from this release** (user decision 2026-10-31): the chart's
`cluster.rocksdb` sets `replIdentityForward: true` and `replFollowEnabled:
true`, so a helm upgrade of a chart-managed cluster switches it on. Every flared
from rc64 on understands the identity tag, so an upgrade from rc64 or later
(pf-dev runs rc67) can switch it on in the same upgrade. **From rc63 or
older, upgrade in two steps**: first with both flags false (until every pod
runs the new image), then set them true — an older pod still in the cluster
refuses the tagged forwards, and each refusal is a dropped write that the
replica repair then rebuilds. A
FlareCluster written without the chart keeps what its `spec.rocksdb` says
(unset = off); the steps below switch such a cluster on by hand. To keep the
earlier behaviour, set both false in the values.

Rehearsed by E2E `continuous-replication-enable` (a legacy cluster switched
on live through the CR, and back). Do one cluster at a time.

1. **Identity forwarding first, on every node:** set
   `spec.rocksdb.replIdentityForward: true`. The operator rewrites
   `extra.conf` and signals the pods. Check that every flared pod logged
   `repl_identity_forward: 0 -> 1` before going on.
2. **Then following:** also set `replFollowEnabled: true` (keep
   `replIdentityForward: true` in the same patch: the operator rewrites the
   whole file from `spec.rocksdb`). Each replica goes `idle` → `following`.
3. **Check:** `repl_follow_state` is `following` on every replica,
   `flare_node_repl_follow_lag` falls to about 0, and
   FlareReplicaNotFollowing stays quiet.

What the replica does on step 2: it fetches the master's WAL from its own
position, which dates from its last full copy (legacy forwards do not move
it). On kind the master still held that WAL, so the replica caught up with
no rebuild and the data stayed equal. On a long-running production cluster
that WAL will usually be purged already: the replica then declares
`needs_rebuild` (`lsn_purged`) and is rebuilt once (snapshot reseed;
E2E `continuous-replication-enable-purged` shows exactly this). Plan
for one rebuild per replica, with its reads withheld (clients go to the
master) until it follows. No stat shows the oldest WAL position the master
still holds, so this cannot be checked beforehand.

**Rollback**, reverse order: `replFollowEnabled: false` (wait for
`repl_follow_enabled: 1 -> 0` on every pod), then
`replIdentityForward: false`. Data stays as it is; nothing is rebuilt.

## FlareConnectionLimitReached (warning) {#connection-limit}

flared keeps one thread per connection, up to `max-connection` (default 8192;
until rc82 it was 128). A new connection beyond the limit — a client, a probe,
the operator — is closed at once, logged as `too many connections [N] ->
closing socket` and counted in `flare_node_connections_refused_total`. The
alert fires when that counter rose in 5 minutes while the connections open
(`memcached_current_connections`) are above 80 % of the limit
(`flare_node_max_connection`).

The usual cause is idle connections that are not closed: the pods of a client
deployment that were deleted in a rollout leave half-open sockets that flared
holds until its idle timeout (`net_read_timeout`, 600 s, or
`spec.rocksdb.clientIdleTimeoutSeconds`). A production cluster ran out of 128
on four pods for about 20 minutes that way.

- Look at who holds them: `ss -tn state established '( sport = :12121 )'` in
  the pod, grouped by peer address.
- Shorten `spec.rocksdb.clientIdleTimeoutSeconds` (see
  [the cordon move](#cordon-move)), or raise
  `spec.rocksdb.maxConnection`. Both apply by SIGHUP, no pod restart.
- `backLog` (the listen queue, default 8192) is read at start only: it takes
  effect when the pod restarts. The kernel caps it at `net.core.somaxconn`.

**What a connection costs** (measured, local flared with RocksDB, stack-size
128 KiB, 8192 idle connections held): 8203 threads, resident memory 34 MB ->
149 MB (about 14 KB a connection), 8205 descriptors, the host's available
memory down 376 MB (resident 115 MB + kernel thread stacks 128 MB + socket
memory 107 MB; the last two are charged to the pod's cgroup although they are
not in the process's RSS). The request latency of a steady client did not move
(p50 0.01–0.04 ms, p99 <= 0.1 ms, max <= 0.4 ms, with 0, 128, 1024, 4096 and
8192 idle connections). `stack-size` bounds the virtual size only (1024 KiB:
1.6 GB, 8192 KiB: 8.8 GB at 1024 threads), not the resident memory (48.6 MB in
all three). Limits above 8192 were not measured: plan 45 KB a connection
(0.35 GB per 8192) against the pod's memory limit.

**Descriptors.** flared sets `RLIMIT_NOFILE` to `2 x max-connection + 16` at
start and again on every reload, only upward. Without `CAP_SYS_RESOURCE` it
cannot raise the hard limit: it then logs `setrlimit() failed ... max-connection
N needs M descriptors`, raises the soft limit to the hard limit if that is
higher, keeps running, and new connections beyond about (limit - 16) / 2 fail
with "too many open files" before `max-connection` is reached. Raise the
container's nofile limit (the usual runtimes give 65536 or more) or lower
`maxConnection`.

**Slow stop with many connections.** On SIGTERM flared waits for each
connection thread, up to 60 s each (`thread shutdown timeout`): with thousands
of idle connections a stop can outlast the pod's grace period and the kubelet
kills it. That is the behaviour of before; the larger default makes it more
likely.

## Sizing flared memory and storage {#sizing}

These are floors, not bounds. The kind measurements bound nothing for
production hardware.

**Memory per flared pod.**

    floor = blockCacheSizeMb + 2 × writeBufferSizeMb × maxWriteBufferNumber

The 2 is the column families: default plus replication meta. The defaults
are 512 + 2 × 64 × 3 = 896 MiB. On top of the floor come compaction,
continuous-replication buffers, allocator fragmentation (`MALLOC_ARENA_MAX`
is set) and, **on tmpfs, the data itself**. A tmpfs emptyDir counts against
the pod's memory limit. The chart fails the render when the floor reaches
`cluster.resources.limits.memory`. It warns above 70% of the limit, when
floor + `tmpfs.sizeLimit` exceeds it, and when less than 256 MiB is left
above floor + tmpfs.

Measured RSS against the floor on kind (floor 448 MiB: block cache 64,
write buffers at their defaults):

| Run | RSS high-water | Above the floor |
|---|---|---|
| outage, 400 MB of 50 kB values, PVC (36741586970) | 620 MB | +172 MiB |
| outage on tmpfs (36914124394; tmpfs pages are not in RSS) | 543 MB | +95 MiB |
| 6M keys, forward queue capped (36985410132) | 457 MB (heap in use 182 MB, 259 MB freed but kept by the allocator) | +9 MiB |
| 2M keys, queue capped (36991784765) | 250 MB | below |
| 6M keys, queue NOT capped (36981303601) | 2.0 GB, then OOM | unbounded: keep `maxTotalThreadQueue` set |

Size the limit as **floor + tmpfs.sizeLimit + at least 256 MiB**. Below a
256 MiB margin the chart warns. Small-data E2E pods stay near 35 MB because
the floor is a ceiling the caches grow towards, not an up-front allocation.
The RSS above excludes tmpfs pages, which the cgroup still charges to the
pod. A 512Mi limit was OOM-killed in the scale evaluation.

**FlarePodMemoryHigh (warning, >85% for 10m) / FlarePodMemoryCritical
(critical, >95% for 2m).** Both read the pod cgroup slice (`container=""`),
the only series that includes the tmpfs data pages (`kubectl top` misses
them; measure tmpfs with `df`/`du` in the pod). **On a tmpfs cluster treat
an OOM kill as data loss on that node** (a master without a replica can lose
its partition), so act before it: size the limit by the rule above (raise
`cluster.resources.limits.memory`, keep `tmpfs.sizeLimit` within it), or
lower the cache sizes.

**Live WAL (`rocksdb-max-total-wal-size-mb`, flared default 256).** The WAL
that has not been flushed yet. Past this size flared's RocksDB *schedules a
flush* of every column family and starts a new WAL file. **It is a soft
threshold, not a cap**: while that flush is slow or cannot run (disk slow, flush
slot busy, memtables full) the live WAL keeps growing, up to the memtable limit
where writes stop. Measured (`docs/rocksdb-write-stall.md`): 1.01 x the bound when
the flush keeps up (10x load for 15 min, saturating load), up to **425 MB (1.66 x)**
with every flush slowed by 20 s, and 270-420 MB even with a 16-64 MB bound. Size the
live WAL as `bound + maxWriteBufferNumber x writeBufferSizeMb` (448 MiB at the
defaults, **1.75 x the bound**), and a `kill -9` replays that peak, not the
bound. Since 256 is above 3 memtables of 64 MB the memtable, not this bound,
decides when to flush: L0 files are full memtables. Before 2026-12 the default
was 16 MB, every flush was 16 MB and L0 grew four times as fast (22-26k sets/s
of 650 B: 35 of the 36 files that stop writes, against 13 at 128 MB and up).
Keep it at or above `maxWriteBufferNumber × writeBufferSizeMb` when those are
raised. What it costs: disk, **on tmpfs RAM** (add the peak above, 448 MiB at the
defaults, to the floor above; not 256), and replay time after a kill -9 (about
5 s per GB of the peak, measured with 64 MB memtables). `flare_node_rocksdb_live_wal_bytes`
is the live WAL on disk (gauge; a peak between two scrapes is missed): alert when it
stays above 1.75 x the bound, the flush is stuck (see `rocksdb_running_flushes`,
`rocksdb_write_stopped`). A follower's poll reads one WAL file, which ends with its
memtable, so a bigger bound does not slow it further (about 55 ms against 20
ms at 16 MB, 5k sets/s). The archive above is separate and unchanged: archived
files are purged by `walSizeLimitMb` / `walTtlSeconds` when a flush runs, and a
flush now comes with every 64 MB memtable. Not exposed in the chart: it is
flared's default, and `0` means RocksDB's own default (no bound). Measurements:
`docs/rocksdb-write-stall.md`.

**RocksDB write stall (`flare_node_rocksdb_write_*`, `flare_node_rocksdb_cf_*`).**
Writes stop or slow down when L0 reaches 20 files (slowdown) or 36 (stop), when
all memtables are full and the flush has not finished, or when compaction debt
is large. The stats, read from DB properties (no cost per write):

| metric | meaning |
|---|---|
| `rocksdb_write_stopped` | 1 while writes are stopped now |
| `rocksdb_write_delayed_rate_bytes` | the rate writes are slowed to now, 0 = not delayed |
| `rocksdb_write_stall_micros_total` | time writers have spent stalled since the process started (counter; `rate()` is the fraction of time) |
| `rocksdb_cf_{default,meta,count_marker}_l0_files` | L0 files of the family (20 slows, 36 stops) |
| `rocksdb_cf_<cf>_stall_{delays,stops}_total` | slowdowns / stops since start, all causes |
| `rocksdb_cf_<cf>_stall_{l0,memtable,compaction}_{delays,stops}_total` | the same by cause: L0 file count, memtables full (the flush is behind: disk), pending compaction bytes |
| `rocksdb_pending_compaction_bytes`, `rocksdb_running_compactions`, `rocksdb_running_flushes` | what the stall waits on |
| `rocksdb_live_wal_bytes`, `rocksdb_live_wal_files` | the live WAL on disk (the bound is a soft threshold; this is what tmpfs holds and a kill -9 replays) |

`increase(flare_node_rocksdb_cf_default_stall_stops_total[1h]) > 0` is a write
that stopped; `l0_files` approaching 36 is the warning before it. Stops by
`memtable` mean the disk cannot take the flush (sustained writes above what the
volume sustains), which a larger WAL bound does not change; stops by `l0`
mean compaction is behind the flushes (blob GC compaction running, a slow
volume).

**WAL archive (retention for followers).**

    archive budget ≈ walSizeLimitMb + bytes written between two cleanups

The cap is enforced when a flush or compaction runs cleanup, not by time. On
an idle master the archive stayed at 499 MB under a 256 MB cap for 22 min.
One flush cut it to 250 MB. Size the data volume for the budget above, not
for the cap. Outages within the retained WAL catch up from the cursor: 150 MB
took 11 s on kind. Longer outages lose the history (`lsn_purged`), and the
follower is rebuilt by snapshot: 59 s for about 1 GB on kind.

**Data volume.**

    volume ≥ live data × compaction headroom (about 2×) + archive budget

On tmpfs, keep `walSizeLimitMb` around 5% of `tmpfs.sizeLimit` and set a
short `walTtlSeconds` (see values.yaml).

**Follow throughput.** On kind, with flared at 500m CPU, lag stayed at 0 at
900 writes/s and grew at 2000 writes/s. With 2 cores it stayed at 0 at 2000
writes/s (run 37007519007). Give flared at least 2 cores where a partition
takes about 2000 writes/s. Leave `noreplyWindowLimit` unset: it gave no gain
(run 37007523321). Measure on production-like hardware against the real write
rate before relying on reads from followers.

**Forward queue.** Keep `maxTotalThreadQueue` set (chart default 200000,
about 600 B per queued forward, so about 120 MB). Without it, a master whose
follower falls behind buffers every pending forward until it is OOM-killed.
At the bound, forwards are dropped and counted in `proxy_write_dropped`, and
the follower repairs them from the WAL. That repair needs WAL retention, so
`walSizeLimitMb` must cover the backlog.

## Growing memory and disk {#resize}

Change the values, not the live objects. A pod template change is applied by
the operator's rolling: one pod at a time, masters last through the handover
([node guard](#node-guard)). Before you start: every pod `1/1`, `ROLLING:` idle,
no cordon move, no [parked rebuild](#rebuild-no-space), a recent backup.

**A node must have room for the new requests.** There is no surge pod: the old
pod is deleted first, then the new one needs its requests on some node. If none
has them it stays Pending and rolling stops there, with that partition one copy
short. See [pool mismatch](#pool-mismatch). If the nodes are too small, move to
a [larger node pool](#node-pool) first.

**Memory.** Raise `cluster.resources.requests` / `limits`. Size the limit by
[#sizing](#sizing). The scheduler and the cordon move look at **requests only**,
not the limit or `tmpfs.sizeLimit`. A request far below real use lets pods be
placed on a node that cannot hold them.

RocksDB budgets (`blockCacheSizeMb`, `writeBufferSizeMb`,
`maxWriteBufferNumber`) are startup-only and need the memory first. Raise the
limit and let rolling finish. Then change `spec.rocksdb`, wait for the new
`extra.conf` to reach the pods, and `kubectl rollout restart
statefulset/<cluster>-nodes -n <ns>` (rolling again).

**tmpfs.** Raise `cluster.tmpfs.sizeLimit` together with the memory limit (and
requests) in one upgrade. The chart warns when floor + `sizeLimit` does not fit
the limit. Keep `walSizeLimitMb` in proportion.

- Every replaced pod comes back with an **empty** tmpfs and copies its partition
  again. While it does, the partition has one copy fewer.
- Time, roughly: pods × (the [preStop drain](#graceful-delete-proxy-first) + the
  start + the copy). A copy takes about `2 × copy size ÷ snapshotBwlimit`
  ([#snapshot-read-limit](#snapshot-read-limit)). Time the first pod and
  multiply.

**PV.** A StatefulSet's `volumeClaimTemplates` cannot be changed. A
`helm upgrade` with only a new `cluster.persistence.size` is refused by the API
server (`Forbidden: updates to statefulset spec …`). Volumes cannot shrink.

1. The claims' StorageClass must have `allowVolumeExpansion: true`.
2. Grow each claim:

   ```bash
   kubectl -n <ns> patch pvc data-<cluster>-nodes-<n> --type=merge \
     -p '{"spec":{"resources":{"requests":{"storage":"<size>"}}}}'
   ```

   Whether the file system grows while mounted depends on the CSI driver
   (online expansion). Look at the claim:

   ```bash
   kubectl -n <ns> get pvc data-<cluster>-nodes-<n> \
     -o jsonpath='{.status.capacity.storage}{" "}{.status.conditions}{"\n"}'
   kubectl -n <ns> describe pvc data-<cluster>-nodes-<n>   # Events
   ```

   - `.status.capacity.storage` shows the new size and `df` on the data dir in
     the pod agrees: done for this claim.
   - The condition `FileSystemResizePending` (or an Event saying the file
     system is resized when a pod mounts it): the driver grows the file system
     only when the volume is mounted again, so waiting does not finish it. Grow
     every claim first, then restart the pods with the operator's rolling, one at
     a time, replicas first and a master last through the ordered handover
     ([upgrading](#upgrading)):

     ```bash
     kubectl -n <ns> rollout restart statefulset/<cluster>-nodes
     kubectl -n <ns> logs deploy/<release>-flare-operator | grep 'ROLLING:'
     ```

     After each replaced pod, before the next is replaced: the pod is `1/1`
     and its partition's copies are Active and caught up (rolling waits for
     this by itself), and `df` shows the new size (rolling does not check the
     disk or the claim: check it yourself, and stop the rolling with
     `FLARE_OPERATOR_ROLLING=off` if it does not). Do not delete all
     pods at once and do not delete a claim: neither is needed.
   - The claim shows `Resizing` or a `VolumeResizeFailed` Event: the driver or
     the storage backend is still working or refused; read the Event before
     going on.

   Step 3 below deletes only the StatefulSet object and keeps the pods: it does
   **not** remount a volume and does not finish a pending file-system resize.
3. Update the template, so that new claims (a scale-out, a
   [reseed](#cordon-move)) get the new size too. Delete **only** the
   StatefulSet object, then upgrade:

   ```bash
   kubectl -n <ns> delete statefulset <cluster>-nodes --cascade=orphan   # pods and claims stay; the guard allows it
   helm upgrade <release> ./helm/flare-operator -n <ns> --reset-then-reuse-values \
     --set cluster.persistence.size=<size>                               # creates it again
   ```

   Never delete it without `--cascade=orphan`. Do the two commands together: a
   pod deleted in between is not recreated. Afterwards check
   `kubectl get pods` and the `ROLLING:` log; if the recreated StatefulSet has a
   new update revision, the operator replaces the pods one at a time, on their
   existing claims.

Not verified: no E2E grows a PV or changes `tmpfs.sizeLimit` or the memory limit
on a live cluster, and step 3 has not been run by a test.

## Scaling

- Scale OUT (more partitions/replicas): edit the FlareCluster spec;
  covered by the scale-out e2e suites. One reconstruction per partition at
  a time (proxy-pool throttling) is expected — patience, not a bug.
- Scale IN partitions is BLOCKED by the operator on purpose (data loss
  risk). Reducing partitions in place orphans every key that hashes to a
  removed partition. To reduce partitions (= reduce the number of
  masters), do a shrink migration — see below.
- Blue/green cluster migration: `spec.clusterReplication` — validate on
  staging first; see the failover-during-replication e2e for the tested
  failure mode. For seeding a NEW cluster from another flare, follow
  [Seeding via cluster replication](#replication-seeding) — in particular
  its backup ordering.

## Restarting, deleting and upgrading flared pods (node guard) {#node-guard}

Pod replacement is lossless when it goes through the operator:

- **helm upgrade / `kubectl rollout restart`**: the flared StatefulSet uses
  `updateStrategy: OnDelete`, so a template change replaces nothing by
  itself. The operator replaces the pods on an old revision one at a time
  (the highest ordinal first, a master last), and only while every replica is
  caught up. A master is handed over first (ordered handover); its pod is
  deleted only once it is no longer the master. Progress is in the operator log
  (`ROLLING:`; how to follow it: [Upgrading a release](#upgrading)).
  `FLARE_OPERATOR_ROLLING=off` on the operator stops it; then delete pods by
  hand, one at a time, as below.
- **`kubectl delete pod <pod>`** (with its grace period): a replica or a
  proxy is allowed. A master is refused the first time: the refusal starts
  its ordered handover to a caught-up replica (operator log
  `HANDOVER p<N> done`, normally seconds; writes wait briefly, none fail).
  Run the same delete again once it is done — the pod is then a proxy and
  the delete is allowed. The delete never comes before the switch (a delete
  cannot be undone, and the replica could change in between). Each delete
  takes the pod out of service first:
  [the pod becomes a proxy first](#graceful-delete-proxy-first).

**Upgrading from rc68 or older.** A master whose flared predates the
ordered handover (it reports no `proxy_write_in_flight` / `proxy_write_failed`)
cannot be handed over without possible loss. By default the operator does not
replace it: rolling waits (`ROLLING: waiting (master … runs a flared from before
the ordered handover …)`) and the node guard refuses its delete. To accept the
risk for this one upgrade, set `legacyMasterSwitch: true` (operator env
`FLARE_OPERATOR_LEGACY_MASTER_SWITCH=allow`): such a master is then replaced by
the drain's promotion, only while a caught-up replica exists and only after
the operator's startup grace (`FLARE_STARTUP_GRACE_SECONDS`, default 120 s
after it became leader), logged NOT loss-free. Set it back to false once every
pod runs this release. Step by step: [Upgrading a release](#upgrading).

The node-guard webhook (`nodeGuard.enabled`, default true) refuses what
skips that path. The refusal message says why:

| Refused | Why | What to do |
|---|---|---|
| `kubectl delete pod --force --grace-period=0` of a master or a replica | no preStop, no handover: acknowledged writes can be lost | delete without `--force` |
| graceful delete of a master with a caught-up replica | it is handed over first (this refusal starts it) | run the delete again after `HANDOVER p<N> done` |
| delete of a master whose partition has no caught-up replica (Active, Ready, R3 eligible with a complete pod / boot / copy identity, idle, no replica repair pending) | nothing the handover can promote (on tmpfs the data is lost) | wait until the replica has caught up |
| delete of a pod the operator's node map does not know (for example still starting) | it may hold data on its volume | wait until it registered, or use the override |
| delete of a pod whose ordered handover is still completing (the map may already show it as a proxy) | the promote map is not on every pod yet | retry in a few seconds |
| delete of a master when the operator could not list the pods (`the pods could not be read to judge this delete`) | the successor cannot be checked | retry |
| eviction or delete of any flared pod on a cordoned node (HTTP 429) | its [cordon move](#cordon-move) has not released it (waiting for its turn, blocked, or in progress) | wait (`kubectl drain` retries), see `status.nodeMoves` |
| any data-pod delete or scale-down right after the operator started or a new leader took over | the operator has not read the cluster yet | retry after a few seconds |
| `kubectl scale` / a StatefulSet edit removing ordinals that hold data | the removed pods are masters or replicas (or not in the map) | reduce partitions or replicas in the FlareCluster spec (the operator moves the data first) |
| `kubectl delete statefulset <name>-nodes` (cascading, the default) | every pod goes at once, masters with no handover (on tmpfs their data) | `--cascade=orphan` (the pods stay and each delete is judged), or the teardown below |

**Who is never refused.** The operator's own service account,
`system:kube-controller-manager`, and only these kube-system service
accounts of the controller manager: `namespace-controller`,
`generic-garbage-collector`, `statefulset-controller`,
`pod-garbage-collector`, `node-controller`. The kubelet only when it confirms
the removal of a pod already terminating on its node. Every other requester
goes through the guard, including other kube-system accounts such as the
cluster-autoscaler or a descheduler: their evictions are judged like
`kubectl drain` (handover, cordon move).

**What the webhook sees.** Two pod webhooks, both limited to the release's
namespace:

- `pods.node-guard.flare.gree.net` (pods DELETE) sees every pod of the
  namespace except the operator's own (`objectSelector` on
  `app.kubernetes.io/name` NotIn the chart name). The operator judges only
  this cluster's flared pods, told apart by `spec.subdomain`, so removing a
  flared pod's labels does not hide its delete; other pods are allowed.
- `evictions.node-guard.flare.gree.net` (pods/eviction CREATE) has no
  selector (an Eviction carries none of the pod's labels), so it sees every
  eviction in the namespace. The operator reads the pod and judges only this
  cluster's flared pods, told apart by `spec.subdomain` (`<name>-nodes`);
  other pods' evictions are allowed. A pod it cannot read is held (429).

A third webhook judges UPDATE / DELETE of StatefulSets in the namespace
(only `<name>-nodes` is gated).

### What a graceful delete does: the pod becomes a proxy first {#graceful-delete-proxy-first}

A `kubectl delete pod <pod>` without `--force` already takes a flared pod out
of service before it stops. There is no separate "demote to proxy" step to
run by hand. A pod with a problem (a stuck rebuild, a copy of an old history,
a slow or suspect host) is replaced this way:

1. **The node guard judges the delete.**
   - A replica or a proxy is allowed. The operator log shows `NODE GUARD: allowed DELETE pods
     <pod> … a graceful delete of a replica (slave): its partition keeps its
     master`.
   - A master is refused once and handed over first (above).
2. **The operator demotes the Terminating pod to a proxy.** It sends a node_map
   without the pod's role, and the operator log shows `graceful drain: demoting Terminating
   node(s) to live proxy`. Reads go to the master and the other slaves. The
   pod keeps forwarding what still reaches it.
3. **The preStop hook waits**, at most `cluster.drainSeconds` (default 60 s), until:
   - the pod itself reports `own_role` proxy;
   - none of its forwards to replicas is in flight (`proxy_write_in_flight 0`);
   - no new client connection has arrived for 3 s.

   The pod log then says `flare preStop: proxy and every forward delivered`.
   If it says `... forward drain NOT LOSSLESS (dropped …, refused …)`, a
   forward was dropped or refused during the drain; see
   [#proxy-write-dropped](#proxy-write-dropped).
4. **flared stops, and the StatefulSet recreates the pod.**
   - On tmpfs the new pod starts empty.
   - The operator seats it as a Slave (Prepare). It rebuilds from the master,
     then becomes Active and Ready.
   - With 3 copies, the master and one Active slave serve meanwhile.

Watch it with `kubectl get pod <pod> -w` and the operator log (`REBUILD`,
`NodeAdd … Slave P<n> (Prepare)`). It is done when the pod is `1/1` and its
`curr_items` matches the master's.

When the pod has a problem:

- **flared does not answer.** It cannot apply the proxy map. The preStop
  waits the whole `drainSeconds` and then lets the pod stop.
  - For a replica nothing is lost: the master holds the data.
  - For a master the handover cannot complete, so the delete stays refused.
    See [#drain-no-successor](#drain-no-successor).
- **Do not use `--force --grace-period=0`.** It skips the proxy step and the
  preStop, and the guard refuses it. If you must, use
  [break-glass](#node-guard-break-glass) and accept that unreplicated writes
  can be lost.
- **A master without a caught-up replica** is refused (table above). On tmpfs
  its copy may be the last data.

There is no operation that makes a pod a proxy and keeps it running (for
example to inspect it). Only the [cordon move](#cordon-move) holds a pod as a
proxy, and it too ends with the pod's delete.

### Tearing the whole cluster down

**For a retired cluster only.** Everything in this section bypasses the
operator's master handover: every pod goes at once, and on tmpfs its data
with it. On a cluster that still serves, it loses the data. Before any step
below, confirm all of:

- no client reaches it: no client Service or load balancer selects its pods
  (EndpointSlices empty), and the client connections have drained (every
  pod's `curr_connections` is only the operator's own, `client_requests`
  not growing);
- cross-cluster replication from it is off (`cluster_replication off` on
  every pod) and nothing replicates into it;
- its data is no longer needed, or a backup has been restored from and
  verified elsewhere.

To keep a cluster running, do not use the override: stop pods one at a time
through the guard (the handover moves each master first; see above).

Deleting the FlareCluster or the namespace removes everything through
Kubernetes' garbage collector, which the guard does not refuse. To delete
only the StatefulSet with its pods, name it by UID and delete it:

```sh
UID=$(kubectl get statefulset <name>-nodes -n <ns> -o jsonpath='{.metadata.uid}')
kubectl annotate statefulset <name>-nodes -n <ns> --overwrite flare.gree.net/delete-override=$UID
kubectl delete statefulset <name>-nodes -n <ns>
```

Do this BEFORE `helm uninstall` (or removing the release from Argo CD).
Helm and Argo CD delete the webhook Service before the StatefulSet, so the
StatefulSet's delete then reaches no guard and is refused (failurePolicy
Fail) even with the annotation: the uninstall fails, and a second attempt
passes only because the webhook configuration is gone by then — a delete
with no guard. With the StatefulSet deleted first, the uninstall passes at
once. The operator's Lease (`<name>-operator-lease`) and ConfigMaps
(`<name>-node-map`, `-history`, `-config`) are not part of the release:
delete them too before a cluster of the same name is created again
(otherwise the new operator finds a Lease that records a node map, no map,
and refuses to start from an empty one).

### Break-glass: deleting a pod anyway {#node-guard-break-glass}

Use this only when you accept losing that pod's unreplicated writes (for
example the pod is stuck and its data is already gone). It is recorded: the
operator logs `NODE GUARD: allowed DELETE pods <pod> (uid …) by <user>:
flare.gree.net/delete-override names this pod (uid …): allowed as an
explicit exception`. The override is checked before the cordon move, so it
works for an eviction too.

```sh
UID=$(kubectl get pod <pod> -n <ns> -o jsonpath='{.metadata.uid}')
kubectl annotate pod <pod> -n <ns> --overwrite flare.gree.net/delete-override=$UID
kubectl delete pod <pod> -n <ns> --force --grace-period=0
```

The annotation names one pod by UID: the pod the StatefulSet creates in its
place has a new UID and is guarded again. `kubectl delete --force` may print
an error naming that new pod after the old one is already gone; check with
`kubectl get pod <pod> -o jsonpath='{.metadata.uid}'`.

### The operator is down (the webhook fails closed) {#node-guard-operator-down}

`failurePolicy: Fail`: with no operator leader answering, every call to the
webhook fails. The webhooks are called only for the release's own objects
(`matchConditions`): the pods whose `spec.subdomain` is `<cluster>-nodes`,
evictions of pods named `<cluster>-nodes-<n>`, and the StatefulSet
`<cluster>-nodes`. So in the release's namespace these are refused:

- the DELETE of the release's flared pods:
  `failed calling webhook "pods.node-guard.flare.gree.net"`;
- the eviction of the release's flared pods: `kubectl drain` of a node that
  runs one keeps failing with
  `failed calling webhook "evictions.node-guard.flare.gree.net"`;
- every UPDATE and DELETE of the release's StatefulSet
  (`"statefulsets.node-guard.flare.gree.net"`), which also makes a
  `helm upgrade` that touches it fail.

The other pods and StatefulSets of the namespace (other apps, another flare
release, backup Job pods, debug pods) are deleted, evicted and changed as
usual. A chart rendered with an empty `clusterName` has no
`matchConditions` (it cannot name the cluster): then every pod delete, every
eviction and every StatefulSet change of the namespace is refused, as before.
A `kubectl delete pod` of the operator's own pod is not affected.
The override annotation does not help here (nothing answers to read it).
Bring the operator back first. If that is not possible, turn the guard off
and back on after the work:

```sh
helm upgrade <release> ... --set nodeGuard.enabled=false \
  --set nodeReplacement.enabled=false      # removes the webhook (the chart refuses
                                           # nodeReplacement without the guard)
# ... the operation ...
helm upgrade <release> ... --set nodeGuard.enabled=true --set nodeReplacement.enabled=true
```

Without the guard nothing stops a force delete of a master: do one pod at a
time and only graceful deletes.

### The webhook's certificate (`nodeGuard.tls.mode`) {#node-guard-tls}

The API server calls the webhook over TLS and trusts the CA in each
webhook's `caBundle`; a sidecar (`webhook-tls`, socat) in the operator pod
serves the certificate from a Secret and restarts when the mounted Secret
changes (the kubelet refreshes it within about a minute). While the two
disagree every call fails, and with `failurePolicy: Fail` that is the same as
[the operator being down](#node-guard-operator-down) for that time.

| Deployed with | Mode | What happens |
|---|---|---|
| plain `helm install` / `helm upgrade` | `helm` (default) | a new CA and certificate on every render, Secret `<fullname>-webhook-tls` and the `caBundle` inline. One render per upgrade; guarded operations may be refused for up to a minute after each upgrade, until the sidecar reloads |
| ArgoCD, Flux or any tool that re-renders the chart | `operator` | the chart renders neither the Secret nor the `caBundle`. The operator pod's `webhook-cert` container creates `<fullname>-webhook-tls-operator` once (CA + certificate, 10 years) and every 10 s sets each webhook's `caBundle` to its `ca.crt` (field manager `flare-webhook-cert`). A re-render changes nothing, so the app stays in sync |
| a cluster with cert-manager | `certManager` | a `Certificate` (and a self-signed `Issuer` unless `nodeGuard.tls.certManager.issuerRef` names yours); cert-manager's cainjector fills the `caBundle` (annotation `cert-manager.io/inject-ca-from`). Checked by the chart render test only, not against a running cert-manager |
| your own certificate | `secret` | `nodeGuard.tls.secretName` (an existing `kubernetes.io/tls` Secret for `<fullname>-webhook.<ns>.svc` and `.svc.cluster.local`) and `nodeGuard.tls.caBundle` (base64 of its CA's PEM); the render fails without either |

Do not use `helm` mode under ArgoCD: every refresh renders a new CA (the app
is never in sync) and every sync rotates it, refusing guarded operations for
up to a minute each time.

**operator mode.**

- Check: `kubectl get secret <fullname>-webhook-tls-operator -n <ns>` exists,
  and `kubectl get validatingwebhookconfiguration <fullname>-node-guard-<ns>
  -o jsonpath='{.webhooks[*].clientConfig.caBundle}'` shows its `ca.crt`
  three times. The container's log (`kubectl logs <operator pod> -c
  webhook-cert`) says `created …` / `caBundle of … set from …`, and every
  error it hits.
- Rotate: `kubectl delete secret <fullname>-webhook-tls-operator -n <ns>`.
  The container makes a new one and repatches the `caBundle` within about
  10 s; the sidecar reloads when the kubelet refreshes the Secret, so guarded
  operations may be refused for up to about a minute in between. The Secret
  is never overwritten: both operator replicas run the container, and
  `create` either succeeds or finds the other's Secret.
- It relies on the chart never rendering `caBundle`: helm's three-way merge
  and a server-side apply (ArgoCD `ServerSideApply=true`) leave a field they
  do not own. Switching a live release **from `helm` to `operator`** removes
  the field once (the previous render owned it), so every webhook call fails
  until the container repatches it, about 10 s after its pod started —
  guarded operations are refused meanwhile. Switch at a quiet time. The old
  Secret `<fullname>-webhook-tls` goes with the switch; the operator mode's
  Secret has another name, so switching back and forth never deletes the one
  in use (it stays after leaving operator mode; delete it by hand).
- RBAC (rendered only in this mode): a namespaced Role with `secrets`
  `create` and `get` on that one name, and in the ClusterRole `get`/`patch`
  on that one ValidatingWebhookConfiguration. Leaving operator mode removes
  the permission, so a terminating old pod cannot put its CA back.
- The Secret is labelled `flare.gree.net/webhook-tls=operator`, not with the
  chart's labels: `app.kubernetes.io/instance` is ArgoCD's tracking label,
  and a tracked object the chart does not render would be pruned.

**certManager mode.** The Secret is `<fullname>-webhook-tls`, the same name
as `helm` mode's: switching from `helm` under ArgoCD with prune may delete
the Secret cert-manager just wrote; cert-manager issues it again and the
cainjector follows, with refusals until the sidecar reloads.

## Client LoadBalancer and the serving label {#client-serving}

Clients enter through `<cluster>-nodes-external`. Its selector includes
`flare.gree.net/serving: "true"` (with `nodeReplacement.enabled`, the
default). A client request must never reach a flared that cannot answer it:
a flared that restarted in its pod used to listen (right after it registered)
while it still opened its storage, which takes minutes on a large copy, and
answered nothing (it now listens only after the storage is open). A client sent there waits until its own timeout
(about 82 s in the incident of 2026-12-11).

### When a pod carries the label

A new pod never starts with it (the StatefulSet does not set it); the
operator owns it:

| state of the pod | serving label |
|---|---|
| new pod, or flared (re)started in the pod: it registers with the operator | off (cleared by the operator when the registration arrives, before flared listens) |
| flared still opens its storage, or not Ready (the readiness probe is a real `stats nodes` round trip) | off |
| Ready, but the node is not Active in the operator's map (preparing, rebuilding, Down) | off |
| Ready, Active in the map, and one stats round trip of the operator's own answered | **on** |
| flared stops answering, the node leaves Active | off (the operator, at the start of its next pass) |
| the operator deletes the pod (rolling, stuck-down restart, empty-master self-heal) | off first, then the delete (a label that cannot be taken off holds a rolling or self-heal delete for the next pass) |
| flared's `preStop` ran (any planned stop, also a container restart inside the pod) | off at once (the `preStop` tells the operator and waits for its reply), and not put back while flared still answers |
| the pod is Terminating (any delete, a drain) | off (the operator, next pass); the `preStop` then waits at least `cluster.servingOffWaitSeconds` (default 10) and for 3 s without a new client connection before it drains the forwards |
| a cordon move owns the pod | left to the [move](#cordon-move) |

The operator never takes a label off because its own map is not loaded yet
(an operator restart); the pod list (Ready, Terminating) is evidence on its
own. Internal traffic (replication, the operator's admin and topology
connections, peers) is not touched by any of this: only the Service the
clients use is.

### What the chart cannot do: the load balancer's own health check

The chart controls the Service selector and the pod's readiness. A client
load balancer that forwards **to pod IPs directly** and decides health by a
**TCP connect only** (the SYN-ACK comes from the kernel, whatever flared
does) ignores both for a pod it still lists. That is the environment's to
configure, outside the chart:

* the load balancer's backends must follow the Service's endpoints (the
  EndpointSlices of `<cluster>-nodes-external`: Ready **and** selected by the
  serving label), not its own list; or
* its health check must be a request flared answers (`stats` on the flare
  port; a TCP connect is not enough), and a removed endpoint must stop
  receiving **new** connections within a few seconds (connection draining on).

Verify (any pod, any time; a rolling restart is the real test):

```bash
# 1. the label is on exactly the pods that answer
kubectl get pods -l app=flare,cluster=<cluster> -L flare.gree.net/serving
# 2. the Service lists only those (a pod without the label is absent)
kubectl get endpointslices -l kubernetes.io/service-name=<cluster>-nodes-external \
  -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name}{"\t"}{.conditions.ready}{"\n"}{end}'
# 3. the load balancer's backends equal that list (its own console/CLI)
# 4. during a restart of one pod, watch client latency from the load balancer's
#    side: no request should wait more than 2 s, and none on the starting pod
kubectl delete pod <cluster>-nodes-<n>   # then step 1-3 again every few seconds
```

A starting pod that the load balancer still lists after step 2 shows it:
the pod's serving label is gone but its address is still a backend.

### flared does not accept clients it cannot answer

In the K8s build flared opens its listening sockets only after the registration
reply was applied **and** its storage is open (`flared::startup`). Until then
the port is refused (ECONNREFUSED, at once): a connection is never accepted
and left unanswered, so no client can hang on a starting flared, whatever the
load balancer or the Service endpoints say. While it opens, a beat thread keeps
the liveness marker fresh (at most one hour), so the kubelet does not kill a
flared that is still opening.

Who connects to flared during that time and what happens to it: the operator's
node-map send and `stats` probes (refused: the send stays unconfirmed and the
next pass publishes the live map; the serving gate sees no answer and keeps the
label off), a peer's replication connection (refused like any unreachable
node), the kubelet's readiness probe (NotReady). flared's own connections out
(the registration with the operator, its replication from the master) are not
affected. A client gets a prompt refusal, not a wait; the serving label and the
load balancer following the Service endpoints keep clients from being sent
there at all.

### A planned stop leaves client traffic first

Whatever makes the kubelet stop the flared container — a rolling delete, a
node drain, a liveness failure that restarts only the container (the pod is
then **not** Terminating, so the operator would see nothing) — the `preStop`
runs first and does, in this order:

1. writes its own UID (downward API `FLARE_POD_UID`) to
   `/tmp/flare-serving-off`, sends `serving off <pod> <uid>` to the operator's
   port (the port flared registers on; the pod needs no Kubernetes API right)
   and waits for its `OK`. The port is open to every workload that reaches
   the Service, so the operator checks the claim against the API and refuses
   (fail closed, logged `serving off <pod> refused (...)`, nothing changed,
   reply `SERVER_ERROR`) unless all hold: the pod exists with that UID (a pod
   re-created under the name is another incarnation: the old one's request is
   void); the connection's source address is one of the pod's `status.podIPs`
   (another pod cannot announce for a victim); and the pod is stopping: it is
   Terminating (`deletionTimestamp`), or, for a stop that restarts only the
   container, the operator reads `/tmp/flare-serving-off` in that pod (an
   exec) and it holds the UID: a file only that container can create, gone
   with the container. The label is then removed with a JSON patch that tests
   `metadata.uid`, and the announcement is remembered by (name, UID). No
   shared token: one readable by any pod would let that pod announce for all
   of them; the per-pod API facts bind each request to its own pod. The
   operator remembers the announcement, takes the pod's serving label off,
   points the partition Service at the current master and answers. For a
   master that is Terminating the reply is held (up to 40 s; the preStop waits
   45 s) until its ordered handover has moved the master, because that master
   is the one its partition Service names until then; the label is not put back
   while the announcement holds (it ends when the restarted flared registers,
   or the pod is replaced). The reply means "the label is off and the
   partition Service names the current master": **OK only when the removal is
   confirmed**, i.e. the JSON patch went through (up to 3 tries, 0.5 s apart)
   AND a read back shows the pod with that UID without the label. If it is not
   confirmed (the API refused the patch or could not be read) the operator logs
   `serving label of <pod> NOT confirmed off`, still waits for a Terminating
   master's handover and re-points the partition Service (that does not depend
   on the label), and replies `SERVER_ERROR` (fail closed). The preStop then
   does not report success: it logs `the operator did not confirm that the
   serving label is off`, fails readiness at once and goes on with the same
   drain. It does not retry itself: the operator already retried, and a longer
   wait here would only keep the pod Ready and labelled while the label cannot
   be removed. This is the safe choice because the pod is stopping anyway
   (the announcement is remembered, so the next operator pass removes the
   label; readiness has failed, so a client LoadBalancer that follows the
   endpoints drops the pod), and flared keeps answering for at least
   `cluster.servingOffWaitSeconds` after readiness failed. A client therefore
   sees no error and no wait beyond the usual bound; the only difference is
   that the label can stay for up to one operator pass longer than readiness
   (E2E `client-serving-gate` G9, seam `FLARE_TEST_SERVING_LABEL_FAIL_FILE`);
   **Stop and add are one consistent state in the API object.** The label is
   taken off by ONE merge patch that also sets the annotation
   `flare.gree.net/serving-stopped=<pod UID>:<restart count of the flared
   container>` (bound to the UID). The ADD is decided on ONE read of the pod
   (same UID, no `deletionTimestamp`, no current serving-stopped annotation,
   and the pod's own stop marker absent; an unreadable marker is no add) and
   done by ONE JSON patch that tests `metadata.resourceVersion` of that read
   (and the UID): a stop or deletion that starts after the read changes the
   version, the API refuses the patch and nothing is added (log: `serving label
   ADD patch for <pod> was refused by the API`; decisions are logged as
   `serving label ADD decided for <pod>` / `serving label ADD refused for
   <pod>: <why>`). The annotation is stale once the container has restarted
   (its restart count is larger) or the pod is another incarnation; the add
   that follows the new flared's readiness removes it in the same patch. The
   marker is still written BEFORE the announcement (the operator reads it as
   the proof for a container-only stop that is not Terminating), so an
   announcement that is processed only after an add is not prevented by the
   marker order but undone at once: the label is off before the reply, which
   the preStop waits for before it fails readiness (E2E G10, G11; seams
   `FLARE_TEST_SERVING_ADD_DELAY_FILE`);
2. creates `/tmp/flare-stopping`: the readiness probe fails from then on. It
   comes after the reply on purpose: with readiness failing first, the
   partition Service that still named the master being handed over had no
   endpoint, and clients that connected between the end of the master-absent
   window and the Service's re-pointing were refused (CONNERR, 11 errors over
   3.1 s in the delete-master E2E);
3. waits at least `cluster.servingOffWaitSeconds` (default 10) so a load
   balancer that follows the endpoints stops sending new connections;
4. only then the existing drain (proxy, forwards delivered, quiet).

flared keeps answering throughout, so a request already on the pod finishes.
If the operator cannot be reached (down, not the leader) the `preStop` goes on
(its log says so): readiness fails by itself within the probe's failure window
and the operator removes the label at its next pass, but a load balancer may
still send for that long. Why not a narrow self-patch of the label by the pod:
it needs `patch` on pods for the flared service account (every flared pod could
relabel any other pod of the namespace; RBAC cannot restrict by label) and a
TLS client in the flared image; the operator-port announcement needs neither
and can do no more than take a label off.

### A hard crash cannot be announced: the bound

SIGKILL, a segfault, an OOM kill, a lost node: no `preStop` runs. The bound
that holds, and the test that checks it (`client-serving-gate` G5): the dead
flared's connections end at once, a new connection to the pod is refused or
reset at once while the process is down, and the new process listens only after
its storage is open. So a client **fails fast, never hangs**: requests sent to
that pod fail (errors are possible, until the operator takes the label off at
the new flared's registration, seconds) and none waits more than 2 s. A client
should retry on another connection. Nothing in the chart can avoid these
errors: the pod's death is not known beforehand.

## A handover aborted with the successor's pre forwards not proven harmless {#handover-pre-unconfirmed}

Alert `FlareHandoverPreUnconfirmedHeld`, Event `FlareHandoverPreUnconfirmed`, operator log `CRITICAL: ... pre forwards ... NOT proven harmless`.

A planned handover from an older release (rc81) old master aborted while draining, with client writes the successor had passed to it neither answered nor older than the old master's process. Such a write could still be applied by the old master as a replica's copy after a promotion and be lost. The ledger entry (`status.handovers[].preUnconfirmed`) is kept for every later attempt; once the attempts are used up the old master is **not** given to the one-map drain, the failover or the refill while its process lives (a Terminating pod counts: its preStop keeps the process alive), and rolling stops. The hold ends by itself when the old master's pod is gone.

A person decides: update the old master pod to the new release by a restart that does not promote (the process is then retired), or, accepting that the writes in question may be lost, remove the entry from `status.handovers`. A ledger that cannot be read also stops rolling and every one-map drain (CRITICAL `handover ledger unreadable`).

## Cordon (`kubectl cordon` / `drain`) moves the pods off a node {#cordon-move}

Design: `flare-ci-inputs/decisions/NODE-OPS-NOSTOP-IMPLEMENTATION-PLAN-2026-10-26.md`
section C. State machine: `flare_operator/FlareOperator/StateMachine/NodeMove.lean`.
Chart values: `nodeReplacement.*` (needs `nodeGuard.enabled`; the chart refuses
`nodeReplacement.enabled` without it). `FLARE_NODE_REPLACEMENT=off` on the
operator turns the whole feature off.

**The plan, per pod (no setting).** Before a pod is deleted or made a proxy
the operator plans what happens to its claim, from the nodes, the pod and its
volumes; it is made again on every pass, so the pod needs nothing from you.
tmpfs (`emptyDir`) pods have no claim: they always come back empty and resync
(E2E `node-ops-switch-tmpfs-cordon-*`: errors 0, missing 0).

| result | when | what the cordon move does |
|---|---|---|
| **keep** | a node exists that is Ready, not cordoned, has no `NoSchedule` / `NoExecute` taint the pod does not tolerate, matches the pod's `nodeSelector` and required `nodeAffinity` and the PV's `nodeAffinity`, has the pod's cpu / memory requests free (allocatable minus the requests of the pods there) and passes the pod's required `podAntiAffinity` | nothing to the claim: the pod is deleted and the StatefulSet recreates it **on the same claim**, with its old data (E2E `node-ops-switch-nfs-zone-cordon-keep`). It catches up as a replica (WAL archive; a snapshot if it is behind the archive). |
| **reseed** | no keep node, the claim passes the conditions below, and a node exists with the same filters except that the **StorageClass's `allowedTopologies`** replace the PV's `nodeAffinity` | the claim is deleted and re-provisioned (new, empty volume, usually another node/zone) and the partition is copied again (E2E `node-ops-switch-nfs-zonedyn-cordon-reseed`) |
| **nothing** | neither | **nothing is changed**: the pod is not made a proxy and not deleted, its eviction stays held (429). The reason is in `status.nodeMoves[].blocked`, an Event and the alert `FlareCordonMoveBlocked`, e.g. "no node can take over its data. keep: 1 node(s) cordoned (unschedulable); 2 node(s) outside volume pv-x's nodeAffinity. reseed: not possible (StorageClass … is kubernetes.io/no-provisioner …)". It is planned again every pass: a node that appears (or an uncordon of another one) starts the move by itself (E2E `node-ops-switch-nfs-zone-cordon-hold`, `node-ops-switch-static-cordon-pinned`). |

keep wins over reseed whenever both are possible (the data is reused, nothing
is copied). Zone-only volumes are the usual case: a block volume pinned to a
zone is kept when another node of that zone is free, re-created in another
zone when only that has room, and the pod stays put (and keeps serving) when
neither has. A static local volume (no-provisioner class, bound to one node)
is never moved: the pod stays until the node is uncordoned or removed.
Not read by the plan: topology spread constraints, the anti-affinity other
pods declare against this one, and pod-count limits other than the node's
`allocatable.pods`.

**Unschedulable after the start.** If a keep move's recreated pod stays
`Unschedulable` for `nodeReplacement.unschedulableSwitchSeconds` (default 60)
and a reseed is possible (planned again at that moment), the move switches to
reseed at step S1 (the old PV is made `Retain`; the claim goes only after the
checks below, and the old PV is kept until S6). If the volume cannot be
reseeded the move waits as before and turns [stuck](#cordon-move-stuck) after
`nodeReplacement.resyncTimeoutSeconds` (alert `FlareCordonMoveStuck`). If the
pod gets a node before S1 changed anything the move returns to keep.

**The plan is a prediction {#cordon-move-layout}.** The candidate nodes are
not a scheduler reservation, and a StorageClass's `allowedTopologies` is not
proof that the CSI driver has capacity there. The plan is made again right
before the pod is touched, but the cluster can still change in between
(another pod takes the room) and a provisioner can still fail. What really
happened is shown, never hidden: a recreated pod that stays `Unschedulable`
is in `status.nodeMoves[].reason` (and the Event
`FlareCordonMoveUnschedulable`), a `ProvisioningFailed` of the new claim in
the same place (Event `FlareCordonMoveProvisioningFailed`), and both raise the
alert `FlareCordonMoveCannotPlace`. Nothing is deleted on a guess beyond the
steps above: the old volume stays until the new copy is checked.

**Contract: an existing StorageClass is the place a volume is rebuilt.** The
operator never creates a StorageClass or a volume by itself; a reseed asks the
claim's own StorageClass (through the StatefulSet's `volumeClaimTemplates`) for
a new volume. So for a pod to be movable when its volume cannot follow it, the
class must be dynamic (not `kubernetes.io/no-provisioner`), its volumes
`Delete`-reclaimed and provisioned by it, and it must be able to provision in
a zone that still has a free node (`allowedTopologies`, or no restriction;
`volumeBindingMode: WaitForFirstConsumer` lets the scheduler pick the zone).
The chart's `nodeReplacement` description says the same.

**Cluster layout, checked beforehand (condition `NodeReplacementReady`).**
Moves should not be the first time anyone learns there is nowhere to go. When
the cluster is created and every 2 minutes after, the operator checks, for
**each flared pod** (its node taken as cordoned), with the same function the
move's plan uses, so a `True` here never meets a blocked plan on the same facts:
a *spare node* exists (the plan's keep or reseed node: Ready, not cordoned, no
taint the pod does not tolerate, the pod's `nodeSelector` / required
`nodeAffinity` match, the pod's own volume `nodeAffinity` and the class's
`allowedTopologies` allow it, **no flared pod of this cluster on it**, the
pod's effective cpu / memory requests fit what is free there). Requests are
computed as the scheduler does: the larger of the containers' sum (plus the
restartable init containers, `restartPolicy: Always`) and each init container
(plus the sidecars started before it), plus `spec.overhead`. Quantities follow
the Kubernetes grammar (`1e3`, `0.5`, `100m`, `5u`, `10Ki`..`Ei`, `k`..`E`, `+2`);
one that cannot be understood, an unknown init `restartPolicy` or pod-level
`spec.resources` is **unknown, never 0**: the node (or the pod) is ruled out, so
the answer fails closed. Every pod's claim must also be re-creatable (the
StorageClass can be read and the reseed conditions hold; a pod without a claim
needs nothing). A claim that can only be kept (static / local volume, `Retain`)
is `StorageNotReseedable` even when a keep node exists: a move could not fall
back when the kept volume's node never returns.
The answer is the FlareCluster condition (`kubectl get flarecluster <name>
-o jsonpath='{.status.conditions}'`):

| `NodeReplacementReady` | reason | meaning / what to do |
|---|---|---|
| `True` | `Ready` | every flared pod has a spare node by the move's own plan and the volumes can be re-created |
| `False` | `NoSpareNode` | the message names the pod and its zone: add a node it can run on (inside its volume's zone, with its requests free). Without it a keep move has no node, and a reseed has no node in the zone |
| `False` | `StorageNotReseedable` | the message names the pod and why (static local volume, `Retain` volume, class unreadable): a pod whose volume cannot follow it cannot be moved when its node is the only one that can run it |

`False` raises the Event `FlareNodeReplacementNotReady` once per change and the
alert `FlareNodeReplacementNotReady` (after 10 minutes). It does not stop
anything: it is the early warning; the plan before each move is the last safety
net (a pod with no place is left where it is, `FlareCordonMoveBlocked`).
Like the plan, it is a prediction.

*reseed conditions.* The claim is deleted only if **all** hold, checked when
the move starts and again before the claim is deleted: (1) the pod has exactly
one claim, it has a `storageClassName` and that StorageClass exists; (2) its
`provisioner` is not `kubernetes.io/no-provisioner`; (3) the PV has the
annotation `pv.kubernetes.io/provisioned-by` equal to that provisioner; (4)
the PV's `persistentVolumeReclaimPolicy` is `Delete`. There is no allowlist of
provisioners: a dynamic provisioner that made the volume and a `Delete`
policy are what make a deleted claim re-created. Anything unreadable (API
error, missing permission) fails the check. Static local PVs and hostPath are
never reseeded. The operator's ClusterRole therefore always carries
`delete` on claims and `patch` on volumes (conditional, uid-guarded, see the
steps).

The reseed is a state machine in `status.nodeMoves[].reseed` (`phase`; the
move's own `phase` is `reseeding`). Each step is written (with the leader
generation, `gen`) **before** it runs, so a restarted or new leader resumes
from the record, and the claim/pod/PV are always addressed by the recorded UID:

| step | what happens | stops (held, nothing further is changed) |
|---|---|---|
| S0 `verify` | fresh count: at least `minCopies - 1` real copies besides this pod; claim, PV and policy are the recorded ones. An uncordon still cancels the move here | fewer copies, unreadable, another uid, PV not `Delete` |
| S1 `retainOld` | the old PV is set to `Retain` (patch conditional on its resourceVersion) | the PV changed |
| S2 `deleteClaim` | the old PV is read again and must still be `Retain`; the copies are counted again; the claim is deleted (uid precondition, the claim stays `Terminating` while the pod uses it) | the PV is not `Retain`, fewer copies, a claim or pod with another uid is already there |
| S3 `deletePod` | the old pod is deleted (uid precondition) | |
| S4 `awaitNewClaim` | the StatefulSet creates a new claim (another uid) bound to a **new** PV and a new pod; a pod it made while the old claim was `Terminating` is deleted (uid precondition) | the new claim is bound to the old PV; STUCK after `resyncTimeoutSeconds` |
| S5 `resync` | like `resyncing`: the new pod is seated as a replica; when synced it gets the serving label back | STUCK after `resyncTimeoutSeconds` (the old PV stays `Retain`) |
| S6 `releaseOld` | the copies are counted again (the new one counts, at least `minCopies - 1`) and the old PV goes back to `Delete`; its provisioner releases the disk. The move is `done` only when the PV is gone or being removed | fewer copies: the old PV is **kept** (`Retain`), Event `FlareReseedOldVolumeKept` |

Because the disk is released last, a copy lost at any moment before S6 never
costs the moved copy's data. **Recover a kept old volume:** the old PV is still
there (`kubectl get pv <name>`, `Retain`, `Released`). Clear its `claimRef`
(`kubectl patch pv <name> --type=json -p '[{"op":"remove","path":"/spec/claimRef"}]'`)
so it is `Available`, create a claim with `volumeName: <name>` and use it as
the flared data dir as it is (not with `--wal-standby-restore`). To drop it
instead, delete the PV and its disk by hand once the partition is healthy.
The move's `minCopies` keeps its meaning: N counts the moving copy, N - 1
real copies besides it are required to start (and in S0 and S2).

**Check the copy count first.** The chart defaults are `cluster.replicas: 3`
(a master and two replicas per partition) and `nodeReplacement.minCopies: 3`
with `nodeReplacement.enabled: true`: a move keeps a replica besides the
master. A cluster that sets fewer copies explicitly (pf-dev: 1 master + 1
replica) is below `nodeReplacement.minCopies`: no master or replica can be
moved, every such move is blocked, the guard keeps refusing those evictions,
and `kubectl drain` waits until it times out. For such a cluster choose one:

- `cluster.replicas: 3` (or more): moves run with two copies left; or
- `nodeReplacement.minCopies: 2`: 2-copy partitions move, with the master
  as the only copy while the moved replica is rebuilt — an explicit,
  accepted risk (if the master fails meanwhile there is no replica to
  promote; on tmpfs its data is lost); or
- `nodeReplacement.enabled: false`: no cordon move; drains go through the
  node guard's older rules (graceful delete + handover).

**What happens.** A Node gets `spec.unschedulable=true`. For each flared pod on
it, **one pod at a time** (cluster-wide, also with two cordoned nodes), the
operator records a move in `status.nodeMoves` and walks it through:

| phase | meaning |
|---|---|
| `pending` | started; a master asks the ordered handover (demote → drain → promote) for a successor on an uncordoned node, a replica is demoted to a proxy |
| `handingOver` | (master only) the handover runs |
| `proxied` | the pod is a proxy; the operator removes its `flare.gree.net/serving` label |
| `unserved` | (bounded: held after `drainWaitSeconds`, [stuck](#cordon-move-stuck) after `unservedTimeoutSeconds`) waiting until (a) the client Service (`<name>-nodes-external`, which selects the label) no longer lists the pod in its EndpointSlices, (b) the pod's `client_requests` (data requests) did not grow for 10 s (`quietSeconds`; an older flared without it: `total_connections` minus the operator's own stats connections), (c) `curr_connections` is 0 (minus the operator's own one), and flared's own `own_role` is `proxy`. The quiet baseline is bound to the flared process (`reconstruction_boot_id`): a restarted flared, or a counter that went down, starts the 10 s again |
| `reseeding` | (the plan is reseed, or a keep move switched to it; replaces `released` … `done`) the steps S0–S6 above; the node guard keeps holding the pod's eviction, the operator deletes the pod itself (S3) |
| `released` | written **only by the operator**. The node guard now lets an eviction or delete of this pod through. If nothing evicts within 60 s the operator deletes it (UID precondition) |
| `deleted` | the old pod is gone; waiting for the StatefulSet to recreate it (counts against `resyncTimeoutSeconds`, like `resyncing`) |
| `resyncing` | the StatefulSet recreated it on another node; the operator seats it as a replica; when Ready, Active and synced (R3 eligible) as a Slave it gets the serving label back — never while it is Terminating. Bounded: a pod that does not become such a Slave within `nodeReplacement.resyncTimeoutSeconds` (the chart sets 3600 s; an operator run without that setting uses 1800 s; counted from entering `deleted` / `resyncing`) makes the move [stuck](#cordon-move-stuck) |
| `done` | finished |
| `cancelled` | the node was uncordoned before `released` (see below) |

`kubectl get flarecluster <name> -o jsonpath='{.status.nodeMoves}'` shows the
record; the operator log lines start with `NODE MOVE`; Events carry
`FlareCordonMoveStarted / Blocked / Held / Stuck / Released / Cancelled / Done`, the
Warnings `FlareCordonMoveOnCordonedCopy` (below), `FlareCordonMoveUnschedulable` and
`FlareCordonMoveProvisioningFailed` ([prediction](#cordon-move-layout)), and for
reseed `FlareReseedStarted` and the Warning `FlareReseedOldVolumeKept`.

**Not enough copies (`FlareCordonMoveBlocked`).** (A block that is only a lack of capacity can be turned into a node
request: [capacity reservation](#cordon-reservation), off by default.) The move starts only if the
partition would keep enough *real* copies. A real copy is on another node
than the pod being moved (a cordoned one counts too), Active in the map with its pod Ready, has the same
`rocksdb_master_id` and `rocksdb_source_epoch` as the master, is not
quarantined and not reported `rocksdb_copy_identity_consistent 0`, has no
open replica repair and no new drop/failed write from the master since the
operator saw it. (A copy, or a master, that does not report its master id
and source epoch is not a real copy: a missing value never matches.) The
copy being moved counts toward
`nodeReplacement.minCopies` (default 3: master + 2 replicas → 2 real copies
remain); at least one other real copy must always remain. If fewer would
remain the move does **not** start, the pod is listed in
`status.nodeMoves.blocked` with the reason, an Event fires, and the eviction
of that pod stays refused (HTTP 429, `kubectl drain` waits and retries). Fix
it by adding a copy (`replicas`), waiting for a repair/rebuild to finish, or
uncordoning; setting `nodeReplacement.minCopies: 2` moves 2-copy partitions
too, with the master alone while the replica is away — an explicit, accepted
risk.

- The alert `FlareCordonMoveBlocked` is raised only while NO move is
  running; a blocked pod behind a running move shows in
  `status.nodeMoves.blocked` only.
- A copy on ANOTHER cordoned node counts: the node guard holds that pod's
  eviction until its own move is released, and one move runs at a time, so it
  stays while this one is away. When every copy left during a move is on
  cordoned nodes, the move still starts, with the log line `WARNING: NODE
  MOVE <pod>: … other copies are only on cordoned node(s)` and the Warning
  Event `FlareCordonMoveOnCordonedCopy`. Do not let those nodes be removed
  (forcibly, outside the API) before the move is done: uncordon one or add a
  copy if they must go.
- Also blocked: a pod that is not Ready, is Terminating, is not in the map
  or has no serving label (`the pod is not Ready or is terminating`), and a
  master with no caught-up replica on an uncordoned node (`no caught-up
  replica on an uncordoned node to take the master over`). A Down flared pod
  on a cordoned node therefore stops the drain until it is Ready again or is
  removed with the [break-glass](#cordon-move-break-glass) override.

**Held (`FlareCordonMoveHeld`).** Either the client Service still reached the
pod 120 s (`drainWaitSeconds`) after the label was removed (clients keep
connecting through a load balancer that has not dropped the pod, or hold
connections open), or the handover aborted three times. The pod stays a
proxy / master, **nothing is deleted**, the reason is in
`status.nodeMoves.moves[].reason`. It releases by itself if the evidence turns
up later. Look at `kubectl get endpointslices -l kubernetes.io/service-name=<name>-nodes-external`,
the load balancer's targets, and the pod's `stats` (`client_requests`,
`curr_connections`). Flared closing a client connection after a response is
**not implemented yet** (L9): a client that never reconnects keeps the pod
held; a later change adds it. A held move turns [stuck](#cordon-move-stuck)
after `unservedTimeoutSeconds`.

**How long `unserved` takes (client idle timeout).** Flared closes a client
connection that has been idle for its client idle timeout: `net_read_timeout`,
600 s, unless `spec.rocksdb.clientIdleTimeoutSeconds` (flared
`client-idle-timeout`) is set. A client that keeps a connection open but idle
(a persistent libmemcached connection) therefore keeps the moved pod
`unserved` for up to that long — worst case about 10 min per pod, with
`FlareCordonMoveHeld` after `drainWaitSeconds` (120 s). The other flared
pods' forwarding connections to the moved pod do not hold it that long: the
sending flared closes a forwarding connection it has not used for 30 s, so
without such a client the move is released about 30 s after the pod became a
proxy (see [spec.md](spec.md#normal), "Connections are of three kinds"). Watch it with the
operator metrics `flare_operator_cordon_move_unserved_seconds` (the running
move) and `flare_operator_cordon_move_last_unserved_seconds` (the last released
move), or `status.nodeMoves.moves[].unservedMs`. To tune:

- Shorten `spec.rocksdb.clientIdleTimeoutSeconds` (chart
  `cluster.rocksdb.clientIdleTimeoutSeconds`). It is applied by SIGHUP, no pod
  restart; removing it goes back to 600 s. It only changes the connections
  flared accepts; the connections flared opens keep their own timeout. A short
  value closes idle clients sooner: a client behind a load balancer that
  forgets a half-closed connection (seen at about 30–135 s on real paths) may
  then wait in `close()` for libmemcached's SO_LINGER (1000 s) if it comes
  back to that connection later than the load balancer remembers it.
  Removing it rewrites `extra.conf` only while `spec.rocksdb` still sets
  another field (the chart always does): with `spec.rocksdb` empty the
  operator leaves the file as it is, so remove the line by hand there.
- Or raise `nodeReplacement.drainWaitSeconds` above the client idle timeout,
  so the normal wait does not raise `FlareCordonMoveHeld`.

**Uncordon.** The operator writes `cancelled` (generation + 1) **first** and
puts the serving label back **after** that write succeeded, so an eviction
that races the uncordon either sees `released` (the move completes) or does
not see it at all. After `released` an uncordon does **not** cancel the move:
the guard now holds evictions of the pod (its node is no longer cordoned),
and the operator deletes the pod itself `evictWaitSeconds` (60 s) after the
release; the recreated pod may come back to the uncordoned node. While
a master's handover runs it is not interrupted; the move ends right after.

**Eviction/delete rules** (node guard: a pod DELETE, or an eviction judged as
that pod's delete). A pod with a move, or any flared pod (a proxy too) on a
cordoned node without one, is refused with 429 until its move is `released`
**and** the pod UID matches, it has no serving label, and its node is still
cordoned. The webhook
writes only `admitted` (move id, generation, AdmissionReview uid) as a
compare-and-swap on `status.nodeMoves` just before it allows, only as the
lease holder with at least 5 s of lease left, and re-checks the lease after
the write; a dry run writes and allows nothing. If the write fails the
request is refused and retried by `drain`.

### A cordon with no spare node: capacity reservation {#cordon-reservation}

Design: `docs/design-cordon-reservation.md` (issue `flare-cordon-autoscale-reservation`).
**Off by default**, a chart switch only (no CR field): `nodeReplacement.reserveCapacity.enabled: true`
(env `FLARE_NODE_REPLACEMENT_RESERVE_CAPACITY=on`; the numbers are `FLARE_NODE_REPLACEMENT_RESERVE_*`).
Switching it off (or `nodeReplacement.enabled: false`) makes the operator delete every reservation pod of the
cluster and clear the records at the next pass.

**What it does.** A pod on a cordoned node that has no spare node is `blocked` (`FlareCordonMoveBlocked`,
[above](#cordon-move)). When that block is **only a lack of capacity** (the operator asks: would a *new node of the source
node's own shape*, Ready, empty but for its DaemonSet / kube-system pods, take the pod, and is at least one real node
rejected only for cpu / memory / pod count / required anti-affinity? Other nodes that are NotReady, tainted or in another
zone do not qualify; an unreadable or node-local volume never does), the operator makes **one reservation Pod** for the
candidate the move would start next. It has the flared pod's effective requests, tolerations, nodeSelector, required
nodeAffinity combined with the volume's zone term, spread and required anti-affinity; it mounts nothing, carries none of
the flared labels, has priority class `flare-reservation` (−5, `preemptionPolicy: Never`) and
`cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`, and is owned by the FlareCluster. The autoscaler sees an
unschedulable pod and adds a node. When the reservation runs on it the move is planned again **counting the room as free for
this pod only**, and the usual move follows. **The old pod is never touched before the room exists**, and not released
before the operator has checked that the *recreated* pod fits on that node (hard topology spread with the recreated pod
itself counted, required anti-affinity both ways, required podAffinity, the volume's terms, from the StatefulSet's update
revision template read fresh at that moment). A running reservation is necessary, never sufficient.

```
kubectl get pods -n <ns> -l flare.gree.net/reservation          # the reservation pods (name <cluster>-rsv-<uid8>-<attempt>)
kubectl get flarecluster <name> -n <ns> -o jsonpath='{.status.nodeMoves.reservations}'   # the records
kubectl get events -n <ns> --field-selector reason=FlareCordonReservationCreated
```

Record phases: `requested` (written, with its request unit, **before** the pod exists) → `waiting` (pod exists, no node
yet) → `bound` (running on the new node; the move starts) → `handoff` (the recreated pod exists: the reservation is
deleted and its room is the pod's) → `gone`; `held` after a timeout, exhausted attempts or a refusal.

**Events** (on the FlareCluster): `FlareCordonReservationCreated` / `NodeReady` / `Released` (Normal), `...Stolen` /
`...Timeout` / `...Skipped` (Warning; Skipped = a cap, no PriorityClass, a priority not below the flared pod's, a refused
create), and on the move `FlareCordonMovePlacementUnverified` / `PlacementRejected` / `PlacementViolation` (Warning).
**Metrics**: `flare_operator_cordon_reservations`, `..._reservation_waiting_seconds`, `..._reservation_held`,
`..._reservation_steals`, `..._reservation_requests`, `flare_operator_cordon_move_placement_unverified{reason}`,
`..._placement_rejected`, `..._placement_violation`. **Alert**: `FlareCordonReservationTimeout`
(`flare_operator_cordon_reservation_held > 0`, severity warning), present only when the switch is on.

**Bounds.** `waitTimeoutSeconds` (1200), `maxInFlight` (1), `maxPerCluster` (2), `maxTotal` (4), `maxAttempts` (2, only
before the release), `maxRequestsPerWindow` (2 per `requestWindowSeconds`, 86400), `holdSeconds` (3600),
`boundMaxSeconds` (7200). `maxRequestsPerWindow` caps the **requests the operator makes**, not nodes: **the real bound on
nodes is the pool's maximum size** (the node group maximum of the autoscaler, owned by whoever runs the pool). A request can
add no node (autoscaler at its maximum) or one; a recreated pod pending beside the reservation for a moment can add one more,
which the autoscaler removes after its `scale-down-unneeded-time`.

**On a timeout** (`FlareCordonReservationTimeout`): the autoscaler added no node that fits (at its maximum, quota, stockout,
no node group matches the pod's taints / labels / zone, or its expendable cutoff is above `reserveCapacity.priority`). The
reservation was deleted (the demand is withdrawn), the old pod was never touched and still serves, the candidate stays
`blocked` with the text `capacity reservation timed out after N s ...`. Add a node by hand (the normal pass starts the move)
or raise the autoscaler maximum; no new reservation is made for that pod before `holdSeconds`, an uncordon and a new cordon
resets that.

**`FlareCordonMovePlacementUnverified` / `...PlacementRejected`**: the reservation runs but the recreated pod would not
(or could not be shown to) fit there, e.g. a hard `hostnameSpread` whose skew the recreated pod itself exceeds, a template
that cannot be read (`template-unreadable`), a StatefulSet revision that is not yet known (`revision-unknown`: with
`updateStrategy: OnDelete` the old pod is *not* a stand-in for its successor), or a constraint kind the check does not
model (`kind-not-modelled`: `matchLabelKeys`, `minDomains` > 1, a non-default node inclusion policy, a scheduling gate, a
scheduler other than the default). The old pod is kept and the move is not released; the check repeats every pass, so it
passes by itself once the template is readable / the layout fits, and it is never decided by "the old pod would fit".

**`FlareCordonMovePlacementViolation`** (the recreated pod was bound to a node in violation of a constraint the check
models, e.g. a hard spread): the move is stopped (`STUCK`, `FlareCordonMoveStuck`) and stays stopped. **For 24 h from the
violation** (`violationStopMs`, counted from the record's `phaseMs`; the record shows `holdUntilMs`) two things hold for the
whole cluster: **no further move starts** (every candidate is `blocked` with `moves are stopped: the recreated pod … was
bound in violation of a constraint …`), and **the stopped move takes no step and no action** — it is not released, not
labelled serving again, not cancelled and not finished, even when its pod later looks ready (from the pass that found the
violation on). A move stuck for a deadline alone is not affected.

```
kubectl get flarecluster <name> -n <ns> -o jsonpath='{.status.nodeMoves.reservations}'   # violation, holdUntilMs, moveId
kubectl get flarecluster <name> -n <ns> -o jsonpath='{.status.nodeMoves.moves}'          # the move: stuck, reason
kubectl get events -n <ns> --field-selector reason=FlareCordonMovePlacementViolation
```

**To end it**: look at where the pod landed and fix the placement first (move the pod by hand, or accept it). Then wait
until the record's `holdUntilMs` has passed (24 h after the violation) and check it in the records above: from then on the
stopped move is stepped again like any stuck move, and the next move may start. Switching `reserveCapacity.enabled` off
does **not** end it early: a record with a violation stays `held` whatever the switch says.

**Delete a reservation by hand**: `kubectl delete pod <name>`. A reservation in `waiting` is treated as a missing pod and
asked again as attempt + 1 (within `maxAttempts` and the request cap); in `bound` before the release the move is cancelled
and the room asked for again; after the release it is just collected. After a rollback to an operator without this feature
the pods stay (the old operator never sees them): `kubectl delete pod -l flare.gree.net/reservation=<cluster>`.

**What it depends on.** The cluster autoscaler of the pool, with `--expendable-pods-priority-cutoff` at or below
`reserveCapacity.priority` (default −10 against −5: when the cutoff is raised, raise the priority with it; `helm template`
fails unless `caExpendableCutoff <= priority < flaredPriority`). One flared pod per node is a precondition when the requests
are lowered to two flared-sized requests per node (design §10.1: allocatable minus the resident pods ≥ 2 × the request,
cpu likewise, the hard spread, the pool minimum). **RBAC it adds** (`clusterrole.yaml`): `pods` `create`,
`scheduling.k8s.io/priorityclasses` `get`, `apps/controllerrevisions` `get`.

### Stuck moves (`FlareCordonMoveStuck`) {#cordon-move-stuck}

Only one move runs at a time, so a move that waits for ever on something
outside the operator would stop every later move. Two phases have a deadline (chart values, seconds; 0 =
no deadline):

| value | default | phase | waits for |
|---|---|---|---|
| `nodeReplacement.unservedTimeoutSeconds` | 1800 | `unserved` (from entering it) | the client Service / connections to leave the pod |
| `nodeReplacement.resyncTimeoutSeconds` | 3600 | `deleted` + `resyncing` (reseed: S3–S6, from entering each) | the recreated pod to come back as a Ready, Active, synced Slave (keep: the volume's node to run it) |

Past it the operator marks the move `stuck: true` (`stuckMs`, the phase is
kept) with the reason `STUCK in <phase> for <n> s — …` in
`status.nodeMoves.moves[].reason`, logs `NODE MOVE <pod>@<node>: STUCK in
<phase> for <n> s — …`, emits the Warning Event `FlareCordonMoveStuck`, and
sets `flare_operator_cordon_moves_stuck` (the number of stuck moves; alert
`FlareCordonMoveStuck`, no `for`). A stuck move **no longer counts as the
running move**: the next candidate starts. That is safe because the start
check counts *real* copies only and a stuck move's pod holds none (a proxy,
or a deleted pod with an unsynced replacement): a partition the stuck move
left short blocks every move that would drop it further
(`FlareCordonMoveBlocked`). A stuck move never becomes the running move again.

- **Stuck in `unserved`**: the pod stays a proxy and **is never released**:
  the node guard keeps refusing its eviction / delete (429), `kubectl drain`
  of that node keeps waiting, even if the drain evidence turns up later.
  Find what keeps reaching it: `kubectl get endpointslices -l
  kubernetes.io/service-name=<name>-nodes-external`, the load balancer's
  targets, and the pod's `stats` (`curr_connections`, `client_requests`);
  `ss -tnp` / the client side for a persistent connection (L9). Then either
  uncordon the node (cancels the move as for any move before `released`;
  the label comes back; cordon again for a new move), or accept dropping
  that client and use the [break-glass](#cordon-move-break-glass) override.
- **Stuck in `deleted` / `resyncing`**: the old pod is already gone; there is
  no data action left. The partition has one copy fewer until the
  replacement syncs. Find why: `kubectl get pod <pod> -o wide` (Pending:
  scheduling, node-local PV, resources), `kubectl describe pod`, its flared
  log and `stats` (`repl_read_source_eligible`, role/state in the map), an
  open replica repair. If it later becomes a synced Slave the move still
  finishes by itself (label back, `done`). The node guard still holds
  evictions / deletes of the recreated pod while the move is unfinished: use
  the break-glass override to replace it.

### Break-glass: evicting or deleting a pod before its move is released {#cordon-move-break-glass}

Accepting that clients may be dropped and, for a master/replica, that
unreplicated writes can be lost: use the audited override of the node guard
(see [Break-glass: deleting a pod anyway](#node-guard-break-glass)):

```sh
UID=$(kubectl get pod <pod> -n <ns> -o jsonpath='{.metadata.uid}')
kubectl annotate pod <pod> -n <ns> --overwrite flare.gree.net/delete-override=$UID
kubectl drain <node> --delete-emptydir-data --ignore-daemonsets   # or kubectl delete pod
```

The override names one pod by UID and is logged by the operator (`NODE GUARD:
allowed ... delete-override names this pod`); it works with the Eviction API,
so the drain procedure does not change. A move for that pod is then cancelled
or finished by the operator as the pod disappears. To stop the whole feature
instead: `nodeReplacement.enabled=false` (or `FLARE_NODE_REPLACEMENT=off`) —
the node guard's older rules (graceful delete + handover) apply again, and
the Service selector loses the serving label requirement.

### Limits of this step

- Flared does not yet close client connections after a response (L9); the
  move relies on clients or the load balancer dropping the pod.
  An idle persistent client keeps the pod `unserved` up to the client idle
  timeout (600 s unless `clientIdleTimeoutSeconds` is set; see above).
- `curr_connections` counts every open connection to the pod; the operator
  subtracts only its own one. Any other connection still open (a client's,
  or another flared node's) keeps the move `unserved` and, after
  `drainWaitSeconds`, held; after `unservedTimeoutSeconds` stuck (the next
  move runs; this pod stays held).
- `pending` / `handingOver` / `proxied` have no deadline: a handover that
  keeps aborting is held (alert `FlareCordonMoveHeld`) and still the running
  move.
- A pod whose data has no node to go to (see [the plan](#cordon-move)) is not
  moved and nothing is changed for it: `FlareCordonMoveBlocked`, its eviction
  stays held, it keeps serving; the move starts by itself when a node appears.

## Moving to another node pool {#node-pool}

There are two tools. Do not run them at the same time.

| | cordon the old nodes ([cordon move](#cordon-move)) | change the pod template (rolling) |
|---|---|---|
| what moves the pod | the move, one pod in the cluster at a time | the operator's rolling, one pod at a time |
| volume handling | planned per pod: keep or reseed | none: the claim stays as it is |
| capacity checked before the pod is touched | yes (a prediction) | **no** |
| client traffic | drained from the client Service first | the [preStop drain](#graceful-delete-proxy-first) |
| a pod with no place | not touched, `FlareCordonMoveBlocked` | deleted, then Pending; rolling stops |

Prefer the cordon move. Change the template only when the pods must carry a new
rule (a toleration, an affinity).

**The chart has no `nodeSelector`, `affinity`, `tolerations` or
`priorityClassName` for flared pods.** The top-level `nodeSelector` / `affinity`
/ `tolerations` values are for the operator pod. Add flared's rules with your
own overlay (kustomize or a post-renderer) on the StatefulSet
`<cluster>-nodes`.

**Only when the StatefulSet has no `affinity` yet** (in the manifest rendered
with your current overlay, `.spec.template.spec.affinity` of the StatefulSet is
absent), an `add` like this is enough:

```yaml
# kustomization.yaml
patches:
- target: {kind: StatefulSet, name: <cluster>-nodes}
  patch: |-
    - op: add
      path: /spec/template/spec/affinity
      value:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
            - matchExpressions:
              - {key: <pool label>, operator: In, values: [<old pool>, <new pool>]}
```

**When an `affinity` is already there** (your overlay already pins a pool, or
sets `podAntiAffinity` or other node rules), do not use that `add`: a JSON
Patch `add` on an existing member replaces its whole value (RFC 6902 §4.1), so
every other rule under `affinity` would be dropped. Edit the overlay that sets
it instead and change only the pool expression:

- keep `podAntiAffinity`, `podAffinity` and every other `matchExpressions`
  entry as they are;
- change the pool entry's `values` in **every** `nodeSelectorTerms` term
  (`[<old pool>]` → `[<old pool>, <new pool>]`). Do not add a new term for the
  new pool: terms are ORed, so a term with only the pool entry drops the other
  node rules for pods placed through it.
- Before applying, render and compare with what runs now: the StatefulSet's
  diff must show only the pool `values` changed (`kubectl diff`, or the Argo CD
  diff, the same).

```bash
# render with the same values and overlay / post-renderer the release uses
helm template <release> ./helm/flare-operator -n <ns> -f <values.yaml> \
  --post-renderer <your renderer> > new.yaml      # or: kustomize build --enable-helm <overlay dir>
kubectl -n <ns> get sts <cluster>-nodes -o yaml > live.yaml
# compare .spec.template.spec.affinity of the StatefulSet in the two files
```

The overlay is part of the release from then on: **every later `helm upgrade`
(including the StatefulSet re-creation in [#resize](#resize)) must run with the
same overlay or post-renderer**. Without it the rendered StatefulSet loses the
rules, and the template change rolls every pod again.

**The new pool.**

- Nodes: one per flared pod (`partitions × replicas`) or more. The chart's
  `hostnameSpread: soft` only prefers that. Keep spares.
- CPU and memory: each node has the pod's **requests** free. On tmpfs also make
  sure the node can really hold the memory limit (the data lives in it).
- Zones: for a kept volume, nodes in the zone of that volume. For a reseed, a
  zone the StorageClass's `allowedTopologies` permits;
  `volumeBindingMode: WaitForFirstConsumer` lets the scheduler pick it.
- Taints: the old pods must already tolerate them. A move is planned from the
  **live pod's** selectors, affinity and tolerations, not from the new template.
  So either do not taint the new pool, or first roll out the toleration.
- If the pods are pinned to the old pool by an overlay, first widen the rule to
  allow both pools (a rolling) and narrow it after the move.
- The operator pods need a place too (chart values `nodeSelector`, `affinity`,
  `tolerations`).

**Check before you cordon.** `NodeReplacementReady` should be `True`
([what it checks](#cordon-move)):

```bash
kubectl -n <ns> get flarecluster <name> -o jsonpath='{.status.conditions[?(@.type=="NodeReplacementReady")]}'
```

It asks, for each pod **alone**, whether some spare node can take it, and a
spare node in the old pool counts. `True` does not say the new pool can hold all
the pods. Count that yourself.

**Procedure (cordon move).** The copy count must reach
`nodeReplacement.minCopies` ([check it](#cordon-move)).

1. `kubectl cordon <old node>`. For each flared pod on it the operator runs one
   move; replicas before masters, and a master is handed over first.
2. Watch until its moves are `done`:

   ```bash
   kubectl -n <ns> get flarecluster <name> -o jsonpath='{.status.nodeMoves}'
   kubectl -n <ns> get pods -l app=flare -o wide
   kubectl -n <ns> logs deploy/<release>-flare-operator | grep 'NODE MOVE'
   ```

3. Check every pod is `1/1`, then cordon the next node.

`kubectl drain <node> --ignore-daemonsets --delete-emptydir-data` is not needed
for the flared pods (the operator deletes a released pod itself after 60 s). Use
it for everything else on the node; for a flared pod it gets 429 until the move
has released it.

**How many at once.** One move runs at a time in the whole cluster, however many
nodes are cordoned. Cordoning one node at a time has a cost: the scheduler may
put a moved pod on an old node that is not cordoned yet, and that pod moves (on
tmpfs: copies) again. Cordoning all old nodes at once avoids this; the moves
still run one by one. Then a partition's other copies may all sit on cordoned
nodes while one moves (`FlareCordonMoveOnCordonedCopy`): do not remove those
nodes until the moves are done. E2E `node-ops-switch-tmpfs-cordon-two-nodes`
covers two cordoned nodes, not a whole pool.

**How long.** Per pod: the wait until clients have left (up to the client idle
timeout, 600 s by default; see [unserved](#cordon-move)), the preStop drain, the
start, and for tmpfs or a reseed the copy (about
`2 × copy size ÷ snapshotBwlimit`). Time the first move
(`flare_operator_cordon_move_last_unserved_seconds` is the first part) and
multiply by the number of pods.

**tmpfs and PV.**

| data | what a move does | the new pool needs |
|---|---|---|
| tmpfs | empty pod, full copy | room |
| PV, **keep** | same claim, old data, catch-up | nodes where the volume can attach (its zone) |
| PV, **reseed** | new volume, full copy; old volume released after the check | a zone the StorageClass can provision in |

Moving to a pool in other zones therefore reseeds. With no spare node the pod is
left alone; [capacity reservation](#cordon-reservation) (off by default) can ask
the autoscaler for a node. It judges by the shape of the **old** node and is not
verified for a pool change, so size the new pool first.

**Stop or go back.**

- Pause: cordoning no further node is **not** a pause. The operator starts the
  next move by itself from any node that is still cordoned (another flared pod
  on the same node, or the other old nodes when you cordoned them all). To
  pause:
  1. Uncordon **every** cordoned node that still carries a flared pod,
     the node of the running move included (`kubectl uncordon <node>`). A node
     left cordoned for its running move to finish starts its next flared pod's
     move as soon as that one is done.
  2. The running move: before `released`, the uncordon of its node cancels it
     (`cancelled`; a master's handover that is already running is not
     interrupted, and the move ends right after it; see Uncordon under
     [cordon moves](#cordon-move) and the phase table). From `released` on it
     completes whatever you do, and its pod may come back to the uncordoned
     node. Find it and its phase:

     ```bash
     kubectl -n <ns> get flarecluster <name> -o jsonpath='{.status.nodeMoves}'
     ```

  3. Check that no new move starts: once the running one is `done` or
     `cancelled`, `status.nodeMoves` has no unfinished move, and no cordoned
     node (`kubectl get nodes`) still carries a flared pod
     (`kubectl get pods -l app=flare -o wide`). Pods not yet moved keep serving.

  To go on, cordon again.
- Cancel the running move: `kubectl uncordon <node>`, before it is `released`.
  After that it completes, and the pod may return to the uncordoned node. Nodes
  still cordoned go on starting their moves (see Pause).
- Move back: uncordon the old nodes, cordon the new ones, same procedure.

**Before you delete the old pool.**

- No flared pod and no operator pod on it (`kubectl get pods -o wide`).
- Every move is `done` or `cancelled`, `status.nodeMoves.blocked` is empty, every
  pod is `1/1`. The record keeps only the latest few moves: judge by the pods,
  not by counting `done`.
- No PV of the cluster is bound to an old node or a zone only the old pool has
  (`kubectl get pv -o yaml`, `spec.nodeAffinity`).
- No old volume kept by a failed reseed (`FlareReseedOldVolumeKept`).

**Template change (rolling).** After the overlay is applied, follow `ROLLING:`
([Upgrading a release](#upgrading)). Rolling does not check that the new pod
fits. If it stays Pending, rolling stops at that one pod. To go back, revert the
overlay, then delete the Pending pod yourself (without `--force`): rolling does
not replace anything while a pod is not Ready. Not verified: no E2E changes a
selector or affinity (`node-ops-switch-tmpfs-helm-upgrade` rolls a label
change).

## The node pool does not fit the pods {#pool-mismatch}

| what you see | meaning | what to do |
|---|---|---|
| condition `NodeReplacementReady=False` `NoSpareNode`, alert `FlareNodeReplacementNotReady` | the named pod would have nowhere to go if its node were cordoned | add a node as the message says, before you cordon |
| the same, `StorageNotReseedable` | the named pod's volume cannot be re-created (static or local, `Retain`, class unreadable) | keep a node that can attach it, or move its data another way |
| `FlareCordonMoveBlocked`, `no node can take over its data. keep: …; reseed: …` | no node passes the plan. Nothing was changed; the pod serves | read the reasons below, fix one; the move starts by itself. Or `kubectl uncordon` |
| `FlareCordonMoveUnschedulable`, `FlareCordonMoveProvisioningFailed`, alert `FlareCordonMoveCannotPlace` | the recreated pod or its new volume did not get a place | `kubectl describe pod` / `pvc`; add a node or fix the StorageClass. After 60 s it switches to reseed if possible, after 3600 s it is [stuck](#cordon-move-stuck) |
| a pod Pending `Unschedulable` during `ROLLING:` | the new template's requests or rules fit no node | add a node, or revert the change and delete the Pending pod ([above](#node-pool)) |

Reasons in the blocked text:

| reason | fix |
|---|---|
| `without the free cpu` / `free memory the pod requests`, `full (pod count)` | larger or more nodes |
| `tainted <key>:<effect>, which the pod does not tolerate` | remove the taint, or roll out the toleration first |
| `not matching the pod's nodeSelector` / `nodeAffinity` | label the nodes, or widen the rule (the live pod's rule counts) |
| `excluded by the pod's required podAntiAffinity` | more nodes or zones |
| `outside volume <pv>'s nodeAffinity` | a node in the volume's zone (otherwise only a reseed) |
| `outside the StorageClass's allowedTopologies` | a node in a zone the class allows |
| `reseed: not possible (…)` | the class is `kubernetes.io/no-provisioner`, the PV is not `Delete` or not provisioned by the class, or they cannot be read: [reseed conditions](#cordon-move) |

The plan does not read topology spread constraints, a StorageClass's real
capacity, or whether the memory limit fits the node.

## FlarePlacementNotSpread (warning, ticket) {#placement-spread}

**What it means.** The operator reads the Kubernetes node of every flared pod
and gives copies and masters to pods so that one node failure costs the
least: a new copy goes to a pod on a node that holds **no other copy of the
same partition**, and a master (a promotion, a handover successor, a refill)
goes to a pod on a node that holds **no other partition's master**. These
are preferences: when no candidate satisfies them the operator proceeds as
before, and nothing that guards data (a live Active slave, promotion
evidence, the proven order of followers, `minCopies`) is relaxed for them.
Example, 3 nodes × 2 pods, 2 partitions × 3 copies: each node ends with one
copy of partition 0 and one of partition 1, and the two masters on two
different nodes.

The alert says the layout is not that: the FlareCluster condition
`PlacementSpread` is `False`

```bash
kubectl get flarecluster <name> -o jsonpath='{.status.conditions[?(@.type=="PlacementSpread")]}'
```

| reason | meaning |
|---|---|
| `CopiesShareNode` | two or more copies (master or replica, not Down) of one partition are on one node; one node failure takes both. The message lists `partition N: copies <pods> are all on node <node>` |
| `MastersShareNode` | two or more masters are on one node; one node failure fails two partitions over at once. The message lists the masters and the node |
| `CopiesAndMastersShareNode` | both |
| `Spread` (`True`) | every partition's copies and every master are on different nodes |

It is checked every 30 seconds; a clash must be seen in two checks in a row
before the condition and the Event `FlarePlacementNotSpread` say so (a
handover in progress is not reported), and the alert fires after 30 minutes
of it. A clash is reported only where it could be avoided, that is, where
the pods concerned can be given nodes that are all different (a perfect
matching of pods to nodes). For the copies of one partition: every Master or
Slave seat of that partition (not Down) gets a node of its own, out of the
node it is on and the nodes it could be run on; only that partition's seats
count, never the nodes of other partitions' pods. For the masters: every
master gets a node of its own, out of the node it is on, the nodes it could
be run on, and the nodes of the Active slaves of its partition (a handover
could make that copy the master). This is conservative for masters: the
move the operator would actually make may differ, and a clash is not
reported when no such assignment exists. Two seats that can only be on node
A, with a third that could move to C, are not reported: the count of nodes
is 3 but the overlap cannot be solved. A node counts when the cordon move's own check accepts it
for the pod: Ready, not cordoned, no taint the pod does not tolerate,
nodeSelector and required nodeAffinity and required podAntiAffinity
satisfied, the pod's requests free, and, for a pod with a claim, inside its
volume's nodeAffinity (a pod bound to its node by its data has no other
place). So 3 copies on nodes A and B with an eligible empty node C **is**
reported, and with C cordoned, NotReady, tainted or full it is not (there is
no place to move to). If the nodes or the pods cannot be read, only the nodes
the pods are on count and the condition's message says so (it then reports
less, never more). Pods whose node is not known (Pending) are left out.

**The operator only reports. It changes no pod, claim or role to repair a
layout** (user decision 2026-12-09): the repair below is done by a person,
for copies at a low-load time and on the user's instruction. No setting
turns the preference or the report off.

**How the layout breaks.** A pod that is recreated or moved (a crash, a
rolling replacement, a cordon move) keeps its role only by the operator's
map; where the *scheduler* puts a pod is not chosen by the operator, and a
pod that comes back as a proxy is seated by the rule above only if a seat of
a suitable partition is open. A cluster created before the rule existed, or
a failover with only one candidate, can leave a clash behind.

**Masters on one node: hand one over (no data is copied).** The new master is
a replica that already holds the copy, so no data moves for the new master.

1. Pick the partition whose master to move: the partition that has a replica
   on a node that holds no other master (the operator picks the same kind of
   successor: it tries the replicas on master-free nodes first).
2. `kubectl delete pod <that master pod>` once (without `--force`). The node
   guard refuses it and starts the ordered handover
   ([the node guard](#node-guard)); wait for `HANDOVER p<N> done` in the
   operator log. **Do not repeat the delete**: the pod stays and, now a
   proxy, is seated again as a replica of the new master.
3. Check `PlacementSpread` is `True` after the next checks. If not, the new
   master landed on a node that holds a master too (only such replicas were
   accepted): repeat for another partition.

**Copies on one node: re-create one of them on another node (a full copy).**
This copies a whole partition (the size of one copy) into the pod that gets
the seat, and while it runs the partition that gives up a copy has **one copy
fewer**: do it at a low-load time, one pair at a time, only when every
partition involved keeps at least `minCopies` caught-up copies, and only on
the user's instruction.

1. Find the pair in the message: partition P has copies on pods X and Y of
   node N. Keep the master where it is (the master is never the pod to
   re-create; if X is the master of P, re-create Y).
2. Exchange Y's seat with a replica W of another partition Q: pick W so
   that node N holds no copy of Q and W's node holds no copy of P (in the
   3 × 2 example: partition 0 on pods a1, a2 of node A, partition 1 on pods
   b1, b2 of node B; Y = a2, W = b2). Delete Y and W **together**, so both
   come back as proxies before either is seated: the rule seats Y in the
   partition that has no copy on node N (Q) and W in P. A pod deleted alone
   is seated back into its old partition, the only open seat, which restores
   the same layout — safe, but not a repair.
3. Delete without `--force`; a replica needs no handover. Wait for both pods
   to be Ready and Active (`kubectl get pods`, the operator log
   `Prepare` → `Active`), then check `PlacementSpread`.

The steps for copies are not automated and have not been run against a
real cluster by this release's tests (the unit tests cover the seating
rule; the E2E checks the rule, not this repair): treat step 2 as the
outline and verify each pod's partition afterwards.

**Cordon moves.** A pod moved off a cordoned node is placed by the
Kubernetes scheduler, not by the operator; the operator's part is the
master's successor (the same rule). After a move or a node replacement the
condition tells whether the new layout still holds.

## Seeding a new cluster via cluster replication {#replication-seeding}

Standing up a cluster whose data comes from another flare (classic or
operator-managed) over `cluster-replication`. The one rule that is easy to
get wrong: **backups stay OFF until the replication catch-up plateaus, then
get enabled.** Three reasons (all observed live on pf-dev, 2026-08-20):

- During the transfer the SOURCE is authoritative. A backup of a
  half-filled target protects nothing — recovery from a mid-transfer loss
  is "redo the transfer from the source", never "restore the partial S3
  backup" (which would seed stale, incomplete data under a fresher
  bootstrap window).
- `duplicate` mode only forwards writes issued AFTER it was enabled: a
  target wiped mid-transfer cannot re-fill from the stream alone, so the
  partial backup gives false confidence.
- Backup checkpoints hardlink-pin the SST set of their creation moment.
  Under bulk-influx compaction churn, nearly the whole DB diverges within
  the hour (measured: 338MB of a 416MB checkpoint had become unique bytes
  1h after creation), so every hourly checkpoint costs ~a full extra DB
  copy — and on a tmpfs cluster that cost is RAM against the pod's memory
  limit.

Procedure:

1. Pause backups and bootstrap ROLL-FREE: set
   `cluster.backup.suspend: true` and `cluster.backupBootstrap.enabled:
   false`. Both are runtime toggles — suspend is a CronJob field and the
   bootstrap flag lives in the `<cluster>-flags` ConfigMap read at pod
   start — so the pod template does not change: **no rolling restart, no
   master handoff, the replication sender's target IP stays put**. Do NOT
   set `backup.enabled: false` for a pause (that deletes/recreates the
   CronJob object; suspend is strictly gentler), and never toggle anything
   that edits the pod template mid-seed (image tags, resources, labels —
   those ALWAYS roll pods; K8s pods are immutable).
2. If the source holds PRE-EXISTING data, run an initial bulk transfer
   (snapshot-push / dump); the duplicate stream alone only carries new
   writes.
3. Enable replication on the source pointing at the TARGET MASTER directly —
   not the client LB. Each partition has a master-pinned headless Service
   `<cluster>-<partition>` whose Endpoints the operator re-points at the
   current master within a reconcile tick; look up the address:
   ```bash
   kubectl -n <ns> get endpoints <cluster>-0 \
     -o jsonpath='{.subsets[*].addresses[*].ip}'
   ```
   Pod IPs are VPC-routable (TKE VPC-CNI), so a peered source reaches them
   without the LB — no LB idle-timeout mid-stream, no slave-proxy detour,
   and an ADDRESS CHANGE MEANS THE MASTER MOVED (re-point the source and
   restart its stream; the client LB VIP is unaffected either way). Then
   verify arrival: target master `curr_items` rising, slave tracking a few
   hundred keys behind.
4. Wait for catch-up: target `curr_items` ≈ source, lag stable. During this
   window the WAL archive grows to its cap (`walSizeLimitMb`) — that is
   sizing, not a leak.
5. Resume roll-free: `backup.suspend: false` + `backupBootstrap.enabled:
   true` → sync (ConfigMap + CronJob field only; pods untouched). A stale
   pre-transfer checkpoint under `/data/flare/backups/` is pruned by the
   next run (prune-before-create); `rm -rf` it to free the RAM immediately.
   Note the flags ConfigMap propagates to pods within ~1 min, and the init
   only consults it at pod start anyway — bootstrap coverage begins with
   the next pod (re)creation, which is exactly when it matters.
6. Verify the safety net is live: backup Job `Complete` AND a fresh object
   in the bucket (`latest/p0/CURRENT` LastModified). Only from this point
   is `backupBootstrap` a real whole-cluster-loss net; before it, the
   recovery path is step 2/3 again.

## Multi-cluster CRD ownership {#multi-cluster-crd-ownership}

Running many flare instances (multiple operators, one or many namespaces) on a
single K8s cluster — the 20-30-instance target. **The `FlareCluster` /
`FlareMigration` CRDs are cluster-scoped and SHARED by every instance.** They
are one object per K8s cluster; you cannot give each instance its own copy
without minting a new API group per instance (30 near-identical CRD types —
rejected: `kubectl get fc -A` stops working, schemas drift, no single source of
truth). So the rule is: **one shared CRD, owned by nobody's instance.**

Layout:

- **One dedicated `flare-crds` release** owns the CRDs. It renders CRDs and
  nothing else:
  ```bash
  helm install flare-crds ./helm/flare-operator -n flare-system \
    --set operator.enabled=false --set cluster.enabled=false --set crds.install=true
  ```
  (In GitOps: one Application pointing at the chart with those values. Give it a
  sync-wave earlier than the instances so CRDs exist first.)
- **Every instance release sets `crds.install=false`** and consumes the shared
  CRDs. An instance never ships or owns a CRD:
  ```bash
  helm install flare-<name> ./helm/flare-operator -n <ns> \
    --set crds.install=false --set clusterName=flare-<name> ...
  ```

Why this split (do not undo it):

- **Deleting an instance is safe.** No instance owns the CRDs, so removing one
  (or its whole namespace) cannot cascade-delete another instance's CRs. Belt
  and braces: the CRDs also carry `helm.sh/resource-policy: keep` +
  `argocd.argoproj.io/sync-options: Prune=false`, so even an accidental owner
  teardown won't prune them.
- **Adding instance #21..#30 is trivial** — `crds.install=false`, new
  `clusterName`, done. No CRD coordination.

### Schema changes across many instances

- **Additive change (new optional field — the normal case):** bump and upgrade
  the **`flare-crds` release FIRST**, then roll the instances at their own pace.
  Old-version operators ignore the new field; new-version operators require the
  CRD to already know it (the schema is strict — unknown fields are pruned), so
  CRD-first ordering is mandatory. All prior changes (rocksdb, circuitBreaker,
  readBalance, standby) were additive and safe this way.
- **Breaking change (rename/retype/remove):** do NOT split the CRD per instance
  to dodge it. Add a **new served API version** (`v1alpha1` → `v1beta1`) to the
  shared CRD, serve BOTH during the transition, migrate instances onto the new
  version as they upgrade, then drop the old served version once no CR uses it.
  This is the "change the prefix/version only when you actually break" strategy —
  it isolates the break without the 30-CRD sprawl. A conversion webhook is only
  needed if old and new must be read interchangeably mid-flight; for a rolling
  per-instance cutover, served-both-then-retire is enough.

### Retiring flare from the whole K8s cluster

The guards stop automatic deletion, so removal is deliberate:

```bash
# after every instance + the flare-crds release are gone:
kubectl delete crd flareclusters.flare.gree.net flaremigrations.flare.gree.net
```

Only run this when retiring flare from the entire cluster — it removes the type
and every remaining CR cluster-wide.

## Reducing masters / partitions (shrink migration) {#shrink}

**PREFERRED (rc31+): drive the whole sequence with a `FlareMigration` CR** —
the manual choreography below still works but the CR automates it with
proven gates. Same namespace, one release:

```yaml
apiVersion: flare.gree.net/v1alpha1
kind: FlareMigration
metadata: {name: shrink-1p, namespace: <ns>}
spec:
  source: <current clusterName>
  target: {name: <new name>, partitions: M, replicas: R}
  externalService: <client-facing Service to flip at cutover>
```

Phases (watch `kubectl get fmig`): Provisioning → Duplicating (with equal
partition counts the initial transfer is a physical snapshot push; rc33) →
**held before the forward switch** (set `spec.approveForward: true` after
verification V — #migration-forward-gate) → Forwarding →
**AwaitingCutover** (park; set `spec.approveCutover: true`) →
CutOver (Service selector flip, same LB/IP) → **AwaitingRetire** (park; set
`spec.approveRetire: true`) → Retired (source STS+CR deleted, PVCs kept).
`spec.paused: true` freezes any phase; `spec.abort: true` rolls back
(refused once the forward switch was issued — #migration-forward-abort).
All gates are machine-checked (Migration/Types.lean).

`target.replicas` (copies per partition) defaults to **3**, like
`cluster.replicas`. Keep it at least `nodeReplacement.minCopies` (default 3):
with fewer copies every [cordon move](#cordon-move) of the target cluster is
blocked.

### The forward switch is client-visible {#migration-forward-gate}

Forwarding is NOT a bookkeeping step: from it on the source flared runs in
forward mode — every client read and write that reaches the source is
proxied synchronously to the target and answered from it; the source's own
copy stops changing (cluster_replication.cc on_pre_proxy_read/write,
op_set/op_delete/op_incr). Until 2026-10-11 the operator switched as soon
as the target's summed `curr_items` ≥ the source's for 6 ticks — a key
COUNT, which equal counts with wrong values, missing deletes or a seed that
never ran also pass.

Now the switch needs ALL of, for THIS attempt (status.attemptBaseline is
read before duplication is enabled):
- key counts converged for 6 ticks, counted only while Duplicating;
- every source master: `cluster_replication_seed` completed_* and its
  `cluster_replication[seed_completed]` above the baseline, same process;
- loss over the WHOLE attempt (seed included): `proxy_write_dropped` and
  every `cluster_replication[forward_dropped_*|forward_failed_*|
  forward_missing_*|seed_failed]` unchanged since the baseline. A restart,
  a replaced pod, a counter that went down, an unreadable master, or a
  baseline read while replication was already on → **Unknown → held**
  (recreate the migration; nothing is inferred). `proxy_write_dropped`
  also counts in-cluster drops — a hold may be conservative;
- `spec.forwardApproval`: the line verification V prints for a MATCH only
  (docs/review-cross-cluster-2026-10-11.md §8, §9.1, `scripts/flare_verify_copy.py`):
  `v=1|verdict=MATCH|verified_at=..|attempt=<status.attemptId>|src=..|dst=..`.
  The operator re-reads every source and target partition master at the
  switch and refuses another attempt, any changed pod UID / start time /
  master id / copy id / epoch / sequence number, an unreadable master, or a
  verification older than 3600 s. `spec.approveForward: true` (a boolean)
  is NOT accepted any more — the message says so.

Procedure (ordered; every step a human act):
1. Stop client writes to the source (outside the operator; the operator
   cannot observe a fence — it only sees positions not moving).
2. Capture both sides and run V with `--attempt-id` = `status.attemptId`
   and the attempt baseline taken before the migration was created.
   Capture = `repl_snapshot` + `flared --dump-checkpoint` (§12; `dump`
   changes a master and makes the scan UNKNOWN). Capturing a real cluster
   is NOT approved; `scripts/flare_v_capture_kind.py` refuses any context
   but kind.
3. Only on MATCH: set `spec.forwardApproval` to the printed approval line.
   One use: the line a switch was issued with is recorded in
   `status.forwardApprovalConsumed` and refused again.
   The switch is issued only when, in the same tick, EVERY source pod (any
   role) reports `cluster_replication on`, mode `duplicate` and no
   asynchronous forward in flight: `cluster_replication_forward_in_flight`
   is 0 AND `cluster_replication[forward_enqueued]` EQUALS the sum of its
   outcomes (applied, noop_*, missing_*, failed_*, dropped_{abandoned,
   down, stopping, retries, unknown_op}). Otherwise "switch precondition:
   …". A reply the operator does not trust holds the switch, and the
   operator log says why ("replication state not trusted (…)"). Such a reply
   is incomplete, carries a non-numeric or unknown counter, repeats a name,
   or lacks the in-flight gauge (a flared older than 4ceabfb).
4. Keep writes stopped until the phase is **AwaitingCutover**. Pods apply
   forward one by one (ConfigMap + SIGHUP each, up to ~2 min apart); in
   between some pods answer clients from the target and others from the
   source. With writes stopped both hold the same data; a write in that
   window can be served from one side only, read stale through the other,
   or overwritten by an older asynchronous forward. The operator advances
   only when every pod REPORTS forward (not the rendered config), nothing is
   in flight, and the approval still holds against the live masters; a
   moved position holds it in Forwarding ("re-run V and set a new
   forwardApproval"). It detects such a write — it cannot undo what a
   client already saw. Abort is refused there (#migration-forward-abort).
5. Resume writes after AwaitingCutover.

If held in Forwarding by a moved position: keep writes stopped; do NOT set
the source back to duplicate (pods already in forward hold target-only
writes); capture both sides again and run V. MATCH → set the new line (it
advances). DIFFERENT → the listed keys need a decision (repair R is not
implemented); the migration stays held.

A source that already shows forward (rendered, or any pod applying it)
while the phase still says Duplicating — e.g. the operator crashed between
the CR patch and its status patch — moves to Forwarding with no action;
abort is refused from then on in every phase.

`status.message` names the condition that holds. Nothing here repairs a
difference or re-seeds; R (repair) stays a separate, approved procedure.

### Cross-cluster seed without snapshot push (opt-in) {#cross-cluster-per-key-only}

`spec.clusterReplication.snapshotPush: false` makes every cross-cluster
seed a per-key merge dump: the destination keeps its own history, so a
destination master restart is an ordinary restart (with a snapshot push the
destination takes the source's history and, today, stays masterless after a
restart — review-cross-cluster §10/§13, unresolved). Default unchanged
(true). Set it together with `enabled: true` (it is read when a seed starts;
a running seed is not affected). Needs a flared that knows
`cluster-replication-snapshot-push`: an older flared rejects the config.
Check: source stat `cluster_replication_snapshot_push off`, seed state
`completed_dump`, `cluster_replication[seed_snapshot_push_disabled]` moved,
destination `rocksdb_snapshot_bootstrap` unchanged. Costs: a slower seed
and `dump` on the source master (reaps expired keys, takes the iteration
slot and the whole-DB read lock for the seed). Choosing it for a real move
is a decision that has not been made.

### First cross-cluster move: per-key seed under an explicit write stop {#initial-migration}

Method approved for development and verification (user, 2026-10-13). Not
approved: any change to a real environment, pf-dev, real data, capture of a
real cluster, the web switch, or a destructive step. Every step below is a
human act unless it says the operator does it.

**Seed: per-key only.** The snapshot-push seed and its history adoption
(A/B, cluster-replication-faults T4/T5 = X4) are OUT of this move; their
known defects stay open and are not closed by it. The push path is closed by
configuration on BOTH sides:

| Side | Setting | Check before any seed |
|------|---------|-----------------------|
| every source CR that targets the destination | `clusterReplication.snapshotPush: false`, set before or with `enabled: true` (a FlareMigration's `startDuplicate` merge patch keeps it) | source stat `cluster_replication_snapshot_push off` on every source pod |
| destination CR | `clusterReplication: {enabled: false, snapshotPush: false}` (a FlareMigration provisions this itself when its source has `false`, ee13ef8; the operator renders the switch with replication off only from be60dbb — an older operator drops it) | destination stat `snapshot_push_accept off` on every destination pod; a hand-sent `repl_snapshot_push` is answered `SERVER_ERROR snapshot_push_disabled` (be8831d) |

After the seed: `cluster_replication_seed completed_dump`,
`cluster_replication[seed_snapshot_push_disabled]` moved, destination
`rocksdb_snapshot_bootstrap` unchanged, destination master id / copy id
unchanged. Any check not met → set `enabled: false` on the source and stop;
nothing on the destination is of record yet. A source flared older than
feec633 does not know `cluster-replication-snapshot-push` (it rejects the
config line): the destination's refusal still holds (from be8831d), but the
source's own seed behaviour is then not controlled — decide before such a
move.

**Write stop: explicit, from before content verification until the switch is
complete.** flared has no write fence or read-only mode, and the operator
cannot see a fence (it only sees positions). Unchanged counters are a CHECK
of the stop, never the stop itself. The automatic write fence is not
implemented; this runbook does not claim it.

Writers to stop (all of them; a writer not listed here is a reason to stop
the move):

| Writer | Writes by | Stop by | Confirm by |
|--------|-----------|---------|------------|
| Application clients (web, batch, cron, workers) | set/add/replace/cas/append/prepend/incr/decr/delete/touch/gat (+ binary q-variants) | the owner of each client, from an inventory signed off before the window | owner's confirmation per client; then the positions below |
| People and tools (nc, flare-tools, scripts) | the same commands, `flush_all`, `orphan_purge` | access withdrawn for the window | named in the sign-off |
| `flush_all` | truncates a master (not mirrored cross-cluster) | `spec.rocksdb.flushAllEnabled: false` on source and destination | reload notice on every pod |
| Expire reaper (active master) | versioned deletes (mirrored) | **no CR field**; `reap-expired` is a flared option only | its deletes move the source position → the forward gate holds (see gap W1) |
| Lazy expiry on reads (master) | a read of an expired key deletes it (WAL only, not mirrored) | cannot be stopped while reads continue | moves the position → gate holds (gap W1); V reads a checkpoint, unaffected |
| Cross-cluster forwarder | the move itself, into the destination | — | `cluster_replication_forward_in_flight 0` and `forward_enqueued` = sum of outcomes on every source pod (the operator checks this at the switch) |
| Restore / bootstrap / orphan purge / rebuild operations | replace or remove data | none started in the window | no `rebuild_in_flight`, no restore in progress |
| Anything writing to the DESTINATION directly | — | the destination is not in service before cutover | destination positions move only with the forwarder |

Confirm the stop, all required, before capture/V:
1. every row's owner has confirmed; the inventory is attached to the record;
2. over an observation interval, every source master's
   `rocksdb_latest_sequence_number`, `cmd_set`, `delete_hits+delete_misses`
   and `curr_items` do not move (corroboration only — a writer the inventory
   missed that wrote nothing in the interval is not detected);
3. no forward in flight (row "Cross-cluster forwarder").

Then the forward-switch procedure (#migration-forward-gate): capture + V,
`forwardApproval` on MATCH only, writes stay stopped until
**AwaitingCutover**.

Resume writes only when the phase is AwaitingCutover (or, without
FlareMigration, after clients point at the destination); resumed clients use
the destination endpoint (a source in forward mode proxies to it).

Abort / roll back:
- **Before the forward switch** (V DIFFERENT, a check unmet, a hold you do
  not resolve): set the source's `enabled: false` (or abort the
  FlareMigration), keep the source as the system of record, resume writes
  on the source. The destination holds nothing of record; discard it.
- **Held in Forwarding by a moved position**: keep writes stopped; do not
  set the source back to duplicate; capture again and run V. MATCH → new
  approval line; DIFFERENT → stays held; the listed keys need a decision
  (repair R is not implemented).
- **After the forward switch**: abort is refused; there is no automated way
  back (the target holds writes the source acknowledged). A procedure that
  first moves those writes back does not exist — decide before the move.
- **After cutover**: the source is stale.

Open for this move (not closed by this runbook):
- **W1** expiry writes the stop cannot prevent (reaper without a CR switch,
  lazy expiry on reads). They hold the gate; whether to stop the reaper by
  a CR field or to accept repeated V is a decision.
- Capture on a real cluster (V needs it) is not approved; the capture
  driver refuses any context but kind.
- No automatic write fence; a NetworkPolicy fence would also cut reads and
  replication and is not designed.

### Intra-cluster replication after the move: hybrid {#post-migration-hybrid}

The destination runs **hybrid** in-cluster replication: the immediate
forward to replicas (op proxy) **and** a continuous WAL follower
(`spec.rocksdb.replIdentityForward: true`, `replFollowEnabled: true`, with
`readUnavailableError: true`). On a new cluster set all three at creation
(the chart examples do); on an existing one follow #enable-follow. WAL-only
streaming and low-latency push are a separate release; recovery from a cut
is NOT deferred — it is what the follower does.

Do not confuse the two deliveries: the cross-cluster move delivers PER KEY
(seed dump + mirrored writes, source → destination cluster); in-cluster
copies are kept by the forward plus the WAL follower (master → its
replicas).

What is accepted for production (one E2E run, continuous-replication
"ACCEPTANCE: …", b5b218a): same master and history, WAL still held; both
paths cut; creates/updates/deletes during the cut; writes stopped; healed →
the replica resumes from its applied cursor, no reconstruction / dump
fallback / container restart / pod recreation, every key equal. While it
lags, a replica read is the master's value when the master is reachable and
`SERVER_ERROR` when not — never its stale copy, never END. The cut is a kind
iptables cut: it is evidence for a network partition, not for a real AZ
failure.

Cases that need a rebuild (recorded separately, not this acceptance):
WAL retention exceeded (`needs_rebuild`/`lsn_purged`, E2E
continuous-replication-purge T6, outage phase B), failover to a new master
(survivors rebuild against the new history, E2E "planned promotion"), copy
loss (empty or unusable store → full rebuild; tmpfs: data since the last
backup is lost, #restore-in-place).

**Loss on master loss.** Replication is asynchronous. A master that dies
holding writes not yet on any replica takes them with it: zero loss is NOT
guaranteed, and WAL-only streaming would not change that. The default
last-resort promotion (`FLARE_FOLLOW_FAILOVER_WAIT_SECONDS`, an unfit copy
promoted after the wait) is LOSSY by design — never describe it as lossless.

### Abort after the forward switch {#migration-forward-abort}

Refused in Forwarding and AwaitingCutover (before: allowed). doAbort
deletes the target, which by then holds writes the source acknowledged in
forward mode and does not have — an abort there would lose them. There is
no automated way back from forward; a human decision (and a procedure that
first moves the target's writes back) is needed.

**Post-migration handoff (rc35+, mostly automatic):** target resources are
born with helm adoption metadata, so the ONE manual step is the GitOps
values switch — set `clusterName`/`cluster.name` to the target (+ its
partitions/replicas) and `helm upgrade`. The moment the release's operator
pods restart with the new `--cluster-name`, the migration-provisioned
`<target>-operator` detects the Ready successor and DELETES ITSELF,
releasing `<target>-operator-lease` immediately. Do NOT delete it by hand
before the upgrade, and do not skip the values switch: a release whose
values still name the retired source will recreate it on the next upgrade.

---

The manual procedure (two releases, cross-namespace) remains valid:

There is no in-place partition reduction (the operator refuses it). To go
from N masters to M (M < N), migrate to a new, smaller cluster with
`spec.clusterReplication` and cut over. Because one operator manages
exactly one FlareCluster (namespace + clusterName), v1 and v2 are two
separate helm releases; keys are re-hashed into v2's partition count by
v2's own index, so v1(4 partitions) → v2(2) is fine.

1. **Stand up v2** (the target size) in its own namespace/clusterName:
   `helm install flare-v2 ./helm/flare-operator -n flare-v2 --create-namespace
   --set namespace=flare-v2 --set clusterName=<v2> --set cluster.enabled=true
   --set cluster.partitions=<M> --set cluster.replicas=<R>`. Wait for it to
   converge (`nodes=… M=<M> … P=0`).
2. **Start the bulk copy** on v1: patch its FlareCluster
   `spec.clusterReplication` to `{enabled:true, serverName:<v2 nodes svc
   FQDN>, port:12121, mode:"duplicate", concurrency:2}`. The operator applies
   `mode=duplicate` → **Dumping**: v1's masters bulk-copy existing data to v2
   (re-hashed into M partitions) AND mirror live writes. The transition is
   **declarative and user-driven** — the operator does NOT auto-advance to
   forward. Watch `status.migrationPhase` (also exported as
   `flare_operator_migration_phase` → Grafana Cloud).
3. **Verify data landed on v2** before advancing: sample keys / compare counts
   on v2 (watch v2's `flare_node_curr_items` rise in Grafana Cloud). The
   cluster-replication e2e asserts a 2→1 shrink migrates every key via the
   duplicate dump, but VERIFY on your real data set.
4. **Advance to forward (your call)**: once v2 is caught up, patch
   `spec.clusterReplication.mode: "forward"` → **Forwarding** (v1 mirrors only
   live writes; the initial dump is done). Optional — you can also stay in
   duplicate through cutover; forward just avoids re-dumping.
5. **Cut over** application traffic to v2's endpoint.
6. **Stop + delete v1** (or CANCEL at any point): set
   `spec.clusterReplication.enabled=false` — the operator strips the config and
   SIGHUPs, so v1 stops forwarding (phase→None). Before cutover this is a clean
   rollback (traffic never moved). Then confirm v1 idle and
   `helm uninstall flare -n <v1 ns>`.

SAFETY — master change during migration: if a v1 partition's master
fails over/promotes mid-migration, the operator **aborts** the migration
(strips config, phase→None, bumps `flare_operator_migration_aborted_total`)
rather than shipping an inconsistent copy — source-cluster failover is never
blocked. Because the spec still says `enabled=true`, the migration
auto-restarts (fresh dump) once the cluster reconverges; to stop for good,
set `enabled=false`. (The operator only sees v1's masters; keep v2 stable
during the migration.)

Rollback before cutover is trivial (traffic never moved); after cutover,
treat v1 as the stale copy — writes since cutover exist only on v2.

CAUTION: cluster replication is the least-hardened path in this operator
(several bugs were found and fixed here). Rehearse the whole sequence on
staging with a representative data set and confirm per-key survival on v2
before doing it in production.

## Topology observation {#topology-observation}

Alerts: `FlareTopologyDeliveryLag`, `FlareTopologyGenerationMismatch`,
`FlareTopologyFeedbackUnknown`. Gauges count mapped nodes whose last usable
observation is behind/ahead of the committed version, or whose feedback is
missing, invalid, or over 60 seconds old. Counts are refreshed each reconcile;
an operator stall can freeze them. Monitor operator availability and reconcile
progress as well. A zero count is not proof of data equality or safe promotion.

1. Inspect `[TopologyAudit]` logs for node key, Pod UID, desired/reported
   version, and verdict. Check that the operator still holds its Lease.
2. For lag, inspect delivery/retry logs and the operator-to-node network path.
   Restoring connectivity should allow fenced retry; do not delete the copy.
3. For Unknown, check API/exec permissions, stats completeness, Pod replacement,
   and reconcile duration. One node is audited per pass: large clusters can
   exceed the 60-second coverage window even without a failed node. Measure
   audit coverage before deployment; do not suppress the alert as "healthy".
4. For ahead, investigate competing leaders, Lease deletion/recreation and
   persisted map history. Preserve evidence and stop rollout. Do not reset
   recipient versions or force a larger operator version to silence the alert.
   Generation recovery remains an open SAF-09 task.

These signals must not automatically cause failover, promotion, Pod deletion
or data reconstruction. Missing observations are not proof of node failure.

## Authoritative history record {#history-record}

The operator keeps each partition's accepted history in the ConfigMap
`<cluster>-history` (docs/design-authoritative-history.md). It never adopts or
overwrites a record it cannot trust:

- **corrupt / unreadable / foreign** (another FlareCluster uid — e.g. the CR was
  recreated): the operator logs CRITICAL "record is not usable" and holds
  promotions and rebuilds of the cluster. Inspect the record; if it is not
  needed, delete it, then give the migration approval below.
- **absent with a node map** (an operator release without the record, or a lost
  record): nothing is adopted automatically. Approve the migration for THIS
  cluster, after checking that every copy is healthy and the current master
  holds the data:

  ```
  uid=$(kubectl -n <ns> get flarecluster <cluster> -o jsonpath='{.metadata.uid}')
  kubectl -n <ns> annotate flarecluster <cluster> --overwrite flare.gree.net/history-adoption-approved=$uid
  ```

  The record is then adopted from the current master once every copy of the
  partition has been observed (an empty master while another copy holds data,
  or any copy unreadable, is never adopted).

  **Upgrading flared from a release without copy evidence (rc56 / older):**
  roll the flared pods only AFTER every partition shows its decision in
  `<cluster>-history` — `part N untracked` (every copy still on the old
  flared) or `part N known`:

  ```
  kubectl -n <ns> get configmap <cluster>-history -o jsonpath='{.data.record}' | grep '^part '
  ```

  Rolled earlier, a partition whose copies are mixed (a new replica, the old
  master) is HELD ("the master ... is not a modern, observed copy"), and when
  the master's own roll brings it back empty (tmpfs) the replica's promotion
  is ABORTED ("authoritative history is absent"): the partition has NO master
  and writes to it fail (CI 38072338837). Stop the roll there. Recovery:
  name the replica that holds the data — #history-held-masterless (that
  recovery is NOT yet exercised by a test for this mixed-version state).

### Rolling the operator back past the history record

The node map now carries `transition=<id>` lines (rc67 and rc68 read them;
for a rollback to those see [Rolling a release back](#rollback)). An older
operator's strict startup validation rejects them (it halts with "node line does not parse").
Do NOT delete the node map to roll back. Roll back only when no history
intent is pending (`intent` lines absent from `<cluster>-history`), with this
operator stopped: remove ONLY the `transition=` lines from the `nodeMap` data of
`<cluster>-node-map`, then deploy the older operator. Going forward again
needs the migration approval (#history-record).

## A partition held by its history {#history-held}

`part N known ... <hold>` in the record (and CRITICAL "is HELD" on a
promotion): the retained record is kept, and promotions, new intents and
rebuilds of that partition are refused until the hold is resolved.

- **bulk part-way** (flush_all / truncate seen before its receipt): it lifts by
  itself when flared's receipt arrives (`rocksdb_bulk_chain`). If it does not
  (the bulk crashed part-way), the holder's copy is not provably the recorded
  one: decide from the data, not from the record.
- **intent held** (the promotion target restarted / was replaced, is unhealthy,
  or is not master in the committed map): the target's new history was never
  adopted. Inspect the target's copy; the resolution is an operator decision
  (remove the hold only after the partition's data is understood).

### The recorded master moved to a new epoch in place {#history-holder-reseated}

Symptom: the master IS the record's holder (`part N known <gen> <masterId>
<epoch> <holder> ...`), but its `rocksdb_source_epoch` is newer than the
recorded epoch, and every replica of the partition is logged
`REBUILD HELD (history): ... holds another history than the record` — the
replicas stay proxies, so **the master accepts writes with no replica**.
Seen in CI 38081479454: a stale node map made the master leave its role and
be re-seated (a new epoch, same copy) right after the first-build record was
taken. The operator does not re-adopt this by itself (a new epoch on the
holder is only an observation unless it is a proven bulk).

Recovery — only after checking that the master holds the partition's data
(items, a sample of keys) and no other copy holds more:

1. Save the record: `kubectl -n <ns> get configmap <cluster>-history -o yaml > history-<date>.yaml`.
2. Delete the record: `kubectl -n <ns> delete configmap <cluster>-history`
   (EVERY partition of the cluster becomes Unknown/absent; their promotions
   and rebuilds stay held until each is re-adopted from its own master).
3. Give the migration approval (#history-record). The record is re-adopted
   from the current master once every copy was observed, and the replicas'
   rebuilds are assigned. Exercised: history-tracking (3a) brings the master
   to another history than the record (flush_all while the record cannot be
   written) and logs this section's symptom before the recovery (CI
   38099482037: 10 `REBUILD HELD (history)` lines), then deletes the record
   and gives the approval; the record is re-adopted, and the next test
   requires the replica rebuilt onto it within 240 s (passed). NOT exercised:
   the same recovery after a re-seat with a new epoch (how this section's
   state arose in CI 38081479454) — no deterministic reproduction; the
   operator path from the symptom on is the same. Step 1 (saving the record)
   is not exercised.

Do not delete the record while a promotion intent is pending (`intent` lines)
or while the master's copy is in doubt — stop and keep the evidence.

## A partition with no master and no history record {#history-held-masterless}

Seen as: `CRITICAL: partition N has NO master and its history is HELD: <reason>`
(repeated every 15 s while it stands), after a node map was restored without a
history record. A typical cause is a FlareCluster recreated (a new uid, the old
record removed as foreign) with the map restored: every pod re-registers, so the
restored map's master becomes a replica marked `lastMasterOf=N`.

With the migration approval (#history-record) the operator recovers BY ITSELF
only when the history is unambiguous:

- every copy of the partition was read completely,
- every copy is a healthy RocksDB copy holding the SAME history (master id and
  epoch: `rocksdb_master_id`, `rocksdb_source_epoch` in `stats`),
- exactly one copy is marked as the partition's last master.

It then records the history from that copy and promotes as usual.

A partition of a first build that was never recorded has its own rule:
[First-build exception](#first-build-exception).

Anything else is HELD on purpose: choosing between histories decides which data survives, and
the operator never guesses. The CRITICAL line names the reason and every copy
with its history:

| Reason (in the line) | What to do |
|---|---|
| `not every copy of the partition was observed completely` | A copy cannot be read (its pod is down, or the operator lacks access, e.g. RBAC). Restore access; the hold lifts by itself once every copy is read. |
| `no master to take the history from (... one history on every copy and exactly one last master)` | The copies hold DIFFERENT histories, or the map marks no / several last masters. A person decides — below. |
| `no master, and not every copy is a healthy modern copy` | A copy is quarantined, partial or an older flared. Fix or replace that copy first. |
| `no master, and the last master <key> is not an observed copy` | The map's last master is not among the partition's copies now. A person decides — below. |

**Choosing the copy to keep** (only for a held partition with no master):

1. From the CRITICAL line and each pod's `stats`, decide which copy holds the
   data the partition must keep (its history, `curr_items`, the time it last
   served as master). The other copies will be rebuilt from it — their data
   that is not in the chosen copy is lost.
2. Keep the migration approval in place, and name the copy for THIS cluster:

   ```
   uid=$(kubectl -n <ns> get flarecluster <cluster> -o jsonpath='{.metadata.uid}')
   kubectl -n <ns> annotate flarecluster <cluster> --overwrite \
     flare.gree.net/history-adopt-holder=$uid/<partition>/<pod name or node key>
   ```

3. The operator adopts the chosen copy's history (`AUTHORITATIVE HISTORY: pN:
   adopted from <copy>, CHOSEN by a person`), removes the annotation (a choice
   is used once), and promotes it; the other copies rejoin and are rebuilt
   from it.

A choice is evaluated ONCE and then removed, whatever the outcome — so a
choice can never wait and apply later to a copy that has changed since:

- REFUSED (CRITICAL `the history-adopt-holder choice ... was REFUSED: <reason>`;
  the hold stays) when any copy is unreadable, the name matches no copy of the
  partition (a typo, a wrong port), the chosen copy is unhealthy, or it is
  EMPTY while another copy holds data. Fix the cause, check the copies again,
  and annotate again.
- REMOVED without effect when the partition is not held without a master (it
  has a master or a record), or the migration approval is missing (a
  separate CRITICAL says so).
- If the removal itself fails, the choice is NOT applied again and the removal
  is retried (CRITICAL `could not remove the history-adopt-holder choice`).

### First-build exception {#first-build-exception}

A partition of a record created by a first build (`origin first-build` in `<cluster>-history`) that
has no record line and no intent yet — for example the first master's flared
restarted before its history was recorded and came back as a replica — has
nothing to choose between when every copy is empty. The operator seats its
master as a first build's and records the history from it, only when every
copy of the partition (the copies in the node map) reads EMPTY both in this
pass's evidence and again at the commit, with the same pod UID, boot id and
copy id. Log: `promotion of <key>: partition N of this first build has no
recorded history and every copy reads empty … — seated as a first build's
master`. If a copy is not empty at the commit, or its pod / boot / copy
changed, the exception is refused and nothing from that pass is committed:
`CRITICAL: PROMOTION ABORTED for <key>: the first build exception for
partition N is REJECTED …` (the line lists each copy's pass and commit
reading). The next pass decides again; a refusal that repeats means a copy
holds data or keeps restarting — read the listed copies before anything else.
A copy that is not in the node map is not part of this check.

## Writes dropped to a destination outside this cluster {#foreign-drops}

Seen as: `CRITICAL: writes were dropped to destination(s) outside this cluster`.
A master counts every write it acknowledged but could not deliver to a
downstream copy (`proxy_write_dropped[<host:port>]` in its `stats`). When that
destination is not a node of this cluster — cross-cluster replication to
another cluster — this operator cannot repair it, and the destination cluster's
operator never reads this master's counter.

- The destination cluster's copy lacks those writes until it is rebuilt.
- Decide from the destination's data: rebuild the affected destination from
  this cluster (the cross-cluster seeding procedure), or accept the gap.
- The entry stays in this cluster's repair ledger
  (`status.replicaRepairs`) as unresolved; it is evidence, not a request this
  operator will act on.

Before an ingest or a cutover that relies on the follow (see
docs/review-cross-cluster-2026-10-11.md):

- Any increase of the source masters' `proxy_write_dropped[<destination>]`
  after the seed means the destination lacks acknowledged writes: **do not
  cut over.** A destination that restarted empty is NOT detected by any
  counter — check its item count against the source.
- Since 4024a6c a destination's non-success answer is counted too, per op
  (`cluster_replication[forward_failed_<op>_<result>]`); `set NOT_STORED` and
  `delete NOT_FOUND` are idempotent answers and are NOT counted
  (`forward_noop_*`); `touch NOT_FOUND` (`forward_missing_*`) means the
  destination lacks a key the source holds — a divergence signal. A forward
  with no answer is retried for up to 120 s before it is counted
  (`forward_dropped_retries`; later ones `forward_dropped_down` until the
  destination answers again).
- The seed's state is `cluster_replication_seed` on each source master:
  anything but `completed_snapshot_push` / `completed_dump` means the
  destination does NOT hold the data that existed before the enable
  (`failed_connect`: never started; `failed_transfer`: partly copied).
  A seed key the destination answers `NOT_STORED` (its version check: it
  holds that key at the same or a newer version — a write forwarded during
  the seed, or a destination that already had the copy) is a no-op,
  counted as `cluster_replication[seed_noop_not_stored]`, like a forward's
  `forward_noop_set_not_stored`; a write the destination could not make
  answers `SERVER_ERROR` and fails the seed. A seed with writes flowing
  therefore completes. It still sends no deletions: a key the destination
  holds and the source does not stays — verification V finds it.
- Verify the destination's contents against the source with writes stopped
  before a cutover — counts and drop counters say how many, never which
  keys (procedure V in docs/review-cross-cluster-2026-10-11.md §7.5).
- The only repair is a full re-seed: wipe the destination partition, then
  `spec.clusterReplication.enabled` false → true (snapshot-push refuses a
  destination holding more than 4096 items; the merge dump never deletes
  and aborts on a populated destination — §7.4). Wiping is destructive,
  needs an explicit approval, and is NOT exercised end to end.

## Known limits (do not be surprised by)

- Selective network partition (pod alive, TCP to operator blocked): since
  spec 12 the node is marked down after 3 failed probes, a master only when
  a reachable promotable successor exists, and nothing happens while no node
  is reachable ([node-unreachable](#node-unreachable)). The probe needs a
  `version` answer within 1 s, so a wedged flared that still accepts
  connections fails it too. A demoted master that is cut off keeps its old map and can
  take client writes until it is restarted. When the operator reaches only
  some nodes because of its OWN partial network fault, healthy masters can be
  failed over (the guard covers only "no node reachable").
- A client write sent with `noreply` is forwarded to the other copies as
  `noreply` too (fire-and-forget). If the forwarding connection is reset,
  such writes can be lost **without** being counted in
  `proxy_write_dropped` (FlareProxyWriteDropped stays quiet). Writes that
  wait for their reply (`STORED` / `DELETED`) are not affected this way.
- Multi-partition restore requires manual partition-affinity verification
  (BACKUP_RESTORE.md Case C) until partition pinning is implemented.
- Config changes: hot-reloadable options land within ~2min (kubelet
  propagation + verified re-SIGHUP); WAL-retention/cache options need a pod
  restart — the operator logs which is which.

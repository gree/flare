/-
  Migration/Provision.lean — render the TARGET cluster's resources.

  The target lives in the SAME namespace as the source, on purpose: the
  client-facing external Service cannot select pods across namespaces, so
  same-namespace blue/green makes cutover an atomic selector flip that keeps
  the load balancer (and its IP) as-is.

  What gets created (all labelled `flare.gree.net/migration: <mig name>` so
  abort can delete them wholesale):
    * FlareCluster CR  <target>            (rocksdb spec copied from source)
    * ConfigMap        <target>-config     (extra.conf; must exist before pods)
    * headless Service <target>-nodes      (publishNotReadyAddresses)
    * StatefulSet      <target>-nodes      (image/SA inherited from the live source)
    * Deployment       <target>-operator   (this operator's own image,
                                            --cluster-name <target>)
    * Service          <target>-operator   (index port for the target's flared)

  The YAML mirrors the helm chart's production shape (sync-gated readiness
  with the limbo clause, preStop drain, pid cleanup, MALLOC_ARENA_MAX,
  native metrics port); values the controller cannot know are read from the
  LIVE source objects (flared image from the source StatefulSet, operator
  image + serviceAccount from the controller's own pod).
-/

import FlareOperator.K8s.FlareCluster
import FlareOperator.K8s.Bridge

namespace FlareOperator.Migration.Provision

open FlareOperator.K8s

/-- One `spec.rocksdb` YAML line for a set field. `noinline` for the same
    reason as `RocksdbConfigSpec.natValue`: inlined, each `Option.map`
    copies the rest of the list into both branches of its match. -/
@[noinline] private def natLine (k : String) (v : Option Nat) : Option String :=
  v.map (s!"    {k}: {·}")

@[noinline] private def boolLine (k : String) (v : Option Bool) : Option String :=
  v.map fun b => s!"    {k}: {if b then "true" else "false"}"

/-- Render `spec.rocksdb` fields as CR YAML lines (2-space indented under
    `rocksdb:`). Empty string when nothing is set. -/
def rocksdbSpecYaml (r : RocksdbConfigSpec) : String :=
  let fields : List (Option String) := [
    natLine "blockCacheSizeMb" r.blockCacheSizeMb,
    natLine "writeBufferSizeMb" r.writeBufferSizeMb,
    natLine "maxWriteBufferNumber" r.maxWriteBufferNumber,
    natLine "walTtlSeconds" r.walTtlSeconds,
    natLine "walSizeLimitMb" r.walSizeLimitMb,
    boolLine "syncWrites" r.syncWrites,
    boolLine "blobGc" r.blobGc,
    natLine "blobCompactIntervalSeconds" r.blobCompactIntervalSeconds,
    natLine "blobCompactPercent" r.blobCompactPercent,
    natLine "blobCompactMinMb" r.blobCompactMinMb,
    natLine "blobCompactPauseMs" r.blobCompactPauseMs,
    natLine "blobCompactMinFreePercent" r.blobCompactMinFreePercent,
    natLine "resyncFailureThreshold" r.resyncFailureThreshold,
    natLine "walMaxBatchBytes" r.walMaxBatchBytes,
    natLine "walSyncBwlimit" r.walSyncBwlimit,
    natLine "walSyncInterval" r.walSyncInterval,
    natLine "snapshotBwlimit" r.snapshotBwlimit,
    boolLine "flushAllEnabled" r.flushAllEnabled,
    -- copy retention §9: unset, every staged rebuild of the target stops
    natLine "rebuildReserveBytes" r.rebuildReserveBytes
  ]
  let lines := fields.filterMap id
  if lines.isEmpty then "" else "\n  rocksdb:\n" ++ String.intercalate "\n" lines

structure TargetPlan where
  migName : String
  ns : String
  /-- The helm release that owns the SOURCE operator (from its own pod's
      app.kubernetes.io/instance label), or none when not helm-managed
      (E2E). When set, every target resource that the release's chart will
      eventually template (CR, config CM, headless Service, StatefulSet) is
      born with helm adoption metadata, so the post-migration values switch
      adopts them cleanly instead of failing on "invalid ownership
      metadata" — this used to be a hand-run annotate loop. -/
  helmRelease : Option String := none
  targetName : String
  partitions : Nat
  replicas : Nat
  persistenceSize : String
  drainSeconds : Nat
  flaredImage : String        -- read from the live source StatefulSet
  operatorImage : String      -- read from the controller's own pod
  serviceAccount : String     -- read from the controller's own pod
  rocksdb : RocksdbConfigSpec -- copied from the source CR
  /-- The source CR's `clusterReplication.snapshotPush`. `false` (the
      per-key-only migration, user decision 2026-10-13 item 1) is given to
      the TARGET as well — replication off there, `snapshotPush: false` — so
      the target refuses any snapshot push from the moment it starts
      (flared `cluster-replication-snapshot-push = false`), not only the
      seed this migration starts. -/
  snapshotPush : Bool := true
  flarePort : Nat := 12121
  operatorPort : Nat := 12120

def commonLabels (p : TargetPlan) : String :=
  s!"flare.gree.net/migration: {p.migName}"

/-- Extra metadata lines (labels continued + annotations block) for resources
    the helm chart will adopt after the values switch. Callers splice
    `adoptionLabels` right after `commonLabels` (same indent) and
    `adoptionAnnotations` as a sibling of `labels:`. Empty when the source
    operator is not helm-managed. -/
def adoptionLabels (p : TargetPlan) : String :=
  match p.helmRelease with
  | some _ => "\n    app.kubernetes.io/managed-by: Helm"
  | none => ""

def adoptionAnnotations (p : TargetPlan) : String :=
  match p.helmRelease with
  | some rel => s!"
  annotations:
    meta.helm.sh/release-name: {rel}
    meta.helm.sh/release-namespace: {p.ns}"
  | none => ""

/-- The target's own replication block: present only for a per-key-only
    migration (see `TargetPlan.snapshotPush`). -/
def targetRepl (p : TargetPlan) : Option ClusterReplicationSpec :=
  if p.snapshotPush then none else some { enabled := false, snapshotPush := false }

def targetReplYaml (p : TargetPlan) : String :=
  match targetRepl p with
  | none => ""
  | some _ => "\n  clusterReplication:\n    enabled: false\n    snapshotPush: false"

def flareClusterYaml (p : TargetPlan) : String :=
  s!"apiVersion: flare.gree.net/v1alpha1
kind: FlareCluster
metadata:
  name: {p.targetName}
  namespace: {p.ns}
  labels:
    {commonLabels p}{adoptionLabels p}{adoptionAnnotations p}
spec:
  partitions: {p.partitions}
  replicas: {p.replicas}{rocksdbSpecYaml p.rocksdb}{targetReplYaml p}"

/-- extra.conf seed: flared refuses to start without the file. Content is
    what the target operator would render anyway (rocksdb passthrough + the
    explicit replication-off line), so the first SIGHUP is a no-op. -/
def configMapYaml (p : TargetPlan) : String :=
  -- the same text the target operator renders for its CR (replication off,
  -- the switch carried when false), so its first reconcile changes nothing
  let content := FlareOperator.K8s.Bridge.renderFlaredExtraConf p.rocksdb none p.snapshotPush
  let indented := String.intercalate "\n    " (content.splitOn "\n")
  s!"apiVersion: v1
kind: ConfigMap
metadata:
  name: {p.targetName}-config
  namespace: {p.ns}
  labels:
    {commonLabels p}{adoptionLabels p}{adoptionAnnotations p}
data:
  extra.conf: |
    {indented}"

def operatorYaml (p : TargetPlan) : String :=
  let name := s!"{p.targetName}-operator"
  s!"apiVersion: apps/v1
kind: Deployment
metadata:
  name: {name}
  namespace: {p.ns}
  labels:
    app: {name}
    {commonLabels p}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: {name}
  template:
    metadata:
      labels:
        app: {name}
    spec:
      serviceAccountName: {p.serviceAccount}
      containers:
        - name: flare-operator
          image: {p.operatorImage}
          imagePullPolicy: IfNotPresent
          args:
            - \"--namespace\"
            - \"{p.ns}\"
            - \"--cluster-name\"
            - \"{p.targetName}\"
          env:
            # Self-retire marker: once a helm-managed successor operator for
            # the same cluster is Ready, this operator deletes its own
            # Deployment+Service so the lease hands over IMMEDIATELY —
            # holding it left the successor pair leaderless (no index
            # Service endpoint) and crashlooped the re-pointed StatefulSet.
            - name: FLARE_MIGRATION_PROVISIONED
              value: \"{p.migName}\"
          ports:
            - containerPort: {p.operatorPort}
              name: flare-index
              protocol: TCP
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: \"1\"
              memory: 512Mi
---
apiVersion: v1
kind: Service
metadata:
  name: {name}
  namespace: {p.ns}
  labels:
    {commonLabels p}
spec:
  selector:
    app: {name}
  ports:
    - port: {p.operatorPort}
      targetPort: flare-index
      protocol: TCP
  type: ClusterIP"

def statefulSetYaml (p : TargetPlan) : String :=
  let cluster := p.targetName
  let numPods := p.partitions * p.replicas
  let operatorSvc := s!"{p.targetName}-operator.{p.ns}.svc.cluster.local"
  let graceSeconds := p.drainSeconds + 75  -- the chart's grace: preStop + flared's 65 s stop budget + 10 s
  s!"apiVersion: v1
kind: Service
metadata:
  name: {cluster}-nodes
  namespace: {p.ns}
  labels:
    app: flare
    cluster: {cluster}
    {commonLabels p}{adoptionLabels p}{adoptionAnnotations p}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector:
    app: flare
    cluster: {cluster}
  ports:
    - port: {p.flarePort}
      targetPort: flare
      name: flare
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: {cluster}-nodes
  namespace: {p.ns}
  labels:
    {commonLabels p}{adoptionLabels p}{adoptionAnnotations p}
spec:
  serviceName: {cluster}-nodes
  updateStrategy:
    type: OnDelete
  replicas: {numPods}
  selector:
    matchLabels:
      app: flare
      cluster: {cluster}
  template:
    metadata:
      labels:
        app: flare
        cluster: {cluster}
    spec:
      terminationGracePeriodSeconds: {graceSeconds}
      containers:
        - name: flared
          image: {p.flaredImage}
          imagePullPolicy: IfNotPresent
          env:
            - name: MALLOC_ARENA_MAX
              value: \"2\"
            - name: FLARE_POD_UID
              valueFrom:
                fieldRef:
                  fieldPath: metadata.uid
            - name: POD_UID
              valueFrom:
                fieldRef:
                  fieldPath: metadata.uid
          command: [\"sh\", \"-c\", \"if [ -f /data/flare/RESTORE ]; then SRC=$(cat /data/flare/RESTORE) && rm -rf /data/flare/flare.rocksdb && cp -a $SRC /data/flare/flare.rocksdb && touch /data/flare/flare.rocksdb/RESTORED && rm -f /data/flare/RESTORE; fi; mkdir -p /data/flare; rm -f /data/flare/flared.pid; exec flared --config=/etc/flared/extra.conf --data-dir /data/flare --server-port {p.flarePort} --index-server-name {operatorSvc} --index-server-port {p.operatorPort} --storage-type=rocksdb --metrics-server-port 9150 --stderr\"]
          lifecycle:
            preStop:
              exec:
                command: [\"sh\", \"-c\", \"sleep {p.drainSeconds}\"]
          ports:
            - containerPort: {p.flarePort}
              name: flare
            - containerPort: 9150
              name: metrics
          volumeMounts:
            - name: flared-config
              mountPath: /etc/flared
            - name: data
              mountPath: /data
          # the port answers, or flared has not started serving yet (it opens its
          # listening sockets after its storage: the marker, fresh while it
          # beats, says 'alive, still starting'; same rule as the chart)
          livenessProbe:
            exec:
              command:
                - /bin/bash
                - -c
                - 'read -r t < /tmp/flared-waiting-first-index 2>/dev/null && [ $(( EPOCHSECONDS - t )) -lt 60 ] || exec 3<>/dev/tcp/127.0.0.1/{p.flarePort}'
            initialDelaySeconds: 10
            periodSeconds: 5
            failureThreshold: 6
          readinessProbe:
            exec:
              command:
                - /bin/bash
                - -c
                - |
                  exec 3<>/dev/tcp/127.0.0.1/{p.flarePort} || exit 1
                  printf 'stats nodes\\r\\nquit\\r\\n' >&3
                  out=$(tr -d '\\r' <&3)
                  me=\"$(hostname -f):{p.flarePort}\"
                  case \"$out\" in *\"STAT $me:state active\"*) exit 0;; esac
                  mypart=$(printf '%s\\n' \"$out\" | sed -n \"s/^STAT $me:partition //p\")
                  [ -n \"$mypart\" ] || exit 1
                  [ \"$mypart\" != \"-1\" ] || exit 1
                  for key in $(printf '%s\\n' \"$out\" | sed -n \"s/^STAT \\(.*\\):partition $mypart$/\\1/p\"); do
                    printf '%s\\n' \"$out\" | grep -q \"^STAT $key:role master$\" || continue
                    printf '%s\\n' \"$out\" | grep -q \"^STAT $key:state active$\" && exit 1
                  done
                  exit 0
            initialDelaySeconds: 5
            periodSeconds: 5
            timeoutSeconds: 4
            failureThreshold: 3
      volumes:
        - name: flared-config
          configMap:
            name: {cluster}-config
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: [\"ReadWriteOnce\"]
        resources:
          requests:
            storage: {p.persistenceSize}"

/-- What a target plan takes from the source CR: its rocksdb tuning and its
    `clusterReplication.snapshotPush`. A source CR that cannot be read (a
    transient API error, a Forbidden) is UNKNOWN, not a default: the
    default (`{}`, pushes accepted) would provision a target that accepts a
    snapshot push from its first start although the source opted out
    (review 2026-10-13 finding 1). The caller stops the provision (nothing
    applied) and retries. -/
def sourceSettings (r : Except String FlareClusterView) : Except String (RocksdbConfigSpec × Bool) :=
  match r with
  | .ok crd => .ok (crd.spec.rocksdb, crd.spec.clusterReplication.snapshotPush)
  | .error e => .error s!"cannot read the source FlareCluster (its snapshotPush switch is unknown): {e}; nothing of the target applied, retried"

/-- Every target manifest, in apply order (config before pods). -/
def allManifests (p : TargetPlan) : List String :=
  [flareClusterYaml p, configMapYaml p, operatorYaml p, statefulSetYaml p]

end FlareOperator.Migration.Provision

/-
  E2E/Setup.lean - Common setup/teardown for E2E tests

  Provides cluster deployment, cleanup, and stability waiting helpers.
  Generates YAML for operator deployments, StatefulSets, and FlareCluster CRDs.
-/

import FlareOperator.E2E.Helpers
import Lean.Data.Json

namespace FlareOperator.E2E.Setup

open FlareOperator.E2E.Helpers
open FlareOperator.Kubectl

/-- Configuration for a Flare cluster deployment.

    `storageBackend` selects which flared image and `--storage-type` flag
    to use. The default "tch" uses the existing `flare-node:test` image
    (Tokyo Cabinet, no RocksDB code compiled in). Setting it to "rocksdb"
    switches to `flare-node-rocksdb:test` which is built by
    `Dockerfile.flare-node-rocksdb` and has the RocksDB backend + WAL
    replication path compiled in. Only the rocksdb backend exposes the
    `rocksdb_*` stats that the G1/G2/G5/G10-stats tests assert on. -/
structure ClusterConfig where
  name : String
  «namespace» : String := "flare-system"
  partitions : Nat := 2
  replicas : Nat := 2
  /-- Operator Deployment replicas: more than one leaves standbys that take
      the lease when the leader's lapses (the lease suites). -/
  operatorReplicas : Nat := 1
  operatorName : String := "flare-operator"
  debugPod : String := "debug-e2e"
  flarePort : Nat := 12121
  operatorPort : Nat := 12120
  /-- Storage backend: "tch" (default, Tokyo Cabinet) or "rocksdb". -/
  storageBackend : String := "tch"
  /-- Extra environment for the per-suite operator, as (name, value). Used
      by suites that need a test seam the production default leaves off. -/
  operatorEnv : List (String × String) := []
  /-- Extra environment for every flared container (test seams such as
      FLARE_TEST_DISABLE_SNAPSHOT_BOOTSTRAP), as (name, value). -/
  flaredEnv : List (String × String) := []
  /-- Extra flared command-line options (e.g. "--reconstruction-bwlimit 128"
      to make a dump last long enough to interrupt). -/
  flaredArgs : String := ""
  /-- Persist flared data on a PVC (volumeClaimTemplates) instead of the
      pod-local tmpdir. With a PVC the data directory survives pod
      recreation, so a partition can recover its data even when the master
      AND all its slaves die at once — the case replica promotion alone can
      never cover. Mirrors the production example
      helm/flare-operator/examples/flare-cluster-persistent.yaml. -/
  usePvc : Bool := false
  /-- Keep flared data on tmpfs: a memory-backed emptyDir (medium: Memory)
      mounted where the PVC would be. Mirrors a production tmpfs cluster:
      the data counts against the pod's memory, survives a container
      restart inside the pod, and is gone when the pod is deleted.
      Mutually exclusive with usePvc. -/
  useTmpfs : Bool := false
  tmpfsSize : String := "2Gi"
  /-- flared container memory limit / request. The default fits the small
      E2E datasets; the scale evaluation raises it (RocksDB's block cache
      plus a 64 MB write buffer OOM-killed a 512Mi master under a 2M-key
      load). -/
  flaredMemoryLimit : String := "512Mi"
  /-- flared container CPU limit. 500m on CI; evaluations raise it to tell
      CPU throttling apart from protocol limits. -/
  flaredCpuLimit : String := "500m"
  flaredMemoryRequest : String := "256Mi"
  /-- PVC size request (only used when usePvc). Kind's default storage
      class (local-path) ignores the size, so keep it small. -/
  pvcSize : String := "1Gi"
  /-- StorageClass of the PVCs (only used when usePvc); none = the cluster's
      default (local-path on kind: node-local, it cannot follow a pod to
      another node). The PVC cordon move runs on the network storage class
      the node-ops-cordon-pvc leg installs (`flare-nfs`). -/
  storageClass : Option String := none
  /-- Extra flared.conf lines baked into the INITIAL {name}-config ConfigMap,
      so pods BOOT with them applied by load(). Required for DB-reopen-only
      options (e.g. rocksdb-wal-ttl-seconds) that reload() deliberately
      refuses to hot-apply — patching the CRD after deploy can never apply
      those, and restarting the whole StatefulSet mid-suite churns every
      node through re-registration. -/
  extraFlaredConf : String := ""
  /-- Continuous WAL replication (identity forwarding + follow), the chart's
      default from this release: a RocksDB suite's pods boot with both on
      unless it sets this false (a suite that starts like an older release,
      or measures the rebuild path). Ignored for tch, and when the suite's
      own `extraFlaredConf` already sets `repl-follow-enabled`. -/
  walFollow : Bool := true
  /-- Put `spec.rocksdb.readUnavailableError: true` in the FlareCluster (the
      production read policy, R2): the operator renders it into extra.conf
      and keeps it there; a line in `extraFlaredConf` would be overwritten
      by the operator's own extra.conf. Part of the CR, so a CR recreated
      mid-suite keeps it. -/
  readUnavailableError : Bool := false
  /-- Copy retention (§9): `rocksdb-rebuild-reserve-bytes` for the suite's
      flared. Unset stops every staged rebuild, so suites set it: baked into
      the initial extra.conf (pods boot with it) and, when the CR carries a
      rocksdb block (the operator then owns extra.conf), into the CR too.
      `none` = leave it unset (the reserve_unset test). -/
  rebuildReserveBytes : Option Nat := some e2eRebuildReserveBytes
  /-- Also put the reserve in the FlareCluster CR (the operator then owns
      extra.conf, so suite lines in `extraFlaredConf` would be dropped at
      its first rewrite). Needed where the CR is the source of truth for a
      cluster the OPERATOR provisions (a blue/green migration target copies
      the source CR's spec.rocksdb). -/
  reserveInCr : Bool := false
  /-- More `spec.rocksdb` lines in the CR (YAML, each indented 4 spaces, one
      per line): the startup-only options a suite would otherwise put in
      `extraFlaredConf`, which the operator drops at its first rewrite once the
      CR owns extra.conf. Implies the rocksdb block (like `reserveInCr`). -/
  crRocksdbExtra : String := ""
  /-- A `spec.externalFollower` block in the CR (YAML, each line indented 4
      spaces, e.g. `    peers: [10.0.0.5]`): the operator writes the
      external-follower-* lines into extra.conf. Empty = no block. -/
  crExternalFollower : String := ""
  /-- preStop drain window (seconds). >0 adds a `sleep {drainSeconds}` preStop
      hook so flared stays alive+Ready while Terminating — the window the
      operator's graceful drain (demote leaving master to a live proxy, promote
      a replacement) needs to be observable. 0 = no hook (fast pod deletes, the
      default for most suites). Mirrors the chart's cluster.drainSeconds. -/
  drainSeconds : Nat := 0
  /-- the chart's cluster.servingOffWaitSeconds: the least time after the
      stop began before the preStop's quiet reading may end the wait (the
      serving label comes off, the client LoadBalancer follows). 0 = none. -/
  servingOffWaitSeconds : Nat := 0
  /-- terminationGracePeriodSeconds of the flared StatefulSet; 0 = the suite
      default (5, or the drain window + 75). A suite that must tell a prompt
      exit from a SIGKILL at the grace period sets it long. -/
  terminationGraceSeconds : Nat := 0
  /-- Deploy the operator WITHOUT its FlareCluster and StatefulSet (they come
      later through `deployDeferredCluster`): the operator-before-cluster
      install the SAF-09 waiting state exists for. -/
  deferClusterCr : Bool := false
  /-- Run a RELEASED flared / operator image instead of the locally built
      `:test` one (pulled, IfNotPresent). The upgrade suite starts on the
      deployed release and rolls to the build under test. -/
  flaredImageOverride : Option String := none
  /-- The flared image as a DIGEST reference (`repo@sha256:...`), set by `armCount` (never by a
      suite): the durable-count gate accepts only a digest it holds in its table. Empty = the
      locally loaded `:test` tag. -/
  flaredImageRef : String := ""
  /-- Arm the masters' durable live-key counter, the way an operator does: `deployCluster`
      resolves the loaded flared image's digest, runs the StatefulSet from it and puts
      `spec.countGate` (digest table, rollback image, accepted inventory) into the CR; the
      operator then arms every pod and the rolling restarts each once to build its counter.
      `waitDurableCountReady` is how a suite waits for that. -/
  countArmed : Bool := false
  /-- `spec.countGate` lines of the CR (each indented 2 spaces under `spec:`), set by `armCount`. -/
  crCountGate : String := ""
  operatorImageOverride : Option String := none
  /-- A shared, real cluster (the reserve measurement, decision 2026-10-08):
      bind the operator's ServiceAccount with a namespaced RoleBinding to this
      EXISTING ClusterRole instead of a ClusterRoleBinding to `flare-operator`;
      nothing cluster-scoped is created, checked for or deleted. -/
  roleBindingTo : Option String := none
  /-- Pin every pod of the suite (operator, flared, debug) to this node
      (`kubernetes.io/hostname`). -/
  nodeHost : Option String := none
  /-- When no existing node is named: keep every pod off these nodes (e.g.
      the nodes holding another cluster's data pods) and inside this node
      pool (`label=value`); the flared pods are co-located (required pod
      affinity), so at most ONE added node can satisfy them. -/
  avoidNodes : List String := []
  nodePool : Option String := none
  /-- A ResourceQuota `hard:` block (YAML lines, 4-space indent) for the
      namespace, plus a LimitRange so pods without explicit resources get
      requests = limits from `limitDefaults` (cpu, memory). -/
  quotaHard : Option String := none
  limitDefaults : String × String := ("500m", "256Mi")
  flaredCpuRequest : String := "100m"
  debugImage : String := "busybox:1.36"
  /-- Multi-node kind (.github/kind/multinode.yaml): the operator and the
      debug pod run on the control-plane (so a worker drain / stop never
      takes the harness or the operator with it unless a test says so);
      flared pods run only on the workers labelled `flare-e2e/data=true`, one
      per worker (required pod anti-affinity on the cluster label), so master
      and replica are on different workers and a spare worker stays free to
      relocate to. (Ported from the node-operations harness, source
      f3861b0e77e343079d52b9fa026345d9d211a459.) -/
  multiNode : Bool := false
  /-- Flared pods per data worker with `multiNode`. 1 (the default): one per
      worker (required pod anti-affinity). More: a hard hostname spread
      (maxSkew 1) puts partitions x replicas / workers pods on each worker —
      the 3 workers x 2 pods layout of the node-aware placement suite. -/
  podsPerWorker : Nat := 1
  /-- With `multiNode`: the flared pods also require this value of the node label
      `topology.kubernetes.io/zone` (the cordon reservation's zone scenario). -/
  dataZone : Option String := none
  /-- A PodDisruptionBudget over the flared pods, as the chart renders it
      (`cluster.pdb.maxUnavailable`); `none` = no PDB (most suites). -/
  pdbMaxUnavailable : Option Nat := none
  /-- The node-guard admission webhook (A0 stage 6b, as the chart's
      nodeGuard): a TLS sidecar (socat) in the operator pod, a CA + serving
      certificate made with openssl on the runner, a Service and a
      ValidatingWebhookConfiguration for this namespace's flared pods DELETE
      and StatefulSet (scale) UPDATE. -/
  nodeGuard : Bool := false
  /-- The cordon move (as the chart's nodeReplacement, which needs nodeGuard):
      the clients' Service selects the serving label the operator manages.
      Off, the operator gets FLARE_NODE_REPLACEMENT=off as the chart renders
      it disabled. -/
  nodeReplacement : Bool := false
  nodeReplacementMinCopies : Nat := 3
  /-- nodeReplacement.unschedulableSwitchSeconds (keep → reseed after this) -/
  nodeReplacementSwitchSeconds : Nat := 60
  tlsSidecarImage : String := "alpine/socat:1.8.0.0"
  /-- The operator container's memory limit. The default is a ceiling the
      suites never reach (see `operatorDeploymentYaml`); a suite that measures
      the operator's memory sets the chart's own default instead. -/
  operatorMemoryLimit : String := "1Gi"
  deriving Repr

/-- Image tag used for the flared container in this cluster. -/
def ClusterConfig.flaredImage (cfg : ClusterConfig) : String :=
  if !cfg.flaredImageRef.isEmpty then cfg.flaredImageRef else
  match cfg.flaredImageOverride with
  | some i => i
  | none =>
    match cfg.storageBackend with
    | "rocksdb" => "flare-node-rocksdb:test"
    | _ => "flare-node:test"

/-- `Never` for the locally loaded `:test` images, `IfNotPresent` for a
    released image that kind must pull. -/
def pullPolicyFor (override : Option String) : String :=
  if override.isSome then "IfNotPresent" else "Never"

/-- Image and pull policy of an external standby pod (the wal-standby suites): the
    image named by `FLARE_E2E_STANDBY_IMAGE` when set (loaded into kind, e.g. the
    Ubuntu jammy build of `Dockerfile.flare-standby-jammy`), else the cluster's own
    flared image. Only the standby changes; the cluster keeps its image. -/
def standbyImage (cfg : ClusterConfig) : IO (String × String) := do
  match (← IO.getEnv "FLARE_E2E_STANDBY_IMAGE").map String.trim with
  | some i => if i != "" then return (i, "Never") else return (cfg.flaredImage, pullPolicyFor cfg.flaredImageOverride)
  | none => return (cfg.flaredImage, pullPolicyFor cfg.flaredImageOverride)

/-- Generate a unique namespace name using timestamp to avoid test conflicts.
    Format: {baseName}-{timestamp-ms}
    Example: "flare-test-1710412345678" -/
def uniqueNamespace (baseName : String := "flare-test") : IO String := do
  let timestamp ← IO.monoMsNow
  pure s!"{baseName}-{timestamp}"

/-- Create a ClusterConfig with a unique namespace to ensure test isolation.
    This prevents cleanup race conditions between parallel or sequential test runs. -/
def ClusterConfig.withUniqueNamespace (cfg : ClusterConfig) : IO ClusterConfig := do
  let uniqueNs ← uniqueNamespace cfg.name
  pure { cfg with «namespace» := uniqueNs }

-- ===========================================================================
-- YAML Generation
-- ===========================================================================

/-- Generate ServiceAccount for the operator in the test namespace. -/
def serviceAccountYaml (cfg : ClusterConfig) : String :=
  let ns := cfg.«namespace»
  s!"apiVersion: v1
kind: ServiceAccount
metadata:
  name: flare-operator
  namespace: {ns}"

/-- Generate ClusterRoleBinding for the operator ServiceAccount in test namespace.
    This binds the global flare-operator ClusterRole (installed from the helm chart)
    to the namespace-specific ServiceAccount. -/
def clusterRoleBindingYaml (cfg : ClusterConfig) : String :=
  let ns := cfg.«namespace»
  let bindingName := s!"flare-operator-{ns}"
  s!"apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: {bindingName}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: flare-operator
subjects:
  - kind: ServiceAccount
    name: flare-operator
    namespace: {ns}"

/-- `nodeSelector` pinning a pod spec to `cfg.nodeHost` (empty when unset). -/
def nodeSelectorBlock (cfg : ClusterConfig) (indent : Nat) : String :=
  match cfg.nodeHost with
  | none => ""
  | some h =>
    let pad := String.mk (List.replicate indent ' ')
    s!"\n{pad}nodeSelector:\n{pad}  kubernetes.io/hostname: \"{h}\""

/-- Multi-node placement: infrastructure pods (operator, debug) on the
    control-plane (tolerating its taint); flared pods on the data workers, one
    per worker. `flaredLabel` = the flared pods' cluster label, `none` for
    infrastructure pods. -/
def multiNodeBlock (indent : Nat) (flaredLabel : Option String) (perWorker : Nat := 1) (zone : Option String := none) : String :=
  let pad := String.mk (List.replicate indent ' ')
  let zoneSel := match zone with
    | some z => s!"\n{pad}  topology.kubernetes.io/zone: \"{z}\""
    | none => ""
  match flaredLabel with
  | none =>
    s!"\n{pad}nodeSelector:\n{pad}  node-role.kubernetes.io/control-plane: \"\"\n{pad}tolerations:\n{pad}  - key: node-role.kubernetes.io/control-plane\n{pad}    operator: Exists\n{pad}    effect: NoSchedule"
  | some sel =>
    if perWorker > 1 then
      s!"\n{pad}nodeSelector:\n{pad}  flare-e2e/data: \"true\"{zoneSel}\n{pad}topologySpreadConstraints:\n{pad}  - maxSkew: 1\n{pad}    topologyKey: kubernetes.io/hostname\n{pad}    whenUnsatisfiable: DoNotSchedule\n{pad}    labelSelector:\n{pad}      matchLabels:\n{pad}        cluster: {sel}"
    else
    s!"\n{pad}nodeSelector:\n{pad}  flare-e2e/data: \"true\"{zoneSel}\n{pad}affinity:\n{pad}  podAntiAffinity:\n{pad}    requiredDuringSchedulingIgnoredDuringExecution:\n{pad}      - labelSelector:\n{pad}          matchLabels:\n{pad}            cluster: {sel}\n{pad}        topologyKey: kubernetes.io/hostname"

/-- Required node affinity (pool In, hostname NotIn avoidNodes) and, for the
    flared pods, required co-location with each other. Empty when unset. -/
def placementBlock (cfg : ClusterConfig) (indent : Nat) (colocateLabel : Option String) : String :=
  if cfg.multiNode then multiNodeBlock indent colocateLabel cfg.podsPerWorker cfg.dataZone else
  if cfg.nodeHost.isSome || (cfg.avoidNodes.isEmpty && cfg.nodePool.isNone) then "" else
  let pad := String.mk (List.replicate indent ' ')
  let pool := match cfg.nodePool.map (·.splitOn "=") with
    | some [k, v] => s!"\n{pad}            - key: {k}\n{pad}              operator: In\n{pad}              values: [\"{v}\"]"
    | _ => ""
  let avoid := if cfg.avoidNodes.isEmpty then "" else
    s!"\n{pad}            - key: kubernetes.io/hostname\n{pad}              operator: NotIn\n{pad}              values: [{String.intercalate ", " (cfg.avoidNodes.map fun n => s!"\"{n}\"")}]"
  let coloc := match colocateLabel with
    | some sel => s!"\n{pad}  podAffinity:\n{pad}    requiredDuringSchedulingIgnoredDuringExecution:\n{pad}      - labelSelector:\n{pad}          matchLabels:\n{pad}            cluster: {sel}\n{pad}        topologyKey: kubernetes.io/hostname"
    | none => ""
  s!"\n{pad}affinity:\n{pad}  nodeAffinity:\n{pad}    requiredDuringSchedulingIgnoredDuringExecution:\n{pad}      nodeSelectorTerms:\n{pad}        - matchExpressions:{pool}{avoid}{coloc}"

/-- Namespaced RoleBinding to an existing ClusterRole (no cluster-scoped object). -/
def roleBindingYaml (cfg : ClusterConfig) (clusterRole : String) : String :=
  s!"apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: flare-operator
  namespace: {cfg.«namespace»}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: {clusterRole}
subjects:
  - kind: ServiceAccount
    name: flare-operator
    namespace: {cfg.«namespace»}"

def quotaYaml (cfg : ClusterConfig) (hard : String) : String :=
  s!"apiVersion: v1
kind: ResourceQuota
metadata:
  name: measure-caps
  namespace: {cfg.«namespace»}
spec:
  hard:
{hard}
---
apiVersion: v1
kind: LimitRange
metadata:
  name: measure-defaults
  namespace: {cfg.«namespace»}
spec:
  limits:
    - type: Container
      default:
        cpu: {cfg.limitDefaults.1}
        memory: {cfg.limitDefaults.2}
      defaultRequest:
        cpu: {cfg.limitDefaults.1}
        memory: {cfg.limitDefaults.2}"

/-- Generate operator Deployment + Service YAML.

    The memory LIMIT is a ceiling, not a reservation: 256Mi is enough for
    the Lean runtime on the amd64 CI runners but OOMKills it on arm64
    (Docker Desktop), where every suite then fails during setup with
    "cluster did not stabilize" and no visible cause — the operator pod is
    already gone by the time a test looks. 768Mi was still marginal: a
    restarted operator did not come back within a 240s recovery window,
    while the same binary under 1Gi did. There is no architecture condition
    here, so the higher ceiling applies on the amd64 runners too; a ceiling
    that is not reached costs nothing. -/
def operatorDeploymentYaml (cfg : ClusterConfig) : String :=
  let env := cfg.operatorEnv ++ (if cfg.nodeGuard then
      [("FLARE_NODE_GUARD", "on"), ("FLARE_WEBHOOK_PORT", "9444"), ("FLARE_OPERATOR_SERVICE_ACCOUNT", "flare-operator"),
       ("FLARE_RECEIPT_KEY_SECRET", s!"{cfg.operatorName}-receipt-key")]
    else []) ++ (if cfg.nodeReplacement then
      [("FLARE_NODE_REPLACEMENT_MIN_COPIES", toString cfg.nodeReplacementMinCopies),
       ("FLARE_NODE_REPLACEMENT_UNSCHEDULABLE_SWITCH_SECONDS", toString cfg.nodeReplacementSwitchSeconds)]
    else [("FLARE_NODE_REPLACEMENT", "off")])
  let envBlock :=
    if env.isEmpty then ""
    else "\n          env:" ++ String.join (env.map (fun (k, v) =>
      s!"\n            - name: {k}\n              value: \"{v}\""))
  let name := cfg.operatorName
  let ns := cfg.«namespace»
  let guardSidecar := if !cfg.nodeGuard then "" else
    s!"\n        - name: webhook-tls\n          image: {cfg.tlsSidecarImage}\n          imagePullPolicy: IfNotPresent\n          args: [\"OPENSSL-LISTEN:9443,reuseaddr,fork,cert=/tls/tls.crt,key=/tls/tls.key,verify=0\", \"TCP:127.0.0.1:9444\"]\n          ports:\n            - containerPort: 9443\n              name: webhook\n          volumeMounts:\n            - name: webhook-tls\n              mountPath: /tls\n              readOnly: true\n      volumes:\n        - name: webhook-tls\n          secret:\n            secretName: {name}-webhook-tls"
  s!"apiVersion: apps/v1
kind: Deployment
metadata:
  name: {name}
  namespace: {ns}
  labels:
    app: {name}
spec:
  replicas: {cfg.operatorReplicas}
  selector:
    matchLabels:
      app: {name}
  template:
    metadata:
      labels:
        app: {name}
    spec:
      serviceAccountName: flare-operator{nodeSelectorBlock cfg 6}{placementBlock cfg 6 none}
      containers:
        - name: flare-operator
          image: {cfg.operatorImageOverride.getD "flare-operator:test"}
          imagePullPolicy: {pullPolicyFor cfg.operatorImageOverride}
          args:
            - \"--namespace\"
            - \"{ns}\"
            - \"--cluster-name\"
            - \"{cfg.name}\"
          ports:
            - containerPort: {cfg.operatorPort}
              name: flare-index
              protocol: TCP{envBlock}
          readinessProbe:
            httpGet:
              path: /readyz
              port: 8080
            initialDelaySeconds: 3
            periodSeconds: 5
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              # ceiling, not a reservation - see operatorDeploymentYaml
              memory: {cfg.operatorMemoryLimit}{guardSidecar}
---
apiVersion: v1
kind: Service
metadata:
  name: {name}
  namespace: {ns}
spec:
  selector:
    app: {name}
  ports:
    - port: {cfg.operatorPort}
      targetPort: flare-index
      protocol: TCP
  type: ClusterIP"

/-- Generate StatefulSet + headless Service YAML. -/
def statefulSetYaml (cfg : ClusterConfig) : String :=
  let cluster := cfg.name
  let ns := cfg.«namespace»
  let numPods := cfg.partitions * cfg.replicas
  let operatorSvc := s!"{cfg.operatorName}.{ns}.svc.cluster.local"
  let image := cfg.flaredImage
  -- Without a PVC the pod-local dir may contain leftovers from a previous
  -- container in the same sandbox, so we wipe it: a fresh pod must start
  -- with an empty data directory (TCH stores a single `.hdb` file; RocksDB
  -- stores a directory). WITH a PVC the whole point is that data survives
  -- pod recreation, so we only mkdir and never wipe.
  let flaredEnvLines := String.join (cfg.flaredEnv.map fun (k, v) =>
    s!"\n            - name: {k}\n              value: \"{v}\"")
  let persistent := cfg.usePvc || cfg.useTmpfs
  let dataDir := if persistent then "/data/flare" else "/tmp/flare"
  -- RESTORE hook (PVC only): if the marker file exists it names a checkpoint
  -- directory (created by the flared `backup` op, a complete RocksDB dir);
  -- replace the live DB with it and consume the marker, then start flared.
  -- Restore procedure: write the marker on each pod's PVC, delete the pods.
  let prep := if persistent then
      s!"if [ -f {dataDir}/RESTORE ]; then flare-restore-hook {dataDir} || exit 1; fi; mkdir -p {dataDir}; rm -f {dataDir}/flared.pid"
    else
      s!"rm -rf {dataDir}/*.hdb {dataDir}/*.hdb.wal {dataDir}/rocksdb && mkdir -p {dataDir} && rm -f {dataDir}/flared.pid"
  let storageFlag := s!"--storage-type={cfg.storageBackend}"
  -- preStop drain window: keep flared alive+Ready while Terminating so the
  -- operator's graceful drain is observable. grace must exceed drainSeconds.
  -- + flared's own stop budget after SIGTERM (65 s: the forward hold 60 s +
  -- 5 s, see the chart) + 10 s
  let graceSeconds := if cfg.terminationGraceSeconds > 0 then cfg.terminationGraceSeconds
    else if cfg.drainSeconds > 0 then cfg.drainSeconds + 75 else 5
  -- the chart's hook (helm/flare-operator/templates/flare-cluster.yaml): wait
  -- until the node's own role is proxy and no in-cluster forward is in flight
  -- (NODE-OPS-LOSSLESS-PLAN L2), then until no new client connection has
  -- arrived for 3 s (the Service moved away); at most drainSeconds
  let preStopBlock := if cfg.drainSeconds > 0 then
      s!"
          lifecycle:
            preStop:
              exec:
                command:
                  - /bin/bash
                  - -c
                  - |
                    t0=$(date +%s); end=$(( t0 + {cfg.drainSeconds} ))
                    printf '%s' \"$FLARE_POD_UID\" > /tmp/flare-serving-off
                    if timeout 45 bash -c 'exec 4<>/dev/tcp/{operatorSvc}/{cfg.operatorPort} && printf \"serving off %s %s\\r\\n\" \"$(hostname)\" \"$FLARE_POD_UID\" >&4 && read -r r <&4 && case \"$r\" in OK*) exit 0;; *) exit 1;; esac' 2>/dev/null; then
                      echo \"flare preStop: serving label taken off by the operator; waiting for the client LoadBalancer\" > /proc/1/fd/1
                    else
                      echo \"flare preStop: the operator did not confirm that the serving label is off (readiness fails now and the drain goes on; the operator removes the label at its next pass)\" > /proc/1/fd/1
                    fi
                    : > /tmp/flare-stopping
                    while [ \"$(date +%s)\" -lt $(( t0 + {cfg.servingOffWaitSeconds} )) ] && [ \"$(date +%s)\" -lt \"$end\" ]; do sleep 0.2; done
                    rd() \{ \{ exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort} && printf 'stats\\r\\nquit\\r\\n' >&3 && timeout 5 tr -d '\\r' <&3; } 2>/dev/null; }
                    st() \{ printf '%s\\n' \"$1\" | sed -n \"s/^STAT $2 //p\"; }
                    out=$(rd); d0=$(st \"$out\" proxy_write_dropped); f0=$(st \"$out\" proxy_write_failed)
                    while [ \"$(date +%s)\" -lt \"$end\" ]; do
                      out=$(rd)
                      role=$(st \"$out\" own_role); inflight=$(st \"$out\" proxy_write_in_flight)
                      d=$(st \"$out\" proxy_write_dropped); f=$(st \"$out\" proxy_write_failed)
                      if [ \"$role\" = proxy ] && [ \"$inflight\" = 0 ]; then
                        if [ -n \"$d0\" ] && [ -n \"$f0\" ] && [ \"$d\" = \"$d0\" ] && [ \"$f\" = \"$f0\" ]; then
                          echo \"flare preStop: proxy and every forward delivered (dropped $d, refused $f unchanged)\" > /proc/1/fd/1
                        else
                          echo \"flare preStop: proxy and nothing in flight, but forward drain NOT LOSSLESS (dropped $d0 -> $d, refused $f0 -> $f)\" > /proc/1/fd/1
                        fi
                        c0=$(st \"$out\" total_connections); q=0
                        while [ \"$(date +%s)\" -lt \"$end\" ] && [ \"$q\" -lt 15 ]; do
                          sleep 0.2
                          out=$(rd); c=$(st \"$out\" total_connections); busy=$(st \"$out\" requests_in_progress)
                          # quiet = no new client connection (each read is one
                          # of its own: +1) AND no client request still
                          # executing besides this read's own stats (a write
                          # waiting for a master or on a forward can outlast
                          # the 3 s: review of 7450ce3)
                          if [ -n \"$c\" ] && [ -n \"$c0\" ] && [ \"$c\" -le $((c0 + 1)) ] && [ -n \"$busy\" ] && [ \"$busy\" -le 1 ]; then q=$((q + 1)); else q=0; fi
                          c0=$c
                        done
                        echo \"flare preStop: no new client connection and no request executing for $((q / 5)) s (requests in progress $busy)\" > /proc/1/fd/1
                        exit 0
                      fi
                      sleep 0.2
                    done
                    echo \"flare preStop: forward drain NOT CONFIRMED within {cfg.drainSeconds} s (role '$role', in flight '$inflight')\" > /proc/1/fd/1
                    exit 0"
    else ""
  let pvcMount := if persistent then "
            - name: data
              mountPath: /data" else ""
  let tmpfsVolume := if cfg.useTmpfs && !cfg.usePvc then s!"
        - name: data
          emptyDir:
            medium: Memory
            sizeLimit: {cfg.tmpfsSize}" else ""
  let pvcTemplates := if cfg.usePvc then s!"
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: [\"ReadWriteOnce\"]{(cfg.storageClass.map fun c => s!"
        storageClassName: {c}").getD ""}
        resources:
          requests:
            storage: {cfg.pvcSize}" else ""
  s!"apiVersion: v1
kind: Service
metadata:
  name: {cluster}-nodes
  namespace: {ns}
  labels:
    app: flare
    cluster: {cluster}
spec:
  clusterIP: None
  # REQUIRED with the sync-gated readiness probe (mirrors the helm chart): a
  # re-seeding slave is NotReady for the whole reconstruction, but the master
  # pushes the dump to the slave's per-pod DNS name (its node_key). Without
  # this a NotReady pod has no DNS record -> it can never finish seeding.
  publishNotReadyAddresses: true
  selector:
    app: flare
    cluster: {cluster}
  ports:
    - port: {cfg.flarePort}
      targetPort: flare
      name: flare
---
# every flared pod that is Ready, as the chart's <cluster>-nodes-external (the
# clients' way in; a pod being replaced or rebuilt is out of its endpoints)
apiVersion: v1
kind: Service
metadata:
  name: {cluster}-nodes-external
  namespace: {ns}
  labels:
    app: flare
    cluster: {cluster}
spec:
  selector:
    app: flare
    cluster: {cluster}{if cfg.nodeReplacement then "\n    flare.gree.net/serving: \"true\"" else ""}
  ports:
    - port: {cfg.flarePort}
      targetPort: flare
      name: flare
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: {cluster}-nodes
  namespace: {ns}
  # as the chart's flare-operator.clusterLabel: the durable-count gate finds the pod
  # template's image through `-l flare.gree.net/cluster=<cr>`; without it the gate
  # reads no template and never opens
  labels:
    app.kubernetes.io/part-of: flare
    flare.gree.net/cluster: {cluster}
spec:
  serviceName: {cluster}-nodes
  updateStrategy:
    type: OnDelete
  replicas: {numPods}
  # podManagementPolicy stays OrderedReady (the default; same as the helm
  # chart). Parallel was tried for faster bootstrap under the sync-gated
  # readiness probe and REGRESSED the suite: it also parallelizes TERMINATION,
  # so a scale-in could kill a partition's master and slave simultaneously
  # (readiness gates updates, not deletions), and simultaneous re-registration
  # after a total-partition kill broke master re-establishment. Sequential
  # bootstrap on Ready=Active is slower but is the operator's proven path.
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
      terminationGracePeriodSeconds: {graceSeconds}{nodeSelectorBlock cfg 6}{placementBlock cfg 6 (some cluster)}
      containers:
        - name: flared
          image: {image}
          imagePullPolicy: {pullPolicyFor cfg.flaredImageOverride}
          command: [\"sh\", \"-c\", \"{prep} && exec flared --config=/etc/flared/extra.conf --data-dir {dataDir} --server-port {cfg.flarePort} --index-server-name {operatorSvc} --index-server-port {cfg.operatorPort} {storageFlag} --metrics-server-port 9150 --stderr {cfg.flaredArgs}\"]{preStopBlock}
          # Same allocator setting as the chart (cluster.mallocArenaMax,
          # default 2). Without it glibc keeps up to 8 arenas per core and the
          # test pods fragment memory in a way production pods do not.
          env:
            - name: MALLOC_ARENA_MAX
              value: \"2\"
            # the Pod's own UID (the chart sets it too): the operator's grant to
            # discard a redundant copy names it
            - name: FLARE_POD_UID
              valueFrom:
                fieldRef:
                  fieldPath: metadata.uid
            - name: POD_UID
              valueFrom:
                fieldRef:
                  fieldPath: metadata.uid{flaredEnvLines}
          ports:
            - containerPort: {cfg.flarePort}
              name: flare
            - containerPort: 9150
              name: metrics
          volumeMounts:
            - name: flared-config
              mountPath: /etc/flared{pvcMount}
          # mirrors the helm chart: the port answers, or flared is not serving
          # yet (waits for its first index connection, or opens its storage:
          # marker present only then, holding the time of the last beat;
          # accepted while younger than 60 s). TEST SEAM (this E2E StatefulSet
          # only, not the chart): a file /tmp/flare-test-liveness-fail makes the
          # probe fail, so the kubelet stops the container the way it does for
          # a real liveness failure (preStop first, then SIGTERM; the pod is
          # not Terminating)
          livenessProbe:
            exec:
              command:
                - /bin/bash
                - -c
                - '[ ! -e /tmp/flare-test-liveness-fail ] && ( read -r t < /tmp/flared-waiting-first-index 2>/dev/null && [ $(( EPOCHSECONDS - t )) -lt 60 ] || exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort} )'
            initialDelaySeconds: 10
            periodSeconds: 5
            failureThreshold: 6
          # Sync-gated readiness (mirrors the helm chart): Ready only when this
          # node is state=active in the node map flared holds — i.e. the operator
          # judged it fully synced. Makes STS rolling updates wait for a real
          # full copy before killing the next pod.
          readinessProbe:
            exec:
              command:
                - /bin/bash
                - -c
                - |
                  [ ! -e /tmp/flare-stopping ] || exit 1
                  exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort} || exit 1
                  printf 'stats nodes\\r\\nquit\\r\\n' >&3
                  out=$(tr -d '\\r' <&3)
                  me=\"$(hostname -f):{cfg.flarePort}\"
                  case \"$out\" in *\"STAT $me:state active\"*) exit 0;; esac
                  # Limbo clause (mirrors the helm chart): a syncing member of a
                  # partition with NO active master has nothing to sync from —
                  # total-partition recovery. Report Ready so the OrderedReady
                  # StatefulSet can recreate the peer that will become master.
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
          resources:
            requests:
              cpu: {cfg.flaredCpuRequest}
              memory: {cfg.flaredMemoryRequest}
            limits:
              cpu: {cfg.flaredCpuLimit}
              memory: {cfg.flaredMemoryLimit}
      volumes:
        - name: flared-config
          configMap:
            name: {cluster}-config{tmpfsVolume}{pvcTemplates}"

/-- The flared PodDisruptionBudget, as the chart renders it
    (helm flare-cluster.yaml: maxUnavailable over the `app: flare` pods of
    the cluster). -/
def pdbYaml (cfg : ClusterConfig) (maxUnavailable : Nat) : String :=
  s!"apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {cfg.name}-nodes
  namespace: {cfg.«namespace»}
spec:
  maxUnavailable: {maxUnavailable}
  selector:
    matchLabels:
      app: flare
      cluster: {cfg.name}
"

/-- `walFollow` applies: a RocksDB suite on the image under test (an older
    release's image keeps its own defaults) whose own lines do not set follow. -/
def ClusterConfig.walFollowByDefault (cfg : ClusterConfig) : Bool :=
  cfg.walFollow && cfg.storageBackend == "rocksdb" && cfg.flaredImageOverride.isNone
    && !((cfg.extraFlaredConf.splitOn "repl-follow-enabled").length > 1)

/-- The follow lines a RocksDB suite boots with by default (`walFollow`). -/
def walFollowLines : List (String × String) :=
  [("repl-identity-forward", "true"), ("repl-follow-enabled", "true"), ("repl-follow-poll-interval-usec", "200000")]

/-- The default follow lines the suite's own lines do not set: flared refuses
    a key given twice ("cannot be specified more than once") and exits, so
    a suite that sets one of them (stats-cost: identity forwarding) would
    crashloop (41497845231). -/
def walFollowConf (cfg : ClusterConfig) : String :=
  "\n".intercalate ((walFollowLines.filter fun (k, _) => !((cfg.extraFlaredConf.splitOn k).length > 1)).map
    fun (k, v) => s!"{k} = {v}")

/-- The extra.conf pods boot with: the suite's lines, the default follow
    lines (`walFollow`) and the rebuild reserve. -/
def bootFlaredConf (cfg : ClusterConfig) : String :=
  let follow := cfg.walFollowByDefault
  let lines := (if cfg.extraFlaredConf.isEmpty then [] else [cfg.extraFlaredConf])
    ++ (if follow && !(walFollowConf cfg).isEmpty then [walFollowConf cfg] else [])
    ++ (match cfg.rebuildReserveBytes with
        | some n => [s!"rocksdb-rebuild-reserve-bytes = {n}"]
        | none => [])
  "\n".intercalate lines

/-- Generate FlareCluster CRD YAML. -/
def flareClusterCrdYaml (cfg : ClusterConfig) : String :=
  s!"apiVersion: flare.gree.net/v1alpha1
kind: FlareCluster
metadata:
  name: {cfg.name}
  namespace: {cfg.«namespace»}
spec:
  partitions: {cfg.partitions}
  replicas: {cfg.replicas}" ++
  (if cfg.readUnavailableError || cfg.reserveInCr || !cfg.crRocksdbExtra.isEmpty || !cfg.crExternalFollower.isEmpty then
    "\n  rocksdb:" ++ (if cfg.readUnavailableError then "\n    readUnavailableError: true" else "") ++
      -- the operator owns extra.conf once the CR has a rocksdb block: the
      -- default follow goes in the CR too, or its rewrite would drop it
      (if cfg.walFollowByDefault then "\n    replIdentityForward: true\n    replFollowEnabled: true\n    replFollowPollIntervalUsec: 200000" else "") ++
      (match cfg.rebuildReserveBytes with
       | some n => s!"\n    rebuildReserveBytes: {n}"
       | none => "") ++
      (if cfg.crRocksdbExtra.isEmpty then "" else "\n" ++ cfg.crRocksdbExtra)
   else "") ++
  (if cfg.crExternalFollower.isEmpty then "" else "\n  externalFollower:\n" ++ cfg.crExternalFollower) ++
  (if cfg.crCountGate.isEmpty then "" else "\n" ++ cfg.crCountGate)

/-- Generate partition Service YAML for a single partition. -/
def partitionServiceYaml (cfg : ClusterConfig) (partIdx : Nat) : String :=
  s!"apiVersion: v1
kind: Service
metadata:
  name: {cfg.name}-{partIdx}
  namespace: {cfg.«namespace»}
spec:
  # as the chart's <cluster>-<p>: the master's pod stays an endpoint while it
  # is not Ready (a preStop that could not reach the operator fails readiness
  # at once; nobody can re-point the Service until a leader is back)
  publishNotReadyAddresses: true
  selector:
    statefulset.kubernetes.io/pod-name: {cfg.name}-nodes-0
  ports:
    - port: {cfg.flarePort}
      targetPort: {cfg.flarePort}"

-- ===========================================================================
-- Deploy / Cleanup
-- ===========================================================================

/-- Apply YAML string via kubectl with retry on transient etcd errors.

    Retries up to 3 times with 5s backoff when kubectl's stderr contains
    "etcdserver: request timed out" — this happens on loaded/restarting
    apiservers and is almost always transient.  Other failures (validation,
    conflicts, etc.) fail fast after the first attempt, printing the
    generated YAML's head so the rejected resource is identifiable. -/
private def applyYaml (yaml : String) : IO Unit := do
  let maxRetries := 3
  let mut lastErr := ""
  for _ in List.range (maxRetries + 1) do
    let result ← try
      IO.Process.output {
        cmd := "sh"
        args := #["-c", s!"cat <<'ENDOFYAML' | kubectl apply -f -\n{yaml}\nENDOFYAML"]
      }
    catch e =>
      IO.eprintln s!"# kubectl apply spawn error: {e}"
      throw (IO.userError s!"kubectl apply spawn error: {e}")
    if result.exitCode == 0 then return ()
    lastErr := result.stderr
    -- Transient etcd timeout → retry
    let isTransient := containsSubstr result.stderr "etcdserver: request timed out"
                    || containsSubstr result.stderr "request timed out"
                    || containsSubstr result.stderr "connection refused"
    if isTransient then
      IO.eprintln s!"# kubectl apply hit transient error, retrying in 5s..."
      IO.sleep 5000
    else
      -- Non-transient: fail immediately
      IO.eprintln s!"# kubectl apply FAILED (exit {result.exitCode})"
      IO.eprintln s!"# stdout: {result.stdout}"
      IO.eprintln s!"# stderr: {result.stderr}"
      let lines := yaml.splitOn "\n"
      let head := lines.take 20
      IO.eprintln s!"# --- first {head.length}/{lines.length} lines of rejected YAML ---"
      for l in head do IO.eprintln s!"#  | {l}"
      throw (IO.userError s!"kubectl apply failed (exit {result.exitCode}): {result.stderr}")
  -- All retries exhausted
  throw (IO.userError s!"kubectl apply failed after {maxRetries} retries: {lastErr}")

/-- Dump operator logs for debugging failures. -/
def dumpOperatorLogs (cfg : ClusterConfig) : IO Unit := do
  IO.eprintln s!"# --- Operator logs ({cfg.operatorName}) ---"
  let logs ← kubectlLogsLabel s!"app={cfg.operatorName}" cfg.«namespace» 30
  for line in logs.splitOn "\n" do
    IO.eprintln s!"#   {line}"

/-- SAF-09: approve the first build of this (new) FlareCluster, bound to
    its own UID — what a person does once at a real first install. Without
    it a fresh cluster's operator cannot tell a first build from a loss
    (flared does not answer before the operator serves) and waits. -/
def approveFirstBuild (cfg : ClusterConfig) : IO Unit := do
  for _ in [0:10] do
    let out ← IO.Process.output { cmd := "kubectl", args := #["get", "flarecluster", cfg.name, "-n", cfg.«namespace», "-o", "jsonpath={.metadata.uid}"] }
    let uid := out.stdout.trim
    if out.exitCode == 0 && !uid.isEmpty then
      let r ← IO.Process.output { cmd := "kubectl", args := #["annotate", "flarecluster", cfg.name, "-n", cfg.«namespace», "--overwrite", s!"flare.gree.net/first-build-approved={uid}"] }
      if r.exitCode == 0 then return
    IO.sleep 2000
  IO.eprintln s!"# WARNING: could not approve the first build of {cfg.name}"

/-- The node-guard webhook objects (cfg.nodeGuard), as the chart's
    node-guard-webhook.yaml: a CA and a serving certificate made with
    openssl, the TLS Secret the sidecar mounts, the Service and a
    ValidatingWebhookConfiguration (this namespace; pods DELETE of every pod but the operator's,
    statefulsets + statefulsets/scale UPDATE; sideEffects None, Fail, 5 s). -/
def setupNodeGuardWebhook (cfg : ClusterConfig) : IO Unit := do
  let ns := cfg.«namespace»
  let svc := s!"{cfg.operatorName}-webhook"
  let dir := s!"/tmp/flare-node-guard-{ns}"
  -- a short CN: openssl refuses one over 64 characters, and
  -- "<svc>.flare-node-swt-cordon-operator-restart.svc" is 65 (41222014541 C6);
  -- the names are in the subjectAltName
  let script := s!"set -e; rm -rf {dir}; mkdir -p {dir}; cd {dir}; " ++
    "openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=flare-e2e-ca -keyout ca.key -out ca.crt 2>>err.txt; " ++
    s!"openssl req -newkey rsa:2048 -nodes -subj /CN=flare-node-guard -keyout tls.key -out tls.csr 2>>err.txt; " ++
    s!"printf 'subjectAltName=DNS:{svc}.{ns}.svc,DNS:{svc}.{ns}.svc.cluster.local\\n' > ext.cnf; " ++
    "openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile ext.cnf -out tls.crt 2>>err.txt; " ++
    s!"kubectl -n {ns} create secret tls {cfg.operatorName}-webhook-tls --cert tls.crt --key tls.key --dry-run=client -o yaml | kubectl apply -f - >/dev/null; " ++
    "base64 < ca.crt | tr -d '\\n' > ca.b64"
  -- retried: 41211321783 C6 failed here once with nothing on stderr (openssl's
  -- output was discarded; it now goes to err.txt and into the error)
  let mut out ← IO.Process.output { cmd := "sh", args := #["-c", script] }
  for _ in [0:2] do
    if out.exitCode == 0 then break
    let err ← try IO.FS.readFile s!"{dir}/err.txt" catch _ => pure ""
    IO.eprintln s!"# node guard certificates failed (exit {out.exitCode}): {out.stderr.trim.take 300} {err.trim.take 600}; retrying"
    IO.sleep 2000
    out ← IO.Process.output { cmd := "sh", args := #["-c", script] }
  if out.exitCode != 0 then
    let err ← try IO.FS.readFile s!"{dir}/err.txt" catch _ => pure ""
    throw (IO.userError s!"node guard certificates (exit {out.exitCode}): {out.stderr.trim} {err.trim.take 600}")
  let ca := (← IO.FS.readFile s!"{dir}/ca.b64").trim
  let hook := fun (hname path : String) (rules : String) (objSel : String) =>
    s!"  - name: {hname}
    admissionReviewVersions: [\"v1\"]
    sideEffects: NoneOnDryRun
    failurePolicy: Fail
    timeoutSeconds: 5
    matchPolicy: Equivalent
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: {ns}{objSel}
    rules:
{rules}
    clientConfig:
      caBundle: {ca}
      service:
        name: {svc}
        namespace: {ns}
        path: {path}
        port: 443
"
  applyYaml (s!"apiVersion: v1
kind: Service
metadata:
  name: {svc}
  namespace: {ns}
spec:
  selector:
    app: {cfg.operatorName}
  ports:
    - port: 443
      targetPort: 9443
      protocol: TCP
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata:
  name: flare-node-guard-{ns}
webhooks:
" ++ hook "pods.node-guard.flare.gree.net" "/pods"
      "      - apiGroups: [\"\"]\n        apiVersions: [\"v1\"]\n        operations: [\"DELETE\"]\n        resources: [\"pods\"]\n        scope: Namespaced"
      -- every pod but the operator's own (as the chart, 3c6c510): the
      -- operator's exited pod stays removable while it is away (41211321783
      -- C8), and a flared pod whose labels were removed is still judged
      -- (41284282067 G1: this copy still selected app: flare)
      s!"\n    objectSelector:\n      matchExpressions:\n        - key: app\n          operator: NotIn\n          values: [\"{cfg.operatorName}\"]"
    ++ hook "evictions.node-guard.flare.gree.net" "/pods"
      "      - apiGroups: [\"\"]\n        apiVersions: [\"v1\"]\n        operations: [\"CREATE\"]\n        resources: [\"pods/eviction\"]\n        scope: Namespaced"
      ""
    ++ hook "statefulsets.node-guard.flare.gree.net" "/statefulsets"
      "      - apiGroups: [\"apps\"]\n        apiVersions: [\"v1\"]\n        operations: [\"UPDATE\", \"DELETE\"]\n        resources: [\"statefulsets\", \"statefulsets/scale\"]\n        scope: Namespaced"
      "")
  -- the handover-fence receipt (as the chart): the mutating webhook on
  -- FlareCluster UPDATE (failurePolicy Ignore), the receipt key Secret's
  -- Role, and the (unbound) break-glass Role a suite binds to its approver
  applyYaml s!"apiVersion: admissionregistration.k8s.io/v1
kind: MutatingWebhookConfiguration
metadata:
  name: flare-handover-fence-{ns}
webhooks:
  - name: handover-fence.node-guard.flare.gree.net
    admissionReviewVersions: [\"v1\"]
    sideEffects: None
    failurePolicy: Ignore
    reinvocationPolicy: Never
    timeoutSeconds: 5
    matchPolicy: Equivalent
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: {ns}
    rules:
      - apiGroups: [\"flare.gree.net\"]
        apiVersions: [\"*\"]
        operations: [\"UPDATE\"]
        resources: [\"flareclusters\"]
        scope: Namespaced
    clientConfig:
      caBundle: {ca}
      service:
        name: {svc}
        namespace: {ns}
        path: /flareclusters
        port: 443
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {cfg.operatorName}-receipt-key
  namespace: {ns}
rules:
  - apiGroups: [\"\"]
    resources: [\"secrets\"]
    verbs: [\"create\"]
  - apiGroups: [\"\"]
    resources: [\"secrets\"]
    resourceNames: [\"{cfg.operatorName}-receipt-key\"]
    verbs: [\"get\"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {cfg.operatorName}-receipt-key
  namespace: {ns}
subjects:
  - kind: ServiceAccount
    name: flare-operator
    namespace: {ns}
roleRef:
  kind: Role
  name: {cfg.operatorName}-receipt-key
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {cfg.operatorName}-handover-fence
  namespace: {ns}
rules:
  - apiGroups: [\"flare.gree.net\"]
    resources: [\"flareclusters/handover-fence\"]
    verbs: [\"break-glass\"]
"
  IO.eprintln s!"# node guard webhook flare-node-guard-{ns} -> {svc}.{ns}.svc (TLS sidecar {cfg.tlsSidecarImage}); handover-fence receipt flare-handover-fence-{ns}"

/-! ## Arming the durable live-key counter

  The counter is opt-in: the operator arms the pods only when the CR carries `spec.countGate` and the
  gate (every reader proven count_cap >= 2) is open. The gate accepts an image only as a DIGEST
  reference with an entry in the table, so the StatefulSet has to run from one. -/

/-- The digest reference the kind nodes hold for the loaded image `tag`
    (`repo@sha256:...`, from `crictl images`), and its digest. All nodes must agree. -/
def loadedImageDigestRef (tag : String) : IO (Except String (String × String)) := do
  let nodes ← IO.Process.output { cmd := "kubectl", args := #["get", "nodes", "-o", "jsonpath={.items[*].metadata.name}"] }
  if nodes.exitCode != 0 then return .error s!"kubectl get nodes failed: {nodes.stderr.trim.take 200}"
  let names := (nodes.stdout.trim.splitOn " ").filter (· != "")
  if names.isEmpty then return .error "no kind node"
  let mut refs : List String := []
  for n in names do
    let out ← IO.Process.output { cmd := "docker", args := #["exec", n, "crictl", "images", "-o", "json"] }
    if out.exitCode != 0 then return .error s!"docker exec {n} crictl images failed: {out.stderr.trim.take 200}"
    match Lean.Json.parse out.stdout with
    | .error e => return .error s!"crictl images of {n} did not parse: {e}"
    | .ok j =>
      let imgs := ((j.getObjVal? "images").toOption.bind fun a => (a.getArr?).toOption).getD #[]
      for img in imgs do
        let strs := fun (k : String) => ((img.getObjVal? k).toOption.bind fun a => (a.getArr?).toOption).getD #[]
          |>.toList.filterMap fun x => (x.getStr?).toOption
        let tags := strs "repoTags"
        if tags.any (fun t => t == tag || t == s!"docker.io/library/{tag}") then
          for d in strs "repoDigests" do
            if !refs.contains d then refs := refs ++ [d]
  match refs with
  | [r] =>
    match r.splitOn "@" with
    | [_, d] => return .ok (r, d)
    | _ => return .error s!"repo digest {r} is not name@digest"
  | [] => return .error s!"the kind nodes hold no digest reference for {tag} (the image was loaded without its digest)"
  | _ => return .error s!"the kind nodes disagree on the digest of {tag}: {refs}"

/-- Make the digest reference `ref` (of the loaded image `tag`) resolvable on EVERY kind node, which
    the StatefulSet (pull policy Never) needs: a node that holds the image only under its tag (the
    load left no repo digest there) gets the digest name added with `ctr images tag`. Then the
    reference is read back with `crictl inspecti`. Returns the node and reason of the first failure. -/
def ensureDigestRefOnNodes (tag ref : String) : IO (Except String Unit) := do
  let nodes ← IO.Process.output { cmd := "kubectl", args := #["get", "nodes", "-o", "jsonpath={.items[*].metadata.name}"] }
  if nodes.exitCode != 0 then return .error s!"kubectl get nodes failed: {nodes.stderr.trim.take 200}"
  for n in (nodes.stdout.trim.splitOn " ").filter (· != "") do
    let has ← IO.Process.output { cmd := "docker", args := #["exec", n, "crictl", "inspecti", ref] }
    if has.exitCode == 0 then continue
    let mut tagged := false
    for src in [s!"docker.io/library/{tag}", tag] do
      if tagged then break
      let t ← IO.Process.output { cmd := "docker", args := #["exec", n, "ctr", "-n", "k8s.io", "images", "tag", "--force", src, ref] }
      if t.exitCode == 0 then tagged := true
    if !tagged then
      return .error s!"node {n} does not hold {ref} and the image {tag} could not be tagged under it (ctr images tag failed)"
    let chk ← IO.Process.output { cmd := "docker", args := #["exec", n, "crictl", "inspecti", ref] }
    if chk.exitCode != 0 then
      return .error s!"node {n} still does not resolve {ref} after tagging {tag} under it: {chk.stderr.trim.take 200}"
  return .ok ()

/-- `cfg` armed for the durable counter (`countArmed`): the StatefulSet runs from the loaded image's
    digest reference and the CR carries the gate's inputs. Fails (the suite is not set up) when the
    digest cannot be resolved. -/
def armCount (cfg : ClusterConfig) : IO ClusterConfig := do
  if !cfg.countArmed || !cfg.flaredImageRef.isEmpty then return cfg
  match ← loadedImageDigestRef cfg.flaredImage with
  | .error e => throw (IO.userError s!"PRECONDITION NOT MET: the durable counter cannot be armed: {e}")
  | .ok (ref, digest) =>
    IO.println s!"  flared image {cfg.flaredImage} -> {ref}"
    match ← ensureDigestRefOnNodes cfg.flaredImage ref with
    | .error e => throw (IO.userError s!"PRECONDITION NOT MET: the durable counter cannot be armed: {e}")
    | .ok () => pure ()
    let gate := s!"  countGate:
    rollbackImage: {ref}
    images:
      - digest: {digest}
        cap: 2
    consumers:
      - name: external-standby
        owner: e2e
        how: replication stream
        cap: 2
        evidence: the standby pod runs the flared built from this source
        toleratesMerge: true
    inventoryRev: 1
    inventoryAcceptedRev: 1"
    return { cfg with flaredImageRef := ref, crCountGate := gate }

/-- `STAT durable_count` of every flared pod of the cluster (pod, value). -/
def durableCountStates (cfg : ClusterConfig) : IO (List (String × Option String)) := do
  let mut acc := []
  for pod in ← getPodNames s!"cluster={cfg.name}" cfg.«namespace» do
    let v ← match ← getPodIp pod cfg.«namespace» with
      | none => pure none
      | some ip =>
        match ← execInDebugPod cfg.debugPod cfg.«namespace» s!"printf 'stats\\r\\n' | nc -w 3 {ip} {cfg.flarePort}" with
        | .ok o => pure (((o.splitOn "\n").map fun l => (l.replace "\r" "").trim).findSome? fun l =>
            if l.startsWith "STAT durable_count " then some (l.drop "STAT durable_count ".length) else none)
        | .error _ => pure none
    acc := acc ++ [(pod, v)]
  return acc

/-- Wait until every flared pod reports `durable_count ready` (the operator armed it and the rolling
    restarted it once). `false` when it did not happen in time: the caller reports it as not set up. -/
def waitDurableCountReady (cfg : ClusterConfig) (timeoutSec : Nat) : IO Bool :=
  waitForCondition "every flared pod keeps the durable counter (durable_count ready)" timeoutSec (pollMs := 15000) do
    let st ← durableCountStates cfg
    return st.length == cfg.partitions * cfg.replicas && st.all fun (_, v) => v == some "ready"

/-- Deploy a full cluster: namespace → CRD/RBAC → FlareCluster CR → partition services →
    debug pod → empty ConfigMap → operator → StatefulSet -/
def deployCluster (cfg : ClusterConfig) : IO Unit := do
  let cfg ← armCount cfg
  IO.eprintln s!"# Deploying cluster '{cfg.name}' in namespace '{cfg.«namespace»}'"

  -- Ensure namespace. If a stuck Terminating namespace from a prior run is
  -- still present, wait up to 30s for it to finish so that subsequent
  -- resource creates don't fail with "namespace is being terminated".
  let _ ← waitForCondition s!"namespace {cfg.«namespace»} not Terminating" 30 do
    match ← kubectl ["get", "namespace", cfg.«namespace», "-o", "jsonpath={.status.phase}"] with
    | .ok phase => return (phase.trim != "Terminating")
    | .error _ => return true  -- NotFound → can create fresh
  let _ ← kubectl ["create", "namespace", cfg.«namespace»]

  -- Wait for the `default` ServiceAccount to be created by the k8s SA
  -- controller.  On a fresh kind cluster, the SA controller lags behind
  -- namespace creation — typically by a few seconds, but up to ~60s when
  -- the apiserver is under load or just restarted.  Without this wait,
  -- the debug pod and operator pod both fail to start with
  -- "serviceaccount 'default' not found".
  let _ ← waitForCondition s!"default ServiceAccount in {cfg.«namespace»}" 120 do
    match ← kubectl ["get", "serviceaccount", "default", "-n", cfg.«namespace»,
                     "-o", "jsonpath={.metadata.name}"] with
    | .ok name => return (name.trim == "default")
    | .error _ => return false

  -- The CRD and the cluster-scoped ClusterRole `flare-operator` are
  -- installed ONCE from the helm chart (the CI "Deploy operator (helm
  -- chart)" step; for a local run, `helm template helm/flare-operator
  -- --set fullnameOverride=flare-operator --include-crds | kubectl apply`).
  -- The chart is the single source of truth — no deploy/*.yaml copy to
  -- drift (the readiness-probe and nodes-RBAC bugs were both such drift).
  -- Verify both exist (retry: on a fresh kind cluster the helm apply and
  -- this binary can race the apiserver's CRD discovery cache).
  let crdReady ← waitForCondition "FlareCluster CRD established" 60 do
    match ← kubectl ["get", "crd", "flareclusters.flare.gree.net",
        "-o", "jsonpath={.status.conditions[?(@.type==\"Established\")].status}"] with
    | .ok s => return s.trim == "True"
    | .error _ => return false
  if !crdReady then
    throw (IO.userError "FlareCluster CRD not established — is the chart installed? \
      (helm template helm/flare-operator --set fullnameOverride=flare-operator --include-crds | kubectl apply -f -)")
  if let some hard := cfg.quotaHard then applyYaml (quotaYaml cfg hard)
  let roleReady ← if cfg.roleBindingTo.isSome then pure true else waitForCondition "ClusterRole flare-operator present" 60 do
    match ← kubectl ["get", "clusterrole", "flare-operator", "-o", "jsonpath={.metadata.name}"] with
    | .ok name => return name.trim == "flare-operator"
    | .error _ => return false
  if !roleReady then
    throw (IO.userError "ClusterRole flare-operator missing — install the helm chart first (see above)")

  -- Create ServiceAccount and ClusterRoleBinding in test namespace
  -- (not using deploy/rbac.yaml which is hardcoded for flare-system namespace)
  applyYaml (serviceAccountYaml cfg)
  match cfg.roleBindingTo with
  | some role => applyYaml (roleBindingYaml cfg role)
  | none => applyYaml (clusterRoleBindingYaml cfg)

  -- Create FlareCluster CR (unless the test adds it later)
  if !cfg.deferClusterCr then
    applyYaml (flareClusterCrdYaml cfg)
    approveFirstBuild cfg

  -- Create partition services
  for i in List.range cfg.partitions do
    applyYaml (partitionServiceYaml cfg i)

  -- Create empty ConfigMap for replication config.
  -- This ConfigMap MUST exist before StatefulSet is deployed, because the
  -- flared pods mount it at /etc/flared/extra.conf and flared's
  -- `ini_option::load()` exits immediately if `--config` points at a missing
  -- file.  Using direct kubectl (not `sh -c`) so failures are visible.
  let cmName := s!"{cfg.name}-config"
  match ← kubectl ["create", "configmap", cmName, "-n", cfg.«namespace»,
                    s!"--from-literal=extra.conf={bootFlaredConf cfg}"] with
  | .ok _ => pure ()
  | .error e =>
    -- "AlreadyExists" is fine; anything else is a real failure we want to see.
    if containsSubstr e "AlreadyExists" then pure ()
    else
      IO.eprintln s!"# ERROR: could not create {cmName}: {e}"
      throw (IO.userError s!"configmap create failed: {e}")
  -- Verify the ConfigMap is actually there (catches the "namespace was
  -- Terminating and swallowed the create" race).
  match ← kubectlGetJsonpath "configmap" cmName cfg.«namespace» "{.metadata.name}" with
  | .ok name =>
    if name.trim == cmName then pure ()
    else
      IO.eprintln s!"# ERROR: ConfigMap {cmName} missing after create (got '{name}')"
      throw (IO.userError s!"ConfigMap {cmName} vanished after create")
  | .error e =>
    IO.eprintln s!"# ERROR: ConfigMap {cmName} not readable after create: {e}"
    throw (IO.userError s!"ConfigMap {cmName} missing after create")

  -- Create debug pod (direct kubectl so errors are visible)
  let overrides := if cfg.multiNode then
      [s!"--overrides=\{\"spec\":\{\"nodeSelector\":\{\"node-role.kubernetes.io/control-plane\":\"\"},\"tolerations\":[\{\"key\":\"node-role.kubernetes.io/control-plane\",\"operator\":\"Exists\",\"effect\":\"NoSchedule\"}]}}"]
    else match cfg.nodeHost with
    | some h => [s!"--overrides=\{\"spec\":\{\"nodeSelector\":\{\"kubernetes.io/hostname\":\"{h}\"}}}"]
    | none =>
      if cfg.avoidNodes.isEmpty then [] else
      let vals := String.intercalate "," (cfg.avoidNodes.map fun n => s!"\"{n}\"")
      [s!"--overrides=\{\"spec\":\{\"affinity\":\{\"nodeAffinity\":\{\"requiredDuringSchedulingIgnoredDuringExecution\":\{\"nodeSelectorTerms\":[\{\"matchExpressions\":[\{\"key\":\"kubernetes.io/hostname\",\"operator\":\"NotIn\",\"values\":[{vals}]}]}]}}}}}"]
  match ← kubectl (["run", cfg.debugPod, s!"--namespace={cfg.«namespace»}",
                    s!"--image={cfg.debugImage}", "--restart=Never"] ++ overrides ++ ["--command", "--",
                    -- 1 day, not 1 h: the scale evaluation's load ran past an
                    -- hour and every chunk after 3573 s failed with
                    -- "container not found" (manual run 36899086870).
                    "sleep", "86400"]) with
  | .ok _ => pure ()
  | .error e =>
    if containsSubstr e "AlreadyExists" then pure ()
    else
      IO.eprintln s!"# WARNING: could not create debug pod {cfg.debugPod}: {e}"
  let _ ← kubectlWaitReady s!"pod/{cfg.debugPod}" cfg.«namespace» 60

  -- Deploy operator
  if cfg.nodeGuard then setupNodeGuardWebhook cfg
  applyYaml (operatorDeploymentYaml cfg)

  -- Wait for operator to be ready.
  -- 300s accounts for image pull on a fresh node (flare-operator image is
  -- ~300 MB) plus the operator's own startup (lease acquisition + initial
  -- CRD fetch retries).
  IO.eprintln s!"# Waiting for operator deployment to be ready..."
  let operatorReady ← kubectlRolloutStatus s!"deployment/{cfg.operatorName}" cfg.«namespace» 300
  if !operatorReady then
    IO.eprintln s!"# ERROR: Operator deployment failed to become ready"
    dumpOperatorLogs cfg
    let _ ← kubectl ["get", "pods", "-n", cfg.«namespace»]
    let _ ← kubectl ["describe", "deployment", cfg.operatorName, "-n", cfg.«namespace»]
    throw (IO.userError "Operator deployment failed")

  IO.eprintln s!"# Operator ready, waiting 10s for first reconcile cycle..."
  IO.sleep 10000

  -- Verify ConfigMap is STILL there before deploying StatefulSet.  Flared
  -- pods mount {cfg.name}-config/extra.conf at startup; if the ConfigMap
  -- is missing, flared crashes with "/etc/flared/extra.conf not found"
  -- and the pod goes into CrashLoopBackOff.
  let cmName := s!"{cfg.name}-config"
  match ← kubectlGetJsonpath "configmap" cmName cfg.«namespace» "{.metadata.name}" with
  | .ok name =>
    if name.trim == cmName then
      IO.eprintln s!"# ConfigMap {cmName} confirmed present before StatefulSet deploy"
    else
      IO.eprintln s!"# ERROR: ConfigMap {cmName} missing before StatefulSet deploy (got '{name}')"
      throw (IO.userError s!"ConfigMap {cmName} vanished before StatefulSet deploy")
  | .error e =>
    IO.eprintln s!"# ERROR: ConfigMap {cmName} not found before StatefulSet deploy: {e}"
    throw (IO.userError s!"ConfigMap {cmName} not found: {e}")

  -- Deploy StatefulSet
  if cfg.deferClusterCr then
    IO.eprintln "# FlareCluster and StatefulSet deferred (deployDeferredCluster)"
  else
    IO.eprintln s!"# Deploying StatefulSet..."
    applyYaml (statefulSetYaml cfg)
  if let some mu := cfg.pdbMaxUnavailable then
    applyYaml (pdbYaml cfg mu)

/-- Create the FlareCluster (optionally approving its first build) and the
    StatefulSet of a cluster deployed with `deferClusterCr`. -/
def deployDeferredCluster (cfg : ClusterConfig) (approve : Bool := true)
    (afterOperatorWaits : Bool := false) : IO Unit := do
  applyYaml (flareClusterCrdYaml cfg)
  if approve then approveFirstBuild cfg
  -- A flared that starts before the operator announced the first-build wait
  -- exits at its index connection and is restarted (as for any unreachable
  -- operator); with `afterOperatorWaits` the StatefulSet follows the
  -- announcement, so the wait itself can be asserted to cost no restart.
  if afterOperatorWaits then
    let waiting ← waitForCondition "the operator announces the first-build wait" 180 do
      return containsSubstr (← kubectlLogsLabel s!"app={cfg.operatorName}" cfg.«namespace» 3000) "WAITING for the first-build approval"
    if !waiting then throw (IO.userError "the operator did not announce the first-build wait")
  applyYaml (statefulSetYaml cfg)

/-- Deploy a second cluster for inter-cluster replication tests. -/
def deploySecondCluster (cfg : ClusterConfig) : IO Unit := do
  IO.eprintln s!"# Deploying second cluster '{cfg.name}'"

  -- Ensure namespace exists
  let _ ← kubectl ["create", "namespace", cfg.«namespace»]

  -- Create ServiceAccount and ClusterRoleBinding in second cluster's namespace
  applyYaml (serviceAccountYaml cfg)
  applyYaml (clusterRoleBindingYaml cfg)

  -- Create FlareCluster CR
  applyYaml (flareClusterCrdYaml cfg)
  approveFirstBuild cfg

  -- Create partition services
  for i in List.range cfg.partitions do
    applyYaml (partitionServiceYaml cfg i)

  -- Create empty ConfigMap for replication config
  let cmName := s!"{cfg.name}-config"
  try
    let result ← IO.Process.output {
      cmd := "sh"
      -- the boot conf (with the rebuild reserve: unset, every staged
      -- rebuild stops — CI 37578618876 repl-v2 stuck in Prepare)
      args := #["-c", s!"kubectl create configmap {cmName} -n {cfg.«namespace»} --from-literal='extra.conf={bootFlaredConf cfg}' 2>/dev/null || true"]
    }
    let _ := result
    pure ()
  catch _ => pure ()

  -- Create debug pod
  try
    let result ← IO.Process.output {
      cmd := "sh"
      args := #["-c", s!"kubectl run {cfg.debugPod} --namespace={cfg.«namespace»} --image=busybox:1.36 --restart=Never --command -- sleep 86400 2>/dev/null || true"]
    }
    let _ := result
    pure ()
  catch _ => pure ()
  let _ ← kubectlWaitReady s!"pod/{cfg.debugPod}" cfg.«namespace» 60

  -- Deploy operator
  if cfg.nodeGuard then setupNodeGuardWebhook cfg
  applyYaml (operatorDeploymentYaml cfg)
  let _ ← kubectlRolloutStatus s!"deployment/{cfg.operatorName}" cfg.«namespace» 300

  IO.sleep 10000

  -- Deploy StatefulSet
  applyYaml (statefulSetYaml cfg)

/-- The chart in this checkout (flare_e2e runs from flare_operator/). -/
def helmChartDir : IO String := do
  for d in ["../helm/flare-operator", "helm/flare-operator", "../../helm/flare-operator"] do
    if ← System.FilePath.pathExists s!"{d}/Chart.yaml" then return d
  throw (IO.userError "the helm chart (helm/flare-operator) was not found from the working directory")

/-- The helm release of a cluster deployed by `deployHelmCluster`. -/
def helmRelease (cfg : ClusterConfig) : String := s!"{cfg.name}-rel"

/-- A copy of this chart as an OLDER release shipped it: the StatefulSet's
    updateStrategy RollingUpdate (the chart before A0 made it OnDelete).
    Everything else is this chart, so the upgrade changes the strategy and
    what the test adds, nothing more. -/
def helmChartRollingUpdate (cfg : ClusterConfig) : IO String := do
  let src ← helmChartDir
  let dst := s!"/tmp/flare-chart-rollingupdate-{cfg.«namespace»}"
  discard <| IO.Process.output { cmd := "rm", args := #["-rf", dst] }
  let cp ← IO.Process.output { cmd := "cp", args := #["-r", src, dst] }
  if cp.exitCode != 0 then throw (IO.userError s!"could not copy the chart: {cp.stderr}")
  let t := s!"{dst}/templates/flare-cluster.yaml"
  let body ← IO.FS.readFile t
  if !containsSubstr body "type: OnDelete" then
    throw (IO.userError "the chart's StatefulSet has no `type: OnDelete` to turn back into RollingUpdate")
  IO.FS.writeFile t (body.replace "type: OnDelete" "type: RollingUpdate")
  return dst

/-- The helm values a test release sets (names the harness expects, the CI
    images, this namespace only, the shared CRDs not installed again). -/
def helmSets (cfg : ClusterConfig) : List String :=
  let storage := if cfg.useTmpfs then
      ["cluster.persistence.enabled=false", "cluster.tmpfs.enabled=true", "cluster.tmpfs.sizeLimit=512Mi"]
    else ["cluster.persistence.enabled=true", "cluster.persistence.size=1Gi"]
      ++ (cfg.storageClass.map (s!"cluster.persistence.storageClassName={·}")).toList
  ["fullnameOverride=" ++ cfg.operatorName, "namespace=" ++ cfg.«namespace», "crds.install=false",
   "replicaCount=1", "image.repository=flare-operator", "image.tag=test", "image.pullPolicy=Never",
   "podLabels.app=" ++ cfg.operatorName,
   "clusterName=" ++ cfg.name, "cluster.enabled=true", "cluster.name=" ++ cfg.name,
   s!"cluster.partitions={cfg.partitions}", s!"cluster.replicas={cfg.replicas}",
   "cluster.image.repository=flare-node-rocksdb", "cluster.image.tag=test", "cluster.image.pullPolicy=Never",
   "cluster.hostnameSpread=hard", s!"nodeGuard.enabled={cfg.nodeGuard}",
   -- the clients' all-pods Service (<cluster>-nodes-external) the harness's
   -- second load path uses; in cluster, so ClusterIP
   "cluster.externalAccess.enabled=true", "cluster.externalAccess.type=ClusterIP",
   -- the staged rebuild's free-space reserve (the harness's own clusters
   -- boot with it): unset, a replica's rebuild stops at reserve_unset and it
   -- stays a Prepare slave (41178232161)
   s!"cluster.rocksdb.rebuildReserveBytes={(cfg.rebuildReserveBytes.getD e2eRebuildReserveBytes)}"] ++ storage

/-- `helm <args>` with a bound; the output or the error. -/
def helmCmd (args : List String) (timeoutSec : Nat := 300) : IO (Except String String) := do
  let out ← IO.Process.output { cmd := "timeout", args := (#[toString timeoutSec, "helm"] ++ args.toArray) }
  if out.exitCode == 0 then return .ok out.stdout
  else return .error s!"helm {String.intercalate " " (args.take 3)} failed ({out.exitCode}): {out.stderr.trim.take 800}"

/-- A cluster installed by a REAL `helm install` of `chart` (not the
    harness's own manifests): namespace, the debug pod, the release, the
    first-build approval, the operator rolled out. `extraSets` are more
    `--set` values after the harness's own (they win). -/
def deployHelmCluster (cfg : ClusterConfig) (chart : String) (extraSets : List String := []) : IO Unit := do
  IO.eprintln s!"# Deploying cluster '{cfg.name}' in namespace '{cfg.«namespace»}' by helm install of {chart}"
  let _ ← waitForCondition s!"namespace {cfg.«namespace»} not Terminating" 30 do
    match ← kubectl ["get", "namespace", cfg.«namespace», "-o", "jsonpath={.status.phase}"] with
    | .ok phase => return (phase.trim != "Terminating")
    | .error _ => return true
  let _ ← kubectl ["create", "namespace", cfg.«namespace»]
  let _ ← waitForCondition s!"default ServiceAccount in {cfg.«namespace»}" 120 do
    match ← kubectl ["get", "serviceaccount", "default", "-n", cfg.«namespace», "-o", "jsonpath={.metadata.name}"] with
    | .ok name => return (name.trim == "default")
    | .error _ => return false
  let overrides := if cfg.multiNode then
      [s!"--overrides=\{\"spec\":\{\"nodeSelector\":\{\"node-role.kubernetes.io/control-plane\":\"\"},\"tolerations\":[\{\"key\":\"node-role.kubernetes.io/control-plane\",\"operator\":\"Exists\",\"effect\":\"NoSchedule\"}]}}"]
    else []
  match ← kubectl (["run", cfg.debugPod, s!"--namespace={cfg.«namespace»}", s!"--image={cfg.debugImage}", "--restart=Never"]
      ++ overrides ++ ["--command", "--", "sleep", "86400"]) with
  | .ok _ => pure ()
  | .error e => if !containsSubstr e "AlreadyExists" then IO.eprintln s!"# WARNING: could not create debug pod {cfg.debugPod}: {e}"
  let _ ← kubectlWaitReady s!"pod/{cfg.debugPod}" cfg.«namespace» 60
  let sets := (helmSets cfg ++ extraSets).foldl (fun acc v => acc ++ ["--set", v]) []
  match ← helmCmd (["install", helmRelease cfg, chart, "--namespace", cfg.«namespace»] ++ sets) with
  | .ok _ => pure ()
  | .error e => throw (IO.userError e)
  approveFirstBuild cfg
  let ok ← kubectlRolloutStatus s!"deployment/{cfg.operatorName}" cfg.«namespace» 300
  if !ok then
    dumpOperatorLogs cfg
    throw (IO.userError "the operator of the helm release did not become ready")
  IO.sleep 10000

/-- Uninstall a `deployHelmCluster` release and what outlives it. -/
def cleanupHelmCluster (cfg : ClusterConfig) : IO Unit := do
  let ns := cfg.«namespace»
  discard <| helmCmd ["uninstall", helmRelease cfg, "--namespace", ns, "--wait", "--timeout", "180s"] 240
  kubectlDelete "flarecluster" cfg.name ns
  for i in List.range (cfg.partitions * cfg.replicas) do
    kubectlDelete "pvc" s!"data-{cfg.name}-nodes-{i}" ns
  for cm in [s!"{cfg.name}-node-map", s!"{cfg.name}-history"] do kubectlDelete "configmap" cm ns
  kubectlDelete "lease" s!"{cfg.name}-operator-lease" ns
  let _ ← kubectl ["delete", "pod", cfg.debugPod, "-n", ns, "--force", "--grace-period=0", "--ignore-not-found"]
  IO.sleep 3000

/-- Cleanup all resources for a cluster. -/
def cleanupCluster (cfg : ClusterConfig) : IO Unit := do
  IO.eprintln s!"# Cleaning up cluster '{cfg.name}'"
  let ns := cfg.«namespace»
  if cfg.nodeGuard then
    discard <| kubectl ["delete", "validatingwebhookconfiguration", s!"flare-node-guard-{ns}", "--ignore-not-found"]
    discard <| kubectl ["delete", "mutatingwebhookconfiguration", s!"flare-handover-fence-{ns}", "--ignore-not-found"]
  kubectlDelete "flarecluster" cfg.name ns
  kubectlDelete "statefulset" s!"{cfg.name}-nodes" ns
  kubectlDelete "deployment" cfg.operatorName ns
  kubectlDelete "service" s!"{cfg.name}-nodes" ns
  kubectlDelete "service" cfg.operatorName ns
  kubectlDelete "configmap" s!"{cfg.name}-config" ns
  kubectlDelete "configmap" s!"{cfg.name}-node-map" ns
  kubectlDelete "configmap" s!"{cfg.name}-history" ns
  kubectlDelete "lease" s!"{cfg.name}-operator-lease" ns
  for i in List.range cfg.partitions do
    kubectlDelete "service" s!"{cfg.name}-{i}" ns
  -- volumeClaimTemplates PVCs outlive the StatefulSet by design; delete them
  -- explicitly so a re-run starts from empty storage.
  if cfg.usePvc then
    for i in List.range (cfg.partitions * cfg.replicas) do
      kubectlDelete "pvc" s!"data-{cfg.name}-nodes-{i}" ns
  -- Delete ClusterRoleBinding (cluster-scoped resource)
  if cfg.roleBindingTo.isNone then
    let bindingName := s!"flare-operator-{ns}"
    let _ ← kubectl ["delete", "clusterrolebinding", bindingName, "--ignore-not-found"]
  -- Delete debug pod
  let _ ← kubectl ["delete", "pod", cfg.debugPod, "-n", ns,
                    "--force", "--grace-period=0", "--ignore-not-found"]
  IO.sleep 3000

/-- Wait for cluster to be stable (all pods ready + node registration + grace period). -/
def waitForStable (cfg : ClusterConfig) (graceSec : Nat := 50) : IO Bool := do
  let numPods := cfg.partitions * cfg.replicas

  -- Wait for StatefulSet rollout
  IO.eprintln s!"# Waiting for StatefulSet {cfg.name}-nodes to be ready..."
  let rolloutOk ← kubectlRolloutStatus s!"statefulset/{cfg.name}-nodes" cfg.«namespace» 300
  if !rolloutOk then
    IO.eprintln s!"# ERROR: StatefulSet rollout failed"
    IO.eprintln s!"# Dumping debug info..."
    let _ ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"cluster={cfg.name}"]
    let _ ← kubectl ["describe", "statefulset", s!"{cfg.name}-nodes", "-n", cfg.«namespace»]
    let _ ← kubectl ["get", "events", "-n", cfg.«namespace», "--sort-by=.lastTimestamp"]
    dumpOperatorLogs cfg
    return false

  -- Wait for all pods to be ready
  let podsReady ← waitForCondition s!"all {numPods} pods ready" 180 do
    match ← kubectlGetJsonpath "statefulset" s!"{cfg.name}-nodes" cfg.«namespace»
              "{.status.readyReplicas}" with
    | .ok val => return (val.toNat?.getD 0 >= numPods)
    | .error _ => return false
  if !podsReady then return false

  -- Wait for nodes to register with operator.
  -- 300s timeout: RocksDB-backed nodes with large datasets can take 30-60s to
  -- open the database and send the initial `node add`.  The previous 120s was
  -- too tight for production-sized data (100 GB+) and caused false negatives
  -- in E2E tests on loaded machines.
  let nodesRegistered ← waitForCondition s!"{numPods} nodes registered" 300 do
    let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
    let entries := parseNodeSync sync
    return (entries.length >= numPods)
  if !nodesRegistered then return false

  -- Grace period for startup and initial reconciliation
  IO.eprintln s!"# Waiting {graceSec}s grace period for operator reconciliation..."
  IO.sleep (graceSec * 1000).toUInt32

  -- Verify operator is reconciling by checking recent logs
  IO.eprintln s!"# Checking operator activity..."
  dumpOperatorLogs cfg

  return true

/-- What the fixed `IO.sleep 50000` after `deployCluster` waited for
    ("the cluster settles"): every pod Ready, every node registered with the
    operator and Active (a slave synced, not Prepare), and the operator's map
    holding a master for each partition.
    Polls that state for at most `maxSec` (the old sleep was 50 s), then keeps
    `marginSec` for the operator's next reconcile pass. On the limit it returns
    false and the caller goes on exactly as the fixed sleep did: the tests'
    own checks decide, this is never a failure. -/
def waitClusterSettled (cfg : ClusterConfig) (maxSec : Nat := 120) (marginSec : Nat := 10) : IO Bool := do
  let numPods := cfg.partitions * cfg.replicas
  let settled ← waitForCondition s!"{cfg.name} settled ({numPods} pods ready, registered and Active, a master per partition)" maxSec do
    match ← kubectlGetJsonpath "statefulset" s!"{cfg.name}-nodes" cfg.«namespace» "{.status.readyReplicas}" with
    | .ok val =>
      if val.toNat?.getD 0 < numPods then return false
    | .error _ => return false
    let sync ← operatorTcpCmd cfg.debugPod cfg.«namespace» cfg.operatorName cfg.operatorPort "node sync"
    let entries := parseNodeSync sync
    -- every node Active (state 0), not only registered: suites start from
    -- synced slaves (parked-slot / redundant-discard "want 2 Active slaves",
    -- measurement run 43593886831 went on after 20 s with one still syncing).
    -- A Proxy is state 0 too: a pod held as a Proxy by the rebuild limit is
    -- not settled (48557377221 parked-slot / redundant-discard: nodes-2 was
    -- still a Proxy and became a slave after the 10 s margin)
    let seated := entries.filter fun e => (e.role == 0 || e.role == 1) && e.state == 0
    return entries.length ≥ numPods && countMasters entries ≥ cfg.partitions
      && entries.all (·.state == 0) && seated.length ≥ numPods
  if settled then IO.sleep (marginSec * 1000).toUInt32
  else IO.eprintln s!"# {cfg.name} not settled within {maxSec}s; continuing as the fixed wait did"
  return settled

end FlareOperator.E2E.Setup

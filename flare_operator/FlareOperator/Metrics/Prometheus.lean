/-
  Prometheus.lean - Prometheus metrics exporter for observability

  Exposes metrics on HTTP port 9090 in Prometheus text format:
  - Reconciliation duration
  - Node map version
  - Dead nodes detected
  - Topology broadcasts sent
  - Node counts by role and state
-/

import FlareOperator.K8s.FlareCluster

namespace FlareOperator.Metrics.Prometheus

/-- Planned handovers that went to V1 although the successor's prewarm stop could not be confirmed within the
    bound (docs/successor-prewarm.md): at most one chunk of read-ahead may then overlap the window. Process-wide,
    bumped by the handover step (which has no `OperatorMetrics` at hand). -/
initialize prewarmStopUnconfirmedRef : IO.Ref Nat ← IO.mkRef 0

/-- Aborted handovers that hold their old master out of every promotion path because the successor's pre
    forwards to it were never proven harmless (`Handover.preBlocked`). Set by each handover pass. -/
initialize handoverPreBlockedRef : IO.Ref Nat ← IO.mkRef 0

/-- Successor prewarms that ended, by outcome (`warmed`, or why nothing was read: `budget`, `memory_floor`,
    `already_cached`, `refused`, ...; `PrewarmOutcome.metricReason`). Process-wide like the one above. -/
initialize prewarmOutcomeRef : IO.Ref (List (String × Nat)) ← IO.mkRef []

def notePrewarmOutcome (reason : String) : IO Unit :=
  prewarmOutcomeRef.modify fun l =>
    if l.any (·.1 == reason) then l.map fun (r, n) => if r == reason then (r, n + 1) else (r, n) else l ++ [(reason, 1)]

open FlareOperator.K8s

/-! ## Metric Types -/

/-- Counter: monotonically increasing value -/
structure Counter where
  value : IO.Ref Nat
  deriving Nonempty

/-- Gauge: value that can go up or down -/
structure Gauge where
  value : IO.Ref Float
  deriving Nonempty

/-- Histogram bucket for duration tracking -/
structure HistogramBucket where
  le : Float  -- Less than or equal to (upper bound)
  count : IO.Ref Nat
  deriving Nonempty

/-- Histogram: distribution of values -/
structure Histogram where
  buckets : List HistogramBucket
  sum : IO.Ref Float
  count : IO.Ref Nat
  deriving Nonempty

/-! ## Metric Collection -/

/-- One mapped node as the operator's committed map has it (EV-15). -/
structure NodeRoleSample where
  pod : String
  partition : Int
  role : String
  state : String
  deriving Repr, BEq

/-- All operator metrics -/
structure OperatorMetrics where
  -- Histogram: reconcile loop duration in seconds
  reconcileDuration : Histogram

  -- Gauge: current node map version
  nodeMapVersion : Gauge

  -- Counter: total dead nodes detected
  deadNodesDetected : Counter

  -- Counter: total topology broadcasts sent
  topologyBroadcasts : Counter

  -- Gauges: node counts by role and state
  masterActiveCount : Gauge
  masterPrepareCount : Gauge
  slaveActiveCount : Gauge
  slavePrepareCount : Gauge
  proxyCount : Gauge

  -- Gauge: nodes stuck in Prepare beyond the watchdog threshold. Alert-only:
  -- the operator never auto-demotes a reconstructing node (large datasets
  -- legitimately reconstruct for hours), so this gauge is the signal for a
  -- human to investigate a stalled reconstruction.
  prepareStuckCount : Gauge

  -- Gauge: nodes whose POD IS PRESENT but which stopped being Ready long
  -- enough to be treated as dead (flared segfaulted or wedged). Pod
  -- existence used to be the operator's only liveness signal, so these were
  -- invisible AND undetected — a crashed master got no failover. Page on it:
  -- unlike a vanished pod (rescheduling, routine) a live pod that stops
  -- serving means the process itself is broken.
  unhealthyNodes : Gauge

  -- Gauge: nodes sitting Down while their pod is present. A Down node only
  -- leaves that state by re-registering (i.e. flared restarting), so this is
  -- the "stuck, needs a pod restart" population; the operator restarts them
  -- itself once every partition has an Active master.
  stuckDownNodes : Gauge

  -- Gauge: nodes the OPERATOR cannot open a TCP connection to, while K8s
  -- still reports their pod Ready. The node is probably serving clients
  -- fine; what is broken is our ability to PUSH topology to it, so it runs
  -- on a stale map (wrong roles) until the path heals. Never fed into dead
  -- detection on purpose — the fault may be on the operator's side, and
  -- failing over a master we merely cannot see is the unsafe action.
  unreachableNodes : Gauge
  -- spec 12 guard: 1 while the operator reaches NONE of the nodes it probes
  -- (its own network or the k8s API is suspect: nothing is marked down)
  noNodeReachable : Gauge
  -- spec 13: nodes whose duplicate master claim is pending / treated as down
  duplicateMasterClaims : Gauge
  duplicateMasterDown : Gauge
  -- Last observed topology, with a 60s freshness bound. Diagnostics only.
  topologyBehindNodes : Gauge
  topologyAheadNodes : Gauge
  topologyUnknownNodes : Gauge

  -- Gauge: the largest master↔slave curr_items gap seen in the last probe,
  -- as a FRACTION of the master's count. Live replication is op-level
  -- proxying with no per-write acknowledgement, so a dropped or refused
  -- replica write leaves the replica quietly behind until it reconstructs;
  -- nothing else compares the two copies at all. A count comparison is
  -- coarse — equal counts do not prove equal CONTENT — but it catches the
  -- magnitude of a real divergence, which is what went unnoticed for 12
  -- days on pf-dev (~10k stale keys on the slave).
  replicaKeyDelta : Gauge

  -- Gauge: CRD partitions with no Active master, counted per partition
  -- index. The older signal for this was cluster-wide arithmetic
  -- (desired_partitions - active_masters), which a stale master sitting at
  -- an out-of-range partition index could offset — masking a genuinely
  -- masterless partition. This counts the partitions themselves.
  masterlessPartitions : Gauge

  -- Counter: replicas the operator sent back through reconstruction because
  -- their master reported dropping writes to them. Live replication has no
  -- per-write acknowledgement, so a replica that missed writes stays quietly
  -- behind until something rebuilds it — this is that something.
  replicaResyncs : Counter

  -- Replica repair ledger (SC-03 / SAF-02, SAF-05; StateMachine/ReplicaRepair).
  -- requested = drop deltas attributed to a replica; started = the demoted
  -- node confirmed the Proxy map and was released to be re-seated (flared
  -- will reconstruct); completed = the node is Slave/Active AND its own
  -- reconstruction_completed counter moved; voided = the destination became
  -- a MASTER while under repair, so its missed writes sit on a primary
  -- (CRITICAL); pending = ledger entries right now (gauge).
  replicaRepairRequested : Counter
  replicaRepairStarted : Counter
  replicaRepairCompleted : Counter
  replicaRepairVoided : Counter
  replicaRepairsPending : Gauge

  -- Gauge: draining masters the drain guard kept because NO promotable
  -- successor exists. CRITICAL: each is a partition that loses its only
  -- data-bearing node when the pod's grace period expires; the operator
  -- cannot recover it (tmpfs reseeds rewind to the last S3 backup). A human
  -- must decide (e.g. trigger a final backup) — page immediately.
  drainNoSuccessor : Gauge

  -- Gauges of the cordon move (StateMachine/NodeMove.lean): pods on cordoned
  -- nodes that could not be moved (under nodeReplacement.minCopies, no
  -- successor) — alert FlareCordonMoveBlocked; 1 while a move holds because
  -- the client Service still reaches the pod after its bound, or a handover
  -- keeps aborting — alert FlareCordonMoveHeld; the number of unfinished moves;
  -- the number of moves past their phase deadline — alert FlareCordonMoveStuck.
  cordonMoveBlocked : Gauge
  cordonMoveHeld : Gauge
  cordonMovesActive : Gauge
  cordonMovesStuck : Gauge
  -- seconds the running move has waited in `unserved` (0 when none waits),
  -- and how long the most recently released move waited there: the client
  -- Service leaving the pod and its client connections closing
  cordonMoveUnservedSeconds : Gauge
  cordonMoveLastUnservedSeconds : Gauge
  -- 1 while the cluster's layout cannot take a cordon move (a zone with a
  -- flared pod and no spare node, or a volume that cannot be re-created):
  -- the FlareCluster condition NodeReplacementReady is False — alert
  -- FlareNodeReplacementNotReady. Also: moves whose recreated pod is
  -- Unschedulable or whose new volume failed to provision — alert
  -- FlareCordonMoveCannotPlace.
  nodeReplacementNotReady : Gauge
  cordonMoveCannotPlace : Gauge
  -- node-aware placement (StateMachine/Placement; condition PlacementSpread,
  -- alert FlarePlacementNotSpread): partitions with two or more copies on one
  -- node, and nodes holding two or more masters. Read-only detection.
  placementCopiesShareNode : Gauge
  placementMastersShareNode : Gauge
  -- capacity reservation of a cordon move (StateMachine/CordonReservation.lean,
  -- design-cordon-reservation §11): reservation pods alive, the age of the
  -- oldest one still waiting for a node, records held (timeout / exhausted /
  -- refused), steals, request units in the window; and the placement check of
  -- the recreated pod before `released`: unverified by reason, rejected, violation
  cordonReservations : Gauge
  cordonReservationWaitingSeconds : Gauge
  cordonReservationHeld : Gauge
  cordonReservationSteals : Gauge
  cordonReservationRequests : Gauge
  placementUnverifiedTemplate : Gauge
  placementUnverifiedRevision : Gauge
  placementUnverifiedKind : Gauge
  placementRejected : Gauge
  placementViolation : Gauge

  -- Gauge: 1 while the blast-radius circuit breaker is tripped (the FSM's
  -- last pass ended in EmergencyPaused), else 0. Page on this: it means a
  -- suspected AZ-scale outage with automatic failover intentionally halted.
  circuitBreakerTripped : Gauge

  -- Gauge: 1 while a leader holds the Lease but waits, without exiting, for
  -- the first-build approval of a new cluster (node map absent, past not
  -- observable, no approval annotation); 0 otherwise. Exposed from the
  -- metrics server, which already runs before the node-map decision.
  firstBuildWaiting : Gauge

  -- Gauge: partitions requested by the CRD. Lets alerting compare
  -- masters(active) against the DESIRED count instead of a hardcoded one.
  partitionsDesired : Gauge

  -- Cluster-replication (Blue/Green migration) observability, so the phase is
  -- visible from Grafana Cloud and the user can watch it to decide when to
  -- advance the mode / cut over. Numeric encodings (see HELP in exportMetrics):
  --   migrationPhase   applied:  0=none 1=dumping   2=forwarding
  --   migrationDesired declared: 0=none 1=duplicate 2=forward
  -- A gap between them (e.g. desired=2 forward while phase=1 dumping) means the
  -- operator is still applying / the new mode hasn't propagated yet.
  migrationPhase : Gauge
  migrationDesired : Gauge

  -- EV-15 (role-aware observation): one sample per mapped node, labelled
  -- with its pod, partition, role and state, so a dashboard can join the
  -- operator's view of WHO is master/slave with each pod's own flared
  -- metrics (flare_node_repl_follow_lag, ...) instead of inferring it from
  -- cluster-wide counts. Set from the committed map every reconcile.
  nodeRoles : IO.Ref (List NodeRoleSample)

  -- Counter: cluster-replication migrations aborted because a partition master
  -- changed (failover/promotion) mid-migration. The operator NEVER blocks
  -- source-cluster failover; it fail-safe aborts the migration instead (a
  -- master change mid-dump/forward would leave the target inconsistent). Alert
  -- on any increase: the migration must be restarted after the cluster settles.
  migrationAborted : Counter

  -- NOTE: per-pod flared stats are NOT re-exported here anymore. Each flared
  -- serves its own /metrics natively (scraped by a PodMonitor), so data-plane
  -- observability shares the pod's fault domain — an operator outage no longer
  -- blanks every node's series at once, which used to make a collector failure
  -- indistinguishable from a real outage during triage.

  deriving Nonempty

/-! ## Initialization -/

/-- Create histogram with standard buckets for duration -/
def createDurationHistogram : IO Histogram := do
  let buckets ← [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0].mapM fun le => do
    let count ← IO.mkRef 0
    return { le := le, count := count }
  let sum ← IO.mkRef 0.0
  let count ← IO.mkRef 0
  return { buckets := buckets, sum := sum, count := count }

/-- Initialize all metrics -/
def initMetrics : IO OperatorMetrics := do
  let reconcileDuration ← createDurationHistogram
  let nodeMapVersion ← IO.mkRef 0.0
  let deadNodesDetected ← IO.mkRef 0
  let topologyBroadcasts ← IO.mkRef 0
  let masterActiveCount ← IO.mkRef 0.0
  let masterPrepareCount ← IO.mkRef 0.0
  let slaveActiveCount ← IO.mkRef 0.0
  let slavePrepareCount ← IO.mkRef 0.0
  let proxyCount ← IO.mkRef 0.0
  let prepareStuckCount ← IO.mkRef 0.0
  let unhealthyNodes ← IO.mkRef 0.0
  let stuckDownNodes ← IO.mkRef 0.0
  let unreachableNodes ← IO.mkRef 0.0
  let noNodeReachable ← IO.mkRef 0.0
  let duplicateMasterClaims ← IO.mkRef 0.0
  let duplicateMasterDown ← IO.mkRef 0.0
  let nodeRoles ← IO.mkRef ([] : List NodeRoleSample)
  let topologyBehindNodes ← IO.mkRef 0.0
  let topologyAheadNodes ← IO.mkRef 0.0
  let topologyUnknownNodes ← IO.mkRef 0.0
  let replicaKeyDelta ← IO.mkRef 0.0
  let masterlessPartitions ← IO.mkRef 0.0
  let replicaResyncs ← IO.mkRef 0
  let replicaRepairRequested ← IO.mkRef 0
  let replicaRepairStarted ← IO.mkRef 0
  let replicaRepairCompleted ← IO.mkRef 0
  let replicaRepairVoided ← IO.mkRef 0
  let replicaRepairsPending ← IO.mkRef 0.0
  let drainNoSuccessor ← IO.mkRef 0.0
  let cordonMoveBlocked ← IO.mkRef 0.0
  let cordonMoveHeld ← IO.mkRef 0.0
  let cordonMovesActive ← IO.mkRef 0.0
  let cordonMovesStuck ← IO.mkRef 0.0
  let cordonMoveUnservedSeconds ← IO.mkRef 0.0
  let cordonMoveLastUnservedSeconds ← IO.mkRef 0.0
  let nodeReplacementNotReady ← IO.mkRef 0.0
  let cordonMoveCannotPlace ← IO.mkRef 0.0
  let placementCopiesShareNode ← IO.mkRef 0.0
  let placementMastersShareNode ← IO.mkRef 0.0
  let cordonReservations ← IO.mkRef 0.0
  let cordonReservationWaitingSeconds ← IO.mkRef 0.0
  let cordonReservationHeld ← IO.mkRef 0.0
  let cordonReservationSteals ← IO.mkRef 0.0
  let cordonReservationRequests ← IO.mkRef 0.0
  let placementUnverifiedTemplate ← IO.mkRef 0.0
  let placementUnverifiedRevision ← IO.mkRef 0.0
  let placementUnverifiedKind ← IO.mkRef 0.0
  let placementRejected ← IO.mkRef 0.0
  let placementViolation ← IO.mkRef 0.0
  let circuitBreakerTripped ← IO.mkRef 0.0
  let firstBuildWaiting ← IO.mkRef 0.0
  let partitionsDesired ← IO.mkRef 0.0
  let migrationPhase ← IO.mkRef 0.0
  let migrationDesired ← IO.mkRef 0.0
  let migrationAborted ← IO.mkRef 0

  return {
    reconcileDuration := reconcileDuration
    nodeMapVersion := { value := nodeMapVersion }
    deadNodesDetected := { value := deadNodesDetected }
    topologyBroadcasts := { value := topologyBroadcasts }
    masterActiveCount := { value := masterActiveCount }
    masterPrepareCount := { value := masterPrepareCount }
    slaveActiveCount := { value := slaveActiveCount }
    slavePrepareCount := { value := slavePrepareCount }
    proxyCount := { value := proxyCount }
    prepareStuckCount := { value := prepareStuckCount }
    unhealthyNodes := { value := unhealthyNodes }
    stuckDownNodes := { value := stuckDownNodes }
    unreachableNodes := { value := unreachableNodes }
    noNodeReachable := { value := noNodeReachable }
    duplicateMasterClaims := { value := duplicateMasterClaims }
    duplicateMasterDown := { value := duplicateMasterDown }
    topologyBehindNodes := { value := topologyBehindNodes }
    topologyAheadNodes := { value := topologyAheadNodes }
    topologyUnknownNodes := { value := topologyUnknownNodes }
    replicaKeyDelta := { value := replicaKeyDelta }
    masterlessPartitions := { value := masterlessPartitions }
    replicaResyncs := { value := replicaResyncs }
    replicaRepairRequested := { value := replicaRepairRequested }
    replicaRepairStarted := { value := replicaRepairStarted }
    replicaRepairCompleted := { value := replicaRepairCompleted }
    replicaRepairVoided := { value := replicaRepairVoided }
    replicaRepairsPending := { value := replicaRepairsPending }
    drainNoSuccessor := { value := drainNoSuccessor }
    cordonMoveBlocked := { value := cordonMoveBlocked }
    cordonMoveHeld := { value := cordonMoveHeld }
    cordonMovesActive := { value := cordonMovesActive }
    cordonMovesStuck := { value := cordonMovesStuck }
    cordonMoveUnservedSeconds := { value := cordonMoveUnservedSeconds }
    cordonMoveLastUnservedSeconds := { value := cordonMoveLastUnservedSeconds }
    nodeReplacementNotReady := { value := nodeReplacementNotReady }
    cordonMoveCannotPlace := { value := cordonMoveCannotPlace }
    placementCopiesShareNode := { value := placementCopiesShareNode }
    placementMastersShareNode := { value := placementMastersShareNode }
    cordonReservations := { value := cordonReservations }
    cordonReservationWaitingSeconds := { value := cordonReservationWaitingSeconds }
    cordonReservationHeld := { value := cordonReservationHeld }
    cordonReservationSteals := { value := cordonReservationSteals }
    cordonReservationRequests := { value := cordonReservationRequests }
    placementUnverifiedTemplate := { value := placementUnverifiedTemplate }
    placementUnverifiedRevision := { value := placementUnverifiedRevision }
    placementUnverifiedKind := { value := placementUnverifiedKind }
    placementRejected := { value := placementRejected }
    placementViolation := { value := placementViolation }
    circuitBreakerTripped := { value := circuitBreakerTripped }
    firstBuildWaiting := { value := firstBuildWaiting }
    partitionsDesired := { value := partitionsDesired }
    migrationPhase := { value := migrationPhase }
    migrationDesired := { value := migrationDesired }
    migrationAborted := { value := migrationAborted }
    nodeRoles := nodeRoles
  }

/-! ## Metric Update Functions -/

/-- Increment counter -/
def Counter.inc (c : Counter) : IO Unit := do
  c.value.modify (· + 1)

/-- Set gauge value -/
def Gauge.set (g : Gauge) (val : Float) : IO Unit := do
  g.value.set val

/-- Observe histogram value (e.g., duration) -/
def Histogram.observe (h : Histogram) (val : Float) : IO Unit := do
  -- Update sum and count
  h.sum.modify (· + val)
  h.count.modify (· + 1)

  -- Update buckets
  for bucket in h.buckets do
    if val <= bucket.le then
      bucket.count.modify (· + 1)

/-- Record reconcile duration -/
def recordReconcileDuration (metrics : OperatorMetrics) (durationSeconds : Float) : IO Unit := do
  metrics.reconcileDuration.observe durationSeconds

/-- Update node map version -/
def updateNodeMapVersion (metrics : OperatorMetrics) (version : Nat) : IO Unit := do
  metrics.nodeMapVersion.set version.toFloat

/-- Increment dead nodes counter -/
def recordDeadNode (metrics : OperatorMetrics) : IO Unit := do
  metrics.deadNodesDetected.inc

/-- Increment topology broadcast counter -/
def recordTopologyBroadcast (metrics : OperatorMetrics) : IO Unit := do
  metrics.topologyBroadcasts.inc

/-- Update node counts from cluster state -/
private def roleName : FlareRole → String
  | .Master => "master"
  | .Slave => "slave"
  | .Proxy => "proxy"

private def stateName : FlareState → String
  | .Active => "active"
  | .Prepare => "prepare"
  | .Down => "down"
  | .Ready => "ready"

/-- EV-15: the committed map as one sample per node. The pod name is the
    first label of the node's FQDN, matching the `pod` label a PodMonitor
    attaches to that pod's own flared metrics. -/
def nodeRoleSamples (state : FlareClusterState) : List NodeRoleSample :=
  state.nodeMap.map fun (key, n) =>
    { pod := (key.splitOn ".").headD key, partition := n.partition,
      role := roleName n.role, state := stateName n.state }

/-- Exposition lines for the role samples (value 1 each). -/
def formatNodeRoles (labels : String) (samples : List NodeRoleSample) : String :=
  String.join (samples.map fun r =>
    s!"flare_operator_node_role\{{labels},pod=\"{r.pod}\",partition=\"{r.partition}\",role=\"{r.role}\",state=\"{r.state}\"} 1\n")

def updateNodeCounts (metrics : OperatorMetrics) (state : FlareClusterState) : IO Unit := do
  let nodes := state.nodeMap.map Prod.snd

  let masterActive := nodes.filter (fun n => n.role == FlareRole.Master && n.state == FlareState.Active)
  let masterPrepare := nodes.filter (fun n => n.role == FlareRole.Master && (n.state == FlareState.Prepare || n.state == FlareState.Ready))
  let slaveActive := nodes.filter (fun n => n.role == FlareRole.Slave && n.state == FlareState.Active)
  let slavePrepare := nodes.filter (fun n => n.role == FlareRole.Slave && (n.state == FlareState.Prepare || n.state == FlareState.Ready))
  let proxy := nodes.filter (fun n => n.role == FlareRole.Proxy)

  metrics.masterActiveCount.set masterActive.length.toFloat
  metrics.masterPrepareCount.set masterPrepare.length.toFloat
  metrics.slaveActiveCount.set slaveActive.length.toFloat
  metrics.slavePrepareCount.set slavePrepare.length.toFloat
  metrics.proxyCount.set proxy.length.toFloat
  metrics.nodeRoles.set (nodeRoleSamples state)

/-- Set the cluster-replication phase/desired gauges. Callers pass the numeric
    encodings (phase: 0=none 1=dumping 2=forwarding; desired: 0=none 1=duplicate
    2=forward) computed where the MigrationPhase / spec are in scope, so this
    module needs no dependency on those types. -/
def updateMigrationMetrics (metrics : OperatorMetrics) (phaseNum desiredNum : Float) : IO Unit := do
  metrics.migrationPhase.set phaseNum
  metrics.migrationDesired.set desiredNum

/-! ## Prometheus Text Format Export -/

/-- Format counter in Prometheus text format -/
def formatCounter (name : String) (labels : String) (value : Nat) : String :=
  name ++ "{" ++ labels ++ "} " ++ toString value ++ "\n"

/-- Format gauge in Prometheus text format -/
def formatGauge (name : String) (labels : String) (value : Float) : String :=
  name ++ "{" ++ labels ++ "} " ++ toString value ++ "\n"

/-- Format histogram in Prometheus text format -/
def formatHistogram (name : String) (labels : String) (h : Histogram) : IO String := do
  let mut output := ""

  -- Buckets
  for bucket in h.buckets do
    let count ← bucket.count.get
    let bucketLabels := if labels.isEmpty
      then s!"le=\"{bucket.le}\""
      else labels ++ ",le=\"" ++ toString bucket.le ++ "\""
    output := output ++ name ++ "_bucket{" ++ bucketLabels ++ "} " ++ toString count ++ "\n"

  -- +Inf bucket
  let totalCount ← h.count.get
  let infLabels := if labels.isEmpty
    then "le=\"+Inf\""
    else labels ++ ",le=\"+Inf\""
  output := output ++ name ++ "_bucket{" ++ infLabels ++ "} " ++ toString totalCount ++ "\n"

  -- Sum
  let sum ← h.sum.get
  output := output ++ name ++ "_sum{" ++ labels ++ "} " ++ toString sum ++ "\n"

  -- Count
  output := output ++ name ++ "_count{" ++ labels ++ "} " ++ toString totalCount ++ "\n"

  return output

set_option maxRecDepth 4096 in
/-- Export all metrics in Prometheus text format -/
def exportMetrics (metrics : OperatorMetrics) (clusterName : String) : IO String := do
  let labels := "cluster=\"" ++ clusterName ++ "\""
  let mut output := ""

  -- Reconcile duration (histogram)
  output := output ++ "# HELP flare_operator_reconcile_duration_seconds Reconcile loop duration in seconds\n"
  output := output ++ "# TYPE flare_operator_reconcile_duration_seconds histogram\n"
  let histData ← formatHistogram "flare_operator_reconcile_duration_seconds" labels metrics.reconcileDuration
  output := output ++ histData

  -- Node map version (gauge)
  output := output ++ "# HELP flare_operator_node_map_version Current node map version\n"
  output := output ++ "# TYPE flare_operator_node_map_version gauge\n"
  let version ← metrics.nodeMapVersion.value.get
  output := output ++ formatGauge "flare_operator_node_map_version" labels version

  -- Dead nodes detected (counter)
  output := output ++ "# HELP flare_operator_dead_nodes_detected_total Total dead nodes detected\n"
  output := output ++ "# TYPE flare_operator_dead_nodes_detected_total counter\n"
  let deadNodes ← metrics.deadNodesDetected.value.get
  output := output ++ formatCounter "flare_operator_dead_nodes_detected_total" labels deadNodes

  -- Topology broadcasts (counter)
  output := output ++ "# HELP flare_operator_topology_broadcasts_total Total topology broadcasts sent\n"
  output := output ++ "# TYPE flare_operator_topology_broadcasts_total counter\n"
  let broadcasts ← metrics.topologyBroadcasts.value.get
  output := output ++ formatCounter "flare_operator_topology_broadcasts_total" labels broadcasts

  -- Node counts by role and state (gauges)
  output := output ++ "# HELP flare_operator_nodes_total Number of nodes by role and state\n"
  output := output ++ "# TYPE flare_operator_nodes_total gauge\n"

  let masterActive ← metrics.masterActiveCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_total" (labels ++ ",role=\"master\",state=\"active\"") masterActive

  let masterPrepare ← metrics.masterPrepareCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_total" (labels ++ ",role=\"master\",state=\"prepare\"") masterPrepare

  let slaveActive ← metrics.slaveActiveCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_total" (labels ++ ",role=\"slave\",state=\"active\"") slaveActive

  let slavePrepare ← metrics.slavePrepareCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_total" (labels ++ ",role=\"slave\",state=\"prepare\"") slavePrepare

  let proxy ← metrics.proxyCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_total" (labels ++ ",role=\"proxy\",state=\"active\"") proxy

  -- Prepare-stuck watchdog (gauge)
  output := output ++ "# HELP flare_operator_nodes_prepare_stuck Nodes in Prepare longer than the watchdog threshold\n"
  output := output ++ "# TYPE flare_operator_nodes_prepare_stuck gauge\n"
  let prepareStuck ← metrics.prepareStuckCount.value.get
  output := output ++ formatGauge "flare_operator_nodes_prepare_stuck" labels prepareStuck

  -- Unhealthy nodes: pod present but not serving (gauge, CRITICAL)
  output := output ++ "# HELP flare_operator_nodes_unhealthy Nodes whose pod is present but stopped being Ready long enough to be treated as dead (flared crashed or wedged)\n"
  output := output ++ "# TYPE flare_operator_nodes_unhealthy gauge\n"
  let unhealthy ← metrics.unhealthyNodes.value.get
  output := output ++ formatGauge "flare_operator_nodes_unhealthy" labels unhealthy

  -- Stuck Down nodes: Down but their pod is alive (gauge)
  output := output ++ "# HELP flare_operator_nodes_down_stuck Nodes sitting Down while their pod is present (only a flared restart clears Down)\n"
  output := output ++ "# TYPE flare_operator_nodes_down_stuck gauge\n"
  let stuckDown ← metrics.stuckDownNodes.value.get
  output := output ++ formatGauge "flare_operator_nodes_down_stuck" labels stuckDown

  -- Nodes unreachable from the operator (gauge)
  output := output ++ "# HELP flare_operator_nodes_unreachable Ready nodes the operator cannot open a TCP connection to (topology pushes are not landing; the node runs on a stale map)\n"
  output := output ++ "# TYPE flare_operator_nodes_unreachable gauge\n"
  let unreachable ← metrics.unreachableNodes.value.get
  output := output ++ formatGauge "flare_operator_nodes_unreachable" labels unreachable

  -- spec 12 guard: no probed node reachable (gauge 0/1)
  output := output ++ "# HELP flare_operator_no_node_reachable 1 while the operator reaches none of the flare nodes it probes: its own network or the k8s API is suspect, so no node is marked down and no master promoted (spec 12)\n"
  output := output ++ "# TYPE flare_operator_no_node_reachable gauge\n"
  output := output ++ formatGauge "flare_operator_no_node_reachable" labels (← metrics.noNodeReachable.value.get)

  -- spec 13: duplicate master claims (gauges)
  output := output ++ "# HELP flare_operator_duplicate_master_claims Nodes claiming a master the committed node map gives to another node (pending: down if the claim still stands after 15 s)\n"
  output := output ++ "# TYPE flare_operator_duplicate_master_claims gauge\n"
  output := output ++ formatGauge "flare_operator_duplicate_master_claims" labels (← metrics.duplicateMasterClaims.value.get)
  output := output ++ "# HELP flare_operator_duplicate_master_down Nodes treated as down for a duplicate master claim, until restarted\n"
  output := output ++ "# TYPE flare_operator_duplicate_master_down gauge\n"
  output := output ++ formatGauge "flare_operator_duplicate_master_down" labels (← metrics.duplicateMasterDown.value.get)

  for (name, help, gauge) in [
      ("flare_operator_topology_observed_behind_nodes", "Mapped nodes last observed below committed topology version within 60s", metrics.topologyBehindNodes),
      ("flare_operator_topology_observed_ahead_nodes", "Mapped nodes last observed above committed topology version within 60s; authority mismatch", metrics.topologyAheadNodes),
      ("flare_operator_topology_unknown_nodes", "Mapped nodes with absent invalid or older-than-60s topology feedback; not a dead-node count", metrics.topologyUnknownNodes)] do
    output := output ++ s!"# HELP {name} {help}\n# TYPE {name} gauge\n"
    output := output ++ formatGauge name labels (← gauge.value.get)

  -- EV-15: who is master/slave per node, from the committed map
  output := output ++ "# HELP flare_operator_node_role Mapped node by pod, partition, role and state in the operator's committed map (1 per node); join with the pod's flared metrics\n"
  output := output ++ "# TYPE flare_operator_node_role gauge\n"
  output := output ++ formatNodeRoles labels (← metrics.nodeRoles.get)

  -- Replica divergence: |master - slave| / master from the last probe (gauge)
  output := output ++ "# HELP flare_operator_replica_key_delta Largest master-to-slave curr_items gap as a fraction of the master's count (coarse divergence signal; equal counts do not prove equal content)\n"
  output := output ++ "# TYPE flare_operator_replica_key_delta gauge\n"
  let keyDelta ← metrics.replicaKeyDelta.value.get
  output := output ++ formatGauge "flare_operator_replica_key_delta" labels keyDelta

  -- Masterless partitions, counted per partition index (gauge, CRITICAL)
  output := output ++ "# HELP flare_operator_partitions_masterless CRD partitions with no Active master (per-partition; not cluster-wide arithmetic that a stale out-of-range master can offset)\n"
  output := output ++ "# TYPE flare_operator_partitions_masterless gauge\n"
  let masterless ← metrics.masterlessPartitions.value.get
  output := output ++ formatGauge "flare_operator_partitions_masterless" labels masterless

  -- Replica resyncs triggered by dropped proxy writes (counter)
  output := output ++ "# HELP flare_operator_replica_resyncs_total Replicas sent back through reconstruction after their master reported dropping writes to them\n"
  output := output ++ "# TYPE flare_operator_replica_resyncs_total counter\n"
  let resyncs ← metrics.replicaResyncs.value.get
  output := output ++ formatCounter "flare_operator_replica_resyncs_total" labels resyncs

  -- Replica repair ledger (SC-03)
  output := output ++ "# HELP flare_operator_replica_repair_requested_total Replica repair requests: drop deltas a master attributed to a replica\n"
  output := output ++ "# TYPE flare_operator_replica_repair_requested_total counter\n"
  output := output ++ formatCounter "flare_operator_replica_repair_requested_total" labels (← metrics.replicaRepairRequested.value.get)
  output := output ++ "# HELP flare_operator_replica_repair_started_total Replica repairs whose demoted node confirmed the Proxy map and was released to re-seat (reconstruction follows)\n"
  output := output ++ "# TYPE flare_operator_replica_repair_started_total counter\n"
  output := output ++ formatCounter "flare_operator_replica_repair_started_total" labels (← metrics.replicaRepairStarted.value.get)
  output := output ++ "# HELP flare_operator_replica_repair_completed_total Replica repairs completed: node Slave/Active with its own reconstruction_completed counter moved\n"
  output := output ++ "# TYPE flare_operator_replica_repair_completed_total counter\n"
  output := output ++ formatCounter "flare_operator_replica_repair_completed_total" labels (← metrics.replicaRepairCompleted.value.get)
  output := output ++ "# HELP flare_operator_replica_repair_voided_total Replica repairs voided because the destination became a master (its missed writes are on a primary)\n"
  output := output ++ "# TYPE flare_operator_replica_repair_voided_total counter\n"
  output := output ++ formatCounter "flare_operator_replica_repair_voided_total" labels (← metrics.replicaRepairVoided.value.get)
  output := output ++ "# HELP flare_operator_prewarm_stop_unconfirmed_total Successor prewarms whose stop was not confirmed within the bound before V1\n"
  output := output ++ "# TYPE flare_operator_prewarm_stop_unconfirmed_total counter\n"
  output := output ++ formatCounter "flare_operator_prewarm_stop_unconfirmed_total" labels (← prewarmStopUnconfirmedRef.get)
  output := output ++ "# HELP flare_operator_handover_pre_unconfirmed_held Aborted handovers holding their old master: the successor's pre forwards to it were never proven harmless; no promotion path takes it and rolling stops (a person decides)\n"
  output := output ++ "# TYPE flare_operator_handover_pre_unconfirmed_held gauge\n"
  output := output ++ formatGauge "flare_operator_handover_pre_unconfirmed_held" labels (Float.ofNat (← handoverPreBlockedRef.get))
  output := output ++ "# HELP flare_operator_prewarm_total Successor prewarms that ended, by result: warmed (bytes read > 0) or not warmed with the reason nothing was read\n"
  output := output ++ "# TYPE flare_operator_prewarm_total counter\n"
  for (reason, n) in (← prewarmOutcomeRef.get) do
    output := output ++ formatCounter "flare_operator_prewarm_total" (labels ++ ",result=\"" ++ (if reason == "warmed" then "warmed" else "not_warmed") ++ "\",reason=\"" ++ reason ++ "\"") n
  output := output ++ "# HELP flare_operator_replica_repairs_pending Replica repair ledger entries not yet completed\n"
  output := output ++ "# TYPE flare_operator_replica_repairs_pending gauge\n"
  output := output ++ formatGauge "flare_operator_replica_repairs_pending" labels (← metrics.replicaRepairsPending.value.get)

  -- Drain-no-successor (gauge, CRITICAL)
  output := output ++ "# HELP flare_operator_drain_no_successor Draining masters with no promotable successor (partition loses its only data-bearing node at grace expiry)\n"
  output := output ++ "# TYPE flare_operator_drain_no_successor gauge\n"
  let drainNoSucc ← metrics.drainNoSuccessor.value.get
  output := output ++ formatGauge "flare_operator_drain_no_successor" labels drainNoSucc

  -- Cordon move (gauges)
  output := output ++ "# HELP flare_operator_cordon_move_blocked Pods on cordoned nodes that cannot be moved now (fewer real copies than nodeReplacement.minCopies, or no successor); their eviction stays held\n"
  output := output ++ "# TYPE flare_operator_cordon_move_blocked gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_blocked" labels (← metrics.cordonMoveBlocked.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_held Cordon moves held as a proxy: the client Service still reaches the pod after the bound, or the handover keeps aborting (nothing is deleted)\n"
  output := output ++ "# TYPE flare_operator_cordon_move_held gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_held" labels (← metrics.cordonMoveHeld.value.get)
  output := output ++ "# HELP flare_operator_cordon_moves_active Cordon moves not finished\n"
  output := output ++ "# TYPE flare_operator_cordon_moves_active gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_moves_active" labels (← metrics.cordonMovesActive.value.get)
  output := output ++ "# HELP flare_operator_cordon_moves_stuck Cordon moves past their phase deadline (unserved: nodeReplacement.unservedTimeoutSeconds; deleted/resyncing: resyncTimeoutSeconds); no longer the running move, never released\n"
  output := output ++ "# TYPE flare_operator_cordon_moves_stuck gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_moves_stuck" labels (← metrics.cordonMovesStuck.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_unserved_seconds Seconds the running cordon move has waited in unserved (the client Service leaving the pod and its client connections closing; an idle persistent client keeps one open up to flared's client idle timeout); 0 when no move waits\n"
  output := output ++ "# TYPE flare_operator_cordon_move_unserved_seconds gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_unserved_seconds" labels (← metrics.cordonMoveUnservedSeconds.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_last_unserved_seconds Seconds the most recently released cordon move waited in unserved\n"
  output := output ++ "# TYPE flare_operator_cordon_move_last_unserved_seconds gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_last_unserved_seconds" labels (← metrics.cordonMoveLastUnservedSeconds.value.get)

  output := output ++ "# HELP flare_operator_node_replacement_not_ready 1 while the cluster layout cannot take a cordon move (condition NodeReplacementReady False: no spare node in a zone, or a volume that cannot be re-created)\n"
  output := output ++ "# TYPE flare_operator_node_replacement_not_ready gauge\n"
  output := output ++ formatGauge "flare_operator_node_replacement_not_ready" labels (← metrics.nodeReplacementNotReady.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_cannot_place Cordon moves whose recreated pod is Unschedulable or whose new volume failed to provision\n"
  output := output ++ "# TYPE flare_operator_cordon_move_cannot_place gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_cannot_place" labels (← metrics.cordonMoveCannotPlace.value.get)
  output := output ++ "# HELP flare_operator_placement_copies_share_node Partitions with two or more copies on one Kubernetes node (condition PlacementSpread False; read-only detection)\n"
  output := output ++ "# TYPE flare_operator_placement_copies_share_node gauge\n"
  output := output ++ "# HELP flare_operator_cordon_reservations Capacity reservations in a live phase (requested, waiting, bound, handoff)\n"
  output := output ++ "# TYPE flare_operator_cordon_reservations gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_reservations" labels (← metrics.cordonReservations.value.get)
  output := output ++ "# HELP flare_operator_cordon_reservation_waiting_seconds Age of the oldest reservation waiting for the autoscaler's node\n"
  output := output ++ "# TYPE flare_operator_cordon_reservation_waiting_seconds gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_reservation_waiting_seconds" labels (← metrics.cordonReservationWaitingSeconds.value.get)
  output := output ++ "# HELP flare_operator_cordon_reservation_held Reservation records held: timed out, attempts exhausted or refused (alert FlareCordonReservationTimeout)\n"
  output := output ++ "# TYPE flare_operator_cordon_reservation_held gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_reservation_held" labels (← metrics.cordonReservationHeld.value.get)
  output := output ++ "# HELP flare_operator_cordon_reservation_steals Recreated pods still Unschedulable after the reservation's room was handed over (this process)\n"
  output := output ++ "# TYPE flare_operator_cordon_reservation_steals gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_reservation_steals" labels (← metrics.cordonReservationSteals.value.get)
  output := output ++ "# HELP flare_operator_cordon_reservation_requests Reservation request units consumed in the current window (cap: maxRequestsPerWindow)\n"
  output := output ++ "# TYPE flare_operator_cordon_reservation_requests gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_reservation_requests" labels (← metrics.cordonReservationRequests.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_placement_unverified Cordon moves kept because the placement of the recreated pod could not be verified (by reason)\n"
  output := output ++ "# TYPE flare_operator_cordon_move_placement_unverified gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_placement_unverified" (labels ++ ",reason=\"template-unreadable\"") (← metrics.placementUnverifiedTemplate.value.get)
  output := output ++ formatGauge "flare_operator_cordon_move_placement_unverified" (labels ++ ",reason=\"revision-unknown\"") (← metrics.placementUnverifiedRevision.value.get)
  output := output ++ formatGauge "flare_operator_cordon_move_placement_unverified" (labels ++ ",reason=\"kind-not-modelled\"") (← metrics.placementUnverifiedKind.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_placement_rejected Cordon moves kept because a modelled constraint refuses the recreated pod on the candidate node\n"
  output := output ++ "# TYPE flare_operator_cordon_move_placement_rejected gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_placement_rejected" labels (← metrics.placementRejected.value.get)
  output := output ++ "# HELP flare_operator_cordon_move_placement_violation Recreated pods bound in violation of a constraint after the reservation was collected\n"
  output := output ++ "# TYPE flare_operator_cordon_move_placement_violation gauge\n"
  output := output ++ formatGauge "flare_operator_cordon_move_placement_violation" labels (← metrics.placementViolation.value.get)
  output := output ++ formatGauge "flare_operator_placement_copies_share_node" labels (← metrics.placementCopiesShareNode.value.get)
  output := output ++ "# HELP flare_operator_placement_masters_share_node Kubernetes nodes holding two or more masters (condition PlacementSpread False; read-only detection)\n"
  output := output ++ "# TYPE flare_operator_placement_masters_share_node gauge\n"
  output := output ++ formatGauge "flare_operator_placement_masters_share_node" labels (← metrics.placementMastersShareNode.value.get)

  -- Circuit breaker state (gauge)
  output := output ++ "# HELP flare_operator_circuit_breaker_tripped 1 while failover is paused by the blast-radius breaker\n"
  output := output ++ "# TYPE flare_operator_circuit_breaker_tripped gauge\n"
  let tripped ← metrics.circuitBreakerTripped.value.get
  output := output ++ formatGauge "flare_operator_circuit_breaker_tripped" labels tripped

  output := output ++ "# HELP flare_operator_first_build_waiting 1 while the leader waits for the first-build approval annotation of a new cluster (no restart, no index server); alert if it stays 1 longer than expected\n"
  output := output ++ "# TYPE flare_operator_first_build_waiting gauge\n"
  output := output ++ formatGauge "flare_operator_first_build_waiting" labels (← metrics.firstBuildWaiting.value.get)

  -- Desired partitions from the CRD (gauge)
  output := output ++ "# HELP flare_operator_partitions_desired Partitions requested by the FlareCluster spec\n"
  output := output ++ "# TYPE flare_operator_partitions_desired gauge\n"
  let desired ← metrics.partitionsDesired.value.get
  output := output ++ formatGauge "flare_operator_partitions_desired" labels desired

  -- Cluster-replication migration (Blue/Green) state.
  output := output ++ "# HELP flare_operator_migration_phase Applied migration phase (0=none 1=dumping 2=forwarding)\n"
  output := output ++ "# TYPE flare_operator_migration_phase gauge\n"
  let migPhase ← metrics.migrationPhase.value.get
  output := output ++ formatGauge "flare_operator_migration_phase" labels migPhase

  output := output ++ "# HELP flare_operator_migration_desired Declared migration mode from spec (0=none 1=duplicate 2=forward)\n"
  output := output ++ "# TYPE flare_operator_migration_desired gauge\n"
  let migDesired ← metrics.migrationDesired.value.get
  output := output ++ formatGauge "flare_operator_migration_desired" labels migDesired

  output := output ++ "# HELP flare_operator_migration_aborted_total Migrations aborted due to a master change mid-migration\n"
  output := output ++ "# TYPE flare_operator_migration_aborted_total counter\n"
  let migAborted ← metrics.migrationAborted.value.get
  output := output ++ formatCounter "flare_operator_migration_aborted_total" labels migAborted

  return output

/-! ## HTTP Server -/

/-- Simple HTTP response -/
structure HttpResponse where
  statusCode : Nat
  statusText : String
  contentType : String
  body : String

/-- Create 200 OK response with metrics -/
def metricsResponse (body : String) : HttpResponse :=
  { statusCode := 200
    statusText := "OK"
    contentType := "text/plain; version=0.0.4"
    body := body }

/-- Create 404 Not Found response -/
def notFoundResponse : HttpResponse :=
  { statusCode := 404
    statusText := "Not Found"
    contentType := "text/plain"
    body := "404 Not Found\n" }

/-- Format HTTP response -/
def formatHttpResponse (resp : HttpResponse) : String :=
  s!"HTTP/1.1 {resp.statusCode} {resp.statusText}\r\n" ++
  s!"Content-Type: {resp.contentType}\r\n" ++
  s!"Content-Length: {resp.body.length}\r\n" ++
  "\r\n" ++
  resp.body

end FlareOperator.Metrics.Prometheus

# Flare Specification

What flare on Kubernetes must do. The numbered requirements below are the
user's; the dates mark when a requirement was added or decided. The sections
after them give the rules that follow from the requirements and say where the
current code stands. Implementation status is as of 2026-11-09
(`feature/lossless-switch` d5703cf); operating procedures are in
[RUNBOOK.md](RUNBOOK.md).

**Normal operation** means the operator, the Kubernetes API and the network
between them and the nodes work. **Abnormal operation** means something
outside the operator's control failed: a node crashed, the network split, the
API cannot be reached.

## Requirements {#requirements}

1. **Every server is a proxy.** A request for another partition, or a write
   that reaches a slave, is forwarded to the right server.
2. **Data is versioned.** A write with a smaller version than the stored one
   is refused. If an abnormal event (a network failure, such as losing the
   Kubernetes API) leaves two masters in one partition, the resulting
   inconsistency is accepted.
3. **Master/slave.** Each partition has one master and its slaves.
4. **Automatic failover.** When a master goes down, a slave becomes master.
   The successor is the slave the operator can reach that holds the newest
   data (2026-10-27). "Newest" means: among the slaves that followed the last
   master, the one that applied the highest position (sequence) from that
   master. Positions in different histories cannot be compared, so a slave
   of another history is a candidate only when no following slave is left
   (confirmed by the user, 2026-10-27).
5. **No downtime in normal operation.** Users can read and write at any time.
6. **No downtime for planned changes.** Replacing or adding servers in normal
   operation causes no downtime.
7. **Data loss is accepted only in abnormal operation.** If a node fails
   suddenly, the writes it had not replicated may be lost. Asynchronous
   replication is enough.
8. **Replication delay.** Between a master and a slave that are close on the
   network, the read delay caused by replication is 0.5 ms or less.
9. **Storage.** RocksDB is the backend, on tmpfs or SSD.
10. **Backup.** RocksDB snapshots and WAL are backed up to S3 continuously,
    about 5 minutes behind, for disaster recovery.
11. **Building a slave.** A slave is built from the master's data: a RocksDB
    snapshot and WAL, or, in the legacy mode, a full dump of keys and values.
12. **An unreachable node goes down.** The operator is what moves a node
    between states, so a node it cannot reach is marked down at once and
    becomes a proxy. If it was a master, a node_map promoting a slave is sent
    as soon as possible; if it was a slave, another slave is built. Whether a
    node is unreachable is decided the way the flare index server on EC2
    decides it (a number of retries with a wait between them).
    **When the operator reaches no node at all**, the cause is taken to be
    the Kubernetes API or the network, and the operator does **nothing**:
    no down, no promotion, only an alert. Nothing is moved while the network
    is suspect (user decision, 2026-10-31).
13. **A duplicate master is resolved.** While the operator and the
    Kubernetes API work, two masters in one partition must not last: one is
    marked down and the partition recovers at once. A node that calls itself
    master but is not the master in the operator's node_map is a problem
    only for clients connected to it directly; the load balancer and the
    other nodes (which hold the correct node_map) do not send to it.
    Inconsistency is not accepted here: every node gets the same node_map,
    so a node that claims master under a node_map version other than the one
    the operator sent is detected and treated as down (user decision,
    2026-10-31).
14. **Web access quality during a switch.** flare serves web services; what
    counts is what one web request sees. A web request takes about 300 ms at
    p50, so a wait of seconds is not normal; the 2 s line below is a
    compromise set after a switch that stalled clients for about 90 s
    (user, 2026-12-11 and 2026-12-15).
    *Measurement.* Every request is timed as the web client sees it, on a new
    connection per request (web clients connect per use): from the start of
    the connect to the complete protocol reply (for a get, the whole value
    and `END`; for a set or delete, the status line). A request that fails is
    timed to its terminal error reply, the close or reset of the connection,
    or the client's own timeout, whichever comes first. get, set and delete
    are measured and judged **per operation**, each against a steady-state
    control of the same load and operation mix with no switch. Reported per
    operation: p50, p95, p99, max, the number of requests over 100 ms, and the
    difference to the control at each of those percentiles.
    *Invariants, apart from latency.*
    - No acknowledged write is lost in a planned switch, with or without a
      fault during it (14a and 14b), and when the switch is aborted.
      Requirement 7 (loss accepted) applies only to failures that are not
      part of a planned switch.
    - Read-after-write: a get that starts after the acknowledgement of a
      write to a key, on a key with no expiry (or before it expires) and with
      no later write or delete of that key by anyone, returns exactly the
      acknowledged value: no false miss, no older value. Test keys are unique
      per writer so that the condition holds.
    - At no time may two servers accept writes for the same partition: at
      most one server applies client writes of a partition as its master
      (requirements 2, 3 and 13).
    a. *Planned switch, healthy* (the operator and the Kubernetes API answer
       normally; no injected fault), for every planned operation (pod delete,
       drain and cordon, rolling update and helm upgrade, operator and
       StatefulSet rolled together), in the switch configuration the
       deployment runs, on PVC and on tmpfs, per operation:
       - hard line: for every valid request (get, set, delete, a get that
         finds no key included) the web client observes its complete
         successful reply within **2 s** of the request start (connect
         included). An error reply, a close or a reset in a healthy planned
         switch fails the operation however soon it comes, and so does any
         request still unanswered at 2 s; only the network exceptions of c are
         kept apart;
       - goal: the switch is as short as the protocol safely allows. A
         request that arrives while the partition has no master waits at most
         the master-absent window, so the window is the added delay to bound.
         Its floor is the serial Kubernetes API round trips inside it (about
         200 ms each in production) plus the flare messages (tens of ms):
         every switch reports the window, the number of serial API calls in
         it and the time of each, and the work is to move API calls out of the
         window where that is safe (user, 2026-12-15: as short as possible;
         what cannot be done safely is not done). The web request's own p50
         (about 300 ms) is the yardstick for what "short" means. p50, p95,
         p99, max and their differences to the control are reported;
       - preparation before the old master stops taking writes (warming the
         successor's page cache, draining the forward backlog) competes for
         the old master's disk, CPU and page cache. While it runs, the old
         master's request time is sampled in 1 s windows. A window counts only
         when it holds at least 100 requests; windows with fewer are merged
         with the following ones (up to 5 s) until they do, and if no valid
         window forms within 5 s the quality is unknown and the preparation is
         stopped. When the p99 of 3 consecutive valid windows exceeds the
         control's p99 by more than 300 ms, or any request exceeds 2 s, the
         preparation is stopped, and the switch (V1) does not start until it
         has stopped.
    b. *Fault during a switch* (a network cut between flare servers, an
       operator stop or leader change, a failed status write, a slow or held
       successor, an API stall; the fault-injection suites of 15): the web
       client observes, within **W = 20 s** of the start of its request
       (connect included), a complete reply or a terminal error (an error
       reply of c, or the close or reset of its connection) — whatever the
       request waits for (a master to appear, a forward, a lock held by a map
       change) and also when the server it reached stops (an operator or
       flared stop). Inside flare the same W is counted from the request's
       arrival at a server — the first byte of the request read from the
       connection (for a kept-open connection, the first byte after the
       previous reply, not the idle time before it) — and bounds every wait
       there: the reads of the rest of the command line, header and body
       (a slow or stalled client included), the dispatch, the wait for a
       master, forwards and locks; no halt other than the documented ones;
       the invariants above hold. (Implementation status: the waits after
       the request is parsed are bounded in PR #245; the reads before and
       during parsing and the `keys` forward are tracked separately.)
    c. The error replies a client may see because of a switch are
       `SERVER_ERROR no partition available` (a write: W ran out),
       `SERVER_ERROR read unavailable` (a read: W ran out; never a miss or an
       older value instead), `SERVER_ERROR request timeout` followed by the
       close of the connection (the request itself did not arrive completely
       within W: nothing of it is applied) and connection errors to a server
       that is gone. *Network exceptions, kept apart from a and
       b:* when the path between the client and the server is cut, flare
       cannot bound what the client sees. A connect that never reaches a
       server, and a request or reply lost on a cut path after the connect,
       both end with the client's own timeout (Tc = 30 s); the server-side
       bound W of b still holds for what reached it.
15. **Verification of 14.** Every switch E2E suite judges each request
    against 14a or 14b, and every suite checks the invariants. A suite is
    judged by 14b only when it injects one of the faults of 14b; the list of
    those suites, with the fault each injects, is kept in one place
    (`faultInjectionSuites`). A new fault scenario is added there with its
    reason; a healthy one never is. A request that only failed because the
    test cut the client's own path is counted under the network exception of
    14c and reported apart. Each verdict names the clause it checks.

## Rules in normal operation {#normal}

Sources: [SAFETY-TODO.md](SAFETY-TODO.md),
[design-authoritative-history.md](design-authoritative-history.md),
[STPA-node-state.md](STPA-node-state.md). SAF-NN refers to the items in
SAFETY-TODO.md.

- **node_map distribution.** Only the current leader sends a node_map, and
  only from settled state; a former leader's stale state is never sent
  (SAF-01). The leader does not send unless its lease is confirmed.
- **node_map versions only increase.** The operator reads the version each
  node applied and resends when a node is behind (SAF-09).
- **A failed forward rebuilds the slave.** When a forward from the master to
  a slave fails, the slave is taken down and rebuilt from the master (WAL
  delta or full dump) (policy of 2026-10-27).
- **Continuous WAL replication.** A slave follows the master's WAL. A change
  that arrives by forward or by WAL is applied by the same rule: only when
  its source sequence is higher; a delete is a tombstone (SAF-10b–d). WAL
  follow fills the gaps of dropped forwards, so fewer rebuilds are needed.
  - Decision of 2026-10-31: off in the first release, on from the next.
  - Status: the chart default is `cluster.rocksdb.replFollowEnabled: true`.
    pf-dev turned it on 2026-11-06 (moc2-k8s #10384).
- **Promotion.** The successor is the reachable slave with the newest data
  (requirement 4). An empty copy or one being rebuilt is never promoted.
- **Copies are kept until replaced — unless they are redundant.** A copy is
  not removed before a copy that replaces it exists (copy retention / copy
  protection). flared sees only its own copy, so on its own it never discards
  one: a rebuild receives the new copy beside the old one and switches when it
  is complete. That needs room for two copies; without it the rebuild parks
  (`rebuild_blocked=no_space`) and keeps the old copy. The one exception is a
  copy the operator calls redundant (next item), which is the default case
  for a slave that is rebuilt while the partition has other healthy copies.
- **A redundant copy is discarded on the operator's word, before the rebuild
  starts** (user decision 2026-11-10; made the default 2026-12-23: "the
  backup is conditional"). A copy that serves nothing — a proxy's, or that of
  a slave waiting for or parked in a rebuild — is useless while its partition
  has a master and at least one Active slave of the master's current history
  on another Pod. Then the operator tells that node it may discard its copy,
  and the node discards it **before its first rebuild attempt, whatever the
  free room**, so a rebuild needs room for one copy plus the reserve
  (`rebuildReserveBytes`), not two. There is no `no_space` park and no
  resume wait on this path.
  - **How.** A node about to rebuild a copy it holds waits up to 30 s
    (`FLARE_REBUILD_VERDICT_WAIT_SEC`, 0 = don't wait) at its first capacity
    check, reporting `rebuild_awaiting_verdict 1`. The operator reads the
    master and the other copy fresh and sends either
    `rebuild_resume discard <uid> <copy-id> <map-version> <attempt>` or a plain
    `rebuild_resume` (keep: the rebuild goes on as before, 2x, else it parks).
    No word within the wait = keep. The same decision serves a rebuild parked
    on `no_space`.
  - **Kept otherwise.** When only the master is left, or the partition has
    no master, a proxy's copy can be the last data: a masterless partition
    gets its new master from a node that holds data, a proxy included,
    before an empty one.
  - **Never discarded by this rule.** The master's copy, a promotion
    candidate, quarantined or retained copies (those need a
    `FlareCopyDiscardApproval`; retained also go by §8), a copy whose switch
    intent is unresolved (the old copy may be the one to roll back to), and
    **the old master of an unplanned switch**: a node that was the
    partition's master and whose history is not the master's (branched or
    unknown) can hold an acknowledged tail the new history lacks, so it is
    kept until a person approves its discard. (The tail is still lost to the
    partition, as asynchronous replication allows; that is not a licence to
    wipe the only place it exists.) The old master of a planned switch
    carries the master's history and is covered by the rule; the plan is to
    try a WAL catch-up first and rebuild only when that is settled.
  - **Checked right before the discard.** The operator reads the master and
    the other Active slave again (healthy and not terminating, same history
    and master id, following in step, no drops or failures, another Pod UID)
    for each grant, and no handover, promotion or node move of the partition
    is open. At most one discard runs in a partition, and the operator
    defers a promotion of that partition while it does (at most 70 s).
  - **Bound to what was checked.** The grant names the Pod (UID), its copy,
    the node_map version and the rebuild attempt it was judged under. It is
    short-lived (60 s from its arrival) and used once. The node refuses it if
    any of them changed or it is old, and checks all of them (and its own
    role) again at the commit point: under the node map's lock, so no new
    map (a copy lost, this node promoted) is installed between that last
    check and the durable `copy.discarded` marker. Time spent before that
    (the room check, the file walk) does not count. A grant refused there
    deletes nothing and leaves no marker; the request is recorded as refused
    and never runs again (the next grant is another request). An unknown
    value is a refusal. The operator's 70 s defer is not what makes the
    discard safe; this check is. An explicit approval's discard of a live
    copy re-checks the role at its commit point in the same way.
  - **Room first.** flared discards only if one copy plus the reserve fits in
    what is free plus the copy's own bytes. If it does not fit, nothing is
    discarded and the rebuild stops and notifies (`rebuild_blocked=no_space`).
    Only the room for the new copy in the data area of the eligible receiver
    is reduced: WAL and compaction headroom (the reserve) stay, and a
    non-eligible node still needs 2x or stops with a notice.
  - **Crash safety.** `copy.discarded` is written before the wipe, so a crash
    finishes the wipe, and the emptied copy is never promotable until a
    verified copy is switched in. The discard is one-shot per request id
    (`redundant:<copy>:<map-version>:<attempt>`).
  - Off switch: `FLARE_OPERATOR_REDUNDANT_COPY_DISCARD=off` (also 0 / false)
    restores the old behaviour (2x, park on `no_space`, no discard).
  - Background: on pf-dev (2026-11-05 and 2026-11-10, rc70 and rc71 rolls)
    a replica rebuilt from the master that was about to hand over kept a
    5 GB copy of the old history in an 8 GiB tmpfs. Its rebuild needed
    7.4 GB, parked on `no_space`, and stayed parked until the Pod was
    deleted by hand, while the master and another slave held all the data.
  - Status: implemented (flare-redundant-copy-discard; default before the
    first rebuild: flare-redundant-discard-default).
- **Planned master switches are ordered handovers.** Any switch the operator
  starts on a reachable master (Pod delete, rolling update, drain, cordon)
  loses no acknowledged write and returns no error; a write that arrives
  during the switch waits briefly for the new master.
  1. The old master is demoted.
  2. The operator confirms it applied the demotion and has no forward in
     flight to the successor.
  3. The successor is promoted.

  A deadline or an unfit successor aborts the switch and restores the old
  master. This replaced the earlier fence, which stopped writes for about
  46 s.
- **Disruptive operations are gated.** The node guard webhook
  (`nodeGuard.enabled: true` by default) holds Pod eviction, Pod delete and
  StatefulSet updates of a node holding data until the handover is done. The
  StatefulSet uses `updateStrategy: OnDelete`, and the operator replaces the
  Pods one at a time. See [RUNBOOK.md#upgrading](RUNBOOK.md#upgrading).
- **A cordoned node is moved off proactively.** When a node is cordoned, the
  operator moves each flare node on it before a drain evicts it. No
  replacement copy is built in advance; the copy being moved is gone until
  its replacement has synced.
  1. A master is first handed over to a slave on another node (above).
  2. The node is demoted to a proxy, and its serving label is removed so
     the client Service and load balancer stop sending to it.
  3. Once it gets no new connections, the Pod is deleted: by the drain's
     eviction, or by the operator 60 s after release.
  4. The StatefulSet recreates the Pod on another node, and it syncs from
     the master as a slave.
  5. Once synced, it gets its serving label back.

  While the Pod is being recreated and synced, the partition has one copy
  fewer (in the pf-dev test of 2026-11-09, about 3.5 minutes for 15.9
  million items). The move starts only if the partition has at least
  `nodeReplacement.minCopies` (default 3) real copies, counting the one
  being moved. With 3 copies, the master and one more copy remain during
  the move. What happens to the Pod's PersistentVolumeClaim is not a setting: before a
  Pod is deleted or made a proxy the operator plans it, per Pod, from the nodes
  and the volume. `keep` (the claim is reused on a node that can run the Pod
  with it) comes first, then `reseed` (a dynamically provisioned claim is
  re-provisioned in recorded, UID-guarded steps; the old disk is released only
  after the new copy was checked), and when neither is possible nothing is
  changed (the Pod is not moved, the reason is reported and the plan is made
  again every pass). A keep move whose Pod stays Unschedulable for 60 s
  switches to reseed when that is possible (bound to the Pod, claim and volume
  UIDs and the move's attempt; the old volume is made `Retain` first and kept
  until the new copy is synced and N-1 real copies are re-checked). The
  candidate nodes are a **prediction**, not a scheduler reservation or a CSI
  capacity guarantee: the real failures (Unschedulable, ProvisioningFailed) are
  shown in status, an Event and an alert. The StorageClass of the claim is the
  place a volume is rebuilt (an existing class is used; none is created).
  The operator also checks the cluster layout beforehand, at creation and in
  every reconcile: each flared Pod is judged by the move's own plan (the same function `planMove`,
  its node cordoned): a keep or reseed node with no flared Pod on it, inside its
  PV nodeAffinity and its StorageClass allowedTopologies, with the Pod's effective
  requests free (init containers, restartable-init sidecars and `spec.overhead`
  counted; a quantity that cannot be understood is unknown and rules the node or
  the Pod out). A True never meets a blocked plan. The claims must also be re-creatable, reported as the
  condition `NodeReplacementReady` (reason NoSpareNode / StorageNotReseedable)
  and the alert `FlareNodeReplacementNotReady`. See
  [RUNBOOK.md#cordon-move](RUNBOOK.md#cordon-move).
- **Node-aware placement** (user decision, 2026-12-09). When the operator
  seats a new copy (proxy → replica), refills or promotes a master, or picks a
  handover or cordon-move successor, it prefers a pod on a node that holds no
  other copy of the same partition and, for a master, no other partition's
  master. This is a preference ordered inside the choices the existing gates
  already accept: no safety condition, promotion evidence, proven follower
  order or `minCopies` is changed, and when only one candidate qualifies it is
  taken. A layout that breaks the rule (two copies of a partition on one node,
  two masters on one node, where it could be avoided: the partition's own copies (resp. the masters) can be given nodes that are all different, each out of the node it is on and the nodes it could be run on by the cordon move's own placement check; for a master also the nodes of its partition's Active slaves) is reported by the
  FlareCluster condition `PlacementSpread`, an Event and the alert
  `FlarePlacementNotSpread`; the operator never repairs it by itself. See
  [RUNBOOK.md#placement-spread](RUNBOOK.md#placement-spread).
- **Connections are of three kinds, with different time limits** (user
  decision, 2026-11-13). A Pod's connection count (`curr_connections`)
  includes all accepted connections, so the cordon move above waits for
  each kind.

  | Connection | Opened by → to | Closed when idle | Why |
  |---|---|---|---|
  | Client | a client (directly or through the load balancer) → flared | by flared after the client idle timeout: `net_read_timeout`, 600 s, or `spec.rocksdb.clientIdleTimeoutSeconds` | A batch client can be silent for more than 30 s between requests. Closing an idle client sooner, behind a load balancer that forgets the half-closed flow, made the client's `close()` hang up to 1000 s (flare-idle-close-linger-hang). |
  | Forwarding | flared → another flared (proxy forwards and replica forwards) | by the **sender** after 30 s without a forward; the next forward opens it again | The receiver cannot tell it from a client and would keep it for 600 s. A Pod that became a proxy then kept its peers' idle forwarding connections, and every cordon move waited about 10 minutes (E2E 43200043205). |
  | Liveness | the operator → flared (stats, node_map) | per request | Whether a node is up is decided by the operator (requirement 12), not by idle connections. A flared waiting for a reply from a peer gives up after 30 s in the Kubernetes build. |

  - **Effect on the cordon move.** The move is released when the Pod has no
    connection. Forwarding connections close about 30 s after the Pod
    became a proxy. A client that keeps an idle connection open delays the
    release up to the client idle timeout; the move is reported held after
    120 s (`FlareCordonMoveHeld`) and stuck after 1800 s. Set
    `clientIdleTimeoutSeconds` to shorten the wait for such clients, at the
    cost of closing idle clients sooner.
- **History continuation after a handover** (PR #151). The remaining
  replicas take over the new master's history instead of rebuilding. Off
  unless the operator runs with `FLARE_OPERATOR_HISTORY_CONTINUATION=on`, and
  only effective with WAL follow on.
- **Cluster migration is kept.** Moving a whole flare cluster to another
  Kubernetes cluster (FlareMigration / cluster replication; used for the move
  from AWS to pf-dev) seeds per key and stops writes until the switch. It is
  a different feature from replacing nodes (requirement 6) and stays (user
  decision, 2026-10-31).

## Rules in abnormal operation {#abnormal}

- **Unknown is not healthy.** A value that cannot be observed or read is
  Unknown; it is never taken as "healthy" or "empty". The operator confirms
  a Pod's identity (UID, boot id, copy id) before deleting or promoting it
  (SAF-04, SAF-08).
- **The 300 s last-resort grace.** It is not a delay on every promotion.
  - **When it applies.** Only after a master's data-plane failure is
    confirmed and the normal rules find no successor. If a reachable slave
    that is not empty and not being rebuilt exists, the switch to the newest
    copy happens without waiting (requirements 4 and 12).
  - **While it runs.** The partition is masterless and alerts. The grace
    starts at the first "no candidate" decision after the failure is
    confirmed. A failed operator or API read, or an unknown state, neither
    confirms a failure nor starts the grace.
  - **When it expires with still no normal candidate.** Only the newest copy
    confirmed reachable, not empty and not being rebuilt is promoted, and
    `PROMOTION NOT LOSS-FREE` is logged. Data loss is accepted here
    (requirement 7).
  - **Never promoted, even after the grace.** Copies that are empty, being
    rebuilt, quarantined, or unobservable or in an unknown state. If no
    other copy is left, the partition stays masterless with a CRITICAL alert
    and needs manual recovery.
  - **The old master coming back** does not hold a switch for 300 s when a
    normal candidate exists.
  - **A master confirmed dead is not waited for (decision 2026-12-09).**
    When the partition has no master in the map and its last master is
    confirmed dead (its pod gone, another pod UID or registration epoch
    under the same name, or Down by the existing dead detection; never a
    Terminating pod or a probe that merely did not answer), an Active, Ready
    slave that reads `re-validating` with data on a backend without copy
    evidence is promoted at once instead of staying `unknown`, without the
    300 s wait (several: the proven order, the recorded history holder, map
    order). `PROMOTION NOT LOSS-FREE` is logged and, once the persisted
    node map seats it, the Event `FlareDeadMasterPromotion` names the
    promoted slave (a candidate that is not seated gets none): a write the old master had
    acknowledged but not yet forwarded may be lost. An empty new incarnation
    of the master is never promoted over it, and a master that is alive is
    never replaced. RUNBOOK #dead-master-promote.
- **Circuit breaker.** When too many nodes are down at once, automatic
  promotion and deletion stop (SAF-11).
- **Lost lease.** A leader whose lease is not renewed stops: it sends no
  node_map and runs no step until the lease is confirmed again (fail
  closed).
- **Lost node_map at startup.** The operator does not rebuild the cluster as
  new without approval (SAF-09).
- **History comparison follows requirement 4.** A slave that followed the
  last master is not excluded by a strict history check alone. When no
  following copy is left, copies of another history are handled by
  requirement 4 and the last-resort rule above; a different history alone
  does not keep a partition masterless forever. Empty, rebuilding,
  quarantined and unobservable copies are still never promoted.
  - Background: this went wrong once. The master's Pod came back under the
    same name; the remaining slave kept its old history and was not rebuilt,
    so a drain found no successor (flare-bug-same-key-repromotion).
- **Restore from backup.** When the data is left only in the backup, the
  restored copy must be able to become master (user decision, 2026-10-31).
  The restore-provenance procedure of the SAF-10 branch is not carried
  over, and SAF-10 is not being reworked.
- **WAL integrity.** WAL batches are checked with CRC-32; a slave that
  receives a corrupt batch rebuilds itself.
- **Empty master.** A master whose data became empty is switched to a slave
  that has data.
- **Unreachable node** (requirement 12). An unreachable node is marked down
  and becomes a proxy. A master is taken down only when there is a
  successor, and the successor must be reachable from the operator. When the
  operator reaches no node, nothing is done. Status: implemented
  (flare-rule12-unreachable-down).
- **Duplicate master** (requirement 13). A node claiming master under
  another node_map version is detected and marked down. Status: implemented,
  with the metrics `flare_operator_duplicate_master_claims` and
  `flare_operator_duplicate_master_down`
  (flare-rule13-duplicate-master).
- **C′: only the control plane is cut.** If clients still reach the old
  master while the operator cannot, the old and the new master can both
  accept writes. Write authority (a promise with a TTL that stops the old
  master) was built on the SAF-10 branch but is not in this release line.
  This is an accepted gap under requirement 2.

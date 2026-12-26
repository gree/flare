/-
  UnitTestsConfigTopology.lean — rocksdb memory config, breaker, topology delivery/observation/metrics: a part of the checks of UnitTests.lean,
  split out by area so that no single module compiles to a huge C file.
  Called from UnitTests.run, in the order it reports them.
-/
import Lean.Data.Json
import FlareOperator.Migration.Provision
import FlareOperator.Migration.Types
import FlareOperator.Server.TopologyBroadcast
import FlareOperator.Server.PublicationGate
import FlareOperator.StateMachine.TopologyObservation
import FlareOperator.Metrics.Prometheus
import FlareOperator.StateMachine.ReplicaRepair
import FlareOperator.StateMachine.SyncEvidence
import FlareOperator.StateMachine.StatsObservation
import FlareOperator.StateMachine.FollowEvidence
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.NodeMapRecovery
import FlareOperator.K8s.Bridge
import FlareOperator.E2E.TraceMatch
import FlareOperator.E2E.WithheldRetry
import FlareOperator.E2E.Helpers
import FlareOperator.Flare.Protocol
import FlareOperator.E2E.PromotionTimeline
import FlareOperator.E2E.AuthorityTimeline
import FlareOperator.StateMachine.SourceEligibility
import FlareOperator.StateMachine.RebuildConcurrency
import FlareOperator.StateMachine.RedundantCopy
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.AuthoritativeHistory
import FlareOperator.StateMachine.CopyDiscardApproval
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperatorTests.UnitTestsCommon

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

def checkMemoryConfig (ctx : Ctx) : IO Unit := do
  let empty : RocksdbConfigSpec := {}
  check ctx "unset memory settings preserve flared defaults" (!empty.hasAny && empty.toExtraConf == "")
  let r : RocksdbConfigSpec := {
    blockCacheSizeMb := some 64
    writeBufferSizeMb := some 16
    maxWriteBufferNumber := some 3
    walTtlSeconds := some 900 }
  let text := r.toExtraConf
  check ctx "memory config renders all three options alongside WAL retention"
    (r.hasAny && text.splitOn "\n" == ["rocksdb-block-cache-size-mb = 64",
      "rocksdb-write-buffer-size-mb = 16", "rocksdb-max-write-buffer-number = 3",
      "rocksdb-wal-ttl-seconds = 900"])
  for r in ([{ blockCacheSizeMb := some 64 }, { writeBufferSizeMb := some 16 },
      { maxWriteBufferNumber := some 3 }] : List RocksdbConfigSpec) do
    check ctx "a memory-only spec is not ignored" r.hasAny
  let yaml := FlareOperator.Migration.Provision.rocksdbSpecYaml r
  check ctx "migration preserves the memory budget"
    ((yaml.splitOn "blockCacheSizeMb: 64").length == 2 &&
     (yaml.splitOn "writeBufferSizeMb: 16").length == 2 &&
     (yaml.splitOn "maxWriteBufferNumber: 3").length == 2)

/-- SAF-11: the breaker counts capacity unavailable NOW, so a majority
    outage spread over ticks trips it. -/
def checkBreakerUnavailable (ctx : Ctx) : IO Unit := do
  let node := fun (h : String) (role : FlareRole) (st : FlareState) =>
    (s!"{h}:12121", ({ serverName := h, serverPort := 12121, role, state := st, partition := 0 } : FlareNode))
  let cs := fun (ns : List (String × FlareNode)) =>
    ({ FlareClusterState.default with nodeMap := ns } : FlareClusterState)
  let cfg : CircuitBreakerConfig := {}
  let unavail := K8sReconciler.breakerUnavailableKeys
  let trips := fun (st : FlareClusterState) (dead live : List String) =>
    (K8sReconciler.circuitBreakerDecision (unavail st dead live).length st.nodeMap.length cfg false).1
      == .RecoveryRefill
  let k := fun (h : String) => s!"{h}:12121"
  -- 4 nodes, one partition master + 3 slaves (the 4→1 E2E shape).
  let t1 := cs [node "a" .Master .Active, node "b" .Slave .Active, node "c" .Slave .Active, node "d" .Slave .Active]
  check ctx "tick 1: one of four dead (25%) does not trip"
    (!trips t1 [k "b"] [k "a", k "c", k "d"])
  -- After failover b is Proxy+Down; c dies in the next tick.
  let t2 := cs [node "a" .Master .Active, node "b" .Proxy .Down, node "c" .Slave .Active, node "d" .Slave .Active]
  check ctx "tick 2: a second death with the first already Down (50%) trips"
    (trips t2 [k "c"] [k "a", k "d"])
  check ctx "the old per-tick count (1 of 4 in tick 2) would not have tripped"
    ((K8sReconciler.circuitBreakerDecision 1 4 cfg false).1 == .AfterHandleFailover)
  check ctx "a Prepare node with no live pod counts; one with a live pod does not"
    (unavail (cs [node "a" .Master .Active, node "p" .Slave .Prepare, node "q" .Slave .Prepare]) [] [k "a", k "q"]
      == [k "p"])
  check ctx "a healthy proxy is not unavailable"
    (unavail (cs [node "a" .Master .Active, node "x" .Proxy .Active]) [] [k "a", k "x"] == [])
  check ctx "a node dead this tick is counted once even if also Down-eligible"
    ((unavail (cs [node "a" .Master .Active, node "b" .Slave .Active]) [k "b"] [k "a"]).length == 1)
  let big := cs ((List.range 8).map fun i =>
    node s!"n{i}" (if i == 0 then .Master else .Slave) (if i == 7 then .Down else .Active))
  let pair := cs [node "a" .Master .Active, node "b" .Slave .Active]
  check ctx "client-idle-timeout renders into extra.conf only when set"
    (({ clientIdleTimeoutSeconds := some 120 } : RocksdbConfigSpec).toExtraConf == "client-idle-timeout = 120"
      && ({ clientIdleTimeoutSeconds := some 120 } : RocksdbConfigSpec).hasAny
      && ({ maxTotalThreadQueue := some 1 } : RocksdbConfigSpec).toExtraConf == "max-total-thread-queue = 1")
  let ef : RocksdbConfigSpec := {
      externalFollowerPeers := some ["10.0.0.5", "10.0.1.7"]
      externalFollowerMaxFollowers := some 2
      externalFollowerSnapshotBwlimitKbps := some 51200
      externalFollowerWalMaxBatches := some 100
      externalFollowerWalMaxBytes := some 1048576
      externalFollowerSnapshotMaxConcurrent := some 1 }
  check ctx "external follower settings render into extra.conf, peers joined with a comma, only when set"
    (ef.toExtraConf == "external-follower-peers = 10.0.0.5,10.0.1.7\nexternal-follower-max-followers = 2\nexternal-follower-snapshot-bwlimit = 51200\nexternal-follower-wal-max-batches = 100\nexternal-follower-wal-max-bytes = 1048576\nexternal-follower-snapshot-max-concurrent = 1"
      && ef.hasAny
      && ({} : RocksdbConfigSpec).toExtraConf == ""
      && !({} : RocksdbConfigSpec).hasAny
      && ({ externalFollowerMaxFollowers := some 0 } : RocksdbConfigSpec).toExtraConf == "external-follower-max-followers = 0")
  check ctx "external follower peers [] renders an explicit empty list (a reload ignores an absent key)"
    (({ externalFollowerPeers := some [] } : RocksdbConfigSpec).toExtraConf == "external-follower-peers = ")
  check ctx "external follower lines reach the whole extra.conf with the replication block"
    ((FlareOperator.K8s.Bridge.renderFlaredExtraConf ef none).startsWith "external-follower-peers = 10.0.0.5,10.0.1.7\n"
      && (FlareOperator.K8s.Bridge.renderFlaredExtraConf ef none).endsWith "\n\ncluster-replication = false")
  check ctx "external follower validation: IPv4 only, no port/host/CIDR/duplicate, numbers within int"
    (ef.externalFollowerValid
      && ({} : RocksdbConfigSpec).externalFollowerValid
      && ({ externalFollowerPeers := some [] } : RocksdbConfigSpec).externalFollowerValid
      && isIPv4 "255.0.0.1" && !isIPv4 "256.0.0.1" && !isIPv4 "10.0.0" && !isIPv4 "10.0.0.5:12121"
      && !isIPv4 "10.0.0.5/32" && !isIPv4 "host.example" && !isIPv4 "" && !isIPv4 "1.2.3.4.5" && !isIPv4 "1..3.4"
      && !isIPv4 "::1" && !isIPv4 "1.2.3.-4"
      && !({ externalFollowerPeers := some ["10.0.0.5", "10.0.0.5"] } : RocksdbConfigSpec).externalFollowerValid
      && !({ externalFollowerPeers := some ["10.0.0.5:1"] } : RocksdbConfigSpec).externalFollowerValid
      && ({ externalFollowerMaxFollowers := some 2147483647 } : RocksdbConfigSpec).externalFollowerValid
      && !({ externalFollowerMaxFollowers := some 2147483648 } : RocksdbConfigSpec).externalFollowerValid
      && !({ externalFollowerSnapshotBwlimitKbps := some 4294967296 } : RocksdbConfigSpec).externalFollowerValid)
  let efd : RocksdbConfigSpec := { ef with
      externalFollowerDial := some [("10.0.0.5", 12131)]
      externalFollowerDialIntervalSeconds := some 7
      externalFollowerClusterId := some "0c8f1d2a-uid" }
  check ctx "reverse dial settings render after the caps: targets host:port, the interval in ms, the cluster id"
    (efd.toExtraConf.endsWith "external-follower-dial = 10.0.0.5:12131\nexternal-follower-dial-interval-ms = 7000\nexternal-follower-cluster-id = 0c8f1d2a-uid"
      && efd.hasAny
      && ({ externalFollowerDial := some [("10.0.0.5", 1), ("10.0.0.6", 2)] } : RocksdbConfigSpec).toExtraConf
        == "external-follower-dial = 10.0.0.5:1,10.0.0.6:2"
      && ({ externalFollowerDialIntervalSeconds := some 1 } : RocksdbConfigSpec).toExtraConf == "external-follower-dial-interval-ms = 1000"
      && ((ef.toExtraConf.splitOn "\n").all (fun l => !l.startsWith "external-follower-dial" && !l.startsWith "external-follower-cluster-id")))
  check ctx "reverse dial [] renders an explicit empty list (a reload ignores an absent key): that is how a registration is removed"
    (({ externalFollowerDial := some [] } : RocksdbConfigSpec).toExtraConf == "external-follower-dial = ")
  check ctx "reverse dial validation: an IPv4 peer with a TCP port, no duplicate, interval 1..2147483 s, the cluster id while dialing"
    (efd.externalFollowerValid
      && ({ efd with externalFollowerDial := some [], externalFollowerClusterId := none } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDial := some [("10.0.9.9", 12131)] } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDial := some [("10.0.0.5", 0)] } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDial := some [("10.0.0.5", 65536)] } : RocksdbConfigSpec).externalFollowerValid
      && ({ efd with externalFollowerDial := some [("10.0.0.5", 65535)] } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDial := some [("10.0.0.5", 1), ("10.0.0.5", 1)] } : RocksdbConfigSpec).externalFollowerValid
      && ({ efd with externalFollowerDial := some [("10.0.0.5", 1), ("10.0.0.5", 2)] } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDial := some [("host.example", 12131)] } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDialIntervalSeconds := some 0 } : RocksdbConfigSpec).externalFollowerValid
      && ({ efd with externalFollowerDialIntervalSeconds := some 2147483 } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerDialIntervalSeconds := some 2147484 } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerClusterId := none } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerClusterId := some "" } : RocksdbConfigSpec).externalFollowerValid
      && !({ efd with externalFollowerClusterId := some "two words" } : RocksdbConfigSpec).externalFollowerValid
      && !({ externalFollowerDial := some [("10.0.0.5", 12131)], externalFollowerClusterId := some "u" } : RocksdbConfigSpec).externalFollowerValid)
  check ctx "read-unavailable-error renders into extra.conf only when set"
    (({ readUnavailableError := some true } : RocksdbConfigSpec).toExtraConf == "read-unavailable-error = true"
      && ({ readUnavailableError := some false } : RocksdbConfigSpec).toExtraConf == "read-unavailable-error = false"
      && ({} : RocksdbConfigSpec).toExtraConf == ""
      && ({ readUnavailableError := some true } : RocksdbConfigSpec).hasAny)
  check ctx "continuous replication flags render into extra.conf, so a spec change cannot drop them"
    (({ replIdentityForward := some true, replFollowEnabled := some true, replFollowPollIntervalUsec := some 200000 } : RocksdbConfigSpec).toExtraConf
      == "repl-identity-forward = true\nrepl-follow-enabled = true\nrepl-follow-poll-interval-usec = 200000")
  check ctx "blobGc renders rocksdb-blob-gc into extra.conf only when set"
    (({ blobGc := some false } : RocksdbConfigSpec).toExtraConf == "rocksdb-blob-gc = false"
      && ({ blobGc := some true } : RocksdbConfigSpec).toExtraConf == "rocksdb-blob-gc = true"
      && ({ blobGc := some false } : RocksdbConfigSpec).hasAny
      && ({ syncWrites := some true, blobGc := some false } : RocksdbConfigSpec).toExtraConf
        == "rocksdb-sync-writes = true\nrocksdb-blob-gc = false")
  check ctx "blob compaction thresholds render into extra.conf only when set, after rocksdb-blob-gc"
    (({ blobGc := some true, blobCompactIntervalSeconds := some 300, blobCompactPercent := some 40,
        blobCompactMinMb := some 256, blobCompactPauseMs := some 500 } : RocksdbConfigSpec).toExtraConf
        == "rocksdb-blob-gc = true\nrocksdb-blob-compact-interval = 300\nrocksdb-blob-compact-percent = 40\nrocksdb-blob-compact-min-mb = 256\nrocksdb-blob-compact-pause-ms = 500"
      && ({ blobCompactIntervalSeconds := some 0 } : RocksdbConfigSpec).toExtraConf == "rocksdb-blob-compact-interval = 0"
      && ({ blobCompactPercent := some 40 } : RocksdbConfigSpec).hasAny)
  check ctx "blob compaction free-space floor renders after the pause, only when set"
    (({ blobCompactPauseMs := some 500, blobCompactMinFreePercent := some 30 } : RocksdbConfigSpec).toExtraConf
        == "rocksdb-blob-compact-pause-ms = 500\nrocksdb-blob-compact-min-free-percent = 30"
      && ({ blobCompactMinFreePercent := some 0 } : RocksdbConfigSpec).toExtraConf == "rocksdb-blob-compact-min-free-percent = 0"
      && ({ blobCompactMinFreePercent := some 0 } : RocksdbConfigSpec).hasAny
      && ({ blobCompactPauseMs := some 500 } : RocksdbConfigSpec).toExtraConf == "rocksdb-blob-compact-pause-ms = 500")
  check ctx "maxConnection and backLog render into extra.conf only when set, after client-idle-timeout"
    (({ maxConnection := some 4096, backLog := some 1024 } : RocksdbConfigSpec).toExtraConf
        == "max-connection = 4096\nback-log = 1024"
      && ({ clientIdleTimeoutSeconds := some 60, maxConnection := some 4096 } : RocksdbConfigSpec).toExtraConf
        == "client-idle-timeout = 60\nmax-connection = 4096"
      && ({ backLog := some 1024 } : RocksdbConfigSpec).toExtraConf == "back-log = 1024"
      && ({ maxConnection := some 4096 } : RocksdbConfigSpec).hasAny
      && ({ backLog := some 1024 } : RocksdbConfigSpec).hasAny
      && ({} : RocksdbConfigSpec).toExtraConf == "")
  check ctx "the concurrent-seed serving options render into extra.conf only when set, last, with flared's bounds"
    (({ snapshotAttachPin := some false, snapshotServeSlotsInCluster := some 2, snapshotServeSlotsExternal := some 3,
        seedAttachTimeoutMs := some 30000 } : RocksdbConfigSpec).toExtraConf
        == "rocksdb-snapshot-attach-pin = false\nrocksdb-snapshot-serve-slots-in-cluster = 2\nrocksdb-snapshot-serve-slots-external = 3\nseed-attach-timeout-ms = 30000"
      && ({ seedAttachTimeoutMs := some 120000 } : RocksdbConfigSpec).toExtraConf == "seed-attach-timeout-ms = 120000"
      && ({ snapshotAttachPin := some true } : RocksdbConfigSpec).hasAny
      && ({ seedAttachTimeoutMs := some 1 } : RocksdbConfigSpec).hasAny
      && ({ snapshotServeSlotsInCluster := some 16, snapshotServeSlotsExternal := some 1, seedAttachTimeoutMs := some 600000 } : RocksdbConfigSpec).seedServeValid
      && !({ snapshotServeSlotsInCluster := some 0 } : RocksdbConfigSpec).seedServeValid
      && !({ snapshotServeSlotsExternal := some 17 } : RocksdbConfigSpec).seedServeValid
      && !({ seedAttachTimeoutMs := some 0 } : RocksdbConfigSpec).seedServeValid
      && !({ seedAttachTimeoutMs := some 600001 } : RocksdbConfigSpec).seedServeValid
      && (({} : RocksdbConfigSpec).toExtraConf.splitOn "\n").all (fun l => !l.startsWith "seed-attach" && !l.startsWith "rocksdb-snapshot-attach"))
  check ctx "maxTotalThreadQueue renders into extra.conf"
    (({ maxTotalThreadQueue := some 200000 } : RocksdbConfigSpec).toExtraConf == "max-total-thread-queue = 200000")
  check ctx "threadPoolSize / proxyConcurrency / mutexSlot render into extra.conf only when set, in the entries order"
    (({ threadPoolSize := some 16 } : RocksdbConfigSpec).toExtraConf == "thread-pool-size = 16"
      && ({ threadPoolSize := some 16 } : RocksdbConfigSpec).hasAny
      && ({ proxyConcurrency := some 8 } : RocksdbConfigSpec).toExtraConf == "proxy-concurrency = 8"
      && ({ mutexSlot := some 1024 } : RocksdbConfigSpec).toExtraConf == "mutex-slot = 1024"
      && ({ mutexSlot := some 1024, threadPoolSize := some 16, proxyConcurrency := some 8 } : RocksdbConfigSpec).toExtraConf
          == "thread-pool-size = 16\nproxy-concurrency = 8\nmutex-slot = 1024"
      && ({} : RocksdbConfigSpec).toExtraConf == "")
  check ctx "breaker floor: one dead node of two (50%) does not trip with the default minimum of 2"
    (!trips pair [k "a"] [k "b"])
  check ctx "breaker floor: minUnavailableToTrip = 1 restores tripping on a single death"
    ((K8sReconciler.circuitBreakerDecision 1 2 { cfg with minUnavailableToTrip := 1 } false).1 == .RecoveryRefill)
  check ctx "breaker floor: two unavailable of four (50%) still trips"
    ((K8sReconciler.circuitBreakerDecision 2 4 cfg false).1 == .RecoveryRefill)
  let st := cs [node "a" .Master .Active, node "b" .Slave .Prepare, node "c" .Slave .Active]
  check ctx "NotReady streaks: an Active node's streak grows; a Prepare node's restarts at 0"
    (K8sReconciler.unreadyStreaks [(k "b", 9), (k "c", 2)] [k "b", k "c"] st == [(k "c", 3)])
  let stAct := cs [node "a" .Master .Active, node "b" .Slave .Active, node "c" .Slave .Active]
  check ctx "NotReady streaks: a node that just became Active starts from 1, not from its Prepare streak"
    (K8sReconciler.unreadyStreaks (K8sReconciler.unreadyStreaks [] [k "b"] st) [k "b"] stAct == [(k "b", 1)])
  check ctx "NotReady streaks: a node that turns Ready drops out"
    (K8sReconciler.unreadyStreaks [(k "c", 4)] [] stAct == [])
  -- CI 37893780448 (history recovery after (3a)/(4)): pass A declared c dead at
  -- streak 6 and committed Down at its END; c re-registered BETWEEN the passes,
  -- so pass B saw it Active and NotReady again. Carrying the old streak: 7 >= 6,
  -- dead again, Down until the 60-tick stuck-Down restart (~7 min).
  let stDownC := cs [node "a" .Master .Active, node "b" .Slave .Active, node "c" .Slave .Down]
  check ctx "NotReady streaks: a node Down in the LAST COMMITTED map that rejoined starts a fresh window (old: 6 -> 7, dead again; new: 1)"
    (let fresh := K8sReconciler.rejoinedAfterDown [k "c"] stAct
     let carried := K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct
     let rejoined := K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct fresh
     let unhealthy := fun (l : List (String × Nat)) => (l.filter (·.2 ≥ 6)).map Prod.fst
     fresh == [k "c"] && carried == [(k "c", 7)]
       && K8sReconciler.detectDeadNodesPure stAct [k "a", k "b", k "c"] (unhealthy carried) == [k "c"]
       && rejoined == [(k "c", 1)]
       && K8sReconciler.detectDeadNodesPure stAct [k "a", k "b", k "c"] (unhealthy rejoined) == [])
  -- review of 65427ae: a node-add event / re-registration is NOT the evidence
  check ctx "NotReady streaks: no reset without a committed Down (a duplicate node add, a reconnect, a wedged or crash-looping process is still declared dead after 6 NotReady passes); still Down = no reset; nothing after an operator restart"
    (K8sReconciler.rejoinedAfterDown [] stAct == []
      && K8sReconciler.rejoinedAfterDown [k "c"] stDownC == []
      && (List.range 6).foldl (fun acc _ => K8sReconciler.unreadyStreaks acc [k "c"] stAct (K8sReconciler.rejoinedAfterDown [] stAct)) [] == [(k "c", 6)]
      -- other nodes keep their streak
      && K8sReconciler.unreadyStreaks [(k "b", 5), (k "c", 6)] [k "b", k "c"] stAct [k "c"] == [(k "b", 6), (k "c", 1)])
  -- CI 37899958227 history (3b): a partition emptied by a flush_all; the master
  -- died, the ex-master came back with a new (empty) DB and is FORBIDDEN
  -- (blocked); the replica is Active, known empty, "unfit" (it follows no one:
  -- there is no master) and not blocked. It was never seated.
  let emptyPart := cs [node "x" .Slave .Prepare, node "r" .Slave .Active]
  let emptyPart := { emptyPart with nodeMap := emptyPart.nodeMap.map fun (kk, n) => if kk == k "x" then (kk, { n with lastMasterOf := 0 }) else (kk, n) }
  let live := [k "x", k "r"]
  let seated := fun (st : FlareClusterState) => (st.nodeMap.find? fun kv => kv.2.role == FlareRole.Master).map Prod.fst
  check ctx "masterless refill: an EMPTY partition whose ex-master came back read empty seats the known-empty, unblocked Active slave even though it is 'unfit' (it follows no one); never a blocked copy, never when any copy holds data, never on an unread (not known empty) copy, never while the ex-master was not read empty"
    (seated (K8sReconciler.promoteMasterlessPartition emptyPart 0 live [] [] [k "r"] true [k "x", k "r"] [k "x"]) == some (k "r")
      && seated (K8sReconciler.promoteMasterlessPartition emptyPart 0 live [] [] [k "r"] true [k "x", k "r"] [k "x", k "r"]) == none
      && seated (K8sReconciler.promoteMasterlessPartition emptyPart 0 live [] [k "x"] [k "r"] true [k "r"] [k "x"]) == none
      && seated (K8sReconciler.promoteMasterlessPartition emptyPart 0 live [] [] [k "r"] true [k "x"] [k "x"]) == none
      && seated (K8sReconciler.promoteMasterlessPartition emptyPart 0 live [] [] [k "r"] true [k "r"] [k "x"]) == none)
  -- CI 37908698742: the re-registration demoted c (Active -> Prepare) DURING pass
  -- A after its ListPods counted 6, c was Active again before pass B: never Down
  -- at a commit. The left-Active key restarts the window (old: 7, dead again).
  check ctx "NotReady streaks: a node that LEFT its Active membership (Active -> Prepare) between two ListPods starts a fresh window (old: 6 -> 7, dead again; new: 1); without such a transition the streak carries (a wedged process is still declared dead)"
    (let crd1 : FlareClusterView := { metadata := { name := "c" }, spec := { partitions := 1, replicas := 3 } }
     let (afterAdd, _) := Reconciler.reconcileStep stAct crd1 (.NodeAdd "c" 12121)
     Reconciler.leftActive stAct afterAdd == [k "c"]
     && Reconciler.leftActive stAct stAct == []
     && K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct (K8sReconciler.rejoinedAfterDown [] stAct ++ Reconciler.leftActive stAct afterAdd) == [(k "c", 1)]
     && K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct (K8sReconciler.rejoinedAfterDown [] stAct) == [(k "c", 7)])
  check ctx "one long-Down node in eight (12%) does not trip"
    (!trips big [] ((List.range 7).map fun i => k s!"n{i}"))

def checkTopologyDelivery (ctx : Ctx) : IO Unit := do
  check ctx "only a complete OK response confirms topology delivery"
    (FlareOperator.Server.topologyAckAccepted "OK\r\n")
  for reply in ["", "OK", "SERVER_ERROR node sync error\r\n", "CLIENT_ERROR format error\r\n", "OK\r\nextra"] do
    check ctx "missing, truncated or rejected topology reply remains unconfirmed"
      (!FlareOperator.Server.topologyAckAccepted reply)
  check ctx "first failed send retains its committed version"
    (FlareOperator.Server.pendingTopologyAfterAttempt none 100 false == some 100)
  check ctx "subsequent failures retain earliest pending version even as map advances"
    (FlareOperator.Server.pendingTopologyAfterAttempt (some 100) 110 false == some 100)
  check ctx "confirmed latest map clears pending delivery"
    (FlareOperator.Server.pendingTopologyAfterAttempt (some 100) 110 true == none)
  -- topology-authority "lease unreadable" (CI 46829523080): what proves a
  -- withheld map was delivered
  let held := 8589934593
  let seedRetry := "[flare-operator] retrying an unconfirmed topology send (pending v12884901888; publishing v12884901888)"
  let coverRetry := "[flare-operator] retrying an unconfirmed topology send (pending v8589934592; publishing v8589934594)"
  check ctx "a retry line covers the withheld version when pending <= held <= publishing"
    (FlareOperator.E2E.WithheldRetry.retryCovers coverRetry held)
  check ctx "a restarted process's startup-seed retry (pending above held) does not cover it"
    (!FlareOperator.E2E.WithheldRetry.retryCovers seedRetry held)
  check ctx "a retry publishing below the withheld version does not cover it"
    (!FlareOperator.E2E.WithheldRetry.retryCovers
      "[flare-operator] retrying an unconfirmed topology send (pending v8589934590; publishing v8589934592)" held)
  check ctx "no retry line covers nothing"
    (!FlareOperator.E2E.WithheldRetry.retryCovers "" held)
  check ctx "a survivor at a higher generation supersedes the withheld map"
    (FlareOperator.E2E.WithheldRetry.supersededByNewGeneration held (some 12884901888))
  check ctx "a survivor at the same generation does not supersede (could be the older map)"
    (!FlareOperator.E2E.WithheldRetry.supersededByNewGeneration held (some 8589934594))
  check ctx "an unreadable survivor never supersedes"
    (!FlareOperator.E2E.WithheldRetry.supersededByNewGeneration held none)
  check ctx "restarted operator: delivery is the higher generation, not a retry line"
    (FlareOperator.E2E.WithheldRetry.withheldDelivered true seedRetry held (some 12884901888))
  check ctx "restarted operator whose survivor stayed in the old generation is not delivered"
    (!FlareOperator.E2E.WithheldRetry.withheldDelivered true seedRetry held (some held))
  check ctx "surviving operator: only a covering retry line counts, a newer generation alone does not"
    (!FlareOperator.E2E.WithheldRetry.withheldDelivered false seedRetry held (some 12884901888))
  check ctx "surviving operator with a covering retry line is delivered"
    (FlareOperator.E2E.WithheldRetry.withheldDelivered false coverRetry held (some 8589934594))
  -- CI 38081479454: a registration between the pass's read and its send
  check ctx "a pass's snapshot is sent only while the live map still has its version"
    (FlareOperator.Server.snapshotStillLive 4294967296 4294967296)
  check ctx "a snapshot older than the live map (a node registered meanwhile) is not sent"
    (!FlareOperator.Server.snapshotStillLive 4294967296 4294967297)
  -- CI 38090211947: a registration DURING the send (PublicationGate)
  let g0 : FlareOperator.Server.PublicationGate := {}
  let (sendOk, gS) := g0.beginSend 7
  check ctx "an idle gate lets a send begin" sendOk
  check ctx "no registration begins while a send is out" (!(gS.beginRegistration).1)
  check ctx "a registration begins once the send ended" (gS.endSend.beginRegistration).1
  let (regOk, gR) := g0.beginRegistration
  check ctx "an idle gate lets a registration begin" regOk
  check ctx "no send begins while a registration is being answered" (!(gR.beginSend 7).1)
  check ctx "two registrations may be answered together" (gR.beginRegistration).1
  check ctx "a send begins once every registration ended" (gR.endRegistration.beginSend 7).1
  check ctx "a forced registration (wait ceiling) still blocks the NEXT send"
    (!((gS.forceRegistration.endSend).beginSend 8).1)
  let trig := fun (moved : Bool) (pending : Option Nat) (held active : Nat) =>
    ({ versionMoved := moved, pending, repairHeld := held, activeNotReady := active } :
      FlareOperator.Server.BroadcastTriggers)
  check ctx "a pass at rest with nothing pending does not send"
    (!(trig false none 0 0).any)
  check ctx "each trigger alone sends"
    ((trig true none 0 0).any && (trig false (some 7) 0 0).any &&
     (trig false none 1 0).any && (trig false none 0 1).any)
  check ctx "startup republish shape: pending only, version unchanged"
    ((trig false (some 7) 0 0).pendingOnly)
  check ctx "pending plus any other reason is not attributable to pending alone"
    (!(trig true (some 7) 0 0).pendingOnly && !(trig false (some 7) 1 0).pendingOnly &&
     !(trig false (some 7) 0 1).pendingOnly && !(trig false none 0 0).pendingOnly)
  let g := FlareOperator.Server.startupGeneration
  let u := FlareOperator.Server.generationUnit
  check ctx "SAF-09: a recreated Lease (transitions 0) still yields a generation above the persisted one"
    (g 0 (2 * u + 9) == 3)
  check ctx "SAF-09: a Lease count above the persisted generation wins"
    (g 5 (3 * u + 7) == 5)
  check ctx "SAF-09: equal Lease count and persisted generation still move up by one"
    (g 3 (3 * u + 1) == 4)
  check ctx "SAF-09: a fresh cluster starts at generation 1"
    (g 0 0 == 1)
  check ctx "SAF-09: the first version of a new leader is above the persisted version"
    (FlareOperator.Server.startupVersion 0 (2 * u + 9) > 2 * u + 9)
  check ctx "SAF-09: a version is sent only when the durable record holds it"
    (FlareOperator.Server.persistedCovers 10 10 && FlareOperator.Server.persistedCovers 11 10
      && !FlareOperator.Server.persistedCovers 9 10)
  check ctx "trigger label names every reason"
    ((trig false (some 7) 0 0).label == "versionMoved=false pending=v7 repairHeld=0 activeNotReady=0")

def checkTopologyObservation (ctx : Ctx) : IO Unit := do
  let parse := FlareOperator.TopologyObservation.reportedVersion
  let judge := FlareOperator.TopologyObservation.judge
  check ctx "complete stats expose the applied topology version"
    (parse "STAT node_map_version 42\r\nEND\r\n" == some 42)
  for reply in ["STAT node_map_version 42\r\n", "END\r\n", "STAT node_map_version bad\r\nEND\r\n",
      "STAT node_map_version 42\r\nSTAT node_map_version 43\r\nEND\r\n"] do
    check ctx "missing, truncated, invalid or duplicate versions are Unknown" (parse reply == none)
  check ctx "observed older map needs delivery, not failover"
    (judge 42 (some "uid-a") (some "uid-a") (some 41) == .behind)
  check ctx "same-version observation is current"
    (judge 42 (some "uid-a") (some "uid-a") (some 42) == .current)
  check ctx "newer recipient is an authority mismatch, not a lagging recipient"
    (judge 42 (some "uid-a") (some "uid-a") (some 43) == .ahead)
  check ctx "same-name Pod replacement invalidates the reply"
    (judge 42 (some "uid-a") (some "uid-b") (some 42) == .unknown)
  check ctx "missing UID cannot confirm application"
    (judge 42 none none (some 42) == .unknown)
  let old : FlareOperator.TopologyObservation.Sample := {
    nodeKey := "n", uid := some "old", reportedVersion := some 42
    observedAtMs := 1, verdict := .current }
  let fresh := { old with uid := some "new", reportedVersion := none, verdict := .unknown }
  let audit := FlareOperator.TopologyObservation.record { samples := [old, { old with nodeKey := "gone" }] } ["n"] fresh
  check ctx "fresh Unknown replaces old confirmation and removed nodes are pruned"
    (match audit.samples with
     | [s] => s.uid == some "new" && s.verdict == .unknown
     | _ => false)

def checkTopologyMetrics (ctx : Ctx) : IO Unit := do
  let s : FlareOperator.TopologyObservation.Sample := {
    nodeKey := "n", uid := some "uid", reportedVersion := some 42
    observedAtMs := 1000, verdict := .current }
  let classify := FlareOperator.TopologyObservation.observedVerdict
  check ctx "new desired version invalidates old current verdict"
    (classify 43 1001 60000 (some s) == .behind)
  check ctx "expired current observation becomes Unknown"
    (classify 42 61001 60000 (some s) == .unknown)
  check ctx "future timestamp is Unknown"
    (classify 42 999 60000 (some s) == .unknown)
  check ctx "UID-invalid observation is not rehabilitated by a matching number"
    (classify 42 1001 60000 (some { s with verdict := .unknown }) == .unknown)
  let counts := FlareOperator.TopologyObservation.summarize { samples := [s] } ["n", "unseen"] 43 1001 60000
  check ctx "summary counts fresh lag and missing feedback separately"
    (counts.behind == 1 && counts.unknown == 1 && counts.ahead == 0)
  check ctx "removed recipients do not remain in counts"
    (FlareOperator.TopologyObservation.summarize { samples := [s] } [] 43 1001 60000 == {})
  let metrics ← FlareOperator.Metrics.Prometheus.initMetrics
  metrics.topologyBehindNodes.set 2
  metrics.topologyAheadNodes.set 1
  metrics.topologyUnknownNodes.set 3
  let rolesState : FlareClusterState := { FlareClusterState.default with nodeMap := [
    ("c-nodes-0.c-nodes.ns.svc.cluster.local:12121", { serverName := "c-nodes-0.c-nodes.ns.svc.cluster.local", serverPort := 12121, role := FlareRole.Master, state := FlareState.Active, partition := 0 }),
    ("c-nodes-1.c-nodes.ns.svc.cluster.local:12121", { serverName := "c-nodes-1.c-nodes.ns.svc.cluster.local", serverPort := 12121, role := FlareRole.Slave, state := FlareState.Prepare, partition := 0 })] }
  FlareOperator.Metrics.Prometheus.updateNodeCounts metrics rolesState
  let out ← FlareOperator.Metrics.Prometheus.exportMetrics metrics "unit"
  check ctx "EV-15: one role sample per node, labelled with pod, partition, role and state"
    ((out.splitOn "flare_operator_node_role{cluster=\"unit\",pod=\"c-nodes-0\",partition=\"0\",role=\"master\",state=\"active\"} 1\n").length == 2
      && (out.splitOn "flare_operator_node_role{cluster=\"unit\",pod=\"c-nodes-1\",partition=\"0\",role=\"slave\",state=\"prepare\"} 1\n").length == 2)
  for name in ["flare_operator_topology_observed_behind_nodes", "flare_operator_topology_observed_ahead_nodes", "flare_operator_topology_unknown_nodes"] do
    check ctx "topology gauge is present in actual metrics exporter"
      ((out.splitOn s!"# TYPE {name} gauge").length == 2)

end FlareOperator.UnitTests

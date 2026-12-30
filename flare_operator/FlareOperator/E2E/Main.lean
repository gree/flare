/-
  E2E/Main.lean - Test executable entry point

  Registers all test suites and runs them via the E2E framework.
  Supports --filter <name> to run a single suite and --list to list suites.
-/

import FlareOperator.E2E.Framework
import FlareOperator.E2E.Tests.Failover
import FlareOperator.E2E.Tests.ScaleOutMaster
import FlareOperator.E2E.Tests.ScaleOutSlave
import FlareOperator.E2E.Tests.ScaleInSlave
import FlareOperator.E2E.Tests.ScaleInMaster
import FlareOperator.E2E.Tests.ReplaceNodes
import FlareOperator.E2E.Tests.NodePlacementSpread
import FlareOperator.E2E.Tests.OperatorMemoryBigNamespace
import FlareOperator.E2E.Tests.ClusterReplication
import FlareOperator.E2E.Tests.PartitionReduction
import FlareOperator.E2E.Tests.WalRetentionConfig
import FlareOperator.E2E.Tests.StrictDurability
import FlareOperator.E2E.Tests.WalBandwidthThrottle
import FlareOperator.E2E.Tests.WalIncrementalSync
import FlareOperator.E2E.Tests.WalPurgedFallback
import FlareOperator.E2E.Tests.ResyncFailureSelfDemote
import FlareOperator.E2E.Tests.OrphanScanPurge
import FlareOperator.E2E.Tests.TerminatingPodHandling
import FlareOperator.E2E.Tests.FailoverDuringReplication
import FlareOperator.E2E.Tests.DataSurvivalFailover
import FlareOperator.E2E.Tests.PvcDataSurvival
import FlareOperator.E2E.Tests.BackupRestore
import FlareOperator.E2E.Tests.CircuitBreaker
import FlareOperator.E2E.Tests.OperatorRestart
import FlareOperator.E2E.Tests.TopologyAuthority
import FlareOperator.E2E.Tests.ReadTimeoutReload
import FlareOperator.E2E.Tests.ClusterReplicationFaults
import FlareOperator.E2E.Tests.ClusterReplicationReseed
import FlareOperator.E2E.Tests.ClusterReplicationRestartDump
import FlareOperator.E2E.Tests.ClusterReplicationPerKeyOnly
import FlareOperator.E2E.Tests.MigrationPerKeyOnly
import FlareOperator.E2E.Tests.VCaptureResources
import FlareOperator.E2E.Tests.ReplicaRepair
import FlareOperator.E2E.Tests.ContinuousReplication
import FlareOperator.E2E.Tests.ContinuousReplicationLimits
import FlareOperator.E2E.Tests.HistoryContinuation
import FlareOperator.E2E.Tests.StatsCost
import FlareOperator.E2E.Tests.PrepareEvidence
import FlareOperator.E2E.Tests.NativeMetrics
import FlareOperator.E2E.Tests.BlueGreenMigration
import FlareOperator.E2E.Tests.VisibilityBench
import FlareOperator.E2E.Tests.PerfCompare
import FlareOperator.E2E.Tests.SeedLoad
import FlareOperator.E2E.Tests.SnapshotPushSeed
import FlareOperator.E2E.Tests.SnapshotPushTailFailClosed
import FlareOperator.E2E.Tests.ReadBalance
import FlareOperator.E2E.Tests.RestoreIsolated
import FlareOperator.E2E.Tests.NodeOpsSwitch
import FlareOperator.E2E.Tests.CordonReservation
import FlareOperator.E2E.Tests.ClientServingGate
import FlareOperator.E2E.Tests.HandoverWindowE2E
import FlareOperator.E2E.Tests.ApiserverOutage
import FlareOperator.E2E.Tests.FailoverOrder
import FlareOperator.E2E.Tests.FirstBuildBusyPool
import FlareOperator.E2E.Tests.WebhookTls
import FlareOperator.E2E.Tests.WalArchive
import FlareOperator.E2E.Tests.WalFollowRollover
import FlareOperator.E2E.Tests.WalFollowDrain
import FlareOperator.E2E.Tests.WalStandbyFollow
import FlareOperator.E2E.Tests.WalPreForwardFlip
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.E2E.Tests.WalStandbyHold
import FlareOperator.E2E.Tests.WalStandbyUpgrade
import FlareOperator.E2E.Tests.WalStandbyConcurrentSeed
import FlareOperator.E2E.Tests.WalStandbyMixedSeed
import FlareOperator.E2E.Tests.WalStandbySeedSpace
import FlareOperator.E2E.Tests.Rc81Rollback
import FlareOperator.E2E.Tests.WalPreGateMixed
import FlareOperator.E2E.Tests.WalStandbyRetire
import FlareOperator.E2E.Tests.WalStandbyDialRoll
import FlareOperator.E2E.Tests.WalStandbyCaps
import FlareOperator.E2E.Tests.WalStandbyRestore
import FlareOperator.E2E.Tests.WalStandbySplit
import FlareOperator.E2E.Tests.WalStandbyDialCount
import FlareOperator.E2E.Tests.SlowReconcileLease
import FlareOperator.E2E.Tests.FirstBuildWait
import FlareOperator.E2E.Tests.FirstBuildExistingCluster

open FlareOperator.E2E

def main (args : List String) : IO UInt32 :=
  e2eMain ([
    Tests.Failover.suite,
    Tests.FailoverOrder.suite,
    Tests.FirstBuildBusyPool.suite,
    Tests.FirstBuildBusyPool.suiteDroppedAdd,
    Tests.FirstBuildBusyPool.suiteStaleEvidence,
    Tests.SlowReconcileLease.suite,
    Tests.FirstBuildWait.suite,
    Tests.FirstBuildExistingCluster.suite,
    Tests.ReadBalance.suite,
    Tests.ScaleOutMaster.suite,
    Tests.ScaleOutSlave.suite,
    Tests.ScaleInSlave.suite,
    Tests.ScaleInMaster.suite,
    Tests.ReplaceNodes.suite,
    Tests.ClusterReplication.suite,
    Tests.PartitionReduction.suite,
    Tests.WalRetentionConfig.suite,
    Tests.StrictDurability.suite,
    Tests.WalBandwidthThrottle.suite,
    Tests.WalIncrementalSync.suite,
    Tests.WalPurgedFallback.suite,
    Tests.ResyncFailureSelfDemote.suite,
    Tests.OrphanScanPurge.suite,
    Tests.TerminatingPodHandling.suite,
    Tests.FailoverDuringReplication.suite,
    Tests.DataSurvivalFailover.suite,
    Tests.PvcDataSurvival.suite,
    Tests.BackupRestore.suite,
    Tests.CircuitBreaker.suite,
    Tests.OperatorRestart.suite,
    Tests.TopologyAuthority.suite,
    Tests.ReadTimeoutReload.suite,
    Tests.ClusterReplicationFaults.suite,
    Tests.ClusterReplicationFaults.perKeySuite,
    Tests.ClusterReplicationReseed.suite,
    Tests.ClusterReplicationRestartDump.suite,
    Tests.ClusterReplicationPerKeyOnly.suite,
    Tests.MigrationPerKeyOnly.suite,
    Tests.VCaptureResources.suite,
    Tests.ReplicaRepair.suite,
    Tests.ReplicaRepair.recreateStressSuite,
    Tests.ContinuousReplication.suite,
    Tests.ContinuousReplicationLimits.purgeSuite,
    Tests.ContinuousReplicationLimits.limitsSuite,
    Tests.ContinuousReplicationLimits.lagHoldSuite,
    Tests.ContinuousReplicationLimits.enableSuite,
    Tests.ContinuousReplicationLimits.lagHoldTmpfsSuite,
    Tests.ContinuousReplicationLimits.lagHoldExpirySuite,
    Tests.ContinuousReplicationLimits.enablePurgedSuite,
    Tests.ContinuousReplicationLimits.multiEnableSuite,
    Tests.ContinuousReplicationLimits.multiHoldSuite,
    Tests.ContinuousReplicationLimits.rebuildTmpfsSuite,
    Tests.ContinuousReplicationLimits.parkedSlotSuite,
    Tests.ContinuousReplicationLimits.redundantDiscardSuite,
    Tests.HistoryContinuation.walPinRestartSuite,
    Tests.HistoryContinuation.handoverSuite,
    Tests.HistoryContinuation.handoverSeqSpaceSuite,
    Tests.HistoryContinuation.handoverFollowOffSuite,
    Tests.HistoryContinuation.handoverRollingSuite,
    Tests.HistoryContinuation.recoveryReplaceSuite,
    Tests.HistoryContinuation.recoveryReplaceRefusedSuite,
    Tests.HistoryContinuation.recoveryUnfencedSuite,
    Tests.HistoryContinuation.recoveryBreakGlassSuite,
    Tests.HistoryContinuation.recoveryOperatorRestartSuite,
    Tests.ContinuousReplicationLimits.upgradeSuite,
    Tests.ContinuousReplicationLimits.identitySuite,
    Tests.ContinuousReplicationLimits.emptySourceSuite,
    Tests.ContinuousReplicationLimits.r3SourceChangeSuite,
    Tests.ContinuousReplicationLimits.copyProtectionSuite,
    Tests.ContinuousReplicationLimits.copyRetentionSuite,
    Tests.ContinuousReplicationLimits.copyRetentionConcurrencySuite,
    Tests.ContinuousReplicationLimits.r3UnreadableSuite,
    Tests.ContinuousReplicationLimits.promotionReasonsSuite,
    Tests.ContinuousReplicationLimits.promotionPrecommitSuite,
    Tests.RestoreIsolated.suite,
    Tests.RestoreIsolated.repeatSuite,
    Tests.ContinuousReplicationLimits.historyTrackingSuite,
    Tests.ContinuousReplicationLimits.promotionDisconnectedSuite,
    Tests.ContinuousReplicationLimits.promotionDisconnectedEmptySuite,
    Tests.ContinuousReplicationLimits.promotionProxyOnlySuite,
    Tests.ContinuousReplicationLimits.deadMasterPromoteSuite,
    Tests.ContinuousReplicationLimits.deadMasterPromoteTchSuite,
    Tests.StatsCost.suite,
    Tests.ContinuousReplicationLimits.historyHeldSuite,
    Tests.ContinuousReplicationLimits.historyIntentSuite,
    Tests.ContinuousReplicationLimits.forwardWindowSuite,
    Tests.ContinuousReplicationLimits.forwardWalSuite,
    Tests.ContinuousReplicationLimits.forwardStepSuite,
    Tests.ContinuousReplicationLimits.historyMasterlessSuite,
    Tests.ContinuousReplicationLimits.historyFirstBuildSuite,
    Tests.ContinuousReplicationLimits.reserveMeasureSuite,
    Tests.ContinuousReplicationLimits.lagHoldUnreadableSuite,
    Tests.ContinuousReplicationLimits.repairLedgerSuite,
    Tests.VisibilityBench.visibilityBenchSuite,
    Tests.PerfCompare.suite,
    Tests.SeedLoad.suite,
    Tests.ContinuousReplicationLimits.clusterInitSuite,
    Tests.ContinuousReplicationLimits.scaleSuite,
    Tests.ContinuousReplicationLimits.sustainedSuite,
    Tests.ContinuousReplicationLimits.outageSuite,
    Tests.ContinuousReplicationLimits.outageTmpfsSuite,
    Tests.PrepareEvidence.suite,
    Tests.NativeMetrics.suite,
    Tests.BlueGreenMigration.suite,
    Tests.SnapshotPushSeed.suite,
    Tests.SnapshotPushTailFailClosed.suite,
    Tests.WebhookTls.suite
  ] ++ Tests.NodeOpsSwitch.switchSuites ++ Tests.CordonReservation.suites ++ Tests.ClientServingGate.suites ++ Tests.HandoverWindowE2E.suites ++ [Tests.ApiserverOutage.suite, Tests.NodePlacementSpread.suite, Tests.OperatorMemoryBigNamespace.suite, Tests.WalArchive.suite, Tests.WalFollowRollover.suite, Tests.WalFollowDrain.suite, Tests.WalStandbyFollow.suite, Tests.WalPreForwardFlip.suite, Tests.WalStandbyCaps.suite, Tests.WalStandbyDial.suite, Tests.WalStandbyDialCount.suite, Tests.WalStandbyHold.suite, Tests.WalStandbyUpgrade.suite, Tests.WalStandbyConcurrentSeed.suite, Tests.WalStandbySeedSpace.suite, Tests.WalStandbyRetire.suite, Tests.WalStandbyRestore.suite, Tests.WalStandbySplit.suite] ++ Tests.WalStandbyMixedSeed.suites ++ Tests.WalStandbyDialRoll.suites ++ Tests.Rc81Rollback.suites ++ [Tests.WalPreGateMixed.suite, Tests.WalPreGateMixed.stopSuite]) args

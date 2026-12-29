/-
  UnitTests.lean — executable checks for the pure decision code.

  `lake build flare_unit && .lake/build/bin/flare_unit` runs them; a non-zero
  exit means a failure, and the register records the run like any other
  check (CHECK-03b). These are not proofs and not end-to-end evidence: they
  pin the decisions of StateMachine/ReplicaRepair.lean on the cases the
  E2E harness cannot stage deterministically — a master whose counter reset,
  a destination that resolves to nothing or to a master, a request held by
  a gate and released later, a completion that must not be accepted on a
  re-announced Active alone.

  Kept as many small definitions on purpose: one large `do` block of checks
  made the elaborator crawl.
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
import FlareOperatorTests.UnitTestsLedger
import FlareOperatorTests.UnitTestsLedgerAdopt
import FlareOperatorTests.UnitTestsLedgerAdvance
import FlareOperatorTests.UnitTestsEvidence
import FlareOperatorTests.UnitTestsConfigTopology
import FlareOperatorTests.UnitTestsActivation
import FlareOperatorTests.UnitTestsRepairSource
import FlareOperatorTests.UnitTestsTrace
import FlareOperatorTests.UnitTestsAuthority
import FlareOperatorTests.UnitTestsCopyRetention
import FlareOperatorTests.UnitTestsPromotion
import FlareOperatorTests.UnitTestsMigrationProbe
import FlareOperatorTests.UnitTestsHandover
import FlareOperatorTests.UnitTestsRolling
import FlareOperatorTests.UnitTestsAbsentWindow
import FlareOperatorTests.UnitTestsHandoverWindow
import FlareOperatorTests.UnitTestsContinuationWindow
import FlareOperatorTests.UnitTestsWindowApi
import FlareOperatorTests.UnitTestsLeaseView
import FlareOperatorTests.UnitTestsLeaseViewWindow
import FlareOperatorTests.UnitTestsReplacementRefuse
import FlareOperatorTests.UnitTestsNotReadyRejoin
import FlareOperatorTests.UnitTestsCasToken
import FlareOperatorTests.UnitTestsPerfRound
import FlareOperatorTests.UnitTestsHandoverWindowProto
import FlareOperatorTests.UnitTestsPlaceholderDrain
import FlareOperatorTests.UnitTestsTakeoverBeforeV1
import FlareOperatorTests.UnitTestsLedgerEpoch
import FlareOperatorTests.UnitTestsRestartWindow
import FlareOperatorTests.UnitTestsNodeGuard
import FlareOperatorTests.UnitTestsCountGate
import FlareOperatorTests.UnitTestsCountEnable
import FlareOperatorTests.UnitTestsPlacement
import FlareOperatorTests.UnitTestsFailover
import FlareOperatorTests.UnitTestsNodeMove
import FlareOperatorTests.UnitTestsNodeMoveVolume
import FlareOperatorTests.UnitTestsReservation
import FlareOperatorTests.UnitTestsMoveReadiness
import FlareOperatorTests.UnitTestsPlacedPods
import FlareOperatorTests.UnitTestsPodsByNode
import FlareOperatorTests.UnitTestsServingGate
import FlareOperatorTests.UnitTestsFence
import FlareOperatorTests.UnitTestsPass
import FlareOperatorTests.UnitTestsRealProc

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

-- one `for` per test module: past ~70 of them the default recursion depth is exceeded
set_option maxRecDepth 4096 in
def run : IO UInt32 := do
  let ctx : Ctx := { failures := ← IO.mkRef [], count := ← IO.mkRef 0 }
  for (name, ok) in FlareOperator.UnitTestsHandover.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsHandover.tickEndResults do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsHandover.barrierPollResultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsRolling.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsAbsentWindow.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsHandoverWindow.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsContinuationWindow.results do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsContinuationWindow.persistResultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsWindowApi.results do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsWindowApi.accountResultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsLeaseView.results do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsLeaseView.resultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsLeaseViewWindow.results do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsLeaseViewWindow.resultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsReplacementRefuse.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsNotReadyRejoin.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsCasToken.results do
    check ctx name ok
  for (name, ok) in ← FlareOperator.UnitTestsCasToken.resultsIO do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsPerfRound.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsHandoverWindowProto.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsPlaceholderDrain.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsTakeoverBeforeV1.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsLedgerEpoch.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsRestartWindow.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsNodeGuard.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsCountGate.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsCountEnable.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsPlacement.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsFailover.results do
    check ctx name ok
  for (name, ok) in (← FlareOperator.UnitTestsFailover.probeResults) do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsNodeMove.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsNodeMoveVolume.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsReservation.results ++ FlareOperator.UnitTestsReservation.proxyResults do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsMoveReadiness.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsPlacedPods.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsPodsByNode.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsServingGate.results do
    check ctx name ok
  for (name, ok) in FlareOperator.UnitTestsFence.results do
    check ctx name ok
  for (name, ok) in (← FlareOperator.UnitTestsPass.results) ++ (← FlareOperator.UnitTestsRealProc.results) do
    check ctx name ok
  checkApplyStdin ctx
  checkLoadWriterProgram ctx
  checkLoadWriterMix ctx
  checkObserve ctx
  checkRequestResolve ctx
  checkGate ctx
  checkReconstructingDefer ctx
  checkAdoptRecordedOutside ctx
  checkAdoptNeverDemoted ctx
  checkAdoptCompletes ctx
  checkAdoptSamePod ctx
  checkAdoptRecordedInPrepare ctx
  checkAdoptGrowth ctx
  checkAdoptRecreatedPod ctx
  checkAdoptShortPrepare ctx
  checkAdoptShortPrepareGuards ctx
  checkAdoptBeforePlan ctx
  checkAdoptPersistence ctx
  checkFollowOwnership ctx
  checkAdvanceHold ctx
  checkAdvanceComplete ctx
  checkJson ctx
  checkEpisodes ctx
  checkJudgeRefusals ctx
  checkJudgeAcceptance ctx
  checkStatsObservation ctx
  checkDeleteGate ctx
  checkFollowJudge ctx
  checkFollowClassify ctx
  checkFollowShaping ctx
  checkMemoryConfig ctx
  checkTopologyDelivery ctx
  checkBreakerUnavailable ctx
  checkTopologyObservation ctx
  checkTopologyMetrics ctx
  checkReactivation ctx
  checkFailoverLagHold ctx
  checkExMasterReturn ctx
  checkAttributedRejoin ctx
  checkNodeMapRecovery ctx
  checkRepairSource ctx
  checkPodRows ctx
  checkFollowConfirm ctx
  checkMasterMoved ctx
  checkLedgerObserve ctx
  checkHeldGrowth ctx
  checkLedgerObserveBoot ctx
  checkLedgerObserveNames ctx
  checkLedgerNewLineage ctx
  checkTraceParse ctx
  checkTraceMatch ctx
  checkTraceAmbiguity ctx
  checkStandbyTokenMatch ctx
  checkActivationOrder ctx
  checkSourceEligibility ctx
  checkRebuildConcurrency ctx
  checkHistoryContinuation ctx
  checkAuthoritativeHistory ctx
  checkAuthority29Transitions ctx
  checkRestoreProvenance ctx
  checkCopyDiscardApproval ctx
  checkRedundantCopy ctx
  checkPromotionEvidence ctx
  checkStaleR3Refill ctx
  checkStaleR3RefillUntracked ctx
  checkRecreatedEmptyMaster ctx
  checkDeadMasterPromote ctx
  checkMigrationForwardGate ctx
  checkSnapshotPushSwitch ctx
  checkIndexProbe ctx
  let failures ← ctx.failures.get
  let n ← ctx.count.get
  IO.println s!"1..{n}"
  if failures.isEmpty then
    IO.println s!"# {n} checks passed"
    return 0
  else
    IO.println s!"# FAILED: {failures}"
    return 1

end FlareOperator.UnitTests

def main : IO UInt32 := FlareOperator.UnitTests.run
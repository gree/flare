/-
  UnitTestsTakeoverBeforeV1.lean — E2E 49721868340, K7: a leader change before V1
  must not turn a planned delete into an unplanned failover. The old master pod
  was Terminating, the window (open, V1 never sent) was found interrupted by the
  new leader, abandoned (`abortBeforeFence`, no retry) and left to the one-map
  drain, which the startup grace switched off: the master exited after its
  preStop with a lagging replica to be promoted as the last resort.
    1. a window interrupted before V1, the old master readable and Terminating,
       is a fresh window (`reHandover`), V1 not sent yet;
    2. the grace does not switch off the drain of a Terminating node.
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.HandoverWindowProto
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.K8sReconciler

namespace FlareOperator.UnitTestsTakeoverBeforeV1

open FlareOperator FlareOperator.WindowProto FlareOperator.K8s FlareOperator.K8sReconciler

private def mk := "m:12121"
private def sk := "s:12121"
private def rk := "r:12121"

private def node (r : FlareRole) (st : FlareState) (p : Int) (nm : String) : FlareNode :=
  { serverName := nm, serverPort := 12121, role := r, state := st, partition := p }

-- the stored entry of K7: demoting, window opened, V1 never sent
private def beforeV1 : Handover.Entry :=
  { partition := 0, oldMaster := mk, successor := sk, oldUid := "uo", phase := .demoting, attempt := 1, gen := 4,
    v1 := none, oldBoot := some 7, demotedMs := 100, startedMs := 50, successorBinding := "us|b|c",
    hid := "h1", toEpoch := "e2", prepared := [(rk, "ur|b|c")] }

private def fresh : Handover.Entry := applyRecovery beforeV1 .reHandover 6 1000 none

private def graceState (cycles : Nat) : FlareReconcileState :=
  { reconcileStep := .AfterListPods, graceCycles := cycles }

private def pair : FlareClusterState :=
  ({ nodeMap := [(mk, node .Master .Active 0 "m"), (sk, node .Slave .Active 0 "s")], nodeMapVersion := 7 } : FlareClusterState).rebuildPartitionMap

private def listed (terminating unhealthy repairHeld : List String) : K8sResponse :=
  .PodListResponse [mk, sk] [] [] terminating [mk, sk] unhealthy repairHeld [] [] [] [] [] [] []

private def drainKeysAt (cycles : Nat) (terminating unhealthy repairHeld : List String) : List String :=
  let (s', _, _) := flareReconcileCore (listed terminating unhealthy repairHeld) (graceState cycles) pair
  s'.drainNodeKeys

private def deadKeysAt (cycles : Nat) (unhealthy : List String) : List String :=
  let (s', _, _) := flareReconcileCore (listed [] unhealthy []) (graceState cycles) pair
  s'.deadNodeKeys

private def obsAt (now : Nat) : Handover.Obs :=
  { nowMs := now, successorEligible := true, successorR3 := true, oldMapVersion := some 6, oldBoot := some 7 }

def results : List (String × Bool) := [
  ("K7: a window interrupted before V1 (old master readable, not at V1) whose pod is TERMINATING is a fresh window, whatever the successor's record (open / none / discarded)",
    recover true false true .opened true == .reHandover && recover true false true .none true == .reHandover
      && recover true false true .discarded true == .reHandover
      && recoverFor true true false true .opened true == .reHandover
      && recoverFor true true false true .discarded true == .reHandover),
  ("K7: before V1 the old master pod that is NOT terminating is still abandoned (it stays the master, the delete is refused and asked again), an unreadable one halts, a replaced / gone one is oldGone, a sealed successor goes on, a committed one is forward",
    recover true false true .opened false == .abortBeforeFence && recover true false true .discarded false == .abortBeforeFence
      && (match recover false false true .opened true with | .halt _ => true | _ => false)
      && recoverFor false true false true .opened true == .oldGone
      && recoverFor false true false true .discarded true == .oldGone
      && recoverFor true true false true .sealedRec true == .goOn && recoverFor true true false true .committed true == .forward),
  ("K7: the fresh window: demoting with V1 still unsent (the ordinary step sends it), the next attempt, a fresh demote time (own hid and deadline), the old window's records cleared, the takeover's generation, never a rollback (no noRollback marker, no vBack, no V1')",
    fresh.phase == .demoting && fresh.v1.isNone && fresh.vBack.isNone && fresh.v2.isNone && fresh.attempt == 2
      && fresh.demotedMs == 1000 && fresh.hid.isEmpty && fresh.prepared.isEmpty && fresh.toEpoch.isEmpty
      && !fresh.noRollback && !fresh.winDiscarded && fresh.gen == 6 && !Handover.rollbackDue fresh),
  ("K7: the entry is not abandoned: it is not aborted, so the one-map drain's hold on the old master stays (drainHeldKeys) and the retry bookkeeping does not apply",
    fresh.phase != .aborted && Handover.drainHeldKeys { entries := [fresh] } {} == [mk]),
  ("K7: the ledger's CAS accepts the fresh window over the stored one (same pod, next attempt, no V1/V2/V1' on either side, the new generation); a stale writer (attempt not +1, or older generation) is still refused",
    HandoverDrive.reHandoverAfter beforeV1 fresh
      && (match HandoverDrive.casAllowed { entries := [beforeV1] } fresh 1 with | .ok _ => true | .error _ => false)
      && !HandoverDrive.reHandoverAfter beforeV1 { fresh with attempt := 3 }
      && (match HandoverDrive.casAllowed { entries := [{ beforeV1 with gen := 7 }] } fresh 1 with | .ok _ => false | .error _ => true)),
  ("K7: the takeover's result is written before the tick goes on (next attempt under the won generation) and the tick goes on with it",
    takeoverResultNeedsWrite beforeV1 fresh && takeoverGoesOn fresh 6),
  ("K7: the ordinary step of the fresh window sends V1 (V1 not recorded yet), once the old master pod is still the one the window opened on; a gone pod is not handed anything",
    (Handover.step {} fresh (obsAt 1100)).2 == .send
      && (Handover.step {} fresh { obsAt 1100 with oldSameProcess := false }).1.phase != .demoting),
  ("K7: the grace drains a TERMINATING master (it cannot wait for the grace: its preStop ends at its own bound); every cycle of the grace, not only the last",
    drainKeysAt 100 [mk] [] [] == [mk] && drainKeysAt 1 [mk] [] [] == [mk] && drainKeysAt 100 [mk] [] [] == drainKeysAt 0 [mk] [] []),
  ("K7: the grace drains nothing that is not terminating, and a node a ledger holds (repairHeld: replica repair / the ordered handover in progress) is moved by that ledger, never by the drain",
    drainKeysAt 100 [] [] [] == [] && drainKeysAt 100 [mk] [] [mk] == [] && drainKeysAt 0 [mk] [] [mk] == []),
  ("K7: what the grace still protects: no dead node is detected during it (an unhealthy node is not failed over; the grace's dead-node rule is unchanged)",
    deadKeysAt 100 [mk] == [] && deadKeysAt 100 [mk, sk] == [])
]

end FlareOperator.UnitTestsTakeoverBeforeV1

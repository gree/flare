/-
  UnitTestsNotReadyRejoin.lean — a node that registers again inside the pass
  that marked it Down is not counted dead a second time (Issue
  flare-notready-streak-rejoin; full matrix 49737056685, client-serving-gate
  G11). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.Reconciler

namespace FlareOperator.UnitTestsNotReadyRejoin

open FlareOperator.K8s

private def node (h : String) (role : FlareRole) (st : FlareState) : String × FlareNode :=
  (s!"{h}:12121", ({ serverName := h, serverPort := 12121, role, state := st, partition := 0 } : FlareNode))

private def cs (ns : List (String × FlareNode)) : FlareClusterState :=
  { FlareClusterState.default with nodeMap := ns }

private def k (h : String) : String := s!"{h}:12121"

private def threshold : Nat := 6

private def unhealthy (l : List (String × Nat)) : List String :=
  (l.filter (·.2 ≥ threshold)).map Prod.fst

private def all3 : List String := [k "a", k "b", k "c"]

def results : List (String × Bool) :=
  let crd : FlareClusterView := { metadata := { name := "c" }, spec := { partitions := 1, replicas := 3 } }
  let stAct := cs [node "a" .Master .Active, node "b" .Slave .Active, node "c" .Slave .Active]
  -- pass A: c's streak reaches 6 and the pass commits it Down
  let stDown := cs [node "a" .Master .Active, node "b" .Slave .Active, node "c" .Slave .Down]
  -- the new flared registers inside the same pass: Down -> Prepare, then Active
  let (stPrep, _) := Reconciler.reconcileStep stDown crd (.NodeAdd "c" 12121)
  let left := Reconciler.leftActive stDown stPrep
  let passDown := [k "c"]
  -- what the pass records at its end: the map it ends on already has c Active
  let atEnd := K8sReconciler.downAtPassEnd passDown stAct
  let fresh := K8sReconciler.rejoinedAfterDown atEnd stAct ++ left
  let carried := K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct
  let reset := K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct fresh
  [ ("rejoin: a registration moves a Down node to Prepare (the premise of the case)",
      (stPrep.lookupNode (k "c")).map (·.state) == some FlareState.Prepare)
  , ("rejoin: leftActive counts Down -> Prepare (a new membership), as it counts Active -> Prepare",
      left == [k "c"] && Reconciler.leftActive stAct stPrep == [k "c"] && Reconciler.leftActive stAct stAct == [] && Reconciler.leftActive stDown stDown == [])
  , ("rejoin: the Down a pass committed is kept to the pass end although the node is Active in the map it ends on; the final map alone loses it",
      atEnd == [k "c"] && K8sReconciler.rejoinedAfterDown [] stAct == []
        && K8sReconciler.rejoinedAfterDown atEnd stAct == [k "c"])
  , ("rejoin: pass marks Down -> NodeAdd Down->Prepare -> Active -> the next pass starts the window again (old: 6 -> 7, dead; new: 1, not dead)",
      carried == [(k "c", 7)]
        && K8sReconciler.detectDeadNodesPure stAct all3 (unhealthy carried) == [k "c"]
        && reset == [(k "c", 1)]
        && K8sReconciler.detectDeadNodesPure stAct all3 (unhealthy reset) == [])
  , ("rejoin: either evidence alone resets (the commit record without the TCP record, and the TCP record without the commit record)",
      K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct (K8sReconciler.rejoinedAfterDown atEnd stAct) == [(k "c", 1)]
        && K8sReconciler.unreadyStreaks [(k "c", 6)] [k "c"] stAct left == [(k "c", 1)])
  , ("rejoin: no loosening — a node that stays NotReady without rejoining is counted dead after 6 passes",
      let s := (List.range threshold).foldl
        (fun acc _ => K8sReconciler.unreadyStreaks acc [k "c"] stAct
          (K8sReconciler.rejoinedAfterDown [] stAct ++ Reconciler.leftActive stAct stAct)) []
      s == [(k "c", threshold)]
        && K8sReconciler.detectDeadNodesPure stAct all3 (unhealthy s) == [k "c"])
  , ("rejoin: no loosening — a node still Down at the pass end is recorded once and does not reset anything; a node that rejoined resets only itself",
      K8sReconciler.downAtPassEnd [k "c"] stDown == [k "c"]
        && K8sReconciler.rejoinedAfterDown [k "c"] stDown == []
        && K8sReconciler.unreadyStreaks [(k "b", 5), (k "c", 6)] [k "b", k "c"] stAct fresh == [(k "b", 6), (k "c", 1)])
  ]

end FlareOperator.UnitTestsNotReadyRejoin

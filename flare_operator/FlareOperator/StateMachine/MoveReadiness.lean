/-
  StateMachine/MoveReadiness.lean — is the cluster built so that a cordon move
  can find a place (design CORDON-KEEP-PRECHECK-2026-12-08 v4, the user's
  "check the cluster's layout beforehand"). Pure; Main reads the nodes, pods
  and claims, calls `readiness` at creation and in every later reconcile
  (rate-limited) and publishes the result as the FlareCluster condition
  `NodeReplacementReady` (with the reason), an Event on a change and the gauge
  flare_operator_node_replacement_not_ready (alert FlareNodeReplacementNotReady).

  What is checked, per zone that hosts a flared pod (nodes without the zone
  label are one group):
    - a spare node: Ready, schedulable, holding no flared pod of this
      cluster, that a flared pod of the zone could be placed on (taints,
      nodeSelector, required nodeAffinity, free requests, podAntiAffinity —
      the same `nodeReject` the cordon move's plan uses);
    - the claims: the StorageClass can be read and a claim passes the reseed
      conditions (`assess`), so the zone's pod can still move when its
      volume cannot follow it.

  A PREDICTION, like the move's plan: no scheduler reservation and no proof
  that a CSI driver has capacity. The real failures (Unschedulable,
  ProvisioningFailed) are shown on the move itself.
-/
import FlareOperator.StateMachine.NodeMove

namespace FlareOperator.NodeMove

/-- The result: `ok`, or the reason (CamelCase, the condition's `reason`) and
    the message (what to add or change). -/
structure Readiness where
  ok : Bool := true
  reason : String := "Ready"
  message : String := ""
  deriving Repr, BEq, Inhabited

def readinessType : String := "NodeReplacementReady"

/-- the zone of a node ("" = no zone label) -/
def zoneOf (zoneKey : String) (n : NodeFact) : String := (n.labels.lookup zoneKey).getD ""

private def zoneName (z : String) : String := if z.isEmpty then "(no zone label)" else z

/-- Spare nodes of each zone with a flared pod; the zones with none are the
    findings. `flared` = this cluster's pods (node set: placed), `placed` =
    every pod of the cluster (for the free requests / anti-affinity). -/
def zoneFindings (zoneKey : String) (nodes : List NodeFact) (flared : List PodFact) (placed : List PodFact) : List String :=
  let withNode := flared.filter fun p => !p.done && !p.node.isEmpty
  let zoneOfNode := fun (name : String) => (nodes.find? (·.name == name)).map (zoneOf zoneKey)
  let zones := (withNode.filterMap fun p => zoneOfNode p.node).eraseDups
  zones.filterMap fun z =>
    let pods := withNode.filter fun p => zoneOfNode p.node == some z
    let znodes := nodes.filter fun n => zoneOf zoneKey n == z
    let occupied := fun (n : NodeFact) => withNode.any (·.node == n.name)
    let reasonOf := fun (n : NodeFact) =>
      if occupied n then some "already holds a flared pod"
      else pods.findSome? fun p => nodeReject nodes p placed n
    let spare := znodes.filter fun n => (reasonOf n).isNone
    if spare.isEmpty then
      some s!"zone {zoneName z} has no spare node for its {pods.length} flared pod(s) ({groupReasons (znodes.filterMap reasonOf)}); add a node to the zone (a node that holds no flared pod, with the pod's requests free)"
    else none

/-- Claim findings of the cluster's pods: a class that cannot be read, or a
    claim that cannot be re-created when its volume cannot follow the pod. -/
def volumeFindings (vols : List (String × Except String (List VolRead))) : List String :=
  (vols.filterMap fun (pod, r) =>
    match r with
    | .error e => some s!"the volumes of {pod} could not be read ({e})"
    | .ok vs =>
      let a := assess vs
      match a.reseedWhy with
      | some w => if a.plan.isNone then some s!"{pod}: a new volume cannot be made for it ({w})" else none
      | none => none).eraseDups

/-- The condition. `NoSpareNode` before `StorageNotReseedable`. -/
def readiness (zoneKey : String) (nodes : List NodeFact) (flared : List PodFact) (placed : List PodFact)
    (vols : List (String × Except String (List VolRead))) : Readiness :=
  let zs := zoneFindings zoneKey nodes flared placed
  let vs := volumeFindings vols
  if !zs.isEmpty then
    { ok := false, reason := "NoSpareNode",
      message := String.intercalate "; " (zs ++ vs) }
  else if !vs.isEmpty then
    { ok := false, reason := "StorageNotReseedable",
      message := String.intercalate "; " vs }
  else { ok := true, reason := "Ready",
         message := "every zone with a flared pod has a spare node, and the pods' volumes can be re-created" }

end FlareOperator.NodeMove

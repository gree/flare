/-
  StateMachine/MoveReadiness.lean — is the cluster built so that a cordon move
  can find a place (design CORDON-KEEP-PRECHECK-2026-12-08 v4, the user's
  "check the cluster's layout beforehand"). Pure; Main reads the nodes, pods
  and claims, calls `readiness` at creation and in every later reconcile
  (rate-limited) and publishes the result as the FlareCluster condition
  `NodeReplacementReady` (with the reason), an Event on a change and the gauge
  flare_operator_node_replacement_not_ready (alert FlareNodeReplacementNotReady).

  What is checked, for EACH flared pod (its node cordoned in the simulation):
    - a spare node: the plan `planMove` that the cordon move itself makes
      (the same function, so a True here never meets a blocked plan on the
      same facts) offers a keep node or a reseed node that holds no flared pod
      of this cluster: the pod's own PV nodeAffinity, the StorageClass
      allowedTopologies, taints, nodeSelector, required nodeAffinity, free
      requests (effective: init containers, sidecars, overhead; a quantity
      that cannot be understood is unknown and fails closed), podAntiAffinity.
      A finding names the pod and its zone;
    - the claims: the StorageClass can be read and a claim passes the reseed
      conditions (`assess`), so the pod can still move when its volume cannot
      follow it. A claim that only keeps (cannot be re-created) is
      StorageNotReseedable even if a keep node exists: the move could then
      not fall back when the kept volume's node never comes back.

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

/-- One finding per flared pod that has no place to go. The pod is judged by
    the cordon move's own plan (`planMove`: its PV nodeAffinity, the
    StorageClass allowedTopologies, requests incl. init / sidecar / overhead,
    taints, nodeSelector, nodeAffinity, podAntiAffinity) with the node it is
    on cordoned; the places are the plan's keep nodes and reseed nodes (every
    fitting node for a pod without a claim), less the nodes that hold a flared
    pod of this cluster (a spare node). A pod whose volumes could not be read
    is left to `volumeFindings`. `flared` = this cluster's pods, `placed` =
    every pod (free requests, anti-affinity). -/
def podFindings (zoneKey : String) (nodes : List NodeFact) (flared : List PodFact) (placed : List PodFact)
    (vols : List (String × Except String (List VolRead))) : List String :=
  let withNode := flared.filter fun p => !p.done && !p.node.isEmpty
  let occupied := fun (n : NodeFact) => withNode.any (·.node == n.name)
  withNode.filterMap fun p =>
    let v : Except String (List VolRead) := (vols.lookup p.name).getD (.ok [])
    match v with
    | .error _ => none
    | .ok _ =>
      let z := zoneName ((nodes.find? (·.name == p.node)).map (zoneOf zoneKey) |>.getD "")
      let cordoned := nodes.map fun n => if n.name == p.node then { n with unschedulable := true } else n
      let plan := planMove cordoned p placed v
      let cands := (plan.candidates cordoned p placed).filter fun nm => !withNode.any (·.node == nm)
      if !cands.isEmpty then none
      else
        let why := match plan.choice with
          | .blocked w => w
          | .noVolume => groupReasons (cordoned.filterMap fun n =>
              if occupied n then some "already holds a flared pod" else nodeReject cordoned p placed n)
          | _ => groupReasons (cordoned.filterMap fun n =>
              if occupied n then some "already holds a flared pod"
              else match nodeReject cordoned p placed n with
                | some w => some w
                | none => if (plan.candidates cordoned p placed).contains n.name then none else some "outside its volume's reach")
        some s!"pod {p.name} in zone {zoneName z} has no spare node ({why}); add a node it can run on (a node that holds no flared pod, with the pod's requests free, inside its volume's zone)"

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
  let zs := podFindings zoneKey nodes flared placed vols
  let vs := volumeFindings vols
  if !zs.isEmpty then
    { ok := false, reason := "NoSpareNode",
      message := String.intercalate "; " (zs ++ vs) }
  else if !vs.isEmpty then
    { ok := false, reason := "StorageNotReseedable",
      message := String.intercalate "; " vs }
  else { ok := true, reason := "Ready",
         message := "every flared pod has a spare node (by the move's own plan), and the pods' volumes can be re-created" }

end FlareOperator.NodeMove

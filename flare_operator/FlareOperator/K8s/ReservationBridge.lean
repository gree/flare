/-
  K8s/ReservationBridge.lean — the cluster reads and writes of the capacity
  reservation (design-cordon-reservation §3, §4.1, §4.6, §6). Thin: every
  decision is in StateMachine/CordonReservation.lean. A read that fails is an
  `.error` (never an empty list); the create / delete are the only writes.
-/
import Lean.Data.Json
import FlareOperator.Kubectl
import FlareOperator.K8s.Bridge
import FlareOperator.StateMachine.CordonReservation

namespace FlareOperator.ReservationBridge

open Lean
open FlareOperator.Kubectl
open FlareOperator.NodeMove
open FlareOperator.CordonReservation

/-- a reservation pod as listed -/
structure Listed where
  name : String
  pod : RsvPod
  fact : PodFact
  /-- the flared pod it was made for (label) -/
  forPod : String
  deriving Repr, BEq

private def jstr (j : Json) (path : List String) : String :=
  match (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)) with
  | some (Json.str x) => x
  | _ => ""

private def jat (j : Json) (path : List String) : Json :=
  (path.foldl (fun (acc : Option Json) k => acc.bind fun x => (x.getObjVal? k).toOption) (some j)).getD Json.null

private def items (j : Json) : List Json :=
  match j.getObjVal? "items" with | .ok (Json.arr a) => a.toList | _ => []

/-- The reservation pods of one cluster (label `flare.gree.net/reservation=<cluster>`), finished ones included. -/
def listReservationPods (cluster ns : String) : IO (Except String (List Listed)) := do
  match ← kubectl ["get", "pods", "-n", ns, "-l", reservationSelector cluster, "-o", "json"] with
  | .error e => return .error s!"reservation pods unreadable: {e}"
  | .ok out =>
    match Json.parse out with
    | .error _ => return .error "the reservation pod list did not parse"
    | .ok j =>
      return .ok ((items j).map fun it =>
        { name := jstr it ["metadata", "name"],
          pod := { uid := jstr it ["metadata", "uid"], phase := jstr it ["status", "phase"],
                   terminating := !(jstr it ["metadata", "deletionTimestamp"]).isEmpty,
                   node := jstr it ["spec", "nodeName"] },
          fact := PodFact.ofJson it,
          forPod := jstr it ["metadata", "labels", labelFor] })

/-- How many reservation pods exist in all namespaces (maxTotal). -/
def countAllReservationPods : IO (Except String Nat) := do
  match ← kubectl ["get", "pods", "-A", "-l", labelReservation, "-o", "name"] with
  | .error e => return .error s!"reservation pods (all namespaces) unreadable: {e}"
  | .ok out => return .ok ((out.splitOn "\n").filter (fun l => !l.trim.isEmpty)).length

/-- the live pod, raw -/
def readPodJson (pod ns : String) : IO (Except String Json) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"pod {pod} unreadable: {e}"
  | .ok out => match Json.parse out with
    | .ok j => return .ok j
    | .error _ => return .error s!"pod {pod} did not parse"

/-- Create the reservation pod. `AlreadyExists` is adoption (the name is
    deterministic per attempt): it counts as done. -/
def createPod (podJson : Json) : IO (Except String Unit) := do
  match ← kubectlApplyManifest (toString podJson) "create" with
  | .ok _ => return .ok ()
  | .error e =>
    if (e.splitOn "AlreadyExists").length > 1 then return .ok ()
    else return .error e

/-- the value of a PriorityClass (none = not readable / missing) -/
def readPriorityClass (name : String) : IO (Except String Int) := do
  match ← kubectl ["get", "priorityclass", name, "-o", "jsonpath={.value}"] with
  | .error e => return .error s!"PriorityClass {name}: {e}"
  | .ok out => match out.trim.toInt? with
    | some v => return .ok v
    | none => return .error s!"PriorityClass {name} has no readable value"

/-- the FlareCluster's uid (owner of the reservation pods) -/
def readClusterUid (crName ns : String) : IO (Except String String) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
  | .error e => return .error s!"FlareCluster uid: {e}"
  | .ok out => if out.trim.isEmpty then return .error "FlareCluster uid is empty" else return .ok out.trim

/-- The StatefulSet and the template of its update revision (the
    ControllerRevision `status.updateRevision`), as `primeFacts` wants them.
    Each failure stays in its own place: nothing is substituted. -/
def readTemplate (sts ns : String) : IO TemplateRead := do
  match ← kubectl ["get", "statefulset", sts, "-n", ns, "-o", "json"] with
  | .error e => return { sts := .error e }
  | .ok out =>
    match Json.parse out with
    | .error _ => return { sts := .error "the StatefulSet did not parse" }
    | .ok j =>
      let rev := jstr j ["status", "updateRevision"]
      if rev.isEmpty then return { sts := .ok j }
      else
        match ← kubectl ["get", "controllerrevision", rev, "-n", ns, "-o", "json"] with
        | .error _ => return { sts := .ok j }
        | .ok rout =>
          match Json.parse rout with
          | .error _ => return { sts := .ok j }
          | .ok rj =>
            let t := jat rj ["data", "spec", "template"]
            return { sts := .ok j, revisionTemplate := if t == Json.null then none else some t }

/-- the StatefulSet that owns a pod (from its ownerReferences) -/
def stsOf (live : Json) : String :=
  match jat live ["metadata", "ownerReferences"] with
  | Json.arr a => (a.toList.find? fun o => jstr o ["kind"] == "StatefulSet").map (jstr · ["name"]) |>.getD ""
  | _ => ""

end FlareOperator.ReservationBridge

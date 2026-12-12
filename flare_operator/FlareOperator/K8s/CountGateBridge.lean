/-
  K8s/CountGateBridge.lean — the IO side of the durable-count gate
  (StateMachine/CountGate.lean, docs/design-durable-key-count.md 5.7): read the
  readers' evidence from the cluster and record the verdict in the CR status.

  Read-only except for `status.countFloor` and the `DurableCountGate` condition.
  Nothing here starts, stops or changes a pod, and nothing emits a Merge.
-/
import FlareOperator.K8s.Bridge
import FlareOperator.StateMachine.CountGate

namespace FlareOperator.K8s.CountGateBridge

open FlareOperator.CountGate
open FlareOperator.Kubectl
open FlareOperator.K8s.Bridge

/-- The last stats read of each pod INCARNATION (name, UID, imageID, containerID):
    a read is never reused for another incarnation of the same name. -/
initialize podCapCache : IO.Ref CapCache ← IO.mkRef []

/-- how many pods' stats one pass reads (the rest are served from the cache and
    judged by their age): a pass must stay short -/
def probesPerPass : Nat := 8

/-- `spec` and `metadata.generation` of the CR. -/
def readSpec (crName ns : String) : IO (Except String (Lean.Json × Nat)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"CR read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"CR JSON did not parse: {e}"
    | .ok j =>
      let gen := (((j.getObjValD "metadata").getObjValAs? Nat "generation").toOption).getD 0
      return .ok (j.getObjValD "spec", gen)

/-- True when the spec asks for anything of the gate (the feature is opt-in: a
    cluster that never mentions it is not probed). -/
def specMentionsGate (spec : Lean.Json) : Bool :=
  (spec.getObjVal? "countGate").isOk || (spec.getObjVal? "durableCount").isOk

/-- Is the durable counter requested in the CR now (none: the CR cannot be read)?
    The node guard asks this only when the last pass cannot be relied on. -/
def readDurableRequested (crName ns : String) : IO (Option Bool) := do
  match ← readSpec crName ns with
  | .error _ => return none
  | .ok (spec, _) => return some (specMentionsGate spec && (Spec.fromSpecJson spec).durableCount)

private def listJson (resources : String) (ns selector : String) : IO (Except String Lean.Json) := do
  match ← kubectl ["get", resources, "-n", ns, "-l", selector, "-o", "json"] with
  | .error e => return .error e
  | .ok out =>
    match Lean.Json.parse out with
    | .ok j => return .ok j
    | .error e => return .error s!"{resources} JSON did not parse: {e}"

/-- The images of every workload that could open this cluster's data or WAL:
    the StatefulSet template, backup / restore tools, and the migration's. -/
def readRefs (crName ns : String) : IO (Except String (List ImageRef)) := do
  let kinds := "statefulsets,cronjobs,jobs,deployments"
  let a ← listJson kinds ns s!"flare.gree.net/cluster={crName}"
  let b ← listJson kinds ns "flare.gree.net/migration"
  match a, b with
  | .ok ja, .ok jb => return .ok (parseWorkloadImages ja false ++ parseWorkloadImages jb true)
  | .error e, _ => return .error s!"workloads: {e}"
  | _, .error e => return .error s!"migration workloads: {e}"

/-- The pods' stats (refreshed a few per pass) and their images. The pod set and
    every identity field come from one list read; the pods are listed again after the
    probes, and unless both lists give the same incarnations the whole pass is unknown. -/
def readPods (crName ns : String) (nowMs : Nat) : IO (Except String (List PodReport)) := do
  let sel := s!"app=flare,cluster={crName}"
  let live ← match ← listJson "pods" ns sel with
    | .ok j => pure (parsePodIdents j)
    | .error e => return .error s!"pods: {e}"
  let cache := pruneCache (← podCapCache.get) live
  -- the incarnations never read first, then the oldest read; an incomplete
  -- identity is not probed (it stays unknown)
  let order := (live.filter (·.complete)).toArray.qsort fun x y =>
    ((cachedRead cache x).map (·.2)).getD 0 < ((cachedRead cache y).map (·.2)).getD 0
  let mut probed : CapCache := []
  let mut n := 0
  for p in order.toList do
    if n >= probesPerPass then break
    n := n + 1
    let cap : Option Nat ← match ← queryPodStats p.name ns "stats" with
      | .ok out => pure (parseStatsCap out)
      | .error _ => pure none
    probed := (p, (cap, nowMs)) :: probed
  let after : Option (List PodIdent) ← match ← listJson "pods" ns sel with
    | .ok j => pure (some (parsePodIdents j))
    | .error _ => pure none
  let (reports, fresh) := reconcilePass (some live) after probed cache nowMs
  podCapCache.set fresh
  match reports with
  | some r => return .ok r
  | none => return .error "pods: the pod set or an identity changed during the pass (or the second list failed): readers unknown"

/-- Everything the gate judges, as of this pass. -/
def collect (crName ns : String) (nowMs : Nat) : IO (Except String (Input × Bool)) := do
  match ← readSpec crName ns with
  | .error e => return .error e
  | .ok (spec, gen) =>
    if !specMentionsGate spec then return .ok ({ generation := gen, observedGeneration := gen, pods := [], refs := [], spec := {} }, false)
    else
      match ← readRefs crName ns, ← readPods crName ns nowMs with
      | .ok refs, .ok pods =>
        -- the generation is re-read AFTER the evidence: a spec edit during the
        -- reads leaves the evidence for the older generation, and the gate says so
        match ← readSpec crName ns with
        | .ok (_, gen2) =>
          return .ok ({ generation := gen2, observedGeneration := gen, pods, refs, spec := Spec.fromSpecJson spec }, true)
        | .error e => return .error e
      | .error e, _ => return .error e
      | _, .error e => return .error e

/-- `status.countFloor` (merge patch on the status subresource) and the condition. -/
def writeStatus (crName ns : String) (r : Result) (i : Input) (requested : Bool) : IO Bool := do
  let now := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
  let patch := (Lean.Json.mkObj [("status", Lean.Json.mkObj [("countFloor", r.toStatusJson i now)])]).compress
  match ← kubectl ["patch", "flarecluster", crName, "-n", ns, "--subresource=status", "--type=merge", "-p", patch] with
  | .error e =>
    IO.eprintln s!"[flare-operator] warning: status.countFloor is not written: {e}"
    return false
  | .ok _ =>
    setStatusCondition crName ns conditionType r.conditionStatus (r.conditionReason requested) r.conditionMessage

end FlareOperator.K8s.CountGateBridge

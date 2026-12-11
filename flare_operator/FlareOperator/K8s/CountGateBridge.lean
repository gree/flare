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

/-- One pod's last stats read: the cap (none = unreadable) and when (mono ms). -/
initialize podCapCache : IO.Ref (List (String × (Option Nat × Nat))) ← IO.mkRef []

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

/-- The pods' stats (refreshed a few per pass) and their images. -/
def readPods (crName ns : String) (nowMs : Nat) : IO (Except String (List PodReport)) := do
  let pods ← match ← listFlaredPodsE crName ns with
    | .ok ps => pure ps
    | .error e => return .error s!"pods: {e}"
  let ids ← match ← listJson "pods" ns s!"app=flare,cluster={crName}" with
    | .ok j => pure (parsePodImageIds j)
    | .error _ => pure []
  let cache ← podCapCache.get
  -- the pods never read first, then the oldest read
  let order := pods.toArray.qsort fun x y =>
    ((cache.lookup x.name).map (·.2)).getD 0 < ((cache.lookup y.name).map (·.2)).getD 0
  let mut fresh := cache.filter fun (n, _) => pods.any (·.name == n)
  let mut n := 0
  for p in order.toList do
    if n >= probesPerPass then break
    n := n + 1
    let cap : Option Nat ← match ← queryPodStats p.name ns "stats" with
      | .ok out => pure (parseStatsCap out)
      | .error _ => pure none
    fresh := (p.name, (cap, nowMs)) :: fresh.filter (·.1 != p.name)
  podCapCache.set fresh
  return .ok (pods.map fun p =>
    let e := fresh.lookup p.name
    { name := p.name, imageId := (ids.lookup p.name).getD "",
      cap := e.bind (·.1), ageSec := match e with | some (_, ts) => (nowMs - ts) / 1000 | none => 0 })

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

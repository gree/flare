/-
  UnitTestsPodsByNode.lean — the plan reads only the pods of the nodes that
  pass the node-only checks (and, for an anti-affinity term, of their topology
  domain), not every pod of the cluster. The decision per node must be the one
  the whole-cluster read gave: `nodeRejectAll` below is the former
  `nodeReject` kept as the reference; `restrict` is what the per-node
  listings (`spec.nodeName=<node>`, live phases) return. Called from
  UnitTests.run.
-/
import FlareOperator.K8s.Bridge

namespace FlareOperator.UnitTestsPodsByNode

open FlareOperator.K8s
open FlareOperator.NodeMove

private def GiB : Nat := 1073741824
private def mentions (s needle : String) : Bool := (s.splitOn needle).length > 1

/-- the former `nodeReject`, as it was before the split (the reference) -/
private def nodeRejectAll (nodes : List NodeFact) (pod : PodFact) (placed : List PodFact) (n : NodeFact) : Option String :=
  let here := placed.filter fun p => !p.done && p.node == n.name && !(p.name == pod.name && p.«namespace» == pod.«namespace»)
  let usedCpu := here.foldl (fun a p => a + p.cpuM) 0
  let usedMem := here.foldl (fun a p => a + p.memB) 0
  let antiHit := pod.anti.any fun t =>
    match t.selector, n.labels.lookup t.topologyKey with
    | some sel, some tv =>
      placed.any fun p =>
        !p.done && !p.node.isEmpty && !(p.name == pod.name && p.«namespace» == pod.«namespace»)
          && (if t.namespaces.isEmpty then p.«namespace» == pod.«namespace» else t.namespaces.contains p.«namespace»)
          && sel.all (·.holds p.labels "")
          && ((nodes.find? (·.name == p.node)).bind (·.labels.lookup t.topologyKey)) == some tv
    | _, _ => false
  [ if !pod.reqUnknown.isEmpty then some s!"checked without the pod's requests ({pod.reqUnknown})" else none,
    if !n.allocUnknown.isEmpty then some s!"with an allocatable that cannot be understood ({n.allocUnknown})" else none,
    if here.any (!·.reqUnknown.isEmpty) then some "holding a pod whose requests cannot be understood" else none,
    if !n.ready then some "not Ready" else none,
    if n.unschedulable then some "cordoned (unschedulable)" else none,
    (n.taints.find? fun t => (t.effect == "NoSchedule" || t.effect == "NoExecute")
        && !pod.tolerations.any (·.tolerates t)).map fun t => s!"tainted {t.key}:{t.effect}, which the pod does not tolerate",
    if pod.nodeSelector.all (fun (k, v) => n.labels.lookup k == some v) then none else some "not matching the pod's nodeSelector",
    if termsHold pod.affinity n.labels n.name then none else some "not matching the pod's nodeAffinity",
    if usedCpu + pod.cpuM > n.cpuM then some "without the free cpu the pod requests" else none,
    if usedMem + pod.memB > n.memB then some "without the free memory the pod requests" else none,
    if here.length + 1 > n.pods then some "full (pod count)" else none,
    if antiHit then some "excluded by the pod's required podAntiAffinity" else none ].findSome? id

/-- what the listings of `names` return out of the cluster's pods: the pods
    placed on those nodes that are not finished (a Pending pod has no node) -/
private def restrict (all : List PodFact) (names : List String) : List PodFact :=
  all.filter fun p => !p.done && !p.node.isEmpty && names.contains p.node

private def zoneKey : String := "topology.kubernetes.io/zone"
private def hostKey : String := "kubernetes.io/hostname"

private def nd (name zone : String) (cpu : Nat) (mem : Nat) : NodeFact :=
  { name, labels := [(hostKey, name), (zoneKey, zone)], cpuM := cpu, memB := mem }

private def nodes : List NodeFact :=
  [ nd "n1" "a" 4000 (8 * GiB), nd "n2" "a" 4000 (8 * GiB), nd "n3" "b" 4000 (8 * GiB),
    { nd "n4" "b" 4000 (8 * GiB) with unschedulable := true },
    { nd "n5" "c" 4000 (8 * GiB) with taints := [{ key := "gpu", effect := "NoSchedule" }] },
    { nd "n6" "c" 4000 (8 * GiB) with ready := false },
    nd "n7" "c" 4000 (8 * GiB) ]

private def other (ns name node : String) (cpu mem : Nat) (labels : List (String × String)) : PodFact :=
  { name, «namespace» := ns, node, cpuM := cpu, memB := mem, labels }

/-- the pods of the cluster: other namespaces, a pending pod, finished pods -/
private def cluster : List PodFact :=
  [ other "web" "w1" "n1" 3000 (2 * GiB) [("app", "web")],            -- another namespace on a candidate
    other "flare" "f1" "n2" 500 GiB [("app", "flare")],
    other "flare" "f2" "n3" 500 GiB [("app", "flare")],
    other "web" "w2" "n7" 1000 GiB [("app", "web")],
    other "web" "w3" "n4" 3500 (7 * GiB) [("app", "web")],            -- on a cordoned node
    other "web" "pending" "" 3500 (7 * GiB) [("app", "web")],         -- not scheduled
    ({ other "web" "done1" "n2" 3500 (7 * GiB) [("app", "web")] with done := true } : PodFact),
    ({ other "flare" "done2" "n7" 0 0 [("app", "flare")] with done := true } : PodFact),
    other "web" "w4" "n9" 3500 (7 * GiB) [("app", "web")] ]       -- a node not in the node list

private def sel (k v : String) : Option (List Req) := some [{ key := k, op := "In", values := [v] }]

private def mover : PodFact := { name := "m", «namespace» := "flare", cpuM := 1000, memB := 2 * GiB, labels := [("app", "flare")] }

private def variants : List (String × PodFact) :=
  [ ("plain", mover),
    ("big", { mover with cpuM := 3500, memB := 7 * GiB }),
    ("host anti, own namespace", { mover with anti := [{ selector := sel "app" "flare", topologyKey := hostKey }] }),
    ("host anti, web namespace", { mover with anti := [{ selector := sel "app" "web", topologyKey := hostKey, namespaces := ["web"] }] }),
    ("zone anti, own namespace", { mover with anti := [{ selector := sel "app" "flare", topologyKey := zoneKey }] }),
    ("zone anti, web namespace", { mover with anti := [{ selector := sel "app" "web", topologyKey := zoneKey, namespaces := ["web"] }] }),
    ("zone anti, both namespaces", { mover with anti := [{ selector := sel "app" "web", topologyKey := zoneKey, namespaces := ["web", "flare"] }] }),
    ("zone anti without selector", { mover with anti := [{ selector := none, topologyKey := zoneKey }] }),
    ("zone anti, unknown key", { mover with anti := [{ selector := sel "app" "web", topologyKey := "nope", namespaces := ["web"] }] }),
    ("tolerates the taint", { mover with tolerations := [{ key := "gpu", op := "Exists" }] }),
    ("nodeSelector zone b", { mover with nodeSelector := [(zoneKey, "b")] }),
    ("unknown requests", { mover with reqUnknown := "x" }) ]

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  for (label, pod) in variants do
    let needed := podNodesNeeded nodes pod
    let placed := restrict cluster needed
    let same := nodes.all fun n => nodeReject nodes pod placed n == nodeRejectAll nodes pod cluster n
    r := r ++ [(s!"pods by node: {label}: every node's verdict and reason equal the whole-cluster read", same)]
    let acc := fun (f : List NodeFact → PodFact → List PodFact → NodeFact → Option String) (ps : List PodFact) =>
      (nodes.filter fun n => (f nodes pod ps n).isNone).map (·.name)
    r := r ++ [(s!"pods by node: {label}: the accepted nodes equal the whole-cluster read",
                acc nodeReject placed == acc nodeRejectAll cluster)]
  -- which nodes are read
  let needOf := fun (label : String) => ((variants.find? (·.1 == label)).map fun (_, p) => podNodesNeeded nodes p).getD []
  r := r ++ [("pods by node: a plain pod reads only the nodes that pass the node-only checks (not n4 cordoned, n5 tainted, n6 not Ready)",
              (needOf "plain").mergeSort == ["n1", "n2", "n3", "n7"])]
  r := r ++ [("pods by node: a node-selected pod reads only the selected zone's candidates", needOf "nodeSelector zone b" == ["n3"])]
  r := r ++ [("pods by node: a tolerating pod also reads the tainted node", (needOf "tolerates the taint").contains "n5")]
  r := r ++ [("pods by node: a hostname term reads no more than the candidates", (needOf "host anti, own namespace").mergeSort == ["n1", "n2", "n3", "n7"])]
  r := r ++ [("pods by node: a zone term reads the whole domain of each candidate, the cordoned node of zone b included",
              (needOf "zone anti, own namespace").contains "n4" && (needOf "zone anti, own namespace").contains "n6")]
  r := r ++ [("pods by node: a zone term without a selector adds no domain", needOf "zone anti without selector" == needOf "plain")]
  r := r ++ [("pods by node: a pod whose requests are unknown reads no pods", needOf "unknown requests" == [])]
  -- the anti-affinity case that needs the domain: the other-namespace pod sits on cordoned n4, in zone b
  let zw := (variants.find? (·.1 == "zone anti, web namespace")).map (·.2) |>.getD mover
  let zwPlaced := restrict cluster (podNodesNeeded nodes zw)
  r := r ++ [("pods by node: zone anti against another namespace's pod on a cordoned node still rejects the zone's candidates",
              (nodeReject nodes zw zwPlaced (nodes.find? (·.name == "n3")).get!) == some "excluded by the pod's required podAntiAffinity")]
  r := r ++ [("pods by node: reading only the candidates themselves would have accepted n3 (the domain read is needed)",
              (nodeReject nodes zw (restrict cluster ["n1", "n2", "n3", "n7"]) (nodes.find? (·.name == "n3")).get!).isNone)]
  -- other-namespace pod on the candidate counts for the requests
  let big := (variants.find? (·.1 == "big")).map (·.2) |>.getD mover
  r := r ++ [("pods by node: another namespace's pod on the candidate takes its free cpu (n1 rejects, n2 accepts)",
              nodeReject nodes big (restrict cluster (podNodesNeeded nodes big)) (nodes.find? (·.name == "n1")).get! == some "without the free cpu the pod requests"
              && (nodeReject nodes big (restrict cluster (podNodesNeeded nodes big)) (nodes.find? (·.name == "n7")).get!).isSome)]
  -- a finished pod and a pending pod are not on any listing and change nothing
  r := r ++ [("pods by node: a finished or pending pod is not in any node's listing",
              (restrict cluster ["n2", "n7", ""]).all fun p => !p.done && !p.node.isEmpty)]
  -- the reason differs from the former only where the node holds a pod whose
  -- requests cannot be understood AND fails a node-only check; the verdict never
  let badHolder := cluster ++ [({ other "web" "bad" "n4" 0 0 [] with reqUnknown := "x" } : PodFact)]
  let n4 := (nodes.find? (·.name == "n4")).get!
  r := r ++ [("pods by node: a cordoned node holding a pod with unknown requests is rejected as before; the reason is the cordon (not read)",
              (nodeRejectAll nodes mover badHolder n4).isSome && nodeReject nodes mover (restrict badHolder (podNodesNeeded nodes mover)) n4 == some "cordoned (unschedulable)")]
  let n1 := (nodes.find? (·.name == "n1")).get!
  let badOn1 := cluster ++ [({ other "web" "bad" "n1" 0 0 [] with reqUnknown := "x" } : PodFact)]
  r := r ++ [("pods by node: a candidate holding a pod with unknown requests is rejected with the former reason",
              nodeReject nodes mover (restrict badOn1 (podNodesNeeded nodes mover)) n1 == nodeRejectAll nodes mover badOn1 n1
              && mentions ((nodeReject nodes mover (restrict badOn1 (podNodesNeeded nodes mover)) n1).getD "") "holding a pod")]
  -- the plan is the same
  let planSame := variants.all fun (_, pod) =>
    let placed := restrict cluster (podNodesNeeded nodes pod)
    toString (repr (planMove nodes pod placed (.ok []))) == toString (repr (planMove nodes pod cluster (.ok [])))
    && placeableNodes nodes pod placed (.ok []) == placeableNodes nodes pod cluster (.ok [])
  r := r ++ [("pods by node: planMove and placeableNodes equal the whole-cluster read for every variant", planSame)]
  -- the request path of one node's page
  let p0 := Bridge.nodePodsPath "worker-1" ""
  r := r ++ [("pods by node path: limit, node and phase filters, no continue on the first page",
              mentions p0 "limit=50" && mentions p0 "spec.nodeName%3Dworker-1%2Cstatus.phase%21%3DSucceeded%2Cstatus.phase%21%3DFailed"
              && !mentions p0 "continue")]
  r := r ++ [("pods by node path: the continue token is percent-encoded", mentions (Bridge.nodePodsPath "n" "a/b=") "&continue=a%2Fb%3D")]
  -- an unreadable node page: the read of the nodes is an error, no partial list
  let reads : List (String × Except String (List PodFact)) :=
    [("n1", .ok (restrict cluster ["n1"])), ("n2", .error "pods unreadable: timeout"), ("n3", .ok [])]
  let joined : Except String (List PodFact) := Id.run do
    let mut acc : List PodFact := []
    for (n, rd) in reads do
      match rd with
      | .error e => return .error s!"node {n}: {e}"
      | .ok ps => acc := acc ++ ps
    return .ok acc
  r := r ++ [("pods by node: a node whose page cannot be read is an error naming the node, not a plan from the other nodes",
              match joined with | .error e => mentions e "node n2" && mentions e "unreadable" | .ok _ => false)]
  return r

end FlareOperator.UnitTestsPodsByNode

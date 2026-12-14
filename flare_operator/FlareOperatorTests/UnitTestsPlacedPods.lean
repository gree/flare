/-
  UnitTestsPlacedPods.lean — the paged pod list of `Bridge.readPlacedPods`
  (the operator reads other workloads' pods a page at a time, never the whole
  cluster's pods as one JSON tree): a page gives the same facts as the same
  pods in one list, the pages joined give the whole list, a finished pod
  left out of the list changes no node's verdict, and the request path
  carries the limit, the phase filter and the continue token encoded.
  Called from UnitTests.run.
-/
import Lean.Data.Json
import FlareOperator.K8s.Bridge

namespace FlareOperator.UnitTestsPlacedPods

open Lean
open FlareOperator.K8s
open FlareOperator.NodeMove

private def GiB : Nat := 1073741824
private def mentions (s needle : String) : Bool := (s.splitOn needle).length > 1

private def ctr (cpu mem : Option String) (restart : Option String := none) : Json :=
  let reqs := (cpu.map fun c => [("cpu", Json.str c)]).getD [] ++ (mem.map fun m => [("memory", Json.str m)]).getD []
  Json.mkObj ([("name", Json.str "c")]
    ++ (if reqs.isEmpty then [] else [("resources", Json.mkObj [("requests", Json.mkObj reqs)])])
    ++ (restart.map fun r => [("restartPolicy", Json.str r)]).getD [])

private def pod (ns name node phase : String) (cs ics : List Json) (labels : List (String × String)) : Json :=
  Json.mkObj
    [ ("metadata", Json.mkObj [("name", Json.str name), ("namespace", Json.str ns),
        ("labels", Json.mkObj (labels.map fun (k, v) => (k, Json.str v))),
        -- what a big web pod carries and the plan never reads
        ("annotations", Json.mkObj [("blob", Json.str (String.mk (List.replicate 4000 'x')))])]),
      ("spec", Json.mkObj ([("containers", Json.arr cs.toArray)]
        ++ (if ics.isEmpty then [] else [("initContainers", Json.arr ics.toArray)])
        ++ (if node.isEmpty then [] else [("nodeName", Json.str node)]))),
      ("status", Json.mkObj [("phase", Json.str phase)]) ]

private def page (items : List Json) (cont : String) : Json :=
  Json.mkObj [("kind", Json.str "PodList"), ("apiVersion", Json.str "v1"), ("items", Json.arr items.toArray),
    ("metadata", Json.mkObj (if cont.isEmpty then [] else [("continue", Json.str cont)]))]

/-- a page read as `readPlacedPods` reads it: facts and the continue token, or an error -/
private def parsePage (j : Json) : List PodFact × String :=
  match PodFact.pageOfJson j with | .ok r => r | .error _ => ([], "<error>")
private def rejected (j : Json) : Bool := (PodFact.pageOfJson j).toBool == false

/-- `readPlacedPods`' loop over already-fetched pages: the first malformed page is
    an error, never a partial list. -/
private def joinPages (pgs : List Json) : Except String (List PodFact) := do
  let mut acc : List PodFact := []
  let mut idx := 0
  for pg in pgs do
    match PodFact.pageOfJson pg with
    | .error e => throw s!"page {idx}: {e}"
    | .ok (ps, next) =>
      acc := acc ++ ps
      if next.isEmpty then return acc
    idx := idx + 1
  throw "the list did not end"

private def pods : List Json :=
  [ pod "web" "w1" "n1" "Running" [ctr (some "500m") (some "1Gi"), ctr (some "250m") (some "512Mi")] [] [("app", "web")],
    -- an init container larger than the sum of the containers
    pod "web" "w2" "n1" "Running" [ctr (some "100m") (some "128Mi")]
      [ctr (some "2") (some "4Gi") none] [("app", "web"), ("tier", "front")],
    -- a restartable init container (sidecar) adds to the containers
    pod "web" "w3" "n2" "Running" [ctr (some "100m") (some "128Mi")]
      [ctr (some "50m") (some "64Mi") (some "Always")] [],
    -- no requests at all
    pod "batch" "b1" "n2" "Running" [ctr none none] [] [("job", "x")],
    -- an init container whose restartPolicy is not understood
    pod "batch" "b2" "n2" "Running" [ctr (some "1") (some "1Gi")] [ctr (some "1") (some "1Gi") (some "Never")] [],
    -- a Pending pod without a node
    pod "web" "w4" "" "Pending" [ctr (some "1") (some "1Gi")] [] [("app", "web")] ]

private def finished : Json :=
  pod "batch" "done1" "n1" "Succeeded" [ctr (some "3") (some "6Gi")] [] [("job", "old")]

private def nd (name : String) (cpu : Nat) (mem : Nat) : NodeFact :=
  { name, labels := [("kubernetes.io/hostname", name)], cpuM := cpu, memB := mem }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let whole := (pods.map PodFact.ofJson)
  -- one page = the same facts as the pods of a whole list
  let (p1, c1) := parsePage (page pods "")
  r := r ++ [("placed pods: a page gives the facts of its pods, in order, and no continue on the last page",
              p1 == whole && c1 == "" && p1.length == 6)]
  -- pages joined = the whole list; the continue token is read
  let (a, ca) := parsePage (page (pods.take 2) "tok-1=")
  let (b, cb) := parsePage (page (pods.drop 2 |>.take 2) "tok-2")
  let (c, cc) := parsePage (page (pods.drop 4) "")
  r := r ++ [("placed pods: pages joined are the whole list; each page's continue token is returned",
              a ++ b ++ c == whole && ca == "tok-1=" && cb == "tok-2" && cc == "")]
  -- the requests are understood as before (init containers, sidecars, none, unknown)
  r := r ++ [("placed pods: containers add up (750m, 1.5Gi)",
              whole[0]!.cpuM == 750 && whole[0]!.memB == GiB + GiB / 2 && whole[0]!.reqUnknown.isEmpty)]
  r := r ++ [("placed pods: an init container above the sum of the containers is the request (2, 4Gi)",
              whole[1]!.cpuM == 2000 && whole[1]!.memB == 4 * GiB)]
  r := r ++ [("placed pods: a restartable init container adds to the containers (150m, 192Mi)",
              whole[2]!.cpuM == 150 && whole[2]!.memB == 192 * 1048576)]
  r := r ++ [("placed pods: missing requests are 0 and known",
              whole[3]!.cpuM == 0 && whole[3]!.memB == 0 && whole[3]!.reqUnknown.isEmpty)]
  r := r ++ [("placed pods: an unknown init restartPolicy is flagged, not guessed",
              !whole[4]!.reqUnknown.isEmpty)]
  r := r ++ [("placed pods: node, namespace, name and labels are kept; a pod without a node has none",
              whole[1]!.node == "n1" && whole[1]!.«namespace» == "web" && whole[1]!.name == "w2"
              && whole[1]!.labels == [("app", "web"), ("tier", "front")] && whole[5]!.node == "")]
  -- a page that is not a pod list is rejected, never an empty last page
  let obj := Json.mkObj
  r := r ++ [("placed pods: a {} page is rejected", rejected (obj []))]
  r := r ++ [("placed pods: a Status object page is rejected",
              rejected (obj [("kind", Json.str "Status"), ("status", Json.str "Failure"),
                             ("code", Json.num 500)]))]
  r := r ++ [("placed pods: a page whose kind is not a string is rejected",
              rejected (obj [("kind", Json.num 1), ("items", Json.arr #[]), ("metadata", obj [])]))]
  r := r ++ [("placed pods: items that is not an array is rejected",
              rejected (obj [("items", Json.str "x"), ("metadata", obj [])]))]
  r := r ++ [("placed pods: a missing items is rejected", rejected (obj [("metadata", obj [])]))]
  r := r ++ [("placed pods: metadata that is not an object is rejected",
              rejected (obj [("items", Json.arr #[]), ("metadata", Json.str "x")]))]
  r := r ++ [("placed pods: a missing metadata is rejected", rejected (obj [("items", Json.arr #[])]))]
  r := r ++ [("placed pods: a continue that is not a string is rejected",
              rejected (obj [("items", Json.arr #[]), ("metadata", obj [("continue", Json.num 7)])]))]
  r := r ++ [("placed pods: a pod that is not an object is rejected, not skipped",
              rejected (page (pods.take 2 ++ [Json.str "x"]) ""))]
  r := r ++ [("placed pods: a PodList page with kind, an empty continue and no items is a valid empty last page",
              parsePage (obj [("kind", Json.str "PodList"), ("apiVersion", Json.str "v1"), ("items", Json.arr #[]),
                              ("metadata", obj [("continue", Json.str "")])]) == ([], ""))]
  -- a malformed page in the middle of a valid sequence: an error, no partial list
  let good1 := page (pods.take 2) "tok-1"
  let good3 := page (pods.drop 2) ""
  let mid := joinPages [good1, obj [("kind", Json.str "Status")], good3]
  r := r ++ [("placed pods: a malformed middle page is an error naming the page, no partial list",
              match mid with
              | .error e => mentions e "page 1"
              | .ok _ => false)]
  -- the items are validated, not only checked to be objects: a missing or mistyped
  -- field must not become an empty value (no requests, no anti-affinity)
  let w1 := pods.head!
  let set (j : Json) (path : List String) (v : Json) : Json :=
    let rec go (j : Json) : List String → Json
      | [] => v
      | k :: rest => match j with
        | Json.obj _ => j.setObjVal! k (go ((j.getObjVal? k).toOption.getD (Json.mkObj [])) rest)
        | _ => j
    go j path
  let drop (j : Json) (path : List String) : Json :=
    match path.getLast? with
    | none => j
    | some last =>
      let parent := path.dropLast
      let rec get (j : Json) : List String → Json
        | [] => j
        | k :: rest => get ((j.getObjVal? k).toOption.getD Json.null) rest
      match get j parent with
      | Json.obj kvs => set j parent (Json.obj (kvs.erase compare last))
      | _ => j
  let bad (item : Json) (field : String) : Bool :=
    match PodFact.pageOfJson (page [w1, item] "") with
    | .error e => mentions e "item 1" && mentions e field
    | .ok _ => false
  let badCtr (c : Json) (field : String) : Bool :=
    bad (set w1 ["spec", "containers"] (Json.arr #[c])) field
  r := r ++ [("placed pods: items:[{}] is rejected", rejected (page [obj []] ""))]
  r := r ++ [("placed pods: a pod without metadata.name is rejected, naming the path",
              bad (drop w1 ["metadata", "name"]) "pod.metadata.name")]
  r := r ++ [("placed pods: a pod without metadata.namespace is rejected",
              bad (drop w1 ["metadata", "namespace"]) "pod.metadata.namespace")]
  r := r ++ [("placed pods: a pod without spec is rejected", bad (drop w1 ["spec"]) "pod.spec")]
  r := r ++ [("placed pods: a pod without status.phase is rejected",
              bad (drop w1 ["status", "phase"]) "pod.status.phase")]
  r := r ++ [("placed pods: spec.containers missing is rejected",
              bad (drop w1 ["spec", "containers"]) "pod.spec.containers")]
  r := r ++ [("placed pods: spec.containers empty is rejected",
              bad (set w1 ["spec", "containers"] (Json.arr #[])) "pod.spec.containers")]
  r := r ++ [("placed pods: spec.containers not an array is rejected",
              bad (set w1 ["spec", "containers"] (Json.str "x")) "pod.spec.containers")]
  r := r ++ [("placed pods: a container that is not an object is rejected",
              badCtr (Json.str "x") "pod.spec.containers[0]")]
  r := r ++ [("placed pods: a container without a name is rejected",
              badCtr (obj []) "pod.spec.containers[0].name")]
  r := r ++ [("placed pods: a numeric requests.cpu (hides the request) is rejected",
              badCtr (obj [("name", Json.str "c"),
                           ("resources", obj [("requests", obj [("cpu", Json.num 2)])])])
                "pod.spec.containers[0].resources.requests.cpu")]
  r := r ++ [("placed pods: a requests.memory that is not a quantity is rejected",
              badCtr (obj [("name", Json.str "c"),
                           ("resources", obj [("requests", obj [("memory", Json.str "lots")])])])
                "pod.spec.containers[0].resources.requests.memory")]
  r := r ++ [("placed pods: resources that is not an object is rejected",
              badCtr (obj [("name", Json.str "c"), ("resources", Json.str "x")])
                "pod.spec.containers[0].resources")]
  r := r ++ [("placed pods: an init container with a numeric request is rejected",
              bad (set w1 ["spec", "initContainers"]
                    (Json.arr #[obj [("name", Json.str "i"),
                      ("resources", obj [("requests", obj [("cpu", Json.num 1)])])]]))
                "pod.spec.initContainers[0]")]
  r := r ++ [("placed pods: a numeric spec.overhead value is rejected",
              bad (set w1 ["spec", "overhead"] (obj [("cpu", Json.num 1)])) "pod.spec.overhead.cpu")]
  r := r ++ [("placed pods: spec.nodeName of the wrong type is rejected",
              bad (set w1 ["spec", "nodeName"] (Json.num 3)) "pod.spec.nodeName")]
  r := r ++ [("placed pods: labels of the wrong type are rejected",
              bad (set w1 ["metadata", "labels"] (obj [("app", Json.num 1)])) "pod.metadata.labels.app")]
  r := r ++ [("placed pods: a nodeSelector that is not a string map is rejected",
              bad (set w1 ["spec", "nodeSelector"] (obj [("disk", Json.bool true)])) "pod.spec.nodeSelector.disk")]
  r := r ++ [("placed pods: tolerations that are not objects are rejected",
              bad (set w1 ["spec", "tolerations"] (Json.arr #[Json.str "x"])) "pod.spec.tolerations[0]")]
  let anti (sel : Json) (tk : Option Json := some (Json.str "kubernetes.io/hostname")) : Json :=
    set w1 ["spec", "affinity"]
      (obj [("podAntiAffinity", obj [("requiredDuringSchedulingIgnoredDuringExecution",
        Json.arr #[obj ([("labelSelector", sel)] ++ (tk.map fun t => [("topologyKey", t)]).getD [])])])])
  let apath := "pod.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution[0]"
  r := r ++ [("placed pods: anti-affinity matchExpressions that is not an array is rejected",
              bad (anti (obj [("matchExpressions", Json.str "x")])) (apath ++ ".labelSelector.matchExpressions"))]
  r := r ++ [("placed pods: anti-affinity expression values that are not strings are rejected",
              bad (anti (obj [("matchExpressions", Json.arr #[obj [("key", Json.str "app"),
                    ("operator", Json.str "In"), ("values", Json.arr #[Json.num 1])]])]))
                (apath ++ ".labelSelector.matchExpressions[0].values[0]"))]
  r := r ++ [("placed pods: anti-affinity matchLabels that is not a string map is rejected",
              bad (anti (obj [("matchLabels", obj [("app", Json.num 1)])])) (apath ++ ".labelSelector.matchLabels.app"))]
  r := r ++ [("placed pods: an anti-affinity labelSelector that is not an object is rejected",
              bad (anti (Json.str "x")) (apath ++ ".labelSelector"))]
  r := r ++ [("placed pods: an anti-affinity term without topologyKey is rejected",
              bad (anti (obj [("matchLabels", obj [("app", Json.str "web")])]) none) (apath ++ ".topologyKey"))]
  r := r ++ [("placed pods: a node affinity term whose matchExpressions is not an array is rejected",
              bad (set w1 ["spec", "affinity"]
                    (obj [("nodeAffinity", obj [("requiredDuringSchedulingIgnoredDuringExecution",
                      obj [("nodeSelectorTerms", Json.arr #[obj [("matchExpressions", Json.str "x")]])])])]))
                "nodeSelectorTerms[0].matchExpressions")]
  -- well-formed optional fields are accepted and read as before
  let okAnti := anti (obj [("matchLabels", obj [("app", Json.str "web")]),
                           ("matchExpressions", Json.arr #[obj [("key", Json.str "tier"),
                             ("operator", Json.str "In"), ("values", Json.arr #[Json.str "front"])]])])
  r := r ++ [("placed pods: a well-formed anti-affinity pod is accepted with its selector",
              match PodFact.pageOfJson (page [okAnti] "") with
              | .ok ([f], _) => f.anti.length == 1 && f.anti.head!.topologyKey == "kubernetes.io/hostname"
                                && f.anti.head!.selector.map List.length == some 2
              | _ => false)]
  r := r ++ [("placed pods: a pod without any optional field is accepted",
              match PodFact.pageOfJson (page [pod "a" "p" "" "Pending" [ctr none none] [] []] "") with
              | .ok ([f], _) => f.node == "" && f.labels == [] && f.anti.isEmpty && f.tolerations.isEmpty
              | _ => false)]
  -- how a PodList is recognised: kind and apiVersion
  let valid := page [w1] ""
  r := r ++ [("placed pods: a page without kind is rejected", rejected (match valid with | Json.obj kvs => Json.obj (kvs.erase compare "kind") | j => j))]
  r := r ++ [("placed pods: a page of kind Status is rejected, naming the kind",
              match PodFact.pageOfJson (valid.setObjVal! "kind" (Json.str "Status")) with
              | .error e => mentions e "Status" | .ok _ => false)]
  r := r ++ [("placed pods: a page without apiVersion is rejected",
              rejected (match valid with | Json.obj kvs => Json.obj (kvs.erase compare "apiVersion") | j => j))]
  r := r ++ [("placed pods: a page of another apiVersion is rejected",
              rejected (valid.setObjVal! "apiVersion" (Json.str "v2"))) ]
  -- a malformed item in the middle page of a valid sequence: an error, no partial list
  let badItem := drop (pods[2]!) ["metadata", "name"]
  let midBad := joinPages [good1, page [pods[2]!, badItem] "tok-2", good3]
  r := r ++ [("placed pods: a malformed item in the middle page is an error naming page and item, no partial list",
              match midBad with
              | .error e => mentions e "page 1" && mentions e "item 1" && mentions e "metadata.name"
              | .ok _ => false)]
  r := r ++ [("placed pods: a malformed single pod (readPodFact) is rejected",
              (PodFact.ofJsonChecked (obj [])).toBool == false && (PodFact.ofJsonChecked w1).toBool)]
  r := r ++ [("placed pods: the same pages, valid, join to the whole list",
              match joinPages [good1, page (pods.drop 2 |>.take 2) "tok-2", page (pods.drop 4) ""] with
              | .ok l => l == whole
              | .error _ => false)]
  r := r ++ [("placed pods: a sequence that never ends is an error",
              (joinPages [good1]).toBool == false)]
  -- a finished pod left out of the list changes no node's verdict
  let withDone := whole ++ [PodFact.ofJson finished]
  let mover : PodFact := { name := "m", «namespace» := "flare", cpuM := 1000, memB := 2 * GiB }
  let nodes := [nd "n1" 8000 (16 * GiB), nd "n2" 4000 (8 * GiB), nd "n3" 4000 (8 * GiB)]
  let same := nodes.all fun n => nodeReject nodes mover withDone n == nodeReject nodes mover whole n
  r := r ++ [("placed pods: leaving finished pods out gives the same verdict on every node", same)]
  let tight := [nd "n1" 5500 (11 * GiB)]
  r := r ++ [("placed pods: a finished pod's requests are not counted (n1 fits only if done1 is ignored)",
              (nodeReject tight mover withDone (tight.head!)).isNone)]
  -- the request path
  let p0 := Bridge.placedPodsPath ""
  r := r ++ [("placed pods path: limit, phase filter, no continue on the first page",
              mentions p0 "limit=50" && mentions p0 "status.phase%21%3DSucceeded%2Cstatus.phase%21%3DFailed"
              && !mentions p0 "continue")]
  let p1 := Bridge.placedPodsPath "ab/c+d="
  r := r ++ [("placed pods path: the continue token is percent-encoded",
              mentions p1 "&continue=ab%2Fc%2Bd%3D")]
  -- the cluster's own pods are read through the API, so the answer is a PodList
  -- (kubectl get -o json returns a client-side List, which pageOfJson refuses)
  let fp := Bridge.flaredPodsPath "c1" "ns1"
  r := r ++ [("flared pods path: namespaced pods endpoint with the cluster's label selector",
              fp.startsWith "/api/v1/namespaces/ns1/pods?labelSelector=" && mentions fp "app%3Dflare%2Ccluster%3Dc1"
              && !mentions fp "limit")]
  let kubectlList := Json.mkObj [("apiVersion", Json.str "v1"), ("kind", Json.str "List"), ("metadata", Json.mkObj []), ("items", Json.arr #[])]
  r := r ++ [("flared pods: a kubectl client-side List is not a PodList (why the read goes through --raw)",
              match PodFact.pageOfJson kubectlList with | .error _ => true | .ok _ => false)]
  return r

end FlareOperator.UnitTestsPlacedPods

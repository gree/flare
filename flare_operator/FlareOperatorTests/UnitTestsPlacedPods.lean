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
  Json.mkObj [("items", Json.arr items.toArray),
    ("metadata", Json.mkObj (if cont.isEmpty then [] else [("continue", Json.str cont)]))]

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
  let (p1, c1) := PodFact.pageOfJson (page pods "")
  r := r ++ [("placed pods: a page gives the facts of its pods, in order, and no continue on the last page",
              p1 == whole && c1 == "" && p1.length == 6)]
  -- pages joined = the whole list; the continue token is read
  let (a, ca) := PodFact.pageOfJson (page (pods.take 2) "tok-1=")
  let (b, cb) := PodFact.pageOfJson (page (pods.drop 2 |>.take 2) "tok-2")
  let (c, cc) := PodFact.pageOfJson (page (pods.drop 4) "")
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
  -- an empty or malformed page is no pod, not a crash
  r := r ++ [("placed pods: a page without items has no pods",
              (PodFact.pageOfJson (Json.mkObj [])).1.isEmpty)]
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
  return r

end FlareOperator.UnitTestsPlacedPods

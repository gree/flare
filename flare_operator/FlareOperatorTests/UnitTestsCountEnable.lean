/-
  UnitTestsCountEnable.lean — checks of StateMachine/CountEnable.lean (the operator's
  automatic, ordered enable of the durable live-key count, docs/durable-key-count-s2.md)
  and of its hook into StateMachine/Rolling.lean. Called from UnitTests.run.
-/
import FlareOperator.StateMachine.CountEnable
import FlareOperator.StateMachine.Rolling

namespace FlareOperator.UnitTestsCountEnable

open FlareOperator.CountGate
open FlareOperator.CountEnable
open Lean (Json)

private def dg (c : Char) : String := "sha256:" ++ String.mk (List.replicate 64 c)
private def img (c : Char) : String := "registry.example/flared@" ++ dg c

private def statsWith (line : String) : String :=
  "STAT curr_items 3\r\n" ++ (if line.isEmpty then "" else line ++ "\r\n") ++ "STAT count_cap 1\r\nEND\r\n"

private def pod (n : String) (part : Int) (master : Bool) (s : Seen) : PodObs :=
  { name := n, uid := "u-" ++ n, partition := part, isMaster := master, seen := s }

private def names (l : List PodObs) : List String := l.map (·.name)

/-- the S1 gate's inputs, every reader capable -/
private def goodInput : Input :=
  { generation := 7, observedGeneration := 7,
    pods := [ { name := "n-0", imageId := img 'a', cap := some 2 }, { name := "n-1", imageId := img 'a', cap := some 2 } ],
    refs := [ { kind := "template", name := "StatefulSet/n-nodes/flared", image := img 'a' } ],
    spec := { gateConfigured := true, rollbackImage := img 'a',
              images := [ { digest := dg 'a', cap := 2 } ],
              consumers := [ { name := "wal-standby", owner := "ops", how := "replication stream", cap := some 2,
                               evidence := "hello count_cap=2", toleratesMerge := true } ],
              inventoryRev := 3, inventoryAcceptedRev := 3 } }

private def cand (n : String) (rev : String) (armDue : Bool := false) : Rolling.Candidate :=
  { name := n, nodeKey := n ++ ":12121", uid := "u-" ++ n, revision := rev, ready := true, terminating := false, armDue }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- what a pod says
  r := r ++ [("count enable: STAT durable_count off|armed|ready is read; a complete reply without it is a flared before S2; a cut-off one is unread",
    parseStatsDurable (statsWith "STAT durable_count off") == .state .off
      && parseStatsDurable (statsWith "STAT durable_count armed") == .state .armed
      && parseStatsDurable (statsWith "STAT durable_count ready") == .state .ready
      && parseStatsDurable (statsWith "") == .absent
      && parseStatsDurable "STAT durable_count ready\r\n" == .unread
      && parseStatsDurable "" == .unread
      && parseStatsDurable (statsWith "STAT durable_count bogus") == .absent)]
  -- the gate decides: one reader below the floor or unknown -> the gate is closed -> nothing is armed
  let allOff := [ pod "n-0" 0 true (.state .off), pod "n-1" 0 false (.state .off) ]
  let open_ := (evaluate goodInput).gateOpen
  let capOf := fun (i : Input) => (evaluate i).verifiedCap
  let lacksCap : Input := { goodInput with pods := [ { name := "n-0", imageId := img 'a', cap := some 2 }, { name := "n-1", imageId := img 'a', cap := some 0 } ] }
  -- an S1 pod runs an image the table does not list (the table says what each digest was built as)
  let s1Pod : Input := { goodInput with pods := [ { name := "n-0", imageId := img 'a', cap := some 2 }, { name := "n-1", imageId := img 'c', cap := some 1 } ] }
  let unreadPod : Input := { goodInput with pods := [ { name := "n-0", imageId := img 'a', cap := some 2 }, { name := "n-1", imageId := img 'a', cap := none } ] }
  let tagTemplate : Input := { goodInput with refs := [ { kind := "template", name := "StatefulSet/n-nodes/flared", image := "registry.example/flared:v2" } ] }
  let noInventory : Input := { goodInput with spec := { goodInput.spec with inventoryAcceptedRev := 0 } }
  r := r ++ [("count enable: the gate open arms the pods; a reader without the cap, an unread pod, a tag-only template or an unaccepted inventory arms none",
    open_ && capOf goodInput == 2 && !(armPlan open_ (capOf goodInput) allOff 8).isEmpty
      && (armPlan (evaluate lacksCap).gateOpen (capOf lacksCap) allOff 8).isEmpty
      && (armPlan (evaluate unreadPod).gateOpen (capOf unreadPod) allOff 8).isEmpty
      && (armPlan (evaluate tagTemplate).gateOpen (capOf tagTemplate) allOff 8).isEmpty
      && (armPlan (evaluate noInventory).gateOpen (capOf noInventory) allOff 8).isEmpty)]
  -- S1 readers tolerate what is emitted (the S1 gate is open) but cannot open an emitting copy: nothing is armed
  r := r ++ [("count enable: the S1 gate may be open with a reader at count_cap 1, but arming needs every reader at 2 (an S1 pod / tool / rollback image would refuse the marker)",
    (evaluate s1Pod).gateOpen && capOf s1Pod == 1 && (armPlan (evaluate s1Pod).gateOpen (capOf s1Pod) allOff 8).isEmpty
      && !armDue true 1 (pod "a" 0 false (.state .armed)))]
  -- order: replicas first, a master last
  let two := [ pod "m-0" 0 true (.state .off), pod "r-0" 0 false (.state .off), pod "m-1" 1 true (.state .off), pod "r-1" 1 false (.state .ready) ]
  r := r ++ [("count enable: a replica is armed at once; a master only when every other pod of its partition is ready",
    names (armPlan true 2 two 8) == ["r-0", "m-1"])]
  r := r ++ [("count enable: a master waits while a replica of its partition is armed (restart pending) or unread; absent (before S2) does not block it",
    (armPlan true 2 [ pod "m" 0 true (.state .off), pod "r" 0 false (.state .armed) ] 8).isEmpty
      && (armPlan true 2 [ pod "m" 0 true (.state .off), pod "r" 0 false .unread ] 8).isEmpty
      && names (armPlan true 2 [ pod "m" 0 true (.state .off), pod "r" 0 false .absent ] 8) == ["m"]
      && names (armPlan true 2 [ pod "m" 0 true (.state .off), pod "r" 0 false (.state .ready), pod "s" 0 false .absent ] 8) == ["m"])]
  r := r ++ [("count enable: a replica of ANOTHER partition does not hold a master back",
    names (armPlan true 2 [ pod "m" 0 true (.state .off), pod "r" 0 false (.state .ready), pod "x" 1 false (.state .armed) ] 8) == ["m"])]
  r := r ++ [("count enable: proxies (no data), unread pods, armed and ready pods are never armed; no state is armed twice",
    (armPlan true 2 [ pod "p" (-1) false (.state .off), pod "u" 0 false .unread, pod "a" 0 false (.state .armed), pod "y" 0 false (.state .ready), pod "z" 0 false .absent ] 8).isEmpty)]
  r := r ++ [("count enable: at most maxPerPass pods per pass, replicas before masters",
    names (armPlan true 2 [ pod "r1" 0 false (.state .off), pod "r2" 0 false (.state .off), pod "r3" 1 false (.state .off), pod "m" 2 true (.state .off) ] 2) == ["r1", "r2"])]
  r := r ++ [("count enable: a closed gate arms nothing and nothing is due",
    (armPlan false 2 allOff 8).isEmpty && !armDue false 2 (pod "a" 0 false (.state .armed)))]
  r := r ++ [("count enable: only an armed pod that holds data and is not ready waits for its restart",
    armDue true 2 (pod "a" 0 false (.state .armed)) && !armDue true 2 (pod "o" 0 false (.state .off))
      && !armDue true 2 (pod "y" 0 false (.state .ready)) && !armDue true 2 (pod "p" (-1) false (.state .armed))
      && !armDue true 2 (pod "x" 0 false .unread))]
  r := r ++ [("count enable: complete when every pod that holds data is ready or cannot be armed",
    complete [ pod "a" 0 true (.state .ready), pod "b" 0 false .absent, pod "p" (-1) false (.state .off) ]
      && !complete [ pod "a" 0 true (.state .ready), pod "b" 0 false (.state .armed) ]
      && !complete [ pod "a" 0 true .unread ])]
  -- the token
  let t := armToken "flare-a" 1 3 (img 'a')
  r := r ++ [("count enable: the token is v1:<floor>:<inventoryRev>:<hash> and follows what the gate judged",
    t.startsWith "v1:1:3:" && ((t.splitOn ":").length == 4)
      && t != armToken "flare-b" 1 3 (img 'a') && t != armToken "flare-a" 1 4 (img 'a')
      && t != armToken "flare-a" 1 3 (img 'b') && t == armToken "flare-a" 1 3 (img 'a'))]
  r := r ++ [("count enable: only armed|already is a success of the arm command",
    armSucceeded "STAT durable_count_result armed\r\nEND\r\n" && armSucceeded "STAT durable_count_result already\r\nEND\r\n"
      && !armSucceeded "STAT durable_count_result refused:floor\r\nEND\r\n"
      && !armSucceeded "STAT durable_count_result failed\r\nEND\r\n" && !armSucceeded "ERROR\r\n" && !armSucceeded ""
      && parseArmReply "STAT durable_count_result refused:token\r\nEND\r\n" == some "refused:token")]
  -- the request is the configured gate, not a switch
  let specJson : Json := Json.mkObj [("countGate", Json.mkObj [("rollbackImage", Json.str (img 'a'))])]
  let specNone : Json := Json.mkObj [("replicas", Json.num 3)]
  r := r ++ [("count enable: configuring spec.countGate IS the request (no durableCount switch needed); a cluster without it is not requested",
    (Spec.fromSpecJson specJson).requested && (Spec.fromSpecJson specJson).gateConfigured
      && !(Spec.fromSpecJson specNone).requested)]
  -- the rolling hook
  let ro := [ cand "n-0" "rev2" true, cand "n-1" "rev2", cand "n-2" "rev2" ]
  r := r ++ [("rolling: an armed pod that waits for its counter is replaced like an outdated one, with every pod on the update revision",
    (match Rolling.decide "rev2" ro ["n-9:12121"] 2 2 with | .delete c _ => c.name == "n-0" | _ => false))]
  r := r ++ [("rolling: a pod not due is left alone (no armDue, same revision -> idle), as before",
    (match Rolling.decide "rev2" [ cand "n-0" "rev2", cand "n-1" "rev2" ] [] 2 2 with | .idle _ => true | _ => false))]
  r := r ++ [("rolling: an armed pod is replaced even when the StatefulSet reports no update revision",
    (match Rolling.decide "" ro [] 2 2 with | .delete c _ => c.name == "n-0" | _ => false)
      && (match Rolling.decide "" [ cand "n-0" "rev2" ] [] 2 2 with | .idle _ => true | _ => false))]
  r := r ++ [("rolling: non-masters before masters among due pods; the master is handed over first",
    (match Rolling.decide "rev2" [ cand "n-0" "rev2" true, cand "n-1" "rev2" true ] ["n-0:12121"] 2 2 with | .delete c _ => c.name == "n-1" | _ => false)
      && (match Rolling.decide "rev2" [ cand "n-0" "rev2" true ] ["n-0:12121"] 2 2 with
          | .delete c _ => (match (Rolling.handOverFirst (.delete c "x") ["n-0:12121"]).1 with | .wait _ => true | _ => false)
          | _ => false))]
  r := r ++ [("rolling: it waits for stability and while a pod terminates, armed or not",
    (match Rolling.decide "rev2" ro [] 1 2 with | .wait _ => true | _ => false)
      && (match Rolling.decide "rev2" [ cand "n-0" "rev2" true, { cand "n-1" "rev2" with terminating := true } ] [] 2 2 with | .wait _ => true | _ => false))]
  r := r ++ [("rolling: due = outdated plus armed; an unlabelled pod is still never deleted",
    (Rolling.due "rev2" [ cand "a" "rev1", cand "b" "rev2" true, cand "c" "rev2", cand "d" "" true ]).map (·.name) == ["a", "b", "d"]
      && (match Rolling.decide "rev2" [ cand "b" "rev2" true, cand "d" "" ] [] 2 2 with | .wait _ => true | _ => false))]
  return r

end FlareOperator.UnitTestsCountEnable

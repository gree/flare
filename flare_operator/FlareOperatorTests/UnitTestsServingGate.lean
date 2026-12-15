/-
  UnitTestsServingGate.lean — when a pod carries the serving label
  (StateMachine/ServingGate.lean). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.ServingGate
import FlareOperator.E2E.Setup

namespace FlareOperator.UnitTestsServingGate

open FlareOperator.ServingGate

/-- a labelled, Ready, Active, not terminating pod of an observed map -/
private def serving : Obs :=
  { hasLabel := true, terminating := false, ready := true, mapObserved := true, mapActive := true,
    owned := false, uidKnown := true }

/-- a new pod: no label yet, otherwise ready to serve (it answers) -/
private def fresh : Obs := { serving with hasLabel := false, answers := true }

/-- the API's view of a Terminating pod (uid u1, address 10.0.0.5) -/
private def stopFacts : StopFacts :=
  { found := true, uid := "u1", podIps := ["10.0.0.5"], deleting := true }

def results : List (String × Bool) :=
  [("serving gate: a labelled pod that is Ready and Active keeps the label",
      decide serving == .keep),
   ("serving gate: a new pod that answers, is Ready and Active gets the label",
      decide fresh == .add),
   ("serving gate: a new pod that is not Ready (storage still opening, the probe gets no answer) gets none",
      decide { fresh with ready := false } == .keep),
   ("serving gate: a new pod that is Ready but does not answer the operator's own round trip gets none",
      decide { fresh with answers := false } == .keep),
   ("serving gate: a new pod the map does not hold Active (preparing, unknown) gets none",
      decide { fresh with mapActive := false } == .keep),
   ("serving gate: no label while the operator has not loaded its map (never inferred from an empty map)",
      decide { fresh with mapObserved := false, mapActive := false } == .keep),
   ("serving gate: a terminating pod gets no label",
      decide { fresh with terminating := true } == .keep),
   ("serving gate: a container restart (the pod is not Ready) takes the label off",
      decide { serving with ready := false } == .remove),
   ("serving gate: a node that left Active in the map loses the label",
      decide { serving with mapActive := false } == .remove),
   ("serving gate: a terminating pod loses the label",
      decide { serving with terminating := true } == .remove),
   ("serving gate: an unloaded map never removes a label for being 'not Active'",
      decide { serving with mapObserved := false, mapActive := false } == .keep),
   ("serving gate: a not-Ready pod loses the label even when the map is not loaded (the pod list is the evidence)",
      decide { serving with mapObserved := false, mapActive := false, ready := false } == .remove),
   ("serving gate: a pod a cordon move owns is left to the move (no add, no remove)",
      decide { serving with owned := true, ready := false } == .keep
        && decide { fresh with owned := true } == .keep),
   ("serving gate: a pod without a UID is not touched (a label write is bound to the UID)",
      decide { serving with uidKnown := false, ready := false } == .keep
        && decide { fresh with uidKnown := false } == .keep),
   ("serving gate: the operator's round trip is made only for a candidate without the label",
      needsProbe { fresh with answers := false } == true
        && needsProbe serving == false
        && needsProbe { fresh with ready := false } == false
        && needsProbe { fresh with terminating := true } == false
        && needsProbe { fresh with owned := true } == false),
   ("serving gate: restart lifecycle — serving, container killed (not Ready) -> off, still opening -> stays off, Ready+Active+answers -> on",
      decide { serving with ready := false } == .remove
        && decide { fresh with ready := false } == .keep
        && decide fresh == .add),
   ("serving gate: a pod whose flared announced it is stopping (still Ready, still Active) loses the label",
      decide { serving with stopping := true } == .remove),
   ("serving gate: a stopping pod is not given the label back while it still answers (no round trip is made either)",
      decide { fresh with stopping := true } == .keep
        && needsProbe { fresh with stopping := true } == false),
   ("serving gate: after the restarted flared registered the announcement is over and the pod is a candidate again",
      decide { fresh with stopping := false } == .add),
   ("serving gate: a stopping pod a cordon move owns is left to the move",
      decide { serving with stopping := true, owned := true } == .keep),
   ("serving off line: `serving off <pod> <uid>` is a claim (a full name is cut to its pod)",
      parseServingOff "serving off flare-cluster-nodes-1 0a1b-22" == some ("flare-cluster-nodes-1", "0a1b-22")
        && parseServingOff "serving off flare-cluster-nodes-1.flare-cluster-nodes.ns.svc 0a1b-22\r\n" == some ("flare-cluster-nodes-1", "0a1b-22")
        && parseServingOff "  serving   off  p0  u1 " == some ("p0", "u1")),
   ("serving off line: anything else is not a claim (no UID, no name, extra words, odd characters, other commands)",
      parseServingOff "serving off p0" == none
        && parseServingOff "serving off" == none
        && parseServingOff "serving off a b c" == none
        && parseServingOff "serving on p0 u1" == none
        && parseServingOff "serving off ../x u1" == none
        && parseServingOff "serving off P0 u1" == none
        && parseServingOff "serving off p0 U1" == none
        && parseServingOff "serving off p0;ls u1" == none
        && parseServingOff "stats" == none
        && parseServingOff "node add p0 1" == none),
   ("serving off authorization: a Terminating pod, its UID, its own address -> allowed",
      authorizeServingOff "u1" (some "10.0.0.5") stopFacts == .allow),
   ("serving off authorization: a request from another pod's address (a victim named) is refused",
      authorizeServingOff "u1" (some "10.0.0.9") stopFacts matches .refuse _
        && authorizeServingOff "u1" none stopFacts matches .refuse _),
   ("serving off authorization: a pod re-created under the name (another UID) is refused: the old one's request is void",
      authorizeServingOff "u0" (some "10.0.0.5") stopFacts matches .refuse _),
   ("serving off authorization: no such pod is refused",
      authorizeServingOff "u1" (some "10.0.0.5") {} matches .refuse _),
   ("serving off authorization: a pod that is not Terminating needs its stop marker; without it nothing is allowed, with it (a container-only restart) it is",
      authorizeServingOff "u1" (some "10.0.0.5") { stopFacts with deleting := false } == .needsProof
        && authorizeServingOff "u1" (some "10.0.0.5") { stopFacts with deleting := false } (proof := true) == .allow),
   ("serving off authorization: the marker never overrides the identity checks (wrong source, wrong UID, missing pod)",
      authorizeServingOff "u1" (some "10.0.0.9") { stopFacts with deleting := false } (proof := true) matches .refuse _
        && authorizeServingOff "u0" (some "10.0.0.5") { stopFacts with deleting := false } (proof := true) matches .refuse _
        && authorizeServingOff "u1" (some "10.0.0.5") {} (proof := true) matches .refuse _),
   ("serving off answer: OK only when the label is confirmed off; an unconfirmed removal is not OK (fail closed)",
      servingOffAnswer true true == true && servingOffAnswer true false == false),
   ("serving off answer: a cluster that does not manage the labels has none to confirm (OK)",
      servingOffAnswer false false == true),
   ("serving off read back: the pod's UID and no label is a confirmed removal",
      labelOffReadback "u1" "u1|" matches .ok true && labelOffReadback "u1" "u1|\n" matches .ok true),
   ("serving off read back: the label still on is not confirmed",
      labelOffReadback "u1" "u1|true" matches .ok false),
   ("serving off read back: another pod under the name, or an unreadable answer, confirms nothing",
      labelOffReadback "u1" "u2|" matches .error _ && labelOffReadback "u1" "" matches .error _
        && labelOffReadback "u1" "u1|a|b" matches .error _),
   ("label add: no stop marker (read) allows the add",
      addAllowed "u1" (parseStopMarker "absent") == true),
   ("label add: the pod's own stop marker (its UID) forbids it, e.g. after an operator restart lost the announcement",
      addAllowed "u1" (parseStopMarker "present:u1") == false
        && addAllowed "u1" (parseStopMarker "present:") == false
        && addAllowed "u1" (parseStopMarker "present:u9") == false),
   ("label add: a marker that cannot be read forbids it (fail closed)",
      addAllowed "u1" (parseStopMarker "") == false && addAllowed "u1" (parseStopMarker "garbage") == false
        && addAllowed "u1" .unreadable == false),
   ("stop marker parse: absent / present with the UID",
      parseStopMarker "absent" == .absent && parseStopMarker "present:u1" == .present "u1"
        && parseStopMarker "present:u1\n" == .present "u1"),
   ("stop annotation: <uid>:<restarts> round trips; garbage does not parse",
      parseStopAnnotation (stopAnnotationValue "u1" 3) == some ("u1", 3)
        && parseStopAnnotation "u1" == none && parseStopAnnotation ":3" == none && parseStopAnnotation "u1:x" == none),
   ("stop annotation: current for this UID while the container has not restarted; stale once the container restarted or for another UID",
      stopAnnotationActive "u1" 0 "u1:0" == true && stopAnnotationActive "u1" 1 "u1:0" == false
        && stopAnnotationActive "u2" 0 "u1:0" == false && stopAnnotationActive "u1" 0 "" == false),
   ("stop annotation: one that cannot be read stops the add (fail closed)",
      stopAnnotationActive "u1" 5 "garbage" == true),
   ("pod read: the six fields parse; no UID or version is no read",
      parsePodRead "u1|77||true|u1:0|2" == some { uid := "u1", resourceVersion := "77", hasLabel := true, stopAnnotation := "u1:0", restarts := 2 }
        && parsePodRead "u1|77|2026-12-12T00:00:00Z|||" == some { uid := "u1", resourceVersion := "77", deleting := true }
        && parsePodRead "|77||||" == none && parsePodRead "u1||||" == none && parsePodRead "" == none),
   ("add decision: an unmarked, unannotated, not terminating pod of the same UID is allowed on its version",
      addVerdict "u1" (parsePodRead "u1|77||||0") .absent == .allow false),
   ("add decision: a deleting pod never gets the label",
      addVerdict "u1" (parsePodRead "u1|77|2026-12-12T00:00:00Z||||0") .absent matches .refuse _),
   ("add decision: the current stop annotation refuses it even when the marker is absent (an operator restart, a marker lost)",
      addVerdict "u1" (parsePodRead "u1|77|||u1:0|0") .absent matches .refuse _),
   ("add decision: after the container restarted the annotation is stale and is removed by the same patch",
      addVerdict "u1" (parsePodRead "u1|80|||u1:0|1") .absent == .allow true),
   ("add decision: another UID under the name, an unreadable pod, a marker, an unreadable marker all refuse",
      addVerdict "u1" (parsePodRead "u2|77||||0") .absent matches .refuse _
        && addVerdict "u1" none .absent matches .refuse _
        && addVerdict "u1" (parsePodRead "u1|77||||0") (.present "u1") matches .refuse _
        && addVerdict "u1" (parsePodRead "u1|77||||0") .unreadable matches .refuse _),
   ("add decision: a pod without the marker check (a move's restore) is still bound by the UID, deletion and annotation",
      addVerdict "u1" (parsePodRead "u1|77||||0") .unreadable (checkMarker := false) == .allow false
        && addVerdict "u1" (parsePodRead "u1|77|2026-12-12T00:00:00Z||||0") .unreadable (checkMarker := false) matches .refuse _
        && addVerdict "u1" (parsePodRead "u1|77|||u1:0|0") .unreadable (checkMarker := false) matches .refuse _),
   ("add patch: ONE patch whose first test is the resourceVersion of the decision read, then the UID; add of the label",
      (addPatchOps "77" "u1" false).compress ==
        "[{\"value\":\"77\",\"path\":\"/metadata/resourceVersion\",\"op\":\"test\"},{\"value\":\"u1\",\"path\":\"/metadata/uid\",\"op\":\"test\"},{\"value\":\"true\",\"path\":\"/metadata/labels/flare.gree.net~1serving\",\"op\":\"add\"}]"),
   ("add patch: a stale stop annotation is removed in the same patch, before the add",
      ((addPatchOps "77" "u1" true).compress.splitOn "\"op\":\"remove\"").length == 2
        && ((addPatchOps "77" "u1" true).compress.splitOn "serving-stopped").length == 2),
   ("stop patch: the label null and the annotation <uid>:<restarts> in ONE merge patch bound to the UID",
      (stopPatch "u1" 2).compress ==
        "{\"metadata\":{\"uid\":\"u1\",\"labels\":{\"flare.gree.net/serving\":null},\"annotations\":{\"flare.gree.net/serving-stopped\":\"u1:2\"}}}"),
   ("skip reason: a labelless pod that is stopping, not Ready, off the map, not Active or not answering is named; a candidate that answers, a labelled or owned pod has none",
      let o : Obs := { hasLabel := false, terminating := false, ready := true, mapObserved := true, mapActive := true, owned := false, uidKnown := true, answers := true }
      skipReason o == none
        && (skipReason { o with stopping := true }).isSome && (skipReason { o with terminating := true }).isSome
        && (skipReason { o with ready := false }).isSome && (skipReason { o with mapObserved := false }).isSome
        && (skipReason { o with mapActive := false }).isSome && (skipReason { o with answers := false }).isSome
        && skipReason { o with hasLabel := true, ready := false } == none
        && skipReason { o with owned := true, ready := false } == none
        && skipReason { o with uidKnown := false, ready := false } == none),
   ("skip reason: the stop announcement is named before not-Ready (the reason a reader needs)",
      skipReason { hasLabel := false, terminating := false, ready := false, mapObserved := true, mapActive := true, owned := false, uidKnown := true, stopping := true }
        == some "its flared announced it is stopping (operator memory)"),
   ("skip reason: every skip but a candidate agrees with decide (.keep)",
      let o : Obs := { hasLabel := false, terminating := false, ready := false, mapObserved := true, mapActive := true, owned := false, uidKnown := true }
      ServingGate.decide o == .keep && (skipReason o).isSome),
   ("add patch error: a failed test (The request is invalid) is a refusal; a connection or permission error is not",
      patchRefusedByTest "kubectl failed (exit 1): The request is invalid: the server rejected our request due to an error in our request" == true
        && patchRefusedByTest "Error from server (Conflict): the object has been modified" == true
        && patchRefusedByTest "Unable to connect to the server: dial tcp: connection refused" == false
        && patchRefusedByTest "Error from server (Forbidden): pods is forbidden" == false),
   ("partition Service (harness, as the chart): the master's pod stays an endpoint while not Ready, and only the pod-name selector picks it (no serving label)",
      let y := FlareOperator.E2E.Setup.partitionServiceYaml { name := "c" } 0
      (y.splitOn "publishNotReadyAddresses: true").length == 2
        && (y.splitOn "statefulset.kubernetes.io/pod-name: c-nodes-0").length == 2
        && (y.splitOn "serving").length == 1),
   ("serving off: the label retries fit far inside the handover wait the preStop's reply allows",
      servingOffLabelAttempts * servingOffLabelRetryMs * 8 <= servingOffHandoverWaitMs)]

end FlareOperator.UnitTestsServingGate

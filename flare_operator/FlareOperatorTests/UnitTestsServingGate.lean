/-
  UnitTestsServingGate.lean — when a pod carries the serving label
  (StateMachine/ServingGate.lean). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.ServingGate

namespace FlareOperator.UnitTestsServingGate

open FlareOperator.ServingGate

/-- a labelled, Ready, Active, not terminating pod of an observed map -/
private def serving : Obs :=
  { hasLabel := true, terminating := false, ready := true, mapObserved := true, mapActive := true,
    owned := false, uidKnown := true }

/-- a new pod: no label yet, otherwise ready to serve (it answers) -/
private def fresh : Obs := { serving with hasLabel := false, answers := true }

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
        && decide fresh == .add)]

end FlareOperator.UnitTestsServingGate

/-
  StateMachine/ServingGate.lean - when a pod carries the serving label.

  The clients' Service (`<cluster>-nodes-external`, chart) selects
  `flare.gree.net/serving=true`. A client request must never reach a flared
  that cannot answer it: a restarted flared accepts TCP while it opens its
  storage (minutes on a large disk copy) and answers nothing, and a client
  behind a load balancer that forwards to pod IPs waited ~82 s on it.

  A pod carries the label only while ALL hold:
  * flared answers a real request (the pod's Ready condition is the
    readiness probe's `stats nodes` round trip, and the operator makes one
    stats round trip of its own before it puts the label on);
  * the operator holds the node Active in its map;
  * the pod is not terminating;
  * the pod's flared did not announce that it is stopping (preStop: `serving
    off <pod>` on the operator's port; kept until the pod's flared registers
    again, so a container restart inside the same pod is covered: the pod
    stays Ready for up to the readiness probe's failure window after the stop
    began, and without the announcement the label would be put back).
  The label is taken off as soon as any of them stops holding (a container
  restart makes the pod not Ready at once), and before the operator itself
  deletes a pod. A new pod starts WITHOUT the label (the chart's StatefulSet
  never sets it). A pod a cordon move owns is left to the move.

  The map is read as evidence only when it was observed: an operator that has
  not loaded the map yet (a restart) never takes labels off for that reason.
-/

namespace FlareOperator.ServingGate

structure Obs where
  hasLabel : Bool
  terminating : Bool
  /-- the pod's Ready condition (the readiness probe: a stats round trip that
      also needs the node Active in flared's own copy of the map) -/
  ready : Bool
  /-- the operator's node map was loaded this pass -/
  mapObserved : Bool
  /-- the operator's map holds the node Active -/
  mapActive : Bool
  /-- flared announced it is stopping (its preStop ran) and has not
      registered again since -/
  stopping : Bool := false
  /-- a cordon move owns the label -/
  owned : Bool
  /-- the pod has a UID (a label write is bound to it) -/
  uidKnown : Bool
  /-- the operator's own stats round trip to the pod succeeded; read only
      when `needsProbe` -/
  answers : Bool := false
  deriving Repr, BEq

inductive Action where
  | add
  | remove
  | keep
  deriving Repr, BEq

/-- Everything but the operator's own round trip holds: the pod is a
    candidate to get the label. -/
def candidate (o : Obs) : Bool :=
  !o.terminating && !o.stopping && o.ready && o.mapObserved && o.mapActive

/-- Make the round trip only when it can change the outcome. -/
def needsProbe (o : Obs) : Bool :=
  !o.owned && o.uidKnown && !o.hasLabel && candidate o

def decide (o : Obs) : Action :=
  if o.owned || !o.uidKnown then .keep
  else if o.hasLabel then
    if o.terminating || o.stopping || !o.ready || (o.mapObserved && !o.mapActive) then .remove else .keep
  else if candidate o && o.answers then .add
  else .keep

/-- The pod name of a `serving off <pod>` line (what a stopping flared's
    preStop sends to the operator's port), only for a plausible pod name (a
    DNS label, optionally followed by its domain: `extractPodName` is applied
    by the caller). Anything else is not an announcement. -/
def parseServingOff (line : String) : Option String :=
  match (line.trim.splitOn " ").filter (· != "") with
  | ["serving", "off", name] =>
    let pod := (name.splitOn ".").headD ""
    if !pod.isEmpty && pod.length <= 63
        && pod.all (fun c => c.isDigit || (c.isLower && c.isAlpha) || c == '-') then some pod else none
  | _ => none

/-- The longest the operator holds the reply to a Terminating master's
    `serving off` for its ordered handover (the preStop waits for the reply at
    most `servingOffReplyWaitSeconds`, which is longer). -/
def servingOffHandoverWaitMs : Nat := 40000

/-- What the chart's preStop (and the E2E StatefulSet's) allows the reply. -/
def servingOffReplyWaitSeconds : Nat := 45

end FlareOperator.ServingGate

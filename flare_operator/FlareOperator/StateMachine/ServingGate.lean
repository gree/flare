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

/-- The claim of a `serving off <pod> <uid>` line (what a stopping flared's
    preStop sends to the operator's port): the pod name (a DNS label,
    optionally followed by its domain, cut to the label) and the pod UID the
    sender read from its own downward API. Only a plausible name and UID is a
    claim; a line without the UID (an old preStop) is not one. A claim proves
    nothing by itself: `authorizeServingOff` checks it against the API. -/
def parseServingOff (line : String) : Option (String × String) :=
  match (line.trim.splitOn " ").filter (· != "") with
  | ["serving", "off", name, uid] =>
    let pod := (name.splitOn ".").headD ""
    if !pod.isEmpty && pod.length <= 63
        && pod.all (fun c => c.isDigit || (c.isLower && c.isAlpha) || c == '-')
        && !uid.isEmpty && uid.length <= 64
        && uid.all (fun c => c.isDigit || (c.isLower && c.isAlpha) || c == '-') then some (pod, uid) else none
  | _ => none

/-- What the Kubernetes API says about the pod a `serving off` names. -/
structure StopFacts where
  /-- the named pod exists -/
  found : Bool := false
  uid : String := ""
  /-- every address the pod has (`status.podIPs`) -/
  podIps : List String := []
  /-- `metadata.deletionTimestamp` is set -/
  deleting : Bool := false
  deriving Repr, BEq

inductive StopVerdict where
  /-- the pod is stopping and the sender is that pod: act on the claim -/
  | allow
  /-- the sender is that incarnation but the API does not show it stopping
      (a container-only restart, a liveness kill): the operator must read the
      pod's stop marker before it decides -/
  | needsProof
  /-- change nothing; the reason is logged -/
  | refuse (why : String)
  deriving Repr, BEq

/-- Is a `serving off <pod> <uid>` from `src` a stop of that pod? Fail closed:
    * the pod exists and its UID is the claimed one (a pod re-created under
      the name is another incarnation: the old one's announcement is void);
    * the connection comes from one of that pod's addresses (another
      workload cannot announce for a victim);
    * the pod is stopping: Terminating (`deletionTimestamp`), or, for a stop
      that restarts only the container, the pod's own stop marker
      (`/tmp/flare-serving-off`, written by the preStop with the pod's UID;
      a file only that container can create, read by the operator with an
      exec into the pod and gone with the container) holds the claimed UID
      (`proof`). -/
def authorizeServingOff (claimUid : String) (src : Option String) (f : StopFacts)
    (proof : Bool := false) : StopVerdict :=
  if !f.found then .refuse "no such pod"
  else if f.uid != claimUid then .refuse s!"uid {claimUid} is not the pod's (it is {f.uid})"
  else match src with
    | none => .refuse "the source address is unknown"
    | some ip =>
      if !f.podIps.contains ip then .refuse s!"source {ip} is not an address of the pod"
      else if f.deleting then .allow
      else if proof then .allow
      else .needsProof

/-- The longest the operator holds the reply to a Terminating master's
    `serving off` for its ordered handover (the preStop waits for the reply at
    most `servingOffReplyWaitSeconds`, which is longer). -/
def servingOffHandoverWaitMs : Nat := 40000

/-- What the chart's preStop (and the E2E StatefulSet's) allows the reply. -/
def servingOffReplyWaitSeconds : Nat := 45

/-- What a read of `{uid}|{serving label}` of the pod says about the label of
    the pod with `uid`: `true` = that pod carries no serving label (off is
    confirmed), `false` = it still carries it. Another pod under the name, or
    an unreadable answer, is an error (nothing is confirmed). -/
def labelOffReadback (uid out : String) : Except String Bool :=
  match out.trim.splitOn "|" with
  | [u, l] =>
    if u != uid then .error s!"another pod now (uid {u}, not {uid})"
    else .ok l.trim.isEmpty
  | _ => .error "its label could not be read"

/-- What the pod's own stop marker (`/tmp/flare-serving-off`, written by the
    preStop with the pod's UID, gone with the container) says now. -/
inductive StopMarker where
  /-- the marker file does not exist in the running container -/
  | absent
  /-- it exists (the content is what the preStop wrote: the pod's UID) -/
  | present (content : String)
  /-- it could not be read (exec failed, container restarting, odd output) -/
  | unreadable
  deriving Repr, BEq

/-- The answer of the operator's exec (`present:<content>` / `absent`). -/
def parseStopMarker (out : String) : StopMarker :=
  let o := out.trim
  if o == "absent" then .absent
  else if o.startsWith "present:" then .present (o.drop "present:".length |>.trim)
  else .unreadable

/-- May the serving label be ADDED to the pod with `uid`? The stop announcement
    lives in the operator's memory, which an operator restart loses; the pod's
    own marker is the record that survives, so it is read before every add.
    Fail closed: only a readable "no marker" allows the add. A marker that
    exists stops it whatever it holds (it is only ever written by this
    container's preStop, and a new container starts without it). -/
def addAllowed (_uid : String) (m : StopMarker) : Bool :=
  match m with
  | .absent => true
  | .present _ => false
  | .unreadable => false

/-- The operator answers a `serving off` that passed the authorization with
    OK only when the label is confirmed off (the patch went through and a read
    back shows the label absent for that UID). A cluster that does not manage
    the labels (node replacement off) has none to confirm. Anything else is
    not OK: the preStop must not take an unconfirmed label for a confirmed
    one. -/
def servingOffAnswer (labelManaged labelOffConfirmed : Bool) : Bool :=
  !labelManaged || labelOffConfirmed

/-- The operator's tries to take the label off before it answers (the API may
    refuse a patch for a moment), and the pause between them. Together far
    below the handover wait: the label step must not use up the reply budget
    of a master's handover. -/
def servingOffLabelAttempts : Nat := 3
def servingOffLabelRetryMs : Nat := 500

end FlareOperator.ServingGate

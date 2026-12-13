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
import Lean.Data.Json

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

/-- Why a pod WITHOUT the label is left without it by `decide` (the add path
    is not reached): the first condition that fails, in the order the gate
    reads them. `none` when the pod is a candidate that answers (the add
    decision runs) or when the pod is not a labelless pod this gate judges
    (it has the label, a move owns it, no UID). The operator logs it once per
    incarnation and reason, so a pod kept off while it is stopping or not yet
    answering leaves a trace (the only evidence the gate looked at it). -/
def skipReason (o : Obs) : Option String :=
  if o.owned || !o.uidKnown || o.hasLabel then none
  else if o.terminating then some "the pod is terminating"
  else if o.stopping then some "its flared announced it is stopping (operator memory)"
  else if !o.ready then some "the pod is not Ready (its flared does not answer the readiness probe)"
  else if !o.mapObserved then some "the operator has not loaded the node map yet"
  else if !o.mapActive then some "the node is not Active in the operator's map"
  else if !o.answers then some "the operator's own stats round trip to the pod did not succeed (not answering)"
  else none

/-- Did the API REFUSE the add patch (a failed `test` op, i.e. the pod changed
    after the decision read: the API answers "The request is invalid" for a
    JSON patch whose test fails), as opposed to some other error (connection,
    forbidden, not found)? Only the first is the expected, fail-closed
    outcome of a stop that started after the read. -/
def patchRefusedByTest (err : String) : Bool :=
  let e := err.toLower
  (e.splitOn "the request is invalid").length > 1
    || (e.splitOn "the server rejected our request").length > 1
    || (e.splitOn "test failed").length > 1
    || (e.splitOn "the object has been modified").length > 1
    || (e.splitOn "conflict").length > 1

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

/-- The annotation the operator sets on a pod, in the SAME patch that takes
    its serving label off, when the pod's flared announced it is stopping
    (`serving off`). The stop is thereby a fact of the API object: it changes
    the pod's resourceVersion, and it survives an operator restart. -/
def stopAnnotationKey : String := "flare.gree.net/serving-stopped"

/-- `<pod UID>:<restart count of the flared container at the announcement>`.
    The UID alone cannot tell the stopped container from the one that
    replaced it inside the same pod (a liveness kill restarts only the
    container); the count can: a larger one is a new incarnation. -/
def stopAnnotationValue (uid : String) (restarts : Nat) : String := s!"{uid}:{restarts}"

def parseStopAnnotation (v : String) : Option (String × Nat) :=
  match v.trim.splitOn ":" with
  | [u, n] => if u.isEmpty then none else n.toNat?.map (u, ·)
  | _ => none

/-- Does the annotation still stop this incarnation? Empty: no. Another UID
    (it was written for a pod that no longer exists under the name) or a
    smaller restart count than the container has now (the stopped container
    is gone, the new flared is what runs): no, it is stale. Unreadable: yes
    (fail closed). -/
def stopAnnotationActive (uid : String) (restarts : Nat) (ann : String) : Bool :=
  if ann.trim.isEmpty then false
  else match parseStopAnnotation ann with
    | none => true
    | some (u, n) => u == uid && restarts <= n

/-- What one read of the pod shows; the decision to add the label is made on
    exactly this read, and the add patch tests its `resourceVersion`. -/
structure PodRead where
  uid : String := ""
  resourceVersion : String := ""
  deleting : Bool := false
  hasLabel : Bool := false
  /-- the value of `stopAnnotationKey`, "" when absent -/
  stopAnnotation : String := ""
  /-- restartCount of the pod's flared container -/
  restarts : Nat := 0
  deriving Repr, BEq

/-- Parse `{uid}|{resourceVersion}|{deletionTimestamp}|{label}|{annotation}|{restartCount}`. -/
def parsePodRead (out : String) : Option PodRead :=
  match out.trim.splitOn "|" with
  | [u, rv, d, l, a, r] =>
    if u.isEmpty || rv.isEmpty then none
    else some { uid := u, resourceVersion := rv, deleting := !d.trim.isEmpty,
                hasLabel := !l.trim.isEmpty, stopAnnotation := a.trim,
                restarts := if r.trim.isEmpty then 0 else r.trim.toNat?.getD 0 }
  | _ => none

inductive AddVerdict where
  /-- add the label; `clearStale`: the same patch removes a stale stop annotation -/
  | allow (clearStale : Bool)
  | refuse (why : String)
  deriving Repr, BEq

/-- May the serving label be ADDED to the pod with `uid`, judged on the read
    `r` (and, when `checkMarker`, the pod's own stop marker read right after
    it)? Fail closed on every doubt. -/
def addVerdict (uid : String) (r : Option PodRead) (marker : StopMarker)
    (checkMarker : Bool := true) : AddVerdict :=
  match r with
  | none => .refuse "the pod could not be read"
  | some r =>
    if r.uid != uid then .refuse s!"another pod is under the name now (uid {r.uid}, not {uid})"
    else if r.deleting then .refuse "the pod is terminating"
    else if stopAnnotationActive r.uid r.restarts r.stopAnnotation then
      .refuse s!"its {stopAnnotationKey} annotation ({r.stopAnnotation}) stops this incarnation (flared restarts: {r.restarts})"
    else if checkMarker && !addAllowed uid marker then
      .refuse s!"its stop marker is {repr marker} (its flared is stopping, or the marker cannot be read)"
    else .allow (!r.stopAnnotation.trim.isEmpty)

/-- The ONE JSON patch of an add: it applies only if the pod is still the
    version the decision was made on (any later change, a stop announcement's
    annotation or a deletion, changes the resourceVersion and fails the
    test), and the same incarnation. -/
def addPatchOps (rv uid : String) (clearStale : Bool) : Lean.Json :=
  let ann := "/metadata/annotations/flare.gree.net~1serving-stopped"
  let lbl := "/metadata/labels/flare.gree.net~1serving"
  Lean.Json.arr <|
    #[Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)],
      Lean.Json.mkObj [("op", "test"), ("path", "/metadata/uid"), ("value", Lean.Json.str uid)]]
    ++ (if clearStale then #[Lean.Json.mkObj [("op", "remove"), ("path", ann)]] else #[])
    ++ #[Lean.Json.mkObj [("op", "add"), ("path", lbl), ("value", "true")]]

/-- The ONE merge patch of a stop: the label off and the stop annotation on,
    bound to the pod's UID (a different pod under the name fails the patch). -/
def stopPatch (uid : String) (restarts : Nat) : Lean.Json :=
  Lean.Json.mkObj [("metadata", Lean.Json.mkObj [
    ("uid", Lean.Json.str uid),
    ("labels", Lean.Json.mkObj [("flare.gree.net/serving", Lean.Json.null)]),
    ("annotations", Lean.Json.mkObj [(stopAnnotationKey, Lean.Json.str (stopAnnotationValue uid restarts))])])]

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

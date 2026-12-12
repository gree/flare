/-
  UnitTestsMasterTermPreimpl.lean — facts pinned BEFORE the master term fence
  (P7) is implemented (docs/master-term-fence-preimpl.md, V-T1 / V-T13).
  Nothing here is wired into the operator: the reference model below is the
  specification of E2(b) ("the incarnation `nonce_H` has ended") that the
  implementation must reproduce, with the negative cases the gate V-T13
  requires. The implementation moves the model into StateMachine/ and keeps
  these checks. Called from UnitTests.run.
-/
import FlareOperator.Flare.Protocol
import FlareOperator.StateMachine.NodeGuard

namespace FlareOperator.UnitTestsMasterTermPreimpl

open FlareOperator.Flare

-- ---------------------------------------------------------------------------
-- V-T13: reference model of E2(b)
-- ---------------------------------------------------------------------------

/-- `state.terminated` / `lastState.terminated` of the container `flared`
    (kubelet-reported). `message` is the content of /dev/termination-log the
    kubelet read when the container ended. -/
structure TerminatedObs where
  containerId : String
  message : String

/-- `status.containerStatuses[?(@.name=="flared")]` — found by NAME, never by
    index. -/
structure ContainerObs where
  name : String
  containerId : String
  restartCount : Nat
  /-- `state.terminated` -/
  terminated : Option TerminatedObs := none
  /-- `lastState.terminated` -/
  lastTerminated : Option TerminatedObs := none

/-- One read of the pod from the API server. The fields that are NOT inputs of
    E2(b) are carried only to show that changing them changes nothing: Ready,
    phase, the node's Ready condition. -/
structure PodObs where
  uid : String
  containers : List ContainerObs
  ready : Bool := true
  phase : String := "Running"
  nodeReady : Bool := true

inductive PodRead where
  | failed            -- the API read failed or timed out
  | absent            -- NotFound
  | pod (p : PodObs)

/-- What the operator recorded when it read the nonce: the pod UID that the
    flared reply itself named (`STAT pod_uid`, in the same reply as
    `STAT boot_nonce`) and the nonce. -/
structure Bound where
  podUid : String
  nonce : String

inductive Verdict where
  | ended
  | notEnded
  | unknown
  deriving BEq, Repr

/-- The line flared writes to /dev/termination-log before it listens. -/
def terminationLine (nonce : String) : String := s!"boot_nonce={nonce}"

def namesNonce (t : TerminatedObs) (nonce : String) : Bool :=
  t.message.trim == terminationLine nonce && !nonce.isEmpty

/-- `kubeletStops`: the pod UIDs whose kubelet-issued DELETE of a terminating
    pod the node guard recorded (status.handoverStops generalised, V-T13). -/
def incarnationEnded (b : Bound) (kubeletStops : List String) (r : PodRead) : Verdict :=
  if b.podUid.isEmpty || b.nonce.isEmpty then .unknown
  else if kubeletStops.contains b.podUid then .ended
  else match r with
    | .failed => .unknown
    -- a pod object that is gone, or replaced under the same name by another
    -- UID, proves nothing without the kubelet's own confirmation (force
    -- delete, PodGC of a deleted node: the old process may still run)
    | .absent => .notEnded
    | .pod p =>
      if p.uid != b.podUid then .notEnded
      else match p.containers.find? (·.name == "flared") with
        | none => .unknown
        | some c =>
          let seen := [c.terminated, c.lastTerminated].filterMap id
          if seen.any (namesNonce · b.nonce) then .ended else .notEnded

private def running (uid : String) : PodObs :=
  { uid, containers := [{ name := "flared", containerId := "containerd://c1", restartCount := 0 }] }

private def withTerminated (uid msg : String) (last : Bool := false) : PodObs :=
  let t : TerminatedObs := { containerId := "containerd://c1", message := msg }
  { uid, containers := [{ name := "flared", containerId := "containerd://c1", restartCount := 1,
                          terminated := if last then none else some t,
                          lastTerminated := if last then some t else none }] }

private def bound : Bound := { podUid := "uid-A", nonce := "00ff00ff00ff00ff00ff00ff00ff00ff" }

private def isEnded (v : Verdict) : Bool := v == .ended

-- ---------------------------------------------------------------------------
-- V-T1: what an operator and a flared do with extra items on a line
-- ---------------------------------------------------------------------------

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- V-T1 (operator side): `node add` / `node sync` ignore trailing items
  r := r ++ [("V-T1: `node add <name> <port> <extra>` parses as NodeAdd (the Lean index ignores trailing items; the C++ flarei refuses them, op_node_add.cc:_parse_text_server_parameters)",
              match parseFlareCommand "node add h.s.ns.svc 12121 boot_nonce=ab" with
              | .NodeAdd "h.s.ns.svc" 12121 => true
              | _ => false)]
  r := r ++ [("V-T1: `node sync <version> <gen> <hid>` keeps reading as NodeSync (some version)",
              match parseFlareCommand "node sync 41 7 hid-1" with
              | .NodeSync (some 41) => true
              | _ => false)]
  -- V-T13: the gate
  r := r ++ [("V-T13: a running container of a NotReady pod on a NotReady node is not ended",
              !isEnded (incarnationEnded bound []
                (.pod { running "uid-A" with ready := false, nodeReady := false, phase := "Unknown" })))]
  r := r ++ [("V-T13: phase Failed (set by PodGC or the node lifecycle) without a terminated container is not ended",
              !isEnded (incarnationEnded bound [] (.pod { running "uid-A" with phase := "Failed", ready := false }))) ]
  r := r ++ [("V-T13: a failed read is unknown, never ended",
              incarnationEnded bound [] .failed == .unknown && incarnationEnded bound ["uid-A"] .failed == .ended)]
  r := r ++ [("V-T13: pod object absent, or the same name under another UID, is not ended without the kubelet's confirmation",
              incarnationEnded bound [] .absent == .notEnded
                && incarnationEnded bound [] (.pod (running "uid-B")) == .notEnded
                && incarnationEnded bound ["uid-B"] (.pod (running "uid-B")) == .notEnded)]
  r := r ++ [("V-T13: the kubelet-confirmed stop of exactly the bound pod UID is ended, wherever the pod is now",
              incarnationEnded bound ["uid-A"] .absent == .ended
                && incarnationEnded bound ["uid-A"] (.pod (running "uid-B")) == .ended
                && incarnationEnded bound ["uid-A"] (.pod (running "uid-A")) == .ended)]
  r := r ++ [("V-T13: a terminated container that names the bound nonce is ended (state and lastState)",
              isEnded (incarnationEnded bound [] (.pod (withTerminated "uid-A" "boot_nonce=00ff00ff00ff00ff00ff00ff00ff00ff\n")))
                && isEnded (incarnationEnded bound [] (.pod (withTerminated "uid-A" "boot_nonce=00ff00ff00ff00ff00ff00ff00ff00ff" (last := true)))))]
  r := r ++ [("V-T13: a terminated container of ANOTHER incarnation, with no message, or in another pod is not ended",
              !isEnded (incarnationEnded bound [] (.pod (withTerminated "uid-A" "boot_nonce=11111111111111111111111111111111")))
                && !isEnded (incarnationEnded bound [] (.pod (withTerminated "uid-A" "")))
                && !isEnded (incarnationEnded bound [] (.pod (withTerminated "uid-B" "boot_nonce=00ff00ff00ff00ff00ff00ff00ff00ff"))))]
  let sidecarTerm : TerminatedObs := { containerId := "x", message := "boot_nonce=00ff00ff00ff00ff00ff00ff00ff00ff" }
  let sidecar : ContainerObs := { name := "sidecar", containerId := "x", restartCount := 0, terminated := some sidecarTerm }
  let sidecarPod : PodObs := { uid := "uid-A", containers := [sidecar] }
  r := r ++ [("V-T13: the container is found by name: a pod without `flared` is unknown (no index 0)",
              incarnationEnded bound [] (.pod sidecarPod) == .unknown)]
  r := r ++ [("V-T13: an empty bound (no pod UID or no nonce read) is unknown",
              incarnationEnded { podUid := "", nonce := "n" } ["uid-A"] .absent == .unknown
                && incarnationEnded { podUid := "uid-A", nonce := "" } ["uid-A"] .absent == .unknown)]
  -- V-T13: the existing kubelet-confirmation predicate the stop record is built on
  r := r ++ [("V-T13: kubeletConfirms accepts only the kubelet of the pod's own node, for a pod already terminating",
              FlareOperator.NodeGuard.kubeletConfirms "system:node:n1" "n1" true
                && !FlareOperator.NodeGuard.kubeletConfirms "system:node:n1" "n1" false
                && !FlareOperator.NodeGuard.kubeletConfirms "system:node:n2" "n1" true
                && !FlareOperator.NodeGuard.kubeletConfirms "system:node:n1" "" true
                && !FlareOperator.NodeGuard.kubeletConfirms "system:serviceaccount:kube-system:node-controller" "n1" true
                && !FlareOperator.NodeGuard.kubeletConfirms "system:kube-controller-manager" "n1" true)]
  return r

end FlareOperator.UnitTestsMasterTermPreimpl

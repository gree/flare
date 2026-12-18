/-
  Bridge.lean - High-level K8s kubectl bridge

  Wraps the low-level kubectl subprocess calls from Kubectl.lean into
  typed, operator-specific operations. Each function issues exactly one
  kubectl call and returns a typed result.

  Functions:
  - getFlareClusterCRD: fetch CRD spec as FlareClusterView
  - listFlaredPods: list pods with PodInfo (name, ip, port, ready)
  - patchClientServiceSelector: point a Service at a specific pod
  - updateFlaredConfigMap: update a ConfigMap with node-map data
-/

import FlareOperator.K8s.FlareCluster
import FlareOperator.K8s.Retry
import FlareOperator.Kubectl
import FlareOperator.K8s.WindowApiLog
import Lean.Data.Json
import FlareOperator.StateMachine.ReplicaRepair
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.CasToken
import FlareOperator.StateMachine.NodeMove
import FlareOperator.StateMachine.LeaseFence
import FlareOperator.StateMachine.LeaseView
import FlareOperator.StateMachine.ServiceSelector
import FlareOperator.StateMachine.ConfSignal
import FlareOperator.StateMachine.NodeMapRecovery
import FlareOperator.StateMachine.ServingGate
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.Server.TcpClient
import FlareOperator.Operator.LeaseKeeper
import FlareOperator.Operator.Sigterm

namespace FlareOperator.K8s.Bridge

open FlareOperator.K8s
open FlareOperator.K8s.Retry
open FlareOperator.Kubectl

-- ===========================================================================
-- PodInfo: typed pod metadata returned by listFlaredPods
-- ===========================================================================

/-- Typed pod information returned from K8s API. -/
structure PodInfo where
  name : String
  ip : String
  port : Nat
  hostname : String := ""
  subdomain : String := ""
  «namespace» : String := ""
  ready : Bool := true
  /-- K8s node the pod is scheduled on ("" while Pending). -/
  nodeName : String := ""
  /-- True once the pod has a deletionTimestamp (Terminating). The pod is still
      in the pod list and (with a preStop drain) still alive+Ready, so dead
      detection won't fire — but the operator must drain it (promote a
      replacement, demote it to a live proxy) BEFORE it exits. -/
  terminating : Bool := false
  /-- SAF-08 incarnation: the pod UID and the flared container's restart
      count (a restarted flared is a container restart). "" / none when not
      observed. -/
  uid : String := ""
  restarts : Option Nat := none
  /-- the StatefulSet revision the pod was created from
      (controller-revision-hash); "" when not labelled -/
  revision : String := ""
  /-- carries the `flare.gree.net/serving` label (the client Service selects it) -/
  serving : Bool := false
  /-- Pending and not scheduled: PodScheduled=False with reason Unschedulable -/
  unschedulable : Bool := false
  deriving Repr, BEq

/-- Convert a PodInfo to a node key matching the FQDN used by flared for registration.
    StatefulSet pods register as <hostname>.<subdomain>.<namespace>.svc.cluster.local:<port>. -/
def PodInfo.toNodeKey (p : PodInfo) : String :=
  if p.hostname != "" && p.subdomain != "" && p.«namespace» != "" then
    FlareClusterState.toNodeKey s!"{p.hostname}.{p.subdomain}.{p.«namespace»}.svc.cluster.local" p.port
  else
    FlareClusterState.toNodeKey p.ip p.port

-- ===========================================================================
-- Bridge Functions
-- ===========================================================================

/-- Fetch the FlareCluster CRD spec from K8s API.
    Wraps Kubectl.getFlareCluster with retry logic for resilience. -/
def getFlareClusterCRD (crName ns : String) : IO (Except String FlareClusterView) := do
  retry s!"fetch CRD {crName}" do
    getFlareCluster crName ns

/-- Parse the single-response pod list (see listFlaredPodsE). A row whose
    column count is wrong is dropped rather than guessed. -/
def parsePodRows (ns output : String) : List PodInfo :=
  (output.splitOn "\n").filterMap fun line =>
    let row := fun (name ip ready hostname subdomain nodeName uid rc ts rev serving unsched : String) =>
      if name.trim.isEmpty then none
      else some ({
        name := name.trim, ip := ip.trim, port := 12121,
        hostname := hostname.trim, subdomain := subdomain.trim, «namespace» := ns,
        ready := ready.trim == "True", nodeName := nodeName.trim,
        terminating := !ts.trim.isEmpty, uid := uid.trim, restarts := rc.trim.toNat?,
        revision := rev.trim, serving := serving.trim == "true",
        unschedulable := nodeName.trim.isEmpty && unsched.trim == "Unschedulable" } : PodInfo)
    match line.trim.splitOn "|" with
    | [name, ip, ready, hostname, subdomain, nodeName, uid, rc, ts, rev, serving, unsched] =>
      row name ip ready hostname subdomain nodeName uid rc ts rev serving unsched
    | [name, ip, ready, hostname, subdomain, nodeName, uid, rc, ts, rev, serving] =>
      row name ip ready hostname subdomain nodeName uid rc ts rev serving ""
    | [name, ip, ready, hostname, subdomain, nodeName, uid, rc, ts, rev] =>
      row name ip ready hostname subdomain nodeName uid rc ts rev "" ""
    | [name, ip, ready, hostname, subdomain, nodeName, uid, rc, ts] =>
      row name ip ready hostname subdomain nodeName uid rc ts "" "" ""
    | _ => none

/-- (pod name, IP, mono ms of the pod list that read it): the addresses of the
    last pod listing, for the direct admin reads (queryPodStats). Replaced as a
    whole by every successful listing. -/
initialize podAddrRef : IO.Ref (List (String × String × Nat)) ← IO.mkRef []

/-- the pods of the last successful listing and the mono ms its call started -/
initialize podsListedRef : IO.Ref (Option (List PodInfo × Nat)) ← IO.mkRef none

/-- List flared pods matching the cluster label selector.
    Returns typed PodInfo list instead of raw tuples.
    Uses retry logic for resilience against transient API failures.

    kubectl get pods -n <ns> -l app=flare,cluster=<crName>
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.podIP} 12121 {.status.conditions[?(.type=="Ready")].status}{\n}{end}' -/
def listFlaredPodsE (crName ns : String) : IO (Except String (List PodInfo)) :=
  -- inside a master-absent window the list has a deadline (WindowApiLog.bounded)
  WindowApiLog.bounded "pod list" (.error "the pod list did not finish in the window's deadline") do
  let listedAt ← IO.monoMsNow
  -- ONE response for every field (SAF-08, review 2026-10-05): Ready, UID,
  -- container restart count and deletionTimestamp used to come from two
  -- list calls joined by pod name, so a pod replaced under the same name
  -- between them combined the OLD pod's Ready with the NEW pod's UID. One
  -- jsonpath over the same items is one consistent snapshot per pod.
  -- '|'-separated so an empty field (no IP while Pending, no restartCount,
  -- no deletionTimestamp) keeps every column in place.
  let result ← retryConservative s!"list pods for {crName}" do
    kubectl ["get", "pods", "-n", ns, "-l", s!"app=flare,cluster={crName}",
             "-o", "jsonpath={range .items[*]}{.metadata.name}|{.status.podIP}|{.status.conditions[?(.type==\"Ready\")].status}|{.spec.hostname}|{.spec.subdomain}|{.spec.nodeName}|{.metadata.uid}|{.status.containerStatuses[0].restartCount}|{.metadata.deletionTimestamp}|{.metadata.labels.controller-revision-hash}|{.metadata.labels.flare\\.gree\\.net/serving}|{.status.conditions[?(.type==\"PodScheduled\")].reason}{\"\\n\"}{end}"]
  match result with
  | .error e => return .error e
  | .ok output =>
    let pods := parsePodRows ns output
    -- the addresses of this snapshot, for the direct admin reads
    -- (HandoverWindow: used only while this listing is recent)
    podAddrRef.set (pods.filter (fun p => !p.ip.isEmpty) |>.map fun p => (p.name, p.ip, listedAt))
    podsListedRef.set (some (pods, listedAt))
    return .ok pods

/-- The pods of the last successful listing, when it is younger than
    `HandoverWindow.podsListMaxAgeMs`; else a new listing. Used by the map
    sends of the handover (a pod list taken by the fast loop a moment before
    serves the send). -/
def listFlaredPodsRecent (crName ns : String) : IO (Except String (List PodInfo)) := do
  match ← podsListedRef.get with
  | some (pods, at_) =>
    if FlareOperator.HandoverWindow.podsListUsable at_ (← IO.monoMsNow) then return .ok pods
    else listFlaredPodsE crName ns
  | none => listFlaredPodsE crName ns

/-- The StatefulSet's update revision (status.updateRevision): the revision
    every pod must be created from. With updateStrategy OnDelete the
    operator replaces the pods that are not on it (A0). -/
def statefulSetUpdateRevision (stsName ns : String) : IO (Except String String) := do
  match ← kubectl ["get", "statefulset", stsName, "-n", ns, "-o", "jsonpath={.status.updateRevision}"] with
  | .ok out =>
    if out.trim.isEmpty then return .error s!"statefulset {stsName} has no updateRevision yet"
    else return .ok out.trim
  | .error e => return .error e

/-- Node keys of pods that are Terminating (have a deletionTimestamp). -/
def terminatingPodKeys (pods : List PodInfo) : List String :=
  (pods.filter (·.terminating)).map (·.toNodeKey)


/-- Failure-swallowing wrapper for callers where an empty answer is safe
    (topology broadcast just sends to nobody this tick). The RECONCILE path
    must NOT use this: an API failure fabricated as \"zero pods\" walks
    straight into dead-node detection. It uses listFlaredPodsE and aborts
    the cycle instead. -/
def listFlaredPods (crName ns : String) : IO (List PodInfo) := do
  match ← listFlaredPodsE crName ns with
  | .error _ => return []
  | .ok pods => return pods

/-- (service, pod) whose update was refused, with the time (mono ms): not
    tried again for `serviceRefusalBackoffMs`. -/
initialize serviceRefusedRef : IO.Ref (List (String × String × Nat)) ← IO.mkRef []

def serviceRefusalBackoffMs : Nat := 30000

/-- Patch a K8s Service selector to route traffic to a specific pod.
    Uses retry logic for resilience.

    kubectl patch svc <svcName> -n <ns> -p '{"spec":{"selector":{"statefulset.kubernetes.io/pod-name":"<podName>"}}}' -/
def patchClientServiceSelector (svcName ns podName : String) : IO (Except String Unit) := do
  -- see StateMachine/ServiceSelector: no patch when the selector is already
  -- right; the patch is selector-only; only a dual-stack refusal is retried,
  -- with the Service's own first IP family
  let shape ← match ← kubectl ["get", "svc", svcName, "-n", ns, "-o", FlareOperator.ServiceSelector.shapeJsonpath] with
    | .ok out => pure (FlareOperator.ServiceSelector.parseShape out)
    | .error _ => pure none
  if !FlareOperator.ServiceSelector.needsPatch shape podName then return .ok ()
  let now ← IO.monoMsNow
  if let some (_, _, t) := (← serviceRefusedRef.get).find? (fun (s, p, _) => s == svcName && p == podName) then
    if FlareOperator.ServiceSelector.inBackoff (now - t) serviceRefusalBackoffMs then
      return .error s!"service {svcName} was refused an update to {podName} {now - t}ms ago; not tried again for {serviceRefusalBackoffMs}ms"
  let patchWith (patch : String) : IO (Except String Unit) := do
    match ← kubectl ["patch", "svc", svcName, "-n", ns, "-p", patch] with
    | .error e => return .error e
    | .ok _ => return .ok ()
  let r ← retry s!"patch service {svcName}" (patchWith (FlareOperator.ServiceSelector.selectorPatch podName))
  let r ← match r with
    | .error e =>
      if FlareOperator.ServiceSelector.dualStackUnsupported e then
        match FlareOperator.ServiceSelector.singleStackPatch shape podName with
        | some p => retry s!"patch service {svcName} (single-stack)" (patchWith p)
        | none => pure (.error e)
      else pure (.error e)
    | .ok () => pure (.ok ())
  match r with
  | .ok () =>
    serviceRefusedRef.modify (·.filter fun (s, _, _) => s != svcName)
  | .error _ =>
    serviceRefusedRef.modify fun l => (svcName, podName, now) :: l.filter fun (s, _, _) => s != svcName
  return r

/-- GRACEFUL pod deletion (no force, full grace period): the pod goes
    Terminating with its full preStop window, so the operator's drain path
    sees it and performs the demote+promote handoff. Used by the empty-master
    self-heal — the whole point is to route through the PROVEN drain
    machinery instead of yanking the pod out from under it. -/
def deletePodGraceful (podName ns : String) : IO (Except String Unit) := do
  match ← kubectl ["delete", "pod", podName, "-n", ns, "--wait=false"] with
  | .error e => return .error e
  | .ok _ => return .ok ()

/-- metadata.uid of a pod, or none if it cannot be read (absent, API error). -/
def podUid (podName ns : String) : IO (Option String) := do
  match ← kubectl ["get", "pod", podName, "-n", ns, "-o", "jsonpath={.metadata.uid}"] with
  | .ok out => let u := out.trim; return (if u.isEmpty then none else some u)
  | .error _ => return none

/-- Short-budget, read-only API calls for the round-robin topology audit.
    Do not inherit the generic kubectl 30-second budget three times per pass. -/
private def topologyProbeCommand (seconds : Nat) (args : Array String) : IO (Option String) := do
  try
    let r ← WindowApiLog.timedOutput "get nodes/pods probe" {
      cmd := "timeout"
      args := #["-k", "1", toString seconds, "kubectl"] ++ args }
    return if r.exitCode == 0 then some r.stdout else none
  catch _ => return none

/-- TEST SEAM (SAF-08 / CHECK-01-observation E2E). Unset in production, this
    is one getEnv per probe. When `FLARE_TEST_PROBE_BARRIER` names a
    directory and `<dir>/probe-arm-<pod>` exists, the probe of THAT pod stops
    after its first UID read: it writes the UID it read to
    `<dir>/probe-reached`, removes the arm file, and waits for
    `<dir>/probe-release` (at most 30 s, so a stale arm file cannot wedge the
    loop that also renews the lease). The E2E replaces the pod under the same
    name while the probe is held, which is the race the UID bracket exists
    for. -/
private def probeBarrier (podName uid : String) : IO Unit := do
  match ← IO.getEnv "FLARE_TEST_PROBE_BARRIER" with
  | none => pure ()
  | some dir =>
    let arm : System.FilePath := dir ++ s!"/probe-arm-{podName}"
    if !(← arm.pathExists) then pure ()
    else
      let reached : System.FilePath := dir ++ "/probe-reached"
      let release : System.FilePath := dir ++ "/probe-release"
      IO.eprintln s!"[flare-operator] TEST SEAM: topology probe of {podName} held after the first UID read (uid={uid})"
      try IO.FS.writeFile reached s!"{uid}\n" catch _ => pure ()
      try IO.FS.removeFile arm catch _ => pure ()
      let mut released := false
      for _ in [0:300] do        -- 300 x 100ms = 30s ceiling
        if (← release.pathExists) then
          released := true
          break
        IO.sleep 100
      IO.eprintln s!"[flare-operator] TEST SEAM: topology probe of {podName} {if released then "released" else "timed out after 30s"}"
      try IO.FS.removeFile release catch _ => pure ()
      try IO.FS.removeFile reached catch _ => pure ()

/-- Bracket a stats reply with Pod UID reads. No cached result is reused.
    Command payload is fixed; pod/namespace are separate argv elements. -/
def topologyProbe (podName ns : String) : IO (Option String × Option String × Option String) := do
  let args := #["get", "pod", podName, "-n", ns, "-o", "jsonpath={.metadata.uid}"]
  let before := (← topologyProbeCommand 2 args).map String.trim
  if before.isNone || before == some "" then return (none, none, none)
  probeBarrier podName (before.getD "")
  let reply ← topologyProbeCommand 3 #["exec", "-n", ns, podName, "--", "bash", "-c",
    "exec 3<>/dev/tcp/localhost/12121; printf 'stats\\r\\n' >&3; while IFS= read -r line; do printf '%s\\n' \"$line\"; case \"$line\" in END*) break;; esac; done <&3; exec 3>&-"]
  let after := (← topologyProbeCommand 2 args).map String.trim
  return (before, after, reply)

/-- The shell command that deletes a pod with the observed UID as an API-side
    PRECONDITION (DeleteOptions.preconditions.uid), so the apiserver itself
    rejects the request (409 Conflict) if a pod of the same name now has a
    different UID. `kubectl delete` cannot send a DeleteOptions body, so this
    speaks to the API directly with the pod's service-account token. Exposed
    as a pure string so the E2E harness can run the exact same command inside
    the operator pod against a replaced pod and prove the refusal. Prints the
    HTTP status on the last line. -/
def uidPreconditionDeleteCommand (podName ns uid : String)
    (apiBase : String := "https://kubernetes.default.svc") (resource : String := "pods") : String :=
  let sa := "/var/run/secrets/kubernetes.io/serviceaccount"
  let body := s!"\{\"apiVersion\":\"meta.k8s.io/v1\",\"kind\":\"DeleteOptions\",\"preconditions\":\{\"uid\":\"{uid}\"},\"propagationPolicy\":\"Background\"}"
  -- DEADLINES (review): --connect-timeout bounds the TCP/TLS connect,
  -- --max-time bounds the whole exchange, so a server that accepts and then
  -- never answers cannot stall the reconcile (and with it the lease renewal).
  -- curl's own exit code is printed after the status so the caller can tell
  -- "timed out" (28) from an HTTP refusal.
  s!"curl -sS -X DELETE --connect-timeout 3 --max-time 10 --cacert {sa}/ca.crt -H \"Authorization: Bearer $(cat {sa}/token)\" -H 'Content-Type: application/json' -d '{body}' -w '\n%\{http_code}' {apiBase}/api/v1/namespaces/{ns}/{resource}/{podName}; echo \"\ncurl_exit=$?\""

/-- Delete a pod ONLY IF its UID equals `expectedUid`, enforced by the API
    server (review item 1: a client-side re-read followed by a name delete
    still races a same-name replacement). 200/202 = deleted; 409 = the
    precondition failed, i.e. a different pod now holds the name; 404 =
    already gone. -/
def deleteWithUidPrecondition (resource podName ns expectedUid : String) : IO (Except String Unit) := do
  -- Outer wall as well (same policy as the kubectl wrapper): SIGTERM at 20s,
  -- SIGKILL 5s later, so this call returns within ~25s whatever curl does.
  -- A timeout or transport failure does NOT mean "not deleted": the API may
  -- have accepted the delete and only the response was lost. The outcome is
  -- UNKNOWN; the caller must re-observe the pod before deciding anything.
  let out ← IO.Process.output { cmd := "timeout", args := #["-k", "5", "20", "sh", "-c", uidPreconditionDeleteCommand podName ns expectedUid (resource := resource)] }
  if out.exitCode == 124 then
    return .error s!"delete with UID precondition for {podName} hit the wall (20s, +5s kill grace) with no answer from the API: deletion outcome UNKNOWN — re-observe the pod before any retry"
  let lines := (out.stdout.splitOn "\n").filter (· != "")
  let curlExit := (lines.find? (·.startsWith "curl_exit=")).map (·.drop "curl_exit=".length) |>.getD "?"
  let code := ((lines.filter (fun l => !l.startsWith "curl_exit=")).getLast?.getD "").trim
  if curlExit != "0" then
    return .error s!"delete with UID precondition for {podName}: transport failure (curl exit {curlExit}: {out.stderr.trim}); deletion outcome UNKNOWN — the API may have accepted it and only the answer was lost; re-observe the pod before any retry"
  match code with
  | "200" | "202" => return .ok ()
  | "409" => return .error s!"apiserver refused: {resource} {podName} no longer has UID {expectedUid} (precondition failed; a replacement holds the name) — not deleted"
  | "404" => return .error s!"{resource} {podName} is already gone"
  | _ => return .error s!"delete with UID precondition failed (http {code}): {out.stderr.trim}"

def deletePodWithUidPrecondition (podName ns expectedUid : String) : IO (Except String Unit) :=
  deleteWithUidPrecondition "pods" podName ns expectedUid

/-- The ConfigMap fence (design P1-1, the `node-map` row): the generation is
    installed as an annotation before this leader's first write, and every
    write is a JSON patch that tests the resourceVersion read (or the one the
    last own write returned) — a newer leader's annotation or write makes the
    patch fail, and the next read sees a larger annotation. Zero = fence off
    (the legacy write). -/
initialize configMapFenceGenRef : IO.Ref Nat ← IO.mkRef 0
/-- The leadership generation of this process (`startupGeneration`, set once when it
    becomes the leader; 0 until then). The handover ledger's leader epoch is
    `HandoverDrive.ledgerEpoch` of it. -/
initialize leadershipGenRef : IO.Ref Nat ← IO.mkRef 0
/-- The epoch the handover ledger carries for a leader whose Lease tenure shows `transitions`. -/
def ledgerEpochNow (transitions : Nat) : IO Nat := do
  return HandoverDrive.ledgerEpoch (← leadershipGenRef.get) transitions
/-- (configmap, resourceVersion, annotation gen) as this process last wrote or read it -/
initialize configMapCacheRef : IO.Ref (Option (String × String × Nat)) ← IO.mkRef none

def fenceAnnotation : String := "flare.gree.net/fence-gen"

/-- (resourceVersion, fence annotation, `data.nodeMap`, whether `metadata.annotations` exists at all) -/
def readConfigMapFenceFull (cmName ns : String) : IO (Except String (String × Nat × Option String × Bool)) := do
  match ← kubectl ["get", "configmap", cmName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"configmap read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"configmap read: JSON did not parse: {e}"
    | .ok j =>
      let rv := ((j.getObjVal? "metadata" >>= (·.getObjValAs? String "resourceVersion"))).toOption.getD ""
      let ann := ((j.getObjVal? "metadata" >>= (·.getObjVal? "annotations") >>= (·.getObjValAs? String fenceAnnotation))).toOption
      let data := ((j.getObjVal? "data" >>= (·.getObjValAs? String "nodeMap"))).toOption
      if rv.isEmpty then return .error "configmap read: no resourceVersion"
      let hasAnns := ((j.getObjVal? "metadata" >>= (·.getObjVal? "annotations"))).toOption.isSome
      return .ok (rv, (ann.bind (·.toNat?)).getD 0, data, hasAnns)

def readConfigMapFence (cmName ns : String) : IO (Except String (String × Nat × Option String)) := do
  match ← readConfigMapFenceFull cmName ns with
  | .error e => return .error e
  | .ok (rv, ann, data, _) => return .ok (rv, ann, data)

/-- A patch with `ops`, answering the new resourceVersion (`-o json`), or the
    refusal. -/
def patchConfigMap (cmName ns : String) (ops : List Lean.Json) : IO (Except String String) := do
  let out ← WindowApiLog.timedOutput "patch configmap" { cmd := "timeout", args := #["-k", "1", "10", "kubectl", "patch", "configmap", cmName, "-n", ns,
    "--type=json", "-o", "json", "-p", (Lean.Json.arr ops.toArray).compress] }
  if out.exitCode != 0 then return .error s!"configmap patch refused: {out.stderr.trim}"
  match Lean.Json.parse out.stdout with
  | .ok j => return .ok (((j.getObjVal? "metadata" >>= (·.getObjValAs? String "resourceVersion"))).toOption.getD "")
  | .error _ => return .ok ""

/-- Install `g` on the ConfigMap (before this leader's first write). A larger
    annotation is `stale`; an equal one is already installed. -/
def installConfigMapGen (cmName ns : String) (g : Nat) : IO (Except String Bool) := do
  match ← readConfigMapFenceFull cmName ns with
  | .error e => return .error e
  | .ok (rv, ann, _, hasAnns) =>
    if ann > g then return .ok false
    else if ann == g then
      configMapFenceGenRef.set g
      configMapCacheRef.set (some (cmName, rv, g))
      return .ok true
    else
      -- a ConfigMap created without any annotation has no `metadata.annotations` object: a JSON
      -- patch `add` of a key under a missing parent is refused as invalid, so the object is added whole
      let op := if !hasAnns
        then Lean.Json.mkObj [("op", "add"), ("path", "/metadata/annotations"), ("value", Lean.Json.mkObj [(fenceAnnotation, Lean.Json.str (toString g))])]
        else if ann == 0
        then Lean.Json.mkObj [("op", "add"), ("path", s!"/metadata/annotations/{fenceAnnotation.replace "/" "~1"}"), ("value", Lean.Json.str (toString g))]
        else Lean.Json.mkObj [("op", "replace"), ("path", s!"/metadata/annotations/{fenceAnnotation.replace "/" "~1"}"), ("value", Lean.Json.str (toString g))]
      match ← patchConfigMap cmName ns [Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)], op] with
      | .ok rv2 =>
        configMapFenceGenRef.set g
        configMapCacheRef.set (some (cmName, rv2, g))
        return .ok true
      | .error e => return .error e

/-- The fenced write of the node map: a JSON patch of `data.nodeMap` that
    tests the resourceVersion. With a cached resourceVersion (the last own
    write / install) it is ONE call; a refusal drops the cache and re-reads
    once, where a larger annotation stops this leader (`superseded`). -/
def writeConfigMapFenced (cmName ns data : String) (g : Nat) : IO (Except String Unit) := do
  let attempt := fun (rv : String) =>
    patchConfigMap cmName ns [
      Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)],
      Lean.Json.mkObj [("op", "replace"), ("path", "/data/nodeMap"), ("value", Lean.Json.str data)]]
  let cached ← configMapCacheRef.get
  if let some (c, rv, _) := cached then
    if c == cmName then
      match ← attempt rv with
      | .ok rv2 =>
        configMapCacheRef.set (some (cmName, rv2, g))
        return .ok ()
      | .error _ => configMapCacheRef.set none
  match ← readConfigMapFence cmName ns with
  | .error e => return .error e
  | .ok (rv, ann, _) =>
    if ann > g then return .error s!"superseded: the node-map ConfigMap carries fence-gen {ann} > {g}"
    else if ann < g then return .error s!"the node-map ConfigMap does not carry this leader's generation {g} (installed {ann})"
    else match ← attempt rv with
      | .ok rv2 =>
        configMapCacheRef.set (some (cmName, rv2, g))
        return .ok ()
      | .error e => return .error e

/-- The map version a persisted node-map `data` holds (`version=` line). -/
def nodeMapDataVersion (data : String) : Nat :=
  (FlareClusterState.fromNodeMapData data).nodeMapVersion

/-- May the node map of version `ours` replace the stored `data`? Never a newer
    one: a persisted map is only ever replaced by the same or a higher version
    (SAF-09: what a publish carries is what the ConfigMap holds). -/
def persistMayReplace (ours : Nat) (stored : Option String) : Bool :=
  match stored with
  | some d => nodeMapDataVersion d ≤ ours
  | none => true

/-- What the precondition persist needs of the API (`casPersistWith`); the real
    one is `kubectl` (`casPersistNodeMap`), a test passes an in-memory object. -/
structure CmOps where
  /-- the resourceVersion the last own write returned (none = unknown) -/
  cachedRv : IO (Option String)
  setCachedRv : Option String → IO Unit
  /-- (resourceVersion, `data.nodeMap`) as the object holds them now; an error
      naming `NotFound` when the object does not exist -/
  read : IO (Except String (String × Option String))
  /-- replace `data.nodeMap` only if the object still has this resourceVersion;
      the new resourceVersion, or the refusal -/
  patchIf : String → String → IO (Except String String)
  /-- create the object with `data.nodeMap`; an error naming `AlreadyExists`
      when it does -/
  create : String → IO (Except String Unit)

/-- The node map persisted in ONE request that carries a precondition (what the
    old blind merge patch did not): a patch of `data.nodeMap` that tests the
    object's `resourceVersion` — the one the last own write returned (the
    cache), or the one just read. A refusal (someone wrote the object since)
    drops the cache, reads the object again and, when the version it holds is
    NEWER than ours, stops with an error (it is never overwritten with an older
    map; the caller holds its publish); else patches with the fresh
    resourceVersion. An object that does not exist is created (a create race is
    an AlreadyExists, which reads the winner and goes on from there, never an
    overwrite). Persisted-before-publish (SAF-09) is the caller's: it publishes
    only after `.ok`. -/
def casPersistWith (ops : CmOps) (data : String) : IO (Except String Unit) := do
  let ours := nodeMapDataVersion data
  if let some rv := ← ops.cachedRv then
    if !rv.isEmpty then
      match ← ops.patchIf rv data with
      | .ok rv2 => ops.setCachedRv (some rv2); return .ok ()
      | .error _ => ops.setCachedRv none
  let mut lastErr := "the node-map ConfigMap could not be written"
  for _ in [0:3] do
    match ← ops.read with
    | .error e =>
      if (e.splitOn "NotFound").length > 1 then
        match ← ops.create data with
        | .ok _ => ops.setCachedRv none; return .ok ()
        | .error e2 =>
          lastErr := s!"configmap create failed: {e2}"
          -- another writer created it first: read what it holds
          if (e2.splitOn "AlreadyExists").length > 1 then continue else return .error lastErr
      else return .error e
    | .ok (rv, stored) =>
      if !persistMayReplace ours stored then
        return .error s!"the node-map ConfigMap already holds a newer map (v{(stored.map nodeMapDataVersion).getD 0} > v{ours}): not overwritten"
      match ← ops.patchIf rv data with
      | .ok rv2 => ops.setCachedRv (some rv2); return .ok ()
      | .error e => lastErr := e; ops.setCachedRv none
  return .error lastErr

/-- `casPersistWith` against the cluster (kubectl). -/
def casPersistNodeMap (cmName ns data : String) : IO (Except String Unit) := do
  let ops : CmOps := {
    cachedRv := do
      match ← configMapCacheRef.get with
      | some (c, rv, _) => pure (if c == cmName then some rv else none)
      | none => pure none
    setCachedRv := fun
      | some rv => do
        let g ← configMapFenceGenRef.get
        configMapCacheRef.set (some (cmName, rv, g))
      | none => configMapCacheRef.set none
    read := do
      match ← readConfigMapFence cmName ns with
      | .error e => pure (.error e)
      | .ok (rv, _, stored) => pure (.ok (rv, stored))
    patchIf := fun rv d =>
      patchConfigMap cmName ns [
        Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)],
        Lean.Json.mkObj [("op", "add"), ("path", "/data/nodeMap"), ("value", Lean.Json.str d)]]
    create := fun d => do
      let manifest := (Lean.Json.mkObj [
        ("apiVersion", "v1"), ("kind", "ConfigMap"),
        ("metadata", Lean.Json.mkObj [("name", Lean.Json.str cmName), ("namespace", Lean.Json.str ns)]),
        ("data", Lean.Json.mkObj [("nodeMap", Lean.Json.str d)])]).compress
      match ← kubectlApplyManifest manifest "create" with
      | .ok _ => pure (.ok ())
      | .error e => pure (.error e) }
  casPersistWith ops data

/-- Update (or create) a ConfigMap with the current node-map data.
    Used to persist the operator's view of the cluster. One request with a
    precondition (`casPersistNodeMap`) in the steady state; the 100 ms window's
    leader (a generation installed on the ConfigMap) keeps its fenced patch. -/
def updateFlaredConfigMap (cmName ns : String) (nodeMapData : String) : IO (Except String Unit) := do
  -- the 100 ms window's leader (a generation installed on the ConfigMap):
  -- one fenced patch, never a blind apply; a superseded leader stops here
  let g ← configMapFenceGenRef.get
  if g > 0 then
    match ← writeConfigMapFenced cmName ns nodeMapData g with
    | .ok () => return .ok ()
    | .error e =>
      if e.startsWith "superseded" then
        configMapFenceGenRef.set 0
        return .error e
      -- the ConfigMap object may not exist yet (first build): the create below
      if (e.splitOn "NotFound").length > 1 then pure () else return .error e
  casPersistNodeMap cmName ns nodeMapData

-- ===========================================================================
-- Cluster Replication Bridge Functions
-- ===========================================================================

/-- Run a command inside a pod via kubectl exec. -/
def execInPod (podName ns : String) (cmd : List String) : IO (Except String String) := do
  kubectl (["exec", podName, "-n", ns, "--"] ++ cmd)

/-- Send SIGHUP to all pods in a cluster to trigger config reload.
    When flared receives SIGHUP, it re-registers with the index server (operator),
    receiving the full updated topology via the node sync response. -/
def sendSighupToPods (crName ns : String) : IO Unit := do
  let pods ← listFlaredPods crName ns
  for pod in pods do
    match ← execInPod pod.name ns ["kill", "-HUP", "1"] with
    | .error e =>
      IO.eprintln s!"[flare-operator] warning: SIGHUP to {pod.name} failed: {e}"
    | .ok _ => pure ()

/-- The signal state of the current config rewrite (`ConfSignal`). -/
structure ConfSignalState where
  /-- needle of the rewrite -/
  needle : String := ""
  /-- pod name|uid keys recorded BEFORE their exec: at most once, never resent -/
  attempted : List String := []
  /-- uids of the first listing of the rewrite; later uids are fresh pods -/
  known : Option (List String) := none
  /-- attempts whose exec failed or was ambiguous, with the pass number -/
  ambiguous : FlareOperator.ConfSignal.Ambiguous := []
  /-- ambiguous pods that got their one bounded re-signal -/
  resent : List String := []
  /-- passes of this rewrite -/
  tick : Nat := 0
  deriving Inhabited

initialize confSignalRef : IO.Ref ConfSignalState ← IO.mkRef {}

/-- Ambiguous or failed SIGHUP execs since the operator started (a counted
    warning: the pod, uid and error are logged too). -/
initialize confSignalAmbiguousCount : IO.Ref Nat ← IO.mkRef 0

/-- A config rewrite starts: nobody is signalled for it yet. -/
def beginConfSignal (needle : String) : IO Unit :=
  confSignalRef.set { needle := needle }

/-- One non-blocking pass of the signal for the rewrite carrying `needle`:
    SIGHUP, one pod at a time, each pod whose MOUNTED extra.conf already holds
    `needle` and that was not signalled for this rewrite. No SIGHUP goes to a
    pod that would re-read the old file. AT MOST ONCE per pod uid: the pod is
    recorded before the exec; a failed or ambiguous exec is warned, counted and
    not retried here (one bounded re-signal later, `ConfSignal.resignalDue`).
    The uid is read before and after the exec and must equal the listed one.
    Returns true when the rewrite is finished. -/
def sighupLandedPods (crName ns needle : String) : IO Bool := do
  let pods ← listFlaredPods crName ns
  let st0 ← confSignalRef.get
  let mut st := if st0.needle == needle then st0 else { needle := needle }
  st := { st with tick := st.tick + 1 }
  if st.known.isNone && !pods.isEmpty then
    st := { st with known := some (pods.map (·.uid)) }
  let known := st.known.getD []
  let mut states : List FlareOperator.ConfSignal.PodConf := []
  for pod in pods do
    let key := s!"{pod.name}|{pod.uid}"
    let fresh := st.known.isSome && !known.contains pod.uid
    let landed ← if st.attempted.contains key || fresh then pure true else
      match ← execInPod pod.name ns ["sh", "-c", "cat /etc/flared/extra.conf 2>/dev/null || true"] with
      | .ok content => pure (decide ((content.splitOn needle).length > 1))
      | .error _ => pure false
    states := states ++ [{ key := key, landed := landed, fresh := fresh }]
  let due := FlareOperator.ConfSignal.resignalDue st.tick st.ambiguous st.resent states
  let mut first := true
  for p in FlareOperator.ConfSignal.toSignal st.attempted states ++ due do
    let isResend := st.attempted.contains p.key
    let name := (p.key.splitOn "|").headD ""
    let uid := (p.key.splitOn "|").getD 1 ""
    -- the pod must still be the listed incarnation before anything is sent
    if !FlareOperator.ConfSignal.sameIncarnation uid (← podUid name ns) then
      IO.eprintln s!"[flare-operator] SIGHUP to {name} (uid {uid}) skipped: the pod was replaced or unreadable; a new pod is decided on its own"
      continue
    if !first then IO.sleep FlareOperator.ConfSignal.staggerMs.toUInt32
    first := false
    -- recorded BEFORE the exec: at most once
    st := { st with attempted := FlareOperator.ConfSignal.recordAttempt st.attempted p.key }
    if isResend then st := { st with resent := st.resent ++ [p.key] }
    let r ← execInPod name ns ["kill", "-HUP", "1"]
    for k in FlareOperator.ConfSignal.afterExecKeys name uid (← podUid name ns) do
      st := { st with attempted := FlareOperator.ConfSignal.recordAttempt st.attempted k }
    match r with
    | .error e =>
      confSignalAmbiguousCount.modify (· + 1)
      let n ← confSignalAmbiguousCount.get
      IO.eprintln s!"[flare-operator] WARNING: SIGHUP to {name} (uid {uid}) failed or its reply was lost: {e}; not retried by this path (ambiguous SIGHUPs so far: {n}); one bounded re-signal after {FlareOperator.ConfSignal.resignalAfterTicks} passes"
      if !isResend && !(st.ambiguous.any (·.1 == p.key)) then
        st := { st with ambiguous := st.ambiguous ++ [(p.key, st.tick)] }
    | .ok _ => pure ()
  confSignalRef.set st
  return FlareOperator.ConfSignal.finished st.attempted st.ambiguous st.resent states

/-- Single-pass check: does every flared pod's MOUNTED extra.conf already
    contain `needle`? kubelet propagates ConfigMap updates asynchronously
    (up to ~60-90s), so a SIGHUP sent right after `kubectl apply` makes
    flared re-read the OLD file. Callers SIGHUP immediately anyway (harmless,
    and correct when propagation happens to be fast), record the needle as
    pending, and re-run this check once per reconcile tick — re-signalling
    when it finally returns true. Never sleeps: one `cat` per pod, so the
    reconcile loop stays responsive (a blocking wait here once stalled the
    loop for minutes and starved every other reconcile duty). -/
def confLandedOnAllPods (crName ns needle : String) : IO Bool := do
  let pods ← listFlaredPods crName ns
  if pods.isEmpty then
    return false
  for pod in pods do
    match ← execInPod pod.name ns ["sh", "-c", "cat /etc/flared/extra.conf 2>/dev/null || true"] with
    | .ok content =>
      if (content.splitOn needle).length <= 1 then
        return false
    | .error _ => return false
  return true

/-- The cluster-replication section of `extra.conf` (never empty: with
    replication off it is still an explicit `cluster-replication = false`). -/
def renderReplicationBlock (repl : Option ClusterReplicationSpec) (offSnapshotPush : Bool := true) : String :=
  match repl with
    | some r =>
      let enabled := if r.enabled then "true" else "false"
      String.intercalate "\n" [
        s!"cluster-replication = {enabled}",
        s!"cluster-replication-server-name = {r.serverName}",
        s!"cluster-replication-server-port = {r.port}",
        s!"cluster-replication-mode = {r.mode}",
        s!"cluster-replication-concurrency = {r.concurrency}"
      ] ++ (if r.snapshotPush then "" else "\ncluster-replication-snapshot-push = false")
    | none =>
      -- ALWAYS an explicit false, never omission: flared's SIGHUP reload
      -- only updates keys PRESENT in the file (ini_option::reload guards
      -- every assignment with opt_var_map.count), so silently REMOVING
      -- `cluster-replication = true` leaves a running flared replicating
      -- forever on its stale in-memory true. The classic flare-tools stop
      -- procedure was two-step ("= false" + reload, THEN remove + reload)
      -- for exactly this reason; an always-present explicit value collapses
      -- it into one declarative line.
      -- With replication off the snapshot-push switch is still rendered
      -- when the CR sets it false: flared then REFUSES an incoming push
      -- (destination side, user decision 2026-10-13 item 1). Default true
      -- renders nothing (file unchanged).
      "cluster-replication = false" ++ (if offSnapshotPush then "" else "\ncluster-replication-snapshot-push = false")

/-- Render `extra.conf` content from rocksdb + optional cluster-replication
    sections. Sections are separated by a blank line when both are present so
    the file stays readable. Returns the empty string when neither section has
    anything to emit. -/
def renderFlaredExtraConf (rocksdb : RocksdbConfigSpec)
    (repl : Option ClusterReplicationSpec) (offSnapshotPush : Bool := true) : String :=
  let rocksdbBlock := rocksdb.toExtraConf
  let replBlock := renderReplicationBlock repl offSnapshotPush
  match rocksdbBlock, replBlock with
  | "", r  => r
  | a,  b  => a ++ "\n\n" ++ b

/-- Apply a ConfigMap named `{crName}-config` with the given `extra.conf`
    content via `kubectl create --dry-run=client -o yaml | kubectl apply -f -`.
    This is an upsert: it creates the ConfigMap if missing, or replaces its
    `extra.conf` key if present. -/
private def applyExtraConfConfigMap (crName ns content : String)
    : IO (Except String Unit) := do
  let cmName := s!"{crName}-config"
  -- Log content summary for production debugging (hash + byte count + first line).
  -- Full content is not logged to avoid leaking sensitive config values.
  let contentLines := content.splitOn "\n" |>.filter (· != "")
  let firstLine := contentLines.headD "(empty)"
  IO.eprintln s!"[flare-operator] ConfigMap {cmName}: {content.length} bytes, {contentLines.length} lines, first: {firstLine}"
  -- Shell-free create-or-update (see updateFlaredConfigMap). `content` is rendered
  -- from CRD-supplied values (replication server name etc.); keep it off `sh -c`.
  match ← kubectl ["create", "configmap", cmName, "-n", ns,
                   s!"--from-literal=extra.conf={content}",
                   "-o", "yaml", "--dry-run=client"] with
  | .error e => return .error s!"extra.conf configmap render failed: {e}"
  | .ok manifest =>
    match ← kubectlApplyManifest manifest with
    | .error e => return .error s!"extra.conf configmap apply failed: {e}"
    | .ok _ => return .ok ()

/-- Read the `extra.conf` key from `{crName}-config`, if present. -/
def readFlaredExtraConf (crName ns : String) : IO (Except String String) := do
  kubectl ["get", "configmap", s!"{crName}-config", "-n", ns,
           "-o", "jsonpath={.data.extra\\.conf}"]

/-- Update (or create) a ConfigMap with cluster replication config.
    ConfigMap name: {crName}-config, data key: "extra.conf".

    Preserves any rocksdb configuration passed in alongside the replication
    spec: the rendered file contains both sections when `rocksdb.hasAny` is
    true. -/
def updateFlaredReplicationConfig (crName ns : String) (repl : ClusterReplicationSpec)
    (rocksdb : RocksdbConfigSpec := {})
    : IO (Except String Unit) := do
  let content := renderFlaredExtraConf rocksdb (some repl)
  applyExtraConfConfigMap crName ns content

/-- Update (or create) the ConfigMap with only the rocksdb section.
    Used when cluster-replication is disabled but the CR still sets
    `spec.rocksdb.*` — we still need those lines in `extra.conf`.

    No-op (returns .ok) if `rocksdb.hasAny` is false: we do not want to
    overwrite a ConfigMap that may already contain other hand-edited keys
    when the user has not asked for any rocksdb tuning. -/
def updateFlaredRocksdbConfig (crName ns : String) (rocksdb : RocksdbConfigSpec)
    (offSnapshotPush : Bool := true)
    : IO (Except String Unit) := do
  if !rocksdb.hasAny && offSnapshotPush then
    return .ok ()
  let content := renderFlaredExtraConf rocksdb none offSnapshotPush
  applyExtraConfConfigMap crName ns content

/-- Rewrite {cr}-config with the replication block DISABLED (rocksdb
    settings kept). Unlike updateFlaredRocksdbConfig this ALWAYS writes,
    even when rocksdb has nothing to say — the point is to flip the file to
    an explicit `cluster-replication = false` so the next SIGHUP actually
    stops a running replication (reload ignores ABSENT keys, so plain
    removal would leave flared replicating on its stale in-memory true). -/
def clearFlaredReplicationConfig (crName ns : String) (rocksdb : RocksdbConfigSpec := {})
    (offSnapshotPush : Bool := true)
    : IO (Except String Unit) :=
  applyExtraConfConfigMap crName ns (renderFlaredExtraConf rocksdb none offSnapshotPush)

/-- Read status.migrationPhase from the FlareCluster CR (None when unset
    or unreadable — safe default: a fresh cluster has no migration). -/
def readMigrationPhase (crName ns : String) : IO MigrationPhase := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns,
      "-o", "jsonpath={.status.migrationPhase}"] with
  | .ok s =>
    return (match s.trim with
      | "Dumping" => .Dumping
      | "Forwarding" => .Forwarding
      | _ => .None)
  | .error _ => return .None

/-- Update CRD status.migrationPhase via kubectl patch. -/
def patchFlareClusterStatus (crName ns : String) (phase : MigrationPhase)
    : IO (Except String Unit) := do
  let patch := s!"\{\"status\":\{\"migrationPhase\":\"{phase.toString}\"}}"
  let result ← kubectl ["patch", "flarecluster", crName, "-n", ns,
    "--subresource=status", "--type=merge", "-p", patch]
  match result with
  | .error e => return .error e
  | .ok _ => return .ok ()

/-- The replica-repair ledger persisted in `status.replicaRepairs` (SC-03 /
    SAF-05): pending requests AND last-seen drop counters, so an operator
    restart neither forgets a repair nor re-baselines the counters.

    Three outcomes, kept distinct on purpose (item 4): `.ok none` = the CR
    has no ledger (a fresh cluster: start with baselines); `.ok (some l)` =
    restored; `.error` = the API call failed, the reply did not parse, or
    the stored ledger is corrupt. An error must NOT be treated as absence —
    starting from an empty ledger over a pending request loses the request
    and re-baselines the counters, so the caller retries and holds repair
    actions until a read succeeds. -/
def readRepairLedger (crName ns : String) : IO (Except String (Option ReplicaRepair.Ledger)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"ledger read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"ledger read: CR JSON did not parse: {e}"
    | .ok j =>
      match j.getObjVal? "status" >>= (·.getObjVal? "replicaRepairs") with
      | .error _ => return .ok none
      | .ok r =>
        match ReplicaRepair.Ledger.fromJson? r with
        | some l => return .ok (some l)
        | none => return .error "ledger read: status.replicaRepairs is present but does not parse (corrupt); refusing to start from an empty ledger"

/-- Persist the ledger (merge patch on the status subresource; the whole
    object is rewritten, arrays included). -/
def writeRepairLedger (crName ns : String) (l : ReplicaRepair.Ledger) : IO (Except String Unit) := do
  let patch := (Lean.Json.mkObj [("status", Lean.Json.mkObj [("replicaRepairs", l.toJson)])]).compress
  match ← kubectl ["patch", "flarecluster", crName, "-n", ns,
      "--subresource=status", "--type=merge", "-p", patch] with
  | .error e => return .error e
  | .ok _ => return .ok ()

/-- The token of the next CAS (CasToken): the ledger this process wrote by its last
    successful CAS and the resourceVersion that write answered with (`ns/cr`). The next
    CAS tests the object's resourceVersion against it instead of reading the object
    first (one kubectl process less). The API server decides: any other write of the
    object in between changes the resourceVersion, the patch is refused, and the
    object is read fresh and the entry decided again. Dropped by every CAS that was
    not confirmed, and by this process's own other writes of the object. -/
initialize casLastWritten : IO.Ref (Option CasToken.Token) ← IO.mkRef none

/-- The handover ledger persisted in `status.handovers` (flare-lossless-
    handover): an operator restart resumes a handover where it was (a map V1
    already sent is always finished by a promote or a rollback). Same three
    outcomes as the repair ledger: absent, restored, or an error that must
    not be taken for absence. -/
def readHandovers (crName ns : String) : IO (Except String (Option Handover.Ledger)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"handover read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"handover read: CR JSON did not parse: {e}"
    | .ok j =>
      match j.getObjVal? "status" >>= (·.getObjVal? "handovers") with
      | .error _ => return .ok none
      | .ok r =>
        match Handover.Ledger.fromJson? r with
        | some l => return .ok (some l)
        | none => return .error "handover read: status.handovers is present but does not parse (corrupt)"

def writeHandovers (crName ns : String) (l : Handover.Ledger) : IO (Except String Unit) := do
  -- a merge patch of the object moves its resourceVersion and does not leave
  -- exactly `l` behind: the CAS token (casLastWritten) no longer stands
  casLastWritten.set none
  let patch := (Lean.Json.mkObj [("status", Lean.Json.mkObj [("handovers", l.toJson)])]).compress
  match ← kubectl ["patch", "flarecluster", crName, "-n", ns,
      "--subresource=status", "--type=merge", "-p", patch] with
  | .error e => return .error e
  | .ok _ => return .ok ()

/-- The leader generation of the 100 ms window (design P1-1): the value in
    `status.handoverFence.gen` of the FlareCluster object, with its holder.
    Read together with the object's resourceVersion. -/
def readFenceGen (crName ns : String) : IO (Except String (Nat × String)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"fence generation read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"fence generation read: CR JSON did not parse: {e}"
    | .ok j =>
      let rv := ((j.getObjVal? "metadata" >>= (·.getObjValAs? String "resourceVersion"))).toOption.getD ""
      if rv.isEmpty then return .error "fence generation read: no resourceVersion"
      let gen := ((j.getObjVal? "status" >>= (·.getObjVal? "handoverFence") >>= (·.getObjValAs? Nat "gen"))).toOption.getD 0
      return .ok (gen, rv)

/-- One CAS of the generation: the patch tests the object's resourceVersion
    (what was read) and writes `gen`+holder; any other write to the object in
    between refuses it. `.ok true` = won, `.ok false` = lost (re-read). -/
def casFenceGen (crName ns rv : String) (gen : Nat) (holder : String) : IO (Except String Bool) := do
  casLastWritten.set none
  let ops := Lean.Json.arr #[
    Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)],
    Lean.Json.mkObj [("op", "add"), ("path", "/status/handoverFence"),
      ("value", Lean.Json.mkObj [("gen", Lean.Json.num gen), ("holder", Lean.Json.str holder)])]]
  let out ← WindowApiLog.timedOutput "patch flarecluster (fence)" { cmd := "timeout", args := #["-k", "1", "10", "kubectl", "patch", "flarecluster", crName, "-n", ns,
    "--subresource=status", "--type=json", "-p", ops.compress] }
  if out.exitCode == 0 then return .ok true
  else if out.exitCode == 124 then return .error "fence generation CAS timed out (outcome unknown; re-read)"
  else return .ok false

/-- One patch of the ledger with the given precondition: the `test` of the window's
    generation (an entry of generation g is written only while the ledger's generation
    is still g, in the same patch, so a newer leader's takeover refuses it; S-F4), the
    precondition (the token's resourceVersion, or the stored value as read), and the
    `add` of `new`. The response names the new resourceVersion. -/
def casPatchOnce (crName ns : String) (x : Handover.Entry) (new : Handover.Ledger)
    (pre : CasToken.Pre) (leftSec : Nat) : IO CasToken.Sent := do
  let ops : List Lean.Json :=
    (if x.gen > 0 then [Lean.Json.mkObj [("op", "test"), ("path", "/status/handoverFence/gen"), ("value", Lean.Json.num x.gen)]] else []) ++
    (match pre with
     | .token rv => [Lean.Json.mkObj [("op", "test"), ("path", "/metadata/resourceVersion"), ("value", Lean.Json.str rv)]]
     | .value (some o) => [Lean.Json.mkObj [("op", "test"), ("path", "/status/handovers"), ("value", o)]]
     | .value none => []) ++
    [Lean.Json.mkObj [("op", "add"), ("path", "/status/handovers"), ("value", new.toJson)]]
  let patch := (Lean.Json.arr ops.toArray).compress
  let args := ["patch", "flarecluster", crName, "-n", ns, "--subresource=status", "--type=json", "-p", patch,
    "-o", "jsonpath={.metadata.resourceVersion}"]
  let out ← WindowApiLog.timedOutput "patch flarecluster (ledger)" { cmd := "timeout", args := #["-k", "1", toString (max 1 leftSec), "kubectl"] ++ args.toArray }
  return CasToken.classify out.exitCode out.stdout out.stderr

/-- Compare-and-swap of `status.handovers` before a history-continuation send
    (design addendum 3 §1). With the token of this process's last confirmed CAS the
    patch tests the resourceVersion and no read is made; otherwise (no token, a
    precondition failure) the stored record is read, refused when it was written by a
    newer leader or is a phase ahead of `x` (HandoverDrive.casAllowed), and patched
    with a `test` of exactly what was read (CasToken.write: at most two readings). All
    calls are bounded by `boundSec` together; a timeout is "outcome unknown" (the
    caller reads the ledger back and resolves it). -/
def casHandovers (crName ns : String) (x : Handover.Entry) (new : Handover.Ledger) (epoch : Nat)
    (boundSec : Nat) : IO (Except String Unit) := do
  let id := s!"{ns}/{crName}"
  let t0 ← IO.monoMsNow
  let tok := (← casLastWritten.get).filter (·.id == id)
  let read : IO (Except String CasToken.Fresh) := do
    let rd := max 1 (boundSec / 2 - min (boundSec / 2) (((← IO.monoMsNow) - t0) / 1000))
    let got ← WindowApiLog.timedOutput "get flarecluster (ledger)" { cmd := "timeout", args := #["-k", "1", toString rd, "kubectl", "get", "flarecluster", crName, "-n", ns, "-o", "json"] }
    if got.exitCode != 0 then
      return .error s!"handover CAS: the record could not be read (exit {got.exitCode}); nothing was written"
    let some j := (Lean.Json.parse got.stdout).toOption
      | return .error "handover CAS: the record did not parse; nothing was written"
    let raw := (j.getObjVal? "status" >>= (·.getObjVal? "handovers")).toOption
    match raw with
    | none => return .ok { stored := {}, raw := none }
    | some r =>
      match Handover.Ledger.fromJson? r with
      | some stored => return .ok { stored := stored, raw := some r }
      | none => return .error "handover CAS: status.handovers is present but does not parse; nothing was written"
  let send : CasToken.Pre → IO CasToken.Sent := fun pre => do
    let spent := (← IO.monoMsNow) - t0
    if spent + 1000 > boundSec * 1000 then
      return .other "handover CAS: no time left after the read; nothing was written"
    casPatchOnce crName ns x new pre ((boundSec * 1000 - spent) / 1000)
  let (res, tok') ← CasToken.write id tok new (fun stored => (HandoverDrive.casAllowed stored x epoch).map fun _ => ()) read send
  casLastWritten.set tok'
  return res

/-- Read the ledger once, before a master-absent window opens, and keep it as the CAS
    token of the object when none stands (a write by merge patch, the fence generation
    or a refused CAS drops it): the window's first guarded status write then patches
    with a `test` of this resourceVersion instead of reading the object inside the
    window. Nothing about the write's safety changes: the token's ledger is what was
    read, `CasToken.write` decides the entry against it exactly as against a fresh
    reading, and a resourceVersion that moved in between is refused by the `test` and
    takes the fresh path (read, decide, patch) as before. A read that fails or does
    not parse leaves no token. Returns what was done (for the prewarm line). -/
def primeCasToken (crName ns : String) : IO String := do
  let id := s!"{ns}/{crName}"
  if ((← casLastWritten.get).filter (·.id == id)).isSome then return "token held"
  let got ← WindowApiLog.timedOutput "get flarecluster (ledger)" { cmd := "timeout", args := #["-k", "1", "2", "kubectl", "get", "flarecluster", crName, "-n", ns, "-o", "json"] }
  if got.exitCode != 0 then return s!"not read (exit {got.exitCode})"
  let some j := (Lean.Json.parse got.stdout).toOption | return "did not parse"
  let rv := ((j.getObjVal? "metadata" >>= (·.getObjValAs? String "resourceVersion"))).toOption.getD ""
  if rv.isEmpty then return "no resourceVersion"
  let stored ← match (j.getObjVal? "status" >>= (·.getObjVal? "handovers")).toOption with
    | none => pure (some ({} : Handover.Ledger))
    | some r => pure (Handover.Ledger.fromJson? r)
  match stored with
  | none => return "status.handovers does not parse"
  | some l =>
    -- a CAS that landed meanwhile set its own token: that one is newer
    if ((← casLastWritten.get).filter (·.id == id)).isSome then return "token held"
    casLastWritten.set (some { id := id, ledger := l, rv := rv })
    return s!"token primed (rv {rv})"

/-- How many stats connections the operator opened to each pod (every
    `queryPodStats` is one connection to flared, and flared counts it in
    `total_connections`). The cordon move subtracts them: it asks whether
    CLIENTS still connect, not whether the operator did. -/
initialize statsProbeCount : IO.Ref (List (String × Nat)) ← IO.mkRef []

def probesTo (pod : String) : IO Nat := do
  return ((← statsProbeCount.get).lookup pod).getD 0

/-- direct admin reads answered / fallen back to the exec (counters for the log) -/
initialize adminDirectCountRef : IO.Ref (Nat × Nat) ← IO.mkRef (0, 0)

/-- A flared command line answered directly by the pod's port 12121 (no API
    server round trip), or none. Only for an address read by a pod list taken
    less than `HandoverWindow.addrMaxAgeMs` ago, and only an END-terminated
    reply counts (`HandoverWindow.directAnswer`); every other outcome returns
    none and the caller uses the exec. `FLARE_OPERATOR_DIRECT_ADMIN=off` turns
    it off. -/
def directAdminRead (podName cmd : String) : IO (Option String) := do
  let enabled := HandoverWindow.directEnabled (← IO.getEnv "FLARE_OPERATOR_DIRECT_ADMIN")
  if !enabled then return none
  let now ← IO.monoMsNow
  match (← podAddrRef.get).find? (·.1 == podName) with
  | none => return none
  | some (_, ip, seen) =>
    if !HandoverWindow.useDirect enabled cmd ip seen now then return none
    match ← FlareOperator.Server.queryFlaredAdmin ip 12121 cmd 1500 600 with
    | .ok out =>
      adminDirectCountRef.modify fun (d, f) => (d + 1, f)
      return some out
    | .error why =>
      let (d, f) ← adminDirectCountRef.modifyGet fun (d, f) => ((d, f + 1), (d, f + 1))
      -- the first few and then every 50th: a cluster whose pods cannot be
      -- reached directly falls back every time, quietly
      if f ≤ 5 || f % 50 == 0 then
        IO.eprintln s!"[flare-operator] admin read of {podName} ({ip}) fell back to kubectl exec: {why} (direct {d}, fallbacks {f})"
      return none

/-- Query flared stats (or another flared command line that answers up to
    END): directly on the pod's port when its address is recent
    (`directAdminRead`), else via kubectl exec and bash /dev/tcp. -/
def queryPodStats (podName ns : String) (statsCmd : String) : IO (Except String String) := do
  statsProbeCount.modify fun l => (podName, (l.lookup podName).getD 0 + 1) :: l.filter (·.1 != podName)
  if let some out ← directAdminRead podName statsCmd then return .ok out
  -- Read until the END line and return at once; the connection would stay
  -- open (memcached protocol), so a plain `cat` always ran into its 3 s
  -- timeout and every stats probe cost ≥3 s of reconcile time. The overall
  -- deadline stays (timeout 3), so a hung or silent flared still bounds it.
  WindowApiLog.bounded "exec (admin fallback)" (.error "deadline") <| execInPod podName ns ["bash", "-c", s!"exec 3<>/dev/tcp/localhost/12121; printf '{statsCmd}\\r\\n' >&3; timeout 3 bash -c 'while IFS= read -r line; do printf \"%s\\n\" \"$line\"; case \"$line\" in END*) break;; esac; done' <&3; exec 3>&-"]

/-- `queryPodStats` with a deadline of its own: the whole `kubectl exec` (connect, send, read) ends within
    `timeoutMs` — the exec is gone — kill included — by the deadline (`kubectlBounded`), and the read inside the pod is bounded
    by the same time, so nothing is left running there. No answer in time is an `.error`. The read also ends at a one-line
    refusal (`ERROR`, `SERVER_ERROR ...`, `CLIENT_ERROR ...`), which has no `END`: waiting for `END` ran every prewarm refusal
    into the timeout and made it "no reply" (E2E 49498844509). -/
def queryPodStatsBounded (podName ns : String) (statsCmd : String) (timeoutMs : Nat) : IO (Except String String) := do
  statsProbeCount.modify fun l => (podName, (l.lookup podName).getD 0 + 1) :: l.filter (·.1 != podName)
  let inner := Kubectl.timeoutSecs (max timeoutMs 1)
  Kubectl.kubectlBounded timeoutMs ["exec", podName, "-n", ns, "--", "bash", "-c", s!"exec 3<>/dev/tcp/localhost/12121; printf '{statsCmd}\\r\\n' >&3; timeout {inner} bash -c 'while IFS= read -r line; do printf \"%s\\n\" \"$line\"; case \"$line\" in END*|ERROR*|SERVER_ERROR*|CLIENT_ERROR*) break;; esac; done' <&3; exec 3>&-"]

/-- What a bounded stats probe (`timeout 3` inside the exec) says about a
    pod's data: `(hasData, knownEmpty)`. A pod lands in `knownEmpty` ONLY when
    the reply was complete (ended with END) and carried a well-formed
    `curr_items 0`. A pod that could not be read — no IP yet, exec or stats
    failure, truncated or malformed reply, or listed in `blocked` (test seam)
    — is in NEITHER list: Unknown is never emptiness (CI 37296281060). The
    caller binds `knownEmpty` to the pod incarnation it listed. -/
def dataPresencePodKeys (pods : List PodInfo) (ns : String) (alsoProbe : List String := [])
    (blocked : List String := []) : IO (List String × List String) := do
  let mut keys : List String := []
  let mut empty : List String := []
  for pod in pods do
    -- `alsoProbe`: node keys read even while NotReady. A returning ex-master
    -- stays NotReady in Prepare (sync-gated readiness) although its PVC
    -- holds the partition's newest copy; without reading it the refill took
    -- it for empty (failover-lag hold, 2026-10-03).
    if (pod.ready || pod.terminating || alsoProbe.contains pod.toNodeKey) && !blocked.contains pod.name then
      match ← queryPodStats pod.name ns "stats" with
      | .ok out =>
        let lines := out.splitOn "\n" |>.map (fun l => l.trim.replace "\r" "")
        let complete := lines.any (· == "END")
        let items : Option Nat := lines.findSome? fun line =>
          match (line.splitOn " ").filter (· != "") with
          | ["STAT", "curr_items", v] => v.toNat?
          | _ => none
        match items with
        | some n =>
          if n > 0 then keys := keys ++ [pod.toNodeKey]
          else if complete then empty := empty ++ [pod.toNodeKey]
        | none => pure ()
      | .error _ => pure ()
  return (keys, empty)

/-- LEVEL-TRIGGERED replication reconciliation: for every flared pod whose
    MOUNTED extra.conf already carries `needle` but whose RUNTIME state
    (per the `cluster_replication` / `cluster_replication_mode` stats) does
    not match the desired (enabled, mode), send a targeted SIGHUP.

    This is the durable replacement for relying solely on the one-shot
    write+SIGHUP+pendingConf chain: that re-signal lives in operator memory,
    and losing it (restart, give-up, leader change) used to leave flared
    running the OLD replication config forever — observed live as a
    migration's Duplicating phase sitting at 0 keys for 107 minutes because
    flared had reloaded `cluster_replication: false -> false` moments before
    the ConfigMap mount caught up, and no second SIGHUP ever came.

    Returns the number of pods nudged. Safe to call every tick: a pod in
    the desired state is never signalled, and a pod whose mount has not
    propagated yet is skipped (SIGHUPing it would just re-apply old values;
    the next tick retries). -/
def resignalReplicationDrift (crName ns needle : String)
    (wantEnabled : Bool) (wantMode : String) : IO Nat := do
  let pods ← listFlaredPods crName ns
  let mut nudged := 0
  for pod in pods do
    -- mounted file first: only pods that CAN apply the desired config
    let mounted : Bool ← do
      match ← execInPod pod.name ns ["sh", "-c", "cat /etc/flared/extra.conf 2>/dev/null || true"] with
      | .ok content => pure (decide ((content.splitOn needle).length > 1))
      | .error _ => pure false
    if mounted then
      match ← queryPodStats pod.name ns "stats" with
      | .error _ => pure ()  -- unreadable pod: not ours to fix this tick
      | .ok out =>
        let lines := out.splitOn "\n" |>.map (fun l => l.trim.replace "\r" "")
        let stat (k : String) : Option String :=
          lines.findSome? fun l =>
            if l.startsWith s!"STAT {k} " then some (l.drop (s!"STAT {k} ".length)) else none
        -- flared without the stat (pre-rc32) is unobservable: skip rather
        -- than SIGHUP-spamming it every pass on a permanent "mismatch".
        let observable := (stat "cluster_replication").isSome
        let appliedOn := (stat "cluster_replication").getD "off" == "on"
        let appliedMode := (stat "cluster_replication_mode").getD ""
        let ok := if wantEnabled then appliedOn && appliedMode == wantMode else !appliedOn
        if observable && !ok then
          IO.eprintln s!"[flare-operator] replication drift on {pod.name} (applied on={appliedOn} mode={appliedMode}, want enabled={wantEnabled} mode={wantMode}) -> SIGHUP"
          match ← execInPod pod.name ns ["kill", "-HUP", "1"] with
          | .error e => IO.eprintln s!"[flare-operator] warning: drift SIGHUP to {pod.name} failed: {e}"
          | .ok _ => nudged := nudged + 1
  return nudged

-- ===========================================================================
-- Convenience: extract live node keys from PodInfo list
-- ===========================================================================

/-- Extract node keys from all existing pods (not just ready ones).
    A pod that exists but isn't ready is probably restarting, not dead.
    Dead detection should only trigger for pods that are completely gone. -/
def liveNodeKeys (pods : List PodInfo) : List String :=
  pods.map PodInfo.toNodeKey

/-- K8s node name → zone, from the well-known topology label. Nodes without
    the label are omitted; on unlabeled clusters (kind) this is []. -/
def listNodeZones : IO (List (String × String)) := do
  let result ← retryConservative "list node zones" do
    kubectl ["get", "nodes",
             "-o", "jsonpath={range .items[*]}{.metadata.name} {.metadata.labels.topology\\.kubernetes\\.io/zone}{\"\\n\"}{end}"]
  match result with
  | .error e =>
    -- Loud on purpose: a silently-empty zone list once hid a missing
    -- nodes RBAC rule and quietly disabled zone-aware placement. Real
    -- label-less clusters return .ok with empty output and stay silent.
    IO.eprintln s!"[flare-operator] WARNING: could not list node zones ({e}) — zone-aware placement disabled this cycle"
    return []
  | .ok output =>
    return output.splitOn "\n" |>.filterMap fun line =>
      match line.trim.splitOn " " with
      | [node, zone] => if zone.isEmpty then none else some (node, zone)
      | _ => none

/-- nodeKey → zone for every pod scheduled on a zone-labeled node. -/
def podZones (pods : List PodInfo) (nodeZones : List (String × String))
    : List (String × String) :=
  pods.filterMap fun p =>
    if p.nodeName.isEmpty then none
    else (nodeZones.lookup p.nodeName).map fun z => (p.toNodeKey, z)

/-- nodeKey → Kubernetes node name for every pod already scheduled
    (StateMachine/Placement: node-aware placement). A pod without a node
    (Pending) has no entry. -/
def podNodes (pods : List PodInfo) : List (String × String) :=
  pods.filterMap fun p => if p.nodeName.isEmpty then none else some (p.toNodeKey, p.nodeName)

-- ===========================================================================
-- Cordon move (StateMachine/NodeMove.lean)
-- ===========================================================================

/-- Names of the Nodes with spec.unschedulable=true (cordoned). An error is
    NOT an empty list: nothing is decided from an unreadable node list. -/
def listCordonedNodes : IO (Except String (List String)) := do
  match ← kubectl ["get", "nodes", "-o",
      "jsonpath={range .items[?(@.spec.unschedulable==true)]}{.metadata.name}{\"\\n\"}{end}"] with
  | .error e => return .error s!"list cordoned nodes: {e}"
  | .ok out => return .ok ((out.splitOn "\n").map (·.trim) |>.filter (· != ""))

/-- The claims of a pod with their volumes and StorageClasses, as read now
    (`NodeMove.assess` decides what they allow). A pod whose claims cannot be
    listed is an `.error`; a claim, volume or class that cannot be read is an
    `.error` inside its `VolRead` (never taken for "no claim"). -/
def readPodVolumes (pod ns : String) : IO (Except String (List NodeMove.VolRead)) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o",
      "jsonpath={range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{\"\\n\"}{end}"] with
  | .error e => return .error s!"its volumes could not be read ({e})"
  | .ok out =>
    let claims := (out.splitOn "\n").map (·.trim) |>.filter (· != "")
    let mut vs : List NodeMove.VolRead := []
    for c in claims do
      match ← kubectl ["get", "pvc", c, "-n", ns, "-o", "json"] with
      | .error e =>
        vs := vs ++ [{ claim := c, pv := .error s!"claim unreadable: {e}", sc := .error "claim unreadable" }]
      | .ok cj =>
        match Lean.Json.parse cj with
        | .error _ => vs := vs ++ [{ claim := c, pv := .error "claim did not parse", sc := .error "claim did not parse" }]
        | .ok cv =>
          let cview := NodeMove.ClaimView.ofJson cv
          let scName := (match (cv.getObjVal? "spec" >>= (·.getObjVal? "storageClassName")) with
            | .ok (Lean.Json.str x) => x | _ => "")
          let pv : Except String NodeMove.PvInfo ←
            if cview.volumeName.isEmpty then pure (.error "the claim is not bound to a volume")
            else match ← kubectl ["get", "pv", cview.volumeName, "-o", "json"] with
              | .error e => pure (.error s!"volume {cview.volumeName}: {e}")
              | .ok j => match Lean.Json.parse j with
                | .error _ => pure (.error s!"volume {cview.volumeName} did not parse")
                | .ok v => pure (.ok (NodeMove.PvInfo.ofJson v))
          let sc : Except String NodeMove.ScInfo ←
            if scName.isEmpty then pure (.error "no storageClassName")
            else match ← kubectl ["get", "storageclass", scName, "-o", "json"] with
              | .error e => pure (.error e)
              | .ok out => match Lean.Json.parse out with
                | .error _ => pure (.error "the StorageClass did not parse")
                | .ok j =>
                  let i := NodeMove.ScInfo.ofJson j
                  pure (if i.provisioner.isEmpty then .error "no provisioner" else .ok i)
          vs := vs ++ [{ claim := c, uid := cview.uid, scName, volumeName := cview.volumeName, pv, sc }]
    return .ok vs

/-- The nodes of the cluster, as the plan needs them (an error is not an empty list). -/
def readNodeFacts : IO (Except String (List NodeMove.NodeFact)) := do
  match ← kubectl ["get", "nodes", "-o", "json"] with
  | .error e => return .error s!"nodes unreadable: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error _ => return .error "the node list did not parse"
    | .ok j => return .ok ((match j.getObjVal? "items" with | .ok (Lean.Json.arr a) => a.toList | _ => []).map NodeMove.NodeFact.ofJson)

/-- Percent-encode everything but the RFC 3986 unreserved characters. -/
def urlEncode (s : String) : String :=
  String.join (s.toList.map fun c =>
    if c.isAlphanum && c.toNat < 128 || c == '-' || c == '_' || c == '.' || c == '~' then c.toString
    else String.join ((c.toString.toUTF8.toList).map fun b =>
      let h := Nat.toDigits 16 b.toNat
      "%" ++ (String.mk (if h.length < 2 then '0' :: h else h)).toUpper))

/-- Pods per page of `readPlacedPods`: a page of other workloads' pods (some
    tens of KB each) is what the operator holds at once. -/
def placedPodPageSize : Nat := 50

/-- The phase filter: pods that hold something (not Succeeded or Failed:
    `nodeReject` and the anti-affinity check skip those anyway). -/
def livePodSelector : String := "status.phase!=Succeeded,status.phase!=Failed"

/-- The request path of one page of the pods matching `selector`. -/
def podPagePath (selector cont : String) : String :=
  s!"/api/v1/pods?limit={placedPodPageSize}&fieldSelector=" ++ urlEncode selector ++
    (if cont.isEmpty then "" else "&continue=" ++ urlEncode cont)

/-- The request path of one page of the cluster's live pods. -/
def placedPodsPath (cont : String) : String := podPagePath livePodSelector cont

/-- The request path of one page of the live pods on one node. -/
def nodePodsPath (node cont : String) : String :=
  podPagePath s!"spec.nodeName={node},{livePodSelector}" cont

/-- The pods of one request path (a page at a time, apiserver `limit` /
    `continue`): the operator's memory does not grow with the number or size
    of other workloads' pods, only with the page. Their scheduling
    constraints are NOT read here (see `readPodFact` / `readFlaredPodFacts`
    for the pods whose constraints are needed). A page that fails or is
    malformed (not a PodList v1, no items array, no metadata object, a
    continue that is not a string, a pod missing a required field or with a
    mistyped one), or a listing that does not end, is an error, never a
    partial list. -/
def readPodPages (path : String → String) : IO (Except String (List NodeMove.PodFact)) := do
  let mut acc : Array NodeMove.PodFact := #[]
  let mut cont := ""
  for idx in List.range 100000 do
    match ← kubectl ["get", "--raw", path cont] with
    | .error e => return .error s!"pods unreadable: {e}"
    | .ok out =>
      match Lean.Json.parse out with
      | .error _ => return .error "the pod list did not parse"
      | .ok j =>
        match NodeMove.PodFact.pageOfJson j with
        | .error e => return .error s!"the pod list's page {idx} is malformed: {e}"
        | .ok (ps, next) =>
          acc := acc ++ ps.toArray
          if next.isEmpty then return .ok acc.toList
          cont := next
  return .error "the pod list did not end"

/-- The live pods placed on any node of the cluster, finished ones left out.
    Reads the whole cluster: the plan does not use it (`readPodsOnNodes`);
    kept for the memory probe. -/
def readPlacedPods : IO (Except String (List NodeMove.PodFact)) :=
  readPodPages placedPodsPath

/-- The live pods on each of `nodes`, one listing per node
    (`spec.nodeName` field selector), read at most once per node for as long
    as `cache` lives (one pass). A node whose listing fails or is malformed is
    an error for the whole read: the plan is not made from the pods of the
    nodes that did read. -/
def readPodsOnNodes (cache : IO.Ref (List (String × List NodeMove.PodFact))) (nodes : List String) :
    IO (Except String (List NodeMove.PodFact)) := do
  let mut out : List NodeMove.PodFact := []
  for n in nodes.eraseDups do
    match (← cache.get).lookup n with
    | some ps => out := out ++ ps
    | none =>
      match ← readPodPages (nodePodsPath n) with
      | .error e => return .error s!"node {n}: {e}"
      | .ok ps =>
        cache.modify ((n, ps) :: ·)
        out := out ++ ps
  return .ok out

/-- The request path of this cluster's own pods: read through the API (`--raw`),
    so the answer is a `PodList` like every other page (`kubectl get -o json`
    wraps a listing in a client-side `List`, which `pageOfJson` refuses).
    No `limit`: bounded by the cluster's own size. -/
def flaredPodsPath (crName ns : String) : String :=
  s!"/api/v1/namespaces/{urlEncode ns}/pods?labelSelector=" ++ urlEncode s!"app=flare,cluster={crName}"

/-- The full facts (constraints included) of this cluster's own pods,
    finished ones too. Bounded by the cluster's own size. A malformed answer,
    or one that says more pages follow (none were asked for), is an error. -/
def readFlaredPodFacts (crName ns : String) : IO (Except String (List NodeMove.PodFact)) := do
  match ← kubectl ["get", "--raw", flaredPodsPath crName ns] with
  | .error e => return .error s!"flared pods unreadable: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error _ => return .error "the flared pod list did not parse"
    | .ok j =>
      match NodeMove.PodFact.pageOfJson j with
      | .error e => return .error s!"the flared pod list is malformed: {e}"
      | .ok (ps, next) =>
        if next.isEmpty then return .ok ps
        else return .error "the flared pod list says more pages follow, but none were asked for"

/-- One pod with its scheduling constraints. -/
def readPodFact (pod ns : String) : IO (Except String NodeMove.PodFact) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"pod {pod} unreadable: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error _ => return .error s!"pod {pod} did not parse"
    | .ok j =>
      match NodeMove.PodFact.ofJsonChecked j with
      | .error e => return .error s!"pod {pod} is malformed: {e}"
      | .ok f => return .ok f

/-- A claim read NOW: outer none = unreadable, inner none = not found. -/
def readClaimView (claim ns : String) : IO (Option (Option NodeMove.ClaimView)) := do
  match ← kubectl ["get", "pvc", claim, "-n", ns, "--ignore-not-found", "-o", "json"] with
  | .error _ => return none
  | .ok out =>
    if out.trim.isEmpty then return some none
    match Lean.Json.parse out with
    | .ok j => return some (some (NodeMove.ClaimView.ofJson j))
    | .error _ => return none

/-- The newest ProvisioningFailed message of a claim ("" = none or unreadable). -/
def readProvisionFailed (claim ns : String) : IO String := do
  match ← kubectl ["get", "events", "-n", ns, "--field-selector",
      s!"involvedObject.kind=PersistentVolumeClaim,involvedObject.name={claim},reason=ProvisioningFailed",
      "-o", "jsonpath={range .items[*]}{.message}{\"\\n\"}{end}"] with
  | .error _ => return ""
  | .ok out => return ((out.splitOn "\n").filter (!·.trim.isEmpty)).getLast?.getD "" |>.trim |>.take 300

/-- A PersistentVolume read NOW (same convention). -/
def readPvView (pv : String) : IO (Option (Option NodeMove.PvView)) := do
  match ← kubectl ["get", "pv", pv, "--ignore-not-found", "-o", "json"] with
  | .error _ => return none
  | .ok out =>
    if out.trim.isEmpty then return some none
    match Lean.Json.parse out with
    | .ok j => return some (some (NodeMove.PvView.ofJson j))
    | .error _ => return none

/-- Set a PersistentVolume's reclaimPolicy. The patch carries the
    resourceVersion that was read: a volume changed in between is refused. -/
def patchPvReclaim (pv rv policy : String) : IO (Except String Unit) := do
  let body := (Lean.Json.mkObj [("metadata", Lean.Json.mkObj [("resourceVersion", Lean.Json.str rv)]),
    ("spec", Lean.Json.mkObj [("persistentVolumeReclaimPolicy", Lean.Json.str policy)])]).compress
  match ← kubectl ["patch", "pv", pv, "--type=merge", "-p", body] with
  | .ok _ => return .ok ()
  | .error e => return .error s!"patch of volume {pv} to {policy} refused: {e}"

/-- Delete a claim ONLY IF its uid is `claimUid` (apiserver precondition) AND
    its volume, read again right now, is the recorded one with reclaimPolicy
    Retain. The reviewer's rule: a claim whose volume could still be Delete
    is never deleted. -/
def deleteClaimIfRetained (claim ns claimUid pv pvUid : String) : IO (Except String Unit) := do
  match ← readPvView pv with
  | none => return .error s!"volume {pv} could not be read; the claim {claim} is not deleted"
  | some none => return .error s!"volume {pv} is gone; the claim {claim} is not deleted"
  | some (some v) =>
    if v.uid != pvUid then return .error s!"volume {pv} is not the recorded one (uid {v.uid}); the claim is not deleted"
    else if v.reclaim != "Retain" then
      return .error s!"volume {pv} has reclaimPolicy {v.reclaim}, not Retain; the claim {claim} is not deleted"
    else deleteWithUidPrecondition "persistentvolumeclaims" claim ns claimUid

/-- Wall clock in ms (the move's persisted times must survive a restart). -/
def wallMs : IO Nat := do
  let out ← IO.Process.output { cmd := "date", args := #["+%s%3N"] }
  return (out.stdout.trim.toNat?).getD 0

/-- `status.nodeMoves` as stored: the parsed ledger and the raw JSON (none =
    absent). The raw value is the CAS precondition of the next write. -/
def readNodeMoves (crName ns : String) : IO (Except String (NodeMove.Ledger × Option Lean.Json)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error s!"node moves read failed: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"node moves read: CR JSON did not parse: {e}"
    | .ok j =>
      match j.getObjVal? "status" >>= (·.getObjVal? "nodeMoves") with
      | .error _ => return .ok ({}, none)
      | .ok r =>
        match NodeMove.Ledger.fromJson? r with
        | some l => return .ok (l, some r)
        | none => return .error "node moves read: status.nodeMoves is present but does not parse (corrupt); refusing to start from an empty record"

/-- Compare-and-swap of `status.nodeMoves`: a JSON patch whose `test` holds
    the value this writer read (the stored value must still be exactly it) and
    whose `add` writes the new one. The operator's phase writes and the node
    guard's `admitted` write all go through here, so of two writers that read
    the same record at most one commits. A resourceVersion test would fail on
    every unrelated status write (handovers, repairs): this one only on a
    change of the nodeMoves record itself. -/
def casNodeMoves (crName ns : String) (old : Option Lean.Json) (new : NodeMove.Ledger)
    (timeoutSec : Nat := 30) : IO (Except String Unit) := do
  let ops : List Lean.Json :=
    (match old with
     | some o => [Lean.Json.mkObj [("op", "test"), ("path", "/status/nodeMoves"), ("value", o)]]
     | none => []) ++
    [Lean.Json.mkObj [("op", "add"), ("path", "/status/nodeMoves"), ("value", new.toJson)]]
  let patch := (Lean.Json.arr ops.toArray).compress
  let args := ["patch", "flarecluster", crName, "-n", ns, "--subresource=status", "--type=json", "-p", patch]
  -- bounded: a hung call must not outlast the caller's lease margin
  let out ← WindowApiLog.timedOutput "patch flarecluster (status)" { cmd := "timeout", args := #["-k", "1", toString timeoutSec, "kubectl"] ++ args.toArray }
  if out.exitCode == 0 then return .ok ()
  else if out.exitCode == 124 then return .error s!"node moves CAS timed out after {timeoutSec}s (outcome unknown; re-read)"
  else return .error s!"node moves CAS refused: {out.stderr.trim}"

/-- The kubelet-confirmed stops of flared pods the node guard recorded
    (design addendum 5 §1): `status.handoverStops` = [{key, uid, at}], the
    newest last. A field of its own: the handover loop rewrites
    `status.handovers` from its own copy and would drop a field the webhook
    wrote there. `none` = absent. -/
def readHandoverStops (crName ns : String) : IO (Except String (Option Lean.Json × List (String × String))) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "json"] with
  | .error e => return .error e
  | .ok out =>
    match Lean.Json.parse out with
    | .error e => return .error s!"the FlareCluster did not parse: {e}"
    | .ok j =>
      match (j.getObjVal? "status" >>= (·.getObjVal? "handoverStops")).toOption with
      | none => return .ok (none, [])
      | some raw@(Lean.Json.arr a) =>
        return .ok (some raw, a.toList.filterMap fun x =>
          match (x.getObjValAs? String "key").toOption, (x.getObjValAs? String "uid").toOption with
          | some k, some u => some (k, u)
          | _, _ => none)
      | some _ => return .error "status.handoverStops is not a list"

/-- Append one kubelet-confirmed stop (CAS on the list read: a concurrent
    append makes this one fail and the caller holds the delete, so the
    kubelet retries). The newest 16 are kept. Bounded by `timeoutSec`. -/
def addHandoverStop (crName ns key uid at_ : String) (timeoutSec : Nat := 4) : IO (Except String Unit) := do
  match ← readHandoverStops crName ns with
  | .error e => return .error e
  | .ok (raw, cur) =>
    if cur.contains (key, uid) then return .ok ()
    let olds : List Lean.Json := match raw with
      | some (Lean.Json.arr a) => a.toList
      | _ => []
    let entry := Lean.Json.mkObj [("key", Lean.Json.str key), ("uid", Lean.Json.str uid), ("at", Lean.Json.str at_)]
    let new := (olds ++ [entry]).drop ((olds.length + 1) - 16)
    let ops : List Lean.Json :=
      (match raw with
       | some o => [Lean.Json.mkObj [("op", "test"), ("path", "/status/handoverStops"), ("value", o)]]
       | none => []) ++
      [Lean.Json.mkObj [("op", "add"), ("path", "/status/handoverStops"), ("value", Lean.Json.arr new.toArray)]]
    let args := ["patch", "flarecluster", crName, "-n", ns, "--subresource=status", "--type=json", "-p", (Lean.Json.arr ops.toArray).compress]
    let out ← WindowApiLog.timedOutput "patch flarecluster (status)" { cmd := "timeout", args := #["-k", "1", toString timeoutSec, "kubectl"] ++ args.toArray }
    if out.exitCode == 0 then return .ok ()
    else if out.exitCode == 124 then return .error s!"the stop record timed out after {timeoutSec}s (outcome unknown)"
    else return .error s!"the stop record was refused: {out.stderr.trim}"

/-- The stop marker of the pod's container (`/tmp/flare-serving-off`: the
    preStop writes the pod's UID there before it announces the stop). The
    file lives in the container's own filesystem: only that container can have
    written it, and a restarted container starts without it. -/
def readStopMarker (pod ns : String) : IO (Except String String) := do
  match ← execInPod pod ns ["cat", "/tmp/flare-serving-off"] with
  | .ok out => return .ok out.trim
  | .error e => return .error e

/-- The pod's stop marker as a state (absent / present / unreadable): read
    before a serving label is added, since the operator's own record of a stop
    does not survive its restart. -/
def readStopMarkerState (pod ns : String) : IO ServingGate.StopMarker := do
  match ← execInPod pod ns ["bash", "-c",
      "if [ -e /tmp/flare-serving-off ]; then printf 'present:'; cat /tmp/flare-serving-off; else printf absent; fi"] with
  | .ok out => return ServingGate.parseStopMarker out
  | .error _ => return .unreadable

/-- One read of the facts an add is decided on (uid, resourceVersion,
    deletion, label, stop annotation, restart count of the flared container). -/
def readPodForServing (pod ns : String) : IO (Option ServingGate.PodRead) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o",
      "jsonpath={.metadata.uid}|{.metadata.resourceVersion}|{.metadata.deletionTimestamp}|{.metadata.labels.flare\\.gree\\.net/serving}|{.metadata.annotations.flare\\.gree\\.net/serving-stopped}|{.status.containerStatuses[?(@.name==\"flared\")].restartCount}"] with
  | .error _ => return none
  | .ok out => return ServingGate.parsePodRead out

inductive AddResult where
  | added (clearedStale : Bool)
  /-- the decision read refused (logged with its reason) -/
  | refused (why : String)
  /-- the decision allowed, the one patch did not apply (the pod changed
      since the read, e.g. a stop announcement or a deletion; or an API error) -/
  | patchFailed (err : String)

/-- TEST SEAM (FLARE_TEST_SERVING_ADD_DELAY_FILE, unset in production): a file
    holding `<pod> <ms>` makes the NEXT allowed add of that pod wait `ms`
    between its decision read and its patch (the file is consumed), so a test
    can start a stop inside that window. -/
private def servingAddSeamDelayMs (pod : String) : IO Nat := do
  match ← IO.getEnv "FLARE_TEST_SERVING_ADD_DELAY_FILE" with
  | none => return 0
  | some f =>
    try
      let txt ← IO.FS.readFile f
      match (txt.trim.splitOn " ").filter (· != "") with
      | [p, ms] =>
        if p == pod then
          IO.FS.removeFile f
          return ms.toNat?.getD 0
        else return 0
      | _ => return 0
    catch _ => return 0

/-- Put the serving label on the pod `pod` (incarnation `uid`). ONE read
    decides (same UID, not terminating, no current serving-stopped annotation,
    and with `checkMarker` the pod's own stop marker absent), ONE JSON patch
    adds, and that patch tests the resourceVersion of the read: a stop that
    starts after the read (the stop annotation, a deletion) changes the
    version, the patch fails, nothing is added (fail closed). A stale stop
    annotation (an earlier incarnation's) is removed by the same patch. -/
def addServingLabel (pod ns uid : String) (checkMarker : Bool := true) : IO AddResult := do
  let r ← readPodForServing pod ns
  let marker ← if checkMarker then readStopMarkerState pod ns else pure ServingGate.StopMarker.absent
  match ServingGate.addVerdict uid r marker checkMarker with
  | .refuse why =>
    IO.eprintln s!"[flare-operator] serving label ADD refused for {pod}: {why}"
    return .refused why
  | .allow clearStale =>
    let rv := (r.map (·.resourceVersion)).getD ""
    IO.eprintln s!"[flare-operator] serving label ADD decided for {pod}: allowed on resourceVersion {rv} (same uid, not terminating, no current stop annotation{if checkMarker then ", no stop marker" else ""}{if clearStale then "; a stale stop annotation is removed by the same patch" else ""})"
    let delay ← servingAddSeamDelayMs pod
    if delay > 0 then
      IO.eprintln s!"[flare-operator] TEST SEAM: the add patch of {pod} waits {delay} ms after its decision"
      IO.sleep delay.toUInt32
    match ← kubectl ["patch", "pod", pod, "-n", ns, "--type=json", "-p",
        (ServingGate.addPatchOps rv uid clearStale).compress] with
    | .ok _ => return .added clearStale
    | .error e =>
      if ServingGate.patchRefusedByTest e then
        IO.eprintln s!"[flare-operator] serving label ADD patch for {pod} was refused by the API (the pod changed after the decision read at resourceVersion {rv}; the JSON patch test failed): nothing added; {e.trim.take 200}"
      else
        IO.eprintln s!"[flare-operator] serving label ADD patch for {pod} FAILED with an unexpected API error (not a failed test of the decision read at resourceVersion {rv}): nothing added; {e.trim.take 200}"
      return .patchFailed e

/-- The serving label off a pod, only if it is still the pod with `uid`
    (idempotent: a pod without the label is already off). Adding goes through
    `addServingLabel` (its read, its resourceVersion-tested patch). -/
def setServingLabel (pod ns uid : String) (on : Bool) : IO (Except String Unit) := do
  if on then
    match ← addServingLabel pod ns uid (checkMarker := false) with
    | .added _ => return .ok ()
    | .refused why => return .error why
    | .patchFailed e => return .error e
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o",
      "jsonpath={.metadata.uid}|{.metadata.labels.flare\\.gree\\.net/serving}"] with
  | .error e => return .error e
  | .ok out =>
    match ServingGate.labelOffReadback uid out with
    | .error e => return .error s!"{pod}: {e}"
    | .ok true => return .ok ()
    | .ok false => pure ()
  let key := "/metadata/labels/flare.gree.net~1serving"
  let ops : List Lean.Json :=
    [Lean.Json.mkObj [("op", "test"), ("path", "/metadata/uid"), ("value", Lean.Json.str uid)],
     Lean.Json.mkObj [("op", "remove"), ("path", key)]]
  match ← kubectl ["patch", "pod", pod, "-n", ns, "--type=json", "-p", (Lean.Json.arr ops.toArray).compress] with
  | .ok _ => return .ok ()
  | .error e => return .error e

/-- A flared announced it is stopping: ONE merge patch takes the serving label
    off AND sets the serving-stopped annotation (`<uid>:<restart count>`), bound
    to the pod's UID. Both are one change of the API object (one new
    resourceVersion), so an add decided before it cannot apply after it. -/
def markServingStopped (pod ns uid : String) : IO (Except String Unit) := do
  match ← readPodForServing pod ns with
  | none => return .error s!"{pod}: its identity could not be read"
  | some r =>
    if r.uid != uid then return .error s!"{pod}: another pod now (uid {r.uid}, not {uid})"
    match ← kubectl ["patch", "pod", pod, "-n", ns, "--type=merge", "-p",
        (ServingGate.stopPatch uid r.restarts).compress] with
    | .ok _ => return .ok ()
    | .error e => return .error e

/-- Read back: the pod `pod` with `uid` carries no serving label. An error is
    "not confirmed" (unreadable, or another pod under the name). -/
def servingLabelConfirmedOff (pod ns uid : String) : IO (Except String Bool) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o",
      "jsonpath={.metadata.uid}|{.metadata.labels.flare\\.gree\\.net/serving}"] with
  | .error e => return .error e
  | .ok out => return (ServingGate.labelOffReadback uid out).mapError (s!"{pod}: " ++ ·)

/-- Take the serving label off the pod `pod`, whatever its incarnation (one
    idempotent merge patch: a null label is removed, a missing one is a
    no-op). For a flared process that is registering: whatever pod holds the
    name now is about to answer nothing until it is Active again, and the
    label is put back only by the operator's own check. -/
def clearServingLabel (pod ns : String) : IO (Except String Unit) := do
  match ← kubectl ["patch", "pod", pod, "-n", ns, "--type=merge", "-p",
      "{\"metadata\":{\"labels\":{\"flare.gree.net/serving\":null}}}"] with
  | .ok _ => return .ok ()
  | .error e => return .error e

/-- What the API says about the pod a stop announcement names: its UID, its
    addresses and whether it is being deleted. A pod that does not exist is
    `found := false`; any other failure is an error (the caller refuses). -/
def podStopFacts (pod ns : String) : IO (Except String ServingGate.StopFacts) := do
  match ← kubectl ["get", "pod", pod, "-n", ns, "-o",
      "jsonpath={.metadata.uid}|{.metadata.deletionTimestamp}|{range .status.podIPs[*]}{.ip},{end}"] with
  | .error e =>
    if (e.splitOn "NotFound").length > 1 then return .ok {} else return .error e
  | .ok out =>
    match out.trim.splitOn "|" with
    | [u, d, ips] =>
      return .ok { found := !u.isEmpty, uid := u, deleting := !d.trim.isEmpty,
                   podIps := (ips.splitOn ",").filter (· != "") }
    | _ => return .error s!"{pod}: its identity could not be read"

/-- Delete a pod (uid precondition) after taking it out of the clients'
    Service: the serving label goes first, so no client is sent to a pod that
    is about to stop answering. With `strict` a label that could not be taken
    off stops the delete (the next pass retries); otherwise (a pod that does
    not answer anyway) the delete goes on. -/
def deletePodServingOff (pod ns uid : String) (strict : Bool := true) : IO (Except String Unit) := do
  match ← setServingLabel pod ns uid false with
  | .ok _ => pure ()
  | .error e =>
    if strict then return .error s!"the serving label of {pod} was not taken off ({e}); not deleted"
  deletePodWithUidPrecondition pod ns uid

/-- Names of the pods the EndpointSlices of Service `svc` list (ready or
    not: any listing means the Service can still send to them). -/
def serviceEndpointPods (svc ns : String) : IO (Except String (List String)) := do
  match ← kubectl ["get", "endpointslices", "-n", ns, "-l", s!"kubernetes.io/service-name={svc}",
      "-o", "jsonpath={range .items[*].endpoints[*]}{.targetRef.name}{\"\\n\"}{end}"] with
  | .error e => return .error s!"endpointslices of {svc}: {e}"
  | .ok out => return .ok ((out.splitOn "\n").map (·.trim) |>.filter (· != ""))

/-- A Kubernetes Event on the FlareCluster (operator actions the user must
    see: a cordon move blocked below minCopies, held, released). -/
def emitEvent (crName ns reason message : String) (warning : Bool := false) (boundMs : Option Nat := none)
    (kubectlCmd : String := "kubectl") : IO Unit := do
  let ms ← wallMs
  let name := s!"{crName}.{reason.toLower}.{ms}"
  let ev := Lean.Json.mkObj [
    ("apiVersion", "v1"), ("kind", "Event"),
    ("metadata", Lean.Json.mkObj [("name", Lean.Json.str name), ("namespace", Lean.Json.str ns)]),
    ("involvedObject", Lean.Json.mkObj [("apiVersion", "flare.gree.net/v1alpha1"), ("kind", "FlareCluster"),
      ("name", Lean.Json.str crName), ("namespace", Lean.Json.str ns)]),
    ("reason", Lean.Json.str reason), ("message", Lean.Json.str message),
    ("type", Lean.Json.str (if warning then "Warning" else "Normal")),
    ("source", Lean.Json.mkObj [("component", "flare-operator")])]
  -- create, not apply: the name is new every time, and apply first GETs the
  -- object, which the role does not grant on events (41165977319 C3: every
  -- cordon Event was refused, Forbidden "cannot get resource events")
  -- `boundMs`: a best-effort Event whose caller must not wait on an API that stopped answering
  let r ← match boundMs with
    | none => kubectlApplyManifest ev.compress "create"
    | some b => kubectlApplyManifestBounded b ev.compress "create" kubectlCmd
  match r with
  | .ok _ => pure ()
  | .error e =>
    match boundMs with
    | none => IO.eprintln s!"[flare-operator] warning: Event {reason} not recorded: {e}"
    | some b => IO.eprintln s!"[flare-operator] warning: Event {reason} not recorded (timed out after {b} ms or failed): {e}"

/-- The FlareCluster's status.conditions as read (none = unreadable). -/
def readStatusConditions (crName ns : String) : IO (Option (Array Lean.Json)) := do
  match ← kubectl ["get", "flarecluster", crName, "-n", ns, "-o", "jsonpath={.status.conditions}"] with
  | .error _ => return none
  | .ok out =>
    if out.trim.isEmpty then return some #[]
    match Lean.Json.parse out with
    | .ok (Lean.Json.arr a) => return some a
    | _ => return none

/-- Write the whole conditions array (a merge patch replaces an array, so the
    others are carried over: read, change one entry, write all). -/
private def patchStatusConditions (crName ns : String) (cs : Array Lean.Json) : IO Bool := do
  let patch := (Lean.Json.mkObj [("status", Lean.Json.mkObj [("conditions", Lean.Json.arr cs)])]).compress
  match ← kubectl ["patch", "flarecluster", crName, "-n", ns, "--subresource=status", "--type=merge", "-p", patch] with
  | .ok _ => return true
  | .error e =>
    IO.eprintln s!"[flare-operator] warning: the status condition is not written: {e}"
    return false

private def condField (c : Lean.Json) (k : String) : String :=
  ((c.getObjValAs? String k).toOption).getD ""

/-- Set one condition by type, keeping the other conditions; nothing is written
    when it is already as asked (lastTransitionTime moves only with `status`).
    Best-effort: false = not written, the caller tries again on its next pass. -/
def setStatusCondition (crName ns type status reason message : String) : IO Bool := do
  match ← readStatusConditions crName ns with
  | none => return false
  | some cs =>
    let old := cs.find? (condField · "type" == type)
    if old.any (fun c => condField c "status" == status && condField c "reason" == reason && condField c "message" == message) then
      return true
    let now := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
    let since := match old with
      | some c => if condField c "status" == status && !(condField c "lastTransitionTime").isEmpty
                  then condField c "lastTransitionTime" else now
      | none => now
    let entry := Lean.Json.mkObj [("type", type), ("status", status), ("reason", reason),
      ("message", message), ("lastTransitionTime", since)]
    let cs' := if old.isSome then cs.map (fun c => if condField c "type" == type then entry else c) else cs.push entry
    patchStatusConditions crName ns cs'

/-- Remove one condition by type when there is one (read first: a cluster
    without it is not written to). -/
def clearStatusCondition (crName ns type : String) : IO Unit := do
  match ← readStatusConditions crName ns with
  | none => IO.eprintln s!"[flare-operator] warning: the {type} condition is not read"
  | some cs =>
    if !cs.any (condField · "type" == type) then return
    let _ ← patchStatusConditions crName ns (cs.filter (condField · "type" != type))

/-- Set the FirstBuildApproval=Required condition (status subresource).
    Best-effort: the caller retries on its next tick. -/
def setFirstBuildCondition (crName ns uid : String) : IO Bool :=
  setStatusCondition crName ns NodeMapRecovery.approvalConditionType "Required"
    "FirstBuildApprovalRequired" (NodeMapRecovery.approvalMessage crName uid)

/-- Remove the FirstBuildApproval condition when there is one. -/
def clearFirstBuildCondition (crName ns : String) : IO Unit :=
  clearStatusCondition crName ns NodeMapRecovery.approvalConditionType

/-- Read the nodeMap data from a ConfigMap.
    kubectl get configmap <name> -n <ns> -o jsonpath='{.data.nodeMap}' -/
def readFlaredConfigMap (cmName ns : String) : IO (Except String String) :=
  kubectl ["get", "configmap", cmName, "-n", ns, "-o", "jsonpath={.data.nodeMap}"]

-- ===========================================================================
-- Lease API Functions (leader election)
-- ===========================================================================

/-- Lease information returned from K8s API. -/
structure LeaseInfo where
  holderIdentity : String
  leaseDurationSeconds : Nat
  expired : Bool
  /-- metadata.resourceVersion at read time — the optimistic-concurrency
      token for takeover (see acquireLease). -/
  resourceVersion : String := ""
  /-- spec.leaseTransitions: the leadership GENERATION. Incremented by
      every takeover; the fencing token (see Main's version composition). -/
  transitions : Nat := 0
  /-- seconds since the last renewal, at the read: a difference of two
      whole-second floors, so the real age is in (age − 1, age + 1) — a bound
      on the time left must use `HandoverDrive.leaseRemainingAt`, not this -/
  ageSeconds : Nat := 0
  /-- `IO.monoMsNow` taken BEFORE the kubectl call that produced this reading
      was started (its processing delay counts as elapsed time) -/
  startedMs : Nat := 0
  deriving Repr, BEq

/-- Get lease info including expiry check.
    Uses shell date arithmetic to determine if the lease has expired. -/
def getLease (leaseName ns : String) : IO (Except String LeaseInfo) := do
  try
    let startedMs ← IO.monoMsNow
    -- ONE kubectl GET for every field (holder, duration, renewTime,
    -- resourceVersion): the previous three separate reads were not a
    -- consistent snapshot — holder/renewTime could come from different
    -- lease generations. resourceVersion from this same read is the
    -- optimistic-concurrency token a takeover must present (review P1-2).
    let result ← WindowApiLog.timedOutput "get lease" {
      cmd := "timeout"
      args := #["-k", "5", "30", "sh", "-c",
        s!"OUT=$(kubectl get lease {leaseName} -n {ns} -o jsonpath='\{.spec.holderIdentity}\{\"|\"}\{.spec.leaseDurationSeconds}\{\"|\"}\{.spec.renewTime}\{\"|\"}\{.metadata.resourceVersion}\{\"|\"}\{.spec.leaseTransitions}') || exit 1; RENEW=$(printf %s \"$OUT\" | cut -d'|' -f3); RENEW_EPOCH=$(date -d \"$RENEW\" +%s 2>/dev/null || echo 0); NOW_EPOCH=$(date -u +%s); echo \"$OUT|$((NOW_EPOCH - RENEW_EPOCH))\""]
    }
    if result.exitCode != 0 then
      return .error s!"getLease failed (exit {result.exitCode}): {result.stderr}"
    let parts := result.stdout.trim.splitOn "|"
    match parts with
    | [holder, durStr, _renew, rv, transStr, ageStr] =>
      let dur := durStr.trim.toNat?.getD 15
      let age := ageStr.trim.toNat?.getD 0
      return .ok { holderIdentity := holder.trim, leaseDurationSeconds := dur,
                   expired := age ≥ dur, resourceVersion := rv.trim,
                   transitions := transStr.trim.toNat?.getD 0, ageSeconds := age, startedMs := startedMs }
    | _ => return .error s!"unexpected getLease output: {result.stdout}"
  catch e =>
    return .error s!"getLease error: {e}"

/-- Create a new lease atomically. Fails with error if lease already exists.
    Uses kubectl create (NOT apply) for atomic create-or-fail semantics. -/
def createLease (leaseName ns identity : String) (durationSec : Nat) : IO (Except String Unit) := do
  try
    let nowResult ← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.000000Z"] }
    let now := nowResult.stdout.trim
    let result ← IO.Process.output {
      cmd := "timeout"
      args := #["-k", "5", "30", "sh", "-c",
        s!"echo 'apiVersion: coordination.k8s.io/v1\nkind: Lease\nmetadata:\n  name: {leaseName}\n  namespace: {ns}\nspec:\n  holderIdentity: {identity}\n  leaseDurationSeconds: {durationSec}\n  leaseTransitions: 1\n  acquireTime: \"{now}\"\n  renewTime: \"{now}\"' | kubectl create -f -"]
    }
    if result.exitCode == 0 then
      return .ok ()
    else
      return .error s!"createLease failed (exit {result.exitCode}): {result.stderr}"
  catch e =>
    return .error s!"createLease error: {e}"

/-- Renew lease using JSON Patch with test-and-set semantics.
    The test op rejects the patch if holderIdentity changed (CAS). -/
def renewLease (leaseName ns identity : String) : IO (Except String Unit) := do
  try
    let nowResult ← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.000000Z"] }
    let now := nowResult.stdout.trim
    let patch := s!"[\{\"op\":\"test\",\"path\":\"/spec/holderIdentity\",\"value\":\"{identity}\"},\{\"op\":\"replace\",\"path\":\"/spec/renewTime\",\"value\":\"{now}\"}]"
    let result ← kubectl ["patch", "lease", leaseName, "-n", ns, "--type=json", "-p", patch]
    match result with
    | .error e => return .error e
    | .ok _ => return .ok ()
  catch e =>
    return .error s!"renewLease error: {e}"

/-- The leader's view of its own lease (StateMachine/LeaseView): extended only
    by a renew whose response confirmed this identity as the holder at the
    epoch the view knows; the keeper renews on its own clock, so the window
    does not renew in its serial path. -/
initialize leaseViewRef : IO.Ref FlareOperator.LeaseView.State ← IO.mkRef {}

/-- The window scope (LeaseView.Scope): the view stands in for a lease read ONLY through it. The
    handover loop binds it to the durable entries that are in a master-absent window and to the
    tenure (epoch, Lease UID) the view has, at each step, and unbinds it on leaving the loop.
    Outside it every fence reads the lease and renews, as before the keeper's view. -/
initialize windowScopeRef : IO.Ref (Option FlareOperator.LeaseView.Scope) ← IO.mkRef none

/-- Set once an absent scope has been reported for this window (reset when the window is left). -/
initialize absentSaidRef : IO.Ref Bool ← IO.mkRef false

/-- Bind the window scope to the durable `entries` (partition, attempt, phase, handover id); an
    empty list unbinds. -/
def bindWindow (identity : String) (entries : List FlareOperator.LeaseView.ScopeEntry) : IO Unit := do
  let v ← leaseViewRef.get
  let now ← IO.monoMsNow
  windowScopeRef.modify fun p => FlareOperator.LeaseView.bindScope p v identity now entries

/-- The window is left: the view stands for nothing until it is bound again. -/
def unbindWindow : IO Unit := do
  windowScopeRef.set none
  absentSaidRef.set false

/-- Whether a window scope is bound now. -/
def windowScopeBound : IO Bool := return (← windowScopeRef.get).isSome

/-- Say once per window that a window fence found NO scope bound (the fence then reads the lease);
    `where_` names the fence. A bound scope that refuses says why in `leaseViewStands`. -/
def noteScopeAbsent (where_ : String) : IO Unit := do
  if !(← absentSaidRef.get) then
    absentSaidRef.set true
    IO.eprintln s!"[flare-operator] lease view: no window scope is bound at the {where_} (the lease is read); the window's entry is not bound to the keeper's view"

/-- TEST SEAM (FLARE_TEST_LEASE_KEEPER_DIR, unset in production: one getEnv
    per renew). While a file of that directory exists:
    `stop`  — the KEEPER makes no renew call at all (a stopped keeper: the
              view ages out; the window's own fence must then renew);
    `fail`  — every renew (keeper and fence) answers "failed" without a call;
    `stall` — every renew call is sent only after the number of ms the file
              holds (an API that stalls; past the call's wall it is unknown). -/
private def keeperSeam (name : String) : IO (Option String) := do
  match ← IO.getEnv "FLARE_TEST_LEASE_KEEPER_DIR" with
  | none => pure none
  | some dir =>
    let f : System.FilePath := System.FilePath.mk dir / name
    if ← f.pathExists then pure (some ((← IO.FS.readFile f).trim)) else pure none

/-- A raw lease call: an outer wall of 10 s (the lease is 15 s: a renew that is
    not answered by then is an unknown result, not a wait). Calls of the
    fence are recorded in the window's account; the keeper's are not (they run
    beside the window, off its serial path; `WindowApiLog.noteKeeperCall`). -/
private def leaseCall (record : Bool) (label : String) (args : List String) : IO IO.Process.Output := do
  let spec : IO.Process.SpawnArgs := { cmd := "timeout", args := #["-k", "2", "10", "kubectl"] ++ args.toArray }
  if record then WindowApiLog.timedOutput label spec
  else
    WindowApiLog.noteKeeperCall
    IO.Process.output spec

private def leaseFieldsTemplate : String :=
  "jsonpath={.spec.holderIdentity}{\"|\"}{.spec.leaseTransitions}{\"|\"}{.metadata.resourceVersion}{\"|\"}{.spec.leaseDurationSeconds}{\"|\"}{.metadata.uid}"

/-- holder, transitions, resourceVersion, duration (s), UID of a lease answer (an answer
    without the UID is not one: the view is bound to the object). -/
private def parseLeaseFields (out : String) : Option (String × Nat × String × Nat × String) :=
  match out.trim.splitOn "|" with
  | [h, t, rv, d, uid] => if uid.isEmpty then none else some (h, t.toNat?.getD 0, rv, d.toNat?.getD 15, uid)
  | _ => none

/-- A renew whose RESPONSE proves the lease (LeaseView rule 1): read the lease
    (holder, epoch, resourceVersion), then patch it CONDITIONALLY on the holder
    and the resourceVersion read (a conflict reads again, once) and take the
    holder and the epoch from the patch's own response. The result is applied
    to the view (`leaseViewRef`): a confirmed holder at the known epoch extends
    `heldUntil` from the time BEFORE the call; a failure or an unknown result
    (timeout) drops the proof; a foreign holder or another epoch is a loss.
    Returns the renewal, the monotonic ms before the call and the lease's
    duration (ms); `err` names a failed read. Never acquires. -/
structure RenewResult where
  renewal : LeaseKeeper.Renewal
  sentMs : Nat
  durationMs : Nat
  err : Option String := none
  deriving Inhabited

def renewConfirmed (leaseName ns identity : String) (record : Bool) (fenceSeams : Bool) : IO RenewResult := do
  let sentMs ← IO.monoMsNow
  let finish (r : LeaseKeeper.Renewal) (sent dur epoch : Nat) (err : Option String := none) (uid : String := "") : IO RenewResult := do
    leaseViewRef.modify fun v => FlareOperator.LeaseView.apply v identity r sent dur epoch uid
    pure { renewal := r, sentMs := sent, durationMs := dur, err }
  if (← keeperSeam "fail").isSome then return ← finish .failed sentMs 15000 0 (some "TEST SEAM: renew refused")
  if let some ms := ← keeperSeam "stall" then
    IO.eprintln s!"[flare-operator] TEST SEAM: lease renew stalled {ms}ms (FLARE_TEST_LEASE_KEEPER_DIR)"
    IO.sleep (ms.toNat?.getD 0).toUInt32
  let mut attempt := 0
  let mut result : Option RenewResult := none
  while result.isNone do
    attempt := attempt + 1
    let rd ← try leaseCall record "get lease" ["get", "lease", leaseName, "-n", ns, "-o", leaseFieldsTemplate]
      catch e => pure { exitCode := 1, stdout := "", stderr := s!"{e}" }
    if rd.exitCode != 0 then
      -- a Lease that is gone (404): the object the view stands on does not exist; whoever
      -- creates it again is another tenure (a loss, at once, sticky)
      if (rd.stderr.splitOn "NotFound").length > 1 then
        IO.eprintln "[flare-operator] LOST LEASE: the Lease object is gone (NotFound); the view of this tenure is lost and nothing is sent on it"
        leaseViewRef.modify fun v => FlareOperator.LeaseView.loseObject v "the Lease object is gone (NotFound)"
      result ← some <$> finish .failed sentMs 15000 0 (some s!"the lease could not be read (exit {rd.exitCode}): {rd.stderr.trim}")
    else match parseLeaseFields rd.stdout with
      | none => result ← some <$> finish .failed sentMs 15000 0 (some s!"unexpected lease answer: {rd.stdout}")
      | some (holder, epoch, rv, durS, uid0) =>
        let known := (← leaseViewRef.get).epoch
        -- the Lease read is another OBJECT than the one the view stands on (deleted, created
        -- again): the old tenure does not renew it and does not adopt it — it is a loss
        if FlareOperator.LeaseView.foreignObject (← leaseViewRef.get) uid0 then
          leaseViewRef.modify fun v => FlareOperator.LeaseView.loseObject v s!"the Lease object changed (uid {v.uid}, now {uid0})"
          result ← some <$> finish .failed sentMs (durS * 1000) epoch (some "the Lease object is not the one this tenure holds (re-created): no renew")
        else
        match FlareOperator.LeaseView.classify identity known holder epoch with
        | .renewed =>
          let now := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.000000Z"] }).stdout.trim
          let patch := FlareOperator.LeaseView.renewPatch identity rv now
          let rp ← try leaseCall record "patch lease" ["patch", "lease", leaseName, "-n", ns, "--type=json", "-p", patch, "-o", leaseFieldsTemplate]
            catch e => pure { exitCode := 1, stdout := "", stderr := s!"{e}" }
          -- test seam: the renew's ANSWER arrives late (the patch has landed, its
          -- response is held). Delaying the send instead left the read 11 s old
          -- when the patch went out, and the keeper's own renews in between moved
          -- the resourceVersion: the renew was refused as a conflict and the
          -- late-answer rule was never reached (full matrix 49689041819).
          if fenceSeams then
            match ← IO.getEnv "FLARE_TEST_LEASE_RENEW_DELAY_FILE" with
            | some f =>
              if ← System.FilePath.pathExists f then
                let ms := ((← IO.FS.readFile f).trim.toNat?).getD 0
                IO.eprintln s!"[flare-operator] TEST SEAM: lease renew answer delayed {ms}ms (FLARE_TEST_LEASE_RENEW_DELAY_FILE)"
                IO.sleep ms.toUInt32
            | none => pure ()
          if rp.exitCode == 0 then
            match parseLeaseFields rp.stdout with
            | some (h2, e2, _, d2, u2) =>
              -- the response decides: the holder and the epoch it names
              result ← some <$> finish (FlareOperator.LeaseView.classify identity known h2 e2) sentMs (d2 * 1000) e2 none u2
            | none => result ← some <$> finish .failed sentMs (durS * 1000) epoch (some s!"unexpected renew answer: {rp.stdout}")
          else if rp.exitCode == 124 || rp.exitCode == 137 then
            -- unknown: it may have landed late; the proof is dropped and the next
            -- renew reads the lease again (read-back)
            result ← some <$> finish .failed sentMs (durS * 1000) epoch (some "the renew timed out (result unknown; read back by the next renew)")
          else if (rp.stderr.splitOn "NotFound").length > 1 then
            -- the patch answered 404: the Lease is gone — a loss
            leaseViewRef.modify fun v => FlareOperator.LeaseView.loseObject v "the Lease object is gone (the renew answered NotFound)"
            result ← some <$> finish .failed sentMs (durS * 1000) epoch (some s!"the renew answered NotFound: {rp.stderr.trim}")
          else if attempt < 2 then
            -- a conflict (409: the resourceVersion moved, another writer touched the Lease):
            -- the proof is dropped AT ONCE; the read-again below proves it anew or not
            leaseViewRef.modify FlareOperator.LeaseView.dropProof
          else result ← some <$> finish .failed sentMs (durS * 1000) epoch (some s!"the renew was refused (exit {rp.exitCode}): {rp.stderr.trim}")
        | r => result ← some <$> finish r sentMs (durS * 1000) epoch none uid0
  return result.get!

/-- The view stands in for a renew now (LeaseView rule 3): never while a test
    seam that tests the fence itself is active, never after a SIGTERM. -/
def leaseViewStands (identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry) (extraMs : Nat := 0) : IO Bool := do
  if !(LeaseKeeper.mayAct (← Sigterm.requested)) then return false
  if let some f ← IO.getEnv "FLARE_TEST_LEASE_RENEW_DELAY_FILE" then
    if ← System.FilePath.pathExists f then return false
  if let some dir ← IO.getEnv "FLARE_TEST_PRESEND_BARRIER" then
    if ← (System.FilePath.mk dir / "keeper-hold").pathExists then return false
  if (← keeperSeam "fail").isSome then return false
  -- only inside a master-absent window, bound to the durable handover and the tenure
  let now ← IO.monoMsNow
  let sc ← windowScopeRef.get
  let v ← leaseViewRef.get
  -- the scope must also be the one of THIS caller's durable handover (id, attempt, phase)
  if !(FlareOperator.LeaseView.scopeAllows sc v now && FlareOperator.LeaseView.scopeCovers sc caller) then
    -- a bound scope that does not let the view stand names why (the fence reads the lease)
    if sc.isNone then
      if ← WindowApiLog.isOpen then noteScopeAbsent "window fence"
    if let some p := sc then
      if !(FlareOperator.LeaseView.scopeCovers sc caller) then
        IO.eprintln s!"[flare-operator] lease view: the bound window scope is not this caller's handover (caller {caller}, scope {p.entries}); the lease is read"
      else
      IO.eprintln s!"[flare-operator] lease view: the window scope does not allow the view (scope epoch {p.epoch} uid {p.uid} until {p.untilMs}; now {now}; view epoch {v.epoch} uid {v.uid} lost {v.lost.isSome}); the lease is read"
    return false
  return FlareOperator.LeaseView.stands (← leaseViewRef.get) identity now extraMs

/-- The leadership epoch (`leaseTransitions`) the view proves now, if it stands. -/
def leaseViewEpoch (identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry) (extraMs : Nat := 0) : IO (Option Nat) := do
  if ← leaseViewStands identity caller extraMs then
    return FlareOperator.LeaseView.standingEpoch (← leaseViewRef.get) identity (← IO.monoMsNow) extraMs
  else return none

/-- The view's proof for a status write's fence: the epoch AND the Lease UID it is bound to,
    while it stands for `extraMs` on top of `requiredMs` (same gates as `leaseViewStands`:
    no SIGTERM, no seam that tests the fence itself). -/
def leaseViewProof (identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry) (extraMs : Nat := 0) : IO (Option (Nat × String)) := do
  if ← leaseViewStands identity caller extraMs then
    return FlareOperator.LeaseView.standingProof (← leaseViewRef.get) identity (← IO.monoMsNow) extraMs
  else return none

/-- The view's proof BEFORE the status write's CAS (`LeaseView.casProofBefore`). -/
def leaseViewCasBefore (identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry) (knownEpoch : Option Nat) : IO (Option (Nat × String)) := do
  if ← leaseViewStands identity caller (FlareOperator.LeaseView.beforeCasRequiredMs - FlareOperator.LeaseView.requiredMs) then
    return FlareOperator.LeaseView.casProofBefore (← leaseViewRef.get) identity (← IO.monoMsNow) knownEpoch
  else return none

/-- The view still proves the lease AFTER the CAS, for the next side effect, at the epoch and
    the Lease UID of `before` (`LeaseView.casKeptByView`). -/
def leaseViewCasKept (identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry) (before : Nat × String) : IO Bool := do
  if ← leaseViewStands identity caller (FlareOperator.LeaseView.afterCasRequiredMs - FlareOperator.LeaseView.requiredMs) then
    return FlareOperator.LeaseView.casKeptByView (← leaseViewRef.get) identity (← IO.monoMsNow) before
  else return false

/-- The keeper's renew (Main's keeper task, the pass's top and the first-build
    wait): off the window's serial path. A stopped keeper (test seam `stop`)
    makes no call. -/
def keeperRenewOnce (leaseName ns identity : String) : IO LeaseKeeper.Renewal := do
  if (← keeperSeam "stop").isSome then return .renewed
  return (← renewConfirmed leaseName ns identity false false).renewal

/-- The mid-pass lease fence: true when this pod holds the lease with the
    time left for a bounded action. Served from the keeper's view when it
    stands (more left than the action, the API's upper bound, the clock skew
    and a margin, plus `extraMs`; LeaseView) — no API call, so the window's
    serial path has no renew. Otherwise (the view is unproven, lost, too old:
    the keeper failed, stalled or stopped) the check proves the lease itself:
    a fresh read and a conditional renew, held only from the renew's response
    and only while a margin of the lease remains, counted from BEFORE the call
    (StateMachine/LeaseFence: a late answer is not held). A failed or unknown
    renew is NOT held. The renew tests the holder and the resourceVersion, so
    it and a standby's takeover (which tests the resourceVersion) cannot both
    succeed.
    TEST SEAMS (unset in production): FLARE_TEST_LEASE_RENEW_DELAY_FILE — while
    the named file exists, the renew's answer is taken the number of ms it holds
    after it came (an API answering late) and the view is not used;
    FLARE_TEST_LEASE_KEEPER_DIR — see `keeperSeam`. -/
def holdLeaseNow (leaseName ns identity : String) (_extraMs : Nat := 0) : IO (Except String Bool) := do
  -- a clean SIGTERM was seen: this leader no longer starts a gated action
  -- (LeaseKeeper.mayAct); it releases its lease at the next boundary
  if !(LeaseKeeper.mayAct (← Sigterm.requested)) then return .ok false
  -- ALWAYS a fresh read and a conditional renew: the keeper's view never answers here (the
  -- window's own fences use `leaseFenceWindow`, bound to their handover)
  let rr ← renewConfirmed leaseName ns identity true true
  match rr.err, rr.renewal with
  | some e, .failed =>
    if e.startsWith "the lease could not be read" then return .error e
    else
      IO.eprintln s!"[flare-operator] LEASE CHECK: authority NOT confirmed — {e}; the gated action is skipped"
      return .ok false
  | _, _ =>
    let elapsed := (← IO.monoMsNow) - rr.sentMs
    let held := FlareOperator.LeaseFence.held true (rr.renewal == .renewed) elapsed rr.durationMs
    if !held then
      let why := match rr.renewal with
        | .renewed => s!"the renew took {elapsed}ms, less than {FlareOperator.LeaseFence.marginMs}ms of the {rr.durationMs / 1000}s lease left"
        | .otherHolder => "another holder has the lease"
        | .epochChanged => "the leadership epoch changed"
        | .failed => "the renew failed"
      IO.eprintln s!"[flare-operator] LEASE CHECK: authority NOT confirmed — {why}; the gated action is skipped"
    return .ok held

/-- The lease reading that the last status write of the handover confirmed
    after its CAS (this operator the holder, time left), with the identity it
    was read for. See `leaseFenceNow`. -/
initialize leaseConfirmedRef : IO.Ref (Option (String × LeaseInfo)) ← IO.mkRef none

def rememberLease (identity : String) (l : LeaseInfo) : IO Unit :=
  leaseConfirmedRef.set (some (identity, l))

/-- The remembered lease reading, when it still stands in for a fresh
    renew-and-read (`HandoverWindow.leaseStands`); none otherwise. Never used
    while the lease-renew delay seam is active (that seam tests the fence
    itself). -/
def leaseStandingNow (identity : String) : IO (Option LeaseInfo) := do
  -- the remembered reading must not outlive the SIGTERM: the lease may be
  -- released (and taken) while it still "has time left"
  if !(LeaseKeeper.mayAct (← Sigterm.requested)) then return none
  if let some f ← IO.getEnv "FLARE_TEST_LEASE_RENEW_DELAY_FILE" then
    if ← System.FilePath.pathExists f then return none
  match ← leaseConfirmedRef.get with
  | some (who, l) =>
    if who == identity && FlareOperator.HandoverWindow.leaseStands identity l.holderIdentity l.expired
        l.leaseDurationSeconds l.ageSeconds l.startedMs (← IO.monoMsNow) then return some l
    else return none
  | none => return none

/-- The general lease fence (the authoritative-history write, any send outside a handover
    window): ALWAYS a fresh `getLease` and a conditional renew (`holdLeaseNow`). Neither the
    keeper's view nor the status write's remembered reading answers here. `extraMs`: what the
    caller needs on top of one action. -/
def leaseFenceNow (leaseName ns identity : String) (extraMs : Nat := 0) : IO (Except String Bool) :=
  holdLeaseNow leaseName ns identity extraMs

/-- The WINDOW-ONLY lease fence (prewarm, the V1/V2 publish, the takeover's and the continuation
    prepare's fences): `caller` names the durable handover entries (partition, attempt, phase,
    handover id) the call acts for. It is served, with no API call, by (a) the keeper's view
    while the window scope is bound to exactly those entries and to the view's tenure
    (`leaseViewStands`), or (b) the reading the last status write left behind while it stands
    in (`leaseStandingNow`, only when the scope covers the caller too); otherwise it is the
    general fence: a fresh read and renew. A caller outside the scope never gets (a) or (b). -/
def leaseFenceWindow (leaseName ns identity : String) (caller : List FlareOperator.LeaseView.ScopeEntry)
    (extraMs : Nat := 0) : IO (Except String Bool) := do
  if !(LeaseKeeper.mayAct (← Sigterm.requested)) then return .ok false
  if ← leaseViewStands identity caller extraMs then return .ok true
  -- (a fence that must also cover a whole window skips the older reading: it
  -- stands for one status write's margin only)
  let sc ← windowScopeRef.get
  if extraMs == 0 && FlareOperator.LeaseView.scopeCovers sc caller && (← leaseStandingNow identity).isSome then
    return .ok true
  holdLeaseNow leaseName ns identity extraMs

/-- Give the lease up on a clean SIGTERM (standard release-on-cancel): clear
    the holder and date the renewal in the past so a standby takes it at
    once. Tests the resourceVersion of a reading taken just before AND the
    holder, so it cannot clear a lease a standby already took; leaseTransitions
    is untouched. Retried on a conflict with a concurrent renewal (the keeper);
    after the attempts the lease simply expires (`false`). Call only from the
    thread that has stopped acting (LeaseKeeper, "Clean shutdown"). -/
def releaseLease (leaseName ns identity : String) (attempts : Nat := 3) : IO Bool := do
  for i in [0:attempts] do
    match ← getLease leaseName ns with
    | .error e => IO.eprintln s!"[flare-operator] lease release: read failed ({e}) (attempt {i + 1}/{attempts})"
    | .ok l =>
      if !LeaseKeeper.mayRelease identity l.holderIdentity then
        IO.eprintln s!"[flare-operator] lease release: the holder is '{l.holderIdentity}', not this pod; nothing to release"
        return false
      try
        let past ← IO.Process.output { cmd := "date", args := #["-u", "-d", "-1 hour", "+%Y-%m-%dT%H:%M:%S.000000Z"] }
        let patch := LeaseKeeper.releasePatch identity l.resourceVersion past.stdout.trim
        match ← kubectl ["patch", "lease", leaseName, "-n", ns, "--type=json", "-p", patch] with
        | .ok _ => return true
        | .error e => IO.eprintln s!"[flare-operator] lease release: patch failed ({e}) (attempt {i + 1}/{attempts})"
      catch e =>
        IO.eprintln s!"[flare-operator] lease release: error ({e}) (attempt {i + 1}/{attempts})"
  return false

/-- Acquire an expired lease using JSON Patch with test-and-set.

    The precondition is the lease's metadata.resourceVersion from the SAME
    read that judged it expired: any write in between — in particular the
    old holder renewing at the last moment — bumps the resourceVersion and
    makes this patch fail, so a live lease can never be stolen. (Testing
    only holderIdentity was racy: a renewal does not change the holder, so
    the old test passed even after the holder had just renewed — external
    review P1-2.) The holder test is kept as defense in depth. -/
def acquireLease (leaseName ns newIdentity oldIdentity resourceVersion : String)
    (durationSec : Nat) (newTransitions : Nat := 0) : IO (Except String Unit) := do
  try
    let nowResult ← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.000000Z"] }
    let now := nowResult.stdout.trim
    -- leaseTransitions is the leadership GENERATION (fencing token):
    -- bumped on every takeover, never on renewal. "add" upserts, so leases
    -- created before this field existed are handled too.
    let patch := s!"[\{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"{resourceVersion}\"},\{\"op\":\"test\",\"path\":\"/spec/holderIdentity\",\"value\":\"{oldIdentity}\"},\{\"op\":\"replace\",\"path\":\"/spec/holderIdentity\",\"value\":\"{newIdentity}\"},\{\"op\":\"replace\",\"path\":\"/spec/renewTime\",\"value\":\"{now}\"},\{\"op\":\"replace\",\"path\":\"/spec/acquireTime\",\"value\":\"{now}\"},\{\"op\":\"replace\",\"path\":\"/spec/leaseDurationSeconds\",\"value\":{durationSec}},\{\"op\":\"add\",\"path\":\"/spec/leaseTransitions\",\"value\":{newTransitions}}]"
    let result ← kubectl ["patch", "lease", leaseName, "-n", ns, "--type=json", "-p", patch]
    match result with
    | .error e => return .error e
    | .ok _ => return .ok ()
  catch e =>
    return .error s!"acquireLease error: {e}"

end FlareOperator.K8s.Bridge

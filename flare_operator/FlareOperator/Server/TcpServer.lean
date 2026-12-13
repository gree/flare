/-
  Server/TcpServer.lean - Native TCP server for flarei protocol

  Provides a TCP server on port 12120 for the flarei text protocol.
  Uses Lean 4 Std.Internal.UV.TCP Socket API with IO.asTask for
  concurrent client handling.

  Architecture:
  - ServerState: encapsulates shared mutable state (IO.Ref)
  - handleConnection: read loop calling pure reconcileStep (no K8s IO)
  - startServer: bind + listen + accept loop with concurrent dispatch

  Topology broadcast is handled by Main.lean's reconcile loop, which
  actively connects to each flared node's port 12121 when nodeMapVersion
  changes (matching C++ flarei's queue_node_sync behavior).
-/

import Std.Internal.UV.TCP
import Std.Net.Addr
import FlareOperator.K8s.FlareCluster
import FlareOperator.Flare.Protocol
import FlareOperator.StateMachine.Reconciler
import FlareOperator.Server.PublicationGate
import FlareOperator.StateMachine.ServingGate

namespace FlareOperator.Server

open FlareOperator.K8s
open FlareOperator.Flare
open FlareOperator.Reconciler
open Std.Internal.UV.TCP (Socket)
open Std.Net (SocketAddress SocketAddressV4 IPv4Addr)

-- ===========================================================================
-- Server State
-- ===========================================================================

/-- Set while the operator waits for the first-build approval of a NEW cluster
    (Main, `await`), and until the normal start of service: every request is then
    answered with `firstBuildPendingResponse` and nothing else — no state is read or
    changed, so no client can take it for a serving index. Never set on any other
    path: an operator that is not waiting answers as before (or, before it
    listens, refuses the connection). -/
initialize firstBuildPendingRef : IO.Ref Bool ← IO.mkRef false
/-- Registration gate (docs/design-authoritative-history.md): `some why` while a
    FIRST BUILD's history record is not written yet — `node add` is then
    answered with an error (no role, no map handed out) and flared retries.
    `none` = open (set by Main once the record exists). -/
initialize registrationGateRef : IO.Ref (Option String) ← IO.mkRef none
/-- Node keys whose state went Active -> Prepare through this server since the
    reconcile loop last drained it (a lost Active membership: the NotReady
    streak of the old membership ends; CI 37908698742). -/
initialize leftActiveRef : IO.Ref (List String) ← IO.mkRef []

/-- TEST SEAM (flare-bug-first-build-node-add-timeout). Unset in production.
    With FLARE_TEST_DROP_FIRST_NODE_ADD set, the first `node add` of this
    process is applied but answered by closing the connection: flared gives
    up on its registration and restarts, as when it read nothing within 1 s
    (41211110343). Once per process. -/
initialize firstNodeAddDroppedRef : IO.Ref Bool ← IO.mkRef false

/-- Run for every `node add` (a flared process that is starting; it registers
    BEFORE it listens or opens its storage) with the registering server name,
    concurrently with the registration. Main sets it to take the pod's serving
    label off: the pod answers nothing until it is Active again. The reply
    waits for it only briefly (`hookWaitMs`): flared gives up on a
    registration it reads nothing for within 1 s. -/
initialize registrationHookRef : IO.Ref (String → IO Unit) ← IO.mkRef (fun _ => pure ())

/-- Run for every `serving off <pod> <uid>` line (the preStop of a flared that
    is about to stop, planned: a liveness kill, a rolling delete) with the pod,
    the UID it claims and the connection's source address. Main verifies the
    claim against the API (ServingGate.authorizeServingOff); only a verified
    stop is remembered and takes the pod's serving label off, and only then
    is the reply `OK` sent (after the label is off, so the preStop that waits
    for it knows). It returns false for a claim it refused: nothing was
    changed, and the reply is an error. -/
initialize servingOffHookRef : IO.Ref (String → String → Option String → IO Bool) ←
  IO.mkRef (fun _ _ _ => pure false)

/-- Pods (name, UID) whose flared announced it is stopping (`serving off`,
    verified) and has not registered since: the serving label is not put back
    on them (StateMachine/ServingGate `stopping`). Keyed by UID too: a pod
    re-created under the name is not the one that announced. Cleared when that
    pod's flared registers again (the restarted process). In memory: an operator restart
    forgets it, so the operator also reads the pod's own stop marker before
    every label add (`ServingGate.addAllowed`; unreadable = no add). -/
initialize stoppingPodsRef : IO.Ref (List (String × String)) ← IO.mkRef []

/-- the longest a registration reply waits for `registrationHookRef` -/
def hookWaitMs : Nat := 400

/-- Called with the node key after a `node add` was applied and before it is
    answered (set by Main: the current leader generation is installed on the
    registering node, bounded; see Handovers.registerInstall). A no-op by
    default. -/
initialize nodeRegisteredHookRef : IO.Ref (String → IO Unit) ← IO.mkRef fun _ => pure ()

/-- Encapsulates the shared mutable state for the TCP server.
    All fields are IO.Ref for thread-safe access from concurrent handlers.
    The CRD ref is read-only from the TCP server's perspective (updated
    by the reconcile loop in Main). -/
structure ServerState where
  /-- Mutable cluster state, updated by reconcileStep on each command -/
  clusterState : IO.Ref FlareClusterState
  /-- CRD spec, read-only from TCP handlers (updated by reconcile loop) -/
  crdSpec : IO.Ref FlareClusterView

/-- Create a new ServerState with default values. -/
def ServerState.new (crName ns : String) : IO ServerState := do
  let stateRef ← IO.mkRef FlareClusterState.default
  let crdRef ← IO.mkRef ({
    metadata := { name := some crName, «namespace» := some ns }
    spec := { partitions := 1, replicas := 1 }
  } : FlareClusterView)
  return { clusterState := stateRef, crdSpec := crdRef }

/-- Create a ServerState from existing refs (for backward compatibility with Main.lean). -/
def ServerState.fromRefs (stateRef : IO.Ref FlareClusterState) (crdRef : IO.Ref FlareClusterView) : ServerState :=
  { clusterState := stateRef, crdSpec := crdRef }

-- ===========================================================================
-- Socket I/O Helpers
-- ===========================================================================

/-- Read data from a socket and split into a line (up to \n, trimming \r\n).
    Uses a buffer ref to handle partial reads across recv boundaries. -/
private def readLine (sock : Socket) (bufRef : IO.Ref ByteArray) : IO (Option String) := do
  let rec loop (fuel : Nat) : IO (Option String) := do
    match fuel with
    | 0 => return none
    | fuel + 1 =>
      let buf ← bufRef.get
      let bufStr := String.fromUTF8! buf
      match bufStr.splitOn "\n" with
      | line :: rest =>
        if rest.isEmpty then
          -- No newline yet, read more data
          let promise ← sock.recv? 4096
          let result ← IO.wait promise.result!
          match result with
          | .error _ => return none
          | .ok none =>
            if buf.isEmpty then return none
            else
              bufRef.set ByteArray.empty
              return some bufStr.trim
          | .ok (some bytes) =>
            if bytes.isEmpty then
              if buf.isEmpty then return none
              else
                bufRef.set ByteArray.empty
                return some bufStr.trim
            else
              bufRef.set (buf ++ bytes)
              loop fuel
        else
          -- Found newline: first part is the line, rest is buffered
          let remainder := "\n".intercalate rest
          bufRef.set remainder.toUTF8
          return some line.trim
      | [] =>
        let promise ← sock.recv? 4096
        let result ← IO.wait promise.result!
        match result with
        | .error _ => return none
        | .ok none => return none
        | .ok (some bytes) =>
          bufRef.set (buf ++ bytes)
          loop fuel
  loop 1000

/-- Send a string response over the socket. -/
private def sendResponse (sock : Socket) (response : String) : IO Unit := do
  let promise ← sock.send response.toUTF8
  let _ ← IO.wait promise.result!

-- ===========================================================================
-- Connection Handler
-- ===========================================================================

/-- Handle a single client connection.
    Read loop: parse command → pure reconcileStep → send response.
    Topology broadcast is handled by Main.lean's reconcile loop, which
    actively pushes updates to all flared nodes' port 12121.
    No K8s I/O happens here — strict separation from kubectl bridge. -/
def handleConnection (sock : Socket) (state : ServerState) (acceptedAtMs : Nat := 0) : IO Unit := do
  let bufRef ← IO.mkRef ByteArray.empty
  let mut running := true
  let mut first := true
  while running do
    match ← readLine sock bufRef with
    | none =>
      running := false
    | some line =>
     if line.trim.startsWith "serving off" then
      -- a stopping flared's preStop: the claim is verified against the API
      -- and the connection's source; label off, then the reply. A line that
      -- is not a well-formed claim, or a claim that does not hold, changes
      -- nothing.
      let src ← try
          pure (some (toString (← sock.getPeerName).ipAddr))
        catch _ => pure none
      let ok ← match FlareOperator.ServingGate.parseServingOff line with
        | some (pod, uid) =>
          let hook ← servingOffHookRef.get
          try hook pod uid src catch e =>
            IO.eprintln s!"[flare-operator] serving off {pod}: {e}"
            pure false
        | none =>
          IO.eprintln s!"[flare-operator] serving off refused: not a well-formed `serving off <pod> <uid>` (from {src.getD "?"})"
          pure false
      sendResponse sock (serializeResponse (if ok then FlareResponse.OK else FlareResponse.ServerError "serving off refused"))
     else if (← firstBuildPendingRef.get) then
      sendResponse sock (serializeResponse firstBuildPendingResponse)
     else
      -- Parse: pure (String → FlareEvent)
      IO.eprintln s!"[DEBUG] Received command: {line.take 100}"
      -- flare-bug-first-build-node-add-timeout: where a registration's wait
      -- goes (accept -> handler start -> first line read); flared gives up
      -- after 1 s
      if first && acceptedAtMs != 0 && line.startsWith "node add" then
        IO.eprintln s!"[TcpServer] node add read {(← IO.monoMsNow) - acceptedAtMs} ms after its connection was accepted"
      first := false
      let event := parseFlareCommand line
      let hookTask ← match event with
        | .NodeAdd n _ =>
          let hook ← registrationHookRef.get
          some <$> IO.asTask (prio := .dedicated) (try hook n catch _ => pure ())
        | _ => pure none
      IO.eprintln s!"[DEBUG] Parsed to: {toString (repr event) |>.take 150}"
      -- Atomic read-modify-write: modifyGet uses Ref.take (destructive read)
      -- to prevent lost updates from concurrent handlers.
      let crd ← state.crdSpec.get
      -- TEST SEAM (SAF-03 / CHECK-04). Unset in production, this is one
      -- getEnv per `node state` event and nothing else. With
      -- FLARE_TEST_DROP_NODE_STATE set, inbound `node state` events are
      -- dropped before they reach the state machine and answered OK — the
      -- lost activation the Prepare repair exists for, made reproducible.
      -- Answering OK (not an error) matters: flared would otherwise retry
      -- the activation 30 times and then treat the reconstruction as
      -- failed, which is a different condition.
      let dropForTest ← match event with
        | .NodeState sn sp _ =>
          match ← IO.getEnv "FLARE_TEST_DROP_NODE_STATE" with
          | some v =>
            if v != "" && v != "0" then
              IO.eprintln s!"[flare-operator] TEST SEAM: dropping node state event from {sn}:{sp} (FLARE_TEST_DROP_NODE_STATE)"
              pure true
            else pure false
          | none => pure false
        | _ => pure false
      let gate ← registrationGateRef.get
      let gated := match event, gate with
        | .NodeAdd .., some _ => true
        | _, _ => false
      let (newState, response) ← if gated then do
          IO.eprintln s!"[flare-operator] node add REFUSED (no role, no map): {gate.getD ""}"
          pure ((← state.clusterState.get), (FlareResponse.ServerError s!"registration closed: {gate.getD ""}" : FlareResponse))
        else if dropForTest then do
          pure ((← state.clusterState.get), (FlareResponse.OK : FlareResponse))
        else do
          -- a registration is never answered while a node-map send is out
          -- (PublicationGate): the new node holds its reply as version 0 and
          -- would accept that older map. Only `node add` waits — flared sends
          -- `node state` from inside its sync handler, so holding it would
          -- stall the send it waits for.
          let registering := match event with | .NodeAdd .. => true | _ => false
          if registering then
            let who := match event with
              | .NodeAdd n p => FlareClusterState.toNodeKey n p
              | _ => ""
            beginRegistrationWaiting who
          let r ← try
              let r ← state.clusterState.modifyGet fun cs =>
                let (newState, resp) := reconcileStep cs crd event
                -- a node whose state went Active -> Prepare here lost its Active
                -- membership (a re-registration demotes it; it must rebuild)
                let demoted := Reconciler.leftActive cs newState
                ((newState, resp, demoted, cs), newState)
              -- name what moved the live map (read by the DURING-the-send
              -- warning); recorded while the gate still says whether a send
              -- is out
              let (newState, _, _, before) := r
              if newState.nodeMapVersion != before.nodeMapVersion then
                let what := match event with
                  | .NodeAdd n p => s!"node add {FlareClusterState.toNodeKey n p} (registration)"
                  | .NodeState n p st =>
                    let k := FlareClusterState.toNodeKey n p
                    let was := (before.lookupNode k).map (fun x => repr x.state |>.pretty) |>.getD "?"
                    let now := (newState.lookupNode k).map (fun x => repr x.state |>.pretty) |>.getD "?"
                    s!"node state {k} {repr st |>.pretty}: {was} → {now} (activation)"
                  | _ => "a TCP report"
                recordTcpMapMove newState.nodeMapVersion what
              pure r
            finally
              if registering then endRegistrationGate
          let (newState, resp, demoted, _) := r
          if !demoted.isEmpty then leftActiveRef.modify fun l => l ++ demoted.filter (!l.contains ·)
          pure (newState, resp)
      -- the registering node gets the current leader generation before it
      -- takes part (it is answered only after the install, bounded)
      if !gated then
        if let .NodeAdd serverName serverPort := event then
          if response matches .ServerError .. then pure () else
            (← nodeRegisteredHookRef.get) (FlareClusterState.toNodeKey serverName serverPort)
      -- Trace logging + register socket after first NodeAdd
      match event with
      | .Meta =>
        IO.eprintln s!"[TRACE] Event: Meta | CRD partitions={crd.spec.partitions} replicas={crd.spec.replicas} | State partitionSize={newState.partitionSize} | Returning partition-size {newState.partitionSize}"
      | .NodeAdd serverName serverPort =>
        let nodeKey := FlareClusterState.toNodeKey serverName serverPort
        match newState.lookupNode nodeKey with
        | some node =>
          if node.role == FlareRole.Master then
            let stateStr := if node.state == FlareState.Active then "Active" else if node.state == FlareState.Prepare then "Prepare" else "Other"
            IO.eprintln s!"[TRACE] Event: NodeAdd {nodeKey} | Result: Master P{node.partition} ({stateStr}) | Reason: partition needed master"
          else if node.role == FlareRole.Slave then
            IO.eprintln s!"[TRACE] Event: NodeAdd {nodeKey} | Result: Slave P{node.partition} (Prepare) | Reason: partition needed slave"
          else
            IO.eprintln s!"[TRACE] Event: NodeAdd {nodeKey} | Result: Proxy | Reason: all partitions full"
        | none => pure ()
      | .NodeState serverName serverPort _ =>
        let nodeKey := FlareClusterState.toNodeKey serverName serverPort
        match response with
        | .OK => IO.eprintln s!"[TRACE] Event: NodeState {nodeKey} | Result: Prepare->Active | Reason: reconstruction complete"
        | .ServerError msg => IO.eprintln s!"[TRACE] Event: NodeState {nodeKey} | Result: rejected | Reason: {msg}"
        | _ => pure ()
      | _ => pure ()
      -- Respond to the originating client
      let isAdd := match event with
        | .NodeAdd .. => true
        | _ => false
      let dropAdd ← if !isAdd then pure false else do
        match ← IO.getEnv "FLARE_TEST_DROP_FIRST_NODE_ADD" with
        | some v =>
          if v != "" && v != "0" then
            let already ← firstNodeAddDroppedRef.modifyGet fun d => (d, true)
            pure !already
          else pure false
        | none => pure false
      if dropAdd then
        IO.eprintln "[flare-operator] TEST SEAM: the first node add was applied and its connection closed unanswered (FLARE_TEST_DROP_FIRST_NODE_ADD)"
        running := false
      else
        -- the registering pod's serving label is off before flared (which
        -- listens as soon as this reply is applied) can be sent a client
        if let some t := hookTask then
          let mut waited := 0
          while waited < hookWaitMs && !(← IO.hasFinished t) do
            IO.sleep 10
            waited := waited + 10
        match response with
        | .CloseConnection =>
          running := false
        | _ =>
          let payload := serializeResponse response
          -- Log node list payloads to debug partition=-1 issue
          match event with
          | .NodeAdd .. | .NodeSync .. =>
            let preview := payload.take 500 |>.replace "\r\n" " | "
            IO.eprintln s!"[DEBUG] Sending response: {preview}"
          | _ => pure ()
          sendResponse sock payload

-- ===========================================================================
-- Server Entry Point
-- ===========================================================================

/-- Start the TCP server listening on the given port.
    Accepts connections in a loop and dispatches each to handleConnection
    via IO.asTask for concurrency. -/
def startServer (port : UInt16) (state : ServerState) : IO Unit := do
  let serverSocket ← Socket.new
  let addr := SocketAddress.v4 (SocketAddressV4.mk ⟨#v[0, 0, 0, 0]⟩ port)
  serverSocket.bind addr
  serverSocket.listen 128
  IO.eprintln s!"[flare-operator] TCP server listening on port {port}"
  let rec acceptLoop (fuel : Nat) : IO Unit := do
    match fuel with
    | 0 => return ()
    | fuel + 1 =>
      let promise ← serverSocket.accept
      let result ← IO.wait promise.result!
      match result with
      | .error e =>
        IO.eprintln s!"[flare-operator] accept error: {e}"
        acceptLoop fuel
      | .ok clientSocket =>
        let acceptedAt ← IO.monoMsNow
        -- Spawn handler on its own thread (.dedicated): on the shared task
        -- pool (~one worker per CPU) the accept loops of this, the health and
        -- the metrics servers block workers for good, and a `node add` sat
        -- unread ~1 s during the first pass after start — past flared's 1 s
        -- read timeout, so flared restarted and the first build lost its
        -- master (CI 41186795576, flare-bug-first-build-node-add-timeout)
        let _ ← IO.asTask (prio := .dedicated) do
          try
            let started ← IO.monoMsNow
            if started - acceptedAt ≥ 100 then
              IO.eprintln s!"[TcpServer] connection handler started {started - acceptedAt} ms after the accept"
            handleConnection clientSocket state acceptedAt
          catch e =>
            IO.eprintln s!"[flare-operator] connection error: {e}"
          -- handleConnection already unregisters on exit; no extra cleanup needed
          pure ()
          let shutdownPromise ← clientSocket.shutdown
          let _ ← IO.wait shutdownPromise.result!
        acceptLoop fuel
  acceptLoop 1000000

/-- Convenience: start server from raw IO.Ref (backward compatible with Main.lean). -/
def startServerFromRefs (port : UInt16) (stateRef : IO.Ref FlareClusterState)
    (crdRef : IO.Ref FlareClusterView) : IO Unit := do
  startServer port (ServerState.fromRefs stateRef crdRef)

end FlareOperator.Server

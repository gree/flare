/-
  flared::reload() keeps the read timeouts it started with.

  flared.cc applies connection_tcp::effective_read_timeout_ms (connections
  flared OPENS: in the k8s build 30 s unless net-read-timeout is set
  explicitly) and effective_accepted_read_timeout_ms (connections it
  ACCEPTS — clients: net_read_timeout, 600 s unless set) at startup AND in
  reload(). Before that fix reload() applied net_read_timeout
  unconditionally, so a SIGHUP (the operator sends one on every extra.conf
  change) turned 30 s into 600 s. Until 2026-11-11 the k8s build's 30 s also
  closed idle CLIENT connections, and behind a load balancer that forgets the
  half-closed flow a libmemcached close() then hung for its SO_LINGER:
  accepted connections are
  back at net_read_timeout. The rules have unit checks
  (test_connection_tcp.cc); these tests exercise reload() through the log
  lines and through behaviour: a client that sends half a command is
  disconnected by flared after the CLIENT timeout in force, measured from
  the client.

  A measurement that never sees the close (nc not exiting on a remote
  close, a timeout above the cap) reads as the cap and FAILS both the 30 s
  and the explicit-value checks — it cannot pass by not measuring.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup

namespace FlareOperator.E2E.Tests.ReadTimeoutReload

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.Kubectl

private def cfg : ClusterConfig := {
  name := "rto-reload"
  «namespace» := "flare-rto-reload"
  partitions := 1
  replicas := 1
  operatorName := "flare-operator"
  debugPod := "debug-rto-reload"
}

private def pod : String := s!"{cfg.name}-nodes-0"
private def explicitSec : Nat := 8
/-- spec.rocksdb.clientIdleTimeoutSeconds set through the FlareCluster -/
private def clientIdleSec : Nat := 12
/-- spec.rocksdb.maxConnection / backLog set through the FlareCluster (not the default) -/
private def maxConnectionSet : Nat := 4096
private def backLogSet : Nat := 1024
/-- Measurement cap: well above 30 s, far below the 600 s default. -/
private def capSec : Nat := 75

private def sh (cmd : String) : IO (Except String String) := do
  let out ← IO.Process.output { cmd := "sh", args := #["-c", cmd] }
  if out.exitCode == 0 then return .ok out.stdout else return .error out.stderr

/-- Seconds until flared closes a connection that sent `get k` without the
    line end; `capSec` when it was not seen closing.

    Runs INSIDE the flared pod (bash /dev/tcp; `cat` ends exactly at the
    server's close), detached, writing its result to a file that is polled
    with short execs: the E2E kubectl wrapper kills any call after 30 s
    (Kubectl.lean), and busybox nc in the debug pod did not report the
    close (CI 38099188121 / 38099186230: no measurement in either case,
    not even the 8 s one). -/
private def closeAfterPartialCommand (_ip : String) : IO (Option Nat) := do
  let inner := s!"exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort}; printf \"get k\" >&3; s=$(date +%s); timeout {capSec} cat <&3 >/dev/null; echo $(( $(date +%s) - s )) > /tmp/rto.out"
  let start := s!"rm -f /tmp/rto.out; setsid -f bash -c '{inner}' </dev/null >/dev/null 2>&1; echo started"
  match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "bash", "-c", start] with
  | .error e =>
    IO.eprintln s!"# measurement could not start: {e}"
    return none
  | .ok _ => pure ()
  for _ in [0:(capSec + 20) / 2] do
    IO.sleep 2000
    match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "cat", "/tmp/rto.out"] with
    | .ok out =>
      if let some n := out.trim.toNat? then return some n
    | .error _ => pure ()
  return none

/-- W, flared's master-wait-msec default: a request whose rest does not arrive
    within W of its first byte ends with `SERVER_ERROR request timeout` and the
    close (spec 14b/14c), whatever the idle timeout. -/
private def wSec : Nat := 20

/-- Seconds until flared closes a connection that sent `send` (no line end, or
    nothing at all), and what it answered first (the reply read to the close);
    none when no measurement came back. Same in-pod method as
    `closeAfterPartialCommand`. -/
private def closeAfterSending (send : String) : IO (Option (Nat × String)) := do
  let inner := s!"exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort}; printf \"{send}\" >&3; s=$(date +%s); timeout {capSec} cat <&3 > /tmp/rto.reply; echo $(( $(date +%s) - s )) > /tmp/rto.out"
  let start := s!"rm -f /tmp/rto.out /tmp/rto.reply; setsid -f bash -c '{inner}' </dev/null >/dev/null 2>&1; echo started"
  match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "bash", "-c", start] with
  | .error e =>
    IO.eprintln s!"# measurement could not start: {e}"
    return none
  | .ok _ => pure ()
  for _ in [0:(capSec + 20) / 2] do
    IO.sleep 2000
    match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "cat", "/tmp/rto.out"] with
    | .ok out =>
      if let some n := out.trim.toNat? then
        let reply ← match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "cat", "/tmp/rto.reply"] with
          | .ok r => pure r.trim
          | .error _ => pure ""
        return some (n, reply)
    | .error _ => pure ()
  return none

/-- `<label> N ms` lines flared printed (one per start / reload). -/
private def msLines (label : String) (log : String) : List Nat :=
  (log.splitOn "\n").filterMap fun l =>
    if !containsSubstr l label then none
    else
      let rest := (l.splitOn label).getLast!.trim
      (rest.takeWhile Char.isDigit).toNat?

/-- `read timeout: N ms` lines: the connections flared opens. -/
private def readTimeoutLines (log : String) : List Nat := msLines "read timeout:" log

/-- `client idle timeout: N ms` lines: the connections flared accepts. -/
private def clientIdleLines (log : String) : List Nat := msLines "client idle timeout:" log

private def hup : IO (Except String String) :=
  kubectl ["exec", pod, "-n", cfg.«namespace», "--", "kill", "-HUP", "1"]

/-- SIGHUP flared and wait for the reload's `read timeout:` line. -/
private def reloadAndRead : IO (Except String Nat) := do
  let before := (readTimeoutLines (← kubectlLogs pod cfg.«namespace» 5000)).length
  match ← hup with
  | .error e => return .error s!"SIGHUP failed: {e}"
  | .ok _ => pure ()
  let mut got : Option Nat := none
  for _ in [0:30] do
    let ls := readTimeoutLines (← kubectlLogs pod cfg.«namespace» 5000)
    if ls.length > before then
      got := ls.getLast?
      break
    IO.sleep 1000
  match got with
  | none => return .error "flared printed no 'read timeout:' line after the SIGHUP: reload() did not run (or its log is gone)"
  | some ms => return .ok ms

private def mountedConf : IO String := do
  match ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "cat", "/etc/flared/extra.conf"] with
  | .ok s => return s
  | .error _ => return ""

def suite : TestSuite := {
  name := "read-timeout-reload"
  setup := do
    cleanupCluster cfg
    deployCluster cfg
    let stable ← waitForStable cfg 50
    if !stable then
      IO.eprintln "# WARNING: cluster did not stabilize during setup"
  teardown := cleanupCluster cfg
  onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
  tests := [
    { name := "k8s build, net-read-timeout unset: opened connections 30 s, accepted (client) connections 600 s, and a SIGHUP reload keeps both — an idle client is NOT dropped at 30 s; a half-sent command ends at W (20 s) with SERVER_ERROR request timeout (spec 14b/14c)"
      run := do
        match ← getPodIp pod cfg.«namespace» with
        | none => return .fail s!"no IP for {pod}"
        | some ip =>
          if containsSubstr (← mountedConf) "net-read-timeout" then
            return .fail "precondition: extra.conf already sets net-read-timeout"
          let log0 ← kubectlLogs pod cfg.«namespace» 5000
          IO.eprintln s!"# read timeout lines so far: {readTimeoutLines log0}; client idle: {clientIdleLines log0}"
          -- an IDLE accepted connection (no byte sent) is what the client idle
          -- timeout (600 s) governs; a half-sent command is a request, bounded
          -- by W from its first byte (spec 14b) — it no longer measures the
          -- idle timeout (full matrix 49689041819: it closed at 20 s)
          let t0 ← closeAfterSending ""
          IO.eprintln s!"# before the reload: an idle client closed after {t0.map (·.1)} s (cap {capSec} = still open)"
          match ← reloadAndRead with
          | .error e => return .fail e
          | .ok ms =>
            IO.eprintln s!"# reload printed read timeout {ms} ms"
            let client := (clientIdleLines (← kubectlLogs pod cfg.«namespace» 5000)).getLast?
            IO.eprintln s!"# reload printed client idle timeout {client} ms"
            let t1 ← closeAfterSending ""
            IO.eprintln s!"# after the reload: an idle client closed after {t1.map (·.1)} s (cap {capSec} = still open)"
            let h ← closeAfterSending "get k"
            IO.eprintln s!"# after the reload: a half-sent command closed after {h.map (·.1)} s, answered {h.map (·.2)}"
            if ms != 30000 then return .fail s!"reload() set the read timeout of opened connections to {ms} ms, expected 30000"
            if client != some 600000 then return .fail s!"reload() printed client idle timeout {client} ms, expected 600000"
            match t0, t1, h with
            | some (a, _), some (b, _), some (c, reply) =>
              if a + 1 < capSec then return .fail s!"before the reload an idle client was dropped after {a} s, expected still open at the {capSec} s cap (client idle timeout 600 s)"
              if b + 1 < capSec then return .fail s!"after the reload an idle client was dropped after {b} s, expected still open at the {capSec} s cap (client idle timeout 600 s)"
              if c + 2 < wSec || c > wSec + 3 then return .fail s!"a half-sent command was closed after {c} s, expected at W = {wSec} s from its first byte (spec 14b)"
              if !containsSubstr reply "SERVER_ERROR request timeout" then return .fail s!"a half-sent command was closed without SERVER_ERROR request timeout (spec 14c): {reply.take 200}"
              return .pass
            | _, _, _ => return .fail s!"could not measure from the debug pod: {t0} / {t1} / {h}" },

    { name := s!"spec.rocksdb.clientIdleTimeoutSeconds = {clientIdleSec}: the operator writes client-idle-timeout, a reload closes an idle client after it while the opened connections keep 30 s; removing it goes back to 600 s"
      run := do
        match ← getPodIp pod cfg.«namespace» with
        | none => return .fail s!"no IP for {pod}"
        | some ip =>
          -- flushAllEnabled (its default, true) stays set while the knob is
          -- removed: the operator leaves extra.conf alone once spec.rocksdb
          -- is empty (hand-edited keys), as the chart never leaves it (E2E
          -- 43172827217: the removal never reached the file)
          let patch := fun (rocksdb : String) =>
            kubectl ["patch", "flarecluster", cfg.name, "-n", cfg.«namespace», "--type", "merge",
              "-p", s!"\{\"spec\":\{\"rocksdb\":{rocksdb}}}"]
          match ← patch s!"\{\"clientIdleTimeoutSeconds\":{clientIdleSec},\"flushAllEnabled\":true}" with
          | .error e => return .fail s!"could not set clientIdleTimeoutSeconds: {e}"
          | .ok _ => pure ()
          let mounted ← waitForCondition "the mounted extra.conf carries client-idle-timeout" 180 do
            return containsSubstr (← mountedConf) s!"client-idle-timeout = {clientIdleSec}"
          if !mounted then return .fail "the operator never wrote client-idle-timeout into the pod's extra.conf"
          match ← reloadAndRead with
          | .error e => return .fail e
          | .ok ms =>
            let client := (clientIdleLines (← kubectlLogs pod cfg.«namespace» 5000)).getLast?
            -- an idle client (no byte sent): the client idle timeout itself, not W
            let t := (← closeAfterSending "").map (·.1)
            IO.eprintln s!"# set: read timeout {ms} ms, client idle {client} ms; an idle client dropped after {t} s"
            if ms != 30000 then return .fail s!"client-idle-timeout changed the opened connections' read timeout to {ms} ms, expected 30000"
            if client != some (clientIdleSec * 1000) then return .fail s!"the reload printed client idle timeout {client} ms, expected {clientIdleSec * 1000}"
            match t with
            | some a =>
              if !(a + 3 ≥ clientIdleSec && a ≤ clientIdleSec + 7) then
                return .fail s!"an idle client was dropped after {a} s, expected about {clientIdleSec}"
            | none => return .fail "could not measure from the debug pod"
            match ← patch "{\"clientIdleTimeoutSeconds\":null}" with
            | .error e => return .fail s!"could not remove clientIdleTimeoutSeconds: {e}"
            | .ok _ => pure ()
            let gone ← waitForCondition "the mounted extra.conf no longer carries client-idle-timeout" 180 do
              return !containsSubstr (← mountedConf) "client-idle-timeout"
            if !gone then return .fail "client-idle-timeout stayed in the pod's extra.conf after it was removed from the spec"
            match ← reloadAndRead with
            | .error e => return .fail e
            | .ok ms2 =>
              let client2 := (clientIdleLines (← kubectlLogs pod cfg.«namespace» 5000)).getLast?
              IO.eprintln s!"# removed: read timeout {ms2} ms, client idle {client2} ms"
              if client2 != some 600000 then return .fail s!"after removing it the reload printed client idle timeout {client2} ms, expected 600000"
              -- spec.rocksdb empty again: the next test hand-edits extra.conf,
              -- which the operator then leaves alone
              discard <| patch "{\"flushAllEnabled\":null}"
              return .pass },

    { name := s!"spec.rocksdb.maxConnection = {maxConnectionSet}, backLog = {backLogSet}: the operator writes max-connection and back-log, a reload applies max_connection (log and stats), no pod restarts; removing them drops the lines"
      run := do
        let restartsBefore := (← kubectl ["get", "pod", pod, "-n", cfg.«namespace», "-o", "jsonpath={.status.containerStatuses[0].restartCount}"]).toOption
        let patch := fun (rocksdb : String) =>
          kubectl ["patch", "flarecluster", cfg.name, "-n", cfg.«namespace», "--type", "merge",
            "-p", s!"\{\"spec\":\{\"rocksdb\":{rocksdb}}}"]
        match ← patch s!"\{\"maxConnection\":{maxConnectionSet},\"backLog\":{backLogSet},\"flushAllEnabled\":true}" with
        | .error e => return .fail s!"could not set maxConnection / backLog: {e}"
        | .ok _ => pure ()
        let mounted ← waitForCondition "the mounted extra.conf carries max-connection and back-log" 180 do
          let c ← mountedConf
          return containsSubstr c s!"max-connection = {maxConnectionSet}" && containsSubstr c s!"back-log = {backLogSet}"
        if !mounted then return .fail "the operator never wrote max-connection / back-log into the pod's extra.conf"
        match ← reloadAndRead with
        | .error e => return .fail e
        | .ok _ => pure ()
        let log ← kubectlLogs pod cfg.«namespace» 5000
        let applied := (log.splitOn "\n").filter fun l =>
          containsSubstr l "max_connection:" && containsSubstr l s!"-> {maxConnectionSet}"
        IO.eprintln s!"# reload lines: {applied}"
        if applied.isEmpty then return .fail s!"the reload did not print 'max_connection: A -> {maxConnectionSet}'"
        -- the limit a node reports and the refusals it counted
        let stats ← kubectl ["exec", pod, "-n", cfg.«namespace», "--", "bash", "-c",
          s!"exec 3<>/dev/tcp/127.0.0.1/{cfg.flarePort}; printf 'stats\\r\\nquit\\r\\n' >&3; timeout 5 tr -d '\\r' <&3"]
        match stats with
        | .error e => return .fail s!"could not read stats: {e}"
        | .ok out =>
          if !containsSubstr out s!"STAT max_connection {maxConnectionSet}" then
            return .fail s!"stats does not report max_connection {maxConnectionSet}: {out.take 400}"
          if !containsSubstr out "STAT connections_refused 0" then
            return .fail s!"stats does not report connections_refused 0: {out.take 400}"
        let restartsAfter := (← kubectl ["get", "pod", pod, "-n", cfg.«namespace», "-o", "jsonpath={.status.containerStatuses[0].restartCount}"]).toOption
        if restartsBefore != restartsAfter then
          return .fail s!"the container restarted ({restartsBefore} -> {restartsAfter}): maxConnection must apply by SIGHUP"
        match ← patch "{\"maxConnection\":null,\"backLog\":null,\"flushAllEnabled\":true}" with
        | .error e => return .fail s!"could not remove maxConnection / backLog: {e}"
        | .ok _ => pure ()
        let gone ← waitForCondition "the mounted extra.conf no longer carries max-connection / back-log" 180 do
          let c ← mountedConf
          return !containsSubstr c "max-connection" && !containsSubstr c "back-log"
        if !gone then return .fail "max-connection / back-log stayed in the pod's extra.conf after they were removed from the spec"
        discard <| patch "{\"flushAllEnabled\":null}"
        -- the input contract: the CRD accepts the bounds and refuses values beyond them (flared reads both as a
        -- C int; maxConnection is bounded by the fd and memory budget, backLog by the largest somaxconn)
        for (field, bad) in [("maxConnection", 32769), ("backLog", 65536), ("maxConnection", 0), ("backLog", 2147483648)] do
          match ← patch s!"\{\"{field}\":{bad}}" with
          | .ok _ =>
            discard <| patch s!"\{\"{field}\":null}"
            return .fail s!"the CRD accepted {field} = {bad} (outside its bounds)"
          | .error _ => pure ()
        for (field, edge) in [("maxConnection", 32768), ("backLog", 65535)] do
          match ← patch s!"\{\"{field}\":{edge}}" with
          | .error e => return .fail s!"the CRD refused {field} = {edge} (its upper bound): {e}"
          | .ok _ => discard <| patch s!"\{\"{field}\":null}"
        return .pass },

    { name := "spec.rocksdb.threadPoolSize / proxyConcurrency / mutexSlot: the CRD accepts the maximum (1024 / 16 / 1048576) and refuses maximum + 1, 0 and an int32-sized value (mutexSlot sizes an array at flared's start)"
      run := do
        let patch := fun (rocksdb : String) =>
          kubectl ["patch", "flarecluster", cfg.name, "-n", cfg.«namespace», "--type", "merge",
            "-p", s!"\{\"spec\":\{\"rocksdb\":{rocksdb}}}"]
        -- refused: beyond the maximum, zero, and values that would size a table or keep threads without bound
        for (field, bad) in [("threadPoolSize", 1025), ("proxyConcurrency", 17), ("mutexSlot", 1048577),
                             ("threadPoolSize", 0), ("proxyConcurrency", 0), ("mutexSlot", 0),
                             ("threadPoolSize", 2147483647), ("proxyConcurrency", 2147483647),
                             ("mutexSlot", 2147483647), ("mutexSlot", 2147483648)] do
          match ← patch s!"\{\"{field}\":{bad}}" with
          | .ok _ =>
            discard <| patch s!"\{\"{field}\":null}"
            return .fail s!"the CRD accepted {field} = {bad} (outside its bounds)"
          | .error _ => pure ()
        -- accepted: the maximum; flushAllEnabled keeps spec.rocksdb non-empty so the operator rewrites
        -- extra.conf when the field is removed again (it leaves the file alone once spec.rocksdb is empty)
        for (field, key, edge) in [("threadPoolSize", "thread-pool-size", 1024), ("proxyConcurrency", "proxy-concurrency", 16),
                                   ("mutexSlot", "mutex-slot", 1048576)] do
          match ← patch s!"\{\"{field}\":{edge},\"flushAllEnabled\":true}" with
          | .error e => return .fail s!"the CRD refused {field} = {edge} (its upper bound): {e}"
          | .ok _ => pure ()
          let there ← waitForCondition s!"the mounted extra.conf carries {key} = {edge}" 180 do
            return containsSubstr (← mountedConf) s!"{key} = {edge}"
          if !there then return .fail s!"the operator never wrote {key} = {edge} into the pod's extra.conf"
          match ← patch s!"\{\"{field}\":null}" with
          | .error e => return .fail s!"could not remove {field}: {e}"
          | .ok _ => pure ()
          let gone ← waitForCondition s!"the mounted extra.conf no longer carries {key}" 180 do
            return !containsSubstr (← mountedConf) key
          if !gone then return .fail s!"{key} stayed in the pod's extra.conf after it was removed from the spec"
        discard <| patch "{\"flushAllEnabled\":null}"
        return .pass },

    { name := s!"net-read-timeout = {explicitSec} set explicitly: a SIGHUP reload applies it, and a second reload with the file unchanged keeps it (measured)"
      run := do
        match ← getPodIp pod cfg.«namespace» with
        | none => return .fail s!"no IP for {pod}"
        | some ip =>
          let cm := s!"{cfg.name}-config"
          let edit := s!"kubectl get configmap {cm} -n {cfg.«namespace»} -o jsonpath='\{.data.extra\\.conf}' > /tmp/rto-extra.conf && printf '\\nnet-read-timeout = {explicitSec}\\n' >> /tmp/rto-extra.conf && kubectl create configmap {cm} -n {cfg.«namespace»} --from-file=extra.conf=/tmp/rto-extra.conf --dry-run=client -o yaml | kubectl apply -f -"
          match ← sh edit with
          | .error e => return .fail s!"could not add net-read-timeout to {cm}: {e}"
          | .ok _ => pure ()
          -- the previous test's last spec change (spec.rocksdb emptied) may
          -- reach the operator after this edit: while spec.rocksdb was still
          -- set it rewrites the file and drops the hand-added line (E2E
          -- 43180140120). Once spec.rocksdb is empty it leaves the file, so
          -- the line is added again while it is missing.
          let mounted ← waitForCondition "the mounted extra.conf carries net-read-timeout" 180 do
            let inMap ← sh s!"kubectl get configmap {cm} -n {cfg.«namespace»} -o jsonpath='\{.data.extra\\.conf}'"
            if !(match inMap with | .ok t => containsSubstr t s!"net-read-timeout = {explicitSec}" | .error _ => true) then
              discard <| sh edit
            return containsSubstr (← mountedConf) s!"net-read-timeout = {explicitSec}"
          if !mounted then return .fail "the ConfigMap change never reached the pod's extra.conf"
          match ← reloadAndRead with
          | .error e => return .fail e
          | .ok ms1 =>
            let t1 ← closeAfterPartialCommand ip
            IO.eprintln s!"# first reload: {ms1} ms; dropped after {t1} s"
            if ms1 != explicitSec * 1000 then return .fail s!"the first reload set {ms1} ms, expected {explicitSec * 1000}"
            if !containsSubstr (← mountedConf) s!"net-read-timeout = {explicitSec}" then
              return .fail "extra.conf lost the line before the second reload (rewritten by the operator?) — the second reload would not test retention"
            match ← reloadAndRead with
            | .error e => return .fail e
            | .ok ms2 =>
              let t2 ← closeAfterPartialCommand ip
              IO.eprintln s!"# second reload: {ms2} ms; dropped after {t2} s"
              if ms2 != explicitSec * 1000 then return .fail s!"the second reload set {ms2} ms, expected {explicitSec * 1000} kept"
              match t1, t2 with
              | some a, some b =>
                let ok := fun (x : Nat) => x + 3 ≥ explicitSec && x ≤ explicitSec + 7
                if !ok a then return .fail s!"after the first reload dropped after {a} s, expected about {explicitSec}"
                if !ok b then return .fail s!"after the second reload dropped after {b} s, expected about {explicitSec}"
                return .pass
              | _, _ => return .fail s!"could not measure from the debug pod: {t1} / {t2}" }
  ]
}

end FlareOperator.E2E.Tests.ReadTimeoutReload

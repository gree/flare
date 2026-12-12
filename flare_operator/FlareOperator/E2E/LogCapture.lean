/-
  E2E/LogCapture.lean - a time-ordered record of every pod's log while a test runs.

  Why: topology-authority test 8 failed once in CI (48990037068) and the
  artifact held only the FINAL pods' logs, so a fence line the observation
  missed could not be told from a pass that did not fence. While a capture
  runs:
    * every container of every pod in the namespace is followed with
      `kubectl logs -f --timestamps` into `<dir>/<pod>.<container>.r<restartCount>.log`
      — one file per container GENERATION, so a restart starts a new file and
      a replaced pod (new name) gets its own;
    * on seeing a restart, the previous container's log is also saved with
      `--previous` (`….r<n>.previous.log`), the safety net if the follow was
      cut at the exit;
    * `timeline.log` gets, with a timestamp, the lease (holderIdentity,
      renewTime, leaseTransitions), the operator pod and its restartCount
      once a second, and the test's own marks (`mark`).
  All files are under $FLARE_E2E_LOG_DIR/<ns>/<label>/ (uploaded with the CI
  results), or /tmp/flare-e2e-logs when the variable is not set.
-/
import FlareOperator.Kubectl
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.AuthorityTimeline

namespace FlareOperator.E2E.LogCapture

open FlareOperator.Kubectl
open FlareOperator.E2E.Helpers

structure Capture where
  dir : String
  ns : String
  leaseName : String
  operatorName : String
  stop : IO.Ref Bool
  followers : IO.Ref (List (String × IO.Process.Child ⟨.null, .null, .null⟩))
  seenGen : IO.Ref (List (String × Nat))
  task : IO.Ref (Option (Task (Except IO.Error Unit)))

/-- RFC 3339 UTC with nanoseconds, the form `kubectl logs --timestamps` uses. -/
def nowStamp : IO String := do
  let out ← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%S.%NZ"] }
  return out.stdout.trim

private def appendLine (path line : String) : IO Unit := do
  try
    let h ← IO.FS.Handle.mk path .append
    h.putStrLn line
    h.flush
  catch _ => pure ()

private def fileSize (path : String) : IO Nat := do
  try return (← System.FilePath.metadata path).byteSize.toNat catch _ => return 0

/-- Append `text` to the timeline with the current timestamp. -/
def Capture.mark (c : Capture) (text : String) : IO Unit := do
  appendLine s!"{c.dir}/timeline.log" s!"{← nowStamp} MARK {text}"

/-- One timeline line: the lease and the operator pod / restart count. -/
def Capture.snapshot (c : Capture) (tag : String) : IO Unit := do
  let lease ← match ← kubectl ["get", "lease", c.leaseName, "-n", c.ns, "-o",
      "jsonpath=holder={.spec.holderIdentity} renew={.spec.renewTime} transitions={.spec.leaseTransitions}"] with
    | .ok o => pure o.trim
    | .error _ => pure "lease absent"
  let op ← match ← kubectl ["get", "pods", "-n", c.ns, "-l", s!"app={c.operatorName}", "-o",
      "jsonpath={range .items[*]}{.metadata.name}:restarts={.status.containerStatuses[0].restartCount},{end}"] with
    | .ok o => pure o.trim
    | .error _ => pure "operator pod unreadable"
  appendLine s!"{c.dir}/timeline.log" s!"{← nowStamp} {tag} lease[{lease}] operator[{op}]"

private def follow (c : Capture) (pod ctr : String) (gen : Nat) : IO Unit := do
  let key := s!"{pod}.{ctr}.r{gen}"
  let file := s!"{c.dir}/{key}.log"
  let cmd := s!"exec kubectl logs -f --timestamps --tail=-1 -n {c.ns} {pod} -c {ctr} >> '{file}' 2>&1"
  try
    let child ← IO.Process.spawn { cmd := "sh", args := #["-c", cmd], stdin := .null, stdout := .null, stderr := .null }
    c.followers.modify ((key, child) :: ·)
  catch _ => pure ()

private def sweep (c : Capture) : IO Unit := do
  match ← kubectl ["get", "pods", "-n", c.ns, "-o",
      "jsonpath={range .items[*]}{.metadata.name}{range .status.containerStatuses[*]} {.name}={.restartCount}{end}{\"\\n\"}{end}"] with
  | .error _ => pure ()
  | .ok out =>
    for line in out.splitOn "\n" do
      match (line.trim.splitOn " ").filter (· != "") with
      | pod :: ctrs =>
        for cg in ctrs do
          match cg.splitOn "=" with
          | [ctr, g] =>
            let some gen := g.toNat? | pure ()
            let key := s!"{pod}.{ctr}.r{gen}"
            let running := (← c.followers.get).find? (·.1 == key)
            -- not followed yet, or the follow ended without writing anything
            -- (the container was not started yet): (re)start it
            let start ← match running with
              | none => pure true
              | some (_, ch) =>
                match ← (try ch.tryWait catch _ => pure none) with
                | some code => pure (code != 0 && (← fileSize s!"{c.dir}/{key}.log") == 0)
                | none => pure false
            if start then
              c.followers.modify (·.filter (·.1 != key))
              follow c pod ctr gen
            -- a restart seen: keep the previous container's own log too
            if gen > 0 && !((← c.seenGen.get).contains (s!"{pod}.{ctr}", gen)) then
              c.seenGen.modify ((s!"{pod}.{ctr}", gen) :: ·)
              match ← kubectl ["logs", "-n", c.ns, pod, "-c", ctr, "--previous", "--timestamps", "--tail=-1"] with
              | .ok prev => if !prev.isEmpty then
                  IO.FS.writeFile s!"{c.dir}/{pod}.{ctr}.r{gen - 1}.previous.log" prev
              | .error _ => pure ()
              c.mark s!"restart seen: {pod}/{ctr} restartCount={gen}"
          | _ => pure ()
      | [] => pure ()

/-- Start capturing the namespace. Errors never fail the test. -/
def start (ns leaseName operatorName label : String) : IO Capture := do
  let root := (← IO.getEnv "FLARE_E2E_LOG_DIR").getD "/tmp/flare-e2e-logs"
  let dir := s!"{root}/{ns}/{label}"
  discard <| IO.Process.output { cmd := "mkdir", args := #["-p", dir] }
  let stop ← IO.mkRef false
  let followers ← IO.mkRef []
  let seenGen ← IO.mkRef []
  let task ← IO.mkRef none
  let c : Capture := { dir, ns, leaseName, operatorName, stop, followers, seenGen, task }
  c.mark "capture started"
  let t ← IO.asTask (prio := .dedicated) do
    while !(← c.stop.get) do
      try sweep c catch e => appendLine s!"{c.dir}/timeline.log" s!"{← nowStamp} capture error: {e}"
      try c.snapshot "tick" catch _ => pure ()
      IO.sleep 1000
  c.task.set (some t)
  return c

/-- Stop capturing: let the followers drain, then end them. -/
def Capture.finish (c : Capture) : IO Unit := do
  try
    c.mark "capture stopping"
    c.stop.set true
    if let some t ← c.task.get then discard <| IO.wait t
    IO.sleep 2000
    for (_, ch) in ← c.followers.get do
      try ch.kill catch _ => pure ()
    IO.eprintln s!"# captured log streams saved under {c.dir}"
  catch _ => pure ()

/-- The captured files as `(tag, text)` — per container generation the
    larger of the follow and the `--previous` copy — plus the timeline. -/
def Capture.sources (c : Capture) : IO (List (String × String)) := do
  let entries ← try System.FilePath.readDir c.dir catch _ => pure #[]
  let names := entries.toList.map (·.fileName) |>.filter (·.endsWith ".log")
  let mut out : List (String × String) := []
  for n in names do
    if n == "timeline.log" then
      out := out ++ [("timeline", ← IO.FS.readFile s!"{c.dir}/{n}")]
    else if n.endsWith ".previous.log" then
      let base := n.dropRight ".previous.log".length ++ ".log"
      if (← fileSize s!"{c.dir}/{n}") > (← fileSize s!"{c.dir}/{base}") then
        out := out ++ [(base.dropRight 4, ← IO.FS.readFile s!"{c.dir}/{n}")]
    else
      let prev := s!"{c.dir}/{n.dropRight 4}.previous.log"
      if (← fileSize prev) <= (← fileSize s!"{c.dir}/{n}") then
        out := out ++ [(n.dropRight 4, ← IO.FS.readFile s!"{c.dir}/{n}")]
  return out

/-- All operator-container text captured so far (the whole stream, not a tail). -/
def Capture.operatorText (c : Capture) : IO String := do
  let srcs ← c.sources
  return String.intercalate "\n" ((srcs.filter fun (t, _) => t.startsWith c.operatorName).map (·.2))

/-- Print the timeline around `pivot` (operator lines, restarts, lease
    snapshots; flared lines are left to the files) into the test output. -/
def Capture.printExcerpt (c : Capture) (pivot : String) (secs : Nat := 20) : IO Unit := do
  let srcs ← c.sources
  let keep := srcs.filter fun (t, _) => t == "timeline" || t.startsWith c.operatorName
  let merged := AuthorityTimeline.merge keep
  IO.eprintln s!"# === timeline ±{secs}s around {pivot} (operator, restarts, lease; full streams in {c.dir}) ==="
  for l in AuthorityTimeline.excerpt merged pivot secs do
    IO.eprintln s!"# {l}"

/-- What the operator stream shows about the held pass (see AuthorityTimeline.verdict). -/
def Capture.verdict (c : Capture) (held : Nat) : IO String := do
  let srcs ← c.sources
  let op := AuthorityTimeline.merge (srcs.filter fun (t, _) => t.startsWith c.operatorName)
  return AuthorityTimeline.verdict op held


/-- The held pass's fence line is at or after its release in the captured
    operator stream (`none`: the release line was not captured). -/
def Capture.fenceAfterRelease (c : Capture) (held : Nat) : IO (Option Bool) := do
  let srcs ← c.sources
  let op := AuthorityTimeline.merge (srcs.filter fun (t, _) => t.startsWith c.operatorName)
  return AuthorityTimeline.fenceAfterRelease op held


end FlareOperator.E2E.LogCapture

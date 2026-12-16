/-
  AbsentWindow.lean — the master-absent window of each handover, read from
  the operator's log (pure: the E2E suite and the unit tests both use it).

  The operator logs, per partition p:
    "HANDOVER p<p> master-absent window opens: V1 publish begins (since start N ms)"
    "HANDOVER p<p> master-absent window closes: V2 published and confirmed (since start N ms; ...)"
    "HANDOVER p<p> master-absent window closes: rollback published and confirmed (since start N ms; ...)"
    "HANDOVER p<p> master-absent window closes: rollback published and confirmed (resumed: ...)"
  The last one is logged by the pass that resumed the handover from its
  ledger after the one that published V1' was interrupted (lease lost, API
  failure): once per window (the ledger keeps whether it was logged). It has
  no `since start` (another process's clock): the window counts as closed,
  its length is not measured.
  A V2 publication that was not confirmed in its own tick has no V2 close
  line: the window then closes at the handover's `promoting -> done` line.
  Every open is paired with the next close of the same partition; a phase
  line (`-> aborted`, `-> rollingBack`) never closes or drops a window: the
  rollback map is published, and confirmed by every pod, only after it.
  An abort whose rollback map V1' the operator refused (the old master's pod is
  terminating, d32a0896: "HANDOVER p<p>: the old master ... is TERMINATING: no
  rollback map V1'") leaves the partition without a master: the next open of
  that partition, in the same handover (its `since start` does not go back), is
  the same absence continuing, not a window that never closed. The window then
  runs from the first V1 to the V2 that ends it (49157361011 S8: 4313 ms for the
  second open, 17136 ms for the absence the writers saw).
-/
import FlareOperator.E2E.Helpers

namespace FlareOperator.E2E.AbsentWindow

open FlareOperator.E2E.Helpers

/-- How a window ended. -/
inductive CloseKind where
  | v2 | rollback | done
  /-- a rollback window closed by a pass that did not open it (the lease or
      the API was lost after V1' was published): the close line has no
      duration, the open line is in the log of the earlier pass -/
  | rollbackResumed
  deriving BEq, Repr

structure Window where
  partition : String
  ms : Nat
  kind : CloseKind
  deriving BEq, Repr

structure Scan where
  /-- the closed windows, in the order of their closing lines -/
  windows : List Window := []
  /-- windows that opened and never closed (partition, since start of the open line) -/
  unclosed : List (String × Nat) := []
  /-- `opens` lines seen -/
  opened : Nat := 0
  /-- explicit close lines with no open before them -/
  strayCloses : Nat := 0
  deriving BEq, Repr

def Scan.ms (s : Scan) : List Nat := s.windows.map (·.ms)

private def sinceOf (l : String) : Option Nat :=
  match l.splitOn "(since start " with
  | _ :: r :: _ => (r.splitOn " ms").head?.bind String.toNat?
  | _ => none

def partOf (l : String) : Option String :=
  match l.splitOn "HANDOVER p" with
  | _ :: r :: _ => (r.splitOn " ").head?
  | _ => none

def closeKindOf (l : String) : Option CloseKind :=
  if containsSubstr l "master-absent window closes: V2 published and confirmed" then some .v2
  else if containsSubstr l "master-absent window closes: rollback published and confirmed" then some .rollback
  else if containsSubstr l " promoting -> done after " then some .done
  else none

/-- The windows of an operator log. -/
def scan (log : String) : Scan := Id.run do
  let mut starts : List (String × Nat) := []
  let mut refused : List String := []
  let mut r : Scan := {}
  for l in log.splitOn "\n" do
    match partOf l, sinceOf l with
    | some p, none =>
      if containsSubstr l "is TERMINATING: no rollback map V1'" then
        refused := (p.takeWhile Char.isDigit) :: refused
      else if containsSubstr l "master-absent window closes: rollback published and confirmed (resumed" then
        match starts.lookup p with
        | some _ =>
          r := { r with windows := r.windows ++ [{ partition := p, ms := 0, kind := .rollbackResumed }] }
          starts := starts.filter (·.1 != p)
        | none => r := { r with strayCloses := r.strayCloses + 1 }
    | some p, some t =>
      if containsSubstr l "master-absent window opens: V1 publish begins" then
        -- an open while one is still open: the earlier one never closed, unless the operator refused V1' in between (the
        -- partition had no master all the time: one window, from the first V1)
        match starts.lookup p with
        | some t0 =>
          if refused.contains p && t >= t0 then
            starts := (p, t0) :: starts.filter (·.1 != p)
          else
            r := { r with unclosed := r.unclosed ++ [(p, t0)], opened := r.opened + 1 }
            starts := (p, t) :: starts.filter (·.1 != p)
        | none =>
          starts := (p, t) :: starts.filter (·.1 != p)
          r := { r with opened := r.opened + 1 }
        refused := refused.filter (· != p)
      else
        match closeKindOf l with
        | some k =>
          match starts.lookup p with
          | some t0 =>
            r := { r with windows := r.windows ++ [{ partition := p, ms := t - t0, kind := k }] }
            starts := starts.filter (·.1 != p)
            refused := refused.filter (· != p)
          | none =>
            -- the `promoting -> done` line after an explicit V2 close is no stray
            if k != .done then r := { r with strayCloses := r.strayCloses + 1 }
        | none => pure ()
    | _, _ => pure ()
  return { r with unclosed := r.unclosed ++ starts.reverse }

/-- The wall-clock span of each window, from a log read with timestamps
    (`kubectl logs --timestamps`: every line starts with an RFC 3339 stamp).
    `(open stamp, close stamp)`; a window that never closed has `none` (it
    lasts to the end of the log). Same pairing as `scan`: an open is closed
    by the next close line (V2, rollback, or the `promoting -> done` line) of
    its partition; a resumed rollback close counts as a close too. -/
def stampSpans (log : String) : List (String × Option String) := Id.run do
  let mut starts : List (String × String) := []
  let mut out : List (String × Option String) := []
  for raw in log.splitOn "\n" do
    let ws := raw.splitOn " "
    let stamp := ws.headD ""
    let l := " ".intercalate ws.tail
    match partOf l with
    | none => pure ()
    | some p =>
      if containsSubstr l "master-absent window opens: V1 publish begins" then
        match starts.lookup p with
        | some t0 => out := out ++ [(t0, none)]
        | none => pure ()
        starts := (p, stamp) :: starts.filter (·.1 != p)
      else if (closeKindOf l).isSome
          || containsSubstr l "master-absent window closes: rollback published and confirmed (resumed" then
        match starts.lookup p with
        | some t0 =>
          out := out ++ [(t0, some stamp)]
          starts := starts.filter (·.1 != p)
        | none => pure ()
  return out ++ (starts.reverse.map fun (_, t) => (t, none))

/-- Every window as a report line part. -/
def Scan.describe (s : Scan) : String :=
  let kind := fun (k : CloseKind) => match k with
    | .v2 => "V2" | .rollback => "rollback" | .done => "done" | .rollbackResumed => "rollback, resumed: length not measured"
  let ws := s.windows.map fun w => s!"p{w.partition} {w.ms} ms ({kind w.kind})"
  let us := s.unclosed.map fun (p, t) => s!"p{p} UNCLOSED (opened at {t} ms)"
  s!"{ws ++ us}"

/-- Why a log's windows fail, if they do. `pairing`: unclosed windows and
    unequal numbers of opens and closes; `bound`: a window above `boundMs`;
    `required`: no window at all; `hardMs`: the writers' wait W, every window
    must stay below it (also where `bound`, the W/2 margin, is off). -/
def violation (s : Scan) (boundMs : Nat) (required pairing bound : Bool) (hardMs : Option Nat := none) : Option String :=
  if required && s.windows.isEmpty && s.unclosed.isEmpty then
    some "unmeasured: a planned switch that does an ordered handover must report its window"
  else if pairing && !s.unclosed.isEmpty then
    some s!"UNCLOSED window(s) {s.unclosed}: a map V1 was published and no confirmed V2 or rollback map closed it (by the end of the captured log)"
  else if pairing && (s.opened != s.windows.length || s.strayCloses != 0) then
    some s!"{s.opened} window(s) opened, {s.windows.length} closed, {s.strayCloses} close line(s) without an open"
  else if bound && s.windows.any (·.ms > boundMs) then
    some s!"a window exceeds {boundMs} ms: {s.describe}"
  -- the writers' wait W: no window, the abort/retry (rollback) ones included,
  -- may reach it (the W/2 margin above is for the ordinary path only)
  else if hardMs.any (fun w => s.windows.any (·.ms >= w)) then
    some s!"a window reaches W = {hardMs.getD 0} ms (the writers' wait): {s.describe}"
  else none

/-- One `WINDOW TIMING API` line of the operator (the account of the API calls made while a
    master-absent window was open, `WindowApiLog.closeWindow`): the serial rounds, the
    calls, the window's length and the calls that hit the deadline. -/
structure ApiLine where
  rounds : Nat
  calls : Nat
  windowMs : Nat
  late : Nat
  deriving BEq, Repr

private def natAfter (l key : String) : Option Nat :=
  match l.splitOn key with
  | _ :: r :: _ => (r.takeWhile Char.isDigit).toNat?
  | _ => none

/-- The `WINDOW TIMING API` lines of an operator log, in order. -/
def apiScan (log : String) : List ApiLine :=
  (log.splitOn "\n").filterMap fun l =>
    if containsSubstr l "WINDOW TIMING API: " && containsSubstr l "serial API round(s)" then
      match natAfter l "WINDOW TIMING API: ", natAfter l "round(s), ", natAfter l "in a window of " with
      | some rounds, some calls, some windowMs =>
        some { rounds, calls, windowMs, late := (natAfter l "; ").getD 0 }
      | _, _, _ => none
    else none

/-- the deadline lines of the account (`WindowApiLog.bounded`) -/
def apiDeadlineLines (log : String) : List String :=
  (log.splitOn "\n").filter fun l => containsSubstr l "WINDOW TIMING API: " && containsSubstr l "did not finish in"

def apiDescribe (xs : List ApiLine) : String :=
  s!"{xs.length} window(s); serial API rounds {xs.map (·.rounds)}; calls {xs.map (·.calls)}; window ms {xs.map (·.windowMs)}"

/-- An RFC 3339 UTC time (`2026-12-16T14:47:57.8095Z`, `…:57Z`) as a key that orders by time at
    nanosecond precision: the seconds part and the fraction padded to 9 digits. none when it is not
    one. -/
def tsKey (ts : String) : Option (String × String) :=
  if !ts.endsWith "Z" || ts.length < 20 then none
  else
    let body := ts.dropRight 1
    let secs := body.take 19
    let rest := body.drop 19
    if secs.length != 19 || secs.get ⟨10⟩ != 'T' then none
    else if rest.isEmpty then some (secs, "000000000")
    else if rest.startsWith "." && (rest.drop 1).all Char.isDigit && rest.length ≤ 10 then
      let f := rest.drop 1
      some (secs, f ++ "".pushn '0' (9 - f.length))
    else none

/-- The lines of a `kubectl logs --timestamps` output written at or after `since` (an RFC 3339 UTC
    time with any fraction), each without its timestamp. `--since-time` is whole seconds at the API,
    so up to a second of earlier lines comes with it; they are dropped here. A line whose timestamp
    cannot be read is dropped. -/
def linesSince (since : String) (log : String) : String :=
  match tsKey since with
  | none => ""
  | some b =>
    "\n".intercalate <| (log.splitOn "\n").filterMap fun l =>
      match l.splitOn " " with
      | ts :: rest => match tsKey ts with
        | some k => if k.1 > b.1 || (k.1 == b.1 && k.2 >= b.2) then some (" ".intercalate rest) else none
        | none => none
      | [] => none

end FlareOperator.E2E.AbsentWindow

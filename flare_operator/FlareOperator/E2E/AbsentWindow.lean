/-
  AbsentWindow.lean — the master-absent window of each handover, read from
  the operator's log (pure: the E2E suite and the unit tests both use it).

  The operator logs, per partition p:
    "HANDOVER p<p> master-absent window opens: V1 publish begins (since start N ms)"
    "HANDOVER p<p> master-absent window closes: V2 published and confirmed (since start N ms; ...)"
    "HANDOVER p<p> master-absent window closes: rollback published and confirmed (since start N ms; ...)"
  A V2 publication that was not confirmed in its own tick has no V2 close
  line: the window then closes at the handover's `promoting -> done` line.
  Every open is paired with the next close of the same partition; a phase
  line (`-> aborted`, `-> rollingBack`) never closes or drops a window: the
  rollback map is published, and confirmed by every pod, only after it.
-/
import FlareOperator.E2E.Helpers

namespace FlareOperator.E2E.AbsentWindow

open FlareOperator.E2E.Helpers

/-- How a window ended. -/
inductive CloseKind where
  | v2 | rollback | done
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

private def partOf (l : String) : Option String :=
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
  let mut r : Scan := {}
  for l in log.splitOn "\n" do
    match partOf l, sinceOf l with
    | some p, some t =>
      if containsSubstr l "master-absent window opens: V1 publish begins" then
        -- an open while one is still open: the earlier one never closed
        match starts.lookup p with
        | some t0 => r := { r with unclosed := r.unclosed ++ [(p, t0)] }
        | none => pure ()
        starts := (p, t) :: starts.filter (·.1 != p)
        r := { r with opened := r.opened + 1 }
      else
        match closeKindOf l with
        | some k =>
          match starts.lookup p with
          | some t0 =>
            r := { r with windows := r.windows ++ [{ partition := p, ms := t - t0, kind := k }] }
            starts := starts.filter (·.1 != p)
          | none =>
            -- the `promoting -> done` line after an explicit V2 close is no stray
            if k != .done then r := { r with strayCloses := r.strayCloses + 1 }
        | none => pure ()
    | _, _ => pure ()
  return { r with unclosed := r.unclosed ++ starts.reverse }

/-- Every window as a report line part. -/
def Scan.describe (s : Scan) : String :=
  let kind := fun (k : CloseKind) => match k with | .v2 => "V2" | .rollback => "rollback" | .done => "done"
  let ws := s.windows.map fun w => s!"p{w.partition} {w.ms} ms ({kind w.kind})"
  let us := s.unclosed.map fun (p, t) => s!"p{p} UNCLOSED (opened at {t} ms)"
  s!"{ws ++ us}"

/-- Why a log's windows fail, if they do. `pairing`: unclosed windows and
    unequal numbers of opens and closes; `bound`: a window above `boundMs`;
    `required`: no window at all. -/
def violation (s : Scan) (boundMs : Nat) (required pairing bound : Bool) : Option String :=
  if required && s.windows.isEmpty && s.unclosed.isEmpty then
    some "unmeasured: a planned switch that does an ordered handover must report its window"
  else if pairing && !s.unclosed.isEmpty then
    some s!"UNCLOSED window(s) {s.unclosed}: a map V1 was published and no confirmed V2 or rollback map closed it (by the end of the captured log)"
  else if pairing && (s.opened != s.windows.length || s.strayCloses != 0) then
    some s!"{s.opened} window(s) opened, {s.windows.length} closed, {s.strayCloses} close line(s) without an open"
  else if bound && s.windows.any (·.ms > boundMs) then
    some s!"a window exceeds {boundMs} ms: {s.describe}"
  else none

end FlareOperator.E2E.AbsentWindow

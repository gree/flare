/-
  WindowApiLog.lean — the account of the API calls made inside a master-absent
  window and the deadline every one of them has (StateMachine/WindowApi.lean,
  docs/window-api-reduction.md).

  The window is open from the first byte of V1 (`openWindow`) to the
  confirmation of V2 or of the rollback map (`closeWindow`, which logs the one
  `WINDOW TIMING API` line). While it is open every kubectl call is recorded
  (`Kubectl.kubectl`, and the raw sites of K8s/Bridge through `timedOutput`).
  `bounded` gives a call its deadline: past it the caller gets `onTimeout`
  (an `Except.error` for the calls that return one), which every caller
  already treats as a failed call: before V1 the step is not taken, after V1
  the existing continue / rollback path applies. The call itself is not
  cancelled (a kubectl process has its own wall); a write that lands after
  its deadline is an ambiguous write, which the ledger handling already
  models.
-/
import FlareOperator.StateMachine.WindowApi

namespace FlareOperator.WindowApiLog

open FlareOperator.WindowApi

/-- (mono ms the window opened, the calls recorded since); none = no window open. -/
initialize windowApiRef : IO.Ref (Option (Nat × List Call)) ← IO.mkRef none

/-- The lease keeper's renew calls made while a window is open. They run on the keeper's own
    thread beside the window, not in its serial path, so they are counted here and not recorded
    as rounds (K8s/Bridge `leaseCall`). -/
initialize keeperCallsRef : IO.Ref Nat ← IO.mkRef 0

/-- A window the pass never closed (an abort that sent no rollback map, a lost lease) does not
    keep the account (and its deadlines) open for ever: past this it is closed and logged. -/
def windowMaxOpenMs : Nat := 60000

/-- The window's account is closed without a close line of the handover: logged as such. -/
private def expire (t0 : Nat) (cs : List Call) : IO Unit := do
  windowApiRef.set none
  let now ← IO.monoMsNow
  IO.eprintln s!"[flare-operator] (the window was not closed by its handover within {windowMaxOpenMs} ms) {summary (now - t0) cs}"

def isOpen : IO Bool := do
  match ← windowApiRef.get with
  | none => pure false
  | some (t0, cs) =>
    if (← IO.monoMsNow) - t0 > windowMaxOpenMs then
      expire t0 cs
      pure false
    else pure true

/-- The window opens: V1 is about to be published. A window left open by a pass
    that never closed it is replaced. -/
def openWindow : IO Unit := do
  keeperCallsRef.set 0
  windowApiRef.set (some (← IO.monoMsNow, []))

def record (c : Call) : IO Unit :=
  windowApiRef.modify fun
    | some (t, cs) => if cs.length < 500 then some (t, cs ++ [c]) else some (t, cs)
    | none => none

/-- A keeper call is made: counted when a window is open. -/
def noteKeeperCall : IO Unit := do
  if (← windowApiRef.get).isSome then keeperCallsRef.modify (· + 1)

/-- The window closes: the line of the account is logged and the account reset. -/
def closeWindow (tag : String := "") : IO Unit := do
  match ← windowApiRef.get with
  | some (t0, cs) =>
    windowApiRef.set none
    let now ← IO.monoMsNow
    IO.eprintln s!"[flare-operator] {if tag.isEmpty then "" else tag ++ " "}{summary (now - t0) cs}"
    let k ← keeperCallsRef.get
    -- not an account line (no colon after API): the keeper's calls ran beside the window
    IO.eprintln s!"[flare-operator] {if tag.isEmpty then "" else tag ++ " "}WINDOW TIMING API keeper: {k} lease renew call(s) of the keeper ran beside the window (not in its rounds)"
  | none => pure ()

/-- `act` recorded as a call named `label` while a window is open (otherwise
    just `act`). -/
def timed {α : Type} (label : String) (act : IO α) : IO α := do
  if !(← isOpen) then return ← act
  let t0 ← IO.monoMsNow
  try
    let r ← act
    record { label, startMs := t0, endMs := ← IO.monoMsNow }
    pure r
  catch e =>
    record { label, startMs := t0, endMs := ← IO.monoMsNow }
    throw e

/-- `act` with the call's deadline while a window is open: when it is not
    finished in `apiDeadlineMs` the caller gets `onTimeout` and the call is
    recorded as past its deadline (the
    task is left to finish: a kubectl process has its own wall). Outside a
    window `act` runs as it always did, with no extra task. -/
def bounded {α : Type} (label : String) (onTimeout : α) (act : IO α) : IO α := do
  if !(← isOpen) then return ← act
  let t0 ← IO.monoMsNow
  let task ← IO.asTask (prio := .dedicated) act
  let mut done := false
  while !done do
    if ← IO.hasFinished task then done := true
    else if (← IO.monoMsNow) - t0 ≥ apiDeadlineMs then break
    else IO.sleep 2
  let t1 ← IO.monoMsNow
  if done then
    -- (the calls inside `act` are recorded where they are made: `Kubectl.kubectl`,
    -- `timedOutput`; only a deadline is recorded here)
    match task.get with
    | .ok r => pure r
    | .error e => throw e
  else
    record { label, startMs := t0, endMs := t1, inTime := false }
    IO.eprintln s!"[flare-operator] WINDOW TIMING API: {label} did not finish in {apiDeadlineMs} ms; the caller takes its failure path (before V1: the step is not taken; after V1: the existing continue / rollback path)"
    pure onTimeout

/-- `IO.Process.output` of a raw API call, recorded while a window is open. -/
def timedOutput (label : String) (spec : IO.Process.SpawnArgs) : IO IO.Process.Output :=
  timed label (IO.Process.output spec)

end FlareOperator.WindowApiLog

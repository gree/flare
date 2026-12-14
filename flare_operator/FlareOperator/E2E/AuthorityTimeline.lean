/-
  Time-ordered evidence for the topology-authority takeover test (test 8).
  Pure, unit tested.

  CI run 48990037068 failed once with "the resumed pass never reported the
  fence" and left only the final pods' logs, so the miss could not be told
  from a pass that really did not fence. The test now captures every pod's
  log stream with `kubectl logs -f --timestamps` (E2E/LogCapture.lean); the
  functions here merge those streams into one timeline, cut the excerpt
  around the release that goes into the failure output, and name which of
  the possible causes the stream shows.

  A line without a valid RFC 3339 timestamp is ignored (PromotionTimeline.parseTs).
-/
import FlareOperator.E2E.PromotionTimeline

namespace FlareOperator.E2E.AuthorityTimeline

open FlareOperator.E2E.PromotionTimeline (parseTs)

private def has (hay needle : String) : Bool := (hay.splitOn needle).length > 1

private def digits (s : String) : Nat := s.foldl (fun n c => n * 10 + (c.toNat - '0'.toNat)) 0

/-- A normalised timestamp (`parseTs`) as epoch milliseconds. -/
def toMs (ts : String) : Option Nat :=
  if ts.length < 23 then none else
  let y := digits (ts.take 4)
  let m := digits ((ts.drop 5).take 2)
  let d := digits ((ts.drop 8).take 2)
  let hh := digits ((ts.drop 11).take 2)
  let mm := digits ((ts.drop 14).take 2)
  let ss := digits ((ts.drop 17).take 2)
  let ms := digits ((ts.drop 20).take 3)
  if m < 1 || m > 12 || y < 1970 then none else
  -- days from civil (Howard Hinnant), valid for y ≥ 1970
  let y' := if m ≤ 2 then y - 1 else y
  let era := y' / 400
  let yoe := y' - era * 400
  let doy := (153 * (if m > 2 then m - 3 else m + 9) + 2) / 5 + d - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  let days := era * 146097 + doe - 719468
  some (((days * 24 + hh) * 60 + mm) * 60000 + ss * 1000 + ms)

/-- Merge captured streams, `(tag, text)` each, into one list of
    `(timestamp, "tag line")` in time order (stable for equal stamps). -/
def merge (sources : List (String × String)) : List (String × String) :=
  let all := sources.flatMap fun (tag, text) =>
    (text.splitOn "\n").filterMap fun l =>
      (parseTs l).map fun (ts, rest) => (ts, s!"{tag} {rest}")
  all.mergeSort (fun a b => a.1 ≤ b.1)

/-- The lines within `secs` seconds either side of `pivot`, at most `cap`
    of them (the ones nearest the start of the window are kept). -/
def excerpt (merged : List (String × String)) (pivot : String) (secs : Nat) (cap : Nat := 200) : List String :=
  match toMs pivot with
  | none => []
  | some p =>
    let lo := p - secs * 1000
    let hi := p + secs * 1000
    ((merged.filter fun (ts, _) => match toMs ts with
        | some t => lo ≤ t && t ≤ hi
        | none => false).take cap).map fun (ts, l) => s!"{ts} {l}"

/-- The held pass's own fence line: `LEASE FENCE` and `→ v{held})` on ONE
    line, and not `(v{held} → v{held})` (a later pass re-sending the committed
    map). Two separate lines (a fence of another pass and any mention of the
    held version) are not this pass's fence. -/
def isHeldFenceLine (l : String) (held : Nat) : Bool :=
  has l "LEASE FENCE" && has l s!"→ v{held})" && !has l s!"(v{held} → v{held})"

/-- Some line of `log` is the held pass's own fence line. -/
def heldPassFenced (log : String) (held : Nat) : Bool :=
  (log.splitOn "\n").any (isHeldFenceLine · held)

/-- In the time-ordered operator stream: is the held pass's fence line
    strictly after its release? The stamps are `parseTs`'s normalised RFC 3339
    with nine fractional digits, compared as strings (nanosecond order, not
    `toMs`); an equal stamp cannot show the order and does not count. `none`
    when the release line was not captured. -/
def fenceAfterRelease (operatorLines : List (String × String)) (held : Nat) : Option Bool :=
  match (operatorLines.find? fun (_, l) => has l s!"TEST BARRIER: released (v{held})").map (·.1) with
  | none => none
  | some r => some (operatorLines.any fun (ts, l) => isHeldFenceLine l held && r < ts)

/-- What the operator's own stream says about the held pass `held`.
    `operatorLines` are the merged lines of the operator container(s) only. -/
def verdict (operatorLines : List (String × String)) (held : Nat) : String :=
  let first := fun (p : String → Bool) => (operatorLines.find? fun (_, l) => p l).map (·.1)
  let released := first fun l => has l s!"TEST BARRIER: released (v{held})"
  let fence := first fun l => isHeldFenceLine l held
  let lost := first fun l => has l "LOST LEASE"
  match fence, lost, released with
  | some f, _, some r => s!"fence for v{held} logged at {f}, release logged at {r}"
  | some f, _, none => s!"fence for v{held} logged at {f}; no release line was captured"
  | none, some l, some r =>
    if l < r then
      s!"LOST LEASE at {l} came BEFORE the release at {r}: the lease keeper saw the foreign holder and ended the process while the pass was still held, so the pass could never log the fence (a race of the test, not a pass that failed to fence)"
    else
      s!"release at {r}, then LOST LEASE at {l}, and no fence line for v{held} in the captured stream: the pass did not log the fence"
  | none, some l, none =>
    s!"LOST LEASE at {l} and the release was never logged: the process ended while the pass was still held"
  | none, none, some r =>
    s!"release logged at {r}, no LEASE FENCE for v{held} and no LOST LEASE in the captured stream: the pass did not fence"
  | none, none, none =>
    s!"neither a release, a fence nor a lost-lease line for v{held} was captured: the operator stream is missing or the pass never resumed"

end FlareOperator.E2E.AuthorityTimeline

/-
  UnitTestsPerfRound.lean — the perf-compare round record (E2E/PerfRound.lean): each sampling round carries the
  pods expected, the pods sampled and every failed sample (pod, round, metric, error), so that
  scripts/perf_compare.py can fail closed on a missing sample. Called from UnitTests.run.
-/
import Lean.Data.Json
import FlareOperator.E2E.PerfRound

namespace FlareOperator.UnitTestsPerfRound

open FlareOperator.E2E.PerfRound

private def parse (s : String) : Option Lean.Json := (Lean.Json.parse s).toOption

private def strs (j : Lean.Json) (k : String) : Option (List String) :=
  match j.getObjVal? k with
  | .ok (.arr a) => a.toList.mapM fun x => match x with | .str s => some s | _ => none
  | _ => none

/-- the string at key `k`, if it is one -/
private def strAt (j : Lean.Json) (k : String) : Option String :=
  match j.getObjVal? k with | .ok (.str v) => some v | _ => none

def results : List (String × Bool) :=
  let rec1 := roundJson 4 ["p-0", "p-1", "p-2"] ["p-0", "p-2"]
    [{ pod := "p-1", round := 4, metric := "sample", error := "exec timed out" }]
  let j := parse rec1
  [ ("perf round: the record carries the round, the expected pods, the sampled pods and the failed list",
      match j with
      | some j =>
        (match j.getObjVal? "round" with | .ok (.num n) => n.mantissa == 4 | _ => false)
        && strs j "expected" == some ["p-0", "p-1", "p-2"]
        && strs j "sampled" == some ["p-0", "p-2"]
        && (match j.getObjVal? "failed" with | .ok (.arr a) => a.size == 1 | _ => false)
      | none => false)
  , ("perf round: a failed sample names its pod, round, metric and error (it is recorded, not dropped)",
      match j with
      | some j =>
        match j.getObjVal? "failed" with
        | .ok (.arr #[f]) =>
          strAt f "pod" == some "p-1" && strAt f "metric" == some "sample"
          && strAt f "error" == some "exec timed out"
          && (match f.getObjVal? "round" with | .ok (.num n) => n.mantissa == 4 | _ => false)
        | _ => false
      | none => false)
  , ("perf round: a complete round has an empty failed list and sampled = expected",
      match parse (roundJson 0 ["a", "b"] ["a", "b"] []) with
      | some j => strs j "sampled" == strs j "expected" && (match j.getObjVal? "failed" with | .ok (.arr a) => a.isEmpty | _ => false)
      | none => false)
  , ("perf round: a sample line is an object with its pod and round; a line that is not an object is no sample",
      (match sampleJson "p-0" 7 "{\"t\":1,\"threads\":3}\n" >>= parse with
       | some j => strAt j "pod" == some "p-0" && (match j.getObjVal? "round" with | .ok (.num n) => n.mantissa == 7 | _ => false)
                   && (match j.getObjVal? "threads" with | .ok (.num n) => n.mantissa == 3 | _ => false)
       | none => false)
      && (sampleJson "p-0" 7 "error: container not found" == none) && (sampleJson "p-0" 7 "" == none))
  , ("perf round: a sample is attempted a bounded number of times", maxAttempts == 3) ]

end FlareOperator.UnitTestsPerfRound

/-
  The per-round record of the perf-compare suite's resource sampling (PerfCompare.lean), kept pure so that
  UnitTests.lean can check its shape.

  A round samples every flared pod once. The record says which pods were expected (the cluster's flared pods)
  and which were sampled, and lists each failed sample explicitly (pod, round, metric, error) instead of
  dropping it. scripts/perf_compare.py fails the comparison when a pod or a required metric is missing in any
  round, so a pod that could not be read can never make the resource figures look smaller.
-/
import Lean.Data.Json

namespace FlareOperator.E2E.PerfRound

/-- A sample that could not be taken: which pod, in which round, which metric (`sample` = the whole sample) and why. -/
structure SampleFailure where
  pod : String
  round : Nat
  metric : String
  error : String

/-- The most attempts at one pod's sample in a round; after that the failure is recorded, not retried. -/
def maxAttempts : Nat := 3

private def jsonStr (s : String) : String := (Lean.Json.str s).compress

def failureJson (f : SampleFailure) : String :=
  s!"\{\"pod\":{jsonStr f.pod},\"round\":{f.round},\"metric\":{jsonStr f.metric},\"error\":{jsonStr (f.error.take 200)}}"

/-- One round's record: `{"round":N,"expected":[pods],"sampled":[pods],"failed":[failures]}`. -/
def roundJson (round : Nat) (expected sampled : List String) (failed : List SampleFailure) : String :=
  let arr := fun (xs : List String) => (Lean.Json.arr (xs.map Lean.Json.str).toArray).compress
  s!"\{\"round\":{round},\"expected\":{arr expected},\"sampled\":{arr sampled},\"failed\":[{String.intercalate "," (failed.map failureJson)}]}"

/-- The sample object of pod `pod` in round `round` from the sampler's one-line JSON output `line`
    (`{"t":...}`), or none when the line is not a JSON object. -/
def sampleJson (pod : String) (round : Nat) (line : String) : Option String :=
  let l := line.trim
  if l.startsWith "{" then some s!"\{\"pod\":{jsonStr pod},\"round\":{round},{l.drop 1}" else none

end FlareOperator.E2E.PerfRound

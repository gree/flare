/-
  UnitTestsReplacementRefuse.lean — the replacement-refusal test seam decision (A3b V3-refused):
  a pod created later refuses by default while the UNLESS env is set and its file is absent.
-/
import FlareOperator.Operator.HandoverTick

namespace FlareOperator.UnitTestsReplacementRefuse

open FlareOperator

def results : List (String × Bool) :=
  [ ("replacement seam: neither env set = never refuses (production behaviour)",
      !replacementRefuseDecide false false false false && !replacementRefuseDecide false false false true)
  , ("replacement seam: old env refuses only while its file exists",
      replacementRefuseDecide true true false false && !replacementRefuseDecide true false false false)
  , ("replacement seam: the UNLESS env refuses while its file is absent (a new pod refuses by default)",
      replacementRefuseDecide false false true false)
  , ("replacement seam: the UNLESS env allows once its file exists",
      !replacementRefuseDecide false false true true)
  , ("replacement seam: both set refuse if either says refuse",
      replacementRefuseDecide true true true true && replacementRefuseDecide true false true false
        && !replacementRefuseDecide true false true true) ]

end FlareOperator.UnitTestsReplacementRefuse

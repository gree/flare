/-
  PodListProbe.lean — peak memory of the operator's pod listing against a
  fake `kubectl` (scripts/measure-operator-pod-list.sh puts one first in PATH
  that serves N generated big pods). Not a unit check; it prints.

    flare_podlist_probe old    the former read: `get pods -A -o json`, the
                               whole list parsed as one Json tree
    flare_podlist_probe new    `Bridge.readPlacedPods` (paged)

  It prints the pods read, the sum of their requests (the two must agree) and
  the process's own peak resident set (VmHWM). The kubectl subprocess is not
  in that number: the script measures it separately.
-/
import Lean.Data.Json
import FlareOperator.K8s.Bridge

open FlareOperator
open FlareOperator.K8s

private def vmHwmKb : IO String := do
  let s ← IO.FS.readFile "/proc/self/status"
  return ((s.splitOn "\n").find? (·.startsWith "VmHWM:")).getD "VmHWM: ?"

private def readOld : IO (Except String (List NodeMove.PodFact)) := do
  match ← Kubectl.kubectl ["get", "pods", "-A", "-o", "json"] with
  | .error e => return .error s!"pods unreadable: {e}"
  | .ok out =>
    match Lean.Json.parse out with
    | .error _ => return .error "the pod list did not parse"
    | .ok j => return .ok ((match j.getObjVal? "items" with | .ok (Lean.Json.arr a) => a.toList | _ => []).map NodeMove.PodFact.ofJson)

def main (args : List String) : IO UInt32 := do
  let r ← match args with
    | ["old"] => readOld
    | ["new"] => Bridge.readPlacedPods
    | _ => do IO.eprintln "usage: flare_podlist_probe old|new"; return 2
  match r with
  | .error e => IO.eprintln e; return 1
  | .ok ps =>
    IO.println s!"pods={ps.length} cpuM={ps.foldl (· + ·.cpuM) 0} memB={ps.foldl (· + ·.memB) 0}"
    IO.println (← vmHwmKb)
    return 0

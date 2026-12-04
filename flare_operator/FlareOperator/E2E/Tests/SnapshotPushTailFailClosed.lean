/-
  E2E/Tests/SnapshotPushTailFailClosed.lean — a push receiver whose WAL tail
  does not complete must not keep the swapped copy (fail closed).

  The destination master swaps the pushed checkpoint in and then loses the push
  before WEND (TEST SEAM FLARE_TEST_PUSH_TAIL_FAIL_FILE: while the file exists
  the receiver drops the push at WEND, as a lost connection or a tail batch it
  cannot apply would). Observed: the receiver says so, discards the part-way
  copy, never reports "snapshot push complete", and reports no half-pushed
  copy (rocksdb_copy_partial 0, never promotable as one). With the seam
  released the destination is seeded again and holds every key.

  The seam is read only when set; production never sets it (docs/design-
  continuous-wal-replication.md, "snapshot push tail").
-/

import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup

namespace FlareOperator.E2E.Tests.SnapshotPushTailFailClosed

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.Kubectl

private def cfgSrc : ClusterConfig := {
  name := "sptf-src"
  «namespace» := "flare-sptf-src"
  partitions := 1
  replicas := 1
  operatorName := "flare-operator-sptf-src"
  debugPod := "debug-sptf"
  storageBackend := "rocksdb"
}

private def seamFile : String := "/tmp/push-tail-fail"

private def cfgDst : ClusterConfig := {
  name := "sptf-dst"
  «namespace» := "flare-sptf-dst"
  partitions := 1
  replicas := 2
  operatorName := "flare-operator-sptf-dst"
  debugPod := "debug-sptf"
  storageBackend := "rocksdb"
  flaredEnv := [("FLARE_TEST_PUSH_TAIL_FAIL_FILE", seamFile)]
}

private def totalKeys : Nat := 500

private def dstPods : List String := [s!"{cfgDst.name}-nodes-0", s!"{cfgDst.name}-nodes-1"]

private def dstStat (pod stat : String) : IO Nat := do
  let some ip ← getPodIp pod cfgDst.«namespace» | return 0
  let cmd := s!"printf 'stats\\r\\n' | nc -w 3 {ip} {cfgDst.flarePort}"
  match ← execInDebugPod cfgSrc.debugPod cfgSrc.«namespace» cmd with
  | .ok out =>
    let v := out.splitOn "\n" |>.findSome? fun line =>
      let t := line.trim.replace "\r" ""
      if t.startsWith s!"STAT {stat} " then (t.splitOn " ").getLast?.bind (·.toNat?) else none
    return v.getD 0
  | .error _ => return 0

private def dstLogs : IO String := do
  let mut all := ""
  for pod in dstPods do
    all := all ++ (← kubectlLogs pod cfgDst.«namespace» 5000)
  return all

private def seam (arm : Bool) : IO Unit := do
  for pod in dstPods do
    let args := if arm then ["touch", seamFile] else ["rm", "-f", seamFile]
    discard <| kubectl (["exec", "-n", cfgDst.«namespace», pod, "-c", "flared", "--"] ++ args)

def suite : TestSuite := {
  name := "snapshot-push-tail-failclosed"
  setup := do
    cleanupCluster cfgSrc
    cleanupCluster cfgDst
    deployCluster cfgSrc
    deployCluster cfgDst
    let okA ← waitForStable cfgSrc 50
    let okB ← waitForStable cfgDst 50
    if !(okA && okB) then throw (IO.userError "clusters did not stabilize")
  onFailure := do
    dumpClusterDiagnostics cfgSrc.«namespace» s!"app={cfgSrc.operatorName}"
    dumpClusterDiagnostics cfgDst.«namespace» s!"app={cfgDst.operatorName}"
  teardown := do
    cleanupCluster cfgSrc
    cleanupCluster cfgDst
  tests := [
    { name := s!"seed {totalKeys} keys into the source"
      run := do
        let some ip ← getPodIp s!"{cfgSrc.name}-nodes-0" cfgSrc.«namespace»
          | return .fail "no source master IP"
        let stored ← writeKeys cfgSrc.debugPod cfgSrc.«namespace» ip cfgSrc.flarePort "sptf" totalKeys
        if stored == totalKeys then return .pass
        else return .fail s!"stored {stored}/{totalKeys}" },

    { name := "arm the tail-failure seam on the destination, then enable duplicate replication"
      run := do
        seam true
        let dstSvc := s!"{cfgDst.name}-nodes.{cfgDst.«namespace»}.svc.cluster.local"
        let patch := s!"\{\"spec\":\{\"clusterReplication\":\{\"enabled\":true,\"serverName\":\"{dstSvc}\",\"port\":{cfgDst.flarePort},\"mode\":\"duplicate\",\"concurrency\":2}}}"
        match ← kubectlPatch "flarecluster" cfgSrc.name cfgSrc.«namespace» patch with
        | .error e => return .fail s!"CR patch failed: {e}"
        | .ok _ => return .pass },

    -- the checkpoint was swapped in, the push then lost at WEND: the receiver
    -- must say it discards the part-way copy
    { name := "receiver swaps in, loses the tail, and discards the part-way copy"
      run := do
        let ok ← waitForCondition "dst discards the part-way pushed copy" 240 do
          let l ← dstLogs
          return containsSubstr l "FLARE_TEST_PUSH_TAIL_FAIL_FILE (test seam)"
            && containsSubstr l "discarding the part-way copy"
        if ok then return .pass
        else return .fail "no tail failure / discard on the destination" },

    { name := "a push that lost its tail is never reported complete, and leaves no half-pushed copy"
      run := do
        let l ← dstLogs
        if containsSubstr l "snapshot push complete" then
          return .fail "the destination reported a complete push while the tail was being failed"
        let a ← dstStat dstPods[0]! "rocksdb_copy_partial"
        let b ← dstStat dstPods[1]! "rocksdb_copy_partial"
        if a + b != 0 then return .fail s!"a destination copy is reported part-way (copy_partial {a}/{b})"
        return .pass },

    { name := "seam released: the destination is seeded and holds every key"
      run := do
        seam false
        let some ip ← getPodIp s!"{cfgDst.name}-nodes-0" cfgDst.«namespace»
          | return .fail "no destination IP"
        let mut present := 0
        for _ in List.range 40 do
          present := 0
          for i in List.range totalKeys do
            match ← memcachedGet cfgSrc.debugPod cfgSrc.«namespace» ip cfgDst.flarePort s!"sptf_{i}" with
            | some v => if v == s!"val_{i}" then present := present + 1
            | none => pure ()
          if present == totalKeys then break
          IO.sleep 5000
        if present == totalKeys then return .pass
        else return .fail s!"destination holds {present}/{totalKeys}" },

    { name := "both destination nodes converge and report no part-way copy"
      run := do
        let ok ← waitForCondition "dst curr_items >= total, copy_partial 0" 180 do
          let a ← dstStat dstPods[0]! "curr_items"
          let b ← dstStat dstPods[1]! "curr_items"
          let pa ← dstStat dstPods[0]! "rocksdb_copy_partial"
          let pb ← dstStat dstPods[1]! "rocksdb_copy_partial"
          return a ≥ totalKeys && b ≥ totalKeys && pa + pb == 0
        if ok then return .pass
        else return .fail "destination did not converge" },

    { name := "disable stops the stream declaratively"
      run := do
        let patch := "{\"spec\":{\"clusterReplication\":{\"enabled\":false}}}"
        match ← kubectlPatch "flarecluster" cfgSrc.name cfgSrc.«namespace» patch with
        | .error e => return .fail s!"disable patch failed: {e}"
        | .ok _ => return .pass }
  ]
}

end FlareOperator.E2E.Tests.SnapshotPushTailFailClosed

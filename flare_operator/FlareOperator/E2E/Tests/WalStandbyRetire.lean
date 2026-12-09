/-
  E2E/Tests/WalStandbyRetire.lean — a planned master switch never waits for the external standby, and the
  standby's copy is never replaced because of it (issue flare-standby-push; the tail drain of the reverse
  dial: docs/WAL_STANDBY_FOLLOW.md "Tail drain"; design decisions/STANDBY-REVERSE-DIAL-V4-TAIL-DRAIN).

  A demoted master does not close the connection it dialed to the standby: it RETIRES (fixes its last
  position S once writes have stopped, hands the standby the WAL up to S, says TAIL_END, closes after the
  standby's repl_retired_ack). The new master's hello is held by the standby until then (at most 30 s), and
  the chain continues on the receipt. The retiring is best effort and bounded (30 s, the WAL it pins, the LSN
  distance); NOTHING a handover waits for waits for it: not the writes, not the node map, not the pod's
  preStop. When the standby cannot take the tail (it is dead, cut off, too slow, or the old master is gone) it
  HOLDS its copy (STANDBY-RESEED-POLICY): no re-seed, no replaced copy, a reason.

  Built on the cluster, the standby pod (reverse dial, no cluster DNS) and the helpers of WalStandbyDial.lean:
  2 partitions x 3 replicas, rocksdb on a PVC, a LoadWriter through the all-pods Service. Every test switches
  the partition-0 master under write load (2 x 40/s) and compares with the BASELINE of R0:

  R0  baseline: a planned switch under load with a healthy standby: the chain continues over the old master's
      tail (continued_count +1, retire_drained +1, seed_count unchanged, no hold, no FAIL CLOSED), 0 write
      errors, the copies equal and every ACKed write on the standby. The old master's own `stats` are sampled
      every 250 ms while it lives (external_follower_retire.<standby>.*): it retired, `limit_exceeded` stays 0.
      The longest time without an ACK is the baseline "master-less window".
  R1  the standby is CUT OFF from the old master (packets dropped between their addresses, both directions)
      from before the switch until 45 s after it: V1 comes while the standby cannot read. Asserted: 0 write
      errors and a master-less window like the baseline (+3 s); the old master's retiring (while sampled) lasts
      at most the 30 s limit (+ sampling slack) and ends; the new master's hello is held (retire_holds +1) and adopted
      when the stuck old session ends or at the hold limit, whichever is first, with no acknowledged tail
      (retire_drained unchanged); the standby does NOT re-seed (seed_count and the seed log
      unchanged) and HOLDS partition 0 with a reason; after the cut is removed the user's reset takes the new
      snapshot and the standby equals the master with every ACKed write.
  R2  the standby is SIGKILLed (its process restarts from the durable state) a few seconds after the switch
      begins, i.e. around V1: 0 write errors, a baseline window, NO re-seed ever; the standby either continued
      (it finished the tail first) or HOLDS with a reason; then equal (after the user's reset when held).
  R3  the old master is FORCE-DELETED (the node guard's delete-override annotation, grace 0) as soon as the
      new master is in the map while the standby is cut off from it (its tail can never be read): write
      errors are reported, not failed (a force delete cuts the pod's connections; it is the audited
      override, not a planned switch), 0 ACKed writes missing, a baseline window, the standby HOLDS partition 0 with a reason and does not re-seed, its copy is
      intact (every key it had before the switch, unchanged; the writes applied before the hold may be added) and
      unchanged while held (two dumps 30 s apart), then the user's reset and equality.

  The kind pods cannot be run from a build pod: the CI dispatch of this suite is the coder's.
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.E2E.LoadWriter
import FlareOperator.E2E.Tests.WalStandbyDial
import FlareOperator.Kubectl

namespace FlareOperator.E2E.Tests.WalStandbyRetire

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.E2E.NodeOps
open FlareOperator.Kubectl
open FlareOperator.E2E.Tests.WalStandbyDial

private def ctx (test : String) : Ctx := { cfg := WalStandbyDial.cfg, suite := "wal-standby-retire", test := test }

/-- The retiring limit of the old master (external-follower-retire-drain-ms, its default) and the slack the 250 ms
    sampling and the pod's own shutdown add to what is observed. -/
private def drainMs : Nat := 30000
private def slackMs : Nat := 6000
/-- How much longer than the baseline the longest time without an ACK may be. -/
private def windowSlackUs : Nat := 3000000

/-- The longest time without an ACK of the baseline switch (R0), µs. -/
initialize baselineStallUs : IO.Ref Nat ← IO.mkRef 0

/-! ## The old master's own report -/

/-- One reading of `external_follower_retire.<standby>.*` on the old master. -/
structure RetireSample where
  t : Nat
  retiring : Nat
  started : Nat
  acked : Nat
  deadline : Nat
  pinBytes : Nat
  lsnGap : Nat
  connError : Nat
  other : Nat
  limitExceeded : Nat
  deriving Repr

private def sampleRetire (mIp sIp : String) (t0 : Nat) : IO (Option RetireSample) := do
  let some out ← statsOf mIp | return none
  let f := fun (k : String) => ((statOf out s!"external_follower_retire.{sIp}:{listenPort}.{k}").bind (·.trim.toNat?))
  let now ← IO.monoMsNow
  match f "retiring", f "started" with
  | some r, some s =>
    return some { t := now - t0, retiring := r, started := s, acked := (f "acked").getD 0, deadline := (f "deadline").getD 0,
                  pinBytes := (f "pin_bytes").getD 0, lsnGap := (f "lsn_gap").getD 0, connError := (f "conn_error").getD 0,
                  other := (f "other").getD 0, limitExceeded := (f "limit_exceeded").getD 0 }
  | _, _ => return none

/-- The longest run of consecutive samples with `retiring = 1`, in ms (250 ms period). -/
private def longestRetiring (ss : List RetireSample) : Nat := Id.run do
  let mut best := 0
  let mut start : Option Nat := none
  let mut last := 0
  for s in ss do
    last := s.t
    if s.retiring == 1 then
      if start.isNone then start := some s.t
    else
      if let some st := start then
        if s.t - st > best then best := s.t - st
        start := none
  if let some st := start then
    if last - st > best then best := last - st
  return best

/-! ## The scenario -/

private def killStandby : IO Unit :=
  discard <| sx "kill -9 $(cat /data/pid) 2>/dev/null; true"

private def holdsLogged : IO Nat := logCount "HOLD_COPY ("
private def seedLogged : IO Nat := logCount "seed from"
private def failclosedLogged : IO Nat := logCount "FAIL CLOSED"

private def forceDeletePod (pod : String) : IO Unit := do
  let uid ← podUid pod
  discard <| kubectl ["annotate", "pod", pod, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={uid}"]
  match ← kubectl ["delete", "pod", pod, "-n", ns, "--force", "--grace-period=0", "--wait=false"] with
  | .ok _ => pure ()
  | .error e => IO.eprintln s!"# force delete of {pod} failed: {e.trim.take 400}"

/-- What one switch under load looked like. -/
structure Outcome where
  moved : Bool
  oldPod : String
  res : LoadResult
  samples : List RetireSample

/-- Baselines of the standby before the switch. -/
structure Before where
  seed : Nat
  cont : Nat
  drained : Nat
  holds : Nat
  seedLog : Nat
  failclosed : Nat
  holdTimeouts : Nat
  holds0 : Nat

private def before : IO Before := do
  return { seed := ← seedCount 0, cont := (← statusNat 0 "continued_count").getD 0,
           drained := (← statusNat 0 "retire_drained").getD 0, holds := ← holdsLogged, seedLog := ← seedLogged,
           failclosed := ← failclosedLogged, holdTimeouts := (← statusNat 0 "retire_hold_timeouts").getD 0,
           holds0 := (← statusNat 0 "retire_holds").getD 0 }

/-- The standby has finished its first seed (following) and is at the masters' positions. The baselines of `before`
    are taken only after this: a baseline taken while the first seed is still running counts that seed as a re-seed
    by the switch (47967076235: seed_count 0 -> 1 in R0). -/
private def awaitStandby : IO (Option String) := do
  if !(← waitFollowing "the standby following (first seed finished)" 600) then
    return some s!"the standby is not following (status {(← status 0).getD "none"})"
  if !(← waitCaughtUp 240) then return some (notSetUp "the standby is not at the masters' positions")
  if (← seedCount 0) == 0 then return some (notSetUp "the standby follows but its seed_count is 0")
  return none

/-- The partition-0 master is switched (the node guard's ordered handover) under write load; `disturb` runs just
    before the delete (with the old master's pod and IP), `during` runs concurrently with the switch. The old
    master's retiring statistics are sampled while it lives. -/
private def switchUnderLoad (c : Ctx) (tag : String) (disturb : String → String → IO Unit)
    (during : String → BaseIO (Task (Except IO.Error Unit))) : IO (Except String Outcome) := do
  if !(← waitFollowing "the standby following" 300) then return .error "the standby is not following"
  if !(← waitCaughtUp 240) then return .error (notSetUp "the standby is not at the masters' positions")
  let sIp ← standbyIp
  let some (m0, mIp0) ← master 0 | return .error (notSetUp "no master of partition 0")
  match ← c.ensureLoadWriter with
  | .error e => return .error (notSetUp e)
  | .ok _ => pure ()
  if !(← c.startLoad tag extHost 2 40) then return .error (notSetUp "the write load did not start")
  IO.sleep 8000
  let t0 ← IO.monoMsNow
  let obs ← startObserver (sampleRetire mIp0 sIp t0) 250
  disturb m0 mIp0
  let task ← during m0
  let moved ← plannedSwitch c 0 m0
  discard <| IO.wait task
  IO.sleep 12000
  let sampled ← obs.finish
  let some res ← c.stopLoad tag 2 | return .error (unobservable "the load's log could not be read")
  let samples := match sampled with | .ok l => l.filterMap id | .error _ => []
  return .ok { moved, oldPod := m0, res, samples }

/-- The write-path judgement every test shares: a planned switch only delays (no write error) and the master-less
    window is the baseline's, not longer. `forced`: the old pod is force-deleted (the audited delete-override, not a
    planned switch): the connections it holds are cut, so write errors are reported but allowed; no ACKed write may
    be missing (checked by the caller's verifyEqual). -/
private def judgeWrites (c : Ctx) (o : Outcome) (isBaseline : Bool) (forced : Bool := false) : IO (Option String) := do
  let st := loadStats o.res
  c.event ((loadStats o.res).summary "switch")
  if (ackedOf o.res).length < 300 then return some (notSetUp s!"only {(ackedOf o.res).length} ACKed writes")
  if st.errors != 0 && forced then
    c.event s!"write errors while the old pod was force-deleted (its connections cut; allowed outside a planned switch, no ACKed write may be missing): {st.errors} {st.errorKinds}"
  else if st.errors != 0 then
    return some s!"WRITE ERRORS during a planned switch: {st.errors} {st.errorKinds} (a planned switch must only delay)"
  if isBaseline then
    baselineStallUs.set st.maxStallUs
    c.event s!"baseline master-less window (longest time without an ACK): {st.maxStallUs / 1000} ms"
    return none
  let base ← baselineStallUs.get
  if base == 0 then return some (notSetUp "no baseline window (R0 did not run)")
  if st.maxStallUs > base + windowSlackUs then
    return some s!"the master-less window grew: the longest time without an ACK is {st.maxStallUs / 1000} ms, the baseline {base / 1000} ms (+{windowSlackUs / 1000} ms allowed): the switch waited for the standby"
  return none

private def holdText (p : Nat) : IO String := do
  return s!"hold={(← statusField p "hold").getD "-"} reason={(← statusField p "hold_reason").getD "-"} kind={(← statusField p "hold_kind").getD "-"}"

/-- Leave the standby as the next test needs it: a held partition is initialized by the user's reset, then following
    and at the masters' positions. -/
private def settle (c : Ctx) : IO (Option String) := do
  if (← heldNow 0) then
    c.event s!"partition 0 is held ({← holdText 0}): the user's reset takes the new snapshot"
    if !(← resetCopy 0 "e2e-retire-after-hold") then return some "the reset of partition 0 failed"
  if !(← waitFollowing "the standby following" 600) then
    return some s!"the standby is not following after the test (status {(← status 0).getD "none"})"
  if !(← waitCaughtUp 300) then return some "the standby did not reach the masters' positions"
  return none

private def noReseed (b : Before) : IO (Option String) := do
  if (← seedCount 0) != b.seed then
    return some s!"a planned switch re-seeded the standby: seed_count {b.seed} -> {← seedCount 0} (the standby never replaces its copy by itself)"
  if (← seedLogged) != b.seedLog then return some "the standby took a snapshot during the switch (a `seed from` line)"
  return none

/-! ## R0 -/

private def r0 : IO TestResult := do
  let c := ctx "r0-baseline"
  if let some why ← awaitStandby then return .fail why
  let b ← before
  match ← switchUnderLoad c "r0" (fun _ _ => pure ()) (fun _ => IO.asTask (pure ())) with
  | .error e => return .fail e
  | .ok o =>
    if !o.moved then return .fail (notSetUp s!"the master did not move away from {o.oldPod}")
    if let some why ← judgeWrites c o true then return .fail why
    let continued ← waitForCondition "the standby continued on the new master" 300 do
      return (← following 0) && (← statusNat 0 "continued_count").getD 0 > b.cont
    if !continued then
      return .fail s!"the standby did not continue ({← holdText 0}; seed_count {b.seed} -> {← seedCount 0}; status {(← status 0).getD "none"})"
    if let some why ← noReseed b then return .fail why
    if (← heldNow 0) || (← holdsLogged) != b.holds then return .fail s!"the standby held its copy during a normal planned switch ({← holdText 0})"
    if (← failclosedLogged) != b.failclosed then return .fail "the standby failed closed during a normal planned switch"
    if (← statusNat 0 "retire_drained").getD 0 != b.drained + 1 then
      return .fail s!"the old master's tail was not read to its end and acknowledged once (retire_drained {b.drained} -> {(← statusNat 0 "retire_drained").getD 0})"
    -- the old master's own report, while it lived
    let started := (o.samples.map (·.started)).foldl max 0
    let acked := (o.samples.map (·.acked)).foldl max 0
    let limit := (o.samples.map (·.limitExceeded)).foldl max 0
    c.event s!"old master {o.oldPod}: {o.samples.length} readings, retirings started {started}, acked {acked}, limit_exceeded {limit}, retiring for at most {longestRetiring o.samples} ms"
    if started > 0 && limit != 0 then return .fail s!"the old master reports its retiring ended at a limit ({limit}) in a normal switch"
    if started > 0 && acked == 0 then
      -- the pod can end between the ack and the next reading: only a retiring that is still open at the last reading is an error
      if (o.samples.getLast?.map (·.retiring)).getD 0 == 1 then
        return .fail "the old master was still retiring at its last reading and never counted an ack"
    verifyEqual c (ackedOf o.res) >>= fun | some why => return .fail why | none => return .pass

/-! ## R1 -/

private def cutBetween (sIp mIp : String) : IO (Except String (List CutRule)) := do
  let nodes ← kindNodes
  match ← installCuts (podCutRules nodes sIp mIp) with
  | .ok rules => return .ok rules
  | .error (why, part) =>
    removeCuts part
    return .error why

private def r1 : IO TestResult := do
  let c := ctx "r1-standby-cut-off"
  if let some why ← awaitStandby then return .fail why
  let b ← before
  let sIp ← standbyIp
  let cuts ← IO.mkRef ([] : List CutRule)
  let cutErr ← IO.mkRef (none : Option String)
  let disturb := fun (m0 mIp : String) => do
    match ← cutBetween sIp mIp with
    | .ok rules =>
      cuts.set rules
      c.event s!"cut {sIp} <-> {mIp} (the standby and the old master {m0}); the switch starts"
    | .error why => cutErr.set (some why)
  let r ← switchUnderLoad c "r1" disturb (fun _ => IO.asTask (pure ()))
  -- the cut stays past the retiring (30 s) and the hold (30 s) of the new master's hello
  IO.sleep 45000
  removeCuts (← cuts.get)
  if let some why ← cutErr.get then
    return .fail (notSetUp s!"could not cut the standby from the old master: {why}")
  match r with
  | .error e => return .fail e
  | .ok o =>
    if !o.moved then return .fail (notSetUp s!"the master did not move away from {o.oldPod}")
    if let some why ← judgeWrites c o false then return .fail why
    -- the old master's retiring ended within its limit
    let longest := longestRetiring o.samples
    c.event s!"old master {o.oldPod}: {o.samples.length} readings, retiring for at most {longest} ms (limit {drainMs} ms), last reading {(o.samples.getLast?.map fun s => s!"retiring {s.retiring}, acked {s.acked}, deadline {s.deadline}, conn_error {s.connError}, other {s.other}").getD "none"}"
    if longest > drainMs + slackMs then
      return .fail s!"the old master kept retiring for {longest} ms, past its {drainMs} ms limit"
    -- the standby: its hold, not a re-seed
    let held ← waitForCondition "the standby holds partition 0" 240 (heldNow 0)
    if !held then
      return .fail s!"the standby did not hold although it could not read the old master's tail ({← holdText 0}; continued_count {b.cont} -> {(← statusNat 0 "continued_count").getD 0}; status {(← status 0).getD "none"})"
    if let some why ← noReseed b then return .fail why
    c.event s!"held: {← holdText 0}; retire_holds {b.holds0} -> {(← statusNat 0 "retire_holds").getD 0}, retire_hold_timeouts {b.holdTimeouts} -> {(← statusNat 0 "retire_hold_timeouts").getD 0}, retire_drained {b.drained} -> {(← statusNat 0 "retire_drained").getD 0}"
    if ((← statusField 0 "hold_reason").getD "-") == "-" then return .fail "the hold has no reason"
    -- the new master's hello waited for the old tail (it was held), the tail was never acknowledged, and the hello was adopted
    -- when the stuck old session ended (the standby's read timeout) or at the hold's limit: whichever came first
    if (← statusNat 0 "retire_holds").getD 0 < b.holds0 + 1 then
      return .fail "the new master's hello was not held while the old session was alive (retire_holds did not grow)"
    if (← statusNat 0 "retire_drained").getD 0 != b.drained then
      return .fail "the old master's tail was acknowledged although the standby was cut off from it"
    if let some why ← settle c then return .fail why
    verifyEqual c (ackedOf o.res) >>= fun | some why => return .fail why | none => return .pass

/-! ## R2 -/

private def r2 : IO TestResult := do
  let c := ctx "r2-standby-killed-around-v1"
  if let some why ← awaitStandby then return .fail why
  let b ← before
  let during := fun (_ : String) => IO.asTask do
    IO.sleep 3000
    killStandby
  let r ← switchUnderLoad c "r2" (fun _ _ => pure ()) during
  match r with
  | .error e => return .fail e
  | .ok o =>
    if !o.moved then return .fail (notSetUp s!"the master did not move away from {o.oldPod}")
    if let some why ← judgeWrites c o false then return .fail why
    -- the standby came back by itself (its script restarts it): continued or held, never a re-seed
    let settled ← waitForCondition "the standby is following or holds partition 0" 300 do
      return (← following 0) || (← heldNow 0)
    if !settled then return .fail s!"the standby neither follows nor holds after its restart (status {(← status 0).getD "none"})"
    if let some why ← noReseed b then return .fail why
    let continued : Bool := decide ((← statusNat 0 "continued_count").getD 0 > b.cont)
    let heldNow0 ← heldNow 0
    let holdTxt ← holdText 0
    c.event s!"after the kill: {if heldNow0 then s!"held ({holdTxt})" else "following (the tail was finished first or the receipt covered the copy)"}; continued {continued}"
    if heldNow0 && ((← statusField 0 "hold_reason").getD "-") == "-" then return .fail "the hold has no reason"
    if let some why ← settle c then return .fail why
    verifyEqual c (ackedOf o.res) >>= fun | some why => return .fail why | none => return .pass

/-! ## R3 -/

private def copyOf (p : Nat) : IO (Option (List (String × String))) := standbyCopy p

private def r3 : IO TestResult := do
  let c := ctx "r3-old-master-force-deleted"
  if let some why ← awaitStandby then return .fail why
  let b ← before
  let sIp ← standbyIp
  let some keysBefore ← copyOf 0 | return .fail (unobservable "the standby's copy of partition 0 could not be dumped")
  let cuts ← IO.mkRef ([] : List CutRule)
  let cutErr ← IO.mkRef (none : Option String)
  let disturb := fun (m0 mIp : String) => do
    match ← cutBetween sIp mIp with
    | .ok rules =>
      cuts.set rules
      c.event s!"cut {sIp} <-> {mIp} (the standby and the old master {m0}): its tail can never be read"
    | .error why => cutErr.set (some why)
  -- the old master is force-deleted (override annotation, grace 0) as soon as the new master is in the map
  let during := fun (m0 : String) => IO.asTask do
    let _ ← waitForCondition "the new master is in the map" 300 do
      match ← master 0 with
      | some (q, _) => return q != m0
      | none => return false
    forceDeletePod m0
  let r ← switchUnderLoad c "r3" disturb during
  IO.sleep 45000
  removeCuts (← cuts.get)
  if let some why ← cutErr.get then
    return .fail (notSetUp s!"could not cut the standby from the old master: {why}")
  match r with
  | .error e => return .fail e
  | .ok o =>
    if !o.moved then return .fail (notSetUp s!"the master did not move away from {o.oldPod}")
    if let some why ← judgeWrites c o false (forced := true) then return .fail why
    let held ← waitForCondition "the standby holds partition 0" 240 (heldNow 0)
    if !held then
      return .fail s!"the standby did not hold although the old master was deleted before it could read its tail ({← holdText 0}; status {(← status 0).getD "none"})"
    if let some why ← noReseed b then return .fail why
    c.event s!"held with a reason: {← holdText 0}"
    if ((← statusField 0 "hold_reason").getD "-") == "-" then return .fail "the hold has no reason"
    -- the copy is not replaced: every key it had before the switch is still there with its value (the writes it
    -- applied from the old master before the cut and the hold are extra keys, allowed); and it is untouched while
    -- held: a second dump 30 s later is the same copy
    let some keysHeld ← copyOf 0 | return .fail (unobservable "the held copy could not be dumped")
    c.event s!"copy keys before the switch {keysBefore.length}, at the hold {keysHeld.length}"
    let (changed, _) := diffCopies keysBefore keysHeld
    if changed != 0 || keysHeld.length < keysBefore.length then
      return .fail s!"the held copy lost or changed what the standby had before the switch (changed or missing {changed}, keys {keysBefore.length} -> {keysHeld.length}): it was replaced"
    IO.sleep 30000
    let some keysLater ← copyOf 0 | return .fail (unobservable "the held copy could not be dumped again")
    let (changed2, extra2) := diffCopies keysHeld keysLater
    c.event s!"the held copy 30 s later: keys {keysLater.length}, changed {changed2}, extra {extra2}"
    if changed2 != 0 || extra2 != 0 || keysLater.length != keysHeld.length then
      return .fail s!"the standby changed its copy while held (changed {changed2}, extra {extra2}, keys {keysHeld.length} -> {keysLater.length})"
    if let some why ← settle c then return .fail why
    verifyEqual c (ackedOf o.res) >>= fun | some why => return .fail why | none => return .pass

/-- Set when R0 fails: the baseline is missing and every later test would only report that. -/
initialize baselineFailed : IO.Ref Bool ← IO.mkRef false

private def watched (isR0 : Bool) (run : IO TestResult) : IO TestResult := do
  if !isR0 && (← baselineFailed.get) then
    return .fail "R0 failed (no baseline of a normal planned switch): not repeating, see the state printed there"
  let r ← run
  if let .fail why := r then
    dumpDialState why
    if isR0 then baselineFailed.set true
  return r

def suite : TestSuite := {
  name := "wal-standby-retire"
  setup := do
    baselineStallUs.set 0
    baselineFailed.set false
    setupDial
  onFailure := onFailureDial
  teardown := teardownDial
  tests := [
    { name := "R0: a planned switch under write load with a healthy standby: the old master hands over its tail (retire_drained +1), the chain continues, no hold, no re-seed, 0 write errors, copies equal; the baseline master-less window", run := watched true r0 },
    { name := "R1: the standby is cut off from the old master across the switch: 0 write errors, a baseline window, the old master's retiring ends within its limit, the new hello is held then adopted at the limit, the standby HOLDS (no re-seed), then equal after the user's reset", run := watched false r1 },
    { name := "R2: the standby is SIGKILLed around V1: 0 write errors, a baseline window, no re-seed; it continues or holds with a reason, then equal", run := watched false r2 },
    { name := "R3: the old master is force-deleted (delete-override) while the standby cannot read its tail: write errors reported (its connections are cut), 0 ACKed writes missing, a baseline window, the standby HOLDS with a reason and its copy is intact, then equal after the user's reset", run := watched false r3 }
  ]
}

end FlareOperator.E2E.Tests.WalStandbyRetire

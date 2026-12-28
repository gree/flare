/-
  UnitTestsPass.lean - checks for flare-operator-slow-reconcile: the per-node
  reads of a gate decision (fresh every decision, concurrent within one), the
  version nudge, the lease keeper and the Service selector patch.
-/
import FlareOperator.Operator.Parallel
import FlareOperator.Operator.FreshGate
import FlareOperator.Operator.LeaseKeeper
import FlareOperator.StateMachine.VersionNudge
import FlareOperator.StateMachine.ServiceSelector
import FlareOperator.StateMachine.ConfSignal

namespace FlareOperator.UnitTestsPass

open FlareOperator.Parallel
open FlareOperator.LeaseKeeper
open FlareOperator.K8s
open FlareOperator.RebuildConcurrency

private def has (h n : String) : Bool := (h.splitOn n).length > 1

private def node (r : FlareRole) (st : FlareState) (p : Int) (nm : String) : FlareNode :=
  { serverName := nm, serverPort := 12121, role := r, state := st, partition := p, lastMasterOf := -1 }

private def stateOf (l : List (String × FlareNode)) : FlareClusterState :=
  ({ nodeMap := l } : FlareClusterState).rebuildPartitionMap

/-- Two gate decisions of ONE pass (the FSM commits twice), each admitting a
    new assignment. `x` is an Active member catching up at boot whose stats the
    map does not show: idle at the first read, a running reconstruction at the
    second. Returns (nodes admitted at gate 1, at gate 2, reads made). -/
private def twoGates : IO (List String × List String × Nat) := do
  let m0 := ("m0", node .Master .Active 0 "m0")
  let x := ("x", node .Slave .Active 0 "x")
  let before1 := stateOf [m0, x, ("a", node .Proxy .Active (-1) "a")]
  let after1 := stateOf [m0, x, ("a", node .Slave .Prepare 0 "a")]
  let before2 := stateOf [m0, x, ("a", node .Proxy .Active (-1) "a"), ("b", node .Proxy .Active (-1) "b")]
  let after2 := stateOf [m0, x, ("a", node .Proxy .Active (-1) "a"), ("b", node .Slave .Prepare 0 "b")]
  let started ← IO.mkRef false
  let reads ← IO.mkRef (0 : Nat)
  -- the observation function: x idle until its reconstruction starts
  let observe (st : FlareClusterState) : IO (List (String × Obs)) := do
    let obs ← Parallel.readFresh (st.nodeMap.map (·.1)) fun k => do
      reads.modify (· + 1)
      pure (if k == "x" && (← started.get) then Obs.running else Obs.idle)
    pure obs
  let admitted := fun (v : FreshGate.Verdict) (k : String) =>
    ((v.decision.state.lookupNode k).map (·.role)) == some FlareRole.Slave
  let v1 ← FreshGate.decide (observe before1) [] before1 after1 1 1
  -- flared starts x's reconstruction between the two gates of the pass
  started.set true
  let v2 ← FreshGate.decide (observe before2) [] before2 after2 1 1
  pure ((if admitted v1 "a" then ["a"] else []), (if admitted v2 "b" then ["b"] else []), ← reads.get)

/-- Read `keys` for `decisions` gate decisions, each reading them together;
    returns (reads made, longest single decision in ms). -/
private def gateReads (keys : List String) (decisions : Nat) (delayMs : UInt32) : IO (Nat × Nat) := do
  let reads ← IO.mkRef (0 : Nat)
  let mut worst := 0
  for _ in [0:decisions] do
    let t0 ← IO.monoMsNow
    let _ ← Parallel.readFresh keys fun _ => do reads.modify (· + 1); IO.sleep delayMs; pure 7
    worst := max worst ((← IO.monoMsNow) - t0)
  pure (← reads.get, worst)

/-- A keeper run on a fake clock: a pass of `passMs` with `periodMs` between
    renews, the API answering `answer t`. Returns (lost reason, the longest
    time the lease went without an accepted renew). -/
private def simulate (passMs periodMs leaseMs deadlineMs : Nat) (answer : Nat → Renewal)
    : IO (Option String × Nat) := do
  let clock ← IO.mkRef (0 : Nat)
  let lastOk ← IO.mkRef (0 : Nat)
  let maxGap ← IO.mkRef (0 : Nat)
  let lost ← IO.mkRef (none : Option String)
  let renew : IO Renewal := do
    let t ← clock.get
    let r := answer t
    if r == .renewed then
      maxGap.modify (max (t - (← lastOk.get)))
      lastOk.set t
    pure r
  let done : IO Bool := do pure ((← clock.get) ≥ passMs || (← lost.get).isSome)
  run renew clock.get (do pure (some 0)) (fun ms => clock.modify (· + ms)) done
    (fun why => lost.set (some why)) leaseMs periodMs deadlineMs 0
  maxGap.modify (max ((← clock.get) - (← lastOk.get)))
  pure (← lost.get, ← maxGap.get)

/-- The first-build wait's keeper handing over to the normal loop. The wait
    ends at t = 0; initialisation (server start, ledger load, ...) takes
    `initMs`; then the normal loop renews once (`loopAnswer`). With
    `handoff` the wait keeper runs until that renew was accepted
    (`handsOver`); without it (the old behaviour) it stopped at t = 0.
    Returns (lost reason, longest time without an accepted renew). -/
private def simulateHandoff (initMs periodMs leaseMs : Nat) (handoff : Bool) (loopAnswer : Nat → Renewal)
    : IO (Option String × Nat) := do
  let clock ← IO.mkRef (0 : Nat)
  let lastOk ← IO.mkRef (0 : Nat)
  let maxGap ← IO.mkRef (0 : Nat)
  let lost ← IO.mkRef (none : Option String)
  let handed ← IO.mkRef (!handoff)
  let accepted : Nat → IO Unit := fun t => do
    maxGap.modify (max (t - (← lastOk.get)))
    lastOk.set t
  let renew : IO Renewal := do
    let t ← clock.get
    accepted t
    pure .renewed
  -- the normal loop's first renew happens once initialisation is over
  let done : IO Bool := do
    if (← handed.get) then return true
    let t ← clock.get
    if t ≥ initMs then
      let r := loopAnswer t
      if r == .renewed then accepted t
      if handsOver r then handed.set true
    pure ((← handed.get) || (← lost.get).isSome)
  run renew clock.get (pure none) (fun ms => clock.modify (· + ms)) done
    (fun why => lost.set (some why)) leaseMs periodMs 0 0
  -- after the handoff the normal loop's keeper takes over; the old behaviour
  -- left the interval from the last renew to the loop's first one open
  accepted (max (← clock.get) initMs)
  pure (← lost.get, ← maxGap.get)

def results : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  -- every gate decision reads the nodes fresh, each node once, together
  let keys := ["n0", "n1", "n2", "n3", "n4", "n5"]
  let (reads5, worst5) ← gateReads keys 5 200
  r := r ++ [(s!"fresh gate reads: six nodes decided five times are read once per decision (30 reads), each decision about one delay (worst {worst5} ms of 200 ms reads, not 1200)",
              reads5 == 30 && worst5 < 600)]
  let (g1, g2, nreads) ← twoGates
  r := r ++ [("fresh gate: a reconstruction that starts between two assignment gates of one pass HOLDS the second assignment (gate 1 admitted a, gate 2 held b)",
              g1 == ["a"] && g2 == [] && nreads == 7)]
  let m0 := ("m0", node .Master .Active 0 "m0")
  let calm := stateOf [m0, ("a", node .Proxy .Active (-1) "a")]
  let noNew ← FreshGate.decide (do throw (IO.userError "must not read")) [] calm calm 1 1
  r := r ++ [("fresh gate: a decision with no new assignment reads no node", !noNew.read && noNew.running.isEmpty)]
  -- concurrent: 6 reads of 200 ms take about 200 ms, not 1200 ms; order kept
  let t0 ← IO.monoMsNow
  let out ← parMapIO [0, 1, 2, 3, 4, 5] fun i => do IO.sleep 200; pure (i * 10)
  let dt := (← IO.monoMsNow) - t0
  r := r ++ [(s!"parallel reads: six 200 ms reads finish in under 600 ms (took {dt} ms) and keep their order",
              out == [0, 10, 20, 30, 40, 50] && dt < 600)]
  let t1 ← IO.monoMsNow
  let outC ← parMapIO (chunk := 2) [0, 1, 2, 3] fun i => do IO.sleep 200; pure i
  let dtC := (← IO.monoMsNow) - t1
  r := r ++ [(s!"parallel reads: a chunk of 2 runs four 200 ms reads in two rounds (took {dtC} ms)",
              outC == [0, 1, 2, 3] && dtC ≥ 380 && dtC < 700)]
  let failed ← (do
      let _ ← parMapIO [1, 2, 3] fun (i : Nat) => do
        if i == 2 then throw (IO.userError "boom") else pure i
      pure false) <|> pure true
  r := r ++ [("parallel reads: a failing read raises its error after the others finished", failed)]
  -- version nudge: 7 commits of one pass
  let commits := fun (changed allActive : Bool) => Id.run do
    let mut nudged := false
    let mut adv := 0
    for _ in [0:7] do
      if VersionNudge.advance changed allActive nudged then
        adv := adv + 1
        nudged := true
    return adv
  r := r ++ [("version: nothing changed and a node rebuilding — 7 commits advance the version once (was 7 a pass)", commits false false == 1)]
  r := r ++ [("version: nothing changed and every node Active — the version stays", commits false true == 0)]
  r := r ++ [("version: a real change advances at its commit",
              VersionNudge.advance true true true && VersionNudge.advance true false true)]
  r := r ++ [("version: the pass after a nudge nudges again while a node is not Active",
              VersionNudge.advance false false false)]
  -- lease keeper
  let lease := 15000
  let (lost1, gap1) ← simulate 31000 5000 lease 180000 fun _ => .renewed
  r := r ++ [(s!"lease: a 31 s pass with the keeper renewing every 5 s never goes {lease} ms without a renewal (longest gap {gap1} ms), not lost",
              lost1 == none && gap1 ≤ 5000)]
  -- 300000 renews: at 416 bytes each that would be 120 MiB of stack, so a
  -- keeper whose loop grows the stack per renew overflows here (production:
  -- an 8 MiB stack, 16-26 hours)
  let (lostDeep, gapDeep) ← simulate (300000 * 3000) 3000 lease 0 fun _ => .renewed
  r := r ++ [("lease: 300000 renews in one keeper run keep the stack flat (the recursive keeper overflowed after ~20000) and stay held",
              lostDeep == none && gapDeep ≤ 3000)]
  let (lost2, _) ← simulate 31000 5000 lease 180000 fun t => if t < 10000 || t > 15000 then .renewed else .failed
  r := r ++ [("lease: a 10 s API outage inside the lease is not a loss", lost2 == none)]
  let (lost3, _) ← simulate 60000 5000 lease 180000 fun t => if t < 10000 then .renewed else .failed
  r := r ++ [("lease: no accepted renew for the whole lease is lost (fail closed)",
              match lost3 with | some w => has w "no renew was accepted" | none => false)]
  let (lost4, _) ← simulate 60000 5000 lease 180000 fun t => if t < 20000 then .renewed else .otherHolder
  r := r ++ [("lease: another holder is lost at once (split-brain: the process exits)",
              match lost4 with | some w => has w "another holder" | none => false)]
  let (lost5, _) ← simulate 400000 5000 lease 60000 fun _ => .renewed
  r := r ++ [("lease: a pass past its deadline stops renewing and is lost (a stuck pass does not keep leadership)",
              match lost5 with | some w => has w "deadline" | none => false)]
  r := r ++ [("lease: decide — renewed keeps; failed keeps until the lease age; other holder loses",
              decide .renewed 0 lease 0 0 == .keep && decide .failed 14999 lease 0 0 == .keep
                && decide .failed 15000 lease 0 0 != .keep && decide .otherHolder 0 lease 0 0 != .keep)]
  let own := "flare-operator-77567ddf47-wqjzc"
  r := r ++ [("lease: a lease that has not run out is never taken, whatever the holder's pod state (a NotFound pod can still run); an expired one is taken",
              !mayTakeOver own "flare-operator-77567ddf47-abcde" false
                && !mayTakeOver own "e2e-foreign-holder" false
                && mayTakeOver own "flare-operator-77567ddf47-abcde" true
                && mayTakeOver own "e2e-foreign-holder" true
                && !mayTakeOver own own true)]
  -- clean shutdown: the lease is released after the leader stopped acting
  -- (a pass of three gated actions; the SIGTERM arrives after the first)
  let evs ← IO.mkRef ([] : List String)
  let termAt := 1
  let mut terminating := false
  let mut released := false
  let mut tick := 0
  for _ in [0:4] do
    if released then break
    if termWatch 0 termBoundMs terminating == .release then
      evs.modify (· ++ ["release"])
      released := true
      break
    for a in [0:3] do
      if tick == termAt && a == 1 then terminating := true
      if mayAct terminating then evs.modify (· ++ [s!"act"]) else evs.modify (· ++ ["refused"])
    tick := tick + 1
  let evl ← evs.get
  let relIdx := (evl.findIdx? (· == "release")).getD 0
  r := r ++ [(s!"lease release: after a SIGTERM no gated action starts, and the release comes after the last action of the pass ({evl})",
              evl == ["act", "act", "act", "act", "refused", "refused", "release"]
                && !(evl.drop (relIdx + 1)).any (· == "act"))]
  r := r ++ [("lease release: a pass that is still running waits; at its boundary it releases; past the bound it gives up without a release",
              termWatch 3000 termBoundMs false == .wait && termWatch 0 termBoundMs true == .release
                && termWatch termBoundMs termBoundMs false == .giveUp && termWatch 99999 termBoundMs true == .release
                && termBoundMs < lease)]
  r := r ++ [("lease release: only a lease that still names this pod is released (a standby that took it is left alone)",
              mayRelease own own && !mayRelease own "flare-operator-77567ddf47-abcde" && !mayRelease own "" && !mayRelease "" "")]
  let patch := releasePatch own "4711" "2026-01-01T00:00:00.000000Z"
  r := r ++ [("lease release: the patch tests the observed resourceVersion and the holder, clears the holder, expires the lease, and leaves leaseTransitions alone",
              has patch "\"path\":\"/metadata/resourceVersion\",\"value\":\"4711\""
                && has patch s!"\"path\":\"/spec/holderIdentity\",\"value\":\"{own}\""
                && has patch "\"op\":\"replace\",\"path\":\"/spec/holderIdentity\",\"value\":\"\""
                && has patch "leaseDurationSeconds\",\"value\":1"
                && !has patch "leaseTransitions")]
  r := r ++ [("lease release: a standby takes a released lease (holder cleared, expired) at once; a crash (lease not released, not expired) is still waited out; a failed release falls back to expiry",
              mayTakeOver "standby-pod" "" true && !mayTakeOver "standby-pod" own false
                && mayTakeOver "standby-pod" own true)]
  -- first-build wait: handoff of the Lease to the normal loop
  let (hl1, hg1) ← simulateHandoff 40000 5000 lease true fun _ => .renewed
  r := r ++ [(s!"lease handoff: a 40 s initialisation after the wait is covered by the wait keeper until the loop's first accepted renew (longest gap {hg1} ms of {lease} ms)",
              hl1 == none && hg1 ≤ 5000)]
  let (_, hg0) ← simulateHandoff 40000 5000 lease false fun _ => .renewed
  r := r ++ [(s!"lease handoff: stopping the wait keeper when the wait ends (the old behaviour) leaves a gap past the lease ({hg0} ms), the case this prevents",
              decide (hg0 > lease))]
  let (hl2, hg2) ← simulateHandoff 40000 5000 lease true fun t => if t < 50000 then .failed else .renewed
  r := r ++ [(s!"lease handoff: a loop renew that fails does not end the wait keeper (still renewing, longest gap {hg2} ms)",
              hl2 == none && hg2 ≤ 5000)]
  r := r ++ [("lease handoff: only an accepted renew hands over; another holder or a failed renew does not",
              handsOver .renewed && !handsOver .failed && !handsOver .otherHolder)]
  -- service selector
  let shape4 := ServiceSelector.parseShape "flare-prod-nodes-1|RequireDualStack|[\"IPv4\",\"IPv6\"]"
  r := r ++ [("service: the shape is read from one get",
              shape4 == some { selector := some "flare-prod-nodes-1", ipFamilyPolicy := "RequireDualStack", ipFamilies := ["IPv4", "IPv6"] }
                && ServiceSelector.parseShape "|SingleStack|[\"IPv4\"]" == some { selector := none, ipFamilyPolicy := "SingleStack", ipFamilies := ["IPv4"] }
                && ServiceSelector.parseShape "garbage" == none)]
  r := r ++ [("service: no patch when the selector already names the master's pod; a patch otherwise or when unreadable",
              !ServiceSelector.needsPatch shape4 "flare-prod-nodes-1" && ServiceSelector.needsPatch shape4 "flare-prod-nodes-2"
                && ServiceSelector.needsPatch none "x")]
  let sel := ServiceSelector.selectorPatch "flare-prod-nodes-1"
  r := r ++ [("service: the patch sent first carries the selector and no ip family / dual-stack field",
              has sel "statefulset.kubernetes.io/pod-name" && !has sel "ipFamil" && !has sel "DualStack" && !has sel "IPv6")]
  let err := "The Service \"flare-prod-0\" is invalid: \n* spec.ipFamilyPolicy: Invalid value: \"RequireDualStack\": this cluster is not configured for dual-stack services\n* spec.ipFamilies[1]: Invalid value: \"IPv6\": not configured on this cluster"
  let fb := ServiceSelector.singleStackPatch shape4 "flare-prod-nodes-1"
  r := r ++ [("service: the dual-stack refusal is recognised (and another error is not); the retry is SingleStack with the Service's own first family, no IPv6",
              ServiceSelector.dualStackUnsupported err && !ServiceSelector.dualStackUnsupported "connection refused"
                && (match fb with | some p => has p "\"ipFamilyPolicy\":\"SingleStack\"" && has p "[\"IPv4\"]" && !has p "IPv6" | none => false)
                && (ServiceSelector.singleStackPatch none "x").isNone)]
  r := r ++ [("service: a refused service is not tried again within the backoff, then is",
              ServiceSelector.inBackoff 29999 30000 && !ServiceSelector.inBackoff 30000 30000)]
  -- config rewrite signal: once per pod, only when its file has the new content
  let pc (k : String) (l : Bool) : ConfSignal.PodConf := { key := k, landed := l }
  let six := ["p0","p1","p2","p3","p4","p5"].map (pc · false)
  r := r ++ [("conf signal: right after the write (no pod has the new file) nobody is signalled",
              (ConfSignal.toSignal [] six).isEmpty && !ConfSignal.complete [] six)]
  let half := ["p0","p1","p2"].map (pc · true) ++ ["p3","p4","p5"].map (pc · false)
  r := r ++ [("conf signal: only the pods whose file landed are signalled, and the rewrite is not finished",
              (ConfSignal.toSignal [] half).map (·.key) == ["p0","p1","p2"] && !ConfSignal.complete ["p0","p1","p2"] half)]
  let all6 := ["p0","p1","p2","p3","p4","p5"].map (pc · true)
  r := r ++ [("conf signal: a pod already signalled is not signalled again (one round per rewrite); the rest follow",
              (ConfSignal.toSignal ["p0","p1","p2"] all6).map (·.key) == ["p3","p4","p5"]
                && (ConfSignal.toSignal (all6.map (·.key)) all6).isEmpty)]
  r := r ++ [("conf signal: finished only when every listed pod was signalled; an empty listing never is",
              ConfSignal.complete (all6.map (·.key)) all6 && !ConfSignal.complete [] []
                && !ConfSignal.complete ["p0","p1","p2","p3","p4"] all6)]
  r := r ++ [("conf signal: a replaced pod (new uid) is a new pod and is signalled once",
              (ConfSignal.toSignal ["p0|u1"] [pc "p0|u2" true]).map (·.key) == ["p0|u2"])]
  -- at most once per uid: one exec step of the rule, as the bridge composes it.
  -- (listed key, uid read before, uid read after, the uid that really got the
  -- signal, exec reply ok) -> (recorded keys, uids signalled, warnings)
  let step (att : List String) (key : String) (before after : Option String)
      (recv : String) (ok : Bool) : List String × List String × Nat :=
    let uid := (key.splitOn "|").getD 1 ""
    let name := (key.splitOn "|").headD ""
    if !ConfSignal.sameIncarnation uid before then (att, [], 0)
    else
      let a1 := ConfSignal.recordAttempt att key
      let a2 := (ConfSignal.afterExecKeys name uid after).foldl ConfSignal.recordAttempt a1
      (a2, [recv], if ok then 0 else 1)
  -- ambiguous exec: the signal arrived, the reply was lost
  let (a1, sent1, w1) := step [] "p0|uA" (some "uA") (some "uA") "uA" false
  let tick2 := ConfSignal.toSignal a1 [pc "p0|uA" true]
  let tickLate := ConfSignal.toSignal a1 [pc "p0|uA" true]
  r := r ++ [("conf signal: an ambiguous exec is recorded before it, warned, and not resent by the next ticks",
              a1 == ["p0|uA"] && sent1 == ["uA"] && w1 == 1 && tick2.isEmpty)]
  r := r ++ [("conf signal: an ambiguous pod is NEVER resent, however late (at most once), and the rewrite finishes",
              tickLate.isEmpty
                && (ConfSignal.toSignal a1 [pc "p0|uA" true, pc "p1|uB" true]).map (·.key) == ["p1|uB"]
                && ConfSignal.finished ["p0|uA"] [("p0|uA", 1)] [] [pc "p0|uA" true]
                && ConfSignal.finished ["p0|uA"] [] [] [pc "p0|uA" true])]
  -- replacement BEFORE the exec: the uid read now is B, nothing goes to A
  let (a3, sent3, _) := step [] "p0|uA" (some "uB") (some "uB") "uB" true
  let tick3 := ConfSignal.toSignal a3 [pc "p0|uB" true]
  r := r ++ [("conf signal: replaced before the exec: no signal for A, nothing recorded for A, B is decided on its own",
              a3.isEmpty && sent3.isEmpty && tick3.map (·.key) == ["p0|uB"])]
  r := r ++ [("conf signal: a pod whose read fails before the exec is not signalled and not recorded (decided again next tick)",
              (step [] "p0|uA" none none "uA" true) == ([], [], 0))]
  -- replacement AFTER the exec: A recorded, the signal may have hit B, B is recorded too
  let (a4, sent4, _) := step [] "p0|uA" (some "uA") (some "uB") "uB" true
  let tick4 := ConfSignal.toSignal a4 [pc "p0|uB" true]
  r := r ++ [("conf signal: replaced after the exec: A is recorded, B is never signalled a second time",
              a4 == ["p0|uA", "p0|uB"] && sent4.length == 1 && tick4.isEmpty
                && (ConfSignal.toSignal a4 [pc "p0|uA" true]).isEmpty)]
  -- a pod created AFTER the rewrite whose first projection is still the OLD content (the kubelet
  -- projects asynchronously): not signalled and the rewrite not finished while the old file is
  -- mounted; once the new content lands it is signalled exactly once, then the rewrite finishes
  let newOld := [pc "p1|u1" true, pc "p0|uN" false]
  let newLanded := [pc "p1|u1" true, pc "p0|uN" true]
  let sig1 := ConfSignal.toSignal ["p1|u1"] newOld
  let sig2 := ConfSignal.toSignal ["p1|u1"] newLanded
  let sig3 := ConfSignal.toSignal ["p1|u1", "p0|uN"] newLanded
  r := r ++ [("conf signal: a pod created after the rewrite that mounted the OLD content first is not signalled or counted done until the new content lands, then signalled exactly once",
              sig1.isEmpty && !ConfSignal.complete ["p1|u1"] newOld
                && sig2.map (·.key) == ["p0|uN"]
                && sig3.isEmpty && ConfSignal.complete ["p1|u1", "p0|uN"] newLanded)]
  return r

end FlareOperator.UnitTestsPass

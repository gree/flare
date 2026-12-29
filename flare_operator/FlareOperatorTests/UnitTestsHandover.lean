/-
  UnitTestsHandover.lean — checks of StateMachine/Handover.lean, in their own
  module (its own C file: UnitTests.lean's single C file already takes most
  of the operator's build time). Called from UnitTests.run.
-/
import Lean.Data.Json
import FlareOperator.Kubectl
import FlareOperator.Operator.HandoverSupport
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.PromotionEvidence

namespace FlareOperator.UnitTestsHandover

open FlareOperator.K8s
open FlareOperator.Handover

private def node (name : String) (role : FlareRole) (st : FlareState) (part : Int) : FlareNode :=
  { serverName := name, serverPort := 12121, role := role, state := st, partition := part }

/-- 1 partition: m (master), s (slave), p (proxy). -/
private def pair : FlareClusterState :=
  { nodeMap := [("m:12121", node "m" .Master .Active 0), ("s:12121", node "s" .Slave .Active 0),
                ("p:12121", node "p" .Proxy .Active (-1))],
    partitionMap := [(0, { master := some "m:12121", slaves := ["s:12121"] })] }

private def fresh : Entry :=
  { partition := 0, oldMaster := "m:12121", successor := "s:12121", startedMs := 1000, phaseMs := 1000 }

private def okObs (now : Nat) : Obs :=
  { nowMs := now, successorEligible := true, oldBoot := some 7, droppedToSuccessor := some 3,
    failedToSuccessor := some 0, inFlightToSuccessor := some 0, oldMapVersion := some 0,
    preFwd := some PreFwd.clearOlder,
    successorBinding := some "u1|b1|c1" }

private def roleOf (s : FlareClusterState) (k : String) : Option (FlareRole × FlareState) :=
  (s.lookupNode k).map fun n => (n.role, n.state)

/-- The masterless phase has no pass boundary between "V1 applied" and the
    drain check (flare-handover-nomaster-window): `stepChain` reads the old
    master afresh once, only after V1 was seen applied, and every safety
    check of `step` still decides. -/
private def chainResults : List (String × Bool) := Id.run do
  let cfg : Config := {}
  let ccfg : Config := { continuation := true }
  let demoting : Entry :=
    { fresh with phase := .demoting, demotedMs := 1100, phaseMs := 1100, v1 := some 42, oldBoot := some 7,
                 dropped0 := some 3, failed0 := some 0, successorBinding := "u1|b1|c1" }
  let mut r : List (String × Bool) := []
  -- the fresh reading costs one read; `reads` counts them and returns `o`
  let run := fun (c : Config) (e : Entry) (o : Obs) (fo : Obs) =>
    ((stepChain c e o (fun _ => modify (· + 1) *> pure fo) : StateM Nat _).run 0)
  -- V1 applied, drain clean on the fresh reading: promoted in the same pass, one fresh read
  let ((e1, a1, mid1), n1) := run cfg demoting { okObs 1200 with oldMapVersion := some 42, inFlightToSuccessor := some 2 } (okObs 1210)
  r := r ++ [("chain: V1 applied and the fresh reading drained → promoting + send in the same pass (one fresh read, no second tick)",
              e1.phase == .promoting && a1 == .send && e1.drainProven && n1 == 1 && mid1.any (·.phase == .draining))]
  -- with the continuation the same pass prepares
  let ((e1c, a1c, _), _) := run ccfg demoting { okObs 1200 with oldMapVersion := some 42 } (okObs 1210)
  r := r ++ [("chain: continuation on — the same pass goes on to prepare",
              e1c.phase == .preparing && a1c == .prepare && e1c.drainProven)]
  -- V1 not applied: no fresh read, still demoting
  let ((e2, a2, mid2), n2) := run cfg demoting { okObs 1200 with oldMapVersion := some 41 } (okObs 1210)
  r := r ++ [("chain: V1 not yet applied — still demoting, no fresh read (the drain is never read before V1 is seen applied)",
              e2.phase == .demoting && a2 == .none && n2 == 0 && mid2.isNone)]
  -- fresh reading: still in flight / a drop / a failure / unreadable / another boot → not promoted
  let v1ok := { okObs 1200 with oldMapVersion := some 42 }
  let ((e3, a3, _), n3) := run cfg demoting v1ok { okObs 1210 with inFlightToSuccessor := some 1 }
  let ((e4, _, _), _) := run cfg demoting v1ok { okObs 1210 with droppedToSuccessor := some 4 }
  let ((e5, _, _), _) := run cfg demoting v1ok { okObs 1210 with failedToSuccessor := some 1 }
  let ((e6, _, _), _) := run cfg demoting v1ok { okObs 1210 with inFlightToSuccessor := none, droppedToSuccessor := none }
  let ((e7, a7, _), _) := run cfg demoting v1ok { okObs 1210 with oldBoot := some 8 }
  r := r ++ [("chain: forwards still in flight, a drop, a failure or an unreadable counter on the fresh reading keep it draining (next tick re-reads); a restarted old master aborts with the rollback map",
              e3.phase == .draining && a3 == .none && n3 == 1 && e4.phase == .draining && e5.phase == .draining
                && e6.phase == .draining && e7.phase == .aborted && a7 == .send)]
  -- Th: a drain observed clean on the fresh reading past the bound is still taken (as step does); a fresh one not clean past it aborts
  let ((e8, a8, _), _) := run cfg demoting { v1ok with nowMs := 1100 + 10000 + 50 } { okObs (1100 + 10100) with inFlightToSuccessor := some 1 }
  r := r ++ [("chain: past Th without a clean drain on the fresh reading aborts with the rollback map",
              e8.phase == .aborted && a8 == .send)]
  -- other phases are one plain step
  let draining := { demoting with phase := .draining }
  let ((e9, a9, mid9), n9) := run cfg draining (okObs 1300) (okObs 1310)
  let (e9', a9') := step cfg draining (okObs 1300)
  r := r ++ [("chain: only demoting → draining chains; a draining entry is stepped once (same result as step, no fresh read)",
              e9 == e9' && a9 == a9' && n9 == 0 && mid9.isNone)]
  -- the step after prepare: committingReplicas without V2 always asks for the targeted send, whatever was read
  let prep := afterPrepare { draining with phase := .preparing, drainProven := true } 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2")]
  let (c1, ca1) := step ccfg prep (okObs 1400)
  let (c2, ca2) := step ccfg prep { okObs 1400 with successorEligible := true, committedKeys := ["r1:12121"], zeroCommitProven := true, nowMs := 1100 + 10001 }
  r := r ++ [("chain: a prepared entry without V2 asks for sendTargeted on any reading (Main does it in the prepare's own tick)",
              c1.phase == .committingReplicas && ca1 == .sendTargeted && c2.phase == .committingReplicas && ca2 == .sendTargeted)]
  return r

/-- A draining entry whose drain is not proven at the first read is read again
    after a short pause, not a tick later (flare-handover-window-2s): same
    reads, same conditions, same bound, no extra state transition. -/
private def rereadResults : List (String × Bool) := Id.run do
  let cfg : Config := {}
  let demoting : Entry :=
    { fresh with phase := .demoting, demotedMs := 1100, phaseMs := 1100, v1 := some 42, oldBoot := some 7,
                 dropped0 := some 3, failed0 := some 0, successorBinding := "u1|b1|c1" }
  let draining := { demoting with phase := .draining }
  let v1ok := { okObs 1200 with oldMapVersion := some 42 }
  -- the fresh readings come from a script; a pause counts; `more` is `budget` re-reads
  let run := fun (e : Entry) (o : Obs) (script : List Obs) (budget : Nat) =>
    let st : StateM (List Obs × Nat × Nat) _ :=
      stepRereads cfg e o
        (fun _ => do
          let (l, p, m) ← get
          match l with
          | x :: rest => set (rest, p, m); pure x
          | [] => pure (match script.getLast? with | some x => x | none => o))
        (modify fun (l, p, m) => (l, p + 1, m))
        (do let (l, p, m) ← get; set (l, p, m + 1); pure (m < budget))
    (st.run (script, 0, 0))
  let inflight := fun (t n : Nat) => { okObs t with inFlightToSuccessor := some n }
  let mut r : List (String × Bool) := []
  -- proven after N short re-reads: 2 still in flight, then clean → promoting + send, 2 pauses
  let ((e1, a1, mid1), (_, p1, _)) := run demoting v1ok [inflight 1210 2, inflight 1320 1, inflight 1430 0] 50
  r := r ++ [("reread: forwards still in flight at the first read and the next — proven at the third read (after 2 short pauses) → promoting + send, drainProven",
              e1.phase == .promoting && a1 == .send && e1.drainProven && p1 == 2 && mid1.any (·.phase == .draining))]
  -- a draining entry (a later tick) re-reads the same way
  let ((e2, a2, mid2), (_, p2, _)) := run draining (inflight 1300 3) [inflight 1400 0] 50
  r := r ++ [("reread: a draining entry not proven at the tick's reading is read again after one pause and promoted (no chain intermediate)",
              e2.phase == .promoting && a2 == .send && p2 == 1 && mid2.isNone)]
  -- already proven: no pause at all
  let ((e3, _, _), (_, p3, _)) := run draining (okObs 1300) [okObs 1310] 50
  r := r ++ [("reread: a proven drain is taken on the first reading, no pause", e3.phase == .promoting && p3 == 0)]
  -- the conditions are the step's: a drop / a failure / unreadable counters keep re-reading; Th aborts
  let ((e4, a4, _), (_, p4, _)) := run draining (inflight 1300 1)
      [{ okObs 1400 with droppedToSuccessor := some 4 }, { okObs 1500 with failedToSuccessor := some 1 },
       { okObs 1600 with inFlightToSuccessor := none }, { okObs 1700 with oldBoot := some 8 }] 50
  r := r ++ [("reread: a drop, a failure, an unreadable counter keep it draining and re-reading (same conditions as step); a restarted old master aborts with the rollback map",
              e4.phase == .aborted && a4 == .send && p4 == 4)]
  let ((e5, a5, _), _) := run draining (inflight 1300 1) [inflight 1400 1, inflight (1100 + 10000 + 50) 1] 50
  r := r ++ [("reread: past Th without a proven drain aborts with the rollback map (Th is not shortened or extended)",
              e5.phase == .aborted && a5 == .send)]
  let ((e6, _, _), _) := run draining (inflight 1300 1) [inflight 1400 1, { okObs (1100 + 10050) with oldMapVersion := some 42 }] 50
  r := r ++ [("reread: a drain read clean past Th is taken (as step does)", e6.phase == .promoting)]
  -- the caller's budget ends the re-reads: still draining, nothing sent, no transition (the next tick resumes)
  let ((e7, a7, _), (_, p7, _)) := run draining (inflight 1300 1) [inflight 1400 1] 3
  r := r ++ [("reread: the caller's budget ends the re-reads; the entry stays draining with no action",
              e7.phase == .draining && a7 == .none && p7 == 3)]
  -- the re-reads are capped by Th / interval even when the clock never advances
  let ((e8, a8, _), (_, p8, _)) := run draining (inflight 1300 1) [inflight 1300 1] 100000
  r := r ++ [("reread: the count is capped (Th / 100 ms + 1) when the readings never advance",
              e8.phase == .draining && a8 == .none && p8 == 10000 / drainRereadMs + 1)]
  -- the log line's reason
  let why := drainPending draining { okObs 1300 with inFlightToSuccessor := some 2, failedToSuccessor := some 1 }
  let has := fun (sub : String) => (why.splitOn sub).length > 1
  r := r ++ [("reread: the pending reason carries the in-flight count, the failed counter vs baseline and the applied version",
              has "proxy_write_in_flight[s:12121]=2" && has "proxy_write_failed grew 0 -> 1"
                && has "map version applied 0 (V1 42)" && (drainPending draining (okObs 1300)) == "")]
  -- the successor's pre-forward evidence toward the old master gates V2 (T9, mixed releases)
  let stepWith := fun (p : Option PreFwd) => step {} draining { okObs 1300 with preFwd := p }
  let stays := fun (p : Option PreFwd) => let (e', a) := stepWith p; e'.phase == .draining && a == .none
  let goes := fun (p : Option PreFwd) => let (e', a) := stepWith p; e'.phase == .promoting && a == .send && e'.drainProven
  let older : PreFwd := PreFwd.clearOlder
  r := r ++ [("pre gate: a pre forward still queued or held toward an older old master (proxy_pre_in_flight > 0) keeps V2 back",
              stays (some { older with inFlight := 1 }) && stays (some { older with inFlight := 3, unanswered := 0 })
                && goes (some older))]
  -- no time releases: an unanswered attempt stays a hold however old it is, until the old master's process is newer
  r := r ++ [("pre gate: an attempt that ended unanswered is never released by time: 25 s, an hour, a day later V2 still waits (the old master's process is older than the send)",
              stays (some { older with unanswered := 1, unansweredAgeMs := some 0, oldAgeMs := some 90000000 })
                && stays (some { older with unanswered := 1, unansweredAgeMs := some 25001, oldAgeMs := some 90000000 })
                && stays (some { older with unanswered := 2, unansweredAgeMs := some 3600000, oldAgeMs := some 7200000 })
                && stays (some { older with unanswered := 1, unansweredAgeMs := some 86400000, oldAgeMs := some 90000000 }))]
  r := r ++ [("pre gate: an unanswered attempt whose age cannot be compared (the old master's age or the send age missing) is not retired",
              stays (some { older with unanswered := 1, unansweredAgeMs := some 99999999, oldAgeMs := none })
                && stays (some { older with unanswered := 1, unansweredAgeMs := none, oldAgeMs := some 1000 }))]
  r := r ++ [("pre gate: the old master's process is NEWER than the last unanswered send (restarted since): retired, V2 goes on; slack is read skew only",
              goes (some { older with unanswered := 3, unansweredAgeMs := some 60000, oldAgeMs := some 10000 })
                && stays (some { older with unanswered := 1, unansweredAgeMs := some 60000, oldAgeMs := some (60000 - preRetireSlackMs) })
                && goes (some { older with unanswered := 1, unansweredAgeMs := some 60000, oldAgeMs := some (60000 - preRetireSlackMs - 1) }))]
  r := r ++ [("pre gate: no unanswered attempt and nothing queued goes on (an answer, or nothing sent, leaves nothing behind)",
              goes (some { older with unanswered := 0, oldAgeMs := some 5 }))]
  r := r ++ [("pre gate: an old master that judges a marked pre by the mark (rc82) needs no gate: V2 goes on even with forwards queued or unanswered",
              goes (some { older with oldMarkAware := some true, inFlight := 4, unanswered := 2, unansweredAgeMs := some 1, oldAgeMs := some 9999999 }))]
  r := r ++ [("pre gate: an old master whose release cannot be told is treated as older (fail closed)",
              stays (some { older with oldMarkAware := none }) && stays (some { older with oldMarkAware := none, inFlight := 0, unanswered := 0 }))]
  r := r ++ [("pre gate: a reading of another boot of the successor, or before V1 was applied there, is not evidence (fail closed)",
              stays (some { older with sameBoot := false }) && stays (some { older with v1Applied := false })
                && stays (some { older with sameBoot := false, oldMarkAware := some true }) && stays (some { older with v1Applied := false, oldMarkAware := some true }))]
  r := r ++ [("pre gate: statistics missing (an older successor, an unreadable reply) wait, never read as zero (fail closed)",
              stays none && !preForwardClear none)]
  -- the bound (Th) still ends the wait: the existing abort and rollback
  let late := step {} draining { okObs (draining.demotedMs + ({} : Config).handoverMs) with preFwd := none }
  let late2 := step {} draining { okObs (draining.demotedMs + ({} : Config).handoverMs) with preFwd := some { older with inFlight := 2 } }
  let late3 := step {} draining { okObs (draining.demotedMs + ({} : Config).handoverMs) with preFwd := some { older with unanswered := 1, unansweredAgeMs := some 99000, oldAgeMs := some 99999 } }
  r := r ++ [("pre gate: at Th with the evidence missing, held or unanswered the handover aborts (rollback), it is never promoted",
              late.1.phase == .aborted && late.2 == .send && late2.1.phase == .aborted && late2.2 == .send
                && late3.1.phase == .aborted && late3.2 == .send && !late3.1.drainProven)]
  let has2 := fun (w sub : String) => (w.splitOn sub).length > 1
  r := r ++ [("pre gate: the pending reason names the queued count, the unanswered attempts or the missing statistics",
              has2 (drainPending draining { okObs 1300 with preFwd := some { older with inFlight := 2 } }) "proxy_pre_in_flight[old master]=2"
                && has2 (drainPending draining { okObs 1300 with preFwd := some { older with unanswered := 2, unansweredAgeMs := some 700, oldAgeMs := some 99999 } }) "2 pre attempt(s) to the old master ended unanswered"
                && has2 (drainPending draining { okObs 1300 with preFwd := none }) "not readable")]
  -- reading the evidence out of the two stats replies (HandoverSupport.preFwdOf)
  let st := fun (lines : List String) => String.intercalate "\n" (lines.map fun l => s!"STAT {l}") ++ "\nEND\n"
  let om := "old:11211"
  let succ0 := st ["reconstruction_boot_id 77", "proxy_pre_map_version 9", "node_map_version 12", "proxy_pre_in_flight 0"]
  let oldRc81 := st ["uptime 100", "node_map_version 9"]
  let oldRc82 := st ["uptime 100", "proxy_pre_in_flight 0"]
  let bound := "u1|77|c1"
  let rd := fun (sOut oOut : Option String) (b : String) (v1 : Option Nat) => FlareOperator.preFwdOf sOut oOut om b v1
  r := r ++ [("pre gate reading: a complete reply of the bound boot with V1 applied is read; the old master's release comes from ITS reply (the statistic present = rc82)",
              (rd (some succ0) (some oldRc81) bound (some 9)) == some { sameBoot := true, v1Applied := true, oldMarkAware := some false, oldAgeMs := some 101000 }
                && ((rd (some succ0) (some oldRc82) bound (some 9)).map (·.oldMarkAware)) == some (some true)
                && ((rd (some succ0) none bound (some 9)).map (·.oldMarkAware)) == some none)]
  r := r ++ [("pre gate reading: another boot than the bound one, a map below V1, no recorded V1 or no binding is not confirmed",
              ((rd (some succ0) (some oldRc81) "u1|78|c1" (some 9)).map (·.sameBoot)) == some false
                && ((rd (some succ0) (some oldRc81) bound (some 10)).map (·.v1Applied)) == some false
                && ((rd (some succ0) (some oldRc81) bound none).map (·.v1Applied)) == some false
                && ((rd (some succ0) (some oldRc81) "" (some 9)).map (·.sameBoot)) == some false)]
  r := r ++ [("pre gate reading: counts of the old master come from one reply; an absent destination is 0; a reply without the total (older flared) or an incomplete one is not known",
              let withDest := st ["reconstruction_boot_id 77", "proxy_pre_map_version 9", "proxy_pre_in_flight[old:11211] 2", "proxy_pre_in_flight 2",
                                  "proxy_pre_unanswered[old:11211] 3", "proxy_pre_unanswered_age_ms[old:11211] 4500"]
              (rd (some withDest) (some oldRc81) bound (some 9)).map (fun p => (p.inFlight, p.unanswered, p.unansweredAgeMs)) == some (2, 3, some 4500)
                && (rd (some succ0) (some oldRc81) bound (some 9)).map (fun p => (p.inFlight, p.unanswered, p.unansweredAgeMs)) == some (0, 0, none)
                && (rd (some (st ["reconstruction_boot_id 77", "proxy_pre_map_version 9"])) (some oldRc81) bound (some 9)).isNone
                && (rd (some "STAT proxy_pre_in_flight 0\n") (some oldRc81) bound (some 9)).isNone
                && (rd none (some oldRc81) bound (some 9)).isNone)]
  -- P1-4: V1 applied counts only if the version was read BEFORE the counts (proxy_pre_map_version, same reply)
  r := r ++ [("pre gate reading: V1 applied is the version read before the counts; the later node_map_version (12 here) or a reply without proxy_pre_map_version proves nothing",
              ((rd (some (st ["reconstruction_boot_id 77", "proxy_pre_map_version 8", "node_map_version 12", "proxy_pre_in_flight 0"])) (some oldRc81) bound (some 9)).map (·.v1Applied)) == some false
                && ((rd (some (st ["reconstruction_boot_id 77", "node_map_version 12", "proxy_pre_in_flight 0"])) (some oldRc81) bound (some 9)).map (·.v1Applied)) == some false
                && ((rd (some succ0) (some oldRc81) bound (some 9)).map (·.v1Applied)) == some true
                && ((rd (some succ0) (some oldRc81) bound (some 10)).map (·.v1Applied)) == some false)]
  -- P1-3: the successor must be read before the old master for the ages to be comparable
  r := r ++ [("pre gate: an unanswered attempt is retired only when the successor was read BEFORE the old master; otherwise (reverse, side by side) it is not, whatever the ages",
              stays (some { older with orderedReads := false, unanswered := 1, unansweredAgeMs := some 99000000, oldAgeMs := some 1000 })
                && goes (some { older with orderedReads := true, unanswered := 1, unansweredAgeMs := some 99000000, oldAgeMs := some 1000 })
                && goes (some { older with orderedReads := false, unanswered := 0 })
                && ((FlareOperator.preFwdOf (some succ0) (some oldRc81) om bound (some 9) true).map (·.orderedReads)) == some true
                && ((rd (some succ0) (some oldRc81) bound (some 9)).map (·.orderedReads)) == some false)]
  -- P1-3: the boundary of the comparison with a skew between the two reads: the later old read only ages the old process
  -- (its age is rounded UP by a whole second), so a late old read can only lose a retirement, never invent one
  let succAged := st ["reconstruction_boot_id 77", "proxy_pre_map_version 9", "proxy_pre_in_flight 0", "proxy_pre_unanswered[old:11211] 1", "proxy_pre_unanswered_age_ms[old:11211] 60000"]
  let oldUp := fun (u : Nat) => st [s!"uptime {u}", "node_map_version 9"]
  let retiredWith := fun (u : Nat) (ord : Bool) =>
    (FlareOperator.preFwdOf (some succAged) (some (oldUp u)) om bound (some 9) ord).map preForwardClear
  r := r ++ [("pre gate reading: uptime 53 s (age 54 s rounded up) is retired against a 60 s old send, 54 s (age 55 s, within the 5 s slack) is not; unordered reads never are; a successor read 10 s earlier than a 52 s old master read still agrees",
              retiredWith 53 true == some true && retiredWith 54 true == some false && retiredWith 1 false == some false
                && retiredWith 52 true == some true)]
  -- P1-1: a draining handover that aborts with the pre gate not clear is recorded (persisted) and never given to the one-map drain
  let cfg3 : Config := {}
  let abortAt := fun (e : Entry) (p : Option PreFwd) (inFlight : Nat) =>
    (step cfg3 e { okObs (e.demotedMs + cfg3.handoverMs) with preFwd := p, inFlightToSuccessor := some inFlight }).1
  let closedEv : List (Option PreFwd) := [none, some { older with inFlight := 1 }, some { older with sameBoot := false },
    some { older with v1Applied := false }, some { older with oldMarkAware := none },
    some { older with unanswered := 1, unansweredAgeMs := some 1000, oldAgeMs := some 5000000 }]
  r := r ++ [("pre hold: a draining handover that aborts at Th with the gate not clear is marked preUnconfirmed; with the gate clear (drain unclean for another reason) or from demoting before V1 was sent it is not",
              closedEv.all (fun p => let a := abortAt draining p 2; a.phase == .aborted && a.preUnconfirmed)
                && (let a := abortAt draining (some older) 2; a.phase == .aborted && !a.preUnconfirmed)
                && (let a := (step cfg3 { draining with phase := .demoting, oldBoot := some 7, v1 := none } { okObs 1200 with successorEligible := false, preFwd := none }).1; a.phase == .aborted && !a.preUnconfirmed))]
  let pb := { abortAt draining none 2 with vBack := some 44, rbWindowClosed := true, oldUid := "u0", attempt := cfg3.maxAttempts }
  r := r ++ [("pre hold: after the attempts are used up the marked entry still holds its old master out of the one-map drain, and rolling stays busy (the entry stays); the unmarked one does not",
              preBlocked pb && !retryable cfg3 pb && drainHeldKeys { entries := [pb] } == ["m:12121"]
                && drainHeldKeys { entries := [{ pb with preUnconfirmed := false }] } == []
                && ownedMasters { entries := [pb] } == ["m:12121"]
                && !preBlocked { pb with phase := .done })]
  let p1 := { pb with attempt := 1 }
  let retried := retryDecision cfg3 (some p1) "m:12121" "u0" (p1.phaseMs + cfg3.retryDelayMs) 0 (some "s2:12121")
  let nos := retryDecision cfg3 (some p1) "m:12121" "u0" (p1.phaseMs + cfg3.retryDelayMs) 0 none
  r := r ++ [("pre hold: the mark is carried by every later attempt (a retry, a retry that found no successor, a re-handover to a terminating master)",
              (retried.map (·.preUnconfirmed)) == some true && (retried.map (·.attempt)) == some 2
                && (nos.map (·.preUnconfirmed)) == some true
                && (restartAfterDemote p1 "s2:12121" 5000).preUnconfirmed)]
  let rt := match Entry.fromJson? (Entry.toJson pb) with | some e => e | none => fresh
  let rtL := match Ledger.fromJson? (Ledger.toJson { entries := [pb] }) with | some l => l | none => {}
  let oldJson := match Entry.fromJson? (Entry.toJson { pb with preUnconfirmed := false }) with | some e => e | none => pb
  r := r ++ [("pre hold: the mark survives the ledger (a new leader, a restart); a ledger written without it reads as not marked; a stored mark is never lost by a re-read",
              rt.preUnconfirmed && rt == pb && rtL.entries == [pb] && drainHeldKeys rtL == ["m:12121"] && !oldJson.preUnconfirmed)]
  -- P1-1 (review of 99f189b9): the entry a tick keeps is the entry rolling, the drain and the leader see
  let stopsAfter := fun (l : Ledger) =>
    let l' := match Ledger.fromJson? (Ledger.toJson l) with | some x => x | none => {}
    -- busyNow = ledger not empty or a held key; the one-map drain takes what drainHeldKeys leaves
    l' == l && !l'.entries.isEmpty && !(drainHeldKeys l' cfg3).isEmpty
  -- (1) a planned (not Terminating) rolling handover that gave up after the third attempt: the entry stays in the tick's ledger
  r := r ++ [("pre hold (planned, attempts used up): the tick keeps the marked entry (hold + busy stay, ledger round trip, rolling does not resume); an unmarked gave-up entry is not kept",
              Handover.keptAfterGaveUp pb && stopsAfter { entries := [pb] }
                && !Handover.keptAfterGaveUp { pb with preUnconfirmed := false })]
  -- (2) a leader change lost the plan: the retryable marked entry is not closed as an orphaned retry
  let pbRetry := { pb with attempt := 1 }
  let tOrph := pbRetry.phaseMs + cfg3.retryDelayMs
  r := r ++ [("pre hold (leader change): a retryable marked entry nobody retries is not closed by orphanedRetry (kept, held, busy); the unmarked one still is",
              retryable cfg3 pbRetry && !orphanedRetry cfg3 pbRetry false false false tOrph
                && orphanedRetry cfg3 { pbRetry with preUnconfirmed := false } false false false tOrph
                && stopsAfter { entries := [pbRetry] })]
  -- (3) V1 sent, then the abort in demoting
  let dem1 := { draining with phase := .demoting, oldBoot := some 7, v1 := some 42 }
  let abortDem := fun (e : Entry) (ov : Option Nat) (mo : Obs → Obs) =>
    (step cfg3 e (mo { okObs (e.demotedMs + cfg3.handoverMs) with oldMapVersion := ov, preFwd := some { PreFwd.clearOlder with inFlight := 1 } })).1
  let m3 := fun (a : Entry) => a.phase == .aborted && a.preUnconfirmed
  let u3 := fun (a : Entry) => a.phase == .aborted && !a.preUnconfirmed
  r := r ++ [("pre hold (V1 sent, aborted in demoting): the deadline with the old master on an older map or unreadable, an ineligible or changed successor with the old master not on V1: marked; the old master on V1 does not stay in demoting (draining), a restart / V1 not sent / gone old master are not marked",
              m3 (abortDem dem1 (some 41) id) && m3 (abortDem dem1 none id)
                && m3 (abortDem dem1 (some 41) (fun o => { o with nowMs := dem1.demotedMs + 5, successorEligible := false }))
                && m3 (abortDem dem1 none (fun o => { o with nowMs := dem1.demotedMs + 5, successorBinding := some "other" }))
                && u3 (abortDem dem1 (some 42) (fun o => { o with nowMs := dem1.demotedMs + 5, successorEligible := false }))
                && (abortDem dem1 (some 42) id).phase == .draining
                && u3 (abortDem dem1 (some 41) (fun o => { o with oldBoot := some 8 }))
                && u3 (abortDem { dem1 with v1 := none } (some 41) (fun o => { o with successorEligible := false }))
                && (abortDem dem1 (some 41) (fun o => { o with oldSameProcess := false })).preUnconfirmed == false)]
  r := r ++ [("pre hold (V1 sent, aborted in demoting): the gate decides as for draining — unreadable or unknown release: marked; an rc82 old master (judges the mark) or a clear rc81 reading: not marked (an all-rc82 roll never stops on it)",
              m3 (abortDem dem1 none (fun o => { o with preFwd := none }))
                && m3 (abortDem dem1 (some 41) (fun o => { o with preFwd := some { PreFwd.clearOlder with oldMarkAware := none } }))
                && u3 (abortDem dem1 (some 41) (fun o => { o with preFwd := some { PreFwd.clearOlder with oldMarkAware := some true, inFlight := 3 } }))
                && u3 (abortDem dem1 none (fun o => { o with preFwd := some { PreFwd.clearOlder with oldMarkAware := some true } }))
                && u3 (abortDem dem1 (some 41) (fun o => { o with preFwd := some PreFwd.clearOlder }))
                && u3 (abortDem dem1 (some 41) (fun o => { o with nowMs := dem1.demotedMs + 5, successorEligible := false, preFwd := some { PreFwd.clearOlder with oldMarkAware := some true } })))]
  let demAb := abortDem { dem1 with attempt := cfg3.maxAttempts, oldUid := "u0", vBack := some 44, rbWindowClosed := true } (some 41) id
  r := r ++ [("pre hold (V1 sent, aborted in demoting, attempts used up): the entry holds its old master out of the one-map drain, survives the ledger, is kept by every attempt; Terminating one-map drain does not get it",
              preBlocked demAb && Handover.keptAfterGaveUp demAb && stopsAfter { entries := [demAb] }
                && (retryDecision cfg3 (some { demAb with attempt := 1 }) "m:12121" "u0" (demAb.phaseMs + cfg3.retryDelayMs) 0 (some "s2:12121")).map (·.preUnconfirmed) == some true)]
  r := r ++ [("pre hold: an unreadable ledger or an unobserved pass leaves every Terminating Active master to the next pass (no one-map drain)",
              drainDeferred none ["m:12121", "x:12121"] ["m:12121"] == ["m:12121"]
                && drainDeferred (some ["m:12121"]) ["m:12121", "x:12121"] ["m:12121"] == ["m:12121"])]
  -- every way into the promote or the prepare out of a draining entry goes through the gate; a restarted
  -- operator reads the same entry back from its status and gates it the same way
  let reread : Entry := match Entry.fromJson? (Entry.toJson draining) with | some e => e | none => draining
  let notGated := fun (e : Entry) (p : Option PreFwd) =>
    let (e', _) := step { continuation := false } e { okObs 1300 with preFwd := p }
    let (e'', _) := step { continuation := true } e { okObs 1300 with preFwd := p }
    (e'.phase == .promoting || e'.phase == .preparing || e''.phase == .promoting || e''.phase == .preparing)
  let blockedEv : List (Option PreFwd) := [none, some { older with inFlight := 1 }, some { older with sameBoot := false },
    some { older with v1Applied := false }, some { older with oldMarkAware := none },
    some { older with unanswered := 1, unansweredAgeMs := some 1000, oldAgeMs := some 5000000 }]
  r := r ++ [("pre gate: from a persisted (re-read) draining entry the same evidence is needed; no blocked evidence reaches promoting or preparing, with or without continuation",
              reread.phase == draining.phase && reread.successorBinding == draining.successorBinding
              && blockedEv.all (fun p => !notGated reread p) && blockedEv.all (fun p => !notGated draining p)
              && notGated reread (some older))]
  -- the entry of any other phase does not reach the promote with blocked evidence either (demoting never; requested never)
  let dem : Entry := { draining with phase := .demoting }
  let req : Entry := { draining with phase := .requested }
  r := r ++ [("pre gate: a demoting or requested entry never goes to promoting or preparing whatever the evidence",
              blockedEv.all (fun p => !notGated dem p && !notGated req p))]
  return r

/-- The pre-V1 drain (flare-handover-window-2s): V1 waits, outside the window,
    for the backlog of forwards to the successor to fall; it only delays V1. -/
private def preDrainResults : List (String × Bool) := Id.run do
  let thr := preDrainThreshold
  -- a scripted old master: the readings, a clock that moves 100 ms per pause, a budget of reads
  -- (the successor's cursor is flat at 100 unless `cs` scripts it; each backlog reading takes the next cursor one)
  let runC' := fun (first : Option Nat) (script : List (Option Nat)) (budget : Nat) (clock : Nat) (best0 : Nat × Nat) (start : Nat)
      (cs : List (Option Nat)) (c0 : Option Nat) (cbest0 : Option Nat × Nat) =>
    let st : StateM (List (Option Nat) × Nat × Nat × List (Option Nat)) _ :=
      preDrainReads first start best0 c0 cbest0
        (do let (_, t, _, _) ← get; pure t)
        (do
          let (l, t, m, c) ← get
          match l with
          | x :: rest => set (rest, t, m, c); pure x
          | [] => pure (match script.getLast? with | some x => x | none => first))
        (do
          let (l, t, m, c) ← get
          match c with
          | x :: rest => set (l, t, m, rest); pure x
          | [] => pure (match cs.getLast? with | some x => x | none => c0))
        (modify fun (l, t, m, c) => (l, t + drainRereadMs, m, c))
        (do let (l, t, m, c) ← get; set (l, t, m + 1, c); pure (m < budget))
    let (res, (_, t, m, _)) := st.run (script, clock, 0, cs)
    (res, ((), t, m))
  let run' := fun (first : Option Nat) (script : List (Option Nat)) (budget : Nat) (clock : Nat) (best0 : Nat × Nat) (start : Nat) =>
    runC' first script budget clock best0 start [some 100] (some 100) (some 100, start)
  let run := fun (first : Option Nat) (script : List (Option Nat)) (budget : Nat) (start : Nat) =>
    run' first script budget start (first.getD 0, start) start
  let mut r : List (String × Bool) := []
  -- the decision
  r := r ++ [("pre-drain: at or below the threshold, or unreadable, V1 starts; above it waits; at the bound goes on",
              preDrain (some 0) 0 == .proceed && preDrain (some thr) 0 == .proceed && preDrain none 0 == .proceed
                && preDrain (some (thr + 1)) 0 == .wait && preDrain (some 11709) (preDrainBoundMs - 1) == .wait
                && preDrain (some 11709) preDrainBoundMs == .bound && preDrain (some 5) preDrainBoundMs == .proceed
                && preDrain (some 11709) 5000 (preDrainStallMs - 1) == .wait
                && preDrain (some 11709) 5000 preDrainStallMs == .stalled
                && preDrain (some thr) 5000 preDrainStallMs == .proceed
                && preDrain (some 11709) preDrainBoundMs preDrainStallMs == .bound)]
  -- already small: no read, no pause
  let ((d1, l1, n1, _, _), (_, t1, _)) := run (some 20) [some 0] 100 5000
  r := r ++ [("pre-drain: a small backlog at the first reading starts V1 at once (no re-read, no pause)",
              d1 == .proceed && l1 == some 20 && n1 == 0 && t1 == 5000)]
  -- waits while above, proceeds when below (the observed fall 11709 -> 2519 -> small)
  let ((d2, l2, n2, _, _), (_, t2, _)) := run (some 11709) [some 8000, some 2519, some 900] 100 5000
  r := r ++ [("pre-drain: waits (re-reading every 100 ms) while above the threshold and proceeds at the first reading below it",
              d2 == .proceed && l2 == some 900 && n2 == 3 && t2 == 5000 + 3 * drainRereadMs)]
  -- the bound: a backlog that keeps falling, slowly, but is still above the threshold at the bound
  let slow := (List.range 400).map fun i => some (20000 - 10 * i)
  let ((d3, l3, n3, _, _), _) := run (some 20001) slow 100000 5000
  r := r ++ [("pre-drain: still above at the bound while it keeps falling → the bound decision (V1 goes on as today); the reads stop at the bound",
              d3 == .bound && l3.any (· > thr) && n3 == preDrainBoundMs / drainRereadMs)]
  -- a backlog that does not fall (forwards hanging on a cut-off successor): given up after the stall time, long before the bound
  let ((d3b, l3b, n3b, b3b, _), (_, t3b, _)) := run (some 11709) [some 11709] 100000 5000
  r := r ++ [("pre-drain: a backlog with no new low for the stall time is given up (V1 goes on as without a pre-drain), not waited for to the bound",
              d3b == .stalled && l3b == some 11709 && n3b == preDrainStallMs / drainRereadMs
                && t3b == 5000 + preDrainStallMs && b3b == (11709, 5000))]
  -- a backlog that grows (hung forwards pile up) is no progress either
  let grow := (List.range 400).map fun i => some (11709 + 50 * i)
  let ((d3c, _, n3c, _, _), _) := run (some 11709) grow 100000 5000
  r := r ++ [("pre-drain: a growing backlog is given up after the stall time", d3c == .stalled && n3c == preDrainStallMs / drainRereadMs)]
  -- a new low restarts the stall clock: a fall that pauses for less than the stall time keeps waiting
  let paused := [some 9000] ++ (List.replicate 20 (some 9000)) ++ [some 8000] ++ (List.replicate 20 (some 8000)) ++ [some 500]
  let ((d3d, l3d, _, _, _), _) := run (some 11709) paused 100000 5000
  r := r ++ [("pre-drain: a new lowest reading restarts the stall clock (a fall with short pauses is waited for)", d3d == .proceed && l3d == some 500)]
  -- the stall clock runs across ticks: the best reading and its time come back with the next tick's first reading
  let ((d3e, _, n3e, _, _), _) := run' (some 11709) [some 11709] 100000 (5000 + preDrainStallMs + 200) (11709, 5000) 5000
  r := r ++ [("pre-drain: the next tick, whose lowest reading is older than the stall time, decides at its first reading (no further wait)",
              d3e == .stalled && n3e == 0)]
  -- the caller's per-tick budget ends the reads: still waiting, nothing decided
  let ((d4, _, n4, _, _), _) := run (some 11709) [some 9000] 2 5000
  r := r ++ [("pre-drain: the per-tick budget ends the reads with the wait undecided (the next tick reads everything afresh)",
              d4 == .wait && n4 == 2)]
  -- an unreadable fresh reading does not hold V1
  let ((d5, _, n5, _, _), _) := run (some 5000) [none] 100 5000
  r := r ++ [("pre-drain: an unreadable reading starts V1 (the drain in the window decides, as before)", d5 == .proceed && n5 == 1)]
  -- the successor's own progress counts (tmpfs-b S3, full matrix 49465237416): a flat backlog while its cursor advances is waited for
  let adv := (List.range 400).map fun i => some (101 + i)
  let flatBacklog := List.replicate 50 (some 33875) ++ [some 500]
  let ((d6, l6, n6, _, c6), _) := (runC' (some 33875) flatBacklog 100000 5000 (33875, 5000) 5000 adv (some 100) (some 100, 5000))
  r := r ++ [("pre-drain: a flat backlog with the successor's cursor advancing is waited for beyond the stall time (5 s here) until the backlog falls",
              d6 == .proceed && l6 == some 500 && n6 == 51 && c6.1 == some 151)]
  let ((d7, _, n7, _, _), _) := (runC' (some 33875) [some 33875] 100000 5000 (33875, 5000) 5000 adv (some 100) (some 100, 5000))
  r := r ++ [("pre-drain: flat backlog and an advancing cursor all the way: the bound still holds (30 s), V1 goes on as without a pre-drain",
              d7 == .bound && n7 == preDrainBoundMs / drainRereadMs)]
  let ((d8, _, n8, _, c8), _) := (runC' (some 33875) [some 33875] 100000 5000 (33875, 5000) 5000 [some 100] (some 100) (some 100, 5000))
  r := r ++ [("pre-drain: backlog and cursor both flat: given up at the stall time (3 s), not 30 s",
              d8 == .stalled && n8 == preDrainStallMs / drainRereadMs && c8.2 == 5000)]
  let advThenFlat := (List.range 20).map (fun i => some (101 + i)) ++ [some 120]
  let ((d9, _, n9, _, c9), _) := (runC' (some 33875) [some 33875] 100000 5000 (33875, 5000) 5000 advThenFlat (some 100) (some 100, 5000))
  r := r ++ [("pre-drain: the stall clock runs from the last advance of the cursor (it stops advancing: given up the stall time later)",
              d9 == .stalled && n9 == 20 + preDrainStallMs / drainRereadMs && c9 == (some 120, 5000 + 20 * drainRereadMs))]
  -- a cut successor (S8b / S8: its stats cannot be read, or its cursor does not move) stops at 3 s
  let ((d10, _, n10, _, _), _) := (runC' (some 11709) [some 11709] 100000 5000 (11709, 5000) 5000 [none] none (none, 5000))
  r := r ++ [("pre-drain: a cut successor (cursor unreadable) with a flat backlog still stops at the stall time (no 30 s wait)",
              d10 == .stalled && n10 == preDrainStallMs / drainRereadMs)]
  -- the pre-drain changes nothing of the proof: the step that sends V1 and the drain conditions are the same
  let o : Obs := { okObs 1200 with inFlightToSuccessor := some 11709 }
  let (e6, a6) := step {} fresh o
  let (e7, a7) := step {} fresh { o with inFlightToSuccessor := some 0 }
  let drainE := { e6 with phase := .draining, v1 := some 42 }
  r := r ++ [("pre-drain: step's V1 decision does not depend on the backlog; the drain proof still requires it to be 0 (Th unchanged)",
              e6.phase == .demoting && a6 == .send && e7.phase == .demoting && a7 == .send
                && drainPending drainE { o with oldMapVersion := some 42 } != ""
                && drainPending drainE { okObs 1200 with oldMapVersion := some 42, inFlightToSuccessor := some 0, oldBoot := some 7 } == "")]
  return r

/-- A3b (addendum 2 §3, 4, 5): recovery from a partial commit, a stopped
    successor and an unknown outcome. -/
private def recoveryResults : List (String × Bool) := Id.run do
  let ccfg : Config := { continuation := true }
  let mut r : List (String × Bool) := []
  -- partition 0: m master, s successor, r1 / r2 prepared replicas
  let trio : FlareClusterState :=
    { nodeMap := [("m:12121", node "m" .Master .Active 0), ("s:12121", node "s" .Slave .Active 0),
                  ("r1:12121", node "r1" .Slave .Active 0), ("r2:12121", node "r2" .Slave .Active 0)],
      partitionMap := [(0, { master := some "m:12121", slaves := ["s:12121", "r1:12121", "r2:12121"] })] }
  let sent : Entry :=
    { fresh with phase := .committingReplicas, demotedMs := 1100, phaseMs := 1300, v1 := some 5, v2 := some 9,
                 successorBinding := "u1|b1|c1", drainProven := true, hid := "p0-a1-1100", contSeq := some 500,
                 toEpoch := "9:e", contMasterId := "M",
                 prepared := [("r1:12121", "u2|b2|c2"), ("r2:12121", "u3|b3|c3")], committed := ["r2:12121"] }
  let late := 1100 + 10000
  -- the successor answers: promoting
  let (a, aa) := step ccfg sent { okObs late with successorAlive := true }
  -- no answer, its stop not confirmed: halted (nothing promoted, nothing rolled back)
  let (h, ha) := step ccfg sent (okObs late)
  -- a stop recorded for ANOTHER pod UID is not this successor's
  let (hx, _) := step ccfg { sent with successorStopped := "u9" } (okObs late)
  r := r ++ [("recovery: one commit at the deadline — the successor answering with its binding is promoted; silent and its stop unconfirmed (or confirmed for another pod UID) = HALTED in committingReplicas, no map",
              a.phase == .promoting && aa == .send
                && h.phase == .committingReplicas && ha == .none && h.reason.startsWith "HALTED" && h.v2 == some 9
                && hx.phase == .committingReplicas && hx.reason.startsWith "HALTED")]
  -- the kubelet confirmed the successor's stop: the first COMMITTED replica
  -- in prepared order (r2, not r1) replaces it; the old successor is fenced
  let (rp, rpa) := step ccfg { sent with successorStopped := "u1" } (okObs late)
  let m3 := apply trio rp
  r := r ++ [("recovery: the successor's kubelet-confirmed stop -> the first committed replica replaces it (not an uncommitted one), V3 is a fresh promotion (no hid, no V2), the old successor is a proxy",
              rpa == .send && rp.phase == .promoting && rp.successor == "r2:12121" && rp.successorBinding == "u3|b3|c3"
                && rp.fencedOut == "s:12121" && rp.hid.isEmpty && rp.v2.isNone && rp.prepared.isEmpty && rp.committed.isEmpty
                && roleOf m3 "r2:12121" == some (.Master, .Active) && roleOf m3 "s:12121" == some (.Proxy, .Active)
                && roleOf m3 "m:12121" == some (.Proxy, .Active)
                && (m3.partitionMap.find? (·.1 == 0)).map (fun (_, p) => (p.master, p.slaves)) == some (some "r2:12121", ["r1:12121"]))]
  -- unknown commits at the deadline: the live successor is promoted; silent = HALTED
  let unk := { sent with committed := [] }
  r := r ++ [("recovery: commits unknown at the deadline — the successor answering is promoted; silent = HALTED (no rollback, no other promotion); proven none still rolls back",
              (step ccfg unk { okObs late with successorAlive := true }).1.phase == .promoting
                && (step ccfg unk (okObs late)).1.reason.startsWith "HALTED" && (step ccfg unk (okObs late)).1.phase == .committingReplicas
                && (step ccfg unk { okObs late with zeroCommitProven := true }).1.phase == .rollingBack
                && (step ccfg { unk with successorStopped := "u1" } (okObs late)).1.reason.startsWith "HALTED")]
  -- promoting after V2 went to the successor (addendum 4 §2)
  let prom : Entry := { sent with phase := .promoting, phaseMs := 2000, fullSent := true }
  let pl := 2000 + 10000
  let (pw, pwa) := step ccfg prom (okObs 3000)
  let (ph, pha) := step ccfg prom (okObs pl)
  let (pr, pra) := step ccfg { prom with successorStopped := "u1" } (okObs pl)
  let (pn, pna) := step ccfg { prom with successorStopped := "u1", committed := [] } (okObs pl)
  let (poff, poffa) := step {} prom (okObs pl)
  r := r ++ [("recovery: promoting after V2 — waits within Th; silent past Th = HALTED; its kubelet-confirmed stop -> a committed replica replaces it, none committed -> aborted (no rollback: the failover rules); continuation off = as before (waits)",
              pw == prom && pwa == .none
                && ph.phase == .promoting && pha == .none && ph.reason.startsWith "HALTED"
                && pr.phase == .promoting && pra == .send && pr.successor == "r2:12121" && pr.fencedOut == "s:12121"
                && pn.phase == .aborted && pna == .finish && pn.noRollback
                && poff == prom && poffa == .none)]
  -- the applied promotion still finishes, alive or not
  let doneObs : Obs := { okObs pl with entryVersions := [("s:12121", some 9), ("m:12121", some 9)], successorOwnRole := some "master",
                                       successorAlive := true, successorEpoch := some "9:e" }
  r := r ++ [("recovery: a successor that applied V2 (all pods at V2, own_role master, its recorded binding) finishes the handover even past Th",
              (step ccfg prom doneObs).1.phase == .done)]
  -- review of 6dfdc2f (P1): another pod / process / copy under the
  -- successor's name reporting V2 and master is not the successor
  let other : Obs := { doneObs with successorAlive := false }
  let (o1, oa1) := step ccfg prom { other with nowMs := 3000 }
  let (o2, _) := step ccfg prom other
  let armed := { prom with successorArmed := true }
  let (w1, _) := step ccfg armed { doneObs with successorEpoch := some "8:old", nowMs := 3000 }
  let (w2, _) := step ccfg armed { doneObs with successorEpoch := some "8:old" }
  let (w3, _) := step ccfg armed { doneObs with successorEpoch := none }
  r := r ++ [("recovery: promoting is done only for THE successor — another UID / boot / copy reporting V2 and master is not done (HALTED past Th, no replacement without a confirmed stop); armed, the wrong or an unreadable epoch is not done (HALTED past Th), toEpoch is; continuation off as before",
              o1 == prom && oa1 == .none && o2.phase == .promoting && o2.reason.startsWith "HALTED" && o2.successor == "s:12121"
                && w1.phase == .promoting && !w1.reason.startsWith "HALTED"
                && w2.phase == .promoting && w2.reason.startsWith "HALTED"
                && w3.phase == .promoting && w3.reason.startsWith "HALTED"
                && (step ccfg armed doneObs).1.phase == .done
                && (step {} prom other).1.phase == .done
                && (Ledger.fromJson? ({ entries := [armed] } : Ledger).toJson).map (fun l => l.entries.map (·.successorArmed)) == some [true])]
  -- an EXPIRED continuation (pending deadline = demotedMs 1100 + Th 10000 + grace 30000):
  -- the successor promoted the ordinary way, with another epoch, after it -> done
  let pend := 1100 + 10000 + 30000
  let (x1, xa1) := step ccfg armed { doneObs with successorEpoch := some "8:new", nowMs := pend }
  let (x2, _) := step ccfg armed { doneObs with successorEpoch := some "8:new", nowMs := pend - 1 }
  let (x3, _) := step ccfg armed { doneObs with successorEpoch := none, nowMs := pend + 5000 }
  let (x4, _) := step ccfg armed { doneObs with successorEpoch := some "8:new", nowMs := pend, successorOwnRole := some "slave" }
  let (x5, _) := step ccfg armed { doneObs with successorEpoch := some "8:new", nowMs := pend, successorAlive := false }
  let (x6, xa6) := step ccfg armed { doneObs with successorEpoch := some "9:e", nowMs := pend }
  r := r ++ [("recovery: an expired continuation (successor promoted normally, another epoch, after the pending deadline) finishes the handover as done (no HALTED, the replicas rebuild by the normal repair); before the deadline, unreadable epoch, not master or not the successor it still halts/waits; the continued epoch is done as before",
              x1.phase == .done && xa1 == .finish && !x1.reason.startsWith "HALTED"
                && x2.phase == .promoting && x2.reason.startsWith "HALTED"
                && x3.phase == .promoting && x3.reason.startsWith "HALTED"
                && x4.phase == .promoting && x5.phase == .promoting && x5.reason.startsWith "HALTED"
                && x6.phase == .done && xa6 == .finish
                && (step {} prom { doneObs with successorEpoch := some "8:new", nowMs := pend }).1.phase == .done
                && ({} : Config).pendingGraceMs == HandoverDrive.pendingGraceMs)]
  -- the silent successor of a held commit: HALTED while it does not answer,
  -- then the same entry ends done once it answers on another epoch after the
  -- pending deadline (the halt is a report, not a final state)
  let (s1, sa1) := step ccfg armed { doneObs with successorAlive := false, successorEpoch := none, nowMs := pend }
  let (s2, sa2) := step ccfg s1 { doneObs with successorEpoch := some "8:new", nowMs := pend + 20000 }
  let (s3, _) := step ccfg s1 { doneObs with successorEpoch := some "8:new", nowMs := pend - 20000 }
  r := r ++ [("recovery: a successor silent past Th is HALTED (promoting, no replacement without a confirmed stop); the same HALTED entry finishes as done when the successor answers on another epoch after the pending deadline, and keeps halting for another epoch before it",
              s1.phase == .promoting && sa1 == .none && s1.reason.startsWith "HALTED" && s1.reason.endsWith "no other replica is promoted"
                && s2.phase == .done && sa2 == .finish && !s2.reason.startsWith "HALTED"
                && s3.phase == .promoting && s3.reason.startsWith "HALTED")]
  -- the same expired continuation while the successor is not yet the master with V2
  -- applied everywhere (late promotion under load): it waits, never HALTED; a foreign
  -- epoch before the pending deadline still halts
  let late := { doneObs with successorEpoch := some "8:new", nowMs := pend + 20000 }
  let (y1, ya1) := step ccfg armed { late with successorOwnRole := some "slave" }
  let (y2, _) := step ccfg armed { late with entryVersions := [("s:12121", some 8), ("m:12121", some 9)] }
  let (y3, _) := step ccfg armed { late with successorEpoch := some "8:new", nowMs := pend - 1, successorOwnRole := some "slave" }
  r := r ++ [("recovery: an expired continuation whose successor (ordinary epoch) is not yet master / V2 not applied everywhere waits without the epoch HALTED and finishes done once it holds; before the pending deadline the foreign epoch still halts",
              y1.phase == .promoting && !y1.reason.startsWith "HALTED" && ya1 == .none
                && y2.phase == .promoting && !y2.reason.startsWith "HALTED"
                && y3.reason.startsWith "HALTED"
                && (step ccfg y1 late).1.phase == .done)]
  -- the frozen keys: every copy of the partition while committing or V2 is out
  let slavesOf := fun (p : Nat) => if p == 0 then ["s:12121", "r1:12121", "r2:12121"] else []
  r := r ++ [("recovery: while committingReplicas, promoting with V2 out, or replacing a stopped successor (before its V3 too), the partition's copies, a fenced successor and the demoted old master are not promoted by the failover/refill; not before V2 otherwise, not after",
              frozenKeys { entries := [sent] } slavesOf == (["s:12121", sent.oldMaster, "r1:12121", "r2:12121"]).eraseDups
                && frozenKeys { entries := [rp] } slavesOf == (["r2:12121", rp.oldMaster, "s:12121", "r1:12121"]).eraseDups
                && (frozenKeys { entries := [rp] } slavesOf).contains rp.oldMaster && !rp.oldMaster.isEmpty
                && frozenKeys { entries := [{ rp with fencedOut := "" }] } slavesOf == []
                && frozenKeys { entries := [{ rp with v2 := some 11 }] } slavesOf == (["r2:12121", rp.oldMaster, "s:12121", "r1:12121"]).eraseDups
                && frozenKeys { entries := [{ sent with phase := .done }] } slavesOf == []
                && frozenKeys { entries := [{ sent with phase := .draining }] } slavesOf == [])]
  let rt := Ledger.fromJson? ({ entries := [{ rp with successorStopped := "u1" }] } : Ledger).toJson
  r := r ++ [("recovery: successorStopped and fencedOut survive the status JSON",
              rt.map (fun l => l.entries.map fun x => (x.successorStopped, x.fencedOut, x.successor)) == some [("u1", "s:12121", "r2:12121")]
                && bindingUid "u1|b1|c1" == "u1")]
  -- a new leader reads the ledger back: the replacement (hid cleared) still carries the
  -- continuation, so the committed replica holding exactly that history is `continued`
  -- (R3 passes), and a copy of another epoch / another master id stays FORBIDDEN
  let rtC := (Ledger.fromJson? ({ entries := [rp] } : Ledger).toJson).bind (·.entries.head?)
  let contHistOf := fun (e1 : Entry) =>
    if !e1.fencedOut.isEmpty && !e1.contMasterId.isEmpty && !e1.toEpoch.isEmpty
    then [(e1.successor, e1.contMasterId, e1.toEpoch)] else []
  let stat := fun (mid ep : String) =>
    "STAT rocksdb_copy_identity_consistent 1\r\nSTAT rocksdb_quarantined 0\r\nSTAT rocksdb_copy_partial 0\r\nSTAT rebuild_in_flight 0\r\nSTAT rocksdb_copy_id u:1\r\nSTAT reconstruction_boot_id 7\r\nSTAT rocksdb_master_id " ++ mid ++ "\r\nSTAT rocksdb_source_epoch " ++ ep ++ "\r\nSTAT curr_items 9\r\nSTAT repl_read_source_eligible 0\r\nEND\r\n"
  let obsOf := fun (e1 : Entry) => ({ mapPrepare := false, mapActive := true, podReady := true, partitionHasMaster := false, lastMasterHistory := some ("Mold", "2:old"), continuedHistory := PromotionEvidence.continuedFor e1.successor (contHistOf e1) } : PromotionEvidence.Observed)
  let isForbC := fun (r : Option String) (ob : PromotionEvidence.Observed) =>
    match PromotionEvidence.classify r ob with | .forbidden _ => true | _ => false
  r := r ++ [("recovery: the continuation (E', master id) of a replacement survives the status JSON after hid is cleared; the recorded copy is continued (R3 passes), any other epoch or master id stays FORBIDDEN",
              rp.hid.isEmpty && !rp.toEpoch.isEmpty && !rp.contMasterId.isEmpty
                && rtC.map (fun x => (x.hid, x.toEpoch, x.contMasterId, x.fencedOut, x.successor)) == some ("", rp.toEpoch, rp.contMasterId, rp.fencedOut, rp.successor)
                && (match rtC with
                    | some x =>
                      PromotionEvidence.classify (some (stat rp.contMasterId rp.toEpoch)) (obsOf x) == .continued
                        && PromotionEvidence.commitDecision (some (stat rp.contMasterId rp.toEpoch)) (obsOf x) true
                        && isForbC (some (stat rp.contMasterId "3:other")) (obsOf x)
                        && isForbC (some (stat "Mother" rp.toEpoch)) (obsOf x)
                        && !PromotionEvidence.commitDecision (some (stat rp.contMasterId "3:other")) (obsOf x) true
                    | none => false))]
  return r

/-- The status-write failure seam (HandoverDrive.SaveSeam, `FLARE_TEST_STATUS_WRITE_FAIL_FILE`): a model of
    one tick of the drive around its guarded status writes, built from the real pure parts (`step`,
    `recordSent`, `afterPrepare`, `recordBeforeSend`, `afterWrite`, `casAllowed`, the seam's own
    `outcome`). `stored` = the entry the API server holds, `mem` = the entry the operator carries to the
    next tick, `live` = the live map version in the operator's memory, `commits` = V2 commits made,
    `pubs` = the maps published (`V1`, `prepare`, `V2t:<v>` targeted, `V2full:<v>`). The IO around the
    writes (kubectl, pods) is not modelled: the E2E (status-write-fail suites) runs the real drive. -/
private structure SW where
  stored : Entry
  mem : Entry
  live : Nat
  commits : Nat := 0
  pubs : List String := []

private def swWrite (z : Option HandoverDrive.SaveSeam) (w : SW) (x : Entry) : SW × Bool :=
  let (doWrite, ok) := HandoverDrive.SaveSeam.outcome z x
  if doWrite && (HandoverDrive.casAllowed { entries := [w.stored] } x 1).toBool then ({ w with stored := x }, ok)
  else (w, ok)

private def swPub (w : SW) (s : String) : SW := { w with pubs := w.pubs ++ [s] }

/-- `.sendTargeted`: write, commit V2 in memory, write V2 recorded, send. A failed first write keeps the
    entry as it was; a failed second write keeps V2 in the carried entry and sends nothing (the tick's own
    persist, not the seam, then writes it). -/
private def swTargeted (z : Option HandoverDrive.SaveSeam) (w : SW) (e0 e1 : Entry) : SW :=
  if e1.v2.isNone then
    let (w, ok) := swWrite z w e1
    if !ok then { w with mem := e0 } else
    let live := w.live + 1
    let e2 := recordSent e1 live
    let w := { w with live := live, commits := w.commits + 1 }
    let (w, ok2) := swWrite z w e2
    if ok2 then { swPub w s!"V2t:{live}" with mem := e2 }
    else
      let w := if (HandoverDrive.casAllowed { entries := [w.stored] } e2 1).toBool then { w with stored := e2 } else w
      { w with mem := e2 }
  else
    let (w, ok) := swWrite z w e1
    if ok then { swPub w s!"V2t:{e1.v2.getD 0}" with mem := e1 } else { w with mem := e0 }

private def swTick (z : Option HandoverDrive.SaveSeam) (o : Obs) (w : SW) : SW :=
  let ccfg : Config := { continuation := true }
  let (e1, act) := step ccfg w.mem o
  match act with
  | .send =>
    let (w, ok) := if HandoverDrive.recordBeforeSend act then swWrite z w e1 else (w, true)
    let (e1, act) := HandoverDrive.afterWrite ok w.mem e1 act
    if act != .send then { w with mem := e1 } else
    match e1.phase with
    | .demoting => { swPub w "V1" with mem := recordSent e1 (w.live + 1), live := w.live + 1 }
    | .promoting => { swPub w s!"V2full:{e1.v2.getD 0}" with mem := recordSent e1 (e1.v2.getD 0) }
    | _ => { w with mem := e1 }
  | .prepare =>
    let (w, ok) := swWrite z w e1
    if !ok then { w with mem := w.mem } else
    let w := swPub w "prepare"
    let e2 := afterPrepare e1 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2")]
    swTargeted z w e1 e2
  | .sendTargeted => swTargeted z w w.mem e1
  | _ => { w with mem := e1 }

private def statusWriteResults : List (String × Bool) := Id.run do
  let ccfg : Config := { continuation := true }
  let mut r : List (String × Bool) := []
  let seamOf := fun (t : String) => HandoverDrive.SaveSeam.parse t
  r := r ++ [("status-write seam: the file's line names phase, mode and the optional v2/nov2/once; a bad line or phase is no seam; the seam fails only the phase (and V2 state) it names",
              (seamOf "demoting ambiguous").isSome && (seamOf "promoting unpersisted once").any (·.once)
                && (seamOf "committingReplicas ambiguous v2").any (·.v2 == some true)
                && (seamOf "committingReplicas ambiguous nov2").any (·.v2 == some false)
                && (seamOf "draining sideways").isNone && (seamOf "nope ambiguous").isNone && (seamOf "").isNone
                && HandoverDrive.SaveSeam.outcome none fresh == (true, true)
                && HandoverDrive.SaveSeam.outcome (seamOf "demoting ambiguous") { fresh with phase := .demoting } == (true, false)
                && HandoverDrive.SaveSeam.outcome (seamOf "demoting unpersisted") { fresh with phase := .demoting } == (false, false)
                && HandoverDrive.SaveSeam.outcome (seamOf "demoting unpersisted") { fresh with phase := .preparing } == (true, true)
                && HandoverDrive.SaveSeam.outcome (seamOf "committingReplicas unpersisted v2") { fresh with phase := .committingReplicas } == (true, true)
                && HandoverDrive.afterWrite false fresh { fresh with phase := .demoting } .send == (fresh, .none)
                && HandoverDrive.afterWrite true fresh { fresh with phase := .demoting } .send == ({ fresh with phase := .demoting }, .send))]
  let demoting : Entry :=
    { fresh with phase := .draining, demotedMs := 1100, phaseMs := 1100, v1 := some 5, oldBoot := some 7,
                 dropped0 := some 3, failed0 := some 0, successorBinding := "u1|b1|c1" }
  let (dOn, _) := step ccfg demoting (okObs 1200)
  let prep := afterPrepare dOn 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2")]
  let committedAll := { recordSent prep 6 with committed := ["r1:12121"] }
  let some seamAmb := seamOf "demoting ambiguous" | return r
  -- (name, start entry (stored = carried), live map version, the seam line, the tick's observation)
  let cases : List (String × Entry × Nat × String × Obs) :=
    [ ("demoting", fresh, 4, "demoting", okObs 1200),
      ("preparing", demoting, 5, "preparing", okObs 1200),
      ("committingReplicas (V2 not yet recorded)", prep, 5, "committingReplicas nov2", okObs 1400),
      ("committingReplicas (V2 recorded)", prep, 5, "committingReplicas v2", okObs 1400),
      ("promoting", committedAll, 6, "promoting", { okObs 1500 with committedKeys := ["r1:12121"] }) ]
  let _ := seamAmb
  for (name, start, live, line, obs) in cases do
    for mode in ["ambiguous", "unpersisted"] do
      let z := seamOf s!"{line.splitOn " " |>.head!} {mode} {(line.splitOn " ").drop 1 |>.headD ""}"
      let w0 : SW := { stored := start, mem := start, live := live }
      let w1 := swTick z obs w0
      let w2 := swTick none obs w1
      let guardedPub := match name with
        | "demoting" => "V1" | "preparing" => "prepare"
        | "promoting" => "V2full:6" | _ => "V2t:6"
      -- the failing tick: the publish the phase guards is not issued
      let noneIssued := !w1.pubs.contains guardedPub
      -- the next tick: it issues it exactly once; the ledger names the V2 that was published
      let onceAfter := (w2.pubs.filter (· == guardedPub)).length == 1
      let ledgerNames := w2.pubs.all fun pb => !pb.startsWith "V2" || some (pb.splitOn ":" |>.getLast!) == (w2.stored.v2.map toString)
      -- never a second V2: at most one commit, the live map never past V2 = 6
      let oneMaster := w2.commits ≤ 1 && w2.live ≤ 6 && (w2.pubs.filter (·.startsWith "V2full")).length ≤ 1
      -- ambiguous: the write is in the ledger though the tick reported failure; unpersisted: it is not
      let storedPhase := w1.stored.phase
      let ambOk := if mode == "ambiguous" then storedPhase == (step ccfg start obs).1.phase || name.startsWith "committingReplicas"
                   else storedPhase == start.phase || (name.startsWith "committingReplicas (V2 recorded)")
      r := r ++ [(s!"status-write failure ({mode}) on {name}: the publish it guards is not issued in that tick; the next tick issues it once, with the V2 the ledger names, and never a second V2 commit",
                  noneIssued && onceAfter && ledgerNames && oneMaster && ambOk)]
  -- the V2-recorded write fails after V2 was committed in memory: nothing is sent, the carried entry holds V2
  -- and the tick's own persist records it before any later send
  let some zv2 := seamOf "committingReplicas unpersisted v2" | return r
  let wv := swTick (some zv2) (okObs 1400) { stored := prep, mem := prep, live := 5 }
  r := r ++ [("status-write failure (unpersisted) on committingReplicas V2 recorded: V2 is committed in memory once, nothing is sent, the carried entry names it, and the tick-end persist records it before any send",
              wv.pubs.isEmpty && wv.commits == 1 && wv.mem.v2 == some 6 && wv.stored.v2 == some 6)]
  return r

/-- Successor prewarm (docs/switch-latency-analysis.md, improvement 2): issued before V1, waited for at most
    the bound, never on a failover. -/
private def prewarmResults : List (String × Bool) := Id.run do
  let bound := HandoverDrive.prewarmBoundMs
  let pstep := fun (planned : Bool) (ph : Phase) (unavail : Bool) (issued : Option Nat) (fin : Bool) (now : Nat) =>
    HandoverDrive.prewarmStep planned ph unavail issued fin now bound
  let runningReply := "STAT prewarm_state running\r\nSTAT prewarm_reason none\r\nSTAT prewarm_bytes_read 1048576\r\nEND\r\n"
  let doneReply := "STAT prewarm_state done\r\nSTAT prewarm_reason budget\r\nSTAT prewarm_bytes_read 536870912\r\nSTAT prewarm_bytes_skipped_cached 4096\r\nSTAT prewarm_bytes_budget 536870912\r\nSTAT prewarm_files_total 12\r\nSTAT prewarm_files_done 9\r\nSTAT prewarm_files_missing 1\r\nSTAT prewarm_rate_kbps 51200\r\nSTAT prewarm_elapsed_ms 10500\r\nEND\r\n"
  let mut r : List (String × Bool) := []
  -- before V1: a requested planned handover that has not asked yet asks; the entry's own V1 step is the one
  -- that ends `requested`, and from then on (demoting and later) the prewarm is never issued or waited for
  let o := okObs 2000
  let (e1, act) := Handover.step { startMs := 30000 } fresh o
  r := r ++ [("prewarm: issued BEFORE V1 — a requested planned handover asks first, and the step that sends V1 (requested -> demoting, send) is the step the wait gates",
              pstep true .requested false none false 2000 == .issue
                && e1.phase == .demoting && act == .send
                && [Phase.demoting, .draining, .promoting, .committingReplicas, .done, .aborted, .rollingBack].all fun ph =>
                     pstep true ph false none false 2000 == .proceed && pstep true ph false (some 2000) false 2001 == .proceed)]
  r := r ++ [("prewarm: asked once, then waited for while it runs (V1 held), V1 follows the moment the run is finished",
              pstep true .requested false (some 2000) false 2001 == .wait
                && pstep true .requested false (some 2000) false (2000 + bound - 1) == .wait
                && pstep true .requested false (some 2000) true 2500 == .proceed
                && pstep true .requested false (some 2000) true 2000 == .proceed)]
  -- the bound: the window never waits longer than prewarmBoundMs for it
  let waits := (List.range (bound + 200)).filter fun dt => pstep true .requested false (some 7000) false (7000 + dt) == .wait
  r := r ++ [("prewarm: the wait is BOUNDED — still running at issued + bound, V1 goes on (no tick after the bound waits); the bound is 60 s and the wait is never longer than it",
              bound == 60000
                && pstep true .requested false (some 7000) false (7000 + bound) == .proceed
                && pstep true .requested false (some 7000) false (7000 + bound + 5000) == .proceed
                && waits.length == bound
                && waits.all (· < bound))]
  r := r ++ [("prewarm: NOT on a failover — a handover that is not planned (no entry: failover, drain without a handover) never issues nor waits, whatever the state; a successor that cannot be asked (no op, unreadable reply, switch off) does not delay V1",
              [Phase.requested, .demoting, .promoting, .done].all (fun ph =>
                  pstep false ph false none false 2000 == .proceed
                    && pstep false ph false (some 2000) false 2001 == .proceed)
                && pstep true .requested true none false 2000 == .proceed
                && pstep true .requested true (some 2000) false 2001 == .proceed)]
  r := r ++ [("prewarm: flared command lines and reply parsing — `prewarm start 0 <bound ms>` (budget and rate flared's defaults), status and cancel; done/aborted end the wait, running/idle/no reply do not",
              HandoverDrive.prewarmCmd == "prewarm start 0 60000"
                && HandoverDrive.prewarmStatusCmd == "prewarm status" && HandoverDrive.prewarmCancelCmd == "prewarm cancel"
                && HandoverDrive.prewarmState runningReply == some "running"
                && HandoverDrive.prewarmState doneReply == some "done"
                && HandoverDrive.prewarmState "SERVER_ERROR prewarm_no_files\r\n" == none
                && HandoverDrive.prewarmFinished (some "done") && HandoverDrive.prewarmFinished (some "aborted")
                && !HandoverDrive.prewarmFinished (some "running") && !HandoverDrive.prewarmFinished (some "idle")
                && !HandoverDrive.prewarmFinished none)]
  -- V1 after a cancel: not before the stop is observed, or the bound passes (then it is logged and counted by the caller)
  let sbound := HandoverDrive.prewarmStopBoundMs
  let sstep := fun (st : Option String) (w : Nat) => HandoverDrive.prewarmStopStep st w sbound
  r := r ++ [("prewarm: after a cancel V1 is NOT sent until the stop is observed — running / idle-not-yet / unreadable reply keep polling inside the bound, done / aborted / idle release it",
              sstep (some "running") 0 == .poll && sstep (some "running") (sbound - 1) == .poll
                && sstep none 0 == .poll && sstep none (sbound - 1) == .poll
                && sstep (some "aborted") 0 == .stopped && sstep (some "done") 500 == .stopped
                && sstep (some "idle") 0 == .stopped
                && sstep (some "aborted") (sbound + 1000) == .stopped)]
  r := r ++ [("prewarm: the stop wait is BOUNDED (2 s, polled every 100 ms): at the bound an unconfirmed stop gives up — V1 goes on and the caller logs and counts it (flare_operator_prewarm_stop_unconfirmed_total)",
              sbound == 2000 && HandoverDrive.prewarmStopPollMs == 100
                && sstep (some "running") sbound == .giveUp && sstep none (sbound + 5000) == .giveUp
                && ((List.range (sbound + 100)).filter fun w => sstep (some "running") w == .poll).length == sbound
                && sbound < HandoverDrive.prewarmBoundMs)]
  r := r ++ [("prewarm: the log line carries the run's stats (state/reason, bytes read and already cached, budget, files, rate, flared's elapsed time); no reply says so",
              HandoverDrive.prewarmSummary (some doneReply) == "done/budget, read 536870912 B, already cached 4096 B, budget 536870912 B, files 9/12 (1 gone), rate 51200 KB/s, flared elapsed 10500 ms"
                && HandoverDrive.prewarmSummary none == "no reply")]
  return r

/-- The prewarm RPCs' deadlines, on a model with a virtual clock: state = (clock ms, deadlines handed to the RPCs).
    `answer clock cmd` = (ms the RPC takes if it is allowed to, its reply); an RPC takes at most the deadline it
    was given (the real one is killed there: no answer), unless `ignoresDeadline` (a misbehaving transport: it
    returns when it likes, and the phase must still not believe a reply that came after the bound). -/
private def prewarmModel (answer : Nat → String → Nat × Option String) (ignoresDeadline : Bool := false) :
    HandoverDrive.PrewarmEnv (StateM (Nat × List Nat)) where
  rpc := fun timeout cmd => do
    let (clock, dl) ← get
    let (took, reply) := answer clock cmd
    if took <= timeout || ignoresDeadline then
      set (clock + took, timeout :: dl)
      pure reply
    else
      set (clock + timeout, timeout :: dl)
      pure none
  nowMs := do pure (← get).1
  sleepMs := fun ms => modify fun (c, d) => (c + ms, d)

private def prewarmOutcomeResults : List (String × Bool) := Id.run do
  let rep := fun (state reason : String) (read skipped total missing : Nat) =>
    some s!"STAT prewarm_state {state}\r\nSTAT prewarm_reason {reason}\r\nSTAT prewarm_bytes_read {read}\r\nSTAT prewarm_bytes_skipped_cached {skipped}\r\nSTAT prewarm_files_total {total}\r\nSTAT prewarm_files_done {total}\r\nSTAT prewarm_files_missing {missing}\r\nEND\r\n"
  let nw := fun (r : String) => HandoverDrive.PrewarmOutcome.notWarmed r
  let mut r : List (String × Bool) := []
  r := r ++ [("prewarm outcome: bytes read > 0 is warmed (also when the budget ended it); an aborted run that read some is partly warmed",
              HandoverDrive.prewarmOutcome (rep "done" "completed" 4096 0 3 0) == .warmed 4096 none
                && HandoverDrive.prewarmOutcome (rep "done" "budget" 536870912 0 3 0) == .warmed 536870912 none
                && HandoverDrive.prewarmOutcome (rep "aborted" "memory" 8192 0 3 0) == .warmed 8192 (some "memory"))]
  r := r ++ [("prewarm outcome: bytes = 0 is NOT warmed, with the reason (budget / free-memory floor / unobservable memory / everything cached / no files / files gone / stopped)",
              HandoverDrive.prewarmOutcome (rep "done" "budget" 0 0 3 0) == nw "budget"
                && HandoverDrive.prewarmOutcome (rep "aborted" "memory" 0 0 3 0) == nw "free-memory floor"
                && HandoverDrive.prewarmOutcome (rep "aborted" "memory_unknown" 0 0 3 0) == nw "memory unobservable"
                && HandoverDrive.prewarmOutcome (rep "done" "completed" 0 1048576 3 0) == nw "already cached"
                && HandoverDrive.prewarmOutcome (rep "done" "completed" 0 0 0 0) == nw "no files"
                && HandoverDrive.prewarmOutcome (rep "done" "completed" 0 0 3 3) == nw "files gone"
                && HandoverDrive.prewarmOutcome (rep "aborted" "deadline" 0 0 3 0) == nw "stopped before reading (deadline)"
                && HandoverDrive.prewarmOutcome (rep "aborted" "unsupported" 0 0 3 0) == nw "unsupported")]
  r := r ++ [("prewarm outcome: no reply / a run still going are not a success; a refused start says why (old flared: no prewarm command)",
              HandoverDrive.prewarmOutcome none == nw "no reply"
                && HandoverDrive.prewarmOutcome (rep "running" "none" 0 0 3 0) == nw "not finished (running)"
                && HandoverDrive.prewarmRefusal (some "ERROR\r\n") == "refused (no prewarm command: older flared)"
                && HandoverDrive.prewarmRefusal (some "SERVER_ERROR prewarm_no_files\r\n") == "no files"
                && HandoverDrive.prewarmRefusal (some "SERVER_ERROR prewarm_memory_unknown\r\n") == "memory unobservable"
                && HandoverDrive.prewarmRefusal (some "SERVER_ERROR prewarm_memory\r\n") == "free-memory floor"
                && HandoverDrive.prewarmReplyComplete "SERVER_ERROR prewarm_memory\r\n"
                && HandoverDrive.prewarmReplyComplete "ERROR\r\n"
                && HandoverDrive.prewarmReplyComplete "CLIENT_ERROR prewarm_out_of_range budget_mb\r\n"
                && HandoverDrive.prewarmReplyComplete "STAT prewarm_state running\r\nEND\r\n"
                && !HandoverDrive.prewarmReplyComplete "STAT prewarm_state running\r\n"
                && !HandoverDrive.prewarmReplyComplete ""
                && (HandoverDrive.PrewarmOutcome.notWarmed (HandoverDrive.prewarmRefusal (some "SERVER_ERROR prewarm_memory\r\n"))).metricReason == "memory_floor"
                && HandoverDrive.prewarmRefusal (some "CLIENT_ERROR prewarm_out_of_range budget_mb\r\n") == "refused (CLIENT_ERROR prewarm_out_of_range budget_mb)"
                && HandoverDrive.prewarmRefusal none == "no reply")]
  r := r ++ [("prewarm outcome: the text and the metric label say 'not warmed (reason)' distinctly from a success",
              (HandoverDrive.prewarmOutcome (rep "done" "budget" 0 0 3 0)).describe.startsWith "not warmed (budget)"
                && (HandoverDrive.prewarmOutcome (rep "done" "completed" 100 0 3 0)).describe.startsWith "warmed"
                && (HandoverDrive.prewarmOutcome (rep "done" "completed" 100 0 3 0)).metricReason == "warmed"
                && (HandoverDrive.prewarmOutcome (rep "aborted" "memory" 0 0 3 0)).metricReason == "memory_floor"
                && (HandoverDrive.prewarmOutcome (rep "done" "completed" 0 1 3 0)).metricReason == "already_cached"
                && (nw "refused (x)").metricReason == "refused")]
  return r

private def prewarmRpcResults : List (String × Bool) := Id.run do
  let bound := HandoverDrive.prewarmStopBoundMs
  let poll := HandoverDrive.prewarmStopPollMs
  let runR := "STAT prewarm_state running\r\nEND\r\n"
  let doneR := "STAT prewarm_state aborted\r\nSTAT prewarm_reason cancelled\r\nEND\r\n"
  let run := fun (m : HandoverDrive.PrewarmEnv (StateM (Nat × List Nat))) =>
    (HandoverDrive.prewarmStopPhase m bound poll).run (0, [])
  let mut r : List (String × Bool) := []
  -- an RPC that never answers: cancel and every poll end at their deadline; the phase ends within the bound
  let (never, (clk1, dls1)) := run (prewarmModel fun _ _ => (1000000, none))
  r := r ++ [("prewarm RPC deadline: a successor that NEVER answers — the stop phase ends within the 2 s bound (not kubectl's 30 s), the stop is NOT confirmed, and no RPC was given more than the time left",
              !never.stopped && never.last.isNone && clk1 <= bound && never.waited <= bound && never.waited == clk1
                && dls1.all (· <= bound) && dls1.getLast? == some bound)]
  -- slow answers inside the bound: observed late, still confirmed, still inside the bound
  let (slow, (clk2, _)) := run (prewarmModel fun clock cmd =>
    if cmd == HandoverDrive.prewarmCancelCmd then (300, some runR)
    else if clock < 900 then (200, some runR) else (200, some doneR))
  r := r ++ [("prewarm RPC deadline: slow answers (300 ms cancel, 200 ms polls) — the stop is observed once the run is over, inside the bound",
              slow.stopped && clk2 <= bound && slow.waited == clk2 && HandoverDrive.prewarmSummary slow.last == HandoverDrive.prewarmSummary (some doneR))]
  -- every answer is slow and running: polling stops at the bound, never past it
  let (slowRun, (clk3, dls3)) := run (prewarmModel fun _ _ => (450, some runR))
  r := r ++ [("prewarm RPC deadline: answers that keep saying running — polled until the bound, then given up (not confirmed), ended within the bound; the last RPC is cut to the time left",
              !slowRun.stopped && clk3 <= bound && slowRun.waited <= bound && dls3.all (· <= bound) && dls3.all (· > 0))]
  -- an answer that arrives AFTER the bound is ignored (the stop is not claimed from it)
  let (late, _) := run (prewarmModel (ignoresDeadline := true) fun _ _ => (bound + 500, some doneR))
  r := r ++ [("prewarm RPC deadline: a reply that arrives after the bound is ignored — NOT CONFIRMED, V1's evidence is not taken from a late answer",
              !late.stopped && late.last.isNone)]
  -- a reply inside the bound after a first slow one is accepted; the cancel's own reply can confirm at once
  let (quick, (clk4, dls4)) := run (prewarmModel fun _ _ => (50, some doneR))
  r := r ++ [("prewarm RPC deadline: a prompt answer to the cancel confirms the stop with no poll",
              quick.stopped && clk4 == 50 && dls4.length == 1)]
  -- the deadline of one RPC is the cap, and never more than what is left; nothing left = no RPC
  r := r ++ [("prewarm RPC deadline: start / status RPCs get min(cap 3 s, time left to the 60 s bound); with nothing left none is made",
              HandoverDrive.prewarmRpcDeadline 60000 HandoverDrive.prewarmRpcCapMs == some 3000
                && HandoverDrive.prewarmRpcDeadline 1200 HandoverDrive.prewarmRpcCapMs == some 1200
                && HandoverDrive.prewarmRpcDeadline 0 HandoverDrive.prewarmRpcCapMs == none
                && HandoverDrive.prewarmRpcCapMs < 30000 && HandoverDrive.prewarmRpcCapMs > 0)]
  -- the wait phase's worst case: ticks of status RPCs, each cut to min(cap, left): the sum never passes the bound
  let waitSim := Id.run do
    let mut clock := 0
    let mut ticks := 0
    while clock < HandoverDrive.prewarmBoundMs && ticks < 100000 do
      ticks := ticks + 1
      match HandoverDrive.prewarmRpcDeadline (HandoverDrive.prewarmBoundMs - clock) HandoverDrive.prewarmRpcCapMs with
      | some d => clock := clock + d      -- a flared that never answers: each RPC runs to its deadline
      | none => clock := HandoverDrive.prewarmBoundMs
    return clock
  r := r ++ [("prewarm RPC deadline: a flared that hangs in the wait phase cannot stretch the 60 s bound — status RPCs run to their (shrinking) deadlines and end exactly at the bound",
              waitSim == HandoverDrive.prewarmBoundMs)]
  r := r ++ [("kubectlBounded: timeout seconds are rendered with milliseconds (GNU timeout takes 1.500)",
              Kubectl.timeoutSecs 1500 == "1.500" && Kubectl.timeoutSecs 2000 == "2.000" && Kubectl.timeoutSecs 5 == "0.005"
                && Kubectl.timeoutSecs 100 == "0.100" && Kubectl.timeoutSecs 60000 == "60.000")]
  return r

/-- E2E 52367042204 (node-ops S8 / S9 / S10): an abort with no rollback map
    (the old master Terminating) starts again in `requested` with V1 already
    sent. The map names the old master master/down, and that entry is not moot. -/
private def reRequestedResults : List (String × Bool) := Id.run do
  let cfg : Config := {}
  let sent := recordSent (step cfg fresh (okObs 1100)).1 42
  let again := restartAfterDemote { sent with phase := .aborted } "s:12121" 2000
  let third := restartAfterDemote { again with phase := .aborted } "s:12121" 3000
  let demoted := apply pair sent
  let kept := fun (e : Entry) =>
    !requestedOldNotMaster e (activeMasterIn demoted)
      && staleRequestedSuccessors { entries := [e] } cfg (activeMasterIn demoted) == []
  let reReg : FlareClusterState := { pair with nodeMap := pair.nodeMap.map fun (k, n) =>
    if k == "m:12121" then (k, { n with role := .Slave, state := .Prepare }) else (k, n) }
  -- a retry after the rollback is a new entry that sent no map of its own
  let retried := retryDecision cfg (some { sent with phase := .aborted, vBack := some 44, rbWindowClosed := true, oldUid := "p1" })
    "m:12121" "p1" 100000 0 (some "s:12121")
  let mut r : List (String × Bool) := []
  r := r ++ [("handover: a handover started again after its demote (V1 sent, the old master master/down) is not moot and its successor stays held",
              again.phase == .requested && again.attempt == 2 && again.v1 == some 42
                && roleOf demoted "m:12121" == some (.Master, .Down) && kept again)]
  r := r ++ [("handover: nor is the third attempt",
              third.phase == .requested && third.attempt == 3 && third.v1 == some 42 && kept third)]
  r := r ++ [("handover: nor is it for the next leader, which reads it from the ledger JSON",
              (Entry.fromJson? (Entry.toJson again)).any kept)]
  r := r ++ [("handover: a retry after the rollback map (attempt 2, no map sent by it) is still moot when the old master registered again as a slave",
              retried.any fun e => e.attempt == 2 && e.v1.isNone
                && requestedOldNotMaster e (activeMasterIn reReg) && !requestedOldNotMaster e (activeMasterIn pair)
                && staleRequestedSuccessors { entries := [e] } cfg (activeMasterIn reReg) == ["s:12121"])]
  return r

-- the checks are one long `do` (each `r := r ++ …` nests the rest): past
-- ~70 of them the default recursion depth is exceeded
set_option maxRecDepth 4096 in
/-- Every check: (name, ok). -/
def results : List (String × Bool) := Id.run do
  let cfg : Config := {}
  let mut r : List (String × Bool) := []
  -- requested → demoting once the successor is eligible and the counters read
  let (e1, a1) := step cfg fresh (okObs 1100)
  r := r ++ [("handover: requested → demoting (send V1) with an eligible successor and readable counters",
              e1.phase == .demoting && a1 == .send && e1.dropped0 == some 3 && e1.oldBoot == some 7 && e1.demotedMs == 1100)]
  -- unreadable counters keep it requested; after startMs it gives up (no map was sent)
  let (e1b, a1b) := step cfg fresh { okObs 1100 with droppedToSuccessor := none }
  r := r ++ [("handover: unreadable counters keep it requested", e1b.phase == .requested && a1b == .none)]
  let (e1c, a1c) := step cfg fresh { okObs 40000 with successorEligible := false }
  r := r ++ [("handover: a successor that never becomes eligible ends it unsent (aborted, finish)",
              e1c.phase == .aborted && a1c == .finish && e1c.v1.isNone)]
  -- R3 / SAF-08 (review of the a8b9793 matrix): no demote until the
  -- successor's own reading is eligible and its binding readable; the binding
  -- read then is what the drain proves, any other one aborts
  let (e1r, a1r) := step cfg fresh { okObs 1100 with successorR3 := false }
  r := r ++ [("handover: a successor whose R3 reading is not eligible keeps it requested (no V1, the master is kept)",
              e1r.phase == .requested && a1r == .none && e1r.v1.isNone)]
  let (e1u, a1u) := step cfg fresh { okObs 1100 with successorBinding := none }
  r := r ++ [("handover: an unreadable successor binding keeps it requested", e1u.phase == .requested && a1u == .none)]
  r := r ++ [("handover: the demote records the successor's binding", e1.successorBinding == "u1|b1|c1")]
  let e1x := recordSent e1 42
  let (e1y, a1y) := step cfg e1x { okObs 1200 with oldMapVersion := some 42, successorBinding := some "u1|b2|c1" }
  r := r ++ [("handover: the successor restarted (another boot) after the demote → aborted, rollback sent",
              e1y.phase == .aborted && a1y == .send)]
  let (e1z, _) := step cfg e1x { okObs 1200 with oldMapVersion := some 42, successorBinding := none }
  r := r ++ [("handover: an unreadable successor binding is not a change", e1z.phase == .draining)]
  let ep : Entry := { e1x with phase := .promoting, drainProven := true }
  let (ep1, ap1) := step cfg ep { okObs 1300 with successorBinding := some "u1|b1|c9" }
  r := r ++ [("handover: another copy before V2 → aborted, no promote", ep1.phase == .aborted && ap1 == .send && ep1.v2.isNone)]
  let (ep2, ap2) := step cfg ep (okObs 1300)
  r := r ++ [("handover: the same binding before V2 → V2 sent", ep2.phase == .promoting && ap2 == .send)]
  r := r ++ [("handover: the successor binding survives the ledger JSON",
              (Entry.fromJson? (Entry.toJson e1)).map (·.successorBinding) == some "u1|b1|c1")]
  -- review of 92a73e6: the picker and the per-tick check share one candidate
  -- predicate — a repair-pending first slave is skipped for a healthy second
  let three : FlareClusterState :=
    { nodeMap := [("m:12121", node "m" .Master .Active 0), ("s:12121", node "s" .Slave .Active 0),
                  ("t:12121", node "t" .Slave .Active 0), ("u:12121", node "u" .Slave .Prepare 0),
                  ("x:12121", node "x" .Slave .Active 1)],
      partitionMap := [(0, { master := some "m:12121", slaves := ["s:12121", "t:12121", "u:12121"] })] }
  let all := ["s:12121", "t:12121", "u:12121", "x:12121", "m:12121"]
  r := r ++ [("handover: successor candidates skip a slave with a replica repair pending (the healthy second one remains)",
              successorCandidates three ["s:12121", "t:12121", "u:12121"] 0 "m:12121" all ["s:12121"] == ["t:12121"])]
  r := r ++ [("handover: successor candidates are Active slaves of the partition, Ready, in map order (not Prepare, not another partition, not the old master)",
              successorCandidates three ["s:12121", "t:12121", "u:12121", "x:12121", "m:12121"] 0 "m:12121" all [] == ["s:12121", "t:12121"]
                && successorCandidates three ["s:12121", "t:12121"] 0 "m:12121" ["t:12121"] [] == ["t:12121"])]
  -- CI 40846298380: a master from before the handover is recognised as such
  let modern := "STAT reconstruction_boot_id 7\r\nSTAT proxy_write_in_flight 0\r\nSTAT proxy_write_failed 0\r\nEND\r\n"
  let rc56 := "STAT curr_items 5\r\nSTAT rocksdb_master_id x\r\nEND\r\n"
  let rc65 := "STAT reconstruction_boot_id 7\r\nSTAT proxy_write_dropped 0\r\nEND\r\n"
  r := r ++ [("handover: an old master with a boot id and the forward counters can be handed over",
              oldMasterCanHandOver (some modern) && !oldMasterPredatesHandover (some modern))]
  r := r ++ [("handover: a complete reply without them (rc56, rc65-rc68 shapes) predates the handover; unreadable or incomplete is neither",
              oldMasterPredatesHandover (some rc56) && oldMasterPredatesHandover (some rc65)
                && !oldMasterPredatesHandover none && !oldMasterPredatesHandover (some "STAT curr_items 5\r\n")
                && !oldMasterCanHandOver none)]
  r := r ++ [("handover (review of 7ae666c): a modern reply missing one gauge or the boot id is neither older nor handed over (fail closed: wait)",
              !oldMasterPredatesHandover (some "STAT reconstruction_boot_id 7\r\nSTAT proxy_write_in_flight 0\r\nEND\r\n")
                && !oldMasterPredatesHandover (some "STAT reconstruction_boot_id 7\r\nSTAT proxy_write_failed 0\r\nEND\r\n")
                && !oldMasterCanHandOver (some "STAT reconstruction_boot_id 7\r\nSTAT proxy_write_in_flight 0\r\nEND\r\n")
                && !oldMasterCanHandOver (some "STAT proxy_write_in_flight 0\r\nSTAT proxy_write_failed 0\r\nEND\r\n")
                && !oldMasterPredatesHandover (some "STAT proxy_write_in_flight 0\r\nSTAT proxy_write_failed 0\r\nEND\r\n"))]
  -- review of 67e27eb: the FSM's drain leaves a master the handover step did
  -- not see Terminating, and every Terminating master when it saw nothing
  r := r ++ [("handover: a master Terminating after the handover step saw it alive is deferred to the next pass; one it saw Terminating is not",
              drainDeferred (some ["m:12121"]) ["m:12121"] ["m:12121"] == ["m:12121"]
                && drainDeferred (some []) ["m:12121"] ["m:12121"] == [])]
  r := r ++ [("handover: with no observation by the handover step (ledger or pods unreadable), every Terminating Active master is deferred (fail closed); a Terminating slave is not",
              drainDeferred none ["m:12121", "s:12121"] ["m:12121"] == ["m:12121"])]
  -- 48417530156 (placement-spread 6): a requested handover whose old master
  -- is gone is dropped, so its successor is not held from that pass's failover
  r := r ++ [("handover: a requested entry whose old master's pod is gone or replaced is dropped (no map was sent); one still the same process is kept",
              requestedOldGone fresh false && !requestedOldGone fresh true
                && blockedKeys { entries := [fresh] } == [fresh.successor])]
  r := r ++ [("handover: an entry that sent a map is not dropped by that rule (its own abort and rollback decide)",
              !requestedOldGone (recordSent e1 42) false)]
  -- 51726108162 (placement-spread 4): the pod was still read Terminating, the
  -- map already named the replaced pod a slave; the successor is not held
  let reReg : FlareClusterState := { pair with nodeMap := pair.nodeMap.map fun (k, n) =>
    if k == "m:12121" then (k, { n with role := .Slave, state := .Prepare }) else (k, n) }
  r := r ++ [("handover: the map's Active master of the partition is read as such; a slave, a re-registered old master or another partition is not",
              activeMasterIn pair "m:12121" 0 && !activeMasterIn pair "s:12121" 0
                && !activeMasterIn reReg "m:12121" 0 && !activeMasterIn pair "m:12121" 1)]
  r := r ++ [("handover: a requested entry whose old master the map no longer names the Active master is moot; one still the master, or one that sent a map, is not",
              requestedOldNotMaster fresh (activeMasterIn reReg) && !requestedOldNotMaster fresh (activeMasterIn pair)
                && !requestedOldNotMaster (recordSent e1 42) (activeMasterIn reReg))]
  r := r ++ [("handover: a moot requested entry's successor is released; a live one's, or a sent entry's, is not",
              staleRequestedSuccessors { entries := [fresh] } cfg (activeMasterIn reReg) == ["s:12121"]
                && staleRequestedSuccessors { entries := [fresh] } cfg (activeMasterIn pair) == []
                && staleRequestedSuccessors { entries := [recordSent e1 42] } cfg (activeMasterIn reReg) == [])]
  r := r ++ [("handover: a successor another entry still blocks stays held",
              staleRequestedSuccessors { entries := [fresh, { recordSent e1 42 with partition := 1 }] } cfg
                (activeMasterIn reReg) == [])]
  -- V1: old master master/down, successor still slave; blocked from refill
  let e1s := recordSent e1 42
  let s1 := apply pair e1s
  r := r ++ [("handover: V1 = old master Master/Down, successor still Slave/Active",
              roleOf s1 "m:12121" == some (.Master, .Down) && roleOf s1 "s:12121" == some (.Slave, .Active) && e1s.v1 == some 42)]
  r := r ++ [("handover: the successor is blocked from promotion while demoting",
              blockedKeys { entries := [e1s] } == ["s:12121"] && ownedMasters { entries := [e1s] } == ["m:12121"])]
  -- demoting → draining when the old master reports ≥ V1
  let (e2, _) := step cfg e1s { okObs 1200 with oldMapVersion := some 41 }
  r := r ++ [("handover: the old master below V1 keeps it demoting", e2.phase == .demoting)]
  let (e3, a3) := step cfg e1s { okObs 1200 with oldMapVersion := some 42 }
  r := r ++ [("handover: the old master at V1 → draining", e3.phase == .draining && a3 == .none)]
  -- draining → promoting only with nothing in flight AND no new drop / failure
  let (e4, a4) := step cfg e3 { okObs 1300 with inFlightToSuccessor := some 2 }
  r := r ++ [("handover: forwards in flight keep it draining", e4.phase == .draining && a4 == .none)]
  let (e5, _) := step cfg e3 { okObs 1300 with droppedToSuccessor := some 4 }
  r := r ++ [("handover: a drop to the successor since the start never promotes (in flight 0 is not delivery)", e5.phase == .draining)]
  let (e6, a6) := step cfg e3 (okObs 1300)
  r := r ++ [("handover: drained clean → promoting (send V2), the drain recorded as proven",
              e6.phase == .promoting && a6 == .send && e6.drainProven)]
  -- V2: successor master, old master proxy, partition master = successor
  let e6s := recordSent e6 43
  let s2 := apply pair e6s
  r := r ++ [("handover: V2 = successor Master/Active, old master Proxy, partition master = successor",
              roleOf s2 "s:12121" == some (.Master, .Active) && roleOf s2 "m:12121" == some (.Proxy, .Active)
                && (s2.partitionMap.find? (·.1 == 0)).map (·.2.master) == some (some "s:12121")
                && blockedKeys { entries := [e6s] } == [])]
  -- the decision made before V1 is checked against the LIVE map's version: `apply`
  -- bumps the version of the state it returns once per node it sets
  -- (E2E 49236305457: "decided for v306, V2 would be v308")
  let live1 : FlareClusterState := { pair with nodeMapVersion := 11 }
  r := r ++ [("handover: apply bumps the applied state's version per node, the commit base is the live map's own — a decision for live+1 stands when nothing moved, and not when the live map moved",
              (apply live1 e6s).nodeMapVersion != live1.nodeMapVersion
                && commitBaseVersion live1 == 11
                && (HandoverWindow.legacyDecisionStands 12 (commitBaseVersion live1) true true).isNone
                && (HandoverWindow.legacyDecisionStands 12 (apply live1 e6s).nodeMapVersion true true).isSome
                && (HandoverWindow.legacyDecisionStands 12 (commitBaseVersion { live1 with nodeMapVersion := 12 }) true true).isSome)]
  -- promoting → done only when every entry pod has V2 and the successor says master
  let (e7, a7) := step cfg e6s { okObs 1400 with entryVersions := [("m:12121", some 43), ("s:12121", some 42)], successorOwnRole := some "master" }
  r := r ++ [("handover: a pod still below V2 keeps it promoting", e7.phase == .promoting && a7 == .none)]
  let (e8, a8) := step cfg e6s { okObs 1400 with entryVersions := [("m:12121", some 43), ("s:12121", some 43), ("p:12121", none)], successorOwnRole := some "master" }
  r := r ++ [("handover: an unreadable pod version keeps it promoting", e8.phase == .promoting && a8 == .none)]
  let (e9, a9) := step cfg e6s { okObs 1400 with entryVersions := [("m:12121", some 43), ("s:12121", some 44)], successorOwnRole := some "master" }
  r := r ++ [("handover: every pod at V2 and the successor master → done", e9.phase == .done && a9 == .finish)]
  -- aborts before promoting, with a rollback map
  let (ea, aa) := step cfg e3 { okObs 1300 with successorEligible := false }
  r := r ++ [("handover: an ineligible successor while draining aborts with a rollback map",
              ea.phase == .aborted && aa == .send)]
  let (eb, _) := step cfg e3 { okObs (1100 + cfg.handoverMs) with inFlightToSuccessor := some 1 }
  r := r ++ [("handover: not drained within Th aborts", eb.phase == .aborted)]
  let (eb2, ab2) := step cfg e3 (okObs (1100 + cfg.handoverMs + 3000))
  r := r ++ [("handover: a drain first observed clean after Th still promotes (progress before the bound)",
              eb2.phase == .promoting && ab2 == .send && eb2.drainProven)]
  let (eb3, _) := step cfg e1s { okObs (1100 + cfg.handoverMs + 3000) with oldMapVersion := some 42 }
  r := r ++ [("handover: V1 first observed applied after Th still moves to draining", eb3.phase == .draining)]
  let (eb4, _) := step cfg e1s { okObs (1100 + cfg.handoverMs) with oldMapVersion := some 41 }
  r := r ++ [("handover: V1 not applied by Th aborts", eb4.phase == .aborted)]
  let (ec, _) := step cfg e3 { okObs 1300 with oldBoot := some 8 }
  r := r ++ [("handover: the old master restarted aborts", ec.phase == .aborted)]
  let eas := recordSent ea 44
  let s3 := apply pair eas
  r := r ++ [("handover: the rollback map puts the old master back Master/Active",
              roleOf s3 "m:12121" == some (.Master, .Active) && roleOf s3 "s:12121" == some (.Slave, .Active) && eas.vBack == some 44)]
  let (ed, ad) := step cfg eas { okObs 1400 with entryVersions := [("m:12121", some 44), ("s:12121", some 44)] }
  r := r ++ [("handover: the rollback ends when every pod has it", ed.phase == .aborted && ad == .finish)]
  -- promoting never aborts
  let (ee, _) := step cfg e6s { okObs 99999 with successorEligible := false }
  r := r ++ [("handover: promoting is never aborted", ee.phase == .promoting)]
  -- persistence round trip
  let l : Ledger := { entries := [e6s, eas] }
  let back := Ledger.fromJson? l.toJson
  r := r ++ [("handover: the ledger survives a JSON round trip",
              match back with
              | some b => b.entries.length == 2 && (b.entries.map (·.phase)) == [.promoting, .aborted]
                            && (b.entries.map (·.drainProven)) == [true, false]
                            && (b.entries.map (·.v2)) == [some 43, none] && (b.entries.map (·.vBack)) == [none, some 44]
              | none => false)]
  r := r ++ [("handover: a malformed entry fails the whole ledger",
              (Ledger.fromJson? (Lean.Json.mkObj [("entries", Lean.Json.arr #[Lean.Json.mkObj [("partition", Lean.Json.str "x")]])])).isNone)]
  -- the old master's pod went away mid-handover (local kind 2026-10-27: the
  -- preStop window ran out; a new pod took the name and the handover read
  -- the NEW process): promote an eligible successor, never roll back to it
  let (eg, ag) := step cfg e3 { okObs 1300 with oldSameProcess := false }
  r := r ++ [("handover: the old master pod gone mid-way + an eligible successor → promoting (send V2), NOT proven (the normal promotion rules apply)",
              eg.phase == .promoting && ag == .send && !eg.drainProven)]
  -- gone before the drain was clean (draining, forwards still in flight): no proof either
  let (eg2, _) := step cfg e3 { okObs 1300 with oldSameProcess := false, inFlightToSuccessor := some 3, droppedToSuccessor := some 9 }
  r := r ++ [("handover: the old master pod gone before a clean drain → promoting without the proof",
              eg2.phase == .promoting && !eg2.drainProven)]
  let (eg3, _) := step cfg e1s { okObs 1200 with oldSameProcess := false }
  r := r ++ [("handover: the old master pod gone while demoting → promoting without the proof",
              eg3.phase == .promoting && !eg3.drainProven)]
  let (eh, ah) := step cfg e3 { okObs 1300 with oldSameProcess := false, successorEligible := false }
  let ehs := recordSent eh 50
  r := r ++ [("handover: the old master pod gone mid-way, no eligible successor → aborted WITHOUT a rollback map",
              eh.phase == .aborted && ah == .finish && eh.noRollback && ehs.vBack.isNone
                && roleOf (apply pair ehs) "m:12121" == some (.Master, .Active))]
  -- a rollback (V1') is never sent to a pod replaced under the old master's name
  let (ej, aj) := step cfg { e3 with phase := .rollingBack } { okObs 1300 with oldSameProcess := false }
  let (ek, ak) := step cfg { e3 with phase := .rollingBack } (okObs 1300)
  r := r ++ [("handover: rollingBack with the old master pod replaced → aborted WITHOUT V1' (no master map for the new process); with the same pod → V1' is sent",
              ej.phase == .aborted && aj == .finish && ej.noRollback && ak == .send && ek.phase == .rollingBack)]
  let (ei, ai) := step cfg fresh { okObs 1100 with oldSameProcess := false }
  r := r ++ [("handover: the old master pod gone before it started → aborted unsent", ei.phase == .aborted && ai == .finish && ei.v1.isNone)]
  -- the breaker does not count a handover's placeholder (Master/Down, pod
  -- alive and Terminating), but still counts any other Down node
  let s4 := s1.addNode "x:12121" (node "x" .Proxy .Down (-1))
  let live := ["m:12121", "s:12121", "x:12121", "p:12121"]
  r := r ++ [("handover: the breaker skips the old master's placeholder, still counts another Down node",
              K8sReconciler.breakerCountedKeys s4 [] live ["m:12121"] == ["x:12121"]
                && (let all := K8sReconciler.breakerCountedKeys s4 [] live []
                    all.length == 2 && all.contains "m:12121" && all.contains "x:12121"))]
  -- the one-map drain leaves the old master of a handover in progress alone
  -- (requested … promoting, the phase saved or not), and gets it back when
  -- the handover aborted
  r := r ++ [("handover: the one-map drain is held off the old master from requested to promoting, not after an abort",
              drainHeldKeys { entries := [fresh] } == ["m:12121"] && drainHeldKeys { entries := [e1s] } == ["m:12121"]
                && drainHeldKeys { entries := [e3] } == ["m:12121"] && drainHeldKeys { entries := [e6s] } == ["m:12121"]
                && drainHeldKeys { entries := [{ e9 with phase := .done }] } == [])]
  -- L7: an abort that rolled back is retried (attempts left): the drain still
  -- leaves the master; with the attempts used up, or no rollback possible,
  -- the drain gets it back
  r := r ++ [("handover: a rolled-back abort with attempts left is retryable and held from the one-map drain",
              retryable cfg eas && drainHeldKeys { entries := [eas] } == ["m:12121"])]
  r := r ++ [("handover: the last attempt's abort is not retried; the drain gets the master back",
              !retryable cfg { eas with attempt := cfg.maxAttempts } && drainHeldKeys { entries := [{ eas with attempt := cfg.maxAttempts }] } == [])]
  r := r ++ [("handover: an abort without a rollback (old master gone) is never retried",
              !retryable cfg ehs && drainHeldKeys { entries := [ehs] } == [])]
  r := r ++ [("handover: an abort before any map was sent is retryable (nothing to roll back)",
              retryable cfg e1c)]
  -- 3dcfc5c S9: a retry due with no acceptable successor uses up its
  -- attempt, so the drain is not held without end
  let ns1 := noSuccessorAttempt { eas with attempt := 1 } 9000
  let ns2 := noSuccessorAttempt ns1 9500
  r := r ++ [("handover (3dcfc5c S9): a due retry without an acceptable successor is an abort without a map that uses up its attempt; after the last the drain gets the master back",
              ns1.attempt == 2 && ns1.phase == .aborted && ns1.v1.isNone && ns1.phaseMs == 9000
                && retryable cfg ns1 && drainHeldKeys { entries := [ns1] } == ["m:12121"]
                && ns2.attempt == cfg.maxAttempts && !retryable cfg ns2 && drainHeldKeys { entries := [ns2] } == [])]
  r := r ++ [("handover: the attempt survives the JSON round trip",
              (Ledger.fromJson? ({ entries := [{ eas with attempt := 2 }] } : Ledger).toJson).map (·.entries.map (·.attempt)) == some [2])]
  -- the commit gate: `lagging` (re-validating while the partition has only
  -- the Master/Down placeholder, the recorded history) is enough for a
  -- handover's proven successor, and for nothing else
  r := r ++ [("handover: the commit gate accepts a lagging copy only for a proven handover, never a forbidden / unknown one",
              PromotionEvidence.handoverCommitAllows .lagging && !PromotionEvidence.commitTimeAllows .lagging
                && PromotionEvidence.handoverCommitAllows .eligible
                && !PromotionEvidence.handoverCommitAllows (.forbidden "x") && !PromotionEvidence.handoverCommitAllows (.unknown "x"))]
  -- history continuation (design addendum 2-4): the phases, off by default
  let ccfg : Config := { continuation := true }
  let draining0 : Entry := { fresh with phase := .draining, demotedMs := 1100, phaseMs := 1100 }
  let draining : Entry := { draining0 with v1 := (some 5), oldBoot := (some 7), dropped0 := (some 3), failed0 := (some 0), successorBinding := "u1|b1|c1" }
  let (dOff, aOff) := step cfg draining (okObs 1200)
  let (dOn, aOn) := step ccfg draining (okObs 1200)
  r := r ++ [("continuation: a clean drain prepares (continuation on) and promotes as before (off, the default)",
              dOff.phase == .promoting && aOff == .send && dOn.phase == .preparing && aOn == .prepare && dOn.drainProven)]
  let prep := afterPrepare dOn 1300 "p0-a1-1100" 500 "9:e" "M" [("r1:12121", "u2|b2|c2"), ("r2:12121", "u3|b3|c3")]
  let none0 := afterPrepare dOn 1300 "p0-a1-1100" 500 "9:e" "M" []
  let noSucc := afterPrepare dOn 1300 "" 0 "" "" []
  r := r ++ [("continuation: after the prepare, committingReplicas with the prepared list; no replica besides the successor (2 copies) = still committingReplicas with the hid kept; the successor not prepared (no hid) = promote as before",
              prep.phase == .committingReplicas && prep.prepared.length == 2 && prep.contSeq == some 500
                && none0.phase == .committingReplicas && none0.prepared.isEmpty && none0.hid == "p0-a1-1100"
                && none0.toEpoch == "9:e" && none0.contMasterId == "M" && none0.contSeq == some 500
                && noSucc.phase == .promoting && noSucc.hid.isEmpty)]
  -- 2 copies: the successor alone continues (V2 for it, then promoting with the hid, then done)
  let (z1, za1) := step ccfg none0 (okObs 1400)
  let zSent := recordSent none0 9
  let (z2, za2) := step ccfg zSent (okObs 1500)
  let zFull := recordSent z2 9
  let (z3, za3) := step ccfg zFull { okObs 1600 with entryVersions := [("s:12121", some 9)], successorOwnRole := some "master", successorAlive := true, successorEpoch := some "9:e" }
  r := r ++ [("continuation (2 copies): no prepared replica still commits V2 (sendTargeted), then promotes with the hid kept, arms the successor and is done; WAL pin release is due at once (no continued replica to wait for)",
              z1.phase == .committingReplicas && za1 == .sendTargeted
                && z2.phase == .promoting && za2 == .send && z2.hid == "p0-a1-1100" && !z2.fullSent
                && zFull.fullSent && z3.phase == .done && za3 == .finish
                && FlareOperator.HistoryContinuation.releaseReady 500 [] [])]
  let tsrc : FlareOperator.HistoryContinuation.SourceObs := { latestSeq := some 100, epoch := some "3:e", masterId := some "m" }
  let tb : FlareOperator.HistoryContinuation.ReplicaObs :=
    { key := "r:12121", bindingAtStart := some "b", bindingNow := some "b", cursor := some 90, followState := some "idle",
      epoch := some "3:e", masterId := some "m", inFlightFromOld := some 0,
      activeSlave := true, ready := true, r3Eligible := true }
  let tw := fun (x : FlareOperator.HistoryContinuation.ReplicaObs) => FlareOperator.HistoryContinuation.tailBehind tsrc (some 100) (some 100) x
  r := r ++ [("continuation prepare: the tail wait is only for a replica the barrier would accept once its cursor reached L (every other exclusion, and an unstable or unreadable barrier, is not waited for)",
              tw tb
                && (FlareOperator.HistoryContinuation.excluded tsrc (some 100) (some 100) { tb with cursor := some 100 }).isNone
                && !tw { tb with cursor := some 100 } && !tw { tb with cursor := none }
                && !tw { tb with repairPending := true } && !tw { tb with partialCopy := true }
                && !tw { tb with quarantined := true } && !tw { tb with ready := false }
                && !tw { tb with activeSlave := false } && !tw { tb with r3Eligible := false }
                && !tw { tb with needsRebuild := true } && !tw { tb with followState := some "stopped" }
                && !tw { tb with bindingAtStart := none } && !tw { tb with bindingNow := none }
                && !tw { tb with bindingNow := some "other" }
                && !tw { tb with epoch := some "4:x" } && !tw { tb with epoch := none }
                && !tw { tb with masterId := some "other" } && !tw { tb with masterId := none }
                && !tw { tb with inFlightFromOld := some 2 } && !tw { tb with inFlightFromOld := none }
                && !FlareOperator.HistoryContinuation.tailBehind tsrc (some 99) (some 100) tb
                && !FlareOperator.HistoryContinuation.tailBehind tsrc none (some 100) tb
                && !FlareOperator.HistoryContinuation.tailBehind { tsrc with latestSeq := none } (some 100) none tb
                && !FlareOperator.HistoryContinuation.tailBehind { tsrc with epoch := none } (some 100) (some 100) tb)]
  let (c1, ca1) := step ccfg prep (okObs 1400)
  r := r ++ [("continuation: committingReplicas sends V2 to the prepared replicas only first (sendTargeted)",
              c1.phase == .committingReplicas && ca1 == .sendTargeted)]
  let sent := recordSent prep 9
  let (c2, ca2) := step ccfg sent { okObs 1500 with committedKeys := ["r1:12121"] }
  let (c3, ca3) := step ccfg c2 { okObs 1600 with committedKeys := ["r2:12121", "x:12121"] }
  r := r ++ [("continuation: commits are accumulated (only prepared keys); all committed -> promoting",
              c2.phase == .committingReplicas && c2.committed == ["r1:12121"] && ca2 == .sendTargeted
                && c3.phase == .promoting && ca3 == .send && c3.committed == ["r1:12121", "r2:12121"])]
  let (p1, pa1) := step ccfg c3 (okObs 1700)
  let p1s := recordSent p1 9
  r := r ++ [("continuation: promoting after the targeted V2 sends V2 to every pod once (fullSent), then waits as before",
              pa1 == .send && p1s.fullSent && p1s.v2 == some 9 && (step ccfg p1s (okObs 1800)).2 == .none)]
  -- the deadline in committingReplicas (handoverMs 10000 from demotedMs 1100)
  let late := 1100 + 10000
  let (x1, _) := step ccfg sent { okObs late with committedKeys := ["r1:12121"], successorAlive := true }
  let (x2, _) := step ccfg sent { okObs late with zeroCommitProven := true }
  let (x3, _) := step ccfg sent { okObs late with successorAlive := true }
  r := r ++ [("continuation: at the deadline one commit -> promoting (never back), proven none -> rollingBack, unknown -> promoting the prepared successor (no rollback) — the successor answering with its binding",
              x1.phase == .promoting && x2.phase == .rollingBack && x3.phase == .promoting)]
  let rb := recordSent x2 11
  let rbApplied : Obs := { okObs (late + 100) with entryVersions := [("m:12121", some 11), ("s:12121", some 11)] }
  r := r ++ [("continuation: rollingBack sends V1' (vBack) and ends aborted once every pod has it; its map makes the old master master again",
              (step ccfg x2 (okObs late)).2 == .send && rb.vBack == some 11
                && (step ccfg rb rbApplied).1.phase == .aborted
                && roleOf (apply pair x2) "m:12121" == some (.Master, .Active))]
  r := r ++ [("continuation: preparing past the deadline or with the successor gone rolls back (nothing active yet)",
              (step ccfg dOn (okObs late)).1.phase == .rollingBack
                && (step ccfg dOn { okObs 1300 with successorEligible := false }).1.phase == .rollingBack)]
  r := r ++ [("continuation: the old master stays master/down while preparing / committingReplicas (no refill promotes the successor)",
              roleOf (apply pair dOn) "m:12121" == some (.Master, .Down) && blockedKeys { entries := [dOn, prep] } == ["s:12121", "s:12121"])]
  let rt := Ledger.fromJson? ({ entries := [{ c2 with leaderEpoch := 4 }] } : Ledger).toJson
  r := r ++ [("continuation: the entry's continuation fields survive the status JSON",
              rt.map (fun l => l.entries.map fun x => (x.hid, x.contSeq, x.toEpoch, x.contMasterId, x.prepared, x.committed, x.leaderEpoch, x.phase))
                == some [(c2.hid, some 500, "9:e", "M", c2.prepared, ["r1:12121"], 4, Phase.committingReplicas)])]
  -- the drive's pure helpers (flare-hc-op-phases: CAS before send, bindings)
  let ent : Entry := { prep with hid := "p0-a1-1100", toEpoch := "9:e", contMasterId := "M", v2 := some 9,
                                 prepared := [("r1:12121", "u2|b2|c2"), ("r2:12121", "u3|b3|c3")] }
  let rd := fun (b : String) (pend : String) (ep : String) (v : Nat) =>
    ({ binding := some b, pending := some pend, epoch := some ep, masterId := some "M", version := some v } : HandoverDrive.Reading)
  r := r ++ [("drive: the CAS needs heldUntil − now ≥ 4 s + 1 s and is cut at min(4 s, left − 1 s)",
              HandoverDrive.casBound 4 == none && HandoverDrive.casBound 5 == some 4 && HandoverDrive.casBound 60 == some 4
                && HandoverDrive.casBound (-3) == none)]
  r := r ++ [("drive: after the answer only the same holder, epoch and time left allow the send",
              HandoverDrive.leaseKept "a" "a" false 3 3 2 && !HandoverDrive.leaseKept "a" "b" false 3 3 2
                && !HandoverDrive.leaseKept "a" "a" true 3 3 2 && !HandoverDrive.leaseKept "a" "a" false 3 4 2
                && !HandoverDrive.leaseKept "a" "a" false 3 3 0)]
  r := r ++ [("drive: nothing is guarded with the continuation off; on, the continuation phases and entries with a hid are",
              !HandoverDrive.guarded false ent && !HandoverDrive.guarded false { ent with phase := .rollingBack }
                && HandoverDrive.guarded true { ent with phase := .committingReplicas } && HandoverDrive.guarded true { fresh with phase := .rollingBack }
                && HandoverDrive.guarded true { fresh with phase := .promoting, hid := "h" }
                && !HandoverDrive.guarded true { fresh with phase := .promoting } && !HandoverDrive.guarded true { fresh with phase := .draining }
                && HandoverDrive.guarded true { fresh with phase := .promoting, contSeq := some 5 })]
  let st : Ledger := { entries := [{ ent with phase := .committingReplicas, leaderEpoch := 4 }] }
  let ok? := fun (x : Entry) (ep : Nat) => match HandoverDrive.casAllowed st x ep with | .ok _ => true | .error _ => false
  r := r ++ [("drive: an older leader's write and a phase written back are refused; the same or a newer epoch, the next phase and another attempt are allowed",
              !ok? { ent with phase := .committingReplicas } 3 && ok? { ent with phase := .committingReplicas } 4
                && ok? { ent with phase := .promoting } 5 && !ok? { ent with phase := .preparing } 5
                && !ok? { ent with phase := .rollingBack, hid := "x" } 3 && ok? { ent with phase := .rollingBack } 4
                && (match HandoverDrive.casAllowed {} ent 1 with | .ok _ => true | .error _ => false))]
  r := r ++ [("drive: a lease reading stands in for the next CAS only if its read started < 1.5 s ago (boundary 1499/1500 ms)",
              HandoverDrive.leaseReusable 1000 1000 && HandoverDrive.leaseReusable 1000 2499
                && !HandoverDrive.leaseReusable 1000 2500 && !HandoverDrive.leaseReusable 1000 9000)]
  -- the drive's status writes: one record before each action, none in a tick that acts on nothing
  let acts : List Handover.Action := [.none, .send, .finish, .prepare, .sendTargeted]
  r := r ++ [("drive: a record before the map is made exactly when a map is committed (act = send), and before the promotion commit only for a promoting entry without V2; no tick makes both for an entry that already holds V2, and none for a finish/none tick",
              acts.all (fun a => HandoverDrive.recordBeforeSend a == (a == .send))
                && HandoverDrive.recordBeforeCommit .send { fresh with phase := .promoting }
                && !HandoverDrive.recordBeforeCommit .send { fresh with phase := .promoting, v2 := some 7 }
                && !HandoverDrive.recordBeforeCommit .send { fresh with phase := .demoting }
                && !HandoverDrive.recordBeforeCommit .none { fresh with phase := .promoting }
                && !HandoverDrive.recordBeforeCommit .finish { fresh with phase := .promoting })]
  -- the order inside one promoting tick without V2: the promoting record, the commit, then (act is none after
  -- a commit through the gates) no second record of the same tick; the tick's persist holds the version
  r := r ++ [("drive: a continuation tick that already sent V2 to the prepared replicas records promoting once (act = send), not twice",
              HandoverDrive.recordBeforeSend .send && !HandoverDrive.recordBeforeCommit .send { fresh with phase := .promoting, v2 := some 7, hid := "h" })]
  r := r ++ [("drive: the lease is read beside a tick's reads only where the entry's tick can write with the CAS phases, and only with the continuation on",
              HandoverDrive.leasePrefetch true { fresh with phase := .preparing }
                && HandoverDrive.leasePrefetch true { fresh with phase := .committingReplicas }
                && HandoverDrive.leasePrefetch true { fresh with phase := .promoting }
                && HandoverDrive.leasePrefetch true { fresh with phase := .rollingBack }
                && !HandoverDrive.leasePrefetch true { fresh with phase := .requested }
                && !HandoverDrive.leasePrefetch true { fresh with phase := .demoting }
                && !HandoverDrive.leasePrefetch true { fresh with phase := .done }
                && !HandoverDrive.leasePrefetch false { fresh with phase := .preparing })]
  -- a reading started early is no fresher than its start: 1.4 s old it is reusable and 2 s (rounded up) are counted; 1.5 s old it is read again
  r := r ++ [("drive: a lease read started beside the tick's reads and used 1.4 s later is reusable with its time left cut by the whole wait; at 1.5 s it is not reusable",
              HandoverDrive.leaseReusable 5000 6400 && HandoverDrive.leaseRemainingAt 15 3 5000 6400 == 9
                && !HandoverDrive.leaseReusable 5000 6500)]
  -- time left = dur − (age + 1) − ceil((now − started)/1000): the floor's +1 s and the read's own delay
  r := r ++ [("drive: the time left counts the age's floor (+1 s) and everything since the read was started (rounded up); delta 0 keeps the +1",
              HandoverDrive.leaseRemainingAt 15 3 1000 1000 == 11 && HandoverDrive.leaseRemainingAt 15 3 1000 1001 == 10
                && HandoverDrive.leaseRemainingAt 15 3 1000 2000 == 10 && HandoverDrive.leaseRemainingAt 15 3 1000 2001 == 9
                && HandoverDrive.leaseRemainingAt 15 14 1000 1000 == 0 && HandoverDrive.leaseRemainingAt 15 15 1000 1000 == -1)]
  r := r ++ [("drive: age just under/over the CAS margin: age 9 of 15 s (5 s left) is written, age 10 (4 s) is not; a slow getLease (3.2 s) takes 4 s off; real age 3.999 s read as 3 is counted as ≥ 4 s",
              (HandoverDrive.casBound (HandoverDrive.leaseRemainingAt 15 9 0 0)).isSome
                && (HandoverDrive.casBound (HandoverDrive.leaseRemainingAt 15 10 0 0)).isNone
                && HandoverDrive.leaseRemainingAt 15 3 0 3200 == 7 && HandoverDrive.leaseRemainingAt 15 3 0 0 == 11
                && HandoverDrive.casBound (HandoverDrive.leaseRemainingAt 15 9 0 1000) == none
                && HandoverDrive.casBound (HandoverDrive.leaseRemainingAt 15 8 0 1000) == some 4)]
  -- review of 0cf92ba (P1): a stale leader's delayed CAS of an older attempt
  -- must not overwrite a newer attempt; a new attempt starts only after the
  -- stored one is over
  let okIn := fun (l : Ledger) (x : Entry) (ep : Nat) => match HandoverDrive.casAllowed l x ep with | .ok _ => true | .error _ => false
  let newer : Ledger := { entries := [{ ent with phase := .preparing, attempt := 2, leaderEpoch := 5 }] }
  let newerJson := newer.toJson.compress
  r := r ++ [("drive: an older leader's entry of attempt 1 is refused over a stored attempt 2 of a newer leader (any phase); the stored ledger is unchanged",
              !okIn newer { ent with phase := .committingReplicas, attempt := 1 } 4
                && !okIn newer { ent with phase := .rollingBack, attempt := 1 } 4
                && !okIn newer { ent with phase := .promoting, attempt := 1, oldUid := "other" } 4
                && !okIn newer { ent with phase := .committingReplicas, attempt := 1 } 5
                && newer.toJson.compress == newerJson)]
  let running : Ledger := { entries := [{ ent with phase := .committingReplicas, attempt := 1, leaderEpoch := 4 }] }
  let abortedL : Ledger := { entries := [{ ent with phase := .aborted, attempt := 1, leaderEpoch := 4 }] }
  let doneL : Ledger := { entries := [{ ent with phase := .done, attempt := 1, leaderEpoch := 4 }] }
  r := r ++ [("drive: a new attempt starts only after the stored one is over — attempt + 1 of the same pod after an abort, or another old pod after done/aborted; never over a running one, a skipped or a lower attempt",
              okIn abortedL { ent with phase := .requested, attempt := 2 } 4
                && okIn abortedL { ent with phase := .requested, attempt := 1, oldUid := "new-pod" } 4
                && okIn doneL { ent with phase := .requested, attempt := 1, oldUid := "new-pod" } 4
                && !okIn doneL { ent with phase := .requested, attempt := 2 } 4
                && !okIn running { ent with phase := .requested, attempt := 2 } 4
                && !okIn running { ent with phase := .requested, oldUid := "new-pod" } 4
                && !okIn abortedL { ent with phase := .requested, attempt := 3 } 4
                && !okIn { entries := [{ ent with phase := .aborted, attempt := 2, leaderEpoch := 4 }] } { ent with phase := .requested, attempt := 1 } 4
                && !okIn abortedL { ent with phase := .requested, attempt := 2 } 3)]
  let good := [("r1:12121", rd "u2|b2|c2" "-" "9:e" 9), ("r2:12121", rd "u3|b3|c3" "-" "9:e" 8)]
  r := r ++ [("drive: committed needs the same binding, no pending, epoch = toEpoch, master_id and version ≥ V2",
              HandoverDrive.committedKeys ent good == ["r1:12121"]
                && HandoverDrive.committedKeys ent [("r1:12121", { rd "u2|b2|c2" "-" "9:e" 9 with binding := some "u9|b2|c2" })] == []
                && HandoverDrive.committedKeys ent [("r1:12121", { rd "u2|b2|c2" "-" "8:e" 9 with pending := some "-" })] == []
                && HandoverDrive.committedKeys ent [("r1:12121", rd "u2|b2|c2" "v1 replica h 0 s a 9:e 5 M 1 i" "9:e" 9)] == []
                && HandoverDrive.committedKeys ent [("r1:12121", { rd "u2|b2|c2" "-" "9:e" 9 with masterId := some "X" })] == []
                && HandoverDrive.committedKeys { ent with v2 := none } good == [])]
  let all2 := [("r1:12121", rd "u2|b2|c2" "-" "9:e" 9), ("r2:12121", rd "u3|b3|c3" "-" "9:e" 9)]
  let e1c := HandoverDrive.confirmCommitted ent good
  let e2c := HandoverDrive.confirmCommitted e1c all2
  r := r ++ [("drive: the poll right after the targeted send adds only replicas the committed predicate confirms (no pending, epoch, master_id, version ≥ V2, binding), keeps earlier ones, and goes on to promoting only when every prepared replica is committed",
              e1c.committed == ["r1:12121"] && !HandoverDrive.allCommitted e1c
                && e2c.committed == ["r1:12121", "r2:12121"] && HandoverDrive.allCommitted e2c
                && (HandoverDrive.confirmCommitted ent [("r1:12121", { rd "u2|b2|c2" "-" "9:e" 9 with binding := some "u9|b2|c2" })]).committed == []
                && (HandoverDrive.confirmCommitted ent [("r1:12121", { rd "u2|b2|c2" "-" "9:e" 9 with pending := some "v1 replica h 0 s a 9:e 5 M 1 i" })]).committed == []
                && !HandoverDrive.allCommitted { ent with prepared := [] })]
  let pend := "v1 replica p0-a1-1100 0 s:12121 8:e 9:e 500 M 99999 inc"
  let p1 := ("r1:12121", rd "u2|b2|c2" pend "8:e" 8)
  let pending := [p1, ("r2:12121", rd "u3|b3|c3" pend "8:e" 8)]
  r := r ++ [("drive: zero commit is proven only when EVERY prepared replica was read fresh, bound the same and still pending with its from epoch",
              HandoverDrive.zeroProven ent pending
                && !HandoverDrive.zeroProven ent [p1]
                && !HandoverDrive.zeroProven ent [p1, ("r2:12121", { rd "u3|b3|c3" pend "8:e" 8 with binding := none })]
                && !HandoverDrive.zeroProven ent [p1, ("r2:12121", rd "u3|b3|c3" "-" "9:e" 9)]
                && !HandoverDrive.zeroProven ent [p1, ("r2:12121", rd "u3|b3|c3" pend "9:e" 8)]
                && !HandoverDrive.zeroProven ent [p1, ("r2:12121", rd "u3|b3|c3" "v1 replica OTHER 0 s a 8:e 5 M 1 i" "8:e" 8)]
                && HandoverDrive.pendingFrom pend "p0-a1-1100" == some "8:e" && (HandoverDrive.pendingFrom "-" "p0-a1-1100").isNone)]
  let (dEnt, dropped) := HandoverDrive.dropChanged ent [("r1:12121", some "u2|b2|c2"), ("r2:12121", some "u3x|b3|c3")]
  let (dSame, droppedSame) := HandoverDrive.dropChanged ent [("r1:12121", some "u2|b2|c2"), ("r2:12121", some "u3|b3|cNEW")]
  let (dAll, _) := HandoverDrive.dropChanged ent [("r1:12121", none), ("r2:12121", some "zz")]
  let (dAllV1, _) := HandoverDrive.dropChanged { ent with v2 := none } [("r1:12121", none), ("r2:12121", none)]
  r := r ++ [("drive: a prepared replica whose pod, process or copy changed (or unreadable) is dropped; same process = discard it; none left = promote as before",
              dEnt.prepared == [("r1:12121", "u2|b2|c2")] && dropped == [("r2:12121", false)]
                && dSame.prepared.length == 1 && droppedSame == [("r2:12121", true)]
                && dAll.phase == .promoting && dAll.prepared.isEmpty && dAll.hid == "p0-a1-1100" && !dAll.fullSent
                && dAllV1.phase == .committingReplicas && dAllV1.prepared.isEmpty && dAllV1.hid == "p0-a1-1100"
                && (HandoverDrive.dropChanged ent [("r1:12121", some "u2|b2|c2"), ("r2:12121", some "u3|b3|c3")]).2.isEmpty)]
  r := r ++ [("drive: flared command lines, the promote_prepare reply, safe arguments and the pending's wall deadline",
              HandoverDrive.promotePrepareCmd "h" 0 "s:12121" 77 == "history promote_prepare h 0 s:12121 77"
                && HandoverDrive.prepareCmd "h" 0 "s:12121" "8:e" "9:e" 5 "M" 77 "inc" == "history prepare h 0 s:12121 8:e 9:e 5 M 77 inc"
                && HandoverDrive.discardCmd "h" == "history discard h" && HandoverDrive.releaseCmd "h" == "wal_pin release h"
                && HandoverDrive.parsePromote "STAT history_result prepared\r\nSTAT history_from_epoch 8:e\r\nSTAT history_to_epoch 9:e\r\nSTAT history_seq 500\r\nSTAT history_master_id M\r\nEND\r\n" == some ("9:e", 500, "M")
                && (HandoverDrive.parsePromote "STAT history_result already\r\nSTAT history_to_epoch 9:e\r\nSTAT history_seq 500\r\nSTAT history_master_id M\r\nEND").isSome
                && (HandoverDrive.parsePromote "STAT history_result refused:busy\r\nEND").isNone
                && (HandoverDrive.parsePromote "STAT history_result prepared\r\nSTAT history_to_epoch 9:e\r\nEND").isNone
                && HandoverDrive.safeArg "p0-a1-1100" && HandoverDrive.safeArg "pod-0.svc.ns:12121" && !HandoverDrive.safeArg "a b" && !HandoverDrive.safeArg "x'y" && !HandoverDrive.safeArg ""
                && HandoverDrive.wallDeadline 1000000 5000 12000 == 1007000 && HandoverDrive.wallDeadline 1000000 13000 12000 == 1000000)]
  -- F1 (design-wal-standby-chain §6): the old master's fence evidence
  let fr : HandoverDrive.FenceReading := { lastLsn := 500, boot := 7, incarnation := "inc1", masterId := "M0" }
  r := r ++ [("F1 fence: two equal readings fence the old master; any change (L, boot, incarnation, master_id) or a missing reading does not",
              HandoverDrive.fenceStable (some fr) (some fr) == some fr
                && (HandoverDrive.fenceStable (some fr) (some { fr with lastLsn := 501 })).isNone
                && (HandoverDrive.fenceStable (some fr) (some { fr with boot := 8 })).isNone
                && (HandoverDrive.fenceStable (some fr) (some { fr with incarnation := "inc2" })).isNone
                && (HandoverDrive.fenceStable (some fr) (some { fr with masterId := "M1" })).isNone
                && (HandoverDrive.fenceStable (some fr) none).isNone && (HandoverDrive.fenceStable none (some fr)).isNone)]
  r := r ++ [("F1 promote_prepare: the 9-word form carries L, the old master_id and incarnation and the lease generation; unsafe, zero or missing evidence falls back to the 5-word form (no record for an external follower)",
              HandoverDrive.promotePrepareCmdFenced "h" 0 "s:12121" 77 (some fr) 3 == some "history promote_prepare h 0 s:12121 77 500 M0 inc1 3"
                && (HandoverDrive.promotePrepareCmdFenced "h" 0 "s:12121" 77 (some fr) 0).isNone
                && (HandoverDrive.promotePrepareCmdFenced "h" 0 "s:12121" 77 (some { fr with lastLsn := 0 }) 3).isNone
                && (HandoverDrive.promotePrepareCmdFenced "h" 0 "s:12121" 77 (some { fr with incarnation := "a b" }) 3).isNone
                && (HandoverDrive.promotePrepareCmdFenced "h" 0 "s:12121" 77 none 3).isNone)]
  -- addendum 11: arm before V2, and the publish gate while committingReplicas
  let held := { ent with phase := .committingReplicas }
  let prom := { ent with phase := .promoting }
  let ks := ["r1:12121", "s:12121", "other:12121"]
  let (dArm, _) := (HandoverDrive.dropPrepared held ["r2:12121"], 0)
  let dArmAll := HandoverDrive.dropPrepared { held with committed := ["r1:12121"] } ["r1:12121", "r2:12121"]
  r := r ++ [("drive: history arm command line and result; a replica whose arm failed is dropped (none left = promoting with the hid kept, fullSent false)",
              HandoverDrive.armCmd "p0-a1-1100" 9 == "history arm p0-a1-1100 9"
                && HandoverDrive.armOk (some "armed") && HandoverDrive.armOk (some "already")
                && !HandoverDrive.armOk (some "refused:armed_for_another_version") && !HandoverDrive.armOk (some "failed:write") && !HandoverDrive.armOk none
                && dArm.prepared == [("r1:12121", "u2|b2|c2")] && dArm.phase == .committingReplicas
                && dArmAll.phase == .promoting && dArmAll.prepared.isEmpty && dArmAll.committed.isEmpty
                && dArmAll.hid == "p0-a1-1100" && dArmAll.v2 == some 9 && !dArmAll.fullSent)]
  -- the armed promoting send that was skipped (live map moved) is reopened
  let armedSent := { prom with v2 := some 38, hid := "p0-a1-1100", fullSent := true, successorArmed := true }
  let reopened := Handover.reopenUnsentFullSend armedSent 39 [37, 40]
  r := r ++ [("arm skip: a promoting full send armed for v39 that was never broadcast (the live map moved to v40) is reopened — fullSent false, the arm forgotten, the next step sends again; a broadcast version stays sent; other phases and entries without a handover id are untouched",
              reopened.fullSent == false && reopened.successorArmed == false
                && reopened.v2 == some 38 && reopened.hid == "p0-a1-1100"
                && Handover.reopenUnsentFullSend armedSent 39 [39, 40] == armedSent
                && Handover.reopenUnsentFullSend armedSent 39 [] == reopened
                && Handover.reopenUnsentFullSend { armedSent with hid := "" } 39 [] == { armedSent with hid := "" }
                && Handover.reopenUnsentFullSend { armedSent with phase := .done } 39 [] == { armedSent with phase := .done }
                && (Handover.recordSent { reopened with fullSent := false } 41).fullSent == true)]
  -- a broadcast that STARTED is not a delivery: the successor's own reading decides
  let hidA := "p0-a1-1100"
  let pendA := fun (armed : Nat) => s!"v1 successor {hidA} 0 succ:12121 6:aa 6:bb 77 mid 99999 inc {armed} 5 lm li 3 1"
  let rdOf := fun (pend : Option String) (v : Option Nat) =>
    ({ pending := pend, version := v } : HandoverDrive.Reading)
  r := r ++ [("armed delivery: the pending record's armed version is read from the 12th item; another handover's record or no record reads none",
              HandoverDrive.pendingArmedVersion (pendA 39) hidA == some 39
                && HandoverDrive.pendingArmedVersion (pendA 0) hidA == some 0
                && HandoverDrive.pendingArmedVersion (pendA 39) "p9-other" == none
                && HandoverDrive.pendingArmedVersion "-" hidA == none)]
  r := r ++ [("armed delivery: still pending below or above the armed version, or pending armed for another version = undelivered; pending armed for it with the map exactly at it = applied; no record = committed (never unsent); unreadable or another handover's = unknown",
              HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 39)) (some 37)) == .undelivered
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 38)) (some 41)) == .undelivered
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 0)) (some 41)) == .undelivered
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 39)) (some 39)) == .applied
                -- review of 245b2dd1 (P1): a newer map over a record still armed for 39 never commits it
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 39)) (some 40)) == .undelivered
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 39)) (some 42)) == .undelivered
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some "-") (some 37)) == .committed
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some "-") none) == .committed
                && HandoverDrive.armedDelivery hidA 39 (rdOf none (some 41)) == .unknown
                && HandoverDrive.armedDelivery hidA 39 (rdOf (some (pendA 39)) none) == .unknown
                && HandoverDrive.armedDelivery "p9-other" 39 (rdOf (some (pendA 39)) (some 37)) == .unknown)]
  r := r ++ [("armed send delivered: never started = not delivered; every pod confirmed = delivered without a reading; started but unconfirmed is delivered unless the successor says undelivered (a committed, applied or unreadable successor is not reopened)",
              !HandoverDrive.armedSendDelivered hidA 39 [37] [37] none
                && !HandoverDrive.armedSendDelivered hidA 39 [37] [37] (some (rdOf (some "-") (some 41)))
                && HandoverDrive.armedSendDelivered hidA 39 [39, 40] [39] none
                && HandoverDrive.armedSendDelivered hidA 39 [39, 40] [39] (some (rdOf (some (pendA 39)) (some 37)))
                && !HandoverDrive.armedSendDelivered hidA 39 [39, 40] [40] (some (rdOf (some (pendA 39)) (some 37)))
                && !HandoverDrive.armedSendDelivered hidA 39 [39] [] (some (rdOf (some (pendA 0)) (some 41)))
                && HandoverDrive.armedSendDelivered hidA 39 [39] [] (some (rdOf (some "-") (some 41)))
                && HandoverDrive.armedSendDelivered hidA 39 [39] [] (some (rdOf (some (pendA 39)) (some 39)))
                && HandoverDrive.armedSendDelivered hidA 39 [39] [] none
                && HandoverDrive.armedSendDelivered hidA 39 [39] [] (some (rdOf none none)))]
  r := r ++ [("arm skip, broadcast started but not delivered: the successor still pending below the armed version reopens the send; one that already committed (no pending record) keeps it sent, never re-armed or turned into an ordinary promotion",
              (let undelivered := HandoverDrive.armedSendDelivered hidA 39 [39, 40] [40] (some (rdOf (some (pendA 39)) (some 37)))
               let committedAlready := HandoverDrive.armedSendDelivered hidA 39 [39, 40] [40] (some (rdOf (some "-") (some 41)))
               Handover.reopenUnsentFullSend armedSent 39 (if undelivered then [39] else []) == reopened
                 && Handover.reopenUnsentFullSend armedSent 39 (if committedAlready then [39] else []) == armedSent))]
  r := r ++ [("targeted send carried V2: a send started since the count was taken whose newest result is V2 itself; none started, or one of another version (the live map moved before it started), is not V2",
              HandoverDrive.targetedCarried 38 3 4 (some (38, true))
                && HandoverDrive.targetedCarried 38 3 4 (some (38, false))
                && !HandoverDrive.targetedCarried 38 3 4 (some (40, true))
                && !HandoverDrive.targetedCarried 38 4 4 (some (38, true))
                && !HandoverDrive.targetedCarried 38 3 4 none)]
  -- the same-round retry of a reopened armed send
  r := r ++ [("arm retry: a reopened promoting full send (V2 recorded, not sent, not armed) is retried in the same round at most armRetryMax times, the first try even past the pass's bound; the retry commits exactly the version armed (live + 1) and only while the live map has not moved since the arm",
              Handover.armRetryInBound 0 9000 5000 && Handover.armRetryInBound 1 4000 5000
                && !Handover.armRetryInBound 1 5000 5000 && !Handover.armRetryInBound Handover.armRetryMax 0 5000
                && Handover.armRetryDue reopened 0 && Handover.armRetryDue reopened (Handover.armRetryMax - 1)
                && !Handover.armRetryDue reopened Handover.armRetryMax
                && !Handover.armRetryDue armedSent 0
                && !Handover.armRetryDue { reopened with hid := "" } 0
                && !Handover.armRetryDue { reopened with v2 := none } 0
                && !Handover.armRetryDue { reopened with phase := .done } 0
                && Handover.armRetryCommit 40 40 == some 41
                && Handover.armRetryCommit 40 41 == none
                && Handover.armRetryMax == 3)]
  -- the targeted V2 send to the prepared replicas skipped: retried in the round, and not a rollback
  let tgt := { sent with committed := [] }
  let tlate := tgt.demotedMs + 10000
  r := r ++ [("targeted retry: a committingReplicas entry with V2 recorded and an uncommitted prepared replica is retried at most armRetryMax times; not once all are committed, without V2 or a hid, or in another phase",
              Handover.targetedRetryDue tgt 0 && Handover.targetedRetryDue tgt (Handover.armRetryMax - 1)
                && !Handover.targetedRetryDue tgt Handover.armRetryMax
                && !Handover.targetedRetryDue { tgt with committed := ["r1:12121", "r2:12121"] } 0
                && !Handover.targetedRetryDue { tgt with v2 := none } 0
                && !Handover.targetedRetryDue { tgt with hid := "" } 0
                && !Handover.targetedRetryDue { tgt with phase := .promoting } 0)]
  r := r ++ [("targeted skip: past the deadline with no replica committed and the V2 send never published (v2Unsent) the entry is NOT rolled back until unsentGraceMs later (it sends again); a V2 that went out and was not committed rolls back as before",
              (step ccfg tgt { okObs tlate with zeroCommitProven := true }).1.phase == .rollingBack
                && (let (x, a) := step ccfg tgt { okObs tlate with zeroCommitProven := true, v2Unsent := true }
                    x.phase == .committingReplicas && a == .sendTargeted && x.v2 == some 9)
                && (step ccfg tgt { okObs (tlate + Handover.unsentGraceMs - 1) with zeroCommitProven := true, v2Unsent := true }).1.phase == .committingReplicas
                && (step ccfg tgt { okObs (tlate + Handover.unsentGraceMs) with zeroCommitProven := true, v2Unsent := true }).1.phase == .rollingBack)]
  r := r ++ [("drive: publish gate — while an entry is committingReplicas a fleet-wide publish is skipped and a targeted one keeps only its prepared replicas (never the successor or other pods); an unread ledger fails closed; otherwise as before",
              HandoverDrive.publishGate true [held] none == .skip
                && HandoverDrive.publishGate true [held] (some ks) == .only ["r1:12121"]
                && HandoverDrive.publishGate true [held] (some ["s:12121"]) == .only []
                && HandoverDrive.publishGate true [prep, { held with partition := 3 }] none == .skip
                && HandoverDrive.publishGate true [prom] none == .all
                && HandoverDrive.publishGate true [] none == .all
                && HandoverDrive.publishGate true [prom] (some ks) == .only ks
                && HandoverDrive.publishGate false [] none == .skip
                && HandoverDrive.publishGate false [] (some ks) == .skip
                && HandoverDrive.holdsV2 held && !HandoverDrive.holdsV2 prom && !HandoverDrive.holdsV2 { held with phase := .done })]
  -- A3b (815fb2b2): the stopped successor's V2 map is never published, whatever follows the
  -- committingReplicas phase: the pending intent + kubelet-confirmed stop + replacement + HALT
  -- (the promotion gates refused) + a retained / unconfirmed-retry send
  let stoppedHeld := { held with committed := ["r1:12121"], successorStopped := "uidS", successorBinding := "uidS|b|c" }
  let replaced? := Handover.replaceSuccessor stoppedHeld 5000
  let replaced := replaced?.getD held
  let halted := Handover.halt replaced "the promotion gates refused r1:12121"
  r := r ++ [("A3b: a replacement whose V3 is not committed (promoting, fencedOut set, no V2) holds the live map: no fleet-wide publish (the HALT, the retry of an unconfirmed send and the retained send all ask the gate) and no targeted one",
              replaced?.isSome && replaced.fencedOut == "s:12121" && replaced.v2.isNone
                && HandoverDrive.holdsV2 replaced && HandoverDrive.holdsV2 halted
                && HandoverDrive.publishGate true [replaced] none == .skip
                && HandoverDrive.publishGate true [halted] none == .skip
                && HandoverDrive.publishGate true [halted] (some ks) == .only []
                && HandoverDrive.publishGate true [halted] none (HandoverDrive.v2Unrecorded [halted] []) == .skip)]
  r := r ++ [("A3b: the HALT does not release the hold; V3's commit does (recordSent names V3), and an entry that is not a replacement is not held as promoting",
              HandoverDrive.publishGate true [halted] none == .skip
                && !HandoverDrive.holdsV2 (Handover.recordSent halted 12)
                && HandoverDrive.publishGate true [Handover.recordSent halted 12] none == .all
                && !HandoverDrive.holdsV2 { halted with fencedOut := "" }
                && !HandoverDrive.holdsV2 { halted with phase := .done })]
  -- A3b (review of f0f0993e): the supersede of a pending history intent is limited to the
  -- partition and the commit it is for; another partition's / successor's / intent's is not touched
  let rep := replaced
  let tickOwn : List (String × Nat × String) := [(rep.successor, rep.partition, rep.fencedOut)]
  let supOk := HandoverDrive.intentSuperseded [] tickOwn rep.partition rep.successor rep.partition rep.fencedOut
  r := r ++ [("A3b: the tick's own replacement commit (not yet in the ledger) supersedes the pending intent of exactly its stopped successor, in its own partition",
              supOk
                && HandoverDrive.intentSuperseded [rep] [] rep.partition rep.successor rep.partition rep.fencedOut)]
  r := r ++ [("A3b: no other partition's intent, no other intent's target, no other successor's promotion, no ordinary promotion (no commit, no ledger entry) is superseded",
              !HandoverDrive.intentSuperseded [] tickOwn rep.partition rep.successor (rep.partition + 1) rep.fencedOut
                && !HandoverDrive.intentSuperseded [] tickOwn (rep.partition + 1) rep.successor (rep.partition + 1) rep.fencedOut
                && !HandoverDrive.intentSuperseded [] tickOwn rep.partition rep.successor rep.partition "other:12121"
                && !HandoverDrive.intentSuperseded [] tickOwn rep.partition "r9:12121" rep.partition rep.fencedOut
                && !HandoverDrive.intentSuperseded [] [] rep.partition rep.successor rep.partition rep.fencedOut
                && !HandoverDrive.intentSuperseded [] [(rep.successor, rep.partition, "")] rep.partition rep.successor rep.partition ""
                && !HandoverDrive.intentSuperseded [{ rep with partition := rep.partition + 1 }] [] rep.partition rep.successor rep.partition rep.fencedOut
                && !HandoverDrive.intentSuperseded [{ rep with phase := .committingReplicas }] [] rep.partition rep.successor rep.partition rep.fencedOut
                && !HandoverDrive.intentSuperseded [{ rep with fencedOut := "" }] [] rep.partition rep.successor rep.partition ""
                && !HandoverDrive.intentSuperseded [{ rep with successor := "r9:12121" }] [] rep.partition rep.successor rep.partition rep.fencedOut)]
  -- a leader change reads the ledger again: the hold, the V3 gate and the supersede stand across it,
  -- and a retained re-send of the live map (the stopped successor still named master) is skipped
  let reloaded : Handover.Ledger := match Handover.Ledger.fromJson? (Handover.Ledger.toJson { entries := [halted] }) with
    | some l => l | none => {}
  r := r ++ [("A3b: after a leader change (the ledger read again) the HALTED replacement still holds the live map: the retained send and every re-send skip, a targeted send reaches no pod, V3's commit releases it",
              reloaded.entries.length == 1 && reloaded.entries.all (fun e => HandoverDrive.holdsV2 e && e.fencedOut == "s:12121" && e.v2.isNone)
                && HandoverDrive.publishGate true reloaded.entries none == .skip
                && HandoverDrive.publishGate true reloaded.entries (some ks) == .only []
                && HandoverDrive.intentSuperseded reloaded.entries [] rep.partition rep.successor rep.partition "s:12121"
                && HandoverDrive.publishGate true (reloaded.entries.map fun e => Handover.recordSent e 12) none == .all)]
  -- the successor hold (option B): an armed successor is left out of every map but its armed one
  let hs := armedSent.successor
  let hNow := armedSent.demotedMs + 1000
  let hExp := HandoverDrive.holdExpiresAt ccfg armedSent
  let hAll := [hs, "r1:12121", "other:12121"]
  let rdUn := rdOf (some (pendA 38)) (some 37)       -- armed for v38, its map still below: the armed map has not reached it
  let rdApplied := rdOf (some (pendA 38)) (some 38)  -- armed for v38 and the map exactly there: applied
  let rdCommitted := rdOf (some "-") (some 38)       -- pending gone: it committed (or expired): not read as applied
  let tgt := fun (ents : List Entry) (own : List (String × Nat)) (rd : Option HandoverDrive.Reading) (now v : Nat) =>
    HandoverDrive.sendTargets ccfg now ents own (match rd with | some x => [(hs, x)] | none => []) v hAll
  r := r ++ [("successor hold: a promoting continuation whose successor is armed (or whose promoting send is not recorded yet) holds it; no hid, no V2, another phase, an armed entry past the pending deadline do not",
              HandoverDrive.holdSuccessor ccfg hNow armedSent
                && HandoverDrive.holdSuccessor ccfg hNow { armedSent with fullSent := false, successorArmed := false }
                && HandoverDrive.holdSuccessor ccfg hNow { armedSent with fullSent := false }
                && !HandoverDrive.holdSuccessor ccfg hNow { armedSent with fullSent := true, successorArmed := false }
                && !HandoverDrive.holdSuccessor ccfg hNow { armedSent with hid := "" }
                && !HandoverDrive.holdSuccessor ccfg hNow { armedSent with v2 := none }
                && !HandoverDrive.holdSuccessor ccfg hNow { armedSent with phase := .committingReplicas }
                && HandoverDrive.holdSuccessor ccfg (hExp - 1) armedSent
                && !HandoverDrive.holdSuccessor ccfg hExp armedSent)]
  r := r ++ [("successor hold: a held successor is left out of a version that is not its armed one (the newer live map, 41, of the failing run), whether it reads undelivered or not at all; everyone else is sent it",
              tgt [armedSent] [] (some rdUn) hNow 41 == ["r1:12121", "other:12121"]
                && tgt [armedSent] [] (some (rdOf (some (pendA 38)) (some 41))) hNow 41 == ["r1:12121", "other:12121"]
                && tgt [armedSent] [] none hNow 41 == ["r1:12121", "other:12121"]
                && tgt [armedSent] [] (some (rdOf none none)) hNow 41 == ["r1:12121", "other:12121"]
                && tgt [armedSent] [] (some (rdOf (some (pendA 0)) (some 37))) hNow 38 == ["r1:12121", "other:12121"]
                && HandoverDrive.heldSuccessors ccfg hNow [armedSent] [] [(hs, rdUn)] 41 == [hs])]
  r := r ++ [("successor hold: the armed send still reaches it — the handover's own send of that version (no reading needed), and any send of the version its own pending record is armed for",
              tgt [armedSent] [(hs, 38)] none hNow 38 == hAll
                && tgt [armedSent] [(hs, 38)] none hNow 41 == ["r1:12121", "other:12121"]
                && tgt [armedSent] [(hs, 38)] (some rdUn) hNow 38 == hAll
                && tgt [armedSent] [] (some rdUn) hNow 38 == hAll
                && tgt [armedSent] [] (some rdUn) hNow 39 == ["r1:12121", "other:12121"]
                && HandoverDrive.holdVerdict ccfg hNow armedSent true 38 none == .ownSend
                && HandoverDrive.holdVerdict ccfg hNow armedSent false 38 (some rdUn) == .armedVersion
)]
  r := r ++ [("successor hold: released when the successor's OWN reading says it applied the armed version or no longer holds a pending record (committed, or expired: 48543787294 test 6 read 'pending -' after the commit); not by an armed-for-another-version reading, an unreadable one, or another handover's record",
              tgt [armedSent] [] (some rdApplied) hNow 41 == hAll
                && HandoverDrive.holdVerdict ccfg hNow armedSent false 41 (some rdApplied) == .applied
                && tgt [armedSent] [] (some rdCommitted) hNow 41 == hAll
                && HandoverDrive.holdVerdict ccfg hNow armedSent false 41 (some rdCommitted) == .committed
                && HandoverDrive.holdVerdict ccfg hNow armedSent false 41 (some (rdOf none none)) == .held
                && HandoverDrive.holdVerdict ccfg hNow armedSent false 41 (some (rdOf (some (pendA 39)) (some 38))) == .held
                && HandoverDrive.holdVerdict ccfg hNow { armedSent with hid := "p9-other" } false 41 (some rdApplied) == .held
                && HandoverDrive.appliedArmed hidA rdApplied && !HandoverDrive.appliedArmed hidA rdUn
                && !HandoverDrive.appliedArmed hidA (rdOf (some (pendA 0)) (some 0)))]
  r := r ++ [("successor hold: released when the handover leaves promoting (done, aborted, rolled back) and when the pending record expires (the existing expiry rule of Handover.step applies)",
              tgt [{ armedSent with phase := .done }] [] (some rdUn) hNow 41 == hAll
                && tgt [{ armedSent with phase := .aborted }] [] none hNow 41 == hAll
                && tgt [{ armedSent with phase := .rollingBack }] [] none hNow 41 == hAll
                && tgt [armedSent] [] (some rdUn) hExp 41 == hAll
                && HandoverDrive.holdVerdict ccfg hExp armedSent false 41 (some rdUn) == .expired
                && HandoverDrive.holdVerdict ccfg hNow { armedSent with phase := .done } false 41 none == .notHeld
                && HandoverDrive.holdKeysPersisted ccfg hNow [armedSent, { armedSent with phase := .done, successor := "x:1" }] == [hs]
                && (HandoverDrive.holdKeysPersisted ccfg hNow [{ armedSent with phase := .done }]).isEmpty)]
  -- restart / leader change: the hold is derived from the persisted ledger alone
  let persisted := Ledger.fromJson? ({ entries := [armedSent] } : Ledger).toJson
  let unpersisted := Ledger.fromJson? ({ entries := [{ armedSent with fullSent := false, successorArmed := false }] } : Ledger).toJson
  let doneP := Ledger.fromJson? ({ entries := [{ armedSent with phase := .done }] } : Ledger).toJson
  r := r ++ [("successor hold: survives a restart or a leader change — read back from status.handovers (phase, hid, V2, fullSent, successorArmed, demotedMs) the same successor is held with no in-memory state, also when the crash fell between the arm and the status write (promoting send not recorded); a done ledger holds nothing",
              (persisted.map fun l => HandoverDrive.holdKeysPersisted ccfg hNow l.entries) == some [hs]
                && (persisted.map fun l => tgt l.entries [] (some rdUn) hNow 41) == some ["r1:12121", "other:12121"]
                && (unpersisted.map fun l => HandoverDrive.holdKeysPersisted ccfg hNow l.entries) == some [hs]
                && (doneP.map fun l => HandoverDrive.holdKeysPersisted ccfg hNow l.entries) == some []
                && persisted.map (·.entries) == some [armedSent])]
  r := r ++ [("successor hold: a hold on one partition does not touch another's pods; two entries hold two successors; the arm refused (promotion recorded sent, not armed) holds nothing",
              HandoverDrive.heldSuccessors ccfg hNow [armedSent, { armedSent with partition := 4, successor := "s2:12121" }] [] [] 41 == [hs, "s2:12121"]
                && HandoverDrive.heldSuccessors ccfg hNow [armedSent, { armedSent with partition := 4, successor := "s2:12121" }] [("s2:12121", 41)] [] 41 == [hs]
                && HandoverDrive.heldSuccessors ccfg hNow [{ armedSent with fullSent := true, successorArmed := false }] [] [] 41 == [])]
  r := r ++ recoveryResults
  r := r ++ chainResults
  r := r ++ prewarmResults
  r := r ++ prewarmRpcResults
  r := r ++ prewarmOutcomeResults
  r := r ++ rereadResults
  r := r ++ reRequestedResults
  r := r ++ preDrainResults
  r := r ++ statusWriteResults
  return r

/-- The tick-end write and the in-tick barrier poll (continuation window,
    49554220651). -/
def tickEndResults : List (String × Bool) := Id.run do
  let base : Entry := { (default : Entry) with phase := .demoting }
  let prepping : Entry := { base with phase := .preparing, drainProven := true, phaseMs := 5 }
  let led := fun (es : List Entry) => ({ entries := es } : Ledger)
  let need := HandoverDrive.tickEndWriteNeeded
  let mut r : List (String × Bool) := []
  r := r ++ [("tick-end write: a prepare that decided nothing (the entry only went demoting -> preparing) writes nothing; a dirty ledger, a changed or dropped or added entry still write",
              !need (led [base]) (led [prepping]) false
                && !need (led [prepping]) (led [{ prepping with phaseMs := 9 }]) false
                && need (led [base]) (led [prepping]) true
                && need (led [base]) (led [{ base with phase := .committingReplicas }]) false
                && need (led [base]) (led [{ prepping with phase := .promoting }]) false
                && need (led [base]) (led []) false
                && need (led [base]) (led [prepping, { base with partition := 1 }]) false
                && need (led [base]) (led [{ base with reason := "x" }]) false
                && !need (led [base]) (led [base]) false)]
  r := r ++ [("barrier poll budget: the least of the cap, the tail wait left and the deadline left (0 = the old path)",
              HistoryContinuation.barrierPollBudgetMs 3000 9000 == HistoryContinuation.barrierPollMaxMs
                && HistoryContinuation.barrierPollBudgetMs 300 9000 == 300
                && HistoryContinuation.barrierPollBudgetMs 3000 120 == 120
                && HistoryContinuation.barrierPollBudgetMs 0 9000 == 0
                && HistoryContinuation.barrierPollBudgetMs 3000 0 == 0
                && HistoryContinuation.barrierPollMaxMs < HandoverDrive.casMarginSec * 1000)]
  return r

/-- A fake clock the poll sleeps on, and a reading that lags `lag` more times. -/
def barrierPollResultsIO : IO (List (String × Bool)) := do
  let src : HistoryContinuation.SourceObs := { latestSeq := some 100, epoch := some "3:e", masterId := some "m" }
  let rep : HistoryContinuation.ReplicaObs :=
    { key := "r:12121", bindingAtStart := some "b", bindingNow := some "b", cursor := some 90, followState := some "following",
      epoch := some "3:e", masterId := some "m", inFlightFromOld := some 0,
      activeSlave := true, ready := true, r3Eligible := true }
  let behindOf := fun (x : HistoryContinuation.ReplicaObs) => HistoryContinuation.tailBehind src (some 100) (some 100) x
  let run := fun (cursors : List Nat) (budget : Nat) => do
    let clock ← IO.mkRef (0 : Nat)
    let reads ← IO.mkRef (0 : Nat)
    let (last, caught) ← HistoryContinuation.pollBarrier (clock.get) (fun ms => clock.modify (· + ms)) budget
      (do
        let n ← reads.modifyGet fun n => (n, n + 1)
        pure { rep with cursor := some ((cursors.getD n 99)) })
      (fun x => !behindOf x) rep
    pure (last, caught, ← reads.get, ← clock.get)
  -- lagging, then caught up inside the budget: the same tick goes on, with the reading that caught up
  let (l1, c1, n1, t1) ← run [93, 97, 100] 1000
  -- never caught up: the budget runs out (the old path), the last reading is returned as lagging
  let (l2, c2, n2, t2) ← run [93, 97, 99] 100
  -- a zero budget reads nothing
  let (_, c3, n3, _) ← run [100] 0
  let (ok2, no2) := HistoryContinuation.partition src (some 100) (some 100) [l2]
  let (ok1, _) := HistoryContinuation.partition src (some 100) (some 100) [l1]
  return [("barrier poll: lagging then caught up inside the budget -> the same tick goes on (accepted only at the old master's last sequence)",
            c1 && n1 == 3 && t1 == 75 && l1.cursor == some 100 && ok1 == ["r:12121"]),
          ("barrier poll: never caught up -> the budget ends the poll (old path), bounded by the budget; a lagging replica is never accepted",
            !c2 && n2 == 4 && t2 == 100 && l2.cursor == some 99 && ok2.isEmpty && no2.length == 1),
          ("barrier poll: no budget -> no reading, not caught up", !c3 && n3 == 0)]

end FlareOperator.UnitTestsHandover

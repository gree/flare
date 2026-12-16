/-
  UnitTestsLedgerAdvance.lean — replica-repair ledger: advance hold/complete, JSON: a part of the checks of UnitTests.lean,
  split out by area so that no single module compiles to a huge C file.
  Called from UnitTests.run, in the order it reports them.
-/
import Lean.Data.Json
import FlareOperator.Migration.Provision
import FlareOperator.Migration.Types
import FlareOperator.Server.TopologyBroadcast
import FlareOperator.Server.PublicationGate
import FlareOperator.StateMachine.TopologyObservation
import FlareOperator.Metrics.Prometheus
import FlareOperator.StateMachine.ReplicaRepair
import FlareOperator.StateMachine.SyncEvidence
import FlareOperator.StateMachine.StatsObservation
import FlareOperator.StateMachine.FollowEvidence
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.StateMachine.NodeMapRecovery
import FlareOperator.K8s.Bridge
import FlareOperator.E2E.TraceMatch
import FlareOperator.E2E.WithheldRetry
import FlareOperator.E2E.Helpers
import FlareOperator.Flare.Protocol
import FlareOperator.E2E.PromotionTimeline
import FlareOperator.E2E.AuthorityTimeline
import FlareOperator.StateMachine.SourceEligibility
import FlareOperator.StateMachine.RebuildConcurrency
import FlareOperator.StateMachine.RedundantCopy
import FlareOperator.StateMachine.HistoryContinuation
import FlareOperator.StateMachine.AuthoritativeHistory
import FlareOperator.StateMachine.CopyDiscardApproval
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperatorTests.UnitTestsCommon
import FlareOperatorTests.UnitTestsLedger
import FlareOperatorTests.UnitTestsLedgerAdopt

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

def checkAdvanceHold (ctx : Ctx) : IO Unit := do
  let old := obs (some 10) (some 100) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Proxy, .Active))
  check ctx "a node still reporting the OLD version stays held"
    (stepsOf lDem old == [] && heldKeys (advance lDem [(slaveKey, old)]).1 == [slaveKey])
  check ctx "a node reporting the demotion version is released, recording boot id, current id and drops at reseat"
    (stepsOf lDem relObs == [.released] && heldKeys lRel == []
      && firstPhase lRel == some .reseated
      && (lRel.entries.head?.bind (·.bootIdAtReseat)) == some 100
      && (lRel.entries.head?.bind (·.currentIdAtReseat)) == some 1
      && (lRel.entries.head?.map (·.dropsAtReseat)) == some 3)
  let unread := obs none none none none none none none (some (.Proxy, .Active))
  check ctx "unreadable stats change nothing (fail closed: stay held)"
    (stepsOf lDem unread == [] && heldKeys (advance lDem [(slaveKey, unread)]).1 == [slaveKey])

/-- Same process (boot 100), reconstruction #2 succeeded from the master. -/
def doneObs : Observation := obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some masterKey) (some masterKey) (some (.Slave, .Active))

def checkAdvanceCompleteA (ctx : Ctx) : IO Unit := do
  check ctx "Slave/Prepare is in progress, not complete"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "running") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Prepare))) == [])
  check ctx "Slave/Active with NO reconstruction newer than the reseat one (same boot, same id) is NOT completion (re-announced Active)"
    (stepsOf lRel (obs (some 12) (some 100) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [])
  check ctx "a newer reconstruction still RUNNING is not completion"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "running") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [])
  check ctx "a newer reconstruction that FAILED is not completion (last success is still #1)"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "failed") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [])
  check ctx "a newer success from a DIFFERENT source than the current master is not completion"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some "old-master:12121") (some masterKey) (some (.Slave, .Active))) == [])
  check ctx "a newer reconstruction that SUCCEEDED from the current master completes and removes the entry"
    (stepsOf lRel doneObs == [.completed] && (advance lRel [(slaveKey, doneObs)]).1.entries.isEmpty)
  -- Review item 3 (second round): failed then succeeded — #2 failed, #3 succeeded.
  check ctx "failure then success: #3 succeeded after #2 failed → completion (cumulative counters would never match)"
    (stepsOf lRel (obs (some 12) (some 100) (some 3) (some "succeeded") (some 3) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [.completed])
  -- Review item 4: restart whose counters equal the reseat baseline exactly.
  check ctx "restart with IDENTICAL counters (new boot 200, #1 succeeded == baseline #1) completes: the boot id tells the processes apart"
    (stepsOf lRel (obs (some 12) (some 200) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [.completed])
  check ctx "restart whose boot reconstruction is still running is not completion"
    (stepsOf lRel (obs (some 12) (some 200) (some 1) (some "running") (some 0) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [])
  -- Late drops after the reseat are requeued as exactly the increment.
  let lLate := request lRel masterKey slaveKey 2     -- 3 → 5 while reseated
  let (lReq, stLate) := advance lLate [(slaveKey, doneObs)]
  check ctx "late drops after the reseat: completion requeues exactly the increment as a fresh request"
    (stLate.map (·.2) == [.completedRequeued] && firstPhase lReq == some .requested
      && firstDrops lReq == some 2 && (lReq.entries.head?.bind (·.currentIdAtReseat)) == none
      && firstNodeKey lReq == some slaveKey)
  -- forward-window-steps 38043715395: the drop counter read on the pass that
  -- decides completion (Main reads it every pass while a repair is in flight)
  -- turns a would-be completion into a requeue; no reading = no step at all
  let (lObs, newD, _) := observe lRel masterKey [(slaveKey, 1000)] none
  let lObs2 := newD.foldl (fun l (d, n) => request l masterKey d n) lObs
  check ctx "repair in flight: drops observed on the completing pass requeue it (late drop after the catch-up's end); an entry with no observation this pass does not advance"
    (!newD.isEmpty && ((advance lObs2 [(slaveKey, doneObs)]).2.map (·.2)) == [.completedRequeued]
      && (advance lRel []).2.isEmpty && (advance lRel []).1.entries.length == lRel.entries.length)

def reqDrops (l : Ledger) : Option Nat := (l.entries.find? (·.dest == slaveKey)).map (·.drops)

def feed (l : Ledger) (n : Nat) (boot : Option Nat) : Ledger :=
  let (l1, nd, _) := observe l masterKey [(slaveKey, n)] boot
  nd.foldl (fun acc (d, k) => request acc masterKey d k) l1

def checkAdvanceCompleteB (ctx : Ctx) : IO Unit := do
  -- boundaries of the drop accounting (review 2026-10-10, after 38046122938):
  -- every case ends in a REQUEST for the dest, never in silence
  -- (1) read at 37, the repair completes on that reading, the 38th drop lands
  --     after the read: the next pass's read re-creates the request
  let l37 := feed { lRel with counters := [], entries := [], initialized := true } 37 (some 7)
  let lClosed := (advance (feed lRel 0 (some 7)) [(slaveKey, doneObs)]).1
  let lAfter := feed (feed lClosed 37 (some 7)) 38 (some 7)
  check ctx "drop accounting (1): a drop after the reading that completed the repair is requested on the next reading (the closed entry is re-created with the increment)"
    (reqDrops l37 == some 37 && lClosed.entries.isEmpty && reqDrops lAfter == some 38)
  -- (2) the master's flared restarts (new boot): its counter restarts at 0
  --     and counts up — those are new drops, not a decrease to ignore
  let lBoot := feed (feed { lRel with counters := [], entries := [], initialized := true } 37 (some 7)) 5 (some 8)
  check ctx "drop accounting (2): a master restart (new boot id, counter 37 -> 5) attributes the 5 new drops; the old process's counter is forgotten"
    (reqDrops lBoot == some 42 && !(lBoot.counters.any fun (k, _) => k.endsWith "|7"))
  -- (3) the ledger write to status FAILED and the operator restarted: the
  --     ledger read back is OLDER (counter 30) or EMPTY (never initialized)
  let lOld := feed { lRel with counters := [(counterKey masterKey slaveKey (some 7), 30)], entries := [], initialized := true } 38 (some 7)
  let (lEmpty0, _, firstE) := observe ({} : Ledger) masterKey [(slaveKey, 38)] (some 7)
  check ctx "drop accounting (3): after a lost status write the older ledger requests the difference (8); an empty ledger keeps all 38 as a POSSIBLY UNREPAIRED request (first sighting), never a baseline"
    (reqDrops lOld == some 8 && firstE == [slaveKey] && lEmpty0.initialized)
  -- (4) a drop right after the ledger emptied (all entries closed)
  let lEmptyEntries := { lRel with entries := [], counters := [(counterKey masterKey slaveKey (some 7), 37)], initialized := true }
  check ctx "drop accounting (4): one drop right after the last entry closed creates a new request of 1"
    (reqDrops (feed lEmptyEntries 38 (some 7)) == some 1)

def checkAdvanceCompleteC (ctx : Ctx) : IO Unit := do
  check ctx "a node that became MASTER while reseated is voided"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some masterKey) (some masterKey) (some (.Master, .Active))) == [.voided])
  -- The partition's master changed after the release (full matrix
  -- 49689041819, breaker-migration 13): the copy came from the old master
  let newMaster := "n2.svc:12121"
  let oldCopy := obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some masterKey) (some newMaster) (some (.Slave, .Active))
  let (lMc, stMc) := advance lRel [(slaveKey, oldCopy)]
  check ctx "released, then the master changed: the old master's copy is not completion; the entry is re-requested from the current master (kept, drops intact, baselines cleared)"
    (stMc.map (·.2) == [.masterChanged] && firstPhase lMc == some .requested
      && firstDrops lMc == firstDrops lRel && firstNodeKey lMc == some slaveKey
      && (lMc.entries.head?.map (·.masterKey)) == some newMaster
      && (lMc.entries.head?.bind (·.currentIdAtReseat)) == none && lMc.entries.length == 1)
  check ctx "a re-requested entry is the node's one entry: requestRebuild adds nothing, and the repair runs again (demote, release, then a success from the NEW master completes)"
    (!(requestRebuild lMc newMaster slaveKey).2
      && (let lD := markDemoted lMc slaveKey 13
          let lR := (advance lD [(slaveKey, obs (some 13) (some 100) (some 2) (some "succeeded") (some 2) (some masterKey) (some newMaster) (some (.Proxy, .Active)))]).1
          stepsOf lR (obs (some 14) (some 100) (some 3) (some "succeeded") (some 3) (some newMaster) (some newMaster) (some (.Slave, .Active))) == [.completed]))
  check ctx "released, master changed, but a handler is still RUNNING: left to finish (no re-request)"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "running") (some 1) (some masterKey) (some newMaster) (some (.Slave, .Active))) == [])
  check ctx "released, master changed, and the success is already from the NEW master: completes, not re-requested"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some newMaster) (some newMaster) (some (.Slave, .Active))) == [.completed])
  check ctx "no known master (masterless): nothing changes"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some masterKey) none (some (.Slave, .Active))) == [])
  check ctx "an entry whose source is still the master is unchanged by an old copy that is not from it"
    (stepsOf lRel (obs (some 12) (some 100) (some 2) (some "succeeded") (some 2) (some "other:12121") (some masterKey) (some (.Slave, .Active))) == [])
  check ctx "restart from status: a released entry read back from JSON is re-requested on the master change exactly as before"
    ((Ledger.fromJson? lRel.toJson).map (fun l => stepsOf l oldCopy) == some [.masterChanged]
      && (Ledger.fromJson? lMc.toJson) == some lMc)
  let lNoBase : Ledger := { lRel with entries := lRel.entries.map fun e => { e with bootIdAtReseat := none, currentIdAtReseat := none } }
  let (lNB, stNB) := advance lNoBase [(slaveKey, doneObs)]
  check ctx "with no baseline the first readable record becomes the baseline; nothing completes yet"
    (stNB.isEmpty && (lNB.entries.head?.bind (·.currentIdAtReseat)) == some 2)

def checkAdvanceComplete (ctx : Ctx) : IO Unit := do
  checkAdvanceCompleteA ctx
  checkAdvanceCompleteB ctx
  checkAdvanceCompleteC ctx

def lFull : Ledger :=
  let l := markDemoted (request l1 masterKey slaveKey 3) slaveKey 11
  { l with entries := l.entries.map fun e => { e with nodeKey := some slaveKey, hold := some "x" } }

def checkJson (ctx : Ctx) : IO Unit := do
  check ctx "ledger survives a JSON round trip"
    (Ledger.fromJson? lFull.toJson == some lFull)
  check ctx "an empty ledger round-trips"
    (Ledger.fromJson? empty.toJson == some empty)
  -- Review item 2 (second round): a PARTIALLY corrupt ledger must fail as a
  -- whole, never load as a smaller valid ledger that silently lost a request.
  let good := Lean.Json.mkObj [("dest", Lean.Json.str slaveKey), ("masterKey", Lean.Json.str masterKey),
                               ("phase", Lean.Json.mkObj [("kind", Lean.Json.str "requested")]), ("drops", Lean.Json.num 3)]
  let noMaster := Lean.Json.mkObj [("dest", Lean.Json.str "x:12121"),
                                   ("phase", Lean.Json.mkObj [("kind", Lean.Json.str "requested")]), ("drops", Lean.Json.num 1)]
  let mk := fun (entries : List Lean.Json) (counters : List Lean.Json) =>
    Lean.Json.mkObj [("initialized", Lean.Json.bool true), ("counters", Lean.Json.arr counters.toArray),
                     ("entries", Lean.Json.arr entries.toArray)]
  check ctx "strict parse: a valid entry loads"
    ((Ledger.fromJson? (mk [good] [])).map (·.entries.length) == some 1)
  check ctx "strict parse: an entry missing masterKey fails the WHOLE ledger (not an empty ledger)"
    (Ledger.fromJson? (mk [noMaster] []) == none)
  check ctx "strict parse: one valid + one invalid entry fails the whole ledger"
    (Ledger.fromJson? (mk [good, noMaster] []) == none)
  check ctx "strict parse: a malformed counter fails the whole ledger"
    (Ledger.fromJson? (mk [good] [Lean.Json.mkObj [("key", Lean.Json.str "m|d")]]) == none)
  check ctx "strict parse: an unknown phase kind fails the whole ledger"
    (Ledger.fromJson? (mk [Lean.Json.mkObj [("dest", Lean.Json.str "y:1"), ("masterKey", Lean.Json.str "m"), ("phase", Lean.Json.mkObj [("kind", Lean.Json.str "bogus")])]] []) == none)

end FlareOperator.UnitTests

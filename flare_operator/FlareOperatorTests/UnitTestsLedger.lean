/-
  UnitTestsLedger.lean — replica-repair ledger: observe, request, adopt, advance, JSON: a part of the checks of UnitTests.lean,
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

open FlareOperator.K8s
open FlareOperator.ReplicaRepair

namespace FlareOperator.UnitTests

def checkObserve (ctx : Ctx) : IO Unit := do
  check ctx "first observation of a non-zero count is a POSSIBLY UNREPAIRED request (no longer a silent baseline)"
    (drops empty masterKey [(slaveKey, 7)] == [(slaveKey, 7)] && l1.initialized == true)
  check ctx "an increase attributes the delta"
    (drops l1 masterKey [(slaveKey, 10)] == [(slaveKey, 3)])
  check ctx "unchanged attributes nothing"
    (drops l1 masterKey [(slaveKey, 7)] == [])
  check ctx "a counter that went DOWN is a reset: the new count is all new drops"
    (drops l1 masterKey [(slaveKey, 2)] == [(slaveKey, 2)])
  check ctx "a reset to zero (fresh master, no drops yet) attributes nothing"
    (drops l1 masterKey [(slaveKey, 0)] == [])
  check ctx "a destination first seen on an INITIALIZED ledger counts fully"
    (drops l1 masterKey [("n2.svc:12121", 4)] == [("n2.svc:12121", 4)])
  check ctx "counters are keyed per master: another master's first sighting also counts"
    (drops l1 "other:12121" [(slaveKey, 1)] == [(slaveKey, 1)])

/-- One request for the slave, 3 drops. -/
def l2 : Ledger := request l1 masterKey slaveKey 3

def firstPhase (l : Ledger) : Option Phase := l.entries.head?.map (·.phase)
def firstDrops (l : Ledger) : Option Nat := l.entries.head?.map (·.drops)
def firstNodeKey (l : Ledger) : Option String := l.entries.head?.bind (·.nodeKey)
def firstHold (l : Ledger) : Option String := l.entries.head?.bind (·.hold)
def firstCurrentIdAtReseat (l : Ledger) : Option Nat := l.entries.head?.bind (·.currentIdAtReseat)

def checkRequestResolve (ctx : Ctx) : IO Unit := do
  check ctx "a request is recorded once per destination"
    (l2.entries.length == 1 && firstPhase l2 == some .requested)
  let l2b := request l2 masterKey slaveKey 2
  check ctx "more drops on the same destination extend the entry, not duplicate it"
    (l2b.entries.length == 1 && firstDrops l2b == some 5)
  let (l3, voided) := resolve l2 state
  check ctx "a destination matching a Slave resolves to its key"
    (voided.isEmpty && firstNodeKey l3 == some slaveKey)
  let (l3u, voidedU) := resolve (request l1 masterKey "ghost.svc:12121" 1) state
  check ctx "an unmatched destination stays requested and unresolved"
    (voidedU.isEmpty && l3u.entries.length == 1 && firstNodeKey l3u == none)
  let (l3v, voidedV) := resolve l2 promoted
  check ctx "a destination that is now a MASTER is voided, not demoted"
    (voidedV.length == 1 && l3v.entries.isEmpty)
  check ctx "resolution accepts the bare host as well as host:port"
    ((resolveKey state "n1.svc").map (·.1) == some slaveKey)

/-- Resolved request. -/
def l3 : Ledger := (resolve l2 state).1
/-- Held by a closed gate. -/
def lHeld : Ledger := (plan l3 false "breaker held").1
/-- Gate opened: the action list and the cleared ledger. -/
def opened : Ledger × List (String × Entry) := plan lHeld true ""
/-- Demoted at version 11. -/
def lDem : Ledger := markDemoted opened.1 slaveKey 11

def checkGate (ctx : Ctx) : IO Unit := do
  check ctx "a gated request is HELD with its reason and produces no action"
    ((plan l3 false "breaker held").2.isEmpty && firstHold lHeld == some "breaker held")
  check ctx "a held request is not excluded from assignment (only a demoted one is)"
    (heldKeys lHeld == [])
  check ctx "when the gate opens the held request becomes an action and the hold clears"
    (opened.2.map (·.1) == [slaveKey] && firstHold opened.1 == none)
  check ctx "a demoted node is held out of assignment"
    (heldKeys lDem == [slaveKey] && firstPhase lDem == some (.demoted 11))
  check ctx "plan does not act twice on a demoted entry"
    ((plan lDem true "").2.isEmpty)

/-- An observation carrying flared's completion record. -/
def obs (v : Option Nat) (boot cid : Option Nat) (st : Option String) (lsid : Option Nat)
    (src master : Option String) (m : Option (FlareRole × FlareState)) : Observation :=
  { reportedVersion := v, bootId := boot, currentId := cid, currentState := st,
    lastSuccessId := lsid, lastSuccessSource := src, currentMaster := master, mapped := m }

def stepsOf (l : Ledger) (o : Observation) : List Step :=
  (advance l [(slaveKey, o)]).2.map (·.2)

/-- Released after confirming version 11; at that moment flared was in
    process boot 100 with reconstruction #1 (its boot one) succeeded from the
    master, and 3 drops were attributed. -/
def relObs : Observation := obs (some 11) (some 100) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Proxy, .Active))
def lRel : Ledger := (advance lDem [(slaveKey, relObs)]).1

/-- SAF-10c: a destination whose continuous follower owns the repair. -/
def ownEp : String := "3:abc"
def following (applied : Nat) (epoch : String := ownEp) : FollowReading :=
  { complete := true, enabled := true, state := some "following", appliedLsn := some applied, sourceEpoch := some epoch }
def disconnected : FollowReading := { complete := true, enabled := true, state := some "disconnected", appliedLsn := some 5, sourceEpoch := some ownEp }
def rebuild : FollowReading := { complete := true, enabled := true, state := some "needs_rebuild", appliedLsn := some 5, sourceEpoch := some ownEp }
def unreadable : FollowReading := {}
/-- A complete reply from a flared without a follower (tch): not in the mode. -/
def noFollower : FollowReading := { complete := true }

def checkFollowOwnership (ctx : Ctx) : IO Unit := do
  check ctx "the mode on and following/initial_sync/disconnected/error own; needs_rebuild, idle, off and unreadable do not"
    (ownedByFollower (following 1) && ownedByFollower disconnected
      && ownedByFollower { enabled := true, state := some "error" }
      && ownedByFollower { enabled := true, state := some "initial_sync" }
      && !ownedByFollower rebuild
      && !ownedByFollower { enabled := true, state := some "idle" }
      && !ownedByFollower { enabled := false, state := some "following" }
      && !ownedByFollower unreadable)
  check ctx "a COMPLETE reply without follower keys (tch, older flared) is NOT unreadable: not owned, ordinary repair"
    (!noFollower.unreadable && ownershipAtRequest noFollower == some false
      && (advanceOwned { dest := slaveKey, masterKey := masterKey, nodeKey := some slaveKey, owned := true } noFollower).2 == .handedOver)
  check ctx "at request time an unreadable follower is Unknown: neither owned nor not-owned"
    (ownershipAtRequest unreadable == none && ownershipAtRequest (following 1) == some true
      && ownershipAtRequest rebuild == some false)
  let lReq := request l1 masterKey slaveKey 3
  let lOwn := holdOwned lReq slaveKey (some 100) (some ownEp)
  let e := lOwn.entries.head?
  check ctx "holding records ownership, a visible reason, the bar and its epoch"
    ((e.map (·.owned)) == some true && (e.bind (·.hold)) == some "owned by continuous replication"
      && (e.bind (·.mustReach)) == some 100 && (e.bind (·.barEpoch)) == some ownEp)
  check ctx "a later drop in the same epoch raises the bar and never lowers it; a new epoch replaces it"
    (((holdOwned lOwn slaveKey (some 150) (some ownEp)).entries.head?.bind (·.mustReach)) == some 150
      && ((holdOwned lOwn slaveKey (some 50) (some ownEp)).entries.head?.bind (·.mustReach)) == some 100
      && ((holdOwned lOwn slaveKey (some 7) (some "4:new")).entries.head?.bind (·.mustReach)) == some 7
      && ((holdOwned lOwn slaveKey (some 7) (some "4:new")).entries.head?.bind (·.barEpoch)) == some "4:new")
  let lRes := (resolve lOwn state).1
  check ctx "an owned request is never planned for demotion while the gate is open"
    ((plan lRes true "").2 == [] && ((plan lRes true "").1.entries.head?.bind (·.hold)) == some "owned by continuous replication")
  let lUnk := (resolve (holdOwned lReq slaveKey (some 100) (some ownEp) "follower state unknown (stats unreadable)") state).1
  check ctx "a request held on an unreadable follower is not demoted either"
    ((plan lUnk true "").2 == [])
  check ctx "following at 99 keeps; following at 100 closes without a rebuild"
    ((advanceOwnedAll lRes [(slaveKey, following 99)]).2 == []
      && (advanceOwnedAll lRes [(slaveKey, following 100)]).2.map (·.2) == [.closed]
      && (advanceOwnedAll lRes [(slaveKey, following 100)]).1.entries == [])
  check ctx "a BIGGER position in ANOTHER epoch does not close: it is a different number line"
    ((advanceOwnedAll lRes [(slaveKey, following 100000 "9:other")]).2 == []
      && ((advanceOwnedAll lRes [(slaveKey, following 100000 "9:other")]).1.entries.head?.map (·.owned)) == some true)
  check ctx "a disconnected follower's position is not trusted for closing, but ownership continues"
    ((advanceOwnedAll lRes [(slaveKey, disconnected)]).2 == []
      && ((advanceOwnedAll lRes [(slaveKey, disconnected)]).1.entries.head?.map (·.owned)) == some true)
  check ctx "a TRANSIENT stats failure keeps the hold and hands nothing over (no rebuild on a probe hiccup)"
    ((advanceOwnedAll lRes [(slaveKey, unreadable)]).2 == []
      && ((advanceOwnedAll lRes [(slaveKey, unreadable)]).1.entries.head?.map (·.owned)) == some true
      && ((advanceOwnedAll lRes [(slaveKey, unreadable)]).1.entries.head?.bind (·.hold)) == some "follower state unknown (stats unreadable)"
      && (plan (advanceOwnedAll lRes [(slaveKey, unreadable)]).1 true "").2 == [])
  check ctx "after the hiccup a readable pass resumes: following past the bar closes"
    ((advanceOwnedAll (advanceOwnedAll lRes [(slaveKey, unreadable)]).1 [(slaveKey, following 100)]).2.map (·.2) == [.closed])
  check ctx "needs_rebuild hands the entry to the ordinary path, keeping its drops and node key"
    ((advanceOwnedAll lRes [(slaveKey, rebuild)]).2.map (·.2) == [.handedOver]
      && ((advanceOwnedAll lRes [(slaveKey, rebuild)]).1.entries.head?.map (·.owned)) == some false
      && ((advanceOwnedAll lRes [(slaveKey, rebuild)]).1.entries.head?.map (·.drops)) == some 3
      && (plan (advanceOwnedAll lRes [(slaveKey, rebuild)]).1 true "").2.length == 1)
  check ctx "an owned entry with no recorded bar stays owned and is not closed by position"
    ((advanceOwnedAll (holdOwned lReq slaveKey none none) [(slaveKey, following 1000)]).2 == []
      && ((advanceOwnedAll (holdOwned lReq slaveKey none none) [(slaveKey, following 1000)]).1.entries.head?.map (·.owned)) == some true)
  check ctx "ownership, bar and epoch survive the status round trip (an operator restart)"
    (match Ledger.fromJson? (Ledger.toJson lRes) with
      | some back => back == lRes && (back.entries.head?.map (·.owned)) == some true
                     && (back.entries.head?.bind (·.mustReach)) == some 100
                     && (back.entries.head?.bind (·.barEpoch)) == some ownEp
      | none => false)

/-- The slave is reconstructing (Slave/Prepare) — e.g. a recreated pod in
    its boot reconstruction (CI 41278035134). -/
def rebuilding : FlareClusterState :=
  { nodeMap := [(masterKey, node .Master .Active 0 "n0.svc"), (slaveKey, node .Slave .Prepare 0 "n1.svc")],
    nodeMapVersion := 10 }

def checkReconstructingDefer (ctx : Ctx) : IO Unit := do
  check ctx "reconstructingKeys: a Slave in Prepare only (Slave/Active, masters and proxies are not)"
    (reconstructingKeys rebuilding == [slaveKey] && reconstructingKeys state == [])
  -- (1) a request against a reconstructing destination is not demoted, kept
  -- with its drops and a visible hold, and only a NEWER successful
  -- reconstruction after a later reseat closes it
  let lRb := (resolve l2 rebuilding).1
  let (lDef, actsDef) := plan lRb true "" (reconstructingKeys rebuilding)
  check ctx "a request against a Slave/Prepare destination is NOT demoted; it stays requested with its drops and a visible hold"
    (actsDef.isEmpty && firstPhase lDef == some .requested && firstDrops lDef == some 3
      && firstNodeKey lDef == some slaveKey && firstHold lDef == some reconstructingHold
      && heldKeys lDef == [])
  -- the in-progress (boot) reconstruction succeeding does not close it: a
  -- drop may have happened after its dump passed the key
  let bootDone := obs (some 10) (some 500) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))
  let (lAfterBoot, stBoot) := advance lDef [(slaveKey, bootDone)]
  check ctx "the deferred request is NOT closed by the reconstruction that was in progress when it was deferred"
    (stBoot.isEmpty && firstPhase lAfterBoot == some .requested && firstDrops lAfterBoot == some 3)
  let lMore := request lDef masterKey slaveKey 2
  check ctx "more drops while deferred extend the same request"
    (lMore.entries.length == 1 && firstDrops lMore == some 5
      && (plan lMore true "" (reconstructingKeys rebuilding)).2.isEmpty)
  -- once Active (no longer reconstructing) the ordinary path demotes it
  let (lAct, actsAct) := plan lAfterBoot true "" (reconstructingKeys state)
  check ctx "once the destination is Active the deferred request is demoted as usual and the hold clears"
    (actsAct.map (·.1) == [slaveKey] && firstHold lAct == none)
  let lDem2 := markDemoted lAct slaveKey 11
  let lRel2 := (advance lDem2 [(slaveKey, obs (some 11) (some 500) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Proxy, .Active)))]).1
  check ctx "after the reseat the boot reconstruction's success (#1, same boot) is not completion; a NEWER success (#2) is"
    (firstPhase lRel2 == some .reseated
      && stepsOf lRel2 (obs (some 12) (some 500) (some 1) (some "succeeded") (some 1) (some masterKey) (some masterKey) (some (.Slave, .Active))) == []
      && stepsOf lRel2 (obs (some 12) (some 500) (some 2) (some "succeeded") (some 2) (some masterKey) (some masterKey) (some (.Slave, .Active))) == [.completed])
  -- (2) an Active slave is demoted exactly as before (with or without the list)
  check ctx "a request against a Slave/Active destination still demotes (reconstructing list empty or naming other nodes)"
    ((plan l3 true "" (reconstructingKeys state)).2.map (·.1) == [slaveKey]
      && (plan l3 true "" ["other.svc:12121"]).2.map (·.1) == [slaveKey]
      && (plan l3 true "").2.map (·.1) == [slaveKey])
  -- (3) unknown / unresolved / gated: fail closed — kept, never demoted, never dropped
  let lUnres := request l1 masterKey "ghost.svc:12121" 4
  let (lU, actsU) := plan (resolve lUnres rebuilding).1 true "" (reconstructingKeys rebuilding)
  check ctx "an unresolved destination (not a Slave in the map) is kept as a request and not acted on"
    (actsU.isEmpty && (lU.entries.find? (·.dest == "ghost.svc:12121")).map (·.phase) == some .requested
      && (lU.entries.find? (·.dest == "ghost.svc:12121")).map (·.drops) == some 4)
  let (lG, actsG) := plan lRb false "breaker held" (reconstructingKeys rebuilding)
  check ctx "a closed gate on a reconstructing destination holds it with the gate reason and keeps it"
    (actsG.isEmpty && firstPhase lG == some .requested && firstHold lG == some "breaker held")
  let lOwnRb := (resolve (holdOwned l2 slaveKey (some 100) (some ownEp) "follower state unknown (stats unreadable)") rebuilding).1
  let (lO, actsO) := plan lOwnRb true "" (reconstructingKeys rebuilding)
  check ctx "an entry held on an unreadable follower keeps its own hold on a reconstructing node (still no demotion)"
    (actsO.isEmpty && firstHold lO == some "follower state unknown (stats unreadable)")
  check ctx "a deferred request survives the status round trip (an operator restart) as a request"
    (match Ledger.fromJson? (Ledger.toJson lDef) with
      | some back => back == lDef && firstPhase back == some .requested
      | none => false)

end FlareOperator.UnitTests

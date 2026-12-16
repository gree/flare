/-
  UnitTestsLedgerEpoch.lean — K8 (handover-window-lease-keeper, Lease deleted during the
  window): the handover ledger ranks leaders by the monotone leadership generation, not by
  the Lease's raw `leaseTransitions`, which restart at 1 when the Lease is re-created.
  Called from UnitTests.run.
-/
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.Server.TopologyBroadcast

namespace FlareOperator.UnitTestsLedgerEpoch

open FlareOperator FlareOperator.Server

private def entry (epoch : Nat) : Handover.Entry :=
  { partition := 0, oldMaster := "m:1", successor := "s:1", oldUid := "uo", phase := .demoting, attempt := 2,
    gen := 4, leaderEpoch := epoch, hid := "h1" }

private def allowed (storedEpoch writerEpoch : Nat) : Bool :=
  (HandoverDrive.casAllowed { entries := [entry storedEpoch] } (entry 0) writerEpoch).toOption.isSome

/-- A leader process starting: Lease transitions `t`, the persisted node map version `v`.
    Returns (ledger epoch, the node map version the process persists first). -/
private def start (t v : Nat) : Nat × Nat :=
  let g := startupGeneration t v
  (HandoverDrive.ledgerEpoch g t, startupVersion t v)

def results : List (String × Bool) := [
  ("K8: stored entry epoch 3, new leader with Lease transitions 1 and generation 4 -> the write is allowed (the ledger epoch is 4, not 1)",
    HandoverDrive.ledgerEpoch 4 1 == 4 && allowed 3 (HandoverDrive.ledgerEpoch 4 1)
      -- the raw transitions would have been refused, as in the E2E
      && !allowed 3 1),
  ("K8: an older leader (generation 2) after generation 3 wrote is refused; the same generation and a newer one are allowed",
    !allowed (HandoverDrive.ledgerEpoch 3 1) (HandoverDrive.ledgerEpoch 2 1)
      && allowed (HandoverDrive.ledgerEpoch 3 1) (HandoverDrive.ledgerEpoch 3 1)
      && allowed (HandoverDrive.ledgerEpoch 3 1) (HandoverDrive.ledgerEpoch 4 1)),
  ("K8: the ledger epoch is never below the Lease's transitions (an unset generation leaves the raw transitions)",
    HandoverDrive.ledgerEpoch 0 5 == 5 && HandoverDrive.ledgerEpoch 7 5 == 7),
  ("K8: the Lease deleted and re-created twice (transitions 4 -> 1 -> 1): every new leader's ledger epoch is above the one before, and each write is allowed over the last",
    let (e1, v1) := start 4 (3 * generationUnit)      -- generation 4 (persisted generation 3, Lease transitions 4)
    let (e2, v2) := start 1 v1                         -- Lease re-created: transitions 1, generation 5
    let (e3, _) := start 1 v2                          -- re-created again: transitions 1, generation 6
    e1 == 4 && e2 == 5 && e3 == 6 && e1 < e2 && e2 < e3
      && allowed e1 e2 && allowed e2 e3 && !allowed e3 e2 && !allowed e2 e1),
  ("P1 ledger floor: an old leader stamped the ledger with epoch 10 (from the Lease's transitions) while the persisted map stayed at generation 3; the Lease is re-created (transitions 1): the new generation is above the ledger's 10, not 4, and its write is allowed",
    let stored := HandoverDrive.maxLedgerEpoch { entries := [entry 10] }
    let g := startupGenerationL 1 (3 * generationUnit) stored
    stored == 10 && startupGeneration 1 (3 * generationUnit) == 4 && g == 11
      && allowed 10 (HandoverDrive.ledgerEpoch g 1)
      -- without the ledger the generation (4) is refused and nothing recovers
      && !allowed 10 (HandoverDrive.ledgerEpoch (startupGeneration 1 (3 * generationUnit)) 1)
      && startupVersionL 1 (3 * generationUnit) stored == 11 * generationUnit),
  ("P1 ledger floor: Lease deleted and re-created twice after that: every generation stays above the ledger and above the one before",
    let m := HandoverDrive.maxLedgerEpoch { entries := [entry 10, { entry 7 with partition := 1 }] }
    let g1 := startupGenerationL 1 (3 * generationUnit) m
    let g2 := startupGenerationL 1 (startupVersionL 1 (3 * generationUnit) m) (HandoverDrive.maxLedgerEpoch { entries := [entry (HandoverDrive.ledgerEpoch g1 1)] })
    let g3 := startupGenerationL 1 (startupVersionL 1 (startupVersionL 1 (3 * generationUnit) m) 0) (HandoverDrive.maxLedgerEpoch { entries := [entry g2] })
    m == 10 && g1 == 11 && g2 == 12 && g3 == 13 && allowed g1 g2 && allowed g2 g3 && !allowed g3 g2),
  ("P1 ledger floor: an empty ledger or one with lower epochs leaves the generation as it was; a ledger epoch is never lowered",
    HandoverDrive.maxLedgerEpoch {} == 0 && startupGenerationL 1 (3 * generationUnit) 0 == startupGeneration 1 (3 * generationUnit)
      && startupGenerationL 1 (3 * generationUnit) 2 == 4 && startupGenerationL 9 0 2 == 9),
  ("K8: mixed versions: an entry an older operator stamped with raw transitions 3 is rewritten by a new leader (generation above its map's), and an older operator whose transitions are below the stored new epoch cannot overwrite it",
    -- the older leader issued its map at generation 3 (3 * 2^32), the new process starts above it
    let (e, _) := start 1 (3 * generationUnit)
    allowed 3 e && !allowed e 3 && !allowed e 1)
]

end FlareOperator.UnitTestsLedgerEpoch

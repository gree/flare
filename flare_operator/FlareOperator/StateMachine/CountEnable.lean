/-
  StateMachine/CountEnable.lean — the operator's automatic, ordered enable of the
  durable live-key count (docs/durable-key-count-s2.md; design 5.5, 5.7.3).
  Pure: no IO.

  There is NO operator-facing switch. The enable is a consequence of the S1 gate:
  a cluster that configured the gate's inputs (`spec.countGate`) and whose gate is
  OPEN this pass has every reader proven capable, so the operator arms its flared
  pods. A cluster that cannot pass the gate is never armed and simply stays
  without emission.

  What "armed" means on a pod (`durable_count arm <token>`): a durable permission.
  The pod builds its counter at its next open (the blocking Stage 1 backfill) and
  from then on emits deltas. The operator therefore also needs the pod to restart
  once; it does not restart anything itself: an armed pod that is not yet `ready`
  is a rolling candidate (`Rolling.Candidate.armDue`), and the existing, ordered,
  one-at-a-time rolling (non-masters first, a master last through the handover)
  does the restart.

  The floor of the arm is count_cap 2 (`armFloor`), above the gate's 1: the first emitting
  copy carries the marker family with `required_cap` 2, so every reader that opens such a
  DB or a checkpoint of it (the pods, the backup and restore tools, a rollback target) must
  be S2 or it refuses. The S1 gate (floor 1: tolerates what is emitted) stays the necessary
  condition; arming additionally needs the verified floor to be 2, which also means an S1
  image can no longer be the rollback target of an emitting cluster.

  Order (design 5.5: standbys and replicas first, masters last):
    - a pod that is not its partition's master is armed as soon as the gate is open;
    - a partition's master is armed only when every OTHER pod of that partition is
      `ready` (it already emits) or cannot be armed at all (a flared before S2: it
      tolerates what the master emits, which is what the gate proved);
    - a pod whose state could not be read is neither armed nor counted as ready.
-/
import FlareOperator.StateMachine.CountGate

namespace FlareOperator.CountEnable

open FlareOperator.CountGate

/-- `STAT durable_count <off|armed|ready>` of a pod -/
inductive DcState where
  | off | armed | ready
  deriving Repr, BEq, DecidableEq

/-- the capability every reader needs before a copy is armed: it opens (or reads a
    checkpoint of) a DB whose marker family requires it -/
def armFloor : Nat := 2

/-- rc81 rollback compatibility: an armed copy carries a marker column family and counter keys
    that rc81 cannot read, and rc82 flared refuses `durable_count arm` itself. The operator
    therefore never arms (the S1 gate and its CR status stay as they are). -/
def armingDisabled : Bool := true

def DcState.name : DcState → String
  | .off => "off" | .armed => "armed" | .ready => "ready"

/-- What one stats read says about the counter of a pod. -/
inductive Seen where
  /-- the stats could not be read (or the reply was cut off): unknown, never "ready" -/
  | unread
  /-- a complete reply without the line: a flared before S2 — it cannot be armed -/
  | absent
  | state (s : DcState)
  deriving Repr, BEq

def parseStatsDurable (reply : String) : Seen :=
  let lines := (reply.splitOn "\n").map fun l => (l.replace "\r" "").trim
  let complete := lines.any (· == "END")
  let st : Option DcState := lines.findSome? fun l =>
    match (l.splitOn " ").filter (· != "") with
    | ["STAT", "durable_count", "off"] => some .off
    | ["STAT", "durable_count", "armed"] => some .armed
    | ["STAT", "durable_count", "ready"] => some .ready
    | _ => none
  match st with
  | some s => if complete then .state s else .unread
  | none => if complete && lines.any (·.startsWith "STAT ") then .absent else .unread

/-- one flared pod as the enable decision sees it (fresh stats, this pass) -/
structure PodObs where
  name : String
  uid : String
  /-- the partition the pod serves; -1 = proxy (holds no data: never armed) -/
  partition : Int
  isMaster : Bool
  seen : Seen
  deriving Repr, BEq

/-- Every other pod of the partition is ready or cannot be armed. -/
def othersSettled (pods : List PodObs) (p : PodObs) : Bool :=
  pods.all fun q =>
    q.name == p.name || q.partition != p.partition ||
      (match q.seen with
       | .state .ready => true
       | .absent => true
       | _ => false)

/-- The pods to arm now: gate open, `durable_count off`, holding data; a master only
    when the rest of its partition is settled. At most `maxPerPass`, non-masters first. -/
def armPlan (gateOpen : Bool) (verifiedCap : Nat) (pods : List PodObs) (maxPerPass : Nat) : List PodObs :=
  if !gateOpen || verifiedCap < armFloor then []
  else
    let cands := pods.filter fun p => p.partition >= 0 && p.seen == .state .off
    let nonMasters := cands.filter (!·.isMaster)
    let masters := cands.filter fun p => p.isMaster && othersSettled pods p
    ((nonMasters ++ masters).take maxPerPass)

/-- An armed pod that is not `ready` yet needs ONE restart to build its counter: it
    is a rolling candidate, only while the gate is open. -/
def armDue (gateOpen : Bool) (verifiedCap : Nat) (p : PodObs) : Bool :=
  gateOpen && verifiedCap >= armFloor && p.partition >= 0 && p.seen == .state .armed

/-- every pod that holds data is ready (or cannot be armed): the enable is complete -/
def complete (pods : List PodObs) : Bool :=
  pods.all fun p => p.partition < 0 || (match p.seen with | .state .ready => true | .absent => true | _ => false)

/-! ## The token (design 5.7.3 item 3)

  `v1:<verifiedCap>:<inventoryRev>:<hash>`. The hash covers the cluster, the floor, the
  accepted inventory revision and the rollback image, so the token is tied to what the
  gate judged. It proves to the node that a gate ran; the proof of the readers is the
  CR status. -/

private def hex (n : Nat) : String := String.mk (Nat.toDigits 16 n)

def armToken (cluster : String) (verifiedCap inventoryRev : Nat) (rollbackImage : String) : String :=
  let h := (hash s!"{cluster}|{verifiedCap}|{inventoryRev}|{rollbackImage}").toNat
  s!"v1:{verifiedCap}:{inventoryRev}:{hex h}"

/-- `STAT durable_count_result <x>` of an arm reply: armed | already | refused:<why> | failed -/
def parseArmReply (reply : String) : Option String :=
  (reply.splitOn "\n").findSome? fun l =>
    match ((l.replace "\r" "").trim.splitOn " ").filter (· != "") with
    | ["STAT", "durable_count_result", v] => some v
    | _ => none

def armSucceeded (reply : String) : Bool :=
  match parseArmReply reply with
  | some "armed" => true
  | some "already" => true
  | _ => false

end FlareOperator.CountEnable

/-
  StateMachine/HandoverDrive.lean — the pure helpers Main's handover drive
  uses for the history continuation (docs/design-handover-history-
  continuation.md addenda 2–3): the lease bound and the checks around the
  `status.handovers` compare-and-swap that comes BEFORE every send, the
  binding / commit readings of the prepared replicas, the flared command
  lines and reply parsing. Handover and HistoryContinuation stay as they are;
  everything here is a function of its arguments.
-/
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HistoryContinuation

namespace FlareOperator.HandoverDrive

/-- A legacy ordered handover that STARTED AGAIN after its demote (`restartAfterDemote`:
    the old master's pod is terminating, so no rollback map V1' — V1 stays). The
    partition then has only the old master's Master/Down placeholder, and no
    copy can read R3 `eligible` against it (`eligible` needs a master in the map:
    the entry waited in `requested` for a reading that cannot come, attempt
    after attempt, until the old pod was gone and the failover's last resort
    seated the successor minutes later: E2E 48948502130 / 48948507001, S10 on
    tmpfs). What the successor needs to show instead is what the history
    continuation's barrier asks of a replica after V1: the old master (applied
    V1, writes nothing now) has a last sequence L, and the successor's WAL
    follow cursor equals L, with the same source epoch and master_id, nothing in
    flight from the old master to it, no partial or quarantined copy. `classOk`
    = its promotion class passes the handover's own commit rule
    (`PromotionEvidence.handoverCommitAllows`: never forbidden / unknown).
    `none` = accepted; `some why` = not yet (the entry stays in `requested`).
    Only for an entry with V1 recorded and no generation (the window's re-handover
    has its own sequence). -/
def redemoteWhy (e : FlareOperator.Handover.Entry) (classOk : Bool) (src : HistoryContinuation.SourceObs)
    (r : HistoryContinuation.ReplicaObs) : Option String :=
  if e.phase != FlareOperator.Handover.Phase.requested || e.v1.isNone || e.gen != 0 then some "not a handover started again after its demote"
  else if !classOk then some "its promotion class is forbidden or unknown (not accepted by the handover's commit rule)"
  else HistoryContinuation.excluded src src.latestSeq src.latestSeq r

/-- The one-map drain of an old master that is terminating and still
    reachable while the partition has only its Master/Down placeholder (an
    ordered handover that used up its attempts: no V1' goes to a terminating
    master, d32a0896, so the placeholder stays). The replica cannot read R3
    `eligible` against it (the map names no master), so the drain takes the
    replica only on the evidence the handover's own re-demote asks of it
    (`redemoteWhy`): the old master answers and is not the master any more
    (`oldRole`: V1 applied, it writes nothing), its last sequence L is the
    replica's WAL cursor, same source epoch and master_id, nothing in flight
    from it, an Active Ready slave with a complete binding, and a promotion
    class the handover's commit rule accepts (`classOk`: never forbidden or
    unknown; the history is the recorded last master's). `none` = accepted. -/
def placeholderDrainWhy (oldRole : Option String) (classOk : Bool) (src : HistoryContinuation.SourceObs)
    (r : HistoryContinuation.ReplicaObs) : Option String :=
  match oldRole with
  | none => some "the old master's own role is unreadable"
  | some "master" => some "the old master still reports itself the master (the demote map is not applied on it)"
  | some _ =>
    if !classOk then some "its promotion class is forbidden or unknown (not accepted by the handover's commit rule)"
    else HistoryContinuation.excluded src src.latestSeq src.latestSeq r

def redemoteAccepts (e : FlareOperator.Handover.Entry) (classOk : Bool) (src : HistoryContinuation.SourceObs)
    (r : HistoryContinuation.ReplicaObs) : Bool :=
  (redemoteWhy e classOk src r).isNone

/-- How long the prepare waits for followers a few sequences behind the old
    master's last sequence L to drain that tail (flared keeps following the
    demoted master) before it decides with what it reads. Inside the
    handover's Th. -/
def tailWaitMs : Nat := 3000

open FlareOperator.Handover

-- ═══════════════════════════════════════════════════════════════════════
-- the CAS before a send (addendum 3 §1)
-- ═══════════════════════════════════════════════════════════════════════

/-- The API call's bound (kubectl, 4 s) plus 1 s: the lease must have at
    least this much left before the CAS starts. -/
def casMarginSec : Nat := 5

/-- The CAS' own time bound: `min(4 s, remaining − 1 s)`; `none` = not enough
    lease left, nothing is written (and nothing sent). -/
def casBound (remaining : Int) : Option Nat :=
  if remaining < (casMarginSec : Int) then none
  else some (min (4 : Int) (remaining - 1)).toNat

/-- The epoch the handover ledger ranks leaders by: the monotone leadership
    generation (`startupGeneration`: persisted, strictly above every generation
    an earlier leader of this cluster issued), never below the Lease's own
    `leaseTransitions`. The raw transitions restart at 1 when the Lease is
    deleted and re-created, so on their own a new leader ranked BELOW the entry
    an earlier one had written and every write of it was refused (K8).
    `gen = 0` (not set: no leader process started) leaves the transitions, so
    an entry an older operator stamped with raw transitions `t` is ranked by
    the same number as before, and the new generation is above it (it is above
    the persisted map's generation, which an older leader issued at its
    transitions or more). The tenure checks keep comparing the Lease's
    transitions (`leaseKept`, `leaseReuseAllowed`, LeaseView). -/
def ledgerEpoch (gen transitions : Nat) : Nat := max gen transitions

/-- The highest leader epoch any entry of the stored ledger carries (0: none). -/
def maxLedgerEpoch (l : Ledger) : Nat := l.entries.foldl (fun m e => max m e.leaderEpoch) 0

/-- After the CAS answered: still the holder, not expired, the same leader
    epoch (the lease's transitions) and time left. Anything else = no send. -/
def leaseKept (identity holder : String) (expired : Bool) (epoch1 epoch2 : Nat) (remaining2 : Int) : Bool :=
  holder == identity && !expired && epoch1 == epoch2 && remaining2 > 0

/-- How long a lease reading taken at `seenMs` may stand in for a fresh one
    before the next CAS of the same tick. -/
def leaseReuseMs : Nat := 1500

/-- A reading started at `startedMs` may stand in for a fresh one at `nowMs`
    only within `leaseReuseMs`. -/
def leaseReusable (startedMs nowMs : Nat) : Bool := nowMs < startedMs + leaseReuseMs

/-- The time left (s) of a lease at `nowMs`, from a reading of `ageSec` whose
    kubectl call was started at `startedMs`; never overstated. `ageSec` is a
    difference of two whole-second floors (real age < ageSec + 1: the `+ 1`),
    and everything from the start of the call to `nowMs` is counted as
    elapsed, rounded up, so the call's own processing delay is covered:
    `dur − (ageSec + 1) − ⌈(nowMs − startedMs) / 1000⌉`. -/
def leaseRemainingAt (dur ageSec startedMs nowMs : Nat) : Int :=
  (dur : Int) - ageSec - 1 - ((nowMs - startedMs + 999) / 1000 : Nat)

-- ═══════════════════════════════════════════════════════════════════════
-- the lease read before a status write, and the unknown outcome of the CAS
-- (Issue flare-window-api-reduction; reviewer conditions 1, 2, 4)
-- ═══════════════════════════════════════════════════════════════════════

/-- The allowance for the clock difference between this process's reading of
    the lease and the lease's own renew time (s). -/
def leaseSkewSec : Nat := 1

/-- The margin kept on top of the CAS's own bound (s). -/
def leaseReuseMarginSec : Nat := 1

/-- The longest bound a CAS has (`casBound`: min(4 s, ...)). -/
def casMaxBoundSec : Nat := 4

/-- The most recent lease reading stands in for the read BEFORE a status write
    only when (1) this operator is its holder and it is not expired, (2) the
    leadership epoch (`leaseTransitions`; NOT the resourceVersion, which moves
    on every renewal) is the one the window's earlier writes were made under
    (`knownEpoch`; none = nothing written yet, the reading's own epoch is
    taken), and (3) the time left at `nowMs` (`leaseRemainingAt`), minus the
    clock-skew allowance and the margin, still exceeds the CAS's own bound.
    Anything else: the lease is read fresh. -/
def leaseReuseAllowed (identity holder : String) (expired : Bool) (knownEpoch : Option Nat) (epoch : Nat)
    (remaining : Int) : Bool :=
  holder == identity && !expired && knownEpoch.all (· == epoch)
    && remaining - (leaseSkewSec : Int) - (leaseReuseMarginSec : Int) > (casMaxBoundSec : Int)

/-- A failed CAS whose result is unknown: the call timed out, or the caller's
    deadline passed before it answered (`deadline`). The ledger is read back
    and the result resolved before anything else proceeds. -/
def casOutcomeUnknown (err : String) : Bool :=
  err.startsWith "handover CAS timed out" || err.startsWith "handover CAS: deadline"

/-- What the read-back of an unknown write says. `landed`: the stored entry of
    the partition is the one written (the write was done; the reply was lost);
    `notLanded`: the stored entry is something else (the write did not happen,
    or a later write replaced it); `unreadable`: nothing is known. -/
inductive Resolved where
  | landed | notLanded | unreadable
  deriving Repr, BEq

def resolveUnknown (stored? : Option Ledger) (written : Entry) : Resolved :=
  match stored? with
  | none => .unreadable
  | some st =>
    match Handover.find? st written.partition with
    | some s => if s == written then .landed else .notLanded
    | none => .notLanded

/-- The lease read AFTER a write may run beside the next step only when that
    step is idempotent, reversible, bound to hid/attempt and changes no
    authority: the prepare. A commit, a V2 publish or anything else waits for
    the read; its result is used only after the read succeeded. -/
def overlapAllowed (next : Action) : Bool := next == .prepare

/-- Which status writes one tick of the drive makes, in order, before the map
    it commits is published. Each is a record BEFORE the action it covers:
    `phase` before the promotion commit (the entry is promoting, V2 not yet
    committed) and `send` before every map this tick commits (act = send).
    A tick that commits no map and starts no promotion writes nothing here
    (the tick's own persist records what changed). Used by Main's drive for
    both decisions, so a write is made exactly when its action is. -/
def recordBeforeCommit (act : Action) (x : Entry) : Bool :=
  act == .send && x.phase == .promoting && x.v2.isNone

def recordBeforeSend (act : Action) : Bool := act == .send

/-- What a tick keeps when the status write that guards its act did not
    succeed: the entry as it was and no act, so nothing the write guards (V1,
    the prepare, the targeted or full V2 send) is issued in that tick and the
    next tick decides again from the ledger. The one place the drive applies
    this to the `recordBeforeSend` / `recordBeforeCommit` writes. -/
def afterWrite (ok : Bool) (before after : Entry) (act : Action) : Entry × Action :=
  if ok then (after, act) else (before, .none)

/-- TEST SEAM (never active unless `FLARE_TEST_STATUS_WRITE_FAIL_FILE` names an
    existing file) — the status write of one ledger phase fails.
    File: one seam per line (`SaveSeam.firstFor`: the first line that names the write;
    `once` removes that line), each `PHASE MODE [v2|nov2] [once] [tickend]`, PHASE one of `demoting`,
    `preparing`, `committingReplicas`, `promoting`; MODE `ambiguous` (the write
    is performed, then reported as failed: it reached the API server but the
    operator saw an error or a timeout) or `unpersisted` (reported as failed
    without writing: refused). `v2` / `nov2` restrict it to an entry with / without
    V2 recorded; `once` removes its line (the file with its last line) at its first use. `tickend` moves the
    failure from the writes the drive makes BEFORE an act (`site = .act`) to the
    ledger write at the end of a tick and the one after a V2 publish
    (`site = .tickEnd`: the `persist` of the tick, which is not a write that
    guards an act) — the second write of a failure pair (V2 recorded fails, and
    the tick's own persist of the carried entry fails too). -/
inductive SeamMode where
  | ambiguous
  | unpersisted
  deriving BEq, Repr

inductive SeamSite where
  | act
  | tickEnd
  deriving BEq, Repr

structure SaveSeam where
  phase : FlareOperator.Handover.Phase
  mode : SeamMode
  v2 : Option Bool := none
  once : Bool := false
  site : SeamSite := .act

def SaveSeam.parse (s : String) : Option SaveSeam :=
  let ws := (s.trim.splitOn " ").filter (· != "")
  match ws with
  | ph :: m :: rest => do
    let phase ← FlareOperator.Handover.Phase.fromString? ph
    let mode ← match m with
      | "ambiguous" => some SeamMode.ambiguous
      | "unpersisted" => some SeamMode.unpersisted
      | _ => none
    pure { phase, mode, v2 := if rest.contains "v2" then some true else if rest.contains "nov2" then some false else none,
           once := rest.contains "once", site := if rest.contains "tickend" then .tickEnd else .act }
  | _ => none

def SaveSeam.applies (z : SaveSeam) (x : Entry) : Bool :=
  x.phase == z.phase && (match z.v2 with | some b => x.v2.isSome == b | none => true)

/-- (perform the write, report success) of a status write of `x` under the seam. -/
def SaveSeam.outcome (z : Option SaveSeam) (x : Entry) : Bool × Bool :=
  match z with
  | some z => if z.applies x then (z.mode == .ambiguous, false) else (true, true)
  | none => (true, true)

/-- The seam that fails the write of a ledger `xs` at `site` (the first entry it
    applies to), or none. -/
def SaveSeam.forWrite (z : Option SaveSeam) (site : SeamSite) (xs : List Entry) : Option (SaveSeam × Entry) :=
  match z with
  | some z => if z.site != site then none else (xs.find? z.applies).map fun x => (z, x)
  | none => none

/-- The file may hold several lines, one seam each (a failure at the write
    before an act AND at the tick's own write, together): the first line that
    names a seam for this write — its index, the seam and the entry. -/
def SaveSeam.firstFor (lines : List String) (site : SeamSite) (xs : List Entry) : Option (Nat × SaveSeam × Entry) :=
  (lines.zipIdx.findSome? fun (l, i) =>
    (SaveSeam.forWrite (SaveSeam.parse l) site xs).map fun (z, x) => (i, z, x))

/-- The entry's tick may write with the CAS (`guarded`) and so reads the
    lease; that read is started beside the tick's own reads of the pods
    (not after them, when the first write needs it). It stands in only under
    `leaseReusable` and its time left is counted from its start
    (`leaseRemainingAt`): the same rules as the reading a write leaves behind. -/
def leasePrefetch (on : Bool) (x : Entry) : Bool :=
  on && (x.phase == .preparing || x.phase == .committingReplicas || x.phase == .promoting
    || x.phase == .rollingBack)

/-- An entry whose phase (or whose continuation fields) the leader must write
    with the CAS before it sends. With the continuation off nothing is
    guarded: the plain write of the one-map handover is unchanged. -/
def guarded (on : Bool) (x : Entry) : Bool :=
  on && (x.phase == .preparing || x.phase == .committingReplicas || x.phase == .rollingBack
    || !x.hid.isEmpty || x.contSeq.isSome || x.gen > 0)

/-- The phases only go one way (`preparing → committingReplicas → promoting →
    done`; `rollingBack → aborted`). A stored phase ahead of the one being
    written is never written back (a CAS whose answer was lost, re-tried). -/
def canAdvance (stored next : Phase) : Bool :=
  stored == next ||
  match stored with
  | .requested | .demoting | .draining => true
  | .preparing => next == .committingReplicas || next == .promoting || next == .rollingBack
  | .committingReplicas => next == .promoting || next == .rollingBack || next == .aborted
  | .promoting => next == .done || next == .aborted
  | .rollingBack => next == .aborted
  | .done | .aborted => false

/-- A stored entry may be followed by ANOTHER handover of its partition
    (another attempt, or another old master pod) only once it is over:
    done, or aborted. The next one is then another old master pod, or the
    next attempt (attempt + 1) of the same pod after an abort. Anything else
    — a lower or skipped attempt, or a stored handover still running — is a
    stale writer (review of 0cf92ba: an older leader's delayed CAS read the
    new attempt and overwrote the whole ledger with the old one). -/
def startsAfter (s x : Entry) : Bool :=
  (s.phase == .done || s.phase == .aborted)
    && (if s.oldUid != x.oldUid then true
        else s.phase == .aborted && x.attempt == s.attempt + 1)

/-- `x` is the stored entry `s` with the old pod's UID recorded: `s` has none
    (a legacy ledger entry) and `x` is the same old master with the UID the
    taking-over leader proved by the flared boot id (`Entry.adoptOldUid`). The
    adoption is the same handover's identity being filled in, not another
    handover (a stored entry that is over is followed by another handover as
    before, `startsAfter`): without this a stored entry without UID refused every write of
    the adopted entry (E2E 48906377732: "the stored entry is another handover
    (old pod , attempt 1, demoting) that <uid>/attempt 3 may not follow"), so
    the fresh window after the adoption was never written. -/
def adoptsOldUid (s x : Entry) : Bool :=
  s.oldUid.isEmpty && !x.oldUid.isEmpty && s.oldMaster == x.oldMaster && s.phase != .done && s.phase != .aborted

/-- A handover of the same old master pod that never rolled back (no V2, no
    V1' sent) may be followed by its re-handover (next attempt, V1 unchanged,
    back in `requested` / `demoting`) whatever phase is stored: the old
    master's pod is terminating, so the rollback the stored phase asks for
    (`rollingBack`, `aborted`) is never sent, and the phases only moving
    forward (`canAdvance`) must not keep the partition from a master. A lower
    or equal attempt, a sent V2 / V1', or another V1 is still a stale writer. -/
def reHandoverAfter (s x : Entry) : Bool :=
  (s.oldUid == x.oldUid || adoptsOldUid s x) && x.attempt == s.attempt + 1 && s.phase != .done
    && (s.v1.isNone || x.v1 == s.v1) && s.v2.isNone && x.v2.isNone && s.vBack.isNone && x.vBack.isNone
    && (x.phase == .requested || x.phase == .demoting)

/-- The entry a leader goes on from after its write of `mem` was refused: the
    STORED entry `s` of the partition (a refused write means the in-memory
    entry is not what the ledger holds; attempt numbering and phase follow the
    stored one, E2E 48923547627: memory attempt 2, stored attempt 1, every
    later write refused "may not follow"). One fact of `mem` is kept: the V1
    its process published and the stored entry never recorded (V1 is sent
    before the tick's write; a stored `demoting` entry has none), for the same
    old master pod only — the takeover's classification (`oldAtV1`) needs it,
    and `reHandoverAfter` lets the next attempt fill it in. -/
def rebaseOnStored (s mem : Entry) : Entry :=
  if s.v1.isNone && mem.v1.isSome && s.oldMaster == mem.oldMaster && (s.oldUid == mem.oldUid || adoptsOldUid s mem)
      && s.v2.isNone && s.vBack.isNone && s.phase != .done && s.phase != .aborted then
    { s with v1 := mem.v1 }
  else s

/-- Does a failed CAS say that the stored ledger is not what the in-memory
    entry was derived from? The check refused the entry (`casAllowed`: "the
    stored entry ..." / "the stored phase ..."), or the patch's `test` ops
    failed (the object's generation or its `status.handovers` moved on: the
    API answers "the request is invalid"). A timeout, an unreachable API or
    any other failure says nothing about the stored ledger: the entry stays as
    it is and the write is retried. -/
def refusalMeansStale (err : String) : Bool :=
  err.startsWith "handover CAS refused" &&
    ((err.splitOn "the stored ").length > 1 || (err.splitOn "request is invalid").length > 1
      || (err.splitOn "rejected our request").length > 1)

/-- The ledger `mem` (in memory) becomes after a refused write of `x`: the
    stored entry of `x`'s partition (rebased) replaces the in-memory one; a
    partition the ledger does not hold keeps its entry. -/
def rebaseLedger (stored mem : Ledger) (x : Entry) : Ledger :=
  match Handover.find? stored x.partition with
  | none => mem
  | some s => Handover.upsert mem (rebaseOnStored s x)

/-- May `x` (written by the leader of `epoch`) replace what is stored? A
    stored entry written by a newer leader refuses, whichever handover it
    is. The same handover (old pod and attempt) may only move its phase
    forward; another one only start after the stored one is over
    (`startsAfter`). Nothing stored for the partition: allowed. -/
def casAllowed (stored : Ledger) (x : Entry) (epoch : Nat) : Except String Unit :=
  match Handover.find? stored x.partition with
  | none => .ok ()
  | some s =>
    if s.leaderEpoch > epoch then
      .error s!"the stored entry was written by a newer leader (epoch {s.leaderEpoch} > {epoch})"
    else if s.gen > x.gen then
      -- the window protocol's generation (docs/design-handover-window-100ms.md,
      -- P1-1): a stored entry of a newer generation is never overwritten by an
      -- older one, whatever the lease says
      .error s!"the stored entry runs under a newer leader generation ({s.gen} > {x.gen})"
    else if (s.oldUid != x.oldUid && !adoptsOldUid s x) || s.attempt != x.attempt then
      if startsAfter s x || reHandoverAfter s x then .ok ()
      else .error s!"the stored entry is another handover (old pod {s.oldUid}, attempt {s.attempt}, {s.phase}) that {x.oldUid}/attempt {x.attempt} may not follow"
    else if !canAdvance s.phase x.phase then
      .error s!"the stored phase {s.phase} is ahead of {x.phase}"
    else .ok ()

-- ═══════════════════════════════════════════════════════════════════════
-- the prepared replicas' readings (addendum 3 §2)
-- ═══════════════════════════════════════════════════════════════════════

/-- One prepared replica read fresh this tick (`none` = not readable). -/
structure Reading where
  binding : Option String := none
  /-- `history_pending` ("-" = none) -/
  pending : Option String := none
  epoch : Option String := none
  masterId : Option String := none
  version : Option Nat := none
  deriving Repr, BEq

/-- The `from` epoch of a pending record of `hid` (`v1 <role> <hid> <partition>
    <successor> <from> <to> …`); `none` = no pending, or another handover's. -/
def pendingFrom (pending hid : String) : Option String :=
  match (pending.splitOn " ").filter (· != "") with
  | "v1" :: _ :: h :: _ :: _ :: fromEpoch :: _ => if h == hid then some fromEpoch else none
  | _ => none

/-- The version a pending record of `hid` is armed for (`history arm`; 0 = not
    armed): the 12th item of `v1 <role> <hid> <partition> <successor> <from>
    <to> <seq> <master_id> <deadline> <incarnation> <armed> …`. `none` = no
    pending, or another handover's. -/
def pendingArmedVersion (pending hid : String) : Option Nat :=
  match (pending.splitOn " ").filter (· != "") with
  | "v1" :: _ :: h :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: _ :: a :: _ => if h == hid then a.toNat? else none
  | _ => none

/-- What the successor's own reading says about the promoting map it was armed
    for (`armedDelivery`). -/
inductive ArmedDelivery
  /-- it holds its pending of this handover, armed for that version, and its
      map is exactly that version: the map reached it and its commit is under
      way (flared commits on the exact armed version only) -/
  | applied
  /-- no pending record: it committed (a commit removes the record; flared then
      refuses any arm with `refused:no_pending`), or the record expired. Never
      read as unsent: re-arming or sending again would only turn a commit that
      happened into an ordinary promotion -/
  | committed
  /-- it still holds its pending but is not armed for that version, or its map
      is below it, or ABOVE it: the armed map never reached it, or a newer map
      did, on which `history_on_map` never commits (exact version only), so the
      pending stays until it is armed for a version that reaches it -/
  | undelivered
  /-- unreadable, or the pending is another handover's -/
  | unknown
  deriving Repr, BEq

def armedDelivery (hid : String) (armedV : Nat) (r : Reading) : ArmedDelivery :=
  match r.pending, r.version with
  | none, _ => .unknown
  | some "-", _ => .committed
  | some p, some v =>
    if (pendingFrom p hid).isNone then .unknown
    else if v == armedV && pendingArmedVersion p hid == some armedV then .applied
    else .undelivered
  | some _, none => .unknown

/-- The promoting map a successor was armed for counts as SENT when it went
    out (`started`) and either every pod confirmed it (`confirmed`) or, when
    that broadcast was not confirmed (a delivery to the successor failed or was
    delayed, and the live map may have moved on), the successor's own reading
    does not say it missed it. Only `undelivered` reopens the send; an
    already-committed or unreadable successor is left as it is. -/
def armedSendDelivered (hid : String) (armedV : Nat) (started confirmed : List Nat)
    (reading : Option Reading) : Bool :=
  if !started.contains armedV then false
  else if confirmed.contains armedV then true
  else match reading with
    | some r => armedDelivery hid armedV r != .undelivered
    | none => true

/-- The targeted V2 send to the prepared replicas carried V2 itself: a send
    started since `before` (the count of sends started) whose version, the
    newest finished one, is the V2 the replicas were armed for. A send of
    another version (the live map moved before it started) went out but does
    not commit them: it is as unsent as a skipped one. -/
def targetedCarried (v2 before after : Nat) (latest : Option (Nat × Bool)) : Bool :=
  after != before && latest.map (·.1) == some v2

/-- Counted as committed only when ALL hold: the binding is the recorded one,
    no pending, epoch = toEpoch, master_id = the entry's, and the map version
    is at least V2. -/
def Reading.committed (e : Entry) (recorded : String) (v2 : Nat) (r : Reading) : Bool :=
  r.binding == some recorded && r.pending == some "-" && r.epoch == some e.toEpoch
    && r.masterId == some e.contMasterId && (match r.version with | some v => v >= v2 | none => false)

/-- Read fresh, same binding, and still holding its pending of this handover
    with the epoch it had (the commit did not happen). -/
def Reading.stillPending (e : Entry) (recorded : String) (r : Reading) : Bool :=
  r.binding == some recorded &&
    match r.pending with
    | some p => (pendingFrom p e.hid).isSome && r.epoch == pendingFrom p e.hid
    | none => false

/-- The prepared replicas confirmed committed (needs V2 recorded). -/
def committedKeys (e : Entry) (rs : List (String × Reading)) : List String :=
  match e.v2 with
  | none => []
  | some v2 => e.prepared.filterMap fun (k, b) =>
      match rs.lookup k with
      | some r => if r.committed e b v2 then some k else none
      | none => none

/-- The entry with the replicas these readings confirm committed added (the
    same predicate as `committedKeys`: binding, no pending, epoch, master_id,
    map version ≥ V2). Used by the poll right after the targeted send. -/
def confirmCommitted (e : Entry) (rs : List (String × Reading)) : Entry :=
  { e with committed := (e.committed ++ committedKeys e rs).eraseDups }

/-- Every prepared replica (at least one) is recorded committed: the step of
    committingReplicas that goes on to promoting. -/
def allCommitted (e : Entry) : Bool :=
  !e.prepared.isEmpty && e.prepared.all fun (k, _) => e.committed.contains k

/-- EVERY prepared replica was read fresh, bound the same, and still pending
    (an unreadable replica is never zero). -/
def zeroProven (e : Entry) (rs : List (String × Reading)) : Bool :=
  !e.prepared.isEmpty && e.prepared.all fun (k, b) =>
    match rs.lookup k with
    | some r => r.stillPending e b
    | none => false

/-- The pod UID and boot id of two bindings (`uid|boot|copy`) are the same:
    the same process, so its pending can be discarded. -/
def sameProcess (recorded now : String) : Bool :=
  match recorded.splitOn "|", now.splitOn "|" with
  | [u1, b1, _], [u2, b2, _] => u1 == u2 && b1 == b2
  | _, _ => false

/-- Before V2 goes out: a prepared replica whose binding now differs (another
    pod, process or copy) or is unreadable is dropped from `prepared` (and
    `committed`); with a same-process one named for a `history discard`.
    Nothing left = the successor alone continues (its own prepare stands):
    before V2 the entry stays in `committingReplicas` with its handover id
    (V2 is committed, no replica is sent it); after V2 it is promoting with
    the handover id kept. -/
def dropChanged (e : Entry) (now : List (String × Option String)) : Entry × List (String × Bool) :=
  let cur := fun k => (now.lookup k).getD none
  let bad := e.prepared.filter fun (k, b) => cur k != some b
  if bad.isEmpty then (e, [])
  else
    let good := e.prepared.filter fun (k, b) => cur k == some b
    let dropped := bad.map fun (k, b) => (k, (cur k).any (sameProcess b))
    let e' := { e with prepared := good, committed := e.committed.filter fun k => good.any (·.1 == k) }
    if good.isEmpty then
      (if e.v2.isNone then
        ({ e' with reason := "no prepared replica kept its pod, process and copy: the successor continues alone, they rebuild" }, dropped)
      else
        ({ e' with phase := .promoting, fullSent := false,
                   reason := "no prepared replica kept its pod, process and copy: they rebuild" }, dropped))
    else (e', dropped)

/-- Drop `bad` replicas whose arm failed from `prepared` / `committed`
    (nothing else is recorded). No prepared replica left = no continuation:
    promoting with the handover id kept (V2 is already out) and `fullSent`
    false, so the promoting step arms and sends to the successor. -/
def dropPrepared (e : Entry) (bad : List String) : Entry :=
  let good := e.prepared.filter fun (k, _) => !bad.contains k
  let e' := { e with prepared := good, committed := e.committed.filter fun k => good.any (·.1 == k) }
  if good.isEmpty then
    { e' with phase := .promoting, fullSent := false,
              reason := "no prepared replica could be armed for V2: they rebuild" }
  else e'

-- ═══════════════════════════════════════════════════════════════════════
-- the V2 publication gate (addendum 11, ordering hole)
-- ═══════════════════════════════════════════════════════════════════════

/-- A replacement after the successor's kubelet-confirmed stop whose own map (V3)
    is not committed yet: the entry is `promoting` with `fencedOut` set and no V2
    (`replaceSuccessor` clears it; `recordSent` sets it when V3 commits). The live
    map still holds the V2 that names the stopped successor as master. Leaving
    `committingReplicas` must not release it: a refused promotion gate (HALTED)
    or a retained send would otherwise carry that map to every pod, and the
    StatefulSet's new pod of the stopped successor takes it as master (815fb2b2
    A3b). Nothing but the replacement's own commit (then `v2` is set) moves it. -/
def replacementUncommitted (e : Entry) : Bool :=
  e.phase == .promoting && !e.fencedOut.isEmpty && e.v2.isNone

/-- While an entry is in `committingReplicas` (V2 recorded or about to be,
    `fullSent` false) the live map holds V2 and only the prepared replicas,
    armed for it, may be sent it.
    A replacement whose V3 is not committed holds it too (`replacementUncommitted`). -/
def holdsV2 (e : Entry) : Bool :=
  e.phase == .committingReplicas || replacementUncommitted e


/-- A pending history intent (`oldPart`, `oldTarget`) is superseded by the promotion of
    `k` in partition `part` only when that promotion is the replacement of exactly its
    target: the ledger holds a `promoting` entry of `part` whose successor is `k` and
    whose `fencedOut` is the target, or this tick's own replacement commit
    (`tick`: successor, partition, fencedOut — not yet in the ledger) says the same.
    Another partition's replacement, another successor's, or another intent's target
    never supersedes it (reviewer of f0f0993e). -/
def intentSuperseded (ledger : List Entry) (tick : List (String × Nat × String))
    (part : Nat) (k : String) (oldPart : Nat) (oldTarget : String) : Bool :=
  oldPart == part
    && (ledger.any (fun e => e.partition == part && e.phase == .promoting && e.successor == k
          && !e.fencedOut.isEmpty && e.fencedOut == oldTarget)
        || tick.any fun (s, tp, f) => s == k && tp == part && !f.isEmpty && f == oldTarget)

/-- What a publish of the live map may do: everything (`all`), only the
    listed node keys (`only`), or nothing (`skip`, kept pending). -/
inductive Gate
  | all
  | only (keys : List String)
  | skip
  deriving Repr, BEq

/-- The entry's V2 is named by the ledger the operator KNOWS it wrote (`durable`:
    every confirmed status write and the ledger read at load): the same
    partition, attempt and V2. An unconfirmed write (refused, timed out, or
    performed with the answer lost) is not in it. -/
def durableNamesV2 (durable : List Entry) (x : Entry) : Bool :=
  x.v2.isSome && durable.any fun d => d.partition == x.partition && d.attempt == x.attempt && d.v2 == x.v2
    -- the same V2 INTENT: the digest of the payload and the participants it was committed for
    -- (a record without a digest, from an older operator, names the version alone)
    && match d.intent, x.intent with
      | some di, some xi => WindowApi.namesIntent di xi
      | _, _ => true

/-- The in-memory entries (the ones the live map was committed for) that name
    a V2 the durable ledger does not: the live map may hold a version no
    ledger names (the V2 commit is in memory before the write that records it,
    and that write, then the tick's own persist, may both fail). While there is
    one, no publish of the live map and no persist of it goes out. The 100 ms
    window's entries (`gen > 0`) are not asked: their records are on the nodes. -/
def v2Unrecorded (mem durable : List Entry) : List Entry :=
  -- (a window entry, `gen > 0`, is written after its V2 publish by design: the
  -- node-side records and the intent decided before the window carry a restart)
  mem.filter fun e => e.gen == 0 && e.v2.isSome && !durableNamesV2 durable e

/-- Does the tick-end status write carry anything the ledger needs? Not when
    the only entries that differ from the tick's start are `preparing` ones
    (and none was dropped): (P-A) `preparing` is never written — the ledger
    stays `demoting` through the drain and the prepare, the stored entry is
    what a restart prepares again from (idempotent per hid), and the in-memory
    entry carries the next tick. A prepare that decided nothing (a lagging
    barrier, an unconfirmed read) leaves exactly that, and the write is ~650 ms
    inside the master-less window (49554220651). Every other change, a dropped
    entry and a dirty ledger (an earlier write that was not confirmed) still
    write. -/
def tickEndWriteNeeded (before out : Ledger) (dirty : Bool) : Bool :=
  dirty
    || out.entries.any (fun x => x.phase != .preparing && !before.entries.contains x)
    || before.entries.any (fun y => !out.entries.any (·.partition == y.partition))

/-- The gate decision for a publish. `keys` = the targets it asks for
    (`none` = the whole fleet). Without a held entry a publish is as before.
    With one: a fleet-wide publish is skipped; a targeted one keeps only the
    prepared replicas of the held entries (never the successor or any other
    pod). `known` false (the ledger was never read) fails closed. An entry
    that names a V2 the durable ledger does not (`unrecorded`) holds EVERY
    publish: nothing leaves before the ledger names the version. -/
def publishGate (known : Bool) (ents : List Entry) (keys : Option (List String))
    (unrecorded : List Entry := []) : Gate :=
  if !unrecorded.isEmpty then .skip else
  let held := ents.filter holdsV2
  if known && held.isEmpty then
    match keys with
    | none => .all
    | some ks => .only ks
  else
    match keys with
    | none => .skip
    | some ks =>
      if !known then .skip
      else .only (ks.filter fun k => held.any fun e => e.prepared.any (·.1 == k))

/-- (B) The status write of a continuation's `promoting` entry (V2 recorded)
    is made AFTER its V2 full publish, not before it, and so is the tick's own
    persist: only for the entry whose V2 the ledger already names (the write of
    `committingReplicas` + V2, which precedes the targeted send, the arm of the
    successor and every publish) — and never before it. A restart in between
    finds that entry in `committingReplicas` with the same V2, which `step`
    takes to `promoting` + `.send` once the replicas read committed, re-arming
    and re-publishing the version the ledger names. -/
def writeAfterV2Publish (contOn : Bool) (act : Action) (x : Entry) (durable : List Entry) : Bool :=
  contOn && act == .send && x.gen == 0 && x.phase == .promoting && !x.hid.isEmpty && !x.fullSent
    && durableNamesV2 durable x

/-- The promoting full send of a continuation re-publishes the version the ledger
    names (`v2`) while the live map is still at it: the arm of the successor and
    the publish are for exactly that version (the same V2 after a restart, whose
    live map is the persisted V2). Any other live version is the existing
    version-advance path (`liveV + 1`), as before. -/
def fixedVersion (contFull : Bool) (v2 : Option Nat) (liveV : Nat) : Option Nat :=
  if contFull then
    match v2 with
    | some x => if liveV == x then some x else none
    | none => none
  else none

/-- `fixedVersion` for an entry that names its V2 INTENT: the recorded V2 is
    resent only while the live map is at its version AND has its payload digest
    (`WindowApi.resendMatches`). A live map at that version with another payload
    is not that V2: nothing is resent for it (the version-advance path, which
    writes before it publishes). A record without a digest is the version alone. -/
def fixedVersionIntent (contFull : Bool) (e : Entry) (liveV : Nat) (liveDigest : String) : Option Nat :=
  match e.intent with
  | some i => if contFull && WindowApi.resendMatches i liveV liveDigest then some i.version else none
  | none => none

/-- (E, P-A) The handover id a prepare of this attempt used: derived from the
    entry's partition, attempt and demote time (`demotedMs` is set by the step
    that sends V1 and is written with it), so it needs no ledger field. -/
def derivedHid (e : Entry) : String :=
  HistoryContinuation.handoverId e.partition e.attempt e.demotedMs

/-- (E, P-A) An entry after V1 that ends without a V2 any replica committed: a
    rollback or an abort. The records a prepare may have left on the successor
    and the replicas under the derived handover id are discarded (the ledger
    holds no `preparing` entry or hid to name them). The window sequence
    (`gen > 0`) discards under its own generation. -/
def derivedDiscardDue (contOn : Bool) (e : Entry) : Bool :=
  contOn && e.gen == 0 && e.v1.isSome && e.committed.isEmpty
    && (e.phase == .aborted || e.phase == .rollingBack)

/-- The pod keys a derived discard goes to: every flared pod of the pass's list
    that is not the old master (the operator does not know which replica was
    sent `prepare`), plus the entry's own successor and prepared replicas. -/
def derivedDiscardTargets (e : Entry) (podKeys : List String) : List String :=
  ((e.successor :: e.prepared.map (·.1)) ++ podKeys).eraseDups.filter (· != e.oldMaster)

/-- (E, P-A) The next attempt of a partition (`prev` was aborted after V1) does
    not start before the previous attempt's derived handover id is discarded
    on every pod of the list, or the pending record's own deadline (flared
    drops it by itself) has passed: a stale pending never meets the next
    attempt's `promote_prepare` as `another_pending`. -/
def nextAttemptMayStart (cfg : Config) (prev : Entry) (discardConfirmed : Bool) (nowMs : Nat) : Bool :=
  !cfg.continuation || prev.v1.isNone || prev.gen != 0 || discardConfirmed
    || nowMs >= prev.demotedMs + cfg.handoverMs + cfg.pendingGraceMs

/-- (E, P-A) An entry started again after its demote (`restartAfterDemote` resets
    the fields the derived handover id is made of) is reset only when the
    discard of the old attempt's id is confirmed, or its deadline passed. -/
def mayRestartAfterDemote (cfg : Config) (e : Entry) (discardConfirmed : Bool) (nowMs : Nat) : Bool :=
  discardConfirmed || nowMs >= e.demotedMs + cfg.handoverMs + cfg.pendingGraceMs

-- ═══════════════════════════════════════════════════════════════════════
-- the successor hold (review decision, option B)
-- ═══════════════════════════════════════════════════════════════════════

/-- The successor's own reading confirms it APPLIED the version it is armed
    for: its pending record is of this handover, armed for a version above 0,
    and its map is exactly that version (`armedDelivery` = `.applied`, with the
    armed version taken from the record itself). The only confirmation there
    is: no broadcast's reply, no other pod's reading. -/
def appliedArmed (hid : String) (r : Reading) : Bool :=
  match r.pending, r.version with
  | some p, some v =>
    (pendingFrom p hid).isSome
      && (match pendingArmedVersion p hid with | some a => a > 0 && a == v | none => false)
  | _, _ => false

/-- The successor's pending record of this handover is armed for exactly
    `version`: a send of that version is the armed send. -/
def armedForVersion (hid : String) (r : Reading) (version : Nat) : Bool :=
  match r.pending with
  | some p => version > 0 && (pendingFrom p hid).isSome && pendingArmedVersion p hid == some version
  | none => false

/-- When flared drops the pending record by itself (the pending grace past the
    handover's own deadline, the same instant `Handover.step` reads as "the
    continuation expired"). From then on there is nothing left to protect. -/
def holdExpiresAt (cfg : Config) (e : Entry) : Nat := e.demotedMs + cfg.handoverMs + cfg.pendingGraceMs

/-- The entry's successor is HELD: a continuation in `promoting` with V2
    recorded whose promoting full send is not yet recorded sent (the arm may
    already be on the successor, the ledger not yet written: a restart there
    must not open it) or whose successor was armed; until the pending record
    expires. Everything here is persisted state (`status.handovers`:
    phase, hid, v2, fullSent, successorArmed, demotedMs): a restart or a
    leader change derives the same hold. -/
def holdSuccessor (cfg : Config) (nowMs : Nat) (e : Entry) : Bool :=
  e.phase == .promoting && !e.hid.isEmpty && e.v2.isSome
    && (e.successorArmed || !e.fullSent) && nowMs < holdExpiresAt cfg e

/-- Why a send of `version` may or may not reach an entry's successor. -/
inductive HoldVerdict
  /-- no hold: another phase (completed, aborted, rolled back, committing, …),
      no continuation, or no armed/unsent promoting send -/
  | notHeld
  /-- the pending record expired (flared dropped it): nothing left to protect;
      the existing expiry rule of `Handover.step` applies -/
  | expired
  /-- the handover's own promoting send of exactly this version (the full send
      just armed for it, or the ordinary promotion after a refused arm) -/
  | ownSend
  /-- the successor's own reading says this version is the one it is armed for -/
  | armedVersion
  /-- the successor's own reading says it applied the version it was armed
      for: released -/
  | applied
  /-- the successor's own reading has no pending record any more: it
      committed (flared removes the record on the commit of the armed
      version) or the record expired. Nothing is left that a newer map could
      turn into an ordinary promotion: released (48543787294 test 6 kept the
      committed successor held until done) -/
  | committed
  /-- withheld: another version, or no reading (unreadable fails closed) -/
  | held
  deriving Repr, BEq

/-- The verdict for one entry and one send of `version`. `own` = the handover
    is itself sending this version to this successor now; `reading` = the
    successor's own fresh reading (`none` = not readable). -/
def holdVerdict (cfg : Config) (nowMs : Nat) (e : Entry) (own : Bool) (version : Nat)
    (reading : Option Reading) : HoldVerdict :=
  if e.phase != .promoting || e.hid.isEmpty || e.v2.isNone || !(e.successorArmed || !e.fullSent) then .notHeld
  else if nowMs >= holdExpiresAt cfg e then .expired
  else if own then .ownSend
  else match reading with
    | some r =>
      if appliedArmed e.hid r then .applied
      else if r.pending == some "-" then .committed
      else if armedForVersion e.hid r version then .armedVersion
      else .held
    | none => .held

/-- The successors whose reading a send of `version` needs: held entries'
    successors that are not sent their own version by the handover. -/
def holdReadKeys (cfg : Config) (nowMs : Nat) (ents : List Entry) (own : List (String × Nat))
    (version : Nat) : List String :=
  (ents.filter fun e => holdSuccessor cfg nowMs e && !own.contains (e.successor, version)).map (·.successor)

/-- The successors a send of `version` leaves out. -/
def heldSuccessors (cfg : Config) (nowMs : Nat) (ents : List Entry) (own : List (String × Nat))
    (readings : List (String × Reading)) (version : Nat) : List String :=
  (ents.filterMap fun e =>
    if holdVerdict cfg nowMs e (own.contains (e.successor, version)) version (readings.lookup e.successor) == .held
    then some e.successor else none).eraseDups

/-- The targets of a send of `version` among `all` (node keys): everyone but the
    held successors. -/
def sendTargets (cfg : Config) (nowMs : Nat) (ents : List Entry) (own : List (String × Nat))
    (readings : List (String × Reading)) (version : Nat) (all : List String) : List String :=
  let held := heldSuccessors cfg nowMs ents own readings version
  all.filter fun k => !held.contains k

/-- The successors held by persisted state alone (no reading: a superset of
    what a send leaves out, since a reading can only release). Used where no
    send is made: the pass's re-send triggers. -/
def holdKeysPersisted (cfg : Config) (nowMs : Nat) (ents : List Entry) : List String :=
  (ents.filter (holdSuccessor cfg nowMs)).map (·.successor)

-- ═══════════════════════════════════════════════════════════════════════
-- flared commands and replies
-- ═══════════════════════════════════════════════════════════════════════

/-- A value that may be put on a flared command line as it is. -/
def safeArg (s : String) : Bool :=
  !s.isEmpty && s.all fun c => c.isAlphanum || "-_.:/+=@,".contains c

def promotePrepareCmd (hid : String) (partition : Nat) (successor : String) (deadlineMs : Nat) : String :=
  s!"history promote_prepare {hid} {partition} {successor} {deadlineMs}"

/-- F1 (docs/design-wal-standby-chain.md §6): what the operator read of the
    old master after V1 (the fence): its last sequence L, its process (boot
    id), its physical copy (incarnation) and lineage (master_id). -/
structure FenceReading where
  lastLsn : Nat
  boot : Nat
  incarnation : String
  masterId : String
  deriving BEq, Repr

/-- The old master is fenced at L only when two readings agree on every
    field: nothing was written, restarted or replaced between them. A missing
    reading never fences. -/
def fenceStable (a b : Option FenceReading) : Option FenceReading :=
  match a, b with
  | some x, some y => if x == y then some x else none
  | _, _ => none

/-- `promote_prepare` with the old master's fence evidence (all or nothing:
    L, the old master's master_id and incarnation, the lease's generation).
    `none` when anything is missing, unsafe to send, or the lease generation is
    0: the successor is then prepared without it (the replicas still
    continue; an external follower rebuilds). -/
def promotePrepareCmdFenced (hid : String) (partition : Nat) (successor : String) (deadlineMs : Nat)
    (fence : Option FenceReading) (leaderEpoch : Nat) : Option String :=
  match fence with
  | some f =>
    if f.lastLsn == 0 || leaderEpoch == 0 || !safeArg f.masterId || !safeArg f.incarnation then none
    else some s!"{promotePrepareCmd hid partition successor deadlineMs} {f.lastLsn} {f.masterId} {f.incarnation} {leaderEpoch}"
  | none => none

def prepareCmd (hid : String) (partition : Nat) (successor fromEpoch toEpoch : String) (seq : Nat)
    (masterId : String) (deadlineMs : Nat) (incarnation : String) : String :=
  s!"history prepare {hid} {partition} {successor} {fromEpoch} {toEpoch} {seq} {masterId} {deadlineMs} {incarnation}"

def discardCmd (hid : String) : String := s!"history discard {hid}"

/-- Addendum 11: binds the pending record to the exact V2 map before it is
    sent (replicas commit only on that version). -/
def armCmd (hid : String) (version : Nat) : String := s!"history arm {hid} {version}"

/-- An arm that took (`armed`) or had already (`already`); anything else
    (refused / failed / no reply) did not. -/
def armOk (r : Option String) : Bool := r == some "armed" || r == some "already"

def releaseCmd (hid : String) : String := s!"wal_pin release {hid}"

/-- The value of `STAT key value` in a reply (the rest of the line). -/
def statLine (out key : String) : Option String :=
  (out.splitOn "\n").findSome? fun l =>
    let t := (l.replace "\r" "").trim
    if t.startsWith s!"STAT {key} " then some ((t.drop s!"STAT {key} ".length).trim) else none

/-- `prepared` / `already` (or what flared refused with); `none` = no such
    line (an incomplete or foreign reply). -/
def historyResult (out : String) : Option String := statLine out "history_result"

def resultOk (r : Option String) : Bool := r == some "prepared" || r == some "already"

/-- The successor's reply to `promote_prepare`: E', S and master_id; only a
    `prepared` / `already` reply with all three is taken. -/
def parsePromote (out : String) : Option (String × Nat × String) :=
  if !resultOk (historyResult out) then none
  else match statLine out "history_to_epoch", (statLine out "history_seq").bind (·.toNat?), statLine out "history_master_id" with
    | some e, some s, some m => if e.isEmpty || m.isEmpty then none else some (e, s, m)
    | _, _, _ => none

/-- The pending's deadline on flared's wall clock: the handover's remaining
    time (operator monotonic clock) from now. -/
def wallDeadline (wallNow nowMono deadlineMono : Nat) : Nat :=
  wallNow + (deadlineMono - nowMono)

-- ═══════════════════════════════════════════════════════════════════════
-- the WAL pin release after `done`
-- ═══════════════════════════════════════════════════════════════════════

/-- A finished continuation whose new master still holds the WAL pin: kept in
    memory until every prepared replica's cursor passed S (then `wal_pin
    release <hid>`), or until `untilMs` (flared's own deadline and floor
    release it anyway). -/
structure ReleaseDue where
  hid : String
  master : String
  seq : Nat
  prepared : List String
  untilMs : Nat
  deriving Repr, BEq

/-- How long a prepared (pending) history outlives the handover's own
    deadline before flared drops it by itself. The pending deadline is only
    the safety net for a handover that was abandoned; it must not expire
    while the V2 the record is armed for is still on its way (42128038045:
    the replica's record was dropped 0.8 s before V2 arrived, the
    successor's before its arm, both by the handover's 10 s budget). A
    commit after the operator gave up is still safe: it happens only on the
    exact armed map. -/
def pendingGraceMs : Nat := 30000

-- ═══════════════════════════════════════════════════════════════════════
-- SUCCESSOR PREWARM (docs/switch-latency-analysis.md, improvement 2)
-- ═══════════════════════════════════════════════════════════════════════

/-- How long a planned handover waits, before V1, for the successor's page
    cache to be warmed (flared `prewarm`). On expiry the handover goes on
    with the successor as warm as it got: the window never grows by it. -/
def prewarmBoundMs : Nat := 60000

/-- flared's own deadline of the run: the wait's bound, so a run the operator
    stopped following ends by itself at the same time. Budget 0 = flared's
    default (the block cache size, capped by free memory); the rate is flared's
    default (50 MB/s). -/
def prewarmCmd : String := s!"prewarm start 0 {prewarmBoundMs}"
def prewarmStatusCmd : String := "prewarm status"
def prewarmCancelCmd : String := "prewarm cancel"

/-- `idle` / `running` / `done` / `aborted`; none = no such line (an old
    flared that answers `ERROR`, an unreadable reply). -/
def prewarmState (out : String) : Option String := statLine out "prewarm_state"

/-- The run is over (done or aborted: either way flared reads nothing more). -/
def prewarmFinished (state : Option String) : Bool := state == some "done" || state == some "aborted"

/-- One line for the handover log: what the run did (from a `prewarm status` / `cancel` reply). -/
def prewarmSummary (out : Option String) : String :=
  match out with
  | none => "no reply"
  | some o =>
    let g := fun (k : String) => (statLine o s!"prewarm_{k}").getD "?"
    s!"{g "state"}/{g "reason"}, read {g "bytes_read"} B, already cached {g "bytes_skipped_cached"} B, budget {g "bytes_budget"} B, files {g "files_done"}/{g "files_total"} ({g "files_missing"} gone), rate {g "rate_kbps"} KB/s, flared elapsed {g "elapsed_ms"} ms"

/-- What a prewarm that has ended achieved. `warmed`: it brought bytes into the page cache (bytes read > 0; an
    aborted run that read some is `warmed` too, with its stop reason in the label). `notWarmed reason`: it read
    NOTHING (bytes = 0), and `reason` says why: `budget`, `free-memory floor`, `memory unobservable`,
    `already cached`, `no files`, `files gone`, `stopped before reading (cancelled|deadline)`, `unsupported`,
    `refused (what flared answered)`, `no reply`. The operator log, the Event and the metric say
    "not warmed (reason)" for it, never "finished" as for a success. -/
inductive PrewarmOutcome
  | warmed (bytes : Nat) (stopped : Option String)
  | notWarmed (reason : String)
  deriving BEq, Repr

/-- A complete reply of a prewarm RPC: a stats-style reply ends with `END`; a refusal is ONE line `ERROR`,
    `SERVER_ERROR ...` or `CLIENT_ERROR ...` without `END` (E2E 49493473767: requiring `END` turned every refusal,
    `prewarm_memory` included, into "no reply"). -/
def prewarmReplyComplete (out : String) : Bool :=
  let lines := ((out.replace "\r" "").splitOn "\n").map (·.trim) |>.filter (· != "")
  lines.any (· == "END") ||
    (match lines.head? with
     | some l => l == "ERROR" || l.startsWith "ERROR " || l.startsWith "SERVER_ERROR " || l.startsWith "CLIENT_ERROR "
     | none => false)

/-- The reason of a refused `prewarm start` (`SERVER_ERROR prewarm_no_files`, `CLIENT_ERROR ...`, an old flared's
    `ERROR`) or of no reply at all. -/
def prewarmRefusal (out : Option String) : String :=
  match out with
  | none => "no reply"
  | some o =>
    let t := (o.replace "\r" "").trim
    let line := (t.splitOn "\n").headD ""
    if line == "ERROR" || line.startsWith "ERROR " then "refused (no prewarm command: older flared)"
    else if line.startsWith "SERVER_ERROR prewarm_no_files" then "no files"
    else if line.startsWith "SERVER_ERROR prewarm_memory_unknown" then "memory unobservable"
    else if line == "SERVER_ERROR prewarm_memory" then "free-memory floor"
    else if line.isEmpty then "no reply"
    else s!"refused ({line.take 80})"

/-- Classify the reply of `prewarm status` / `cancel` of an ENDED run (state done or aborted). A reply that is not
    an ended run's is `notWarmed` with what it is (`running`, `idle`, `no reply`): it is not a success. -/
def prewarmOutcome (out : Option String) : PrewarmOutcome :=
  match out with
  | none => .notWarmed "no reply"
  | some o =>
    let n := fun (k : String) => ((statLine o s!"prewarm_{k}").bind (·.toNat?)).getD 0
    let state := (prewarmState o).getD "?"
    let reason := (statLine o "prewarm_reason").getD "none"
    if state != "done" && state != "aborted" then
      if state == "?" then .notWarmed (prewarmRefusal out) else .notWarmed s!"not finished ({state})"
    else if n "bytes_read" > 0 then
      .warmed (n "bytes_read") (if state == "aborted" then some reason else none)
    else if reason == "budget" then .notWarmed "budget"
    else if reason == "memory" then .notWarmed "free-memory floor"
    else if reason == "memory_unknown" then .notWarmed "memory unobservable"
    else if reason == "unsupported" then .notWarmed "unsupported"
    else if reason == "cancelled" || reason == "deadline" then .notWarmed s!"stopped before reading ({reason})"
    else if n "files_total" == 0 then .notWarmed "no files"
    else if n "bytes_skipped_cached" > 0 then .notWarmed "already cached"
    else if n "files_missing" >= n "files_total" then .notWarmed "files gone"
    else .notWarmed s!"nothing read ({reason})"

/-- The metric label of an outcome: a bounded set, never free text. -/
def PrewarmOutcome.metricReason : PrewarmOutcome → String
  | .warmed _ _ => "warmed"
  | .notWarmed r =>
    if r == "budget" then "budget"
    else if r == "free-memory floor" then "memory_floor"
    else if r == "memory unobservable" then "memory_unknown"
    else if r == "already cached" then "already_cached"
    else if r == "no files" then "no_files"
    else if r == "files gone" then "files_gone"
    else if r.startsWith "refused" then "refused"
    else if r == "no reply" then "no_reply"
    else if r.startsWith "stopped" then "stopped"
    else "other"

/-- The log / Event line: `warmed N B` or `not warmed (reason)`. -/
def PrewarmOutcome.describe : PrewarmOutcome → String
  | .warmed b none => s!"warmed, {b} B read into the page cache"
  | .warmed b (some why) => s!"partly warmed, {b} B read, stopped: {why}"
  | .notWarmed r => s!"not warmed ({r}): nothing was read into the page cache"

/-- Nothing of the run reads any more: it finished, was stopped, or never ran. -/
def prewarmStopped (state : Option String) : Bool := prewarmFinished state || state == some "idle"

/-- How long, after `prewarm cancel`, the operator waits to observe the stop before V1 goes on anyway, and how
    often it asks. flared's cancel itself returns once the run has stopped (≤ 1.5 s), so this is the second
    line; the worker checks the flag before every read and its throttle sleep is cut short by the cancel. -/
def prewarmStopBoundMs : Nat := 2000
def prewarmStopPollMs : Nat := 100

inductive PrewarmStopStep
  | stopped   -- observed done / aborted / idle: V1 may go
  | poll      -- not observed yet, bound not reached: ask again
  | giveUp    -- bound passed without observing the stop: V1 goes on, logged and counted
  deriving Repr, BEq

/-- The decision after a `prewarm cancel`: V1 is not sent until the stop is observed or `boundMs` has passed
    since the cancel was sent (`waitedMs`). An unreadable reply is "not observed". -/
def prewarmStopStep (state : Option String) (waitedMs boundMs : Nat) : PrewarmStopStep :=
  if prewarmStopped state then .stopped
  else if waitedMs >= boundMs then .giveUp else .poll

/-- The longest a single prewarm RPC (`start`, and the `status` of the wait) may take: each is one `kubectl exec`,
    and without a deadline of its own it would run to the 30 s outer wall of `kubectl`. -/
def prewarmRpcCapMs : Nat := 3000

/-- The deadline of one prewarm RPC: the cap, and never more than what is left of the bound it belongs to
    (`remainingMs`). None = nothing is left: the RPC is not made. -/
def prewarmRpcDeadline (remainingMs capMs : Nat) : Option Nat :=
  if remainingMs == 0 then none else some (min capMs remainingMs)

/-- What the prewarm RPCs need of the world, so the stop phase can be run on a model: `rpc timeoutMs cmd` is
    one RPC to the successor that must return within `timeoutMs` (none = no answer in time / unreadable). -/
structure PrewarmEnv (m : Type → Type) where
  rpc : Nat → String → m (Option String)
  nowMs : m Nat
  sleepMs : Nat → m Unit

structure PrewarmStopResult where
  /-- the stop was observed within the bound -/
  stopped : Bool
  /-- the last reply that arrived within the bound -/
  last : Option String
  /-- ms from the cancel to the end of the phase -/
  waited : Nat
  deriving Repr

/-- The stop phase after a timed-out prewarm: `prewarm cancel`, then `prewarm status` every `pollMs`, until the
    stop is observed or `boundMs` has passed since the cancel was issued. EVERY RPC gets the time that is left of
    the bound as its deadline, so the whole phase ends within `boundMs` (the runner's budget includes the kill grace and the spawn/reap) even
    when the successor never answers; a reply that arrives after the bound is ignored; no answer within it is
    "stop not confirmed" (the caller logs and counts it, and V1 goes on). `fuel` only bounds the loop. -/
def prewarmStopPhase {m : Type → Type} [Monad m] (env : PrewarmEnv m) (boundMs pollMs : Nat)
    (fuel : Nat := 1000) : m PrewarmStopResult := do
  let t0 ← env.nowMs
  -- an answer counts only when it came back inside the bound
  let ask := fun (cmd : String) => do
    let now ← env.nowMs
    match prewarmRpcDeadline (boundMs - (now - t0)) boundMs with
    | none => pure none
    | some d =>
      let r ← env.rpc d cmd
      let now2 ← env.nowMs
      pure (if now2 - t0 > boundMs then none else r)
  let mut last : Option String := none
  let mut stopped := false
  let c ← ask prewarmCancelCmd
  if c.isSome then last := c
  stopped := prewarmStopped (c.bind prewarmState)
  let mut n := 0
  while !stopped && n < fuel do
    n := n + 1
    let waited := (← env.nowMs) - t0
    if waited >= boundMs then break
    env.sleepMs (min pollMs (boundMs - waited))
    let r ← ask prewarmStatusCmd
    if r.isSome then last := r
    stopped := prewarmStopped (r.bind prewarmState)
  let waited := (← env.nowMs) - t0
  pure { stopped := stopped, last := last, waited := waited }

inductive PrewarmStep
  | issue     -- send `prewarm start` to the successor now
  | wait      -- running: V1 is not sent yet
  | proceed   -- nothing to wait for: V1 may go
  deriving Repr, BEq

/-- What the handover does about the prewarm this tick.
    * only a PLANNED handover prewarms (`planned`: the ledger's entries — a
      failover has none and never reaches here), and only before V1
      (`phase = requested`): once the demote is out nothing waits for a cache;
    * the command is issued once (`issuedMs`), then waited for until the run
      is `finished` or `boundMs` has passed since it was issued;
    * a successor that cannot be asked (`unavailable`: no `prewarm` op, the
      reply unreadable, the switch off) proceeds at once. -/
def prewarmStep (planned : Bool) (phase : Handover.Phase) (unavailable : Bool)
    (issuedMs : Option Nat) (finished : Bool) (nowMs boundMs : Nat) : PrewarmStep :=
  if !planned || phase != .requested || unavailable then .proceed
  else match issuedMs with
    | none => .issue
    | some t0 => if finished || nowMs >= t0 + boundMs then .proceed else .wait

end FlareOperator.HandoverDrive

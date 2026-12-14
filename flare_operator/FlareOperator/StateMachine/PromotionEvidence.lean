/-
  Promotion by reason (decision 2026-10-08). On a pass where a promotion is
  possible, every live non-master candidate is read and classified:

  * `eligible`  — R3 says the copy is validated for its source, and that
                  source is the master the partition has NOW (a masterless
                  partition's R3 binding is stale: history-tracking 10);
  * `lagging`   — a healthy copy of the SAME history as the partition's last
                  master (recorded by the operator while that master was
                  readable), merely behind. Never a normal promotion; only the
                  masterless refill's logged last resort (NOT LOSS-FREE) may
                  seat it after the wait;
  * `legacy`    — a flared that explicitly predates R3: allowed only when the
                  map has it Active, its pod is Ready and it is not
                  reconstructing (it carries none of the newer markers, so
                  those are the only signals);
  * `empty`     — no data at all (a partition being initialised); the existing
                  empty-master guards decide;
  * `forbidden` — being rebuilt (Prepare with a copy in flight, a merging dump
                  left part-way), copy identity records disagree, quarantined,
                  R3 history re-validation against a present master or a
                  confirmed different history. Never promoted, not even after
                  the wait;
  * `unknown`   — unreadable, incomplete, or the reason cannot be told
                  (e.g. no recorded history of the last master). Held.

  The evidence is bound to the pod UID, the flared boot id and the copy id it
  was read from; the commit re-reads them and aborts when any changed.
-/

namespace FlareOperator.PromotionEvidence

inductive Class where
  | eligible
  | lagging
  | legacy
  | empty
  /-- the copy holds the continued history (master_id, E') of a PROVEN
      ordered handover (a committed replica replacing a stopped successor):
      not forbidden, not a normal or lagging promotion; only that handover's
      commit accepts it -/
  | continued
  | forbidden (why : String)
  | unknown (why : String)
  deriving Repr, BEq

def Class.label : Class → String
  | .eligible => "eligible"
  | .lagging => "lagging (same history)"
  | .legacy => "legacy"
  | .empty => "empty"
  | .continued => "continued (handover history)"
  | .forbidden w => s!"FORBIDDEN ({w})"
  | .unknown w => s!"unknown ({w})"

/-- What the commit may promote. `lagging` only through the last resort (the
    normal paths exclude it beforehand as unfit). -/
def Class.promotable : Class → Bool
  | .eligible | .lagging | .legacy | .empty => true
  | _ => false

/-- `forbidden` and `unknown`: the classes that hold a copy back. -/
def Class.refuses : Class → Bool
  | .forbidden _ | .unknown _ => true
  | _ => false

/-- A NORMAL promotion candidate (eligible / legacy / empty). Every other
    class is out of the normal paths: Main puts it with the unfit followers
    (excluded from failover, drain, proxy assignment and the refill's first
    tier; held by the refill while the ex-master is away), and only the
    refill's logged last resort may seat a `lagging` one. -/
def Class.normal : Class → Bool
  | .eligible | .legacy | .empty => true
  | _ => false

/-- The parsed stats of one candidate (`none` fields = not reported).
    A field that IS reported with a value outside its domain is listed in
    `invalid` (review 2026-10-08): an END line says the reply is complete,
    not that its contents are valid, and an invalid value is never read as
    an unreported one. -/
structure Stats where
  complete : Bool := false
  eligible : Option Nat := none
  sourceState : Option String := none
  identityConsistent : Option Nat := none
  quarantined : Option Nat := none
  copyPartial : Option Nat := none
  inFlight : Option Nat := none
  parked : Option Nat := none
  switchUnresolved : Option Nat := none
  corrupted : Option Nat := none
  readSourceReason : Option String := none
  /-- R3: the node key the copy was validated against (`repl_read_source`)
      and that validation's history (`repl_read_source_epoch`; "" = a legacy
      peer, lineage only) -/
  readSource : Option String := none
  readSourceEpoch : Option String := none
  followReason : Option String := none
  reconstruction : Option String := none
  masterId : Option String := none
  sourceEpoch : Option String := none
  rebuiltFromEpoch : Option String := none
  bootId : Option String := none
  copyId : Option String := none
  items : Option Nat := none
  /-- restore provenance: the partition / routing layout the copy's data
      belongs to (`rocksdb_partition_binding`, "-" = not bound) -/
  partitionBinding : Option String := none
  restoredUnverified : Option Nat := none
  /-- reported keys whose value is not valid for them -/
  invalid : List String := []
  /-- at least one key that a pre-R3 flared never reports is present -/
  newFormat : Bool := false
  deriving Repr

/-- CAPABILITY markers: keys only an R3 / copy-retention flared reports.
    History fields an older RocksDB flared already reported are NOT markers
    (review round 2: v0.1.0-rc56 reports rocksdb_master_id; rc65 also
    rocksdb_source_epoch and reconstruction_current_state) — a reply with only
    those is still the older format. -/
def newFormatKeys : List String :=
  ["repl_read_source_eligible", "repl_read_source_state", "rocksdb_copy_identity_consistent",
   "rocksdb_quarantined", "rocksdb_copy_partial", "rebuild_in_flight", "rebuild_parked",
   "rocksdb_copy_id", "rocksdb_rebuilt_from_epoch", "rocksdb_switch_unresolved"]

def parseStats (out : String) : Stats :=
  let lines := (out.splitOn "\n").map (fun l => (l.replace "\r" "").trim)
  let value := fun (k : String) => lines.findSome? fun l =>
    if l.startsWith s!"STAT {k} " then some (l.drop (s!"STAT {k} ").length)
    else if l == s!"STAT {k}" then some "" else none
  -- (parsed, reported-but-invalid)
  let flag := fun (k : String) => match value k with
    | none => ((none : Option Nat), false)
    | some v => if v == "0" then (some 0, false) else if v == "1" then (some 1, false) else (none, true)
  let nat := fun (k : String) => match value k with
    | none => ((none : Option Nat), false)
    | some v => match v.toNat? with
      | some n => (some n, false)
      | none => (none, true)
  let enum := fun (k : String) (allowed : List String) => match value k with
    | none => ((none : Option String), false)
    | some v => if allowed.contains v then (some v, false) else (none, true)
  let el := flag "repl_read_source_eligible"
  let ss := enum "repl_read_source_state" ["none", "eligible", "revalidating", "needs_rebuild"]
  let ic := flag "rocksdb_copy_identity_consistent"
  let qu := flag "rocksdb_quarantined"
  let cp := flag "rocksdb_copy_partial"
  let fl := flag "rebuild_in_flight"
  let pk := flag "rebuild_parked"
  let su := flag "rocksdb_switch_unresolved"
  let co := flag "rocksdb_corrupted"
  let rc := enum "reconstruction_current_state" ["none", "running", "succeeded", "failed", "aborted"]
  let it := nat "curr_items"
  let ru := flag "rocksdb_restored_unverified"
  let named := [("repl_read_source_eligible", el.2), ("repl_read_source_state", ss.2),
    ("rocksdb_copy_identity_consistent", ic.2), ("rocksdb_quarantined", qu.2), ("rocksdb_copy_partial", cp.2),
    ("rebuild_in_flight", fl.2), ("rebuild_parked", pk.2), ("rocksdb_switch_unresolved", su.2), ("rocksdb_corrupted", co.2), ("reconstruction_current_state", rc.2), ("curr_items", it.2), ("rocksdb_restored_unverified", ru.2)]
  { complete := lines.contains "END"
    eligible := el.1, sourceState := ss.1, identityConsistent := ic.1, quarantined := qu.1
    copyPartial := cp.1, inFlight := fl.1, parked := pk.1, switchUnresolved := su.1, corrupted := co.1, reconstruction := rc.1
    readSourceReason := value "repl_read_source_reason"
    readSource := (value "repl_read_source").filter (!·.isEmpty)
    readSourceEpoch := value "repl_read_source_epoch"
    followReason := value "repl_follow_last_reason"
    masterId := value "rocksdb_master_id"
    sourceEpoch := value "rocksdb_source_epoch"
    rebuiltFromEpoch := (value "rocksdb_rebuilt_from_epoch").filter (!·.isEmpty)
    bootId := value "reconstruction_boot_id"
    copyId := value "rocksdb_copy_id"
    items := it.1
    partitionBinding := value "rocksdb_partition_binding"
    restoredUnverified := ru.1
    invalid := named.filterMap fun (k, bad) => if bad then some k else none
    newFormat := newFormatKeys.any fun k => (value k).isSome }

/-- The history this copy holds: its rebuild evidence's epoch, else its own. -/
def Stats.copyEpoch (s : Stats) : Option String :=
  s.rebuiltFromEpoch.orElse fun _ => s.sourceEpoch

/-- An explicit pre-R3 flared: NONE of the newer keys. A reply carrying any
    of them is never downgraded to this. -/
def Stats.isLegacy (s : Stats) : Bool := !s.newFormat

/-- A backend without copy evidence (not RocksDB): R3 may be reported, but
    none of the copy-level capability keys are. -/
def Stats.noCopyEvidence (s : Stats) : Bool :=
  s.copyId.isNone && s.identityConsistent.isNone
    && s.quarantined.isNone && s.copyPartial.isNone && s.inFlight.isNone && s.parked.isNone && s.switchUnresolved.isNone

/-- A known forbidden marker, whatever the backend or format (checked before
    any compatibility rule). -/
def Stats.forbiddenMarker (s : Stats) (partitionHasMaster : Bool) : Option String :=
  if s.switchUnresolved == some 1 then some "a copy switch is unresolved (live copy not proven)"
  else if s.identityConsistent == some 0 then some "copy identity records disagree"
  else if s.quarantined == some 1 then some "the empty copy left by a quarantine"
  else if s.copyPartial == some 1 then some "a merging dump left the copy part-way"
  else if s.inFlight == some 1 then some "a copy is being rebuilt (transfer or switch in flight)"
  else if s.parked == some 1 then some "a rebuild is parked part-way (its copy was never completed)"
  else if s.reconstruction == some "running" then some "a reconstruction is running on it"
  else if s.corrupted == some 1 then some "the copy is flagged corrupted"
  else if s.sourceState == some "needs_rebuild" && partitionHasMaster then
    some "R3: confirmed different history against the present master"
  else if s.sourceState == some "revalidating" && partitionHasMaster then
    some "R3: history being re-validated against the present master"
  else none

/-- A slave's reply counts as a caught-up successor for the rolling stability
    check and the node guard (review of ba85535, P1): complete, valid, and
    idle by flared's own markers (no reconstruction running, no rebuild in
    flight or parked, no partial / quarantined / corrupted / unresolved copy,
    R3 not revalidating or needs_rebuild), and either R3 eligible or a
    pre-R3 flared that holds data (the promotion path's compatibility rule).
    Unreadable, incomplete, eligible 0 and empty do not count. -/
def successorIdle (reply : Option String) : Bool :=
  match reply with
  | none => false
  | some out =>
    let s := parseStats out
    s.complete && s.invalid.isEmpty && (s.forbiddenMarker true).isNone
      && (s.eligible == some 1 || (s.isLegacy && match s.items with | some n => n > 0 | none => false))

/-- What the operator knows besides the stats. -/
structure Observed where
  mapPrepare : Bool          -- the map has it in Prepare
  mapActive : Bool           -- the map has it Active
  podReady : Bool
  /-- a master is in the map for its partition now. Without one, an R3
      `eligible` reading is stale and never makes the copy `eligible`. -/
  partitionHasMaster : Bool
  /-- (master_id, source epoch) of the partition's last master, recorded while
      it was readable; `none` = not known (operator restarted, never read) -/
  lastMasterHistory : Option (String × String)
  /-- it is the partition's ex-master (lastMasterOf): its copy IS the last
      master's copy -/
  isLastMasterHolder : Bool := false
  /-- the partition binding the map would give it as the master of its
      partition (`bindingFor`); `none` = not checked -/
  expectedBinding : Option String := none
  /-- the node key of the partition's last master (the map's lastMasterOf,
      exactly one) when the partition is explicitly UNTRACKED (previous
      behaviour, decided): no history can be recorded for it; `none` = tracked,
      undecided, or no unique last master -/
  untrackedLastMaster : Option String := none
  /-- that last master (`untrackedLastMaster`) was READ EMPTY this pass, bound
      to its unchanged pod (Main's knownEmpty). `false` = not read, unreadable,
      data-bearing, or not checked (review of 0cf9d43) -/
  untrackedLastMasterReadEmpty : Bool := false
  /-- the copy is in its partition ONLY by the persisted attribution of a dead
      ex-slave (formerSlaveOf, decision 2026-10-16): rejoined Slave/Prepare,
      not the partition's ex-master, not re-synced since. Its belonging and
      its completeness must then be PROVEN by its own report
      (`Stats.attributedRejoinProof`); it is never a normal candidate. -/
  attributedRejoin : Bool := false
  /-- the (master_id, E') the PROVEN handover of this key continues (a
      committed replica replacing a stopped successor); `none` = no proven
      handover for it. Main sets it only for a proven handover's commit. -/
  continuedHistory : Option (String × String) := none
  /-- the partition's last master is CONFIRMED DEAD (`masterIncarnationGone`):
      its pod incarnation is gone, replaced or re-registered, or the map has it
      Down. A transient unreachability is never this. Set by Main for the
      partition of the candidate; false = alive, never seen, or not checked. -/
  masterDead : Bool := false
  /-- the partition has only an old master's Master/Down placeholder (an
      ordered handover that sent V1 and then ended without V1' because the
      old master's pod is terminating), and `HandoverDrive.placeholderDrainWhy`
      accepted THIS copy against it on this pass: the old master is reachable
      and no longer the master, and the copy's WAL cursor is its last sequence
      (same source epoch and master_id, nothing in flight). The one-map drain
      then takes it: `lagging` (its history is the recorded last master's)
      reads `eligible` (`classifyWithDrain`). Never set by anything else. -/
  drainProven : Bool := false

/-- An UNTRACKED partition with no master (user decision 2026-10-16, upgrade
    from rc56 on tmpfs, CI 38714646714): a copy whose R3 validation was against
    the partition's last master itself, a LEGACY peer (no history epoch), is a
    copy of that master's data — but its binding is stale (eligible or
    re-validating with no master to follow), so it is not proven current:
    `lagging` (the refill's held, logged last resort: seated only when the
    ex-master is READ empty or the wait expired, NOT LOSS-FREE). Everything
    else without a record stays `unknown`. -/
def Stats.legacyCopyOfUntrackedLastMaster (s : Stats) (o : Observed) : Bool :=
  !o.partitionHasMaster && o.lastMasterHistory.isNone && o.untrackedLastMaster.isSome
    && s.readSource == o.untrackedLastMaster && s.readSourceEpoch == some ""
    && (s.sourceState == some "eligible" || s.sourceState == some "revalidating")
    && o.mapActive && !o.mapPrepare && s.items.getD 0 != 0

/-- What R3 and the follow side reported for a copy that is not promotable
    (unknown / FORBIDDEN): the inputs of `classify`, so a held partition can be
    explained from the log (62dddf9 40981436327, rc56 upgrade 9: the copy was
    `unknown` after R3 needs_rebuild and the log kept no reading of why). -/
def Stats.r3Detail (s : Stats) : String :=
  s!"state={s.sourceState.getD "-"} source={s.readSource.getD "-"} sourceEpoch={s.readSourceEpoch.getD "-"} reason={s.readSourceReason.getD "-"} follow={s.followReason.getD "-"} copy={s.masterId.getD "-"}/{s.copyEpoch.getD "-"} items={s.items.getD 0}"

/-- `Stats.r3Detail` of a raw stats reply; "no reply" without one. -/
def r3DetailOf (reply : Option String) : String :=
  match reply with
  | some out => (parseStats out).r3Detail
  | none => "no reply"

/-- R3's reason names WHAT it compared the copy with: "history differs:
    copy E1, master K E2" or "lineage differs: copy X, master K Y".
    (kind, the copy's value, the compared master's key, its value). -/
def parseR3Reason (reason : String) : Option (String × String × String × String) :=
  let kind := if reason.startsWith "history differs: copy " then some "history"
    else if reason.startsWith "lineage differs: copy " then some "lineage" else none
  kind.bind fun k =>
    let rest := reason.drop (if k == "history" then "history differs: copy ".length else "lineage differs: copy ".length)
    match rest.splitOn ", master " with
    | [copyVal, masterPart] =>
      match (masterPart.trim.splitOn " ").filter (!·.isEmpty) with
      | [mkey, mval] => some (k, copyVal.trim, mkey, mval)
      | _ => none
    | _ => none

/-- Follow-side reasons that say the copy itself is not healthy (as opposed to
    "could not continue from this source"): never bypassed. -/
def unhealthyFollowReasons : List String := ["apply_error", "generations_unavailable", "no_position"]

/-- The same legacy copy after R3 re-validated it against the ex-master that
    came BACK with a new lineage (rc56 upgrade 9, ddf24f6 41103383413: the
    ex-master returned empty on tmpfs; ~2 s later the replica declared
    needs_rebuild "lineage differs: copy X, master <ex-master> Y"). The copy
    did not change: only its source did, so the declaration says nothing
    against the data it holds — `lagging`, with the same held last resort
    (seated only when the ex-master is READ empty or the wait expired, NOT
    LOSS-FREE). A needs_rebuild that compared it with any other node, or
    with a history (not a lineage), stays `unknown`. -/
def Stats.legacyCopyRebuiltAgainstReturnedLastMaster (s : Stats) (o : Observed) : Bool :=
  !o.partitionHasMaster && o.lastMasterHistory.isNone && o.untrackedLastMaster.isSome
    -- the ex-master it was compared with is EMPTY now (read this pass, its
    -- pod unchanged): not read, unreadable or data-bearing = unknown
    -- (review of 0cf9d43)
    && o.untrackedLastMasterReadEmpty
    && s.readSource == o.untrackedLastMaster && s.readSourceEpoch == some ""
    && s.sourceState == some "needs_rebuild"
    && o.mapActive && !o.mapPrepare && s.items.getD 0 != 0
    && (match s.readSourceReason.bind parseR3Reason with
        | some (kind, _, mkey, _) => kind == "lineage" && some mkey == o.untrackedLastMaster
        | none => false)

/-- R3 needs_rebuild with the partition WITHOUT a master (user decision
    2026-10-09: an ex-master that returned EMPTY must not condemn the healthy,
    merely-behind copy that holds the last master's data). R3 compared the copy
    with the master its map named at that time; that is "lagging" only when:
      * the copy's own history is the RECORDED last master's (no record = unknown);
      * R3's reason names what it compared with, and that is NOT the recorded
        last master's history (a different, later history — e.g. the empty
        returning ex-master); comparing with the recorded history = a real
        divergence = FORBIDDEN;
      * the follow side reports nothing that says the copy is unhealthy.
    Corruption, partial, quarantine, identity, switch, in-flight, parked and
    running markers were already checked (forbiddenMarker). -/
def needsRebuildClass (s : Stats) (o : Observed) : Class :=
  match o.lastMasterHistory with
  | none =>
    if s.legacyCopyRebuiltAgainstReturnedLastMaster o then .lagging
    else .unknown "R3 needs_rebuild, and the last master's history was not recorded"
  | some (mid, ep) =>
    if s.masterId != some mid || s.copyEpoch != some ep then
      .forbidden s!"R3: confirmed different history (the copy is {s.masterId}/{s.copyEpoch}, the recorded last master {mid}/{ep})"
    else if (s.followReason.map (unhealthyFollowReasons.contains ·)).getD false then
      .forbidden s!"R3 needs_rebuild and the follow side reports {s.followReason.getD "?"}"
    else
      match s.readSourceReason.bind parseR3Reason with
      | none => .unknown s!"R3 needs_rebuild with a reason that does not name what it compared with ({s.readSourceReason.getD "none"})"
      | some (kind, _, mkey, mval) =>
        let comparedIsRecorded := if kind == "history" then mval == ep else mval == mid
        if comparedIsRecorded then
          .forbidden s!"R3: confirmed different {kind} against the recorded last master's ({mkey} {mval})"
        else .lagging

/-- The binding flared records for partition `p` of a cluster of `n`
    partitions under the layout this operator serves (META: partition-size,
    jenkins, modular, hint 1, virtual 4096) — the same text flared builds
    (cluster::_partition_binding_for). -/
def bindingFor (p n size : Nat) : String :=
  s!"v1 partition={p} partitions={n} size={size} hash=jenkins resolver=modular hint=1 virtual=4096"

/-- "v1 k=v ..." -> the fields; `none` = malformed (as flared's parser). -/
def parseBinding (b : String) : Option (List (String × String)) :=
  match b.splitOn " " with
  | "v1" :: rest =>
    let kvs := rest.filterMap fun t => match t.splitOn "=" with
      | [k, v] => if k.isEmpty || v.isEmpty then none else some (k, v)
      | _ => none
    let need := ["partition", "partitions", "size", "hash", "resolver", "hint", "virtual"]
    if kvs.length == rest.length && kvs.length == need.length
        && need.all (fun k => (kvs.filter (·.1 == k)).length == 1) then some kvs else none
  | _ => none

/-- Restore provenance (restore-isolated 5), the operator's mirror of flared's
    own refusal: a RESTORED copy only for its binding's partition and routing
    rule (size / hash / resolver / hint / virtual; the partition COUNT is not
    compared — flared's count is not a stable fact); an unbound restored copy
    cannot be verified. A LIVE copy is never in conflict: its partition is the
    operator's decision, its binding only follows the map. -/
def bindingConflict (binding : Option String) (restored : Option Nat) (expected : String) : Option String :=
  let b := binding.filter (fun x => !x.isEmpty && x != "-")
  match restored, b with
  | some 1, none => some "a RESTORED copy without a partition binding (a backup taken before partition bindings): its partition and routing layout cannot be verified"
  | some 1, some x =>
    match parseBinding x, parseBinding expected with
    | some c, some w =>
      match ["partition", "size", "hash", "resolver", "hint", "virtual"].find? (fun k => c.lookup k != w.lookup k) with
      | some k => some s!"a RESTORED copy bound to [{x}] is assigned [{expected}]: {k} differs (another partition or routing layout)"
      | none => none
    | none, _ => some s!"a RESTORED copy with a malformed partition binding [{x}]"
    | _, none => some s!"the expected partition binding is malformed [{expected}]"
  | _, _ => none

/-- The map state of an attributed rejoin: Slave/Prepare in the partition
    its persisted record names, and not that partition's ex-master (whose
    own copy IS the last master's — the ex-master rules apply to it). -/
def isAttributedRejoin (isSlave isPrepare : Bool) (partition lastMasterOf formerSlaveOf : Int) : Bool :=
  isSlave && isPrepare && partition ≥ 0 && formerSlaveOf == partition && lastMasterOf != partition

/-- A dead ex-slave rejoined by its persisted attribution (decision
    2026-10-16): what it must PROVE about itself before it can be anything but
    held. Every copy-integrity key must be REPORTED with its healthy value
    (absent = not proven, never read as healthy); the copy is not empty; its
    persisted partition binding is exactly the partition's; its last
    reconstruction did not end failed / aborted; its follow side reports
    nothing unhealthy. `none` = proven; `some why` = not. The forbidden
    markers themselves were checked before (forbiddenMarker). -/
def Stats.attributedRejoinProof (s : Stats) (o : Observed) : Option String :=
  if s.copyPartial != some 0 then some "copy completeness not proven (rocksdb_copy_partial not reported 0)"
  else if s.inFlight != some 0 then some "copy completeness not proven (rebuild_in_flight not reported 0)"
  else if s.parked != some 0 then some "copy completeness not proven (rebuild_parked not reported 0)"
  else if s.switchUnresolved != some 0 then some "copy completeness not proven (rocksdb_switch_unresolved not reported 0)"
  else if s.identityConsistent != some 1 then some "copy identity not proven (rocksdb_copy_identity_consistent not reported 1)"
  else if s.quarantined != some 0 then some "not proven out of quarantine (rocksdb_quarantined not reported 0)"
  else if s.copyId.isNone then some "the copy does not report its copy id"
  else if s.reconstruction == some "failed" || s.reconstruction == some "aborted" then
    some s!"its last reconstruction ended {s.reconstruction.getD "?"}"
  else if (s.items.getD 0) == 0 then some "an empty or uncounted copy"
  else if (s.followReason.map (unhealthyFollowReasons.contains ·)).getD false then
    some s!"the follow side reports {s.followReason.getD "?"}"
  else match o.expectedBinding, s.partitionBinding with
    | some want, some got => if got == want then none else some s!"its partition binding [{got}] is not the partition's [{want}]"
    | _, _ => some "its partition binding is not proven (not reported or not checked)"

/-- `continued` comes only from `classifyContinued`'s checked branch: the
    history judgement never yields it (it does not), and if it ever did it
    would be held (fail closed) rather than accepted by a proven handover. -/
def Class.notContinued : Class → Class
  | .continued => .unknown "continued without the continued history"
  | c => c

/-- Decision 2026-12-09 ("死活監視して死んでいるならすぐに slave を master 昇格"):
    an Active, Ready slave that READ revalidating with DATA, on a backend
    without copy evidence, in a partition whose last master is confirmed dead
    and which has no master in the map. Its re-validation can never finish (no
    master to validate against), so `revalidating` is not evidence about its
    history: it is the partition's surviving copy, judged `lagging` (the
    refill's logged last resort, NOT LOSS-FREE). -/
def Stats.deadMasterRelease (s : Stats) (o : Observed) : Bool :=
  !s.isLegacy && s.noCopyEvidence && s.sourceState == some "revalidating"
    && o.masterDead && !o.partitionHasMaster && o.mapActive && !o.mapPrepare && o.podReady
    && (s.items.getD 0) > 0

/-- The last master of a partition without a master in the map is CONFIRMED
    DEAD, from what the operator remembers of it (`last` = key, registration
    epoch, pod UID while it was the Active master; `none` = never seen by this
    process: not confirmed) and what it sees now: the master's pod is gone, is
    another incarnation (UID), re-registered (another registration epoch), or the
    map has the node Down (the existing dead detection: NotReady streak,
    stuck-Down). A live pod of the SAME incarnation that is not Down is alive
    whatever its replies were (a network blip is not a death), and a Terminating
    pod belongs to an ordered handover. -/
def masterIncarnationGone (last : Option (String × Nat × String)) (nodeEpoch : Option Nat)
    (nodeDown : Bool) (podUid : Option String) (terminating : Bool) : Bool :=
  match last with
  | none => false
  | some (_, epoch, uid) =>
    match podUid with
    | none => true
    | some u =>
      !terminating
        && ((!uid.isEmpty && !u.isEmpty && u != uid)
            || (match nodeEpoch with | some e => e != epoch | none => false)
            || nodeDown)

/-- The class of a copy once the stats are complete and valid, no forbidden
    marker was reported and its restore provenance holds: the history
    judgement (attributed rejoin, REJOINING, R3 needs_rebuild, follow reasons,
    the recorded last master's history `o.lastMasterHistory`). It does not
    look at `o.continuedHistory`. -/
def classifyBody (s : Stats) (o : Observed) : Class :=
  -- an ATTRIBUTED REJOIN (a dead ex-slave back by its persisted record):
  -- proof first, then only `lagging` (the refill's held, logged last
  -- resort) or held / forbidden — never eligible, legacy or empty
  if o.attributedRejoin then
    match s.attributedRejoinProof o with
    | some why => .unknown s!"attributed rejoin: {why}"
    | none =>
      if s.sourceState == some "needs_rebuild" then needsRebuildClass s o
      else match o.lastMasterHistory, s.masterId, s.copyEpoch with
        | some (mid, ep), some cm, some ce =>
          if cm == mid && ce == ep then .lagging
          else .forbidden s!"attributed rejoin: the copy holds {cm}/{ce}, not the recorded history {mid}/{ep}"
        | none, _, _ => .unknown "attributed rejoin: the partition's history is not recorded"
        | _, _, _ => .unknown "attributed rejoin: the copy does not report its history"
  else
  -- REJOINING (docs/design-authoritative-history.md): with an authoritative
  -- record, a copy that reports ANOTHER history (e.g. the ex-master back
  -- with an empty DB and a new epoch) is never a master candidate, empty
  -- or not, eligible to its current source or not. R3 needs_rebuild has its
  -- own rule (it compares the copy with the record itself).
  let rejoining := match o.lastMasterHistory, s.masterId, s.copyEpoch with
    | some (mid, ep), some cm, some ce => cm != mid || ce != ep
    | _, _, _ => false
  if rejoining && s.sourceState != some "needs_rebuild" then
    .forbidden s!"rejoining: the copy holds {s.masterId}/{s.copyEpoch}, not the authoritative history"
  else if s.sourceState == some "needs_rebuild" then needsRebuildClass s o
  else if s.isLegacy then
    -- no markers to trust: only the map, the pod and the reconstruction say
    if s.items == some 0 then .empty
    else if o.mapActive && !o.mapPrepare && o.podReady then .legacy
    else .unknown "a pre-R3 flared that is not Active, Ready and idle"
  else if s.noCopyEvidence then
    if s.sourceState == some "revalidating" then
      if s.deadMasterRelease o then .lagging
      else .unknown "re-validating with no master, and no copy evidence to tell its history"
    else if s.eligible == some 1 && o.partitionHasMaster && o.mapActive && !o.mapPrepare then .eligible
    else if s.items == some 0 then .empty
    else if o.mapActive && !o.mapPrepare && o.podReady then .legacy
    else .unknown "a backend without copy evidence that is not Active, Ready and idle"
  else if s.legacyCopyOfUntrackedLastMaster o then .lagging
  else if s.sourceState == some "revalidating" then
    -- the master went while it was re-validating: its going is NOT
    -- evidence. Only a copy proven to be the RECORDED last master's
    -- history (not the unrecorded ex-master fallback) is merely lagging.
    match o.lastMasterHistory, s.masterId, s.copyEpoch with
    | some (mid, ep), some cm, some ce =>
      if cm == mid && ce == ep then .lagging
      else .unknown s!"re-validating, and its history ({cm}/{ce}) is not the recorded last master's ({mid}/{ep})"
    | _, _, _ => .unknown "re-validating when the master went, and the last master's history was not recorded"
  -- R3 `eligible` says the copy was validated against the master the
  -- partition HAS. With no master in the map it is a stale binding: R3
  -- keeps it while the master it validated against cannot be probed
  -- (source_eligibility.h decide_source), so a follower cut off long before
  -- still reads eligible (history-tracking 10, 38687661051: 20 acknowledged
  -- writes lost to a cut-off follower crowned ahead of the ex-master that
  -- held them). It is not evidence of currency then: the copy is decided
  -- by its history below — the recorded last master's = `lagging` (only
  -- the refill's held, logged last resort), no record / not reported =
  -- `unknown` (held). Being disconnected is not by itself "same history".
  else if s.eligible == some 1 && o.partitionHasMaster && o.mapActive && !o.mapPrepare then .eligible
  else if (s.items == some 0) && s.copyPartial == some 0 && s.inFlight != some 1 then .empty
  else
    match o.lastMasterHistory, s.masterId, s.copyEpoch with
    | some (mid, ep), some cm, some ce =>
      if cm == mid && ce == ep then .lagging
      else .unknown s!"its history ({cm}/{ce}) is not the last master's ({mid}/{ep})"
    | none, _, _ =>
      -- no authoritative record (unknown / not yet adopted): held. The
      -- ex-master holder is NOT presumed to be that history — it may be
      -- the one that came back empty (docs/design-authoritative-history.md)
      .unknown "the last master's history was not recorded"
    | _, _, _ => .unknown "the copy does not report its history"

/-- A3b: the copy holds exactly the continued history (master_id, E') of the
    key's PROVEN handover. It is judged by EVERY check of `classifyBody`
    (attributed-rejoin proof, R3 needs_rebuild, follow reasons, rejoining,
    divergence), with the recorded history replaced by the continued one `h`
    it is compared with: forbidden / unknown against `h` stays so. Only a copy
    that is not forbidden against `h` and holds exactly `h` is `continued`;
    any other copy is judged against the recorded history as without a
    continued history. -/
def classifyContinued (s : Stats) (o : Observed) : Class :=
  match o.continuedHistory with
  | none => Class.notContinued (classifyBody s o)
  | some h =>
    if s.masterId == some h.1 && s.sourceEpoch == some h.2 then
      match Class.notContinued (classifyBody s { o with lastMasterHistory := some h }) with
      | .forbidden w => .forbidden w
      | .unknown w => .unknown w
      | _ => .continued
    else Class.notContinued (classifyBody s o)

def classify (reply : Option String) (o : Observed) : Class :=
  match reply with
  | none => .unknown "stats unreadable"
  | some out =>
    let s := parseStats out
    if !s.complete then .unknown "stats incomplete"
    else if !s.invalid.isEmpty then .unknown s!"invalid value(s) reported for {s.invalid}"
    else match s.forbiddenMarker o.partitionHasMaster with
    | some why => .forbidden why
    | none =>
    match o.expectedBinding.bind (bindingConflict s.partitionBinding s.restoredUnverified) with
    | some why => .forbidden s!"restore provenance: {why}"
    | none =>
    classifyContinued s o

/-- `classify`, with the one-map drain's proof (`Observed.drainProven`): a
    copy proven against a terminating old master's Master/Down placeholder is
    judged against the RECORDED last master's history like any other, and one
    that is the same history as that master's (`lagging`: current by the proof,
    behind by R3's own reading, which has no master to validate against) is the
    normal candidate the drain takes (`eligible`). `forbidden` / `unknown` stay
    so: the proof never lifts a history that is not the last master's. -/
def classifyWithDrain (reply : Option String) (o : Observed) : Class :=
  match classify reply o with
  | .lagging => if o.drainProven then .eligible else .lagging
  | c => c

/-- At commit the candidate is CLASSIFIED AGAIN from a fresh read: the same
    process and copy can still start a rebuild or a re-validation after the
    pass read it. The fresh class must be the one the pass decided on (an
    eligible copy that became lagging was chosen as eligible: abort). -/
def reclassifyAllows (passClass fresh : Class) : Bool × String :=
  if !fresh.promotable then (false, s!"its state changed after it was read: now {fresh.label}")
  else if fresh != passClass then (false, s!"its class changed after it was read ({passClass.label} -> {fresh.label})")
  else (true, fresh.label)

/-- The ONE explicit exception to reading a candidate before its promotion
    (review 2026-10-08): the first master of a partition that no copy has
    held — the node was a Proxy (or new) and, in the map before the pass, no
    node is a master or slave of that partition and none is its ex-master.
    `members` = (master-or-slave, partition, lastMasterOf) of every node. -/
def firstMasterOfNewPartition (wasProxyOrNew : Bool) (members : List (Bool × Int × Int)) (p : Int) : Bool :=
  wasProxyOrNew && p ≥ 0 &&
    !(members.any fun (ms, part, lm) => (ms && part == p) || lm == p)

/-- An existing copy promoted on a pass that did not read the candidates is
    read and classified AT COMMIT; only a normal promotion passes there
    (a lagging copy is seated only by the masterless last resort, which is a
    reading pass). -/
def commitTimeAllows : Class → Bool
  | .eligible | .legacy | .empty => true
  | _ => false

/-- An ordered handover's successor (StateMachine/Handover.lean), and only it.
    During the demote step the partition has no Active master (the old one is
    a Master/Down placeholder), so a copy that is current to the last write
    reads `revalidating` and classifies as `lagging` (the recorded history).
    The handover's drain is the proof of currency R3 cannot give then: every
    forward of the old master to it was acknowledged, from one process, with
    no drop or failure since the start. -/
def handoverCommitAllows : Class → Bool
  | .lagging => true
  | .continued => true
  | c => commitTimeAllows c

/-- The "present master" of a partition at the promotion commit, as R3's
    `needs_rebuild` / `revalidating` markers read it (`Observed.partitionHasMaster`).
    `masters` = the partition's masters in the live map as (key, Active?).
    * not proven: every master in the map counts;
    * a proven ordered handover: the old master's Master/Down placeholder is no
      present master (only an Active one counts);
    * a proven handover that REPLACES a stopped successor (`fencedOut`: the
      successor whose stop its kubelet confirmed, or whose stop a person
      declared by a break-glass value checked against the handover): that
      successor is the master being replaced, not a present master with a
      history to be confirmed against. It is Master/Active in the live map
      (V2 committed it) and, force-deleted and recreated, comes back empty: the
      committed replica then declares `needs_rebuild` (master_id_mismatch)
      against it and every candidate read "R3: confirmed different history
      against the present master" (E2E 151476192414, A3c). Any OTHER Active
      master still counts. -/
def presentMasterAtCommit (masters : List (String × Bool)) (proven : Bool) (fencedOut : List String) : Bool :=
  masters.any fun (k, active) => (!proven || active) && !(proven && fencedOut.contains k)

/-- The continued history the proven handover recorded for `k`. -/
def continuedFor (k : String) (contHist : List (String × String × String)) : Option (String × String) :=
  (contHist.find? (·.1 == k)).map fun (_, m, e) => (m, e)

/-- The commit decision for a promotion of an EXISTING copy on a pass that
    did not read it (and the history intent's fresh read when no pass
    evidence exists), as a function of `classify` ALONE: a forbidden class is
    never allowed, in a proven handover or not. `continued` (the handover's
    own continued history, in `Observed.continuedHistory`) is accepted only
    by a proven handover. Premises Main supplies (IO): the reply, the pod's
    Ready, the `Observed` (map, recorded history, `continuedHistory` only for
    a proven handover), `proven` (the drain proof bound to the pod). -/
def commitDecision (reply : Option String) (o : Observed) (proven : Bool) : Bool :=
  if proven then handoverCommitAllows (classify reply o) else commitTimeAllows (classify reply o)

/-- The first master of a partition no copy has held: why it is REFUSED
    (`none` = allowed). Its own copy is read: an incomplete reply, a restore
    provenance conflict, or any forbidden marker (fail closed) refuses it.
    There is no master in the partition, so R3's "against the present master"
    markers do not apply (`partitionHasMaster := false`). A copy of the
    partition may still be RECORDED (the history store outlives the map), so
    the full class decides too: see `firstMasterDecision`. -/
def firstMasterAllows (st : Stats) (expected : String) : Option String :=
  if !st.complete then some "restore provenance: stats incomplete"
  else match st.forbiddenMarker false with
  | some why => some s!"its copy is FORBIDDEN ({why})"
  | none => (bindingConflict st.partitionBinding st.restoredUnverified expected).map (s!"restore provenance: {·}")

/-- What Main calls for the first master: `firstMasterAllows` AND the full
    class (`Observed` with `partitionHasMaster := false` and the recorded
    history). A forbidden class refuses it (fail closed), e.g. a copy
    rejoining against the recorded history of its partition. -/
def firstMasterDecision (reply : Option String) (o : Observed) (expected : String) : Option String :=
  match firstMasterAllows ((reply.map parseStats).getD {}) expected with
  | some why => some why
  | none =>
    match classify reply o with
    | .forbidden why => some s!"its copy is FORBIDDEN ({why})"
    | _ => none

/-- Evidence bound to what it was read from; the commit re-reads these. -/
structure Binding where
  podUid : Option String
  bootId : Option String
  copyId : Option String
  deriving Repr, BEq

def bindingOf (podUid : Option String) (reply : Option String) : Binding :=
  let s := (reply.map parseStats).getD {}
  { podUid := podUid, bootId := s.bootId, copyId := s.copyId }

/-- Every identity field is reported (pod UID, flared boot id, copy id). A
    handover binds its no-loss exception only to such a binding: a missing
    field (a pre-copy-identity flared included) cannot show that the copy is
    the same one, so it fails closed (review of ba85535). -/
def Binding.complete (b : Binding) : Bool :=
  (b.podUid.any (!·.isEmpty)) && (b.bootId.any (!·.isEmpty)) && (b.copyId.any (!·.isEmpty))

/-- The ordered handover's successor precheck, and the node guard's and
    rolling's before a master's delete: `eligible` with a complete binding.
    `legacy`, `lagging`, `empty` and any incomplete identity are refused. -/
def handoverAccepts (c : Class) (b : Binding) : Bool :=
  c == .eligible && b.complete

/-- At commit: promote only a candidate classified promotable on this pass
    whose pod, flared process and copy are still the ones read. -/
def commitAllows (cls : Option Class) (read now : Binding) : Bool × String :=
  match cls with
  | none => (false, "not read on this pass")
  | some c =>
    if !c.promotable then (false, c.label)
    else if read.podUid.isNone || read != now then
      (false, s!"the evidence was read from {repr read} but the candidate is now {repr now}")
    else (true, c.label)


/-- The keys of a pass's evidence whose class is not promotable (forbidden,
    unknown): Main hands them to the reconciler as `promotionBlocked`
    (failover, drain, refill and the commit read them). -/
def blockedKeys (evidence : List (String × Class × Binding)) : List String :=
  evidence.filterMap fun (k, c, _) => if c.promotable then none else some k

/-- The keys of a pass's evidence that are not a normal promotion
    candidate (everything but eligible / legacy / empty). -/
def notNormalKeys (evidence : List (String × Class × Binding)) : List String :=
  evidence.filterMap fun (k, c, _) => if c.normal then none else some k

/-- R3-ineligible keys plus the evidence's not-normal ones: the pass's
    `sourceIneligible`. -/
def withheldKeys (r3Withheld : List String) (evidence : List (String × Class × Binding)) : List String :=
  r3Withheld ++ (notNormalKeys evidence).filter (!r3Withheld.contains ·)

/-- The `followUnfit` list of a pass: the follow evidence's unfit keys, then
    the Active slaves whose pod is not Ready and the source-ineligible keys
    (once each). Failover, drain, proxy assignment and the refill's first
    tiers exclude these. -/
def unfitKeys (clsUnfit notReadyActive sourceIneligible : List String) : List String :=
  clsUnfit ++ (notReadyActive ++ sourceIneligible).filter (!clsUnfit.contains ·)

end FlareOperator.PromotionEvidence

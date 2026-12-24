/-
  StateMachine/RedundantCopy.lean — the operator's word that a parked
  replica's copy is redundant (docs/spec.md, "A redundant copy is discarded on
  the operator's word"; design: flare-ci-inputs/designs/
  REDUNDANT-COPY-DISCARD-2026-11-10.md).

  A copy that serves nothing is useless while its partition has a master and
  at least one OTHER Active slave of the master's current history on another
  Pod. `decide` is pure: Main gathers the `Facts` (stats, pods, the
  ledgers) and sends `rebuild_resume discard <uid> <copy id> <version>` only
  on `grant`; anything else is `keep` (a plain resume), with the reason.

  The map is not changed, so no existing proof changes.
-/
import FlareOperator.K8s.FlareCluster

namespace FlareOperator.RedundantCopy

open FlareOperator.K8s

/-- Another copy of the partition, as Main read it. -/
structure Other where
  key : String
  /-- its pod's UID ("" = unknown) -/
  podUid : String
  /-- Active in the map and its pod Ready, not Terminating -/
  active : Bool
  /-- same `rocksdb_master_id` and `rocksdb_source_epoch` as the master
      (NodeMove.sameHistoryOf) -/
  sameHistory : Bool
  /-- a replica repair is open for it -/
  repairOpen : Bool
  /-- its own `rocksdb_copy_identity_consistent` / `rocksdb_quarantined`
      (none = not reported: fail closed) -/
  consistent : Option Nat
  quarantined : Option Nat
  /-- the master's `proxy_write_dropped[<it>]` / `proxy_write_failed[<it>]`,
      counted since the master's flared started (none = not reported: fail
      closed). Absolute, not an increase over a baseline: a baseline taken
      when the operator first looks (or after it restarts) would hide drops
      that happened before. -/
  dropped : Option Nat
  failed : Option Nat
  /-- not a continuous-replication follower, or proven current (the delete
      gate's survivor verdict); unknown = false -/
  followOk : Bool
  deriving Repr, BEq, Inhabited

/-- Everything `decide` reads about the node whose copy may be discarded. -/
structure Facts where
  key : String
  /-- the node's pod UID, the same before and after the stats read ("" = unknown or changed) -/
  podUid : String
  /-- `rocksdb_copy_id` ("" = unknown) -/
  copyId : String
  /-- flared's own `node_map_version` -/
  flaredMapVersion : Option Nat
  /-- `rocksdb_copy_identity_consistent` / `rocksdb_quarantined` -/
  consistent : Option Nat
  quarantined : Option Nat
  /-- the other copies of the partition -/
  others : List Other
  /-- nodes that may be promoted: a handover or node-move successor, a pinned
      successor, the copy a person chose to keep -/
  candidates : List String
  /-- flared's `rebuild_attempt` (the grant is bound to it; none = not reported) -/
  attempt : Option Nat := none
  /-- the master's pod is Ready, not Terminating, and its stats were read -/
  masterOk : Bool := false
  /-- a handover / promotion / node move of this partition is open, or a
      redundant discard of another copy of it is in flight: the discard and a
      promotion of one partition never run together -/
  partitionBusy : Bool := true
  /-- flared's `rocksdb_switch_unresolved` (an unresolved switch intent can
      mean the old copy is the one to roll back to; none = not reported) -/
  switchUnresolved : Option Nat := none
  /-- this node was the partition's master before (the map's `lastMasterOf`, or
      a handover entry's old master): after an UNPLANNED switch its copy can
      hold an acknowledged tail the new history lacks -/
  formerMaster : Bool := false
  /-- its own `rocksdb_master_id` / `rocksdb_source_epoch` are the master's
      (NodeMove.sameHistoryOf): then there is no divergent tail. Branched or
      unknown = false = protected -/
  ownSameHistory : Bool := false
  deriving Repr, Inhabited

inductive Verdict where
  | grant (podUid copyId : String) (version attempt : Nat)
  /-- keep the copy: a plain resume (flared goes on without a discard) -/
  | keep (why : String)
  /-- no word yet: a reason that may pass in seconds (the map version not
      delivered yet, stats not read, a pod not Ready); Main sends nothing and
      decides again next pass. flared waits a bounded time for the word and
      then goes on without a discard, as before. -/
  | wait (why : String)
  deriving Repr, BEq

/-- A token flared accepts as a UID / copy id (it is one word on the wire). -/
def validToken (s : String) : Bool :=
  !s.isEmpty && s.all fun c => c.isAlphanum || c == ':' || c == '-' || c == '_' || c == '.'

/-- The Active master of partition `p`. -/
def masterOf (st : FlareClusterState) (p : Int) : Option String :=
  (st.nodeMap.find? fun (_, n) => n.role == FlareRole.Master && n.partition == p && n.state == FlareState.Active).map (·.1)

/-- The other copy's own evidence, all of it reported: identity consistent,
    not quarantined, and the master never dropped or failed a write to it
    since the master's flared started. Anything missing keeps the copy. -/
def evidenceOk (o : Other) : Bool :=
  o.consistent == some 1 && o.quarantined == some 0 && o.dropped == some 0 && o.failed == some 0

/-- `o` keeps the data of partition `p` while the key's copy is away: another
    node than the key and the master, a slave of `p` Active in the map, same
    history, no open repair, its evidence reported and clean (`evidenceOk`),
    a pod of its own, current if it follows. -/
def qualifies (st : FlareClusterState) (p : Int) (master : String) (f : Facts) (o : Other) : Bool :=
  o.key != f.key && o.key != master && o.active && o.sameHistory && !o.repairOpen && evidenceOk o
    && o.followOk && !o.podUid.isEmpty && o.podUid != f.podUid
    && (match st.lookupNode o.key with
        | some n => n.role == FlareRole.Slave && n.state == FlareState.Active && n.partition == p
        | none => false)

/-- The checks made right before a grant, beside the map's: the master is
    healthy, nothing else of the partition is moving, the attempt and the
    unresolved-switch state are reported (and clear), and a former master is
    discarded only when its history is the master's (an unplanned switch's
    old master, branched or unknown, is protected). -/
def guardsOk (f : Facts) : Bool :=
  f.masterOk && !f.partitionBusy && f.attempt.isSome && f.switchUnresolved == some 0
    && (!f.formerMaster || f.ownSameHistory)

/-- The map's conditions for a discard. -/
def grantableCore (st : FlareClusterState) (f : Facts) : Bool :=
  match st.lookupNode f.key with
  | none => false
  | some n =>
    n.role == FlareRole.Slave && n.state == FlareState.Prepare && decide (n.partition ≥ 0)
    && (match masterOf st n.partition with
        | none => false
        | some mk => mk != f.key && f.others.any (qualifies st n.partition mk f))
    && !f.candidates.contains f.key
    && validToken f.podUid && validToken f.copyId
    && f.consistent == some 1 && f.quarantined == some 0
    && f.flaredMapVersion == some st.nodeMapVersion

/-- May the node's copy be discarded? -/
def grantable (st : FlareClusterState) (f : Facts) : Bool :=
  grantableCore st f && guardsOk f

/-- The first reason a copy is kept (for the log). -/
def why (st : FlareClusterState) (f : Facts) : String :=
  match st.lookupNode f.key with
  | none => "the node is not in the map"
  | some n =>
    if n.role == FlareRole.Master then "it is the partition's master"
    else if !(n.role == FlareRole.Slave && n.state == FlareState.Prepare) || n.partition < 0 then
      "it is not a rebuilding slave of a partition"
    else match masterOf st n.partition with
      | none => "the partition has no Active master (this copy may be the last data)"
      | some mk =>
        if f.candidates.contains f.key then "it is a promotion candidate"
        else if !validToken f.podUid then "its pod UID is unknown or changed during the read"
        else if !validToken f.copyId then "its copy id is unknown"
        else if f.consistent != some 1 then "its copy identity is not reported consistent"
        else if f.quarantined != some 0 then "its copy is quarantined or not reported"
        else if f.flaredMapVersion != some st.nodeMapVersion then "the node's map version differs from the operator's"
        else if !f.masterOk then "the master is not Ready, is terminating, or its stats could not be read"
        else if f.partitionBusy then "a handover, promotion or node move of the partition is open, or a discard in it is in flight"
        else if f.attempt.isNone then "its rebuild attempt is not reported"
        else if f.switchUnresolved != some 0 then "its copy switch is unresolved or not reported (the old copy may be the one to roll back to)"
        else if f.formerMaster && !f.ownSameHistory then
          "it was the partition's master and its history is not the master's (an unplanned switch's old master may hold an acknowledged tail; branched or unknown is protected)"
        else if !(f.others.any (qualifies st n.partition mk f)) then
          if f.others.any (fun o => o.key != f.key && o.key != mk && o.active && o.sameHistory && !evidenceOk o) then
            "the other Active slave's copy identity, quarantine state or the master's dropped/failed counters for it are not reported, or not zero"
          else "no other Active slave of the master's history on another pod holds the data"
        else "kept"

/-- Another copy of the partition by the MAP alone: a slave of `p` Active in
    the map, neither the key nor the master. -/
def mapActiveOthers (st : FlareClusterState) (p : Int) (master key : String) : List String :=
  (st.nodeMap.filter fun (k, n) =>
    k != key && k != master && n.role == FlareRole.Slave && n.state == FlareState.Active && n.partition == p).map (·.1)

/-- A reason to keep the copy that does not pass with time: the partition's
    structure in the map (master, no master, not a rebuilding slave, no other
    Active slave in the map), a promotion candidate, a REPORTED bad identity or
    quarantine, an open handover / promotion / move / discard of the
    partition. These are decided on the first look; the plain resume goes at
    once. -/
def finalWhy (st : FlareClusterState) (f : Facts) : Option String :=
  match st.lookupNode f.key with
  | none => some "the node is not in the map"
  | some n =>
    if n.role == FlareRole.Master then some "it is the partition's master"
    else if !(n.role == FlareRole.Slave && n.state == FlareState.Prepare) || n.partition < 0 then
      some "it is not a rebuilding slave of a partition"
    else match masterOf st n.partition with
      | none => some "the partition has no Active master (this copy may be the last data)"
      | some mk =>
        if (mapActiveOthers st n.partition mk f.key).isEmpty then
          some "no other slave of the partition is Active in the map (the master alone holds the data)"
        else if f.candidates.contains f.key then some "it is a promotion candidate"
        else if (!f.podUid.isEmpty && !validToken f.podUid) || (!f.copyId.isEmpty && !validToken f.copyId) then
          some "its pod UID or copy id is malformed"
        else if f.consistent.any (· != 1) then some "its copy identity is reported not consistent"
        else if f.quarantined.any (· != 0) then some "its copy is quarantined"
        else if f.partitionBusy then
          some "a handover, promotion or node move of the partition is open, or a discard in it is in flight"
        else none

/-- Another Active slave of the map whose pod or evidence is not yet read:
    it may qualify on the next pass. -/
def otherPending (st : FlareClusterState) (p : Int) (master : String) (f : Facts) : Bool :=
  (mapActiveOthers st p master f.key).any fun k =>
    match f.others.find? (·.key == k) with
    | none => true
    | some o =>
      !o.active || o.podUid.isEmpty
      || (o.consistent.isNone || o.quarantined.isNone || o.dropped.isNone || o.failed.isNone)

/-- A reason to hold the word, not to keep the copy: what is missing may be
    read or delivered within seconds (a restarted node whose map version has
    not arrived, a stats reply cut short, the pod UID changing during the
    read, the master or the other slave's pod not Ready yet or its stats not
    read, the rebuild attempt or switch state not reported). -/
def transientWhy (st : FlareClusterState) (f : Facts) : Option String :=
  match st.lookupNode f.key with
  | none => none
  | some n =>
    match masterOf st n.partition with
    | none => none
    | some mk =>
      if !validToken f.podUid then some "its pod UID is unknown or changed during the read"
      else if !validToken f.copyId then some "its copy id is unknown (its stats are not read yet)"
      else if f.consistent.isNone then some "its copy identity is not reported yet"
      else if f.quarantined.isNone then some "its quarantine state is not reported yet"
      else if f.flaredMapVersion != some st.nodeMapVersion then
        some "the node's map version differs from the operator's (the map is still being delivered)"
      else if !f.masterOk then some "the master is not Ready, is terminating, or its stats could not be read yet"
      else if f.attempt.isNone then some "its rebuild attempt is not reported yet"
      else if f.switchUnresolved.isNone then some "its copy switch state is not reported yet"
      else if !(f.others.any (qualifies st n.partition mk f)) && otherPending st n.partition mk f then
        some "another slave's pod is not Ready yet or its stats are not read yet"
      else none

def decide (st : FlareClusterState) (f : Facts) : Verdict :=
  if grantable st f then .grant f.podUid f.copyId st.nodeMapVersion (f.attempt.getD 0)
  else match finalWhy st f with
    | some w => .keep w
    | none =>
      match transientWhy st f with
      | some w => .wait w
      | none => .keep (why st f)

/-- A plain resume (`keep`) is the verdict only for a final reason or when
    nothing is pending: a transient reason never ends in `keep`. -/
theorem keep_only_when_final_or_settled (st : FlareClusterState) (f : Facts) (w : String)
    (h : decide st f = .keep w) :
    grantable st f = false ∧ ((∃ w', finalWhy st f = some w') ∨ transientWhy st f = none) := by
  unfold decide at h
  cases hg : grantable st f with
  | true => simp [hg] at h
  | false =>
    refine ⟨rfl, ?_⟩
    simp only [hg] at h
    cases hf : finalWhy st f with
    | some w' => exact Or.inl ⟨w', rfl⟩
    | none =>
      right
      simp only [hf] at h
      cases ht : transientWhy st f with
      | none => rfl
      | some w' => simp [ht] at h

/-- With no final reason and a transient one, the verdict is `wait` (when it is
    not already a grant). -/
theorem transient_waits (st : FlareClusterState) (f : Facts) (w : String)
    (hg : grantable st f = false) (hf : finalWhy st f = none) (ht : transientWhy st f = some w) :
    decide st f = .wait w := by
  unfold decide; simp [hg, hf, ht]

/-- A map version that differs from the operator's is never a plain resume
    on its own: with no final reason the verdict is `wait` (E2E 51318987973:
    a restarted node's version had not arrived). -/
theorem map_version_behind_waits (st : FlareClusterState) (f : Facts) (n : FlareNode) (mk : String)
    (hn : st.lookupNode f.key = some n) (hm : masterOf st n.partition = some mk)
    (hf : finalWhy st f = none) (hv : f.flaredMapVersion != some st.nodeMapVersion)
    (hp : validToken f.podUid = true) (hc : validToken f.copyId = true)
    (h1 : f.consistent.isNone = false) (h2 : f.quarantined.isNone = false)
    (hg : grantable st f = false) :
    ∃ w, decide st f = .wait w := by
  have ht : transientWhy st f = some "the node's map version differs from the operator's (the map is still being delivered)" := by
    unfold transientWhy
    simp [hn, hm, hp, hc, h1, h2, hv]
  exact ⟨_, transient_waits st f _ hg hf ht⟩

theorem grantable_of_grant (st : FlareClusterState) (f : Facts) (u c : String) (v a : Nat)
    (h : decide st f = .grant u c v a) : grantable st f = true := by
  unfold decide at h
  cases hg : grantable st f with
  | true => rfl
  | false =>
    simp only [hg] at h
    cases hf : finalWhy st f <;> simp only [hf] at h
    · cases ht : transientWhy st f <;> simp [ht] at h
    · cases h

private theorem role_beq (a b : FlareRole) (h : (a == b) = true) : a = b := by
  revert h; cases a <;> cases b <;> decide

private theorem state_beq (a b : FlareState) (h : (a == b) = true) : a = b := by
  revert h; cases a <;> cases b <;> decide

/-- A grant means: the key's node is a slave of a partition with an Active
    master other than itself, and another slave, neither the key nor the
    master, Active in the map with the master's history, holds the data. -/
theorem grant_has_master_and_another_copy (st : FlareClusterState) (f : Facts) (u c : String) (v a : Nat)
    (h : decide st f = .grant u c v a) :
    ∃ n mk, st.lookupNode f.key = some n ∧ n.role = FlareRole.Slave ∧ masterOf st n.partition = some mk ∧ mk ≠ f.key
      ∧ ∃ o ∈ f.others, o.key ≠ f.key ∧ o.key ≠ mk ∧ o.sameHistory = true ∧ o.active = true
        ∧ ∃ m, st.lookupNode o.key = some m ∧ m.role = FlareRole.Slave ∧ m.state = FlareState.Active ∧ m.partition = n.partition := by
  have hg0 : grantable st f = true := grantable_of_grant st f _ _ _ _ h
  have hg : grantableCore st f = true := by
    unfold grantable at hg0
    simp only [Bool.and_eq_true] at hg0
    exact hg0.1
  unfold grantableCore at hg
  cases hn : st.lookupNode f.key with
  | none => simp [hn] at hg
  | some n =>
    refine ⟨n, ?_⟩
    cases hm : masterOf st n.partition with
    | none => simp [hn, hm] at hg
    | some mk =>
      simp only [hn, hm, Bool.and_eq_true, beq_iff_eq, bne_iff_ne, ne_eq, decide_eq_true_eq, List.any_eq_true] at hg
      obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨hr, hs⟩, hp⟩, hmk, o, ho, hq⟩, _⟩, _⟩, _⟩, _⟩, _⟩, _⟩ := hg
      unfold qualifies at hq
      cases hlk : st.lookupNode o.key with
      | none => simp [hlk] at hq
      | some m =>
        simp only [hlk, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, Bool.not_eq_true'] at hq
        obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨hk1, hk2⟩, hact⟩, hsame⟩, _⟩, _⟩, _⟩, _⟩, _⟩, ⟨⟨hmr, hms⟩, hmp⟩⟩ := hq
        exact ⟨mk, rfl, role_beq _ _ hr, rfl, hmk, o, ho, hk1, hk2, hsame, hact, m, hlk, role_beq _ _ hmr, state_beq _ _ hms, hmp⟩

/-- A grant never names the master or a promotion candidate. -/
theorem grant_is_not_master_or_candidate (st : FlareClusterState) (f : Facts) (u c : String) (v a : Nat)
    (h : decide st f = .grant u c v a) :
    f.candidates.contains f.key = false ∧ ∀ n, st.lookupNode f.key = some n → n.role ≠ FlareRole.Master := by
  have hg0 : grantable st f = true := grantable_of_grant st f _ _ _ _ h
  have hg : grantableCore st f = true := by
    unfold grantable at hg0
    simp only [Bool.and_eq_true] at hg0
    exact hg0.1
  unfold grantableCore at hg
  cases hn : st.lookupNode f.key with
  | none => simp [hn] at hg
  | some n =>
    cases hm : masterOf st n.partition with
    | none => simp [hn, hm] at hg
    | some mk =>
      simp only [hn, hm, Bool.and_eq_true, beq_iff_eq, bne_iff_ne, ne_eq, decide_eq_true_eq, List.any_eq_true, Bool.not_eq_true'] at hg
      obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨hr, hs⟩, hp⟩, hmk, _⟩, hc⟩, _⟩, _⟩, _⟩, _⟩, _⟩ := hg
      refine ⟨by simpa using hc, ?_⟩
      intro n' hn' hmaster
      have hh : n' = n := (Option.some.inj hn').symm
      rw [hh, role_beq _ _ hr] at hmaster
      cases hmaster

/-- The grant carries the flared's own version and copy, as read. -/
theorem grant_carries_the_read_copy (st : FlareClusterState) (f : Facts) (u c : String) (v a : Nat)
    (h : decide st f = .grant u c v a) : u = f.podUid ∧ c = f.copyId ∧ v = st.nodeMapVersion := by
  have hg0 := grantable_of_grant st f _ _ _ _ h
  unfold decide at h
  simp only [hg0, if_true] at h
  cases h; exact ⟨rfl, rfl, rfl⟩

/-- A promotion in a partition and a redundant discard in flight in it: the
    promotion goes first. The locks of the partitions being promoted are
    returned first (to be dropped), the others second (kept). A discard is the
    lesser duty: its grant is bound to the node map version, so the promotion's
    new map makes flared refuse it at the commit point (`map_changed`); a
    discard that has already committed wiped a rebuilding, non-promotable copy
    and promotes nothing. Deferring the promotion instead held a failover back
    for as long as the lock lived (up to 70 s) while the rebuild's source, the
    dying master, could not answer (E2E 51534377126: SAF-08, test 11-13; the
    healthy slave was not promoted in time). -/
def splitLocksForPromotion (locks : List (Int × String × Nat × Nat)) (promotedParts : List Int) :
    List (Int × String × Nat × Nat) × List (Int × String × Nat × Nat) :=
  locks.partition fun l => promotedParts.contains l.1

end FlareOperator.RedundantCopy

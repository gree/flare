/-
  StateMachine/Rolling.lean — operator-driven replacement of the flared pods
  (A0, flare-lossless-a0-gate; design:
  flare-ci-inputs/decisions/A0-DESIGN-rc68.md).

  The StatefulSet uses updateStrategy OnDelete: a template change (helm
  upgrade, `kubectl rollout restart`) replaces no pod by itself. The operator
  replaces the pods not on the StatefulSet's update revision, ONE at a time,
  and only while the cluster is stable — so a master is never deleted while
  its replica is still catching up (with RollingUpdate the StatefulSet
  controller deleted the master as soon as the restarted replica was Ready,
  before it was eligible: no successor for the handover).

  Order: the pods that are not masters first; a master last, by deleting it
  (Terminating → the ordered handover moves its partition to a caught-up
  replica). Nothing is persisted: every pass decides again from what it
  observes, so a restart or a leader change simply continues.

  Everything here is pure; Main reads the observations and deletes the pod.
-/
import FlareOperator.K8s.FlareCluster

namespace FlareOperator.Rolling

open FlareOperator.K8s

/-- One flared pod as the rolling decision sees it. -/
structure Candidate where
  name : String
  nodeKey : String
  uid : String
  /-- controller-revision-hash ("" = not labelled: never replaced) -/
  revision : String
  ready : Bool
  terminating : Bool
  /-- armed for the durable live-key count but not yet `ready`: it needs ONE restart to
      build its counter (StateMachine/CountEnable). Replaced exactly like an outdated
      pod: non-masters first, a master last through the ordered handover. -/
  armDue : Bool := false
  deriving Repr, BEq, Inhabited

inductive Decision where
  /-- nothing to replace -/
  | idle (why : String)
  /-- something to replace, not now -/
  | wait (why : String)
  /-- delete this pod (UID precondition) -/
  | delete (c : Candidate) (why : String)
  deriving Repr, BEq

def Decision.label : Decision → String
  | .idle why => s!"idle ({why})"
  | .wait why => s!"waiting ({why})"
  | .delete c why => s!"delete {c.name} ({why})"

/-- The pods created from another revision than `updateRev`. -/
def outdated (updateRev : String) (pods : List Candidate) : List Candidate :=
  pods.filter fun p => !p.revision.isEmpty && p.revision != updateRev

/-- The pods to replace: not on the update revision, or armed and waiting for the
    restart that builds the durable counter. -/
def due (updateRev : String) (pods : List Candidate) : List Candidate :=
  pods.filter fun p => (!updateRev.isEmpty && !p.revision.isEmpty && p.revision != updateRev) || p.armDue

/-- The pods whose revision is not known (no controller-revision-hash label):
    never deleted, and the rollout does not call itself done while any is
    left (it waits, saying which). -/
def unknownRevision (pods : List Candidate) : List Candidate :=
  pods.filter fun p => p.revision.isEmpty

/-- The StatefulSet ordinal of a pod `<name>-<n>` (none when the name does not
    end in a number). -/
def ordinal (name : String) : Option Nat :=
  ((name.splitOn "-").getLast?).bind (·.toNat?)

/-- Stable enough to take one pod down: every partition of the map has an
    Active master and `slavesPerPartition` Active slaves, every slave is
    eligible (R3, not rebuilding), every pod is Ready, and no handover or
    replica repair is running. -/
def stable (s : FlareClusterState) (slavesPerPartition : Nat) (readyKeys eligibleSlaves : List String)
    (busy : Bool) : Bool :=
  !busy && !s.partitionMap.isEmpty &&
  s.partitionMap.all (fun (_, part) =>
    (match part.master with
     | some m => (s.lookupNode m).any (fun n => n.role == FlareRole.Master && n.state == FlareState.Active)
                   && readyKeys.contains m
     | none => false)
    && (part.slaves.filter fun k =>
          (s.lookupNode k).any (fun n => n.role == FlareRole.Slave && n.state == FlareState.Active)
            && readyKeys.contains k && eligibleSlaves.contains k).length >= slavesPerPartition)

/-- A master is never deleted while it is the master (review of 9756855: a
    successor read before an irreversible delete can change before a handover
    that starts from Terminating). A decision to delete one becomes a wait,
    and the master to hand over first is returned; its pod is deleted once
    it is no longer the master. -/
def handOverFirst (d : Decision) (masterKeys : List String) : Decision × Option Candidate :=
  match d with
  | .delete c _ =>
    if masterKeys.contains c.nodeKey then
      (.wait s!"master {c.name} is handed over first (ordered handover); its pod is deleted once it is no longer the master", some c)
    else (d, none)
  | other => (other, none)

/-- The one pod to delete now, if any. `stablePasses` = consecutive passes
    the cluster was stable (≥ `needPasses` before a delete: the previous
    replacement's replica settles first). -/
def decide (updateRev : String) (pods : List Candidate) (masterKeys : List String)
    (stablePasses needPasses : Nat) : Decision :=
  let old := due updateRev pods
  let unknown := unknownRevision pods
  if updateRev.isEmpty && !pods.any (·.armDue) then .idle "the StatefulSet has no update revision"
  else if !unknown.isEmpty then
    .wait s!"the revision of {unknown.map (·.name)} is not known (no controller-revision-hash): nothing is replaced and the rollout is not done until it is"
  else if old.isEmpty then .idle "every pod is on the update revision and none waits to build its counter"
  else if pods.any (·.terminating) then .wait "a pod is terminating"
  else if stablePasses < needPasses then .wait s!"the cluster has been stable for {stablePasses} of {needPasses} pass(es)"
  else
    -- highest StatefulSet ordinal first, as the StatefulSet controller would
    -- (numerically: nodes-10 before nodes-9); a name without one sorts last
    let byName := fun (l : List Candidate) => (l.toArray.qsort (fun a b =>
      match ordinal a.name, ordinal b.name with
      | some x, some y => x > y
      | some _, none => true
      | none, some _ => false
      | none, none => a.name > b.name)).toList
    match byName (old.filter fun p => !masterKeys.contains p.nodeKey) with
    | c :: _ => .delete c s!"{old.length} pod(s) not on revision {updateRev} or armed for the durable count; not a master first"
    | [] =>
      match byName old with
      | c :: _ => .delete c s!"only master(s) left to replace; the ordered handover moves its partition"
      | [] => .idle "every pod is on the update revision"

end FlareOperator.Rolling

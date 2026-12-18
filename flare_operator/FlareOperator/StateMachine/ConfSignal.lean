/-
  StateMachine/ConfSignal.lean - when a config rewrite is signalled (SIGHUP).

  Adding `spec.externalFollower.dial` to a six-pod cluster produced two rounds
  of SIGHUP, ~90 s apart: one right after the ConfigMap was written (the
  kubelet had not projected it yet, so every flared re-read the OLD file) and
  one after the file landed on every pod. The first round does nothing a pod
  could use; it only costs a reload per pod.

  Rule (pure, tested): a pod is signalled once per rewrite, and only when its
  own mounted file already carries the new content; a pod whose file has not
  caught up waits for a later tick. The rewrite is finished when every pod of
  the listing has been signalled. A pod replaced meanwhile (another uid) is a
  new pod.

  AT MOST ONCE per pod incarnation (uid): the key is recorded BEFORE the exec,
  so a signal whose reply was lost (timeout, reset) is never blindly resent. An
  ambiguous or failed exec is a WARNING (counted) and gets at most one explicit,
  bounded re-signal after `resignalAfterTicks` ticks. (The replication drift
  re-signal does not cover this path: it compares the replication stats only
  and runs only for ClusterReplication, so the rocksdb/dial rewrite has none.)

  The exec addresses the pod by NAME, the record is by UID: the uid is read
  again right before and right after the exec; the signal goes out and is
  recorded only when it equals the listed uid. A pod created after the rewrite
  (its uid was not in the first listing of the rewrite) mounts the new file at
  its start and needs no SIGHUP: it is `fresh` and counts as done.
-/

namespace FlareOperator.ConfSignal

structure PodConf where
  /-- pod name and uid: the incarnation, not the name alone -/
  key : String
  /-- the pod's mounted extra.conf already carries the new content -/
  landed : Bool
  /-- created after the rewrite: it read the new file when it started -/
  fresh : Bool := false
  deriving BEq, Repr

/-- The pods to signal in this tick: landed and not signalled for this rewrite. -/
def toSignal (signalled : List String) (pods : List PodConf) : List PodConf :=
  pods.filter fun p => p.landed && !p.fresh && !signalled.contains p.key

/-- Every listed pod has been signalled for this rewrite, or needs none (an
    empty listing is not complete: nobody was told). -/
def complete (signalled : List String) (pods : List PodConf) : Bool :=
  !pods.isEmpty && pods.all fun p => p.fresh || signalled.contains p.key

/-- Ticks after an ambiguous exec before the single explicit re-signal. -/
def resignalAfterTicks : Nat := 12

/-- Ambiguous attempts: (pod key, tick of the attempt). -/
abbrev Ambiguous := List (String × Nat)

/-- The ambiguous pods due their ONE bounded re-signal: still listed, file
    landed, `resignalAfterTicks` passed, not re-signalled before. -/
def resignalDue (tick : Nat) (amb : Ambiguous) (resent : List String)
    (pods : List PodConf) : List PodConf :=
  pods.filter fun p => p.landed && !p.fresh && !resent.contains p.key &&
    match amb.lookup p.key with
    | some t => t + resignalAfterTicks ≤ tick
    | none => false

/-- The rewrite is finished: everyone signalled and no ambiguous pod still
    waits for its re-signal. -/
def finished (signalled : List String) (amb : Ambiguous) (resent : List String)
    (pods : List PodConf) : Bool :=
  complete signalled pods &&
    pods.all fun p => p.fresh || (amb.lookup p.key).isNone || resent.contains p.key

/-- Before the exec: the pod's uid read now must equal the listed uid. A failed
    read is not a match (nothing was sent: the next tick decides again). -/
def sameIncarnation (listedUid : String) (current : Option String) : Bool :=
  current == some listedUid

/-- Record the attempt BEFORE the exec (never removed: no resend). -/
def recordAttempt (signalled : List String) (key : String) : List String :=
  if signalled.contains key then signalled else signalled ++ [key]

/-- After the exec: the keys also to record. When the uid read after the exec
    is another one, the pod was replaced during the exec and the signal may
    have reached the new pod: it is recorded too, never signalled twice. -/
def afterExecKeys (name listedUid : String) (current : Option String) : List String :=
  match current with
  | some u => if u == listedUid then [] else [s!"{name}|{u}"]
  | none => []

/-- Pause between two pods' signals (ms): the reloads do not land on every pod
    at the same instant. -/
def staggerMs : Nat := 1000

end FlareOperator.ConfSignal

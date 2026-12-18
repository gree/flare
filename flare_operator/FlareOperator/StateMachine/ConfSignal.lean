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
  new pod: it started from the new mount and is signalled once, like the rest.
-/

namespace FlareOperator.ConfSignal

structure PodConf where
  /-- pod name and uid: the incarnation, not the name alone -/
  key : String
  /-- the pod's mounted extra.conf already carries the new content -/
  landed : Bool
  deriving BEq, Repr

/-- The pods to signal in this tick: landed and not signalled for this rewrite. -/
def toSignal (signalled : List String) (pods : List PodConf) : List PodConf :=
  pods.filter fun p => p.landed && !signalled.contains p.key

/-- Every listed pod has been signalled for this rewrite (an empty listing is
    not complete: nobody was told). -/
def complete (signalled : List String) (pods : List PodConf) : Bool :=
  !pods.isEmpty && pods.all fun p => signalled.contains p.key

/-- Pause between two pods' signals (ms): the reloads do not land on every pod
    at the same instant. -/
def staggerMs : Nat := 1000

end FlareOperator.ConfSignal

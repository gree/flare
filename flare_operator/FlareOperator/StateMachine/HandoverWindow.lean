/-
  HandoverWindow.lean — the pure decisions behind the shorter master-absent
  window of an ordered handover (docs/handover-window.md).

  Three small rules, each used by the operator and fixed by unit tests:

  1. DIRECT ADMIN READS. Every `stats` / `history …` request of the handover
     used to be a `kubectl exec` (an API-server round trip of 0.2–0.4 s; about
     25 of them, one after the other, sit inside the window). The operator
     already speaks to flared's port 12121 on the pod IP for the node sync;
     the same port answers `stats` and `history …`. A direct request is used
     only while the pod's address was read by a pod list taken a short time
     ago (`addrMaxAgeMs`), and only an END-terminated reply counts. Anything
     else (no address, an old one, a refused or silent connection, a reply
     with no END) falls back to the `kubectl exec` the operator always used,
     which names the pod. The flared commands involved are idempotent per
     handover id, so a request repeated by the fallback does no harm.

  2. OVERLAPPED STATUS WRITE. The CAS that records `preparing` runs beside
     the prepare's READS (stats of the old master and the replicas). No
     request that changes anything goes out before the write is confirmed
     (`prepareResult`): the write comes before every send, exactly as before;
     only the reads no longer wait for it.

  3. THE LEASE READING THAT A STATUS WRITE LEFT BEHIND stands in for the
     renew-and-read fence of the map publishes, the history write and the
     prepare, while it is young and has time to spare (`leaseStands`): the
     same arithmetic as the status write's own reuse (a lease nobody else can
     take before it expires). Two kubectl calls less per fence.

  4. A POD LIST taken less than `podsListMaxAgeMs` ago serves the next map
     send instead of another `kubectl get pods`.

  5. THE E2E BOUND of the window under history continuation.
-/

import FlareOperator.StateMachine.HandoverDrive

namespace FlareOperator.HandoverWindow

/-- `FLARE_OPERATOR_DIRECT_ADMIN=off` turns the direct reads off (every
    request is a `kubectl exec`, as before); anything else leaves them on. -/
def directEnabled (envValue : Option String) : Bool := envValue != some "off"

/-- The command lines that may go directly: `stats` (read only) and the
    handover's own `history …` / `wal_pin …` requests, each idempotent per
    handover id (a repeat by the exec fallback changes nothing). Every other
    command (`copy_discard`, `rebuild_resume`, `authority …`, …) keeps the
    `kubectl exec` it always used. -/
def directAllowed (cmd : String) : Bool :=
  cmd == "stats" || cmd.startsWith "history " || cmd.startsWith "wal_pin "

/-- How long a pod address read by a pod list may be used for a direct
    request. The handover's fast loop lists the pods every 100 ms; a pod
    replaced meanwhile gets another IP, the old one then refuses or stays
    silent, and the request falls back. -/
def addrMaxAgeMs : Nat := 5000

/-- The address read at `seenMs` is usable at `nowMs`. -/
def addrUsable (seenMs nowMs : Nat) : Bool :=
  seenMs ≤ nowMs && nowMs < seenMs + addrMaxAgeMs

/-- A direct request is made only for an allowed command, a non-empty address
    of a pod that was listed recently, with the direct path on. -/
def useDirect (enabled : Bool) (cmd ip : String) (seenMs nowMs : Nat) : Bool :=
  enabled && directAllowed cmd && !ip.isEmpty && addrUsable seenMs nowMs

/-- A reply is complete when one of its lines is `END` (the same rule as the
    `kubectl exec` path: `statsReplyComplete`). -/
def replyComplete (out : String) : Bool :=
  (out.splitOn "\n").any fun l => (l.trim.replace "\r" "") == "END"

/-- The reply of a direct request: only a complete one is an answer. A reply
    with no END is "not read" (the caller falls back to the exec). -/
def directAnswer (out : String) : Option String :=
  if replyComplete out then some out else none

/-- The result of a prepare whose reads ran beside the `preparing` status
    write: it stands only when the write was confirmed. A failed or unknown
    write discards it (the entry stays as it was and the next tick writes
    again); nothing was sent before the write, so there is nothing to undo. -/
def prepareResult {α : Type} (written : Bool) (r : Option α) : Option α :=
  if written then r else none

/-- May the prepare send its first request (`promote_prepare`)? Only after the
    write of `preparing` was confirmed AND the lease was confirmed after it. -/
def prepareMaySend (written leaseOk : Bool) : Bool := written && leaseOk

/-- The lease reading (holder, expired, duration, age, the ms its call
    started) stands in for a fresh renew-and-read at `nowMs`: it names this
    operator, is not expired, is younger than `leaseReuseMs`, and its time
    left (`leaseRemainingAt`, which counts the call's own delay as elapsed
    and never overstates) is at least the status write's margin
    (`casMarginSec`). Nobody else can take the lease before it expires, so
    this operator is still the holder now. -/
def leaseStands (identity holder : String) (expired : Bool) (dur age startedMs nowMs : Nat) : Bool :=
  holder == identity && !expired && HandoverDrive.leaseReusable startedMs nowMs
    && HandoverDrive.leaseRemainingAt dur age startedMs nowMs ≥ (HandoverDrive.casMarginSec : Int)

/-- A pod list read at `listedMs` may serve a map send at `nowMs` within
    `podsListMaxAgeMs`: a pod replaced since then misses (or refuses) that
    send, and is sent the live map by its registration or the pass, as when
    it is replaced just after a fresh list. -/
def podsListMaxAgeMs : Nat := 1000

def podsListUsable (listedMs nowMs : Nat) : Bool :=
  listedMs ≤ nowMs && nowMs < listedMs + podsListMaxAgeMs

/-- The bound (ms) the E2E puts on a master-absent window under history
    continuation, from the clients' wait `writeWaitMs` = W. It was 3/4 of W:
    seven runs measured 6.9–12.4 s, with the continuation prepare, the
    promotion gates and five status writes inside the window, each a
    `kubectl exec` / API call in sequence. The window is now the V1 publish and
    the drain proof, the prepare, the V2 commit and its two publishes, the
    reads on the pod's own port and the status writes beside the reads: the
    expectation is 4–6 s on a runner of the earlier 6.9 s group. The bound is
    W/2, the ordinary one (a slow runner of the old 12.4 s group must now pass
    with margin, a return to the old sequence must not); it is to be lowered
    to the measured maximum plus margin once the E2E runs of this change are
    in. The goal of 2 s is NOT reached by this change: the prepare must read
    the old master's last sequence after V1 (docs/handover-window.md). -/
def continuationWindowBoundMs (writeWaitMs : Nat) : Nat := writeWaitMs / 2

/-- THE REQUIRED PARTICIPANTS of a window's map sends. A send of V1 or V2 inside
    the master-absent window ends when the participants that the protocol needs
    have answered; any other pod gets `stragglerMs` more and is then left to the
    retry the pending flag already keeps (the pass re-sends the version to every
    pod until all confirm it; a pod that misses the first send is on the live
    map by that retry, by its registration or by the audit, as before).

    V1 (demote): the old master (`fence_report` waits for it to apply V1), the
    successor and the prepared replicas (the window's participants: the records
    of the window are on them). V2 (promote): the successor (it becomes master
    only on the version it was armed for) and the sealed replicas (the records
    that make the continuation lossless). The old master is NOT required for V2:
    it is fenced under the window's generation, has applied V1 and is leaving;
    its V2 is a proxy map that the retry delivers. -/
def requiredV1 (oldMaster successor : String) (prepared : List String) : List String :=
  (oldMaster :: successor :: prepared).eraseDups

def requiredV2 (successor : String) (sealed : List String) : List String :=
  (successor :: sealed).eraseDups

/-- How long a send waits for the pods that are not required once every
    required pod has answered (ms). -/
def stragglerMs : Nat := 200

/-- The send of a map may stop waiting. `required = none`: every target
    counts (the ordinary send waits for all, bounded by its own deadlines).
    `requiredDoneAt` = the time every required target had finished. -/
def sendMayStop (required : Option (List String)) (allFinished : Bool)
    (requiredDoneAt : Option Nat) (now : Nat) : Bool :=
  allFinished ||
    match required, requiredDoneAt with
    | some _, some t => now ≥ t + stragglerMs
    | _, _ => false

/-- The required participants all confirmed: every required key is among the
    keys that were sent and reply-confirmed. `none` = no required set: the
    send's own `confirmed` decides. -/
def requiredConfirmed (required : Option (List String)) (confirmedKeys : List String)
    (allConfirmed : Bool) : Bool :=
  match required with
  | none => allConfirmed
  | some ks => allConfirmed || (!ks.isEmpty && ks.all confirmedKeys.contains)

/-- The bound (ms) the E2E puts on a master-absent window of the 100 ms
    window sequence (FLARE_OPERATOR_HANDOVER_WINDOW=on; design
    docs/design-handover-window-100ms.md). The goal is 100 ms-class; with plan
    A of S4-2 (the status write of `promoting` and the ConfigMap write still
    inside the window) the expectation on kind is 100–600 ms and on a runner
    under load up to about 1.5 s, so the bound is the agreed 2 s ceiling of S1
    — the E2E REPORTS max and p99 and this bound is to be lowered to the
    measured maximum plus margin when the kind runs are in. -/
def windowBoundMs : Nat := 2000

/-- THE ORDINARY SEQUENCE's promotion decision made before V1 stands in the
    window only when V2 takes the version it was decided for (`expected` =
    live + 2 at the decision, V2 commits on `base` = the live version then, +1),
    the successor reads the same pod, process and copy, and that reading still
    allows the commit decision. `none` = it stands; `some why` = it does not and
    the full gates run. -/
def legacyDecisionStands (expected base : Nat) (sameBinding allowed : Bool) : Option String :=
  if expected != base + 1 then some s!"the map version moved (decided for v{expected}, V2 would be v{base + 1})"
  else if !sameBinding then some "the successor's pod, process or copy changed since the decision"
  else if !allowed then some "the successor's reading no longer allows the promotion"
  else none

end FlareOperator.HandoverWindow

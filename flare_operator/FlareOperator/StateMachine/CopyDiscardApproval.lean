/-
  Copy retention, explicit approvals (docs/design-copy-retention.md §7):
  `FlareCopyDiscardApproval` names ONE copy on ONE pod of ONE cluster and is
  used ONCE. Pure decisions here (unit tested); the operator relays a valid
  approval to that pod's flared (`copy_discard <requestId> <operation>
  <copyId>`), which records the request id before deleting anything and
  answers a repeat from its record, and writes the result to the status.
-/

namespace FlareOperator.CopyDiscardApproval

structure Approval where
  name : String
  clusterUID : String
  podUID : String
  copyId : String
  requestId : String
  operation : String
  expiresAt : String      -- RFC 3339, UTC ("...Z")
  phase : String := ""    -- status.phase ("" = not decided yet)
  attempt : Nat := 0
  /-- `left-rebuild` / `left-discard` only: the window (hid) the frozen copy's evidence names ("" = a copy with no window, e.g. a broken one) -/
  leftHid : String := ""
  /-- `left-rebuild` / `left-discard` only: the guard state / marker state the approval was given for (stats `left_guard`, before the `:`) -/
  leftReason : String := ""
  deriving Repr, BEq

def operations : List String := ["discard-retained", "discard-quarantine", "discard-before-copy"]

/-- The human-approved exit of an old master the continuation froze (docs/design-old-master-continuation.md section 8.2,
    flared `history left_exit`): the same approval type, a different relay. `left-rebuild` retains the copy and builds a
    new one; `left-discard` discards it and rebuilds. Neither continues the old master. -/
def leftOperations : List String := ["left-rebuild", "left-discard"]

def isLeftOperation (op : String) : Bool := leftOperations.contains op

/-- flared's name of the operation (`history left_exit <id> rebuild|discard ...`) -/
def leftFlaredOperation (op : String) : String := if op == "left-rebuild" then "rebuild" else "discard"

/-- Tokens go onto flared's text protocol: a conservative character set. -/
def validToken (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 128 && s.all (fun c => c.isAlphanum || c == ':' || c == '-' || c == '_' || c == '.')

inductive Verdict where
  | skip                    -- decided already, or another cluster's approval
  | expire
  | refuse (reason : String)
  | send (pod : String)
  deriving Repr, BEq

/-- `nowUtc` and `expiresAt` are both RFC 3339 UTC with a trailing Z, so they
    compare as strings. `podByUid` finds this cluster's flared pod by UID. -/
def decide (a : Approval) (clusterUID nowUtc : String) (podByUid : String → Option String) : Verdict :=
  if a.phase != "" && a.phase != "Pending" then .skip
  else if a.clusterUID != clusterUID then .skip
  else if !operations.contains a.operation && !isLeftOperation a.operation then .refuse s!"unknown operation {a.operation}"
  else if !validToken a.requestId || !validToken a.copyId || !validToken a.podUID then .refuse "malformed requestId, copyId or podUID"
  else if isLeftOperation a.operation && (!validToken a.leftReason || (!a.leftHid.isEmpty && !validToken a.leftHid)) then
    .refuse "a left-* approval names the guard state it was given for (leftReason) and, if the copy has one, its window (leftHid)"
  else if !isLeftOperation a.operation && (!a.leftHid.isEmpty || !a.leftReason.isEmpty) then
    .refuse "leftHid / leftReason belong to the left-* operations only"
  else if a.expiresAt.isEmpty || !(a.expiresAt.endsWith "Z") then .refuse "expiresAt must be an RFC 3339 UTC time (…Z)"
  else if a.expiresAt ≤ nowUtc then .expire
  else match podByUid a.podUID with
    | none => .refuse "no flared pod of this cluster has this UID (replaced or gone)"
    | some pod => .send pod

/-- flared's answer → (phase, reason). `none` = no complete answer: the
    approval stays Pending and is sent again (flared answers a repeat from its
    record, so it never runs twice). -/
def classify (reply : Option String) : String × String :=
  match reply with
  | none => ("Pending", "no complete answer from flared; sent again (a repeat is answered from flared's record)")
  | some r =>
    if r == "applied" || r == "already:applied" then ("Applied", r)
    else if r.startsWith "refused:" || r.startsWith "already:refused:" then ("Refused", r)
    else if r == "already:started" then
      ("Unknown", "flared recorded the start but not the outcome (it stopped in between); it is not run again — inspect the pod")
    else ("Failed", r)

/-- The `copy_discard_result` value from flared's reply (STAT line, then END). -/
def parseReply (out : String) : Option String :=
  let lines := (out.splitOn "\n").map (fun l => (l.replace "\r" "").trim)
  if !lines.contains "END" then none
  else (lines.findSome? fun l =>
    if l.startsWith "STAT copy_discard_result " then some (l.drop "STAT copy_discard_result ".length) else none)

/-- Days since 1970-01-01 of a civil date (proleptic Gregorian; Howard Hinnant's algorithm). -/
def daysFromCivil (y : Int) (m d : Nat) : Int :=
  let y' : Int := if m ≤ 2 then y - 1 else y
  let era : Int := (if y' ≥ 0 then y' else y' - 399) / 400
  let yoe : Int := y' - era * 400
  let mp : Int := if m > 2 then (m : Int) - 3 else (m : Int) + 9
  let doy : Int := (153 * mp + 2) / 5 + (d : Int) - 1
  let doe : Int := yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468

/-- `YYYY-MM-DDTHH:MM:SSZ` (the form `decide` requires) as milliseconds since the epoch; `none` for anything else. flared compares
    the number with its own wall clock (`left_rejoin::check_exit`: `now_ms >= expires_ms` is `expired`). -/
def expiresMs (t : String) : Option Nat :=
  if t.length != 20 || !t.endsWith "Z" then none else
  let cs := t.toList
  let digits := fun (from_ len : Nat) => ((cs.drop from_).take len).all Char.isDigit
  if !(digits 0 4 && digits 5 2 && digits 8 2 && digits 11 2 && digits 14 2 && digits 17 2)
      || cs[4]? != some '-' || cs[7]? != some '-' || cs[10]? != some 'T' || cs[13]? != some ':' || cs[16]? != some ':' then none else
  let num := fun (from_ len : Nat) => (String.mk ((cs.drop from_).take len)).toNat!
  let mo := num 5 2
  let dd := num 8 2
  if mo < 1 || mo > 12 || dd < 1 || dd > 31 || num 11 2 > 23 || num 14 2 > 59 || num 17 2 > 60 then none else
  let days := daysFromCivil (num 0 4) mo dd
  let secs : Int := days * 86400 + (num 11 2 : Int) * 3600 + (num 14 2 : Int) * 60 + (num 17 2 : Int)
  if secs < 0 then none else some (secs.toNat * 1000)

/-- The line the operator sends for a left-* approval:
    `history left_exit <approval_id> <operation> <pod_uid> <copy_id> <hid|-> <reason> <expires_ms>`
    (src/lib/left_rejoin.h `exit_request`). The approval id is the request id, which flared remembers (once). -/
def leftExitLine (a : Approval) (expires : Nat) : String :=
  s!"history left_exit {a.requestId} {leftFlaredOperation a.operation} {a.podUID} {a.copyId} {if a.leftHid.isEmpty then "-" else a.leftHid} {a.leftReason} {expires}"

/-- flared's answer to `history left_exit` → (phase, reason). `released` is the one success (the freeze ended and the copy is on
    the ordinary rebuild / discard-before-copy path); `refused:spent` means this approval id was used before — the first send may
    have been applied and its record lost, so it is `Unknown`, not retried. No complete answer stays `Pending`. -/
def classifyLeft (reply : Option String) : String × String :=
  match reply with
  | none => ("Pending", "no complete answer from flared; sent again (flared accepts an approval id once)")
  | some r =>
    if r == "released" then ("Applied", r)
    else if r == "refused:spent" then
      ("Unknown", "flared says this approval id was already used: an earlier send may have been applied and its record lost — inspect the pod")
    else if r.startsWith "refused:" then ("Refused", r)
    else ("Failed", r)

/-- The `history_result` value from flared's reply (STAT line, then END). -/
def parseHistoryReply (out : String) : Option String :=
  let lines := (out.splitOn "\n").map (fun l => (l.replace "\r" "").trim)
  if !lines.contains "END" then none
  else (lines.findSome? fun l =>
    if l.startsWith "STAT history_result " then some (l.drop "STAT history_result ".length) else none)

end FlareOperator.CopyDiscardApproval

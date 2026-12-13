/-
  StateMachine/CountGate.lean — the machine gate of the durable live-key count
  (docs/design-durable-key-count.md rev3, section 5.7). Pure: no IO.

  Why it exists. An old flared (no merge operator on the default family) that
  replays a WAL holding Merge records opens successfully and silently drops the
  WAL from the first Merge on (T0 E5). One reader nobody verified is therefore a
  data-loss path, so "every reader of the DB or its WAL reports count_cap >= 1"
  is CHECKED BY CODE before the first Merge can exist, and re-checked whenever the
  reader set changes. S1 ships this without emission: `durable-count` is refused
  while any reader is unknown or below the floor, and the verified floor is
  recorded in `status.countFloor`.

  count_cap (5.7.1): 0 = pre-S1 or unknown, 1 = S1 (operator on every open path,
  receive-side strip), 2 = S2 emission. It is reported by the reader itself (a
  running flared: `STAT count_cap <n>` in `stats`) or by an immutable artifact tied
  to the image DIGEST (the image label `flare.io/count-cap`, carried to the
  operator as the chart's digest table `countGate.images`). Never a tag name.

  Evidence rules (an entry that breaks one is UNKNOWN, and one unknown closes the gate):
    - a pod: the stats reply was read; its evidence is not older than `maxAgeSec`;
      a flared whose stats carry no `count_cap` line is a known 0 (pre-S1), not unknown;
      and when its image digest is in the table the two agree (a contradiction is unknown);
    - an image (template, rollback target, backup/restore tool, migration template):
      a digest reference present in the table; a tag-only reference or a digest the
      table does not hold is unknown; an empty rollback image is unknown;
    - an external WAL consumer: an inventory entry with evidence, a cap, and
      "tolerates Merge/counter-namespace operations";
    - the inventory is accepted (`inventoryAcceptedRev == inventoryRev > 0`);
    - the evidence was gathered for the spec generation being judged.
-/
import Lean.Data.Json

namespace FlareOperator.CountGate

open Lean (Json)

/-- the capability every reader needs before the first Merge is emitted (S1) -/
def floorWanted : Nat := 1

/-- how old pod evidence may be (design 5.7.2 `countFloor.maxAge`, default 10 min) -/
def defaultMaxAgeSec : Nat := 600

/-- the chart's table: image digest → count_cap baked into that image as the
    label `flare.io/count-cap` -/
structure ImageCap where
  digest : String
  cap : Nat
  deriving Repr, BEq

/-- one flared pod, as the operator read it this pass -/
structure PodReport where
  name : String
  /-- containerStatuses[].imageID (a digest reference), "" = not known -/
  imageId : String
  /-- the `count_cap` of its stats: none = the stats could not be read -/
  cap : Option Nat
  /-- seconds since the stats were read (0 = this pass) -/
  ageSec : Nat := 0
  deriving Repr, BEq

/-- an image that something other than a running pod would start -/
structure ImageRef where
  /-- template | rollbackImage | backup | restore | migration -/
  kind : String
  name : String
  image : String
  deriving Repr, BEq

/-- one external consumer of the WAL / archive / replication stream (5.7.4) -/
structure Consumer where
  name : String
  owner : String := ""
  /-- how it reads: replication stream | WAL files | checkpoint open -/
  how : String := ""
  image : String := ""
  cap : Option Nat := none
  evidence : String := ""
  toleratesMerge : Bool := false
  deriving Repr, BEq

/-- `spec.countGate` and the requested flag -/
structure Spec where
  /-- `spec.durableCount.enabled` (S1, kept readable: it is no longer needed and is not an
      operator-facing switch of S2): someone asks for the counter to be on -/
  durableCount : Bool := false
  /-- `spec.countGate` is present: the cluster configured the gate's inputs, so the operator
      enables the counter by itself once the gate is open (docs/durable-key-count-s2.md) -/
  gateConfigured : Bool := false
  rollbackImage : String := ""
  images : List ImageCap := []
  consumers : List Consumer := []
  inventoryRev : Nat := 0
  inventoryAcceptedRev : Nat := 0
  maxAgeSec : Nat := defaultMaxAgeSec
  /-- table entries / consumers that did not parse: they were dropped, and the
      gate says so instead of silently trusting what is left -/
  malformed : Nat := 0
  deriving Repr, BEq

/-- the counter is wanted: configured inputs, or the S1 request -/
def Spec.requested (s : Spec) : Bool := s.durableCount || s.gateConfigured

structure Input where
  generation : Nat
  observedGeneration : Nat
  pods : List PodReport
  refs : List ImageRef
  spec : Spec
  deriving Repr

/-- one reader of the result: cap = none is UNKNOWN, `why` says what is missing -/
structure Entry where
  kind : String
  name : String
  cap : Option Nat
  /-- stats | annotation | inventory | none -/
  source : String
  why : String := ""
  deriving Repr, BEq

structure Result where
  readers : List Entry
  /-- the minimum cap over every reader; 0 while any is unknown -/
  verifiedCap : Nat
  unknown : List Entry
  gateOpen : Bool
  deriving Repr

/-! ## Digests -/

private def isHex (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- `sha256:` and 64 lower-case hex digits -/
def isSha256 (s : String) : Bool :=
  s.startsWith "sha256:" && (s.drop 7).length == 64 && (s.drop 7).all isHex

/-- The digest an image reference pins (`repo@sha256:...`, or a bare
    `sha256:...` as a container's imageID can be); none for a tag-only
    reference — a tag can move, so it is never evidence. -/
def digestOf (image : String) : Option String :=
  match image.splitOn "@" with
  | [_, d] => if isSha256 d then some d else none
  | [d] => if isSha256 d then some d else none
  | _ => none

def tableCap (table : List ImageCap) (digest : String) : Option Nat :=
  (table.find? (·.digest == digest)).map (·.cap)

/-! ## Reading what the readers say -/

/-- `STAT count_cap <n>` of a stats reply. A complete reply without the line is a
    flared from before S1: a known 0. A reply that does not end with END (cut off)
    or is empty is unknown (none). -/
def parseStatsCap (reply : String) : Option Nat :=
  let lines := (reply.splitOn "\n").map fun l => (l.replace "\r" "").trim
  let complete := lines.any (· == "END")
  let cap : Option Nat := lines.findSome? fun l =>
    match (l.splitOn " ").filter (· != "") with
    | ["STAT", "count_cap", v] => v.toNat?
    | _ => none
  match cap with
  | some n => some n
  | none => if complete && lines.any (·.startsWith "STAT ") then some 0 else none

/-- The count_cap an image config's labels carry (`flare.io/count-cap`). -/
def labelCap (labels : Json) : Option Nat :=
  match labels.getObjVal? "flare.io/count-cap" with
  | .ok (Json.str s) => s.trim.toNat?
  | .ok (Json.num n) => n.toString.toNat?
  | _ => none

/-! ## The entries -/

private def unknown (kind name source why : String) : Entry :=
  { kind, name, cap := none, source, why }

def podEntry (table : List ImageCap) (maxAge : Nat) (p : PodReport) : Entry :=
  match p.cap with
  | none => unknown "pod" p.name "stats" "its stats could not be read"
  | some c =>
    if p.ageSec > maxAge then
      unknown "pod" p.name "stats" s!"its stats are {p.ageSec} s old (limit {maxAge} s)"
    else
      match (digestOf p.imageId).bind (tableCap table) with
      | some t =>
        if t != c then
          unknown "pod" p.name "stats" s!"its stats say count_cap {c} but the image table says {t} for its image"
        else { kind := "pod", name := p.name, cap := some c, source := "stats" }
      | none => { kind := "pod", name := p.name, cap := some c, source := "stats" }

def imageEntry (table : List ImageCap) (r : ImageRef) : Entry :=
  if r.image.isEmpty then
    unknown r.kind r.name "annotation" (if r.kind == "rollbackImage" then "no rollback image is recorded" else "no image reference")
  else
    match digestOf r.image with
    | none => unknown r.kind r.name "annotation" s!"{r.image} is a tag, not a digest: a tag can move, it is no evidence"
    | some d =>
      match tableCap table d with
      | none => unknown r.kind r.name "annotation" s!"the image table has no entry for {d}"
      | some c => { kind := r.kind, name := r.name, cap := some c, source := "annotation" }

def consumerEntry (table : List ImageCap) (c : Consumer) : Entry :=
  if c.evidence.isEmpty then
    unknown "consumer" c.name "inventory" "the inventory entry has no evidence"
  else
    let fromImage := (digestOf c.image).bind (tableCap table)
    match c.cap.orElse fun _ => fromImage with
    | none => unknown "consumer" c.name "inventory" "the inventory entry names no count_cap"
    | some cap =>
      if !c.toleratesMerge then
        { kind := "consumer", name := c.name, cap := some 0, source := "inventory",
          why := "it does not tolerate Merge / counter-namespace operations" }
      else { kind := "consumer", name := c.name, cap := some cap, source := "inventory" }

/-! ## The gate -/

/-- Every reader judged; the gate is open only with no unknown reader, every cap at
    or above the floor, a pod and a template present, the inventory accepted and the
    evidence gathered for the current generation. -/
def evaluate (i : Input) : Result :=
  let table := i.spec.images
  let pods := i.pods.map (podEntry table i.spec.maxAgeSec)
  let rollback : ImageRef := { kind := "rollbackImage", name := "rollbackImage", image := i.spec.rollbackImage }
  let refs := (i.refs.filter (·.kind != "rollbackImage")) ++ [rollback]
  let imgs := refs.map (imageEntry table)
  let cons := i.spec.consumers.map (consumerEntry table)
  let structural : List Entry :=
    (if i.pods.isEmpty then [unknown "pod" "(none)" "stats" "no flared pod was reported"] else []) ++
    (if i.refs.any (·.kind == "template") then []
     else [unknown "template" "(none)" "annotation" "the pod template's image was not read"]) ++
    (if i.spec.inventoryRev > 0 && i.spec.inventoryAcceptedRev == i.spec.inventoryRev then []
     else [unknown "inventory" "consumers" "inventory"
            s!"the external consumer inventory is not accepted (rev {i.spec.inventoryRev}, accepted {i.spec.inventoryAcceptedRev})"]) ++
    (if i.spec.malformed == 0 then []
     else [unknown "inventory" "spec.countGate" "inventory"
            s!"{i.spec.malformed} entr(ies) of spec.countGate did not parse and were dropped"]) ++
    (if i.observedGeneration == i.generation then []
     else [unknown "generation" "spec" "none"
            s!"the evidence is for generation {i.observedGeneration}, the spec is at {i.generation}"])
  let readers := pods ++ imgs ++ cons ++ structural
  let unk := readers.filter (·.cap.isNone)
  let caps := readers.filterMap (·.cap)
  let minCap := match caps with
    | [] => 0
    | c :: cs => cs.foldl min c
  let verified := if unk.isEmpty then minCap else 0
  { readers, verifiedCap := verified, unknown := unk,
    gateOpen := unk.isEmpty && !readers.isEmpty && decide (floorWanted ≤ verified) }

/-- Readers that stop the gate: unknown, or below the floor (named, with why). -/
def blockers (r : Result) : List Entry :=
  r.readers.filter fun e => e.cap.isNone || (e.cap.getD 0 < floorWanted)

def Entry.describe (e : Entry) : String :=
  let c := match e.cap with
    | some n => s!"count_cap {n}"
    | none => "unknown"
  let w := if e.why.isEmpty then "" else s!" ({e.why})"
  s!"{e.kind} {e.name}: {c}{w}"

/-- Why `durable-count=on` is refused (empty = it may move), naming every blocker. -/
def refusal (r : Result) : String :=
  if r.gateOpen then ""
  else String.intercalate "; " ((blockers r).map Entry.describe)

/-- `on` may be reached only through an open gate. -/
def mayEnable (r : Result) : Bool := r.gateOpen

/-- While the counter is ON, any reader that is not proven at the floor is refused
    (5.7.3 item 2): a template edit, a rollback image, a new backup or consumer
    below it. Returns the readers that break the rule. -/
def refuseWhileOn (on : Bool) (after : Result) : List Entry :=
  if on then blockers after else []

/-- The StatefulSet / pod template update a reviewed object asks for, judged against
    the table while the counter is on: refused when any image it names is not a
    digest reference at or above the floor. (None = allowed.) -/
def templateUpdateRefusal (on : Bool) (table : List ImageCap) (images : List String) : Option String :=
  if !on then none
  else
    let bad := images.filterMap fun img =>
      let e := imageEntry table { kind := "template", name := "template", image := img }
      if e.cap.getD 0 < floorWanted then some s!"{img}: {if e.why.isEmpty then "below count_cap 1" else e.why}" else none
    if bad.isEmpty then none
    else some s!"durable count is on: the template would start a reader below the floor ({String.intercalate "; " bad}); lowering it needs the purge proof (DowngradeState)"

/-! ## What the node guard may rely on between two passes

  The guard (template admission) never reads the cluster itself: it relies on the
  last pass. That memory is a state with an explicit UNKNOWN. Any pass that fails or
  cannot say (a list failure, a pod set or incarnation that moved, an API error)
  makes it unknown at once; it is `known` again only by a later complete pass; and
  a known state is not used once it is older than `viewMaxAgeMs`. -/

/-- how long one pass may be relied on: three of the 60 s passes -/
def viewMaxAgeMs : Nat := 180000

inductive GateView where
  /-- no complete pass since the last failure (or since start) -/
  | unknown (why : String)
  /-- the last pass was complete, at `since` (mono ms): is the counter requested ON,
      and the digest table (a cluster that never mentions the gate: off, empty) -/
  | known (on : Bool) (table : List ImageCap) (since : Nat)
  deriving Repr, BEq

def GateView.initial : GateView := .unknown "no complete pass of the count gate yet"

instance : Inhabited GateView := ⟨GateView.initial⟩

/-- is the counter requested ON, as far as the last complete pass says -/
def GateView.requested : GateView → Bool
  | .known on _ _ => on
  | .unknown _ => false

/-- The evidence a pass stands on, or why none: expired also when `since` is in the future. -/
def GateView.fresh (v : GateView) (nowMs : Nat) : Bool :=
  match v with
  | .known _ _ since => since ≤ nowMs && nowMs ≤ since + viewMaxAgeMs
  | .unknown _ => false

/-- The Result that stands for a pass that could not be completed: nothing is
    verified and the gate is closed. -/
def unknownResult (why : String) : Result :=
  let e : Entry := { kind := "pass", name := "readers", cap := none, source := "none", why := s!"the observation pass failed: {why}" }
  { readers := [e], verifiedCap := 0, unknown := [e], gateOpen := false }

def emptyInput : Input :=
  { generation := 0, observedGeneration := 0, pods := [], refs := [], spec := {} }

/-- One pass → the next view and, when the cluster uses the gate (or the pass
    failed), the Result to record. A failed pass is unknown immediately and
    whatever stood before is dropped. -/
def stepPass (pass : Except String (Input × Bool)) (nowMs : Nat) : GateView × Option (Result × Input) :=
  match pass with
  | .error e => (.unknown e, some (unknownResult e, emptyInput))
  | .ok (i, false) => (.known false [] nowMs, none)
  | .ok (i, true) => (.known i.spec.requested i.spec.images nowMs, some (evaluate i, i))

/-- The view after the pass's task raised an exception (the task's catch): the
    earlier known view is dropped at once, so admission asks the live CR. -/
def failedView (why : String) : GateView := .unknown s!"the observation pass raised: {why}"

/-- The view a pass that started at `startedMs` and has not finished by `nowMs`
    leaves behind: past the bound it is unknown (stuck, hung read), however
    the previous view looked. Within the bound it is unchanged. -/
def stuckView (v : GateView) (startedMs nowMs : Nat) : GateView :=
  if startedMs + viewMaxAgeMs < nowMs then
    .unknown s!"the observation pass has not finished within {viewMaxAgeMs / 1000} s"
  else v

/-- Does the last complete pass say the cluster uses the gate at all? (A failed
    pass drops this: the status of a cluster that never used it is not touched.) -/
def GateView.mentions : GateView → Bool
  | .known on table _ => on || !table.isEmpty
  | .unknown _ => false

/-- What a view that cannot be relied on does: `live` is the durable-count request
    read from the CR at the moment of the admission. -/
def staleRefusal (live : Option Bool) (msg : String) : Option String :=
  match live with
  | some false => none
  | _ => some msg

/-- The template update a reviewed object asks for, judged on the view.
    A fresh known view decides as `templateUpdateRefusal`. Without fresh evidence
    (unknown at start or after a failed pass, or expired) the view cannot say, so
    `live` decides: `some false` (durable count is not requested; the cluster does
    not use the counter) admits, so a cluster without the feature is never blocked
    by the gate's own availability; `some true` refuses (the gate state is unknown
    while the counter is on or being turned on), and `none` (the CR cannot be read
    either) refuses. (None = allowed.) -/
def viewRefusal (v : GateView) (nowMs : Nat) (images : List String) (live : Option Bool := none) : Option String :=
  match v with
  | .known on table _ =>
    if v.fresh nowMs then templateUpdateRefusal on table images
    else staleRefusal live "the durable-count gate evidence is expired; template updates are refused until a fresh complete pass"
  | .unknown why =>
    staleRefusal live s!"the durable-count gate state is unknown ({why}); template updates are refused until a complete pass"

/-! ## Downgrade (5.7.5)

  clean -> emitting -> purging -> purgedVerified -> clean. The old binary is kept
  off the DB by the operator refusing a template / rollback image below the floor
  until EVERY node has reported the purge verified. -/

inductive DowngradeState where
  | clean | emitting | purging | purgedVerified
  deriving Repr, BEq, DecidableEq

def DowngradeState.name : DowngradeState → String
  | .clean => "clean" | .emitting => "emitting" | .purging => "purging" | .purgedVerified => "purged-verified"

/-- One node's report: `STAT count_purge verified <seqno>` (and the file COUNT_PURGE_VERIFIED). -/
structure PurgeReport where
  node : String
  verified : Bool
  deriving Repr, BEq

/-- Every node of the cluster reported a verified purge (and there is at least one). -/
def allVerified (nodes : List String) (reports : List PurgeReport) : Bool :=
  !nodes.isEmpty && nodes.all fun n => reports.any fun r => r.node == n && r.verified

/-- The only steps: emitting -> purging (emission disabled first), purging ->
    purgedVerified (only with every node verified), purgedVerified -> clean (the floor
    is lowered). Anything else keeps the state. -/
def downgradeStep (s : DowngradeState) (emissionOff : Bool) (nodes : List String)
    (reports : List PurgeReport) : DowngradeState :=
  match s with
  | .emitting => if emissionOff then .purging else .emitting
  | .purging => if allVerified nodes reports then .purgedVerified else .purging
  | .purgedVerified => .clean
  | .clean => .clean

/-- An image below the floor may be admitted only when no Merge can be on disk. -/
def mayLowerFloor (s : DowngradeState) : Bool := s == .clean || s == .purgedVerified

/-! ## Status (`status.countFloor`, 5.7.2) -/

def Entry.toJson (e : Entry) : Json :=
  Json.mkObj ([("kind", Json.str e.kind), ("name", Json.str e.name), ("source", Json.str e.source)]
    ++ (match e.cap with | some n => [("cap", Json.num n)] | none => [])
    ++ (if e.why.isEmpty then [] else [("why", Json.str e.why)]))

/-- The record the operator writes. `markerEnforced` lists which reader paths the
    marker column family stops (E10, 5.7.5): the flared main open yes, the read-only
    all-families probe and the WAL archive replay no (gate only). -/
def Result.toStatusJson (r : Result) (i : Input) (observedAt : String) : Json :=
  Json.mkObj [
    ("verifiedCap", Json.num r.verifiedCap),
    ("gate", Json.str (if r.gateOpen then "open" else "refused")),
    ("observedAt", Json.str observedAt),
    ("observedGeneration", Json.num i.observedGeneration),
    ("readers", Json.arr (r.readers.map Entry.toJson).toArray),
    ("unknown", Json.arr (r.unknown.map Entry.toJson).toArray),
    ("inventoryRev", Json.num i.spec.inventoryRev),
    ("markerEnforced", Json.mkObj [
      ("flared-open", Json.bool true),
      ("readonly-probe", Json.bool false),
      ("wal-replay", Json.bool false)])]

/-- Condition `DurableCountGate`: type, status, reason, message. S1 has no emission,
    so even an open gate only says the counter MAY be turned on by a later stage. -/
def conditionType : String := "DurableCountGate"

def Result.conditionStatus (r : Result) : String := if r.gateOpen then "True" else "False"

def Result.conditionReason (r : Result) (requested : Bool) : String :=
  if r.gateOpen then "ReadersVerified"
  else if requested then "DurableCountRefused" else "ReadersNotVerified"

def Result.conditionMessage (r : Result) : String :=
  if r.gateOpen then
    s!"every reader reports count_cap >= {floorWanted} (floor {r.verifiedCap}, {r.readers.length} reader(s)); the operator enables the counter pod by pod"
  else
    s!"durable-count is refused: {refusal r}"


/-! ## Discovery (what `kubectl get ... -o json` says)

  Every resource of a cluster carries `flare.gree.net/cluster`, the migration's carry
  `flare.gree.net/migration`; the pods' own images are read from their containerStatuses.
  The parsing is pure so a test feeds it the real shapes. -/

private def objStr (j : Json) (k : String) : String :=
  ((j.getObjValAs? String k).toOption).getD ""

private def arrOf (j : Json) (k : String) : List Json :=
  (((j.getObjVal? k).toOption.bind fun x => x.getArr?.toOption).getD #[]).toList

/-- The pod spec inside a workload: a CronJob nests it one level deeper. -/
private def podSpecOf (kind : String) (item : Json) : Json :=
  let spec := item.getObjValD "spec"
  if kind == "CronJob" then
    ((((spec.getObjValD "jobTemplate").getObjValD "spec").getObjValD "template").getObjValD "spec")
  else
    ((spec.getObjValD "template").getObjValD "spec")

/-- Which reader a workload is: the pod template of a StatefulSet, a backup tool
    (CronJob, the WAL archive Deployment), a restore Job; a workload of a migration
    is a `migration` reader. An operator's own Deployment opens no DB: none. -/
def workloadKind (kind : String) (item : Json) (migration : Bool) : Option String :=
  let labels := (item.getObjValD "metadata").getObjValD "labels"
  if objStr labels "app.kubernetes.io/component" == "operator" then none
  else if migration then some "migration"
  else match kind with
    | "StatefulSet" => some "template"
    | "CronJob" => some "backup"
    | "Job" => some "restore"
    | "Deployment" => some "backup"
    | _ => none

/-- Every container and init container image of the items of one `kubectl get` list. -/
def parseWorkloadImages (list : Json) (migration : Bool) : List ImageRef :=
  (arrOf list "items").flatMap fun item =>
    let kind := objStr item "kind"
    match workloadKind kind item migration with
    | none => []
    | some rk =>
      let name := objStr (item.getObjValD "metadata") "name"
      let ps := podSpecOf kind item
      (arrOf ps "initContainers" ++ arrOf ps "containers").map fun c =>
        { kind := rk, name := s!"{kind}/{name}/{objStr c "name"}", image := objStr c "image" }

/-- Pod name → imageID of its flared container (the first container: the chart's flared). -/
def parsePodImageIds (list : Json) : List (String × String) :=
  (arrOf list "items").filterMap fun item =>
    let name := objStr (item.getObjValD "metadata") "name"
    match arrOf (item.getObjValD "status") "containerStatuses" with
    | c :: _ => if name.isEmpty then none else some (name, objStr c "imageID")
    | [] => none

/-- One pod incarnation as ONE list item says it: name, UID and the flared
    container's imageID / containerID. A pod re-created under the same name has a new
    UID; a restarted container with a new image has a new imageID / containerID. -/
structure PodIdent where
  name : String
  uid : String := ""
  imageId : String := ""
  containerId : String := ""
  deriving Repr, BEq

/-- Every field present: only such an incarnation may use or fill the cap cache. -/
def PodIdent.complete (p : PodIdent) : Bool :=
  !p.name.isEmpty && !p.uid.isEmpty && !p.imageId.isEmpty && !p.containerId.isEmpty

/-- The incarnations of one pod list, every field from the same item (never joined
    by name across two reads). A missing field stays "" (not complete). -/
def parsePodIdents (list : Json) : List PodIdent :=
  (arrOf list "items").filterMap fun item =>
    let md := item.getObjValD "metadata"
    let name := objStr md "name"
    if name.isEmpty then none
    else
      let c := (arrOf (item.getObjValD "status") "containerStatuses").headD Json.null
      some { name, uid := objStr md "uid", imageId := objStr c "imageID", containerId := objStr c "containerID" }

/-- cached stats read: the incarnation it was read from, the cap (none = unreadable), mono ms -/
abbrev CapCache := List (PodIdent × Option Nat × Nat)

/-- The cached read of exactly this incarnation (every field equal and present). -/
def cachedRead (cache : CapCache) (id : PodIdent) : Option (Option Nat × Nat) :=
  if id.complete then (cache.find? (·.1 == id)).map (·.2) else none

/-- Entries of incarnations that are no longer listed are dropped. -/
def pruneCache (cache : CapCache) (live : List PodIdent) : CapCache :=
  cache.filter fun (i, _) => live.contains i

/-- What the gate is told about each pod: the cap only from a read of this exact
    incarnation (otherwise unknown until fresh stats are read). -/
def podReports (live : List PodIdent) (cache : CapCache) (nowMs : Nat) : List PodReport :=
  live.map fun id =>
    let e := cachedRead cache id
    { name := id.name, imageId := id.imageId, cap := e.bind (·.1),
      ageSec := match e with | some (_, ts) => (nowMs - ts) / 1000 | none => 0 }

/-- Two pod lists describe the same set of incarnations (name, UID, imageID,
    containerID), in any order. -/
def sameIncarnations (a b : List PodIdent) : Bool :=
  a.length == b.length && a.all b.contains && b.all a.contains

/-- One pass over two list reads (`before` drives the probes, `after` follows them;
    `none` = that list failed) and the probes made in between. The pass may report
    readers only when BOTH lists succeeded and describe the SAME set of incarnations;
    otherwise the whole pass is unknown (`none`: the gate stays closed) and no probe
    is cached; the cache is emptied (an entry of a changed identity is never carried
    over). On success the cache holds only incarnations of the agreed set. -/
def reconcilePass (before after : Option (List PodIdent)) (probed cache : CapCache)
    (nowMs : Nat) : Option (List PodReport) × CapCache :=
  match before, after with
  | some b, some a =>
    let both := b.filter a.contains
    let kept := probed.filter fun (i, _) => both.contains i
    let fresh := kept ++ (pruneCache cache both).filter fun (i, _) => !kept.any (·.1 == i)
    if sameIncarnations b a then (some (podReports b fresh nowMs), fresh) else (none, [])
  | _, _ => (none, [])

/-- The images a reviewed StatefulSet object (the new one) would start. -/
def objectImages (obj : Json) : List String :=
  let ps := ((obj.getObjValD "spec").getObjValD "template").getObjValD "spec"
  (arrOf ps "initContainers" ++ arrOf ps "containers").map fun c => objStr c "image"

/-! ## Reading `spec.countGate` -/

private def optNat (j : Json) (k : String) : Option Nat :=
  (j.getObjValAs? Nat k).toOption

private def optStr (j : Json) (k : String) : String :=
  (j.getObjValAs? String k).toOption.getD ""

def ImageCap.fromJson? (j : Json) : Option ImageCap := do
  let d ← (j.getObjValAs? String "digest").toOption
  let c ← optNat j "cap"
  if isSha256 d then some { digest := d, cap := c } else none

def Consumer.fromJson? (j : Json) : Option Consumer := do
  let n ← (j.getObjValAs? String "name").toOption
  some { name := n, owner := optStr j "owner", how := optStr j "how", image := optStr j "image",
         cap := optNat j "cap", evidence := optStr j "evidence",
         toleratesMerge := ((j.getObjValAs? Bool "toleratesMerge").toOption).getD false }

/-- `spec` of the FlareCluster (the whole spec object). Malformed table entries or
    consumers are DROPPED, which leaves the readers they described unknown and the
    gate closed, never open. -/
def Spec.fromSpecJson (spec : Json) : Spec :=
  let gate := spec.getObjValD "countGate"
  let arr := fun (k : String) => ((gate.getObjVal? k).toOption.bind fun j => (j.getArr?).toOption).getD #[]
  let images := (arr "images").toList.filterMap ImageCap.fromJson?
  let consumers := (arr "consumers").toList.filterMap Consumer.fromJson?
  { durableCount := (((spec.getObjValD "durableCount").getObjValAs? Bool "enabled").toOption).getD false,
    gateConfigured := (spec.getObjVal? "countGate").isOk,
    rollbackImage := optStr gate "rollbackImage",
    images, consumers,
    malformed := ((arr "images").size - images.length) + ((arr "consumers").size - consumers.length),
    inventoryRev := (optNat gate "inventoryRev").getD 0,
    inventoryAcceptedRev := (optNat gate "inventoryAcceptedRev").getD 0,
    maxAgeSec := (optNat gate "maxAgeSec").getD defaultMaxAgeSec }

end FlareOperator.CountGate

/-
  UnitTestsCountGate.lean — checks of StateMachine/CountGate.lean, the machine gate
  of the durable live-key count (docs/design-durable-key-count.md 5.7 and the test
  list of section 9, "Gate"). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.CountGate
import FlareOperator.E2E.Setup

namespace FlareOperator.UnitTestsCountGate

open FlareOperator.CountGate
open Lean (Json)

private def has (h n : String) : Bool := (h.splitOn n).length > 1

private def dg (c : Char) : String := "sha256:" ++ String.mk (List.replicate 64 c)

private def img (c : Char) : String := "registry.example/flared@" ++ dg c

private def table : List ImageCap :=
  [ { digest := dg 'a', cap := 1 }, { digest := dg 'b', cap := 1 }, { digest := dg 'c', cap := 0 } ]

private def good : Input :=
  { generation := 7, observedGeneration := 7,
    pods := [ { name := "n-0", imageId := img 'a', cap := some 1 },
              { name := "n-1", imageId := img 'a', cap := some 1 } ],
    refs := [ { kind := "template", name := "StatefulSet/n-nodes/flared", image := img 'a' },
              { kind := "backup", name := "CronJob/n-backup/backup", image := img 'b' },
              { kind := "restore", name := "Job/n-restore/restore", image := img 'b' },
              { kind := "migration", name := "StatefulSet/g-nodes/flared", image := img 'a' } ],
    spec := { durableCount := true, rollbackImage := img 'b', images := table,
              consumers := [ { name := "wal-standby", owner := "ops", how := "replication stream", cap := some 1,
                               evidence := "hello count_cap=1", toleratesMerge := true } ],
              inventoryRev := 3, inventoryAcceptedRev := 3 } }

/-- the gate is closed and the refusal names `who` -/
private def blocks (i : Input) (who : String) : Bool :=
  let r := evaluate i
  !r.gateOpen && !(mayEnable r) && has (refusal r) who

private def pods (ps : List PodReport) (i : Input := good) : Input := { i with pods := ps }
private def withSpec (f : Spec → Spec) (i : Input := good) : Input := { i with spec := f i.spec }

private def obj (kvs : List (String × Json)) : Json := Json.mkObj kvs

private def container (n image : String) : Json := obj [("name", n), ("image", image)]

private def podSpec (cs : List Json) (ics : List Json := []) : Json :=
  obj [("containers", Json.arr cs.toArray), ("initContainers", Json.arr ics.toArray)]

private def workload (kind name : String) (spec : Json) (labels : List (String × Json) := []) : Json :=
  obj [("kind", kind), ("metadata", obj [("name", name), ("labels", obj labels)]), ("spec", spec)]

private def tmpl (ps : Json) : Json := obj [("template", obj [("spec", ps)])]

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- digests
  r := r ++ [("count gate: a digest reference is evidence, a tag and a malformed digest are not",
    digestOf (img 'a') == some (dg 'a') && digestOf (dg 'b') == some (dg 'b')
      && (digestOf "registry.example/flared:v1.2").isNone && (digestOf "flared").isNone
      && (digestOf ("x@sha256:" ++ String.mk (List.replicate 63 'a'))).isNone
      && (digestOf ("x@sha256:" ++ String.mk (List.replicate 64 'G'))).isNone)]
  -- what a pod says
  r := r ++ [("count gate: STAT count_cap is read; a complete reply without it is a known 0; a cut-off or empty reply is unknown",
    parseStatsCap "STAT curr_items 3\r\nSTAT count_cap 1\r\nEND\r\n" == some 1
      && parseStatsCap "STAT count_cap 2\nEND\n" == some 2
      && parseStatsCap "STAT curr_items 3\r\nSTAT version 1\r\nEND\r\n" == some 0
      && (parseStatsCap "STAT curr_items 3\r\nSTAT version 1\r\n").isNone
      && (parseStatsCap "").isNone
      && (parseStatsCap "ERROR\r\n").isNone)]
  r := r ++ [("count gate: the image label flare.io/count-cap is read as a number",
    labelCap (obj [("flare.io/count-cap", "1")]) == some 1
      && labelCap (obj [("flare.io/count-cap", Json.num 2)]) == some 2
      && (labelCap (obj [("other", "1")])).isNone
      && (labelCap (obj [("flare.io/count-cap", "x")])).isNone)]
  -- the open gate
  let g := evaluate good
  r := r ++ [("count gate: every reader at the floor, inventory accepted, current generation -> open, floor recorded",
    g.gateOpen && g.verifiedCap == 1 && g.unknown.isEmpty && mayEnable g && refusal g == ""
      && g.readers.length == 8 /- 2 pods, 4 images, the rollback image, 1 consumer -/)]
  -- each reader alone blocks and is named (design section 9, Gate (i))
  r := r ++ [("count gate (i): one pod whose stats were not read blocks and is named",
    blocks (pods [ { name := "n-0", imageId := img 'a', cap := some 1 }, { name := "n-1", imageId := img 'a', cap := none } ]) "n-1")]
  r := r ++ [("count gate (i): one pod without count_cap (a known 0, pre-S1) blocks and is named",
    blocks (pods [ { name := "n-0", imageId := img 'a', cap := some 1 }, { name := "old-pod", imageId := img 'c', cap := some 0 } ]) "old-pod")]
  r := r ++ [("count gate (i): evidence older than maxAge is unknown",
    blocks (pods [ { name := "stale-pod", imageId := img 'a', cap := some 1, ageSec := 601 } ]) "stale-pod"
      && (evaluate (pods [ { name := "p", imageId := img 'a', cap := some 1, ageSec := 600 } ])).gateOpen)]
  r := r ++ [("count gate (i): a pod whose stats contradict the image table is unknown",
    blocks (pods [ { name := "liar", imageId := img 'c', cap := some 1 } ]) "liar")]
  r := r ++ [("count gate (i): a template referenced by tag only is unknown",
    blocks { good with refs := { kind := "template", name := "StatefulSet/n-nodes/flared", image := "registry.example/flared:v9" } :: good.refs.tail } "StatefulSet/n-nodes/flared")]
  r := r ++ [("count gate (i): an empty rollbackImage is unknown",
    blocks (withSpec fun s => { s with rollbackImage := "" }) "rollbackImage"
      && has (refusal (evaluate (withSpec fun s => { s with rollbackImage := "" }))) "no rollback image")]
  r := r ++ [("count gate (i): a rollbackImage below the floor blocks",
    blocks (withSpec fun s => { s with rollbackImage := img 'c' }) "rollbackImage")]
  r := r ++ [("count gate (i): a backup image whose digest the table does not know is unknown",
    blocks { good with refs := good.refs ++ [ { kind := "backup", name := "CronJob/x-backup/backup", image := img 'e' } ] } "CronJob/x-backup/backup")]
  r := r ++ [("count gate (i): a backup image without the annotation (tag only) is unknown",
    blocks { good with refs := good.refs ++ [ { kind := "backup", name := "CronJob/t-backup/backup", image := "registry.example/backup:latest" } ] } "CronJob/t-backup/backup")]
  r := r ++ [("count gate (i): a migration template below the floor blocks",
    blocks { good with refs := good.refs ++ [ { kind := "migration", name := "StatefulSet/old-nodes/flared", image := img 'c' } ] } "StatefulSet/old-nodes/flared")]
  r := r ++ [("count gate (i): a consumer (standby hello) without count_cap is unknown",
    blocks (withSpec fun s => { s with consumers := [ { name := "standby-x", evidence := "hello", toleratesMerge := true } ] }) "standby-x")]
  r := r ++ [("count gate (i): an inventory entry without evidence blocks",
    blocks (withSpec fun s => { s with consumers := [ { name := "wal-archive-reader", cap := some 1, toleratesMerge := true } ] }) "wal-archive-reader")]
  r := r ++ [("count gate (i): a consumer that does not tolerate Merge counts as 0",
    blocks (withSpec fun s => { s with consumers := [ { name := "legacy-tool", cap := some 1, evidence := "tested", toleratesMerge := false } ] }) "legacy-tool")]
  r := r ++ [("count gate (i): a consumer's cap can come from its image digest",
    (evaluate (withSpec fun s => { s with consumers := [ { name := "img-tool", image := img 'b', evidence := "label", toleratesMerge := true } ] })).gateOpen
      && blocks (withSpec fun s => { s with consumers := [ { name := "img-tool", image := img 'c', evidence := "label", toleratesMerge := true } ] }) "img-tool")]
  r := r ++ [("count gate (i): an inventory that is not accepted blocks, accepted again opens",
    blocks (withSpec fun s => { s with inventoryAcceptedRev := 2 }) "consumers"
      && blocks (withSpec fun s => { s with inventoryRev := 0, inventoryAcceptedRev := 0 }) "consumers"
      && (evaluate good).gateOpen)]
  r := r ++ [("count gate: evidence gathered for an older generation of the spec blocks",
    blocks { good with observedGeneration := 6 } "spec")]
  r := r ++ [("count gate: no pod, or no template, blocks",
    blocks (pods []) "(none)" && blocks { good with refs := good.refs.tail } "(none)")]
  r := r ++ [("count gate: spec.countGate entries that do not parse are dropped AND reported (the gate stays closed)",
    blocks (withSpec fun s => { s with malformed := 2 }) "spec.countGate")]
  -- the floor is the MINIMUM, and a higher cap elsewhere does not lift it
  r := r ++ [("count gate: verifiedCap is the minimum over every reader",
    (evaluate { good with pods := [ { name := "p1", imageId := "", cap := some 2 }, { name := "p2", imageId := "", cap := some 1 } ] }).verifiedCap == 1
      && (evaluate { good with pods := [ { name := "p1", imageId := "", cap := some 2 } ] }).verifiedCap == 1)]
  -- while ON (section 9 Gate (ii))
  let bad := evaluate { good with refs := good.refs ++ [ { kind := "backup", name := "CronJob/new/backup", image := img 'c' } ] }
  r := r ++ [("count gate (ii): while on, a below-floor image added by a spec change is refused and named; off, nothing is refused",
    (refuseWhileOn true bad).any (·.name == "CronJob/new/backup") && (refuseWhileOn false bad).isEmpty
      && (refuseWhileOn true g).isEmpty)]
  r := r ++ [("count gate (ii): a template update to a tag or a below-floor digest is refused while on, allowed off or at the floor",
    (templateUpdateRefusal true table [img 'a']).isNone
      && (templateUpdateRefusal true table [img 'c']).isSome
      && (templateUpdateRefusal true table ["registry.example/flared:old"]).isSome
      && (templateUpdateRefusal true table [img 'a', img 'e']).isSome
      && (templateUpdateRefusal false table ["registry.example/flared:old"]).isNone)]
  -- downgrade (section 9 Gate (v))
  let nodes := ["n-0", "n-1"]
  r := r ++ [("count gate (v): emission is disabled before the purge, and the purge proves every node before the floor may be lowered",
    downgradeStep .emitting false nodes [] == .emitting
      && downgradeStep .emitting true nodes [] == .purging
      && downgradeStep .purging true nodes [ { node := "n-0", verified := true } ] == .purging
      && downgradeStep .purging true nodes [ { node := "n-0", verified := true }, { node := "n-1", verified := false } ] == .purging
      && downgradeStep .purging true nodes [ { node := "n-0", verified := true }, { node := "n-1", verified := true } ] == .purgedVerified
      && downgradeStep .purgedVerified true nodes [] == .clean)]
  r := r ++ [("count gate (v): the floor may not be lowered while emitting or purging, only clean or purged-verified; no node = no proof",
    !(mayLowerFloor .emitting) && !(mayLowerFloor .purging) && mayLowerFloor .purgedVerified && mayLowerFloor .clean
      && !(allVerified [] []) && allVerified nodes [ { node := "n-0", verified := true }, { node := "n-1", verified := true } ])]
  -- discovery
  let sts := workload "StatefulSet" "n-nodes" (tmpl (podSpec [container "flared" (img 'a')] [container "init" (img 'b')]))
  let cron := workload "CronJob" "n-backup" (obj [("jobTemplate", obj [("spec", tmpl (podSpec [container "backup" (img 'b')]))])])
  let job := workload "Job" "n-restore" (tmpl (podSpec [container "restore" (img 'b')]))
  let opr := workload "Deployment" "n-operator" (tmpl (podSpec [container "op" (img 'a')])) [("app.kubernetes.io/component", "operator")]
  let arch := workload "Deployment" "n-archive" (tmpl (podSpec [container "uploader" (img 'b')]))
  let refs := parseWorkloadImages (obj [("items", Json.arr #[sts, cron, job, opr, arch])]) false
  r := r ++ [("count gate: discovery reads the template (init containers too), CronJob, Job and archive Deployment images, never the operator's own",
    refs.length == 5
      && refs.any (fun x => x.kind == "template" && x.name == "StatefulSet/n-nodes/flared" && x.image == img 'a')
      && refs.any (fun x => x.kind == "template" && x.name == "StatefulSet/n-nodes/init")
      && refs.any (fun x => x.kind == "backup" && x.name == "CronJob/n-backup/backup")
      && refs.any (fun x => x.kind == "restore" && x.name == "Job/n-restore/restore")
      && refs.any (fun x => x.kind == "backup" && x.name == "Deployment/n-archive/uploader")
      && !refs.any (fun x => has x.name "n-operator"))]
  -- the E2E's own StatefulSet carries the cluster label the gate's query selects on
  -- (E2E 50056222643: it had none, so no template was read and the gate never opened)
  let e2eYaml := FlareOperator.E2E.Setup.statefulSetYaml { name := "wd" }
  let e2eMeta := ((((e2eYaml.splitOn "kind: StatefulSet").getD 1 "").splitOn "\nspec:").headD "")
  r := r ++ [("count gate: the E2E's StatefulSet carries flare.gree.net/cluster=<cr>, the label readRefs selects on",
    has e2eMeta "\n    flare.gree.net/cluster: wd\n" || e2eMeta.endsWith "\n    flare.gree.net/cluster: wd")]
  let mig := parseWorkloadImages (obj [("items", Json.arr #[sts])]) true
  r := r ++ [("count gate: every workload of a migration is a migration reader",
    mig.length == 2 && mig.all (·.kind == "migration"))]
  let podList := obj [("items", Json.arr #[
    obj [("metadata", obj [("name", "n-0")]), ("status", obj [("containerStatuses", Json.arr #[obj [("imageID", img 'a')]])])],
    obj [("metadata", obj [("name", "n-1")]), ("status", obj [])]])]
  r := r ++ [("count gate: pod imageIDs are read from containerStatuses (a pod without one has no entry)",
    parsePodImageIds podList == [("n-0", img 'a')])]
  r := r ++ [("count gate: the images of a reviewed StatefulSet object are its containers and init containers",
    objectImages (obj [("spec", tmpl (podSpec [container "flared" (img 'a')] [container "i" "x:tag"]))]) == ["x:tag", img 'a'])]
  -- spec
  let specJson := obj [("durableCount", obj [("enabled", true)]),
    ("countGate", obj [("rollbackImage", img 'b'),
      ("images", Json.arr #[obj [("digest", dg 'a'), ("cap", Json.num 1)], obj [("digest", "not-a-digest"), ("cap", Json.num 1)]]),
      ("consumers", Json.arr #[obj [("name", "wal-standby"), ("cap", Json.num 1), ("evidence", "hello"), ("toleratesMerge", true)], obj [("owner", "no name")]]),
      ("inventoryRev", Json.num 4), ("inventoryAcceptedRev", Json.num 4)])]
  let sp := Spec.fromSpecJson specJson
  r := r ++ [("count gate: spec.countGate is read, an entry that does not parse is counted as malformed",
    sp.durableCount && sp.rollbackImage == img 'b' && sp.images.length == 1 && sp.consumers.length == 1
      && sp.malformed == 2 && sp.inventoryRev == 4 && sp.inventoryAcceptedRev == 4
      && !(Spec.fromSpecJson (obj [])).durableCount && (Spec.fromSpecJson (obj [])).malformed == 0)]
  -- status
  let sj := (evaluate good).toStatusJson good "2026-12-12T00:00:00Z"
  r := r ++ [("count gate: status.countFloor records the floor, the gate, the readers and which reader paths the marker stops (E10)",
    (sj.getObjValAs? Nat "verifiedCap").toOption == some 1
      && (sj.getObjValAs? String "gate").toOption == some "open"
      && (sj.getObjValAs? Nat "inventoryRev").toOption == some 3
      && (sj.getObjValAs? Nat "observedGeneration").toOption == some 7
      && ((sj.getObjValD "markerEnforced").getObjValAs? Bool "flared-open").toOption == some true
      && ((sj.getObjValD "markerEnforced").getObjValAs? Bool "readonly-probe").toOption == some false
      && ((sj.getObjValD "markerEnforced").getObjValAs? Bool "wal-replay").toOption == some false
      && ((sj.getObjVal? "readers").toOption.bind fun a => a.getArr?.toOption).any (·.size > 0))]
  let refusedStatus := (evaluate (pods [ { name := "p", imageId := img 'a', cap := none } ])).toStatusJson good "t"
  r := r ++ [("count gate: a refused gate records verifiedCap 0 and lists the unknown readers",
    (refusedStatus.getObjValAs? Nat "verifiedCap").toOption == some 0
      && (refusedStatus.getObjValAs? String "gate").toOption == some "refused"
      && ((refusedStatus.getObjVal? "unknown").toOption.bind fun a => a.getArr?.toOption).any (·.size == 1))]
  let refusedR := evaluate (pods [ { name := "p", imageId := img 'a', cap := none } ])
  r := r ++ [("count gate: condition text says refused with the reader named; open says verified",
    refusedR.conditionStatus == "False" && refusedR.conditionReason true == "DurableCountRefused"
      && refusedR.conditionReason false == "ReadersNotVerified" && has refusedR.conditionMessage "pod p"
      && g.conditionStatus == "True" && g.conditionReason true == "ReadersVerified")]
  -- the cap cache is per pod incarnation (name, UID, imageID, containerID)
  let podItem (name uid image cid : String) : Json :=
    obj [("metadata", obj [("name", name), ("uid", uid)]),
         ("status", obj [("containerStatuses", Json.arr #[obj [("imageID", image), ("containerID", cid)]])])]
  let idA : PodIdent := { name := "n-0", uid := "u1", imageId := img 'a', containerId := "c1" }
  let cache : CapCache := [(idA, (some 1, 1000))]
  let oneGate (live : List PodIdent) (c : CapCache) : Result :=
    evaluate (pods (podReports live c 2000) (good))
  let gateOf (ps : List PodReport) : Bool := (evaluate (pods ps)).gateOpen
  r := r ++ [("count gate: pod identities come from one list item; a missing field is not complete",
    parsePodIdents (Json.mkObj [("items", Json.arr #[podItem "n-0" "u1" (img 'a') "c1"])]) == [idA]
      && idA.complete && !{ idA with uid := "" }.complete && !{ idA with imageId := "" }.complete
      && !{ idA with containerId := "" }.complete
      && (parsePodIdents (Json.mkObj [("items", Json.arr #[obj [("metadata", obj [("name", "n-0")])]])])).all (!·.complete))]
  r := r ++ [("count gate: the cached cap is used for the exact same incarnation",
    (podReports [idA] cache 2000).map (·.cap) == [some 1]
      && (podReports [idA] cache 2000).map (·.ageSec) == [1])]
  -- same name re-created (new UID) with a new image NOT in the digest table: unknown, gate closed
  let idNew : PodIdent := { idA with uid := "u2", imageId := img 'x', containerId := "c2" }
  r := r ++ [("count gate: same-name re-creation with an image outside the table is unknown and the gate stays closed until fresh stats",
    (podReports [idNew] cache 2000).map (·.cap) == [none]
      && !(oneGate [idNew] cache).gateOpen
      && has (refusal (oneGate [idNew] cache)) "pod n-0"
      && (pruneCache cache [idNew]).isEmpty
      && (podReports [idNew] [(idNew, (some 1, 1900))] 2000).map (·.cap) == [some 1]
      && gateOf (podReports [idNew] [(idNew, (some 1, 1900))] 2000 ++ [ { name := "n-1", imageId := img 'a', cap := some 1 } ]))]
  -- same UID, container restarted with another image / container
  r := r ++ [("count gate: an image change on the same UID invalidates the cached cap",
    (podReports [{ idA with imageId := img 'x', containerId := "c2" }] cache 2000).map (·.cap) == [none]
      && (podReports [{ idA with imageId := img 'x' }] cache 2000).map (·.cap) == [none]
      && (podReports [{ idA with containerId := "c2" }] cache 2000).map (·.cap) == [none])]
  r := r ++ [("count gate: a missing imageID, containerID or UID makes the reader unknown even with a cached read",
    (podReports [{ idA with imageId := "" }] [({ idA with imageId := "" }, (some 1, 1000))] 2000).map (·.cap) == [none]
      && (podReports [{ idA with containerId := "" }] [({ idA with containerId := "" }, (some 1, 1000))] 2000).map (·.cap) == [none]
      && (podReports [{ idA with uid := "" }] [({ idA with uid := "" }, (some 1, 1000))] 2000).map (·.cap) == [none]
      && !(oneGate [{ idA with imageId := "" }] [({ idA with imageId := "" }, (some 1, 1000))]).gateOpen)]
  -- two list reads around the probes: only the same complete set of incarnations reports
  let idB : PodIdent := { name := "n-1", uid := "u3", imageId := img 'a', containerId := "c3" }
  let probedA : CapCache := [(idA, (some 1, 1900))]
  let reported (r : Option (List PodReport) × CapCache) : Bool := r.1.isSome
  let happy := reconcilePass (some [idA, idB]) (some [idB, idA]) probedA cache 2000
  r := r ++ [("count gate: two identical lists report every pod (happy path) and cache the probe",
    reported happy && (happy.1.getD []).map (·.name) == ["n-0", "n-1"]
      && (happy.1.getD []).map (·.cap) == [some 1, none]
      && cachedRead happy.2 idA == some (some 1, 1900))]
  let replaced := reconcilePass (some [idA]) (some [idNew]) probedA cache 2000
  r := r ++ [("count gate: a pod replaced between the lists makes the pass unknown and drops the old cache entry",
    !reported replaced && replaced.2.isEmpty)]
  let added := reconcilePass (some [idA]) (some [idA, idB]) probedA cache 2000
  r := r ++ [("count gate: a pod added between the lists makes the pass unknown",
    !reported added && added.2.isEmpty)]
  let removed := reconcilePass (some [idA, idB]) (some [idA]) probedA cache 2000
  r := r ++ [("count gate: a pod removed between the lists makes the pass unknown; nothing is cached",
    !reported removed && removed.2.isEmpty)]
  let failed := reconcilePass (some [idA]) none probedA cache 2000
  let emptied := reconcilePass (some [idA]) (some []) probedA cache 2000
  let firstFailed := reconcilePass none (some [idA]) probedA cache 2000
  r := r ++ [("count gate: a failed or empty second list (or a failed first) is unknown, never the old cache",
    !reported failed && !reported emptied && !reported firstFailed
      && failed.2.isEmpty && emptied.2.isEmpty && firstFailed.2.isEmpty)]
  r := r ++ [("count gate: an unknown pass reports no readers, so the gate cannot open on stale evidence",
    (replaced.1.map fun ps => (evaluate (pods ps)).gateOpen) == none
      && (happy.1.map fun ps => (evaluate (pods ps)).gateOpen) == some false)]
  -- the node guard's view of the last pass: unknown at once, re-opened only by a complete pass
  let goodPass : Except String (Input × Bool) := .ok (good, true)
  let (vOpen, stOpen) := stepPass goodPass 1000
  let statusGate (st : Option (Result × Input)) : String :=
    match st with
    | some (r, i) => ((r.toStatusJson i "t").getObjValAs? String "gate").toOption.getD "?"
    | none => "none"
  let tpl := [img 'c']   -- a below-floor template: refused while on, when the view is fresh
  let admitted (v : GateView) (now : Nat) : Bool := (viewRefusal v now [img 'a']).isNone
  r := r ++ [("count gate view: a complete pass is known and on; status gate open; a good template is admitted, a below-floor one refused",
    vOpen == .known true table 1000 && statusGate stOpen == "open"
      && admitted vOpen 2000 && (viewRefusal vOpen 2000 tpl).isSome)]
  -- open -> list failure -> closed
  let (vFail, stFail) := stepPass (.error "pods: kubectl timed out") 61000
  r := r ++ [("count gate view: open -> a pod list failure -> unknown, status refused, admission refuses even a good template",
    vFail == .unknown "pods: kubectl timed out" && statusGate stFail == "refused"
      && !admitted vFail 61001 && (viewRefusal vFail 61001 [img 'a']).isSome
      && !(stFail.map (·.1.gateOpen)).getD true)]
  -- open -> incarnation mismatch -> closed (the bridge turns reconcilePass none into the error)
  let idA : PodIdent := { name := "n-0", uid := "u1", imageId := img 'a', containerId := "c1" }
  let idB : PodIdent := { name := "n-1", uid := "u3", imageId := img 'a', containerId := "c3" }
  let idNew : PodIdent := { idA with uid := "u2" }
  let passOf (before after : Option (List PodIdent)) : Except String (Input × Bool) :=
    match (reconcilePass before after [(idA, (some 1, 1900))] [] 2000).1 with
    | some ps => .ok ({ good with pods := ps }, true)
    | none => .error "pods: the pod set or an identity changed during the pass"
  let (vMis, stMis) := stepPass (passOf (some [idA]) (some [idNew])) 121000
  r := r ++ [("count gate view: open -> an incarnation mismatch -> unknown, status refused, admission refuses",
    (match vMis with | .unknown _ => true | _ => false) && statusGate stMis == "refused" && !admitted vMis 121001)]
  -- open -> added pod -> closed
  let (vAdd, stAdd) := stepPass (passOf (some [idA]) (some [idA, idB])) 121000
  r := r ++ [("count gate view: open -> a pod added during the pass -> unknown, status refused, admission refuses",
    (match vAdd with | .unknown _ => true | _ => false) && statusGate stAdd == "refused" && !admitted vAdd 121001)]
  -- API error with old evidence: the old evidence is gone, and would have expired anyway
  r := r ++ [("count gate view: after an API error the old evidence is not used; known evidence expires by itself",
    !admitted (stepPass (.error "CR read failed") 62000).1 62001
      && admitted vOpen (1000 + viewMaxAgeMs) && !admitted vOpen (1000 + viewMaxAgeMs + 1)
      && !admitted vOpen 999 && !admitted GateView.initial 0)]
  -- a fresh good pass re-opens
  let (vBack, stBack) := stepPass goodPass 181000
  r := r ++ [("count gate view: a fresh complete pass after the failure re-opens the view and the status",
    vBack == .known true table 181000 && statusGate stBack == "open" && admitted vBack 182000
      && (match stepPass (passOf (some [idA, idB]) (some [idB, idA])) 181000 with
            | (.known _ _ _, some _) => true
            | _ => false))]
  -- a cluster that never mentions the gate is known off: nothing is refused while fresh
  let (vOff, stOff) := stepPass (.ok (emptyInput, false)) 5000
  r := r ++ [("count gate view: a cluster that does not use the gate is known off (no status), admitted while fresh, refused once expired",
    vOff == .known false [] 5000 && statusGate stOff == "none" && admitted vOff 6000
      && !admitted vOff (5000 + viewMaxAgeMs + 1))]
  -- availability: without fresh evidence the CR decides; a cluster that does not request the counter is never blocked
  let blocked (v : GateView) (now : Nat) (live : Option Bool) : Bool := (viewRefusal v now [img 'a'] live).isSome
  r := r ++ [("count gate view: unknown (start / failed pass) and the CR does not request the counter -> template updates admitted",
    !blocked GateView.initial 0 (some false) && !blocked vFail 61001 (some false)
      && !blocked vOff (5000 + viewMaxAgeMs + 1) (some false))]
  r := r ++ [("count gate view: unknown or expired and the counter is requested, or the CR cannot be read -> refused",
    blocked GateView.initial 0 (some true) && blocked vFail 61001 (some true)
      && blocked vOpen (1000 + viewMaxAgeMs + 1) (some true)
      && blocked GateView.initial 0 none && blocked vFail 61001 none)]
  r := r ++ [("count gate view: a fresh view ignores the CR read (below-floor template refused, good one admitted)",
    (viewRefusal vOpen 2000 tpl (some false)).isSome && (viewRefusal vOpen 2000 [img 'a'] (some true)).isNone)]
  r := r ++ [("count gate view: only a view that has seen the gate in use has status to close on a failed pass",
    vOpen.mentions && !vOff.mentions && !vFail.mentions && !GateView.initial.mentions)]
  -- the pass's task raises (the catch): the earlier known view (counter not requested) must not stand
  let vRaised := failedView "boom"
  r := r ++ [("count gate view: an exception in the pass drops a fresh known-off view at once (unknown with a reason)",
    (match vRaised with | .unknown w => w.length > 0 | _ => false) && !vRaised.fresh 6000
      && vOff.fresh 6000)]
  r := r ++ [("count gate view: after an exception, admission re-reads the CR: requested -> refused, unreadable -> refused, not requested -> admitted",
    blocked vRaised 6001 (some true) && blocked vRaised 6001 none && !blocked vRaised 6001 (some false)
      && !blocked vOff 6001 (some true)   -- the stale known-off view would have let it through
      && blocked vRaised 6001 (some true) && (viewRefusal vRaised 6001 [img 'a'] (some true)).isSome)]
  -- a pass that never finishes: within the bound the view stands, past it the view is unknown
  r := r ++ [("count gate view: a pass still running within the bound leaves the view; past the bound it is unknown and the CR decides",
    stuckView vOff 5000 (5000 + viewMaxAgeMs) == vOff
      && (match stuckView vOff 5000 (5000 + viewMaxAgeMs + 1) with | .unknown _ => true | _ => false)
      && blocked (stuckView vOff 5000 (5000 + viewMaxAgeMs + 1)) (5000 + viewMaxAgeMs + 1) (some true)
      && !blocked (stuckView vOff 5000 (5000 + viewMaxAgeMs + 1)) (5000 + viewMaxAgeMs + 1) (some false)
      && blocked (stuckView vOff 5000 (5000 + viewMaxAgeMs + 1)) (5000 + viewMaxAgeMs + 1) none)]
  -- no pass at all (task not running): a known view older than the bound is not fresh and the CR decides
  r := r ++ [("count gate view: no pass for longer than the bound -> not fresh, the CR decides (requested/unreadable refuse, not requested admits)",
    !vOff.fresh (5000 + viewMaxAgeMs + 1) && !vOpen.fresh (1000 + viewMaxAgeMs + 1)
      && blocked vOff (5000 + viewMaxAgeMs + 1) (some true) && blocked vOff (5000 + viewMaxAgeMs + 1) none
      && !blocked vOff (5000 + viewMaxAgeMs + 1) (some false))]
  return r

end FlareOperator.UnitTestsCountGate

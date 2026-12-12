/-
  UnitTestsPlacementDomains.lean — the declared failure domains (design copy
  placement 2.1, section 5): parsing the declaration, the compatibility of a CR
  without it, the zone gate on seating, the per-partition series and the
  `unresolved` rule (D4, D6), the conditions. Called from UnitTests.run.
-/
import FlareOperator.StateMachine.PlacementDomains
import FlareOperator.StateMachine.K8sReconciler
import FlareOperator.Kubectl

namespace FlareOperator.UnitTestsPlacementDomains

open FlareOperator.K8s
open FlareOperator.K8sReconciler
open FlareOperator.Reconciler
open FlareOperator.Placement
open FlareOperator.PlacementDomains

private def node (name : String) (role : FlareRole) (st : FlareState) (part : Int) : FlareNode :=
  { serverName := name, serverPort := 12121, role := role, state := st, partition := part }

private def key (n : String) : String := s!"{n}:12121"

private def withRoles (entries : List (String × FlareRole × FlareState × Int)) : FlareClusterState :=
  ({ nodeMap := entries.map fun (n, r, st, p) => (key n, node n r st p) } : FlareClusterState).rebuildPartitionMap

private def crdWith (parts replicas : Nat) (pl : PlacementSpec) : FlareClusterView :=
  { metadata := { name := "c" }, spec := { partitions := parts, replicas := replicas, placement := pl } }

private def parse (s : String) : PlacementSpec :=
  match Lean.Json.parse s with
  | .ok j => FlareOperator.Kubectl.parsePlacement j
  | .error _ => { hostname := .hard }

private def perms {α : Type} : List α → List (List α)
  | [] => [[]]
  | x :: xs =>
    (perms xs).flatMap fun p =>
      (List.range (p.length + 1)).map fun i => p.take i ++ [x] ++ p.drop i

/-- a1 a2 on A, b1 b2 on B, c1 c2 on C -/
private def nodes3 : List (String × String) :=
  [(key "a1", "A"), (key "a2", "A"), (key "b1", "B"), (key "b2", "B"), (key "c1", "C"), (key "c2", "C")]

/-- A and B in zone z1, C in z2 -/
private def zones3 : List (String × String) :=
  [(key "a1", "z1"), (key "a2", "z1"), (key "b1", "z1"), (key "b2", "z1"), (key "c1", "z2"), (key "c2", "z2")]

private def seatWith (pl : PlacementSpec) (order : List String) (nodes zones : List (String × String))
    (parts replicas : Nat) : FlareClusterState :=
  let st : FlareClusterState := { nodeMap := order.map fun n => (key n, node n .Proxy .Active (-1)) }
  assignProxiesPure st (crdWith parts replicas pl) (order.map key) zones [] [] nodes

private def seatsOf (s : FlareClusterState) (p : Int) : List String :=
  (s.nodeMap.filter fun (_, n) => isSeat n && n.partition == p).map (·.1)

private def noClash (s : FlareClusterState) (values : List (String × String)) (parts : Nat) : Bool :=
  (List.range parts).all fun p =>
    let vs := (seatsOf s (Int.ofNat p)).filterMap values.lookup
    vs.eraseDups.length == vs.length

private def ser (seats unknown distinct : Nat) (domain := "node") : Series :=
  { partition := 0, domain, seats, unknown, distinct }

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── parsing, defaults (D5) ───────────────────────────────────────────
  r := r ++ [("parse: no placement field → the chart defaults (hostname soft, zone soft), origin defaulted",
              parse "{}" == {} && !(parse "{}").declared && (parse "{}").origin == "defaulted"
                && (parse "{}").hostname == .soft && (parse "{}").zone == .soft)]
  r := r ++ [("parse: placement without failureDomains is the same as no field",
              parse "{\"failureDomains\": null}" == {} && parse "{\"x\": 1}" == {})]
  r := r ++ [("parse: [hostname hard, zone off] is declared",
              parse "{\"failureDomains\":[{\"key\":\"kubernetes.io/hostname\",\"mode\":\"hard\"},{\"key\":\"topology.kubernetes.io/zone\",\"mode\":\"off\"}]}"
                == { hostname := .hard, zone := .off, declared := true })]
  r := r ++ [("parse: a key that is not listed is off ([hostname hard] = [hostname hard, zone off])",
              parse "{\"failureDomains\":[{\"key\":\"kubernetes.io/hostname\",\"mode\":\"hard\"}]}"
                == parse "{\"failureDomains\":[{\"key\":\"kubernetes.io/hostname\",\"mode\":\"hard\"},{\"key\":\"topology.kubernetes.io/zone\",\"mode\":\"off\"}]}")]
  r := r ++ [("parse: an empty declared list is declared with every domain off",
              parse "{\"failureDomains\":[]}" == { hostname := .off, zone := .off, declared := true })]
  r := r ++ [("parse: zone soft / hard and hostname soft read as written",
              parse "{\"failureDomains\":[{\"key\":\"topology.kubernetes.io/zone\",\"mode\":\"soft\"},{\"key\":\"kubernetes.io/hostname\",\"mode\":\"soft\"}]}"
                == { hostname := .soft, zone := .soft, declared := true }
                && (parse "{\"failureDomains\":[{\"key\":\"topology.kubernetes.io/zone\",\"mode\":\"hard\"}]}").zone == .hard)]
  r := r ++ [("effective list: the status shows the off ones too, the defaulted message names the upgrade",
              effective ({} : PlacementSpec) == [(hostnameKey, "soft"), (zoneKey, "soft")]
                && ((specMessage ({} : PlacementSpec)).splitOn "defaulted").length == 2)]
  r := r ++ [("declared domains: off ones are absent, hostname first",
              (declared { hostname := .hard, zone := .off }).map (·.name) == ["node"]
                && (declared { hostname := .off, zone := .soft }).map (·.name) == ["zone"]
                && (declared { hostname := .off, zone := .off }).isEmpty
                && (declared {}).map (·.name) == ["node", "zone"])]
  -- ── seating by the declaration ───────────────────────────────────────
  let all6 := ["a1", "a2", "b1", "b2", "c1", "c2"]
  let hostHard : PlacementSpec := { hostname := .hard, zone := .off, declared := true }
  r := r ++ [("seat: declared hostname hard, 720 registration orders: no two copies of a partition on one node",
              (perms all6).all fun o => noClash (seatWith hostHard o nodes3 [] 2 3) nodes3 2)]
  r := r ++ [("seat: the defaults (no declaration), 720 orders: the same guarantee",
              (perms all6).all fun o => noClash (seatWith {} o nodes3 [] 2 3) nodes3 2)]
  -- hostname off: nodes are not looked at (the result is the node-blind one), even with nodes known
  let hostOff : PlacementSpec := { hostname := .off, zone := .off, declared := true }
  let offSt := ({ nodeMap := [("m:12121", node "m" .Master .Active 0), ("m2:12121", node "m2" .Master .Active 1),
                              (key "a1", node "a1" .Proxy .Active (-1))] } : FlareClusterState).rebuildPartitionMap
  r := r ++ [("seat: every domain declared off: the slave goes to the first partition short of one, whatever nodes and zones are known",
              pickSlavePartition offSt hostOff 2 2 zones3 nodes3 (key "a1") [] == some 0
                && pickSlavePartition offSt hostOff 2 2 [] [] (key "a1") [] == some 0)]
  -- the zone is looked at only when declared: with zone off and node clean, zone labels change nothing
  let zoneOffRes := seatWith hostHard all6 nodes3 zones3 2 3
  r := r ++ [("seat: zone labels present but zone not declared: the result equals the one without zone labels",
              zoneOffRes.nodeMap == (seatWith hostHard all6 nodes3 [] 2 3).nodeMap)]
  -- zone declared soft with 2 zones: copies spread over both zones where the nodes allow
  let zoneSoft : PlacementSpec := { hostname := .soft, zone := .soft, declared := true }
  r := r ++ [("seat: zone soft, 2 zones (A B | C): every partition has copies in both zones, 720 orders",
              (perms all6).all fun o =>
                let s := seatWith zoneSoft o nodes3 zones3 2 3
                noClash s nodes3 2 && (List.range 2).all fun p =>
                  ((seatsOf s (Int.ofNat p)).filterMap zones3.lookup).eraseDups.length == 2)]
  -- single zone (all one value): nothing to spread, same layout as zone off
  let oneZone := all6.map fun n => (key n, "z1")
  r := r ++ [("seat: zone soft but only one zone exists (single AZ on the defaults): no zone effect, no clash",
              noClash (seatWith zoneSoft all6 nodes3 oneZone 2 3) nodes3 2)]
  -- ── the zone log by the declared mode (2.1.4) ────────────────────────
  let oneZoneP0 := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0)]
  let twoZones := [(key "a1", "z1"), (key "a2", "z1"), (key "c1", "z2")]
  let oneZoneOnly := [(key "a1", "z1"), (key "a2", "z1")]
  let has := fun (l : List String) (w : String) => l.any fun x => (x.splitOn w).length > 1
  r := r ++ [("zone log: zone off → no line even when every copy is in one zone",
              (zoneLogLines .off oneZoneP0 1 twoZones).isEmpty)]
  r := r ++ [("zone log: zone hard → the WARNING",
              has (zoneLogLines .hard oneZoneP0 1 twoZones) "WARNING: every copy of partition 0 is in one zone")]
  r := r ++ [("zone log: zone hard on a single observed zone still warns (the declaration says it must be spread)",
              (zoneLogLines .hard oneZoneP0 1 oneZoneOnly).length == 1)]
  r := r ++ [("zone log: zone soft → an INFO line, not a WARNING, when another zone exists",
              has (zoneLogLines .soft oneZoneP0 1 twoZones) "INFO: every copy of partition 0"
                && !has (zoneLogLines .soft oneZoneP0 1 twoZones) "WARNING")]
  r := r ++ [("zone log: zone soft, a single observed zone (single AZ on the defaults) → nothing",
              (zoneLogLines .soft oneZoneP0 1 oneZoneOnly).isEmpty)]
  -- ── series (section 5 table) ─────────────────────────────────────────
  let vals : List (String × String) := nodes3
  let st := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0),
                       ("b2", .Master, .Active, 1), ("c1", .Slave, .Active, 1), ("c2", .Proxy, .Active, -1)]
  let ss := series st vals "node" 3
  r := r ++ [("series: seats / distinct per partition; a partition with no seat has no series (partition 2)",
              ss == [{ partition := 0, domain := "node", seats := 3, unknown := 0, distinct := 2 },
                     { partition := 1, domain := "node", seats := 2, unknown := 0, distinct := 2 }])]
  let pend := series st (vals.filter fun (k, _) => k != key "b1") "node" 3
  r := r ++ [("series: a seat whose node is unknown is counted as unknown, not as located",
              pend.head?.map (fun s => (s.seats, s.unknown, s.distinct)) == some (2, 1, 1))]
  let down := withRoles [("a1", .Master, .Down, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0)]
  r := r ++ [("series: a Down seat is not a seat",
              (series down vals "node" 1).head?.map (fun s => (s.seats, s.distinct)) == some (2, 2))]
  -- ── the raw violation and the alert's inputs ─────────────────────────
  r := r ++ [("raw: 2 seats both on A → shortfall 1, all on one", (ser 2 0 1).shortfall 2 == 1 && (ser 2 0 1).allOnOne)]
  r := r ++ [("raw: 3 seats on A, A, A → all on one", (ser 3 0 1).allOnOne)]
  r := r ++ [("raw: single-copy partition on A → not a violation (seats >= 2 fails)", !(ser 1 0 1).allOnOne && (ser 1 0 1).shortfall 2 == 0)]
  r := r ++ [("raw: 3 seats A, A, B → shortfall 1 but not all on one (warning class)", (ser 3 0 2).shortfall 2 == 1 && !(ser 3 0 2).allOnOne)]
  r := r ++ [("raw: 2 located + 1 unknown, both located on A → not all on one (D6)", !(ser 2 1 1).allOnOne)]
  r := r ++ [("raw: a zone with one observed value is no shortfall (nd = 1)", (ser 3 0 1 "zone").shortfall 1 == 0)]
  r := r ++ [("raw: a zone with 2 observed values and all copies in one: shortfall 1", (ser 3 0 1 "zone").shortfall 2 == 1)]
  -- ── the unresolved rule (D4, D6) ─────────────────────────────────────
  let nodeHard : Domain := { name := "node", key := hostnameKey, mode := .hard }
  let nodeSoft : Domain := { name := "node", key := hostnameKey, mode := .soft }
  let zoneSoftD : Domain := { name := "zone", key := zoneKey, mode := .soft }
  let zoneHardD : Domain := { name := "zone", key := zoneKey, mode := .hard }
  let none_ := fun (_ : Nat) => false
  let all_ := fun (_ : Nat) => true
  r := r ++ [("unresolved (D4): hostname soft, all copies on one node, impossible → emitted (NoValidPlacement)",
              unresolved nodeSoft [ser 2 0 1] 2 none_ == [{ partition := 0, domain := "node", mode := "soft", reason := "NoValidPlacement" }])]
  r := r ++ [("unresolved (D4): hostname hard, the same → emitted",
              (unresolved nodeHard [ser 2 0 1] 2 none_).length == 1)]
  r := r ++ [("unresolved: hostname soft, 3 seats A, A, B, avoidable and the rebalance has no move → emitted as LocalOptimum (the alert needs distinct < 2, so it is a warning)",
              unresolved nodeSoft [ser 3 0 2] 2 all_ == [{ partition := 0, domain := "node", mode := "soft", reason := "LocalOptimum" }])]
  r := r ++ [("unresolved: the rebalance's own reasons are the series' reasons (Halted, BoundExceeded)",
              (unresolved nodeHard [ser 2 0 1] 2 all_ (some "Halted")).map (·.reason) == ["Halted"]
              && (unresolved nodeHard [ser 2 0 1] 2 all_ (some "BoundExceeded")).map (·.reason) == ["BoundExceeded"])]
  r := r ++ [("unresolved: a fixable violation under a noticed / running plan (no reason) is not emitted, hard or soft, all on one node or not",
              (unresolved nodeHard [ser 2 0 1] 2 all_ none).isEmpty && (unresolved nodeSoft [ser 3 0 2] 2 all_ none).isEmpty
              && (unresolved nodeSoft [ser 2 0 1] 2 all_ none).isEmpty)]
  r := r ++ [("unresolved: NoValidPlacement is emitted whatever the rebalance says (nothing to plan)",
              (unresolved nodeHard [ser 2 0 1] 2 none_ none).map (·.reason) == ["NoValidPlacement"])]
  r := r ++ [("unresolved: hostname soft, 3 seats A, A, B, impossible (r >= 2) → silent",
              (unresolved nodeSoft [ser 3 0 2] 2 none_).isEmpty)]
  r := r ++ [("unresolved: hostname hard, 3 seats A, A, B, impossible → emitted",
              (unresolved nodeHard [ser 3 0 2] 2 none_).length == 1)]
  r := r ++ [("unresolved (D6): a partition with an unknown seat is never emitted, whatever the mode",
              (unresolved nodeHard [ser 2 1 1] 2 all_).isEmpty && (unresolved nodeSoft [ser 2 1 1] 2 all_).isEmpty)]
  r := r ++ [("unresolved: nothing for a fine partition", (unresolved nodeHard [ser 3 0 3] 2 all_).isEmpty)]
  r := r ++ [("unresolved: zone soft, all copies in one of 2 zones → emitted as soft (never pages: the alert wants hard)",
              (unresolved zoneSoftD [ser 3 0 1 "zone"] 2 all_).map (·.mode) == ["soft"])]
  r := r ++ [("unresolved: zone hard impossible → emitted",
              (unresolved zoneHardD [ser 3 0 1 "zone"] 2 none_).length == 1)]
  r := r ++ [("unresolved: zone, one observed zone → nothing (nd = 1)",
              (unresolved zoneHardD [ser 3 0 1 "zone"] 1 all_).isEmpty)]
  -- ── conditions ───────────────────────────────────────────────────────
  r := r ++ [("PlacementRedundant: all copies on one node → False NodeLossWouldLoseData",
              (redundantCondition [ser 2 0 1]).1 == "False" && (redundantCondition [ser 2 0 1]).2.1 == "NodeLossWouldLoseData")]
  r := r ++ [("PlacementRedundant: A, A, B → False NodeLossWouldDegrade",
              (redundantCondition [ser 3 0 2]).2.1 == "NodeLossWouldDegrade")]
  r := r ++ [("PlacementRedundant: 2 located on A + 1 unlocated → Unknown SeatsUnlocated, not LoseData (D6)",
              (redundantCondition [ser 2 1 1]).1 == "Unknown" && (redundantCondition [ser 2 1 1]).2.1 == "SeatsUnlocated")]
  r := r ++ [("PlacementRedundant: precedence LoseData > Degrade > Unknown across partitions",
              (redundantCondition [ser 2 1 1, ser 3 0 2, { ser 2 0 1 with partition := 2 }]).2.1 == "NodeLossWouldLoseData"
                && (redundantCondition [ser 2 1 1, ser 3 0 2]).2.1 == "NodeLossWouldDegrade")]
  r := r ++ [("PlacementRedundant: a single-copy partition with an unlocated seat is not a redundancy question; healthy → True",
              (redundantCondition [ser 0 1 0]).1 == "True" && (redundantCondition [ser 3 0 3]).1 == "True")]
  r := r ++ [("PlacementRedundant: the label arrives: A, A, unlocated becomes A, A, A → LoseData; A, A, B → Degrade",
              (redundantCondition [ser 3 0 1]).2.1 == "NodeLossWouldLoseData" && (redundantCondition [ser 3 0 2]).2.1 == "NodeLossWouldDegrade")]
  r := r ++ [("PlacementDomainsKnown: a pod on a node without the declared label → False LabelMissing, naming the key",
              (knownCondition [(zoneKey, 1, ["n3"])]).2.1 == "LabelMissing"
                && (((knownCondition [(zoneKey, 1, ["n3"])]).2.2).splitOn zoneKey).length == 2
                && (knownCondition [(zoneKey, 0, [])]).1 == "True")]
  r := r ++ [("unknown pods: scheduled pods with no value for the domain",
              (unknownPods [(key "a1", "A"), (key "a2", "B")] [(key "a1", "z1")]).map (·.1) == [key "a2"])]
  -- ── the samples the exporter prints ──────────────────────────────────
  let doms := declared { hostname := .hard, zone := .off }
  let pstate := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0), ("b1", .Slave, .Active, 0),
                           ("b2", .Master, .Active, 1), ("c1", .Slave, .Active, 1), ("c2", .Slave, .Active, 1),
                           ("d1", .Master, .Active, 2)]
  let pv : List (String × String) := [(key "a1", "A"), (key "a2", "A"), (key "b1", "B"), (key "b2", "B"),
                                      (key "c1", "C"), (key "c2", "C"), (key "d1", "A")]
  let smp := samples doms pstate 4 (fun _ => pv) pv (fun _ _ => true)
  let find := fun (n l : String) => (smp.find? fun (a, b, _) => a == n && b == l).map (·.2.2)
  r := r ++ [("samples: per partition seats / distinct / unknown (healthy partition 1 = 3 seats on 2 nodes)",
              find "partition_seats" "partition=\"1\",domain=\"node\"" == some 3.0
                && find "partition_distinct_domains" "partition=\"1\",domain=\"node\"" == some 2.0
                && find "partition_unknown_seats" "partition=\"1\",domain=\"node\"" == some 0.0)]
  r := r ++ [("samples: partition 3 has no seat, so no series; the single-copy partition 2 has seats 1 / distinct 1",
              (find "partition_seats" "partition=\"3\",domain=\"node\"").isNone
                && (find "partition_unknown_seats" "partition=\"3\",domain=\"node\"").isNone
                && find "partition_seats" "partition=\"2\",domain=\"node\"" == some 1.0)]
  r := r ++ [("samples: multicopy_min counts only partitions with >= 2 seats (partition 2, a single copy, is not the minimum)",
              find "multicopy_min_distinct_domains" "domain=\"node\"" == some 2.0)]
  r := r ++ [("samples: no zone series for a zone that is off; hard hostname with a clash that no layout avoids is unresolved (partition 0 copies on A, A, B)",
              !(smp.any fun (_, l, _) => (l.splitOn "domain=\"zone\"").length > 1)
                && (samples doms pstate 4 (fun _ => pv) pv (fun _ _ => false)).any fun (n, l, _) =>
                  n == "unresolved" && (l.splitOn "partition=\"0\"").length > 1 && (l.splitOn "NoValidPlacement").length > 1)]
  let onlySingle := withRoles [("a1", .Master, .Active, 0)]
  r := r ++ [("samples: only single-copy partitions → multicopy_min is absent (not 1)",
              (samples doms onlySingle 1 (fun _ => pv) pv (fun _ _ => true)).all fun (n, _, _) => n != "multicopy_min_distinct_domains")]
  let allA := withRoles [("a1", .Master, .Active, 0), ("a2", .Slave, .Active, 0)]
  let sA := samples doms allA 1 (fun _ => pv) pv (fun _ _ => false)
  r := r ++ [("samples: all copies on A, impossible: seats 2, distinct 1, unknown 0, unresolved emitted, unavoidable 1",
              sA.any (fun (n, _, v) => n == "unresolved" && v == 1.0)
                && sA.any (fun (n, _, v) => n == "unavoidable" && v == 1.0))]
  let pend := samples doms allA 1 (fun _ => pv.filter fun (k, _) => k != key "a2") pv (fun _ _ => true)
  r := r ++ [("samples: one of 2 seats unlocated: unknown 1, nothing unresolved (D6)",
              pend.any (fun (n, _, v) => n == "partition_unknown_seats" && v == 1.0)
                && !(pend.any fun (n, _, _) => n == "unresolved"))]
  r := r ++ [("samples: domain_unknown_pods counts scheduled pods without a value",
              (samples doms allA 1 (fun _ => pv.filter fun (k, _) => k != key "a2") pv (fun _ _ => true)).any
                fun (n, _, v) => n == "domain_unknown_pods" && v == 1.0)]
  -- ── template drift ───────────────────────────────────────────────────
  let hh : PlacementSpec := { hostname := .hard, zone := .off, declared := true }
  r := r ++ [("template: hostname DoNotSchedule and no zone constraint match [hostname hard, zone off]",
              (templateMismatches hh [(hostnameKey, "DoNotSchedule")]).isEmpty)]
  r := r ++ [("template: a zone constraint where zone is declared off is a mismatch",
              (templateMismatches hh [(hostnameKey, "DoNotSchedule"), (zoneKey, "ScheduleAnyway")]).length == 1)]
  r := r ++ [("template: zone hard declared but the constraint was removed by hand is a mismatch naming the key",
              let mm := templateMismatches { hh with zone := .hard } [(hostnameKey, "DoNotSchedule")]
              mm.length == 1 && ((mm.head!.splitOn zoneKey).length == 2))]
  r := r ++ [("template: hostname declared hard but the template says ScheduleAnyway is a mismatch",
              (templateMismatches hh [(hostnameKey, "ScheduleAnyway")]).length == 1)]
  r := r ++ [("template: soft / soft with both ScheduleAnyway match",
              (templateMismatches { hostname := .soft, zone := .soft, declared := true }
                [(hostnameKey, "ScheduleAnyway"), (zoneKey, "ScheduleAnyway")]).isEmpty)]
  return r

end FlareOperator.UnitTestsPlacementDomains

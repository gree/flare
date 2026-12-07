/-
  UnitTestsNodeMoveVolume.lean — checks of the volume policy of the cordon
  move (StateMachine/NodeMove.lean: `assess`, keep / reseed / hold in `next`,
  the reseed steps S0..S6 of `step`). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.NodeMove

namespace FlareOperator.UnitTestsNodeMoveVolume

open FlareOperator.K8s
open FlareOperator.NodeMove

private def cfg : Config := {}
private def rcfg : Config := { volumePolicy := .reseed, reseedProvisioners := ["example.csi/disk"] }

private def pod (uid : String) (role : FlareRole) (serving : Bool := true) : CurPod :=
  { uid, terminating := false, ready := true, serving, role := some role, active := true, synced := true }

private def obs (now : Nat) (cur : Option CurPod) (cordoned : Bool := true) : Obs :=
  { nowMs := now, nodeCordoned := cordoned, cur }

private def copy (key node : String) : CopyFact :=
  { key, nodeName := node, active := true, sameHistory := true, repairOpen := false, dropIncreased := false }

private def phaseOf (p : Move × Action) : Phase := p.1.phase
private def actOf (p : Move × Action) : Action := p.2
private def rphaseOf (p : Move × Action) : Option RPhase := p.1.rs.map (·.phase)

-- ── a claim and its volume, as `assess` gets them ──────────────────────
private def pvi (name : String := "pv-old") : PvInfo :=
  { name, uid := "pu1", reclaim := "Delete", provisionedBy := "example.csi/disk" }
private def vr (pv : PvInfo := pvi) : VolRead :=
  { claim := "data-c-nodes-0", uid := "cu1", scName := "fast", volumeName := pv.name, pv := .ok pv, sc := .ok "example.csi/disk" }
private def allow : List String := ["example.csi/disk"]

private def whyOf (a : Assessment) : String := a.reseedWhy.getD ""
private def has (a : Assessment) (needle : String) : Bool := ((whyOf a).splitOn needle).length > 1

-- ── a reseed move ──────────────────────────────────────────────────────
private def rsv : Reseed :=
  { phase := .verify, gen := 7, claim := "data-c-nodes-0", claimUid := "cu1", pv := "pv-old", pvUid := "pu1" }

private def rmv (p : RPhase) : Move :=
  { id := "mv1-u1", node := "w1", pod := "c-nodes-0", podUid := "u1", key := "k0", role := "slave", partition := 0,
    phase := .reseeding, startedMs := 0, phaseMs := 0, volume := "reseed", rs := some { rsv with phase := p } }

private def cview (uid : String := "cu1") (term : Bool := false) (vol : String := "pv-old") : ClaimView :=
  { uid, terminating := term, volumeName := vol }
private def pview (reclaim : String := "Delete") (uid : String := "pu1") (deleting : Bool := false) : PvView :=
  { uid, reclaim, rv := "5", deleting }

private def ro (copies : Option Nat := some 2) (claim : Option (Option ClaimView) := some (some (cview)))
    (pv : Option (Option PvView) := some (some (pview))) (gen : Nat := 7) : ReseedObs :=
  { gen, copies, claim, pv }

private def robs (now : Nat) (cur : Option CurPod) (r : ReseedObs) : Obs := { obs now cur with rs := r }

private def oldPod : CurPod := pod "u1" .Proxy false
private def held (p : Move × Action) : Bool := p.1.held && p.2 == .none

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- ── assess: the five conditions ────────────────────────────────────
  let good := assess allow [vr]
  r := r ++ [("volume: a dynamically provisioned Delete claim of an allowlisted provisioner may be reseeded (plan records uids and policy)",
              match good.plan with
              | some p => p.claim == "data-c-nodes-0" && p.claimUid == "cu1" && p.pv == "pv-old" && p.pvUid == "pu1" && p.origPolicy == "Delete"
              | none => false)]
  r := r ++ [("volume: no storageClassName -> not reseeded",
              (assess allow [{ vr with scName := "" }]).plan.isNone && has (assess allow [{ vr with scName := "" }]) "no storageClassName")]
  r := r ++ [("volume: a StorageClass that cannot be read (RBAC denied / missing) -> not reseeded, the reason says so",
              let a := assess allow [{ vr with sc := .error "forbidden" }]
              a.plan.isNone && has a "could not be read")]
  r := r ++ [("volume: kubernetes.io/no-provisioner (static local volume) -> not reseeded",
              let a := assess ["kubernetes.io/no-provisioner"] [{ vr with sc := .ok "kubernetes.io/no-provisioner" }]
              a.plan.isNone && has a "no-provisioner")]
  r := r ++ [("volume: a PV not provisioned by the class's provisioner -> not reseeded",
              (assess allow [vr { pvi with provisionedBy := "" }]).plan.isNone
              && (assess allow [vr { pvi with provisionedBy := "other.csi/x" }]).plan.isNone)]
  r := r ++ [("volume: reclaimPolicy Retain -> not reseeded",
              let a := assess allow [vr { pvi with reclaim := "Retain" }]
              a.plan.isNone && has a "not Delete")]
  r := r ++ [("volume: a provisioner that is not in nodeReplacement.reseedProvisioners (empty by default) -> not reseeded",
              (assess [] [vr]).plan.isNone && has (assess [] [vr]) "reseedProvisioners"
              && (assess ["another.csi/x"] [vr]).plan.isNone)]
  r := r ++ [("volume: an unreadable PV, an unbound claim or two claims -> not reseeded",
              (assess allow [{ vr with pv := .error "forbidden" }]).plan.isNone
              && (assess allow [{ vr with volumeName := "" }]).plan.isNone
              && (assess allow [vr, vr]).plan.isNone)]
  r := r ++ [("volume: a pod with no claim (tmpfs) has nothing to reseed and is not blocked by reseed",
              let a := assess allow []
              !a.hasClaim && a.plan.isNone && a.reseedWhy.isNone && a.pinned.isNone && a.nodeBound.isNone)]
  -- pins: hold's rc80 rule, keep's warning
  let zone := { pvi with anyAffinity := true }
  r := r ++ [("volume: a zone-only nodeAffinity pins for hold (rc80) but is no node-bound warning for keep",
              (assess allow [vr zone]).pinned.isSome && (assess allow [vr zone]).nodeBound.isNone)]
  r := r ++ [("volume: a hostname affinity, a local or a hostPath volume is node-bound (keep warns)",
              (assess allow [vr { pvi with anyAffinity := true, hostnameAffinity := true }]).nodeBound.isSome
              && (assess allow [vr { pvi with localOrHost := true }]).nodeBound.isSome)]
  r := r ++ [("volume: an unreadable volume pins for hold (never taken for movable)",
              (assess allow [{ vr with pv := .error "x" }]).pinned.isSome)]
  r := r ++ [("volume: the PV JSON is read (annotation, reclaim policy, hostname and zone affinity, local)",
              let j := (Lean.Json.parse "{\"metadata\":{\"name\":\"p\",\"uid\":\"u\",\"annotations\":{\"pv.kubernetes.io/provisioned-by\":\"example.csi/disk\"}},\"spec\":{\"persistentVolumeReclaimPolicy\":\"Delete\",\"nodeAffinity\":{\"required\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"topology.example/zone\",\"operator\":\"In\",\"values\":[\"a\"]}]}]}}}}").toOption.getD Lean.Json.null
              let p := PvInfo.ofJson j
              let h := (Lean.Json.parse "{\"spec\":{\"nodeAffinity\":{\"required\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"kubernetes.io/hostname\",\"operator\":\"In\",\"values\":[\"n1\"]}]}]}},\"local\":{\"path\":\"/x\"}}}").toOption.getD Lean.Json.null
              p.name == "p" && p.uid == "u" && p.provisionedBy == "example.csi/disk" && p.reclaim == "Delete"
                && p.anyAffinity && !p.hostnameAffinity && !p.localOrHost
                && (PvInfo.ofJson h).hostnameAffinity && (PvInfo.ofJson h).localOrHost)]
  -- ── next: keep / hold / reseed ─────────────────────────────────────
  let others := [copy "a" "w2", copy "b" "w3"]
  let c0 : Cand := { pod := "c-nodes-0", key := "k0", uid := "u1", node := "w1", role := "slave", partition := 0, others,
                     successor := none, pinned := some "its claim data-c-nodes-0 is on volume pv-old, pinned to its node (nodeAffinity)",
                     hasClaim := true, plan := good.plan }
  let l0 : Ledger := {}
  r := r ++ [("volume: keep (default) moves a pod whose PV has a zone nodeAffinity (rc80 refused it); the move records no reseed",
              match (next cfg l0 ["w1"] [c0] 1).1 with
              | .start m => m.volume == "keep" && m.rs.isNone
              | .idle => false)]
  r := r ++ [("volume: hold keeps rc80: the same pod is blocked, the reason names the volume",
              match next { cfg with volumePolicy := .hold } l0 ["w1"] [c0] 1 with
              | (.idle, bl) => bl.length == 1 && (bl.head!.reason.splitOn "pv-old").length > 1
              | _ => false)]
  r := r ++ [("volume: reseed starts a claim that passes the conditions and records the plan",
              match (next rcfg l0 ["w1"] [c0] 1).1 with
              | .start m => m.volume == "reseed" && (m.rs.map (·.phase)) == some RPhase.verify && (m.rs.map (·.pvUid)) == some "pu1"
              | .idle => false)]
  r := r ++ [("volume: reseed with a claim that fails a condition: not started, blocked with 'reseed conditions not met'; the claim is not touched",
              let bad := { c0 with plan := none, reseedWhy := some "volume pv-old has reclaimPolicy Retain, not Delete" }
              match next rcfg l0 ["w1"] [bad] 1 with
              | (.idle, bl) => bl.length == 1 && (bl.head!.reason.splitOn "reseed conditions not met").length > 1
              | _ => false)]
  r := r ++ [("volume: reseed with no claim (tmpfs) moves like keep",
              match (next rcfg l0 ["w1"] [{ c0 with hasClaim := false, plan := none, pinned := none }] 1).1 with
              | .start m => m.rs.isNone
              | .idle => false)]
  -- minCopies N-1 pinned (design tests): N counts the moving copy
  r := r ++ [("volume: minCopies 3, this + 2 real: starts; this + 1: refused; minCopies 2 with 1 other: starts",
              (startBlock cfg "slave" ["w1"] [copy "a" "w2", copy "b" "w3"]).isNone
              && (startBlock cfg "slave" ["w1"] [copy "a" "w2"]).isSome
              && (startBlock { cfg with minCopies := 2 } "slave" ["w1"] [copy "a" "w2"]).isNone)]
  -- ── unserved -> reseeding (never released) ─────────────────────────
  let un : Move := { rmv .verify with phase := .unserved, phaseMs := 4000 }
  let drained := { obs 5000 (some oldPod) with inEndpoints := some false, quietMs := some 10000, currConnections := some 0,
                                               ownProxy := some true, rs := ro }
  let s0 := step rcfg un drained
  r := r ++ [("reseed: unserved with the drain proven -> reseeding S0 (not released: the guard never lets the eviction through)",
              phaseOf s0 == .reseeding && rphaseOf s0 == some RPhase.verify && s0.1.rs.any (·.gen == 7) && s0.1.releasedMs == 5000)]
  r := r ++ [("reseed: a reseeding move's eviction stays held in every step",
              [RPhase.verify, .retainOld, .deleteClaim, .deletePod, .awaitNewClaim, .resync, .releaseOld].all fun p =>
                match guard { moves := [rmv p] } ["w1"] "c-nodes-0" "u1" "w1" false (some FlareRole.Proxy) with
                | .hold _ => true | _ => false)]
  r := r ++ [("reseed: S0 keeps the pod's key held out of assignment until the new pod is resyncing",
              ({ moves := [rmv .verify] } : Ledger).heldKeys == ["k0"] && ({ moves := [rmv .deletePod] } : Ledger).heldKeys == ["k0"]
              && ({ moves := [rmv .awaitNewClaim] } : Ledger).heldKeys == ["k0"]
              && ({ moves := [rmv .resync] } : Ledger).heldKeys.isEmpty && ({ moves := [rmv .releaseOld] } : Ledger).heldKeys.isEmpty)]
  -- ── S0 verify ──────────────────────────────────────────────────────
  let v0 := rmv .verify
  let s0ok := step rcfg v0 (robs 6000 (some oldPod) (ro))
  r := r ++ [("reseed S0: N-1 real copies, uids and policy as recorded -> S1, the count recorded, nothing acted yet",
              rphaseOf s0ok == some RPhase.retainOld && s0ok.1.rs.any (·.copies == 2) && actOf s0ok == .none)]
  r := r ++ [("reseed S0: N-1 not met (1 of 2 needed) -> held, nothing changed, no action",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := some 1)))) && rphaseOf (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := some 1)))) == some RPhase.verify)]
  r := r ++ [("reseed S0: copies that cannot be counted, an unreadable claim or volume -> held",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (copies := none))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (claim := none))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := none)))))]
  r := r ++ [("reseed S0: a claim or PV with another uid, a PV that is no longer Delete -> held",
              held (step rcfg v0 (robs 6000 (some oldPod) (ro (claim := some (some (cview (uid := "cu9")))))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := some (some (pview (uid := "pu9")))))))
              && held (step rcfg v0 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Retain"))))))))]
  r := r ++ [("reseed S0: uncordon cancels (nothing of the volume was touched); the move is cancellable only in S0",
              phaseOf (step rcfg v0 (robs 6000 (some oldPod) (ro)) |> fun _ => step rcfg v0 { robs 6000 (some oldPod) (ro) with nodeCordoned := false }) == .cancelled
              && v0.cancellable && !(rmv .retainOld).cancellable && !(rmv .resync).cancellable)]
  r := r ++ [("reseed S1+: an uncordon does not stop the move (the volume is already changing)",
              phaseOf (step rcfg (rmv .retainOld) { robs 6000 (some oldPod) (ro) with nodeCordoned := false }) == .reseeding)]
  -- ── S1 retainOld ───────────────────────────────────────────────────
  let v1 := rmv .retainOld
  let s1 := step rcfg v1 (robs 6000 (some oldPod) (ro))
  r := r ++ [("reseed S1: the PV is Delete -> action retainOld (same generation: already recorded)", actOf s1 == .reseed .retainOld && s1.1 == v1)]
  let s1g := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
  r := r ++ [("reseed S1: under a NEW leader generation the step is recorded (gen 8) before the action",
              actOf s1g == .reseed .retainOld && s1g.1.rs.any (·.gen == 8) && s1g.1 != v1)]
  r := r ++ [("reseed S1: the PV already Retain -> S2 (idempotent after a restart)",
              rphaseOf (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Retain"))))))) == some RPhase.deleteClaim)]
  r := r ++ [("reseed S1: a PV with another uid, a claim with another uid, an unreadable PV -> held, no action",
              held (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := some (some (pview (uid := "pu9")))))))
              && held (step rcfg v1 (robs 6000 (some oldPod) (ro (claim := some (some (cview (uid := "cu9")))))))
              && held (step rcfg v1 (robs 6000 (some oldPod) (ro (pv := none)))))]
  -- ── S2 deleteClaim ─────────────────────────────────────────────────
  let v2 := rmv .deleteClaim
  let retained := ro (pv := some (some (pview (reclaim := "Retain"))))
  r := r ++ [("reseed S2: old PV Retain (read fresh) and N-1 -> action deleteClaim",
              actOf (step rcfg v2 (robs 6000 (some oldPod) retained)) == .reseed .deleteClaim)]
  r := r ++ [("reseed S2 (reviewer): the old PV is NOT Retain -> the claim is not deleted, held",
              held (step rcfg v2 (robs 6000 (some oldPod) (ro)))
              && held (step rcfg v2 (robs 6000 (some oldPod) (ro (pv := some (some (pview (reclaim := "Recycle")))))))
              && held (step rcfg v2 (robs 6000 (some oldPod) (ro (pv := none))))
              && held (step rcfg v2 (robs 6000 (some oldPod) { retained with pv := some none })))]
  r := r ++ [("reseed S2: N-1 fails right before the delete (1 of 2) or cannot be counted -> the claim is not deleted",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with copies := some 1 }))
              && held (step rcfg v2 (robs 6000 (some oldPod) { retained with copies := none })))]
  r := r ++ [("reseed S2: UID mismatch — a claim with another uid is there first -> held, not deleted",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some (some (cview (uid := "cu9"))) })))]
  r := r ++ [("reseed S2: another pod holds the name (uid mismatch) -> the claim is not deleted",
              held (step rcfg v2 (robs 6000 (some (pod "u9" .Proxy false)) retained))
              && held (step rcfg v2 (robs 6000 none retained)))]
  r := r ++ [("reseed S2: the claim is already Terminating or gone -> S3 (a restart after the delete)",
              rphaseOf (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some (some (cview (term := true))) })) == some RPhase.deletePod
              && rphaseOf (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some none })) == some RPhase.deletePod)]
  r := r ++ [("reseed S2: claim and PV both gone -> held (nothing more is done)",
              held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := some none, pv := some none })))]
  r := r ++ [("reseed S2: unreadable claim -> not deleted", held (step rcfg v2 (robs 6000 (some oldPod) { retained with claim := none })))]
  -- ── S3 deletePod ───────────────────────────────────────────────────
  let v3 := rmv .deletePod
  r := r ++ [("reseed S3: the recorded pod is there -> action deletePod (uid precondition by Main)",
              actOf (step rcfg v3 (robs 6000 (some oldPod) retained)) == .reseed .deletePod)]
  r := r ++ [("reseed S3: the pod is Terminating -> wait; gone or another uid -> S4",
              actOf (step rcfg v3 (robs 6000 (some { oldPod with terminating := true }) retained)) == .none
              && rphaseOf (step rcfg v3 (robs 6000 none retained)) == some RPhase.awaitNewClaim
              && rphaseOf (step rcfg v3 (robs 6000 (some (pod "u2" .Proxy false)) retained)) == some RPhase.awaitNewClaim)]
  -- ── S4 awaitNewClaim ───────────────────────────────────────────────
  let v4 := rmv .awaitNewClaim
  let oldTerm := ro (claim := some (some (cview (term := true))))
  let stray := { pod "u2" .Proxy false with ready := false }
  r := r ++ [("reseed S4: a pod made on the Terminating old claim (another uid, not Ready) is deleted by its uid",
              actOf (step rcfg v4 (robs 6000 (some stray) oldTerm)) == .reseed (.deleteStrayPod "u2"))]
  r := r ++ [("reseed S4: the old pod itself still going, or no pod yet -> wait",
              actOf (step rcfg v4 (robs 6000 (some { oldPod with terminating := true }) oldTerm)) == .none
              && actOf (step rcfg v4 (robs 6000 none oldTerm)) == .none)]
  let newClaim := ro (claim := some (some (cview (uid := "cu2") (vol := "pv-new"))))
  r := r ++ [("reseed S4: a new claim (another uid, another volume) and a new pod -> S5, the new claim recorded",
              let s := step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) newClaim)
              rphaseOf s == some RPhase.resync && s.1.rs.any (fun x => x.newClaimUid == "cu2" && x.newPv == "pv-new"))]
  r := r ++ [("reseed S4: a new claim without a new pod, an unbound one, or no claim yet -> wait",
              rphaseOf (step rcfg v4 (robs 6000 none newClaim)) == some RPhase.awaitNewClaim
              && actOf (step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) (ro (claim := some (some (cview (uid := "cu2") (vol := ""))))))) == .none
              && rphaseOf (step rcfg v4 (robs 6000 none (ro (claim := some none)))) == some RPhase.awaitNewClaim)]
  r := r ++ [("reseed S4: a new claim bound to the OLD volume -> held (stopped; the old volume stays Retain)",
              held (step rcfg v4 (robs 6000 (some (pod "u2" .Proxy false)) (ro (claim := some (some (cview (uid := "cu2") (vol := "pv-old"))))))))]
  -- ── S5 resync ──────────────────────────────────────────────────────
  let v5 := rmv .resync
  let np := fun (role : FlareRole) (active synced : Bool) => { pod "u2" role false with active, synced }
  r := r ++ [("reseed S5: Active, Ready, synced replica -> the serving label comes back; not synced -> wait",
              actOf (step rcfg v5 (robs 7000 (some (np .Slave true true)) (ro))) == .restoreServing
              && actOf (step rcfg v5 (robs 7000 (some (np .Slave true false)) (ro))) == .none
              && actOf (step rcfg v5 (robs 7000 (some (np .Proxy true true)) (ro))) == .none)]
  r := r ++ [("reseed S5: the new pod serves -> S6; never on a terminating pod",
              rphaseOf (step rcfg v5 (robs 7000 (some { np .Slave true true with serving := true }) (ro))) == some RPhase.releaseOld
              && actOf (step rcfg v5 (robs 7000 (some { np .Slave true true with terminating := true }) (ro))) == .none)]
  -- ── S6 releaseOld ──────────────────────────────────────────────────
  let v6 := rmv .releaseOld
  let kept := ro (copies := some 2) (pv := some (some (pview (reclaim := "Retain"))))
  r := r ++ [("reseed S6: N-1 real copies (the new one counts) and PV Retain -> action restoreDelete",
              actOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) kept)) == .reseed .restoreDelete)]
  r := r ++ [("reseed S6: N-1 fails (1 of 2) or cannot be counted -> the old PV stays Retain, held (FlareReseedOldVolumeKept), no action",
              held (step rcfg v6 (robs 8000 (some (np .Slave true true)) { kept with copies := some 1 }))
              && held (step rcfg v6 (robs 8000 (some (np .Slave true true)) { kept with copies := none })))]
  r := r ++ [("reseed S6 (reviewer): done only after the PV is back to Delete AND gone / being removed",
              let back := ro (pv := some (some (pview (reclaim := "Delete"))))
              phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) back)) == .reseeding
              && actOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) back)) == .none
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some (some (pview (reclaim := "Delete") (deleting := true))))))) == .done
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some none)))) == .done
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) kept)) != .done)]
  r := r ++ [("reseed S6: a PV with another uid, an unreadable PV -> not done",
              held (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := some (some (pview (uid := "pu9")))))))
              && phaseOf (step rcfg v6 (robs 8000 (some (np .Slave true true)) (ro (pv := none)))) == .reseeding)]
  -- ── deadlines ──────────────────────────────────────────────────────
  let late := step rcfg { rmv .awaitNewClaim with phaseMs := 0 } (robs (rcfg.resyncTimeoutMs + 1) none (ro (claim := some none)))
  r := r ++ [("reseed S4: the new claim / pod never comes -> STUCK after resyncTimeoutSeconds (phase kept, the old PV stays Retain)",
              late.1.stuck && phaseOf late == .reseeding && rphaseOf late == some RPhase.awaitNewClaim
              && ({ moves := [late.1] } : Ledger).active.isNone)]
  let lateHold := step rcfg v0 (robs (rcfg.unservedTimeoutMs + 1) (some oldPod) (ro (copies := some 0)))
  r := r ++ [("reseed S0: held past the deadline -> STUCK; a stuck S0 never advances, even when the copies are back",
              lateHold.1.stuck && actOf lateHold == .none
              && rphaseOf (step rcfg lateHold.1 (robs (rcfg.unservedTimeoutMs + 9) (some oldPod) (ro))) == some RPhase.verify)]
  -- ── restart from each recorded step ────────────────────────────────
  let phases := [RPhase.verify, .retainOld, .deleteClaim, .deletePod, .awaitNewClaim, .resync, .releaseOld]
  r := r ++ [("reseed: every recorded step survives the JSON record (operator restart) and steps the same",
              phases.all fun p =>
                let m := { rmv p with held := true, reason := "x" }
                match Move.fromJson? m.toJson with
                | some m2 => m2 == m && (step rcfg m2 (robs 6000 (some oldPod) retained)).2 == (step rcfg m (robs 6000 (some oldPod) retained)).2
                | none => false)]
  r := r ++ [("reseed: the ledger with a reseed move round-trips; a corrupt step record fails the whole read",
              (match Ledger.fromJson? ({ seq := 1, moves := [rmv .deleteClaim] } : Ledger).toJson with
               | some l => l == { seq := 1, moves := [rmv .deleteClaim] }
               | none => false)
              && (match (Lean.Json.parse "{\"moves\":[{\"id\":\"a\",\"node\":\"n\",\"pod\":\"p\",\"phase\":\"reseeding\",\"reseed\":{\"phase\":\"bogus\"}}]}") with
                  | .ok j => (Ledger.fromJson? j).isNone
                  | .error _ => false))]
  r := r ++ [("reseed: a failed save leaves the old record; stepping it again gives the same step (nothing was advanced)",
              let a := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
              let b := step rcfg v1 (robs 6000 (some oldPod) (ro (gen := 8)))
              a.1 == b.1 && a.2 == b.2 && a.1 != v1)]
  r := r ++ [("reseed: the move without its step record does nothing",
              let m := { rmv .verify with rs := none }
              actOf (step rcfg m (robs 6000 (some oldPod) (ro))) == .none && (step rcfg m (robs 6000 (some oldPod) (ro))).1.held)]
  return r

end FlareOperator.UnitTestsNodeMoveVolume

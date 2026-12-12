/-
  UnitTestsLeftWire.lean — the flared <-> operator wire of a marked window (P6 stage 3). `left_rejoin_wire_golden.txt` is what a REAL flared
  said at every step of a window (two real storages through the real ops: test/lib/test_left_rejoin_wire.cc writes it, ids and times replaced by
  names / stand-ins), and the operator's own parsers read it here: the stats lines `p0Confirmed`, `oldObsOf`, `grantedAct`, `installedAct` and
  the guard classification read, the successor's probe `parseProbe` reads, the grant and confirm answers. A change of the wire on one side that
  the other does not follow fails this check or the cutter that compares the file.
-/
import FlareOperator.StateMachine.OldMasterContinuation
import FlareOperatorTests.UnitTestsLeftCopy

namespace FlareOperator.UnitTestsLeftWire

open FlareOperator
open FlareOperator.LeftCopy
open FlareOperator.LeftContinuation
open FlareOperator.HandoverDrive (statLine historyResult)
open FlareOperator.UnitTestsLeftCopy (lc0 goodLimits)

def goldenText : String := include_str "left_rejoin_wire_golden.txt"

/-- the sections of the golden: `== name` then its lines -/
def sections : List (String × String) :=
  let rec go (ls : List String) (cur : Option String) (acc : List String) (out : List (String × String)) : List (String × String) :=
    match ls with
    | [] => match cur with | some n => out ++ [(n, "\n".intercalate acc)] | none => out
    | l :: rest =>
      if l.startsWith "== " then
        let out' := match cur with | some n => out ++ [(n, "\n".intercalate acc)] | none => out
        go rest (some (l.drop 3).trim) [] out'
      else if l.startsWith "#" || l.trim.isEmpty then go rest cur acc out
      else go rest cur (acc ++ [l.trim]) out
  go (goldenText.splitOn "\n") none [] []

def sec (name : String) : Option String := (sections.find? (·.1 == name)).map (·.2 ++ "\n")

/-- the record the window bound, as the golden's names say them (hid w1, partition 0, gen 5, leader epoch 7, H0 map version 12) -/
def lcW : LeftCopy :=
  { lc0 with hid := "w1", partition := 0, gen := 5, leaderEpoch := 7, mapVersion := 12, fromEpoch := "E1", leftCopyId := "OLDUUID:1",
             leftMasterId := "MID-1", leftIncarnation := "OLDINC", succMasterId := "MID-1", succIncarnation := "SUCCINC", succCopyId := "SUCCUUID:1" }

def results : List (String × Bool) :=
  let p0 := sec "old_stats_after_p0"
  let fenced := sec "old_stats_fenced"
  let granted := sec "old_stats_granted"
  let installed := sec "old_stats_installed"
  let probe := (sec "successor_probe").bind parseProbe
  let pin := sec "successor_pin"
  let confirm := sec "confirm_reply"
  let grantReply := sec "grant_reply"
  [("wire: the golden has every section a window passes through",
      sections.map (·.1) == ["old_stats_after_p0", "old_stats_fenced", "successor_probe", "successor_pin", "grant_reply", "old_stats_granted", "confirm_reply", "old_stats_installed"]),
   ("wire: P0 is CONFIRMED by what a real old master's stats say (marker pending <hid>, copy state left_pending, guard ok)",
      p0Confirmed lcW p0 && !p0Confirmed { lcW with hid := "w2" } p0 && !p0Confirmed lcW fenced),
   ("wire: a real fenced old master reads `fenced`, is forbidden as a promotion candidate, and is not the P0 state",
      ((fenced.bind (statLine · "left_guard")).map guardWord == some "fenced") && (fenced.bind (statLine · "left_guard")).any leftGuardForbids
        && !((p0.bind (statLine · "left_guard")).any leftGuardForbids)
        && (fenced.bind (statLine · "left_guard_marker")) == some "fenced w1" && (oldObsOf fenced false).guard == some "fenced"),
   ("wire: the successor's probe parses and carries the window's own v2 record (partition, generation, both copy ids, the digests)",
      match probe with
      | some p =>
        p.epoch == "E2" && p.masterId == "MID-1" && p.incarnation == "SUCCINC" && p.copyId == "SUCCUUID:1" && p.reason == "continued"
          && p.nextBase.isSome
          && (match p.record with
              | some r => r.hid == "w1" && r.fromEpoch == "E1" && r.toEpoch == "E2" && r.partition == 0 && r.gen == 5 && r.leaderEpoch == 7
                  && r.leftCopyId == "OLDUUID:1" && r.copyId == "SUCCUUID:1" && r.leftMasterId == "MID-1" && r.masterId == "MID-1"
                  && r.leftIncarnation == "OLDINC" && r.incarnation == "SUCCINC" && r.caughtUp && r.completed && r.mapVersion == 13
                  && r.lastLsn > 0 && r.seq > r.lastLsn && r.prevDigest.length == 64 && r.d2.length == 64
              | none => false)
      | none => false),
   ("wire: the pin owner the successor reports is the one the operator checks for (the old master's copy id and the hid)",
      pin.map (fun o => statLine o "wal_pin_left_owner" == some "OLDUUID:1" && statLine o "wal_pin_left_hid" == some "w1") == some true
        && pinOwnerTaken lcW pin),
   ("wire: the old master's answer to the grant line is `accepted`, and its stats then show the live grant (so the operator does not send it again)",
      (grantReply.bind historyResult) == some "accepted" && heldGrantOf granted == some ("w1", "g1", "live")
        && (installedOf granted).isNone),
   ("wire: the successor's confirm answer says ok with its nonce, the pin lease, the latch ttl and its latest sequence",
      (confirm.bind (statLine · "left_confirm_result")) == some "ok" && (confirm.bind (statLine · "left_confirm_latch_ttl_ms")) == some "30000"
        && (confirm.bind (statLine · "left_confirm_nonce")).isSome && (confirm.bind (statLine · "left_confirm_latest")).isSome),
   ("wire: after the install a real old master reports its guard ok, the consumed grant and the install's own record (H5) the operator reads",
      (installed.bind (statLine · "left_guard")) == some "ok"
        && installedOf installed == some { hid := "w1", grantId := "g1", fromEpoch := "E1", toEpoch := "E2", copyId := "OLDUUID:2" }
        && heldGrantOf installed == some ("w1", "g1", "consumed")),
   ("wire: the granted step reads the real stats: a live grant is waited for; the install ends the wait",
      let g : LeftCopy := { lcW with state := .granted, grantId := "g1", grantExpiresMs := 4000000000000, d2 := "x" }
      grantedAct g 1700000000000 (granted.map fun o => o ++ "STAT left_guard fenced:fenced\n") none == GrantedAct.wait
        && grantedAct g 1700000000000 installed none == GrantedAct.installed
        && grantedAct g 1700000000000 (some "STAT left_guard hold:hold:no_grant\nSTAT rocksdb_copy_id x\n") none == GrantedAct.held "the old master reports HOLD")]

end FlareOperator.UnitTestsLeftWire

/-
  UnitTestsHandoverWindow.lean — the rules behind the shorter master-absent
  window (StateMachine/HandoverWindow.lean). Called from UnitTests.run.
-/
import FlareOperator.StateMachine.HandoverWindow

namespace FlareOperator.UnitTestsHandoverWindow

open FlareOperator.HandoverWindow

private def statsReply : String := "STAT pid 1\r\nSTAT node_map_version 7\r\nEND\r\n"

def results : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  -- direct admin reads: switch, address age, reply completeness
  r := r ++ [("window: the direct reads are on unless FLARE_OPERATOR_DIRECT_ADMIN=off",
              directEnabled none && directEnabled (some "on") && directEnabled (some "") && !directEnabled (some "off"))]
  r := r ++ [("window: a pod address read 1 s ago is usable, one read 5 s ago (or in the future) is not",
              addrUsable 10000 11000 && addrUsable 10000 10000 && addrUsable 10000 14999
                && !addrUsable 10000 15000 && !addrUsable 10000 20000 && !addrUsable 10000 9999)]
  r := r ++ [("window: a direct request needs the switch on, an allowed command, a non-empty IP and a recent listing",
              useDirect true "stats" "10.0.0.1" 100 200 && !useDirect false "stats" "10.0.0.1" 100 200
                && !useDirect true "stats" "" 100 200 && !useDirect true "stats" "10.0.0.1" 100 9000
                && !useDirect true "copy_discard r1 delete c1" "10.0.0.1" 100 200)]
  r := r ++ [("window: only stats and the handover's history / wal_pin lines go directly (copy_discard, rebuild_resume, authority stay on the exec)",
              directAllowed "stats" && directAllowed "history arm h-1 7" && directAllowed "history prepare h-1 0 k a b 1 m 2 i"
                && directAllowed "history discard h-1" && directAllowed "wal_pin release h-1"
                && !directAllowed "copy_discard r1 delete c1" && !directAllowed "rebuild_resume" && !directAllowed "authority status 0"
                && !directAllowed "statsx" && !directAllowed "history" && !directAllowed "")]
  r := r ++ [("window: only a reply with an END line is an answer (no END = not read: the exec decides)",
              (directAnswer statsReply).isSome && (directAnswer "STAT pid 1\r\nSTAT x 2\r\n").isNone
                && (directAnswer "").isNone && (directAnswer "SERVER_ERROR busy\r\n").isNone
                && (directAnswer "STAT end_of 1\r\nENDING\r\n").isNone
                && (directAnswer "STAT a 1\nEND\n").isSome)]
  r := r ++ [("window: a direct answer is returned unchanged",
              directAnswer statsReply == some statsReply)]
  -- the status write beside the prepare's reads
  r := r ++ [("window: a prepare result stands only when the preparing write was confirmed",
              (prepareResult true (some 3)) == some 3 && (prepareResult false (some 3)).isNone
                && (prepareResult true (none : Option Nat)).isNone && (prepareResult false (none : Option Nat)).isNone)]
  r := r ++ [("window: no request that changes anything before the write AND the lease are confirmed",
              prepareMaySend true true && !prepareMaySend true false && !prepareMaySend false true
                && !prepareMaySend false false)]
  -- the lease reading a status write left behind
  r := r ++ [("window: a young reading of this operator with time to spare stands in for the renew",
              leaseStands "op-1" "op-1" false 15 1 1000 1500)]
  r := r ++ [("window: another holder, an expired lease or an old reading does not stand in",
              !leaseStands "op-1" "op-2" false 15 1 1000 1500 && !leaseStands "op-1" "op-1" true 15 1 1000 1500
                && !leaseStands "op-1" "op-1" false 15 1 1000 2500)]
  r := r ++ [("window: a reading with less than the write's margin left does not stand in",
              !leaseStands "op-1" "op-1" false 15 9 1000 1500 && leaseStands "op-1" "op-1" false 15 8 1000 1500)]
  r := r ++ [("window: the time the reading's own call took counts as elapsed (it started 1.4 s before)",
              leaseStands "op-1" "op-1" false 15 8 1000 1500 && !leaseStands "op-1" "op-1" false 15 8 1000 2400
                && !leaseStands "op-1" "op-1" false 7 1 1000 1500)]
  -- the pod list that serves a send
  r := r ++ [("window: a pod list younger than 1 s serves a send, an older one (or a future one) does not",
              podsListUsable 5000 5500 && podsListUsable 5000 5999 && !podsListUsable 5000 6000
                && !podsListUsable 5000 4000)]
  -- the E2E bound
  r := r ++ [("window: the bound under history continuation is W/2 (10 s of 20 s), under the old 3/4 (15 s)",
              continuationWindowBoundMs 20000 == 10000 && continuationWindowBoundMs 20000 < 20000 * 3 / 4
                && continuationWindowBoundMs 20000 > 6967 && continuationWindowBoundMs 20000 < 12384)]
  -- the window's required participants (a slow pod does not stretch the window)
  r := r ++ [("window: V1 is required of the old master, the successor and the prepared replicas",
              requiredV1 "n2" "n0" ["n1"] == ["n2", "n0", "n1"] && requiredV1 "n2" "n0" [] == ["n2", "n0"]
                && requiredV1 "n2" "n0" ["n0"] == ["n2", "n0"])]
  r := r ++ [("window: V2 is required of the successor and the sealed replicas, NOT of the old master",
              requiredV2 "n0" ["n1"] == ["n0", "n1"] && !(requiredV2 "n0" ["n1"]).contains "n2"
                && requiredV2 "n0" [] == ["n0"])]
  r := r ++ [("window: a send waits for the stragglers 200 ms after the last required pod answered, no longer",
              stragglerMs == 200
                && !sendMayStop (some ["n0"]) false none 9000
                && !sendMayStop (some ["n0"]) false (some 1000) 1199
                && sendMayStop (some ["n0"]) false (some 1000) 1200
                && sendMayStop (some ["n0"]) false (some 1000) 9000)]
  r := r ++ [("window: with no required set a send waits for every target (as before), and stops when all finished",
              !sendMayStop none false none 99999 && !sendMayStop none false (some 1) 99999
                && sendMayStop none true none 0 && sendMayStop (some ["n0"]) true none 0)]
  r := r ++ [("window: the required participants confirm when each is among the confirmed keys (a missing or unconfirmed one: no)",
              requiredConfirmed (some ["n0", "n1"]) ["n0", "n1"] false
                && !requiredConfirmed (some ["n0", "n1"]) ["n0"] false
                && !requiredConfirmed (some ["n0", "n1"]) [] false
                && !requiredConfirmed (some []) ["n0"] false
                && requiredConfirmed (some ["n0"]) [] true
                && requiredConfirmed none [] true && !requiredConfirmed none ["n0"] false)]
  -- the ordinary sequence's decision made before V1
  r := r ++ [("window: a decision made before V1 stands only for the version, the binding and the commit decision it was made on",
              (legacyDecisionStands 12 11 true true).isNone
                && (legacyDecisionStands 12 12 true true).isSome && (legacyDecisionStands 12 10 true true).isSome
                && (legacyDecisionStands 12 11 false true).isSome && (legacyDecisionStands 12 11 true false).isSome)]
  r := r ++ [("window: a decision that does not stand says which of the three changed",
              (legacyDecisionStands 12 14 true true).any (·.startsWith "the map version")
                && (legacyDecisionStands 12 11 false true).any (·.startsWith "the successor's pod")
                && (legacyDecisionStands 12 11 true false).any (·.startsWith "the successor's reading"))]
  return r

end FlareOperator.UnitTestsHandoverWindow

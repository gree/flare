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
  return r

end FlareOperator.UnitTestsHandoverWindow

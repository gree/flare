/-
  UnitTestsWindowApi.lean — fewer K8s API round trips inside the master-absent
  window (Issue flare-window-api-reduction; StateMachine/WindowApi.lean,
  docs/window-api-reduction.md): the account of the window's serial calls and
  their deadline, the participant set fixed before V1 and the pod list hint (a),
  the V2 intent the ledger names and its resend after each crash point (c), and
  the identity a reply proves (d). Called from UnitTests.run.
-/
import Lean.Data.Json
import FlareOperator.StateMachine.Handover
import FlareOperator.StateMachine.HandoverDrive
import FlareOperator.StateMachine.HandoverWindow
import FlareOperator.StateMachine.WindowApi
import FlareOperator.StateMachine.PromotionEvidence
import FlareOperator.K8s.WindowApiLog
import FlareOperator.E2E.AbsentWindow

namespace FlareOperator.UnitTestsWindowApi

open FlareOperator.K8s

open FlareOperator.Handover
open FlareOperator.WindowApi

private def has (s sub : String) : Bool := (s.splitOn sub).length > 1

-- ═══════════════════════════════════════════════════════════════════════
-- the account
-- ═══════════════════════════════════════════════════════════════════════

private def c (label : String) (s e : Nat) (inTime : Bool := true) : Call :=
  { label, startMs := s, endMs := e, inTime }

private def accountResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  r := r ++ [("account: no call = no round", serialCount [] == 0 && serialMs [] == 0)]
  r := r ++ [("account: calls one after the other are as many rounds as calls",
              serialCount [c "a" 0 200, c "b" 200 300, c "c" 310 500] == 3)]
  r := r ++ [("account: calls that overlap are ONE round (they ran beside each other)",
              serialCount [c "write" 0 100, c "re-read" 5 210, c "lease" 8 190] == 1
                && serialMs [c "write" 0 100, c "re-read" 5 210, c "lease" 8 190] == 210)]
  r := r ++ [("account: the order of recording does not matter",
              serialCount [c "c" 310 500, c "a" 0 200, c "b" 200 300] == 3
                && serialCount [c "re-read" 5 210, c "write" 0 100, c "persist" 300 500] == 2)]
  -- the window the evidence shows, before and after the change
  let before := [c "lease fence" 0 202, c "status write" 217 299, c "successor re-read" 299 501,
                 c "node-map persist" 501 710, c "pod list" 710 858]
  let after := [c "lease fence" 0 202, c "status write" 217 299, c "successor re-read" 220 422,
                c "lease read" 220 400, c "node-map persist" 430 639]
  r := r ++ [("account: the 5-call window of the evidence is 5 serial rounds", serialCount before == 5)]
  r := r ++ [("account: with the re-read and the lease read beside the status write and no pod list it is 3 rounds",
              serialCount after == 3 && (serialMs after) < serialMs before)]
  let line := summary 1090 before
  r := r ++ [("account: the WINDOW TIMING API line has the round count, the calls, the window and each call's time",
              has line "WINDOW TIMING API: 5 serial API round(s), 5 call(s) in a window of 1090 ms"
                && has line "lease fence 202 ms" && has line "pod list 148 ms")]
  let late := summary 2500 [c "lease fence" 0 2000 false]
  r := r ++ [("account: a call past its deadline is named in the line",
              has late "1 call(s) hit the 2000 ms deadline")]
  r := r ++ [("account: the deadline of one call is the window's own bound (a longer call fails the window anyway)",
              apiDeadlineMs == FlareOperator.HandoverWindow.windowBoundMs)]
  return r

/-- the E2E reads the operator's own account back from its log -/
private def e2eScanResults : List (String × Bool) :=
  let calls := [c "lease fence" 0 202, c "status write" 217 299, c "successor re-read" 220 422, c "node-map persist" 430 639]
  let ln := "[flare-operator] p0 " ++ summary 1090 calls
  let late := "[flare-operator] p0 " ++ summary 2600 [c "lease fence" 0 2000 false, c "node-map persist" 2005 2100]
  let log := "noise\n" ++ ln ++ "\n" ++ late ++ "\n[flare-operator] WINDOW TIMING API: lease fence did not finish in 2000 ms; the caller takes its failure path"
  [("e2e scan: the WINDOW TIMING API lines of a log give the serial rounds, the calls, the window and the deadline hits",
    FlareOperator.E2E.AbsentWindow.apiScan log ==
      [{ rounds := 3, calls := 4, windowMs := 1090, late := 0 }, { rounds := 2, calls := 2, windowMs := 2600, late := 1 }])
  , ("e2e scan: the line a call that missed its deadline logs is found as a deadline line (and is not an account line)",
    (FlareOperator.E2E.AbsentWindow.apiDeadlineLines log).length == 1
      && (FlareOperator.E2E.AbsentWindow.apiScan log).length == 2)
  , ("e2e scan: a log with no window has no account line", (FlareOperator.E2E.AbsentWindow.apiScan "nothing here").isEmpty)]

/-- the deadline and the account run (IO) -/
def accountResultsIO : IO (List (String × Bool)) := do
  let mut r : List (String × Bool) := []
  -- no window open: a call runs as it always did, nothing is recorded
  FlareOperator.WindowApiLog.windowApiRef.set none
  let x ← FlareOperator.WindowApiLog.bounded "t" 0 (pure 7)
  r := r ++ [("account (IO): outside a window `bounded` is the call itself and records nothing",
              x == 7 && (← FlareOperator.WindowApiLog.windowApiRef.get).isNone)]
  -- a window open: recorded calls are counted, the window closes with a line and resets
  FlareOperator.WindowApiLog.openWindow
  let _ ← FlareOperator.WindowApiLog.timed "get pods" (IO.sleep 20)
  let _ ← FlareOperator.WindowApiLog.timed "patch configmap" (IO.sleep 20)
  let n := match ← FlareOperator.WindowApiLog.windowApiRef.get with
    | some (_, cs) => serialCount cs
    | none => 0
  r := r ++ [("account (IO): two serial calls in an open window are two rounds", n == 2)]
  -- two calls beside each other are one round
  FlareOperator.WindowApiLog.openWindow
  let t1 ← IO.asTask (FlareOperator.WindowApiLog.timed "a" (IO.sleep 60))
  let t2 ← IO.asTask (FlareOperator.WindowApiLog.timed "b" (IO.sleep 60))
  let _ ← IO.wait t1
  let _ ← IO.wait t2
  let n2 := match ← FlareOperator.WindowApiLog.windowApiRef.get with
    | some (_, cs) => serialCount cs
    | none => 0
  r := r ++ [("account (IO): two calls made beside each other are one round", n2 == 1)]
  FlareOperator.WindowApiLog.closeWindow "t"
  r := r ++ [("account (IO): the close resets the account", (← FlareOperator.WindowApiLog.windowApiRef.get).isNone)]
  -- the deadline: a call that does not finish gets the failure value, in about the deadline
  FlareOperator.WindowApiLog.openWindow
  let t0 ← IO.monoMsNow
  let y ← FlareOperator.WindowApiLog.bounded "slow" (Except.error "deadline" : Except String Nat)
            (do IO.sleep 3000; pure (Except.ok 1))
  let dt := (← IO.monoMsNow) - t0
  let recorded := match ← FlareOperator.WindowApiLog.windowApiRef.get with
    | some (_, cs) => cs.any fun k => k.label == "slow" && !k.inTime
    | none => false
  r := r ++ [("deadline: a call over its deadline answers its failure value (the caller's failure path) and is recorded as late",
              (match y with | .error _ => true | .ok _ => false) && dt < 2600 && dt ≥ 1900 && recorded)]
  let z ← FlareOperator.WindowApiLog.bounded "fast" (Except.error "deadline" : Except String Nat) (pure (Except.ok 5))
  r := r ++ [("deadline: a call in time answers its own value", (match z with | .ok 5 => true | _ => false))]
  FlareOperator.WindowApiLog.windowApiRef.set none
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (a) the participant set fixed before V1, the hint
-- ═══════════════════════════════════════════════════════════════════════

private def pod (k u ip : String) : Part := { key := k, uid := u, ip }

private def listing : List Part :=
  [pod "m:12121" "um" "10.0.0.1", pod "s:12121" "us" "10.0.0.2", pod "r1:12121" "u1" "10.0.0.3", pod "r2:12121" "u2" "10.0.0.4"]

private def statsOf (uid : String) : Option String :=
  some s!"STAT pod_uid {uid}\r\nSTAT curr_items 3\r\nEND\r\n"

private def hintResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  r := r ++ [("fixSet: every listed pod with a UID and an address is in the set; the required keys are among them",
              (match fixSet ["m:12121", "s:12121"] listing with | .ok f => f.length == 4 | .error _ => false))]
  r := r ++ [("fixSet: a required key that is not listed is not fixed (and named)",
              (match fixSet ["m:12121", "x:12121"] listing with | .error w => has w "x:12121" | .ok _ => false))]
  r := r ++ [("fixSet: a required pod with no address (Pending) is not fixed",
              (match fixSet ["s:12121"] [pod "s:12121" "us" ""] with | .error _ => true | .ok _ => false))]
  r := r ++ [("fixSet: a listed pod with no UID is never a recipient",
              (match fixSet [] [pod "s:12121" "" "10.0.0.2", pod "m:12121" "um" "10.0.0.1"] with
                | .ok f => f.map (·.key) == ["m:12121"] | .error _ => false))]
  r := r ++ [("beforeV1: the successor and the old master are the pods the handover was decided for",
              (beforeV1 listing [("s:12121", "us"), ("m:12121", "um")]).isNone)]
  r := r ++ [("beforeV1: a successor replaced under the same name (another UID) does not stand",
              (beforeV1 listing [("s:12121", "us-new")]).any (has · "s:12121"))]
  r := r ++ [("beforeV1: an old master that is not listed does not stand",
              (beforeV1 (listing.filter (·.key != "m:12121")) [("m:12121", "um")]).isSome)]
  -- the reply names its pod
  r := r ++ [("replyPodUid: the UID the reply names; none for an absent, empty or `-` line",
              replyPodUid (statsOf "us") == some "us" && replyPodUid (statsOf "-") == none
                && replyPodUid (some "STAT curr_items 3\r\nEND\r\n") == none && replyPodUid none == none)]
  r := r ++ [("replyBound: only a reply that names the expected pod is a proof (not another pod, not none)",
              replyBound "us" (statsOf "us") && !replyBound "us" (statsOf "other") && !replyBound "us" (statsOf "-")
                && !replyBound "us" none && !replyBound "" (statsOf ""))]
  -- before the V2 commit: the required participants
  let need := [("s:12121", statsOf "us"), ("r1:12121", statsOf "u1")]
  r := r ++ [("participantsStand: the successor and the prepared replica answer as the pods fixed before V1",
              (participantsStand listing need).isNone)]
  r := r ++ [("participantsStand: a participant replaced (the address now another pod, which names its own UID) does not stand",
              (participantsStand listing [("s:12121", statsOf "us"), ("r1:12121", statsOf "u9")]).any (has · "r1:12121"))]
  r := r ++ [("participantsStand: an IP reused by a pod of the same cluster that is not the fixed one does not stand",
              (participantsStand listing [("s:12121", statsOf "u2")]).isSome)]
  r := r ++ [("participantsStand: a participant that does not answer is unknown and does not stand",
              (participantsStand listing [("s:12121", none)]).isSome)]
  r := r ++ [("participantsStand: a reply with no pod_uid (flared without the downward API) is unknown and does not stand",
              (participantsStand listing [("s:12121", some "STAT curr_items 3\r\nEND\r\n")]).isSome)]
  r := r ++ [("participantsStand: a participant that was not in the set fixed before V1 (a new pod) does not stand",
              (participantsStand listing [("new:12121", statsOf "unew")]).any (has · "not in the participant set"))]
  r := r ++ [("participantsStand: no participant to judge stands only for the empty need",
              (participantsStand listing []).isNone)]
  -- the hint serves a send
  r := r ++ [("hintUsable: young, non-empty, and holding every key the send needs",
              hintUsable 1000 1500 listing ["s:12121", "r1:12121"]
                && !hintUsable 1000 1500 listing ["s:12121", "new:12121"]
                && !hintUsable 1000 1500 [] ["s:12121"]
                && !hintUsable 1000 (1000 + hintMaxAgeMs) listing ["s:12121"]
                && !hintUsable 2000 1500 listing ["s:12121"])]
  -- uidAgrees (d)
  r := r ++ [("uidAgrees (d): the reply and the API read name the same pod, or the reply names none (the API read is the proof)",
              uidAgrees (some "us") (statsOf "us") && uidAgrees (some "us") (some "STAT x 1\r\nEND\r\n")
                && uidAgrees none (some "STAT x 1\r\nEND\r\n"))]
  r := r ++ [("readFresh (d): a re-read started within the deadline before the commit is fresh; an older one, one in the future and one that timed out (no start) are not",
              readFresh 1000 1500 && readFresh 1000 (1000 + apiDeadlineMs) && !readFresh 1000 (1001 + apiDeadlineMs)
                && !readFresh 1500 1000 && !readFresh 0 1000)]
  r := r ++ [("restart (d): the same pod with another flared boot id or copy id is another binding (the commit's identity compare)",
              (FlareOperator.PromotionEvidence.bindingOf (some "us") (some "STAT reconstruction_boot_id 7\r\nSTAT rocksdb_copy_id c1\r\nEND\r\n"))
                != (FlareOperator.PromotionEvidence.bindingOf (some "us") (some "STAT reconstruction_boot_id 8\r\nSTAT rocksdb_copy_id c1\r\nEND\r\n")))]
  r := r ++ [("uidAgrees (d): a reply that names another pod than the API read is not the successor's (a reused address)",
              !uidAgrees (some "us") (statsOf "other") && !uidAgrees none (statsOf "us"))]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (c) the V2 intent and its resend at each crash point
-- ═══════════════════════════════════════════════════════════════════════

private def base : Entry :=
  { partition := 0, oldMaster := "m:12121", successor := "s:12121", startedMs := 1000, phaseMs := 1000,
    phase := .committingReplicas, attempt := 1, v1 := some 5, demotedMs := 1100, hid := "p0-a1-1100",
    prepared := [("r1:12121", "u1|b1|c1")], drainProven := true }

/-- the payload of the cluster map at the V2 commit (what the digest stands for) -/
private def intentOf (v : Nat) (digest : String) : Intent :=
  { version := v, digest, participants := ["s:12121", "r1:12121"] }

private def withV2 (v : Nat) (digest : String) : Entry :=
  withIntent (recordSent base v) digest ["s:12121", "r1:12121"]

private def intentResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let e := withV2 6 "dig-A"
  r := r ++ [("intent: an entry that holds a V2 names its version, digest and participants",
              e.intent == some (intentOf 6 "dig-A"))]
  r := r ++ [("intent: an entry with no V2 names no intent", base.intent.isNone)]
  r := r ++ [("intent: a new V2 version carries no intent until its commit names one (recordSent clears the old one)",
              (recordSent { (withV2 6 "dig-A") with v2 := none, phase := .promoting } 9).intent == some { version := 9, digest := "", participants := [] })]
  -- the ledger JSON carries it
  let j := (Ledger.toJson { entries := [e] })
  let back := (Ledger.fromJson? j).bind (·.entries.head?)
  r := r ++ [("intent: the ledger JSON round trip keeps the digest and the participants",
              back.map (·.intent) == some (some (intentOf 6 "dig-A")) && back == some e)]
  r := r ++ [("intent: an older record (no digest in the JSON) reads as the version alone",
              ((Ledger.fromJson? (Ledger.toJson { entries := [recordSent base 6] })).bind (·.entries.head?)).map
                (fun x => x.v2Digest.isEmpty && x.v2Parts.isEmpty) == some true)]
  -- the ledger names the V2 the live map holds (before any publish)
  r := r ++ [("names: the confirmed record with the same version, digest and participants names it",
              HandoverDrive.durableNamesV2 [e] e)]
  r := r ++ [("names: the same version with another payload digest is NOT named (the publish stays held)",
              !HandoverDrive.durableNamesV2 [withV2 6 "dig-A"] (withV2 6 "dig-B"))]
  r := r ++ [("names: the same version for other participants is NOT named",
              !HandoverDrive.durableNamesV2 [withIntent (recordSent base 6) "dig-A" ["s:12121"]] e)]
  r := r ++ [("names: another version is not named (as before)",
              !HandoverDrive.durableNamesV2 [withV2 7 "dig-A"] e)]
  r := r ++ [("names: a record from an older operator (no digest) names the version alone, as before",
              HandoverDrive.durableNamesV2 [recordSent base 6] e)]
  r := r ++ [("gate: a V2 the ledger names with another digest holds every publish (v2Unrecorded)",
              !(HandoverDrive.v2Unrecorded [withV2 6 "dig-B"] [withV2 6 "dig-A"]).isEmpty
                && (HandoverDrive.v2Unrecorded [withV2 6 "dig-A"] [withV2 6 "dig-A"]).isEmpty)]
  -- the resend of the recorded V2: only the live map that IS it
  let i := intentOf 6 "dig-A"
  r := r ++ [("resend: the live map at the recorded version with the recorded digest is resent (nothing committed)",
              resendMatches i 6 "dig-A" && HandoverDrive.fixedVersionIntent true e 6 "dig-A" == some 6)]
  r := r ++ [("resend: the live map at the version with another payload is NOT the recorded V2",
              !resendMatches i 6 "dig-B" && HandoverDrive.fixedVersionIntent true e 6 "dig-B" == none)]
  r := r ++ [("resend: another live version is not resent (the version-advance path)",
              HandoverDrive.fixedVersionIntent true e 7 "dig-A" == none && HandoverDrive.fixedVersionIntent true e 5 "dig-A" == none)]
  r := r ++ [("resend: not for an entry that is not a continuation's full send, and not without a V2",
              HandoverDrive.fixedVersionIntent false e 6 "dig-A" == none
                && HandoverDrive.fixedVersionIntent true base 6 "dig-A" == none)]
  r := r ++ [("resend: an older record (no digest) is resent on the version alone, as before",
              HandoverDrive.fixedVersionIntent true (recordSent base 6) 6 "anything" == some 6)]
  -- crash injection: what the leader that finds the ledger does at each crash point
  -- (the ledger names the intent before ANY publish: the V2-recorded write precedes the persist and the sends)
  let ledgerAtCrash := some i
  -- (1) before the ConfigMap persist: the persisted map is still V1's, the live map V1
  r := r ++ [("crash before the persist: the live map is below the recorded version: advance (commit and record, then publish)",
              recover ledgerAtCrash 5 "dig-V1" == .advance)]
  -- (2) after the persist, before any publish
  r := r ++ [("crash after the persist, before the publish: the live map IS the recorded V2: the same V2 is resent, none committed",
              recover ledgerAtCrash 6 "dig-A" == .resendSame 6)]
  -- (3) partway through the publish (some pods have it): the same
  r := r ++ [("crash partway through the publish: the same V2 is resent (idempotent: a pod that has it applies nothing new)",
              recover ledgerAtCrash 6 "dig-A" == .resendSame 6)]
  -- (4) after the publish, before the `promoting` write
  r := r ++ [("crash after the publish, before the promoting write: the ledger names V2, the same V2 is resent, none committed twice",
              recover ledgerAtCrash 6 "dig-A" == .resendSame 6)]
  -- (5) takeover by another leader whose live map moved on (a registration) or differs
  r := r ++ [("takeover: the new leader's live map is a later version: advance (never the old V2 as if it were live)",
              recover ledgerAtCrash 7 "dig-A2" == .advance)]
  r := r ++ [("takeover: the new leader's live map at the recorded version holds ANOTHER payload: advance, never a resend",
              recover ledgerAtCrash 6 "dig-OTHER" == .advance)]
  r := r ++ [("takeover: no V2 in the ledger: advance (nothing is resent for an intent the ledger does not name)",
              recover none 6 "dig-A" == .advance)]
  -- no double commit: a resend is not a commit and `advance` records before it publishes
  r := r ++ [("no double commit: a resend leaves the recorded intent as it is; advance takes a NEW version that must be recorded (recordSent clears the old intent)",
              (recover ledgerAtCrash 6 "dig-A" == .resendSame 6)
                && (recordSent { e with v2 := none } 7).intent != e.intent)]
  return r

-- ═══════════════════════════════════════════════════════════════════════
-- (c) crash injection: the window's V2 sequence, a process that dies at each point, the process that resumes
-- ═══════════════════════════════════════════════════════════════════════

/-- What the world holds at a moment of the V2 sequence of a continuation window:
    the ledger (what the API server holds), the persisted node map (the ConfigMap), what
    was published to pods (every one with the intent the ledger named at that moment),
    and the number of V2 commits made. -/
private structure World where
  ledger : Entry
  persisted : Nat × String
  published : List (Nat × String × Bool)
  commits : Nat := 0
  deriving Repr

/-- the V2 payload: who is master of which partition once the successor is promoted -/
private def payload : String := "dig-A"

private def startWorld : World :=
  { ledger := { base with phase := .committingReplicas }, persisted := (5, "dig-V1"), published := [] }

/-- A process runs the V2 sequence up to (and including) step `upTo`, then dies:
    0 = V2 committed in memory only, 1 = the ledger names the intent (V2-recorded write),
    2 = the ConfigMap holds it, 3 = sent to the prepared replicas, 4 = sent to every pod,
    5 = the `promoting` write after the publish. Memory is lost at the crash. -/
private def runUpTo (w : World) (upTo : Nat) (v : Nat) (digest : String) : World := Id.run do
  let mut w := w
  let e := withIntent (recordSent { base with phase := .committingReplicas } v) digest ["s:12121", "r1:12121"]
  if upTo ≥ 0 then w := { w with commits := w.commits + 1 }
  if upTo ≥ 1 then w := { w with ledger := e }
  if upTo ≥ 2 then w := { w with persisted := (v, digest) }
  -- every publish carries the intent the ledger names AT THAT MOMENT
  let named := fun (w : World) => HandoverDrive.durableNamesV2 [w.ledger] e
  if upTo ≥ 3 then w := { w with published := w.published ++ [(v, digest, named w)] }
  if upTo ≥ 4 then w := { w with published := w.published ++ [(v, digest, named w)] }
  if upTo ≥ 5 then w := { w with ledger := { e with phase := .promoting } }
  return w

/-- The process that resumes: its live map is what was persisted (memory is lost); it reads the
    ledger. The same V2 is resent (no commit) while the live map IS it; otherwise it takes the
    version-advance path: commit live + 1 with the payload, name it in the ledger, persist, publish. -/
private def resume (w : World) (livePayload : String) : World :=
  let (lv, ld) := w.persisted
  match recover w.ledger.intent lv ld with
  | .resendSame v =>
    -- the ledger names it already; the resend is a publish only
    { w with published := w.published ++ [(v, ld, HandoverDrive.durableNamesV2 [w.ledger] w.ledger)] }
  | .advance =>
    let v := lv + 1
    let e := withIntent (recordSent { base with phase := .committingReplicas } v) livePayload ["s:12121", "r1:12121"]
    let w := { w with commits := w.commits + 1 }
    let w := { w with ledger := e }                                -- recorded before ...
    let w := { w with persisted := (v, livePayload) }              -- ... the persist ...
    { w with published := w.published ++ [(v, livePayload, HandoverDrive.durableNamesV2 [w.ledger] e)] }  -- ... and the publish

private def crashResults : List (String × Bool) := Id.run do
  let mut r : List (String × Bool) := []
  let published := fun (w : World) => w.published
  let namedAll := fun (w : World) => w.published.all fun (_, _, n) => n
  let distinctVersions := fun (w : World) => (w.published.map fun (v, _, _) => v).eraseDups.length
  -- the uncrashed run is the reference: the ledger names the intent before every publish
  let full := runUpTo startWorld 5 6 payload
  r := r ++ [("crash model: the uncrashed sequence publishes only V2 the ledger named before the publish, one commit, one version",
              namedAll full && full.commits == 1 && distinctVersions full == 1 && full.published.length == 2)]
  -- crash at each point, then the resuming process
  let cases : List (Nat × String) :=
    [(0, "after the in-memory commit, before the ledger names it"),
     (1, "after the V2-recorded write, before the persist"),
     (2, "after the persist, before any publish"),
     (3, "partway: V2 sent to the prepared replicas only"),
     (4, "after the full publish, before the `promoting` write"),
     (5, "after the `promoting` write (the sequence is complete)")]
  for (n, what) in cases do
    let w1 := runUpTo startWorld n 6 payload
    let beforeResume := w1.published
    -- nothing was published before the ledger named the intent (up to the crash)
    r := r ++ [(s!"crash {what}: nothing the dead process published preceded the ledger's record of the intent",
                namedAll w1)]
    if n < 5 then
      let w2 := resume w1 payload
      -- the resuming process publishes only the intent the ledger names, in one version
      r := r ++ [(s!"crash {what}: the resuming process publishes only a V2 the ledger names, and every published copy is one version with one payload",
                  namedAll w2 && distinctVersions w2 == 1 && (w2.published.all fun (_, d, _) => d == payload))]
      -- no double commit: from the point the ledger named it and the map was persisted, the same V2 is resent, never committed again
      let expectCommits := if n ≥ 2 then 1 else 2
      r := r ++ [(s!"crash {what}: {if n ≥ 2 then "the same V2 is resent, no second commit" else "the lost in-memory V2 is committed once more (it was never persisted or published) and recorded before it is published"}",
                  w2.commits == expectCommits)]
      r := r ++ [(s!"crash {what}: the V2 the resuming process publishes is the version the ledger names",
                  (w2.published.drop beforeResume.length).all fun (v, _, _) => w2.ledger.v2 == some v)]
  -- takeover by another leader: the persisted map moved on (a registration), so the old V2 is not live
  let wT := runUpTo startWorld 2 6 payload
  let wT := { wT with persisted := (7, "dig-A+reg") }
  let wT2 := resume wT "dig-A+reg"
  r := r ++ [("takeover: a leader whose live map moved past the recorded V2 does not resend it as live: it commits the next version, records it, then publishes (never the old digest)",
              wT2.commits == 2 && namedAll wT2 && (wT2.published.all fun (v, d, _) => v == 8 && d == "dig-A+reg"))]
  -- takeover: the persisted map is at the recorded version but holds another payload
  let wP := runUpTo startWorld 2 6 payload
  let wP := { wP with persisted := (6, "dig-OTHER") }
  let wP2 := resume wP "dig-OTHER"
  r := r ++ [("takeover: the live map at the recorded version with another payload is not the recorded V2: advance, recorded before published",
              wP2.commits == 2 && namedAll wP2 && (wP2.published.all fun (v, d, _) => v == 7 && d == "dig-OTHER"))]
  return r

private def mkNode (name : String) (role : FlareRole) (st : FlareState) (part : Int) : FlareNode :=
  { serverName := name, serverPort := 12121, role := role, state := st, partition := part }

/-- the payload digest is what a V2 means: who is master of which partition -/
private def digestResults : List (String × Bool) :=
  let m := mkNode "m" .Master .Active 0
  let s := mkNode "s" .Slave .Active 0
  let p := mkNode "p" .Proxy .Active (-1)
  let s1 : FlareClusterState := { nodeMap := [("m:12121", m), ("s:12121", s), ("p:12121", p)] }
  let s2 : FlareClusterState := { nodeMap := [("p:12121", p), ("s:12121", s), ("m:12121", m)] }
  let promoted : FlareClusterState :=
    { nodeMap := [("m:12121", { m with role := .Proxy, partition := -1 }), ("s:12121", { s with role := .Master }), ("p:12121", p)] }
  [("digest: the same members in another order have the same digest (it is not the order they were added in)",
    payloadDigest s1 == payloadDigest s2)
  , ("digest: promoting the successor (the payload of V2) changes it",
    payloadDigest s1 != payloadDigest promoted)
  , ("digest: it does not move with the map version (a registration's bump alone is not another payload)",
    payloadDigest { s1 with nodeMapVersion := 9 } == payloadDigest s1)
  , ("digest: a fixed-size hex string", (payloadDigest s1).length == 32)]

/-- the lease read before a status write, the unknown CAS, the overlap (reviewer conditions 1, 2, 4) -/
private def leaseWriteResults : List (String × Bool) :=
  let ok := fun (holder : String) (exp : Bool) (known : Option Nat) (ep : Nat) (rem : Int) =>
    HandoverDrive.leaseReuseAllowed "me" holder exp known ep rem
  let ent : Handover.Entry := { partition := 3, oldMaster := "a:1", successor := "b:1", phase := .committingReplicas }
  let other : Handover.Entry := { ent with phase := .promoting }
  [("lease reuse: allowed for the holder, same epoch, time left above CAS bound + skew + margin (7 s)",
    ok "me" false (some 4) 4 7 && ok "me" false none 4 12)
  , ("lease reuse: refused when the holder is another operator",
    !ok "you" false (some 4) 4 12)
  , ("lease reuse: refused when the lease is expired",
    !ok "me" true (some 4) 4 12)
  , ("lease reuse: refused when the leadership epoch (transitions) changed; the resourceVersion does not decide",
    !ok "me" false (some 4) 5 12 && ok "me" false (some 4) 4 12)
  , ("lease reuse: refused with short validity (6 s left: the CAS bound 4 + skew 1 + margin 1 is not exceeded)",
    !ok "me" false (some 4) 4 6 && !ok "me" false (some 4) 4 0 && !ok "me" false (some 4) 4 (-3))
  , ("lease reuse: an old reading is counted at its start, so a 8 s old reading of a 15 s lease (age 0) is too short, a 3 s old one is not",
    !HandoverDrive.leaseReuseAllowed "me" "me" false none 1 (HandoverDrive.leaseRemainingAt 15 0 1000 9000)
      && HandoverDrive.leaseReuseAllowed "me" "me" false none 1 (HandoverDrive.leaseRemainingAt 15 0 1000 4000))
  , ("cas unknown: a timeout and the call deadline are unknown outcomes; a refusal and a read failure are not",
    HandoverDrive.casOutcomeUnknown "handover CAS timed out after 4s (outcome unknown; re-read)"
      && HandoverDrive.casOutcomeUnknown "handover CAS: deadline"
      && !HandoverDrive.casOutcomeUnknown "handover CAS refused: the stored phase is ahead"
      && !HandoverDrive.casOutcomeUnknown "handover CAS: the record could not be read (exit 1); nothing was written")
  , ("cas unknown: read-back of the written entry resolves to landed (a lost response), another entry to not landed, no read to unreadable",
    HandoverDrive.resolveUnknown (some { entries := [ent] }) ent == .landed
      && HandoverDrive.resolveUnknown (some { entries := [{ ent with phase := .preparing }] }) ent == .notLanded
      && HandoverDrive.resolveUnknown (some {}) ent == .notLanded
      && HandoverDrive.resolveUnknown none ent == .unreadable
      && HandoverDrive.resolveUnknown (some { entries := [other] }) ent == .notLanded)
  , ("overlap: the lease read after a write runs beside the prepare only; never beside a commit, a send or a finish",
    HandoverDrive.overlapAllowed .prepare && !HandoverDrive.overlapAllowed .send
      && !HandoverDrive.overlapAllowed .finish && !HandoverDrive.overlapAllowed .none
      && !HandoverDrive.overlapAllowed .sendTargeted)]

set_option maxRecDepth 4096 in
/-- Every check: (name, ok). -/
def results : List (String × Bool) :=
  accountResults ++ e2eScanResults ++ hintResults ++ intentResults ++ digestResults ++ crashResults ++ leaseWriteResults

end FlareOperator.UnitTestsWindowApi

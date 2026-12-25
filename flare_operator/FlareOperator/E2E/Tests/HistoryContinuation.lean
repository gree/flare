/-
  E2E/Tests/HistoryContinuation.lean — history continuation across an
  ordered handover (docs/design-handover-history-continuation.md, Issue
  flare-promotion-forces-rebuild). Suites are added as the parts land:

  * `history-continuation-wal-pin-restart` (A1, design 6th revision): the
    WAL retention marker WAL_PIN outside the DB is read before DB::Open.
    The master's WAL TTL and size cap are made small (30 s, 16 MB) and more
    WAL than that is written, then flared is killed and restarted after the
    TTL (30 s; the pin is 115 s, inside the default 120 s limit): with the marker the WAL from S+1 is still served
    (`repl_sync_wal S+1` answers no `lsn_purged`); without it (the control)
    the same restart purges it and the answer is `lsn_purged` — the control
    shows the test really produces the deletion.

  The pin is storage-level, so it is exercised on a REPLICA (its own WAL
  holds the changes it applied): restarting a replica starts no failover,
  and flared cannot start without the operator (the index server), so the
  operator stays up (42065347622: with the operator at 0 the restarted
  flared never came back).
-/
import FlareOperator.E2E.Framework
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.Setup

namespace FlareOperator.E2E.Tests.HistoryContinuation

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.E2E.Setup
open FlareOperator.Kubectl

private def kindNode : String := "flare-e2e-control-plane"
private def podOf (fqdn : String) : String := (fqdn.splitOn ".").head?.getD fqdn

private def walPinCfg : ClusterConfig := {
  name := "hist-cont-wal-pin"
  «namespace» := "flare-hist-cont-wal-pin"
  partitions := 1
  replicas := 2
  operatorName := "flare-operator"
  debugPod := "debug-hist-cont-wal-pin"
  storageBackend := "rocksdb"
  useTmpfs := true
  tmpfsSize := "768Mi"
  flaredMemoryLimit := "768Mi"
  flaredMemoryRequest := "256Mi"
  -- small retention so a normal reopen purges the archived WAL; a small
  -- write buffer so the writes below switch WAL files and archive the old
  extraFlaredConf := "rocksdb-write-buffer-size-mb = 1\nrocksdb-wal-ttl-seconds = 30\nrocksdb-wal-size-limit-mb = 16\nrocksdb-max-total-wal-size-mb = 1"
}

private def nodeCmd (ip : String) (cmd : String) : IO String := do
  match ← execInDebugPod walPinCfg.debugPod walPinCfg.«namespace» s!"printf '{cmd}\\r\\nquit\\r\\n' | nc -w 10 {ip} {walPinCfg.flarePort}" with
  | .ok o => return o
  | .error e => return s!"ERROR {e}"

private def statOf (out key : String) : Option String :=
  (out.splitOn "\n").findSome? fun l =>
    let l := (l.replace "\r" "").trim
    if l.startsWith s!"STAT {key} " then some (l.drop (s!"STAT {key} ").length) else none

private def stat (ip key : String) : IO (Option String) := do
  return statOf (← nodeCmd ip "stats") key

private def podIp (pod : String) : IO (Option String) := getPodIp pod walPinCfg.«namespace»

private def podUid (pod : String) : IO (Option String) := do
  match ← kubectlGetJsonpath "pod" pod walPinCfg.«namespace» "{.metadata.uid}" with
  | .ok o => return some o.trim
  | .error _ => return none

private def restartCount (pod : String) : IO Nat := do
  match ← kubectlGetJsonpath "pod" pod walPinCfg.«namespace» "{.status.containerStatuses[0].restartCount}" with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- kill -9 flared in `pod` from the kind node (pid 1 ignores signals from
    inside the pod); the tmpfs (emptyDir) survives a container restart. -/
private def killFlaredIn (pod : String) : IO (Except String String) := do
  match ← podUid pod with
  | none => return .error s!"no UID for {pod}"
  | some uid =>
    let u2 := uid.replace "-" "_"
    let out ← IO.Process.output { cmd := "docker", args := #["exec", kindNode, "sh", "-c",
      s!"n=0; for p in $(pgrep -x flared); do if grep -q -e '{uid}' -e '{u2}' /proc/$p/cgroup 2>/dev/null; then kill -9 $p && n=$((n+1)); fi; done; echo killed=$n"] }
    if out.exitCode == 0 && containsSubstr out.stdout "killed=1" then return .ok out.stdout.trim
    return .error s!"{out.stdout.trim} {out.stderr.trim}"

/-- ~`mb` MB of 50 kB random values on `ip` (STORED count). -/
private def writeMb (ip pfx : String) (mb : Nat) : IO Nat := do
  let count := mb * 20
  let cmd := s!"v=$(head -c 37500 /dev/urandom | base64 | tr -d '\\n'); len=$(printf %s \"$v\" | wc -c); (awk -v m={count} -v v=\"$v\" -v n=\"$len\" 'BEGIN\{for(i=0;i<m;i++) printf \"set {pfx}_%d 0 0 %d\\r\\n%s\\r\\n\", i, n, v}'; sleep 3) | nc -w 300 {ip} {walPinCfg.flarePort} | grep -c STORED"
  match ← execInDebugPod walPinCfg.debugPod walPinCfg.«namespace» cmd with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- The source's answer to a WAL read from `lsn` (master_id / epoch not
    checked: "-"), first line only. -/
private def walReadFrom (ip : String) (lsn : Nat) : IO String := do
  -- the reply carries binary WAL batches after its first line: the first
  -- 160 bytes with every other byte replaced by '?' (42070876131: kubectl
  -- refused the non-UTF-8 output; 42074557368: busybox tr has no [:print:])
  match ← execInDebugPod walPinCfg.debugPod walPinCfg.«namespace» s!"printf 'repl_sync_wal {lsn} - - 1 65536\r\nquit\r\n' | nc -w 10 {ip} {walPinCfg.flarePort} | head -c 160 | tr -c 'A-Za-z0-9 _:.-' '?'" with
  | .ok o => return o.trim
  | .error e => return s!"ERROR {e}"

private def nowMs : IO Nat := do
  let out ← IO.Process.output { cmd := "date", args := #["+%s%3N"] }
  return out.stdout.trim.toNat?.getD 0

/-- One cycle on the replica `pod`: S = its latest sequence; optionally pin
    from S; write past the caps on the master (the replica applies them into
    its own WAL); wait out the TTL; kill -9 the replica and wait until it
    answers again; read its WAL from S+1. -/
private def cycle (pod ip mIp : String) (pin : Option String) : IO (Except String (String × String)) := do
  let some s := (← stat ip "rocksdb_latest_sequence_number").bind String.toNat? | return .error "no rocksdb_latest_sequence_number"
  if let some hid := pin then
    -- within the default pin limit (120 s): writes + 40 s + the restart
    let r ← nodeCmd ip s!"wal_pin set {hid} {s} {(← nowMs) + 115000}"
    if !(containsSubstr r "STAT wal_pin_result pinned") then return .error s!"wal_pin set: {r.trim}"
  let stored ← writeMb mIp (pin.getD "ctl") 40
  if stored < 700 then return .error s!"stored {stored}/800 values"
  IO.sleep 40000
  let rc0 ← restartCount pod
  if let .error e ← killFlaredIn pod then return .error s!"kill: {e}"
  let back ← waitForCondition s!"{pod}'s flared answers after the restart" 300 do
    let some ipNow ← podIp pod | return false
    return (← restartCount pod) > rc0 && (← stat ipNow "wal_pin_state").isSome
  if !back then return .error "flared did not come back"
  let some ipNow ← podIp pod | return .error "no IP after the restart"
  let state := (← stat ipNow "wal_pin_state").getD "?"
  return .ok (← walReadFrom ipNow (s + 1), state)

def walPinRestartSuite : TestSuite := {
  name := "history-continuation-wal-pin-restart"
  setup := do
    deployCluster walPinCfg
    discard <| waitClusterSettled walPinCfg
  teardown := cleanupCluster walPinCfg
  onFailure := dumpClusterDiagnostics walPinCfg.«namespace» s!"app={walPinCfg.operatorName}"
  tests := [
    { name := "WAL_PIN (design 6th rev.): with the marker, a kill -9 restart after the WAL TTL still serves the WAL from S+1; without it (control) the same restart purges it (lsn_purged)"
      run := do
        let ns := walPinCfg.«namespace»
        let sync ← operatorTcpCmd walPinCfg.debugPod ns walPinCfg.operatorName walPinCfg.operatorPort "node sync"
        let entries := parseNodeSync sync
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master in the operator's map"
        let some sEntry := entries.find? (fun e => e.fqdn != mFqdn && e.role == 1 && e.state == 0) | return .fail "no Active slave"
        let some mIp ← podIp (podOf mFqdn) | return .fail "no master IP"
        let pod := podOf sEntry.fqdn
        let some ip ← podIp pod | return .fail "no replica IP"
        let pinned ← cycle pod ip mIp (some "hc-e2e-1")
        let (pinnedRead, pinnedState) ← match pinned with
          | .error e => return .fail s!"pinned cycle: {e}"
          | .ok r => pure r
        let some ip2 ← podIp pod | return .fail "no replica IP after the first cycle"
        let rel ← nodeCmd ip2 "wal_pin release hc-e2e-1"
        let control ← cycle pod ip2 mIp none
        let (ctlRead, ctlState) ← match control with
          | .error e => return .fail s!"control cycle: {e}"
          | .ok r => pure r
        IO.eprintln s!"# pinned: state after restart {pinnedState}; repl_sync_wal S+1 -> {pinnedRead.take 160}\n# release: {(statOf rel "wal_pin_result").getD rel.trim}\n# control: state after restart {ctlState}; repl_sync_wal S+1 -> {ctlRead.take 160}"
        if pinnedState != "active" then return .fail s!"after the pinned restart wal_pin_state is {pinnedState}, not active"
        if containsSubstr pinnedRead "lsn_purged" || containsSubstr pinnedRead "SERVER_ERROR" || containsSubstr pinnedRead "ERROR" then
          return .fail s!"with the marker the WAL from S+1 was not served: {pinnedRead}"
        if (statOf rel "wal_pin_result") != some "released" then return .fail s!"release: {rel.trim}"
        if !(containsSubstr ctlRead "lsn_purged") then
          return .fail s!"control: without the marker the restart did not purge the WAL (answer {ctlRead}) — the test did not produce the deletion"
        return .pass },
    { name := "WAL_PIN (A4): a pin whose deadline passes is released by the tick (state none, reason the deadline, released +1, deletions enabled again)"
      run := do
        let ns := walPinCfg.«namespace»
        let entries := parseNodeSync (← operatorTcpCmd walPinCfg.debugPod ns walPinCfg.operatorName walPinCfg.operatorPort "node sync")
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master"
        let some sEntry := entries.find? (fun e => e.fqdn != mFqdn && e.role == 1 && e.state == 0) | return .fail "no Active slave"
        let some ip ← podIp (podOf sEntry.fqdn) | return .fail "no replica IP"
        let some s := (← stat ip "rocksdb_latest_sequence_number").bind String.toNat? | return .fail "no latest sequence"
        let rel0 := ((← stat ip "wal_pin_released").bind String.toNat?).getD 0
        let r ← nodeCmd ip s!"wal_pin set hc-e2e-deadline {s} {(← nowMs) + 8000}"
        if !(containsSubstr r "STAT wal_pin_result pinned") then return .fail s!"wal_pin set: {r.trim}"
        let pinnedNow := (← stat ip "wal_pin_state") == some "active" && (← stat ip "wal_pin_deletions_disabled") == some "1"
        let released ← waitForCondition "the pin is released by its deadline" 40 do
          return (← stat ip "wal_pin_state") == some "none"
        let reason := (← stat ip "wal_pin_reason").getD "?"
        let rel1 := ((← stat ip "wal_pin_released").bind String.toNat?).getD 0
        let dis := (← stat ip "wal_pin_deletions_disabled").getD "?"
        IO.eprintln s!"# deadline pin: active while set={pinnedNow}; released={released}; reason {reason}; released {rel0} -> {rel1}; deletions_disabled {dis}"
        if !pinnedNow then return .fail "the pin was not active (deletions disabled) right after the set"
        if !released then return .fail "the pin was not released within 40 s of its 8 s deadline"
        if rel1 != rel0 + 1 then return .fail s!"wal_pin_released {rel0} -> {rel1}, want +1"
        if dis != "0" then return .fail s!"file deletions still disabled after the release ({dis})"
        return .pass },
    { name := "WAL_PIN (A4): an invalid marker is read before DB::Open and fails closed (state invalid, deletions disabled, the deadline does not release it); only release_invalid with this process's boot id releases it"
      run := do
        let ns := walPinCfg.«namespace»
        let entries := parseNodeSync (← operatorTcpCmd walPinCfg.debugPod ns walPinCfg.operatorName walPinCfg.operatorPort "node sync")
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master"
        let some sEntry := entries.find? (fun e => e.fqdn != mFqdn && e.role == 1 && e.state == 0) | return .fail "no Active slave"
        let pod := podOf sEntry.fqdn
        let some ip ← podIp pod | return .fail "no replica IP"
        -- the data dir of the image under test (persistent or tmpfs layout)
        let dir ← match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", "for d in /data/flare /tmp/flare; do [ -d $d ] && echo $d && break; done"] with
          | .ok o => pure o.trim | .error e => return .fail s!"no data dir: {e}"
        if dir.isEmpty then return .fail "no data dir found in the flared container"
        match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"printf 'v1 garbage\\n' > {dir}/WAL_PIN && sync"] with
        | .error e => return .fail s!"could not write the invalid marker: {e}"
        | .ok _ => pure ()
        let rc0 ← restartCount pod
        if let .error e ← killFlaredIn pod then return .fail s!"kill: {e}"
        let back ← waitForCondition s!"{pod}'s flared answers after the restart" 300 do
          let some ipNow ← podIp pod | return false
          return (← restartCount pod) > rc0 && (← stat ipNow "wal_pin_state").isSome
        if !back then return .fail "flared did not come back"
        let some ip2 ← podIp pod | return .fail "no IP after the restart"
        let st := (← stat ip2 "wal_pin_state").getD "?"
        let prot := (← stat ip2 "wal_pin_protected_open").getD "?"
        let dis := (← stat ip2 "wal_pin_deletions_disabled").getD "?"
        -- the tick does not release an invalid marker (no trusted deadline)
        IO.sleep 5000
        let stLater := (← stat ip2 "wal_pin_state").getD "?"
        let boot := (← stat ip2 "reconstruction_boot_id").getD ""
        let wrong ← nodeCmd ip2 s!"wal_pin release_invalid {boot}0"
        let ok ← nodeCmd ip2 s!"wal_pin release_invalid {boot}"
        let stAfter := (← stat ip2 "wal_pin_state").getD "?"
        let disAfter := (← stat ip2 "wal_pin_deletions_disabled").getD "?"
        let gone ← match ← kubectl ["exec", "-n", ns, pod, "-c", "flared", "--", "sh", "-c", s!"[ -e {dir}/WAL_PIN ] && echo present || echo absent"] with
          | .ok o => pure o.trim | .error _ => pure "?"
        IO.eprintln s!"# invalid marker in {dir}: after restart state {st} protected_open {prot} deletions_disabled {dis}; 5 s later {stLater}; release (wrong boot) {(statOf wrong "wal_pin_result").getD wrong.trim}; release (boot {boot}) {(statOf ok "wal_pin_result").getD ok.trim}; then state {stAfter} deletions_disabled {disAfter}, marker {gone}"
        if st != "invalid" then return .fail s!"after the restart wal_pin_state is {st}, not invalid"
        if prot != "1" || dis != "1" then return .fail s!"an invalid marker did not open protected (protected_open {prot}, deletions_disabled {dis})"
        if stLater != "invalid" then return .fail s!"the invalid marker was released without a request ({stLater})"
        if statOf wrong "wal_pin_result" != some "refused:boot_id" then return .fail s!"release_invalid with another boot id: {wrong.trim}"
        if statOf ok "wal_pin_result" != some "released" then return .fail s!"release_invalid with this boot id: {ok.trim}"
        if stAfter != "none" || disAfter != "0" || gone != "absent" then
          return .fail s!"after the release: state {stAfter}, deletions_disabled {disAfter}, marker {gone}"
        return .pass }
  ]
}

-- ─── a planned master switch keeps the remaining replica's copy (A4) ─────

private def hcCfg : ClusterConfig := {
  name := "hist-cont-handover"
  «namespace» := "flare-hist-cont-handover"
  partitions := 1
  replicas := 3
  operatorName := "flare-operator"
  debugPod := "debug-hist-cont-handover"
  storageBackend := "rocksdb"
  useTmpfs := true
  tmpfsSize := "512Mi"
  flaredMemoryLimit := "512Mi"
  flaredMemoryRequest := "256Mi"
  operatorEnv := [("FLARE_OPERATOR_HISTORY_CONTINUATION", "on")]
  -- the node guard refuses the master's first graceful delete and starts
  -- the ordered handover; without it the delete goes through and the
  -- failover rules promote (42117591864: no HANDOVER, a lagging promotion)
  nodeGuard := true
}

private def hcCmdIn (cfg : ClusterConfig) (ip cmd : String) : IO String := do
  match ← execInDebugPod cfg.debugPod cfg.«namespace» s!"printf '{cmd}\\r\\nquit\\r\\n' | nc -w 10 {ip} {cfg.flarePort}" with
  | .ok o => return o
  | .error e => return s!"ERROR {e}"

private def hcStatIn (cfg : ClusterConfig) (ip key : String) : IO (Option String) := do
  return statOf (← hcCmdIn cfg ip "stats") key

private def hcWriteIn (cfg : ClusterConfig) (ip pfx : String) (n : Nat) : IO Nat := do
  let cmd := s!"(awk 'BEGIN\{for(i=0;i<{n};i++) printf \"set {pfx}_%d 0 0 5\\r\\nvalue\\r\\n\", i}'; sleep 2) | nc -w 60 {ip} {cfg.flarePort} | grep -c STORED"
  match ← execInDebugPod cfg.debugPod cfg.«namespace» cmd with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

private def hcStat (ip key : String) : IO (Option String) := hcStatIn hcCfg ip key
private def hcWrite (ip pfx : String) (n : Nat) : IO Nat := hcWriteIn hcCfg ip pfx n

def handoverSuite : TestSuite := {
  name := "history-continuation-handover"
  setup := do
    deployCluster hcCfg
    discard <| waitClusterSettled hcCfg
  teardown := cleanupCluster hcCfg
  onFailure := dumpClusterDiagnostics hcCfg.«namespace» s!"app={hcCfg.operatorName}"
  tests := [
    { name := "history continuation (A4): a graceful delete of the master hands over and the remaining replica COMMITS the continued history — no staged rebuild, no snapshot bootstrap, same epoch as the new master, it follows the new master's writes"
      run := do
        let ns := hcCfg.«namespace»
        let view := fun (_ : Unit) => do
          return parseNodeSync (← operatorTcpCmd hcCfg.debugPod ns hcCfg.operatorName hcCfg.operatorPort "node sync")
        let entries ← view ()
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master"
        let slaves := (entries.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).map (podOf ·.fqdn)
        let [s1, s2] := slaves | return .fail s!"precondition: want 2 Active slaves, have {slaves}"
        let mPod := podOf mFqdn
        let some mIp ← getPodIp mPod ns | return .fail "no master IP"
        if (← hcWrite mIp "pre" 300) < 300 then return .fail "precondition writes not all STORED"
        -- both replicas follow the master's WAL up to its last sequence
        let caught ← waitForCondition "both replicas' follow cursor reaches the master's last sequence" 180 do
          let some l := (← hcStat mIp "rocksdb_latest_sequence_number").bind String.toNat? | return false
          let mut ok := true
          for r in [s1, s2] do
            let some ip ← getPodIp r ns | return false
            let c := (← hcStat ip "rocksdb_repl_last_lsn").bind String.toNat?
            let st := (← hcStat ip "repl_follow_state")
            ok := ok && c == some l && st == some "following"
          return ok
        if !caught then return .fail "precondition: the replicas did not catch up by WAL follow (is follow on?)"
        let mut before : List (String × (Option String × Option String)) := []
        for r in [s1, s2] do
          let some ip ← getPodIp r ns | return .fail s!"no IP for {r}"
          before := before ++ [(r, ((← hcStat ip "rocksdb_staged_switched"), (← hcStat ip "rocksdb_snapshot_bootstrap")))]
        let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
        -- refused first (the handover starts), allowed once the master is a
        -- proxy: repeat the graceful delete until the pod is gone
        let mUid ← match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => pure o.trim | .error _ => pure ""
        let gone ← waitForCondition s!"the master {mPod} is deleted after its handover (graceful deletes repeated)" 240 do
          discard <| kubectl ["delete", "pod", mPod, "-n", ns, "--wait=false"]
          match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => return o.trim != mUid
          | .error _ => return true
        if !gone then return .fail "the master was not deleted within 240 s (the node guard kept refusing)"
        -- the new master is one of the replicas; the other stays Slave/Active
        let switched ← waitForCondition "a replica is the Active master and the other an Active slave" 240 do
          let es ← view ()
          let m := (findMasterFqdn es 0).map podOf
          return m.any (fun x => x == s1 || x == s2)
            && (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0 && (podOf e.fqdn == s1 || podOf e.fqdn == s2)).length == 1
        if !switched then return .fail "no handover to a replica within 240 s"
        let es ← view ()
        let some newM := (findMasterFqdn es 0).map podOf | return .fail "no master after the switch"
        let other := if newM == s1 then s2 else s1
        let some oIp ← getPodIp other ns | return .fail "no IP for the remaining replica"
        let some nIp ← getPodIp newM ns | return .fail "no IP for the new master"
        let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={hcCfg.operatorName}", "--since-time", t0, "--tail=-1"] with
          | .ok o => pure o | .error _ => pure ""
        let flLog ← match ← kubectl ["logs", "-n", ns, other, "-c", "flared", "--since-time", t0] with
          | .ok o => pure o | .error _ => pure ""
        let committed := containsSubstr flLog "COMMITTED as replica"
        let after := ((← hcStat oIp "rocksdb_staged_switched"), (← hcStat oIp "rocksdb_snapshot_bootstrap"))
        let eO := (← hcStat oIp "rocksdb_source_epoch")
        let eN := (← hcStat nIp "rocksdb_source_epoch")
        let wrote ← hcWrite nIp "post" 200
        let follows ← waitForCondition "the remaining replica follows the new master" 120 do
          let some l := (← hcStat nIp "rocksdb_latest_sequence_number").bind String.toNat? | return false
          return ((← hcStat oIp "rocksdb_repl_last_lsn").bind String.toNat?) == some l
        let phases := (opLog.splitOn "\n").filter (fun l => containsSubstr l "HANDOVER p0" && containsSubstr l " -> ")
        IO.eprintln s!"# new master {newM}, remaining {other}: committed={committed}; staged/snapshot before {before.lookup other} after {after}; epoch remaining {eO} new master {eN}; post writes {wrote}/200; follows={follows}\n# phases: {phases.map (·.trim.take 160)}"
        if !committed then return .fail s!"the remaining replica {other} did not commit the continued history (no 'COMMITTED as replica' in its log)"
        if before.lookup other != some after then return .fail s!"the remaining replica rebuilt (staged/snapshot {before.lookup other} -> {after})"
        if eO.isNone || eO != eN then return .fail s!"epochs differ: remaining {eO}, new master {eN}"
        if wrote < 200 then return .fail s!"post-switch writes {wrote}/200"
        if !follows then return .fail "the remaining replica does not follow the new master's WAL"
        return .pass }
  ]
}

-- ─── a successor rebuilt by a full dump: its sequence space is its own ─────
-- (Issue flare-continuation-seqspace). A copy rebuilt by a full dump writes
-- only the live keys, so its RocksDB sequence is far below the cursor it
-- follows (the old master's space); its continuation commit mints a new
-- master_id. The replica that commits first must neither be judged "another
-- lineage" (a rebuild) while the successor still reports the left one, nor
-- keep the old history's position as its applied position.

private def ssCfg : ClusterConfig := { hcCfg with
  name := "hist-cont-seqspace"
  «namespace» := "flare-hist-cont-seqspace"
  debugPod := "debug-hist-cont-seqspace"
  -- an empty replacement pod would otherwise be bootstrapped from a RocksDB
  -- checkpoint, which keeps the source's sequence space — the very case this
  -- suite is not about. The env-gated test seam (inert unless set) refuses the
  -- snapshot so every rebuild here is a full dump.
  flaredEnv := [("FLARE_TEST_DISABLE_SNAPSHOT_BOOTSTRAP", "1")] }

/-- how many of `pfx_0 .. pfx_{n-1}` the node answers with a VALUE -/
private def ssCountGets (ip pfx : String) (n : Nat) : IO Nat := do
  let cmd := s!"(awk 'BEGIN\{for(i=0;i<{n};i++) printf \"get {pfx}_%d\\r\\n\", i}'; sleep 2) | nc -w 60 {ip} {ssCfg.flarePort} | grep -c '^VALUE'"
  match ← execInDebugPod ssCfg.debugPod ssCfg.«namespace» cmd with
  | .ok o => return o.trim.toNat?.getD 0
  | .error _ => return 0

/-- What a replica showed at one moment, for deciding "no rebuild from the
    start of the scenario to its end". Every field is an `Option`: a reading
    that failed is `none`, and `none` is never a pass. -/
private structure RebuildReading where
  started : Option String := none   -- reconstruction_started
  completed : Option String := none -- reconstruction_completed
  staged : Option String := none    -- rocksdb_staged_switched
  snapshot : Option String := none  -- rocksdb_snapshot_bootstrap
  copyId : Option String := none    -- rocksdb_copy_id
  uid : Option String := none       -- pod UID
  restarts : Option String := none  -- container restart count
  deriving Repr

/-- Log lines that only a rebuild (staged, snapshot or full-dump
    reconstruction) writes. -/
private def rebuildLogMarkers : List String :=
  ["NEEDS REBUILD", "staged rebuild may start", "snapshot bootstrap",
   "reconstruction via full dump", "reconstruction attempt"]

/-- `none` when nothing rebuilt between `b` and `a` (readings) and in `log`
    (the whole window); otherwise the reason. A missing reading, or a counter
    that went down (a restart resets it), is a failure — never a pass. -/
private def noRebuildVerdict (b a : RebuildReading) (log : String) : Option String := Id.run do
  for m in rebuildLogMarkers do
    if containsSubstr log m then return some s!"the log has a rebuild line ({m})"
  let counters : List (String × Option String × Option String) :=
    [("reconstruction_started", b.started, a.started), ("reconstruction_completed", b.completed, a.completed),
     ("rocksdb_staged_switched", b.staged, a.staged), ("rocksdb_snapshot_bootstrap", b.snapshot, a.snapshot)]
  for (k, x, y) in counters do
    match x, y with
    | some x, some y =>
      match x.trim.toNat?, y.trim.toNat? with
      | some xn, some yn =>
        if yn < xn then return some s!"{k} went down ({xn} -> {yn}): a restart reset it"
        if yn > xn then return some s!"{k} rose ({xn} -> {yn}): it rebuilt"
      | _, _ => return some s!"{k} unreadable ({x} / {y})"
    | none, _ => return some s!"{k} has no reading before"
    | _, none => return some s!"{k} has no reading after"
  let ids : List (String × Option String × Option String) :=
    [("rocksdb_copy_id", b.copyId, a.copyId), ("pod UID", b.uid, a.uid), ("container restart count", b.restarts, a.restarts)]
  for (k, x, y) in ids do
    match x, y with
    | some x, some y => if x != y then return some s!"{k} changed ({x} -> {y})"
    | none, _ => return some s!"{k} has no reading before"
    | _, none => return some s!"{k} has no reading after"
  return none

private def okR : RebuildReading :=
  { started := some "2", completed := some "2", staged := some "0", snapshot := some "0",
    copyId := some "c1", uid := some "u", restarts := some "0" }

-- negative self-checks: a replica that rebuilds during the wait and then follows is rejected
#guard (noRebuildVerdict okR okR "").isNone
#guard (noRebuildVerdict okR okR "x NEEDS REBUILD y").isSome
#guard (noRebuildVerdict okR okR "reconstruction via full dump completed").isSome
#guard (noRebuildVerdict okR { okR with started := some "3", completed := some "3", copyId := some "c2" } "").isSome
#guard (noRebuildVerdict okR { okR with staged := some "1" } "").isSome
#guard (noRebuildVerdict okR { okR with snapshot := some "0", completed := some "1" } "").isSome
#guard (noRebuildVerdict okR { okR with copyId := some "c2" } "").isSome
#guard (noRebuildVerdict okR { okR with uid := some "u2" } "").isSome
#guard (noRebuildVerdict okR { okR with restarts := some "1" } "").isSome
#guard (noRebuildVerdict { okR with staged := none } { okR with staged := none } "").isSome
#guard (noRebuildVerdict okR { okR with snapshot := none } "").isSome

private def readRebuild (cfg : ClusterConfig) (pod : String) : IO RebuildReading := do
  let ns := cfg.«namespace»
  let some ip ← getPodIp pod ns | return {}
  let stats := hcStatIn cfg ip
  let jp := fun (path : String) => do
    match ← kubectlGetJsonpath "pod" pod ns path with
    | .ok o => pure (if o.trim.isEmpty then none else some o.trim)
    | .error _ => pure none
  return { started := ← stats "reconstruction_started", completed := ← stats "reconstruction_completed"
           staged := ← stats "rocksdb_staged_switched", snapshot := ← stats "rocksdb_snapshot_bootstrap"
           copyId := ← stats "rocksdb_copy_id", uid := ← jp "{.metadata.uid}"
           restarts := ← jp "{.status.containerStatuses[0].restartCount}" }

def handoverSeqSpaceSuite : TestSuite := {
  name := "history-continuation-handover-seqspace"
  setup := do
    deployCluster ssCfg
    discard <| waitClusterSettled ssCfg
  teardown := cleanupCluster ssCfg
  onFailure := dumpClusterDiagnostics ssCfg.«namespace» s!"app={ssCfg.operatorName}"
  tests := [
    { name := "continuation onto a successor rebuilt by a full dump (its own sequence space): the other replica COMMITS and keeps following — no needs_rebuild, its applied position is in the new space, every acknowledged write is kept"
      run := do
        let ns := ssCfg.«namespace»
        let view := fun (_ : Unit) => do
          return parseNodeSync (← operatorTcpCmd ssCfg.debugPod ns ssCfg.operatorName ssCfg.operatorPort "node sync")
        let entries ← view ()
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master"
        let slaves := (entries.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).map (podOf ·.fqdn)
        let [s1, s2] := slaves | return .fail s!"precondition: want 2 Active slaves, have {slaves}"
        let mPod := podOf mFqdn
        let some mIp ← getPodIp mPod ns | return .fail "no master IP"
        -- the same 300 keys over and over: the master's sequence runs far
        -- ahead of its live keys, which is what a full dump does not copy
        let mut stored := 0
        for _ in [0:6] do
          stored := stored + (← hcWriteIn ssCfg mIp "pre" 300)
        if stored < 1800 then return .fail s!"precondition writes not all STORED ({stored}/1800)"
        -- rebuild each replica from an empty copy (tmpfs: a new pod starts empty)
        for r in [s1, s2] do
          discard <| kubectl ["delete", "pod", r, "-n", ns, "--wait=true"]
          let back ← waitForCondition s!"{r} is an Active slave again" 300 do
            let es ← view ()
            return (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0 && podOf e.fqdn == r).length == 1
          if !back then return .fail s!"{r} did not come back as an Active slave"
        let caught ← waitForCondition "both rebuilt replicas follow the master" 300 do
          let some l := (← hcStatIn ssCfg mIp "rocksdb_latest_sequence_number").bind String.toNat? | return false
          let mut ok := true
          for r in [s1, s2] do
            let some ip ← getPodIp r ns | return false
            let c := (← hcStatIn ssCfg ip "rocksdb_repl_last_lsn").bind String.toNat?
            let st := (← hcStatIn ssCfg ip "repl_follow_state")
            ok := ok && c == some l && st == some "following"
          return ok
        if !caught then return .fail "precondition: the rebuilt replicas did not catch up by WAL follow"
        -- the precondition of the whole test: the copies are in their own sequence space
        for r in [s1, s2] do
          let some ip ← getPodIp r ns | return .fail s!"no IP for {r}"
          let seq := (← hcStatIn ssCfg ip "rocksdb_latest_sequence_number").bind String.toNat?
          let cur := (← hcStatIn ssCfg ip "rocksdb_repl_last_lsn").bind String.toNat?
          let snaps := (← hcStatIn ssCfg ip "rocksdb_snapshot_bootstrap")
          IO.eprintln s!"# {r}: own sequence {seq}, follow cursor {cur}, snapshot bootstraps {snaps}"
          if snaps.getD "0" != "0" then return .fail s!"precondition: {r} was bootstrapped from a snapshot ({snaps}), not rebuilt by a full dump"
          match seq, cur with
          | some a, some c => if a >= c then return .fail s!"precondition: {r} was not rebuilt by a full dump (own sequence {a} >= cursor {c})"
          | _, _ => return .fail s!"precondition: {r} sequence / cursor unreadable"
        -- baseline of "no rebuild from here to the end of the scenario" (a missing
        -- reading here is the harness, a precondition failure)
        let mut before : List (String × RebuildReading) := []
        for r in [s1, s2] do
          let b ← readRebuild ssCfg r
          if b.started.isNone || b.completed.isNone || b.staged.isNone || b.snapshot.isNone || b.copyId.isNone || b.uid.isNone || b.restarts.isNone then
            return .fail s!"precondition: no complete rebuild reading of {r} before the handover ({repr b})"
          before := before ++ [(r, b)]
        let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
        let mUid ← match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => pure o.trim | .error _ => pure ""
        let gone ← waitForCondition s!"the master {mPod} is deleted after its handover (graceful deletes repeated)" 240 do
          discard <| kubectl ["delete", "pod", mPod, "-n", ns, "--wait=false"]
          match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => return o.trim != mUid
          | .error _ => return true
        if !gone then return .fail "the master was not deleted within 240 s (the node guard kept refusing)"
        let switched ← waitForCondition "a replica is the Active master and the other an Active slave" 240 do
          let es ← view ()
          let m := (findMasterFqdn es 0).map podOf
          return m.any (fun x => x == s1 || x == s2)
            && (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0 && (podOf e.fqdn == s1 || podOf e.fqdn == s2)).length == 1
        if !switched then return .fail "no handover to a replica within 240 s"
        let es ← view ()
        let some newM := (findMasterFqdn es 0).map podOf | return .fail "no master after the switch"
        let other := if newM == s1 then s2 else s1
        let some oIp ← getPodIp other ns | return .fail "no IP for the remaining replica"
        let some nIp ← getPodIp newM ns | return .fail "no IP for the new master"
        let flOther0 ← match ← kubectl ["logs", "-n", ns, other, "-c", "flared", "--since-time", t0] with
          | .ok o => pure o | .error _ => pure ""
        let flNew ← match ← kubectl ["logs", "-n", ns, newM, "-c", "flared", "--since-time", t0] with
          | .ok o => pure o | .error _ => pure ""
        let committed := containsSubstr flOther0 "COMMITTED as replica" && containsSubstr flNew "COMMITTED as successor"
        let wrote ← hcWriteIn ssCfg nIp "post" 200
        -- the replica keeps following, and what it reports as applied is in the new space
        let follows ← waitForCondition "the remaining replica follows the new master, applied position in the new master's space" 120 do
          let some l := (← hcStatIn ssCfg nIp "rocksdb_latest_sequence_number").bind String.toNat? | return false
          let applied := (← hcStatIn ssCfg oIp "repl_applied_lsn").bind String.toNat?
          return ((← hcStatIn ssCfg oIp "rocksdb_repl_last_lsn").bind String.toNat?) == some l
            && applied == some l && (← hcStatIn ssCfg oIp "repl_follow_state") == some "following"
        let kept ← ssCountGets nIp "pre" 300
        let keptPost ← ssCountGets nIp "post" 200
        -- the verdict on "no rebuild" is taken NOW: after the replica reached
        -- `following` and after the post writes, over the whole window since t0
        let flOther ← match ← kubectl ["logs", "-n", ns, other, "-c", "flared", "--since-time", t0] with
          | .ok o => pure o | .error e => pure s!"\u0000LOGERR {e}"
        let after ← readRebuild ssCfg other
        let verdict :=
          if containsSubstr flOther "\u0000LOGERR" then some "the log of the remaining replica could not be read"
          else match before.lookup other with
            | some b => noRebuildVerdict b after flOther
            | none => some "no baseline reading"
        IO.eprintln s!"# new master {newM}, remaining {other}: committed={committed}; no-rebuild verdict {verdict}; after {repr after}; post writes {wrote}/200; follows={follows}; kept pre {kept}/300 post {keptPost}/200"
        if !committed then return .fail s!"the continued history was not committed on both sides (replica {other}, successor {newM})"
        if let some why := verdict then return .fail s!"the remaining replica {other} rebuilt or could not be shown not to have: {why}"
        if wrote < 200 then return .fail s!"post-switch writes {wrote}/200"
        if !follows then return .fail "the remaining replica does not keep following in the new master's sequence space"
        if kept < 300 || keptPost < 200 then return .fail s!"acknowledged writes lost: pre {kept}/300, post {keptPost}/200"
        return .pass }
  ]
}

-- ─── control: WAL follow off — the replicas rebuild as before (A4) ─────

private def foCfg : ClusterConfig :=
  { hcCfg with
    name := "hist-cont-follow-off"
    «namespace» := "flare-hist-cont-follow-off"
    debugPod := "debug-hist-cont-follow-off"
    walFollow := false }

/-- The negative control of `handoverSuite`: the same planned handover with
    continuation on but WAL follow off (pf-dev's setting). Nothing proves the
    remaining replica holds the old master's history up to L, so the
    operator does not continue it ("is not continued", or no continuation at
    all) and it rebuilds as before (staged switch or snapshot bootstrap),
    ending on the new master's epoch with no write lost. -/
def handoverFollowOffSuite : TestSuite := {
  name := "history-continuation-handover-follow-off"
  setup := do
    deployCluster foCfg
    discard <| waitClusterSettled foCfg
  teardown := cleanupCluster foCfg
  onFailure := dumpClusterDiagnostics foCfg.«namespace» s!"app={foCfg.operatorName}"
  tests := [
    { name := "history continuation (A4 control): with WAL follow off a planned handover does not continue the remaining replica — it rebuilds as before, on the new master's epoch, with every key present"
      run := do
        let ns := foCfg.«namespace»
        let stat := hcStatIn foCfg
        let view := fun (_ : Unit) => do
          return parseNodeSync (← operatorTcpCmd foCfg.debugPod ns foCfg.operatorName foCfg.operatorPort "node sync")
        let entries ← view ()
        let some mFqdn := findMasterFqdn entries 0 | return .fail "no Active P0 master"
        let slaves := (entries.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).map (podOf ·.fqdn)
        let [s1, s2] := slaves | return .fail s!"precondition: want 2 Active slaves, have {slaves}"
        let mPod := podOf mFqdn
        let some mIp ← getPodIp mPod ns | return .fail "no master IP"
        -- the control's premise: follow is off on every pod
        for r in [mPod, s1, s2] do
          let some ip ← getPodIp r ns | return .fail s!"no IP for {r}"
          let st ← stat ip "repl_follow_state"
          if st == some "following" then return .fail s!"precondition: {r} follows the WAL ({st}); this control needs follow off"
        if (← hcWriteIn foCfg mIp "pre" 300) < 300 then return .fail "precondition writes not all STORED"
        IO.sleep 5000
        let mut before : List (String × (Option String × Option String)) := []
        for r in [s1, s2] do
          let some ip ← getPodIp r ns | return .fail s!"no IP for {r}"
          before := before ++ [(r, ((← stat ip "rocksdb_staged_switched"), (← stat ip "rocksdb_snapshot_bootstrap")))]
        let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
        let mUid ← match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => pure o.trim | .error _ => pure ""
        let gone ← waitForCondition s!"the master {mPod} is deleted after its handover (graceful deletes repeated)" 240 do
          discard <| kubectl ["delete", "pod", mPod, "-n", ns, "--wait=false"]
          match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
          | .ok o => return o.trim != mUid
          | .error _ => return true
        if !gone then return .fail "the master was not deleted within 240 s (the node guard kept refusing)"
        let switched ← waitForCondition "a replica is the Active master" 240 do
          let es ← view ()
          return ((findMasterFqdn es 0).map podOf).any (fun x => x == s1 || x == s2)
        if !switched then return .fail "no handover to a replica within 240 s"
        let es ← view ()
        let some newM := (findMasterFqdn es 0).map podOf | return .fail "no master after the switch"
        let other := if newM == s1 then s2 else s1
        let some nIp ← getPodIp newM ns | return .fail "no IP for the new master"
        -- the remaining replica rebuilds and comes back Active
        let rebuilt ← waitForCondition s!"the remaining replica {other} rebuilds and is an Active slave again" 300 do
          let some ip ← getPodIp other ns | return false
          let now := ((← stat ip "rocksdb_staged_switched"), (← stat ip "rocksdb_snapshot_bootstrap"))
          let es ← view ()
          let active := es.any fun e => podOf e.fqdn == other && e.role == 1 && e.state == 0 && e.partition == 0
          return active && before.lookup other != some now
        let some oIp ← getPodIp other ns | return .fail "no IP for the remaining replica"
        let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={foCfg.operatorName}", "--since-time", t0, "--tail=-1"] with
          | .ok o => pure o | .error _ => pure ""
        let flLog ← match ← kubectl ["logs", "-n", ns, other, "-c", "flared", "--since-time", t0] with
          | .ok o => pure o | .error _ => pure ""
        let committed := containsSubstr flLog "COMMITTED as replica"
        let notContinued := (opLog.splitOn "\n").any fun l =>
          containsSubstr l "HISTORY CONTINUATION" && (containsSubstr l s!"{other}" && containsSubstr l "is not continued"
            || containsSubstr l "no continuation, the replicas rebuild as before")
        let after := ((← stat oIp "rocksdb_staged_switched"), (← stat oIp "rocksdb_snapshot_bootstrap"))
        let eO ← stat oIp "rocksdb_source_epoch"
        let eN ← stat nIp "rocksdb_source_epoch"
        let items := ((← stat oIp "curr_items").bind String.toNat?)
        IO.eprintln s!"# new master {newM}, remaining {other}: rebuilt={rebuilt} (staged/snapshot {before.lookup other} -> {after}); committed={committed}; not-continued logged={notContinued}; epoch remaining {eO} new master {eN}; items {items}"
        if committed then return .fail s!"the remaining replica {other} committed a continued history with follow off"
        if !notContinued then return .fail "the operator did not log that the replica is not continued"
        if !rebuilt then return .fail s!"the remaining replica {other} did not rebuild within 300 s ({before.lookup other} -> {after})"
        if eO.isNone || eO != eN then return .fail s!"epochs differ after the rebuild: remaining {eO}, new master {eN}"
        if items.getD 0 < 300 then return .fail s!"the rebuilt replica has {items} items, want >= 300"
        return .pass }
  ]
}

-- ─── the operator's OnDelete rolling replaces the master by a handover (A4) ─

private def rlCfg : ClusterConfig :=
  { hcCfg with
    name := "hist-cont-rolling"
    «namespace» := "flare-hist-cont-rolling"
    debugPod := "debug-hist-cont-rolling" }

/-- The pods of the cluster as (name, uid, revision). -/
private def rlPods (cfg : ClusterConfig) : IO (List (String × String × String)) := do
  match ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"cluster={cfg.name}", "-o",
      "jsonpath={range .items[*]}{.metadata.name}|{.metadata.uid}|{.metadata.labels.controller-revision-hash}{\"\\n\"}{end}"] with
  | .ok o => return ((o.splitOn "\n").filterMap fun l => match l.trim.splitOn "|" with
      | [n, u, r] => if n.startsWith s!"{cfg.name}-nodes-" then some (n, u, r) else none
      | _ => none)
  | .error _ => return []

/-- A template change rolls the StatefulSet (OnDelete): the operator
    replaces the pods one at a time, the master last by a handover. The
    replica that is not the successor at that handover commits the
    continued history: its flared log shows `COMMITTED as replica` and no
    staged rebuild after it. Every key written before and during the roll
    is on the final master. -/
def handoverRollingSuite : TestSuite := {
  name := "history-continuation-handover-rolling"
  setup := do
    deployCluster rlCfg
    discard <| waitClusterSettled rlCfg
  teardown := cleanupCluster rlCfg
  onFailure := dumpClusterDiagnostics rlCfg.«namespace» s!"app={rlCfg.operatorName}"
  tests := [
    { name := "history continuation (A4): the operator's OnDelete rolling hands the master over and the replica that is not the successor COMMITS the continued history — no staged rebuild after the commit, every key on the final master"
      run := do
        let ns := rlCfg.«namespace»
        let stat := hcStatIn rlCfg
        let view := fun (_ : Unit) => do
          return parseNodeSync (← operatorTcpCmd rlCfg.debugPod ns rlCfg.operatorName rlCfg.operatorPort "node sync")
        let some mFqdn := findMasterFqdn (← view ()) 0 | return .fail "no Active P0 master"
        let some mIp ← getPodIp (podOf mFqdn) ns | return .fail "no master IP"
        if (← hcWriteIn rlCfg mIp "pre" 300) < 300 then return .fail "precondition writes not all STORED"
        let pods0 ← rlPods rlCfg
        if pods0.length != 3 then return .fail s!"precondition: want 3 pods, have {pods0.map (·.1)}"
        let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
        match ← kubectl ["patch", "statefulset", s!"{rlCfg.name}-nodes", "-n", ns, "--type=merge", "-p",
            s!"\{\"spec\":\{\"template\":\{\"metadata\":\{\"annotations\":\{\"e2e.flare.gree.net/roll\":\"{t0}\"}}}}}"] with
        | .error e => return .fail s!"could not change the StatefulSet template: {e}"
        | .ok _ => pure ()
        -- every pod replaced (new uid) and the cluster settled: 1 master, 2 Active slaves
        let rolled ← waitForCondition "every pod is replaced by the operator's rolling and the partition is 1 master + 2 Active slaves" 900 do
          let ps ← rlPods rlCfg
          let replaced := ps.length == 3 && pods0.all fun (n, u, _) => ps.any fun (n', u', _) => n' == n && u' != u
          let es ← view ()
          let slaves := (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).length
          return replaced && (findMasterFqdn es 0).isSome && slaves == 2
        if !rolled then return .fail "the rolling did not replace every pod and settle within 900 s"
        let some newM := (findMasterFqdn (← view ()) 0).map podOf | return .fail "no master after the rolling"
        let some nIp ← getPodIp newM ns | return .fail "no IP for the final master"
        let wrote ← hcWriteIn rlCfg nIp "post" 200
        -- the commit, and no staged rebuild after it, in the committing pod's log
        let mut committer : Option String := none
        let mut rebuiltAfter := false
        for (n, _, _) in ← rlPods rlCfg do
          let lg ← match ← kubectl ["logs", "-n", ns, n, "-c", "flared", "--since-time", t0] with
            | .ok o => pure o | .error _ => pure ""
          match lg.splitOn "COMMITTED as replica" with
          | _ :: rest@(_ :: _) =>
            committer := some n
            let tail := "COMMITTED as replica".intercalate rest
            rebuiltAfter := containsSubstr tail "staged rebuild may start"
          | _ => pure ()
        let items := ((← stat nIp "curr_items").bind String.toNat?)
        let opLog ← match ← kubectl ["logs", "-n", ns, "-l", s!"app={rlCfg.operatorName}", "--since-time", t0, "--tail=-1"] with
          | .ok o => pure o | .error _ => pure ""
        let cont := (opLog.splitOn "\n").filter fun l => containsSubstr l "HISTORY CONTINUATION"
        IO.eprintln s!"# final master {newM}; committer {committer}, staged rebuild after the commit={rebuiltAfter}; post writes {wrote}/200; items on the master {items}\n# continuation: {cont.map (·.trim.take 200)}"
        let some c := committer | return .fail "no replica committed a continued history during the rolling"
        if rebuiltAfter then return .fail s!"{c} started a staged rebuild after it committed the continued history"
        if wrote < 200 then return .fail s!"post-rolling writes {wrote}/200"
        if items.getD 0 < 500 then return .fail s!"the final master has {items} items, want >= 500"
        return .pass }
  ]
}

-- ─── recovery: the successor stops during committingReplicas (A3b) ─────

private def rcCfg (tag : String) : ClusterConfig :=
  { hcCfg with
    name := s!"hist-cont-{tag}"
    «namespace» := s!"flare-hist-cont-{tag}"
    debugPod := s!"debug-hist-cont-{tag}"
    replicas := 4
    operatorEnv := hcCfg.operatorEnv ++ [("FLARE_TEST_BROADCAST_SKIP_FILE", "/tmp/bskip")] }

/-- `cmd` in EVERY operator pod (one with a single replica): a test seam file
    must be in the pod that leads, whichever it is. The first failure is returned. -/
private def rcOpExec (cfg : ClusterConfig) (cmd : String) : IO (Except String String) := do
  match ← kubectl ["get", "pods", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "-o", "jsonpath={.items[*].metadata.name}"] with
  | .ok o =>
    let pods := (o.trim.splitOn " ").filter (!·.isEmpty)
    if pods.isEmpty then return .error "no operator pod"
    let mut last : Except String String := .ok ""
    for p in pods do
      match ← kubectl ["exec", "-n", cfg.«namespace», p, "--", "sh", "-c", cmd] with
      | .error e => return .error s!"{p}: {e}"
      | .ok r => last := .ok r
    return last
  | .error e => return .error e

private def rcOpLog (cfg : ClusterConfig) (since : String) : IO String := do
  match ← kubectl ["logs", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "--since-time", since, "--tail=-1"] with
  | .ok o => return o
  | .error _ => return ""

/-- The successor of the p0 handover once it is committingReplicas: the
    prepare line `HISTORY CONTINUATION p0 <hid>: prepared <succ> (E'=…`
    (the move to committingReplicas is recorded by afterPrepare, with no
    phase line: 42144453260). -/
private def rcSuccessor (log : String) : Option String :=
  (log.splitOn "\n").findSome? fun l =>
    if containsSubstr l "HISTORY CONTINUATION p0 " && containsSubstr l ": prepared " && containsSubstr l "(E'=" then
      match (l.splitOn ": prepared ").drop 1 |>.head? with
      | some rest => some (podOf ((rest.splitOn " ").head?.getD "").trim)
      | none => none
    else none

/-- Every pod's own_role, by pod name (unreadable pods left out). A master
    that is not active (the handover's master/down placeholder: it applies
    no write, 42147154242) reads `master-<state>`, so "master" = an ACTIVE
    master that takes writes. -/
private def rcRoles (cfg : ClusterConfig) (pods : List String) : IO (List (String × String)) := do
  let mut out := []
  for pd in pods do
    if let some ip ← getPodIp pd cfg.«namespace» then
      let st := statOf (← hcCmdIn cfg ip "stats")
      if let some r := st "own_role" then
        let state := (st "own_state").getD "unknown"
        out := out ++ [(pd, if r == "master" && state != "active" then s!"master-{state}" else r)]
  return out

/-- A pod's UID and IP from ONE read; none = the read failed or either is empty. -/
private def rcPodIdent (cfg : ClusterConfig) (pod : String) : IO (Option (String × String)) := do
  match ← kubectlGetJsonpath "pod" pod cfg.«namespace» "{.metadata.uid} {.status.podIP}" with
  | .ok o =>
    match (o.trim.splitOn " ").filter (!·.isEmpty) with
    | [u, ip] => return some (u, ip)
    | _ => return none
  | .error _ => return none

/-- The role of the pod NAMED `pod` bound to the pod's identity: its UID and IP are read,
    that IP's flared is asked for its role, and the UID and IP are read again; they must be
    unchanged. none = not measured (a read failed or was empty, or the pod changed in
    between): never a guess about another pod of the same name. A master that is not
    active reads `master-<state>` (as `rcRoles`). -/
private def rcBoundRole (cfg : ClusterConfig) (pod : String) : IO (Option (String × String × String)) := do
  let some (u1, ip1) ← rcPodIdent cfg pod | return none
  let st := statOf (← hcCmdIn cfg ip1 "stats")
  let some r := st "own_role" | return none
  let state := (st "own_state").getD "unknown"
  let some (u2, ip2) ← rcPodIdent cfg pod | return none
  if u1 != u2 || ip1 != ip2 then return none
  return some (u1, ip1, if r == "master" && state != "active" then s!"master-{state}" else r)

/-- What was seen of the pod that carries the STOPPED successor's name: samples bound to a
    UID other than the stopped pod's (`measured`), those that could not be bound
    (`unmeasured`), and the NEW pod's roles that were master of any kind (`faults`). -/
private structure SuccWatch where
  measured : Nat := 0
  unmeasured : Nat := 0
  faults : List (String × String) := []   -- (uid, role)
  lastRole : String := ""

private def rcWatchSucc (cfg : ClusterConfig) (sPod sUid : String) (w : SuccWatch) : IO SuccWatch := do
  match ← rcBoundRole cfg sPod with
  | none => return { w with unmeasured := w.unmeasured + 1 }
  | some (u, _, role) =>
    if u == sUid then return w   -- the stopped pod itself (still terminating)
    let w := { w with measured := w.measured + 1, lastRole := role }
    if role.startsWith "master" then return { w with faults := w.faults ++ [(u, role)] } else return w

/-- The flared log of the pod from its start (this container and, if it restarted, the
    previous one). -/
private def rcFlaredLogAll (cfg : ClusterConfig) (pod : String) : IO String := do
  let mut acc := ""
  for extra in [["--previous"], ([] : List String)] do
    match ← kubectl (["logs", "-n", cfg.«namespace», pod, "-c", "flared", "--tail=-1"] ++ extra) with
    | .ok o => acc := acc ++ o ++ "\n"
    | .error _ => pure ()
  return acc

/-- Lines of a flared log that say this pod was master / given the master role. -/
private def rcMasterLines (log : String) : List String :=
  (log.splitOn "\n").filter fun l =>
    containsSubstr l "own role=master" || containsSubstr l "-> [role=master" || containsSubstr l "assigned master"

/-- The verdict on the pod that took the stopped successor's name: it must have been READ
    (a role bound to its UID, at least once, and afterwards as a non-master), its role never
    master in any bound sample, and its own flared log from its start must hold no line that
    made it master or assigned it master (every map it accepted, with the role it names it).
    The failure text names "not measured" when the observation could not be made. -/
private def rcNewPodVerdict (cfg : ClusterConfig) (sPod sUid : String) (w : SuccWatch) : IO (Option String) := do
  let wRef ← IO.mkRef w
  -- the new pod must be read bound to its UID, as a non-master, before the verdict
  let _ ← waitForCondition s!"the new pod {sPod} (UID != {sUid}) answers its role bound to its UID" 240 do
    let w1 ← rcWatchSucc cfg sPod sUid (← wRef.get)
    wRef.set w1
    return w1.measured > 0 && w1.lastRole != "" && !w1.lastRole.startsWith "master"
  let w ← wRef.get
  if !w.faults.isEmpty then
    return some s!"the new pod {sPod} (UID != {sUid}) answered master before V3: {w.faults}"
  if w.measured == 0 then
    return some s!"NOT MEASURED: the role of the new pod {sPod} could not be bound to a UID other than {sUid} ({w.unmeasured} unbound reads); no claim about it is made"
  let log ← rcFlaredLogAll cfg sPod
  let accepted := (log.splitOn "\n").filter (containsSubstr · "node map accepted")
  IO.eprintln s!"# new pod {sPod}: {w.measured} bound samples, {w.unmeasured} unbound, last role {w.lastRole}; {accepted.length} maps accepted; first {(accepted.head?.getD "").trim.take 160}"
  if accepted.isEmpty then
    return some s!"NOT MEASURED: the flared log of the new pod {sPod} holds no accepted map; its roles from its start are unknown"
  let ml := rcMasterLines log
  if !ml.isEmpty then
    return some s!"the new pod {sPod} was made master in its own log: {ml.take 3}"
  return none

/-- Delete `pod` (uid `uid`) and retry until the API accepts it: with two operator replicas the node
    guard webhook may reach the standby, which holds every release ("this operator does not hold the
    lease") — the client retries, as a controller would. Never deletes a pod whose UID changed.
    (14a99879 50735157677: the refused delete was discarded; the successor stayed and nothing was tested) -/
private def rcDeleteAccepted (ns pod uid : String) (grace : String) (secs : Nat := 60) : IO (Except String Unit) := do
  let deadline := (← IO.monoMsNow) + secs * 1000
  let mut last := ""
  while (← IO.monoMsNow) < deadline do
    match ← kubectlGetJsonpath "pod" pod ns "{.metadata.uid}" with
    | .error e =>
      -- gone (NotFound) = deleted; any other read failure is read again, never taken for a delete
      if containsSubstr e "NotFound" || containsSubstr e "not found" then return .ok ()
      IO.eprintln s!"# the UID of {pod} could not be read; reading again in 2 s: {e.take 200}"
      IO.sleep 2000
      continue
    | .ok o =>
      let cur := o.trim
      if cur.isEmpty then
        IO.sleep 2000
        continue
      if cur != uid then return .ok ()
    let graceArg := if grace.isEmpty then [] else [s!"--grace-period={grace}"]
    match ← kubectl (["delete", "pod", pod, "-n", ns] ++ graceArg ++ ["--wait=false"]) with
    | .ok _ => return .ok ()
    | .error e =>
      last := e
      IO.eprintln s!"# the delete of {pod} was not accepted; retrying in 2 s: {e.take 300}"
      IO.sleep 2000
  return .error s!"the delete of {pod} was not accepted within {secs} s: {last.take 600}"

/-- Setup shared by the two recovery suites: 1 master + 3 slaves, 300 keys
    followed by every slave, V2 withheld from the last slave (map order), the
    master's graceful delete asked once (its handover starts), and the wait
    until the handover is committingReplicas. Returns (master pod, successor
    pod, slaves, t0). -/
private def rcStart (cfg : ClusterConfig) : IO (Except String (String × String × List String × String)) := do
  let ns := cfg.«namespace»
  -- 4 pods take longer than the 50 s setup (42145565770: 2 of 3 slaves Active)
  let view := fun (_ : Unit) => do
    return parseNodeSync (← operatorTcpCmd cfg.debugPod ns cfg.operatorName cfg.operatorPort "node sync")
  -- the view that passed is the one used: with two operator replicas the Service may send the next
  -- `node sync` to the standby, which has no map to answer (58066256 50733747424: settled, then the second
  -- read found no master)
  let esRef ← IO.mkRef ([] : List NodeSyncEntry)
  let settled ← waitForCondition "1 Active P0 master and 3 Active slaves" 240 do
    let es ← view ()
    let ok := (findMasterFqdn es 0).isSome && (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).length == 3
    if ok then esRef.set es
    return ok
  if !settled then return .error "precondition: the cluster did not reach 1 master + 3 Active slaves within 240 s"
  let es ← esRef.get
  let some mFqdn := findMasterFqdn es 0 | return .error "no Active P0 master"
  let slaves := (es.filter fun e => e.role == 1 && e.state == 0 && e.partition == 0).map (podOf ·.fqdn)
  if slaves.length != 3 then return .error s!"precondition: want 3 Active slaves, have {slaves}"
  let mPod := podOf mFqdn
  let some mIp ← getPodIp mPod ns | return .error "no master IP"
  if (← hcWriteIn cfg mIp "pre" 300) < 300 then return .error "precondition writes not all STORED"
  let caught ← waitForCondition "every slave's follow cursor reaches the master's last sequence" 180 do
    let some l := (← hcStatIn cfg mIp "rocksdb_latest_sequence_number").bind String.toNat? | return false
    let mut ok := true
    for r in slaves do
      let some ip ← getPodIp r ns | return false
      ok := ok && ((← hcStatIn cfg ip "rocksdb_repl_last_lsn").bind String.toNat?) == some l
    return ok
  if !caught then return .error "precondition: the slaves did not catch up by WAL follow"
  let some withheld := slaves.getLast? | return .error "no slave"
  match ← rcOpExec cfg s!"echo {withheld} > /tmp/bskip" with
  | .error e => return .error s!"could not arm the broadcast skip: {e}"
  | .ok _ => pure ()
  let t0 := (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim
  -- the delete goes through the node guard, which holds it while the operator is not ready or when the
  -- standby of two operator replicas answers (2d2e242f 50740442763: the master was never deleted and no
  -- handover started); retried until accepted
  -- For a MASTER the guard's answer starts the handover: "this pod is the master ... handing the partition
  -- over ... retry" (or "the ordered handover from this pod is still completing") means the handover is
  -- under way — that is what this setup asks for (the handover is then held at committingReplicas, so
  -- the delete is never accepted). Only an answer that did not reach a ready leader is asked again
  -- (webhook unreachable, operator not ready, standby) (e14d1d71 50743401125: retrying until accepted
  -- waited for a handover the test holds on purpose)
  let mUid := ((← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}").toOption.getD "").trim
  if mUid.isEmpty then return .error "precondition: the master's UID could not be read"
  let deadline := (← IO.monoMsNow) + 60000
  let mut asked := false
  let mut lastErr := ""
  while !asked && (← IO.monoMsNow) < deadline do
    -- the same pod every time: a replacement in between is not this setup (precondition not met)
    match ← kubectlGetJsonpath "pod" mPod ns "{.metadata.uid}" with
    | .ok o => if o.trim != mUid then return .error s!"precondition: the master {mPod} was replaced before its delete was asked (uid {mUid} -> {o.trim})"
    | .error e => return .error s!"precondition: the master's UID could not be read again before its delete: {e.take 200}"
    match ← kubectl ["delete", "pod", mPod, "-n", ns, "--wait=false"] with
    | .ok _ => asked := true
    | .error e =>
      lastErr := e
      if containsSubstr e "handing the partition over" || containsSubstr e "ordered handover from this pod is still completing" then
        asked := true
      else if containsSubstr e "failed calling webhook" || containsSubstr e "has not finished reading the cluster"
          || containsSubstr e "does not hold the lease" then
        IO.eprintln s!"# the master's delete did not reach a ready leader; asking again in 2 s: {e.take 300}"
        IO.sleep 2000
      else
        return .error s!"precondition: the master's delete was refused: {e.take 600}"
  if !asked then return .error s!"precondition: the master's delete never reached a ready leader within 60 s: {lastErr.take 600}"
  let mut succ : Option String := none
  for _ in [0:120] do
    if let some s ← (rcSuccessor <$> rcOpLog cfg t0) then
      if containsSubstr (← rcOpLog cfg t0) "V2 sent to the prepared replicas" then
        succ := some s
        break
    IO.sleep 250
  let some sPod := succ | return .error "the handover did not reach committingReplicas with V2 sent within 30 s (no prepare line and V2 send in the operator log)"
  return .ok (mPod, sPod, slaves, t0)

/-- A3b (addendum 2 §3 / 5): V2 reaches one prepared replica (the other is
    withheld); the successor is then deleted gracefully (override) and its
    kubelet confirms the stop. The committed replica replaces it (V3), at
    most one pod answers master at any time, the old successor never again,
    and every key is on the new master. -/
def recoveryReplaceSuite : TestSuite :=
  let cfg := rcCfg "rc-replace"
  { name := "history-continuation-recovery-replace"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "history continuation recovery (A3b): the successor's kubelet-confirmed stop during committingReplicas -> the committed replica becomes the master (V3), never two masters, the old successor fenced, every key kept"
        run := do
          let ns := cfg.«namespace»
          let (mPod, sPod, slaves, t0) ← match ← rcStart cfg with
            | .ok x => pure x
            | .error e => return .fail e
          let all := mPod :: slaves
          -- the successor stops: override + graceful delete; its kubelet confirms
          let sUid ← match ← kubectlGetJsonpath "pod" sPod ns "{.metadata.uid}" with
            | .ok o => pure o.trim | .error e => return .fail s!"no successor uid: {e}"
          discard <| kubectl ["annotate", "pod", sPod, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={sUid}"]
          discard <| kubectl ["delete", "pod", sPod, "-n", ns, "--grace-period=1", "--wait=false"]
          -- sample every pod's own_role until the replacement is the master; the pod under the
          -- successor's name is read bound to its UID (a role asked of an IP whose UID and IP
          -- are read before and after), and its own flared log is read from its start below
          let mut twoMasters : List (List (String × String)) := []
          let mut watch : SuccWatch := {}
          let mut replaced := false
          for _ in [0:90] do
            let rs ← rcRoles cfg all
            let ms := rs.filter (·.2 == "master")
            if ms.length > 1 then twoMasters := twoMasters ++ [rs]
            let log ← rcOpLog cfg t0
            if containsSubstr log "replaces it" then replaced := true
            watch ← rcWatchSucc cfg sPod sUid watch
            if replaced && ms.length == 1 && ms.any (·.1 != sPod) then break
            IO.sleep 1000
          discard <| rcOpExec cfg "rm -f /tmp/bskip"
          let log ← rcOpLog cfg t0
          let some newM := ((← rcRoles cfg all).find? (·.2 == "master")).map (·.1)
            | return .fail s!"no master after the recovery (replaced={replaced})"
          let flLog ← match ← kubectl ["logs", "-n", ns, newM, "-c", "flared", "--since-time", t0] with
            | .ok o => pure o | .error _ => pure ""
          let some nIp ← getPodIp newM ns | return .fail "no IP for the new master"
          let items := ((← hcStatIn cfg nIp "curr_items").bind String.toNat?)
          let wrote ← hcWriteIn cfg nIp "post" 200
          let lines := (log.splitOn "\n").filter fun l => containsSubstr l "HANDOVER p0" || containsSubstr l "NODE GUARD: the kubelet"
          IO.eprintln s!"# master {mPod}, successor {sPod}, new master {newM}; replaced={replaced}; two-master samples {twoMasters.length}; new pod of the successor's name: {watch.measured} bound samples, faults {watch.faults}; items {items}; post {wrote}/200\n# {lines.map (·.trim.take 200)}"
          if !replaced then return .fail "the committed replica did not replace the stopped successor"
          if !containsSubstr log "NODE GUARD: the kubelet" then return .fail "the kubelet's stop was not recorded by the node guard"
          if !twoMasters.isEmpty then return .fail s!"two pods answered master: {twoMasters}"
          if let some why ← rcNewPodVerdict cfg sPod sUid watch then return .fail why
          if newM == sPod || newM == mPod then return .fail s!"the new master is {newM}, not a committed replica"
          if !containsSubstr flLog "COMMITTED as replica" then return .fail s!"the new master {newM} had not committed the continued history"
          if items.getD 0 < 300 then return .fail s!"the new master has {items} items, want >= 300"
          if wrote < 200 then return .fail s!"post-recovery writes {wrote}/200"
          return .pass }
    ] }

/-- UTC now, for a `--since-time`. -/
private def rcNowUtc : IO String := do
  return (← IO.Process.output { cmd := "date", args := #["-u", "+%Y-%m-%dT%H:%M:%SZ"] }).stdout.trim

/-- The operator logs of every pod since `since`; a failed read is an error (`rcOpLog` makes it ""). -/
private def rcOpLogE (cfg : ClusterConfig) (since : String) : IO (Except String String) :=
  kubectl ["logs", "-n", cfg.«namespace», "-l", s!"app={cfg.operatorName}", "--since-time", since, "--tail=-1"]

/-- The log of ONE operator pod since `since`; a failed read is an error. -/
private def rcPodLogE (ns pod since : String) : IO (Except String String) :=
  kubectl ["logs", "-n", ns, pod, "--since-time", since, "--tail=-1"]

/-- The ledger's entries (`status.handovers.entries`), spaces removed; unreadable or empty = error. -/
private def rcLedger (cfg : ClusterConfig) : IO (Except String String) := do
  match ← kubectlGetJsonpath "flarecluster" cfg.name cfg.«namespace» "{.status.handovers.entries}" with
  | .ok o =>
    let s := o.trim.replace " " ""
    if s.isEmpty then return .error "the ledger has no entries" else return .ok s
  | .error e => return .error e

/-- The ledger shows the replacement's V3 as NOT committed: an entry that fences a stopped successor
    out, is neither done nor aborted, and has no `v2` (the send records it, `recordSent`). -/
private def rcLedgerV3Open (l : String) : Bool :=
  containsSubstr l "\"fencedOut\"" && !containsSubstr l "\"v2\":"
    && !containsSubstr l "\"phase\":\"done\"" && !containsSubstr l "\"phase\":\"aborted\""

/-- The flared log of `pod` from its start, bound to the pod's UID (read before and after, unchanged):
    none = not measured. -/
private def rcFlaredLogBound (cfg : ClusterConfig) (pod : String) : IO (Option (String × String)) := do
  let some (u1, _) ← rcPodIdent cfg pod | return none
  let log ← rcFlaredLogAll cfg pod
  let some (u2, _) ← rcPodIdent cfg pod | return none
  if u1 != u2 || log.trim.isEmpty then return none
  return some (u1, log)

/-- A3b, V3 refused (review of f0f0993e): the successor is stopped as in `recoveryReplaceSuite`, but
    the promotion gates are made to REFUSE the replacement's V3 (FLARE_TEST_REPLACEMENT_REFUSE_FILE, test
    only) and the refusal stands. The withheld replica is released (the operator sends again: the
    retained / unconfirmed send) and the LEADING operator pod is deleted (a leader change: the new leader
    reads the ledger again). Throughout, the pod carrying the stopped successor's name under a NEW UID
    must never be master (read bound to its UID, and in its own flared log from its start) and no pod
    answers active master. Only after the refusal is lifted does V3 come: the committed replica becomes
    master, no acknowledged write is lost. -/
def recoveryReplaceRefusedSuite : TestSuite :=
  let base := rcCfg "rc-refused"
  let cfg : ClusterConfig := { base with
    operatorReplicas := 2
    operatorEnv := base.operatorEnv ++ [("FLARE_TEST_REPLACEMENT_REFUSE_FILE", "/tmp/replrefuse")] }
  { name := "history-continuation-recovery-replace-refused"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "history continuation recovery (A3b, V3 refused): the replacement's V3 refused while the retained send repeats and the leader operator restarts -> the new pod of the stopped successor's name is never master, no pod is active master; V3 only after the refusal is lifted, no acknowledged write lost"
        run := do
          let ns := cfg.«namespace»
          let leaseName := s!"{cfg.name}-operator-lease"
          let holder := fun (_ : Unit) => do
            return ((← kubectlGetJsonpath "lease" leaseName ns "{.spec.holderIdentity}").toOption.getD "").trim
          let armRefuse := fun (_ : Unit) => rcOpExec cfg "touch /tmp/replrefuse"
          let ops ← getPodNames s!"app={cfg.operatorName}" ns
          if ops.length != 2 then return .fail s!"precondition: want 2 operator pods, have {ops}"
          match ← armRefuse () with
          | .error e => return .fail s!"could not arm the replacement refusal: {e}"
          | .ok _ => pure ()
          let (mPod, sPod, slaves, t0) ← match ← rcStart cfg with
            | .ok x => pure x
            | .error e => return .fail e
          let all := mPod :: slaves
          let sUid ← match ← kubectlGetJsonpath "pod" sPod ns "{.metadata.uid}" with
            | .ok o => pure o.trim | .error e => return .fail s!"no successor uid: {e}"
          if sUid.isEmpty then return .fail "the successor's uid is empty"
          discard <| kubectl ["annotate", "pod", sPod, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={sUid}"]
          match ← rcDeleteAccepted ns sPod sUid "1" with
          | .error e => return .fail s!"NOT MEASURED: {e}"
          | .ok _ => pure ()
          let mut watch : SuccWatch := {}
          let mut activeMasters : List (List (String × String)) := []
          -- (1) the kubelet confirms the stop; the replacement's V3 is refused, the entry HALTS
          let mut refused := false
          for _ in [0:120] do
            let log ← rcOpLog cfg t0
            if containsSubstr log "TEST SEAM: the promotion gates refuse the replacement" && containsSubstr log "HALTED" then
              refused := true
              break
            watch ← rcWatchSucc cfg sPod sUid watch
            IO.sleep 1000
          if !refused then return .fail "the replacement's V3 was not refused (no seam line and HALTED reason in the operator log): the stop was not confirmed or the replacement was not made"
          let log1 ← rcOpLog cfg t0
          if !containsSubstr log1 "NODE GUARD: the kubelet" then return .fail "the kubelet's stop was not recorded by the node guard"
          let refusedAt ← IO.monoMsNow
          let tRefused ← rcNowUtc
          -- every role sample counts: an empty read (no pod answered) is not a sample (NOT MEASURED below)
          let readsRef ← IO.mkRef (0 : Nat)
          let sample := fun (rs : List (String × String)) => do
            if !rs.isEmpty then readsRef.modify (· + 1)
          let mAtRefused := watch.measured
          -- the ledger still shows V3 uncommitted: the replacement's entry fences the successor out, not
          -- done, no v2 (a "replaces it" log line is also written when an intent is dropped: not evidence)
          let led0 ← match ← rcLedger cfg with
            | .ok l => pure l
            | .error e => return .fail s!"NOT MEASURED: the ledger (status.handovers) could not be read while V3 was refused: {e.take 300}"
          IO.eprintln s!"# ledger at the refusal: {led0.take 700}"
          if !rcLedgerV3Open led0 then return .fail s!"the ledger does not show V3 as uncommitted at the refusal: {led0.take 700}"
          -- (2) the retained send: the withheld replica is released, the operator sends again (the
          -- attempt and the HELD line are required, read BEFORE the leader is deleted: its log goes with it);
          -- the new pod of the successor's name is read throughout
          -- the operator log BEFORE the release: only lines after it count as the resend (a "retained for
          -- retry" line keeps the send for later, it is not a resend; review of 6c227d05)
          match ← rcOpExec cfg "rm -f /tmp/bskip && test ! -e /tmp/bskip && echo released" with
          | .error e => return .fail s!"NOT MEASURED: the broadcast skip was not lifted: {e.take 300}"
          | .ok o => if !containsSubstr o "released" then return .fail s!"NOT MEASURED: the broadcast skip was not confirmed lifted: {o.take 200}"
          -- the holder that sends (the leader, before it is deleted) and the position of its log right
          -- after the release was confirmed: only lines after it, in order, count (review of fa639ae0)
          let hRel ← holder ()
          if hRel.isEmpty then return .fail "NOT MEASURED: no Lease holder at the release"
          let basePos ← match ← rcPodLogE ns hRel tRefused with
            | .ok l => pure ((l.splitOn "\n").filter (!·.trim.isEmpty)).length
            | .error e => return .fail s!"NOT MEASURED: the holder {hRel}'s log at the release could not be read: {e.take 300}"
          let mut resendSeen := false
          let mut heldSeen := false
          let mut resendLog := ""
          for i in [0:60] do
            let rs ← rcRoles cfg all
            sample rs
            if rs.any (·.2 == "master") then activeMasters := activeMasters ++ [rs]
            watch ← rcWatchSucc cfg sPod sUid watch
            if let .ok l ← rcPodLogE ns hRel tRefused then
              -- the holder's lines after the release position, in log order
              let fresh := ((l.splitOn "\n").filter (!·.trim.isEmpty)).drop basePos
              resendLog := "\n".intercalate fresh
              -- a real resend ("retrying an unconfirmed topology send ... publishing vN"), then the HELD of
              -- the same version ("topology send of vN ... HELD: a history continuation is committing")
              let found := Id.run do
                let mut res := false
                for (x, idx) in fresh.zipIdx do
                  if !res && containsSubstr x "retrying an unconfirmed topology send" then
                    match (x.splitOn "publishing v")[1]? with
                    | some rest =>
                      let ver := rest.takeWhile Char.isDigit
                      if !ver.isEmpty then
                        let later := fresh.drop (idx + 1)
                        if later.any fun y => containsSubstr y s!"topology send of v{ver} " && containsSubstr y "HELD: a history continuation is committing" then
                          res := true
                    | none => pure ()
                return res
              -- the other form (Main.lean, the broadcast step): an outstanding unconfirmed send (pending=vM)
              -- retried by the broadcast trigger and held there before it is published — the hold this fix
              -- adds stops the retry before its "retrying" line (1ce51e8d 50746692072)
              let heldRetry := fresh.any fun x =>
                containsSubstr x "topology broadcast of v" && containsSubstr x " HELD (" && containsSubstr x "pending=v"
                  && containsSubstr x "a history continuation is committing"
              resendSeen := heldRetry || fresh.any fun x => containsSubstr x "retrying an unconfirmed topology send"
              heldSeen := found || heldRetry
            if i >= 24 && resendSeen && heldSeen then break
            IO.sleep 1000
          IO.eprintln s!"# after the release: resend attempt seen={resendSeen}, HELD of the same version after it={heldSeen}"
          for x in ((resendLog.splitOn "\n").filter fun x => containsSubstr x "retrying an unconfirmed topology send" || containsSubstr x "HELD: a history continuation is committing" || (containsSubstr x "topology broadcast of v" && containsSubstr x " HELD (")) do
            IO.eprintln s!"# resend evidence: {x.trim.take 300}"
          if !resendSeen then return .fail s!"NOT MEASURED: after the release of the withheld replica no resend ('retrying an unconfirmed topology send') is in the operator log"
          if !heldSeen then return .fail "NOT MEASURED: after the release no HELD of the resent version ('topology send of vN ... HELD: a history continuation is committing' after 'publishing vN') is in the operator log"
          -- the new pod of the stopped name must be READ (UID bound, not the stopped UID) while V3 is refused
          let w2Ref ← IO.mkRef watch
          let seenNew ← waitForCondition s!"the new pod {sPod} is read bound to a UID other than {sUid} while V3 is refused" 120 (pollMs := 1000) do
            let w1 ← rcWatchSucc cfg sPod sUid (← w2Ref.get)
            w2Ref.set w1
            return w1.measured > mAtRefused
          watch ← w2Ref.get
          if !seenNew then return .fail s!"NOT MEASURED: while V3 was refused the new pod {sPod} was not read bound to a UID other than {sUid} ({watch.unmeasured} unbound reads)"
          if !watch.faults.isEmpty then return .fail s!"the new pod {sPod} answered master while V3 was refused: {watch.faults}"
          -- (3) the leader operator pod is deleted; the other takes the Lease and reads the ledger
          let h0 ← holder ()
          if h0.isEmpty || !ops.contains h0 then return .fail s!"NOT MEASURED: the Lease holder [{h0}] is not one of the operator pods {ops}"
          let tDel ← rcNowUtc
          discard <| kubectl ["delete", "pod", h0, "-n", ns, "--grace-period=1", "--wait=false"]
          let wRef ← IO.mkRef watch
          let aRef ← IO.mkRef activeMasters
          let moved ← waitForCondition "another operator pod holds the Lease" 180 (pollMs := 1000) do
            wRef.set (← rcWatchSucc cfg sPod sUid (← wRef.get))
            let rs ← rcRoles cfg all
            sample rs
            if rs.any (·.2 == "master") then aRef.modify (· ++ [rs])
            let h ← holder ()
            return !h.isEmpty && h != h0
          watch ← wRef.get
          activeMasters ← aRef.get
          if !moved then return .fail s!"the Lease did not move off {h0} within 180 s: the leader change was not made"
          -- the refusal also stands in the pod that replaced the deleted one
          let _ ← waitForCondition "2 operator pods again" 180 do
            return (← getPodNames s!"app={cfg.operatorName}" ns).length == 2
          match ← armRefuse () with
          | .error e => return .fail s!"could not arm the replacement refusal again: {e}"
          | .ok _ => pure ()
          for _ in [0:45] do
            let rs ← rcRoles cfg all
            sample rs
            if rs.any (·.2 == "master") then activeMasters := activeMasters ++ [rs]
            watch ← rcWatchSucc cfg sPod sUid watch
            IO.sleep 1000
          -- the NEW holder re-refused: its own log (from the deletion of the leader) holds the seam line
          let hEnd ← holder ()
          if hEnd.isEmpty || hEnd == h0 then return .fail s!"NOT MEASURED: the Lease holder after the leader change [{hEnd}] is empty or the deleted leader {h0}"
          let newHolderLog ← match ← rcPodLogE ns hEnd tDel with
            | .ok l => pure l
            | .error e => return .fail s!"NOT MEASURED: the log of the new holder {hEnd} could not be read: {e.take 300}"
          if newHolderLog.trim.isEmpty then return .fail s!"NOT MEASURED: the log of the new holder {hEnd} since the leader change is empty"
          let reRefused := containsSubstr newHolderLog "TEST SEAM: the promotion gates refuse the replacement"
          let heldLog ← match ← rcOpLogE cfg tRefused with
            | .ok l => pure l
            | .error e => return .fail s!"NOT MEASURED: the operator log could not be read while V3 was refused: {e.take 300}"
          -- a V3 commit is a "promoting map committed as v<N>" line (and the ledger), not "replaces it"
          let commits := (heldLog.splitOn "\n").filter fun l => containsSubstr l "promoting map committed as v"
          IO.eprintln s!"# held {(← IO.monoMsNow) - refusedAt} ms: leader {h0} deleted, new holder {hEnd} re-refused={reRefused}; new pod bound samples {watch.measured} (at the refusal {mAtRefused}), unbound {watch.unmeasured}, faults {watch.faults}; role reads {← readsRef.get}; active-master samples {activeMasters.length}; commit lines {commits.length}"
          if !commits.isEmpty then return .fail s!"the replacement committed while its V3 was refused: {commits.take 2}"
          if !reRefused then return .fail s!"NOT MEASURED: the new holder {hEnd} logged no refusal of the replacement (TEST SEAM line) after the leader change: V3 was not shown refused by the new leader"
          if (← readsRef.get) == 0 then return .fail "NOT MEASURED: no pod answered its role while V3 was refused"
          if !watch.faults.isEmpty then return .fail s!"the new pod {sPod} answered master while V3 was refused: {watch.faults}"
          if !activeMasters.isEmpty then return .fail s!"a pod answered active master while V3 was refused: {activeMasters.take 2}"
          if watch.measured <= mAtRefused || watch.lastRole == "" || watch.lastRole.startsWith "master" then
            return .fail s!"NOT MEASURED: no bound non-master observation of the new pod {sPod} while V3 was refused (samples {watch.measured}/{mAtRefused}, last role [{watch.lastRole}])"
          -- the ledger: V3 still uncommitted just before the lift
          let led1 ← match ← rcLedger cfg with
            | .ok l => pure l
            | .error e => return .fail s!"NOT MEASURED: the ledger could not be read just before the lift: {e.take 300}"
          IO.eprintln s!"# ledger before the lift: {led1.take 700}"
          if !rcLedgerV3Open led1 then return .fail s!"the ledger shows V3 committed (or no fenced entry) before the refusal was lifted: {led1.take 700}"
          -- the new pod's flared log, bound to the same UID, before the lift
          let (uidA, flA) ← match ← rcFlaredLogBound cfg sPod with
            | some x => pure x
            | none => return .fail s!"NOT MEASURED: the flared log of {sPod} could not be read bound to its UID while V3 was refused"
          if uidA == sUid then return .fail s!"NOT MEASURED: the pod {sPod} read while V3 was refused is still the stopped UID {sUid}"
          let mlA := rcMasterLines flA
          if !mlA.isEmpty then return .fail s!"the new pod {sPod} (UID {uidA}) was made master in its own log while V3 was refused: {mlA.take 3}"
          -- (4) the refusal is lifted: only now V3
          let tLift ← rcNowUtc
          match ← rcOpExec cfg "rm -f /tmp/replrefuse && test ! -e /tmp/replrefuse && echo lifted" with
          | .error e => return .fail s!"NOT MEASURED: the refusal was not lifted: {e.take 300}"
          | .ok o => if !containsSubstr o "lifted" then return .fail s!"NOT MEASURED: the refusal was not confirmed lifted: {o.take 200}"
          let mut replaced := false
          for _ in [0:120] do
            let rs ← rcRoles cfg all
            let ms := rs.filter (·.2 == "master")
            if ms.length > 1 then return .fail s!"two pods answered master: {rs}"
            watch ← rcWatchSucc cfg sPod sUid watch
            if let .ok l ← rcOpLogE cfg tLift then
              if containsSubstr l "promoting map committed as v" then replaced := true
            if replaced && ms.length == 1 && ms.any (·.1 != sPod) then break
            IO.sleep 1000
          if !replaced then return .fail "after the refusal was lifted no V3 commit (promoting map committed as v<N>) followed: the committed replica did not replace the stopped successor"
          let rsEnd ← rcRoles cfg all
          if rsEnd.isEmpty then return .fail "NOT MEASURED: no pod answered its role after V3"
          let some newM := (rsEnd.find? (·.2 == "master")).map (·.1)
            | return .fail "no master after V3"
          if newM == sPod || newM == mPod then return .fail s!"the new master is {newM}, not a committed replica"
          let flLog ← rcFlaredLogAll cfg newM
          if !containsSubstr flLog "COMMITTED as replica" then return .fail s!"the new master {newM} had not committed the continued history"
          let some nIp ← getPodIp newM ns | return .fail "no IP for the new master"
          let items := ((← hcStatIn cfg nIp "curr_items").bind String.toNat?)
          let wrote ← hcWriteIn cfg nIp "post" 200
          IO.eprintln s!"# V3 after the refusal: new master {newM}; items {items}; post {wrote}/200"
          -- the same UID again after the lift: still the pod read while V3 was refused, still never master
          let (uidB, flB) ← match ← rcFlaredLogBound cfg sPod with
            | some x => pure x
            | none => return .fail s!"NOT MEASURED: the flared log of {sPod} could not be read bound to its UID after V3"
          if uidB != uidA then return .fail s!"NOT MEASURED: the pod {sPod} changed UID between the refusal ({uidA}) and after V3 ({uidB}); one log does not cover both"
          let mlB := rcMasterLines flB
          if !mlB.isEmpty then return .fail s!"the new pod {sPod} (UID {uidB}) was made master in its own log: {mlB.take 3}"
          if let some why ← rcNewPodVerdict cfg sPod sUid watch then return .fail why
          if items.getD 0 < 300 then return .fail s!"the new master has {items} items, want >= 300 (acknowledged writes lost)"
          if wrote < 200 then return .fail s!"post-recovery writes {wrote}/200"
          return .pass }
    ] }

/-- A3b (addendum 5 §2-3): the successor is force-deleted (no kubelet
    confirm reaches the guard). The handover HALTS with CRITICAL and the
    Event FlareHandoverSuccessorUnfenced; no other replica is promoted and no
    pod answers master in the window. -/
def recoveryUnfencedSuite : TestSuite :=
  let cfg := rcCfg "rc-unfenced"
  { name := "history-continuation-recovery-unfenced"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "history continuation recovery (A3b): a force-deleted successor (no kubelet confirm) halts the handover — CRITICAL + Event, nothing promoted, no pod answers master"
        run := do
          let ns := cfg.«namespace»
          let (mPod, sPod, slaves, t0) ← match ← rcStart cfg with
            | .ok x => pure x
            | .error e => return .fail e
          let all := mPod :: slaves
          let sUid ← match ← kubectlGetJsonpath "pod" sPod ns "{.metadata.uid}" with
            | .ok o => pure o.trim | .error e => return .fail s!"no successor uid: {e}"
          discard <| kubectl ["annotate", "pod", sPod, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={sUid}"]
          discard <| kubectl ["delete", "pod", sPod, "-n", ns, "--force", "--grace-period=0", "--wait=false"]
          let mut masters : List (List (String × String)) := []
          let mut halted := false
          for _ in [0:60] do
            let rs ← rcRoles cfg all
            if rs.any (·.2 == "master") then masters := masters ++ [rs]
            if containsSubstr (← rcOpLog cfg t0) "HALTED" then halted := true
            IO.sleep 1000
          -- the old master (the master/down placeholder) applies no write
          -- while halted: a write waits for a master and is not STORED
          let oldStored ← match ← getPodIp mPod ns with
            | some ip => hcWriteIn cfg ip "halted" 1
            | none => pure 0
          let log ← rcOpLog cfg t0
          let ev ← match ← kubectl ["get", "events", "-n", ns, "--field-selector", "reason=FlareHandoverSuccessorUnfenced", "-o", "name"] with
            | .ok o => pure (!o.trim.isEmpty) | .error _ => pure false
          let lines := (log.splitOn "\n").filter fun l => containsSubstr l "HANDOVER p0" || containsSubstr l "NODE GUARD"
          IO.eprintln s!"# master {mPod}, successor {sPod}: halted={halted}, event={ev}, active-master samples {masters.length} ({masters.take 2}), write to the old master STORED={oldStored}\n# {lines.map (·.trim.take 200)}"
          discard <| rcOpExec cfg "rm -f /tmp/bskip"
          if !halted then return .fail "the handover did not halt (no HALTED reason in the operator log)"
          if !containsSubstr log "CRITICAL: HANDOVER p0" then return .fail "no CRITICAL line for the halted handover"
          if !ev then return .fail "no FlareHandoverSuccessorUnfenced Event"
          if containsSubstr log "replaces it" then return .fail "a replica replaced the successor without a kubelet-confirmed stop"
          if !masters.isEmpty then return .fail s!"a pod answered as an ACTIVE master while the successor's stop was unconfirmed: {masters.take 3}"
          if oldStored != 0 then return .fail "the old master (the master/down placeholder) STORED a write while the handover was halted"
          return .pass }
    ] }

-- ─── break-glass of a halted handover (A3c, addenda 6–10) ─────

/-- `kubectl apply` of a manifest (stdin through a temp file). -/
private def bgApply (manifest : String) : IO (Except String String) := do
  let path := s!"/tmp/flare-e2e-bg-{← IO.monoNanosNow}.yaml"
  IO.FS.writeFile path manifest
  let r ← kubectl ["apply", "-f", path]
  try IO.FS.removeFile path catch _ => pure ()
  return r

/-- A3c: the handover halts (the successor force-deleted); a user who may
    update the FlareCluster but not break-glass is refused by the webhook;
    an approver's value for another hid is receipted but not used; the
    right value is consumed once (fencedBy, Event), the committed replica
    replaces the successor, the annotations are removed, and the same value
    applied again changes nothing. -/
def recoveryBreakGlassSuite : TestSuite :=
  let cfg := rcCfg "rc-bglass"
  { name := "history-continuation-recovery-breakglass"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "history continuation break-glass (A3c): refused without the break-glass permission, another hid not used, the right value consumed once, the committed replica replaces the silent successor"
        run := do
          let ns := cfg.«namespace»
          let cr := cfg.name
          -- an updater (update only) and an approver (update + break-glass)
          let rbac := s!"apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: \{name: fc-updater, namespace: {ns}}
rules:
- apiGroups: [flare.gree.net]
  resources: [flareclusters]
  verbs: [get, list, update, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: \{name: fc-updater, namespace: {ns}}
subjects:
- \{kind: User, name: updater, apiGroup: rbac.authorization.k8s.io}
- \{kind: User, name: approver, apiGroup: rbac.authorization.k8s.io}
roleRef: \{kind: Role, name: fc-updater, apiGroup: rbac.authorization.k8s.io}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: \{name: fc-approver, namespace: {ns}}
subjects:
- \{kind: User, name: approver, apiGroup: rbac.authorization.k8s.io}
roleRef: \{kind: Role, name: flare-operator-handover-fence, apiGroup: rbac.authorization.k8s.io}
"
          if let .error e ← bgApply rbac then return .fail s!"could not create the test RBAC: {e}"
          let (mPod, sPod, slaves, t0) ← match ← rcStart cfg with
            | .ok x => pure x
            | .error e => return .fail e
          let sUid ← match ← kubectlGetJsonpath "pod" sPod ns "{.metadata.uid}" with
            | .ok o => pure o.trim | .error e => return .fail s!"no successor uid: {e}"
          discard <| kubectl ["annotate", "pod", sPod, "-n", ns, "--overwrite", s!"flare.gree.net/delete-override={sUid}"]
          discard <| kubectl ["delete", "pod", sPod, "-n", ns, "--force", "--grace-period=0", "--wait=false"]
          let halted ← waitForCondition "the handover halts (CRITICAL … HALTED)" 60 do
            return containsSubstr (← rcOpLog cfg t0) "HALTED"
          if !halted then return .fail "the handover did not halt after the successor's force delete"
          let log0 ← rcOpLog cfg t0
          -- the hid and the successor's binding from the operator's log
          let hid := ((log0.splitOn "\n").findSome? fun l =>
            if containsSubstr l "HISTORY CONTINUATION p0 " && containsSubstr l ": prepared " then
              ((l.splitOn "HISTORY CONTINUATION p0 ").drop 1).head?.bind fun x => (x.splitOn ":").head?
            else none).getD ""
          let binding := ((log0.splitOn "\n").findSome? fun l =>
            if containsSubstr l "PROMOTION EVIDENCE (handover demote" && containsSubstr l s!"{sPod}." then
              ((l.splitOn " binding ").drop 1).head?.map (·.trim)
            else none).getD ""
          let parts := binding.splitOn "|"
          if hid.isEmpty || parts.length != 3 then return .fail s!"could not read the hid ({hid}) or the successor binding ({binding})"
          let value := fun (ap h : String) => s!"{ap}/{h}/{"/".intercalate parts}"
          let anno := fun (who v : String) => kubectl ["annotate", "flarecluster", cr, "-n", ns, "--overwrite", "--as", who, s!"flare.gree.net/handover-fenced={v}"]
          -- 1. update permission only: refused by the webhook
          let r1 ← anno "updater" (value "E2E-1" hid)
          let refused := match r1 with | .error e => containsSubstr e "break-glass" | .ok _ => false
          -- 2. the approver, another hid: receipted, not used
          let r2 ← anno "approver" (value "E2E-2" "p0-a9-1")
          -- the halted handover reads the annotation on its next tick; ticks
          -- are not paced for this (42166322388 logged it after a fixed 5 s)
          let notUsed ← waitForCondition "the value for another hid is reported as not used" 30 do
            return containsSubstr (← rcOpLog cfg t0) "is not used: the value names handover p0-a9-1"
          let log2 ← rcOpLog cfg t0
          let replacedEarly := containsSubstr log2 "replaces it"
          let rcptOf := fun (_ : Unit) => do
            match ← kubectlGetJsonpath "flarecluster" cr ns "{.metadata.annotations.flare\\.gree\\.net/handover-fenced-receipt}" with
            | .ok o => pure o.trim | .error _ => pure ""
          -- 2b. an authorized requester rewrites only the receipt: the webhook
          -- puts the stored one back
          let rcpt0 ← rcptOf ()
          let tLog0 ← rcOpLog cfg t0
          let rw ← kubectl ["annotate", "flarecluster", cr, "-n", ns, "--overwrite", "--as", "approver",
            s!"flare.gree.net/handover-fenced-receipt=E2E-2/p0-a9-1/r/approver/u/{String.mk (List.replicate 64 'a')}"]
          let rcpt1 ← rcptOf ()
          IO.sleep 2000
          -- the UPDATE was admitted (not refused) AND the webhook said it
          -- replaced the requester's receipt (review of e4b53c4: a refused
          -- update would also leave the stored receipt)
          let replacedLogged : Bool := (((← rcOpLog cfg t0).splitOn "a receipt written by approver was replaced with the stored one").length) >
            ((tLog0.splitOn "a receipt written by approver was replaced with the stored one").length)
          let restored := rw.isOk && replacedLogged && !rcpt0.isEmpty && rcpt1 == rcpt0
          -- 2c. the webhook removed: a value for THIS hid with a forged
          -- receipt goes in unchecked — the operator must not use it
          let mwc := s!"flare-handover-fence-{ns}"
          let saved := s!"/tmp/flare-e2e-mwc-{ns}.json"
          let sv ← IO.Process.output { cmd := "sh", args := #["-c",
            s!"kubectl get mutatingwebhookconfiguration {mwc} -o json | jq 'del(.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,.metadata.generation,.metadata.managedFields)' > {saved}"] }
          if sv.exitCode != 0 then return .fail s!"could not save the mutating webhook: {sv.stderr.trim}"
          discard <| kubectl ["delete", "mutatingwebhookconfiguration", mwc]
          IO.sleep 3000
          let forgedValue := value "E2E-F" hid
          discard <| kubectl ["annotate", "flarecluster", cr, "-n", ns, "--overwrite",
            s!"flare.gree.net/handover-fenced={forgedValue}",
            s!"flare.gree.net/handover-fenced-receipt=E2E-F/{hid}/r/admin/u/{String.mk (List.replicate 64 '0')}"]
          IO.sleep 8000
          let logF ← rcOpLog cfg t0
          let forgedRefused := containsSubstr logF s!"the handover-fenced value {forgedValue} is not used: the receipt is not the webhook's"
          let forgedUsed := containsSubstr logF "break-glass E2E-F/"
          discard <| kubectl ["annotate", "flarecluster", cr, "-n", ns, "flare.gree.net/handover-fenced-", "flare.gree.net/handover-fenced-receipt-"]
          let rs ← IO.Process.output { cmd := "kubectl", args := #["create", "-f", saved] }
          if rs.exitCode != 0 then return .fail s!"could not restore the mutating webhook: {rs.stderr.trim}"
          IO.sleep 3000
          -- 3. the right value, applied twice at once: consumed once, the
          -- committed replica takes over
          let tA ← IO.asTask (anno "approver" (value "E2E-3" hid))
          let tB ← IO.asTask (anno "approver" (value "E2E-3" hid))
          let r3 := match ← IO.wait tA, ← IO.wait tB with
            | .ok (.ok a), _ => Except.ok a
            | _, .ok (.ok b) => .ok b
            | .ok (.error e), _ => .error e
            | .error e, _ => .error s!"{e}"
          let consumed ← waitForCondition "the break-glass is consumed and a committed replica replaces the successor" 90 do
            let l ← rcOpLog cfg t0
            return containsSubstr l "break-glass E2E-3/" && containsSubstr l "replaces it"
          let annGone ← waitForCondition "the consumed annotations are removed" 60 do
            match ← kubectlGetJsonpath "flarecluster" cr ns "{.metadata.annotations}" with
            | .ok o => return !containsSubstr o "handover-fenced"
            | .error _ => return false
          let fencedBy ← match ← kubectlGetJsonpath "flarecluster" cr ns "{.status.handovers.entries[0].fencedBy}" with
            | .ok o => pure o | .error _ => pure ""
          let approvals ← match ← kubectlGetJsonpath "flarecluster" cr ns "{.status.handoverApprovals}" with
            | .ok o => pure o | .error _ => pure ""
          let ev ← match ← kubectl ["get", "events", "-n", ns, "--field-selector", "reason=FlareHandoverFenced", "-o", "name"] with
            | .ok o => pure (!o.trim.isEmpty) | .error _ => pure false
          -- 4. the same value again: nothing more (one consume)
          discard <| anno "approver" (value "E2E-3" hid)
          IO.sleep 5000
          let logEnd ← rcOpLog cfg t0
          let consumes := ((logEnd.splitOn "break-glass E2E-3/").length) - 1
          discard <| rcOpExec cfg "rm -f /tmp/bskip"
          let all := mPod :: slaves
          let roles ← rcRoles cfg all
          IO.eprintln s!"# successor {sPod} binding {binding}, hid {hid}; updater refused={refused} ({r1}); other hid: {r2.isOk} not used={notUsed}; receipt rewrite restored={restored}; forged receipt without the webhook: refused={forgedRefused} used={forgedUsed}; right value (twice at once): {r3.isOk} consumed={consumed}, annotations removed={annGone}, fencedBy={fencedBy.take 200}, approvals {approvals}, event={ev}; consumes {consumes}; roles {roles}"
          if !refused then return .fail s!"the updater (no break-glass permission) was not refused by the webhook: {r1}"
          if replacedEarly then return .fail "the successor was replaced before the right value"
          if !notUsed then return .fail "a value for another hid was not reported as not used"
          if !restored then return .fail s!"a receipt rewritten by the requester was not put back by the webhook (update admitted={rw.isOk}, webhook log={replacedLogged}, {rcpt0.take 60} -> {rcpt1.take 60})"
          if forgedUsed then return .fail "a forged receipt (the webhook removed) was CONSUMED"
          if !forgedRefused then return .fail "a forged receipt (the webhook removed) was not reported as not the webhook's"
          if !consumed then return .fail "the right value was not consumed (no replacement)"
          if !annGone then return .fail "the consumed annotations were not removed"
          if !containsSubstr fencedBy "approver" then return .fail s!"fencedBy does not name the approver: {fencedBy}"
          if !containsSubstr approvals "E2E-3" then return .fail s!"the approval id was not recorded: {approvals}"
          if !ev then return .fail "no FlareHandoverFenced Event"
          if consumes != 1 then return .fail s!"the value was consumed {consumes} times"
          if (roles.filter (·.2 == "master")).length != 1 then return .fail s!"not exactly one master after the replacement: {roles}"
          return .pass }
    ] }

-- ─── the operator restarts while the replicas commit (A4) ─────

/-- A4: the operator pod is deleted while the handover is committingReplicas
    (V2 withheld from one prepared replica keeps it there). The new operator
    resumes from status.handovers: the successor becomes the one active
    master, the committed replica keeps its copy (no staged rebuild after its
    commit), every key is kept. -/
def recoveryOperatorRestartSuite : TestSuite :=
  let cfg := rcCfg "rc-oprestart"
  { name := "history-continuation-recovery-operator-restart"
    setup := do
      deployCluster cfg
      discard <| waitClusterSettled cfg
    teardown := cleanupCluster cfg
    onFailure := dumpClusterDiagnostics cfg.«namespace» s!"app={cfg.operatorName}"
    tests := [
      { name := "history continuation (A4): an operator restart during committingReplicas resumes from status.handovers — the successor is the one active master, the committed replica keeps its copy, every key kept"
        run := do
          let ns := cfg.«namespace»
          let (mPod, sPod, slaves, t0) ← match ← rcStart cfg with
            | .ok x => pure x
            | .error e => return .fail e
          let all := mPod :: slaves
          let opUid ← match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={cfg.operatorName}", "-o", "jsonpath={.items[0].metadata.uid}"] with
            | .ok o => pure o.trim | .error e => return .fail s!"no operator pod: {e}"
          match ← kubectl ["delete", "pods", "-n", ns, "-l", s!"app={cfg.operatorName}", "--wait=false"] with
          | .error e => return .fail s!"could not delete the operator pod: {e}"
          | .ok _ => pure ()
          -- the withheld replica gets the maps again once a new operator runs
          let back ← waitForCondition "a new operator pod is Running" 180 do
            match ← kubectl ["get", "pods", "-n", ns, "-l", s!"app={cfg.operatorName}", "-o", "jsonpath={range .items[*]}{.metadata.uid} {.status.phase}{\"\\n\"}{end}"] with
            | .ok o => return (o.splitOn "\n").any fun l => !containsSubstr l opUid && containsSubstr l "Running"
            | .error _ => return false
          if !back then return .fail "no new operator pod within 180 s"
          discard <| rcOpExec cfg "rm -f /tmp/bskip"
          let mut twoMasters : List (List (String × String)) := []
          let mut settled := false
          for _ in [0:240] do
            let rs ← rcRoles cfg all
            let ms := rs.filter (·.2 == "master")
            if ms.length > 1 then twoMasters := twoMasters ++ [rs]
            if ms.length == 1 && ms.any (·.1 == sPod) then
              settled := true
              break
            IO.sleep 1000
          let rs ← rcRoles cfg all
          let some newM := (rs.find? (·.2 == "master")).map (·.1) | return .fail s!"no active master after the restart: {rs}"
          let some nIp ← getPodIp newM ns | return .fail "no IP for the master"
          let items := ((← hcStatIn cfg nIp "curr_items").bind String.toNat?)
          let wrote ← hcWriteIn cfg nIp "post" 200
          -- the replica that committed before the restart: no staged rebuild after it
          let mut committer : Option String := none
          let mut rebuiltAfter := false
          for n in slaves do
            if n == sPod then continue
            let lg ← match ← kubectl ["logs", "-n", ns, n, "-c", "flared", "--since-time", t0] with
              | .ok o => pure o | .error _ => pure ""
            match lg.splitOn "COMMITTED as replica" with
            | _ :: rest@(_ :: _) =>
              committer := some n
              rebuiltAfter := containsSubstr ("COMMITTED as replica".intercalate rest) "staged rebuild may start"
            | _ => pure ()
          let opLog ← rcOpLog cfg t0
          let resumed := (opLog.splitOn "\n").filter fun l => containsSubstr l "HANDOVER p0" && containsSubstr l " -> "
          IO.eprintln s!"# successor {sPod}, master now {newM} (settled={settled}); committer {committer} rebuilt after={rebuiltAfter}; two-master samples {twoMasters.length}; items {items}; post {wrote}/200\n# new operator: {resumed.map (·.trim.take 200)}"
          if !settled then return .fail s!"the successor {sPod} is not the one active master after the restart ({rs})"
          if !twoMasters.isEmpty then return .fail s!"two active masters: {twoMasters.take 2}"
          let some c := committer | return .fail "no replica committed the continued history"
          if rebuiltAfter then return .fail s!"{c} started a staged rebuild after its commit"
          if items.getD 0 < 300 then return .fail s!"the master has {items} items, want >= 300"
          if wrote < 200 then return .fail s!"post-restart writes {wrote}/200"
          return .pass }
    ] }

end FlareOperator.E2E.Tests.HistoryContinuation

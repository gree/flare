# flared's side of the 100 ms master-absent window (S4-2)

Design: `docs/design-handover-window-100ms.md` (revision 3). This note is the
node-side contract that the operator codes against: the lines, the answers, the
states, the locks, and what was confirmed in the code before it was written.

## 1. Step 0: the follower and the exclusive lock (confirmed in code, pinned by tests)

The design asked "does the follower share the lock the seal/fence operations take
exclusively?". What the code does (`src/lib/storage_rocksdb.cc`):

| actor | locks, in order |
|---|---|
| WAL follower, one group (`apply_wal_batches`) | `_repl_apply_lock` **exclusive** → `_mutex_wholelock` **shared** → (reads) `_mutex_generations` shared |
| forwarded write (`apply_forwarded_change`) | `_repl_apply_lock` shared → `_mutex_wholelock` shared → slot lock |
| every history operation (`history_*`, `open`/`seal`/`discard`/`arm`/`fence_install`) | `_mutex_wholelock` **exclusive** (`_wholelock_wrlock_copy_change`) → `_mutex_generations` / `_mutex_master_id` |
| cluster map swap (`reconstruct_node`) | `_mutex_write_section` exclusive → (history_on_map) `_mutex_wholelock` exclusive |

Consequences, each fixed by a test in `test/lib/test_storage_rocksdb.cc`:

* The follower **does** interfere with the exclusive lock: its apply needs the whole-DB lock
  shared, so any section holding it exclusively stalls the follower, and, because the follower
  holds `_repl_apply_lock` exclusively while it waits, every forwarded write too
  (`test_window_exclusive_section_stalls_the_follower_and_seal_is_atomic`).
  A seal that waited for the cursor inside its section would therefore wait for a follower it blocks.
* So `seal` waits for `cursor == L` with **no lock held** (the follower keeps advancing, other admin
  operations are served: `test_window_seal_waits_outside_the_lock_and_the_follower_keeps_advancing`),
  and takes the exclusive lock only for: re-check (`g`, epoch, master_id, incarnation, open record,
  cursor == L, follower state, deadline), pause (`_follow_paused`), one synced write of the sealed
  record. A failed re-check leaves the lock and waits again until the deadline
  (`..._recheck_failure_retries_and_the_deadline_is_tail_behind`).
* The pause is set in the same section: an apply that was waiting for the lock is refused afterwards
  (`apply_refused_paused`), never applied between the re-check and the seal.
* No cycle: the history operations never take `_repl_apply_lock`, `_mutex_write_section` or any
  cluster lock while holding the whole-DB lock; the lock order of the follower
  (`_repl_apply_lock` → whole-DB) is unchanged
  (`test_window_operations_do_not_deadlock_with_the_follower_and_the_forward_path`).
* A second interference found: the follower sleeps its poll interval (200 ms) when idle, so the last
  group of the tail would be fetched up to 200 ms late. The follower now waits on a condition
  (`follow_idle_wait`) that `seal` signals (`wake_follower`), and the seal itself waits on a cursor
  condition signalled after every applied group (`notify_cursor_moved`), polling at most 2 ms at a
  time as insurance for the paths that do not signal.

## 2. State kept on a node

* `FENCE_GEN` (a file in the data dir, written tmp + fsync + rename + fsync(dir), outside the DB so a
  copy switch cannot lose it): the installed leader generation `stored_gen`. Unreadable = fail closed
  (every generation-carrying operation refused).
* The pending record (`__flare_repl_pending_history`): `v1 …` = the legacy record, byte for byte;
  `v2 <open|sealed> <gen> …` = the window's record. `open`: no S, no L, master_id' empty (`-`);
  successor has E' minted and the fence evidence (left master_id/incarnation, leader_epoch). `sealed`:
  S, master_id', old_last_lsn = L, caught_up. A record is committable only when sealed and armed for the
  map version being applied.
* `__flare_repl_handover_done` = `v1 <hid> <gen> <committed|discarded> <epoch>`, written in the batch of
  the commit / the discard. It is what makes a resent V2 of a committed handover idempotent and a V2 of
  a discarded one refused (`no_sealed_record`).
* `_follow_paused` (memory; restored from a sealed record at open): the cursor is fixed from the seal to
  the commit or the discard.

## 3. Lines (`history …`, port 12121, answered as `STAT history_result <r>` + extra `STAT` lines + `END`)

Every line below carries the leader generation `g`. **Once a generation is installed the legacy lines
(`promote_prepare`, `prepare`, `arm <hid> <V>`, `discard <hid>`) are refused with
`refused:gen_required`**; until then they work, so an operator rolled out before the flared change
(or one that never installs) is unaffected (migration: operator first, then flared; the first
installed generation retires every operator without `g`).

| line | answer (`history_result`) |
|---|---|
| `fence_install <g>` | `installed` / `already` (+ snapshot: `fence_stored_gen fence_phase fence_hid fence_role fence_record_gen fence_armed fence_seq fence_master_id fence_from_epoch fence_to_epoch fence_epoch fence_cursor fence_latest_seq fence_master_id_now fence_incarnation fence_done_hid fence_done_gen fence_done_state fence_done_epoch`) / `refused:stale_leader` (+ `fence_stored_gen`; the leader stops, no retry) |
| `open <role> <hid> <g> <part> <successor> <deadline_ms> <left_master_id> <left_incarnation> <leader_epoch> <from_epoch\|-> <to_epoch\|-> <expected_incarnation\|-> <pod_uid\|->` | `opened` / `already` (+ record: `history_phase history_gen history_from_epoch history_to_epoch history_seq history_master_id history_armed`) / `refused:{not_installed,stale_leader,another_pending,different_tuple,already_sealed,epoch,incarnation,pod_uid,bad_args,…}`. Successor: `role=successor`, from/to/incarnation `-`, E' minted and returned. Replica: `role=replica`, E and E' given. |
| `fence_report <hid> <g> <part> <V1> <wait_ms>` (old master) | `fenced` / `not_drained` (+ `fence_latest_seq` = L, `fence_epoch`, `fence_master_id_now`, `fence_incarnation`, `fence_boot`, `fence_drained`, `fence_in_flight`, `fence_crepl_in_flight`, `fence_proxy_write_dropped`, `fence_proxy_write_failed`, `fence_node_map_version`) / `not_fenced:map_version` / `not_fenced:still_master` / `refused:{stale_leader,not_installed}`. Waits on this side (≤ `wait_ms`, 0.5 ms steps) for the forwards in flight; no operator polling. |
| `seal <hid> <g> <L> <left_master_id> <left_incarnation> <wait_ms> <commit_deadline_ms> <arm_version> <S\|-> <master_id'\|-> <pod_uid\|->` | `sealed` / `already` (+ record) / `refused:tail_behind` (open stays) / `refused:cursor_ahead` / `refused:follower_not_following` / `refused:{stale_leader,not_installed,no_open,other_handover,epoch,master_id,incarnation,left_identity,deadline,different_tuple,bad_args,pod_uid}`. Successor: `S=-`, decides S and master_id'. Replica: `S`, `master_id'` from the successor's answer. `arm_version` arms the sealed record for V2 in the same write (0 = not armed). |
| `arm <hid> <V> <g>` | `armed` / `already` / `refused:{not_sealed,stale_leader,…}` |
| `discard <hid> <g>` | `discarded` / `already` / `refused:{stale_leader,other_handover,…}`; records `discarded`. A record of another hid is `other_handover`, except an **open** record opened under a generation below `g` (and not legacy, `gen != 0`): it is cleared (`discarded`, the `done` record names the cleared hid). See *An open record of a lower generation is cleared*. |

Maps: `node sync <version> [<g> <hid|->]`. A map with `g` is refused (`SERVER_ERROR stale_leader`) when
`g < stored_gen`; when it makes this node the active master it also needs `g == stored_gen` and a sealed
record of `hid` (or `hid` already committed here: a resend), else `not_installed` / `no_sealed_record`.
Maps without `g` are admitted as before.

Stats: `handover_window_ops 1`, `rocksdb_fence_gen`, `pod_uid` (`POD_UID`, else `FLARE_POD_UID`;
`-` = not set); `history_pending` shows the record (`v1 …` or `v2 …`).

## 4. What a replica / successor does while open or sealed

* open: the follower keeps following the old master and may reconnect to it; a follower toward the
  successor is not started (`history_follow_blocked`); a map neither commits nor discards an open record
  (only the operator, the deadline, or a promotion that finds it open).
* sealed: no follower starts toward anything (replica) and none applies (`apply_refused_paused`);
  the commit at V2 (armed version) writes the new epoch, master_id, cursor (replica: S) and, for the
  successor, the continuation record, in one synced batch together with the `done` record.

## 5. Not in this change (open items, see the report)

* The `g` of a map is a gate at node sync only; the version/`g` pair is not yet persisted with the map.
* `fence_report`'s `drained` reads the forward counters; it does not take the cluster write section.

## A sealed record survives a restart (S4-3, E2E 48796990479 (d))

A pod restarted after the seal gets the *current* map, which still names the old master (V2 is not out).
`history_on_map` used to read that as a rollback ("the map names another master") and discarded the
sealed record. A window record (`gen != 0`) is now ended only by the operator's discard by generation,
the commit, or the deadline; a legacy record (`gen == 0`) keeps the old rule. Unit test
`test_window_sealed_record_survives_a_restart_and_the_old_master_map` (the record is also reread from the
reopened DB: it is written by one synced `_persist_generation`).

## An open record of a lower generation is cleared by `discard` (E2E 48928106816, S-F4)

A superseded leader's attempt can leave an open record under a hid the ledger never recorded (a2); the taking-over leader (generation G) asks to discard the stored entry's hid (a1) and used to get `refused:other_handover` until the record's 30 s TTL, by which time the old master was gone.

Rule: `discard <hid> <g>` (after the generation check `g == stored_gen`) on a record of another hid clears it when it is **open**, `gen != 0` and `gen < g`. The leader that opened it is fenced on this node (`fence_install` made its generation stale), it can neither seal nor arm it, and nothing was promised on an open record (no S, no L). The answer is `discarded`; the `done` record names the cleared hid; the log line says the open record was cleared.

Rule kept for the other records (design: a sealed successor holds every acknowledged write and the takeover goes on with it): a **sealed** record of another hid, whatever its generation, a record of the leader's own generation, and a legacy record (`gen == 0`) are still `refused:other_handover`. `other_handover` is never a success. Tests: `test_window_discard_clears_an_open_record_of_a_lower_generation`, `test_window_discard_keeps_a_sealed_record_of_a_lower_generation`.

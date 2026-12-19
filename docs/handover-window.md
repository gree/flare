# The master-absent window of an ordered handover

Issue `flare-handover-window`. Base: v0.1.0-rc81 (9d2c107a). Pure decisions:
`flare_operator/FlareOperator/StateMachine/HandoverWindow.lean`, unit tests in
`FlareOperatorTests/UnitTestsHandoverWindow.lean`.

## What was measured (history continuation on, 12.6 s handover, window 10.9 s)

| step inside the window | ms |
|---|---|
| V1 publish + drain read | 2280 |
| status write (preparing) | 529 |
| continuation prepare (all) | 2159 |
| read: prepared replicas' binding | 178 |
| status write (committingReplicas) | 263 |
| V2 promotion commit (gates, history intent) | 2298 |
| arm on the prepared replicas | 182 |
| status write (V2 recorded) | 321 |
| targeted V2 send | 1075 |
| prepared replicas read after the send | 218 |
| status write (promoting) | 197 |
| arm on the successor | 201 |
| V2 publish | 592 |

About 25 of these steps are one `kubectl exec` or `kubectl` call each, in
sequence (0.2–0.4 s each on that cluster). That, not the work done, is what
the window is made of.

## What could NOT be moved before V1, and why

The issue asks for the continuation prepare, the promotion evidence and the
history intent to move before V1. They depend on the old master being demoted:

* **continuation prepare.** `HistoryContinuation` decides from the old master's
  LAST sequence L (read after the barrier: nothing in flight, counters
  unchanged, `drainProven`), the fence evidence for `promote_prepare` (L, boot,
  incarnation, master_id of the old master, read before and after the replicas'
  barrier reading and again after the successor's prepare) and the replicas'
  cursors at that L. Before V1 the old master still takes writes: there is no
  L, no fence, and a prepare made earlier would name a sequence the old master
  passes. The design (docs/design-handover-history-continuation.md §4) puts
  the prepare at the barrier H for this reason. Doing it before V1 needs a
  flared change (a prepare that is completed by a later fence); none was made.
* **promotion evidence and gates.** They classify the successor against the
  drained old master (`handoverCommitAllows`, the binding recorded at the
  demote, the lossless exception that only a proven drain may use). A reading
  made before V1 is of a successor whose old master is still the present one.
* **history intent.** It names the version of V2 and the successor's binding as
  read at the commit; both exist only after the drain.

So the 2 s goal is not reached by moving these steps; this change makes every
step cheaper instead and takes out the waits between them. Expected window in
the E2E cluster: 4–6 s (to be replaced by the measurement of the first runs).

## What changed

1. **Reads on the pod's own port** (`Bridge.queryPodStats` → `directAdminRead`).
   `stats` and the handover's `history …` / `wal_pin …` lines go to flared's
   port 12121 on the pod IP (the port the node sync already uses) instead of
   `kubectl exec`. Only an END-terminated reply counts. The address comes from
   the last pod listing and is used for at most 5 s (`addrMaxAgeMs`; the
   handover's fast loop lists the pods every 100 ms). Any other outcome — no
   address, an old one, refused, silent, no END — falls back to the exec, which
   names the pod, exactly as before. Other commands (`copy_discard`,
   `rebuild_resume`, `authority …`) always use the exec.
   `FLARE_OPERATOR_DIRECT_ADMIN=off` switches it off.
   *Safety.* The reply is the same flared's reply; the identity checks (pod UID
   before and after, binding = UID + boot id + copy id, fence readings before
   and after) are unchanged and still decide. A stale address that now belongs
   to another pod would give another pod's reading: its boot id / copy id then
   fail the binding comparison (the commands carry the hid and the epoch, which
   another pod does not hold), and the address is at most 5 s old and
   replaced by every listing. The commands that change anything are idempotent
   per handover id (`promote_prepare`, `prepare`, `arm` for the same version,
   `discard`, `wal_pin release`), so a request repeated by the fallback after a
   lost reply changes nothing. The connection is counted by flared as before
   (`statsProbeCount`: one per `queryPodStats`).
2. **The `preparing` write runs beside the prepare's reads** (`Handovers.lean`
   `act == .prepare`). The CAS is started first; `continuationPrepare` awaits it
   (and confirms the lease after it) before its first request that changes
   anything (`promote_prepare`). A write that fails or is unknown drops the
   result: the entry stays `draining`/`preparing` and the next tick writes
   again. Only the reads (stats of the old master and the replicas) overlap it;
   they change nothing anywhere. Record-then-act is kept for every send.
3. **The lease reading a status write left behind stands in for the
   renew-and-read** of the map publishes (`publishLiveMapTo`), the history write
   (`persistHistory`) and the prepare, for 1.5 s, when it names this operator,
   is not expired and has at least the write's margin (5 s) left, counted from
   the start of its call (`HandoverWindow.leaseStands`, the arithmetic of
   `leaseRemainingAt`). Nobody can take a lease before it expires, so this
   operator is still the holder. It is never used while the lease-renew delay
   test seam is active. The fast loop still renews every 2 s.
4. **A pod list younger than 1 s serves the handover's map sends**
   (`listFlaredPodsRecent`, only the sends of `runHandovers`). A pod replaced
   since gets (or refuses) the map by its registration or the next pass, as a
   pod replaced just after a fresh list does.
5. **The gate reads of a proven handover's commit run side by side**: the pod's
   Ready read beside the identity-then-stats read (the UID is still read before
   the stats), and the authoritative-history record is read beside the gate
   reads instead of after them. The record's write is a replace with the
   resourceVersion of that read, so a record changed by anyone in between fails
   the write and the commit aborts into the existing refused-promotion path
   (rollback to the old master): this is the generation check the issue asks
   for; no other precomputed value crosses V1. A read left by a commit that
   returned early is cleared at the start of the next commit.
6. **Finer polling in the node-sync client**: 2–5 ms instead of 25–50 ms steps
   on connect, send, reply and shutdown (about 0.2 s of the 1.1 s targeted
   send), the pods list excepted. The targeted V2 send's ~1 s was: the lease
   renew (2 calls), the node-map ConfigMap write, `kubectl get pods`, and the
   coarse polling; items 3, 4 and 6 remove all but the ConfigMap write (the
   persisted version must precede a publish, SAF-09).

## Status writes inside the window: which are required

`status.handovers` is the ledger a restarted or new leader reads. The rule kept
is record-then-act: the phase that asks for an action is in the ledger before
the action (CAS, lease and leader epoch checked).

| write | needed? | why |
|---|---|---|
| `demoting` (before V1, outside the window) | yes | V1 may be on the wire; a restart must roll it back or finish it |
| `preparing` | yes, now beside the reads | the pending records `promote_prepare`/`prepare` create must be known to a new leader (discard on rollback, binding checks); only the reads moved in front of it |
| `committingReplicas` + `prepared` list | yes | V2 may leave only when a restart finds which replicas hold a pending record and may commit: after any commit the handover never goes back to the old master |
| `V2 recorded` | yes | the version the replicas are armed for; a restart that did not know it would commit another version and the armed replicas would refuse it (they rebuild) |
| `promoting` | not required for safety, kept | the full send carries V2 itself, so a restart in `committingReplicas` with every replica committed re-derives it from the replicas' own readings (same binding, epoch, no pending, version ≥ V2). It costs ~0.2 s; dropping it changes the phase the node guard and `frozenKeys` see and is left for a change that can run the E2E suites |

## Rollback to the previous release's operator: the generation is retired

Why a generation refuses the old form: once a leader generation g is installed, an operation without one is
a stale (or old) operator's, and a delayed one must not touch a handover of the newer leader (`gen_required`,
`stale_leader`, `not_installed`, the map gate). The old form carries no generation, so flared cannot tell a
delayed line of the gone leader from the first line of a different operator.

The previous release's operator (rc81) is exactly that second case after a rollback, and it cannot be changed;
refusing it made every non-successor slave rebuild (the 48 GB copy) instead of continuing its history. So flared
accepts the old form when no leader of g can still be acting, and retires g:

* **Condition** (`storage_rocksdb::history_legacy_gate`): no generation-carrying operation (accepted or refused:
  `fence_install`, `open`, `seal`, `arm g`, `discard g`, `fence_report`) was received for the quiet time (60 s;
  the boot counts as the last one, so a restarted flared waits too), and no `sealed` record of a generation exists
  (a handover in doubt is not for an old-form line to settle), and FENCE_GEN was readable.
  The quiet time is longer than the operator's lease (15 s) plus any request in flight (every leader step is
  record-then-act under that lease), so a leader that held the lease when its last line was sent cannot send
  another one after the quiet time without having renewed the lease and sent a fresh line, which restarts it.
* **Effect**: FENCE_GEN becomes `v1 g retired` (durable before the line is served; an older reader ignores the
  third word). From then on every operation of a generation <= g is refused as `stale_leader` (including a
  delayed `arm`/`seal`/`discard` of the gone leader and a map carrying g), and the old form is accepted. A newer
  leader installs g' > g as always, which un-retires, and the old form is refused again.
* **Mixed (leader alive)**: an old-form line within the quiet time is refused as before.
* Residual: a leader partitioned from flared for more than the quiet time, whose lease was kept alive, and that
  then resumes with generation g, finds it retired and halts (it must install a new generation); it cannot break
  the old-form handover. Operator-side retirement before a rollback (rc82 operator) is not needed.

## Rollback, expiry, restart

Unchanged: the deadline (`demotedMs + handoverMs`), `pendingGraceMs`, the
rollback rules by phase, `canAdvance`, the successor hold and arm-skip logic.
A failed or unknown `preparing` write now discards a prepare that had only read;
nothing was sent. A refused or aborted commit (including a changed history
record) takes the refused-promotion path: V1' to the old master with the
pendings discarded.

## Tests

* Unit: `UnitTestsHandoverWindow.lean` (the direct-read rules, the write/lease
  order, the lease-reuse arithmetic, the pod list age, the bound).
* E2E: `NodeOpsSwitch` (the node-ops-switch and history-continuation handover
  suites) records the window per handover and now fails above W/2 = 10 s
  under continuation (it was 15 s), and fails when any handover line is HALTED
  in a scenario that bounds the window; 0 write errors and 0 acknowledged
  writes missing were already required.
* CI suites that must run: node-ops-switch (all), the history-continuation
  handover suites (load, load-restart, load-dropped, delayed successor), the
  topology-authority and lease-fence suites, the cordon-move suites (they read
  `statsProbeCount`).

## Not done / next

* Prepare before V1 (needs flared).
* Pod identity from the pod list instead of `kubectl get pod` in the gates, and
  fewer lease/CAS round trips per status write, would take another ~1 s.
* After the first E2E runs: lower `continuationWindowBoundMs` to the measured
  maximum plus margin.

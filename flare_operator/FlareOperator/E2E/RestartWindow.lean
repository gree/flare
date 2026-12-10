/-
  RestartWindow.lean — which connection refusals of a load belong to the
  test's own restart of a flared (pure: the E2E suite and the unit tests both
  use it).

  history-continuation-handover-load-restart restarts the continued replica's
  flared with `kill -TERM 1`. The pod stays Ready (the readiness ejection is
  5 s x 3 by design) while its listener is gone, and the peer writers go
  through the all-pods Service, so a request can land on that pod and be
  refused (`CONNERR:ConnectionRefusedError:111`, no peer address). Those
  refusals are the restart itself, not a fault of the switch. Everything else
  stays under the scenario's own bound.

  The window is measured, not widened: a poller in the load writer pod reads
  `stats` of every serving pod every few ms on the writers' own clock; the
  window opens at the last poll the OLD flared answered and closes at the first
  poll the NEW one answered (a refusal needs a connect between the old
  listener's stop and the new one's start, which lies inside).
-/
import FlareOperator.E2E.LoadWriter

namespace FlareOperator.E2E.RestartWindow

open FlareOperator.E2E.NodeOps

/-- The restart of one flared, on the LOAD WRITER's wall clock (µs since the
    epoch: the clock of `LoadRec.t0` / `t1` and of the poller):
    - `openUs`: the START of the last poll the OLD flared answered `stats`. The
      old listener answered at or after it, so it stopped at or after it.
    - `closeUs`: the END of the first poll the NEW flared answered (its uptime
      is lower than the old one's). The new listener started at or before it.
    A connect refused for lack of a listener lands in (stop, start), inside
    (openUs, closeUs). -/
structure RestartWindow where
  openUs : Nat
  closeUs : Nat
  deriving Repr, BEq

/-- No window without two ends in order: open ≥ close (or a missing end)
    tolerates nothing. -/
def RestartWindow.valid (w : RestartWindow) : Bool := w.openUs < w.closeUs

/-- What a refused connection of the writer looks like. -/
def refusedReply : String := "CONNERR:ConnectionRefusedError:111"

/-- The one slack, on the upper end only. A refusal is stamped (`t1`) when the
    writer's connect raises: the SYN reached the host inside (stop, start) and
    the RST, the exception and the clock read follow it by well under a
    millisecond on the cluster network. `closeUs` is itself later than the
    listener's start by the poll's round trip, so this only covers a SYN in the
    last instant. The lower end has none: `t1` is after the SYN, which is after
    the old listener's stop, which is after `openUs`. -/
def slackUs : Nat := 5000

/-- After a refused connection the writer sleeps 20 ms before its next
    request (LoadWriter.lean: `time.sleep(0.02)` when broken), so one writer's
    refusals are at least 20 ms apart, however high its rate is. -/
def refusalSpacingUs : Nat := 20000

/-- The most refusals `workers` writers can have with `t1` in
    [openUs, closeUs + slack], if EVERY request were refused (the Service sends
    only a share of the connections to the one restarted pod, so the real
    number is lower — 17 in the 311 ms of 48486628207): per writer
    ⌈length / 20 ms⌉ + 1 (the first one). 0 for an invalid window. -/
def refusalCap (w : RestartWindow) (workers : Nat) : Nat :=
  if !w.valid then 0 else
  let len := (w.closeUs - w.openUs) + slackUs
  workers * ((len + refusalSpacingUs - 1) / refusalSpacingUs + 1)

/-- A refusal of the writer's own connect (no reply, no peer). -/
def isRefusal (r : LoadRec) : Bool := r.reply == refusedReply

/-- The refusal was stamped inside the window (see `slackUs`). -/
def RestartWindow.covers (w : RestartWindow) (r : LoadRec) : Bool :=
  w.openUs ≤ r.t1 && r.t1 ≤ w.closeUs + slackUs

/-- Split a load's records into the refusals the restart explains and the
    rest. Tolerated: a refusal stamped within the window, the first
    `refusalCap` of them in time order; any further one stays in the rest.
    No window (no restart, an end that was not observed, or open ≥ close):
    nothing is tolerated. -/
def splitRestartRefusals (w : Option RestartWindow) (workers : Nat) (recs : List LoadRec) :
    List LoadRec × List LoadRec :=
  match w with
  | none => ([], recs)
  | some w =>
    if !w.valid then ([], recs) else
    let cands := (recs.filter fun r => isRefusal r && w.covers r).toArray.qsort (fun a b => a.t1 < b.t1) |>.toList
    let tol := cands.take (refusalCap w workers)
    (tol, recs.filter fun r => !(tol.any fun t => t.w == r.w && t.n == r.n))

/-! ### The poll that measures the window -/

/-- One poll of `stats` of one pod: start and end (writer clock µs), the pod's
    address, its uptime in seconds (`none` = it did not answer). -/
structure PollRec where
  a : Nat
  b : Nat
  ip : String
  up : Option Nat
  /-- the connect was refused (no listener), as opposed to a timeout or a
      partial answer of a pod that is listening but slow -/
  refused : Bool := false
  deriving Repr

def parsePollLine (l : String) : Option PollRec :=
  match (l.trim.splitOn " ").filter (!·.isEmpty) with
  | [a, b, ip, up] =>
    match a.toNat?, b.toNat? with
    | some a, some b =>
      some { a, b, ip, up := if up == "-" || up == "refused" then none else up.toNat?, refused := up == "refused" }
    | _, _ => none
  | _ => none

/-- The poller (runs in the load writer pod, python, so on the writers' clock).
    argv: stop-file out-file port ip... — one round = one `stats` per ip, then
    5 ms of sleep; a round takes a few ms on the cluster network, so each pod
    is read every ~10 ms. Output per read: `a b ip uptime|-`. -/
def pollerScript : String := "import os, socket, sys, time
stop, out, port, ips = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4:]
def us():
    return time.time_ns() // 1000
f = open(out, 'w', buffering=1)
while not os.path.exists(stop):
    for ip in ips:
        a = us()
        up = '-'
        try:
            s = socket.create_connection((ip, port), timeout=0.3)
            s.settimeout(0.3)
            s.sendall(b'stats\\r\\nquit\\r\\n')
            buf = b''
            while b'END' not in buf:
                d = s.recv(4096)
                if not d:
                    break
                buf += d
            s.close()
            for l in buf.decode(errors='replace').split('\\r\\n'):
                if l.startswith('STAT uptime '):
                    up = l.split()[2]
        except ConnectionRefusedError:
            up = 'refused'
        except Exception:
            pass
        b = us()
        f.write('%d %d %s %s\\n' % (a, b, ip, up))
    time.sleep(0.005)
"

/-- The old flared's last answer and the new one's first, from the target's
    polls in time order: the new process is the first answer whose uptime is
    lower than an earlier one's (the old one had been up for minutes, uptime
    only grows). `some (openUs, closeUs)` once both were seen. -/
def findRestart (target : String) (recs : List PollRec) : Option RestartWindow := Id.run do
  let mut prev : Option Nat := none
  let mut lastOld : Option Nat := none
  for r in recs do
    if r.ip == target then
      if let some u := r.up then
        match prev with
        | some p => if u < p then
                      return lastOld.map fun o => { openUs := o, closeUs := r.b }
        | none => pure ()
        prev := some (max u (prev.getD 0))
        lastOld := some r.a
  return none

/-- Every other pod was read at least once overlapping (openUs, closeUs) and
    never REFUSED a connect there: inside the window the restarted pod is the
    only one with no listener, so the refusals are its. A read that timed out
    or got no full answer is a listening pod that is slow (e.g. the successor
    while its continuation commit is held, 48507504516) and cannot refuse a
    connect. `none` = it holds; otherwise the pods that refused or were not
    read. -/
def othersDown (w : RestartWindow) (others : List String) (recs : List PollRec) : List String :=
  others.filter fun ip =>
    let rs := recs.filter fun r => r.ip == ip && r.b ≥ w.openUs && r.a ≤ w.closeUs
    rs.isEmpty || rs.any (·.refused)

/-- The measured window, or why there is none (fail closed). -/
def measureWindow (target : String) (others : List String) (recs : List PollRec) : Except String RestartWindow :=
  match findRestart target recs with
  | none => .error "the old flared's last answer and the new one's first were not both observed"
  | some w =>
    if !w.valid then .error s!"the window is inverted or empty (open {w.openUs}, close {w.closeUs})"
    else match othersDown w others recs with
      | [] => .ok w
      | bad => .error s!"pod(s) {bad} refused a connect inside the window (or were not polled): the refusals cannot be attributed to the restarted pod"

/-- What the restarting task leaves for the load's verdict (one writer of the
    ref, the restarter; the switch run reads it when its loads are stopped). -/
structure RestartMeasure where
  /-- the TERM is about to be sent: the verdict waits for `finished` -/
  started : Bool := false
  finished : Bool := false
  window : Option RestartWindow := none
  why : String := ""
  /-- the test's own direct connections to the restarted pod's IP during the
      window (same writer program and record format as the peer writers;
      worker numbers shifted by `probeWorkerBase`) -/
  probes : List LoadRec := []
  pollLines : Nat := 0
  deriving Repr

/-- The probe's records are put into the peer writers' split: their worker
    numbers must not collide with the peer writers' (the split identifies a
    record by (worker, sequence)). -/
def probeWorkerBase : Nat := 100

end FlareOperator.E2E.RestartWindow

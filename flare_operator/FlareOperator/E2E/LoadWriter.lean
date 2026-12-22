/-
  E2E/LoadWriter.lean — a client-like write load for the switch measurements
  (NODE-OPS-LOSSLESS-PLAN Part 4.4 / 5.6, issue flare-lossless-switch-paths).

  The busybox writer of NodeOpsHarness opens a new connection per write and
  stamps whole seconds, so it can neither see an error a real client sees on
  a connection that is closed under it, nor give a latency. This writer runs
  in its own pod (a pinned python image) with W worker threads; each keeps
  ONE connection open, as a memcached client does, writes a unique key per
  request and records, per request: worker, sequence, key, value, reply,
  send and reply time in MICROseconds (the pod's wall clock) and the peer
  address. A request that fails on the connection (timeout, reset, EOF,
  connect failure) is recorded as an error and the worker reconnects.
  Nothing is retried: every failure the client would see is in the log.

  Each worker writes its own file and ends it with `END <n>` after its last
  record; a log without the marker, with a gap or a repeat in 1..n, or with
  a line that does not parse is rejected (never read as "no error").
-/
import FlareOperator.E2E.Helpers
import FlareOperator.E2E.NodeOpsHarness
import FlareOperator.Kubectl
import Std.Data.HashMap

namespace FlareOperator.E2E.NodeOps

open FlareOperator.E2E
open FlareOperator.E2E.Helpers
open FlareOperator.Kubectl

/-- kubectl under an outer wall of `secs` seconds (the shared wrapper caps
    calls at 30 s; reading a large log or a slow delete may need longer). -/
def kubectlLong (secs : Nat) (args : List String) : IO (Except String String) :=
  hostCmd "timeout" (["-k", "5", toString secs, "kubectl"] ++ args)

/-- Pinned image of the load-writer pod (python 3.12, alpine). -/
def loadWriterImage : String := "python:3.12.7-alpine3.20"

def loadWriterPod (c : Ctx) : String := s!"lw-{c.cfg.name}"

/-- Writer pod number `i` (0: the usual one). A load spread over pods (`Ctx.startLoad … (spread := true)`)
    puts each of its writers in a pod of its own: ~700 new connections/s from ONE source address through a
    ClusterIP still lost a SYN now and then (1 s / 2 s / 3 s connects in a steady-state control), so each
    source address opens at most one writer's rate (~200 connections/s). -/
def loadWriterPodN (c : Ctx) (i : Nat) : String := if i == 0 then loadWriterPod c else s!"{loadWriterPod c}-{i}"

/-- Where a spread load's workers run: worker `w` of the load `name` in pod `loadPodBase name + w`. The
    client-path load (`svc`) takes pods 0.., the all-pods load (`peer`) the pods after its four; the
    steady-state control's `ctl-` loads use the same pods (they never run together with the operation's). -/
def loadPodBase (name : String) : Nat :=
  let n := if name.startsWith "ctl-" then name.drop 4 else name
  if n == "peer" then 4 else 0

/-- `(worker, pod index)` of each worker of a load. -/
def loadPlacement (name : String) (workers : Nat) (spread : Bool) (perPod : Nat := 1) : List (Nat × Nat) :=
  (List.range workers).map fun w => (w, if spread then loadPodBase name + w / (max perPod 1) else 0)

/-- How many writer pods a load of `workers` workers needs. -/
def loadPodCount (name : String) (workers : Nat) (spread : Bool) (perPod : Nat := 1) : Nat :=
  ((loadPlacement name workers spread perPod).map (·.2)).foldl max 0 + 1

/-- The load-writer pod's ephemeral port range. A per-request load of ~1000 connections/s from one pod to
    one server address uses up the default range (~28k ports, `32768 60999`) in ~30 s; the server (flared
    closes first) keeps each closed connection in TIME_WAIT for ~60 s, so a reused 4-tuple meets it: the new
    SYN is answered with a stale ACK, the client resets, and the SYN goes out again after 1 s, 2 s (a 2-4 s
    connect that is the load's shape, not the system's). ~64k ports last longer than the TIME_WAIT at this rate.
    `net.ipv4.ip_local_port_range` is a Kubernetes safe sysctl (pod securityContext). -/
def loadWriterPortRange : String := "1024 65535"

/-- How long the steady-state control runs: at least the TIME_WAIT (60 s) and as long as the operations'
    load windows (100-140 s), so the control and the operation see the same TCP conditions. -/
def latencyControlSecs : Nat := 120

/-- The writer program. argv: name host port workers prefix rate-per-worker [mode [first-worker-id]].
    Output: /tmp/lw-<name>-<w>.log, one line per request:
    `START wallus monous` first, then `w n key value reply t0us t1us peer m0us m1us rdus cdus lport` (t = wall
    clock for alignment with the timeline, m = monotonic for latency and stalls; rd = the name lookup's
    duration (0: the request never looks a name up), cd = the TCP connect's duration, lport = the local port, 0 when no connection was made: where
    a slow request's wait went, the connect or the reply), then `END n wallus monous`. -/
def loadWriterScript : String := "import os, socket, sys, threading, time
name, host, port, workers, prefix, rate = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5], float(sys.argv[6])
# per-request (default): a new connection for every request, closed after its
# reply — the clients' model (user decision 2026-10-28: clients connect for
# each use, a connection lasts seconds at most); keep: one kept-open connection;
# set-delete-noreply: per-request, and every STORED key is then deleted with
# noreply on the same connection (a client's fire-and-forget delete);
# mix: per-request, a web service's mix (perf-compare): set:get = 1:3, a bounded
# key space per worker (sets overwrite, gets read keys already set), ~10 % of
# the keys carry a ~6 KB value and the rest ~100 B; a get's reply is HIT or MISS
mode = sys.argv[7] if len(sys.argv) > 7 else 'per-request'
per_request = mode != 'keep'
noreply_delete = mode == 'set-delete-noreply'
mix = mode == 'mix'
import random
# first worker id: a load spread over several pods runs worker w alone in its pod
wbase = int(sys.argv[8]) if len(sys.argv) > 8 else 0
# the key space of one worker in the mix mode
nkeys = int(sys.argv[9]) if len(sys.argv) > 9 else 5000
stop = '/tmp/lw-stop-' + name

def us():
    return time.time_ns() // 1000

def mus():
    return time.monotonic_ns() // 1000

# Name resolution like a client resolver cache: the writer resolves its target
# in the BACKGROUND every RESOLVE_EVERY seconds and, at once (at most every
# RESOLVE_GAP seconds), after any request that failed on the connection; a
# request connects to the LAST GOOD address and never waits on a lookup. The
# first address is resolved before any request (no address: the writer exits and
# says so in the address file). Every change of the address is counted and kept.
RESOLVE_EVERY = 2.0
RESOLVE_GAP = 0.25
addr_file = '/tmp/lw-%s-addr-%d.txt' % (name, wbase)
rs_lock = threading.Lock()
rs_kick = threading.Event()
rs = {'ip': None, 'first': None, 'changes': 0, 'lookups': 0, 'failed': 0, 'hist': [], 'last_err': ''}

def save_addr():
    with rs_lock:
        lines = ['ADDR host=%s first=%s last=%s changes=%d lookups=%d failed=%d%s' % (host, rs['first'], rs['ip'], rs['changes'], rs['lookups'], rs['failed'], (' last_error=' + rs['last_err']) if rs['last_err'] else '')]
        lines += rs['hist']
    with open(addr_file + '.tmp', 'w') as f:
        f.write('\\n'.join(lines) + '\\n')
    os.replace(addr_file + '.tmp', addr_file)

def lookup():
    try:
        ip = socket.gethostbyname(host)
    except Exception as e:
        with rs_lock:
            rs['lookups'] += 1
            rs['failed'] += 1
            rs['last_err'] = type(e).__name__
        return False
    with rs_lock:
        rs['lookups'] += 1
        if rs['ip'] != ip:
            if rs['ip'] is not None:
                rs['changes'] += 1
            else:
                rs['first'] = ip
            rs['hist'].append('%d %s' % (us(), ip))
            rs['ip'] = ip
    save_addr()
    return True

def resolver():
    while not os.path.exists(stop):
        rs_kick.wait(RESOLVE_EVERY)
        rs_kick.clear()
        lookup()
        time.sleep(RESOLVE_GAP)
    save_addr()

def current_ip():
    with rs_lock:
        return rs['ip']

# Send record of this process (E2E perf-compare), in 30 s buckets of the wall clock: per bucket
# [requests sent, schedule lag sum (us), schedule lag max (us), slots skipped, peak requests in flight].
# The schedule lag of a request is how long after its planned send time it was sent; a slot is skipped
# when the writer was so late that the next planned time had already passed (the plan restarts from now).
# Written to /tmp/lw-<name>-sched-<first worker>.json at the end (a file that is missing is no data,
# never a zero).
SCHED_BUCKET = 30
sd_lock = threading.Lock()
sd = {}
inflight = [0]

def sd_rec(b):
    r = sd.get(b)
    if r is None:
        r = sd[b] = [0, 0, 0, 0, 0]
    return r

def sched_begin(t0, lag_us):
    with sd_lock:
        inflight[0] += 1
        r = sd_rec(t0 // 1000000 // SCHED_BUCKET)
        r[0] += 1
        r[1] += lag_us
        if lag_us > r[2]:
            r[2] = lag_us
        if inflight[0] > r[4]:
            r[4] = inflight[0]

def sched_end():
    with sd_lock:
        inflight[0] -= 1

def sched_skip(t, n):
    with sd_lock:
        sd_rec(t // 1000000 // SCHED_BUCKET)[3] += n

def save_sched():
    with sd_lock:
        body = '{' + ','.join('\"%d\":%s' % (b, r) for b, r in sorted(sd.items())) + '}'
    p = '/tmp/lw-%s-sched-%d.json' % (name, wbase)
    with open(p + '.tmp', 'w') as f:
        f.write('{\"bucket_s\":%d,\"rate_per_worker\":%s,\"workers\":%d,\"buckets\":%s}\\n' % (SCHED_BUCKET, rate, workers, body))
    os.replace(p + '.tmp', p)

def worker(w):
    out = open('/tmp/lw-%s-%d.log' % (name, w), 'w', buffering=1 << 16)
    out.write('START %d %d\\n' % (us(), mus()))
    s = None
    peer = '-'
    buf = b''
    n = 0
    sets = 0
    interval = 1.0 / rate if rate > 0 else 0.0
    nxt = time.monotonic()
    while not os.path.exists(stop):
        n += 1
        op = 'set'
        if mix:
            if sets == 0 or n % 4 == 1:
                idx = sets % nkeys
                sets += 1
            else:
                op = 'get'
                idx = random.randrange(min(sets, nkeys))
            k = '%s_%d_%d' % (prefix, w, idx)
            size = 6000 if idx % 10 == 0 else 100
            v = 'x' * size
            lv = ('s%d' % size) if op == 'set' else 'g%d' % size
        else:
            k = '%s_%d_%d' % (prefix, w, n)
            v = 'v%s-%d-%d' % (prefix, w, n)
            lv = v
        t0 = us()
        m0 = mus()
        sched_begin(t0, int(max(0.0, time.monotonic() - nxt) * 1000000) if interval > 0 else 0)
        broken = False
        rd = 0
        cd = 0
        lport = 0
        # Tc (plan A7, 2026-10-26): one deadline for the whole request, from
        # its start (connect included) to the reply; a write waiting for a
        # master (W, up to 20 s) is a delay, not an error
        deadline = time.monotonic() + 30.0
        def left():
            d = deadline - time.monotonic()
            if d <= 0:
                raise socket.timeout('Tc')
            return d
        try:
            if s is None:
                ip = current_ip()
                c0 = mus()
                try:
                    s = socket.create_connection((ip, port), timeout=left())
                finally:
                    cd = mus() - c0
                lport = s.getsockname()[1]
                peer = ip
                buf = b''
            s.settimeout(left())
            if op == 'get':
                s.sendall(('get %s\\r\\n' % k).encode())
            else:
                s.sendall(('set %s 0 0 %d\\r\\n%s\\r\\n' % (k, len(v), v)).encode())
            while True:
                if op == 'get' and buf.startswith(b'VALUE'):
                    if buf.endswith(b'END\\r\\n'):
                        break
                elif b'\\r\\n' in buf:
                    break
                s.settimeout(left())
                d = s.recv(65536)
                if not d:
                    raise ConnectionError('EOF')
                buf += d
            if op == 'get' and buf.startswith(b'VALUE'):
                reply = 'HIT'
                buf = b''
            else:
                line, buf = buf.split(b'\\r\\n', 1)
                reply = line.decode(errors='replace').strip().replace(' ', '_') or 'EMPTY'
                if op == 'get' and reply == 'END':
                    reply = 'MISS'
            if noreply_delete and reply == 'STORED':
                s.sendall(('delete %s noreply\\r\\n' % k).encode())
        except socket.timeout:
            reply = 'TIMEOUT'
            broken = True
        except Exception as e:
            reply = 'CONNERR:' + type(e).__name__ + (':%s' % e.errno if getattr(e, 'errno', None) else '')
            broken = True
        t1 = us()
        m1 = mus()
        sched_end()
        out.write('%d %d %s %s %s %d %d %s %d %d %d %d %d\\n' % (w, n, k, lv, reply, t0, t1, peer, m0, m1, rd, cd, lport))
        if broken:
            # a failed request: look the name up again at once (rate-limited), the next
            # request still connects to the last good address
            rs_kick.set()
        if broken or per_request:
            if s is not None:
                try:
                    if not broken:
                        # the server closes first (quit), so TIME_WAIT is on
                        # its side: ~1000 new connections/s from one pod would
                        # otherwise run out of local ports in under a minute
                        # (EADDRNOTAVAIL, local kind 2026-10-28)
                        s.settimeout(2)
                        s.sendall(b'quit\\r\\n')
                        while s.recv(4096):
                            pass
                except Exception:
                    pass
                try:
                    s.close()
                except Exception:
                    pass
            s = None
            peer = '-'
            if broken:
                time.sleep(0.02)
        if interval > 0:
            nxt += interval
            d = nxt - time.monotonic()
            if d > 0:
                time.sleep(d)
            else:
                sched_skip(t1, int(-d / interval))
                nxt = time.monotonic()
    out.write('END %d %d %d\\n' % (n, us(), mus()))
    out.close()

for _ in range(10):
    if lookup():
        break
    time.sleep(1)
if current_ip() is None:
    save_addr()
    sys.exit('the name %s did not resolve' % host)
threading.Thread(target=resolver, daemon=True).start()
ts = [threading.Thread(target=worker, args=(w,)) for w in range(wbase, wbase + workers)]
for t in ts:
    t.start()
for t in ts:
    t.join()
save_sched()
save_addr()
"

/-- The shell command that writes the program to `path` and checks that it parses; prints LW_OK. The harness
    and the unit test run this same string. -/
def loadWriterInstallCmd (path : String) : String :=
  s!"cat > {path} <<'LW_EOF'\n{loadWriterScript}LW_EOF\npython3 -c 'import ast,sys; ast.parse(open(\"{path}\").read())' && echo LW_OK"

/-- Create the load-writer pod (placed like the debug pod: the control-plane
    node on a multi-node cluster) and install the program. Idempotent. `cpuLimit` (a Kubernetes CPU quantity,
    e.g. "2"): the pod's CPU request and limit, so the load generator cannot take more of the node's CPU than
    that (perf-compare's separation of the load generation from flared). -/
def Ctx.ensureLoadWriterPod (c : Ctx) (pod : String) (cpuLimit : Option String := none) : IO (Except String Unit) := do
  let ns := c.cfg.«namespace»
  let sysctl := s!"\"securityContext\":\{\"sysctls\":[\{\"name\":\"net.ipv4.ip_local_port_range\",\"value\":\"{loadWriterPortRange}\"}]}"
  let placement := if c.cfg.multiNode then
      ",\"nodeSelector\":{\"node-role.kubernetes.io/control-plane\":\"\"},\"tolerations\":[{\"key\":\"node-role.kubernetes.io/control-plane\",\"operator\":\"Exists\",\"effect\":\"NoSchedule\"}]"
    else ""
  let resources := match cpuLimit with
    | some l => s!",\"containers\":[\{\"name\":\"{pod}\",\"image\":\"{loadWriterImage}\",\"command\":[\"sleep\",\"86400\"],\"resources\":\{\"requests\":\{\"cpu\":\"{l}\"},\"limits\":\{\"cpu\":\"{l}\"}}}]"
    | none => ""
  let overrides := [s!"--overrides=\{\"spec\":\{{sysctl}{placement}{resources}}}"]
  match ← kubectl (["run", pod, s!"--namespace={ns}", s!"--image={loadWriterImage}", "--restart=Never"] ++ overrides ++
      ["--command", "--", "sleep", "86400"]) with
  | .ok _ => pure ()
  | .error e => if !containsSubstr e "AlreadyExists" then return .error s!"the load-writer pod could not be created: {e.take 200}"
  if !(← kubectlWaitReady s!"pod/{pod}" ns 180) then return .error "the load-writer pod did not become Ready"
  -- the range the pod really has (a pod made by an earlier run, or a kubelet that does not apply the sysctl,
  -- would leave the default and bring the TIME_WAIT reuse back: refuse rather than measure that)
  match ← kubectl ["exec", pod, "-n", ns, "--", "cat", "/proc/sys/net/ipv4/ip_local_port_range"] with
  | .ok o =>
    let got := String.intercalate " " ((o.trim.splitOn "\t").flatMap (·.splitOn " ") |>.filter (!·.isEmpty))
    if got != loadWriterPortRange then
      return .error s!"the load-writer pod's ephemeral port range is '{got}', not '{loadWriterPortRange}' (the sysctl was not applied)"
    c.event s!"load-writer pod {pod}: ephemeral port range {got}"
  | .error e => return .error s!"the load-writer pod's port range could not be read: {e.take 200}"
  match ← kubectl ["exec", pod, "-n", ns, "--", "sh", "-c", loadWriterInstallCmd "/tmp/lw.py"] with
  | .ok o => if containsSubstr o "LW_OK" then return .ok () else return .error s!"the writer program did not install: {o.take 200}"
  | .error e => return .error s!"the writer program did not install: {e.take 200}"

/-- `pods` writer pods (a spread load needs one per writer). -/
def Ctx.ensureLoadWriter (c : Ctx) (pods : Nat := 1) (cpuLimit : Option String := none) : IO (Except String Unit) := do
  for i in [0:pods] do
    match ← c.ensureLoadWriterPod (loadWriterPodN c i) cpuLimit with
    | .error e => return .error e
    | .ok () => pure ()
  return .ok ()

/-- Whether `host` resolves from writer pod `pod` (an IP literal does), looked up with a few tries: a load
    whose target does not resolve fails its setup (the writer resolves it again itself, in the background). -/
def Ctx.resolveForWriter (c : Ctx) (pod host : String) : IO (Except String String) := do
  let mut last := "no answer"
  for _ in [0:5] do
    match ← kubectl ["exec", pod, "-n", c.cfg.«namespace», "--", "python3", "-c",
        "import socket,sys; print(socket.gethostbyname(sys.argv[1]))", host] with
    | .ok o =>
      let ip := o.trim
      if !ip.isEmpty && !containsSubstr ip " " then return .ok ip
      last := s!"unexpected output '{ip.take 80}'"
    | .error e => last := e
    IO.sleep 1000
  return .error last

/-- Start `workers` writers against `host` (a DNS name, which each writer looks up in the background every
    2 s and after a failed connect, connecting to the last good address; an IP) at `rate` requests/s each. `perRequest` (default): a new
    connection per request, closed after its reply (the clients' model, user
    decision 2026-10-28); false: one kept-open connection per writer.
    `noreplyDelete`: per-request, and each STORED key is then deleted with
    `noreply` (its record is the set's; the key is gone afterwards, so such a
    load is never checked for missing writes). -/
def Ctx.startLoad (c : Ctx) (name host : String) (workers : Nat) (rate : Nat) (perRequest : Bool := true)
    (noreplyDelete : Bool := false) (spread : Bool := false) (mix : Bool := false) (perPod : Nat := 1)
    (keys : Nat := 5000) : IO Bool := do
  let ns ← IO.monoNanosNow
  let pfx := s!"lw{name}{(← epochNow)}{ns % 1000000}"
  let mode := if mix then "mix" else if noreplyDelete then "set-delete-noreply" else if perRequest then "per-request" else "keep"
  -- one process per pod: a spread load runs worker w alone (`wbase` w) in its pod
  -- (`perPod` workers share a pod: their ids are contiguous, one process per pod)
  let groups : List (Nat × Nat × Nat) :=
    if spread then
      let place := loadPlacement name workers true perPod
      (place.map (·.2)).eraseDups.map fun i =>
        let ws := (place.filter (·.2 == i)).map (·.1)
        (i, ws.head!, ws.length)
    else [(0, 0, workers)]
  for (i, wbase, n) in groups do
    -- a name that does not resolve fails the setup; the writer then keeps resolving it in the background
    -- like a client's resolver cache (every 2 s and after a failed connect) and connects to the last good
    -- address, so a request never waits on a lookup (a per-request lookup measured the cluster DNS's UDP
    -- retries, 2.5 s / 5 s, not the switch) and an address that goes away is replaced
    match ← c.resolveForWriter (loadWriterPodN c i) host with
      | .ok _ => pure ()
      | .error e => c.event s!"load {name} could not start in pod {loadWriterPodN c i}: {host} did not resolve ({e.take 200})"; return false
    let cmd := s!"rm -f /tmp/lw-stop-{name} /tmp/lw-{name}-{wbase}.log /tmp/lw-{name}-addr-{wbase}.txt; nohup python3 /tmp/lw.py {name} {host} {c.cfg.flarePort} {n} {pfx} {rate} {mode} {wbase} {keys} >/tmp/lw-{name}-{wbase}.out 2>&1 &"
    let cmd := if spread then cmd else s!"rm -f /tmp/lw-{name}-*.log /tmp/lw-{name}-addr-*.txt; " ++ cmd
    match ← kubectl ["exec", loadWriterPodN c i, "-n", c.cfg.«namespace», "--", "sh", "-c", cmd] with
    | .ok _ => pure ()
    | .error e => c.event s!"load {name} could not start in pod {loadWriterPodN c i}: {e.take 200}"; return false
  c.event s!"load {name}: {workers} writer(s) x {rate}/s against {host} (resolved in the background, last good address used), {mode} connections (keys {pfx}_<w>_<n>){if spread then s!"; spread over {groups.length} writer pod(s), one writer each" else ""}"
  return true

/-- The kernel's TCP counters that tell a dropped SYN from a slow server (the pod's own network
    namespace): an accept queue that overflowed (`ListenOverflows`, `ListenDrops`, `TCPReqQFullDrop`), a
    SYN sent again (`TCPSynRetrans`), segments sent again (`RetransSegs`), timeouts. -/
def tcpCounterNames : List String :=
  ["ListenOverflows", "ListenDrops", "TCPReqQFullDrop", "TCPBacklogDrop", "TCPSynRetrans", "TCPTimeouts",
   "RetransSegs", "AttemptFails", "EstabResets", "OutRsts"]

/-- One pod's counters (`none`: the pod has no `sh`/`awk`, or is gone). -/
def Ctx.tcpCounters (c : Ctx) (pod : String) : IO (Option (List (String × Nat))) := do
  let awk := fun (tag file : String) =>
    s!"awk '/^{tag}:/\{if(!h)\{for(i=2;i<=NF;i++)n[i]=$i;h=1}else for(i=2;i<=NF;i++)print n[i], $i}' {file}"
  match ← kubectl ["exec", pod, "-n", c.cfg.«namespace», "--", "sh", "-c", s!"{awk "TcpExt" "/proc/net/netstat"}; {awk "Tcp" "/proc/net/snmp"}"] with
  | .error _ => return none
  | .ok o =>
    let rows := (o.splitOn "\n").filterMap fun l =>
      match (l.trim.splitOn " ").filter (!·.isEmpty) with
      | [k, v] => if tcpCounterNames.contains k then v.toNat?.map (k, ·) else none
      | _ => none
    return if rows.isEmpty then none else some rows

/-- The counters of the load-writer pod and of the given pods, for `Ctx.reportTcpCounters`. -/
def Ctx.snapTcpCounters (c : Ctx) (pods : List String) (writers : Nat := 1) :
    IO (List (String × Option (List (String × Nat)))) := do
  let mut r := []
  for p in (List.range writers).map (loadWriterPodN c) ++ pods do
    r := r ++ [(p, ← c.tcpCounters p)]
  return r

/-- What changed between two snapshots, one event line per pod (a pod absent from either, or whose counters
    went down, was replaced: its line says so). -/
def Ctx.reportTcpCounters (c : Ctx) (what : String) (before after : List (String × Option (List (String × Nat)))) : IO Unit := do
  for (p, a?) in after do
    let b? := (before.lookup p).bind id
    match b?, a? with
    | some b, some a =>
      let reset := a.any fun (k, v) => v < (b.lookup k).getD 0
      let d := a.filterMap fun (k, v) => let x := v - (b.lookup k).getD 0; if x > 0 then some s!"{k} +{x}" else none
      c.event s!"tcp counters ({what}) {p}: {if reset then "counters went down (pod restarted); " else ""}{if d.isEmpty then "no change" else String.intercalate ", " d}"
    | none, some _ => c.event s!"tcp counters ({what}) {p}: no earlier snapshot (new pod)"
    | _, none => c.event s!"tcp counters ({what}) {p}: not readable (pod gone, or no sh/awk)"

/-- The kind nodes' conntrack counters that tell a lost SYN in the node's NAT from the load itself:
    `insert_failed` (a new entry that raced or collided) and `drop` (an entry that could not be made),
    summed over the CPUs of `/proc/net/stat/nf_conntrack` (hex columns) read through `docker exec`. -/
def Ctx.conntrackSnap (_c : Ctx) : IO (List (String × Except String (Nat × Nat))) := do
  let hex := fun (t : String) => t.foldl (fun n ch =>
    n * 16 + (if ch.isDigit then ch.toNat - '0'.toNat else if ch ≥ 'a' && ch ≤ 'f' then ch.toNat - 'a'.toNat + 10 else 0)) 0
  let mut r := []
  for node in ← kindNodes do
    match ← hostCmd "docker" ["exec", node, "cat", "/proc/net/stat/nf_conntrack"] with
    | .error e => r := r ++ [(node, .error s!"docker exec: {e.take 120}")]
    | .ok o =>
      let rows := (o.splitOn "\n").filter (!·.trim.isEmpty) |>.map fun l => (l.trim.splitOn " ").filter (!·.isEmpty)
      match rows with
      | hdr :: cpus =>
        match hdr.idxOf? "insert_failed", hdr.idxOf? "drop" with
        | some fi, some di =>
          let sum := fun (i : Nat) => cpus.foldl (fun n row => n + (row.getD i "0" |> hex)) 0
          r := r ++ [(node, .ok (sum fi, sum di))]
        | _, _ => r := r ++ [(node, .error s!"no insert_failed/drop column in: {(o.take 100).replace "\n" "|"}")]
      | [] => r := r ++ [(node, .error "empty")]
  return r

/-- The change in the nodes' conntrack `insert_failed` / `drop` between two snapshots, one line per node (or
    that the counters are not readable). -/
def Ctx.reportConntrack (c : Ctx) (what : String) (before after : List (String × Except String (Nat × Nat))) : IO Unit := do
  if after.isEmpty then c.event s!"conntrack ({what}): no kind node found, counters not readable"
  for (node, a?) in after do
    match before.lookup node, a? with
    | some (.ok (bi, bd)), .ok (ai, ad) =>
      c.event s!"conntrack ({what}) {node}: insert_failed +{ai - bi}, drop +{ad - bd}"
    | _, .error e => c.event s!"conntrack ({what}) {node}: not readable ({e})"
    | _, _ => c.event s!"conntrack ({what}) {node}: not readable (no earlier snapshot)"

/-- The EndpointSlices of the cluster's Services (address, pod, ready / serving / terminating), one event
    line each: which pod a ClusterIP's endpoint was when the operation began and ended. -/
def Ctx.logEndpointSlices (c : Ctx) (what : String) : IO Unit := do
  let jp := "{range .items[*]}{.metadata.name}{\"\\t\"}{range .endpoints[*]}{.addresses[0]}{\"=\"}{.targetRef.name}{\" r=\"}{.conditions.ready}{\" s=\"}{.conditions.serving}{\" t=\"}{.conditions.terminating}{\"; \"}{end}{\"\\n\"}{end}"
  match ← kubectl ["get", "endpointslices", "-n", c.cfg.«namespace», "-o", s!"jsonpath={jp}"] with
  | .ok o => for l in (o.splitOn "\n").filter (!·.trim.isEmpty) do c.event s!"endpointslice ({what}) {l.trim}"
  | .error e => c.event s!"endpointslice ({what}): not readable ({e.take 120})"

structure LoadRec where
  w : Nat
  n : Nat
  key : String
  value : String
  reply : String
  /-- send and reply time, wall clock (µs since the epoch): alignment with the timeline -/
  t0 : Nat
  t1 : Nat
  peer : String
  /-- send and reply time, monotonic clock (µs): latency and stalls -/
  m0 : Nat
  m1 : Nat
  /-- the name lookup's and the TCP connect's duration (µs) and the local port (0: no connection made);
      a slow request's wait is `rd + cd` before the reply wait -/
  rd : Nat := 0
  cd : Nat := 0
  lport : Nat := 0
  deriving Repr

def parseLoadLine (l : String) : Option LoadRec :=
  match (l.trim.splitOn " ").filter (!·.isEmpty) with
  | [w, n, k, v, r, t0, t1, p, m0, m1] =>
    match w.toNat?, n.toNat?, t0.toNat?, t1.toNat?, m0.toNat?, m1.toNat? with
    | some w, some n, some t0, some t1, some m0, some m1 => some { w, n, key := k, value := v, reply := r, t0, t1, peer := p, m0, m1 }
    | _, _, _, _, _, _ => none
  | [w, n, k, v, r, t0, t1, p, m0, m1, rd, cd, lp] =>
    match w.toNat?, n.toNat?, t0.toNat?, t1.toNat?, m0.toNat?, m1.toNat?, rd.toNat?, cd.toNat?, lp.toNat? with
    | some w, some n, some t0, some t1, some m0, some m1, some rd, some cd, some lport =>
      some { w, n, key := k, value := v, reply := r, t0, t1, peer := p, m0, m1, rd, cd, lport }
    | _, _, _, _, _, _, _, _, _ => none
  | _ => none

/-- One worker's measurement window (monotonic µs): from its START line to its END line. -/
structure LoadWindow where
  w : Nat
  startMono : Nat
  stopMono : Nat
  deriving Repr

/-- One worker's log: `START wall mono`, records with the sequence 1..N, `END N wall mono`. -/
def parseLoadLog (w : Nat) (out : String) : Except String (List LoadRec × LoadWindow) := do
  let ls := (out.splitOn "\n").filter (!·.trim.isEmpty)
  let some first := ls.head? | throw "the log is empty"
  let some last := ls.getLast? | throw "the log is empty"
  let startMono ← match (first.trim.splitOn " ").filter (!·.isEmpty) with
    | ["START", _, m] => match m.toNat? with | some x => pure x | none => throw s!"a bad START marker: {first.take 40}"
    | _ => throw "no START marker"
  let (nEnd, stopMono) ← match (last.trim.splitOn " ").filter (!·.isEmpty) with
    | ["END", n, _, m] => match n.toNat?, m.toNat? with
      | some n, some m => pure (n, m)
      | _, _ => throw s!"a bad END marker: {last.take 40}"
    | _ => throw "no END marker (the worker was not confirmed stopped)"
  let mut rs : List LoadRec := []
  let mut i := 0
  for l in (ls.drop 1).dropLast do
    i := i + 1
    match parseLoadLine l with
    | some r =>
      if r.n != i then throw s!"line {i} carries sequence {r.n} (a gap, repeat or reorder)"
      rs := r :: rs
    | none => throw s!"line {i} does not parse: {l.take 80}"
  if nEnd != i then throw s!"the END marker says {nEnd} records, the log has {i}"
  return (rs.reverse, { w, startMono, stopMono })

/-- A stopped load: every request and each connection's window. -/
structure LoadResult where
  recs : List LoadRec
  windows : List LoadWindow

/-- Stop a load and read every worker's log (bounded wait for the markers).
    `none` = a log is missing or rejected (the measurement is UNOBSERVABLE). Per writer pod, one event line
    with the connections it opened and its rate: what each source address carried. -/
def Ctx.stopLoad (c : Ctx) (name : String) (workers : Nat) (spread : Bool := false) (perPod : Nat := 1) : IO (Option LoadResult) := do
  let ns := c.cfg.«namespace»
  let place := loadPlacement name workers spread perPod
  let podIdx := (place.map (·.2)).eraseDups
  for i in podIdx do
    discard <| kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c", s!"touch /tmp/lw-stop-{name}"]
  for i in podIdx do
    let want := (place.filter (·.2 == i)).length
    let mut ended := false
    for _ in [0:30] do
      if !ended then
        match ← kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c", s!"for f in /tmp/lw-{name}-*.log; do tail -n 1 $f; done"] with
        | .ok o =>
          let ends := ((o.splitOn "\n").filter (·.startsWith "END ")).length
          if ends == want then ended := true else IO.sleep 1000
        | .error _ => IO.sleep 1000
    if !ended then c.event s!"load {name}: not every worker of pod {loadWriterPodN c i} wrote its END marker within 30 s"
  let mut all : List LoadRec := []
  let mut wins : List LoadWindow := []
  for (w, i) in place do
    match ← kubectlLong 180 ["exec", loadWriterPodN c i, "-n", ns, "--", "cat", s!"/tmp/lw-{name}-{w}.log"] with
    | .error e => c.event s!"load {name} worker {w}: the log cannot be read ({e.take 120})"; return none
    | .ok out =>
      match parseLoadLog w out with
      | .error why => c.event s!"load {name} worker {w}: log REJECTED as unobserved — {why}"; return none
      | .ok (rs, win) =>
        -- the raw log as the artifact, in one write (10^5 lines: no per-line append)
        if let some d ← c.dir then IO.FS.writeFile s!"{d}/load-{name}-{w}.txt" out
        all := all ++ rs
        wins := wins ++ [win]
  for i in podIdx do
    -- the writer's address history: how often the name's address changed during the load
    match ← kubectl ["exec", loadWriterPodN c i, "-n", ns, "--", "sh", "-c", s!"for f in /tmp/lw-{name}-addr-*.txt; do cat $f; done"] with
    | .ok o =>
      if let some d ← c.dir then IO.FS.writeFile s!"{d}/addr-{name}-pod{i}.txt" o
      for l in (o.splitOn "\n").filter (·.startsWith "ADDR ") do
        c.event s!"load {name} writer pod {loadWriterPodN c i}: address changes: {l.drop 5}"
    | .error e => c.event s!"load {name} writer pod {loadWriterPodN c i}: the address history cannot be read ({e.take 120})"
  for i in podIdx do
    let ws := (place.filter (·.2 == i)).map (·.1)
    let rs := all.filter (ws.contains ·.w)
    let span := ((wins.filter (ws.contains ·.w)).map fun win => win.stopMono - win.startMono).max?.getD 0
    let conns := (rs.filter (·.lport != 0)).length
    c.event s!"load {name} writer pod {loadWriterPodN c i} (workers {ws}): {rs.length} requests, {conns} connections = {if span == 0 then 0 else conns * 1000000 / span}/s over {span / 1000000} s from this source address"
  return some { recs := all, windows := wins }

/-- STORED (a set), HIT / MISS (a get of the mix mode: a miss is a reply, not an error) -/
def LoadRec.ack (r : LoadRec) : Bool := r.reply == "STORED" || r.reply == "HIT" || r.reply == "MISS"

/-- The acknowledged requests as the harness's write records (for `missingAcks`). -/
def LoadRec.toWrite (r : LoadRec) : WriteRec :=
  { n := r.n, t := r.t1 / 1000000, ip := r.peer, key := r.key, value := r.value, reply := r.reply, t0 := r.t0 / 1000000 }

/-- `p`-th percentile (0..100) of a list of microseconds, in microseconds. -/
def percentileUs (xs : List Nat) (p : Nat) : Nat :=
  let a := xs.toArray.qsort (· < ·)
  if a.isEmpty then 0 else
  let i := min (a.size - 1) ((p * a.size + 99) / 100 - (if p == 0 then 0 else 1))
  a[i]!

/-- What one load saw. Definitions:
    - latency: reply time − send time of each request, monotonic clock;
    - stall: per connection, the longest time with no acknowledgement, from
      the window START to the first ack, between consecutive acks, and from
      the last ack to the window END (a connection that never got an ack
      stalls for its whole window);
    - sendRate: requests sent per second over the windows (requests ÷
      the longest window); throughput: acknowledgements per second over the
      same span. The writer is closed-loop (one request per connection at a
      time), so both drop while replies are slow or connections fail;
    - minPerSecond: the fewest requests sent in any whole second of the window. -/
structure LoadStats where
  total : Nat
  acked : Nat
  errors : Nat
  errorKinds : List (String × Nat)
  firstErrorUs : Option Nat
  lastErrorUs : Option Nat
  p50Us : Nat
  p95Us : Nat
  p99Us : Nat
  /-- requests that waited longer than 100 ms (the target per request) and
      longer than 2 s (the failure threshold), every request counted:
      an acknowledged one and an error alike -/
  over100Ms : Nat
  over2s : Nat
  maxUs : Nat
  maxStallUs : Nat
  sendRate : Nat
  throughput : Nat
  minPerSecond : Nat
  /-- connections opened (requests that got as far as a local port) and per second over the same span as
      `sendRate`; the span itself (µs) -/
  connections : Nat := 0
  connRate : Nat := 0
  spanUs : Nat := 0
  deriving Repr

def loadStats (res : LoadResult) : LoadStats := Id.run do
  let rs := res.recs
  let errs := rs.filter (!·.ack)
  let mut kinds : List (String × Nat) := []
  for r in errs do
    let k := (r.reply.splitOn ":").headD r.reply
    kinds := match kinds.lookup k with
      | some n => (k, n + 1) :: kinds.filter (·.1 != k)
      | none => (k, 1) :: kinds
  let lat := rs.map fun r => r.m1 - r.m0
  let mut stall := 0
  for win in res.windows do
    let acks := (rs.filter fun r => r.w == win.w && r.ack).map (·.m1)
    let mut prev := win.startMono
    for t in acks do
      stall := max stall (t - prev)
      prev := t
    stall := max stall (win.stopMono - prev)
  let spanUs := (res.windows.map fun win => win.stopMono - win.startMono).max?.getD 0
  let rate := fun (n : Nat) => if spanUs == 0 then 0 else n * 1000000 / spanUs
  -- requests sent per whole second of the window (monotonic)
  let start := (res.windows.map (·.startMono)).min?.getD 0
  let stop := (res.windows.map (·.stopMono)).max?.getD 0
  let secs : Std.HashMap Nat Nat := rs.foldl (fun m r => m.insert ((r.m0 - start) / 1000000) ((m.getD ((r.m0 - start) / 1000000) 0) + 1)) {}
  let whole := (stop - start) / 1000000
  let perSec := (List.range whole).map fun i => secs.getD i 0
  let errT := errs.map (·.t0)
  return { total := rs.length, acked := (rs.filter (·.ack)).length, errors := errs.length, errorKinds := kinds,
           firstErrorUs := errT.min?, lastErrorUs := errT.max?,
           p50Us := percentileUs lat 50, p95Us := percentileUs lat 95, p99Us := percentileUs lat 99,
           over100Ms := (lat.filter (· > 100000)).length, over2s := (lat.filter (· > 2000000)).length, maxUs := lat.max?.getD 0, maxStallUs := stall,
           sendRate := rate rs.length, throughput := rate (rs.filter (·.ack)).length, minPerSecond := perSec.min?.getD 0,
           connections := (rs.filter (·.lport != 0)).length, connRate := rate (rs.filter (·.lport != 0)).length, spanUs := spanUs }

def LoadStats.summary (name : String) (s : LoadStats) : String :=
  let ms := fun (us : Nat) => s!"{us / 1000}.{(us % 1000) / 100} ms"
  let win := match s.firstErrorUs, s.lastErrorUs with
    | some a, some b => s!" over {ms (b - a)} ({a / 1000}..{b / 1000} ms epoch)"
    | _, _ => ""
  s!"load {name}: {s.total} requests (sent {s.sendRate}/s, acknowledged {s.throughput}/s, fewest sent in one second {s.minPerSecond}; {s.connections} connections = {s.connRate}/s over {s.spanUs / 1000000} s from this pod), {s.acked} acknowledged, {s.errors} errors {s.errorKinds}{win}; latency p50 {ms s.p50Us}, p95 {ms s.p95Us}, p99 {ms s.p99Us}, max {ms s.maxUs}, over 100 ms {s.over100Ms}, over 2 s {s.over2s}; longest time without an ack (window start to end) {ms s.maxStallUs}"

/-- The client-latency verdict (decision 2026-12-11, S1): a request that waited
    longer than `limitUs` (2 s) fails the test, whatever it was waiting for;
    the 100 ms target is reported (count, p95, p99, max), not failed. -/
def LoadStats.latencyViolation (s : LoadStats) (name : String) (limitUs : Nat := 2000000) : Option String :=
  if s.maxUs > limitUs then
    some s!"{name}: a request waited {s.maxUs / 1000} ms (limit {limitUs / 1000} ms; {s.over2s} request(s) over 2 s)"
  else none

/-- A request that was in flight while a master-absent window of a handover
    was open (wall clock µs; `marginUs` widens each span for the clocks of the
    operator, the load pod and the host). -/
def LoadRec.inWindow (r : LoadRec) (spans : List (Nat × Nat)) (marginUs : Nat) : Bool :=
  spans.any fun (a, b) => r.t0 ≤ b + marginUs && r.t1 + marginUs ≥ a

/-- The requests apart: `(outside every window, in a window)`. The window's
    wait is the handover-window issue's; everything outside it is this
    issue's, and the two are judged and reported separately. -/
def splitByWindows (res : LoadResult) (spans : List (Nat × Nat)) (marginUs : Nat := 1000000) :
    LoadResult × LoadResult :=
  let inW := res.recs.filter (·.inWindow spans marginUs)
  let out := res.recs.filter (fun r => !r.inWindow spans marginUs)
  ({ res with recs := out }, { res with recs := inW })

/-- The one approved class of requests whose wait is not held to the 2 s
    ceiling, because the scenario already has an explicit, bounded
    allowance for the error itself: an ERROR reply of a named kind (the same
    kinds the scenario's `ErrorBound` tolerates, or any kind for the lease
    takeover whose operator is away on purpose). An acknowledged request is
    never exempt, whatever it waited for. The exemption is named by the
    caller (`label`) and reported with the count and the longest wait. -/
structure LatencyExemption where
  label : String
  kinds : List String := []
  anyError : Bool := false

def LatencyExemption.covers (e : LatencyExemption) (r : LoadRec) : Bool :=
  !r.ack && (e.anyError || e.kinds.any fun k => containsSubstr ((r.reply.splitOn ":").headD r.reply) k)

/-- The requests apart: `(held to the ceiling, exempt errors)`. -/
def splitLatencyExempt (res : LoadResult) (ex : Option LatencyExemption) : LoadResult × List LoadRec :=
  match ex with
  | none => (res, [])
  | some e => ({ res with recs := res.recs.filter (!e.covers ·) }, res.recs.filter e.covers)

/-- The time of day (UTC, `HH:MM:SS.mmm`) of a wall-clock time in µs since the
    epoch: the writers' send times line up with the operator's logged lines. -/
def wallClockUtc (us : Nat) : String :=
  let pad := fun (w n : Nat) => let t := toString n; "".pushn '0' (w - t.length) ++ t
  let secs := us / 1000000
  s!"{pad 2 (secs / 3600 % 24)}:{pad 2 (secs / 60 % 60)}:{pad 2 (secs % 60)}.{pad 3 (us % 1000000 / 1000)}"

/-- The (up to) three slowest requests of `rs` when any waited over 100 ms,
    slowest first: what the next run needs to place a long wait on the
    timeline (outside or inside a master-absent window). -/
def slowestRecs (rs : List LoadRec) : List LoadRec :=
  if rs.any (fun r => r.m1 - r.m0 > 100000) then
    ((rs.toArray.qsort fun a b => a.m1 - a.m0 > b.m1 - b.m0).toList).take 3
  else []

/-- One report line of a load's latency: the 100 ms target (count), p95, p99,
    max and the 2 s ceiling (count), and the requests left out by an
    approved exemption (count, longest wait). -/
def LoadStats.latencyLine (name : String) (s : LoadStats) (exempt : List LoadRec := []) (why : String := "")
    (slow : List LoadRec := []) : String :=
  let ms := fun (us : Nat) => s!"{us / 1000}.{(us % 1000) / 100} ms"
  let ex := if exempt.isEmpty then "" else
    s!"; left out as {why}: {exempt.length} error request(s), longest {ms ((exempt.map fun r => r.m1 - r.m0).foldl max 0)}"
  let sl := if slow.isEmpty then "" else
    s!"; slowest [{String.intercalate ", " (slow.map fun r => s!"{ms (r.m1 - r.m0)} sent {wallClockUtc r.t0} UTC w{r.w} -> {r.peer} {r.reply} (resolve {ms r.rd}, connect {ms r.cd}, local port {r.lport})")}]"
  s!"latency {name}: {s.total} requests, over 100 ms {s.over100Ms}, p95 {ms s.p95Us}, p99 {ms s.p99Us}, max {ms s.maxUs}, over 2 s {s.over2s}{ex}{sl}"

/-- Signed difference `a - b` in ms with one decimal. -/
def signedMs (a b : Nat) : String :=
  let d : Int := (a : Int) - (b : Int)
  let m := d.natAbs
  s!"{if d < 0 then "-" else "+"}{m / 1000}.{(m % 1000) / 100} ms"

/-- Share of requests over 100 ms, in tenths of a percent (the two runs differ in length). -/
def over100PerMille (s : LoadStats) : Nat := if s.total == 0 then 0 else s.over100Ms * 1000 / s.total

/-- The operation minus the steady-state control of the same writers. -/
def latencyIncrement (name : String) (op ctl : LoadStats) : String :=
  let pm := fun (n : Nat) => s!"{n / 10}.{n % 10}%"
  s!"latency increment {name} (operation minus control): p95 {signedMs op.p95Us ctl.p95Us}, p99 {signedMs op.p99Us ctl.p99Us}, max {signedMs op.maxUs ctl.maxUs}; share over 100 ms {pm (over100PerMille op)} vs {pm (over100PerMille ctl)} (control {ctl.total} requests over {ctl.spanUs / 1000000} s at {ctl.connRate} connections/s, max {ctl.maxUs / 1000} ms; operation {op.spanUs / 1000000} s at {op.connRate} connections/s)"

/-- An approved fault-injection class (decision 2026-12-15, option A): its name and the
    ceiling `limitUs` (W = 20 s) that replaces the 2 s one. -/
structure LatencyClass where
  name : String
  limitUs : Nat

/-- The latency verdict of one load: its stats over the requests held to the
    ceiling, the report line, and the violation if any. The ceiling is 2 s; for a
    request of a named fault-injection class it is that class's `limitUs`, and
    every wait over 2 s (the exempt errors' too) is reported with the class name
    (count, max). -/
def latencyJudge (name : String) (res : LoadResult) (ex : Option LatencyExemption := none)
    (cls : Option LatencyClass := none) : LoadStats × String × Option String :=
  let (held, exempt) := splitLatencyExempt res ex
  let st := loadStats held
  let limit := (cls.map (·.limitUs)).getD 2000000
  let over2 := (res.recs.map fun r => r.m1 - r.m0).filter (· > 2000000)
  let clsNote := match cls with
    | none => ""
    | some k => s!"; fault-injection class {k.name}: waits over 2 s reported {over2.length} (max {over2.foldl max 0 / 1000}.{over2.foldl max 0 % 1000 / 100} ms), gated at {k.limitUs / 1000} ms"
  (st, st.latencyLine name exempt (ex.map (·.label) |>.getD "") (slowestRecs held.recs) ++ clsNote, st.latencyViolation name limit)

/-- The error bound of a fault-injection suite whose error replies are left out of its 20 s latency gate
    (decision 2026-12-15, option A: "errors within the existing bounds"; review of 0441c02c, P1): every error
    reply must be of an allowed kind, wait no longer than that kind's bound, and be sent inside the fault
    window (from the injection to the end of the scenario, wall-clock µs). The count is bounded by the
    window (the writers' rate times its length) and reported. -/
structure FaultErrorRule where
  /-- allowed reply kinds (substring of the reply's first token) with the longest wait (µs) of each -/
  caps : List (String × Nat)
  fromUs : Nat
  toUs : Nat

/-- The error kinds of the switch suites' cut scenarios and their waits:
    - `no_partition_available`: the write waited W = 20 s for a master and was refused (+1 s for the reply);
    - `CONNERR`: the connect was refused (no listener on the address), an immediate failure: 2 s;
    - `TIMEOUT`: the client's connect/reply deadline ran out against an address the cut black-holes; the writer's
      deadline is the client timeout Tc = 30 s (decision 2026-10-26), no server-side wait (+1 s). -/
def cutScenarioErrorCaps : List (String × Nat) :=
  [("no_partition_available", 21000000), ("CONNERR", 2000000), ("TIMEOUT", 31000000)]

private def errKindOf (r : LoadRec) : String := (r.reply.splitOn ":").headD r.reply

/-- The error replies of a load against a fault rule: none when within it, else the first breach. -/
def faultErrorViolation (rule : FaultErrorRule) (res : LoadResult) : Option String :=
  let errs := res.recs.filter (!·.ack)
  let capOf := fun (r : LoadRec) => (rule.caps.find? fun (k, _) => containsSubstr (errKindOf r) k).map (·.2)
  match errs.find? (fun r => (capOf r).isNone) with
  | some r => some s!"error kind {errKindOf r} (sent {wallClockUtc r.t0}) outside the allowed {rule.caps.map (·.1)}"
  | none =>
    match errs.find? (fun r => (capOf r).any (r.m1 - r.m0 > ·)) with
    | some r => some s!"error {errKindOf r} (sent {wallClockUtc r.t0}) waited {(r.m1 - r.m0) / 1000} ms, beyond its bound {((capOf r).getD 0) / 1000} ms"
    | none =>
      match errs.find? (fun r => r.t0 < rule.fromUs || r.t0 > rule.toUs) with
      | some r => some s!"error {errKindOf r} sent {wallClockUtc r.t0}, outside the fault window {wallClockUtc rule.fromUs} .. {wallClockUtc rule.toUs}"
      | none => none

/-- One line: the error replies by kind (count, longest wait). -/
def faultErrorLine (name : String) (res : LoadResult) : String :=
  let errs := res.recs.filter (!·.ack)
  let kinds := errs.foldl (fun (acc : List (String × Nat × Nat)) r =>
    let k := errKindOf r; let w := r.m1 - r.m0
    match acc.find? (·.1 == k) with
    | some _ => acc.map fun (k', c, m) => if k' == k then (k', c + 1, max m w) else (k', c, m)
    | none => acc ++ [(k, 1, w)]) []
  s!"fault errors {name}: {errs.length} error reply(ies) " ++
    toString (kinds.map fun (k, c, m) => s!"{k} x{c} longest {m / 1000} ms")

/-- The approved fault-injection class (decision 2026-12-15, option A), the ONE list: a suite whose
    scenario injects a cut, a forced abort / rollback, a save failure, an operator stop (lease takeover)
    or an API stall is not a healthy planned operation. Keyed by the scenario slug (every storage
    variant of it: tmpfs, nfs, zone, ...). Its writers are gated at W = 20 s instead of 2 s (an
    acknowledged request must not wait longer; ACK loss 0 and the error-kind bounds are unchanged) and
    every wait over 2 s is reported on the latency line with the class name. A suite NOT listed here
    keeps the 2 s gate. -/
def faultInjectionSuites : List (String × String) :=
  [ ("abortretry", "S8: the handover is aborted on purpose and retried")
  , ("rollbackloss", "S8b: the rollback map is lost on purpose")
  , ("savefail", "S7: the status save fails on purpose")
  , ("leasetakeover", "S10: the operator is stopped mid-handover and the lease is taken over")
  , ("observefail", "S11: the operator's observation (API) is made to fail")
  , ("abortexhaust", "S9: the master is cut from its replica and the aborts are used up")
  , ("gate", "S5: the master is cut from its replica and deleted")
  , ("rolling-abort-restart", "S12: the master is cut from its successor during the rolling's handover (aborted on purpose) and the operator is restarted")
    -- the handover-window suites (HandoverWindowE2E; `c.test` is `hw-<slug>`, no `s-` prefix)
  , ("hw-sf0-before-fence-report", "S-F0: the operator leader is stopped before fence_report and a second leader takes over")
  , ("hw-sf0-before-seal", "S-F0: the operator leader is stopped after the fence, before the seal, and a second leader takes over")
  , ("hw-sf0-before-v2", "S-F0: the operator leader is stopped after the seal, before V2, and a second leader takes over")
  , ("hw-sf1-flared", "S-F1: the operator leader is stopped mid-handover and a second leader installs its generation on every node")
  , ("hw-sf1b-partial", "S-F1b: the operator leader is stopped mid-handover and a second leader installs on two nodes only")
  , ("hw-sf1c-sealed", "S-F1c: the operator leader is stopped after the successor sealed and a second leader takes over")
  , ("hw-sf2-map", "S-F2: the operator leader is stopped mid-handover; the second leader discards the handover on the successor")
  , ("hw-sf3-configmap", "S-F3: the operator leader is stopped mid-handover; the second leader annotates the node-map ConfigMap")
  , ("hw-sf4-ledger", "S-F4: the operator leader is stopped mid-handover; the second leader bumps the ledger's generation")
  , ("hw-sf6-seal-fail", "S-F6: the leader's own handover is made to fail at the seal (rolled back, handed over again)")
  , ("hw-sf6-promotion-fail", "S-F6: the leader's own handover is made to fail at the promotion gates (rolled back, handed over again)")
  , ("hw-sf7-legacy-old-uid", "S-F7: the old master is replaced by a same-name pod under a legacy ledger entry (no old uid, no rollback map)")
  , ("hw-keeper-stall", "K3: every lease renew of the fence is stalled 11 s by a test seam (an API stall at the edge of expiry)")
  , ("hw-keeper-fail", "K4: every lease renew fails for up to 5.5 s by a test seam, just before the window's fence")
  , ("hw-keeper-cas-takeover", "K7: a foreign lease is taken right after a status write's CAS (test seam): the old holder stops, a new leader takes over mid-handover")
  , ("hw-keeper-lease-deleted", "K8: the Lease is deleted right after a status write's CAS (test seam hold): the old holder stops, no map is sent on its view, a new leader takes over mid-handover")
    -- the continuation seams (NodeOpsSwitch `hc-load-*`)
  , ("hc-load-delayed", "the successor's commit is held 1 s by a test seam")
  , ("hc-load-restart", "the successor's commit is held 10 s and the continued replica's flared is restarted")
  , ("hc-load-dropped", "the promoting full broadcast to the successor is dropped by a test seam and sent again")
  , ("hc-load-expired", "the successor's commit is held 45 s by a test seam until the continuation expires")
    -- a ledger status write inside the window fails once (FLARE_TEST_STATUS_WRITE_FAIL_FILE)
  , ("hc-load-swfail-v2rec-ambiguous", "the `committingReplicas` write that records V2 reaches the API server but is reported failed (test seam)")
  , ("hc-load-swfail-v2rec-unpersisted", "the `committingReplicas` write that records V2 is refused (test seam)")
  , ("hc-load-swfail-promoting-ambiguous", "the `promoting` write that follows the full V2 publish reaches the API server but is reported failed (test seam)")
  , ("hc-load-swfail-promoting-unpersisted", "the `promoting` write that follows the full V2 publish is refused (test seam)")
  , ("hc-load-swfail-v2rec-tickend-unpersisted", "the V2-recorded write and the tick's own write of the carried entry are both refused (test seam)")
  , ("hc-load-swfail-v2rec-tickend-ambiguous", "the V2-recorded write and the tick's own write of the carried entry both reach the API server but are reported failed (test seam)")
    -- the operator process exits once at a point of the window's V2 sequence (FLARE_TEST_V2_CRASH_FILE), or a required
    -- participant of the V2 commit answers as another pod (FLARE_TEST_WINDOW_HINT_REPLACED_FILE)
  , ("hc-load-v2crash-after-v2-record", "the operator process exits after the ledger names the V2 intent, before the persist (test seam)")
  , ("hc-load-v2crash-before-persist", "the operator process exits before the V2 ConfigMap persist (test seam)")
  , ("hc-load-v2crash-after-persist", "the operator process exits after the V2 ConfigMap persist, before any publish (test seam)")
  , ("hc-load-v2crash-after-targeted-publish", "the operator process exits after V2 reached the prepared replicas only (test seam)")
  , ("hc-load-v2crash-after-full-publish", "the operator process exits after the V2 full publish, before the `promoting` write (test seam)")
  , ("hc-load-hint-replaced", "a required participant of the V2 commit answers as another pod: the hint is dropped and the full gates run (test seam)") ]

/-- The class of a test (`c.test` is `s-<scenario slug>`); none = the 2 s gate. -/
-- limitUs = W = 20 s (NodeOpsSwitch.writeWaitMs)
def latencyClassOfTest (test : String) : Option LatencyClass :=
  let slug := if test.startsWith "s-" then test.drop 2 else test
  (faultInjectionSuites.lookup slug).map fun _ => { name := s!"fault-injection ({slug})", limitUs := 20000000 }

/-- The class of one round of handover-window-measure (`i` from 0): in every second round (odd `i`) the
    send of V2 to the old master is delayed by a test seam (4 s), an injected API-stall-like delay, so
    the round is gated at W = 20 s and its waits over 2 s are reported; the undelayed rounds keep 2 s. -/
def measureRoundClass (storage : String) (i : Nat) : Option LatencyClass :=
  if i % 2 == 1 then some { name := s!"fault-injection (hw-measure-{storage}: V2 to the old master delayed 4 s by a test seam)", limitUs := 20000000 }
  else none

/-- Steady-state control (decision 2026-12-11): the same writers, the same
    hosts, for `secs` seconds with no operation. Reported, never gated — but a
    control over the 2 s ceiling is an environment problem, said as such. -/
def Ctx.latencyControl (c : Ctx) (loads : List (String × String × Nat × Nat)) (secs : Nat) (spread : Bool := false) :
    IO (Except String (List (String × LoadStats))) := do
  let total := (loads.map fun (_, _, w, r) => w * r).foldl (· + ·) 0
  c.event s!"control: {secs} s with no operation (the operation's load window is reported with its load line; nominal {total} requests/s from this pod)"
  let nPods := (loads.map fun (name, _, workers, _) => loadPodCount s!"ctl-{name}" workers spread).foldl max 1
  let netBefore ← c.snapTcpCounters [] nPods
  let ctBefore ← c.conntrackSnap
  for (name, host, workers, rate) in loads do
    if !(← c.startLoad s!"ctl-{name}" host workers rate (spread := spread)) then
      return .error s!"the control load {name} did not start"
  IO.sleep (secs * 1000).toUInt32
  let mut out : List (String × LoadStats) := []
  for (name, _, workers, _) in loads do
    match ← c.stopLoad s!"ctl-{name}" workers spread with
    | none => return .error s!"the control load {name} could not be read or failed its integrity check"
    | some res => out := out ++ [(name, loadStats res)]
  c.reportTcpCounters "control" netBefore (← c.snapTcpCounters [] nPods)
  c.reportConntrack "control" ctBefore (← c.conntrackSnap)
  for (name, st) in out do
    c.event s!"control (no operation, {secs} s): {st.summary name}"
    c.art "latency.txt" s!"control {st.latencyLine name}"
    if let some v := st.latencyViolation s!"control {name} (steady state, no operation)" then
      return .error s!"{v}: the load itself is over the ceiling without any operation (environment, not a verdict)"
  return .ok out

end FlareOperator.E2E.NodeOps

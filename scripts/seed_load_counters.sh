#!/bin/sh
# The cumulative counters of one target, one JSON object per line about twice a second until STOP exists (E2E suite
# seed-load). POSIX sh. Started once per leg in the master's flared pod, the writer pods and on the runner:
#   sh -c "$(cat seed_load_counters.sh)" sh FLARE_PORT DATA_DIR STOP > OUT      (FLARE_PORT/DATA_DIR "" = not a flared)
# Why not in seed_load_sample.sh (every 10 s, one `kubectl exec` per target): a catch-up lasts ~10 s, so it got 0-2
# samples and no rate. This loop stays in the target and costs two processes per sample (date, awk) and a sleep; its
# CPU is part of the cgroup it reads (the same in every method), so the loop reports it as sampler_usec. Gauges that are expensive to read stay in seed_load_sample.sh.
#   t                       wall clock, seconds, read just before the counters
#   cpu_usec, nr_throttled, throttled_usec    cgroup cpu.stat
#   mem_cur_b, working_set_b                  cgroup memory
#   mem_some_us, io_some_us, io_full_us, cpu_some_us   cumulative stall time (cgroup pressure files; on the
#                                             runner and the writers, /proc/pressure when the cgroup has none)
#   cg_rbytes, cg_wbytes                      cgroup io.stat, all devices
#   proc_rbytes, proc_wbytes                  /proc/1/io of the container's first process (flared)
#   disk_rbytes, disk_wbytes, disk_read_ms, disk_write_ms, disk_busy_ms   /proc/diskstats, whole disks (NODE-wide)
#   sampler_usec            CPU of this loop and of the processes it has waited for (/proc/PID/stat)
# A value that cannot be read is null (never 0).
port=$1
data=$2
stop=$3
cg=${SEED_LOAD_CGROUP:-/sys/fs/cgroup}
# the machine-wide fallback is for the runner and the writers only (no port, no data dir): never a flared's figure
machine=0
[ -n "$port$data" ] || machine=1
prog='
function num(v) { return v == "" ? "null" : sprintf("%.0f", v) }
function one(f,   l) { l = ""; if ((getline l < f) <= 0) l = ""; close(f); return l }
function kv(f, a, sep,   l, p) { while ((getline l < f) > 0) { split(l, p, sep); a[p[1]] = p[2] } close(f) }
function psi(f, kind,   l, p, n, i, v) {
  v = ""
  while ((getline l < f) > 0) {
    n = split(l, p, " ")
    if (p[1] == kind) for (i = 2; i <= n; i++) if (p[i] ~ /^total=/) v = substr(p[i], 7)
  }
  close(f)
  return v
}
function pressure(res, kind,   v) {
  v = psi(cg "/" res ".pressure", kind)
  if (v == "" && machine) v = psi("/proc/pressure/" res, kind)
  return v
}
BEGIN {
  if (t == "") { split(one("/proc/uptime"), up, " "); t = sprintf("%.3f", base + up[1]) }
  own = one("/proc/" self "/stat")
  sub(/^.*\) /, "", own)     # the command name may hold spaces: count the fields after it
  own = split(own, st, " ") >= 15 ? (st[12] + st[13] + st[14] + st[15]) * 10000 : ""   # USER_HZ is 100
  kv(cg "/cpu.stat", cpu, " ")
  kv(cg "/memory.stat", mem, " ")
  kv("/proc/1/io", pio, ": ")
  cur = one(cg "/memory.current")
  ws = (cur != "" && mem["inactive_file"] != "") ? cur - mem["inactive_file"] : ""
  f = cg "/io.stat"
  while ((getline l < f) > 0) {
    n = split(l, p, " ")
    for (i = 2; i <= n; i++) { split(p[i], a, "="); if (a[1] == "rbytes") { cr += a[2]; nr++ } if (a[1] == "wbytes") { cw += a[2]; nw++ } }
  }
  close(f)
  f = "/proc/diskstats"
  while ((getline l < f) > 0) {
    split(l, p, " ")
    if (p[3] ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+)$/) { dr += p[6] * 512; dw += p[10] * 512; drm += p[7]; dwm += p[11]; db += p[13]; nd++ }
  }
  close(f)
  printf "{\"t\":%s,\"cpu_usec\":%s,\"nr_throttled\":%s,\"throttled_usec\":%s", t, num(cpu["usage_usec"]), num(cpu["nr_throttled"]), num(cpu["throttled_usec"])
  printf ",\"sampler_usec\":%s", num(own)
  printf ",\"mem_cur_b\":%s,\"working_set_b\":%s", num(cur), num(ws)
  printf ",\"cpu_some_us\":%s,\"mem_some_us\":%s", num(pressure("cpu", "some")), num(pressure("memory", "some"))
  printf ",\"io_some_us\":%s,\"io_full_us\":%s", num(pressure("io", "some")), num(pressure("io", "full"))
  printf ",\"cg_rbytes\":%s,\"cg_wbytes\":%s", nr ? sprintf("%.0f", cr) : "null", nw ? sprintf("%.0f", cw) : "null"
  printf ",\"proc_rbytes\":%s,\"proc_wbytes\":%s", num(pio["read_bytes"]), num(pio["write_bytes"])
  if (nd) printf ",\"disk_rbytes\":%.0f,\"disk_wbytes\":%.0f,\"disk_read_ms\":%.0f,\"disk_write_ms\":%.0f,\"disk_busy_ms\":%.0f}\n", dr, dw, drm, dwm, db
  else printf ",\"disk_rbytes\":null,\"disk_wbytes\":null,\"disk_read_ms\":null,\"disk_write_ms\":null,\"disk_busy_ms\":null}\n"
}'
n=0
# busybox date (the writer pods) has no %N: take the wall clock minus /proc/uptime ONCE (a python start per sample
# would load the machine under measurement) and let awk add the uptime, which has 10 ms
base=""
case $(date +%s.%N) in
  *.[0-9][0-9][0-9]*) ;;
  *) base=$(python3 -c 'import time; print("%.3f" % (time.time() - float(open("/proc/uptime").read().split()[0])))' 2>/dev/null)
     [ -n "$base" ] || base=$(awk -v now="$(date +%s)" '{ printf "%.3f", now - $1 }' /proc/uptime) ;;
esac
while [ ! -e "$stop" ]; do
  if [ -n "$base" ]; then t=""; else t=$(date +%s.%N); fi
  awk -v t="$t" -v base="$base" -v cg="$cg" -v machine="$machine" -v self=$$ "$prog" </dev/null
  n=$((n + 1)); [ "$n" -lt 7200 ] || break      # never outlive an abandoned leg by more than about an hour
  sleep 0.5
done

#!/bin/bash
# A short-interval sampler that runs INSIDE a flared pod for the length of one perf-compare phase.
#   bash perf_pod_fast.sh FLARE_PORT OUT_FILE STOP_FILE INTERVAL_SECS MAX_SECS
# Every INTERVAL_SECS (5) it appends ONE JSON object to OUT_FILE (the harness reads the file at the phase's end):
#   t_ms                                      epoch milliseconds
#   cpu_usec                                  cumulative CPU time of the container (cgroup usage_usec)
#   nr_periods / nr_throttled / throttled_usec  the cgroup's CFS bandwidth counters (cumulative; cgroup v2 cpu.stat,
#                                             v1: cpu.stat with throttled_time in ns)
#   cmd_get / cmd_set / total_conns / conns   flared stats cmd_get, cmd_set, total_connections, curr_connections
#                                             (what THIS pod received, so the master's measured req/s is the delta)
#   role                                      flared stats own_role (master / slave / ...), "-" when not reported
# A value that cannot be read is null (never 0). It stops when STOP_FILE exists or after MAX_SECS.
port=${1:-12121}; out=${2:-/tmp/perf-fast.jsonl}; stop=${3:-/tmp/perf-fast.stop}; every=${4:-5}; limit=${5:-4000}
num() { case "$1" in ''|*[!0-9]*) echo null ;; *) echo "$1" ;; esac; }
cg=/sys/fs/cgroup
now_ms() { local t; t=$(date +%s%3N 2>/dev/null); case "$t" in ''|*[!0-9]*) t=$(( $(date +%s) * 1000 )) ;; esac; echo "$t"; }
end=$(( $(date +%s) + limit ))
while [ ! -e "$stop" ] && [ "$(date +%s)" -lt "$end" ]; do
  s0=$(now_ms)
  if [ -f $cg/cpu.stat ] && grep -q '^usage_usec' $cg/cpu.stat 2>/dev/null; then
    cs=$(cat $cg/cpu.stat 2>/dev/null)
    cpu=$(echo "$cs" | awk '/^usage_usec/{print $2}')
    np=$(echo "$cs" | awk '/^nr_periods/{print $2}')
    nt=$(echo "$cs" | awk '/^nr_throttled/{print $2}')
    tu=$(echo "$cs" | awk '/^throttled_usec/{print $2}')
  else
    cs=$(cat $cg/cpu/cpu.stat 2>/dev/null)
    ns=$(cat $cg/cpuacct/cpuacct.usage 2>/dev/null)
    cpu=$([ -n "$ns" ] && echo $((ns / 1000)))
    np=$(echo "$cs" | awk '/^nr_periods/{print $2}')
    nt=$(echo "$cs" | awk '/^nr_throttled/{print $2}')
    tn=$(echo "$cs" | awk '/^throttled_time/{print $2}')
    tu=$([ -n "$tn" ] && echo $((tn / 1000)))
  fi
  st=$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port; printf 'stats\r\nquit\r\n' >&3; while IFS= read -r l <&3; do case \"\$l\" in END*) break;; esac; printf '%s\n' \"\$l\"; done" 2>/dev/null | tr -d '\r')
  stat() { echo "$st" | awk -v k="$1" '$1=="STAT" && $2==k {print $3; exit}'; }
  role=$(stat own_role | tr -c 'A-Za-z0-9_-' '_')
  printf '{"t_ms":%s,"cpu_usec":%s,"nr_periods":%s,"nr_throttled":%s,"throttled_usec":%s,"cmd_get":%s,"cmd_set":%s,"total_conns":%s,"conns":%s,"role":"%s"}\n' \
    "$s0" "$(num "$cpu")" "$(num "$np")" "$(num "$nt")" "$(num "$tu")" "$(num "$(stat cmd_get)")" "$(num "$(stat cmd_set)")" \
    "$(num "$(stat total_connections)")" "$(num "$(stat curr_connections)")" "${role:--}" >> "$out"
  spent=$(( $(now_ms) - s0 ))
  rest=$(( every * 1000 - spent ))
  if [ "$rest" -gt 0 ]; then sleep "$(awk -v ms=$rest 'BEGIN{printf "%.3f", ms/1000}')"; fi
done

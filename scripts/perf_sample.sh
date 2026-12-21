#!/bin/sh
# One resource sample of a flared container, printed as ONE JSON object (E2E suite perf-compare).
# Run inside the flared pod: sh -c "$(cat perf_sample.sh)" sh FLARE_PORT DATA_DIR
#   mem_cur_b / working_set_b / page_cache_b  cgroup memory.current, minus inactive_file, and the file cache
#   cpu_usec                                  cumulative CPU time of the container (cgroup)
#   threads / fds                             flared (pid 1) from /proc
#   data_kb                                   du of the data directory
#   thread_queue / proxy_in_flight / conns    flared stats: total_thread_queue, proxy_write_in_flight, curr_connections
#   conf                                      the comparison's settings as flared reads them: repl-identity-forward,
#                                             repl-follow-enabled, repl-follow-poll-interval-usec, max-connection,
#                                             back-log of /etc/flared/extra.conf ("-" for a key not set there)
#   somaxconn / nofile                        the kernel cap on the listen backlog, flared's soft open-file limit
#   follow_enabled / follow_state             flared stats repl_follow_enabled, repl_follow_state (the follow in force)
# A value that cannot be read is null (never 0). cgroup v2, else v1.
port=${1:-12121}
data=${2:-/data/flare}
num() { case "$1" in ''|*[!0-9]*) echo null ;; *) echo "$1" ;; esac; }
cg=/sys/fs/cgroup
if [ -f $cg/memory.current ]; then
  cur=$(cat $cg/memory.current 2>/dev/null)
  inact=$(awk '/^inactive_file /{print $2}' $cg/memory.stat 2>/dev/null)
  file=$(awk '/^file /{print $2}' $cg/memory.stat 2>/dev/null)
  cpu=$(awk '/^usage_usec/{print $2}' $cg/cpu.stat 2>/dev/null)
else
  cur=$(cat $cg/memory/memory.usage_in_bytes 2>/dev/null)
  inact=$(awk '/^total_inactive_file /{print $2}' $cg/memory/memory.stat 2>/dev/null)
  file=$(awk '/^total_cache /{print $2}' $cg/memory/memory.stat 2>/dev/null)
  ns=$(cat $cg/cpuacct/cpuacct.usage 2>/dev/null)
  cpu=$([ -n "$ns" ] && echo $((ns / 1000)))
fi
ws=$([ -n "$cur" ] && [ -n "$inact" ] && echo $((cur - inact)))
threads=$(awk '/^Threads:/{print $2}' /proc/1/status 2>/dev/null)
fds=$(ls /proc/1/fd 2>/dev/null | wc -l)
dkb=$(du -sk "$data" 2>/dev/null | awk '{print $1}')
st=$(timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port; printf 'stats\r\nquit\r\n' >&3; while IFS= read -r l <&3; do case \"\$l\" in END*) break;; esac; printf '%s\n' \"\$l\"; done" 2>/dev/null)
stat() { echo "$st" | tr -d '\r' | awk -v k="$1" '$1=="STAT" && $2==k {print $3; exit}'; }
str() { case "$1" in '') echo null ;; *) printf '"%s"' "$(printf '%s' "$1" | tr -d '"\\' | tr -c 'A-Za-z0-9_.:=;,/ -' '_')" ;; esac; }
conf=""
if [ -r /etc/flared/extra.conf ]; then
  for k in repl-identity-forward repl-follow-enabled repl-follow-poll-interval-usec max-connection back-log; do
    v=$(awk -F= -v k="$k" '{g=$1; gsub(/[ \t]/,"",g)} g==k {v=$2; gsub(/[ \t]/,"",v); print v; exit}' /etc/flared/extra.conf)
    conf="$conf$k=${v:--};"
  done
fi
somax=$(cat /proc/sys/net/core/somaxconn 2>/dev/null)
nofile=$(awk '/^Max open files/{print $4}' /proc/1/limits 2>/dev/null)
printf '{"t":%s,"mem_cur_b":%s,"working_set_b":%s,"page_cache_b":%s,"cpu_usec":%s,"threads":%s,"fds":%s,"data_kb":%s,"thread_queue":%s,"proxy_in_flight":%s,"conns":%s,"conf":%s,"somaxconn":%s,"nofile":%s,"follow_enabled":%s,"follow_state":%s}\n' \
  "$(date +%s)" "$(num "$cur")" "$(num "$ws")" "$(num "$file")" "$(num "$cpu")" "$(num "$threads")" "$(num "$fds")" "$(num "$dkb")" \
  "$(num "$(stat total_thread_queue)")" "$(num "$(stat proxy_write_in_flight)")" "$(num "$(stat curr_connections)")" \
  "$(str "$conf")" "$(num "$somax")" "$(num "$nofile")" "$(num "$(stat repl_follow_enabled)")" "$(str "$(stat repl_follow_state)")"

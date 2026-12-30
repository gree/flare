#!/bin/sh
# One resource sample, printed as ONE JSON object (E2E suite seed-load). POSIX sh.
# Run in a flared pod, a writer pod, the standby pod or on the runner:
#   sh -c "$(cat seed_load_sample.sh)" sh FLARE_PORT DATA_DIR      (FLARE_PORT "" = no flared stats)
#   t                       wall clock, seconds (the same clock as the load writers and `kubectl logs --timestamps`)
#   cpu_usec, nr_throttled, throttled_usec    cgroup cpu.stat
#   mem_cur_b, working_set_b                  cgroup memory
#   mem_some_us, io_some_us, io_full_us, cpu_some_us   cumulative stall time (cgroup pressure files; on the
#                                             runner and the writers, /proc/pressure when the cgroup has none)
#   cg_rbytes, cg_wbytes                      cgroup io.stat, all devices
#   proc_rbytes, proc_wbytes                  /proc/1/io of the container's first process (flared)
#   disk_rbytes, disk_wbytes, disk_read_ms, disk_write_ms, disk_busy_ms   /proc/diskstats, whole disks (NODE-wide)
#   data_kb, spool_kb                         du of the data directory and of the spool directories in it
#   pin_s, pins_held, reader_attached, reader_bytes, spool_b, serving_in, serving_ext, latest_seq   flared stats
# A value that cannot be read is null (never 0).
port=$1
data=$2
num() { case "$1" in ''|*[!0-9]*) echo null ;; *) echo "$1" ;; esac; }
cg=/sys/fs/cgroup
psi() { # file kind(some|full)
  awk -v k="$2" '$1==k { for (i=2;i<=NF;i++) if ($i ~ /^total=/) { sub("total=","",$i); print $i } }' "$1" 2>/dev/null
}
pressure() { # cpu|memory|io some|full
  v=$(psi "$cg/$1.pressure" "$2")
  # the machine-wide fallback is for the runner and the writers only (no port, no data dir): never a flared's figure
  [ -n "$v" ] || [ -n "$port$data" ] || v=$(psi "/proc/pressure/$1" "$2")
  num "$v"
}
cpu() { awk -v k="$1" '$1==k {print $2}' $cg/cpu.stat 2>/dev/null; }
cur=$(cat $cg/memory.current 2>/dev/null)
inact=$(awk '/^inactive_file /{print $2}' $cg/memory.stat 2>/dev/null)
ws=$([ -n "$cur" ] && [ -n "$inact" ] && echo $((cur - inact)))
iostat() { awk -v k="$1" '{ for (i=2;i<=NF;i++) { split($i,a,"="); if (a[1]==k) { s+=a[2]; n++ } } } END { if (n) printf "%.0f\n", s }' $cg/io.stat 2>/dev/null; }
pio() { awk -v k="$1:" '$1==k {print $2}' /proc/1/io 2>/dev/null; }
disks=$(awk '$3 ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+)$/ { r+=$6*512; w+=$10*512; rm+=$7; wm+=$11; b+=$13; n++ }
  END { if (n) printf "%.0f %.0f %.0f %.0f %.0f", r, w, rm, wm, b }' /proc/diskstats 2>/dev/null)
set -- $disks
dr=$1; dw=$2; drm=$3; dwm=$4; db=$5
dkb=""; skb=""
if [ -n "$data" ] && [ -d "$data" ]; then
  dkb=$(du -sk "$data" 2>/dev/null | awk '{print $1}')
  skb=$(find "$data" -maxdepth 3 -type d -name '*spool-*' -exec du -sk {} + 2>/dev/null | awk '{s+=$1} END {print s+0}')
fi
st=""
if [ -n "$port" ] && command -v bash >/dev/null 2>&1; then
  st=$(timeout 4 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port; printf 'stats\r\nquit\r\n' >&3; while IFS= read -r l <&3; do case \"\$l\" in END*) break;; esac; printf '%s\n' \"\$l\"; done" 2>/dev/null)
fi
stat() { num "$(echo "$st" | tr -d '\r' | awk -v k="$1" '$1=="STAT" && $2==k {print $3; exit}')"; }
printf '{"t":%s,"cpu_usec":%s,"nr_throttled":%s,"throttled_usec":%s,"mem_cur_b":%s,"working_set_b":%s' \
  "$(date +%s)" "$(num "$(cpu usage_usec)")" "$(num "$(cpu nr_throttled)")" "$(num "$(cpu throttled_usec)")" "$(num "$cur")" "$(num "$ws")"
printf ',"cpu_some_us":%s,"mem_some_us":%s,"io_some_us":%s,"io_full_us":%s' \
  "$(pressure cpu some)" "$(pressure memory some)" "$(pressure io some)" "$(pressure io full)"
printf ',"cg_rbytes":%s,"cg_wbytes":%s,"proc_rbytes":%s,"proc_wbytes":%s' \
  "$(num "$(iostat rbytes)")" "$(num "$(iostat wbytes)")" "$(num "$(pio read_bytes)")" "$(num "$(pio write_bytes)")"
printf ',"disk_rbytes":%s,"disk_wbytes":%s,"disk_read_ms":%s,"disk_write_ms":%s,"disk_busy_ms":%s' \
  "$(num "$dr")" "$(num "$dw")" "$(num "$drm")" "$(num "$dwm")" "$(num "$db")"
printf ',"data_kb":%s,"spool_kb":%s' "$(num "$dkb")" "$(num "$skb")"
printf ',"pin_s":%s,"pins_held":%s,"reader_attached":%s,"reader_bytes":%s,"spool_b":%s,"serving_in":%s,"serving_ext":%s,"latest_seq":%s}\n' \
  "$(stat snapshot_serve_pin_seconds)" "$(stat snapshot_serve_pins_held)" "$(stat seed_reader_attached_total)" \
  "$(stat seed_reader_bytes_total)" "$(stat seed_spool_bytes)" "$(stat snapshot_serve_serving.in_cluster)" \
  "$(stat snapshot_serve_serving.external)" "$(stat rocksdb_latest_sequence_number)"

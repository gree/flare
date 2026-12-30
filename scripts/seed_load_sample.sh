#!/bin/sh
# One sample of the GAUGES, printed as ONE JSON object (E2E suite seed-load, every ~10 s). POSIX sh. The cumulative
# counters (CPU, I/O, stalls) and the working set are read by seed_load_counters.sh.
# Run in a flared pod, a writer pod, the standby pod or on the runner:
#   sh -c "$(cat seed_load_sample.sh)" sh FLARE_PORT DATA_DIR      (FLARE_PORT "" = no flared stats)
#   t                       wall clock, seconds (the same clock as the load writers and `kubectl logs --timestamps`)
#   data_kb, spool_kb                         du of the data directory and of the spool directories in it
#   pin_s, pins_held, reader_attached, reader_bytes, spool_b, serving_in, serving_ext, latest_seq   flared stats
#     pin_s is NOT a total: the age of the oldest serve pin held now, else how long the last released one was held,
#     in whole seconds
# A value that cannot be read is null (never 0).
port=$1
data=$2
num() { case "$1" in ''|*[!0-9]*) echo null ;; *) echo "$1" ;; esac; }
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
printf '{"t":%s,"data_kb":%s,"spool_kb":%s' "$(date +%s)" "$(num "$dkb")" "$(num "$skb")"
printf ',"pin_s":%s,"pins_held":%s,"reader_attached":%s,"reader_bytes":%s,"spool_b":%s,"serving_in":%s,"serving_ext":%s,"latest_seq":%s}\n' \
  "$(stat snapshot_serve_pin_seconds)" "$(stat snapshot_serve_pins_held)" "$(stat seed_reader_attached_total)" \
  "$(stat seed_reader_bytes_total)" "$(stat seed_spool_bytes)" "$(stat snapshot_serve_serving.in_cluster)" \
  "$(stat snapshot_serve_serving.external)" "$(stat rocksdb_latest_sequence_number)"

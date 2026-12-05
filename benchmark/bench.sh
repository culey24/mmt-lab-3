#!/usr/bin/env bash
set -u -o pipefail
export LC_ALL=C

usage() {
  cat >&2 <<USAGE
Usage: B_IP=<machine B IP> $0 <portmap|overlay|ssh-tunnel>
Optional: N (requests, 200), DUR (iperf3 seconds, 10), UDP_BW (50M), SSH_PID
USAGE
  exit 2
}

METHOD=${1:-}
N=${N:-200}
DUR=${DUR:-10}
UDP_BW=${UDP_BW:-50M}
B_IP=${B_IP:-}
SSH_PID=${SSH_PID:-}
NETSHOOT=${NETSHOOT:-nicolaka/netshoot}
IPERF_NAME=netlab-bench-iperf

DIR=$(cd "$(dirname "$0")" && pwd)
OUT="$DIR/results/$METHOD.txt"
CSV="$DIR/results/summary.csv"

case "$METHOD" in
  portmap)
    [ -n "$B_IP" ] || { echo "portmap requires B_IP" >&2; exit 2; }
    IPERF_HOST=$B_IP
    IPERF_PORT=5201
    PING_HOST=$B_IP
    PING_LABEL="host B $B_IP (not through the published port)"
    ;;
  overlay)
    IPERF_HOST=tasks.iperf
    IPERF_PORT=5201
    PING_HOST=tasks.redis
    PING_LABEL="tasks.redis over overlay"
    ;;
  ssh-tunnel)
    IPERF_HOST=127.0.0.1
    IPERF_PORT=15201
    PING_HOST=$B_IP
    PING_LABEL="UNDERLAY to host B (ICMP does not go through SSH)"
    ;;
  *) usage ;;
esac

if [ "$METHOD" = overlay ]; then
  APP=$(docker ps -q -f label=com.docker.swarm.service.name=netlab_app | head -n1)
else
  APP=$(docker ps -q -f 'name=^netlab-app$' | head -n1)
fi
[ -n "$APP" ] || { echo "No app container for $METHOD on this machine" >&2; exit 1; }

NETMODE=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$APP")
if [ "$METHOD" = ssh-tunnel ] && [ "$NETMODE" != host ]; then
  echo "App is not using host networking: another method seems to be running" >&2
  exit 1
fi
if [ "$METHOD" = portmap ] && [ "$NETMODE" = host ]; then
  echo "App is using host networking: ssh-tunnel seems to be running" >&2
  exit 1
fi

docker image inspect "$NETSHOOT" >/dev/null 2>&1 || docker pull "$NETSHOOT" || exit 1

if [ "$NETMODE" = host ]; then
  NET=host
else
  NET="container:$APP"
fi

mkdir -p "$DIR/results"
TMP=$(mktemp -d) || exit 1
trap 'docker rm -f "$IPERF_NAME" >/dev/null 2>&1; rm -rf -- "${TMP:?}"' EXIT
: > "$OUT"

log() { echo "$*" | tee -a "$OUT"; }
section() { log ""; log "=== $* ==="; }
ns() { docker run --rm --network "$NET" "$NETSHOOT" "$@"; }

stats() {
  sort -n "$1" | awk '
    { v[NR] = $1; sum += $1 }
    END {
      if (NR == 0) { print "N/A N/A N/A"; exit }
      i = int(NR * 0.95)
      if (i < NR * 0.95) i++
      printf "%.3f %.3f %.3f\n", sum / NR, v[i], v[NR]
    }'
}

http_loop() {
  ns sh -c '
    i=0
    while [ $i -lt '"$N"' ]; do
      : > /tmp/body
      result=$(curl -s -o /tmp/body --max-time 3 -w "%{http_code} %{time_total}" http://127.0.0.1:8000'"$1"')
      latency=$(jq -r ".latency_ms // \"NA\"" /tmp/body 2>/dev/null)
      echo "$result ${latency:-NA}" | awk "{printf \"%s %.3f %s\n\", \$1, \$2 * 1000, \$3}"
      i=$((i + 1))
      sleep 0.05
    done' > "$2" 2>>"$OUT"
}

cpu_snapshot() {
  awk '/^cpu / { for (i = 2; i <= 9; i++) total += $i; print total, $5 + $6 }' /proc/stat
}

cpu_percent() {
  echo "$1 $2" | awk '{
    total = $3 - $1
    if (total <= 0) print "N/A"
    else printf "%.1f", 100 * (1 - ($4 - $2) / total)
  }'
}

host_retransmits() {
  awk '/^Tcp:/ {
    if (!header) { for (i = 1; i <= NF; i++) if ($i == "RetransSegs") col = i; header = 1 }
    else print $col
  }' /proc/net/snmp
}

ssh_ticks() { sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{ print $12 + $13 }'; }

run_ping() {
  section "1. Ping: $PING_LABEL"
  PING_AVG=N/A
  if [ -z "$PING_HOST" ]; then
    log "Skipped: B_IP is not set"
    PING_LABEL="N/A"
    return
  fi
  ns ping -c 20 -i 0.2 -W 2 "$PING_HOST" > "$TMP/ping" 2>&1
  tee -a "$OUT" < "$TMP/ping"
  PING_AVG=$(awk -F/ '/min\/avg\/max/ { print $5 }' "$TMP/ping")

  if [ "$METHOD" = overlay ] && [ -n "$B_IP" ]; then
    section "1b. Underlay ping to host B (for comparison)"
    ns ping -c 20 -i 0.2 -W 2 "$B_IP" 2>&1 | tee -a "$OUT"
  fi
}

run_latency() {
  section "2. HTTP latency ($N requests per endpoint, only 200 responses counted)"

  http_loop /ping "$TMP/http_ping"
  awk '$1 == 200 { print $2 }' "$TMP/http_ping" > "$TMP/values"
  read -r HP_AVG HP_P95 HP_MAX <<< "$(stats "$TMP/values")"
  log "/ping (app only): avg=$HP_AVG ms p95=$HP_P95 ms max=$HP_MAX ms"

  http_loop /redis-ping "$TMP/redis"
  awk '$1 == 200 && $3 != "NA" { print $3 }' "$TMP/redis" > "$TMP/values"
  read -r RP_AVG RP_P95 RP_MAX <<< "$(stats "$TMP/values")"
  log "/redis-ping (app to Redis round trip): avg=$RP_AVG ms p95=$RP_P95 ms max=$RP_MAX ms"
}

run_stability() {
  section "3. Stability: $N requests to /counter, app resources under load"
  RETRANS_START=$(host_retransmits)

  http_loop /counter "$TMP/counter" &
  local loop_pid=$!
  sleep 3
  docker stats --no-stream --format '{{.Name}};{{.CPUPerc}};{{.MemUsage}}' "$APP" > "$TMP/stats" 2>>"$OUT"
  wait $loop_pid

  TOTAL=$(awk 'END { print NR }' "$TMP/counter")
  if [ "$TOTAL" -gt 0 ]; then
    FAIL_PCT=$(awk '$1 != 200 { f++ } END { printf "%.2f", 100 * f / NR }' "$TMP/counter")
  else
    TOTAL=N/A
    FAIL_PCT=N/A
  fi

  awk '$1 == 200 { print $2 }' "$TMP/counter" > "$TMP/values"
  read -r REQ_AVG REQ_P95 REQ_MAX <<< "$(stats "$TMP/values")"
  log "total=$TOTAL failed=$FAIL_PCT% avg=$REQ_AVG ms p95=$REQ_P95 ms max=$REQ_MAX ms"
  log "HTTP status codes (count, code; 000 = no connection):"
  awk '{ print $1 }' "$TMP/counter" | sort | uniq -c | tee -a "$OUT"

  APP_CPU=
  APP_MEM=
  IFS=';' read -r _ APP_CPU APP_MEM < "$TMP/stats"
  APP_CPU=${APP_CPU%\%}
  APP_CPU=${APP_CPU:-N/A}
  APP_MEM=${APP_MEM%% /*}
  APP_MEM=${APP_MEM:-N/A}
  log "App container under load: CPU=$APP_CPU% RAM=$APP_MEM"
}

run_tcp() {
  section "4. TCP throughput (iperf3 to $IPERF_HOST:$IPERF_PORT) and resource cost"
  local s0 s1 r0 r1 w0 w1 t0= t1= pid rc

  s0=$(cpu_snapshot); sleep 5; s1=$(cpu_snapshot)
  CPU_IDLE=$(cpu_percent "$s0" "$s1")
  log "Machine A CPU while idle (5s): $CPU_IDLE%"

  if [ "$METHOD" != ssh-tunnel ]; then
    SSH_PID=
  elif [ -z "$SSH_PID" ]; then
    SSH_PID=$(pgrep -x ssh -a | awk '/16379/ { print $1; exit }')
  fi

  [ -n "$SSH_PID" ] && t0=$(ssh_ticks "$SSH_PID")
  r0=$(host_retransmits); w0=$(date +%s.%N); s0=$(cpu_snapshot)
  docker run --rm --name "$IPERF_NAME" --network "$NET" "$NETSHOOT" \
    timeout $((DUR + 20)) iperf3 -c "$IPERF_HOST" -p "$IPERF_PORT" -t "$DUR" -f m --connect-timeout 5000 \
    > "$TMP/tcp" 2>&1 &
  pid=$!
  sleep $((DUR / 2 + 1))
  docker stats --no-stream --format '{{.Name}}  CPU={{.CPUPerc}}  RAM={{.MemUsage}}' \
    "$APP" "$IPERF_NAME" > "$TMP/stats_load" 2>&1
  wait $pid; rc=$?
  s1=$(cpu_snapshot); w1=$(date +%s.%N); r1=$(host_retransmits)
  [ -n "$SSH_PID" ] && t1=$(ssh_ticks "$SSH_PID")
  tee -a "$OUT" < "$TMP/tcp"

  TCP_MBPS=N/A
  TCP_RETR=N/A
  CPU_LOAD=N/A
  if [ $rc -eq 0 ]; then
    TCP_MBPS=$(awk '/receiver/ { for (i = 2; i <= NF; i++) if ($i == "Mbits/sec") print $(i - 1) }' "$TMP/tcp" | tail -n1)
    CPU_LOAD=$(cpu_percent "$s0" "$s1")
    if [ "$METHOD" = ssh-tunnel ]; then
      TCP_RETR=$((r1 - r0))
      log "Host-wide TCP retransmits on A during the test (includes SSH): $TCP_RETR"
    else
      TCP_RETR=$(awk '/sender/ { for (i = 2; i < NF; i++) if ($i == "Mbits/sec") print $(i + 1) }' "$TMP/tcp" | tail -n1)
    fi
  fi
  log "Throughput (receiver): ${TCP_MBPS:-N/A} Mbit/s, retransmits: ${TCP_RETR:-N/A}"
  log "Machine A CPU during iperf3: $CPU_LOAD% (idle: $CPU_IDLE%)"
  log "docker stats during iperf3:"
  tee -a "$OUT" < "$TMP/stats_load"

  SSH_CPU=N/A
  SSH_RSS=N/A
  [ "$METHOD" = ssh-tunnel ] || return 0
  if [ -n "$t0" ] && [ -n "$t1" ]; then
    SSH_CPU=$(echo "$t0 $t1 $w0 $w1 $(getconf CLK_TCK)" | awk '{ printf "%.1f", 100 * ($2 - $1) / $5 / ($4 - $3) }')
    SSH_RSS=$(awk '/^VmRSS:/ { print $2 }' "/proc/$SSH_PID/status")
    log "ssh process (PID $SSH_PID): CPU=$SSH_CPU% of one core, RSS=$SSH_RSS kB"
  else
    log "Tunnel ssh process not found (set SSH_PID=...): N/A"
  fi
}

run_udp() {
  section "5. UDP packet loss (iperf3 -u, $UDP_BW)"
  local rc line
  UDP_LOSS=N/A
  UDP_JITTER=N/A

  if [ "$METHOD" = ssh-tunnel ]; then
    log "N/A: ssh -L forwards TCP only. See underlay ping, failed requests and retransmits."
    log "Host-wide TCP retransmits on A since section 3: $(($(host_retransmits) - RETRANS_START))"
  else
    ns timeout $((DUR + 20)) iperf3 -c "$IPERF_HOST" -p "$IPERF_PORT" -u -b "$UDP_BW" -l 1200 \
      -t "$DUR" -f m --connect-timeout 5000 > "$TMP/udp" 2>&1
    rc=$?
    tee -a "$OUT" < "$TMP/udp"
    line=$(grep receiver "$TMP/udp" | tail -n1)
    if [ $rc -eq 0 ] && echo "$line" | grep -qE '[0-9]+/[1-9][0-9]* \('; then
      UDP_LOSS=$(echo "$line" | sed -E 's/.*\(([0-9.e+-]+)%\).*/\1/')
      UDP_JITTER=$(echo "$line" | awk '{ for (i = 2; i <= NF; i++) if ($i == "ms") { print $(i - 1); exit } }')
    else
      log "UDP measurement failed. Check that 5201/udp (not only 5201/tcp) is open on machine B."
    fi
  fi
  log "UDP loss: $UDP_LOSS %, jitter: $UDP_JITTER ms"
}

write_csv() {
  local header row= value
  header="timestamp,method,ping_avg_ms,ping_target,redis_ping_avg_ms,redis_ping_p95_ms,http_ping_avg_ms"
  header+=",tcp_mbps,tcp_retrans,udp_loss_pct,udp_jitter_ms,requests,fail_pct,req_avg_ms,req_p95_ms,req_max_ms"
  header+=",app_cpu_pct,app_mem,host_cpu_idle_pct,host_cpu_iperf_pct,ssh_cpu_pct,ssh_rss_kb"
  [ -s "$CSV" ] || echo "$header" > "$CSV"

  for value in "$(date -Is)" "$METHOD" "$PING_AVG" "$PING_LABEL" "$RP_AVG" "$RP_P95" "$HP_AVG" \
    "$TCP_MBPS" "$TCP_RETR" "$UDP_LOSS" "$UDP_JITTER" "$TOTAL" "$FAIL_PCT" "$REQ_AVG" "$REQ_P95" "$REQ_MAX" \
    "$APP_CPU" "$APP_MEM" "$CPU_IDLE" "$CPU_LOAD" "$SSH_CPU" "$SSH_RSS"; do
    row="$row,${value:-N/A}"
  done
  echo "${row#,}" >> "$CSV"
}

log "Method: $METHOD"
log "Time: $(date -Is)"
log "N=$N  DUR=${DUR}s  UDP_BW=$UDP_BW  B_IP=${B_IP:-<unset>}"

run_ping
run_latency
run_stability
run_tcp
run_udp
write_csv

section "Done"
log "Details: $OUT"
log "Summary: $CSV"

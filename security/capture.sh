#!/usr/bin/env bash
set -u -o pipefail

METHOD=${1:-}
case "$METHOD" in
  portmap|overlay|ssh-tunnel) ;;
  *) echo "Usage: B_IP=<machine B IP> $0 <portmap|overlay|ssh-tunnel>" >&2; exit 2 ;;
esac
: "${B_IP:?set B_IP to the IP of machine B}"

NETSHOOT=${NETSHOOT:-nicolaka/netshoot}
SSH_PORT=${SSH_PORT:-22}
DIR=$(cd "$(dirname "$0")" && pwd)
RESULTS="$DIR/results"
mkdir -p "$RESULTS"

if [ "$METHOD" = overlay ]; then
  APP=$(docker ps -q -f label=com.docker.swarm.service.name=netlab_app | head -n1)
else
  APP=$(docker ps -q -f 'name=^netlab-app$' | head -n1)
fi
[ -n "$APP" ] || { echo "No app container on this machine" >&2; exit 1; }

IFACE=${IFACE:-$(ip -o route get "$B_IP" | sed -n 's/.* dev \([^ ]*\).*/\1/p')}
[ -n "$IFACE" ] || { echo "Cannot detect the network interface, set IFACE=..." >&2; exit 1; }

CONTAINERS=()
CAPTURES=()

cleanup() {
  local name
  for name in ${CONTAINERS[@]+"${CONTAINERS[@]}"}; do
    docker rm -f "$name" >/dev/null 2>&1
  done
}
trap cleanup EXIT

start_capture() {
  local label=$1 interface=$2 filter=$3
  local name="netlab-capture-$label" file="$METHOD-$label"
  echo "Capturing [$file] on $interface with filter: $filter"
  docker rm -f "$name" >/dev/null 2>&1
  docker run -d --name "$name" --network host --cap-add NET_ADMIN --cap-add NET_RAW \
    -v "$RESULTS:/cap:z" "$NETSHOOT" \
    tcpdump -i "$interface" -nn -U -s 0 -Z root -w "/cap/$file.pcap" "$filter" >/dev/null || exit 1
  CONTAINERS+=("$name")
  CAPTURES+=("$file")
}

report() {
  local file=$1 packets hits
  docker run --rm -v "$RESULTS:/cap:z" "$NETSHOOT" \
    tcpdump -nn -A -r "/cap/$file.pcap" > "$RESULTS/$file.txt" 2>/dev/null
  packets=$(grep -a -cE '^[0-9]{2}:[0-9]{2}:' "$RESULTS/$file.txt")
  hits=$(grep -a -c INCR "$RESULTS/$file.txt")

  echo
  echo "--- $file: $packets packet lines, $hits lines containing INCR ---"
  if [ "$packets" -eq 0 ]; then
    echo "No packets captured, nothing can be concluded (check IFACE and B_IP)."
  elif [ "$hits" -gt 0 ]; then
    echo "Plaintext Redis protocol is readable:"
    grep -a -m3 -B3 -A4 INCR "$RESULTS/$file.txt"
  else
    echo "No plaintext found (encrypted, or traffic takes another path). First 15 lines:"
    head -n 15 "$RESULTS/$file.txt"
  fi
}

case "$METHOD" in
  portmap)
    start_capture wire "$IFACE" "host $B_IP and tcp port 6379"
    ;;
  overlay)
    start_capture wire "$IFACE" "host $B_IP and (udp port 4789 or esp)"
    ;;
  ssh-tunnel)
    start_capture wire "$IFACE" "host $B_IP and tcp port $SSH_PORT"
    start_capture loopback lo "tcp port 16379"
    ;;
esac

sleep 3
for name in "${CONTAINERS[@]}"; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" != true ]; then
    docker logs "$name" >&2
    echo "tcpdump failed to start" >&2
    exit 1
  fi
done

echo "Calling /counter 5 times..."
if [ "$METHOD" = ssh-tunnel ]; then
  NET=host
else
  NET="container:$APP"
fi
docker run --rm --network "$NET" "$NETSHOOT" \
  sh -c 'for i in 1 2 3 4 5; do curl -s --max-time 3 http://127.0.0.1:8000/counter; echo; sleep 0.3; done'
sleep 2

for name in "${CONTAINERS[@]}"; do
  docker stop -t 5 "$name" >/dev/null
done
for file in "${CAPTURES[@]}"; do
  report "$file"
done

echo
echo "pcap and txt files are in: $RESULTS"

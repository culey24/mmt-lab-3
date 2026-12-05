#!/usr/bin/env bash
set -u -o pipefail

METHOD=${1:-}
case "$METHOD" in
  portmap) EXPECTED="6379 and 5201 are open to any host on the LAN." ;;
  overlay) EXPECTED="6379 is closed from outside but reachable from inside the overlay." ;;
  ssh-tunnel) EXPECTED="6379 and 5201 are closed from outside (bound to 127.0.0.1); SSH stays open." ;;
  *) echo "Usage: B_IP=<machine B IP> $0 <portmap|overlay|ssh-tunnel>" >&2; exit 2 ;;
esac
: "${B_IP:?set B_IP to the IP of machine B}"

NETSHOOT=${NETSHOOT:-nicolaka/netshoot}
OVERLAY=${OVERLAY:-netlab-overlay}
DIR=$(cd "$(dirname "$0")" && pwd)
OUT="$DIR/results/scan-$METHOD.txt"
mkdir -p "$DIR/results"
: > "$OUT"

scan() {
  local title=$1 network=$2
  shift 2
  { echo; echo "=== $title ==="; echo "\$ [network=$network] nmap $*"; } | tee -a "$OUT"
  docker run --rm --network "$network" "$NETSHOOT" nmap "$@" 2>&1 | tee -a "$OUT"
}

echo "Method: $METHOD, time: $(date -Is)" | tee -a "$OUT"

scan "TCP ports of machine B" bridge \
  -Pn -sV -p 22,2377,5201,6379,7946,8000,15201,16379 "$B_IP"
scan "UDP ports: iperf3 and Swarm" bridge \
  -Pn -sU -p 4789,5201,7946 "$B_IP"
scan "Does Redis answer without authentication?" bridge \
  -Pn -sV -p 6379 --script redis-info "$B_IP"

if [ "$METHOD" = overlay ]; then
  scan "From an unrelated container attached to $OVERLAY" "$OVERLAY" \
    -Pn -sV -p 5201,6379,8000 --script redis-info tasks.redis tasks.iperf tasks.app
fi

echo
echo "Saved: $OUT"
echo "Expected: $EXPECTED"

#!/usr/bin/env bash
set -euo pipefail

SOCK="${XDG_RUNTIME_DIR:-/tmp}/netlab-tunnel-$(id -u).sock"

is_up() { ssh -S "$SOCK" -O check netlab >/dev/null 2>&1; }

start() {
    : "${B_USER:?set B_USER}" "${B_IP:?set B_IP}"
    if is_up; then
        echo "Tunnel already running."
        return
    fi
    rm -f "$SOCK"
    ssh -f -N -M -S "$SOCK" \
        -o ExitOnForwardFailure=yes \
        -o ServerAliveInterval=15 \
        -o ServerAliveCountMax=3 \
        -L 127.0.0.1:16379:127.0.0.1:6379 \
        -L 127.0.0.1:15201:127.0.0.1:5201 \
        "$B_USER@$B_IP"
    echo "Tunnel up: 16379 -> $B_IP:6379, 15201 -> $B_IP:5201"
}

stop() {
    if is_up; then
        ssh -S "$SOCK" -O exit netlab >/dev/null 2>&1
        echo "Tunnel stopped."
    else
        rm -f "$SOCK"
        echo "Tunnel not running."
    fi
}

status() {
    if is_up; then
        echo "Tunnel running."
    else
        echo "Tunnel not running."
        return 1
    fi
}

case "${1:-}" in
    start)  start ;;
    stop)   stop ;;
    status) status ;;
    *)      echo "Usage: $0 start|stop|status" >&2; exit 1 ;;
esac

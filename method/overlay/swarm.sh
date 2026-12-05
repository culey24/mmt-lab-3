#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK=netlab
NET=netlab-overlay

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<USAGE
Usage: $0 <command>
  init <A_IP>     init the swarm on A and print the join command for B
  label [NODE_B]  label nodes netlab.role=a (this machine) and b (worker)
  network         create the attachable overlay network '$NET'
  deploy          build image, label, create network, deploy stack '$STACK'
  status          show nodes, services and tasks
  down            remove stack and overlay network (keeps the swarm)
USAGE
}

require_manager() {
    [[ "$(docker info -f '{{.Swarm.ControlAvailable}}')" == "true" ]] \
        || die "this node is not a swarm manager; run: $0 init <A_IP>"
}

cmd_init() {
    local ip="${1:-}"
    [[ -n "$ip" ]] || die "usage: $0 init <A_IP>"
    if [[ "$(docker info -f '{{.Swarm.LocalNodeState}}')" == "active" ]]; then
        echo "Swarm already active, skipping init."
    else
        docker swarm init --advertise-addr "$ip"
    fi
    require_manager
    echo
    echo "=== Run this on machine B ==="
    echo "docker swarm join --token $(docker swarm join-token -q worker) $ip:2377"
    echo "=== Then on machine A: $0 deploy ==="
}

cmd_label() {
    require_manager
    local a b="${1:-}"
    a="$(docker info -f '{{.Swarm.NodeID}}')"
    if [[ -z "$b" ]]; then
        local workers
        mapfile -t workers < <(docker node ls --filter role=worker \
            --format '{{.ID}} {{.Status}}' | awk '$2 == "Ready" {print $1}')
        [[ ${#workers[@]} -eq 1 ]] \
            || die "expected 1 ready worker, found ${#workers[@]}; join B or run: $0 label <NODE_B>"
        b="${workers[0]}"
    fi
    docker node update --label-add netlab.role=a "$a" >/dev/null
    docker node update --label-add netlab.role=b "$b" >/dev/null
    echo "Labels set: role=a -> $a, role=b -> $b"
}

cmd_network() {
    require_manager
    if docker network inspect "$NET" >/dev/null 2>&1; then
        echo "Network $NET already exists."
    else
        docker network create --driver overlay --attachable "$NET" >/dev/null
        echo "Created overlay network $NET."
    fi
}

cmd_deploy() {
    require_manager
    cmd_label
    cmd_network
    docker build -t netlab-app:latest "$DIR/../../app"
    local existed=false
    docker service inspect "${STACK}_app" >/dev/null 2>&1 && existed=true
    docker stack deploy --resolve-image never --detach=true -c "$DIR/stack.yml" "$STACK"
    if [[ $existed == true ]]; then
        docker service update --force --no-resolve-image --detach=true "${STACK}_app" >/dev/null
    fi
    echo "Deployed. Check with: $0 status"
}

cmd_status() {
    require_manager
    docker node ls
    docker stack services "$STACK"
    docker stack ps --no-trunc "$STACK"
}

cmd_down() {
    require_manager
    docker stack rm "$STACK" || true
    local i
    for i in {1..30}; do
        docker network inspect "$NET" >/dev/null 2>&1 || break
        docker network rm "$NET" >/dev/null 2>&1 && break
        sleep 2
    done
    if docker network inspect "$NET" >/dev/null 2>&1; then
        die "network $NET still in use; disconnect other containers (e.g. benchmark/monitoring)"
    fi
    echo "Stack and network removed."
}

case "${1:-}" in
    init)    cmd_init "${2:-}" ;;
    label)   cmd_label "${2:-}" ;;
    network) cmd_network ;;
    deploy)  cmd_deploy ;;
    status)  cmd_status ;;
    down)    cmd_down ;;
    *)       usage; exit 1 ;;
esac

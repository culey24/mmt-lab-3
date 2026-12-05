#!/usr/bin/env bash
set -euo pipefail

TCP_PORTS=(8000 6379 5201 2377 7946 8080 9090 9091 3000)
UDP_PORTS=(5201 7946 4789)
REPO_URL=https://download.docker.com/linux/fedora/docker-ce.repo
REPO_FILE=/etc/yum.repos.d/docker-ce.repo

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

grep -q '^ID=fedora$' /etc/os-release || die "this script supports Fedora only"

if [[ $EUID -eq 0 ]]; then SUDO=(); else SUDO=(sudo); fi
TARGET_USER="${SUDO_USER:-$(id -un)}"

for pkg in moby-engine docker docker-cli podman-docker; do
    if rpm -q "$pkg" >/dev/null 2>&1; then
        die "package '$pkg' conflicts with Docker CE; remove it first: sudo dnf remove $pkg"
    fi
done

if [[ ! -f $REPO_FILE ]]; then
    log "Adding Docker CE repository"
    tmp="$(mktemp)"
    curl -fsSL "$REPO_URL" -o "$tmp"
    "${SUDO[@]}" install -m 0644 "$tmp" "$REPO_FILE"
    rm -f "$tmp"
fi

log "Installing packages"
"${SUDO[@]}" dnf install -y \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
    openssh-server openssh-clients iperf3 make curl

if systemctl is-active --quiet firewalld; then
    log "Opening firewalld ports"
    "${SUDO[@]}" firewall-cmd --permanent --add-protocol=esp
    args=()
    for p in "${TCP_PORTS[@]}"; do args+=("--add-port=$p/tcp"); done
    for p in "${UDP_PORTS[@]}"; do args+=("--add-port=$p/udp"); done
    "${SUDO[@]}" firewall-cmd --permanent "${args[@]}"
    "${SUDO[@]}" firewall-cmd --reload
else
    log "firewalld is not running, skipping port setup"
fi

log "Enabling docker and sshd"
"${SUDO[@]}" systemctl enable --now docker sshd

if [[ $TARGET_USER != root ]] && ! id -nG "$TARGET_USER" | grep -qw docker; then
    log "Adding $TARGET_USER to group docker"
    "${SUDO[@]}" usermod -aG docker "$TARGET_USER"
    echo "Log out and back in (or run: newgrp docker) before using docker without sudo."
fi

log "Done: $("${SUDO[@]}" docker --version)"

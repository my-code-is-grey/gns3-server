#!/bin/sh
# gns3-server container entrypoint.
#
# 1. Make cgroup v2 delegable so the inner containerd can create cgroups.
# 2. Start an inner Docker daemon (no bridge, no iptables: the container shares
#    the host network namespace and GNS3 creates every node with NetworkDisabled).
# 3. Provide the NAT node's bridge (what libvirt would normally create).
# 4. Run the given command (gns3server) and stop the daemon after it exits.
set -eu

log() { echo "entrypoint: $*" >&2; }

# --- 1. cgroup v2 nesting (same as moby's hack/dind) ---------------------------
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    mkdir -p /sys/fs/cgroup/init
    xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs || true
    sed -e 's/ / +/g' -e 's/^/+/' < /sys/fs/cgroup/cgroup.controllers \
        > /sys/fs/cgroup/cgroup.subtree_control
fi

# --- 2. inner Docker daemon -----------------------------------------------------
DOCKER_EXPOSED_SOCKET="${DOCKER_EXPOSED_SOCKET-/run/qm/docker.sock}"
DOCKERD_ARGS="--host=unix:///var/run/docker.sock --bridge=none --iptables=false --ip6tables=false --ip-forward=false --ip-masq=false --log-level=warn"
if [ -n "$DOCKER_EXPOSED_SOCKET" ]; then
    mkdir -p "$(dirname "$DOCKER_EXPOSED_SOCKET")"
    DOCKERD_ARGS="$DOCKERD_ARGS --host=unix://$DOCKER_EXPOSED_SOCKET"
fi
if [ -n "${DOCKER_SOCKET_GROUP-}" ]; then
    getent group "$DOCKER_SOCKET_GROUP" >/dev/null || groupadd -g "$DOCKER_SOCKET_GROUP" qmdocker
    DOCKERD_ARGS="$DOCKERD_ARGS --group=$DOCKER_SOCKET_GROUP"
fi
# shellcheck disable=SC2086  # intentional word splitting; no argument contains spaces
dockerd $DOCKERD_ARGS &
DOCKERD_PID=$!

i=0
until docker info >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 60 ]; then
        log "docker daemon did not become ready within 30s"
        exit 1
    fi
    if ! kill -0 "$DOCKERD_PID" 2>/dev/null; then
        log "docker daemon exited during startup"
        exit 1
    fi
    sleep 0.5
done
log "docker daemon ready"

# --- 3. NAT bridge, each step idempotent ----------------------------------------
GNS3_NAT="${GNS3_NAT-1}"
GNS3_NAT_BRIDGE="${GNS3_NAT_BRIDGE-virbr0}"
GNS3_NAT_SUBNET="${GNS3_NAT_SUBNET-192.168.122.0/24}"
if [ "$GNS3_NAT" = "1" ]; then
    net="${GNS3_NAT_SUBNET%/*}"
    prefix="${GNS3_NAT_SUBNET#*/}"
    if [ "$prefix" != "24" ]; then
        log "GNS3_NAT_SUBNET must be a /24, got $GNS3_NAT_SUBNET"
        exit 1
    fi
    base="${net%.*}"
    gateway="$base.1"
    first="$base.2"
    last="$base.254"

    if ! ip link show "$GNS3_NAT_BRIDGE" >/dev/null 2>&1; then
        ip link add "$GNS3_NAT_BRIDGE" type bridge
        ip addr add "$gateway/$prefix" dev "$GNS3_NAT_BRIDGE"
        ip link set "$GNS3_NAT_BRIDGE" up
        log "created NAT bridge $GNS3_NAT_BRIDGE ($gateway/$prefix)"
    fi

    if ! ss -Hlun 'sport = :67' | grep -qE "(${gateway}|0\.0\.0\.0|\*):67"; then
        dnsmasq --interface="$GNS3_NAT_BRIDGE" --bind-interfaces --except-interface=lo \
            --user=nobody --dhcp-range="$first,$last,12h" \
            --pid-file=/run/gns3-nat-dnsmasq.pid
        log "started dnsmasq on $GNS3_NAT_BRIDGE ($first-$last)"
    fi

    if ! nft list table ip gns3-nat >/dev/null 2>&1; then
        nft add table ip gns3-nat
        nft add chain ip gns3-nat postrouting '{ type nat hook postrouting priority srcnat; }'
        nft add rule ip gns3-nat postrouting ip saddr "$GNS3_NAT_SUBNET" \
            oifname != "$GNS3_NAT_BRIDGE" masquerade
        log "added masquerade rule for $GNS3_NAT_SUBNET"
    fi

    if [ "$(sysctl -n net.ipv4.ip_forward)" != "1" ]; then
        sysctl -qw net.ipv4.ip_forward=1
    fi
fi

# --- 4. run gns3server, stop the daemon after it ---------------------------------
"$@" &
GNS3_PID=$!

shutdown() {
    log "stopping gns3server"
    kill -TERM "$GNS3_PID" 2>/dev/null || true
    wait "$GNS3_PID" 2>/dev/null || true
    log "stopping docker daemon"
    kill -TERM "$DOCKERD_PID" 2>/dev/null || true
    wait "$DOCKERD_PID" 2>/dev/null || true
}
trap 'shutdown; exit 143' TERM INT

status=0
wait "$GNS3_PID" || status=$?
trap - TERM INT
log "gns3server exited with status $status"
kill -TERM "$DOCKERD_PID" 2>/dev/null || true
wait "$DOCKERD_PID" 2>/dev/null || true
exit "$status"

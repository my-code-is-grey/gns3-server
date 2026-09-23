#!/bin/sh
# gns3-server container entrypoint.
#
# The container runs in the host network namespace, so every bridge and firewall
# rule below lands on the host and outlives the container. Each step is therefore
# idempotent: it checks before it acts, and reuses whatever already exists (a host
# that runs libvirt, or another gns3-server container started from this image).
#
# 1. Make cgroup v2 delegable so the inner containerd can create cgroups.
# 2. Provide a dedicated bridge for the inner Docker daemon. dockerd must not run
#    with --bridge=none: in that mode it deletes any existing "docker0", which
#    here would be the host's.
# 3. Start the inner Docker daemon on that bridge, with its firewall management
#    off so it never touches the host daemon's chains.
# 4. Provide the NAT node's bridge (what libvirt would normally create).
# 5. Run the given command (gns3server) and stop the daemon after it exits.
set -eu

log() { echo "entrypoint: $*" >&2; }

# ensure_bridge NAME CIDR — create a bridge with a gateway address if absent.
ensure_bridge() {
    if ! ip link show "$1" >/dev/null 2>&1; then
        ip link add "$1" type bridge
        ip addr add "$2" dev "$1"
        ip link set "$1" up
        log "created bridge $1 ($2)"
    fi
}

# ensure_masquerade SUBNET BRIDGE — masquerade traffic from SUBNET leaving via any
# interface other than BRIDGE, in our own nft table so no other table is touched.
ensure_masquerade() {
    nft list table ip gns3-nat >/dev/null 2>&1 || nft add table ip gns3-nat
    nft list chain ip gns3-nat postrouting >/dev/null 2>&1 \
        || nft add chain ip gns3-nat postrouting '{ type nat hook postrouting priority srcnat; }'
    if ! nft list chain ip gns3-nat postrouting | grep -qF "ip saddr $1 oifname != \"$2\""; then
        nft add rule ip gns3-nat postrouting ip saddr "$1" oifname != "$2" masquerade
        log "added masquerade rule for $1"
    fi
}

# ensure_forward_accept BRIDGE — Docker (and ufw) set the host FORWARD chain policy
# to DROP, and the inner daemon runs with --iptables=false, so nothing would let a
# bridge's traffic through. Same rules libvirt installs for virbr0: out of the
# bridge freely, into it only for replies. Uses whichever iptables backend already
# holds Docker's rules, so the rules land in the chain that is actually enforced.
ensure_forward_accept() {
    ipt=iptables
    if iptables-legacy -S FORWARD 2>/dev/null | grep -q -- '-j DOCKER'; then
        ipt=iptables-legacy
    fi
    "$ipt" -C FORWARD -i "$1" -j ACCEPT 2>/dev/null \
        || "$ipt" -I FORWARD -i "$1" -j ACCEPT
    "$ipt" -C FORWARD -o "$1" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
        || "$ipt" -I FORWARD -o "$1" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
}

# ensure_input_accept BRIDGE — the host INPUT chain policy may be DROP (ufw), which
# would stop DHCP and DNS requests from ever reaching dnsmasq on the bridge. Same
# rules libvirt installs for virbr0.
ensure_input_accept() {
    ipt=iptables
    if iptables-legacy -S INPUT 2>/dev/null | grep -q -- '-j ufw\|-j DOCKER'; then
        ipt=iptables-legacy
    fi
    for spec in "-p udp --dport 67" "-p udp --dport 53" "-p tcp --dport 53"; do
        # shellcheck disable=SC2086  # $spec is a fixed list of flags
        "$ipt" -C INPUT -i "$1" $spec -j ACCEPT 2>/dev/null \
            || "$ipt" -I INPUT -i "$1" $spec -j ACCEPT
    done
}

# subnet_parts CIDR — sets net, prefix, gateway, first, last for a /24.
subnet_parts() {
    net="${1%/*}"
    prefix="${1#*/}"
    if [ "$prefix" != "24" ]; then
        log "subnet must be a /24, got $1"
        exit 1
    fi
    base="${net%.*}"
    gateway="$base.1"
    first="$base.2"
    last="$base.254"
}

# --- 1. cgroup v2 nesting (same as moby's hack/dind) ---------------------------
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    mkdir -p /sys/fs/cgroup/init
    xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs || true
    sed -e 's/ / +/g' -e 's/^/+/' < /sys/fs/cgroup/cgroup.controllers \
        > /sys/fs/cgroup/cgroup.subtree_control
fi

# --- 2. bridge for the inner Docker daemon ------------------------------------
GNS3_DOCKER_BRIDGE="${GNS3_DOCKER_BRIDGE-qm-docker0}"
GNS3_DOCKER_SUBNET="${GNS3_DOCKER_SUBNET-172.30.0.0/24}"
subnet_parts "$GNS3_DOCKER_SUBNET"
ensure_bridge "$GNS3_DOCKER_BRIDGE" "$gateway/$prefix"
ensure_masquerade "$GNS3_DOCKER_SUBNET" "$GNS3_DOCKER_BRIDGE"
ensure_forward_accept "$GNS3_DOCKER_BRIDGE"
if [ "$(sysctl -n net.ipv4.ip_forward)" != "1" ]; then
    sysctl -qw net.ipv4.ip_forward=1
fi

# --- 3. inner Docker daemon -----------------------------------------------------
DOCKER_EXPOSED_SOCKET="${DOCKER_EXPOSED_SOCKET-/run/qm/docker.sock}"
DOCKERD_ARGS="--host=unix:///var/run/docker.sock --bridge=$GNS3_DOCKER_BRIDGE --iptables=false --ip6tables=false --ip-forward=false --ip-masq=false --log-level=warn"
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

# --- 4. NAT node bridge ---------------------------------------------------------
GNS3_NAT="${GNS3_NAT-1}"
GNS3_NAT_BRIDGE="${GNS3_NAT_BRIDGE-virbr0}"
GNS3_NAT_SUBNET="${GNS3_NAT_SUBNET-192.168.122.0/24}"
if [ "$GNS3_NAT" = "1" ]; then
    subnet_parts "$GNS3_NAT_SUBNET"
    ensure_bridge "$GNS3_NAT_BRIDGE" "$gateway/$prefix"

    # A DHCP server bound to the bridge shows as "<addr>:67" or, when bound with
    # SO_BINDTODEVICE (dnsmasq --bind-interfaces, libvirt), as "0.0.0.0%<bridge>:67".
    if ! ss -Hlun 'sport = :67' | grep -qE "(${gateway}|0\.0\.0\.0|\*)(%${GNS3_NAT_BRIDGE})?:67"; then
        dnsmasq --interface="$GNS3_NAT_BRIDGE" --bind-interfaces --except-interface=lo \
            --user=nobody --dhcp-range="$first,$last,12h" \
            --pid-file=/run/gns3-nat-dnsmasq.pid
        log "started dnsmasq on $GNS3_NAT_BRIDGE ($first-$last)"
    fi

    ensure_masquerade "$GNS3_NAT_SUBNET" "$GNS3_NAT_BRIDGE"
    ensure_forward_accept "$GNS3_NAT_BRIDGE"
    ensure_input_accept "$GNS3_NAT_BRIDGE"
fi

# --- 5. run gns3server, stop the daemon after it ---------------------------------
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

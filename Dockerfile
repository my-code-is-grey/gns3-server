# syntax=docker/dockerfile:1
#
# Production image for gns3-server.
#
# Runs an inner Docker daemon so Docker-based nodes work without sharing the
# host's daemon. Every external input is pinned below; bump them deliberately.

ARG UBRIDGE_VERSION=1.0.1-1~noble1
ARG DYNAMIPS_VERSION=0.2.25-1~noble1
ARG VPCS_VERSION=1:0.8.4-1~noble1
ARG DOCKER_VERSION=29.8.1
ARG GNS3_PPA_KEY=B83AAABFFBD82D21B543C8EA86C22C2EC6A24D7F

# ---------------------------------------------------------------------------
# Build stage: wheel of this checkout, so the final image carries no source tree.
# ---------------------------------------------------------------------------
FROM ubuntu:24.04 AS build

ENV DEBIAN_FRONTEND=noninteractive \
    PIP_BREAK_SYSTEM_PACKAGES=1

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-pip \
    && rm -rf /var/lib/apt/lists/*

COPY . /server
RUN pip3 wheel --no-cache-dir --no-deps -w /wheels /server

# ---------------------------------------------------------------------------
# Final stage
# ---------------------------------------------------------------------------
FROM ubuntu:24.04

ARG UBRIDGE_VERSION
ARG DYNAMIPS_VERSION
ARG VPCS_VERSION
ARG DOCKER_VERSION
ARG GNS3_PPA_KEY

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8 \
    PIP_BREAK_SYSTEM_PACKAGES=1

# GNS3 PPA added by hand (deb822 + keyring) rather than via software-properties-common,
# which pulls ~100 MB of Python/apt tooling for one command.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gnupg locales \
    && locale-gen en_US.UTF-8 \
    && mkdir -p /etc/apt/keyrings \
    && gpg --keyserver keyserver.ubuntu.com --recv-keys "$GNS3_PPA_KEY" \
    && gpg --export "$GNS3_PPA_KEY" > /etc/apt/keyrings/gns3-ppa.gpg \
    && rm -rf /root/.gnupg \
    && printf '%s\n' \
        'Types: deb' \
        'URIs: https://ppa.launchpadcontent.net/gns3/ppa/ubuntu' \
        'Suites: noble' \
        'Components: main' \
        'Signed-By: /etc/apt/keyrings/gns3-ppa.gpg' \
        > /etc/apt/sources.list.d/gns3.sources \
    && dpkg --add-architecture i386 \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        python3 python3-pip \
        ubridge="$UBRIDGE_VERSION" dynamips="$DYNAMIPS_VERSION" vpcs="$VPCS_VERSION" \
        qemu-system-x86 qemu-system-arm qemu-system-mips qemu-utils ovmf mtools \
        busybox-static tigervnc-standalone-server tigervnc-tools \
        iptables \
        libc6:i386 libssl3t64:i386 \
        iproute2 dnsmasq-base nftables \
        tini \
    && rm -rf /var/lib/apt/lists/*

# Docker Engine (daemon + containerd + runc + CLI) from the pinned static bundle.
RUN curl -fsSL "https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_VERSION}.tgz" \
    | tar -xz -C /usr/local/bin --strip-components=1 \
        docker/dockerd docker/containerd docker/containerd-shim-runc-v2 docker/runc \
        docker/docker-init docker/docker-proxy docker/docker docker/ctr

COPY --from=build /wheels /wheels
RUN pip3 install --no-cache-dir /wheels/*.whl && rm -rf /wheels

COPY scripts/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

VOLUME /var/lib/docker
EXPOSE 3080

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/docker-entrypoint.sh"]
CMD ["gns3server", "--port", "3080"]

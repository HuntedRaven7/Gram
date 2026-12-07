FROM docker.io/library/ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

ARG TARGETARCH=amd64

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl xz-utils python3 podman mtools squashfs-tools xorriso \
 && rm -rf /var/lib/apt/lists/*

# Zig version has one owner: build.zig.zon. Verify the tarball with the
# checksum published in ziglang.org's release index.
COPY build.zig.zon /tmp/build.zig.zon
RUN set -eux; \
    case "$TARGETARCH" in \
      amd64) plat=x86_64-linux ;; \
      arm64) plat=aarch64-linux ;; \
      *) echo "unsupported TARGETARCH=$TARGETARCH" >&2; exit 1 ;; \
    esac; \
    ver=$(python3 -c 'import re; print(re.search(r"\.minimum_zig_version\s*=\s*\"([^\"]+)\"", open("/tmp/build.zig.zon").read()).group(1))'); \
    sha=$(curl -fsSL https://ziglang.org/download/index.json | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]][sys.argv[2]]["shasum"])' "$ver" "$plat"); \
    curl -fsSL "https://ziglang.org/download/$ver/zig-$plat-$ver.tar.xz" -o /tmp/zig.tar.xz; \
    echo "$sha  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir -p /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    /opt/zig/zig version; \
    rm -f /tmp/zig.tar.xz /tmp/build.zig.zon

ENV ZIG=/opt/zig/zig
ENV CONTAINER_HOST=unix:///run/podman/podman.sock
WORKDIR /work

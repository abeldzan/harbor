#!/bin/sh
# Builds build/vm/root.erofs, the Linux VM's read-only root (Alpine with Docker and Harbor's guest programs), in an
# Alpine container through `docker` (Harbor's own, or any). Packages stay cached in the harbor-apk-cache volume,
# so a rebuild after a guest script change takes seconds.
set -eu
cd "$(dirname "$0")/.."
ALPINE=alpine:3.25
mkdir -p build/vm
docker run --rm -v "$PWD/vm:/src:ro" -v "$PWD/build/vm:/out" -v harbor-apk-cache:/rootfs/var/cache/apk \
    "$ALPINE" sh /src/rootfs.sh

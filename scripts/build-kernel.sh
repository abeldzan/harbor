#!/bin/sh
# Builds build/vm/kernel, the Linux VM's kernel (a raw arm64 Image), from kernel.org's source with
# vm/kernel/harbor_defconfig and vm/kernel/patches, in an Alpine container through `docker`.
#   scripts/build-kernel.sh            build
#   scripts/build-kernel.sh menuconfig  change the config interactively, then save it back (savedefconfig)
#   scripts/build-kernel.sh desktop    build build/vm/kernel-desktop instead, for Linux desktops: vm/kernel/desktop.config
#                                      on top, and a newer version (its virtio-gpu driver works with Mesa's Venus)
set -eu
cd "$(dirname "$0")/.."
VERSION=6.18.56
SHA256=4633bbda2ab95eaf2a7af4041236451d6759c72e6946265531af4b3aacefbf89
if [ "${1:-}" = desktop ]; then
    VERSION=7.3.9
    SHA256=0b4e36affa68dcfe85fee4575e1760060fbf5d47b1794d63f9509c1a5dcc34ae
fi
TARBALL=build/kernel/linux-$VERSION.tar.xz
mkdir -p build/kernel build/vm
if [ ! -f "$TARBALL" ]; then
    curl -fL -o "$TARBALL.part" "https://cdn.kernel.org/pub/linux/kernel/v${VERSION%%.*}.x/linux-$VERSION.tar.xz"
    mv "$TARBALL.part" "$TARBALL"
fi
echo "$SHA256  $TARBALL" | shasum -a 256 -c - >/dev/null || { echo "$TARBALL does not match its pinned sha256" >&2; exit 1; }
TTY=""
[ "${1:-}" = menuconfig ] && TTY="-it"
docker run --rm $TTY -v "$PWD/vm:/src" -v "$PWD/build:/build" -v harbor-apk-cache:/var/cache/apk \
    -v harbor-kernel-build:/work alpine:3.25 sh /src/kernel/build.sh "$VERSION" "${1:-build}"

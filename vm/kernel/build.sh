#!/bin/sh
# Builds the kernel inside an Alpine container: see scripts/build-kernel.sh. /src is the repo's vm folder, /build
# its build folder (the source tarball in, the Image out), /work a volume that keeps the tree between builds.
set -eu
VERSION=$1
MODE=${2:-build}
OUT=kernel PATCHES=$(ls /src/kernel/patches/*.patch)
# The desktops' kernel is newer: what the patch changes is a kernel parameter there (see harbor-desktop).
[ "$MODE" = desktop ] && OUT=kernel-desktop PATCHES=
printf 'https://dl-cdn.alpinelinux.org/alpine/v3.25/main\nhttps://dl-cdn.alpinelinux.org/alpine/v3.25/community\n' > /etc/apk/repositories
apk add -q -U --cache-dir /var/cache/apk build-base bc bison flex perl openssl-dev elfutils-dev linux-headers \
    xz findutils diffutils ncurses-dev patch bash

# A fresh tree when the version or the patches change; otherwise make rebuilds only what changed.
TREE=/work/linux-$VERSION
STAMP=$(cat $PATCHES /dev/null | sha256sum | cut -c1-16)
if [ "$(cat "$TREE/.harbor-patches" 2>/dev/null)" != "$STAMP" ]; then
    rm -rf "$TREE"
    tar -xJf "/build/kernel/linux-$VERSION.tar.xz" -C /work
    for p in $PATCHES; do patch -s -p1 -d "$TREE" < "$p"; done
    echo "$STAMP" > "$TREE/.harbor-patches"
fi
cd "$TREE"
cp /src/kernel/harbor_defconfig arch/arm64/configs/harbor_defconfig
make -s harbor_defconfig
if [ "$MODE" = desktop ]; then
    scripts/kconfig/merge_config.sh -m .config /src/kernel/desktop.config >/dev/null
    make -s olddefconfig
    # An option the kernel dropped (renamed, or a dependency is missing) would only show in a desktop that doesn't work.
    grep -E '^CONFIG_' /src/kernel/desktop.config | grep -v '=n$' | while read -r o; do grep -qxF "$o" .config || echo "not in the kernel: $o" >&2; done
fi

if [ "$MODE" = menuconfig ]; then
    make menuconfig
    make -s savedefconfig
    cp defconfig /src/kernel/harbor_defconfig
    echo "saved vm/kernel/harbor_defconfig"
    exit 0
fi

# Reproducible: no build time, user or host in the image.
export KBUILD_BUILD_TIMESTAMP="2026-01-01" KBUILD_BUILD_USER=harbor KBUILD_BUILD_HOST=harbor
make -s -j"$(nproc)" Image
cp .config "/build/kernel/config${OUT#kernel}"
cp arch/arm64/boot/Image "/build/vm/$OUT.part" && chmod 644 "/build/vm/$OUT.part"
mv "/build/vm/$OUT.part" "/build/vm/$OUT"
echo "$OUT: $(du -h "/build/vm/$OUT" | cut -f1) ($(make -s kernelrelease))"

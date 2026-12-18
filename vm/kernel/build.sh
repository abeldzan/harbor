#!/bin/sh
# Builds the kernel inside an Alpine container: see scripts/build-kernel.sh. /src is the repo's vm folder, /build
# its build folder (the source tarball in, the Image out), /work a volume that keeps the tree between builds.
set -eu
VERSION=$1
MODE=${2:-build}
printf 'https://dl-cdn.alpinelinux.org/alpine/v3.25/main\nhttps://dl-cdn.alpinelinux.org/alpine/v3.25/community\n' > /etc/apk/repositories
apk add -q -U --cache-dir /var/cache/apk build-base bc bison flex perl openssl-dev elfutils-dev linux-headers \
    xz findutils diffutils ncurses-dev patch bash

# A fresh tree when the version or the patches change; otherwise make rebuilds only what changed.
TREE=/work/linux-$VERSION
STAMP=$(cat /src/kernel/patches/*.patch | sha256sum | cut -c1-16)
if [ "$(cat "$TREE/.harbor-patches" 2>/dev/null)" != "$STAMP" ]; then
    rm -rf "$TREE"
    tar -xJf "/build/kernel/linux-$VERSION.tar.xz" -C /work
    for p in /src/kernel/patches/*.patch; do patch -s -p1 -d "$TREE" < "$p"; done
    echo "$STAMP" > "$TREE/.harbor-patches"
fi
cd "$TREE"
cp /src/kernel/harbor_defconfig arch/arm64/configs/harbor_defconfig
make -s harbor_defconfig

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
cp .config /build/kernel/config
cp arch/arm64/boot/Image /build/vm/kernel.part && chmod 644 /build/vm/kernel.part
mv /build/vm/kernel.part /build/vm/kernel
echo "kernel: $(du -h /build/vm/kernel | cut -f1) ($(make -s kernelrelease))"

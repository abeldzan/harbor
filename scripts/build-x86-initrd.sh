#!/bin/sh
# Builds build/vm/initrd-x86, what an x86-64 desktop boots through: FEX (`just fex`) and vm/desktop/x86-init.c, which
# makes the kernel run x86 programs with it.
set -eu
cd "$(dirname "$0")/.."
[ -f build/vm/fex ] || { echo "build/vm/fex is missing: run \`just fex\` first" >&2; exit 1; }
docker run --rm -v "$PWD/vm:/src:ro" -v "$PWD/build:/build" -v harbor-apk-cache:/var/cache/apk alpine:3.25 sh -euc '
    apk add -q --cache-dir /var/cache/apk gcc musl-dev
    mkdir /out && cd /out
    gcc -static -Os -Wall -Werror -s -o harbor-init /src/desktop/x86-init.c
    install -m 755 /build/vm/fex fex
    # Not compressed, so another initrd can follow it: the kernel takes both.
    printf "fex\nharbor-init\n" | cpio -o -H newc > /build/vm/initrd-x86.part
    chmod 644 /build/vm/initrd-x86.part'
mv build/vm/initrd-x86.part build/vm/initrd-x86
echo "initrd-x86: $(du -h build/vm/initrd-x86 | cut -f1)"

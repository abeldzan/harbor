#!/bin/sh
# Builds the VM's read-only root (/out/root.erofs) inside an Alpine container: see scripts/build-rootfs.sh.
# /src is the repo's vm folder; /rootfs/var/cache/apk is a volume that keeps downloaded packages between builds.
set -eu
R=/rootfs
CACHE=$R/var/cache/apk
# The image's default mirror (cdn.alpinelinux.org) has served indexes naming packages it then 404s.
printf 'https://dl-cdn.alpinelinux.org/alpine/v3.25/main\nhttps://dl-cdn.alpinelinux.org/alpine/v3.25/community\n' > /etc/apk/repositories
apk add -q -U --cache-dir $CACHE erofs-utils gcc musl-dev linux-headers

mkdir -p $R/etc/apk
cp -r /etc/apk/keys $R/etc/apk/
cp /etc/apk/repositories $R/etc/apk/
apk add -q -U --root $R --initdb --cache-dir $CACHE \
    alpine-baselayout alpine-release busybox busybox-suid musl apk-tools alpine-keys ca-certificates tzdata \
    docker docker-cli-buildx iptables ip6tables iproute2 tini e2fsprogs e2fsprogs-extra btrfs-progs btrfs-progs-extra util-linux-misc \
    nginx openssl socat

# Harbor's guest programs.
mkdir -p $R/usr/local/sbin
gcc -static -O2 -Wall -Werror -o $R/usr/local/sbin/harbor-relay /src/guest/harbor-relay.c
strip $R/usr/local/sbin/harbor-relay
# host.harbor.local's ports (see the file). Linux desktops get the same file from the app.
gcc -static -O2 -Wall -Werror -o /out/harbor-mac /src/guest/harbor-mac.c
strip /out/harbor-mac
install -m 755 /out/harbor-mac $R/usr/local/sbin/harbor-mac
install -m 755 /src/guest/harbor-init /src/guest/harbor-k3s $R/usr/local/sbin/
install -D -m 755 /src/guest/runc $R/usr/local/bin/runc  # adds the Mac's proxy to containers (see the file)
# The x86-64 translator harbor-init registers: built by `just fex` (scripts/build-fex.sh) into the same folder.
[ -f /out/fex ] || { echo "build/vm/fex is missing: run \`just fex\` first" >&2; exit 1; }
install -D -m 755 /out/fex $R/usr/local/bin/fex

echo harbor > $R/etc/hostname
# Mount points: the root is read-only, so each must exist in the image (the data disk, the Mac's shares).
mkdir -p $R/data $R/Users $R/Volumes $R/private $R/etc/rancher
mkdir -p $R/etc/docker $R/opt/containerd

# Reproducible: fixed timestamps, root-owned, and the package cache left out.
mkfs.erofs --quiet -zlz4hc,12 -T0 --all-root --exclude-regex='^var/cache/apk/.' /out/root.erofs.part $R
chmod 644 /out/root.erofs.part
mv /out/root.erofs.part /out/root.erofs
echo "root.erofs: $(du -h /out/root.erofs | cut -f1)"

#!/bin/sh
# Builds build/vm/video-arm64.so and video-x86_64.so, the video driver of Linux desktops (vm/desktop/video), in a
# container: Debian's C library is older than that of any system Harbor installs, so it loads in all of them.
set -eu
cd "$(dirname "$0")/.."
mkdir -p build/vm
docker run --rm -i -v "$PWD/vm/desktop/video:/src:ro" -v "$PWD/build/vm:/out" debian:12-slim sh -eu <<'S'
apt-get update -qq
apt-get install -y -qq --no-install-recommends gcc libc6-dev gcc-x86-64-linux-gnu libc6-dev-amd64-cross >/dev/null
# Only VA-API's headers (installed, they bring 200 MB with them) and the kernel's, which Debian has only for the other
# processor. They're the same for both.
cd /tmp && apt-get download -qq libva-dev && dpkg -x libva-dev*.deb x && mv x/usr/include /headers
cp -r /usr/x86_64-linux-gnu/include/drm /headers
for a in arm64:gcc x86_64:x86_64-linux-gnu-gcc; do
    ${a#*:} -O2 -Wall -Wno-parentheses -shared -fPIC -fvisibility=hidden -s -I/headers /src/driver.c /src/headers.c -o /out/video-${a%%:*}.so.part
    mv /out/video-${a%%:*}.so.part /out/video-${a%%:*}.so
done
S
cp vm/desktop/video/install.sh build/vm/video.sh
cp vm/desktop/trust.sh vm/desktop/shares.sh build/vm/
ls -l build/vm/video*

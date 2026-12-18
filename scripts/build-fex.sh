#!/bin/sh
# Builds build/vm/fex, the x86-64 translator the Linux VM runs amd64 programs with (FEX-Emu, a release pinned by
# commit, with vm/fex/patches), as one static binary, in an Ubuntu container through `docker`.
set -eu
cd "$(dirname "$0")/.."
TAG=FEX-2612.1
COMMIT=89de358992ff7d14a789010f320d067866d9697d
mkdir -p build/vm
docker run --rm -v "$PWD/vm:/src:ro" -v "$PWD/build:/build" -v harbor-fex-build:/work \
    ubuntu:24.04 sh /src/fex/build.sh "$TAG" "$COMMIT"

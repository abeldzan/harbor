#!/bin/sh
# Builds FEX inside an Ubuntu container: see scripts/build-fex.sh. /src is the repo's vm folder, /build its build
# folder (the binary out), /work a volume that keeps the source and build tree between builds.
set -eu
TAG=$1
COMMIT=$2
export DEBIAN_FRONTEND=noninteractive
apt-get -qq update
apt-get -qq install -y --no-install-recommends git ca-certificates cmake ninja-build clang lld llvm python3 \
    pkgconf libc6-dev libstdc++-14-dev patch >/dev/null

# A fresh tree when the release or the patches change; otherwise ninja rebuilds only what changed.
TREE=/work/FEX
STAMP="$COMMIT $(cat /src/fex/patches/*.patch | sha256sum | cut -c1-16)"
if [ "$(cat "$TREE/.harbor-stamp" 2>/dev/null)" != "$STAMP" ]; then
    rm -rf "$TREE"
    git clone -q -c advice.detachedHead=false --depth 1 --branch "$TAG" https://github.com/FEX-Emu/FEX.git "$TREE"
    [ "$(git -C "$TREE" rev-parse HEAD)" = "$COMMIT" ] || { echo "FEX $TAG is not commit $COMMIT" >&2; exit 1; }
    # Only what the emulator itself builds from: the test binaries and headers for thunks are large and unused.
    git -C "$TREE" submodule -q update --init --depth 1 External/vixl Source/Common/cpp-optparse External/fmt \
        External/xxhash External/jemalloc_glibc External/range-v3 External/unordered_dense External/rpmalloc \
        External/drm-headers External/tracy External/zydis
    for p in /src/fex/patches/*.patch; do patch -s -p1 -d "$TREE" < "$p"; done
    echo "$STAMP" > "$TREE/.harbor-stamp"
fi

# One static-pie binary: the kernel opens it once when Harbor registers it and runs it in every container, whose
# root has none of its libraries. Position-independent, so it loads clear of x86 programs at fixed addresses.
# Compiled for the M1, so it runs on every Apple silicon Mac (by default FEX tunes for the CPU it is built on); the
# code it generates for x86 programs still uses what the CPU it runs on has.
# A fresh configure each time (cached checks would outlive a change of flags here); ninja keeps what still holds.
rm -f /work/out/CMakeCache.txt
cmake -S "$TREE" -B /work/out -G Ninja -DCMAKE_BUILD_TYPE=Release -DTUNE_CPU=apple-m1 -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ -DUSE_LINKER=lld \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_EXE_LINKER_FLAGS="-static-pie" \
    -DBUILD_TESTING=OFF -DBUILD_FEXCONFIG=OFF -DBUILD_THUNKS=OFF -DENABLE_JEMALLOC_GLIBC_ALLOC=OFF \
    -DENABLE_OFFLINE_TELEMETRY=OFF -DENABLE_CCACHE=OFF >/dev/null
ninja -C /work/out FEX
llvm-strip -o /build/vm/fex.part /work/out/Bin/FEX
chmod 755 /build/vm/fex.part
mv /build/vm/fex.part /build/vm/fex
echo "fex: $(du -h /build/vm/fex | cut -f1) ($TAG)"

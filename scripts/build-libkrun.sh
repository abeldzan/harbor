#!/bin/sh
# Builds build/lib/libkrun.1.dylib (and include/libkrun.h), the VMM harbor-vm links: libkrun's source at a pinned
# commit with vm/libkrun/patches, built natively (Rust, and Xcode's clang for its bindings).
# scripts/build-desktop.sh builds another one through this, with a GPU: it sets the variables below.
set -eu
cd "$(dirname "$0")/.."
VERSION=v1.19.8
COMMIT=c4d283c233bc0ae1993c289ec2a1b4da2242f1f8
SRC=${SRC:-build/libkrun} LIB=${LIB:-build/lib/libkrun.1.dylib} INCLUDE=${INCLUDE:-build/lib/include}
mkdir -p build/lib "$INCLUDE"
[ -d "$SRC/.git" ] || git clone -q --depth 1 --branch "$VERSION" https://github.com/libkrun/libkrun.git "$SRC"
[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || { echo "$SRC is not libkrun $VERSION ($COMMIT)" >&2; exit 1; }
# Start from the pinned source each time (the downloaded sysroot and build outputs stay), then patch.
git -C "$SRC" reset -q --hard
git -C "$SRC" clean -qfd -- src
for p in vm/libkrun/patches/*.patch ${PATCHES:-}; do git -C "$SRC" apply "$PWD/$p"; done

TOOLCHAIN="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
export LIBCLANG_PATH="$TOOLCHAIN/usr/lib" BINDGEN_EXTRA_CLANG_ARGS="-isysroot $(xcrun --show-sdk-path)"
# The bindings' build scripts look for libclang next to themselves (make drops DYLD_* variables).
mkdir -p "$SRC/target/release/deps"
ln -sf "$LIBCLANG_PATH/libclang.dylib" "$SRC/target/release/deps/libclang.dylib"
# The guest's init is linked with lld: use the one Rust ships if there's none on PATH.
if ! command -v ld.lld >/dev/null; then
    mkdir -p build/lib/bin
    ln -sf "$(ls "$(rustc --print sysroot)"/lib/rustlib/*/bin/rust-lld | head -1)" build/lib/bin/ld.lld
    PATH="$PWD/build/lib/bin:$PATH"
fi
make -C "$SRC" BLK=1 NET=1 TIMESYNC=1 ${FEATURES:-}
# harbor-vm finds it next to itself (its rpath is @executable_path), in the app and in ~/.harbor/bin.
cp "$SRC/target/release/libkrun.1.19.8.dylib" "$LIB.part"
install_name_tool -id "@rpath/$(basename "$LIB")" "$LIB.part" 2>/dev/null
codesign -f -s - "$LIB.part" 2>/dev/null
mv "$LIB.part" "$LIB"
ln -sf "$(basename "$LIB")" "${LIB%.1.dylib}.dylib"
cp "$SRC"/include/libkrun.h "$INCLUDE/"
echo "Built $LIB"

#!/bin/sh
# Builds build/lib/libkrun.2.dylib (and include/libkrun.h), the VMM harbor-vm links: libkrun's source at a pinned
# commit with vm/libkrun/patches, built natively (Rust, and Xcode's clang for its bindings).
# scripts/build-desktop.sh builds another one through this, with a GPU: it sets the variables below.
set -eu
cd "$(dirname "$0")/.."
COMMIT=35010041be248e17d662730b1869d249151918e2  # v2.0.0
SRC=${SRC:-build/libkrun} LIB=${LIB:-build/lib/libkrun.2.dylib} INCLUDE=${INCLUDE:-build/lib/include}
mkdir -p build/lib "$INCLUDE"
[ -d "$SRC/.git" ] || git init -q "$SRC"
if [ "$(git -C "$SRC" rev-parse -q --verify HEAD)" != "$COMMIT" ]; then
    git -C "$SRC" fetch -q --depth 1 https://github.com/libkrun/libkrun.git "$COMMIT"
    git -C "$SRC" checkout -qf --detach "$COMMIT"
fi
# Start from the pinned source each time (the build outputs stay), then patch.
git -C "$SRC" reset -q --hard
git -C "$SRC" clean -qfd -- src
for p in vm/libkrun/patches/*.patch ${PATCHES:-}; do git -C "$SRC" apply "$PWD/$p"; done

TOOLCHAIN="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
export LIBCLANG_PATH="$TOOLCHAIN/usr/lib" BINDGEN_EXTRA_CLANG_ARGS="-isysroot $(xcrun --show-sdk-path)"
# The bindings' build scripts look for libclang next to themselves.
mkdir -p "$SRC/target/release/deps"
ln -sf "$LIBCLANG_PATH/libclang.dylib" "$SRC/target/release/deps/libclang.dylib"
# Without libkrun's own guest init: the kernel starts Harbor's.
(cd "$SRC" && cargo build --release --locked -p libkrun --features "ffi,blk,net${FEATURES:+,$FEATURES}")
# harbor-vm finds it next to itself (its rpath is @executable_path), in the app and in ~/.harbor/bin.
cp "$SRC/target/release/libkrun.dylib" "$LIB.part"
install_name_tool -id "@rpath/$(basename "$LIB")" "$LIB.part" 2>/dev/null
codesign -f -s - "$LIB.part" 2>/dev/null
mv "$LIB.part" "$LIB"
ln -sf "$(basename "$LIB")" "${LIB%.2.dylib}.dylib"
cp "$SRC"/include/libkrun.h "$INCLUDE/"
echo "Built $LIB"

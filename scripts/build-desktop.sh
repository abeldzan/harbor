#!/bin/sh
# Builds build/desktop: the libraries that run a Linux desktop (harbor-desktop links them, and loads them from next to
# itself). They are a libkrun of their own, with a GPU, sound and input, so the Docker VM's stays small; virglrenderer,
# which turns the guest's Vulkan into the Mac's; and libepoxy and MoltenVK, which Homebrew builds.
# Needs: brew install meson ninja pkgconf libepoxy molten-vk
set -eu
cd "$(dirname "$0")/.."
OUT=$PWD/build/desktop
BREW="$(brew --prefix)"
for f in opt/molten-vk/lib/libMoltenVK.dylib opt/libepoxy/lib/libepoxy.0.dylib bin/meson bin/ninja; do
    [ -e "$BREW/$f" ] || { echo "$BREW/$f is missing: brew install meson ninja pkgconf libepoxy molten-vk" >&2; exit 1; }
done
mkdir -p "$OUT/include"

VIRGL_COMMIT=3103c75cd1233587228c3c7a7c7d21e218c4582c
VIRGL=build/virglrenderer
if [ ! -d "$VIRGL/.git" ]; then
    git init -q "$VIRGL"
    git -C "$VIRGL" fetch -q --depth 1 https://gitlab.freedesktop.org/virgl/virglrenderer.git "$VIRGL_COMMIT"
fi
git -C "$VIRGL" checkout -q --force "$VIRGL_COMMIT" 2>/dev/null || git -C "$VIRGL" checkout -q --force FETCH_HEAD
[ "$(git -C "$VIRGL" rev-parse HEAD)" = "$VIRGL_COMMIT" ] || { echo "$VIRGL is not virglrenderer $VIRGL_COMMIT" >&2; exit 1; }
git -C "$VIRGL" clean -fdq src
git -C "$VIRGL" apply "$PWD/vm/desktop/virglrenderer.patch"
PREFIX=$PWD/build/virglrenderer-prefix
# Its build generates code with Python's mako.
[ -x build/venv/bin/mako-render ] || { python3 -m venv build/venv && build/venv/bin/pip install -q mako==1.3.10 pyyaml==6.0.3; }
export PATH="$PWD/build/venv/bin:$PATH"
[ -f "$VIRGL/build/build.ninja" ] || meson setup "$VIRGL/build" "$VIRGL" --prefix="$PREFIX" --libdir=lib -Dvenus=true \
    -Drender-server-mode=thread -Drender-server-worker=thread -Dbuildtype=release -Db_ndebug=false >/dev/null
ninja -C "$VIRGL/build" install >/dev/null

# The library libkrun has virglrenderer through, which doesn't know its Direct3D. libkrun.patch points to it here.
CRATE=build/rutabaga_gfx-0.1.90.crate
[ -f "$CRATE" ] || curl -fsSL -o "$CRATE" https://static.crates.io/crates/rutabaga_gfx/rutabaga_gfx-0.1.90.crate
echo "70cb7d48fd9a6b612304826130dfa1d777f4c31a956d42f1a4045d24c7dd172f  $CRATE" | shasum -a 256 -c - >/dev/null || { rm -f "$CRATE"; echo "$CRATE: checksum mismatch" >&2; exit 1; }
rm -rf build/rutabaga && mkdir build/rutabaga && tar -xf "$CRATE" -C build/rutabaga --strip-components 1
patch -s -p1 -d build/rutabaga < vm/desktop/rutabaga.patch

# The same pinned libkrun as the Docker VM's, with vm/desktop/libkrun.patch on top of its patches.
SRC=build/libkrun-desktop LIB=$OUT/libkrun-desktop.2.dylib INCLUDE=$OUT/include PATCHES=vm/desktop/libkrun.patch \
    FEATURES="gpu-virglrenderer,input,snd" PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$BREW/lib/pkgconfig" LIBRARY_PATH="$PREFIX/lib" \
    ./scripts/build-libkrun.sh

install -m 644 "$PREFIX/lib/libvirglrenderer.1.dylib" "$BREW/opt/libepoxy/lib/libepoxy.0.dylib" "$BREW/opt/molten-vk/lib/libMoltenVK.dylib" "$OUT/"
# All of them find each other next to themselves.
for f in libkrun-desktop.2 libvirglrenderer.1 libepoxy.0 libMoltenVK; do
    install_name_tool -id "@rpath/$f.dylib" "$OUT/$f.dylib" 2>/dev/null
    otool -L "$OUT/$f.dylib" | awk 'NR > 1 && $1 ~ /lib(epoxy|virglrenderer)\./ && $1 !~ /^@/ {print $1}' | while read -r dep; do
        install_name_tool -change "$dep" "@loader_path/$(basename "$dep")" "$OUT/$f.dylib" 2>/dev/null
    done
    codesign -f -s - "$OUT/$f.dylib" 2>/dev/null
done
mkdir -p "$OUT/licenses"
cp build/libkrun-desktop/LICENSE "$OUT/licenses/libkrun"
cp "$VIRGL/COPYING" "$OUT/licenses/virglrenderer"
cp "$BREW/opt/libepoxy/COPYING" "$OUT/licenses/libepoxy"
cp "$BREW/opt/molten-vk/LICENSE" "$OUT/licenses/MoltenVK"
echo "Built $OUT"

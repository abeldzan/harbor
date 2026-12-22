#!/bin/sh
# Builds build/desktop/windows: what gives Windows desktops the Mac's GPU. The driver in Windows (vm/windows-gpu) sends
# its Direct3D 11 to a virglrenderer that has it, UTM's, which hands it to DXMT, which draws it with Metal. Linux
# desktops keep their own virglrenderer (build-desktop.sh): this one has its name, and harbor-desktop finds it first.
# Needs: brew install meson ninja pkgconf libepoxy, and xcodebuild -downloadComponent MetalToolchain
set -eu
cd "$(dirname "$0")/.."
R=$PWD OUT=$PWD/build/desktop/windows
xcrun metal --version >/dev/null 2>&1 || { echo "Xcode has no Metal toolchain: xcodebuild -downloadComponent MetalToolchain" >&2; exit 1; }
[ -x build/venv/bin/mako-render ] || { python3 -m venv build/venv && build/venv/bin/pip install -q mako==1.3.10 pyyaml==6.0.3; }
export PATH="$R/build/venv/bin:$PATH"
source_of() {  # folder url commit
    [ -d "$1/.git" ] || git init -q "$1"
    [ "$(git -C "$1" rev-parse -q --verify HEAD)" = "$3" ] || { git -C "$1" fetch -q --depth 1 "$2" "$3" && git -C "$1" checkout -qf --detach "$3"; }
}

# DXMT makes shaders with LLVM 15, no other version: only its libraries, a few minutes the first time.
LLVM=build/llvm15
if [ ! -f "$LLVM/prefix/lib/libLLVMPasses.a" ]; then
    [ -x build/venv/bin/cmake ] || build/venv/bin/pip install -q cmake==3.31.10
    mkdir -p "$LLVM"
    for f in llvm:4ad8b2cc8003c86d0078d15d987d84e3a739f24aae9033865c027abae93ee7a4 cmake:8986f29b634fdaa9862eedda78513969fe9788301c9f2d938f4c10a3e7a3e7ea; do
        tar=$LLVM/${f%%:*}-15.0.7.src.tar.xz
        curl -fL -C - --progress-bar -o "$tar" "https://github.com/llvm/llvm-project/releases/download/llvmorg-15.0.7/$(basename "$tar")" || [ -f "$tar" ]
        echo "${f#*:}  $tar" | shasum -a 256 -c - >/dev/null || { rm -f "$tar"; echo "$tar: checksum mismatch" >&2; exit 1; }
        tar -xf "$tar" -C "$LLVM"
    done
    ln -sfn cmake-15.0.7.src "$LLVM/cmake"
    cmake -G Ninja -B "$LLVM/build" -S "$LLVM/llvm-15.0.7.src" -DCMAKE_INSTALL_PREFIX="$R/$LLVM/prefix" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DLLVM_HOST_TRIPLE=arm64-apple-darwin -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=On \
        -DLLVM_ENABLE_ZSTD=Off -DLLVM_ENABLE_ZLIB=Off -DLLVM_ENABLE_TERMINFO=Off -DLLVM_ENABLE_LIBXML2=Off -DLLVM_TARGETS_TO_BUILD= \
        -DLLVM_BUILD_TOOLS=Off -DLLVM_INCLUDE_TESTS=Off -DLLVM_INCLUDE_BENCHMARKS=Off -DLLVM_INCLUDE_EXAMPLES=Off >/dev/null
    ninja -C "$LLVM/build" install >/dev/null
    rm -rf "$LLVM/build"
fi

DXMT=build/dxmt
source_of $DXMT https://github.com/utmapp/dxmt 1fe2e752c98207518a99c9322482f63ebb9f0232
git -C $DXMT checkout -qf . && git -C $DXMT apply "$R/vm/desktop/dxmt.patch"
git -C $DXMT submodule update -q --init --depth 1 include/native/directx
[ -f $DXMT/build/build.ninja ] || meson setup $DXMT/build $DXMT -Dnative_llvm_path="$R/$LLVM/prefix" --buildtype release >/dev/null
ninja -C $DXMT/build >/dev/null

VIRGL=build/virglrenderer-3d
source_of $VIRGL https://github.com/utmapp/virglrenderer dd0652b13e589c4c124ea79123a3adcd85173f4f
git -C $VIRGL checkout -qf . && git -C $VIRGL apply "$R/vm/desktop/virglrenderer-windows.patch"
[ -f $VIRGL/build/build.ninja ] || PKG_CONFIG_PATH="$(brew --prefix)/lib/pkgconfig" meson setup $VIRGL/build $VIRGL --prefix="$R/build/virglrenderer-3d-prefix" \
    --libdir=lib -Dneptune=true -Drender-server-mode=thread -Drender-server-worker=thread -Dbuildtype=release -Db_ndebug=false >/dev/null
ninja -C $VIRGL/build install >/dev/null

rm -rf "$OUT" && mkdir -p "$OUT" build/desktop/licenses
install -m 755 build/virglrenderer-3d-prefix/lib/libvirglrenderer.1.dylib $DXMT/build/src/dxmt-native/libdxmt-native.dylib "$OUT/"
install_name_tool -id @rpath/libvirglrenderer.1.dylib -change "$(brew --prefix)/opt/libepoxy/lib/libepoxy.0.dylib" @rpath/libepoxy.0.dylib "$OUT/libvirglrenderer.1.dylib" 2>/dev/null
for f in "$OUT"/*.dylib; do strip -x "$f" 2>/dev/null; codesign -f -s - "$f" 2>/dev/null; done
cp $LLVM/llvm-15.0.7.src/LICENSE.TXT build/desktop/licenses/LLVM
{ echo "libdxmt-native.dylib is DXMT, https://github.com/utmapp/dxmt/tree/$(git -C $DXMT rev-parse HEAD), with vm/desktop/dxmt.patch, built by"
  echo "scripts/build-direct3d.sh of https://github.com/abeldzan/harbor. Another build of it can take its place."; echo
  cat $DXMT/LICENSE $DXMT/LICENSE.OLD $DXMT/COPYING.LIB; } > build/desktop/licenses/DXMT
cp $VIRGL/COPYING build/desktop/licenses/virglrenderer-windows
echo "Built $OUT"

#!/bin/sh
# Builds dist/Harbor.app (SwiftUI app, harbord, the hb command, harbor-vm with the Linux VM's guest scripts, and
# harbor-desktop, which runs Linux desktops) and ad-hoc signs it.
set -eu
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
# The app compares its own version with its Info.plist's (Updates.swift), so both are this one.
VERSION="$(sed -n 's/.*let version = "\([0-9.]*\)".*/\1/p' Sources/HarborCore/Paths.swift)"
[ -n "$VERSION" ] || { echo "Sources/HarborCore/Paths.swift has no version" >&2; exit 1; }
swift build -c "$CONFIG" --product Harbor
swift build -c "$CONFIG" --product harbord
swift build -c "$CONFIG" --product hb
swift build -c "$CONFIG" --product harbor-vm
swift build -c "$CONFIG" --product HarborVMHooks
swift build -c "$CONFIG" --product harbor-wim
swift build -c "$CONFIG" --product harbor-drives
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
APP=dist/Harbor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Harbor" "$APP/Contents/MacOS/Harbor"
cp "$BIN/harbord" "$APP/Contents/MacOS/harbord"
cp "$BIN/hb" "$APP/Contents/MacOS/hb"
cp "$BIN/harbor-vm" "$APP/Contents/MacOS/harbor-vm"
cp "$BIN/harbor-wim" "$APP/Contents/MacOS/harbor-wim"
cp "$BIN/harbor-drives" "$APP/Contents/MacOS/harbor-drives"
cp "$BIN/libHarborVMHooks.dylib" "$APP/Contents/MacOS/libHarborVMHooks.dylib"
# libkrun with Harbor's patches (vm/libkrun/patches): built by `just libkrun` (not in git).
[ -f build/lib/libkrun.2.dylib ] || { echo "build/lib/libkrun.2.dylib is missing: run \`just libkrun\` first" >&2; exit 1; }
cp build/lib/libkrun.2.dylib "$APP/Contents/MacOS/libkrun.2.dylib"
# What runs Linux desktops: built by `just desktop` (not in git).
for f in libkrun-desktop.2 libvirglrenderer.1 libepoxy.0 libMoltenVK; do
  [ -f "build/desktop/$f.dylib" ] || { echo "build/desktop/$f.dylib is missing: run \`just desktop\` first" >&2; exit 1; }
  cp "build/desktop/$f.dylib" "$APP/Contents/MacOS/$f.dylib"
done
# What gives Windows desktops the GPU: built by `just direct3d` (not in git).
[ -f build/desktop/windows/libdxmt-native.dylib ] || { echo "build/desktop/windows is missing: run \`just direct3d\` first" >&2; exit 1; }
cp -R build/desktop/windows "$APP/Contents/MacOS/windows"
swift build -c "$CONFIG" --product harbor-desktop  # it links them
cp "$BIN/harbor-desktop" "$APP/Contents/MacOS/harbor-desktop"
cp -R build/desktop/licenses "$APP/Contents/Resources/licenses"
# The docker CLI and its compose and buildx plugins (`just cli`, fetched here the first time; not in git).
[ -f build/bin/docker-buildx ] || ./scripts/fetch-docker-cli.sh
cp build/bin/docker build/bin/docker-compose build/bin/docker-buildx "$APP/Contents/MacOS/"
# The Linux VM's kernel and read-only root, and the desktops' kernel: built by `just kernel`, `just rootfs` and
# `just desktop` (not in git).
mkdir -p "$APP/Contents/Resources/vm"
for f in kernel root.erofs kernel-desktop initrd-x86 harbor-mac video-arm64.so video-x86_64.so; do
  [ -f "build/vm/$f" ] || { echo "build/vm/$f is missing: run \`just kernel\`, \`just rootfs\` and \`just desktop\` first" >&2; exit 1; }
  cp "build/vm/$f" "$APP/Contents/Resources/vm/$f"
done
cp vm/desktop/video/install.sh "$APP/Contents/Resources/vm/video.sh"
cp vm/desktop/trust.sh vm/desktop/shares.sh "$APP/Contents/Resources/vm/"
# What installs Windows: built by `just windows` (not in git).
[ -d build/vm/windows ] || { echo "build/vm/windows is missing: run \`just windows\` first" >&2; exit 1; }
cp -R build/vm/windows "$APP/Contents/Resources/vm/windows"
mv "$APP/Contents/Resources/vm/windows/licenses"/* "$APP/Contents/Resources/licenses/"
rmdir "$APP/Contents/Resources/vm/windows/licenses"
# The Linux kernels are GPL-2.0: the licence, and where the source they were built from is.
set -- $(grep -o '^ *VERSION=[0-9.]*' scripts/build-kernel.sh | cut -d= -f2)
{
  echo "Harbor's Linux kernels are Linux $1 (containers and machines) and Linux $2 (desktops), from"
  echo "https://cdn.kernel.org/pub/linux/kernel/, built by scripts/build-kernel.sh with the configuration and patches in"
  echo "vm/kernel of https://github.com/abeldzan/harbor. Linux is under the GNU General Public License, version 2:"
  echo
  tar -xOf "build/kernel/linux-$1.tar.xz" "linux-$1/LICENSES/preferred/GPL-2.0"
} > "$APP/Contents/Resources/licenses/linux"
cp Resources/harbor-vm.entitlements "$APP/Contents/Resources/harbor-vm.entitlements"
# Asset catalog: app icon and the accent color system controls (selection, sidebar icons) use.
xcrun actool Resources/Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --app-icon AppIcon --accent-color AccentColor \
  --output-partial-info-plist "$(mktemp -d)/assets.plist" >/dev/null
# SwiftPM resource bundles (SwiftTerm ships some) must sit next to the executable.
find "$BIN" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$APP/Contents/Resources/" \;
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Harbor</string>
  <key>CFBundleDisplayName</key><string>Harbor</string>
  <key>CFBundleIdentifier</key><string>dev.harbor.app</string>
  <key>CFBundleExecutable</key><string>Harbor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSAccentColorName</key><string>AccentColor</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Microsoft hands out Windows without TLS; WindowsSetup checks it. -->
  <key>NSAppTransportSecurity</key><dict><key>NSExceptionDomains</key><dict><key>dl.delivery.mp.microsoft.com</key>
    <dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict></dict></dict>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"
# harbor-vm and harbor-desktop need Hypervisor.framework and vmnet; signed after --deep so its entitlements stay.
codesign --force --sign - -i dev.harbor.vm --entitlements Resources/harbor-vm.entitlements "$APP/Contents/MacOS/harbor-vm"
codesign --force --sign - -i dev.harbor.desktop --entitlements Resources/harbor-vm.entitlements "$APP/Contents/MacOS/harbor-desktop"
# Runs as root and has Full Disk Access: the hardened runtime keeps other programs from running their code in it.
codesign --force --sign - -i dev.harbor.drives --options runtime "$APP/Contents/MacOS/harbor-drives"
# Re-seal the app over the re-signed programs (without --deep, which would strip its entitlements).
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"

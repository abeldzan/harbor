#!/bin/sh
# Builds build/vm/windows: what the app needs to install and run Windows (WindowsSetup.swift), besides Windows itself,
# which each user's app downloads from Microsoft. UEFI firmware (EDK2, as Ubuntu builds it), the virtio drivers for
# Windows on ARM that Red Hat builds and Microsoft signs, WinFsp, and Harbor's own files (vm/windows).
set -eu
cd "$(dirname "$0")/.."
OUT=build/vm/windows CACHE=build/windows-downloads
mkdir -p "$CACHE"
get() {  # url sha256 file
    [ -f "$CACHE/$3" ] || { curl -fL --progress-bar "$1" -o "$CACHE/$3.part" && mv "$CACHE/$3.part" "$CACHE/$3"; }
    echo "$2  $CACHE/$3" | shasum -a 256 -c - >/dev/null || { rm -f "$CACHE/$3"; echo "$3: checksum mismatch ($1)" >&2; exit 1; }
}
get https://launchpad.net/ubuntu/+archive/primary/+files/qemu-efi-aarch64_2025.11-3ubuntu7.4_all.deb \
    fff3b064b429b0c5f84d896dda60ec96e5747b206b4012b8f870cf994789e792 firmware.deb
get https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso \
    303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d virtio-win.iso
# What virtiofs.exe, from the drivers, shows the Mac's folders as drives through.
get https://github.com/winfsp/winfsp/releases/download/v2.2/winfsp-2.2.26323.msi \
    36ce01f9eedbbe6842b7fb4bedc79d7d4f71983e8aceb6877b46a07b331c7e19 winfsp.msi
get https://raw.githubusercontent.com/winfsp/winfsp/v2.2/License.txt \
    68ae2fa9d8e6110ebdc9a236beecf118e279f8a26530daf09c9e682c231f7879 winfsp-license.txt

[ ! -d "$OUT.part" ] || chmod -R u+w "$OUT.part"  # the disc's files are read-only
rm -rf "$OUT.part"
mkdir -p "$OUT.part/drivers" "$OUT.part/guest" "$OUT.part/licenses"
TMP=$(mktemp -d)
trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
tar -xOf "$CACHE/firmware.deb" data.tar.zst | tar -xf - -C "$TMP"
cp "$TMP/usr/share/qemu-efi-aarch64/QEMU_EFI.fd" "$OUT.part/firmware.fd"
# The rest of its 64 MB is zeros, which WindowsSetup adds.
head -c 786432 "$TMP/usr/share/AAVMF/AAVMF_VARS.fd" > "$OUT.part/firmware-vars.fd"
cp "$TMP/usr/share/doc/qemu-efi-aarch64/copyright" "$OUT.part/licenses/edk2"
# Not viosock: its driver waits forever for a reset that libkrun's device can't do.
for d in Balloon NetKVM viofs viogpudo vioinput viorng vioserial viostor; do
    # The disc has a file that's the same for Windows 10 and 11 only once, so both are unpacked.
    tar -xf "$CACHE/virtio-win.iso" -C "$TMP" --exclude '*.pdb' --exclude '*.md' "$d/*/ARM64"
    cp -R "$TMP/$d/w11/ARM64" "$OUT.part/drivers/$d"
done
tar -xOf "$CACHE/virtio-win.iso" virtio-win_license.txt > "$OUT.part/licenses/virtio-win"
cp vm/windows/* "$CACHE/winfsp.msi" "$OUT.part/guest/"
cp "$CACHE/winfsp-license.txt" "$OUT.part/licenses/winfsp"
(cd "$OUT.part/guest" && perl -pi -e 's/\r?\n/\r\n/' *.cmd *.ini *.ps1 *.txt)  # Windows' line ends
chmod -R u+w "$OUT.part"
rm -rf "$OUT"
mv "$OUT.part" "$OUT"
echo "Built $OUT"

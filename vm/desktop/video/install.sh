#!/bin/sh
# Puts Harbor's video driver where Linux's programs look for it. Runs as root in each Linux desktop, each time it starts
# (DesktopSetup.macNames), from the folder Harbor shares, so the driver is always the one that fits harbor-desktop.
here=$(dirname "$0")
put() {  # file, folder
    mkdir -p "$2" && ! cmp -s "$1" "$2/${1##*/}" || return 0
    cp "$1" "$2/.harbor" && mv "$2/.harbor" "$2/${1##*/}"
}
put "$here/harbor_drv_video.so" /usr/local/lib/harbor

# Snaps, as Firefox is in Ubuntu, have a Mesa of their own, too old for the Mac's GPU: they drew with the CPU, and then
# Firefox has the CPU do video too. That Mesa's snap takes another from the system in this folder, so it gets this
# system's, with the video driver. Only the snap for this version of Ubuntu: the libraries need its C library.
. /etc/os-release
v=$(echo "${VERSION_ID:-}" | tr -d .) lib=/usr/lib/$(uname -m)-linux-gnu
snap=/var/snap/mesa-$v/current/kernel-gpu-$v
if [ -d "$snap" ] && [ -e "$lib/libvulkan_virtio.so" ]; then
    for f in "$snap"/libgallium-*.so; do [ -e "$lib/${f##*/}" ] || rm -f "$f"; done
    for f in "$lib"/libgallium-*.so "$lib/libEGL_mesa.so.0" "$lib/libGLX_mesa.so.0" "$lib/libvulkan_virtio.so" /usr/share/glvnd/egl_vendor.d/50_mesa.json "$here/harbor_drv_video.so"; do put "$f" "$snap"; done
    put "$lib/gbm/dri_gbm.so" "$snap/gbm"
    echo '{"ICD": {"api_version": "1.4.0", "library_path": "libvulkan_virtio.so"}, "file_format_version": "1.0.1"}' > "$snap/virtio_icd.json"
    # The snap's gpu-*-provider-wrapper reads this, then adds its own folders.
    cat > "$snap/kernel-gpu-$v-provider-mangler" <<'M'
LD_LIBRARY_PATH=$COMPONENT_PATH${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
GBM_BACKENDS_PATH=$COMPONENT_PATH/gbm
__EGL_VENDOR_LIBRARY_DIRS=$COMPONENT_PATH
LIBVA_DRIVERS_PATH=$COMPONENT_PATH
export VK_DRIVER_FILES=$COMPONENT_PATH/virtio_icd.json
M
    touch "$snap/kernel-gpu-$v-sentinel"
fi

# What somebody set themselves stays. GStreamer uses only the drivers it knows unless it's told otherwise.
grep -q '^LIBVA_DRIVER_NAME=' /etc/environment && ! grep -q '^LIBVA_DRIVER_NAME=harbor$' /etc/environment && exit 0
for v in LIBVA_DRIVER_NAME=harbor LIBVA_DRIVERS_PATH=/usr/local/lib/harbor GST_VA_ALL_DRIVERS=1; do
    grep -qxF "$v" /etc/environment || { sed -i "/^${v%%=*}=/d" /etc/environment; echo "$v" >> /etc/environment; }
done
# Firefox turns this on only for graphics cards it knows. As a default, so its settings can turn it off.
mkdir -p /etc/firefox/defaults/pref && echo 'pref("media.hardware-video-decoding.force-enabled", true);' > /etc/firefox/defaults/pref/harbor.js

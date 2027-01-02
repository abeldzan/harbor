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

# fnOS's media service only uses graphics cards of the makers it knows, and does with AMD's what this driver can do. So
# that service finds the Mac's GPU as a card of AMD's in the list of PCI devices. So does the one that tells fnOS's home
# page and settings which cards there are, and nothing else. Their drivers look elsewhere, and see what it is. This is
# done as the services start, and only if that GPU is there.
if [ -x /usr/trim/bin/mediasrv ]; then
    cat > /usr/local/lib/harbor/fnos.sh <<'M'
#!/bin/sh
to=/run/harbor-fnos
# Both services come here, and the first one's list is the other's too: it mustn't go while one has it.
exec 9> $to.lock && flock 9
[ -e $to/env ] && exit
rm -rf $to
for gpu in /sys/class/drm/renderD*/device; do
    [ "$(cat "$gpu/vendor" "$gpu/device" | tr -d '\n')" = 0x1af40x1050 ] || continue
    # From here, since the service's last list may still be in the place of the system's.
    mkdir -p $to/pci && ln -s $(find /sys/devices -type d -name '????:??:??.?') $to/pci
    gpu=$(readlink -f "$gpu") card=$to/pci/${gpu##*/}
    rm "$card" && mkdir "$card" && ln -s "$gpu"/* "$card" && rm "$card/vendor" && echo 0x1002 > "$card/vendor"
    # Without a Vulkan driver, or with that layer, its Vulkan calls itself until it crashes. The driver has to stay loaded,
    # since threads that used it call it as they end.
    printf '%s\n' LIBVA_DRIVER_NAME=harbor LIBVA_DRIVERS_PATH=/usr/local/lib/harbor VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.json VK_LOADER_LAYERS_DISABLE='~implicit~' LD_PRELOAD=libvulkan_virtio.so > $to/env
    break
done
M
    mkdir -p /etc/systemd/system/mediasrv.service.d /etc/systemd/system/resmon_service.service.d
    cat > /etc/systemd/system/mediasrv.service.d/harbor.conf <<'M'
[Service]
ExecStartPre=-+/bin/sh /usr/local/lib/harbor/fnos.sh
EnvironmentFile=-/run/harbor-fnos/env
BindReadOnlyPaths=-/run/harbor-fnos/pci:/sys/bus/pci/devices
M
    grep -v ^EnvironmentFile /etc/systemd/system/mediasrv.service.d/harbor.conf > /etc/systemd/system/resmon_service.service.d/harbor.conf
    systemctl daemon-reload && systemctl try-restart mediasrv resmon_service
    echo "Done. Now turn on the GPU in fnOS's settings, where it's called AMD Device 1050."
fi

# What somebody set themselves stays. GStreamer uses only the drivers it knows unless it's told otherwise.
grep -q '^LIBVA_DRIVER_NAME=' /etc/environment && ! grep -q '^LIBVA_DRIVER_NAME=harbor$' /etc/environment && exit 0
for v in LIBVA_DRIVER_NAME=harbor LIBVA_DRIVERS_PATH=/usr/local/lib/harbor GST_VA_ALL_DRIVERS=1; do
    grep -qxF "$v" /etc/environment || { sed -i "/^${v%%=*}=/d" /etc/environment; echo "$v" >> /etc/environment; }
done
# Firefox turns this on only for graphics cards it knows. As a default, so its settings can turn it off.
mkdir -p /etc/firefox/defaults/pref && echo 'pref("media.hardware-video-decoding.force-enabled", true);' > /etc/firefox/defaults/pref/harbor.js

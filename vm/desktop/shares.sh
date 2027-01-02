#!/bin/sh
# Mounts the folders the Mac shares in a Linux that Harbor didn't set up: all in /mnt, and those that somebody chose a
# place for there too. Runs as root. Without "run" it has systemd do that from now on, each time the system starts.
# Harbor writes `places` beside it, with a line for each: the place, a tab, and the folder's name in /mnt.
here=$(cd "$(dirname "$0")" && pwd) tab=$(printf '\t')

if [ "$1" != run ] && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/harbor-shares.service <<'E'
[Unit]
Description=The folders your Mac shares
After=local-fs.target
[Service]
# From the folder that Harbor shares, so it's always the script that fits this Harbor.
ExecStart=/bin/sh -c 'mkdir -p /run/harbor-shares; mountpoint -q /run/harbor-shares || mount -t virtiofs harbor /run/harbor-shares; exec sh /run/harbor-shares/shares.sh run'
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
E
    systemctl daemon-reload && systemctl enable harbor-shares && systemctl restart harbor-shares && echo "Done. They're there each time this system starts."
    exit
fi

mountpoint -q /mnt || mount -t virtiofs Mac /mnt || exit 1
was=
while :; do
    now=$(cat "$here/places" 2>/dev/null)
    [ "$now" = "$was" ] || printf '%s\n' "$was" | while IFS=$tab read -r at name; do
        [ -z "$at" ] || printf '%s\n' "$now" | grep -qxF "$at$tab$name" || { mountpoint -q "$at" && umount -l "$at" && rmdir "$at"; }
    done
    was=$now
    # A NAS's storage can come late, or once somebody unlocks it. Until then its folder isn't there, and making that would
    # have what's written go to the system's disk. So only the last folder of a place is made.
    printf '%s\n' "$now" | while IFS=$tab read -r at name; do
        [ -n "$at" ] && [ -d "/mnt/$name" ] && [ -d "${at%/*}/" ] && ! mountpoint -q "$at" || continue
        [ -d "$at" ] || mkdir "$at"
        mount --bind "/mnt/$name" "$at" && echo "Mounted $at"
    done
    [ "$1" = run ] || { echo "Done, until this system restarts."; exit; }
    sleep 5
done

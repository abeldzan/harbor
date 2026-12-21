---
title: Memory and disk
description: What Harbor takes from your Mac, how to limit it, and how to get space back.
---
Harbor's VM takes memory as containers use it and gives back what they free within seconds. Set the limit in **Settings → Linux VM**.

{% include shot.html name="set-vm" height="1272" alt="The Linux VM settings: CPUs, memory limit, disk size and clean-up" %}

## The memory limit

It is a ceiling, not a reservation. A limit of 16 GB costs nothing while your containers use one. It starts at half your Mac's memory, up to 10 GB.

Lower it if a runaway build shouldn't be able to take more. Raise it if something in a container is killed for lack of memory. Changing it restarts the VM: running containers stop, and those with a restart policy come back.

Each [desktop]({{ '/guide/desktops/' | relative_url }}) has a limit of its own.

## The disk

Images, containers and volumes live in one file, `~/.harbor/vm/disk.img`. It takes space only as it fills. You can make its limit larger but not smaller.

## Get space back

In **Settings → Linux VM**, press **Remove…** beside **Images** to delete those no container uses, or beside **Build cache** to clear it.

Volumes are never removed for you. Delete them in **Volumes**.

The same from the terminal:

```sh
docker system df
docker image prune -a
docker builder prune
```

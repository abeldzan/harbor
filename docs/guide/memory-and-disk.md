---
title: Memory and disk
description: What Harbor takes from your Mac, how to limit it, and how to get space back.
---
Harbor's VM takes memory as containers use it and gives back what they free within seconds. Set the limit in **Settings → Resources**.

{% include shot.html name="set-resources" width=1120 height=758 alt="The Resources settings: CPUs, the memory limit and the disk, for Docker, Kubernetes and Linux machines" %}

## The memory limit

It is a ceiling, not a reservation. A limit of 16 GB costs nothing while your containers use one. It starts at half your Mac's memory, up to 10 GB.

Lower it if a runaway build shouldn't be able to take more. Raise it if something in a container is killed for lack of memory. Changing it restarts the VM: running containers stop, and those with a restart policy come back.

Each [desktop]({{ '/guide/desktops/' | relative_url }}) has a limit of its own.

## Turn Docker off

If you only use desktops, turn off **Docker** in **Settings → General**, and **Kubernetes** if it's on. Their cards leave the sidebar, the Linux VM they run in stops, and it takes no memory or CPU. Desktops keep running, with their names.

That stays so until you turn one on again. Your containers, images and volumes are all still there then. Kubernetes and Linux machines run on Docker, so while you have either, turning Docker off only hides it.

## The disk

Images, containers and volumes live in one file, `~/.harbor/vm/disk.img`. It takes space only as it fills. You can make its limit larger but not smaller.

## Get space back

In **Settings → Docker**, press **Remove…** beside **Unused images** to delete those no container uses, or beside **Build cache** to clear it.

Volumes are never removed for you. Delete them in **Volumes**.

The same from the terminal:

```sh
docker system df
docker image prune -a
docker builder prune
```

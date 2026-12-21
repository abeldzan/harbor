---
title: Move from Docker Desktop
description: Copy your images and volumes from Docker Desktop to Harbor, then bring your projects up.
---
Harbor and Docker Desktop can be open at the same time, so you can move without rushing. Published ports are the one thing they can't share: only one of them can answer on `localhost:8080`.

## Copy images and volumes

1. Start Docker Desktop and Harbor.
2. In Harbor, open **Settings → General** and press **Import Images and Volumes**.

Harbor copies every image, and each volume it doesn't already have. Nothing is removed from Docker Desktop.

## Bring your projects up

Containers aren't copied. Compose makes them again, using the volumes you just moved:

```sh
docker context use harbor
docker compose up -d
```

## Go back

Your old setup is untouched. Switch the context and you are where you were:

```sh
docker context use desktop-linux
```

## What is different

- Every container also has [a name]({{ '/guide/names/' | relative_url }}), so you can stop remembering ports.
- The memory setting is [a ceiling]({{ '/guide/memory-and-disk/' | relative_url }}), not an amount set aside.
- The Docker socket is at `~/.harbor/run/docker.sock`. Tools that follow the Docker context find it. For those that don't, set `DOCKER_HOST`:

```sh
export DOCKER_HOST=unix://$HOME/.harbor/run/docker.sock
```

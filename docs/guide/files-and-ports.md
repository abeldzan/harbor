---
title: Files and ports
description: Mount your Mac's files in containers, and reach published ports on localhost.
---
Two things make a container feel local: it sees your files, and you see its ports.

## Your Mac's files

`/Users`, `/Volumes` and `/private` are shared with the VM at the same paths, so a bind mount means what you expect:

```sh
docker run --rm -v "$PWD":/app -w /app node:22 npm test
```

Edits, new files and deletions on the Mac reach file watchers in the container. Hot reload works without polling.

## Published ports

`-p 8080:80` answers on `localhost:8080`, for TCP and UDP.

Other devices on your network can reach published ports too, as they can with Docker Desktop. To keep them on this Mac, turn off **Other devices can reach published ports** in **Settings → Network**.

A port you didn't publish is still reachable from your Mac, by [the container's name]({{ '/guide/names/' | relative_url }}) or its IP address.

## Proxies and certificates

Harbor uses your Mac's proxy settings, including a PAC file, and the certificate authorities your Mac trusts. Containers and builds get the proxy as well, unless they set their own.

---
title: x86 images
description: Run and build linux/amd64 images on Apple silicon.
---
Images made only for x86 (Intel and AMD processors) run next to your ARM ones. There is nothing to switch on:

```sh
docker run --rm --platform linux/amd64 debian uname -m
```

This prints `x86_64`. Builds take the same flag:

```sh
docker build --platform linux/amd64 -t my-app .
```

## How it works

Harbor translates x86 programs with [FEX](https://fex-emu.com), for both `linux/amd64` and `linux/386`. Translation costs speed, so use an ARM image when there is one. The app marks the containers it is translating.

## What doesn't work

Debuggers that use ptrace can't follow a translated program. Run the ARM build of what you're debugging.

[Machines]({{ '/guide/machines/' | relative_url }}) and [desktops]({{ '/guide/desktops/' | relative_url }}) can be x86 as well.

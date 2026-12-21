---
title: Machines
description: Make a Linux machine with your user and your Mac's files in it.
---
A Linux machine is a whole distribution you can keep: install things, leave, and come back to them. It has your user name, `sudo` without a password, and your Mac's files at `/Users`.

## Make one

Open **Machines**, press **+**, choose a distribution and press **Create**. Or, in the terminal:

```sh
hb new dev ubuntu
hb dev
```

The second command opens a shell in it. Type a command after the name to run only that:

```sh
hb dev uname -a
```

{% include clip.html name="machine" label="An Ubuntu machine's terminal in Harbor: checking the release, the user name, then installing a package" %}

## Distributions

| Name | What you get |
|---|---|
| `ubuntu` | Ubuntu 24.04 |
| `debian` | Debian 12 |
| `fedora` | Fedora 42 |
| `alpine` | Alpine 3.22 |
| `rocky` | Rocky Linux 9 |
| `opensuse` | openSUSE Tumbleweed |
| `arch` | Arch Linux, Intel only |

Add `--intel` to make an x86-64 one. It runs [through translation]({{ '/guide/intel/' | relative_url }}), so it is slower.

## Reach it

A web server in a machine called `dev` is at `dev.harbor.local`, on the port it listens on.

## What it is not

Machines are containers underneath, so they have no systemd. When you need services or a screen, make [a desktop]({{ '/guide/desktops/' | relative_url }}), which is a VM of its own.

Deleting a machine deletes everything in it except what lives in `/Users` and `/Volumes`, which is on your Mac.

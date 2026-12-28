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
| `arch` | Arch Linux, x86 only |

Add `--intel` to make an x86-64 one. It runs [through translation]({{ '/guide/intel/' | relative_url }}), so it is slower.

## Reach it

A web server in a machine called `dev` is at `dev.harbor.local`, on the port it listens on.

## Services

systemd runs a machine, so `systemctl` works and the services you enable start with it. In a machine called `dev`:

```sh
sudo apt install -y nginx
sudo systemctl enable --now nginx
```

nginx is at `dev.harbor.local`, and is back after `hb stop dev` and `hb start dev`. `hb logs dev` shows the machine start; `sudo journalctl -u nginx` shows what a service says.

These have no systemd, so start services by hand in them:

- Alpine machines, as Alpine doesn't use it.
- [Sandboxes](#sandboxes) made with `--no-files`: systemd needs a permission they don't get, to write to its own cgroups (Linux's groups of processes).
- Machines made before Harbor had it, and their snapshots. Make a new machine to get it.

## Sandboxes

For code you don't trust, from a download or an AI agent, a machine can be kept apart from your Mac:

```sh
hb new try alpine --temp --no-files --offline
```

| Option | What it does |
|---|---|
| `--temp` | It's deleted when it stops |
| `--no-files` | Your Mac's `/Users` and `/Volumes` aren't in it, and its servers that listen only on `127.0.0.1` don't answer it. It has no systemd |
| `--offline` | Once it's set up, it has no network: it reaches nothing, and nothing reaches it. Install what it needs before, in a machine without this |

`hb ls` shows which a machine has.

## Snapshots

A snapshot keeps what a machine has, to go back to it later:

```sh
hb snapshot dev before-upgrade
hb rollback dev before-upgrade     # the newest one, without a name
```

Rolling back makes the machine again as it was: what runs in it stops, and everything since is gone. It works even
once a `--temp` machine is gone. A snapshot holds the machine's own folders, not `/Users` or `/Volumes`, which are your
Mac's and don't go back. `hb snapshots` lists them with their sizes; `hb rm dev --snapshot before-upgrade` deletes one,
and deleting the machine deletes them all.

## What it is not

Machines are containers underneath: they share one Linux kernel, and can't mount disks or load kernel modules. When you need that or a screen, make [a desktop]({{ '/guide/desktops/' | relative_url }}), which is a VM of its own.

Deleting a machine deletes everything in it except what lives in `/Users` and `/Volumes`, which is on your Mac.

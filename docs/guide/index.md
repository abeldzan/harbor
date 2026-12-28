---
title: Install Harbor
description: Install Harbor with Homebrew and start your first container.
---
Harbor is a Mac app with its own Docker Engine inside. You need a Mac with Apple silicon and macOS 26.

## Install the app

```sh
brew install --cask abeldzan/tap/harbor
```

Open Harbor from Applications. It starts a small Linux VM in about two seconds, and the first start downloads nothing.

## Point Docker at it

In **Settings → General**, press **Use Harbor**. This makes a `harbor` Docker context and selects it, so `docker` in your terminal now talks to Harbor.

No `docker` command on this Mac yet? Press **Install** in the same place. Harbor carries `docker`, `docker compose` and `docker buildx`, and links them into `/usr/local/bin`. macOS asks for your password.

## Start something

```sh
docker run -d --name hello nginx
```

`hello` appears in the list. Press the compass button beside it to open its web page.

{% include shot.html name="info" alt="Harbor's main window: a list of running containers on the left, and the details of the selected one on the right" %}

## Turn on names

In **Settings → Domains**, press **Enable…** and give your password once. From then on every container has a name your whole Mac understands:

```sh
curl http://hello.harbor.local
```

[Names and HTTPS]({{ '/guide/names/' | relative_url }}) explains how the names are made.

> Harbor serves Docker, names and ports while it is open. Close the window and it carries on in the menu bar. Turn on **Open at login** to have it ready when you log in.

## Build it yourself

Harbor is open source. The [README]({{ site.repo }}#build-from-source) lists the build steps.

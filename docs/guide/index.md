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
>
> Quitting Harbor leaves containers, machines and desktops running. When you shut your Mac down, restart it or log out, Harbor first stops them cleanly, [as long as it's open]({{ '/guide/desktops/#run-a-server' | relative_url }}). Machines, and containers with a restart policy, start again when it next opens.

## Update

Harbor looks for a new version every hour. When there is one, it shows at the bottom of the sidebar and in the menu bar menu:

1. Press **Update**. Homebrew downloads and installs it while you go on working.
2. Press **Restart** when it suits you. Harbor quits and opens again as the new version. Containers, machines and desktops keep running, but `docker` commands in progress are cut off.

`brew upgrade --cask abeldzan/tap/harbor` in Terminal does the first step too.

The Linux VM keeps running through an update, so what's new in it comes when it next starts. **Restart Linux VM…** in the menu bar menu does that now, and stops running containers.

If you didn't install Harbor with Homebrew, the button is **View**, and opens the new version's page.

## Build it yourself

Harbor is open source. The [README]({{ site.repo }}#build-from-source) lists the build steps.

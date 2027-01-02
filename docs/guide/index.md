---
title: Install Harbor
description: Install Harbor with Homebrew, choose what you use, and start your first desktop or container.
---
Harbor runs Linux and Windows desktops, Linux machines, Docker and Kubernetes in one Mac app. You need a Mac with Apple silicon and macOS 26.

## Install the app

```sh
brew install --cask abeldzan/tap/harbor
```

Open Harbor from Applications. It starts a small Linux VM in about two seconds, and the first start downloads nothing.

## Choose what you see

{% include shot.html name="overview" alt="Harbor's Overview: a card each for Machines, Docker and Kubernetes in the sidebar, and everything that runs beside them" %}

The sidebar has a card each for **Machines**, **Docker** and **Kubernetes**, which shows what runs: a screen for each machine, and a bar for your containers and pods. Orange in a bar is what needs attention, and gray is what's stopped. Drag a card to move it. The water under the boat shows how much of your Mac's memory Harbor uses.

Turn off what you don't use with **Customize** at the sidebar's foot, or in **Settings → General**:

{% include shot.html name="set-general" width=1120 height=980 alt="The General settings: a switch each for Machines, Docker and Kubernetes, then opening at login and the menu bar" %}

For a desktop or a machine, press **+** in **Machines**: [Desktops]({{ '/guide/desktops/' | relative_url }}) and [Machines]({{ '/guide/machines/' | relative_url }}) go on from there. For Docker, read on.

## Point Docker at it

In **Settings → Docker**, press **Use Harbor**. This makes a `harbor` Docker context and selects it, so `docker` in your terminal now talks to Harbor.

No `docker` command on this Mac yet? Press **Install…** in **Settings → General**. Harbor carries `docker`, `docker compose` and `docker buildx`, and links them into `/usr/local/bin`. macOS asks for your password.

## Start a container

```sh
docker run -d --name hello nginx
```

`hello` appears under **Docker**. Press the compass button beside it to open its web page.

{% include shot.html name="info" alt="Harbor's main window: a list of running containers on the left, and the details of the selected one on the right" %}

## Turn on names

In **Settings → Network**, press **Turn On…** next to **Names** and give your password once. From then on every container has a name your whole Mac understands:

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

The Linux VM keeps running through an update, so what's new in it comes when it next starts. **Restart…** next to **Linux VM** in **Settings → Resources** does that now, and stops running containers.

If you didn't install Harbor with Homebrew, the button is **View**, and opens the new version's page.

## Build it yourself

Harbor is open source. The [README]({{ site.repo }}#build-from-source) lists the build steps.

---
title: Names and HTTPS
description: Reach containers by name from your Mac, with or without HTTPS.
---
Every container gets a name under `harbor.local`. It works in the browser, in `curl` and in any other program on your Mac, without publishing a port.

Press **Turn On…** once, next to **Names** in **Settings → Network**. Harbor adds one file, `/etc/resolver/harbor.local`, which tells macOS to ask Harbor about these names and nothing else.

{% include shot.html name="browser" height="1014" address="web.shop.harbor.local" alt="A web page opened as web.shop.harbor.local" %}

## How names are made

| What | Name |
|---|---|
| A container | `name.harbor.local` |
| A Compose service | `service.project.harbor.local` |
| A Linux machine or desktop | `name.harbor.local` |
| A Kubernetes service | `name.namespace.svc.harbor.local` |

## Which port

For web pages, none. If `api` serves pages on port 3000, `http://api.shop.harbor.local` opens it.

Everything else uses the port the program listens on, published or not:

```sh
psql -h db.shop.harbor.local -p 5432 -U postgres
```

## Names of your own

Add a label with one or more names. Put `@port` after a name to choose where it leads:

```yaml
services:
  app:
    image: my-app
    labels:
      dev.harbor.domains: "shop.harbor.local, admin.harbor.local@9000"
```

A name is letters, digits, dots, dashes and underscores. Harbor passes over any other.

## HTTPS

Names that serve web pages also answer on `https://`, those of Kubernetes services included. The certificate comes from an authority Harbor makes on your Mac, so browsers warn until you trust it.

Press **Trust…** in **Settings → Network** to do that once. The authority can only vouch for `harbor.local` names, and its key never leaves Harbor's VM.

{% include shot.html name="set-network" width=1120 height=812 alt="The Network settings: names, the HTTPS certificate and addresses" %}

## From inside a desktop

The same names work in a [desktop]({{ '/guide/desktops/' | relative_url }}), with the same ports: `http://api.shop.svc.harbor.local:8000` opens port 8000 of a Kubernetes service in its browser. They don't work in one [on your home network]({{ '/guide/desktops/#run-a-server' | relative_url }}), and may not in one from [your own ISO]({{ '/guide/desktops/#your-own-iso' | relative_url }}): the network service that Ubuntu and Fedora use doesn't ask Harbor for them by itself. Containers can't open connections to a desktop. Desktops trust Harbor's certificate by themselves: Linux ones from their next start (not [your own ISO]({{ '/guide/desktops/#your-own-iso' | relative_url }})), Windows ones made with Harbor 0.1.4 or later. In Linux that covers Firefox, Chrome, Chromium, Edge and Brave, also when you install them later; they may say they're managed by your organization, which is Harbor's setting. Flatpak and other browsers need the certificate imported in their settings. Windows' own `curl` needs `--ssl-no-revoke`.

## From inside a container

Compose service names work as usual, and `host.docker.internal` (or `host.harbor.local`) is your Mac. In a Linux [desktop]({{ '/guide/desktops/' | relative_url }}) that Harbor installed too.

`host.harbor.local:5173` reaches a server on your Mac at port 5173, even one that only listens on `127.0.0.1` or `::1`, as dev servers do. `localhost` stays the machine's own. Two kinds of server don't answer there: Harbor's own, such as the Docker API, and, from a [sandbox]({{ '/guide/machines/#sandboxes' | relative_url }}) made with `--no-files`, any that listens only on `127.0.0.1` or `::1`. **Settings → General → Machines reach this Mac's private servers** turns this off: then only servers that listen on every address answer.

---
title: When something breaks
description: Common problems with Harbor and what to do about them.
---
Start with what you see.

## docker can't connect

`Cannot connect to the Docker daemon` means Harbor isn't open, or Docker is pointed somewhere else. Open Harbor, then:

```sh
docker context use harbor
```

If it still fails, look for a `DOCKER_HOST` variable in your shell. It wins over the context.

## A name doesn't open

1. Check that **Names** is on in **Settings → Network**.
2. Ask macOS what it knows:

   ```sh
   dscacheutil -q host -a name web.shop.harbor.local
   ```

   An IP address means the name works, and the program behind it may still be starting. No answer means something else on your Mac is answering name lookups. A VPN is the usual reason.

Use `http://` the first time. Some browsers search for a bare name instead of opening it.

## The browser warns about a certificate

Press **Trust…** in **Settings → Network**, then restart the browser.

## A port is already in use

Another program has it, often a second Docker app. Find it:

```sh
lsof -nP -iTCP:8080 -sTCP:LISTEN
```

Once that program is gone, the port answers within half a minute, without restarting the container.

You can also use [the container's name]({{ '/guide/names/' | relative_url }}), which needs no published port.

## A container is killed with code 137

It ran out of memory. Raise the limit in **Settings → Resources**, or the container's own.

## A desktop's installation was interrupted

It can't be resumed. Delete it and make it again. What was downloaded is kept.

## Everything is stuck

Open **Settings → Resources** and choose **Restart…** from the menu next to **Linux VM**. Running containers stop, and those with a restart policy start again. If Harbor says that Docker isn't answering, this is what helps, and its lists and the menu bar menu have a button for it. One cause is a Mac without free space, so make some first.

The same menu has the VM's log. Include it if you [open an issue]({{ site.repo }}/issues), after checking that it holds nothing private.

## Known limits

- Alpine machines, [sandboxes]({{ '/guide/machines/' | relative_url }}#sandboxes) without your files, and machines made before Harbor had it have no systemd: `systemctl` doesn't work in them. Make a new machine to get it.
- In a machine, `systemd-resolved` is off, because Harbor does the names.
- Intel Macs aren't supported.
- Debuggers can't follow translated x86 programs.

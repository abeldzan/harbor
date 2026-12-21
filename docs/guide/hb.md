---
title: The hb command
description: Harbor from the terminal, from opening a shell to making a machine.
---
`hb` does the everyday things with short words. Install it in **Settings → General**. Harbor has to be open for it to work.

```sh
hb dev
```

This opens a shell in the machine `dev`.

## Every command

| Command | What it does |
|---|---|
| `hb MACHINE` | Open a shell in a machine |
| `hb MACHINE COMMAND` | Run one command in a machine |
| `hb ls` | List machines, containers and pods. Add `-a` for Kubernetes' own |
| `hb shell NAME` | Open a shell in a machine, container or pod |
| `hb run NAME COMMAND` | Run one command in any of them |
| `hb logs NAME` | Follow its logs |
| `hb open NAME` | Open its web page in your browser |
| `hb start NAME` | Start it. Also `stop` and `restart` |
| `hb rm NAME` | Delete a machine or container |
| `hb new NAME DISTRO` | Make a [machine]({{ '/guide/machines/' | relative_url }}). Ubuntu if you leave the distribution out |
| `hb new NAME SYSTEM --desktop` | Make a [desktop]({{ '/guide/desktops/' | relative_url }}) |

Add `--intel` to either `hb new` for an x86-64 one.

## Names

`NAME` is a name from `hb ls`. The start of a container's ID works too, and a pod can be `namespace/name`.

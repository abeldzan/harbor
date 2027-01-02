---
title: The hb command
description: Harbor from the terminal, from opening a shell to making a machine.
---
`hb` does the everyday things with short words. Install it in **Settings → General**, next to **Commands for Terminal**. Harbor has to be open for it to work.

```sh
hb dev
```

This opens a shell in the machine `dev`.

## Every command

| Command | What it does |
|---|---|
| `hb MACHINE` | Open a shell in a machine |
| `hb MACHINE COMMAND` | Run one command in a machine |
| `hb ls` | List machines, containers and pods. Add `-a` for Kubernetes' own, `--json` for programs |
| `hb shell NAME` | Open a shell in a machine, container or pod |
| `hb run NAME COMMAND` | Run one command in any of them |
| `hb debug NAME` | Open a shell with tools beside a running container, [even one without a shell]({{ '/guide/containers/#when-there-is-no-shell' | relative_url }}). `-c CONTEXT` for a container on another Docker context's host |
| `hb logs NAME` | Follow its logs. `-n 50` prints the last 50 lines and stops |
| `hb open NAME` | Open its web page in your browser |
| `hb urls` | List the addresses containers, Kubernetes services, machines and desktops answer on. Add a name for one of them, `-a` for Kubernetes' own services, `--json` for programs |
| `hb start NAME` | Start it. Also `stop` and `restart` |
| `hb rm NAME` | Delete a machine or container, and a machine's snapshots. `hb rm NAME --snapshot SNAPSHOT` deletes only that snapshot |
| `hb rename NAME NEW` | Rename a machine, which keeps its snapshots, or a desktop once it's shut down |
| `hb new NAME DISTRO` | Make a [machine]({{ '/guide/machines/' | relative_url }}). Ubuntu if you leave the distribution out. `--temp`, `--no-files` and `--offline` make it a [sandbox]({{ '/guide/machines/#sandboxes' | relative_url }}) |
| `hb snapshot NAME` | Keep what a machine has now, to [roll back]({{ '/guide/machines/#snapshots' | relative_url }}) to. `hb snapshots` lists them |
| `hb rollback NAME` | Make it again as it was at its newest snapshot, or the one named after it |
| `hb new NAME SYSTEM --desktop` | Make a [desktop]({{ '/guide/desktops/' | relative_url }}) |
| `hb new NAME --iso FILE` | Make one that starts from [your own ISO]({{ '/guide/desktops/#your-own-iso' | relative_url }}). `--in FOLDER` puts its disk there, such as on an external SSD |
| `hb export DESKTOP FILE` | Write a desktop that is shut down to one file, with its disks |
| `hb import FILE` | Make a desktop from one. Add a name to call it something else |
| `hb share DESKTOP FOLDER` | Share a folder of your Mac with a [desktop]({{ '/guide/desktops/' | relative_url }}), at once, and print where the desktop has it |
| `hb share DESKTOP FOLDER --at PLACE` | Have it at a place you choose, in a system from [your own ISO]({{ '/guide/desktops/#your-own-iso' | relative_url }}) |
| `hb shares` | List shared folders, or one desktop's with its name |
| `hb unshare DESKTOP FOLDER` | Stop sharing it. Nothing in it is deleted |
| `hb disk DESKTOP` | List its [disks]({{ '/guide/desktops/#virtual-disks' | relative_url }}). `add GB [FOLDER]` adds one, `use FILE` gives it one that's a file already, `move ID [FOLDER]` and `remove ID` do that |
| `hb screen DESKTOP ACTION` | See and use a desktop's screen ([below](#a-desktops-screen)) |
| `hb mcp` | Serve Harbor to AI agents ([below](#ai-agents)) |
| `hb skill` | Print the guide `hb mcp` gives AI agents |
| `hb version` | Print Harbor's version |

Add `--intel` to either `hb new` for an x86-64 one. A flag that a command doesn't know stops it, so a misspelled `--no-files` makes nothing.

`hb MACHINE` also reads a script: `hb dev < setup.sh`.

## Names

`NAME` is a name from `hb ls`. The start of a container's ID works too, and a pod can be `namespace/name`.

## A desktop's screen

`hb screen` looks at a [desktop]({{ '/guide/desktops/' | relative_url }})'s screen and uses its mouse and keyboard,
Windows' too, from a script or an agent. The desktop has to be on; Harbor's window doesn't have to be open.

```sh
hb screen win shot screen.png      # a picture of it, at most 1024×768
hb screen win click 590 786        # places are pixels of that picture
hb screen win type "notepad"
hb screen win key enter            # keys together are joined by +: ctrl+alt+t
```

| Action | What it does |
|---|---|
| `shot FILE.png` | Save a picture of the screen. Add `X Y WIDTH HEIGHT` for that part up close, from the screen's own pixels |
| `click X Y` | Click. Add `right` or `middle` for another button, `double` for a double click, and keys to hold, like `shift` or `ctrl+shift` |
| `move X Y` | Move the pointer |
| `drag X Y X2 Y2` | Press the left button, move, and let go |
| `scroll X Y up` | Turn the wheel 3 notches, or `down`, `left`, `right`, then how many |
| `type TEXT` | Type it, as a US keyboard does |
| `key KEYS` | Press each, like `ctrl+c`, `alt+tab`, `super`, `enter`, `f5` |

While Harbor shows the desktop, you see the agent at work: its own purple pointer glides to each place a moment before
it acts, a ring marks each click (two for a double click, an orange square for a right click), and a label names the
kind of action, the keys or what it types. `--intent WORDS` right after the desktop's name, or `intent` in the MCP
tools, puts a caption under the pointer, as `hb screen win --intent "Opening Notepad" click 590 786`. The pointer waits for you only while
Harbor shows the desktop; otherwise actions go at full speed.

`--shot FILE.png` right after the desktop's name saves a picture once the screen stops changing after the action, so
one command acts and shows the result, or says the screen didn't change. The MCP tools do this by themselves.

`--wait SECONDS` before `shot` waits, at most that long, for the screen to change and settle first: for an app that's
still opening or a page still loading, it answers as soon as it's there, rather than after a fixed sleep. If the screen
already changed since the last picture, it answers at once.

```sh
hb screen win key enter                     # opens the app found in the Start menu
hb screen win --wait 10 shot screen.png     # its window, once drawn
```

## AI agents

`hb mcp` serves all of this to an AI agent through MCP, and `hb skill` prints the guide agents read. [Connect an agent]({{ '/guide/agents/' | relative_url }}) has the setup for each agent, and [MCP tools]({{ '/guide/mcp/' | relative_url }}) lists every tool.

---
title: MCP tools
description: Every tool Harbor's MCP server gives an AI agent, and the hb command behind each.
---
Each tool is an `hb` command run for the agent, so it sees what you would see in a terminal. `NAME` is a name from `list`: a machine, a container or the start of its ID, or a pod as `namespace/name`.

## See

| Tool | What it does | Options |
|---|---|---|
| `guide` | Returns Harbor's skill: how machines, sandboxes, addresses and desktops work | |
| `list` | Lists machines, desktops, containers and pods as JSON: name, state, domain and more | `all`: Kubernetes' own pods too |
| `logs` | The last lines of a machine's, container's or pod's logs | `lines`: how many, 200 if left out |
| `urls` | The addresses containers, Kubernetes services, machines and desktops answer on, a line a port | `name`; `all`: Kubernetes' own services too |
| `shared_folders` | The Mac's folders each desktop has, and where | `name` |
| `snapshots` | A machine's snapshots, newest first, or every machine's | `name` |

## Run and manage

| Tool | What it does | Options |
|---|---|---|
| `run` | Runs a shell command in a machine, container or pod, and returns its output and exit status. A stopped machine is started first | `command`; `timeout_seconds`: 120 if left out, at most 3600 |
| `start`, `stop` | Start or stop a machine or container | |
| `restart` | Restart a machine, container or pod | |
| `delete` | Delete a machine or container. A machine's disk and snapshots go with it | |

Windows desktops, ones from your own ISO, and images without `sh`, can't run commands.

## Machines and sandboxes

| Tool | What it does | Options |
|---|---|---|
| `create_machine` | Makes a Linux machine with your user, `sudo` and a name under `harbor.local`. Takes a minute or more | `distro`: `ubuntu` if left out; `intel`; `temporary`; `files`; `network` |
| `snapshot` | Keeps what a machine has now | `snapshot`: its name, the time if left out |
| `rollback` | Makes a machine again as it was at a snapshot, even once it's gone | `snapshot`: the newest if left out |

For a [sandbox]({{ '/guide/machines/' | relative_url }}#sandboxes), the agent sets `temporary` to delete it when it stops, `files: false` to leave your Mac's `/Users` and `/Volumes` out, and `network: false` to cut it off once it's set up. A snapshot holds the machine's own folders, never `/Users` or `/Volumes`.

## Desktops

Places are pixels of the picture `desktop_screenshot` returns, at most 1024×768.

| Tool | What it does | Options |
|---|---|---|
| `share_folder` | Shares a folder of your Mac with a desktop, which can then change what's in it, and says where the desktop has it | `folder`: its whole path |
| `unshare_folder` | Stops sharing it. Nothing in it is deleted | `folder` |
| `desktop_screenshot` | A picture of the screen | `region`: a part up close, for small text; `wait`: seconds to wait, at most 30, for the screen to change and settle |
| `desktop_click` | Clicks at a place | `button`: `left`, `right` or `middle`; `double`; `keys`: held while it clicks, like `shift` |
| `desktop_move` | Moves the pointer | |
| `desktop_drag` | Presses the left button, moves to `to_x`, `to_y` and lets go | |
| `desktop_scroll` | Turns the wheel `up`, `down`, `left` or `right` | `notches`: 3 if left out |
| `desktop_type` | Types text into whatever has the focus, as a US keyboard does | |
| `desktop_key` | Presses keys: `ctrl+l` together, `alt+f4 enter` in turn | |

Every action also takes `intent`, a few words shown under the agent's pointer, and `screenshot`: `false` skips the picture it would answer with.

## The same from a terminal

| Tool | Command |
|---|---|
| `list` | `hb ls --json` |
| `run` | `hb run NAME sh -c 'COMMAND'` |
| `logs` | `hb logs NAME -n 200` |
| `urls` | `hb urls NAME` |
| `share_folder`, `unshare_folder` | `hb share DESKTOP FOLDER`, `hb unshare DESKTOP FOLDER` |
| `shared_folders` | `hb shares DESKTOP` |
| `start`, `stop`, `restart` | `hb start NAME`, `hb stop NAME`, `hb restart NAME` |
| `delete` | `hb rm -f NAME` |
| `create_machine` | `hb new NAME DISTRO`, with `--intel`, `--temp`, `--no-files`, `--offline` |
| `snapshot`, `rollback`, `snapshots` | `hb snapshot NAME`, `hb rollback NAME`, `hb snapshots` |
| `desktop_` tools | `hb screen DESKTOP ACTION` |

[The hb command]({{ '/guide/hb/' | relative_url }}) explains each.

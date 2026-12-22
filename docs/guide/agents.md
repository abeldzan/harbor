---
title: Connect an agent
description: Let Claude Code, Cursor, Codex, OpenCode and other AI agents use Harbor through MCP.
---
Harbor has an MCP server, `hb mcp`. Through it an AI agent can list what runs, run commands in a machine, container or pod, read logs, make sandboxes and roll them back, and see and use a desktop's screen, Windows' too.

## Before you start

Harbor has to be open, and the `hb` command installed: in **Settings → General**, press **Install**. It lands in `/usr/local/bin/hb`.

## Claude Code

```sh
claude mcp add harbor -- /usr/local/bin/hb mcp
```

Claude Code 2.1.331 and later also loads Harbor's skill from the server by itself, as `harbor:harbor`.

## OpenCode

In `~/.config/opencode/opencode.jsonc`:

```json
{ "mcp": { "servers": { "harbor": { "type": "local", "command": ["/usr/local/bin/hb", "mcp"] } } } }
```

Then give it the skill:

```sh
hb skill install ~/.config/opencode/skills
```

## Cursor, Codex, Claude Desktop and others

Add this to the agent's MCP settings:

```json
{ "mcpServers": { "harbor": { "command": "/usr/local/bin/hb", "args": ["mcp"] } } }
```

## The skill

`hb mcp` also serves a skill: a guide for the agent on how machines, sandboxes, addresses and desktops work, with the `hb` command behind each tool. An agent that reads it makes fewer wrong turns.

| How the agent gets it | What to do |
|---|---|
| From the MCP server | Nothing, in agents that take skills from servers |
| As a Claude Code skill | `hb skill install` puts it in `~/.claude/skills` |
| In another agent's skills folder | `hb skill install FOLDER` |
| As a tool | The MCP tool `guide` returns it |

`hb skill` prints it, if you want to read what your agent reads.

## What it can do

| To | Tools |
|---|---|
| See what there is | `list`, `logs` |
| Run a command | `run`, in a machine, container or pod |
| Turn things on and off | `start`, `stop`, `restart`, `delete` |
| Work in a sandbox | `create_machine`, `snapshot`, `rollback`, `snapshots` |
| Use a desktop | `desktop_screenshot`, `desktop_click`, `desktop_type`, `desktop_key` and more |

[MCP tools]({{ '/guide/mcp/' | relative_url }}) lists each one. [Agents on a desktop]({{ '/guide/agent-desktops/' | relative_url }}) shows how an agent works a screen.

## What to watch for

A machine has your Mac's `/Users`, so a command an agent runs there can change your files. For code you don't trust, have it make a [sandbox]({{ '/guide/machines/' | relative_url }}#sandboxes) without your files or the network.

Agents ask you before they run a tool unless you've told them not to. Harbor marks `run`, `delete`, `rollback` and the desktop actions as ones that can destroy something.

## After an update

An agent keeps the `hb mcp` it started with. After updating Harbor, restart the agent (for OpenCode, its server too) to get the new tools.

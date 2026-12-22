---
title: Agents on a desktop
description: How an AI agent sees and uses the screen of a Windows or Linux desktop, and what you see while it works.
---
An agent can use a [desktop]({{ '/guide/desktops/' | relative_url }}) the way a person does: look at the screen, click, type, and look again. It works on Windows 11 and on every Linux desktop. The desktop has to be on; Harbor's window doesn't have to be open.

{% include clip.html name="agent" %}

## Look, act, look

1. **Look.** `desktop_screenshot` returns a picture of the screen, at most 1024×768. Places for every other tool are pixels of that picture.
2. **Act once.** Click, type or press keys where the picture shows the target.
3. **Look at the answer.** Each action returns a new picture once the screen stops changing, or says it didn't change.

For text too small to read, `region` returns a part of the screen up close. For an app that is still opening or a page still loading, `wait` answers as soon as the screen has changed and settled, with no fixed sleep.

## What you see

While Harbor shows the desktop, you watch the agent at work:

- Its own purple pointer glides to each place a moment before it acts.
- A ring marks each click: two for a double click, an orange square for a right click.
- A label names the kind of action, the keys, or what it types.
- When the agent gives an `intent`, such as "Opening Notepad", it appears as a caption under the pointer.

The pointer waits for you only while Harbor shows the desktop. Otherwise actions go at full speed.

## Windows

Windows takes no commands, only the screen: `run` doesn't work there, so the agent does everything with the mouse and keyboard.

Keys go to whatever has the focus, so a careful agent looks first. `alt+f4` with no window focused opens Windows' shut-down dialog. `super` is the Windows key.

From Windows, your Mac is the desktop's gateway, `10.88.N.1`, for servers that listen on every address.

## Linux

In a Linux desktop `run` works too, as the desktop's user. It is faster and surer than clicking, so agents use the screen for what only the screen shows.

Your Mac is `host.harbor.local` there. `host.harbor.local:3000` reaches a server on your Mac's port 3000, even one that listens only on `127.0.0.1`, so an agent can open the app you're building in the desktop's browser.

## Keys and typing

| Write | To |
|---|---|
| `ctrl+shift+t` | Press keys together |
| `ctrl+a delete` | Press one after another |
| `ctrl`, `shift`, `alt`, `super` | Hold a modifier |
| `enter`, `tab`, `esc`, `backspace`, `delete`, `space` | Press a named key |
| `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `f1` to `f12` | Move, or press a function key |

`desktop_type` types what a US keyboard can, about 30 characters a second. A click can hold keys, as `shift` for a range.

## Without an agent

The same actions work from a script, as [`hb screen`]({{ '/guide/hb/' | relative_url }}#a-desktops-screen):

```sh
hb screen win --intent "Opening Notepad" click 590 786
hb screen win --wait 10 shot screen.png
```

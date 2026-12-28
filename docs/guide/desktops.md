---
title: Desktops
description: Install Ubuntu, Fedora, CachyOS, Omarchy or Windows 11 with a full desktop, in a window on your Mac.
---
A desktop is a Linux or Windows machine with a screen. Each one is a full VM with its own disk, sound and a network, and your Mac's GPU draws it.

{% include clip.html name="desktop" height=1040 label="Fedora's GNOME desktop in a Mac window: a text editor and a calculator are opened, dragged around and shown in the overview" %}

## Make one

1. Open **Machines**, press **+** and choose **Desktop**.
2. Choose a system, and a password for your user in Linux.
3. Press **Create**. Harbor downloads the system, installs it and starts it. You answer no more questions.

{% include shot.html name="sheet-desktop" alt="The New Machine sheet with Desktop chosen: name, system, processor, password, memory and disk" %}

| System | Desktop | Processor | Download |
|---|---|---|---|
| Ubuntu 26.04 | GNOME | ARM or x86 | 0.9 GB |
| Fedora 45 | GNOME | ARM or x86 | 0.6 GB |
| CachyOS | KDE Plasma | x86 | 0.6 GB |
| Omarchy 4.6 | Hyprland | ARM or x86 | 6 to 6.4 GB |
| Windows 11 Pro | Windows | ARM | 4.5 GB |

The download is kept, so a second one of the same system skips it. Installing also fetches packages, so keep your Mac online until it is done.

From the terminal:

```sh
hb new work fedora --desktop
```

## Windows

```sh
hb new win windows --desktop
```

Harbor downloads Windows 11 Pro from Microsoft and installs it. You bring your own licence. Its disk is at least 64 GB, which it takes on your Mac only as Windows fills it.

Your Mac's GPU draws Windows through a driver that Microsoft hasn't signed yet, so Windows runs in **test mode**: it says so in a corner of the screen, and accepts other drivers Microsoft hasn't signed. To keep Windows' protection against those, make it without the GPU: add `--no-gpu`, or turn the GPU off in the New Machine sheet.

`hb` can't run commands in Windows. It can [use its screen]({{ '/guide/hb/#a-desktops-screen' | relative_url }}).

## ARM or x86

Choose ARM. It runs at your Mac's own speed. Choose x86, the **Intel (x86-64)** switch, only for a program that has no ARM version: everything in an x86 desktop is translated, which is slower, and debuggers and AppArmor don't work there. CachyOS exists only for Intel.

## Use it

- It opens inside Harbor. **Open in Window** gives it a window of its own, which can go full screen.
- The Linux screen follows the size of the window.
- Copy on one side and paste on the other.
- It sees none of your Mac's files until you share a folder: **Settings**, then **Share a Folder…**, or `hb share work ~/Code` in the terminal. It has the folder at once, also while it runs: in the drive **Mac** in Files, which is `/media/<user>/Mac` in Linux and `Z:` in Windows.
- In Linux, `host.docker.internal` and `host.harbor.local` are your Mac: [its servers]({{ '/guide/names/#from-inside-a-container' | relative_url }}) answer there, even those only on `127.0.0.1`.
- The command button sends every shortcut to Linux, even the ones macOS would take.
- **Control** decides whether your mouse and keyboard reach it. Turn it off to watch: moving or scrolling over the screen then does nothing there. An AI agent acting on it turns it off, so you don't get in its way; turn it on to take over.
- Closing the window doesn't stop it. **Shut Down** does.

{% include shot.html name="desktop-in-app" alt="A Fedora desktop shown inside Harbor's main window, next to the list of machines" %}

## Video

Your Mac's media engine plays and exports video in Linux, in apps that use VA-API (Linux's way to video hardware): mpv, GStreamer, ffmpeg, and Firefox. A desktop you already have gets it the next time it starts.

| | H.264 | HEVC | VP9 | AV1 |
|---|---|---|---|---|
| Play | yes | yes, also 10-bit | yes, also 10-bit | M3 and later |
| Export | yes | yes, also 10-bit | on the CPU | on the CPU |

In an app's export settings, choose the encoder with **VAAPI** in its name. With ffmpeg:

```sh
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi -i in.mp4 -c:v h264_vaapi -b:v 10M out.mp4
```

ffmpeg can't write these straight into an `.mkv` file: export to `.mp4`, then `ffmpeg -i out.mp4 -c copy out.mkv`.

## Memory and disk

Memory is a limit: Linux takes what it uses, and the rest stays with your Mac. The disk file also grows only as Linux writes to it. Deleting a desktop deletes its disk, but never your files in `/Users` and `/Volumes`.

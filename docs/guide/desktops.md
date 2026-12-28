---
title: Desktops
description: Install Ubuntu, Fedora, CachyOS, Omarchy, Windows 11 or a Linux from your own ISO, such as a NAS, in a window on your Mac.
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

## Your own ISO

Any Linux for ARM that starts from an ISO can be a desktop: a NAS system, a server, a distribution Harbor doesn't have. For a NAS, all of it goes like this:

1. Open **Machines**, press **+** and choose **Your Own ISO**. Choose the file, or drop it there.
2. Turn on **On your home network** and **Start by itself**, and press **Create**. Both can wait: they're in its **Settings** too.
3. Install the system on its screen. The only disk there is the one Harbor made for it.
4. Press **Open** next to **Web page** in its **Settings**, or the compass above its screen, and set the system up there.
5. Add your hard drives under **Drives**, and restart it there. [Copy what's on them](#run-a-server) somewhere else first.

From the terminal:

```sh
hb new nas --iso ~/Downloads/nas-arm64.iso
```

Once the system is installed, it starts from its own disk (`/dev/vda`). If the installer comes up again, press **Remove…** next to **Installer** in its **Settings**.

- The ISO has to be for ARM: its name mostly says `arm64` or `aarch64`. Harbor refuses one for Intel processors.
- Harbor didn't set this system up, so `hb` can't run commands in it.
- To see [folders you share](#use-it) in it, run `sudo mount -t virtiofs Mac /mnt` there, or have **Settings** type it on its screen. That lasts until it restarts; the line `Mac /mnt virtiofs nofail 0 0` in its `/etc/fstab` keeps it.
- Your Mac is `10.88.N.1` in it, its gateway, where only servers that listen on every address answer. `host.harbor.local` doesn't work there, containers' names may not either, and it doesn't trust Harbor's certificate by itself.
- After your Mac has slept, its clock is behind until its own time service sets it. chrony does that for a large difference only with `makestep 1 -1` in its settings.
- To have its programs use your Mac's [media engine](#video), log in to its terminal on the **Screen** tab, press **Type on Its Screen** next to **Faster video** in **Settings**, and press Return. You can also copy the command. Do it again after Harbor updates. A service, such as a media server, may also need `LIBVA_DRIVER_NAME=harbor` and `LIBVA_DRIVERS_PATH=/usr/local/lib/harbor` in its environment.
- In fnOS, that command also sets up its own media service. Then turn on the GPU in fnOS's settings, where it's called **AMD Device 1050**. fnOS can't play standard (not HDR) video with picture subtitles, as Blu-rays have, while it's on.

## Run a server

These are in the **Settings** of every desktop, and make one that serves your home, such as a NAS.

**Start by itself** starts it each time Harbor opens. If Harbor doesn't open when you log in, **Turn On** below it changes that. **After a power cut** says whether it would come back with nobody there, and what's missing: the Mac has to start and log in by itself. In System Settings, that's **Start up automatically after a power failure** (Energy) and **Automatically log in as** (Users & Groups), which needs FileVault to be off. Then whoever takes your Mac can read its disk.

When you shut your Mac down, restart it or log out, Harbor shuts the desktops that run down first, which takes most of them a few seconds. Keep Harbor open for that; its window can be closed. If Harbor isn't open, macOS cuts their power, and what they hadn't written yet is lost. So it is with `sudo reboot` and `sudo shutdown` in the terminal, and when you hold the power button.

macOS waits 45 seconds for Harbor. If a desktop needs longer, such as Windows while it installs updates, macOS doesn't restart and says that Harbor failed to quit. Harbor goes on waiting and quits once the desktop is down; then restart again. If another app stops the restart, open Harbor again to have your desktops back.

**On your home network** puts it there, by Ethernet or Wi-Fi. Your router then gives it an address of its own, and phones, TVs and other computers reach it there. **Settings** shows the address once it's known. While it's on your network:

- Everyone on it reaches every port it opens, so set good passwords.
- By Wi-Fi, it joins whichever network your Mac is on. For a MacBook that travels, use Ethernet, or start it by hand.
- Your Mac doesn't go to sleep by itself while it runs. Closing the lid or choosing Sleep still stops it.
- `NAME.harbor.local` works on your Mac only.
- It can't use containers' names or `host.harbor.local`.

**Drives** gives it whole external drives, such as a NAS's hard drives. A NAS usually erases a drive to set up its storage, so copy what you need somewhere else first. Harbor shows what's on a drive, and asks before it gives one with files. Add them only once the system is installed: an installer can erase every drive it sees. While it runs, your Mac can't use them. Drives without a serial number, or with sectors of 4096 bytes, can't be used.

macOS asks for an administrator's password each time it starts with a drive. To have it start alone, such as after a power cut, turn on **Open without a password** under **Drives**:

1. Type the password once. Harbor installs a small helper that runs as an administrator and opens these drives, and no others. For a drive you add later, press **Allow…** there.
2. If Settings says that one step is left, press **Open Settings…** and turn on **Harbor Drives** under **Full Disk Access**. If it isn't in the list, drag it there from the Finder window that opens too.

The helper can't tell Harbor from other programs you run on this Mac. While the desktop is off, they could open these drives too, and change what's on them. Turn the switch off, take the drives away or delete the desktop, and the helper forgets them. It removes itself with the last one, so do that before you delete Harbor.

Harbor knows a drive by its name, size and serial number. Many USB docks and enclosures only tell a serial number of their own, so don't put another drive of the same size in one: Harbor would take it for the first. In the desktop, use a drive by its name in `/dev/disk/by-id`, which starts with its serial number and stays the same when you add or take away others.

It takes changes to its network, drives, processors and memory when you restart it in Harbor, not when it restarts by itself. **Settings** has a **Restart** button at the bottom when there are any.

## Move one to another Mac

Shut the desktop down, right-click it and choose **Export…**. You get one `.harbor` file, with its disk compressed. On the other Mac, press the import button above the list of machines. From the terminal:

```sh
hb export nas nas.harbor
hb import nas.harbor
```

Whoever has the file can read what's on the disk. The imported one starts out with none of the first Mac's shared folders, drives and network, and its network card has a new address, so set these again.

Only import files from people you trust. An imported Ubuntu, Fedora, CachyOS or Omarchy reaches [your Mac's servers](#use-it) as one you made does, and its accounts still have the passwords they had.

## ARM or x86

Choose ARM. It runs at your Mac's own speed. Choose x86, the **Intel (x86-64)** switch, only for a program that has no ARM version: everything in an x86 desktop is translated, which is slower, and debuggers and AppArmor don't work there. CachyOS exists only for Intel.

## Use it

- It opens inside Harbor. **Open in Window** gives it a window of its own, which can go full screen.
- The Linux screen follows the size of the window.
- Copy on one side and paste on the other.
- It sees none of your Mac's files until you share a folder: **Settings**, then **Share a Folder…**, or `hb share work ~/Code` in the terminal. It has the folder at once, also while it runs: in the drive **Mac** in Files, which is `/media/<user>/Mac` in Linux and `Z:` in Windows.
- In Linux that Harbor installed, `host.docker.internal` and `host.harbor.local` are your Mac: [its servers]({{ '/guide/names/#from-inside-a-container' | relative_url }}) answer there, even those only on `127.0.0.1`.
- The command button sends every shortcut to Linux, even the ones macOS would take.
- **Control** decides whether your mouse and keyboard reach it. Turn it off to watch: moving or scrolling over the screen then does nothing there. An AI agent acting on it turns it off, so you don't get in its way; turn it on to take over.
- Closing the window or quitting Harbor doesn't stop it. **Shut Down** does, and so does [shutting your Mac down](#run-a-server).

{% include shot.html name="desktop-in-app" alt="A Fedora desktop shown inside Harbor's main window, next to the list of machines" %}

## Video

Your Mac's media engine plays and exports video in Linux, in apps that use VA-API (Linux's way to video hardware): mpv, GStreamer, ffmpeg, and Firefox. A desktop you already have gets it the next time it starts.

| | H.264 | HEVC | VP9 | AV1 |
|---|---|---|---|---|
| Play | yes | yes, also 10-bit | yes, also 10-bit | M3 and later |
| Export | yes | yes, also 10-bit | on the CPU | on the CPU |

It can also resize video, as media servers do.

In an app's export settings, choose the encoder with **VAAPI** in its name. With ffmpeg:

```sh
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi -i in.mp4 -c:v h264_vaapi -b:v 10M out.mp4
```

ffmpeg can't write these straight into an `.mkv` file: export to `.mp4`, then `ffmpeg -i out.mp4 -c copy out.mkv`.

## Memory and disk

Memory is a limit: Linux takes what it uses, and the rest stays with your Mac. The disk file also grows only as Linux writes to it. Deleting a desktop deletes its disk, but never your files in `/Users` and `/Volumes`.

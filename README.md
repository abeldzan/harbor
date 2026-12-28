<p align="center"><img src="docs/assets/icon.png" width="96" alt=""></p>

# Harbor

Docker, Kubernetes, Linux and Windows on your Mac, in one native app. One small Linux VM runs the real Docker Engine
and, when you turn it on, Kubernetes. Linux machines, Linux desktops and Windows 11 each open in a window.

**[Website](https://harbor.abeldzan.dev/)** · **[Guide](https://harbor.abeldzan.dev/guide/)** · **[Releases](https://github.com/abeldzan/harbor/releases)** · **[Sponsor](https://github.com/sponsors/abeldzan)**

![Harbor's window: a compose project's containers, with one container's CPU and memory](docs/assets/media/up.webp)

## Install

```sh
brew install --cask abeldzan/tap/harbor
```

Harbor needs a Mac with Apple silicon and macOS 26. Open it from Applications, then press **Use Harbor** in
**Settings → General** so `docker` talks to it. [The guide](https://harbor.abeldzan.dev/guide/) takes it from there.

The app is ad-hoc signed and not notarized, so install it with Homebrew. macOS blocks a dmg you download by hand until
you run `xattr -dr com.apple.quarantine /Applications/Harbor.app`.

## What it does

- **[Docker](https://harbor.abeldzan.dev/guide/containers/)**: the real Docker Engine, so `docker`, `docker compose` and your scripts work
  unchanged. The app shows containers by compose project, with their info, stats, logs, a terminal and files.
- **[Names and HTTPS](https://harbor.abeldzan.dev/guide/names/)**: every container answers at `name.harbor.local`, and a compose service at
  `service.project.harbor.local`, without publishing a port.
- **[Files and ports](https://harbor.abeldzan.dev/guide/files-and-ports/)**: bind mounts from `/Users`, `/Volumes` and `/private` work at the same
  paths, file watchers see your edits, and published ports answer on localhost.
- **[x86 images](https://harbor.abeldzan.dev/guide/intel/)**: `linux/amd64` and `linux/386` images run and build beside arm64 ones.
- **[Kubernetes](https://harbor.abeldzan.dev/guide/kubernetes/)**: k3s on the same Docker, so pods use the images you build right away. Pods and
  services are reachable from the Mac.
- **[Linux machines](https://harbor.abeldzan.dev/guide/machines/)**: Ubuntu, Debian, Fedora, Alpine, Rocky, openSUSE or Arch, with your user and
  your Mac's files. systemd runs them (all but Alpine, and sandboxes without your files), so services you enable start with the machine.
- **[Linux desktops](https://harbor.abeldzan.dev/guide/desktops/)**: Ubuntu or Fedora (GNOME), CachyOS (KDE) or Omarchy (Hyprland), each a VM of
  its own, drawn by the Mac's GPU, for ARM or x86.
- **[Your own ISO](https://harbor.abeldzan.dev/guide/desktops/#your-own-iso)**: any Linux for ARM, such as a NAS system, with an address on your
  home network, your external drives, and a start by itself. One file moves it to another Mac.
- **[Windows 11](https://harbor.abeldzan.dev/guide/desktops/)**: Windows 11 Pro for ARM. Harbor downloads it from Microsoft and installs it by
  itself. It needs a licence of your own, and has sound, a shared clipboard and shared folders, but no 3D yet.
- **[AI agents](https://harbor.abeldzan.dev/guide/agents/)**: `hb mcp` lets Claude Code, Cursor, Codex and other agents manage machines and
  containers, and click, type and read the screen of a desktop. [Every tool](https://harbor.abeldzan.dev/guide/mcp/) is listed in the guide.
- **[The `hb` command](https://harbor.abeldzan.dev/guide/hb/)**: a shell in a machine, container or pod, and the everyday commands around it.
- **[Memory](https://harbor.abeldzan.dev/guide/memory-and-disk/)**: the VM takes memory only as containers use it and gives it back within
  seconds. The memory setting is a ceiling, not a reservation.
- **[Coming from Docker Desktop](https://harbor.abeldzan.dev/guide/docker-desktop/)**: Harbor copies your images and volumes across and removes
  nothing.

## Build from source

You need Xcode with its Metal toolchain, Rust, a running `docker` (Harbor or another), `gh` logged in, and:

```sh
brew install just gh meson ninja pkgconf libepoxy molten-vk
xcodebuild -downloadComponent MetalToolchain
```

The app needs every step below. `just test` needs none of them, only Xcode and `just`.

```sh
just libkrun                # libkrun with Harbor's patches, into build/lib (needs Rust and Xcode)
just cli                    # docker, compose and buildx for the app, into build/bin (bundling does it too)
just kernel                 # the VM's kernel, into build/vm (needs a running `docker`: Harbor or another)
just fex && just rootfs     # its x86 translator, then its root image (which carries it), into build/vm
just desktop                # what runs Linux desktops, into build/desktop and build/vm (after `just fex`; see the script for what it needs)
just direct3d               # what gives Windows desktops the GPU, into build/desktop (needs Xcode's Metal toolchain; builds LLVM the first time)
just windows                # what installs Windows: firmware and drivers, into build/vm (downloads 880 MB; `gh`, logged in, gets the GPU driver)
just                       # stop, rebuild and open the app (it hosts the daemon); `just stop` to quit
swift run harbord context   # or Settings → Use Harbor: creates and selects the `harbor` docker context
sudo sh -c "mkdir -p /etc/resolver && printf 'nameserver 127.0.0.1\nport 53\n' > /etc/resolver/harbor.local"
```

The app bundle carries the VM's kernel and a read-only root image (erofs: Alpine, Docker and Harbor's guest side),
so the first start downloads nothing and takes as long as any other, about two seconds. The VM boots from the root
image and keeps everything it writes (images, containers, volumes, k3s) on a sparse, compressed (btrfs) data disk,
`~/.harbor/vm/disk.img`; an app update replaces the root image and keeps the disk.

The VM keeps running when the app quits, with the kernel and root image it started from. After rebuilding either, or
`harbor-vm`, run `just`, then choose **Restart Linux VM…** from the menu bar icon. Running containers stop.

Headless alternative to the app: `just daemon` (it quits the app: run one or the other). `harbord stop` powers the VM
off, `harbord kubernetes on|off|reset` manages the cluster, `harbord sh CMD` runs a command in the VM.

`just dmg` packages the app as `dist/Harbor.dmg`.

## How it's built

Harbor is written in Swift and SwiftUI. The VM runs on [libkrun](https://github.com/containers/libkrun) and
Hypervisor.framework, and x86 programs are translated by [FEX](https://github.com/FEX-Emu/FEX).

- `Sources/harbor-vm`: the VM launcher (libkrun, plus a vmnet network for the VM and its containers).
- `Sources/harbor-desktop`: runs one Linux desktop (a libkrun of its own, with a GPU, sound and input) and draws its
  screen into surfaces the app shows (`Sources/HarborScreen` is the protocol between them). `Desktops.swift` and
  `DesktopSetup.swift` in HarborCore download, install and start them; each is a folder in `~/.harbor/desktops`.
  `vm/desktop` holds the changes to libkrun and virglrenderer, `vm/kernel/desktop.config` the kernel's.
  `vm/desktop/video` is their video driver (VA-API), for which `video.m` has the Mac's media engine decode, encode and resize.
  An x86 one runs the same arm64 kernel: `vm/desktop/x86-init.c` registers FEX before its own init starts.
- `WindowsSetup.swift` in HarborCore makes the disk that installs Windows; `vm/windows` is what runs inside it, and
  `Sources/harbor-wim` takes Windows out of Microsoft's image. Windows needs a machine like a PC: libkrun starts UEFI
  firmware (EDK2) instead of a kernel, with ACPI tables and the devices on PCI (in `vm/desktop/libkrun.patch`).
  `vm/windows-gpu` is its GPU driver, whose Direct3D the Mac draws with Metal.
- `vm/fex`: how FEX is built, Harbor's patches to it, and small x86-64 programs that check them (`tests`).
- `Sources/HarborNet`: the vmnet network both VM launchers use.
- `Sources/HarborVMHooks`: a library harbor-vm loads to tune libkrun's sockets (bigger send buffers and backlog).
- `vm/guest`: the guest side: init, k3s control, and `harbor-relay` (see below). `vm/rootfs.sh` packs it with Alpine
  into the root image; `vm/kernel` holds the kernel's config, patches and build script (kernel.org source, pinned).
- `vm/libkrun/patches`: Harbor's changes to libkrun (pinned upstream release, built by `scripts/build-libkrun.sh`).
  Free guest memory goes back to macOS in 16 KiB pieces, not only whole 2 MiB blocks: a piece is freed and its
  guest access revoked, and the guest's next touch takes it back. And libkrun drops its own mapping of
  guest RAM every 5 seconds, which macOS would otherwise count a second time for every page libkrun touched for
  I/O. Links and names with `..` don't lead out of a shared folder: the Mac's side doesn't follow them, only the guest
  does. Both libraries get these patches.
- `Sources/HarborCore`: the VM manager, the Docker API client, relays, DNS, Kubernetes.
- `Sources/Harbor`: the SwiftUI app.
- `docs`: the homepage and docs (Jekyll, served by GitHub Pages).

### Networking

The VM sits on its own vmnet network (10.87.0.0/16): the Mac is 10.87.0.1, the VM 10.87.0.2, Docker networks
10.87.1.0/24 and 10.87.128.0/17, pods 10.87.64.0/18, services 10.87.16.0/20. The VM answers ARP for all of them, so
the Mac reaches containers, pods and services directly. Harbor's DNS server (UDP :53) answers `*.harbor.local` for the
Mac and the VM, and forwards other names through macOS's resolver (VPN split DNS included).

The app itself never connects to those addresses: macOS would ask for Local Network permission. Everything it sends
the VM (the Docker socket, localhost ports, its own API calls and shell commands) goes over vsock to `harbor-relay` in
the guest, which connects to the target. The protocol frames data both ways and has the Mac close first, working
around two libkrun vsock quirks: it drops connections the Mac half-closes, and spins a CPU core on ones the guest
closes first.

## Licence

Harbor is under the [Apache License 2.0](LICENSE). The app also carries other projects' work, the Linux kernel
(GPL-2.0) among them; their licences are in the app's `Contents/Resources/licenses` folder.

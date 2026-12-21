# Harbor

A native macOS Docker app, in the style of OrbStack. One lightweight Linux VM ([libkrun](https://github.com/containers/libkrun)
on Hypervisor.framework) runs the real Docker Engine and, when turned on, Kubernetes (k3s). Written in Swift and SwiftUI.

**[Homepage](https://abeldzan.github.io/harbor/)** · **[Docs](https://abeldzan.github.io/harbor/guide/)** · `brew install --cask abeldzan/tap/harbor`

- **docker / docker compose**: the real dockerd, served on `~/.harbor/run/docker.sock`. Builds use its BuildKit.
- **Domains**: `name.harbor.local`, and `service.project.harbor.local` for compose. Each container has its own IP,
  reachable from the Mac; unpublished ports work too. Inside containers, compose service names and
  `host.docker.internal` (the Mac) resolve.
- **x86 images**: `linux/amd64` and `linux/386` images run and build next to arm64 ones, translated by FEX.
- **Ports**: published ports (TCP and UDP) answer on localhost, like Docker Desktop. So do Kubernetes LoadBalancer services.
- **Bind mounts**: `/Users`, `/Volumes` and `/private` are shared into the VM at the same paths (virtiofs). Edits,
  new files and deletions on the Mac reach file watchers in containers (inotify), so hot reload works.
- **docker CLI**: the app carries docker, compose and buildx; Settings → General links them in when no Docker is
  installed. The VM uses the Mac's proxy (a PAC file's too) and the certificate authorities it trusts, and keeps its
  clock after sleep. Containers and builds get the proxy too, unless they set their own.
- **From Docker Desktop**: Settings → General copies its images and volumes while it runs.
- **Kubernetes**: Settings → Kubernetes runs k3s on the same Docker (images you build are usable by pods right away).
  Pod, service and cluster DNS IPs are reachable from the Mac, and `harbor` becomes the kubectl context. Services are
  `name.namespace.svc.harbor.local` (a headless one's name answers with its pods, each also `pod.name.namespace…`).
- **Linux machines**: Ubuntu, Debian, Fedora, Alpine, Rocky, openSUSE or Arch, with your user (sudo, no password),
  your Mac's files at /Users, and `name.harbor.local`. A shell from the app's Terminal tab or `hb shell name`.
  No systemd: they're containers.
- **Linux desktops**: a machine can have a screen instead: Ubuntu or Fedora (GNOME), CachyOS (KDE) or Omarchy
  (Hyprland), drawn by the Mac's GPU, in the app or in a window of its own (full screen too). Each is a VM of its own
  with sound, a network, a shared clipboard and the Mac's files at /Users; its screen follows the window's size. It
  goes on when the window closes. Each comes for ARM or for Intel (x86-64), but CachyOS only for Intel: choose ARM
  unless a program needs Intel, as FEX translates everything an Intel one runs, which is slower. Debuggers (ptrace) and
  AppArmor don't work in those.
- **Windows**: Windows 11 Pro for ARM, as a desktop too. Harbor downloads it from Microsoft (4.5 GB) and installs it by
  itself; it needs a license of your own. Its screen follows the window's size, and Shut Down presses its power button.
  Programs made for Intel run through Windows' own translator. Windows *for* Intel can't run: FEX translates Linux
  programs, not a whole system. No sound, 3D, shared clipboard or shared files yet.
- **hb command**: `hb MACHINE` opens a shell in a Linux machine (`hb MACHINE CMD` runs one command), `hb shell NAME`
  in a container or pod too; `hb ls`, `hb run`, `hb logs`,
  `hb open`, `hb new`, `hb start|stop|restart|rm` do the rest, and `hb mcp` serves all that to AI agents (MCP). `hb` alone explains each. Settings → General installs it.
- **Memory**: the VM takes memory only as containers use it and gives back what they free within seconds.
  The memory setting is a ceiling, not a reservation.
- **App**: containers grouped by compose project, with Info / Stats / Logs / Terminal tabs, plus images, volumes,
  networks, pods and services.

## Setup

```sh
just libkrun                # libkrun with Harbor's patches, into build/lib (needs Rust and Xcode)
just cli                    # docker, compose and buildx for the app, into build/bin (bundling does it too)
just kernel                 # the VM's kernel, into build/vm (needs a running `docker`: Harbor or another)
just fex && just rootfs     # its x86 translator, then its root image (which carries it), into build/vm
just desktop                # what runs Linux desktops, into build/desktop and build/vm (after `just fex`; see the script for what it needs)
just windows                # what installs Windows: firmware and drivers, into build/vm (downloads 880 MB)
just                       # stop, rebuild and open the app (it hosts the daemon); `just stop` to quit
swift run harbord context   # or Settings → Use Harbor: creates and selects the `harbor` docker context
sudo sh -c "mkdir -p /etc/resolver && printf 'nameserver 127.0.0.1\nport 53\n' > /etc/resolver/harbor.local"
```

The app bundle carries the VM's kernel and a read-only root image (erofs: Alpine, Docker and Harbor's guest side),
so the first start downloads nothing and takes as long as any other, about two seconds. The VM boots from the root
image and keeps everything it writes (images, containers, volumes, k3s) on a sparse, compressed (btrfs) data disk,
`~/.harbor/vm/disk.img`; an app update replaces the root image and keeps the disk.

Headless alternative to the app: `swift run harbord` (run one or the other, not both). `harbord stop` powers the VM
off, `harbord kubernetes on|off|reset` manages the cluster, `harbord sh CMD` runs a command in the VM.

## Layout

- `Sources/harbor-vm`: the VM launcher (libkrun, plus a vmnet network for the VM and its containers).
- `Sources/harbor-desktop`: runs one Linux desktop (a libkrun of its own, with a GPU, sound and input) and draws its
  screen into surfaces the app shows (`Sources/HarborScreen` is the protocol between them). `Desktops.swift` and
  `DesktopSetup.swift` in HarborCore download, install and start them; each is a folder in `~/.harbor/desktops`.
  `vm/desktop` holds the changes to libkrun and virglrenderer, `vm/kernel/desktop.config` the kernel's.
  An Intel one runs the same arm64 kernel: `vm/desktop/x86-init.c` registers FEX before its own init starts.
- `WindowsSetup.swift` in HarborCore makes the disk that installs Windows; `vm/windows` is what runs inside it, and
  `Sources/harbor-wim` takes Windows out of Microsoft's image. Windows needs a machine like a PC: libkrun starts UEFI
  firmware (EDK2) instead of a kernel, with ACPI tables and the devices on PCI (in `vm/desktop/libkrun.patch`).
- `vm/fex`: how FEX is built, Harbor's patches to it, and small x86-64 programs that check them (`tests`).
- `Sources/HarborNet`: the vmnet network both VM launchers use.
- `Sources/HarborVMHooks`: a library harbor-vm loads to tune libkrun's sockets (bigger send buffers and backlog).
- `vm/guest`: the guest side: init, k3s control, and `harbor-relay` (see below). `vm/rootfs.sh` packs it with Alpine
  into the root image; `vm/kernel` holds the kernel's config, patches and build script (kernel.org source, pinned).
- `vm/libkrun/patches`: Harbor's changes to libkrun (pinned upstream release, built by `scripts/build-libkrun.sh`).
  Free guest memory goes back to macOS in 16 KiB pieces, not only whole 2 MiB blocks: a piece is freed and its
  guest access revoked, and the guest's next touch takes it back. And libkrun drops its own mapping of
  guest RAM every 5 seconds, which macOS would otherwise count a second time for every page libkrun touched for
  I/O.
- `Sources/HarborCore`: the VM manager, the Docker API client, relays, DNS, Kubernetes.
- `Sources/Harbor`: the SwiftUI app.
- `docs`: the homepage and docs (Jekyll, served by GitHub Pages).

## Networking

The VM sits on its own vmnet network (10.87.0.0/16): the Mac is 10.87.0.1, the VM 10.87.0.2, Docker networks
10.87.1.0/24 and 10.87.128.0/17, pods 10.87.64.0/18, services 10.87.16.0/20. The VM answers ARP for all of them, so
the Mac reaches containers, pods and services directly. Harbor's DNS server (UDP :53) answers `*.harbor.local` for the
Mac and the VM, and forwards other names through macOS's resolver (VPN split DNS included).

The app itself never connects to those addresses: macOS would ask for Local Network permission. Everything it sends
the VM (the Docker socket, localhost ports, its own API calls and shell commands) goes over vsock to `harbor-relay` in
the guest, which connects to the target. The protocol frames data both ways and has the Mac close first, working
around two libkrun vsock quirks: it drops connections the Mac half-closes, and spins a CPU core on ones the guest
closes first.

## Not yet

systemd in Linux machines.

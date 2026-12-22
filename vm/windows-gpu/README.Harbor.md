# Harbor's Windows GPU driver

Harbor's own build of the WDDM driver for the virtio GPU (`PCI\VEN_1AF4&DEV_1050`),
so Windows desktops draw on the Mac's GPU instead of the CPU, the way Linux
desktops already do.

## Where this comes from

The source in this directory is vendored, under its own licence (`LICENSE`,
3-clause BSD):

- The drivers derive from Red Hat's
  [virtio-win/kvm-guest-drivers-windows](https://github.com/virtio-win/kvm-guest-drivers-windows).
- The `viogpu3d` 3D driver and its Mesa user-mode wiring were added in
  [utmapp/viogpu-wddm](https://github.com/utmapp/viogpu-wddm); this tree is
  taken from its `neptune` branch at commit `d25bb08c`.

The BSD licence lets Harbor ship its own build as long as the copyright notices
stay, which they do.

Harbor ships `viogpudo` (the display-only driver) already, as a Microsoft-signed
binary from Red Hat's virtio-win ISO (see `scripts/build-windows.sh`). This tree
is for `viogpu3d`, the 3D driver, which no signed release carries, so Harbor
builds it itself. New Windows desktops get it; `viogpudo` stays as what they
fall back to.

## How it's built

The drivers need Windows, the Windows Driver Kit and Visual Studio, so GitHub
builds them, on x64 Windows runners:

- [`windows-gpu.yml`](../../.github/workflows/windows-gpu.yml): the kernel
  driver, `viogpu3d.sys`, alone.
- [`windows-gpu-umd.yml`](../../.github/workflows/windows-gpu-umd.yml): the
  user-mode Direct3D and Vulkan drivers, from a Mesa fork with `mesa.patch`
  (a flush waits for the GPU, or windows lose parts of what they drew), and the whole
  package, `viogpu3d-package-arm64`, signed with a test certificate made for
  that run. `scripts/build-windows.sh` puts it in the app; a new run needs its
  number and checksum there.

On the Mac, Direct3D 11 goes through UTM's virglrenderer and DXMT to Metal
(`scripts/build-direct3d.sh`). Linux desktops keep Harbor's own virglrenderer.

## How Windows loads it

Microsoft hasn't signed it, so Windows only loads it in test mode, which
`vm/windows/startnet.cmd` turns on and `setup.ps1` then installs it in. `hb new
NAME windows --desktop --no-gpu`, or the switch in the app, leaves both out.

## Still to do

- Have Microsoft sign it, which ends test mode.
- Programs for Intel don't get Direct3D: that needs an ARM64X user-mode driver.
- Direct3D 12 and Vulkan: DXMT has no Direct3D 12, and Windows isn't offered
  Venus.
- shortcut: the code still carries its upstream names (viogpu, Red Hat, virtio).

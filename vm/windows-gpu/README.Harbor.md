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
builds it itself.

## How it's built

The drivers need Windows, the Windows Driver Kit and Visual Studio, which the
Mac can't run, so they're built in CI on a Windows-on-Arm runner that already
carries the WDK: [`.github/workflows/windows-gpu.yml`](../../.github/workflows/windows-gpu.yml).

`build.bat` drives the build (see `README.md` for its options). The kernel
driver `viogpu3d.sys` compiles on its own; a full installable package also needs
the user-mode Direct3D driver from a Mesa fork, pointed to by `VIOGPU_UMD_DIR`.

## Still to do

- Build the user-mode Direct3D driver (Mesa) and assemble the package.
- Decide the host renderer: reuse Harbor's own virglrenderer
  (`vm/desktop/virglrenderer.patch`), which already drives the Mac's GPU for
  Linux, rather than a separate backend.
- shortcut: the code still carries its upstream names (viogpu, Red Hat, virtio).
  Rebrand to Harbor's own names once it builds and runs.
- Signing: the driver is Harbor's own, so it isn't Microsoft-signed. How it's
  loaded into Windows is settled separately; until then it's tested on a throwaway
  copy of a desktop.

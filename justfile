# Harbor tasks. `just` alone stops anything running, rebuilds the app, and opens it.

default: run

# Quit the app and any standalone harbord (the Linux VM and its containers keep running).
stop:
    -osascript -e 'quit app "Harbor"' 2>/dev/null
    -pkill -f 'Harbor.app/Contents/MacOS/Harbor'
    -pkill -f '/harbord'
    @echo "Harbor stopped"

# Stop, build the app bundle (release by default; `just run debug` for a quick build), and open it. The app runs the daemon itself.
run config="release": stop
    CONFIG={{config}} ./scripts/bundle.sh
    open dist/Harbor.app

# Faster debug build of the app.
dev: (run "debug")

# Run only the daemon in this terminal (no UI); Ctrl-C stops it.
daemon: stop
    swift build --product harbor-vm
    swift build --product HarborVMHooks
    swift run harbord

# Only what the tests use, so that they run on a fresh clone, without libkrun and the rest.
test:
    swift test --build-system swiftbuild --test-product HarborCoreTests

# Build the Linux VM's read-only root image (build/vm/root.erofs) in a container.
rootfs:
    ./scripts/build-rootfs.sh

# Build the Linux VM's kernel (build/vm/kernel) in a container.
kernel:
    ./scripts/build-kernel.sh

# Build FEX, the translator amd64 programs run through, as one static binary (build/vm/fex), in a container.
fex:
    ./scripts/build-fex.sh

# Download the docker CLI, compose and buildx the app carries (build/bin).
cli:
    ./scripts/fetch-docker-cli.sh

# Build libkrun with Harbor's patches (build/lib/libkrun.2.dylib).
libkrun:
    ./scripts/build-libkrun.sh

# Build what runs Linux desktops: its graphics libraries (build/desktop), kernel (build/vm/kernel-desktop), what
# x86-64 ones boot through (build/vm/initrd-x86, from `just fex`) and their video driver (build/vm/video-*.so); the last
# three in containers.
desktop:
    ./scripts/build-desktop.sh
    ./scripts/build-kernel.sh desktop
    ./scripts/build-x86-initrd.sh
    ./scripts/build-video-driver.sh

# Build what gives Windows desktops the Mac's GPU (build/desktop/windows).
direct3d:
    ./scripts/build-direct3d.sh

# Get what installs Windows: firmware and drivers (build/vm/windows). Downloads 880 MB the first time.
windows:
    ./scripts/build-windows.sh

# Build the app and package it as dist/Harbor.dmg: drag Harbor onto Applications to install.
dmg:
    CONFIG=release ./scripts/bundle.sh
    rm -rf dist/dmg dist/Harbor.dmg && mkdir dist/dmg
    ditto dist/Harbor.app dist/dmg/Harbor.app && ln -s /Applications dist/dmg/Applications
    hdiutil create -volname Harbor -srcfolder dist/dmg -format UDZO -ov dist/Harbor.dmg
    rm -rf dist/dmg

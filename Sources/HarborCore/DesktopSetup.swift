import Foundation

/// How each system gets onto a desktop's disk by itself, and how it boots.
enum DesktopSetup {
    struct Boot {
        var kernel: URL
        var initrd: URL? = nil
        var cmdline: String
        /// While it's being installed, the disks after the machine's own: read-only ones, then one to install on first.
        var installer: [URL] = []
        var scratch: URL? = nil
    }

    /// Files of the installation, deleted once the machine starts from its own disk.
    static let leftovers = ["answers.iso", "scratch.img", "installer-kernel", "installer-initrd", "installer.img"]

    /// Both consoles: the screen shows the boot, and console.log keeps it.
    static let consoles = "console=hvc0 console=tty0 loglevel=4"

    static func boot(_ d: Desktop, image: URL?, dir: URL, kernel: URL, x86Initrd: URL) throws -> Boot {
        let answers = dir.appendingPathComponent("answers.iso")
        // An x86-64 machine starts with vm/desktop/x86-init.c, which registers FEX. systemd-binfmt would unregister it.
        // AppArmor's rules for a program would stop FEX, which runs as that program, from reading what it needs itself.
        let consoles = consoles + (d.isX86 ? " rdinit=/harbor-init systemd.mask=systemd-binfmt.service systemd.mask=proc-sys-fs-binfmt_misc.automount systemd.mask=dracut-shutdown.service apparmor=0" : "")
        // Memory the machine frees goes back to the Mac within a second.
        let common = "rw page_reporting.page_reporting_delay_ms=250 \(macNames(d)) \(consoles)"
        let initrd = d.isX86 ? x86Initrd : nil
        guard d.system == "omarchy" else {
            // A cloud image, whose own boot loader and kernel aren't used.
            let root = switch d.system {
            // The boot's animation held it up for seconds.
            case "fedora": "/dev/vda\(d.isX86 ? 3 : 2) rootfstype=btrfs rootflags=subvol=root plymouth.enable=0 systemd.gpt_auto=0"
            case "cachyos": "/dev/vda3 rootfstype=btrfs systemd.gpt_auto=0"
            default: "/dev/vda1"
            }
            return Boot(kernel: kernel, initrd: initrd, cmdline: "root=\(root) \(common)", installer: image == nil ? [] : [answers])
        }
        guard let image else { return Boot(kernel: kernel, initrd: initrd, cmdline: "root=/dev/vda rootfstype=btrfs rootflags=subvol=@ \(common)") }
        var boot = Boot(kernel: dir.appendingPathComponent("installer-kernel"), initrd: dir.appendingPathComponent("installer-initrd"), cmdline: "",
                        installer: [image, answers], scratch: dir.appendingPathComponent("scratch.img"))
        let arch = d.isX86 ? "x86_64" : "aarch64"
        var files = [(boot.initrd!, "initramfs-linux-omarchy.img")]
        // Its own kernel only runs on Intel processors.
        if d.isX86 { boot.kernel = kernel } else { files.append((boot.kernel, "vmlinuz-linux-omarchy")) }
        for (file, member) in files {
            let first = d.isX86 ? "/bin/cat \(VM.quote(x86Initrd.path)) && " : ""
            let said = Daemon.shell("/bin/sh", ["-c", "{ \(first)/usr/bin/tar -xOf \(VM.quote(image.path)) arch/boot/\(arch)/\(member); } > \(VM.quote(file.path))"])
            guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size > 0 else { throw VM.Failure("Could not read \(image.lastPathComponent): \(said)") }
        }
        // The ISO's own arguments, and a unit that puts `finish` (from the shared folder) where the installer's last step is.
        boot.cmdline = "archisobasedir=arch archisosearchuuid=\(d.isX86 ? "2026-12-02-14-42-47-00" : "2026-12-02-14-04-47-00") copytoram=n initramfs_options=size=90% disablehooks=plymouth plymouth.enable=0 "
            + (d.isX86 ? "systemd.setenv=FEX_NEEDSSECCOMP=1 " : "")  // as `translator` does for the installed system
            + "systemd.wants=harbor.service systemd.set_credential_binary=systemd.extra-unit.harbor.service:\(Data(omarchyUnit.utf8).base64EncodedString()) \(consoles)"
        return boot
    }

    /// A unit that names the Mac in /etc/hosts at each start, as containers know it: host.docker.internal and
    /// host.harbor.local. The other names under harbor.local are asked of Harbor's DNS, on the Mac's address:
    /// systemd-resolved asks no server about a .local name unless it's told which.
    /// Then its TCP ports go through harbor-mac, from the folder Harbor shares (vm/guest/harbor-mac.c), so the Mac's
    /// loopback answers too; without nft, only what listens on every address does. The address comes along each time,
    /// as the machine's network can change between starts. That folder also has the driver that gives video to the Mac's
    /// media engine, which goes in place before anybody logs in (vm/desktop/video/install.sh), and
    /// Harbor's certificate authority (vm/desktop/trust.sh).
    static func macNames(_ d: Desktop) -> String {
        let mac = "10.88.\(d.net).1", relay = MacPorts.port + 1
        // On the Mac's network that server isn't there, and names that don't exist would wait for it.
        let dns = d.bridge != nil ? "" : #"ExecStartPre=-/bin/sh -c "cd /run/systemd && mkdir -p resolved.conf.d && printf '[Resolve]\nDNS=\#(mac)\nDomains=~\#(Harbor.domain)\n' > resolved.conf.d/harbor.conf && systemctl --no-block try-restart systemd-resolved""#
        // Root runs what's in the folder, so nobody may write there. Only this mount is read-only: with `-o ro` Linux would
        // have the installer's of the same folder (`reporting`) be that too.
        let line = "\(mac) host.docker.internal host.\(Harbor.domain) # harbor"
        let unit = """
            [Unit]
            Description=The Mac as host.docker.internal and host.\(Harbor.domain), with its ports
            Before=display-manager.service
            [Service]
            ExecStartPre=/bin/sh -c "sed -i '/ # harbor$$/d' /etc/hosts && echo '\(line)' >> /etc/hosts"
            \(dns)
            ExecStartPre=-/bin/sh -c "nft delete table ip harbor-mac 2>/dev/null; nft add table ip harbor-mac && nft add chain ip harbor-mac out '{ type nat hook output priority -100; }' && nft add rule ip harbor-mac out ip daddr \(mac) tcp dport != { 53, \(MacPorts.port) } redirect to :\(relay)"
            ExecStartPre=-/bin/sh -c "mkdir -p /run/harbor-mac && { mountpoint -q /run/harbor-mac || mount -t virtiofs harbor /run/harbor-mac && mount -o remount,bind,ro /run/harbor-mac; } && sh /run/harbor-mac/video.sh; sh /run/harbor-mac/trust.sh"
            ExecStart=/run/harbor-mac/harbor-mac \(relay) \(mac) \(MacPorts.port)
            Restart=on-failure
            RestartSec=5

            """
        return "systemd.wants=harbor-mac.service systemd.set_credential_binary=systemd.extra-unit.harbor-mac.service:\(Data(unit.utf8).base64EncodedString())"
    }

    /// What Mesa needs to draw with the Mac's GPU: its OpenGL on top of its Vulkan (Venus), which the VM passes on. The
    /// versions are what the applications need (Blender: 4.3); MoltenVK lacks a few features Mesa wants before it offers them
    /// itself. Newer versions have more that is missing. The extension is a part of 3.3 that Mesa leaves out, as the Mac has
    /// only its common formats: without it, what an application stores that way, such as Blender its normals, reads as zeros.
    static let graphics = ["MESA_LOADER_DRIVER_OVERRIDE=zink", "MESA_GLES_VERSION_OVERRIDE=3.0", "MESA_GL_VERSION_OVERRIDE=4.3",
                           "MESA_EXTENSION_OVERRIDE=+GL_ARB_vertex_type_2_10_10_10_rev"]

    /// A script's first lines: the folder it shares with Harbor, where it says what it's doing and how it ended.
    static let reporting = """
        set -eu
        mkdir -p /run/harbor
        mountpoint -q /run/harbor || mount -t virtiofs harbor /run/harbor
        stage() { echo "$1" > /run/harbor/stage; }
        trap 'r=$?; [ $r = 0 ] || { tail -n 3 /var/log/harbor-setup.log > /run/harbor/error; sync; poweroff; }' EXIT
        exec >> /var/log/harbor-setup.log 2>&1

        """

    /// What the Mac shares in /media/<user>/<its tag>, where Files shows it as a drive: "Mac", which has the folders of
    /// the desktop's settings in it (Desktops.linkShares), and in older desktops each of those by its own tag. Older
    /// desktops have all of the Mac's, where they are on the Mac, and a link to the user's own in their home. A missing
    /// share doesn't hold up the boot.
    static func mounts(_ d: Desktop, _ root: String = "") -> String {
        let at = root.isEmpty ? "" : "/\(root)"
        let shares = """
            cat > \(at)/usr/local/bin/harbor-shares <<'E'
            #!/bin/sh
            for f in /sys/fs/virtiofs/*/tag; do
                tag=$(cat "$f")
                case $tag in harbor|Users|Volumes) continue ;; esac
                mkdir -p "/media/\(d.user)/$tag"
                mountpoint -q "/media/\(d.user)/$tag" || mount -t virtiofs "$tag" "/media/\(d.user)/$tag"
            done
            E
            chmod 755 \(at)/usr/local/bin/harbor-shares
            printf '[Unit]\\nDescription=Mount the folders the Mac shares\\nAfter=local-fs.target\\n[Service]\\nType=oneshot\\nExecStart=/usr/local/bin/harbor-shares\\n[Install]\\nWantedBy=multi-user.target\\n' > \(at)/etc/systemd/system/harbor-shares.service
            mkdir -p \(at)/etc/systemd/system/multi-user.target.wants
            ln -sf /etc/systemd/system/harbor-shares.service \(at)/etc/systemd/system/multi-user.target.wants/

            """
        guard d.sharesFiles else { return shares }
        return shares + """
            mkdir -p \(at)/Users \(at)/Volumes
            printf 'Users /Users virtiofs nofail 0 0\\nVolumes /Volumes virtiofs nofail 0 0\\n' >> \(at)/etc/fstab
            ln -sfn \(VM.quote(NSHomeDirectory())) \(at)/home/\(d.user)/Mac

            """
    }

    /// FEX runs an x86-64 machine's programs (vm/desktop/x86-init.c). It has seccomp filters, which snaps and many services
    /// can't do without, but only when asked.
    static func translator(_ d: Desktop, _ root: String = "") -> String {
        guard d.isX86 else { return "" }
        return "mkdir -p \(root)/usr/local/share/fex-emu; echo '{\"Config\":{\"NeedsSeccomp\":\"1\"}}' > \(root)/usr/local/share/fex-emu/Config.json\n"
    }

    static var timezone: String { TimeZone.current.identifier }

    /// What its installation asks for, as files.
    static func answers(_ d: Desktop, password: String, key: String) throws -> [(String, String)] {
        switch d.system {
        case "omarchy": try omarchy(d, password: password)
        case "fedora": try fedora(d, password: password, key: key)
        case "cachyos": try cachyos(d, password: password, key: key)
        default: try ubuntu(d, password: password, key: key)
        }
    }

    // MARK: Ubuntu

    /// Ubuntu's cloud image has no desktop. cloud-init, which it carries, makes the user and runs the script that adds
    /// it. Harbor's kernel boots it: Ubuntu's own can't use the GPU yet.
    static func ubuntu(_ d: Desktop, password: String, key: String) throws -> [(String, String)] {
        let script = reporting + translator(d) + """
            export DEBIAN_FRONTEND=noninteractive
            # The disk is new: if this is cut off it starts over, so dpkg needn't wait for each file to be on it.
            echo force-unsafe-io > /etc/dpkg/dpkg.cfg.d/harbor
            stage "Getting the list of packages"
            for i in 1 2 3 4 5; do apt-get update && break; sleep 3; done
            # Harbor's kernel runs this machine. With Ubuntu's still there, its tools would set up a boot they can't. (The boot loader
            # stays: apt calls it essential, and it does nothing here.)
            apt-get purge -y $(dpkg-query -W -f '${db:Status-Abbrev}${Package}\\n' 'linux-image*' 'linux-modules*' 'linux-main-modules*' 'linux-headers*' 'linux-virtual*' flash-kernel multipath-tools 2>/dev/null | sed -n 's/^i[^ ]* *//p')
            P="ubuntu-desktop-minimal mesa-vulkan-drivers spice-vdagent openssh-server gnome-initial-setup- apport-gtk-"
            stage "Downloading the desktop"
            for i in 1 2 3 4 5; do apt-get install -y --download-only $P && break; sleep 3; done
            stage "Installing the desktop"
            apt-get install -y $P
            stage "Setting up"
            \(gnome(d, gdm: "/etc/gdm3"))# NetworkManager has the network, so the desktop shows it and can change it.
            rm -f /etc/netplan/*.yaml
            printf 'network:\\n  version: 2\\n  renderer: NetworkManager\\n' > /etc/netplan/01-network-manager-all.yaml
            chmod 600 /etc/netplan/01-network-manager-all.yaml
            systemctl disable systemd-networkd-wait-online.service || true
            \(mounts(d))touch /etc/cloud/cloud-init.disabled
            rm -f /etc/dpkg/dpkg.cfg.d/harbor
            systemctl set-default graphical.target
            apt-get clean
            fstrim / || true
            sync
            touch /run/harbor/installed
            poweroff
            """
        return try cloudInit(d, password: password, key: key, admins: "sudo", script: script)
    }

    // MARK: GNOME

    /// GNOME as a desktop in a window should be. `gdm` is where the login screen's settings are.
    static func gnome(_ d: Desktop, gdm: String) -> String {
        """
        printf '\(graphics.joined(separator: "\\n"))\\n' >> /etc/environment
        mkdir -p \(gdm)
        printf '[daemon]\\nAutomaticLoginEnable=true\\nAutomaticLogin=\(d.user)\\n' > \(gdm)/custom.conf
        # The Mac locks its own screen, and a machine in a window needn't blank its. Its keypad has no Num Lock, and it has
        # already made the mouse faster.
        cat > /usr/share/glib-2.0/schemas/90_harbor.gschema.override <<'E'
        [org.gnome.desktop.session]
        idle-delay=uint32 0
        [org.gnome.desktop.screensaver]
        lock-enabled=false
        [org.gnome.settings-daemon.plugins.power]
        sleep-inactive-ac-type='nothing'
        [org.gnome.desktop.peripherals.keyboard]
        numlock-state=true
        [org.gnome.desktop.peripherals.mouse]
        accel-profile='flat'
        E
        glib-compile-schemas /usr/share/glib-2.0/schemas

        """
    }

    /// The answers for cloud-init, which the cloud images of distributions carry: it makes the user and runs `script`.
    static func cloudInit(_ d: Desktop, password: String, key: String, admins: String, script: String) throws -> [(String, String)] {
        // JSON is YAML too, and quotes anything.
        let config: [String: Any] = [
            "hostname": d.name,
            "timezone": timezone,
            "disable_root": false,
            "ssh_pwauth": true,
            "users": [
                ["name": "root", "ssh_authorized_keys": [key]],
                ["name": d.user, "uid": 1000, "gecos": NSFullUserName(), "shell": "/bin/bash", "lock_passwd": false, "hashed_passwd": PasswordHash.sha512(password),
                 "groups": ["adm", admins, "video", "render", "audio"], "sudo": "ALL=(ALL) NOPASSWD:ALL"] as [String: Any],
            ],
            "runcmd": [["bash", "-c", script]],
        ]
        let json = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return [("user-data", "#cloud-config\n" + String(decoding: json, as: UTF8.self) + "\n"),
                ("meta-data", "instance-id: \(d.name)-\(UUID().uuidString)\nlocal-hostname: \(d.name)\n")]
    }

    // MARK: Fedora

    /// Fedora's cloud image, made into Fedora Workstation the same way, without LibreOffice and what only a real computer or
    /// another kind of virtual machine needs, which would double the download.
    static func fedora(_ d: Desktop, password: String, key: String) throws -> [(String, String)] {
        let script = reporting + translator(d) + """
            printf 'max_parallel_downloads=10\\n' >> /etc/dnf/dnf.conf
            stage "Getting the list of packages"
            # The mirrors that Fedora offers differ a thousandfold in speed here: install from the quickest four.
            export V=$(rpm -E %fedora) A=$(rpm -E %_arch)
            speed() {
                curl -fsL -m 5 -o /dev/null "$1/updates/$V/Everything/$A/repodata/repomd.xml" || return 0
                curl -fsL -m 4 -o /dev/null -w "%{speed_download} $1\\n" "$1/releases/$V/Everything/$A/os/images/boot.iso" || true
            }
            export -f speed
            best=$(curl -fsSL -m 20 --retry 10 --retry-delay 2 --retry-all-errors "https://mirrors.fedoraproject.org/metalink?repo=fedora-$V&arch=$A" | grep -o 'https://[^<]*/releases/' | sed 's,/releases/$,,' |
                sort -u | xargs -P 12 -I{} bash -c 'speed {}' | sort -rn | head -4 | cut -d' ' -f2) || true
            echo "Quickest mirrors:" $best
            if [ -n "$best" ]; then
                mkdir -p /etc/dnf/repos.override.d
                printf '[fedora]\\nmetalink=\\nbaseurl=%s\\n[updates]\\nmetalink=\\nbaseurl=%s\\n' "$(printf "%s/releases/$V/Everything/$A/os/ " $best)" \\
                    "$(printf "%s/updates/$V/Everything/$A/ " $best)" > /etc/dnf/repos.override.d/harbor.repo
            fi
            for i in 1 2 3 4 5; do dnf -y makecache && break; sleep 3; done
            # Harbor's kernel runs this machine.
            dnf -y remove 'kernel*'
            # Before the firewall, which then leaves the ports of programs the user starts open.
            dnf -y swap fedora-release-identity-cloud fedora-release-identity-workstation
            P="@workstation-product-environment spice-vdagent openssh-server mesa-vulkan-drivers --allowerasing
                --exclude=kernel*,libreoffice*,unoconv,gnome-boxes,gnome-initial-setup,gnome-tour,*-firmware,qemu-*,hyperv*,open-vm-tools*,virtualbox*,tuned*,thermald,mcelog,intel-lpmd,nfs-utils"
            stage "Downloading the desktop"
            for i in 1 2 3 4 5; do dnf -y install --downloadonly $P && break; sleep 3; done
            stage "Installing the desktop"
            dnf -y install $P
            # Or the desktop's first message is that there are updates.
            dnf -y upgrade "--exclude=kernel*"
            stage "Setting up"
            \(gnome(d, gdm: "/etc/gdm"))# NetworkManager makes a connection of its own, which the desktop shows.
            rm -f /etc/NetworkManager/system-connections/cloud-init-*
            \(mounts(d))touch /etc/cloud/cloud-init.disabled
            systemctl set-default graphical.target
            rm -f /etc/dnf/repos.override.d/harbor.repo
            dnf clean packages
            fstrim / || true
            sync
            touch /run/harbor/installed
            poweroff
            """
        return try cloudInit(d, password: password, key: key, admins: "wheel", script: script)
    }

    // MARK: CachyOS

    /// CachyOS has no cloud image. It is Arch Linux with repositories and settings of its own, so this makes Arch's into what
    /// its installer makes with KDE Plasma, less what only a real computer needs. Its packages for newer processors
    /// (x86-64-v3) are left out: the Mac's processor has no 256-bit registers, so FEX runs each such instruction as two.
    static func cachyos(_ d: Desktop, password: String, key: String) throws -> [(String, String)] {
        let script = reporting + translator(d) + """
            stage "Getting the list of packages"
            systemctl start pacman-init.service || true
            # Its signing key, known by its fingerprint.
            for i in 1 2 3 4 5; do pacman-key --keyserver hkps://keyserver.ubuntu.com --recv-keys 882DCFE48E2051D48E2562ABF3B607488DB35A47 && break; sleep 3; done
            pacman-key --lsign-key 882DCFE48E2051D48E2562ABF3B607488DB35A47
            printf 'Server = https://cdn77.cachyos.org/repo/$arch/$repo\\n' > /etc/pacman.d/cachyos-mirrorlist
            sed -i -e 's/^#*ParallelDownloads.*/ParallelDownloads = 10/' -e 's/^#Color/Color/' \\
                -e 's|^\\[core\\]|[cachyos]\\nInclude = /etc/pacman.d/cachyos-mirrorlist\\n\\n[core]|' /etc/pacman.conf
            # The quickest mirrors here, then Arch's own, which can be very slow.
            for i in 1 2 3 4 5; do pacman -Sy --noconfirm --needed reflector && break; sleep 3; done
            if reflector --protocol https --age 12 --completion-percent 100 --score 40 --fastest 6 --threads 4 --connection-timeout 3 --download-timeout 5 --save /tmp/mirrors; then
                cat /etc/pacman.d/mirrorlist >> /tmp/mirrors
                cat /tmp/mirrors > /etc/pacman.d/mirrorlist
            fi
            # Harbor's kernel runs this machine, without a boot loader or an initramfs.
            pacman -Rns --noconfirm $(pacman -Qq linux mkinitcpio grub 2>/dev/null)
            P="cachyos-hooks cachyos-keyring cachyos-mirrorlist cachyos-rate-mirrors cachyos-hello cachyos-packageinstaller cachyos-settings
                cachyos-micro-settings cachyos-wallpapers cachyos-fish-config cachyos-zsh-config
                base-devel bind inetutils less logrotate lsb-release man-db man-pages texinfo usbutils which python
                networkmanager nss-mdns avahi ufw pacman-contrib pkgfile rebuild-detector reflector
                accountsservice bash-completion ffmpegthumbnailer gst-libav gst-plugin-pipewire gst-plugins-bad gst-plugins-ugly plocate
                poppler-glib xdg-user-dirs xdg-utils unrar unzip awesome-terminal-fonts noto-fonts noto-fonts-emoji noto-fonts-cjk
                cantarell-fonts ttf-dejavu ttf-liberation ttf-opensans ttf-meslo-nerd
                alsa-plugins alsa-utils pavucontrol pipewire-pulse pipewire-alsa wireplumber realtime-privileges mesa-utils upower
                alacritty btop duf git glances meld nano-syntax-highlighting fastfetch rsync wget ripgrep micro nano vim openssh
                ark breeze-gtk cachy-update cachyos-emerald-kde-theme-git cachyos-kde-settings cachyos-nord-kde-theme-git char-white dolphin
                ffmpegthumbs filelight gwenview haruna kate kcalc kde-gtk-config kdeconnect kdegraphics-thumbnailers kdeplasma-addons kdialog
                kinfocenter kio-admin konsole kscreen kwallet-pam kwalletmanager partitionmanager phonon-qt6-vlc plasma-browser-integration
                plasma-desktop plasma-nm plasma-pa plasma-systemmonitor powerdevil plasma-login-manager spectacle tesseract-data-eng
                xsettingsd firefox wl-clipboard vulkan-virtio"
            stage "Downloading the desktop"
            for i in 1 2 3 4 5; do pacman -Syuw --noconfirm --needed $P && break; sleep 3; done
            stage "Installing the desktop"
            pacman -Su --noconfirm --needed --overwrite /etc/pacman.d/cachyos-mirrorlist $P
            stage "Setting up"
            printf '\(graphics.joined(separator: "\\n"))\\n' >> /etc/environment
            mkdir -p /etc/plasmalogin.conf.d
            printf '[Autologin]\\nUser=\(d.user)\\nSession=plasma\\n' > /etc/plasmalogin.conf.d/harbor.conf
            # The Mac locks its own screen, and a machine in a window needn't blank its. Its keypad has no Num Lock, and it has
            # already made the mouse faster.
            printf '[Daemon]\\nAutolock=false\\nLockOnResume=false\\n' > /etc/xdg/kscreenlockerrc
            printf '[AC][Display]\\nDimDisplayWhenIdle=false\\nTurnOffDisplayWhenIdle=false\\n\\n[AC][SuspendAndShutdown]\\nAutoSuspendAction=0\\n' > /etc/xdg/powerdevilrc
            printf '[Keyboard]\\nNumLock=0\\n\\n[Libinput][Defaults][Pointer]\\nPointerAccelerationProfile=1\\n' > /etc/xdg/kcminputrc
            # What its installer does for a user: the settings new users get, and fish.
            runuser -u \(d.user) -- cp -rnT /etc/skel /home/\(d.user)
            chsh -s /usr/bin/fish \(d.user)
            cd /
            \(clipboardFiles(d))systemctl --global enable harbor-clipboard.service
            # NetworkManager has the network, so the desktop shows it and can change it.
            rm -f /etc/systemd/network/* /etc/netplan/*
            systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service || true
            # The first crashes under FEX and starts again forever; the second keeps the machine "starting" until the clock is set.
            systemctl disable ananicy-cpp systemd-time-wait-sync || true
            systemctl enable NetworkManager avahi-daemon systemd-timesyncd fstrim.timer plasmalogin.service
            \(mounts(d))touch /etc/cloud/cloud-init.disabled
            systemctl set-default graphical.target
            rm -rf /var/cache/pacman/pkg/*
            fstrim / || true
            sync
            touch /run/harbor/installed
            poweroff
            """
        return try cloudInit(d, password: password, key: key, admins: "wheel", script: script)
    }

    // MARK: Omarchy

    /// Omarchy's installer runs by itself from these answers. It only makes encrypted disks, whose password would be
    /// asked at each start, so it installs on a disk of its own and `finish` moves the system to the machine's.
    static func omarchy(_ d: Desktop, password: String) throws -> [(String, String)] {
        let mib = 1 << 20, boot = 2 << 30, hash = PasswordHash.sha512(password), root = "8c2c2b92-1070-455d-b76a-56263bab24aa"
        func partition(_ start: Int, _ size: Int, _ more: [String: Any]) -> [String: Any] {
            func bytes(_ n: Int) -> [String: Any] { ["sector_size": ["unit": "B", "value": 512], "unit": "B", "value": n] }
            return ["btrfs": [], "dev_path": NSNull(), "flags": [], "mount_options": [], "mountpoint": NSNull(), "status": "create", "type": "primary",
                    "start": bytes(start), "size": bytes(size)].merging(more) { $1 }
        }
        let disk: [String: Any] = ["device": "/dev/vdd", "wipe": true, "partitions": [
            partition(mib, boot, ["flags": ["boot", "esp"], "fs_type": "fat32", "mountpoint": "/boot", "obj_id": "ea21d3f2-82bb-49cc-ab5d-6f81ae94e18d"]),
            partition(mib + boot, omarchyScratch - boot - 2 * mib, [
                "fs_type": "btrfs", "mount_options": ["noatime", "compress=zstd:1"], "obj_id": root,
                "btrfs": [["mountpoint": "/", "name": "@"], ["mountpoint": "/home", "name": "@home"],
                          ["mountpoint": "/var/log", "name": "@log"], ["mountpoint": "/var/cache/pacman/pkg", "name": "@pkg"]],
            ]),
        ]]
        let configuration: [String: Any] = [
            "app_config": NSNull(), "archinstall-language": "English", "auth_config": [String: Any](), "audio_config": ["audio": "pipewire"],
            "bootloader_config": ["bootloader": "Limine", "uki": false, "removable": false], "custom_commands": [],
            "omarchy_install": [
                "input_method": "none", "input_xkb_layout": "", "language": "en", "mode": "full_disk", "defer_provisioning": false, "target_mount": "/mnt",
                "boot": ["esp_mount": "/boot", "esp_path": "/EFI/limine", "efi_binary": d.isX86 ? "limine_x64.efi" : "limine_aa64.efi", "enable_fallback": true], "storage": ["kernel": "linux-omarchy"],
            ] as [String: Any],
            "disk_config": ["config_type": "default_layout", "device_modifications": [disk],
                            "disk_encryption": ["encryption_type": "luks", "lvm_volumes": [], "iter_time": 2000, "partitions": [root]] as [String: Any]] as [String: Any],
            "hostname": d.name, "kernels": ["linux-omarchy"], "network_config": ["type": "iso"], "ntp": true, "parallel_downloads": 8, "script": NSNull(),
            "services": [], "swap": true, "timezone": timezone, "locale_config": ["kb_layout": "us", "sys_enc": "UTF-8", "sys_lang": "en_US.UTF-8"],
            "mirror_config": ["custom_repositories": [], "custom_servers": [["url": d.isX86 ? "https://mirror.omarchy.org/$repo/os/$arch" : "https://arm-mirror.omarchy.org/$arch/$repo"]],
                              "mirror_regions": [String: Any](), "optional_repositories": []] as [String: Any],
            "packages": ["base-devel", "git", "omarchy-keyring", "omarchy-settings", "omarchy"],
            "profile_config": ["gfx_driver": NSNull(), "greeter": NSNull(), "profile": [String: Any]()] as [String: Any], "version": "3.0.9",
        ]
        let credentials: [String: Any] = [
            "encryption_password": UUID().uuidString, "root_enc_password": hash,
            "users": [["enc_password": hash, "groups": [], "sudo": true, "username": d.user] as [String: Any]],
        ]
        return try [("user_configuration.json", configuration), ("user_credentials.json", credentials)].map {
            ($0, String(decoding: try JSONSerialization.data(withJSONObject: $1, options: [.prettyPrinted, .withoutEscapingSlashes]), as: UTF8.self))
        }
    }

    /// In the machine, run by a udev rule. A raw string: the backslashes are the script's.
    static let omarchyScreen = #"""
        #!/bin/sh
        # Hyprland keeps the size its screen had when it started: this gives it the new one, at each change and once at the start.
        # It takes a moment, in which it still says the old one: the size has to stay right before this is done.
        for i in $(seq 100); do
            for s in /run/user/*/hypr/*/.socket.sock; do
                [ -S "$s" ] || continue
                d=${s%/hypr/*} i=${s%/.socket.sock}
                h() { runuser -u "$(id -nu "${d##*/}")" -- env XDG_RUNTIME_DIR="$d" HYPRLAND_INSTANCE_SIGNATURE="${i##*/}" hyprctl "$@"; }
                for c in /sys/class/drm/card*-Virtual-1; do read -r m < "$c/modes"; done
                now=$(h monitors -j | jq -r '.[] | select(.name == "Virtual-1") | "\(.width)x\(.height) \(.refreshRate | round) \(.scale)"') || continue
                [ -n "$now" ] || continue
                [ "${now%% *}" = "$m" ] && { right=$((right + 1)); [ $right = 5 ] && exit; continue; }
                set -- $now
                h eval "hl.monitor({ output = \"Virtual-1\", mode = \"$m@$2\", position = \"auto\", scale = $3 })"
                right=0
                sleep 0.2
            done
            sleep 0.1
        done
        """#

    /// Writes `waylandClipboard` and what starts it into the system in the current folder.
    static func clipboardFiles(_ d: Desktop) -> String {
        """
        cat > usr/local/bin/harbor-clipboard <<'E'
        \(waylandClipboard)
        E
        chmod 755 usr/local/bin/harbor-clipboard
        printf '[Unit]\\nDescription=Share the clipboard with the Mac\\nPartOf=graphical-session.target\\nAfter=graphical-session.target\\n[Service]\\nExecStart=/usr/local/bin/harbor-clipboard\\nRestart=always\\nRestartSec=1\\n[Install]\\nWantedBy=graphical-session.target\\n' > etc/systemd/user/harbor-clipboard.service
        echo 'SUBSYSTEM=="virtio-ports", ATTR{name}=="com.redhat.spice.0", OWNER="\(d.user)", MODE="0600"' > etc/udev/rules.d/90-harbor-clipboard.rules

        """
    }

    static let waylandClipboard = #"""
        #!/usr/bin/python3
        """Shares the clipboard with the Mac, over the port the SPICE agent uses, with its protocol. The agent itself works
        through X11, whose clipboard Hyprland and KWin keep apart from Wayland's while no X11 window has the focus."""
        import os, struct, subprocess, sys, threading

        CLIPBOARD, CAPABILITIES, GRAB, REQUEST, RELEASE = 4, 6, 7, 8, 9
        KINDS = {1: "text/plain;charset=utf-8", 2: "image/png"}
        LIMIT = 64 << 20
        port = os.open("/dev/virtio-ports/com.redhat.spice.0", os.O_RDWR)
        lock = threading.Lock()
        last = None  # what the clipboard has, if the Mac knows it already: (kind, contents)


        def read(n):
            data = bytearray()
            while len(data) < n:
                part = os.read(port, n - len(data))
                if not part:  # nothing listens on the Mac's side
                    sys.exit(1)
                data += part
            return bytes(data)


        def send(message, words, data=b""):
            body = struct.pack(f"<{len(words)}I", *words) + data
            all = struct.pack("<IIQI", 1, message, 0, len(body)) + body
            with lock:
                for at in range(0, len(all), 2048):
                    part = all[at:at + 2048]
                    part = struct.pack("<II", 1, len(part)) + part
                    while part:
                        part = part[os.write(port, part):]


        def paste():
            """The clipboard's kind and contents, or None."""
            types = subprocess.run(["wl-paste", "-l"], capture_output=True, text=True).stdout.split("\n")
            kind = 2 if "image/png" in types else 1 if any(t.startswith("text/plain") or t == "UTF8_STRING" for t in types) else None
            if not kind:
                return None
            data = subprocess.run(["wl-paste", "-n", "-t", "image/png" if kind == 2 else "text"], capture_output=True).stdout
            return (kind, data) if 0 < len(data) <= LIMIT else None


        def watch():
            """Tells the Mac about each change that didn't come from it."""
            global last
            changes = subprocess.Popen(["wl-paste", "--watch", "echo"], stdout=subprocess.PIPE)
            for _ in changes.stdout:
                now = paste()
                if now and now != last:
                    last = now
                    send(GRAB, [0, now[0]])
            os._exit(1)  # the session is over, or systemd starts this again


        threading.Thread(target=watch, daemon=True).start()
        message = bytearray()
        while True:
            _, size = struct.unpack("<II", read(8))
            if len(message) + size > LIMIT + 20:
                sys.exit("not the SPICE agent's protocol")
            message += read(size)
            if len(message) < 20 or len(message) < 20 + struct.unpack_from("<I", message, 16)[0]:
                continue
            kind, body = struct.unpack_from("<I", message, 4)[0], bytes(message[20:])
            message = bytearray()
            words = struct.unpack_from(f"<{min(len(body) // 4, 8)}I", body)
            if kind == CAPABILITIES and words and words[0]:
                send(CAPABILITIES, [0, 1 << 5 | 1 << 6])
            elif not words or words[0] & 0xFF:
                continue  # not the clipboard, but the text that's selected
            elif kind == GRAB:
                wanted = [k for k in (2, 1) if k in words[1:]]
                if wanted:
                    send(REQUEST, [0, wanted[0]])
            elif kind == CLIPBOARD and len(words) > 1 and words[1] in KINDS:
                last = (words[1], body[8:])
                subprocess.run(["wl-copy", "-t", KINDS[words[1]]], input=body[8:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            elif kind == REQUEST and len(words) > 1:
                now = last if last and last[0] == words[1] else None
                send(CLIPBOARD, [0, now[0] if now else 0], now[1] if now else b"")
        """#

    static let omarchyScratch = 30 << 30

    /// Harbor's kernel has no modules, so no list of them, which the installer wants to read. When the installer fails it
    /// shows that and waits for somebody to read it, so something has to tell Harbor: `finish` does, with a second argument.
    static let omarchyUnit = """
        [Unit]
        Before=getty@tty1.service
        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/bin/sh -c "mkdir -p /run/harbor && mount -t virtiofs harbor /run/harbor && cp /usr/local/bin/omarchy-release-install-target /run/release && sed -i s:/proc/modules:/dev/null: /usr/lib/python3*/site-packages/archinstall/lib/hardware.py && mount --bind /run/harbor/finish /usr/local/bin/omarchy-release-install-target && systemd-run --no-block sh -c 'until grep -qs child.exited.with.status.[1-9] /var/log/omarchy-install.log; do sleep 2; done; /run/harbor/finish /mnt failed'"

        """

    /// Runs as the last step of Omarchy's installer, with the new system at /mnt (or, with a second argument, after it
    /// failed): adds what the VM needs, moves the system to the machine's disk, and turns the installer off.
    static func omarchyFinish(_ d: Desktop, key: String) -> String {
        "#!/bin/bash\n" + reporting + """
            [ $# = 1 ] || { tail -n 4 /var/log/omarchy-install.log >> /var/log/harbor-setup.log; exit 1; }
            stage "Setting up"
            cd /mnt
            \(translator(d, "/mnt"))# The GPU's driver.
            for i in 1 2 3 4 5; do arch-chroot /mnt pacman -Sy --noconfirm --needed vulkan-virtio && break; [ $i != 5 ]; sleep 3; done
            printf '\(graphics.joined(separator: "\\n"))\\n' >> etc/environment
            echo 'hl.config({ input = { accel_profile = "flat" } })' >> home/\(d.user)/.config/hypr/input.lua  # the Mac makes the mouse faster
            install -d -m 700 root/.ssh
            echo '\(key)' > root/.ssh/authorized_keys
            chmod 600 root/.ssh/authorized_keys
            printf '\(d.user) ALL=(ALL) NOPASSWD: ALL\\n' > etc/sudoers.d/harbor
            chmod 440 etc/sudoers.d/harbor
            cat > usr/local/bin/harbor-screen <<'E'
            \(omarchyScreen)
            E
            chmod 755 usr/local/bin/harbor-screen
            printf '[Unit]\\nDescription=Follow the size of the Harbor window\\nStartLimitIntervalSec=0\\n[Service]\\nExecStart=/usr/local/bin/harbor-screen\\n[Install]\\nWantedBy=graphical.target\\n' > etc/systemd/system/harbor-screen.service
            echo 'ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", RUN+="/usr/bin/systemctl --no-block restart harbor-screen.service"' > etc/udev/rules.d/90-harbor-screen.rules
            arch-chroot /mnt systemctl enable harbor-screen.service
            \(clipboardFiles(d))arch-chroot /mnt systemctl --global enable harbor-clipboard.service
            # Harbor's kernel boots the machine, from a disk without a boot partition or encryption.
            grep btrfs etc/fstab > etc/fstab.new
            mv etc/fstab.new etc/fstab
            rm -f etc/crypttab.initramfs
            # So an update must not set up a boot loader or an initramfs: this is how pacman leaves out a package's hook.
            mkdir -p etc/pacman.d/hooks
            for h in 10-limine-snapper-lock 60-limine-mkinitcpio-remove-pre 60-mkinitcpio-remove 80-limine-efi-deploy 90-limine-mkinitcpio-remove-post \
                90-mkinitcpio-install 90-mkinitcpio-apple-install 90-omarchy-boot-splash 99-omarchy-limine; do ln -sf /dev/null etc/pacman.d/hooks/$h.hook; done
            arch-chroot /mnt systemctl disable limine-snapper-sync.service || true
            \(mounts(d, "mnt"))stage "Moving to the machine's disk"
            cd /
            btrfs device add -f /dev/vda /mnt
            btrfs device remove "$(findmnt -no SOURCE /mnt | sed 's/\\[.*//')" /mnt
            btrfs filesystem resize max /mnt
            sync
            umount -R /mnt
            touch /run/harbor/installed
            sync
            systemctl poweroff -ff
            """
    }
}

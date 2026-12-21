import Foundation

/// Linux machines: a long-running container of a distribution's image, with a user named after the Mac's (same
/// UID, sudo without a password), the Mac's /Users and /Volumes at the same paths, and its own IP and
/// `name.harbor.local` name like any container. The first start sets the user up (the machine's logs show it).
/// shortcut: no systemd (the images don't carry it); services run by hand or from a shell profile.
public enum Machines {
    public static let label = "dev.harbor.machine"

    public struct Distro: Sendable, Hashable, Identifiable {
        public let id: String
        public let name: String
        public let image: String
        /// The image reference `Logos` finds its logo by: an official image, or its GitHub organisation.
        public let logo: String
        /// Docker Hub's image has no arm64 build: it runs as x86-64 (through FEX).
        public let x86Only: Bool
    }

    public static let distros: [Distro] = [
        Distro(id: "ubuntu", name: "Ubuntu 24.04", image: "ubuntu:24.04", logo: "ubuntu", x86Only: false),
        Distro(id: "debian", name: "Debian 12", image: "debian:12", logo: "ghcr.io/debian/debian", x86Only: false),
        Distro(id: "fedora", name: "Fedora 42", image: "fedora:42", logo: "fedora", x86Only: false),
        Distro(id: "alpine", name: "Alpine 3.22", image: "alpine:3.22", logo: "alpine", x86Only: false),
        Distro(id: "rocky", name: "Rocky Linux 9", image: "rockylinux/rockylinux:9", logo: "rockylinux/rockylinux", x86Only: false),
        Distro(id: "opensuse", name: "openSUSE Tumbleweed", image: "opensuse/tumbleweed", logo: "ghcr.io/opensuse/tumbleweed", x86Only: false),
        Distro(id: "arch", name: "Arch Linux", image: "archlinux:latest", logo: "ghcr.io/archlinux/archlinux", x86Only: true),
    ]

    /// A machine name: also its host name and its `name.harbor.local`.
    public static func isValidName(_ name: String) -> Bool {
        name.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil
    }

    /// Creates and starts a machine. The setup (user, sudo, bash) runs in it at its first start.
    public static func create(name: String, distro: Distro, x86: Bool) async throws {
        guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        let platform = x86 || distro.x86Only ? "linux/amd64" : "linux/arm64"
        let args = [
            "docker", "run", "-d", "--name", name, "--hostname", name, "--platform", platform, "--init", "--restart", "unless-stopped",
            "--label", "\(label)=\(distro.id)", "-v", "/Users:/Users", "-v", "/Volumes:/Volumes",
            "-e", "HARBOR_USER=\(NSUserName())", "-e", "HARBOR_UID=\(getuid())",
            distro.image, "sh", "-c", setup,
        ].map(VM.quote).joined(separator: " ")
        let out = try await VM.run("\(args) 2>&1; echo \"exit:$?\"", timeout: 600)
        guard out.hasSuffix("exit:0\n") else {
            throw VM.Failure(out.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("exit:") }.suffix(3).joined(separator: "\n"))
        }
    }

    /// The machine's first-start setup, then a process that keeps it running. Each package manager's way of
    /// installing sudo and bash, and of adding a user; done once (marked in /etc/harbor-machine).
    static let setup = #"""
    if [ ! -e /etc/harbor-machine ]; then
        echo "Setting up $HARBOR_USER…"
        if command -v apt-get >/dev/null; then apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sudo bash ca-certificates >/dev/null
        elif command -v dnf >/dev/null; then dnf install -y -q sudo bash shadow-utils
        elif command -v apk >/dev/null; then apk add -q sudo bash shadow
        elif command -v pacman >/dev/null; then pacman -Sy --noconfirm --needed sudo bash >/dev/null
        elif command -v zypper >/dev/null; then zypper -q -n install sudo bash shadow
        fi
        # The Mac's UID, so files in /Users it makes are the user's on the Mac too.
        id -u "$HARBOR_UID" >/dev/null 2>&1 && userdel -r "$(id -un "$HARBOR_UID")" 2>/dev/null
        shell=/bin/sh; [ -x /bin/bash ] && shell=/bin/bash
        groupadd -g "$HARBOR_UID" "$HARBOR_USER" 2>/dev/null
        useradd -m -u "$HARBOR_UID" -g "$HARBOR_UID" -s "$shell" "$HARBOR_USER" 2>/dev/null ||
            adduser -D -u "$HARBOR_UID" -s "$shell" "$HARBOR_USER"
        mkdir -p /etc/sudoers.d && echo "$HARBOR_USER ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/harbor && chmod 440 /etc/sudoers.d/harbor
        touch /etc/harbor-machine
        echo "Ready: $HARBOR_USER, home /home/$HARBOR_USER, the Mac's files at /Users."
    fi
    exec sleep infinity
    """#

    /// The command for a shell in the machine as the user, in their home folder (a login shell, once it's set up).
    public static func shell(_ name: String) -> [String] {
        let user = NSUserName()
        let login = #"cd ~ 2>/dev/null; if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh -l; fi"#
        return ["exec", "-it", "-e", "TERM=xterm-256color", "-u", user, name, "sh", "-c", login]
    }
}

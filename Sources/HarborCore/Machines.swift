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

    /// What sets a machine apart from another of the same distribution, kept in its labels (and its snapshots').
    public struct Options: Sendable, Equatable {
        /// Deleted when it stops.
        public var temporary = false
        /// The Mac's /Users and /Volumes at the same paths.
        public var files = true
        /// Its network, after its first start (which installs packages). Off, it has none at all, and no address.
        public var network = true
        public init(temporary: Bool = false, files: Bool = true, network: Bool = true) {
            (self.temporary, self.files, self.network) = (temporary, files, network)
        }
        public init(labels: [String: String]) {
            self.init(temporary: labels[Self.temporaryLabel] == "1", files: labels[Self.filesLabel] != "off", network: labels[Self.networkLabel] != "off")
        }
        static let temporaryLabel = "\(label).temporary", filesLabel = "\(label).files", networkLabel = "\(label).network"
    }

    /// Creates and starts a machine. The setup (user, sudo, bash) runs in it at its first start; `ready`, after it,
    /// takes an offline one off its network.
    public static func create(name: String, distro: Distro, x86: Bool, options: Options = .init()) async throws {
        guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        _ = try await docker(run(name, distro: distro.id, platform: x86 || distro.x86Only ? "linux/amd64" : "linux/arm64", options: options, image: distro.image),
                             timeout: 600)
    }

    /// `docker run` for a machine. From a snapshot, which is set up already, an offline one starts without a network.
    static func run(_ name: String, distro: String, platform: String, options: Options, image: String, setUp: Bool = false) -> [String] {
        var args = ["run", "-d", "--name", name, "--hostname", name, "--platform", platform, "--init",
                    "--label", "\(label)=\(distro)", "-e", "HARBOR_USER=\(NSUserName())", "-e", "HARBOR_UID=\(getuid())"]
        args += options.temporary ? ["--rm", "--label", "\(Options.temporaryLabel)=1"] : ["--restart", "unless-stopped"]
        args += options.files ? ["-v", "/Users:/Users", "-v", "/Volumes:/Volumes"] : ["--label", "\(Options.filesLabel)=off"]
        if !options.network { args += ["--label", "\(Options.networkLabel)=off"] + (setUp ? ["--network", "none"] : []) }
        return args + [image, "sh", "-c", setup]
    }

    /// Docker in the VM, for its output; its last lines are the error when it fails.
    static func docker(_ args: [String], timeout: TimeInterval = 120) async throws -> String {
        let out = try await VM.run("docker \(args.map(VM.quote).joined(separator: " ")) 2>&1; echo \"exit:$?\"", timeout: timeout)
        guard out.hasSuffix("exit:0\n") else {
            throw VM.Failure(out.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("exit:") }.suffix(3).joined(separator: "\n"))
        }
        return String(out.dropLast("exit:0\n".count))
    }

    /// Takes a machine off every network it's on: once set up, an offline machine reaches nothing, and nothing it.
    public static func disconnect(_ name: String) async throws {
        let networks = try await docker(["inspect", "-f", "{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}", name])
        for n in networks.split(whereSeparator: \.isWhitespace).map(String.init) where n != "none" {
            _ = try await docker(["network", "disconnect", "-f", n, name])
        }
    }

    // MARK: Snapshots

    /// A machine's snapshots are images of its disk, its own folders (not /Users or /Volumes), with its options.
    static func snapshotImage(_ name: String, _ tag: String) -> String { "harbor-snapshot/\(name):\(tag)" }

    public static func isValidSnapshotName(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$"#, options: .regularExpression) != nil }

    /// Keeps what the machine has now, as `tag` (the time, without one). It pauses while it's copied.
    public static func snapshot(_ name: String, tag: String? = nil) async throws -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let tag = tag ?? f.string(from: Date())
        guard isValidSnapshotName(tag) else { throw VM.Failure("A snapshot name is letters, digits, dots, dashes and underscores.") }
        _ = try await docker(["commit", name, snapshotImage(name, tag)], timeout: 1800)
        return tag
    }

    /// Renames a machine, running or not, and its snapshots. Its name.harbor.local follows.
    /// shortcut: its host name stays the one it was made with (Docker fixes it then); restoring a snapshot gives the new one.
    public static func rename(_ name: String, to new: String) async throws {
        guard isValidName(new) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        guard !Desktops.list().contains(where: { $0.name == new }) else { throw VM.Failure("There is already a machine named \(new).") }
        let tags = try await snapshots(name).map(\.tag)
        _ = try await docker(["rename", name, new])
        for tag in tags {
            _ = try await docker(["tag", snapshotImage(name, tag), snapshotImage(new, tag)])
            _ = try await docker(["rmi", snapshotImage(name, tag)])
        }
    }

    /// A machine's snapshots, newest first, with when they were made and how large they are; every machine's without a name.
    public static func snapshots(_ name: String? = nil) async throws -> [(machine: String, tag: String, created: String, size: String)] {
        let out = try await docker(["images", "--format", "{{.Repository}}\t{{.Tag}}\t{{.CreatedSince}}\t{{.Size}}", "harbor-snapshot/\(name ?? "*")"])
        return out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t").map(String.init)
            return f.count == 4 ? (String(f[0].dropFirst("harbor-snapshot/".count)), f[1], f[2], f[3]) : nil
        }
    }

    /// Makes the machine again from a snapshot (the newest without a tag), as it was then, even once it's gone. What
    /// runs in it stops, and what it has that's newer is lost; /Users and /Volumes are the Mac's, and don't go back.
    public static func rollback(_ name: String, to tag: String? = nil) async throws -> String {
        let newest = tag == nil ? try await snapshots(name).first?.tag : nil
        guard let tag = tag ?? newest else { throw VM.Failure("\(name) has no snapshots: hb snapshot \(name) makes one.") }
        let image = snapshotImage(name, tag)
        let found = try? await docker(["image", "inspect", "-f", "{{.Os}}/{{.Architecture}}\t{{json .Config.Labels}}", image])
        let parts = found?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t", maxSplits: 1).map(String.init) ?? []
        guard parts.count == 2, let labels = (try? JSONSerialization.jsonObject(with: Data(parts[1].utf8))) as? [String: String],
              let distro = labels[label] else { throw VM.Failure("\(name) has no snapshot \(tag).") }
        try? await remove(name)
        _ = try await docker(run(name, distro: distro, platform: parts[0], options: Options(labels: labels), image: image, setUp: true))
        return tag
    }

    /// Deletes a machine's snapshots (one, with a tag). The one it runs from goes once it's deleted or rolled back.
    public static func deleteSnapshots(_ name: String, tag: String? = nil) async throws {
        let tags = if let tag { [tag] } else { try await snapshots(name).map(\.tag) }
        if !tags.isEmpty { _ = try await docker(["rmi", "-f"] + tags.map { snapshotImage(name, $0) }) }
    }

    /// Deletes a machine, and the image it ran from when that was a snapshot that's been deleted: an image with no
    /// name left. One with a name, as a distribution's, stays.
    public static func remove(_ name: String) async throws {
        let image = try? await docker(["inspect", "-f", "{{.Image}}", name]).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await docker(["rm", "-f", name])
        if let image, (try? await docker(["image", "inspect", "-f", "{{len .RepoTags}}", image]))?.hasPrefix("0") == true {
            _ = try? await docker(["rmi", image])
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

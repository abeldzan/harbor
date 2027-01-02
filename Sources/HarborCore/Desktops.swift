import CoreGraphics
import Foundation
import SystemConfiguration
import vmnet

/// A machine with a desktop, Linux or Windows: a VM of its own with a disk, a screen, a GPU, sound and an address on the Mac's side.
public struct Desktop: Codable, Sendable, Hashable, Identifiable {
    public internal(set) var name: String
    /// A `Desktops.System`'s id.
    public let system: String
    public let user: String
    public var cpus: Int
    public var memoryMiB: Int
    /// Its network is 10.88.<net>.0/24: the Mac is .1, the machine .2. It changes when macOS doesn't give that
    /// network back (see `launch`); the domain stays.
    public var net: Int
    /// The Mac's /Users and /Volumes, at the same paths. Only in Linux desktops made before `shares`.
    public let sharesFiles: Bool
    /// The Mac's folders it was given in Settings, each by its name (`Desktops.shareTags`) in /media/<user>/Mac in
    /// Linux and in the drive Z: in Windows.
    public var shares: [String]? = nil
    /// Its programs are x86-64 and run through FEX, on the same arm64 kernel. Missing in those made before there was a choice.
    public var x86: Bool? = nil

    /// Windows draws with the Mac's GPU, through Harbor's driver, which it only loads in test mode. Missing in those
    /// installed before there was one, which don't have it.
    public var gpu: Bool? = nil

    /// The name of the file it was installed from, if that was somebody's own ISO: Harbor knows nothing of the system in it.
    public var iso: String? = nil
    /// The Mac's interface (en0) whose network it's on, with an address of its own there. Missing: on its own, behind the Mac.
    public var bridge: String? = nil { didSet { if bridge != nil, mac == nil { mac = Self.newMAC() } } }
    /// Its network card's address, which has to be the only one on `bridge` and stay the same: routers go by it, and so do
    /// the settings of some systems. Missing in those Harbor set up that were never on one: it's made from `net`.
    var mac: String? = nil
    /// Its address while it runs, once it's known: on `bridge` its router chose it. Only `Desktops.list` sets it.
    public internal(set) var lan: String? = nil
    /// The Mac's external drives it has for itself.
    public var drives: [Drive]? = nil
    /// Where it has some of `shares`, by their paths: only in a system from an ISO (vm/desktop/shares.sh).
    public internal(set) var places: [String: String]? = nil
    /// Its disks besides its own, by their ids (`Desktops.Disk`).
    public internal(set) var disks: [String]? = nil
    /// Harbor starts it when it starts.
    public var autostart: Bool? = nil
    /// False: it has no graphics card, which a server can do without once its system is installed.
    public var screen: Bool? = nil

    static func newMAC() -> String {
        // x2: given out by nobody, so no other card has it.
        (["52"] + (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }).joined(separator: ":")
    }

    public var isX86: Bool { x86 == true }
    public var isWindows: Bool { system == "windows" }
    public var isISO: Bool { system == Desktops.ownISO.id }
    /// It starts as a PC does, from its disk, rather than with Harbor's kernel.
    var usesFirmware: Bool { isWindows || isISO }
    /// Harbor can run commands in it.
    public var takesCommands: Bool { !usesFirmware }
    public var id: String { name }
    /// Empty while it isn't known, which is only on `bridge`.
    public var address: String { lan ?? (bridge == nil ? behindMac : "") }
    /// The one its router gave it, which others at home open too.
    public var homeAddress: String? { lan == behindMac ? nil : lan }
    private var behindMac: String { "10.88.\(net).2" }
    public var domain: String { "\(name).\(Harbor.domain)" }
    public var systemName: String { iso ?? Desktops.systems.first { $0.id == system }?.name ?? system }
}

extension Desktop {
    private static func full(_ folder: String) -> String { URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).standardizedFileURL.path }

    /// Adds folders of the Mac to `shares` (`Desktops.save` gives them to it). Returns their paths there.
    public mutating func share(_ folders: [String]) throws -> [String] {
        var all = shares ?? [], paths: [String] = []
        for path in folders.map(Self.full) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { throw VM.Failure("There is no folder \(path).") }
            let had = all.first { Self.full($0) == path }
            if had == nil { all.append(path) }
            paths.append(had ?? path)
        }
        shares = all
        return paths
    }

    /// Takes folders out of `shares`, each by its path or by the name the desktop has it by. Returns their paths.
    public mutating func unshare(_ folders: [String]) throws -> [String] {
        let tags = Desktops.shareTags(self)
        let paths = try folders.map { folder in
            guard let share = tags.first(where: { Self.full($0.path) == Self.full(folder) }) ?? tags.first(where: { $0.tag == folder }) else {
                throw VM.Failure("\(name) doesn't share \(folder).")
            }
            return share.path
        }
        shares = tags.map(\.path).filter { !paths.contains($0) }.nilIfEmpty
        for path in paths { places?[path] = nil }
        return paths
    }

    /// Has one of `shares` at `place` in a system from an ISO, or without one in /mnt as the others.
    public mutating func put(_ share: String, at place: String?) throws {
        guard isISO else { throw VM.Failure("\(name) has its folders in one place. Only a system from an ISO can have them elsewhere.") }
        guard let place, !place.isEmpty else { places?[share] = nil; return }
        let parts = place.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard place.hasPrefix("/"), !parts.contains(""), !parts.contains("."), !parts.contains(".."), !place.contains(where: { $0 == "\t" || $0.isNewline }) else {
            throw VM.Failure("“\(place)” isn't a folder in \(name): write its whole path, like /vol1/1000/Photos.")
        }
        guard parts.first != "mnt" else { throw VM.Failure("\(name) has all of your Mac's folders in /mnt. Choose a place outside of it.") }
        if let other = places?.first(where: { $0.value == place && $0.key != share }) { throw VM.Failure("\(name) has \(other.key) at \(place).") }
        places = (places ?? [:]).merging([share: place]) { $1 }
    }
}

/// Desktops. Each runs in a harbor-desktop process (Sources/harbor-desktop), which goes on without the app, like
/// the Docker VM; the app shows its screen. Everything of one is in ~/.harbor/desktops/<name>.
public enum Desktops {
    public struct System: Sendable, Hashable, Identifiable {
        public let id: String
        public let name: String
        public let detail: String
        /// The image reference `Logos` finds its logo by: an official image, or its GitHub organisation.
        public let logo: String
        /// What is downloaded the first time, in bytes, for arm64 and for x86-64.
        let downloads: (arm: Int64, x86: Int64)
        public let minimumDiskGiB: Int
        /// There is no version of it for ARM.
        public var x86Only = false
        /// Nothing here can run a version of it for Intel: FEX translates programs of Linux, not a whole system.
        public var isWindows: Bool { id == "windows" }
        public func download(x86: Bool) -> Int64 { x86 ? downloads.x86 : downloads.arm }
        public static func == (a: System, b: System) -> Bool { a.id == b.id }
        public func hash(into h: inout Hasher) { h.combine(id) }
    }

    public static let systems = [
        System(id: "ubuntu", name: "Ubuntu 26.04", detail: "GNOME", logo: "ubuntu", downloads: (929_000_000, 846_000_000), minimumDiskGiB: 20),
        System(id: "fedora", name: "Fedora 45", detail: "GNOME", logo: "fedora", downloads: (596_705_280, 606_732_288), minimumDiskGiB: 20),
        System(id: "cachyos", name: "CachyOS", detail: "KDE Plasma", logo: "ghcr.io/cachyos/cachyos", downloads: (0, 569_732_096), minimumDiskGiB: 20, x86Only: true),
        System(id: "omarchy", name: "Omarchy 4.6", detail: "Arch Linux with Hyprland", logo: "ghcr.io/omacom/omarchy", downloads: (5_991_102_464, 6_427_947_008), minimumDiskGiB: 30),
        System(id: "windows", name: "Windows 11 Pro", detail: "for ARM", logo: "ghcr.io/microsoft/windows", downloads: (4_527_171_158, 0), minimumDiskGiB: 64),
    ]

    /// Not one of `systems`, which Harbor downloads and sets up.
    public static let ownISO = System(id: "iso", name: "Your Own ISO", detail: "Linux for ARM", logo: "", downloads: (0, 0), minimumDiskGiB: 8)

    public enum State: Sendable, Equatable {
        case stopped, running
        /// The system is being put on the disk: what it's doing now.
        case installing(String)
        /// The installation ended before it was done.
        case incomplete
    }

    static var root: URL { Harbor.root.appendingPathComponent("desktops") }
    static var downloads: URL { Harbor.root.appendingPathComponent("downloads") }
    static func dir(_ name: String) -> URL { root.appendingPathComponent(name) }
    static func file(_ d: Desktop, _ name: String) -> URL { dir(d.name).appendingPathComponent(name) }
    /// The app connects here for the screen (HarborScreen).
    public static func screenSocket(_ d: Desktop) -> String { file(d, "screen.sock").path }
    /// What its disk takes on the Mac, and how large it can get.
    public static func diskUse(_ d: Desktop) -> (used: Int64, size: Int64)? {
        var s = stat()
        guard stat(file(d, "disk.img").path, &s) == 0 else { return nil }
        return (Int64(s.st_blocks) * 512, s.st_size)
    }
    /// The boot's text console.
    public static func log(_ d: Desktop) -> URL { file(d, "console.log") }

    // MARK: What there is

    public static func list() -> [Desktop] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name in
            guard var d = try? JSONDecoder().decode(Desktop.self, from: Data(contentsOf: dir(name).appendingPathComponent("desktop.json"))) else { return nil }
            // Of the network it's on, which `bridge` may not say until it starts again.
            d.lan = runningPID(d) == nil ? nil : (try? String(contentsOf: file(d, "address"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return d
        }.sorted { $0.name < $1.name }
    }

    public static func state(_ d: Desktop) -> State {
        let installed = FileManager.default.fileExists(atPath: file(d, "setup/installed").path)
        guard runningPID(d) != nil else { return installed || hasUnreadResult(d) ? .stopped : .incomplete }
        if installed { return .running }
        if d.isWindows {
            // Windows PE can't reach the Mac, but the disk fills up.
            let done = (diskUse(d)?.used ?? 0) * 100 / WindowsSetup.installedSize
            return .installing(done < 1 ? "Starting the installer" : done < 97 ? "Copying Windows: \(done)%" : "Adding the drivers")
        }
        let stage = (try? String(contentsOf: file(d, "setup/stage"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .installing(stage.flatMap { $0.isEmpty ? nil : $0 } ?? "Starting the installer")
    }

    /// Windows' installer can't write to the Mac; how it ended is on its disk, until readResult has looked.
    private static func hasUnreadResult(_ d: Desktop) -> Bool {
        let fm = FileManager.default
        return d.isWindows && fm.fileExists(atPath: file(d, "installer.img").path) && !["installed", "error"].contains { fm.fileExists(atPath: file(d, "setup/\($0)").path) }
    }
    private static func readResult(_ d: Desktop) async throws {
        guard hasUnreadResult(d) else { return }
        let problem = await Task.detached { WindowsSetup.problem(on: file(d, "installer.img")) }.value
        try (problem ?? "").write(to: file(d, problem == nil ? "setup/installed" : "setup/error"), atomically: true, encoding: .utf8)
    }

    /// The harbor-desktop process that owns the machine. Its pid file outlives a crash or a restart of the Mac, so the
    /// process has to be one of ours too.
    public static func runningPID(_ d: Desktop) -> pid_t? {
        guard let s = try? String(contentsOf: file(d, "vm.pid"), encoding: .utf8), let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix("/harbor-desktop") else { return nil }
        return pid
    }

    /// What each one that runs costs the Mac.
    public static func samples() -> [(desktop: Desktop, sample: StatsSample)] {
        list().compactMap { d in runningPID(d).flatMap { VM.sample(owner: $0, memoryMiB: d.memoryMiB, traffic: file(d, "traffic")) }.map { (d, $0) } }
    }

    /// Their names for Harbor's DNS.
    static func dnsRecords() -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: list().filter { !$0.address.isEmpty && runningPID($0) != nil }.map { ($0.domain.lowercased(), [$0.address]) })
    }

    /// Their networks, for Harbor's DNS.
    static func networks() -> [(subnet: String, prefix: Int, gateway: String)] {
        list().map { ("10.88.\($0.net).0", 24, "10.88.\($0.net).1") }
    }

    /// A name also has to fit in a Unix socket's path (104 bytes) and a service name.
    public static func isValidName(_ name: String) -> Bool {
        Machines.isValidName(name) && dir(name).appendingPathComponent("screen.sock").path.utf8.count < 104 && name.count <= 40
    }

    // MARK: Making one

    /// A machine or container with the same name would have the same domain.
    static func checkFree(_ name: String) async throws {
        let taken = (try? await Engine.shared.containers())?.contains { $0.name == name } == true
        guard !taken, !FileManager.default.fileExists(atPath: dir(name).path) else { throw VM.Failure("There is already a machine or container named \(name).") }
    }

    /// The Mac user's name, as far as Linux allows it.
    public static var defaultUser: String {
        let name = NSUserName().lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return isValidUser(name) ? name : "user"
    }
    public static let defaultDiskGiB = 64
    /// Half the Mac's memory at most, and no more than 8 GiB: Linux only takes what it uses.
    public static var defaultMemoryGiB: Int { max(4, min(8, Int(ProcessInfo.processInfo.physicalMemory >> 30) / 3)) }
    static var defaultCPUs: Int { max(2, min(8, ProcessInfo.processInfo.activeProcessorCount / 2)) }
    /// What a desktop can be given, in GiB: up to three quarters of the Mac's memory.
    public static var memorySizes: [Int] {
        let most = Int(ProcessInfo.processInfo.physicalMemory >> 30) * 3 / 4
        return Set([4, 6, 8, 12, 16, 24, 32, 64].filter { $0 <= most } + [defaultMemoryGiB]).sorted()
    }

    /// Each folder it shares, with the name the desktop has it by: the folder's own, unique, short, and without what
    /// Windows can't have in a name.
    public static func shareTags(_ d: Desktop) -> [(tag: String, path: String)] {
        var used: Set<String> = ["harbor", "Users", "Volumes"], tags: [(tag: String, path: String)] = []
        for path in d.shares ?? [] {
            var base = ""
            for c in URL(fileURLWithPath: path).lastPathComponent.precomposedStringWithCanonicalMapping where !#":"\*?<>|"#.contains(c) && !c.isNewline {  // Linux composes accents
                guard base.utf8.count + String(c).utf8.count <= 32 else { break }
                base.append(c)
            }
            if base.isEmpty || base == "/" { base = "Mac" }
            var tag = base, k = 2
            while used.contains(tag) { tag = "\(base) \(k)"; k += 1 }
            used.insert(tag)
            tags.append((tag, path))
        }
        return tags
    }

    /// Where the desktop has a shared folder.
    public static func sharePlace(_ d: Desktop, _ tag: String) -> String {
        if let path = shareTags(d).first(where: { $0.tag == tag })?.path, let place = d.places?[path] { return place }
        return d.isWindows ? "Z:\\\(tag)" : d.isISO ? "/mnt/\(tag)" : "/media/\(d.user)/Mac/\(tag)"
    }
    /// What puts the shared folders at `sharePlace` in a system that Harbor didn't set up, from then on.
    public static let mountShares = runInISO("shares.sh")
    /// What has its programs use the Mac's media engine for video, as the desktops Harbor sets up do by themselves.
    public static let installVideo = runInISO("video.sh")
    private static func runInISO(_ script: String) -> String { "sudo sh -c 'mkdir -p /run/harbor && mount -t virtiofs harbor /run/harbor && sh /run/harbor/\(script); umount /run/harbor'" }

    /// Downloads the system (the first time), makes the disk, and installs it, which takes minutes. Returns once the
    /// desktop has started for the first time. `progress` gets a line about what is going on before the machine runs.
    public static func create(name: String, system: System, user: String, password: String, memoryGiB: Int, diskGiB: Int, x86: Bool = false, gpu: Bool = true,
                              progress: @escaping @Sendable (String) -> Void) async throws {
        guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        guard isValidUser(user) else { throw VM.Failure("A user name is lowercase letters, digits, dashes and underscores, starting with a letter.") }
        guard !password.isEmpty else { throw VM.Failure("The machine needs a password.") }
        guard !system.isWindows || WindowsSetup.isValidUser(user) else { throw VM.Failure("Windows doesn't allow a user named \(user).") }
        guard !(system.isWindows && x86) else { throw VM.Failure("Windows for Intel processors can't run on this Mac. Windows for ARM runs most programs made for Intel.") }
        try await checkFree(name)

        let x86 = x86 || system.x86Only
        let image = try await Self.image(system, x86: x86, progress: progress)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dir(name).path) else { throw VM.Failure("There already is a machine named \(name).") }
        let net = try freeNetwork()
        let d = Desktop(name: name, system: system.id, user: user, cpus: defaultCPUs, memoryMiB: memoryGiB * 1024, net: net, sharesFiles: false, x86: x86, gpu: system.isWindows ? gpu : nil)
        do {
            // Only this user can read it: the installer's answers hold the password until it's done.
            try fm.createDirectory(at: file(d, "setup"), withIntermediateDirectories: true)
            for p in [dir(name), file(d, "setup")] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: p.path) }
            // Before anything slow: it takes the network's number.
            try save(d)
            try makeKey(file(d, "key"))
            progress("Making the disk")
            try await Task.detached { try prepareDisk(d, image: image, gib: max(diskGiB, system.minimumDiskGiB), password: password) }.value
        } catch {
            try? fm.removeItem(at: dir(name))
            throw error
        }
        progress("Installing")
        try await launch(d, installing: image)
        while runningPID(d) != nil { try await Task.sleep(for: .seconds(1)) }
        try await readResult(d)
        guard state(d) == .stopped else { throw VM.Failure("\(system.name) was not installed: \(installerError(d))") }
        try await start(list().first { $0.name == name } ?? d)
    }

    static let installerISO = "install.iso"

    /// Makes a desktop that starts from an ISO, whose installer then puts a system on its disk. Returns once it has
    /// started. The ISO stays in it until `eject`: an installed disk goes first. Its disk is in `folder`, or without one with
    /// the rest of it. `bridge` and `autostart` as in `Desktop`.
    public static func create(name: String, iso: URL, memoryGiB: Int, diskGiB: Int, in folder: URL? = nil, bridge: String? = nil, autostart: Bool = false, progress: @escaping @Sendable (String) -> Void) async throws {
        guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        let fm = FileManager.default
        try await checkFree(name)
        let d = Desktop(name: name, system: ownISO.id, user: "", cpus: defaultCPUs, memoryMiB: memoryGiB * 1024, net: try freeNetwork(), sharesFiles: false, iso: iso.lastPathComponent, bridge: bridge, mac: Desktop.newMAC(),
                        autostart: autostart ? true : nil)
        let disk = try place(d, systemDisk, in: folder)
        do {
            try fm.createDirectory(at: file(d, "setup"), withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir(name).path)
            try save(d)
            progress("Copying the ISO")
            try await Task.detached {
                let copy = file(d, installerISO), own = file(d, diskPath(systemDisk))
                try fm.copyItem(at: iso.resolvingSymlinksInPath(), to: copy)
                try fm.setAttributes([.immutable: false], ofItemAtPath: copy.path)  // a locked one couldn't be ejected
                try checkISO(copy, name: iso.lastPathComponent)
                try WindowsSetup.makeVariables(at: file(d, "firmware-vars.fd"))
                // Its installer is a program in it like any other: there is no state of it here.
                try Data().write(to: file(d, "setup/installed"))
                // Last: if anything above fails, nothing is left in somebody's folder.
                if disk != own { try fm.createSymbolicLink(at: own, withDestinationURL: disk) }
                try makeDisk(disk, gib: max(diskGiB, ownISO.minimumDiskGiB))
            }.value
        } catch {
            try? fm.removeItem(at: dir(name))
            throw error
        }
        progress("Starting")
        try await launch(d, installing: nil)
    }

    /// Refuses what the firmware can't start, which would only show as an empty screen.
    public static func checkISO(_ file: URL, name: String) throws {
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        // The file a PC's firmware starts, as every ISO that starts one has it: one name for each processor.
        func has(_ loader: String) -> Bool { data.withUnsafeBytes { b in b.baseAddress.map { memmem($0, b.count, loader, loader.utf8.count) != nil } ?? false } }
        if has("BOOTAA64") { return }
        throw VM.Failure(has("BOOTX64") ? "\(name) is for Intel processors. This Mac needs the version for ARM (arm64 or aarch64)."
                                        : "\(name) isn't an ISO that starts a computer with an ARM processor (arm64 or aarch64).")
    }

    /// Whether the ISO is still in it.
    public static func hasISO(_ d: Desktop) -> Bool { FileManager.default.fileExists(atPath: file(d, installerISO).path) }
    /// Takes the ISO out, once the system is on the disk.
    public static func eject(_ d: Desktop) throws {
        guard runningPID(d) == nil else { throw VM.Failure("Shut \(d.name) down to eject its ISO.") }
        try FileManager.default.removeItem(at: file(d, installerISO))
    }

    /// The networks the Mac is on that a desktop can join, each by its interface.
    public static func bridges() -> [(id: String, name: String)] {
        guard let shared = vmnet_copy_shared_interface_list() else { return [] }
        let usable = Set((0..<xpc_array_get_count(shared)).compactMap { xpc_array_get_string(shared, $0).map { String(cString: $0) } })
        return ((SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []).compactMap { i in
            guard let id = SCNetworkInterfaceGetBSDName(i) as String?, usable.contains(id) else { return nil }
            return (id, SCNetworkInterfaceGetLocalizedDisplayName(i) as String? ?? id)
        }
    }

    /// Hears of a desktop that starts by itself: that it's being started, and then that it no longer is, and why if it failed.
    public typealias Starting = @Sendable (_ name: String, _ starting: Bool, _ problem: String?) async -> Void

    /// Starts those that start with Harbor. When it starts with the Mac, the network or a drive may take a while to be there.
    static func startAutomatic(_ tell: @escaping Starting) async {
        await withTaskGroup(of: Void.self) { group in
            for d in list() where d.autostart == true && state(d) == .stopped {
                group.addTask {
                    var problem: String?
                    await tell(d.name, true, nil)
                    for k in 1...6 {
                        if k > 1 { try? await Task.sleep(for: .seconds(10)) }
                        do {
                            try await start(d)
                            problem = nil
                            break
                        } catch {
                            problem = "\(d.name) did not start by itself: \(error)"
                            trace("desktop \(d.name): did not start by itself (\(k)): \(error)")
                            if error is Drives.Asked { break }
                        }
                    }
                    await tell(d.name, false, problem)
                }
            }
        }
    }

    /// Its settings, which it takes when it next starts.
    /// Renames a shut-down desktop: its folder, and the name in it. Its name.harbor.local follows.
    /// shortcut: the system in it keeps the host name it was installed with; it's renamed in there by hand.
    public static func rename(_ d: Desktop, to new: String) async throws {
        guard isValidName(new) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        guard runningPID(d) == nil else { throw VM.Failure("Shut \(d.name) down to rename it.") }
        try await checkFree(new)
        try FileManager.default.moveItem(at: dir(d.name), to: dir(new))
        var renamed = d
        renamed.name = new
        do { try save(renamed) } catch {
            try? FileManager.default.moveItem(at: dir(new), to: dir(d.name))
            throw error
        }
    }

    public static func save(_ d: Desktop) throws {
        try JSONEncoder().encode(d).write(to: file(d, "desktop.json"), options: .atomic)
        try linkShares(d, in: file(d, "shares"))
        try writePlaces(d)
    }

    static func freeNetwork(besides held: Set<Int> = []) throws -> Int {
        let used = Set(list().map(\.net)).union(held)
        guard let net = (1...250).first(where: { !used.contains($0) }) else { throw VM.Failure("There are too many desktops.") }
        return net
    }

    static func isValidUser(_ s: String) -> Bool { s.range(of: #"^[a-z][a-z0-9_-]{0,30}$"#, options: .regularExpression) != nil }

    static func installerError(_ d: Desktop) -> String {
        let said = (try? String(contentsOf: file(d, "setup/error"), encoding: .utf8)) ?? VM.tail(of: file(d, "vm.log"))
        return said.isEmpty ? "the installer stopped. \(log(d).path) has what it printed." : said
    }

    /// The system's image: in ~/.harbor/downloads, else downloaded there and checked.
    static func image(_ system: System, x86: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        let url: URL, sha256: String
        if system.isWindows {
            (url, sha256) = WindowsSetup.image
        } else if system.id == "omarchy" {
            url = URL(string: "https://iso.omarchy.org/omarchy-4.6.1-\(x86 ? "x86" : "aarch64").iso")!
            sha256 = x86 ? "9421056d1963885737e2748ccd8e4c64776a04c335588c8dd70c97b621d4a594" : "22a8bed537f8983c06c2ce262f73810ea6f382ffd48807b1df221e48e2f0c37d"
        } else if system.id == "fedora" {
            // Not download.fedoraproject.org: the mirrors it chooses can be very slow.
            let arch = x86 ? "x86_64" : "aarch64"
            url = URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/\(arch)/images/Fedora-Cloud-Base-Generic-45-1.4.\(arch).qcow2")!
            sha256 = x86 ? "50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0" : "1632acc8bc14d45b6c9596a0acc71b070d3748d1abdcf1a519be5c983bb0286c"
        } else if system.id == "cachyos" {
            // Arch Linux's image: see DesktopSetup.cachyos.
            url = URL(string: "https://geo.mirror.pkgbuild.com/images/v20261215.640028/Arch-Linux-x86_64-cloudimg-20261215.640028.qcow2")!
            sha256 = "3de1de012f79d1a1f7b06be245563f37074f02502361016419e3dcb35e64cb29"
        } else {
            // Ubuntu replaces the image with its updates; the checksum comes from the same place.
            url = URL(string: "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-\(x86 ? "amd64" : "arm64").img")!
            let saved = downloads.appendingPathComponent(url.lastPathComponent)
            guard let (sums, response) = try? await URLSession.shared.data(from: url.deletingLastPathComponent().appendingPathComponent("SHA256SUMS")),
                  (response as? HTTPURLResponse)?.statusCode == 200 else {
                if FileManager.default.fileExists(atPath: saved.path) { return saved }  // offline, or their server is down
                throw VM.Failure("Could not reach cloud-images.ubuntu.com.")
            }
            let line = String(decoding: sums, as: UTF8.self).split(separator: "\n").first { $0.hasSuffix("*\(url.lastPathComponent)") || $0.hasSuffix(" \(url.lastPathComponent)") }
            guard let sum = line?.split(separator: " ").first, sum.count == 64 else { throw VM.Failure("Ubuntu's checksums don't list \(url.lastPathComponent).") }
            sha256 = String(sum)
        }
        return try await Download.file(url, sha256: sha256, in: downloads) { done, size in
            progress(done < size ? "Downloading \(system.name): \(Int(done * 100 / max(size, 1)))% of \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))" : "Checking the download")
        }
    }

    static func prepareDisk(_ d: Desktop, image: URL, gib: Int, password: String) throws {
        let disk = file(d, "disk.img")
        guard FileManager.default.createFile(atPath: disk.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw VM.Failure("Could not create \(disk.path)") }
        if d.system != "omarchy", !d.isWindows { try QCOW2.convert(image, to: disk) }
        // Sparse: it takes space on the Mac only as Linux writes.
        guard truncate(disk.path, off_t(gib) << 30) == 0 else { throw VM.Failure("Could not make a disk of \(gib) GB") }
        if d.isWindows {
            try WindowsSetup.makeVariables(at: file(d, "firmware-vars.fd"))
            return try WindowsSetup.makeInstaller(file(d, "installer.img"), image: image, answers: WindowsSetup.answers(d, password: password, scale: macScale > 1 ? 200 : 100), gpu: d.gpu == true, in: dir(d.name))
        }
        let answers = file(d, "answers")
        try FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
        if d.system == "omarchy" {
            let scratch = file(d, "scratch.img").path, finish = file(d, "setup/finish")
            guard FileManager.default.createFile(atPath: scratch, contents: nil, attributes: [.posixPermissions: 0o600]), truncate(scratch, off_t(DesktopSetup.omarchyScratch)) == 0 else {
                throw VM.Failure("Could not create \(scratch)")
            }
            try DesktopSetup.omarchyFinish(d, key: publicKey(d)).write(to: finish, atomically: true, encoding: .utf8)
            chmod(finish.path, 0o755)
        }
        for (name, text) in try DesktopSetup.answers(d, password: password, key: publicKey(d)) {
            try text.write(to: answers.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let out = Daemon.shell("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", file(d, "answers.iso").path, answers.path])
        guard FileManager.default.fileExists(atPath: file(d, "answers.iso").path) else { throw VM.Failure("Could not write the installer's answers: \(out)") }
        try FileManager.default.removeItem(at: answers)
    }

    // MARK: Running one

    /// Boots it and waits until its screen is there.
    public static func start(_ d: Desktop) async throws {
        if runningPID(d) != nil { return }
        try await readResult(d)  // Harbor may have quit during the installation
        guard state(d) == .stopped else { throw VM.Failure("\(d.name)'s installation didn't finish. Delete it and make it again.") }
        // What the installation needed; the answers held the password.
        for f in DesktopSetup.leftovers { try? FileManager.default.removeItem(at: file(d, f)) }
        try await launch(d, installing: nil)
    }

    /// Whether the machine that runs has real drives, whatever its settings say by now.
    private static func hasDrives(_ pid: pid_t) -> Bool { Daemon.shell("/bin/ps", ["-ww", "-o", "args=", "-p", "\(pid)"]).contains(" --drive ") }

    /// Shuts it down, or after half a minute stops its machine. Windows may be installing updates, so it gets ten, and
    /// a server has things to put away, and a slow drive much to write, so what's from an ISO or has drives gets two.
    public static func stop(_ d: Desktop) async {
        guard let pid = runningPID(d) else { return }
        if state(d) != .running { kill(pid, SIGTERM) } else if d.usesFirmware { kill(pid, SIGUSR1) } else { _ = try? await run(d, "systemctl poweroff", timeout: 10) }
        let patience = d.isWindows ? 6000 : d.isISO || hasDrives(pid) ? 1200 : 300
        for k in 0..<patience + 100 where runningPID(d) == pid {
            // Again now and then: while it's still starting, nothing in it listens for the power button.
            if d.isISO, k > 0, k < patience, k % 100 == 0 { kill(pid, SIGUSR1) }
            if k == patience { kill(pid, SIGTERM) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if runningPID(d) == pid { kill(pid, SIGKILL) }
    }

    /// Whether the event that asks Harbor to quit says that the Mac shuts down, restarts or logs out, which ends the VMs too.
    public static func macIsEnding(_ quit: NSAppleEventDescriptor?) -> Bool {
        guard let why = quit?.attributeDescriptor(forKeyword: kAEQuitReason)?.typeCodeValue else { return false }
        return [kAEShutDown, kAERestart, kAEReallyLogOut].contains(why)
    }

    /// Shuts down all that run, at the same time.
    public static func stopAll() async {
        await withTaskGroup(of: Void.self) { group in
            for d in list() where runningPID(d) != nil { group.addTask { await stop(d) } }
        }
    }

    /// Stops it and deletes its disk and everything else of it.
    public static func delete(_ d: Desktop) async throws {
        if let pid = runningPID(d) {
            // Real drives outlive it, so what the system in it has yet to write goes to them first.
            if hasDrives(pid) { await stop(d) } else { kill(pid, SIGTERM) }
            for _ in 0..<50 where runningPID(d) == pid { try await Task.sleep(for: .milliseconds(100)) }
            if runningPID(d) == pid { kill(pid, SIGKILL) }
        }
        guard Machines.isValidName(d.name) else { return }
        // Its machine has this until it has ended, and an export until the copy is complete.
        let lock = open(file(d, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(lock) }
        var tries = 0
        while flock(lock, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            tries += 1
            guard tries < 50 else { throw VM.Failure("\(d.name) is being exported. Delete it once that's done.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        // Its own disk goes with it wherever it is; others that somebody put elsewhere stay.
        let own = disk(d, systemDisk)
        try FileManager.default.removeItem(at: dir(d.name))
        if own.isElsewhere, own.problem == nil { try FileManager.default.removeItem(at: own.file) }
        DriveHelper.forgetUnused()
    }

    /// Starts its machine, on another network if macOS still holds its own, as it does after a machine that was killed,
    /// until the Mac restarts.
    static func launch(_ d: Desktop, installing image: URL?) async throws {
        // One start at a time: one may be waiting for macOS's password, and after two Harbor wouldn't know which process has the machine.
        let turn = open(file(d, "starting").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(turn) }
        await Task.detached { _ = flock(turn, LOCK_EX) }.value
        if runningPID(d) != nil { return }
        // Its settings may have changed since `d` was read.
        var d = list().first { $0.name == d.name } ?? d, held: Set<Int> = []
        if let b = d.bridge, !bridges().contains(where: { $0.id == b }) { throw VM.Failure("\(d.name) is to be on the network of \(b), which this Mac doesn't have now.") }
        // Once, as macOS asks for a password each time.
        if let problem = diskProblem(d) { throw VM.Failure(problem) }
        let wanted = d.drives ?? [], drives = try await Task.detached { try Drives.open(wanted) }.value
        defer { drives.forEach { close($0) } }
        // And again while macOS waited for the password.
        if !wanted.isEmpty, let now = list().first(where: { $0.name == d.name }) {
            guard now.drives ?? [] == wanted else { throw Drives.Asked(description: "\(d.name)'s drives were changed while macOS asked for the password. Start it again.") }
            d = now
        }
        let disks = try openDisks(d)
        defer { disks.forEach { close($0) } }
        while true {
            do { return try await launchOnce(d, installing: image, drives: drives + disks) } catch {
                guard VM.tail(of: file(d, "vm.log")).contains("vmnet network failed (1001)"), held.count < 5 else { throw drives.isEmpty ? error : Drives.Asked(description: "\(error)") }
                held.insert(d.net)
                d.net = try freeNetwork(besides: held)
                try save(d)
            }
        }
    }

    private static func launchOnce(_ d: Desktop, installing image: URL?, drives: [Int32]) async throws {
        let bin = try installPrograms()
        try writeSSH(d)
        for old in ["screen.sock", "ssh.sock", "address"] { try? FileManager.default.removeItem(at: file(d, old)) }
        let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
        var args = ["--name", d.name, "--dir", dir(d.name).path, "--cpus", "\(d.cpus)", "--memory", "\(d.memoryMiB)",
                    "--network", "10.88.\(d.net).1/24", "--peers", Harbor.run.path,
                    "--mac", d.mac ?? String(format: "5a:94:ef:e4:0d:%02x", d.net), "--dpi", "\(Int(110 * macScale))",
                    "--refresh", "\(Int(min(120, max(60, mode?.refreshRate ?? 60))))"]
        if let bridge = d.bridge { args += ["--bridge", bridge, "--address", file(d, "address").path] }
        else { try "10.88.\(d.net).2\n".write(to: file(d, "address"), atomically: true, encoding: .utf8) }
        if d.usesFirmware {
            let firmware = root.appendingPathComponent("firmware.fd")
            try VM.copyIfChanged(WindowsSetup.files().appendingPathComponent("firmware.fd"), to: firmware)
            args += ["--firmware", firmware.path, "--firmware-vars", file(d, "firmware-vars.fd").path, image == nil ? "--disk" : "--install-disk", file(d, "disk.img").path]
            if image != nil { args += ["--disk", file(d, "installer.img").path] }
            else if d.isISO {
                // The firmware starts the first it can: the disk, once there is a system on it, and drives only have files.
                if hasISO(d) { args += ["--readonly-disk", file(d, installerISO).path] }
                give(d, ["shares.sh": "shares.sh", "video.sh": "video.sh", "harbor_drv_video.so": "video-arm64.so"])  // for `mountShares` and `installVideo`
                try writePlaces(d)
                args += ["--linux", "1", "--share", "harbor:\(file(d, "setup").path)", "--links", try linkShares(d, in: file(d, "shares")).path]
                if d.screen == false { args += ["--screen", "0"] }
            } else { args += ["--links", try linkShares(d, in: file(d, "shares")).path, "--direct3d", d.gpu == true ? "1" : "0"] }
        } else {
            args += try linuxArguments(d, installing: image)
            if FileManager.default.fileExists(atPath: HTTPS.authorityFile.path) { try VM.copyIfChanged(HTTPS.authorityFile, to: file(d, "setup/harbor-ca.crt")) }
            // What DesktopSetup.macNames runs: host.harbor.local's ports (vm/guest/harbor-mac.c), without which only what
            // listens on every address answers, and the video driver (vm/desktop/video), without which the CPU does video.
            try? VM.copyIfChanged(file(d, "key.pub"), to: file(d, "setup/key.pub"))
            give(d, ["harbor-mac": "harbor-mac", "video.sh": "video.sh", "trust.sh": "trust.sh", "harbor_drv_video.so": d.isX86 ? "video-x86_64.so" : "video-arm64.so"])
        }
        args += handedOver(d).enumerated().flatMap { ["--drive", "\(3 + $0.offset):\($0.element)"] }  // where spawnDetached puts `drives`
        let pid = try VM.spawnDetached(bin.appendingPathComponent("harbor-desktop").path, args, log: file(d, "vm.log").path, inherit: drives, env: ["DYLD_LIBRARY_PATH=\(d.gpu == true ? "\(bin.path)/windows:" : "")\(bin.path)"])
        try "\(pid)\n".write(to: file(d, "vm.pid"), atomically: true, encoding: .utf8)
        trace("desktop \(d.name): started (pid \(pid), \(d.cpus) CPUs, up to \(d.memoryMiB) MiB)")
        for k in 0..<100 {
            // What starts from firmware has no ssh.sock. Its screen is there before the network, which can still fail.
            if FileManager.default.fileExists(atPath: file(d, d.usesFirmware ? "screen.sock" : "ssh.sock").path), !d.usesFirmware || k >= 10 { return }
            if runningPID(d) == nil { throw VM.Failure("\(d.name) did not start: \(VM.tail(of: file(d, "vm.log")))") }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw VM.Failure("\(d.name) did not start: \(VM.tail(of: file(d, "vm.log")))")
    }

    /// Puts files of the app's in the folder that Linux has as "harbor".
    private static func give(_ d: Desktop, _ files: [String: String]) {
        for (name, from) in files {
            guard let from = shared(from) else { trace("desktop \(d.name): \(from) is missing from the app"); continue }
            let to = file(d, "setup").appendingPathComponent(name)
            try? VM.copyIfChanged(from, to: to)
            lchmod(to.path, 0o755)  // a build may not have it so. Not of what a link leads to, which the desktop can make there
        }
    }

    private static func linuxArguments(_ d: Desktop, installing image: URL?) throws -> [String] {
        let boot = try DesktopSetup.boot(d, image: image, dir: dir(d.name), kernel: root.appendingPathComponent("kernel"), x86Initrd: root.appendingPathComponent("initrd-x86"))
        var args = ["--kernel", boot.kernel.path, "--cmdline", boot.cmdline, "--disk", file(d, "disk.img").path, "--share", "harbor:\(file(d, "setup").path)"]
        if let initrd = boot.initrd { args += ["--initrd", initrd.path] }
        args += boot.installer.flatMap { ["--readonly-disk", $0.path] }
        if let scratch = boot.scratch { args += ["--disk", scratch.path] }
        if d.sharesFiles { args += ["--share", "Users:/Users", "--share", "Volumes:/Volumes"] }
        return try args + ["--links", linkShares(d, in: file(d, "shares")).path]
    }

    /// Makes `folder` a link to each folder the desktop shares, and nothing else. harbor-desktop shares it as "Mac", and
    /// the desktop sees each link as the folder itself, so this is also how a running desktop gets and loses folders.
    @discardableResult static func linkShares(_ d: Desktop, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var shares = Dictionary(uniqueKeysWithValues: shareTags(d).map { ($0.tag, $0.path) })
        for name in try fm.contentsOfDirectory(atPath: folder.path) {
            let link = folder.appendingPathComponent(name).path
            if let path = shares[name], (try? fm.destinationOfSymbolicLink(atPath: link)) == path { shares[name] = nil } else { try fm.removeItem(atPath: link) }
        }
        for (name, path) in shares { try fm.createSymbolicLink(atPath: folder.appendingPathComponent(name).path, withDestinationPath: path) }
        return folder
    }

    /// Tells vm/desktop/shares.sh the place of each folder that has one. A system that runs has it follow at once.
    static func writePlaces(_ d: Desktop) throws {
        guard d.isISO, FileManager.default.fileExists(atPath: file(d, "setup").path) else { return }
        // Not in `setup` until it's in place: the desktop can make a link there, which would be written through.
        let part = file(d, "places.part")
        try shareTags(d).compactMap { share in d.places?[share.path].map { "\($0)\t\(share.tag)\n" } }.joined().write(to: part, atomically: true, encoding: .utf8)
        guard Darwin.rename(part.path, file(d, "setup/places").path) == 0 else { throw VM.Failure("Could not write \(file(d, "setup/places").path): \(String(cString: strerror(errno)))") }
    }

    /// Its main screen's pixels to a point.
    static var macScale: Double {
        CGDisplayCopyDisplayMode(CGMainDisplayID()).map { max(1, Double($0.pixelWidth) / Double(max($0.width, 1))) } ?? 2
    }

    /// harbor-desktop and its libraries in ~/.harbor/bin/desktop, since vmnet refuses programs in folders macOS protects
    /// (see VM.binary), and the kernel in ~/.harbor/desktops.
    static func installPrograms() throws -> URL {
        let fm = FileManager.default
        let bin = Harbor.root.appendingPathComponent("bin/desktop")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        // hb runs as /usr/local/bin/hb, a link to the app's copy: its programs are next to where the link leads.
        let programs = Bundle.main.executableURL!.resolvingSymlinksInPath().deletingLastPathComponent()
        func find(_ name: String, _ places: [URL], _ recipe: String) throws -> URL {
            guard let found = places.map({ $0.appendingPathComponent(name) }).first(where: { fm.fileExists(atPath: $0.path) }) else {
                throw VM.Failure("\(name) is missing from the app (\(recipe) builds it).")
            }
            return found
        }
        try fm.createDirectory(at: bin.appendingPathComponent("windows"), withIntermediateDirectories: true)
        let libraries = ["libkrun-desktop.2.dylib", "libvirglrenderer.1.dylib", "libepoxy.0.dylib", "libMoltenVK.dylib", "windows/libvirglrenderer.1.dylib", "windows/libdxmt-native.dylib"]
        for name in ["harbor-desktop"] + libraries {
            let from = try find(name, [programs, source.appendingPathComponent("../../build/desktop").standardized], name.hasPrefix("windows/") ? "just direct3d" : "just desktop")
            let to = bin.appendingPathComponent(name)
            // A copy through a rename: a running machine keeps the files it started with.
            if fm.contentsEqual(atPath: from.path, andPath: to.path) { continue }
            let part = to.appendingPathExtension(UUID().uuidString)  // two desktops may start at once
            defer { try? fm.removeItem(at: part) }
            try fm.copyItem(at: from, to: part)
            if name == "harbor-desktop", !Daemon.shell("/usr/bin/codesign", ["-d", "--entitlements", "-", part.path]).contains("com.apple.security.hypervisor") {
                // A development build: app bundling signs it.
                let entitlements = try find("harbor-vm.entitlements", [Harbor.resources, source.appendingPathComponent("../../Resources").standardized], "the source tree")
                Daemon.shell("/usr/bin/codesign", ["-f", "-s", "-", "-i", "dev.harbor.desktop", "--entitlements", entitlements.path, part.path])
            }
            guard Darwin.rename(part.path, to.path) == 0 else { throw VM.Failure("Could not write \(to.path)") }
        }
        let resources = [Harbor.resources.appendingPathComponent("vm"), source.appendingPathComponent("../../build/vm").standardized]
        try VM.copyIfChanged(find("kernel-desktop", resources, "just desktop"), to: root.appendingPathComponent("kernel"))
        try VM.copyIfChanged(find("initrd-x86", resources, "just desktop"), to: root.appendingPathComponent("initrd-x86"))
        return bin
    }

    /// A file of the app's that desktops run (scripts/bundle.sh), built by `just rootfs` and `just desktop`.
    static func shared(_ name: String) -> URL? {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return [Harbor.resources.appendingPathComponent("vm"), source.appendingPathComponent("../../build/vm").standardized].map { $0.appendingPathComponent(name) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Inside it

    /// A key for one machine alone.
    static func makeKey(_ key: URL) throws {
        let out = Daemon.shell("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "harbor", "-f", key.path])
        guard FileManager.default.fileExists(atPath: key.path) else { throw VM.Failure("Could not make a key: \(out)") }
    }

    /// `ssh`, the command that uses its key: root's shell over the VM's own socket, so it works whatever its network
    /// does. harbor-desktop runs it too. Written at each start: it holds the folder's path, which a rename changes.
    static func writeSSH(_ d: Desktop) throws {
        let proxy = "/usr/bin/nc -U \(VM.quote(file(d, "ssh.sock").path))"
        let options = ["IdentitiesOnly=yes", "ProxyCommand=\(proxy)", "StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null", "LogLevel=ERROR", "ConnectTimeout=5"]
        let command = (["/usr/bin/ssh", "-F", "/dev/null", "-i", file(d, "key").path] + options.flatMap { ["-o", $0] }).map(VM.quote).joined(separator: " ")
        try "exec \(command) \"$@\"\n".write(to: file(d, "ssh"), atomically: true, encoding: .utf8)
    }

    static func publicKey(_ d: Desktop) throws -> String {
        try String(contentsOf: file(d, "key.pub"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs a command as root and returns what it prints.
    static func run(_ d: Desktop, _ command: String, timeout: TimeInterval) async throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [file(d, "ssh").path, "-n", "root@desktop", command]
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let late = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: late)
        return await Task.detached {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            late.cancel()
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    /// Whether Linux answers, waiting up to a minute for it to start.
    public static func waitUntilUp(_ d: Desktop) async -> Bool {
        for _ in 0..<120 where runningPID(d) != nil {
            if (try? await run(d, "echo up", timeout: 10))?.hasPrefix("up") == true { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// The command for a login shell as the user, or for a command in one.
    public static func shell(_ d: Desktop, command: [String] = [], terminal: Bool = true) -> (executable: String, args: [String]) {
        let su = "exec su - \(VM.quote(d.user))" + (command.isEmpty ? "" : " -c \(VM.quote(command.map(VM.quote).joined(separator: " ")))")
        return ("/bin/sh", [file(d, "ssh").path, terminal ? "-tt" : "-T", "root@desktop", su])
    }
}

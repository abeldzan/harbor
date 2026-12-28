import Foundation

/// A desktop as one file, to keep or to run on another Mac.
extension Desktops {
    public static let copyExtension = "harbor"
    /// What makes a desktop; the rest of its folder is made at each start.
    private static let parts = ["desktop.json", "disk.img", "firmware-vars.fd", installerISO, "key", "key.pub", "setup/installed"]

    /// Writes a shut-down desktop to `file`. Its disk takes there what's written on it, compressed.
    public static func export(_ d: Desktop, to file: URL) async throws {
        // The one harbor-desktop takes: it can't start meanwhile.
        let lock = open(Self.file(d, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw VM.Failure("Could not read \(d.name): \(String(cString: strerror(errno)))") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, state(d) == .stopped else { throw VM.Failure("Shut \(d.name) down to export it.") }
        let part = file.appendingPathExtension("part"), there = parts.filter { FileManager.default.fileExists(atPath: Self.file(d, $0).path) }
        defer { try? FileManager.default.removeItem(at: part) }
        try await tar(["-c", "--zstd", "--options", "zstd:threads=0,zstd:compression-level=1", "-f", part.path, "-C", dir(d.name).path] + there, "write \(file.lastPathComponent)")
        chmod(part.path, 0o600)  // the disk is readable in it
        guard Darwin.rename(part.path, file.path) == 0 else { throw VM.Failure("Could not write \(file.path): \(String(cString: strerror(errno)))") }
    }

    /// Makes a desktop from what `export` wrote, called `name` or what it was. What it had of the other Mac it doesn't get
    /// here: folders, drives, a place on its network, and starting by itself. Whoever made the file could have put anything there.
    @discardableResult
    public static func importCopy(_ file: URL, name: String? = nil) async throws -> Desktop {
        let fm = FileManager.default
        // Not in `root`: until it's complete it isn't a desktop.
        let work = Harbor.root.appendingPathComponent("import-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let was = try await unpack(file, in: work), name = name ?? was.name
        guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
        let taken = (try? await Engine.shared.containers())?.contains { $0.name == name } == true
        guard !taken, !fm.fileExists(atPath: dir(name).path) else { throw VM.Failure("There is already a machine or container named \(name). Import it with another name.") }
        let d = Desktop(name: name, system: was.system, user: was.isISO ? "" : was.user, cpus: max(1, min(was.cpus, ProcessInfo.processInfo.activeProcessorCount)),
                        memoryMiB: max(1024, min(was.memoryMiB, (memorySizes.last ?? 4) * 1024)), net: try freeNetwork(), sharesFiles: false, x86: was.x86, gpu: was.gpu, iso: was.isISO ? was.iso ?? ownISO.name : nil,
                        mac: was.isISO ? Desktop.newMAC() : nil)  // both may be on one network
        try JSONEncoder().encode(d).write(to: work.appendingPathComponent("desktop.json"), options: .atomic)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.moveItem(at: work, to: dir(name))
        return d
    }

    /// Unpacks a copy in the empty folder `work`, and refuses one that has anything but what makes a desktop.
    static func unpack(_ file: URL, in work: URL) async throws -> Desktop {
        let fm = FileManager.default
        try await tar(["-x", "-f", file.path, "-C", work.path], "read \(file.lastPathComponent)")
        func bad(_ why: String) -> VM.Failure { VM.Failure("\(file.lastPathComponent) isn't a machine Harbor exported: \(why).") }
        // A link in place of the disk would have the machine write to that file of the Mac's, and one in place of `setup`,
        // which it shares, would give it that folder.
        for path in try fm.subpathsOfDirectory(atPath: work.path) {
            var s = stat()
            let there = lstat(work.appendingPathComponent(path).path, &s) == 0, kind = s.st_mode & S_IFMT
            guard there, path == "setup" ? kind == S_IFDIR : parts.contains(path) && kind == S_IFREG && s.st_nlink == 1 else { throw bad("it has \(path)") }
            chmod(work.appendingPathComponent(path).path, kind == S_IFDIR ? 0o700 : 0o600)
        }
        chmod(work.path, 0o700)
        for needed in ["desktop.json", "disk.img", "setup/installed"] where !fm.fileExists(atPath: work.appendingPathComponent(needed).path) { throw bad("it has no \(needed)") }
        guard let was = try? JSONDecoder().decode(Desktop.self, from: Data(contentsOf: work.appendingPathComponent("desktop.json"))) else { throw bad("its desktop.json can't be read") }
        guard was.isISO || systems.contains(where: { $0.id == was.system }), was.isISO || isValidUser(was.user) else { throw bad("Harbor doesn't know its system") }
        return was
    }

    private static func tar(_ args: [String], _ what: String) async throws {
        // Harbor's own files need none of the Mac's attributes, and a stranger's shouldn't bring any.
        let args = [args[0], "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags"] + args.dropFirst()
        let (status, said) = try await Task.detached {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); p.arguments = args; p.standardOutput = out; p.standardError = out
            try p.run()
            let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, said)
        }.value
        guard status == 0 else { throw VM.Failure("Could not \(what): \(said.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))") }
    }
}

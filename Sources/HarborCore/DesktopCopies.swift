import Foundation

/// A desktop as one file, to keep or to run on another Mac.
extension Desktops {
    public static let copyExtension = "harbor"
    /// What makes a desktop; the rest of its folder is made at each start.
    private static let parts = ["desktop.json", "disk.img", "firmware-vars.fd", installerISO, "key", "key.pub", "setup/installed"]

    /// Writes a shut-down desktop to `file`. Its disks take there what's written on them, compressed.
    public static func export(_ d: Desktop, to file: URL) async throws {
        // The one harbor-desktop takes: it can't start meanwhile.
        let lock = open(Self.file(d, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw VM.Failure("Could not read \(d.name): \(String(cString: strerror(errno)))") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, state(d) == .stopped else { throw VM.Failure("Shut \(d.name) down to export it.") }
        if let problem = diskProblem(d) { throw VM.Failure(problem) }
        let part = file.appendingPathExtension("part"), there = parts.filter { FileManager.default.fileExists(atPath: Self.file(d, $0).path) } + (d.disks ?? []).map(diskPath)
        defer { try? FileManager.default.removeItem(at: part) }
        // Before there is anything in it: the disk is readable in it.
        guard FileManager.default.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw VM.Failure("Could not write \(part.path)") }
        // -H: a disk that was put elsewhere is a link.
        try await tar(["-c", "-H", "--gzip", "--options", "gzip:compression-level=1", "-f", part.path, "-C", dir(d.name).path] + there, "write \(file.lastPathComponent)")
        guard Darwin.rename(part.path, file.path) == 0 else { throw VM.Failure("Could not write \(file.path): \(String(cString: strerror(errno)))") }
    }

    /// Makes a desktop from what `export` wrote, called `name` or what it was. What it had of the other Mac it doesn't get
    /// here: folders, drives, a place on its network, and starting by itself. Whoever made the file could have put anything there.
    @discardableResult
    public static func importCopy(_ file: URL, name: String? = nil) async throws -> Desktop {
        let fm = FileManager.default
        func check(_ name: String) async throws {
            guard isValidName(name) else { throw VM.Failure("A machine name is lowercase letters, digits and dashes, starting and ending with a letter or digit.") }
            do { try await checkFree(name) } catch { throw VM.Failure("\(error) Rename the file, or give hb import another name.") }
        }
        if let name { try await check(name) }  // before what can take minutes
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Until it's complete it isn't a desktop. On the same disk, where macOS cleans up if this is cut off.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true)
        defer { try? fm.removeItem(at: work) }
        let was = try await unpack(file, in: work), name = name ?? was.name
        try await check(name)
        let d = Desktop(name: name, system: was.system, user: was.isISO ? "" : was.user, cpus: max(1, min(was.cpus, ProcessInfo.processInfo.activeProcessorCount)),
                        memoryMiB: max(1024, min(was.memoryMiB, (memorySizes.last ?? 4) * 1024)), net: try freeNetwork(), sharesFiles: false, x86: was.x86, gpu: was.gpu, iso: was.isISO ? was.iso ?? ownISO.name : nil,
                        mac: was.isISO ? Desktop.newMAC() : nil, disks: was.disks, screen: was.isISO ? was.screen : nil)  // both may be on one network
        try JSONEncoder().encode(d).write(to: work.appendingPathComponent("desktop.json"), options: .atomic)
        if !d.usesFirmware {
            // Whoever has the file has the old one, which is root's. Its next start replaces it (vm/desktop/trust.sh).
            for f in ["key", "key.pub"] { try? fm.removeItem(at: work.appendingPathComponent(f)) }
            try makeKey(work.appendingPathComponent("key"))
        }
        try fm.moveItem(at: work, to: dir(name))
        return d
    }

    /// Unpacks a copy in the empty folder `work`, and refuses one that has anything but what makes a desktop.
    static func unpack(_ file: URL, in work: URL) async throws -> Desktop {
        let fm = FileManager.default
        func bad(_ why: String) -> VM.Failure { VM.Failure("\(file.lastPathComponent) isn't a machine Harbor exported: \(why).") }
        try await tar(["-x", "--exclude", "disk.img", "--exclude", "disks/*", "-f", file.path, "-C", work.path], "read \(file.lastPathComponent)")
        func disk(_ path: String) async throws {
            // macOS fills the holes of up to 16 MB that a file gets as it's written, and a disk has thousands: it could take ten
            // times its size. It fills none if the file is one hole to begin with and what's written skips its cache.
            let disk = open(work.appendingPathComponent(path).path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard disk >= 0 else { throw VM.Failure("Could not write the disk: \(String(cString: strerror(errno)))") }
            defer { close(disk) }
            _ = pwrite(disk, [0], 1, 1 << 43)
            _ = fcntl(disk, F_NOCACHE, 1)
            try await tar(["-x", "-O", "-q", "-f", file.path, path], "read \(file.lastPathComponent)", to: disk)
            let size = lseek(disk, 0, SEEK_CUR)
            guard size > 0 else { throw bad("it has no \(path)") }
            guard ftruncate(disk, size) == 0 else { throw VM.Failure("Could not write the disk: \(String(cString: strerror(errno)))") }
        }
        try await disk("disk.img")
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
        let disks = was.disks ?? []
        guard disks.count <= mostDisks, Set(disks).count == disks.count, disks.allSatisfy(isDiskID) else { throw bad("its list of disks can't be read") }
        // Not before: the folder is Harbor's own now, and no link of the file's.
        if !disks.isEmpty { try fm.createDirectory(at: work.appendingPathComponent("disks"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        for id in disks { try await disk(diskPath(id)) }
        return was
    }

    private static func tar(_ args: [String], _ what: String, to output: Int32? = nil) async throws {
        // Harbor's own files need none of the Mac's attributes, and a stranger's shouldn't bring any.
        let args = [args[0], "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags"] + args.dropFirst()
        let (status, said) = try await Task.detached {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); p.arguments = args; p.standardError = out
            p.standardOutput = output.map { FileHandle(fileDescriptor: $0, closeOnDealloc: false) } ?? out
            p.environment = ["PATH": "/var/empty"]  // for some formats it runs a program, which only a Mac with Homebrew has
            try p.run()
            let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, said)
        }.value
        guard status == 0 else { throw VM.Failure("Could not \(what): \(said.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))") }
    }
}

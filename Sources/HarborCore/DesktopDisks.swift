import Foundation

// Disks a desktop has besides its own, such as a NAS's storage: files that take space on the Mac only as they fill.
// Each is at disks/<id>.img in the desktop's folder: the file itself, or a link to where somebody put it. Its own disk,
// disk.img, can be such a link too.
extension Desktops {
    public struct Disk: Sendable, Equatable, Identifiable {
        /// Eight hex digits, or `systemDisk`.
        public let id: String
        /// Where it really is.
        public let file: URL
        /// Somebody chose that place, so the file stays there when the desktop goes.
        public let isElsewhere: Bool
        /// What it takes on the Mac, and how large it can get.
        public let used: Int64, size: Int64
        /// Why the desktop can't start with it.
        public let problem: String?
    }

    /// The id of the disk that the system is on.
    public static let systemDisk = "system"
    /// harbor-desktop has room for 20 disks, two of which can be the desktop's own and its ISO.
    static let mostDisks = 16

    static func isDiskID(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil }
    static func diskPath(_ id: String) -> String { id == systemDisk ? "disk.img" : "disks/\(id).img" }

    /// Those besides its own.
    public static func disks(_ d: Desktop) -> [Disk] { (d.disks ?? []).map { disk(d, $0) } }

    public static func disk(_ d: Desktop, _ id: String) -> Disk {
        let at = file(d, diskPath(id)), link = try? FileManager.default.destinationOfSymbolicLink(atPath: at.path)
        let real = link.map { URL(fileURLWithPath: $0) } ?? at
        var s = stat(), problem: String?
        if stat(real.path, &s) != 0 || s.st_mode & S_IFMT != S_IFREG {
            s = stat()
            // /Volumes/NAME/…: the drive it's on.
            let parts = real.pathComponents
            problem = parts.count > 3 && parts[1] == "Volumes" && !FileManager.default.fileExists(atPath: "/Volumes/\(parts[2])")
                ? "\(d.name)'s disk \(real.lastPathComponent) is on \(parts[2]), which isn't connected." : "\(d.name)'s disk isn't at \(real.path) any more."
        }
        return Disk(id: id, file: real, isElsewhere: link != nil, used: Int64(s.st_blocks) * 512, size: Int64(s.st_size), problem: problem)
    }

    /// What keeps it from starting: a disk of its own that isn't there.
    public static func diskProblem(_ d: Desktop) -> String? { ([systemDisk] + (d.disks ?? [])).lazy.compactMap { disk(d, $0).problem }.first }

    /// What harbor-desktop gets as open files, by the name Linux has each by in /dev/disk/by-id: drives, then disks.
    static func handedOver(_ d: Desktop) -> [String] { (d.drives ?? []).map(Drives.id) + (d.disks ?? []).map { "harbor-\($0)" } }

    /// Opens its disks besides its own, each for one machine alone. All or none.
    static func openDisks(_ d: Desktop) throws -> [Int32] {
        var opened: [Int32] = []
        do {
            for disk in disks(d) {
                if let problem = disk.problem { throw VM.Failure(problem) }
                let fd = open(disk.file.path, O_RDWR | O_CLOEXEC)
                guard fd >= 0 else { throw VM.Failure("Could not open \(disk.file.path): \(String(cString: strerror(errno)))") }
                // Above the numbers that VM.spawnDetached gives them, as in Drives.receive.
                let high = fcntl(fd, F_DUPFD_CLOEXEC, 64)
                close(fd)
                guard high >= 0 else { throw VM.Failure("Harbor has too many files open.") }
                opened.append(high)
                // Two machines writing to one disk destroy what's on it. harbor-desktop has the lock until it ends.
                guard flock(high, LOCK_EX | LOCK_NB) == 0 else { throw VM.Failure("Another machine is using \(disk.file.path).") }
            }
            return opened
        } catch {
            opened.forEach { close($0) }
            throw error
        }
    }

    // MARK: Changing them

    /// Adds an empty disk of up to `gib` GB, in `folder` or with the rest of the desktop. It has it when it next starts.
    @discardableResult public static func addDisk(_ name: String, gib: Int, in folder: URL? = nil) throws -> Disk {
        guard (1...65536).contains(gib) else { throw VM.Failure("A disk has 1 to 65536 GB.") }
        return try add(name) { d, id in
            let file = try place(d, id, in: folder)
            try makeDisk(file, gib: gib)
            return file
        }
    }

    /// Makes an empty disk, and never in place of a file that's there.
    static func makeDisk(_ file: URL, gib: Int) throws {
        let fd = open(file.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw VM.Failure(errno == EEXIST ? "There already is a \(file.path)." : "Could not make \(file.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard ftruncate(fd, off_t(gib) << 30) == 0 else {
            let why = String(cString: strerror(errno))
            unlink(file.path)
            throw VM.Failure("Could not make a disk of \(gib) GB: \(why)")
        }
    }

    /// Gives it a disk that's a file already, such as one that was taken from another desktop.
    @discardableResult public static func useDisk(_ name: String, _ file: URL) throws -> Disk {
        let file = file.resolvingSymlinksInPath()
        try check(folder: file.deletingLastPathComponent())
        try checkDiskFile(file)
        return try add(name) { _, _ in file }
    }

    private static func add(_ name: String, _ make: (Desktop, String) throws -> URL) throws -> Disk {
        var d = try saved(name)
        guard handedOver(d).count < mostDisks else { throw VM.Failure("\(name) has \(mostDisks) disks and drives, which is as many as it can.") }
        let id = String(format: "%08x", UInt32.random(in: 0...UInt32.max)), at = Self.file(d, diskPath(id))
        try FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = try make(d, id)
        if file != at { try FileManager.default.createSymbolicLink(at: at, withDestinationURL: file) }
        d.disks = (d.disks ?? []) + [id]
        try save(d)
        return disk(d, id)
    }

    /// Takes a disk away from a desktop that's shut down. Its file stays where somebody put it; one in Harbor's own folder
    /// goes to the Trash. Returns where the file is now, if it's still there.
    @discardableResult public static func removeDisk(_ name: String, _ id: String) throws -> URL? {
        try whileOff(name, "take a disk away") { d in
            guard d.disks?.contains(id) == true else { throw VM.Failure("\(name) has no disk \(id).") }
            let had = disk(d, id), at = file(d, diskPath(id))
            var kept: URL? = had.file, d = d
            if had.isElsewhere { try FileManager.default.removeItem(at: at) }  // the link
            else if had.problem == nil {
                var trashed: NSURL?
                try FileManager.default.trashItem(at: at, resultingItemURL: &trashed)
                kept = trashed as URL?
            }
            d.disks = d.disks?.filter { $0 != id }.nilIfEmpty
            try save(d)
            return had.problem == nil ? kept : nil
        }
    }

    /// Moves a disk of a desktop that's shut down to `folder`, or without one to the rest of the desktop. The old file goes
    /// only once the new one is complete and in use.
    public static func moveDisk(_ name: String, _ id: String, to folder: URL?) throws {
        try whileOff(name, "move its disk") { d in
            guard id == systemDisk || d.disks?.contains(id) == true else { throw VM.Failure("\(name) has no disk \(id).") }
            let fm = FileManager.default, had = disk(d, id), at = file(d, diskPath(id)), to = try place(d, id, in: folder)
            if let problem = had.problem { throw VM.Failure(problem) }
            // There already. At `at` there can be the link to the old one, which the new one takes the place of.
            guard to == at ? had.isElsewhere : had.file.resolvingSymlinksInPath() != to.resolvingSymlinksInPath() else { return }
            guard to == at || !fm.fileExists(atPath: to.path) else { throw VM.Failure("There already is a \(to.path).") }
            let part = to.appendingPathExtension("part")
            try? fm.removeItem(at: part)  // of a move that was cut off
            do {
                try copy(had, to: part)
                guard Darwin.rename(part.path, to.path) == 0 else { throw VM.Failure("Could not write \(to.path): \(String(cString: strerror(errno)))") }
            } catch {
                try? fm.removeItem(at: part)
                throw error
            }
            if to != at {
                let link = at.appendingPathExtension("link")
                try? fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: to)
                guard Darwin.rename(link.path, at.path) == 0 else { throw VM.Failure("Could not write \(at.path): \(String(cString: strerror(errno)))") }
            }
            // In the desktop's folder the link has taken its place already.
            if had.file != at { try fm.removeItem(at: had.file) }
        }
    }

    /// Copies a disk with its holes, all the way to the drive. On the same volume it takes no time or space.
    private static func copy(_ disk: Disk, to: URL) throws {
        func failed() -> VM.Failure { VM.Failure("Could not copy the disk to \(to.deletingLastPathComponent().path): \(String(cString: strerror(errno)))") }
        if clonefile(disk.file.path, to.path, 0) == 0 { return }
        if let room = room(in: to.deletingLastPathComponent()), room <= disk.used {
            throw VM.Failure("The disk takes \(ByteCountFormatter.string(fromByteCount: disk.used, countStyle: .file)), and there are only \(ByteCountFormatter.string(fromByteCount: room, countStyle: .file)) free there.")
        }
        // Piece by piece: copyfile keeps holes too, but took minutes of CPU for a few GB of a disk that had been in use.
        let from = open(disk.file.path, O_RDONLY | O_CLOEXEC), fd = open(to.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        defer { close(from); close(fd) }
        guard from >= 0, fd >= 0, copyData(from, fd, size: disk.size) else { throw failed() }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw failed() }
        var s = stat()
        guard fstat(from, &s) == 0, s.st_size == disk.size else { throw VM.Failure("The copy of the disk isn't complete.") }
    }

    /// All that's in a file but its holes. False with errno if it didn't work.
    static func copyData(_ from: Int32, _ to: Int32, size: Int64) -> Bool {
        // Synced first, so what isn't written yet can't pass for a hole.
        guard fsync(from) == 0, ftruncate(to, size) == 0 else { return false }
        let most = 4 << 20, buffer = UnsafeMutableRawPointer.allocate(byteCount: most, alignment: 16)
        defer { buffer.deallocate() }
        var at: off_t = 0
        while true {
            at = lseek(from, at, SEEK_DATA)
            if at < 0 { return errno == ENXIO }  // only a hole is left
            let hole = lseek(from, at, SEEK_HOLE)
            guard hole > at else { return false }
            while at < hole {
                let n = pread(from, buffer, min(most, Int(hole - at)), at)
                guard n > 0 else { return false }
                let written = pwrite(to, buffer, n, at)
                if written >= 0, written < n { errno = ENOSPC }
                guard written == n else { return false }
                at += off_t(n)
            }
        }
    }

    /// Runs `work` while the desktop can't start, be exported or deleted.
    private static func whileOff<T>(_ name: String, _ what: String, _ work: (Desktop) throws -> T) throws -> T {
        let d = try saved(name), lock = open(file(d, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw VM.Failure("Could not read \(name): \(String(cString: strerror(errno)))") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, runningPID(d) == nil else { throw VM.Failure("Shut \(name) down to \(what).") }
        return try work(d)
    }

    /// As it's saved now: hb and the app both change it.
    private static func saved(_ name: String) throws -> Desktop {
        guard let d = list().first(where: { $0.name == name }) else { throw VM.Failure("There is no desktop named \(name).") }
        return d
    }

    // MARK: Where they can be

    static func place(_ d: Desktop, _ id: String, in folder: URL?) throws -> URL {
        guard let folder else { return file(d, diskPath(id)) }
        try check(folder: folder)
        return folder.standardizedFileURL.appendingPathComponent(id == systemDisk ? "\(d.name).img" : "\(d.name)-\(id).img")
    }

    /// What's free on the volume of `folder`, or without one where Harbor has its files.
    static func room(in folder: URL?) -> Int64? {
        (try? (folder ?? root).resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }

    /// What to know before adding a disk that can get larger than there's room for. Nil if there is room.
    public static func tooLarge(gib: Int, in folder: URL?) -> String? {
        guard let room = room(in: folder), Int64(gib) << 30 > room else { return nil }
        return "There are \(ByteCountFormatter.string(fromByteCount: room, countStyle: .file)) free there. Once they're full, the machine can't write to it any more."
    }

    /// Refuses a folder where a disk would take all of its size at once, or be lost with a connection.
    static func check(folder: URL) throws {
        let v = try? folder.resourceValues(forKeys: [.isDirectoryKey, .volumeSupportsSparseFilesKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeNameKey])
        guard let v, v.isDirectory == true else { throw VM.Failure("There is no folder \(folder.path).") }
        let volume = v.volumeName ?? folder.path
        guard v.volumeIsLocal != false else { throw VM.Failure("\(volume) is on the network. A disk has to be on a drive of this Mac.") }
        guard v.volumeIsReadOnly != true else { throw VM.Failure("\(volume) can't be written to.") }
        guard v.volumeSupportsSparseFiles == true else { throw VM.Failure("\(volume) isn't formatted as APFS, so a disk would take all of its size there at once.") }
    }

    /// Refuses what isn't a plain disk, which a desktop would take for an empty one, and what a desktop has.
    static func checkDiskFile(_ file: URL) throws {
        var s = stat()
        guard stat(file.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw VM.Failure("There is no file \(file.path).") }
        guard s.st_size >= 1 << 20, s.st_size % 512 == 0, let f = try? FileHandle(forUpdating: file) else { throw VM.Failure("\(file.lastPathComponent) isn't a disk that Harbor can use.") }
        defer { try? f.close() }
        let head = try f.read(upToCount: 8) ?? Data()
        try f.seek(toOffset: UInt64(s.st_size) - 512)
        let end = try f.read(upToCount: 8) ?? Data()
        for (mark, kind) in [("QFI\u{FB}", "QCOW2"), ("KDMV", "VMDK"), ("vhdxfile", "VHDX"), ("conectix", "VHD"), ("koly", "DMG")] {
            let mark = Data(mark.unicodeScalars.map { UInt8($0.value) })
            guard !head.starts(with: mark), !end.starts(with: mark) else { throw VM.Failure("\(file.lastPathComponent) is a \(kind) file. Harbor needs a raw disk (.img).") }
        }
        for d in list() {
            for id in [systemDisk] + (d.disks ?? []) {
                var other = stat()
                if stat(Self.file(d, diskPath(id)).path, &other) == 0, other.st_dev == s.st_dev, other.st_ino == s.st_ino { throw VM.Failure("\(d.name) has that disk.") }
            }
        }
    }
}

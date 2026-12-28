import Foundation

/// Opens the drives an administrator listed without asking each time, so that a desktop with drives starts with nobody there.
/// launchd runs it as root for one request at a time, so nothing of it runs meanwhile.
///
/// It can't tell Harbor from another program of the same user, which would need Harbor signed with a developer ID. The list
/// is all there is between such a program and a drive, so only an administrator adds to it. macOS has the user allow the
/// helper under Full Disk Access too, and goes by its code: it's signed with the hardened runtime (bundle.sh), without which
/// any program could run its own code in it and have that access.
public enum DriveHelper {
    static let label = "dev.harbor.drives"
    /// Only root can write in this folder. The name is what System Settings shows.
    public static let program = "/Library/PrivilegedHelperTools/Harbor Drives"
    /// The drives by the ID of the user who has them.
    static let list = program + ".json"
    static let job = "/Library/LaunchDaemons/\(label).plist"
    static let socketPath = "/var/run/\(label).sock"

    struct Request: Codable {
        enum What: String, Codable { case open, check, forget }
        let what: What, drive: Drive
    }

    /// What its answer starts with. Anything else is why it didn't.
    private static let done = "+", needsAccess = "!"

    // MARK: As root

    /// Answers the request on `connection`. `list` has to be `owner`'s alone.
    public static func serve(_ connection: Int32) { serve(connection, list: list, owner: 0, connected: Drives.connected, uninstall: uninstall) }

    static func serve(_ connection: Int32, list: String, owner: uid_t, connected: () -> [(drive: Drive, device: String, sector: Int)], uninstall: () -> Void) {
        var user: uid_t = 0, group: gid_t = 0, wait = timeval(tv_sec: 5, tv_usec: 0)
        guard getpeereid(connection, &user, &group) == 0 else { return }
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var said = Data(), piece = [UInt8](repeating: 0, count: 4096)
        let start = ContinuousClock.now
        while said.count <= 4096, start.duration(to: .now) < .seconds(5) {
            let n = read(connection, &piece, piece.count)
            if n < 0 { return }
            if n == 0 { break }
            said.append(contentsOf: piece[..<n])
        }
        guard said.count <= 4096, let request = try? JSONDecoder().decode(Request.self, from: said) else { return send("It didn't understand that.", on: connection) }
        let drive = request.drive
        guard drives(in: list, owner: owner)["\(user)"]?.contains(drive) == true else { return send("No administrator has allowed \(drive.name).", on: connection) }

        if request.what == .forget {
            do {
                let left = try change(list, owner: owner) { $0["\(user)"]?.removeAll { $0 == drive } }
                send(done, on: connection)
                if left.isEmpty { uninstall() }
            } catch { send("\(error)", on: connection) }
            return
        }

        let device: String
        do { device = try Drives.device(of: drive, among: connected()) } catch { return send("\(error)", on: connection) }
        let fd = Darwin.open(raw(device), (request.what == .open ? O_RDWR : O_RDONLY) | O_CLOEXEC)
        guard fd >= 0 else { return send(errno == EPERM ? needsAccess : "Could not open \(drive.name): \(String(cString: strerror(errno)))", on: connection) }
        defer { close(fd) }
        guard request.what == .open else { return send(done, on: connection) }
        // As in Drives.open: another drive may have had its number for a moment, and two machines would destroy what's on it.
        guard (try? Drives.device(of: drive, among: connected())) == device else { return send("\(drive.name) was disconnected meanwhile.", on: connection) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return send("Another machine is using \(drive.name).", on: connection) }
        send(done, on: connection, with: fd)
    }

    /// Those that each user may have opened. None if anyone but `owner` could have changed it.
    static func drives(in list: String, owner: uid_t) -> [String: [Drive]] {
        let fd = Darwin.open(list, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return [:] }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == owner, s.st_mode & 0o022 == 0, let data = try? file.readToEnd() else { return [:] }
        return (try? JSONDecoder().decode([String: [Drive]].self, from: data)) ?? [:]
    }

    /// Adds to what `user` may have opened, for an administrator (`installCommand`). Returns its exit status.
    public static func add(_ drives: String, for user: String) -> Int32 {
        guard let id = uid_t(user), let data = Data(base64Encoded: drives), let new = try? JSONDecoder().decode([Drive].self, from: data) else { return 2 }
        do { _ = try change(list, owner: 0) { $0["\(id)"] = Array(Set(($0["\(id)"] ?? []) + new)) } } catch {
            print(error)
            return 1
        }
        return 0
    }

    /// Changes the list, one process at a time, and returns it. An empty one is removed.
    @discardableResult static func change(_ list: String, owner: uid_t, _ edit: (inout [String: [Drive]]) -> Void) throws -> [String: [Drive]] {
        let lock = Darwin.open(list + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)  // not the list: anyone who can read that could hold its lock
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw VM.Failure("Could not change the list of drives: \(String(cString: strerror(errno)))") }
        defer { close(lock) }
        var all = drives(in: list, owner: owner)
        edit(&all)
        all = all.filter { !$0.value.isEmpty }
        if all.isEmpty { unlink(list) } else {
            try JSONEncoder().encode(all).write(to: URL(fileURLWithPath: list), options: .atomic)
            chmod(list, 0o644)
        }
        return all
    }

    private static let files = [list, list + ".lock", job, program, socketPath]

    /// Removes all of it. launchd ends this process at the last step.
    private static func uninstall() {
        for path in files { unlink(path) }
        Daemon.shell("/bin/launchctl", ["bootout", "system/\(label)"])
    }

    private static func send(_ text: String, on connection: Int32, with fd: Int32? = nil) {
        var bytes = Array(text.utf8.prefix(1024)), control: [UInt32] = [16, UInt32(SOL_SOCKET), UInt32(SCM_RIGHTS), UInt32(bitPattern: fd ?? 0)]  // a cmsghdr of 12 bytes, then the descriptor
        bytes.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                withUnsafeMutablePointer(to: &iov) { v in
                    var m = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: v, msg_iovlen: 1, msg_control: fd == nil ? nil : c.baseAddress, msg_controllen: fd == nil ? 0 : 16, msg_flags: 0)
                    _ = sendmsg(connection, &m, 0)
                }
            }
        }
    }

    /// A drive's raw device: what's written to the other one goes to the drive later, and macOS doesn't say if that fails.
    static func raw(_ device: String) -> String { device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk") }

    // MARK: As the user

    /// Whether it opens all of these. macOS may still not let it: `check` says so.
    public static func allows(_ drives: [Drive]) -> Bool { Set(drives).isSubset(of: mine) }

    private static var mine: [Drive] { drives(in: list, owner: 0)["\(getuid())"] ?? [] }

    public enum Answer: Equatable, Sendable { case works, needsAccess, lacks(Drive), fails(String) }

    /// Whether it opens these drives of a desktop. Nil if nobody has allowed it to open any.
    public static func state(_ drives: [Drive]) -> Answer? {
        let mine = Set(mine)
        guard !mine.isDisjoint(with: drives) else { return nil }
        if let new = drives.first(where: { !mine.contains($0) }) { return .lacks(new) }
        return drives.map(check).first { $0 != .works } ?? .works
    }

    /// Has it open a drive only to read, and close it again.
    public static func check(_ drive: Drive) -> Answer {
        guard let (_, said) = ask(.check, drive) else { return .fails("Harbor's helper for drives doesn't answer. In System Settings, it may be off under Login Items & Extensions.") }
        return said == done ? .works : said == needsAccess ? .needsAccess : .fails(said)
    }

    /// The drive, open, or nil if macOS has to ask for an administrator.
    static func open(_ drive: Drive) throws -> Int32? {
        // Again if it didn't answer: with nobody there, nobody would answer macOS either.
        guard allows([drive]), let (fd, said) = ask(.open, drive) ?? ask(.open, drive), said != needsAccess else { return nil }
        guard let fd else { throw VM.Failure(said) }
        return fd
    }

    /// Lets it open these from now on: macOS asks for an administrator once. Returns what went wrong, if anything.
    public static func allow(_ drives: [Drive]) -> String {
        guard let bundled = Daemon.bundled("harbor-drives") else { return "harbor-drives is missing from the app." }
        guard let data = try? JSONEncoder().encode(drives) else { return "Could not write the list of drives." }
        let said = Daemon.asAdmin(installCommand(from: bundled, adding: data))
        return allows(drives) || said.contains("(-128)") ? "" : said.isEmpty ? "macOS didn't install Harbor's helper for drives." : said  // -128: Cancel
    }

    /// What the names of drives say comes from their hardware, so none of it is in the command as it is.
    // shortcut: one that's installed stays as it is when Harbor updates, since macOS's permission goes by its code. Replace it here once a newer one fixes something.
    /// The drives come last, so that it only has them once the rest is done.
    static func installCommand(from bundled: String, adding data: Data) -> String {
        let program = VM.quote(program), new = VM.quote(Self.program + ".new")
        return ["set -e", "umask 022", "mkdir -p /Library/PrivilegedHelperTools",
                // Its contents alone: with cp or install, whoever may change the app's folder could change root's copy as well.
                "[ -x \(program) ] || { cat \(VM.quote(bundled)) > \(new); chmod 755 \(new); mv -f \(new) \(program); }",
                "echo \(Data(jobPlist().utf8).base64EncodedString()) | base64 -d > \(job)",
                "[ -S \(socketPath) ] && launchctl print system/\(label) >/dev/null 2>&1 || { launchctl bootout system/\(label) 2>/dev/null || true; launchctl bootstrap system \(job); }",
                "\(program) \(getuid()) \(data.base64EncodedString())"].joined(separator: "; ")
    }

    static func jobPlist(label: String = label, program: String = program, socket: String = socketPath) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(label)</string>
          <key>ProgramArguments</key><array><string>\(program)</string></array>
          <key>Sockets</key><dict><key>Listener</key><dict>
            <key>SockPathName</key><string>\(socket)</string>
            <key>SockPathMode</key><integer>438</integer>
          </dict></dict>
          <key>inetdCompatibility</key><dict><key>Wait</key><false/></dict>
        </dict></plist>

        """
    }

    /// Takes these from its list, and it removes itself with the last. Needs no password. False if it didn't answer.
    @discardableResult public static func forget(_ drives: [Drive]) -> Bool { drives.filter { allows([$0]) }.allSatisfy { ask(.forget, $0)?.said == done } }

    /// Removes one that doesn't answer: macOS asks for an administrator. Returns what went wrong, if anything.
    public static func remove() -> String {
        let said = Daemon.asAdmin("launchctl bootout system/\(label) 2>/dev/null; rm -f \(files.map(VM.quote).joined(separator: " "))")
        return mine.isEmpty || said.contains("(-128)") ? "" : said
    }

    /// Those that no desktop has any more.
    public static func forgetUnused() {
        let used = Set(Desktops.list().flatMap { $0.drives ?? [] })
        forget(mine.filter { !used.contains($0) })
    }

    /// Its answer, and the descriptor it sent. Nil if it can't be reached.
    private static func ask(_ what: Request.What, _ drive: Drive) -> (fd: Int32?, said: String)? { ask(Request(what: what, drive: drive), at: socketPath) }

    static func ask(_ request: Request, at path: String) -> (fd: Int32?, said: String)? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var on: Int32 = 1, wait = timeval(tv_sec: 60, tv_usec: 0)  // a drive that sleeps takes a while
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard let data = try? JSONEncoder().encode(request), VM.connectUnix(fd, path), data.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == data.count else { return nil }
        shutdown(fd, SHUT_WR)
        let answer = Drives.receive(fd)
        return answer.fd == nil && answer.said.isEmpty ? nil : answer
    }
}

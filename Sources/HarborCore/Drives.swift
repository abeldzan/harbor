import Foundation
import IOKit

/// An external drive that a desktop has for itself, known by what its hardware says: its /dev/disk number changes, and
/// what's written on it is the desktop's to change.
public struct Drive: Codable, Sendable, Hashable {
    public let name: String
    public let serial: String
    public let bytes: Int64
    public var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// The Mac's external drives, whole, for desktops. Only root may open one, so macOS asks for an administrator each time
/// a desktop with one starts.
// shortcut: no helper that runs as root and opens them unasked; it would need Harbor signed with a developer ID to know who asks.
public enum Drives {
    /// The administrator didn't agree.
    struct Refused: Error, CustomStringConvertible { let description: String }

    /// What there is, and the /dev/disk of each. Never disks inside the Mac, nor disk images.
    static func connected() -> [(drive: Drive, device: String, sector: Int)] {
        func plist(_ args: [String]) -> [String: Any] {
            (try? PropertyListSerialization.propertyList(from: Data(Daemon.shell("/usr/sbin/diskutil", args).utf8), format: nil) as? [String: Any]) ?? [:]
        }
        return (plist(["list", "-plist", "external", "physical"])["WholeDisks"] as? [String] ?? []).compactMap { id in
            let info = plist(["info", "-plist", id])
            guard let bytes = info["Size"] as? Int64, bytes > 0, let serial = serial(id) else { return nil }
            return (Drive(name: info["MediaName"] as? String ?? id, serial: serial, bytes: bytes), "/dev/\(id)", info["DeviceBlockSize"] as? Int ?? 512)
        }
    }

    /// The drives a desktop can be given: those that can be told from all others.
    public static func list() -> [Drive] {
        let all = connected()
        return all.filter { d in d.sector == 512 && all.filter { $0.drive == d.drive }.count == 1 }.map(\.drive)
    }

    private static func serial(_ disk: String) -> String? {
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, disk))
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        func property(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, nil, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        let said = [(property("Device Characteristics") as? [String: Any])?["Serial Number"], property("USB Serial Number"), property("kUSBSerialNumberString")]
        return said.lazy.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    /// Which device a drive is now. Two that say the same can't be told apart, and the wrong one would lose what's on it.
    static func device(of drive: Drive, among all: [(drive: Drive, device: String, sector: Int)]) throws -> String {
        let found = all.filter { $0.drive == drive }
        guard let one = found.first else { throw VM.Failure("\(drive.name) (\(drive.size)) isn't connected.") }
        guard found.count == 1 else { throw VM.Failure("Two connected drives say they are \(drive.name) (\(drive.size)), so Harbor can't tell which is meant.") }
        // Its partitions are counted in its own sectors, and a desktop sees 512 bytes: it would take a full drive for an empty one.
        guard one.sector == 512 else { throw VM.Failure("\(drive.name) has sectors of \(one.sector) bytes, which desktops can't use.") }
        return one.device
    }

    /// Opens drives, which macOS then lets go of until they are closed. All or none.
    static func open(_ drives: [Drive]) throws -> [Int32] {
        guard !drives.isEmpty else { return [] }
        let all = connected(), devices = try drives.map { try device(of: $0, among: all) }
        var opened: [Int32] = []
        do {
            for (drive, device) in zip(drives, devices) {
                let said = Daemon.shell("/usr/sbin/diskutil", ["unmountDisk", device])
                guard said.contains("was successful") else { throw VM.Failure("\(drive.name) is in use on the Mac: \(said.trimmingCharacters(in: .whitespacesAndNewlines))") }
                let fd = try openAsAdmin(device, name: drive.name)
                opened.append(fd)
                // macOS would let two machines write to one drive, which destroys what's on it. The lock goes with the
                // descriptor: harbor-desktop has it until it ends.
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw VM.Failure("Another machine is using \(drive.name).") }
            }
            return opened
        } catch {
            opened.forEach { close($0) }
            throw error
        }
    }

    /// A descriptor for `path` from macOS's authopen, which asks for an administrator and hands it over a socket.
    static func openAsAdmin(_ path: String, name: String, authopen: String = "/usr/libexec/authopen") throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw VM.Failure("Could not open \(name): \(String(cString: strerror(errno)))") }
        let p = Process(), theirs = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { close(pair[0]) }
        p.executableURL = URL(fileURLWithPath: authopen)
        p.arguments = ["-stdoutpipe", "-o", "\(O_RDWR)", path]
        p.standardOutput = theirs
        p.standardError = FileHandle.nullDevice
        try p.run()
        try? theirs.close()  // so that reading ends if authopen does

        // One byte with one descriptor beside it: a cmsghdr of 12 bytes, then the descriptor.
        var byte: UInt8 = 0, control = [UInt32](repeating: 0, count: 8)
        let n = withUnsafeMutablePointer(to: &byte) { b in
            var iov = iovec(iov_base: b, iov_len: 1)
            return control.withUnsafeMutableBytes { c in
                withUnsafeMutablePointer(to: &iov) { v in
                    var m = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: v, msg_iovlen: 1, msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var got: Int
                    repeat { got = recvmsg(pair[0], &m, 0) } while got < 0 && errno == EINTR
                    return got >= 0 && m.msg_controllen >= 16 ? got : -1
                }
            }
        }
        p.waitUntilExit()
        guard n >= 0, control[0] >= 16, control[1] == UInt32(SOL_SOCKET), control[2] == UInt32(SCM_RIGHTS) else {
            throw Refused(description: "\(name) needs an administrator of this Mac to agree each time it's used.")
        }
        let fd = Int32(bitPattern: control[3])
        // harbor-desktop takes numbers from 3 to 63.
        let low = fcntl(fd, F_DUPFD_CLOEXEC, 3)
        close(fd)
        guard (3..<64).contains(low) else {
            if low >= 0 { close(low) }
            throw VM.Failure("Could not open \(name): Harbor has too many files open.")
        }
        return low
    }
}

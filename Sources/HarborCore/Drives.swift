import CryptoKit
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
/// a desktop with one starts, unless one let `DriveHelper` open it.
public enum Drives {
    /// What went wrong once macOS had asked for a password. Another try would ask again.
    struct Asked: Error, CustomStringConvertible { let description: String }

    private static func diskutil(_ args: [String]) -> [String: Any] {
        (try? PropertyListSerialization.propertyList(from: Data(Daemon.shell("/usr/sbin/diskutil", args).utf8), format: nil) as? [String: Any]) ?? [:]
    }

    /// What there is, and the /dev/disk of each. Never disks inside the Mac, nor disk images. One that doesn't tell its
    /// serial number has an empty one here.
    private static func all() -> [(drive: Drive, device: String, sector: Int)] {
        (diskutil(["list", "-plist", "external", "physical"])["WholeDisks"] as? [String] ?? []).compactMap { id in
            let info = diskutil(["info", "-plist", id])
            guard let bytes = info["Size"] as? Int64, bytes > 0 else { return nil }
            return (Drive(name: info["MediaName"] as? String ?? id, serial: serial(id) ?? "", bytes: bytes), "/dev/\(id)", info["DeviceBlockSize"] as? Int ?? 512)
        }
    }

    static func connected() -> [(drive: Drive, device: String, sector: Int)] { all().filter { !$0.drive.serial.isEmpty } }

    /// An external drive that's connected, what the Mac calls the volumes on it, and why a desktop can't have it, if it can't.
    public struct Found: Sendable, Equatable, Identifiable {
        public let drive: Drive, volumes: [String], problem: String?
        let device: String
        public var id: String { device }
    }

    /// `taken`: those that desktops have, and the name of the one that does.
    public static func found(taken: [Drive: String]) -> [Found] {
        found(all(), diskutil(["list", "-plist"])["AllDisksAndPartitions"] as? [[String: Any]] ?? [], taken: taken)
    }

    static func found(_ all: [(drive: Drive, device: String, sector: Int)], _ disks: [[String: Any]], taken: [Drive: String]) -> [Found] {
        all.map { d in
            let problem: String? = d.drive.serial.isEmpty ? "It doesn't tell its serial number, so Harbor couldn't know it again."
                : d.sector != 512 ? "Its sectors have \(d.sector) bytes, which machines can't use."
                : all.filter { $0.drive == d.drive }.count > 1 ? "Another connected drive says it's the same one."
                : taken[d.drive].map { "\($0) has it." }
            return Found(drive: d.drive, volumes: volumes(on: d.device, disks), problem: problem, device: d.device)
        }
    }

    /// `disks` is diskutil's list. APFS's volumes are on a disk of their own there, which says what it's stored on.
    static func volumes(on device: String, _ disks: [[String: Any]]) -> [String] {
        let id = String(device.dropFirst("/dev/".count))
        func parts(_ disk: [String: Any], _ key: String) -> [[String: Any]] { disk[key] as? [[String: Any]] ?? [] }
        return disks.filter { disk in
            disk["DeviceIdentifier"] as? String == id || parts(disk, "APFSPhysicalStores").contains { ($0["DeviceIdentifier"] as? String)?.hasPrefix("\(id)s") == true }
        }.flatMap { [$0] + parts($0, "Partitions") + parts($0, "APFSVolumes") }.compactMap { $0["VolumeName"] as? String }.filter { !["", "EFI"].contains($0) }
    }

    private static func serial(_ disk: String) -> String? {
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, disk))
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        func property(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, nil, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        // Many USB enclosures and docks pass on nothing of the drive's: then it's their own, but not that of a hub before them.
        var usb = media
        IOObjectRetain(usb)
        while usb != 0, IOObjectConformsTo(usb, "IOUSBHostDevice") == 0 {
            var parent: io_object_t = 0
            IORegistryEntryGetParentEntry(usb, kIOServicePlane, &parent)
            IOObjectRelease(usb)
            usb = parent
        }
        defer { if usb != 0 { IOObjectRelease(usb) } }
        func enclosure(_ key: String) -> Any? { usb == 0 ? nil : IORegistryEntryCreateCFProperty(usb, key as CFString, nil, 0)?.takeRetainedValue() }
        let said = [(property("Device Characteristics") as? [String: Any])?["Serial Number"], property("INQUIRY Unit Serial Number"), enclosure("USB Serial Number"), enclosure("kUSBSerialNumberString")]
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

    /// What Linux has a drive by in /dev/disk/by-id, which its settings may go by: at most 20 characters, and from this drive
    /// alone, so that it stays when others come and go. Two in one dock can have the same serial number, so it has more.
    static func id(_ d: Drive) -> String {
        let more = SHA256.hash(data: Data("\(d.name)\n\(d.serial)\n\(d.bytes)".utf8)).prefix(2).map { String(format: "%02x", $0) }.joined()
        return d.serial.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }.suffix(15) + "-" + more
    }

    /// Opens drives, which macOS then lets go of until they are closed. All or none.
    static func open(_ drives: [Drive]) throws -> [Int32] {
        guard !drives.isEmpty else { return [] }
        let all = connected(), devices = try drives.map { try device(of: $0, among: all) }
        func mounted() -> [URL]? { FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) }
        var opened: [Int32] = [], unmounted: [String] = []
        do {
            // All of them before macOS asks for a password: one may be in use.
            for (drive, device) in zip(drives, devices) {
                let before = mounted(), said = Daemon.shell("/usr/sbin/diskutil", ["unmountDisk", device])
                if mounted() != before { unmounted.append(device) }
                guard said.contains("was successful") else { throw VM.Failure("\(drive.name) is in use on the Mac: \(said.trimmingCharacters(in: .whitespacesAndNewlines))") }
            }
            for (drive, device) in zip(drives, devices) {
                let fd = try DriveHelper.open(drive) ?? openAsAdmin(DriveHelper.raw(device), name: drive.name)
                opened.append(fd)
                // Another drive can have got its number while macOS waited for the password. Once open, it keeps it.
                guard (try? Self.device(of: drive, among: connected())) == device else { throw Asked(description: "\(drive.name) was disconnected meanwhile.") }
                // macOS would let two machines write to one drive, which destroys what's on it. The lock goes with the
                // descriptor: harbor-desktop has it until it ends.
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Asked(description: "Another machine is using \(drive.name).") }
            }
            return opened
        } catch {
            opened.forEach { close($0) }
            // The Mac gets back what it had. One it didn't have mounted may be another machine's.
            unmounted.forEach { Daemon.shell("/usr/sbin/diskutil", ["mountDisk", $0]) }
            throw error
        }
    }

    /// A descriptor for `path` from macOS's authopen, which asks for an administrator and hands it over a socket.
    static func openAsAdmin(_ path: String, name: String, authopen: String = "/usr/libexec/authopen") throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw VM.Failure("Could not open \(name): \(String(cString: strerror(errno)))") }
        let p = Process(), errors = Pipe(), theirs = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { close(pair[0]) }
        p.executableURL = URL(fileURLWithPath: authopen)
        p.arguments = ["-stdoutpipe", "-o", "\(O_RDWR)", path]
        p.standardOutput = theirs
        p.standardError = errors
        try p.run()
        try? theirs.close()  // so that reading ends if authopen does

        let given = receive(pair[0]).fd
        p.waitUntilExit()
        guard let given else {
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Asked(description: said.isEmpty || said.contains("AuthorizationCopyRights") ? "\(name) needs an administrator of this Mac to agree each time it's used. The desktop's Settings can change that, under Drives."
                                                                                              : "Could not open \(name): \(said)")
        }
        return given
    }

    /// A short answer from `socket`, and the descriptor that came with it, if any.
    static func receive(_ socket: Int32) -> (fd: Int32?, said: String) {
        var bytes = [UInt8](repeating: 0, count: 1024), control = [UInt32](repeating: 0, count: 8), length: socklen_t = 0
        let n = bytes.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                return withUnsafeMutablePointer(to: &iov) { v in
                    var m = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: v, msg_iovlen: 1, msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var got: Int
                    repeat { got = recvmsg(socket, &m, 0) } while got < 0 && errno == EINTR
                    length = m.msg_controllen
                    return got
                }
            }
        }
        let said = String(decoding: bytes.prefix(max(n, 0)), as: UTF8.self)
        // A cmsghdr of 12 bytes, then the descriptor.
        guard n >= 0, length >= 16, control[0] >= 16, control[1] == UInt32(SOL_SOCKET), control[2] == UInt32(SCM_RIGHTS) else { return (nil, said) }
        // Above the numbers that VM.spawnDetached gives them in the machine's process, so that none takes another's place.
        let fd = Int32(bitPattern: control[3]), high = fcntl(fd, F_DUPFD_CLOEXEC, 64)
        close(fd)
        return (high < 0 ? nil : high, high < 0 ? "Harbor has too many files open." : said)
    }
}

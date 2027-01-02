import Darwin
import Foundation

/// host.harbor.local's ports in machines, containers and Linux desktops are the Mac's, loopback's included: harbor-mac,
/// in the VM and in each desktop, catches connections to the Mac's address there and asks here, with a line
/// "PORT FROM" (vm/guest/harbor-mac.c). Here is the Mac's end of that: it connects to 127.0.0.1 or [::1] and answers 1.
/// Harbor's own ports never answer (the Docker API is on loopback); sandbox machines (no files) and everything with
/// Settings' switch off only reach what listens on every address, as without Harbor.
public final class MacPorts: @unchecked Sendable {
    public static let port: UInt16 = 47321

    /// Settings ▸ Network. Checked per connection, so a change applies at once.
    public static var reachesLoopback: Bool { UserDefaults.standard.object(forKey: "ports.macLoopback") as? Bool ?? true }

    private let lock = NSLock()
    private var sandboxIPs: Set<String> = []
    private let peers: (String) -> Bool
    private let harborPorts: () -> Set<UInt16>

    /// `peers` says who may ask: Harbor's VM and its desktops. `harborPorts` are the ports Harbor's own programs listen on.
    init(peers: @escaping (String) -> Bool = { MacPorts.isHarbor($0) }, harborPorts: @escaping () -> Set<UInt16> = MacPorts.harborListening) {
        self.peers = peers
        self.harborPorts = harborPorts
    }
    public convenience init() { self.init(peers: { MacPorts.isHarbor($0) }, harborPorts: MacPorts.harborListening) }

    /// The addresses of sandbox machines, which don't reach the Mac's loopback.
    public var sandboxes: Set<String> {
        get { lock.withLock { sandboxIPs } }
        set { lock.withLock { sandboxIPs = newValue } }
    }

    /// The VM, or a Linux desktop (each is .2 of its 10.88.N.0/24). Windows and what's from an ISO have no harbor-mac, and a
    /// program in them that asks anyway isn't one Harbor knows.
    static func isHarbor(_ peer: String, desktops: @autoclosure () -> [Desktop] = Desktops.list()) -> Bool {
        peer == VM.guestIP || desktops().contains { $0.takesCommands && "10.88.\($0.net).2" == peer }
    }

    enum Target: Equatable { case loopback(UInt16), address(String, UInt16) }

    /// Where a request goes: the Mac's loopback, or only its address on that network (`local`, what listens on every
    /// address answers there); nil refuses it.
    static func target(_ line: String, peer: String, local: String, loopback: Bool, sandboxes: Set<String>, harbor: () -> Set<UInt16>) -> Target? {
        let words = line.split(separator: " ")
        guard words.count == 2, let port = UInt16(words[0]), port > 0, port != MacPorts.port else { return nil }
        // Only the VM vouches for who connected: a desktop has no sandboxes.
        let sandbox = peer == VM.guestIP && sandboxes.contains(String(words[1]))
        if !loopback || sandbox { return .address(local, port) }
        return harbor().contains(port) ? nil : .loopback(port)
    }

    public func start(on address: String = "0.0.0.0", port: UInt16 = MacPorts.port) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: port.bigEndian,
                            sin_addr: in_addr(s_addr: inet_addr(address)), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 128) == 0 else {
            let e = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EADDRINUSE)
        }
        var got = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        Thread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { usleep(50_000); continue }  // out of descriptors, usually: until some close
                Thread { [self] in serve(c) }.start()
            }
        }.start()
        return UInt16(bigEndian: got.sin_port)
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        guard let peer = Self.address(c, peer: true), peers(peer), let local = Self.address(c, peer: false), let line = Self.line(c),
              let target = Self.target(line, peer: peer, local: local, loopback: Self.reachesLoopback, sandboxes: sandboxes,
                                       harbor: harborPorts) else { return }
        let out: Int32
        switch target {
        case .loopback(let port): out = Self.connect("127.0.0.1", port) ?? Self.connect("::1", port) ?? -1
        case .address(let a, let port): out = Self.connect(a, port) ?? -1
        }
        guard out >= 0 else { return }
        defer { close(out) }
        var one: UInt8 = 1
        guard write(c, &one, 1) == 1 else { return }
        let up = Thread { Self.pass(c, out) }
        up.start()
        Self.pass(out, c)
        while !up.isFinished { usleep(10_000) }
    }

    /// One direction until it ends, then the end goes on: a half-close.
    private static func pass(_ from: Int32, _ to: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(from, &buf, buf.count)
            if n <= 0 { break }
            var at = 0
            while at < n {
                let w = buf[at..<n].withUnsafeBytes { write(to, $0.baseAddress, n - at) }
                if w <= 0 { shutdown(to, SHUT_WR); return }
                at += w
            }
        }
        shutdown(to, SHUT_WR)
    }

    /// The request line, short and ended by a newline, or nil.
    private static func line(_ fd: Int32) -> String? {
        var bytes: [UInt8] = [], b: UInt8 = 0
        while bytes.count < 64, read(fd, &b, 1) == 1 {
            if b == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(b)
        }
        return nil
    }

    private static func address(_ fd: Int32, peer: Bool) -> String? {
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer ? getpeername(fd, $0, &n) : getsockname(fd, $0, &n) } }
        guard ok == 0, a.sin_family == sa_family_t(AF_INET) else { return nil }
        return String(cString: inet_ntoa(a.sin_addr))
    }

    private static func connect(_ host: String, _ port: UInt16) -> Int32? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let r = res else { return nil }
        defer { freeaddrinfo(res) }
        let fd = socket(r.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard Darwin.connect(fd, r.pointee.ai_addr, r.pointee.ai_addrlen) == 0 else { close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    // MARK: Harbor's own ports

    /// Programs of Harbor's, whose loopback ports (the Docker and Kubernetes APIs among them) aren't for machines.
    static let programs: Set<String> = ["Harbor", "harbord", "hb", "harbor-vm", "harbor-desktop"]

    /// The TCP ports Harbor's programs listen on only on loopback, any of them running now: the Docker and Kubernetes
    /// APIs (hb opens the Docker API too while it runs). Published container ports listen on every address, and stay.
    static func harborListening() -> Set<UInt16> {
        var ports: Set<UInt16> = []
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        // For each connection, over every process of the Mac: a URL of each path made this take 8 ms.
        for pid in pids.prefix(max(count, 0)) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  programs.contains((String(cString: path) as NSString).lastPathComponent) else { continue }
            ports.formUnion(listening(pid))
        }
        return ports
    }

    private static func listening(_ pid: pid_t) -> Set<UInt16> {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
        var ports: Set<UInt16> = []
        for f in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size) where f.proc_fdtype == PROX_FDTYPE_SOCKET {
            var s = socket_fdinfo()
            guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDSOCKETINFO, &s, Int32(MemoryLayout<socket_fdinfo>.size)) == MemoryLayout<socket_fdinfo>.size,
                  s.psi.soi_kind == SOCKINFO_TCP, s.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let ini = s.psi.soi_proto.pri_tcp.tcpsi_ini
            var v6 = ini.insi_laddr.ina_6, loop6 = in6addr_loopback
            let loopback = ini.insi_vflag & UInt8(INI_IPV4) != 0 ? UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr) >> 24 == 127
                : memcmp(&v6, &loop6, MemoryLayout<in6_addr>.size) == 0
            guard loopback else { continue }
            ports.insert(UInt16(bigEndian: UInt16(truncatingIfNeeded: s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)))
        }
        return ports
    }
}

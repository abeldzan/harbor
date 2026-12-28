import Foundation

/// Byte relays from sockets on the Mac into the VM: Harbor's Docker socket, each published container port on
/// localhost (like Docker Desktop), and loopback ports for the app's own API calls. They reach the
/// VM over vsock through harbor-relay in the guest, never over its IP: macOS keeps apps off local-network addresses
/// unless the user grants Local Network access. The client's bytes go in frames (an empty one marks its end, which
/// harbor-relay turns into a half-close), because libkrun drops a vsock connection that the Mac side half-closes.
final class Relay: @unchecked Sendable {
    private let fd: Int32
    /// What harbor-relay connects to: "unix:/var/run/docker.sock" or "tcp:10.87.0.2:8080".
    let target: String
    private let closed = ManagedAtomicFlag()
    /// The port it listens on (for loopback relays opened on port 0).
    let port: UInt16
    /// Bound on every address: other devices on the network reach it, unless `exposeToNetwork` is off.
    private let wildcard: Bool
    /// Published on 127.0.0.1 only, though bound on every address (see `binding`).
    private let loopbackOnly: Bool

    /// Settings ▸ General: published ports answer other devices on the network (Docker Desktop's default), or only
    /// this Mac. Checked per connection, so a change applies at once.
    public static var exposeToNetwork: Bool { UserDefaults.standard.object(forKey: "ports.exposeToNetwork") as? Bool ?? true }

    private init(fd: Int32, target: String, port: UInt16, wildcard: Bool = false, loopbackOnly: Bool = false) {
        self.fd = fd
        self.target = target
        self.port = port
        self.wildcard = wildcard
        self.loopbackOnly = loopbackOnly
        Thread { [self] in acceptLoop() }.start()
    }

    static let docker = "unix:/var/run/docker.sock"

    /// A peer on this Mac: 127.0.0.0/8 or an address of one of its interfaces.
    static func isLocal(_ addr: in_addr) -> Bool {
        if UInt32(bigEndian: addr.s_addr) >> 24 == 127 { return true }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            if let a = i.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
                let mine = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if mine == addr.s_addr { return true }
            }
            p = i.pointee.ifa_next
        }
        return false
    }

    /// Where a port published on `address` listens. macOS keeps ports below 1024 on one address for root, but not on all
    /// of them: one published on 127.0.0.1 listens on all, and `allows` turns away what isn't loopback.
    static func binding(_ address: String, _ port: UInt16) -> (address: String, loopbackOnly: Bool) {
        address == "127.0.0.1" && (1..<1024).contains(port) ? ("0.0.0.0", true) : (address, false)
    }

    /// Whether a peer may connect: anyone to a port on one address; on all of them, as `exposeToNetwork` says.
    static func allows(_ peer: in_addr, wildcard: Bool, loopbackOnly: Bool) -> Bool {
        if loopbackOnly { return UInt32(bigEndian: peer.s_addr) >> 24 == 127 }
        return !wildcard || exposeToNetwork || isLocal(peer)
    }

    /// Listens on a Unix socket (replacing a stale one).
    static func unix(_ path: String, to target: String) throws -> Relay {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard fd >= 0, bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, listen(fd, 128) == 0 else {
            let e = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        chmod(path, 0o600)
        return Relay(fd: fd, target: target, port: 0)
    }

    /// Listens on an IPv4 address and port of the Mac (port 0: any free port, see `port`).
    static func tcp(_ address: String, _ port: UInt16, to target: String) throws -> Relay {
        let (address, loopbackOnly) = binding(address, port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &addr.sin_addr)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard fd >= 0, rc else {
            let e = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        return Relay(fd: fd, target: target, port: UInt16(bigEndian: addr.sin_port), wildcard: address == "0.0.0.0", loopbackOnly: loopbackOnly)
    }

    func stop() {
        if closed.set() {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop() {
        while !closed.isSet {
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) } }
            if client < 0 {
                // Out of descriptors, usually: until some close. stop() ends the loop.
                if errno != EINTR, errno != ECONNABORTED { usleep(50_000) }
                continue
            }
            if !Self.allows(peer.sin_addr, wildcard: wildcard, loopbackOnly: loopbackOnly) {
                close(client)
                continue
            }
            // The VM side is opened here, so the thread's start-up overlaps the VM's work on the connection.
            guard let upstream = Self.open(target, sending: client) else {
                close(client)
                continue
            }
            Thread { Self.bridge(client, upstream) }.start()
        }
    }

    /// Opens `target` and sends along whatever the client has already sent (an HTTP request, usually) with the
    /// target line, in one packet.
    private static func open(_ target: String, sending client: Int32) -> Int32? {
        var first = [UInt8](repeating: 0, count: 4 + 65532)
        let n = first.withUnsafeMutableBytes { recv(client, $0.baseAddress! + 4, 65532, MSG_DONTWAIT) }
        if n > 0 {
            first[0] = UInt8(n >> 24 & 0xFF); first[1] = UInt8(n >> 16 & 0xFF); first[2] = UInt8(n >> 8 & 0xFF); first[3] = UInt8(n & 0xFF)
        }
        return open(target, then: n > 0 ? first[..<(4 + n)] : [])
    }

    private static func bridge(_ client: Int32, _ upstream: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let done = DispatchGroup()
        done.enter()
        Thread {
            // The client's bytes, framed; an empty frame when it's done sending.
            var buf = [UInt8](repeating: 0, count: 4 + 65536)
            while true {
                let n = buf.withUnsafeMutableBytes { read(client, $0.baseAddress! + 4, 65536) }
                if !sendFrame(upstream, &buf, max(n, 0)) || n <= 0 { break }
            }
            done.leave()
        }.start()
        // The target's bytes until its empty frame (or the VM going away); then the client is done too.
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = readFrame(upstream, &buf)
            if n <= 0 || !writeAll(client, buf, n) { break }
        }
        shutdown(client, SHUT_RDWR)
        // Closing this end first matters: see harbor-relay.c.
        shutdown(upstream, SHUT_RDWR)
        done.wait()
        close(client)
        close(upstream)
    }

    // MARK: harbor-relay's protocol (see harbor-relay.c): a target line, then frames both ways (4-byte big-endian
    // length, then data); an empty frame ends a direction; the Mac closes first.

    /// A connection to `target` through harbor-relay (with `then`, already framed, sent along), or nil if the VM
    /// isn't running.
    static func open(_ target: String, then: ArraySlice<UInt8> = []) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let header = Array((target + "\n").utf8) + then
        guard fd >= 0, VM.connectUnix(fd, VM.relaySocket), writeAll(fd, header, header.count) else {
            if fd >= 0 { close(fd) }
            return nil
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // A Unix socket's 8 KiB default send buffer throttles uploads (the sender's buffer is the window).
        var size: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// Sends `count` bytes that sit at `buf[4...]` (0: the end of input).
    static func sendFrame(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        buf[0] = UInt8(count >> 24 & 0xFF); buf[1] = UInt8(count >> 16 & 0xFF); buf[2] = UInt8(count >> 8 & 0xFF); buf[3] = UInt8(count & 0xFF)
        return writeAll(fd, buf, 4 + count)
    }

    /// Reads one frame into `buf` (64 KiB): its length, 0 at the end, -1 if the connection broke.
    static func readFrame(_ fd: Int32, _ buf: inout [UInt8]) -> Int {
        guard readAll(fd, &buf, 4) else { return -1 }
        let n = Int(buf[0]) << 24 | Int(buf[1]) << 16 | Int(buf[2]) << 8 | Int(buf[3])
        guard n <= buf.count else { return -1 }
        return n == 0 ? 0 : readAll(fd, &buf, n) ? n : -1
    }

    private static func readAll(_ fd: Int32, _ buf: inout [UInt8], _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + off, count - off) }
            if r <= 0 { return false }
            off += r
        }
        return true
    }

    private static func writeAll(_ fd: Int32, _ buf: [UInt8], _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let w = buf.withUnsafeBytes { write(fd, $0.baseAddress! + off, count - off) }
            if w <= 0 { return false }
            off += w
        }
        return true
    }
}

/// A published UDP port on the Mac. Each client (address and port) gets its own connection through harbor-relay to a
/// connected UDP socket in the VM ("dgram:" target), one datagram to a frame; a client quiet for two minutes is let go.
/// Each frame starts with a 0 byte, so an empty datagram isn't the empty frame that ends a connection.
final class UDPRelay: @unchecked Sendable {
    private let fd: Int32
    private var target: String
    private let wildcard: Bool
    private let loopbackOnly: Bool
    private let closed = ManagedAtomicFlag()
    private let lock = NSLock()
    private var sessions: [String: (fd: Int32, last: Date)] = [:]

    init(_ address: String, _ port: UInt16, to target: String) throws {
        let (address, loopbackOnly) = Relay.binding(address, port)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard fd >= 0, ok else {
            let e = errno
            if fd >= 0 { close(fd) }
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        self.fd = fd
        self.target = target
        wildcard = address == "0.0.0.0"
        self.loopbackOnly = loopbackOnly
        Thread { [self] in receive() }.start()
    }

    /// Stops within a quarter second (macOS doesn't wake a UDP socket's reader on shutdown, so the loop polls).
    func stop() { _ = closed.set() }

    /// Sends to another target from now on, as a container made again has another address.
    func retarget(_ new: String) {
        lock.withLock {
            guard new != target else { return }
            target = new
            for s in sessions.values { shutdown(s.fd, SHUT_RDWR) }  // their threads close them
            sessions = [:]
        }
    }

    private func receive() {
        var buf = [UInt8](repeating: 0, count: 5 + 65536)
        var swept = Date()
        while !closed.isSet {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 250) > 0 {
                var peer = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { b in
                    withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress! + 5, 65536, 0, $0, &len) } }
                }
                if n >= 0, Relay.allows(peer.sin_addr, wildcard: wildcard, loopbackOnly: loopbackOnly), let up = session(peer) {
                    buf[4] = 0
                    _ = Relay.sendFrame(up, &buf, n + 1)
                }
            }
            if Date().timeIntervalSince(swept) > 10 {
                swept = Date()
                lock.withLock { for s in sessions.values where swept.timeIntervalSince(s.last) > 120 { shutdown(s.fd, SHUT_RDWR) } }
            }
        }
        lock.withLock { for s in sessions.values { shutdown(s.fd, SHUT_RDWR) } }
        close(fd)
    }

    /// The client's connection into the VM, opened on its first datagram, with a thread that sends replies back.
    private func session(_ peer: sockaddr_in) -> Int32? {
        let key = "\(peer.sin_addr.s_addr):\(peer.sin_port)"
        if let up = lock.withLock({ () -> Int32? in sessions[key]?.last = Date(); return sessions[key]?.fd }) { return up }
        guard let up = Relay.open(lock.withLock { target }) else { return nil }
        lock.withLock { sessions[key] = (up, Date()) }
        Thread { [self] in
            var buf = [UInt8](repeating: 0, count: 1 + 65536)
            var peer = peer
            while !closed.isSet {
                let n = Relay.readFrame(up, &buf)
                if n <= 0 { break }
                lock.withLock { sessions[key]?.last = Date() }
                _ = buf.withUnsafeBytes { b in
                    withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress! + 1, n - 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                }
            }
            // Only this thread closes the connection (the Mac closes first: see harbor-relay.c); others shut it down.
            lock.withLock { if sessions[key]?.fd == up { sessions[key] = nil } }
            close(up)
        }.start()
        return up
    }
}

/// Keeps a localhost listener for each port containers publish, like Docker Desktop: `-p 8080:80` answers on the
/// Mac's port 8080 (all interfaces for 0.0.0.0, only loopback for 127.0.0.1), and `-p 5353:53/udp` likewise.
final class PortForwards: @unchecked Sendable {
    private var relays: [String: Relay] = [:]
    private var udp: [String: UDPRelay] = [:]
    private var failed: Set<String> = []

    /// Opens listeners for new ports and closes those no container or LoadBalancer service publishes any more.
    func sync(_ containers: [ContainerView], services: [ServiceRow] = []) {
        let want = Self.covered(Self.wanted(services).merging(Self.wanted(containers)) { _, container in container })
        for (key, relay) in relays where want[key] != relay.target {
            relay.stop()
            relays[key] = nil
            trace("ports: stopped forwarding \(key)")
        }
        for (key, relay) in udp where want[key] == nil {
            relay.stop()
            udp[key] = nil
            trace("ports: stopped forwarding \(key)")
        }
        for (key, relay) in udp { relay.retarget(want[key]!) }
        failed.formIntersection(want.keys)
        // One another program has is tried again each time, until that program lets it go.
        for (key, target) in want where relays[key] == nil && udp[key] == nil {
            let isUDP = key.hasPrefix("udp:")
            let parts = key.dropFirst(isUDP ? 4 : 0).split(separator: ":")
            guard parts.count == 2, let port = UInt16(parts[1]) else { continue }
            do {
                if isUDP { udp[key] = try UDPRelay(String(parts[0]), port, to: target) } else { relays[key] = try Relay.tcp(String(parts[0]), port, to: target) }
                failed.remove(key)
                trace("ports: forwarding \(key)")
            } catch {
                if failed.insert(key).inserted { trace("ports: cannot listen on \(key): \(error) (it stays reachable at \(VM.guestIP):\(port))") }
            }
        }
    }

    /// Kubernetes LoadBalancer services answer on the VM's address (k3s's service load balancer);
    /// Harbor also puts them on localhost. Keyed "address:port" on the Mac, valued where harbor-relay connects in the VM.
    static func wanted(_ services: [ServiceRow]) -> [String: String] {
        var out: [String: String] = [:]
        for s in services { for port in s.hostPorts { out["0.0.0.0:\(port)"] = "tcp:\(VM.guestIP):\(port)" } }
        return out
    }

    /// Each published TCP and UDP port of a running container (UDP keys start "udp:"). In the VM, docker-proxy
    /// listens on the address the port was published on: 0.0.0.0, or only loopback for `127.0.0.1:8080:80` (as
    /// Compose files often write), so the relay connects to the VM's loopback, which both answer on.
    static func wanted(_ containers: [ContainerView]) -> [String: String] {
        var out: [String: String] = [:]
        for c in containers where c.isRunning {
            for p in c.ports where p.proto == "tcp" || p.proto == "udp" {
                guard let pub = p.publicPort, !p.ip.contains(":") else { continue }
                let udp = p.proto == "udp" ? "udp:" : ""
                // UDP goes to the container itself: docker-proxy drops empty datagrams (its copy loop writes nothing
                // for a 0-byte read). A host-network container has no IP of its own, and no docker-proxy either.
                let target = udp.isEmpty ? "tcp:127.0.0.1:\(pub)" : c.ipAddress.map { "dgram:\($0):\(p.privatePort)" } ?? "dgram:127.0.0.1:\(pub)"
                out["\(udp)\(p.ip.isEmpty ? "0.0.0.0" : p.ip):\(pub)"] = target
            }
        }
        return covered(out)
    }

    /// Without the loopback ports that one bound on all addresses covers.
    static func covered(_ ports: [String: String]) -> [String: String] {
        var out = ports
        for key in out.keys {
            let udp = key.hasPrefix("udp:") ? "udp:" : "", addr = key.dropFirst(udp.count)
            if addr.hasPrefix("127.0.0.1:"), out[udp + "0.0.0.0:" + addr.dropFirst(10)] != nil { out[key] = nil }
        }
        return out
    }
}

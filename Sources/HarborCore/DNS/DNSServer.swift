import Foundation
import dnssd

/// A small authoritative server for `*.harbor.local` that forwards everything else upstream.
/// It answers the Mac (via /etc/resolver/harbor.local) and containers (their resolv.conf points at the gateway).
public final class DNSServer: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: [UInt32]] = [:]
    /// Per-container `extra_hosts`, keyed by the container's IP.
    private var extraHosts: [UInt32: [String: UInt32]] = [:]
    /// (subnet, mask, gateway) for each container network, to answer host.docker.internal per network.
    private var networks: [(UInt32, UInt32, UInt32)] = []
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "harbor.dns", attributes: .concurrent)

    public init() {}

    /// Replaces the name table. Names are lowercase FQDNs without the trailing dot.
    public func update(
        records: [String: [String]], networks: [(subnet: String, prefix: Int, gateway: String)],
        extraHosts: [String: [String: String]] = [:]
    ) {
        var r: [String: [UInt32]] = [:]
        for (name, ips) in records { r[name.lowercased()] = ips.compactMap(Self.ipv4) }
        var x: [UInt32: [String: UInt32]] = [:]
        for (client, hosts) in extraHosts {
            guard let c = Self.ipv4(client) else { continue }
            for (name, ip) in hosts { if let a = Self.ipv4(ip) { x[c, default: [:]][name.lowercased()] = a } }
        }
        let n = networks.compactMap { net -> (UInt32, UInt32, UInt32)? in
            guard let s = Self.ipv4(net.subnet), let g = Self.ipv4(net.gateway) else { return nil }
            let mask: UInt32 = net.prefix == 0 ? 0 : ~UInt32(0) << (32 - UInt32(net.prefix))
            return (s & mask, mask, g)
        }
        lock.withLock {
            self.records = r
            self.networks = n
            self.extraHosts = x
        }
    }

    public func lookup(_ name: String) -> [String] {
        lock.withLock { Self.match(name.lowercased(), in: records) ?? [] }.map(Self.format)
    }

    /// The name's own record, else its nearest parent's under the domain: every name answers for its subdomains
    /// (`api.web.harbor.local` → `web.harbor.local`), as apps with per-tenant or per-branch hosts expect.
    static func match<T>(_ name: String, in records: [String: T]) -> T? {
        var n = Substring(name)
        let suffix = "." + Harbor.domain
        while n.hasSuffix(suffix) {
            if let r = records[String(n)] { return r }
            guard let dot = n.firstIndex(of: ".") else { break }
            n = n[n.index(after: dot)...]
        }
        return records[name]
    }

    public func start(port: UInt16 = 53) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        // 0.0.0.0: macOS lets unprivileged processes bind low ports only on the wildcard address.
        addr.sin_addr.s_addr = INADDR_ANY
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else {
            let e = errno
            close(fd)
            throw POSIXError(.init(rawValue: e) ?? .EADDRINUSE)
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "harbor.dns.read"))
        src.setEventHandler { [weak self] in self?.receive() }
        src.resume()
        source = src
    }

    private func receive() {
        var buf = [UInt8](repeating: 0, count: 4096)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
        }
        guard n > 12 else { return }
        let packet = Array(buf[0..<n])
        let client = UInt32(bigEndian: from.sin_addr.s_addr)
        queue.async { [self] in
            guard let reply = respond(to: packet, from: client) else { return }
            var to = from
            _ = reply.withUnsafeBytes { bytes in
                withUnsafePointer(to: &to) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes.baseAddress, reply.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    /// Builds the reply for one query; nil drops it.
    func respond(to q: [UInt8], from client: UInt32) -> [UInt8]? {
        guard let (name, qtype, qend) = Self.parseQuestion(q) else { return nil }
        let isLoopback = client >> 24 == 127
        let gateway = lock.withLock { networks.first { client & $0.1 == $0.0 }?.2 }
        // Only the Mac itself and containers may use us; we are bound to every interface.
        guard isLoopback || gateway != nil else { return Self.reply(q, qend, rcode: 5, answers: []) }

        let lower = name.lowercased()
        let (found, mask, extra) = lock.withLock {
            (Self.match(lower, in: records), networks.first { client & $0.1 == $0.0 }?.1, extraHosts[client]?[lower])
        }
        var ips = found
        if let found, let mask {
            // Like Docker: answer with the address on the network the asker shares with the target.
            let same = found.filter { $0 & mask == client & mask }
            if !same.isEmpty { ips = same }
        }
        if lower == "host.docker.internal" || lower == "host.\(Harbor.domain)" || lower == "gateway.docker.internal" {
            ips = [gateway ?? Self.ipv4("127.0.0.1")!]
        }
        if let extra { ips = [extra] }
        if let ips {
            return Self.reply(q, qend, rcode: 0, answers: qtype == 1 || qtype == 255 ? ips : [])
        }
        if lower == Harbor.domain || lower.hasSuffix("." + Harbor.domain) {
            return Self.reply(q, qend, rcode: 3, answers: [])
        }
        return forward(q)
    }

    /// Answers a query Harbor doesn't own through macOS's resolver (mDNSResponder), so it follows the Mac's DNS
    /// settings (VPN split DNS included) and needs no Local Network access, which sending to a router would.
    func forward(_ q: [UInt8]) -> [UInt8]? {
        guard let (name, qtype, qend) = Self.parseQuestion(q) else { return nil }
        let records = SystemResolver.query(name, type: qtype)
        guard let records else { return Self.reply(q, qend, rcode: 2, answers: []) }  // SERVFAIL: no answer in time
        var r = Array(q[0..<2])
        r += [0x80 | (q[2] & 0x01), 0x80]  // QR, RD copied; RA; NOERROR
        r += [0, 1, UInt8(records.count >> 8), UInt8(records.count & 0xFF), 0, 0, 0, 0]
        r += q[12..<qend]
        for rec in records {
            r += [0xC0, 0x0C, UInt8(rec.type >> 8), UInt8(rec.type & 0xFF), 0, 1]  // the question's name, type, IN
            r += [UInt8(rec.ttl >> 24), UInt8(rec.ttl >> 16 & 0xFF), UInt8(rec.ttl >> 8 & 0xFF), UInt8(rec.ttl & 0xFF)]
            r += [UInt8(rec.data.count >> 8), UInt8(rec.data.count & 0xFF)] + rec.data
        }
        return r
    }

    // MARK: Wire format

    static func parseQuestion(_ p: [UInt8]) -> (String, UInt16, Int)? {
        guard p.count > 12, p[4] == 0, p[5] >= 1 else { return nil }
        var i = 12
        var labels: [String] = []
        while i < p.count, p[i] != 0 {
            let len = Int(p[i])
            guard len < 64, i + 1 + len <= p.count else { return nil }
            labels.append(String(decoding: p[(i + 1)..<(i + 1 + len)], as: UTF8.self))
            i += 1 + len
        }
        guard i + 5 <= p.count else { return nil }
        let qtype = UInt16(p[i + 1]) << 8 | UInt16(p[i + 2])
        return (labels.joined(separator: "."), qtype, i + 5)
    }

    static func reply(_ q: [UInt8], _ qend: Int, rcode: UInt8, answers: [UInt32]) -> [UInt8] {
        var r = Array(q[0..<2])
        let rd = q[2] & 0x01
        r += [0x84 | rd, 0x80 | rcode]  // QR, AA, RD copied; RA; rcode
        r += [0, 1, 0, UInt8(answers.count), 0, 0, 0, 0]
        r += q[12..<qend]
        for ip in answers {
            r += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 5, 0, 4]  // name ptr, A, IN, TTL 5s, len 4
            r += [UInt8(ip >> 24), UInt8(ip >> 16 & 0xFF), UInt8(ip >> 8 & 0xFF), UInt8(ip & 0xFF)]
        }
        return r
    }

    static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
        return parts[0] << 24 | parts[1] << 16 | parts[2] << 8 | parts[3]
    }

    static func format(_ ip: UInt32) -> String { "\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)" }
}

extension DNSServer {
    /// Every name Harbor serves for running containers, each with all of the container's IPs: `name.harbor.local`,
    /// and for compose `service.project.harbor.local` and `name.project.harbor.local`. Kubernetes' containers are
    /// left out (their pods have cluster DNS).
    /// Names answer with the addresses the Mac can reach: those in Harbor's network, or the container's alias
    /// (`Aliases`) when it has none there.
    static func records(_ containers: [ContainerView], aliases: [String: String] = [:], closed: Set<String> = [],
                        services: [ServiceRow] = [], pods: [PodRow] = []) -> [String: [String]] {
        var r: [String: [String]] = [:]
        for s in services {
            guard let name = s.domain?.lowercased() else { continue }
            if let ip = s.clusterIP { r[name] = [ip]; continue }
            // Headless: its running pods' IPs, and each pod by name under it (how a StatefulSet's pods are reached).
            for p in pods where s.selects(p) && p.status == "Running" {
                guard let ip = p.ip else { continue }
                r[name, default: []].append(ip)
                r["\(p.name.lowercased()).\(name)"] = [ip]
            }
        }
        // k8s.harbor.local and every name under it: the VM's address, where k3s puts LoadBalancer services, such as
        // an ingress controller on 80 and 443. (`services` is empty while Kubernetes is off; it always has "kubernetes".)
        if !services.isEmpty { r["k8s.\(Harbor.domain)"] = [VM.guestIP] }
        for c in containers where c.isRunning && !c.isKubernetes {
            let ips = Aliases.nameIPs(c, aliases: aliases, closed: closed)
            guard !ips.isEmpty else { continue }
            func add(_ name: String, _ ips: [String]) { r[name.lowercased(), default: []] += ips }
            for name in c.names { add(name, ips) }
            for x in c.customDomains { add(x.name, x.port == nil ? ips : aliases["\(c.id)@\(x.name)"].map { [$0] } ?? ips) }
        }
        return r.mapValues { Array(Set($0)).sorted() }
    }
}

/// One lookup through mDNSResponder: the records of the asked type, [] when there are none, nil on timeout.
enum SystemResolver {
    struct Record { let type: UInt16; let ttl: UInt32; let data: [UInt8] }

    final class Box {
        var records: [Record] = []
        var done = false
        var failed = false
        let type: UInt16
        init(type: UInt16) { self.type = type }
    }

    static func query(_ name: String, type: UInt16, timeout: Int32 = 3000) -> [Record]? {
        let box = Box(type: type)
        var ref: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        // ReturnIntermediates: also report "no such record" instead of waiting for one.
        let err = DNSServiceQueryRecord(&ref, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, name, type, 1, { _, flags, _, error, _, rrtype, _, rdlen, rdata, ttl, ctx in
            let box = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
            if error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, rrtype == box.type || box.type == 255, let rdata {
                box.records.append(Record(type: rrtype, ttl: ttl, data: Array(UnsafeRawBufferPointer(start: rdata, count: Int(rdlen)))))
            } else if error != kDNSServiceErr_NoError, error != kDNSServiceErr_NoSuchRecord {
                box.failed = true
            }
            // CNAMEs arrive before the records they lead to; wait for those unless this was the last of a batch of answers.
            if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, error != kDNSServiceErr_NoError || rrtype == box.type || box.type == 255 {
                box.done = true
            }
        }, ctx)
        guard err == kDNSServiceErr_NoError, let ref else { return nil }
        defer { DNSServiceRefDeallocate(ref) }
        let fd = DNSServiceRefSockFD(ref)
        let deadline = Date().addingTimeInterval(Double(timeout) / 1000)
        while !box.done {
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, left) > 0 { if DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { break } }
        }
        return box.done && !box.failed ? box.records : (box.records.isEmpty ? nil : box.records)
    }
}

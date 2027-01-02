import Foundation

/// One container as `docker ps -a` lists it.
public struct ContainerView: Sendable, Identifiable {
    public struct Port: Sendable, Hashable {
        public let ip: String
        public let privatePort: Int
        public let publicPort: Int?
        public let proto: String
    }

    public let id: String
    public let name: String
    public let image: String
    public let imageID: String
    /// The CPU its image was built for ("arm64", "amd64"), when Docker says.
    public let architecture: String?
    public let labels: [String: String]
    /// Docker's State: created | running | paused | restarting | removing | exited | dead.
    public let state: String
    /// `docker ps` STATUS: "Up 20 hours (healthy)", "Exited (0) 3 minutes ago".
    public let statusText: String
    public let created: Date
    public let ports: [Port]
    public let networks: [(name: String, ip: String)]
    public let mountRows: [MountRow]
    /// The port its domain serves web pages on, as harbord found it: `http://<domain>` (port 80) leads there.
    public var webPort: Int?

    public var shortID: String { String(id.prefix(12)) }
    public var project: String? { labels["com.docker.compose.project"] }
    public var service: String? { labels["com.docker.compose.service"] }
    public var isRunning: Bool { state == "running" || state == "paused" || state == "restarting" }
    /// Runs x86_64 code through the VM's translator (FEX), slower than native.
    public var isEmulated: Bool { architecture.map(Platform.isEmulated) ?? false }
    /// Kubernetes runs pods as Docker containers; the app shows them under Pods instead.
    public var isKubernetes: Bool { labels["io.kubernetes.pod.namespace"] != nil }
    /// A Linux machine (`Machines`): the distribution's id.
    public var machine: String? { labels[Machines.label] }

    public var exitCode: Int32 {
        guard let open = statusText.range(of: "Exited ("), let close = statusText[open.upperBound...].firstIndex(of: ")") else { return 0 }
        return Int32(statusText[open.upperBound..<close]) ?? 0
    }

    public var health: HealthState? {
        if statusText.contains("(healthy)") { return HealthState(status: "healthy") }
        if statusText.contains("(unhealthy)") { return HealthState(status: "unhealthy") }
        if statusText.contains("(health: starting)") { return HealthState(status: "starting") }
        return nil
    }

    public var ipAddress: String? { networks.first { !$0.ip.isEmpty }?.ip }

    /// Its name: `service.project.harbor.local` for compose, else `name.harbor.local`.
    public var domain: String {
        if let service, let project { return "\(service).\(project).\(Harbor.domain)" }
        return "\(name).\(Harbor.domain)"
    }

    /// `0.0.0.0:8080->80/tcp`, as `docker ps` shows published ports.
    public var portRows: [String] {
        var seen = Set<String>()
        return ports.compactMap { p in
            guard let pub = p.publicPort, !p.ip.contains(":") else { return nil }
            let row = "\(p.ip):\(pub)->\(p.privatePort)/\(p.proto)"
            return seen.insert(row).inserted ? row : nil
        }
    }

    /// The URL "open" goes to: the domain alone when it serves web pages on port 80 (harbord redirects it to the web
    /// port), else the domain on the first published container port (the domain reaches the container directly).
    public var webURL: URL? {
        if webPort != nil { return URL(string: "http://\(domain)") }
        let port = ports.first { $0.publicPort != nil }?.privatePort ?? 80
        return URL(string: port == 80 ? "http://\(domain)" : "http://\(domain):\(port)")
    }

    /// Each port the container listens on (exposed or published), and the ports on the Mac's localhost it's
    /// published on. Every port answers on the domain too: the name reaches the container itself.
    public var endpoints: [(port: Int, proto: String, hostPorts: [Int])] {
        var byPort: [String: (port: Int, proto: String, hostPorts: [Int])] = [:]
        for p in ports {
            let key = "\(p.privatePort)/\(p.proto)"
            var e = byPort[key] ?? (p.privatePort, p.proto, [])
            if let pub = p.publicPort, !e.hostPorts.contains(pub) { e.hostPorts.append(pub) }
            byPort[key] = e
        }
        return byPort.values.sorted { ($0.port, $0.proto) < ($1.port, $1.proto) }.map { ($0.port, $0.proto, $0.hostPorts.sorted()) }
    }

    /// Addresses that reach a port from the Mac: `web.kluff.harbor.local:8080`, then `localhost:8080` when published.
    public func addresses(_ e: (port: Int, proto: String, hostPorts: [Int])) -> [String] {
        // The web port also answers on the bare name, over HTTP and (Harbor's HTTPS proxy) HTTPS.
        let web = e.port == webPort && e.proto == "tcp" && !ports.contains { $0.privatePort == 443 }
        return (web ? ["https://\(domain)", domain] : []) + ["\(domain):\(e.port)"] + e.hostPorts.map { "localhost:\($0)" }
    }

    /// What reaches it from the Mac, a row a port: `http://` and `https://` on the port it serves web pages on, else
    /// host:port. "any" when it declares no port, as its name reaches every one. Empty when nothing does: it's stopped,
    /// or only on internal networks (`closed`).
    public func urls(closed: Set<String>) -> [(port: String, urls: [String])] {
        guard isRunning, !Aliases.open(self, closed: closed).isEmpty else { return [] }
        let own = customDomains.filter { $0.port == nil }.map(\.name)
        var rows = endpoints.map { e in
            let web = e.proto == "tcp" && (e.port == webPort || e.port == 443), scheme = e.port == 443 ? "https" : "http"
            return (port: "\(e.port)/\(e.proto)", urls: (addresses(e) + own.map { web ? $0 : "\($0):\(e.port)" }).map { web && !$0.contains("://") ? "\(scheme)://\($0)" : $0 })
        }
        if rows.isEmpty { rows = [("any", [domain] + own)] }
        return rows + customDomains.compactMap { d in d.port.map { ("\($0)/tcp", ["http://\(d.name)"]) } }
    }

    public var attachmentRows: [AttachmentRow] { networks.map { AttachmentRow(network: $0.name, ip: $0.ip) } }

    init(_ j: [String: Any]) {
        id = j.string("Id") ?? ""
        name = (j["Names"] as? [String])?.first.map { String($0.drop { $0 == "/" }) } ?? String(id.prefix(12))
        image = j.string("Image") ?? ""
        imageID = j.string("ImageID") ?? ""
        architecture = j.dict("ImageManifestDescriptor").dict("platform").string("architecture")
        labels = j["Labels"] as? [String: String] ?? [:]
        state = j.string("State") ?? "created"
        statusText = j.string("Status") ?? ""
        created = Date(timeIntervalSince1970: TimeInterval(j.int("Created") ?? 0))
        ports = (j["Ports"] as? [[String: Any]] ?? []).map {
            Port(ip: $0.string("IP") ?? "", privatePort: $0.int("PrivatePort") ?? 0, publicPort: $0.int("PublicPort"), proto: $0.string("Type") ?? "tcp")
        }
        networks = (j.dict("NetworkSettings")["Networks"] as? [String: [String: Any]] ?? [:])
            .map { (name: $0.key, ip: $0.value.string("IPAddress") ?? "") }.sorted { $0.name < $1.name }
        mountRows = (j["Mounts"] as? [[String: Any]] ?? []).map {
            MountRow(source: $0.string("Name") ?? $0.string("Source") ?? "", destination: $0.string("Destination") ?? "", isVolume: $0.string("Type") == "volume")
        }
    }

    /// Mirrors Docker's units.HumanDuration.
    public static func humanDuration(_ t: TimeInterval) -> String {
        let s = Int(t)
        switch s {
        case ..<1: return "Less than a second"
        case 1: return "1 second"
        case ..<60: return "\(s) seconds"
        case ..<120: return "About a minute"
        case ..<3600: return "\(s / 60) minutes"
        case ..<7200: return "About an hour"
        case ..<(48 * 3600): return "\(s / 3600) hours"
        case ..<(7 * 24 * 3600 * 2): return "\(s / 86400) days"
        case ..<(30 * 24 * 3600 * 3): return "\(s / (7 * 86400)) weeks"
        case ..<(365 * 24 * 3600 * 2): return "\(s / (30 * 86400)) months"
        default: return "\(s / (365 * 86400)) years"
        }
    }
}

public struct HealthState: Sendable {
    public var status: String
}

public struct ImageRow: Sendable, Identifiable, Hashable {
    public let id: String
    public let tags: [String]
    public let size: Int
    public let created: Date
    /// Pulled from a registry (it has a repo digest), rather than built here.
    public let pulled: Bool
    /// CPUs it has a variant for on this Mac ("arm64", "amd64"); empty when Docker doesn't say.
    public let platforms: [String]
    /// Only x86_64 variants here: its containers run through the emulator.
    public var isEmulated: Bool { !platforms.isEmpty && platforms.allSatisfy(Platform.isEmulated) }

    public var name: String { tags.first ?? shortID }
    public var shortID: String { String(id.dropFirst(7).prefix(12)) }
}

public struct VolumeRow: Sendable, Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let created: Date
    public let labels: [String: String]
    public let mountpoint: String
}

public struct NetworkRow: Sendable, Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let subnet: String
    public let gateway: String
    public let builtin: Bool
    /// `internal: true`: Docker drops traffic between it and anything outside, the Mac included.
    public var `internal` = false
}

public struct AttachmentRow: Sendable, Hashable {
    public let network: String
    public let ip: String
}

public struct MountRow: Sendable, Hashable {
    public let source: String
    public let destination: String
    public let isVolume: Bool
}

public struct StatsSample: Sendable {
    public let time: Date
    public let cpuUsec: UInt64
    public let memory: UInt64
    public let memoryLimit: UInt64
    public let rx: UInt64
    public let tx: UInt64
    public let processes: UInt64
    /// Bytes read from and written to disk, over the container's life.
    public var diskRead: UInt64 = 0
    public var diskWritten: UInt64 = 0

    /// What `count` grew by a second since `before`. One that started over since counts from zero again.
    public func rate(_ count: KeyPath<StatsSample, UInt64>, since before: StatsSample) -> Double {
        let wall = time.timeIntervalSince(before.time), now = self[keyPath: count], then = before[keyPath: count]
        return wall > 0 && now > then ? Double(now - then) / wall : 0
    }
}

public enum Platform {
    /// The VM is arm64; amd64 code runs through FEX (and 386 code not at all).
    public static func isEmulated(_ architecture: String) -> Bool { architecture == "amd64" || architecture == "386" }
}

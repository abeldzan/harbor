import Foundation

/// A Compose file can put a network on any subnet (172.30.80.0/24, say), and the Mac reaches only Harbor's /16 without
/// a route of its own, which takes an admin password. A running container with no address in Harbor's range gets one
/// from 10.87.32.0/19 instead: names resolve to it, and the VM forwards it, every port, to the container's real address.
/// So does each custom domain given its own port (`app.harbor.local@3000`): port 80 on its alias goes to that port.
public enum Aliases {
    /// 10.87 of 10.87.0.2.
    static var net: String { VM.guestIP.split(separator: ".").prefix(2).joined(separator: ".") }
    static var block: String { "\(net).32.0/19" }
    static let size = 8190  // usable addresses in the /19

    public static func reachable(_ ip: String) -> Bool { ip.hasPrefix(net + ".") }

    /// The container's addresses outside internal networks (`closed`), which Docker cuts off from the Mac.
    static func open(_ c: ContainerView, closed: Set<String>) -> [String] {
        c.networks.filter { !$0.ip.isEmpty && !closed.contains($0.name) }.map(\.ip)
    }

    /// The addresses the container's own names answer with: its alias, else its addresses in Harbor's range.
    static func nameIPs(_ c: ContainerView, aliases: [String: String], closed: Set<String>) -> [String] {
        aliases[c.id].map { [$0] } ?? open(c, closed: closed).filter(reachable).nilIfEmpty ?? c.networks.map(\.ip).filter { !$0.isEmpty }
    }

    /// Alias key → (alias, real address). The key is the container ID, or `id@name` for a custom domain with its own
    /// port. Stable while containers come and go: each takes its hashed slot, or the next free one.
    public static func assign(_ containers: [ContainerView], closed: Set<String> = []) -> [String: (alias: String, target: String)] {
        var taken = Set<Int>()
        var out: [String: (alias: String, target: String)] = [:]
        func take(_ key: String, _ target: String) {
            var slot = Int(fnv(key) % UInt64(size))
            while taken.contains(slot) { slot = (slot + 1) % size }
            taken.insert(slot)
            let n = slot + 1  // skip the block's network address
            out[key] = ("\(net).\(32 + n / 256).\(n % 256)", target)
        }
        for c in containers.sorted(by: { $0.id < $1.id }) where c.isRunning && !c.isKubernetes {
            let ips = open(c, closed: closed)
            guard let target = ips.first else { continue }
            if !ips.contains(where: reachable) { take(c.id, target) }
            for d in c.customDomains where d.port != nil { take("\(c.id)@\(d.name)", target) }
        }
        return out
    }

    /// Port 80 → the port each name serves web pages on, so `http://web.kluff.harbor.local` needs no port:
    /// (address a name answers with, real address, port).
    static func webRedirects(_ containers: [ContainerView], aliases: [String: (alias: String, target: String)],
                             closed: Set<String>, webPorts: [String: Int]) -> [(ip: String, target: String, port: Int)] {
        var out: [(ip: String, target: String, port: Int)] = []
        for c in containers where c.isRunning && !c.isKubernetes {
            if let port = webPorts[c.id], port != 80 {
                if let a = aliases[c.id] {
                    out.append((a.alias, a.target, port))
                } else {
                    for ip in open(c, closed: closed).filter(reachable) { out.append((ip, ip, port)) }
                }
            }
            for d in c.customDomains {
                if let port = d.port, port != 80, let a = aliases["\(c.id)@\(d.name)"] { out.append((a.alias, a.target, port)) }
            }
        }
        return out
    }

    /// Addresses whose port 443 goes to Harbor's HTTPS proxy: those the names of a served container answer with.
    static func httpsAddresses(_ containers: [ContainerView], aliases: [String: (alias: String, target: String)],
                               closed: Set<String>, webPorts: [String: Int], services: [ServiceRow] = []) -> [String] {
        var out = services.filter { HTTPS.served($0, webPorts: webPorts) }.compactMap(\.clusterIP)
        for c in containers where c.isRunning && !c.isKubernetes && HTTPS.served(c, webPorts: webPorts) {
            out += nameIPs(c, aliases: aliases.mapValues(\.alias), closed: closed)
            for d in c.customDomains where d.port != nil { if let a = aliases["\(c.id)@\(d.name)"] { out.append(a.alias) } }
        }
        return out
    }

    /// The VM side, rebuilt whole each time: a dummy interface owns the block (so the VM answers ARP for it, with
    /// proxy_arp on eth0), one DNAT rule per alias, and before those the port-80 redirects.
    static func script(_ map: [String: (alias: String, target: String)], web: [(ip: String, target: String, port: Int)] = [],
                       https: [String] = []) -> String {
        var s = """
            ip link show harbor-alias >/dev/null 2>&1 || { ip link add harbor-alias type dummy; ip link set harbor-alias up; ip route add \(block) dev harbor-alias; }
            iptables -t nat -N HARBOR-ALIAS 2>/dev/null
            iptables -t nat -C PREROUTING -d \(block) -j HARBOR-ALIAS 2>/dev/null || iptables -t nat -I PREROUTING -d \(block) -j HARBOR-ALIAS
            iptables -t nat -N HARBOR-WEB 2>/dev/null
            iptables -t nat -C PREROUTING -p tcp --dport 80 -j HARBOR-WEB 2>/dev/null || iptables -t nat -I PREROUTING -p tcp --dport 80 -j HARBOR-WEB
            iptables -t nat -C PREROUTING -p tcp --dport 443 -j HARBOR-WEB 2>/dev/null || iptables -t nat -I PREROUTING -p tcp --dport 443 -j HARBOR-WEB
            iptables -t nat -F HARBOR-ALIAS
            iptables -t nat -F HARBOR-WEB

            """
        for m in map.values.sorted(by: { $0.alias < $1.alias }) {
            s += "iptables -t nat -A HARBOR-ALIAS -d \(m.alias) -j DNAT --to-destination \(m.target)\n"
        }
        for w in web.sorted(by: { $0.ip < $1.ip }) {
            s += "iptables -t nat -A HARBOR-WEB -d \(w.ip) -p tcp --dport 80 -j DNAT --to-destination \(w.target):\(w.port)\n"
        }
        for ip in Set(https).sorted() {
            s += "iptables -t nat -A HARBOR-WEB -d \(ip) -p tcp --dport 443 -j DNAT --to-destination \(VM.guestIP):\(HTTPS.port)\n"
        }
        return s
    }

    private static func fnv(_ s: String) -> UInt64 {
        s.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }
}

/// Applies alias rules in the VM when they change, or when the VM restarted (and lost them).
final class AliasSync: @unchecked Sendable {
    private var applied: (pid: Int32, script: String)?

    func apply(_ map: [String: (alias: String, target: String)], web: [(ip: String, target: String, port: Int)], https: [String]) async {
        let script = Aliases.script(map, web: web, https: https)
        let pid = VM.runningPID() ?? 0
        if let a = applied, a.pid == pid, a.script == script { return }
        guard (try? await VM.run(script, timeout: 30)) != nil else { return }
        applied = (pid, script)
        trace("aliases: \(map.count), web redirects: \(web.count), https: \(Set(https).count)")
    }
}

/// Finds the port each container or Kubernetes service serves web pages on: a `dev.harbor.http-port` label, else 80 when it listens
/// there, else the first of its TCP ports that answers an HTTP request (asked from inside the VM).
final class WebPorts: @unchecked Sendable {
    /// Container ID, or service's webKey → (its ports, a service's ready pods, the web port found or nil, first and last
    /// try, where the next try starts).
    private var known: [String: (ports: [Int], pods: [String], port: Int?, first: Date, last: Date, next: Int)] = [:]
    /// Web servers often start a few seconds after their container: keep asking for this long, and until every port
    /// was asked once.
    static let patience: TimeInterval = 180
    /// Ports asked a container each try: a container exposing a range is asked it over several tries.
    static let batch = 16

    /// Container ID or service's webKey → web port, for every running container and Kubernetes service that has one.
    func detect(_ containers: [ContainerView], closed: Set<String>, services: [ServiceRow] = [], pods: [PodRow] = []) async -> [String: Int] {
        var out: [String: Int] = [:]
        var probes: [(id: String, ip: String, port: Int)] = []
        let now = Date()
        var asked: Set<String> = []
        func ask(_ id: String, _ ip: String?, _ all: [Int], pods: [String] = []) {
            asked.insert(id)
            let ports = Self.order(Array(Set(all)))
            if ports.contains(80) { out[id] = 80; return }
            guard let ip, !ports.isEmpty else { return }
            var start = 0
            if let k = known[id], k.ports == ports, k.port != nil || k.pods == pods {
                if let p = k.port { out[id] = p; return }
                // next is 0 again once every port was asked.
                guard now.timeIntervalSince(k.first) < Self.patience || k.next != 0, now.timeIntervalSince(k.last) > 15 else { return }
                start = k.next
                known[id]?.last = now
            } else {
                known[id] = (ports, pods, nil, now, now, 0)
            }
            let chunk = ports[start..<min(start + Self.batch, ports.count)]
            known[id]?.next = chunk.endIndex == ports.count ? 0 : chunk.endIndex
            for p in chunk { probes.append((id, ip, p)) }
        }
        for c in containers where c.isRunning && !c.isKubernetes {
            if let p = Self.labelled(c) { out[c.id] = p; continue }
            ask(c.id, Aliases.open(c, closed: closed).first, c.ports.filter { $0.proto == "tcp" }.map(\.privatePort))
        }
        for s in services where !s.isSystem && s.clusterIP != nil {
            // A service whose pods aren't ready doesn't answer yet; it's asked anew when that changes.
            let ready = pods.filter { s.selects($0) && $0.readyCount > 0 && $0.readyCount == $0.containerCount }.map(\.name).sorted()
            ask(s.webKey, ready.isEmpty && !s.selector.isEmpty ? nil : s.clusterIP, s.ports.filter { $0.proto == "TCP" }.map(\.port), pods: ready)
        }
        known = known.filter { asked.contains($0.key) }
        guard !probes.isEmpty else { return out }

        // One VM call asks them all at once; each prints "id port" when it answers with an HTTP status line.
        // The sleep keeps the connection open: nginx and Node don't answer a client that closed its end after asking.
        var script = #"p(){ r=$({ printf 'GET / HTTP/1.0\r\nHost: harbor\r\nUser-Agent: Harbor-Server-Detection\r\n\r\n'; sleep 2; } | timeout 2 nc "$2" "$3" 2>/dev/null | head -c 5); [ "$r" = "HTTP/" ] && echo "$1 $3"; }"# + "\n"
        for p in probes { script += "p \(p.id) \(p.ip) \(p.port) &\n" }
        script += "wait\n"
        let answer = (try? await VM.run(script, timeout: 20)) ?? ""
        var found: [String: [Int]] = [:]
        for line in answer.split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.count == 2, let port = Int(f[1]) { found[String(f[0]), default: []].append(port) }
        }
        for (id, ports) in found {
            let best = Self.pick(ports)
            known[id]?.port = best
            out[id] = best
        }
        return out
    }

    static func labelled(_ c: ContainerView) -> Int? {
        c.labels["dev.harbor.http-port"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    static let usual = [8080, 3000, 8000, 5000, 4000, 5173, 4200, 8888, 8081, 9000]

    /// The usual web ports first, then the lowest.
    static func pick(_ ports: [Int]) -> Int { order(ports)[0] }

    /// These ports in the order they're asked: the usual web ports, then the rest from the lowest.
    static func order(_ ports: [Int]) -> [Int] {
        usual.filter(ports.contains) + ports.filter { !usual.contains($0) }.sorted()
    }
}

extension ContainerView {
    /// Its own names: `name.harbor.local`, and for Compose `service.project.harbor.local` and
    /// `name.project.harbor.local`.
    public var names: [String] {
        let d = Harbor.domain
        var out = ["\(name).\(d)"]
        if let project {
            if let service { out.append("\(service).\(project).\(d)") }
            out.append("\(name).\(project).\(d)")
        }
        return out.map { $0.lowercased() }.filter(Self.isName)
    }

    /// Letters, digits, dots, dashes and underscores. An image's author writes labels too, and names go into the VM's
    /// nginx configuration, where a space or a brace would break it for every container, or add to it.
    static func isName(_ s: String) -> Bool { s.range(of: #"\A[a-z0-9_.-]+\z"#, options: .regularExpression) != nil }

    /// Extra names from a `dev.harbor.domains` label: comma-separated, each with an optional `@port` its port 80
    /// goes to. `app` and `app.local` both become `app.harbor.local`, the domain this Mac sends to Harbor; a leading
    /// `*.` is dropped, since every name already answers for its subdomains.
    public var customDomains: [(name: String, port: Int?)] {
        let raw = labels["dev.harbor.domains"] ?? ""
        let d = Harbor.domain
        return raw.split(separator: ",").compactMap { entry in
            let parts = entry.trimmingCharacters(in: .whitespaces).split(separator: "@", maxSplits: 1).map(String.init)
            guard var name = parts.first?.lowercased(), !name.isEmpty else { return nil }
            if name.hasPrefix("*.") { name.removeFirst(2) }
            if !name.hasSuffix("." + d) {
                if name.hasSuffix(".local") { name.removeLast(".local".count) }
                name += "." + d
            }
            guard Self.isName(name) else { return nil }
            let port = parts.count > 1 ? parts[1].split(separator: ":").first.flatMap { Int($0) } : nil
            return (name, port)
        }
    }
}

extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}

import Foundation

/// Runs everything harbord does: boots the Linux VM, serves the Docker socket, DNS, and localhost port forwards.
public enum Daemon {
    public static func run() async throws {
        try Harbor.ensureDirectories()
        let dns = DNSServer()
        do {
            try dns.start()
        } catch {
            FileHandle.standardError.write(Data("harbord: DNS disabled, cannot bind UDP :53 (\(error))\n".utf8))
        }
        // The VM, its containers and its pods all live in one /16 whose gateway is the Mac.
        let network = [(subnet: VM.hostIP, prefix: VM.prefix, gateway: VM.hostIP)]
        dns.update(records: [:], networks: network)

        try await VM.start()
        let socket = try Relay.unix(Harbor.socketPath, to: Relay.docker)
        let ports = PortForwards()
        let aliases = AliasSync()
        let web = WebPorts()
        let https = HTTPSSync()
        var published: [String: Int]?
        print("harbord \(Harbor.version): docker API on unix://\(Harbor.socketPath), DNS *.\(Harbor.domain)")

        // Names and ports follow containers: on each Docker event, and every 30 s in case one was missed (or the VM
        // stopped). Polling more often keeps the VM busy for nothing.
        let changed = AsyncStream<Void> { cont in
            let events = Engine.shared.events()
            let t1 = Task { for await _ in events { cont.yield() } }
            let t2 = Task {
                while !Task.isCancelled {
                    cont.yield()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            cont.onTermination = { _ in t1.cancel(); t2.cancel() }
        }
        for await _ in changed {
            guard let all = try? await Engine.shared.containers() else {
                if !(await VM.isUp()) { try? await VM.start() }  // the VM was stopped or crashed: bring it back
                continue
            }
            let closed = Set((try? await Engine.shared.networkRows())?.filter(\.internal).map(\.name) ?? [])
            let alias = Aliases.assign(all, closed: closed)
            let webPorts = await web.detect(all, closed: closed)
            await aliases.apply(alias, web: Aliases.webRedirects(all, aliases: alias, closed: closed, webPorts: webPorts),
                                https: Aliases.httpsAddresses(all, aliases: alias, closed: closed, webPorts: webPorts))
            await https.apply(HTTPS.routes(all, closed: closed, webPorts: webPorts))
            if webPorts != published {
                published = webPorts
                Harbor.writeWebPorts(webPorts)
            }
            let k8s = await Kubernetes.status()?.isRunning == true ? await Kubernetes.services() ?? [] : []
            dns.update(records: DNSServer.records(all, aliases: alias.mapValues(\.alias), closed: closed, services: k8s), networks: network)
            ports.sync(all, services: k8s)
            await https.trust(all)  // last: it copies files, and names and ports matter first
        }
        withExtendedLifetime(socket) {}
    }

    /// Creates (or refreshes) the `harbor` docker context pointing at our socket.
    @discardableResult
    public static func installDockerContext(use: Bool) -> String {
        let spec = [Harbor.name, "--description", "Harbor", "--docker", "host=unix://\(Harbor.socketPath)"]
        var out = shell(dockerCLI, ["context", "create"] + spec)
        if out.contains("already exists") { out = shell(dockerCLI, ["context", "update"] + spec) }
        if use { out += shell(dockerCLI, ["context", "use", Harbor.name]) }
        return out
    }

    /// The docker CLI on this Mac, for terminals (`docker exec -it`).
    public static let dockerCLI =
        ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
        .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "docker"

    /// The one admin step: tell macOS to send *.harbor.local lookups to Harbor's DNS.
    public static let resolverCommand =
        "mkdir -p /etc/resolver && printf 'nameserver 127.0.0.1\\nport 53\\n' > /etc/resolver/\(Harbor.domain)"

    public static var resolverInstalled: Bool { FileManager.default.fileExists(atPath: "/etc/resolver/\(Harbor.domain)") }

    /// True when some process already serves the Docker socket (e.g. a separate harbord).
    public static func isSocketLive() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        return VM.connectUnix(fd, Harbor.socketPath)
    }

    /// Writes /etc/resolver/harbor.local through the standard macOS admin prompt.
    public static func installResolver() -> String {
        let script = "do shell script \"\(resolverCommand.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        return shell("/usr/bin/osascript", ["-e", script])
    }

    @discardableResult
    static func shell(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        // Read before waiting: output past the pipe buffer (64 KB) blocks the child until someone reads it.
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: out, as: UTF8.self)
    }
}

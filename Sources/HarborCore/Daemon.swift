import Foundation

/// Runs everything harbord does: boots the Linux VM, serves the Docker socket, DNS, and localhost port forwards.
public enum Daemon {
    public static func run(starting: @escaping Desktops.Starting = { _, _, _ in }) async throws {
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

        // Not after the VM below, which they don't need: a server in one is up even if Docker isn't.
        Task.detached { await Desktops.startAutomatic(starting) }
        if VM.enabled { try await VM.start() }
        let socket = try Relay.unix(Harbor.socketPath, to: Relay.docker)
        let ports = PortForwards()
        let aliases = AliasSync()
        let web = WebPorts()
        let https = HTTPSSync()
        let files = FileEvents()
        let macPorts = MacPorts()
        do { _ = try macPorts.start() } catch {
            FileHandle.standardError.write(Data("harbord: host.harbor.local reaches only what listens on every address: port \(MacPorts.port) is taken (\(error))\n".utf8))
        }
        Task { await VM.keepClock() }
        var published: [String: Int]?
        print("harbord \(Harbor.version): docker API on unix://\(Harbor.socketPath), DNS *.\(Harbor.domain)")

        // Names and ports follow containers: on each Docker event, and every 30 s in case one was missed (or the VM
        // stopped). Polling more often keeps the VM busy for nothing.
        let changed = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { cont in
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
                if VM.enabled {
                    if !(await VM.isUp()) { try? await VM.start() }  // the VM was stopped or crashed: bring it back
                } else {  // its names and ports go, and desktops keep theirs
                    ports.sync([], services: [])
                    dns.update(records: Desktops.dnsRecords(), networks: network + Desktops.networks())
                }
                continue
            }
            let closed = Set((try? await Engine.shared.networkRows())?.filter(\.internal).map(\.name) ?? [])
            let alias = Aliases.assign(all, closed: closed)
            let kubeUp = await Kubernetes.status()?.isRunning == true
            let k8s = kubeUp ? await Kubernetes.services() ?? [] : []
            let pods = kubeUp ? await Kubernetes.pods() ?? [] : []
            // First, as programs connect right away: what comes after takes seconds.
            macPorts.sandboxes = Set(all.filter { !Machines.Options(labels: $0.labels).files }.flatMap { $0.networks.map(\.ip) })
            ports.sync(all, services: k8s)
            let webPorts = await web.detect(all, closed: closed, services: k8s, pods: pods)
            await aliases.apply(alias, web: Aliases.webRedirects(all, aliases: alias, closed: closed, webPorts: webPorts),
                                https: Aliases.httpsAddresses(all, aliases: alias, closed: closed, webPorts: webPorts, services: k8s))
            // Once the VM has the rules for them: a connection to an alias without one hangs.
            dns.update(records: DNSServer.records(all, aliases: alias.mapValues(\.alias), closed: closed, services: k8s, pods: pods).merging(Desktops.dnsRecords()) { own, _ in own }, networks: network + Desktops.networks())
            await https.apply(HTTPS.routes(all, closed: closed, webPorts: webPorts, services: k8s))
            if webPorts != published {
                published = webPorts
                Harbor.writeWebPorts(webPorts)
            }
            files.watch(FileEvents.sources(all))
            await https.trust(all)  // last: it copies files
        }
        withExtendedLifetime(socket) {}
    }

    /// Creates (or refreshes) the `harbor` docker context pointing at our socket.
    @discardableResult
    public static func installDockerContext(use: Bool) -> String {
        var out = linkCLI()
        let spec = [Harbor.name, "--description", "Harbor", "--docker", "host=unix://\(Harbor.socketPath)"]
        let created = shell(dockerCLI, ["context", "create"] + spec)
        out += created.contains("already exists") ? shell(dockerCLI, ["context", "update"] + spec) : created
        if use { out += shell(dockerCLI, ["context", "use", Harbor.name]) }
        return out
    }

    /// The docker CLI on this Mac, for terminals (`docker exec -it`): the user's own, else the one Harbor carries.
    public static let dockerCLI = (systemCLI + [bundled("docker")].compactMap { $0 })
        .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "docker"
    static let systemCLI = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker"]
    /// A docker command is on the PATH (macOS's default one).
    public static var cliInstalled: Bool { systemCLI.contains(where: FileManager.default.isExecutableFile(atPath:)) }
    /// Harbor's hb command is on the PATH.
    public static var hbInstalled: Bool { FileManager.default.isExecutableFile(atPath: "/usr/local/bin/hb") }
    /// Where other programs (agents) should run hb from: the link when it's installed, else the app's own copy.
    public static var hbPath: String { hbInstalled ? "/usr/local/bin/hb" : bundled("hb") ?? "/usr/local/bin/hb" }

    /// docker, docker-compose or docker-buildx as the app carries it (bundle.sh), else build/bin (`just cli`).
    static func bundled(_ name: String) -> String? {
        [Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent(name).path,
         URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../build/bin/\(name)").standardized.path]
            .compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Links Harbor's docker CLI and plugins in where none works: `docker compose` and `docker buildx` in
    /// ~/.docker/cli-plugins (missing, or a link an uninstalled Docker Desktop left), and `docker` (when no docker is
    /// installed) and `hb` in /usr/local/bin (macOS asks for an admin password). Returns what went wrong, if anything.
    public static func linkCLI() -> String {
        let fm = FileManager.default
        let plugins = fm.homeDirectoryForCurrentUser.appendingPathComponent(".docker/cli-plugins")
        try? fm.createDirectory(at: plugins, withIntermediateDirectories: true)
        for name in ["docker-compose", "docker-buildx"] {
            let link = plugins.appendingPathComponent(name).path
            guard let source = bundled(name), !fm.isExecutableFile(atPath: link) else { continue }
            // Only a missing file or a broken link is replaced, never a file of the user's.
            if (try? fm.attributesOfItem(atPath: link)).map({ $0[.type] as? FileAttributeType == .typeSymbolicLink }) == false { continue }
            try? fm.removeItem(atPath: link)
            try? fm.createSymbolicLink(atPath: link, withDestinationPath: source)
        }
        var links: [String] = []
        if let docker = bundled("docker"), !cliInstalled { links.append("ln -sf \(VM.quote(docker)) /usr/local/bin/docker") }
        if let hb = bundled("hb"), !hbInstalled { links.append("ln -sf \(VM.quote(hb)) /usr/local/bin/hb") }
        return links.isEmpty ? "" : asAdmin((["mkdir -p /usr/local/bin"] + links).joined(separator: " && "))
    }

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
    public static func installResolver() -> String { asAdmin(resolverCommand) }

    /// Runs a shell command as root through the standard macOS admin prompt.
    static func asAdmin(_ command: String) -> String {
        let script = "do shell script \"\(command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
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
        // Nothing would ever close the pipe's other end.
        do { try p.run() } catch { return "" }
        // Read before waiting: output past the pipe buffer (64 KB) blocks the child until someone reads it.
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: out, as: UTF8.self)
    }
}

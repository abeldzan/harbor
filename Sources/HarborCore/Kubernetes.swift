import Foundation
import Security
import Yams

/// Harbor's Kubernetes: a single-node k3s cluster inside the Linux VM, using its Docker (cri-dockerd), so pods run
/// from the same image store as `docker build` and `docker pull` with no copying. Pod and service IPs are in the
/// VM's network, so the Mac reaches them directly. Turning it off stops k3s and keeps what's deployed.
public enum Kubernetes {
    /// The kubectl context Harbor writes.
    public static let cluster = Harbor.name
    public static let version = "v1.31.4"
    /// The API server for kubectl on this Mac (its certificate covers the VM's address).
    static var kubeconfigServer: String { "https://\(VM.guestIP):6443" }
    /// The API server for the app: a loopback port relayed to it (the certificate covers 127.0.0.1 too).
    static let apiURL: String = {
        let port = (try? Relay.tcp("127.0.0.1", 0, to: "tcp:\(VM.guestIP):6443"))?.port ?? 1
        return "https://127.0.0.1:\(port)"
    }()

    public struct Status: Sendable, Equatable {
        public let state: String
        public let ip: String?
        public var isRunning: Bool { state == "running" }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// The cluster's state, or nil when it's off.
    public static func status() async -> Status? {
        guard let out = try? await VM.run("harbor-k3s status", timeout: 5) else { return nil }
        let state = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == "running" || state == "starting" else { return nil }
        return Status(state: state, ip: state == "running" ? VM.guestIP : nil)
    }

    /// Starts k3s (downloading it the first time, ~70 MB), waits for the node to be Ready and adds the
    /// `harbor` kubectl context, current only when no other is.
    public static func enable() async throws {
        let out = try await VM.run("harbor-k3s start", timeout: 600)
        if out.contains("failed") { throw Failure(description: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try await waitUntilReady()
        try writeKubeconfig(try await VM.run("cat /etc/rancher/k3s/k3s.yaml"))
    }

    private static func waitUntilReady() async throws {
        let deadline = Date().addingTimeInterval(180)
        var last = ""
        while Date() < deadline {
            last = (try? await exec(["kubectl", "get", "nodes", "--no-headers"])) ?? ""
            if last.contains(" Ready") { return }
            try await Task.sleep(for: .seconds(2))
        }
        throw Failure(description: "Kubernetes did not become ready: \(last)")
    }

    /// Stops the cluster and its pods; they come back on the next start.
    public static func stop() async throws {
        try await VM.run("harbor-k3s stop", timeout: 120)
    }

    /// Deletes the cluster and everything deployed to it, and its kubectl context. Images stay.
    public static func delete() async throws {
        try await VM.run("harbor-k3s reset", timeout: 180)
        try? removeKubeconfig()
    }

    // MARK: kubectl

    /// Runs k3s's tools in the VM (`kubectl …`, `crictl …`) and returns their output.
    @discardableResult
    static func exec(_ args: [String]) async throws -> String {
        try await VM.run((["k3s"] + args).map(VM.quote).joined(separator: " "))
    }

    private static func kubectl(_ args: [String]) async -> String? {
        try? await exec(["kubectl"] + args)
    }

    public static func pods() async -> [PodRow]? {
        await list("pods")?.map(PodRow.init)
    }

    public static func services() async -> [ServiceRow]? {
        await list("services")?.map(ServiceRow.init)
    }

    /// Polled every few seconds, so it asks the API server over HTTP; kubectl only when that fails.
    private static func list(_ resource: String) async -> [[String: Any]]? {
        if let d = await api.get("/api/v1/\(resource)") { return items(d) }
        return await kubectl(["get", resource, "-A", "-o", "json"]).flatMap(items)
    }

    public static func deletePod(_ p: PodRow) async throws {
        let out = try await exec(["kubectl", "delete", "pod", "-n", p.namespace, p.name, "--wait=false"])
        guard out.contains("deleted") else { throw Failure(description: out) }
    }

    /// The command for an interactive shell in the pod's first container, to run under a local PTY: pods are
    /// Docker containers, so it's `docker exec -it`.
    public static func shellCommand(_ p: PodRow) async -> (executable: String, args: [String])? {
        let filter = ["label": ["io.kubernetes.pod.namespace=\(p.namespace)", "io.kubernetes.pod.name=\(p.name)"]]
        let q = String(decoding: JSON.encode(filter), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let first = p.containers.first?.name
        guard let all = try? await Docker.list("/containers/json?filters=\(q)"),
            let c = all.first(where: { ($0["Labels"] as? [String: String])?["io.kubernetes.container.name"] == first }) ?? all.first(where: {
                ($0["Labels"] as? [String: String])?["io.kubernetes.container.name"] != "POD"
            }),
            let id = c.string("Id")
        else { return nil }
        let shell = "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi"
        return (Daemon.dockerCLI, ["-H", "unix://\(Harbor.socketPath)", "exec", "-it", id, "env", "TERM=xterm-256color", "sh", "-c", shell])
    }

    /// The pod's last 1000 log lines, then new ones as they're written (a batch per read), until the stream is dropped.
    public static func logs(_ p: PodRow) -> AsyncStream<[(time: Date?, text: String)]> {
        AsyncStream { cont in
            let args = [
                "k3s", "kubectl", "logs", "-f", "--tail=1000", "--timestamps", "--all-containers",
                "--prefix=\(p.containerCount > 1)", "-n", p.namespace, p.name,
            ]
            let task = Task {
                var pending = Data()
                do {
                    for try await d in VM.stream(args.map(VM.quote).joined(separator: " ")) {
                        pending.append(d)
                        var batch: [(time: Date?, text: String)] = []
                        while let nl = pending.firstIndex(of: 10) {
                            batch.append(parseLogLine(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)))
                            pending.removeSubrange(pending.startIndex...nl)
                        }
                        if !batch.isEmpty { cont.yield(batch) }
                    }
                } catch {}
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// `kubectl logs --timestamps` puts an RFC 3339 time (nanoseconds) and a space before each line.
    static func parseLogLine(_ line: String) -> (time: Date?, text: String) {
        guard let space = line.firstIndex(of: " "), let time = JSON.time(line[..<space]) else { return (nil, line) }
        return (time, String(line[line.index(after: space)...]))
    }

    static func items(_ json: String) -> [[String: Any]]? {
        items(Data(json.utf8))
    }

    static func items(_ data: Data) -> [[String: Any]]? {
        JSON.decode(data)?["items"] as? [[String: Any]]
    }

    // MARK: API

    private static let api = API()

    /// The API server (through a loopback relay), with a read-only service-account token. A kubectl run costs ~100–300 ms
    /// of CPU, which polling every few seconds made a constant load; a GET costs next to nothing.
    actor API {
        private var auth: (token: String, session: URLSession)?
        private var lastLogin = Date.distantPast

        /// The body of a successful GET, or nil (no cluster, not logged in, or an error).
        func get(_ path: String) async -> Data? {
            if auth == nil, Date().timeIntervalSince(lastLogin) > 60 { await login() }
            guard let (token, session) = auth else { return nil }
            var req = URLRequest(url: URL(string: apiURL + path)!, timeoutInterval: 5)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await session.data(for: req), let code = (resp as? HTTPURLResponse)?.statusCode else { return nil }
            if code == 401 { auth = nil; lastLogin = .distantPast }  // token expired or the cluster was reset: log in next time
            return code == 200 ? data : nil
        }

        /// Creates the `harbor` service account (view only) if missing, and a token for it; trusts only the cluster's CA.
        private func login() async {
            lastLogin = Date()
            let script = """
                k3s kubectl create serviceaccount harbor -n kube-system >/dev/null 2>&1
                k3s kubectl create clusterrolebinding harbor-view --clusterrole=view --serviceaccount=kube-system:harbor >/dev/null 2>&1
                k3s kubectl create token harbor -n kube-system --duration=8760h && echo && cat /var/lib/rancher/k3s/server/tls/server-ca.crt
                """
            guard let out = try? await VM.run(script) else { return }
            guard let (token, ca) = parseLogin(out) else { return trace("kubernetes: API login failed (\(out.count) bytes of output)") }  // never log the token
            auth = (token, URLSession(configuration: .ephemeral, delegate: TrustCA(ca: ca), delegateQueue: nil))
        }
    }

    /// The token (a JWT) and the CA certificate in the login script's output, which may carry other noise.
    static func parseLogin(_ out: String) -> (token: String, ca: SecCertificate)? {
        // kubectl prints the token with no newline, so split before the certificate too.
        let lines = out.replacingOccurrences(of: "-----BEGIN", with: "\n-----BEGIN").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let token = lines.first(where: { $0.hasPrefix("eyJ") }),
            let begin = lines.firstIndex(of: "-----BEGIN CERTIFICATE-----"),
            let end = lines[begin...].firstIndex(of: "-----END CERTIFICATE-----"),
            let der = Data(base64Encoded: lines[(begin + 1)..<end].joined()),
            let ca = SecCertificateCreateWithData(nil, der as CFData)
        else { return nil }
        return (token, ca)
    }

    final class TrustCA: NSObject, URLSessionDelegate, @unchecked Sendable {  // immutable
        let ca: SecCertificate
        init(ca: SecCertificate) { self.ca = ca }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?)
        {
            guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            SecTrustSetAnchorCertificates(trust, [ca] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        }
    }

    // MARK: kubeconfig

    static var kubeconfigURL: URL {
        if let first = ProcessInfo.processInfo.environment["KUBECONFIG"]?.split(separator: ":").first {
            return URL(fileURLWithPath: String(first))
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kube/config")
    }

    /// The kubeconfig's contexts and the current one, for switching from the menu bar.
    public static func contexts() -> (names: [String], current: String?) {
        guard let text = try? String(contentsOf: kubeconfigURL, encoding: .utf8),
              let config = try? Yams.load(yaml: text) as? [String: Any] else { return ([], nil) }
        let names = (config["contexts"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        return (names, config["current-context"] as? String)
    }

    /// `kubectl config use-context`: changes only the current-context line, so the rest stays as the user wrote it.
    public static func useContext(_ name: String) throws {
        let text = (try? String(contentsOf: kubeconfigURL, encoding: .utf8)) ?? ""
        try saveKubeconfig(withCurrentContext(name, in: text))
    }

    static func withCurrentContext(_ name: String, in text: String) -> String {
        let line = "current-context: \(name.contains(where: { " :#'\"".contains($0) }) ? "\"\(name)\"" : name)"
        var lines = text.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.hasPrefix("current-context:") }) { lines[i] = line } else { lines.insert(line, at: 0) }
        return lines.joined(separator: "\n")
    }

    private static func writeKubeconfig(_ k3sYAML: String) throws {
        let existing = (try? String(contentsOf: kubeconfigURL, encoding: .utf8)) ?? ""
        try saveKubeconfig(try mergeKubeconfig(existing: existing, k3s: k3sYAML))
    }

    private static func removeKubeconfig() throws {
        guard let existing = try? String(contentsOf: kubeconfigURL, encoding: .utf8) else { return }
        try saveKubeconfig(try removeFromKubeconfig(existing))
    }

    private static func saveKubeconfig(_ yaml: String) throws {
        try save(yaml, to: kubeconfigURL)
    }

    /// Writes through a link, as kubectl does: the file may be in a dotfiles repository.
    static func save(_ yaml: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = url.resolvingSymlinksInPath()
        try Data(yaml.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Adds (or replaces) Harbor's cluster, user and context, pointed at the VM's API server. A context that's
    /// already current stays so: switching it would send the user's next `kubectl apply` to the wrong cluster.
    static func mergeKubeconfig(existing: String, k3s: String) throws -> String {
        guard let k = try Yams.load(yaml: k3s) as? [String: Any],
            var cluster = ((k["clusters"] as? [[String: Any]])?.first?["cluster"]) as? [String: Any],
            let user = ((k["users"] as? [[String: Any]])?.first?["user"]) as? [String: Any]
        else { throw Failure(description: "k3s wrote an unexpected kubeconfig.") }
        cluster["server"] = kubeconfigServer
        var config = try removeHarbor(existing)
        let entries: [(String, [String: Any])] = [
            ("clusters", ["cluster": cluster]), ("users", ["user": user]),
            ("contexts", ["context": ["cluster": Self.cluster, "user": Self.cluster]]),
        ]
        for (key, entry) in entries {
            var list = config[key] as? [[String: Any]] ?? []
            list.append(entry.merging(["name": Self.cluster]) { a, _ in a })
            config[key] = list
        }
        if (config["current-context"] as? String ?? "").isEmpty { config["current-context"] = Self.cluster }
        return try Yams.dump(object: config)
    }

    static func removeFromKubeconfig(_ existing: String) throws -> String {
        try Yams.dump(object: try removeHarbor(existing))
    }

    private static func removeHarbor(_ yaml: String) throws -> [String: Any] {
        var config = (try Yams.load(yaml: yaml) as? [String: Any]) ?? ["apiVersion": "v1", "kind": "Config", "preferences": [String: Any]()]
        for key in ["clusters", "users", "contexts"] {
            config[key] = (config[key] as? [[String: Any]] ?? []).filter { $0["name"] as? String != cluster }
        }
        if config["current-context"] as? String == cluster { config["current-context"] = "" }
        return config
    }
}

public struct PodRow: Sendable, Identifiable, Hashable {
    public struct Container: Sendable, Hashable {
        public let name: String
        public let image: String
        /// "running", or why it isn't: a waiting/terminated reason such as CrashLoopBackOff or Completed.
        public let state: String
        public let ready: Bool
        public var isRunning: Bool { state == "running" }
    }

    public var id: String { "\(namespace)/\(name)" }
    public let namespace: String
    public let name: String
    /// What `kubectl get pods` shows: a container's waiting/terminated reason (CrashLoopBackOff, Completed…) or the phase.
    public let status: String
    public let readyCount: Int
    public let containerCount: Int
    public let restarts: Int
    public let ip: String?
    public let node: String?
    public let containers: [Container]
    public var images: [String] { containers.map(\.image) }
    public let labels: [String: String]
    public let created: Date?

    public var ready: String { "\(readyCount)/\(containerCount)" }
    public var isHealthy: Bool { (status == "Running" && readyCount == containerCount) || status == "Completed" }
    public var isSystem: Bool { Kubernetes.isSystemNamespace(namespace) }

    init(_ item: [String: Any]) {
        let meta = item.dict("metadata"), spec = item.dict("spec"), st = item.dict("status")
        let statuses = st["containerStatuses"] as? [[String: Any]] ?? []
        namespace = meta.string("namespace") ?? "default"
        name = meta.string("name") ?? ""
        let reason = statuses.lazy.compactMap { s in
            s.dict("state").dict("waiting").string("reason") ?? s.dict("state").dict("terminated").string("reason")
        }.first
        status = meta["deletionTimestamp"] != nil ? "Terminating" : reason ?? st.string("phase") ?? "Unknown"
        readyCount = statuses.filter { $0.bool("ready") }.count
        containerCount = (spec["containers"] as? [[String: Any]])?.count ?? statuses.count
        restarts = statuses.reduce(0) { $0 + ($1.int("restartCount") ?? 0) }
        ip = st.string("podIP")
        node = spec.string("nodeName")
        containers = (spec["containers"] as? [[String: Any]] ?? []).map { c in
            let name = c.string("name") ?? ""
            let s = statuses.first { $0.string("name") == name } ?? [:]
            let state = s.dict("state")
            return Container(
                name: name, image: c.string("image") ?? "",
                state: state["running"] != nil ? "running" : state.dict("waiting").string("reason") ?? state.dict("terminated").string("reason") ?? "Waiting",
                ready: s.bool("ready"))
        }
        labels = meta["labels"] as? [String: String] ?? [:]
        created = meta.string("creationTimestamp").flatMap { try? Date($0, strategy: .iso8601) }
    }
}

public struct ServiceRow: Sendable, Identifiable, Hashable {
    public struct Port: Sendable, Hashable {
        public let port: Int
        public let target: String
        public let nodePort: Int?
        public let proto: String
    }

    public var id: String { "\(namespace)/\(name)" }
    /// Its key among containers' IDs in `WebPorts`.
    var webKey: String { "service:\(id)" }
    public let namespace: String
    public let name: String
    public let type: String
    public let clusterIP: String?
    /// A LoadBalancer's address; k3s's service load balancer gives it the node's IP.
    public let loadBalancerIP: String?
    public let ports: [Port]
    public let selector: [String: String]

    /// `web.default.svc.harbor.local`: the Mac's name for the cluster IP, which answers on every service port; a
    /// headless service's name answers with its pods' IPs. Nil for a headless service with no selector.
    public var domain: String? { clusterIP != nil || !selector.isEmpty ? "\(name).\(namespace).svc.\(Harbor.domain)" : nil }

    /// The ports this service opens on the Mac's localhost, as Docker Desktop does: a LoadBalancer's own TCP
    /// ports, and every NodePort (a LoadBalancer has those too).
    public var hostPorts: [Int] {
        guard type == "LoadBalancer" || type == "NodePort" else { return [] }
        let tcp = ports.filter { $0.proto == "TCP" }
        return (type == "LoadBalancer" ? tcp.map(\.port) : []) + tcp.compactMap(\.nodePort)
    }

    /// Addresses that reach a port from the Mac: the name, then localhost on the port and on its NodePort.
    public func addresses(_ p: Port) -> [String] {
        var out = domain.map { ["\($0):\(p.port)"] } ?? []
        guard p.proto == "TCP" else { return out }
        if type == "LoadBalancer" { out.append("localhost:\(p.port)") }
        if let np = p.nodePort, type == "LoadBalancer" || type == "NodePort" { out.append("localhost:\(np)") }
        return out
    }

    /// What reaches it from the Mac, a row a port, as `ContainerView.urls`. `webPorts` is `Harbor.readWebPorts()`.
    public func urls(webPorts: [String: Int]) -> [(port: String, urls: [String])] {
        ports.map { p in
            let web = p.proto == "TCP" && (webPorts[webKey] == p.port || p.port == 443), scheme = p.port == 443 ? "https" : "http"
            let https = web && HTTPS.served(self, webPorts: webPorts) ? domain.map { ["https://\($0)"] } ?? [] : []
            return ("\(p.port)/\(p.proto.lowercased())", https + addresses(p).map { web ? "\(scheme)://\($0)" : $0 })
        }.filter { !$0.urls.isEmpty }
    }

    public var isSystem: Bool { Kubernetes.isSystemNamespace(namespace) || (namespace == "default" && name == "kubernetes") }

    /// The pods this service sends traffic to.
    public func selects(_ p: PodRow) -> Bool {
        !selector.isEmpty && p.namespace == namespace && selector.allSatisfy { p.labels[$0.key] == $0.value }
    }

    init(_ item: [String: Any]) {
        let meta = item.dict("metadata"), spec = item.dict("spec")
        namespace = meta.string("namespace") ?? "default"
        name = meta.string("name") ?? ""
        type = spec.string("type") ?? "ClusterIP"
        clusterIP = spec.string("clusterIP").flatMap { $0 == "None" ? nil : $0 }
        loadBalancerIP = (item.dict("status").dict("loadBalancer")["ingress"] as? [[String: Any]])?.first?.string("ip")
        ports = (spec["ports"] as? [[String: Any]] ?? []).map { p in
            Port(
                port: p.int("port") ?? 0, target: p.int("targetPort").map(String.init) ?? p.string("targetPort") ?? "",
                nodePort: p.int("nodePort"), proto: p.string("protocol") ?? "TCP")
        }
        selector = spec["selector"] as? [String: String] ?? [:]
    }
}

extension Kubernetes {
    static func isSystemNamespace(_ ns: String) -> Bool { ns.hasPrefix("kube-") || ns == "local-path-storage" }
}

import Foundation

/// A client for dockerd in the VM, through a loopback port relayed to its socket.
public enum Docker {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 24 * 3600
        c.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: c)
    }()

    /// For streams, which each hold a connection while they're open: a project's logs, one per container, would leave
    /// `session` none for anything else.
    static let streams: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForResource = 24 * 3600
        c.httpMaximumConnectionsPerHost = 1000
        return URLSession(configuration: c)
    }()

    /// http://127.0.0.1:<port>, relayed to dockerd's socket in the VM.
    static let base: URL? = {
        // Each relayed connection takes two descriptors, and macOS gives a program 256.
        var files = rlimit()
        if getrlimit(RLIMIT_NOFILE, &files) == 0 {
            files.rlim_cur = max(files.rlim_cur, min(files.rlim_max, 65536))
            setrlimit(RLIMIT_NOFILE, &files)
        }
        guard let r = try? Relay.tcp("127.0.0.1", 0, to: Relay.docker) else { return nil }
        return URL(string: "http://127.0.0.1:\(r.port)")
    }()

    static func url(_ path: String) -> URL { URL(string: (base?.absoluteString ?? "http://127.0.0.1:1") + path)! }

    /// The response body; throws Docker's message for an error status.
    @discardableResult
    public static func request(_ method: String, _ path: String, body: Any? = nil, timeout: TimeInterval = 60) async throws -> Data {
        var req = URLRequest(url: url(path), timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req) } catch {
            guard VM.isRunning else { throw Failure(description: "Docker is off. Turn it on in Harbor's Settings.") }
            throw error
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code < 400 else {
            let message = JSON.decode(data)?.string("message") ?? String(decoding: data, as: UTF8.self)
            throw Failure(description: message)
        }
        return data
    }

    public static func get(_ path: String) async throws -> Any {
        try JSONSerialization.jsonObject(with: try await request("GET", path))
    }

    public static func list(_ path: String) async throws -> [[String: Any]] {
        try await get(path) as? [[String: Any]] ?? []
    }

    /// A streaming response (events, logs, pull progress) as chunks, until the server ends it or the stream is dropped.
    public static func stream(_ path: String, method: String = "GET") -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { cont in
            var req = URLRequest(url: url(path), timeoutInterval: 24 * 3600)
            req.httpMethod = method
            let delegate = StreamDelegate(cont)
            let task = streams.dataTask(with: req)
            task.delegate = delegate
            cont.onTermination = { _ in task.cancel() }
            task.resume()
        }
    }

    final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let cont: AsyncThrowingStream<Data, Error>.Continuation
        var status = 200
        var errorBody = Data()
        init(_ cont: AsyncThrowingStream<Data, Error>.Continuation) { self.cont = cont }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return .allow
        }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if status >= 400 { errorBody.append(data) } else { cont.yield(data) }
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if status >= 400 {
                cont.finish(throwing: Failure(description: JSON.decode(errorBody)?.string("message") ?? "HTTP \(status)"))
            } else if let error, (error as? URLError)?.code != .cancelled {
                cont.finish(throwing: error)
            } else {
                cont.finish()
            }
        }
    }

    /// Splits Docker's multiplexed log stream (an 8-byte header per frame: stream, 0, 0, 0, big-endian length) into
    /// (stderr?, payload) frames, keeping an incomplete frame in `buffer` for the next chunk.
    static func demux(_ buffer: inout Data) -> [(stderr: Bool, data: Data)] {
        var frames: [(Bool, Data)] = []
        while buffer.count >= 8 {
            let b = buffer.startIndex
            let len = Int(buffer[b + 4]) << 24 | Int(buffer[b + 5]) << 16 | Int(buffer[b + 6]) << 8 | Int(buffer[b + 7])
            guard buffer.count >= 8 + len else { break }
            frames.append((buffer[b] == 2, buffer.subdata(in: (b + 8)..<(b + 8 + len))))
            buffer.removeSubrange(b..<(b + 8 + len))
        }
        return frames
    }

    /// Takes the whole lines out of `pending`, without their \n or a terminal's \r\n; an unfinished one waits for the
    /// rest. Bytes, as a chunk can end in the middle of a character.
    static func lines(_ pending: inout Data) -> [String] {
        var parts = pending.split(separator: 10, omittingEmptySubsequences: false)
        pending = Data(parts.removeLast())
        return parts.map { String(decoding: $0.last == 13 ? $0.dropLast() : $0, as: UTF8.self) }
    }

    /// What `docker pull` asks for: without a tag, `latest`. The API would pull every tag there is.
    static func tagged(_ ref: String) -> String {
        ref.contains("@") || ref.split(separator: "/").last?.contains(":") == true ? ref : ref + ":latest"
    }

    /// `2024-05-01T10:00:00.123456789Z text`, as Docker writes lines with timestamps=1.
    static func splitTimestamp(_ line: String) -> (Date?, String) {
        guard let space = line.firstIndex(of: " "), let time = JSON.time(line[..<space]) else { return (nil, line) }
        return (time, String(line[line.index(after: space)...]))
    }
}

/// What the app does with containers and other resources, over Docker's API.
public final class Engine: Sendable {
    public static let shared = Engine()

    /// Every container, as `docker ps -a` lists them.
    public func containers() async throws -> [ContainerView] {
        try await Docker.list("/containers/json?all=1").map(ContainerView.init)
    }

    public func resolve(_ id: String) async throws -> ContainerView? {
        try await containers().first { $0.id == id || $0.name == id }
    }

    public func start(_ id: String) async throws { try await Docker.request("POST", "/containers/\(id)/start") }
    public func stop(_ id: String) async throws { try await Docker.request("POST", "/containers/\(id)/stop", timeout: 120) }
    public func restart(_ id: String, timeout: Int?) async throws {
        try await Docker.request("POST", "/containers/\(id)/restart" + (timeout.map { "?t=\($0)" } ?? ""), timeout: 120)
    }
    public func remove(_ id: String, force: Bool) async throws {
        try await Docker.request("DELETE", "/containers/\(id)?force=\(force)&v=false", timeout: 120)
    }

    /// False for a command run in a container. Health checks do that all the time, with three events each.
    static func isChange(_ event: Data) -> Bool { event.range(of: Data(#""Action":"exec_"#.utf8)) == nil }

    /// Docker's events that change something, for as long as the subscriber listens; reconnects while the VM restarts.
    public func events() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in  // one read of everything answers all that came before it
            let task = Task {
                while !Task.isCancelled {
                    do {
                        for try await chunk in Docker.stream("/events") {
                            if chunk.split(separator: 10).contains(where: Self.isChange) { cont.yield() }
                        }
                    } catch {}
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// The container's last 1000 log lines, then new ones as they're written (a batch per read).
    public func logs(_ c: ContainerView) -> AsyncStream<[LogEntry]> {
        AsyncStream { cont in
            let task = Task {
                var buffer = Data(), pending = ["stdout": Data(), "stderr": Data()]
                let tty = (try? await Docker.get("/containers/\(c.id)/json") as? [String: Any])?.dict("Config").bool("Tty") ?? false
                do {
                    for try await chunk in Docker.stream("/containers/\(c.id)/logs?follow=1&stdout=1&stderr=1&timestamps=1&tail=1000") {
                        buffer.append(chunk)
                        let frames: [(stderr: Bool, data: Data)] = tty ? [(false, buffer)] : Docker.demux(&buffer)
                        if tty { buffer = Data() }
                        var batch: [LogEntry] = []
                        for f in frames {
                            let key = f.stderr ? "stderr" : "stdout"
                            pending[key]!.append(f.data)
                            for line in Docker.lines(&pending[key]!) {
                                let (time, text) = Docker.splitTimestamp(line)
                                batch.append(LogEntry(time: time, stream: key, text: text))
                            }
                        }
                        if !batch.isEmpty { cont.yield(batch) }
                    }
                } catch {}
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    public func sample(_ c: ContainerView) async throws -> StatsSample {
        guard let s = try await Docker.get("/containers/\(c.id)/stats?stream=false&one-shot=true") as? [String: Any] else {
            throw Docker.Failure(description: "no stats")
        }
        let nets = (s["networks"] as? [String: [String: Any]] ?? [:]).values
        let mem = s.dict("memory_stats")
        // Like docker stats: usage minus the page cache that can be reclaimed.
        let cache = mem.dict("stats").int("inactive_file") ?? 0
        let io = s.dict("blkio_stats")["io_service_bytes_recursive"] as? [[String: Any]] ?? []
        func disk(_ op: String) -> UInt64 { UInt64(io.filter { $0.string("op")?.lowercased() == op }.reduce(0) { $0 + ($1.int("value") ?? 0) }) }
        var sample = StatsSample(
            time: Date(), cpuUsec: UInt64((s.dict("cpu_stats").dict("cpu_usage").int("total_usage") ?? 0) / 1000),
            memory: UInt64(max(0, (mem.int("usage") ?? 0) - cache)), memoryLimit: UInt64(mem.int("limit") ?? 0),
            rx: UInt64(nets.reduce(0) { $0 + ($1.int("rx_bytes") ?? 0) }), tx: UInt64(nets.reduce(0) { $0 + ($1.int("tx_bytes") ?? 0) }),
            processes: UInt64(s.dict("pids_stats").int("current") ?? 0))
        sample.diskRead = disk("read")
        sample.diskWritten = disk("write")
        return sample
    }

    // MARK: Images, volumes, networks

    public func imageRows() async throws -> [ImageRow] {
        try await Docker.list("/images/json?manifests=1").map {
            ImageRow(
                id: $0.string("Id") ?? "", tags: ($0["RepoTags"] as? [String] ?? []).filter { $0 != "<none>:<none>" }, size: $0.int("Size") ?? 0,
                created: Date(timeIntervalSince1970: TimeInterval($0.int("Created") ?? 0)),
                pulled: !($0["RepoDigests"] as? [String] ?? []).isEmpty,
                platforms: Self.platforms($0))
        }
    }

    /// Architectures of the image variants stored here (`manifests=1`), each once, in Docker's order.
    static func platforms(_ image: [String: Any]) -> [String] {
        var seen: [String] = []
        for m in image["Manifests"] as? [[String: Any]] ?? [] where m.string("Kind") == "image" && (m["Available"] as? Bool) == true {
            if let a = m.dict("ImageData").dict("Platform").string("architecture"), !seen.contains(a) { seen.append(a) }
        }
        return seen
    }

    public func deleteImage(_ row: ImageRow) async throws {
        if row.tags.isEmpty { try await Docker.request("DELETE", "/images/\(row.id)"); return }
        for tag in row.tags { try await Docker.request("DELETE", "/images/\(tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag)") }
    }

    public func pullImage(_ ref: String) async throws {
        let ref = Docker.tagged(ref)
        let q = ref.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ref
        var pending = Data()
        // Pull errors arrive as a JSON line in a 200 response.
        for try await chunk in Docker.stream("/images/create?fromImage=\(q)", method: "POST") {
            pending.append(chunk)
            for line in Docker.lines(&pending) {
                if let e = JSON.decode(Data(line.utf8))?.string("error") { throw Docker.Failure(description: e) }
            }
        }
        if let e = JSON.decode(pending)?.string("error") { throw Docker.Failure(description: e) }
    }

    /// What each volume takes on disk, by name. Docker goes through every file of every volume for it, which takes seconds.
    public func volumeSizes() async throws -> [String: Int] {
        Dictionary(
            ((try await Docker.get("/system/df?type=volume") as? [String: Any])?["Volumes"] as? [[String: Any]] ?? []).map {
                ($0.string("Name") ?? "", max(0, $0.dict("UsageData").int("Size") ?? 0))
            }, uniquingKeysWith: { a, _ in a })
    }

    public func volumeRows() async throws -> [VolumeRow] {
        let volumes = (try await Docker.get("/volumes") as? [String: Any])?["Volumes"] as? [[String: Any]] ?? []
        return volumes.map {
            let name = $0.string("Name") ?? ""
            return VolumeRow(
                name: name, created: $0.string("CreatedAt").flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast,
                labels: $0["Labels"] as? [String: String] ?? [:], mountpoint: $0.string("Mountpoint") ?? "")
        }.sorted { $0.created > $1.created }
    }

    public func deleteVolume(_ name: String) async throws { try await Docker.request("DELETE", "/volumes/\(name)") }
    public func createVolume(_ name: String) async throws { try await Docker.request("POST", "/volumes/create", body: ["Name": name]) }

    public func networkRows() async throws -> [NetworkRow] {
        try await Docker.list("/networks").map {
            let ipam = ($0.dict("IPAM")["Config"] as? [[String: Any]])?.first ?? [:]
            let name = $0.string("Name") ?? ""
            return NetworkRow(name: name, subnet: ipam.string("Subnet") ?? "", gateway: ipam.string("Gateway") ?? "", builtin: ["bridge", "host", "none"].contains(name),
                              internal: $0["Internal"] as? Bool ?? false)
        }.sorted { ($0.builtin ? 0 : 1, $0.name) < ($1.builtin ? 0 : 1, $1.name) }
    }

    public func deleteNetwork(_ name: String) async throws { try await Docker.request("DELETE", "/networks/\(name)") }

    /// nil when dockerd answers, else why not.
    public func serviceProblem() async -> String? {
        if await VM.isUp() { return nil }
        guard VM.isRunning else { return "The Linux VM is not running" }
        // A busy VM can miss one: asked again before the app takes its lists away.
        return await VM.isUp() ? nil : "Docker isn't answering"
    }
}

public struct LogEntry: Sendable {
    public let time: Date?
    public let stream: String
    public let text: String
}

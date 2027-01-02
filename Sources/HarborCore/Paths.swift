import Foundation

public enum Harbor {
    public static let name = "harbor"
    /// Every container gets `<name>.harbor.local`; compose services also get `<service>.<project>.harbor.local`.
    public static let domain = "harbor.local"
    public static let version = "0.1.6"

    /// The app's Resources folder. Bundle.main has none for hb, which runs as /usr/local/bin/hb, a link into the app.
    static var resources: URL {
        Bundle.main.executableURL!.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    }

    public static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".harbor")
    }
    static var run: URL { root.appendingPathComponent("run") }
    public static var socketPath: String { root.appendingPathComponent("run/docker.sock").path }
    public static var logFile: URL { root.appendingPathComponent("harbord.log") }

    /// Container ID → the port its domain serves web pages on (port 80 of the name leads there); the daemon
    /// writes it, the app reads it for links without a port.
    static var webPortsFile: URL { root.appendingPathComponent("run/web-ports.json") }

    static func writeWebPorts(_ ports: [String: Int]) {
        try? JSONSerialization.data(withJSONObject: ports, options: .sortedKeys).write(to: webPortsFile, options: .atomic)
    }

    public static func readWebPorts() -> [String: Int] {
        (try? Data(contentsOf: webPortsFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Int] } ?? [:]
    }

    public static func ensureDirectories() throws {
        for dir in [root, root.appendingPathComponent("run")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

/// Diagnostics to stderr and ~/.harbor/harbord.log, so the daemon is observable when the app hosts it.
public func trace(_ s: String) {
    let line = Data("[\(JSON.date(Date()))] \(s)\n".utf8)
    FileHandle.standardError.write(line)
    TraceFile.shared.append(line)
}

final class TraceFile: @unchecked Sendable {
    static let shared = TraceFile()
    private let lock = NSLock()
    private var handle: FileHandle?

    func append(_ d: Data) {
        lock.withLock {
            if handle == nil {
                let url = Harbor.logFile
                // Start fresh past 5 MB rather than growing forever.
                if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 5_000_000 {
                    try? FileManager.default.removeItem(at: url)
                }
                if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            try? handle?.write(contentsOf: d)
        }
    }
}

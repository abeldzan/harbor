import Foundation

/// BuildKit's build history (`docker buildx history`), read with the docker CLI inside the VM.
public enum Builds {
    public static func list() async -> [BuildRow]? {
        guard let out = try? await VM.run("HOME=/root docker buildx history ls --format json", timeout: 15) else { return nil }
        return out.split(separator: "\n").compactMap { JSON.decode(Data($0.utf8)) }.compactMap(BuildRow.init)
    }

    /// The build's error (if any) and its steps. A running build's log ends where the build is now.
    public static func detail(_ id: String) async -> BuildReport? {
        let q = VM.quote(id)
        guard let info = try? await VM.run("HOME=/root docker buildx history inspect \(q) --format json", timeout: 15),
              let j = JSON.decode(Data(info.utf8)) else { return nil }
        let log = (try? await VM.run("HOME=/root timeout 5 docker buildx history logs \(q)", timeout: 15)) ?? ""
        let labels = (j["Labels"] as? [[String: Any]] ?? []).reduce(into: [String: String]()) { $0[$1.string("Name") ?? ""] = $1.string("Value") }
        return BuildReport(
            project: labels["com.docker.compose.project"], error: j.dict("Error").string("Message"), dockerfile: j.string("Dockerfile"), context: j.string("Context"),
            revision: j.string("VCSRevision"), steps: BuildStep.parse(log))
    }

    public static func delete(_ id: String) async throws {
        try await VM.run("HOME=/root docker buildx history rm \(VM.quote(id))", timeout: 15)
    }
}

public struct BuildRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let status: String  // Completed, Running, Error or Canceled
    public let created: Date
    public let completed: Date?
    public let steps: Int, done: Int, cached: Int

    init?(_ j: [String: Any]) {
        guard let ref = j.string("ref") else { return nil }
        id = String(ref.split(separator: "/").last ?? "")
        name = j.string("name") ?? id
        status = j.string("status") ?? "Unknown"
        created = BuildRow.date(j.string("created_at")) ?? .distantPast
        completed = BuildRow.date(j.string("completed_at"))
        steps = j.int("total_steps") ?? 0
        done = j.int("completed_steps") ?? 0
        cached = j.int("cached_steps") ?? 0
    }

    /// BuildKit writes nanoseconds, which ISO 8601 parsing rejects; seconds are enough here.
    static func date(_ s: String?) -> Date? { s.flatMap { try? Date(String($0.prefix(19)) + "Z", strategy: .iso8601) } }

    public var isRunning: Bool { status == "Running" }
    public var failed: Bool { status == "Error" }
    public var duration: TimeInterval { (completed ?? Date()).timeIntervalSince(created) }
    /// The last part of the name (buildx names builds after their image or context folder).
    public var service: String { name.split(separator: "/").last.map(String.init) ?? name }
}

public struct BuildReport: Equatable, Sendable {
    /// The Compose project that ran the build, if one did.
    public let project: String?
    public let error: String?
    public let dockerfile: String?
    public let context: String?
    public let revision: String?
    public let steps: [BuildStep]
}

public struct BuildStep: Identifiable, Equatable, Sendable {
    public let id: Int
    public var name: String
    public var state = State.running
    public var seconds: Double?
    public var output: [String] = []

    public enum State: Sendable { case done, cached, failed, canceled, running }

    /// BuildKit plumbing (loading the Dockerfile, metadata, the frontend image), hidden unless asked for.
    public var isInternal: Bool {
        name.hasPrefix("[internal]") || name.hasPrefix("resolve image config") || name.hasPrefix("docker-image://")
            || name.hasSuffix("load .dockerignore") || name.hasSuffix("load from client")
    }

    /// Reads `--progress=plain` output: `#N name` opens step N, `#N DONE 1.2s` / `CACHED` / `ERROR` / `CANCELED`
    /// closes it, and other `#N …` lines are its output (a step can reappear later in the log).
    nonisolated(unsafe) static let stepPosition = try! Regex(#"^\[(.+?)\s+(\d+)/\d+\]"#)

    public static func parse(_ log: String) -> [BuildStep] {
        var steps: [Int: BuildStep] = [:]
        for line in log.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.hasPrefix("#"), let space = line.firstIndex(of: " "), let n = Int(line[line.index(after: line.startIndex)..<space]) else { continue }
            let rest = String(line[line.index(after: space)...])
            guard var s = steps[n] else { steps[n] = BuildStep(id: n, name: rest); continue }
            if rest.hasPrefix("DONE ") {
                s.state = .done
                s.seconds = Double(rest.dropFirst(5).dropLast())
            } else if rest == "CACHED" {
                s.state = .cached
            } else if rest.hasPrefix("ERROR") {
                s.state = .failed
                s.output.append(rest)
            } else if rest == "CANCELED" {
                s.state = .canceled
            } else if rest != s.name {
                // Output lines start with the step's elapsed seconds ("12.34 text"); the time isn't worth the width.
                let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                s.output.append(parts.count == 2 && Double(parts[0]) != nil ? String(parts[1]) : rest)
            }
            steps[n] = s
        }
        // BuildKit numbers steps as it schedules them; "[stage 3/10]" says where they are in the Dockerfile.
        // Each stage sits where its first step was scheduled, its steps in Dockerfile order.
        let place = steps.values.map { s -> (BuildStep, Int, Int) in
            guard let m = s.name.firstMatch(of: stepPosition), let name = m[1].substring, let n = m[2].substring else { return (s, s.id, 0) }
            let stage = steps.values.filter { $0.name.hasPrefix("[\(name) ") }.map(\.id).min() ?? s.id
            return (s, stage, Int(n) ?? 0)
        }
        return place.sorted { ($0.1, $0.2, $0.0.id) < ($1.1, $1.2, $1.0.id) }.map(\.0)
    }
}

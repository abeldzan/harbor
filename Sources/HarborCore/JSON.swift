import Foundation

/// Docker's API is a large, loosely-typed JSON surface; we build responses as plain dictionaries.
public enum JSON {
    public static func encode(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    public static func decode(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func date(_ d: Date?) -> String {
        guard let d else { return "0001-01-01T00:00:00Z" }
        return isoFormatter.string(from: d)
    }
}

extension Dictionary where Key == String, Value == Any {
    func dict(_ k: String) -> [String: Any] { self[k] as? [String: Any] ?? [:] }
    func string(_ k: String) -> String? {
        guard let s = self[k] as? String, !s.isEmpty else { return nil }
        return s
    }
    func strings(_ k: String) -> [String]? {
        if let a = self[k] as? [String] { return a }
        if let s = self[k] as? String { return [s] }
        return nil
    }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool { (self[k] as? NSNumber)?.boolValue ?? false }
}


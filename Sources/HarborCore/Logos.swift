import Foundation
import ImageIO

/// Logos for images pulled from public registries: Docker Hub's logo for official images, the publisher's
/// avatar for other Docker Hub and ghcr.io images. Each is fetched once and kept in ~/Library/Caches;
/// an image without a logo is asked about again after a week. Only official image names and publisher
/// names leave the Mac, never a namespaced repository's name.
public enum Logos {
    /// "docker.io/library/nginx" for `nginx:alpine`, "ghcr.io/traefik/whoami" for `ghcr.io/traefik/whoami:latest`;
    /// nil for image IDs and digests.
    public static func key(_ ref: String) -> String? {
        var ref = ref.lowercased()
        if let at = ref.firstIndex(of: "@") { ref = String(ref[..<at]) }
        if ref.hasPrefix("sha256:") || ref.isEmpty { return nil }
        var parts = ref.split(separator: "/").map(String.init)
        // A tag is after the last slash; a colon before it is a registry port.
        if let colon = parts[parts.count - 1].firstIndex(of: ":") { parts[parts.count - 1] = String(parts[parts.count - 1][..<colon]) }
        var registry = "docker.io"
        if parts.count > 1, parts[0].contains(".") || parts[0].contains(":") || parts[0] == "localhost" { registry = parts.removeFirst() }
        if registry == "index.docker.io" || registry == "registry-1.docker.io" { registry = "docker.io" }
        if registry == "docker.io", parts.count == 1 { parts.insert("library", at: 0) }
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return ([registry] + parts).joined(separator: "/")
    }

    /// The logo's image data, from the cache or the network; nil when there is none or the network is down.
    public static func data(for key: String) async -> Data? {
        let file = cache.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_"))
        let png = file.appendingPathExtension("png"), none = file.appendingPathExtension("none")
        if let d = try? Data(contentsOf: png) {
            // Cached before placeholders were turned away: drop it, and ask again below.
            if !isFlat(d) { return d }
            try? FileManager.default.removeItem(at: png)
        }
        if let at = try? none.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, -at.timeIntervalSinceNow < 7 * 86400 {
            return nil
        }
        guard let found = await fetch(key) else { return nil }
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        if let d = found { try? d.write(to: png, options: .atomic) } else { FileManager.default.createFile(atPath: none.path, contents: nil) }
        return found
    }

    static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dev.harbor.app/Logos")

    /// .some(nil): the image has no logo. nil: couldn't tell (offline, server error); try again next launch.
    static func fetch(_ key: String) async -> Data?? {
        let parts = key.split(separator: "/").map(String.init)
        switch parts[0] {
        case "docker.io" where parts[1] == "library":
            return await image("https://hub.docker.com/api/media/repos_logo/v1/library%2F\(parts[2])?type=logo")
        case "docker.io":
            for kind in ["orgs", "users"] {
                guard let got = await get("https://hub.docker.com/v2/\(kind)/\(parts[1])") else { return nil }
                guard let d = got, let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
                // Hub asks Gravatar for a placeholder face (d=mm); a 404 instead says there's no avatar.
                guard let avatar = obj["gravatar_url"] as? String, !avatar.isEmpty else { return .some(nil) }
                return await image(avatar.replacingOccurrences(of: "d=mm", with: "d=404").replacingOccurrences(of: "s=80", with: "s=96"))
            }
            return .some(nil)
        case "ghcr.io" where parts.dropFirst().elementsEqual(["omacom", "omarchy"]):
            // The organisation's avatar is the company's mark, not Omarchy's.
            return await image("https://raw.githubusercontent.com/omacom/omarchy/HEAD/icon.png")
        case "ghcr.io":
            return await image("https://github.com/\(parts[1]).png?size=96")
        default:
            return .some(nil)
        }
    }

    static func image(_ url: String) async -> Data?? {
        guard let got = await get(url) else { return nil }
        guard let d = got, d.count > 64, d.starts(with: [0x89, 0x50, 0x4E, 0x47]) || d.starts(with: [0xFF, 0xD8]), !isFlat(d) else { return .some(nil) }
        return d
    }

    /// One color all over: a placeholder avatar, not a logo (pgvector's on Docker Hub is a plain blue square).
    static func isFlat(_ d: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return false }
        let side = 16
        var px = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        let first = px[0..<4]
        // A few levels of slack for compression noise.
        return stride(from: 0, to: px.count, by: 4).allSatisfy { i in zip(px[i..<i + 4], first).allSatisfy { abs(Int($0) - Int($1)) <= 6 } }
    }

    /// The body of a 200, .some(nil) for a 404, nil for anything else.
    static func get(_ url: String) async -> Data?? {
        guard let u = URL(string: url) else { return .some(nil) }
        var req = URLRequest(url: u, timeoutInterval: 10)
        req.setValue("Harbor", forHTTPHeaderField: "User-Agent")
        guard let (d, r) = try? await URLSession.shared.data(for: req), let status = (r as? HTTPURLResponse)?.statusCode else { return nil }
        return status == 200 ? d : status == 404 ? .some(nil) : nil
    }
}

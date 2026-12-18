import Foundation

/// Images and volumes to and from files on the Mac. The work runs in the VM, which sees the Mac's /Users, /Volumes
/// and /private at the same paths (virtiofs), so files go straight to their folder.
public enum Transfers {
    /// `docker save`: the image and its tags, as a .tar any Docker loads.
    public static func exportImage(_ ref: String, to file: URL) async throws {
        try await run("docker save -o \(q(try shared(file))) \(q(ref))")
    }

    /// `docker load`; returns what Docker says it loaded.
    @discardableResult
    public static func importImage(_ file: URL) async throws -> String {
        try await run("docker load -i \(q(try shared(file)))")
    }

    /// A new volume with a copy of another's files.
    public static func cloneVolume(_ source: String, to name: String) async throws {
        try await run("docker volume create \(q(name)) >/dev/null && docker run --rm -v \(q(source)):/from:ro -v \(q(name)):/to \(tool) cp -a /from/. /to/")
    }

    /// The volume's files as a .tar.gz.
    public static func exportVolume(_ name: String, to file: URL) async throws {
        let path = try shared(file)
        let dir = (path as NSString).deletingLastPathComponent, base = (path as NSString).lastPathComponent
        try await run("docker run --rm -v \(q(name)):/v:ro -v \(q(dir)):/out \(tool) tar czf \(q("/out/" + base)) -C /v .")
    }

    /// A new volume holding a .tar.gz's files.
    public static func importVolume(_ file: URL, as name: String) async throws {
        let path = try shared(file)
        let dir = (path as NSString).deletingLastPathComponent, base = (path as NSString).lastPathComponent
        try await run("docker volume create \(q(name)) >/dev/null && docker run --rm -v \(q(name)):/v -v \(q(dir)):/in:ro \(tool) tar xzf \(q("/in/" + base)) -C /v")
    }

    /// The first of `base`, `base-2`, `base-3`… that `taken` lacks.
    public static func freeName(_ base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !taken.contains($0) }!
    }

    static let tool = "alpine:3"

    /// The VM sees only the Mac's shared folders.
    static func shared(_ file: URL) throws -> String {
        // /var and /tmp are links into /private, which the VM shares. The file may not exist yet: resolve its folder.
        // (Foundation's resolvingSymlinksInPath drops /private again; realpath keeps it.)
        let folder = file.deletingLastPathComponent().path
        let real = realpath(folder, nil).map { p in defer { free(p) }; return String(cString: p) } ?? folder
        let path = real + "/" + file.lastPathComponent
        guard ["/Users/", "/Volumes/", "/private/"].contains(where: path.hasPrefix) else {
            throw Docker.Failure(description: "Choose a place in your home folder or on a disk: the Linux VM can't reach \(path).")
        }
        return path
    }

    @discardableResult
    static func run(_ command: String) async throws -> String {
        let out = try await VM.run("HOME=/root \(command) 2>&1; echo \"exit=$?\"", timeout: 3600)
        guard out.hasSuffix("exit=0\n") || out.hasSuffix("exit=0") else {
            throw Docker.Failure(description: out.replacingOccurrences(of: #"\s*exit=\d+\s*$"#, with: "", options: .regularExpression))
        }
        return out.replacingOccurrences(of: #"\s*exit=0\s*$"#, with: "", options: .regularExpression)
    }

    static func q(_ s: String) -> String { DebugShell.shellQuote(s) }
}

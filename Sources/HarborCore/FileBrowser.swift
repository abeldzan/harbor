import Foundation

/// Files inside a running container or a volume, read from the VM: a container's through its root at
/// /proc/<pid>/root (so images without a shell or ls work too), a volume's at its mount point. Read-only.
public enum FileBrowser {
    public enum Root: Sendable, Hashable {
        case container(String)
        case volume(mountpoint: String)
    }

    public struct Entry: Sendable, Identifiable, Hashable {
        public var id: String { name }
        public let name: String
        public let isDirectory: Bool
        /// A symlink's target as written (absolute ones are inside the container).
        public let link: String?
        public let size: Int
        public let modified: Date
    }

    /// Where the root is in the VM.
    static func vmRoot(_ root: Root) async throws -> String {
        switch root {
        case .volume(let mountpoint):
            return mountpoint
        case .container(let id):
            let pid = (try await Docker.get("/containers/\(id)/json") as? [String: Any])?.dict("State").int("Pid") ?? 0
            guard pid > 0 else { throw Docker.Failure(description: "The container is not running.") }
            return "/proc/\(pid)/root"
        }
    }

    /// The VM path of `path` (absolute, within the root).
    static func vmPath(_ root: Root, _ path: String) async throws -> String {
        let clean = path.split(separator: "/").filter { $0 != "." && $0 != ".." }.joined(separator: "/")
        return try await vmRoot(root) + (clean.isEmpty ? "" : "/" + clean)
    }

    /// The folder's entries, folders first. A symlink to a folder lists as a folder.
    public static func list(_ root: Root, _ path: String) async throws -> [Entry] {
        let base = try await vmRoot(root)
        let dir = try await vmPath(root, path)
        // One line per entry: type|size|mtime|link target|name (busybox stat). `ls -A` keeps dotfiles.
        let script = """
            R=\(q(base))
            cd \(q(dir)) || exit 3
            ls -A1 | while IFS= read -r f; do
                t=$(stat -c %F -- "$f" 2>/dev/null) || continue
                l=""
                if [ -L "$f" ]; then
                    l=$(readlink -- "$f")
                    # An absolute target is inside the container's root, not the VM's.
                    case "$l" in /*) [ -d "$R$l" ] && t=directory ;; *) [ -d "$f" ] && t=directory ;; esac
                fi
                printf '%s|%s|%s|%s|%s\\n' "$t" "$(stat -L -c %s -- "$f" 2>/dev/null || echo 0)" "$(stat -c %Y -- "$f")" "$l" "$f"
            done
            """
        let out = try await VM.run(script, timeout: 30)
        return out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5 else { return nil }
            return Entry(name: f[4], isDirectory: f[0] == "directory", link: f[3].isEmpty ? nil : f[3],
                         size: Int(f[1]) ?? 0, modified: Date(timeIntervalSince1970: Double(f[2]) ?? 0))
        }
        .sorted { ($0.isDirectory ? 0 : 1, $0.name.lowercased()) < ($1.isDirectory ? 0 : 1, $1.name.lowercased()) }
    }

    /// Where a symlink in `folder` leads, as a path within the same root.
    public static func resolve(_ link: String, in folder: String) -> String {
        let joined = link.hasPrefix("/") ? link : (folder == "/" ? "" : folder) + "/" + link
        var parts: [Substring] = []
        for p in joined.split(separator: "/") {
            if p == ".." { _ = parts.popLast() } else if p != "." { parts.append(p) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Copies a file, or a folder as a .tar.gz, to the Mac (any folder the VM shares: home, disks, temporary).
    public static func export(_ root: Root, _ path: String, isDirectory: Bool, to file: URL) async throws {
        let source = try await vmPath(root, path)
        let dest = try Transfers.shared(file)
        if isDirectory {
            try await Transfers.run("tar czf \(q(dest)) -C \(q(source)) .")
        } else {
            try await Transfers.run("cp \(q(source)) \(q(dest))")
        }
    }

    /// Copies files or folders from the Mac into the folder at `path`. Into a container through docker cp, which
    /// keeps paths inside its root; into a volume only if the folder, its links followed, is still in the volume.
    public static func upload(_ files: [URL], to root: Root, _ path: String) async throws {
        let sources = try files.map { try Transfers.shared($0) }
        switch root {
        case .container(let id):
            for s in sources { try await Transfers.run("docker cp \(q(s)) \(q(id + ":" + path))") }
        case .volume(let mountpoint):
            let dir = try await vmPath(root, path)
            let script = """
                d=$(realpath \(q(dir))) || exit 1
                case "$d/" in \(q(mountpoint))/*) ;; *) echo "That folder leads outside the volume." >&2; exit 4 ;; esac
                cp -a \(sources.map(q).joined(separator: " ")) "$d/"
                """
            try await Transfers.run("sh -c \(q(script))")
        }
    }

    static func q(_ s: String) -> String { DebugShell.shellQuote(s) }
}

import CoreServices
import Foundation

/// Edits made on the Mac reach bind-mounted files in containers, but not inotify: the change didn't happen in the
/// VM, so hot reload (vite, webpack, nodemon, air…) never hears of it. This watches the bind mounts of running
/// containers with FSEvents and, for each changed file, sets its mtime from the VM to what it already is: contents
/// and times stay the same, and watchers in containers get IN_MODIFY.
/// shortcut: a new file arrives as a change to itself, a deleted one as a change to its folder, not as IN_CREATE or
/// IN_DELETE; reloaders rescan on either. Upgrade with a guest helper if a watcher needs the exact event.
final class FileEvents: @unchecked Sendable {
    private let queue = DispatchQueue(label: "harbor.file-events")
    private var stream: FSEventStreamRef?
    private var roots: [String] = []
    /// What each path's mtime was when it was last passed on: the VM's touch comes back as an FSEvent of its own
    /// (FSEvents even marks it modified), with the mtime unchanged, while a real edit changes it.
    private var sent: [String: timespec] = [:]

    /// The Mac paths bind-mounted into running containers (those the VM shares at the same path).
    static func sources(_ containers: [ContainerView]) -> Set<String> {
        Set(containers.filter(\.isRunning).flatMap(\.mountRows).filter { !$0.isVolume }.map(\.source).filter { s in
            VM.shares.contains { s == $0.path || s.hasPrefix($0.path + "/") }
        })
    }

    /// Watches these paths from now on.
    func watch(_ sources: Set<String>) {
        queue.async { [self] in
            let roots = sources.sorted()
            guard roots != self.roots else { return }
            self.roots = roots
            if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
            guard !roots.isEmpty else { return }
            // FSEvents watches folders: a mounted file is watched through its folder.
            let dirs = Set(roots.map { r -> String in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: r, isDirectory: &isDir) && !isDir.boolValue ? (r as NSString).deletingLastPathComponent : r
            })
            var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
                let me = Unmanaged<FileEvents>.fromOpaque(info!).takeUnretainedValue()
                me.forward(unsafeBitCast(paths, to: NSArray.self) as? [String] ?? [])
            }
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
            guard let s = FSEventStreamCreate(nil, callback, &ctx, Array(dirs) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, FSEventStreamCreateFlags(flags)) else { return }
            FSEventStreamSetDispatchQueue(s, queue)
            FSEventStreamStart(s)
            stream = s
        }
    }

    /// Touches the changed paths in the VM, 500 to a command.
    private func forward(_ paths: [String]) {
        let targets = Self.targets(paths, roots: roots, sent: &sent)
        for i in stride(from: 0, to: targets.count, by: 500) {
            let words = targets[i..<min(i + 500, targets.count)].map(VM.quote).joined(separator: " ")
            Task { _ = try? await VM.run("for f in \(words); do touch -c -m -r \"$f\" \"$f\"; done 2>/dev/null", timeout: 60) }
        }
    }

    /// The paths to touch for these FSEvents: each changed path inside a root (its folder if it's gone), unless its
    /// mtime is what it was when last passed on.
    static func targets(_ paths: [String], roots: [String], sent: inout [String: timespec]) -> [String] {
        if sent.count > 50_000 { sent.removeAll() }
        var out: [String] = []
        for p in paths where !p.contains("/.git/") && roots.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) {
            var st = stat()
            let target = stat(p, &st) == 0 ? p : (p as NSString).deletingLastPathComponent
            if target != p, stat(target, &st) != 0 { continue }
            let m = st.st_mtimespec
            if let old = sent[target], old.tv_sec == m.tv_sec, old.tv_nsec == m.tv_nsec { continue }
            sent[target] = m
            out.append(target)
        }
        return out
    }
}

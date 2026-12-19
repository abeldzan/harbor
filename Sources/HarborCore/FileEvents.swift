import CoreServices
import Foundation

/// Edits made on the Mac reach bind-mounted files in containers, but not inotify: the change didn't happen in the
/// VM, so hot reload (vite, webpack, nodemon, air…) never hears of it. This watches the bind mounts of running
/// containers with FSEvents and repeats each change in the VM so watchers there see the event Linux would give:
/// - a changed file: its mtime set to what it already is (contents and times stay the same): IN_MODIFY;
/// - a new file or folder: renamed away and back: IN_MOVED_TO, which watchers take as created;
/// - a deleted one: made again in the VM only if nothing is there, then deleted: IN_DELETE.
/// What was made and deleted between two reports (an editor's temporary file) is skipped.
final class FileEvents: @unchecked Sendable {
    private let queue = DispatchQueue(label: "harbor.file-events")
    private var stream: FSEventStreamRef?
    private var roots: [String] = []
    /// What each path's mtime was when it was last passed on: the VM's touch comes back as an FSEvent of its own
    /// (FSEvents even marks it modified), with the mtime unchanged, while a real edit changes it.
    private var sent: [String: timespec] = [:]
    /// When the watch began: a file made since then, and not passed on yet, is new.
    private var since = timespec()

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
            clock_gettime(CLOCK_REALTIME, &since)
            if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
            guard !roots.isEmpty else { return }
            // FSEvents watches folders: a mounted file is watched through its folder.
            let dirs = Set(roots.map { r -> String in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: r, isDirectory: &isDir) && !isDir.boolValue ? (r as NSString).deletingLastPathComponent : r
            })
            var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                let me = Unmanaged<FileEvents>.fromOpaque(info!).takeUnretainedValue()
                let names = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                me.forward(names.enumerated().map { ($0.element, $0.offset < count ? flags[$0.offset] : 0) })
            }
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
            guard let s = FSEventStreamCreate(nil, callback, &ctx, Array(dirs) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, FSEventStreamCreateFlags(flags)) else { return }
            FSEventStreamSetDispatchQueue(s, queue)
            FSEventStreamStart(s)
            stream = s
        }
    }

    enum Change: Equatable { case modified, created, removed, removedFolder }

    /// Repeats the changes in the VM, 500 to a command.
    private func forward(_ events: [(String, FSEventStreamEventFlags)]) {
        let targets = Self.targets(events, roots: roots, since: since, sent: &sent)
        for i in stride(from: 0, to: targets.count, by: 500) {
            let script = Self.script(Array(targets[i..<min(i + 500, targets.count)]))
            Task { _ = try? await VM.run(script, timeout: 60) }
        }
    }

    /// The shell that repeats these changes in the VM.
    static func script(_ changes: [(path: String, change: Change)]) -> String {
        func paths(_ c: Change) -> String { changes.filter { $0.change == c }.map { VM.quote($0.path) }.joined(separator: " ") }
        var out = ""
        let m = paths(.modified), c = paths(.created), r = paths(.removed), d = paths(.removedFolder)
        if !m.isEmpty { out += "for f in \(m); do touch -c -m -r \"$f\" \"$f\"; done\n" }
        if !c.isEmpty { out += "for f in \(c); do mv -- \"$f\" \"$f\(marker)\" && mv -- \"$f\(marker)\" \"$f\"; done\n" }
        if !r.isEmpty { out += "for f in \(r); do [ -e \"$f\" ] || { (set -C; : > \"$f\") && rm -f -- \"$f\"; }; done\n" }
        if !d.isEmpty { out += "for f in \(d); do [ -e \"$f\" ] || { mkdir -- \"$f\" && rmdir -- \"$f\"; }; done\n" }
        return "{\n\(out)} 2>/dev/null"
    }

    /// The name a new path is renamed to and back from; its own events are skipped.
    static let marker = ".harbor~"

    /// The changes to repeat for these FSEvents, each inside a root: a path not passed on before and made `since`
    /// the watch began is new (FSEvents' created flag lingers on a new file's later edits, so its birth time
    /// decides); one that's gone was removed (unless it was also made since the last report); otherwise it changed,
    /// unless its mtime is what it was when last passed on (the VM's own touch or rename, echoed back).
    static func targets(_ events: [(String, FSEventStreamEventFlags)], roots: [String], since: timespec, sent: inout [String: timespec]) -> [(path: String, change: Change)] {
        if sent.count > 50_000 { sent.removeAll() }
        func has(_ f: FSEventStreamEventFlags, _ flag: Int) -> Bool { f & FSEventStreamEventFlags(flag) != 0 }
        var out: [(path: String, change: Change)] = []
        for (p, f) in events where !p.contains("/.git/") && !p.hasSuffix(marker) && roots.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) {
            var st = stat()
            guard stat(p, &st) == 0 else {
                let made = has(f, kFSEventStreamEventFlagItemCreated)
                if sent.removeValue(forKey: p) != nil || !made {
                    out.append((p, has(f, kFSEventStreamEventFlagItemIsDir) ? .removedFolder : .removed))
                }
                continue
            }
            let m = st.st_mtimespec
            let old = sent.updateValue(m, forKey: p)
            if let old, old.tv_sec == m.tv_sec, old.tv_nsec == m.tv_nsec { continue }
            let born = st.st_birthtimespec
            let isNew = old == nil && (born.tv_sec, born.tv_nsec) >= (since.tv_sec, since.tv_nsec)
            out.append((p, isNew ? .created : .modified))
        }
        return out
    }
}

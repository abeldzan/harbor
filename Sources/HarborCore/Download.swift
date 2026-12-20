import CryptoKit
import Foundation

/// Large files from the web, kept once their checksum is right.
enum Download {
    /// The file in `folder`, downloaded if it isn't there with this checksum. A download that was cut off goes on where
    /// it stopped. `progress` gets the bytes so far and in all.
    static func file(_ url: URL, sha256 want: String, in folder: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(url.lastPathComponent)
        // Which checksum the file had when it was checked: reading gigabytes again each time would take long.
        let checked = file.appendingPathExtension("sha256")
        func isThere() -> Bool { fm.fileExists(atPath: file.path) && (try? String(contentsOf: checked, encoding: .utf8)) == want }
        if isThere() { return file }
        // One download of a file at a time, hb's too; whoever waited finds it there.
        let lock = open(file.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw VM.Failure("Could not write to \(folder.path)") }
        defer { close(lock) }
        while flock(lock, LOCK_EX | LOCK_NB) != 0 { try await Task.sleep(for: .seconds(1)) }
        if isThere() { return file }
        try? fm.removeItem(at: file)

        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: head)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength > 0 else { throw VM.Failure("\(url.host ?? "") doesn't have \(url.lastPathComponent).") }
        let size = response.expectedContentLength
        // The part is named after the checksum, so a newer version of the file doesn't go on from an old one's.
        let part = folder.appendingPathComponent("\(want.prefix(16)).part")
        func done() -> Int64 { (try? fm.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0 }
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < size - done() + 2 << 30 {
            throw VM.Failure("There isn't enough space on the Mac for \(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))).")
        }
        if done() < size {
            let p = Process(), err = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            p.arguments = ["-fsSL", "--proto", "=\(url.scheme ?? "https")", "--retry", "5", "-C", "-", "-o", part.path, url.absoluteString]
            p.standardError = err
            try p.run()
            try await withTaskCancellationHandler {
                while p.isRunning {
                    progress(min(done(), size - 1), size)
                    try await Task.sleep(for: .milliseconds(500))
                }
            } onCancel: { p.terminate() }
            guard p.terminationStatus == 0 else {
                let why = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw VM.Failure("Could not download \(url.lastPathComponent): \(why)")
            }
        }
        progress(size, size)
        guard try await Task.detached(operation: { try sha256(part) }).value == want else {
            try? fm.removeItem(at: part)
            throw VM.Failure("\(url.lastPathComponent) arrived damaged (its checksum is wrong). Try again.")
        }
        try fm.moveItem(at: part, to: file)
        try want.write(to: checked, atomically: true, encoding: .utf8)
        return file
    }

    static func sha256(_ file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hash = SHA256()
        while let d = try autoreleasepool(invoking: { try h.read(upToCount: 4 << 20) }), !d.isEmpty { hash.update(data: d) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// crypt(3)'s SHA-512 password hash ($6$), which Linux installers take. macOS has no function for it.
enum PasswordHash {
    static func sha512(_ password: String, salt: String = salt()) -> String {
        let p = Array(password.utf8), s = Array(salt.utf8.prefix(16))
        func digest(_ parts: [UInt8]...) -> [UInt8] {
            var h = SHA512()
            for x in parts { h.update(data: x) }
            return Array(h.finalize())
        }
        func stretch(_ d: [UInt8], _ n: Int) -> [UInt8] { (0..<n).map { d[$0 % 64] } }
        let b = digest(p, s, p)
        var a = p + s + stretch(b, p.count)
        var n = p.count
        while n > 0 { a += n & 1 == 1 ? b : p; n >>= 1 }
        var c = digest(a)
        let ps = stretch(digest((0..<p.count).flatMap { _ in p }), p.count)
        let ss = stretch(digest((0..<16 + Int(c[0])).flatMap { _ in s }), s.count)
        for i in 0..<5000 {
            c = digest(i & 1 == 1 ? ps : c, i % 3 != 0 ? ss : [], i % 7 != 0 ? ps : [], i & 1 == 1 ? c : ps)
        }
        let letters = Array("./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        var out = ""
        func add(_ v: Int, _ count: Int) { for k in 0..<count { out.append(letters[v >> (6 * k) & 63]) } }
        for k in 0..<21 {
            // The three bytes of each group rotate.
            let t = [k, k + 21, k + 42], r = k % 3
            add(Int(c[t[r]]) << 16 | Int(c[t[(r + 1) % 3]]) << 8 | Int(c[t[(r + 2) % 3]]), 4)
        }
        add(Int(c[63]), 2)
        return "$6$\(String(decoding: s, as: UTF8.self))$\(out)"
    }

    static func salt() -> String { String((0..<16).map { _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()! }) }
}

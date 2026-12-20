import Compression
import Foundation

/// Reads the disk images distributions publish (QEMU's qcow2), which the VM can't use as they are.
enum QCOW2 {
    /// Writes the image's contents into `disk`, an empty file. What is zero stays a hole, so it takes no space.
    static func convert(_ image: URL, to disk: URL) throws {
        func bad(_ why: String) -> VM.Failure { VM.Failure("\(image.lastPathComponent) can't be read: \(why)") }
        let input = open(image.path, O_RDONLY), output = open(disk.path, O_WRONLY)
        defer { close(input); close(output) }
        guard input >= 0, output >= 0 else { throw bad(String(cString: strerror(errno))) }
        @Sendable func read(_ at: Int, _ n: Int) -> [UInt8]? {
            var b = [UInt8](repeating: 0, count: n)
            return pread(input, &b, n, off_t(at)) == n ? b : nil
        }
        @Sendable func number(_ b: [UInt8], _ at: Int, _ n: Int) -> Int { b[at..<at + n].reduce(0) { $0 << 8 | Int($1) } }

        guard let h = read(0, 104), number(h, 0, 4) == 0x5146_49FB else { throw bad("it isn't a qcow2 image") }
        let version = number(h, 4, 4), bits = number(h, 20, 4), size = number(h, 24, 8), l1Size = number(h, 36, 4), l1At = number(h, 40, 8)
        // No backing file, encryption, separate data file, zstd or extended entries: published images have none of them.
        guard version == 2 || version == 3, number(h, 8, 8) == 0, number(h, 32, 4) == 0, version == 2 || number(h, 72, 8) & ~1 == 0 else { throw bad("it uses features Harbor doesn't know") }
        let cluster = 1 << bits, entries = cluster / 8
        guard (9...21).contains(bits), size > 0, l1Size <= 1 << 20, l1Size * entries * cluster >= size, let l1 = read(l1At, l1Size * 8) else { throw bad("its tables are damaged") }
        guard ftruncate(output, off_t(size)) == 0 else { throw bad(String(cString: strerror(errno))) }

        let failed = ManagedAtomicFlag()
        DispatchQueue.concurrentPerform(iterations: l1Size) { i in
            let l2At = number(l1, i * 8, 8) & 0x00FF_FFFF_FFFF_FE00
            guard l2At != 0, !failed.isSet else { return }
            guard let l2 = read(l2At, cluster) else { _ = failed.set(); return }
            for k in 0..<entries {
                let entry = UInt64(number(l2, k * 8 + 1, 7)) | UInt64(l2[k * 8]) << 56
                let to = (i * entries + k) * cluster
                guard to < size else { break }
                var data: [UInt8]?
                if entry & 1 << 62 != 0 {
                    // A compressed cluster: where it is, and how many 512-byte sectors after the first it reaches into.
                    let split = 62 - (bits - 8)
                    let at = Int(entry & ((1 << split) - 1)), sectors = Int((entry & ((1 << 62) - 1)) >> split) + 1
                    let n = sectors * 512 - at % 512
                    var packed = [UInt8](repeating: 0, count: n), out = [UInt8](repeating: 0, count: cluster)
                    let got = pread(input, &packed, n, off_t(at))  // the last one may end with the file
                    if got > 0, compression_decode_buffer(&out, cluster, packed, got, nil, COMPRESSION_ZLIB) == cluster { data = out }
                } else if entry & 1 == 0, entry & 0x00FF_FFFF_FFFF_FE00 != 0 {
                    data = read(Int(entry & 0x00FF_FFFF_FFFF_FE00), cluster)
                } else {
                    continue  // zeros
                }
                let n = min(cluster, size - to)
                guard let data else { _ = failed.set(); return }
                guard data.contains(where: { $0 != 0 }) else { continue }
                if pwrite(output, data, n, off_t(to)) != n { _ = failed.set(); return }
            }
        }
        if failed.isSet { throw bad("it is damaged, or the Mac's disk is full") }
    }
}

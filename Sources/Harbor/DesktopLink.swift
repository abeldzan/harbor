import AppKit
import HarborScreen

/// The app's end of a Linux desktop's screen (HarborScreen). Frames go from its own thread straight to the layer, so a
/// busy main thread doesn't hold them up; everything else arrives on the main queue.
final class DesktopLink: @unchecked Sendable {
    let name: String
    private let path: String
    private let layer: CALayer
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var closed = false
    /// Everything sent goes through here, in order: a message must not land inside another one.
    private let out = DispatchQueue(label: "harbor.desktop.send", qos: .userInteractive)

    var onConnect: @MainActor () -> Void = {}
    /// Linux's pointer, or nil while it hides it.
    var onPointer: @MainActor (NSCursor?) -> Void = { _ in }
    var onAgent: @MainActor (Data) -> Void = { _ in }
    /// What an AI agent is about to do on the screen (screen_show).
    var onShow: @MainActor (screen_message, Data?) -> Void = { _, _ in }
    /// The size of Linux's screen in pixels, or nil when the machine is gone.
    var onSize: @MainActor (CGSize?) -> Void = { _ in }

    init(name: String, path: String, layer: CALayer) {
        self.name = name
        self.path = path
        self.layer = layer
    }

    func open() {
        let t = Thread { [self] in run() }
        t.name = "Linux desktop"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func close() {
        lock.withLock {
            closed = true
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }

    func send(_ type: Int, _ a: Int = 0, _ b: Int = 0, payload: Data? = nil) {
        out.async { [self] in
            // Not closed while it's used here: `run` closes it on this queue.
            let fd = lock.withLock { self.fd }
            guard fd >= 0 else { return }
            let m = screen_message(type: UInt32(type), v: (Int32(clamping: a), Int32(clamping: b), 0, 0), size: UInt32(payload?.count ?? 0))
            let ok = payload.map { d in d.withUnsafeBytes { screen_send(fd, m, $0.baseAddress, true) } } ?? screen_send(fd, m, nil, true)
            if !ok { shutdown(fd, SHUT_RDWR) }
        }
    }

    /// Connects, again when the machine restarts, until it's closed.
    private func run() {
        while !lock.withLock({ closed }) {
            let s = screen_connect(path)
            guard s >= 0 else { usleep(250_000); continue }
            let stop = lock.withLock { fd = s; return closed }
            if !stop {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onConnect() } }
                receive(s)
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onSize(nil) } }
            }
            lock.withLock { fd = -1 }
            out.sync { _ = Darwin.close(s) }
        }
    }

    private func receive(_ s: Int32) {
        var surfaces: [IOSurfaceRef] = [], generation: UInt32 = 0
        var m = screen_message(), payload: UnsafeMutableRawPointer?
        while autoreleasepool(invoking: { screen_receive(s, &m, &payload) }) {
            let data = payload.map { Data(bytesNoCopy: $0, count: Int(m.size), deallocator: .free) }
            switch Int(m.type) {
            case screen_surfaces:
                var new = [Unmanaged<IOSurfaceRef>?](repeating: nil, count: screen_surface_count)
                guard screen_fetch(name, &generation, &new) else { return }
                surfaces = new.compactMap { $0?.takeRetainedValue() }
                let size = CGSize(width: Int(m.v.1), height: Int(m.v.2))
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onSize(size) } }
            case screen_frame:
                // A frame for surfaces that were replaced meanwhile: newer ones follow.
                guard UInt32(bitPattern: m.v.0) == generation, surfaces.indices.contains(Int(m.v.1)) else { continue }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.contents = surfaces[Int(m.v.1)]
                CATransaction.commit()
                CATransaction.flush()
            case screen_cursor:
                let pointer = Self.pointer(m, data)
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onPointer(pointer) } }
            case screen_agent:
                if let data { DispatchQueue.main.async { MainActor.assumeIsolated { self.onAgent(data) } } }
            case screen_show:
                let shown = m
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onShow(shown, data) } }
            default: break
            }
        }
    }

    /// Linux's pointer as the Mac's, so it moves without any delay.
    private static func pointer(_ m: screen_message, _ pixels: Data?) -> NSCursor? {
        let w = Int(m.v.0), h = Int(m.v.1)
        guard let pixels, w > 0, h > 0, pixels.count == w * h * 4, let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return NSCursor(image: NSImage(cgImage: image, size: NSSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)),
                        hotSpot: NSPoint(x: CGFloat(m.v.2) / scale, y: CGFloat(m.v.3) / scale))
    }
}

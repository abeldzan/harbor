import CoreGraphics
import CryptoKit
import Foundation
import HarborScreen
import ImageIO
import IOSurface
import UniformTypeIdentifiers

/// Hands on a desktop, for `hb screen` and agents: pictures of its screen, and its keyboard and mouse, through the
/// socket the app uses (HarborScreen), next to the app if it's open. A place is a pixel of the picture, which is the
/// screen made at most `largest`.
public final class DesktopControl: @unchecked Sendable {
    /// What Anthropic advises for computer use: larger pictures cost an agent more tokens on every step, and `picture`
    /// takes a part up close for what's too small to read.
    public static let largest = CGSize(width: 1024, height: 768)

    /// Whether Linux drew anything since then: when it didn't, a picture shows nothing new.
    public func changed(since: Date) -> Bool { state.withLock { lastFrame > since } }

    /// The picture's size for a screen of this size: all of it, scaled down to fit `largest`.
    public static func fit(_ screen: CGSize) -> CGSize {
        let f = min(1, largest.width / screen.width, largest.height / screen.height)
        return CGSize(width: (screen.width * f).rounded(), height: (screen.height * f).rounded())
    }

    let desktop: Desktop
    private let fd: Int32
    private let state = NSCondition()
    private var screen = CGSize.zero, generation: UInt32 = 0, frame = -1, open = true
    /// Who else looks at the screen; nil from a harbor-desktop older than that message, which may have someone.
    private var viewers: Int?
    private var lastFrame = Date.distantPast

    public init(_ d: Desktop) throws {
        desktop = d
        guard Desktops.runningPID(d) != nil else { throw VM.Failure("\(d.name) isn't running: hb start \(d.name)") }
        guard d.screen != false else { throw VM.Failure("\(d.name) has no screen. Turn it on in Harbor, under System in its Settings.") }
        fd = screen_connect(Desktops.screenSocket(d))
        guard fd >= 0 else { throw VM.Failure("\(d.name)'s screen doesn't answer: hb logs \(d.name) shows how it started.") }
        // It keeps telling about frames; reading them keeps it from cutting this off as an app that stopped reading.
        Thread { [self] in receive() }.start()
        guard wait(10, until: { screen != .zero }) else { throw VM.Failure("\(d.name) has no screen yet: it may be starting.") }
        _ = wait(1, until: { frame >= 0 })  // the frame it shows now, which comes next, mustn't count as a change after an action

    }

    private func receive() {
        var m = screen_message(), payload: UnsafeMutableRawPointer?
        while screen_receive(fd, &m, &payload) {
            free(payload)
            state.lock()
            switch Int(m.type) {
            case screen_surfaces: (generation, screen, frame) = (UInt32(bitPattern: m.v.0), CGSize(width: Int(m.v.1), height: Int(m.v.2)), -1)
            case screen_frame where UInt32(bitPattern: m.v.0) == generation: (frame, lastFrame) = (Int(m.v.1), Date())
            case screen_viewers: viewers = Int(m.v.0)
            default: break
            }
            state.broadcast()
            state.unlock()
        }
        state.lock()
        open = false
        state.broadcast()
        state.unlock()
    }

    private func wait(_ seconds: Double, until ok: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        state.lock()
        defer { state.unlock() }
        while !ok() { guard open, state.wait(until: end) else { return ok() } }
        return true
    }

    /// The size of a picture now, which places are in.
    public var size: CGSize { state.withLock { Self.fit(screen) } }

    // MARK: Looking

    /// What the screen shows, at `size` (Linux draws the pointer itself only in some desktops).
    /// With `region`, a part of it (in the places of the whole picture), from the screen's own pixels: up close.
    public func picture(region: CGRect? = nil) throws -> CGImage {
        guard wait(5, until: { frame >= 0 }) else { throw VM.Failure("\(desktop.name)'s screen shows nothing yet.") }
        let (g, k) = state.withLock { (generation, frame) }
        var out = [Unmanaged<IOSurfaceRef>?](repeating: nil, count: screen_surface_count), got: UInt32 = 0
        guard screen_fetch(desktop.name, &got, &out) else { throw VM.Failure("\(desktop.name)'s screen doesn't answer.") }
        let surfaces = out.map { $0?.takeRetainedValue() }
        guard got == g, surfaces.indices.contains(k), let s = surfaces[k] else { throw VM.Failure("\(desktop.name)'s screen changed size: try again.") }
        // In use, Linux draws its next frames in the other surfaces.
        IOSurfaceIncrementUseCount(s)
        IOSurfaceLock(s, .readOnly, nil)
        defer {
            IOSurfaceUnlock(s, .readOnly, nil)
            IOSurfaceDecrementUseCount(s)
        }
        let w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), row = IOSurfaceGetBytesPerRow(s)
        let order = IOSurfaceGetPixelFormat(s) == 0x5247_4241  // 'RGBA', else BGRA
            ? CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            : CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(bytes: IOSurfaceGetBaseAddress(s), count: row * h) as CFData),
              let whole = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: order), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw VM.Failure("couldn't read \(desktop.name)'s screen.") }
        var full = whole
        if let region {
            let f = CGFloat(w) / Self.fit(CGSize(width: w, height: h)).width
            let part = CGRect(x: region.minX * f, y: region.minY * f, width: region.width * f, height: region.height * f).integral
                .intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard part.width >= 1, part.height >= 1, let cut = whole.cropping(to: part) else { throw VM.Failure("that region is off the screen.") }
            full = cut
        }
        let to = Self.fit(CGSize(width: full.width, height: full.height))
        guard
              let c = CGContext(data: nil, width: Int(to.width), height: Int(to.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw VM.Failure("couldn't read \(desktop.name)'s screen.") }
        c.interpolationQuality = .high
        c.draw(full, in: CGRect(origin: .zero, size: to))
        guard let image = c.makeImage() else { throw VM.Failure("couldn't read \(desktop.name)'s screen.") }
        return image
    }

    public static func png(_ image: CGImage, to url: URL) throws {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw VM.Failure("can't write \(url.path).")
        }
        CGImageDestinationAddImage(d, image, nil)
        guard CGImageDestinationFinalize(d) else { throw VM.Failure("can't write \(url.path).") }
    }

    // MARK: Acting

    private func send(_ type: Int, _ a: Int = 0, _ b: Int = 0) throws {
        let m = screen_message(type: UInt32(type), v: (Int32(clamping: a), Int32(clamping: b), 0, 0), size: 0)
        guard screen_send(fd, m, nil, true) else { throw VM.Failure("\(desktop.name)'s screen went away.") }
    }

    var pace: UInt32 = 8000

    /// What the actions are for, in a few words, shown under the agent's pointer in the app.
    public var intent: String?

    /// What the agent saw last, kept as a hash in the desktop's folder: each hb screen is a process of its own.
    private var seenFile: URL { Desktops.file(desktop, "screen-seen") }
    private static func hash(_ image: CGImage) -> String {
        guard let data = image.dataProvider?.data as Data? else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Keeps that the agent saw this picture, or the screen as it is now.
    public func saw(_ image: CGImage? = nil) {
        guard let image = image ?? (try? picture()) else { return }
        try? Self.hash(image).write(to: seenFile, atomically: true, encoding: .utf8)
    }

    /// Whether the screen already differs from what the agent saw last: what it waits for may have come while it thought.
    public func differs() -> Bool {
        guard let seen = try? String(contentsOf: seenFile, encoding: .utf8), let now = try? picture() else { return false }
        return Self.hash(now) != seen
    }

    /// Waits for the screen to change after an action made then, and to stop changing, a short while at most, so a
    /// picture shows what it did. Apps can take most of a second to start drawing a menu, and seconds to open.
    public func settle(since: Date, within: Double = 1.5) {
        let first = Date(timeIntervalSinceNow: within), end = Date(timeIntervalSinceNow: within + 1.5)
        while Date() < first, !changed(since: since) { usleep(20_000) }
        while Date() < end, state.withLock({ Date().timeIntervalSince(lastFrame) }) < 0.2 { usleep(20_000) }
    }

    /// Tells the app what comes, then, while a window shows the screen, gives its pointer the time to get there, so
    /// that a person sees where it acts.
    private func show(_ action: Int, at p: CGPoint? = nil, to end: CGPoint? = nil, way: Int32 = -1, detail: String = "") throws {
        let f = size
        func part(_ v: CGFloat, _ of: CGFloat) -> Int32 { Int32(min(max(v / of, 0), 1) * 32767) }
        let text = Data((String((intent ?? "").prefix(200)) + "\n" + detail.prefix(200)).utf8)
        let extra = end.map { part($0.x, f.width) << 16 | part($0.y, f.height) } ?? way
        let m = screen_message(type: UInt32(screen_show), v: (Int32(action), p.map { part($0.x, f.width) } ?? -1, p.map { part($0.y, f.height) } ?? -1, extra),
                               size: UInt32(text.count))
        let sent = text.withUnsafeBytes { screen_send(fd, m, $0.baseAddress, true) }
        guard sent else { throw VM.Failure("\(desktop.name)'s screen went away.") }
        guard state.withLock({ viewers }) != 0 else { return }
        usleep(action == screen_show_type || action == screen_show_key ? 150_000 : 350_000)
    }

    public func move(_ p: CGPoint) throws {
        try check(p)
        try show(screen_show_move, at: p)
        try go(p)
    }

    private func check(_ p: CGPoint) throws {
        let f = size
        guard (0...f.width).contains(p.x), (0...f.height).contains(p.y) else {
            throw VM.Failure("\(Int(p.x)),\(Int(p.y)) is off the screen, which is \(Int(f.width))×\(Int(f.height)) in its picture.")
        }
    }

    private func go(_ p: CGPoint, pause: UInt32 = 30_000) throws {
        try send(screen_move, Int(p.x / size.width * 32767), Int(p.y / size.height * 32767))
        usleep(pause)
    }

    /// Buttons: 0 left, 1 right, 2 middle. `holding` is keys held down meanwhile, as `ctrl+shift`.
    public func click(_ p: CGPoint, button: Int = 0, count: Int = 1, holding: String? = nil) throws {
        let held = try holding.map { try codes($0) } ?? []
        try check(p)
        let action = button == 1 ? screen_show_right : button == 2 ? screen_show_middle : count > 1 ? screen_show_double : screen_show_click
        try show(action, at: p, detail: holding ?? "")
        try go(p)
        for c in held { try send(screen_key, c, 1); usleep(pace) }
        for k in 0..<count {
            if k > 0 { usleep(60_000) }
            try send(screen_button, button, 1)
            try send(screen_button, button, 0)
        }
        for c in held.reversed() { try send(screen_key, c, 0); usleep(pace) }
    }

    public func drag(from a: CGPoint, to b: CGPoint) throws {
        try check(a)
        try check(b)
        try show(screen_show_drag, at: a, to: b)
        try go(a)
        try send(screen_button, 0, 1)
        // In steps, as a hand moves: some programs only start a drag once the pointer moved a little.
        for k in 1...20 {
            let t = CGFloat(k) / 20
            try go(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), pause: 15_000)
        }
        try send(screen_button, 0, 0)
    }

    /// In notches of a wheel; down and right are positive.
    public func scroll(at p: CGPoint, right: Int, down: Int) throws {
        try check(p)
        try show(screen_show_scroll, at: p, way: down < 0 ? 0 : down > 0 ? 1 : right < 0 ? 2 : 3)
        try go(p)
        try send(screen_scroll, right * 120, -down * 120)
    }

    /// `asAgent`: whoever watches is shown that an agent types, and their keyboard no longer reaches it.
    public func type(_ text: String, asAgent: Bool = true) throws {
        if let c = text.first(where: { LinuxKeys.typing($0) == nil }) { throw VM.Failure("can't type \(c.debugDescription): only what a US keyboard has.") }
        if asAgent { try show(screen_show_type, detail: text) }
        for c in text {
            let (code, shift) = LinuxKeys.typing(c)!
            try press(shift ? [42, code] : [code])
        }
    }

    /// What somebody pastes where nothing takes the clipboard. It's typed at 30 to 60 characters a second.
    public func paste(_ text: String) throws {
        guard text.count <= Self.longestPaste else {
            throw VM.Failure("That's \(text.count.formatted()) characters. Harbor types what you paste there, as nothing in the system takes your Mac's clipboard, and \(Self.longestPaste.formatted()) at most. Share a folder to give it more.")
        }
        try type(text, asAgent: false)
    }
    static let longestPaste = 2000

    /// Keys held together, as `ctrl+alt+t`.
    public func keys(_ combo: String) throws {
        let codes = try codes(combo)
        try show(screen_show_key, detail: combo)
        try press(codes)
    }

    private func codes(_ combo: String) throws -> [Int] {
        guard let codes = LinuxKeys.combo(combo) else { throw VM.Failure("don't know the keys \(combo). Like: ctrl+c, alt+tab, super, enter, f5.") }
        return codes
    }

    private func press(_ codes: [Int]) throws {
        // As apart as a fast typist's: Windows' driver loses a key, or the Shift held with it, that comes right after another.
        for (c, down) in codes.map({ ($0, 1) }) + codes.reversed().map({ ($0, 0) }) {
            try send(screen_key, c, down)
            usleep(pace)
        }
    }
}

/// Keys as Linux numbers them (input-event-codes.h), for a US layout.
public enum LinuxKeys {
    private static let keys: [Character: (Int, Bool)] = {
        var m: [Character: (Int, Bool)] = [" ": (57, false), "\n": (28, false), "\r\n": (28, false), "\t": (15, false), "\\": (43, false), "|": (43, true)]
        for (row, first) in [("1234567890-=", 2), ("qwertyuiop[]", 16), ("asdfghjkl;'`", 30), ("zxcvbnm,./", 44)] {
            for (k, c) in row.enumerated() { m[c] = (first + k, false) }
        }
        for (row, first) in [("!@#$%^&*()_+", 2), ("QWERTYUIOP{}", 16), ("ASDFGHJKL:\"~", 30), ("ZXCVBNM<>?", 44)] {
            for (k, c) in row.enumerated() { m[c] = (first + k, true) }
        }
        return m
    }()

    private static let named: [String: Int] = {
        var m = ["ctrl": 29, "control": 29, "shift": 42, "alt": 56, "option": 56, "altgr": 100, "super": 125, "meta": 125, "win": 125, "windows": 125,
                 "cmd": 125, "command": 125, "enter": 28, "return": 28, "tab": 15, "esc": 1, "escape": 1, "backspace": 14, "delete": 111, "del": 111,
                 "insert": 110, "space": 57, "up": 103, "down": 108, "left": 105, "right": 106, "home": 102, "end": 107, "pageup": 104,
                 "pagedown": 109, "capslock": 58, "printscreen": 99, "f11": 87, "f12": 88, "plus": 13, "minus": 12]
        for k in 1...10 { m["f\(k)"] = 58 + k }
        return m
    }()

    /// The key that types this character, and whether it takes Shift.
    public static func typing(_ c: Character) -> (code: Int, shift: Bool)? { keys[c].map { (code: $0.0, shift: $0.1) } }

    public static func combo(_ s: String) -> [Int]? {
        let parts = s.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var codes: [Int] = []
        for p in parts {
            guard let c = named[p] ?? (p.count == 1 ? typing(p.first!)?.code : nil) else { return nil }
            codes.append(c)
        }
        return codes
    }
}

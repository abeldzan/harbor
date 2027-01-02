import AppKit

/// Shares the clipboard with a desktop, both ways, as text and pictures: the Mac's side of the SPICE agent's protocol,
/// whose other side runs in Linux (spice-vdagent, or on Omarchy harbor-clipboard) or Windows (vm/windows/smooth.ps1). Each side says what it has,
/// and the other one asks for it. Only while the desktop has the keyboard, so Linux can't watch the Mac's clipboard.
@MainActor
final class DesktopClipboard {
    // From spice-protocol's vd_agent.h.
    private enum Message { static let clipboard: UInt32 = 4, capabilities: UInt32 = 6, grab: UInt32 = 7, request: UInt32 = 8, release: UInt32 = 9
        /// Harbor's own: from the program in Windows that scrolls (vm/windows/smooth.ps1), and to it.
        static let scroll: UInt32 = 100 }
    private enum Kind { static let none: UInt32 = 0, text: UInt32 = 1, png: UInt32 = 2 }
    private static let abilities: UInt32 = 1 << 5 | 1 << 6  // clipboard by demand, with selections

    private let board: NSPasteboard
    private let send: (Data) -> Void
    private(set) var connected = false
    /// Something in Windows scrolls by less than a wheel's notch.
    private(set) var scrolls = false
    /// The pasteboard's change count Linux knows about.
    private var seen = -1
    /// Linux was told that it can ask for the Mac's clipboard.
    private var offered = false
    /// What was asked from Linux and hasn't come yet, and what has.
    private var wanted: [UInt32] = [], got: [UInt32: Data] = [:]
    private var timer: Timer?

    var focused = false {
        didSet {
            guard focused != oldValue else { return }
            timer?.invalidate()
            // macOS doesn't tell when its clipboard changes.
            timer = focused ? Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.offer() } } : nil
            offer()
        }
    }

    init(board: NSPasteboard = .general, send: @escaping (Data) -> Void) {
        self.board = board
        self.send = send
    }

    /// A new connection: the agent announces itself again when it's asked to.
    func start() {
        connected = false
        scrolls = false
        message(Message.capabilities, [1, Self.abilities])
    }

    /// In 120ths of a wheel's notch.
    func scroll(_ right: Int, _ up: Int) {
        message(Message.scroll, [right, up].map { UInt32(bitPattern: Int32(clamping: $0)) })
    }

    func received(_ data: Data) {
        // Header: protocol, type, 8 bytes of nothing, size.
        guard data.count >= 20, Self.word(data, 0) == 1 else { return }
        let type = Self.word(data, 4), body = data.dropFirst(20)
        if type == Message.scroll { scrolls = true; return }
        let words = stride(from: 0, to: min(body.count / 4, 64) * 4, by: 4).map { Self.word(body, $0) }
        guard let first = words.first else { return }
        if type == Message.capabilities {
            connected = true
            seen = -1
            offered = false
            if first != 0 { message(Message.capabilities, [0, Self.abilities]) }
            return offer()
        }
        guard first & 0xFF == 0 else { return }  // not the clipboard, but the text that's selected
        switch type {
        case Message.grab where focused:
            got = [:]
            offered = false
            wanted = [Kind.text, Kind.png].filter(words.dropFirst().contains)
            for k in wanted { message(Message.request, [0, k]) }
        case Message.request where words.count > 1:
            let d = contents(words[1])
            message(Message.clipboard, [0, d == nil ? Kind.none : words[1]], d)
        case Message.clipboard where words.count > 1 && !wanted.isEmpty:
            // An answer without a type is for the first one that was asked.
            let k = words[1] == Kind.none ? wanted[0] : words[1]
            guard let at = wanted.firstIndex(of: k) else { return }
            if words[1] != Kind.none { got[k] = body.dropFirst(8) }
            wanted.remove(at: at)
            if wanted.isEmpty { take() }
        default: break
        }
    }

    /// Tells Linux what the Mac's clipboard has, if that's new.
    private func offer() {
        guard connected, focused, board.changeCount != seen else { return }
        seen = board.changeCount
        var kinds: [UInt32] = []
        if board.availableType(from: [.string]) != nil { kinds.append(Kind.text) }
        if board.availableType(from: [.png, .tiff]) != nil { kinds.append(Kind.png) }
        if !kinds.isEmpty { message(Message.grab, [0] + kinds) } else if offered { message(Message.release, [0]) }
        offered = !kinds.isEmpty
    }

    private func contents(_ kind: UInt32) -> Data? {
        guard offered, focused, board.changeCount == seen else { return nil }
        if kind == Kind.text { return board.string(forType: .string)?.data(using: .utf8) }
        guard kind == Kind.png else { return nil }
        return board.data(forType: .png) ?? board.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
    }

    private func take() {
        let text = got[Kind.text].flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
        let png = got[Kind.png].flatMap { $0.isEmpty ? nil : $0 }
        got = [:]
        guard text != nil || png != nil else { return }
        board.clearContents()
        if let text { board.setString(text, forType: .string) }
        if let png { board.setData(Data(png), forType: .png) }
        seen = board.changeCount
        offered = false
    }

    private func message(_ type: UInt32, _ words: [UInt32], _ more: Data? = nil) {
        let size = words.count * 4 + (more?.count ?? 0)
        guard size <= 64 << 20 else { return message(type, [0, Kind.none]) }
        var d = Data()
        for w in [1, type, 0, 0, UInt32(size)] + words { withUnsafeBytes(of: w.littleEndian) { d.append(contentsOf: $0) } }
        if let more { d.append(more) }
        send(d)
    }

    private static func word(_ d: Data, _ at: Int) -> UInt32 {
        d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
    }
}

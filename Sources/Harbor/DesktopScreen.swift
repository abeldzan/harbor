import AppKit
import Carbon.HIToolbox
import HarborCore
import HarborScreen
import SwiftUI

/// A Linux desktop's screen: shows it, and sends it the keyboard, the mouse and its size. Linux's screen is as large as
/// the view, pixel for pixel.
struct DesktopScreen: NSViewRepresentable {
    let desktop: Desktop
    /// Keyboard shortcuts macOS would take, such as ⌘Space and ⌘Tab, go to Linux too.
    var allShortcuts = false
    /// Whether this Mac's mouse and keyboard reach it; without them, it's only watched.
    var controlling = true
    /// An AI agent is about to act on it.
    var onAgent: () -> Void = {}
    /// Text is pasted, and nothing in the system takes the clipboard, as on a text console.
    var onPaste: (String) -> Void = { _ in }
    var onGone: () -> Void = {}
    /// When the screen is put in a window.
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context: Context) -> DesktopScreenView { DesktopScreenView(desktop) }
    func updateNSView(_ view: DesktopScreenView, context: Context) {
        view.allShortcuts = allShortcuts
        view.controlling = controlling
        view.onAgent = onAgent
        view.onPaste = onPaste
        view.onGone = onGone
        view.onWindow = onWindow
        view.isHidden = !context.environment.isOpenPage
    }
    static func dismantleNSView(_ view: DesktopScreenView, coordinator: ()) { view.disconnect() }
}

final class DesktopScreenView: NSView {
    private let desktop: Desktop
    private let picture = CALayer()
    private let agent = AgentPointer()
    private var link: DesktopLink?
    private var clipboard: DesktopClipboard?
    /// Linux's pointer, or nil while it hides it. Omarchy's is part of its picture: Hyprland doesn't use a virtual machine's.
    private var pointer: NSCursor?
    private static let noPointer = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    /// Linux's screen, in pixels.
    private var screen = CGSize.zero
    private var held: Set<Int> = []
    /// Windows hides the pointer while it moves a window, and draws one itself: no program holds it.
    private var dragging = false
    private var resize: DispatchWorkItem?
    private var scrolled = CGPoint.zero
    private var hotKeys: UnsafeMutableRawPointer?
    var onGone: () -> Void = {}
    var onWindow: (NSWindow) -> Void = { _ in }
    var onAgent: () -> Void = {}
    var onPaste: (String) -> Void = { _ in }
    var allShortcuts = false { didSet { takeShortcuts() } }
    /// Off, the Mac's mouse and keyboard pass over it, and what they held goes up.
    var controlling = true {
        didSet {
            guard controlling != oldValue else { return }
            if !controlling {
                releaseKeys()
                for b in buttons { link?.send(screen_button, b, 0) }
                buttons = []
            }
            window?.invalidateCursorRects(for: self)
        }
    }
    private var buttons: Set<Int> = []

    init(_ desktop: Desktop) {
        self.desktop = desktop
        pointer = desktop.system == "omarchy" ? nil : .arrow
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.masksToBounds = true
        picture.contentsGravity = .resize
        picture.isOpaque = true
        layer?.addSublayer(picture)
        layer?.addSublayer(agent.layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("\(desktop.name)'s screen")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Connection

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return disconnect() }
        for n in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: n, object: window)
        }
        window.makeFirstResponder(self)
        windowChanged()
        onWindow(window)
    }

    /// Nothing is copied for a window that can't be seen, or while another tab is open.
    @objc private func windowChanged() {
        if window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor { connect() } else { disconnect() }
        focus()
    }

    /// Its last picture stays until the next one comes.
    override func viewDidHide() {
        super.viewDidHide()
        windowChanged()
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        window?.makeFirstResponder(self)
        windowChanged()
    }

    private func connect() {
        guard link == nil else { return }
        let link = DesktopLink(name: desktop.name, path: Desktops.screenSocket(desktop), layer: picture)
        let clipboard = DesktopClipboard { [weak link] in link?.send(screen_agent, payload: $0) }
        link.onConnect = { [weak self] in
            self?.held = []
            self?.fit()
            clipboard.start()
        }
        link.onPointer = { [weak self] in
            guard let self else { return }
            pointer = $0
            window?.invalidateCursorRects(for: self)
        }
        link.onAgent = { clipboard.received($0) }
        link.onShow = { [weak self] m, words in
            guard let self else { return }
            if controlling { onAgent() }  // the person's mouse would get in its way
            agent.show(m, words, picture: pictureFrame, flipped: layer?.isGeometryFlipped ?? true)
        }
        link.onSize = { [weak self, weak link] in
            guard let self, link != nil, link === self.link else { return }
            if let size = $0 { screen = size; place() } else { onGone() }
        }
        self.link = link
        self.clipboard = clipboard
        link.open()
        focus()
    }

    func disconnect() {
        releaseKeys()
        clipboard?.focused = false
        link?.close()
        link = nil
        clipboard = nil
        takeShortcuts()
    }

    // MARK: Size

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        place()
        resize?.cancel()
        // Once the drag stops: a new size makes Linux lay out everything again.
        let work = DispatchWorkItem { [weak self] in self?.fit() }
        resize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fit()
    }

    private func fit() {
        let z = convertToBacking(bounds.size), longest = max(z.width, z.height)
        guard z.width >= 320, z.height >= 200 else { return }
        let f = min(1, CGFloat(screen_width_max) / longest)
        link?.send(screen_size, Int(z.width * f) & ~7, Int(z.height * f) & ~1)
    }

    /// Where the picture is: all of the view, or while Linux has another size the largest rectangle of its shape.
    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = pictureFrame
        CATransaction.commit()
        agent.place(in: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    private var pictureFrame: CGRect {
        let z = convertToBacking(bounds.size)
        // The size is rounded to what screens have: that's stretched over the last pixels.
        guard screen.width > 0, bounds.width > 0, abs(screen.width / screen.height - z.width / z.height) > 0.02 else { return bounds }
        let f = min(bounds.width / screen.width, bounds.height / screen.height)
        let w = screen.width * f, h = screen.height * f
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    // MARK: Focus

    private var hasFocus: Bool { window?.isKeyWindow == true && window?.firstResponder === self && link != nil }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { self.focus() }  // the window says so only afterwards
        return true
    }
    override func resignFirstResponder() -> Bool {
        DispatchQueue.main.async { self.focus() }
        return true
    }

    private func focus() {
        clipboard?.focused = hasFocus
        if !hasFocus { releaseKeys() }
        takeShortcuts()
    }

    /// macOS gives up its own shortcuts only to programs allowed under Accessibility.
    private func takeShortcuts() {
        let want = allShortcuts && hasFocus
        if want, hotKeys == nil { hotKeys = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled)) }
        if !want, let h = hotKeys { PopSymbolicHotKeyMode(h); hotKeys = nil }
    }

    // MARK: Keyboard

    private func key(_ code: Int, _ down: Bool) {
        guard code != 0, held.contains(code) != down, controlling || !down else { return }
        if down { held.insert(code) } else { held.remove(code) }
        link?.send(screen_key, code, down ? 1 : 0)
    }

    private func releaseKeys() {
        guard !held.isEmpty else { return }
        held = []
        link?.send(screen_release)
    }

    override func keyDown(with e: NSEvent) { if !e.isARepeat { key(DesktopKeys.linux(e.keyCode), true) } }  // Linux repeats keys itself
    override func keyUp(with e: NSEvent) { key(DesktopKeys.linux(e.keyCode), false) }

    /// ⌘ shortcuts go to Linux before the menus see them, except the one that leaves full screen.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, window?.firstResponder === self, controlling else { return false }
        if e.modifierFlags.contains([.command, .control]), e.keyCode == UInt16(kVK_ANSI_F) { return false }
        if e.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, e.characters == "v", clipboard?.connected == false,
           let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            releaseKeys()  // it has ⌘ down, which would make shortcuts of what's typed
            if !e.isARepeat { onPaste(text) }
            return true
        }
        keyDown(with: e)
        return true
    }

    override func flagsChanged(with e: NSEvent) {
        // Caps Lock: one event for each change of its light.
        if e.keyCode == UInt16(kVK_CapsLock) { for down in [true, false] { key(58, down) }; return }
        guard let bit = DesktopKeys.modifiers[e.keyCode] else { return }
        let down = e.modifierFlags.rawValue & bit != 0
        key(DesktopKeys.linux(e.keyCode), down)
        // macOS doesn't say when a key that was pressed with ⌘ goes up.
        if !down, e.keyCode == UInt16(kVK_Command) || e.keyCode == UInt16(kVK_RightCommand) { releaseKeys() }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: controlling ? pointer ?? Self.noPointer : .arrow) }

    private func move(_ e: NSEvent) {
        guard controlling else { return }
        let p = convert(e.locationInWindow, from: nil), f = pictureFrame
        guard f.width > 0, f.height > 0 else { return }
        // A program that holds the pointer, as Blender does while a drag turns its view, hides it and only hears how far the
        // mouse went. If it's just hidden, the place that follows is where it ends up.
        // shortcut: it moves no further once the mouse leaves the view without a button down, hold the Mac's pointer when games need it
        if pointer == nil, !dragging, e.deltaX != 0 || e.deltaY != 0 { link?.send(screen_nudge, Int(e.deltaX.rounded()), Int(e.deltaY.rounded())) }
        func part(_ v: CGFloat) -> Int { Int(min(max(v, 0), 1) * 32767) }
        link?.send(screen_move, part((p.x - f.minX) / f.width), part((p.y - f.minY) / f.height))
    }
    private func button(_ e: NSEvent, _ n: Int, _ down: Bool) {
        if down { window?.makeFirstResponder(self) }
        guard controlling || !down && buttons.contains(n) else { return }
        if down { buttons.insert(n) } else { buttons.remove(n) }
        move(e)
        // shortcut: a Windows program that takes the pointer only once a button is down hears no distances, until one needs them
        dragging = down && desktop.isWindows && (dragging || pointer != nil)
        link?.send(screen_button, n, down ? 1 : 0)
    }

    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) { button(e, 0, true) }
    override func mouseUp(with e: NSEvent) { button(e, 0, false) }
    override func rightMouseDown(with e: NSEvent) { button(e, 1, true) }
    override func rightMouseUp(with e: NSEvent) { button(e, 1, false) }
    override func otherMouseDown(with e: NSEvent) { button(e, e.buttonNumber, true) }
    override func otherMouseUp(with e: NSEvent) { button(e, e.buttonNumber, false) }

    override func scrollWheel(with e: NSEvent) {
        guard controlling else { return }
        // In 120ths of a wheel's notch; what's left of one is kept for the next event, so slow scrolling isn't lost.
        let f: CGFloat = e.hasPreciseScrollingDeltas ? 4 : 120
        var dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        // With Shift, macOS turns a wheel sideways. Linux's programs do that themselves, if that's what they use Shift for.
        if !e.hasPreciseScrollingDeltas, dy == 0, e.modifierFlags.contains(.shift) { swap(&dx, &dy) }
        scrolled.x -= dx * f
        scrolled.y += dy * f
        let x = scrolled.x.rounded(.towardZero), y = scrolled.y.rounded(.towardZero)
        guard x != 0 || y != 0 else { return }
        scrolled.x -= x
        scrolled.y -= y
        // Windows' driver only knows whole notches.
        if let clipboard, clipboard.scrolls { clipboard.scroll(Int(x), Int(y)) } else { link?.send(screen_scroll, Int(x), Int(y)) }
    }
}

/// The Mac's keys as Linux numbers them (input-event-codes.h): by place on the keyboard, so Linux's own layout applies.
enum DesktopKeys {
    static func linux(_ code: UInt16) -> Int { Int(table[Int(code & 127)]) }

    private static let table: [UInt8] = [
        30, 31, 32, 33, 35, 34, 44, 45, 46, 47, 86, 48, 16, 17, 18, 19,
        21, 20, 2, 3, 4, 5, 7, 6, 13, 10, 8, 12, 9, 11, 27, 24,
        22, 26, 23, 25, 28, 38, 36, 40, 37, 39, 43, 51, 53, 49, 50, 52,
        15, 57, 41, 14, 0, 1, 126, 125, 42, 58, 56, 29, 54, 100, 97, 0,
        0, 83, 0, 55, 0, 78, 0, 69, 0, 0, 0, 98, 96, 0, 74, 0,
        0, 117, 82, 79, 80, 81, 75, 76, 77, 71, 0, 72, 73, 0, 0, 0,
        63, 64, 65, 61, 66, 67, 0, 87, 0, 99, 0, 70, 0, 68, 0, 88,
        0, 119, 110, 102, 104, 111, 62, 107, 60, 109, 59, 105, 106, 108, 103, 0,
    ]

    /// Each side of a modifier has a bit of its own, in the low half of an event's flags.
    static let modifiers: [UInt16: UInt] = [
        54: UInt(NX_DEVICERCMDKEYMASK), 55: UInt(NX_DEVICELCMDKEYMASK), 56: UInt(NX_DEVICELSHIFTKEYMASK), 60: UInt(NX_DEVICERSHIFTKEYMASK),
        58: UInt(NX_DEVICELALTKEYMASK), 61: UInt(NX_DEVICERALTKEYMASK), 59: UInt(NX_DEVICELCTLKEYMASK), 62: UInt(NX_DEVICERCTLKEYMASK),
    ]
}

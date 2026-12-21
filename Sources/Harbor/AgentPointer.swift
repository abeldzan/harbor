import AppKit
import HarborScreen
import QuartzCore

/// An AI agent's pointer over a desktop's screen, for the person watching: it glides to where the agent acts a moment
/// before it does, marks each click, and says what the agent is doing. The agent's hb says so first (screen_show).
@MainActor
final class AgentPointer {
    /// Goes over the picture; it takes no events, so the person's own mouse works as before.
    let layer = CALayer()
    private let marker = CALayer()  // the pointer and its caption, which move together
    private let arrow = CAShapeLayer()
    private let caption = Pill(size: 12, weight: .medium, background: NSColor.black.withAlphaComponent(0.78))
    private let badge = Pill(size: 11, weight: .semibold, background: AgentPointer.color)
    private var at: CGPoint?
    private var idle: DispatchWorkItem?
    private var badgeGone: DispatchWorkItem?
    private var shown = false

    static let color = NSColor.systemPurple
    private static let ease = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)

    init() {
        layer.zPosition = 10
        layer.opacity = 0
        arrow.path = Self.arrowPath
        arrow.fillColor = Self.color.cgColor
        arrow.strokeColor = NSColor.white.cgColor
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        arrow.shadowOpacity = 0.35
        arrow.shadowRadius = 3
        arrow.shadowOffset = CGSize(width: 0, height: 1.5)
        marker.addSublayer(arrow)
        marker.addSublayer(caption)
        marker.addSublayer(badge)
        caption.opacity = 0
        caption.position = CGPoint(x: -4, y: 28)
        badge.opacity = 0
        layer.addSublayer(marker)
    }

    /// The tip at (0, 0), pointing up and to the left as the Mac's does; in a top-down layer.
    private static let arrowPath: CGPath = {
        let p = CGMutablePath()
        p.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 19), CGPoint(x: 4.6, y: 14.8), CGPoint(x: 7.8, y: 21.6),
                             CGPoint(x: 10.8, y: 20.3), CGPoint(x: 7.7, y: 13.6), CGPoint(x: 13.6, y: 13.6)])
        p.closeSubpath()
        return p
    }()

    /// Where the picture is, in the view, and the scale of its pixels.
    func place(in bounds: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        for l in [caption.text, badge.text] { l.contentsScale = scale }
        arrow.contentsScale = scale
        CATransaction.commit()
    }

    /// One screen_show message. `picture` is where Linux's screen is drawn in the view.
    func show(_ m: screen_message, _ payload: Data?, picture: CGRect, flipped: Bool) {
        guard picture.width > 0 else { return }
        let lines = String(decoding: payload ?? Data(), as: UTF8.self).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let intent = lines.first.map(String.init) ?? "", detail = lines.count > 1 ? String(lines[1]) : ""
        func spot(_ x: Int32, _ y: Int32) -> CGPoint {
            let fy = CGFloat(y) / 32767
            return CGPoint(x: picture.minX + CGFloat(x) / 32767 * picture.width,
                           y: flipped ? picture.minY + fy * picture.height : picture.maxY - fy * picture.height)
        }
        let action = Int(m.v.0)
        let target = m.v.1 >= 0 ? spot(m.v.1, m.v.2) : at ?? CGPoint(x: picture.midX, y: picture.midY)
        let travel = glide(to: target)

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.2)
        caption.say(intent)
        caption.opacity = intent.isEmpty ? 0 : 1
        arrange()
        CATransaction.commit()
        if !intent.isEmpty { NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                                  userInfo: [.announcement: intent, .priority: NSAccessibilityPriorityLevel.medium.rawValue]) }

        let held = detail.isEmpty ? "" : "\(detail)+"
        switch action {
        case screen_show_click:
            if !held.isEmpty { pop("\(held)click", after: travel) }
            click(at: target, after: travel, color: Self.color)
        case screen_show_double:
            pop("\(held)double-click", after: travel)
            click(at: target, after: travel, color: Self.color)
            click(at: target, after: travel + 0.16, color: Self.color)
        case screen_show_right:
            pop("\(held)right-click", after: travel)
            click(at: target, after: travel, color: .systemOrange, square: true)
        case screen_show_middle:
            pop("\(held)middle-click", after: travel)
            click(at: target, after: travel, color: .systemTeal)
        case screen_show_drag:
            let end = spot(m.v.3 >> 16, m.v.3 & 0xffff)
            pop("drag", after: travel)
            drag(from: target, to: end, after: travel)
        case screen_show_scroll:
            let way = Int(m.v.3)
            pop("scroll \(["↑", "↓", "←", "→"][max(0, min(3, way))])", after: travel)
            nudge(way, after: travel)
        case screen_show_type:
            pop("typing “\(detail.count > 32 ? detail.prefix(32) + "…" : detail)”", after: 0, hold: 2.5)
        case screen_show_key:
            pop(detail, after: 0, hold: 2)
        default: break
        }

        // Gone a while after the agent stops, back where it was when it carries on.
        idle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fade(in: false) }
        idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Moves the pointer, and returns how long that takes.
    private func glide(to p: CGPoint) -> Double {
        defer { at = p }
        guard shown, let from = at, !still else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            marker.position = p
            CATransaction.commit()
            fade(in: true)
            return shown ? 0 : 0.2
        }
        let distance = hypot(p.x - from.x, p.y - from.y)
        let time = min(0.3, max(0.15, 0.12 + Double(distance) / 2500))  // hb waits 0.35 s
        let a = CABasicAnimation(keyPath: "position")
        a.fromValue = marker.presentation()?.position ?? from
        a.toValue = p
        a.duration = time
        a.timingFunction = Self.ease
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marker.position = p
        CATransaction.commit()
        marker.add(a, forKey: "glide")
        return time
    }

    private func fade(in on: Bool) {
        shown = on
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = layer.presentation()?.opacity ?? layer.opacity
        a.toValue = on ? 1 : 0
        a.duration = on ? 0.2 : 0.6
        layer.opacity = on ? 1 : 0
        layer.add(a, forKey: "fade")
        if on {
            let s = CABasicAnimation(keyPath: "transform.scale")
            s.fromValue = 0.6
            s.toValue = 1
            s.duration = 0.25
            s.timingFunction = Self.ease
            arrow.add(s, forKey: "appear")
        }
    }

    /// The pointer presses down, and a ring spreads from its tip.
    private func click(at p: CGPoint, after delay: Double, color: NSColor, square: Bool = false) {
        let now = CACurrentMediaTime() + delay
        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1, 0.8, 1]
        press.keyTimes = [0, 0.35, 1]
        press.duration = 0.22
        press.beginTime = now
        arrow.add(press, forKey: nil)

        let ring = CAShapeLayer(), r: CGFloat = 18
        let box = CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)
        ring.path = square ? CGPath(roundedRect: box, cornerWidth: 7, cornerHeight: 7, transform: nil) : CGPath(ellipseIn: box, transform: nil)
        ring.position = p
        ring.fillColor = color.withAlphaComponent(0.3).cgColor
        ring.strokeColor = color.cgColor
        ring.lineWidth = 3
        // A white edge, so it stands out on any picture.
        ring.shadowColor = NSColor.white.cgColor
        ring.shadowOpacity = 1
        ring.shadowRadius = 1.5
        ring.shadowOffset = .zero
        ring.opacity = 0
        layer.insertSublayer(ring, below: marker)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.25
        grow.toValue = still ? 1 : 1.5
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.95, 0.8, 0]
        fade.keyTimes = [0, 0.4, 1]
        let both = CAAnimationGroup()
        both.animations = [grow, fade]
        both.duration = 0.55
        both.beginTime = now
        both.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(both, forKey: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.6) { ring.removeFromSuperlayer() }
    }

    /// Held down from one place to the other, in the time hb's drag takes, leaving a line that fades.
    private func drag(from a: CGPoint, to b: CGPoint, after delay: Double) {
        at = b
        let time = 0.32
        // Once the pointer is there: an animation of its place waiting meanwhile would stop the glide.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            let path = CGMutablePath()
            path.move(to: a)
            path.addLine(to: b)
            let line = CAShapeLayer()
            line.path = path
            line.strokeColor = Self.color.withAlphaComponent(0.7).cgColor
            line.lineWidth = 3
            line.lineCap = .round
            line.lineDashPattern = [6, 6]
            line.fillColor = nil
            layer.insertSublayer(line, below: marker)
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = time
            line.add(draw, forKey: nil)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.5
            fade.beginTime = CACurrentMediaTime() + time + 0.3
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            line.add(fade, forKey: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + time + 0.9) { line.removeFromSuperlayer() }

            let held = CABasicAnimation(keyPath: "transform.scale")
            held.fromValue = 0.85
            held.toValue = 0.85
            held.duration = time
            arrow.add(held, forKey: nil)
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = a
            move.toValue = b
            move.duration = time
            move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            marker.position = b
            CATransaction.commit()
            marker.add(move, forKey: "glide")
            click(at: b, after: time, color: Self.color)
        }
    }

    /// Bobs the pointer the way the page goes.
    private func nudge(_ way: Int, after delay: Double) {
        guard !still else { return }
        let d: CGFloat = 7, key = way < 2 ? "transform.translation.y" : "transform.translation.x"
        let sign: CGFloat = way == 0 || way == 2 ? -1 : 1
        let bob = CAKeyframeAnimation(keyPath: key)
        bob.values = [0, sign * d, 0, sign * d, 0]
        bob.duration = 0.5
        bob.beginTime = CACurrentMediaTime() + delay
        arrow.add(bob, forKey: nil)
    }

    /// The caption under the pointer and the badge at its right, unless that's off the screen: then above it, and at its left.
    private func arrange() {
        guard let p = at else { return }
        let room = layer.bounds, c = caption.bounds.size, b = badge.bounds.size
        let below = p.y + 28 + c.height <= room.maxY
        caption.position = CGPoint(x: min(-4, room.maxX - 6 - p.x - c.width), y: below ? 28 : -c.height - 8)
        let right = p.x + 16 + b.width <= room.maxX - 4
        let y: CGFloat = p.y - 6 < room.minY + 4 ? (below ? 4 : 24)  // at the top: lower
            : p.y + b.height - 2 > room.maxY ? (caption.opacity > 0 ? -c.height - b.height - 14 : -b.height - 6)  // at the bottom: above
            : -6
        badge.position = CGPoint(x: right ? 16 : -b.width - 6, y: y)
    }

    /// The badge beside the pointer: what kind of action, for a moment.
    private func pop(_ text: String, after delay: Double, hold: Double = 1.4) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            badge.say(text)
            arrange()
            CATransaction.commit()
            badge.opacity = 1
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = 0.5
            spring.toValue = 1
            spring.damping = 14
            spring.stiffness = 260
            spring.duration = spring.settlingDuration
            badge.add(spring, forKey: "pop")
            badgeGone?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.badge.opacity = 0 }
            badgeGone = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: work)
        }
    }
}

/// Words on a rounded background, as wide as they are.
private final class Pill: CALayer {
    let text = CATextLayer()
    private let font: NSFont

    init(size: CGFloat, weight: NSFont.Weight, background: NSColor) {
        font = .systemFont(ofSize: size, weight: weight)
        super.init()
        backgroundColor = background.cgColor
        cornerCurve = .continuous
        shadowOpacity = 0.25
        shadowRadius = 4
        shadowOffset = CGSize(width: 0, height: 1)
        anchorPoint = .zero
        text.font = font
        text.fontSize = size
        text.foregroundColor = NSColor.white.cgColor
        text.truncationMode = .end
        addSublayer(text)
    }
    override init(layer: Any) {
        font = (layer as? Pill)?.font ?? .systemFont(ofSize: 12)
        super.init(layer: layer)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Sets the words, and the width that fits them.
    func say(_ words: String) {
        guard text.string as? String != words else { return }
        let w = min(360, ceil((words as NSString).size(withAttributes: [.font: font]).width)), h = ceil(font.ascender - font.descender)
        text.string = words
        text.frame = CGRect(x: 9, y: 4, width: w, height: h)
        bounds = CGRect(x: 0, y: 0, width: w + 18, height: h + 8)
        cornerRadius = (h + 8) / 2
    }
}

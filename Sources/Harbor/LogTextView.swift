import AppKit
import SwiftUI

/// The log pane: AppKit's NSTextView in a scroll view. It handles tens of thousands of lines, selection across
/// lines, and the system Find bar (⌘F); lines don't wrap and the pane scrolls sideways, like a terminal.
struct LogTextView: NSViewRepresentable {
    let lines: [LogLine]
    let showTimes: Bool
    /// Keeps the newest line in view. Scrolling up to read turns it off, and scrolling back to the end turns it on.
    @Binding var follow: Bool
    /// Bumped when the visible set changes in a way other than appending (filter, clear, timestamp toggle).
    let generation: Int
    var font: NSFont = FontPrefs.font(FontPrefs.systemMono, FontPrefs.defaultLogsSize)
    var lineSpacing: CGFloat = FontPrefs.defaultLineSpacing

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        text.textContainerInset = NSSize(width: 10, height: 10)
        // No wrapping: long lines scroll horizontally.
        text.isHorizontallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // The first is posted for wheels and trackpads only; the second for keys and Find too, and for this view's own scrolling.
        let c = context.coordinator
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.scrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        c.scroll = scroll
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let text = scroll.documentView as! NSTextView
        let storage = text.textStorage!
        let c = context.coordinator
        c.follow = $follow
        guard context.environment.isOpenPage else { return }  // it catches up once it's open again
        var reading: Int?
        let resumed = follow && !c.followed
        c.followed = follow
        c.updating = true
        defer {
            c.updating = false
            c.y = scroll.contentView.bounds.minY
        }
        let style = "\(font.fontName)|\(font.pointSize)|\(lineSpacing)"
        if c.generation != generation || lines.count < c.rendered || c.style != style {
            c.style = style
            // The line at the top, for someone reading: the text is made anew, and lines may have come or gone before it.
            if !follow, c.rendered > 0 {
                let at = text.characterIndexForInsertion(at: NSPoint(x: text.textContainerInset.width, y: scroll.contentView.bounds.minY + text.textContainerInset.height))
                let row = (text.string as NSString).substring(to: at).utf8.count { $0 == 10 }
                if c.ids.indices.contains(row) { reading = c.ids[row] }
            }
            storage.setAttributedString(NSAttributedString())
            c.rendered = 0
            c.ids = []
            c.generation = generation
        }
        guard lines.count > c.rendered else {
            if resumed { text.scrollToEndOfDocument(nil) }
            return
        }
        let chunk = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        for line in lines[c.rendered...] { chunk.append(Self.render(line, showTimes: showTimes, font: font)) }
        chunk.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: chunk.length))
        storage.append(chunk)
        c.ids += lines[c.rendered...].map(\.id)
        c.rendered = lines.count
        if follow {
            text.scrollToEndOfDocument(nil)
        } else if let reading {
            // Its line, or the first one left when it's gone. Up from the end, so that it lands at the top.
            let row = lines.firstIndex { $0.id == reading } ?? 0
            let start = lines[..<row].reduce(0) { $0 + Self.render($1, showTimes: showTimes, font: font).length }
            text.scrollToEndOfDocument(nil)
            text.scrollRangeToVisible(NSRange(location: start, length: 0))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(follow: $follow) }

    @MainActor final class Coordinator: NSObject {
        var follow: Binding<Bool>
        var followed = false
        weak var scroll: NSScrollView?
        /// Where the text was scrolled to, and whether this view is what moves it now.
        var y: CGFloat = 0
        var updating = false
        var ids: [Int] = []
        var rendered = 0
        var generation = -1
        var style = ""
        init(follow: Binding<Bool>) { self.follow = follow }

        @objc func moved() { if NSApp.currentEvent?.type == .keyDown { scrolled() } }

        @objc func scrolled() {
            guard !updating, let scroll, scroll.contentView.bounds.minY != y else { return }
            let bounds = scroll.contentView.bounds, up = bounds.minY < y, end = scroll.documentView?.frame.height ?? 0
            y = bounds.minY
            // Any move up pauses, however small: on a busy log the next line would undo it. Coming back needn't be exact.
            let atEnd = bounds.maxY >= end - (up ? 1 : 40)
            // Set before the binding, so that following again doesn't jump: it's already at the end.
            if follow.wrappedValue != atEnd { followed = atEnd; follow.wrappedValue = atEnd }
        }
    }

    /// The first level word in a line: ERROR, WARNING, INFO, and friends, as whole words.
    nonisolated(unsafe) static let level = try! NSRegularExpression(pattern: #"\b(ERROR|ERR|FATAL|PANIC|WARNING|WARN|INFO|DEBUG|TRACE)\b"#)

    nonisolated(unsafe) static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d HH:mm:ss.SSS"
        return f
    }()

    /// Timestamp in secondary text and the level word colored. stderr isn't colored: most programs log there, not only errors.
    static func render(_ line: LogLine, showTimes: Bool, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if showTimes, let t = line.time {
            out.append(NSAttributedString(string: stamp.string(from: t) + "  ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        if let source = line.source {
            out.append(NSAttributedString(string: source + "  ", attributes: [.font: font, .foregroundColor: sourceColor(source)]))
        }
        let body = NSMutableAttributedString(string: line.text + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let ns = line.text as NSString
        let all = NSRange(location: 0, length: ns.length)
        let trimmed = line.text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            // Structured logs: keys stand out, and a lowercase "level" value is colored like a level word.
            for m in jsonKey.matches(in: line.text, range: all) {
                body.addAttribute(.foregroundColor, value: NSColor.systemTeal, range: m.range(at: 1))
            }
            if let m = jsonLevel.firstMatch(in: line.text, range: all) {
                body.addAttribute(.foregroundColor, value: levelColor(ns.substring(with: m.range(at: 1)).uppercased()), range: m.range(at: 1))
            }
        } else if let m = level.firstMatch(in: line.text, range: all) {
            body.addAttribute(.foregroundColor, value: levelColor(ns.substring(with: m.range).uppercased()), range: m.range)
        }
        out.append(body)
        return out
    }

    static func levelColor(_ word: String) -> NSColor {
        word.hasPrefix("ERR") || word == "FATAL" || word == "PANIC" ? .systemRed
            : word.hasPrefix("WARN") ? .systemOrange : word == "INFO" ? .systemGreen : word == "DEBUG" ? .systemBlue : .systemGray
    }

    /// The same service always gets the same color, as `docker compose logs` does.
    static func sourceColor(_ source: String) -> NSColor {
        let palette: [NSColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemIndigo, .systemBrown, .systemMint]
        return palette[Int(source.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } % UInt32(palette.count))]
    }

    nonisolated(unsafe) static let jsonKey = try! NSRegularExpression(pattern: #"("(?:[^"\\]|\\.)*")\s*:"#)
    nonisolated(unsafe) static let jsonLevel = try! NSRegularExpression(
        pattern: #""(?:level|severity|lvl)"\s*:\s*"(error|err|fatal|panic|warning|warn|info|debug|trace)""#, options: .caseInsensitive)
}

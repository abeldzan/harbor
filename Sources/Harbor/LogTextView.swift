import AppKit
import SwiftUI

/// The log pane: AppKit's NSTextView in a scroll view. It handles tens of thousands of lines, selection across
/// lines, and the system Find bar (⌘F); lines don't wrap and the pane scrolls sideways, like a terminal.
struct LogTextView: NSViewRepresentable {
    let lines: [LogLine]
    let showTimes: Bool
    let follow: Bool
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
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let text = scroll.documentView as! NSTextView
        let storage = text.textStorage!
        let c = context.coordinator
        let style = "\(font.fontName)|\(font.pointSize)|\(lineSpacing)"
        if c.generation != generation || lines.count < c.rendered || c.style != style {
            c.style = style
            storage.setAttributedString(NSAttributedString())
            c.rendered = 0
            c.generation = generation
        }
        guard lines.count > c.rendered else { return }
        let atBottom = scroll.contentView.bounds.maxY >= (scroll.documentView?.frame.height ?? 0) - 40
        let chunk = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        for line in lines[c.rendered...] { chunk.append(Self.render(line, showTimes: showTimes, font: font)) }
        chunk.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: chunk.length))
        storage.append(chunk)
        c.rendered = lines.count
        if follow || atBottom { text.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var rendered = 0
        var generation = -1
        var style = ""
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

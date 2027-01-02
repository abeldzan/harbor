import AppKit
import SwiftUI

/// User-chosen fonts for the Logs and Terminal panes (Settings → Appearance).
enum FontPrefs {
    static let systemMono = "SF Mono"

    enum Key {
        static let logsFamily = "logs.fontFamily", logsSize = "logs.fontSize", logsSpacing = "logs.lineSpacing"
        static let terminalFamily = "terminal.fontFamily", terminalSize = "terminal.fontSize"
    }

    static let defaultLogsSize = 12.0, defaultTerminalSize = 13.0, defaultLineSpacing = 3.0

    /// The family at a size; "SF Mono" (or anything missing) means the system monospaced font.
    static func font(_ family: String, _ size: Double) -> NSFont {
        if family != systemMono, let f = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) { return f }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Installed fixed-pitch families, system monospaced first.
    static let monospacedFamilies: [String] = {
        // Asked of Core Text, which knows without loading every font: that took half a second.
        let traits = [kCTFontTraitsAttribute: [kCTFontSymbolicTrait: CTFontSymbolicTraits.traitMonoSpace.rawValue]]
        let found = CTFontDescriptorCreateMatchingFontDescriptors(CTFontDescriptorCreateWithAttributes(traits as CFDictionary), nil) as? [CTFontDescriptor] ?? []
        let mono = Set(found.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String }).filter { !$0.hasPrefix(".") }
        return [systemMono] + mono.filter { $0 != systemMono }.sorted()
    }()
}

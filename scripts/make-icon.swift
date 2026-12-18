// Draws Harbor's app icon at 1024px: macOS icon grid (824pt body, continuous corners), teal-to-deep-sea gradient, ferry glyph.
import AppKit
let size: CGFloat = 1024, body: CGFloat = 824, inset = (size - body) / 2
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: inset, y: inset + 10, width: body, height: body)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.shadowBlurRadius = 24
NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor.black.setFill()
path.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.80, blue: 0.86, alpha: 1), NSColor(srgbRed: 0.03, green: 0.36, blue: 0.58, alpha: 1)])!
    .draw(in: path, angle: -90)
let config = NSImage.SymbolConfiguration(pointSize: 430, weight: .semibold).applying(.init(paletteColors: [.white]))
if let glyph = NSImage(systemSymbolName: "ferry.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
    let g = glyph.size
    glyph.draw(in: NSRect(x: (size - g.width) / 2, y: (size - g.height) / 2 + 6, width: g.width, height: g.height))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

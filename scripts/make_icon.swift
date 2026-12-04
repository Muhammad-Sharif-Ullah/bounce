// Renders the menu bar symbol (SF Symbol "phone.fill") as the app icon.
// Usage: swift scripts/make_icon.swift <out.iconset>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (base, scales) in [(16,[1,2]),(32,[1,2]),(128,[1,2]),(256,[1,2]),(512,[1,2])] {
  for s in scales {
    let px = base * s
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = CGFloat(px), inset = size * 0.1, rect = NSRect(x: inset, y: inset, width: size - 2*inset, height: size - 2*inset)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(starting: NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1), ending: NSColor(red: 0.10, green: 0.60, blue: 0.25, alpha: 1))!.draw(in: bg, angle: -90)
    let cfg = NSImage.SymbolConfiguration(pointSize: rect.width * 0.5, weight: .regular).applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
      let r = NSRect(x: (size - sym.size.width)/2, y: (size - sym.size.height)/2, width: sym.size.width, height: sym.size.height)
      sym.draw(in: r)
    }
    NSGraphicsContext.restoreGraphicsState()
    let name = s == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
  }
}

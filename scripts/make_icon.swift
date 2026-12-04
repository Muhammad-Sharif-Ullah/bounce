// Renders the Android launcher icon (ic_launcher_foreground.xml) as the Mac app icon.
// Usage: swift scripts/make_icon.swift <out.iconset>
import AppKit
func glyph() -> NSBezierPath {
  let p = NSBezierPath(); p.windingRule = .evenOdd
  p.move(to: NSPoint(x: 54, y: 26))
  p.curve(to: NSPoint(x: 33, y: 45), controlPoint1: NSPoint(x: 42, y: 26), controlPoint2: NSPoint(x: 33, y: 34))
  for (x, y) in [(33,50),(27,50),(27,56),(81,56),(81,50),(75,50),(75,45)] { p.line(to: NSPoint(x: x, y: y)) }
  p.curve(to: NSPoint(x: 54, y: 26), controlPoint1: NSPoint(x: 75, y: 34), controlPoint2: NSPoint(x: 66, y: 26))
  p.close()
  p.appendRect(NSRect(x: 45, y: 33, width: 18, height: 14))
  p.appendRect(NSRect(x: 42, y: 60, width: 24, height: 4))
  p.appendRect(NSRect(x: 48, y: 68, width: 12, height: 4))
  return p
}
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
    NSColor(red: 0x0B/255, green: 0x0F/255, blue: 0x14/255, alpha: 1).setFill(); bg.fill()
    // Viewport is 108 units, y down; the glyph spans 27...81 x 26...72. Fit it to ~62% of the tile.
    let scale = rect.width * 0.62 / 54
    var t = AffineTransform(translationByX: -54, byY: -49)
    t.append(AffineTransform(scaleByX: scale, byY: -scale))
    t.append(AffineTransform(translationByX: size / 2, byY: size / 2))
    let g = glyph(); g.transform(using: t)
    NSColor(red: 0x3D/255, green: 0xDC/255, blue: 0x84/255, alpha: 1).setFill(); g.fill()
    NSGraphicsContext.restoreGraphicsState()
    let name = s == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
  }
}

import AppKit

/// The Bounce glyph, drawn from the Android launcher icon's vector paths
/// (`ic_launcher_foreground.xml`, 108-unit viewport).
enum BrandIcon {
    /// Glyph outline in viewport units, y pointing down. The phone "screen" is a hole.
    static func glyphPath() -> NSBezierPath {
        let p = NSBezierPath()
        p.windingRule = .evenOdd
        p.move(to: NSPoint(x: 54, y: 26))
        p.curve(to: NSPoint(x: 33, y: 45), controlPoint1: NSPoint(x: 42, y: 26), controlPoint2: NSPoint(x: 33, y: 34))
        p.line(to: NSPoint(x: 33, y: 50)); p.line(to: NSPoint(x: 27, y: 50))
        p.line(to: NSPoint(x: 27, y: 56)); p.line(to: NSPoint(x: 81, y: 56))
        p.line(to: NSPoint(x: 81, y: 50)); p.line(to: NSPoint(x: 75, y: 50))
        p.line(to: NSPoint(x: 75, y: 45))
        p.curve(to: NSPoint(x: 54, y: 26), controlPoint1: NSPoint(x: 75, y: 34), controlPoint2: NSPoint(x: 66, y: 26))
        p.close()
        p.appendRect(NSRect(x: 45, y: 33, width: 18, height: 14))
        let bars = NSBezierPath()
        bars.appendRect(NSRect(x: 42, y: 60, width: 24, height: 4))
        bars.appendRect(NSRect(x: 48, y: 68, width: 12, height: 4))
        p.append(bars)
        return p
    }

    /// Template image for the menu bar. Dimmed when no phone is connected.
    static func menuBarImage(connected: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            // Glyph spans x 27...81, y 26...72 in the viewport; fit it to the rect.
            let scale = rect.width / 56
            let t = AffineTransform(translationByX: -26, byY: -23)
            var full = t
            full.append(AffineTransform(scaleByX: scale, byY: scale))
            let path = glyphPath()
            path.transform(using: full)
            NSColor.black.withAlphaComponent(connected ? 1 : 0.45).setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Bounce"
        return image
    }
}

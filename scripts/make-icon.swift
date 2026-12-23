// Draws the app icon (our own design: your screen, and a second desk beside it with its own pointer) into an
// .iconset folder.
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let bg = NSBezierPath(roundedRect: r, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.05, green: 0.55, blue: 0.52, alpha: 1), NSColor(red: 0.10, green: 0.30, blue: 0.62, alpha: 1)])!
        .draw(in: bg, angle: -60)
    // Your screen: an outline at the back left.
    NSColor.white.withAlphaComponent(0.55).setStroke()
    let main = NSBezierPath(roundedRect: NSRect(x: s * 0.2, y: s * 0.38, width: s * 0.38, height: s * 0.28), xRadius: s * 0.03, yRadius: s * 0.03)
    main.lineWidth = s * 0.025
    main.stroke()
    // The side desk: solid, in front on the right.
    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.42, y: s * 0.26, width: s * 0.38, height: s * 0.28), xRadius: s * 0.03, yRadius: s * 0.03).fill()
    // Its own pointer.
    let p = NSBezierPath()
    let o = NSPoint(x: s * 0.55, y: s * 0.47)
    p.move(to: o)
    p.line(to: NSPoint(x: o.x, y: o.y - s * 0.15))
    p.line(to: NSPoint(x: o.x + s * 0.04, y: o.y - s * 0.11))
    p.line(to: NSPoint(x: o.x + s * 0.075, y: o.y - s * 0.17))
    p.line(to: NSPoint(x: o.x + s * 0.095, y: o.y - s * 0.16))
    p.line(to: NSPoint(x: o.x + s * 0.065, y: o.y - s * 0.10))
    p.line(to: NSPoint(x: o.x + s * 0.11, y: o.y - s * 0.10))
    p.close()
    NSColor(red: 0.08, green: 0.38, blue: 0.58, alpha: 1).setFill()
    p.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}

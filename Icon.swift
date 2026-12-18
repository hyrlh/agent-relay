import AppKit

// Generate a native-resolution icon set using only AppKit.
let url = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = size * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: CGFloat(n) / 100, y: CGFloat(n) / 100)
        let box = NSBezierPath(roundedRect: NSRect(x: 7, y: 7, width: 86, height: 86), xRadius: 20, yRadius: 20)
        NSGradient(
            starting: NSColor(srgbRed: 0.02, green: 0.37, blue: 0.32, alpha: 1),
            ending: NSColor(srgbRed: 0.11, green: 0.78, blue: 0.77, alpha: 1))!.draw(in: box, angle: 65)
        NSColor.white.set()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 50, y: 50), radius: 28, startAngle: 134, endAngle: 414)
        arc.lineWidth = 6
        arc.lineCapStyle = .round
        arc.stroke()
        NSBezierPath(ovalIn: NSRect(x: 46, y: 75, width: 8, height: 8)).fill()
        let hand = NSBezierPath()
        hand.move(to: NSPoint(x: 50, y: 65))
        hand.line(to: NSPoint(x: 50, y: 49))
        hand.line(to: NSPoint(x: 62, y: 41))
        hand.lineWidth = 6
        hand.lineCapStyle = .round
        hand.lineJoinStyle = .round
        hand.stroke()
        NSGraphicsContext.current = nil
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: url.appendingPathComponent(name))
    }
}

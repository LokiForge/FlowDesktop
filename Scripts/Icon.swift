import AppKit

for size in [16, 32, 128, 256, 512] {
    for scale in [1,2] {
        let pixels = size * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: image)!
        NSGraphicsContext.current = context
        let factor = CGFloat(pixels) / 1024
        context.cgContext.scaleBy(x: factor, y: factor)
        let box = NSBezierPath(roundedRect: NSRect(x: 98, y: 98, width: 828, height: 828),
                               xRadius: 195, yRadius: 195)
        NSGradient(starting: NSColor(srgbRed: 0.035, green: 0.24, blue: 0.66, alpha: 1),
                   ending: NSColor(srgbRed: 0, green: 0.75, blue: 0.84, alpha: 1))!.draw(in: box, angle: 65)
        for i in 0...1 {
            let y = CGFloat(333 + 193 * i)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 246, y: y))
            path.line(to: NSPoint(x: 340, y: y))
            path.curve(to: NSPoint(x: 684, y: y+164), controlPoint1: NSPoint(x: 510, y: y),
                       controlPoint2: NSPoint(x: 505, y: y+164))
            path.line(to: NSPoint(x: 778, y: y+164))
            path.lineCapStyle = .round
            path.lineWidth = 90
            NSColor.white.withAlphaComponent(i == 1 ? 1 : 0.85).setStroke()
            path.stroke()
        }
        let path = ".build/Flow.iconset/icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}

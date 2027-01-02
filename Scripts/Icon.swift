import AppKit

// Use the same kite silhouette in Finder, the Windows executable and both clients.
func render(_ pixels: Int, inset: Bool) throws -> Data {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: image)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    let factor = CGFloat(pixels) / 1024
    context.cgContext.scaleBy(x: factor, y: factor)
    let pad: CGFloat = inset ? 98 : 12
    context.cgContext.translateBy(x: pad, y: 1024 - pad)
    let scale = (1024 - 2 * pad) / 100
    context.cgContext.scaleBy(x: scale, y: -scale)
    let box = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                           xRadius: 23.5, yRadius: 23.5)
    NSGradient(starting: NSColor(srgbRed: 0.04, green: 0.22, blue: 0.69, alpha: 1),
               ending: NSColor(srgbRed: 0, green: 0.72, blue: 0.85, alpha: 1))!.draw(in: box, angle: -59)

    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: 48, y: 61))
    tail.curve(to: NSPoint(x: 17, y: 80), controlPoint1: NSPoint(x: 36, y: 88),
               controlPoint2: NSPoint(x: 31, y: 63))
    tail.lineWidth = pixels <= 32 ? 6 : 4.5
    tail.lineCapStyle = .round
    NSColor.white.setStroke()
    tail.stroke()

    func polygon(_ points: [NSPoint], _ color: NSColor) {
        let path = NSBezierPath()
        path.move(to: points[0])
        for p in points.dropFirst() { path.line(to: p) }
        path.close()
        color.setFill()
        path.fill()
    }
    let top = NSPoint(x: 70, y: 12), left = NSPoint(x: 18, y: 33)
    let right = NSPoint(x: 84, y: 54), bottom = NSPoint(x: 44, y: 70)
    let center = NSPoint(x: 55, y: 44)
    polygon([top, right, bottom, left], .white)
    polygon([top, right, center], NSColor(srgbRed: 0.63, green: 0.95, blue: 1, alpha: 1))
    polygon([left, center, bottom], NSColor(srgbRed: 0.48, green: 0.81, blue: 1, alpha: 1))
    polygon([center, right, bottom], NSColor(srgbRed: 0.95, green: 1, blue: 1, alpha: 1))
    return image.representation(using: .png, properties: [:])!
}

func save(_ data: Data, _ path: String) throws {
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

if CommandLine.arguments.contains("--export") {
    let sizes = [16, 24, 32, 48, 64, 128, 256]
    var directory = Data(), payload = Data()
    func append<T: FixedWidthInteger>(_ number: T) {
        withUnsafeBytes(of: number.littleEndian) { directory.append(contentsOf: $0) }
    }
    append(UInt16(0))
    append(UInt16(1))
    append(UInt16(sizes.count))
    for size in sizes {
        let frame = try render(size, inset: false)
        let width = UInt8(truncatingIfNeeded: size)
        directory.append(contentsOf: [width, width, 0, 0])
        append(UInt16(1))
        append(UInt16(32))
        append(UInt32(frame.count))
        append(UInt32(6 + 16 * sizes.count + payload.count))
        payload.append(frame)
        if size == 128 { try save(frame, "ui/kite.png") }
    }
    try save(directory + payload, "Windows/VeyKite.ico")
} else {
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let path = ".build/VeyKite.iconset/icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
            try save(render(size * scale, inset: true), path)
        }
    }
}

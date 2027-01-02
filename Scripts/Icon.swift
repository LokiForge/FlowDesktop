import AppKit

// Use the same delta kite in Finder, the Windows executable and both clients.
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
    func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    func gradient(_ shape: NSBezierPath, _ from: Int, _ to: Int, _ angle: CGFloat) {
        NSGradient(starting: rgb(from), ending: rgb(to))!.draw(in: shape, angle: angle)
    }
    func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }

    gradient(box, 0xF3FBFF, 0xD1DFFF, 62)
    box.addClip()
    let rim = NSBezierPath(roundedRect: NSRect(x: 0.55, y: 0.55, width: 98.9, height: 98.9),
                           xRadius: 23, yRadius: 23)
    NSColor.white.withAlphaComponent(0.72).setStroke()
    rim.lineWidth = 1.1
    rim.stroke()

    // Keep the saturated sail distinct from a pale sky at menu-bar sizes.
    let small = pixels <= 32
    let violet = 0x6450F0, blue = 0x138CF2, teal = 0x00BDBF, rose = 0xE93577
    func ribbon(_ from: NSPoint, _ a: NSPoint, _ b: NSPoint, _ to: NSPoint,
                _ c: NSPoint, _ d: NSPoint, _ end: NSPoint, _ start: Int, _ finish: Int) {
        let ribbon = NSBezierPath()
        ribbon.move(to: from)
        ribbon.curve(to: to, controlPoint1: a, controlPoint2: b)
        ribbon.curve(to: end, controlPoint1: c, controlPoint2: d)
        ribbon.close()
        gradient(ribbon, start, finish, -42)
    }
    if !small {
        ribbon(point(51,43), point(31,75), point(18,64), point(10,76),
               point(22,68), point(34,79), point(55,45), 0x8D45D8, 0xCA4FEE)
    }
    ribbon(point(57,45), point(51,69), point(48,80), point(26,90),
           point(56,84), point(60,62), point(64,46), 0x5E44E9, blue)
    ribbon(point(54,42), point(40,65), point(33,77), point(15,84),
           point(36,83), point(48,67), point(60,44), teal, 0x0079E9)
    ribbon(point(56,44), point(39,72), point(17,52), point(8,76),
           point(23,60), point(47,82), point(62,46), 0xE93577, 0xFF6E58)

    // Swept delta sail. The two halves meet at the spine, with bands
    // drawn from the trailing edge up toward the leading edges.
    let tip = point(73, 9), left = point(14, 31), right = point(90, 73)
    let knot = point(54, 47)
    let sail = NSBezierPath()
    sail.move(to: left)
    sail.line(to: tip)
    sail.line(to: right)
    if small {
        sail.curve(to: knot, controlPoint1: point(80,53), controlPoint2: point(66,55))
        sail.curve(to: left, controlPoint1: point(39,37), controlPoint2: point(28,32))
    } else {
        sail.curve(to: point(76,63), controlPoint1: point(85,64), controlPoint2: point(81,61))
        sail.curve(to: point(64,55), controlPoint1: point(72,56), controlPoint2: point(68,55))
        sail.curve(to: knot, controlPoint1: point(61,49), controlPoint2: point(58,48))
        sail.curve(to: point(42,41), controlPoint1: point(50,43), controlPoint2: point(47,40))
        sail.curve(to: point(29,35), controlPoint1: point(38,36), controlPoint2: point(34,34))
        sail.curve(to: left, controlPoint1: point(25,31), controlPoint2: point(20,30))
    }
    sail.close()
    NSGraphicsContext.saveGraphicsState()
    sail.addClip()
    gradient(sail, 0x7B4DEF, 0x7638E7, 55)

    func band(_ x: CGFloat, _ y: CGFloat, _ ax: CGFloat, _ ay: CGFloat,
              _ bx: CGFloat, _ by: CGFloat, _ ex: CGFloat, _ ey: CGFloat, _ color: Int) {
        let path = NSBezierPath()
        path.move(to: point(x,y))
        path.curve(to: point(ex,ey), controlPoint1: point(ax,ay), controlPoint2: point(bx,by))
        path.line(to: point(54,47))
        path.line(to: point(73,9))
        path.line(to: point(73,6))
        path.close()
        rgb(color).setFill()
        path.fill()
    }
    // The shared spine joins the bands without gaps along the nose.
    band(20,23, 32,37, 37,26, 52,55, violet)
    band(31,20, 39,38, 44,26, 52,54, teal)
    band(38,17, 44,30, 50,32, 51,53, blue)
    if !small { band(49,14, 49,30, 56,27, 52,53, 0xFFAD43) }
    band(54,10, 51,26, 59,31, 52,53, rose)
    band(95,62, 80,62, 79,47, 48,48, 0x5444DF)
    band(91,51, 76,52, 68,42, 48,49, blue)
    band(87,38, 75,42, 69,34, 49,49, teal)
    band(84,28, 76,37, 68,28, 50,50, 0xFF7840)
    band(82,19, 80,28, 69,24, 52,49, 0xE92C6F)
    NSGraphicsContext.restoreGraphicsState()
    if !small {
        let spine = NSBezierPath()
        spine.move(to: tip)
        spine.line(to: knot)
        spine.lineWidth = 0.72
        rgb(0x9E1755).withAlphaComponent(0.45).setStroke()
        spine.stroke()
    }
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

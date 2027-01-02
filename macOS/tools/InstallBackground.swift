import AppKit

// Finder draws both draggable icons and their labels over this background.
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = NSSize(width: 600, height: 340)
for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
        pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    let paper = NSColor(srgbRed: 0.93, green: 0.95, blue: 1, alpha: 1)
    NSGradient(starting: .white, ending: paper)!.draw(in: NSRect(origin: .zero, size: size), angle: 90)
    let instruction = NSAttributedString(string: "将 VeyKite 拖到「应用程序」", attributes: [
        .font: NSFont.systemFont(ofSize: 19, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.12, green: 0.16, blue: 0.24, alpha: 1)
    ])
    instruction.draw(at: NSPoint(x: (size.width - instruction.size().width) / 2, y: 268))
    let arrow = NSBezierPath()
    let y = size.height - 173
    arrow.move(to: NSPoint(x: 257, y: y))
    arrow.line(to: NSPoint(x: 343, y: y))
    arrow.move(to: NSPoint(x: 326, y: y + 17))
    arrow.line(to: NSPoint(x: 343, y: y))
    arrow.line(to: NSPoint(x: 326, y: y - 17))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 5
    NSColor(srgbRed: 0.2, green: 0.43, blue: 0.91, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    bitmap.size = size
    let name = scale == 1 ? "install.png" : "install@2x.png"
    try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
}

// Draws the app icon: swift icon.swift <output folder.iconset>
import AppKit

let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

func draw() {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.16, green: 0.72, blue: 0.60, alpha: 1),
               ending: NSColor(red: 0.06, green: 0.36, blue: 0.62, alpha: 1))!.draw(in: tile, angle: -70)
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 250, y: 232, width: 330, height: 560), xRadius: 58, yRadius: 58).fill()
    NSColor(red: 0.09, green: 0.45, blue: 0.62, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 282, y: 300, width: 266, height: 424), xRadius: 18, yRadius: 18).fill()
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 400, y: 512))
    arrow.line(to: NSPoint(x: 770, y: 512))
    arrow.move(to: NSPoint(x: 660, y: 402))
    arrow.line(to: NSPoint(x: 770, y: 512))
    arrow.line(to: NSPoint(x: 660, y: 622))
    arrow.lineWidth = 62
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    NSColor.white.setStroke()
    arrow.stroke()
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        draw()
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
    }
}

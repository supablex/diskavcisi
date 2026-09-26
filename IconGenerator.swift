import AppKit

let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let background = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(calibratedRed: 0.99, green: 0.55, blue: 0.25, alpha: 1),
           ending: NSColor(calibratedRed: 0.86, green: 0.22, blue: 0.30, alpha: 1))!.draw(in: background, angle: -90)

// Büyükten küçüğe sıralı dosya çubukları
NSColor(white: 1, alpha: 0.95).setFill()
let widths: [CGFloat] = [560, 430, 300, 190]
for (i, w) in widths.enumerated() {
    NSBezierPath(roundedRect: NSRect(x: 230, y: 700 - CGFloat(i) * 120, width: w, height: 70), xRadius: 35, yRadius: 35).fill()
}

// Büyüteç
let ring = NSBezierPath(ovalIn: NSRect(x: 520, y: 250, width: 250, height: 250))
ring.lineWidth = 48
NSColor(calibratedRed: 0.20, green: 0.12, blue: 0.25, alpha: 0.9).setStroke()
ring.stroke()
let handle = NSBezierPath()
handle.move(to: NSPoint(x: 735, y: 285))
handle.line(to: NSPoint(x: 830, y: 190))
handle.lineWidth = 64
handle.lineCapStyle = .round
handle.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

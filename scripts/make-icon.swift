// Renders the app icon (a microphone with a pushpin) and writes Resources/AppIcon.icns.
//   swift scripts/make-icon.swift
// Drawn with plain vector paths (no SF Symbols: their licence forbids use in app icons).
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let resources = root.appendingPathComponent("Resources")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

/// Draws the icon into a 1024x1024 coordinate space (origin bottom-left).
func drawIcon() {
    // macOS icon grid: 824pt body centred in 1024, corner radius ~185.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

    // Drop shadow under the body.
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.35)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    color(0x1f3a8a).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Background gradient: sky blue at top to deep indigo at bottom.
    NSGradient(colors: [color(0x4fa3ff), color(0x2f5fe0), color(0x2a2f9e)],
               atLocations: [0, 0.55, 1], colorSpace: .sRGB)!.draw(in: squircle, angle: -90)
    // Soft top highlight.
    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    NSGradient(starting: color(0xffffff, 0.18), ending: color(0xffffff, 0))!
        .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Microphone, centred slightly left/low so the pin has room.
    let cx: CGFloat = 492
    let white = color(0xffffff)
    let micShadow = NSShadow()
    micShadow.shadowColor = color(0x0b1240, 0.35)
    micShadow.shadowBlurRadius = 18
    micShadow.shadowOffset = NSSize(width: 0, height: -8)

    NSGraphicsContext.saveGraphicsState()
    micShadow.set()
    // Capsule head.
    let head = NSRect(x: cx - 120, y: 430, width: 240, height: 370)
    let capsule = NSBezierPath(roundedRect: head, xRadius: 120, yRadius: 120)
    NSGradient(starting: color(0xffffff), ending: color(0xdfe6f5))!.draw(in: capsule, angle: -90)
    // Holder: U-shaped arc around the lower capsule.
    let holder = NSBezierPath()
    holder.appendArc(withCenter: NSPoint(x: cx, y: 560), radius: 185, startAngle: 180, endAngle: 360, clockwise: false)
    holder.lineWidth = 38
    holder.lineCapStyle = .round
    white.setStroke()
    holder.stroke()
    // Stem and base.
    let stem = NSBezierPath()
    stem.move(to: NSPoint(x: cx, y: 375))
    stem.line(to: NSPoint(x: cx, y: 265))
    stem.lineWidth = 38
    stem.stroke()
    let base = NSBezierPath(roundedRect: NSRect(x: cx - 120, y: 232, width: 240, height: 42), xRadius: 21, yRadius: 21)
    white.setFill()
    base.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Grille slots on the capsule.
    color(0x2f5fe0, 0.28).setFill()
    for i in 0..<5 {
        let y = 520 + CGFloat(i) * 52
        NSBezierPath(roundedRect: NSRect(x: cx - 62, y: y, width: 124, height: 18), xRadius: 9, yRadius: 9).fill()
    }

    // Pushpin, stuck into the top-right of the capsule at an angle.
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: 640, yBy: 735)
    t.rotate(byDegrees: -35)
    t.concat()
    let pinShadow = NSShadow()
    pinShadow.shadowColor = color(0x0b1240, 0.45)
    pinShadow.shadowBlurRadius = 14
    pinShadow.shadowOffset = NSSize(width: 6, height: -10)
    pinShadow.set()
    // Needle (points down, toward the mic).
    let needle = NSBezierPath()
    needle.move(to: NSPoint(x: -9, y: 0))
    needle.line(to: NSPoint(x: 9, y: 0))
    needle.line(to: NSPoint(x: 0, y: -120))
    needle.close()
    color(0xc9ced8).setFill()
    needle.fill()
    // Body: collar, waist, and cap.
    let red = NSGradient(colors: [color(0xff6b5e), color(0xe5322b), color(0xb3201b)],
                         atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
    red.draw(in: NSBezierPath(roundedRect: NSRect(x: -62, y: 0, width: 124, height: 34), xRadius: 17, yRadius: 17), angle: 0)
    red.draw(in: NSBezierPath(rect: NSRect(x: -34, y: 30, width: 68, height: 70)), angle: 0)
    red.draw(in: NSBezierPath(roundedRect: NSRect(x: -72, y: 96, width: 144, height: 52), xRadius: 26, yRadius: 26), angle: 0)
    NSGraphicsContext.restoreGraphicsState()
}

func png(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    let scale = CGFloat(size) / 1024
    let t = NSAffineTransform()
    t.scale(by: scale)
    t.concat()
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try png(size: 1024).write(to: resources.appendingPathComponent("AppIcon-1024.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try p.run()
p.waitUntilExit()
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote Resources/AppIcon.icns and Resources/AppIcon-1024.png")

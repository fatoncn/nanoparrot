#!/usr/bin/env swift
import AppKit
import SwiftUI

private func squirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
}

private func renderIconBitmap(pixels: Int, pointSize: Int) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to allocate bitmap context for \(pixels)x\(pixels)")
    }
    rep.size = NSSize(width: pointSize, height: pointSize)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext
    defer { NSGraphicsContext.restoreGraphicsState() }

    let ctx = nsContext.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = CGInterpolationQuality.high

    let scale = CGFloat(pixels) / 1024.0
    ctx.scaleBy(x: scale, y: scale)
    // Flip to top-left origin (0,0 at top-left) so coordinates match ParrotIconRenderer 1:1.
    ctx.translateBy(x: 0, y: 1024)
    ctx.scaleBy(x: 1, y: -1)

    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 185.4
    let cardPath = squirclePath(in: cardRect, radius: cornerRadius)

    // 1. macOS standard ambient drop shadow (note: CGContext shadow offset uses base unflipped Y).
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14 * scale),
        blur: 30 * scale,
        color: NSColor(srgbRed: 0.08, green: 0.09, blue: 0.14, alpha: 0.24).cgColor
    )
    ctx.addPath(cardPath)
    ctx.setFillColor(NSColor(srgbRed: 1.0, green: 0.96, blue: 0.88, alpha: 1.0).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Warm sunlit cream-to-amber base gradient (high contrast on both light and dark UI).
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let baseColors = [
        NSColor(srgbRed: 1.00, green: 0.985, blue: 0.945, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.995, green: 0.935, blue: 0.805, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.975, green: 0.815, blue: 0.515, alpha: 1.0).cgColor
    ] as CFArray
    let baseLocations: [CGFloat] = [0.0, 0.56, 1.0]
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: baseLocations) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 512, y: 100),
            end: CGPoint(x: 512, y: 924),
            options: []
        )
    }

    // Soft white radial glow behind the cheek/face area so the white face reads crisp and bright.
    let faceGlowColors = [
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.78).cgColor,
        NSColor(srgbRed: 1.0, green: 0.99, blue: 0.96, alpha: 0.0).cgColor
    ] as CFArray
    if let radial = CGGradient(colorsSpace: colorSpace, colors: faceGlowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            radial,
            startCenter: CGPoint(x: 525, y: 545),
            startRadius: 0,
            endCenter: CGPoint(x: 525, y: 545),
            endRadius: 340,
            options: [.drawsBeforeStartLocation]
        )
    }

    // Inner top specular highlight + warm rim border for crisp edge definition on white & dark surfaces.
    let insetHighlight = squirclePath(in: cardRect.insetBy(dx: 3, dy: 3), radius: cornerRadius - 2.5)
    ctx.addPath(insetHighlight)
    ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.65).cgColor)
    ctx.setLineWidth(4.0)
    ctx.strokePath()

    ctx.addPath(squirclePath(in: cardRect.insetBy(dx: 1.5, dy: 1.5), radius: cornerRadius - 1.2))
    ctx.setStrokeColor(NSColor(srgbRed: 0.68, green: 0.43, blue: 0.12, alpha: 0.30).cgColor)
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    // 3. Draw Scheme A cockatiel head (exact vector geometry from ParrotIconRenderer).
    ctx.saveGState()
    let unitScale: CGFloat = 34.5
    ctx.translateBy(x: 512, y: 518)
    ctx.scaleBy(x: unitScale, y: unitScale)
    ctx.translateBy(x: -9.05, y: -9.05)

    let ink = NSColor(srgbRed: 0.11, green: 0.105, blue: 0.10, alpha: 1.0)
    ink.setFill()
    ink.setStroke()

    let crest = NSBezierPath()
    crest.move(to: .init(x: 5.8, y: 5.3))
    crest.curve(to: .init(x: 3.05, y: 1.45),
                controlPoint1: .init(x: 5.5, y: 3.3),
                controlPoint2: .init(x: 4.4, y: 2.0))
    crest.curve(to: .init(x: 10.3, y: 5.0),
                controlPoint1: .init(x: 5.2, y: 0.65),
                controlPoint2: .init(x: 8.8, y: 1.6))
    crest.close()
    crest.fill()

    let head = NSBezierPath()
    head.move(to: .init(x: 13.45, y: 8.2))
    head.curve(to: .init(x: 7.55, y: 4.2),
               controlPoint1: .init(x: 12.3, y: 5.4), controlPoint2: .init(x: 10.0, y: 4.2))
    head.curve(to: .init(x: 1.6, y: 10.75),
               controlPoint1: .init(x: 4.05, y: 4.2), controlPoint2: .init(x: 1.6, y: 7.1))
    head.curve(to: .init(x: 7.65, y: 16.8),
               controlPoint1: .init(x: 1.6, y: 14.4), controlPoint2: .init(x: 4.3, y: 16.8))
    head.curve(to: .init(x: 12.25, y: 15.7),
               controlPoint1: .init(x: 9.7, y: 16.8), controlPoint2: .init(x: 11.25, y: 16.3))
    head.curve(to: .init(x: 11.45, y: 14.8),
               controlPoint1: .init(x: 12.45, y: 15.4), controlPoint2: .init(x: 12.0, y: 14.75))
    head.curve(to: .init(x: 4.8, y: 10.75),
               controlPoint1: .init(x: 7.8, y: 15.15), controlPoint2: .init(x: 4.8, y: 13.5))
    head.curve(to: .init(x: 12.75, y: 8.3),
               controlPoint1: .init(x: 4.8, y: 7.45), controlPoint2: .init(x: 8.95, y: 6.1))
    head.curve(to: .init(x: 13.5, y: 8.2),
               controlPoint1: .init(x: 13.15, y: 8.5), controlPoint2: .init(x: 13.6, y: 8.45))
    head.close()
    head.fill()

    NSBezierPath(ovalIn: NSRect(x: 6.2, y: 9.3, width: 1.95, height: 2.45)).fill()
    NSBezierPath(ovalIn: NSRect(x: 9.55, y: 9.45, width: 1.65, height: 2.1)).fill()

    let upperBill = NSBezierPath()
    upperBill.move(to: .init(x: 12.8, y: 9.0))
    upperBill.curve(to: .init(x: 16.5, y: 14.2),
                    controlPoint1: .init(x: 16.0, y: 8.75), controlPoint2: .init(x: 17.35, y: 11.55))
    upperBill.curve(to: .init(x: 12.3, y: 12.0),
                    controlPoint1: .init(x: 15.2, y: 12.55), controlPoint2: .init(x: 13.6, y: 12.0))
    upperBill.curve(to: .init(x: 12.8, y: 9.0),
                    controlPoint1: .init(x: 12.25, y: 10.75), controlPoint2: .init(x: 12.4, y: 9.45))
    upperBill.close()
    upperBill.fill()

    let lowerBill = NSBezierPath()
    lowerBill.move(to: .init(x: 12.2, y: 12.9))
    lowerBill.curve(to: .init(x: 14.55, y: 13.85),
                    controlPoint1: .init(x: 13.1, y: 12.95), controlPoint2: .init(x: 13.9, y: 13.35))
    lowerBill.curve(to: .init(x: 12.6, y: 14.75),
                    controlPoint1: .init(x: 14.25, y: 14.65), controlPoint2: .init(x: 13.35, y: 14.85))
    lowerBill.curve(to: .init(x: 12.2, y: 12.9),
                    controlPoint1: .init(x: 12.2, y: 14.4), controlPoint2: .init(x: 12.05, y: 13.5))
    lowerBill.close()
    lowerBill.fill()

    ctx.restoreGState()
    return rep
}

private func writePNG(pixels: Int, pointSize: Int, to url: URL) throws {
    let rep = renderIconBitmap(pixels: pixels, pointSize: pointSize)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "GenerateIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
}

private func generateICNS(to outputURL: URL) throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("nanoparrot-icon-\(UUID().uuidString)", isDirectory: true)
    let iconsetURL = tempRoot.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempRoot) }

    let specs: [(String, Int, Int)] = [
        ("icon_16x16.png", 16, 16),
        ("icon_16x16@2x.png", 32, 16),
        ("icon_32x32.png", 32, 32),
        ("icon_32x32@2x.png", 64, 32),
        ("icon_128x128.png", 128, 128),
        ("icon_128x128@2x.png", 256, 128),
        ("icon_256x256.png", 256, 256),
        ("icon_256x256@2x.png", 512, 256),
        ("icon_512x512.png", 512, 512),
        ("icon_512x512@2x.png", 1024, 512)
    ]
    for (name, pixels, points) in specs {
        try writePNG(pixels: pixels, pointSize: points, to: iconsetURL.appendingPathComponent(name))
    }

    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetURL.path, "-o", outputURL.path]
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw NSError(domain: "GenerateIcon", code: Int(proc.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "iconutil failed with code \(proc.terminationStatus)"])
    }
}

var icnsPath: String?
var pngPath: String?
var pngSize = 256

var args = Array(CommandLine.arguments.dropFirst())
var idx = 0
while idx < args.count {
    switch args[idx] {
    case "--icns":
        idx += 1
        guard idx < args.count else { fatalError("--icns requires a path") }
        icnsPath = args[idx]
    case "--png":
        idx += 1
        guard idx < args.count else { fatalError("--png requires a path") }
        pngPath = args[idx]
    case "--size":
        idx += 1
        guard idx < args.count, let parsed = Int(args[idx]), parsed >= 16 else { fatalError("--size requires an integer >= 16") }
        pngSize = parsed
    default:
        fputs("Usage: swift scripts/generate-icon.swift [--icns <AppIcon.icns>] [--png <logo.png> --size 256]\n", stderr)
        exit(1)
    }
    idx += 1
}

if icnsPath == nil && pngPath == nil {
    fputs("Usage: swift scripts/generate-icon.swift [--icns <AppIcon.icns>] [--png <logo.png> --size 256]\n", stderr)
    exit(1)
}

do {
    if let icnsPath {
        try generateICNS(to: URL(fileURLWithPath: icnsPath))
    }
    if let pngPath {
        try writePNG(pixels: pngSize, pointSize: pngSize, to: URL(fileURLWithPath: pngPath))
    }
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

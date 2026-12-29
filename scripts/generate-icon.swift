#!/usr/bin/env swift
import AppKit
import SwiftUI

private func squirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
}

private func renderIconBitmap(pixels: Int, pointSize: Int) -> NSBitmapImageRep {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Failed to allocate bitmap context for \(pixels)x\(pixels)")
    }
    let scale = CGFloat(pixels) / 1024.0
    // Flip to top-left origin (0,0 at top-left) so coordinates match ParrotIconRenderer 1:1.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)
    ctx.interpolationQuality = .high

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
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let baseColors = [
        NSColor(srgbRed: 1.00, green: 0.985, blue: 0.945, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.995, green: 0.935, blue: 0.805, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.975, green: 0.815, blue: 0.515, alpha: 1.0).cgColor
    ] as CFArray
    let baseLocations: [CGFloat] = [0.0, 0.56, 1.0]
    if let gradient = CGGradient(colorsSpace: space, colors: baseColors, locations: baseLocations) {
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
    if let radial = CGGradient(colorsSpace: space, colors: faceGlowColors, locations: [0.0, 1.0]) {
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

    // 3. Cockatiel in a single ink, posed exactly like menu bar frame 0 at 35 px per point.
    ctx.translateBy(x: birdOrigin.x, y: birdOrigin.y)
    ctx.scaleBy(x: birdScale, y: birdScale)
    // Isolated layer: `.clear` gaps cut only the ink, never the card underneath.
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    let ink = CGColor(srgbRed: 0.11, green: 0.105, blue: 0.10, alpha: 1.0)
    ctx.setFillColor(ink)
    ctx.setStrokeColor(ink)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    drawBird(in: ctx)
    ctx.endTransparencyLayer()

    guard let image = ctx.makeImage() else { fatalError("Failed to render \(pixels)x\(pixels)") }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: pointSize, height: pointSize)
    return rep
}

private func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

/// Closed path from a start point and (control 1, control 2, end) curves; `map` transforms each point.
private func shape(_ start: CGPoint, _ curves: [(CGPoint, CGPoint, CGPoint)],
                   map: (CGPoint) -> CGPoint = { $0 }) -> CGPath {
    let path = CGMutablePath()
    path.move(to: map(start))
    for (control1, control2, end) in curves {
        path.addCurve(to: map(end), control1: map(control1), control2: map(control2))
    }
    path.closeSubpath()
    return path
}

private let birdScale: CGFloat = 35
private let birdOrigin = p(201, 198)
/// Menu bar frame 0: the head leans forward by 0.15 rad.
private let pose = CGAffineTransform(translationX: 9, y: 9.7)
    .rotated(by: 0.15).scaledBy(x: 0.9, y: 0.9).translatedBy(x: -9.05, y: -9)
/// Resting base; lower points follow it so the flat bottom stays level while the head leans.
private let still = CGAffineTransform(translationX: 9, y: 8.76)
    .scaledBy(x: 0.9, y: 0.9).translatedBy(x: -9.05, y: -9).concatenating(pose.inverted())

private func anchor(_ point: CGPoint) -> CGPoint {
    let weight = min(1, max(0, (point.y - 13) / 2.4))
    let fixed = point.applying(still)
    return p(point.x + (fixed.x - point.x) * weight, point.y + (fixed.y - point.y) * weight)
}

private extension CGPath {
    func band(_ width: CGFloat) -> CGPath {
        copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
    }
    func inset(_ distance: CGFloat) -> CGPath { subtracting(band(2 * distance)) }
    func outset(_ distance: CGFloat) -> CGPath { union(band(2 * distance)) }
}

private func drawBird(in ctx: CGContext) {
    func fill(_ path: CGPath) {
        ctx.addPath(path)
        ctx.fillPath()
    }
    /// Clears the inside of a path, or its outline when a width is given.
    func erase(_ path: CGPath, outline: CGFloat? = nil) {
        ctx.setBlendMode(.clear)
        if let outline {
            ctx.setLineWidth(outline)
            ctx.addPath(path)
            ctx.strokePath()
        } else {
            fill(path)
        }
        ctx.setBlendMode(.normal)
    }
    /// The hand-tuned throat and forehead shapes below are written in 1024 px icon coordinates.
    var iconToDesign = pose
        .concatenating(CGAffineTransform(a: birdScale, b: 0, c: 0, d: birdScale, tx: birdOrigin.x, ty: birdOrigin.y))
        .inverted()
    func fromIcon(_ path: CGPath) -> CGPath { path.copy(using: &iconToDesign)! }

    ctx.concatenate(pose)

    // Crest and neck: same outline as the healthy pose in ParrotIconRenderer.
    fill(shape(p(5.6, 6.6), [
        (p(5.8, 4.6), p(4.4, 3.4), p(2.7, 3.4)),
        (p(2.0, 3.4), p(1.9, 2.6), p(2.5, 2.3)),
        (p(5.4, 0.5), p(9.8, 1.2), p(10.8, 5.6))
    ]))
    let body = shape(p(2.5, 16.6), [
        (p(2.1, 16.6), p(1.9, 16.3), p(2.0, 15.9)),
        (p(2.4, 14.4), p(1.7, 12.8), p(1.7, 10.8)),
        (p(1.7, 7.0), p(4.5, 4.3), p(8.2, 4.3)),
        (p(11.6, 4.3), p(14.0, 6.7), p(14.2, 9.9)),
        (p(14.2, 12.2), p(13.2, 13.9), p(12.0, 14.7)),
        (p(11.6, 15.0), p(11.6, 15.5), p(11.7, 15.9)),
        (p(11.8, 16.3), p(11.6, 16.6), p(11.2, 16.6))
    ], map: anchor)
    fill(body)
    // Small ink patch that evens out the notch under the chin.
    fill(fromIcon(shape(p(588, 690), [
        (p(595, 690), p(602, 692), p(611, 690)),
        (p(605, 703), p(600.4, 714), p(600.4, 728)),
        (p(596, 729), p(592, 729), p(588, 729)),
        (p(588, 716), p(588, 703), p(588, 690))
    ])))

    // Open face: the neck inset by an even 1.6 rim with softened corners, plus a hand-drawn throat arc.
    let throat = CGMutablePath()
    throat.move(to: p(533, 693.6))
    throat.addCurve(to: p(614, 671), control1: p(570, 693.6), control2: p(576, 671))
    for point in [p(626, 671), p(626, 599), p(473, 599), p(473, 693.6)] { throat.addLine(to: point) }
    throat.closeSubpath()
    // Cleared in one pass: two overlapping passes would leave a visible step along the shared edge.
    erase(body.inset(1.6).inset(0.6).outset(0.6).union(fromIcon(throat)))
    // Round off the sharp tip where the forehead rim ends.
    erase(fromIcon(shape(p(616, 526), [
        (p(619, 537), p(623, 543.5), p(650, 535.5)),
        (p(650, 541), p(650, 547), p(642, 553)),
        (p(632, 553), p(622, 553), p(612, 553))
    ])))

    let beakOffset = CGAffineTransform(translationX: 0.1, y: -0.4)
    let upper = shape(p(13.0, 9.3), [
        (p(14.9, 8.5), p(17.0, 9.9), p(16.75, 12.5)),
        (p(16.7, 13.2), p(16.05, 13.35), p(15.65, 12.85)),
        (p(15.0, 12.15), p(14.1, 12.2), p(13.1, 12.2)),
        (p(12.4, 11.6), p(12.3, 9.9), p(13.0, 9.3))
    ]) { $0.applying(beakOffset) }
    let lower = shape(p(13.0, 12.95), [
        (p(13.7, 12.85), p(14.4, 12.9), p(14.85, 13.4)),
        (p(14.6, 14.3), p(13.7, 14.5), p(13.1, 14.1)),
        (p(12.8, 13.8), p(12.8, 13.3), p(13.0, 12.95))
    ]) { $0.applying(beakOffset) }
    erase(upper, outline: 1.1)
    erase(lower, outline: 1.1 * 2 / 3)
    fill(upper)
    fill(lower)

    // Eye on the open face: solid disc with a small cut-out highlight.
    fill(CGPath(ellipseIn: CGRect(x: 6.4, y: 7.45, width: 4.7, height: 4.8), transform: nil))
    erase(CGPath(ellipseIn: CGRect(x: 8.67, y: 8.43, width: 1.5, height: 1.5), transform: nil))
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

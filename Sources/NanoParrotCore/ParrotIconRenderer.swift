import AppKit

public enum ParrotIconRenderer {
    private static let side = 18

    /// 预先画好 1x / 2x 两张位图，菜单栏高频换帧时直接贴图，不再重复矢量绘制。
    public static func image(frame: Int, severity: Severity, blink: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        for scale in 1...2 {
            if let rep = bitmap(scale: scale, frame: frame, severity: severity, blink: blink) {
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = severity == .healthy
        return image
    }

    private static func bitmap(scale: Int, frame: Int, severity: Severity, blink: Bool) -> NSBitmapImageRep? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side * scale, height: side * scale, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // 几何坐标以左上角为原点。
        context.translateBy(x: 0, y: CGFloat(side * scale))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(in: context, frame: frame, severity: severity, blink: blink)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = NSSize(width: side, height: side)
        return rep
    }

    private static func draw(in context: CGContext, frame: Int, severity: Severity, blink: Bool) {
        let alert = severity != .healthy
        let phase = Double(frame % 6) * .pi / 3
        let nod = cos(phase)
        let spring = sin(phase)
        let dx = 0.72 * spring
        // 告警态纵向位移略收，使 1x 位图四边也留出完整 1px 空白。
        let dy = (alert ? 0.78 : 0.92) * nod
        let angle = 0.19 * nod + 0.07 * spring
        context.translateBy(x: 9.0 + dx, y: 9.15 + dy)
        context.rotate(by: angle)
        context.scaleBy(x: 0.915, y: 0.915)
        context.translateBy(x: -9.05, y: -8.85)

        let paint: NSColor = switch severity {
        case .healthy: .black
        case .warning: NSColor(srgbRed: 1, green: 0.61, blue: 0.06, alpha: 1)
        case .critical: NSColor(srgbRed: 1, green: 0.28, blue: 0.25, alpha: 1)
        }
        paint.setFill()
        paint.setStroke()

        let crest = NSBezierPath()
        if alert {
            crest.move(to: .init(x: 4.8, y: 5.7))
            crest.line(to: .init(x: 3.4, y: 1.65))
            crest.line(to: .init(x: 6.0, y: 3.45))
            crest.line(to: .init(x: 7.4, y: 0.65))
            crest.line(to: .init(x: 9.0, y: 3.4))
            crest.line(to: .init(x: 11.4, y: 1.75))
            crest.line(to: .init(x: 10.8, y: 5.4))
        } else {
            let tip = NSPoint(x: 3.05 - 0.52 * spring, y: 1.45 + 0.88 * spring)
            crest.move(to: .init(x: 5.8, y: 5.3))
            crest.curve(to: tip,
                        controlPoint1: .init(x: 5.5, y: 3.3 + 0.4 * spring),
                        controlPoint2: .init(x: 4.4, y: 2.0 + 0.68 * spring))
            crest.curve(to: .init(x: 10.3, y: 5.0),
                        controlPoint1: .init(x: 5.2, y: 0.65 + 0.58 * spring),
                        controlPoint2: .init(x: 8.8, y: 1.6 + 0.28 * spring))
        }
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

        if blink && !alert {
            let nearEye = NSBezierPath()
            nearEye.move(to: .init(x: 6.2, y: 10.95))
            nearEye.curve(to: .init(x: 7.65, y: 10.95),
                          controlPoint1: .init(x: 6.42, y: 9.68), controlPoint2: .init(x: 7.43, y: 9.68))
            nearEye.lineWidth = 1.25
            nearEye.lineCapStyle = .round
            nearEye.stroke()

            let farEye = NSBezierPath()
            farEye.move(to: .init(x: 9.65, y: 10.9))
            farEye.curve(to: .init(x: 10.85, y: 10.9),
                         controlPoint1: .init(x: 9.83, y: 9.82), controlPoint2: .init(x: 10.67, y: 9.82))
            farEye.lineWidth = 1.2
            farEye.lineCapStyle = .round
            farEye.stroke()
        } else if alert {
            NSBezierPath(ovalIn: NSRect(x: 6.05, y: 9.2, width: 2.35, height: 2.55)).fill()
            NSBezierPath(ovalIn: NSRect(x: 9.45, y: 9.4, width: 2.0, height: 2.2)).fill()
        } else {
            NSBezierPath(ovalIn: NSRect(x: 6.2, y: 9.3, width: 1.95, height: 2.45)).fill()
            NSBezierPath(ovalIn: NSRect(x: 9.55, y: 9.45, width: 1.65, height: 2.1)).fill()
        }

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
    }
}

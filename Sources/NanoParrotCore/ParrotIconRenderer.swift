import AppKit

public enum ParrotIconRenderer {
    public static func image(frame: Int, severity: Severity, blink: Bool = false) -> NSImage {
        let alert = severity != .healthy
        let phase = Double(frame % 6) * .pi / 3
        let nod = alert ? 0 : cos(phase)
        let spring = alert ? 0 : sin(phase)
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: 8.8, y: 10.7 + 0.4 * nod)
            context.rotate(by: 0.075 * nod + 0.025 * spring)
            context.translateBy(x: -8.8, y: -10.7)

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
                crest.line(to: .init(x: 7.4, y: 0.6))
                crest.line(to: .init(x: 9.0, y: 3.4))
                crest.line(to: .init(x: 11.4, y: 1.75))
                crest.line(to: .init(x: 10.8, y: 5.4))
            } else {
                let tip = NSPoint(x: 3.05 - 0.28 * spring, y: 1.35 + 0.58 * spring)
                crest.move(to: .init(x: 5.8, y: 5.3))
                crest.curve(to: tip,
                            controlPoint1: .init(x: 5.5, y: 3.3 + 0.28 * spring),
                            controlPoint2: .init(x: 4.4, y: 1.95 + 0.48 * spring))
                crest.curve(to: .init(x: 10.3, y: 5.0),
                            controlPoint1: .init(x: 5.2, y: 0.55 + 0.4 * spring),
                            controlPoint2: .init(x: 8.8, y: 1.55 + 0.2 * spring))
            }
            crest.close()
            crest.fill()

            let head = NSBezierPath()
            head.move(to: .init(x: 13.35, y: 8.2))
            head.curve(to: .init(x: 7.6, y: 4.3),
                       controlPoint1: .init(x: 12.25, y: 5.45), controlPoint2: .init(x: 10.0, y: 4.3))
            head.curve(to: .init(x: 1.75, y: 10.75),
                       controlPoint1: .init(x: 4.15, y: 4.3), controlPoint2: .init(x: 1.75, y: 7.15))
            head.curve(to: .init(x: 7.65, y: 16.65),
                       controlPoint1: .init(x: 1.75, y: 14.35), controlPoint2: .init(x: 4.35, y: 16.65))
            head.curve(to: .init(x: 12.2, y: 15.65),
                       controlPoint1: .init(x: 9.65, y: 16.65), controlPoint2: .init(x: 11.2, y: 16.25))
            head.curve(to: .init(x: 11.45, y: 14.8),
                       controlPoint1: .init(x: 12.4, y: 15.35), controlPoint2: .init(x: 12.0, y: 14.75))
            head.curve(to: .init(x: 4.85, y: 10.75),
                       controlPoint1: .init(x: 7.8, y: 15.15), controlPoint2: .init(x: 4.85, y: 13.5))
            head.curve(to: .init(x: 12.6, y: 8.3),
                       controlPoint1: .init(x: 4.85, y: 7.45), controlPoint2: .init(x: 8.9, y: 6.1))
            head.curve(to: .init(x: 13.35, y: 8.2),
                       controlPoint1: .init(x: 13.0, y: 8.5), controlPoint2: .init(x: 13.45, y: 8.45))
            head.close()
            head.fill()

            if blink && !alert {
                let nearEye = NSBezierPath()
                nearEye.move(to: .init(x: 6.1, y: 10.95))
                nearEye.curve(to: .init(x: 8.05, y: 10.95),
                              controlPoint1: .init(x: 6.4, y: 9.55), controlPoint2: .init(x: 7.75, y: 9.55))
                nearEye.lineWidth = 1.38
                nearEye.lineCapStyle = .round
                nearEye.stroke()

                let farEye = NSBezierPath()
                farEye.move(to: .init(x: 9.55, y: 10.9))
                farEye.curve(to: .init(x: 11.15, y: 10.9),
                             controlPoint1: .init(x: 9.8, y: 9.7), controlPoint2: .init(x: 10.9, y: 9.7))
                farEye.lineWidth = 1.32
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
            upperBill.move(to: .init(x: 12.55, y: 9.0))
            upperBill.curve(to: .init(x: 16.35, y: 14.2),
                            controlPoint1: .init(x: 15.85, y: 8.75), controlPoint2: .init(x: 17.2, y: 11.55))
            upperBill.curve(to: .init(x: 12.0, y: 12.0),
                            controlPoint1: .init(x: 15.05, y: 12.55), controlPoint2: .init(x: 13.4, y: 12.0))
            upperBill.curve(to: .init(x: 12.55, y: 9.0),
                            controlPoint1: .init(x: 11.95, y: 10.75), controlPoint2: .init(x: 12.15, y: 9.45))
            upperBill.close()
            upperBill.fill()

            let lowerBill = NSBezierPath()
            lowerBill.move(to: .init(x: 12.05, y: 12.9))
            lowerBill.curve(to: .init(x: 14.45, y: 13.85),
                            controlPoint1: .init(x: 12.95, y: 12.95), controlPoint2: .init(x: 13.8, y: 13.35))
            lowerBill.curve(to: .init(x: 12.5, y: 14.75),
                            controlPoint1: .init(x: 14.15, y: 14.65), controlPoint2: .init(x: 13.25, y: 14.85))
            lowerBill.curve(to: .init(x: 12.05, y: 12.9),
                            controlPoint1: .init(x: 12.05, y: 14.4), controlPoint2: .init(x: 11.9, y: 13.5))
            lowerBill.close()
            lowerBill.fill()
            return true
        }
        image.isTemplate = !alert
        return image
    }
}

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
            context.translateBy(x: 9, y: 10 + 0.45 * nod)
            context.rotate(by: nod * 0.085)
            context.translateBy(x: -9, y: -10)

            switch severity {
            case .healthy: NSColor.black.setFill()
            case .warning: NSColor(srgbRed: 1, green: 0.61, blue: 0.06, alpha: 1).setFill()
            case .critical: NSColor(srgbRed: 1, green: 0.28, blue: 0.25, alpha: 1).setFill()
            }

            let crest = NSBezierPath()
            crest.move(to: .init(x: 6, y: 6))
            if alert {
                crest.line(to: .init(x: 3, y: 1))
                crest.line(to: .init(x: 7, y: 3.2))
                crest.line(to: .init(x: 7.5, y: 0.2))
                crest.line(to: .init(x: 10, y: 3.3))
                crest.line(to: .init(x: 12, y: 1))
                crest.line(to: .init(x: 11, y: 6))
            } else {
                crest.curve(to: .init(x: 2, y: 2.4 + spring),
                            controlPoint1: .init(x: 6, y: 1), controlPoint2: .init(x: 1, y: 5 + spring))
                crest.curve(to: .init(x: 10, y: 5),
                            controlPoint1: .init(x: 3, y: 0.4 + spring), controlPoint2: .init(x: 9, y: 1))
            }
            crest.fill()

            let head = NSBezierPath()
            head.move(to: .init(x: 1, y: 10.7))
            head.curve(to: .init(x: 14.5, y: 8.6),
                       controlPoint1: .init(x: 1, y: 2.7), controlPoint2: .init(x: 12.5, y: 1))
            head.curve(to: .init(x: 11.8, y: 15.9),
                       controlPoint1: .init(x: 12, y: 9.3), controlPoint2: .init(x: 14.8, y: 14.4))
            head.curve(to: .init(x: 1, y: 10.7),
                       controlPoint1: .init(x: 7.6, y: 18), controlPoint2: .init(x: 1, y: 16.2))
            head.close()
            head.windingRule = .evenOdd
            head.appendOval(in: NSRect(x: 4.3, y: 10.2, width: 3.2, height: 3.2))
            if blink && !alert {
                head.appendRoundedRect(NSRect(x: 8, y: 8.2, width: 3.6, height: 1.2), xRadius: 0.6, yRadius: 0.6)
            } else {
                let r = alert ? 2.35 : 1.85
                head.appendOval(in: NSRect(x: 9.8 - r, y: 8.7 - r, width: 2*r, height: 2*r))
                head.appendOval(in: NSRect(x: 9.8, y: 7.6, width: 1.2, height: 1.2))
            }
            head.fill()

            let bill = NSBezierPath()
            bill.move(to: .init(x: 14.5, y: 9.5))
            bill.curve(to: .init(x: 16.1, y: 14.8),
                       controlPoint1: .init(x: 17.6, y: 9.3), controlPoint2: .init(x: 18, y: 13.4))
            bill.curve(to: .init(x: 14.5, y: 9.5),
                       controlPoint1: .init(x: 16, y: 12.4), controlPoint2: .init(x: 12.6, y: 13.5))
            bill.fill()
            return true
        }
        image.isTemplate = !alert
        return image
    }
}

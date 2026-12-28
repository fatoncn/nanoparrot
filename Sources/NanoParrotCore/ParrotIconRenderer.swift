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
        draw(in: context, frame: frame, severity: severity, blink: blink)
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
        // 告警态多了炸冠与右上角符号，整体与位移略收，使 1x / 2x 位图四边都留出至少 1px 空白。
        context.translateBy(x: 9 + (alert ? 0.3 : 0.55) * spring, y: 9 + (alert ? 0.4 : 0.7) * nod)
        context.rotate(by: (alert ? 0.07 : 0.15) * nod + (alert ? 0.04 : 0.06) * spring)
        let scale = alert ? 0.86 : 0.9
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -9.05, y: alert ? -8.8 : -9)

        let ink: CGColor = switch severity {
        case .healthy: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        case .warning: CGColor(srgbRed: 1, green: 0.61, blue: 0.06, alpha: 1)
        case .critical: CGColor(srgbRed: 1, green: 0.28, blue: 0.25, alpha: 1)
        }
        context.setFillColor(ink)
        context.setStrokeColor(ink)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch severity {
        case .healthy:
            context.fill(calmCrest(spring: spring))
            context.fill(hood())
            drawClosedBeak(in: context)
            if blink {
                let smile = CGMutablePath()
                smile.move(to: CGPoint(x: 8.3, y: 11.5))
                smile.addQuadCurve(to: CGPoint(x: 11.1, y: 11.5), control: CGPoint(x: 9.7, y: 9.2))
                context.stroke(smile, width: 1.3)
            } else {
                context.fill(oval(9.9, 10.9, 1.7, 1.95))
                context.erase(oval(10.4, 10.15, 0.55, 0.6))
            }
        case .warning:
            context.fill(warningCrest())
            context.fill(hood())
            drawOpenBeak(in: context, wide: false)
            context.fill(oval(9.7, 10.9, 1.8, 1.95))
            context.erase(oval(10.1, 10.8, 0.65, 0.65))
            context.stroke(shakeLines(), width: 0.989)
        case .critical:
            context.fill(criticalCrest())
            context.fill(wideFaceHood())
            drawOpenBeak(in: context, wide: true)
            let squint = CGMutablePath()
            squint.move(to: CGPoint(x: 8.1, y: 8.5))
            squint.addLine(to: CGPoint(x: 11, y: 10.7))
            squint.addLine(to: CGPoint(x: 8.1, y: 12.9))
            context.stroke(squint, width: 1.4)
            context.stroke(angerVein(), width: 0.9)
        }
    }

    // MARK: - 头冠

    /// 单撮呆毛：根部固定，尖端随 `spring` 摆动。
    private static func calmCrest(spring: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 6.4, y: 6))
        path.addCurve(to: CGPoint(x: 3.4, y: 2.7),
                      control1: CGPoint(x: 6.5, y: 3.8), control2: CGPoint(x: 5.3, y: 2.6))
        path.addCurve(to: CGPoint(x: 3.1, y: 1.7),
                      control1: CGPoint(x: 2.7, y: 2.7), control2: CGPoint(x: 2.6, y: 2))
        path.addCurve(to: CGPoint(x: 10.8, y: 5.4),
                      control1: CGPoint(x: 6.2, y: -0.1), control2: CGPoint(x: 10.2, y: 1.2))
        path.closeSubpath()
        return rotated(path, degrees: -7 * spring, around: CGPoint(x: 8.5, y: 6))
    }

    private static func warningCrest() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2.6, y: 8.4))
        path.addCurve(to: CGPoint(x: 1.3, y: 5),
                      control1: CGPoint(x: 1.5, y: 7.4), control2: CGPoint(x: 1.1, y: 6.2))
        path.addCurve(to: CGPoint(x: 6.2, y: 6.2),
                      control1: CGPoint(x: 3.2, y: 4.8), control2: CGPoint(x: 5, y: 5.2))
        path.closeSubpath()
        path.move(to: CGPoint(x: 4.4, y: 6.6))
        path.addCurve(to: CGPoint(x: 4.8, y: 2.2),
                      control1: CGPoint(x: 3.8, y: 5), control2: CGPoint(x: 4, y: 3.4))
        path.addCurve(to: CGPoint(x: 8.8, y: 5.6),
                      control1: CGPoint(x: 6.8, y: 2.8), control2: CGPoint(x: 8.3, y: 4))
        path.closeSubpath()
        path.move(to: CGPoint(x: 7.4, y: 5.6))
        path.addCurve(to: CGPoint(x: 10.2, y: 2),
                      control1: CGPoint(x: 7.6, y: 4.2), control2: CGPoint(x: 8.6, y: 2.9))
        path.addCurve(to: CGPoint(x: 11, y: 6.4),
                      control1: CGPoint(x: 11.4, y: 3.2), control2: CGPoint(x: 11.7, y: 4.9))
        path.closeSubpath()
        return path
    }

    private static func criticalCrest() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2.2, y: 9))
        path.addCurve(to: CGPoint(x: 0.5, y: 3.6),
                      control1: CGPoint(x: 0.9, y: 7.3), control2: CGPoint(x: 0.3, y: 5.5))
        path.addCurve(to: CGPoint(x: 6.4, y: 6.2),
                      control1: CGPoint(x: 2.9, y: 3.5), control2: CGPoint(x: 5.2, y: 4.6))
        path.closeSubpath()
        path.move(to: CGPoint(x: 4, y: 6.8))
        path.addCurve(to: CGPoint(x: 4.4, y: 0.3),
                      control1: CGPoint(x: 3.1, y: 4.6), control2: CGPoint(x: 3.3, y: 2.2))
        path.addCurve(to: CGPoint(x: 8.9, y: 5.6),
                      control1: CGPoint(x: 6.8, y: 1.2), control2: CGPoint(x: 8.5, y: 3.4))
        path.closeSubpath()
        path.move(to: CGPoint(x: 7.4, y: 5.6))
        path.addCurve(to: CGPoint(x: 10.8, y: 0.1),
                      control1: CGPoint(x: 7.5, y: 3.6), control2: CGPoint(x: 8.8, y: 1.4))
        path.addCurve(to: CGPoint(x: 11.4, y: 6.6),
                      control1: CGPoint(x: 12.2, y: 1.9), control2: CGPoint(x: 12.4, y: 4.5))
        path.closeSubpath()
        return path
    }

    // MARK: - 头套（包住白脸的深色轮廓）

    private static func hood() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 14.1, y: 8))
        path.addCurve(to: CGPoint(x: 8.3, y: 4.2),
                      control1: CGPoint(x: 13, y: 5.6), control2: CGPoint(x: 10.9, y: 4.2))
        path.addCurve(to: CGPoint(x: 1.6, y: 10.6),
                      control1: CGPoint(x: 4.5, y: 4.2), control2: CGPoint(x: 1.6, y: 6.9))
        path.addCurve(to: CGPoint(x: 8.2, y: 17),
                      control1: CGPoint(x: 1.6, y: 14.3), control2: CGPoint(x: 4.4, y: 17))
        path.addCurve(to: CGPoint(x: 12.4, y: 15.7),
                      control1: CGPoint(x: 9.9, y: 17), control2: CGPoint(x: 11.3, y: 16.5))
        path.addCurve(to: CGPoint(x: 12, y: 14.7),
                      control1: CGPoint(x: 12.95, y: 15.25), control2: CGPoint(x: 12.6, y: 14.6))
        path.addCurve(to: CGPoint(x: 11.4, y: 14.75),
                      control1: CGPoint(x: 11.7, y: 14.75), control2: CGPoint(x: 11.6, y: 14.75))
        path.addCurve(to: CGPoint(x: 6.7, y: 11),
                      control1: CGPoint(x: 8.7, y: 14.7), control2: CGPoint(x: 6.7, y: 13.3))
        path.addCurve(to: CGPoint(x: 11.3, y: 6.9),
                      control1: CGPoint(x: 6.7, y: 8.6), control2: CGPoint(x: 8.8, y: 6.9))
        path.addCurve(to: CGPoint(x: 13.4, y: 8.2),
                      control1: CGPoint(x: 12.2, y: 6.9), control2: CGPoint(x: 12.9, y: 7.5))
        path.addCurve(to: CGPoint(x: 14.1, y: 8),
                      control1: CGPoint(x: 13.7, y: 8.6), control2: CGPoint(x: 14.35, y: 8.5))
        path.closeSubpath()
        return path
    }

    /// 严重态白脸开口略撑大，给 `>` 挤眼四周留白。
    private static func wideFaceHood() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 14.1, y: 8))
        path.addCurve(to: CGPoint(x: 8.3, y: 4.2),
                      control1: CGPoint(x: 13, y: 5.6), control2: CGPoint(x: 10.9, y: 4.2))
        path.addCurve(to: CGPoint(x: 1.6, y: 10.6),
                      control1: CGPoint(x: 4.5, y: 4.2), control2: CGPoint(x: 1.6, y: 6.9))
        path.addCurve(to: CGPoint(x: 8.2, y: 17),
                      control1: CGPoint(x: 1.6, y: 14.3), control2: CGPoint(x: 4.4, y: 17))
        path.addCurve(to: CGPoint(x: 11.75, y: 16.15),
                      control1: CGPoint(x: 9.6, y: 17), control2: CGPoint(x: 10.8, y: 16.7))
        path.addCurve(to: CGPoint(x: 11.4, y: 15.05),
                      control1: CGPoint(x: 12.35, y: 15.75), control2: CGPoint(x: 12, y: 15))
        path.addCurve(to: CGPoint(x: 11.1, y: 15.05),
                      control1: CGPoint(x: 11.3, y: 15.06), control2: CGPoint(x: 11.2, y: 15.06))
        path.addCurve(to: CGPoint(x: 5.6, y: 10.8),
                      control1: CGPoint(x: 8.1, y: 14.8), control2: CGPoint(x: 5.6, y: 13.4))
        path.addCurve(to: CGPoint(x: 10.9, y: 6.75),
                      control1: CGPoint(x: 5.6, y: 8.4), control2: CGPoint(x: 8.2, y: 6.75))
        path.addCurve(to: CGPoint(x: 13.4, y: 8.2),
                      control1: CGPoint(x: 12, y: 6.75), control2: CGPoint(x: 12.8, y: 7.4))
        path.addCurve(to: CGPoint(x: 14.1, y: 8),
                      control1: CGPoint(x: 13.7, y: 8.6), control2: CGPoint(x: 14.35, y: 8.5))
        path.closeSubpath()
        return path
    }

    // MARK: - 喙（先挖出留白，再上墨）

    private static func drawClosedBeak(in context: CGContext) {
        let upper = CGMutablePath()
        upper.move(to: CGPoint(x: 13.05, y: 9.6))
        upper.addCurve(to: CGPoint(x: 16.55, y: 12.2),
                       control1: CGPoint(x: 14.75, y: 8.9), control2: CGPoint(x: 16.65, y: 10))
        upper.addCurve(to: CGPoint(x: 15.55, y: 12.6),
                       control1: CGPoint(x: 16.5, y: 12.9), control2: CGPoint(x: 15.95, y: 13))
        upper.addCurve(to: CGPoint(x: 13.15, y: 11.9),
                       control1: CGPoint(x: 14.85, y: 12), control2: CGPoint(x: 14.05, y: 11.8))
        upper.addCurve(to: CGPoint(x: 13.05, y: 9.6),
                       control1: CGPoint(x: 12.55, y: 11.3), control2: CGPoint(x: 12.45, y: 10.1))
        upper.closeSubpath()
        let lower = CGMutablePath()
        lower.move(to: CGPoint(x: 12.85, y: 12.8))
        lower.addCurve(to: CGPoint(x: 14.55, y: 13.3),
                       control1: CGPoint(x: 13.55, y: 12.7), control2: CGPoint(x: 14.15, y: 12.9))
        lower.addCurve(to: CGPoint(x: 13.05, y: 14.1),
                       control1: CGPoint(x: 14.35, y: 14), control2: CGPoint(x: 13.65, y: 14.3))
        lower.addCurve(to: CGPoint(x: 12.85, y: 12.8),
                       control1: CGPoint(x: 12.65, y: 13.8), control2: CGPoint(x: 12.65, y: 13.2))
        lower.closeSubpath()
        context.erase(upper, outline: 1.5)
        context.erase(lower, outline: 1.1)
        context.fill(upper)
        context.fill(lower)
    }

    /// 上下喙在喙根相连、朝右张开；坐标以喙根为原点。
    private static func drawOpenBeak(in context: CGContext, wide: Bool) {
        let upper = CGMutablePath()
        let lower = CGMutablePath()
        if wide {
            upper.move(to: CGPoint(x: 0, y: 0.5))
            upper.addCurve(to: CGPoint(x: 1.7, y: -3.1),
                           control1: CGPoint(x: -0.5, y: -1), control2: CGPoint(x: 0.1, y: -2.9))
            upper.addCurve(to: CGPoint(x: 4.5, y: -0.9),
                           control1: CGPoint(x: 3.5, y: -3.2), control2: CGPoint(x: 4.7, y: -2.3))
            upper.addCurve(to: CGPoint(x: 3.7, y: -0.7),
                           control1: CGPoint(x: 4.4, y: -0.4), control2: CGPoint(x: 4, y: -0.4))
            upper.addCurve(to: CGPoint(x: 0, y: 0.5),
                           control1: CGPoint(x: 2.9, y: -1.1), control2: CGPoint(x: 1.8, y: -0.4))
            upper.closeSubpath()
            lower.move(to: CGPoint(x: -0.1, y: 0.1))
            lower.addCurve(to: CGPoint(x: 3.1, y: 2.7),
                           control1: CGPoint(x: 0.9, y: 0.6), control2: CGPoint(x: 2, y: 1.6))
            lower.addCurve(to: CGPoint(x: 0.6, y: 3.3),
                           control1: CGPoint(x: 3, y: 3.6), control2: CGPoint(x: 1.7, y: 3.9))
            lower.addCurve(to: CGPoint(x: -0.1, y: 0.1),
                           control1: CGPoint(x: -0.2, y: 2.4), control2: CGPoint(x: -0.5, y: 1.2))
            lower.closeSubpath()
        } else {
            upper.move(to: CGPoint(x: 0, y: 0.5))
            upper.addCurve(to: CGPoint(x: 1.7, y: -2.7),
                           control1: CGPoint(x: -0.5, y: -1), control2: CGPoint(x: 0.1, y: -2.6))
            upper.addCurve(to: CGPoint(x: 4.5, y: -0.1),
                           control1: CGPoint(x: 3.5, y: -2.8), control2: CGPoint(x: 4.7, y: -1.7))
            upper.addCurve(to: CGPoint(x: 3.7, y: 0.05),
                           control1: CGPoint(x: 4.4, y: 0.4), control2: CGPoint(x: 4, y: 0.4))
            upper.addCurve(to: CGPoint(x: 0, y: 0.5),
                           control1: CGPoint(x: 2.9, y: -0.6), control2: CGPoint(x: 1.8, y: -0.4))
            upper.closeSubpath()
            lower.move(to: CGPoint(x: -0.1, y: 0.1))
            lower.addCurve(to: CGPoint(x: 3.1, y: 1.9),
                           control1: CGPoint(x: 0.9, y: 0.6), control2: CGPoint(x: 2, y: 1.2))
            lower.addCurve(to: CGPoint(x: 0.6, y: 2.8),
                           control1: CGPoint(x: 3, y: 2.8), control2: CGPoint(x: 1.7, y: 3.3))
            lower.addCurve(to: CGPoint(x: -0.1, y: 0.1),
                           control1: CGPoint(x: -0.2, y: 2.4), control2: CGPoint(x: -0.5, y: 1.2))
            lower.closeSubpath()
        }
        let root = CGAffineTransform(translationX: 13.3, y: 11.4)
        let top = rotated(upper, degrees: wide ? -14 : -9, around: .zero, then: root)
        let bottom = rotated(lower, degrees: wide ? 12 : 8, around: .zero, then: root)
        context.erase(top, outline: 1.7)
        context.erase(bottom, outline: 1.7)
        context.fill(top)
        context.fill(bottom)
    }

    // MARK: - 右上角符号

    /// 警告：三道放射震动短线。
    private static func shakeLines() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 13.638, y: 4.636))
        path.addLine(to: CGPoint(x: 14.068, y: 2.658))
        path.move(to: CGPoint(x: 14.842, y: 5.41))
        path.addLine(to: CGPoint(x: 16.132, y: 3.69))
        path.move(to: CGPoint(x: 15.53, y: 6.7))
        path.addLine(to: CGPoint(x: 17.078, y: 6.012))
        return path
    }

    /// 严重：四道外弯折角围成的青筋，中间留十字空隙。
    private static func angerVein() -> CGPath {
        let path = CGMutablePath()
        let center = CGPoint(x: 15.25, y: 3.8)
        for (x, y) in [(1.0, 1.0), (1.0, -1.0), (-1.0, 1.0), (-1.0, -1.0)] {
            path.move(to: CGPoint(x: center.x + x * 0.8, y: center.y + y * 2.1))
            path.addQuadCurve(to: CGPoint(x: center.x + x * 2.1, y: center.y + y * 0.8),
                              control: CGPoint(x: center.x + x * 0.8, y: center.y + y * 0.8))
        }
        return path
    }

    // MARK: - 路径工具

    private static func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2), transform: nil)
    }

    private static func rotated(_ path: CGPath, degrees: CGFloat, around pivot: CGPoint,
                                then next: CGAffineTransform = .identity) -> CGPath {
        let transform = CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
            .concatenating(next)
        let result = CGMutablePath()
        result.addPath(path, transform: transform)
        return result
    }
}

private extension CGContext {
    func fill(_ path: CGPath) {
        addPath(path)
        fillPath()
    }

    func stroke(_ path: CGPath, width: CGFloat) {
        setLineWidth(width)
        addPath(path)
        strokePath()
    }

    /// 挖空：不传 `outline` 时清除路径内部，否则清除沿路径该线宽的描边。
    func erase(_ path: CGPath, outline: CGFloat? = nil) {
        setBlendMode(.clear)
        if let outline { stroke(path, width: outline) } else { fill(path) }
        setBlendMode(.normal)
    }
}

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
        // 告警态多了羽冠与右上角符号，整体与位移略收，使 1x / 2x 位图四边都留出至少 1px 空白。
        let scale = alert ? 0.86 : 0.9
        let pose = CGAffineTransform(translationX: 9 + (alert ? 0.3 : 0.55) * spring, y: 9 + (alert ? 0.4 : 0.7) * nod)
            .rotated(by: (alert ? 0.07 : 0.15) * nod + (alert ? 0.04 : 0.06) * spring)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -9.05, y: alert ? -8.8 : -9)
        context.concatenate(pose)

        let ink: CGColor = switch severity {
        case .healthy: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        case .warning: CGColor(srgbRed: 1, green: 0.61, blue: 0.06, alpha: 1)
        case .critical: CGColor(srgbRed: 1, green: 0.28, blue: 0.25, alpha: 1)
        }
        context.setFillColor(ink)
        context.setStrokeColor(ink)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let body = silhouette(pose: pose)
        switch severity {
        case .healthy:
            context.fill(calmCrest(spring: spring))
            context.fill(body)
            drawClosedBeak(in: context)
            if blink {
                let smile = CGMutablePath()
                smile.move(to: p(7.1, 10.9))
                smile.addQuadCurve(to: p(10.9, 10.9), control: p(9.0, 7.7))
                context.erase(smile, outline: 1.35)
            } else {
                context.erase(oval(8.75, 9.85, 2.35, 2.4))
                context.fill(oval(9.42, 9.18, 1.0, 1.0))
            }
        case .warning:
            warningCrest().forEach { context.fill($0) }
            context.fill(body)
            drawOpenBeak(in: context, critical: false)
            context.erase(oval(8.65, 9.9, 2.5, 2.55))
            context.fill(oval(8.7, 9.9, 0.85, 0.85))
            context.stroke(shakeLines(), width: 0.989)
        case .critical:
            criticalCrest().forEach { context.fill($0) }
            context.fill(body)
            drawOpenBeak(in: context, critical: true)
            let squint = CGMutablePath()
            squint.move(to: p(6.6, 7.8))
            squint.addLine(to: p(9.7, 9.9))
            squint.addLine(to: p(6.6, 12.0))
            context.erase(squint, outline: 1.55)
            context.stroke(angerVein(), width: 0.9)
        }
    }

    // MARK: - 羽冠

    /// 常态单撮冠羽：根部固定，尖端随 `spring` 摆动。
    private static func calmCrest(spring: CGFloat) -> CGPath {
        rotated(shape(p(5.6, 6.6), [
            (p(5.8, 4.6), p(4.4, 3.4), p(2.7, 3.4)),
            (p(2.0, 3.4), p(1.9, 2.6), p(2.5, 2.3)),
            (p(5.4, 0.5), p(9.8, 1.2), p(10.8, 5.6))
        ]), degrees: -7 * spring, around: p(8.5, 6))
    }

    /// 两簇都向后掠、前高后低，根部埋进头顶；尖端圆润。
    private static func warningCrest() -> [CGPath] {
        [shape(p(7.2, 5.6), [
            (p(7.2, 3.9), p(6.6, 2.9), p(5.5, 2.0)),
            (p(4.9, 1.5), p(5.3, 0.8), p(6.0, 0.8)),
            (p(8.9, 0.8), p(11.2, 2.5), p(11.4, 6.0))
        ]), shape(p(4.4, 6.6), [
            (p(4.5, 5.3), p(3.8, 4.5), p(2.7, 4.0)),
            (p(2.0, 3.6), p(2.2, 2.9), p(2.9, 2.8)),
            (p(5.2, 2.5), p(7.4, 3.6), p(8.0, 5.8))
        ])]
    }

    /// 比警告更高、更外张，尖端收锐。
    private static func criticalCrest() -> [CGPath] {
        [shape(p(7.4, 5.6), [
            (p(7.5, 3.6), p(6.7, 1.8), p(5.0, 0.2)),
            (p(8.4, 0.0), p(11.4, 2.0), p(11.6, 6.2)),
            (p(10.0, 6.4), p(8.7, 6.2), p(7.4, 5.6))
        ]), shape(p(3.9, 7.2), [
            (p(3.9, 5.4), p(2.9, 3.9), p(1.0, 2.7)),
            (p(4.0, 2.3), p(6.8, 3.5), p(7.8, 5.8)),
            (p(6.5, 6.4), p(5.2, 6.9), p(3.9, 7.2))
        ])]
    }

    // MARK: - 头颈

    /// 四态共用的实心头颈。越靠下的点越跟随静止底座，点头时颈部自然弯曲、底边始终停在 15.6pt。
    private static func silhouette(pose: CGAffineTransform) -> CGPath {
        let still = CGAffineTransform(translationX: 9, y: 8.76)
            .scaledBy(x: 0.9, y: 0.9)
            .translatedBy(x: -9.05, y: -9)
            .concatenating(pose.inverted())
        return shape(p(2.5, 16.6), [
            (p(2.1, 16.6), p(1.9, 16.3), p(2.0, 15.9)),
            (p(2.4, 14.4), p(1.7, 12.8), p(1.7, 10.8)),
            (p(1.7, 7.0), p(4.5, 4.3), p(8.2, 4.3)),
            (p(11.6, 4.3), p(14.0, 6.7), p(14.2, 9.9)),
            (p(14.2, 12.2), p(13.2, 13.9), p(12.0, 14.7)),
            (p(11.6, 15.0), p(11.6, 15.5), p(11.7, 15.9)),
            (p(11.8, 16.3), p(11.6, 16.6), p(11.2, 16.6))
        ]) { point in
            let weight = min(1, max(0, (point.y - 13) / 2.4))
            let fixed = point.applying(still)
            return p(point.x + (fixed.x - point.x) * weight, point.y + (fixed.y - point.y) * weight)
        }
    }

    // MARK: - 喙（先挖出留白，再上墨）

    /// 圆润闭合喙：上喙饱满下勾，下喙只露一小片并贴住上喙。
    private static func drawClosedBeak(in context: CGContext) {
        let offset = CGAffineTransform(translationX: 0.1, y: -0.4)
        let upper = shape(p(13.0, 9.3), [
            (p(14.9, 8.5), p(17.0, 9.9), p(16.75, 12.5)),
            (p(16.7, 13.2), p(16.05, 13.35), p(15.65, 12.85)),
            (p(15.0, 12.15), p(14.1, 12.2), p(13.1, 12.2)),
            (p(12.4, 11.6), p(12.3, 9.9), p(13.0, 9.3))
        ]) { $0.applying(offset) }
        let lower = shape(p(13.0, 12.95), [
            (p(13.7, 12.85), p(14.4, 12.9), p(14.85, 13.4)),
            (p(14.6, 14.3), p(13.7, 14.5), p(13.1, 14.1)),
            (p(12.8, 13.8), p(12.8, 13.3), p(13.0, 12.95))
        ]) { $0.applying(offset) }
        context.erase(upper, outline: 1.1)
        context.erase(lower, outline: 1.1 * 2 / 3)
        context.fill(upper)
        context.fill(lower)
    }

    /// 与闭合喙同族，绕喙根张开：上喙钩尖仍朝下，下喙是小圆勺。
    private static func drawOpenBeak(in context: CGContext, critical: Bool) {
        let root = p(13.0, 11.3)
        let upper = rotated(shape(p(13.1, 8.5), [
            (p(15.1, 7.6), p(17.3, 9.0), p(17.1, 11.9)),
            (p(17.05, 12.7), p(16.4, 12.9), p(16.0, 12.35)),
            (p(15.4, 11.5), p(14.4, 11.3), p(13.2, 11.3)),
            (p(12.5, 10.8), p(12.4, 9.1), p(13.1, 8.5))
        ]), degrees: critical ? -13 : -8, around: root)
        let lower = rotated(shape(p(12.8, 12.4), [
            (p(13.7, 12.3), p(14.8, 12.5), p(15.8, 13.0)),
            (p(15.9, 14.3), p(14.3, 15.0), p(13.2, 14.5)),
            (p(12.5, 14.1), p(12.4, 13.0), p(12.8, 12.4))
        ]), degrees: critical ? 11 : 7, around: root)
        let gap: CGFloat = critical ? 1.2 : 1.15
        context.erase(upper, outline: gap)
        context.erase(lower, outline: gap)
        context.fill(upper)
        context.fill(lower)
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

    private static func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    /// 起点 + 若干 (控制点 1, 控制点 2, 终点)，自动闭合；`map` 逐点变换。
    private static func shape(_ start: CGPoint, _ curves: [(CGPoint, CGPoint, CGPoint)],
                              map: (CGPoint) -> CGPoint = { $0 }) -> CGPath {
        let path = CGMutablePath()
        path.move(to: map(start))
        for (control1, control2, end) in curves {
            path.addCurve(to: map(end), control1: map(control1), control2: map(control2))
        }
        path.closeSubpath()
        return path
    }

    private static func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2), transform: nil)
    }

    private static func rotated(_ path: CGPath, degrees: CGFloat, around pivot: CGPoint) -> CGPath {
        let transform = CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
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

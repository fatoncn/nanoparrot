import AppKit
import SwiftUI

/// 深浅色成对的颜色。随视图外观实时解析，不使用会被弹窗材质混色的系统层级样式。
struct Tone: Sendable {
    struct Value: Sendable {
        let red, green, blue, alpha: Double

        init(_ hex: UInt32, _ alpha: Double = 1) {
            red = Double(hex >> 16 & 0xFF) / 255
            green = Double(hex >> 8 & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
            self.alpha = alpha
        }
    }

    let light: Value
    let dark: Value

    var color: Color {
        let (light, dark) = (light, dark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: value.red, green: value.green, blue: value.blue, alpha: value.alpha)
        })
    }
}

/// 小字与所在底色的对比度不低于 4.5:1，由 `PopoverContrastTests` 校验。
/// 半透明的表面色只叠在不透明底板上：`windowBackgroundColor` 在各系统版本深浅不同，按相对明暗分层才能都看得出卡片。
enum Palette {
    static let base = Tone(light: .init(0xF5F5F7), dark: .init(0x1E1E1E))

    static let card = Tone(light: .init(0x000000, 0.04), dark: .init(0xFFFFFF, 0.06))
    static let cardBorder = Tone(light: .init(0x000000, 0.14), dark: .init(0xFFFFFF, 0.16))
    static let track = Tone(light: .init(0x000000, 0.15), dark: .init(0xFFFFFF, 0.20))
    static let field = Tone(light: .init(0xFFFFFF), dark: .init(0x19191B))
    static let fieldBorder = Tone(light: .init(0x7E7E83), dark: .init(0x8E8E93))

    static let secondaryText = Tone(light: .init(0x505055), dark: .init(0xC8C8CE))
    static let blueText = Tone(light: .init(0x0A55B0), dark: .init(0x94C8FF))
    static let orangeText = Tone(light: .init(0x823F00), dark: .init(0xFFB85C))
    static let redText = Tone(light: .init(0xAE1420), dark: .init(0xFFB0AA))

    /// 多折线配色，按层内站点顺序取用：蓝、橙、玫红、绿分处色相环四个方向，两两相差至少 55°。
    static let series = [
        Tone(light: .init(0x0055B8), dark: .init(0x63B5FF)),
        Tone(light: .init(0x944C00), dark: .init(0xFFA424)),
        Tone(light: .init(0xBB095C), dark: .init(0xFF85BD)),
        Tone(light: .init(0x0F6B27), dark: .init(0x36D65B))
    ]

    static let segment = Tone(light: .init(0x000000, 0.06), dark: .init(0xFFFFFF, 0.09))
    static let selectedFill = Tone(light: .init(0xCFE2FF), dark: .init(0x1D4378))
    static let selectedBorder = Tone(light: .init(0x3B7DDD), dark: .init(0x5C9DF0))
    static let selectedText = Tone(light: .init(0x0A2F66), dark: .init(0xFFFFFF))

    static let gridLine = Tone(light: .init(0x000000, 0.16), dark: .init(0xFFFFFF, 0.20))
    /// 垫在折线下面的丢包柱；四色折线叠在上面仍不低于 3:1。
    static let lossBar = Tone(light: .init(0xE5202B, 0.20), dark: .init(0xFF453A, 0.34))
    static let axisTick = Tone(light: .init(0x000000, 0.40), dark: .init(0xFFFFFF, 0.45))
}

struct BadgeStyle: Sendable {
    let fill, border, text: Tone

    static let healthy = BadgeStyle(
        fill: Tone(light: .init(0xDDF3E2), dark: .init(0x163D24)),
        border: Tone(light: .init(0x7CC08F), dark: .init(0x2F7A49)),
        text: Tone(light: .init(0x14532D), dark: .init(0xA6EDB8))
    )
    static let warning = BadgeStyle(
        fill: Tone(light: .init(0xFFE9C7), dark: .init(0x4A2F05)),
        border: Tone(light: .init(0xE0A552), dark: .init(0x8F6118)),
        text: Tone(light: .init(0x703800), dark: .init(0xFFD58C))
    )
    static let critical = BadgeStyle(
        fill: Tone(light: .init(0xFFE0DE), dark: .init(0x541A1B)),
        border: Tone(light: .init(0xE79A96), dark: .init(0xA03A3A)),
        text: Tone(light: .init(0x8F1018), dark: .init(0xFFC2BD))
    )
    static let pending = BadgeStyle(
        fill: Tone(light: .init(0xE6E6EA), dark: .init(0x3A3A3D)),
        border: Tone(light: .init(0xBEBEC3), dark: .init(0x5E5E63)),
        text: Tone(light: .init(0x46464B), dark: .init(0xDADADF))
    )
}

/// 弹窗内容区的不透明底板，隔开 macOS 26 弹窗玻璃材质透出的窗后明暗。
struct PopoverBackdrop: View {
    var body: some View {
        ZStack {
            Palette.base.color
            Color(nsColor: .windowBackgroundColor)
        }
    }
}

extension View {
    func cardSurface() -> some View { modifier(CardSurface()) }

    func segmentSurface(selected: Bool, cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        return background((selected ? Palette.selectedFill : Palette.segment).color, in: shape)
            .overlay {
                if selected { shape.strokeBorder(Palette.selectedBorder.color, lineWidth: 1) }
            }
    }
}

private struct CardSurface: ViewModifier {
    @Environment(\.pixelLength) private var pixelLength

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        content
            .background(Palette.card.color, in: shape)
            .overlay {
                shape.strokeBorder(Palette.cardBorder.color, lineWidth: pixelLength).allowsHitTesting(false)
            }
    }
}

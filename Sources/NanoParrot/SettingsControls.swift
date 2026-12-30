import SwiftUI

let settingsControlHeight: CGFloat = 22

/// 左列标签 + 右侧控件，各设置行共用同一列边缘。
struct SettingsRow<Content: View>: View {
    let label: String
    let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .foregroundStyle(Palette.secondaryText.color)
                .lineLimit(1)
                .frame(width: 54, alignment: .leading)
            content
        }
    }
}

struct SettingsNotice: View {
    let text: String
    let tone: Tone

    init(_ text: String, tone: Tone = Palette.orangeText) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(tone.color).fixedSize(horizontal: false, vertical: true)
    }
}

struct InlineActionChip: View {
    let title: String
    let enabled: Bool
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .fontWeight(prominent ? .semibold : .medium)
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .segmentSurface(selected: prominent, cornerRadius: 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var foregroundColor: Color {
        if !enabled { return Palette.secondaryText.color }
        if prominent { return Palette.selectedText.color }
        return .primary
    }
}

/// 等宽分段选择：原生 `.segmented` Picker 按内容宽度收缩并居中，无法与输入框左右对齐。
struct SegmentedChoice<Option: Hashable>: View {
    let label: String
    let options: [Option]
    let title: (Option) -> String
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.self) { option in
                let selected = selection == option
                Button { selection = option } label: {
                    Text(title(option))
                        .fontWeight(selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: settingsControlHeight)
                        .segmentSurface(selected: selected, cornerRadius: 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// 自绘描边输入框：`.roundedBorder` 的可见边界相对布局框有内缩，会与分段控件错开。
struct BoxedField: View {
    let prompt: String
    @Binding var text: String
    var clearable = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        ZStack(alignment: .leading) {
            if text.isEmpty && !focused {
                Text(prompt)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 4) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .accessibilityLabel(prompt)
                if clearable && !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.secondaryText.color)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空")
                }
            }
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity)
        .frame(height: settingsControlHeight)
        .background {
            shape.fill(Palette.field.color)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
        }
        .overlay {
            shape.strokeBorder(focused ? Color.accentColor : Palette.fieldBorder.color, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

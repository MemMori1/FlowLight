import SwiftUI

/// FlowLight 设计系统（企业级 · 影院黑）——唯一 token 来源，见 docs/UI-DESIGN.md。
/// 参考：Apple HIG + Linear/Raycast 的克制与 token 化 + DaVinci 监看页的画面优先。
enum FL {
    // MARK: 颜色
    static let accent = Color(red: 0.22, green: 0.78, blue: 0.95)          // 流光青：选中/品牌/关键数值
    static let danger = Color(red: 1.0, green: 0.27, blue: 0.23)           // #FF453A
    static let ok = Color(red: 0.19, green: 0.82, blue: 0.35)              // #30D158
    static let warn = Color(red: 1.0, green: 0.84, blue: 0.04)             // #FFD60A
    static let textPrimary = Color.white.opacity(0.96)
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.38)
    static let surface = Color.white.opacity(0.06)
    static let surfaceHover = Color.white.opacity(0.10)
    static let surfaceSelected = Color.white.opacity(0.14)
    static let stroke = Color.white.opacity(0.10)
    static let strokeStrong = Color.white.opacity(0.18)
    static let hairline = Color.white.opacity(0.07)
    static let surfaceRaised = Color.white.opacity(0.09)
    static let panelTint = Color.black.opacity(0.28)   // 压暗毛玻璃，亮画面上也读得清
    static let innerHighlight = Color.white.opacity(0.14)

    // MARK: 间距（4pt 基线）
    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
        static let xxxl: CGFloat = 32
    }

    // MARK: 圆角
    enum Radius {
        static let control: CGFloat = 9
        static let card: CGFloat = 14
        static let panel: CGFloat = 18
        static let bar: CGFloat = 22
        static let capsule: CGFloat = 999
    }

    // MARK: 字体（数值一律等宽数字防跳动）
    enum Font {
        static let readout = SwiftUI.Font.system(size: 30, weight: .semibold).monospacedDigit()
        static let readoutUnit = SwiftUI.Font.system(size: 11, weight: .medium)
        static let title = SwiftUI.Font.system(size: 16, weight: .semibold)
        static let brand = SwiftUI.Font.system(size: 15, weight: .bold)
        static let headline = SwiftUI.Font.system(size: 13, weight: .semibold)
        static let body = SwiftUI.Font.system(size: 13, weight: .regular)
        static let bodyMedium = SwiftUI.Font.system(size: 13, weight: .medium)
        static let caption = SwiftUI.Font.system(size: 11.5, weight: .regular)
        static let captionMedium = SwiftUI.Font.system(size: 11.5, weight: .medium)
        static let micro = SwiftUI.Font.system(size: 10.5, weight: .semibold)
        static let mono = SwiftUI.Font.system(size: 11.5, weight: .regular, design: .monospaced)
    }

    // MARK: 动效
    static let chromeAnimation = Animation.easeOut(duration: 0.18)
    static let hoverAnimation = Animation.easeOut(duration: 0.12)
    enum Metric {
        static let controlHeight: CGFloat = 38
        static let iconButton: CGFloat = 34
        static let panelWidth: CGFloat = 340
        static let sourceWidth: CGFloat = 384
    }
    /// 鼠标静止多久隐藏 chrome（秒）
    static let chromeIdleSeconds: Double = 2.8
}

// MARK: - 毛玻璃浮层

extension View {
    /// 企业级浮层：ultraThinMaterial + 描边 + 柔和阴影。
    func flFloating(cornerRadius: CGFloat = FL.Radius.panel) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(FL.panelTint)
                    // 顶部内高光：企业级浮层的光感来源
                    shape.strokeBorder(
                        LinearGradient(colors: [FL.innerHighlight, .clear],
                                       startPoint: .top, endPoint: .center),
                        lineWidth: 1)
                }
            }
            .overlay(shape.strokeBorder(FL.stroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.50), radius: 28, x: 0, y: 10)
            .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 2)
    }

    /// 面板内分节卡片底。
    func flSectionCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: FL.Radius.card, style: .continuous)
        return self
            .background(FL.surface, in: shape)
            .overlay(shape.strokeBorder(FL.hairline, lineWidth: 1))
    }

    /// 控件底：半透明面 + 描边。
    func flControlBackground(selected: Bool = false, cornerRadius: CGFloat = FL.Radius.control) -> some View {
        self
            .background(selected ? FL.surfaceSelected : FL.surface,
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(selected ? FL.accent.opacity(0.55) : FL.stroke, lineWidth: 1)
            )
    }
}

/// 分节标题（面板/弹层共用）：小号大写感 + 图标，克制。
struct FLSectionHeader: View {
    let title: String
    let symbol: String
    var body: some View {
        HStack(spacing: FL.Space.sm) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FL.accent)
                .frame(width: 16)
            Text(title)
                .font(FL.Font.micro)
                .foregroundStyle(FL.textSecondary)
                .kerning(1.0)
            Spacer()
        }
    }
}

/// 带数值读数的滑杆行：标签左、数值右（等宽）、滑杆下。
struct FLSliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueText: String

    var body: some View {
        VStack(alignment: .leading, spacing: FL.Space.sm) {
            HStack {
                Text(label).font(FL.Font.body).foregroundStyle(FL.textPrimary)
                Spacer()
                Text(valueText)
                    .font(FL.Font.captionMedium.monospacedDigit())
                    .foregroundStyle(FL.accent)
                    .padding(.horizontal, FL.Space.sm)
                    .padding(.vertical, 2)
                    .background(FL.accent.opacity(0.10), in: Capsule())
            }
            Slider(value: $value, in: range, step: step)
                .controlSize(.small)
        }
    }
}

/// 开关行：标签 + 说明（可选）+ 开关。
struct FLToggleRow: View {
    let label: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: FL.Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(FL.Font.body).foregroundStyle(FL.textPrimary)
                if let detail {
                    Text(detail).font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: FL.Space.md)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

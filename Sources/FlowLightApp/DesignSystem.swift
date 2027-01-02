import SwiftUI

/// FlowLight 设计系统 —— Liquid Glass（macOS 26）· 简洁大气，控件整体小一档，见 docs/UI-DESIGN.md。
/// 原则：画面最大，控件是悬浮在画面上的玻璃胶囊；能藏就藏，大字少字，大圆角多留白。
/// 材质一律用系统 Liquid Glass（glassEffect / GlassEffectContainer），不自绘毛玻璃。
enum FL {
    // MARK: 颜色（克制：白为主，青只点选中，红只录制）
    static let accent = Color(red: 0.35, green: 0.82, blue: 0.98)          // 流光青
    static let danger = Color(red: 1.0, green: 0.27, blue: 0.23)           // #FF453A
    static let warn = Color(red: 1.0, green: 0.84, blue: 0.04)             // #FFD60A
    static let textPrimary = Color.white.opacity(0.96)
    static let textSecondary = Color.white.opacity(0.64)
    static let textTertiary = Color.white.opacity(0.40)
    static let surface = Color.white.opacity(0.08)       // 玻璃之上的次级面（面板内控件）
    static let surfaceHover = Color.white.opacity(0.13)
    static let hairline = Color.white.opacity(0.10)

    // MARK: 间距（留白放大）
    enum Space {
        static let xs: CGFloat = 3
        static let sm: CGFloat = 6
        static let md: CGFloat = 10
        static let lg: CGFloat = 12
        static let xl: CGFloat = 18
        static let xxl: CGFloat = 24
    }

    // MARK: 圆角（大圆角；胶囊用 Capsule 形状）
    enum Radius {
        static let panel: CGFloat = 22
        static let card: CGFloat = 18
        static let inner: CGFloat = 12
    }

    // MARK: 字体（大字少字；数值等宽防跳动）
    enum Font {
        static let readout = SwiftUI.Font.system(size: 27, weight: .semibold, design: .rounded).monospacedDigit()
        static let readoutUnit = SwiftUI.Font.system(size: 10.5, weight: .medium)
        static let fps = SwiftUI.Font.system(size: 17, weight: .semibold, design: .rounded).monospacedDigit()
        static let title = SwiftUI.Font.system(size: 16, weight: .semibold)
        static let headline = SwiftUI.Font.system(size: 12, weight: .semibold)
        static let body = SwiftUI.Font.system(size: 12, weight: .regular)
        static let bodyMedium = SwiftUI.Font.system(size: 12, weight: .medium)
        static let caption = SwiftUI.Font.system(size: 10.5, weight: .regular)
        static let captionMedium = SwiftUI.Font.system(size: 10.5, weight: .medium)
        static let micro = SwiftUI.Font.system(size: 9.5, weight: .semibold)
    }

    // MARK: 动效（玻璃的弹性）
    static let chromeAnimation = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let hoverAnimation = Animation.easeOut(duration: 0.12)

    enum Metric {
        static let controlHeight: CGFloat = 36
        static let iconButton: CGFloat = 36
        static let panelWidth: CGFloat = 308
        static let sourceWidth: CGFloat = 344
        static let edge: CGFloat = 20        // chrome 离窗口边的留白
    }
    /// 鼠标静止多久隐藏 chrome（秒）
    static let chromeIdleSeconds: Double = 2.8
}

// MARK: - Liquid Glass 材质

extension View {
    /// 大浮层玻璃（面板 / 读数卡）：regular 玻璃 + 轻微压暗 tint，亮画面上也读得清。
    func flGlassPanel(cornerRadius: CGFloat = FL.Radius.panel) -> some View {
        self.glassEffect(
            .regular.tint(.black.opacity(0.16)),
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
    }

    /// 悬浮胶囊玻璃（底部控制组 / 提示条）：可交互，按压有玻璃形变反馈。
    func flGlassCapsule() -> some View {
        self.glassEffect(.regular.interactive(), in: Capsule())
    }

    /// 玻璃之上的次级控件面（面板内按钮等，避免玻璃叠玻璃）。
    func flInnerSurface(cornerRadius: CGFloat = FL.Radius.inner) -> some View {
        self.background(FL.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 分节标题：小号字距 + 图标，克制。
struct FLSectionHeader: View {
    let title: String
    let symbol: String
    var body: some View {
        HStack(spacing: FL.Space.sm) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(FL.textSecondary)
                .frame(width: 14)
            Text(title)
                .font(FL.Font.micro)
                .foregroundStyle(FL.textSecondary)
                .kerning(1.2)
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
                    .foregroundStyle(FL.textSecondary)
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

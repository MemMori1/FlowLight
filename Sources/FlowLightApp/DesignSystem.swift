import SwiftUI

/// FlowLight 设计系统 —— 按 docs/UI-DESIGN.md（hig42-design / Apple HIG，macOS 26）。
/// 一条底部居中玻璃控制条；玻璃只在功能层且同组一个 GlassEffectContainer；
/// 字号用 macOS 文本样式（正文 13 / 说明 11 / 最小 10），颜色语义化、accent 克制。
enum FL {
    // MARK: 颜色（白为主；红只给录制这一个 prominent 动作；选中白药丸黑字）
    static let danger = Color(red: 1.0, green: 0.27, blue: 0.23)   // 系统红（深色）
    static let warn = Color(red: 1.0, green: 0.62, blue: 0.04)     // 系统橙，配图标+文字
    static let textPrimary = Color.white.opacity(0.96)
    static let textSecondary = Color.white.opacity(0.68)
    static let textTertiary = Color.white.opacity(0.46)
    static let selectedFill = Color.white  // 苹果音乐式实色药丸，不透、不玻璃
    static let segmentedTrack = Color.white.opacity(0.14)  // 实色灰轨道（非玻璃）
    static let selectedText = Color.black.opacity(0.86)
    static let surface = Color.white.opacity(0.08)       // popover 内次级面（非玻璃）
    static let surfaceHover = Color.white.opacity(0.13)
    static let hairline = Color.white.opacity(0.12)

    // MARK: 间距
    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
    }

    // MARK: 圆角（同心：内 = 外 − 内边距；bar 全胶囊）
    enum Radius {
        static let card: CGFloat = 18
        static let inner: CGFloat = 10
    }

    // MARK: 字体（macOS 文本样式数值；数值等宽防跳动）
    enum Font {
        static let title = SwiftUI.Font.headline                    // Bold 13
        static let body = SwiftUI.Font.body                         // 13
        static let bodyMedium = SwiftUI.Font.system(.body, weight: .medium)
        static let caption = SwiftUI.Font.caption                   // 11
        static let captionMedium = SwiftUI.Font.system(.caption, weight: .medium)
        static let fps = SwiftUI.Font.system(.title3, design: .rounded, weight: .semibold).monospacedDigit()
        static let readout = SwiftUI.Font.system(.title2, design: .rounded, weight: .semibold).monospacedDigit()
    }

    // MARK: 动效（.smooth 弹簧；Reduce Motion 时调用方降为淡入淡出）
    static let chromeAnimation = Animation.spring(response: 0.4, dampingFraction: 0.9)
    static let hoverAnimation = Animation.easeOut(duration: 0.12)

    enum Metric {
        static let barHeight: CGFloat = 52
        static let controlHeight: CGFloat = 40   // large 档，命中区 > HIG 最小 28
        static let iconButton: CGFloat = 40
        static let recordDisc: CGFloat = 28   // 录制红盘视觉尺寸（命中区仍 40）
        static let recordGlyph: CGFloat = 10  // 红盘内白点
        static let recordStop: CGFloat = 9    // 录制中停止方块
        static let segmentedPillHeight: CGFloat = 34  // 轨道内实色药丸（内缩）
        static let edge: CGFloat = 20            // bar 距窗口底边
        static let panelWidth: CGFloat = 320
        static let sourceWidth: CGFloat = 340
        static let statsWidth: CGFloat = 272
    }
    /// 鼠标静止多久隐藏 chrome（秒）
    static let chromeIdleSeconds: Double = 2.8
}

// MARK: - Liquid Glass 材质（只用在功能层）

extension View {
    /// 底部控制条本体：一片玻璃包住全部控件，控件本身不再加玻璃。
    func flGlassBar() -> some View {
        self.glassEffect(.regular.tint(.black.opacity(0.16)).interactive(), in: Capsule())
    }

    /// 读数卡 / 提示胶囊：功能层浮层玻璃（非内容卡片）。
    func flGlassCard(cornerRadius: CGFloat = FL.Radius.card) -> some View {
        self.glassEffect(
            .regular.tint(.black.opacity(0.16)),
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
    }

    /// popover 内次级面（系统材质之上，不叠玻璃）。
    func flInnerSurface(cornerRadius: CGFloat = FL.Radius.inner) -> some View {
        self.background(FL.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 分节标题：caption semibold + 字距，克制，无图标堆砌。
struct FLSectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(.caption, weight: .semibold))
            .foregroundStyle(FL.textSecondary)
            .kerning(0.8)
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
        VStack(alignment: .leading, spacing: FL.Space.xs) {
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
                .accessibilityLabel(label)
        }
        .frame(minHeight: 28)
    }
}

import SwiftUI

/// FlowLight 设计系统 —— 按 docs/UI-DESIGN.md（hig42-design / Apple HIG，macOS 26）。
/// 一条底部居中玻璃控制条；玻璃只在功能层且同组一个 GlassEffectContainer；
/// 字号用 macOS 文本样式（正文 13 / 说明 11 / 最小 10），颜色语义化、accent 克制。
enum FL {
    // MARK: 颜色（语义色优先，不硬编码系统色值；红只给录制这一个 prominent 动作）
    // 主窗口强制深色（影院黑），.primary/.secondary 在玻璃上保持 vibrancy；
    // popover 同样走语义色，跟随窗口外观，不再写死白字。
    static let danger = Color.red
    static let warn = Color.orange   // 配图标+文字，不只靠颜色
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let textTertiary = Color(nsColor: .tertiaryLabelColor)
    static let selectedFill = Color.white.opacity(0.94)  // 分段选中实色药丸（苹果音乐式）
    static let segmentedTrack = Color.primary.opacity(0.10)
    static let selectedText = Color.black.opacity(0.85)
    static let surface = Color.primary.opacity(0.06)       // popover 内次级面（非玻璃）
    static let surfaceHover = Color.primary.opacity(0.10)
    static let hairline = Color(nsColor: .separatorColor)
    /// 克制强调色：只给帧率 chip 的状态点与引擎标签，不铺满控件。
    static let accent = Color.teal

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
        static let card: CGFloat = 20
        static let inner: CGFloat = 10
    }

    // MARK: 字体（macOS 文本样式数值；数值等宽防跳动）
    enum Font {
        static let title = SwiftUI.Font.headline                    // Bold 13
        static let body = SwiftUI.Font.body                         // 13
        static let bodyMedium = SwiftUI.Font.system(.body, weight: .medium)
        static let callout = SwiftUI.Font.callout                   // 12
        static let calloutMedium = SwiftUI.Font.system(.callout, weight: .medium)
        static let calloutSemibold = SwiftUI.Font.system(.callout, weight: .semibold)
        static let caption = SwiftUI.Font.caption                   // 11
        static let captionMedium = SwiftUI.Font.system(.caption, weight: .medium)
        static let fps = SwiftUI.Font.system(.title3, design: .rounded, weight: .semibold).monospacedDigit()
        static let readout = SwiftUI.Font.system(.title3, design: .rounded, weight: .semibold).monospacedDigit()
    }

    // MARK: 动效（.smooth 弹簧；Reduce Motion 时调用方降为淡入淡出）
    static let chromeAnimation = Animation.smooth(duration: 0.35)
    static let hoverAnimation = Animation.easeOut(duration: 0.12)

    enum Metric {
        static let barHeight: CGFloat = 52
        static let controlHeight: CGFloat = 38   // extraLarge 档，命中区 > HIG 最小 28
        static let iconButton: CGFloat = 38
        static let recordDisc: CGFloat = 24   // 录制红盘视觉尺寸（命中区仍 36）
        static let recordGlyph: CGFloat = 8   // 红盘内白点
        static let recordStop: CGFloat = 8    // 录制中停止方块
        static let segmentedPillHeight: CGFloat = 32  // 轨道内实色药丸（内缩，同心）
        static let edge: CGFloat = 24            // bar 距窗口底边
        static let panelWidth: CGFloat = 300
        static let sourceWidth: CGFloat = 320
        static let statsWidth: CGFloat = 248
    }
    /// 鼠标静止多久隐藏 chrome（秒）
    static let chromeIdleSeconds: Double = 2.8
}

// MARK: - Liquid Glass 材质（只用在功能层）

extension View {
    /// 底部控制条本体：一片玻璃包住全部控件，控件本身不再加玻璃。
    func flGlassBar() -> some View {
        // 液态磨砂玻璃 + 细描边 + 柔和阴影（用户底部条 prompt：restrained premium）
        self.glassEffect(.regular.tint(.black.opacity(0.22)).interactive(), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
    }

    /// 读数卡 / 提示胶囊：功能层浮层玻璃（非内容卡片）。
    func flGlassCard(cornerRadius: CGFloat = FL.Radius.card) -> some View {
        self.glassEffect(
            .regular.tint(.black.opacity(0.22)),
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
            // 不传 step：macOS 带步进的滑杆会画刻度线（用户嫌丑）；
            // 步进改在绑定里量化，数值仍干净、轨道无刻度。
            Slider(value: Binding(
                get: { value },
                set: { value = ($0 / step).rounded() * step }
            ), in: range)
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
                .controlSize(.mini)
                .accessibilityLabel(label)
        }
        .frame(minHeight: 28)
    }
}

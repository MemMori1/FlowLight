import AppKit
import FlowLightKit
import SwiftUI

struct MetalPreviewRepresentable: NSViewRepresentable {
    let preview: MetalPreviewView
    func makeNSView(context: Context) -> NSView { preview }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// FlowLight 主界面 —— 按 docs/UI-DESIGN.md（hig42 / HIG Liquid Glass）。
/// 画面是唯一内容；全部控件归位到底部居中一条玻璃控制条（三组：
/// 源 / 插帧模式 / 状态与动作），详情从这条 bar 弹出或贴 bar 上方展开。
/// 全部功能绑定不变：源 / 插帧 / 超分 / HDR / 录制 / 音频 / 诊断。
struct RootView: View {
    @ObservedObject var model: AppModel
    let preview: MetalPreviewView

    @State private var chromeVisible = true
    @State private var showControl = false
    @State private var showSourceSwitcher = false
    @State private var showVolume = false
    @State private var hideWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            MetalPreviewRepresentable(preview: preview)
                .background(Color.black)
                .ignoresSafeArea()

            // 空状态：没选源（上次源找不到/采集卡断开）时居中引导，不再回退测试图案。
            // 常显不随 chrome 隐藏，免得黑屏不知道点哪。
            if model.selectedID.isEmpty {
                emptyState
            }

            // 底部中央列：提示（临时）/ 读数卡（可开关）/ 控制条，同一中轴。
            // 隐藏时真卸载而非 opacity 0：全屏 4K 下玻璃层留在层级里，
            // stats 每 0.5 秒发布都会触发 SwiftUI+玻璃重合成，与呈现抢 GPU
            // （2027-01-02 全屏掉帧排查）。卸载后隐藏期零 UI 开销。
            if chromeVisible {
                VStack(spacing: FL.Space.md) {
                    Spacer()
                    if let notice = model.stats.notice {
                        NoticeBanner(text: notice)
                    }
                    if model.showHUD {
                        StatsCard(stats: model.stats)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    controlBar
                }
                .padding(.horizontal, FL.Metric.edge)
                .padding(.bottom, FL.Metric.edge)
                .transition(.opacity)
            }
        }
        .frame(minWidth: 960, minHeight: 600)
        .background(Color.black)
        .preferredColorScheme(.dark)
        .onContinuousHover { phase in
            if case .active = phase { wakeChrome() }
        }
        .onAppear { model.chromeVisible = chromeVisible; scheduleHide() }
        .onChange(of: chromeVisible) { _, v in model.chromeVisible = v }
        .onChange(of: showControl) { _, _ in wakeChrome() }
        .onChange(of: showSourceSwitcher) { _, _ in wakeChrome() }
        .onChange(of: showVolume) { _, _ in wakeChrome() }
        .onChange(of: model.showHUD) { _, _ in wakeChrome() }
        // 快捷键（隐藏按钮承载，菜单快捷键仍在 AppDelegate）
        .background {
            Group {
                Button("") { showControl.toggle() }
                    .keyboardShortcut(".", modifiers: .command)
                Button("") { withAnimation(chromeAnim) { model.showHUD.toggle() } }
                    .keyboardShortcut("i", modifiers: .command)
                Button("") { model.onToggleRecord?() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("") { model.onScreenshot?() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("") {
                    if showVolume { showVolume = false }
                    else if showSourceSwitcher { showSourceSwitcher = false }
                    else if showControl { showControl = false }
                    else if model.isFullscreen { model.onToggleFullscreen?() }
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .opacity(0)
            .frame(width: 0, height: 0)
        }
    }

    private var chromeAnim: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : FL.chromeAnimation
    }

    // MARK: - chrome 自动隐藏（整条 bar 一起）

    private func wakeChrome() {
        if !chromeVisible {
            withAnimation(chromeAnim) { chromeVisible = true }
        }
        scheduleHide()
    }

    private func scheduleHide() {
        hideWork?.cancel()
        guard !showControl, !showSourceSwitcher, !showVolume else { return }
        let work = DispatchWorkItem {
            withAnimation(chromeAnim) { chromeVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + FL.chromeIdleSeconds, execute: work)
    }

    /// 引擎二选一绑定：auto 视为光流（行为一致）；选 RIFE 自动切 2×，
    /// 否则 3×/4×/自适应下 RIFE 会静默回退光流，看起来像没生效。
    private var engineSelection: Binding<String> {
        Binding(
            get: { model.interpEngine == "rife" ? "rife" : "opticalFlow" },
            set: { value in
                model.interpEngine = value
                if value == "rife", model.outputMode == "multiplier",
                   model.interpolationMode != "x2" {
                    model.interpolationMode = "x2"
                }
            }
        )
    }

    /// 特定帧率档位：当前刷新率整除档（160Hz → 160/80/40）。
    private var targetTiers: [Double] {
        FrameRatePlanner.targetTiers(displayHz: model.stats.displayHz)
    }
    private var targetSelection: Binding<String> {
        Binding(
            get: {
                let snapped = FrameRatePlanner.snappedTarget(
                    model.targetFPS, displayHz: model.stats.displayHz)
                return String(format: "%.2f", snapped)
            },
            set: { value in
                if let fps = Double(value) { model.targetFPS = fps }
            }
        )
    }

    private var selectedSource: SourceItem? {
        model.sources.first { $0.id == model.selectedID }
    }

    // MARK: - 空状态引导（未选源）

    private var emptyState: some View {
        // 标准空状态组件（HIG）：内容层不用玻璃卡片，唯一 prominent 动作「选择源」。
        ContentUnavailableView {
            Label("选择源开始", systemImage: "play.rectangle.on.rectangle")
        } description: {
            Text(emptyStateDetail)
        } actions: {
            Button {
                wakeChrome()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    showSourceSwitcher = true
                }
            } label: {
                Label("选择源", systemImage: "chevron.up.chevron.down")
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityLabel("选择源")
        }
        .frame(maxWidth: 460)
    }

    private var emptyStateDetail: String {
        if !model.lastSourceTitle.isEmpty {
            return "上次的源「\(model.lastSourceTitle)」现在找不到，打开它或接回采集卡会自动恢复，也可以手动选其他源（采集卡 / 屏幕 / 窗口）。"
        }
        return "选采集卡、屏幕或单个软件窗口（比如 Infuse），FlowLight 会对它插帧和超分显示。下次启动会自动恢复上次的源。"
    }

    // MARK: - 一条控制条（三组，一个 GlassEffectContainer，一片玻璃）

    private var controlBar: some View {
        // 三组：源 / 插帧（出帧方式菜单 + 主分段 + 引擎菜单）/ 状态与动作。
        // 出帧方式与引擎用标准菜单显示当前值，不再三组分段横排挤满 bar。
        GlassEffectContainer(spacing: FL.Space.md) {
            HStack(spacing: FL.Space.md) {
                sourceButton
                groupDivider
                outputModeMenu
                if model.outputMode == "targetFPS" {
                    SegmentedControl(
                        options: targetTiers.map {
                            (String(format: "%.2f", $0), "\(Int($0.rounded()))")
                        },
                        selection: targetSelection
                    )
                    .help("目标帧率（\(Int(model.stats.displayHz.rounded()))Hz 整除档，倍率封顶 4×）")
                    .accessibilityLabel("目标帧率")
                } else {
                    SegmentedControl(
                        options: [("auto", "自动"), ("adaptive", "自适应"), ("off", "直通"),
                                  ("x2", "2×"), ("x3", "3×"), ("x4", "4×")],
                        selection: $model.interpolationMode
                    )
                    .help("插帧模式（按倍率）")
                    .accessibilityLabel("插帧模式")
                }
                engineMenu
                groupDivider
                fpsButton
                volumeControl
                recordButton
                iconButton(symbol: model.isFullscreen
                               ? "arrow.down.right.and.arrow.up.left"
                               : "arrow.up.left.and.arrow.down.right",
                           label: model.isFullscreen ? "退出全屏" : "全屏",
                           help: "全屏（⌃⌘F / Esc 退出）") {
                    model.onToggleFullscreen?()
                }
                iconButton(symbol: "slider.horizontal.3",
                           label: "控制",
                           help: "控制（⌘.）：常用快捷；详细参数在设置中心（⌘,）",
                           active: showControl) {
                    showControl.toggle()
                }
                .popover(isPresented: $showControl, arrowEdge: .bottom) {
                    ControlPanel(model: model)
                }
            }
            .padding(.horizontal, FL.Space.lg)
            .frame(height: FL.Metric.barHeight)
            .flGlassBar()
        }
    }

    /// 出帧方式菜单：显示当前值（倍率/帧率），点开二选一（标准菜单带勾选）。
    private var outputModeMenu: some View {
        Menu {
            Picker("出帧方式", selection: $model.outputMode) {
                Text("按倍率").tag("multiplier")
                Text("按特定帧率").tag("targetFPS")
            }
        } label: {
            barMenuLabel(model.outputMode == "targetFPS" ? "帧率" : "倍率")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("出帧方式：按倍率 / 按特定帧率（显示器整除档）")
        .accessibilityLabel("出帧方式：\(model.outputMode == "targetFPS" ? "按特定帧率" : "按倍率")")
    }

    /// 引擎菜单：显示当前引擎（光流/RIFE），选 RIFE 自动切 2×（见 engineSelection）。
    private var engineMenu: some View {
        Menu {
            Picker("插帧引擎", selection: engineSelection) {
                Text("光流").tag("opticalFlow")
                Text("RIFE 神经").tag("rife")
            }
        } label: {
            // 引擎标签 chip：状态点 + 名称 + chevron，胶囊面与分段同圆角语言
            HStack(spacing: 6) {
                Circle().fill(FL.accent).frame(width: 6, height: 6)
                Text(model.interpEngine == "rife" ? "RIFE" : "光流")
                    .font(FL.Font.calloutMedium)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(FL.textTertiary)
            }
            .foregroundStyle(FL.textPrimary)
            .padding(.horizontal, FL.Space.md)
            .frame(height: FL.Metric.controlHeight)
            .background(FL.surface, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("插帧引擎：光流（LLFI / MetalFlow）/ RIFE 神经插帧（仅 2× SDR，选它自动切 2×）")
        .accessibilityLabel("插帧引擎：\(model.interpEngine == "rife" ? "RIFE" : "光流")")
    }

    private func barMenuLabel(_ title: String) -> some View {
        HStack(spacing: 3) {
            Text(title).font(FL.Font.calloutMedium)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(FL.textTertiary)
        }
        .foregroundStyle(FL.textPrimary)
        .padding(.horizontal, FL.Space.sm)
        .frame(height: FL.Metric.controlHeight)
        .contentShape(Capsule())
    }

    private var groupDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.10))
            .frame(width: 1, height: 28)
    }

    // ① 源
    private var sourceButton: some View {
        Button {
            showSourceSwitcher.toggle()
        } label: {
            HStack(spacing: FL.Space.md) {
                Image(systemName: selectedSource?.kind.symbol ?? "play.rectangle.on.rectangle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(FL.textSecondary)
                // 媒体标签：源名（主）+ 入帧/刷新率（次，低透明度），层级分明
                VStack(alignment: .leading, spacing: 1) {
                    Text(selectedSource?.title ?? "选择源")
                        .font(FL.Font.calloutMedium)
                        .lineLimit(1)
                    Text(selectedSource == nil
                         ? "采集卡 / 屏幕 / 窗口"
                         : "入 \(Int(model.stats.inFPS.rounded())) fps · \(Int(model.stats.displayHz.rounded()))Hz")
                        .font(FL.Font.caption)
                        .foregroundStyle(FL.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: 150, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FL.textTertiary)
            }
            .foregroundStyle(FL.textPrimary)
            .padding(.horizontal, FL.Space.md)
            .frame(height: FL.Metric.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("切换源（采集卡 / 屏幕 / 窗口）")
        .accessibilityLabel("源：\(selectedSource?.title ?? "未选择")")
        .popover(isPresented: $showSourceSwitcher, arrowEdge: .bottom) {
            SourceSwitcher(model: model) { showSourceSwitcher = false }
        }
    }

    // ③ 状态：fps（点击展开读数卡）
    private var fpsButton: some View {
        Button {
            withAnimation(chromeAnim) { model.showHUD.toggle() }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(Int(model.stats.outFPS.rounded()))")
                    .font(FL.Font.fps)
                Text("fps").font(FL.Font.captionMedium)
                    .foregroundStyle(FL.textSecondary)
            }
            .foregroundStyle(FL.textPrimary)
            .padding(.horizontal, FL.Space.md)
            .frame(height: FL.Metric.controlHeight)
            .background(FL.surface, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("出帧帧率 · 点击展开读数（⌘I）")
        .accessibilityLabel("出帧 \(Int(model.stats.outFPS.rounded())) fps，展开读数")
    }

    // ③ 音量：底部条只留一个喇叭圆钮（与全屏/控制同规格），点开向上弹
    // 紧凑 popover 调滑杆——常驻滑杆把 bar 撑宽且与分段控件抢视觉（用户反馈丑）。
    private var volumeBinding: Binding<Double> {
        Binding(
            get: { model.sourceMuted ? 0 : model.sourceVolume },
            set: { value in
                model.sourceVolume = (value / 0.05).rounded() * 0.05
                if value > 0 { model.sourceMuted = false }
            }
        )
    }
    private var volumePercent: Int {
        Int(((model.sourceMuted ? 0 : model.sourceVolume) * 100).rounded())
    }
    private var volumeSymbol: String {
        if model.sourceMuted || model.sourceVolume <= 0 { return "speaker.slash.fill" }
        if model.sourceVolume < 0.5 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }
    private var volumeControl: some View {
        Button {
            showVolume.toggle()
        } label: {
            Image(systemName: volumeSymbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(showVolume ? FL.textPrimary : FL.textSecondary)
                .frame(width: FL.Metric.iconButton, height: FL.Metric.iconButton)
                .background(showVolume ? FL.surfaceHover : Color.clear, in: Circle())
                .contentShape(Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .help("音量 \(volumePercent)%（点击调节）")
        .accessibilityLabel("音量")
        .accessibilityValue("\(volumePercent)%")
        .popover(isPresented: $showVolume, arrowEdge: .bottom) {
            volumePopover
        }
    }

    private var volumePopover: some View {
        VStack(alignment: .leading, spacing: FL.Space.sm) {
            HStack {
                Text("源音量").font(FL.Font.title).foregroundStyle(FL.textPrimary)
                Spacer()
                Text("\(volumePercent)%")
                    .font(FL.Font.captionMedium.monospacedDigit())
                    .foregroundStyle(FL.textSecondary)
            }
            HStack(spacing: FL.Space.sm) {
                Button {
                    model.sourceMuted.toggle()
                } label: {
                    Image(systemName: volumeSymbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(model.sourceMuted ? FL.danger : FL.textSecondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help(model.sourceMuted ? "取消静音" : "静音")
                .accessibilityLabel(model.sourceMuted ? "取消静音" : "静音")
                Slider(value: volumeBinding, in: 0...1.5)  // 无 step=无刻度，5% 量化在 volumeBinding
                    .controlSize(.small)
                    .accessibilityLabel("源音量")
                    .accessibilityValue("\(volumePercent)%")
            }
        }
        .padding(FL.Space.lg)
        .frame(width: 260)
    }

    // ③ 唯一 prominent 动作：录制
    private var recordButton: some View {
        Button {
            model.onToggleRecord?()
        } label: {
            HStack(spacing: FL.Space.sm) {
                ZStack {
                    Circle()
                        .fill(model.isRecording ? FL.danger : FL.danger.opacity(0.9))
                        .frame(width: FL.Metric.recordDisc, height: FL.Metric.recordDisc)
                    if model.isRecording {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white)
                            .frame(width: FL.Metric.recordStop, height: FL.Metric.recordStop)
                    } else {
                        Circle().fill(Color.white).frame(width: FL.Metric.recordGlyph, height: FL.Metric.recordGlyph)
                    }
                }
                .frame(width: FL.Metric.controlHeight, height: FL.Metric.controlHeight)
                if model.isRecording {
                    Text("REC")
                        .font(.system(.caption, weight: .bold).monospacedDigit())
                        .foregroundStyle(FL.textPrimary)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(model.isRecording ? "停止录制（⌘R）" : "开始录制（⌘R）")
        .accessibilityLabel(model.isRecording ? "停止录制" : "开始录制")
    }

    private func iconButton(symbol: String, label: String, help: String,
                            active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? FL.textPrimary : FL.textSecondary)
                .frame(width: FL.Metric.iconButton, height: FL.Metric.iconButton)
                .background(active ? FL.surfaceHover : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }
}

// MARK: - 小组件

/// 分段控件：苹果音乐式——实色灰轨道 + 内缩实色白药丸（轻阴影），不用玻璃、不用半透。
private struct SegmentedControl: View {
    let options: [(String, String)]
    @Binding var selection: String
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                Button {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.12)
                                                : .spring(response: 0.35, dampingFraction: 0.9)) {
                        selection = value
                    }
                } label: {
                    Text(label)
                        .font(selection == value
                              ? FL.Font.calloutSemibold
                              : FL.Font.calloutMedium)
                        .foregroundStyle(selection == value ? FL.selectedText : FL.textSecondary)
                        .padding(.horizontal, FL.Space.sm)
                        .frame(minWidth: 40)
                        .frame(height: FL.Metric.controlHeight)
                        .background {
                            if selection == value {
                                Capsule()
                                    .fill(FL.selectedFill)
                                    .frame(height: FL.Metric.segmentedPillHeight)
                                    .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .padding(.horizontal, 3)
        .background(FL.segmentedTrack, in: Capsule())
    }
}

private struct NoticeBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: FL.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(FL.warn)
            Text(text)
                .font(FL.Font.bodyMedium)
                .foregroundStyle(FL.textPrimary)
                .lineLimit(2)
        }
        .padding(.horizontal, FL.Space.lg)
        .padding(.vertical, FL.Space.sm)
        .flGlassCard(cornerRadius: 999)
        .frame(maxWidth: 560)
    }
}

// MARK: - 读数卡（贴 bar 上方居中）

private struct StatsCard: View {
    let stats: PipelineStats

    var body: some View {
        VStack(alignment: .leading, spacing: FL.Space.sm) {
            HStack(alignment: .top, spacing: FL.Space.lg) {
                readout(value: "\(Int(stats.outFPS.rounded()))", unit: "fps", label: "出帧")
                readout(value: String(format: "%.1f", stats.interpP50Ms), unit: "ms", label: "插帧 p50")
            }
            HStack(alignment: .top, spacing: FL.Space.lg) {
                readout(value: "\(stats.dropped)", unit: "", label: "丢帧")
                readout(value: String(format: "%.1f", stats.gpuMs), unit: "ms", label: "GPU")
            }
            Divider()
            Text("入 \(Int(stats.inFPS.rounded())) · \(Int(stats.displayHz.rounded()))Hz · 延迟 \(String(format: "%.1f", stats.presentLatencyMs))ms")
                .font(FL.Font.caption.monospacedDigit())
                .foregroundStyle(FL.textSecondary)
                .lineLimit(1)
            Text("\(stats.modeLabel) · \(stats.planLabel)")
                .font(FL.Font.caption)
                .foregroundStyle(FL.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(FL.Space.md)
        .frame(width: FL.Metric.statsWidth, alignment: .leading)
        .flGlassCard()
    }

    private func readout(value: String, unit: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(FL.Font.readout).foregroundStyle(FL.textPrimary)
                if !unit.isEmpty {
                    Text(unit).font(FL.Font.captionMedium).foregroundStyle(FL.textTertiary)
                }
            }
            Text(label).font(FL.Font.caption).foregroundStyle(FL.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 源切换器（popover，系统材质）

private struct SourceSwitcher: View {
    @ObservedObject var model: AppModel
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("源").font(FL.Font.title).foregroundStyle(FL.textPrimary)
                Spacer()
                Text("\(model.sources.count) 个可用")
                    .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
            }
            .padding(.horizontal, FL.Space.lg)
            .padding(.top, FL.Space.lg)
            .padding(.bottom, FL.Space.md)

            if !model.hasCaptureCard {
                HStack(alignment: .top, spacing: FL.Space.md) {
                    Image(systemName: "cable.connector.slash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(FL.warn)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未检测到采集卡").font(FL.Font.bodyMedium).foregroundStyle(FL.textPrimary)
                        Text("接上 HDMI 采集卡后会自动出现。现在可先选窗口或屏幕源。")
                            .font(FL.Font.caption).foregroundStyle(FL.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(FL.Space.md)
                .flInnerSurface()
                .padding(.horizontal, FL.Space.lg)
                .padding(.bottom, FL.Space.sm)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: FL.Space.lg) {
                    ForEach([SourceKind.capture, .screen, .window], id: \.groupTitle) { kind in
                        let items = model.sources(of: kind)
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: FL.Space.xs) {
                                FLSectionHeader(title: kind.groupTitle)
                                    .padding(.horizontal, FL.Space.sm)
                                ForEach(items) { item in
                                    SourceRow(item: item, selected: model.selectedID == item.id) {
                                        model.selectedID = item.id
                                        dismiss()
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, FL.Space.lg)
                .padding(.bottom, FL.Space.lg)
            }
            .frame(maxHeight: 460)
        }
        .frame(width: FL.Metric.sourceWidth)
    }
}

private struct SourceRow: View {
    let item: SourceItem
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: FL.Space.md) {
                Image(systemName: item.kind.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? FL.textPrimary : FL.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(selected ? FL.surfaceHover : FL.surface, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(FL.Font.bodyMedium)
                        .foregroundStyle(FL.textPrimary)
                        .lineLimit(1)
                    Text(item.subtitle)
                        .font(FL.Font.caption)
                        .foregroundStyle(FL.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: FL.Space.sm)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(FL.textPrimary)
                }
            }
            .padding(.horizontal, FL.Space.md)
            .frame(height: 44)
            .background(selected ? FL.surfaceHover : (hovering ? FL.surface : Color.clear),
                        in: RoundedRectangle(cornerRadius: FL.Radius.inner, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering in withAnimation(FL.hoverAnimation) { self.hovering = hovering } }
    }
}

// MARK: - 控制 popover（只留常用快捷；详细参数全在设置中心 ⌘,，不重复）

private struct ControlPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: FL.Space.lg) {
            HStack {
                Text("控制").font(FL.Font.title).foregroundStyle(FL.textPrimary)
                Spacer()
                Text("v\(model.appVersion)")
                    .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
            }

            // 当前源与链路（只读信息，不是设置项）
            VStack(alignment: .leading, spacing: 2) {
                Text(model.stats.sourceLabel)
                    .font(FL.Font.bodyMedium).foregroundStyle(FL.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(model.stats.modeLabel) · \(model.hdrChain)")
                    .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            // 常用快捷开关（看片时顺手切；强度/滑杆等详细参数在设置中心）
            VStack(alignment: .leading, spacing: FL.Space.md) {
                FLToggleRow(label: "MetalFX 超分",
                            detail: "预览像素大于源时真放大",
                            isOn: $model.metalFX)
                FLToggleRow(label: "HDR→SDR 色调映射",
                            isOn: $model.toneMapHDR)
                FLToggleRow(label: "显示读数卡",
                            isOn: $model.showHUD)
            }

            Divider()

            HStack(spacing: FL.Space.sm) {
                quickButton("截图", symbol: "camera") { model.onScreenshot?() }
                quickButton("保存回溯", symbol: "clock.arrow.circlepath") { model.onSaveReplay?() }
            }

            Button {
                model.onOpenSettings?()
            } label: {
                Label("设置…（⌘,）", systemImage: "gearshape")
                    .font(FL.Font.bodyMedium)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .accessibilityLabel("打开设置中心")

            Text("详细参数在设置中心：插帧 / 超分 / 滤镜 / HDR 观感 / 录制 / 音频混音 / 配置文件 / 全局热键 / 能力自检。")
                .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(FL.Space.lg)
        .frame(width: FL.Metric.panelWidth)
    }

    private func quickButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(FL.Font.bodyMedium)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .accessibilityLabel(title)
    }
}

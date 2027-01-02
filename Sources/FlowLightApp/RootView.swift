import AppKit
import FlowLightKit
import SwiftUI

struct MetalPreviewRepresentable: NSViewRepresentable {
    let preview: MetalPreviewView
    func makeNSView(context: Context) -> NSView { preview }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// FlowLight 主界面：Liquid Glass（macOS 26）· 简洁大气（见 docs/UI-DESIGN.md）。
/// 画面全屏最大；控件是悬浮玻璃胶囊，鼠标静止自动隐藏。无顶栏、无压暗渐变。
/// 全部功能绑定不变：源 / 插帧 / 超分 / HDR / 录制 / 音频 / 诊断。
struct RootView: View {
    @ObservedObject var model: AppModel
    let preview: MetalPreviewView

    @State private var chromeVisible = true
    @State private var showPanel = false
    @State private var showSourceSwitcher = false
    @State private var hideWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            MetalPreviewRepresentable(preview: preview)
                .background(Color.black)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部：左源信息（纯文字），右玻璃圆钮
                HStack(alignment: .top, spacing: FL.Space.md) {
                    sourceInfo
                    Spacer()
                    topButtons
                }
                .padding(.horizontal, FL.Metric.edge)
                .padding(.top, FL.Metric.edge)

                HStack(alignment: .top, spacing: FL.Space.lg) {
                    if model.showHUD {
                        StatsCard(stats: model.stats, chain: model.hdrChain)
                    }
                    Spacer()
                    if showPanel {
                        InspectorPanel(model: model)
                            .transition(panelTransition)
                    }
                }
                .padding(.horizontal, FL.Metric.edge)
                .padding(.top, FL.Space.lg)

                Spacer()

                if let notice = model.stats.notice {
                    NoticeBanner(text: notice)
                        .padding(.bottom, FL.Space.md)
                }
                controlBar
                    .padding(.horizontal, FL.Metric.edge)
                    .padding(.bottom, FL.Metric.edge)
            }
            .opacity(chromeVisible ? 1 : 0)
            .scaleEffect(chromeVisible || reduceMotion ? 1 : 0.995)
            .allowsHitTesting(chromeVisible)
        }
        .frame(minWidth: 960, minHeight: 600)
        .background(Color.black)
        .preferredColorScheme(.dark)
        .tint(FL.accent)
        .onContinuousHover { phase in
            if case .active = phase { wakeChrome() }
        }
        .onAppear { scheduleHide() }
        .onChange(of: showPanel) { _, _ in wakeChrome() }
        .onChange(of: showSourceSwitcher) { _, _ in wakeChrome() }
        // 快捷键（隐藏按钮承载，菜单快捷键仍在 AppDelegate）
        .background {
            Group {
                Button("") { withAnimation(chromeAnim) { showPanel.toggle() } }
                    .keyboardShortcut(".", modifiers: .command)
                Button("") { model.showHUD.toggle() }
                    .keyboardShortcut("i", modifiers: .command)
                Button("") { model.onToggleRecord?() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("") { model.onScreenshot?() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("") {
                    if showSourceSwitcher { showSourceSwitcher = false }
                    else if showPanel { withAnimation(chromeAnim) { showPanel = false } }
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

    private var panelTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .move(edge: .trailing).combined(with: .opacity)
    }

    // MARK: - chrome 自动隐藏

    private func wakeChrome() {
        if !chromeVisible {
            withAnimation(chromeAnim) { chromeVisible = true }
        }
        scheduleHide()
    }

    private func scheduleHide() {
        hideWork?.cancel()
        // 面板/弹层打开时不隐藏
        guard !showPanel, !showSourceSwitcher else { return }
        let work = DispatchWorkItem {
            withAnimation(chromeAnim) { chromeVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + FL.chromeIdleSeconds, execute: work)
    }

    // MARK: - 顶部

    private var selectedSource: SourceItem? {
        model.sources.first { $0.id == model.selectedID }
    }

    /// 左上纯文字：源名 + 模式 · 计划（+录制状态），靠文字阴影可读，不占玻璃。
    private var sourceInfo: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: FL.Space.sm) {
                Text(selectedSource?.title ?? model.stats.sourceLabel)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FL.textPrimary)
                    .lineLimit(1)
                if model.isRecording {
                    HStack(spacing: 5) {
                        Circle().fill(FL.danger).frame(width: 7, height: 7)
                        Text("REC")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(FL.textPrimary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .glassEffect(.regular.tint(FL.danger.opacity(0.35)), in: Capsule())
                }
            }
            Text("\(model.stats.modeLabel) · \(model.stats.planLabel)")
                .font(FL.Font.caption)
                .foregroundStyle(FL.textSecondary)
                .lineLimit(1)
        }
        .shadow(color: .black.opacity(0.55), radius: 8, y: 1)
        .frame(maxWidth: 360, alignment: .leading)
    }

    private var topButtons: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                GlassIconButton(symbol: "gauge.with.dots.needle.50percent",
                                help: "读数（⌘I）", active: model.showHUD) {
                    model.showHUD.toggle()
                }
                GlassIconButton(symbol: "slider.horizontal.3",
                                help: "控制面板（⌘.）", active: showPanel) {
                    withAnimation(chromeAnim) { showPanel.toggle() }
                }
                GlassIconButton(symbol: model.isFullscreen
                                    ? "arrow.down.right.and.arrow.up.left"
                                    : "arrow.up.left.and.arrow.down.right",
                                help: "全屏（⌥⌘F / Esc 退出）", active: model.isFullscreen) {
                    model.onToggleFullscreen?()
                }
            }
        }
    }

    // MARK: - 底部悬浮玻璃胶囊组

    private var controlBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                sourceCapsule
                SegmentedControl(
                    options: [("auto", "自动"), ("adaptive", "自适应"), ("off", "直通"),
                              ("x2", "2×"), ("x3", "3×"), ("x4", "4×")],
                    selection: $model.interpolationMode,
                    onGlass: true
                )
                .help("插帧模式")
                qualityCapsule
                Spacer(minLength: 0)
                fpsCapsule
                recordButton
            }
        }
    }

    private var sourceCapsule: some View {
        Button {
            showSourceSwitcher.toggle()
        } label: {
            HStack(spacing: FL.Space.sm) {
                Image(systemName: selectedSource?.kind.symbol ?? "square.grid.3x3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FL.accent)
                Text(selectedSource?.title ?? "选择源")
                    .font(FL.Font.bodyMedium)
                    .foregroundStyle(FL.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: 112, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(FL.textTertiary)
            }
            .padding(.horizontal, FL.Space.lg)
            .frame(height: FL.Metric.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .flGlassCapsule()
        .help("切换源（采集卡 / 屏幕 / 窗口 / 测试图案）")
        .popover(isPresented: $showSourceSwitcher, arrowEdge: .bottom) {
            SourceSwitcher(model: model) { showSourceSwitcher = false }
        }
    }

    /// 超分 + HDR 一组玻璃胶囊，选中态白药丸。
    private var qualityCapsule: some View {
        HStack(spacing: 2) {
            capsuleToggle(symbol: "sparkles", label: "超分", isOn: model.metalFX,
                          help: "MetalFX 超分") {
                model.metalFX.toggle()
            }
            capsuleToggle(symbol: "sun.max", label: "HDR", isOn: model.toneMapHDR,
                          help: "HDR 观感（参考白 / 峰值 / 曝光）") {
                withAnimation(chromeAnim) { showPanel = true }
            }
        }
        .padding(3)
        .flGlassCapsule()
    }

    private func capsuleToggle(symbol: String, label: String, isOn: Bool,
                               help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                Text(label).font(FL.Font.bodyMedium)
            }
            .foregroundStyle(isOn ? Color.black.opacity(0.85) : FL.textPrimary)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(isOn ? Color.white.opacity(0.92) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var fpsCapsule: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(Int(model.stats.outFPS.rounded()))")
                .font(FL.Font.fps)
                .foregroundStyle(FL.textPrimary)
            Text("fps").font(FL.Font.readoutUnit).foregroundStyle(FL.textSecondary)
            Text("· \(String(format: "%.1f", model.stats.interpP50Ms))ms")
                .font(FL.Font.caption.monospacedDigit())
                .foregroundStyle(FL.textSecondary)
        }
        .padding(.horizontal, FL.Space.lg)
        .frame(height: FL.Metric.controlHeight)
        .flGlassCapsule()
        .help("出帧帧率 · 插帧 p50 延迟")
    }

    private var recordButton: some View {
        Button {
            model.onToggleRecord?()
        } label: {
            ZStack {
                if model.isRecording {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                } else {
                    Circle().fill(FL.danger).frame(width: 16, height: 16)
                }
            }
            .frame(width: 42, height: 42)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(
            model.isRecording
                ? .regular.tint(FL.danger.opacity(0.55)).interactive()
                : .regular.interactive(),
            in: Circle()
        )
        .help(model.isRecording ? "停止录制（⌘R）" : "开始录制（⌘R）")
    }
}

// MARK: - 小组件

private struct GlassIconButton: View {
    let symbol: String
    let help: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? FL.accent : FL.textPrimary)
                .frame(width: FL.Metric.iconButton, height: FL.Metric.iconButton)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(
            active ? .regular.tint(FL.accent.opacity(0.28)).interactive()
                   : .regular.interactive(),
            in: Circle()
        )
        .help(help)
    }
}

/// 分段控件：玻璃胶囊轨道（或面板内次级面），选中白药丸滑动。
private struct SegmentedControl: View {
    let options: [(String, String)]
    @Binding var selection: String
    var onGlass = false
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        selection = value
                    }
                } label: {
                    Text(label)
                        .font(FL.Font.bodyMedium)
                        .foregroundStyle(selection == value ? Color.black.opacity(0.85) : FL.textSecondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 36)
                        .frame(height: 30)
                        .background {
                            if selection == value {
                                Capsule()
                                    .fill(Color.white.opacity(0.92))
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .modifier(SegmentedTrack(onGlass: onGlass))
    }
}

private struct SegmentedTrack: ViewModifier {
    let onGlass: Bool
    func body(content: Content) -> some View {
        if onGlass {
            content.flGlassCapsule()
        } else {
            content.background(FL.surface, in: Capsule())
        }
    }
}

private struct NoticeBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: FL.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FL.warn)
            Text(text)
                .font(FL.Font.captionMedium)
                .foregroundStyle(FL.textPrimary)
                .lineLimit(2)
        }
        .padding(.horizontal, FL.Space.lg)
        .padding(.vertical, 8)
        .glassEffect(.regular.tint(FL.warn.opacity(0.18)), in: Capsule())
        .frame(maxWidth: 560)
    }
}

// MARK: - 读数卡

private struct StatsCard: View {
    let stats: PipelineStats
    let chain: String

    // 小巧玻璃卡：2×2 关键数字 + 一行次级，不做横幅
    var body: some View {
        VStack(alignment: .leading, spacing: FL.Space.md) {
            HStack(alignment: .top, spacing: FL.Space.xl) {
                readout(value: "\(Int(stats.outFPS.rounded()))", unit: "fps", label: "出帧", tint: FL.textPrimary)
                readout(value: String(format: "%.1f", stats.interpP50Ms), unit: "ms", label: "插帧 p50", tint: FL.accent)
            }
            HStack(alignment: .top, spacing: FL.Space.xl) {
                readout(value: "\(stats.dropped)", unit: "", label: "丢帧",
                        tint: stats.dropped > 0 ? FL.warn : FL.textPrimary)
                readout(value: String(format: "%.1f", stats.gpuMs), unit: "ms", label: "GPU", tint: FL.textPrimary)
            }
            Text("入 \(Int(stats.inFPS.rounded())) · \(Int(stats.displayHz.rounded()))Hz · 延迟 \(String(format: "%.1f", stats.presentLatencyMs))ms")
                .font(FL.Font.caption.monospacedDigit())
                .foregroundStyle(FL.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, FL.Space.lg)
        .padding(.vertical, FL.Space.md)
        .frame(width: 196, alignment: .leading)
        .flGlassPanel(cornerRadius: FL.Radius.card)
    }

    private func readout(value: String, unit: String, label: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(tint)
                if !unit.isEmpty {
                    Text(unit).font(FL.Font.readoutUnit).foregroundStyle(FL.textTertiary)
                }
            }
            Text(label).font(FL.Font.micro).kerning(0.6).foregroundStyle(FL.textTertiary)
        }
        .frame(width: 72, alignment: .leading)
    }
}

// MARK: - 源切换器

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
            .padding(.horizontal, FL.Space.xl)
            .padding(.top, FL.Space.xl)
            .padding(.bottom, FL.Space.md)

            if !model.hasCaptureCard {
                HStack(alignment: .top, spacing: FL.Space.md) {
                    Image(systemName: "cable.connector.slash")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FL.warn)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未检测到采集卡").font(FL.Font.headline).foregroundStyle(FL.textPrimary)
                        Text("接上 HDMI 采集卡后会自动出现。现在可用窗口、屏幕或测试图案验证全链路。")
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
                    ForEach([SourceKind.capture, .screen, .window, .test], id: \.groupTitle) { kind in
                        let items = model.sources(of: kind)
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: FL.Space.xs) {
                                FLSectionHeader(title: kind.groupTitle, symbol: kind.symbol)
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
                .padding(.bottom, FL.Space.xl)
            }
            .frame(maxHeight: 460)
        }
        .frame(width: FL.Metric.sourceWidth)
        .preferredColorScheme(.dark)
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
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? FL.accent : FL.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(selected ? FL.accent.opacity(0.16) : FL.surface, in: Circle())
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
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(FL.accent)
                }
            }
            .padding(.horizontal, FL.Space.md)
            .frame(height: 46)
            .background(selected ? FL.surfaceHover : (hovering ? FL.surface : Color.clear),
                        in: RoundedRectangle(cornerRadius: FL.Radius.inner, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in withAnimation(FL.hoverAnimation) { self.hovering = hovering } }
    }
}

// MARK: - 右侧面板（高级参数）

private struct InspectorPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FL.Space.xl) {
                HStack {
                    Text("控制").font(FL.Font.title).foregroundStyle(FL.textPrimary)
                    Spacer()
                    Text("v\(model.appVersion)")
                        .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                }

                panelSection(title: "插帧", symbol: "film.stack") {
                    SegmentedControl(
                        options: [("auto", "自动"), ("adaptive", "自适应"), ("off", "直通"),
                                  ("x2", "2×"), ("x3", "3×"), ("x4", "4×")],
                        selection: $model.interpolationMode
                    )
                    Text("自动选整数倍率；自适应把目标帧率填到刷新率（最高源 4×，60fps 源封顶 120fps），实际倍率与目标看左上；强制 2×/3×/4× 预算不足时自动降级不黑屏。")
                        .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().overlay(FL.hairline)

                panelSection(title: "画质", symbol: "sparkles") {
                    FLToggleRow(label: "MetalFX 超分",
                                detail: "预览像素大于源时真放大，等比呈现不拉伸",
                                isOn: $model.metalFX)
                    HStack {
                        Text("呈现链路").font(FL.Font.body).foregroundStyle(FL.textPrimary)
                        Spacer()
                        Text(model.hdrChain)
                            .font(FL.Font.captionMedium.monospacedDigit())
                            .foregroundStyle(FL.accent)
                            .multilineTextAlignment(.trailing)
                    }
                    FLToggleRow(label: "读数卡", detail: "出帧 / p50 / 丢帧 / GPU 大字读数",
                                isOn: $model.showHUD)
                }

                Divider().overlay(FL.hairline)

                panelSection(title: "HDR 观感", symbol: "sun.max") {
                    FLToggleRow(label: "HDR→SDR 色调映射", isOn: $model.toneMapHDR)
                    FLSliderRow(label: "参考白", value: $model.hdrWhiteNits,
                                range: 80...400, step: 1,
                                valueText: "\(Int(model.hdrWhiteNits)) nit")
                    FLSliderRow(label: "高光峰值", value: $model.hdrPeakNits,
                                range: 400...4000, step: 50,
                                valueText: "\(Int(model.hdrPeakNits)) nit")
                    FLSliderRow(label: "曝光", value: $model.hdrExposure,
                                range: 0.5...2.0, step: 0.05,
                                valueText: String(format: "%.2f×", model.hdrExposure))
                    HStack(spacing: FL.Space.sm) {
                        presetButton("柔和", "160/600") { setHDR(160, 600, 1.0) }
                        presetButton("标准", "203/1000") { setHDR(203, 1000, 1.0) }
                        presetButton("明亮", "300/2000") { setHDR(300, 2000, 1.1) }
                    }
                }

                Divider().overlay(FL.hairline)

                panelSection(title: "录制", symbol: "record.circle") {
                    pickerRow(label: "编码", selection: $model.codec,
                              options: [("hevc", "HEVC"), ("proRes422HQ", "ProRes 422 HQ"), ("proRes422", "ProRes 422")])
                    pickerRow(label: "录制源", selection: $model.recordSource,
                              options: [("capture", "采集源"), ("display", "显示输出（插帧后）")])
                    Button {
                        model.onToggleRecord?()
                    } label: {
                        Label(model.isRecording ? "停止录制" : "开始录制",
                              systemImage: model.isRecording ? "stop.circle.fill" : "record.circle")
                            .font(FL.Font.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(model.isRecording ? FL.danger : FL.accent)
                    Button {
                        model.onScreenshot?()
                    } label: {
                        Label("截图（当前帧）", systemImage: "camera")
                            .font(FL.Font.bodyMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                    }
                    .buttonStyle(.glass)
                }

                Divider().overlay(FL.hairline)

                panelSection(title: "音频", symbol: "speaker.wave.2") {
                    HStack {
                        Text("偏移").font(FL.Font.body).foregroundStyle(FL.textPrimary)
                        Spacer()
                        Stepper("\(model.audioOffset) ms",
                                value: $model.audioOffset, in: -200...200, step: 20)
                            .font(FL.Font.captionMedium.monospacedDigit())
                            .fixedSize()
                    }
                }

                Divider().overlay(FL.hairline)

                panelSection(title: "诊断", symbol: "stethoscope") {
                    Button {
                        model.onSelfCheck?()
                    } label: {
                        Label("运行能力自检", systemImage: "stethoscope")
                            .font(FL.Font.bodyMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                    }
                    .buttonStyle(.glass)
                    Text("首次约 40 秒，之后走缓存。")
                        .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                }
            }
            .padding(FL.Space.xl)
        }
        .frame(width: FL.Metric.panelWidth)
        .frame(maxHeight: 760)
        .flGlassPanel()
    }

    private func panelSection<Content: View>(title: String, symbol: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: FL.Space.md) {
            FLSectionHeader(title: title, symbol: symbol)
            content()
        }
    }

    private func presetButton(_ name: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(name).font(FL.Font.bodyMedium).foregroundStyle(FL.textPrimary)
                Text(detail).font(FL.Font.caption.monospacedDigit()).foregroundStyle(FL.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: FL.Radius.inner, style: .continuous))
        }
        .buttonStyle(.plain)
        .flInnerSurface()
    }

    private func pickerRow(label: String, selection: Binding<String>,
                           options: [(String, String)]) -> some View {
        HStack {
            Text(label).font(FL.Font.body).foregroundStyle(FL.textPrimary)
            Spacer()
            Picker(label, selection: selection) {
                ForEach(options, id: \.0) { value, title in
                    Text(title).tag(value)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }

    private func setHDR(_ white: Double, _ peak: Double, _ exposure: Double) {
        model.hdrWhiteNits = white
        model.hdrPeakNits = peak
        model.hdrExposure = exposure
    }
}

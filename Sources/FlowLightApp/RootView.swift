import AppKit
import FlowLightKit
import SwiftUI

struct MetalPreviewRepresentable: NSViewRepresentable {
    let preview: MetalPreviewView
    func makeNSView(context: Context) -> NSView { preview }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// FlowLight 主界面：影院黑 · 企业级（见 docs/UI-DESIGN.md）。
/// 全屏画面 + 浮动 chrome（顶栏 / 读数卡 / 底部控制条 / 右侧面板），鼠标静止自动隐藏。
/// 全部功能绑定与旧三栏版一致：源 / 插帧 / 超分 / HDR / 录制 / 音频 / 诊断。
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

            // 顶部渐变压暗，保证顶栏可读（不挡画面主体）
            VStack {
                LinearGradient(colors: [.black.opacity(0.62), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.62)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 132)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .opacity(chromeVisible ? 1 : 0)

            VStack(spacing: 0) {
                topBar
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
                .padding(.horizontal, FL.Space.xl)
                .padding(.top, FL.Space.lg)
                Spacer()
                if let notice = model.stats.notice {
                    NoticeBanner(text: notice)
                        .padding(.bottom, FL.Space.md)
                }
                controlBar
                    .padding(.horizontal, FL.Space.xl)
                    .padding(.bottom, FL.Space.xl)
            }
            .opacity(chromeVisible ? 1 : 0)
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

    // MARK: - 顶栏

    private var selectedSource: SourceItem? {
        model.sources.first { $0.id == model.selectedID }
    }

    private var topBar: some View {
        HStack(spacing: FL.Space.md) {
            HStack(spacing: FL.Space.sm) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FL.accent)
                Text("FlowLight")
                    .font(FL.Font.brand)
                    .foregroundStyle(FL.textPrimary)
                Text("流光")
                    .font(FL.Font.caption)
                    .foregroundStyle(FL.textTertiary)
            }
            Divider().frame(height: 18).overlay(FL.stroke)
            VStack(alignment: .leading, spacing: 1) {
                Text(selectedSource?.title ?? model.stats.sourceLabel)
                    .font(FL.Font.bodyMedium)
                    .foregroundStyle(FL.textPrimary)
                    .lineLimit(1)
                Text("\(model.stats.modeLabel) · \(model.stats.planLabel)")
                    .font(FL.Font.caption)
                    .foregroundStyle(FL.textSecondary)
                    .lineLimit(1)
            }
            Chip(text: model.hdrChain, symbol: "sparkles", tint: FL.accent)
            Spacer()
            if model.isRecording {
                HStack(spacing: FL.Space.sm) {
                    Circle().fill(FL.danger).frame(width: 9, height: 9)
                    Text("REC").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(FL.textPrimary)
                }
                .padding(.horizontal, FL.Space.md)
                .padding(.vertical, 6)
                .flFloating(cornerRadius: FL.Radius.capsule)
            }
            IconButton(symbol: "gauge.with.dots.needle.50percent",
                       help: "读数（⌘I）", active: model.showHUD) {
                model.showHUD.toggle()
            }
            IconButton(symbol: "sidebar.right",
                       help: "面板（⌘.）", active: showPanel) {
                withAnimation(chromeAnim) { showPanel.toggle() }
            }
            IconButton(symbol: "arrow.up.left.and.arrow.down.right",
                       help: "全屏（⌃⌘F）", active: false) {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }
        }
        .padding(.horizontal, FL.Space.lg)
        .padding(.vertical, FL.Space.sm)
        .flFloating(cornerRadius: FL.Radius.bar)
        .padding(.horizontal, FL.Space.xl)
        .padding(.top, FL.Space.lg)
    }

    // MARK: - 底部控制条

    private var controlBar: some View {
        HStack(spacing: 10) {
            // 源切换
            Button {
                showSourceSwitcher.toggle()
            } label: {
                HStack(spacing: FL.Space.sm) {
                    Image(systemName: selectedSource?.kind.symbol ?? "square.grid.3x3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FL.accent)
                    Text(selectedSource?.title ?? "选择源")
                        .font(FL.Font.bodyMedium)
                        .foregroundStyle(FL.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: 150, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(FL.textTertiary)
                }
                .padding(.horizontal, FL.Space.md)
                .frame(height: FL.Metric.controlHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .flControlBackground()
            .help("切换源（采集卡 / 屏幕 / 窗口 / 测试图案）")
            .popover(isPresented: $showSourceSwitcher, arrowEdge: .bottom) {
                SourceSwitcher(model: model) { showSourceSwitcher = false }
            }

            BarDivider()

            // 插帧分段
            SegmentedControl(
                options: [("auto", "自动"), ("adaptive", "自适应"), ("off", "直通"),
                          ("x2", "2×"), ("x3", "3×"), ("x4", "4×")],
                selection: $model.interpolationMode
            )
            .help("插帧模式")

            // 超分开关 chip
            ToggleChip(symbol: "sparkles", label: "超分", isOn: $model.metalFX)
                .help("MetalFX 超分")

            // HDR 入口（开面板）
            Button {
                withAnimation(chromeAnim) { showPanel = true }
            } label: {
                HStack(spacing: FL.Space.xs) {
                    Image(systemName: "sun.max")
                        .font(.system(size: 12, weight: .medium))
                    Text("HDR").font(FL.Font.bodyMedium)
                }
                .foregroundStyle(model.toneMapHDR ? FL.accent : FL.textPrimary)
                .padding(.horizontal, FL.Space.md)
                .frame(height: FL.Metric.controlHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .flControlBackground(selected: model.toneMapHDR)
            .help("HDR 观感（参考白 / 峰值 / 曝光）")

            BarDivider()

            // 出帧大读数
            VStack(alignment: .trailing, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int(model.stats.outFPS.rounded()))")
                        .font(.system(size: 20, weight: .semibold).monospacedDigit())
                        .foregroundStyle(FL.textPrimary)
                    Text("fps").font(FL.Font.readoutUnit).foregroundStyle(FL.textTertiary)
                }
                Text("p50 \(String(format: "%.1f", model.stats.interpP50Ms))ms")
                    .font(FL.Font.caption.monospacedDigit())
                    .foregroundStyle(FL.textSecondary)
            }
            .frame(minWidth: 64, alignment: .trailing)

            // 截图
            IconButton(symbol: "camera", help: "截图（⌘⇧S）", active: false, size: FL.Metric.controlHeight) {
                model.onScreenshot?()
            }

            // 录制圆钮
            Button {
                model.onToggleRecord?()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(FL.strokeStrong, lineWidth: 2)
                        .frame(width: 40, height: 40)
                    if model.isRecording {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(FL.danger)
                            .frame(width: 16, height: 16)
                    } else {
                        Circle()
                            .fill(FL.danger)
                            .frame(width: 30, height: 30)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(model.isRecording ? "停止录制（⌘R）" : "开始录制（⌘R）")
        }
        .padding(.horizontal, FL.Space.md)
        .padding(.vertical, 10)
        .flFloating(cornerRadius: FL.Radius.bar)
    }
}

// MARK: - 小组件

private struct BarDivider: View {
    var body: some View {
        Divider().frame(height: 24).overlay(FL.stroke)
    }
}

private struct Chip: View {
    let text: String
    let symbol: String
    let tint: Color
    var body: some View {
        HStack(spacing: FL.Space.xs) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(text).font(FL.Font.captionMedium.monospacedDigit()).lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, FL.Space.sm)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.30), lineWidth: 1))
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    let active: Bool
    var size: CGFloat = FL.Metric.iconButton
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? FL.accent : FL.textPrimary)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(active ? FL.surfaceSelected : (hovering ? FL.surfaceHover : FL.surface),
                    in: RoundedRectangle(cornerRadius: FL.Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: FL.Radius.control, style: .continuous)
            .strokeBorder(active ? FL.accent.opacity(0.55) : FL.stroke, lineWidth: 1))
        .onHover { hovering in withAnimation(FL.hoverAnimation) { self.hovering = hovering } }
        .help(help)
    }
}

private struct ToggleChip: View {
    let symbol: String
    let label: String
    @Binding var isOn: Bool
    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: FL.Space.xs) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                Text(label).font(FL.Font.bodyMedium)
            }
            .foregroundStyle(isOn ? FL.accent : FL.textSecondary)
            .padding(.horizontal, FL.Space.md)
            .frame(height: FL.Metric.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .flControlBackground(selected: isOn)
    }
}

private struct SegmentedControl: View {
    let options: [(String, String)]
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                Button {
                    selection = value
                } label: {
                    Text(label)
                        .font(FL.Font.bodyMedium)
                        .foregroundStyle(selection == value ? FL.textPrimary : FL.textSecondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 40)
                        .frame(height: 32)
                        .background(selection == value ? FL.surfaceSelected : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selection == value ? FL.accent.opacity(0.60) : Color.clear, lineWidth: 1)
                        )
                        .shadow(color: selection == value ? .black.opacity(0.25) : .clear, radius: 4, y: 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FL.hairline, lineWidth: 1))
    }
}

private struct NoticeBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: FL.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FL.warn)
            Text(text)
                .font(FL.Font.captionMedium)
                .foregroundStyle(FL.textPrimary)
                .lineLimit(2)
        }
        .padding(.horizontal, FL.Space.lg)
        .padding(.vertical, FL.Space.sm)
        .flFloating(cornerRadius: FL.Radius.capsule)
        .frame(maxWidth: 640)
    }
}

// MARK: - 读数卡

private struct StatsCard: View {
    let stats: PipelineStats
    let chain: String

    var body: some View {
        VStack(alignment: .leading, spacing: FL.Space.lg) {
            HStack(alignment: .top, spacing: FL.Space.xxl) {
                readout(value: "\(Int(stats.outFPS.rounded()))", unit: "fps", label: "出帧", tint: FL.textPrimary)
                readout(value: String(format: "%.1f", stats.interpP50Ms), unit: "ms", label: "插帧 p50", tint: FL.accent)
                readout(value: "\(stats.dropped)", unit: "", label: "丢帧",
                        tint: stats.dropped > 0 ? FL.warn : FL.textPrimary)
                readout(value: String(format: "%.1f", stats.gpuMs), unit: "ms", label: "GPU", tint: FL.textPrimary)
            }
            Divider().overlay(FL.stroke)
            Text("入 \(Int(stats.inFPS.rounded())) fps · 显示 \(Int(stats.displayHz.rounded()))Hz · 重复 \(stats.repeated) · 延迟 \(String(format: "%.1f", stats.presentLatencyMs))ms")
                .font(FL.Font.caption.monospacedDigit())
                .foregroundStyle(FL.textSecondary)
            Text("CPU \(Int(stats.cpuPercent.rounded()))% · 内存 \(Int(stats.memoryMB.rounded()))MB · MetalFX \(stats.metalFXFrames) · 音频\(stats.audioOn ? "开" : "关") · \(chain)")
                .font(FL.Font.caption.monospacedDigit())
                .foregroundStyle(FL.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, FL.Space.xl)
        .padding(.vertical, FL.Space.lg)
        .flFloating()
    }

    private func readout(value: String, unit: String, label: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(FL.Font.readout).foregroundStyle(tint)
                if !unit.isEmpty {
                    Text(unit).font(FL.Font.readoutUnit).foregroundStyle(FL.textTertiary)
                }
            }
            Text(label).font(FL.Font.micro).kerning(0.6).foregroundStyle(FL.textTertiary)
        }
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
            .padding(.horizontal, FL.Space.lg)
            .padding(.top, FL.Space.lg)
            .padding(.bottom, FL.Space.md)

            if !model.hasCaptureCard {
                HStack(alignment: .top, spacing: FL.Space.md) {
                    Image(systemName: "cable.connector.slash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(FL.warn)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未检测到采集卡").font(FL.Font.headline).foregroundStyle(FL.textPrimary)
                        Text("接上 HDMI 采集卡后会自动出现。现在可用窗口、屏幕或测试图案验证全链路。")
                            .font(FL.Font.caption).foregroundStyle(FL.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(FL.Space.md)
                .flControlBackground(cornerRadius: FL.Radius.card)
                .padding(.horizontal, FL.Space.md)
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
                .padding(.horizontal, FL.Space.md)
                .padding(.bottom, FL.Space.lg)
            }
            .frame(maxHeight: 460)
        }
        .frame(width: FL.Metric.sourceWidth)
        .background(Color(red: 0.07, green: 0.07, blue: 0.08))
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
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? FL.accent : FL.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(selected ? FL.accent.opacity(0.12) : FL.surface,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
                        .foregroundStyle(FL.accent)
                }
            }
            .padding(.horizontal, FL.Space.md)
            .frame(height: 52)
            .background(selected ? FL.surfaceSelected : (hovering ? FL.surfaceHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: FL.Radius.control, style: .continuous))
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
            VStack(alignment: .leading, spacing: FL.Space.lg) {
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
                    Text("自动选整数倍率；自适应把目标帧率填到刷新率（最高源 4×，60fps 源封顶 120fps），实际倍率与目标看顶栏；强制 2×/3×/4× 预算不足时自动降级不黑屏。")
                        .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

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
                            .frame(height: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.isRecording ? FL.danger : FL.accent)
                    Button {
                        model.onScreenshot?()
                    } label: {
                        Label("截图（当前帧）", systemImage: "camera")
                            .font(FL.Font.bodyMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                    }
                    .buttonStyle(.bordered)
                }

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

                panelSection(title: "诊断", symbol: "stethoscope") {
                    Button {
                        model.onSelfCheck?()
                    } label: {
                        Label("运行能力自检", systemImage: "stethoscope")
                            .font(FL.Font.bodyMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                    }
                    .buttonStyle(.bordered)
                    Text("首次约 40 秒，之后走缓存。")
                        .font(FL.Font.caption).foregroundStyle(FL.textTertiary)
                }
            }
            .padding(FL.Space.xl)
        }
        .frame(width: FL.Metric.panelWidth)
        .frame(maxHeight: 720)
        .flFloating()
    }

    private func panelSection<Content: View>(title: String, symbol: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: FL.Space.md) {
            FLSectionHeader(title: title, symbol: symbol)
            content()
        }
        .padding(FL.Space.lg)
        .flSectionCard()
    }

    private func presetButton(_ name: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(name).font(FL.Font.bodyMedium).foregroundStyle(FL.textPrimary)
                Text(detail).font(FL.Font.caption.monospacedDigit()).foregroundStyle(FL.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, FL.Space.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .flControlBackground()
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

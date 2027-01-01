import AppKit
import FlowLightKit
import SwiftUI

struct MetalPreviewRepresentable: NSViewRepresentable {
    let preview: MetalPreviewView
    func makeNSView(context: Context) -> NSView { preview }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// FlowLight 主界面：深色专业视频工具风。
/// 左：源（采集卡 / 屏幕 / 测试图案分组 + 无卡引导）；中：预览 + HUD；右：插帧 / 画质 / 录制 / 音频 / 诊断。
struct RootView: View {
    @ObservedObject var model: AppModel
    let preview: MetalPreviewView

    private let accent = Color(red: 0.22, green: 0.78, blue: 0.95)   // 流光青

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                sidebar.frame(minWidth: 232, idealWidth: 252, maxWidth: 320)
                previewPane.frame(minWidth: 640, minHeight: 360)
                inspector.frame(minWidth: 268, idealWidth: 288, maxWidth: 340)
            }
            Divider()
            statusBar
        }
        .frame(minWidth: 1140, minHeight: 660)
        .preferredColorScheme(.dark)
        .tint(accent)
    }

    // MARK: - 预览 + HUD

    private var previewPane: some View {
        ZStack(alignment: .topLeading) {
            MetalPreviewRepresentable(preview: preview)
                .background(Color.black)
            if model.showHUD && !model.hudText.isEmpty {
                Text(model.hudText)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineSpacing(3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.14)))
                    .padding(14)
            }
            if model.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 9, height: 9)
                    Text("REC").font(.system(size: 12, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.55), in: Capsule())
                .frame(maxWidth: .infinity, alignment: .topTrailing)
                .padding(14)
            }
        }
    }

    // MARK: - 侧栏：源

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("FlowLight").font(.system(size: 21, weight: .bold))
                Text("流光 · 采集 / 插帧 / 超分 / 录制")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 10)

            if !model.hasCaptureCard {
                onboardingCard
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }

            List(selection: $model.selectedID) {
                ForEach([SourceKind.capture, .screen, .window, .test], id: \.groupTitle) { kind in
                    let items = model.sources(of: kind)
                    if !items.isEmpty {
                        Section(kind.groupTitle) {
                            ForEach(items) { item in
                                HStack(spacing: 10) {
                                    Image(systemName: kind.symbol)
                                        .font(.system(size: 14))
                                        .foregroundStyle(model.selectedID == item.id ? accent : .secondary)
                                        .frame(width: 20)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).font(.system(size: 13, weight: .medium))
                                            .lineLimit(1)
                                        Text(item.subtitle).font(.system(size: 11))
                                            .foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .padding(.vertical, 3)
                                .tag(item.id)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    /// 无采集卡时的空状态引导：说清下一步，不挡路。
    private var onboardingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("未检测到采集卡", systemImage: "cable.connector.slash")
                .font(.system(size: 13, weight: .semibold))
            Text("接上 HDMI 采集卡后会自动出现在这里。现在可用测试图案或屏幕源验证插帧、超分与录制全链路。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("用 1080p 测试图案") { model.selectedID = "test:1080" }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.10)))
    }

    // MARK: - 右侧：设置

    private var inspector: some View {
        Form {
            Section {
                Picker("模式", selection: $model.interpolationMode) {
                    Text("自动（推荐）").tag("auto")
                    Text("关（直通）").tag("off")
                    Text("强制 2×").tag("x2")
                    Text("强制 4×").tag("x4")
                }
            } header: {
                Label("插帧", systemImage: "film.stack")
            }

            Section {
                Toggle("MetalFX 超分", isOn: $model.metalFX)
                LabeledContent("呈现链路") {
                    Text(model.hdrChain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Label("画质", systemImage: "sparkles")
            } footer: {
                Text("预览区像素大于源时 MetalFX 真放大；等比呈现不拉伸。")
                    .font(.system(size: 11))
            }

            Section {
                Toggle("HDR→SDR 色调映射", isOn: $model.toneMapHDR)
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent("参考白", value: "\(Int(model.hdrWhiteNits)) nit")
                    Slider(value: $model.hdrWhiteNits, in: 80...400, step: 1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent("高光峰值", value: "\(Int(model.hdrPeakNits)) nit")
                    Slider(value: $model.hdrPeakNits, in: 400...4000, step: 50)
                }
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent("曝光", value: String(format: "%.2f×", model.hdrExposure))
                    Slider(value: $model.hdrExposure, in: 0.5...2.0, step: 0.05)
                }
                HStack(spacing: 8) {
                    Button("柔和 160/600") { setHDRPreset(white: 160, peak: 600, exposure: 1.0) }
                    Button("标准 203/1000") { setHDRPreset(white: 203, peak: 1000, exposure: 1.0) }
                    Button("明亮 300/2000") { setHDRPreset(white: 300, peak: 2000, exposure: 1.1) }
                }
                .controlSize(.small)
            } header: {
                Label("HDR 观感", systemImage: "sun.max")
            } footer: {
                Text("默认参考白 203nit。切到 HDR 测试图案看渐变与 50–4000nit 高光块，拖滑杆实时变。")
                    .font(.system(size: 11))
            }

            Section {
                Picker("编码", selection: $model.codec) {
                    Text("HEVC").tag("hevc")
                    Text("ProRes 422 HQ").tag("proRes422HQ")
                    Text("ProRes 422").tag("proRes422")
                }
                Picker("录制源", selection: $model.recordSource) {
                    Text("采集源").tag("capture")
                    Text("显示输出（插帧后）").tag("display")
                }
                Button {
                    model.onToggleRecord?()
                } label: {
                    Label(model.isRecording ? "停止录制" : "开始录制",
                          systemImage: model.isRecording ? "stop.circle.fill" : "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.isRecording ? .red : accent)
                .controlSize(.large)
                Button {
                    model.onScreenshot?()
                } label: {
                    Label("截图（当前帧）", systemImage: "camera")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } header: {
                Label("录制", systemImage: "record.circle")
            }

            Section {
                Stepper("偏移 \(model.audioOffset) ms", value: $model.audioOffset, in: -200...200, step: 20)
            } header: {
                Label("音频", systemImage: "speaker.wave.2")
            }

            Section {
                Button {
                    model.onSelfCheck?()
                } label: {
                    Label("运行能力自检", systemImage: "stethoscope")
                        .frame(maxWidth: .infinity)
                }
            } header: {
                Label("诊断", systemImage: "wrench.and.screwdriver")
            } footer: {
                Text("首次约 40 秒，之后走缓存。")
                    .font(.system(size: 11))
            }
        }
        .formStyle(.grouped)
    }

    private func setHDRPreset(white: Double, peak: Double, exposure: Double) {
        model.hdrWhiteNits = white
        model.hdrPeakNits = peak
        model.hdrExposure = exposure
    }

    // MARK: - 底部状态栏

    private var statusBar: some View {
        HStack(spacing: 12) {
            Circle().fill(model.isRecording ? Color.red : Color.gray.opacity(0.45))
                .frame(width: 8, height: 8)
            Text(model.statusLine)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 12)
            Text(model.hdrChain)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
            Text("v\(model.appVersion)")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

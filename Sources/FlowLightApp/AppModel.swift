import FlowLightKit
import Foundation
import SwiftUI

enum SourceKind {
    case capture   // HDMI 采集卡（UVC）
    case screen    // ScreenCaptureKit 屏幕源
    case window    // ScreenCaptureKit 窗口源（单个软件窗口）

    var groupTitle: String {
        switch self {
        case .capture: return "采集卡"
        case .screen: return "屏幕"
        case .window: return "窗口"
        }
    }

    var symbol: String {
        switch self {
        case .capture: return "cable.connector"
        case .screen: return "display"
        case .window: return "macwindow"
        }
    }
}

struct SourceItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    var kind: SourceKind = .capture
}

/// 结构化管线读数（UI 大字读数卡用；hudText 仍保留给日志/状态行）
struct PipelineStats {
    var sourceLabel = "未启动"
    var modeLabel = "—"
    var planLabel = "—"
    var displayHz: Double = 60
    var inFPS: Double = 0
    var outFPS: Double = 0
    var interpP50Ms: Double = 0
    var dropped: UInt64 = 0
    var repeated: UInt64 = 0
    var gpuMs: Double = 0
    var cpuPercent: Double = 0
    var memoryMB: Double = 0
    var presentLatencyMs: Double = 0
    var metalFXFrames: UInt64 = 0
    var audioOn = false
    var notice: String? = nil
}

@MainActor
final class AppModel: ObservableObject {
    @Published var sources: [SourceItem] = []
    /// 上次源名（空状态引导显示；无上次源为空串）
    @Published var lastSourceTitle: String = ""
    @Published var selectedID: String = "" {
        didSet { if !suppress { onSelect?(selectedID) } }
    }
    @Published var hudText: String = ""
    @Published var stats = PipelineStats()
    @Published var statusLine: String = ""
    @Published var isRecording: Bool = false
    @Published var showHUD: Bool = true { didSet { if !suppress { onShowHUD?(showHUD) } } }
    var onShowHUD: ((Bool) -> Void)?
    /// 是否检测到 HDMI 采集卡（无卡时侧栏显示引导卡）
    @Published var hasCaptureCard: Bool = false
    /// 当前呈现链路（SDR bgra8 / HDR 线性 rgba16Float · MetalFX / 色调映射…）
    @Published var hdrChain: String = "SDR · bgra8"
    @Published var appVersion: String = "1.14.0 · 本地内测"

    @Published var interpolationMode: String = "auto" {
        didSet { if !suppress { onInterp?(interpolationMode) } }
    }
    /// 出帧方式：multiplier 按倍率 / targetFPS 按特定帧率（整除档）
    @Published var outputMode: String = "multiplier" {
        didSet { if !suppress { onOutputMode?(outputMode) } }
    }
    /// 特定帧率目标 fps（吸附显示器整除档）
    @Published var targetFPS: Double = 80 {
        didSet { if !suppress { onTargetFPS?(targetFPS) } }
    }
    /// 插帧引擎：auto/opticalFlow 光流，rife 神经
    @Published var interpEngine: String = "auto" {
        didSet { if !suppress { onInterpEngine?(interpEngine) } }
    }
    @Published var metalFX: Bool = true {
        didSet { if !suppress { onMetalFX?(metalFX) } }
    }
    @Published var recordSource: String = "capture" {
        didSet { if !suppress { onRecordSource?(recordSource) } }
    }
    @Published var codec: String = "hevc" {
        didSet { if !suppress { onCodec?(codec) } }
    }
    @Published var audioOffset: Int = 0 {
        didSet { if !suppress { onAudioOffset?(audioOffset) } }
    }
    /// HDR 观感：色调映射开关 / 参考白 / 峰值 / 曝光（滑杆实时生效）
    @Published var toneMapHDR: Bool = false {
        didSet { if !suppress { onHDRParams?() } }
    }
    @Published var hdrWhiteNits: Double = 203 {
        didSet { if !suppress { onHDRParams?() } }
    }
    @Published var hdrPeakNits: Double = 1000 {
        didSet { if !suppress { onHDRParams?() } }
    }
    @Published var hdrExposure: Double = 1.0 {
        didSet { if !suppress { onHDRParams?() } }
    }

    var onSelect: ((String) -> Void)?
    var onInterp: ((String) -> Void)?
    var onOutputMode: ((String) -> Void)?
    var onTargetFPS: ((Double) -> Void)?
    var onInterpEngine: ((String) -> Void)?
    var onMetalFX: ((Bool) -> Void)?
    var onRecordSource: ((String) -> Void)?
    var onCodec: ((String) -> Void)?
    var onAudioOffset: ((Int) -> Void)?
    var onHDRParams: (() -> Void)?
    /// 画质滤镜：锐化 / Anime4K 动漫 / 去噪（开关+强度，滑杆实时生效）
    @Published var sharpenEnabled: Bool = false { didSet { if !suppress { onFilterParams?() } } }
    @Published var sharpenStrength: Double = 0.6 { didSet { if !suppress { onFilterParams?() } } }
    @Published var animeEnabled: Bool = false { didSet { if !suppress { onFilterParams?() } } }
    @Published var animeStrength: Double = 0.7 { didSet { if !suppress { onFilterParams?() } } }
    @Published var denoiseEnabled: Bool = false { didSet { if !suppress { onFilterParams?() } } }
    @Published var denoiseStrength: Double = 0.5 { didSet { if !suppress { onFilterParams?() } } }
    var onFilterParams: (() -> Void)?
    var onToggleRecord: (() -> Void)?
    var onScreenshot: (() -> Void)?
    var onSelfCheck: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    @Published var isFullscreen = false
    /// 控制条是否可见（RootView 同步）：全屏隐藏期停发 HUD/stats，
    /// 免 SwiftUI 每 0.5 秒重合成玻璃层与 4K 呈现抢 GPU。
    var chromeVisible = true

    // 设置中心 / 配置文件 / 全局热键
    @Published var preferHDR: Bool = false {
        didSet { if !suppress { onPreferHDR?(preferHDR) } }
    }
    @Published var audioEnabled: Bool = true {
        didSet { if !suppress { onAudioEnabled?(audioEnabled) } }
    }
    @Published var recordBitrate: Int = 60 {
        didSet { if !suppress { onRecordBitrate?(recordBitrate) } }
    }
    /// 回溯录制：开关 / 窗口秒数（30/60/120）/ 缓冲状态行
    @Published var replayEnabled: Bool = false {
        didSet { if !suppress { onReplayParams?() } }
    }
    @Published var replaySeconds: Int = 60 {
        didSet { if !suppress { onReplayParams?() } }
    }
    @Published var replayStatus: String = ""
    var onReplayParams: (() -> Void)?
    var onSaveReplay: (() -> Void)?
    @Published var profileAutoApply: Bool = true {
        didSet { if !suppress { onProfileAutoApply?(profileAutoApply) } }
    }
    @Published var profiles: [(key: String, profile: SourceProfile)] = []
    @Published var currentProfileKey: String = ""
    @Published var currentProfileName: String = ""
    @Published var globalHotkeysEnabled: Bool = true {
        didSet { if !suppress { onGlobalHotkeysEnabled?(globalHotkeysEnabled) } }
    }
    @Published var hotkeyBindings: [String: HotkeyBinding] = ShortcutSettings.defaultBindings
    @Published var hotkeyStatus: String = ""
    var onPreferHDR: ((Bool) -> Void)?
    var onAudioEnabled: ((Bool) -> Void)?
    var onRecordBitrate: ((Int) -> Void)?
    var onProfileAutoApply: ((Bool) -> Void)?
    var onProfileSaveCurrent: (() -> Void)?
    var onProfileDelete: ((String) -> Void)?
    var onProfileApply: ((String) -> Void)?
    var onGlobalHotkeysEnabled: ((Bool) -> Void)?
    var onHotkeyChange: ((String, HotkeyBinding?) -> Void)?
    var onOpenSettings: (() -> Void)?
    /// 裁剪模式（off/auto/ratio16x9/ratio4x3/fill）与采集隐藏光标
    @Published var cropMode: String = "off" {
        didSet { if !suppress { onCropMode?(cropMode) } }
    }
    @Published var hideCursor: Bool = true {
        didSet { if !suppress { onHideCursor?(hideCursor) } }
    }
    /// 当前裁剪读数（如「自动黑边 · 1920×800」），设置页显示
    @Published var cropLabel: String = "不裁剪"
    var onCropMode: ((String) -> Void)?
    var onHideCursor: ((Bool) -> Void)?
    /// 音频混音：源音量 / 麦克风开关·音量·监听延迟·降噪（滑杆实时生效）
    @Published var sourceVolume: Double = 1.0 { didSet { if !suppress { onAudioMixParams?() } } }
    /// 底部条静音开关：不改 sourceVolume 本身，取消静音恢复原音量（不落盘）
    @Published var sourceMuted: Bool = false { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micEnabled: Bool = false { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micVolume: Double = 0.8 { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micMonitorDelayMs: Int = 30 { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micDenoiseEnabled: Bool = false { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micDenoiseStrength: Double = 0.5 { didSet { if !suppress { onAudioMixParams?() } } }
    @Published var micStatus: String = ""
    var onAudioMixParams: (() -> Void)?
    var audioMix: AudioMixSettings {
        var m = AudioMixSettings()
        m.sourceVolume = sourceMuted ? 0 : sourceVolume; m.micEnabled = micEnabled; m.micVolume = micVolume
        m.micMonitorDelayMs = micMonitorDelayMs
        m.micDenoiseEnabled = micDenoiseEnabled; m.micDenoiseStrength = micDenoiseStrength
        return m.clamped
    }

    /// 程序化赋值时不触发回调。
    var suppress = false

    func setWithoutCallbacks(_ body: () -> Void) {
        suppress = true
        body()
        suppress = false
    }

    func sources(of kind: SourceKind) -> [SourceItem] {
        sources.filter { $0.kind == kind }
    }
}

import Foundation

public struct InterpolationSettings: Codable, Sendable, Equatable {
    /// auto 整数倍率 / adaptive 自适应目标帧率（有理倍率）/ off 直通 / x2·x3·x4 强制倍率。
    /// 新增 adaptive/x3 不影响旧 settings.json（旧值 auto/off/x2/x4 照常解码）。
    public enum Mode: String, Codable, Sendable { case auto, adaptive, off, x2, x3, x4 }
    public enum Quality: String, Codable, Sendable { case balanced, quality, lowLatency }
    /// 插帧引擎：auto/opticalFlow = LLFI+MetalFlow 光流；rife = 神经插帧（仅 2× SDR）。
    public enum Engine: String, Codable, Sendable { case auto, opticalFlow, rife }
    /// 出帧方式：multiplier 按倍率（mode 决定）/ targetFPS 按特定帧率
    /// （目标吸附显示器刷新率整除档，如 160Hz 下 160/80/40）。
    public enum OutputMode: String, Codable, Sendable { case multiplier, targetFPS }

    public var mode: Mode = .auto
    public var outputMode: OutputMode = .multiplier
    /// 特定帧率目标（fps）；实际出帧吸附当前刷新率整除档，倍率封顶 4×。
    public var targetFPS: Double = 80
    public var engine: Engine = .auto
    public var quality: Quality = .balanced
    public var sigma: Double = 4.0
    public var maxFlow: Double = 128
    public var confMin: Double = 0.02
    public init() {}

    // 逐字段 decodeIfPresent：缺字段用默认；未知 mode/quality（新版写、旧版读）回退默认，
    // 不因一个枚举值丢掉整份设置。
    private enum CodingKeys: String, CodingKey { case mode, outputMode, targetFPS, engine, quality, sigma, maxFlow, confMin }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try c.decodeIfPresent(String.self, forKey: .mode)).flatMap(Mode.init(rawValue:)) ?? .auto
        outputMode = (try c.decodeIfPresent(String.self, forKey: .outputMode)).flatMap(OutputMode.init(rawValue:)) ?? .multiplier
        targetFPS = try c.decodeIfPresent(Double.self, forKey: .targetFPS) ?? 80
        engine = (try c.decodeIfPresent(String.self, forKey: .engine)).flatMap(Engine.init(rawValue:)) ?? .auto
        quality = (try c.decodeIfPresent(String.self, forKey: .quality)).flatMap(Quality.init(rawValue:)) ?? .balanced
        sigma = try c.decodeIfPresent(Double.self, forKey: .sigma) ?? 4.0
        maxFlow = try c.decodeIfPresent(Double.self, forKey: .maxFlow) ?? 128
        confMin = try c.decodeIfPresent(Double.self, forKey: .confMin) ?? 0.02
    }
}

public struct UpscaleSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    public var mode: String = "auto"
    public init() {}
}

/// 画质滤镜：通用锐化 / Anime4K 动漫增强 / 去噪（预览呈现层单 pass，强度可调）。
public struct FilterSettings: Codable, Sendable, Equatable {
    public var sharpenEnabled: Bool = false
    public var sharpenStrength: Double = 0.6     // 0...2
    public var animeEnabled: Bool = false
    public var animeStrength: Double = 0.7       // 0...1
    public var denoiseEnabled: Bool = false
    public var denoiseStrength: Double = 0.5     // 0...1
    public init() {}
    public var anyEnabled: Bool { sharpenEnabled || animeEnabled || denoiseEnabled }
    private enum CodingKeys: String, CodingKey {
        case sharpenEnabled, sharpenStrength, animeEnabled, animeStrength,
             denoiseEnabled, denoiseStrength
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sharpenEnabled = try c.decodeIfPresent(Bool.self, forKey: .sharpenEnabled) ?? false
        sharpenStrength = try c.decodeIfPresent(Double.self, forKey: .sharpenStrength) ?? 0.6
        animeEnabled = try c.decodeIfPresent(Bool.self, forKey: .animeEnabled) ?? false
        animeStrength = try c.decodeIfPresent(Double.self, forKey: .animeStrength) ?? 0.7
        denoiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .denoiseEnabled) ?? false
        denoiseStrength = try c.decodeIfPresent(Double.self, forKey: .denoiseStrength) ?? 0.5
    }
}

public struct AudioSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    public var offsetMs: Int = 0
    public var bufferMs: Int = 40
    /// 混音：源音量 / 麦克风开关·音量·监听延迟·降噪（监听与录制共用音量）
    public var sourceVolume: Double = 1.0
    public var micEnabled: Bool = false
    public var micVolume: Double = 0.8
    public var micMonitorDelayMs: Int = 30
    public var micDenoiseEnabled: Bool = false
    public var micDenoiseStrength: Double = 0.5
    public init() {}
    public var mix: AudioMixSettings {
        var m = AudioMixSettings()
        m.sourceVolume = sourceVolume; m.micEnabled = micEnabled; m.micVolume = micVolume
        m.micMonitorDelayMs = micMonitorDelayMs
        m.micDenoiseEnabled = micDenoiseEnabled; m.micDenoiseStrength = micDenoiseStrength
        return m.clamped
    }
    // 逐字段 decodeIfPresent：旧 settings.json 无混音字段，用默认不丢整份设置
    private enum CodingKeys: String, CodingKey {
        case enabled, offsetMs, bufferMs, sourceVolume, micEnabled, micVolume,
             micMonitorDelayMs, micDenoiseEnabled, micDenoiseStrength
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        offsetMs = try c.decodeIfPresent(Int.self, forKey: .offsetMs) ?? 0
        bufferMs = try c.decodeIfPresent(Int.self, forKey: .bufferMs) ?? 40
        sourceVolume = try c.decodeIfPresent(Double.self, forKey: .sourceVolume) ?? 1.0
        micEnabled = try c.decodeIfPresent(Bool.self, forKey: .micEnabled) ?? false
        micVolume = try c.decodeIfPresent(Double.self, forKey: .micVolume) ?? 0.8
        micMonitorDelayMs = try c.decodeIfPresent(Int.self, forKey: .micMonitorDelayMs) ?? 30
        micDenoiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .micDenoiseEnabled) ?? false
        micDenoiseStrength = try c.decodeIfPresent(Double.self, forKey: .micDenoiseStrength) ?? 0.5
    }
}

public struct RecordingSettings: Codable, Sendable, Equatable {
    public enum Codec: String, Codable, Sendable { case hevc10, proRes422HQ, proRes422 }
    public var codec: Codec = .hevc10
    public var bitrateMbps: Int = 60
    public var includeAudio: Bool = true
    public var source: String = "capture"
    /// 回溯录制：常驻编码环形缓冲，热键保存最近 N 秒。默认关（常驻编码有 CPU/内存代价）。
    public var replayEnabled: Bool = false
    public var replaySeconds: Int = 60   // 30 / 60 / 120
    public init() {}
    // 逐字段 decodeIfPresent：旧 settings.json 没有回溯字段，用默认不丢整份设置
    private enum CodingKeys: String, CodingKey {
        case codec, bitrateMbps, includeAudio, source, replayEnabled, replaySeconds
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codec = (try c.decodeIfPresent(String.self, forKey: .codec)).flatMap(Codec.init(rawValue:)) ?? .hevc10
        bitrateMbps = try c.decodeIfPresent(Int.self, forKey: .bitrateMbps) ?? 60
        includeAudio = try c.decodeIfPresent(Bool.self, forKey: .includeAudio) ?? true
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "capture"
        replayEnabled = try c.decodeIfPresent(Bool.self, forKey: .replayEnabled) ?? false
        replaySeconds = try c.decodeIfPresent(Int.self, forKey: .replaySeconds) ?? 60
    }
}

/// P1-2：HDR → SDR 色调映射设置
public struct HDRSettings: Codable, Sendable, Equatable {
    public var toneMapEnabled: Bool = false
    /// 参考白（nits）：PQ 里多少 nits 当作 1.0（EDR 线性与色调映射共用），默认 203
    public var whiteNits: Double = 203
    public var exposure: Double = 1.0
    /// 高光峰值（nits）：超过后软肩压缩，防 EDR 高光溢出/色调映射硬钳，默认 1000
    public var peakNits: Double = 1000
    public init() {}

    // 旧 settings.json 没有 peakNits：逐字段 decodeIfPresent，缺字段用默认，不丢整份设置
    private enum CodingKeys: String, CodingKey { case toneMapEnabled, whiteNits, exposure, peakNits }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toneMapEnabled = try c.decodeIfPresent(Bool.self, forKey: .toneMapEnabled) ?? false
        whiteNits = try c.decodeIfPresent(Double.self, forKey: .whiteNits) ?? 203
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 1.0
        peakNits = try c.decodeIfPresent(Double.self, forKey: .peakNits) ?? 1000
    }
}

public struct DisplaySettings: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case fullscreen, window, pip }
    public var mode: Mode = .fullscreen
    public init() {}
}

/// 全局热键绑定（Carbon keyCode + Carbon 修饰键位掩码 + 显示串）。
public struct HotkeyBinding: Codable, Sendable, Equatable {
    public var keyCode: Int
    public var modifiers: Int   // Carbon: cmd 256 / shift 512 / option 2048 / control 4096
    public var display: String
    public init(keyCode: Int, modifiers: Int, display: String) {
        self.keyCode = keyCode; self.modifiers = modifiers; self.display = display
    }
    private enum CodingKeys: String, CodingKey { case keyCode, modifiers, display }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try c.decodeIfPresent(Int.self, forKey: .keyCode) ?? 0
        modifiers = try c.decodeIfPresent(Int.self, forKey: .modifiers) ?? 0
        display = try c.decodeIfPresent(String.self, forKey: .display) ?? ""
    }
    public static let cmd = 256, shift = 512, option = 2048, control = 4096
}

public struct ShortcutSettings: Codable, Sendable, Equatable {
    public var toggle: String = "⌥⌘S"
    public var hud: String = "⌥⌘H"
    public var screenshot: String = "⌥⌘P"
    /// 全局热键（后台可用）：action → 绑定。action: interp / record / screenshot / fullscreen / replay
    public var globalEnabled: Bool = true
    public var bindings: [String: HotkeyBinding] = ShortcutSettings.defaultBindings
    /// 回溯热键默认绑定只种一次：旧版设置没有 replay 键，种上 ⌥⌘B；
    /// 用户之后清除不会在下次启动被种回来。
    public var replayBindingSeeded: Bool = true
    public init() {}
    public static let defaultBindings: [String: HotkeyBinding] = [
        "interp": HotkeyBinding(keyCode: 34, modifiers: HotkeyBinding.option | HotkeyBinding.cmd, display: "⌥⌘I"),
        "record": HotkeyBinding(keyCode: 15, modifiers: HotkeyBinding.option | HotkeyBinding.cmd, display: "⌥⌘R"),
        "screenshot": HotkeyBinding(keyCode: 35, modifiers: HotkeyBinding.option | HotkeyBinding.cmd, display: "⌥⌘P"),
        "fullscreen": HotkeyBinding(keyCode: 3, modifiers: HotkeyBinding.option | HotkeyBinding.cmd, display: "⌥⌘F"),
        "replay": HotkeyBinding(keyCode: 11, modifiers: HotkeyBinding.option | HotkeyBinding.cmd, display: "⌥⌘B"),
    ]
    private enum CodingKeys: String, CodingKey {
        case toggle, hud, screenshot, globalEnabled, bindings, replayBindingSeeded
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toggle = try c.decodeIfPresent(String.self, forKey: .toggle) ?? "⌥⌘S"
        hud = try c.decodeIfPresent(String.self, forKey: .hud) ?? "⌥⌘H"
        screenshot = try c.decodeIfPresent(String.self, forKey: .screenshot) ?? "⌥⌘P"
        globalEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalEnabled) ?? true
        bindings = try c.decodeIfPresent([String: HotkeyBinding].self, forKey: .bindings)
            ?? ShortcutSettings.defaultBindings
        replayBindingSeeded = try c.decodeIfPresent(Bool.self, forKey: .replayBindingSeeded) ?? false
        if !replayBindingSeeded {
            if bindings["replay"] == nil {
                bindings["replay"] = ShortcutSettings.defaultBindings["replay"]
            }
            replayBindingSeeded = true
        }
    }
}

/// 按源/应用的配置文件：选源自动套用（Infuse 电影一套、游戏一套）。
public struct SourceProfile: Codable, Sendable, Equatable {
    public var name: String = ""
    public var interpolationMode: String = "auto"
    /// 出帧方式随源保存：multiplier 按倍率 / targetFPS 按特定帧率（+目标 fps）
    public var outputMode: String = "multiplier"
    public var targetFPS: Double = 80
    public var interpEngine: String = "auto"
    public var metalFX: Bool = true
    public var toneMapHDR: Bool = false
    public var hdrWhiteNits: Double = 203
    public var hdrPeakNits: Double = 1000
    public var hdrExposure: Double = 1.0
    public var codec: String = "hevc"
    public var recordSource: String = "capture"
    public var audioOffsetMs: Int = 0
    public var filters = FilterSettings()
    /// 裁剪模式（CropMode.rawValue）与隐藏光标，随源保存套用
    public var cropMode: String = "off"
    public var hideCursor: Bool = true
    /// 音频混音随源保存（游戏源开麦解说、电影源关麦只听源）
    public var audioSourceVolume: Double = 1.0
    public var micEnabled: Bool = false
    public var micVolume: Double = 0.8
    public var micMonitorDelayMs: Int = 30
    public var micDenoiseEnabled: Bool = false
    public var micDenoiseStrength: Double = 0.5
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case name, interpolationMode, outputMode, targetFPS, interpEngine, metalFX, toneMapHDR, hdrWhiteNits, hdrPeakNits,
             hdrExposure, codec, recordSource, audioOffsetMs, filters, cropMode, hideCursor,
             audioSourceVolume, micEnabled, micVolume, micMonitorDelayMs,
             micDenoiseEnabled, micDenoiseStrength
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        interpolationMode = try c.decodeIfPresent(String.self, forKey: .interpolationMode) ?? "auto"
        outputMode = try c.decodeIfPresent(String.self, forKey: .outputMode) ?? "multiplier"
        targetFPS = try c.decodeIfPresent(Double.self, forKey: .targetFPS) ?? 80
        interpEngine = try c.decodeIfPresent(String.self, forKey: .interpEngine) ?? "auto"
        metalFX = try c.decodeIfPresent(Bool.self, forKey: .metalFX) ?? true
        toneMapHDR = try c.decodeIfPresent(Bool.self, forKey: .toneMapHDR) ?? false
        hdrWhiteNits = try c.decodeIfPresent(Double.self, forKey: .hdrWhiteNits) ?? 203
        hdrPeakNits = try c.decodeIfPresent(Double.self, forKey: .hdrPeakNits) ?? 1000
        hdrExposure = try c.decodeIfPresent(Double.self, forKey: .hdrExposure) ?? 1.0
        codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? "hevc"
        recordSource = try c.decodeIfPresent(String.self, forKey: .recordSource) ?? "capture"
        audioOffsetMs = try c.decodeIfPresent(Int.self, forKey: .audioOffsetMs) ?? 0
        filters = try c.decodeIfPresent(FilterSettings.self, forKey: .filters) ?? FilterSettings()
        cropMode = try c.decodeIfPresent(String.self, forKey: .cropMode) ?? "off"
        hideCursor = try c.decodeIfPresent(Bool.self, forKey: .hideCursor) ?? true
        audioSourceVolume = try c.decodeIfPresent(Double.self, forKey: .audioSourceVolume) ?? 1.0
        micEnabled = try c.decodeIfPresent(Bool.self, forKey: .micEnabled) ?? false
        micVolume = try c.decodeIfPresent(Double.self, forKey: .micVolume) ?? 0.8
        micMonitorDelayMs = try c.decodeIfPresent(Int.self, forKey: .micMonitorDelayMs) ?? 30
        micDenoiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .micDenoiseEnabled) ?? false
        micDenoiseStrength = try c.decodeIfPresent(Double.self, forKey: .micDenoiseStrength) ?? 0.5
    }
    /// 配置文件键：窗口源按应用名（同应用不同窗口共用一套），其余按源 id。
    public static func key(sourceID: String, appName: String?) -> String {
        if sourceID.hasPrefix("window:"), let app = appName, !app.isEmpty {
            return "window-app:" + app.lowercased()
        }
        return sourceID
    }
}

/// 上次选的源：启动默认恢复它（窗口源按应用名+标题匹配，窗口 id 变了也能找回；
/// 找不到就空状态引导选源，不再回退测试图案）。
public struct LastSourceSettings: Codable, Sendable, Equatable {
    /// 源 id：uvc:<uniqueID> / screen:<displayID> / window:<windowID>
    public var id: String = ""
    /// 源标题（窗口源为「应用 · 标题」，空状态引导时显示上次源名）
    public var title: String = ""
    /// 窗口源的应用名（Infuse 等）；非窗口源为空
    public var appName: String = ""
    public init() {}
    public init(id: String, title: String, appName: String) {
        self.id = id; self.title = title; self.appName = appName
    }
    private enum CodingKeys: String, CodingKey { case id, title, appName }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        appName = try c.decodeIfPresent(String.self, forKey: .appName) ?? ""
    }
    /// 旧版测试图案 id 视为无上次源（测试图案已移除）
    public var isUsable: Bool { !id.isEmpty && !id.hasPrefix("test:") }
}

public struct AdvancedSettings: Codable, Sendable, Equatable {
    public enum ForceBackend: String, Codable, Sendable { case auto, llfi, metalFlow, frc, passthrough }
    public var forceBackend: ForceBackend = .auto
    public init() {}
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var schemaVersion: Int = 1
    public var showHUD: Bool = true
    public var preferHDR: Bool = false
    public var hdr = HDRSettings()
    public var interpolation = InterpolationSettings()
    public var upscale = UpscaleSettings()
    public var filters = FilterSettings()
    public var audio = AudioSettings()
    public var recording = RecordingSettings()
    public var display = DisplaySettings()
    public var shortcuts = ShortcutSettings()
    public var advanced = AdvancedSettings()
    /// FR-14：按设备记住上次用的格式（deviceID → VideoFormat.label）
    public var deviceProfiles: [String: String] = [:]
    /// 按源/应用配置文件（profileKey → SourceProfile），选源自动套用
    public var sourceProfiles: [String: SourceProfile] = [:]
    public var profileAutoApply: Bool = true
    /// 裁剪（原始/自动黑边/16:9/4:3/全幅）与采集隐藏光标（屏幕/窗口源）
    public var cropMode: CropMode = .off
    public var hideCursor: Bool = true
    /// 上次选的源，启动默认恢复；找不到显示空状态引导
    public var lastSource = LastSourceSettings()

    public init() {}

    // 逐字段 decodeIfPresent：新字段缺失（旧 settings.json）用默认，不丢整份设置
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, showHUD, preferHDR, hdr, interpolation, upscale, filters, audio,
             recording, display, shortcuts, advanced, deviceProfiles, sourceProfiles, profileAutoApply,
             cropMode, hideCursor, lastSource
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        showHUD = try c.decodeIfPresent(Bool.self, forKey: .showHUD) ?? true
        preferHDR = try c.decodeIfPresent(Bool.self, forKey: .preferHDR) ?? false
        hdr = try c.decodeIfPresent(HDRSettings.self, forKey: .hdr) ?? HDRSettings()
        interpolation = try c.decodeIfPresent(InterpolationSettings.self, forKey: .interpolation) ?? InterpolationSettings()
        upscale = try c.decodeIfPresent(UpscaleSettings.self, forKey: .upscale) ?? UpscaleSettings()
        filters = try c.decodeIfPresent(FilterSettings.self, forKey: .filters) ?? FilterSettings()
        audio = try c.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? AudioSettings()
        recording = try c.decodeIfPresent(RecordingSettings.self, forKey: .recording) ?? RecordingSettings()
        display = try c.decodeIfPresent(DisplaySettings.self, forKey: .display) ?? DisplaySettings()
        shortcuts = try c.decodeIfPresent(ShortcutSettings.self, forKey: .shortcuts) ?? ShortcutSettings()
        advanced = try c.decodeIfPresent(AdvancedSettings.self, forKey: .advanced) ?? AdvancedSettings()
        deviceProfiles = try c.decodeIfPresent([String: String].self, forKey: .deviceProfiles) ?? [:]
        sourceProfiles = try c.decodeIfPresent([String: SourceProfile].self, forKey: .sourceProfiles) ?? [:]
        profileAutoApply = try c.decodeIfPresent(Bool.self, forKey: .profileAutoApply) ?? true
        // 旧 settings.json 无裁剪/光标字段：默认不裁剪、隐藏光标（与旧版硬编码一致）；
        // 未知 cropMode（新版写、旧版读）回退 off，不丢整份设置
        cropMode = (try c.decodeIfPresent(String.self, forKey: .cropMode))
            .flatMap(CropMode.init(rawValue:)) ?? .off
        hideCursor = try c.decodeIfPresent(Bool.self, forKey: .hideCursor) ?? true
        lastSource = try c.decodeIfPresent(LastSourceSettings.self, forKey: .lastSource) ?? LastSourceSettings()
    }

    public static let `default` = AppSettings()

    public static func load(from url: URL) -> AppSettings {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(AppSettings.self, from: data) else { return .default }
        return s
    }

    public func save(to url: URL) throws {
        // 目录可能还不存在（首次运行且能力自检没跑过）→ 先建，否则 atomic write 静默失败、设置不落盘
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

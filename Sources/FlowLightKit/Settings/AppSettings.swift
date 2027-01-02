import Foundation

public struct InterpolationSettings: Codable, Sendable, Equatable {
    /// auto 整数倍率 / adaptive 自适应目标帧率（有理倍率）/ off 直通 / x2·x3·x4 强制倍率。
    /// 新增 adaptive/x3 不影响旧 settings.json（旧值 auto/off/x2/x4 照常解码）。
    public enum Mode: String, Codable, Sendable { case auto, adaptive, off, x2, x3, x4 }
    public enum Quality: String, Codable, Sendable { case balanced, quality, lowLatency }

    public var mode: Mode = .auto
    public var quality: Quality = .balanced
    public var sigma: Double = 4.0
    public var maxFlow: Double = 128
    public var confMin: Double = 0.02
    public init() {}

    // 逐字段 decodeIfPresent：缺字段用默认；未知 mode/quality（新版写、旧版读）回退默认，
    // 不因一个枚举值丢掉整份设置。
    private enum CodingKeys: String, CodingKey { case mode, quality, sigma, maxFlow, confMin }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try c.decodeIfPresent(String.self, forKey: .mode)).flatMap(Mode.init(rawValue:)) ?? .auto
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

public struct AudioSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    public var offsetMs: Int = 0
    public var bufferMs: Int = 40
    public init() {}
}

public struct RecordingSettings: Codable, Sendable, Equatable {
    public enum Codec: String, Codable, Sendable { case hevc10, proRes422HQ, proRes422 }
    public var codec: Codec = .hevc10
    public var bitrateMbps: Int = 60
    public var includeAudio: Bool = true
    public var source: String = "capture"
    public init() {}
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

public struct ShortcutSettings: Codable, Sendable, Equatable {
    public var toggle: String = "⌥⌘S"
    public var hud: String = "⌥⌘H"
    public var screenshot: String = "⌥⌘P"
    public init() {}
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
    public var audio = AudioSettings()
    public var recording = RecordingSettings()
    public var display = DisplaySettings()
    public var shortcuts = ShortcutSettings()
    public var advanced = AdvancedSettings()
    /// FR-14：按设备记住上次用的格式（deviceID → VideoFormat.label）
    public var deviceProfiles: [String: String] = [:]

    public init() {}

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

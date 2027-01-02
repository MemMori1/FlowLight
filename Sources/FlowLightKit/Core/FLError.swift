import Foundation

public enum FLError: Error, Equatable, Sendable {
    case permissionDenied(String)
    case deviceNotFound(String)
    case deviceBusy
    case formatUnsupported(String)
    case captureStartFailed(String)
    case backendUnsupported(BackendID, String)
    case backendFailed(BackendID, Int32, String)
    case backendTimeout(BackendID)
    case displayLinkUnavailable
    case diskFull(need: Int64, have: Int64)
    case recordFailed(String)
    case audioFailed(String)
}

public enum BackendID: String, Codable, Sendable {
    case llfi, metalFlow, frc, passthrough, rife

    public var label: String {
        switch self {
        case .llfi: return "LLFI"
        case .metalFlow: return "MetalFlow"
        case .frc: return "FRC"
        case .passthrough: return "直通"
        case .rife: return "RIFE"
        }
    }
}

public enum FLErrorText {
    /// 错误 → 用户文案（详细设计 §14.3）。
    public static func message(_ e: FLError) -> String {
        switch e {
        case .permissionDenied(let k): return "缺少权限：\(k)。请到系统设置 → 隐私与安全性中允许。"
        case .deviceNotFound: return "找不到采集设备，请检查 USB 连接。"
        case .deviceBusy: return "采集设备被其它程序占用（如 OBS / QuickTime）。"
        case .formatUnsupported(let f): return "设备不支持格式：\(f)。"
        case .captureStartFailed(let m): return "启动采集失败：\(m)"
        case .backendUnsupported(let b, let why): return "\(b.label) 不可用（\(why)），已切换为直通。"
        case .backendFailed(let b, let code, let m): return "\(b.label) 处理失败（\(code)）：\(m)"
        case .backendTimeout(let b): return "\(b.label) 超时，已降级。"
        case .displayLinkUnavailable: return "无法创建显示链路。"
        case .diskFull: return "磁盘空间不足，已停止录制。"
        case .recordFailed(let m): return "录制失败：\(m)"
        case .audioFailed(let m): return "音频失败：\(m)"
        }
    }
}

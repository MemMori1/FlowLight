import CoreGraphics
import Foundation

/// P0 #5：刷新率匹配（读当前显示模式，找能整除目标帧率的刷新率档，必要时切换）。
public enum DisplayModeController {

    public struct ModeInfo: Sendable {
        public let width: Int
        public let height: Int
        public let refresh: Double
    }

    public static func currentMode(displayID: CGDirectDisplayID = CGMainDisplayID()) -> CGDisplayMode? {
        CGDisplayCopyDisplayMode(displayID)
    }

    public static func modes(displayID: CGDirectDisplayID = CGMainDisplayID()) -> [ModeInfo] {
        guard let list = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode] else { return [] }
        return list.map {
            ModeInfo(width: $0.pixelWidth, height: $0.pixelHeight, refresh: $0.refreshRate)
        }
    }

    /// 在与当前相同分辨率/像素尺寸的模式里，找刷新率是 targetFPS 整数倍的最高档。
    /// 返回 nil 表示当前刷新率已合适，或没有更合适的档位。
    public static func bestMode(for targetFPS: Double,
                                displayID: CGDirectDisplayID = CGMainDisplayID()) -> CGDisplayMode? {
        guard targetFPS > 1, let list = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode],
              let cur = CGDisplayCopyDisplayMode(displayID) else { return nil }
        let curRefresh = cur.refreshRate
        if isMultiple(curRefresh, of: targetFPS) { return nil }
        var best: CGDisplayMode?
        for m in list where m.pixelWidth == cur.pixelWidth && m.pixelHeight == cur.pixelHeight {
            let r = m.refreshRate
            guard isMultiple(r, of: targetFPS) else { continue }
            if best == nil || r > best!.refreshRate { best = m }
        }
        return best
    }

    static func isMultiple(_ refresh: Double, of fps: Double) -> Bool {
        guard fps > 1, refresh > 1 else { return false }
        let k = refresh / fps
        return abs(k - k.rounded()) < 0.01 && k >= 1
    }

    /// 切换显示模式（CGConfigureDisplayWithDisplayMode）。
    public static func setMode(_ mode: CGDisplayMode, displayID: CGDirectDisplayID = CGMainDisplayID()) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}

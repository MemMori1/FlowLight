import Foundation

/// 音画同步时钟（详细设计 §8）。
/// 视频为主时钟：插帧会带来 Δ = 1/源帧率 的延迟，音频需要同样延迟才能对齐。
public struct AVSyncClock: Sendable, Equatable {
    /// 视频相对采集的额外延迟（插帧 Δ，秒）。
    public var videoDelay: Double
    /// 用户手动偏移（毫秒，正数 = 音频更晚）。
    public var userOffsetMs: Double
    /// 目标音频缓冲（秒）。
    public var targetBuffer: Double

    public init(videoDelay: Double = 0, userOffsetMs: Double = 0, targetBuffer: Double = 0.04) {
        self.videoDelay = videoDelay
        self.userOffsetMs = userOffsetMs
        self.targetBuffer = targetBuffer
    }

    /// 期望的环形缓冲占用（秒）。
    public var targetOccupancy: Double {
        max(0, videoDelay + targetBuffer + userOffsetMs / 1000.0)
    }

    public enum Drift: Sendable, Equatable {
        case ok
        case high
        case low
    }

    /// 当前占用是否偏离目标（±tolerance 秒）。
    public func drift(occupancy: Double, tolerance: Double = 0.02) -> Drift {
        let target = targetOccupancy
        if occupancy > target + tolerance { return .high }
        if occupancy < target - tolerance { return .low }
        return .ok
    }
}

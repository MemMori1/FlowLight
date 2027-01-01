import Foundation

/// FR-06：运行期降级策略（纯逻辑，可单测）。
public struct DegradePolicy: Sendable {
    public var maxLatePerSecond: Int
    public var maxConsecutiveFailures: Int

    public init(maxLatePerSecond: Int = 5, maxConsecutiveFailures: Int = 3) {
        self.maxLatePerSecond = maxLatePerSecond
        self.maxConsecutiveFailures = maxConsecutiveFailures
    }

    public enum Action: Sendable, Equatable { case none, degrade }

    /// - 参数 lateDelta：本采样周期内新增的迟到丢帧数
    /// - 参数 consecutiveFailures：连续失败次数
    public func evaluate(lateDelta: UInt64, consecutiveFailures: Int) -> Action {
        if consecutiveFailures >= maxConsecutiveFailures { return .degrade }
        if lateDelta >= UInt64(maxLatePerSecond) { return .degrade }
        return .none
    }
}

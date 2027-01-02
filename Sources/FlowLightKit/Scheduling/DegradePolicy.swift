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

extension DegradePolicy {
    /// 看门狗的「跟不上」计数：迟到丢帧全额计，防积压跳过按 1/4 计。
    /// 跳过本身保住了呈现节拍（只是那一对没插帧），偶发跳过不该触发降级重启；
    /// 只有持续大量跳过（≥20/秒量级）才说明后端长期超预算、值得降一档。
    /// 实测：4× 启动期跳过 ~5/秒、稳态重复帧≈0，按全额计 14 秒就误降到 3×。
    public static func badDelta(droppedDelta: UInt64, skippedDelta: UInt64) -> UInt64 {
        droppedDelta + skippedDelta / 4
    }
}

/// 看门狗判定门（2027-01-02 丢帧修复）：旧逻辑启动 6 秒宽限后单秒迟到 ≥5 就降级重启，
/// 冷启动（VT 会话/着色器编译/窗口尺寸变化）的迟到经常拖到第 7–8 秒，实测每次启动
/// 都误降级一次、管线重启本身又是一次停顿。现在：宽限 10 秒，且要连续 2 秒
/// 都超阈值才降级（真跟不上是持续丢，瞬时尖峰不重启）；降级后冷却 10 秒。
public struct WatchdogGate: Sendable {
    public var graceSeconds: Double = 10
    public var cooldownSeconds: Double = 10
    public var requiredConsecutiveSeconds: Int = 2
    public var policy = DegradePolicy()
    private var consecutiveOver = 0

    public init() {}

    /// 每秒调用一次。返回 true 表示现在应降级一级。
    /// - 参数 secondsSinceStart：管线启动至今秒数（宽限期内不判、且清零计数）
    /// - 参数 secondsSinceLastDegrade：距上次降级秒数（冷却期内不判）
    public mutating func shouldDegrade(lateDelta: UInt64,
                                       secondsSinceStart: Double,
                                       secondsSinceLastDegrade: Double) -> Bool {
        if secondsSinceStart < graceSeconds {
            consecutiveOver = 0
            return false
        }
        if policy.evaluate(lateDelta: lateDelta, consecutiveFailures: 0) == .degrade {
            consecutiveOver += 1
        } else {
            consecutiveOver = 0
        }
        guard consecutiveOver >= requiredConsecutiveSeconds else { return false }
        guard secondsSinceLastDegrade >= cooldownSeconds else { return false }
        consecutiveOver = 0
        return true
    }
}


/// 降级自动恢复门（2027-01-02）：旧看门狗只降不升，阶梯走到 3 级直通后
/// 永久不补帧，用户只能手动重选源/模式（「补着补着突然不补了」）。
/// 现在降级后先等冷却，再要求连续多秒健康（badDelta ≤1）才升一级；
/// 直通时没有迟到丢帧、必然健康，会自动试回 2×；若仍跟不上，
/// 看门狗会再降级，冷却保证不快速振荡重启。
public struct RecoveryGate: Sendable {
    public var cooldownSeconds: Double = 20
    public var requiredHealthySeconds: Int = 10
    public var maxBadPerSecond: UInt64 = 1
    private var consecutiveHealthy = 0

    public init() {}

    /// 每秒调用一次。返回 true 表示现在应恢复一级（degradeLevel -= 1）。
    /// - 参数 secondsSinceLastDegrade：距上次降级（或上次恢复）秒数，冷却期内不判。
    public mutating func shouldRecover(badDelta: UInt64,
                                       secondsSinceLastDegrade: Double) -> Bool {
        guard secondsSinceLastDegrade >= cooldownSeconds else {
            consecutiveHealthy = 0
            return false
        }
        if badDelta <= maxBadPerSecond {
            consecutiveHealthy += 1
        } else {
            consecutiveHealthy = 0
        }
        guard consecutiveHealthy >= requiredHealthySeconds else { return false }
        consecutiveHealthy = 0
        return true
    }
}

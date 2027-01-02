import Foundation

/// 真实源帧率识别（2027-01-02：24fps 电影源被窗口源名义 30fps 当 30 处理，
/// x3 标称 90fps、相位按 33ms 网格切 41.7ms 内容步进，节拍全错、观感不流畅）。
///
/// 原理：只数「唯一帧」（非重复帧）的时间戳。采集以 30Hz 网格投递 24fps 内容时
/// 每秒约 6 帧是重复帧，唯一帧率仍是 24；采集只投递内容变化帧时唯一帧间隔
/// 直接是 41.7ms。两种投递方式下唯一帧率都是内容真实帧率。
/// 估计值吸附到标准帧率（23.976/24/25/29.97/30/48/50/59.94/60），
/// 且同一吸附值持续稳定 ≥1 秒才对外报告，避免静态画面/变帧率内容误触发重规划。
public struct SourceRateEstimator: Sendable {
    public static let standardRates: [Double] = [
        23.976, 24, 25, 29.97, 30, 47.952, 48, 50, 59.94, 60, 120,
    ]

    /// 唯一帧时间戳环（保留最近 ~4 秒）。
    private var uniqueTimes: [Double] = []
    private var candidate: Double?
    private var candidateSince: Double = 0
    /// 已确认的真实源帧率（吸附到标准值）；未确认时为 nil。
    public private(set) var confirmedFPS: Double?

    public init() {}

    public mutating func reset() {
        uniqueTimes.removeAll()
        candidate = nil
        candidateSince = 0
        confirmedFPS = nil
    }

    /// 喂一帧。isDuplicate 为帧分析判定的重复帧（内容没变）。
    /// 返回新确认的帧率（与此前 confirmed 不同时），供上层决定是否重规划。
    @discardableResult
    public mutating func feed(hostTime t: Double, isDuplicate: Bool) -> Double? {
        guard !isDuplicate else { return nil }
        if let last = uniqueTimes.last, t <= last { return nil }
        uniqueTimes.append(t)
        // 只保留最近 4 秒，且至少留 2 秒窗口做估计
        while uniqueTimes.count > 2, let first = uniqueTimes.first, t - first > 4.0 {
            uniqueTimes.removeFirst()
        }
        guard let estimate = currentEstimate(now: t),
              let snapped = Self.snap(estimate) else {
            candidate = nil
            return nil
        }
        if candidate == snapped {
            if t - candidateSince >= 1.0, confirmedFPS != snapped {
                confirmedFPS = snapped
                return snapped
            }
        } else {
            candidate = snapped
            candidateSince = t
        }
        return nil
    }

    /// 唯一帧平均间隔（窗口跨度 / 间隔数）。调度器理想网格必须用均值：
    /// 24fps 内容以 30Hz 采集网格投递时唯一帧 dt 是 33/33/66ms 交替，
    /// EMA 被 33ms 主导而偏低（约 38ms），网格每对落后真实时间约 4ms、
    /// 漂移累积吃掉首槽余量，插帧槽出生就过期被丢（2027-01-02 实测
    /// 3×72fps dropped 223/12s、出帧远低于目标）。均值则准确等于 41.7ms。
    public var meanInterval: Double? {
        guard uniqueTimes.count >= 30, let first = uniqueTimes.first,
              let last = uniqueTimes.last, last > first else { return nil }
        return (last - first) / Double(uniqueTimes.count - 1)
    }

    /// 最近 ≥1.5 秒窗口内的唯一帧率估计；样本不足返回 nil。
    func currentEstimate(now: Double) -> Double? {
        guard uniqueTimes.count >= 30, let first = uniqueTimes.first else { return nil }
        let span = now - first
        guard span >= 1.5 else { return nil }
        return Double(uniqueTimes.count - 1) / span
    }

    /// 吸附到标准帧率：相对误差 ≤2.5% 才吸附（23.976 与 24 差 0.1%，
    /// 吸附取更近者；两者节拍差可忽略，识别成哪个都比当 30 强）。
    public static func snap(_ fps: Double) -> Double? {
        guard fps > 5 else { return nil }
        var best: Double?
        var bestErr = Double.greatestFiniteMagnitude
        for r in standardRates {
            let err = abs(fps - r) / r
            if err < bestErr { bestErr = err; best = r }
        }
        return bestErr <= 0.025 ? best : nil
    }
}

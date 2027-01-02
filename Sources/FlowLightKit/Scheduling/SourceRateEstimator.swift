import Foundation

/// 真实源帧率识别（2027-01-02：24fps 电影源被窗口源名义 30fps 当 30 处理，
/// x3 标称 90fps、相位按 33ms 网格切 41.7ms 内容步进，节拍全错、观感不流畅）。
///
/// 原理：只数「唯一帧」（非重复帧）的时间戳。采集以 30Hz 网格投递 24fps 内容时
/// 每秒约 6 帧是重复帧，唯一帧率仍是 24；采集只投递内容变化帧时唯一帧间隔
/// 直接是 41.7ms。两种投递方式下唯一帧率都是内容真实帧率。
/// 估计值吸附到标准帧率（23.976/24/25/29.97/30/48/50/59.94/60），
/// 且同一吸附值持续稳定 ≥0.7 秒才对外报告，避免静态画面/变帧率内容误触发重规划。
///
/// v0.15.6 加固（防鸡生蛋）：后端过载时采集唯一帧被压到 17–19fps，
/// 纯均值估计吸附不到任何标准值 → 永不重规划 → 计划停在名义 30→90
/// 继续过载。均值吸附失败时改看间隔分布：丢帧只会把个别间隔拉长到
/// 约 2 倍，正常间隔簇（≤40 分位间隔×1.5）均值仍是真实源周期
/// （24 源丢 30% 帧：间隔 41.7/83ms 交替，簇均值 41.7ms → 24；
/// 30 源同理簇均值 33ms → 30，不会误判 24）。24 内容以 30Hz 网格
/// 投递时间隔 33/66ms、簇会误读 30，所以必须先试均值（41.7ms 正确
/// 吸附 24），均值吸附成功时永不走簇路径。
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
        guard let snapped = snappedEstimate(now: t) else {
            candidate = nil
            return nil
        }
        if candidate == snapped {
            if t - candidateSince >= 0.7, confirmedFPS != snapped {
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

    /// 最近 3 秒窗口的吸附估计；样本不足返回 nil。
    /// 先均值吸附（量化网格投递下均值才对），失败再用短间隔簇
    /// （丢帧把均值压低时簇周期仍是真实源周期，见类型注释）。
    func snappedEstimate(now: Double) -> Double? {
        let recent = uniqueTimes.filter { now - $0 <= 3.0 }
        guard recent.count >= 20, let first = recent.first else { return nil }
        let span = now - first
        guard span >= 1.2 else { return nil }
        let meanFPS = Double(recent.count - 1) / span
        if let snapped = Self.snap(meanFPS) { return snapped }

        let intervals = zip(recent.dropFirst(), recent)
            .map { $0 - $1 }
            .filter { $0 > 0.004 && $0 < 0.25 }
        guard intervals.count >= 19 else { return nil }
        let sorted = intervals.sorted()
        let p40 = sorted[Int(Double(sorted.count - 1) * 0.40)]
        // 正常间隔簇：含采集量化抖动（如 160Hz 网格 37.5/43.75ms），
        // 排除丢帧造成的约 2 倍长间隔。
        let cluster = intervals.filter { $0 <= p40 * 1.5 }
        guard cluster.count >= max(10, intervals.count / 3) else { return nil }
        let clusterMean = cluster.reduce(0, +) / Double(cluster.count)
        guard clusterMean > 0 else { return nil }
        let robustFPS = 1.0 / clusterMean
        // 丢帧率 >~45% 时簇不可信（也可能是变帧率内容），不硬吸附。
        guard robustFPS <= meanFPS * 1.8 else { return nil }
        return Self.snap(robustFPS, tolerance: 0.04)
    }

    /// 吸附到标准帧率：相对误差 ≤tolerance 才吸附（默认 2.5%；
    /// 23.976 与 24 差 0.1%，吸附取更近者，两者节拍差可忽略）。
    public static func snap(_ fps: Double, tolerance: Double = 0.025) -> Double? {
        guard fps > 5 else { return nil }
        var best: Double?
        var bestErr = Double.greatestFiniteMagnitude
        for r in standardRates {
            let err = abs(fps - r) / r
            if err < bestErr { bestErr = err; best = r }
        }
        return bestErr <= tolerance ? best : nil
    }
}

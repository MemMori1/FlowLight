import Foundation

/// 时间轴数学（详细设计 §4.1 / §4.3）。
public enum PhaseMath {
    /// 插帧延迟定律：输出整体延迟 = 1 / 源帧率。
    public static func delay(sourceFPS: Double) -> Double {
        sourceFPS > 0 ? 1.0 / sourceFPS : 0
    }

    /// 高倍率（>2×）延迟：首个插帧槽距后端提交只有 Δ/ratio（30fps 4× 仅 8.3ms），
    /// 而后端 p50 约 20ms（MetalFlow convert+flow+warp 实测 ~21ms），槽位必然过期被丢、
    /// 还堵住其后所有槽（2027-01-02 冒烟：3×/4×/自适应出帧掉到 ~55fps 并被看门狗降级）。
    /// 故 ratio>2 时补 headroom，使首槽距提交 ≥26ms（后端 p50 ~21–24ms + 抖动余量，
    /// 20ms 时冒烟仍丢 ~7 槽/秒触发看门狗）；2× 及以下保持 Δ 不增加延迟。
    public static func delay(sourceFPS: Double, ratio: Double) -> Double {
        guard sourceFPS > 0 else { return 0 }
        let delta = 1.0 / sourceFPS
        guard ratio > 2.05 else { return delta }
        return delta + max(0, 0.026 - delta / ratio)
    }

    /// 给定源时间与相位，计算「输出槽位」的呈现时间（host 秒）。
    /// - 参数 source / next：相邻两源帧的 host 时间
    /// - 参数 phase：(0,1) 之间的相位
    /// - 参数 delay：延迟定律里的 Δ
    public static func outputTime(source: Double, next: Double, phase: Float, delay: Double) -> Double {
        source + Double(phase) * (next - source) + delay
    }

    /// 迟到的判定阈值（默认 1.5 个输出帧间隔）。
    public static func lateThreshold(frameInterval: Double) -> Double {
        frameInterval * 1.5
    }

    /// 迟到阈值（带源帧率兜底）：高倍率输出间隔很小（120fps → 12.5ms），
    /// 后端抖动一超过就丢槽并堵队列；兜底到 0.75 个源帧间隔（30fps → 25ms）。
    public static func lateThreshold(frameInterval: Double, sourceFPS: Double) -> Double {
        max(lateThreshold(frameInterval: frameInterval),
            sourceFPS > 0 ? 0.75 / sourceFPS : 0)
    }
}

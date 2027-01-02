import Foundation

/// 时间轴数学（详细设计 §4.1 / §4.3）。
public enum PhaseMath {
    /// 插帧延迟定律：输出整体延迟 = 1 / 源帧率。
    public static func delay(sourceFPS: Double) -> Double {
        sourceFPS > 0 ? 1.0 / sourceFPS : 0
    }

    /// 高倍率（>2×）延迟：首个插帧槽距后端提交只有 Δ/ratio（30fps 4× 仅 8.3ms），
    /// 而后端 p50 约 20ms（MetalFlow convert+flow+warp 实测 ~20ms），槽位必然过期被丢、
    /// 还堵住其后所有槽（2027-01-02 冒烟：3×/4×/自适应出帧掉到 ~55fps 并被看门狗降级）。
    /// 故 ratio>2 时补 headroom，使首槽距提交 ≥32ms。原 26ms 只比 p50 多 6ms，
    /// 光流与预览/WindowServer 争 GPU/ANE 的抖动经常越过：2027-01-02 用户报丢帧严重，
    /// 实测 1080p30 4× 稳态出 120fps、dropped 0，但呈现间隔 >20.8ms 的重复帧 +4~6/秒
    /// （槽未就绪堵队列 → 停顿后连发，观感即丢帧）。当时提到 42ms 止血；
    /// 防积压跳过 + warp 输出封顶 + 鬼影修复落地后后端 p50 ~19ms、p99 ~24ms（1080p30 4×），
    /// 42ms 余量过剩、整体延迟白多 10ms，2027-01-02 降回 32ms（仍比 p99 多 ~8ms，
    /// 偶发抖动靠呈现 tolerance 8ms + lateThreshold 25ms 吸收，不丢槽）。
    /// 音频同步走同一 delay，不会音画错位；
    /// 2× 及以下保持 Δ 不增加延迟（LLFI ~12ms、首槽余量够）。
    public static let highRatioHeadroom: Double = 0.032
    /// MetalFlow 首槽余量：大窗口源（3574×1498）实测插帧 p50 25.3ms，
    /// 2× 时首槽距提交只有 Δ/2（24fps 源 = 20.8ms）< p50，插帧槽必然过期、
    /// 堵队列连带丢源帧槽，出帧 48 目标只剩 35、看门狗再降级到直通
    /// （2027-01-02 用户截图）。降级阶梯降倍率反而缩短首槽余量、加速恶化，
    /// 故余量必须按后端实测延迟给、与倍率无关：MetalFlow 36ms、LLFI 16ms。
    // 46ms = 后端 p99 约 32ms + 60Hz 采集网格交付抖动约 12ms + 余量。
    public static let metalFlowHeadroom: Double = 0.046
    public static let llfiHeadroom: Double = 0.016
    /// RIFE 首槽余量：Core ML 小画布推理 + 输入/输出转换（bench 实测后定，见 docs/RIFE.md）。
    public static let rifeHeadroom: Double = 0.055
    public static func delay(sourceFPS: Double, ratio: Double,
                             headroom: Double? = nil) -> Double {
        guard sourceFPS > 0 else { return 0 }
        let delta = 1.0 / sourceFPS
        // 未指定后端余量时保持旧行为：仅高倍率补 32ms，2× 及以下 Δ。
        guard let headroom else {
            guard ratio > 2.05 else { return delta }
            return delta + max(0, highRatioHeadroom - delta / ratio)
        }
        guard ratio > 1.05 else { return delta }
        return delta + max(0, headroom - delta / ratio)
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

import Foundation

/// 时间轴数学（详细设计 §4.1 / §4.3）。
public enum PhaseMath {
    /// 插帧延迟定律：输出整体延迟 = 1 / 源帧率。
    public static func delay(sourceFPS: Double) -> Double {
        sourceFPS > 0 ? 1.0 / sourceFPS : 0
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
}

import Foundation

/// 后端对倍率的能力（详细设计 §4.2）。
public enum BackendRateCapability: Sendable, Equatable {
    /// 只能整数倍（LLFI：2× / 4×）。
    case integerOnly(maxMultiplier: Int)
    /// 任意有理倍率（MetalFlow）。
    case rational(maxTargetFPS: Double)
}

public struct RatePlan: Sendable, Equatable {
    public let sourceFPS: Double
    public let displayHz: Double
    public let targetFPS: Double
    public let ratio: Double
    /// 1 = 直通；2/4 = 整数倍；nil = 有理倍率。
    public let integerMultiplier: Int?
    public let judderFree: Bool
    public let note: String?

    public var isPassthrough: Bool { integerMultiplier == 1 }

    /// 整数倍率对应的相位列表（LLFI 可用：[0.5] / [0.25, 0.5, 0.75]）。
    public var phases: [Float] {
        guard let m = integerMultiplier, m >= 2 else { return [] }
        return FrameRatePlanner.phases(multiplier: m)
    }

    /// 第 index 对源帧要生成的插帧相位。
    public func phases(forPair index: Int) -> [Float] {
        if let m = integerMultiplier, m >= 2 { return FrameRatePlanner.phases(multiplier: m) }
        guard integerMultiplier == nil, ratio > 1.05 else { return [] }
        return FrameRatePlanner.rationalPhases(ratio: ratio, pairIndex: index)
    }
}

public enum FrameRatePlanner {
    /// 常见的显示器刷新率档位（用于给出建议）。
    public static let commonRefreshRates: [Double] = [30, 50, 60, 120, 144, 160]

    public static func plan(sourceFPS: Double,
                            displayHz: Double,
                            capability: BackendRateCapability) -> RatePlan {
        guard sourceFPS > 1, displayHz > 1 else {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: "无效输入")
        }
        if sourceFPS >= displayHz * 0.95 {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: nil)
        }
        switch capability {
        case .integerOnly(let maxMultiplier):
            return integerPlan(sourceFPS: sourceFPS, displayHz: displayHz, maxMultiplier: max(1, maxMultiplier))
        case .rational(let maxTargetFPS):
            return rationalPlan(sourceFPS: sourceFPS, displayHz: displayHz, maxTargetFPS: maxTargetFPS)
        }
    }

    private static func integerPlan(sourceFPS: Double, displayHz: Double, maxMultiplier: Int) -> RatePlan {
        var best: (n: Int, ok: Bool)? = nil
        if maxMultiplier >= 2 {
            // LLFI 只支持 2× / 4×：只在 {4, 2} 里找「整除刷新率」的倍率（越大越顺滑）
            for n in [4, 2] where n <= maxMultiplier {
                let ratio = displayHz / (sourceFPS * Double(n))
                if abs(ratio - ratio.rounded()) < 0.005 {
                    best = (n, true)
                    break
                }
            }
            if best == nil { best = (2, false) }
        }
        guard let chosen = best else {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: nil)
        }
        let target = sourceFPS * Double(chosen.n)
        var note: String? = nil
        if !chosen.ok {
            let suggestion = commonRefreshRates.first { hz in
                let r = hz / (sourceFPS * Double(chosen.n))
                return abs(r - r.rounded()) < 0.005
            }
            if let s = suggestion {
                note = "当前 \(fmt(displayHz))Hz 下 \(fmt(sourceFPS))fps ×\(chosen.n) 不整除；建议显示器切到 \(fmt(s))Hz，或用 MetalFlow"
            } else {
                note = "无整数倍方案；建议用 MetalFlow（任意有理倍率）"
            }
        }
        return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: target,
                        ratio: Double(chosen.n), integerMultiplier: chosen.n,
                        judderFree: chosen.ok, note: note)
    }

    private static func rationalPlan(sourceFPS: Double, displayHz: Double, maxTargetFPS: Double) -> RatePlan {
        // 目标必须是刷新率的整数分之一（整除刷新率），且 ≤ maxTargetFPS：target = displayHz / k
        let k = max(1, Int(ceil(displayHz / maxTargetFPS - 1e-9)))
        let target = displayHz / Double(k)
        let ratio = target / sourceFPS
        if ratio < 1.05 {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: nil)
        }
        let rounded = ratio.rounded()
        let isInteger = abs(ratio - rounded) < 0.005
        return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: target,
                        ratio: ratio, integerMultiplier: isInteger ? Int(rounded) : nil,
                        judderFree: true, note: isInteger ? nil : "有理倍率 \(String(format: "%.3f", ratio))×")
    }

    /// 强制指定倍率（FR-05：手动 2×/4×）。
    public static func forced(sourceFPS: Double, displayHz: Double, multiplier: Int) -> RatePlan {
        let m = max(1, multiplier)
        let target = sourceFPS * Double(m)
        let r = displayHz / target
        let ok = abs(r - r.rounded()) < 0.005
        return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: target,
                        ratio: Double(m), integerMultiplier: m, judderFree: ok, note: nil)
    }

    /// 整数倍率的相位列表：[0.5] / [0.25, 0.5, 0.75]。
    public static func phases(multiplier: Int) -> [Float] {
        guard multiplier >= 2 else { return [] }
        return (1..<multiplier).map { Float($0) / Float(multiplier) }
    }

    /// 有理倍率的相位：第 i 对源帧要插 k 帧（k = floor((i+1)r) - floor(ir) - 1），相位均匀分布。
    /// 例：2.5× → k 交替 1,2,1,2…；2.0× → 恒 1（[0.5]）；4× → 恒 3（[0.25,0.5,0.75]）。
    public static func rationalPhases(ratio: Double, pairIndex: Int) -> [Float] {
        guard ratio > 1.0, pairIndex >= 0 else { return [] }
        let i = Double(pairIndex)
        let k = Int(floor((i + 1) * ratio) - floor(i * ratio)) - 1
        guard k > 0 else { return [] }
        return (1...k).map { Float(Double($0) / Double(k + 1)) }
    }

    private static func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v)
    }
}

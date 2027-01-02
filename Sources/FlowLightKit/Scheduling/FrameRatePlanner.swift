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

    /// 自适应目标帧率：目标 = min(显示刷新率, 源 × maxMultiplier)，有理倍率经 MetalFlow 实现
    /// （如 30fps@160Hz → 4.00×/120fps、24@160 → 4.00×/96fps、50@160 → 3.20×/160fps）。
    /// 恰为整数倍时 integerMultiplier 有值：2×/4× 管线可走 LLFI，3× 无 LLFI 走 MetalFlow 两相位。
    /// 预算上限：源 ≥59fps 时每对源帧预算 ≤16.9ms，MetalFlow 光流+合成 p50 已接近预算，
    /// 故默认目标封顶 120fps（如 60@160 → 2.00×/120fps 可走 LLFI，不硬冲 2.67×/160fps）；
    /// 看门狗降级时管线传 maxTargetFPS=120 再降一档。源 ≥ 刷新率（或封顶后 ≤ 源）→ 直通。
    public static func adaptive(sourceFPS: Double, displayHz: Double,
                                maxMultiplier: Double = 4,
                                maxTargetFPS: Double? = nil) -> RatePlan {
        guard sourceFPS > 1, displayHz > 1 else {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: "无效输入")
        }
        if sourceFPS >= displayHz * 0.95 {
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: nil)
        }
        let cap = maxTargetFPS ?? (sourceFPS >= 59 ? 120 : Double.infinity)
        let uncapped = min(displayHz, sourceFPS * max(1, maxMultiplier))
        let target = min(uncapped, cap)
        let ratio = target / sourceFPS
        if ratio < 1.05 {
            let note = cap < uncapped ? "自适应目标封顶 \(fmt(cap))fps ≤ 源帧率，直通" : nil
            return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: sourceFPS,
                            ratio: 1, integerMultiplier: 1, judderFree: true, note: note)
        }
        let rounded = ratio.rounded()
        let isInteger = abs(ratio - rounded) < 0.005 && rounded >= 2
        let refreshRatio = displayHz / target
        let judderFree = abs(refreshRatio - refreshRatio.rounded()) < 0.005
        var notes: [String] = []
        if cap < uncapped - 0.001 { notes.append("目标封顶 \(fmt(cap))fps（预算保护）") }
        if !isInteger { notes.append("有理倍率 \(String(format: "%.2f", ratio))×") }
        return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: target,
                        ratio: ratio, integerMultiplier: isInteger ? Int(rounded) : nil,
                        judderFree: judderFree, note: notes.isEmpty ? nil : notes.joined(separator: "；"))
    }

    /// 强制指定倍率（FR-05：手动 2×/3×/4×）。
    public static func forced(sourceFPS: Double, displayHz: Double, multiplier: Int) -> RatePlan {
        let m = max(1, multiplier)
        let target = sourceFPS * Double(m)
        let r = displayHz / target
        let ok = abs(r - r.rounded()) < 0.005
        return RatePlan(sourceFPS: sourceFPS, displayHz: displayHz, targetFPS: target,
                        ratio: Double(m), integerMultiplier: m, judderFree: ok, note: nil)
    }

    /// 强制倍率的预算封顶版（2027-01-02 丢帧修复）：
    /// - 降级阶梯：degradeLevel 每升一级实际倍率降一档（4×→3×→2×→直通）。
    ///   旧看门狗对强制模式只跳过 LLFI / 直通，4× 降一级后计划不变、只多一次重启停顿。
    /// - 目标封顶：不超过显示刷新率（呈现不出来只会积压队列被 trim 丢帧）；
    ///   源 ≥59fps 时再封顶 120fps（每对预算 ≤16.9ms，3×/4× 后端 ~20ms 跟不上，
    ///   如屏幕源 60fps 强制 4× 目标 240fps 是必然严重丢帧）。
    /// 封顶/降级后 note 说明原因，UI 标签显示实际倍率。
    public static func forcedCapped(sourceFPS: Double, displayHz: Double,
                                    multiplier: Int, degradeLevel: Int = 0) -> RatePlan {
        var m = max(1, multiplier - max(0, degradeLevel))
        let cap = sourceFPS >= 59 ? min(displayHz, 120) : displayHz
        while m > 1, sourceFPS * Double(m) > cap + 0.001 { m -= 1 }
        var plan = forced(sourceFPS: sourceFPS, displayHz: displayHz, multiplier: m)
        if m < multiplier {
            let why = degradeLevel > 0 && m <= multiplier - degradeLevel
                ? "看门狗降级至 \(m)×" : "目标封顶 \(fmt(cap))fps，实际 \(m)×"
            plan = RatePlan(sourceFPS: plan.sourceFPS, displayHz: plan.displayHz,
                            targetFPS: plan.targetFPS, ratio: plan.ratio,
                            integerMultiplier: plan.integerMultiplier,
                            judderFree: plan.judderFree, note: why)
        }
        return plan
    }

    /// 整数倍率的相位列表：2× [0.5] / 3× [1/3, 2/3] / 4× [0.25, 0.5, 0.75]。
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

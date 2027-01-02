import CoreVideo
import Foundation

/// 重复帧 / 场景切换检测（详细设计 §4.6 / §4.7）。
/// 在亮度平面上做稀疏网格采样（默认 64×36）算 MAD；纯 CPU，约 10µs。
public enum FrameAnalysis {

    public struct Result: Sendable, Equatable {
        public let mad: Double
        /// 网格点最大亮度差（8-bit 尺度）：局部运动（移动方块/光标）MAD 被 2304 个点稀释，
        /// 靠它兜底——任一区域明显变化就不算重复帧。
        public let maxDiff: Double
        public let isDuplicate: Bool
        public let isSceneCut: Bool
    }

    /// P1-4 校准（flowlight-bench thresholds，1080p NV12，4×4 块平均后的 MAD）：
    ///   完全相同 0.00 · 同内容+噪声σ=2 0.59 · σ=4 1.12 · 慢速 1px 1.64 · 2px 3.15 · 8px 11.52 · 切镜 52.4
    /// 原阈值 1.2 实测误判：HDR 平滑渐变滚动+方块移动的真实运动 MAD 只有 0.77，
    /// 73% 源帧对被判重复跳过插帧，出帧掉到 37fps（2027-01-01）。
    /// HDMI 采集的真重复帧是逐位相同（MAD≈0），阈值降到 0.5 只认近乎完全相同；
    /// 带噪静止画面会照常插帧（光流≈0，无伪影，只是多耗一点 GPU）。切镜 18 不变。
    public static let duplicateThreshold: Double = 0.5   // 8-bit 尺度
    /// 局部变化阈值：网格点差超过它视为有运动（噪声块平均后 max 约 1–2，远低于此）。
    public static let duplicateMaxDiffThreshold: Double = 6.0
    public static let sceneCutThreshold: Double = 18.0
    /// 有效切镜判定（2027-01-02 偶尔卡顿修复）：固定 MAD>18 在大画幅电影
    /// 快速运镜/动作场面误判率极高——diagnostics.log 实测 Infuse 源 cut
    /// 2–5 次/秒，每次误判都冻结一对插帧槽（填上一帧）再跳到当前帧，
    /// 正是「偶尔卡顿」的观感。改自适应：阈值随近期 MAD EMA 抬高
    /// （动作场面 EMA 高、阈值封顶 36，真切镜校准 MAD 52 仍检出）；
    /// 缺帧间隙（gapRatio>1.6）运动累积 MAD 天然变大，不判切镜
    /// （跨隙插帧平滑好过冻结+跳变），除非 MAD 大到必是真切镜。
    public static func effectiveSceneCut(mad: Double, recentMadEMA: Double?,
                                         gapRatio: Double) -> Bool {
        guard mad > sceneCutThreshold else { return false }
        if gapRatio > 1.6, mad <= 36 { return false }
        let adaptive = min(36.0, max(sceneCutThreshold, (recentMadEMA ?? 0) * 2.5))
        return mad > adaptive
    }
    /// 每个网格点取 block×block 小块的平均亮度（压噪声，P1-4 校准）。
    public static let blockSize: Int = 4

    public static func compare(_ a: CVPixelBuffer, _ b: CVPixelBuffer,
                               gridWidth: Int = 64, gridHeight: Int = 36) -> Result {
        guard let r = diffStats(a, b, gridWidth: gridWidth, gridHeight: gridHeight, block: blockSize) else {
            return Result(mad: 0, maxDiff: 0, isDuplicate: false, isSceneCut: false)
        }
        return Result(mad: r.mad, maxDiff: r.maxDiff,
                      isDuplicate: r.mad < duplicateThreshold && r.maxDiff < duplicateMaxDiffThreshold,
                      isSceneCut: r.mad > sceneCutThreshold)
    }

    /// 公开包装（基准/诊断用）：0–255 尺度的平均绝对差。
    public static func mad(_ a: CVPixelBuffer, _ b: CVPixelBuffer,
                           gridWidth: Int = 64, gridHeight: Int = 36, block: Int = 4) -> Double? {
        diffStats(a, b, gridWidth: gridWidth, gridHeight: gridHeight, block: block)?.mad
    }

    /// 返回 0–255 尺度的平均绝对差；失败返回 nil。
    static func diffStats(_ a: CVPixelBuffer, _ b: CVPixelBuffer,
                          gridWidth: Int, gridHeight: Int, block: Int = 1) -> (mad: Double, maxDiff: Double)? {
        let wa = CVPixelBufferGetWidth(a), ha = CVPixelBufferGetHeight(a)
        let wb = CVPixelBufferGetWidth(b), hb = CVPixelBufferGetHeight(b)
        guard wa == wb, ha == hb, wa > 0, ha > 0 else { return nil }

        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }

        let planes = CVPixelBufferGetPlaneCount(a)
        guard let baseA = CVPixelBufferGetBaseAddress(a),
              let baseB = CVPixelBufferGetBaseAddress(b) else { return nil }

        var sum = 0.0
        var count = 0
        var maxDiff = 0.0
        func accumulate(_ d: Double) { sum += d; count += 1; if d > maxDiff { maxDiff = d } }
        if planes >= 1 {
            // NV12 / P010：plane 0 为亮度
            guard let pA = CVPixelBufferGetBaseAddressOfPlane(a, 0),
                  let pB = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return nil }
            let strideA = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
            let strideB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
            let fmt = CVPixelBufferGetPixelFormatType(a)
            let is10 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                        || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            if is10 {
                // P010：16-bit 容器（值 << 6）→ 取 10-bit → 映射到 8-bit 尺度；
                // 与 NV12 一样做 block×block 平均（之前逐点采样，噪声 MAD 虚高、校准不一致）
                let pa = pA.assumingMemoryBound(to: UInt16.self)
                let pb = pB.assumingMemoryBound(to: UInt16.self)
                let sA = strideA / 2, sB = strideB / 2
                let n = max(1, block)
                for gy in 0..<gridHeight {
                    let y0 = min(ha - 1, gy * ha / gridHeight)
                    for gx in 0..<gridWidth {
                        let x0 = min(wa - 1, gx * wa / gridWidth)
                        var sa = 0, sb = 0, cnt = 0
                        for dy in 0..<n where y0 + dy < ha {
                            let ra = pa + (y0 + dy) * sA
                            let rb = pb + (y0 + dy) * sB
                            for dx in 0..<n where x0 + dx < wa {
                                sa += Int(ra[x0 + dx] >> 8); sb += Int(rb[x0 + dx] >> 8); cnt += 1
                            }
                        }
                        if cnt > 0 { accumulate(abs(Double(sa) / Double(cnt) - Double(sb) / Double(cnt))) }
                    }
                }
            } else {
                let pa = pA.assumingMemoryBound(to: UInt8.self)
                let pb = pB.assumingMemoryBound(to: UInt8.self)
                let n = max(1, block)
                for gy in 0..<gridHeight {
                    let y0 = min(ha - 1, gy * ha / gridHeight)
                    for gx in 0..<gridWidth {
                        let x0 = min(wa - 1, gx * wa / gridWidth)
                        if n == 1 {
                            accumulate(abs(Double(pa[y0 * strideA + x0]) - Double(pb[y0 * strideB + x0])))
                        } else {
                            // 小块平均：噪声按 1/n² 平均掉，运动/切镜的信号还在
                            var sa = 0, sb = 0, cnt = 0
                            for dy in 0..<n where y0 + dy < ha {
                                let ra = pa + (y0 + dy) * strideA
                                let rb = pb + (y0 + dy) * strideB
                                for dx in 0..<n where x0 + dx < wa {
                                    sa += Int(ra[x0 + dx]); sb += Int(rb[x0 + dx]); cnt += 1
                                }
                            }
                            if cnt > 0 { accumulate(abs(Double(sa) / Double(cnt) - Double(sb) / Double(cnt))) }
                        }
                    }
                }
            }
        } else {
            // BGRA：取 G 通道
            let stride = CVPixelBufferGetBytesPerRow(a)
            let pa = baseA.assumingMemoryBound(to: UInt8.self)
            let pb = baseB.assumingMemoryBound(to: UInt8.self)
            for gy in 0..<gridHeight {
                let y = gy * ha / gridHeight
                let rowA = pa + y * stride
                let rowB = pb + y * stride
                for gx in 0..<gridWidth {
                    let x = gx * wa / gridWidth * 4 + 1
                    accumulate(abs(Double(rowA[x]) - Double(rowB[x])))
                }
            }
        }
        return count > 0 ? (mad: sum / Double(count), maxDiff: maxDiff) : nil
    }
}

import Foundation

/// 音频混音参数（源音频 + 麦克风）：监听与录制共用同一套音量，
/// 麦克风监听延迟只影响耳机里听到的自己（录制按采集时刻对齐，不受它影响）。
public struct AudioMixSettings: Sendable, Equatable {
    public var sourceVolume: Double = 1.0        // 0...1.5
    public var micEnabled: Bool = false
    public var micVolume: Double = 0.8           // 0...1.5
    public var micMonitorDelayMs: Int = 30       // 0...300，麦克风监听额外缓冲
    public var micDenoiseEnabled: Bool = false
    public var micDenoiseStrength: Double = 0.5  // 0...1
    public init() {}
    public var clamped: AudioMixSettings {
        var s = self
        s.sourceVolume = min(1.5, max(0, sourceVolume))
        s.micVolume = min(1.5, max(0, micVolume))
        s.micMonitorDelayMs = min(300, max(0, micMonitorDelayMs))
        s.micDenoiseStrength = min(1, max(0, micDenoiseStrength))
        return s
    }
}

/// 纯 DSP：增益 + 软限幅、麦克风降噪（高通去隆隆声 + 噪声门）、单声道转立体声。
/// 全部交错立体声 Float32。状态化（包络/高通记忆），一路由一个实例、单线程喂。
public final class AudioDSP {
    private var envelope: Float = 0
    private var hpPrevIn: [Float] = [0, 0]
    private var hpPrevOut: [Float] = [0, 0]
    private let sampleRate: Double
    public init(sampleRate: Double = 48000) { self.sampleRate = sampleRate }

    /// 软限幅：|x|<=0.9 直通，之上 tanh 压缩到 <1，混音叠加不硬削波。
    public static func softClip(_ x: Float) -> Float {
        let a = abs(x)
        guard a > 0.9 else { return x }
        let over = (a - 0.9) / 0.1
        return (x < 0 ? -1 : 1) * (0.9 + 0.099 * tanh(over))   // 封顶 0.999，tanh 饱和也不到 1
    }

    public static func applyGain(_ samples: [Float], gain: Double) -> [Float] {
        guard gain != 1 else { return samples }
        let g = Float(gain)
        return samples.map { $0 * g }
    }

    /// 单声道 → 交错立体声；已是立体声原样返回。
    public static func toStereo(_ samples: [Float], channels: Int) -> [Float] {
        guard channels == 1 else { return samples }
        var out = [Float](repeating: 0, count: samples.count * 2)
        for i in samples.indices { out[i * 2] = samples[i]; out[i * 2 + 1] = samples[i] }
        return out
    }

    /// 麦克风降噪：80Hz 高通 + 噪声门（包络跟随，低于阈值按强度衰减）。
    /// strength 0 = 不衰减，1 = 门下衰减到约 -24dB。说话声（包络过阈）原样通过。
    /// 这是门限式降噪不是神经网络模型：压底噪/风扇声，不修混响和人声里的噪声。
    public func denoiseMic(_ samples: [Float], strength: Double) -> [Float] {
        guard strength > 0, samples.count >= 2 else { return samples }
        let s = Float(min(1, max(0, strength)))
        // 高通系数（80Hz @48k 一阶）
        let rc = 1.0 / (2 * Float.pi * 80)
        let dt = 1.0 / Float(sampleRate)
        let alpha = rc / (rc + dt)
        let threshold: Float = 0.02 + 0.06 * s          // 门限随强度抬高
        let floorGain: Float = 1 - 0.94 * s             // 门下增益（s=1 → 0.06）
        let attack: Float = 0.02                        // 包络快攻
        let release: Float = 0.0005                     // 包络慢放，防字尾被切
        var out = samples
        var i = 0
        while i + 1 < out.count {
            var peak: Float = 0
            for c in 0..<2 {
                let x = out[i + c]
                let y = alpha * (hpPrevOut[c] + x - hpPrevIn[c])
                hpPrevIn[c] = x; hpPrevOut[c] = y
                out[i + c] = y
                peak = max(peak, abs(y))
            }
            let coef = peak > envelope ? attack : release
            envelope += coef * (peak - envelope)
            // 软门：包络在阈值上下平滑过渡，避免咔哒声
            let ratio = envelope / threshold
            let gate = ratio >= 1 ? 1 : floorGain + (1 - floorGain) * ratio * ratio
            out[i] *= gate; out[i + 1] *= gate
            i += 2
        }
        return out
    }

    /// 两路交错立体声混音：a*gainA + b*gainB 后软限幅。长度以 a 为准，b 不足补零。
    public static func mix(_ a: [Float], gainA: Double, _ b: [Float], gainB: Double) -> [Float] {
        let ga = Float(gainA), gb = Float(gainB)
        var out = [Float](repeating: 0, count: a.count)
        for i in a.indices {
            let bv: Float = i < b.count ? b[i] : 0
            out[i] = softClip(a[i] * ga + bv * gb)
        }
        return out
    }
}

/// 麦克风录制混音缓冲：麦克风块大小与源音频块不一致，攒着按源块帧数取。
/// 积压超过上限（两路时钟漂移）丢最旧，不足补静音——录制时间轴以源音频为准。
public final class MicMixBuffer {
    private let lock = NSLock()
    private var ring: [Float] = []
    private let maxFrames: Int
    public init(maxMs: Int = 300, sampleRate: Double = 48000) {
        maxFrames = Int(sampleRate) * maxMs / 1000
    }
    public func push(_ stereo: [Float]) {
        lock.lock(); defer { lock.unlock() }
        ring.append(contentsOf: stereo)
        let over = ring.count / 2 - maxFrames
        if over > 0 { ring.removeFirst(over * 2) }
    }
    /// 取 frames 帧交错立体声，不足补零。
    public func pull(frames: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let want = frames * 2
        var out = [Float](repeating: 0, count: want)
        let n = min(want, ring.count)
        if n > 0 {
            out.replaceSubrange(0..<n, with: ring[0..<n])
            ring.removeFirst(n)
        }
        return out
    }
    public func clear() { lock.lock(); ring.removeAll(); lock.unlock() }
    public var bufferedFrames: Int { lock.lock(); defer { lock.unlock() }; return ring.count / 2 }
}

import AVFoundation
import Foundation

/// P3b / P0 #6：音频输出管线（AVAudioEngine + AVAudioSourceNode + 环形缓冲 + 漂移重采样）。
/// 输入：交错立体声 Float32（48kHz）；输出：引擎混音 → 设备。
/// 同步：缓冲目标占用 = AVSyncClock.targetOccupancy（插帧 Δ + 缓冲 + 用户偏移）。
/// 漂移：占用偏高 → 读指针步进 >1（快放），偏低 → <1（慢放），±1% 以内；超限才丢帧/补静音。
public final class AudioPipeline {
    public struct Stats: Sendable {
        public var pushedSamples: UInt64 = 0
        public var playedFrames: UInt64 = 0
        public var underruns: UInt64 = 0
        public var overruns: UInt64 = 0
        public var resampledFrames: UInt64 = 0
        public var occupancyMs: Double = 0
        public var running: Bool = false
    }

    public let sampleRate: Double
    public let channels: Int
    public private(set) var clock: AVSyncClock

    private let lock = NSLock()
    private var ring: [Float]
    private let capacityFrames: Int
    private var writeFrame: Int64 = 0
    private var readPos: Double = 0
    private var stats = Stats()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private let maxStep: Double = 0.01

    public init?(sampleRate: Double = 48000, channels: Int = 2, clock: AVSyncClock = AVSyncClock()) {
        guard sampleRate > 0, channels > 0 else { return nil }
        self.sampleRate = sampleRate
        self.channels = channels
        self.clock = clock
        self.capacityFrames = Int(sampleRate) * 2
        self.ring = [Float](repeating: 0, count: capacityFrames * channels)
    }

    // MARK: - 控制

    public func start() throws {
        let engine = AVAudioEngine()
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                channels: AVAudioChannelCount(channels), interleaved: false)!
        let node = AVAudioSourceNode(format: fmt) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            self?.render(frameCount: Int(frameCount), abl: audioBufferList)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        try engine.start()
        self.engine = engine
        self.sourceNode = node
        lock.lock(); stats.running = true; lock.unlock()
    }

    public func stop() {
        engine?.stop()
        engine = nil
        sourceNode = nil
        lock.lock(); stats.running = false; lock.unlock()
    }

    public func configure(videoDelay: Double, offsetMs: Double) {
        lock.lock()
        clock.videoDelay = videoDelay
        clock.userOffsetMs = offsetMs
        lock.unlock()
    }

    public func installOutputTap(_ handler: @escaping (AVAudioPCMBuffer) -> Void) {
        engine?.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buf, _ in handler(buf) }
    }

    // MARK: - 输入

    public func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        stats.pushedSamples += UInt64(samples.count)
        let frames = samples.count / channels
        guard frames > 0 else { return }

        let targetFrames = clock.targetOccupancy * sampleRate
        let tolFrames = 0.02 * sampleRate
        let occupancy = Double(writeFrame) - readPos
        if occupancy > targetFrames + tolFrames {
            // 安全阀：占用超目标 20ms 以上 → 直接前跳（丢最旧）
            readPos += (occupancy - targetFrames)
            stats.overruns += 1
        }

        for f in 0..<frames {
            let idx = Int((writeFrame + Int64(f)) % Int64(capacityFrames))
            for c in 0..<channels {
                ring[idx * channels + c] = samples[f * channels + c]
            }
        }
        writeFrame += Int64(frames)
        stats.occupancyMs = (Double(writeFrame) - readPos) / sampleRate * 1000
    }

    // MARK: - 渲染（带漂移重采样）

    private func render(frameCount: Int, abl: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        lock.lock(); defer { lock.unlock() }

        let targetFrames = max(1.0, clock.targetOccupancy * sampleRate)
        let occupancy = Double(writeFrame) - readPos
        var err = (occupancy - targetFrames) / targetFrames
        err = max(-1.0, min(1.0, err))
        var step = 1.0 + maxStep * err          // 占用高 → 步进 >1
        step = max(1.0 - maxStep, min(1.0 + maxStep, step))
        if abs(step - 1.0) > 1e-6 { stats.resampledFrames += UInt64(frameCount) }

        var out = 0
        var underrun = false
        while out < frameCount {
            if Double(writeFrame) - readPos < 1.0 {
                underrun = true
                break
            }
            let i0 = Int(floor(readPos))
            let frac = Float(readPos - Double(i0))
            let idx0 = Int(i0 % capacityFrames)
            let idx1 = (idx0 + 1) % capacityFrames
            for c in 0..<min(channels, buffers.count) {
                let p = buffers[c].mData!.assumingMemoryBound(to: Float.self)
                let a = ring[idx0 * channels + c]
                let b = ring[idx1 * channels + c]
                p[out] = a + (b - a) * frac
            }
            readPos += step
            out += 1
        }
        if out < frameCount {
            for c in 0..<min(channels, buffers.count) {
                let p = buffers[c].mData!.assumingMemoryBound(to: Float.self)
                for f in out..<frameCount { p[f] = 0 }
            }
            stats.underruns += 1
        }
        _ = underrun
        stats.playedFrames += UInt64(frameCount)
        stats.occupancyMs = (Double(writeFrame) - readPos) / sampleRate * 1000
    }

    public func snapshot() -> Stats {
        lock.lock(); defer { lock.unlock() }
        var s = stats
        s.occupancyMs = (Double(writeFrame) - readPos) / sampleRate * 1000
        return s
    }
}

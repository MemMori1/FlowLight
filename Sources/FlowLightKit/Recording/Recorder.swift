import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// P4：录制（AVAssetWriter，HEVC / ProRes）。详细设计 §9。
public final class Recorder {

    public enum Codec: String, Sendable, CaseIterable {
        case hevc
        case proRes422HQ
        case proRes422

        public var label: String {
            switch self {
            case .hevc: return "HEVC"
            case .proRes422HQ: return "ProRes 422 HQ"
            case .proRes422: return "ProRes 422"
            }
        }
        public var fileExtension: String { self == .hevc ? "mp4" : "mov" }
        public var fileType: AVFileType { self == .hevc ? .mp4 : .mov }
    }

    public struct Config: Sendable {
        public var codec: Codec
        public var bitrateMbps: Int
        public var width: Int
        public var height: Int
        public var fps: Double
        public var url: URL
        public var includeAudio: Bool
        /// 追加帧的像素格式：采集源 NV12；MetalFlow 的显示输出 BGRA。
        public var pixelFormat: PixelFormat
        /// 自动分段：单段最长秒数（0 = 不分段）。到点自动收尾并开下一段（P1-3）。
        public var segmentSeconds: Double

        public init(codec: Codec = .hevc, bitrateMbps: Int = 60,
                    width: Int, height: Int, fps: Double, url: URL,
                    includeAudio: Bool = true, pixelFormat: PixelFormat = .nv12,
                    segmentSeconds: Double = 0) {
            self.codec = codec
            self.bitrateMbps = bitrateMbps
            self.width = width
            self.height = height
            self.fps = fps
            self.url = url
            self.includeAudio = includeAudio
            self.pixelFormat = pixelFormat
            self.segmentSeconds = segmentSeconds
        }
    }

    public struct Status: Sendable {
        public var frames: UInt64 = 0
        public var dropped: UInt64 = 0
        public var bytes: Int64 = 0
        public var isRecording: Bool = false
    }

    private let queue = DispatchQueue(label: "flowlight.recorder", qos: .utility)
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var audioFormatDesc: CMAudioFormatDescription?
    private var audioFrames: Int64 = 0
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var config: Config?
    private var tempURL: URL?
    private var frames: UInt64 = 0
    private var dropped: UInt64 = 0
    private var firstPTS: CMTime?
    private var firstHostTime: UInt64?
    private var audioWritten: Int64 = 0
    private var recording = false
    private var segmentStart: CMTime?
    private var segmentCount = 0
    /// 每段收尾后回调（自动分段时用）；finish() 的段不走这里。
    public var onSegmentFinished: ((URL) -> Void)?

    public init() {}

    // MARK: - start

    public func start(_ cfg: Config) throws {
        stopSync()
        let fm = FileManager.default
        try fm.createDirectory(at: cfg.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = cfg.url.deletingLastPathComponent()
            .appendingPathComponent(cfg.url.lastPathComponent + ".partial")
        try? fm.removeItem(at: tmp)

        let writer = try AVAssetWriter(outputURL: tmp, fileType: cfg.codec.fileType)
        let settings = Self.videoSettings(cfg)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let pf: OSType = (cfg.pixelFormat == .bgra8) ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pf,
            kCVPixelBufferWidthKey as String: cfg.width,
            kCVPixelBufferHeightKey as String: cfg.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(input) else { throw FLError.recordFailed("canAdd(input) = false") }
        writer.add(input)

        var audioIn: AVAssetWriterInput?
        if cfg.includeAudio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 320_000,
            ])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) {
                writer.add(a)
                audioIn = a
            }
        }
        guard writer.startWriting() else {
            throw FLError.recordFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        lock.lock()
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.audioInput = audioIn
        self.audioFrames = 0
        self.audioFormatDesc = Self.makeAudioFormatDescription()
        self.config = cfg
        self.tempURL = tmp
        self.frames = 0
        self.dropped = 0
        self.firstPTS = nil
        self.firstHostTime = nil
        self.audioWritten = 0
        self.segmentStart = nil
        self.recording = true
        lock.unlock()
    }

    // MARK: - append

    /// 追加一帧（NV12 / 420v）。非阻塞：入串行队列。实时性不足时丢弃并计数。
    public func append(_ packet: FramePacket) {
        lock.lock()
        let active = recording
        lock.unlock()
        guard active else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            // 自动分段：到点就收尾这一段，开下一段（丢掉当前这一帧，代价 1 帧）
            let seg = self.config?.segmentSeconds ?? 0
            if seg > 0, let start = self.segmentStart,
               CMTimeGetSeconds(CMTimeSubtract(packet.pts, start)) >= seg {
                self.lock.unlock()
                self.rotateSegment()
                return
            }
            if self.segmentStart == nil { self.segmentStart = packet.pts }
            guard let input = self.input, let writer = self.writer,
                  writer.status == .writing else {
                self.dropped += 1
                self.lock.unlock()
                return
            }
            let ready = input.isReadyForMoreMediaData
            if self.firstPTS == nil {
                self.firstPTS = packet.pts
                self.firstHostTime = packet.hostTime
            }
            let pts = CMTimeSubtract(packet.pts, self.firstPTS ?? .zero)
            let adaptor = self.adaptor
            self.lock.unlock()
            guard ready, let adaptor else {
                self.lock.lock(); self.dropped += 1; self.lock.unlock()
                return
            }
            let ok = adaptor.append(packet.buffer, withPresentationTime: pts)
            self.lock.lock()
            if ok { self.frames += 1 } else { self.dropped += 1 }
            self.lock.unlock()
        }
    }

    // MARK: - 音频（FR-21）

    /// 追加音频（交错立体声 Float32，48kHz）。
    ///
    /// `hostTime`（MonotonicClock 时基，纳秒）非 0 时，音频 PTS = 该时刻 − 首个视频帧时刻，
    /// 这样音频与视频共享同一个时间原点（P1-3 音画同步）。为 0 时退化为「按已写样本数推进」。
    public func appendAudio(_ samples: [Float], hostTime: UInt64 = 0) {
        guard !samples.isEmpty else { return }
        lock.lock()
        let active = recording
        lock.unlock()
        guard active else { return }
        queue.async {
            self.lock.lock()
            guard let input = self.audioInput, let writer = self.writer, writer.status == .writing else {
                self.lock.unlock(); return
            }
            let ready = input.isReadyForMoreMediaData
            var pts = CMTime(value: self.audioFrames, timescale: 48000)
            if hostTime != 0, let fh = self.firstHostTime {
                let rel = MonotonicClock.seconds(fromTicks: hostTime) - MonotonicClock.seconds(fromTicks: fh)
                pts = CMTime(seconds: rel, preferredTimescale: 48000)
            }
            self.lock.unlock()
            guard ready, let sb = self.makeAudioSampleBuffer(samples, pts: pts) else { return }
            if input.append(sb) {
                self.lock.lock(); self.audioFrames += Int64(samples.count / 2); self.lock.unlock()
            }
        }
    }

    /// 已写入的音频/视频帧数（音画同步校验用）。
    public func written() -> (video: UInt64, audioFrames: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (frames, audioFrames)
    }

    private static func makeAudioFormatDescription() -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        let st = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                magicCookie: nil, extensions: nil,
                                                formatDescriptionOut: &desc)
        return st == noErr ? desc : nil
    }

    private func makeAudioSampleBuffer(_ samples: [Float], pts: CMTime) -> CMSampleBuffer? {
        guard let fmt = audioFormatDesc else { return nil }
        let byteCount = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                                                 flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        samples.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        let st = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                           formatDescription: fmt, sampleCount: samples.count / 2,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                           sampleBufferOut: &sb)
        return st == noErr ? sb : nil
    }

    // MARK: - finish

    public func finish(completion: @escaping (Result<URL, FLError>) -> Void) {
        // 注意：这里必须强引用 self —— 调用方（coordinator）会立刻把 recorder 置 nil，
        // 若用 weak self，Recorder 会在 finish 执行前被释放，文件永远停在 .partial。
        queue.async {
            self.lock.lock()
            let writer = self.writer
            let input = self.input
            let audioIn = self.audioInput
            let cfg = self.config
            let tmp = self.tempURL
            self.recording = false
            self.lock.unlock()
            guard let writer, let input, let cfg, let tmp else {
                completion(.failure(.recordFailed("not recording"))); return
            }
            input.markAsFinished()
            audioIn?.markAsFinished()
            writer.finishWriting {
                self.lock.lock()
                self.writer = nil; self.input = nil; self.adaptor = nil; self.audioInput = nil
                self.lock.unlock()
                if writer.status == .completed {
                    let fm = FileManager.default
                    try? fm.removeItem(at: cfg.url)
                    do {
                        try fm.moveItem(at: tmp, to: cfg.url)
                        completion(.success(cfg.url))
                    } catch {
                        completion(.failure(.recordFailed("rename: \(error.localizedDescription)")))
                    }
                } else {
                    completion(.failure(.recordFailed(writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)")))
                }
            }
        }
    }

    private func stopSync() {
        lock.lock()
        let w = writer
        let tmp = tempURL
        recording = false
        writer = nil; input = nil; adaptor = nil
        lock.unlock()
        if let w, w.status == .writing { w.cancelWriting() }
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    public func status() -> Status {
        lock.lock(); defer { lock.unlock() }
        var s = Status()
        s.frames = frames
        s.dropped = dropped
        s.isRecording = recording
        if let cfg = config {
            let bytesPerFrame = cfg.codec == .hevc
                ? Double(cfg.bitrateMbps) * 1_000_000 / 8 / max(1, cfg.fps)
                : Double(cfg.width * cfg.height) * 1.9 / 8 / max(1, cfg.fps)
            s.bytes = Int64(Double(frames) * bytesPerFrame)
        }
        return s
    }


    // MARK: - 自动分段（P1-3）

    private func rotateSegment() {
        lock.lock()
        let writer = self.writer, input = self.input, audioIn = self.audioInput
        let cfg = self.config, tmp = self.tempURL
        self.writer = nil; self.input = nil; self.adaptor = nil; self.audioInput = nil
        self.segmentStart = nil
        lock.unlock()
        input?.markAsFinished()
        audioIn?.markAsFinished()
        writer?.finishWriting { [weak self] in
            guard let self else { return }
            if let tmp, let cfg, writer?.status == .completed {
                let fm = FileManager.default
                try? fm.removeItem(at: cfg.url)
                try? fm.moveItem(at: tmp, to: cfg.url)
                self.onSegmentFinished?(cfg.url)
            }
            self.startNextSegment()
        }
    }

    private func startNextSegment() {
        guard let cfg = config else { return }
        segmentCount += 1
        var next = cfg
        next.url = Self.segmentURL(base: cfg.url, index: segmentCount + 1)
        do { try start(next) } catch {
            NSLog("FlowLight: 自动分段失败 \(error)")
        }
    }

    /// FlowLight_2027-01-01_193000_hevc.mp4 → FlowLight_..._hevc_seg002.mp4
    /// （若 base 已带 `_segNNN` 后缀则先剥掉，避免 seg002_seg003 累积）
    public static func segmentURL(base: URL, index: Int) -> URL {
        let ext = base.pathExtension
        var stem = base.deletingPathExtension().lastPathComponent
        if let r = stem.range(of: "_seg[0-9]+$", options: .regularExpression) {
            stem.removeSubrange(r)
        }
        let name = String(format: "%@_seg%03d.%@", stem, index, ext)
        return base.deletingLastPathComponent().appendingPathComponent(name)
    }

    // MARK: - .partial 崩溃恢复（P1-3）

    /// 录制目录（默认 ~/Movies/FlowLight，可用 FL_RECORD_DIR 覆盖）。
    public static func recordingsDirectory() -> URL {
        var base = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        if let override = ProcessInfo.processInfo.environment["FL_RECORD_DIR"] {
            base = URL(fileURLWithPath: override)
        }
        return base.appendingPathComponent("FlowLight")
    }

    /// 扫出上次崩溃/断电留下的 `.partial`，移到 `recovered/` 下（不删除），返回文件名 + 字节数。
    /// 注：AVAssetWriter 的 `.partial` 没有 moov，无法修复成可播放文件；保留是为了不丢数据/可取证。
    public static func recoverLeftovers(in dir: URL? = nil) -> [(name: String, bytes: Int64)] {
        let base = dir ?? recordingsDirectory()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.fileSizeKey]) else { return [] }
        let partials = items.filter { $0.pathExtension == "partial" }
        guard !partials.isEmpty else { return [] }
        let dest = base.appendingPathComponent("recovered")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var out: [(String, Int64)] = []
        for p in partials {
            let size = (try? p.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let target = dest.appendingPathComponent(p.lastPathComponent)
            try? fm.removeItem(at: target)
            if (try? fm.moveItem(at: p, to: target)) != nil {
                out.append((p.lastPathComponent, Int64(size)))
            }
        }
        return out
    }

    // MARK: - settings

    static func videoSettings(_ cfg: Config) -> [String: Any] {
        var s: [String: Any] = [
            AVVideoWidthKey: cfg.width,
            AVVideoHeightKey: cfg.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        switch cfg.codec {
        case .hevc:
            s[AVVideoCodecKey] = AVVideoCodecType.hevc
            s[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: cfg.bitrateMbps * 1_000_000,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel,
                AVVideoMaxKeyFrameIntervalKey: Int(cfg.fps * 2),
                AVVideoAllowFrameReorderingKey: false,
            ]
        case .proRes422HQ:
            s[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
        case .proRes422:
            s[AVVideoCodecKey] = AVVideoCodecType.proRes422
        }
        return s
    }

    /// 默认文件名：~/Movies/FlowLight/FlowLight_YYYY-MM-DD_HHmmss_<codec>.<ext>
    public static func defaultURL(codec: Codec, date: Date = Date()) -> URL {
        let fm = FileManager.default
        var base = fm.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        if let override = ProcessInfo.processInfo.environment["FL_RECORD_DIR"] {
            base = URL(fileURLWithPath: override)
        }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        let name = "FlowLight_\(df.string(from: date))_\(codec.rawValue).\(codec.fileExtension)"
        return base.appendingPathComponent("FlowLight").appendingPathComponent(name)
    }

    /// 磁盘守卫：按码率估算还能录多久（秒）。返回 nil 表示不可用。
    public static func remainingSeconds(codec: Codec, bitrateMbps: Int, at url: URL) -> Double? {
        let dir = url.deletingLastPathComponent()
        guard let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let avail = vals.volumeAvailableCapacityForImportantUsage else { return nil }
        let bytesPerSec = codec == .hevc
            ? Double(bitrateMbps) * 1_000_000 / 8
            : 1_900_000_000 / 8
        return Double(avail) / max(1, bytesPerSec)
    }
}

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 回溯录制（OBS Replay Buffer 式）：常驻 HEVC 编码，压缩帧环形缓冲只留最近 N 秒，
/// 热键一键把刚才的片段落盘。原始帧不进内存（1080p NV12 一帧约 3MB，120 秒原始帧上 10GB），
/// 内存占用 = 码率 × 窗口（30Mbps × 120s ≈ 450MB 上限，码率在协调层封顶）。
/// 音频存原始 Float32 环（48k 立体声约 0.37MB/s），保存时才编码 AAC。
public final class ReplayBuffer {

    public struct Config: Sendable, Equatable {
        public var width: Int
        public var height: Int
        public var fps: Double
        public var bitrateMbps: Int
        public var windowSeconds: Double
        public var pixelFormat: PixelFormat

        public init(width: Int, height: Int, fps: Double, bitrateMbps: Int,
                    windowSeconds: Double, pixelFormat: PixelFormat) {
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrateMbps = bitrateMbps
            self.windowSeconds = windowSeconds
            self.pixelFormat = pixelFormat
        }
    }

    public struct Status: Sendable {
        public var isActive: Bool = false
        public var bufferedSeconds: Double = 0
        public var bytes: Int64 = 0
        public var frames: Int = 0
    }

    public struct SavedClip: Sendable {
        public var url: URL
        public var seconds: Double
        public var bytes: Int64
    }

    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "flowlight.replay.save", qos: .utility)
    private var session: VTCompressionSession?
    private var config: Config?
    private var samples: [CMSampleBuffer] = []
    private var sampleBytes: Int64 = 0
    private var audioChunks: [(pts: Double, samples: [Float])] = []
    /// 视频 PTS（秒）↔ host 时刻（秒）锚点：音频只有 hostTime，靠最近一帧视频对齐到同一时间轴。
    private var anchor: (pts: Double, host: Double)?
    private var framesEncoded: UInt64 = 0
    private var audioFormatDesc: CMAudioFormatDescription?

    public init() {}

    // MARK: - 纯逻辑（可测）

    /// 环形裁剪：保留从「不晚于 latest−window 的最后一个关键帧」起的全部帧。
    /// 这样保存时首帧必是关键帧，片段时长 ≥ window（多出不到一个 GOP，约 2 秒）。
    /// 没有这样的关键帧时从第一个关键帧起（缓冲还没攒满）；一个关键帧都没有返回 count（全丢）。
    public static func trimIndex(ptsSeconds: [Double], keyframes: [Bool], window: Double) -> Int {
        guard let latest = ptsSeconds.last else { return 0 }
        let cutoff = latest - window
        var keep = -1
        for i in ptsSeconds.indices where keyframes[i] && ptsSeconds[i] <= cutoff {
            keep = i
        }
        if keep >= 0 { return keep }
        return keyframes.firstIndex(of: true) ?? ptsSeconds.count
    }

    static func isKeyframe(_ sb: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[CFString: Any]], let first = attachments.first else { return true }
        // NotSync 存在且为 true = 非关键帧；缺失 = 关键帧（CoreMedia 约定）
        return (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }

    // MARK: - 配置 / 生命周期

    /// 同格式同码率只改窗口不重建编码器（缓冲不清）；格式变了才重建并清缓冲。
    public func configure(_ cfg: Config) {
        lock.lock()
        if let cur = config, session != nil,
           cur.width == cfg.width, cur.height == cfg.height,
           cur.pixelFormat == cfg.pixelFormat, cur.bitrateMbps == cfg.bitrateMbps,
           abs(cur.fps - cfg.fps) < 0.01 {
            config = cfg
            trimLocked()
            lock.unlock()
            return
        }
        lock.unlock()
        stop()
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(cfg.width), height: Int32(cfg.height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: cfg.pixelFormat.cvPixelFormat,
                kCVPixelBufferWidthKey as String: cfg.width,
                kCVPixelBufferHeightKey as String: cfg.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ] as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let refcon else { return }
                let owner = Unmanaged<ReplayBuffer>.fromOpaque(refcon).takeUnretainedValue()
                owner.encoded(sampleBuffer)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession)
        guard status == noErr, let newSession else {
            NSLog("FlowLight: 回溯编码器创建失败 status=%d", status)
            return
        }
        let isHDR = cfg.pixelFormat == .p010
        let props: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: cfg.bitrateMbps * 1_000_000)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2.0)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: cfg.fps)),
            (kVTCompressionPropertyKey_ProfileLevel,
             isHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ColorPrimaries,
             isHDR ? kCMFormatDescriptionColorPrimaries_ITU_R_2020 : kCMFormatDescriptionColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction,
             isHDR ? kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ : kCMFormatDescriptionTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix,
             isHDR ? kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 : kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in props {
            VTSessionSetProperty(newSession, key: key, value: value)
        }
        VTCompressionSessionPrepareToEncodeFrames(newSession)
        lock.lock()
        session = newSession
        config = cfg
        samples = []
        sampleBytes = 0
        audioChunks = []
        anchor = nil
        framesEncoded = 0
        audioFormatDesc = Self.makeAudioFormatDescription()
        lock.unlock()
        NSLog("FlowLight: 回溯缓冲开启 %dx%d@%.0f %dMbps 窗口 %.0fs",
              cfg.width, cfg.height, cfg.fps, cfg.bitrateMbps, cfg.windowSeconds)
    }

    public func stop() {
        lock.lock()
        let old = session
        session = nil
        config = nil
        samples = []
        sampleBytes = 0
        audioChunks = []
        anchor = nil
        lock.unlock()
        if let old {
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
    }

    /// 只清缓冲不拆编码器（手动换源时旧源画面不该混进新源片段）。
    public func clear() {
        lock.lock()
        samples = []
        sampleBytes = 0
        audioChunks = []
        anchor = nil
        lock.unlock()
    }

    public var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return session != nil
    }

    public func status() -> Status {
        lock.lock(); defer { lock.unlock() }
        var s = Status()
        s.isActive = session != nil
        s.bytes = sampleBytes
        s.frames = samples.count
        if let first = samples.first, let last = samples.last {
            s.bufferedSeconds = max(0, CMTimeGetSeconds(CMTimeSubtract(
                CMSampleBufferGetPresentationTimeStamp(last),
                CMSampleBufferGetPresentationTimeStamp(first))))
        }
        return s
    }

    // MARK: - 喂帧

    public func append(_ packet: FramePacket) {
        if packet.flags.contains(.duplicate) { return }   // 重复帧不编码，保存时 VFR 时间戳自然拉长
        lock.lock()
        let sess = session
        let cfg = config
        if packet.hostTime != 0 {
            anchor = (CMTimeGetSeconds(packet.pts), MonotonicClock.seconds(fromTicks: packet.hostTime))
        }
        lock.unlock()
        guard let sess, let cfg,
              CVPixelBufferGetWidth(packet.buffer) == cfg.width,
              CVPixelBufferGetHeight(packet.buffer) == cfg.height else { return }
        var frameProps: CFDictionary?
        lock.lock()
        let first = framesEncoded == 0
        framesEncoded += 1
        lock.unlock()
        if first {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, cfg.fps.rounded())))
        VTCompressionSessionEncodeFrame(sess, imageBuffer: packet.buffer,
                                        presentationTimeStamp: packet.pts,
                                        duration: duration,
                                        frameProperties: frameProps,
                                        sourceFrameRefcon: nil, infoFlagsOut: nil)
    }

    public func appendAudio(_ samplesIn: [Float], hostTime: UInt64) {
        guard !samplesIn.isEmpty, hostTime != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard session != nil, let anchor, let cfg = config else { return }
        let pts = anchor.pts + (MonotonicClock.seconds(fromTicks: hostTime) - anchor.host)
        audioChunks.append((pts, samplesIn))
        let cutoff = pts - cfg.windowSeconds - 2
        while let first = audioChunks.first, first.pts < cutoff {
            audioChunks.removeFirst()
        }
    }

    private func encoded(_ sb: CMSampleBuffer) {
        lock.lock()
        guard session != nil else { lock.unlock(); return }
        samples.append(sb)
        sampleBytes += Int64(CMSampleBufferGetTotalSampleSize(sb))
        trimLocked()
        lock.unlock()
    }

    private func trimLocked() {
        guard let cfg = config, samples.count > 1 else { return }
        let pts = samples.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
        let keys = samples.map { Self.isKeyframe($0) }
        let idx = Self.trimIndex(ptsSeconds: pts, keyframes: keys, window: cfg.windowSeconds)
        guard idx > 0 else { return }
        for sb in samples[..<idx] {
            sampleBytes -= Int64(CMSampleBufferGetTotalSampleSize(sb))
        }
        samples.removeFirst(idx)
    }

    // MARK: - 保存刚才片段

    public func save(to url: URL, completion: @escaping (Result<SavedClip, FLError>) -> Void) {
        lock.lock()
        let snapshot = samples
        let audio = audioChunks
        let fmtDesc = audioFormatDesc
        lock.unlock()
        // 首帧必须是关键帧（裁剪已保证，这里再兜底）
        guard let start = snapshot.firstIndex(where: { Self.isKeyframe($0) }) else {
            completion(.failure(.recordFailed("回溯缓冲还没有画面，先等几秒再保存")))
            return
        }
        let clip = Array(snapshot[start...])
        let firstPTS = CMSampleBufferGetPresentationTimeStamp(clip[0])
        let lastPTS = CMSampleBufferGetPresentationTimeStamp(clip[clip.count - 1])
        let seconds = CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS))
        guard clip.count >= 2, seconds >= 0.5 else {
            completion(.failure(.recordFailed("回溯缓冲还不到 1 秒，先等几秒再保存")))
            return
        }
        saveQueue.async {
            do {
                let bytes = try Self.writeClip(video: clip, audio: audio,
                                               firstPTS: firstPTS, lastPTS: lastPTS,
                                               audioFormatDesc: fmtDesc, to: url)
                completion(.success(SavedClip(url: url, seconds: seconds, bytes: bytes)))
            } catch let e as FLError {
                completion(.failure(e))
            } catch {
                completion(.failure(.recordFailed(error.localizedDescription)))
            }
        }
    }

    private static func writeClip(video: [CMSampleBuffer],
                                  audio: [(pts: Double, samples: [Float])],
                                  firstPTS: CMTime, lastPTS: CMTime,
                                  audioFormatDesc: CMAudioFormatDescription?,
                                  to url: URL) throws -> Int64 {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".partial")
        try? fm.removeItem(at: tmp)
        let writer = try AVAssetWriter(outputURL: tmp, fileType: .mp4)
        guard let formatHint = CMSampleBufferGetFormatDescription(video[0]) else {
            throw FLError.recordFailed("回溯帧缺格式描述")
        }
        // outputSettings nil = 直通 mux 已编码的 HEVC，不重编码，保存几乎瞬时
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                            sourceFormatHint: formatHint)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw FLError.recordFailed("canAdd(video) = false") }
        writer.add(videoInput)

        let firstSec = CMTimeGetSeconds(firstPTS)
        let lastSec = CMTimeGetSeconds(lastPTS)
        let usableAudio = audio.filter { $0.pts >= firstSec - 0.05 && $0.pts <= lastSec }
        var audioInput: AVAssetWriterInput?
        if !usableAudio.isEmpty, audioFormatDesc != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 320_000,
            ])
            a.expectsMediaDataInRealTime = false
            if writer.canAdd(a) {
                writer.add(a)
                audioInput = a
            }
        }
        guard writer.startWriting() else {
            throw FLError.recordFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        func appendAll(_ input: AVAssetWriterInput, _ buffers: [CMSampleBuffer]) -> Bool {
            for sb in buffers {
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing { return false }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if !input.append(sb) { return false }
            }
            return true
        }

        let rebased = video.compactMap { rebase($0, by: firstPTS) }
        guard rebased.count == video.count, appendAll(videoInput, rebased) else {
            writer.cancelWriting()
            try? fm.removeItem(at: tmp)
            throw FLError.recordFailed(writer.error?.localizedDescription ?? "回溯视频写入失败")
        }
        videoInput.markAsFinished()

        if let audioInput, let audioFormatDesc {
            let buffers = usableAudio.compactMap {
                makeAudioSampleBuffer($0.samples,
                                      pts: CMTime(seconds: max(0, $0.pts - firstSec),
                                                  preferredTimescale: 48000),
                                      format: audioFormatDesc)
            }
            _ = appendAll(audioInput, buffers)   // 音频写失败不毁掉整段视频
            audioInput.markAsFinished()
        }

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            try? fm.removeItem(at: tmp)
            throw FLError.recordFailed(writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)")
        }
        try? fm.removeItem(at: url)
        try fm.moveItem(at: tmp, to: url)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Int64(size)
    }

    /// 复制样本并把 PTS/DTS 整体平移（数据共享不拷贝）。
    private static func rebase(_ sb: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0,
                                                     arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count,
                                                     arrayToFill: &timings, entriesNeededOut: nil) == noErr
        else { return nil }
        for i in timings.indices {
            timings[i].presentationTimeStamp = CMTimeSubtract(timings[i].presentationTimeStamp, offset)
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeSubtract(timings[i].decodeTimeStamp, offset)
            }
        }
        var copy: CMSampleBuffer?
        let st = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                       sampleBuffer: sb,
                                                       sampleTimingEntryCount: count,
                                                       sampleTimingArray: &timings,
                                                       sampleBufferOut: &copy)
        return st == noErr ? copy : nil
    }

    // MARK: - 音频样本（与 Recorder 同规格：交错立体声 Float32 48k）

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

    private static func makeAudioSampleBuffer(_ samples: [Float], pts: CMTime,
                                              format: CMAudioFormatDescription) -> CMSampleBuffer? {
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
                                           formatDescription: format, sampleCount: samples.count / 2,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                           sampleBufferOut: &sb)
        return st == noErr ? sb : nil
    }

    /// 回溯片段默认文件名：~/Movies/FlowLight/FlowLight_YYYY-MM-DD_HHmmss_replay.mp4
    public static func defaultURL(date: Date = Date()) -> URL {
        let base = Recorder.defaultURL(codec: .hevc, date: date)
        let stem = base.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_hevc", with: "_replay")
        return base.deletingLastPathComponent().appendingPathComponent(stem + ".mp4")
    }
}

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 低延迟插帧后端（macOS 26+，≤1080p，NV12，2×/4×）。详细设计 §5.2。
public final class LLFIBackend: InterpolationBackend {
    public let id: BackendID = .llfi
    public var displayName: String { "LLFI \(config?.multiplier ?? 2)×" }

    private var processor: VTFrameProcessor?
    private var config: InterpolationConfig?
    private var pool: CVPixelBufferPool?
    private let queue = DispatchQueue(label: "flowlight.vt.llfi", qos: .userInteractive)
    private let inflightCond = NSCondition()
    private var inFlight = 0
    private var tearingDown = false
    private let maxInFlight = 2

    public init() {}

    public func prepare(_ cfg: InterpolationConfig) throws {
        inflightCond.lock(); tearingDown = false; inFlight = 0; inflightCond.unlock()
        guard cfg.pixelFormat == .nv12 else {
            throw FLError.backendUnsupported(.llfi, "仅支持 NV12")
        }
        guard cfg.width <= 1920, cfg.height <= 1080 else {
            throw FLError.backendUnsupported(.llfi, "仅支持 ≤1080p")
        }
        guard cfg.multiplier == 2 || cfg.multiplier == 4 else {
            throw FLError.backendUnsupported(.llfi, "仅支持 2×/4×")
        }
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else {
            throw FLError.backendUnsupported(.llfi, "isSupported=false")
        }

        // 试跑一帧：startSession 成功 ≠ 能处理（实测 1440p/4K 会在 process 时报 -19730）
        let smoke = CapabilityProbe.probeLLFI(width: cfg.width, height: cfg.height, multiplier: cfg.multiplier, iterations: 1)
        guard smoke.ok else {
            throw FLError.backendUnsupported(.llfi, smoke.error ?? "smoke failed")
        }

        guard let vtCfg = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: cfg.width, frameHeight: cfg.height,
            numberOfInterpolatedFrames: cfg.multiplier == 2 ? 1 : 3) else {
            throw FLError.backendUnsupported(.llfi, "config nil")
        }
        let p: VTFrameProcessor
        do {
            p = try VTProcessorPool.shared.fresh(configuration: vtCfg)
        } catch {
            throw FLError.backendUnsupported(.llfi, "startSession: \(error.localizedDescription)")
        }
        self.processor = p
        self.config = cfg
        makePool(cfg)
    }

    private func makePool(_ cfg: InterpolationConfig) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: PixelFormat.nv12.cvPixelFormat,
            kCVPixelBufferWidthKey as String: cfg.width,
            kCVPixelBufferHeightKey as String: cfg.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var p: CVPixelBufferPool?
        if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &p) == kCVReturnSuccess {
            pool = p
        }
    }

    public func dequeueOutputs(_ count: Int) -> [CVPixelBuffer] {
        guard let pool else { return [] }
        var out: [CVPixelBuffer] = []
        for _ in 0..<count {
            var pb: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb {
                out.append(pb)
            }
        }
        return out
    }

    public func submit(_ req: InterpolationRequest,
                       completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        guard let processor = processor, let cfg = config else {
            completion(.failure(.backendUnsupported(.llfi, "未 prepare")))
            return
        }
        let phases = req.phases
        guard req.outputs.count == phases.count, !phases.isEmpty else {
            completion(.failure(.backendFailed(.llfi, -1, "outputs/phases 不一致")))
            return
        }
        guard let prev = VTFrameProcessorFrame(buffer: req.previous.buffer, presentationTimeStamp: req.previous.pts),
              let cur = VTFrameProcessorFrame(buffer: req.current.buffer, presentationTimeStamp: req.current.pts) else {
            completion(.failure(.backendFailed(.llfi, -2, "frame 构造失败")))
            return
        }
        let delta = CMTimeSubtract(req.current.pts, req.previous.pts)
        var dst: [VTFrameProcessorFrame] = []
        var outPTS: [CMTime] = []
        for (i, phase) in phases.enumerated() {
            let t = CMTimeAdd(req.previous.pts, CMTimeMultiplyByFloat64(delta, multiplier: Double(phase)))
            guard let f = VTFrameProcessorFrame(buffer: req.outputs[i], presentationTimeStamp: t) else {
                completion(.failure(.backendFailed(.llfi, -3, "dest frame 构造失败")))
                return
            }
            dst.append(f)
            outPTS.append(t)
        }
        guard let params = VTLowLatencyFrameInterpolationParameters(
            sourceFrame: cur, previousFrame: prev,
            interpolationPhase: phases, destinationFrames: dst) else {
            completion(.failure(.backendFailed(.llfi, -4, "params nil")))
            return
        }

        // 限制在途请求数：VT 的 completion 会在 vtframeprocessor-queue 上释放它持有的 processor 引用；
        // 若此时 backend 已经放手，VTFrameProcessor 会在这条队列上 dealloc → endSession → dispatch_sync 自身 → SIGTRAP。
        inflightCond.lock()
        if tearingDown || inFlight >= maxInFlight {
            inflightCond.unlock()
            completion(.failure(.backendFailed(.llfi, -5, tearingDown ? "tearing down" : "too many in-flight")))
            return
        }
        inFlight += 1
        inflightCond.unlock()

        queue.async { [self] in
            processor.process(parameters: params) { _, err in
                self.finishInFlight()
                if let err = err as NSError? {
                    completion(.failure(.backendFailed(.llfi, Int32(err.code), err.localizedDescription)))
                    return
                }
                var frames: [FramePacket] = []
                for (i, t) in outPTS.enumerated() {
                    // hostTime 用相位对应的源时刻（呈现延迟读数口径同 MetalFlow）
                    let hostTicks = req.previous.hostTime
                        + UInt64(Double(req.current.hostTime &- req.previous.hostTime) * Double(phases[i]))
                    frames.append(FramePacket(id: 0, pts: t, hostTime: hostTicks,
                                              format: req.current.format, buffer: req.outputs[i],
                                              flags: .interpolated))
                    _ = i
                }
                _ = cfg
                completion(.success(InterpolationResult(frames: frames)))
            }
        }
    }

    private func finishInFlight() {
        inflightCond.lock()
        inFlight = max(0, inFlight - 1)
        inflightCond.broadcast()
        inflightCond.unlock()
    }

    public func teardown() {
        // 先等所有在途请求结束，再 endSession / 释放 processor（否则会在 VT 队列上 dealloc → SIGTRAP）。
        inflightCond.lock()
        tearingDown = true
        let deadline = Date().addingTimeInterval(0.5)
        while inFlight > 0 && Date() < deadline {
            if !inflightCond.wait(until: deadline) { break }
        }
        processor = nil
        config = nil
        pool = nil
        inflightCond.unlock()
        // 不 endSession、不释放：processor 归 VTProcessorPool 所有（见该类注释）
    }
}

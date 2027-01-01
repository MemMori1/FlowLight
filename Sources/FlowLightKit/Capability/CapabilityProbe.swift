import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import Metal
import MetalFX

/// 能力探测（详细设计 §10）：isSupported 只做初筛，**必须试跑一帧**。
public enum CapabilityProbe {

    // MARK: - 公共入口

    public static func run() -> CapabilityReport {
        let gpu = MTLCreateSystemDefaultDevice()?.name ?? "unknown"
        let osBuild = osBuildString()
        var report = CapabilityReport(osBuild: osBuild, gpu: gpu)

        for (w, h) in [(1280, 720), (1920, 1080)] {
            report.llfi["\(w)x\(h)"] = probeLLFI(width: w, height: h, multiplier: 2)
        }
        for (w, h) in [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)] {
            report.opticalFlow["\(w)x\(h)"] = probeOpticalFlow(width: w, height: h)
        }
        for (w, h) in [(1920, 1080), (3840, 2160)] {
            report.frc["\(w)x\(h)"] = probeFRC(width: w, height: h)
        }
        report.metalFXSpatial = probeMetalFXSpatial()
        return report
    }

    // MARK: - LLFI

    public static func probeLLFI(width: Int, height: Int, multiplier: Int, iterations: Int = 3) -> ProbeResult {
        guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: width, frameHeight: height,
            numberOfInterpolatedFrames: multiplier == 2 ? 1 : 3) else {
            return ProbeResult(ok: false, ms: 0, error: "config nil")
        }
        let processor: VTFrameProcessor
        do {
            processor = try VTProcessorPool.shared.fresh(configuration: cfg)
        } catch {
            return ProbeResult(ok: false, ms: 0, error: "startSession: \(error.localizedDescription)")
        }

        let phases: [Float] = multiplier == 2 ? [0.5] : [0.25, 0.5, 0.75]
        guard let s0 = makeBuffer(cfg.sourcePixelBufferAttributes),
              let s1 = makeBuffer(cfg.sourcePixelBufferAttributes) else {
            return ProbeResult(ok: false, ms: 0, error: "source buffer nil")
        }
        var dst: [VTFrameProcessorFrame] = []
        for _ in phases {
            guard let b = makeBuffer(cfg.destinationPixelBufferAttributes) else {
                return ProbeResult(ok: false, ms: 0, error: "dest buffer nil")
            }
            dst.append(VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 2, timescale: 60))!)
        }
        let prev = VTFrameProcessorFrame(buffer: s0, presentationTimeStamp: CMTime(value: 1, timescale: 60))!
        let cur = VTFrameProcessorFrame(buffer: s1, presentationTimeStamp: CMTime(value: 2, timescale: 60))!
        guard let params = VTLowLatencyFrameInterpolationParameters(
            sourceFrame: cur, previousFrame: prev, interpolationPhase: phases, destinationFrames: dst) else {
            return ProbeResult(ok: false, ms: 0, error: "params nil")
        }

        let sem = DispatchSemaphore(value: 0)
        var lastErr: Error?
        func once() {
            processor.process(parameters: params) { _, e in lastErr = e; sem.signal() }
            sem.wait()
        }
        once()                                   // 试跑：这里才会暴露 -19730
        if let e = lastErr {
            return ProbeResult(ok: false, ms: 0, error: "process: \(e.localizedDescription)")
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { once() }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(iterations)
        if let e = lastErr {
            return ProbeResult(ok: false, ms: ms, error: "process: \(e.localizedDescription)")
        }
        return ProbeResult(ok: true, ms: ms, error: nil)
    }

    // MARK: - Optical flow

    public static func probeOpticalFlow(width: Int, height: Int, iterations: Int = 3) -> ProbeResult {
        guard let cfg = VTOpticalFlowConfiguration(frameWidth: width, frameHeight: height,
                                                    qualityPrioritization: .normal,
                                                    revision: .revision1) else {
            return ProbeResult(ok: false, ms: 0, error: "config nil")
        }
        let processor: VTFrameProcessor
        do {
            processor = try VTProcessorPool.shared.fresh(configuration: cfg)
        } catch {
            return ProbeResult(ok: false, ms: 0, error: "startSession: \(error.localizedDescription)")
        }

        guard let s0 = makeBuffer(cfg.sourcePixelBufferAttributes),
              let s1 = makeBuffer(cfg.sourcePixelBufferAttributes),
              let fw = makeBuffer(cfg.destinationPixelBufferAttributes),
              let bw = makeBuffer(cfg.destinationPixelBufferAttributes),
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: fw, backwardFlow: bw),
              let params = VTOpticalFlowParameters(
                  sourceFrame: VTFrameProcessorFrame(buffer: s0, presentationTimeStamp: CMTime(value: 1, timescale: 30))!,
                  nextFrame: VTFrameProcessorFrame(buffer: s1, presentationTimeStamp: CMTime(value: 2, timescale: 30))!,
                  submissionMode: .sequential,
                  destinationOpticalFlow: flow) else {
            return ProbeResult(ok: false, ms: 0, error: "params nil")
        }

        let sem = DispatchSemaphore(value: 0)
        var lastErr: Error?
        func once() {
            processor.process(parameters: params) { _, e in lastErr = e; sem.signal() }
            sem.wait()
        }
        once()
        if let e = lastErr { return ProbeResult(ok: false, ms: 0, error: e.localizedDescription) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { once() }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(iterations)
        return ProbeResult(ok: true, ms: ms, error: nil)
    }

    // MARK: - FRC（质量优先）

    public static func probeFRC(width: Int, height: Int, iterations: Int = 2) -> ProbeResult {
        guard let cfg = VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height,
                                                            usePrecomputedFlow: false,
                                                            qualityPrioritization: .normal,
                                                            revision: .revision1) else {
            return ProbeResult(ok: false, ms: 0, error: "config nil")
        }
        let processor: VTFrameProcessor
        do {
            processor = try VTProcessorPool.shared.fresh(configuration: cfg)
        } catch {
            return ProbeResult(ok: false, ms: 0, error: "startSession: \(error.localizedDescription)")
        }

        guard let s0 = makeBuffer(cfg.sourcePixelBufferAttributes),
              let s1 = makeBuffer(cfg.sourcePixelBufferAttributes),
              let d0 = makeBuffer(cfg.destinationPixelBufferAttributes) else {
            return ProbeResult(ok: false, ms: 0, error: "buffer nil")
        }
        let f0 = VTFrameProcessorFrame(buffer: s0, presentationTimeStamp: CMTime(value: 1, timescale: 30))!
        let f1 = VTFrameProcessorFrame(buffer: s1, presentationTimeStamp: CMTime(value: 2, timescale: 30))!
        let df = VTFrameProcessorFrame(buffer: d0, presentationTimeStamp: CMTime(value: 3, timescale: 60))!
        guard let params = VTFrameRateConversionParameters(
            sourceFrame: f0, nextFrame: f1, opticalFlow: nil,
            interpolationPhase: [0.5], submissionMode: .sequential,
            destinationFrames: [df]) else {
            return ProbeResult(ok: false, ms: 0, error: "params nil")
        }
        let sem = DispatchSemaphore(value: 0)
        var lastErr: Error?
        func once() {
            processor.process(parameters: params) { _, e in lastErr = e; sem.signal() }
            sem.wait()
        }
        once()
        if let e = lastErr { return ProbeResult(ok: false, ms: 0, error: e.localizedDescription) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { once() }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(iterations)
        return ProbeResult(ok: true, ms: ms, error: nil)
    }

    // MARK: - MetalFX

    public static func probeMetalFXSpatial() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = 1920; d.inputHeight = 1080
        d.outputWidth = 3840; d.outputHeight = 2160
        d.colorTextureFormat = .bgra8Unorm
        d.outputTextureFormat = .bgra8Unorm
        d.colorProcessingMode = .perceptual
        return d.makeSpatialScaler(device: dev) != nil
    }

    // MARK: - Helpers

    /// 从 VT 的 pixelBufferAttributes 建 CVPixelBuffer（PixelFormatType 可能是 UInt32 或 [NSNumber]）。
    static func makeBuffer(_ attrs: [String: Any]) -> CVPixelBuffer? {
        let w = attrs["Width"] as? Int ?? 0
        let h = attrs["Height"] as? Int ?? 0
        var f: UInt32 = 0
        if let x = attrs["PixelFormatType"] as? UInt32 { f = x }
        else if let arr = attrs["PixelFormatType"] as? [NSNumber], let first = arr.first { f = first.uint32Value }
        var pb: CVPixelBuffer?
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, f, attrs as CFDictionary, &pb)
        return rc == kCVReturnSuccess ? pb : nil
    }

    public static func gpuName() -> String {
        MTLCreateSystemDefaultDevice()?.name ?? "unknown"
    }

    static func osBuildString() -> String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &buf, &size, nil, 0)
        let build = String(cString: buf)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion) (\(build))"
    }
}

import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// CVMetalTexture 与其 texture cache 的保活盒。
/// 2027-01-02 19:17 崩溃实锤：管线重建（帧率重规划）时旧 backend 被释放、
/// textureCache 先死，在途 warp 命令完成回调再释放 alive 纹理数组 →
/// CVMetalTextureCache::bufferBackingNotInUse 向已释放的 cache 追加 → SIGSEGV。
/// 本盒把纹理与 cache 绑在一起，deinit 先清纹理（此时 cache 仍被 self 持有），
/// 保证纹理 finalize 时 cache 一定活着。异步完成回调只捕获本盒即可。
public final class CVTextureAliveBox {
    public var textures: [CVMetalTexture] = []
    private let cache: CVMetalTextureCache?
    public init(cache: CVMetalTextureCache?) { self.cache = cache }
    deinit { textures.removeAll() }
}

/// P2：VTOpticalFlow（1080p 光流）+ 自研 Metal warp_blend（4K 合成）。
/// 实测：光流 1080p ≈12.5ms / 4K ≈37.4ms；warp 4K ≈1.1ms/相位。
public final class MetalFlowBackend: InterpolationBackend {
    public let id: BackendID = .metalFlow
    public var displayName: String { "MetalFlow \(config?.multiplier ?? 2)×" }

    // 可调参数（详细设计 §5.3）
    public var sigma: Float = 4.0
    public var maxFlow: Float = 128
    public var confMin: Float = 0.02
    /// flow 细化搜索半径（px）；0 = 关闭（默认）。实测开启后遮挡 PSNR 提升有限、代价大，见 shader 注释。
    public var refineRange: Int = 0

    private var config: InterpolationConfig?
    private var device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var warpPipeline: MTLComputePipelineState?
    private var refinePipeline: MTLComputePipelineState?
    private var p010Pipeline: MTLComputePipelineState?
    private var warp10Pipeline: MTLComputePipelineState?
    private var is10Bit = false
    private var rgbaPipeline: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?

    private var flowProcessor: VTFrameProcessor?
    private var flowDestAttrs: [String: Any] = [:]
    private var flowW = 0
    private var flowH = 0
    private var flowInputW = 0
    private var flowInputH = 0
    // warp 输出尺寸：源超过 2560×1440 时封顶（窗口/屏幕源常是 3200×1800~4K，
    // 全分辨率 warp 3 相位 ~19ms + 光流 13ms 必然超 33ms 预算持续丢帧）。
    // warp 着色器按归一化 uv 采样源、scale=输出/flow，天然支持输出≠源尺寸；
    // 预览按 drawable fit 放大。代价：插帧帧比源帧略软（源帧仍原生分辨率）。
    private var outW = 0
    private var outH = 0
    public static func cappedOutputSize(width: Int, height: Int,
                                        maxWidth: Int = 2560, maxHeight: Int = 1440) -> (Int, Int) {
        guard width > maxWidth || height > maxHeight else { return (width, height) }
        let s = min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
        return (max(2, Int((Double(width) * s).rounded()) & ~1),
                max(2, Int((Double(height) * s).rounded()) & ~1))
    }
    private var rgbaPool: CVPixelBufferPool?
    // 上一帧的 RGBAh 转换缓存：顺序提交时 prev 就是上次的 cur，省一次全幅转换
    private let cacheLock = NSLock()
    private var cachedRGBA: CVPixelBuffer?
    private var cachedBufferID: ObjectIdentifier?
    private var cachedPTS: CMTime = .invalid
    // 分段耗时（FL_PERF_LOG=1 时每 120 次打一行）
    private var perfCount = 0
    private var perfConvertMs = 0.0, perfFlowMs = 0.0, perfWarpMs = 0.0
    private var outPool: CVPixelBufferPool?
    private let inflightCond = NSCondition()
    private var inFlight = 0
    private var tearingDown = false
    /// 管线代次：teardown/prepare 各 +1。旧代次的在途请求在阶段边界
    /// 自行失败退出，不混入新管线的 config/cache（重建竞态防护）。
    private var generation = 0

    private func isCurrent(_ gen: Int) -> Bool {
        inflightCond.lock(); defer { inflightCond.unlock() }
        return gen == generation && !tearingDown
    }

    public init() {}

    // MARK: - prepare

    public func prepare(_ cfg: InterpolationConfig) throws {
        // 重用同一实例 prepare 时先等在途请求收尾（上限 0.5s）；
        // 旧版直接 inFlight=0 清零，teardown 的等待被绕过、旧请求与新管线竞态。
        // 超时也不崩：旧请求的纹理由 CVTextureAliveBox 保活、代次守卫让其退出。
        inflightCond.lock()
        tearingDown = true
        generation += 1
        let prepDeadline = Date().addingTimeInterval(0.5)
        while inFlight > 0 && Date() < prepDeadline {
            if !inflightCond.wait(until: prepDeadline) { break }
        }
        tearingDown = false
        inflightCond.unlock()
        guard cfg.pixelFormat == .nv12 || cfg.pixelFormat == .p010 else {
            throw FLError.backendUnsupported(.metalFlow, "仅支持 NV12 / P010 输入")
        }
        is10Bit = (cfg.pixelFormat == .p010)
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            throw FLError.backendUnsupported(.metalFlow, "no metal device")
        }
        do {
            let lib = try dev.makeLibrary(source: metalFlowShaderSource, options: nil)
            guard let wf = lib.makeFunction(name: "warp_blend"),
                  let rf = lib.makeFunction(name: "nv12_to_rgba_half"),
                  let ff = lib.makeFunction(name: "flow_refine"),
                  let p10 = lib.makeFunction(name: "p010_to_rgba_half"),
                  let w10 = lib.makeFunction(name: "warp_blend_p010") else {
                throw FLError.backendUnsupported(.metalFlow, "shader function missing")
            }
            warpPipeline = try dev.makeComputePipelineState(function: wf)
            rgbaPipeline = try dev.makeComputePipelineState(function: rf)
            refinePipeline = try dev.makeComputePipelineState(function: ff)
            p010Pipeline = try dev.makeComputePipelineState(function: p10)
            warp10Pipeline = try dev.makeComputePipelineState(function: w10)
        } catch {
            throw FLError.backendUnsupported(.metalFlow, "shader: \(error.localizedDescription)")
        }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        textureCache = cache

        // 光流输入尺寸：SDR ≤1080p 用源尺寸、更大缩到 ≤1920×1080；
        // 上限 640×360（2027-01-01 实测：960 光流在 app 内与预览/WindowServer 争资源 p50 冲到 22ms 持续丢帧，640 p50 ~13-17ms 丢 0；SDR 同理） —— 1080p 光流本身 ~12ms，再叠预览的 rgba16Float 链路
        // 在 app 里 p50 冲到 ~30ms 被 watchdog 降级；960×540 光流网格 120×68，quality10 PSNR 不降反升（56.5/52.4 dB），
        // warp 质量靠 v4 候选搜索补（quality10 PSNR 复测见 HANDOFF）。
        // FL_FLOW_MAX_W 可覆盖上限（实验用）。
        let envMaxW = ProcessInfo.processInfo.environment["FL_FLOW_MAX_W"].flatMap { Int($0) }
        let maxFlowW = envMaxW ?? 640
        let maxFlowH = maxFlowW * 9 / 16
        if cfg.width <= maxFlowW && cfg.height <= maxFlowH {
            flowInputW = cfg.width; flowInputH = cfg.height
        } else {
            let s = min(Double(maxFlowW) / Double(cfg.width), Double(maxFlowH) / Double(cfg.height))
            flowInputW = max(2, Int((Double(cfg.width) * s).rounded()) & ~1)
            flowInputH = max(2, Int((Double(cfg.height) * s).rounded()) & ~1)
        }

        guard let fcfg = VTOpticalFlowConfiguration(frameWidth: flowInputW, frameHeight: flowInputH,
                                                     qualityPrioritization: .normal, revision: .revision1) else {
            throw FLError.backendUnsupported(.metalFlow, "flow config nil")
        }
        let attrs = fcfg.destinationPixelBufferAttributes
        flowW = attrs["Width"] as? Int ?? 0
        flowH = attrs["Height"] as? Int ?? 0
        guard flowW > 0, flowH > 0 else {
            throw FLError.backendUnsupported(.metalFlow, "flow dims unknown")
        }
        let p: VTFrameProcessor
        do {
            p = try VTProcessorPool.shared.fresh(configuration: fcfg)
        } catch {
            throw FLError.backendUnsupported(.metalFlow, "flow session: \(error.localizedDescription)")
        }
        flowProcessor = p
        flowDestAttrs = attrs
        rgbaPool = Self.makePool(pixelFormat: kCVPixelFormatType_64RGBAHalf, width: flowInputW, height: flowInputH)
        (outW, outH) = Self.cappedOutputSize(width: cfg.width, height: cfg.height)
        if outW != cfg.width || outH != cfg.height {
            NSLog("FlowLight: MetalFlow warp 输出封顶 %dx%d → %dx%d（大源预算保护）",
                  cfg.width, cfg.height, outW, outH)
        }
        outPool = Self.makePool(pixelFormat: is10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
                                width: outW, height: outH)

        device = dev
        queue = q
        config = cfg
        // 注意：不要在这里做「空光流预热」。实测 VTOpticalFlow 带时序状态，
        // 先用垃圾/零帧预热会让后续真实帧对的光流算错（fwd 从 1.0 变成 1.6，PSNR 55→39 dB）。
    }


    private func finishInFlight() {
        inflightCond.lock()
        inFlight = max(0, inFlight - 1)
        inflightCond.broadcast()
        inflightCond.unlock()
    }

    public func teardown() {
        inflightCond.lock()
        tearingDown = true
        generation += 1
        let deadline = Date().addingTimeInterval(0.5)
        while inFlight > 0 && Date() < deadline {
            if !inflightCond.wait(until: deadline) { break }
        }
        flowProcessor = nil
        config = nil
        cacheLock.lock(); cachedRGBA = nil; cachedBufferID = nil; cacheLock.unlock()
        rgbaPool = nil
        outPool = nil
        inflightCond.unlock()
        // 不 endSession、不释放：processor 归 VTProcessorPool 所有
        // 关键：VT 的内部 block 可能仍持有 processor，并在 vtframeprocessor-queue 上释放它；
        // 若那是最后一个引用 → dealloc → endSession → dispatch_sync 自身 → SIGTRAP。
        // 这里交给 retainer 永久保留（不再释放）。
    }

    // MARK: - outputs

    public func dequeueOutputs(_ count: Int) -> [CVPixelBuffer] {
        guard let pool = outPool else { return [] }
        var out: [CVPixelBuffer] = []
        for _ in 0..<count {
            var pb: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb {
                out.append(pb)
            }
        }
        return out
    }

    // MARK: - submit

    /// 调试：抓一帧光流到 CPU（质量诊断用，默认关）。
    public var debugDumpFlow = false
    public private(set) var lastFlow: (w: Int, h: Int, fwd: [Float], bwd: [Float])?

    public func submit(_ request: InterpolationRequest,
                       completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        guard let config, let queue, let flowProcessor,
              let warpPipeline, let rgbaPipeline, let rgbaPool else {
            completion(.failure(.backendUnsupported(.metalFlow, "未 prepare")))
            return
        }
        guard request.outputs.count == request.phases.count, !request.phases.isEmpty else {
            completion(.failure(.backendFailed(.metalFlow, -1, "outputs/phases 不一致")))
            return
        }
        // 在途计数覆盖 submit→最终 completion 全程（旧版 convert 完成才 +1、
        // warp 开始前就 -1，teardown 等不到 convert/warp 在途 → 重建释放 cache 崩溃）。
        inflightCond.lock()
        if tearingDown {
            inflightCond.unlock()
            completion(.failure(.backendFailed(.metalFlow, -9, "tearing down")))
            return
        }
        inFlight += 1
        let gen = generation
        inflightCond.unlock()
        let doneLock = NSLock()
        var doneCalled = false
        let done: (Result<InterpolationResult, FLError>) -> Void = { [weak self] result in
            doneLock.lock()
            if doneCalled { doneLock.unlock(); return }
            doneCalled = true
            doneLock.unlock()
            self?.finishInFlight()
            completion(result)
        }
        if request.blendOnly {
            // 切镜/积压混合（SVP Blend adjacent）：跳过 RGBA 转换与
            // VTOpticalFlow（省大头算力），着色器 blendOnly 分支同点
            // mix(F0,F1,t)；fwd/bwd 传空 flow 缓冲占位（着色器早期
            // 返回不采样）。inFlight/teardown 语义与正常路径一致：
            // teardown 会等本请求完成（上限 0.5s），completion 必回调。
            guard let fwd = Self.makeBuffer(flowDestAttrs),
                  let bwd = Self.makeBuffer(flowDestAttrs) else {
                done(.failure(.backendFailed(.metalFlow, -5, "blend flow buffer nil")))
                return
            }
            warp(request: request, fwd: fwd, bwd: bwd, warpPipeline: warpPipeline) { result in
                done(result)
            }
            return
        }
        let tSubmit = MonotonicClock.now()
        cacheLock.lock()
        let hitCache = cachedBufferID == ObjectIdentifier(request.previous.buffer)
            && CMTimeCompare(cachedPTS, request.previous.pts) == 0
        let cachedPrev = hitCache ? cachedRGBA : nil
        cacheLock.unlock()
        guard let rgbaCur = Self.makeBuffer(rgbaPool),
              let rgbaPrev = cachedPrev ?? Self.makeBuffer(rgbaPool) else {
            done(.failure(.backendFailed(.metalFlow, -2, "rgba buffer nil")))
            return
        }

        // 1) NV12 → RGBAh（可能缩放到 flow 输入尺寸）
        guard let cb = queue.makeCommandBuffer() else {
            done(.failure(.backendFailed(.metalFlow, -3, "command buffer nil"))); return
        }
        var alive: [CVMetalTexture] = []
        let aliveBox = CVTextureAliveBox(cache: textureCache)
        if is10Bit {
            guard let prevSrc = p010Textures(request.previous.buffer, config.width, config.height, &alive),
                  let curSrc = p010Textures(request.current.buffer, config.width, config.height, &alive),
                  let p010Pipeline else {
                done(.failure(.backendFailed(.metalFlow, -4, "p010 texture nil"))); return
            }
            if cachedPrev == nil { encodeRGBA(src: prevSrc, dst: rgbaPrev, pipeline: p010Pipeline, cb: cb, alive: &alive) }
            encodeRGBA(src: curSrc, dst: rgbaCur, pipeline: p010Pipeline, cb: cb, alive: &alive)
        } else {
            guard let prevSrc = nv12Textures(request.previous.buffer, config.width, config.height, &alive),
                  let curSrc = nv12Textures(request.current.buffer, config.width, config.height, &alive) else {
                done(.failure(.backendFailed(.metalFlow, -4, "nv12 texture nil"))); return
            }
            if cachedPrev == nil { encodeRGBA(src: prevSrc, dst: rgbaPrev, pipeline: rgbaPipeline, cb: cb, alive: &alive) }
            encodeRGBA(src: curSrc, dst: rgbaCur, pipeline: rgbaPipeline, cb: cb, alive: &alive)
        }
        // convert 异步完成后再提交光流：不在采集线程 waitUntilCompleted 同步等 GPU，
        // 省唤醒延迟且采集线程立即返回（在途把关由调度器 pendingRequests 负责）。
        aliveBox.textures = alive
        cb.addCompletedHandler { [self, aliveBox] _ in
        _ = aliveBox
        guard isCurrent(gen) else {
            done(.failure(.backendFailed(.metalFlow, -9, "tearing down")))
            return
        }
        let convertMs = (MonotonicClock.now() - tSubmit) * 1000
        cacheLock.lock()
        cachedRGBA = rgbaCur
        cachedBufferID = ObjectIdentifier(request.current.buffer)
        cachedPTS = request.current.pts
        cacheLock.unlock()

        // 2) VTOpticalFlow
        guard let fwd = Self.makeBuffer(flowDestAttrs), let bwd = Self.makeBuffer(flowDestAttrs),
              let pf = VTFrameProcessorFrame(buffer: rgbaPrev, presentationTimeStamp: request.previous.pts),
              let cf = VTFrameProcessorFrame(buffer: rgbaCur, presentationTimeStamp: request.current.pts),
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: fwd, backwardFlow: bwd),
              let params = VTOpticalFlowParameters(sourceFrame: pf, nextFrame: cf,
                                                    submissionMode: .sequential,
                                                    destinationOpticalFlow: flow) else {
            done(.failure(.backendFailed(.metalFlow, -5, "flow params nil"))); return
        }

        let tFlow = MonotonicClock.now()
        flowProcessor.process(parameters: params) { [weak self] _, err in
            // 弱引用已释放也必须回调失败：丢回调会让调度器 pending 永不清空、
            // 此后每一对都跳过插帧（调度器另有过期回收兜底）。
            guard let self else {
                done(.failure(.backendFailed(.metalFlow, -13, "backend released")))
                return
            }
            let flowMs = (MonotonicClock.now() - tFlow) * 1000
            guard self.isCurrent(gen) else {
                done(.failure(.backendFailed(.metalFlow, -9, "tearing down")))
                return
            }
            if let err = err as NSError? {
                done(.failure(.backendFailed(.metalFlow, Int32(err.code), err.localizedDescription)))
                return
            }
            if self.debugDumpFlow { self.dumpFlow(fwd: fwd, bwd: bwd) }
            let tWarp = MonotonicClock.now()
            self.warp(request: request, fwd: fwd, bwd: bwd, warpPipeline: warpPipeline) { result in
                if ProcessInfo.processInfo.environment["FL_PERF_LOG"] == "1" {
                    self.cacheLock.lock()
                    self.perfCount += 1
                    self.perfConvertMs += convertMs; self.perfFlowMs += flowMs
                    self.perfWarpMs += (MonotonicClock.now() - tWarp) * 1000
                    if self.perfCount >= 30 {
                        let n = Double(self.perfCount)
                        NSLog("FlowLight perf MetalFlow avg convert %.1fms flow %.1fms warp %.1fms (flowIn %dx%d out %dx%d)",
                              self.perfConvertMs / n, self.perfFlowMs / n, self.perfWarpMs / n,
                              self.flowInputW, self.flowInputH, self.outW, self.outH)
                        self.perfCount = 0; self.perfConvertMs = 0; self.perfFlowMs = 0; self.perfWarpMs = 0
                    }
                    self.cacheLock.unlock()
                }
                done(result)
            }
        }
        }
        cb.commit()
    }

    // MARK: - warp

    private func warp(request: InterpolationRequest, fwd: CVPixelBuffer, bwd: CVPixelBuffer,
                      warpPipeline: MTLComputePipelineState,
                      completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        guard let config, let queue, let device else {
            completion(.failure(.backendFailed(.metalFlow, -6, "state lost"))); return
        }
        guard let cb = queue.makeCommandBuffer() else {
            completion(.failure(.backendFailed(.metalFlow, -7, "cb nil"))); return
        }
        var alive: [CVMetalTexture] = []
        let aliveBox = CVTextureAliveBox(cache: textureCache)
        // ★ 10-bit（P010）输入必须用 r16Unorm / rg16Unorm 的平面纹理：
        //   之前这里无条件用 nv12Textures（8-bit r8Unorm）→ 值域 0..255 被 ×1023 → 10-bit 输出全是垃圾
        //   （PSNR 13 dB，2027-01-01 P1-1 修）
        let prevSrc = is10Bit ? p010Textures(request.previous.buffer, config.width, config.height, &alive)
                              : nv12Textures(request.previous.buffer, config.width, config.height, &alive)
        let curSrc = is10Bit ? p010Textures(request.current.buffer, config.width, config.height, &alive)
                             : nv12Textures(request.current.buffer, config.width, config.height, &alive)
        guard let prev = prevSrc, let cur = curSrc,
              let fwdT = texture(fwd, format: .rg16Float, width: flowW, height: flowH, alive: &alive),
              let bwdT = texture(bwd, format: .rg16Float, width: flowW, height: flowH, alive: &alive) else {
            completion(.failure(.backendFailed(.metalFlow, -8, "texture nil"))); return
        }

        // flow 位移换算到输出像素（输出封顶时小于源像素位移）
        let scaleX = Float(outW) / Float(max(1, flowW))
        let scaleY = Float(outH) / Float(max(1, flowH))

        aliveBox.textures = alive
        if is10Bit { warp10(request: request, fwd: fwd, bwd: bwd, prev: prev, cur: cur, fwdT: fwdT, bwdT: bwdT,
                            scaleX: scaleX, scaleY: scaleY, queue: queue, device: device, aliveBox: aliveBox, completion: completion); return }

        // P0 #1：全分辨率 flow 细化（只对不一致像素做局部搜索）
        var fwdUse = fwdT
        var bwdUse = bwdT
        if refineRange > 0, let refinePipeline,
           let fwdRef = makeFlowTexture(width: config.width, height: config.height, device: device),
           let bwdRef = makeFlowTexture(width: config.width, height: config.height, device: device),
           let rcb = queue.makeCommandBuffer() {
            for (low, srcY, dstY, other, out) in [(fwdT, prev.y, cur.y, bwdT, fwdRef), (bwdT, cur.y, prev.y, fwdT, bwdRef)] {
                guard let enc = rcb.makeComputeCommandEncoder() else { continue }
                enc.setComputePipelineState(refinePipeline)
                enc.setTexture(low, index: 0)
                enc.setTexture(srcY, index: 1)
                enc.setTexture(dstY, index: 2)
                enc.setTexture(other, index: 3)
                enc.setTexture(out, index: 4)
                var sx = scaleX, sy = scaleY, mf = maxFlow
                var range: Int32 = Int32(refineRange)
                enc.setBytes(&sx, length: 4, index: 0)
                enc.setBytes(&sy, length: 4, index: 1)
                enc.setBytes(&mf, length: 4, index: 2)
                enc.setBytes(&range, length: 4, index: 3)
                enc.dispatchThreads(MTLSize(width: config.width, height: config.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                enc.endEncoding()
            }
            rcb.commit()
            rcb.waitUntilCompleted()
            fwdUse = fwdRef
            bwdUse = bwdRef
        }
        for (i, phase) in request.phases.enumerated() {
            guard let outTex = outputTexture(request.outputs[i], width: outW, height: outH, device: device),
                  let enc = cb.makeComputeCommandEncoder() else { continue }
            enc.setComputePipelineState(warpPipeline)
            enc.setTexture(prev.y, index: 0)
            enc.setTexture(prev.uv, index: 1)
            enc.setTexture(cur.y, index: 2)
            enc.setTexture(cur.uv, index: 3)
            enc.setTexture(fwdUse, index: 4)
            enc.setTexture(bwdUse, index: 5)
            enc.setTexture(outTex, index: 6)
            var t = phase
            var sx = scaleX, sy = scaleY, sg = sigma, mf = maxFlow, cm = confMin
            enc.setBytes(&t, length: MemoryLayout<Float>.size, index: 0)
            enc.setBytes(&sx, length: 4, index: 1)
            enc.setBytes(&sy, length: 4, index: 2)
            enc.setBytes(&sg, length: 4, index: 3)
            enc.setBytes(&mf, length: 4, index: 4)
            enc.setBytes(&cm, length: 4, index: 5)
            var bo: Float = request.blendOnly ? 1 : 0
            enc.setBytes(&bo, length: 4, index: 6)
            enc.dispatchThreads(MTLSize(width: outW, height: outH, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            enc.endEncoding()
            _ = i
        }
        // 异步完成回调代替 waitUntilCompleted：帧就绪时刻不变，省 VT 回调线程同步唤醒
        let ow = outW, oh = outH
        cb.addCompletedHandler { [aliveBox] _ in
            _ = aliveBox
            let outFormat = VideoFormat(width: ow, height: oh,
                                        nominalFPS: request.current.format.nominalFPS,
                                        pixelFormat: .bgra8, color: request.current.format.color)
            let delta = CMTimeSubtract(request.current.pts, request.previous.pts)
            var frames: [FramePacket] = []
            for (i, phase) in request.phases.enumerated() {
                let t = CMTimeAdd(request.previous.pts,
                                  CMTimeMultiplyByFloat64(delta, multiplier: Double(phase)))
                // hostTime 用相位对应的源时刻而非完成时刻：呈现延迟读数
                // = 目标呈现 − hostTime，应等于计划延迟而非恒≈0。
                let hostTicks = request.previous.hostTime
                    + UInt64(Double(request.current.hostTime &- request.previous.hostTime) * Double(phase))
                frames.append(FramePacket(id: 0, pts: t, hostTime: hostTicks,
                                          format: outFormat, buffer: request.outputs[i], flags: .interpolated))
            }
            completion(.success(InterpolationResult(frames: frames)))
        }
        cb.commit()
    }

    private func dumpFlow(fwd: CVPixelBuffer, bwd: CVPixelBuffer) {
        func read(_ pb: CVPixelBuffer) -> [Float] {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            let stride = CVPixelBufferGetBytesPerRow(pb)
            var out = [Float](repeating: 0, count: flowW * flowH * 2)
            for y in 0..<flowH {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
                for x in 0..<flowW {
                    out[(y * flowW + x) * 2] = Float(row[x * 2])
                    out[(y * flowW + x) * 2 + 1] = Float(row[x * 2 + 1])
                }
            }
            return out
        }
        lastFlow = (flowW, flowH, read(fwd), read(bwd))
    }

    // MARK: - helpers


    // MARK: - 10-bit（P010）

    private func p010Textures(_ pb: CVPixelBuffer, _ w: Int, _ h: Int,
                              _ alive: inout [CVMetalTexture]) -> (y: MTLTexture, uv: MTLTexture)? {
        guard let cache = textureCache else { return nil }
        var yRef: CVMetalTexture?
        var uvRef: CVMetalTexture?
        let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r16Unorm, w, h, 0, &yRef)
        let r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .rg16Unorm, w / 2, h / 2, 1, &uvRef)
        guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
              let yr = yRef, let ur = uvRef,
              let y = CVMetalTextureGetTexture(yr), let uv = CVMetalTextureGetTexture(ur) else { return nil }
        alive.append(yr); alive.append(ur)
        return (y, uv)
    }

    private func warp10(request: InterpolationRequest, fwd: CVPixelBuffer, bwd: CVPixelBuffer,
                        prev: (y: MTLTexture, uv: MTLTexture), cur: (y: MTLTexture, uv: MTLTexture),
                        fwdT: MTLTexture, bwdT: MTLTexture,
                        scaleX: Float, scaleY: Float, queue: MTLCommandQueue, device: MTLDevice,
                        aliveBox: CVTextureAliveBox,
                        completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        guard let config, let warp10Pipeline else {
            completion(.failure(.backendFailed(.metalFlow, -11, "warp10 state"))); return
        }
        guard let cb = queue.makeCommandBuffer() else {
            completion(.failure(.backendFailed(.metalFlow, -12, "cb nil"))); return
        }
        for (i, phase) in request.phases.enumerated() {
            guard let outTex = request.outputs[i].iosurfaceTextures(width: outW, height: outH, device: device),
                  let enc = cb.makeComputeCommandEncoder() else { continue }
            enc.setComputePipelineState(warp10Pipeline)
            enc.setTexture(prev.y, index: 0)
            enc.setTexture(prev.uv, index: 1)
            enc.setTexture(cur.y, index: 2)
            enc.setTexture(cur.uv, index: 3)
            enc.setTexture(fwdT, index: 4)
            enc.setTexture(bwdT, index: 5)
            enc.setTexture(outTex.y, index: 6)
            enc.setTexture(outTex.uv, index: 7)
            var t = phase
            var sx = scaleX, sy = scaleY, sg = sigma, mf = maxFlow, cm = confMin
            enc.setBytes(&t, length: 4, index: 0)
            enc.setBytes(&sx, length: 4, index: 1)
            enc.setBytes(&sy, length: 4, index: 2)
            enc.setBytes(&sg, length: 4, index: 3)
            enc.setBytes(&mf, length: 4, index: 4)
            enc.setBytes(&cm, length: 4, index: 5)
            var bo: Float = request.blendOnly ? 1 : 0
            enc.setBytes(&bo, length: 4, index: 6)
            enc.dispatchThreads(MTLSize(width: outW / 2, height: outH / 2, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            enc.endEncoding()
            _ = i
        }
        let ow = outW, oh = outH
        cb.addCompletedHandler { [aliveBox] _ in
            _ = aliveBox
            let outFormat = VideoFormat(width: ow, height: oh,
                                        nominalFPS: request.current.format.nominalFPS,
                                        pixelFormat: .p010, color: request.current.format.color)
            let delta = CMTimeSubtract(request.current.pts, request.previous.pts)
            var frames: [FramePacket] = []
            for (i, phase) in request.phases.enumerated() {
                let t = CMTimeAdd(request.previous.pts, CMTimeMultiplyByFloat64(delta, multiplier: Double(phase)))
                // hostTime 用相位对应的源时刻而非完成时刻：呈现延迟读数
                // = 目标呈现 − hostTime，应等于计划延迟而非恒≈0。
                let hostTicks = request.previous.hostTime
                    + UInt64(Double(request.current.hostTime &- request.previous.hostTime) * Double(phase))
                frames.append(FramePacket(id: 0, pts: t, hostTime: hostTicks,
                                          format: outFormat, buffer: request.outputs[i], flags: .interpolated))
            }
            completion(.success(InterpolationResult(frames: frames)))
        }
        cb.commit()
    }

    private func nv12Textures(_ pb: CVPixelBuffer, _ w: Int, _ h: Int,
                              _ alive: inout [CVMetalTexture]) -> (y: MTLTexture, uv: MTLTexture)? {
        guard let cache = textureCache else { return nil }
        var yRef: CVMetalTexture?
        var uvRef: CVMetalTexture?
        let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, w, h, 0, &yRef)
        let r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, w / 2, h / 2, 1, &uvRef)
        guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
              let yr = yRef, let ur = uvRef,
              let y = CVMetalTextureGetTexture(yr), let uv = CVMetalTextureGetTexture(ur) else { return nil }
        alive.append(yr); alive.append(ur)
        return (y, uv)
    }

    private func texture(_ pb: CVPixelBuffer, format: MTLPixelFormat, width: Int, height: Int,
                         alive: inout [CVMetalTexture]) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        var ref: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, format, width, height, 0, &ref)
        guard rc == kCVReturnSuccess, let r = ref, let t = CVMetalTextureGetTexture(r) else { return nil }
        alive.append(r)
        return t
    }

    private func outputTexture(_ pb: CVPixelBuffer, width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        return device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
    }

    private func encodeRGBA(src: (y: MTLTexture, uv: MTLTexture), dst: CVPixelBuffer,
                            pipeline: MTLComputePipelineState, cb: MTLCommandBuffer,
                            alive: inout [CVMetalTexture]) {
        guard let dstT = texture(dst, format: .rgba16Float, width: flowInputW, height: flowInputH, alive: &alive),
              let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src.y, index: 0)
        enc.setTexture(src.uv, index: 1)
        enc.setTexture(dstT, index: 2)
        enc.dispatchThreads(MTLSize(width: flowInputW, height: flowInputH, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
    }

    private func makeFlowTexture(width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    private static func makePool(pixelFormat: OSType, width: Int, height: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        return pool
    }

    private static func makeBuffer(_ attrs: [String: Any]) -> CVPixelBuffer? {
        let w = attrs["Width"] as? Int ?? 0
        let h = attrs["Height"] as? Int ?? 0
        var f: UInt32 = 0
        if let x = attrs["PixelFormatType"] as? UInt32 { f = x }
        else if let arr = attrs["PixelFormatType"] as? [NSNumber], let first = arr.first { f = first.uint32Value }
        var pb: CVPixelBuffer?
        return CVPixelBufferCreate(kCFAllocatorDefault, w, h, f, attrs as CFDictionary, &pb) == kCVReturnSuccess ? pb : nil
    }

    private static func makeBuffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        return CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess ? pb : nil
    }
}

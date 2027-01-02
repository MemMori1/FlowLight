import AppKit
import CoreVideo
import FlowLightKit
import Metal
import QuartzCore

/// 预览：CAMetalLayer + CAMetalDisplayLink。
/// SDR 路径：NV12 →（fragment）→ 中间 BGRA → MetalFX Spatial → bgra8 drawable；BGRA 帧直接走 MetalFX。
/// HDR 路径（P010 且未开色调映射）：P010 → 线性 rgba16Float 中间纹理 → MetalFX(linear)
///   → rgba16Float drawable + EDR（extendedLinearSRGB，1.0 = 参考白）。
/// 任一环节失败（scaler 建不出 / 中间纹理建不出）都降级到线性采样或 bgra8 路径，不黑屏。
final class MetalPreviewView: NSView, CAMetalDisplayLinkDelegate {
    /// 由 coordinator 提供：给定 target 呈现时间，返回这一 tick 要画的帧。
    var frameProvider: ((Double) -> FramePacket?)?
    /// 是否启用 MetalFX 放大（关闭则用线性采样）。
    var useMetalFX = true

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?        // NV12 → BGRA
    private var pipelineBGRA: MTLRenderPipelineState?    // BGRA → BGRA（拷贝/缩放）
    private var pipelineP010: MTLRenderPipelineState?
    private var pipelineP010ToneMap: MTLRenderPipelineState?    // P010（10-bit）→ RGB
    private var pipelineP010Linear: MTLRenderPipelineState?     // P010 → 线性 rgba16Float（HDR）
    private var pipelineCopy16: MTLRenderPipelineState?         // rgba16Float → rgba16Float（拷贝/兜底）
    private var pipelineFilter: MTLRenderPipelineState?         // 滤镜 → bgra8
    private var pipelineFilter16: MTLRenderPipelineState?       // 滤镜 → rgba16Float（HDR）
    private var textureCache: CVMetalTextureCache?
    private var intermediate: MTLTexture?
    private var intermediateHDR: MTLTexture?
    private var upscaleTarget: MTLTexture?   // MetalFX 等比放大输出（与 drawable 宽高比不一致时用）
    private var lastLoggedSize: String = ""
    /// 当前呈现链路说明（遥测/UI 显示）：如「HDR 线性 · rgba16Float · MetalFX」
    private(set) var hdrChainLabel: String = "SDR · bgra8"
    private var upscaler: MetalFXUpscaler?
    private var displayLink: CAMetalDisplayLink?
    private var presented: UInt64 = 0
    private var metalFXFrames: UInt64 = 0
    private struct FrameKey: Equatable { let id: UInt64; let pts: Int64; let scale: Int32; let flags: UInt8 }
    private var lastKey: FrameKey?
    private(set) var lastFrame: FramePacket?
    private var edrEnabled = false
    /// P1-2：HDR(PQ) → SDR 色调映射（菜单「HDR 色调映射」切换）
    var toneMapHDR = false
    /// 参考白（nits）；PQ 里 203 nits 通常当 SDR 白（EDR 线性与色调映射共用）
    var toneMapWhiteNits: Float = 203
    var toneMapExposure: Float = 1.0
    /// 高光峰值（nits）：软肩渐近上限，UI 可调
    var hdrPeakNits: Float = 1000
    /// 画质滤镜（呈现层单 pass）：锐化 0...2 / Anime4K 动漫 0...1 / 去噪 0...1，0 = 关
    var filterSharpen: Float = 0
    var filterAnime: Float = 0
    var filterDenoise: Float = 0
    var filterActive: Bool { filterSharpen > 0.001 || filterAnime > 0.001 || filterDenoise > 0.001 }
    /// 裁剪矩形（源像素坐标，nil = 不裁）。转换 pass 把裁剪区写进裁剪尺寸的
    /// 中间纹理，下游 MetalFX/滤镜/等比呈现看到的都是裁后画面；
    /// 插帧在裁剪之前跑全幅，字幕锁定不受影响。
    var cropRect: CropRect? {
        didSet { if cropRect != oldValue { lastKey = nil } }
    }

    /// 参数/开关变化后强制下一 tick 重绘同一帧（否则 FrameKey 去重会挡住）
    func invalidate() { lastKey = nil }
    private let metricLock = NSLock()
    private var gpuMsEMA: Double = 0
    private var presentLatencyRing: [Double] = []

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    override init(frame frameRect: NSRect) {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
            fatalError("no metal device")
        }
        self.device = d
        self.commandQueue = q
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = false          // MetalFX 需要能写 drawable
        l.maximumDrawableCount = 3
        l.presentsWithTransaction = false
        return l
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        setupIfNeeded()
        updateDrawableSize()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    /// drawable 按 backing scale 出图：之前 scale=1，2560 窗口预览区只有 1258×926，
    /// 小于 1080p 源，MetalFX 永远触发不了、画面还糊。按真实像素出图后放大才成立。
    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? metalLayer.contentsScale
        guard bounds.width > 0, bounds.height > 0, scale > 0 else { return }
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(),
                          height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            lastKey = nil
            NSLog("FlowLight: preview bounds=%.0fx%.0f scale=%.1f drawable=%.0fx%.0f",
                  bounds.width, bounds.height, scale, size.width, size.height)
        }
    }

    private func setupIfNeeded() {
        guard pipeline == nil else { return }
        do {
            let lib = try device.makeLibrary(source: previewShaderSource, options: nil)
            let d1 = MTLRenderPipelineDescriptor()
            d1.vertexFunction = lib.makeFunction(name: "vmain")
            d1.fragmentFunction = lib.makeFunction(name: "fmain")
            d1.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: d1)

            let d2 = MTLRenderPipelineDescriptor()
            d2.vertexFunction = lib.makeFunction(name: "vmain")
            d2.fragmentFunction = lib.makeFunction(name: "fmain_bgra")
            d2.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineBGRA = try device.makeRenderPipelineState(descriptor: d2)

            let d3 = MTLRenderPipelineDescriptor()
            d3.vertexFunction = lib.makeFunction(name: "vmain")
            d3.fragmentFunction = lib.makeFunction(name: "fmain_p010")
            d3.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineP010 = try device.makeRenderPipelineState(descriptor: d3)

            let d4 = MTLRenderPipelineDescriptor()
            d4.vertexFunction = lib.makeFunction(name: "vmain")
            d4.fragmentFunction = lib.makeFunction(name: "fmain_p010_tonemap")
            d4.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineP010ToneMap = try device.makeRenderPipelineState(descriptor: d4)

            let d5 = MTLRenderPipelineDescriptor()
            d5.vertexFunction = lib.makeFunction(name: "vmain")
            d5.fragmentFunction = lib.makeFunction(name: "fmain_p010_linear")
            d5.colorAttachments[0].pixelFormat = .rgba16Float
            pipelineP010Linear = try device.makeRenderPipelineState(descriptor: d5)

            let d6 = MTLRenderPipelineDescriptor()
            d6.vertexFunction = lib.makeFunction(name: "vmain")
            d6.fragmentFunction = lib.makeFunction(name: "fmain_bgra")
            d6.colorAttachments[0].pixelFormat = .rgba16Float
            pipelineCopy16 = try device.makeRenderPipelineState(descriptor: d6)

            let d7 = MTLRenderPipelineDescriptor()
            d7.vertexFunction = lib.makeFunction(name: "vmain")
            d7.fragmentFunction = lib.makeFunction(name: "fmain_filter")
            d7.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineFilter = try device.makeRenderPipelineState(descriptor: d7)

            let d8 = MTLRenderPipelineDescriptor()
            d8.vertexFunction = lib.makeFunction(name: "vmain")
            d8.fragmentFunction = lib.makeFunction(name: "fmain_filter")
            d8.colorAttachments[0].pixelFormat = .rgba16Float
            pipelineFilter16 = try device.makeRenderPipelineState(descriptor: d8)
        } catch {
            NSLog("FlowLight: pipeline error \(error)")
            return
        }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        textureCache = cache
        upscaler = MetalFXUpscaler(device: device)

        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = self
        // 帧率上限必须放开到面板原生：160Hz 面板上 maximum=120 时系统选
        // 160/2=80Hz（甚至 160/3≈53Hz）档，90/120fps 输出被 tick 节拍压住、
        // 槽位积压被跳/trim，看门狗误判后端跟不上而降级（2027-01-02 实测）。
        // 同帧 tick 有 FrameKey 去重不重绘，tick 拉满成本可忽略。
        // preferred 必须等于面板原生刷新率：写 240 超上限会被系统回退 60Hz
        // （实测 out=60、stale=30/s），写 120 在 160Hz 面板选 80Hz 档。
        let hz = Float(window?.screen?.maximumFramesPerSecond
                       ?? NSScreen.main?.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    // MARK: - CAMetalDisplayLinkDelegate

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let drawable = update.drawable
        guard let frame = frameProvider?(update.targetPresentationTimestamp) else { return }
        // HDR 线性链路需要 rgba16Float drawable；SDR/色调映射用 bgra8。
        // 格式不一致时先切 layer，本 tick 不呈现（drawable 按旧格式建的），下一 tick 生效。
        let wantHDR = frame.format.pixelFormat == .p010 && !toneMapHDR
        let wantFormat: MTLPixelFormat = wantHDR ? .rgba16Float : .bgra8Unorm
        if metalLayer.pixelFormat != wantFormat {
            metalLayer.pixelFormat = wantFormat
            metalLayer.colorspace = wantHDR
                ? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
                : CGColorSpace(name: CGColorSpace.sRGB)
            metalLayer.wantsExtendedDynamicRangeContent = wantHDR
            edrEnabled = wantHDR
            lastKey = nil
            NSLog("FlowLight: drawable 切换为 %@", wantHDR ? "rgba16Float + EDR" : "bgra8 SDR")
            return
        }
        // 同一帧重复 tick（显示 160Hz > 输出 60fps）：跳过重绘/重算 MetalFX
        let key = FrameKey(id: frame.id, pts: frame.pts.value, scale: frame.pts.timescale, flags: frame.flags.rawValue)
        if key == lastKey { return }
        lastKey = key
        lastFrame = frame
        guard let cb = commandQueue.makeCommandBuffer() else { return }
        draw(frame, into: drawable.texture, cb: cb)
        cb.present(drawable)
        cb.addCompletedHandler { [weak self] b in
            guard let self else { return }
            let ms = (b.gpuEndTime - b.gpuStartTime) * 1000
            guard ms > 0, ms < 500 else { return }
            self.metricLock.lock()
            self.gpuMsEMA = self.gpuMsEMA == 0 ? ms : self.gpuMsEMA * 0.9 + ms * 0.1
            self.metricLock.unlock()
        }
        // 呈现延迟：到达 → 目标呈现时间
        let arrive = MonotonicClock.seconds(fromTicks: frame.hostTime)
        let latMs = (update.targetPresentationTimestamp - arrive) * 1000
        if latMs > 0, latMs < 500 {
            metricLock.lock()
            presentLatencyRing.append(latMs)
            if presentLatencyRing.count > 240 { presentLatencyRing.removeFirst(presentLatencyRing.count - 240) }
            metricLock.unlock()
        }
        cb.commit()
        presented += 1
    }

    // MARK: - draw

    private func draw(_ frame: FramePacket, into target: MTLTexture, cb: MTLCommandBuffer) {
        guard let cache = textureCache else { return }
        // CVMetalTexture 必须活到 GPU 用完：旧版 yRef/uvRef 是局部变量，
        // draw 返回即释放、backing 回池可能被复用（画面闪烁/垃圾），
        // cache 若先于纹理释放还会崩（见 CVTextureAliveBox 注释）。
        let aliveBox = CVTextureAliveBox(cache: cache)
        cb.addCompletedHandler { [aliveBox] _ in _ = aliveBox }
        var src: MTLTexture?
        let sw = frame.format.width, sh = frame.format.height
        let rect = cropRect.map { CropGeometry.clampedEven($0, sourceWidth: sw, sourceHeight: sh) }
            ?? CropRect.full(width: sw, height: sh)
        let cropping = !rect.isFull(sourceWidth: sw, sourceHeight: sh)
        var cropUV = cropping ? rect.uvRect(sourceWidth: sw, sourceHeight: sh)
                              : SIMD4<Float>(0, 0, 1, 1)

        switch frame.format.pixelFormat {
        case .nv12:
            guard let pipeline,
                  let inter = intermediateTexture(width: rect.width, height: rect.height) else { return }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = inter
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
            let w = frame.format.width, h = frame.format.height
            var yRef: CVMetalTexture?
            var uvRef: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, frame.buffer, nil, .r8Unorm, w, h, 0, &yRef)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, frame.buffer, nil, .rg8Unorm, w / 2, h / 2, 1, &uvRef)
            guard let yRef, let uvRef,
                  let yTex = CVMetalTextureGetTexture(yRef),
                  let uvTex = CVMetalTextureGetTexture(uvRef) else { enc.endEncoding(); return }
            aliveBox.textures.append(contentsOf: [yRef, uvRef])
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentBytes(&cropUV, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            src = inter

        case .p010:
            guard let pipelineP010 else { return }
            let w = frame.format.width, h = frame.format.height
            var yRef: CVMetalTexture?
            var uvRef: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, frame.buffer, nil, .r16Unorm, w, h, 0, &yRef)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, frame.buffer, nil, .rg16Unorm, w / 2, h / 2, 1, &uvRef)
            guard let yRef, let uvRef, let yTex = CVMetalTextureGetTexture(yRef),
                  let uvTex = CVMetalTextureGetTexture(uvRef) else { return }
            aliveBox.textures.append(contentsOf: [yRef, uvRef])
            // HDR 线性链路：drawable 已是 rgba16Float 时，P010 → 线性 rgba16Float 中间纹理，
            // 再走公共路径（MetalFX linear 超分 / 线性采样兜底），高光 >1.0 保留到 EDR。
            // 中间纹理或管线不可用 → 落回 bgra8 路径（画面钳制但不黑屏）。
            if !toneMapHDR, target.pixelFormat == .rgba16Float, let pipelineP010Linear {
                // 不需要放大（等比呈现尺寸 ≤ 源，或关 MetalFX）：线性转换直写 drawable，
                // 省一次全幅 rgba16Float 中间纹理写+读（与插帧争 GPU，HDR p50 主因之一）
                let fit = aspectFitSize(srcW: rect.width, srcH: rect.height, dstW: target.width, dstH: target.height)
                // 裁剪时不直写 drawable（要先落裁剪尺寸中间纹理）；其余同旧逻辑
                let needUpscale = cropping
                    || (useMetalFX && fit.width > rect.width && fit.height > rect.height) || filterActive
                let inter = needUpscale ? intermediateHDRTexture(width: rect.width, height: rect.height) : nil
                if needUpscale && inter == nil { /* 落回下方 bgra8 路径 */ }
                else {
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = inter ?? target
                // 直写 drawable 时要清黑边（等比留边）；写中间纹理全幅覆盖 dontCare
                rpd.colorAttachments[0].loadAction = inter == nil ? .clear : .dontCare
                rpd.colorAttachments[0].storeAction = .store
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
                if inter == nil { enc.setViewport(aspectFitViewport(srcW: rect.width, srcH: rect.height, dst: target)) }
                enc.setRenderPipelineState(pipelineP010Linear)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                var wn = toneMapWhiteNits, ex = toneMapExposure, pk = hdrPeakNits
                enc.setFragmentBytes(&wn, length: 4, index: 0)
                enc.setFragmentBytes(&ex, length: 4, index: 1)
                enc.setFragmentBytes(&pk, length: 4, index: 2)
                enc.setFragmentBytes(&cropUV, length: MemoryLayout<SIMD4<Float>>.size, index: 3)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                if let inter {
                    src = inter
                    hdrChainLabel = "HDR 线性 · rgba16Float"
                } else {
                    hdrChainLabel = "HDR 线性 · rgba16Float · 直写"
                    logDrawSize(inW: rect.width, inH: rect.height, target: target, fit: fit)
                    return
                }
                break
                }
            }
            // SDR / 色调映射 / HDR 降级：bgra8 中间纹理 → 公共路径（MetalFX perceptual）
            let useToneMap = toneMapHDR && pipelineP010ToneMap != nil
            guard let inter = intermediateTexture(width: rect.width, height: rect.height) else { return }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = inter
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
            enc.setRenderPipelineState(useToneMap ? pipelineP010ToneMap! : pipelineP010)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            if useToneMap {
                var wn = toneMapWhiteNits, ex = toneMapExposure, pk = hdrPeakNits
                enc.setFragmentBytes(&wn, length: 4, index: 0)
                enc.setFragmentBytes(&ex, length: 4, index: 1)
                enc.setFragmentBytes(&pk, length: 4, index: 2)
            }
            enc.setFragmentBytes(&cropUV, length: MemoryLayout<SIMD4<Float>>.size, index: 3)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            src = inter
            hdrChainLabel = useToneMap ? "HDR→SDR 色调映射 · bgra8" : "HDR 降级 · bgra8"

        case .bgra8:
            var ref: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, frame.buffer, nil,
                                                      .bgra8Unorm, frame.format.width, frame.format.height, 0, &ref)
            guard let ref, let tex = CVMetalTextureGetTexture(ref) else { return }
            aliveBox.textures.append(ref)
            if cropping {
                // 插帧输出 BGRA 是全幅：裁剪拷贝到裁剪尺寸中间纹理再走公共路径
                guard let pipelineBGRA,
                      let inter = intermediateTexture(width: rect.width, height: rect.height) else { return }
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = inter
                rpd.colorAttachments[0].loadAction = .dontCare
                rpd.colorAttachments[0].storeAction = .store
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
                enc.setRenderPipelineState(pipelineBGRA)
                enc.setFragmentTexture(tex, index: 0)
                enc.setFragmentBytes(&cropUV, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                src = inter
            } else {
                src = tex
            }

        default:
            return
        }

        guard let inTex = src else { return }
        if frame.format.pixelFormat != .p010 { hdrChainLabel = "SDR · bgra8" }

        // 等比呈现尺寸（留黑边不拉伸）；放大只看 fit 是否大于源
        let fit = aspectFitSize(srcW: inTex.width, srcH: inTex.height,
                                dstW: target.width, dstH: target.height)
        logDrawSize(inW: inTex.width, inH: inTex.height, target: target, fit: fit)

        // 放大（且启用 MetalFX）：MetalFX Spatial → 等比尺寸
        if useMetalFX, fit.width > inTex.width, fit.height > inTex.height, let up = upscaler {
            // fit 正好铺满 drawable（宽高比一致，如全屏）：直写 drawable，省一次拷贝
            if !filterActive, fit.width == target.width, fit.height == target.height,
               up.encode(input: inTex, output: target, in: cb) {
                metalFXFrames += 1
                if !hdrChainLabel.contains("MetalFX") { hdrChainLabel += " · MetalFX" }
                return
            }
            // 宽高比不一致：放大到等比中间纹理，再等比 blit 到 drawable（不拉伸）
            if let upTex = upscaleTexture(width: fit.width, height: fit.height,
                                          format: inTex.pixelFormat),
               up.encode(input: inTex, output: upTex, in: cb) {
                metalFXFrames += 1
                if !hdrChainLabel.contains("MetalFX") { hdrChainLabel += " · MetalFX" }
                blit(upTex, into: target, cb: cb)
                return
            }
        }
        // MetalFX 不可用/失败/不需要放大：线性采样等比兜底（HDR 时仍是 rgba16Float，不黑屏）
        if hdrChainLabel.hasPrefix("HDR 线性") { hdrChainLabel = "HDR 线性 · rgba16Float · 线性采样" }
        blit(inTex, into: target, cb: cb)
    }

    private func logDrawSize(inW: Int, inH: Int, target: MTLTexture, fit: (width: Int, height: Int)) {
        let key = "\(inW)x\(inH)->\(target.width)x\(target.height) fit \(fit.width)x\(fit.height) \(target.pixelFormat.rawValue) crop=\(cropRect.map { "\($0.x),\($0.y) \($0.width)x\($0.height)" } ?? "off")"
        guard key != lastLoggedSize else { return }
        lastLoggedSize = key
        NSLog("FlowLight: draw in=%dx%d target=%dx%d fit=%dx%d upscaler=%@ useMetalFX=%@ chain=%@ crop=%@",
              inW, inH, target.width, target.height, fit.width, fit.height,
              upscaler == nil ? "nil" : "ok", useMetalFX ? "on" : "off", hdrChainLabel,
              cropRect.map { "\($0.x),\($0.y) \($0.width)x\($0.height)" } ?? "off")
    }

    /// 源等比放进目标的最大尺寸（偶数对齐，MetalFX/纹理友好）
    private func aspectFitSize(srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> (width: Int, height: Int) {
        let scale = min(Double(dstW) / Double(max(1, srcW)), Double(dstH) / Double(max(1, srcH)))
        let w = max(2, Int((Double(srcW) * scale).rounded()) & ~1)
        let h = max(2, Int((Double(srcH) * scale).rounded()) & ~1)
        return (min(w, dstW), min(h, dstH))
    }

    private func aspectFitViewport(srcW: Int, srcH: Int, dst: MTLTexture) -> MTLViewport {
        let fit = aspectFitSize(srcW: srcW, srcH: srcH, dstW: dst.width, dstH: dst.height)
        return MTLViewport(originX: Double(dst.width - fit.width) / 2,
                           originY: Double(dst.height - fit.height) / 2,
                           width: Double(fit.width), height: Double(fit.height),
                           znear: 0, zfar: 1)
    }

    private func upscaleTexture(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        if let t = upscaleTarget, t.width == width, t.height == height, t.pixelFormat == format { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        upscaleTarget = device.makeTexture(descriptor: d)
        return upscaleTarget
    }

    private func blit(_ src: MTLTexture, into target: MTLTexture, cb: MTLCommandBuffer) {
        guard let pipelineBGRA else { return }
        let isHDR = target.pixelFormat == .rgba16Float
        let filterPipe = isHDR ? pipelineFilter16 : pipelineFilter
        let useFilter = filterActive && filterPipe != nil
        let pipe = useFilter ? filterPipe! : (isHDR ? (pipelineCopy16 ?? pipelineBGRA) : pipelineBGRA)
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear   // 等比黑边
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setViewport(aspectFitViewport(srcW: src.width, srcH: src.height, dst: target))
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(src, index: 0)
        if useFilter {
            var params = SIMD4<Float>(filterSharpen, filterAnime, filterDenoise, 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        } else {
            var identity = SIMD4<Float>(0, 0, 1, 1)   // src 已是裁后纹理
            enc.setFragmentBytes(&identity, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func intermediateTexture(width: Int, height: Int) -> MTLTexture? {
        if let t = intermediate, t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        intermediate = device.makeTexture(descriptor: d)
        return intermediate
    }

    private func intermediateHDRTexture(width: Int, height: Int) -> MTLTexture? {
        if let t = intermediateHDR, t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        intermediateHDR = device.makeTexture(descriptor: d)
        return intermediateHDR
    }

    func presentedCount() -> UInt64 { presented }
    func metalFXCount() -> UInt64 { metalFXFrames }

    func gpuMs() -> Double {
        metricLock.lock(); defer { metricLock.unlock() }
        return gpuMsEMA
    }

    func presentLatencyP50() -> Double {
        metricLock.lock(); defer { metricLock.unlock() }
        guard !presentLatencyRing.isEmpty else { return 0 }
        let s = presentLatencyRing.sorted()
        return s[s.count / 2]
    }
}

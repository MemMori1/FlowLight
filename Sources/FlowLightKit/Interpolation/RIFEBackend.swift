import Accelerate
import CoreML
import CoreMedia
import CoreVideo
import Foundation

/// RIFE 神经插帧后端（Practical-RIFE v4 IFNet，Core ML fp16，MIT © Megvii）。
///
/// 模型约束（自转换小画布版，权重未改，见 docs/RIFE.md）：
/// - 现成 960×544 版在基础款 M4 上推理 p50 49ms（ANE）超 24/30fps 预算，
///   故自转 640×384（源 >25fps）与 768×448（源 ≤25fps 电影）两档，只出 t=0.5；
/// - 只支持整数 2×（1 次推理）；3×/4×/自适应有理相位回退光流，不硬凑；
/// - 源帧等比 fit 进模型画布（letterbox 黑边），输出裁回 fit 区再放大到源尺寸。
///   插帧帧细节上限约画布尺寸，放大回全幅靠 vImage 双线性；
///   源帧保持全幅原样，锐度交替是这个后端的固有代价，设置页已说明。
/// - 字幕锁定（2027-01-02 用户报 RIFE 字幕闪烁）：小画布把字幕笔画糊掉、
///   神经 warp 又被移动背景带偏，插帧帧字幕与全幅原帧交替 = 闪。借光流
///   flTextLock 检测（字幕带内静止像素含明暗两极），在 fit 分辨率算锁定
///   mask，再到全分辨率把输出与 prev/cur 原帧平均混合——锁的是全幅原帧，
///   连锐/糊交替一起压掉，只锁 fit 图救不了后者。
/// - 仅 SDR：NV12（BT.709 video range）/ BGRA8；P010 HDR 回退 MetalFlow。
public final class RIFEBackend: InterpolationBackend {
    private static var frameCount = 0
    public let id: BackendID = .rife
    public var displayName: String { "RIFE \(config?.multiplier ?? 2)×" }

    private var model: MLModel?
    private var config: InterpolationConfig?
    private var pool: CVPixelBufferPool?
    private let queue = DispatchQueue(label: "flowlight.rife", qos: .userInteractive)
    private var tearingDown = false
    private let lock = NSLock()
    /// 上一对的字幕锁定 mask（跨帧衰减保持，防检测逐对开关跳变=闪烁）。
    /// 只在串行 queue 的 writeOutput 里读写。
    private var prevSubtitleMask: [UInt8] = []

    // 模型画布与 fit 区（prepare 时按源宽高比算定）
    private var canvasW = 640, canvasH = 384
    private var fitW = 640, fitH = 384, fitX = 0, fitY = 0
    /// 源帧率（选画布档位）：≤25fps 用 768×448，>25fps 用 640×384。
    public var sourceFPS: Double = 30

    public init() {}

    /// 模型文件位置：环境变量覆盖（冒烟/bench）→ app bundle Resources。
    public static func modelURL(canvas: String = "RIFE-640") -> URL? {
        let fm = FileManager.default
        if let p = ProcessInfo.processInfo.environment["FL_RIFE_MODEL"], fm.fileExists(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        if let res = Bundle.main.resourceURL {
            for name in ["\(canvas).mlpackage", "\(canvas).mlmodelc"] {
                let u = res.appendingPathComponent(name)
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        return nil
    }

    public static var isModelAvailable: Bool { modelURL() != nil }

    public func prepare(_ cfg: InterpolationConfig) throws {
        lock.lock(); tearingDown = false; lock.unlock()
        guard cfg.multiplier == 2 else {
            throw FLError.backendUnsupported(.rife, "仅支持 2×（小画布模型只出 t=0.5，4× 递归超预算）")
        }
        guard cfg.pixelFormat == .nv12 || cfg.pixelFormat == .bgra8 else {
            throw FLError.backendUnsupported(.rife, "仅支持 SDR NV12/BGRA，HDR 请用光流")
        }
        let canvasName = sourceFPS <= 25 ? "RIFE-768" : "RIFE-640"
        guard let url = Self.modelURL(canvas: canvasName) else {
            throw FLError.backendUnsupported(.rife, "找不到 RIFE 模型文件")
        }
        let compiled = try Self.compiledModelURL(for: url)
        let mc = MLModelConfiguration()
        mc.computeUnits = .cpuAndNeuralEngine  // 实测最快：640 p50 19.2ms、768 28.1ms（all 22/32ms，GPU 67/91ms）
        do {
            model = try MLModel(contentsOf: compiled, configuration: mc)
        } catch {
            throw FLError.backendUnsupported(.rife, "模型加载失败：\(error.localizedDescription)")
        }
        config = cfg
        // 等比 fit 进画布（竖屏源用竖画布），fit 尺寸取偶数
        if sourceFPS <= 25 { canvasW = 768; canvasH = 448 } else { canvasW = 640; canvasH = 384 }
        let scale = min(Double(canvasW) / Double(cfg.width), Double(canvasH) / Double(cfg.height))
        fitW = max(2, Int(Double(cfg.width) * scale) & ~1)
        fitH = max(2, Int(Double(cfg.height) * scale) & ~1)
        fitX = (canvasW - fitW) / 2
        fitY = (canvasH - fitH) / 2
        makePool(cfg)
        // 试跑一帧：加载成功 ≠ 能推理（计算单元分区回退可能极慢/报错），
        // 顺带把首次推理的图编译开销挡在 prepare，不进播放期。
        let t0 = Date()
        do {
            let a = try makeCanvasArray()
            _ = try predict(a, a)
        } catch {
            throw FLError.backendUnsupported(.rife, "试跑失败：\(error.localizedDescription)")
        }
        NSLog("FlowLight: RIFE prepare ok %dx%d fit %dx%d@%d,%d 首帧试跑 %.0f ms",
              cfg.width, cfg.height, fitW, fitH, fitX, fitY, Date().timeIntervalSince(t0) * 1000)
    }

    /// .mlpackage 首次编译后缓存到 ~/Library/Caches/FlowLight（按源文件大小+修改时间失效）。
    private static func compiledModelURL(for url: URL) throws -> URL {
        if url.pathExtension == "mlmodelc" { return url }
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin").path)
        let stamp = "\(attrs?[.size] as? Int ?? 0)-\(Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))"
        let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FlowLight", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cached = cacheDir.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(stamp).mlmodelc")
        if fm.fileExists(atPath: cached.path) { return cached }
        let compiled = try MLModel.compileModel(at: url)
        try? fm.removeItem(at: cached)
        try fm.moveItem(at: compiled, to: cached)
        return cached
    }

    private func makePool(_ cfg: InterpolationConfig) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: PixelFormat.bgra8.cvPixelFormat,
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
        guard model != nil, let cfg = config else {
            completion(.failure(.backendUnsupported(.rife, "未 prepare")))
            return
        }
        let phases = req.phases
        guard req.outputs.count == phases.count, !phases.isEmpty else {
            completion(.failure(.backendFailed(.rife, -1, "outputs/phases 不一致")))
            return
        }
        // 只接受 2× 相位 [0.5]
        let isX2 = phases.count == 1 && abs(phases[0] - 0.5) < 0.01
        guard isX2 else {
            completion(.failure(.backendUnsupported(.rife, "相位 \(phases) 不支持")))
            return
        }
        lock.lock()
        let down = tearingDown
        lock.unlock()
        if down {
            completion(.failure(.backendFailed(.rife, -5, "tearing down")))
            return
        }
        queue.async { [self] in
            do {
                let t0 = Date()
                let (prev, prevFit) = try canvasArray(from: req.previous.buffer, format: cfg.pixelFormat)
                let (cur, curFit) = try canvasArray(from: req.current.buffer, format: cfg.pixelFormat)
                let t1 = Date()
                let mid = try predict(prev, cur)
                let t2 = Date()
                let arrays: [MLMultiArray] = [mid]
                let delta = CMTimeSubtract(req.current.pts, req.previous.pts)
                var frames: [FramePacket] = []
                for (i, phase) in phases.enumerated() {
                    try writeOutput(arrays[i], prevFit: prevFit, curFit: curFit,
                                    prevBuffer: req.previous.buffer, curBuffer: req.current.buffer,
                                    format: cfg.pixelFormat, into: req.outputs[i])
                    let t = CMTimeAdd(req.previous.pts,
                                      CMTimeMultiplyByFloat64(delta, multiplier: Double(phase)))
                    let hostTicks = req.previous.hostTime
                        + UInt64(Double(req.current.hostTime &- req.previous.hostTime) * Double(phase))
                    var fmt = req.current.format
                    fmt.pixelFormat = .bgra8
                    frames.append(FramePacket(id: 0, pts: t, hostTime: hostTicks,
                                              format: fmt, buffer: req.outputs[i],
                                              flags: .interpolated))
                }
                Self.frameCount += 1
                if Self.frameCount % 30 == 0 {
                    ScreenPermissionDiagnostics.log(String(format: "RIFE timing convert %.1fms predict %.1fms write %.1fms",
                          t1.timeIntervalSince(t0)*1000, t2.timeIntervalSince(t1)*1000,
                          Date().timeIntervalSince(t2)*1000))
                }
                completion(.success(InterpolationResult(frames: frames)))
            } catch let e as FLError {
                completion(.failure(e))
            } catch {
                completion(.failure(.backendFailed(.rife, -6, error.localizedDescription)))
            }
        }
    }

    public func teardown() {
        lock.lock(); tearingDown = true; lock.unlock()
        // 等队列里在途推理收尾再放模型，避免 prediction 中途释放
        queue.sync {}
        prevSubtitleMask = []
        model = nil
        config = nil
        pool = nil
    }

    // MARK: - 推理

    private func makeCanvasArray() throws -> MLMultiArray {
        try MLMultiArray(shape: [1, 3, NSNumber(value: canvasH), NSNumber(value: canvasW)],
                         dataType: .float32)
    }

    private func predict(_ a: MLMultiArray, _ b: MLMultiArray) throws -> MLMultiArray {
        guard let model else { throw FLError.backendUnsupported(.rife, "未 prepare") }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "frame0": MLFeatureValue(multiArray: a),
            "frame1": MLFeatureValue(multiArray: b),
        ])
        let out = try model.prediction(from: provider)
        guard let arr = out.featureValue(for: "output")?.multiArrayValue else {
            throw FLError.backendFailed(.rife, -7, "模型无 output")
        }
        return arr
    }

    // MARK: - 像素转换

    /// 源帧 → 画布平面 RGB float（letterbox 黑边，fit 区等比缩放）。
    /// 同时回 fit 尺寸 BGRA（字幕锁定 mask 用，免得再缩一遍）。
    private func canvasArray(from buffer: CVPixelBuffer, format: PixelFormat) throws -> (MLMultiArray, [UInt8]) {
        // 先把源缩到 fit 尺寸的 BGRA8888（vImage），再去交织成平面 float。
        var fitBGRA = [UInt8](repeating: 0, count: fitW * fitH * 4)
        try scaleToFitBGRA(buffer, format: format, into: &fitBGRA)
        let arr = try makeCanvasArray()
        let plane = canvasW * canvasH
        let p = arr.dataPointer.bindMemory(to: Float.self, capacity: plane * 3)
        // 黑边清零（MLMultiArray 不保证零初始化）
        p.initialize(repeating: 0, count: plane * 3)
        let inv: Float = 1.0 / 255.0
        fitBGRA.withUnsafeBufferPointer { src in
            DispatchQueue.concurrentPerform(iterations: fitH) { y in
                let rowOff = (fitY + y) * canvasW + fitX
                var s = y * fitW * 4
                for x in 0..<fitW {
                    let i = rowOff + x
                    p[i] = Float(src[s + 2]) * inv            // R
                    p[plane + i] = Float(src[s + 1]) * inv    // G
                    p[2 * plane + i] = Float(src[s]) * inv    // B
                    s += 4
                }
            }
        }
        return (arr, fitBGRA)
    }

    /// 模型输出 → 裁 fit 区 → 放大到源尺寸 BGRA 输出缓冲 → 字幕锁定混合原帧。
    private func writeOutput(_ arr: MLMultiArray, prevFit: [UInt8], curFit: [UInt8],
                             prevBuffer: CVPixelBuffer, curBuffer: CVPixelBuffer,
                             format: PixelFormat, into output: CVPixelBuffer) throws {
        guard let cfg = config else { return }
        var fitBGRA = [UInt8](repeating: 0, count: fitW * fitH * 4)
        // 输出 strides 不保证连续（Core ML 可能带 padding），按 strides 寻址
        let strides = arr.strides.map { $0.intValue }   // [1, C, H, W]
        let sC = strides.count > 1 ? strides[1] : canvasW * canvasH
        let sH = strides.count > 2 ? strides[2] : canvasW
        let sW = strides.count > 3 ? strides[3] : 1
        // 模型 IO 是 fp16（compute_precision FLOAT16），按 dataType 读，别按 Float 越界
        let isF16 = arr.dataType == .float16
        let p32 = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count + 2 * sC)
        let p16 = arr.dataPointer.bindMemory(to: Float16.self, capacity: arr.count + 2 * sC)
        func val(_ i: Int) -> Float { isF16 ? Float(p16[i]) : p32[i] }
        fitBGRA.withUnsafeMutableBufferPointer { dst in
            DispatchQueue.concurrentPerform(iterations: fitH) { y in
                let rowOff = (fitY + y) * sH + fitX * sW
                var d = y * fitW * 4
                for x in 0..<fitW {
                    let i = rowOff + x * sW
                    dst[d] = UInt8(max(0, min(1, val(2 * sC + i))) * 255)     // B
                    dst[d + 1] = UInt8(max(0, min(1, val(sC + i))) * 255)     // G
                    dst[d + 2] = UInt8(max(0, min(1, val(i))) * 255)          // R
                    dst[d + 3] = 255
                    d += 4
                }
            }
        }
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let base = CVPixelBufferGetBaseAddress(output) else {
            throw FLError.backendFailed(.rife, -8, "输出缓冲无地址")
        }
        var dstImg = vImage_Buffer(data: base, height: vImagePixelCount(cfg.height),
                                   width: vImagePixelCount(cfg.width),
                                   rowBytes: CVPixelBufferGetBytesPerRow(output))
        let err = fitBGRA.withUnsafeMutableBytes { raw -> vImage_Error in
            var srcImg = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(fitH),
                                       width: vImagePixelCount(fitW), rowBytes: fitW * 4)
            return vImageScale_ARGB8888(&srcImg, &dstImg, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        guard err == kvImageNoError else {
            throw FLError.backendFailed(.rife, Int32(err), "vImageScale 输出失败")
        }
        // 字幕锁定：mask 在 fit 分辨率算（prev/cur fit 图现成），混合在全分辨率做。
        let rawMask = Self.subtitleLockMask(prev: prevFit, cur: curFit, width: fitW, height: fitH)
        let mask = Self.decayedMask(current: rawMask, previous: prevSubtitleMask)
        prevSubtitleMask = mask
        applySubtitleLock(mask: mask, prevBuffer: prevBuffer, curBuffer: curBuffer,
                          format: format, outputBase: base,
                          outputRowBytes: CVPixelBufferGetBytesPerRow(output),
                          width: cfg.width, height: cfg.height)
    }

    // MARK: - 字幕锁定

    private static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - e0) / (e1 - e0)))
        return t * t * (3 - 2 * t)
    }

    /// 跨帧保持：mask 与上一对取衰减 max（×0.65）。检测在阈值边缘逐对
    /// 开关是闪烁来源之一；字幕消失后约 3 对衰减完，残留锁的是原帧
    /// 平均、只轻微压背景，不留字幕残影。
    static func decayedMask(current: [UInt8], previous: [UInt8]) -> [UInt8] {
        guard current.count == previous.count, !current.isEmpty else { return current }
        var out = current
        for i in out.indices {
            let held = UInt8(Float(previous[i]) * 0.65)
            if held > out[i] { out[i] = held }
        }
        return out
    }

    /// fit 分辨率锁定 mask（0-255，行优先 fitW×fitH，只算字幕带，其余 0）。
    /// 2027-01-02 第三轮加强（用户报 RIFE/光流底部字幕仍闪）：静止容差
    /// 2-9 → 4-20（采集缩放噪声+半透明阴影透背景）、邻域 ±3/4 → ±5/7
    /// 两圈 13 点、两极/极值阈值放宽、权重硬化（>0.55 全锁 255，
    /// 消半锁脉动）；检出字幕行后行内首尾锁定点之间整段填满全锁
    /// （字间背景不再 warp/原帧交替）；膨胀 1 圈 → 2 圈盖光晕。
    /// 普通静止中灰背景仍不锁（极值/两极都不满足），不冻画面。
    static func subtitleLockMask(prev: [UInt8], cur: [UInt8], width w: Int, height h: Int) -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: w * h)
        guard prev.count >= w * h * 4, cur.count >= w * h * 4, w > 8, h > 8 else { return mask }
        // 预计算亮度，避免 13 点邻域重复算
        var prevL = [UInt8](repeating: 0, count: w * h)
        var curL = [UInt8](repeating: 0, count: w * h)
        prev.withUnsafeBufferPointer { p in
            cur.withUnsafeBufferPointer { c in
                prevL.withUnsafeMutableBufferPointer { pl in
                    curL.withUnsafeMutableBufferPointer { cl in
                        DispatchQueue.concurrentPerform(iterations: h) { y in
                            var i = y * w * 4
                            for x in 0..<w {
                                pl[y * w + x] = UInt8((Int(p[i]) + 2 * Int(p[i + 1]) + Int(p[i + 2])) >> 2)
                                cl[y * w + x] = UInt8((Int(c[i]) + 2 * Int(c[i + 1]) + Int(c[i + 2])) >> 2)
                                i += 4
                            }
                        }
                    }
                }
            }
        }
        let offs: [(Int, Int)] = [(0, 0), (5, 0), (-5, 0), (0, 5), (0, -5),
                                  (7, 7), (7, -7), (-7, 7), (-7, -7),
                                  (2, 0), (-2, 0), (0, 2), (0, -2)]
        prevL.withUnsafeBufferPointer { p in
            curL.withUnsafeBufferPointer { c in
                mask.withUnsafeMutableBufferPointer { m in
                    DispatchQueue.concurrentPerform(iterations: h) { y in
                        let v = Float(y) / Float(h)
                        guard v > 0.58 || v < 0.16 else { return }
                        for x in 0..<w {
                            var staticSum: Float = 0
                            var mn: Float = 255, mx: Float = 0
                            var cnt = 0
                            var centerStatic: Float = 0
                            var centerLuma: Float = 0
                            for (k, o) in offs.enumerated() {
                                let nx = max(0, min(w - 1, x + o.0))
                                let ny = max(0, min(h - 1, y + o.1))
                                let a = Float(p[ny * w + nx])
                                let b = Float(c[ny * w + nx])
                                let st = 1 - smoothstep(4, 20, abs(a - b))
                                staticSum += st
                                if st > 0.35 { mn = min(mn, a); mx = max(mx, a); cnt += 1 }
                                if k == 0 { centerStatic = st; centerLuma = (a + b) * 0.5 }
                            }
                            let frac = staticSum / 13
                            var lock: Float = 0
                            if cnt >= 2 {
                                lock = smoothstep(130, 175, mx)
                                     * (1 - smoothstep(55, 110, mn))
                                     * smoothstep(0.08, 0.22, frac)
                            }
                            let extreme = max(smoothstep(140, 185, centerLuma),
                                              1 - smoothstep(40, 95, centerLuma))
                            lock = max(lock, centerStatic * smoothstep(0.30, 0.60, frac) * extreme)
                            // 硬化：全锁或不锁
                            m[y * w + x] = UInt8(smoothstep(0.25, 0.55, lock) * 255)
                        }
                    }
                }
            }
        }
        // 行内填满：检出字幕行（强锁像素够多）后首尾之间整段全锁，
        // 字间/行内背景不再与原帧交替闪
        let rowThreshold = max(24, w / 32)
        for y in 0..<h {
            let v = Float(y) / Float(h)
            guard v > 0.58 || v < 0.16 else { continue }
            var count = 0, minX = w, maxX = -1
            for x in 0..<w where mask[y * w + x] > 128 {
                count += 1; minX = min(minX, x); maxX = max(maxX, x)
            }
            if count >= rowThreshold, maxX > minX {
                for x in minX...maxX { mask[y * w + x] = 255 }
            }
        }
        // 膨胀两圈：盖字形外抗锯齿/光晕（fit 2px ≈ 全幅 9px）
        for _ in 0..<2 {
            let src = mask
            src.withUnsafeBufferPointer { sbuf in
                mask.withUnsafeMutableBufferPointer { m in
                    DispatchQueue.concurrentPerform(iterations: h) { y in
                        let v = Float(y) / Float(h)
                        guard v > 0.55 || v < 0.19 else { return }
                        for x in 0..<w {
                            if sbuf[y * w + x] == 255 { m[y * w + x] = 255; continue }
                            var best = sbuf[y * w + x]
                            for dy in -1...1 {
                                let ny = max(0, min(h - 1, y + dy))
                                for dx in -1...1 {
                                    let nx = max(0, min(w - 1, x + dx))
                                    best = max(best, sbuf[ny * w + nx])
                                }
                            }
                            m[y * w + x] = best
                        }
                    }
                }
            }
        }
        return mask
    }

    /// 全分辨率把输出与 prev/cur 原帧平均按 mask 混合。只在 mask>0 处
    /// 取原帧像素（NV12 现场转 RGB，系数同输入转换），其余像素只查 mask。
    private func applySubtitleLock(mask: [UInt8], prevBuffer: CVPixelBuffer, curBuffer: CVPixelBuffer,
                                   format: PixelFormat, outputBase: UnsafeMutableRawPointer,
                                   outputRowBytes: Int, width W: Int, height H: Int) {
        // 先扫一遍确认有锁定区，没有就整步跳过（无字幕场景零开销）
        guard mask.contains(where: { $0 > 8 }) else { return }
        CVPixelBufferLockBaseAddress(prevBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(curBuffer, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(prevBuffer, .readOnly)
            CVPixelBufferUnlockBaseAddress(curBuffer, .readOnly)
        }
        let out = outputBase.bindMemory(to: UInt8.self, capacity: outputRowBytes * H)
        // 原帧取像素闭包：回 (B,G,R)
        let prevPx: (Int, Int) -> (Float, Float, Float)
        let curPx: (Int, Int) -> (Float, Float, Float)
        switch format {
        case .bgra8:
            guard let pb = CVPixelBufferGetBaseAddress(prevBuffer),
                  let cb = CVPixelBufferGetBaseAddress(curBuffer) else { return }
            let pr = CVPixelBufferGetBytesPerRow(prevBuffer)
            let cr = CVPixelBufferGetBytesPerRow(curBuffer)
            let pp = pb.bindMemory(to: UInt8.self, capacity: pr * H)
            let cp = cb.bindMemory(to: UInt8.self, capacity: cr * H)
            prevPx = { x, y in let i = y * pr + x * 4; return (Float(pp[i]), Float(pp[i + 1]), Float(pp[i + 2])) }
            curPx = { x, y in let i = y * cr + x * 4; return (Float(cp[i]), Float(cp[i + 1]), Float(cp[i + 2])) }
        case .nv12:
            func makePx(_ buf: CVPixelBuffer) -> ((Int, Int) -> (Float, Float, Float))? {
                guard let yb = CVPixelBufferGetBaseAddressOfPlane(buf, 0),
                      let uvb = CVPixelBufferGetBaseAddressOfPlane(buf, 1) else { return nil }
                let yr = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let uvr = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
                let yp = yb.bindMemory(to: UInt8.self, capacity: yr * H)
                let uvp = uvb.bindMemory(to: UInt8.self, capacity: uvr * (H / 2 + 1))
                return { x, y in
                    let uvI = (y / 2) * uvr + (x / 2) * 2
                    let cbv = Float(uvp[uvI]) - 128
                    let crv = Float(uvp[uvI + 1]) - 128
                    let yy = 1.164 * (Float(yp[y * yr + x]) - 16)
                    return (max(0, min(255, yy + 2.115 * cbv)),
                            max(0, min(255, yy - 0.213 * cbv - 0.533 * crv)),
                            max(0, min(255, yy + 1.793 * crv)))
                }
            }
            guard let p = makePx(prevBuffer), let c = makePx(curBuffer) else { return }
            prevPx = p; curPx = c
        default:
            return
        }
        let fw = fitW, fh = fitH
        mask.withUnsafeBufferPointer { m in
            DispatchQueue.concurrentPerform(iterations: H) { y in
                let v = Float(y) / Float(H)
                guard v > 0.55 || v < 0.19 else { return }
                let fy = min(fh - 1, y * fh / H)
                let mRow = fy * fw
                var d = y * outputRowBytes
                for x in 0..<W {
                    let mv = m[mRow + min(fw - 1, x * fw / W)]
                    if mv > 8 {
                        let wgt = Float(mv) / 255
                        let a = prevPx(x, y), b = curPx(x, y)
                        // 锁 prev/cur 平均而非单帧：t=0.5 等距，平均还压采集噪声；
                        // 静止字幕两帧本就相同，不产生双影（同光流软最近帧在 t=0.5 的值）
                        out[d]     = UInt8(Float(out[d])     * (1 - wgt) + (a.0 + b.0) * 0.5 * wgt)
                        out[d + 1] = UInt8(Float(out[d + 1]) * (1 - wgt) + (a.1 + b.1) * 0.5 * wgt)
                        out[d + 2] = UInt8(Float(out[d + 2]) * (1 - wgt) + (a.2 + b.2) * 0.5 * wgt)
                    }
                    d += 4
                }
            }
        }
    }

    /// 源缓冲（NV12/BGRA）→ fit 尺寸 BGRA8888。
    private func scaleToFitBGRA(_ buffer: CVPixelBuffer, format: PixelFormat,
                                into dst: inout [UInt8]) throws {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        switch format {
        case .bgra8:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                throw FLError.backendFailed(.rife, -9, "源缓冲无地址")
            }
            var srcImg = vImage_Buffer(data: base, height: vImagePixelCount(h),
                                       width: vImagePixelCount(w),
                                       rowBytes: CVPixelBufferGetBytesPerRow(buffer))
            let err = dst.withUnsafeMutableBytes { raw -> vImage_Error in
                var dstImg = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(fitH),
                                           width: vImagePixelCount(fitW), rowBytes: fitW * 4)
                return vImageScale_ARGB8888(&srcImg, &dstImg, nil, vImage_Flags(kvImageHighQualityResampling))
            }
            guard err == kvImageNoError else {
                throw FLError.backendFailed(.rife, Int32(err), "vImageScale 输入失败")
            }
        case .nv12:
            // Y 平面先缩到 fit，色度按 fit 坐标最近邻采样原 UV，BT.709 video range 转 RGB。
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
                throw FLError.backendFailed(.rife, -10, "NV12 平面无地址")
            }
            var yFit = [UInt8](repeating: 0, count: fitW * fitH)
            var ySrc = vImage_Buffer(data: yBase, height: vImagePixelCount(h),
                                     width: vImagePixelCount(w),
                                     rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
            let err = yFit.withUnsafeMutableBytes { raw -> vImage_Error in
                var yDst = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(fitH),
                                         width: vImagePixelCount(fitW), rowBytes: fitW)
                return vImageScale_Planar8(&ySrc, &yDst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
            guard err == kvImageNoError else {
                throw FLError.backendFailed(.rife, Int32(err), "vImageScale Y 失败")
            }
            let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let uv = uvBase.bindMemory(to: UInt8.self, capacity: uvRow * (h / 2))
            let xScale = Double(w) / Double(fitW), yScale = Double(h) / Double(fitH)
            dst.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: fitH) { y in
                    let uvY = min(h / 2 - 1, Int((Double(y) + 0.5) * yScale) / 2)
                    var d = y * fitW * 4
                    for x in 0..<fitW {
                        let uvX = min(w / 2 - 1, Int((Double(x) + 0.5) * xScale) / 2)
                        let cb = Float(uv[uvY * uvRow + uvX * 2]) - 128
                        let cr = Float(uv[uvY * uvRow + uvX * 2 + 1]) - 128
                        let yy = 1.164 * (Float(yFit[y * fitW + x]) - 16)
                        out[d] = clamp8(yy + 2.115 * cb)        // B
                        out[d + 1] = clamp8(yy - 0.213 * cb - 0.533 * cr)  // G
                        out[d + 2] = clamp8(yy + 1.793 * cr)    // R
                        out[d + 3] = 255
                        d += 4
                    }
                }
            }
        default:
            throw FLError.backendUnsupported(.rife, "格式 \(format.label) 不支持")
        }
    }

    private func clamp8(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, v)))
    }
}

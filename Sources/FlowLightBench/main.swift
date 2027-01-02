import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import FlowLightKit
import Metal

// flowlight-bench —— P0 的 CLI 基准 / 探针。
// 用法：flowlight-bench [probe|plan|llfi|help]


// MARK: - P2 helpers

func makeNV12(_ w: Int, _ h: Int, shift: Int, format: VideoFormat) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let y = yBase.assumingMemoryBound(to: UInt8.self)
        var row = [UInt8](repeating: 0, count: w)
        for x in 0..<w { row[x] = UInt8((x + shift) & 0xFF) }
        for r in 0..<h { memcpy(y + r * stride, row, w) }
        let size = min(256, h / 4)
        for r in 100..<(100 + size) { memset(y + r * stride + 400 + shift, 235, size) }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}


func makeBGRA(_ w: Int, _ h: Int, shift: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    let p = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(buf)
    for y in 0..<h { for x in 0..<w {
        let v = UInt8((x + shift) & 0xFF)
        let o = y * stride + x * 4
        p[o] = v; p[o + 1] = v; p[o + 2] = v; p[o + 3] = 255
    } }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}


/// 空闲期「保温」实验：看 VT/GPU 引擎在调用间隙是否会降频（P0 #2）。
final class KeepWarm {
    private let mode: String
    private var stop = false
    private var thread: Thread?
    private let lock = NSLock()
    private var queue: MTLCommandQueue?
    private var buf: MTLBuffer?
    private var src: MTLTexture?
    private var dst: MTLTexture?

    init(mode: String) {
        self.mode = mode
        if mode == "gpu", let dev = MTLCreateSystemDefaultDevice() {
            queue = dev.makeCommandQueue()
            buf = dev.makeBuffer(length: 4096, options: .storageModeShared)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            src = dev.makeTexture(descriptor: d)
            dst = dev.makeTexture(descriptor: d)
        }
        let t = Thread { [weak self] in self?.loop() }
        t.stackSize = 256 * 1024
        thread = t
        t.start()
    }

    private func loop() {
        while true {
            lock.lock(); let s = stop; lock.unlock()
            if s { return }
            switch mode {
            case "gpu":
                if let q = queue, let b = src, let d = dst, let cb = q.makeCommandBuffer(),
                   let bl = cb.makeBlitCommandEncoder() {
                    bl.copy(from: b, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: 64, height: 64, depth: 1),
                            to: d, destinationSlice: 0, destinationLevel: 0,
                            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                    bl.endEncoding()
                    cb.commit()
                }
                usleep(4000)
            case "cpu":
                // 纯 CPU 忙等，不碰 GPU
                var x = 0.0
                for i in 0..<20000 { x += sin(Double(i)) }
                if x == 1.0 { print("") }
                usleep(2000)
            default:
                usleep(4000)
            }
        }
    }

    func shutdown() {
        lock.lock(); stop = true; lock.unlock()
    }
}

func meanLumaBGRA(_ pb: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let p = base.assumingMemoryBound(to: UInt8.self)
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var sum = 0.0, n = 0
    for y in stride(from: 0, to: h, by: max(1, h / 32)) {
        for x in stride(from: 0, to: w, by: max(1, w / 32)) {
            let o = y * bpr + x * 4
            sum += Double(p[o]) + Double(p[o + 1]) + Double(p[o + 2]); n += 3
        }
    }
    return n > 0 ? sum / Double(n) : 0
}


// MARK: - 画质评测（合成序列，有真值中间帧）

// 自然一点的纹理：随机格子 + 双线性插值（两个 octave）
let qualityLatticeA: [[Double]] = {
    var rng: UInt64 = 0x9E3779B97F4A7C15
    func next() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double((rng >> 33) & 0xFFFF) / 65535.0 }
    return (0..<40).map { _ in (0..<24).map { _ in next() } }
}()
let qualityLatticeB: [[Double]] = {
    var rng: UInt64 = 0xD1B54A32D192ED03
    func next() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double((rng >> 33) & 0xFFFF) / 65535.0 }
    return (0..<120).map { _ in (0..<68).map { _ in next() } }
}()

func bilinearLattice(_ lat: [[Double]], _ fx: Double, _ fy: Double) -> Double {
    let rows = lat.count, cols = lat[0].count
    let x0 = Int(floor(fx)), y0 = Int(floor(fy))
    let tx = fx - Double(x0), ty = fy - Double(y0)
    func at(_ x: Int, _ y: Int) -> Double { lat[((y % rows) + rows) % rows][((x % cols) + cols) % cols] }
    let a = at(x0, y0) * (1 - tx) + at(x0 + 1, y0) * tx
    let b = at(x0, y0 + 1) * (1 - tx) + at(x0 + 1, y0 + 1) * tx
    return a * (1 - ty) + b * ty
}

func qualityTexture(_ x: Int, _ y: Int) -> Double {
    let fx = Double(x) / 48.0, fy = Double(y) / 45.0
    let v = 0.65 * bilinearLattice(qualityLatticeA, fx, fy) + 0.35 * bilinearLattice(qualityLatticeB, fx * 3, fy * 3)
    return 16 + 219 * v
}

func makeShiftedFrame(_ w: Int, _ h: Int, shift: Int, format: VideoFormat) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                p[y * stride + x] = UInt8(qualityTexture(x - shift, y).rounded())
            }
        }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}


func makeSquareFrame(_ w: Int, _ h: Int, shift: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w { p[y * stride + x] = UInt8(qualityTexture(x, y).rounded()) } }
        // 前景方块（遮挡背景），右移
        for y in 440..<640 { memset(p + y * stride + 600 + shift, 240, 200) }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

/// 场景 3：**带纹理**的前景方块（真实内容）—— 平铺的纯白方块没有纹理，光流本来就估不出它的运动。
func makeTexturedSquareFrame(_ w: Int, _ h: Int, shift: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w { p[y * stride + x] = UInt8(qualityTexture(x, y).rounded()) } }
        // 前景：纹理跟着物体走（贴图坐标 = 物体本地坐标）
        for y in 440..<640 {
            for x in 600..<800 {
                let v = qualityTexture(x + 700, y + 1300)
                p[y * stride + x + shift] = UInt8(v.rounded())
            }
        }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}


/// 场景 4：背景平移 + 静止字幕条（字幕鬼影回归，2027-01-02 用户报 4× 字幕鬼影）。
/// 字幕 = 黑描边 + 白笔画伪字形，位置不随背景动；GT 同理。
/// style 0 = 黑底白字（场景 4）；style 1 = 细描边无黑底 + 逐帧噪声（场景 5，
/// 更接近 Infuse 真字幕：抗锯齿边缘与移动背景混合、采集噪声同点差非零）
func makeSubtitleFrame(_ w: Int, _ h: Int, shift: Int, style: Int = 0, noiseSeed: Int = 0) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                p[y * stride + x] = UInt8(qualityTexture(x - shift, y).rounded())
            }
        }
        // 字幕带 y 900..<1000：伪字形网格（格 28×44，笔画 6px，确定性伪随机开关）
        func strokes(_ gx: Int, _ gy: Int) -> [(Int, Int, Int, Int)] {
            let seed = (gx * 2654435761 + gy * 40503) & 0xffff
            if seed % 5 == 0 { return [] }
            let x0 = 470 + gx * 28, y0 = 905 + gy * 48
            var r: [(Int, Int, Int, Int)] = []
            if seed & 1 != 0 { r.append((x0 + 3, y0 + 4, 18, 6)) }
            if seed & 2 != 0 { r.append((x0 + 3, y0 + 19, 18, 6)) }
            if seed & 4 != 0 { r.append((x0 + 3, y0 + 34, 18, 6)) }
            if seed & 8 != 0 { r.append((x0 + 3, y0 + 4, 6, 36)) }
            if seed & 16 != 0 { r.append((x0 + 15, y0 + 4, 6, 36)) }
            if seed & 32 != 0 { r.append((x0 + 9, y0 + 4, 6, 36)) }
            return r
        }
        func rect(_ x: Int, _ y: Int, _ rw: Int, _ rh: Int, _ v: UInt8) {
            for yy in max(0, y)..<min(h, y + rh) {
                memset(p + yy * stride + max(0, x), Int32(v), min(w, x + rw) - max(0, x))
            }
        }
        if style == 0 {
            for gy in 0..<2 { for gx in 0..<34 {
                let seed = (gx * 2654435761 + gy * 40503) & 0xffff
                if seed % 5 == 0 { continue }
                rect(470 + gx * 28, 905 + gy * 48, 24, 44, 24)
                for (x, y, rw, rh) in strokes(gx, gy) { rect(x, y, rw, rh, 238) }
            } }
        } else {
            // 先全部黑描边（笔画外扩 3px），再白笔画；字间透出移动背景
            for gy in 0..<2 { for gx in 0..<34 {
                for (x, y, rw, rh) in strokes(gx, gy) { rect(x - 3, y - 3, rw + 6, rh + 6, 24) }
            } }
            for gy in 0..<2 { for gx in 0..<34 {
                for (x, y, rw, rh) in strokes(gx, gy) { rect(x, y, rw, rh, 238) }
            } }
            // 逐帧噪声 ±3（确定性哈希，noiseSeed<0 为干净 GT）
            if noiseSeed >= 0 {
                for y in 0..<h { for x in 0..<w {
                    var hh = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ noiseSeed &* 974634211)
                    hh = (hh ^ (hh >> 13)) &* 1274126177
                    let n = Int((hh >> 16) % 7) - 3
                    let idx = y * stride + x
                    p[idx] = UInt8(max(0, min(255, Int(p[idx]) + n)))
                } }
            }
        }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

// ---------- P010（10-bit）场景与读回（P1-1 10-bit 画质评测） ----------

func makeP010Textured(_ w: Int, _ h: Int, shift: Int, square: Bool) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                 attrs as CFDictionary, &pb)
    guard rc == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    func v10(_ v8: Double) -> UInt16 {
        UInt16(max(64, min(940, 64 + (v8 - 16) * 876 / 219))) << 6
    }
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0) / 2
        let p = yBase.assumingMemoryBound(to: UInt16.self)
        if square {
            for y in 0..<h { for x in 0..<w { p[y * stride + x] = v10(qualityTexture(x, y)) } }
            for y in 440..<640 {
                for x in 600..<800 { p[y * stride + x + shift] = v10(qualityTexture(x + 700, y + 1300)) }
            }
        } else {
            for y in 0..<h { for x in 0..<w { p[y * stride + x] = v10(qualityTexture(x - shift, y)) } }
        }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1) / 2
        let p = uvBase.assumingMemoryBound(to: UInt16.self)
        for y in 0..<(h / 2) { for x in 0..<(w / 2) { p[y * stride + x] = 512 << 6 } }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

/// 读 P010 亮度，归一化到 0..255（与 8-bit 的 PSNR 可比）
func lumaFromP010(_ pb: CVPixelBuffer) -> [Double] {
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var out = [Double](repeating: 0, count: w * h)
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return out }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
    let p = base.assumingMemoryBound(to: UInt16.self)
    for y in 0..<h { for x in 0..<w {
        let v10 = Double(p[y * stride + x] >> 6)
        out[y * w + x] = max(0, min(255, (v10 - 64) * 255 / 876))
    } }
    return out
}

// ---------- P1-3 音画同步校验 ----------

func makeFlatNV12(_ w: Int, _ h: Int, luma: UInt8) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              attrs as CFDictionary, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { memset(p + y * stride, Int32(luma), w) }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

/// 读回落盘文件：返回（最亮视频帧 PTS, 音频脉冲 PTS）
func probeAVSync(url: URL) -> (video: Double, audio: Double)? {
    let asset = AVURLAsset(url: url)
    guard let vTrack = asset.tracks(withMediaType: .video).first,
          let aTrack = asset.tracks(withMediaType: .audio).first,
          let reader = try? AVAssetReader(asset: asset) else { return nil }
    let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ])
    let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVNumberOfChannelsKey: 2,
        AVSampleRateKey: 48000,
    ])
    reader.add(vOut); reader.add(aOut)
    guard reader.startReading() else { return nil }

    var bestLuma = -1.0, videoPTS = 0.0
    while let sb = vOut.copyNextSampleBuffer() {
        guard let px = CMSampleBufferGetImageBuffer(sb) else { continue }
        CVPixelBufferLockBaseAddress(px, .readOnly)
        var sum = 0.0, n = 0.0
        if let base = CVPixelBufferGetBaseAddressOfPlane(px, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
            let p = base.assumingMemoryBound(to: UInt8.self)
            for y in Swift.stride(from: 0, to: CVPixelBufferGetHeightOfPlane(px, 0), by: 16) {
                for x in Swift.stride(from: 0, to: CVPixelBufferGetWidthOfPlane(px, 0), by: 16) {
                    sum += Double(p[y * stride + x]); n += 1
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(px, .readOnly)
        let mean = n > 0 ? sum / n : 0
        if mean > bestLuma { bestLuma = mean; videoPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) }
    }

    var bestAmp = 0.0, audioPTS = 0.0
    while let sb = aOut.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
        var length = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let p = ptr else { continue }
        let count = length / MemoryLayout<Float>.size
        let buf = UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: Float.self), count: count)
        let basePTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        for i in Swift.stride(from: 0, to: count, by: 2) {
            let v = abs(Double(buf[i]))
            if v > bestAmp { bestAmp = v; audioPTS = basePTS + Double(i / 2) / 48000.0 }
        }
    }
    return (videoPTS, audioPTS)
}

// ---------- P1-4：重复帧 / 切镜阈值校准 ----------

struct XorShift {
    var s: UInt64
    mutating func next() -> UInt64 {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return s
    }
    mutating func normal() -> Double {          // 近似 N(0,1)：4 个均匀和
        var acc = 0.0
        for _ in 0..<4 { acc += Double(next() % 10_000) / 10_000.0 }
        return (acc - 2.0) * 1.732
    }
}

func makeNoisyNV12(_ w: Int, _ h: Int, shift: Int, sigma: Double, seed: UInt64,
                   invert: Bool = false, flat: Double? = nil) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              attrs as CFDictionary, &pb) == kCVReturnSuccess, let buf = pb else { return nil }
    CVPixelBufferLockBaseAddress(buf, [])
    var rng = XorShift(s: seed == 0 ? 0x9E3779B97F4A7C15 : seed)
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yBase.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                var v: Double
                if let f = flat { v = f } else {
                    v = qualityTexture(x - shift, y)
                    if invert { v = 16 + 219 - (v - 16) }
                }
                if sigma > 0 { v += rng.normal() * sigma }
                p[y * stride + x] = UInt8(max(16, min(235, v.rounded())))
            }
        }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * h / 2)
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

func psnrLuma(_ a: [Double], _ b: [Double]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var mse = 0.0
    for i in 0..<a.count { let d = a[i] - b[i]; mse += d * d }
    mse /= Double(a.count)
    if mse < 1e-9 { return 99 }
    return 10 * log10(255.0 * 255.0 / mse)
}

func lumaFromNV12(_ pb: CVPixelBuffer) -> [Double] {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    var out = [Double](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { out[y * w + x] = Double(p[y * stride + x]) } }
    return out
}

func lumaFromBGRA(_ pb: CVPixelBuffer) -> [Double] {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
    var out = [Double](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { out[y * w + x] = Double(p[y * stride + x * 4]) } }
    return out
}

let args = Array(CommandLine.arguments.dropFirst())
let cmd = args.first ?? "help"

switch cmd {
case "probe":
    print("== FlowLight 能力探测（会真实试跑一帧） ==")
    let t0 = Date()
    let report = CapabilityProbe.run()
    print(report.summary())
    print(String(format: "耗时 %.1fs", Date().timeIntervalSince(t0)))

case "llfi":
    print("== LLFI 实测（本机） ==")
    for (w, h) in [(1280, 720), (1920, 1080)] {
        for m in [2, 4] {
            let r = CapabilityProbe.probeLLFI(width: w, height: h, multiplier: m, iterations: 5)
            let label = "\(w)x\(h) \(m)×"
            if r.ok {
                print(String(format: "  %-16@ %6.2f ms/次  (%.1f 次/秒)", label as NSString, r.ms, 1000 / r.ms))
            } else {
                print("  \(label)  FAIL: \(r.error ?? "")")
            }
        }
    }

case "plan":
    print("== FrameRatePlanner 示例（LLFI：整数倍；MetalFlow：有理倍率） ==")
    let sources: [Double] = [24, 25, 30, 60]
    let displays: [Double] = [60, 120, 144, 160]
    print("LLFI（2×/4×）：")
    for s in sources {
        for d in displays {
            let p = FrameRatePlanner.plan(sourceFPS: s, displayHz: d,
                                          capability: .integerOnly(maxMultiplier: 4))
            let flag = p.isPassthrough ? "直通" : "\(p.integerMultiplier ?? 0)×"
            let j = p.judderFree ? "✓" : "✗"
            print("  \(Int(s))fps @ \(Int(d))Hz -> \(flag) \(Int(p.targetFPS.rounded()))fps \(j)  \(p.note ?? "")")
        }
    }
    print("MetalFlow（有理倍率）：")
    for s in sources {
        for d in displays {
            let p = FrameRatePlanner.plan(sourceFPS: s, displayHz: d,
                                          capability: .rational(maxTargetFPS: 120))
            print("  \(Int(s))fps @ \(Int(d))Hz -> \(String(format: "%.2f", p.ratio))× -> \(Int(p.targetFPS.rounded()))fps  \(p.note ?? "")")
        }
    }


case "flowtest":
    print("== MetalFlow 端到端（NV12 → VTOpticalFlow → warp_blend → BGRA）==")
    for (w, h) in [(1920, 1080), (3840, 2160)] {
        let backend = MetalFlowBackend()
        let phases: [Float] = [0.5]
        let fmt = VideoFormat(width: w, height: h, nominalFPS: 30, pixelFormat: .nv12)
        do {
            try backend.prepare(InterpolationConfig(width: w, height: h, pixelFormat: .nv12, phases: phases, multiplier: 2))
        } catch { print("  \(w)x\(h) prepare 失败: \(error)"); continue }
        guard let a = makeNV12(w, h, shift: 0, format: fmt), let b = makeNV12(w, h, shift: 8, format: fmt) else { continue }
        let prev = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: a)
        let cur = FramePacket(id: 2, pts: CMTime(value: 1, timescale: 30), hostTime: 0, format: fmt, buffer: b)
        var times: [Double] = []
        var outLuma = 0.0
        for _ in 0..<6 {
            let outs = backend.dequeueOutputs(1)
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            let t0 = MonotonicClock.now()
            backend.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in
                if case .failure(let e) = r { err = e }
                sem.signal()
            }
            sem.wait()
            let ms = (MonotonicClock.now() - t0) * 1000
            if let err { print("  \(w)x\(h) 失败: \(err)"); break }
            times.append(ms)
            outLuma = meanLumaBGRA(outs[0])
        }
        backend.teardown()
        if times.count >= 2 {
            let m = times.dropFirst().reduce(0, +) / Double(times.count - 1)
            print(String(format: "  %dx%d: %.1f ms/帧（含 NV12→RGBAh + 光流 + warp） 输出均值 %.0f", w, h, m, outLuma))
        }
    }

case "metalfx":
    print("== MetalFX Spatial 超分真放大（SDR bgra8 / HDR rgba16Float linear，含输出校验）==")
    // 纹理直测：填已知色 → 放大 → 读回中心像素，确认真放大非零、非黑
    if let dev = MTLCreateSystemDefaultDevice(), let up = MetalFXUpscaler(device: dev),
       let q = dev.makeCommandQueue() {
        func tex(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            d.storageMode = .shared
            return dev.makeTexture(descriptor: d)
        }
        let cases: [(Int, Int, Int, Int, MTLPixelFormat, String)] = [
            (1920, 1080, 2560, 1440, .bgra8Unorm, "SDR"),
            (1920, 1080, 3840, 2160, .bgra8Unorm, "SDR"),
            (1280, 720, 2560, 1440, .bgra8Unorm, "SDR"),
            (1920, 1080, 2560, 1440, .rgba16Float, "HDR"),
            (1920, 1080, 3840, 2160, .rgba16Float, "HDR"),
        ]
        for (iw, ih, ow, oh, fmt, label) in cases {
            guard let src = tex(iw, ih, fmt), let dst = tex(ow, oh, fmt) else {
                print("  \(label) \(iw)x\(ih) → \(ow)x\(oh): 纹理创建失败"); continue
            }
            // 输入填棋盘格（左半亮右半暗），输出先清零，读回验证
            if fmt == .bgra8Unorm {
                var px = [UInt8](repeating: 0, count: iw * ih * 4)
                for y in 0..<ih { for x in 0..<iw {
                    let v: UInt8 = ((x / 64) + (y / 64)) % 2 == 0 ? 220 : 40
                    let i = (y * iw + x) * 4; px[i] = v; px[i+1] = v; px[i+2] = v; px[i+3] = 255
                } }
                src.replace(region: MTLRegionMake2D(0, 0, iw, ih), mipmapLevel: 0,
                            withBytes: px, bytesPerRow: iw * 4)
            } else {
                var px = [Float16](repeating: 0, count: iw * ih * 4)
                for y in 0..<ih { for x in 0..<iw {
                    let v: Float16 = ((x / 64) + (y / 64)) % 2 == 0 ? 2.0 : 0.25  // 高光 >1
                    let i = (y * iw + x) * 4; px[i] = v; px[i+1] = v; px[i+2] = v; px[i+3] = 1
                } }
                src.replace(region: MTLRegionMake2D(0, 0, iw, ih), mipmapLevel: 0,
                            withBytes: px, bytesPerRow: iw * 8)
            }
            var times: [Double] = []
            var ok = true
            for i in 0..<12 {
                guard let cb = q.makeCommandBuffer() else { ok = false; break }
                let t0 = MonotonicClock.now()
                if !up.encode(input: src, output: dst, in: cb) { ok = false; break }
                cb.commit(); cb.waitUntilCompleted()
                if cb.status != .completed { ok = false; break }
                if i >= 2 { times.append((MonotonicClock.now() - t0) * 1000) }
            }
            // 读回左上亮块中心与右下区域均值
            var readback = "?"
            if fmt == .bgra8Unorm {
                var out = [UInt8](repeating: 0, count: ow * oh * 4)
                dst.getBytes(&out, bytesPerRow: ow * 4, from: MTLRegionMake2D(0, 0, ow, oh), mipmapLevel: 0)
                let c = ((oh / 32) * ow + ow / 32) * 4
                readback = "中心亮块 B=\(out[c])"
                if out[c] < 100 { ok = false }
            } else {
                var out = [Float16](repeating: 0, count: ow * oh * 4)
                dst.getBytes(&out, bytesPerRow: ow * 8, from: MTLRegionMake2D(0, 0, ow, oh), mipmapLevel: 0)
                let c = ((oh / 32) * ow + ow / 32) * 4
                readback = String(format: "中心亮块 R=%.2f", Double(out[c]))
                if out[c] < 1.0 { ok = false }
            }
            let sorted = times.sorted()
            let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            print(String(format: "  %@ %dx%d → %dx%d: %@ p50 %.2f ms · %@",
                         label, iw, ih, ow, oh, ok ? "OK" : "FAIL", p50, readback))
        }
    }
    guard let up = MetalFXUpscaler() else { print("  MetalFX 不可用"); break }
    for (iw, ih, ow, oh) in [(1920, 1080, 3840, 2160), (1280, 720, 2560, 1440)] {
        func mk(_ w: Int, _ h: Int) -> CVPixelBuffer? {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            return pb
        }
        guard let src = mk(iw, ih), let dst = mk(ow, oh) else { continue }
        _ = up.upscale(source: src, destination: dst)   // warmup
        var t = 0.0
        let n = 5
        for _ in 0..<n {
            let t0 = MonotonicClock.now()
            _ = up.upscale(source: src, destination: dst)
            t += MonotonicClock.now() - t0
        }
        print(String(format: "  %dx%d → %dx%d: %.2f ms", iw, ih, ow, oh, t / Double(n) * 1000))
    }


case "recordtest":
    print("== Recorder 落盘测试（1080p30 × 60 帧）==")
    let fmt = VideoFormat(width: 1920, height: 1080, nominalFPS: 30, pixelFormat: .nv12)
    for codec in Recorder.Codec.allCases {
        let url = URL(fileURLWithPath: "/tmp/flowlight-recordtest-\(codec.rawValue).\(codec.fileExtension)")
        try? FileManager.default.removeItem(at: url)
        let rec = Recorder()
        do {
            try rec.start(Recorder.Config(codec: codec, bitrateMbps: 60, width: 1920, height: 1080, fps: 30, url: url))
        } catch { print("  \(codec.label): start 失败 \(error)"); continue }
        for i in 0..<60 {
            guard let buf = makeNV12(1920, 1080, shift: i, format: fmt) else { break }
            let p = FramePacket(id: UInt64(i + 1), pts: CMTime(value: Int64(i), timescale: 30), hostTime: 0, format: fmt, buffer: buf)
            rec.append(p)
            usleep(8000)
        }
        let sem = DispatchSemaphore(value: 0)
        var done: Result<URL, FLError>?
        rec.finish { r in done = r; sem.signal() }
        sem.wait()
        switch done {
        case .success(let u):
            let size = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? Int64) ?? 0
            print("  \(codec.label): OK \(size / 1024) KB  \(u.lastPathComponent)")
        case .failure(let e): print("  \(codec.label): 失败 \(e)")
        case nil: print("  \(codec.label): 无结果")
        }
    }
    // BGRA 帧（MetalFlow 的显示输出格式）录制测试
    do {
        let url = URL(fileURLWithPath: "/tmp/flowlight-recordtest-bgra.mp4")
        try? FileManager.default.removeItem(at: url)
        let rec = Recorder()
        let fmt = VideoFormat(width: 1920, height: 1080, nominalFPS: 30, pixelFormat: .bgra8)
        try rec.start(Recorder.Config(codec: .hevc, bitrateMbps: 60, width: 1920, height: 1080, fps: 30, url: url, includeAudio: false, pixelFormat: .bgra8))
        for i in 0..<30 {
            guard let buf = makeBGRA(1920, 1080, shift: i) else { break }
            rec.append(FramePacket(id: UInt64(i + 1), pts: CMTime(value: Int64(i), timescale: 30), hostTime: 0, format: fmt, buffer: buf))
            usleep(8000)
        }
        let sem = DispatchSemaphore(value: 0)
        var done: Result<URL, FLError>?
        rec.finish { r in done = r; sem.signal() }
        sem.wait()
        if case .success(let u) = done {
            let size = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? Int64) ?? 0
            print("  BGRA 帧（显示输出）: OK \(size / 1024) KB  \(u.lastPathComponent)")
        } else { print("  BGRA 帧（显示输出）: 失败") }
    } catch { print("  BGRA 录制 start 失败: \(error)") }


case "audiotest":
    print("== AudioPipeline 测试（AVAudioEngine + 源节点 + 环形缓冲，440Hz 正弦）==")
    guard let pipe = AudioPipeline(clock: AVSyncClock(videoDelay: 1.0 / 30.0)) else { print("  init 失败"); break }
    do { try pipe.start() } catch { print("  engine start 失败: \(error)"); break }
    var sumSq: Double = 0
    var nSamples = 0
    let tapLock = NSLock()
    pipe.installOutputTap { buf in
        guard let ch = buf.floatChannelData else { return }
        tapLock.lock()
        for i in 0..<Int(buf.frameLength) { let v = Double(ch[0][i]); sumSq += v * v }
        nSamples += Int(buf.frameLength)
        tapLock.unlock()
    }
    // 以 10ms 为块推 1 秒 440Hz 正弦（幅度 0.2）
    let sr = 48000.0
    var phase = 0.0
    for _ in 0..<100 {
        var chunk = [Float](repeating: 0, count: 480 * 2)
        for f in 0..<480 {
            let v = Float(sin(phase) * 0.2)
            phase += 2.0 * .pi * 440.0 / sr
            chunk[f * 2] = v; chunk[f * 2 + 1] = v
        }
        pipe.push(chunk)
        usleep(10000)
    }
    usleep(150000)
    let st = pipe.snapshot()
    pipe.stop()
    tapLock.lock()
    let rms = nSamples > 0 ? sqrt(sumSq / Double(nSamples)) : 0
    let n = nSamples
    tapLock.unlock()
    print(String(format: "  推入 %.0f 样本 · 渲染 %.0f 帧 · underrun %llu · overrun %llu · 占用 %.1fms · 输出 RMS %.3f（%d 采样）",
                 Double(st.pushedSamples), Double(st.playedFrames), st.underruns, st.overruns, st.occupancyMs, rms, n))


case "quality":
    print("== 画质评测：1080p 平移 8px（GT = 中间 4px）==")
    let W = 1920, H = 1080
    let fmt = VideoFormat(width: W, height: H, nominalFPS: 30, pixelFormat: .nv12)
    guard let f0 = makeShiftedFrame(W, H, shift: 0, format: fmt),
          let f1 = makeShiftedFrame(W, H, shift: 8, format: fmt),
          let gtBuf = makeShiftedFrame(W, H, shift: 4, format: fmt) else { print("frame nil"); break }
    let gt = lumaFromNV12(gtBuf)
    let a = lumaFromNV12(f0), b = lumaFromNV12(f1)
    // 基线：线性混合
    var blend = [Double](repeating: 0, count: W * H)
    for i in 0..<blend.count { blend[i] = 0.5 * (a[i] + b[i]) }
    print(String(format: "  参考 上一帧        PSNR %.2f dB", psnrLuma(a, gt)))
    print(String(format: "  参考 下一帧        PSNR %.2f dB", psnrLuma(b, gt)))
    print(String(format: "  基线 线性混合      PSNR %.2f dB", psnrLuma(blend, gt)))

    let prev = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: f0)
    let cur = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt, buffer: f1)
    let phases: [Float] = [0.5]

    // LLFI
    do {
        let be = LLFIBackend()
        try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
        let outs = be.dequeueOutputs(1)
        let sem = DispatchSemaphore(value: 0)
        var res: Result<InterpolationResult, FLError>?
        be.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
        sem.wait()
        be.teardown()
        if case .success(let r)? = res, let frame = r.frames.first {
            print(String(format: "  LLFI 2×            PSNR %.2f dB", psnrLuma(lumaFromNV12(frame.buffer), gt)))
        } else { print("  LLFI 失败") }
    } catch { print("  LLFI prepare 失败: \(error)") }

    // MetalFlow
    do {
        let be = MetalFlowBackend()
        try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
        let outs = be.dequeueOutputs(1)
        let sem = DispatchSemaphore(value: 0)
        var res: Result<InterpolationResult, FLError>?
        be.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
        sem.wait()
        be.teardown()
        if case .success(let r)? = res, let frame = r.frames.first {
            // 参数扫描：sigma / confMin 对 PSNR 的影响
            let gtFull0 = gt.map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
            for (sg, cm) in [(2.0, 0.02), (4.0, 0.02), (8.0, 0.02), (2.0, 0.005), (4.0, 0.005), (1e6, 0.0)] {
                let be2 = MetalFlowBackend()
                be2.sigma = Float(sg); be2.confMin = Float(cm)
                try? be2.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
                let outs2 = be2.dequeueOutputs(1)
                let sem2 = DispatchSemaphore(value: 0)
                var res2: Result<InterpolationResult, FLError>?
                be2.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs2)) { r in res2 = r; sem2.signal() }
                sem2.wait(); be2.teardown()
                if case .success(let r2)? = res2, let f2 = r2.frames.first {
                    let tag = sg > 1e5 ? "conf=1" : String(format: "sigma=%.0f confMin=%.3f", sg, cm)
                    print(String(format: "    sweep %-24@ PSNR %.2f dB", tag as NSString, psnrLuma(lumaFromBGRA(f2.buffer), gtFull0)))
                }
            }
            // MetalFlow 输出是 BGRA（全范围 RGB），GT 是有限范围 Y → 先换算到同一范围再比
            let gtFull = gt.map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
            let outL = lumaFromBGRA(frame.buffer)
            print(String(format: "  MetalFlow 2×       PSNR %.2f dB", psnrLuma(outL, gtFull)))
            let base = 540 * W + 900
            print("    debug  out:", (0..<5).map { Int(outL[base + $0]) }, " gt:", (0..<5).map { Int(gtFull[base + $0]) },
                  " prev:", (0..<5).map { Int((a[base + $0] - 16) * 255 / 219) }, " cur:", (0..<5).map { Int((b[base + $0] - 16) * 255 / 219) })
        } else { print("  MetalFlow 失败") }
    } catch { print("  MetalFlow prepare 失败: \(error)") }


    // 场景 2：静态背景 + 前景方块平移（遮挡/显露）
    print("== 画质评测 2：静态纹理背景 + 前景方块右移 8px（遮挡场景）==")
    if let q0 = makeSquareFrame(W, H, shift: 0), let q1 = makeSquareFrame(W, H, shift: 8), let qg = makeSquareFrame(W, H, shift: 4) {
        let gt2 = lumaFromNV12(qg)
        let a2 = lumaFromNV12(q0), b2 = lumaFromNV12(q1)
        var bl2 = [Double](repeating: 0, count: W * H)
        for i in 0..<bl2.count { bl2[i] = 0.5 * (a2[i] + b2[i]) }
        print(String(format: "  基线 线性混合      PSNR %.2f dB", psnrLuma(bl2, gt2)))
        let pv2 = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: q0)
        let cu2 = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt, buffer: q1)
        do {
            let be = LLFIBackend()
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
            let outs = be.dequeueOutputs(1); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv2, current: cu2, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait(); be.teardown()
            if case .success(let r)? = res, let f = r.frames.first {
                print(String(format: "  LLFI 2×            PSNR %.2f dB", psnrLuma(lumaFromNV12(f.buffer), gt2)))
            }
        } catch { print("  LLFI 失败: \(error)") }
        do {
            let be = MetalFlowBackend()
            be.debugDumpFlow = true
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
            let outs = be.dequeueOutputs(1); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv2, current: cu2, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait()
            let flowDump = be.lastFlow
            be.teardown()
            if let fd = flowDump {
                let row = 540 * fd.h / H
                let c0 = 70, c1 = 86
                var fx: [String] = [], bx: [String] = []
                for c in c0..<c1 {
                    fx.append(String(format: "%.2f", fd.fwd[(row * fd.w + c) * 2]))
                    bx.append(String(format: "%.2f", fd.bwd[(row * fd.w + c) * 2]))
                }
                print("    flow 网格 \(fd.w)x\(fd.h) · 行 \(row)（y=540）· 格子 \(c0)..\(c1 - 1)（x = \(c0 * 8)..\(c1 * 8 - 1)）· 1 格 = 8 全分辨率像素")
                print("      fwd.x:", fx.joined(separator: " "))
                print("      bwd.x:", bx.joined(separator: " "))
            }
            if case .success(let r)? = res, let f = r.frames.first {
                let gtFull = gt2.map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
                let outL = lumaFromBGRA(f.buffer)
                print(String(format: "  MetalFlow 2×       PSNR %.2f dB", psnrLuma(outL, gtFull)))
                // 分区诊断：方块内部 / 边界带（±12px）/ 远处背景
                var inner: [Double] = [], band: [Double] = [], far: [Double] = []
                var gi: [Double] = [], gb: [Double] = [], gf: [Double] = []
                for y in 0..<H { for x in 0..<W {
                    let i = y * W + x
                    let inX = x >= 604 && x < 804, inY = y >= 440 && y < 640
                    let d = min(min(abs(x - 604), abs(x - 804)), min(abs(y - 440), abs(y - 640)))
                    if inX && inY && d > 12 { inner.append(outL[i]); gi.append(gtFull[i]) }
                    else if d <= 12 { band.append(outL[i]); gb.append(gtFull[i]) }
                    else if !(inX && inY) { far.append(outL[i]); gf.append(gtFull[i]) }
                } }
                print(String(format: "    └ 方块内部 %.2f dB · 边界带 %.2f dB · 远处背景 %.2f dB",
                             psnrLuma(inner, gi), psnrLuma(band, gb), psnrLuma(far, gf)))
                // 左边界剖面（y=540，x=596..616）
                let y0 = 540
                let xs = Array(596...615)
                print("    左边界剖面 x=596..615")
                print("      gt :", xs.map { Int(gtFull[y0 * W + $0]) })
                print("      out:", xs.map { Int(outL[y0 * W + $0]) })
                print("      prv:", xs.map { Int((a2[y0 * W + $0] - 16) * 255 / 219) })
                print("      cur:", xs.map { Int((b2[y0 * W + $0] - 16) * 255 / 219) })
            }
        } catch { print("  MetalFlow 失败: \(error)") }
    }


    // 场景 3：带纹理的前景方块（真实内容）
    print("== 画质评测 3：带纹理前景方块右移 8px（遮挡场景 · 真实内容）==")
    if let s0 = makeTexturedSquareFrame(W, H, shift: 0), let s1 = makeTexturedSquareFrame(W, H, shift: 8),
       let sg3 = makeTexturedSquareFrame(W, H, shift: 4) {
        let gt3 = lumaFromNV12(sg3), a3 = lumaFromNV12(s0), b3 = lumaFromNV12(s1)
        var bl3 = [Double](repeating: 0, count: W * H)
        for i in 0..<bl3.count { bl3[i] = 0.5 * (a3[i] + b3[i]) }
        print(String(format: "  基线 线性混合      PSNR %.2f dB", psnrLuma(bl3, gt3)))
        let pv3 = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: s0)
        let cu3 = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt, buffer: s1)
        do {
            let be = LLFIBackend()
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
            let outs = be.dequeueOutputs(1); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv3, current: cu3, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait(); be.teardown()
            if case .success(let r)? = res, let f = r.frames.first {
                print(String(format: "  LLFI 2×            PSNR %.2f dB", psnrLuma(lumaFromNV12(f.buffer), gt3)))
            }
        } catch { print("  LLFI 失败: \(error)") }
        do {
            let be = MetalFlowBackend()
            be.debugDumpFlow = true
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: 2))
            let outs = be.dequeueOutputs(1); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv3, current: cu3, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait()
            let fd = be.lastFlow
            be.teardown()
            if let fd {
                let row = 540 * fd.h / H
                var fx: [String] = [], bx: [String] = []
                for c in 70..<86 {
                    fx.append(String(format: "%.2f", fd.fwd[(row * fd.w + c) * 2]))
                    bx.append(String(format: "%.2f", fd.bwd[(row * fd.w + c) * 2]))
                }
                print("    flow fwd.x(70..85):", fx.joined(separator: " "))
                print("    flow bwd.x(70..85):", bx.joined(separator: " "))
            }
            if case .success(let r)? = res, let f = r.frames.first {
                let gtFull = gt3.map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
                let outL = lumaFromBGRA(f.buffer)
                print(String(format: "  MetalFlow 2×       PSNR %.2f dB", psnrLuma(outL, gtFull)))
                var inner: [Double] = [], band: [Double] = [], far: [Double] = []
                var gi: [Double] = [], gb: [Double] = [], gf: [Double] = []
                for y in 0..<H { for x in 0..<W {
                    let i = y * W + x
                    let inX = x >= 604 && x < 804, inY = y >= 440 && y < 640
                    let d = min(min(abs(x - 604), abs(x - 804)), min(abs(y - 440), abs(y - 640)))
                    if inX && inY && d > 12 { inner.append(outL[i]); gi.append(gtFull[i]) }
                    else if d <= 12 { band.append(outL[i]); gb.append(gtFull[i]) }
                    else if !(inX && inY) { far.append(outL[i]); gf.append(gtFull[i]) }
                } }
                print(String(format: "    └ 方块内部 %.2f dB · 边界带 %.2f dB · 远处背景 %.2f dB",
                             psnrLuma(inner, gi), psnrLuma(band, gb), psnrLuma(far, gf)))
            }
        } catch { print("  MetalFlow 失败: \(error)") }
    }



    // 场景 4：背景平移 12px + 静止字幕（4× 三相位，字幕带单独报 PSNR）
    print("== 画质评测 4：背景平移 12px + 静止字幕（4× 鬼影回归）==")
    if let s0 = makeSubtitleFrame(W, H, shift: 0), let s1 = makeSubtitleFrame(W, H, shift: 12) {
        let phases4: [Float] = [0.25, 0.5, 0.75]
        let pv4 = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: s0)
        let cu4 = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt, buffer: s1)
        do {
            let be = MetalFlowBackend()
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases4, multiplier: 4))
            let outs = be.dequeueOutputs(3); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv4, current: cu4, phases: phases4, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait(); be.teardown()
            if case .success(let r)? = res {
                for (i, f) in r.frames.enumerated() {
                    let gtShift = [3, 6, 9][i]
                    if let g = makeSubtitleFrame(W, H, shift: gtShift) {
                        let gtFull = lumaFromNV12(g).map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
                        let outL = lumaFromBGRA(f.buffer)
                        var band: [Double] = [], gb: [Double] = []
                        for y in 890..<1010 { for x in 450..<1470 {
                            band.append(outL[y * W + x]); gb.append(gtFull[y * W + x])
                        } }
                        print(String(format: "  MetalFlow 4× t=%.2f  全图 %.2f dB · 字幕带 %.2f dB",
                                     phases4[i], psnrLuma(outL, gtFull), psnrLuma(band, gb)))
                    }
                }
            }
        } catch { print("  MetalFlow 失败: \(error)") }
    }

    // 场景 5：细描边字幕 + 噪声 + 背景平移 16px（真字幕抽风回归，2027-01-02）
    print("== 画质评测 5：细描边字幕+噪声 背景平移 16px（4×）==")
    if let s0 = makeSubtitleFrame(W, H, shift: 0, style: 1, noiseSeed: 1),
       let s1 = makeSubtitleFrame(W, H, shift: 16, style: 1, noiseSeed: 2) {
        let phases5: [Float] = [0.25, 0.5, 0.75]
        let pv5 = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: s0)
        let cu5 = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt, buffer: s1)
        do {
            let be = MetalFlowBackend()
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases5, multiplier: 4))
            let outs = be.dequeueOutputs(3); let sem = DispatchSemaphore(value: 0); var res: Result<InterpolationResult, FLError>?
            be.submit(InterpolationRequest(previous: pv5, current: cu5, phases: phases5, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait(); be.teardown()
            if case .success(let r)? = res {
                for (i, f) in r.frames.enumerated() {
                    let gtShift = [4, 8, 12][i]
                    if let g = makeSubtitleFrame(W, H, shift: gtShift, style: 1, noiseSeed: -1) {
                        let gtFull = lumaFromNV12(g).map { min(255.0, max(0.0, ($0 - 16.0) * 255.0 / 219.0)) }
                        let outL = lumaFromBGRA(f.buffer)
                        var band: [Double] = [], gb: [Double] = []
                        for y in 890..<1010 { for x in 450..<1470 {
                            band.append(outL[y * W + x]); gb.append(gtFull[y * W + x])
                        } }
                        print(String(format: "  MetalFlow 4× t=%.2f  全图 %.2f dB · 字幕带 %.2f dB",
                                     phases5[i], psnrLuma(outL, gtFull), psnrLuma(band, gb)))
                    }
                }
            }
        } catch { print("  MetalFlow 失败: \(error)") }
    }

case "quality10":
    print("== 画质评测（10-bit P010 路径）：平移 8px + 带纹理遮挡 ==")
    let W = 1920, H = 1080
    let phases: [Float] = [0.5]
    let fmt10 = VideoFormat(width: W, height: H, nominalFPS: 30, pixelFormat: .p010)
    for (label, square) in [("平移 8px", false), ("遮挡（带纹理）", true)] {
        guard let a = makeP010Textured(W, H, shift: 0, square: square),
              let b = makeP010Textured(W, H, shift: 8, square: square),
              let g = makeP010Textured(W, H, shift: 4, square: square) else { print("  造帧失败"); continue }
        let gt = lumaFromP010(g)
        let la = lumaFromP010(a), lb = lumaFromP010(b)
        var bl = [Double](repeating: 0, count: W * H)
        for i in 0..<bl.count { bl[i] = 0.5 * (la[i] + lb[i]) }
        print("  \(label)：基线线性混合 PSNR \(String(format: "%.2f", psnrLuma(bl, gt))) dB")
        let pv = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt10, buffer: a)
        let cu = FramePacket(id: 2, pts: CMTime(value: 2, timescale: 30), hostTime: 0, format: fmt10, buffer: b)
        do {
            let be = MetalFlowBackend()
            try be.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .p010, phases: phases, multiplier: 2))
            let outs = be.dequeueOutputs(1)
            let sem = DispatchSemaphore(value: 0)
            var res: Result<InterpolationResult, FLError>?
            let t0 = MonotonicClock.now()
            be.submit(InterpolationRequest(previous: pv, current: cu, phases: phases, outputs: outs)) { r in res = r; sem.signal() }
            sem.wait()
            let ms = (MonotonicClock.now() - t0) * 1000
            be.teardown()
            if case .success(let r)? = res, let f = r.frames.first {
                let outL = lumaFromP010(f.buffer)
                print(String(format: "    MetalFlow 10-bit PSNR %.2f dB  （%.1f ms）", psnrLuma(outL, gt), ms))
                let dbg = 540 * W + 900
                print("    dbg  gt:", (0..<4).map { Int(gt[dbg + $0]) }, " out:", (0..<4).map { Int(outL[dbg + $0]) },
                      " prev:", (0..<4).map { Int(la[dbg + $0]) }, " cur:", (0..<4).map { Int(lb[dbg + $0]) })
                print(String(format: "    mean gt %.1f · out %.1f", gt.reduce(0,+)/Double(gt.count), outL.reduce(0,+)/Double(outL.count)))
                var inner: [Double] = [], band: [Double] = [], far: [Double] = []
                var gi: [Double] = [], gb: [Double] = [], gf: [Double] = []
                for y in 0..<H { for x in 0..<W {
                    let i = y * W + x
                    let inX = x >= 604 && x < 804, inY = y >= 440 && y < 640
                    let d = min(min(abs(x - 604), abs(x - 804)), min(abs(y - 440), abs(y - 640)))
                    if inX && inY && d > 12 { inner.append(outL[i]); gi.append(gt[i]) }
                    else if d <= 12 { band.append(outL[i]); gb.append(gt[i]) }
                    else if !(inX && inY) { far.append(outL[i]); gf.append(gt[i]) }
                } }
                if square {
                    print(String(format: "    └ 方块内部 %.2f dB · 边界带 %.2f dB · 远处背景 %.2f dB",
                                 psnrLuma(inner, gi), psnrLuma(band, gb), psnrLuma(far, gf)))
                }
            } else { print("    MetalFlow 失败") }
        } catch { print("    MetalFlow 失败: \(error)") }
    }


case "avsync":
    print("== 录制音画同步校验（闪光帧 vs 音频脉冲，均发生在 t=1.000s）==")
    for useHostTime in [false, true] {
        let url = URL(fileURLWithPath: "/tmp/flowlight-avsync-\(useHostTime ? "host" : "counter").mp4")
        try? FileManager.default.removeItem(at: url)
        let rec = Recorder()
        let cfg = Recorder.Config(codec: .hevc, bitrateMbps: 20, width: 1920, height: 1080, fps: 30,
                                  url: url, includeAudio: true, pixelFormat: .nv12)
        do { try rec.start(cfg) } catch { print("  start 失败 \(error)"); continue }
        let t0 = MonotonicClock.now()
        let fmt = VideoFormat(width: 1920, height: 1080, nominalFPS: 30, pixelFormat: .nv12)
        // 音频：3 秒，第一块比视频晚 15ms 到（模拟采集缓冲延迟），t=1.0s 处一个脉冲
        let sr = 48000.0, chunk = 480, audioStart = 0.015, clickAt = 1.0
        // 按真实节奏喂（每 10ms 一块音频；每 3 块一帧视频），否则 writer 会丢帧
        for j in 0..<300 {
            if j % 3 == 0 {
                let k = j / 3
                if let pb = makeFlatNV12(1920, 1080, luma: k == 30 ? 235 : 100) {
                    let pts = CMTime(value: Int64(1000 + k), timescale: 30)      // 故意加 1000 偏移，测相对化
                    let host = MonotonicClock.ticks(fromSeconds: t0 + Double(k) / 30.0)
                    rec.append(FramePacket(id: UInt64(k), pts: pts, hostTime: host, format: fmt, buffer: pb))
                }
            }
            var buf = [Float](repeating: 0, count: chunk * 2)
            let chunkT = audioStart + Double(j * chunk) / sr
            let idx = Int((clickAt - chunkT) * sr)
            if idx >= 0 && idx < chunk { buf[idx * 2] = 0.9; buf[idx * 2 + 1] = 0.9 }
            let host = useHostTime ? MonotonicClock.ticks(fromSeconds: t0 + chunkT) : 0
            rec.appendAudio(buf, hostTime: host)
            usleep(10000)
        }
        let st = rec.status()
        print("    写入：视频 \(st.frames) 帧 · 丢 \(st.dropped) · 音频 \(rec.written().audioFrames) 帧")
        let sem = DispatchSemaphore(value: 0)
        var done: Result<URL, FLError>?
        rec.finish { r in done = r; sem.signal() }
        sem.wait()
        if case .failure(let e) = done { print("  finish 失败: \(e)"); continue }
        if let r = probeAVSync(url: url) {
            let d = (r.audio - r.video) * 1000
            let label = useHostTime ? "hostTime 对齐（新）" : "样本计数（旧）"
            print(String(format: "  %@：视频闪光 %.3fs · 音频脉冲 %.3fs · 偏移 %+.1f ms", label, r.video, r.audio, d))
        } else { print("  读回失败") }
        try? FileManager.default.removeItem(at: url)
    }


case "segtest":
    print("== 自动分段 + .partial 恢复（P1-3）==")
    let dir = URL(fileURLWithPath: "/tmp/fl-segtest")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("rec.mp4")
    let rec = Recorder()
    let fmt = VideoFormat(width: 1280, height: 720, nominalFPS: 30, pixelFormat: .nv12)
    do {
        try rec.start(Recorder.Config(codec: .hevc, bitrateMbps: 10, width: 1280, height: 720, fps: 30,
                                      url: url, includeAudio: false, pixelFormat: .nv12, segmentSeconds: 1.0))
    } catch { print("  start 失败 \(error)"); break }
    var finished: [String] = []
    rec.onSegmentFinished = { u in finished.append(u.lastPathComponent) }
    let t0 = MonotonicClock.now()
    for k in 0..<100 {                       // 3.3 秒，按 30fps 节拍
        guard let pb = makeFlatNV12(1280, 720, luma: UInt8(80 + k % 60)) else { break }
        let host = MonotonicClock.nowNanos()
        rec.append(FramePacket(id: UInt64(k), pts: CMTime(value: Int64(k), timescale: 30),
                               hostTime: host, format: fmt, buffer: pb))
        let due = t0 + Double(k + 1) / 30.0
        let now = MonotonicClock.now()
        if due > now { usleep(UInt32((due - now) * 1e6)) }
    }
    let sem = DispatchSemaphore(value: 0)
    rec.finish { _ in sem.signal() }
    sem.wait()
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    let movs = files.filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    print("  分段结果（segmentSeconds=1.0，录 3.3s）：\(movs.count) 个文件")
    for f in movs {
        let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        print("    \(f.lastPathComponent)  \(sz / 1024) KB")
    }
    print("  onSegmentFinished 回调：\(finished)")
    // .partial 恢复
    let fake = dir.appendingPathComponent("FlowLight_crash_hevc.mp4.partial")
    FileManager.default.createFile(atPath: fake.path, contents: Data(repeating: 7, count: 4096))
    let rec2 = Recorder.recoverLeftovers(in: dir)
    print("  recoverLeftovers → \(rec2.map { "\($0.name) (\($0.bytes) B)" })")
    print("  recovered/ 下：\((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("recovered").path)) ?? [])")
    try? FileManager.default.removeItem(at: dir)


case "capcache":
    print("== 能力探测缓存（P1-5，按 OS build + GPU）==")
    CapabilityCache.invalidate()
    var t0 = MonotonicClock.now()
    let (r1, c1) = CapabilityCache.cachedOrRun()
    let ms1 = (MonotonicClock.now() - t0) * 1000
    t0 = MonotonicClock.now()
    let (r2, c2) = CapabilityCache.cachedOrRun()
    let ms2 = (MonotonicClock.now() - t0) * 1000
    print(String(format: "  第一次：%@ %.0f ms（fromCache=%@）", c1 ? "缓存" : "实跑", ms1, c1 ? "true" : "false"))
    print(String(format: "  第二次：%@ %.1f ms（fromCache=%@）", c2 ? "缓存" : "实跑", ms2, c2 ? "true" : "false"))
    print("  缓存文件：\(CapabilityCache.fileURL(osBuild: r1.osBuild, gpu: r1.gpu).lastPathComponent)")
    print("  LLFI 1080p: \(r2.llfi["1920x1080"]?.ok == true ? "OK" : "FAIL") · OpticalFlow 4K: \(r2.opticalFlow["3840x2160"]?.ok == true ? "OK" : "FAIL") · MetalFX: \(r2.metalFXSpatial)")


case "thresholds":
    print("== 重复帧 / 切镜阈值校准（P1-4，1080p NV12，稀疏网格 64×36）==")
    let W = 1920, H = 1080
    func mad(_ a: CVPixelBuffer, _ b: CVPixelBuffer, block: Int) -> Double {
        FrameAnalysis.mad(a, b, gridWidth: 64, gridHeight: 36, block: block) ?? -1
    }
    var rows: [(String, CVPixelBuffer?, CVPixelBuffer?)] = []
    rows.append(("完全相同（真重复帧）", makeNoisyNV12(W, H, shift: 0, sigma: 0, seed: 1),
                                     makeNoisyNV12(W, H, shift: 0, sigma: 0, seed: 2)))
    rows.append(("同内容 + 噪声 σ=2", makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 11),
                                 makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 22)))
    rows.append(("同内容 + 噪声 σ=4", makeNoisyNV12(W, H, shift: 0, sigma: 4, seed: 33),
                                 makeNoisyNV12(W, H, shift: 0, sigma: 4, seed: 44)))
    rows.append(("慢速运动 1px", makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 55),
                              makeNoisyNV12(W, H, shift: 1, sigma: 2, seed: 66)))
    rows.append(("慢速运动 2px", makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 77),
                              makeNoisyNV12(W, H, shift: 2, sigma: 2, seed: 88)))
    rows.append(("快速运动 8px", makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 99),
                              makeNoisyNV12(W, H, shift: 8, sigma: 2, seed: 111)))
    rows.append(("切镜（不同画面）", makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 123),
                                  makeNoisyNV12(W, H, shift: 0, sigma: 2, seed: 456, invert: true)))
    rows.append(("切镜（灰→白）", makeNoisyNV12(W, H, shift: 0, sigma: 0, seed: 7, flat: 100),
                                makeNoisyNV12(W, H, shift: 0, sigma: 0, seed: 8, flat: 220)))
    print(String(format: "  %-22@ %8@ %8@   %@", "场景" as NSString, "MAD(点)" as NSString, "MAD(4×4)" as NSString, "判定(4×4)" as NSString))
    for (label, a, b) in rows {
        guard let a, let b else { continue }
        let m1 = mad(a, b, block: 1), m4 = mad(a, b, block: 4)
        let verdict = m4 < FrameAnalysis.duplicateThreshold ? "重复帧" : (m4 > FrameAnalysis.sceneCutThreshold ? "切镜" : "正常")
        print(String(format: "  %-22@ %8.2f %8.2f   %@", label as NSString, m1, m4, verdict as NSString))
    }
    print("  当前阈值：重复帧 < \(FrameAnalysis.duplicateThreshold) · 切镜 > \(FrameAnalysis.sceneCutThreshold) · 块大小 \(FrameAnalysis.blockSize)")


case "flowtest10":
    print("== MetalFlow 端到端（10-bit P010）==")
    for (w, h) in [(1920, 1080), (3840, 2160)] {
        let backend = MetalFlowBackend()
        let phases: [Float] = [0.5]
        let fmt = VideoFormat(width: w, height: h, nominalFPS: 30, pixelFormat: .p010, color: .hdrPQ)
        do {
            try backend.prepare(InterpolationConfig(width: w, height: h, pixelFormat: .p010, phases: phases, multiplier: 2))
        } catch { print("  \(w)x\(h) prepare 失败: \(error)"); continue }
        guard let a = makeP010Textured(w, h, shift: 0, square: false),
              let b = makeP010Textured(w, h, shift: 8, square: false) else { continue }
        let prev = FramePacket(id: 1, pts: CMTime(value: 0, timescale: 30), hostTime: 0, format: fmt, buffer: a)
        let cur = FramePacket(id: 2, pts: CMTime(value: 1, timescale: 30), hostTime: 0, format: fmt, buffer: b)
        var times: [Double] = []
        for _ in 0..<6 {
            let outs = backend.dequeueOutputs(1)
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            let t0 = MonotonicClock.now()
            backend.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in
                if case .failure(let e) = r { err = e }
                sem.signal()
            }
            sem.wait()
            if let err { print("  \(w)x\(h) 失败: \(err)"); break }
            times.append((MonotonicClock.now() - t0) * 1000)
        }
        backend.teardown()
        if times.count >= 2 {
            let m = times.dropFirst().reduce(0, +) / Double(times.count - 1)
            print(String(format: "  %dx%d: %.1f ms/帧（P010→RGBAh + 光流 + warp10）", w, h, m))
        }
    }


case "reuse":
    print("== 复用同一个 VTFrameProcessor（endSession 后再 startSession）==")
    let r1 = CapabilityProbe.probeLLFI(width: 1920, height: 1080, multiplier: 2, iterations: 1)
    print("  first :", r1.ok, r1.ms, r1.error ?? "")
    let r2 = CapabilityProbe.probeLLFI(width: 1920, height: 1080, multiplier: 2, iterations: 1)
    print("  second:", r2.ok, r2.ms, r2.error ?? "")


case "rate":
    // 用法：flowlight-bench rate <llfi|metal> <w> <h> <srcFPS> <mult> [seconds]
    let mode = args.count > 1 ? args[1] : "llfi"
    let W = args.count > 2 ? Int(args[2]) ?? 1920 : 1920
    let H = args.count > 3 ? Int(args[3]) ?? 1080 : 1080
    let srcFPS = args.count > 4 ? Double(args[4]) ?? 30 : 30
    let mult = args.count > 5 ? Int(args[5]) ?? 2 : 2
    let secs = args.count > 6 ? Double(args[6]) ?? 3 : 3
    let paceMs: Double = args.count > 7 ? (Double(args[7]) ?? -1) : -1   // -1=按源帧率节拍；0=背靠背
    let warmMode: String = args.count > 8 ? args[8] : ""                 // gpu / cpu / qos / ""（保温实验）
    if warmMode == "qos" { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) }
    let phases = FrameRatePlanner.phases(multiplier: mult)
    let fmt = VideoFormat(width: W, height: H, nominalFPS: srcFPS, pixelFormat: .nv12)
    let budgetMs = 1000.0 / (srcFPS * Double(mult))
    print(String(format: "== 吞吐测试：%@ %dx%d 源 %.0ffps ×%d → 目标 %.0ffps（每帧预算 %.2fms）==", mode, W, H, srcFPS, mult, srcFPS * Double(mult), budgetMs))
    let backend: InterpolationBackend
    if mode == "llfi" {
        let b = LLFIBackend()
        do { try b.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: mult)) }
        catch { print("  prepare 失败: \(error)"); break }
        backend = b
    } else {
        let b = MetalFlowBackend()
        do { try b.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .nv12, phases: phases, multiplier: mult)) }
        catch { print("  prepare 失败: \(error)"); break }
        backend = b
    }
    guard let f0 = makeNV12(W, H, shift: 0, format: fmt), let f1 = makeNV12(W, H, shift: 8, format: fmt) else { break }
    let prev = FramePacket(id: 1, pts: CMTime(value: 0, timescale: Int32(srcFPS)), hostTime: 0, format: fmt, buffer: f0)
    let cur = FramePacket(id: 2, pts: CMTime(value: 1, timescale: Int32(srcFPS)), hostTime: 0, format: fmt, buffer: f1)
    let n = Int(srcFPS * secs)
    var lat: [Double] = []
    var work: [Double] = []   // submit → 回调进入
    var wake: [Double] = []   // 回调进入 → 调用线程醒来
    let interval = 1.0 / srcFPS
    let warm: KeepWarm? = (warmMode.isEmpty || warmMode == "qos") ? nil : KeepWarm(mode: warmMode)
    let start = MonotonicClock.now()
    for i in 0..<n {
        let outs = backend.dequeueOutputs(phases.count)
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        var tCb = 0.0
        let t0 = MonotonicClock.now()
        backend.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in
            tCb = MonotonicClock.now()
            if case .failure(let e) = r { err = e }
            sem.signal()
        }
        sem.wait()
        let t1 = MonotonicClock.now()
        let ms = (t1 - t0) * 1000
        if let err { print("  失败: \(err)"); break }
        lat.append(ms)
        work.append((tCb - t0) * 1000)
        wake.append((t1 - tCb) * 1000)
        if paceMs < 0 {
            let due = start + Double(i + 1) * interval
            let now = MonotonicClock.now()
            if due > now { usleep(UInt32((due - now) * 1e6)) }
        } else if paceMs > 0 {
            usleep(UInt32(paceMs * 1000))
        }
    }
    warm?.shutdown()
    backend.teardown()
    let sorted = lat.sorted()
    let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    let late = lat.filter { $0 > budgetMs }.count
    var paceLabel = paceMs < 0 ? "按节拍" : (paceMs == 0 ? "背靠背" : "固定间隔 \(Int(paceMs))ms")
    if !warmMode.isEmpty { paceLabel += (warmMode == "qos" ? " +高QoS" : " +保温(\(warmMode))") }
    print(String(format: "  [%@] 提交 %d 次 · p50 %.2fms · p95 %.2fms · max %.2fms · 超预算 %d 次", paceLabel, lat.count, p50, p95, sorted.last ?? 0, late))
    let w1 = work.sorted(), w2 = wake.sorted()
    if !w1.isEmpty {
        print(String(format: "    └ 分解：处理 %.2fms + 线程唤醒 %.2fms（p50）", w1[w1.count / 2], w2[w2.count / 2]))
    }


case "modes":
    let cur = DisplayModeController.currentMode()
    print("== 显示模式 ==")
    print("  当前: \(cur?.pixelWidth ?? 0)x\(cur?.pixelHeight ?? 0) @ \(String(format: "%.1f", cur?.refreshRate ?? 0))Hz")
    let infos = DisplayModeController.modes().filter { $0.width == cur?.pixelWidth && $0.height == cur?.pixelHeight }
    let rs = Set(infos.map { Int($0.refresh.rounded()) }).sorted()
    print("  同分辨率可选刷新率:", rs)
    for target in [24.0, 30.0, 60.0] {
        if let m = DisplayModeController.bestMode(for: target) {
            print(String(format: "  目标 %.0ffps → 建议切 %.0fHz", target, m.refreshRate))
        } else {
            print(String(format: "  目标 %.0ffps → 当前刷新率已可用", target))
        }
    }


case "hdrperf":
    print("== HDR P010 1080p 顺序帧插帧耗时（真实管线模拟）==")
    do {
        let W = 1920, H = 1080, phases: [Float] = [0.5]
        let fmt = VideoFormat(width: W, height: H, nominalFPS: 30, pixelFormat: .p010, color: .hdrPQ)
        let backend = MetalFlowBackend()
        try backend.prepare(InterpolationConfig(width: W, height: H, pixelFormat: .p010, phases: phases, multiplier: 2))
        var frames: [CVPixelBuffer] = []
        for i in 0..<16 { if let f = makeP010Textured(W, H, shift: i * 8, square: true) { frames.append(f) } }
        var times: [Double] = []
        for i in 0..<30 {
            let a = frames[i % frames.count], b = frames[(i + 1) % frames.count]
            let prev = FramePacket(id: UInt64(i + 1), pts: CMTime(value: Int64(i), timescale: 30), hostTime: 0, format: fmt, buffer: a)
            let cur = FramePacket(id: UInt64(i + 2), pts: CMTime(value: Int64(i + 1), timescale: 30), hostTime: 0, format: fmt, buffer: b)
            let outs = backend.dequeueOutputs(1)
            let sem = DispatchSemaphore(value: 0)
            var err: Error?
            let t0 = MonotonicClock.now()
            backend.submit(InterpolationRequest(previous: prev, current: cur, phases: phases, outputs: outs)) { r in
                if case .failure(let e) = r { err = e }
                sem.signal()
            }
            sem.wait()
            if let err { print("  失败: \(err)"); break }
            times.append((MonotonicClock.now() - t0) * 1000)
        }
        backend.teardown()
        let warm = Array(times.dropFirst(3)).sorted()
        if !warm.isEmpty {
            print(String(format: "  n=%d p50 %.1f ms · p99 %.1f ms · min %.1f · max %.1f", warm.count, warm[warm.count/2], warm[min(warm.count-1, Int(Double(warm.count)*0.99))], warm.first!, warm.last!))
        }
    } catch { print("  prepare 失败: \(error)") }

case "help", "--help", "-h":
    print("""
    flowlight-bench —— FlowLight 基准 / 探针
      probe       能力探测（LLFI / OpticalFlow / FRC / MetalFX），真实试跑一帧
      llfi        LLFI 720p/1080p × 2×/4× 实测
      plan        FrameRatePlanner 示例表
      flowtest    MetalFlow 端到端（1080p / 4K）耗时
      metalfx     MetalFX 真放大（SDR/HDR，含输出校验）耗时
      recordtest  Recorder 落盘（HEVC / ProRes HQ / 422 / BGRA 帧）
      audiotest   AudioPipeline 播放链路（440Hz 正弦 → tap 测 RMS）
      quality     画质评测（8-bit：平移 / 遮挡 / 带纹理遮挡 + 分区诊断 + flow 网格）
      quality10   画质评测（10-bit P010 路径）
      rate <llfi|metal> <w> <h> <srcFPS> <mult> [sec] [paceMs] [cpu|gpu|qos]  吞吐/延迟
      avsync      录制音画同步（闪光帧 vs 音频脉冲）
      segtest     自动分段 + .partial 崩溃恢复
      capcache    能力探测缓存（冷跑 vs 命中）
      thresholds  重复帧/切镜阈值校准表
      modes       显示模式 / 刷新率匹配建议
      reuse       VTFrameProcessor 复用验证（历史）
    """)

default:
    print("未知命令：\(cmd)。试试 help")
}

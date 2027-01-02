import CoreMedia
import CoreVideo
import Foundation

/// 没有采集卡时用的合成源：1080p NV12，水平滚动条纹 + 移动方块（用于验证全链路）。
public final class TestPatternSource: CaptureSource {
    public let id = "test-pattern"
    public let displayName = "测试图案（无采集卡）"
    public let kind: CaptureKind = .testPattern
    public let availableFormats: [VideoFormat] = [
        VideoFormat(width: 1920, height: 1080, nominalFPS: 30, pixelFormat: .nv12),
        VideoFormat(width: 1920, height: 1080, nominalFPS: 60, pixelFormat: .nv12),
        VideoFormat(width: 3840, height: 2160, nominalFPS: 30, pixelFormat: .nv12),   // 4K 路径（MetalFlow）
        VideoFormat(width: 1280, height: 720, nominalFPS: 30, pixelFormat: .nv12),    // 720p（MetalFX 放大演示）
        VideoFormat(width: 1920, height: 1080, nominalFPS: 30, pixelFormat: .p010, color: .hdrPQ),  // FR-09：10-bit HDR
    ]
    public var onFrame: ((FramePacket) -> Void)?
    public var onEvent: ((CaptureEvent) -> Void)?

    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "flowlight.capture.testpattern", qos: .userInteractive)
    private var frameIndex: Int64 = 0
    private var format: VideoFormat?
    private var uvTemplate: [UInt16] = []
    private var hdrTemplate: [UInt16] = []   // HDR 静态模板整帧（渐变+高光块），逐帧 memcpy
    private var hdrTemplateSize: (Int, Int) = (0, 0)

    public init() {}

    public func start(format: VideoFormat) throws {
        stop()
        self.format = format
        frameIndex = 0
        let interval = 1.0 / format.nominalFPS
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
        onEvent?(.started)
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        onEvent?(.stopped)
    }

    private func tick() {
        guard let format else { return }
        let w = format.width, h = format.height
        if format.pixelFormat == .p010 { tickP010(format); return }
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     attrs as CFDictionary, &pb)
        guard rc == kCVReturnSuccess, let buffer = pb else { return }

        CVPixelBufferLockBaseAddress(buffer, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let offset = Int((frameIndex * 2) % 256)
            // 一行模板：滚动条纹
            var row = [UInt8](repeating: 0, count: w)
            for x in 0..<w { row[x] = UInt8((x + offset) & 0xFF) }
            for y in 0..<h {
                memcpy(yPtr + y * stride, row, w)
            }
            // 冒烟：FL_TEST_BARS=1 上下各 140px 黑边（验自动黑边裁剪，不落盘）
            if ProcessInfo.processInfo.environment["FL_TEST_BARS"] != nil {
                let bar = 140
                for y in 0..<min(bar, h) { memset(yPtr + y * stride, 16, w) }
                for y in max(bar, h - bar)..<h { memset(yPtr + y * stride, 16, w) }
            }
            // 移动方块（亮度 235，16 的边距）
            let size = 160
            let bx = Int((frameIndex * 4) % Int64(max(1, w - size)))
            let by = Int((frameIndex * 2) % Int64(max(1, h - size)))
            for y in by..<min(by + size, h) {
                memset(yPtr + y * stride + bx, 235, min(size, w - bx))
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            memset(uvBase, 128, stride * h / 2)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let pts = CMTime(value: frameIndex, timescale: Int32(format.nominalFPS))
        let packet = FramePacket(id: UInt64(frameIndex + 1), pts: pts,
                                 hostTime: MonotonicClock.nowNanos(),
                                 format: format, buffer: buffer)
        frameIndex += 1
        onFrame?(packet)
    }

    /// 尼特 → P010 有限范围 Y 码值（PQ 编码，10-bit << 6 存 16-bit）
    private static func pqCode(nits: Double) -> UInt16 {
        let m1 = 0.1593017578125, m2 = 78.84375
        let c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
        let y = pow(min(max(nits, 0), 10000) / 10000.0, m1)
        let pq = pow((c1 + c2 * y) / (1 + c3 * y), m2)
        let code = 64 + pq * 876
        return UInt16(min(940, max(64, code.rounded()))) << 6
    }

    /// HDR 观感模板：上 55% 横向渐变 0→1000nit，下 45% 高光块
    /// 50 / 100 / 203（参考白）/ 400 / 1000 / 2000 / 4000 nit，UV 中性灰。
    /// 人工看：203 块应与 SDR 白接近，400 以上逐级更亮，调峰值时高块先被软肩压。
    private func buildHDRTemplate(w: Int, h: Int) {
        hdrTemplateSize = (w, h)
        hdrTemplate = [UInt16](repeating: 0, count: w * h)
        let gradH = h * 55 / 100
        var gradRow = [UInt16](repeating: 0, count: w)
        for x in 0..<w {
            // 对数渐变：暗部细节也看得见
            let t = Double(x) / Double(max(1, w - 1))
            gradRow[x] = Self.pqCode(nits: 1000 * pow(t, 2.2))
        }
        for y in 0..<gradH {
            hdrTemplate.replaceSubrange(y * w..<(y + 1) * w, with: gradRow)
        }
        let levels: [Double] = [50, 100, 203, 400, 1000, 2000, 4000]
        var blockRow = [UInt16](repeating: 0, count: w)
        for x in 0..<w {
            let idx = min(levels.count - 1, x * levels.count / w)
            // 块间 4px 黑分隔
            let blockW = w / levels.count
            blockRow[x] = (x % blockW) < 4 ? Self.pqCode(nits: 0) : Self.pqCode(nits: levels[idx])
        }
        for y in gradH..<h {
            hdrTemplate.replaceSubrange(y * w..<(y + 1) * w, with: blockRow)
        }
    }

    /// FR-09：10-bit（P010）HDR 测试图案：渐变+高光块模板 + 移动参考白方块，UV = 512。
    private func tickP010(_ format: VideoFormat) {
        let w = format.width, h = format.height
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                     kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                     attrs as CFDictionary, &pb)
        guard rc == kCVReturnSuccess, let buffer = pb else { return }
        if hdrTemplateSize != (w, h) { buildHDRTemplate(w: w, h: h) }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let p = yBase.assumingMemoryBound(to: UInt16.self)
            let strideWords = stride / 2
            hdrTemplate.withUnsafeBufferPointer { base in
                // 渐变区横向滚动（否则近静止帧被判重复、跳过插帧，看不出插帧效果）
                let gradH = h * 55 / 100
                let off = Int((frameIndex * 16) % Int64(w))
                for y in 0..<gradH {
                    let row = base.baseAddress! + y * w
                    memcpy(p + y * strideWords, row + off, (w - off) * 2)
                    if off > 0 { memcpy(p + y * strideWords + (w - off), row, off * 2) }
                }
                for y in gradH..<h { memcpy(p + y * strideWords, base.baseAddress! + y * w, w * 2) }
            }
            // 移动方块（203nit 参考白）：验证插帧不拖影 + 与下方 203 块同亮
            // 速度 12px/帧：4px 时局部运动被 MAD 稀释、多数帧对被判重复跳过插帧（出帧 37fps）
            let size = 140
            let bx = Int((frameIndex * 12) % Int64(max(1, w - size)))
            let by = Int((frameIndex * 6) % Int64(max(1, h * 55 / 100 - size)))
            let code = Self.pqCode(nits: 203)
            for y in by..<min(by + size, h) {
                for x in bx..<min(bx + size, w) { p[y * strideWords + x] = code }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let p = uvBase.assumingMemoryBound(to: UInt16.self)
            // 一次建模板，逐行 memcpy（避免每帧 100 万次循环）
            if uvTemplate.count != w { uvTemplate = [UInt16](repeating: 512 << 6, count: w) }
            let rowBytes = w * 2
            for y in 0..<(h / 2) { memcpy(p + y * (stride / 2), uvTemplate, rowBytes) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let pts = CMTime(value: frameIndex, timescale: Int32(format.nominalFPS))
        let packet = FramePacket(id: UInt64(frameIndex + 1), pts: pts,
                                 hostTime: MonotonicClock.nowNanos(), format: format, buffer: buffer)
        frameIndex += 1
        onFrame?(packet)
    }
}

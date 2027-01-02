import CoreVideo
import Foundation

/// 裁剪模式：原始（关闭）/ 自动黑边 / 手动比例 / 全幅填满显示区。
/// 裁剪在呈现层做（插帧之后）：光流与字幕锁定跑的仍是全幅帧，不受影响；
/// 录制/回溯/截图走像素裁剪拷贝（见 PixelBufferCrop），矩形在录制开始时锁定。
public enum CropMode: String, Codable, Sendable, CaseIterable {
    case off          // 原始全幅，不裁
    case auto         // 自动识别黑边（letterbox / pillarbox）
    case ratio16x9
    case ratio4x3
    case fill         // 全幅：裁到显示区宽高比，填满不留边

    public var label: String {
        switch self {
        case .off: return "原始（不裁剪）"
        case .auto: return "自动黑边"
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .fill: return "全幅填满"
        }
    }
}

/// 裁剪矩形（源像素坐标）。x/y/width/height 一律偶数：NV12/P010 色度平面
/// 是半分辨率，奇数偏移会让色度错位半像素。
public struct CropRect: Equatable, Sendable, Codable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public static func full(width: Int, height: Int) -> CropRect {
        CropRect(x: 0, y: 0, width: width, height: height)
    }
    public func isFull(sourceWidth: Int, sourceHeight: Int) -> Bool {
        x == 0 && y == 0 && width == sourceWidth && height == sourceHeight
    }
    /// 归一化 UV（origin, size），带半纹素内缩：采样不越过裁剪边界取到黑边像素。
    public func uvRect(sourceWidth: Int, sourceHeight: Int) -> SIMD4<Float> {
        guard sourceWidth > 0, sourceHeight > 0 else { return SIMD4(0, 0, 1, 1) }
        let w = Float(sourceWidth), h = Float(sourceHeight)
        return SIMD4((Float(x) + 0.5) / w, (Float(y) + 0.5) / h,
                     max(0, Float(width) - 1) / w, max(0, Float(height) - 1) / h)
    }
    public var label: String { "\(width)×\(height)" }
}

public enum CropGeometry {
    /// 按模式算裁剪矩形。auto 用 detected（未识别到 = 全幅）；
    /// fill 用 targetAspect（显示区宽/高，无效时回退 16:9）。
    public static func rect(mode: CropMode, sourceWidth: Int, sourceHeight: Int,
                            targetAspect: Double = 16.0 / 9.0,
                            detected: CropRect? = nil) -> CropRect {
        let full = CropRect.full(width: sourceWidth, height: sourceHeight)
        guard sourceWidth >= 4, sourceHeight >= 4 else { return full }
        switch mode {
        case .off:
            return full
        case .auto:
            guard let d = detected else { return full }
            return clampedEven(d, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        case .ratio16x9:
            return centerCrop(aspect: 16.0 / 9.0, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        case .ratio4x3:
            return centerCrop(aspect: 4.0 / 3.0, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        case .fill:
            let a = (targetAspect.isFinite && targetAspect > 0.2 && targetAspect < 5)
                ? targetAspect : 16.0 / 9.0
            return centerCrop(aspect: a, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        }
    }

    /// 居中裁到目标宽高比（只裁不拉伸）：源更宽裁左右，源更高裁上下。
    public static func centerCrop(aspect: Double, sourceWidth: Int, sourceHeight: Int) -> CropRect {
        let srcAspect = Double(sourceWidth) / Double(sourceHeight)
        var w = sourceWidth, h = sourceHeight
        if srcAspect > aspect {
            w = Int((Double(sourceHeight) * aspect).rounded())
        } else if srcAspect < aspect {
            h = Int((Double(sourceWidth) / aspect).rounded())
        }
        w = max(2, min(sourceWidth, w)) & ~1
        h = max(2, min(sourceHeight, h)) & ~1
        let x = max(0, (sourceWidth - w) / 2) & ~1
        let y = max(0, (sourceHeight - h) / 2) & ~1
        return CropRect(x: x, y: y, width: w, height: h)
    }

    /// 钳进源内并偶数对齐（向内收，不越界）。
    public static func clampedEven(_ r: CropRect, sourceWidth: Int, sourceHeight: Int) -> CropRect {
        var x = max(0, min(r.x, sourceWidth - 2)) & ~1
        var y = max(0, min(r.y, sourceHeight - 2)) & ~1
        var w = max(2, min(r.width, sourceWidth - x)) & ~1
        var h = max(2, min(r.height, sourceHeight - y)) & ~1
        if w < 2 { x = 0; w = max(2, sourceWidth & ~1) }
        if h < 2 { y = 0; h = max(2, sourceHeight & ~1) }
        return CropRect(x: x, y: y, width: w, height: h)
    }
}

/// 黑边检测：在亮度平面上逐行/逐列采样，找四周近黑带。
/// 行判定用「亮像素占比」而不是均值：字幕若渲染在黑边里，字幕行亮占比
/// 明显高于压缩噪声，会被算作内容保留（不把字幕裁掉）。
public enum BlackBarDetector {
    /// 8-bit 尺度亮度阈值：视频范围黑 = 16，阈值 32 留给压缩噪声/暗部细节。
    public static let brightThreshold: Int = 32
    /// 一行/列里亮像素占比 ≤ 此值算黑带（噪声容忍；字幕行通常 >1%）。
    public static let maxBrightFraction: Double = 0.002
    /// 黑带至少这么厚才裁（像素），防过扫描/边缘暗角误裁。
    public static let minBar: Int = 8
    /// 内容至少保留源的这个比例，防暗场/全黑帧把画面裁没。
    public static let minContentFraction: Double = 0.4

    /// 纯函数版（可单测）：rowBrightFraction[y] / colBrightFraction[x] 为亮占比。
    /// 列占比应只在内容行范围内统计（调用方负责），这里只做边界判定。
    public static func rect(width: Int, height: Int,
                            rowBrightFraction: [Double],
                            colBrightFraction: [Double]) -> CropRect {
        let full = CropRect.full(width: width, height: height)
        guard width >= 4, height >= 4,
              rowBrightFraction.count == height,
              colBrightFraction.count == width else { return full }
        func bounds(_ frac: [Double], _ n: Int) -> (Int, Int) {
            var lo = 0
            while lo < n, frac[lo] <= maxBrightFraction { lo += 1 }
            var hi = n - 1
            while hi >= lo, frac[hi] <= maxBrightFraction { hi -= 1 }
            if hi < lo { return (0, n - 1) }        // 全黑：不裁
            if lo < minBar { lo = 0 }               // 太薄的边不裁
            if n - 1 - hi < minBar { hi = n - 1 }
            return (lo, hi)
        }
        let (top, bottom) = bounds(rowBrightFraction, height)
        let (left, right) = bounds(colBrightFraction, width)
        let r = CropRect(x: left, y: top,
                         width: right - left + 1, height: bottom - top + 1)
        guard Double(r.width) >= Double(width) * minContentFraction,
              Double(r.height) >= Double(height) * minContentFraction else { return full }
        return CropGeometry.clampedEven(r, sourceWidth: width, sourceHeight: height)
    }

    /// 从像素缓冲检测（NV12 / P010 / BGRA）。采样列步长使每行约采 480 点，
    /// 1080p 约 50 万次读，节流在后台队列跑不占采集/呈现。
    public static func detect(_ buffer: CVPixelBuffer) -> CropRect? {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w >= 4, h >= 4 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        let planes = CVPixelBufferGetPlaneCount(buffer)
        // 亮度读取闭包：返回 8-bit 尺度亮度
        let luma: (Int, Int) -> Int
        if planes >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let is10 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            if is10 {
                let p = base.assumingMemoryBound(to: UInt16.self)
                let sw = stride / 2
                luma = { x, y in Int(p[y * sw + x] >> 8) }   // 10-bit<<6 → 8-bit 尺度
            } else {
                let p = base.assumingMemoryBound(to: UInt8.self)
                luma = { x, y in Int(p[y * stride + x]) }
            }
        } else if let base = CVPixelBufferGetBaseAddress(buffer) {
            // BGRA：亮度近似 (B+G+R)/3 足够判黑带
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let p = base.assumingMemoryBound(to: UInt8.self)
            luma = { x, y in
                let o = y * stride + x * 4
                return (Int(p[o]) + Int(p[o + 1]) + Int(p[o + 2])) / 3
            }
        } else {
            return nil
        }
        let xStep = max(1, w / 480)
        let sampledCols = (w + xStep - 1) / xStep
        var rowFrac = [Double](repeating: 0, count: h)
        for y in 0..<h {
            var bright = 0
            var x = 0
            while x < w {
                if luma(x, y) > brightThreshold { bright += 1 }
                x += xStep
            }
            rowFrac[y] = Double(bright) / Double(max(1, sampledCols))
        }
        // 列占比只在内容行内统计（上下黑带不参与，防 pillarbox 被 letterbox 稀释）
        var top = 0
        while top < h, rowFrac[top] <= maxBrightFraction { top += 1 }
        var bottom = h - 1
        while bottom >= top, rowFrac[bottom] <= maxBrightFraction { bottom -= 1 }
        if bottom < top { top = 0; bottom = h - 1 }
        let yStep = max(1, (bottom - top + 1) / 480)
        let sampledRows = (bottom - top + yStep) / yStep
        var colFrac = [Double](repeating: 0, count: w)
        for x in 0..<w {
            var bright = 0
            var y = top
            while y <= bottom {
                if luma(x, y) > brightThreshold { bright += 1 }
                y += yStep
            }
            colFrac[x] = Double(bright) / Double(max(1, sampledRows))
        }
        return rect(width: w, height: h,
                    rowBrightFraction: rowFrac, colBrightFraction: colFrac)
    }
}

/// 自动黑边稳定器：新矩形要连续多次检出才采纳，防暗场/切镜时画面跳动。
/// 扩大（内容变多、黑边变薄）采纳快（防裁掉内容），缩小采纳慢（防暗场误裁）。
public struct CropStabilizer: Sendable {
    public private(set) var current: CropRect?
    private var candidate: CropRect?
    private var candidateCount = 0
    public init() {}

    public mutating func reset() {
        current = nil
        candidate = nil
        candidateCount = 0
    }

    /// 喂一次检测结果；返回采纳后的当前矩形（变化时与旧值不同）。
    @discardableResult
    public mutating func feed(_ detected: CropRect, sourceWidth: Int, sourceHeight: Int) -> CropRect? {
        guard let cur = current else {
            // 首次：连续 2 次一致才采纳（源刚启动/切源时首帧可能未就绪）
            return confirm(detected, needed: 2)
        }
        if Self.close(detected, cur) {
            candidate = nil; candidateCount = 0
            return cur
        }
        let expands = detected.x <= cur.x && detected.y <= cur.y
            && detected.x + detected.width >= cur.x + cur.width
            && detected.y + detected.height >= cur.y + cur.height
        return confirm(detected, needed: expands ? 2 : 4)
    }

    private mutating func confirm(_ detected: CropRect, needed: Int) -> CropRect? {
        if let cand = candidate, Self.close(detected, cand) {
            candidateCount += 1
        } else {
            candidate = detected
            candidateCount = 1
        }
        if candidateCount >= needed {
            current = candidate
            candidate = nil
            candidateCount = 0
        }
        return current
    }

    /// 两矩形各边差 ≤4px 视为同一（检测采样抖动容忍）。
    static func close(_ a: CropRect, _ b: CropRect) -> Bool {
        abs(a.x - b.x) <= 4 && abs(a.y - b.y) <= 4
            && abs(a.width - b.width) <= 4 && abs(a.height - b.height) <= 4
    }
}

/// 像素裁剪拷贝（录制/回溯/截图用）：逐平面 memcpy 行。
/// NV12/P010 色度平面半分辨率，偶数偏移保证色度对齐。
public enum PixelBufferCrop {
    /// 裁一帧；矩形为全幅或不合法时原样返回。
    public static func crop(_ packet: FramePacket, rect: CropRect,
                            pool: CropBufferPool? = nil) -> FramePacket {
        let sw = CVPixelBufferGetWidth(packet.buffer)
        let sh = CVPixelBufferGetHeight(packet.buffer)
        let r = CropGeometry.clampedEven(rect, sourceWidth: sw, sourceHeight: sh)
        if r.isFull(sourceWidth: sw, sourceHeight: sh) { return packet }
        let fmt = CVPixelBufferGetPixelFormatType(packet.buffer)
        guard let out = pool?.makeBuffer(width: r.width, height: r.height, pixelFormat: fmt)
            ?? makeBuffer(width: r.width, height: r.height, pixelFormat: fmt) else { return packet }
        guard copyPlanes(from: packet.buffer, to: out, rect: r) else { return packet }
        var format = packet.format
        format.width = r.width
        format.height = r.height
        return FramePacket(id: packet.id, pts: packet.pts, hostTime: packet.hostTime,
                           format: format, buffer: out, flags: packet.flags)
    }

    static func makeBuffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat,
                                     attrs as CFDictionary, &pb)
        return rc == kCVReturnSuccess ? pb : nil
    }

    static func copyPlanes(from src: CVPixelBuffer, to dst: CVPixelBuffer, rect r: CropRect) -> Bool {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(dst, [])
        }
        let planes = CVPixelBufferGetPlaneCount(src)
        if planes >= 1 {
            for plane in 0..<planes {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { return false }
                let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                let pw = CVPixelBufferGetWidthOfPlane(src, plane)
                let ph = CVPixelBufferGetHeightOfPlane(src, plane)
                let dw = CVPixelBufferGetWidthOfPlane(dst, plane)
                let dh = CVPixelBufferGetHeightOfPlane(dst, plane)
                guard pw > 0, ph > 0, dw > 0, dh > 0 else { return false }
                // 平面内偏移/尺寸按平面与全幅的比例缩放（色度平面为 1/2）
                let sx = r.x * pw / CVPixelBufferGetWidth(src)
                let sy = r.y * ph / CVPixelBufferGetHeight(src)
                // 平面内每像素字节按格式推（stride 带对齐填充，不能拿 stride/宽）
                let fmt = CVPixelBufferGetPixelFormatType(src)
                let is10 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                let bytesPerPixel = plane == 0 ? (is10 ? 2 : 1) : (is10 ? 4 : 2)
                let copyBytes = min(dw, pw - sx) * bytesPerPixel
                let rows = min(dh, ph - sy)
                for row in 0..<rows {
                    memcpy(dBase + row * dStride,
                           sBase + (sy + row) * sStride + sx * bytesPerPixel,
                           copyBytes)
                }
            }
            return true
        }
        // 单平面（BGRA / RGBA16F）
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(dst) else { return false }
        let sStride = CVPixelBufferGetBytesPerRow(src)
        let dStride = CVPixelBufferGetBytesPerRow(dst)
        let sw = CVPixelBufferGetWidth(src)
        let bytesPerPixel = max(1, sStride / max(1, sw))
        // stride 可能带对齐填充：按格式推真实 bpp，避免把填充算进去
        let fmt = CVPixelBufferGetPixelFormatType(src)
        let bpp = fmt == kCVPixelFormatType_32BGRA ? 4
            : fmt == kCVPixelFormatType_64RGBAHalf ? 8 : bytesPerPixel
        let copyBytes = r.width * bpp
        for row in 0..<r.height {
            memcpy(dBase + row * dStride,
                   sBase + (r.y + row) * sStride + r.x * bpp,
                   copyBytes)
        }
        return true
    }
}

/// 裁剪输出缓冲池：录制逐帧裁剪时复用，避免每帧 IOSurface 分配。
/// 尺寸/格式变化时重建池（换源/改裁剪模式）。
public final class CropBufferPool {
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var key = ""
    public init() {}

    func makeBuffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let k = "\(width)x\(height)-\(pixelFormat)"
        if pool == nil || key != k {
            var p: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            let rc = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                             attrs as CFDictionary, &p)
            guard rc == kCVReturnSuccess, let p else {
                pool = nil; key = ""
                return PixelBufferCrop.makeBuffer(width: width, height: height,
                                                  pixelFormat: pixelFormat)
            }
            pool = p
            key = k
        }
        var pb: CVPixelBuffer?
        let rc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool!, &pb)
        if rc != kCVReturnSuccess || pb == nil {
            return PixelBufferCrop.makeBuffer(width: width, height: height,
                                              pixelFormat: pixelFormat)
        }
        return pb
    }
}

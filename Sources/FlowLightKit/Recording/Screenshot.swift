import AppKit
import CoreImage
import CoreVideo
import Foundation

/// P4：当前帧截图（PNG）。用 CoreImage 处理 NV12 / BGRA。
public enum Screenshot {
    public static func save(_ packet: FramePacket, to url: URL) -> Bool {
        let ci = CIImage(cvPixelBuffer: packet.buffer)
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url)
            return true
        } catch {
            return false
        }
    }

    public static func defaultURL(date: Date = Date()) -> URL {
        let fm = FileManager.default
        var base = fm.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        if let override = ProcessInfo.processInfo.environment["FL_SHOT_DIR"] {
            base = URL(fileURLWithPath: override)
        }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        return base.appendingPathComponent("FlowLight")
            .appendingPathComponent("FlowLight_\(df.string(from: date)).png")
    }
}

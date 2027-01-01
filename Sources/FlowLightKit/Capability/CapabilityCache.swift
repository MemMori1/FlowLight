import Foundation

/// P1-5：能力探测结果按「OS build + GPU 型号」缓存（全量探测 ~40s，不能每次启动都跑）。
/// 缓存位置：~/Library/Application Support/FlowLight/capability-<osbuild>-<gpu>.json
public enum CapabilityCache {

    public static func directory() -> URL {
        // 沙箱里写 ~/Library/Application Support 可能被拒 → 允许 FL_SUPPORT_DIR 覆盖（测试/CI 用）
        if let o = ProcessInfo.processInfo.environment["FL_SUPPORT_DIR"] {
            return URL(fileURLWithPath: o)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("FlowLight")
    }

    public static func fileURL(osBuild: String, gpu: String) -> URL {
        let g = gpu.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "/", with: "-")
        return directory().appendingPathComponent("capability-\(osBuild)-\(g).json")
    }

    public static func load(osBuild: String, gpu: String) -> CapabilityReport? {
        let url = fileURL(osBuild: osBuild, gpu: gpu)
        guard let data = try? Data(contentsOf: url),
              let r = try? JSONDecoder().decode(CapabilityReport.self, from: data) else { return nil }
        return r
    }

    @discardableResult
    public static func save(_ report: CapabilityReport) -> Bool {
        let dir = directory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(report) else { return false }
        do {
            try data.write(to: fileURL(osBuild: report.osBuild, gpu: report.gpu))
            return true
        } catch {
            NSLog("FlowLight: 能力缓存写入失败 \(error.localizedDescription)")
            return false
        }
    }

    /// 当前机器（OS build + GPU）的缓存是否可用（默认 7 天内有效）。
    public static func current(maxAge: TimeInterval = 7 * 24 * 3600) -> CapabilityReport? {
        let gpu = CapabilityProbe.gpuName()
        let osBuild = CapabilityProbe.osBuildString()
        guard let r = load(osBuild: osBuild, gpu: gpu) else { return nil }
        if maxAge > 0, Date().timeIntervalSince(r.probedAt) > maxAge { return nil }
        return r
    }

    /// 有缓存用缓存（毫秒级），没有才真跑（~40s）。
    public static func cachedOrRun(maxAge: TimeInterval = 7 * 24 * 3600) -> (report: CapabilityReport, fromCache: Bool) {
        if let c = current(maxAge: maxAge) { return (c, true) }
        let r = CapabilityProbe.run()
        save(r)
        return (r, false)
    }

    public static func invalidate() {
        let gpu = CapabilityProbe.gpuName()
        try? FileManager.default.removeItem(at: fileURL(osBuild: CapabilityProbe.osBuildString(), gpu: gpu))
    }
}

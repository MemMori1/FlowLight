import Foundation

/// FR-19：诊断导出（能力报告 + 设置 + 指标 → 目录 + zip）。
public enum Diagnostics {

    public static func export(capabilityJSON: Data?, settings: AppSettings,
                              metricsText: String, date: Date = Date()) -> URL? {
        let fm = FileManager.default
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HHmmss"
        var base = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        if let override = ProcessInfo.processInfo.environment["FL_DIAG_DIR"] {
            base = URL(fileURLWithPath: override)
        }
        let dir = base.appendingPathComponent("FlowLight-Diagnostics-\(df.string(from: date))")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let cap = capabilityJSON { try cap.write(to: dir.appendingPathComponent("capability.json")) }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(settings).write(to: dir.appendingPathComponent("settings.json"))
            try metricsText.data(using: .utf8)?.write(to: dir.appendingPathComponent("metrics.txt"))
            let info = "FlowLight diagnostics\nOS: \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            try info.data(using: .utf8)?.write(to: dir.appendingPathComponent("README.txt"))
        } catch {
            return nil
        }
        // zip（ditto）
        let zip = dir.appendingPathExtension("zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", dir.path, zip.path]
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 { return zip }
        } catch {}
        return dir
    }
}

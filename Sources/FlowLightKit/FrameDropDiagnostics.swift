import Foundation

/// 持久诊断日志：~/Library/Logs/FlowLight/diagnostics.log
/// 帧率突降事件 + 10 秒心跳统计 + 管线/降级/重规划事件都落这里，
/// 以后排查直接读这个文件（permission.log 只留权限相关）。
/// 带大小轮转（5MB → diagnostics.log.1，只留一份），写失败静默不影响管线。
public enum PersistentDiagnosticsLog {
    /// 异步串行写：调用方在主线程看门狗 tick，同步文件 IO + 轮转检查
    /// 会堵呈现，改后台队列（顺序仍由串行队列保证）。
    private static let queue = DispatchQueue(label: "flowlight.diag.log", qos: .utility)
    private static let maxBytes: UInt64 = 5 * 1024 * 1024

    public static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/FlowLight/diagnostics.log")
    }

    public static func log(_ message: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(fmt.string(from: Date())) pid=\(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        queue.async {
        let url = logURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        // 轮转：超上限把当前文件挪成 .1（覆盖旧 .1），再新建
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64, size > maxBytes {
            let rotated = url.appendingPathExtension("1")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: url, to: rotated)
        }
        guard let data = line.data(using: .utf8) else { return }
        if fm.fileExists(atPath: url.path), let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
        }
    }
}

/// 帧率突降事件判定（纯逻辑，可测）。
/// 1 秒采样：出帧跌破目标 80% 且伴随迟到丢帧，或入帧跌破源帧率 70%，
/// 记一次事件；冷却 10 秒防刷屏；管线启动 10 秒宽限内不记（冷启动抖动）。
public struct FrameDropEventDetector {
    public struct Sample {
        public var inFPS: Double
        public var outFPS: Double
        public var targetFPS: Double
        public var sourceFPS: Double
        public var droppedDelta: UInt64
        public var secondsSinceStart: Double
        public init(inFPS: Double, outFPS: Double, targetFPS: Double,
                    sourceFPS: Double, droppedDelta: UInt64, secondsSinceStart: Double) {
            self.inFPS = inFPS; self.outFPS = outFPS
            self.targetFPS = targetFPS; self.sourceFPS = sourceFPS
            self.droppedDelta = droppedDelta; self.secondsSinceStart = secondsSinceStart
        }
    }

    public enum Reason: String {
        case outputDrop = "output-drop"   // 出帧突降 + 迟到丢帧
        case inputDrop = "input-drop"     // 入帧塌陷（源交付/节流）
        case both = "input+output-drop"
    }

    public var cooldownSeconds: Double = 10
    public var graceSeconds: Double = 10
    private var lastEventAt: Double = -1_000_000

    public init() {}

    /// 返回事件原因；nil = 不记。now 为单调时钟秒。
    public mutating func evaluate(_ s: Sample, now: Double) -> Reason? {
        guard s.secondsSinceStart >= graceSeconds else { return nil }
        guard now - lastEventAt >= cooldownSeconds else { return nil }
        let outputBad = s.targetFPS > 0 && s.outFPS < s.targetFPS * 0.8 && s.droppedDelta >= 5
        let inputBad = s.sourceFPS > 0 && s.inFPS < s.sourceFPS * 0.7
        let reason: Reason?
        switch (inputBad, outputBad) {
        case (true, true): reason = .both
        case (true, false): reason = .inputDrop
        case (false, true): reason = .outputDrop
        case (false, false): reason = nil
        }
        if reason != nil { lastEventAt = now }
        return reason
    }
}

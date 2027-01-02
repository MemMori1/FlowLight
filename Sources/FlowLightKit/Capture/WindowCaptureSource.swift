import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 窗口源过滤 / 尺寸计算（纯函数，可单测）。
public enum WindowSourceFilter {
    /// 最小窗口尺寸（point）：太小的基本是工具条 / 浮层，选了也没意义。
    public static let minWidth: Double = 200
    public static let minHeight: Double = 120

    public static func isEligible(width: Double, height: Double,
                                  processID: pid_t?, ownProcessID: pid_t,
                                  isOnScreen: Bool, hasApp: Bool) -> Bool {
        guard hasApp, isOnScreen else { return false }
        if let pid = processID, pid == ownProcessID { return false }   // 过滤自身窗口（防镜像套娃）
        return width >= minWidth && height >= minHeight
    }

    /// 权限真值：preflight 可能对运行中进程缓存旧状态（授权后仍返回 false），
    /// 而其他应用的窗口标题只有拿到屏幕录制权限才可见 —— 任一成立即视为已授权。
    public static func isPermitted(preflight: Bool, otherWindowTitles: [String?]) -> Bool {
        if preflight { return true }
        return otherWindowTitles.contains {
            !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// point 尺寸 × backing scale → 像素尺寸，取偶数（NV12 要求），并钳到上限内保持宽高比。
    public static func pixelSize(widthPoints: Double, heightPoints: Double, scale: Double,
                                 maxWidth: Int = 3840, maxHeight: Int = 2160) -> (width: Int, height: Int) {
        var w = max(2.0, widthPoints * max(1.0, scale))
        var h = max(2.0, heightPoints * max(1.0, scale))
        let shrink = min(1.0, Double(maxWidth) / w, Double(maxHeight) / h)
        w *= shrink
        h *= shrink
        return (max(2, Int(w) / 2 * 2), max(2, Int(h) / 2 * 2))
    }
}


/// 屏幕录制权限诊断日志：写 ~/Library/Logs/FlowLight/permission.log。
/// 排查「已授权还弹窗」时看 preflight / 窗口标题 / permitted 三个信号的真值，
/// 以及 TCC 是否因旧条目 csreq 与当前签名不匹配而 denied（系统日志
/// "Failed to match existing code requirement" 即此因，需 tccutil reset 后重新授权）。
public enum ScreenPermissionDiagnostics {
    /// 异步串行写：本 log 在采集队列（帧状态每 5 秒）与主线程都会被调用，
    /// 同步文件 IO 会直接堵住帧交付/呈现，是周期卡顿来源之一。
    private static let queue = DispatchQueue(label: "flowlight.perm.log", qos: .utility)
    public static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/FlowLight/permission.log")
    }
    public static func log(_ message: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(fmt.string(from: Date())) pid=\(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        NSLog("FlowLightPerm: %@", message)
        queue.async {
        let url = logURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
        }
    }
}

/// 窗口采集（ScreenCaptureKit，单个软件窗口，desktopIndependentWindow）。
/// 选中某个应用窗口单独走插帧 / MetalFX / HDR / 录制管线；窗口被遮挡也能采到内容。
public final class WindowCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate {
    public let id: String
    public let displayName: String
    public let kind: CaptureKind = .window
    public private(set) var availableFormats: [VideoFormat] = []
    public var onFrame: ((FramePacket) -> Void)?
    public var onEvent: ((CaptureEvent) -> Void)?

    private let window: SCWindow
    /// 采集是否带鼠标光标（showsCursor 取反）。改动需重建流才生效。
    public let hideCursor: Bool
    private var stream: SCStream?
    private var currentFormat: VideoFormat?
    private var nextID: UInt64 = 1
    private var interruptedNotified = false
    private var sizeMismatchLogged = false
    // SCK 帧状态计数（全屏节流诊断）：complete/idle/blank/suspended 每 5 秒落日志。
    // 原生全屏空间里源窗口离屏时 complete 骤降、idle/suspended 占满，即入帧个位数真凶。
    private var statusCounts: [String: Int] = [:]
    private var lastStatusLogAt = Date()
    private let queue = DispatchQueue(label: "flowlight.capture.window", qos: .userInteractive)

    public init(window: SCWindow, hideCursor: Bool = true) {
        self.window = window
        self.hideCursor = hideCursor
        self.id = "window-\(window.windowID)"
        let app = window.owningApplication?.applicationName ?? "未知应用"
        let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = title.isEmpty || title == app ? app : "\(app) · \(title)"
        super.init()
        let scale = Double(NSScreen.main?.backingScaleFactor ?? 2)
        let px = WindowSourceFilter.pixelSize(widthPoints: Double(window.frame.width),
                                              heightPoints: Double(window.frame.height),
                                              scale: scale)
        // 名义 30fps：窗口源的卖点就是插帧（30→60）；minimumFrameInterval 同步钳到 30。
        availableFormats = [VideoFormat(width: px.width, height: px.height, nominalFPS: 30, pixelFormat: .nv12)]
    }

    /// fetchWindows 用窗口标题确认过的授权状态（preflight 缓存旧值时靠它兜底）。
    /// 一旦观察到已授权，本进程内保持 true（sticky）：授权不会在运行中被系统
    /// 静默撤销到需要反复弹窗的程度，避免标题暂时为空时误报未授权再弹窗。
    private static let permissionLock = NSLock()
    private static var titlePermissionObserved = false
    private static var didRequestAccess = false

    /// 每进程最多向系统发一次屏幕录制权限请求（CGRequestScreenCaptureAccess）。
    /// 已授权绝不请求；未授权也只请求一次，避免选源/启动路径反复弹系统窗。
    public static func requestAccessOnce() {
        if hasPermission() {
            ScreenPermissionDiagnostics.log("requestAccessOnce: already permitted, skip")
            return
        }
        permissionLock.lock()
        let already = didRequestAccess
        didRequestAccess = true
        permissionLock.unlock()
        if already {
            ScreenPermissionDiagnostics.log("requestAccessOnce: already requested this process, skip")
            return
        }
        ScreenPermissionDiagnostics.log("requestAccessOnce: CGRequestScreenCaptureAccess()")
        _ = CGRequestScreenCaptureAccess()
    }

    /// 枚举可采集的窗口（异步）：过滤自身窗口、桌面窗口、太小窗口；按面积从大到小。
    /// completion 第二个参数为是否有屏幕录制权限：preflight 或其他应用窗口标题非空
    /// （标题只有有权限才拿得到；自身窗口标题不算，避免误报）。
    public static func fetchWindows(_ completion: @escaping ([SCWindow], Bool) -> Void) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            let all = content?.windows ?? []
            let windows = all.filter { w in
                WindowSourceFilter.isEligible(width: Double(w.frame.width),
                                              height: Double(w.frame.height),
                                              processID: w.owningApplication?.processID,
                                              ownProcessID: ownPID,
                                              isOnScreen: w.isOnScreen,
                                              hasApp: w.owningApplication != nil)
            }.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
            let otherTitles = all
                .filter { $0.owningApplication?.processID != ownPID }
                .map { $0.title }
            let preflight = CGPreflightScreenCaptureAccess()
            let titledCount = otherTitles.filter {
                !(($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.count
            let permitted = WindowSourceFilter.isPermitted(
                preflight: preflight, otherWindowTitles: otherTitles)
            permissionLock.lock()
            if permitted { titlePermissionObserved = true }
            let sticky = titlePermissionObserved
            permissionLock.unlock()
            ScreenPermissionDiagnostics.log(
                "fetchWindows preflight=\(preflight) allWindows=\(all.count) eligible=\(windows.count) otherTitles=\(otherTitles.count) titled=\(titledCount) permitted=\(permitted) sticky=\(sticky) error=\(error?.localizedDescription ?? "nil") bundle=\(Bundle.main.bundlePath)")
            DispatchQueue.main.async { completion(windows, permitted) }
        }
    }

    public static func hasPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        permissionLock.lock()
        defer { permissionLock.unlock() }
        return titlePermissionObserved
    }

    public func start(format: VideoFormat) throws {
        guard Self.hasPermission() else {
            ScreenPermissionDiagnostics.log("WindowCaptureSource.start: no permission")
            Self.requestAccessOnce()
            throw FLError.permissionDenied("屏幕录制")
        }
        let cfg = SCStreamConfiguration()
        cfg.width = format.width
        cfg.height = format.height
        // 采集网格 60Hz（名义帧率仍 30 供初始计划）：24fps 内容以 30Hz 网格
        // 投递时唯一帧相对内容网格迟到最多约 25ms，首槽余量被吃掉、插帧槽
        // 周期性过期被丢（约等于重复帧率 6–9/s，2027-01-02 实测）。
        // 60Hz 网格把交付抖动减半，重复帧由调度器识别丢弃。
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        // queueDepth 6（原 4）：全屏时源窗口被覆盖、WindowServer 交付抖动变大，
        // 深一点的队列吸收抖动少丢唯一帧；调度器对过期帧有 stale 丢弃，
        // 不会因此堆延迟（2027-01-02 全屏掉帧排查）。
        cfg.queueDepth = 6
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = !hideCursor
        ScreenPermissionDiagnostics.log("windowCapture showsCursor=\(!hideCursor) \(displayName)")
        cfg.scalesToFit = true   // 窗口中途缩放时等比适配固定输出尺寸，不裁切、不改格式
        cfg.colorSpaceName = CGColorSpace.sRGB
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            throw FLError.captureStartFailed("addStreamOutput: \(error.localizedDescription)")
        }
        self.stream = stream
        currentFormat = format
        Task { [weak self] in
            do {
                try await stream.startCapture()
                self?.onEvent?(.started)
            } catch {
                self?.onEvent?(.error(.captureStartFailed("startCapture: \(error.localizedDescription)")))
            }
        }
    }

    public func stop() {
        if let s = stream {
            Task { try? await s.stopCapture() }
        }
        stream = nil
        onEvent?(.stopped)
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                       of outputType: SCStreamOutputType) {
        guard outputType == .screen, let fmt = currentFormat else { return }
        // 帧状态：idle = 内容没变（不重复提交，调度器保持上一帧）；blank/suspended = 最小化/不可见。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[SCStreamFrameInfo.status] as? Int,
           let status = SCFrameStatus(rawValue: raw) {
            statusCounts["\(status)", default: 0] += 1
            if Date().timeIntervalSince(lastStatusLogAt) >= 5 {
                lastStatusLogAt = Date()
                ScreenPermissionDiagnostics.log("windowCapture status/5s \(statusCounts) src=\(displayName)")
                statusCounts.removeAll()
            }
            switch status {
            case .complete, .started:
                interruptedNotified = false
            case .idle:
                return
            case .blank, .suspended:
                if !interruptedNotified {
                    interruptedNotified = true
                    onEvent?(.interrupted("窗口已最小化或不可见"))
                }
                return
            case .stopped:
                if !interruptedNotified {
                    interruptedNotified = true
                    onEvent?(.interrupted("窗口采集已停止（窗口可能已关闭）"))
                }
                return
            @unknown default:
                break
            }
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let bw = CVPixelBufferGetWidth(pb), bh = CVPixelBufferGetHeight(pb)
        guard bw == fmt.width, bh == fmt.height else {
            if !sizeMismatchLogged {
                sizeMismatchLogged = true
                NSLog("FlowLight: window frame size %dx%d != format %dx%d, dropping", bw, bh, fmt.width, fmt.height)
            }
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let packet = FramePacket(id: nextID, pts: pts, hostTime: MonotonicClock.nowNanos(),
                                 format: fmt, buffer: pb)
        nextID += 1
        onFrame?(packet)
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        if !interruptedNotified {
            interruptedNotified = true
            onEvent?(.interrupted("窗口采集中断：\(error.localizedDescription)（窗口可能已关闭）"))
        }
    }
}

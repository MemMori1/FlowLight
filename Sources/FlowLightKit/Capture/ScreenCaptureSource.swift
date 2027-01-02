import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// FR-03 / FR-18：屏幕采集（ScreenCaptureKit，单显示器）。
public final class ScreenCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate {
    public let id: String
    public let displayName: String
    public let kind: CaptureKind = .screen
    public private(set) var availableFormats: [VideoFormat] = []
    public var onFrame: ((FramePacket) -> Void)?
    public var onEvent: ((CaptureEvent) -> Void)?

    private let display: SCDisplay
    /// 采集是否带鼠标光标（showsCursor 取反）。改动需重建流才生效。
    public let hideCursor: Bool
    private let pixelWidth: Int
    private let pixelHeight: Int
    private var stream: SCStream?
    private var currentFormat: VideoFormat?
    private var nextID: UInt64 = 1
    private let queue = DispatchQueue(label: "flowlight.capture.screen", qos: .userInteractive)

    public init(display: SCDisplay, hideCursor: Bool = true) {
        self.display = display
        self.hideCursor = hideCursor
        self.id = "screen-\(display.displayID)"
        self.pixelWidth = Int(CGDisplayPixelsWide(display.displayID))
        self.pixelHeight = Int(CGDisplayPixelsHigh(display.displayID))
        let screenName = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }?.localizedName
        self.displayName = "屏幕 · \(screenName ?? "显示器 \(display.displayID)")"
        super.init()
        let w = pixelWidth > 0 ? pixelWidth : Int(display.width)
        let h = pixelHeight > 0 ? pixelHeight : Int(display.height)
        availableFormats = [VideoFormat(width: w, height: h, nominalFPS: 60, pixelFormat: .nv12)]
    }

    /// 枚举可采集的显示器（异步）。
    public static func fetchDisplays(_ completion: @escaping ([SCDisplay]) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            let displays = content?.displays ?? []
            DispatchQueue.main.async { completion(displays) }
        }
    }

    /// 屏幕录制权限真值：preflight 或窗口标题信号（WindowCaptureSource.fetchWindows
    /// 用其他应用窗口标题确认过）。运行中授权时 preflight 缓存旧 false，靠标题信号兜底，
    /// 与窗口源口径一致，避免已授权仍误报再请求。
    public static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess() || WindowCaptureSource.hasPermission()
    }

    public func start(format: VideoFormat) throws {
        guard Self.hasPermission() else {
            ScreenPermissionDiagnostics.log("ScreenCaptureSource.start: no permission")
            WindowCaptureSource.requestAccessOnce()
            throw FLError.permissionDenied("屏幕录制")
        }
        let w = format.width, h = format.height
        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: Int32(format.nominalFPS))
        cfg.queueDepth = 6   // 同窗口源：吸收全屏交付抖动，过期帧调度器丢弃不堆延迟
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = !hideCursor
        ScreenPermissionDiagnostics.log("screenCapture showsCursor=\(!hideCursor) \(displayName)")
        cfg.scalesToFit = false
        cfg.colorSpaceName = CGColorSpace.sRGB
        currentFormat = format
        // 排除自身应用：全屏时显示器源若把 FlowLight 自己采进来会反馈套娃、帧率崩坏。
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let display = self.display
        Task { [weak self] in
            guard let self else { return }
            let content: SCShareableContent? = await withCheckedContinuation { cont in
                SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { c, _ in
                    cont.resume(returning: c)
                }
            }
            let ownApps = (content?.applications ?? []).filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                self.stream = stream
                try await stream.startCapture()
                self.onEvent?(.started)
            } catch {
                self.onEvent?(.error(.captureStartFailed("startCapture: \(error.localizedDescription)")))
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
        guard outputType == .screen, let fmt = currentFormat,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let packet = FramePacket(id: nextID, pts: pts, hostTime: MonotonicClock.nowNanos(),
                                 format: fmt, buffer: pb)
        nextID += 1
        onFrame?(packet)
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onEvent?(.interrupted(error.localizedDescription))
    }
}

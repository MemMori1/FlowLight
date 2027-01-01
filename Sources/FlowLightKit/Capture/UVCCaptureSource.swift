import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// UVC 采集卡（AVCaptureDevice）实现（详细设计 §2.2）。
public final class UVCCaptureSource: NSObject, CaptureSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    public let id: String
    public let displayName: String
    public let kind: CaptureKind = .uvc
    public private(set) var availableFormats: [VideoFormat] = []
    public var onFrame: ((FramePacket) -> Void)?
    public var onEvent: ((CaptureEvent) -> Void)?

    private let device: AVCaptureDevice
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "flowlight.capture.uvc", qos: .userInteractive)
    private var formatMap: [VideoFormat: AVCaptureDevice.Format] = [:]
    private var currentFormat: VideoFormat?
    private var nextID: UInt64 = 1

    public init(device: AVCaptureDevice) {
        self.device = device
        self.id = device.uniqueID
        self.displayName = device.localizedName
        super.init()
        buildFormats()
    }

    /// 枚举可用的视频采集设备（外接采集卡 + 内置摄像头）。
    public static func discover() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType] = [.external, .builtInWideAngleCamera]
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return s.devices
    }

    private func buildFormats() {
        var seen = Set<VideoFormat>()
        for f in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard let pf = PixelFormat(cvPixelFormat: sub) else { continue }
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
            let nominal: Double = maxFPS >= 59 ? 60 : (maxFPS >= 29 ? 30 : maxFPS)
            let vf = VideoFormat(width: Int(dims.width), height: Int(dims.height),
                                 nominalFPS: nominal, pixelFormat: pf)
            if seen.insert(vf).inserted {
                formatMap[vf] = f
                availableFormats.append(vf)
            }
        }
        // 排序：分辨率降序 → 帧率降序 → nv12 优先
        availableFormats.sort { a, b in
            if a.width * a.height != b.width * b.height { return a.width * a.height > b.width * b.height }
            if a.nominalFPS != b.nominalFPS { return a.nominalFPS > b.nominalFPS }
            return (a.pixelFormat == .nv12 ? 0 : 1) < (b.pixelFormat == .nv12 ? 0 : 1)
        }
    }

    /// 按详细设计 §2.2 的规则选一个默认格式：优先 1080p60 NV12。
    public func pickDefaultFormat(maxWidth: Int = 3840, maxHeight: Int = 2160, preferHDR: Bool = false) -> VideoFormat? {
        let candidates = availableFormats.filter { $0.width <= maxWidth && $0.height <= maxHeight }
        if preferHDR, let hdr = candidates.first(where: { $0.pixelFormat == .p010 }) { return hdr }
        if let exact = candidates.first(where: { $0.width == 1920 && $0.height == 1080 && $0.nominalFPS >= 60 && $0.pixelFormat == .nv12 }) {
            return exact
        }
        return candidates.first { $0.pixelFormat == .nv12 } ?? candidates.first
    }

    public func start(format: VideoFormat) throws {
        guard let avFormat = formatMap[format] else {
            throw FLError.formatUnsupported(format.label)
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw FLError.permissionDenied("摄像头")
        }
        stop()

        session.beginConfiguration()
        if session.inputs.isEmpty {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) { session.addInput(input) }
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = avFormat
            let fps = Int32(format.nominalFPS.rounded())
            let dur = CMTime(value: 1, timescale: fps)
            device.activeVideoMinFrameDuration = dur
            device.activeVideoMaxFrameDuration = dur
            device.unlockForConfiguration()
        } catch {
            session.commitConfiguration()
            throw FLError.captureStartFailed("设置格式失败：\(error.localizedDescription)")
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format.pixelFormat.cvPixelFormat]
        output.setSampleBufferDelegate(self, queue: queue)
        if !session.outputs.contains(output), session.canAddOutput(output) {
            session.addOutput(output)
        }
        session.commitConfiguration()
        currentFormat = format

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
            self?.onEvent?(.started)
        }
    }

    public func stop() {
        if session.isRunning { session.stopRunning() }
        currentFormat = nil
        onEvent?(.stopped)
    }

    public func captureOutput(_ output: AVCaptureOutput,
                              didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer), let fmt = currentFormat else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let packet = FramePacket(id: nextID, pts: pts,
                                 hostTime: MonotonicClock.nowNanos(),
                                 format: fmt, buffer: pb)
        nextID += 1
        onFrame?(packet)
    }
}

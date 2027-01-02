import AVFoundation
import CoreMedia
import Foundation

/// P3b：采集卡 / UVC 音频输入（AVCaptureAudioDataOutput → 交错 Float32 48k 立体声）。
/// 注意：本机没有采集卡时无法实测，仅编译通过。
public final class AudioCaptureService: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// 采样回调：交错立体声 Float32 + 采集时刻（MonotonicClock 时基，纳秒；0 = 未知）。
    public var onSamples: (([Float], UInt64) -> Void)?
    public var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "flowlight.audio.capture", qos: .userInteractive)
    /// 指定采集的设备（nil = 自动：源音频优先外接采集卡）。混音时源/麦各一个实例。
    private let device: AVCaptureDevice?
    public private(set) var deviceName: String = ""

    public override init() { self.device = nil; super.init() }
    public init(device: AVCaptureDevice) { self.device = device; super.init() }

    public static func discoverAudioDevice() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.external, .builtInMicrophone]
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        return s.devices.first { $0.deviceType == .external } ?? s.devices.first
    }

    /// 麦克风设备：内置麦优先，其次非源设备的外接；与源音频同一设备时返回 nil
    /// （同一支麦克风不能既当源音频又当混音麦，会双份叠加）。
    public static func discoverMicDevice(excluding sourceID: String?) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInMicrophone, .external]
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        let candidates = s.devices.filter { $0.uniqueID != sourceID }
        return candidates.first { $0.deviceType == .builtInMicrophone } ?? candidates.first
    }

    public func start() throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
        guard status == .authorized else { throw FLError.permissionDenied("麦克风") }
        guard let dev = device ?? Self.discoverAudioDevice() else { throw FLError.audioFailed("没有音频输入设备") }
        deviceName = dev.localizedName
        let input = try AVCaptureDeviceInput(device: dev)

        session.beginConfiguration()
        if session.canAddInput(input) { session.addInput(input) }
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.startRunning() }
    }

    public func stop() {
        if session.isRunning { session.stopRunning() }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                 totalLengthOut: &length, dataPointerOut: &dataPtr)
        guard status == kCMBlockBufferNoErr, let p = dataPtr else { return }
        let count = length / MemoryLayout<Float>.size
        guard count > 0 else { return }
        let buf = UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: Float.self), count: count)
        // 采集时刻：优先用 sampleBuffer 的 PTS（若与 MonotonicClock 同域），否则退化为「现在」
        var host: UInt64 = 0
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if pts.isValid, pts.seconds > 0 {
            let now = MonotonicClock.now()
            if abs(pts.seconds - now) < 5 { host = MonotonicClock.ticks(fromSeconds: pts.seconds) }
        }
        if host == 0 { host = MonotonicClock.nowNanos() }
        onSamples?(Array(buf), host)
    }
}

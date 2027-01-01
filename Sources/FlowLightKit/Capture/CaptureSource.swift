import CoreMedia
import Foundation

public enum CaptureKind: String, Codable, Sendable {
    case uvc, screen, window, testPattern
}

public enum CaptureEvent: Sendable {
    case started
    case stopped
    case interrupted(String)
    case error(FLError)
}

/// 采集源统一接口（详细设计 §2.1）。
public protocol CaptureSource: AnyObject {
    var id: String { get }
    var displayName: String { get }
    var kind: CaptureKind { get }
    var availableFormats: [VideoFormat] { get }
    var onFrame: ((FramePacket) -> Void)? { get set }
    var onEvent: ((CaptureEvent) -> Void)? { get set }
    func start(format: VideoFormat) throws
    func stop()
}

import CoreMedia
import CoreVideo
import Foundation

public struct InterpolationConfig: Sendable {
    public let width: Int
    public let height: Int
    public let pixelFormat: PixelFormat
    public let phases: [Float]
    public let multiplier: Int

    public init(width: Int, height: Int, pixelFormat: PixelFormat, phases: [Float], multiplier: Int) {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.phases = phases
        self.multiplier = multiplier
    }
}

public struct InterpolationRequest: @unchecked Sendable {
    public let previous: FramePacket
    public let current: FramePacket
    public let phases: [Float]
    public let outputs: [CVPixelBuffer]
    /// 只做相邻帧线性混合、不跑光流（SVP「Blend adjacent frames」思路）：
    /// 切镜对光流无意义、后端积压时光流太贵，混合至少保持运动连续，
    /// 远好过填上一唯一帧冻结再跳变。仅 MetalFlow 实现；其他后端忽略
    /// （调度器也只对 MetalFlow 发 blendOnly 请求）。
    public let blendOnly: Bool

    public init(previous: FramePacket, current: FramePacket, phases: [Float],
                outputs: [CVPixelBuffer], blendOnly: Bool = false) {
        self.previous = previous
        self.current = current
        self.phases = phases
        self.outputs = outputs
        self.blendOnly = blendOnly
    }
}

public struct InterpolationResult: @unchecked Sendable {
    public let frames: [FramePacket]
    public init(frames: [FramePacket]) { self.frames = frames }
}

public protocol InterpolationBackend: AnyObject {
    var id: BackendID { get }
    var displayName: String { get }
    func prepare(_ cfg: InterpolationConfig) throws
    func submit(_ request: InterpolationRequest,
                completion: @escaping (Result<InterpolationResult, FLError>) -> Void)
    func teardown()
    /// 取 count 个输出像素缓冲（后端自带池）；默认返回空（表示不支持）。
    func dequeueOutputs(_ count: Int) -> [CVPixelBuffer]
}

public extension InterpolationBackend {
    func dequeueOutputs(_ count: Int) -> [CVPixelBuffer] { [] }
}

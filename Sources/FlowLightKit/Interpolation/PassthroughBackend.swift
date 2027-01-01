import CoreVideo
import Foundation

/// 直通：不插帧（延迟最低，无 Δ）。用于能力不足或用户关闭插帧。
public final class PassthroughBackend: InterpolationBackend {
    public let id: BackendID = .passthrough
    public var displayName: String { "直通" }

    public init() {}
    public func prepare(_ cfg: InterpolationConfig) throws {}
    public func submit(_ request: InterpolationRequest,
                       completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        completion(.success(InterpolationResult(frames: [])))
    }
    public func teardown() {}
    public func dequeueOutputs(_ count: Int) -> [CVPixelBuffer] { [] }
}

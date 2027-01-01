import CoreVideo
import Foundation

/// 内部像素格式（与详细设计 §1.1 对应）。
public enum PixelFormat: UInt8, Codable, Sendable {
    case nv12      // 420v：kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    case p010      // x420：10-bit
    case bgra8
    case rgba16f   // 64RGBAHalf（VT 的高精度工作格式）

    public var cvPixelFormat: OSType {
        switch self {
        case .nv12: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .p010: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .bgra8: return kCVPixelFormatType_32BGRA
        case .rgba16f: return kCVPixelFormatType_64RGBAHalf
        }
    }

    public init?(cvPixelFormat: OSType) {
        switch cvPixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: self = .nv12
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: self = .p010
        case kCVPixelFormatType_32BGRA: self = .bgra8
        case kCVPixelFormatType_64RGBAHalf: self = .rgba16f
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .nv12: return "NV12"
        case .p010: return "P010"
        case .bgra8: return "BGRA8"
        case .rgba16f: return "RGBA16F"
        }
    }
}

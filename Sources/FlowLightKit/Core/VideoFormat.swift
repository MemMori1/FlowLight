import Foundation

public struct ColorInfo: Codable, Hashable, Sendable {
    public var isHDR: Bool
    public var primaries: String   // "bt709" | "bt2020"
    public var transfer: String    // "sRGB" | "PQ" | "HLG"
    public var range: String       // "video" | "full"

    public init(isHDR: Bool = false, primaries: String = "bt709",
                transfer: String = "sRGB", range: String = "video") {
        self.isHDR = isHDR
        self.primaries = primaries
        self.transfer = transfer
        self.range = range
    }

    public static let sdr709 = ColorInfo()
    public static let hdrPQ = ColorInfo(isHDR: true, primaries: "bt2020", transfer: "PQ", range: "video")
}

public struct VideoFormat: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var nominalFPS: Double
    public var pixelFormat: PixelFormat
    public var color: ColorInfo

    public init(width: Int, height: Int, nominalFPS: Double,
                pixelFormat: PixelFormat, color: ColorInfo = .sdr709) {
        self.width = width
        self.height = height
        self.nominalFPS = nominalFPS
        self.pixelFormat = pixelFormat
        self.color = color
    }

    public var key: String { "\(width)x\(height)" }
    public var label: String { "\(width)x\(height)@\(Int(nominalFPS.rounded())) \(pixelFormat.label)" }
}

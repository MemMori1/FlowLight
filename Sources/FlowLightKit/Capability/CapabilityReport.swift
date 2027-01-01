import Foundation

public struct ProbeResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var ms: Double
    public var error: String?

    public init(ok: Bool, ms: Double, error: String? = nil) {
        self.ok = ok
        self.ms = ms
        self.error = error
    }
}

public struct CapabilityReport: Codable, Sendable {
    public var osBuild: String
    public var gpu: String
    public var probedAt: Date
    public var llfi: [String: ProbeResult]          // "1280x720", "1920x1080"
    public var opticalFlow: [String: ProbeResult]   // 720p / 1080p / 1440p / 4K
    public var frc: [String: ProbeResult]
    public var metalFXSpatial: Bool

    public init(osBuild: String, gpu: String, probedAt: Date = Date(),
                llfi: [String: ProbeResult] = [:], opticalFlow: [String: ProbeResult] = [:],
                frc: [String: ProbeResult] = [:], metalFXSpatial: Bool = false) {
        self.osBuild = osBuild
        self.gpu = gpu
        self.probedAt = probedAt
        self.llfi = llfi
        self.opticalFlow = opticalFlow
        self.frc = frc
        self.metalFXSpatial = metalFXSpatial
    }

    public func llfiOK(width: Int, height: Int) -> Bool {
        llfi["\(width)x\(height)"]?.ok == true
    }

    public func opticalFlowOK() -> Bool {
        opticalFlow.values.contains { $0.ok }
    }

    public func summary() -> String {
        var lines: [String] = []
        lines.append("OS build: \(osBuild)   GPU: \(gpu)")
        lines.append("LLFI:")
        for k in llfi.keys.sorted() {
            if let r = llfi[k] {
                lines.append("  \(k): \(r.ok ? "OK" : "FAIL") \(String(format: "%.2f", r.ms))ms \(r.error ?? "")")
            }
        }
        lines.append("OpticalFlow:")
        for k in opticalFlow.keys.sorted() {
            if let r = opticalFlow[k] {
                lines.append("  \(k): \(r.ok ? "OK" : "FAIL") \(String(format: "%.2f", r.ms))ms \(r.error ?? "")")
            }
        }
        lines.append("FRC:")
        for k in frc.keys.sorted() {
            if let r = frc[k] {
                lines.append("  \(k): \(r.ok ? "OK" : "FAIL") \(String(format: "%.2f", r.ms))ms \(r.error ?? "")")
            }
        }
        lines.append("MetalFX Spatial: \(metalFXSpatial ? "OK" : "FAIL")")
        return lines.joined(separator: "\n")
    }
}

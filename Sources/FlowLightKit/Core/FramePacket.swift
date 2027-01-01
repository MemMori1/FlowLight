import CoreMedia
import CoreVideo
import Foundation

public struct FrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let duplicate = FrameFlags(rawValue: 1 << 0)
    public static let sceneCut = FrameFlags(rawValue: 1 << 1)
    public static let interpolated = FrameFlags(rawValue: 1 << 2)
}

/// 一帧的最小载体：像素缓冲 + 时间 + 格式。buffer 由 CVPixelBufferPool 提供（IOSurface-backed）。
public struct FramePacket: @unchecked Sendable {
    public let id: UInt64
    public let pts: CMTime
    public let hostTime: UInt64
    public let format: VideoFormat
    public let buffer: CVPixelBuffer
    public var flags: FrameFlags

    public init(id: UInt64, pts: CMTime, hostTime: UInt64,
                format: VideoFormat, buffer: CVPixelBuffer, flags: FrameFlags = []) {
        self.id = id
        self.pts = pts
        self.hostTime = hostTime
        self.format = format
        self.buffer = buffer
        self.flags = flags
    }
}

public enum MonotonicClock {
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    /// 当前 host 时间（秒，mach 绝对时钟）。
    public static func now() -> Double {
        Double(mach_absolute_time()) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    public static func nowNanos() -> UInt64 { mach_absolute_time() }

    /// mach ticks → 秒。
    public static func seconds(fromTicks ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    /// 秒 → mach ticks（测试 / 构造时间用）。
    public static func ticks(fromSeconds s: Double) -> UInt64 {
        UInt64(s * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }
}

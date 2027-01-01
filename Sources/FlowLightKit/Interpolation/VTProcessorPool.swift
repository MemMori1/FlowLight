import Foundation
import VideoToolbox

/// `VTFrameProcessor` 管理：**每次 prepare 新建一个，startSession 一次，永不 endSession / 不释放**。
///
/// 三条实测结论决定了这个设计：
/// 1. 释放（dealloc）会在 vtframeprocessor-queue 上触发 endSession → dispatch_sync 自身 → SIGTRAP；
/// 2. 对同一 processor 在 endSession 后再 startSession → SIGSEGV；
/// 3. 复用同一 processor 处理不同内容会污染光流状态（遮挡场景 PSNR 40.8 → 36.1 dB）。
/// 所以：一次会话、一个新对象、永久保留（对象数量 = 切源次数，量级可接受）。
public final class VTProcessorPool {
    public static let shared = VTProcessorPool()

    private let lock = NSLock()
    private var kept: [VTFrameProcessor] = []

    private init() {}

    /// 新建 processor 并启动会话；对象永久保留，返回给调用方使用。
    public func fresh(configuration: VTFrameProcessorConfiguration) throws -> VTFrameProcessor {
        let p = VTFrameProcessor()
        lock.lock()
        kept.append(p)
        lock.unlock()
        try p.startSession(configuration: configuration)
        return p
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return kept.count
    }
}

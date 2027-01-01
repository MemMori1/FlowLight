import Darwin
import Foundation

/// 进程级遥测：CPU%、内存占用（P1 #12）。
public enum ProcessMetrics {
    private static let lock = NSLock()
    private static var lastCPU: Double = 0
    private static var lastTime: Double = 0

    /// 自上次调用以来的 CPU 占用（% of one core；多核可 >100）。
    public static func cpuPercent() -> Double {
        lock.lock(); defer { lock.unlock() }
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let cpu = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec)
            + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
        let now = MonotonicClock.now()
        defer { lastCPU = cpu; lastTime = now }
        guard lastTime > 0 else { return 0 }
        let dt = now - lastTime
        guard dt > 0.05 else { return 0 }
        return max(0, (cpu - lastCPU) / dt * 100)
    }

    /// 物理内存占用（MB）。
    public static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1024 / 1024
    }
}

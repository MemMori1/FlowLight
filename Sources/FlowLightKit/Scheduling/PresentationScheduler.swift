import CoreVideo
import Foundation

/// 输出时间轴调度器（详细设计 §4.3–§4.5）。
/// 线程安全：submit 在采集线程，nextFrame 在呈现线程（display link），VT 回调在系统队列。
public final class PresentationScheduler {

    public struct Stats: Sendable {
        public var submitted: UInt64 = 0
        public var presented: UInt64 = 0
        public var interpolated: UInt64 = 0
        public var droppedLate: UInt64 = 0
        /// 后端积压时主动跳过插帧的源帧对数（填上一帧保节拍，见 submit 防积压）。
        public var skippedBacklog: UInt64 = 0
        public var repeated: UInt64 = 0
        public var duplicates: UInt64 = 0
        public var sceneCuts: UInt64 = 0
        public var interpP50Ms: Double = 0
        public var interpP99Ms: Double = 0
        public var queued: Int = 0
        /// 实测唯一帧率吸附的标准源帧率（23.976/24/25/30…）；0 = 尚未确认。
        /// 与 plan.sourceFPS 差 >4% 时上层应按实测值重规划（24fps 源被当 30 的修复）。
        public var detectedSourceFPS: Double = 0
    }

    private struct Slot {
        let outputPTS: Double
        let isInterpolated: Bool
        let requestID: UInt64
        var frame: FramePacket?
    }

    private let plan: RatePlan
    private let backend: InterpolationBackend
    /// 输出队列容量（槽位数）：默认按倍率放大，见 recommendedMaxQueue。
    public let maxQueue: Int
    /// 输出整体延迟（秒）：音频同步与呈现延迟读数须与此一致。
    public let delay: Double
    private let lateThreshold: Double
    private let tolerance: Double

    private let outInterval: Double
    private let lock = NSLock()
    private var queue: [Slot] = []
    private var lastFrame: FramePacket?
    private var lastPresented: FramePacket?
    private var lastPresentedPTS: Double?
    private var nextRequestID: UInt64 = 1
    private var pairIndex: Int = 0
    /// 在途插帧请求（防积压用）：后端 p50 ~20ms、源帧间隔 33ms，正常提交时应为 0；
    /// 抖动尖峰（p99 40–48ms 实测）时若继续往 VT 顺序队列里塞，后续每对都排队等，
    /// 延迟级联放大、呈现停顿后连发（观感丢帧）。此时跳过本对插帧、填上一帧保节拍，
    /// 等后端排空再恢复——一次非插帧远好过一串迟到槽堵队列。
    private var pendingRequests: Set<UInt64> = []
    private var stats = Stats()
    private var interpSamples: [Double] = []
    /// 真实源帧率识别 + 理想时间网格（2027-01-02 90fps 不流畅修复）：
    /// 24fps 内容在 160Hz 屏上每帧停 6/7 个刷新（37.5/43.75ms 交替），
    /// 采集时间戳自带这种不均；相位槽按真实时间戳切分就把不均带进输出。
    /// 改为唯一帧落在理想网格上（间隔 = 实测唯一帧间隔 EMA），相位均匀切分；
    /// 网格与真实时间漂移 >0.75 间隔（源丢帧/暂停/seek）时重新锚定。
    private var rateEstimator = SourceRateEstimator()
    private var lastUniqueFrame: FramePacket?
    private var lastUniqueTime: Double?
    private var gridTime: Double?
    private var intervalEMA: Double?
    // FL_PERF_LOG=1 诊断：源帧 MAD 均值（判重复/切镜的依据）
    private var perfMadSum = 0.0
    private var perfMadCount = 0

    /// 队列至少容纳两对源帧的全部槽位 + 2 余量：一对在呈现、一对刚提交等后端完成。
    /// 固定 4 在 3×/4×/有理高倍率下会在呈现追上之前 trim 掉未呈现槽（丢帧）。
    /// 例：直通 4 / 2× 6 / 2.67× 8 / 3× 8 / 4× 10。
    public static func recommendedMaxQueue(plan: RatePlan) -> Int {
        max(4, Int(ceil(plan.ratio)) * 2 + 2)
    }

    public init(plan: RatePlan, backend: InterpolationBackend,
                maxQueue: Int? = nil, tolerance: Double = 0.008) {
        self.plan = plan
        self.backend = backend
        self.maxQueue = max(2, maxQueue ?? Self.recommendedMaxQueue(plan: plan))
        self.delay = plan.isPassthrough ? 0
            : PhaseMath.delay(sourceFPS: plan.sourceFPS, ratio: plan.ratio)
        self.outInterval = plan.targetFPS > 0 ? 1.0 / plan.targetFPS : 1.0 / 60.0
        self.lateThreshold = PhaseMath.lateThreshold(frameInterval: outInterval,
                                                      sourceFPS: plan.sourceFPS)
        self.tolerance = tolerance
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        queue.removeAll()
        pendingRequests.removeAll()
        pairIndex = 0
        lastFrame = nil
        lastUniqueFrame = nil
        lastUniqueTime = nil
        gridTime = nil
        intervalEMA = nil
        rateEstimator.reset()
        lastPresented = nil
        lastPresentedPTS = nil
        stats = Stats()
        interpSamples.removeAll()
    }

    // MARK: - 采集侧

    public func submit(_ packet: FramePacket) {
        var pending: (request: InterpolationRequest, rid: UInt64)?
        var perfLine: String?

        lock.lock()
        stats.submitted += 1
        let t = MonotonicClock.seconds(fromTicks: packet.hostTime)

        if let prev = lastFrame, let prevUnique = lastUniqueFrame {
            let analysis = FrameAnalysis.compare(prev.buffer, packet.buffer)
            perfMadSum += analysis.mad; perfMadCount += 1
            rateEstimator.feed(hostTime: t, isDuplicate: analysis.isDuplicate)
            if let detected = rateEstimator.confirmedFPS {
                stats.detectedSourceFPS = detected
            }
            if analysis.isDuplicate {
                // 重复帧不占时间轴：内容没变就没有新的一步。旧版给重复对也排相位槽
                // 填上一帧，24fps 内容以 30Hz 投递时每秒多出 6 组假步进、节拍全乱。
                // 呈现侧队列里的槽已覆盖这段时间，画面保持即可。
                stats.duplicates += 1
                lastFrame = packet
                trimLocked()
                lock.unlock()
                return
            }
            if analysis.isSceneCut { stats.sceneCuts += 1 }

            // 理想网格推进：间隔取实测唯一帧间隔 EMA（重规划前 plan 可能还是名义 30，
            // EMA 先把节拍拉回真实 41.7ms；重规划后与 plan 一致）。
            if let lastT = lastUniqueTime {
                let dt = t - lastT
                if dt > 0.004, dt < 0.25 {
                    intervalEMA = intervalEMA.map { $0 * 0.7 + dt * 0.3 } ?? dt
                }
            }
            let interval = intervalEMA ?? (plan.sourceFPS > 0 ? 1.0 / plan.sourceFPS : 1.0 / 30.0)
            var gridPrev = gridTime ?? t - interval
            var gridNext = gridPrev + interval
            if abs(t - gridNext) > interval * 0.75 {
                // 源丢帧 / 暂停 / seek：重新锚定到真实时间，不追赶旧网格。
                gridNext = t
                gridPrev = t - interval
            }
            gridTime = gridNext
            lastUniqueTime = t
            lastUniqueFrame = packet

            // 相位每对唯一源帧都推进（有理倍率节拍不因切镜漂移）。
            // ratio<2 时有些对 k=0（无插帧槽，如 1.6×），也必须推进，
            // 否则 pairIndex 卡在第一对、永远不插帧。
            let phases = plan.isPassthrough ? [] : plan.phases(forPair: pairIndex)
            if !plan.isPassthrough { pairIndex += 1 }
            let backlog = !pendingRequests.isEmpty
            if backlog, !analysis.isSceneCut, !phases.isEmpty {
                stats.skippedBacklog += 1
            }
            let wantInterp = !analysis.isSceneCut && !phases.isEmpty && !backlog

            var queuedInterp = false
            if wantInterp {
                let outs = backend.dequeueOutputs(phases.count)
                if outs.count == phases.count {
                    let rid = nextRequestID
                    nextRequestID += 1
                    for phase in phases {
                        let pts = gridPrev + Double(phase) * interval + delay
                        queue.append(Slot(outputPTS: pts, isInterpolated: true, requestID: rid, frame: nil))
                    }
                    let request = InterpolationRequest(previous: prevUnique, current: packet,
                                                       phases: phases, outputs: outs)
                    pending = (request, rid)
                    pendingRequests.insert(rid)
                    queuedInterp = true
                }
            }
            if !queuedInterp {
                // 切镜 / 输出缓冲不足 / 防积压跳过：不跑插帧，但相位槽仍要占——
                // 填上一唯一帧保持输出节拍，否则呈现侧只能重复 tick，
                // 出帧掉到源帧率附近（2027-01-01 HDR 图案实测出 37fps）。
                for phase in phases {
                    let pts = gridPrev + Double(phase) * interval + delay
                    queue.append(Slot(outputPTS: pts, isInterpolated: false, requestID: 0, frame: prevUnique))
                }
            }
            queue.append(Slot(outputPTS: gridNext + delay, isInterpolated: false, requestID: 0, frame: packet))
        } else {
            // 第一帧：不做延迟，立即呈现；同时锚定理想网格。
            queue.append(Slot(outputPTS: t, isInterpolated: false, requestID: 0, frame: packet))
            rateEstimator.feed(hostTime: t, isDuplicate: false)
            lastUniqueFrame = packet
            lastUniqueTime = t
            gridTime = t
        }
        lastFrame = packet
        trimLocked()
        if ProcessInfo.processInfo.environment["FL_PERF_LOG"] == "1",
           stats.submitted % 90 == 0, perfMadCount > 0 {
            let sorted = interpSamples.sorted()
            let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let p99 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
            perfLine = String(format: "FlowLight perf sched submitted %llu presented %llu interp %llu dup %llu cut %llu dropped %llu skipped %llu repeated %llu queued %d madAvg %.2f interpP50 %.1fms interpP99 %.1fms srcDetected %.3f planSrc %.3f target %.1f",
                              stats.submitted, stats.presented, stats.interpolated,
                              stats.duplicates, stats.sceneCuts, stats.droppedLate, stats.skippedBacklog,
                              stats.repeated, queue.count, perfMadSum / Double(perfMadCount), p50, p99,
                              stats.detectedSourceFPS, plan.sourceFPS, plan.targetFPS)
            perfMadSum = 0; perfMadCount = 0
        }
        lock.unlock()
        if let perfLine { NSLog("%@", perfLine) }

        // 锁外提交（后端可能同步回调 completion）
        if let p = pending {
            let start = MonotonicClock.now()
            backend.submit(p.request) { [weak self] result in
                self?.complete(requestID: p.rid, result: result, start: start)
            }
        }
    }

    private func complete(requestID: UInt64, result: Result<InterpolationResult, FLError>, start: Double) {
        let ms = (MonotonicClock.now() - start) * 1000
        lock.lock(); defer { lock.unlock() }
        pendingRequests.remove(requestID)
        switch result {
        case .success(let r):
            recordLatency(ms)
            var idx = 0
            for i in queue.indices where queue[i].requestID == requestID && queue[i].frame == nil {
                if idx < r.frames.count {
                    queue[i].frame = r.frames[idx]
                    idx += 1
                }
            }
        case .failure:
            queue.removeAll { $0.requestID == requestID && $0.frame == nil }
            stats.droppedLate += 1
        }
    }

    private func recordLatency(_ ms: Double) {
        interpSamples.append(ms)
        if interpSamples.count > 120 { interpSamples.removeFirst(interpSamples.count - 120) }
    }

    private func trimLocked() {
        while queue.count > maxQueue {
            let s = queue.removeFirst()
            if s.isInterpolated && s.frame == nil { stats.droppedLate += 1 }
        }
    }

    // MARK: - 呈现侧

    /// 返回本次 display-link tick 应该呈现的帧；没有新帧时返回上一帧（并计入 repeated）。
    public func nextFrame(forTarget target: Double) -> FramePacket? {
        lock.lock(); defer { lock.unlock() }
        while let first = queue.first {
            if first.outputPTS > target + tolerance { break }
            if let f = first.frame {
                queue.removeFirst()
                lastPresented = f
                lastPresentedPTS = first.outputPTS
                stats.presented += 1
                if f.flags.contains(.interpolated) { stats.interpolated += 1 }
                return f
            }
            if target - first.outputPTS > lateThreshold {
                queue.removeFirst()
                stats.droppedLate += 1
                continue
            }
            break
        }
        // 重复只算「错过输出节拍」：160Hz 显示 + 60fps 输出时每秒约 100 个 tick
        // 本来就没有新帧（画面保持），那不是重复帧故障，之前 HUD 重复数虚高。
        if let lp = lastPresentedPTS, target - lp > outInterval * 2.5 {
            stats.repeated += 1
        }
        return lastPresented
    }

    // MARK: - 指标

    public func snapshot() -> Stats {
        lock.lock(); defer { lock.unlock() }
        var s = stats
        s.queued = queue.count
        let sorted = interpSamples.sorted()
        if !sorted.isEmpty {
            s.interpP50Ms = sorted[sorted.count / 2]
            s.interpP99Ms = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        }
        return s
    }
}

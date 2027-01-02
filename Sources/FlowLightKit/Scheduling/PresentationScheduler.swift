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
        /// 后端回调丢失被过期回收的请求数（回收后恢复插帧，见 expirePendingLocked）。
        public var expiredRequests: UInt64 = 0
        /// 已有更新槽到期而跳过的过期槽数（呈现节拍跟不上输出时跳旧帧是正确行为，
        /// 不计入 droppedLate、不触发看门狗降级）。
        public var staleSkipped: UInt64 = 0
        /// droppedLate 构成（排查用）：队列 trim / 队头宽限到期 / 后端失败。
        public var droppedTrim: UInt64 = 0
        /// 队头插帧槽迟到被填帧呈现的次数（保节拍，不计 droppedLate、不触发看门狗）。
        public var filledLate: UInt64 = 0
        /// 自适应额外延迟（ms）：迟到填帧/提交迟滞时自动加、稳定后衰减，见 adaptiveExtraDelay。
        public var adaptiveExtraDelayMs: Double = 0
        public var droppedHead: UInt64 = 0
        public var droppedFailure: UInt64 = 0
        /// 后端积压时主动跳过插帧的源帧对数（填上一帧保节拍，见 submit 防积压）。
        public var skippedBacklog: UInt64 = 0
        public var repeated: UInt64 = 0
        public var duplicates: UInt64 = 0
        /// 有效切镜（真冻结插帧的次数）；rawSceneCuts 为固定阈值原始命中，
        /// 两者差 = 自适应阈值救回的误判（见 FrameAnalysis.effectiveSceneCut）。
        public var sceneCuts: UInt64 = 0
        public var rawSceneCuts: UInt64 = 0
        /// 缺帧间隙跨隙插帧的源帧对数（见 submit gapSteps）。
        public var gapInterpolated: UInt64 = 0
        /// 近期唯一帧 MAD 的 EMA（切镜自适应阈值依据，诊断用）。
        public var madEMA: Double = 0
        public var interpP50Ms: Double = 0
        public var interpP99Ms: Double = 0
        public var queued: Int = 0
        /// 实测唯一帧率吸附的标准源帧率（23.976/24/25/30…）；0 = 尚未确认。
        /// 与 plan.sourceFPS 差 >4% 时上层应按实测值重规划（24fps 源被当 30 的修复）。
        public var detectedSourceFPS: Double = 0
    }

    private struct Slot {
        let outputPTS: Double
        var isInterpolated: Bool
        let requestID: UInt64
        var frame: FramePacket?
        /// 插帧槽迟到时的填帧（上一唯一帧）：填帧保节拍，不整波丢槽。
        var fillFrame: FramePacket?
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
    /// 在途请求 → 提交时刻（host 秒）。带时间戳是为了过期回收：
    /// 后端回调一旦丢失（VT 不回调 / 弱引用提前释放），旧版 Set 永不清空，
    /// backlog 恒真、此后每一对都跳过插帧 = 「补着补着突然不补了」且不自愈。
    private var pendingRequests: [UInt64: Double] = [:]
    /// 在途请求过期阈值：正常后端 p99 <50ms，250ms 还没回调即判定丢失。
    public static let pendingExpirySeconds: Double = 0.25
    private var stats = Stats()
    private var interpSamples: [Double] = []
    /// 自适应 headroom（2027-01-02 全屏周期突降修复）：源交付偶发塌陷后
    /// 帧成串迟到到达，槽位出生即过期、队头整波被丢，出帧周期性腰斩
    /// （diagnostics.log 实测每 20–40 秒一波 head +63~153、p50 稳 25ms）。
    /// 迟到填帧或提交迟滞大时自动给新槽加额外延迟（上限 40ms），
    /// 把首槽余量补回来；稳定 5 秒后逐对衰减回 0，长期延迟不涨。
    /// 代价：突降期间音画差最多 40ms（音频走固定 delay），看电影无感，
    /// 远好过出帧腰斩。衰减后自动对齐。
    private var adaptiveExtraDelay: Double = 0
    private var lastAdaptiveBumpAt: Double = -1e9
    public static let adaptiveExtraDelayCap: Double = 0.040

    /// 迟到事件时抬高自适应延迟（须持锁）。target 为希望至少达到的额外延迟。
    private func bumpAdaptiveLocked(toAtLeast target: Double, now: Double) {
        let capped = min(Self.adaptiveExtraDelayCap, max(0, target))
        if capped > adaptiveExtraDelay { adaptiveExtraDelay = capped }
        lastAdaptiveBumpAt = now
    }
    /// 真实源帧率识别 + 理想时间网格（2027-01-02 90fps 不流畅修复）：
    /// 24fps 内容在 160Hz 屏上每帧停 6/7 个刷新（37.5/43.75ms 交替），
    /// 采集时间戳自带这种不均；相位槽按真实时间戳切分就把不均带进输出。
    /// 改为唯一帧落在理想网格上（间隔 = 实测唯一帧间隔 EMA），相位均匀切分；
    /// 网格与真实时间漂移 >0.75 间隔（源丢帧/暂停/seek）时重新锚定。
    private var madEMA: Double?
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
                maxQueue: Int? = nil, tolerance: Double = 0.008,
                headroom: Double? = nil) {
        self.plan = plan
        self.backend = backend
        self.maxQueue = max(2, maxQueue ?? Self.recommendedMaxQueue(plan: plan))
        // headroom 按后端实测延迟给（MetalFlow 大源 p50 25ms）：2× 首槽余量
        // 只有 Δ/2 时插帧必然过期堵队列（见 PhaseMath.metalFlowHeadroom）。
        self.delay = plan.isPassthrough ? 0
            : PhaseMath.delay(sourceFPS: plan.sourceFPS, ratio: plan.ratio, headroom: headroom)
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
        madEMA = nil
        lastPresented = nil
        lastPresentedPTS = nil
        stats = Stats()
        interpSamples.removeAll()
        adaptiveExtraDelay = 0
        lastAdaptiveBumpAt = -1e9
    }

    // MARK: - 采集侧

    public func submit(_ packet: FramePacket) {
        var pending: (request: InterpolationRequest, rid: UInt64)?
        var perfLine: String?

        lock.lock()
        stats.submitted += 1
        let t = MonotonicClock.seconds(fromTicks: packet.hostTime)
        // 提交迟滞：源交付塌陷后帧在采集队列里积压，hostTime 已旧、
        // submit 才到。迟滞直接吃首槽余量，按迟滞抬自适应延迟补回。
        // lag 超 0.5s 视为时钟域不一致（测试假时间戳）忽略。
        let submitLag = MonotonicClock.now() - t
        if submitLag > 0.012, submitLag < 0.5 {
            bumpAdaptiveLocked(toAtLeast: submitLag - 0.008, now: t)
        } else if t - lastAdaptiveBumpAt > 5, adaptiveExtraDelay > 0 {
            adaptiveExtraDelay = max(0, adaptiveExtraDelay - 0.0001)
        }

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
            // 有效切镜：自适应阈值 + 缺帧间隙豁免（固定阈值误判 2–5 次/秒，
            // 每次冻结一对插帧 = 偶尔卡顿，见 FrameAnalysis.effectiveSceneCut）。
            let planInterval0 = plan.sourceFPS > 0 ? 1.0 / plan.sourceFPS : 1.0 / 30.0
            let dtUnique = lastUniqueTime.map { t - $0 } ?? planInterval0
            let gapRatio = dtUnique / planInterval0
            if analysis.isSceneCut { stats.rawSceneCuts += 1 }
            let effectiveCut = FrameAnalysis.effectiveSceneCut(
                mad: analysis.mad, recentMadEMA: madEMA, gapRatio: gapRatio)
            if effectiveCut { stats.sceneCuts += 1 }
            if !analysis.isSceneCut {
                madEMA = madEMA.map { $0 * 0.95 + analysis.mad * 0.05 } ?? analysis.mad
            }
            // 缺帧间隙步数（v0.15.6 回归修复）：v0.15.5 跨隙生成 gap*m-1 个
            // 相位（5 个而非 2 个），且用计划间隔算 gapRatio——24fps 源在
            // 名义 30 计划下唯一帧间隔 41.7/66ms 频繁触发，后端过载
            // p99 29→53ms、采集唯一帧丢失 in 24→17、帧率识别吸附不到
            // 标准值永不重规划，目标 90 永远达不到、大量填帧冻结（鸡生蛋）。
            // 现在：①只有帧率已确认且与计划差 <4%（计划与真实源一致）时
            // 缺帧才是真缺帧，才允许跨隙；②相位数量保持正常（plan.phases），
            // 只把 slotSpan 拉长到 gap*interval 均匀铺（SVP uniform 思路），
            // 绝不增加相位数给后端加负。整数倍率 ≥3 才做（2× 相位太少）。
            let rateConfirmedMatchesPlan = rateEstimator.confirmedFPS.map {
                plan.sourceFPS > 0 && abs($0 - plan.sourceFPS) / plan.sourceFPS < 0.04
            } ?? false
            let gapSteps: Int = {
                guard rateConfirmedMatchesPlan,
                      gapRatio > 1.6, gapRatio < 3.6, !effectiveCut,
                      let m = plan.integerMultiplier, m >= 3 else { return 1 }
                return min(m >= 4 ? 2 : 3, max(2, Int(gapRatio.rounded())))
            }()

            // 理想网格推进：间隔取实测唯一帧间隔 EMA（重规划前 plan 可能还是名义 30，
            // EMA 先把节拍拉回真实 41.7ms；重规划后与 plan 一致）。
            if let lastT = lastUniqueTime {
                let dt = t - lastT
                if dt > 0.004, dt < 0.25 {
                    intervalEMA = intervalEMA.map { $0 * 0.7 + dt * 0.3 } ?? dt
                }
            }
            let planInterval = plan.sourceFPS > 0 ? 1.0 / plan.sourceFPS : 1.0 / 30.0
            // 间隔优先用唯一帧窗口均值（见 SourceRateEstimator.meanInterval），
            // 钳在计划间隔 [0.67, 1.5] 倍内防静态画面均值虚高。
            let interval = rateEstimator.meanInterval.map {
                min(max($0, planInterval * 0.67), planInterval * 1.5)
            } ?? intervalEMA ?? planInterval
            var gridPrev = gridTime ?? t - interval
            var gridNext = gridPrev + interval
            if gapSteps >= 2 {
                // 跨隙：网格从上一唯一帧的网格点连续推进 gapSteps 个间隔，
                // 相位槽铺满整个间隙（见下方 phases/span），不重新锚定跳变。
                gridPrev = gridTime ?? (t - Double(gapSteps) * interval)
                gridNext = gridPrev + Double(gapSteps) * interval
            } else if abs(t - gridNext) > interval * 0.75 {
                // 源丢帧 / 暂停 / seek：重新锚定到真实时间，不追赶旧网格。
                gridNext = t
                gridPrev = t - interval
            } else if t - gridNext > interval * 0.5 {
                // 网格滞后真实时间超过半个源间隔（交付塌陷后追赶）：
                // 把网格前移、只留 0.25 间隔滞后。旧版等滞后 >0.75 间隔才
                // 锚定，15–30ms 滞后长期吃掉首槽余量，槽出生即过期整波丢。
                // 正常 60Hz 采集量化滞后 ≤~0.3 间隔，不误触发。
                gridNext += (t - gridNext) - interval * 0.25
                gridPrev = gridNext - interval
                bumpAdaptiveLocked(toAtLeast: adaptiveExtraDelay + 0.004, now: t)
            } else {
                // 网格慢速对齐真实时间：均值间隔仍有小误差时漂移不累积，
                // 5% 拉力对相位均匀性的影响远小于漂移吃余量的危害。
                gridNext += (t - gridNext) * 0.05
                gridPrev = gridNext - interval
            }
            gridTime = gridNext
            lastUniqueTime = t
            lastUniqueFrame = packet

            // 相位每对唯一源帧都推进（有理倍率节拍不因切镜漂移）。
            // ratio<2 时有些对 k=0（无插帧槽，如 1.6×），也必须推进，
            // 否则 pairIndex 卡在第一对、永远不插帧。
            let phases = plan.isPassthrough ? [] : plan.phases(forPair: pairIndex)
            // 跨隙只拉长槽距：正常相位数均匀铺满 gap*interval，
            // 后端工作量与普通对完全相同（v0.15.5 增相位是过载源头）。
            let slotSpan = Double(gapSteps) * interval
            if !plan.isPassthrough { pairIndex += 1 }
            expirePendingLocked(now: t)
            let backlog = !pendingRequests.isEmpty
            // 切镜 / 积压改混合不冻结（v0.15.6，SVP Blend adjacent）：
            // MetalFlow blendOnly 跳过光流只做相邻帧混合，便宜且保持
            // 运动连续；填 prevUnique 冻结再跳变正是卡顿观感来源。
            // 其他后端无混合路径，保持旧行为（切镜/积压填上一帧）。
            let isMetalFlow = backend.id == .metalFlow
            let blendOnly = isMetalFlow && (effectiveCut || backlog)
            if backlog, !isMetalFlow, !effectiveCut, !phases.isEmpty {
                stats.skippedBacklog += 1
            }
            let wantInterp = !phases.isEmpty
                && (isMetalFlow || (!effectiveCut && !backlog))

            var queuedInterp = false
            if wantInterp {
                let outs = backend.dequeueOutputs(phases.count)
                if outs.count == phases.count {
                    let rid = nextRequestID
                    nextRequestID += 1
                    for phase in phases {
                        let pts = gridPrev + Double(phase) * slotSpan + delay + adaptiveExtraDelay
                        queue.append(Slot(outputPTS: pts, isInterpolated: true, requestID: rid,
                                          frame: nil, fillFrame: prevUnique))
                    }
                    let request = InterpolationRequest(previous: prevUnique, current: packet,
                                                       phases: phases, outputs: outs,
                                                       blendOnly: blendOnly)
                    pending = (request, rid)
                    pendingRequests[rid] = t
                    queuedInterp = true
                    if gapSteps >= 2 { stats.gapInterpolated += 1 }
                }
            }
            if !queuedInterp {
                // 非 MetalFlow 切镜/积压 / 输出缓冲不足：不跑插帧，但相位槽仍要占——
                // 填上一唯一帧保持输出节拍，否则呈现侧只能重复 tick，
                // 出帧掉到源帧率附近（2027-01-01 HDR 图案实测出 37fps）。
                for phase in phases {
                    let pts = gridPrev + Double(phase) * slotSpan + delay + adaptiveExtraDelay
                    queue.append(Slot(outputPTS: pts, isInterpolated: false, requestID: 0, frame: prevUnique))
                }
            }
            queue.append(Slot(outputPTS: gridNext + delay + adaptiveExtraDelay, isInterpolated: false, requestID: 0, frame: packet))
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
        pendingRequests.removeValue(forKey: requestID)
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
            stats.droppedFailure += 1
        }
    }

    private func recordLatency(_ ms: Double) {
        interpSamples.append(ms)
        if interpSamples.count > 120 { interpSamples.removeFirst(interpSamples.count - 120) }
    }

    /// 过期回收丢失回调的在途请求：删其未就绪插帧槽并解除 backlog，
    /// 下一对立即恢复插帧。迟到的真回调之后到达时 complete 找不到槽、无害。
    private func expirePendingLocked(now: Double) {
        let expired = pendingRequests.filter { now - $0.value > Self.pendingExpirySeconds }
        guard !expired.isEmpty else { return }
        for (rid, _) in expired {
            pendingRequests.removeValue(forKey: rid)
            // 未就绪槽转填帧保节拍，不删槽（删槽即丢输出节拍）
            for i in queue.indices where queue[i].requestID == rid && queue[i].frame == nil {
                queue[i].frame = queue[i].fillFrame ?? lastPresented
                queue[i].isInterpolated = false
                stats.filledLate += 1
            }
            stats.expiredRequests += 1
            NSLog("FlowLight: 插帧请求 %llu 回调丢失已过期回收，恢复插帧", rid)
        }
    }

    private func trimLocked() {
        // 队列超容（源交付塌陷后成串到达）：先把较旧的未就绪插帧槽
        // 转填帧保节拍（呈现侧照常逐槽出帧），不整波丢槽；
        // 只有超过 2 倍容量（长停顿后的大积压）才真丢，保源帧槽优先。
        if queue.count > maxQueue {
            var converted = false
            for i in queue.indices where i < queue.count - 3
                && queue[i].isInterpolated && queue[i].frame == nil {
                queue[i].frame = queue[i].fillFrame ?? lastPresented
                queue[i].isInterpolated = false
                stats.filledLate += 1
                stats.droppedHead += 1
                converted = true
            }
            if converted {
                bumpAdaptiveLocked(toAtLeast: adaptiveExtraDelay + 0.004,
                                   now: MonotonicClock.now())
            }
        }
        while queue.count > maxQueue * 2 {
            if let idx = queue.firstIndex(where: { $0.isInterpolated && $0.frame == nil }) {
                queue.remove(at: idx)
            } else {
                queue.removeFirst()
            }
            stats.droppedLate += 1
            stats.droppedTrim += 1
        }
    }

    // MARK: - 呈现侧

    /// 返回本次 display-link tick 应该呈现的帧；没有新帧时返回上一帧（并计入 repeated）。
    public func nextFrame(forTarget target: Double) -> FramePacket? {
        lock.lock(); defer { lock.unlock() }
        expirePendingLocked(now: target)
        while let first = queue.first {
            if first.outputPTS > target + tolerance { break }
            if let f = first.frame {
                // 首槽迟到超过一个完整输出间隔且更新槽已到期：跳过过期槽
                // 直接呈现最新，不逐 tick 追赶旧帧。仅「下一槽也在 tolerance
                // 内到期」不能跳——tolerance 8ms + 正常抖动会误丢 1/3 帧
                // （实测 90fps 目标 out 只剩 60、stale 30/s）。
                if queue.count > 1, queue[1].frame != nil,
                   queue[1].outputPTS <= target + tolerance,
                   target - first.outputPTS > outInterval * 3 {
                    // 阈值 3 个输出间隔：迟到 1–2 个间隔的就绪帧照常呈现
                    // （display tick 比输出间隔密，逐 tick 能追回），
                    // 旧版 >1 间隔就跳，交付塌陷后就绪帧也整波被跳。
                    queue.removeFirst()
                    stats.staleSkipped += 1
                    continue
                }
                queue.removeFirst()
                lastPresented = f
                lastPresentedPTS = first.outputPTS
                stats.presented += 1
                if f.flags.contains(.interpolated) { stats.interpolated += 1 }
                return f
            }
            // 队头阻塞限时 + 填帧保节拍（2027-01-02 全屏周期突降修复）：
            // 插帧槽没就绪先等宽限（下一槽未到期时等它不伤节拍，迟到
            // 呈现真插帧好过填帧）；下一槽已到期还等就会堵队列，此时
            // 不丢槽——填上一唯一帧呈现，输出节拍不断、出帧不腰斩，
            // 迟到完成的插帧结果自然作废。填帧不计 droppedLate，
            // 看门狗不会因源交付塌陷误降级；同时抬自适应延迟，
            // 后续槽首槽余量补回，整波只填头几槽就恢复真插帧。
            let grace = min(lateThreshold, max(tolerance, outInterval * 0.5))
            let overdue = target - first.outputPTS
            let nextDue = queue.count > 1 && queue[1].outputPTS <= target + tolerance
            if overdue > grace, nextDue || overdue > lateThreshold {
                queue.removeFirst()
                stats.filledLate += 1
                stats.droppedHead += 1
                bumpAdaptiveLocked(toAtLeast: adaptiveExtraDelay + 0.004, now: target)
                if let fill = first.fillFrame ?? lastPresented {
                    lastPresented = fill
                    lastPresentedPTS = first.outputPTS
                    stats.presented += 1
                    return fill
                }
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
        s.adaptiveExtraDelayMs = adaptiveExtraDelay * 1000
        s.madEMA = madEMA ?? 0
        let sorted = interpSamples.sorted()
        if !sorted.isEmpty {
            s.interpP50Ms = sorted[sorted.count / 2]
            s.interpP99Ms = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        }
        return s
    }
}

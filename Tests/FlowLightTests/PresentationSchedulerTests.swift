import CoreMedia
import CoreVideo
import XCTest
@testable import FlowLightKit

private final class FakeBackend: InterpolationBackend {
    var backendID: BackendID = .llfi
    var id: BackendID { backendID }
    var displayName: String { "Fake" }
    var submitCount = 0
    var lastPreviousID: UInt64 = 0
    var lastPhases: [Float] = []
    var lastBlendOnly = false
    var holdCompletion = false
    private var pending: [(InterpolationRequest, (Result<InterpolationResult, FLError>) -> Void)] = []

    func prepare(_ cfg: InterpolationConfig) throws {}
    func teardown() {}

    func dequeueOutputs(_ count: Int) -> [CVPixelBuffer] {
        (0..<count).compactMap { _ in Self.makeBuffer(width: 64, height: 36) }
    }

    func submit(_ request: InterpolationRequest,
                completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        submitCount += 1
        lastPreviousID = request.previous.id
        lastPhases = request.phases
        lastBlendOnly = request.blendOnly
        if holdCompletion { pending.append((request, completion)); return }
        finish(request, completion)
    }

    func finishPending() {
        let items = pending
        pending.removeAll()
        for (req, c) in items { finish(req, c) }
    }

    private func finish(_ request: InterpolationRequest,
                        _ completion: @escaping (Result<InterpolationResult, FLError>) -> Void) {
        let frames = request.outputs.enumerated().map { i, buf in
            FramePacket(id: 100 + UInt64(i), pts: request.current.pts,
                        hostTime: request.current.hostTime,
                        format: request.current.format, buffer: buf, flags: .interpolated)
        }
        completion(.success(InterpolationResult(frames: frames)))
    }

    static func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     attrs as CFDictionary, &pb)
        return rc == kCVReturnSuccess ? pb : nil
    }

    static func makeFrame(id: UInt64, hostSeconds: Double, luma: UInt8) -> FramePacket {
        let fmt = VideoFormat(width: 64, height: 36, nominalFPS: 30, pixelFormat: .nv12)
        let buf = makeBuffer(width: 64, height: 36)!
        CVPixelBufferLockBaseAddress(buf, [])
        if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
            let p = y.assumingMemoryBound(to: UInt8.self)
            for r in 0..<36 { memset(p + r * stride, Int32(luma), 64) }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return FramePacket(id: id, pts: CMTime(value: Int64(hostSeconds * 30), timescale: 30),
                           hostTime: MonotonicClock.ticks(fromSeconds: hostSeconds),
                           format: fmt, buffer: buf)
    }
}

final class PresentationSchedulerTests: XCTestCase {

    private func makePlan(_ src: Double, _ hz: Double) -> RatePlan {
        FrameRatePlanner.plan(sourceFPS: src, displayHz: hz, capability: .integerOnly(maxMultiplier: 4))
    }

    func test30to60Timeline() {
        let plan = makePlan(30, 60)
        XCTAssertEqual(plan.integerMultiplier, 2)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        let f0 = FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16)
        sched.submit(f0)
        // 第一帧：无延迟，立即呈现
        let p0 = sched.nextFrame(forTarget: 0.0)
        XCTAssertEqual(p0?.id, 1)

        // 第二帧（不同亮度 → 不是重复帧）：产生 1 个插帧槽 + 1 个源帧槽
        let f1 = FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 24)
        sched.submit(f1)
        XCTAssertEqual(backend.submitCount, 1)

        // 插帧槽 outputPTS = 0 + 0.5*(1/30) + 1/30 = 0.05
        let interp = sched.nextFrame(forTarget: 0.050)
        XCTAssertNotNil(interp)
        XCTAssertTrue(interp!.flags.contains(.interpolated))

        // 源帧槽 outputPTS = 1/30 + 1/30 = 0.0667
        let src = sched.nextFrame(forTarget: 1.0 / 15.0)
        XCTAssertEqual(src?.id, 2)

        let st = sched.snapshot()
        XCTAssertEqual(st.presented, 3)
        XCTAssertEqual(st.interpolated, 1)
        XCTAssertEqual(st.droppedLate, 0)
    }

    func testDuplicateFrameSkipsInterpolation() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 40))
        _ = sched.nextFrame(forTarget: 0)

        // 完全相同 → 重复帧
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 40))
        XCTAssertEqual(backend.submitCount, 0)
        XCTAssertEqual(sched.snapshot().duplicates, 1)
    }

    func testDuplicateFrameKeepsOutputCadence() {
        // 重复帧不占时间轴（2027-01-02 节拍修复）：24fps 内容以 30Hz 投递时
        // 重复对排槽会多出假步进。重复帧直接忽略，下一唯一帧与上一唯一帧成对，
        // 相位槽落在理想网格上，节拍由唯一帧决定。
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 40))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 40))
        XCTAssertEqual(backend.submitCount, 0)
        XCTAssertEqual(sched.snapshot().duplicates, 1)
        XCTAssertEqual(sched.snapshot().queued, 0)   // 重复帧不排槽

        // 下一唯一帧与 id1 成对插帧（不是与重复帧 id2）
        sched.submit(FakeBackend.makeFrame(id: 3, hostSeconds: 2.0 / 30.0, luma: 48))
        XCTAssertEqual(backend.submitCount, 1)
        XCTAssertEqual(backend.lastPreviousID, 1)
    }

    func testSceneCutSkipsInterpolation() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)

        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 235))
        XCTAssertEqual(backend.submitCount, 0)
        XCTAssertEqual(sched.snapshot().sceneCuts, 1)
    }

    func testLateSlotFillsInsteadOfDropping() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)

        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 24))
        // 插帧槽 0.05 还没 ready → 返回上一帧（repeated）
        let r1 = sched.nextFrame(forTarget: 0.050)
        XCTAssertEqual(r1?.id, 1)
        XCTAssertEqual(sched.snapshot().repeated, 1)

        // 晚到 50ms：不丢槽，填上一唯一帧保节拍（2027-01-02 全屏突降修复），
        // 不计 droppedLate（看门狗不误降级），自适应延迟已抬高
        let r2 = sched.nextFrame(forTarget: 0.100)
        XCTAssertEqual(r2?.id, 1)
        XCTAssertEqual(sched.snapshot().filledLate, 1)
        XCTAssertEqual(sched.snapshot().droppedLate, 0)
        XCTAssertGreaterThan(sched.snapshot().adaptiveExtraDelayMs, 0)
        // 下一 tick 源帧照常呈现，节拍不断
        let r3 = sched.nextFrame(forTarget: 0.107)
        XCTAssertEqual(r3?.id, 2)
    }

    func testPassthroughHasNoDelayAndNoInterpolation() {
        let plan = makePlan(60, 60)
        XCTAssertTrue(plan.isPassthrough)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 60.0, luma: 60))
        XCTAssertEqual(backend.submitCount, 0)

        // 无 Δ：源帧在 1/60 就该出来
        let r = sched.nextFrame(forTarget: 1.0 / 60.0)
        XCTAssertEqual(r?.id, 2)
    }

    func testQueueCapacityScalesWithRatio() {
        // 队列至少容纳两对源帧全部槽 + 余量：直通 4 / 2× 6 / 3× 8 / 4× 10 / 有理 3.2× 10（ceil=4）
        XCTAssertEqual(PresentationScheduler.recommendedMaxQueue(
            plan: FrameRatePlanner.forced(sourceFPS: 60, displayHz: 60, multiplier: 1)), 4)
        XCTAssertEqual(PresentationScheduler.recommendedMaxQueue(
            plan: FrameRatePlanner.forced(sourceFPS: 30, displayHz: 60, multiplier: 2)), 6)
        XCTAssertEqual(PresentationScheduler.recommendedMaxQueue(
            plan: FrameRatePlanner.forced(sourceFPS: 30, displayHz: 120, multiplier: 3)), 8)
        XCTAssertEqual(PresentationScheduler.recommendedMaxQueue(
            plan: FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 4)), 10)
        XCTAssertEqual(PresentationScheduler.recommendedMaxQueue(
            plan: FrameRatePlanner.adaptive(sourceFPS: 50, displayHz: 160)), 10)
        // init 默认采用推荐容量；显式传参仍尊重
        let backend = FakeBackend()
        let sched = PresentationScheduler(
            plan: FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 4),
            backend: backend)
        XCTAssertEqual(sched.maxQueue, 10)
        let small = PresentationScheduler(plan: makePlan(30, 60), backend: backend, maxQueue: 2)
        XCTAssertEqual(small.maxQueue, 2)
    }

    func testHighMultiplierQueueDoesNotTrimEarly() {
        // 4×：首帧 + 两对源帧 = 1 + 4 + 4 = 9 槽，不消费也不应 trim 丢帧（旧固定容量 4 会丢）
        let plan = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 4)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)
        for i in 0..<3 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1),
                                               hostSeconds: Double(i) / 30.0,
                                               luma: UInt8(20 + i * 12)))
        }
        XCTAssertEqual(backend.submitCount, 2)
        XCTAssertEqual(sched.snapshot().queued, 9)
        XCTAssertEqual(sched.snapshot().droppedLate, 0)
    }

    func testRationalRatioBelow2AdvancesPairIndex() {
        // 1.6× 有理倍率（显式放开封顶构造）：有些对 k=0 无插帧槽，pairIndex 必须照常推进，
        // 否则卡在第一对永远不插帧。5 对的 k 应为 0,1,0,1,1 → 提交 3 次。
        let plan = FrameRatePlanner.adaptive(sourceFPS: 100, displayHz: 160, maxTargetFPS: 160)
        XCTAssertEqual(plan.ratio, 1.6, accuracy: 0.001)
        XCTAssertNil(plan.integerMultiplier)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)
        for i in 0..<6 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1),
                                               hostSeconds: Double(i) / 100.0,
                                               luma: UInt8(20 + i * 12)))
        }
        XCTAssertEqual(backend.submitCount, 3)
    }

    func testBacklogSkipsInterpInsteadOfQueueing() {
        // 防积压（2027-01-02）：后端上一对还没完成时，下一对跳过插帧填上一帧保节拍，
        // 不往后端队列里塞迟到工作；后端排空后恢复插帧。
        let plan = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 4)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)
        for i in 0..<4 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1),
                                               hostSeconds: Double(i) / 30.0,
                                               luma: UInt8(20 + i * 12)))
        }
        // 第 1 对提交后在途，后 2 对被跳过
        XCTAssertEqual(backend.submitCount, 1)
        XCTAssertEqual(sched.snapshot().skippedBacklog, 2)
        // 排空后下一对恢复提交
        backend.finishPending()
        backend.holdCompletion = false
        sched.submit(FakeBackend.makeFrame(id: 5, hostSeconds: 4.0 / 30.0, luma: 68))
        XCTAssertEqual(backend.submitCount, 2)
        XCTAssertEqual(sched.snapshot().skippedBacklog, 2)
    }

    func testQueueTrimDropsOldest() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend, maxQueue: 2)
        // 连续塞 4 帧（不同亮度，避免被当成重复帧），不消费
        for i in 0..<4 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1), hostSeconds: Double(i) / 30.0, luma: UInt8(20 + i * 30)))
        }
        // 队列硬上限 2 倍容量（超容先转填帧保节拍，长积压才真丢）
        XCTAssertLessThanOrEqual(sched.snapshot().queued, 4)
    }
}

extension PresentationSchedulerTests {
    func testPendingExpiryRecoversInterpolation() {
        // 后端回调丢失：pending 过期回收后下一对恢复插帧（旧版永久跳过）
        let plan = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 2)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 20))
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 32))
        XCTAssertEqual(backend.submitCount, 1)
        // 0.3 秒后（>250ms 过期阈值）新帧到达：回收丢失请求并恢复提交
        backend.holdCompletion = false
        sched.submit(FakeBackend.makeFrame(id: 3, hostSeconds: 0.3, luma: 44))
        XCTAssertEqual(sched.snapshot().expiredRequests, 1)
        XCTAssertEqual(backend.submitCount, 2)
    }

    func testHeadOfLineGraceFillsInterpPresentsSourceNext() {
        // 插帧槽没就绪只等半个输出间隔：2×30 插帧槽 0.05，
        // target 0.062（晚 12ms > 宽限 8.3ms、下一槽已到期）填上一帧
        // 保节拍，不丢槽、不堵队列；下一 tick 源帧呈现。
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 24))
        let r = sched.nextFrame(forTarget: 0.062)
        XCTAssertEqual(sched.snapshot().filledLate, 1)   // 填帧保节拍
        XCTAssertEqual(sched.snapshot().droppedLate, 0)  // 不计迟到丢帧
        XCTAssertEqual(r?.id, 1)   // 填上一唯一帧
        let r2 = sched.nextFrame(forTarget: 0.067)
        XCTAssertEqual(r2?.id, 2)  // 源帧槽随即呈现
    }
}

extension PresentationSchedulerTests {
    func testBurstLateWaveFillsAndKeepsCadence() {
        // 全屏周期突降回归（2027-01-02 diagnostics.log）：源交付塌陷后
        // 成串到达、后端未完成，旧版队头整波丢槽出帧腰斩。
        // 新版逐槽填帧：presented 不断、droppedLate 不涨、自适应延迟抬高。
        let plan = FrameRatePlanner.forced(sourceFPS: 24, displayHz: 160, multiplier: 3)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend,
                                          headroom: PhaseMath.metalFlowHeadroom)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 20))
        _ = sched.nextFrame(forTarget: 0)
        // 4 对源帧成串到达（后端一直不完成 = 塌陷后积压）
        for i in 1...4 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1),
                                               hostSeconds: Double(i) / 24.0,
                                               luma: UInt8(20 + i * 10)))
        }
        // 以 160Hz tick 消费 0.5 秒
        var presentedBefore = sched.snapshot().presented
        var t = 0.0
        while t < 0.5 {
            _ = sched.nextFrame(forTarget: t)
            t += 1.0 / 160.0
        }
        let st = sched.snapshot()
        XCTAssertGreaterThan(st.filledLate, 0, "迟到槽应填帧而非丢弃")
        XCTAssertEqual(st.droppedLate, 0, "填帧不计迟到丢帧，看门狗不误降级")
        XCTAssertGreaterThan(st.presented - presentedBefore, 10, "出帧节拍应保持")
        XCTAssertGreaterThan(st.adaptiveExtraDelayMs, 0, "自适应 headroom 应抬高")
        XCTAssertLessThanOrEqual(st.adaptiveExtraDelayMs, 40.0, "自适应延迟有上限")
        presentedBefore = st.presented
        _ = presentedBefore
    }

    func testAdaptiveExtraDelayDecaysWhenStable() {
        // 填帧抬高自适应延迟后，稳定提交（无新填帧）5 秒后逐对衰减。
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 24))
        _ = sched.nextFrame(forTarget: 0.100)   // 填帧，抬延迟
        let raised = sched.snapshot().adaptiveExtraDelayMs
        XCTAssertGreaterThan(raised, 0)
        // 后端恢复，6 秒后继续提交：衰减开始
        backend.holdCompletion = false
        backend.finishPending()
        for i in 0..<30 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(10 + i),
                                               hostSeconds: 6.0 + Double(i) / 30.0,
                                               luma: UInt8(30 + (i % 8) * 10)))
        }
        XCTAssertLessThan(sched.snapshot().adaptiveExtraDelayMs, raised)
    }
}


extension PresentationSchedulerTests {
    // 2027-01-02 偶尔卡顿：固定 MAD>18 在动作场面误判切镜 2–5 次/秒，
    // 每次冻结一对插帧。自适应阈值应救回，静场真切镜仍检出。
    func testEffectiveSceneCutAdaptive() {
        // 静场（EMA 低）真切镜 MAD 52 → 判切镜
        XCTAssertTrue(FrameAnalysis.effectiveSceneCut(mad: 52, recentMadEMA: 2, gapRatio: 1))
        // 动作场面（EMA 12）运镜 MAD 22 → 不判（旧固定阈值会误判冻结）
        XCTAssertFalse(FrameAnalysis.effectiveSceneCut(mad: 22, recentMadEMA: 12, gapRatio: 1))
        // 动作场面真切镜 MAD 52 → 仍判（封顶 36）
        XCTAssertTrue(FrameAnalysis.effectiveSceneCut(mad: 52, recentMadEMA: 12, gapRatio: 1))
        // 缺帧间隙运动累积 MAD 25 → 不判，跨隙插帧
        XCTAssertFalse(FrameAnalysis.effectiveSceneCut(mad: 25, recentMadEMA: 3, gapRatio: 2))
        // 缺帧 + MAD 60 → 必是真切镜
        XCTAssertTrue(FrameAnalysis.effectiveSceneCut(mad: 60, recentMadEMA: 3, gapRatio: 2))
        // 低于固定阈值永不判
        XCTAssertFalse(FrameAnalysis.effectiveSceneCut(mad: 10, recentMadEMA: 1, gapRatio: 1))
    }

    // 缺一帧（间隔 2 个源间隔）3× 且帧率已确认与计划一致时跨隙：
    // 相位数量保持正常 2 个（只拉长槽距均匀铺），绝不增相位——
    // v0.15.5 生成 5 相位把后端压过载是卡顿回归根因（v0.15.6）。
    func testGapPairInterpolatesAcrossGapWithoutExtraPhases() {
        let plan = RatePlan(sourceFPS: 24, displayHz: 160, targetFPS: 72,
                            ratio: 3, integerMultiplier: 3, judderFree: false, note: nil)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)
        // 先喂 90 帧 24fps 让帧率识别确认 24（与计划一致）
        for i in 0..<90 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1),
                                               hostSeconds: Double(i) / 24.0,
                                               luma: UInt8(40 + (i % 5) * 4)))
        }
        XCTAssertEqual(sched.snapshot().detectedSourceFPS, 24, accuracy: 0.1)
        XCTAssertEqual(backend.lastPhases.count, 2)
        // 缺一帧：间隔 2/24，跨隙但仍 2 个相位（1/3、2/3 铺满间隙）
        sched.submit(FakeBackend.makeFrame(id: 200, hostSeconds: 91.0 / 24.0, luma: 48))
        XCTAssertEqual(backend.lastPhases.count, 2)
        XCTAssertEqual(backend.lastPhases.first ?? 0, Float(1.0 / 3.0), accuracy: 0.001)
        XCTAssertEqual(backend.lastPhases.last ?? 0, Float(2.0 / 3.0), accuracy: 0.001)
        XCTAssertEqual(sched.snapshot().gapInterpolated, 1)
        XCTAssertEqual(sched.snapshot().sceneCuts, 0)
    }

    // 帧率未确认（名义 30 计划、真实 24 源间隔 66ms）时不触发跨隙：
    // 这正是 v0.15.5 鸡生蛋的起点——计划与真实源不一致时「缺帧」
    // 只是源本身慢，增相位只会过载后端、压低入帧、永不重规划。
    func testGapNotTriggeredBeforeRateConfirmed() {
        let plan = RatePlan(sourceFPS: 30, displayHz: 160, targetFPS: 90,
                            ratio: 3, integerMultiplier: 3, judderFree: false, note: nil)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 40))
        _ = sched.nextFrame(forTarget: 0)
        // 间隔 66ms = 2 个计划间隔，旧版会生成 5 相位
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 2.0 / 30.0, luma: 48))
        XCTAssertEqual(backend.submitCount, 1)
        XCTAssertEqual(backend.lastPhases.count, 2)
        XCTAssertEqual(sched.snapshot().gapInterpolated, 0)
        XCTAssertEqual(sched.snapshot().detectedSourceFPS, 0)
    }

    // 切镜 MetalFlow 改混合不冻结（SVP Blend adjacent）；
    // 非 MetalFlow 保持旧填帧（testSceneCutSkipsInterpolation 覆盖）。
    func testSceneCutMetalFlowBlendsInsteadOfFreezing() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        backend.backendID = .metalFlow
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 16))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 235))
        XCTAssertEqual(sched.snapshot().sceneCuts, 1)
        XCTAssertEqual(backend.submitCount, 1, "切镜应提交混合请求而非填帧冻结")
        XCTAssertTrue(backend.lastBlendOnly)
    }

    // 后端积压 MetalFlow 改便宜混合保持运动连续，不填冻结帧；
    // 非 MetalFlow 积压跳过行为不变（testBacklogSkipsInterpInsteadOfQueueing）。
    func testBacklogMetalFlowBlendsInsteadOfFreezing() {
        let plan = FrameRatePlanner.forced(sourceFPS: 30, displayHz: 160, multiplier: 4)
        let backend = FakeBackend()
        backend.backendID = .metalFlow
        backend.holdCompletion = true
        let sched = PresentationScheduler(plan: plan, backend: backend)
        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 20))
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 32))
        XCTAssertEqual(backend.submitCount, 1)
        XCTAssertFalse(backend.lastBlendOnly, "正常对走光流")
        // 上一对未完成（积压）：本对应提交 blendOnly 混合而非跳过冻结
        sched.submit(FakeBackend.makeFrame(id: 3, hostSeconds: 2.0 / 30.0, luma: 44))
        XCTAssertEqual(backend.submitCount, 2)
        XCTAssertTrue(backend.lastBlendOnly)
        XCTAssertEqual(sched.snapshot().skippedBacklog, 0)
    }
}

extension PresentationSchedulerTests {
    // MetalFlow blendOnly 端到端（真 GPU）：跳光流同点混合，
    // 黑(16)+白(235) t=0.5 → 中灰；空 flow 缓冲占位不崩、必回调。
    func testMetalFlowBlendOnly8Bit() throws {
        let backend = MetalFlowBackend()
        do {
            try backend.prepare(InterpolationConfig(width: 320, height: 180,
                                                    pixelFormat: .nv12,
                                                    phases: [0.5], multiplier: 2))
        } catch { throw XCTSkip("MetalFlow prepare 不可用: \(error)") }
        defer { backend.teardown() }
        func frame(id: UInt64, t: Double, luma: UInt8) -> FramePacket {
            let buf = FakeBackend.makeBuffer(width: 320, height: 180)!
            CVPixelBufferLockBaseAddress(buf, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let ptr = y.assumingMemoryBound(to: UInt8.self)
                for r in 0..<180 { memset(ptr + r * stride, Int32(luma), 320) }
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
                let ptr = uv.assumingMemoryBound(to: UInt8.self)
                for r in 0..<90 { memset(ptr + r * stride, 128, 320) }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            return FramePacket(id: id, pts: CMTime(value: Int64(t * 30), timescale: 30),
                               hostTime: MonotonicClock.ticks(fromSeconds: t),
                               format: VideoFormat(width: 320, height: 180,
                                                   nominalFPS: 30, pixelFormat: .nv12),
                               buffer: buf)
        }
        let outs = backend.dequeueOutputs(1)
        XCTAssertEqual(outs.count, 1)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var captured: Result<InterpolationResult, FLError>?
        backend.submit(InterpolationRequest(previous: frame(id: 1, t: 0, luma: 16),
                                            current: frame(id: 2, t: 1.0 / 30.0, luma: 235),
                                            phases: [0.5], outputs: outs,
                                            blendOnly: true)) { r in
            captured = r
            sem.signal()
        }
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "blendOnly 必须回调")
        guard case .success(let result)? = captured else {
            XCTFail("blendOnly 应成功: \(String(describing: captured))"); return
        }
        XCTAssertEqual(result.frames.count, 1)
        let out = result.frames[0].buffer
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(out)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(out)
        let center = Int(base[90 * stride + 160 * 4 + 2])   // BGRA 的 R
        XCTAssertTrue((100...160).contains(center), "中灰应约 127，实得 \(center)")
    }

    // 10-bit P010 blendOnly：warp_blend_p010 混合分支写 Y/UV 格式正确。
    func testMetalFlowBlendOnly10Bit() throws {
        let backend = MetalFlowBackend()
        do {
            try backend.prepare(InterpolationConfig(width: 320, height: 180,
                                                    pixelFormat: .p010,
                                                    phases: [0.5], multiplier: 2))
        } catch { throw XCTSkip("MetalFlow prepare 不可用: \(error)") }
        defer { backend.teardown() }
        func frame(id: UInt64, t: Double, y10: UInt16) -> FramePacket {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let rc = CVPixelBufferCreate(kCFAllocatorDefault, 320, 180,
                                         kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                         attrs as CFDictionary, &pb)
            XCTAssertEqual(rc, kCVReturnSuccess)
            let buf = pb!
            CVPixelBufferLockBaseAddress(buf, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0) / 2
                let ptr = y.assumingMemoryBound(to: UInt16.self)
                for r in 0..<180 { for c in 0..<320 { ptr[r * stride + c] = y10 << 6 } }
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1) / 2
                let ptr = uv.assumingMemoryBound(to: UInt16.self)
                for r in 0..<90 { for c in 0..<320 { ptr[r * stride + c] = 512 << 6 } }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            return FramePacket(id: id, pts: CMTime(value: Int64(t * 30), timescale: 30),
                               hostTime: MonotonicClock.ticks(fromSeconds: t),
                               format: VideoFormat(width: 320, height: 180,
                                                   nominalFPS: 30, pixelFormat: .p010),
                               buffer: buf)
        }
        let outs = backend.dequeueOutputs(1)
        XCTAssertEqual(outs.count, 1)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var captured: Result<InterpolationResult, FLError>?
        backend.submit(InterpolationRequest(previous: frame(id: 1, t: 0, y10: 64),
                                            current: frame(id: 2, t: 1.0 / 30.0, y10: 940),
                                            phases: [0.5], outputs: outs,
                                            blendOnly: true)) { r in
            captured = r
            sem.signal()
        }
        XCTAssertEqual(sem.wait(timeout: .now() + 5), .success, "blendOnly 必须回调")
        guard case .success(let result)? = captured else {
            XCTFail("blendOnly 应成功: \(String(describing: captured))"); return
        }
        XCTAssertEqual(result.frames.count, 1)
        let out = result.frames[0].buffer
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let yBase = CVPixelBufferGetBaseAddressOfPlane(out, 0)!
            .assumingMemoryBound(to: UInt16.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(out, 0) / 2
        let centerY10 = Int(yBase[90 * stride + 160]) >> 6
        XCTAssertTrue((400...620).contains(centerY10),
                      "P010 中灰 Y10 应约 502，实得 \(centerY10)")
    }

    // 2027-01-02 19:17 崩溃回归：管线重建（帧率重规划）时 teardown+释放旧
    // backend，在途 warp/convert 完成回调释放纹理时 textureCache 已死 → SIGSEGV。
    // 提交后立刻 teardown 并释放 backend，completion 必须回调且不崩。
    func testMetalFlowTeardownReleaseWhileInFlight() throws {
        func frame(id: UInt64, t: Double, luma: UInt8) -> FramePacket {
            let buf = FakeBackend.makeBuffer(width: 640, height: 360)!
            CVPixelBufferLockBaseAddress(buf, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let ptr = y.assumingMemoryBound(to: UInt8.self)
                for r in 0..<360 { memset(ptr + r * stride, Int32(luma), 640) }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            return FramePacket(id: id, pts: CMTime(value: Int64(t * 30), timescale: 30),
                               hostTime: MonotonicClock.ticks(fromSeconds: t),
                               format: VideoFormat(width: 640, height: 360,
                                                   nominalFPS: 30, pixelFormat: .nv12),
                               buffer: buf)
        }
        for round in 0..<5 {
            var backend: MetalFlowBackend? = MetalFlowBackend()
            do {
                try backend!.prepare(InterpolationConfig(width: 640, height: 360,
                                                         pixelFormat: .nv12,
                                                         phases: [0.5], multiplier: 2))
            } catch { throw XCTSkip("MetalFlow prepare 不可用: \(error)") }
            let sem = DispatchSemaphore(value: 0)
            let outs = backend!.dequeueOutputs(1)
            XCTAssertEqual(outs.count, 1)
            backend!.submit(InterpolationRequest(
                previous: frame(id: 1, t: Double(round), luma: 40),
                current: frame(id: 2, t: Double(round) + 1.0 / 30.0, luma: 200),
                phases: [0.5], outputs: outs, blendOnly: round % 2 == 0)) { _ in
                sem.signal()
            }
            // 不等完成立刻拆管线并释放 backend（模拟重规划重建）
            backend!.teardown()
            backend = nil
            XCTAssertEqual(sem.wait(timeout: .now() + 5), .success,
                           "第 \(round) 轮 teardown 后 completion 必须回调")
        }
    }
}

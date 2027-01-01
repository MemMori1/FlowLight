import CoreMedia
import CoreVideo
import XCTest
@testable import FlowLightKit

private final class FakeBackend: InterpolationBackend {
    let id: BackendID = .llfi
    var displayName: String { "Fake" }
    var submitCount = 0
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
        // 重复帧不跑插帧，但相位槽要填上一帧，出帧节拍保持 60fps
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend)

        sched.submit(FakeBackend.makeFrame(id: 1, hostSeconds: 0, luma: 40))
        _ = sched.nextFrame(forTarget: 0)
        sched.submit(FakeBackend.makeFrame(id: 2, hostSeconds: 1.0 / 30.0, luma: 40))
        XCTAssertEqual(backend.submitCount, 0)

        // 相位槽 0.05 应呈现上一帧（不是 repeated tick），源帧槽 0.0667 呈现新帧
        let phase = sched.nextFrame(forTarget: 0.050)
        XCTAssertEqual(phase?.id, 1)
        let src = sched.nextFrame(forTarget: 1.0 / 15.0)
        XCTAssertEqual(src?.id, 2)
        let st = sched.snapshot()
        XCTAssertEqual(st.presented, 3)
        XCTAssertEqual(st.repeated, 0)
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

    func testLateSlotIsDropped() {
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

        // 晚到 50ms（> 1.5 × 1/60 = 25ms）→ 丢插帧槽，返回源帧
        let r2 = sched.nextFrame(forTarget: 0.100)
        XCTAssertEqual(r2?.id, 2)
        XCTAssertEqual(sched.snapshot().droppedLate, 1)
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

    func testQueueTrimDropsOldest() {
        let plan = makePlan(30, 60)
        let backend = FakeBackend()
        let sched = PresentationScheduler(plan: plan, backend: backend, maxQueue: 2)
        // 连续塞 4 帧（不同亮度，避免被当成重复帧），不消费
        for i in 0..<4 {
            sched.submit(FakeBackend.makeFrame(id: UInt64(i + 1), hostSeconds: Double(i) / 30.0, luma: UInt8(20 + i * 30)))
        }
        XCTAssertLessThanOrEqual(sched.snapshot().queued, 2)
    }
}

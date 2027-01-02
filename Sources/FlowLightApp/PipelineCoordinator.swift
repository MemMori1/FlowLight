import AVFoundation
import AppKit
import FlowLightKit
import Foundation
import ScreenCaptureKit

/// P1–P3：采集 → 调度器 → 插帧后端（LLFI / MetalFlow）→ 呈现；支持切换源 / 热插拔。
enum TestPatternKind {
    case p1080, p720, p4k
    var formatIndex: Int {
        switch self { case .p1080: return 0; case .p4k: return 2; case .p720: return 3 }
    }
}

final class PipelineCoordinator {
    private(set) var sourceLabel: String = "未启动"
    private(set) var modeLabel: String = "—"
    private(set) var planLabel: String = "—"
    private(set) var displayHz: Double = 60
    private(set) var currentDeviceID: String?

    private var source: CaptureSource?
    private var backend: InterpolationBackend?
    private var scheduler: PresentationScheduler?
    private var startTime: Double = 0
    private var currentFormat: VideoFormat?
    private var recorder: Recorder?
    private var recordingStart: Double = 0
    private var audio: AudioPipeline?
    private var audioCapture: AudioCaptureService?
    var audioEnabled = true

    // FR-05 插帧模式；FR-06 降级
    enum InterpolationMode: String { case auto, adaptive, off, x2, x3, x4 }
    var interpolationMode: InterpolationMode = .auto
    private var degradeLevel = 0          // 0 正常 → 1 跳过 LLFI → 2 直通
    private var lastDroppedLate: UInt64 = 0
    private var watchdogRestart = false      // 本次重启是看门狗触发的（不要重置 degradeLevel）
    private var lastDegradeAt: Double = 0
    private var restartAction: (() -> Void)?

    // FR-14 设备档案 / 插帧参数；FR-21 录制源
    var formatPreference: ((String) -> String?)?
    var onFormatChosen: ((String, String) -> Void)?
    var interpSigma: Double = 4.0
    var interpMaxFlow: Float = 128
    var interpConfMin: Float = 0.02

    enum RecordSource { case capture, display }
    var recordSource: RecordSource = .capture
    private var lastRecordedKey = ""
    var audioOffsetMs: Double = 0
    var preferHDR = false
    private var currentVideoDelay: Double = 0
    private var planDelayMs: Double = 0
    var recordingCodec: Recorder.Codec = .hevc
    /// 自动分段（秒）；0 = 不分段。默认 10 分钟（崩溃最多丢一段）。
    var recordingSegmentSeconds: Double = 600
    var recordingBitrateMbps: Int = 60

    // MARK: - 启动 / 选择源

    func start() {
        // 测试用：FL_TEST_FORMAT=4k / 720p 直接进测试图案
        if let f = ProcessInfo.processInfo.environment["FL_TEST_FORMAT"]?.lowercased() {
            if f == "1080" || f == "1080p" { selectTestPattern(.p1080, reason: "FL_TEST_FORMAT"); return }
            if f == "4k" { selectTestPattern(.p4k, reason: "FL_TEST_FORMAT"); return }
            if f == "720p" { selectTestPattern(.p720, reason: "FL_TEST_FORMAT"); return }
            if f == "hdr" { selectTestPattern(.p1080, reason: "FL_TEST_FORMAT", hdr: true); return }
        }
        let devices = UVCCaptureSource.discover()
        if let dev = devices.first {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    DispatchQueue.main.async {
                        if granted { self?.selectDevice(dev) } else { self?.selectTestPattern(.p1080, reason: "无摄像头权限") }
                    }
                }
                return
            }
            if status == .authorized { selectDevice(dev); return }
        }
        selectTestPattern(.p1080, reason: devices.isEmpty ? "未检测到采集设备" : "无摄像头权限")
    }

    func selectDisplay(_ display: SCDisplay) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0 }
        let s = ScreenCaptureSource(display: display)
        let fmt = s.availableFormats[0]
        currentDeviceID = s.id
        source = s
        sourceLabel = "\(s.displayName) · \(fmt.label)"
        restartAction = { [weak self] in self?.selectDisplay(display) }
        setupPipeline(source: s, format: fmt)
    }

    /// 源中断提示（窗口关闭/最小化等）：HUD 显示，预览保留最后一帧不黑屏。
    private(set) var noticeLabel: String?
    /// 源事件回调（App 层刷新源列表用）。
    var onSourceEvent: ((String) -> Void)?

    func selectWindow(_ window: SCWindow) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0 }
        let s = WindowCaptureSource(window: window)
        let fmt = s.availableFormats[0]
        currentDeviceID = s.id
        source = s
        sourceLabel = "窗口 · \(s.displayName) · \(fmt.label)"
        restartAction = { [weak self] in self?.selectWindow(window) }
        setupPipeline(source: s, format: fmt)
    }

    func selectDevice(_ dev: AVCaptureDevice) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0 }
        restartAction = { [weak self] in self?.selectDevice(dev) }
        let s = UVCCaptureSource(device: dev)
        let pref = formatPreference?(dev.uniqueID)
        guard let fmt = s.availableFormats.first(where: { $0.label == pref }) ?? s.pickDefaultFormat(preferHDR: preferHDR) else {
            selectTestPattern(.p1080, reason: "设备没有可用格式")
            return
        }
        onFormatChosen?(dev.uniqueID, fmt.label)
        currentDeviceID = dev.uniqueID
        source = s
        sourceLabel = "\(s.displayName) · \(fmt.label)"
        setupPipeline(source: s, format: fmt)
    }

    func selectTestPattern(_ kind: TestPatternKind, reason: String = "手动选择", hdr: Bool = false) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0 }
        restartAction = { [weak self] in self?.selectTestPattern(kind, reason: reason, hdr: hdr) }
        let s = TestPatternSource()
        let fmt = hdr ? s.availableFormats[4] : s.availableFormats[kind.formatIndex]
        currentDeviceID = nil
        source = s
        sourceLabel = "测试图案（\(reason)）· \(fmt.label)"
        setupPipeline(source: s, format: fmt)
    }

    private func stopCurrent() {
        source?.stop()
        source = nil
        backend?.teardown()
        backend = nil
        scheduler = nil
        audioCapture?.stop()
        audioCapture = nil
        audio?.stop()
        audio = nil
    }

    // MARK: - 音频（P3b）

    private func startAudio(videoDelay: Double) {
        guard audioEnabled else { return }
        guard AudioCaptureService.discoverAudioDevice() != nil else { return }   // 无音频输入设备 → 静默跳过
        currentVideoDelay = videoDelay
        guard let pipe = AudioPipeline(clock: AVSyncClock(videoDelay: videoDelay, userOffsetMs: audioOffsetMs, targetBuffer: 0.04)) else { return }
        do { try pipe.start() } catch {
            NSLog("FlowLight: audio engine start failed \(error)")
            return
        }
        let cap = AudioCaptureService()
        cap.onSamples = { [weak self, weak pipe] samples, host in
            pipe?.push(samples)
            // P1-3：音频 PTS 用采集时刻对齐视频时间轴（不再从 0 开始数样本）
            self?.recorder?.appendAudio(samples, hostTime: host)
        }
        do {
            try cap.start()
        } catch {
            NSLog("FlowLight: audio capture unavailable: \(error)")
            pipe.stop()
            return
        }
        audio = pipe
        audioCapture = cap
        NSLog("FlowLight: audio on（videoDelay %.1fms）", videoDelay * 1000)
    }

    // MARK: - 管线

    private func setupPipeline(source: CaptureSource, format: VideoFormat) {
        displayHz = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        let plan: RatePlan
        switch interpolationMode {
        case .auto:
            var p = FrameRatePlanner.plan(sourceFPS: format.nominalFPS, displayHz: displayHz,
                                          capability: .integerOnly(maxMultiplier: 4))
            // P0 实测：60fps 源做 2×→120fps 的每帧预算只有 8.33ms，而 LLFI 1080p 2× 约 12ms
            // （MetalFlow 更慢 15–20ms）→ 跟不上。自动模式下 60fps 源直接直通（120Hz 屏上每帧显示 2 次，无抖动）。
            // 自动不走有理倍率：160Hz 屏 + 30fps 源会选到 4×（120fps），LLFI 4× 实测 35ms > 33ms 预算 → 掉帧；
            // 想填满刷新率用自适应模式（用户显式选择，预算风险由封顶 + 看门狗兜底）。
            if format.nominalFPS >= 59, !p.isPassthrough {
                p = FrameRatePlanner.forced(sourceFPS: format.nominalFPS, displayHz: displayHz, multiplier: 1)
            }
            plan = p
        case .adaptive:
            // 目标 = min(刷新率, 源×4)；源 ≥59fps planner 内封顶 120fps。
            // 看门狗降级一级时再封顶 120fps（目标/相位数降一档），二级直通，均不黑屏。
            plan = FrameRatePlanner.adaptive(sourceFPS: format.nominalFPS, displayHz: displayHz,
                                             maxTargetFPS: degradeLevel >= 1 ? 120 : nil)
        case .off: plan = FrameRatePlanner.forced(sourceFPS: format.nominalFPS, displayHz: displayHz, multiplier: 1)
        case .x2: plan = FrameRatePlanner.forced(sourceFPS: format.nominalFPS, displayHz: displayHz, multiplier: 2)
        case .x3: plan = FrameRatePlanner.forced(sourceFPS: format.nominalFPS, displayHz: displayHz, multiplier: 3)
        case .x4: plan = FrameRatePlanner.forced(sourceFPS: format.nominalFPS, displayHz: displayHz, multiplier: 4)
        }
        // 顶栏/HUD 标明实际倍率与目标帧率（自适应带前缀，降级后在下方追加标记）
        let baseLabel = plan.isPassthrough ? "直通"
            : String(format: "%.2f× → %d fps", plan.ratio, Int(plan.targetFPS.rounded()))
        planLabel = (interpolationMode == .adaptive && !plan.isPassthrough) ? "自适应 \(baseLabel)" : baseLabel

        let tPrep = MonotonicClock.now()
        let backend = makeBackend(format: format, plan: plan)
        let prepMs = (MonotonicClock.now() - tPrep) * 1000
        if prepMs > 50 { NSLog("FlowLight: backend prepare %.0f ms（%@）", prepMs, modeLabel) }
        if modeLabel.hasPrefix("直通") { planLabel = "直通" }
        else if degradeLevel >= 1, interpolationMode == .adaptive { planLabel += "（降级）" }
        let sched = PresentationScheduler(plan: plan, backend: backend)
        scheduler = sched
        startTime = MonotonicClock.now()
        currentFormat = format
        lastDroppedLate = 0
        planDelayMs = sched.delay * 1000

        noticeLabel = nil
        let sourceID = source.id
        source.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.source?.id == sourceID else { return }
                switch event {
                case .started:
                    self.noticeLabel = nil
                case .interrupted(let msg):
                    self.noticeLabel = "源中断：\(msg)（保留最后一帧，选其他源继续）"
                    NSLog("FlowLight: source interrupted: %@", msg)
                    self.onSourceEvent?(msg)
                case .error(let e):
                    self.noticeLabel = "源错误：\(e)（保留最后一帧，选其他源继续）"
                    NSLog("FlowLight: source error: %@", "\(e)")
                    self.onSourceEvent?("\(e)")
                case .stopped:
                    break
                }
            }
        }
        source.onFrame = { [weak self, weak sched] packet in
            sched?.submit(packet)
            self?.recorder?.append(packet)
        }
        do {
            try source.start(format: format)
        } catch {
            NSLog("FlowLight: source start failed \(error)")
        }
        NSLog("FlowLight: pipeline \(sourceLabel) | \(modeLabel) | \(planLabel) | display \(Int(displayHz))Hz")
        startAudio(videoDelay: sched.delay)
    }

    private func makeBackend(format: VideoFormat, plan: RatePlan) -> InterpolationBackend {
        if degradeLevel >= 2 {
            modeLabel = "直通（降级）"
            return PassthroughBackend()
        }
        if !plan.isPassthrough {
            let integerM = plan.integerMultiplier
            let m = integerM ?? max(2, Int(ceil(plan.ratio)))
            // 有理倍率 plan.phases 为空：MetalFlow prepare 不读 cfg.phases，
            // 相位逐请求经 InterpolationRequest.phases 传（任意相位/个数均可）。
            let cfg = InterpolationConfig(width: format.width, height: format.height,
                                          pixelFormat: format.pixelFormat,
                                          phases: plan.phases, multiplier: m)
            // ① 仅整数倍 + ≤1080p + NV12 → LLFI（降级时跳过）。
            // 4× 例外：LLFI 1080p 4× 实测 ~35ms > 30fps 源 33ms/对预算，必然掉帧被看门狗降级，
            // 故源 ≥29fps 的 4× 直接走 MetalFlow（~21ms/对）；24fps 源预算 41.7ms 仍走 LLFI。
            let llfiRateOK = integerM == 2 || (integerM == 4 && format.nominalFPS < 29)
            if llfiRateOK,
               degradeLevel < 1, format.pixelFormat == .nv12, format.width <= 1920, format.height <= 1080 {
                let b = LLFIBackend()
                do {
                    try b.prepare(cfg)
                    modeLabel = "LLFI \(m)×"
                    return b
                } catch {
                    NSLog("FlowLight: LLFI prepare failed: \(error)")
                }
            }
            // ② 其它（3×/有理倍率 / >1080p / LLFI 不可用或降级跳过）→ MetalFlow
            let mf = MetalFlowBackend()
            mf.sigma = Float(interpSigma)
            mf.maxFlow = interpMaxFlow
            mf.confMin = interpConfMin
            do {
                try mf.prepare(cfg)
                modeLabel = integerM != nil ? "MetalFlow \(m)×"
                    : String(format: "MetalFlow %.2f×", plan.ratio)
                return mf
            } catch {
                NSLog("FlowLight: MetalFlow prepare failed: \(error)")
            }
        }
        modeLabel = "直通"
        return PassthroughBackend()
    }

    func nextFrame(forTarget target: Double) -> FramePacket? {
        guard let f = scheduler?.nextFrame(forTarget: target) else { return nil }
        if recorder != nil, recordSource == .display {
            let key = "\(f.id)-\(f.pts.value)-\(f.flags.rawValue)"
            if key != lastRecordedKey {
                lastRecordedKey = key
                recorder?.append(f)
            }
        }
        return f
    }

    func setAudioOffset(_ ms: Double) {
        audioOffsetMs = ms
        audio?.configure(videoDelay: currentVideoDelay, offsetMs: ms)
    }

    // MARK: - 看门狗（FR-06）

    /// 由 UI 定时器每秒调用：迟到丢帧突增 → 降级一级并重启管线。
    func watchdogTick() {
        guard let s = scheduler?.snapshot() else { return }
        // 启动后 6 秒内不判降级：VT/Metal 冷启动的迟到不算数（冒烟实测第 5 秒仍有启动丢帧）。
        // 宽限期内也要同步基线，否则宽限结束时 delta = 启动以来全部丢帧，必然误降级。
        if MonotonicClock.now() - startTime < 6.0 {
            lastDroppedLate = s.droppedLate
            return
        }
        let delta = s.droppedLate >= lastDroppedLate ? s.droppedLate - lastDroppedLate : 0
        lastDroppedLate = s.droppedLate
        // 冷却 10s：避免降级 → 重启 → 又降级 的循环（每次重启都会新建一个 VT processor，永不释放）
        if MonotonicClock.now() - lastDegradeAt < 10 { return }
        if DegradePolicy().evaluate(lateDelta: delta, consecutiveFailures: 0) == .degrade, degradeLevel < 2 {
            degradeLevel += 1
            lastDegradeAt = MonotonicClock.now()
            watchdogRestart = true
            NSLog("FlowLight: watchdog → 降级到 level %d（迟到 +%llu/s）", degradeLevel, delta)
            restartAction?()
        }
    }

    func restartPipeline() { restartAction?() }

    /// P0 #5：把显示器切到「刷新率是目标帧率整数倍」的档位（如 160Hz 屏 + 60fps 目标 → 120Hz），然后重启管线。
    @discardableResult
    func autoMatchRefreshRate() -> Bool {
        guard let fmt = currentFormat else { return false }
        let plan = FrameRatePlanner.plan(sourceFPS: fmt.nominalFPS, displayHz: displayHz,
                                         capability: .integerOnly(maxMultiplier: 4))
        let target = plan.isPassthrough ? fmt.nominalFPS : plan.targetFPS
        guard let mode = DisplayModeController.bestMode(for: target) else {
            NSLog("FlowLight: 刷新率已匹配（目标 %.0f fps，当前 %.0f Hz）", target, displayHz)
            return false
        }
        let ok = DisplayModeController.setMode(mode)
        NSLog("FlowLight: 切刷新率 %.0fHz → %.0fHz (%@)", displayHz, mode.refreshRate, ok ? "成功" : "失败")
        if ok {
            displayHz = mode.refreshRate
            restartAction?()
        }
        return ok
    }

    /// 结构化读数（与 hudText 同源计算，UI 大字读数卡用）
    func statsSnapshot(presented: UInt64, metalFX: UInt64, gpuMs: Double = 0, presentP50: Double = 0) -> PipelineStats {
        var st = PipelineStats()
        st.sourceLabel = sourceLabel
        st.modeLabel = modeLabel
        st.planLabel = planLabel
        st.displayHz = displayHz
        st.gpuMs = gpuMs
        st.metalFXFrames = metalFX
        st.audioOn = audio != nil
        st.notice = noticeLabel
        st.presentLatencyMs = max(0, presentP50 - planDelayMs)
        st.cpuPercent = ProcessMetrics.cpuPercent()
        st.memoryMB = ProcessMetrics.footprintMB()
        if let s = scheduler?.snapshot() {
            let elapsed = max(0.001, MonotonicClock.now() - startTime)
            st.inFPS = Double(s.submitted) / elapsed
            st.outFPS = Double(s.presented) / elapsed
            st.interpP50Ms = s.interpP50Ms
            st.dropped = s.droppedLate
            st.repeated = s.repeated
        }
        return st
    }

    // MARK: - HUD 文本

    func hudText(presented: UInt64, metalFX: UInt64, gpuMs: Double = 0, presentP50: Double = 0) -> String {
        guard let s = scheduler?.snapshot() else { return "\(sourceLabel) · \(modeLabel)" }
        let elapsed = max(0.001, MonotonicClock.now() - startTime)
        let inFPS = Double(s.submitted) / elapsed
        let outFPS = Double(s.presented) / elapsed
        let audioState = audio == nil ? "关" : "开"
        let base = String(format: "%@\n%@ · %@ · 显示 %.0fHz · MetalFX %llu · 音频 %@\n入 %.0f / 出 %.0f fps · 插帧 p50 %.1fms · 丢 %llu · 重复 %llu\nGPU %.1fms · CPU %.0f%% · 内存 %.0fMB · 呈现延迟(超Δ) p50 %.1fms",
                          sourceLabel, modeLabel, planLabel, displayHz, metalFX, audioState,
                          inFPS, outFPS, s.interpP50Ms, s.droppedLate, s.repeated,
                          gpuMs, ProcessMetrics.cpuPercent(), ProcessMetrics.footprintMB(),
                          max(0, presentP50 - planDelayMs))
        var text = recorder == nil ? base : base + "\n" + recordingLine()
        if let notice = noticeLabel { text += "\n" + notice }
        return text
    }

    // MARK: - 录制（P4）

    var isRecording: Bool { recorder != nil }

    @discardableResult
    func startRecording() -> Bool {
        guard recorder == nil, let fmt = currentFormat else { return false }
        let url = Recorder.defaultURL(codec: recordingCodec)
        if let secs = Recorder.remainingSeconds(codec: recordingCodec, bitrateMbps: recordingBitrateMbps, at: url), secs < 60 {
            NSLog("FlowLight: 磁盘余量不足（%.0f 秒）", secs)
            return false
        }
        let rec = Recorder()
        do {
            let pf: PixelFormat = (recordSource == .display && modeLabel.contains("MetalFlow")) ? .bgra8 : .nv12
            try rec.start(Recorder.Config(codec: recordingCodec, bitrateMbps: recordingBitrateMbps,
                                          width: fmt.width, height: fmt.height, fps: fmt.nominalFPS, url: url,
                                          pixelFormat: pf, segmentSeconds: recordingSegmentSeconds))
        } catch {
            NSLog("FlowLight: 录制启动失败 \(error)")
            return false
        }
        rec.onSegmentFinished = { u in NSLog("FlowLight: 自动分段完成 %@", u.lastPathComponent) }
        recorder = rec
        lastRecordedKey = ""
        recordingStart = MonotonicClock.now()
        NSLog("FlowLight: 开始录制 \(url.path)")
        return true
    }

    func stopRecording(completion: @escaping (URL?) -> Void) {
        guard let rec = recorder else { completion(nil); return }
        recorder = nil
        rec.finish { result in
            let url = try? result.get()
            DispatchQueue.main.async { completion(url) }
        }
    }

    private func recordingLine() -> String {
        guard let rec = recorder else { return "" }
        let st = rec.status()
        let t = Int(MonotonicClock.now() - recordingStart)
        return String(format: "  ● REC %02d:%02d  %@  %llu 帧（丢 %llu）", t / 60, t % 60, recordingCodec.label, st.frames, st.dropped)
    }

    func stop() {
        stopCurrent()
    }
}

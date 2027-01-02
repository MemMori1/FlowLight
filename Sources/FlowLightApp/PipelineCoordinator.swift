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
    private var micCapture: AudioCaptureService?
    var audioEnabled = true
    /// 混音参数（源音量/麦克风/监听延迟/降噪），设置页改动实时生效
    private(set) var audioMix = AudioMixSettings()
    private let micDSP = AudioDSP()
    private let micMixBuffer = MicMixBuffer()
    /// 麦克风状态行（设置页显示：设备名/不可用原因）
    private(set) var micStatus: String = ""
    var onMicStatusChanged: ((String) -> Void)?
    private var sourceAudioDeviceID: String?

    // FR-05 插帧模式；FR-06 降级
    enum InterpolationMode: String { case auto, adaptive, off, x2, x3, x4 }
    var interpolationMode: InterpolationMode = .auto
    /// 出帧方式：multiplier 按倍率（interpolationMode）/ targetFPS 按特定帧率。
    enum OutputMode: String { case multiplier, targetFPS }
    var outputMode: OutputMode = .multiplier
    /// 特定帧率目标 fps，规划时吸附当前刷新率整除档（160→160/80/53/40…）。
    var targetFPS: Double = 80
    // 降级阶梯（2027-01-02）：每升一级实际负载降一档——强制倍率降一档（4×→3×→2×→直通）、
    // 自适应降倍率/目标封顶、自动跳过 LLFI；3 级一律直通。旧版 1 级对强制/自适应 30fps 无效。
    private var degradeLevel = 0
    private var lastDroppedLate: UInt64 = 0
    private var lastSkippedBacklog: UInt64 = 0
    private var watchdogRestart = false      // 本次重启是看门狗触发的（不要重置 degradeLevel）
    private var lastDegradeAt: Double = 0
    private var watchdogGate = WatchdogGate()
    private var recoveryGate = RecoveryGate()
    private var currentPlanPassthrough = true
    private var restartAction: (() -> Void)?
    /// 实测真实源帧率（唯一帧率吸附标准值，如电影源 23.976 而非窗口名义 30）。
    /// 调度器确认后由 watchdogTick 写入并重规划；手动换源时清空重新识别。
    private var detectedSourceFPS: Double?
    private var currentPlanSourceFPS: Double = 0
    private var currentPlanTargetFPS: Double = 0
    private var lastRateReplanAt: Double = 0
    // 入/出帧滑动窗口速率（旧版累计平均：全屏卡住后数字慢慢掉、恢复也看不出）
    private var rateWindowAt: Double = 0
    private var rateWindowUnique: UInt64 = 0
    private var rateWindowPresented: UInt64 = 0
    private var windowedInFPS: Double = 0
    private var windowedOutFPS: Double = 0
    // 管线统计落日志（每 10 秒一行，排查丢帧/降级时看真实出帧与丢弃构成）
    private var lastStatsLogAt: Double = 0
    private var lastLogPresented: UInt64 = 0
    private var lastLogDropped: UInt64 = 0
    private var lastLogUnique: UInt64 = 0
    // 帧率突降事件诊断（1 秒采样 → diagnostics.log，见 FrameDropEventDetector）
    var fullscreenForDiagnostics = false
    var chromeVisibleForDiagnostics = true
    private var dropDetector = FrameDropEventDetector()
    private var lastDiagAt: Double = 0
    private var lastDiagPresented: UInt64 = 0
    private var lastDiagUnique: UInt64 = 0
    private var lastDiagDropped: UInt64 = 0
    private var lastDiagHead: UInt64 = 0
    private var lastDiagSkipped: UInt64 = 0
    private var lastDiagStale: UInt64 = 0

    // FR-14 设备档案 / 插帧参数；FR-21 录制源
    var formatPreference: ((String) -> String?)?
    var onFormatChosen: ((String, String) -> Void)?
    var interpSigma: Double = 4.0
    /// 插帧引擎：auto/opticalFlow 光流，rife 神经（仅整数 2×/4× SDR，其余回退光流）
    var interpEngine: String = "auto"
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
    // 回溯录制：常驻 HEVC 环形缓冲（码率封顶 30Mbps 防内存爆，120s ≈ 450MB 上限）
    var replayEnabled = false
    var replaySeconds = 60
    private let replayBuffer = ReplayBuffer()
    private var lastReplayMessage = ""
    private var lastReplayMessageAt: Double = 0
    /// 自动分段（秒）；0 = 不分段。默认 10 分钟（崩溃最多丢一段）。
    var recordingSegmentSeconds: Double = 600
    var recordingBitrateMbps: Int = 60

    // 裁剪 + 光标隐藏
    /// 屏幕/窗口源采集是否带光标（采集卡信号自带光标，不适用）。改动需重启源。
    var hideCursor = true
    private(set) var currentSourceKind: CaptureKind?
    var cropMode: CropMode = .off
    /// 当前显示裁剪矩形（源像素坐标；nil = 不裁/未识别）。呈现层用它裁，
    /// 插帧跑全幅不受影响。
    private(set) var displayCropRect: CropRect?
    var onCropRectChanged: ((CropRect?) -> Void)?
    /// 全幅模式的目标宽高比（预览区），App 层 tick 时更新。
    var targetAspect: Double = 16.0 / 9.0 {
        didSet {
            if cropMode == .fill, abs(targetAspect - oldValue) > 0.01 { refreshCropRect() }
        }
    }
    private var cropStabilizer = CropStabilizer()
    private var lastCropDetectAt: Double = 0
    private var cropDetecting = false
    private var cropFirstAdopted = false   // auto 首次采纳后刷新一次回溯尺寸
    private let cropQueue = DispatchQueue(label: "flowlight.crop.detect", qos: .userInitiated)
    private let cropPool = CropBufferPool()
    /// 录制/回溯锁定的裁剪矩形：编码尺寸固定，录制中自动黑边变化不改它。
    private var recordingCropRect: CropRect?
    private var replayCropRect: CropRect?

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
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0; detectedSourceFPS = nil; replayBuffer.clear(); resetCropForNewSource() }
        let s = ScreenCaptureSource(display: display, hideCursor: hideCursor)
        let fmt = s.availableFormats[0]
        currentDeviceID = s.id
        source = s
        currentSourceKind = .screen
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
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0; detectedSourceFPS = nil; replayBuffer.clear(); resetCropForNewSource() }
        let s = WindowCaptureSource(window: window, hideCursor: hideCursor)
        let fmt = s.availableFormats[0]
        currentDeviceID = s.id
        source = s
        currentSourceKind = .window
        sourceLabel = "窗口 · \(s.displayName) · \(fmt.label)"
        restartAction = { [weak self] in self?.selectWindow(window) }
        setupPipeline(source: s, format: fmt)
    }

    func selectDevice(_ dev: AVCaptureDevice) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0; detectedSourceFPS = nil; replayBuffer.clear(); resetCropForNewSource() }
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
        currentSourceKind = .uvc
        sourceLabel = "\(s.displayName) · \(fmt.label)"
        setupPipeline(source: s, format: fmt)
    }

    func selectTestPattern(_ kind: TestPatternKind, reason: String = "手动选择", hdr: Bool = false) {
        stopCurrent()
        if watchdogRestart { watchdogRestart = false } else { degradeLevel = 0; detectedSourceFPS = nil; replayBuffer.clear(); resetCropForNewSource() }
        restartAction = { [weak self] in self?.selectTestPattern(kind, reason: reason, hdr: hdr) }
        let s = TestPatternSource()
        let fmt = hdr ? s.availableFormats[4] : s.availableFormats[kind.formatIndex]
        currentDeviceID = nil
        source = s
        currentSourceKind = .testPattern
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
        micCapture?.stop()
        micCapture = nil
        micMixBuffer.clear()
        audio?.stop()
        audio = nil
    }

    // MARK: - 音频（P3b）

    private func startAudio(videoDelay: Double) {
        guard audioEnabled else { return }
        currentVideoDelay = videoDelay
        // 源音频只属于采集卡源：窗口/屏幕/测试源没有系统音频可采，
        // 旧版拿内置麦当源音频延迟播放（自己听自己回声）；现在麦克风归混音路。
        let sourceDev = currentSourceKind == .uvc ? AudioCaptureService.discoverAudioDevice() : nil
        sourceAudioDeviceID = sourceDev?.uniqueID
        // 无源设备但开麦克风也要起引擎（只听/只录麦克风）；都没有才静默跳过
        guard sourceDev != nil || audioMix.micEnabled else { return }
        guard let pipe = AudioPipeline(clock: AVSyncClock(videoDelay: videoDelay, userOffsetMs: audioOffsetMs, targetBuffer: 0.04)) else { return }
        pipe.configureMix(audioMix)
        do { try pipe.start() } catch {
            NSLog("FlowLight: audio engine start failed \(error)")
            return
        }
        audio = pipe
        if let sourceDev {
            let cap = AudioCaptureService(device: sourceDev)
            cap.onSamples = { [weak self, weak pipe] samples, host in
                guard let self else { return }
                pipe?.push(samples)
                // 录制/回溯吃混音后音频：源×音量 + 麦克风×音量（按采集时刻对齐，
                // 监听延迟不进录制）；无麦时就是源×音量软限幅
                let mixed: [Float]
                if self.audioMix.micEnabled {
                    let mic = self.micMixBuffer.pull(frames: samples.count / 2)
                    mixed = AudioDSP.mix(samples, gainA: self.audioMix.sourceVolume,
                                         mic, gainB: self.audioMix.micVolume)
                } else {
                    mixed = samples.map { AudioDSP.softClip($0 * Float(self.audioMix.sourceVolume)) }
                }
                self.recorder?.appendAudio(mixed, hostTime: host)
                self.replayBuffer.appendAudio(mixed, hostTime: host)
            }
            do {
                try cap.start()
                audioCapture = cap
            } catch {
                NSLog("FlowLight: audio capture unavailable: \(error)")
            }
        }
        startMicCapture(sourceDeviceID: sourceDev?.uniqueID)
        NSLog("FlowLight: audio on（videoDelay %.1fms, mic %@）", videoDelay * 1000,
              audioMix.micEnabled ? "on" : "off")
    }

    /// 麦克风混音路：与源音频不同设备才开（同一支麦不能双份叠加）。
    private func startMicCapture(sourceDeviceID: String?) {
        micCapture?.stop(); micCapture = nil
        guard audioEnabled, audioMix.micEnabled, let pipe = audio else {
            setMicStatus(audioMix.micEnabled ? "" : "")
            return
        }
        guard let micDev = AudioCaptureService.discoverMicDevice(excluding: sourceDeviceID) else {
            setMicStatus(sourceDeviceID == nil
                ? "没有检测到麦克风设备，混音未开"
                : "没有独立麦克风设备（源音频已占用唯一输入），混音未开")
            NSLog("FlowLight: mic mix unavailable, no separate device")
            return
        }
        let cap = AudioCaptureService(device: micDev)
        cap.onSamples = { [weak self, weak pipe] samples, host in
            guard let self else { return }
            var mic = samples
            if self.audioMix.micDenoiseEnabled {
                mic = self.micDSP.denoiseMic(mic, strength: self.audioMix.micDenoiseStrength)
            }
            pipe?.pushMic(mic)
            if self.audioCapture != nil {
                // 有源音频：攒进混音缓冲，由源回调按块取（时间轴以源为准）
                self.micMixBuffer.push(mic)
            } else {
                // 无源音频：麦克风直接进录制/回溯
                let gained = mic.map { AudioDSP.softClip($0 * Float(self.audioMix.micVolume)) }
                self.recorder?.appendAudio(gained, hostTime: host)
                self.replayBuffer.appendAudio(gained, hostTime: host)
            }
        }
        do {
            try cap.start()
            micCapture = cap
            setMicStatus("麦克风：\(micDev.localizedName)")
            NSLog("FlowLight: mic mix on (%@)", micDev.localizedName)
        } catch {
            setMicStatus("麦克风不可用：\(error)")
            NSLog("FlowLight: mic capture unavailable: \(error)")
        }
    }

    private func setMicStatus(_ text: String) {
        micStatus = text
        if !text.isEmpty { ScreenPermissionDiagnostics.log("micMix \(text)") }
        DispatchQueue.main.async { [weak self] in self?.onMicStatusChanged?(text) }
    }

    /// 混音参数变更：音量/延迟/降噪实时生效；麦克风开关变化才启停采集。
    func setAudioMix(_ m: AudioMixSettings) {
        let old = audioMix
        audioMix = m.clamped
        audio?.configureMix(audioMix)
        if old.micEnabled != audioMix.micEnabled {
            if audio == nil, audioEnabled, scheduler != nil {
                // 管线未启动时只存参数，setupPipeline 会按新参数起音频（防重复起引擎）
                startAudio(videoDelay: currentVideoDelay)
            } else {
                startMicCapture(sourceDeviceID: sourceAudioDeviceID)
            }
        }
    }

    // MARK: - 管线

    private func setupPipeline(source: CaptureSource, format: VideoFormat) {
        displayHz = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        // 计划一律按实测源帧率（识别后），名义值只是识别前的初始猜测：
        // 24fps 电影源名义 30 时 x3 标称 90fps、相位全错（2027-01-02）。
        let sourceFPS = detectedSourceFPS ?? format.nominalFPS
        let plan: RatePlan
        if outputMode == .targetFPS, interpolationMode != .off {
            // 按特定帧率：目标吸附整除档、倍率封顶 4×、降级逐档降目标。
            // 直通开关（interpolationMode=off / 热键）仍优先。
            plan = degradeLevel >= 3
                ? FrameRatePlanner.forced(sourceFPS: sourceFPS, displayHz: displayHz, multiplier: 1)
                : FrameRatePlanner.fixedTarget(sourceFPS: sourceFPS, displayHz: displayHz,
                                               targetFPS: targetFPS, degradeLevel: degradeLevel)
        } else { switch interpolationMode {
        case .auto:
            var p = FrameRatePlanner.plan(sourceFPS: sourceFPS, displayHz: displayHz,
                                          capability: .integerOnly(maxMultiplier: 4))
            // P0 实测：60fps 源做 2×→120fps 的每帧预算只有 8.33ms，而 LLFI 1080p 2× 约 12ms
            // （MetalFlow 更慢 15–20ms）→ 跟不上。自动模式下 60fps 源直接直通（120Hz 屏上每帧显示 2 次，无抖动）。
            // 自动不走有理倍率：160Hz 屏 + 30fps 源会选到 4×（120fps），LLFI 4× 实测 35ms > 33ms 预算 → 掉帧；
            // 想填满刷新率用自适应模式（用户显式选择，预算风险由封顶 + 看门狗兜底）。
            if sourceFPS >= 59, !p.isPassthrough {
                p = FrameRatePlanner.forced(sourceFPS: sourceFPS, displayHz: displayHz, multiplier: 1)
            }
            plan = p
        case .adaptive:
            // 目标 = min(刷新率, 源×4)；源 ≥59fps planner 内封顶 120fps。
            // 降级阶梯：1 级倍率上限 3×+封顶 120，2 级倍率上限 2×+封顶 90，3 级直通，均不黑屏。
            // （旧版 1 级只封顶 120，30fps 源目标本来就是 120，降级等于没降。）
            if degradeLevel >= 3 {
                plan = FrameRatePlanner.forced(sourceFPS: sourceFPS, displayHz: displayHz, multiplier: 1)
            } else {
                plan = FrameRatePlanner.adaptive(
                    sourceFPS: sourceFPS, displayHz: displayHz,
                    maxMultiplier: degradeLevel == 0 ? 4 : (degradeLevel == 1 ? 3 : 2),
                    maxTargetFPS: degradeLevel == 0 ? nil : (degradeLevel == 1 ? 120 : 90))
            }
        case .off: plan = FrameRatePlanner.forced(sourceFPS: sourceFPS, displayHz: displayHz, multiplier: 1)
        case .x2, .x3, .x4:
            // 强制倍率走预算封顶版：目标不超过刷新率、60fps 源封顶 120fps，
            // 降级每升一级倍率降一档（见 FrameRatePlanner.forcedCapped）。
            let m = interpolationMode == .x2 ? 2 : (interpolationMode == .x3 ? 3 : 4)
            plan = FrameRatePlanner.forcedCapped(sourceFPS: sourceFPS, displayHz: displayHz,
                                                 multiplier: m, degradeLevel: degradeLevel)
        } }
        currentPlanPassthrough = plan.isPassthrough
        currentPlanSourceFPS = plan.sourceFPS
        currentPlanTargetFPS = plan.targetFPS
        // 顶栏/HUD 标明实际倍率与目标帧率（自适应带前缀，降级后在下方追加标记）
        let baseLabel = plan.isPassthrough ? "直通"
            : String(format: "%.2f× → %d fps", plan.ratio, Int(plan.targetFPS.rounded()))
        if outputMode == .targetFPS, !plan.isPassthrough {
            planLabel = "定帧 \(Int(plan.targetFPS.rounded()))fps · \(baseLabel)"
        } else {
            planLabel = (interpolationMode == .adaptive && !plan.isPassthrough) ? "自适应 \(baseLabel)" : baseLabel
        }

        let tPrep = MonotonicClock.now()
        let (backend, headroom) = makeBackend(format: format, plan: plan)
        let prepMs = (MonotonicClock.now() - tPrep) * 1000
        if prepMs > 50 { NSLog("FlowLight: backend prepare %.0f ms（%@）", prepMs, modeLabel) }
        if modeLabel.hasPrefix("直通") { planLabel = degradeLevel > 0 ? "直通（降级）" : "直通" }
        else if let note = plan.note, outputMode == .targetFPS || interpolationMode != .auto {
            // 封顶/降级原因写进标签（如「4.00× → 120 fps」被封顶时实际倍率已在前面，
            // 这里补一句为什么），避免用户以为选的倍率没生效又不知道原因。
            if note.contains("降级") || note.contains("封顶") || note.contains("节拍") { planLabel += "（\(note)）" }
            else if degradeLevel >= 1 { planLabel += "（降级）" }
        }
        else if degradeLevel >= 1 { planLabel += "（降级）" }
        if let detected = detectedSourceFPS, abs(detected - format.nominalFPS) / format.nominalFPS > 0.04 {
            planLabel += String(format: "（源 %.2ffps 实测）", detected)
        }
        let sched = PresentationScheduler(plan: plan, backend: backend, headroom: headroom)
        scheduler = sched
        startTime = MonotonicClock.now()
        currentFormat = format
        refreshCropRect()
        lastDroppedLate = 0
        lastSkippedBacklog = 0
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
            guard let self else { return }
            self.maybeDetectBlackBars(packet)
            if self.recorder != nil {
                self.recorder?.append(self.croppedForRecord(packet, rect: self.recordingCropRect))
            }
            if self.recordSource == .capture, self.replayBuffer.isActive {
                self.replayBuffer.append(self.croppedForRecord(packet, rect: self.replayCropRect))
            }
        }
        do {
            try source.start(format: format)
        } catch {
            NSLog("FlowLight: source start failed \(error)")
        }
        NSLog("FlowLight: pipeline \(sourceLabel) | \(modeLabel) | \(planLabel) | display \(Int(displayHz))Hz")
        ScreenPermissionDiagnostics.log(
            "pipeline src=\(sourceLabel) mode=\(modeLabel) plan=\(planLabel) degrade=\(degradeLevel) delayMs=\(Int(sched.delay * 1000))")
        PersistentDiagnosticsLog.log(
            "pipeline src=\(sourceLabel) mode=\(modeLabel) plan=\(planLabel) degrade=\(degradeLevel) delayMs=\(Int(sched.delay * 1000)) engine=\(interpEngine) fullscreen=\(fullscreenForDiagnostics)")
        startAudio(videoDelay: sched.delay)
        applyReplayConfig()
    }


    // MARK: - 裁剪

    private func resetCropForNewSource() {
        cropStabilizer.reset()
        cropFirstAdopted = false
        replayCropRect = nil
        displayCropRect = nil
    }

    /// 切换裁剪模式：立即生效（呈现层），不重启管线；回溯按新矩形重配
    /// （尺寸变了会清回溯缓冲——改模式是用户显式动作，可接受并已在设置里说明）。
    func setCropMode(_ mode: CropMode) {
        guard mode != cropMode else { refreshCropRect(); return }
        cropMode = mode
        cropStabilizer.reset()
        cropFirstAdopted = false
        replayCropRect = nil
        refreshCropRect()
        applyReplayConfig()
        NSLog("FlowLight: 裁剪模式 %@", mode.label)
    }

    /// 按当前模式/格式重算显示裁剪矩形并通知呈现层。
    private func refreshCropRect() {
        guard let fmt = currentFormat else { return }
        let rect = CropGeometry.rect(mode: cropMode, sourceWidth: fmt.width,
                                     sourceHeight: fmt.height,
                                     targetAspect: targetAspect,
                                     detected: cropStabilizer.current)
        let newRect: CropRect? = rect.isFull(sourceWidth: fmt.width, sourceHeight: fmt.height)
            ? nil : rect
        if newRect != displayCropRect {
            displayCropRect = newRect
            NSLog("FlowLight: 裁剪 %@ → %@",
                  cropMode.label,
                  newRect.map { "\($0.x),\($0.y) \($0.width)x\($0.height)" } ?? "不裁")
            onCropRectChanged?(newRect)
        }
    }

    var cropLabel: String {
        guard cropMode != .off else { return "不裁剪" }
        if let r = displayCropRect { return "\(cropMode.label) · \(r.label)" }
        return cropMode == .auto ? "自动黑边 · 识别中/无黑边" : cropMode.label
    }

    /// 自动黑边检测：采集帧节流（0.7s）丢后台队列，不占采集/呈现线程。
    private func maybeDetectBlackBars(_ packet: FramePacket) {
        guard cropMode == .auto, !cropDetecting else { return }
        let now = MonotonicClock.now()
        guard now - lastCropDetectAt >= 0.7 else { return }
        lastCropDetectAt = now
        cropDetecting = true
        let fmt = packet.format
        cropQueue.async { [weak self] in
            let detected = BlackBarDetector.detect(packet.buffer)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cropDetecting = false
                guard self.cropMode == .auto,
                      self.currentFormat?.width == fmt.width,
                      self.currentFormat?.height == fmt.height,
                      let detected else { return }
                let before = self.cropStabilizer.current
                let after = self.cropStabilizer.feed(detected, sourceWidth: fmt.width,
                                                     sourceHeight: fmt.height)
                if after != before {
                    self.refreshCropRect()
                    // 首次识别到黑边：回溯按裁后尺寸重配一次；之后自动变化
                    // 不再动回溯（防清缓冲），录制同理在开始时锁定。
                    if !self.cropFirstAdopted, after != nil {
                        self.cropFirstAdopted = true
                        self.replayCropRect = nil
                        self.applyReplayConfig()
                    }
                }
            }
        }
    }

    /// 录制/回溯喂帧前按锁定矩形像素裁剪（无矩形原样）。
    private func croppedForRecord(_ packet: FramePacket, rect: CropRect?) -> FramePacket {
        guard let rect else { return packet }
        return PixelBufferCrop.crop(packet, rect: rect, pool: cropPool)
    }

    /// 回溯缓冲配置：同格式只改窗口不清缓冲（看门狗重启/重规划不丢刚才的画面），
    /// 格式变了重建。录制源决定喂采集帧还是显示帧，像素格式与普通录制同规则。
    func applyReplayConfig() {
        guard replayEnabled, let fmt = currentFormat else {
            if !replayEnabled { replayBuffer.stop() }
            return
        }
        let pf: PixelFormat = (recordSource == .display && modeLabel.contains("MetalFlow")) ? .bgra8 : fmt.pixelFormat
        // 回溯裁剪矩形在配置时锁定（自动黑边后续变化不改尺寸、不清缓冲）
        if replayCropRect == nil { replayCropRect = displayCropRect }
        let rw = replayCropRect?.width ?? fmt.width
        let rh = replayCropRect?.height ?? fmt.height
        replayBuffer.configure(ReplayBuffer.Config(
            width: rw, height: rh, fps: fmt.nominalFPS,
            bitrateMbps: min(recordingBitrateMbps, 30),
            windowSeconds: Double(replaySeconds), pixelFormat: pf))
    }

    /// 保存刚才的回溯片段到 ~/Movies/FlowLight/…_replay.mp4。
    func saveReplay(completion: @escaping (Result<ReplayBuffer.SavedClip, FLError>) -> Void) {
        guard replayEnabled else {
            completion(.failure(.recordFailed("回溯录制没开（设置 → 录制 → 回溯录制）")))
            return
        }
        replayBuffer.save(to: ReplayBuffer.defaultURL()) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let clip):
                    self?.lastReplayMessage = String(
                        format: "回溯已保存 %@（%.0f 秒 · %.0f MB）",
                        clip.url.lastPathComponent, clip.seconds, Double(clip.bytes) / 1_048_576)
                    NSLog("FlowLight: %@", self?.lastReplayMessage ?? "")
                case .failure(let e):
                    self?.lastReplayMessage = FLErrorText.message(e)
                    NSLog("FlowLight: 回溯保存失败 %@", self?.lastReplayMessage ?? "")
                }
                self?.lastReplayMessageAt = MonotonicClock.now()
                completion(result)
            }
        }
    }

    func replayStatusText() -> String {
        guard replayEnabled else { return "" }
        let st = replayBuffer.status()
        var text = st.isActive
            ? String(format: "回溯缓冲 %.0f/%d 秒 · %.0f MB",
                     st.bufferedSeconds, replaySeconds, Double(st.bytes) / 1_048_576)
            : "回溯缓冲未启动"
        if !lastReplayMessage.isEmpty, MonotonicClock.now() - lastReplayMessageAt < 15 {
            text += " · " + lastReplayMessage
        }
        return text
    }

    /// 返回后端 + 首槽余量（按后端实测延迟，见 PhaseMath.metalFlowHeadroom）。
    private func makeBackend(format: VideoFormat, plan: RatePlan) -> (InterpolationBackend, Double?) {
        if degradeLevel >= 3 {
            modeLabel = "直通（降级）"
            return (PassthroughBackend(), nil)
        }
        if !plan.isPassthrough {
            let integerM = plan.integerMultiplier
            let m = integerM ?? max(2, Int(ceil(plan.ratio)))
            // 有理倍率 plan.phases 为空：MetalFlow prepare 不读 cfg.phases，
            // 相位逐请求经 InterpolationRequest.phases 传（任意相位/个数均可）。
            let cfg = InterpolationConfig(width: format.width, height: format.height,
                                          pixelFormat: format.pixelFormat,
                                          phases: plan.phases, multiplier: m)
            // ⓪ RIFE 神经插帧（用户在设置里选）：仅整数 2×/4× + SDR，降级时跳过回退光流。
            if interpEngine == "rife", degradeLevel < 1,
               integerM == 2,
               format.pixelFormat == .nv12 || format.pixelFormat == .bgra8 {
                let rb = RIFEBackend()
                rb.sourceFPS = plan.sourceFPS
                do {
                    try rb.prepare(cfg)
                    modeLabel = "RIFE \(m)×"
                    return (rb, PhaseMath.rifeHeadroom)
                } catch {
                    NSLog("FlowLight: RIFE prepare failed，回退光流: \(error)")
                }
            }
            // ① 仅整数倍 + ≤1080p + NV12 → LLFI（降级时跳过）。
            // 4× 例外：LLFI 1080p 4× 实测 ~35ms > 30fps 源 33ms/对预算，必然掉帧被看门狗降级，
            // 故源 ≥29fps 的 4× 直接走 MetalFlow（~21ms/对）；24fps 源预算 41.7ms 仍走 LLFI。
            let llfiRateOK = integerM == 2 || (integerM == 4 && plan.sourceFPS < 29)
            if llfiRateOK,
               degradeLevel < 1, format.pixelFormat == .nv12, format.width <= 1920, format.height <= 1080 {
                let b = LLFIBackend()
                do {
                    try b.prepare(cfg)
                    modeLabel = "LLFI \(m)×"
                    return (b, PhaseMath.llfiHeadroom)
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
                return (mf, PhaseMath.metalFlowHeadroom)
            } catch {
                NSLog("FlowLight: MetalFlow prepare failed: \(error)")
            }
        }
        modeLabel = "直通"
        return (PassthroughBackend(), nil)
    }

    func nextFrame(forTarget target: Double) -> FramePacket? {
        guard let f = scheduler?.nextFrame(forTarget: target) else { return nil }
        if recordSource == .display, recorder != nil || replayBuffer.isActive {
            let key = "\(f.id)-\(f.pts.value)-\(f.flags.rawValue)"
            if key != lastRecordedKey {
                lastRecordedKey = key
                if recorder != nil {
                    recorder?.append(croppedForRecord(f, rect: recordingCropRect))
                }
                if replayBuffer.isActive {
                    replayBuffer.append(croppedForRecord(f, rect: replayCropRect))
                }
            }
        }
        return f
    }

    /// 启用音频开关实时生效（旧版要等下次选源才生效）。
    func setAudioEnabled(_ on: Bool) {
        audioEnabled = on
        if on {
            if audio == nil, scheduler != nil { startAudio(videoDelay: currentVideoDelay) }
        } else {
            audioCapture?.stop(); audioCapture = nil
            micCapture?.stop(); micCapture = nil
            micMixBuffer.clear()
            audio?.stop(); audio = nil
        }
    }

    func setAudioOffset(_ ms: Double) {
        audioOffsetMs = ms
        audio?.configure(videoDelay: currentVideoDelay, offsetMs: ms)
    }

    // MARK: - 看门狗（FR-06）

    /// 由 UI 定时器每秒调用：迟到丢帧持续超阈值 → 降级一级并重启管线。
    /// 判定走 WatchdogGate：启动宽限 10 秒 + 连续 2 秒超阈值 + 冷却 10 秒
    /// （冷启动迟到拖到第 7–8 秒曾让每次启动都误降级重启一次，重启本身就是停顿）。
    /// 已直通或已到最高级不再降（降无可降，重启只会添停顿）。
    func watchdogTick() {
        guard let s = scheduler?.snapshot() else { return }
        let now = MonotonicClock.now()
        if s.presented < lastLogPresented || s.droppedLate < lastLogDropped {
            lastStatsLogAt = 0   // 管线重启计数清零，重置统计基线防 UInt64 下溢
            lastDiagAt = 0
        }
        // 帧率突降事件：1 秒采样，突降自动落 diagnostics.log（入/出/p50/降级/源状态）
        if lastDiagAt > 0, now - lastDiagAt >= 0.9 {
            let dt = now - lastDiagAt
            let uniqueNow = s.submitted - s.duplicates
            let inFPS = Double(uniqueNow >= lastDiagUnique ? uniqueNow - lastDiagUnique : 0) / dt
            let outFPS = Double(s.presented >= lastDiagPresented ? s.presented - lastDiagPresented : 0) / dt
            let dDrop = s.droppedLate >= lastDiagDropped ? s.droppedLate - lastDiagDropped : 0
            let sample = FrameDropEventDetector.Sample(
                inFPS: inFPS, outFPS: outFPS,
                targetFPS: currentPlanTargetFPS,
                sourceFPS: currentPlanSourceFPS,
                droppedDelta: dDrop,
                secondsSinceStart: now - startTime)
            if let reason = dropDetector.evaluate(sample, now: now) {
                PersistentDiagnosticsLog.log(String(
                    format: "frame-drop reason=%@ in=%.1f out=%.1f target=%.1f sourceFPS=%.3f detectedFPS=%.3f p50=%.1f p99=%.1f degrade=%d droppedDelta=%llu headDelta=%llu skippedDelta=%llu staleDelta=%llu queued=%d dup=%llu cut=%llu fullscreen=%@ chrome=%@ src=%@ mode=%@ plan=%@",
                    reason.rawValue, inFPS, outFPS, currentPlanTargetFPS,
                    currentPlanSourceFPS, s.detectedSourceFPS,
                    s.interpP50Ms, s.interpP99Ms, degradeLevel, dDrop,
                    s.droppedHead >= lastDiagHead ? s.droppedHead - lastDiagHead : 0,
                    s.skippedBacklog >= lastDiagSkipped ? s.skippedBacklog - lastDiagSkipped : 0,
                    s.staleSkipped >= lastDiagStale ? s.staleSkipped - lastDiagStale : 0,
                    s.queued, s.duplicates, s.sceneCuts,
                    fullscreenForDiagnostics ? "yes" : "no",
                    chromeVisibleForDiagnostics ? "visible" : "hidden",
                    sourceLabel, modeLabel, planLabel))
            }
            lastDiagAt = now
            lastDiagPresented = s.presented
            lastDiagUnique = uniqueNow
            lastDiagDropped = s.droppedLate
            lastDiagHead = s.droppedHead
            lastDiagSkipped = s.skippedBacklog
            lastDiagStale = s.staleSkipped
        } else if lastDiagAt == 0 {
            lastDiagAt = now
            lastDiagPresented = s.presented
            lastDiagUnique = s.submitted - s.duplicates
            lastDiagDropped = s.droppedLate
            lastDiagHead = s.droppedHead
            lastDiagSkipped = s.skippedBacklog
            lastDiagStale = s.staleSkipped
        }
        if now - lastStatsLogAt >= 10, lastStatsLogAt > 0 {
            let dt = now - lastStatsLogAt
            let unique = s.submitted - s.duplicates
            ScreenPermissionDiagnostics.log(String(
                format: "stats in=%.1f out=%.1f dropped=%llu(+%llu trim=%llu head=%llu fail=%llu) skipped=%llu stale=%llu expired=%llu dup=%llu cut=%llu p50=%.1f p99=%.1f degrade=%d plan=%@",
                Double(unique - lastLogUnique) / dt,
                Double(s.presented - lastLogPresented) / dt,
                s.droppedLate, s.droppedLate - lastLogDropped,
                s.droppedTrim, s.droppedHead, s.droppedFailure,
                s.skippedBacklog, s.staleSkipped, s.expiredRequests,
                s.duplicates, s.sceneCuts, s.interpP50Ms, s.interpP99Ms,
                degradeLevel, planLabel))
            PersistentDiagnosticsLog.log(String(
                format: "stats in=%.1f out=%.1f target=%.1f dropped=%llu(+%llu trim=%llu head=%llu fail=%llu) filled=%llu extraMs=%.1f skipped=%llu stale=%llu expired=%llu dup=%llu cut=%llu rawCut=%llu gap=%llu madEMA=%.1f p50=%.1f p99=%.1f degrade=%d fullscreen=%@ src=%@ mode=%@ plan=%@",
                Double(unique - lastLogUnique) / dt,
                Double(s.presented - lastLogPresented) / dt,
                currentPlanTargetFPS,
                s.droppedLate, s.droppedLate - lastLogDropped,
                s.droppedTrim, s.droppedHead, s.droppedFailure,
                s.filledLate, s.adaptiveExtraDelayMs,
                s.skippedBacklog, s.staleSkipped, s.expiredRequests,
                s.duplicates, s.sceneCuts, s.rawSceneCuts, s.gapInterpolated, s.madEMA, s.interpP50Ms, s.interpP99Ms,
                degradeLevel, fullscreenForDiagnostics ? "yes" : "no",
                sourceLabel, modeLabel, planLabel))
            lastLogPresented = s.presented
            lastLogDropped = s.droppedLate
            lastLogUnique = unique
            lastStatsLogAt = now
        } else if lastStatsLogAt == 0 {
            lastStatsLogAt = now
            lastLogPresented = s.presented
            lastLogDropped = s.droppedLate
            lastLogUnique = s.submitted - s.duplicates
        }
        // 真实源帧率与计划不符（如名义 30 实测 23.976）→ 按实测重规划一次。
        // 冷却 10 秒防内容帧率切换（预告片/正片）时反复重启管线。
        if s.detectedSourceFPS > 0, currentPlanSourceFPS > 0,
           abs(s.detectedSourceFPS - currentPlanSourceFPS) / currentPlanSourceFPS > 0.04,
           now - startTime > 4, now - lastRateReplanAt > 10 {
            NSLog("FlowLight: 源帧率实测 %.3ffps（计划 %.3f），按实测重规划",
                  s.detectedSourceFPS, currentPlanSourceFPS)
            ScreenPermissionDiagnostics.log(
                "rateReplan detected=\(s.detectedSourceFPS) plan=\(currentPlanSourceFPS)")
            PersistentDiagnosticsLog.log(
                "rateReplan detected=\(s.detectedSourceFPS) plan=\(currentPlanSourceFPS) src=\(sourceLabel)")
            detectedSourceFPS = s.detectedSourceFPS
            lastRateReplanAt = now
            watchdogRestart = true   // 保留 degradeLevel 与 detectedSourceFPS
            restartAction?()
            return
        }
        // 迟到丢帧全额 + 防积压跳过 1/4 计「跟不上」（见 DegradePolicy.badDelta）。
        // 宽限期内也要同步基线，否则宽限结束时 delta = 启动以来全部丢帧，必然误降级。
        let dDrop = s.droppedLate >= lastDroppedLate ? s.droppedLate - lastDroppedLate : 0
        let dSkip = s.skippedBacklog >= lastSkippedBacklog ? s.skippedBacklog - lastSkippedBacklog : 0
        lastDroppedLate = s.droppedLate
        lastSkippedBacklog = s.skippedBacklog
        let delta = DegradePolicy.badDelta(droppedDelta: dDrop, skippedDelta: dSkip)
        // 自动恢复（2027-01-02）：旧看门狗只降不升，降到直通后永久不补帧。
        // 降级后冷却 20 秒 + 连续 10 秒健康 → 升一级重试；直通必然健康，
        // 会自动试回插帧。恢复也记 lastDegradeAt，防恢复后立刻被降级振荡。
        if degradeLevel > 0,
           recoveryGate.shouldRecover(badDelta: delta,
                                      secondsSinceLastDegrade: now - lastDegradeAt) {
            degradeLevel -= 1
            lastDegradeAt = now
            watchdogRestart = true
            NSLog("FlowLight: watchdog → 自动恢复到 level %d", degradeLevel)
            ScreenPermissionDiagnostics.log("watchdog recover level=\(degradeLevel)")
            PersistentDiagnosticsLog.log("watchdog recover level=\(degradeLevel) src=\(sourceLabel) plan=\(planLabel)")
            restartAction?()
            return
        }
        guard degradeLevel < 3, !currentPlanPassthrough else { return }
        if watchdogGate.shouldDegrade(lateDelta: delta,
                                      secondsSinceStart: now - startTime,
                                      secondsSinceLastDegrade: now - lastDegradeAt,
                                      interpP50Ms: s.interpP50Ms,
                                      pairBudgetMs: currentPlanSourceFPS > 0
                                          ? 1000 / currentPlanSourceFPS : 0) {
            degradeLevel += 1
            lastDegradeAt = now
            watchdogRestart = true
            NSLog("FlowLight: watchdog → 降级到 level %d（迟到 +%llu/s）", degradeLevel, delta)
            ScreenPermissionDiagnostics.log(
                "watchdog degrade level=\(degradeLevel) badDelta=\(delta) dropped=\(s.droppedLate) skipped=\(s.skippedBacklog) expired=\(s.expiredRequests) p50=\(s.interpP50Ms)")
            PersistentDiagnosticsLog.log(
                "watchdog degrade level=\(degradeLevel) badDelta=\(delta) dropped=\(s.droppedLate) skipped=\(s.skippedBacklog) expired=\(s.expiredRequests) p50=\(s.interpP50Ms) fullscreen=\(fullscreenForDiagnostics) src=\(sourceLabel) plan=\(planLabel)")
            restartAction?()
        }
    }

    func restartPipeline() { restartAction?() }

    /// P0 #5：把显示器切到「刷新率是目标帧率整数倍」的档位（如 160Hz 屏 + 60fps 目标 → 120Hz），然后重启管线。
    @discardableResult
    func autoMatchRefreshRate() -> Bool {
        guard let fmt = currentFormat else { return false }
        // 按当前实际计划目标匹配（如 24×3=72fps → 切 144Hz 整除），
        // 旧版另算 integerOnly 计划，与用户当前模式脱节、切了也不对齐。
        let target = currentPlanTargetFPS > 0 ? currentPlanTargetFPS : fmt.nominalFPS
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
        // 实际呈现延迟 p50（采集→呈现）。旧版报「超出计划延迟」且钳到 0，
        // 插帧帧 hostTime 又是完成时刻，读数恒 0.0ms 误导（2027-01-02 截图）。
        st.presentLatencyMs = presentP50
        st.cpuPercent = ProcessMetrics.cpuPercent()
        st.memoryMB = ProcessMetrics.footprintMB()
        if let s = scheduler?.snapshot() {
            updateWindowedRates(s)
            st.inFPS = windowedInFPS   // 唯一帧率滑动窗口（重复帧不算入帧）
            st.outFPS = windowedOutFPS
            st.interpP50Ms = s.interpP50Ms
            st.dropped = s.droppedLate
            st.repeated = s.repeated
        }
        return st
    }

    /// 滑动窗口速率：每 ≥0.5s 用增量算一次，EMA 平滑；源切换计数回退时重置。
    private func updateWindowedRates(_ s: PresentationScheduler.Stats) {
        let now = MonotonicClock.now()
        let unique = s.submitted - s.duplicates
        if rateWindowAt == 0 || unique < rateWindowUnique || s.presented < rateWindowPresented {
            rateWindowAt = now; rateWindowUnique = unique; rateWindowPresented = s.presented
            return
        }
        let dt = now - rateWindowAt
        guard dt >= 0.5 else { return }
        let inRate = Double(unique - rateWindowUnique) / dt
        let outRate = Double(s.presented - rateWindowPresented) / dt
        windowedInFPS = windowedInFPS == 0 ? inRate : windowedInFPS * 0.5 + inRate * 0.5
        windowedOutFPS = windowedOutFPS == 0 ? outRate : windowedOutFPS * 0.5 + outRate * 0.5
        rateWindowAt = now; rateWindowUnique = unique; rateWindowPresented = s.presented
    }

    // MARK: - HUD 文本

    func hudText(presented: UInt64, metalFX: UInt64, gpuMs: Double = 0, presentP50: Double = 0) -> String {
        guard let s = scheduler?.snapshot() else { return "\(sourceLabel) · \(modeLabel)" }
        updateWindowedRates(s)
        let inFPS = windowedInFPS
        let outFPS = windowedOutFPS
        let audioState = audio == nil ? "关" : "开"
        let base = String(format: "%@\n%@ · %@ · 显示 %.0fHz · MetalFX %llu · 音频 %@\n入 %.0f / 出 %.0f fps · 插帧 p50 %.1fms · 丢 %llu · 重复 %llu\nGPU %.1fms · CPU %.0f%% · 内存 %.0fMB · 呈现延迟 p50 %.1fms",
                          sourceLabel, modeLabel, planLabel, displayHz, metalFX, audioState,
                          inFPS, outFPS, s.interpP50Ms, s.droppedLate, s.repeated,
                          gpuMs, ProcessMetrics.cpuPercent(), ProcessMetrics.footprintMB(),
                          presentP50)
        var text = recorder == nil ? base : base + "\n" + recordingLine()
        if cropMode != .off { text += "\n裁剪 " + cropLabel }
        if replayEnabled { text += "\n  " + replayStatusText() }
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
        // 裁剪矩形在录制开始时锁定：编码尺寸固定，录制中改裁剪/自动识别变化
        // 只影响显示，不改正在录的文件（下一段录制才用新矩形）。
        recordingCropRect = displayCropRect
        do {
            let pf: PixelFormat = (recordSource == .display && modeLabel.contains("MetalFlow")) ? .bgra8 : .nv12
            try rec.start(Recorder.Config(codec: recordingCodec, bitrateMbps: recordingBitrateMbps,
                                          width: recordingCropRect?.width ?? fmt.width,
                                          height: recordingCropRect?.height ?? fmt.height,
                                          fps: fmt.nominalFPS, url: url,
                                          pixelFormat: pf, segmentSeconds: recordingSegmentSeconds))
        } catch {
            NSLog("FlowLight: 录制启动失败 \(error)")
            return false
        }
        rec.onSegmentFinished = { u in NSLog("FlowLight: 自动分段完成 %@", u.lastPathComponent) }
        recorder = rec
        lastRecordedKey = ""
        recordingStart = MonotonicClock.now()
        NSLog("FlowLight: 开始录制 \(url.path) %dx%d",
              recordingCropRect?.width ?? fmt.width, recordingCropRect?.height ?? fmt.height)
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

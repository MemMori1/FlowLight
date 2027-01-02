import AppKit
import AVFoundation
import FlowLightKit
import ScreenCaptureKit
import SwiftUI

/// 拦截系统原生全屏（绿色按钮 / ⌃⌘F）：原生全屏把 FlowLight 搬进独立桌面空间，
/// 源窗口留在旧空间被系统节流渲染，ScreenCaptureKit 只剩 idle/suspended 帧，
/// 入帧掉到个位数。改走同空间沉浸式全屏（见 AppDelegate.toggleFullScreen）。
final class FlowLightWindow: NSWindow {
    var onToggleFullscreen: (() -> Void)?
    override func toggleFullScreen(_ sender: Any?) { onToggleFullscreen?() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var preview: MetalPreviewView!
    private var coordinator: PipelineCoordinator!
    private let model = AppModel()
    private var selectedSourceID = ""
    /// 启动恢复上次源：找到并选上、或用户手动选源后关掉；找不到保持空状态引导，
    /// 之后源出现（窗口打开/采集卡接上）仍会自动恢复，直到用户手动选为止。
    private var restorePending = true
    private var didRequestCameraPermission = false

    private var titleTimer: Timer?
    private var ticks = 0
    private var sourceMenu: NSMenu!
    private var displays: [SCDisplay] = []
    private var windows: [SCWindow] = []
    private var windowPermission = true
    private var didRequestScreenPermission = false
    private var refreshingWindows = false
    private var lastWindowItem: SourceItem?
    private var smokeWindowSelectDone = false
    private var lastCapabilityJSON: Data?
    private var pipWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var profileKeyBySourceID: [String: String] = [:]
    private var profileNameBySourceID: [String: String] = [:]
    private var applyingProfile = false
    private var suppressCursorRestart = false
    private var lastInterpBeforeOff = "auto" 
    private var settings = AppSettings.default
    // 同空间沉浸式全屏状态（不用原生全屏空间，防源窗口离屏节流）
    private var immersiveFullscreen = false
    private var savedWindowFrame: NSRect?
    private var savedPresentationOptions: NSApplication.PresentationOptions = []
    private var settingsURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("FlowLight").appendingPathComponent("settings.json")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ScreenPermissionDiagnostics.log(
            "launch version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") bundle=\(Bundle.main.bundlePath) preflight=\(CGPreflightScreenCaptureAccess())")
        settings = AppSettings.load(from: settingsURL)
        buildMenu()

        // P1-3：上次崩溃/断电留下的 .partial → 移到 recovered/（不删除，只是别被下一次录制覆盖）
        let leftovers = Recorder.recoverLeftovers()
        if !leftovers.isEmpty {
            let total = leftovers.reduce(Int64(0)) { $0 + $1.bytes } / 1_048_576
            NSLog("FlowLight: 发现 %d 个未完成的录制（共 %lld MB）→ 已移到 recovered/：%@",
                  leftovers.count, total, leftovers.map(\.name).joined(separator: ", "))
        }

        var rect = NSRect(x: 0, y: 0, width: 1600, height: 900)
        // 调试：FL_WINDOW=2560x1440 可把窗口开大（测 MetalFX 超分 / 大尺寸呈现用）
        if let spec = ProcessInfo.processInfo.environment["FL_WINDOW"] {
            let parts = spec.lowercased().split(separator: "x")
            if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 200, h > 200 {
                rect = NSRect(x: 0, y: 0, width: w, height: h)
            }
        }
        window = FlowLightWindow(contentRect: rect,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "FlowLight"
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 960, height: 600)
        window.center()
        // 禁用原生全屏空间：源窗口与 FlowLight 必须同空间，否则采集被节流到个位数帧。
        window.collectionBehavior.insert(.fullScreenNone)
        (window as? FlowLightWindow)?.onToggleFullscreen = { [weak self] in self?.toggleFullScreen() }
        preview = MetalPreviewView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        window.contentView = NSHostingView(rootView: RootView(model: model, preview: preview))
        model.setWithoutCallbacks {
            model.showHUD = settings.showHUD
            model.metalFX = settings.upscale.enabled
            model.interpolationMode = Self.interpMode(settings.interpolation.mode).rawValue
            model.outputMode = settings.interpolation.outputMode.rawValue
            model.targetFPS = settings.interpolation.targetFPS
            model.interpEngine = settings.interpolation.engine.rawValue
            model.recordSource = settings.recording.source
            model.codec = Self.recorderCodec(settings.recording.codec).rawValue
            model.audioOffset = settings.audio.offsetMs
            model.toneMapHDR = settings.hdr.toneMapEnabled
            model.hdrWhiteNits = settings.hdr.whiteNits
            model.hdrPeakNits = settings.hdr.peakNits
            model.hdrExposure = settings.hdr.exposure
            model.sharpenEnabled = settings.filters.sharpenEnabled
            model.sharpenStrength = settings.filters.sharpenStrength
            model.animeEnabled = settings.filters.animeEnabled
            model.animeStrength = settings.filters.animeStrength
            model.denoiseEnabled = settings.filters.denoiseEnabled
            model.denoiseStrength = settings.filters.denoiseStrength
            model.preferHDR = settings.preferHDR
            model.audioEnabled = settings.audio.enabled
            model.recordBitrate = settings.recording.bitrateMbps
            model.replayEnabled = settings.recording.replayEnabled
            model.replaySeconds = settings.recording.replaySeconds
            model.profileAutoApply = settings.profileAutoApply
            model.cropMode = settings.cropMode.rawValue
            model.hideCursor = settings.hideCursor
            model.sourceVolume = settings.audio.sourceVolume
            model.micEnabled = settings.audio.micEnabled
            model.micVolume = settings.audio.micVolume
            model.micMonitorDelayMs = settings.audio.micMonitorDelayMs
            model.micDenoiseEnabled = settings.audio.micDenoiseEnabled
            model.micDenoiseStrength = settings.audio.micDenoiseStrength
            model.globalHotkeysEnabled = settings.shortcuts.globalEnabled
            model.hotkeyBindings = self.settings.shortcuts.bindings
            model.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? model.appVersion
            model.lastSourceTitle = settings.lastSource.isUsable ? settings.lastSource.title : ""
        }
        refreshProfilesModel()
        // 冒烟覆盖：FL_HDR_WHITE / FL_HDR_PEAK / FL_HDR_EXPOSURE / FL_TONEMAP=1
        let env0 = ProcessInfo.processInfo.environment
        if let v = env0["FL_HDR_WHITE"], let d = Double(v) { model.setWithoutCallbacks { model.hdrWhiteNits = d } }
        if let v = env0["FL_HDR_PEAK"], let d = Double(v) { model.setWithoutCallbacks { model.hdrPeakNits = d } }
        if let v = env0["FL_HDR_EXPOSURE"], let d = Double(v) { model.setWithoutCallbacks { model.hdrExposure = d } }
        if env0["FL_TONEMAP"] != nil { model.setWithoutCallbacks { model.toneMapHDR = true } }
        preview.toneMapHDR = model.toneMapHDR
        preview.toneMapWhiteNits = Float(model.hdrWhiteNits)
        preview.toneMapExposure = Float(model.hdrExposure)
        preview.hdrPeakNits = Float(model.hdrPeakNits)
        // 冒烟覆盖：FL_FILTER=sharpen:0.8,anime:0.7,denoise:0.5（不落盘）
        if let raw = env0["FL_FILTER"] {
            model.setWithoutCallbacks {
                for part in raw.split(separator: ",") {
                    let kv = part.split(separator: ":")
                    guard kv.count == 2, let v = Double(kv[1]) else { continue }
                    switch kv[0] {
                    case "sharpen": model.sharpenEnabled = true; model.sharpenStrength = v
                    case "anime": model.animeEnabled = true; model.animeStrength = v
                    case "denoise": model.denoiseEnabled = true; model.denoiseStrength = v
                    default: break
                    }
                }
            }
            NSLog("FlowLight: FL_FILTER=%@（冒烟覆盖）", raw)
        }
        applyFiltersToPreview()
        // 冒烟覆盖：FL_CROP=off|auto|ratio16x9|ratio4x3|fill / FL_HIDE_CURSOR=0|1（不落盘）
        if let raw = env0["FL_CROP"], CropMode(rawValue: raw) != nil {
            model.setWithoutCallbacks { model.cropMode = raw }
            NSLog("FlowLight: FL_CROP=%@（冒烟覆盖）", raw)
        }
        if let raw = env0["FL_HIDE_CURSOR"] {
            model.setWithoutCallbacks { model.hideCursor = raw != "0" }
            NSLog("FlowLight: FL_HIDE_CURSOR=%@（冒烟覆盖）", raw)
        }
        // 冒烟覆盖：FL_AUDIO_MIX=src:0.8,mic:1,micvol:0.6,delay:50,denoise:0.5（不落盘）
        if let raw = env0["FL_AUDIO_MIX"] {
            model.setWithoutCallbacks {
                for part in raw.split(separator: ",") {
                    let kv = part.split(separator: ":")
                    guard kv.count == 2, let v = Double(kv[1]) else { continue }
                    switch kv[0] {
                    case "src": model.sourceVolume = v
                    case "mic": model.micEnabled = v != 0
                    case "micvol": model.micVolume = v
                    case "delay": model.micMonitorDelayMs = Int(v)
                    case "denoise": model.micDenoiseEnabled = true; model.micDenoiseStrength = v
                    default: break
                    }
                }
            }
            NSLog("FlowLight: FL_AUDIO_MIX=%@（冒烟覆盖）", raw)
        }
        wireModel()

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        coordinator = PipelineCoordinator()
        preview.useMetalFX = settings.upscale.enabled
        coordinator.recordingCodec = Self.recorderCodec(settings.recording.codec)
        coordinator.audioEnabled = settings.audio.enabled
        coordinator.recordingBitrateMbps = settings.recording.bitrateMbps
        coordinator.replayEnabled = settings.recording.replayEnabled
        coordinator.replaySeconds = settings.recording.replaySeconds
        coordinator.hideCursor = model.hideCursor
        coordinator.cropMode = CropMode(rawValue: model.cropMode) ?? .off
        coordinator.setAudioMix(model.audioMix)
        coordinator.onMicStatusChanged = { [weak self] text in self?.model.micStatus = text }
        coordinator.onCropRectChanged = { [weak self] rect in
            guard let self else { return }
            preview.cropRect = rect
            model.cropLabel = coordinator.cropLabel
        }
        // 冒烟覆盖：FL_REPLAY=1 启动即开回溯（不落盘，见 saveSettings）
        if ProcessInfo.processInfo.environment["FL_REPLAY"] != nil {
            coordinator.replayEnabled = true
            model.setWithoutCallbacks { model.replayEnabled = true }
            NSLog("FlowLight: FL_REPLAY=1（冒烟覆盖）")
        }
        applySettingsToCoordinator()
        registerGlobalHotkeys()
        // 冒烟覆盖：FL_INTERP=auto|adaptive|off|x2|x3|x4 启动即切插帧模式（不落盘，见 saveSettings）
        if let raw = ProcessInfo.processInfo.environment["FL_INTERP"],
           let m = PipelineCoordinator.InterpolationMode(rawValue: raw) {
            coordinator.interpolationMode = m
            model.setWithoutCallbacks { model.interpolationMode = raw }
            NSLog("FlowLight: FL_INTERP=%@（冒烟覆盖）", raw)
        }
        // 冒烟覆盖：FL_OUTPUT=multiplier|targetFPS、FL_TARGET=80（不落盘，见 saveSettings）
        if let raw = ProcessInfo.processInfo.environment["FL_OUTPUT"],
           let m = PipelineCoordinator.OutputMode(rawValue: raw) {
            coordinator.outputMode = m
            model.setWithoutCallbacks { model.outputMode = raw }
            NSLog("FlowLight: FL_OUTPUT=%@（冒烟覆盖）", raw)
        }
        if let raw = ProcessInfo.processInfo.environment["FL_TARGET"], let fps = Double(raw) {
            coordinator.targetFPS = fps
            model.setWithoutCallbacks { model.targetFPS = fps }
            NSLog("FlowLight: FL_TARGET=%@（冒烟覆盖）", raw)
        }
        // 冒烟覆盖：FL_ENGINE=auto|opticalFlow|rife（不落盘，见 saveSettings）
        if let raw = ProcessInfo.processInfo.environment["FL_ENGINE"],
           InterpolationSettings.Engine(rawValue: raw) != nil {
            coordinator.interpEngine = raw
            model.setWithoutCallbacks { model.interpEngine = raw }
            NSLog("FlowLight: FL_ENGINE=%@（冒烟覆盖）", raw)
        }
        preview.frameProvider = { [weak coordinator] target in coordinator?.nextFrame(forTarget: target) }
        coordinator.start()
        buildSources()
        attemptRestoreLastSource()

        // FR-18：异步拉取显示器列表 → 重建源菜单 + 侧栏
        ScreenCaptureSource.fetchDisplays { [weak self] ds in
            self?.displays = ds
            self?.rebuildSourceMenu()
            self?.buildSources()
            self?.attemptRestoreLastSource()
        }
        // 窗口源：枚举软件窗口 → 源列表「窗口」组；源中断（窗口关闭等）时刷新列表
        coordinator.onSourceEvent = { [weak self] _ in self?.refreshWindows() }
        refreshWindows()
        // 首次打包授权：FL_REQUEST_SCREEN=1 启动触发系统屏幕录制权限请求（登记到隐私列表）。
        // 仅未授权时请求：已授权（preflight 或窗口标题真值）不再请求，避免反复弹系统窗。
        if ProcessInfo.processInfo.environment["FL_REQUEST_SCREEN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, !ScreenCaptureSource.hasPermission(),
                      !WindowCaptureSource.hasPermission() else {
                    ScreenPermissionDiagnostics.log("FL_REQUEST_SCREEN: already permitted, skip request")
                    return
                }
                self.didRequestScreenPermission = true
                WindowCaptureSource.requestAccessOnce()
            }
        }
        // FR-15：摄像头权限被拒时给引导
        if !UVCCaptureSource.discover().isEmpty, AVCaptureDevice.authorizationStatus(for: .video) == .denied {
            let a = NSAlert()
            a.messageText = "需要摄像头权限"
            a.informativeText = "FlowLight 需要「摄像头」权限才能读取采集卡。请到 系统设置 → 隐私与安全性 → 摄像头 中允许。"
            a.runModal()
        }

        titleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }

        NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged),
                                               name: AVCaptureDevice.wasConnectedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged),
                                               name: AVCaptureDevice.wasDisconnectedNotification, object: nil)

        // 调试钩子：FL_AUTORECORD=1 → 1.5s 后开始录制、6s 后停止；FL_AUTOSHOT=1 → 2.5s 截图
        let env = ProcessInfo.processInfo.environment
        if env["FL_AUTORECORD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                _ = self?.coordinator.startRecording()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                self?.coordinator.stopRecording { url in
                    NSLog("FlowLight: auto-record done %@", url?.path ?? "nil")
                }
            }
        }
        if env["FL_AUTODIAG"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in self?.exportDiagnostics() }
        }
        if env["FL_AUTOREPLAY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) { [weak self] in
                self?.coordinator.saveReplay { result in
                    switch result {
                    case .success(let clip):
                        NSLog("FlowLight: auto-replay done %@ %.1fs %lld bytes",
                              clip.url.path, clip.seconds, clip.bytes)
                    case .failure(let e):
                        NSLog("FlowLight: auto-replay failed %@", FLErrorText.message(e))
                    }
                }
            }
        }
        if env["FL_AUTOSHOT"] != nil {
            let delay = env["FL_AUTOSHOT_DELAY"].flatMap(Double.init) ?? 2.5
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.screenshot() }
        }
    }

    // MARK: - SwiftUI 模型接线

    private func wireModel() {
        model.onSelect = { [weak self] id in self?.selectSource(id) }
        model.onInterp = { [weak self] raw in
            guard let self, let m = PipelineCoordinator.InterpolationMode(rawValue: raw) else { return }
            self.coordinator.interpolationMode = m
            self.saveSettings()
            self.coordinator.restartPipeline()
        }
        model.onOutputMode = { [weak self] raw in
            guard let self, let m = PipelineCoordinator.OutputMode(rawValue: raw) else { return }
            self.coordinator.outputMode = m
            self.saveSettings()
            self.coordinator.restartPipeline()
        }
        model.onTargetFPS = { [weak self] fps in
            guard let self else { return }
            self.coordinator.targetFPS = fps
            self.saveSettings()
            self.coordinator.restartPipeline()
        }
        model.onInterpEngine = { [weak self] raw in
            guard let self else { return }
            self.coordinator.interpEngine = raw
            self.saveSettings()
            self.coordinator.restartPipeline()
        }
        model.onMetalFX = { [weak self] on in
            self?.preview.useMetalFX = on
            self?.preview.invalidate()
            self?.saveSettings()
        }
        model.onHDRParams = { [weak self] in
            guard let self else { return }
            preview.toneMapHDR = model.toneMapHDR
            preview.toneMapWhiteNits = Float(model.hdrWhiteNits)
            preview.toneMapExposure = Float(model.hdrExposure)
            preview.hdrPeakNits = Float(model.hdrPeakNits)
            preview.invalidate()
            saveSettings()
        }
        model.onFilterParams = { [weak self] in
            guard let self else { return }
            applyFiltersToPreview()
            preview.invalidate()
            saveSettings()
        }
        model.onRecordSource = { [weak self] raw in
            self?.coordinator.recordSource = raw == "display" ? .display : .capture
            self?.saveSettings()
        }
        model.onCodec = { [weak self] raw in
            guard let self, let c = Recorder.Codec(rawValue: raw) else { return }
            self.coordinator.recordingCodec = c
            self.saveSettings()
        }
        model.onAudioOffset = { [weak self] ms in
            self?.coordinator.setAudioOffset(Double(ms))
            self?.saveSettings()
        }
        model.onToggleRecord = { [weak self] in self?.toggleRecording() }
        model.onScreenshot = { [weak self] in self?.screenshot() }
        model.onSelfCheck = { [weak self] in self?.runSelfCheck() }
        model.onToggleFullscreen = { [weak self] in self?.toggleFullScreen() }
        model.onShowHUD = { [weak self] _ in self?.saveSettings() }
        model.onPreferHDR = { [weak self] on in
            self?.coordinator.preferHDR = on
            self?.saveSettings()
        }
        model.onAudioEnabled = { [weak self] on in
            self?.coordinator.setAudioEnabled(on)
            self?.saveSettings()
        }
        model.onAudioMixParams = { [weak self] in
            guard let self else { return }
            coordinator.setAudioMix(model.audioMix)
            saveSettings()
        }
        model.onRecordBitrate = { [weak self] v in
            self?.coordinator.recordingBitrateMbps = v
            self?.coordinator.applyReplayConfig()
            self?.saveSettings()
        }
        model.onReplayParams = { [weak self] in
            guard let self else { return }
            coordinator.replayEnabled = model.replayEnabled
            coordinator.replaySeconds = model.replaySeconds
            coordinator.applyReplayConfig()
            saveSettings()
        }
        model.onSaveReplay = { [weak self] in self?.saveReplay() }
        model.onProfileAutoApply = { [weak self] _ in self?.saveSettings() }
        model.onProfileSaveCurrent = { [weak self] in self?.saveCurrentProfile() }
        model.onProfileDelete = { [weak self] key in
            self?.settings.sourceProfiles.removeValue(forKey: key)
            self?.saveSettings()
            self?.refreshProfilesModel()
        }
        model.onProfileApply = { [weak self] key in
            guard let self, let prof = settings.sourceProfiles[key] else { return }
            applyProfile(prof)
        }
        model.onGlobalHotkeysEnabled = { [weak self] _ in
            self?.saveSettings()
            self?.registerGlobalHotkeys()
        }
        model.onHotkeyChange = { [weak self] action, binding in
            guard let self else { return }
            if let binding { settings.shortcuts.bindings[action] = binding }
            else { settings.shortcuts.bindings.removeValue(forKey: action) }
            let bindings = settings.shortcuts.bindings
            model.setWithoutCallbacks { self.model.hotkeyBindings = bindings }
            saveSettings()
            registerGlobalHotkeys()
        }
        model.onOpenSettings = { [weak self] in self?.openSettings() }
        model.onCropMode = { [weak self] raw in
            guard let self, let mode = CropMode(rawValue: raw) else { return }
            coordinator.setCropMode(mode)
            preview.cropRect = coordinator.displayCropRect
            preview.invalidate()
            model.cropLabel = coordinator.cropLabel
            saveSettings()
        }
        model.onHideCursor = { [weak self] on in
            guard let self else { return }
            coordinator.hideCursor = on
            saveSettings()
            // showsCursor 是流配置，改了要重建流；采集卡源不适用不重启。
            // 选源时套用配置文件触发的改动由紧接着的选源生效，不重复重启旧源。
            if !suppressCursorRestart,
               coordinator.currentSourceKind == .screen || coordinator.currentSourceKind == .window {
                coordinator.restartPipeline()
            }
        }
    }

    // MARK: - 设置中心 / 配置文件 / 全局热键

    @objc private func openSettings() {
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.minSize = NSSize(width: 720, height: 500)
        w.title = "FlowLight 设置"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SettingsView(model: model))
        w.center()
        settingsWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func refreshProfilesModel() {
        model.profiles = settings.sourceProfiles
            .map { (key: $0.key, profile: $0.value) }
            .sorted { $0.profile.name < $1.profile.name }
        model.currentProfileKey = profileKeyBySourceID[selectedSourceID] ?? ""
        model.currentProfileName = profileNameBySourceID[selectedSourceID] ?? ""
    }

    private func applyFiltersToPreview() {
        preview.filterSharpen = model.sharpenEnabled ? Float(model.sharpenStrength) : 0
        preview.filterAnime = model.animeEnabled ? Float(model.animeStrength) : 0
        preview.filterDenoise = model.denoiseEnabled ? Float(model.denoiseStrength) : 0
    }

    private func currentProfileFromModel(name: String) -> SourceProfile {
        var prof = SourceProfile()
        prof.name = name
        prof.interpolationMode = model.interpolationMode
        prof.outputMode = model.outputMode
        prof.targetFPS = model.targetFPS
        prof.interpEngine = model.interpEngine
        prof.metalFX = model.metalFX
        prof.toneMapHDR = model.toneMapHDR
        prof.hdrWhiteNits = model.hdrWhiteNits
        prof.hdrPeakNits = model.hdrPeakNits
        prof.hdrExposure = model.hdrExposure
        prof.codec = model.codec
        prof.recordSource = model.recordSource
        prof.audioOffsetMs = model.audioOffset
        prof.filters = FilterSettings()
        prof.filters.sharpenEnabled = model.sharpenEnabled
        prof.filters.sharpenStrength = model.sharpenStrength
        prof.filters.animeEnabled = model.animeEnabled
        prof.filters.animeStrength = model.animeStrength
        prof.filters.denoiseEnabled = model.denoiseEnabled
        prof.filters.denoiseStrength = model.denoiseStrength
        prof.cropMode = model.cropMode
        prof.hideCursor = model.hideCursor
        prof.audioSourceVolume = model.sourceVolume
        prof.micEnabled = model.micEnabled
        prof.micVolume = model.micVolume
        prof.micMonitorDelayMs = model.micMonitorDelayMs
        prof.micDenoiseEnabled = model.micDenoiseEnabled
        prof.micDenoiseStrength = model.micDenoiseStrength
        return prof
    }

    private func saveCurrentProfile() {
        guard let key = profileKeyBySourceID[selectedSourceID] else { return }
        let name = profileNameBySourceID[selectedSourceID] ?? key
        settings.sourceProfiles[key] = currentProfileFromModel(name: name)
        saveSettings()
        refreshProfilesModel()
        NSLog("FlowLight: 配置文件已存 %@ (%@)", name, key)
    }

    /// 用户改参数时自动记到当前源的配置（已有配置才更新，不凭空建）。
    private func updateCurrentProfileIfExists() {
        guard !applyingProfile,
              ProcessInfo.processInfo.environment["FL_INTERP"] == nil,
              ProcessInfo.processInfo.environment["FL_OUTPUT"] == nil,
              ProcessInfo.processInfo.environment["FL_TARGET"] == nil,
              ProcessInfo.processInfo.environment["FL_CROP"] == nil,
              ProcessInfo.processInfo.environment["FL_HIDE_CURSOR"] == nil,
              ProcessInfo.processInfo.environment["FL_AUDIO_MIX"] == nil,
              let key = profileKeyBySourceID[selectedSourceID],
              settings.sourceProfiles[key] != nil else { return }
        let name = profileNameBySourceID[selectedSourceID] ?? settings.sourceProfiles[key]?.name ?? key
        settings.sourceProfiles[key] = currentProfileFromModel(name: name)
        refreshProfilesModel()
    }

    private func applyProfile(_ prof: SourceProfile) {
        applyingProfile = true
        defer { applyingProfile = false }
        // 经 model 回调真生效（插帧重启管线、超分/HDR 同步 preview、落盘）
        if model.outputMode != prof.outputMode { model.outputMode = prof.outputMode }
        if model.targetFPS != prof.targetFPS { model.targetFPS = prof.targetFPS }
        if model.interpolationMode != prof.interpolationMode { model.interpolationMode = prof.interpolationMode }
        if model.interpEngine != prof.interpEngine { model.interpEngine = prof.interpEngine }
        if model.metalFX != prof.metalFX { model.metalFX = prof.metalFX }
        model.setWithoutCallbacks {
            model.toneMapHDR = prof.toneMapHDR
            model.hdrWhiteNits = prof.hdrWhiteNits
            model.hdrPeakNits = prof.hdrPeakNits
            model.hdrExposure = prof.hdrExposure
        }
        preview.toneMapHDR = model.toneMapHDR
        preview.toneMapWhiteNits = Float(model.hdrWhiteNits)
        preview.toneMapExposure = Float(model.hdrExposure)
        preview.hdrPeakNits = Float(model.hdrPeakNits)
        model.setWithoutCallbacks {
            model.sharpenEnabled = prof.filters.sharpenEnabled
            model.sharpenStrength = prof.filters.sharpenStrength
            model.animeEnabled = prof.filters.animeEnabled
            model.animeStrength = prof.filters.animeStrength
            model.denoiseEnabled = prof.filters.denoiseEnabled
            model.denoiseStrength = prof.filters.denoiseStrength
        }
        applyFiltersToPreview()
        preview.invalidate()
        if model.cropMode != prof.cropMode { model.cropMode = prof.cropMode }
        if model.hideCursor != prof.hideCursor { model.hideCursor = prof.hideCursor }
        if model.codec != prof.codec { model.codec = prof.codec }
        if model.recordSource != prof.recordSource { model.recordSource = prof.recordSource }
        if model.audioOffset != prof.audioOffsetMs { model.audioOffset = prof.audioOffsetMs }
        model.setWithoutCallbacks {
            model.sourceVolume = prof.audioSourceVolume
            model.micEnabled = prof.micEnabled
            model.micVolume = prof.micVolume
            model.micMonitorDelayMs = prof.micMonitorDelayMs
            model.micDenoiseEnabled = prof.micDenoiseEnabled
            model.micDenoiseStrength = prof.micDenoiseStrength
        }
        coordinator.setAudioMix(model.audioMix)
        saveSettings()
        NSLog("FlowLight: 套用配置文件 %@ 插帧=%@", prof.name, prof.interpolationMode)
    }

    private func registerGlobalHotkeys() {
        GlobalHotkeys.shared.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case "interp": toggleInterpolation()
            case "record": toggleRecording()
            case "screenshot": screenshot()
            case "fullscreen": toggleFullScreen()
            case "replay": saveReplay()
            default: break
            }
        }
        let failed = GlobalHotkeys.shared.register(bindings: settings.shortcuts.bindings,
                                                   enabled: settings.shortcuts.globalEnabled)
        let names = ["interp": "切换插帧", "record": "录制", "screenshot": "截图", "fullscreen": "全屏", "replay": "回溯保存"]
        model.hotkeyStatus = failed.isEmpty ? "" :
            "这些热键被其他 App 占用，注册失败：" + failed.map { names[$0] ?? $0 }.joined(separator: "、")
    }

    private func toggleInterpolation() {
        if model.interpolationMode == "off" {
            model.interpolationMode = lastInterpBeforeOff
        } else {
            lastInterpBeforeOff = model.interpolationMode
            model.interpolationMode = "off"
        }
    }

    private func selectSource(_ id: String, isRestore: Bool = false) {
        guard !id.isEmpty else { return }
        if id == "window:permission" {
            if !isRestore { restorePending = false }
            _ = ensureScreenPermission()
            refreshWindows()
            clearSelection()
            return
        }
        // 屏幕/窗口源先过权限：没授权不切、选中态回退到当前源，不进假选中
        if id.hasPrefix("screen:") || id.hasPrefix("window:") {
            guard ensureScreenPermission() else {
                model.setWithoutCallbacks { model.selectedID = selectedSourceID }
                return
            }
        }
        if !isRestore { restorePending = false }
        selectedSourceID = id
        model.setWithoutCallbacks { model.selectedID = id }
        refreshProfilesModel()
        if settings.profileAutoApply,
           let key = profileKeyBySourceID[id],
           let prof = settings.sourceProfiles[key] {
            suppressCursorRestart = true
            applyProfile(prof)
            suppressCursorRestart = false
        }
        var ok = false
        if id.hasPrefix("screen:") {
            let did = UInt32(id.dropFirst("screen:".count)) ?? 0
            if let d = displays.first(where: { $0.displayID == did }) {
                coordinator.selectDisplay(d); ok = true
            }
        } else if id.hasPrefix("window:") {
            let wid = UInt32(id.dropFirst("window:".count)) ?? 0
            if let w = windows.first(where: { $0.windowID == wid }) {
                coordinator.selectWindow(w); ok = true
            }
        } else if id.hasPrefix("uvc:") {
            let uid = String(id.dropFirst("uvc:".count))
            if let d = UVCCaptureSource.discover().first(where: { $0.uniqueID == uid }) {
                ok = coordinator.selectDevice(d)
            }
        }
        guard ok else {
            // 源已消失/无可用格式：回空状态引导，不假装选中
            clearSelection()
            return
        }
        restorePending = false
        persistLastSource(id)
    }

    private func clearSelection() {
        selectedSourceID = ""
        model.setWithoutCallbacks { model.selectedID = "" }
        refreshProfilesModel()
    }

    /// 记住上次源（启动默认恢复）。冒烟选窗不落盘，免得污染用户上次源。
    private func persistLastSource(_ id: String) {
        guard ProcessInfo.processInfo.environment["FL_SELECT_WINDOW"] == nil else { return }
        let item = model.sources.first { $0.id == id }
        let title: String
        let appName: String
        if let item {
            title = item.title
            appName = item.kind == .window ? (item.title.components(separatedBy: " · ").first ?? "") : ""
        } else if id.hasPrefix("window:"),
                  let wid = UInt32(id.dropFirst("window:".count)),
                  let w = windows.first(where: { $0.windowID == wid }) {
            title = Self.windowDisplayName(w)
            appName = w.owningApplication?.applicationName ?? ""
        } else {
            title = id; appName = ""
        }
        settings.lastSource = LastSourceSettings(id: id, title: title, appName: appName)
        model.lastSourceTitle = title
        saveSettings()
    }

    /// 启动/源列表刷新时恢复上次源：采集卡按 uniqueID、屏幕按 displayID、
    /// 窗口先按 windowID、再按应用名+标题、最后同应用任一窗口（Infuse 换片标题会变）。
    /// 找不到不报错：保持空状态引导，源之后出现再自动恢复（用户手动选过则不再抢）。
    /// 无上次源（首次运行/旧版测试图案）只自动选采集卡，其余等用户选。
    private func attemptRestoreLastSource() {
        guard restorePending, selectedSourceID.isEmpty else { return }
        guard ProcessInfo.processInfo.environment["FL_SELECT_WINDOW"] == nil else {
            restorePending = false; return
        }
        let last = settings.lastSource
        guard last.isUsable else {
            if let dev = UVCCaptureSource.discover().first {
                selectCaptureDeviceRestoring(dev)
            }
            return
        }
        if last.id.hasPrefix("uvc:") {
            let uid = String(last.id.dropFirst("uvc:".count))
            if let dev = UVCCaptureSource.discover().first(where: { $0.uniqueID == uid }) {
                selectCaptureDeviceRestoring(dev)
            }
        } else if last.id.hasPrefix("screen:") {
            let did = UInt32(last.id.dropFirst("screen:".count)) ?? 0
            // 没屏幕录制权限时不弹引导窗打扰启动，空状态里用户点选再走授权
            if displays.contains(where: { $0.displayID == did }),
               ScreenCaptureSource.hasPermission() || WindowCaptureSource.hasPermission() || windowPermission {
                selectSource(last.id, isRestore: true)
            }
        } else if last.id.hasPrefix("window:") {
            guard windowPermission else { return }
            let wid = UInt32(last.id.dropFirst("window:".count)) ?? 0
            if let w = windows.first(where: { $0.windowID == wid }) {
                selectSource("window:\(w.windowID)", isRestore: true)
                return
            }
            guard !last.appName.isEmpty else { return }
            let sameApp = windows.filter { $0.owningApplication?.applicationName == last.appName }
            let target = sameApp.first { Self.windowDisplayName($0) == last.title } ?? sameApp.first
            if let target {
                selectSource("window:\(target.windowID)", isRestore: true)
            }
        }
    }

    private func selectCaptureDeviceRestoring(_ dev: AVCaptureDevice) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            selectSource("uvc:\(dev.uniqueID)", isRestore: true)
        case .notDetermined where !didRequestCameraPermission:
            didRequestCameraPermission = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard granted else { return }
                    self?.selectSource("uvc:\(dev.uniqueID)", isRestore: true)
                }
            }
        default:
            break   // 被拒：保持空状态，启动时已有摄像头权限引导弹窗
        }
    }

    static func windowDisplayName(_ w: SCWindow) -> String {
        let app = w.owningApplication?.applicationName ?? "未知应用"
        let title = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title == app ? app : "\(app) · \(title)"
    }

    private func buildSources() {
        var items: [SourceItem] = []
        let captureDevices = UVCCaptureSource.discover()
        for d in captureDevices {
            items.append(SourceItem(id: "uvc:\(d.uniqueID)", title: d.localizedName, subtitle: "采集卡（UVC）", kind: .capture))
        }
        for d in displays {
            let name = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID
            }?.localizedName ?? "显示器 \(d.displayID)"
            items.append(SourceItem(id: "screen:\(d.displayID)", title: "屏幕 · \(name)", subtitle: "ScreenCaptureKit", kind: .screen))
        }
        if !windowPermission {
            items.append(SourceItem(id: "window:permission", title: "窗口源需要屏幕录制权限",
                                    subtitle: "点此打开系统设置授权，授权后自动显示", kind: .window))
        } else {
            for w in windows {
                let name = Self.windowDisplayName(w)
                let item = SourceItem(id: "window:\(w.windowID)", title: name,
                                      subtitle: "窗口 · \(Int(w.frame.width))×\(Int(w.frame.height))",
                                      kind: .window)
                items.append(item)
                if item.id == selectedSourceID { lastWindowItem = item }
            }
            // 选中的窗口已关闭：保留占位项，选中态不丢、提示明确（预览保留最后一帧）
            if selectedSourceID.hasPrefix("window:"), selectedSourceID != "window:permission",
               !items.contains(where: { $0.id == selectedSourceID }), let last = lastWindowItem {
                items.append(SourceItem(id: last.id, title: last.title,
                                        subtitle: "窗口已关闭 · 选其他源继续", kind: .window))
            }
        }
        // 配置文件键：窗口按应用名、采集卡按设备、屏幕按源 id
        profileKeyBySourceID = [:]
        profileNameBySourceID = [:]
        for item in items {
            let appName: String?
            if item.kind == .window, item.id != "window:permission" {
                appName = item.title.components(separatedBy: " · ").first
            } else { appName = nil }
            profileKeyBySourceID[item.id] = SourceProfile.key(sourceID: item.id, appName: appName)
            profileNameBySourceID[item.id] = appName ?? item.title
        }
        refreshProfilesModel()
        model.setWithoutCallbacks {
            model.sources = items
            model.selectedID = selectedSourceID
            model.hasCaptureCard = !captureDevices.isEmpty
        }
    }

    /// 屏幕录制权限：无权限时请求 + 引导弹窗，返回是否有权限。
    @discardableResult
    private func ensureScreenPermission() -> Bool {
        if ScreenCaptureSource.hasPermission() || WindowCaptureSource.hasPermission() || windowPermission {
            ScreenPermissionDiagnostics.log("ensureScreenPermission: permitted (windowPermission=\(windowPermission)), no alert")
            return true
        }
        ScreenPermissionDiagnostics.log("ensureScreenPermission: NOT permitted, showing guidance alert")
        // 每启动只发一次系统权限请求，后续点击不再反复弹系统窗（引导弹窗仍可看）。
        if !didRequestScreenPermission {
            didRequestScreenPermission = true
            WindowCaptureSource.requestAccessOnce()
        }
        let a = NSAlert()
        a.messageText = "需要屏幕录制权限"
        a.informativeText = "屏幕源和窗口源都需要「屏幕录制」权限。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中允许 FlowLight。授权后窗口列表会自动刷新；如果已经允许仍提示，授权对已运行进程不生效，请退出并重新打开 FlowLight。"
        a.addButton(withTitle: "打开系统设置")
        a.addButton(withTitle: "退出并重新打开")
        a.addButton(withTitle: "稍后")
        let resp = a.runModal()
        if resp == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        } else if resp == .alertSecondButtonReturn {
            // 一键重启：新进程才能认运行中刚授的屏幕录制权限。
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            task.arguments = ["-n", Bundle.main.bundlePath]
            try? task.run()
            NSApp.terminate(nil)
        }
        refreshWindows()
        return ScreenCaptureSource.hasPermission() || WindowCaptureSource.hasPermission()
    }

    /// 刷新窗口源列表（启动 / 回到前台 / 源中断时；已授权每 20 秒，未授权每 2 秒等授权后自动出现）。
    private func refreshWindows() {
        guard !refreshingWindows else { return }
        refreshingWindows = true
        WindowCaptureSource.fetchWindows { [weak self] ws, permitted in
            guard let self else { return }
            self.refreshingWindows = false
            self.windows = ws
            self.windowPermission = permitted
            self.rebuildSourceMenu()
            self.buildSources()
            self.attemptRestoreLastSource()
            self.smokeSelectWindowIfNeeded()
        }
    }

    /// 调试钩子：FL_LIST_WINDOWS=1 只打枚举日志；FL_SELECT_WINDOW=first|<关键词> 启动后自动选窗口源冒烟。
    private func smokeSelectWindowIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["FL_LIST_WINDOWS"] != nil || env["FL_SELECT_WINDOW"] != nil else { return }
        NSLog("FlowLight: window enum count=%d permission=%@", windows.count, windowPermission ? "yes" : "no")
        for w in windows {
            NSLog("FlowLight: window candidate id=%u app=%@ title=%@ %dx%d", w.windowID,
                  w.owningApplication?.applicationName ?? "?", w.title ?? "",
                  Int(w.frame.width), Int(w.frame.height))
        }
        guard let spec = env["FL_SELECT_WINDOW"], !smokeWindowSelectDone else { return }
        smokeWindowSelectDone = true
        let target = spec == "first" ? windows.first : windows.first {
            let app = $0.owningApplication?.applicationName ?? ""
            return app.localizedCaseInsensitiveContains(spec)
                || ($0.title ?? "").localizedCaseInsensitiveContains(spec)
        }
        if let target {
            NSLog("FlowLight: FL_SELECT_WINDOW → window:%u", target.windowID)
            model.selectedID = "window:\(target.windowID)"
        } else {
            NSLog("FlowLight: FL_SELECT_WINDOW no match for %@", spec)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshWindows()
    }

    // MARK: - 定时刷新 HUD

    private func tick() {
        // 全屏且控制条隐藏（沉浸观看）：停 HUD 计算/stats/周期窗口刷新/日志，
        // 没人看还抢主线程与 GPU、触发 SwiftUI 重合成，是周期卡顿来源之一；
        // 控制条唤醒后下一 tick（0.5 秒内）自动补上最新读数，窗口列表回前台刷新。
        let immersive = model.isFullscreen && !model.chromeVisible
        let text = immersive ? "" : coordinator.hudText(
            presented: preview.presentedCount(), metalFX: preview.metalFXCount(),
            gpuMs: preview.gpuMs(), presentP50: preview.presentLatencyP50())
        if !immersive {
            model.hudText = text
            model.stats = coordinator.statsSnapshot(presented: preview.presentedCount(), metalFX: preview.metalFXCount(),
                                                    gpuMs: preview.gpuMs(), presentP50: preview.presentLatencyP50())
            model.statusLine = text.replacingOccurrences(of: "\n", with: "  ·  ")
        }
        model.isRecording = coordinator.isRecording
        model.replayStatus = coordinator.replayStatusText()
        if preview.bounds.height > 0 {
            coordinator.targetAspect = Double(preview.bounds.width / preview.bounds.height)
        }
        if model.cropLabel != coordinator.cropLabel { model.cropLabel = coordinator.cropLabel }
        model.hdrChain = preview.hdrChainLabel
        coordinator.fullscreenForDiagnostics = model.isFullscreen
        coordinator.chromeVisibleForDiagnostics = model.chromeVisible
        ticks += 1
        if ticks % 2 == 0 { coordinator.watchdogTick() }   // FR-06 每秒一次
        // 窗口列表刷新：已授权每 20 秒（新开的软件窗口自动出现）；未授权每 2 秒，授权后自动出现
        if windowPermission {
            if ticks % 40 == 0, !immersive { refreshWindows() }
        } else if ticks % 4 == 0 {
            refreshWindows()
        }
        if ticks % 4 == 0, !immersive {
            NSLog("FlowLight: %@", text.replacingOccurrences(of: "\n", with: " | "))
        }
    }

    // MARK: - 菜单 / 快捷键

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let about = NSMenuItem(title: "关于 FlowLight", action: #selector(openSettings), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 FlowLight", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(quit)
        appItem.submenu = appMenu

        let srcItem = NSMenuItem(title: "源", action: nil, keyEquivalent: "")
        main.addItem(srcItem)
        sourceMenu = NSMenu(title: "源")
        srcItem.submenu = sourceMenu
        rebuildSourceMenu()

        let dispItem = NSMenuItem(title: "显示", action: nil, keyEquivalent: "")
        main.addItem(dispItem)
        let disp = NSMenu(title: "显示")
        addItem(to: disp, title: "显示 / 隐藏 HUD", action: #selector(toggleHUD), key: "h")
        addItem(to: disp, title: "全屏", action: #selector(toggleFullScreen), key: "f")
        addItem(to: disp, title: "MetalFX 超分 开 / 关", action: #selector(toggleMetalFX), key: "m")
        addItem(to: disp, title: "置顶小窗", action: #selector(togglePiP), key: "w")
        addItem(to: disp, title: "HDR 优先（P010 采集）", action: #selector(toggleHDRPreference), key: "e")
        addItem(to: disp, title: "HDR → SDR 色调映射（PQ）", action: #selector(toggleToneMap), key: "")
        addItem(to: disp, title: "自动匹配刷新率", action: #selector(autoMatchRefresh), key: "v")
        dispItem.submenu = disp

        // 录制 / 工具
        let recItem = NSMenuItem(title: "录制", action: nil, keyEquivalent: "")
        main.addItem(recItem)
        let rec = NSMenu(title: "录制")
        addItem(to: rec, title: "开始 / 停止录制", action: #selector(toggleRecording), key: "r")
        addItem(to: rec, title: "保存回溯片段", action: #selector(saveReplay), key: "b")
        rec.addItem(.separator())
        for (title, codec) in [("HEVC（默认）", Recorder.Codec.hevc), ("ProRes 422 HQ", .proRes422HQ), ("ProRes 422", .proRes422)] {
            let it = NSMenuItem(title: title, action: #selector(selectCodec(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = codec
            rec.addItem(it)
        }
        rec.addItem(.separator())
        addItem(to: rec, title: "截图（当前帧）", action: #selector(screenshot), key: "p")
        addItem(to: rec, title: "运行能力自检…", action: #selector(runSelfCheck), key: "t")
        addItem(to: rec, title: "重新探测能力（约 40 秒）…", action: #selector(runSelfCheckFresh), key: "")
        addItem(to: rec, title: "导出诊断…", action: #selector(exportDiagnostics), key: "d")
        rec.addItem(.separator())
        for (title, src) in [("录制源：采集源（默认）", "capture"), ("录制源：显示输出（插帧后）", "display")] {
            let it = NSMenuItem(title: title, action: #selector(selectRecordSource(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = src
            rec.addItem(it)
        }
        rec.addItem(.separator())
        for (title, delta) in [("音频偏移 +20ms", 20), ("音频偏移 −20ms", -20), ("音频偏移 归零", 0)] {
            let it = NSMenuItem(title: title, action: #selector(adjustAudioOffset(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = delta
            rec.addItem(it)
        }
        recItem.submenu = rec

        // 插帧（FR-05）
        let interpItem = NSMenuItem(title: "插帧", action: nil, keyEquivalent: "")
        main.addItem(interpItem)
        let interp = NSMenu(title: "插帧")
        for (title, mode) in [("自动（推荐）", PipelineCoordinator.InterpolationMode.auto),
                              ("自适应（填满刷新率）", .adaptive),
                              ("关（直通）", .off), ("强制 2×", .x2), ("强制 3×", .x3), ("强制 4×", .x4)] {
            let it = NSMenuItem(title: title, action: #selector(selectInterp(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = mode.rawValue
            interp.addItem(it)
        }
        interpItem.submenu = interp

        NSApp.mainMenu = main
    }

    private func applySettingsToCoordinator() {
        coordinator.interpolationMode = Self.interpMode(settings.interpolation.mode)
        coordinator.outputMode = PipelineCoordinator.OutputMode(
            rawValue: settings.interpolation.outputMode.rawValue) ?? .multiplier
        coordinator.targetFPS = settings.interpolation.targetFPS
        coordinator.interpEngine = settings.interpolation.engine.rawValue
        coordinator.interpSigma = settings.interpolation.sigma
        coordinator.interpMaxFlow = Float(settings.interpolation.maxFlow)
        coordinator.interpConfMin = Float(settings.interpolation.confMin)
        coordinator.recordSource = settings.recording.source == "display" ? .display : .capture
        coordinator.audioOffsetMs = Double(settings.audio.offsetMs)
        coordinator.preferHDR = settings.preferHDR
        coordinator.formatPreference = { [weak self] id in self?.settings.deviceProfiles[id] }
        coordinator.onFormatChosen = { [weak self] id, label in
            self?.settings.deviceProfiles[id] = label
            self?.saveSettings()
        }
    }

    private static func interpMode(_ m: InterpolationSettings.Mode) -> PipelineCoordinator.InterpolationMode {
        switch m {
        case .auto: return .auto
        case .adaptive: return .adaptive
        case .off: return .off
        case .x2: return .x2
        case .x3: return .x3
        case .x4: return .x4
        }
    }

    private static func settingsMode(_ m: PipelineCoordinator.InterpolationMode) -> InterpolationSettings.Mode {
        switch m {
        case .auto: return .auto
        case .adaptive: return .adaptive
        case .off: return .off
        case .x2: return .x2
        case .x3: return .x3
        case .x4: return .x4
        }
    }

    private static func recorderCodec(_ c: RecordingSettings.Codec) -> Recorder.Codec {
        switch c {
        case .hevc10: return .hevc
        case .proRes422HQ: return .proRes422HQ
        case .proRes422: return .proRes422
        }
    }

    private static func settingsCodec(_ c: Recorder.Codec) -> RecordingSettings.Codec {
        switch c {
        case .hevc: return .hevc10
        case .proRes422HQ: return .proRes422HQ
        case .proRes422: return .proRes422
        }
    }

    private func saveSettings() {
        settings.upscale.enabled = model.metalFX
        settings.showHUD = model.showHUD
        settings.recording.codec = Self.settingsCodec(coordinator.recordingCodec)
        // FL_INTERP 冒烟覆盖不落盘，避免测试模式污染用户设置
        if ProcessInfo.processInfo.environment["FL_INTERP"] == nil {
            settings.interpolation.mode = Self.settingsMode(coordinator.interpolationMode)
        }
        if ProcessInfo.processInfo.environment["FL_OUTPUT"] == nil {
            settings.interpolation.outputMode =
                InterpolationSettings.OutputMode(rawValue: coordinator.outputMode.rawValue) ?? .multiplier
        }
        if ProcessInfo.processInfo.environment["FL_TARGET"] == nil {
            settings.interpolation.targetFPS = coordinator.targetFPS
        }
        if ProcessInfo.processInfo.environment["FL_ENGINE"] == nil {
            settings.interpolation.engine = InterpolationSettings.Engine(rawValue: coordinator.interpEngine) ?? .auto
        }
        settings.recording.source = coordinator.recordSource == .display ? "display" : "capture"
        settings.audio.offsetMs = Int(coordinator.audioOffsetMs)
        settings.hdr.toneMapEnabled = model.toneMapHDR
        settings.hdr.whiteNits = model.hdrWhiteNits
        settings.hdr.peakNits = model.hdrPeakNits
        settings.hdr.exposure = model.hdrExposure
        settings.preferHDR = model.preferHDR
        settings.audio.enabled = model.audioEnabled
        if ProcessInfo.processInfo.environment["FL_AUDIO_MIX"] == nil {
            settings.audio.sourceVolume = model.sourceVolume
            settings.audio.micEnabled = model.micEnabled
            settings.audio.micVolume = model.micVolume
            settings.audio.micMonitorDelayMs = model.micMonitorDelayMs
            settings.audio.micDenoiseEnabled = model.micDenoiseEnabled
            settings.audio.micDenoiseStrength = model.micDenoiseStrength
        }
        settings.recording.bitrateMbps = model.recordBitrate
        if ProcessInfo.processInfo.environment["FL_REPLAY"] == nil {
            settings.recording.replayEnabled = model.replayEnabled
            settings.recording.replaySeconds = model.replaySeconds
        }
        if ProcessInfo.processInfo.environment["FL_FILTER"] == nil {
            settings.filters.sharpenEnabled = model.sharpenEnabled
            settings.filters.sharpenStrength = model.sharpenStrength
            settings.filters.animeEnabled = model.animeEnabled
            settings.filters.animeStrength = model.animeStrength
            settings.filters.denoiseEnabled = model.denoiseEnabled
            settings.filters.denoiseStrength = model.denoiseStrength
        }
        settings.profileAutoApply = model.profileAutoApply
        if ProcessInfo.processInfo.environment["FL_CROP"] == nil {
            settings.cropMode = CropMode(rawValue: model.cropMode) ?? .off
        }
        if ProcessInfo.processInfo.environment["FL_HIDE_CURSOR"] == nil {
            settings.hideCursor = model.hideCursor
        }
        settings.shortcuts.globalEnabled = model.globalHotkeysEnabled
        updateCurrentProfileIfExists()
        try? settings.save(to: settingsURL)
    }

    private func addItem(to menu: NSMenu, title: String, action: Selector, key: String) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = [.option, .command]
        item.target = self
        menu.addItem(item)
    }

    private func rebuildSourceMenu() {
        sourceMenu.removeAllItems()
        let devices = UVCCaptureSource.discover()
        for d in devices {
            let item = NSMenuItem(title: d.localizedName, action: #selector(selectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = d
            sourceMenu.addItem(item)
        }
        if !devices.isEmpty { sourceMenu.addItem(.separator()) }
        for d in displays {
            let name = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID
            }?.localizedName ?? "显示器 \(d.displayID)"
            let item = NSMenuItem(title: "屏幕 · \(name)（ScreenCaptureKit）", action: #selector(selectDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = d
            sourceMenu.addItem(item)
        }
        if !displays.isEmpty, !windowPermission || !windows.isEmpty { sourceMenu.addItem(.separator()) }
        if !windowPermission {
            let item = NSMenuItem(title: "窗口源需要屏幕录制权限…", action: #selector(selectWindowPermission), keyEquivalent: "")
            item.target = self
            sourceMenu.addItem(item)
        } else if !windows.isEmpty {
            for w in windows.prefix(24) {
                let name = Self.windowDisplayName(w)
                let item = NSMenuItem(title: "窗口 · \(name)", action: #selector(selectWindowMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = w
                sourceMenu.addItem(item)
            }
        }
        if sourceMenu.items.isEmpty {
            let item = NSMenuItem(title: "未检测到源（接上采集卡，或打开要看的软件）", action: nil, keyEquivalent: "")
            item.isEnabled = false
            sourceMenu.addItem(item)
        }
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let dev = sender.representedObject as? AVCaptureDevice else { return }
        selectSource("uvc:\(dev.uniqueID)")
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        guard let d = sender.representedObject as? SCDisplay else { return }
        selectSource("screen:\(d.displayID)")
    }

    @objc private func selectWindowMenu(_ sender: NSMenuItem) {
        guard let w = sender.representedObject as? SCWindow else { return }
        selectSource("window:\(w.windowID)")
    }

    @objc private func selectWindowPermission() {
        _ = ensureScreenPermission()
        refreshWindows()
    }

    @objc private func selectInterp(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        model.interpolationMode = raw
    }

    @objc private func exportDiagnostics() {
        let text = coordinator.hudText(presented: preview.presentedCount(), metalFX: preview.metalFXCount(), gpuMs: preview.gpuMs(), presentP50: preview.presentLatencyP50())
        let url = Diagnostics.export(capabilityJSON: lastCapabilityJSON, settings: settings, metricsText: text)
        NSLog("FlowLight: 诊断导出 → %@", url?.path ?? "(失败)")
    }

    @objc private func autoMatchRefresh() {
        _ = coordinator.autoMatchRefreshRate()
    }

    @objc private func toggleToneMap() {
        model.toneMapHDR.toggle()   // 经 onHDRParams 同步 preview + 落盘
        NSLog("FlowLight: HDR 色调映射(PQ→SDR) = %@（参考白 %.0f nit · 峰值 %.0f nit）",
              model.toneMapHDR ? "on" : "off", model.hdrWhiteNits, model.hdrPeakNits)
    }

    @objc private func toggleHDRPreference() {
        coordinator.preferHDR.toggle()
        settings.preferHDR = coordinator.preferHDR
        saveSettings()
        NSLog("FlowLight: preferHDR = %@", coordinator.preferHDR ? "on" : "off")
    }

    @objc private func togglePiP() {
        if let w = pipWindow {
            w.close()
            pipWindow = nil
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 270),
                         styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "FlowLight · 置顶小窗"
        w.level = .floating
        w.isReleasedWhenClosed = false
        let v = MetalPreviewView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        v.frameProvider = { [weak self] _ in self?.preview.lastFrame }
        w.contentView = v
        w.center()
        w.makeKeyAndOrderFront(nil)
        pipWindow = w
    }

    @objc private func selectRecordSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        model.recordSource = raw
    }

    @objc private func adjustAudioOffset(_ sender: NSMenuItem) {
        guard let delta = sender.representedObject as? Int else { return }
        let v = delta == 0 ? 0 : model.audioOffset + delta
        model.audioOffset = max(-200, min(200, v))
        NSLog("FlowLight: audio offset %d ms", model.audioOffset)
    }

    @objc private func toggleHUD() {
        model.showHUD.toggle()
        settings.showHUD = model.showHUD
        saveSettings()
    }

    /// 同空间沉浸式全屏：无边框铺满当前显示器 + 隐藏菜单栏/Dock，
    /// 不进原生全屏空间。源窗口（Infuse 等）留在同一空间被遮挡，
    /// desktopIndependentWindow 采集照常满帧；原生全屏则源离屏被节流。
    @objc private func toggleFullScreen() {
        if immersiveFullscreen {
            immersiveFullscreen = false
            model.isFullscreen = false
            NSApp.presentationOptions = savedPresentationOptions
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.level = .normal
            window.hasShadow = true
            if let f = savedWindowFrame { window.setFrame(f, display: true, animate: true) }
            window.makeKeyAndOrderFront(nil)
            ScreenPermissionDiagnostics.log("immersiveFullscreen exit")
        } else {
            guard let screen = window.screen ?? NSScreen.main else { return }
            immersiveFullscreen = true
            model.isFullscreen = true
            savedWindowFrame = window.frame
            savedPresentationOptions = NSApp.presentationOptions
            window.styleMask = [.borderless, .resizable]
            window.level = .mainMenu + 1
            window.hasShadow = false
            window.setFrame(screen.frame, display: true, animate: true)
            NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableAppleMenu]
            window.makeKeyAndOrderFront(nil)
            NSCursor.setHiddenUntilMouseMoves(true)
            ScreenPermissionDiagnostics.log("immersiveFullscreen enter screen=\(Int(screen.frame.width))x\(Int(screen.frame.height)) scale=\(screen.backingScaleFactor)")
        }
        refreshWindows()
    }

    @objc private func toggleMetalFX() {
        model.metalFX.toggle()
    }

    @objc private func toggleRecording() {
        if coordinator.isRecording {
            coordinator.stopRecording { url in
                NSLog("FlowLight: 录制结束 %@", url?.path ?? "(失败)")
            }
        } else {
            let ok = coordinator.startRecording()
            NSLog("FlowLight: 录制 %@", ok ? "开始" : "启动失败")
        }
    }

    @objc private func saveReplay() {
        coordinator.saveReplay { _ in }
    }

    @objc private func selectCodec(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? Recorder.Codec else { return }
        model.codec = c.rawValue
    }

    @objc private func screenshot() {
        guard let frame = preview.lastFrame else { return }
        let url = Screenshot.defaultURL()
        // 截图与显示一致走裁剪（无裁剪原样）
        let shot = coordinator.displayCropRect.map { PixelBufferCrop.crop(frame, rect: $0) } ?? frame
        let ok = Screenshot.save(shot, to: url)
        NSLog("FlowLight: 截图 %@ %@ %dx%d", ok ? "成功" : "失败", url.path,
              shot.format.width, shot.format.height)
    }

    @objc private func runSelfCheck() {
        // P1-5：有缓存就直接用（毫秒级）；没有才真跑（~40s）并写缓存
        DispatchQueue.global(qos: .utility).async {
            let (report, cached) = CapabilityCache.cachedOrRun()
            NSLog("FlowLight: 能力自检（%@）", cached ? "缓存" : "新探测")
            self.presentCapability(report, cached: cached)
        }
    }

    /// 强制重新探测（忽略缓存）。
    @objc private func runSelfCheckFresh() {
        NSLog("FlowLight: 重新探测能力（约 40 秒）…")
        DispatchQueue.global(qos: .utility).async {
            CapabilityCache.invalidate()
            let report = CapabilityProbe.run()
            CapabilityCache.save(report)
            self.presentCapability(report, cached: false)
        }
    }

    private func presentCapability(_ report: CapabilityReport, cached: Bool) {
        do {
            let data = try? JSONEncoder().encode(report)
            DispatchQueue.main.async {
                self.lastCapabilityJSON = data
                let alert = NSAlert()
                alert.messageText = cached ? "能力自检结果（缓存）" : "能力自检结果"
                alert.informativeText = report.summary()
                alert.runModal()
            }
        }
    }

    @objc private func devicesChanged(_ note: Notification) {
        rebuildSourceMenu()
        buildSources()
        if let id = coordinator.currentDeviceID,
           !UVCCaptureSource.discover().contains(where: { $0.uniqueID == id }) {
            // 当前采集卡被拔：回空状态引导；上次源还记着，插回自动恢复
            coordinator.clearSource(reason: "采集设备已断开")
            clearSelection()
            restorePending = true
        } else {
            attemptRestoreLastSource()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        saveSettings()
        coordinator?.stop()
    }
}

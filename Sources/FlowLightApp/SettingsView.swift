import AppKit
import FlowLightKit
import SwiftUI

/// 设置中心（⌘,）：左侧边栏 + 右侧内容（系统设置式），分组表单、
/// 改动立即生效、无确定/取消、记住上次选中项。玻璃只在功能层（侧边栏），
/// 设置内容用系统材质。10 个分类挤顶部标签太难找，改侧边栏一眼定位。
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("settingsTab") private var tab = "interp"

    private struct Item: Identifiable {
        let id: String
        let title: String
        let icon: String
        let color: Color
    }
    private struct Group: Identifiable {
        let id: String
        let title: String
        let items: [Item]
    }
    private let groups: [Group] = [
        Group(id: "picture", title: "画面", items: [
            Item(id: "interp", title: "插帧", icon: "film.stack", color: .blue),
            Item(id: "upscale", title: "超分", icon: "wand.and.stars", color: .purple),
            Item(id: "framing", title: "画面", icon: "crop", color: .teal),
            Item(id: "filters", title: "滤镜", icon: "camera.filters", color: .pink),
            Item(id: "hdr", title: "HDR", icon: "sun.max", color: .orange),
        ]),
        Group(id: "output", title: "输出", items: [
            Item(id: "record", title: "录制", icon: "record.circle", color: .red),
            Item(id: "audio", title: "音频", icon: "speaker.wave.2.fill", color: .green),
        ]),
        Group(id: "general", title: "通用", items: [
            Item(id: "profiles", title: "配置文件", icon: "person.crop.rectangle.stack", color: .indigo),
            Item(id: "hotkeys", title: "快捷键", icon: "keyboard", color: .gray),
            Item(id: "about", title: "关于", icon: "info.circle", color: .gray),
        ]),
    ]
    private var selectedTitle: String {
        groups.flatMap(\.items).first { $0.id == tab }?.title ?? "设置"
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $tab) {
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.items) { item in
                            HStack(spacing: 8) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(item.color.gradient,
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                Text(item.title)
                            }
                            .tag(item.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            detail
                .navigationTitle(selectedTitle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 720, idealWidth: 780, minHeight: 500, idealHeight: 540)
    }

    @ViewBuilder
    private var detail: some View {
        switch tab {
        case "upscale": upscaleTab
        case "framing": framingTab
        case "filters": filtersTab
        case "hdr": hdrTab
        case "record": recordTab
        case "audio": audioTab
        case "profiles": profilesTab
        case "hotkeys": hotkeysTab
        case "about": aboutTab
        default: interpTab
        }
    }

    private func grouped<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
    }

    private var targetTiers: [Double] {
        FrameRatePlanner.targetTiers(displayHz: model.stats.displayHz)
    }
    private var targetSelection: Binding<String> {
        Binding(
            get: {
                String(format: "%.2f", FrameRatePlanner.snappedTarget(
                    model.targetFPS, displayHz: model.stats.displayHz))
            },
            set: { value in if let fps = Double(value) { model.targetFPS = fps } }
        )
    }

    private var interpTab: some View {
        grouped {
            Section("插帧引擎") {
                Picker("插帧引擎", selection: $model.interpEngine) {
                    Text("自动").tag("auto")
                    Text("光流").tag("opticalFlow")
                    Text("RIFE 神经").tag("rife")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("光流 = LLFI / MetalFlow；RIFE = 神经插帧，只支持 2× 与 SDR 源，选它会自动切到 2×，3×、4×、自适应和 HDR 回退光流。24fps 电影用 768×448 画布、30fps 用 640×384，人物边缘和字幕更稳，插帧帧锐度略逊、延迟比光流高。主界面底部控制条也能直接切换。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onChange(of: model.interpEngine) { _, value in
                if value == "rife", model.outputMode == "multiplier",
                   model.interpolationMode != "x2" {
                    model.interpolationMode = "x2"
                }
            }
            Section("出帧方式") {
                Picker("出帧方式", selection: $model.outputMode) {
                    Text("按倍率").tag("multiplier")
                    Text("按特定帧率").tag("targetFPS")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if model.outputMode == "targetFPS" {
                    Picker("目标帧率", selection: targetSelection) {
                        ForEach(targetTiers, id: \.self) { fps in
                            Text("\(Int(fps.rounded())) fps（\(Int(model.stats.displayHz.rounded()))Hz ÷ \(Int((model.stats.displayHz / fps).rounded()))）")
                                .tag(String(format: "%.2f", fps))
                        }
                    }
                    Text("只出显示器刷新率整除档，每帧停留刷新数恒定、节拍均匀；如 160Hz 选 80、24fps 电影就是 3.33×。倍率封顶 4×（24→160 实际 96fps），目标不高于源帧率时直通。RIFE 只在恰好 2× 时生效，其余回退光流。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("模式", selection: $model.interpolationMode) {
                        Text("自动").tag("auto")
                        Text("自适应（填满刷新率）").tag("adaptive")
                        Text("直通（不插帧）").tag("off")
                        Text("强制 2×").tag("x2")
                        Text("强制 3×").tag("x3")
                        Text("强制 4×").tag("x4")
                    }
                    Text("24fps 电影源会自动识别真实帧率；自适应按刷新率整数分频对齐节拍。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("显示") {
                Toggle("显示读数卡", isOn: $model.showHUD)
                    .toggleStyle(.switch).controlSize(.mini)
                LabeledContent("当前源", value: model.currentProfileName.isEmpty ? "—" : model.currentProfileName)
                LabeledContent("出帧", value: "\(Int(model.stats.outFPS.rounded())) fps")
            }
        }
    }

    private var upscaleTab: some View {
        grouped {
            Section("MetalFX 超分") {
                Toggle("启用超分", isOn: $model.metalFX)
                    .toggleStyle(.switch).controlSize(.mini)
                Text("预览像素大于源时真放大，等比呈现不拉伸；不需要放大时直写不绕路。")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("呈现链路", value: model.hdrChain)
            }
        }
    }


    private var framingTab: some View {
        grouped {
            Section("裁剪") {
                Picker("模式", selection: $model.cropMode) {
                    Text("原始（不裁剪）").tag("off")
                    Text("自动黑边").tag("auto")
                    Text("16:9").tag("ratio16x9")
                    Text("4:3").tag("ratio4x3")
                    Text("全幅填满").tag("fill")
                }
                LabeledContent("当前裁剪", value: model.cropLabel)
                Text("自动黑边识别上下/左右黑带并裁掉，字幕若在黑边里会保留字幕行；16:9、4:3 居中裁到该比例；全幅裁到预览区比例填满不留边。裁剪作用于显示、录制、回溯和截图，插帧仍跑全幅画面不受影响；录制开始后矩形锁定，改裁剪从下一段录制生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("光标") {
                Toggle("隐藏光标", isOn: $model.hideCursor)
                    .toggleStyle(.switch).controlSize(.mini)
                Text("屏幕/窗口源采集时不带鼠标光标，改动会重启当前源一瞬。采集卡画面里的光标是信号源自带的，这个开关关不掉。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Text("裁剪和光标随配置文件按源保存（电影源自动黑边、游戏源原始，各记各的）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var filtersTab: some View {
        grouped {
            Section("锐化") {
                Toggle("启用锐化", isOn: $model.sharpenEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                sliderRow("强度", $model.sharpenStrength, 0...2, 0.05,
                          String(format: "%.2f", model.sharpenStrength))
                Text("通用亮度锐化，只动亮度不产生彩边；电影和游戏都适用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Anime4K 动漫") {
                Toggle("启用动漫增强", isOn: $model.animeEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                sliderRow("强度", $model.animeStrength, 0...1, 0.05,
                          String(format: "%.2f", model.animeStrength))
                Text("线条压暗收细、平坦色块净化、轻饱和，看动漫时开；真人画面别开。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("去噪") {
                Toggle("启用去噪", isOn: $model.denoiseEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                sliderRow("强度", $model.denoiseStrength, 0...1, 0.05,
                          String(format: "%.2f", model.denoiseStrength))
                Text("边缘保持平滑，压低清片源的噪点和压缩块；开太高会糊。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Text("滤镜在呈现层单 pass 完成，随配置文件按源保存（动漫源开 Anime4K、电影源只开锐化）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var hdrTab: some View {
        grouped {
            Section("HDR") {
                Toggle("HDR 优先（P010 采集）", isOn: $model.preferHDR)
                    .toggleStyle(.switch).controlSize(.mini)
                Toggle("HDR→SDR 色调映射", isOn: $model.toneMapHDR)
                    .toggleStyle(.switch).controlSize(.mini)
            }
            Section("观感") {
                sliderRow("参考白", $model.hdrWhiteNits, 80...400, 1, "\(Int(model.hdrWhiteNits)) nit")
                sliderRow("高光峰值", $model.hdrPeakNits, 400...4000, 50, "\(Int(model.hdrPeakNits)) nit")
                sliderRow("曝光", $model.hdrExposure, 0.5...2.0, 0.05,
                          String(format: "%.2f×", model.hdrExposure))
                HStack {
                    Button("柔和 160/600") { setHDR(160, 600, 1.0) }
                    Button("标准 203/1000") { setHDR(203, 1000, 1.0) }
                    Button("明亮 300/2000") { setHDR(300, 2000, 1.1) }
                }
            }
        }
    }

    private var recordTab: some View {
        grouped {
            Section("录制") {
                Picker("编码", selection: $model.codec) {
                    Text("HEVC").tag("hevc")
                    Text("ProRes 422 HQ").tag("proRes422HQ")
                    Text("ProRes 422").tag("proRes422")
                }
                Picker("录制源", selection: $model.recordSource) {
                    Text("采集源").tag("capture")
                    Text("显示输出（插帧后）").tag("display")
                }
                Stepper("码率 \(model.recordBitrate) Mbps", value: $model.recordBitrate,
                        in: 10...200, step: 10)
                HStack {
                    Button(model.isRecording ? "停止录制" : "开始录制") { model.onToggleRecord?() }
                    Button("截图（当前帧）") { model.onScreenshot?() }
                }
            }
            Section("回溯录制") {
                Toggle("启用回溯录制", isOn: $model.replayEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                Picker("保存最近", selection: $model.replaySeconds) {
                    Text("30 秒").tag(30)
                    Text("60 秒").tag(60)
                    Text("120 秒").tag(120)
                }
                .disabled(!model.replayEnabled)
                HStack {
                    Button("保存刚才片段") { model.onSaveReplay?() }
                        .disabled(!model.replayEnabled)
                    if !model.replayStatus.isEmpty {
                        Text(model.replayStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("常驻 HEVC 编码环形缓冲（码率封顶 30Mbps），按全局热键 \(model.hotkeyBindings["replay"]?.display ?? "⌥⌘B") 一键保存刚才的画面到 ~/Movies/FlowLight。120 秒约占 450MB 内存；片段首帧为关键帧，实际时长可能多约 2 秒。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var audioTab: some View {
        grouped {
            Section("源音频") {
                Toggle("启用音频", isOn: $model.audioEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                sliderRow("源音量", $model.sourceVolume, 0...1.5, 0.05,
                          "\(Int((model.sourceVolume * 100).rounded()))%")
                    .disabled(!model.audioEnabled)
                Stepper("音画偏移 \(model.audioOffset) ms", value: $model.audioOffset,
                        in: -200...200, step: 20)
                    .disabled(!model.audioEnabled)
                Text("插帧带来的延迟会自动同步音频；偏移用来微调音画对齐。音量同时作用于监听和录制/回溯。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("麦克风混音") {
                Toggle("混入麦克风", isOn: $model.micEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                    .disabled(!model.audioEnabled)
                sliderRow("麦克风音量", $model.micVolume, 0...1.5, 0.05,
                          "\(Int((model.micVolume * 100).rounded()))%")
                    .disabled(!model.audioEnabled || !model.micEnabled)
                sliderRow("监听延迟", Binding(
                    get: { Double(model.micMonitorDelayMs) },
                    set: { model.micMonitorDelayMs = Int($0) }),
                    0...300, 10, "\(model.micMonitorDelayMs) ms")
                    .disabled(!model.audioEnabled || !model.micEnabled)
                Toggle("麦克风降噪", isOn: $model.micDenoiseEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                    .disabled(!model.audioEnabled || !model.micEnabled)
                sliderRow("降噪强度", $model.micDenoiseStrength, 0...1, 0.05,
                          String(format: "%.2f", model.micDenoiseStrength))
                    .disabled(!model.audioEnabled || !model.micEnabled || !model.micDenoiseEnabled)
                if model.micEnabled, !model.micStatus.isEmpty {
                    Text(model.micStatus).font(.caption).foregroundStyle(.secondary)
                }
                Text("麦克风混进监听和录制/回溯，解说游戏、录教程用。监听延迟只影响耳机里听到的自己（太小可能啸叫，建议戴耳机），录制里麦克风按采集时刻对齐不受影响。降噪是噪声门压底噪，不是神经网络模型。混音随配置文件按源保存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var profilesTab: some View {
        grouped {
            Section("按源自动套用") {
                Toggle("选源时自动套用配置文件", isOn: $model.profileAutoApply)
                    .toggleStyle(.switch).controlSize(.mini)
                Text("窗口源按应用存一套（Infuse 电影、游戏各一套）；改插帧/超分/HDR 等会自动记到当前源的配置里。")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("当前源",
                               value: model.currentProfileName.isEmpty ? "—" : model.currentProfileName)
                Button("把当前设置存为该源的配置") { model.onProfileSaveCurrent?() }
            }
            Section("已保存的配置（\(model.profiles.count)）") {
                if model.profiles.isEmpty {
                    Text("还没有配置。选一个源、调好插帧，回来存一份。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.profiles, id: \.key) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.profile.name.isEmpty ? item.key : item.profile.name)
                            Text("\(item.profile.outputMode == "targetFPS" ? "定帧 \(Int(item.profile.targetFPS.rounded()))fps" : "插帧 \(modeName(item.profile.interpolationMode))") · 超分\(item.profile.metalFX ? "开" : "关") · 裁剪\(cropName(item.profile.cropMode)) · \(item.profile.codec.uppercased())")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.key == model.currentProfileKey {
                            Text("当前").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("套用") { model.onProfileApply?(item.key) }
                        Button(role: .destructive) { model.onProfileDelete?(item.key) } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("删除配置 \(item.profile.name)")
                    }
                }
            }
        }
    }

    private var hotkeysTab: some View {
        grouped {
            Section("全局热键（后台可用）") {
                Toggle("启用全局热键", isOn: $model.globalHotkeysEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
                if !model.hotkeyStatus.isEmpty {
                    Label(model.hotkeyStatus, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                hotkeyRow("切换插帧（开/直通）", action: "interp")
                hotkeyRow("开始 / 停止录制", action: "record")
                hotkeyRow("截图", action: "screenshot")
                hotkeyRow("全屏", action: "fullscreen")
                hotkeyRow("保存回溯片段", action: "replay")
                Text("点热键按钮后按下新组合键（需带 ⌘/⌥/⌃）；Esc 取消。窗口内快捷键 ⌘. 控制、⌘I 读数、⌘R 录制、⌘⇧S 截图不变。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var aboutTab: some View {
        grouped {
            Section {
                LabeledContent("FlowLight", value: "流光")
                LabeledContent("版本", value: model.appVersion)
                LabeledContent("采集卡",
                               value: model.hasCaptureCard ? "已检测到" : "未检测到（窗口/屏幕源可用）")
                Button("运行能力自检") { model.onSelfCheck?() }
            }
            Section {
                Text("把采集卡、屏幕或单个窗口低延迟显示在 Mac 上，实时插帧、MetalFX 超分、HDR 观感可调、HEVC/ProRes 录制。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func sliderRow(_ label: String, _ value: Binding<Double>,
                           _ range: ClosedRange<Double>, _ step: Double, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                Spacer()
                Text(text).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            // 不传 step 去掉刻度线，步进在绑定里量化
            Slider(value: Binding(
                get: { value.wrappedValue },
                set: { value.wrappedValue = ($0 / step).rounded() * step }
            ), in: range).controlSize(.small)
        }
    }

    private func setHDR(_ white: Double, _ peak: Double, _ exposure: Double) {
        model.hdrWhiteNits = white
        model.hdrPeakNits = peak
        model.hdrExposure = exposure
    }

    private func cropName(_ raw: String) -> String {
        ["off": "原始", "auto": "自动黑边", "ratio16x9": "16:9",
         "ratio4x3": "4:3", "fill": "全幅"][raw] ?? raw
    }

    private func modeName(_ raw: String) -> String {
        // 配置文件列表里定帧模式单独标注（见 profilesTab 调用处拼 outputMode）
        ["auto": "自动", "adaptive": "自适应", "off": "直通",
         "x2": "2×", "x3": "3×", "x4": "4×"][raw] ?? raw
    }

    private func hotkeyRow(_ label: String, action: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            HotkeyRecorderButton(display: model.hotkeyBindings[action]?.display ?? "未设置") { binding in
                model.onHotkeyChange?(action, binding)
            }
            if model.hotkeyBindings[action] != nil {
                Button {
                    model.onHotkeyChange?(action, nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除 \(label) 热键")
            }
        }
    }
}

/// 点一下进入录制态，按下组合键即绑定；Esc 取消。
private struct HotkeyRecorderButton: View {
    let display: String
    let onRecord: (HotkeyBinding) -> Void
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button(recording ? "按下组合键…" : display) {
            recording ? stop() : start()
        }
        .frame(minWidth: 110)
        .accessibilityLabel(recording ? "正在录制热键，按 Esc 取消" : "热键 \(display)，点击修改")
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }   // Esc 取消
            let mods = HotkeyDisplay.carbonModifiers(from: event.modifierFlags)
            guard mods & (HotkeyBinding.cmd | HotkeyBinding.option | HotkeyBinding.control) != 0
            else { return nil }   // 必须带修饰键，吞掉裸键防误绑
            let binding = HotkeyBinding(
                keyCode: Int(event.keyCode), modifiers: mods,
                display: HotkeyDisplay.string(keyCode: Int(event.keyCode), modifiers: mods,
                                              characters: event.charactersIgnoringModifiers))
            stop()
            onRecord(binding)
            return nil
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

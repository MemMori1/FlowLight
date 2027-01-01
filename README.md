# FlowLight（流光）· P0 – P4 + P3b + FR 补齐 + HDR 线性超分 / UI 产品化（1.14.0，待 Mac 构建验证）

> 📌 交接状态/进度/验证/坑 全在 **`HANDOFF.yaml`**（每次开发后必须更新）。

---

## 开发约定（每次开发都必须遵守）

**每次开发结束（无论谁、哪一轮）都要更新 `HANDOFF.yaml`**，它是跨 AI / 跨会话的唯一交接文档。至少更新这几处：

| 场景 | 要改的字段 |
|---|---|
| 做了新东西 / 修了 bug | `changelog` 追加一条（日期 + summary + items） |
| 跑了验证、拿到数字 | `verified` 追加（`item` / `result` / `cmd` / `date`） |
| 模块状态变了 | `modules.<模块>` 改为 `done / partial / wip / todo / blocked`；`phases` 同步 |
| 发现新坑 / 踩到崩溃 | `pitfalls`（怎么做会崩、正确做法）和/或 `known_issues`（严重级 / 原因 / 试过什么 / workaround） |
| 下一步计划变了 | `next`（带 P0/P1/P2 优先级） |
| 任何时候 | `meta.updated_at` |

写之前先读一遍 `HANDOFF.yaml` 的 `pitfalls` 和 `known_issues` —— 里面有 15 条踩过的坑（VT 崩溃、flow 单位、160Hz 显示链路、60→120 预算、P010 帧分析…），照着做能少走很多弯路。

**常用命令**（沙箱里必须带这两个参数，`/tmp` 重启会清空要重建）：

```bash
export CLANG_MODULE_CACHE_PATH=/tmp/mc SWIFT_MODULECACHE_PATH=/tmp/sc
cd FlowLight
swift build --disable-sandbox --scratch-path /tmp/fl-build
swift test  --disable-sandbox --scratch-path /tmp/fl-build      # 44 tests
/tmp/fl-build/debug/flowlight-bench quality                      # 画质 PSNR
/tmp/fl-build/debug/flowlight-bench rate llfi 1920 1080 30 2 3 -1   # 吞吐/延迟（末参：-1 按节拍 / 0 背靠背 / >0 固定间隔 ms）
```

macOS 26+ / Apple Silicon / SwiftPM。**P0 骨架 + P1 调度器/LLFI + P2 MetalFlow/MetalFX 已跑通**：
- 1080p30 → **LLFI 2×** → 60fps：p50 ≈ 12.2ms，丢 0
- 4K30 → **MetalFlow 2×**（1080p 光流 + 4K warp_blend）→ 60fps：p50 ≈ 17.0ms，丢 0
- 720p → LLFI 2× → **MetalFX** 放大到 1600×900 → 60fps
- HUD 浮层 / 快捷键 / 全屏 / 源菜单 / 热插拔
- 录制（HEVC / ProRes）、截图 PNG、设置持久化、能力自检
- 音频：AVSyncClock + AudioPipeline（AVAudioEngine 源节点 + 环形缓冲 + 漂移控制）
- 核心补齐（#2/#4/#5/#12）：VTProcessorCache 按配置复用 processor、有理倍率调度（24→60 2.5×）、BGRA 帧录制、遥测（GPU ms / CPU% / 内存 / 呈现延迟）
- FR 补齐：ScreenCaptureKit 屏幕源（多显示器）、插帧模式菜单、运行期降级看门狗、权限引导、诊断导出、录制音轨 + 显示输出录制、设备档案、置顶小窗、音频偏移、**10-bit（P010）HDR 直通 + EDR**

- 设计文档：`../FlowLight-概要设计说明书.docx`、`../FlowLight-详细设计说明书.docx`
- 本机：Mac mini M4 / 16GB / macOS 27.2 / Swift 6.4.2

## 目录

```
FlowLight/
├── Package.swift
├── Sources/
│   ├── FlowLightKit/                 # 领域层（无 UI，可单测）
│   │   ├── Core/                     # PixelFormat / VideoFormat / FramePacket / FLError
│   │   ├── Scheduling/               # FrameRatePlanner / PhaseMath / FrameAnalysis / PresentationScheduler
│   │   ├── Capability/               # CapabilityReport / CapabilityProbe（试跑一帧）
│   │   ├── Capture/                  # CaptureSource / UVCCaptureSource / ScreenCaptureSource / TestPatternSource
│   │   ├── Interpolation/            # InterpolationBackend / LLFIBackend / MetalFlowBackend / MetalFlowShaders / PassthroughBackend
│   │   ├── Upscaling/               # MetalFXUpscaler（MetalFX Spatial）
│   │   └── Settings/                 # AppSettings（Codable，含默认值）
│   ├── FlowLightBench/               # CLI：probe / llfi / plan
│   └── FlowLightApp/                 # AppKit 预览：CAMetalLayer + CAMetalDisplayLink（NV12→RGB）
└── Tests/FlowLightTests/             # 44 个单测（planner / phase / settings / 录制 / 缓存 / 阈值校准）
```

## 构建与运行

```bash
cd FlowLight
swift build                 # 正常环境
swift test                  # 44 个单测
swift run flowlight-bench probe
swift run flowlight-bench llfi
swift run flowlight-bench plan
swift run FlowLight         # 打开预览窗口
```

> 本会话的沙箱里 SwiftPM 需要绕一下：`swift build --disable-sandbox --scratch-path /tmp/fl-build`
> （并设 `CLANG_MODULE_CACHE_PATH=/tmp/mc SWIFT_MODULECACHE_PATH=/tmp/sc`）。

## 当前能力（已实测）

| 项 | 结果 |
|---|---|
| `flowlight-bench probe` | LLFI 720p 3.56ms / 1080p 12.82ms；OpticalFlow 1080p 13.5ms、4K 40.6ms；FRC 1080p 30.8ms、4K 109.8ms；MetalFX Spatial OK |
| `flowlight-bench llfi` | 720p 2× 3.45ms；720p 4× 10.13ms；1080p 2× 12.00ms；1080p 4× 36.64ms |
| `flowlight-bench plan` | LLFI 整数倍（2×/4×）与 MetalFlow 有理倍率两套规划 |
| `swift test` | 44 tests, 0 failures（2027-01-01 晚 HANDOFF 记录；本轮接手未重跑，见 HANDOFF） |
| `FlowLight` App（P1 冒烟） | 1080p30 → LLFI 2× → **入 30 / 出 60 fps，p50 12.2ms，丢 0** |
| `FlowLight` App（P2 冒烟，`FL_TEST_FORMAT=4k`） | 4K30 → MetalFlow 2× → **入 30 / 出 60 fps，p50 16.9–17.1ms，丢 0** |
| `flowlight-bench flowtest` | 1080p 15.2ms/帧；**4K 18.2ms/帧**（含 NV12→RGBAh + 光流 + warp） |
| `flowlight-bench metalfx` | 1080p→4K 4.53ms；720p→1440p 2.45ms（含同步等待） |
| App 冒烟（720p → 1600×900，P3） | LLFI 2× + **MetalFX 放大**：入 30 / 出 59 fps，p50 3.5ms，丢 0，MetalFX 60 帧/秒 |
| App 冒烟（P3，1080p / 4K） | 60 / 59 fps，p50 11.6ms / 16.5ms，丢 0 / 1 |
| `flowlight-bench recordtest` | 1080p30×60 帧：HEVC ✅ hvc1 2.00s；ProRes 422 HQ ✅ apch；ProRes 422 ✅ apcn |
| App 冒烟（P4，`FL_AUTORECORD=1`） | 录 4.4s → `FlowLight_…_hevc.mp4`（1080p30，hvc1），HUD 显示 `● REC 00:04 HEVC 132 帧（丢 0）` |
| App 冒烟（P4，`FL_AUTOSHOT=1`） | 截图 PNG 1920×1080 |
| `flowlight-bench audiotest` | 推 96000 样本 → 渲染 65536 帧，underrun 128（启动），overrun 0，输出 RMS 0.124（0.2 幅值 440Hz 正弦） |
| `swift test` | **44 tests, 0 failures**（+分段命名 / 能力缓存 / HDR 设置默认值） |
| App 冒烟（FR 补齐） | 菜单：屏幕（SCK）/ 插帧（自动·关·2×·4×）/ 录制 / 显示 / 源；`FL_AUTODIAG=1` → 导出 zip（settings.json + metrics.txt） |
| App 冒烟（FR-21 音轨） | 录制 4.36s → 文件含 **vide + soun 两条轨**（1920×1080@30 + AAC 48k） |
| App 冒烟（FR-09，`FL_TEST_FORMAT=hdr`） | P010 10-bit 测试图案 → 直通 → 入 30 / 出 30 fps（EDR 开启，无错误） |

## 已实现（P0 – P4 + P3b）

- `PixelFormat` / `VideoFormat` / `ColorInfo` / `FramePacket` / `FLError` / `MonotonicClock`
- `FrameRatePlanner`：整数倍（LLFI 2×/4×）与有理倍率（MetalFlow）规划 + 抖动判定 + 刷新率建议
- `PhaseMath`：延迟定律 Δ = 1/源帧率、输出时间、迟到阈值
- `CapabilityProbe`：LLFI / OpticalFlow / FRC / MetalFX 的真实试跑探测（含 `-19730` 的识别）
- `UVCCaptureSource`：枚举、格式表、默认格式选择（1080p60 NV12 优先）、采集回调、权限检查
- `TestPatternSource`：无采集卡时的合成源（滚动条纹 + 移动方块）
- `LLFIBackend`：prepare（含试跑）/ submit（相位 → 输出 PTS）/ teardown
- `MetalPreviewView`：CAMetalLayer + CAMetalDisplayLink + NV12→RGB fragment shader + 最新帧存储
- `AppSettings`：全部设置项与默认值，JSON 读写
- **P1**：`FrameAnalysis`（重复帧 MAD<0.8 / 切镜 MAD>18）、`PresentationScheduler`（输出槽位、相位、Δ=1/源帧率、队列裁剪、迟到丢弃、重复计数、插帧耗时 p50/p99）、`LLFIBackend` 输出缓冲池（CVPixelBufferPool）、`PipelineCoordinator`（自动选后端 → 调度 → 呈现）
- **FR-09（部分）**：`fmain_p010` 着色器（10-bit YUV → BT.2020 有限范围 → RGB）、P010 测试图案（16-bit 平面）、`wantsExtendedDynamicRangeContent` EDR、`preferHDR` 设置 + 菜单（⌥⌘E）、UVC 格式选择优先 P010；**HDR 插帧走 MetalFlow 10-bit 路径**（quality10 PSNR 58.65/51.46 dB）；呈现走线性 rgba16Float + MetalFX(linear) + EDR，或菜单切 PQ→SDR 色调映射
- **FR 补齐 2（FR-21 / FR-14 / FR-17 / 音频偏移）**：`Recorder.appendAudio`（Float32→CMSampleBuffer→AAC 320k 音轨）；录制源可选「采集源 / 显示输出（插帧后）」；`AppSettings.deviceProfiles` + `formatPreference/onFormatChosen` 按设备记住格式；`AppSettings` 持久化插帧模式 / 录制源 / 音频偏移；置顶小窗（NSWindow .floating + 第二个 MetalPreviewView 镜像 `lastFrame`）；音频偏移 ±20ms 菜单
- **FR 补齐**：`ScreenCaptureSource`（SCK 单显示器，NV12 420v，60fps，权限检查）；源菜单列出显示器；`FrameRatePlanner.forced` + 插帧菜单（自动/关/2×/4×）；`DegradePolicy` + `watchdogTick()`（迟到丢帧 ≥5/s → 降级一级：LLFI→MetalFlow→直通）；权限引导（摄像头被拒 / 屏幕录制未授权 → NSAlert）；`Diagnostics.export`（zip）；音频自动启用（发现输入设备时）
- **P3b**：`AVSyncClock`（目标占用 = 插帧 Δ + 40ms 缓冲 + 用户偏移；漂移判定 ±20ms）、`AudioPipeline`（AVAudioEngine + `AVAudioSourceNode` + 2 秒环形缓冲；超占用丢旧、欠载补静音、underrun/overrun 计数）、`AudioCaptureService`（`AVCaptureAudioDataOutput` → 交错 Float32 48k；无设备静默跳过）
- **P4**：`Recorder`（AVAssetWriter：HEVC Main / ProRes 422 HQ / 422；PTS 归零；`isReadyForMoreMediaData` 背压丢帧计数；`.partial` → 原子重命名；磁盘余量守卫 `remainingSeconds`）、`Screenshot`（CIImage → PNG）、`AppSettings` 持久化（`~/Library/Application Support/FlowLight/settings.json`，含 showHUD）、菜单「录制」（⌥⌘R / 编码选择 / 截图 ⌥⌘P / 能力自检 ⌥⌘T）
- **P3**：`HUDView` 半透明浮层（3 行指标，0.5s 刷新）；菜单「源」（UVC 设备 + 测试图案 1080p/4K/720p）与「显示」（HUD ⌥⌘H、全屏 ⌥⌘F、MetalFX 开关 ⌥⌘M）；热插拔通知（设备断开自动回退测试图案）；**MetalFX 接进呈现**（drawable > 帧时走 `MetalFXUpscaler`，否则线性兜底）；重复 tick 跳过重绘（160Hz 下从 160 次/秒降到 60 次/秒）
- **P2**：`MetalFlowBackend`（VTOpticalFlow + `nv12_to_rgba_half` + `warp_blend` 内核；双向一致性遮挡加权；warm-up）、`MetalFXUpscaler`（MetalFX Spatial 封装）、预览器 BGRA 路径、4K 测试图案、`flowtest` / `metalfx` 基准

## 下一步（按详细设计）

| 阶段 | 内容 |
|---|---|
| P5 | 兼容性矩阵、性能调优、打包（.app bundle + Info.plist + ad-hoc 签名；Developer ID + notarytool 需证书）、Beta |
| FR 剩余 | FR-20 自动更新、VRR 自动切刷新率；HDR 已做 P010 10-bit 插帧（MetalFlow）+ 线性 rgba16Float MetalFX/EDR 呈现（待真机观感确认） |
| P3 | 音频（AVAudioEngine + AVSyncClock）、热插拔、HUD 完整 |
| P4 | 录制（AVAssetWriter HEVC/ProRes）、设置持久化、能力自检页面 |
| P5 | 兼容性矩阵、公证打包、Beta |

## 已知问题 / 债务

- 包内用 Swift 5 语言模式（`swiftLanguageMode(.v5)`），P1 起切 Swift 6 严格并发。
- 能力探测首次全量跑约 40 秒，之后走 CapabilityCache（OS build + GPU 为键，热缓存 0.2ms）；菜单可强制重探。
- 这台机器显示器是 160Hz：60fps 输出在 160Hz 上不是整数节奏（2/3/3 刷新）→ 会有轻微 judder；planner 已提示「切 120Hz」。P3 做「自动建议/切换刷新率」。
- 160Hz 下 display link 会以 160Hz 触发，其中约 100 次/秒是「重复呈现」（正常，显示快于内容）；HUD 里的「重复」计数含这部分。
- **VTOpticalFlow 的 flow 语义（实测）**：输出为 2 通道 float16（`2C0h`，可按 `.rg16Float` 取纹理），单位是 **flow 网格像素**（1080p 输入 → 240×135，即 1/8；4K → 480×270）；16:9 输入正好 /8，非 16:9 会被 letterbox 到 4:3 网格 → 代码里用 `scaleX/scaleY` 分别换算。`warp_blend` 已按此实现。
- MetalFlow 的遮挡一致性用「前向 + 后向 flow 之和」近似（`|f + b|`），后续可升级为在 warp 位置采样后向 flow 的严格一致性。
- 音频采集（`AudioCaptureService`）与热插拔一样：**没有采集卡，未真机验证**；本机无音频输入设备，App 里显示「音频 关」。
- 音频只做了播放链路（440Hz 正弦验证）；A/V 偏移的菜单可调、漂移自动重采样尚未做（当前超占用丢旧 + 欠载补静音）。
- MetalFX 只在 drawable ≥ 帧尺寸时启用；drawable 更小（窗口缩小）时走线性采样兜底。
- 菜单快捷键用 ⌥⌘ 组合（HUD ⌥⌘H / 全屏 ⌥⌘F / MetalFX ⌥⌘M / 录制 ⌥⌘R / 截图 ⌥⌘P / 自检 ⌥⌘T）。
- 录制可选采集源 / 显示输出（插帧后），含 AAC 音轨（hostTime 对齐），自动分段默认 600s。
- 录制的 `.partial` 无 moov 无法修复；启动时移到 `recovered/` 保留，靠自动分段限制损失。


---

## 打包（P5）

```bash
Scripts/make-app.sh                 # → dist/FlowLight.app（release + Info.plist + 图标 + ad-hoc 签名）
FL_VERSION=0.5.1 Scripts/make-app.sh
open dist/FlowLight.app
```

产物：`dist/FlowLight.app`（约 2.6 MB）
- `Contents/MacOS/FlowLight`（release，strip 过）
- `Contents/Info.plist`：`com.flowlight.app`、`LSMinimumSystemVersion 26.0`、
  `NSCameraUsageDescription` / `NSMicrophoneUsageDescription`（采集卡/音频授权弹窗要用）
- `Contents/Resources/AppIcon.icns`：`Scripts/make-icon.py` 用 Pillow 画的（深色圆角 + 青色流光条）
- 签名：ad-hoc（`codesign --sign -`），够本机跑；Developer ID / notarytool 需要证书，还没做

图标重新生成（PIL 在 bundled python 里，系统 python3 没有）：

```bash
PY=/Users/edwa2d4th/.dsh/dsh-runtimes/dsh-primary-runtime/dependencies/python/bin/python3
$PY Scripts/make-icon.py /tmp/FlowLight.iconset && iconutil -c icns /tmp/FlowLight.iconset -o /tmp/AppIcon.icns
```

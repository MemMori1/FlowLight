# FlowLight（流光）

把采集卡 / 屏幕画面低延迟显示在 Mac 上，实时插帧、超分、录制。

## 功能

- **采集**：UVC 采集卡、屏幕、单个窗口（启动自动恢复上次源）
- **插帧**：30 → 60（LLFI / MetalFlow）
- **超分**：MetalFX
- **HDR**：P010 直通 + EDR，观感可调
- **录制**：HEVC / ProRes + 音轨

## 要求

macOS 26+ · Apple Silicon

## 构建运行

```bash
swift build
swift test
swift run FlowLight
```

## 现状

核心链路已跑通：1080p30 → 60，HDR 插帧 p50 约 10ms。采集卡真机待验证。

进度细节见 `HANDOFF.yaml`，设计文档在上级目录。

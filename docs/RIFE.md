# RIFE 神经插帧

FlowLight 可选插帧引擎（设置 → 插帧 → 引擎 → RIFE 神经插帧）。

## 模型

- Practical-RIFE v4 IFNet（ECCV 2022，MIT © Megvii Inc.，见 `Resources/LICENSE-RIFE`）
- 权重：TensorForger/RIFE-safetensors（官方 v4 IFNet 权重，MIT），权重未改
- 自转换 Core ML fp16 小画布版（coremltools 9，转换脚本思路：固定画布 trace，
  warp 网格用 arange 在图内生成，block_tea 教师块不进图）：
  - `RIFE-640.mlpackage` 640×384：源 >25fps（30fps）用
  - `RIFE-768.mlpackage` 768×448：源 ≤25fps（24fps 电影）用
- 随 app 打包在 `Contents/Resources/`，首次使用编译并缓存到 `~/Library/Caches/FlowLight/`

## 为什么不用现成 960×544 版

singletonstudio/RIFE-CoreML（960×544）在基础款 M4 mini 实测推理 p50：
cpuAndGPU 117.5ms、all/cpuAndNeuralEngine 约 49ms。24fps 源 2× 每对预算
41.7ms、30fps 预算 33.3ms，光推理就超预算，硬接节拍比光流还差。
小画布在 M4 mini 实测推理 p50（cpuAndNeuralEngine）：640×384 为 19.2ms
（30fps 预算 33.3ms 内）、768×448 为 28.1ms（24fps 预算 41.7ms 内）；
all 为 22.1/31.5ms，cpuAndGPU 为 67.0/91.3ms，故后端固定走神经引擎。
首槽余量 55ms（推理+转换约 24ms，余量抗 ANE 抖动尖峰）。app 内实测（测试图案 1080p30，640 画布）：convert 2.3ms + predict 约 20ms + write 1.2ms，出帧 60fps。

## 约束（模型决定的，不是偷懒）

- 只出 t=0.5 中间帧，只支持整数 2×（1 次推理）；
  3×、4×（递归 3 次必然超预算）、自适应有理倍率、HDR（P010）自动回退光流
- 源帧等比 fit 进画布，插帧帧细节上限约画布尺寸再放大回源尺寸；
  源帧保持全幅。人物边缘、字幕稳定性优于光流 warp，锐度略逊
- 延迟高于光流，看电影无感，打游戏建议光流
- 看门狗降级时自动回退光流，恢复后试回 RIFE

## 冒烟

`FL_ENGINE=rife FL_INTERP=x2` 启动覆盖（不落盘）；
`FL_RIFE_MODEL=/path/RIFE-640.mlpackage` 指定模型路径（bench/测试）。

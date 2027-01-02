// MetalFlow 的内嵌 MSL（SwiftPM 不编译 .metal，运行时 makeLibrary(source:)）。
// 约定：flow 值单位 = flow 网格像素；输入像素位移 = flow * (inputW / flowW, inputH / flowH)。
let metalFlowShaderSource = """
#include <metal_stdlib>
using namespace metal;

static inline float3 flYUVToRGB(float ySample, float2 uvSample) {
    float yv = ySample * 255.0;
    float2 c = uvSample * 255.0 - 128.0;
    float yy = (yv - 16.0) / 219.0;
    float cb = c.x / 224.0;
    float cr = c.y / 224.0;
    return float3(yy + 1.402 * cr,
                  yy - 0.344136 * cb - 0.714136 * cr,
                  yy + 1.772 * cb);
}

// NV12 -> RGBA16F（供 VTOpticalFlow 输入；可顺带缩放到 flow 输入尺寸）
kernel void nv12_to_rgba_half(texture2d<float, access::sample> yTex [[texture(0)]],
                              texture2d<float, access::sample> uvTex [[texture(1)]],
                              texture2d<float, access::write> out [[texture(2)]],
                              uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    uint W = out.get_width(), H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 uv = (float2(gid) + 0.5) / float2(W, H);
    float3 rgb = flYUVToRGB(yTex.sample(s, uv).r, uvTex.sample(s, uv).rg);
    out.write(float4(rgb, 1.0), gid);
}

// 双向 warp + 遮挡一致性混合（详细设计 §5.3）
// 全分辨率 flow 细化（P0 #1，默认关闭 refineRange=0）：实测 1080p 15.2→54.8ms（不一致掩码）
// 或 18.2ms + PSNR 40.45（边缘掩码），都不如不开（40.83）→ 保留代码、默认关。
// 只在「前后向不一致」的像素上做局部块匹配，
// 以 1/8 上采样光流为初值，在 ±range 像素内用 3×3 亮度块 SAD 找最优位移。
kernel void flow_refine(texture2d<float, access::sample> flowLow [[texture(0)]],
                        texture2d<float, access::sample> srcY [[texture(1)]],
                        texture2d<float, access::sample> dstY [[texture(2)]],
                        texture2d<float, access::sample> otherFlow [[texture(3)]],
                        texture2d<float, access::write> flowOut [[texture(4)]],
                        constant float &scaleX [[buffer(0)]],
                        constant float &scaleY [[buffer(1)]],
                        constant float &maxFlow [[buffer(2)]],
                        constant int &range [[buffer(3)]],
                        uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    uint W = flowOut.get_width(), H = flowOut.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 wh = float2(W, H);
    float2 uv = (float2(gid) + 0.5) / wh;
    float2 sc = float2(scaleX, scaleY);

    float2 f0 = flowLow.sample(s, uv).xy;           // flow units
    float2 fp = f0 * sc;                             // input px
    float2 other = otherFlow.sample(s, uv).xy * sc;
    // 只在「不一致 且 有边缘」的像素上细化（否则代价太大）
    float gx = srcY.sample(s, uv + float2(1.0, 0.0) / wh).r - srcY.sample(s, uv - float2(1.0, 0.0) / wh).r;
    float gy = srcY.sample(s, uv + float2(0.0, 1.0) / wh).r - srcY.sample(s, uv - float2(0.0, 1.0) / wh).r;
    float grad = abs(gx) + abs(gy);
    if (length(fp + other) < 1.5 || grad < 0.08) {
        flowOut.write(float4(f0, 0.0, 1.0), gid);
        return;
    }

    float best = 1e9;
    float2 bestF = fp;
    for (int dy = -range; dy <= range; dy++) {
        for (int dx = -range; dx <= range; dx++) {
            float2 cand = fp + float2(float(dx), float(dy));
            float cost = 0.0;
            for (int oy = -1; oy <= 1; oy++) {
                for (int ox = -1; ox <= 1; ox++) {
                    float2 o = float2(float(ox), float(oy));
                    float a = srcY.sample(s, uv + o / wh).r;
                    float b = dstY.sample(s, uv + (cand + o) / wh).r;
                    cost += abs(a - b);
                }
            }
            if (cost < best) { best = cost; bestF = cand; }
        }
    }
    float fl = length(bestF);
    if (fl > maxFlow) bestF *= maxFlow / fl;
    flowOut.write(float4(bestF / sc, 0.0, 1.0), gid);
}


// 字幕锁定（2027-01-02 用户报字幕仍抽风，静止保护第二轮）：
// 真字幕是白笔画+黑描边、边缘抗锯齿与移动背景混合，边缘像素同点差大、
// 单像素静止保护恰好盖不住最抖的那一圈；保护区也不扩张，字形外光晕照样被 warp 拉扯。
// 检测：字幕带（下部/顶部）内 9 点邻域里，静止像素同时含极亮与极暗（白字+黑描边）
// 且静止占比够 → 判定文字区，整片（含字形外 5-6px 光晕）锁最近原帧，不许 warp 动。
// 人物边缘的静止侧只有背景一侧，极少同时含两极，不误锁；光流近零时不算（省采样）。
static inline float flTextLock(texture2d<float, access::sample> prevY,
                               texture2d<float, access::sample> curY,
                               float2 uv, float2 wh, float flowMag) {
    if (flowMag < 1.0) return 0.0;
    if (!(uv.y > 0.62 || uv.y < 0.15)) return 0.0;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 offs[9] = { float2(0, 0), float2(5, 0), float2(-5, 0), float2(0, 5), float2(0, -5),
                       float2(6, 6), float2(6, -6), float2(-6, 6), float2(-6, -6) };
    float staticSum = 0.0;
    float mn = 1.0, mx = 0.0;
    int cnt = 0;
    for (int i = 0; i < 9; i++) {
        float2 nuv = uv + offs[i] / wh;
        float a = prevY.sample(s, nuv).r;
        float b = curY.sample(s, nuv).r;
        float st = 1.0 - smoothstep(0.006, 0.035, abs(a - b));
        staticSum += st;
        if (st > 0.5) { mn = min(mn, a); mx = max(mx, a); cnt++; }
    }
    if (cnt < 3) return 0.0;
    float frac = staticSum / 9.0;
    return smoothstep(0.65, 0.80, mx) * (1.0 - smoothstep(0.18, 0.32, mn))
         * smoothstep(0.12, 0.30, frac);
}

kernel void warp_blend(texture2d<float, access::sample> prevY [[texture(0)]],
                       texture2d<float, access::sample> prevUV [[texture(1)]],
                       texture2d<float, access::sample> curY [[texture(2)]],
                       texture2d<float, access::sample> curUV [[texture(3)]],
                       texture2d<float, access::sample> fwd [[texture(4)]],
                       texture2d<float, access::sample> bwd [[texture(5)]],
                       texture2d<float, access::write> out [[texture(6)]],
                       constant float &t [[buffer(0)]],
                       constant float &scaleX [[buffer(1)]],
                       constant float &scaleY [[buffer(2)]],
                       constant float &sigma [[buffer(3)]],
                       constant float &maxFlow [[buffer(4)]],
                       constant float &confMin [[buffer(5)]],
                       constant float &blendOnly [[buffer(6)]],
                       uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    constexpr sampler sn(filter::nearest, address::clamp_to_edge);
    uint W = out.get_width(), H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 uv = (float2(gid) + 0.5) / float2(W, H);
    // 切镜/积压混合（SVP Blend adjacent）：同点线性混合，不采光流。
    if (blendOnly > 0.5) {
        float3 F0 = flYUVToRGB(prevY.sample(s, uv).r, prevUV.sample(s, uv).rg);
        float3 F1 = flYUVToRGB(curY.sample(s, uv).r, curUV.sample(s, uv).rg);
        out.write(float4(mix(F0, F1, t), 1.0), gid);
        return;
    }

    float2 f = fwd.sample(s, uv).xy * float2(scaleX, scaleY);
    float2 b = bwd.sample(s, uv).xy * float2(scaleX, scaleY);
    float fl = length(f);
    if (fl > maxFlow) f *= maxFlow / fl;
    float bl = length(b);
    if (bl > maxFlow) b *= maxFlow / bl;

    // v1 基础：同点一致性 + 双向平均。
    // 实测记录（1080p 合成序列 PSNR，见 flowlight-bench quality）：
    //   v1 平移 56.44 / 带纹理遮挡 48.72 / 无纹理遮挡 40.83
    //   v2 warp 位置一致性+可见性选择 → 更差（36.1）已弃
    //   v3 联合双边 flow 上采样 → 40.35 已弃
    //   v4 候选光流选择（见下）→ 57.32 / 53.21 / 42.21 ← 现用
    // 关键认知：无纹理纯色物体 VTOpticalFlow 估不出运动（fwd.x≈0.2 格而非 1.0），
    // 那是光流法的固有短板；带纹理前景（真实内容）才是有效基准。
    float c = length(f + b);
    float w = exp(-c / max(0.001, sigma));
    float conf = clamp((w - confMin) / max(0.0001, 1.0 - confMin), 0.0, 1.0);

    float2 wh = float2(W, H);
    float2 uv0 = uv - (t * f) / wh;
    float2 uv1 = uv - ((1.0 - t) * b) / wh;
    float yA = prevY.sample(s, uv0).r;
    float yB = curY.sample(s, uv1).r;
    // 双向 warp 落点亮度不一致 = 遮挡或光流错（同点 f+b 一致性查不出的那种：
    // 字幕区光流被背景带偏时 f/b 彼此一致、conf 很高，但落点对不上）
    float photoErr = abs(yA - yB);
    // 静止保护：同点两帧几乎没变（字幕/台标/静止背景）→ 中间帧就该等于它。
    // 大源光流网格一格 32px，背景运动糊进字幕带是字幕鬼影主因（2027-01-02 用户报）
    float y0 = prevY.sample(s, uv).r;
    float y1 = curY.sample(s, uv).r;
    // 容噪放宽：窗口采集缩放+压缩噪声同点差可达 0.02-0.03，旧阈值 0.018 盖不住
    float staticW = 1.0 - smoothstep(0.006, 0.035, abs(y0 - y1));
    float textLock = flTextLock(prevY, curY, uv, wh, max(fl, bl));

    float3 A = flYUVToRGB(yA, prevUV.sample(s, uv0).rg);
    float3 B = flYUVToRGB(yB, curUV.sample(s, uv1).rg);
    // 相位权重代替 50/50：t=0.25 更信 prev-warp，远帧错位贡献的鬼影减半
    float3 warped = mix(A, B, t);
    float3 rgb = warped;
    bool needOrig = (conf < 0.98) || (staticW > 0.01) || (photoErr > 0.06) || (textLock > 0.01);
    float3 F0 = float3(0.0), F1 = float3(0.0);
    if (needOrig) {
        F0 = flYUVToRGB(y0, prevUV.sample(s, uv).rg);
        F1 = flYUVToRGB(y1, curUV.sample(s, uv).rg);
        // 回退用软最近帧而非交叉淡化：淡化在运动边缘必然双影
        float3 fallback = mix(F0, F1, smoothstep(0.35, 0.65, t));
        rgb = mix(fallback, warped, conf);
    }

    // v4 候选搜索（触发：前后向不一致 / 光流不连续 / 光度不一致）：
    // 邻域光流候选 + 零流（静止/字幕）+ 反向流，5 点十字块误差选最自洽的，
    // 单像素误差在细笔画上逐相位翻转是抽搐来源之一
    // 邻域候选只在可能触发搜索/静止保护时才采：conf 高、光度一致且非静止的像素
    // warp 本就可信，省 9 次采样（每相位重复一遍，是 warp 耗时大头之一）。
    // maxDev 单独触发（其余都正常）时跳过搜索：落点已一致，候选结果与 warp 无异。
    bool needCand = (conf < 0.85) || (photoErr > 0.06) || (staticW > 0.01);
    float2 cand[11];
    float maxDev = 0.0;
    if (needCand) {
        float fw = float(fwd.get_width()), fh = float(fwd.get_height());
        int2 base = int2(floor(uv * float2(fw, fh)));
        int2 offs[9] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1),
                         int2(1, 1), int2(1, -1), int2(-1, 1), int2(-1, -1) };
        for (int i = 0; i < 9; i++) {
            int2 cc = clamp(base + offs[i], int2(0), int2(int(fw) - 1, int(fh) - 1));
            float2 cuv = (float2(cc) + 0.5) / float2(fw, fh);
            float2 fc = fwd.sample(sn, cuv).xy * float2(scaleX, scaleY);
            float fcl = length(fc);
            if (fcl > maxFlow) fc *= maxFlow / fcl;
            cand[i] = fc;
            maxDev = max(maxDev, length(fc - f));
        }
        cand[9] = float2(0.0);   // 静止候选
        cand[10] = -b;           // 反向流候选
    }
    if (needCand && (conf < 0.85 || maxDev > 1.5 || photoErr > 0.06)) {
        float bestErr = 1e9;
        int bestIdx = 0;
        float errs[11];
        for (int i = 0; i < 11; i++) {
            float2 fc = cand[i];
            float2 u0 = uv - (t * fc) / wh;
            float2 u1 = uv + ((1.0 - t) * fc) / wh;
            float e = abs(prevY.sample(s, u0).r - curY.sample(s, u1).r);
            e += abs(prevY.sample(s, u0 + float2(2.0, 0.0) / wh).r - curY.sample(s, u1 + float2(2.0, 0.0) / wh).r);
            e += abs(prevY.sample(s, u0 - float2(2.0, 0.0) / wh).r - curY.sample(s, u1 - float2(2.0, 0.0) / wh).r);
            e += abs(prevY.sample(s, u0 + float2(0.0, 2.0) / wh).r - curY.sample(s, u1 + float2(0.0, 2.0) / wh).r);
            e += abs(prevY.sample(s, u0 - float2(0.0, 2.0) / wh).r - curY.sample(s, u1 - float2(0.0, 2.0) / wh).r);
            e = e * 0.2 + 0.0007 * length(fc - f);
            errs[i] = e;
            if (e < bestErr) { bestErr = e; bestIdx = i; }
        }
        // 软混合近优候选流：硬 argmin 逐相位翻转是边缘抽搐来源
        float2 fc = float2(0.0);
        float wsum = 0.0;
        for (int i = 0; i < 11; i++) {
            float wi = exp(-(errs[i] - bestErr) / 0.008);
            fc += wi * cand[i];
            wsum += wi;
        }
        fc /= max(wsum, 1e-6);
        float2 u0 = uv - (t * fc) / wh;
        float2 u1 = uv + ((1.0 - t) * fc) / wh;
        float3 best = mix(flYUVToRGB(prevY.sample(s, u0).r, prevUV.sample(s, u0).rg),
                          flYUVToRGB(curY.sample(s, u1).r, curUV.sample(s, u1).rg), t);
        float ok = 1.0 - clamp(bestErr / 0.08, 0.0, 1.0);
        rgb = mix(rgb, best, ok);
        // 候选也救不了（真遮挡）→ 最近原帧：宁可轻微跳变，不要双影抽搐
        float failW = smoothstep(0.12, 0.22, bestErr) * 0.85;
        if (failW > 0.0) {
            if (!needOrig) {
                F0 = flYUVToRGB(y0, prevUV.sample(s, uv).rg);
                F1 = flYUVToRGB(y1, curUV.sample(s, uv).rg);
            }
            rgb = mix(rgb, mix(F0, F1, smoothstep(0.35, 0.65, t)), failW);
        }
    }
    // 静止保护最后压：只在 warp 可疑处（光度不一致/光流不连续）生效，
    // 平滑纹理平移时同点差也小，无门控会把运动冻住。
    // 门控调灵敏（慢摇时 photoErr/maxDev 都小，旧门控只压一半、逐相位残影抽风）；
    // 锁软最近原帧而非 mix(F0,F1,t)：t 混合在同点差非零处逐相位亮度脉动。
    float staticGate = max(smoothstep(0.005, 0.02, photoErr), smoothstep(0.6, 1.8, maxDev));
    float lockW = max(staticW * staticGate, textLock);
    if (lockW > 0.01) {
        rgb = mix(rgb, mix(F0, F1, smoothstep(0.35, 0.65, t)), lockW);
    }
    out.write(float4(rgb, 1.0), gid);
}

// ---------- P0 #4：10-bit（P010）路径 ----------

static inline float3 flYUV10ToRGB(float y10, float2 c10) {
    float yy = clamp((y10 - 64.0) / 876.0, 0.0, 1.0);
    float cb = (c10.x - 512.0) / 896.0;
    float cr = (c10.y - 512.0) / 896.0;
    return float3(yy + 1.4746 * cr,
                  yy - 0.16455 * cb - 0.57135 * cr,
                  yy + 1.8814 * cb);
}

// P010（10-bit，值在 16-bit 容器里 <<6）→ RGBA16F（BT.2020 有限范围）
kernel void p010_to_rgba_half(texture2d<float, access::sample> yTex [[texture(0)]],
                              texture2d<float, access::sample> uvTex [[texture(1)]],
                              texture2d<float, access::write> out [[texture(2)]],
                              uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    uint W = out.get_width(), H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 uv = (float2(gid) + 0.5) / float2(W, H);
    float y10 = yTex.sample(s, uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, uv).rg * 1023.0;
    float yy = clamp((y10 - 64.0) / 876.0, 0.0, 1.0);
    float cb = (c10.x - 512.0) / 896.0;
    float cr = (c10.y - 512.0) / 896.0;
    float r = yy + 1.4746 * cr;
    float g = yy - 0.16455 * cb - 0.57135 * cr;
    float b = yy + 1.8814 * cb;
    out.write(float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0), gid);
}

// 10-bit 合成：以 2×2 像素为一组（线程数 = 输出一半），写 4 个 Y + 1 个 UV（BT.2020 有限范围）
kernel void warp_blend_p010(texture2d<float, access::sample> prevY [[texture(0)]],
                            texture2d<float, access::sample> prevUV [[texture(1)]],
                            texture2d<float, access::sample> curY [[texture(2)]],
                            texture2d<float, access::sample> curUV [[texture(3)]],
                            texture2d<float, access::sample> fwd [[texture(4)]],
                            texture2d<float, access::sample> bwd [[texture(5)]],
                            texture2d<float, access::write> outY [[texture(6)]],
                            texture2d<float, access::write> outUV [[texture(7)]],
                            constant float &t [[buffer(0)]],
                            constant float &scaleX [[buffer(1)]],
                            constant float &scaleY [[buffer(2)]],
                            constant float &sigma [[buffer(3)]],
                            constant float &maxFlow [[buffer(4)]],
                            constant float &confMin [[buffer(5)]],
                            constant float &blendOnly [[buffer(6)]],
                            uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    constexpr sampler sn(filter::nearest, address::clamp_to_edge);
    uint W = outY.get_width(), H = outY.get_height();
    uint2 p0 = gid * 2;
    if (p0.x >= W || p0.y >= H) return;
    float2 wh = float2(W, H);
    // 切镜/积压混合（SVP Blend adjacent）：同点线性混合，不采光流；
    // 输出写入与正常路径尾部一致（4 个 Y + 1 个 UV，BT.2020 有限范围）。
    if (blendOnly > 0.5) {
        float3 accB = float3(0.0);
        for (int j = 0; j < 2; j++) {
            for (int i = 0; i < 2; i++) {
                uint2 p = p0 + uint2(uint(i), uint(j));
                if (p.x >= W || p.y >= H) continue;
                float2 uv = (float2(p) + 0.5) / wh;
                float3 F0 = flYUV10ToRGB(prevY.sample(s, uv).r * 1023.0, prevUV.sample(s, uv).rg * 1023.0);
                float3 F1 = flYUV10ToRGB(curY.sample(s, uv).r * 1023.0, curUV.sample(s, uv).rg * 1023.0);
                float3 rgb = mix(F0, F1, t);
                accB += rgb;
                float yy = 0.2627 * rgb.r + 0.6780 * rgb.g + 0.0593 * rgb.b;
                float y10 = clamp(64.0 + 876.0 * yy, 64.0, 940.0);
                outY.write(float4(y10 / 1023.0, 0.0, 0.0, 1.0), p);
            }
        }
        float3 avgB = accB / 4.0;
        float yyB = 0.2627 * avgB.r + 0.6780 * avgB.g + 0.0593 * avgB.b;
        float cbB = -0.13963 * avgB.r - 0.36037 * avgB.g + 0.5 * avgB.b;
        float crB = 0.5 * avgB.r - 0.45979 * avgB.g - 0.04021 * avgB.b;
        float u10B = clamp(512.0 + 896.0 * cbB, 64.0, 960.0);
        float v10B = clamp(512.0 + 896.0 * crB, 64.0, 960.0);
        outUV.write(float4(u10B / 1023.0, v10B / 1023.0, 0.0, 1.0), gid);
        return;
    }
    float2 sc = float2(scaleX, scaleY);
    float2 uvC = (float2(p0) + 1.0) / wh;

    float2 f = fwd.sample(s, uvC).xy * sc;
    float2 b = bwd.sample(s, uvC).xy * sc;
    float fl = length(f); if (fl > maxFlow) f *= maxFlow / fl;
    float bl = length(b); if (bl > maxFlow) b *= maxFlow / bl;
    float c = length(f + b);
    float w = exp(-c / max(0.001, sigma));
    float conf = clamp((w - confMin) / max(0.0001, 1.0 - confMin), 0.0, 1.0);

    // v4+鬼影修复（同 8-bit 路径）：光度不一致触发、零流/反向流候选、5 点块误差
    float2 uv0C = uvC - (t * f) / wh;
    float2 uv1C = uvC - ((1.0 - t) * b) / wh;
    float photoErr = abs(prevY.sample(s, uv0C).r - curY.sample(s, uv1C).r);
    // 同 8-bit 路径：邻域候选按需采（中心静止度近似子像素静止保护需求）
    float staticWC = 1.0 - smoothstep(0.006, 0.035,
        abs(prevY.sample(s, uvC).r - curY.sample(s, uvC).r));
    float textLock = flTextLock(prevY, curY, uvC, wh, max(fl, bl));
    bool needCand = (conf < 0.85) || (photoErr > 0.06) || (staticWC > 0.01);
    float2 cand[11];
    float maxDev = 0.0;
    if (needCand) {
        float fw = float(fwd.get_width()), fh = float(fwd.get_height());
        int2 base = int2(floor(uvC * float2(fw, fh)));
        int2 offs[9] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1),
                         int2(1, 1), int2(1, -1), int2(-1, 1), int2(-1, -1) };
        for (int i = 0; i < 9; i++) {
            int2 cc = clamp(base + offs[i], int2(0), int2(int(fw) - 1, int(fh) - 1));
            float2 cuv = (float2(cc) + 0.5) / float2(fw, fh);
            float2 fc = fwd.sample(sn, cuv).xy * sc;
            float fcl = length(fc);
            if (fcl > maxFlow) fc *= maxFlow / fcl;
            cand[i] = fc;
            maxDev = max(maxDev, length(fc - f));
        }
        cand[9] = float2(0.0);
        cand[10] = -b;
    }
    bool search = needCand && (conf < 0.85 || maxDev > 1.5 || photoErr > 0.06);
    float2 bestFC = f;
    float searchOk = 0.0;
    float failW = 0.0;
    if (search) {
        float bestErr = 1e9;
        int bestIdx = 0;
        float errs[11];
        for (int k = 0; k < 11; k++) {
            float2 fc = cand[k];
            float2 w0 = uvC - (t * fc) / wh;
            float2 w1 = uvC + ((1.0 - t) * fc) / wh;
            float e = abs(prevY.sample(s, w0).r - curY.sample(s, w1).r);
            e += abs(prevY.sample(s, w0 + float2(2.0, 0.0) / wh).r - curY.sample(s, w1 + float2(2.0, 0.0) / wh).r);
            e += abs(prevY.sample(s, w0 - float2(2.0, 0.0) / wh).r - curY.sample(s, w1 - float2(2.0, 0.0) / wh).r);
            e += abs(prevY.sample(s, w0 + float2(0.0, 2.0) / wh).r - curY.sample(s, w1 + float2(0.0, 2.0) / wh).r);
            e += abs(prevY.sample(s, w0 - float2(0.0, 2.0) / wh).r - curY.sample(s, w1 - float2(0.0, 2.0) / wh).r);
            e = e * 0.2 + 0.0007 * length(fc - f);
            errs[k] = e;
            if (e < bestErr) { bestErr = e; bestIdx = k; }
        }
        float2 softFC = float2(0.0);
        float wsum = 0.0;
        for (int k = 0; k < 11; k++) {
            float wi = exp(-(errs[k] - bestErr) / 0.008);
            softFC += wi * cand[k];
            wsum += wi;
        }
        bestFC = softFC / max(wsum, 1e-6);
        searchOk = 1.0 - clamp(bestErr / 0.08, 0.0, 1.0);
        failW = smoothstep(0.12, 0.22, bestErr) * 0.85;
    }

    float3 acc = float3(0.0);
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            uint2 p = p0 + uint2(uint(i), uint(j));
            if (p.x >= W || p.y >= H) continue;
            float2 uv = (float2(p) + 0.5) / wh;
            float2 uv0 = uv - (t * f) / wh;
            float2 uv1 = uv - ((1.0 - t) * b) / wh;
            float3 A = flYUV10ToRGB(prevY.sample(s, uv0).r * 1023.0, prevUV.sample(s, uv0).rg * 1023.0);
            float3 B = flYUV10ToRGB(curY.sample(s, uv1).r * 1023.0, curUV.sample(s, uv1).rg * 1023.0);
            float3 rgb = mix(A, B, t);
            float y0 = prevY.sample(s, uv).r;
            float y1 = curY.sample(s, uv).r;
            float staticW = 1.0 - smoothstep(0.006, 0.035, abs(y0 - y1));
            bool needOrig = (conf < 0.98) || (staticW > 0.01) || (photoErr > 0.06) || (failW > 0.0) || (textLock > 0.01);
            float3 F0 = float3(0.0), F1 = float3(0.0);
            if (needOrig) {
                F0 = flYUV10ToRGB(y0 * 1023.0, prevUV.sample(s, uv).rg * 1023.0);
                F1 = flYUV10ToRGB(y1 * 1023.0, curUV.sample(s, uv).rg * 1023.0);
                rgb = mix(mix(F0, F1, smoothstep(0.35, 0.65, t)), rgb, conf);
            }
            if (search && searchOk > 0.0) {
                float2 w0 = uv - (t * bestFC) / wh;
                float2 w1 = uv + ((1.0 - t) * bestFC) / wh;
                float3 best = mix(flYUV10ToRGB(prevY.sample(s, w0).r * 1023.0, prevUV.sample(s, w0).rg * 1023.0),
                                  flYUV10ToRGB(curY.sample(s, w1).r * 1023.0, curUV.sample(s, w1).rg * 1023.0), t);
                rgb = mix(rgb, best, searchOk);
            }
            if (failW > 0.0) {
                rgb = mix(rgb, mix(F0, F1, smoothstep(0.35, 0.65, t)), failW);
            }
            float staticGate = max(smoothstep(0.005, 0.02, photoErr), smoothstep(0.6, 1.8, maxDev));
            float lockW = max(staticW * staticGate, textLock);
            if (lockW > 0.01) {
                rgb = mix(rgb, mix(F0, F1, smoothstep(0.35, 0.65, t)), lockW);
            }
            acc += rgb;
            // Y（BT.2020 有限范围）
            float yy = 0.2627 * rgb.r + 0.6780 * rgb.g + 0.0593 * rgb.b;
            float y10 = clamp(64.0 + 876.0 * yy, 64.0, 940.0);
            outY.write(float4(y10 / 1023.0, 0.0, 0.0, 1.0), p);
        }
    }
    float3 avg = acc / 4.0;
    float yy = 0.2627 * avg.r + 0.6780 * avg.g + 0.0593 * avg.b;
    float cb = -0.13963 * avg.r - 0.36037 * avg.g + 0.5 * avg.b;
    float cr = 0.5 * avg.r - 0.45979 * avg.g - 0.04021 * avg.b;
    float u10 = clamp(512.0 + 896.0 * cb, 64.0, 960.0);
    float v10 = clamp(512.0 + 896.0 * cr, 64.0, 960.0);
    outUV.write(float4(u10 / 1023.0, v10 / 1023.0, 0.0, 1.0), gid);
}
"""

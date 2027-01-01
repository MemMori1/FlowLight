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
                       uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    constexpr sampler sn(filter::nearest, address::clamp_to_edge);
    uint W = out.get_width(), H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 uv = (float2(gid) + 0.5) / float2(W, H);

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

    float2 uv0 = uv - (t * f) / float2(W, H);
    float2 uv1 = uv - ((1.0 - t) * b) / float2(W, H);

    float3 A = flYUVToRGB(prevY.sample(s, uv0).r, prevUV.sample(s, uv0).rg);
    float3 B = flYUVToRGB(curY.sample(s, uv1).r, curUV.sample(s, uv1).rg);
    float3 warped = 0.5 * (A + B);
    // 高置信时 fallback 权重≈0，跳过 F0/F1 四次采样（HDR 性能优化，2027-01-01）
    float3 rgb = warped;
    if (conf < 0.98) {
        float3 F0 = flYUVToRGB(prevY.sample(s, uv).r, prevUV.sample(s, uv).rg);
        float3 F1 = flYUVToRGB(curY.sample(s, uv).r, curUV.sample(s, uv).rg);
        rgb = mix(mix(F0, F1, t), warped, conf);
    }

    // v4：边界带 → 在邻域 3×3 个「低分辨率光流候选」里选一个，
    // 让 prev-warp 与 cur-warp 最自洽的那个（1/8 光流的边界值是混合出来的，
    // 但邻域里同时存在「物体流」和「背景流」两个真实候选，直接选对的就行）。
    // 触发条件：前后向不一致，或邻域光流不连续（边界带）—— 普通区域不做搜索，零额外代价。
    float fw = float(fwd.get_width()), fh = float(fwd.get_height());
    int2 base = int2(floor(uv * float2(fw, fh)));
    int2 offs[5] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    float2 cand[5];
    float maxDev = 0.0;
    for (int i = 0; i < 5; i++) {
        int2 cc = clamp(base + offs[i], int2(0), int2(int(fw) - 1, int(fh) - 1));
        float2 cuv = (float2(cc) + 0.5) / float2(fw, fh);
        float2 fc = fwd.sample(sn, cuv).xy * float2(scaleX, scaleY);
        float fcl = length(fc);
        if (fcl > maxFlow) fc *= maxFlow / fcl;
        cand[i] = fc;
        maxDev = max(maxDev, length(fc - f));
    }
    if (conf < 0.85 || maxDev > 1.5) {
        // 第一遍只比亮度，选出错最小的候选；颜色只对赢家算一次。
        // 触发阈值 2027-01-01 收紧（原 conf<0.999 几乎全屏触发，HDR 下是主要开销）
        float bestErr = 1e9;
        int bestIdx = 0;
        for (int i = 0; i < 5; i++) {
            float2 fc = cand[i];
            float2 u0 = uv - (t * fc) / float2(W, H);
            float2 u1 = uv + ((1.0 - t) * fc) / float2(W, H);
            float e = abs(prevY.sample(s, u0).r - curY.sample(s, u1).r);
            if (e < bestErr) { bestErr = e; bestIdx = i; }
        }
        float2 fc = cand[bestIdx];
        float2 u0 = uv - (t * fc) / float2(W, H);
        float2 u1 = uv + ((1.0 - t) * fc) / float2(W, H);
        float3 best = 0.5 * (flYUVToRGB(prevY.sample(s, u0).r, prevUV.sample(s, u0).rg) +
                             flYUVToRGB(curY.sample(s, u1).r, curUV.sample(s, u1).rg));
        float ok = 1.0 - clamp(bestErr / 0.08, 0.0, 1.0);
        rgb = mix(rgb, best, ok);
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
                            uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    constexpr sampler sn(filter::nearest, address::clamp_to_edge);
    uint W = outY.get_width(), H = outY.get_height();
    uint2 p0 = gid * 2;
    if (p0.x >= W || p0.y >= H) return;
    float2 wh = float2(W, H);
    float2 sc = float2(scaleX, scaleY);
    float2 uvC = (float2(p0) + 1.0) / wh;

    float2 f = fwd.sample(s, uvC).xy * sc;
    float2 b = bwd.sample(s, uvC).xy * sc;
    float fl = length(f); if (fl > maxFlow) f *= maxFlow / fl;
    float bl = length(b); if (bl > maxFlow) b *= maxFlow / bl;
    float c = length(f + b);
    float w = exp(-c / max(0.001, sigma));
    float conf = clamp((w - confMin) / max(0.0001, 1.0 - confMin), 0.0, 1.0);

    // v4（同 8-bit 路径）：光流不连续 / 前后向不一致的像素 → 邻域 5 个光流候选里
    // 选「prev-warp 与 cur-warp 亮度最一致」的那个。
    float fw = float(fwd.get_width()), fh = float(fwd.get_height());
    int2 base = int2(floor(uvC * float2(fw, fh)));
    int2 offs[5] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    float2 cand[5];
    float maxDev = 0.0;
    for (int i = 0; i < 5; i++) {
        int2 cc = clamp(base + offs[i], int2(0), int2(int(fw) - 1, int(fh) - 1));
        float2 cuv = (float2(cc) + 0.5) / float2(fw, fh);
        float2 fc = fwd.sample(sn, cuv).xy * sc;
        float fcl = length(fc);
        if (fcl > maxFlow) fc *= maxFlow / fcl;
        cand[i] = fc;
        maxDev = max(maxDev, length(fc - f));
    }
    bool search = (conf < 0.85 || maxDev > 1.5);
    // 候选选择按 2×2 组算一次（原逐像素重复 5 候选搜索，HDR 主要开销）
    float2 bestFC = f;
    float searchOk = 0.0;
    if (search) {
        float bestErr = 1e9;
        int bestIdx = 0;
        for (int k = 0; k < 5; k++) {
            float2 fc = cand[k];
            float2 w0 = uvC - (t * fc) / wh;
            float2 w1 = uvC + ((1.0 - t) * fc) / wh;
            float e = abs(prevY.sample(s, w0).r - curY.sample(s, w1).r);
            if (e < bestErr) { bestErr = e; bestIdx = k; }
        }
        bestFC = cand[bestIdx];
        searchOk = 1.0 - clamp(bestErr * 1023.0 / 20.0, 0.0, 1.0);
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
            float3 rgb = 0.5 * (A + B);
            if (conf < 0.98) {
                float3 F0 = flYUV10ToRGB(prevY.sample(s, uv).r * 1023.0, prevUV.sample(s, uv).rg * 1023.0);
                float3 F1 = flYUV10ToRGB(curY.sample(s, uv).r * 1023.0, curUV.sample(s, uv).rg * 1023.0);
                rgb = mix(mix(F0, F1, t), rgb, conf);
            }
            if (search && searchOk > 0.0) {
                float2 w0 = uv - (t * bestFC) / wh;
                float2 w1 = uv + ((1.0 - t) * bestFC) / wh;
                float3 best = 0.5 * (flYUV10ToRGB(prevY.sample(s, w0).r * 1023.0, prevUV.sample(s, w0).rg * 1023.0) +
                                     flYUV10ToRGB(curY.sample(s, w1).r * 1023.0, curUV.sample(s, w1).rg * 1023.0));
                rgb = mix(rgb, best, searchOk);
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

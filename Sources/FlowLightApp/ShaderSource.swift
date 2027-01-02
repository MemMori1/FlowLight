// 内嵌 MSL：NV12 (420v) → RGB。SwiftPM 不编译 .metal，运行时 makeLibrary(source:)。
let previewShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

// 裁剪：cropUV = (origin, size) 归一化，in.uv 映射进裁剪区；(0,0,1,1) = 不裁。
static inline float2 flCropUV(float2 uv, float4 cropUV) {
    return cropUV.xy + uv * cropUV.zw;
}

fragment float4 fmain(VOut in [[stage_in]],
                      texture2d<float> yTex [[texture(0)]],
                      texture2d<float> uvTex [[texture(1)]],
                      constant float4 &cropUV [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = flCropUV(in.uv, cropUV);
    float yv = yTex.sample(s, uv).r * 255.0;
    float2 c = uvTex.sample(s, uv).rg * 255.0 - 128.0;
    float yy = (yv - 16.0) / 219.0;
    float cb = c.x / 224.0;
    float cr = c.y / 224.0;
    float r = yy + 1.402 * cr;
    float g = yy - 0.344136 * cb - 0.714136 * cr;
    float b = yy + 1.772 * cb;
    return float4(r, g, b, 1.0);
}

// FR-09：P010（10-bit）→ BT.2020 有限范围 → RGB
fragment float4 fmain_p010(VOut in [[stage_in]],
                           texture2d<float> yTex [[texture(0)]],
                           texture2d<float> uvTex [[texture(1)]],
                           constant float4 &cropUV [[buffer(3)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = flCropUV(in.uv, cropUV);
    float y10 = yTex.sample(s, uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, uv).rg * 1023.0;
    float yy = clamp((y10 - 64.0) / 876.0, 0.0, 1.0);
    float cb = (c10.x - 512.0) / 896.0;
    float cr = (c10.y - 512.0) / 896.0;
    float r = yy + 1.4746 * cr;
    float g = yy - 0.16455 * cb - 0.57135 * cr;
    float b = yy + 1.8814 * cb;
    return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
}


// P1-2：P010 HDR(PQ) → SDR 色调映射（显示器不支持 EDR / 用户强制 SDR 时用）
static inline float3 flPQToNits(float3 n) {
    const float m1 = 0.1593017578125, m2 = 78.84375;
    const float c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    float3 N = pow(max(n, 0.0), 1.0 / m2);
    float3 L = pow(max(N - c1, 0.0) / max(c2 - c3 * N, 1e-6), 1.0 / m1);
    return L * 10000.0;
}

// 高光软肩：knee 以下原样，knee 以上渐近 peakRatio（= peakNits/whiteNits），不硬钳
static inline float3 flSoftShoulder(float3 x, float peakRatio) {
    float knee = max(1.0, peakRatio * 0.6);
    float3 over = max(x - knee, 0.0);
    float3 shoulder = knee + over / (1.0 + over / max(0.05, peakRatio - knee));
    return select(x, shoulder, x > knee);
}

fragment float4 fmain_p010_tonemap(VOut in [[stage_in]],
                                   texture2d<float> yTex [[texture(0)]],
                                   texture2d<float> uvTex [[texture(1)]],
                                   constant float &whiteNits [[buffer(0)]],
                                   constant float &exposure [[buffer(1)]],
                                   constant float &peakNits [[buffer(2)]],
                                   constant float4 &cropUV [[buffer(3)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = flCropUV(in.uv, cropUV);
    float y10 = yTex.sample(s, uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, uv).rg * 1023.0;
    float yy = clamp((y10 - 64.0) / 876.0, 0.0, 1.0);
    float cb = (c10.x - 512.0) / 896.0;
    float cr = (c10.y - 512.0) / 896.0;
    float3 n = clamp(float3(yy + 1.4746 * cr,
                            yy - 0.16455 * cb - 0.57135 * cr,
                            yy + 1.8814 * cb), 0.0, 1.0);
    float3 lin = flPQToNits(n) / max(1.0, whiteNits) * max(0.01, exposure);
    lin = flSoftShoulder(lin, max(1.05, peakNits / max(1.0, whiteNits)));
    // ACES 近似曲线（0→0，1→~0.8）
    float3 x = lin;
    float3 m = clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
    float3 o = pow(m, 1.0 / 2.2);
    return float4(o, 1.0);
}

fragment float4 fmain_bgra(VOut in [[stage_in]],
                           texture2d<float> tex [[texture(0)]],
                           constant float4 &cropUV [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 c = tex.sample(s, flCropUV(in.uv, cropUV));
    return float4(c.rgb, 1.0);
}

// HDR 线性路径：P010(PQ, BT.2020) → 线性 sRGB（extendedLinearSRGB，1.0 = 参考白 whiteNits）
// 输出到 rgba16Float 中间纹理，再走 MetalFX(linear) → rgba16Float drawable + EDR。
// 高光保留 >1.0，不钳制；仅钳下限防负值干扰超分。
fragment float4 fmain_p010_linear(VOut in [[stage_in]],
                                  texture2d<float> yTex [[texture(0)]],
                                  texture2d<float> uvTex [[texture(1)]],
                                  constant float &whiteNits [[buffer(0)]],
                                  constant float &exposure [[buffer(1)]],
                                  constant float &peakNits [[buffer(2)]],
                                  constant float4 &cropUV [[buffer(3)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = flCropUV(in.uv, cropUV);
    float y10 = yTex.sample(s, uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, uv).rg * 1023.0;
    float yy = clamp((y10 - 64.0) / 876.0, 0.0, 1.0);
    float cb = (c10.x - 512.0) / 896.0;
    float cr = (c10.y - 512.0) / 896.0;
    float3 pq = clamp(float3(yy + 1.4746 * cr,
                             yy - 0.16455 * cb - 0.57135 * cr,
                             yy + 1.8814 * cb), 0.0, 1.0);
    float3 nits = flPQToNits(pq);              // 线性 BT.2020（尼特）
    // 线性 BT.2020 → 线性 sRGB/BT.709 原色矩阵
    float3 lin709 = float3(
        dot(nits, float3( 1.6605, -0.5876, -0.0728)),
        dot(nits, float3(-0.1246,  1.1329, -0.0083)),
        dot(nits, float3(-0.0182, -0.1006,  1.1187)));
    float3 o = max(lin709, 0.0) / max(1.0, whiteNits) * max(0.01, exposure);
    o = flSoftShoulder(o, max(1.05, peakNits / max(1.0, whiteNits)));
    return float4(o, 1.0);
}

// 画质滤镜（呈现层单 pass，9 采样）：去噪（边缘保持双边）+ 亮度锐化 + Anime4K 风格动漫增强
// （线条压暗/收细、平坦色块净化、轻饱和）。params = (sharpen 0..2, anime 0..1, denoise 0..1, -)
// 只动亮度做锐化避免彩边；HDR 线性路径同样适用（值可 >1，只钳下限）。
static inline float flLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

fragment float4 fmain_filter(VOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             constant float4 &params [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 texel = 1.0 / float2(tex.get_width(), tex.get_height());
    float sharpen = params.x, anime = params.y, denoise = params.z;

    float3 c  = tex.sample(s, in.uv).rgb;
    float3 n  = tex.sample(s, in.uv + float2(0, -texel.y)).rgb;
    float3 so = tex.sample(s, in.uv + float2(0,  texel.y)).rgb;
    float3 w  = tex.sample(s, in.uv + float2(-texel.x, 0)).rgb;
    float3 e  = tex.sample(s, in.uv + float2( texel.x, 0)).rgb;
    float3 nw = tex.sample(s, in.uv + float2(-texel.x, -texel.y)).rgb;
    float3 ne = tex.sample(s, in.uv + float2( texel.x, -texel.y)).rgb;
    float3 sw = tex.sample(s, in.uv + float2(-texel.x,  texel.y)).rgb;
    float3 se = tex.sample(s, in.uv + float2( texel.x,  texel.y)).rgb;

    float lc = flLuma(c);
    float ln = flLuma(n), ls = flLuma(so), lw = flLuma(w), le = flLuma(e);
    float lnw = flLuma(nw), lne = flLuma(ne), lsw = flLuma(sw), lse = flLuma(se);
    float blurL = (ln + ls + lw + le) * 0.25;
    float3 blurC = (n + so + w + e) * 0.25;

    // 双边平滑（去噪 / 动漫平坦区净化共用）：亮度差越大权重越低，边缘不糊
    float sigma = 0.08 + 0.10 * denoise;
    float3 bSum = c; float wSum = 1.0;
    float3 nb[8] = {n, so, w, e, nw, ne, sw, se};
    float nl[8] = {ln, ls, lw, le, lnw, lne, lsw, lse};
    for (int i = 0; i < 8; i++) {
        float d = (nl[i] - lc) / sigma;
        float wt = exp(-d * d) * (i < 4 ? 1.0 : 0.6);
        bSum += nb[i] * wt; wSum += wt;
    }
    float3 smoothC = bSum / wSum;

    float3 outc = c;
    if (denoise > 0.001) outc = mix(outc, smoothC, denoise * 0.85);

    // Sobel 梯度（动漫线条检测）
    float gx = (lne + 2.0 * le + lse) - (lnw + 2.0 * lw + lsw);
    float gy = (lsw + 2.0 * ls + lse) - (lnw + 2.0 * ln + lne);
    float grad = length(float2(gx, gy));
    float edge = smoothstep(0.06, 0.45, grad);

    if (anime > 0.001) {
        // 平坦区净化：非边缘处向双边平滑靠拢，色块更干净（Anime4K restore 的观感）
        outc = mix(outc, smoothC, anime * 0.55 * (1.0 - edge));
        // 线条压暗收细：边缘上比周围暗的像素（线条本体）再压暗，亮侧轻提
        float darkSide = smoothstep(0.0, 0.12, blurL - lc);
        float brightSide = smoothstep(0.0, 0.12, lc - blurL);
        outc *= 1.0 - anime * edge * darkSide * 0.38;
        outc += anime * edge * brightSide * 0.05;
        // 轻饱和（动漫色彩更透）
        float l = flLuma(outc);
        outc = mix(float3(l), outc, 1.0 + anime * 0.14);
    }

    // 亮度锐化（通用 + 动漫额外一份），钳制光晕幅度防白边
    float amount = sharpen + anime * 0.9;
    if (amount > 0.001) {
        float detail = clamp(lc - blurL, -0.18, 0.18);
        outc += detail * amount;
    }
    return float4(max(outc, 0.0), 1.0);
}
"""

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

fragment float4 fmain(VOut in [[stage_in]],
                      texture2d<float> yTex [[texture(0)]],
                      texture2d<float> uvTex [[texture(1)]]) {
    constexpr sampler s(filter::linear);
    float yv = yTex.sample(s, in.uv).r * 255.0;
    float2 c = uvTex.sample(s, in.uv).rg * 255.0 - 128.0;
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
                           texture2d<float> uvTex [[texture(1)]]) {
    constexpr sampler s(filter::linear);
    float y10 = yTex.sample(s, in.uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, in.uv).rg * 1023.0;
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
                                   constant float &peakNits [[buffer(2)]]) {
    constexpr sampler s(filter::linear);
    float y10 = yTex.sample(s, in.uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, in.uv).rg * 1023.0;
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
                           texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear);
    float4 c = tex.sample(s, in.uv);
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
                                  constant float &peakNits [[buffer(2)]]) {
    constexpr sampler s(filter::linear);
    float y10 = yTex.sample(s, in.uv).r * 1023.0;
    float2 c10 = uvTex.sample(s, in.uv).rg * 1023.0;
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
"""

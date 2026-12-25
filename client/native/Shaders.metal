#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct StreamUniforms {
    float2 scale;       // Aspect-fit scale inside CAMetalLayer drawable
    float2 texSize;     // Video pixel dimensions
    int    fullRange;   // 1 = full range (0..1), 0 = video range (16..235)
    int    isHdrPq;     // 1 = BT.2020 PQ HDR10 -> Extended Linear Display P3 (EDR)
    int    sharpen;     // 1 = FidelityFX CAS-inspired contrast adaptive sharpening
    float  edrHeadroom; // Current macOS display maximumExtendedDynamicRangeColorComponentValue
};

// Fullscreen triangle (3 vertices, zero vertex buffer!)
vertex VertexOut geyser_vertex(uint vid [[vertex_id]],
                               constant StreamUniforms &u [[buffer(0)]]) {
    float2 pos[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    float2 uv[3] = {
        float2(0.0, 1.0),
        float2(2.0, 1.0),
        float2(0.0, -1.0)
    };
    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    // Map drawable UV to letterbox/pillarbox-safe aspect-correct video UV
    float2 centered = (uv[vid] - 0.5) / u.scale + 0.5;
    out.uv = centered;
    return out;
}

static inline float3 pq_to_linear(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 p = pow(clamp(pq, 0.0, 1.0), 1.0 / m2);
    float3 num = max(p - c1, 0.0);
    float3 den = max(c2 - c3 * p, 1e-6);
    // Reference 10000 nits / 100 nits SDR white = 100.0 linear EDR scale
    return pow(num / den, 1.0 / m1) * 100.0;
}

static inline float3 ycbcr_to_rgb(float y, float2 cbcr, int fullRange, int isHdrPq) {
    float yv = fullRange != 0 ? y : (y - 16.0 / 255.0) * (255.0 / 219.0);
    float2 uv = fullRange != 0 ? (cbcr - 0.5) : (cbcr - 128.0 / 255.0) * (255.0 / 224.0);

    if (isHdrPq != 0) {
        // BT.2020 NCL YCbCr -> R'G'B' (PQ)
        float r = yv + 1.4746 * uv.y;
        float g = yv - 0.16455 * uv.x - 0.57135 * uv.y;
        float b = yv + 1.8814 * uv.x;
        float3 lin2020 = pq_to_linear(float3(r, g, b));
        // Convert BT.2020 linear -> Display P3 linear
        float3x3 m2020ToP3 = float3x3(
            float3( 1.343578, -0.282180, -0.061399),
            float3(-0.065297,  1.075788, -0.010490),
            float3( 0.002822, -0.019598,  1.016777)
        );
        return max(m2020ToP3 * lin2020, 0.0);
    } else {
        // BT.709 YCbCr -> sRGB/Display P3
        float r = yv + 1.5748 * uv.y;
        float g = yv - 0.187324 * uv.x - 0.468124 * uv.y;
        float b = yv + 1.8556 * uv.x;
        return clamp(float3(r, g, b), 0.0, 1.0);
    }
}

static inline float2 cfl_bilateral_chroma(texture2d<float> texY,
                                          texture2d<float> texUV,
                                          sampler lin,
                                          float2 uv,
                                          float yCenter,
                                          float2 px) {
    // CfL_Prediction_Lite + Joint Bilateral Edge-Preserving Chroma Reconstruction:
    // Samples the 4:2:0 chroma neighborhood (2px step) alongside co-located luma averages,
    // weights by bilateral luma similarity (blocks color bleed across 1px glyph/UI edges),
    // solves local AV1-style Chroma-from-Luma OLS slope alpha = cov(Y, C) / (var(Y) + eps),
    // and clamps to local [cMin, cMax] so colored 1px text never rings or halos.
    float2 cpx = px * 2.0;
    float2 pN = uv + float2(0.0, -cpx.y);
    float2 pS = uv + float2(0.0,  cpx.y);
    float2 pW = uv + float2(-cpx.x, 0.0);
    float2 pE = uv + float2( cpx.x, 0.0);

    float y0 = yCenter;
    float y1 = texY.sample(lin, pN).r;
    float y2 = texY.sample(lin, pS).r;
    float y3 = texY.sample(lin, pW).r;
    float y4 = texY.sample(lin, pE).r;

    float2 c0 = texUV.sample(lin, uv).rg;
    float2 c1 = texUV.sample(lin, pN).rg;
    float2 c2 = texUV.sample(lin, pS).rg;
    float2 c3 = texUV.sample(lin, pW).rg;
    float2 c4 = texUV.sample(lin, pE).rg;

    float w0 = 1.5;
    float w1 = 1.0 / (abs(y1 - yCenter) * 20.0 + 0.15);
    float w2 = 1.0 / (abs(y2 - yCenter) * 20.0 + 0.15);
    float w3 = 1.0 / (abs(y3 - yCenter) * 20.0 + 0.15);
    float w4 = 1.0 / (abs(y4 - yCenter) * 20.0 + 0.15);
    float invW = 1.0 / (w0 + w1 + w2 + w3 + w4);

    float meanY = (w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3 + w4 * y4) * invW;
    float2 meanC = (w0 * c0 + w1 * c1 + w2 * c2 + w3 * c3 + w4 * c4) * invW;

    float dy0 = y0 - meanY;
    float dy1 = y1 - meanY;
    float dy2 = y2 - meanY;
    float dy3 = y3 - meanY;
    float dy4 = y4 - meanY;

    float varY = (w0 * dy0 * dy0 + w1 * dy1 * dy1 + w2 * dy2 * dy2 + w3 * dy3 * dy3 + w4 * dy4 * dy4) * invW;
    float2 covC = (w0 * dy0 * (c0 - meanC) +
                   w1 * dy1 * (c1 - meanC) +
                   w2 * dy2 * (c2 - meanC) +
                   w3 * dy3 * (c3 - meanC) +
                   w4 * dy4 * (c4 - meanC)) * invW;

    float2 alpha = clamp(covC / (varY + 0.0012), float2(-1.5), float2(1.5));
    float2 cPred = meanC + alpha * (yCenter - meanY);
    float2 cMin = min(c0, min(min(c1, c2), min(c3, c4)));
    float2 cMax = max(c0, max(max(c1, c2), max(c3, c4)));
    return clamp(cPred, cMin, cMax);
}

fragment float4 geyser_fragment(VertexOut in [[stage_in]],
                                texture2d<float> texY [[texture(0)]],
                                texture2d<float> texUV [[texture(1)]],
                                constant StreamUniforms &u [[buffer(0)]]) {
    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 px = 1.0 / max(u.texSize, float2(1.0));
    float y = texY.sample(lin, in.uv).r;
    float2 cbcr = (u.sharpen != 0)
        ? cfl_bilateral_chroma(texY, texUV, lin, in.uv, y, px)
        : texUV.sample(lin, in.uv).rg;

    if (u.sharpen != 0 && u.isHdrPq == 0) {
        // Fast luma-only Contrast Adaptive Sharpening (zero chroma ringing on 1px colored UI fonts!)
        float yN = texY.sample(lin, in.uv + float2(0.0, -px.y)).r;
        float yS = texY.sample(lin, in.uv + float2(0.0,  px.y)).r;
        float yW = texY.sample(lin, in.uv + float2(-px.x, 0.0)).r;
        float yE = texY.sample(lin, in.uv + float2( px.x, 0.0)).r;
        float mn = min(y, min(min(yN, yS), min(yW, yE)));
        float mx = max(y, max(max(yN, yS), max(yW, yE)));
        float amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0));
        float weight = amp * (-0.14);
        y = clamp((y + (yN + yS + yW + yE) * weight) / (1.0 + 4.0 * weight), 0.0, 1.0);
    }

    float3 c = ycbcr_to_rgb(y, cbcr, u.fullRange, u.isHdrPq);
    return float4(c, 1.0);
}

fragment float4 geyser_blit_fragment(VertexOut in [[stage_in]],
                                     texture2d<float> texSrc [[texture(0)]]) {
    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    return texSrc.sample(lin, in.uv);
}

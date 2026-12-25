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

static inline float3 sample_video(texture2d<float> texY,
                                  texture2d<float> texUV,
                                  sampler s,
                                  float2 uv,
                                  constant StreamUniforms &u) {
    float y = texY.sample(s, uv).r;
    float2 cbcr;
    if (u.sharpen != 0) {
        // Luma-Guided Chroma Reconstruction (Chung et al., IEEE TIP 2017):
        // Uses full-res luma edges to snap 4:2:0 chroma to sharp glyph/UI boundaries.
        float2 px = 1.0 / max(u.texSize, float2(1.0));
        float yN = texY.sample(s, uv + float2(0.0, -px.y)).r;
        float yS = texY.sample(s, uv + float2(0.0,  px.y)).r;
        float yW = texY.sample(s, uv + float2(-px.x, 0.0)).r;
        float yE = texY.sample(s, uv + float2( px.x, 0.0)).r;
        float wC = 1.25;
        float wN = 1.0 / (abs(yN - y) * 18.0 + 0.35);
        float wS = 1.0 / (abs(yS - y) * 18.0 + 0.35);
        float wW = 1.0 / (abs(yW - y) * 18.0 + 0.35);
        float wE = 1.0 / (abs(yE - y) * 18.0 + 0.35);
        float2 cC = texUV.sample(s, uv).rg;
        float2 cN = texUV.sample(s, uv + float2(0.0, -px.y)).rg;
        float2 cS = texUV.sample(s, uv + float2(0.0,  px.y)).rg;
        float2 cW = texUV.sample(s, uv + float2(-px.x, 0.0)).rg;
        float2 cE = texUV.sample(s, uv + float2( px.x, 0.0)).rg;
        cbcr = (cC * wC + cN * wN + cS * wS + cW * wW + cE * wE) / (wC + wN + wS + wW + wE);
    } else {
        cbcr = texUV.sample(s, uv).rg;
    }
    return ycbcr_to_rgb(y, cbcr, u.fullRange, u.isHdrPq);
}

fragment float4 geyser_fragment(VertexOut in [[stage_in]],
                                texture2d<float> texY [[texture(0)]],
                                texture2d<float> texUV [[texture(1)]],
                                constant StreamUniforms &u [[buffer(0)]]) {
    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float3 c = sample_video(texY, texUV, lin, in.uv, u);

    if (u.sharpen != 0 && u.isHdrPq == 0) {
        // Fast 5-tap Contrast Adaptive Sharpening (CAS-inspired) for razor-sharp Retina text/HUDs
        float2 px = 1.0 / max(u.texSize, float2(1.0));
        float3 n = sample_video(texY, texUV, lin, in.uv + float2(0.0, -px.y), u);
        float3 s = sample_video(texY, texUV, lin, in.uv + float2(0.0,  px.y), u);
        float3 w = sample_video(texY, texUV, lin, in.uv + float2(-px.x, 0.0), u);
        float3 e = sample_video(texY, texUV, lin, in.uv + float2( px.x, 0.0), u);

        float3 mn = min(c, min(min(n, s), min(w, e)));
        float3 mx = max(c, max(max(n, s), max(w, e)));
        float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0);
        amp = sqrt(amp);
        float3 weight = amp * (-0.18);
        c = clamp((c + (n + s + w + e) * weight) / (1.0 + 4.0 * weight), 0.0, 1.0);
    }

    return float4(c, 1.0);
}

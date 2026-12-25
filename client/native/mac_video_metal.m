// Native Apple Silicon VideoToolbox Hardware Decoder (H.264 / HEVC / HEVC 10-bit HDR)
// + Zero-Copy CVMetalTextureCache -> CAMetalLayer 120Hz ProMotion Renderer.
//
// Key fixes over Valve's Steam streaming_client:
//   1. Real Mach THREAD_TIME_CONSTRAINT_POLICY + USER_INTERACTIVE QoS (no priority range 15 warning!)
//   2. Zero-copy IOSurface CVPixelBuffer -> CVMetalTextureCache -> custom Display P3 / EDR Metal shader
//   3. FidelityFX CAS sharpening toggle for razor-sharp Retina text
//   4. Wi-Fi WMM Video AC_VI hardware priority (SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI) + 4MB UDP buffers

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/thread_policy.h>
#import <os/workgroup.h>
#import <pthread.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <spawn.h>
#import <sys/wait.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"
#include "telemetry_internal.h"

// Embedded MSL source fallback so both `blood run` and bundled `Geyser.app` have instant Metal shaders!
static NSString *const kEmbeddedMetalSource = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VertexOut { float4 position [[position]]; float2 uv; };\n"
"struct StreamUniforms {\n"
"    float2 scale; float2 texSize; int fullRange; int isHdrPq; int sharpen; float edrHeadroom;\n"
"};\n"
"vertex VertexOut geyser_vertex(uint vid [[vertex_id]], constant StreamUniforms &u [[buffer(0)]]) {\n"
"    float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
"    float2 uv[3]  = { float2(0.0, 1.0),   float2(2.0, 1.0),  float2(0.0, -1.0) };\n"
"    VertexOut o; o.position = float4(pos[vid], 0.0, 1.0);\n"
"    o.uv = (uv[vid] - 0.5) / u.scale + 0.5;\n"
"    return o;\n"
"}\n"
"static inline float3 pq_to_linear(float3 pq) {\n"
"    float3 p = pow(clamp(pq, 0.0, 1.0), 1.0 / 78.84375);\n"
"    float3 num = max(p - 0.8359375, 0.0);\n"
"    float3 den = max(18.8515625 - 18.6875 * p, 1e-6);\n"
"    return pow(num / den, 1.0 / 0.1593017578125) * 100.0;\n"
"}\n"
"static inline float3 yuv_to_rgb(float y, float2 cbcr, int fullRange, int isHdrPq) {\n"
"    float yv = fullRange != 0 ? y : (y - 16.0/255.0) * (255.0/219.0);\n"
"    float2 uv = fullRange != 0 ? (cbcr - 0.5) : (cbcr - 128.0/255.0) * (255.0/224.0);\n"
"    if (isHdrPq != 0) {\n"
"        float3 lin = pq_to_linear(float3(yv + 1.4746*uv.y, yv - 0.16455*uv.x - 0.57135*uv.y, yv + 1.8814*uv.x));\n"
"        float3x3 m = float3x3(float3(1.343578,-0.282180,-0.061399), float3(-0.065297,1.075788,-0.010490), float3(0.002822,-0.019598,1.016777));\n"
"        return max(m * lin, 0.0);\n"
"    }\n"
"    return clamp(float3(yv + 1.5748*uv.y, yv - 0.187324*uv.x - 0.468124*uv.y, yv + 1.8556*uv.x), 0.0, 1.0);\n"
"}\n"
"static inline float2 cfl_bilateral_chroma(texture2d<float> tY, texture2d<float> tUV, sampler lin, float2 uv, float yC, float2 px) {\n"
"    float2 cpx = px * 2.0;\n"
"    float2 pN = uv + float2(0.0, -cpx.y), pS = uv + float2(0.0, cpx.y);\n"
"    float2 pW = uv + float2(-cpx.x, 0.0), pE = uv + float2(cpx.x, 0.0);\n"
"    float y0 = yC, y1 = tY.sample(lin, pN).r, y2 = tY.sample(lin, pS).r, y3 = tY.sample(lin, pW).r, y4 = tY.sample(lin, pE).r;\n"
"    float2 c0 = tUV.sample(lin, uv).rg, c1 = tUV.sample(lin, pN).rg, c2 = tUV.sample(lin, pS).rg, c3 = tUV.sample(lin, pW).rg, c4 = tUV.sample(lin, pE).rg;\n"
"    float w0 = 1.5;\n"
"    float w1 = 1.0 / (abs(y1 - yC) * 20.0 + 0.15);\n"
"    float w2 = 1.0 / (abs(y2 - yC) * 20.0 + 0.15);\n"
"    float w3 = 1.0 / (abs(y3 - yC) * 20.0 + 0.15);\n"
"    float w4 = 1.0 / (abs(y4 - yC) * 20.0 + 0.15);\n"
"    float invW = 1.0 / (w0 + w1 + w2 + w3 + w4);\n"
"    float meanY = (w0*y0 + w1*y1 + w2*y2 + w3*y3 + w4*y4) * invW;\n"
"    float2 meanC = (w0*c0 + w1*c1 + w2*c2 + w3*c3 + w4*c4) * invW;\n"
"    float dy0 = y0 - meanY, dy1 = y1 - meanY, dy2 = y2 - meanY, dy3 = y3 - meanY, dy4 = y4 - meanY;\n"
"    float varY = (w0*dy0*dy0 + w1*dy1*dy1 + w2*dy2*dy2 + w3*dy3*dy3 + w4*dy4*dy4) * invW;\n"
"    float2 covC = (w0*dy0*(c0 - meanC) + w1*dy1*(c1 - meanC) + w2*dy2*(c2 - meanC) + w3*dy3*(c3 - meanC) + w4*dy4*(c4 - meanC)) * invW;\n"
"    float2 alpha = clamp(covC / (varY + 0.0012), float2(-1.5), float2(1.5));\n"
"    float2 cMin = min(c0, min(min(c1, c2), min(c3, c4)));\n"
"    float2 cMax = max(c0, max(max(c1, c2), max(c3, c4)));\n"
"    return clamp(meanC + alpha * (yC - meanY), cMin, cMax);\n"
"}\n"
"fragment float4 geyser_fragment(VertexOut in [[stage_in]], texture2d<float> tY [[texture(0)]], texture2d<float> tUV [[texture(1)]], constant StreamUniforms &u [[buffer(0)]]) {\n"
"    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) return float4(0.0, 0.0, 0.0, 1.0);\n"
"    constexpr sampler lin(address::clamp_to_edge, filter::linear);\n"
"    float2 px = 1.0 / max(u.texSize, float2(1.0));\n"
"    float y = tY.sample(lin, in.uv).r;\n"
"    float2 cbcr = (u.sharpen != 0) ? cfl_bilateral_chroma(tY, tUV, lin, in.uv, y, px) : tUV.sample(lin, in.uv).rg;\n"
"    if (u.sharpen != 0 && u.isHdrPq == 0) {\n"
"        float yN = tY.sample(lin, in.uv + float2(0.0, -px.y)).r;\n"
"        float yS = tY.sample(lin, in.uv + float2(0.0,  px.y)).r;\n"
"        float yW = tY.sample(lin, in.uv + float2(-px.x, 0.0)).r;\n"
"        float yE = tY.sample(lin, in.uv + float2( px.x, 0.0)).r;\n"
"        float mn = min(y, min(min(yN, yS), min(yW, yE)));\n"
"        float mx = max(y, max(max(yN, yS), max(yW, yE)));\n"
"        float amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0));\n"
"        float wt = amp * (-0.14);\n"
"        y = clamp((y + (yN + yS + yW + yE) * wt) / (1.0 + 4.0 * wt), 0.0, 1.0);\n"
"    }\n"
"    return float4(yuv_to_rgb(y, cbcr, u.fullRange, u.isHdrPq), 1.0);\n"
"}\n";

typedef struct {
    float scale[2];
    float texSize[2];
    int32_t fullRange;
    int32_t isHdrPq;
    int32_t sharpen;
    float edrHeadroom;
} StreamUniforms;

static mach_timebase_info_data_t g_cli_tb;

static uint64_t cli_now_us(void) {
    if (g_cli_tb.denom == 0) mach_timebase_info(&g_cli_tb);
    return (mach_absolute_time() * g_cli_tb.numer) / (g_cli_tb.denom * 1000ULL);
}

// Metal renderer globals (attached dynamically when stream window opens!)
static id<MTLDevice> g_mtl_device = nil;
static id<MTLCommandQueue> g_mtl_queue = nil;
static id<MTLRenderPipelineState> g_pipeline_sdr = nil;
static id<MTLRenderPipelineState> g_pipeline_hdr = nil;
static CVMetalTextureCacheRef g_tex_cache = NULL;
static CAMetalLayer *__weak g_metal_layer = nil;
static NSLock *g_metal_lock = nil;
static CVPixelBufferRef g_pending_pb = NULL;
static _Atomic int32_t g_pending_dirty = 0;

// Apple Silicon AI Upscaling (MetalFX Spatial Scaler)
static _Atomic int32_t g_ai_upscale = 1;
static id<MTLFXSpatialScaler> g_fx_scaler = nil;
static id<MTLTexture> g_fx_src_tex = nil;
static id<MTLTexture> g_fx_dst_tex = nil;
static NSUInteger g_fx_in_w = 0, g_fx_in_h = 0, g_fx_out_w = 0, g_fx_out_h = 0;
static MTLPixelFormat g_fx_fmt = MTLPixelFormatInvalid;

// Apple Silicon ANE Low-Latency Frame Generation (VTLowLatencyFrameInterpolation, macOS 26+)
// Defaults OFF (opt-in via Opt+Cmd+I for <=60fps streams); auto-disables after 3 consecutive errors.
static _Atomic int32_t g_ai_framegen = 0;
static _Atomic uint32_t g_fg_consec_errors = 0;
static _Atomic int32_t g_window_occluded = 0;
static _Atomic int32_t g_need_idr_after_unhide = 0;
static _Atomic uint64_t g_fg_gen = 0;
static dispatch_queue_t g_fg_queue = nil;
static id g_fg_proc = nil;
static CVPixelBufferPoolRef g_fg_pool = NULL;
static uint32_t g_fg_w = 0, g_fg_h = 0;
static int32_t g_fg_starting = 0;
static int32_t g_fg_ready = 0;
static CVPixelBufferRef g_fg_prev_pb = NULL;
static uint64_t g_fg_prev_pts = 0;

// Lock-free video / Metal / MetalFX / ANE observability counters
static _Atomic uint64_t g_stat_present_count = 0;
static _Atomic uint64_t g_stat_present_skips = 0;
static _Atomic uint64_t g_stat_decode_errors = 0;
static _Atomic uint32_t g_stat_decode_us_last = 0;
static _Atomic uint32_t g_stat_decode_us_max = 0;
static _Atomic uint32_t g_stat_metal_gpu_us = 0;
static _Atomic int32_t  g_stat_metalfx_active = 0;
static _Atomic uint64_t g_stat_ane_interp = 0;
static _Atomic uint64_t g_stat_ane_bypass = 0;
static _Atomic uint64_t g_stat_ane_errors = 0;
static _Atomic uint32_t g_stat_ane_us_last = 0;

void geyser_cli_video_get_stats(GeyserVideoStats *out) {
    if (!out) return;
    out->present_count = atomic_load_explicit(&g_stat_present_count, memory_order_relaxed);
    out->present_skips = atomic_load_explicit(&g_stat_present_skips, memory_order_relaxed);
    out->decode_errors = atomic_load_explicit(&g_stat_decode_errors, memory_order_relaxed);
    out->decode_us_last = atomic_load_explicit(&g_stat_decode_us_last, memory_order_relaxed);
    out->decode_us_max = atomic_load_explicit(&g_stat_decode_us_max, memory_order_relaxed);
    out->metal_gpu_us_last = atomic_load_explicit(&g_stat_metal_gpu_us, memory_order_relaxed);
    out->metalfx_active = atomic_load_explicit(&g_stat_metalfx_active, memory_order_relaxed);
    out->ane_fg_ready = g_fg_ready;
    out->ane_fg_interpolated = atomic_load_explicit(&g_stat_ane_interp, memory_order_relaxed);
    out->ane_fg_bypassed = atomic_load_explicit(&g_stat_ane_bypass, memory_order_relaxed);
    out->ane_fg_errors = atomic_load_explicit(&g_stat_ane_errors, memory_order_relaxed);
    out->ane_fg_us_last = atomic_load_explicit(&g_stat_ane_us_last, memory_order_relaxed);
}

void geyser_cli_ai_set_upscale(int32_t enabled) {
    atomic_store(&g_ai_upscale, enabled ? 1 : 0);
}
int32_t geyser_cli_ai_get_upscale(void) {
    return atomic_load(&g_ai_upscale);
}
void geyser_cli_ai_set_framegen(int32_t enabled) {
    atomic_store(&g_fg_consec_errors, 0);
    atomic_store(&g_ai_framegen, enabled ? 1 : 0);
}
int32_t geyser_cli_ai_get_framegen(void) {
    return atomic_load(&g_ai_framegen);
}
void geyser_cli_video_set_occluded(int32_t occluded) {
    int32_t prev = atomic_exchange(&g_window_occluded, occluded ? 1 : 0);
    if (prev && !occluded) {
        // Force immediate redraw of retained IOSurface AND request instant fresh IDR from host
        // so skipped P-frames while hidden never corrupt the reference chain!
        atomic_store(&g_pending_dirty, 1);
        atomic_store(&g_need_idr_after_unhide, 1);
    }
}

static void ai_reset_metalfx_locked(void) {
    g_fx_scaler = nil;
    g_fx_src_tex = nil;
    g_fx_dst_tex = nil;
    g_fx_in_w = g_fx_in_h = g_fx_out_w = g_fx_out_h = 0;
    g_fx_fmt = MTLPixelFormatInvalid;
}

static BOOL ai_ensure_metalfx_locked(NSUInteger inW, NSUInteger inH,
                                     NSUInteger outW, NSUInteger outH,
                                     MTLPixelFormat fmt, BOOL isHdr) {
    if (!g_mtl_device) return NO;
    if (@available(macOS 13.0, *)) {
        if (![MTLFXSpatialScalerDescriptor supportsDevice:g_mtl_device]) return NO;
        if (g_fx_scaler && g_fx_in_w == inW && g_fx_in_h == inH &&
            g_fx_out_w == outW && g_fx_out_h == outH && g_fx_fmt == fmt) {
            return YES;
        }
        ai_reset_metalfx_locked();
        MTLFXSpatialScalerDescriptor *desc = [[MTLFXSpatialScalerDescriptor alloc] init];
        desc.colorTextureFormat = fmt;
        desc.outputTextureFormat = fmt;
        desc.inputWidth = inW;
        desc.inputHeight = inH;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorProcessingMode = isHdr
            ? MTLFXSpatialScalerColorProcessingModeHDR
            : MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:g_mtl_device];
        if (!scaler) return NO;

        MTLTextureDescriptor *srcD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                        width:inW
                                                                                       height:inH
                                                                                    mipmapped:NO];
        srcD.storageMode = MTLStorageModePrivate;
        srcD.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | scaler.colorTextureUsage;

        MTLTextureDescriptor *dstD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                        width:outW
                                                                                       height:outH
                                                                                    mipmapped:NO];
        dstD.storageMode = MTLStorageModePrivate;
        dstD.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | scaler.outputTextureUsage;

        id<MTLTexture> sTex = [g_mtl_device newTextureWithDescriptor:srcD];
        id<MTLTexture> dTex = [g_mtl_device newTextureWithDescriptor:dstD];
        if (!sTex || !dTex) return NO;

        g_fx_scaler = scaler;
        g_fx_src_tex = sTex;
        g_fx_dst_tex = dTex;
        g_fx_in_w = inW;
        g_fx_in_h = inH;
        g_fx_out_w = outW;
        g_fx_out_h = outH;
        g_fx_fmt = fmt;
        return YES;
    }
    return NO;
}

API_AVAILABLE(macos(14.0))
@interface GeyserMetalDisplayLinkDelegate : NSObject <CAMetalDisplayLinkDelegate>
@end

static id g_display_link = nil;
static id g_display_link_delegate = nil;

static void render_pb_to_drawable_locked(CVPixelBufferRef pb, CAMetalLayer *layer, id<CAMetalDrawable> drawable);

@implementation GeyserMetalDisplayLinkDelegate
- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update API_AVAILABLE(macos(14.0)) {
    (void)link;
    if (atomic_load_explicit(&g_window_occluded, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&g_stat_present_skips, 1, memory_order_relaxed);
        return;
    }
    if (!atomic_exchange(&g_pending_dirty, 0)) {
        atomic_fetch_add_explicit(&g_stat_present_skips, 1, memory_order_relaxed);
        return;
    }
    if (!g_metal_lock) return;
    [g_metal_lock lock];
    CVPixelBufferRef pb = g_pending_pb;
    if (pb) CVPixelBufferRetain(pb);
    CAMetalLayer *layer = g_metal_layer;
    if (pb && layer && update.drawable) {
        render_pb_to_drawable_locked(pb, layer, update.drawable);
    }
    [g_metal_lock unlock];
    if (pb) CVPixelBufferRelease(pb);
}
@end

// VideoToolbox decoder globals
static VTDecompressionSessionRef g_vt_dec = NULL;
static CMVideoFormatDescriptionRef g_fmt_desc = NULL;
static uint32_t g_dec_codec = 2; // 1=H264, 2=HEVC, 3=HEVC HDR10
static _Atomic int32_t g_dec_hdr = 0;
static _Atomic int32_t g_dec_sharpen = 1;
static _Atomic int32_t g_dec_full_range = 0;
static _Atomic uint64_t g_decoded_frames = 0;
static _Atomic uint32_t g_present_w = 0;
static _Atomic uint32_t g_present_h = 0;
static uint32_t g_last_w = 0;
static uint32_t g_last_h = 0;

void geyser_cli_metal_get_video_size(uint32_t *out_w, uint32_t *out_h) {
    if (out_w) *out_w = atomic_load(&g_present_w);
    if (out_h) *out_h = atomic_load(&g_present_h);
}

// Cached Annex-B parameter sets (VPS/SPS/PPS)
static NSData *g_vps = nil;
static NSData *g_sps = nil;
static NSData *g_pps = nil;

// Attach CAMetalLayer from mac_app_ui.m
void geyser_cli_metal_attach_layer(void *layer_ptr, int32_t hdr_enabled) {
    if (!g_metal_lock) g_metal_lock = [[NSLock alloc] init];
    [g_metal_lock lock];
    CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_ptr;
    if (layer) {
        if (!g_mtl_device) {
            g_mtl_device = MTLCreateSystemDefaultDevice();
            g_mtl_queue = [g_mtl_device newCommandQueue];
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, g_mtl_device, NULL, &g_tex_cache);

            NSError *err = nil;
            id<MTLLibrary> lib = [g_mtl_device newDefaultLibrary];
            if (!lib || ![lib newFunctionWithName:@"geyser_fragment"]) {
                lib = [g_mtl_device newLibraryWithSource:kEmbeddedMetalSource options:nil error:&err];
            }
            if (lib) {
                id<MTLFunction> vf = [lib newFunctionWithName:@"geyser_vertex"];
                id<MTLFunction> ff = [lib newFunctionWithName:@"geyser_fragment"];

                MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
                desc.vertexFunction = vf;
                desc.fragmentFunction = ff;
                desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                g_pipeline_sdr = [g_mtl_device newRenderPipelineStateWithDescriptor:desc error:&err];

                desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
                g_pipeline_hdr = [g_mtl_device newRenderPipelineStateWithDescriptor:desc error:&err];
            }
        }
        layer.device = g_mtl_device;
        layer.opaque = YES;             // Unlocks Apple Silicon Quartz Direct-to-Display scanout!
        layer.framebufferOnly = YES;    // Required for Direct-to-Display hardware bypass
        layer.maximumDrawableCount = 2; // Double-buffered to eliminate multi-frame VSync input lag
        layer.presentsWithTransaction = NO;
        layer.displaySyncEnabled = NO;  // WindowServer composites tear-free without stalling nextDrawable!
        if (hdr_enabled) {
            layer.pixelFormat = MTLPixelFormatRGBA16Float;
            layer.wantsExtendedDynamicRangeContent = YES;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
            if (cs) { layer.colorspace = cs; CGColorSpaceRelease(cs); }
        } else {
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            layer.wantsExtendedDynamicRangeContent = NO;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
            if (cs) { layer.colorspace = cs; CGColorSpaceRelease(cs); }
        }
        g_metal_layer = layer;
        if (@available(macOS 14.0, *)) {
            if (g_display_link) {
                [(CAMetalDisplayLink *)g_display_link invalidate];
                g_display_link = nil;
            }
            GeyserMetalDisplayLinkDelegate *del = [[GeyserMetalDisplayLinkDelegate alloc] init];
            CAMetalDisplayLink *dl = [[CAMetalDisplayLink alloc] initWithMetalLayer:layer];
            dl.delegate = del;
            dl.preferredFrameLatency = 1.0f;
            dl.preferredFrameRateRange = CAFrameRateRangeMake(10.0f, 120.0f, 120.0f);
            [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            g_display_link_delegate = del;
            g_display_link = dl;
        }
    } else {
        if (@available(macOS 14.0, *)) {
            if (g_display_link) {
                [(CAMetalDisplayLink *)g_display_link invalidate];
                g_display_link = nil;
                g_display_link_delegate = nil;
            }
        }
        if (g_pending_pb) {
            CVPixelBufferRelease(g_pending_pb);
            g_pending_pb = NULL;
        }
        ai_reset_metalfx_locked();
        atomic_store(&g_pending_dirty, 0);
        g_metal_layer = nil;
    }
    [g_metal_lock unlock];
}

static void render_pb_to_drawable_locked(CVPixelBufferRef pb, CAMetalLayer *layer, id<CAMetalDrawable> drawable) {
    id<MTLCommandQueue> queue = g_mtl_queue;
    CVMetalTextureCacheRef cache = g_tex_cache;
    if (!pb || !layer || !drawable || !queue || !cache) return;

    size_t vw = CVPixelBufferGetWidth(pb);
    size_t vh = CVPixelBufferGetHeight(pb);
    atomic_store(&g_present_w, (uint32_t)vw);
    atomic_store(&g_present_h, (uint32_t)vh);
    OSType pixfmt = CVPixelBufferGetPixelFormatType(pb);
    BOOL is10bit = (pixfmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                    pixfmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
    BOOL isFull = (pixfmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                   pixfmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);

    MTLPixelFormat fmtY = is10bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    MTLPixelFormat fmtUV = is10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    CVMetalTextureRef cvY = NULL;
    CVMetalTextureRef cvUV = NULL;
    CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, cache, pb, NULL, fmtY,
        CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &cvY);
    CVReturn r2 = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, cache, pb, NULL, fmtUV,
        CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &cvUV);

    if (r1 == kCVReturnSuccess && r2 == kCVReturnSuccess && cvY && cvUV) {
        @autoreleasepool {
            id<MTLTexture> texY = CVMetalTextureGetTexture(cvY);
            id<MTLTexture> texUV = CVMetalTextureGetTexture(cvUV);

            CGSize dsz = layer.drawableSize;
            float dw = (float)(dsz.width > 0 ? dsz.width : vw);
            float dh = (float)(dsz.height > 0 ? dsz.height : vh);
            float vidAspect = (float)vw / (float)(vh > 0 ? vh : 1);
            float dstAspect = dw / (dh > 0 ? dh : 1.0f);

            StreamUniforms u;
            if (vidAspect > dstAspect) {
                u.scale[0] = 1.0f;
                u.scale[1] = dstAspect / vidAspect;
            } else {
                u.scale[0] = vidAspect / dstAspect;
                u.scale[1] = 1.0f;
            }
            u.texSize[0] = (float)vw;
            u.texSize[1] = (float)vh;
            u.fullRange = (isFull || atomic_load(&g_dec_full_range) != 0) ? 1 : 0;
            u.isHdrPq = (atomic_load(&g_dec_hdr) && is10bit) ? 1 : 0;
            u.sharpen = atomic_load(&g_dec_sharpen);
            u.edrHeadroom = 2.0f;

            id<MTLCommandBuffer> cmd = [queue commandBuffer];
            id<MTLRenderPipelineState> pso = (layer.pixelFormat == MTLPixelFormatRGBA16Float) ? g_pipeline_hdr : g_pipeline_sdr;

            // Compute exact aspect-fit destination box inside the Retina drawable
            NSUInteger dstW = (NSUInteger)llroundf(dw * u.scale[0]);
            NSUInteger dstH = (NSUInteger)llroundf(dh * u.scale[1]);
            if (dstW > (NSUInteger)dw) dstW = (NSUInteger)dw;
            if (dstH > (NSUInteger)dh) dstH = (NSUInteger)dh;

            // Only engage MetalFX Spatial Scaler when upscaling meaningfully (>15% larger than stream)
            // to avoid burning 4-5ms GPU time on near-1:1 frames.
            BOOL useMetalFX = (atomic_load(&g_ai_upscale) != 0) &&
                              pso != nil &&
                              ((dstW * 100 > vw * 115) || (dstH * 100 > vh * 115)) &&
                              dstW >= 64 && dstH >= 64 &&
                              ai_ensure_metalfx_locked(vw, vh, dstW, dstH,
                                                       layer.pixelFormat,
                                                       layer.pixelFormat == MTLPixelFormatRGBA16Float);

            atomic_store_explicit(&g_stat_metalfx_active, useMetalFX ? 1 : 0, memory_order_relaxed);
            [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                CFTimeInterval gpuSec = cb.GPUEndTime - cb.GPUStartTime;
                if (gpuSec > 0.0 && gpuSec < 1.0) {
                    atomic_store_explicit(&g_stat_metal_gpu_us, (uint32_t)(gpuSec * 1000000.0), memory_order_relaxed);
                }
            }];
            atomic_fetch_add_explicit(&g_stat_present_count, 1, memory_order_relaxed);

            if (useMetalFX) {
                // Pass 1: Fast YCbCr -> RGB at native stream resolution (skip 25-tap CAS since MetalFX sharpens!)
                StreamUniforms u1 = u;
                u1.scale[0] = 1.0f;
                u1.scale[1] = 1.0f;
                u1.sharpen = 0;
                MTLRenderPassDescriptor *rpd1 = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd1.colorAttachments[0].texture = g_fx_src_tex;
                rpd1.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rpd1.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc1 = [cmd renderCommandEncoderWithDescriptor:rpd1];
                [enc1 setRenderPipelineState:pso];
                [enc1 setVertexBytes:&u1 length:sizeof(u1) atIndex:0];
                [enc1 setFragmentBytes:&u1 length:sizeof(u1) atIndex:0];
                [enc1 setFragmentTexture:texY atIndex:0];
                [enc1 setFragmentTexture:texUV atIndex:1];
                [enc1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc1 endEncoding];

                // Pass 2: Apple Silicon MetalFX Spatial AI Upscale (vw x vh -> dstW x dstH)
                g_fx_scaler.colorTexture = g_fx_src_tex;
                g_fx_scaler.outputTexture = g_fx_dst_tex;
                g_fx_scaler.inputContentWidth = vw;
                g_fx_scaler.inputContentHeight = vh;
                [g_fx_scaler encodeToCommandBuffer:cmd];

                // Pass 3: Clear letterbox/pillarbox bars if needed, then fast GPU blit to drawable
                // (preserves layer.framebufferOnly = YES for Apple Silicon Direct-to-Display!)
                NSUInteger ox = ((NSUInteger)dw > dstW) ? (((NSUInteger)dw - dstW) / 2) : 0;
                NSUInteger oy = ((NSUInteger)dh > dstH) ? (((NSUInteger)dh - dstH) / 2) : 0;
                if (ox > 0 || oy > 0) {
                    MTLRenderPassDescriptor *clr = [MTLRenderPassDescriptor renderPassDescriptor];
                    clr.colorAttachments[0].texture = drawable.texture;
                    clr.colorAttachments[0].loadAction = MTLLoadActionClear;
                    clr.colorAttachments[0].storeAction = MTLStoreActionStore;
                    clr.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.03, 1.0);
                    id<MTLRenderCommandEncoder> cenc = [cmd renderCommandEncoderWithDescriptor:clr];
                    [cenc endEncoding];
                }
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                [blit copyFromTexture:g_fx_dst_tex
                          sourceSlice:0
                          sourceLevel:0
                         sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(dstW, dstH, 1)
                            toTexture:drawable.texture
                     destinationSlice:0
                     destinationLevel:0
                    destinationOrigin:MTLOriginMake(ox, oy, 0)];
                [blit endEncoding];
                [cmd presentDrawable:drawable];
                [cmd commit];
            } else {
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = drawable.texture;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.03, 1.0);

                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
                if (pso) {
                    [enc setRenderPipelineState:pso];
                    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                    [enc setFragmentTexture:texY atIndex:0];
                    [enc setFragmentTexture:texUV atIndex:1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [enc endEncoding];
                [cmd presentDrawable:drawable];
                [cmd commit];
            }
        }
    }
    if (cvY) CFRelease(cvY);
    if (cvUV) CFRelease(cvUV);
    CVMetalTextureCacheFlush(cache, 0);
}

static void present_pixel_buffer_metal(CVPixelBufferRef pb) {
    if (!pb || !g_metal_lock) return;
    [g_metal_lock lock];
    CAMetalLayer *layer = g_metal_layer;
    if (!layer) {
        [g_metal_lock unlock];
        return;
    }
    atomic_store(&g_present_w, (uint32_t)CVPixelBufferGetWidth(pb));
    atomic_store(&g_present_h, (uint32_t)CVPixelBufferGetHeight(pb));

    if (g_display_link != nil) {
        // Age-of-Information latest-frame handoff to CAMetalDisplayLink (zero decode-thread stall!)
        if (g_pending_pb) CVPixelBufferRelease(g_pending_pb);
        g_pending_pb = (CVPixelBufferRef)CVPixelBufferRetain(pb);
        atomic_store(&g_pending_dirty, 1);
    } else {
        @autoreleasepool {
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (drawable) render_pb_to_drawable_locked(pb, layer, drawable);
        }
    }
    [g_metal_lock unlock];
}

// Apple Silicon ANE Low-Latency Frame Interpolation (60fps -> 120Hz)
static void ai_framegen_ensure_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        g_fg_queue = dispatch_queue_create("org.geyser.ai.framegen", attr);
    });
}

static void ai_framegen_shutdown(void) {
    ai_framegen_ensure_queue();
    atomic_fetch_add(&g_fg_gen, 1);
    dispatch_sync(g_fg_queue, ^{
        if (@available(macOS 26.0, *)) {
            if (g_fg_proc) {
                [(VTFrameProcessor *)g_fg_proc endSession];
                g_fg_proc = nil;
            }
        }
        if (g_fg_pool) {
            CVPixelBufferPoolRelease(g_fg_pool);
            g_fg_pool = NULL;
        }
        if (g_fg_prev_pb) {
            CVPixelBufferRelease(g_fg_prev_pb);
            g_fg_prev_pb = NULL;
        }
        g_fg_w = g_fg_h = 0;
        g_fg_starting = 0;
        g_fg_ready = 0;
        g_fg_prev_pts = 0;
    });
}

static void present_with_ai_framegen(CVPixelBufferRef pb, uint64_t pts_us) {
    uint64_t gen = atomic_fetch_add(&g_fg_gen, 1) + 1;

    if (!atomic_load(&g_ai_framegen)) {
        present_pixel_buffer_metal(pb);
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (![VTLowLatencyFrameInterpolationConfiguration isSupported]) {
            present_pixel_buffer_metal(pb);
            return;
        }
        ai_framegen_ensure_queue();
        uint32_t w = (uint32_t)CVPixelBufferGetWidth(pb);
        uint32_t h = (uint32_t)CVPixelBufferGetHeight(pb);

        // Kick off async ANE session setup if dimensions changed (never blocks decode thread!)
        if (!g_fg_ready || g_fg_w != w || g_fg_h != h) {
            present_pixel_buffer_metal(pb);
            if (!g_fg_starting) {
                g_fg_starting = 1;
                dispatch_async(g_fg_queue, ^{
                    if (g_fg_proc) {
                        [(VTFrameProcessor *)g_fg_proc endSession];
                        g_fg_proc = nil;
                    }
                    if (g_fg_pool) {
                        CVPixelBufferPoolRelease(g_fg_pool);
                        g_fg_pool = NULL;
                    }
                    VTLowLatencyFrameInterpolationConfiguration *cfg =
                        [[VTLowLatencyFrameInterpolationConfiguration alloc]
                            initWithFrameWidth:(NSInteger)w
                                   frameHeight:(NSInteger)h
                    numberOfInterpolatedFrames:1];
                    if (cfg) {
                        VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
                        NSError *err = nil;
                        if ([proc startSessionWithConfiguration:cfg error:&err]) {
                            CVPixelBufferPoolRef pool = NULL;
                            NSDictionary *dstAttrs = cfg.destinationPixelBufferAttributes;
                            if (dstAttrs && CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
                                    (__bridge CFDictionaryRef)dstAttrs, &pool) == kCVReturnSuccess && pool) {
                                g_fg_proc = proc;
                                g_fg_pool = pool;
                                g_fg_w = w;
                                g_fg_h = h;
                                g_fg_ready = 1;
                            } else {
                                [proc endSession];
                            }
                        }
                    }
                    g_fg_starting = 0;
                });
            }
            return;
        }

        // Only interpolate when host cadence is in the 22–83 fps band (12ms–45ms).
        // Static screens (>45ms) and native 120Hz (<12ms) automatically bypass with 0ms overhead!
        uint64_t prev_pts = g_fg_prev_pts;
        uint64_t dt_us = (prev_pts > 0 && pts_us > prev_pts) ? (pts_us - prev_pts) : 0;
        CVPixelBufferRef prev_pb = g_fg_prev_pb;
        g_fg_prev_pb = (CVPixelBufferRef)CVPixelBufferRetain(pb);
        g_fg_prev_pts = pts_us;

        if (!prev_pb || dt_us < 12000 || dt_us > 45000) {
            if (prev_pb) CVPixelBufferRelease(prev_pb);
            atomic_fetch_add_explicit(&g_stat_ane_bypass, 1, memory_order_relaxed);
            present_pixel_buffer_metal(pb);
            return;
        }

        CVPixelBufferRef curr_ret = (CVPixelBufferRef)CVPixelBufferRetain(pb);
        dispatch_async(g_fg_queue, ^{
            CVPixelBufferRef dst_pb = NULL;
            BOOL ok = NO;
            uint64_t fg_t0 = cli_now_us();
            if (g_fg_ready && g_fg_proc && g_fg_pool &&
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, g_fg_pool, &dst_pb) == kCVReturnSuccess && dst_pb) {
                VTFrameProcessorFrame *fPrev = [[VTFrameProcessorFrame alloc]
                    initWithBuffer:prev_pb presentationTimeStamp:CMTimeMake((int64_t)prev_pts, 1000000)];
                VTFrameProcessorFrame *fCurr = [[VTFrameProcessorFrame alloc]
                    initWithBuffer:curr_ret presentationTimeStamp:CMTimeMake((int64_t)pts_us, 1000000)];
                VTFrameProcessorFrame *fDst = [[VTFrameProcessorFrame alloc]
                    initWithBuffer:dst_pb presentationTimeStamp:CMTimeMake((int64_t)(prev_pts + dt_us / 2), 1000000)];
                if (fPrev && fCurr && fDst) {
                    VTLowLatencyFrameInterpolationParameters *params =
                        [[VTLowLatencyFrameInterpolationParameters alloc]
                            initWithSourceFrame:fCurr
                                  previousFrame:fPrev
                             interpolationPhase:@[@0.5f]
                              destinationFrames:@[fDst]];
                    if (params) {
                        NSError *err = nil;
                        ok = [(VTFrameProcessor *)g_fg_proc processWithParameters:params error:&err];
                    }
                }
            }
            uint64_t fg_t1 = cli_now_us();
            CVPixelBufferRelease(prev_pb);

            if (ok && dst_pb && atomic_load(&g_fg_gen) == gen) {
                atomic_store_explicit(&g_fg_consec_errors, 0, memory_order_relaxed);
                atomic_fetch_add_explicit(&g_stat_ane_interp, 1, memory_order_relaxed);
                atomic_store_explicit(&g_stat_ane_us_last, (uint32_t)(fg_t1 - fg_t0), memory_order_relaxed);
                // Present interpolated midpoint immediately, then real frame half an interval later
                present_pixel_buffer_metal(dst_pb);
                CVPixelBufferRelease(dst_pb);
                int64_t half_ns = (int64_t)(dt_us / 2) * 1000LL;
                if (half_ns > 12000000LL) half_ns = 12000000LL;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, half_ns), g_fg_queue, ^{
                    if (atomic_load(&g_fg_gen) == gen) {
                        present_pixel_buffer_metal(curr_ret);
                    }
                    CVPixelBufferRelease(curr_ret);
                });
            } else {
                if (!ok) {
                    atomic_fetch_add_explicit(&g_stat_ane_errors, 1, memory_order_relaxed);
                    if (atomic_fetch_add_explicit(&g_fg_consec_errors, 1, memory_order_relaxed) + 1 >= 3) {
                        atomic_store(&g_ai_framegen, 0); // Auto-disable unsupported ANE FG mode
                    }
                }
                if (dst_pb) CVPixelBufferRelease(dst_pb);
                if (atomic_load(&g_fg_gen) == gen) {
                    present_pixel_buffer_metal(curr_ret);
                }
                CVPixelBufferRelease(curr_ret);
            }
        });
        return;
    }

    present_pixel_buffer_metal(pb);
}

@interface GeyserDecodeWaiter : NSObject
@property (nonatomic, strong) dispatch_semaphore_t sem;
@property (nonatomic, assign) CVPixelBufferRef pixelBuffer;
@property (nonatomic, assign) OSStatus status;
@end

@implementation GeyserDecodeWaiter
- (instancetype)init {
    self = [super init];
    if (self) {
        _sem = dispatch_semaphore_create(0);
        _pixelBuffer = NULL;
        _status = noErr;
    }
    return self;
}
- (void)dealloc {
    if (_pixelBuffer) {
        CVPixelBufferRelease(_pixelBuffer);
        _pixelBuffer = NULL;
    }
}
@end

static void vt_decode_callback(void *decompressionOutputRefCon,
                               void *sourceFrameRefCon,
                               OSStatus status,
                               VTDecodeInfoFlags infoFlags,
                               CVImageBufferRef imageBuffer,
                               CMTime presentationTimeStamp,
                               CMTime presentationDuration) {
    (void)decompressionOutputRefCon;
    (void)infoFlags;
    (void)presentationTimeStamp;
    (void)presentationDuration;

    if (!sourceFrameRefCon) return;
    // Transfer ownership back to ARC so even on a wait timeout, the waiter object is always freed safely
    GeyserDecodeWaiter *waiter = (__bridge_transfer GeyserDecodeWaiter *)sourceFrameRefCon;
    waiter.status = status;
    if (status == noErr && imageBuffer) {
        waiter.pixelBuffer = (CVPixelBufferRef)CFRetain(imageBuffer);
    }
    dispatch_semaphore_signal(waiter.sem);
}

static int rebuild_vt_decoder_from_param_sets(void) {
    if (g_vt_dec) {
        VTDecompressionSessionInvalidate(g_vt_dec);
        CFRelease(g_vt_dec);
        g_vt_dec = NULL;
    }
    if (g_fmt_desc) {
        CFRelease(g_fmt_desc);
        g_fmt_desc = NULL;
    }

    OSStatus st = noErr;
    if (g_dec_codec >= 2) {
        if (!g_vps || !g_sps || !g_pps) return -1;
        const uint8_t *ptrs[3] = { (const uint8_t *)g_vps.bytes, (const uint8_t *)g_sps.bytes, (const uint8_t *)g_pps.bytes };
        size_t sizes[3] = { g_vps.length, g_sps.length, g_pps.length };
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, 3, ptrs, sizes, 4, NULL, &g_fmt_desc);
    } else {
        if (!g_sps || !g_pps) return -1;
        const uint8_t *ptrs[2] = { (const uint8_t *)g_sps.bytes, (const uint8_t *)g_pps.bytes };
        size_t sizes[2] = { g_sps.length, g_pps.length };
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2, ptrs, sizes, 4, &g_fmt_desc);
    }
    if (st != noErr || !g_fmt_desc) return -2;

    NSDictionary *dec_spec = @{
        (NSString *)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES,
    };
    OSType out_pixfmt;
    if (g_dec_codec == 3) {
        out_pixfmt = atomic_load(&g_dec_full_range)
            ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    } else {
        out_pixfmt = atomic_load(&g_dec_full_range)
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }
    NSDictionary *dst_attrs = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(out_pixfmt),
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = vt_decode_callback;
    cb.decompressionOutputRefCon = NULL;

    st = VTDecompressionSessionCreate(kCFAllocatorDefault, g_fmt_desc,
                                      (__bridge CFDictionaryRef)dec_spec,
                                      (__bridge CFDictionaryRef)dst_attrs,
                                      &cb, &g_vt_dec);
    if (st != noErr || !g_vt_dec) return -3;

    VTSessionSetProperty(g_vt_dec, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(g_vt_dec, kVTDecompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse);
    return 0;
}

int32_t geyser_cli_video_init(uint32_t width, uint32_t height, uint32_t codec,
                              int32_t hdr_enabled, int32_t cas_sharpening) {
    geyser_cli_video_shutdown();
    mach_timebase_info(&g_cli_tb);
    g_last_w = width;
    g_last_h = height;
    g_dec_codec = codec > 0 ? codec : 2;
    atomic_store(&g_dec_hdr, hdr_enabled ? 1 : 0);
    atomic_store(&g_dec_sharpen, cas_sharpening ? 1 : 0);
    atomic_store(&g_decoded_frames, 0);
    atomic_store(&g_stat_present_count, 0);
    atomic_store(&g_stat_present_skips, 0);
    atomic_store(&g_stat_decode_errors, 0);
    atomic_store(&g_stat_decode_us_last, 0);
    atomic_store(&g_stat_decode_us_max, 0);
    atomic_store(&g_stat_metal_gpu_us, 0);
    atomic_store(&g_stat_ane_interp, 0);
    atomic_store(&g_stat_ane_bypass, 0);
    atomic_store(&g_stat_ane_errors, 0);
    atomic_store(&g_stat_ane_us_last, 0);
    atomic_store(&g_fg_consec_errors, 0);
    atomic_store(&g_window_occluded, 0);
    atomic_store(&g_need_idr_after_unhide, 0);
    return 0;
}

void geyser_cli_video_shutdown(void) {
    ai_framegen_shutdown();
    if (g_vt_dec) {
        VTDecompressionSessionInvalidate(g_vt_dec);
        CFRelease(g_vt_dec);
        g_vt_dec = NULL;
    }
    if (g_fmt_desc) {
        CFRelease(g_fmt_desc);
        g_fmt_desc = NULL;
    }
    g_vps = nil;
    g_sps = nil;
    g_pps = nil;
}

void geyser_cli_video_set_sharpening(int32_t enabled) {
    atomic_store(&g_dec_sharpen, enabled ? 1 : 0);
}

void geyser_cli_video_set_full_range(int32_t full_range) {
    atomic_store(&g_dec_full_range, full_range ? 1 : 0);
}

uint64_t geyser_cli_video_decoded_frames(void) {
    return atomic_load(&g_decoded_frames);
}

// Parses Annex-B access unit -> updates VPS/SPS/PPS -> repacks VCL slices to 4-byte length-prefixed AVCC/HVCC -> decodes & presents!
int32_t geyser_cli_video_decode_annexb(const uint8_t *annexb, size_t len,
                                       int32_t is_keyframe, uint64_t pts_us,
                                       uint32_t *out_decode_us,
                                       uint32_t *out_width,
                                       uint32_t *out_height) {
    if (!annexb || len < 5) return -1;
    // Occlusion-gated decode pause: skip P-frames while window is hidden/off-Space (audio stays live!)
    if (atomic_load_explicit(&g_window_occluded, memory_order_relaxed) && !is_keyframe && g_vt_dec != NULL) {
        if (out_decode_us) *out_decode_us = 0;
        if (out_width) *out_width = g_last_w;
        if (out_height) *out_height = g_last_h;
        return 0;
    }
    if (atomic_load_explicit(&g_need_idr_after_unhide, memory_order_relaxed)) {
        if (is_keyframe) {
            atomic_store(&g_need_idr_after_unhide, 0);
        } else {
            return -7; // Trigger immediate on-demand IDR from Windows host on window un-hide!
        }
    }

    uint64_t t0 = cli_now_us();
    BOOL params_changed = NO;
    NSMutableData *vcl = [NSMutableData dataWithCapacity:len + 16];

    // Scan Annex-B start codes (00 00 01 or 00 00 00 01)
    size_t i = 0;
    while (i + 3 < len) {
        size_t sc = 0;
        if (annexb[i] == 0 && annexb[i + 1] == 0 && annexb[i + 2] == 1) {
            sc = 3;
        } else if (i + 4 <= len && annexb[i] == 0 && annexb[i + 1] == 0 && annexb[i + 2] == 0 && annexb[i + 3] == 1) {
            sc = 4;
        }
        if (sc == 0) { i++; continue; }

        size_t nal_start = i + sc;
        size_t j = nal_start;
        while (j + 3 <= len) {
            if (annexb[j] == 0 && annexb[j + 1] == 0 &&
                (annexb[j + 2] == 1 || (j + 4 <= len && annexb[j + 2] == 0 && annexb[j + 3] == 1))) {
                break;
            }
            j++;
        }
        size_t nal_end = (j + 3 <= len) ? j : len;
        size_t nal_len = nal_end > nal_start ? (nal_end - nal_start) : 0;

        if (nal_len > 0) {
            const uint8_t *nal = annexb + nal_start;
            if (g_dec_codec >= 2) {
                uint8_t ntype = (nal[0] >> 1) & 0x3F;
                if (ntype == 32) {
                    NSData *d = [NSData dataWithBytes:nal length:nal_len];
                    if (![d isEqualToData:g_vps]) { g_vps = d; params_changed = YES; }
                } else if (ntype == 33) {
                    NSData *d = [NSData dataWithBytes:nal length:nal_len];
                    if (![d isEqualToData:g_sps]) { g_sps = d; params_changed = YES; }
                } else if (ntype == 34) {
                    NSData *d = [NSData dataWithBytes:nal length:nal_len];
                    if (![d isEqualToData:g_pps]) { g_pps = d; params_changed = YES; }
                } else {
                    uint32_t be = CFSwapInt32HostToBig((uint32_t)nal_len);
                    [vcl appendBytes:&be length:4];
                    [vcl appendBytes:nal length:nal_len];
                }
            } else {
                uint8_t ntype = nal[0] & 0x1F;
                if (ntype == 7) {
                    NSData *d = [NSData dataWithBytes:nal length:nal_len];
                    if (![d isEqualToData:g_sps]) { g_sps = d; params_changed = YES; }
                } else if (ntype == 8) {
                    NSData *d = [NSData dataWithBytes:nal length:nal_len];
                    if (![d isEqualToData:g_pps]) { g_pps = d; params_changed = YES; }
                } else {
                    uint32_t be = CFSwapInt32HostToBig((uint32_t)nal_len);
                    [vcl appendBytes:&be length:4];
                    [vcl appendBytes:nal length:nal_len];
                }
            }
        }
        i = nal_end;
    }

    if (params_changed || !g_vt_dec) {
        if (rebuild_vt_decoder_from_param_sets() != 0) {
            return -2; // Waiting for keyframe with parameter sets
        }
    }
    if (vcl.length == 0) return 0;

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, vcl.length, kCFAllocatorDefault, NULL, 0, vcl.length, 0, &block);
    if (st != kCMBlockBufferNoErr || !block) return -3;
    CMBlockBufferReplaceDataBytes(vcl.bytes, block, 0, vcl.length);

    CMSampleBufferRef sb = NULL;
    CMSampleTimingInfo timing;
    timing.duration = kCMTimeInvalid;
    timing.presentationTimeStamp = CMTimeMake((int64_t)pts_us, 1000000);
    timing.decodeTimeStamp = kCMTimeInvalid;
    size_t sz = vcl.length;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, g_fmt_desc, 1, 1, &timing, 1, &sz, &sb);
    CFRelease(block);
    if (st != noErr || !sb) return -4;

    GeyserDecodeWaiter *waiter = [[GeyserDecodeWaiter alloc] init];
    void *retainedWaiter = (__bridge_retained void *)waiter;

    VTDecodeInfoFlags out_flags = 0;
    st = VTDecompressionSessionDecodeFrame(g_vt_dec, sb, 0, retainedWaiter, &out_flags);
    CFRelease(sb);
    if (st != noErr) {
        GeyserDecodeWaiter *unused = (__bridge_transfer GeyserDecodeWaiter *)retainedWaiter;
        (void)unused;
        return -5;
    }

    long timed_out = dispatch_semaphore_wait(waiter.sem, dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC));
    uint64_t t1 = cli_now_us();

    if (timed_out != 0 || waiter.status != noErr || !waiter.pixelBuffer) {
        atomic_fetch_add_explicit(&g_stat_decode_errors, 1, memory_order_relaxed);
        return -6;
    }

    uint32_t dec_us = (uint32_t)(t1 - t0);
    atomic_store_explicit(&g_stat_decode_us_last, dec_us, memory_order_relaxed);
    uint32_t prev_max = atomic_load_explicit(&g_stat_decode_us_max, memory_order_relaxed);
    while (dec_us > prev_max && !atomic_compare_exchange_weak_explicit(&g_stat_decode_us_max, &prev_max, dec_us, memory_order_relaxed, memory_order_relaxed)) {}

    CVPixelBufferRef pb = (CVPixelBufferRef)CFRetain(waiter.pixelBuffer);
    g_last_w = (uint32_t)CVPixelBufferGetWidth(pb);
    g_last_h = (uint32_t)CVPixelBufferGetHeight(pb);
    if (out_width) *out_width = g_last_w;
    if (out_height) *out_height = g_last_h;
    if (out_decode_us) *out_decode_us = dec_us;

    // Zero-copy Metal presentation (+ optional ANE 60->120Hz low-latency frame interpolation)
    present_with_ai_framegen(pb, pts_us);
    CVPixelBufferRelease(pb);
    atomic_fetch_add(&g_decoded_frames, 1);
    return 0;
}

static os_workgroup_t g_rt_workgroup = nil;

void geyser_cli_elevate_thread(int32_t realtime) {
    if (g_cli_tb.denom == 0) mach_timebase_info(&g_cli_tb);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (realtime && g_cli_tb.denom > 0) {
        thread_time_constraint_policy_data_t policy;
        double ticks_per_ms = ((double)g_cli_tb.denom / (double)g_cli_tb.numer) * 1000000.0;
        policy.period = (uint32_t)(8.33 * ticks_per_ms);       // 120Hz ProMotion frame window
        policy.computation = (uint32_t)(2.0 * ticks_per_ms);
        policy.constraint = (uint32_t)(5.5 * ticks_per_ms);
        policy.preemptible = 1;
        thread_policy_set(mach_thread_self(), THREAD_TIME_CONSTRAINT_POLICY,
                          (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);

        // Join shared Apple Silicon real-time P-core workgroup (Pro Audio DAW pattern)
        if (@available(macOS 11.0, *)) {
            static dispatch_once_t wgOnce;
            dispatch_once(&wgOnce, ^{
                g_rt_workgroup = (os_workgroup_t)os_workgroup_parallel_create("org.geyser.rt", NULL);
            });
            if (g_rt_workgroup) {
                static _Thread_local os_workgroup_join_token_s t_wg_token;
                static _Thread_local int t_wg_joined = 0;
                if (!t_wg_joined) {
                    if (os_workgroup_join(g_rt_workgroup, &t_wg_token) == 0) {
                        t_wg_joined = 1;
                    }
                }
            }
        }
    }
}

int32_t geyser_cli_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video) {
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf_bytes, sizeof(buf_bytes));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf_bytes, sizeof(buf_bytes));
    if (dscp_video == 2) {
        int svc = NET_SERVICE_TYPE_VO; // Apple Wi-Fi WMM Voice AC_VO (preempts video for 0-queue input!)
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
        int tos = 0xB8; // DSCP EF (46)
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
    } else if (dscp_video == 1) {
        int svc = NET_SERVICE_TYPE_VI; // Apple Wi-Fi WMM Video AC_VI hardware priority!
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
        int tos = 0xA0; // DSCP CS5 (40)
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
    }
    return 0;
}

int32_t geyser_cli_tune_tcp_socket(int32_t fd) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    return 0;
}

int32_t geyser_cli_set_udp_broadcast(int32_t fd, int32_t enable) {
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enable, sizeof(enable));
    return 0;
}

int32_t geyser_cli_list_broadcast_addrs(uint32_t *out_ips_be, uint32_t max_count) {
    if (!out_ips_be || max_count == 0) return 0;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return 0;

    uint32_t count = 0;
    for (struct ifaddrs *ifa = ifap; ifa != NULL && count < max_count; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        unsigned int flags = ifa->ifa_flags;
        if (!(flags & IFF_UP) || (flags & IFF_LOOPBACK) || !(flags & IFF_BROADCAST)) continue;
        if (!ifa->ifa_broadaddr || ifa->ifa_broadaddr->sa_family != AF_INET) continue;

        struct sockaddr_in *baddr = (struct sockaddr_in *)ifa->ifa_broadaddr;
        uint32_t ip_be = ntohl(baddr->sin_addr.s_addr);
        if (ip_be == 0 || ip_be == 0xFFFFFFFFu) continue;

        int dup = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (out_ips_be[i] == ip_be) { dup = 1; break; }
        }
        if (!dup) {
            out_ips_be[count++] = ip_be;
        }
    }
    freeifaddrs(ifap);
    return (int32_t)count;
}

int32_t geyser_cli_native_display_mode(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz) {
    uint32_t w = 2560, h = 1600, hz = 120;
    CGDirectDisplayID disp = CGMainDisplayID();
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(disp);
    if (mode) {
        size_t pw = CGDisplayModeGetPixelWidth(mode);
        size_t ph = CGDisplayModeGetPixelHeight(mode);
        double rr = CGDisplayModeGetRefreshRate(mode);
        if (pw >= 640 && ph >= 480) {
            w = (uint32_t)(pw & ~1u);
            h = (uint32_t)(ph & ~1u);
        }
        if (rr >= 30.0) hz = (uint32_t)llround(rr);
        CGDisplayModeRelease(mode);
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (out_hz) *out_hz = hz;
    return 0;
}

int32_t geyser_cli_probe_network_health(uint8_t *out_json, size_t cap) {
    if (!out_json || cap < 64) return 0;
    BOOL awdl_up = NO;
    BOOL has_tailscale = NO;
    BOOL has_bridge = NO;
    char primary_if[32] = "en0";

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_name) continue;
            unsigned int f = ifa->ifa_flags;
            if (strcmp(ifa->ifa_name, "awdl0") == 0) {
                if ((f & IFF_UP) && (f & IFF_RUNNING)) awdl_up = YES;
            }
            if (strncmp(ifa->ifa_name, "bridge", 6) == 0 && (f & IFF_UP) && (f & IFF_RUNNING)) {
                has_bridge = YES;
            }
            if (ifa->ifa_addr && ifa->ifa_addr->sa_family == AF_INET && (f & IFF_UP) && !(f & IFF_LOOPBACK)) {
                struct sockaddr_in *sa = (struct sockaddr_in *)ifa->ifa_addr;
                uint32_t ip = ntohl(sa->sin_addr.s_addr);
                uint8_t o0 = (uint8_t)(ip >> 24);
                uint8_t o1 = (uint8_t)((ip >> 16) & 0xFF);
                if (o0 == 100 && o1 >= 64 && o1 <= 127) {
                    has_tailscale = YES;
                } else if (strncmp(ifa->ifa_name, "en", 2) == 0) {
                    strncpy(primary_if, ifa->ifa_name, sizeof(primary_if) - 1);
                    primary_if[sizeof(primary_if) - 1] = '\0';
                }
            }
        }
        freeifaddrs(ifap);
    }

    int n = snprintf((char *)out_json, cap,
        "{\"awdl_active\":%s,\"tailscale_active\":%s,\"thunderbolt_bridge\":%s,\"primary_if\":\"%s\"}",
        awdl_up ? "true" : "false",
        has_tailscale ? "true" : "false",
        has_bridge ? "true" : "false",
        primary_if);
    return (n > 0 && (size_t)n < cap) ? n : 0;
}

// -----------------------------------------------------------------------------
// Stream-Scoped AWDL (awdl0) Suppression (active only while streaming!)
// -----------------------------------------------------------------------------

extern char **environ;

static _Atomic int32_t g_awdl_policy_enabled = 1;
static _Atomic int32_t g_awdl_suppress_wanted = 0;
static _Atomic int32_t g_awdl_we_took_down = 0;
static _Atomic int32_t g_awdl_sudo_unavailable = 0;
static _Atomic uint64_t g_awdl_re_down_count = 0;
static dispatch_queue_t g_awdl_queue = nil;
static dispatch_source_t g_awdl_timer = nil;

static void probe_awdl0_flags(int32_t *out_up, int32_t *out_running) {
    int32_t up = 0, running = 0;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
            if (ifa->ifa_name && strcmp(ifa->ifa_name, "awdl0") == 0) {
                if (ifa->ifa_flags & IFF_UP) up = 1;
                if ((ifa->ifa_flags & IFF_UP) && (ifa->ifa_flags & IFF_RUNNING)) running = 1;
                break;
            }
        }
        freeifaddrs(ifap);
    }
    if (out_up) *out_up = up;
    if (out_running) *out_running = running;
}

void geyser_cli_awdl_get_stats(GeyserAwdlStats *out) {
    if (!out) return;
    int32_t up = 0, running = 0;
    probe_awdl0_flags(&up, &running);
    out->awdl_up = up;
    out->awdl_running = running;
    out->policy_enabled = atomic_load_explicit(&g_awdl_policy_enabled, memory_order_relaxed);
    out->suppressed = atomic_load_explicit(&g_awdl_we_took_down, memory_order_relaxed);
    out->sudo_unavailable = atomic_load_explicit(&g_awdl_sudo_unavailable, memory_order_relaxed);
    out->re_down_count = atomic_load_explicit(&g_awdl_re_down_count, memory_order_relaxed);
}

static BOOL is_awdl0_up(void) {
    BOOL up = NO;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
            if (ifa->ifa_name && strcmp(ifa->ifa_name, "awdl0") == 0) {
                if (ifa->ifa_flags & IFF_UP) { up = YES; break; }
            }
        }
        freeifaddrs(ifap);
    }
    return up;
}

static int run_sudo_ifconfig_awdl(const char *action) {
    pid_t pid = 0;
    char *const argv[] = {
        (char *)"/usr/bin/sudo",
        (char *)"-n",
        (char *)"/sbin/ifconfig",
        (char *)"awdl0",
        (char *)action,
        NULL
    };
    int rc = posix_spawn(&pid, "/usr/bin/sudo", NULL, NULL, argv, environ);
    if (rc != 0) return -1;
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return -1;
    return (WIFEXITED(status) && WEXITSTATUS(status) == 0) ? 0 : -1;
}

static void awdl_ensure_queue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g_awdl_queue = dispatch_queue_create("org.geyser.awdl", DISPATCH_QUEUE_SERIAL);
    });
}

void geyser_cli_set_awdl_policy(int32_t enabled) {
    atomic_store(&g_awdl_policy_enabled, enabled ? 1 : 0);
    if (!enabled) {
        geyser_cli_set_awdl_suppressed(0);
    } else if (atomic_load(&g_awdl_suppress_wanted)) {
        atomic_store(&g_awdl_sudo_unavailable, 0);
        geyser_cli_set_awdl_suppressed(1);
    }
}

void geyser_cli_set_awdl_suppressed(int32_t suppress) {
    awdl_ensure_queue();
    atomic_store(&g_awdl_suppress_wanted, suppress ? 1 : 0);
    dispatch_async(g_awdl_queue, ^{
        if (suppress && atomic_load(&g_awdl_policy_enabled)) {
            if (atomic_load(&g_awdl_sudo_unavailable)) return;
            if (is_awdl0_up()) {
                if (run_sudo_ifconfig_awdl("down") == 0) {
                    atomic_store(&g_awdl_we_took_down, 1);
                } else {
                    atomic_store(&g_awdl_sudo_unavailable, 1);
                    return;
                }
            } else {
                // Probe permission once via no-op down so we know if we can keep it down
                if (run_sudo_ifconfig_awdl("down") == 0) {
                    atomic_store(&g_awdl_we_took_down, 1);
                } else {
                    atomic_store(&g_awdl_sudo_unavailable, 1);
                    return;
                }
            }
            if (!g_awdl_timer) {
                g_awdl_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_awdl_queue);
                dispatch_source_set_timer(g_awdl_timer,
                    dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                    2 * NSEC_PER_SEC,
                    250 * NSEC_PER_MSEC);
                dispatch_source_set_event_handler(g_awdl_timer, ^{
                    if (!atomic_load(&g_awdl_suppress_wanted) || !atomic_load(&g_awdl_policy_enabled)) return;
                    if (is_awdl0_up()) {
                        if (run_sudo_ifconfig_awdl("down") == 0) {
                            atomic_fetch_add_explicit(&g_awdl_re_down_count, 1, memory_order_relaxed);
                        } else {
                            atomic_store(&g_awdl_sudo_unavailable, 1);
                        }
                    }
                });
                dispatch_resume(g_awdl_timer);
            }
        } else {
            if (g_awdl_timer) {
                dispatch_source_cancel(g_awdl_timer);
                g_awdl_timer = nil;
            }
            if (atomic_exchange(&g_awdl_we_took_down, 0)) {
                (void)run_sudo_ifconfig_awdl("up");
            }
        }
    });
}

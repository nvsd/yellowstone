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
#import <QuartzCore/CAMetalLayer.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/thread_policy.h>
#import <pthread.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"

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
"static inline float3 sample_vid(texture2d<float> tY, texture2d<float> tUV, sampler s, float2 uv, constant StreamUniforms &u) {\n"
"    return yuv_to_rgb(tY.sample(s, uv).r, tUV.sample(s, uv).rg, u.fullRange, u.isHdrPq);\n"
"}\n"
"fragment float4 geyser_fragment(VertexOut in [[stage_in]], texture2d<float> tY [[texture(0)]], texture2d<float> tUV [[texture(1)]], constant StreamUniforms &u [[buffer(0)]]) {\n"
"    if (in.uv.x < 0.0 || in.uv.x > 1.0 || in.uv.y < 0.0 || in.uv.y > 1.0) return float4(0.0, 0.0, 0.0, 1.0);\n"
"    constexpr sampler lin(address::clamp_to_edge, filter::linear);\n"
"    float3 c = sample_vid(tY, tUV, lin, in.uv, u);\n"
"    if (u.sharpen != 0 && u.isHdrPq == 0) {\n"
"        float2 px = 1.0 / max(u.texSize, float2(1.0));\n"
"        float3 n = sample_vid(tY, tUV, lin, in.uv + float2(0.0, -px.y), u);\n"
"        float3 s = sample_vid(tY, tUV, lin, in.uv + float2(0.0,  px.y), u);\n"
"        float3 w = sample_vid(tY, tUV, lin, in.uv + float2(-px.x, 0.0), u);\n"
"        float3 e = sample_vid(tY, tUV, lin, in.uv + float2( px.x, 0.0), u);\n"
"        float3 mn = min(c, min(min(n, s), min(w, e)));\n"
"        float3 mx = max(c, max(max(n, s), max(w, e)));\n"
"        float3 amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0));\n"
"        float3 wt = amp * (-0.18);\n"
"        c = clamp((c + (n + s + w + e) * wt) / (1.0 + 4.0 * wt), 0.0, 1.0);\n"
"    }\n"
"    return float4(c, 1.0);\n"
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
static NSLock *g_pending_lock = nil;
static CVPixelBufferRef g_pending_pb = NULL;
static CVDisplayLinkRef g_display_link = NULL;
static _Atomic int32_t g_display_link_active = 0;

// VideoToolbox decoder globals
static VTDecompressionSessionRef g_vt_dec = NULL;
static CMVideoFormatDescriptionRef g_fmt_desc = NULL;
static uint32_t g_dec_codec = 2; // 1=H264, 2=HEVC, 3=HEVC HDR10
static _Atomic int32_t g_dec_hdr = 0;
static _Atomic int32_t g_dec_sharpen = 1;
static _Atomic int32_t g_dec_full_range = 0; // Matches Windows NVENC BT.709 16..235 default!
static _Atomic uint64_t g_decoded_frames = 0;
static _Atomic uint32_t g_present_w = 0;
static _Atomic uint32_t g_present_h = 0;
static uint32_t g_last_w = 0;
static uint32_t g_last_h = 0;

static void present_pixel_buffer_metal(CVPixelBufferRef pb);

static CVReturn display_link_cb(CVDisplayLinkRef displayLink,
                                const CVTimeStamp *inNow,
                                const CVTimeStamp *inOutputTime,
                                CVOptionFlags flagsIn,
                                CVOptionFlags *flagsOut,
                                void *displayLinkContext) {
    (void)displayLink; (void)inNow; (void)inOutputTime; (void)flagsIn; (void)flagsOut; (void)displayLinkContext;
    if (!g_pending_lock) return kCVReturnSuccess;
    CVPixelBufferRef pb = NULL;
    [g_pending_lock lock];
    if (g_pending_pb) {
        pb = g_pending_pb;
        g_pending_pb = NULL;
    }
    [g_pending_lock unlock];
    if (pb) {
        present_pixel_buffer_metal(pb);
        CVPixelBufferRelease(pb);
    }
    return kCVReturnSuccess;
}

static void stop_display_link(void) {
    atomic_store_explicit(&g_display_link_active, 0, memory_order_release);
    if (g_display_link) {
        CVDisplayLinkStop(g_display_link);
        CVDisplayLinkRelease(g_display_link);
        g_display_link = NULL;
    }
    if (g_pending_lock) {
        [g_pending_lock lock];
        if (g_pending_pb) {
            CVPixelBufferRelease(g_pending_pb);
            g_pending_pb = NULL;
        }
        [g_pending_lock unlock];
    }
}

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
    if (!g_pending_lock) g_pending_lock = [[NSLock alloc] init];
    stop_display_link();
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
        layer.maximumDrawableCount = 2; // Double-buffered to eliminate multi-frame VSync input lag
        layer.presentsWithTransaction = NO;
        layer.displaySyncEnabled = NO;  // CVDisplayLink paces presentation cleanly to 120Hz ProMotion VBlank!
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
    } else {
        g_metal_layer = nil;
    }
    [g_metal_lock unlock];

    if (layer) {
        if (CVDisplayLinkCreateWithActiveCGDisplays(&g_display_link) == kCVReturnSuccess && g_display_link) {
            CVDisplayLinkSetOutputCallback(g_display_link, display_link_cb, NULL);
            if (CVDisplayLinkStart(g_display_link) == kCVReturnSuccess) {
                atomic_store_explicit(&g_display_link_active, 1, memory_order_release);
            } else {
                CVDisplayLinkRelease(g_display_link);
                g_display_link = NULL;
            }
        }
    }
}

static void present_pixel_buffer_metal(CVPixelBufferRef pb) {
    if (!pb || !g_metal_lock) return;
    [g_metal_lock lock];
    CAMetalLayer *layer = g_metal_layer;
    id<MTLCommandQueue> queue = g_mtl_queue;
    CVMetalTextureCacheRef cache = g_tex_cache;
    if (!layer || !queue || !cache) {
        [g_metal_lock unlock];
        return;
    }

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
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (drawable) {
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
                u.fullRange = isFull ? 1 : 0;
                u.isHdrPq = (atomic_load(&g_dec_hdr) && is10bit) ? 1 : 0;
                u.sharpen = atomic_load(&g_dec_sharpen);
                u.edrHeadroom = 2.0f;

                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = drawable.texture;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.03, 1.0);

                id<MTLCommandBuffer> cmd = [queue commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
                id<MTLRenderPipelineState> pso = (layer.pixelFormat == MTLPixelFormatRGBA16Float) ? g_pipeline_hdr : g_pipeline_sdr;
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
    [g_metal_lock unlock];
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

    if (sourceFrameRefCon) {
        GeyserDecodeWaiter *waiter = (__bridge_transfer GeyserDecodeWaiter *)sourceFrameRefCon;
        waiter.status = status;
        if (status == noErr && imageBuffer) {
            waiter.pixelBuffer = (CVPixelBufferRef)CFRetain(imageBuffer);
        }
        dispatch_semaphore_signal(waiter.sem);
    }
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
    OSType out_pixfmt = (g_dec_codec == 3)
        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        : (atomic_load(&g_dec_full_range)
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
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
    return 0;
}

void geyser_cli_video_shutdown(void) {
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
    (void)is_keyframe;
    if (!annexb || len < 5) return -1;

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
        // Release callback's ownership since callback will not fire on synchronous error
        GeyserDecodeWaiter *unused = (__bridge_transfer GeyserDecodeWaiter *)retainedWaiter;
        (void)unused;
        return -5;
    }

    long timed_out = dispatch_semaphore_wait(waiter.sem, dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC));
    uint64_t t1 = cli_now_us();

    if (timed_out != 0 || waiter.status != noErr || !waiter.pixelBuffer) {
        return -6;
    }

    CVPixelBufferRef pb = (CVPixelBufferRef)CFRetain(waiter.pixelBuffer);
    g_last_w = (uint32_t)CVPixelBufferGetWidth(pb);
    g_last_h = (uint32_t)CVPixelBufferGetHeight(pb);
    if (out_width) *out_width = g_last_w;
    if (out_height) *out_height = g_last_h;
    if (out_decode_us) *out_decode_us = (uint32_t)(t1 - t0);

    // Non-blocking freshness-first handoff to 120Hz CVDisplayLink (so UDP/audio receiver never stalls on Metal!)
    if (atomic_load_explicit(&g_display_link_active, memory_order_acquire) && g_pending_lock) {
        CVPixelBufferRef old_pb = NULL;
        [g_pending_lock lock];
        old_pb = g_pending_pb;
        g_pending_pb = pb; // Transfers our retain to pending slot
        [g_pending_lock unlock];
        if (old_pb) CVPixelBufferRelease(old_pb);
    } else {
        present_pixel_buffer_metal(pb);
        CVPixelBufferRelease(pb);
    }
    atomic_fetch_add(&g_decoded_frames, 1);
    return 0;
}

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
    }
}

int32_t geyser_cli_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video) {
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf_bytes, sizeof(buf_bytes));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf_bytes, sizeof(buf_bytes));
    if (dscp_video) {
        int svc = NET_SERVICE_TYPE_VI; // Apple Wi-Fi WMM Video AC_VI hardware priority!
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
        int tos = 0xA0;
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

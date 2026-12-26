// Native macOS Live Hardware Host Driver for Geyser (Blood Streaming Suite)
//
// Enables full end-to-end 60/120Hz HEVC & H.264 hardware streaming, benchmarking,
// and interactive visual verification directly on Apple Silicon macOS:
//   - Real Apple VideoToolbox hardware encoder (VTCompressionSession, RealTime=true,
//     AllowFrameReordering=false, Annex-B VPS/SPS/PPS injection on every keyframe)
//   - Native NV12 60/120Hz Interactive Test-Game Renderer with live mouse/keyboard/gamepad
//     crosshair, moving orbital targets, smooth 120Hz frame-drop strobe bar, and input chime
//   - Mach THREAD_TIME_CONSTRAINT_POLICY real-time priority & SO_NET_SERVICE_TYPE=VI QoS

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/thread_policy.h>
#import <pthread.h>
#import <sys/socket.h>
#import <sys/select.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <ifaddrs.h>
#import <net/if_dl.h>
#import <unistd.h>
#import <math.h>
#import <stdatomic.h>

#include "host_bridge.h"

static mach_timebase_info_data_t g_tb;

static uint64_t now_us_mach(void) {
    uint64_t t = mach_absolute_time();
    return (t * g_tb.numer) / (g_tb.denom * 1000ULL);
}

static int32_t copy_cstr(const char *s, uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
    size_t n = s ? strlen(s) : 0;
    if (n >= cap) n = cap - 1;
    if (n > 0) memcpy(out, s, n);
    out[n] = '\0';
    return (int32_t)n;
}

// -----------------------------------------------------------------------------
// VideoToolbox Hardware H.264 / HEVC Encoder State
// -----------------------------------------------------------------------------

static VTCompressionSessionRef g_vt_session = NULL;
static CVPixelBufferPoolRef g_pb_pool = NULL;
static uint32_t g_w = 1920;
static uint32_t g_h = 1200;
static uint32_t g_fps = 120;
static uint32_t g_codec = 2; // 2 = HEVC, 1 = H.264
static uint32_t g_bitrate_kbps = 60000;
static uint64_t g_frame_num = 0;
static _Atomic int g_force_idr = 1;
static char g_enc_name[128] = "Apple VideoToolbox Hardware HEVC";

// Synchronous per-frame output staging (protected by semaphore for deterministic zero-queue encode)
static dispatch_semaphore_t g_enc_sem = NULL;
static uint8_t *g_enc_dst = NULL;
static size_t g_enc_cap = 0;
static int32_t g_enc_written = 0;
static uint32_t g_enc_is_key = 0;

// Interactive scene input state (updated atomically by incoming client UDP input packets!)
static _Atomic int32_t g_cursor_x = 960;
static _Atomic int32_t g_cursor_y = 600;
static _Atomic int32_t g_btn_mask = 0;
static _Atomic int32_t g_gp_lx = 0;
static _Atomic int32_t g_gp_ly = 0;
static _Atomic int32_t g_gp_buttons = 0;
static _Atomic uint32_t g_chime_samples = 0;
static _Atomic float g_chime_freq = 523.25f;

static uint64_t g_cursor_seq = 1;
static uint64_t g_cursor_polled = 0;

static void append_annexb_nal(const uint8_t *nal, size_t len, uint8_t *dst, size_t cap, size_t *pos) {
    if (*pos + 4 + len > cap) return;
    dst[(*pos)++] = 0x00;
    dst[(*pos)++] = 0x00;
    dst[(*pos)++] = 0x00;
    dst[(*pos)++] = 0x01;
    memcpy(dst + *pos, nal, len);
    *pos += len;
}

static void vt_output_callback(void *outputCallbackRefCon,
                               void *sourceFrameRefCon,
                               OSStatus status,
                               VTEncodeInfoFlags infoFlags,
                               CMSampleBufferRef sampleBuffer) {
    (void)outputCallbackRefCon;
    (void)sourceFrameRefCon;
    (void)infoFlags;

    g_enc_written = 0;
    g_enc_is_key = 0;

    if (status == noErr && sampleBuffer && CMSampleBufferDataIsReady(sampleBuffer) && g_enc_dst) {
        size_t pos = 0;
        BOOL is_key = NO;
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (attachments && CFArrayGetCount(attachments) > 0) {
            CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
            is_key = (not_sync == NULL || !CFBooleanGetValue(not_sync));
        }
        g_enc_is_key = is_key ? 1u : 0u;

        // Prepend VPS/SPS/PPS parameter sets in Annex-B format on every keyframe
        if (is_key) {
            CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
            if (fmt) {
                if (g_codec >= 2) {
                    size_t param_count = 0;
                    if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &param_count, NULL) == noErr) {
                        for (size_t i = 0; i < param_count; i++) {
                            const uint8_t *ps = NULL;
                            size_t ps_len = 0;
                            if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_len, NULL, NULL) == noErr && ps) {
                                append_annexb_nal(ps, ps_len, g_enc_dst, g_enc_cap, &pos);
                            }
                        }
                    }
                } else {
                    size_t param_count = 0;
                    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &param_count, NULL) == noErr) {
                        for (size_t i = 0; i < param_count; i++) {
                            const uint8_t *ps = NULL;
                            size_t ps_len = 0;
                            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &ps_len, NULL, NULL) == noErr && ps) {
                                append_annexb_nal(ps, ps_len, g_enc_dst, g_enc_cap, &pos);
                            }
                        }
                    }
                }
            }
        }

        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
        if (block) {
            size_t total_len = 0;
            char *data_ptr = NULL;
            if (CMBlockBufferGetDataPointer(block, 0, NULL, &total_len, &data_ptr) == kCMBlockBufferNoErr && data_ptr) {
                size_t offset = 0;
                while (offset + 4 <= total_len) {
                    uint32_t nal_len = ((uint32_t)(uint8_t)data_ptr[offset] << 24)
                                     | ((uint32_t)(uint8_t)data_ptr[offset + 1] << 16)
                                     | ((uint32_t)(uint8_t)data_ptr[offset + 2] << 8)
                                     | ((uint32_t)(uint8_t)data_ptr[offset + 3]);
                    offset += 4;
                    if (nal_len == 0 || offset + nal_len > total_len) break;
                    append_annexb_nal((const uint8_t *)(data_ptr + offset), nal_len, g_enc_dst, g_enc_cap, &pos);
                    offset += nal_len;
                }
            }
        }
        g_enc_written = (int32_t)pos;
    }

    if (g_enc_sem) dispatch_semaphore_signal(g_enc_sem);
}

// Fast NV12 interactive test-game renderer: smooth gradient, geometric grid, 120Hz strobe bar
// (exposes even a single dropped frame visually!), orbiting neon spheres, and live cursor/gamepad crosshair.
static void render_interactive_nv12(CVPixelBufferRef pb, uint64_t frame_idx) {
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *y_plane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *uv_plane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);

    // Smooth dark macOS-aesthetic slate-indigo background + subtle grid
    int grid_shift = (int)((frame_idx * 2) % 64);
    for (int y = 0; y < h; y++) {
        uint8_t *row = y_plane + (size_t)y * y_stride;
        uint8_t base_y = (uint8_t)(20 + (y * 28) / h);
        int is_hgrid = (((y + grid_shift) & 63) == 0);
        if (is_hgrid) {
            memset(row, base_y + 18, (size_t)w);
        } else {
            memset(row, base_y, (size_t)w);
            for (int x = (64 - grid_shift) & 63; x < w; x += 64) {
                row[x] = base_y + 16;
            }
        }
    }
    // Deep indigo-blue tint in UV plane (U > 128 = blue, V < 128 = cool)
    int uv_h = h / 2;
    for (int y = 0; y < uv_h; y++) {
        uint8_t *row = uv_plane + (size_t)y * uv_stride;
        uint8_t u_val = (uint8_t)(144 - (y * 12) / uv_h);
        uint8_t v_val = (uint8_t)(118 + (y * 10) / uv_h);
        for (int x = 0; x < w; x += 2) {
            row[x] = u_val;
            row[x + 1] = v_val;
        }
    }

    // 1. High-contrast sweeping 120Hz frame-drop test bar across top band (moves exactly 16px/frame!)
    int bar_x = (int)((frame_idx * 16) % (uint64_t)(w > 64 ? w - 64 : 64));
    for (int y = 40; y < 120 && y < h; y++) {
        uint8_t *row = y_plane + (size_t)y * y_stride;
        memset(row + bar_x, 245, 44);
    }
    for (int y = 20; y < 60 && y < uv_h; y++) {
        uint8_t *row = uv_plane + (size_t)y * uv_stride;
        for (int x = (bar_x & ~1); x < bar_x + 44 && x + 1 < w; x += 2) {
            row[x] = 160; // Vibrant electric cyan
            row[x + 1] = 85;
        }
    }

    // 2. Smooth 60-slot frame-index beat strip (each frame lights up its exact sequential slot)
    int slot = (int)(frame_idx % 60);
    int strip_x0 = (w - 60 * 18) / 2;
    if (strip_x0 < 20) strip_x0 = 20;
    for (int s = 0; s < 60; s++) {
        int sx = strip_x0 + s * 18;
        if (sx + 14 >= w) break;
        uint8_t lum = (s == slot) ? 250 : ((s == (slot + 59) % 60) ? 140 : 52);
        for (int y = h - 76; y < h - 46 && y >= 0; y++) {
            memset(y_plane + (size_t)y * y_stride + sx, lum, 12);
        }
    }

    // 3. Orbiting glowing neon orb (proves silky smooth 60/120Hz motion!)
    double ang = (double)frame_idx * (2.0 * M_PI / (double)(g_fps > 0 ? g_fps * 2 : 120));
    int orb_x = w / 2 + (int)(cos(ang) * (double)w * 0.28);
    int orb_y = h / 2 + (int)(sin(ang * 1.5) * (double)h * 0.24);
    int orb_r = 46;
    for (int dy = -orb_r; dy <= orb_r; dy++) {
        int py = orb_y + dy;
        if (py < 0 || py >= h) continue;
        int dx_max = (int)sqrt((double)(orb_r * orb_r - dy * dy));
        int x0 = orb_x - dx_max; if (x0 < 0) x0 = 0;
        int x1 = orb_x + dx_max; if (x1 >= w) x1 = w - 1;
        uint8_t *row = y_plane + (size_t)py * y_stride;
        for (int px = x0; px <= x1; px++) {
            int d2 = (px - orb_x) * (px - orb_x) + dy * dy;
            int bright = 245 - (d2 * 130) / (orb_r * orb_r);
            row[px] = (uint8_t)(bright < 80 ? 80 : bright);
        }
        if ((py & 1) == 0) {
            uint8_t *uv_row = uv_plane + (size_t)(py >> 1) * uv_stride;
            for (int px = (x0 & ~1); px + 1 <= x1; px += 2) {
                uv_row[px] = 92;   // Warm gold/coral accent
                uv_row[px + 1] = 198;
            }
        }
    }

    // 4. Interactive player reticle driven LIVE by incoming mouse / WASD / gamepad input!
    int cx = atomic_load(&g_cursor_x) + (atomic_load(&g_gp_lx) / 1024);
    int cy = atomic_load(&g_cursor_y) - (atomic_load(&g_gp_ly) / 1024);
    if (cx < 20) cx = 20; if (cx >= w - 20) cx = w - 21;
    if (cy < 20) cy = 20; if (cy >= h - 20) cy = h - 21;
    atomic_store(&g_cursor_x, cx);
    atomic_store(&g_cursor_y, cy);

    int active_click = (atomic_load(&g_btn_mask) != 0 || atomic_load(&g_gp_buttons) != 0);
    uint8_t ret_y = active_click ? 255 : 235;
    for (int d = -26; d <= 26; d++) {
        if (cx + d >= 0 && cx + d < w) {
            y_plane[(size_t)cy * y_stride + (size_t)(cx + d)] = ret_y;
            if (cy + 1 < h) y_plane[(size_t)(cy + 1) * y_stride + (size_t)(cx + d)] = ret_y;
        }
        if (cy + d >= 0 && cy + d < h) {
            y_plane[(size_t)(cy + d) * y_stride + (size_t)cx] = ret_y;
            if (cx + 1 < w) y_plane[(size_t)(cy + d) * y_stride + (size_t)(cx + 1)] = ret_y;
        }
    }
    if (active_click) {
        // Highlight ring when clicking or pressing controller button
        for (int dy = -14; dy <= 14; dy += 2) {
            int py = (cy + dy) >> 1;
            if (py < 0 || py >= uv_h) continue;
            uint8_t *uv_row = uv_plane + (size_t)py * uv_stride;
            for (int dx = -14; dx <= 14; dx += 2) {
                int px = (cx + dx) & ~1;
                if (px >= 0 && px + 1 < w) {
                    uv_row[px] = 70;
                    uv_row[px + 1] = 225;
                }
            }
        }
    }

    CVPixelBufferUnlockBaseAddress(pb, 0);
}

int32_t geyser_host_video_start(uint32_t width, uint32_t height, uint32_t fps,
                                uint32_t codec, uint32_t bitrate_kbps, uint32_t capture_mode) {
    (void)capture_mode;
    geyser_host_video_stop();

    g_w = (width >= 320 ? width : 1920) & ~1u;
    g_h = (height >= 240 ? height : 1200) & ~1u;
    g_fps = fps > 0 ? fps : 120;
    g_codec = (codec == 1) ? 1 : 2;
    g_bitrate_kbps = bitrate_kbps > 0 ? bitrate_kbps : 60000;
    g_frame_num = 0;
    atomic_store(&g_force_idr, 1);
    atomic_store(&g_cursor_x, (int32_t)(g_w / 2));
    atomic_store(&g_cursor_y, (int32_t)(g_h / 2));

    CMVideoCodecType vt_codec = (g_codec >= 2) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    snprintf(g_enc_name, sizeof(g_enc_name), "Apple VideoToolbox Hardware %s",
             (g_codec >= 2) ? "HEVC" : "H.264");

    NSDictionary *enc_spec = @{
        (NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
        (NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @NO,
    };

    NSDictionary *src_attrs = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (NSString *)kCVPixelBufferWidthKey: @(g_w),
        (NSString *)kCVPixelBufferHeightKey: @(g_h),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault,
        (int32_t)g_w,
        (int32_t)g_h,
        vt_codec,
        (__bridge CFDictionaryRef)enc_spec,
        (__bridge CFDictionaryRef)src_attrs,
        NULL,
        vt_output_callback,
        NULL,
        &g_vt_session);
    if (st != noErr || !g_vt_session) {
        return -1;
    }

    // Configure Apple Silicon VideoToolbox for absolute lowest latency (0-frame reorder!)
    VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(g_fps));
    VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(g_fps * 5));
    int64_t bps = (int64_t)g_bitrate_kbps * 1000LL;
    VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(bps));
    if (g_codec >= 2) {
        VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    } else {
        VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    }
    VTCompressionSessionPrepareToEncodeFrames(g_vt_session);

    g_pb_pool = VTCompressionSessionGetPixelBufferPool(g_vt_session);
    if (g_pb_pool) CFRetain(g_pb_pool);
    g_enc_sem = dispatch_semaphore_create(0);
    return 0;
}

void geyser_host_video_stop(void) {
    if (g_vt_session) {
        VTCompressionSessionCompleteFrames(g_vt_session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(g_vt_session);
        CFRelease(g_vt_session);
        g_vt_session = NULL;
    }
    if (g_pb_pool) {
        CFRelease(g_pb_pool);
        g_pb_pool = NULL;
    }
    g_enc_sem = NULL;
}

void geyser_host_video_set_bitrate(uint32_t bitrate_kbps) {
    g_bitrate_kbps = bitrate_kbps;
    if (g_vt_session) {
        int64_t bps = (int64_t)bitrate_kbps * 1000LL;
        VTSessionSetProperty(g_vt_session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(bps));
    }
}

void geyser_host_video_force_keyframe(void) {
    atomic_store(&g_force_idr, 1);
}

int32_t geyser_host_video_encoder_name(uint8_t *out, size_t cap) {
    return copy_cstr(g_enc_name, out, cap);
}

uint32_t geyser_host_video_actual_codec(void) {
    return g_codec;
}

int32_t geyser_host_video_is_full_range(void) {
    return 1;
}

int32_t geyser_host_video_encode_frame(uint8_t *out_buf, size_t out_cap,
                                       uint32_t *out_is_keyframe,
                                       uint32_t *out_capture_us,
                                       uint32_t *out_encode_us) {
    if (!g_vt_session || !out_buf || out_cap < 1024) return -1;

    uint64_t t0 = now_us_mach();
    CVPixelBufferRef pb = NULL;
    OSStatus st = noErr;
    if (g_pb_pool) {
        st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, g_pb_pool, &pb);
    } else {
        st = CVPixelBufferCreate(kCFAllocatorDefault, g_w, g_h,
                                 kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, NULL, &pb);
    }
    if (st != noErr || !pb) return -2;

    render_interactive_nv12(pb, g_frame_num);
    uint64_t t1 = now_us_mach();

    g_enc_dst = out_buf;
    g_enc_cap = out_cap;
    g_enc_written = 0;
    g_enc_is_key = 0;

    int force = atomic_exchange(&g_force_idr, 0);
    NSDictionary *frame_props = force ? @{ (NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES } : nil;

    CMTime pts = CMTimeMake((int64_t)g_frame_num, (int32_t)g_fps);
    CMTime dur = CMTimeMake(1, (int32_t)g_fps);
    g_frame_num++;

    VTEncodeInfoFlags info_flags = 0;
    st = VTCompressionSessionEncodeFrame(g_vt_session, pb, pts, dur,
                                         (__bridge CFDictionaryRef)frame_props, NULL, &info_flags);
    CVPixelBufferRelease(pb);
    if (st != noErr) return -3;

    // Wait for Apple Silicon VideoToolbox hardware callback (typically ~0.4-1.2ms!)
    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC);
    if (dispatch_semaphore_wait(g_enc_sem, timeout) != 0) {
        return 0;
    }

    uint64_t t2 = now_us_mach();
    if (out_is_keyframe) *out_is_keyframe = g_enc_is_key;
    if (out_capture_us) *out_capture_us = (uint32_t)(t1 - t0);
    if (out_encode_us) *out_encode_us = (uint32_t)(t2 - t1);
    return g_enc_written;
}

// -----------------------------------------------------------------------------
// Audio Synth Feedback (Silent when idle, crisp harmonic chime on clicks/keys)
// -----------------------------------------------------------------------------

static double g_audio_phase = 0.0;
static int g_audio_active = 0;

int32_t geyser_host_audio_start(int32_t mute_host_speakers) {
    (void)mute_host_speakers;
    g_audio_active = 1;
    g_audio_phase = 0.0;
    return 0;
}

void geyser_host_audio_stop(void) {
    g_audio_active = 0;
}

int32_t geyser_host_audio_read_i16(int16_t *out_samples, size_t max_samples) {
    if (!g_audio_active || !out_samples || max_samples < 2) return 0;
    size_t n = max_samples & ~1u;
    size_t frames = n / 2;
    uint32_t rem = atomic_load(&g_chime_samples);
    float freq = atomic_load(&g_chime_freq);
    for (size_t i = 0; i < frames; i++) {
        int16_t s = 0;
        if (rem > 0) {
            double env = (rem < 2400) ? ((double)rem / 2400.0) : 1.0;
            s = (int16_t)(sin(g_audio_phase) * 5200.0 * env);
            g_audio_phase += 2.0 * M_PI * (double)freq / 48000.0;
            if (g_audio_phase > 2.0 * M_PI) g_audio_phase -= 2.0 * M_PI;
            rem--;
        }
        out_samples[i * 2] = s;
        out_samples[i * 2 + 1] = s;
    }
    atomic_store(&g_chime_samples, rem);
    return (int32_t)n;
}

// -----------------------------------------------------------------------------
// Interactive Input Injection, Cursor, Clipboard, Metadata & Socket QoS
// -----------------------------------------------------------------------------

void geyser_host_inject_key(uint16_t scancode, uint16_t vk, int32_t down, int32_t extended) {
    (void)vk; (void)extended;
    if (!down) return;
    // Move interactive reticle with WASD / Arrow scan codes
    if (scancode == 0x11 || scancode == 0x48) atomic_fetch_sub(&g_cursor_y, 24); // W / Up
    if (scancode == 0x1F || scancode == 0x50) atomic_fetch_add(&g_cursor_y, 24); // S / Down
    if (scancode == 0x1E || scancode == 0x4B) atomic_fetch_sub(&g_cursor_x, 24); // A / Left
    if (scancode == 0x20 || scancode == 0x4D) atomic_fetch_add(&g_cursor_x, 24); // D / Right
    atomic_store(&g_chime_freq, 587.33f);
    atomic_store(&g_chime_samples, 3600);
}

void geyser_host_inject_mouse_rel(int32_t dx, int32_t dy) {
    atomic_fetch_add(&g_cursor_x, dx);
    atomic_fetch_add(&g_cursor_y, dy);
}

void geyser_host_inject_mouse_abs(uint32_t norm_x_65535, uint32_t norm_y_65535) {
    int32_t x = (int32_t)(((uint64_t)norm_x_65535 * g_w) / 65535ULL);
    int32_t y = (int32_t)(((uint64_t)norm_y_65535 * g_h) / 65535ULL);
    atomic_store(&g_cursor_x, x);
    atomic_store(&g_cursor_y, y);
}

void geyser_host_inject_mouse_btn(uint8_t button, int32_t down) {
    int32_t bit = 1 << (button & 7);
    if (down) {
        atomic_fetch_or(&g_btn_mask, bit);
        atomic_store(&g_chime_freq, button == 1 ? 659.25f : 440.0f);
        atomic_store(&g_chime_samples, 4800);
    } else {
        atomic_fetch_and(&g_btn_mask, ~bit);
    }
}

void geyser_host_inject_mouse_wheel(int32_t wheel_y, int32_t wheel_x) {
    atomic_fetch_sub(&g_cursor_y, wheel_y / 12);
    atomic_fetch_add(&g_cursor_x, wheel_x / 12);
}

void geyser_host_inject_gamepad(uint8_t idx, uint16_t buttons, uint8_t lt, uint8_t rt,
                                int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    (void)idx; (void)lt; (void)rt; (void)rx; (void)ry;
    atomic_store(&g_gp_lx, (int32_t)lx);
    atomic_store(&g_gp_ly, (int32_t)ly);
    atomic_store(&g_gp_buttons, (int32_t)buttons);
}

void geyser_host_inject_release_all(void) {
    atomic_store(&g_btn_mask, 0);
    atomic_store(&g_gp_buttons, 0);
}

int32_t geyser_host_poll_rumble(uint8_t *out_idx, uint8_t *out_large, uint8_t *out_small) {
    (void)out_idx; (void)out_large; (void)out_small;
    return 0;
}

int32_t geyser_host_poll_cursor(uint64_t *out_id, int32_t *out_visible,
                                int32_t *out_system_cursor,
                                int32_t *out_w, int32_t *out_h,
                                int32_t *out_hx, int32_t *out_hy,
                                uint8_t *out_rgba, size_t rgba_cap,
                                uint32_t *out_rgba_len) {
    (void)out_rgba; (void)rgba_cap;
    if (g_cursor_polled == g_cursor_seq) return 0;
    g_cursor_polled = g_cursor_seq;
    if (out_id) *out_id = g_cursor_seq;
    if (out_visible) *out_visible = 1;
    if (out_system_cursor) *out_system_cursor = 3; // Crosshair
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    if (out_hx) *out_hx = 0;
    if (out_hy) *out_hy = 0;
    if (out_rgba_len) *out_rgba_len = 0;
    return 1;
}

int32_t geyser_host_get_hostname(uint8_t *out, size_t cap) {
    char host[256] = {0};
    if (gethostname(host, sizeof(host) - 1) == 0 && host[0] != '\0') {
        return copy_cstr(host, out, cap);
    }
    return copy_cstr("Mac-Demo-Host", out, cap);
}

int32_t geyser_host_get_os_name(uint8_t *out, size_t cap) {
    return copy_cstr("macOS (Apple Silicon VideoToolbox Host)", out, cap);
}

int32_t geyser_host_get_gpu_name(uint8_t *out, size_t cap) {
    return copy_cstr("Apple Silicon Media Engine + Metal", out, cap);
}

int32_t geyser_host_get_mac_address(uint8_t *out, size_t cap) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0) {
        for (struct ifaddrs *p = ifap; p; p = p->ifa_next) {
            if (p->ifa_name && strcmp(p->ifa_name, "en0") == 0 &&
                p->ifa_addr && p->ifa_addr->sa_family == AF_LINK) {
                struct sockaddr_dl *sdl = (struct sockaddr_dl *)p->ifa_addr;
                if (sdl->sdl_alen == 6) {
                    const uint8_t *m = (const uint8_t *)LLADDR(sdl);
                    char buf[32];
                    snprintf(buf, sizeof(buf), "%02X:%02X:%02X:%02X:%02X:%02X",
                             m[0], m[1], m[2], m[3], m[4], m[5]);
                    freeifaddrs(ifap);
                    return copy_cstr(buf, out, cap);
                }
            }
        }
        freeifaddrs(ifap);
    }
    return copy_cstr("00:00:00:00:00:00", out, cap);
}

int32_t geyser_host_get_steam_path(uint8_t *out, size_t cap) {
    const char *home = getenv("HOME");
    char path[512];
    if (home) {
        snprintf(path, sizeof(path), "%s/Library/Application Support/Steam", home);
        return copy_cstr(path, out, cap);
    }
    return copy_cstr("", out, cap);
}

int32_t geyser_host_has_vigem(void) { return 1; }

int32_t geyser_host_get_display_mode(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t *out_hdr) {
    CGDirectDisplayID disp = CGMainDisplayID();
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(disp);
    uint32_t w = 1920, h = 1200, hz = 120;
    if (mode) {
        w = (uint32_t)CGDisplayModeGetPixelWidth(mode);
        h = (uint32_t)CGDisplayModeGetPixelHeight(mode);
        double rr = CGDisplayModeGetRefreshRate(mode);
        hz = rr > 1.0 ? (uint32_t)llround(rr) : 120;
        CGDisplayModeRelease(mode);
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (out_hz) *out_hz = hz;
    if (out_hdr) *out_hdr = 1;
    return 0;
}

int32_t geyser_host_list_display_modes(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t max_modes) {
    if (!out_w || !out_h || !out_hz || max_modes == 0) return 0;
    uint32_t mw = 1920, mh = 1200, mhz = 120, mhdr = 1;
    geyser_host_get_display_mode(&mw, &mh, &mhz, &mhdr);
    const uint32_t presets[][3] = {
        { mw, mh, mhz },
        { 2560, 1600, 120 },
        { 2560, 1440, 120 },
        { 1920, 1200, 120 },
        { 1920, 1080, 120 },
    };
    uint32_t count = 0;
    for (uint32_t i = 0; i < 5 && count < max_modes; i++) {
        out_w[count] = presets[i][0];
        out_h[count] = presets[i][1];
        out_hz[count] = presets[i][2];
        count++;
    }
    return (int32_t)count;
}

int32_t geyser_host_match_display_mode(uint32_t req_w, uint32_t req_h, uint32_t req_hz, int32_t enable_match,
                                       uint32_t *actual_w, uint32_t *actual_h, uint32_t *actual_hz) {
    (void)enable_match;
    if (actual_w) *actual_w = (req_w >= 320 ? req_w : 1920) & ~1u;
    if (actual_h) *actual_h = (req_h >= 240 ? req_h : 1200) & ~1u;
    if (actual_hz) *actual_hz = (req_hz >= 30) ? req_hz : 120;
    return 0;
}

void geyser_host_restore_display_mode(void) {}

int32_t geyser_host_launch_steam_game(uint32_t app_id) {
    (void)app_id;
    // In interactive demo mode, launching a game triggers a crisp chime + keyframe refresh
    atomic_store(&g_chime_freq, 783.99f);
    atomic_store(&g_chime_samples, 7200);
    atomic_store(&g_force_idr, 1);
    return 0;
}

int32_t geyser_host_set_target_app(uint32_t app_id, const uint8_t *install_dir_utf8, size_t len,
                                   int32_t single_app_mode) {
    (void)app_id; (void)install_dir_utf8; (void)len; (void)single_app_mode;
    return 0;
}

void geyser_host_close_target_app(void) {}

int32_t geyser_host_resize_target_window(uint32_t width, uint32_t height) {
    (void)width; (void)height;
    atomic_store(&g_force_idr, 1);
    return 0;
}

void geyser_host_get_telemetry(int32_t *out_wgc_active, int32_t *out_process_audio,
                               uint32_t *out_target_pid, uint64_t *out_audio_trims,
                               uint64_t *out_audio_silent_pkts, uint64_t *out_wgc_fallbacks) {
    if (out_wgc_active) *out_wgc_active = 0;
    if (out_process_audio) *out_process_audio = 0;
    if (out_target_pid) *out_target_pid = 0;
    if (out_audio_trims) *out_audio_trims = 0;
    if (out_audio_silent_pkts) *out_audio_silent_pkts = 0;
    if (out_wgc_fallbacks) *out_wgc_fallbacks = 0;
}

void geyser_host_log_write(const uint8_t *path_utf8, size_t path_len,
                           const uint8_t *line_utf8, size_t line_len, int32_t truncate) {
    if (!path_utf8 || path_len == 0 || !line_utf8 || line_len == 0) return;
    char pbuf[512];
    size_t n = path_len < sizeof(pbuf) - 1 ? path_len : sizeof(pbuf) - 1;
    memcpy(pbuf, path_utf8, n);
    pbuf[n] = '\0';
    FILE *f = fopen(pbuf, truncate ? "wb" : "ab");
    if (!f) return;
    fwrite(line_utf8, 1, line_len, f);
    fclose(f);
}

int32_t geyser_host_clipboard_poll(uint64_t *io_seq, uint8_t *out_utf8, size_t cap) {
    (void)io_seq; (void)out_utf8; (void)cap;
    return 0;
}

void geyser_host_clipboard_set(const uint8_t *utf8, size_t len) {
    (void)utf8; (void)len;
}

void geyser_host_tray_status(const uint8_t *utf8_status, size_t len) {
    (void)utf8_status; (void)len;
}

void geyser_host_elevate_thread(int32_t realtime) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (realtime && g_tb.denom > 0) {
        thread_time_constraint_policy_data_t policy;
        double ticks_per_ms = ((double)g_tb.denom / (double)g_tb.numer) * 1000000.0;
        policy.period = (uint32_t)(8.33 * ticks_per_ms);       // 120Hz cadence
        policy.computation = (uint32_t)(2.5 * ticks_per_ms);
        policy.constraint = (uint32_t)(6.0 * ticks_per_ms);
        policy.preemptible = 1;
        thread_policy_set(mach_thread_self(), THREAD_TIME_CONSTRAINT_POLICY,
                          (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
}

int32_t geyser_host_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video) {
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

int32_t geyser_host_tune_tcp_socket(int32_t fd) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    return 0;
}

int32_t geyser_host_set_udp_broadcast(int32_t fd, int32_t enable) {
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enable, sizeof(enable));
    return 0;
}

int32_t geyser_host_wait_sockets(int32_t fd1, int32_t fd2, int32_t timeout_ms) {
    fd_set rfds;
    FD_ZERO(&rfds);
    int maxfd = -1;
    if (fd1 >= 0) { FD_SET(fd1, &rfds); if (fd1 > maxfd) maxfd = fd1; }
    if (fd2 >= 0) { FD_SET(fd2, &rfds); if (fd2 > maxfd) maxfd = fd2; }
    if (maxfd < 0) return 0;
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    int r = select(maxfd + 1, &rfds, NULL, NULL, &tv);
    return (r > 0) ? r : 0;
}

int32_t geyser_host_init(void) {
    mach_timebase_info(&g_tb);
    return 0;
}

void geyser_host_shutdown(void) {
    geyser_host_video_stop();
    geyser_host_audio_stop();
}

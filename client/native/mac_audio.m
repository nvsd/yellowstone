// Ultra-Low-Latency CoreAudio HAL Output (48kHz Stereo Float32) with Lock-Free Ring Buffer
// and Smooth Drift Compensation for Geyser macOS Client.

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"
#include "telemetry_internal.h"

#define CLI_AUDIO_RING_CAP 65536 // Power-of-2 (~682ms stereo f32 capacity)
#define CLI_AUDIO_RING_MASK (CLI_AUDIO_RING_CAP - 1)

static float g_ring[CLI_AUDIO_RING_CAP];
static _Atomic uint32_t g_ring_r = 0;
static _Atomic uint32_t g_ring_w = 0;
static _Atomic int32_t g_muted = 0;
static uint32_t g_target_samples = 3360; // 35ms @ 48kHz stereo (96 samples/ms)
static uint32_t g_max_samples = 13440;   // 140ms emergency ceiling
static AudioComponentInstance g_au = NULL;

// Consumer-only state (accessed strictly on the CoreAudio real-time render thread)
static int32_t g_priming = 1;
static double g_phase = 0.0; // Fractional stereo frame offset [0.0, 1.0)
static float g_last_l = 0.0f;
static float g_last_r = 0.0f;
static uint32_t g_fade_in_rem = 0;

// Lock-free audio observability counters
static _Atomic uint64_t g_stat_audio_pkts_in = 0;
static _Atomic uint64_t g_stat_audio_underruns = 0;
static _Atomic uint64_t g_stat_audio_overruns = 0;
static _Atomic uint64_t g_stat_audio_priming = 0;
static _Atomic uint32_t g_stat_audio_buf_ms_x10 = 0;
static _Atomic int32_t  g_stat_audio_ppm = 0;
static _Atomic uint32_t g_stat_audio_cb_frames = 0;

void geyser_cli_audio_get_stats(GeyserAudioStats *out) {
    if (!out) return;
    out->packets_in = atomic_load_explicit(&g_stat_audio_pkts_in, memory_order_relaxed);
    out->underruns = atomic_load_explicit(&g_stat_audio_underruns, memory_order_relaxed);
    out->overruns = atomic_load_explicit(&g_stat_audio_overruns, memory_order_relaxed);
    out->priming_cycles = atomic_load_explicit(&g_stat_audio_priming, memory_order_relaxed);
    out->buffered_ms_x10 = atomic_load_explicit(&g_stat_audio_buf_ms_x10, memory_order_relaxed);
    out->resample_ppm = atomic_load_explicit(&g_stat_audio_ppm, memory_order_relaxed);
    out->cb_frames = atomic_load_explicit(&g_stat_audio_cb_frames, memory_order_relaxed);
}

static OSStatus audio_render_cb(void *inRefCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber,
                                UInt32 inNumberFrames,
                                AudioBufferList *ioData) {
    (void)inRefCon; (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    if (!ioData || ioData->mNumberBuffers < 1) return noErr;

    float *out = (float *)ioData->mBuffers[0].mData;
    uint32_t need = inNumberFrames * 2;
    if (!out || inNumberFrames == 0) return noErr;

    if (atomic_load_explicit(&g_muted, memory_order_relaxed)) {
        memset(out, 0, need * sizeof(float));
        uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
        atomic_store_explicit(&g_ring_r, w, memory_order_release);
        g_priming = 1;
        g_phase = 0.0;
        g_last_l = 0.0f;
        g_last_r = 0.0f;
        return noErr;
    }

    uint32_t r = atomic_load_explicit(&g_ring_r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
    uint32_t avail = w - r;
    atomic_store_explicit(&g_stat_audio_cb_frames, (uint32_t)inNumberFrames, memory_order_relaxed);
    atomic_store_explicit(&g_stat_audio_buf_ms_x10, (avail * 10u) / 96u, memory_order_relaxed);

    // Ensure at least 2 full CoreAudio callbacks of jitter cushion (handles AirPods/BT 1024-frame callbacks)
    uint32_t eff_target = g_target_samples;
    if (eff_target < need * 2) eff_target = need * 2;
    uint32_t eff_max = eff_target * 4;
    if (eff_max < g_max_samples) eff_max = g_max_samples;
    if (eff_max > CLI_AUDIO_RING_CAP - need * 2) eff_max = CLI_AUDIO_RING_CAP - need * 2;

    // Pre-roll / rebuffering state: wait until we have a full jitter cushion before starting/resuming.
    // This prevents getting trapped in a perpetual sawtooth underrun loop when avail < need.
    if (g_priming) {
        if (avail < eff_target) {
            memset(out, 0, need * sizeof(float));
            return noErr;
        }
        g_priming = 0;
        g_phase = 0.0;
        g_fade_in_rem = 64; // 1.33ms click-free fade-in
    }

    // Emergency backlog clamp (e.g., after a long OS pause): jump cleanly with a fade-in instead of playing stale lag
    if (avail > eff_max && avail > eff_target + need + 4) {
        uint32_t trim = ((avail - eff_target) / 2) * 2;
        r += trim;
        avail -= trim;
        g_phase = 0.0;
        g_fade_in_rem = 64;
        atomic_fetch_add_explicit(&g_stat_audio_overruns, 1, memory_order_relaxed);
    }

    // Smooth micro-resampling rate for click-free clock-skew & jitter control (±0.8% max, inaudible)
    int32_t err_samples = (int32_t)avail - (int32_t)eff_target;
    double rate = 1.0;
    if (err_samples > 480) { // > +5ms above target -> gently speed up
        double err_ms = (double)(err_samples - 480) / 96.0;
        rate = 1.0 + err_ms * 0.00035;
        if (rate > 1.008) rate = 1.008;
    } else if (err_samples < -480) { // < -5ms below target -> gently slow down to rebuild cushion
        double err_ms = (double)(-err_samples - 480) / 96.0;
        rate = 1.0 - err_ms * 0.00035;
        if (rate < 0.992) rate = 0.992;
    }
    atomic_store_explicit(&g_stat_audio_ppm, (int32_t)((rate - 1.0) * 1000000.0), memory_order_relaxed);

    // Calculate max stereo frames needed for this callback at current rate (+1 frame for linear interpolation)
    uint32_t max_frames_needed = (uint32_t)((double)inNumberFrames * rate + g_phase) + 2;
    uint32_t avail_frames = avail / 2;

    if (avail_frames < max_frames_needed) {
        // Real underrun: smoothly ramp down remaining audio (or last sample) to zero, then re-prime cleanly
        uint32_t fade_frames = avail_frames < inNumberFrames ? avail_frames : inNumberFrames;
        if (fade_frames > 0) {
            for (uint32_t f = 0; f < fade_frames; f++) {
                float gain = (fade_frames > 4) ? (1.0f - (float)f / (float)fade_frames) : 0.0f;
                out[f * 2 + 0] = g_ring[(r + f * 2 + 0) & CLI_AUDIO_RING_MASK] * gain;
                out[f * 2 + 1] = g_ring[(r + f * 2 + 1) & CLI_AUDIO_RING_MASK] * gain;
            }
            for (uint32_t f = fade_frames; f < inNumberFrames; f++) {
                out[f * 2 + 0] = 0.0f;
                out[f * 2 + 1] = 0.0f;
            }
        } else {
            uint32_t tail = inNumberFrames < 32 ? inNumberFrames : 32;
            for (uint32_t f = 0; f < tail; f++) {
                float gain = 1.0f - (float)(f + 1) / (float)tail;
                out[f * 2 + 0] = g_last_l * gain;
                out[f * 2 + 1] = g_last_r * gain;
            }
            for (uint32_t f = tail; f < inNumberFrames; f++) {
                out[f * 2 + 0] = 0.0f;
                out[f * 2 + 1] = 0.0f;
            }
        }
        atomic_store_explicit(&g_ring_r, r + avail_frames * 2, memory_order_release);
        atomic_fetch_add_explicit(&g_stat_audio_underruns, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_stat_audio_priming, 1, memory_order_relaxed);
        g_priming = 1;
        g_phase = 0.0;
        g_last_l = 0.0f;
        g_last_r = 0.0f;
        return noErr;
    }

    double pos = g_phase;
    if (rate == 1.0 && pos == 0.0) {
        for (uint32_t f = 0; f < inNumberFrames; f++) {
            float l = g_ring[(r + f * 2 + 0) & CLI_AUDIO_RING_MASK];
            float rv = g_ring[(r + f * 2 + 1) & CLI_AUDIO_RING_MASK];
            if (g_fade_in_rem > 0) {
                float g = (float)(64 - g_fade_in_rem) / 64.0f;
                l *= g;
                rv *= g;
                g_fade_in_rem--;
            }
            out[f * 2 + 0] = l;
            out[f * 2 + 1] = rv;
        }
        r += inNumberFrames * 2;
    } else {
        for (uint32_t f = 0; f < inNumberFrames; f++) {
            uint32_t idx = (uint32_t)pos;
            float frac = (float)(pos - (double)idx);
            uint32_t i0 = (r + idx * 2) & CLI_AUDIO_RING_MASK;
            uint32_t i1 = (r + (idx + 1) * 2) & CLI_AUDIO_RING_MASK;
            float l = g_ring[i0] + (g_ring[i1] - g_ring[i0]) * frac;
            float rv = g_ring[(i0 + 1) & CLI_AUDIO_RING_MASK] +
                       (g_ring[(i1 + 1) & CLI_AUDIO_RING_MASK] - g_ring[(i0 + 1) & CLI_AUDIO_RING_MASK]) * frac;
            if (g_fade_in_rem > 0) {
                float g = (float)(64 - g_fade_in_rem) / 64.0f;
                l *= g;
                rv *= g;
                g_fade_in_rem--;
            }
            out[f * 2 + 0] = l;
            out[f * 2 + 1] = rv;
            pos += rate;
        }
        uint32_t whole = (uint32_t)pos;
        g_phase = pos - (double)whole;
        r += whole * 2;
    }

    g_last_l = out[(inNumberFrames - 1) * 2 + 0];
    g_last_r = out[(inNumberFrames - 1) * 2 + 1];
    atomic_store_explicit(&g_ring_r, r, memory_order_release);
    return noErr;
}

int32_t geyser_cli_audio_init(uint32_t target_latency_ms) {
    geyser_cli_audio_shutdown();
    if (target_latency_ms < 10) target_latency_ms = 10;
    if (target_latency_ms > 100) target_latency_ms = 100;
    g_target_samples = target_latency_ms * 96;
    g_max_samples = g_target_samples * 4;
    if (g_max_samples < 7680) g_max_samples = 7680;

    atomic_store(&g_ring_r, 0);
    atomic_store(&g_ring_w, 0);
    atomic_store(&g_stat_audio_pkts_in, 0);
    atomic_store(&g_stat_audio_underruns, 0);
    atomic_store(&g_stat_audio_overruns, 0);
    atomic_store(&g_stat_audio_priming, 1);
    atomic_store(&g_stat_audio_buf_ms_x10, 0);
    atomic_store(&g_stat_audio_ppm, 0);
    g_priming = 1;
    g_phase = 0.0;
    g_last_l = 0.0f;
    g_last_r = 0.0f;
    g_fade_in_rem = 64;

    AudioComponentDescription desc;
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_DefaultOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    desc.componentFlags = 0;
    desc.componentFlagsMask = 0;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return -1;
    if (AudioComponentInstanceNew(comp, &g_au) != noErr || !g_au) return -2;

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = 48000.0;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBitsPerChannel = 32;
    asbd.mChannelsPerFrame = 2;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 8;
    asbd.mBytesPerPacket = 8;
    AudioUnitSetProperty(g_au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));

    AURenderCallbackStruct cb;
    cb.inputProc = audio_render_cb;
    cb.inputProcRefCon = NULL;
    AudioUnitSetProperty(g_au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));

    if (AudioUnitInitialize(g_au) != noErr) {
        AudioComponentInstanceDispose(g_au);
        g_au = NULL;
        return -3;
    }
    if (AudioOutputUnitStart(g_au) != noErr) {
        AudioUnitUninitialize(g_au);
        AudioComponentInstanceDispose(g_au);
        g_au = NULL;
        return -4;
    }
    return 0;
}

void geyser_cli_audio_shutdown(void) {
    if (g_au) {
        AudioOutputUnitStop(g_au);
        AudioUnitUninitialize(g_au);
        AudioComponentInstanceDispose(g_au);
        g_au = NULL;
    }
}

void geyser_cli_audio_push_i16(const int16_t *samples, size_t sample_count) {
    if (!samples || sample_count < 2) return;
    uint32_t r = atomic_load_explicit(&g_ring_r, memory_order_acquire);
    uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_relaxed);
    uint32_t avail = w - r;
    if (avail + (uint32_t)sample_count >= CLI_AUDIO_RING_CAP) {
        // Buffer full — drop incoming chunk rather than racing on consumer's g_ring_r
        atomic_fetch_add_explicit(&g_stat_audio_overruns, 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&g_stat_audio_pkts_in, 1, memory_order_relaxed);

    const float scale = 1.0f / 32768.0f;
    for (size_t i = 0; i < sample_count; i++) {
        g_ring[(w + (uint32_t)i) & (CLI_AUDIO_RING_CAP - 1)] = (float)samples[i] * scale;
    }
    atomic_store_explicit(&g_ring_w, w + (uint32_t)sample_count, memory_order_release);
}

void geyser_cli_audio_set_muted(int32_t muted) {
    atomic_store(&g_muted, muted ? 1 : 0);
}

// Ultra-Low-Latency CoreAudio HAL Output (48kHz Stereo Float32) with Lock-Free SPSC Ring Buffer,
// Underrun Rebuffer Hysteresis (kills sawtooth buzz!), and Imperceptible Continuous Clock-Drift Resampling.

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"

#define CLI_AUDIO_RING_CAP 32768 // Power-of-2 (~340ms stereo f32 capacity; 16384 stereo frames)
#define CLI_AUDIO_MASK (CLI_AUDIO_RING_CAP - 1)

static float g_ring[CLI_AUDIO_RING_CAP];
static _Atomic uint32_t g_ring_r = 0; // Sample index (always even; consumer-owned!)
static _Atomic uint32_t g_ring_w = 0; // Sample index (always even; producer-owned!)
static _Atomic int32_t g_muted = 0;
static uint32_t g_target_samples = 1920; // 20ms @ 48kHz stereo (960 stereo frames)
static uint32_t g_max_samples = 9600;    // 100ms hard safety cap (only for sleep/wake)
static AudioComponentInstance g_au = NULL;

// Consumer-only state (accessed strictly inside CoreAudio realtime render callback)
static int g_priming = 1;           // Wait for target prefill before unmuting (prevents 512-frame underrun buzz!)
static uint32_t g_fade_in_rem = 0;  // Smooth 2ms (96-frame) fade-in after priming
static double g_frac_phase = 0.0;   // Fractional stereo-frame phase [0.0, 1.0) for smooth drift resampling
static double g_avg_fill_frames = 960.0;

static OSStatus audio_render_cb(void *inRefCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber,
                                UInt32 inNumberFrames,
                                AudioBufferList *ioData) {
    (void)inRefCon; (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    if (!ioData || ioData->mNumberBuffers < 1) return noErr;

    float *out = (float *)ioData->mBuffers[0].mData;
    uint32_t need_samples = inNumberFrames * 2;
    if (!out) return noErr;

    if (atomic_load_explicit(&g_muted, memory_order_relaxed)) {
        memset(out, 0, need_samples * sizeof(float));
        uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
        atomic_store_explicit(&g_ring_r, w, memory_order_release);
        g_priming = 1;
        g_frac_phase = 0.0;
        return noErr;
    }

    uint32_t r = atomic_load_explicit(&g_ring_r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
    uint32_t avail = w - r;

    // Emergency catch-up only if backlog blew past 100ms (e.g. macOS sleep/wake)
    if (avail > g_max_samples && avail > g_target_samples + need_samples + 4) {
        uint32_t trim = ((avail - g_target_samples) / 2) * 2;
        r += trim;
        avail -= trim;
        g_frac_phase = 0.0;
        g_avg_fill_frames = (double)(avail / 2);
    }

    // Rebuffer hysteresis: hold clean silence until we accumulate target_samples (~20ms)
    // so CoreAudio's 512-frame callback never enters a 5ms-sound / 5ms-silence sawtooth buzz!
    if (g_priming) {
        uint32_t prime_threshold = g_target_samples;
        if (prime_threshold < need_samples + 480) {
            prime_threshold = need_samples + 480;
        }
        if (avail < prime_threshold) {
            memset(out, 0, need_samples * sizeof(float));
            return noErr;
        }
        g_priming = 0;
        g_fade_in_rem = 96; // 2ms smooth fade-in
        g_frac_phase = 0.0;
        g_avg_fill_frames = (double)(avail / 2);
    }

    // Smoothly track buffer fill and apply imperceptible +/-0.25% clock-drift resampling
    double fill_frames = (double)(avail / 2);
    double target_frames = (double)(g_target_samples / 2);
    g_avg_fill_frames = g_avg_fill_frames * 0.96 + fill_frames * 0.04;
    double err_frames = g_avg_fill_frames - target_frames;
    // Proportional rate nudge: +/-0.25% max (~4 cents pitch, completely inaudible!)
    double rate = 1.0 + (err_frames / 48000.0) * 0.12;
    if (rate > 1.0025) rate = 1.0025;
    if (rate < 0.9975) rate = 0.9975;

    // Check if we have enough frames (including 1 extra lookahead frame for linear interpolation)
    uint32_t max_consume_frames = (uint32_t)((double)inNumberFrames * rate + g_frac_phase) + 2;
    if ((avail / 2) < max_consume_frames) {
        // Real underrun: smoothly ramp remaining samples to zero and re-enter priming state
        uint32_t rem_frames = avail / 2;
        if (rem_frames > inNumberFrames) rem_frames = inNumberFrames;
        for (uint32_t f = 0; f < rem_frames; f++) {
            float gain = (rem_frames > 4) ? (1.0f - (float)f / (float)rem_frames) : 0.0f;
            out[f * 2 + 0] = g_ring[(r + f * 2 + 0) & CLI_AUDIO_MASK] * gain;
            out[f * 2 + 1] = g_ring[(r + f * 2 + 1) & CLI_AUDIO_MASK] * gain;
        }
        for (uint32_t f = rem_frames; f < inNumberFrames; f++) {
            out[f * 2 + 0] = 0.0f;
            out[f * 2 + 1] = 0.0f;
        }
        atomic_store_explicit(&g_ring_r, r + rem_frames * 2, memory_order_release);
        g_priming = 1;
        g_frac_phase = 0.0;
        return noErr;
    }

    // Continuous linear-interpolated stereo output with drift compensation
    double pos = g_frac_phase;
    for (uint32_t f = 0; f < inNumberFrames; f++) {
        uint32_t idx0 = (uint32_t)pos;
        float t = (float)(pos - (double)idx0);
        uint32_t s0 = (r + idx0 * 2) & CLI_AUDIO_MASK;
        uint32_t s1 = (r + (idx0 + 1) * 2) & CLI_AUDIO_MASK;

        float l = g_ring[s0]     + (g_ring[s1]     - g_ring[s0])     * t;
        float rv = g_ring[s0 + 1] + (g_ring[s1 + 1] - g_ring[s0 + 1]) * t;

        if (g_fade_in_rem > 0) {
            float g = (float)(96 - g_fade_in_rem) / 96.0f;
            l *= g;
            rv *= g;
            g_fade_in_rem--;
        }
        out[f * 2 + 0] = l;
        out[f * 2 + 1] = rv;
        pos += rate;
    }

    uint32_t consumed_frames = (uint32_t)pos;
    g_frac_phase = pos - (double)consumed_frames;
    atomic_store_explicit(&g_ring_r, r + consumed_frames * 2, memory_order_release);
    return noErr;
}

int32_t geyser_cli_audio_init(uint32_t target_latency_ms) {
    geyser_cli_audio_shutdown();
    if (target_latency_ms < 10) target_latency_ms = 10;
    if (target_latency_ms > 50) target_latency_ms = 50;
    g_target_samples = target_latency_ms * 96;
    g_max_samples = 9600; // 100ms hard ceiling
    g_priming = 1;
    g_fade_in_rem = 0;
    g_frac_phase = 0.0;
    g_avg_fill_frames = (double)(g_target_samples / 2);

    atomic_store(&g_ring_r, 0);
    atomic_store(&g_ring_w, 0);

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
    sample_count &= ~(size_t)1; // Always maintain even stereo-pair alignment
    uint32_t r = atomic_load_explicit(&g_ring_r, memory_order_acquire);
    uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_relaxed);
    uint32_t avail = w - r;
    if (avail + (uint32_t)sample_count >= CLI_AUDIO_RING_CAP) {
        // Buffer full — drop incoming chunk rather than racing on consumer's g_ring_r
        return;
    }

    const float scale = 1.0f / 32768.0f;
    for (size_t i = 0; i < sample_count; i++) {
        g_ring[(w + (uint32_t)i) & (CLI_AUDIO_RING_CAP - 1)] = (float)samples[i] * scale;
    }
    atomic_store_explicit(&g_ring_w, w + (uint32_t)sample_count, memory_order_release);
}

void geyser_cli_audio_set_muted(int32_t muted) {
    atomic_store(&g_muted, muted ? 1 : 0);
}

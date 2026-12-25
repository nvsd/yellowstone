// Ultra-Low-Latency CoreAudio HAL Output (48kHz Stereo Float32) with Lock-Free Ring Buffer
// and Smooth Drift Compensation for Geyser macOS Client.

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"

#define CLI_AUDIO_RING_CAP 32768 // Power-of-2 (~340ms stereo f32 capacity)

static float g_ring[CLI_AUDIO_RING_CAP];
static _Atomic uint32_t g_ring_r = 0;
static _Atomic uint32_t g_ring_w = 0;
static _Atomic int32_t g_muted = 0;
static uint32_t g_target_samples = 960; // 10ms @ 48kHz stereo
static uint32_t g_max_samples = 3840;   // 40ms drift trim threshold
static AudioComponentInstance g_au = NULL;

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
    if (!out) return noErr;

    if (atomic_load(&g_muted)) {
        memset(out, 0, need * sizeof(float));
        uint32_t w = atomic_load(&g_ring_w);
        atomic_store(&g_ring_r, w);
        return noErr;
    }

    uint32_t r = atomic_load_explicit(&g_ring_r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
    uint32_t avail = w - r;

    // Consumer-only drift trim (true lock-free SPSC: only render callback modifies g_ring_r!)
    if (avail > g_max_samples && avail > g_target_samples + need) {
        uint32_t trim = ((avail - g_target_samples) / 2) * 2;
        r += trim;
        avail -= trim;
    }

    if (avail < need) {
        // Play what we have with smooth linear ramp to zero to eliminate clicks
        for (uint32_t i = 0; i < avail; i++) {
            float gain = (avail > 8) ? (1.0f - (float)i / (float)avail) : 0.0f;
            out[i] = g_ring[(r + i) & (CLI_AUDIO_RING_CAP - 1)] * gain;
        }
        for (uint32_t i = avail; i < need; i++) {
            out[i] = 0.0f;
        }
        atomic_store_explicit(&g_ring_r, r + avail, memory_order_release);
        return noErr;
    }

    for (uint32_t i = 0; i < need; i++) {
        out[i] = g_ring[(r + i) & (CLI_AUDIO_RING_CAP - 1)];
    }
    atomic_store_explicit(&g_ring_r, r + need, memory_order_release);
    return noErr;
}

int32_t geyser_cli_audio_init(uint32_t target_latency_ms) {
    geyser_cli_audio_shutdown();
    if (target_latency_ms < 5) target_latency_ms = 5;
    if (target_latency_ms > 50) target_latency_ms = 50;
    g_target_samples = target_latency_ms * 96;
    g_max_samples = g_target_samples * 4;
    if (g_max_samples < 3840) g_max_samples = 3840;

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

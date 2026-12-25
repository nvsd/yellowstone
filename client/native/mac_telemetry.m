// High-Resolution Session Flight Recorder & Live Observability Engine for Geyser macOS Client.
//
// Writes:
//   - ~/Library/Logs/Geyser/session-<epoch>.jsonl (structured 4Hz telemetry + session start/end summary)
//   - ~/Library/Logs/Geyser/latest.jsonl          (symlink to active/most-recent session log)
//   - ~/Library/Logs/Geyser/live.json             (atomically updated snapshot for live CLI inspection)
//
// Zero hot-path heap allocations on per-frame recording (fixed ring buffer for percentile stats).

#import <Foundation/Foundation.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import <sys/stat.h>

#include "client_bridge.h"
#include "telemetry_internal.h"

#define TELEM_WIN 256

static NSLock *g_tlock = nil;
static FILE *g_jsonl = NULL;
static char g_live_path[512] = {0};
static char g_live_tmp[520] = {0};
static uint64_t g_session_start_ms = 0;

// Fixed circular buffers for sliding-window frametime & decode percentiles
static float g_ft_ring[TELEM_WIN];
static uint32_t g_ft_count = 0;
static uint32_t g_ft_idx = 0;

static float g_dec_ring[TELEM_WIN];
static uint32_t g_dec_count = 0;
static uint32_t g_dec_idx = 0;

static float g_reasm_ring[TELEM_WIN];
static uint32_t g_reasm_count = 0;
static uint32_t g_reasm_idx = 0;

static _Atomic uint32_t g_last_ft_p99_x10 = 0;
static _Atomic uint64_t g_aud_fec_emitted = 0;
static _Atomic uint64_t g_aud_fec_recovered = 0;
static _Atomic uint64_t g_aud_fec_dropped = 0;

// Mirrored host telemetry (updated from encrypted control pong ~3Hz)
static float g_host_cap_ms = 0.0f;
static float g_host_pace_ms = 0.0f;
static uint32_t g_host_max_frame_kb = 0;
static uint64_t g_host_idr_client = 0;
static uint64_t g_host_idr_static = 0;
static uint64_t g_host_audio_trims = 0;
static uint64_t g_host_audio_silent = 0;
static uint64_t g_host_wgc_fallbacks = 0;
static char g_host_cap_src[32] = "DXGI";
static char g_host_aud_src[32] = "System";

static int cmp_float(const void *a, const void *b) {
    float fa = *(const float *)a;
    float fb = *(const float *)b;
    return (fa > fb) - (fa < fb);
}

static void compute_percentiles(const float *ring, uint32_t count,
                                float *p50, float *p95, float *p99, float *pmax) {
    if (count == 0) {
        *p50 = *p95 = *p99 = *pmax = 0.0f;
        return;
    }
    uint32_t n = count < TELEM_WIN ? count : TELEM_WIN;
    float tmp[TELEM_WIN];
    memcpy(tmp, ring, n * sizeof(float));
    qsort(tmp, n, sizeof(float), cmp_float);
    *p50 = tmp[(n * 50) / 100];
    *p95 = tmp[(n * 95) / 100];
    uint32_t i99 = (n * 99) / 100;
    if (i99 >= n) i99 = n - 1;
    *p99 = tmp[i99];
    *pmax = tmp[n - 1];
}

static uint64_t now_epoch_ms(void) {
    return (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
}

static int32_t current_thermal_state(void) {
    return (int32_t)[[NSProcessInfo processInfo] thermalState];
}

void geyser_cli_telemetry_start(const uint8_t *host_utf8, size_t host_len,
                                uint32_t width, uint32_t height, uint32_t fps,
                                const uint8_t *codec_utf8, size_t codec_len,
                                int32_t hdr_active) {
    if (!g_tlock) g_tlock = [[NSLock alloc] init];
    [g_tlock lock];
    if (g_jsonl) {
        fclose(g_jsonl);
        g_jsonl = NULL;
    }
    g_ft_count = g_ft_idx = 0;
    g_dec_count = g_dec_idx = 0;
    g_reasm_count = g_reasm_idx = 0;
    atomic_store(&g_last_ft_p99_x10, 0);
    atomic_store(&g_aud_fec_emitted, 0);
    atomic_store(&g_aud_fec_recovered, 0);
    atomic_store(&g_aud_fec_dropped, 0);
    g_host_cap_ms = 0.0f;
    g_host_pace_ms = 0.0f;
    g_host_max_frame_kb = 0;
    g_host_idr_client = 0;
    g_host_idr_static = 0;
    g_host_audio_trims = 0;
    g_host_audio_silent = 0;
    g_host_wgc_fallbacks = 0;
    strncpy(g_host_cap_src, "DXGI", sizeof(g_host_cap_src) - 1);
    strncpy(g_host_aud_src, "System", sizeof(g_host_aud_src) - 1);
    g_session_start_ms = now_epoch_ms();

    @autoreleasepool {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Geyser"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSString *fname = [NSString stringWithFormat:@"session-%llu.jsonl", (unsigned long long)g_session_start_ms];
        NSString *fullPath = [dir stringByAppendingPathComponent:fname];
        NSString *latestPath = [dir stringByAppendingPathComponent:@"latest.jsonl"];
        NSString *livePath = [dir stringByAppendingPathComponent:@"live.json"];

        strncpy(g_live_path, livePath.UTF8String, sizeof(g_live_path) - 1);
        snprintf(g_live_tmp, sizeof(g_live_tmp), "%s.tmp", g_live_path);

        g_jsonl = fopen(fullPath.UTF8String, "w");
        if (g_jsonl) {
            unlink(latestPath.UTF8String);
            (void)symlink(fullPath.UTF8String, latestPath.UTF8String);

            char hostBuf[128] = "unknown";
            if (host_utf8 && host_len > 0) {
                size_t n = host_len < sizeof(hostBuf) - 1 ? host_len : sizeof(hostBuf) - 1;
                memcpy(hostBuf, host_utf8, n);
                hostBuf[n] = '\0';
            }
            char codecBuf[64] = "HEVC";
            if (codec_utf8 && codec_len > 0) {
                size_t n = codec_len < sizeof(codecBuf) - 1 ? codec_len : sizeof(codecBuf) - 1;
                memcpy(codecBuf, codec_utf8, n);
                codecBuf[n] = '\0';
            }
            GeyserAwdlStats aw;
            geyser_cli_awdl_get_stats(&aw);
            NSOperatingSystemVersion osv = [[NSProcessInfo processInfo] operatingSystemVersion];
            fprintf(g_jsonl,
                "{\"kind\":\"session_start\",\"ts_ms\":%llu,\"host\":\"%s\",\"width\":%u,\"height\":%u,"
                "\"target_fps\":%u,\"codec\":\"%s\",\"hdr\":%s,\"macos\":\"%ld.%ld.%ld\","
                "\"metalfx_enabled\":%s,\"ane_fg_enabled\":%s,"
                "\"awdl_policy\":%s,\"awdl_up\":%s,\"awdl_running\":%s}\n",
                (unsigned long long)g_session_start_ms, hostBuf, width, height, fps, codecBuf,
                hdr_active ? "true" : "false",
                (long)osv.majorVersion, (long)osv.minorVersion, (long)osv.patchVersion,
                geyser_cli_ai_get_upscale() ? "true" : "false",
                geyser_cli_ai_get_framegen() ? "true" : "false",
                aw.policy_enabled ? "true" : "false",
                aw.awdl_up ? "true" : "false",
                aw.awdl_running ? "true" : "false");
            fflush(g_jsonl);
        }
    }
    [g_tlock unlock];
}

void geyser_cli_telemetry_record_frame(float frametime_ms, float decode_ms) {
    if (!g_tlock) return;
    if (![g_tlock tryLock]) return; // Never block real-time decode thread
    if (frametime_ms > 0.0f && frametime_ms < 500.0f) {
        g_ft_ring[g_ft_idx] = frametime_ms;
        g_ft_idx = (g_ft_idx + 1) % TELEM_WIN;
        if (g_ft_count < TELEM_WIN) g_ft_count++;
    }
    if (decode_ms >= 0.0f && decode_ms < 500.0f) {
        g_dec_ring[g_dec_idx] = decode_ms;
        g_dec_idx = (g_dec_idx + 1) % TELEM_WIN;
        if (g_dec_count < TELEM_WIN) g_dec_count++;
    }
    [g_tlock unlock];
}

void geyser_cli_telemetry_record_reasm(float reasm_wait_ms,
                                       uint64_t audio_fec_emitted,
                                       uint64_t audio_fec_recovered,
                                       uint64_t audio_fec_dropped) {
    atomic_store_explicit(&g_aud_fec_emitted, audio_fec_emitted, memory_order_relaxed);
    atomic_store_explicit(&g_aud_fec_recovered, audio_fec_recovered, memory_order_relaxed);
    atomic_store_explicit(&g_aud_fec_dropped, audio_fec_dropped, memory_order_relaxed);
    if (!g_tlock || reasm_wait_ms < 0.0f || reasm_wait_ms >= 500.0f) return;
    if (![g_tlock tryLock]) return;
    g_reasm_ring[g_reasm_idx] = reasm_wait_ms;
    g_reasm_idx = (g_reasm_idx + 1) % TELEM_WIN;
    if (g_reasm_count < TELEM_WIN) g_reasm_count++;
    [g_tlock unlock];
}

void geyser_cli_telemetry_record_host(float host_capture_ms, float host_pace_ms,
                                      uint32_t host_max_frame_kb,
                                      uint64_t host_idr_client, uint64_t host_idr_static,
                                      uint64_t host_audio_trims, uint64_t host_audio_silent,
                                      uint64_t host_wgc_fallbacks,
                                      const uint8_t *cap_src, size_t cap_len,
                                      const uint8_t *aud_src, size_t aud_len) {
    if (!g_tlock) return;
    [g_tlock lock];
    g_host_cap_ms = host_capture_ms;
    g_host_pace_ms = host_pace_ms;
    g_host_max_frame_kb = host_max_frame_kb;
    g_host_idr_client = host_idr_client;
    g_host_idr_static = host_idr_static;
    g_host_audio_trims = host_audio_trims;
    g_host_audio_silent = host_audio_silent;
    g_host_wgc_fallbacks = host_wgc_fallbacks;
    if (cap_src && cap_len > 0) {
        size_t n = cap_len < sizeof(g_host_cap_src) - 1 ? cap_len : sizeof(g_host_cap_src) - 1;
        memcpy(g_host_cap_src, cap_src, n);
        g_host_cap_src[n] = '\0';
    }
    if (aud_src && aud_len > 0) {
        size_t n = aud_len < sizeof(g_host_aud_src) - 1 ? aud_len : sizeof(g_host_aud_src) - 1;
        memcpy(g_host_aud_src, aud_src, n);
        g_host_aud_src[n] = '\0';
    }
    [g_tlock unlock];
}

void geyser_cli_telemetry_tick(float fps, float host_encode_ms, float rtt_ms,
                               float jitter_ms, float delay_grad_ms,
                               float bitrate_mbps, float loss_pct,
                               uint32_t fec_recovered, uint64_t frames_decoded,
                               uint64_t frames_dropped, uint32_t idr_requests) {
    if (!g_tlock) return;
    [g_tlock lock];
    if (!g_jsonl) {
        [g_tlock unlock];
        return;
    }

    float ft_p50, ft_p95, ft_p99, ft_max;
    float dec_p50, dec_p95, dec_p99, dec_max;
    float reasm_p50, reasm_p95, reasm_p99, reasm_max;
    compute_percentiles(g_ft_ring, g_ft_count, &ft_p50, &ft_p95, &ft_p99, &ft_max);
    compute_percentiles(g_dec_ring, g_dec_count, &dec_p50, &dec_p95, &dec_p99, &dec_max);
    compute_percentiles(g_reasm_ring, g_reasm_count, &reasm_p50, &reasm_p95, &reasm_p99, &reasm_max);
    atomic_store_explicit(&g_last_ft_p99_x10, (uint32_t)(ft_p99 * 10.0f), memory_order_relaxed);

    GeyserAudioStats as;
    GeyserVideoStats vs;
    GeyserInputStats is;
    GeyserAwdlStats aw;
    geyser_cli_audio_get_stats(&as);
    geyser_cli_video_get_stats(&vs);
    geyser_cli_input_get_stats(&is);
    geyser_cli_awdl_get_stats(&aw);

    uint64_t aud_fec_em = atomic_load_explicit(&g_aud_fec_emitted, memory_order_relaxed);
    uint64_t aud_fec_rec = atomic_load_explicit(&g_aud_fec_recovered, memory_order_relaxed);
    uint64_t aud_fec_drop = atomic_load_explicit(&g_aud_fec_dropped, memory_order_relaxed);

    uint64_t now_ms = now_epoch_ms();
    uint64_t elapsed_ms = now_ms >= g_session_start_ms ? (now_ms - g_session_start_ms) : 0;
    int32_t thermal = current_thermal_state();

    char line[2304];
    int n = snprintf(line, sizeof(line),
        "{\"kind\":\"tick\",\"ts_ms\":%llu,\"elapsed_ms\":%llu,"
        "\"fps\":%.2f,\"ft_p50_ms\":%.2f,\"ft_p95_ms\":%.2f,\"ft_p99_ms\":%.2f,\"ft_max_ms\":%.2f,"
        "\"reasm_p50_ms\":%.2f,\"reasm_p99_ms\":%.2f,"
        "\"dec_p50_ms\":%.2f,\"dec_p99_ms\":%.2f,\"dec_max_ms\":%.2f,\"dec_errors\":%llu,"
        "\"frames_decoded\":%llu,\"frames_dropped\":%llu,\"idr_requests\":%u,"
        "\"present_count\":%llu,\"present_skips\":%llu,\"metal_gpu_ms\":%.2f,"
        "\"metalfx_active\":%s,\"ane_fg_ready\":%s,\"ane_fg_interp\":%llu,\"ane_fg_bypass\":%llu,"
        "\"ane_fg_errors\":%llu,\"ane_fg_ms\":%.2f,"
        "\"host_cap_ms\":%.2f,\"host_enc_ms\":%.2f,\"host_pace_ms\":%.2f,\"host_max_frame_kb\":%u,"
        "\"host_cap_src\":\"%s\",\"host_aud_src\":\"%s\","
        "\"host_idr_client\":%llu,\"host_idr_static\":%llu,"
        "\"host_audio_trims\":%llu,\"host_audio_silent\":%llu,\"host_wgc_fallbacks\":%llu,"
        "\"rtt_ms\":%.2f,\"jitter_ms\":%.2f,\"delay_grad_ms\":%.2f,"
        "\"bitrate_mbps\":%.2f,\"loss_pct\":%.2f,\"fec_recovered\":%u,"
        "\"audio_pkts\":%llu,\"audio_buf_ms\":%.1f,\"audio_cb_frames\":%u,"
        "\"audio_underruns\":%llu,\"audio_overruns\":%llu,\"audio_priming\":%llu,\"audio_ppm\":%d,"
        "\"audio_fec_emitted\":%llu,\"audio_fec_recovered\":%llu,\"audio_fec_dropped\":%llu,"
        "\"in_pushed\":%llu,\"in_coalesced\":%llu,\"in_dropped\":%llu,\"in_q_depth\":%u,\"cursor_changes\":%llu,"
        "\"awdl_up\":%s,\"awdl_running\":%s,\"awdl_suppressed\":%s,\"awdl_sudo_err\":%s,\"awdl_redowns\":%llu,"
        "\"thermal\":%d}\n",
        (unsigned long long)now_ms, (unsigned long long)elapsed_ms,
        fps, ft_p50, ft_p95, ft_p99, ft_max,
        reasm_p50, reasm_p99,
        dec_p50, dec_p99, dec_max, (unsigned long long)vs.decode_errors,
        (unsigned long long)frames_decoded, (unsigned long long)frames_dropped, idr_requests,
        (unsigned long long)vs.present_count, (unsigned long long)vs.present_skips,
        (double)vs.metal_gpu_us_last / 1000.0,
        vs.metalfx_active ? "true" : "false", vs.ane_fg_ready ? "true" : "false",
        (unsigned long long)vs.ane_fg_interpolated, (unsigned long long)vs.ane_fg_bypassed,
        (unsigned long long)vs.ane_fg_errors, (double)vs.ane_fg_us_last / 1000.0,
        g_host_cap_ms, host_encode_ms, g_host_pace_ms, g_host_max_frame_kb,
        g_host_cap_src, g_host_aud_src,
        (unsigned long long)g_host_idr_client, (unsigned long long)g_host_idr_static,
        (unsigned long long)g_host_audio_trims, (unsigned long long)g_host_audio_silent,
        (unsigned long long)g_host_wgc_fallbacks,
        rtt_ms, jitter_ms, delay_grad_ms,
        bitrate_mbps, loss_pct, fec_recovered,
        (unsigned long long)as.packets_in, (double)as.buffered_ms_x10 / 10.0, as.cb_frames,
        (unsigned long long)as.underruns, (unsigned long long)as.overruns,
        (unsigned long long)as.priming_cycles, as.resample_ppm,
        (unsigned long long)aud_fec_em, (unsigned long long)aud_fec_rec, (unsigned long long)aud_fec_drop,
        (unsigned long long)is.events_pushed, (unsigned long long)is.events_coalesced,
        (unsigned long long)is.events_dropped, is.queue_depth, (unsigned long long)is.cursor_changes,
        aw.awdl_up ? "true" : "false", aw.awdl_running ? "true" : "false",
        aw.suppressed ? "true" : "false", aw.sudo_unavailable ? "true" : "false",
        (unsigned long long)aw.re_down_count,
        thermal);

    if (n > 0 && (size_t)n < sizeof(line)) {
        fwrite(line, 1, (size_t)n, g_jsonl);
        fflush(g_jsonl);

        if (g_live_path[0] != '\0') {
            FILE *lf = fopen(g_live_tmp, "w");
            if (lf) {
                fwrite(line, 1, (size_t)n, lf);
                fclose(lf);
                rename(g_live_tmp, g_live_path);
            }
        }
    }
    [g_tlock unlock];
}

void geyser_cli_telemetry_stop(uint64_t frames_decoded, uint64_t frames_dropped,
                               uint32_t fec_recovered, uint32_t idr_requests) {
    if (!g_tlock) return;
    [g_tlock lock];
    if (g_jsonl) {
        GeyserAudioStats as;
        GeyserVideoStats vs;
        GeyserInputStats is;
        GeyserAwdlStats aw;
        geyser_cli_audio_get_stats(&as);
        geyser_cli_video_get_stats(&vs);
        geyser_cli_input_get_stats(&is);
        geyser_cli_awdl_get_stats(&aw);
        uint64_t now_ms = now_epoch_ms();
        uint64_t dur_ms = now_ms >= g_session_start_ms ? (now_ms - g_session_start_ms) : 0;
        fprintf(g_jsonl,
            "{\"kind\":\"session_end\",\"ts_ms\":%llu,\"duration_ms\":%llu,"
            "\"frames_decoded\":%llu,\"frames_dropped\":%llu,\"fec_recovered\":%u,\"idr_requests\":%u,"
            "\"present_count\":%llu,\"present_skips\":%llu,\"decode_errors\":%llu,"
            "\"ane_fg_interp\":%llu,\"ane_fg_bypass\":%llu,\"ane_fg_errors\":%llu,"
            "\"audio_pkts\":%llu,\"audio_underruns\":%llu,\"audio_overruns\":%llu,\"audio_priming\":%llu,"
            "\"in_pushed\":%llu,\"in_dropped\":%llu,"
            "\"awdl_up\":%s,\"awdl_suppressed\":%s,\"awdl_sudo_err\":%s,\"awdl_redowns\":%llu}\n",
            (unsigned long long)now_ms, (unsigned long long)dur_ms,
            (unsigned long long)frames_decoded, (unsigned long long)frames_dropped,
            fec_recovered, idr_requests,
            (unsigned long long)vs.present_count, (unsigned long long)vs.present_skips,
            (unsigned long long)vs.decode_errors,
            (unsigned long long)vs.ane_fg_interpolated, (unsigned long long)vs.ane_fg_bypassed,
            (unsigned long long)vs.ane_fg_errors,
            (unsigned long long)as.packets_in, (unsigned long long)as.underruns,
            (unsigned long long)as.overruns, (unsigned long long)as.priming_cycles,
            (unsigned long long)is.events_pushed, (unsigned long long)is.events_dropped,
            aw.awdl_up ? "true" : "false", aw.suppressed ? "true" : "false",
            aw.sudo_unavailable ? "true" : "false", (unsigned long long)aw.re_down_count);
        fclose(g_jsonl);
        g_jsonl = NULL;
    }
    [g_tlock unlock];
}

uint32_t geyser_cli_telemetry_last_ft_p99_x10(void) {
    return atomic_load_explicit(&g_last_ft_p99_x10, memory_order_relaxed);
}

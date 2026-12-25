#ifndef GEYSER_TELEMETRY_INTERNAL_H
#define GEYSER_TELEMETRY_INTERNAL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t packets_in;
    uint64_t underruns;
    uint64_t overruns;
    uint64_t priming_cycles;
    uint32_t buffered_ms_x10;
    int32_t  resample_ppm;
    uint32_t cb_frames;
} GeyserAudioStats;

typedef struct {
    uint64_t present_count;
    uint64_t present_skips;
    uint64_t decode_errors;
    uint32_t decode_us_last;
    uint32_t decode_us_max;
    uint32_t metal_gpu_us_last;
    int32_t  metalfx_active;
    int32_t  ane_fg_ready;
    uint64_t ane_fg_interpolated;
    uint64_t ane_fg_bypassed;
    uint64_t ane_fg_errors;
    uint32_t ane_fg_us_last;
} GeyserVideoStats;

typedef struct {
    uint64_t events_pushed;
    uint64_t events_coalesced;
    uint64_t events_dropped;
    uint64_t cursor_changes;
    uint32_t queue_depth;
} GeyserInputStats;

typedef struct {
    int32_t  awdl_up;
    int32_t  awdl_running;
    int32_t  policy_enabled;
    int32_t  suppressed;
    int32_t  sudo_unavailable;
    uint64_t re_down_count;
} GeyserAwdlStats;

void geyser_cli_audio_get_stats(GeyserAudioStats *out);
void geyser_cli_video_get_stats(GeyserVideoStats *out);
void geyser_cli_input_get_stats(GeyserInputStats *out);
void geyser_cli_awdl_get_stats(GeyserAwdlStats *out);

#ifdef __cplusplus
}
#endif

#endif // GEYSER_TELEMETRY_INTERNAL_H

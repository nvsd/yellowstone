#ifndef GEYSER_CLIENT_BRIDGE_H
#define GEYSER_CLIENT_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Thread & socket QoS (fixes Steam's thread priority failure + enables Wi-Fi WMM Video AC_VI!)
void    geyser_cli_elevate_thread(int32_t realtime);
int32_t geyser_cli_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video);
int32_t geyser_cli_tune_tcp_socket(int32_t fd);
int32_t geyser_cli_set_udp_broadcast(int32_t fd, int32_t enable);
// Enumerates active IPv4 interface directed broadcast addresses (big-endian IPv4 u32).
int32_t geyser_cli_list_broadcast_addrs(uint32_t *out_ips_be, uint32_t max_count);
// Queries the primary macOS display's native pixel dimensions and max refresh rate.
int32_t geyser_cli_native_display_mode(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz);
// Probes macOS Wi-Fi / AWDL (awdl0) / Tailscale (utun 100.64.0.0/10) network health into UTF-8 JSON.
int32_t geyser_cli_probe_network_health(uint8_t *out_json, size_t cap);
// Stream-scoped AWDL (awdl0) suppression (active only while streaming; restores `awdl0 up` on stop/quit).
void    geyser_cli_set_awdl_policy(int32_t enabled);
void    geyser_cli_set_awdl_suppressed(int32_t suppress);

// VideoToolbox Hardware Decoder (H.264 / HEVC / HEVC 10-bit HDR) + Zero-Copy Metal Renderer
// codec: 1 = H.264, 2 = HEVC, 3 = HEVC 10-bit HDR
int32_t geyser_cli_video_init(uint32_t width, uint32_t height, uint32_t codec,
                              int32_t hdr_enabled, int32_t cas_sharpening);
void    geyser_cli_video_shutdown(void);
void    geyser_cli_video_set_sharpening(int32_t enabled);
void    geyser_cli_video_set_occluded(int32_t occluded);
void    geyser_cli_video_set_full_range(int32_t full_range);

// Apple Silicon AI features (MetalFX Spatial Scaler, ANE Low-Latency Frame-Gen)
void    geyser_cli_ai_set_upscale(int32_t enabled);
int32_t geyser_cli_ai_get_upscale(void);
void    geyser_cli_ai_set_framegen(int32_t enabled);
int32_t geyser_cli_ai_get_framegen(void);

// High-resolution session flight recorder (~/Library/Logs/Geyser/session-*.jsonl & live.json)
void     geyser_cli_telemetry_start(const uint8_t *host_utf8, size_t host_len,
                                    uint32_t width, uint32_t height, uint32_t fps,
                                    const uint8_t *codec_utf8, size_t codec_len,
                                    int32_t hdr_active);
void     geyser_cli_telemetry_record_frame(float frametime_ms, float decode_ms);
void     geyser_cli_telemetry_tick(float fps, float host_encode_ms, float rtt_ms,
                                   float jitter_ms, float delay_grad_ms,
                                   float bitrate_mbps, float loss_pct,
                                   uint32_t fec_recovered, uint64_t frames_decoded,
                                   uint64_t frames_dropped, uint32_t idr_requests);
void     geyser_cli_telemetry_stop(uint64_t frames_decoded, uint64_t frames_dropped,
                                   uint32_t fec_recovered, uint32_t idr_requests);
void     geyser_cli_telemetry_record_reasm(float reasm_wait_ms,
                                           uint64_t audio_fec_emitted,
                                           uint64_t audio_fec_recovered,
                                           uint64_t audio_fec_dropped);
void     geyser_cli_telemetry_record_host(float host_capture_ms, float host_pace_ms,
                                          uint32_t host_max_frame_kb,
                                          uint64_t host_idr_client, uint64_t host_idr_static,
                                          uint64_t host_audio_trims, uint64_t host_audio_silent,
                                          uint64_t host_wgc_fallbacks,
                                          const uint8_t *cap_src, size_t cap_len,
                                          const uint8_t *aud_src, size_t aud_len);
uint32_t geyser_cli_telemetry_last_ft_p99_x10(void);

// Decodes one complete Annex-B access unit via Apple Silicon VideoToolbox and presents zero-copy
// via CVMetalTextureCache -> CAMetalLayer (if a stream window is open).
// Returns 0 on success, <0 on decode error (caller should request IDR keyframe).
int32_t geyser_cli_video_decode_annexb(const uint8_t *annexb, size_t len,
                                       int32_t is_keyframe, uint64_t pts_us,
                                       uint32_t *out_decode_us,
                                       uint32_t *out_width,
                                       uint32_t *out_height);
uint64_t geyser_cli_video_decoded_frames(void);

// CoreAudio HAL low-latency stereo output (48kHz)
int32_t geyser_cli_audio_init(uint32_t target_latency_ms);
void    geyser_cli_audio_shutdown(void);
void    geyser_cli_audio_push_i16(const int16_t *samples, size_t sample_count);
void    geyser_cli_audio_set_muted(int32_t muted);

// Native macOS Input Queue (Cocoa keyboard/mouse/trackpad + GameController.framework -> Blood UDP sender)
// Event kinds match geyser_core.input.EVT_* (1=Key, 2=MouseRel, 3=MouseAbs, 4=MouseBtn, 5=MouseWheel, 6=Gamepad, 8=ReleaseAll)
int32_t geyser_cli_input_pop(uint32_t *out_kind, uint32_t *out_flags,
                             uint32_t *out_a, uint32_t *out_b, uint32_t *out_c);
void    geyser_cli_input_set_pointer_lock(int32_t locked);
void    geyser_cli_input_set_natural_scroll(int32_t translate_natural);
void    geyser_cli_input_apply_rumble(uint8_t idx, uint8_t large_motor, uint8_t small_motor);
void    geyser_cli_input_set_cursor(int32_t visible, int32_t system_cursor,
                                    int32_t w, int32_t h, int32_t hx, int32_t hy,
                                    const uint8_t *rgba, size_t rgba_len);
void    geyser_cli_input_start_gamepads(void);
void    geyser_cli_input_stop_gamepads(void);

// Clipboard sync (NSPasteboard)
int32_t geyser_cli_clipboard_poll(uint64_t *io_change_count, uint8_t *out_utf8, size_t cap);
void    geyser_cli_clipboard_set(const uint8_t *utf8, size_t len);

// Native macOS App UI Bridge (AppKit + Metal Stream Window + Sidebar Library + HUD + MenuBarExtra)
// UI -> Blood command kinds:
//   1 = ConnectHost (arg_str = "ip:port", arg_str2 = "pin")
//   2 = LaunchGame  (arg_u32 = app_id)
//   3 = StopStream
//   4 = RescanLan
//   5 = SendWol     (arg_str = "mac_address")
//   6 = UpdateSettings (arg_str = JSON StreamConfig)
//   7 = QuitApp
//   8 = AutoRecommend (re-probe host monitor modes + LAN ping)
int32_t geyser_cli_ui_init(const uint8_t *initial_diag_json, size_t diag_len);
void    geyser_cli_ui_run_main_loop(void);
void    geyser_cli_ui_request_quit(void);

int32_t geyser_cli_ui_pop_command(uint32_t *out_kind, uint32_t *out_arg_u32,
                                  uint8_t *out_str1, size_t str1_cap, uint32_t *out_str1_len,
                                  uint8_t *out_str2, size_t str2_cap, uint32_t *out_str2_len);

// Blood -> UI state updates (thread-safe; marshaled to main thread via dispatch_async)
void    geyser_cli_ui_set_hosts_json(const uint8_t *json, size_t len);
void    geyser_cli_ui_set_library_json(const uint8_t *json, size_t len);
void    geyser_cli_ui_set_recommendation_json(const uint8_t *json, size_t len);
void    geyser_cli_ui_set_settings_json(const uint8_t *json, size_t len);
void    geyser_cli_ui_set_artwork_file(uint32_t app_id, const uint8_t *path, size_t path_len);
void    geyser_cli_ui_set_connection_state(int32_t state, const uint8_t *status_utf8, size_t len);
void    geyser_cli_ui_prompt_pin(const uint8_t *host_name, size_t name_len,
                                 const uint8_t *host_addr, size_t addr_len);
void    geyser_cli_ui_open_stream_window(const uint8_t *title, size_t title_len,
                                         uint32_t width, uint32_t height, uint32_t fps,
                                         int32_t hdr_active);
void    geyser_cli_ui_close_stream_window(void);
int32_t geyser_cli_ui_stream_should_stop(void);
// Pops a debounced post-drag stream window resize (mod-2 pixels) for Single-App Mode. Returns 1 if pending.
int32_t geyser_cli_ui_pop_pending_resize(uint32_t *out_w, uint32_t *out_h);
void    geyser_cli_ui_update_hud(float fps, float host_encode_ms, float rtt_ms,
                                 float decode_ms, float bitrate_mbps, float loss_pct,
                                 uint32_t fec_recovered, uint64_t dropped_frames,
                                 uint32_t width, uint32_t height,
                                 const uint8_t *codec_utf8, size_t codec_len,
                                 float last_frametime_ms);

#ifdef __cplusplus
}
#endif

#endif // GEYSER_CLIENT_BRIDGE_H

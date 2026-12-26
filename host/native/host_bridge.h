#ifndef GEYSER_HOST_BRIDGE_H
#define GEYSER_HOST_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Platform lifecycle & system info
int32_t geyser_host_init(void);
void    geyser_host_shutdown(void);
void    geyser_host_elevate_thread(int32_t realtime);
int32_t geyser_host_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video);
int32_t geyser_host_tune_tcp_socket(int32_t fd);
int32_t geyser_host_set_udp_broadcast(int32_t fd, int32_t enable);
int32_t geyser_host_wait_sockets(int32_t fd1, int32_t fd2, int32_t timeout_ms);

// Host metadata (fills UTF-8 NUL-terminated string, returns byte length written)
int32_t geyser_host_get_hostname(uint8_t *out, size_t cap);
int32_t geyser_host_get_os_name(uint8_t *out, size_t cap);
int32_t geyser_host_get_gpu_name(uint8_t *out, size_t cap);
int32_t geyser_host_get_mac_address(uint8_t *out, size_t cap);
int32_t geyser_host_get_steam_path(uint8_t *out, size_t cap);
int32_t geyser_host_has_vigem(void);

// Display mode management (aspect-ratio & refresh-rate matching + safe restore)
int32_t geyser_host_get_display_mode(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t *out_hdr);
int32_t geyser_host_list_display_modes(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t max_modes);
int32_t geyser_host_match_display_mode(uint32_t req_w, uint32_t req_h, uint32_t req_hz, int32_t enable_match,
                                       uint32_t *actual_w, uint32_t *actual_h, uint32_t *actual_hz);
void    geyser_host_restore_display_mode(void);

// Video capture + hardware encode pipeline
// codec: 1 = H.264, 2 = HEVC, 3 = HEVC 10-bit HDR
// capture_mode: 0 = default (Windows DXGI desktop / macOS interactive 120Hz scene), 1 = real desktop capture
int32_t geyser_host_video_start(uint32_t width, uint32_t height, uint32_t fps,
                                uint32_t codec, uint32_t bitrate_kbps, uint32_t capture_mode);
void    geyser_host_video_stop(void);
void    geyser_host_video_set_bitrate(uint32_t bitrate_kbps);
void    geyser_host_video_force_keyframe(void);
int32_t geyser_host_video_encoder_name(uint8_t *out, size_t cap);
uint32_t geyser_host_video_actual_codec(void);
int32_t geyser_host_video_is_full_range(void);

// Captures and hardware-encodes one Annex-B frame into `out_buf` (capacity `out_cap`).
// Returns encoded byte length (>0), 0 if no new frame yet, or <0 on fatal error.
// Sets *out_is_keyframe (1/0), *out_capture_us, *out_encode_us.
int32_t geyser_host_video_encode_frame(uint8_t *out_buf, size_t out_cap,
                                       uint32_t *out_is_keyframe,
                                       uint32_t *out_capture_us,
                                       uint32_t *out_encode_us);

// Cursor state polling (returns 1 if cursor changed since last call, 0 if unchanged)
int32_t geyser_host_poll_cursor(uint64_t *out_id, int32_t *out_visible,
                                int32_t *out_system_cursor,
                                int32_t *out_w, int32_t *out_h,
                                int32_t *out_hx, int32_t *out_hy,
                                uint8_t *out_rgba, size_t rgba_cap,
                                uint32_t *out_rgba_len);

// Audio capture (WASAPI loopback on Windows / synth interactive audio on macOS)
int32_t geyser_host_audio_start(int32_t mute_host_speakers);
void    geyser_host_audio_stop(void);
// Reads up to `max_samples` interleaved stereo i16 samples (48kHz, 2ch). Returns sample count.
int32_t geyser_host_audio_read_i16(int16_t *out_samples, size_t max_samples);

// Input injection (Win32 SendInput + ViGEmBus on Windows / interactive scene feedback on macOS)
void    geyser_host_inject_key(uint16_t scancode, uint16_t vk, int32_t down, int32_t extended);
void    geyser_host_inject_mouse_rel(int32_t dx, int32_t dy);
void    geyser_host_inject_mouse_abs(uint32_t norm_x_65535, uint32_t norm_y_65535);
void    geyser_host_inject_mouse_btn(uint8_t button, int32_t down);
void    geyser_host_inject_mouse_wheel(int32_t wheel_y, int32_t wheel_x);
void    geyser_host_inject_gamepad(uint8_t idx, uint16_t buttons, uint8_t lt, uint8_t rt,
                                   int16_t lx, int16_t ly, int16_t rx, int16_t ry);
void    geyser_host_inject_release_all(void);
// Polls pending gamepad rumble from ViGEmBus (returns 1 if new rumble values available)
int32_t geyser_host_poll_rumble(uint8_t *out_idx, uint8_t *out_large, uint8_t *out_small);

// Steam game launch, single-app seamless window targeting, & clipboard sync & tray status
int32_t geyser_host_launch_steam_game(uint32_t app_id);
// Configures single-app per-window WGC GPU capture + per-process WASAPI audio loopback.
// When single_app_mode == 0 or app_id <= 1, streams full desktop / virtual display.
int32_t geyser_host_set_target_app(uint32_t app_id, const uint8_t *install_dir_utf8, size_t len,
                                   int32_t single_app_mode);
// Resizes the currently targeted single-app game window's client area (mod-2 pixels).
int32_t geyser_host_resize_target_window(uint32_t width, uint32_t height);
// Gracefully closes the currently targeted single-app game window (WM_CLOSE) on intentional Mac exit.
void    geyser_host_close_target_app(void);
// Reads lock-free native capture/audio health counters for host flight recorder & pong telemetry.
void    geyser_host_get_telemetry(int32_t *out_wgc_active, int32_t *out_process_audio,
                                  uint32_t *out_target_pid, uint64_t *out_audio_trims,
                                  uint64_t *out_audio_silent_pkts, uint64_t *out_wgc_fallbacks);
// Writes/appends one UTF-8 telemetry line to a log file (truncate=1 overwrites, truncate=0 appends).
void    geyser_host_log_write(const uint8_t *path_utf8, size_t path_len,
                              const uint8_t *line_utf8, size_t line_len, int32_t truncate);
int32_t geyser_host_clipboard_poll(uint64_t *io_seq, uint8_t *out_utf8, size_t cap);
void    geyser_host_clipboard_set(const uint8_t *utf8, size_t len);
void    geyser_host_tray_status(const uint8_t *utf8_status, size_t len);

#ifdef __cplusplus
}
#endif

#endif // GEYSER_HOST_BRIDGE_H

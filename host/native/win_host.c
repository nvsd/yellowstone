// Native Windows 10/11 Host Driver for Geyser (Blood Streaming Suite)
//
// Implements:
//   - DXGI Desktop Duplication (IDXGIOutputDuplication + ID3D11Device) with ACCESS_LOST recovery
//     and hardware cursor bitmap/hotspot/visibility capture
//   - Windows Media Foundation Hardware H.264 / HEVC Encoder MFT (NVENC / AMD AMF / Intel QuickSync)
//     with CODECAPI_AVLowLatencyMode, zero B-frames, live dynamic bitrate, and instant forced IDR
//   - WASAPI Loopback 48kHz stereo audio capture + optional host speaker mute/restore
//   - Win32 SendInput (hardware scan codes, unaccelerated relative mouse, virtual-desktop abs, hi-res wheel)
//   - Native ViGEmBus Xbox 360 Virtual Controller IOCTL driver + rumble notification bridge
//   - Display mode aspect-ratio/refresh-rate matching (ChangeDisplaySettingsExW) with crash-safe disk restore
//   - Windows Registry Steam discovery, steam://rungameid launcher, WoL MAC detection, Clipboard, System Tray,
//     MMCSS ("Games" / "Pro Audio"), timeBeginPeriod(1), and WMM DSCP Video QoS socket tuning.

#ifdef _WIN32

#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#define COBJMACROS
#define INITGUID
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <winioctl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <mmsystem.h>
#include <avrt.h>
#include <iphlpapi.h>
#include <setupapi.h>
#include <d3d10_1.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <strmif.h>
#include <codecapi.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <endpointvolume.h>
#include <mmreg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "host_bridge.h"

// No Windows SDK import library exports these Core Audio / KS / MF GUIDs for C callers.
const CLSID CLSID_MMDeviceEnumerator = { 0xBCDE0395, 0xE52F, 0x467C, { 0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E } };
const IID IID_IMMDeviceEnumerator = { 0xA95664D2, 0x9614, 0x4F35, { 0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6 } };
const IID IID_IAudioClient = { 0x1CB9AD4C, 0xDBFA, 0x4C32, { 0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2 } };
const IID IID_IAudioCaptureClient = { 0xC8ADBD64, 0xE71E, 0x48A0, { 0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17 } };
const IID IID_IAudioEndpointVolume = { 0x5CDF2C82, 0x841E, 0x4546, { 0x97, 0x22, 0x0C, 0xF7, 0x40, 0x78, 0x22, 0x9A } };
static const GUID GEYSER_SUBTYPE_IEEE_FLOAT = { 0x00000003, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 } };
static const GUID GEYSER_SUBTYPE_PCM = { 0x00000001, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 } };

// -----------------------------------------------------------------------------
// Helpers & Globals
// -----------------------------------------------------------------------------

static LARGE_INTEGER g_qpc_freq;
static int g_initialized = 0;

static uint64_t now_us_qpc(void) {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return (uint64_t)((t.QuadPart * 1000000LL) / g_qpc_freq.QuadPart);
}

static int32_t copy_str_out(const char *src, uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
    size_t n = src ? strlen(src) : 0;
    if (n >= cap) n = cap - 1;
    if (n > 0) memcpy(out, src, n);
    out[n] = '\0';
    return (int32_t)n;
}

static int32_t copy_wstr_utf8_out(const wchar_t *wsrc, uint8_t *out, size_t cap) {
    if (!out || cap == 0 || !wsrc) return 0;
    int needed = WideCharToMultiByte(CP_UTF8, 0, wsrc, -1, (char *)out, (int)cap, NULL, NULL);
    if (needed <= 0) {
        out[0] = '\0';
        return 0;
    }
    return (int32_t)(needed - 1);
}

// -----------------------------------------------------------------------------
// Display Mode Matching, Virtual Display Auto-Targeting & Crash-Safe Restore
// -----------------------------------------------------------------------------

static DEVMODEW g_saved_devmode;
static wchar_t g_saved_dev_name[32] = {0};
static int g_display_switched = 0;

// Active capture display metadata (auto-targets Windows Virtual Display Driver when active,
// otherwise stays cleanly on the primary physical monitor!)
static wchar_t g_capture_dev_name[32] = {0};
static int g_capture_is_virtual = 0;
static RECT g_capture_rect = { 0, 0, 0, 0 };

static int wcs_contains_ci(const wchar_t *hay, const wchar_t *needle) {
    if (!hay || !needle || !needle[0]) return 0;
    size_t nlen = wcslen(needle);
    for (const wchar_t *p = hay; *p; p++) {
        if (_wcsnicmp(p, needle, nlen) == 0) return 1;
    }
    return 0;
}

static int is_virtual_display_string(const wchar_t *dev_str) {
    return wcs_contains_ci(dev_str, L"Virtual Display")
        || wcs_contains_ci(dev_str, L"MttVDD")
        || wcs_contains_ci(dev_str, L"SudoVDA")
        || wcs_contains_ci(dev_str, L"IddSample")
        || wcs_contains_ci(dev_str, L"Indirect Display")
        || wcs_contains_ci(dev_str, L"Parsec Virtual")
        || wcs_contains_ci(dev_str, L"VDD by MTT");
}

// Selects the best active Windows display: prefers an active Virtual Display Driver (for
// edge-to-edge 16:10 MacBook fullscreen without disturbing physical monitors), else primary monitor.
static void refresh_target_display(void) {
    wchar_t primary_name[32] = {0};
    wchar_t virtual_name[32] = {0};
    DISPLAY_DEVICEW dd;
    for (DWORD i = 0; ; i++) {
        ZeroMemory(&dd, sizeof(dd));
        dd.cb = sizeof(dd);
        if (!EnumDisplayDevicesW(NULL, i, &dd, 0)) break;
        if (!(dd.StateFlags & DISPLAY_DEVICE_ACTIVE)) continue;
        if (dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) {
            wcsncpy(primary_name, dd.DeviceName, 31);
        }
        if (!virtual_name[0] && is_virtual_display_string(dd.DeviceString)) {
            wcsncpy(virtual_name, dd.DeviceName, 31);
        }
    }

    if (virtual_name[0]) {
        wcsncpy(g_capture_dev_name, virtual_name, 31);
        g_capture_is_virtual = 1;
    } else if (primary_name[0]) {
        wcsncpy(g_capture_dev_name, primary_name, 31);
        g_capture_is_virtual = 0;
    } else {
        g_capture_dev_name[0] = L'\0';
        g_capture_is_virtual = 0;
    }

    DEVMODEW dm;
    ZeroMemory(&dm, sizeof(dm));
    dm.dmSize = sizeof(dm);
    LPCWSTR target = g_capture_dev_name[0] ? g_capture_dev_name : NULL;
    if (EnumDisplaySettingsExW(target, ENUM_CURRENT_SETTINGS, &dm, 0)) {
        g_capture_rect.left = dm.dmPosition.x;
        g_capture_rect.top = dm.dmPosition.y;
        g_capture_rect.right = dm.dmPosition.x + (LONG)dm.dmPelsWidth;
        g_capture_rect.bottom = dm.dmPosition.y + (LONG)dm.dmPelsHeight;
    }
}

static LPCWSTR active_display_name(void) {
    if (!g_capture_dev_name[0]) refresh_target_display();
    return g_capture_dev_name[0] ? g_capture_dev_name : NULL;
}

static void get_saved_display_path(wchar_t *path_out, size_t cap_chars) {
    wchar_t appdata[MAX_PATH] = {0};
    if (SUCCEEDED(SHGetFolderPathW(NULL, CSIDL_LOCAL_APPDATA, NULL, 0, appdata))) {
        swprintf(path_out, cap_chars, L"%s\\Geyser", appdata);
        CreateDirectoryW(path_out, NULL);
        swprintf(path_out, cap_chars, L"%s\\Geyser\\saved_display.bin", appdata);
    } else {
        wcsncpy(path_out, L"geyser_saved_display.bin", cap_chars - 1);
    }
}

static void recover_crashed_display_mode_if_any(void) {
    wchar_t path[MAX_PATH] = {0};
    get_saved_display_path(path, MAX_PATH);
    FILE *f = _wfopen(path, L"rb");
    if (!f) return;
    DEVMODEW dm;
    if (fread(&dm, 1, sizeof(dm), f) == sizeof(dm) && dm.dmSize == sizeof(DEVMODEW)) {
        ChangeDisplaySettingsExW(NULL, &dm, NULL, CDS_UPDATEREGISTRY, NULL);
    }
    fclose(f);
    DeleteFileW(path);
}

int32_t geyser_host_get_display_mode(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t *out_hdr) {
    refresh_target_display();
    DEVMODEW dm;
    ZeroMemory(&dm, sizeof(dm));
    dm.dmSize = sizeof(dm);
    if (!EnumDisplaySettingsExW(active_display_name(), ENUM_CURRENT_SETTINGS, &dm, 0)) {
        return -1;
    }
    if (out_w) *out_w = dm.dmPelsWidth;
    if (out_h) *out_h = dm.dmPelsHeight;
    if (out_hz) *out_hz = dm.dmDisplayFrequency > 0 ? dm.dmDisplayFrequency : 60;
    if (out_hdr) *out_hdr = (dm.dmBitsPerPel >= 32) ? 1 : 0;
    return 0;
}

int32_t geyser_host_list_display_modes(uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz, uint32_t max_modes) {
    if (!out_w || !out_h || !out_hz || max_modes == 0) return 0;
    refresh_target_display();
    LPCWSTR dev_name = active_display_name();
    uint32_t count = 0;
    DEVMODEW cand;
    for (DWORD idx = 0; ; idx++) {
        ZeroMemory(&cand, sizeof(cand));
        cand.dmSize = sizeof(cand);
        if (!EnumDisplaySettingsExW(dev_name, idx, &cand, 0)) break;
        if (cand.dmBitsPerPel < 32 || cand.dmPelsWidth < 1280 || cand.dmPelsHeight < 720) continue;
        uint32_t hz = cand.dmDisplayFrequency > 0 ? cand.dmDisplayFrequency : 60;
        if (hz < 59) continue;

        // Deduplicate by (width, height, hz)
        int dup = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (out_w[i] == cand.dmPelsWidth && out_h[i] == cand.dmPelsHeight && out_hz[i] == hz) {
                dup = 1;
                break;
            }
        }
        if (dup) continue;

        if (count < max_modes) {
            out_w[count] = cand.dmPelsWidth;
            out_h[count] = cand.dmPelsHeight;
            out_hz[count] = hz;
            count++;
        } else {
            // Keep higher-resolution / higher-Hz modes when cap is reached
            uint32_t worst = 0;
            uint64_t worst_score = (uint64_t)out_w[0] * out_h[0] + out_hz[0] * 1000ULL;
            for (uint32_t i = 1; i < count; i++) {
                uint64_t s = (uint64_t)out_w[i] * out_h[i] + out_hz[i] * 1000ULL;
                if (s < worst_score) { worst_score = s; worst = i; }
            }
            uint64_t cur_score = (uint64_t)cand.dmPelsWidth * cand.dmPelsHeight + hz * 1000ULL;
            if (cur_score > worst_score) {
                out_w[worst] = cand.dmPelsWidth;
                out_h[worst] = cand.dmPelsHeight;
                out_hz[worst] = hz;
            }
        }
    }
    return (int32_t)count;
}

int32_t geyser_host_match_display_mode(uint32_t req_w, uint32_t req_h, uint32_t req_hz, int32_t enable_match,
                                       uint32_t *actual_w, uint32_t *actual_h, uint32_t *actual_hz) {
    refresh_target_display();
    LPCWSTR dev_name = active_display_name();
    DEVMODEW cur;
    ZeroMemory(&cur, sizeof(cur));
    cur.dmSize = sizeof(cur);
    if (!EnumDisplaySettingsExW(dev_name, ENUM_CURRENT_SETTINGS, &cur, 0)) {
        return -1;
    }

    if (!enable_match || req_w == 0 || req_h == 0) {
        if (actual_w) *actual_w = cur.dmPelsWidth;
        if (actual_h) *actual_h = cur.dmPelsHeight;
        if (actual_hz) *actual_hz = cur.dmDisplayFrequency;
        return 0;
    }

    // - On a Virtual Display Driver (MttVDD/SudoVDA): match BOTH exact Mac 16:10 resolution & Hz!
    // - On a physical monitor: keep the monitor's native resolution and only match refresh rate
    //   (e.g. 2560x1440 60Hz -> 120Hz) so borderless games never crop or overflow!
    DEVMODEW best = cur;
    double best_score = 1e18;
    int found = 0;

    DEVMODEW cand;
    for (DWORD idx = 0; ; idx++) {
        ZeroMemory(&cand, sizeof(cand));
        cand.dmSize = sizeof(cand);
        if (!EnumDisplaySettingsExW(dev_name, idx, &cand, 0)) break;
        if (cand.dmBitsPerPel < 32) continue;

        double res_pen = 0.0;
        if (g_capture_is_virtual) {
            if (cand.dmPelsWidth < 1280 || cand.dmPelsHeight < 720) continue;
            double dw = (double)cand.dmPelsWidth - (double)req_w;
            double dh = (double)cand.dmPelsHeight - (double)req_h;
            res_pen = (dw < 0 ? -dw : dw) * 2.0 + (dh < 0 ? -dh : dh) * 2.0;
        } else {
            if (cand.dmPelsWidth != cur.dmPelsWidth || cand.dmPelsHeight != cur.dmPelsHeight) continue;
        }

        double hz_diff = (double)cand.dmDisplayFrequency - (double)req_hz;
        // Treat fractional NTSC rates (e.g. 119 Hz for 119.88 Hz when 120 Hz is requested) as a near-exact match
        double hz_pen = (hz_diff < -1.0) ? (-hz_diff * 25.0)
                      : (hz_diff < 0.0)  ? (-hz_diff * 2.0)
                                         : (hz_diff * 5.0);
        double score = res_pen + hz_pen;
        if (score < best_score) {
            best_score = score;
            best = cand;
            found = 1;
        }
    }

    if (found && (best.dmPelsWidth != cur.dmPelsWidth || best.dmPelsHeight != cur.dmPelsHeight ||
                  best.dmDisplayFrequency != cur.dmDisplayFrequency)) {
        if (!g_display_switched) {
            g_saved_devmode = cur;
            wcsncpy(g_saved_dev_name, g_capture_dev_name, 31);
            wchar_t path[MAX_PATH] = {0};
            get_saved_display_path(path, MAX_PATH);
            FILE *f = _wfopen(path, L"wb");
            if (f) {
                fwrite(&g_saved_devmode, 1, sizeof(g_saved_devmode), f);
                fclose(f);
            }
        }
        best.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        if (ChangeDisplaySettingsExW(dev_name, &best, NULL, CDS_FULLSCREEN, NULL) == DISP_CHANGE_SUCCESSFUL) {
            g_display_switched = 1;
            cur = best;
            g_capture_rect.left = cur.dmPosition.x;
            g_capture_rect.top = cur.dmPosition.y;
            g_capture_rect.right = cur.dmPosition.x + (LONG)cur.dmPelsWidth;
            g_capture_rect.bottom = cur.dmPosition.y + (LONG)cur.dmPelsHeight;
        }
    }

    if (actual_w) *actual_w = cur.dmPelsWidth;
    if (actual_h) *actual_h = cur.dmPelsHeight;
    if (actual_hz) *actual_hz = cur.dmDisplayFrequency > 0 ? cur.dmDisplayFrequency : 60;
    return 0;
}

void geyser_host_restore_display_mode(void) {
    if (!g_display_switched) return;
    LPCWSTR dev_name = g_saved_dev_name[0] ? g_saved_dev_name : NULL;
    ChangeDisplaySettingsExW(dev_name, &g_saved_devmode, NULL, 0, NULL);
    g_display_switched = 0;
    g_saved_dev_name[0] = L'\0';
    wchar_t path[MAX_PATH] = {0};
    get_saved_display_path(path, MAX_PATH);
    DeleteFileW(path);
}

// -----------------------------------------------------------------------------
// DXGI Desktop Duplication + GPU VideoProcessor + Media Foundation H.264/HEVC MFT
// -----------------------------------------------------------------------------

#define NV12_POOL_SIZE 3

static ID3D11Device *g_d3d_dev = NULL;
static ID3D11DeviceContext *g_d3d_ctx = NULL;
static IDXGIOutputDuplication *g_dupl = NULL;
static ID3D11Texture2D *g_staging_tex = NULL;

// GPU-side BGRA -> NV12 color conversion & scaling (D3D11 Video Processor)
static ID3D11VideoDevice *g_vid_dev = NULL;
static ID3D11VideoContext *g_vid_ctx = NULL;
static ID3D11VideoProcessorEnumerator *g_vp_enum = NULL;
static ID3D11VideoProcessor *g_vp = NULL;
static ID3D11Texture2D *g_nv12_tex[NV12_POOL_SIZE] = { NULL, NULL, NULL };
static ID3D11VideoProcessorOutputView *g_vp_out_view[NV12_POOL_SIZE] = { NULL, NULL, NULL };
static ID3D11Texture2D *g_nv12_staging = NULL;
static ID3D11Texture2D *g_synth_bgra_tex = NULL;
static uint8_t *g_synth_bgra_buf = NULL;
static uint32_t g_capture_mode = 0;
static uint32_t g_vp_in_w = 0;
static uint32_t g_vp_in_h = 0;
static int g_nv12_slot = 0;
static int g_last_nv12_slot = 0;

// Media Foundation Encoder MFT (supports both Async Hardware MFTs and Sync Software MFTs)
static IMFTransform *g_mft = NULL;
static IMFMediaEventGenerator *g_mft_events = NULL;
static ICodecAPI *g_codec_api = NULL;
static IMFDXGIDeviceManager *g_dxgi_mgr = NULL;
static UINT g_dxgi_reset_token = 0;
static DWORD g_in_stream_id = 0;
static DWORD g_out_stream_id = 0;
static int g_mft_is_async = 0;
static int g_mft_d3d11_aware = 0;
static int g_async_need_input = 0;
static int g_async_have_output = 0;
static int g_async_error = 0;

static uint32_t g_vid_w = 0;
static uint32_t g_vid_h = 0;
static uint32_t g_vid_fps = 60;
static uint32_t g_vid_codec = 2; // Actual negotiated codec: 1 = H.264, 2 = HEVC
static uint32_t g_vid_bitrate = 60000;
static int32_t g_vid_full_range = 0; // BT.709 video range (16..235)
static uint64_t g_frame_index = 0;
static uint64_t g_frames_out = 0;
static int g_has_cached_frame = 0;
static volatile LONG g_force_idr = 1;
static char g_encoder_name[128] = "Windows Media Foundation Hardware Encoder";

// Cursor tracking state extracted from DXGI Desktop Duplication
static CRITICAL_SECTION g_cursor_lock;
static CRITICAL_SECTION g_video_lock;
static volatile LONG g_video_stopping = 0;
static uint64_t g_cursor_seq = 0;
static uint64_t g_cursor_last_polled = 0;
static int32_t g_cursor_visible = 1;
static int32_t g_cursor_w = 0;
static int32_t g_cursor_h = 0;
static int32_t g_cursor_hx = 0;
static int32_t g_cursor_hy = 0;
static uint8_t *g_cursor_rgba = NULL;
static uint32_t g_cursor_rgba_len = 0;

static uint8_t *g_nv12_buf = NULL;
static size_t g_nv12_cap = 0;

static int init_d3d11_device_only(void) {
    if (g_d3d_dev) return 0;
    D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
    D3D_FEATURE_LEVEL out_level;
    UINT flags = D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, flags,
                                   levels, 2, D3D11_SDK_VERSION,
                                   &g_d3d_dev, &out_level, &g_d3d_ctx);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] D3D11CreateDevice failed: 0x%08lx\n", (unsigned long)hr);
        return -1;
    }

    ID3D10Multithread *mt = NULL;
    if (SUCCEEDED(ID3D11Device_QueryInterface(g_d3d_dev, &IID_ID3D10Multithread, (void **)&mt))) {
        ID3D10Multithread_SetMultithreadProtected(mt, TRUE);
        ID3D10Multithread_Release(mt);
    }
    return 0;
}

static int init_dxgi_duplication(void) {
    if (g_dupl) {
        IDXGIOutputDuplication_Release(g_dupl);
        g_dupl = NULL;
    }
    if (init_d3d11_device_only() != 0) return -1;
    refresh_target_display();

    IDXGIDevice *dxgi_dev = NULL;
    IDXGIAdapter *adapter = NULL;
    IDXGIOutput *output = NULL;
    IDXGIOutput1 *output1 = NULL;
    HRESULT hr = ID3D11Device_QueryInterface(g_d3d_dev, &IID_IDXGIDevice, (void **)&dxgi_dev);
    if (FAILED(hr)) return -2;
    hr = IDXGIDevice_GetAdapter(dxgi_dev, &adapter);
    IDXGIDevice_Release(dxgi_dev);
    if (FAILED(hr)) return -3;

    // Match the chosen target display (Virtual Display if active, else primary monitor) across outputs
    IDXGIOutput *fallback_out = NULL;
    for (UINT oi = 0; ; oi++) {
        IDXGIOutput *cand_out = NULL;
        if (IDXGIAdapter_EnumOutputs(adapter, oi, &cand_out) == DXGI_ERROR_NOT_FOUND) break;
        if (!cand_out) continue;
        DXGI_OUTPUT_DESC odesc;
        if (SUCCEEDED(IDXGIOutput_GetDesc(cand_out, &odesc))) {
            if (g_capture_dev_name[0] && _wcsicmp(odesc.DeviceName, g_capture_dev_name) == 0) {
                output = cand_out;
                g_capture_rect = odesc.DesktopCoordinates;
                break;
            }
            if (!fallback_out) {
                fallback_out = cand_out;
                g_capture_rect = odesc.DesktopCoordinates;
                continue;
            }
        }
        IDXGIOutput_Release(cand_out);
    }
    if (!output) {
        output = fallback_out;
    } else if (fallback_out) {
        IDXGIOutput_Release(fallback_out);
    }
    IDXGIAdapter_Release(adapter);
    if (!output) return -4;

    hr = IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput1, (void **)&output1);
    IDXGIOutput_Release(output);
    if (FAILED(hr)) return -5;
    hr = IDXGIOutput1_DuplicateOutput(output1, (IUnknown *)g_d3d_dev, &g_dupl);
    IDXGIOutput1_Release(output1);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] DuplicateOutput failed: 0x%08lx\n", (unsigned long)hr);
        return -6;
    }
    fprintf(stderr, "[win_host] DXGI capture active on %ls (%ldx%ld, %s)\n",
            g_capture_dev_name[0] ? g_capture_dev_name : L"Primary",
            (long)(g_capture_rect.right - g_capture_rect.left),
            (long)(g_capture_rect.bottom - g_capture_rect.top),
            g_capture_is_virtual ? "virtual 16:10 display" : "physical monitor");
    return 0;
}

static void release_video_processor(void) {
    for (int i = 0; i < NV12_POOL_SIZE; i++) {
        if (g_vp_out_view[i]) { ID3D11VideoProcessorOutputView_Release(g_vp_out_view[i]); g_vp_out_view[i] = NULL; }
        if (g_nv12_tex[i]) { ID3D11Texture2D_Release(g_nv12_tex[i]); g_nv12_tex[i] = NULL; }
    }
    if (g_nv12_staging) { ID3D11Texture2D_Release(g_nv12_staging); g_nv12_staging = NULL; }
    if (g_vp) { ID3D11VideoProcessor_Release(g_vp); g_vp = NULL; }
    if (g_vp_enum) { ID3D11VideoProcessorEnumerator_Release(g_vp_enum); g_vp_enum = NULL; }
    if (g_vid_ctx) { ID3D11VideoContext_Release(g_vid_ctx); g_vid_ctx = NULL; }
    if (g_vid_dev) { ID3D11VideoDevice_Release(g_vid_dev); g_vid_dev = NULL; }
    g_vp_in_w = 0;
    g_vp_in_h = 0;
}

static int init_video_processor(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
    release_video_processor();
    if (!g_d3d_dev || !g_d3d_ctx) return -1;

    HRESULT hr = ID3D11Device_QueryInterface(g_d3d_dev, &IID_ID3D11VideoDevice, (void **)&g_vid_dev);
    if (FAILED(hr) || !g_vid_dev) return -2;
    hr = ID3D11DeviceContext_QueryInterface(g_d3d_ctx, &IID_ID3D11VideoContext, (void **)&g_vid_ctx);
    if (FAILED(hr) || !g_vid_ctx) { release_video_processor(); return -3; }

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC cdesc;
    ZeroMemory(&cdesc, sizeof(cdesc));
    cdesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    cdesc.InputWidth = in_w;
    cdesc.InputHeight = in_h;
    cdesc.OutputWidth = out_w;
    cdesc.OutputHeight = out_h;
    cdesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    hr = ID3D11VideoDevice_CreateVideoProcessorEnumerator(g_vid_dev, &cdesc, &g_vp_enum);
    if (FAILED(hr) || !g_vp_enum) { release_video_processor(); return -4; }
    hr = ID3D11VideoDevice_CreateVideoProcessor(g_vid_dev, g_vp_enum, 0, &g_vp);
    if (FAILED(hr) || !g_vp) { release_video_processor(); return -5; }

    // Configure BT.709 color conversion: full-range RGB desktop -> video-range BT.709 NV12
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE in_cs;
    ZeroMemory(&in_cs, sizeof(in_cs));
    in_cs.Usage = 0;
    in_cs.RGB_Range = 0; // Full range 0..255 RGB input
    in_cs.YCbCr_Matrix = 1; // BT.709
    in_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    ID3D11VideoContext_VideoProcessorSetStreamColorSpace(g_vid_ctx, g_vp, 0, &in_cs);

    D3D11_VIDEO_PROCESSOR_COLOR_SPACE out_cs;
    ZeroMemory(&out_cs, sizeof(out_cs));
    out_cs.Usage = 0;
    out_cs.RGB_Range = 0;
    out_cs.YCbCr_Matrix = 1; // BT.709
    out_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    ID3D11VideoContext_VideoProcessorSetOutputColorSpace(g_vid_ctx, g_vp, &out_cs);

    RECT src_rect = { 0, 0, (LONG)in_w, (LONG)in_h };
    RECT dst_rect = { 0, 0, (LONG)out_w, (LONG)out_h };
    ID3D11VideoContext_VideoProcessorSetStreamSourceRect(g_vid_ctx, g_vp, 0, TRUE, &src_rect);
    ID3D11VideoContext_VideoProcessorSetStreamDestRect(g_vid_ctx, g_vp, 0, TRUE, &dst_rect);
    ID3D11VideoContext_VideoProcessorSetOutputTargetRect(g_vid_ctx, g_vp, TRUE, &dst_rect);

    D3D11_TEXTURE2D_DESC ndesc;
    ZeroMemory(&ndesc, sizeof(ndesc));
    ndesc.Width = out_w;
    ndesc.Height = out_h;
    ndesc.MipLevels = 1;
    ndesc.ArraySize = 1;
    ndesc.Format = DXGI_FORMAT_NV12;
    ndesc.SampleDesc.Count = 1;
    ndesc.Usage = D3D11_USAGE_DEFAULT;
    ndesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovdesc;
    ZeroMemory(&ovdesc, sizeof(ovdesc));
    ovdesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    ovdesc.Texture2D.MipSlice = 0;

    for (int i = 0; i < NV12_POOL_SIZE; i++) {
        hr = ID3D11Device_CreateTexture2D(g_d3d_dev, &ndesc, NULL, &g_nv12_tex[i]);
        if (FAILED(hr)) { release_video_processor(); return -6; }
        hr = ID3D11VideoDevice_CreateVideoProcessorOutputView(
            g_vid_dev, (ID3D11Resource *)g_nv12_tex[i], g_vp_enum, &ovdesc, &g_vp_out_view[i]);
        if (FAILED(hr)) { release_video_processor(); return -7; }
    }

    // Staging NV12 texture for software / non-D3D11 MFT fallback (still uses GPU color conversion!)
    ndesc.Usage = D3D11_USAGE_STAGING;
    ndesc.BindFlags = 0;
    ndesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Device_CreateTexture2D(g_d3d_dev, &ndesc, NULL, &g_nv12_staging);

    g_vp_in_w = in_w;
    g_vp_in_h = in_h;
    return 0;
}

static int gpu_convert_bgra_to_nv12(ID3D11Texture2D *desktop_tex, int slot) {
    D3D11_TEXTURE2D_DESC ddesc;
    ID3D11Texture2D_GetDesc(desktop_tex, &ddesc);
    if (!g_vp || g_vp_in_w != ddesc.Width || g_vp_in_h != ddesc.Height) {
        if (init_video_processor(ddesc.Width, ddesc.Height, g_vid_w, g_vid_h) != 0) {
            return -1;
        }
    }

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivdesc;
    ZeroMemory(&ivdesc, sizeof(ivdesc));
    ivdesc.FourCC = 0;
    ivdesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivdesc.Texture2D.MipSlice = 0;
    ivdesc.Texture2D.ArraySlice = 0;

    ID3D11VideoProcessorInputView *in_view = NULL;
    HRESULT hr = ID3D11VideoDevice_CreateVideoProcessorInputView(
        g_vid_dev, (ID3D11Resource *)desktop_tex, g_vp_enum, &ivdesc, &in_view);
    if (FAILED(hr) || !in_view) return -2;

    D3D11_VIDEO_PROCESSOR_STREAM stream;
    ZeroMemory(&stream, sizeof(stream));
    stream.Enable = TRUE;
    stream.pInputSurface = in_view;

    hr = ID3D11VideoContext_VideoProcessorBlt(g_vid_ctx, g_vp, g_vp_out_view[slot], 0, 1, &stream);
    ID3D11VideoProcessorInputView_Release(in_view);
    return SUCCEEDED(hr) ? 0 : -3;
}

// The MFSetAttributeSize/MFSetAttributeRatio helpers in mfapi.h are C++ only.
static HRESULT set_attr_2x32(IMFMediaType *type, const GUID *key, UINT32 hi, UINT32 lo) {
    return IMFMediaType_SetUINT64(type, key, ((UINT64)hi << 32) | lo);
}

static void drain_mf_async_events(void) {
    if (!g_mft_events) return;
    for (;;) {
        IMFMediaEvent *ev = NULL;
        HRESULT hr = IMFMediaEventGenerator_GetEvent(g_mft_events, MF_EVENT_FLAG_NO_WAIT, &ev);
        if (hr == MF_E_NO_EVENTS_AVAILABLE) break;
        if (FAILED(hr) || !ev) {
            g_async_error = 1;
            break;
        }
        MediaEventType met = MEUnknown;
        HRESULT ev_status = S_OK;
        IMFMediaEvent_GetType(ev, &met);
        IMFMediaEvent_GetStatus(ev, &ev_status);
        IMFMediaEvent_Release(ev);
        if (FAILED(ev_status)) {
            fprintf(stderr, "[win_host] MF async event %lu error status: 0x%08lx\n",
                    (unsigned long)met, (unsigned long)ev_status);
            g_async_error = 1;
        }
        if (met == METransformNeedInput) {
            g_async_need_input++;
        } else if (met == METransformHaveOutput) {
            g_async_have_output++;
        } else if (met == MEError) {
            g_async_error = 1;
        }
    }
}

static int annexb_is_keyframe(const uint8_t *data, size_t len, uint32_t codec) {
    size_t i = 0;
    while (i + 4 < len) {
        size_t sc = 0;
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) sc = 3;
        else if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) sc = 4;
        if (sc > 0 && i + sc < len) {
            uint8_t b = data[i + sc];
            if (codec >= 2) {
                uint8_t nt = (b >> 1) & 0x3F;
                if (nt == 19 || nt == 20 || nt == 21 || nt == 32) return 1;
            } else {
                uint8_t nt = b & 0x1F;
                if (nt == 5 || nt == 7) return 1;
            }
            i += sc;
        } else {
            i++;
        }
    }
    return 0;
}

static void apply_codec_api_settings(uint32_t fps, uint32_t bitrate_kbps) {
    if (!g_codec_api) return;
    VARIANT v;
    VariantInit(&v);
    v.vt = VT_BOOL; v.boolVal = VARIANT_TRUE;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVLowLatencyMode, &v);

    v.vt = VT_UI4; v.ulVal = eAVEncCommonRateControlMode_CBR;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonRateControlMode, &v);

    v.vt = VT_UI4; v.ulVal = bitrate_kbps * 1000;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonMeanBitRate, &v);

    v.vt = VT_UI4; v.ulVal = bitrate_kbps * 1000;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonMaxBitRate, &v);

    // Tight low-latency VBV buffer (1.5 frames, capped at 220 KB) so 1440p/4K IDR keyframes
    // never spike past the ~263 KB non-fragmented Wi-Fi MTU limit while allowing high bitrates!
    UINT32 vbv_bytes = (UINT32)(((uint64_t)bitrate_kbps * 1000ULL / 8ULL) * 3ULL / (fps > 0 ? (uint64_t)fps * 2ULL : 120ULL));
    if (vbv_bytes < 65536u) vbv_bytes = 65536u;
    if (vbv_bytes > 220000u) vbv_bytes = 220000u;
    v.vt = VT_UI4; v.ulVal = vbv_bytes;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonBufferSize, &v);

    v.vt = VT_UI4; v.ulVal = 0; // Zero B-frame reorder latency!
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncMPVDefaultBPictureCount, &v);

    // Near-infinite GOP (60s): stops unrequested periodic 200KB keyframe spikes on Wi-Fi!
    // Stream start, UDP punch, and client loss recovery still emit instant on-demand IDRs.
    v.vt = VT_UI4; v.ulVal = (fps > 0 ? fps : 60) * 60;
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncMPVGOPSize, &v);

    v.vt = VT_UI4; v.ulVal = 0; // Fastest low-latency hardware encoder preset
    ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonQualityVsSpeed, &v);
}

static int init_mf_hardware_encoder(uint32_t w, uint32_t h, uint32_t fps, uint32_t codec, uint32_t bitrate_kbps) {
    g_mft_is_async = 0;
    g_mft_d3d11_aware = 0;
    g_in_stream_id = 0;
    g_out_stream_id = 0;
    g_async_need_input = 0;
    g_async_have_output = 0;
    g_async_error = 0;
    g_vid_full_range = 0;

    MFT_REGISTER_TYPE_INFO out_info;
    out_info.guidMajorType = MFMediaType_Video;
    out_info.guidSubtype = (codec >= 2) ? MFVideoFormat_HEVC : MFVideoFormat_H264;
    uint32_t actual_codec = (codec >= 2) ? 2u : 1u;

    IMFActivate **activates = NULL;
    UINT32 count = 0;
    UINT32 flags = MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER;
    HRESULT hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, NULL, &out_info, &activates, &count);
    if (FAILED(hr) || count == 0) {
        // Fallback to H.264 hardware encoder if HEVC MFT is unavailable, then software MFT
        out_info.guidSubtype = MFVideoFormat_H264;
        actual_codec = 1u;
        hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, NULL, &out_info, &activates, &count);
        if (FAILED(hr) || count == 0) {
            flags = MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER;
            hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, NULL, &out_info, &activates, &count);
        }
    }
    if (FAILED(hr) || count == 0) {
        fprintf(stderr, "[win_host] MFTEnumEx found no video encoder MFT (hr=0x%08lx)\n", (unsigned long)hr);
        return -10;
    }

    g_vid_codec = actual_codec;

    // Capture human-readable MFT friendly name (e.g., "NVIDIA HEVC Encoder MFT")
    WCHAR *wname = NULL;
    UINT32 wlen = 0;
    if (SUCCEEDED(IMFActivate_GetAllocatedString(activates[0], &MFT_FRIENDLY_NAME_Attribute, &wname, &wlen)) && wname) {
        copy_wstr_utf8_out(wname, (uint8_t *)g_encoder_name, sizeof(g_encoder_name));
        CoTaskMemFree(wname);
    }

    hr = IMFActivate_ActivateObject(activates[0], &IID_IMFTransform, (void **)&g_mft);
    for (UINT32 i = 0; i < count; i++) IMFActivate_Release(activates[i]);
    CoTaskMemFree(activates);
    if (FAILED(hr) || !g_mft) {
        fprintf(stderr, "[win_host] ActivateObject failed: 0x%08lx\n", (unsigned long)hr);
        return -11;
    }

    // Detect Async MFT & D3D11-awareness, unlock Async MFT before configuring types
    IMFAttributes *mft_attrs = NULL;
    if (SUCCEEDED(IMFTransform_GetAttributes(g_mft, &mft_attrs)) && mft_attrs) {
        UINT32 is_async = 0, d3d11_aware = 0;
        if (SUCCEEDED(IMFAttributes_GetUINT32(mft_attrs, &MF_TRANSFORM_ASYNC, &is_async)) && is_async) {
            g_mft_is_async = 1;
            IMFAttributes_SetUINT32(mft_attrs, &MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
        }
        if (SUCCEEDED(IMFAttributes_GetUINT32(mft_attrs, &MF_SA_D3D11_AWARE, &d3d11_aware)) && d3d11_aware) {
            g_mft_d3d11_aware = 1;
        }
        IMFAttributes_SetUINT32(mft_attrs, &MF_LOW_LATENCY, TRUE);
        IMFAttributes_Release(mft_attrs);
    }

    if (g_mft_is_async) {
        hr = IMFTransform_QueryInterface(g_mft, &IID_IMFMediaEventGenerator, (void **)&g_mft_events);
        if (FAILED(hr) || !g_mft_events) {
            fprintf(stderr, "[win_host] Async MFT missing IMFMediaEventGenerator: 0x%08lx\n", (unsigned long)hr);
            return -14;
        }
    }

    // Query stream IDs (E_NOTIMPL means fixed 0 / 0)
    DWORD in_id = 0, out_id = 0;
    if (SUCCEEDED(IMFTransform_GetStreamIDs(g_mft, 1, &in_id, 1, &out_id))) {
        g_in_stream_id = in_id;
        g_out_stream_id = out_id;
    }

    // Bind D3D11 DXGI Device Manager for zero-copy GPU encode capability
    if (g_d3d_dev && g_mft_d3d11_aware) {
        if (SUCCEEDED(MFCreateDXGIDeviceManager(&g_dxgi_reset_token, &g_dxgi_mgr)) &&
            SUCCEEDED(IMFDXGIDeviceManager_ResetDevice(g_dxgi_mgr, (IUnknown *)g_d3d_dev, g_dxgi_reset_token)) &&
            SUCCEEDED(IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)g_dxgi_mgr))) {
            g_mft_d3d11_aware = 1;
        } else {
            g_mft_d3d11_aware = 0;
            if (g_dxgi_mgr) { IMFDXGIDeviceManager_Release(g_dxgi_mgr); g_dxgi_mgr = NULL; }
        }
    }

    // Query ICodecAPI and apply low-latency + tight VBV settings BEFORE SetOutputType/SetInputType
    // (NVIDIA MFT bakes BufferSize & QualityVsSpeed into its NVENC session when media types are set!)
    if (SUCCEEDED(IMFTransform_QueryInterface(g_mft, &IID_ICodecAPI, (void **)&g_codec_api)) && g_codec_api) {
        apply_codec_api_settings(fps, bitrate_kbps);
    }

    // Set output media type (H.264 or HEVC Annex-B, BT.709 video range)
    IMFMediaType *out_type = NULL;
    MFCreateMediaType(&out_type);
    IMFMediaType_SetGUID(out_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    IMFMediaType_SetGUID(out_type, &MF_MT_SUBTYPE, &out_info.guidSubtype);
    IMFMediaType_SetUINT32(out_type, &MF_MT_AVG_BITRATE, bitrate_kbps * 1000);
    IMFMediaType_SetUINT32(out_type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    IMFMediaType_SetUINT32(out_type, &MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
    IMFMediaType_SetUINT32(out_type, &MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    IMFMediaType_SetUINT32(out_type, &MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
    IMFMediaType_SetUINT32(out_type, &MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709);
    set_attr_2x32(out_type, &MF_MT_FRAME_SIZE, w, h);
    set_attr_2x32(out_type, &MF_MT_FRAME_RATE, fps, 1);
    set_attr_2x32(out_type, &MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    hr = IMFTransform_SetOutputType(g_mft, g_out_stream_id, out_type, 0);
    IMFMediaType_Release(out_type);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] SetOutputType failed: 0x%08lx\n", (unsigned long)hr);
        return -12;
    }

    // Set input media type (NV12, BT.709 video range)
    IMFMediaType *in_type = NULL;
    MFCreateMediaType(&in_type);
    IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFVideoFormat_NV12);
    IMFMediaType_SetUINT32(in_type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    IMFMediaType_SetUINT32(in_type, &MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
    IMFMediaType_SetUINT32(in_type, &MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    set_attr_2x32(in_type, &MF_MT_FRAME_SIZE, w, h);
    set_attr_2x32(in_type, &MF_MT_FRAME_RATE, fps, 1);
    set_attr_2x32(in_type, &MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    hr = IMFTransform_SetInputType(g_mft, g_in_stream_id, in_type, 0);
    IMFMediaType_Release(in_type);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] SetInputType failed: 0x%08lx\n", (unsigned long)hr);
        return -13;
    }

    // Re-apply ICodecAPI settings after media types (some MFTs reset CBR bitrate on SetOutputType)
    apply_codec_api_settings(fps, bitrate_kbps);

    hr = IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] NOTIFY_BEGIN_STREAMING failed: 0x%08lx\n", (unsigned long)hr);
        return -15;
    }
    hr = IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] NOTIFY_START_OF_STREAM failed: 0x%08lx\n", (unsigned long)hr);
        return -16;
    }

    if (g_mft_is_async) {
        drain_mf_async_events();
    }

    fprintf(stderr, "[win_host] Encoder ready: %s (%ux%u @ %ufps, codec=%s, async=%d, d3d11=%d)\n",
            g_encoder_name, w, h, fps, (g_vid_codec >= 2) ? "HEVC" : "H.264",
            g_mft_is_async, g_mft_d3d11_aware);
    return 0;
}

static void bgra_to_nv12_bt709(const uint8_t *bgra, uint32_t pitch, uint32_t w, uint32_t h, uint8_t *nv12) {
    uint8_t *y_plane = nv12;
    uint8_t *uv_plane = nv12 + (size_t)w * (size_t)h;
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *row = bgra + (size_t)y * pitch;
        uint8_t *y_dst = y_plane + (size_t)y * w;
        for (uint32_t x = 0; x < w; x++) {
            int b = row[x * 4 + 0];
            int g = row[x * 4 + 1];
            int r = row[x * 4 + 2];
            int luma = ((47 * r + 157 * g + 16 * b + 128) >> 8) + 16;
            y_dst[x] = (uint8_t)(luma < 0 ? 0 : (luma > 255 ? 255 : luma));
        }
        if ((y & 1u) == 0 && y + 1 < h) {
            const uint8_t *row2 = bgra + (size_t)(y + 1) * pitch;
            uint8_t *uv_dst = uv_plane + (size_t)(y >> 1) * w;
            for (uint32_t x = 0; x + 1 < w; x += 2) {
                int b = (row[x*4+0] + row[(x+1)*4+0] + row2[x*4+0] + row2[(x+1)*4+0]) >> 2;
                int g = (row[x*4+1] + row[(x+1)*4+1] + row2[x*4+1] + row2[(x+1)*4+1]) >> 2;
                int r = (row[x*4+2] + row[(x+1)*4+2] + row2[x*4+2] + row2[(x+1)*4+2]) >> 2;
                int u = ((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128;
                int v = ((112 * r - 102 * g - 10 * b + 128) >> 8) + 128;
                uv_dst[x + 0] = (uint8_t)(u < 0 ? 0 : (u > 255 ? 255 : u));
                uv_dst[x + 1] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
            }
        }
    }
}

static void video_stop_locked(void);

int32_t geyser_host_video_start(uint32_t width, uint32_t height, uint32_t fps,
                                uint32_t codec, uint32_t bitrate_kbps, uint32_t capture_mode) {
    InterlockedExchange(&g_video_stopping, 1);
    EnterCriticalSection(&g_video_lock);
    video_stop_locked();
    InterlockedExchange(&g_video_stopping, 0);

    uint32_t dw = width, dh = height, dhz = fps, dhdr = 0;
    if (capture_mode != 2 && geyser_host_get_display_mode(&dw, &dh, &dhz, &dhdr) == 0) {
        if (width == 0) width = dw;
        if (height == 0) height = dh;
    }
    width &= ~1u;
    height &= ~1u;
    if (width < 320) width = 320;
    if (height < 240) height = 240;

    g_capture_mode = capture_mode;
    g_vid_w = width;
    g_vid_h = height;
    g_vid_fps = fps > 0 ? fps : 60;
    g_vid_codec = (codec >= 2) ? 2u : 1u;
    g_vid_bitrate = bitrate_kbps > 0 ? bitrate_kbps : 60000;
    g_frame_index = 0;
    g_frames_out = 0;
    g_has_cached_frame = 0;
    g_nv12_slot = 0;
    g_last_nv12_slot = 0;
    InterlockedExchange(&g_force_idr, 1);

    if (g_capture_mode == 2) {
        if (init_d3d11_device_only() != 0) { LeaveCriticalSection(&g_video_lock); return -1; }
        dw = g_vid_w;
        dh = g_vid_h;
        D3D11_TEXTURE2D_DESC sdesc;
        ZeroMemory(&sdesc, sizeof(sdesc));
        sdesc.Width = g_vid_w;
        sdesc.Height = g_vid_h;
        sdesc.MipLevels = 1;
        sdesc.ArraySize = 1;
        sdesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        sdesc.SampleDesc.Count = 1;
        sdesc.Usage = D3D11_USAGE_DEFAULT;
        sdesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(ID3D11Device_CreateTexture2D(g_d3d_dev, &sdesc, NULL, &g_synth_bgra_tex))) {
            LeaveCriticalSection(&g_video_lock);
            return -1;
        }
        g_synth_bgra_buf = (uint8_t *)malloc((size_t)g_vid_w * (size_t)g_vid_h * 4);
        if (!g_synth_bgra_buf) { LeaveCriticalSection(&g_video_lock); return -4; }
    } else {
        if (init_dxgi_duplication() != 0) { LeaveCriticalSection(&g_video_lock); return -1; }
    }
    if (init_mf_hardware_encoder(g_vid_w, g_vid_h, g_vid_fps, g_vid_codec, g_vid_bitrate) != 0) {
        video_stop_locked();
        LeaveCriticalSection(&g_video_lock);
        return -2;
    }

    // Pre-initialize GPU VideoProcessor for desktop -> NV12 conversion & scaling
    if (dw >= 320 && dh >= 240) {
        init_video_processor(dw, dh, g_vid_w, g_vid_h);
    }

    // Keep CPU fallback buffer ready in case VideoProcessor or D3D11 MFT input is unavailable
    D3D11_TEXTURE2D_DESC desc;
    ZeroMemory(&desc, sizeof(desc));
    desc.Width = g_vid_w;
    desc.Height = g_vid_h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Device_CreateTexture2D(g_d3d_dev, &desc, NULL, &g_staging_tex);

    g_nv12_cap = (size_t)g_vid_w * (size_t)g_vid_h * 3 / 2;
    g_nv12_buf = (uint8_t *)malloc(g_nv12_cap);
    int32_t rc = g_nv12_buf ? 0 : -4;
    if (rc != 0) video_stop_locked();
    LeaveCriticalSection(&g_video_lock);
    return rc;
}

static void video_stop_locked(void) {
    if (g_mft) {
        IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_COMMAND_FLUSH, 0);
        IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        IMFTransform_ProcessMessage(g_mft, MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        if (g_mft_events) {
            IMFMediaEventGenerator_Release(g_mft_events);
            g_mft_events = NULL;
        }
        IMFTransform_Release(g_mft);
        g_mft = NULL;
    }
    if (g_codec_api) { ICodecAPI_Release(g_codec_api); g_codec_api = NULL; }
    if (g_dxgi_mgr) { IMFDXGIDeviceManager_Release(g_dxgi_mgr); g_dxgi_mgr = NULL; }
    release_video_processor();
    if (g_synth_bgra_tex) { ID3D11Texture2D_Release(g_synth_bgra_tex); g_synth_bgra_tex = NULL; }
    if (g_synth_bgra_buf) { free(g_synth_bgra_buf); g_synth_bgra_buf = NULL; }
    if (g_staging_tex) { ID3D11Texture2D_Release(g_staging_tex); g_staging_tex = NULL; }
    if (g_dupl) { IDXGIOutputDuplication_Release(g_dupl); g_dupl = NULL; }
    if (g_nv12_buf) { free(g_nv12_buf); g_nv12_buf = NULL; g_nv12_cap = 0; }
    g_mft_is_async = 0;
    g_mft_d3d11_aware = 0;
    g_async_need_input = 0;
    g_async_have_output = 0;
    g_async_error = 0;
    g_has_cached_frame = 0;
    g_frames_out = 0;
}

void geyser_host_video_stop(void) {
    InterlockedExchange(&g_video_stopping, 1);
    EnterCriticalSection(&g_video_lock);
    video_stop_locked();
    LeaveCriticalSection(&g_video_lock);
}

void geyser_host_video_set_bitrate(uint32_t bitrate_kbps) {
    EnterCriticalSection(&g_video_lock);
    g_vid_bitrate = bitrate_kbps;
    if (g_codec_api) {
        VARIANT v;
        VariantInit(&v);
        v.vt = VT_UI4;
        v.ulVal = bitrate_kbps * 1000;
        ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonMeanBitRate, &v);
        ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonMaxBitRate, &v);

        UINT32 vbv_bytes = (UINT32)(((uint64_t)bitrate_kbps * 1000ULL / 8ULL) * 3ULL / (g_vid_fps > 0 ? (uint64_t)g_vid_fps * 2ULL : 120ULL));
        if (vbv_bytes < 65536u) vbv_bytes = 65536u;
        if (vbv_bytes > 220000u) vbv_bytes = 220000u;
        v.ulVal = vbv_bytes;
        ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncCommonBufferSize, &v);
    }
    LeaveCriticalSection(&g_video_lock);
}

void geyser_host_video_force_keyframe(void) {
    InterlockedExchange(&g_force_idr, 1);
}

int32_t geyser_host_video_encoder_name(uint8_t *out, size_t cap) {
    EnterCriticalSection(&g_video_lock);
    int32_t n = copy_str_out(g_encoder_name, out, cap);
    LeaveCriticalSection(&g_video_lock);
    return n;
}

uint32_t geyser_host_video_actual_codec(void) {
    EnterCriticalSection(&g_video_lock);
    uint32_t c = g_vid_codec;
    LeaveCriticalSection(&g_video_lock);
    return c;
}

int32_t geyser_host_video_is_full_range(void) {
    EnterCriticalSection(&g_video_lock);
    int32_t fr = g_vid_full_range;
    LeaveCriticalSection(&g_video_lock);
    return fr;
}

// Returns >0 bytes written, 0 if no output ready, -99 on STREAM_CHANGE (re-negotiated), or <0 on error.
static int32_t pull_mf_output_sample(uint8_t *out_buf, size_t out_cap, uint32_t *out_is_keyframe) {
    MFT_OUTPUT_STREAM_INFO stream_info;
    ZeroMemory(&stream_info, sizeof(stream_info));
    IMFTransform_GetOutputStreamInfo(g_mft, g_out_stream_id, &stream_info);

    MFT_OUTPUT_DATA_BUFFER odb;
    ZeroMemory(&odb, sizeof(odb));
    odb.dwStreamID = g_out_stream_id;

    IMFSample *alloc_sample = NULL;
    BOOL mft_provides = (stream_info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
    if (!mft_provides) {
        IMFMediaBuffer *ob = NULL;
        MFCreateSample(&alloc_sample);
        DWORD sz = stream_info.cbSize > 0 ? stream_info.cbSize : (1024 * 1024);
        MFCreateMemoryBuffer(sz, &ob);
        IMFSample_AddBuffer(alloc_sample, ob);
        IMFMediaBuffer_Release(ob);
        odb.pSample = alloc_sample;
    }

    DWORD status = 0;
    HRESULT hr = IMFTransform_ProcessOutput(g_mft, 0, 1, &odb, &status);
    if (odb.pEvents) {
        IMFCollection_Release(odb.pEvents);
        odb.pEvents = NULL;
    }

    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
        if (alloc_sample) IMFSample_Release(alloc_sample);
        IMFMediaType *new_type = NULL;
        if (SUCCEEDED(IMFTransform_GetOutputAvailableType(g_mft, g_out_stream_id, 0, &new_type)) && new_type) {
            IMFTransform_SetOutputType(g_mft, g_out_stream_id, new_type, 0);
            IMFMediaType_Release(new_type);
        }
        return -99;
    }
    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
        if (alloc_sample) IMFSample_Release(alloc_sample);
        return 0;
    }
    if (FAILED(hr) || !odb.pSample) {
        if (alloc_sample) IMFSample_Release(alloc_sample);
        return -1;
    }

    UINT32 clean_point = 0;
    IMFSample_GetUINT32(odb.pSample, &MFSampleExtension_CleanPoint, &clean_point);

    IMFMediaBuffer *contig = NULL;
    int32_t written = 0;
    if (SUCCEEDED(IMFSample_ConvertToContiguousBuffer(odb.pSample, &contig)) && contig) {
        BYTE *enc_ptr = NULL;
        DWORD enc_len = 0;
        if (SUCCEEDED(IMFMediaBuffer_Lock(contig, &enc_ptr, NULL, &enc_len))) {
            if (enc_len <= out_cap) {
                memcpy(out_buf, enc_ptr, enc_len);
                written = (int32_t)enc_len;
            }
            IMFMediaBuffer_Unlock(contig);
        }
        IMFMediaBuffer_Release(contig);
    }
    IMFSample_Release(odb.pSample);

    if (written > 0 && out_is_keyframe) {
        *out_is_keyframe = (clean_point || annexb_is_keyframe(out_buf, (size_t)written, g_vid_codec)) ? 1u : 0u;
    }
    return written;
}

static int copy_gpu_nv12_to_cpu_buf(ID3D11Texture2D *nv12_tex) {
    if (!g_nv12_staging || !g_nv12_buf) return -1;
    ID3D11DeviceContext_CopyResource(g_d3d_ctx, (ID3D11Resource *)g_nv12_staging, (ID3D11Resource *)nv12_tex);
    D3D11_MAPPED_SUBRESOURCE mapped;
    HRESULT hr = ID3D11DeviceContext_Map(g_d3d_ctx, (ID3D11Resource *)g_nv12_staging, 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) return -2;
    const uint8_t *src = (const uint8_t *)mapped.pData;
    uint8_t *dst_y = g_nv12_buf;
    for (uint32_t y = 0; y < g_vid_h; y++) {
        memcpy(dst_y + (size_t)y * g_vid_w, src + (size_t)y * mapped.RowPitch, g_vid_w);
    }
    const uint8_t *src_uv = src + (size_t)g_vid_h * mapped.RowPitch;
    uint8_t *dst_uv = g_nv12_buf + (size_t)g_vid_w * g_vid_h;
    for (uint32_t y = 0; y < g_vid_h / 2; y++) {
        memcpy(dst_uv + (size_t)y * g_vid_w, src_uv + (size_t)y * mapped.RowPitch, g_vid_w);
    }
    ID3D11DeviceContext_Unmap(g_d3d_ctx, (ID3D11Resource *)g_nv12_staging, 0);
    return 0;
}

static int32_t video_encode_frame_locked(uint8_t *out_buf, size_t out_cap,
                                         uint32_t *out_is_keyframe,
                                         uint32_t *out_capture_us,
                                         uint32_t *out_encode_us) {
    if (InterlockedCompareExchange(&g_video_stopping, 0, 0) != 0) return 0;
    if ((!g_dupl && g_capture_mode != 2) || !g_mft || !g_nv12_buf) return -1;
    if (g_async_error) return -6;

    uint64_t t0 = now_us_qpc();

    // If an async output frame is already waiting from a previous call, drain it immediately
    if (g_mft_is_async) {
        drain_mf_async_events();
        if (g_async_have_output > 0) {
            g_async_have_output--;
            int32_t w = pull_mf_output_sample(out_buf, out_cap, out_is_keyframe);
            if (w > 0) {
                uint64_t t_end = now_us_qpc();
                if (out_capture_us) *out_capture_us = 0;
                if (out_encode_us) *out_encode_us = (uint32_t)(t_end - t0);
                g_frames_out++;
                return w;
            }
        }
    }

    int use_cached = 0;
    int active_slot = g_last_nv12_slot;
    int need_frame_now = (InterlockedCompareExchange(&g_force_idr, 0, 0) != 0) || (g_frames_out == 0);

    if (g_capture_mode == 2 && g_synth_bgra_tex && g_synth_bgra_buf) {
        // Render an animated moving test bar into a real D3D11 BGRA texture for GPU VideoProcessor + MFT tests
        uint32_t bar_x = (uint32_t)((g_frame_index * 24ULL) % (g_vid_w > 80 ? g_vid_w - 80 : 80));
        for (uint32_t y = 0; y < g_vid_h; y++) {
            uint8_t *row = g_synth_bgra_buf + (size_t)y * g_vid_w * 4;
            uint8_t grad = (uint8_t)(24 + (y * 120) / g_vid_h);
            for (uint32_t x = 0; x < g_vid_w; x++) {
                int in_bar = (x >= bar_x && x < bar_x + 64);
                row[x * 4 + 0] = in_bar ? 255 : (uint8_t)(grad + 40); // B
                row[x * 4 + 1] = in_bar ? 230 : grad;                 // G
                row[x * 4 + 2] = in_bar ? 40  : 28;                   // R
                row[x * 4 + 3] = 255;                                 // A
            }
        }
        ID3D11DeviceContext_UpdateSubresource(g_d3d_ctx, (ID3D11Resource *)g_synth_bgra_tex, 0, NULL,
                                              g_synth_bgra_buf, g_vid_w * 4, 0);
        active_slot = g_nv12_slot;
        if (gpu_convert_bgra_to_nv12(g_synth_bgra_tex, active_slot) == 0) {
            g_last_nv12_slot = active_slot;
            g_nv12_slot = (g_nv12_slot + 1) % NV12_POOL_SIZE;
            g_has_cached_frame = 1;
        } else {
            bgra_to_nv12_bt709(g_synth_bgra_buf, g_vid_w * 4, g_vid_w, g_vid_h, g_nv12_buf);
            g_has_cached_frame = 1;
        }
        use_cached = 1;
    }

    DXGI_OUTDUPL_FRAME_INFO info;
    IDXGIResource *res = NULL;
    HRESULT hr = S_OK;
    if (!use_cached) {
        UINT acquire_ms = g_has_cached_frame ? 2u : 50u;
        hr = IDXGIOutputDuplication_AcquireNextFrame(g_dupl, acquire_ms, &info, &res);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
            if (g_has_cached_frame && need_frame_now) {
                use_cached = 1;
            } else {
                return 0; // Static desktop and no forced IDR pending
            }
        } else if (hr == DXGI_ERROR_ACCESS_LOST) {
            // Recover seamlessly from UAC / desktop switch / exclusive fullscreen transition
            if (init_dxgi_duplication() != 0) return -2;
            return 0;
        } else if (FAILED(hr) || !res) {
            return -3;
        }
    }

    if (!use_cached) {
        // Extract hardware cursor shape/visibility for 0ms local cursor on macOS
        if (info.PointerShapeBufferSize > 0) {
            uint8_t *shape = (uint8_t *)malloc(info.PointerShapeBufferSize);
            if (shape) {
                UINT req = 0;
                DXGI_OUTDUPL_POINTER_SHAPE_INFO sinfo;
                if (SUCCEEDED(IDXGIOutputDuplication_GetFramePointerShape(g_dupl, info.PointerShapeBufferSize, shape, &req, &sinfo))) {
                    EnterCriticalSection(&g_cursor_lock);
                    g_cursor_visible = info.PointerPosition.Visible ? 1 : 0;
                    g_cursor_hx = (int32_t)sinfo.HotSpot.x;
                    g_cursor_hy = (int32_t)sinfo.HotSpot.y;
                    if (sinfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR && sinfo.Width > 0 && sinfo.Height > 0 &&
                        sinfo.Width <= 128 && sinfo.Height <= 128 && req >= sinfo.Pitch * sinfo.Height) {
                        uint32_t out_len = sinfo.Width * sinfo.Height * 4u;
                        free(g_cursor_rgba);
                        g_cursor_rgba = (uint8_t *)malloc(out_len);
                        if (g_cursor_rgba) {
                            g_cursor_w = (int32_t)sinfo.Width;
                            g_cursor_h = (int32_t)sinfo.Height;
                            for (UINT y = 0; y < sinfo.Height; y++) {
                                const uint8_t *src_row = shape + y * sinfo.Pitch;
                                uint8_t *dst_row = g_cursor_rgba + y * sinfo.Width * 4u;
                                for (UINT x = 0; x < sinfo.Width; x++) {
                                    dst_row[x * 4 + 0] = src_row[x * 4 + 2];
                                    dst_row[x * 4 + 1] = src_row[x * 4 + 1];
                                    dst_row[x * 4 + 2] = src_row[x * 4 + 0];
                                    dst_row[x * 4 + 3] = src_row[x * 4 + 3];
                                }
                            }
                            g_cursor_rgba_len = out_len;
                        }
                    } else if (sinfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR && sinfo.Width > 0 && sinfo.Height > 0 &&
                               sinfo.Width <= 128 && sinfo.Height <= 128 && req >= sinfo.Pitch * sinfo.Height) {
                        uint32_t out_len = sinfo.Width * sinfo.Height * 4u;
                        free(g_cursor_rgba);
                        g_cursor_rgba = (uint8_t *)malloc(out_len);
                        if (g_cursor_rgba) {
                            g_cursor_w = (int32_t)sinfo.Width;
                            g_cursor_h = (int32_t)sinfo.Height;
                            for (UINT y = 0; y < sinfo.Height; y++) {
                                const uint8_t *src_row = shape + y * sinfo.Pitch;
                                uint8_t *dst_row = g_cursor_rgba + y * sinfo.Width * 4u;
                                for (UINT x = 0; x < sinfo.Width; x++) {
                                    uint8_t b = src_row[x * 4 + 0];
                                    uint8_t g = src_row[x * 4 + 1];
                                    uint8_t r = src_row[x * 4 + 2];
                                    uint8_t m = src_row[x * 4 + 3];
                                    if (m != 0) {
                                        // Masked pixel: transparent if RGB==0, else visible high-contrast tint
                                        int inv = (r | g | b) != 0;
                                        dst_row[x * 4 + 0] = inv ? (uint8_t)(255 - r) : 0;
                                        dst_row[x * 4 + 1] = inv ? (uint8_t)(255 - g) : 0;
                                        dst_row[x * 4 + 2] = inv ? (uint8_t)(255 - b) : 0;
                                        dst_row[x * 4 + 3] = inv ? 255 : 0;
                                    } else {
                                        dst_row[x * 4 + 0] = r;
                                        dst_row[x * 4 + 1] = g;
                                        dst_row[x * 4 + 2] = b;
                                        dst_row[x * 4 + 3] = 255;
                                    }
                                }
                            }
                            g_cursor_rgba_len = out_len;
                        }
                    } else if (sinfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME && sinfo.Width > 0 && sinfo.Height >= 2 &&
                               sinfo.Width <= 128 && (sinfo.Height / 2) <= 128 && req >= sinfo.Pitch * sinfo.Height) {
                        // Monochrome cursors pack AND mask in top half and XOR mask in bottom half!
                        UINT h = sinfo.Height / 2;
                        uint32_t out_len = sinfo.Width * h * 4u;
                        free(g_cursor_rgba);
                        g_cursor_rgba = (uint8_t *)malloc(out_len);
                        if (g_cursor_rgba) {
                            g_cursor_w = (int32_t)sinfo.Width;
                            g_cursor_h = (int32_t)h;
                            for (UINT y = 0; y < h; y++) {
                                const uint8_t *and_row = shape + y * sinfo.Pitch;
                                const uint8_t *xor_row = shape + (y + h) * sinfo.Pitch;
                                uint8_t *dst_row = g_cursor_rgba + y * sinfo.Width * 4u;
                                for (UINT x = 0; x < sinfo.Width; x++) {
                                    uint8_t bit = (uint8_t)(0x80u >> (x & 7u));
                                    int a_bit = (and_row[x >> 3] & bit) != 0;
                                    int x_bit = (xor_row[x >> 3] & bit) != 0;
                                    if (!a_bit && !x_bit) {
                                        // Solid black outline
                                        dst_row[x*4+0] = 0; dst_row[x*4+1] = 0; dst_row[x*4+2] = 0; dst_row[x*4+3] = 255;
                                    } else if (!a_bit && x_bit) {
                                        // Solid white interior
                                        dst_row[x*4+0] = 255; dst_row[x*4+1] = 255; dst_row[x*4+2] = 255; dst_row[x*4+3] = 255;
                                    } else if (a_bit && x_bit) {
                                        // Inverted pixel (I-beam etc.): render crisp high-contrast white w/ slight outline visibility
                                        dst_row[x*4+0] = 240; dst_row[x*4+1] = 240; dst_row[x*4+2] = 240; dst_row[x*4+3] = 230;
                                    } else {
                                        // Transparent
                                        dst_row[x*4+0] = 0; dst_row[x*4+1] = 0; dst_row[x*4+2] = 0; dst_row[x*4+3] = 0;
                                    }
                                }
                            }
                            g_cursor_rgba_len = out_len;
                        }
                    } else {
                        g_cursor_w = (int32_t)sinfo.Width;
                        g_cursor_h = (int32_t)sinfo.Height;
                        g_cursor_rgba_len = 0;
                    }
                    g_cursor_seq++;
                    LeaveCriticalSection(&g_cursor_lock);
                }
                free(shape);
            }
        } else if (info.LastMouseUpdateTime.QuadPart != 0) {
            EnterCriticalSection(&g_cursor_lock);
            int vis = info.PointerPosition.Visible ? 1 : 0;
            if (vis != g_cursor_visible) {
                g_cursor_visible = vis;
                g_cursor_seq++;
            }
            LeaveCriticalSection(&g_cursor_lock);
        }

        // If only cursor moved (no desktop pixel update) and we don't need a forced keyframe, skip encode
        if (info.LastPresentTime.QuadPart == 0 && g_has_cached_frame && !need_frame_now) {
            IDXGIResource_Release(res);
            IDXGIOutputDuplication_ReleaseFrame(g_dupl);
            return 0;
        }

        ID3D11Texture2D *desktop_tex = NULL;
        hr = IDXGIResource_QueryInterface(res, &IID_ID3D11Texture2D, (void **)&desktop_tex);
        IDXGIResource_Release(res);
        if (FAILED(hr) || !desktop_tex) {
            IDXGIOutputDuplication_ReleaseFrame(g_dupl);
            return -4;
        }

        active_slot = g_nv12_slot;
        int gpu_ok = (gpu_convert_bgra_to_nv12(desktop_tex, active_slot) == 0);
        if (gpu_ok) {
            g_last_nv12_slot = active_slot;
            g_nv12_slot = (g_nv12_slot + 1) % NV12_POOL_SIZE;
            g_has_cached_frame = 1;
        } else if (g_staging_tex) {
            // CPU fallback if GPU VideoProcessor is unavailable
            D3D11_TEXTURE2D_DESC ddesc;
            ID3D11Texture2D_GetDesc(desktop_tex, &ddesc);
            uint32_t cw = ddesc.Width < g_vid_w ? ddesc.Width : g_vid_w;
            uint32_t ch = ddesc.Height < g_vid_h ? ddesc.Height : g_vid_h;
            D3D11_BOX box = { 0, 0, 0, cw, ch, 1 };
            ID3D11DeviceContext_CopySubresourceRegion(g_d3d_ctx, (ID3D11Resource *)g_staging_tex, 0, 0, 0, 0,
                                                      (ID3D11Resource *)desktop_tex, 0, &box);
            D3D11_MAPPED_SUBRESOURCE mapped;
            if (SUCCEEDED(ID3D11DeviceContext_Map(g_d3d_ctx, (ID3D11Resource *)g_staging_tex, 0, D3D11_MAP_READ, 0, &mapped))) {
                bgra_to_nv12_bt709((const uint8_t *)mapped.pData, mapped.RowPitch, g_vid_w, g_vid_h, g_nv12_buf);
                ID3D11DeviceContext_Unmap(g_d3d_ctx, (ID3D11Resource *)g_staging_tex, 0);
                g_has_cached_frame = 1;
            }
        }
        ID3D11Texture2D_Release(desktop_tex);
        IDXGIOutputDuplication_ReleaseFrame(g_dupl);
    }

    uint64_t t1 = now_us_qpc();

    // For Async MFTs, wait for METransformNeedInput before calling ProcessInput
    if (g_mft_is_async) {
        uint64_t wait_start = now_us_qpc();
        while (g_async_need_input == 0 && !g_async_error && InterlockedCompareExchange(&g_video_stopping, 0, 0) == 0) {
            drain_mf_async_events();
            if (g_async_need_input > 0) break;
            if (g_async_have_output > 0) {
                g_async_have_output--;
                int32_t w = pull_mf_output_sample(out_buf, out_cap, out_is_keyframe);
                if (w > 0) {
                    uint64_t t2 = now_us_qpc();
                    if (out_capture_us) *out_capture_us = (uint32_t)(t1 - t0);
                    if (out_encode_us) *out_encode_us = (uint32_t)(t2 - t1);
                    g_frames_out++;
                    return w;
                }
                continue;
            }
            if ((now_us_qpc() - wait_start) > 25000ULL) {
                return 0;
            }
            Sleep(1);
        }
        if (g_async_error || g_async_need_input == 0) return 0;
    }

    if (InterlockedExchange(&g_force_idr, 0) && g_codec_api) {
        VARIANT v;
        VariantInit(&v);
        v.vt = VT_UI4;
        v.ulVal = 1;
        ICodecAPI_SetValue(g_codec_api, &CODECAPI_AVEncVideoForceKeyFrame, &v);
    }

    IMFSample *in_sample = NULL;
    IMFMediaBuffer *in_buf = NULL;
    MFCreateSample(&in_sample);

    int attached_gpu = 0;
    if (g_mft_d3d11_aware && g_vp && g_nv12_tex[active_slot]) {
        if (SUCCEEDED(MFCreateDXGISurfaceBuffer(&IID_ID3D11Texture2D, (IUnknown *)g_nv12_tex[active_slot], 0, FALSE, &in_buf)) && in_buf) {
            IMF2DBuffer *buf2d = NULL;
            if (SUCCEEDED(IMFMediaBuffer_QueryInterface(in_buf, &IID_IMF2DBuffer, (void **)&buf2d)) && buf2d) {
                DWORD contig_len = 0;
                if (SUCCEEDED(IMF2DBuffer_GetContiguousLength(buf2d, &contig_len))) {
                    IMFMediaBuffer_SetCurrentLength(in_buf, contig_len);
                }
                IMF2DBuffer_Release(buf2d);
            }
            attached_gpu = 1;
        }
    }

    if (!attached_gpu) {
        if (g_vp && g_nv12_tex[active_slot]) {
            copy_gpu_nv12_to_cpu_buf(g_nv12_tex[active_slot]);
        }
        MFCreateMemoryBuffer((DWORD)g_nv12_cap, &in_buf);
        BYTE *dst_ptr = NULL;
        IMFMediaBuffer_Lock(in_buf, &dst_ptr, NULL, NULL);
        memcpy(dst_ptr, g_nv12_buf, g_nv12_cap);
        IMFMediaBuffer_Unlock(in_buf);
        IMFMediaBuffer_SetCurrentLength(in_buf, (DWORD)g_nv12_cap);
    }

    IMFSample_AddBuffer(in_sample, in_buf);
    LONGLONG dur = 10000000LL / (LONGLONG)g_vid_fps;
    IMFSample_SetSampleTime(in_sample, (LONGLONG)g_frame_index * dur);
    IMFSample_SetSampleDuration(in_sample, dur);
    g_frame_index++;

    hr = IMFTransform_ProcessInput(g_mft, g_in_stream_id, in_sample, 0);
    IMFMediaBuffer_Release(in_buf);
    IMFSample_Release(in_sample);
    if (g_mft_is_async && g_async_need_input > 0) {
        g_async_need_input--;
    }
    if (FAILED(hr)) {
        fprintf(stderr, "[win_host] ProcessInput failed: 0x%08lx\n", (unsigned long)hr);
        return 0;
    }

    int32_t written = 0;
    if (g_mft_is_async) {
        uint64_t wait_start = now_us_qpc();
        while (!g_async_error && InterlockedCompareExchange(&g_video_stopping, 0, 0) == 0) {
            drain_mf_async_events();
            if (g_async_have_output > 0) {
                g_async_have_output--;
                int32_t r = pull_mf_output_sample(out_buf, out_cap, out_is_keyframe);
                if (r == -99) {
                    // Stream format negotiated; continue waiting for encoded sample
                    continue;
                }
                if (r > 0) {
                    written = r;
                    break;
                }
            }
            uint64_t elapsed = now_us_qpc() - wait_start;
            // If encoder asks for another priming input frame before first output, let caller feed next frame
            if (g_async_need_input > 0 && elapsed > 6000ULL) {
                break;
            }
            if (elapsed > 50000ULL) {
                break;
            }
            if (elapsed < 5500ULL) {
                SwitchToThread();
            } else {
                Sleep(1);
            }
        }
    } else {
        for (int attempt = 0; attempt < 2; attempt++) {
            int32_t r = pull_mf_output_sample(out_buf, out_cap, out_is_keyframe);
            if (r == -99) continue;
            if (r > 0) written = r;
            break;
        }
    }

    uint64_t t2 = now_us_qpc();
    if (out_capture_us) *out_capture_us = (uint32_t)(t1 - t0);
    if (out_encode_us) *out_encode_us = (uint32_t)(t2 - t1);

    if (written > 0) {
        g_frames_out++;
    }
    return written;
}

int32_t geyser_host_video_encode_frame(uint8_t *out_buf, size_t out_cap,
                                       uint32_t *out_is_keyframe,
                                       uint32_t *out_capture_us,
                                       uint32_t *out_encode_us) {
    if (InterlockedCompareExchange(&g_video_stopping, 0, 0) != 0) return 0;
    EnterCriticalSection(&g_video_lock);
    int32_t res = video_encode_frame_locked(out_buf, out_cap, out_is_keyframe, out_capture_us, out_encode_us);
    LeaveCriticalSection(&g_video_lock);
    return res;
}

int32_t geyser_host_poll_cursor(uint64_t *out_id, int32_t *out_visible,
                                int32_t *out_system_cursor,
                                int32_t *out_w, int32_t *out_h,
                                int32_t *out_hx, int32_t *out_hy,
                                uint8_t *out_rgba, size_t rgba_cap,
                                uint32_t *out_rgba_len) {
    EnterCriticalSection(&g_cursor_lock);
    if (g_cursor_seq == g_cursor_last_polled) {
        LeaveCriticalSection(&g_cursor_lock);
        return 0;
    }
    g_cursor_last_polled = g_cursor_seq;
    if (out_id) *out_id = g_cursor_seq;
    if (out_visible) *out_visible = g_cursor_visible;
    if (out_system_cursor) *out_system_cursor = (g_cursor_rgba_len > 0) ? 7 : (g_cursor_visible ? 0 : 6);
    if (out_w) *out_w = g_cursor_w;
    if (out_h) *out_h = g_cursor_h;
    if (out_hx) *out_hx = g_cursor_hx;
    if (out_hy) *out_hy = g_cursor_hy;
    if (out_rgba && g_cursor_rgba && g_cursor_rgba_len > 0 && g_cursor_rgba_len <= rgba_cap) {
        memcpy(out_rgba, g_cursor_rgba, g_cursor_rgba_len);
        if (out_rgba_len) *out_rgba_len = g_cursor_rgba_len;
    } else if (out_rgba_len) {
        *out_rgba_len = 0;
    }
    LeaveCriticalSection(&g_cursor_lock);
    return 1;
}

// -----------------------------------------------------------------------------
// WASAPI Loopback Audio Capture (48kHz Stereo) + Host Speaker Auto-Mute
// -----------------------------------------------------------------------------

#define AUDIO_RING_CAP 32768
static int16_t g_audio_ring[AUDIO_RING_CAP];
static volatile LONG g_audio_r = 0;
static volatile LONG g_audio_w = 0;
static HANDLE g_audio_thread = NULL;
static volatile LONG g_audio_running = 0;
static IAudioEndpointVolume *g_host_vol = NULL;
static BOOL g_host_was_muted = FALSE;
static int g_host_muted_by_us = 0;

static float read_wasapi_channel_sample(const BYTE *data, UINT32 frame_idx, UINT32 ch_idx,
                                        UINT32 total_ch, int fmt_kind) {
    size_t idx = (size_t)frame_idx * total_ch + ch_idx;
    if (fmt_kind == 1) {
        return ((const float *)data)[idx];
    } else if (fmt_kind == 2) {
        return (float)((const int16_t *)data)[idx] / 32768.0f;
    } else if (fmt_kind == 3) {
        return (float)((const int32_t *)data)[idx] / 2147483648.0f;
    } else if (fmt_kind == 4) {
        const uint8_t *p = data + idx * 3;
        int32_t v = ((int32_t)(int8_t)p[2] << 16) | ((int32_t)p[1] << 8) | (int32_t)p[0];
        return (float)v / 8388608.0f;
    }
    return 0.0f;
}

static void extract_wasapi_stereo(const BYTE *data, UINT32 frame_idx, UINT32 total_ch, int fmt_kind,
                                  float *out_l, float *out_r) {
    if (total_ch == 1) {
        float m = read_wasapi_channel_sample(data, frame_idx, 0, 1, fmt_kind);
        *out_l = m;
        *out_r = m;
        return;
    }
    float fl = read_wasapi_channel_sample(data, frame_idx, 0, total_ch, fmt_kind);
    float fr = read_wasapi_channel_sample(data, frame_idx, 1, total_ch, fmt_kind);
    if (total_ch >= 6) {
        // Standard 5.1 / 7.1 Windows speaker layout: FL, FR, FC, LFE, BL, BR [, SL, SR]
        float fc = read_wasapi_channel_sample(data, frame_idx, 2, total_ch, fmt_kind);
        float bl = read_wasapi_channel_sample(data, frame_idx, 4, total_ch, fmt_kind);
        float br = read_wasapi_channel_sample(data, frame_idx, 5, total_ch, fmt_kind);
        fl += 0.707f * fc + 0.5f * bl;
        fr += 0.707f * fc + 0.5f * br;
        if (total_ch >= 8) {
            fl += 0.5f * read_wasapi_channel_sample(data, frame_idx, 6, total_ch, fmt_kind);
            fr += 0.5f * read_wasapi_channel_sample(data, frame_idx, 7, total_ch, fmt_kind);
        }
    }
    *out_l = fl;
    *out_r = fr;
}

static DWORD WINAPI wasapi_capture_thread(LPVOID param) {
    (void)param;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    DWORD task_idx = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);

    IMMDeviceEnumerator *enumerator = NULL;
    IMMDevice *device = NULL;
    IAudioClient *client = NULL;
    IAudioCaptureClient *cap = NULL;

    if (SUCCEEDED(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void **)&enumerator)) &&
        SUCCEEDED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &device)) &&
        SUCCEEDED(IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client))) {
        WAVEFORMATEX *mix = NULL;
        if (SUCCEEDED(IAudioClient_GetMixFormat(client, &mix)) && mix) {
            if (SUCCEEDED(IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
                                                  200000 /* 20ms */, 0, mix, NULL)) &&
                SUCCEEDED(IAudioClient_GetService(client, &IID_IAudioCaptureClient, (void **)&cap))) {
                IAudioClient_Start(client);
                UINT32 total_ch = mix->nChannels >= 1 ? mix->nChannels : 2;
                UINT32 src_rate = mix->nSamplesPerSec > 0 ? mix->nSamplesPerSec : 48000;
                // fmt_kind: 1 = float32, 2 = pcm16, 3 = pcm32, 4 = pcm24
                int fmt_kind = 0;
                if (mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && mix->wBitsPerSample == 32) {
                    fmt_kind = 1;
                } else if (mix->wFormatTag == WAVE_FORMAT_PCM) {
                    if (mix->wBitsPerSample == 16) fmt_kind = 2;
                    else if (mix->wBitsPerSample == 32) fmt_kind = 3;
                    else if (mix->wBitsPerSample == 24) fmt_kind = 4;
                } else if (mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE && mix->cbSize >= 22) {
                    const WAVEFORMATEXTENSIBLE *ext = (const WAVEFORMATEXTENSIBLE *)mix;
                    if (memcmp(&ext->SubFormat, &GEYSER_SUBTYPE_IEEE_FLOAT, sizeof(GUID)) == 0 && mix->wBitsPerSample == 32) {
                        fmt_kind = 1;
                    } else if (memcmp(&ext->SubFormat, &GEYSER_SUBTYPE_PCM, sizeof(GUID)) == 0) {
                        if (mix->wBitsPerSample == 16) fmt_kind = 2;
                        else if (mix->wBitsPerSample == 32) fmt_kind = 3;
                        else if (mix->wBitsPerSample == 24) fmt_kind = 4;
                    }
                }
                fprintf(stderr, "[win_host] WASAPI loopback ready: %u Hz, %u ch, %u-bit (fmt=%d)\n",
                        src_rate, total_ch, (unsigned)mix->wBitsPerSample, fmt_kind);

                double step = (double)src_rate / 48000.0;
                double frac = 0.0;
                float prev_l = 0.0f, prev_r = 0.0f;

                while (InterlockedCompareExchange(&g_audio_running, 0, 0) != 0) {
                    UINT32 pkt_frames = 0;
                    if (FAILED(IAudioCaptureClient_GetNextPacketSize(cap, &pkt_frames))) break;
                    if (pkt_frames == 0) {
                        Sleep(2);
                        continue;
                    }
                    BYTE *data = NULL;
                    UINT32 frames = 0;
                    DWORD flags = 0;
                    if (SUCCEEDED(IAudioCaptureClient_GetBuffer(cap, &data, &frames, &flags, NULL, NULL))) {
                        LONG w = InterlockedCompareExchange(&g_audio_w, 0, 0);
                        int silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || fmt_kind == 0;
                        if (src_rate == 48000) {
                            for (UINT32 f = 0; f < frames; f++) {
                                float l = 0.0f, r = 0.0f;
                                if (!silent) {
                                    extract_wasapi_stereo(data, f, total_ch, fmt_kind, &l, &r);
                                }
                                if (l > 1.0f) l = 1.0f; else if (l < -1.0f) l = -1.0f;
                                if (r > 1.0f) r = 1.0f; else if (r < -1.0f) r = -1.0f;
                                g_audio_ring[w & (AUDIO_RING_CAP - 1)] = (int16_t)(l * 32767.0f);
                                w++;
                                g_audio_ring[w & (AUDIO_RING_CAP - 1)] = (int16_t)(r * 32767.0f);
                                w++;
                            }
                        } else {
                            // Smooth linear interpolation resampler to 48kHz stereo
                            for (UINT32 f = 0; f < frames; f++) {
                                float cur_l = 0.0f, cur_r = 0.0f;
                                if (!silent) {
                                    extract_wasapi_stereo(data, f, total_ch, fmt_kind, &cur_l, &cur_r);
                                }
                                while (frac < 1.0) {
                                    float l = prev_l + (cur_l - prev_l) * (float)frac;
                                    float r = prev_r + (cur_r - prev_r) * (float)frac;
                                    if (l > 1.0f) l = 1.0f; else if (l < -1.0f) l = -1.0f;
                                    if (r > 1.0f) r = 1.0f; else if (r < -1.0f) r = -1.0f;
                                    g_audio_ring[w & (AUDIO_RING_CAP - 1)] = (int16_t)(l * 32767.0f);
                                    w++;
                                    g_audio_ring[w & (AUDIO_RING_CAP - 1)] = (int16_t)(r * 32767.0f);
                                    w++;
                                    frac += step;
                                }
                                frac -= 1.0;
                                prev_l = cur_l;
                                prev_r = cur_r;
                            }
                        }
                        MemoryBarrier();
                        InterlockedExchange(&g_audio_w, w);
                        IAudioCaptureClient_ReleaseBuffer(cap, frames);
                    }
                }
                IAudioClient_Stop(client);
            }
            CoTaskMemFree(mix);
        }
    }

    if (cap) IAudioCaptureClient_Release(cap);
    if (client) IAudioClient_Release(client);
    if (device) IMMDevice_Release(device);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    CoUninitialize();
    return 0;
}

int32_t geyser_host_audio_start(int32_t mute_host_speakers) {
    geyser_host_audio_stop();
    g_audio_r = 0;
    g_audio_w = 0;
    if (mute_host_speakers) {
        IMMDeviceEnumerator *en = NULL;
        IMMDevice *dev = NULL;
        if (SUCCEEDED(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void **)&en)) &&
            SUCCEEDED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(en, eRender, eConsole, &dev)) &&
            SUCCEEDED(IMMDevice_Activate(dev, &IID_IAudioEndpointVolume, CLSCTX_ALL, NULL, (void **)&g_host_vol))) {
            IAudioEndpointVolume_GetMute(g_host_vol, &g_host_was_muted);
            if (!g_host_was_muted) {
                IAudioEndpointVolume_SetMute(g_host_vol, TRUE, NULL);
                g_host_muted_by_us = 1;
            }
        }
        if (dev) IMMDevice_Release(dev);
        if (en) IMMDeviceEnumerator_Release(en);
    }
    InterlockedExchange(&g_audio_running, 1);
    g_audio_thread = CreateThread(NULL, 0, wasapi_capture_thread, NULL, 0, NULL);
    return g_audio_thread ? 0 : -1;
}

void geyser_host_audio_stop(void) {
    if (g_audio_running) {
        InterlockedExchange(&g_audio_running, 0);
        if (g_audio_thread) {
            WaitForSingleObject(g_audio_thread, 1000);
            CloseHandle(g_audio_thread);
            g_audio_thread = NULL;
        }
    }
    if (g_host_vol) {
        if (g_host_muted_by_us) {
            IAudioEndpointVolume_SetMute(g_host_vol, g_host_was_muted, NULL);
            g_host_muted_by_us = 0;
        }
        IAudioEndpointVolume_Release(g_host_vol);
        g_host_vol = NULL;
    }
}

int32_t geyser_host_audio_read_i16(int16_t *out_samples, size_t max_samples) {
    LONG r = InterlockedCompareExchange(&g_audio_r, 0, 0);
    LONG w = InterlockedCompareExchange(&g_audio_w, 0, 0);
    MemoryBarrier();
    size_t avail = (size_t)(uint32_t)(w - r);
    // Cap stale backlog to 40ms (3840 samples) so audio never builds up lag
    if (avail > AUDIO_RING_CAP || avail > 3840) {
        r = w - (LONG)(max_samples > 960 ? max_samples : 960);
        r &= ~1L;
        avail = (size_t)(uint32_t)(w - r);
    }
    if (avail > max_samples) avail = max_samples;
    avail &= ~1u; // Keep stereo pairs aligned
    for (size_t i = 0; i < avail; i++) {
        out_samples[i] = g_audio_ring[(r + (LONG)i) & (AUDIO_RING_CAP - 1)];
    }
    InterlockedExchange(&g_audio_r, r + (LONG)avail);
    return (int32_t)avail;
}

// -----------------------------------------------------------------------------
// Native ViGEmBus Xbox 360 Virtual Controller IOCTL + Win32 SendInput
// -----------------------------------------------------------------------------

// ViGEmBus device interface GUID {96E42B22-F5E9-42F8-B043-ED0F932F014F}
static const GUID GUID_DEVINTERFACE_BUSENUM_VIGEM =
    { 0x96E42B22, 0xF5E9, 0x42F8, { 0xB0, 0x43, 0xED, 0x0F, 0x93, 0x2F, 0x01, 0x4F } };

#define IOCTL_VIGEM_PLUGIN_TARGET       CTL_CODE(FILE_DEVICE_BUS_EXTENDER, 0x001, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_VIGEM_UNPLUG_TARGET       CTL_CODE(FILE_DEVICE_BUS_EXTENDER, 0x002, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_VIGEM_XUSB_SUBMIT_REPORT  CTL_CODE(FILE_DEVICE_BUS_EXTENDER, 0x004, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_VIGEM_XUSB_REQUEST_NOTIFY CTL_CODE(FILE_DEVICE_BUS_EXTENDER, 0x005, METHOD_BUFFERED, FILE_READ_DATA | FILE_WRITE_DATA)

#pragma pack(push, 1)
typedef struct {
    ULONG Size;
    ULONG SerialNo;
    ULONG TargetType; // 0 = Xbox360Wired
    USHORT VendorId;
    USHORT ProductId;
} VIGEM_PLUGIN_TARGET;

typedef struct {
    ULONG Size;
    ULONG SerialNo;
    USHORT wButtons;
    BYTE bLeftTrigger;
    BYTE bRightTrigger;
    SHORT sThumbLX;
    SHORT sThumbLY;
    SHORT sThumbRX;
    SHORT sThumbRY;
} VIGEM_XUSB_SUBMIT;
#pragma pack(pop)

static HANDLE g_vigem_handle = INVALID_HANDLE_VALUE;
static int g_vigem_plugged[4] = {0, 0, 0, 0};

static int open_vigem_bus(void) {
    if (g_vigem_handle != INVALID_HANDLE_VALUE) return 1;
    HDEVINFO dev_info = SetupDiGetClassDevsW(&GUID_DEVINTERFACE_BUSENUM_VIGEM, NULL, NULL,
                                             DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (dev_info == INVALID_HANDLE_VALUE) return 0;

    SP_DEVICE_INTERFACE_DATA iface;
    iface.cbSize = sizeof(iface);
    if (SetupDiEnumDeviceInterfaces(dev_info, NULL, &GUID_DEVINTERFACE_BUSENUM_VIGEM, 0, &iface)) {
        DWORD needed = 0;
        SetupDiGetDeviceInterfaceDetailW(dev_info, &iface, NULL, 0, &needed, NULL);
        if (needed > 0) {
            PSP_DEVICE_INTERFACE_DETAIL_DATA_W detail = (PSP_DEVICE_INTERFACE_DETAIL_DATA_W)malloc(needed);
            if (detail) {
                detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
                if (SetupDiGetDeviceInterfaceDetailW(dev_info, &iface, detail, needed, NULL, NULL)) {
                    g_vigem_handle = CreateFileW(detail->DevicePath, GENERIC_READ | GENERIC_WRITE,
                                                 FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING,
                                                 FILE_ATTRIBUTE_NORMAL, NULL);
                }
                free(detail);
            }
        }
    }
    SetupDiDestroyDeviceInfoList(dev_info);
    return (g_vigem_handle != INVALID_HANDLE_VALUE) ? 1 : 0;
}

int32_t geyser_host_has_vigem(void) {
    return open_vigem_bus();
}

void geyser_host_inject_key(uint16_t scancode, uint16_t vk, int32_t down, int32_t extended) {
    INPUT in;
    ZeroMemory(&in, sizeof(in));
    in.type = INPUT_KEYBOARD;
    in.ki.wScan = scancode;
    in.ki.wVk = (scancode == 0) ? vk : 0;
    DWORD flags = (scancode != 0) ? KEYEVENTF_SCANCODE : 0;
    if (extended) flags |= KEYEVENTF_EXTENDEDKEY;
    if (!down) flags |= KEYEVENTF_KEYUP;
    in.ki.dwFlags = flags;
    SendInput(1, &in, sizeof(in));
}

void geyser_host_inject_mouse_rel(int32_t dx, int32_t dy) {
    INPUT in;
    ZeroMemory(&in, sizeof(in));
    in.type = INPUT_MOUSE;
    in.mi.dx = dx;
    in.mi.dy = dy;
    in.mi.dwFlags = MOUSEEVENTF_MOVE;
    SendInput(1, &in, sizeof(in));
}

void geyser_host_inject_mouse_abs(uint32_t norm_x_65535, uint32_t norm_y_65535) {
    // Map normalized 0..65535 strictly onto the captured display's desktop rect (whether primary
    // physical monitor or an active Virtual Display Driver!) in virtual-desktop coordinates.
    int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    int tx = (int)g_capture_rect.left;
    int ty = (int)g_capture_rect.top;
    int tw = (int)(g_capture_rect.right - g_capture_rect.left);
    int th = (int)(g_capture_rect.bottom - g_capture_rect.top);
    if (tw <= 0 || th <= 0) {
        tx = 0; ty = 0;
        tw = GetSystemMetrics(SM_CXSCREEN);
        th = GetSystemMetrics(SM_CYSCREEN);
    }

    double nx = (double)(norm_x_65535 > 65535 ? 65535 : norm_x_65535) / 65535.0;
    double ny = (double)(norm_y_65535 > 65535 ? 65535 : norm_y_65535) / 65535.0;

    LONG abs_x = (LONG)(norm_x_65535 > 65535 ? 65535 : norm_x_65535);
    LONG abs_y = (LONG)(norm_y_65535 > 65535 ? 65535 : norm_y_65535);
    if (vw > 0 && vh > 0 && tw > 0 && th > 0) {
        double px = (double)tx + nx * (double)(tw - 1);
        double py = (double)ty + ny * (double)(th - 1);
        abs_x = (LONG)(((px - (double)vx) * 65535.0) / (double)(vw > 1 ? (vw - 1) : 1) + 0.5);
        abs_y = (LONG)(((py - (double)vy) * 65535.0) / (double)(vh > 1 ? (vh - 1) : 1) + 0.5);
        if (abs_x < 0) abs_x = 0; if (abs_x > 65535) abs_x = 65535;
        if (abs_y < 0) abs_y = 0; if (abs_y > 65535) abs_y = 65535;
    }

    INPUT in;
    ZeroMemory(&in, sizeof(in));
    in.type = INPUT_MOUSE;
    in.mi.dx = abs_x;
    in.mi.dy = abs_y;
    in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    SendInput(1, &in, sizeof(in));
}

void geyser_host_inject_mouse_btn(uint8_t button, int32_t down) {
    INPUT in;
    ZeroMemory(&in, sizeof(in));
    in.type = INPUT_MOUSE;
    switch (button) {
        case 1: in.mi.dwFlags = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
        case 2: in.mi.dwFlags = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
        case 3: in.mi.dwFlags = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
        case 4: in.mi.dwFlags = down ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; in.mi.mouseData = XBUTTON1; break;
        case 5: in.mi.dwFlags = down ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; in.mi.mouseData = XBUTTON2; break;
        default: return;
    }
    SendInput(1, &in, sizeof(in));
}

void geyser_host_inject_mouse_wheel(int32_t wheel_y, int32_t wheel_x) {
    if (wheel_y != 0) {
        INPUT in;
        ZeroMemory(&in, sizeof(in));
        in.type = INPUT_MOUSE;
        in.mi.dwFlags = MOUSEEVENTF_WHEEL;
        in.mi.mouseData = (DWORD)wheel_y;
        SendInput(1, &in, sizeof(in));
    }
    if (wheel_x != 0) {
        INPUT in;
        ZeroMemory(&in, sizeof(in));
        in.type = INPUT_MOUSE;
        in.mi.dwFlags = MOUSEEVENTF_HWHEEL;
        in.mi.mouseData = (DWORD)wheel_x;
        SendInput(1, &in, sizeof(in));
    }
}

void geyser_host_inject_gamepad(uint8_t idx, uint16_t buttons, uint8_t lt, uint8_t rt,
                                int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    if (idx >= 4) return;
    if (!open_vigem_bus()) return;

    DWORD bytes = 0;
    if (!g_vigem_plugged[idx]) {
        VIGEM_PLUGIN_TARGET pt;
        pt.Size = sizeof(pt);
        pt.SerialNo = (ULONG)(idx + 1);
        pt.TargetType = 0; // Xbox 360
        pt.VendorId = 0x045E;
        pt.ProductId = 0x028E;
        if (DeviceIoControl(g_vigem_handle, IOCTL_VIGEM_PLUGIN_TARGET, &pt, sizeof(pt), NULL, 0, &bytes, NULL)) {
            g_vigem_plugged[idx] = 1;
        }
    }
    if (!g_vigem_plugged[idx]) return;

    VIGEM_XUSB_SUBMIT rep;
    rep.Size = sizeof(rep);
    rep.SerialNo = (ULONG)(idx + 1);
    rep.wButtons = buttons;
    rep.bLeftTrigger = lt;
    rep.bRightTrigger = rt;
    rep.sThumbLX = lx;
    rep.sThumbLY = ly;
    rep.sThumbRX = rx;
    rep.sThumbRY = ry;
    DeviceIoControl(g_vigem_handle, IOCTL_VIGEM_XUSB_SUBMIT_REPORT, &rep, sizeof(rep), NULL, 0, &bytes, NULL);
}

void geyser_host_inject_release_all(void) {
    // Release common modifier keys so focus switches never leave stuck modifiers
    const uint16_t mods[][2] = {
        { 0x2A, 0 }, { 0x36, 0 }, { 0x1D, 0 }, { 0x1D, 1 },
        { 0x38, 0 }, { 0x38, 1 }, { 0x5B, 1 }, { 0x5C, 1 },
    };
    for (size_t i = 0; i < sizeof(mods) / sizeof(mods[0]); i++) {
        geyser_host_inject_key(mods[i][0], 0, 0, (int32_t)mods[i][1]);
    }
}

int32_t geyser_host_poll_rumble(uint8_t *out_idx, uint8_t *out_large, uint8_t *out_small) {
    (void)out_idx; (void)out_large; (void)out_small;
    return 0;
}

// -----------------------------------------------------------------------------
// Steam Registry Discovery, Game Launch, Clipboard, System Info, Sockets
// -----------------------------------------------------------------------------

int32_t geyser_host_get_hostname(uint8_t *out, size_t cap) {
    wchar_t name[256] = {0};
    DWORD n = 256;
    if (GetComputerNameExW(ComputerNameDnsHostname, name, &n)) {
        return copy_wstr_utf8_out(name, out, cap);
    }
    return copy_str_out("Windows-PC", out, cap);
}

int32_t geyser_host_get_os_name(uint8_t *out, size_t cap) {
    return copy_str_out("Windows 11 (DXGI + Media Foundation)", out, cap);
}

int32_t geyser_host_get_gpu_name(uint8_t *out, size_t cap) {
    IDXGIFactory1 *fac = NULL;
    if (SUCCEEDED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&fac)) && fac) {
        IDXGIAdapter1 *ad = NULL;
        if (SUCCEEDED(IDXGIFactory1_EnumAdapters1(fac, 0, &ad)) && ad) {
            DXGI_ADAPTER_DESC1 desc;
            if (SUCCEEDED(IDXGIAdapter1_GetDesc1(ad, &desc))) {
                int32_t len = copy_wstr_utf8_out(desc.Description, out, cap);
                IDXGIAdapter1_Release(ad);
                IDXGIFactory1_Release(fac);
                return len;
            }
            IDXGIAdapter1_Release(ad);
        }
        IDXGIFactory1_Release(fac);
    }
    return copy_str_out("Direct3D 11 GPU", out, cap);
}

int32_t geyser_host_get_mac_address(uint8_t *out, size_t cap) {
    ULONG len = 16384;
    PIP_ADAPTER_ADDRESSES addrs = (PIP_ADAPTER_ADDRESSES)malloc(len);
    if (!addrs) return copy_str_out("00:00:00:00:00:00", out, cap);
    if (GetAdaptersAddresses(AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST, NULL, addrs, &len) == ERROR_SUCCESS) {
        for (PIP_ADAPTER_ADDRESSES a = addrs; a; a = a->Next) {
            if (a->OperStatus == IfOperStatusUp && a->PhysicalAddressLength == 6 &&
                (a->IfType == IF_TYPE_ETHERNET_CSMACD || a->IfType == IF_TYPE_IEEE80211)) {
                char mac[32];
                snprintf(mac, sizeof(mac), "%02X:%02X:%02X:%02X:%02X:%02X",
                         a->PhysicalAddress[0], a->PhysicalAddress[1], a->PhysicalAddress[2],
                         a->PhysicalAddress[3], a->PhysicalAddress[4], a->PhysicalAddress[5]);
                free(addrs);
                return copy_str_out(mac, out, cap);
            }
        }
    }
    free(addrs);
    return copy_str_out("00:00:00:00:00:00", out, cap);
}

int32_t geyser_host_get_steam_path(uint8_t *out, size_t cap) {
    HKEY hkey = NULL;
    wchar_t buf[MAX_PATH] = {0};
    DWORD cb = sizeof(buf);
    if (RegOpenKeyExW(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", 0, KEY_READ, &hkey) == ERROR_SUCCESS) {
        if (RegQueryValueExW(hkey, L"SteamPath", NULL, NULL, (LPBYTE)buf, &cb) == ERROR_SUCCESS) {
            RegCloseKey(hkey);
            return copy_wstr_utf8_out(buf, out, cap);
        }
        RegCloseKey(hkey);
    }
    cb = sizeof(buf);
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\WOW6432Node\\Valve\\Steam", 0, KEY_READ, &hkey) == ERROR_SUCCESS) {
        if (RegQueryValueExW(hkey, L"InstallPath", NULL, NULL, (LPBYTE)buf, &cb) == ERROR_SUCCESS) {
            RegCloseKey(hkey);
            return copy_wstr_utf8_out(buf, out, cap);
        }
        RegCloseKey(hkey);
    }
    return copy_str_out("C:\\Program Files (x86)\\Steam", out, cap);
}

int32_t geyser_host_launch_steam_game(uint32_t app_id) {
    wchar_t uri[128];
    if (app_id == 0) return 0; // Desktop mode
    if (app_id == 1) {
        wcsncpy(uri, L"steam://open/bigpicture", 127);
    } else {
        swprintf(uri, 128, L"steam://rungameid/%u", app_id);
    }
    HINSTANCE res = ShellExecuteW(NULL, L"open", uri, NULL, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)res > 32) ? 0 : -1;
}

int32_t geyser_host_clipboard_poll(uint64_t *io_seq, uint8_t *out_utf8, size_t cap) {
    DWORD seq = GetClipboardSequenceNumber();
    if (io_seq && (uint64_t)seq == *io_seq) return 0;
    if (!OpenClipboard(NULL)) return 0;
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    int32_t n = 0;
    if (h) {
        const wchar_t *w = (const wchar_t *)GlobalLock(h);
        if (w) {
            n = copy_wstr_utf8_out(w, out_utf8, cap);
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    if (io_seq) *io_seq = (uint64_t)seq;
    return n > 0 ? n : 0;
}

void geyser_host_clipboard_set(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0) return;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, (const char *)utf8, (int)len, NULL, 0);
    if (wlen <= 0) return;
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, (size_t)(wlen + 1) * sizeof(wchar_t));
    if (!mem) return;
    wchar_t *dst = (wchar_t *)GlobalLock(mem);
    if (dst) {
        MultiByteToWideChar(CP_UTF8, 0, (const char *)utf8, (int)len, dst, wlen);
        dst[wlen] = L'\0';
        GlobalUnlock(mem);
        if (OpenClipboard(NULL)) {
            EmptyClipboard();
            SetClipboardData(CF_UNICODETEXT, mem);
            CloseClipboard();
            return;
        }
    }
    GlobalFree(mem);
}

static int g_tray_added = 0;
static HWND g_tray_hwnd = NULL;

void geyser_host_tray_status(const uint8_t *utf8_status, size_t len) {
    if (!utf8_status || len == 0) return;
    wchar_t title[256] = {0};
    MultiByteToWideChar(CP_UTF8, 0, (const char *)utf8_status, (int)(len < 250 ? len : 250), title, 255);
    SetConsoleTitleW(title);
    // Also update Windows notification tray tooltip if attached to a console window
    HWND hwnd = GetConsoleWindow();
    if (hwnd) {
        NOTIFYICONDATAW nid;
        ZeroMemory(&nid, sizeof(nid));
        nid.cbSize = sizeof(nid);
        nid.hWnd = hwnd;
        nid.uID = 0x4759; // 'GY'
        nid.uFlags = NIF_ICON | NIF_TIP;
        nid.hIcon = LoadIconW(NULL, MAKEINTRESOURCEW(32512)); // IDI_APPLICATION
        wcsncpy(nid.szTip, title, 127);
        if (!g_tray_added) {
            if (Shell_NotifyIconW(NIM_ADD, &nid)) {
                g_tray_added = 1;
                g_tray_hwnd = hwnd;
            }
        } else {
            Shell_NotifyIconW(NIM_MODIFY, &nid);
        }
    }
}

void geyser_host_elevate_thread(int32_t realtime) {
    DWORD idx = 0;
    AvSetMmThreadCharacteristicsW(realtime ? L"Games" : L"Playback", &idx);
    SetThreadPriority(GetCurrentThread(), realtime ? THREAD_PRIORITY_TIME_CRITICAL : THREAD_PRIORITY_ABOVE_NORMAL);
}

int32_t geyser_host_tune_udp_socket(int32_t fd, int32_t buf_bytes, int32_t dscp_video) {
    SOCKET s = (SOCKET)fd;
    setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char *)&buf_bytes, sizeof(buf_bytes));
    setsockopt(s, SOL_SOCKET, SO_SNDBUF, (const char *)&buf_bytes, sizeof(buf_bytes));
    if (dscp_video) {
        int tos = 0xA0; // DSCP CS5 / WMM Video AC_VI priority
        setsockopt(s, IPPROTO_IP, IP_TOS, (const char *)&tos, sizeof(tos));
    }
    return 0;
}

int32_t geyser_host_tune_tcp_socket(int32_t fd) {
    SOCKET s = (SOCKET)fd;
    int one = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof(one));
    return 0;
}

int32_t geyser_host_set_udp_broadcast(int32_t fd, int32_t enable) {
    SOCKET s = (SOCKET)fd;
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, (const char *)&enable, sizeof(enable));
    return 0;
}

int32_t geyser_host_wait_sockets(int32_t fd1, int32_t fd2, int32_t timeout_ms) {
    fd_set rfds;
    FD_ZERO(&rfds);
    if (fd1 >= 0) FD_SET((SOCKET)fd1, &rfds);
    if (fd2 >= 0) FD_SET((SOCKET)fd2, &rfds);
    if (rfds.fd_count == 0) return 0;
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    int r = select(0, &rfds, NULL, NULL, &tv);
    return (r > 0) ? r : 0;
}

int32_t geyser_host_init(void) {
    if (g_initialized) return 0;
    QueryPerformanceFrequency(&g_qpc_freq);
    InitializeCriticalSection(&g_cursor_lock);
    InitializeCriticalSection(&g_video_lock);
    InterlockedExchange(&g_video_stopping, 0);
    timeBeginPeriod(1);
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, MFSTARTUP_FULL);
    recover_crashed_display_mode_if_any();
    g_initialized = 1;
    return 0;
}

void geyser_host_shutdown(void) {
    if (!g_initialized) return;
    geyser_host_video_stop();
    geyser_host_audio_stop();
    geyser_host_restore_display_mode();
    if (g_tray_added && g_tray_hwnd) {
        NOTIFYICONDATAW nid;
        ZeroMemory(&nid, sizeof(nid));
        nid.cbSize = sizeof(nid);
        nid.hWnd = g_tray_hwnd;
        nid.uID = 0x4759;
        Shell_NotifyIconW(NIM_DELETE, &nid);
        g_tray_added = 0;
        g_tray_hwnd = NULL;
    }
    if (g_d3d_ctx) { ID3D11DeviceContext_Release(g_d3d_ctx); g_d3d_ctx = NULL; }
    if (g_d3d_dev) { ID3D11Device_Release(g_d3d_dev); g_d3d_dev = NULL; }
    if (g_vigem_handle != INVALID_HANDLE_VALUE) { CloseHandle(g_vigem_handle); g_vigem_handle = INVALID_HANDLE_VALUE; }
    free(g_cursor_rgba);
    g_cursor_rgba = NULL;
    MFShutdown();
    CoUninitialize();
    timeEndPeriod(1);
    DeleteCriticalSection(&g_video_lock);
    DeleteCriticalSection(&g_cursor_lock);
    g_initialized = 0;
}

#endif // _WIN32

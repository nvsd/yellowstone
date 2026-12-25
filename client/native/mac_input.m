// Native macOS Input Capture Bridge for Geyser:
//   - Lock-free SPSC/MPMC input ring buffer pushing to Blood UDP input sender thread
//   - Pointer lock via CGAssociateMouseAndMouseCursorPosition(false) for raw unaccelerated FPS mouse
//   - Natural trackpad scroll translation to Windows hi-res WHEEL ticks
//   - Local 0ms host-synced NSCursor rendering (system cursors + custom RGBA bitmaps)
//   - Native GameController.framework (Xbox, DualSense, DualShock 4, Switch Pro, MFi) + CoreHaptics rumble
//   - Native NSPasteboard two-way clipboard sync

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <stdatomic.h>
#import <string.h>
#import <math.h>
#import <time.h>

#include "client_bridge.h"
#include "telemetry_internal.h"

#define INPUT_Q_CAP 512

typedef struct {
    uint32_t kind;
    uint32_t flags;
    uint32_t a;
    uint32_t b;
    uint32_t c;
} NativeInputEvent;

static NativeInputEvent g_input_q[INPUT_Q_CAP];
static _Atomic uint32_t g_in_r = 0;
static _Atomic uint32_t g_in_w = 0;
static NSLock *g_in_write_lock = nil;
static dispatch_semaphore_t g_in_sem = nil;

static _Atomic int32_t g_pointer_locked = 0;
static _Atomic int32_t g_translate_natural_scroll = 1;
static _Atomic int32_t g_raw_gcmouse_active = 0;
static _Atomic uint64_t g_last_gcmouse_ns = 0;
static double g_raw_rem_x = 0.0;
static double g_raw_rem_y = 0.0;
static id g_mouse_conn_obs = nil;
static id g_mouse_disc_obs = nil;

void geyser_cli_input_push_internal(uint32_t kind, uint32_t flags, uint32_t a, uint32_t b, uint32_t c);

static void attach_raw_gcmouse(GCMouse *mouse) {
    if (!mouse || !mouse.mouseInput) return;
    atomic_store(&g_raw_gcmouse_active, 1);
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput *mi, float deltaX, float deltaY) {
        (void)mi;
        if (!atomic_load_explicit(&g_pointer_locked, memory_order_relaxed)) return;
        atomic_store_explicit(&g_last_gcmouse_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_relaxed);
        // GCMouse delivers true raw unaccelerated HID deltas (Y is up-positive, Windows is down-positive)
        g_raw_rem_x += (double)deltaX;
        g_raw_rem_y -= (double)deltaY;
        int32_t ix = (int32_t)trunc(g_raw_rem_x);
        int32_t iy = (int32_t)trunc(g_raw_rem_y);
        g_raw_rem_x -= (double)ix;
        g_raw_rem_y -= (double)iy;
        if (ix != 0 || iy != 0) {
            geyser_cli_input_push_internal(2, 0, (uint32_t)ix, (uint32_t)iy, 0);
        }
    };
}

int32_t geyser_cli_input_raw_mouse_recent(void) {
    if (!atomic_load_explicit(&g_raw_gcmouse_active, memory_order_relaxed)) return 0;
    uint64_t last = atomic_load_explicit(&g_last_gcmouse_ns, memory_order_relaxed);
    if (last == 0) return 0;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return (now >= last && (now - last) < 120000000ULL) ? 1 : 0; // 120ms window
}

static _Atomic uint64_t g_stat_in_pushed = 0;
static _Atomic uint64_t g_stat_in_coalesced = 0;
static _Atomic uint64_t g_stat_in_dropped = 0;
static _Atomic uint64_t g_stat_in_cursor_changes = 0;

void geyser_cli_input_get_stats(GeyserInputStats *out) {
    if (!out) return;
    uint32_t r = atomic_load_explicit(&g_in_r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&g_in_w, memory_order_relaxed);
    out->events_pushed = atomic_load_explicit(&g_stat_in_pushed, memory_order_relaxed);
    out->events_coalesced = atomic_load_explicit(&g_stat_in_coalesced, memory_order_relaxed);
    out->events_dropped = atomic_load_explicit(&g_stat_in_dropped, memory_order_relaxed);
    out->cursor_changes = atomic_load_explicit(&g_stat_in_cursor_changes, memory_order_relaxed);
    out->queue_depth = w - r;
}

// Internal enqueue helper called from mac_app_ui.m NSView responders and GameController timer.
// Coalesces consecutive mouse moves in-place and wakes the UDP sender immediately via semaphore.
void geyser_cli_input_push_internal(uint32_t kind, uint32_t flags, uint32_t a, uint32_t b, uint32_t c) {
    if (!g_in_write_lock) g_in_write_lock = [[NSLock alloc] init];
    if (!g_in_sem) g_in_sem = dispatch_semaphore_create(0);
    BOOL should_signal = NO;
    [g_in_write_lock lock];
    uint32_t r = atomic_load_explicit(&g_in_r, memory_order_acquire);
    uint32_t w = atomic_load_explicit(&g_in_w, memory_order_relaxed);
    if (w != r && (kind == 2 || kind == 3)) {
        NativeInputEvent *prev = &g_input_q[(w - 1) & (INPUT_Q_CAP - 1)];
        if (prev->kind == kind) {
            if (kind == 3) {
                // Overwrite stale absolute mouse move with latest cursor coordinate
                prev->a = a;
                prev->b = b;
            } else {
                // Accumulate relative FPS mouse deltas
                prev->a = (uint32_t)((int32_t)prev->a + (int32_t)a);
                prev->b = (uint32_t)((int32_t)prev->b + (int32_t)b);
            }
            atomic_fetch_add_explicit(&g_stat_in_coalesced, 1, memory_order_relaxed);
            [g_in_write_lock unlock];
            return;
        }
    }
    if ((w - r) < INPUT_Q_CAP - 1) {
        NativeInputEvent *e = &g_input_q[w & (INPUT_Q_CAP - 1)];
        e->kind = kind;
        e->flags = flags;
        e->a = a;
        e->b = b;
        e->c = c;
        atomic_store_explicit(&g_in_w, w + 1, memory_order_release);
        atomic_fetch_add_explicit(&g_stat_in_pushed, 1, memory_order_relaxed);
        should_signal = YES;
    } else {
        atomic_fetch_add_explicit(&g_stat_in_dropped, 1, memory_order_relaxed);
    }
    [g_in_write_lock unlock];
    if (should_signal) {
        dispatch_semaphore_signal(g_in_sem);
    }
}

int32_t geyser_cli_input_pop(uint32_t *out_kind, uint32_t *out_flags,
                             uint32_t *out_a, uint32_t *out_b, uint32_t *out_c) {
    if (!g_in_sem) g_in_sem = dispatch_semaphore_create(0);
    uint32_t r = atomic_load_explicit(&g_in_r, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&g_in_w, memory_order_acquire);
    if (r == w) {
        // Wake up immediately when an input event arrives (4ms cap so session stop checks stay snappy)
        dispatch_semaphore_wait(g_in_sem, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_MSEC));
        r = atomic_load_explicit(&g_in_r, memory_order_relaxed);
        w = atomic_load_explicit(&g_in_w, memory_order_acquire);
        if (r == w) return 0;
    }
    NativeInputEvent e = g_input_q[r & (INPUT_Q_CAP - 1)];
    atomic_store_explicit(&g_in_r, r + 1, memory_order_release);
    if (out_kind) *out_kind = e.kind;
    if (out_flags) *out_flags = e.flags;
    if (out_a) *out_a = e.a;
    if (out_b) *out_b = e.b;
    if (out_c) *out_c = e.c;
    return 1;
}

int32_t geyser_cli_input_is_pointer_locked(void) {
    return atomic_load(&g_pointer_locked);
}

int32_t geyser_cli_input_natural_scroll_enabled(void) {
    return atomic_load(&g_translate_natural_scroll);
}

void geyser_cli_input_set_pointer_lock(int32_t locked) {
    int32_t prev = atomic_exchange(&g_pointer_locked, locked ? 1 : 0);
    if (prev == (locked ? 1 : 0)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (locked) {
            g_raw_rem_x = 0.0;
            g_raw_rem_y = 0.0;
            CGAssociateMouseAndMouseCursorPosition(false);
            [NSCursor hide];
        } else {
            CGAssociateMouseAndMouseCursorPosition(true);
            [NSCursor unhide];
            geyser_cli_input_push_internal(8, 0, 0, 0, 0); // ReleaseAll modifiers
        }
    });
}

void geyser_cli_input_set_natural_scroll(int32_t translate_natural) {
    atomic_store(&g_translate_natural_scroll, translate_natural ? 1 : 0);
}

static int32_t g_last_cursor_kind = 0;
static CFAbsoluteTime g_last_cursor_haptic = 0.0;

void geyser_cli_input_set_cursor(int32_t visible, int32_t system_cursor,
                                 int32_t w, int32_t h, int32_t hx, int32_t hy,
                                 const uint8_t *rgba, size_t rgba_len) {
    NSData *rgbaData = (rgba && rgba_len > 0) ? [NSData dataWithBytes:rgba length:rgba_len] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (atomic_load(&g_pointer_locked)) return;
        if (!visible || system_cursor == 6) {
            [NSCursor hide];
            return;
        }
        [NSCursor unhide];

        // Zero-mod Semantic Pointing haptic detent: subtle Force Touch tap when the game
        // switches from default arrow to an interactive target cursor (loot/button/attack).
        BOOL was_arrow = (g_last_cursor_kind == 0);
        BOOL is_interactive = (system_cursor == 2 || system_cursor == 3 || system_cursor == 7);
        if (was_arrow && is_interactive) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - g_last_cursor_haptic > 0.09) {
                g_last_cursor_haptic = now;
                [[NSHapticFeedbackManager defaultPerformer]
                    performFeedbackPattern:NSHapticFeedbackPatternAlignment
                           performanceTime:NSHapticFeedbackPerformanceTimeNow];
            }
        }
        if (g_last_cursor_kind != system_cursor) {
            atomic_fetch_add_explicit(&g_stat_in_cursor_changes, 1, memory_order_relaxed);
        }
        g_last_cursor_kind = system_cursor;
        if (system_cursor == 7 && rgbaData && w > 0 && h > 0 && rgbaData.length >= (NSUInteger)(w * h * 4)) {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
                initWithBitmapDataPlanes:NULL
                              pixelsWide:w
                              pixelsHigh:h
                           bitsPerSample:8
                         samplesPerPixel:4
                                hasAlpha:YES
                                isPlanar:NO
                          colorSpaceName:NSCalibratedRGBColorSpace
                             bytesPerRow:w * 4
                            bitsPerPixel:32];
            if (rep) {
                memcpy(rep.bitmapData, rgbaData.bytes, (size_t)(w * h * 4));
                NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
                [img addRepresentation:rep];
                NSCursor *cur = [[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(hx, hy)];
                [cur set];
                return;
            }
        }
        switch (system_cursor) {
            case 1: [[NSCursor IBeamCursor] set]; break;
            case 2: [[NSCursor pointingHandCursor] set]; break;
            case 3: [[NSCursor crosshairCursor] set]; break;
            case 4: [[NSCursor resizeLeftRightCursor] set]; break;
            case 5: [[NSCursor resizeUpDownCursor] set]; break;
            default: [[NSCursor arrowCursor] set]; break;
        }
    });
}

// -----------------------------------------------------------------------------
// GameController.framework Polling + CoreHaptics Rumble
// -----------------------------------------------------------------------------

static dispatch_source_t g_gp_timer = nil;
static uint32_t g_last_gp_a[4] = {0};
static uint32_t g_last_gp_b[4] = {0};
static uint32_t g_last_gp_c[4] = {0};

static int16_t axis_to_i16(float v) {
    if (v > 1.0f) v = 1.0f;
    if (v < -1.0f) v = -1.0f;
    // Small 5% hardware deadzone
    if (v > -0.05f && v < 0.05f) return 0;
    return (int16_t)(v * 32767.0f);
}

static void poll_gamepads_once(void) {
    NSArray<GCController *> *controllers = [GCController controllers];
    NSUInteger count = controllers.count;
    if (count > 4) count = 4;

    for (NSUInteger i = 0; i < count; i++) {
        GCExtendedGamepad *gp = controllers[i].extendedGamepad;
        if (!gp) continue;

        uint16_t buttons = 0;
        if (gp.dpad.up.pressed) buttons |= 0x0001;
        if (gp.dpad.down.pressed) buttons |= 0x0002;
        if (gp.dpad.left.pressed) buttons |= 0x0004;
        if (gp.dpad.right.pressed) buttons |= 0x0008;
        if (gp.buttonMenu.pressed) buttons |= 0x0010;
        if (gp.buttonOptions.pressed) buttons |= 0x0020;
        if (gp.leftThumbstickButton.pressed) buttons |= 0x0040;
        if (gp.rightThumbstickButton.pressed) buttons |= 0x0080;
        if (gp.leftShoulder.pressed) buttons |= 0x0100;
        if (gp.rightShoulder.pressed) buttons |= 0x0200;
        if (gp.buttonHome.pressed) buttons |= 0x0400;
        if (gp.buttonA.pressed) buttons |= 0x1000;
        if (gp.buttonB.pressed) buttons |= 0x2000;
        if (gp.buttonX.pressed) buttons |= 0x4000;
        if (gp.buttonY.pressed) buttons |= 0x8000;

        uint8_t lt = (uint8_t)(gp.leftTrigger.value * 255.0f);
        uint8_t rt = (uint8_t)(gp.rightTrigger.value * 255.0f);
        int16_t lx = axis_to_i16(gp.leftThumbstick.xAxis.value);
        int16_t ly = axis_to_i16(gp.leftThumbstick.yAxis.value);
        int16_t rx = axis_to_i16(gp.rightThumbstick.xAxis.value);
        int16_t ry = axis_to_i16(gp.rightThumbstick.yAxis.value);

        uint32_t a = ((uint32_t)buttons << 16) | ((uint32_t)lt << 8) | (uint32_t)rt;
        uint32_t b = ((uint32_t)(uint16_t)lx << 16) | (uint32_t)(uint16_t)ly;
        uint32_t c = ((uint32_t)(uint16_t)rx << 16) | (uint32_t)(uint16_t)ry;

        if (a != g_last_gp_a[i] || b != g_last_gp_b[i] || c != g_last_gp_c[i]) {
            g_last_gp_a[i] = a;
            g_last_gp_b[i] = b;
            g_last_gp_c[i] = c;
            geyser_cli_input_push_internal(6, (uint32_t)i, a, b, c);
        }
    }
}

void geyser_cli_input_start_gamepads(void) {
    // Attach raw unaccelerated GCMouse (macOS 11+) so pointer-locked FPS aiming skips macOS acceleration!
    if (@available(macOS 11.0, *)) {
        if (!g_mouse_conn_obs) {
            if ([GCMouse current]) {
                attach_raw_gcmouse([GCMouse current]);
            }
            for (GCMouse *m in [GCMouse mice]) {
                attach_raw_gcmouse(m);
            }
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            g_mouse_conn_obs = [nc addObserverForName:GCMouseDidConnectNotification object:nil queue:nil
                                           usingBlock:^(NSNotification *note) {
                GCMouse *m = (GCMouse *)note.object;
                attach_raw_gcmouse(m);
            }];
            g_mouse_disc_obs = [nc addObserverForName:GCMouseDidDisconnectNotification object:nil queue:nil
                                           usingBlock:^(NSNotification *note) {
                (void)note;
                if ([GCMouse mice].count == 0) {
                    atomic_store(&g_raw_gcmouse_active, 0);
                }
            }];
        }
    }
    if (g_gp_timer) return;
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    g_gp_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    // 250Hz low-latency gamepad polling (4ms period)
    dispatch_source_set_timer(g_gp_timer, DISPATCH_TIME_NOW, 4 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_gp_timer, ^{
        @autoreleasepool { poll_gamepads_once(); }
    });
    dispatch_resume(g_gp_timer);
}

void geyser_cli_input_stop_gamepads(void) {
    if (g_mouse_conn_obs) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_mouse_conn_obs];
        g_mouse_conn_obs = nil;
    }
    if (g_mouse_disc_obs) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_mouse_disc_obs];
        g_mouse_disc_obs = nil;
    }
    atomic_store(&g_raw_gcmouse_active, 0);
    if (g_gp_timer) {
        dispatch_source_cancel(g_gp_timer);
        g_gp_timer = nil;
    }
}

void geyser_cli_input_apply_rumble(uint8_t idx, uint8_t large_motor, uint8_t small_motor) {
    if (@available(macOS 11.0, *)) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            NSArray<GCController *> *controllers = [GCController controllers];
            if (idx >= controllers.count) return;
            GCDeviceHaptics *haptics = controllers[idx].haptics;
            if (!haptics) return;
            float intensity = (float)(large_motor > small_motor ? large_motor : small_motor) / 255.0f;
            if (intensity < 0.02f) return;
            CHHapticEngine *engine = [haptics createEngineWithLocality:GCHapticsLocalityDefault];
            if (!engine) return;
            NSError *err = nil;
            if ([engine startAndReturnError:&err]) {
                CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
                CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:(float)small_motor / 255.0f];
                CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                                  parameters:@[pInt, pSharp]
                                                                relativeTime:0
                                                                    duration:0.12];
                CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
                if (pat) {
                    id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pat error:&err];
                    [player startAtTime:CHHapticTimeImmediate error:&err];
                }
            }
        });
    }
}

// -----------------------------------------------------------------------------
// Two-Way macOS Clipboard Sync (NSPasteboard)
// -----------------------------------------------------------------------------

int32_t geyser_cli_clipboard_poll(uint64_t *io_change_count, uint8_t *out_utf8, size_t cap) {
    if (!out_utf8 || cap == 0) return 0;
    __block int32_t written = 0;
    __block uint64_t prev = io_change_count ? *io_change_count : 0;
    __block uint64_t next = prev;
    void (^work)(void) = ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        next = (uint64_t)pb.changeCount;
        if (next != prev) {
            NSString *str = [pb stringForType:NSPasteboardTypeString];
            if (str && str.length > 0) {
                const char *utf8 = str.UTF8String;
                if (utf8) {
                    size_t n = strlen(utf8);
                    if (n >= cap) n = cap - 1;
                    memcpy(out_utf8, utf8, n);
                    out_utf8[n] = '\0';
                    written = (int32_t)n;
                }
            }
        }
    };
    if ([NSThread isMainThread]) work(); else dispatch_sync(dispatch_get_main_queue(), work);
    if (io_change_count) *io_change_count = next;
    return written;
}

void geyser_cli_clipboard_set(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0) return;
    NSString *str = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
    if (!str) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:str forType:NSPasteboardTypeString];
    });
}

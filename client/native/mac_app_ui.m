// Native macOS Cocoa + Metal Application UI for Geyser (Blood Steam Streaming Suite)
//
// First-party macOS experience:
//   - Translucent vibrant NSVisualEffectView sidebar + full-size dark-glass window chrome
//   - Native macOS Menu Bar + Menu Bar Extra (NSStatusItem) for 1-click connect & Wake-on-LAN
//   - Steam Library Capsule Grid with cached Steam artwork, hover elevation, search, & quick Play
//   - Live Steam Drop-Frame Diagnostics Panel (explaining & fixing live Steam Remote Play drops!)
//   - Native 6-digit PIN Pairing Sheet & Add Host / Wake-on-LAN Sheet
//   - Native Preferences Window (120Hz ProMotion, HEVC/HDR10, Bitrate, FEC, CAS Sharpening, Mac Cmd<->Ctrl)
//   - Zero-Copy Metal Stream Window with borderless/true Fullscreen Space, raw pointer lock (⌃⌥⌘G),
//     and Click-Through Frosted Glass Performance HUD (⌥⌘O) with 60-frame frametime sparkline!

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>
#import <string.h>

#include "client_bridge.h"
#include "telemetry_internal.h"

extern void geyser_cli_metal_attach_layer(void *layer_ptr, int32_t hdr_enabled);
extern void geyser_cli_metal_get_video_size(uint32_t *out_w, uint32_t *out_h);
extern void geyser_cli_input_push_internal(uint32_t kind, uint32_t flags, uint32_t a, uint32_t b, uint32_t c);
extern int32_t geyser_cli_input_is_pointer_locked(void);
extern int32_t geyser_cli_input_raw_mouse_recent(void);
extern int32_t geyser_cli_input_natural_scroll_enabled(void);

// -----------------------------------------------------------------------------
// Thread-Safe UI -> Blood Command Queue
// -----------------------------------------------------------------------------

#define UI_CMD_CAP 64

typedef struct {
    uint32_t kind;
    uint32_t arg_u32;
    char str1[256];
    char str2[256];
} UiCommand;

static UiCommand g_cmd_q[UI_CMD_CAP];
static _Atomic uint32_t g_cmd_r = 0;
static _Atomic uint32_t g_cmd_w = 0;
static _Atomic int32_t g_stream_stop_flag = 0;
static _Atomic uint32_t g_pending_resize_w = 0;
static _Atomic uint32_t g_pending_resize_h = 0;
static _Atomic int32_t g_pending_resize_flag = 0;
static NSLock *g_cmd_lock = nil;

static void push_ui_cmd(uint32_t kind, uint32_t arg_u32, NSString *s1, NSString *s2) {
    if (!g_cmd_lock) g_cmd_lock = [[NSLock alloc] init];
    [g_cmd_lock lock];
    uint32_t r = atomic_load(&g_cmd_r);
    uint32_t w = atomic_load(&g_cmd_w);
    if ((w - r) < UI_CMD_CAP - 1) {
        UiCommand *c = &g_cmd_q[w & (UI_CMD_CAP - 1)];
        c->kind = kind;
        c->arg_u32 = arg_u32;
        memset(c->str1, 0, sizeof(c->str1));
        memset(c->str2, 0, sizeof(c->str2));
        if (s1 && s1.UTF8String) strncpy(c->str1, s1.UTF8String, sizeof(c->str1) - 1);
        if (s2 && s2.UTF8String) strncpy(c->str2, s2.UTF8String, sizeof(c->str2) - 1);
        atomic_store(&g_cmd_w, w + 1);
    }
    [g_cmd_lock unlock];
}

int32_t geyser_cli_ui_pop_command(uint32_t *out_kind, uint32_t *out_arg_u32,
                                  uint8_t *out_str1, size_t str1_cap, uint32_t *out_str1_len,
                                  uint8_t *out_str2, size_t str2_cap, uint32_t *out_str2_len) {
    uint32_t r = atomic_load(&g_cmd_r);
    uint32_t w = atomic_load(&g_cmd_w);
    if (r == w) return 0;
    UiCommand c = g_cmd_q[r & (UI_CMD_CAP - 1)];
    atomic_store(&g_cmd_r, r + 1);

    if (out_kind) *out_kind = c.kind;
    if (out_arg_u32) *out_arg_u32 = c.arg_u32;
    if (out_str1 && str1_cap > 0) {
        size_t n = strlen(c.str1);
        if (n >= str1_cap) n = str1_cap - 1;
        memcpy(out_str1, c.str1, n);
        out_str1[n] = '\0';
        if (out_str1_len) *out_str1_len = (uint32_t)n;
    }
    if (out_str2 && str2_cap > 0) {
        size_t n = strlen(c.str2);
        if (n >= str2_cap) n = str2_cap - 1;
        memcpy(out_str2, c.str2, n);
        out_str2[n] = '\0';
        if (out_str2_len) *out_str2_len = (uint32_t)n;
    }
    return 1;
}

// -----------------------------------------------------------------------------
// Frametime Sparkline + Click-Through Glass Performance HUD (⌥⌘O)
// -----------------------------------------------------------------------------

@interface GeyserFlippedView : NSView
@end

@implementation GeyserFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface GeyserSparklineView : NSView
@property (nonatomic, assign) float targetMs;
- (void)pushFrametimeMs:(float)ms;
@end

@implementation GeyserSparklineView {
    float _samples[60];
    int _head;
}
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _targetMs = 8.33f;
        for (int i = 0; i < 60; i++) _samples[i] = 8.33f;
    }
    return self;
}
- (void)pushFrametimeMs:(float)ms {
    _samples[_head] = ms;
    _head = (_head + 1) % 60;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    [[NSColor colorWithWhite:1.0 alpha:0.08] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4] fill];

    // 120Hz / 60Hz target guide line
    float maxMs = _targetMs * 2.2f;
    if (maxMs < 18.0f) maxMs = 18.0f;
    CGFloat guideY = (CGFloat)(_targetMs / maxMs) * b.size.height;
    [[NSColor colorWithRed:0.25 green:0.85 blue:0.55 alpha:0.35] setStroke];
    NSBezierPath *guide = [NSBezierPath bezierPath];
    [guide moveToPoint:NSMakePoint(0, guideY)];
    [guide lineToPoint:NSMakePoint(b.size.width, guideY)];
    [guide setLineWidth:1.0];
    [guide stroke];

    NSBezierPath *line = [NSBezierPath bezierPath];
    CGFloat stepX = b.size.width / 59.0;
    for (int i = 0; i < 60; i++) {
        int idx = (_head + i) % 60;
        float v = _samples[idx];
        if (v > maxMs) v = maxMs;
        if (v < 0.5f) v = 0.5f;
        CGFloat x = (CGFloat)i * stepX;
        CGFloat y = (CGFloat)(v / maxMs) * (b.size.height - 4.0) + 2.0;
        if (i == 0) [line moveToPoint:NSMakePoint(x, y)];
        else [line lineToPoint:NSMakePoint(x, y)];
    }
    [[NSColor colorWithRed:0.30 green:0.92 blue:0.68 alpha:0.95] setStroke];
    [line setLineWidth:1.6];
    [line stroke];
}
@end

@interface GeyserHudView : NSVisualEffectView
@property (nonatomic, strong) NSTextField *primaryLabel;
@property (nonatomic, strong) NSTextField *secondaryLabel;
@property (nonatomic, strong) NSTextField *tertiaryLabel;
@property (nonatomic, strong) GeyserSparklineView *sparkline;
@end

@implementation GeyserHudView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.material = NSVisualEffectMaterialHUDWindow;
        self.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        self.state = NSVisualEffectStateActive;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 12.0;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.16].CGColor;
        self.layer.masksToBounds = YES;

        _primaryLabel = [NSTextField labelWithString:@"120.0 FPS  ·  1920×1200 HEVC  ·  Drops: 0"];
        _primaryLabel.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightSemibold];
        _primaryLabel.textColor = [NSColor colorWithRed:0.36 green:0.96 blue:0.70 alpha:1.0];
        _primaryLabel.frame = NSMakeRect(12, 68, frame.size.width - 24, 18);
        [self addSubview:_primaryLabel];

        _secondaryLabel = [NSTextField labelWithString:@"Host 0.8ms · Net 0.3ms · Dec 0.5ms · 60.0 Mbps · FEC 0"];
        _secondaryLabel.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
        _secondaryLabel.textColor = [NSColor colorWithWhite:0.92 alpha:0.9];
        _secondaryLabel.frame = NSMakeRect(12, 48, frame.size.width - 24, 16);
        [self addSubview:_secondaryLabel];

        _tertiaryLabel = [NSTextField labelWithString:@"Audio 35.0ms (0 underruns) · GPU 0.0ms · MetalFX · ANE FG · P99 0.0ms"];
        _tertiaryLabel.font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightRegular];
        _tertiaryLabel.textColor = [NSColor colorWithRed:0.70 green:0.86 blue:1.0 alpha:0.92];
        _tertiaryLabel.frame = NSMakeRect(12, 30, frame.size.width - 24, 15);
        [self addSubview:_tertiaryLabel];

        _sparkline = [[GeyserSparklineView alloc] initWithFrame:NSMakeRect(12, 8, frame.size.width - 24, 18)];
        [self addSubview:_sparkline];
    }
    return self;
}
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil; // Always click-through so gameplay is never obstructed!
}
@end

// -----------------------------------------------------------------------------
// Native Metal Stream Viewport + Raw Mouse / Keyboard / Trackpad Responder
// -----------------------------------------------------------------------------

@interface GeyserStreamView : NSView
@property (nonatomic, strong) GeyserHudView *hudView;
@property (nonatomic, strong) NSTextField *captureToast;
@property (nonatomic, assign) BOOL hdrEnabled;
- (void)toggleHud;
- (void)togglePointerLock;
@end

@implementation GeyserStreamView {
    NSUInteger _lastModFlags;
}

+ (Class)layerClass { return [CAMetalLayer class]; }

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    return layer;
}

- (instancetype)initWithFrame:(NSRect)frame hdr:(BOOL)hdr {
    self = [super initWithFrame:frame];
    if (self) {
        _hdrEnabled = hdr;
        self.wantsLayer = YES;
        CAMetalLayer *ml = (CAMetalLayer *)self.layer;
        CGFloat scale = NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 2.0;
        ml.contentsScale = scale;
        ml.drawableSize = CGSizeMake(frame.size.width * scale, frame.size.height * scale);
        geyser_cli_metal_attach_layer((__bridge void *)ml, hdr ? 1 : 0);

        _hudView = [[GeyserHudView alloc] initWithFrame:NSMakeRect(16, frame.size.height - 112, 650, 94)];
        _hudView.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
        [self addSubview:_hudView];

        _captureToast = [NSTextField labelWithString:@"  ⌃⌥⌘G Pointer Lock  ·  ⌥⌘O HUD  ·  ⌃⌘F Fullscreen  ·  ⌘. Disconnect  "];
        _captureToast.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        _captureToast.textColor = [NSColor colorWithWhite:0.9 alpha:0.85];
        _captureToast.drawsBackground = YES;
        _captureToast.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.68];
        _captureToast.wantsLayer = YES;
        _captureToast.layer.cornerRadius = 8.0;
        _captureToast.layer.masksToBounds = YES;
        _captureToast.alignment = NSTextAlignmentCenter;
        _captureToast.frame = NSMakeRect((frame.size.width - 440) / 2, 16, 440, 24);
        _captureToast.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMaxYMargin;
        [self addSubview:_captureToast];

        NSTrackingArea *ta = [[NSTrackingArea alloc] initWithRect:self.bounds
            options:(NSTrackingActiveAlways | NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingInVisibleRect)
              owner:self userInfo:nil];
        [self addTrackingArea:ta];
    }
    return self;
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    // Seamless Single-App UX: when pointer lock is off, gliding out of the game window
    // immediately restores the native macOS cursor so switching to Safari/Messages feels native.
    if (!geyser_cli_input_is_pointer_locked()) {
        [[NSCursor arrowCursor] set];
    }
}

- (void)layout {
    [super layout];
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    CGFloat scale = self.window.backingScaleFactor > 0 ? self.window.backingScaleFactor : 2.0;
    ml.contentsScale = scale;
    ml.drawableSize = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
}

- (BOOL)acceptsFirstResponder { return YES; }

- (void)toggleHud {
    self.hudView.hidden = !self.hudView.hidden;
}

- (void)togglePointerLock {
    BOOL next = !geyser_cli_input_is_pointer_locked();
    geyser_cli_input_set_pointer_lock(next ? 1 : 0);
    self.captureToast.stringValue = next
        ? @"  Pointer Locked (Raw FPS Mouse)  ·  Press ⌃⌥⌘G to Release  "
        : @"  ⌃⌥⌘G Pointer Lock  ·  ⌥⌘O HUD  ·  ⌥⌘U MetalFX  ·  ⌥⌘I ANE FrameGen  ";
}

- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags f = event.modifierFlags;
    // Native macOS shortcut chords (never leaked to Windows!)
    if ((f & NSEventModifierFlagControl) && (f & NSEventModifierFlagOption) && (f & NSEventModifierFlagCommand) && event.keyCode == 0x05) {
        [self togglePointerLock]; // ⌃⌥⌘G
        return;
    }
    if ((f & NSEventModifierFlagOption) && (f & NSEventModifierFlagCommand) && event.keyCode == 0x1F) {
        [self toggleHud]; // ⌥⌘O
        return;
    }
    if ((f & NSEventModifierFlagOption) && (f & NSEventModifierFlagCommand) && event.keyCode == 0x20) {
        int32_t next = geyser_cli_ai_get_upscale() ? 0 : 1;
        geyser_cli_ai_set_upscale(next); // ⌥⌘U: MetalFX Spatial AI Upscaler
        self.captureToast.stringValue = next
            ? @"  MetalFX AI Upscaling: ON (Retina Spatial Scaler)  "
            : @"  MetalFX AI Upscaling: OFF (Direct Shader)  ";
        return;
    }
    if ((f & NSEventModifierFlagOption) && (f & NSEventModifierFlagCommand) && event.keyCode == 0x22) {
        int32_t next = geyser_cli_ai_get_framegen() ? 0 : 1;
        geyser_cli_ai_set_framegen(next); // ⌥⌘I: Apple Silicon ANE 60->120Hz Frame-Gen
        self.captureToast.stringValue = next
            ? @"  ANE AI Frame-Gen (60→120Hz): ON (Auto-Bypass Static/120Hz)  "
            : @"  ANE AI Frame-Gen: OFF (Native Host Cadence)  ";
        return;
    }
    if ((f & NSEventModifierFlagControl) && (f & NSEventModifierFlagCommand) && event.keyCode == 0x03) {
        [self.window toggleFullScreen:nil]; // ⌃⌘F
        return;
    }
    if ((f & NSEventModifierFlagCommand) && event.keyCode == 0x2F) {
        // ⌘. Disconnect stream cleanly (exits Fullscreen Space before closing)
        [NSApp sendAction:@selector(actionStopStream:) to:nil from:self];
        return;
    }
    if ((f & NSEventModifierFlagCommand) && event.keyCode == 0x0C) {
        [NSApp terminate:nil]; // ⌘Q
        return;
    }
    geyser_cli_input_push_internal(1, 1, (uint32_t)event.keyCode, 0, 0);
}

- (void)keyUp:(NSEvent *)event {
    geyser_cli_input_push_internal(1, 0, (uint32_t)event.keyCode, 0, 0);
}

- (void)flagsChanged:(NSEvent *)event {
    NSUInteger now = event.modifierFlags;
    uint16_t kc = event.keyCode;
    NSEventModifierFlags mask = 0;
    if (kc == 0x37 || kc == 0x36) mask = NSEventModifierFlagCommand;
    else if (kc == 0x38 || kc == 0x3C) mask = NSEventModifierFlagShift;
    else if (kc == 0x3A || kc == 0x3D) mask = NSEventModifierFlagOption;
    else if (kc == 0x3B || kc == 0x3E) mask = NSEventModifierFlagControl;
    else if (kc == 0x39) mask = NSEventModifierFlagCapsLock;
    BOOL down = (mask != 0) ? ((now & mask) != 0) : (now > _lastModFlags);
    _lastModFlags = now;
    geyser_cli_input_push_internal(1, down ? 1 : 0, (uint32_t)kc, 0, 0);
}

- (void)sendMouseMove:(NSEvent *)event {
    if (geyser_cli_input_is_pointer_locked()) {
        // When GCMouse is actively delivering raw unaccelerated HID deltas for an external mouse,
        // skip NSEvent deltas to avoid double-movement (while still supporting the MacBook trackpad!).
        if (geyser_cli_input_raw_mouse_recent()) {
            return;
        }
        int32_t dx = (int32_t)llround(event.deltaX);
        int32_t dy = (int32_t)llround(event.deltaY);
        if (dx != 0 || dy != 0) {
            geyser_cli_input_push_internal(2, 0, (uint32_t)dx, (uint32_t)dy, 0);
        }
    } else {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        CGFloat w = self.bounds.size.width > 1 ? self.bounds.size.width : 1;
        CGFloat h = self.bounds.size.height > 1 ? self.bounds.size.height : 1;
        // Map cursor strictly within the aspect-fitted video rect (ignoring letterbox/pillarbox bars)
        uint32_t vw = 0, vh = 0;
        geyser_cli_metal_get_video_size(&vw, &vh);
        CGFloat vx = 0, vy = 0, vrectW = w, vrectH = h;
        if (vw > 0 && vh > 0) {
            double vidAspect = (double)vw / (double)vh;
            double dstAspect = (double)w / (double)h;
            if (vidAspect > dstAspect) {
                vrectH = w / vidAspect;
                vy = (h - vrectH) * 0.5;
            } else {
                vrectW = h * vidAspect;
                vx = (w - vrectW) * 0.5;
            }
        }
        double nx = (p.x - vx) / (vrectW > 1 ? vrectW : 1);
        double ny = 1.0 - ((p.y - vy) / (vrectH > 1 ? vrectH : 1));
        if (nx < 0.0) nx = 0.0; if (nx > 1.0) nx = 1.0;
        if (ny < 0.0) ny = 0.0; if (ny > 1.0) ny = 1.0;
        geyser_cli_input_push_internal(3, 0, (uint32_t)(nx * 65535.0), (uint32_t)(ny * 65535.0), 0);
    }
}

- (void)mouseMoved:(NSEvent *)event { [self sendMouseMove:event]; }
- (void)mouseDragged:(NSEvent *)event { [self sendMouseMove:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self sendMouseMove:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self sendMouseMove:event]; }

- (void)mouseDown:(NSEvent *)e {
    [self.window makeFirstResponder:self];
    [self sendMouseMove:e];
    geyser_cli_input_push_internal(4, 0, 1, 1, 0);
    // Temporal Ventriloquism: <2ms local Force Touch micro-pulse anchors click-to-visual perception
    [[NSHapticFeedbackManager defaultPerformer]
        performFeedbackPattern:NSHapticFeedbackPatternGeneric
               performanceTime:NSHapticFeedbackPerformanceTimeNow];
}
- (void)mouseUp:(NSEvent *)e { geyser_cli_input_push_internal(4, 0, 1, 0, 0); }
- (void)rightMouseDown:(NSEvent *)e {
    [self sendMouseMove:e];
    geyser_cli_input_push_internal(4, 0, 2, 1, 0);
    [[NSHapticFeedbackManager defaultPerformer]
        performFeedbackPattern:NSHapticFeedbackPatternGeneric
               performanceTime:NSHapticFeedbackPerformanceTimeNow];
}
- (void)rightMouseUp:(NSEvent *)e { geyser_cli_input_push_internal(4, 0, 2, 0, 0); }
- (void)otherMouseDown:(NSEvent *)e {
    [self sendMouseMove:e];
    uint32_t btn = (e.buttonNumber == 2) ? 3 : ((e.buttonNumber == 3) ? 4 : 5);
    geyser_cli_input_push_internal(4, 0, btn, 1, 0);
    [[NSHapticFeedbackManager defaultPerformer]
        performFeedbackPattern:NSHapticFeedbackPatternGeneric
               performanceTime:NSHapticFeedbackPerformanceTimeNow];
}
- (void)otherMouseUp:(NSEvent *)e {
    uint32_t btn = (e.buttonNumber == 2) ? 3 : ((e.buttonNumber == 3) ? 4 : 5);
    geyser_cli_input_push_internal(4, 0, btn, 0, 0);
}

- (void)magnifyWithEvent:(NSEvent *)event {
    // Strategy Trackpad Pinch-to-Zoom -> Windows scroll-wheel zoom ticks (RimWorld, Factorio, BG3, PoE)
    double dz = event.magnification * 360.0;
    int32_t wy = (int32_t)llround(dz);
    if (wy != 0) {
        geyser_cli_input_push_internal(5, 0, (uint32_t)wy, 0, 0);
    }
}

- (void)scrollWheel:(NSEvent *)event {
    double mult = event.hasPreciseScrollingDeltas ? 4.0 : 120.0;
    // Damp trackpad inertia momentum so flicks don't overshoot zoom in Factorio/RimWorld
    if (event.hasPreciseScrollingDeltas && event.momentumPhase != NSEventPhaseNone) {
        mult *= 0.35;
    }
    double dy = event.scrollingDeltaY * mult;
    double dx = event.scrollingDeltaX * mult;
    if (geyser_cli_input_natural_scroll_enabled() && event.isDirectionInvertedFromDevice) {
        dy = -dy;
        dx = -dx;
    }
    int32_t wy = (int32_t)llround(dy);
    int32_t wx = (int32_t)llround(dx);
    if (wy != 0 || wx != 0) {
        geyser_cli_input_push_internal(5, 0, (uint32_t)wy, (uint32_t)wx, 0);
    }
}
@end

// -----------------------------------------------------------------------------
// Native Steam Game Capsule Card View
// -----------------------------------------------------------------------------

@interface GeyserGameCardView : NSView
@property (nonatomic, assign) uint32_t appId;
@property (nonatomic, copy) NSString *gameTitle;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, strong) NSImage *artwork;
@property (nonatomic, copy) void (^onPlay)(uint32_t appId);
@end

@implementation GeyserGameCardView {
    BOOL _hovered;
    NSButton *_playBtn;
    NSImageView *_imgView;
}
- (instancetype)initWithFrame:(NSRect)frame appId:(uint32_t)appId title:(NSString *)title subtitle:(NSString *)sub artwork:(NSImage *)art {
    self = [super initWithFrame:frame];
    if (self) {
        _appId = appId;
        _gameTitle = title ?: @"Game";
        _subtitle = sub ?: @"Steam";
        _artwork = art;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 14.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.12].CGColor;

        // Subtle deterministic rich gradient tint per AppID
        CGFloat hue = fmod((double)(appId * 47 + 210), 360.0) / 360.0;
        CAGradientLayer *grad = [CAGradientLayer layer];
        grad.frame = self.bounds;
        grad.colors = @[
            (id)[NSColor colorWithHue:hue saturation:0.42 brightness:0.26 alpha:1.0].CGColor,
            (id)[NSColor colorWithHue:hue saturation:0.30 brightness:0.11 alpha:1.0].CGColor,
        ];
        grad.startPoint = CGPointMake(0, 1);
        grad.endPoint = CGPointMake(1, 0);
        [self.layer insertSublayer:grad atIndex:0];

        if (art) {
            _imgView = [[NSImageView alloc] initWithFrame:self.bounds];
            _imgView.image = art;
            _imgView.imageScaling = NSImageScaleProportionallyUpOrDown;
            [self addSubview:_imgView];
        } else {
            // Crisp typographic monogram badge when offline artwork isn't cached yet
            NSString *badge = (appId == 0) ? @"WIN" : ((appId == 1) ? @"BP" : [[title substringToIndex:MIN((NSUInteger)2, title.length)] uppercaseString]);
            NSTextField *mono = [NSTextField labelWithString:badge];
            mono.font = [NSFont systemFontOfSize:34 weight:NSFontWeightBold];
            mono.textColor = [NSColor colorWithWhite:1.0 alpha:0.22];
            mono.alignment = NSTextAlignmentCenter;
            mono.frame = NSMakeRect(10, frame.size.height * 0.48, frame.size.width - 20, 44);
            [self addSubview:mono];
        }

        // Bottom dark glass scrim for crisp legible game title
        NSView *scrim = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 74)];
        scrim.wantsLayer = YES;
        scrim.layer.backgroundColor = [NSColor colorWithWhite:0.04 alpha:0.78].CGColor;
        [self addSubview:scrim];

        NSTextField *titleLbl = [NSTextField labelWithString:_gameTitle];
        titleLbl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        titleLbl.textColor = [NSColor whiteColor];
        titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        titleLbl.frame = NSMakeRect(12, 46, frame.size.width - 24, 18);
        [scrim addSubview:titleLbl];

        NSTextField *subLbl = [NSTextField labelWithString:_subtitle];
        subLbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
        subLbl.textColor = [NSColor colorWithWhite:0.75 alpha:0.9];
        subLbl.frame = NSMakeRect(12, 28, frame.size.width - 24, 15);
        [scrim addSubview:subLbl];

        _playBtn = [NSButton buttonWithTitle:@"▶  Play" target:self action:@selector(handlePlay)];
        _playBtn.bezelStyle = NSBezelStyleRounded;
        _playBtn.frame = NSMakeRect(10, 4, frame.size.width - 20, 22);
        [scrim addSubview:_playBtn];

        NSTrackingArea *ta = [[NSTrackingArea alloc] initWithRect:self.bounds
            options:(NSTrackingActiveInKeyWindow | NSTrackingMouseEnteredAndExited | NSTrackingInVisibleRect)
              owner:self userInfo:nil];
        [self addTrackingArea:ta];
    }
    return self;
}
- (void)handlePlay {
    if (self.onPlay) self.onPlay(self.appId);
}
- (void)mouseEntered:(NSEvent *)e {
    (void)e;
    _hovered = YES;
    self.layer.borderColor = [NSColor colorWithRed:0.35 green:0.72 blue:1.0 alpha:0.85].CGColor;
    self.layer.borderWidth = 1.8;
}
- (void)mouseExited:(NSEvent *)e {
    (void)e;
    _hovered = NO;
    self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.12].CGColor;
    self.layer.borderWidth = 1.0;
}
@end

// -----------------------------------------------------------------------------
// Main Native macOS App Controller
// -----------------------------------------------------------------------------

@interface GeyserAppController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) NSWindow *mainWindow;
@property (nonatomic, strong) NSWindow *streamWindow;
@property (nonatomic, strong) GeyserStreamView *streamView;
@property (nonatomic, assign) BOOL closingStreamAfterFullScreenExit;
@property (nonatomic, strong) NSWindow *settingsWindow;
@property (nonatomic, strong) NSStatusItem *statusItem;

@property (nonatomic, strong) NSTextField *statusBadge;
@property (nonatomic, strong) NSTextField *hostHeaderLabel;
@property (nonatomic, strong) NSTextField *hostDetailLabel;
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSView *sidebarHostsContainer;
@property (nonatomic, strong) NSView *gridContentView;
@property (nonatomic, strong) NSScrollView *gridScrollView;
@property (nonatomic, strong) NSTextView *diagTextView;
@property (nonatomic, strong) NSSegmentedControl *tabControl;

@property (nonatomic, strong) NSArray<NSDictionary *> *hosts;
@property (nonatomic, strong) NSArray<NSDictionary *> *games;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSImage *> *artworkCache;
@property (nonatomic, strong) NSDictionary *diagInfo;
@property (nonatomic, strong) NSDictionary *recBundle;
@property (nonatomic, strong) NSDictionary *savedSettings;
@property (nonatomic, assign) BOOL appliedInitialRec;
@property (nonatomic, copy) NSString *selectedHostAddr;
@property (nonatomic, copy) NSString *selectedHostMac;
@property (nonatomic, assign) NSInteger selectedTab; // 0=Library, 1=Diagnostics

// Stream settings controls
@property (nonatomic, strong) NSSegmentedControl *presetControl;
@property (nonatomic, strong) NSTextField *recSummaryLabel;
@property (nonatomic, strong) NSPopUpButton *resPopup;
@property (nonatomic, strong) NSPopUpButton *fpsPopup;
@property (nonatomic, strong) NSPopUpButton *codecPopup;
@property (nonatomic, strong) NSSlider *bitrateSlider;
@property (nonatomic, strong) NSTextField *bitrateField;
@property (nonatomic, strong) NSSlider *fecSlider;
@property (nonatomic, strong) NSTextField *fecLabel;
@property (nonatomic, strong) NSButton *lockBitrateCheck;
@property (nonatomic, strong) NSButton *awdlSuppressCheck;
@property (nonatomic, strong) NSButton *casCheck;
@property (nonatomic, strong) NSButton *metalfxCheck;
@property (nonatomic, strong) NSButton *singleAppCheck;
@property (nonatomic, strong) NSButton *matchDisplayCheck;
@property (nonatomic, strong) NSButton *muteHostCheck;
@property (nonatomic, strong) NSButton *macNativeKeysCheck;
@end

static GeyserAppController *g_app_ctrl = nil;

@implementation GeyserAppController

- (instancetype)initWithDiagJson:(NSString *)diagJson {
    self = [super init];
    if (self) {
        _hosts = @[];
        _games = @[];
        _artworkCache = [NSMutableDictionary dictionary];
        _selectedTab = 0;
        if (diagJson && diagJson.length > 0) {
            NSData *d = [diagJson dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                _diagInfo = parsed;
            }
        }
    }
    return self;
}

- (void)setupMenus {
    NSMenu *mainMenu = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Geyser"];
    [appMenu addItemWithTitle:@"Preferences…" action:@selector(openPreferences:) keyEquivalent:@","];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Rescan LAN Hosts" action:@selector(actionRescan:) keyEquivalent:@"r"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Geyser" action:@selector(actionQuit:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    NSMenuItem *streamItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:streamItem];
    NSMenu *streamMenu = [[NSMenu alloc] initWithTitle:@"Stream"];
    [streamMenu addItemWithTitle:@"Stream Windows Desktop" action:@selector(actionStreamDesktop:) keyEquivalent:@"d"];
    [streamMenu addItemWithTitle:@"Add Host Manually…" action:@selector(actionAddHost:) keyEquivalent:@"n"];
    [streamMenu addItemWithTitle:@"Stop Active Stream" action:@selector(actionStopStream:) keyEquivalent:@"."];
    streamItem.submenu = streamMenu;

    [NSApp setMainMenu:mainMenu];

    // Native macOS Menu Bar Extra (NSStatusItem)
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"⚡ Geyser";
    NSMenu *barMenu = [[NSMenu alloc] init];
    [barMenu addItemWithTitle:@"Open Geyser Library" action:@selector(actionFocusWindow:) keyEquivalent:@""];
    [barMenu addItemWithTitle:@"Stream Desktop (120Hz)" action:@selector(actionStreamDesktop:) keyEquivalent:@""];
    [barMenu addItemWithTitle:@"Wake Windows PC (WoL)" action:@selector(actionWakePc:) keyEquivalent:@""];
    [barMenu addItem:[NSMenuItem separatorItem]];
    [barMenu addItemWithTitle:@"Stop Stream" action:@selector(actionStopStream:) keyEquivalent:@""];
    [barMenu addItemWithTitle:@"Quit Geyser" action:@selector(actionQuit:) keyEquivalent:@""];
    _statusItem.menu = barMenu;
}

- (void)buildMainWindow {
    NSRect frame = NSMakeRect(0, 0, 1120, 720);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                              NSWindowStyleMaskFullSizeContentView;
    _mainWindow = [[NSWindow alloc] initWithContentRect:frame styleMask:style backing:NSBackingStoreBuffered defer:NO];
    _mainWindow.releasedWhenClosed = NO;
    _mainWindow.title = @"Geyser";
    _mainWindow.titlebarAppearsTransparent = YES;
    _mainWindow.titleVisibility = NSWindowTitleHidden;
    _mainWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _mainWindow.backgroundColor = [NSColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1.0];
    _mainWindow.minSize = NSMakeSize(860, 560);
    _mainWindow.delegate = self;
    [_mainWindow center];

    NSView *root = _mainWindow.contentView;
    root.wantsLayer = YES;
    root.layer.backgroundColor = [NSColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1.0].CGColor;

    // 1. Vibrant Native macOS Left Sidebar (260px wide)
    NSVisualEffectView *sidebar = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 260, frame.size.height)];
    sidebar.material = NSVisualEffectMaterialSidebar;
    sidebar.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    sidebar.state = NSVisualEffectStateActive;
    sidebar.autoresizingMask = NSViewHeightSizable | NSViewMaxXMargin;
    [root addSubview:sidebar];

    NSTextField *brand = [NSTextField labelWithString:@"⚡ Geyser"];
    brand.font = [NSFont systemFontOfSize:20 weight:NSFontWeightBold];
    brand.textColor = [NSColor whiteColor];
    brand.frame = NSMakeRect(20, frame.size.height - 62, 220, 26);
    brand.autoresizingMask = NSViewMinYMargin;
    [sidebar addSubview:brand];

    NSTextField *tagline = [NSTextField labelWithString:@"Native Blood Steam Streaming"];
    tagline.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    tagline.textColor = [NSColor colorWithWhite:0.65 alpha:1.0];
    tagline.frame = NSMakeRect(20, frame.size.height - 80, 220, 16);
    tagline.autoresizingMask = NSViewMinYMargin;
    [sidebar addSubview:tagline];

    NSTextField *hostsHdr = [NSTextField labelWithString:@"COMPUTERS ON LAN"];
    hostsHdr.font = [NSFont systemFontOfSize:10 weight:NSFontWeightBold];
    hostsHdr.textColor = [NSColor colorWithWhite:0.55 alpha:1.0];
    hostsHdr.frame = NSMakeRect(20, frame.size.height - 114, 220, 14);
    hostsHdr.autoresizingMask = NSViewMinYMargin;
    [sidebar addSubview:hostsHdr];

    _sidebarHostsContainer = [[GeyserFlippedView alloc] initWithFrame:NSMakeRect(12, 120, 236, frame.size.height - 240)];
    _sidebarHostsContainer.autoresizingMask = NSViewHeightSizable;
    [sidebar addSubview:_sidebarHostsContainer];

    NSButton *addHostBtn = [NSButton buttonWithTitle:@"+ Connect Host…" target:self action:@selector(actionAddHost:)];
    addHostBtn.bezelStyle = NSBezelStyleRounded;
    addHostBtn.frame = NSMakeRect(16, 74, 228, 30);
    addHostBtn.autoresizingMask = NSViewMaxYMargin;
    [sidebar addSubview:addHostBtn];

    NSButton *rescanBtn = [NSButton buttonWithTitle:@"↻ Rescan LAN" target:self action:@selector(actionRescan:)];
    rescanBtn.bezelStyle = NSBezelStyleRounded;
    rescanBtn.frame = NSMakeRect(16, 40, 110, 28);
    rescanBtn.autoresizingMask = NSViewMaxYMargin;
    [sidebar addSubview:rescanBtn];

    NSButton *prefsBtn = [NSButton buttonWithTitle:@"⚙ Settings" target:self action:@selector(openPreferences:)];
    prefsBtn.bezelStyle = NSBezelStyleRounded;
    prefsBtn.frame = NSMakeRect(134, 40, 110, 28);
    prefsBtn.autoresizingMask = NSViewMaxYMargin;
    [sidebar addSubview:prefsBtn];

    _statusBadge = [NSTextField labelWithString:@"● Scanning LAN…"];
    _statusBadge.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    _statusBadge.textColor = [NSColor colorWithRed:0.40 green:0.86 blue:1.0 alpha:1.0];
    _statusBadge.frame = NSMakeRect(18, 12, 224, 18);
    _statusBadge.autoresizingMask = NSViewMaxYMargin;
    [sidebar addSubview:_statusBadge];

    // 2. Right Main Content Area
    CGFloat contentX = 260;
    CGFloat contentW = frame.size.width - contentX;

    // Header Hero Banner
    NSView *header = [[NSView alloc] initWithFrame:NSMakeRect(contentX, frame.size.height - 132, contentW, 132)];
    header.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    header.wantsLayer = YES;
    header.layer.backgroundColor = [NSColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1.0].CGColor;
    [root addSubview:header];

    _hostHeaderLabel = [NSTextField labelWithString:@"Ready to Stream"];
    _hostHeaderLabel.font = [NSFont systemFontOfSize:24 weight:NSFontWeightBold];
    _hostHeaderLabel.textColor = [NSColor whiteColor];
    _hostHeaderLabel.frame = NSMakeRect(24, 72, contentW - 260, 30);
    _hostHeaderLabel.autoresizingMask = NSViewWidthSizable;
    [header addSubview:_hostHeaderLabel];

    _hostDetailLabel = [NSTextField labelWithString:@"Apple Silicon VideoToolbox + Metal 120Hz ProMotion + Reed-Solomon FEC"];
    _hostDetailLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    _hostDetailLabel.textColor = [NSColor colorWithWhite:0.70 alpha:1.0];
    _hostDetailLabel.frame = NSMakeRect(24, 50, contentW - 260, 18);
    _hostDetailLabel.autoresizingMask = NSViewWidthSizable;
    [header addSubview:_hostDetailLabel];

    NSButton *desktopBtn = [NSButton buttonWithTitle:@"▶  Stream Desktop" target:self action:@selector(actionStreamDesktop:)];
    desktopBtn.bezelStyle = NSBezelStyleRounded;
    desktopBtn.keyEquivalent = @"\r";
    desktopBtn.frame = NSMakeRect(contentW - 190, 62, 166, 34);
    desktopBtn.autoresizingMask = NSViewMinXMargin;
    [header addSubview:desktopBtn];

    _tabControl = [NSSegmentedControl segmentedControlWithLabels:@[@"Steam Library", @"Frame-Drop Diagnostics"]
                                                    trackingMode:NSSegmentSwitchTrackingSelectOne
                                                          target:self
                                                          action:@selector(actionSwitchTab:)];
    _tabControl.selectedSegment = 0;
    _tabControl.frame = NSMakeRect(24, 12, 300, 26);
    [header addSubview:_tabControl];

    _searchField = [[NSSearchField alloc] initWithFrame:NSMakeRect(contentW - 254, 12, 230, 26)];
    _searchField.placeholderString = @"Search Steam games…";
    _searchField.delegate = self;
    _searchField.autoresizingMask = NSViewMinXMargin;
    [header addSubview:_searchField];

    // Scrollable Library Grid (flipped coordinate system so cards always start crisply at the top!)
    _gridScrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(contentX, 0, contentW, frame.size.height - 132)];
    _gridScrollView.hasVerticalScroller = YES;
    _gridScrollView.drawsBackground = YES;
    _gridScrollView.backgroundColor = [NSColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1.0];
    _gridScrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _gridContentView = [[GeyserFlippedView alloc] initWithFrame:NSMakeRect(0, 0, contentW, frame.size.height - 132)];
    _gridContentView.wantsLayer = YES;
    _gridContentView.layer.backgroundColor = [NSColor colorWithRed:0.07 green:0.08 blue:0.11 alpha:1.0].CGColor;
    _gridScrollView.documentView = _gridContentView;
    [root addSubview:_gridScrollView];

    // Diagnostics Panel (hidden until Diagnostics tab selected)
    _diagTextView = [[NSTextView alloc] initWithFrame:NSMakeRect(contentX + 24, 24, contentW - 48, frame.size.height - 172)];
    _diagTextView.editable = NO;
    _diagTextView.drawsBackground = YES;
    _diagTextView.backgroundColor = [NSColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];
    _diagTextView.textColor = [NSColor colorWithWhite:0.92 alpha:1.0];
    _diagTextView.font = [NSFont monospacedSystemFontOfSize:12.5 weight:NSFontWeightRegular];
    _diagTextView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _diagTextView.hidden = YES;
    [self populateDiagnosticsView];
    [root addSubview:_diagTextView];

    [self rebuildHostsSidebar];
    [self rebuildLibraryGrid];

    [_mainWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)populateDiagnosticsView {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"GEYSER vs STOCK STEAM REMOTE PLAY — LIVE DIAGNOSTICS\n"];
    [s appendString:@"=====================================================================\n\n"];
    if (_diagInfo && [_diagInfo[@"findings"] isKindOfClass:[NSArray class]] && [_diagInfo[@"findings"] count] > 0) {
        [s appendFormat:@"Detected Active Steam Windows Host : %@\n", _diagInfo[@"detected_host_ip"] ?: @"Unknown"];
        [s appendFormat:@"MacBook Pro Native Display         : %@\n", _diagInfo[@"detected_desktop_mode"] ?: @"Retina 120Hz"];
        [s appendFormat:@"Stock Steam Active Stream          : %@\n\n", _diagInfo[@"detected_stream_resolution"] ?: @"Unknown"];
        [s appendString:@"ROOT CAUSES OF STOCK STEAM FRAME DROPS (detected in /tmp/streaming_client.log):\n\n"];
        for (NSString *finding in _diagInfo[@"findings"]) {
            [s appendFormat:@"  • %@\n\n", finding];
        }
    } else {
        [s appendString:@"No active stock Steam streaming_client.log issues detected.\n\n"];
    }
    [s appendString:@"GEYSER NATIVE BLOOD PIPELINE ADVANTAGES:\n"];
    [s appendString:@"  ✓ 100% Blood core: zero-GC, verified 0 heap allocations on UDP hot path\n"];
    [s appendString:@"  ✓ CAMetalDisplayLink ProMotion VRR pacing + Age-of-Information latest-frame handoff\n"];
    [s appendString:@"  ✓ Luma-Guided Chroma Reconstruction + Metal CAS for crisp Retina IDE/UI text\n"];
    [s appendString:@"  ✓ Build-to-Lossless static-frame refinement snaps text sharp when scrolling stops\n"];
    [s appendString:@"  ✓ Tooth frame-size-aware Reed-Solomon FEC + 5s GOP minimizes Wi-Fi IDR bursts\n"];
    [s appendString:@"  ✓ Mosh SSP idempotent input state sync prevents stuck keys on dropped UDP packets\n"];
    [s appendString:@"  ✓ Automatic 1080B MTU clamping for Tailscale/WireGuard WAN links\n\n"];

    // Live macOS Wi-Fi / AWDL / Tailscale / Thunderbolt Bridge probe
    uint8_t netBuf[256] = {0};
    int32_t netLen = geyser_cli_probe_network_health(netBuf, sizeof(netBuf));
    if (netLen > 0) {
        NSData *nd = [NSData dataWithBytes:netBuf length:(NSUInteger)netLen];
        NSDictionary *net = [NSJSONSerialization JSONObjectWithData:nd options:0 error:nil];
        if ([net isKindOfClass:[NSDictionary class]]) {
            BOOL awdl = [net[@"awdl_active"] boolValue];
            BOOL ts = [net[@"tailscale_active"] boolValue];
            BOOL tb = [net[@"thunderbolt_bridge"] boolValue];
            NSString *pif = net[@"primary_if"] ?: @"en0";
            [s appendString:@"LIVE MACOS NETWORK HEALTH:\n"];
            [s appendFormat:@"  • Primary Interface  : %@%@\n", pif, tb ? @" (+ Thunderbolt Bridge active)" : @""];
            [s appendFormat:@"  • Tailscale / WG WAN : %@\n", ts ? @"Active (auto 1080B MTU clamping enabled)" : @"Not detected (LAN 1350B MTU)"];
            if (awdl) {
                [s appendString:@"  ⚠ AWDL (awdl0) ACTIVE: macOS AirDrop/AirPlay radio-hopping can cause periodic 50–150ms Wi-Fi spikes.\n"];
                [s appendString:@"    Auto-Fix: Run ./scripts/install-awdl-helper.sh once so Geyser automatically pauses awdl0 while streaming.\n"];
                [s appendString:@"    Or pin your 5GHz Wi-Fi AP to Channel 44 or 149.\n"];
            } else {
                [s appendString:@"  ✓ AWDL (awdl0)       : Inactive (zero AirDrop radio-hop stutter)\n"];
            }
        }
    }
    _diagTextView.string = s;
}

- (void)rebuildHostsSidebar {
    for (NSView *v in [_sidebarHostsContainer.subviews copy]) [v removeFromSuperview];
    CGFloat y = 4.0;

    if (_hosts.count == 0) {
        NSTextField *empty = [NSTextField labelWithString:@"Scanning your network…\nRun geyser-host on Windows\nor click '+ Connect Host…'."];
        empty.font = [NSFont systemFontOfSize:11.5];
        empty.textColor = [NSColor colorWithWhite:0.60 alpha:1.0];
        empty.frame = NSMakeRect(8, 8, 220, 60);
        [_sidebarHostsContainer addSubview:empty];
        return;
    }

    for (NSDictionary *h in _hosts) {
        NSString *name = h[@"host_name"] ?: @"PC";
        NSString *ip = h[@"ip"] ?: @"127.0.0.1";
        NSNumber *port = h[@"control_port"] ?: @(47984);
        NSString *gpu = h[@"gpu_name"] ?: @"Hardware GPU";
        NSString *addr = [NSString stringWithFormat:@"%@:%@", ip, port];
        if (!_selectedHostAddr) {
            _selectedHostAddr = addr;
            _selectedHostMac = h[@"mac_address"] ?: @"";
            _hostHeaderLabel.stringValue = name;
            _hostDetailLabel.stringValue = [NSString stringWithFormat:@"%@  ·  %@", gpu, h[@"os"] ?: @""];
        }
        BOOL isSelected = (_selectedHostAddr && [_selectedHostAddr isEqualToString:addr]);

        NSButton *card = [[NSButton alloc] initWithFrame:NSMakeRect(4, y, 228, 66)];
        card.bordered = NO;
        card.wantsLayer = YES;
        card.layer.cornerRadius = 10.0;
        card.layer.backgroundColor = isSelected
            ? [NSColor colorWithRed:0.18 green:0.45 blue:0.88 alpha:0.35].CGColor
            : [NSColor colorWithWhite:1.0 alpha:0.06].CGColor;
        card.title = @"";
        card.target = self;
        card.action = @selector(actionClickHostCard:);
        card.identifier = addr;

        NSTextField *nLbl = [NSTextField labelWithString:[NSString stringWithFormat:@"●  %@", name]];
        nLbl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        nLbl.textColor = [NSColor colorWithRed:0.38 green:0.95 blue:0.68 alpha:1.0];
        nLbl.frame = NSMakeRect(10, 8, 208, 18);
        [card addSubview:nLbl];

        NSTextField *gLbl = [NSTextField labelWithString:gpu];
        gLbl.font = [NSFont systemFontOfSize:10.5];
        gLbl.textColor = [NSColor colorWithWhite:0.76 alpha:1.0];
        gLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        gLbl.frame = NSMakeRect(10, 28, 208, 15);
        [card addSubview:gLbl];

        NSTextField *aLbl = [NSTextField labelWithString:addr];
        aLbl.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
        aLbl.textColor = [NSColor colorWithWhite:0.55 alpha:1.0];
        aLbl.frame = NSMakeRect(10, 45, 208, 14);
        [card addSubview:aLbl];

        [_sidebarHostsContainer addSubview:card];
        y += 74.0;
    }
}

- (void)rebuildLibraryGrid {
    for (NSView *v in [_gridContentView.subviews copy]) [v removeFromSuperview];

    NSString *query = [_searchField.stringValue lowercaseString];
    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    for (NSDictionary *g in _games) {
        NSString *name = g[@"name"] ?: @"";
        if (query.length == 0 || [[name lowercaseString] containsString:query]) {
            [filtered addObject:g];
        }
    }

    CGFloat viewW = _gridScrollView.bounds.size.width;
    CGFloat cardW = 180.0;
    CGFloat cardH = 240.0;
    CGFloat gap = 18.0;
    CGFloat pad = 24.0;
    NSInteger cols = MAX(1, (NSInteger)((viewW - pad * 2 + gap) / (cardW + gap)));
    NSInteger rows = MAX(1, ((NSInteger)filtered.count + cols - 1) / cols);
    CGFloat totalH = MAX(_gridScrollView.bounds.size.height, pad * 2 + rows * (cardH + gap));

    _gridContentView.frame = NSMakeRect(0, 0, viewW, totalH);

    if (filtered.count == 0) {
        NSTextField *lbl = [NSTextField labelWithString:@"Select a Windows or Demo Host on the left to browse your Steam Library."];
        lbl.font = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
        lbl.textColor = [NSColor colorWithWhite:0.55 alpha:1.0];
        lbl.alignment = NSTextAlignmentCenter;
        lbl.frame = NSMakeRect(40, totalH * 0.55, viewW - 80, 26);
        [_gridContentView addSubview:lbl];
        return;
    }

    for (NSUInteger i = 0; i < filtered.count; i++) {
        NSDictionary *g = filtered[i];
        uint32_t appId = [g[@"app_id"] unsignedIntValue];
        NSString *name = g[@"name"] ?: @"Steam Game";
        uint64_t sz = [g[@"size_on_disk"] unsignedLongLongValue];
        NSString *sub = (appId == 0) ? @"Full Windows Desktop"
                      : (appId == 1) ? @"Controller Console Mode"
                      : (sz > 1073741824ULL ? [NSString stringWithFormat:@"%.1f GB · Steam", (double)sz / 1073741824.0]
                                            : [NSString stringWithFormat:@"AppID %u · Steam", appId]);

        NSInteger col = (NSInteger)(i % (NSUInteger)cols);
        NSInteger row = (NSInteger)(i / (NSUInteger)cols);
        CGFloat x = pad + col * (cardW + gap);
        CGFloat y = pad + row * (cardH + gap);

        NSImage *art = _artworkCache[@(appId)];
        GeyserGameCardView *card = [[GeyserGameCardView alloc] initWithFrame:NSMakeRect(x, y, cardW, cardH)
                                                                       appId:appId title:name subtitle:sub artwork:art];
        card.onPlay = ^(uint32_t aid) {
            push_ui_cmd(2, aid, nil, nil);
        };
        [_gridContentView addSubview:card];
    }
}

- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == _searchField) [self rebuildLibraryGrid];
}

static uint32_t g_last_sent_resize_w = 0;
static uint32_t g_last_sent_resize_h = 0;

- (void)queueStreamResizeIfChanged {
    if (!_streamWindow || !_streamView) return;
    CGFloat scale = _streamWindow.backingScaleFactor > 0 ? _streamWindow.backingScaleFactor : 2.0;
    // Convert logical points to mod-2 pixel dimensions (capped at 3840x2160) for Windows single-app resize
    uint32_t pw = ((uint32_t)llround(_streamView.bounds.size.width * scale)) & ~1u;
    uint32_t ph = ((uint32_t)llround(_streamView.bounds.size.height * scale)) & ~1u;
    if (pw >= 320 && ph >= 240) {
        if (pw > 3840) pw = 3840;
        if (ph > 2160) ph = 2160;
        if (pw != g_last_sent_resize_w || ph != g_last_sent_resize_h) {
            g_last_sent_resize_w = pw;
            g_last_sent_resize_h = ph;
            atomic_store(&g_pending_resize_w, pw);
            atomic_store(&g_pending_resize_h, ph);
            atomic_store(&g_pending_resize_flag, 1);
        }
    }
}

- (void)windowDidResize:(NSNotification *)notification {
    if (notification.object == _mainWindow) {
        [self rebuildHostsSidebar];
        [self rebuildLibraryGrid];
    } else if (notification.object == _streamWindow && !_streamWindow.inLiveResize) {
        // Handle macOS Sequoia/Tahoe window tiling & Zoom/Maximize (which bypass windowDidEndLiveResize)
        [self queueStreamResizeIfChanged];
    }
}

- (void)closeStreamWindowSafely {
    atomic_store(&g_stream_stop_flag, 1);
    g_last_sent_resize_w = 0;
    g_last_sent_resize_h = 0;
    geyser_cli_video_set_occluded(0);
    geyser_cli_set_awdl_suppressed(0);
    geyser_cli_input_set_pointer_lock(0);
    geyser_cli_metal_attach_layer(NULL, 0);
    if (!_streamWindow) return;
    if ((_streamWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        if (!_closingStreamAfterFullScreenExit) {
            _closingStreamAfterFullScreenExit = YES;
            [_streamWindow toggleFullScreen:nil];
        }
        return;
    }
    [_streamWindow close];
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    if (notification.object == _streamWindow) {
        [self queueStreamResizeIfChanged];
    }
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    if (notification.object == _streamWindow) {
        BOOL visible = (_streamWindow.occlusionState & NSWindowOcclusionStateVisible) != 0;
        geyser_cli_video_set_occluded(visible ? 0 : 1);
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    if (notification.object == _streamWindow) {
        // Release all held keys/modifiers when stream window loses focus (Mosh SSP safety)
        geyser_cli_input_push_internal(8, 0, 0, 0, 0);
    }
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    if (notification.object == _streamWindow && _closingStreamAfterFullScreenExit) {
        _closingStreamAfterFullScreenExit = NO;
        [_streamWindow close];
    }
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    if (window == _streamWindow && _closingStreamAfterFullScreenExit) {
        _closingStreamAfterFullScreenExit = NO;
        [_streamWindow close];
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == _streamWindow) {
        atomic_store(&g_stream_stop_flag, 1);
        geyser_cli_input_set_pointer_lock(0);
        geyser_cli_metal_attach_layer(NULL, 0);
        _closingStreamAfterFullScreenExit = NO;
        _streamWindow.delegate = nil;
        _streamWindow = nil;
        _streamView = nil;
        push_ui_cmd(3, 0, nil, nil);
    } else if (notification.object == _mainWindow) {
        atomic_store(&g_stream_stop_flag, 1);
        geyser_cli_set_awdl_suppressed(0);
        push_ui_cmd(7, 0, nil, nil);
        [NSApp terminate:nil];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    geyser_cli_set_awdl_suppressed(0);
}

// Actions
- (void)actionSwitchTab:(NSSegmentedControl *)sender {
    _selectedTab = sender.selectedSegment;
    _gridScrollView.hidden = (_selectedTab != 0);
    _diagTextView.hidden = (_selectedTab != 1);
}

- (void)actionClickHostCard:(NSButton *)sender {
    NSString *addr = sender.identifier;
    if (!addr) return;
    _selectedHostAddr = addr;
    for (NSDictionary *h in _hosts) {
        NSString *a = [NSString stringWithFormat:@"%@:%@", h[@"ip"] ?: @"", h[@"control_port"] ?: @(47984)];
        if ([a isEqualToString:addr]) {
            _selectedHostMac = h[@"mac_address"] ?: @"";
            _hostHeaderLabel.stringValue = h[@"host_name"] ?: addr;
            _hostDetailLabel.stringValue = [NSString stringWithFormat:@"%@  ·  %@", h[@"gpu_name"] ?: @"GPU", h[@"os"] ?: @""];
            break;
        }
    }
    [self rebuildHostsSidebar];
    push_ui_cmd(1, 0, addr, @"");
}

- (void)actionStreamDesktop:(id)sender {
    (void)sender;
    push_ui_cmd(2, 0, nil, nil);
}

- (void)actionStopStream:(id)sender {
    (void)sender;
    push_ui_cmd(3, 0, nil, nil);
    [self closeStreamWindowSafely];
}

- (void)actionRescan:(id)sender {
    (void)sender;
    push_ui_cmd(4, 0, nil, nil);
}

- (void)actionWakePc:(id)sender {
    (void)sender;
    if (_selectedHostMac.length >= 12) {
        push_ui_cmd(5, 0, _selectedHostMac, nil);
    }
}

- (void)actionFocusWindow:(id)sender {
    (void)sender;
    [_mainWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)actionQuit:(id)sender {
    (void)sender;
    atomic_store(&g_stream_stop_flag, 1);
    push_ui_cmd(7, 0, nil, nil);
    [NSApp terminate:nil];
}

- (void)actionAddHost:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Connect to Windows PC";
    alert.informativeText = @"Enter your Windows PC's LAN IP:Port (default port 47984):";
    [alert addButtonWithTitle:@"Connect"];
    [alert addButtonWithTitle:@"Cancel"];

    NSView *acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 32)];
    NSString *defaultIp = _diagInfo[@"detected_host_ip"];
    NSString *prefill = (defaultIp && defaultIp.length > 0)
        ? [NSString stringWithFormat:@"%@:47984", defaultIp]
        : @"192.168.1.81:47984";
    NSTextField *addrField = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 300, 24)];
    addrField.stringValue = prefill;
    addrField.placeholderString = @"192.168.1.81:47984";
    [acc addSubview:addrField];
    alert.accessoryView = acc;

    [alert beginSheetModalForWindow:_mainWindow completionHandler:^(NSModalResponse resp) {
        if (resp == NSAlertFirstButtonReturn) {
            NSString *addr = [addrField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (addr.length > 0) {
                self.selectedHostAddr = addr;
                push_ui_cmd(1, 0, addr, @"");
            }
        }
    }];
}

- (void)openPreferences:(id)sender {
    (void)sender;
    if (!_settingsWindow) {
        _settingsWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 621)
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
              backing:NSBackingStoreBuffered defer:NO];
        _settingsWindow.releasedWhenClosed = NO;
        _settingsWindow.title = @"Geyser Stream Settings";
        _settingsWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [_settingsWindow center];

        NSView *v = _settingsWindow.contentView;
        CGFloat y = 574;

        // Smart Presets + Auto-Tune Row
        NSTextField *pL = [NSTextField labelWithString:@"Preset:"];
        pL.frame = NSMakeRect(24, y, 70, 22); [v addSubview:pL];
        _presetControl = [NSSegmentedControl segmentedControlWithLabels:@[@"Recommended", @"Best Quality", @"Lowest Latency"]
                                                           trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                 target:self
                                                                 action:@selector(actionSelectPreset:)];
        _presetControl.selectedSegment = 0;
        _presetControl.frame = NSMakeRect(96, y - 2, 290, 26);
        [v addSubview:_presetControl];

        NSButton *autoBtn = [NSButton buttonWithTitle:@"↻ Auto-Tune" target:self action:@selector(actionAutoTune:)];
        autoBtn.bezelStyle = NSBezelStyleRounded;
        autoBtn.frame = NSMakeRect(394, y - 2, 86, 26);
        [v addSubview:autoBtn];
        y -= 30;

        _recSummaryLabel = [NSTextField labelWithString:@"Connect to your PC to auto-detect monitor modes & Wi-Fi speed."];
        _recSummaryLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        _recSummaryLabel.textColor = [NSColor colorWithRed:0.38 green:0.92 blue:0.70 alpha:1.0];
        _recSummaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _recSummaryLabel.frame = NSMakeRect(24, y, 456, 18);
        [v addSubview:_recSummaryLabel];
        y -= 36;

        uint32_t nw = 2560, nh = 1600, nhz = 120;
        geyser_cli_native_display_mode(&nw, &nh, &nhz);

        NSTextField *rL = [NSTextField labelWithString:@"Resolution:"];
        rL.frame = NSMakeRect(24, y, 130, 22); [v addSubview:rL];
        _resPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(160, y - 2, 314, 26)];
        [_resPopup addItemsWithTitles:@[
            [NSString stringWithFormat:@"Native Display (%u × %u)", nw, nh],
            @"3840 × 2160 (4K UHD)",
            @"3456 × 2234 (16\" MacBook Pro Native)",
            @"3024 × 1964 (14\" MacBook Pro Native)",
            @"2560 × 1600 (16:10 Retina)",
            @"2560 × 1440 (16:9 QHD)",
            @"1920 × 1200 (16:10)",
            @"1920 × 1080 (16:9 FHD)"
        ]];
        [_resPopup selectItemAtIndex:6]; // Default 1920x1200 until host probe arrives
        [v addSubview:_resPopup];
        y -= 40;

        NSTextField *fL = [NSTextField labelWithString:@"Refresh Rate:"];
        fL.frame = NSMakeRect(24, y, 130, 22); [v addSubview:fL];
        _fpsPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(160, y - 2, 314, 26)];
        [_fpsPopup addItemsWithTitles:@[
            [NSString stringWithFormat:@"Native Display (%u Hz)", nhz],
            @"240 Hz",
            @"144 Hz",
            @"120 Hz (ProMotion)",
            @"60 Hz"
        ]];
        [_fpsPopup selectItemAtIndex:3];
        [v addSubview:_fpsPopup];
        y -= 40;

        NSTextField *cL = [NSTextField labelWithString:@"Video Codec:"];
        cL.frame = NSMakeRect(24, y, 130, 22); [v addSubview:cL];
        _codecPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(160, y - 2, 314, 26)];
        [_codecPopup addItemsWithTitles:@[@"HEVC (H.265 Hardware)", @"HEVC 10-bit HDR (EDR)", @"H.264 (Low-Latency AVC)"]];
        [v addSubview:_codecPopup];
        y -= 44;

        NSTextField *bL = [NSTextField labelWithString:@"Bitrate (Mbps):"];
        bL.frame = NSMakeRect(24, y, 130, 22); [v addSubview:bL];
        _bitrateSlider = [NSSlider sliderWithValue:70 minValue:10 maxValue:500 target:self action:@selector(actionBitrateChanged:)];
        _bitrateSlider.frame = NSMakeRect(160, y, 230, 22); [v addSubview:_bitrateSlider];
        _bitrateField = [[NSTextField alloc] initWithFrame:NSMakeRect(400, y - 2, 74, 24)];
        _bitrateField.stringValue = @"70";
        _bitrateField.alignment = NSTextAlignmentRight;
        _bitrateField.placeholderString = @"Any";
        [v addSubview:_bitrateField];
        y -= 38;

        _fecLabel = [NSTextField labelWithString:@"FEC Overhead: 15%"];
        _fecLabel.frame = NSMakeRect(24, y, 136, 22); [v addSubview:_fecLabel];
        _fecSlider = [NSSlider sliderWithValue:15 minValue:0 maxValue:40 target:self action:@selector(actionFecChanged:)];
        _fecSlider.frame = NSMakeRect(160, y, 314, 22); [v addSubview:_fecSlider];
        y -= 36;

        _lockBitrateCheck = [NSButton checkboxWithTitle:@"Lock Bitrate (Disable ABR Throttling)" target:nil action:nil];
        _lockBitrateCheck.state = NSControlStateValueOff;
        _lockBitrateCheck.frame = NSMakeRect(24, y, 440, 22); [v addSubview:_lockBitrateCheck];
        y -= 28;

        _awdlSuppressCheck = [NSButton checkboxWithTitle:@"Suppress macOS AWDL (awdl0) Wi-Fi stutter while streaming" target:nil action:nil];
        _awdlSuppressCheck.state = NSControlStateValueOn;
        _awdlSuppressCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_awdlSuppressCheck];
        y -= 28;

        _casCheck = [NSButton checkboxWithTitle:@"Crisp Text Mode (CfL Bilateral Chroma + Luma CAS)" target:nil action:nil];
        _casCheck.state = NSControlStateValueOn;
        _casCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_casCheck];
        y -= 28;

        _metalfxCheck = [NSButton checkboxWithTitle:@"MetalFX Spatial Upscaling (Auto-active below native res · ⌥⌘U)" target:nil action:nil];
        _metalfxCheck.state = geyser_cli_ai_get_upscale() ? NSControlStateValueOn : NSControlStateValueOff;
        _metalfxCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_metalfxCheck];
        y -= 28;

        _singleAppCheck = [NSButton checkboxWithTitle:@"Single-App Seamless Window Mode (Game-only GPU + Audio)" target:nil action:nil];
        _singleAppCheck.state = NSControlStateValueOn;
        _singleAppCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_singleAppCheck];
        y -= 28;

        _matchDisplayCheck = [NSButton checkboxWithTitle:@"Auto-match Windows display aspect ratio & restore on exit" target:nil action:nil];
        _matchDisplayCheck.state = NSControlStateValueOn;
        _matchDisplayCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_matchDisplayCheck];
        y -= 28;

        _muteHostCheck = [NSButton checkboxWithTitle:@"Mute Windows PC speakers while streaming" target:nil action:nil];
        _muteHostCheck.state = NSControlStateValueOn;
        _muteHostCheck.frame = NSMakeRect(24, y, 440, 22); [v addSubview:_muteHostCheck];
        y -= 28;

        _macNativeKeysCheck = [NSButton checkboxWithTitle:@"macOS Native Productivity Keys (⌘C/V/X/Z → Windows Ctrl)" target:nil action:nil];
        _macNativeKeysCheck.state = NSControlStateValueOff;
        _macNativeKeysCheck.frame = NSMakeRect(24, y, 450, 22); [v addSubview:_macNativeKeysCheck];

        NSButton *saveBtn = [NSButton buttonWithTitle:@"Apply Settings" target:self action:@selector(actionApplySettings:)];
        saveBtn.bezelStyle = NSBezelStyleRounded;
        saveBtn.keyEquivalent = @"\r";
        saveBtn.frame = NSMakeRect(344, 18, 130, 30);
        [v addSubview:saveBtn];
    }
    if (_savedSettings) {
        [self applySavedSettingsDict:_savedSettings];
    } else if (_recBundle && !_appliedInitialRec) {
        _appliedInitialRec = YES;
        [self applyPresetIndex:0];
    }
    [_settingsWindow makeKeyAndOrderFront:nil];
}

- (void)applySavedSettingsDict:(NSDictionary *)s {
    if (!s || !_settingsWindow) return;
    NSDictionary *cfg = [s[@"stream_cfg"] isKindOfClass:[NSDictionary class]] ? s[@"stream_cfg"] : s;
    [self applyPresetDict:cfg];
    if (s[@"lock_bitrate"] != nil) {
        _lockBitrateCheck.state = [s[@"lock_bitrate"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (s[@"cas_sharpening"] != nil) {
        BOOL cas = [s[@"cas_sharpening"] boolValue];
        _casCheck.state = cas ? NSControlStateValueOn : NSControlStateValueOff;
        geyser_cli_video_set_sharpening(cas ? 1 : 0);
    }
    if (s[@"metalfx_upscale"] != nil) {
        BOOL mfx = [s[@"metalfx_upscale"] boolValue];
        _metalfxCheck.state = mfx ? NSControlStateValueOn : NSControlStateValueOff;
        geyser_cli_ai_set_upscale(mfx ? 1 : 0);
    }
    if (s[@"mac_native_keys"] != nil) {
        _macNativeKeysCheck.state = [s[@"mac_native_keys"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (cfg[@"mute_host_audio"] != nil) {
        _muteHostCheck.state = [cfg[@"mute_host_audio"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (cfg[@"single_app_mode"] != nil) {
        _singleAppCheck.state = [cfg[@"single_app_mode"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)applyPresetDict:(NSDictionary *)p {
    if (!p || !_settingsWindow) return;
    uint32_t w = [p[@"width"] unsignedIntValue];
    uint32_t h = [p[@"height"] unsignedIntValue];
    uint32_t fps = [p[@"fps"] unsignedIntValue];
    uint32_t codec = [p[@"video_codec"] unsignedIntValue];
    uint32_t mbps = [p[@"bitrate_kbps"] unsignedIntValue] / 1000u;
    if (mbps < 10) mbps = 40;
    uint32_t fec = [p[@"fec_percent"] unsignedIntValue];
    BOOL lockBr = [p[@"lock_bitrate"] boolValue];
    BOOL matchD = [p[@"match_client_display"] boolValue];

    NSInteger rIdx = 6; // 1920x1200 default
    if (w == 3840 && h == 2160) rIdx = 1;
    else if (w == 3456 && h == 2234) rIdx = 2;
    else if (w == 3024 && h == 1964) rIdx = 3;
    else if (w == 2560 && h == 1600) rIdx = 4;
    else if (w == 2560 && h == 1440) rIdx = 5;
    else if (w == 1920 && h == 1200) rIdx = 6;
    else if (w == 1920 && h == 1080) rIdx = 7;
    else rIdx = 0;
    [_resPopup selectItemAtIndex:rIdx];

    NSInteger fIdx = 3; // 120Hz
    if (fps >= 240) fIdx = 1;
    else if (fps >= 144) fIdx = 2;
    else if (fps >= 120) fIdx = 3;
    else fIdx = 4;
    [_fpsPopup selectItemAtIndex:fIdx];

    [_codecPopup selectItemAtIndex:(codec == 1 ? 2 : (codec == 3 ? 1 : 0))];
    _bitrateSlider.integerValue = (NSInteger)mbps;
    _bitrateField.stringValue = [NSString stringWithFormat:@"%u", mbps];
    _fecSlider.integerValue = (NSInteger)fec;
    _fecLabel.stringValue = [NSString stringWithFormat:@"FEC Overhead: %u%%", fec];
    _lockBitrateCheck.state = lockBr ? NSControlStateValueOn : NSControlStateValueOff;
    _matchDisplayCheck.state = matchD ? NSControlStateValueOn : NSControlStateValueOff;

    NSString *sum = p[@"summary"];
    NSNumber *rtt = _recBundle[@"rtt_ms"];
    if (sum && rtt) {
        _recSummaryLabel.stringValue = [NSString stringWithFormat:@"%.1f ms ping · %@", rtt.doubleValue, sum];
    } else if (sum) {
        _recSummaryLabel.stringValue = sum;
    }
}

- (void)applyPresetIndex:(NSInteger)idx {
    if (!_recBundle) return;
    NSString *key = (idx == 1) ? @"quality" : ((idx == 2) ? @"low_latency" : @"recommended");
    NSDictionary *p = _recBundle[key];
    if ([p isKindOfClass:[NSDictionary class]]) {
        [self applyPresetDict:p];
    }
}

- (void)actionSelectPreset:(NSSegmentedControl *)sender {
    if (_recBundle) {
        [self applyPresetIndex:sender.selectedSegment];
    } else {
        // Offline fallback presets if not connected yet
        NSDictionary *fallback = (sender.selectedSegment == 1)
            ? @{@"width":@2560,@"height":@1440,@"fps":@120,@"video_codec":@2,@"bitrate_kbps":@100000,@"fec_percent":@20,@"lock_bitrate":@NO,@"match_client_display":@YES,@"summary":@"Best Quality preset · 2560×1440 @ 120Hz · 100 Mbps"}
            : (sender.selectedSegment == 2)
                ? @{@"width":@1920,@"height":@1200,@"fps":@120,@"video_codec":@2,@"bitrate_kbps":@50000,@"fec_percent":@10,@"lock_bitrate":@NO,@"match_client_display":@YES,@"summary":@"Lowest Latency preset · 1920×1200 @ 120Hz · 50 Mbps"}
                : @{@"width":@1920,@"height":@1200,@"fps":@120,@"video_codec":@2,@"bitrate_kbps":@70000,@"fec_percent":@15,@"lock_bitrate":@NO,@"match_client_display":@YES,@"summary":@"Recommended Wi-Fi preset · 1920×1200 @ 120Hz · 70 Mbps"};
        [self applyPresetDict:fallback];
    }
}

- (void)actionAutoTune:(id)sender {
    (void)sender;
    _recSummaryLabel.stringValue = @"Measuring PC display modes & LAN ping…";
    _appliedInitialRec = NO;
    if (_presetControl) _presetControl.selectedSegment = 0;
    push_ui_cmd(8, 0, nil, nil);
}

- (void)actionBitrateChanged:(NSSlider *)sender {
    _bitrateField.stringValue = [NSString stringWithFormat:@"%d", (int)sender.integerValue];
}

- (void)actionFecChanged:(NSSlider *)sender {
    _fecLabel.stringValue = [NSString stringWithFormat:@"FEC Overhead: %d%%", (int)sender.integerValue];
}

- (void)actionApplySettings:(id)sender {
    (void)sender;
    uint32_t nw = 2560, nh = 1600, nhz = 120;
    geyser_cli_native_display_mode(&nw, &nh, &nhz);
    uint32_t w = nw, h = nh;
    NSInteger rIdx = _resPopup.indexOfSelectedItem;
    if (rIdx == 1) { w = 3840; h = 2160; }
    else if (rIdx == 2) { w = 3456; h = 2234; }
    else if (rIdx == 3) { w = 3024; h = 1964; }
    else if (rIdx == 4) { w = 2560; h = 1600; }
    else if (rIdx == 5) { w = 2560; h = 1440; }
    else if (rIdx == 6) { w = 1920; h = 1200; }
    else if (rIdx == 7) { w = 1920; h = 1080; }

    uint32_t fps = nhz;
    NSInteger fIdx = _fpsPopup.indexOfSelectedItem;
    if (fIdx == 1) fps = 240;
    else if (fIdx == 2) fps = 144;
    else if (fIdx == 3) fps = 120;
    else if (fIdx == 4) fps = 60;

    uint32_t codec = (_codecPopup.indexOfSelectedItem == 0) ? 2 : ((_codecPopup.indexOfSelectedItem == 1) ? 3 : 1);
    BOOL hdr = (codec == 3);
    NSInteger mbps = _bitrateField.integerValue;
    if (mbps < 1) mbps = (NSInteger)_bitrateSlider.integerValue;
    if (mbps < 1) mbps = 150;
    uint32_t br = (uint32_t)mbps * 1000u;
    uint32_t fec = (uint32_t)_fecSlider.integerValue;
    BOOL cas = (_casCheck.state == NSControlStateValueOn);
    BOOL mfx = (_metalfxCheck.state == NSControlStateValueOn);
    BOOL singleApp = (_singleAppCheck.state == NSControlStateValueOn);
    BOOL matchD = (_matchDisplayCheck.state == NSControlStateValueOn);
    BOOL muteH = (_muteHostCheck.state == NSControlStateValueOn);
    BOOL lockBr = (_lockBitrateCheck.state == NSControlStateValueOn);
    BOOL suppressAwdl = (_awdlSuppressCheck.state == NSControlStateValueOn);
    geyser_cli_video_set_sharpening(cas ? 1 : 0);
    geyser_cli_ai_set_upscale(mfx ? 1 : 0);
    geyser_cli_set_awdl_policy(suppressAwdl ? 1 : 0);

    NSString *json = [NSString stringWithFormat:
        @"{\"width\":%u,\"height\":%u,\"fps\":%u,\"video_codec\":%u,\"audio_codec\":1,"
        "\"bitrate_kbps\":%u,\"hdr\":%@,\"fec_percent\":%u,\"match_client_display\":%@,"
        "\"mute_host_audio\":%@,\"single_app_mode\":%@,\"audio_frame_ms\":5,\"game_id\":0}",
        w, h, fps, codec, br, hdr ? @"true" : @"false", fec, matchD ? @"true" : @"false",
        muteH ? @"true" : @"false", singleApp ? @"true" : @"false"];
    uint32_t flags = ((_macNativeKeysCheck.state == NSControlStateValueOn) ? 1u : 0u)
                   | (lockBr ? 2u : 0u)
                   | (cas ? 4u : 0u)
                   | (mfx ? 8u : 0u);
    push_ui_cmd(6, flags, json, nil);
    [_settingsWindow close];
}

- (void)openStreamWindowWithTitle:(NSString *)title width:(uint32_t)w height:(uint32_t)h fps:(uint32_t)fps hdr:(BOOL)hdr {
    if (_streamWindow) {
        _streamWindow.delegate = nil;
        [_streamWindow close];
        _streamWindow = nil;
        _streamView = nil;
    }
    _closingStreamAfterFullScreenExit = NO;
    NSRect scr = NSScreen.mainScreen ? NSScreen.mainScreen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    CGFloat winW = MIN(scr.size.width * 0.88, (CGFloat)w / 1.5);
    CGFloat winH = winW * ((CGFloat)h / (CGFloat)(w > 0 ? w : 1));
    if (winH > scr.size.height * 0.88) {
        winH = scr.size.height * 0.88;
        winW = winH * ((CGFloat)w / (CGFloat)(h > 0 ? h : 1));
    }
    NSRect rect = NSMakeRect(scr.origin.x + (scr.size.width - winW) / 2,
                             scr.origin.y + (scr.size.height - winH) / 2,
                             winW, winH);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    _streamWindow = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    _streamWindow.releasedWhenClosed = NO;
    _streamWindow.title = title ?: @"Geyser Stream";
    _streamWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _streamWindow.backgroundColor = [NSColor blackColor];
    _streamWindow.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _streamWindow.delegate = self;

    _streamView = [[GeyserStreamView alloc] initWithFrame:NSMakeRect(0, 0, winW, winH) hdr:hdr];
    _streamView.hudView.sparkline.targetMs = (fps > 0) ? (1000.0f / (float)fps) : 8.33f;
    _streamWindow.contentView = _streamView;
    [_streamWindow makeKeyAndOrderFront:nil];
    [_streamWindow makeFirstResponder:_streamView];
    [NSApp activateIgnoringOtherApps:YES];
}

@end

// -----------------------------------------------------------------------------
// C ABI Exports Called by Blood Client Engine
// -----------------------------------------------------------------------------

int32_t geyser_cli_ui_init(const uint8_t *initial_diag_json, size_t diag_len) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSString *diagStr = (initial_diag_json && diag_len > 0)
            ? [[NSString alloc] initWithBytes:initial_diag_json length:diag_len encoding:NSUTF8StringEncoding]
            : nil;
        g_app_ctrl = [[GeyserAppController alloc] initWithDiagJson:diagStr];
        [NSApp setDelegate:g_app_ctrl];
        [g_app_ctrl setupMenus];
        [g_app_ctrl buildMainWindow];
    }
    return 0;
}

void geyser_cli_ui_run_main_loop(void) {
    @autoreleasepool {
        [NSApp run];
    }
}

void geyser_cli_ui_request_quit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}

void geyser_cli_ui_set_hosts_json(const uint8_t *json, size_t len) {
    if (!json || len == 0) return;
    NSData *d = [NSData dataWithBytes:json length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl) return;
        NSArray *arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([arr isKindOfClass:[NSArray class]]) {
            g_app_ctrl.hosts = arr;
            [g_app_ctrl rebuildHostsSidebar];
        }
    });
}

void geyser_cli_ui_set_library_json(const uint8_t *json, size_t len) {
    if (!json || len == 0) return;
    NSData *d = [NSData dataWithBytes:json length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl) return;
        NSArray *arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([arr isKindOfClass:[NSArray class]]) {
            g_app_ctrl.games = arr;
            [g_app_ctrl rebuildLibraryGrid];
        }
    });
}

void geyser_cli_ui_set_recommendation_json(const uint8_t *json, size_t len) {
    if (!json || len == 0) return;
    NSData *d = [NSData dataWithBytes:json length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl) return;
        NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([dict isKindOfClass:[NSDictionary class]]) {
            g_app_ctrl.recBundle = dict;
            if (g_app_ctrl.settingsWindow && !g_app_ctrl.appliedInitialRec && !g_app_ctrl.savedSettings) {
                g_app_ctrl.appliedInitialRec = YES;
                [g_app_ctrl applyPresetIndex:(g_app_ctrl.presetControl ? g_app_ctrl.presetControl.selectedSegment : 0)];
            }
        }
    });
}

void geyser_cli_ui_set_settings_json(const uint8_t *json, size_t len) {
    if (!json || len == 0) return;
    NSData *d = [NSData dataWithBytes:json length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl) return;
        NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([dict isKindOfClass:[NSDictionary class]]) {
            g_app_ctrl.savedSettings = dict;
            if (g_app_ctrl.settingsWindow) {
                [g_app_ctrl applySavedSettingsDict:dict];
            } else {
                if (dict[@"cas_sharpening"] != nil) {
                    geyser_cli_video_set_sharpening([dict[@"cas_sharpening"] boolValue] ? 1 : 0);
                }
                if (dict[@"metalfx_upscale"] != nil) {
                    geyser_cli_ai_set_upscale([dict[@"metalfx_upscale"] boolValue] ? 1 : 0);
                }
            }
        }
    });
}

void geyser_cli_ui_set_artwork_file(uint32_t app_id, const uint8_t *path, size_t path_len) {
    if (!path || path_len == 0) return;
    NSString *p = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl || !p) return;
        NSImage *img = [[NSImage alloc] initWithContentsOfFile:p];
        if (img) {
            g_app_ctrl.artworkCache[@(app_id)] = img;
            [g_app_ctrl rebuildLibraryGrid];
        }
    });
}

void geyser_cli_ui_set_connection_state(int32_t state, const uint8_t *status_utf8, size_t len) {
    NSString *s = (status_utf8 && len > 0)
        ? [[NSString alloc] initWithBytes:status_utf8 length:len encoding:NSUTF8StringEncoding]
        : @"Idle";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl) return;
        g_app_ctrl.statusBadge.stringValue = [NSString stringWithFormat:@"● %@", s];
        if (state == 2) {
            g_app_ctrl.statusBadge.textColor = [NSColor colorWithRed:0.35 green:0.95 blue:0.65 alpha:1.0];
            g_app_ctrl.statusItem.button.title = @"⚡ Geyser · Live";
        } else if (state == 1) {
            g_app_ctrl.statusBadge.textColor = [NSColor colorWithRed:0.40 green:0.84 blue:1.0 alpha:1.0];
            g_app_ctrl.statusItem.button.title = @"⚡ Geyser";
        } else if (state < 0) {
            g_app_ctrl.statusBadge.textColor = [NSColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
            g_app_ctrl.statusItem.button.title = @"⚡ Geyser";
        } else {
            g_app_ctrl.statusBadge.textColor = [NSColor colorWithWhite:0.70 alpha:1.0];
            g_app_ctrl.statusItem.button.title = @"⚡ Geyser";
        }
    });
}

void geyser_cli_ui_prompt_pin(const uint8_t *host_name, size_t name_len,
                              const uint8_t *host_addr, size_t addr_len) {
    NSString *name = [[NSString alloc] initWithBytes:host_name length:name_len encoding:NSUTF8StringEncoding] ?: @"Windows PC";
    NSString *addr = [[NSString alloc] initWithBytes:host_addr length:addr_len encoding:NSUTF8StringEncoding] ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl || !g_app_ctrl.mainWindow) return;
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"Pair with %@", name];
        alert.informativeText = @"Enter the 6-digit PIN displayed on your Windows PC's geyser-host window:";
        [alert addButtonWithTitle:@"Pair"];
        [alert addButtonWithTitle:@"Cancel"];
        NSTextField *pinField = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 28)];
        pinField.font = [NSFont monospacedSystemFontOfSize:18 weight:NSFontWeightBold];
        pinField.alignment = NSTextAlignmentCenter;
        pinField.placeholderString = @"000000";
        alert.accessoryView = pinField;
        [alert beginSheetModalForWindow:g_app_ctrl.mainWindow completionHandler:^(NSModalResponse r) {
            if (r == NSAlertFirstButtonReturn) {
                NSString *pin = [pinField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (pin.length > 0) push_ui_cmd(1, 0, addr, pin);
            }
        }];
    });
}

void geyser_cli_ui_open_stream_window(const uint8_t *title, size_t title_len,
                                      uint32_t width, uint32_t height, uint32_t fps,
                                      int32_t hdr_active) {
    atomic_store(&g_stream_stop_flag, 0);
    geyser_cli_set_awdl_suppressed(1);
    NSString *t = (title && title_len > 0)
        ? [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding]
        : @"Geyser Stream";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_app_ctrl) {
            [g_app_ctrl openStreamWindowWithTitle:t width:width height:height fps:fps hdr:(hdr_active != 0)];
            // Optional QA self-snapshot when GEYSER_SNAPSHOT_DIR is set (captures own Cocoa views cleanly)
            const char *snapDir = getenv("GEYSER_SNAPSHOT_DIR");
            if (snapDir && snapDir[0] != '\0') {
                NSString *dir = [NSString stringWithUTF8String:snapDir];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    NSView *mv = g_app_ctrl.mainWindow.contentView;
                    if (mv) {
                        NSBitmapImageRep *rep = [mv bitmapImageRepForCachingDisplayInRect:mv.bounds];
                        [mv cacheDisplayInRect:mv.bounds toBitmapImageRep:rep];
                        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                            writeToFile:[dir stringByAppendingPathComponent:@"geyser_main_window.png"] atomically:YES];
                    }
                    NSView *hv = g_app_ctrl.streamView.hudView;
                    if (hv) {
                        NSBitmapImageRep *rep = [hv bitmapImageRepForCachingDisplayInRect:hv.bounds];
                        [hv cacheDisplayInRect:hv.bounds toBitmapImageRep:rep];
                        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                            writeToFile:[dir stringByAppendingPathComponent:@"geyser_hud_overlay.png"] atomically:YES];
                    }
                });
            }
        }
    });
}

int32_t geyser_cli_ui_stream_should_stop(void) {
    return atomic_load(&g_stream_stop_flag);
}

int32_t geyser_cli_ui_pop_pending_resize(uint32_t *out_w, uint32_t *out_h) {
    if (!atomic_exchange(&g_pending_resize_flag, 0)) return 0;
    if (out_w) *out_w = atomic_load(&g_pending_resize_w);
    if (out_h) *out_h = atomic_load(&g_pending_resize_h);
    return 1;
}

void geyser_cli_ui_close_stream_window(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_app_ctrl) {
            [g_app_ctrl closeStreamWindowSafely];
        }
    });
}

void geyser_cli_ui_update_hud(float fps, float host_encode_ms, float rtt_ms,
                              float decode_ms, float bitrate_mbps, float loss_pct,
                              uint32_t fec_recovered, uint64_t dropped_frames,
                              uint32_t width, uint32_t height,
                              const uint8_t *codec_utf8, size_t codec_len,
                              float last_frametime_ms) {
    NSString *codec = (codec_utf8 && codec_len > 0)
        ? [[NSString alloc] initWithBytes:codec_utf8 length:codec_len encoding:NSUTF8StringEncoding]
        : @"HEVC";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_ctrl || !g_app_ctrl.streamView) return;
        GeyserHudView *hud = g_app_ctrl.streamView.hudView;
        hud.primaryLabel.stringValue = [NSString stringWithFormat:
            @"%.1f FPS  ·  %u×%u %@  ·  Drops: %llu", fps, width, height, codec, (unsigned long long)dropped_frames];
        hud.primaryLabel.textColor = (dropped_frames == 0)
            ? [NSColor colorWithRed:0.36 green:0.96 blue:0.70 alpha:1.0]
            : [NSColor colorWithRed:1.0 green:0.75 blue:0.30 alpha:1.0];
        hud.secondaryLabel.stringValue = [NSString stringWithFormat:
            @"Host %.1fms · Net %.1fms · Dec %.1fms · %.1f Mbps · Loss %.1f%% · FEC %u",
            host_encode_ms, rtt_ms, decode_ms, bitrate_mbps, loss_pct, fec_recovered];

        GeyserAudioStats as;
        GeyserVideoStats vs;
        geyser_cli_audio_get_stats(&as);
        geyser_cli_video_get_stats(&vs);
        float p99 = (float)geyser_cli_telemetry_last_ft_p99_x10() / 10.0f;
        NSString *fxStr = vs.metalfx_active ? @"FX:ON" : @"FX:1:1";
        NSString *aneStr = vs.ane_fg_ready
            ? [NSString stringWithFormat:@"ANE:%llu(%.1fms)", (unsigned long long)vs.ane_fg_interpolated, (double)vs.ane_fg_us_last / 1000.0]
            : @"ANE:off";
        int32_t therm = (int32_t)[[NSProcessInfo processInfo] thermalState];
        hud.tertiaryLabel.stringValue = [NSString stringWithFormat:
            @"Aud %.1fms(u:%llu cb:%u %+dppm) · GPU %.2fms · %@ · %@ · P99 %.1fms · T%d",
            (double)as.buffered_ms_x10 / 10.0, (unsigned long long)as.underruns, as.cb_frames, as.resample_ppm,
            (double)vs.metal_gpu_us_last / 1000.0, fxStr, aneStr, p99, therm];
        [hud.sparkline pushFrametimeMs:last_frametime_ms];
    });
}

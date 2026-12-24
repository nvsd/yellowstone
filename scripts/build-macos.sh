#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.blood/bin:$PATH"

if ! command -v blood >/dev/null 2>&1; then
    echo "error: 'blood' compiler not found. Install from https://blood-lang.org" >&2
    exit 1
fi

echo "==> Checking & testing Blood workspace..."
(cd "$ROOT" && blood check && blood test)

mkdir -p "$ROOT/dist/bin"
echo "==> Building release binaries (geyser-host + geyser-client)..."
(cd "$ROOT" && blood build geyser_host.main --release -o dist/bin/geyser-host)
(cd "$ROOT" && blood build geyser_client.main --release -o dist/bin/geyser-client)

APP="$ROOT/dist/Geyser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$ROOT/dist/bin/geyser-client" "$APP/Contents/MacOS/geyser-client"
cp "$ROOT/client/resources/Info.plist" "$APP/Contents/Info.plist"

# Precompile Metal shader library for zero-startup-latency Metal pipelines
if xcrun -sdk macosx metal --version >/dev/null 2>&1; then
    echo "==> Compiling Metal shader library (Shaders.metal -> default.metallib)..."
    TMP_AIR="$(mktemp -d)/Shaders.air"
    xcrun -sdk macosx metal -O2 -c "$ROOT/client/native/Shaders.metal" -o "$TMP_AIR"
    xcrun -sdk macosx metallib "$TMP_AIR" -o "$APP/Contents/Resources/default.metallib"
    rm -rf "$(dirname "$TMP_AIR")"
fi

# Generate native macOS squircle AppIcon.icns using CoreGraphics + iconutil
echo "==> Generating native macOS AppIcon.icns..."
ICON_TMP="$(mktemp -d)"
ICONSET="$ICON_TMP/AppIcon.iconset"
mkdir -p "$ICONSET"

python3 - "$ICON_TMP/icon_1024.png" <<'PYEOF'
import math, struct, sys, zlib

W = H = 1024
buf = bytearray(W * H * 4)

def clamp(x, lo=0.0, hi=255.0):
    return int(lo if x < lo else (hi if x > hi else x))

cx, cy = W * 0.5, H * 0.5
rad = W * 0.44

for y in range(H):
    ny = (y - cy) / rad
    for x in range(W):
        nx = (x - cx) / rad
        # Apple superellipse squircle (n ~ 4.4)
        sq = (abs(nx) ** 4.4 + abs(ny) ** 4.4) ** (1.0 / 4.4)
        idx = (y * W + x) * 4
        if sq > 1.0:
            continue
        alpha = clamp((1.0 - sq) * 180.0) if sq > 0.985 else 255
        # Deep midnight-indigo -> electric sapphire gradient
        t = (x * 0.35 + y * 0.65) / W
        r = 14 + 26 * (1.0 - t)
        g = 22 + 52 * (1.0 - t)
        b = 46 + 98 * (1.0 - t)

        # Glowing cyan geyser jet / stylized lightning bolt mark in center
        dx, dy = (x - cx) / W, (y - cy) / H
        dist_glow = math.hypot(dx, dy)
        glow = max(0.0, 1.0 - dist_glow * 2.5) ** 2.0
        r += glow * 28.0
        g += glow * 130.0
        b += glow * 175.0

        # Crisp geometric double-chevron / jet glyph
        in_bolt = False
        if -0.26 <= dy <= 0.04 and (-0.06 - dy * 0.45) <= dx <= (0.14 - dy * 0.45):
            in_bolt = True
        if -0.02 <= dy <= 0.28 and (-0.14 - dy * 0.45) <= dx <= (0.06 - dy * 0.45):
            in_bolt = True
        if in_bolt:
            r, g, b = 110.0 + (0.28 - dy) * 260.0, 238.0, 255.0

        # Subtle top glass rim highlight
        if sq > 0.955 and ny < 0.0:
            rim = (sq - 0.955) / 0.045
            r += rim * 70.0
            g += rim * 105.0
            b += rim * 140.0

        buf[idx + 0] = clamp(r)
        buf[idx + 1] = clamp(g)
        buf[idx + 2] = clamp(b)
        buf[idx + 3] = alpha

def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

raw = bytearray()
for y in range(H):
    raw.append(0)
    raw.extend(buf[y * W * 4 : (y + 1) * W * 4])

png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(bytes(raw), 6))
png += chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png)
PYEOF

for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_TMP/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$ICON_TMP/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICON_TMP"

# Ad-hoc sign bundle so macOS local-network & Metal permissions apply cleanly
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "==> Built native macOS app bundle: $APP"
echo "    Size: $(du -sh "$APP" | awk '{print $1}')"
echo "    Run:  open \"$APP\""

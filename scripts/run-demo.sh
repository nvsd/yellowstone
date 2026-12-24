#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ ! -x "$ROOT/dist/bin/geyser-host" ] || [ ! -d "$ROOT/dist/Geyser.app" ]; then
    "$ROOT/scripts/build-macos.sh"
fi

echo "==> Starting local Apple Silicon VideoToolbox 120Hz HEVC host (auto-pair demo)..."
"$ROOT/dist/bin/geyser-host" --auto-pair &
HOST_PID=$!
trap 'kill $HOST_PID 2>/dev/null || true' EXIT

sleep 0.6
echo "==> Launching native macOS Geyser.app connected to 127.0.0.1:47984..."
"$ROOT/dist/Geyser.app/Contents/MacOS/geyser-client" --connect 127.0.0.1:47984 --auto-stream

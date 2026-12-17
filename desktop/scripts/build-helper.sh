#!/bin/bash
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$DESKTOP/build/bin"
swiftc -O -whole-module-optimization -Xlinker -dead_strip -target arm64-apple-macos14 \
    -framework AppKit -framework AVFoundation -framework Accelerate \
    -framework AudioToolbox -framework Carbon -framework CoreAudio -framework QuartzCore \
    -o "$DESKTOP/build/bin/dictait-helper" \
    "$DESKTOP/native/main.swift" "$DESKTOP/native/helper.swift" \
    "$DESKTOP/native/hud.swift" "$DESKTOP/native/recorder.swift"
strip -x "$DESKTOP/build/bin/dictait-helper"
echo "Built $DESKTOP/build/bin/dictait-helper"
swiftc -O -Xlinker -dead_strip -target arm64-apple-macos14 \
    -framework Accelerate -framework Foundation \
    -o "$DESKTOP/build/bin/dictait-speech" \
    "$DESKTOP/native/speech.swift"
strip -x "$DESKTOP/build/bin/dictait-speech"
echo "Built $DESKTOP/build/bin/dictait-speech"

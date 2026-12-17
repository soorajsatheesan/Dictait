#!/bin/bash
# Build the macOS app into dist/Dictait.app and sign it locally.
# Default: native Swift/AppKit + WKWebView shell (~12 MB, zero Electron runtime).
# Usage: ./build-macos.sh [--clean] [--with-mlx] [--electron]
set -euo pipefail
DICTAIT_ROOT="$(cd "$(dirname "$0")" && pwd)"
CLEAN_INSTALL=false
WITH_MLX=false
USE_ELECTRON=false
for option in "$@"; do
    case "$option" in
        --clean) CLEAN_INSTALL=true ;;
        --with-mlx) WITH_MLX=true ;;
        --electron) USE_ELECTRON=true ;;
        --help) echo "Usage: ./build-macos.sh [--clean] [--with-mlx] [--electron]"; exit 0 ;;
        *) echo "Unknown option: $option" >&2; exit 1 ;;
    esac
done
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "The macOS app requires an Apple Silicon Mac." >&2
    exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
    echo "Install Apple Command Line Tools first: xcode-select --install" >&2
    exit 1
fi
if ! command -v npm >/dev/null 2>&1 || ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)' 2>/dev/null; then
    echo "Install Node.js 20 or later (https://nodejs.org or: brew install node), then rerun." >&2
    exit 1
fi
cd "$DICTAIT_ROOT/desktop"
if [[ -f package-lock.json ]]; then
    LOCK_HASH="$(shasum -a 256 package-lock.json | cut -d' ' -f1)"
    HASH_FILE="node_modules/.package-lock.hash"
    if $CLEAN_INSTALL || [[ ! -d node_modules || ! -f "$HASH_FILE" || "$(cat "$HASH_FILE" 2>/dev/null || true)" != "$LOCK_HASH" ]]; then
        npm ci --no-audit --no-fund
        printf '%s' "$LOCK_HASH" > "$HASH_FILE"
    fi
elif $CLEAN_INSTALL || [[ ! -d node_modules ]]; then
    npm install --no-audit --no-fund
fi
npm run helper
bash scripts/bundle-stt.sh
if $WITH_MLX && [[ ! -x build/python/bin/python3 ]]; then
    echo "build/python is missing. Run desktop/scripts/bundle-python.sh --mlx first." >&2
    exit 1
fi

npx electron-vite build
DICTAIT_APP="$DICTAIT_ROOT/dist/Dictait.app"
ICON_NAME="Dictait-ink"
VERSION="$(node -p "require('./package.json').version")"

if $USE_ELECTRON; then
    PYTHON_STASH=""
    restore_python() {
        if [[ -n "$PYTHON_STASH" && -d "$PYTHON_STASH" ]]; then
            rm -rf "$DICTAIT_ROOT/desktop/build/python"
            mv "$PYTHON_STASH" "$DICTAIT_ROOT/desktop/build/python"
        fi
    }
    trap restore_python EXIT
    if ! $WITH_MLX; then
        if [[ -d build/python && -n "$(ls -A build/python 2>/dev/null)" ]]; then
            PYTHON_STASH="$DICTAIT_ROOT/desktop/build/.python-stash-$$"
            mv build/python "$PYTHON_STASH"
        fi
        mkdir -p build/python
    fi
    npx electron-builder --mac dir --arm64 --publish never
    rm -rf "$DICTAIT_APP"
    mv "$DICTAIT_ROOT/dist/electron/mac-arm64/Dictait.app" "$DICTAIT_APP"
    rm -rf "$DICTAIT_ROOT/dist/electron"
    rm -f "$DICTAIT_APP/Contents/Frameworks/Electron Framework.framework/Versions/A/Libraries/libvk_swiftshader.dylib" \
          "$DICTAIT_APP/Contents/Frameworks/Electron Framework.framework/Versions/A/Libraries/vk_swiftshader_icd.json"
    mv "$DICTAIT_APP/Contents/Resources/icon.icns" "$DICTAIT_APP/Contents/Resources/$ICON_NAME.icns"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile $ICON_NAME.icns" "$DICTAIT_APP/Contents/Info.plist"
else
    # Compile the standalone native Swift/AppKit + WKWebView host (zero Electron runtime).
    swiftc -O -whole-module-optimization -Xlinker -dead_strip -target arm64-apple-macos14 \
        -lsqlite3 \
        -framework AppKit -framework AVFoundation -framework Accelerate \
        -framework AudioToolbox -framework Carbon -framework CoreAudio \
        -framework QuartzCore -framework WebKit -framework ServiceManagement \
        -framework CryptoKit \
        -o "$DICTAIT_ROOT/desktop/build/bin/Dictait" \
        native/app_main.swift native/studio.swift native/app_types.swift native/app_memory.swift \
        native/app_worker.swift native/app_coordinator.swift native/app_window.swift \
        native/app_tray_updater.swift native/helper.swift native/hud.swift native/recorder.swift
    strip -x "$DICTAIT_ROOT/desktop/build/bin/Dictait"
    echo "Built $DICTAIT_ROOT/desktop/build/bin/Dictait"

    rm -rf "$DICTAIT_APP"
    mkdir -p "$DICTAIT_APP/Contents/MacOS" \
             "$DICTAIT_APP/Contents/Resources/bin" \
             "$DICTAIT_APP/Contents/Resources/lib" \
             "$DICTAIT_APP/Contents/Resources/renderer" \
             "$DICTAIT_APP/Contents/Resources/tray" \
             "$DICTAIT_APP/Contents/Resources/backend"
    cp -p build/bin/Dictait "$DICTAIT_APP/Contents/MacOS/Dictait"
    cp -p build/bin/dictait-speech "$DICTAIT_APP/Contents/Resources/bin/"
    cp -p build/lib/lib*.dylib "$DICTAIT_APP/Contents/Resources/lib/"
    [[ -f build/lib/contract.json ]] && cp -p build/lib/contract.json "$DICTAIT_APP/Contents/Resources/lib/"
    cp -R out/renderer/. "$DICTAIT_APP/Contents/Resources/renderer/"
    # Native host uses NativeHUD/NativeRecorder in-process and injects window.dictait (preview=false).
    rm -f "$DICTAIT_APP/Contents/Resources/renderer/hud.html" \
          "$DICTAIT_APP/Contents/Resources/renderer/recorder-worklet.js" \
          "$DICTAIT_APP/Contents/Resources/renderer/assets/"hud-*.js \
          "$DICTAIT_APP/Contents/Resources/renderer/assets/"hud-*.css \
          "$DICTAIT_APP/Contents/Resources/renderer/assets/"mock-*.js \
          "$DICTAIT_APP/Contents/Resources/renderer/assets/"geist-cyrillic*.woff2 \
          "$DICTAIT_APP/Contents/Resources/renderer/assets/"geist-vietnamese*.woff2
    cp -R resources/tray/. "$DICTAIT_APP/Contents/Resources/tray/"
    cp -p "$DICTAIT_ROOT"/macos/backend/*.py "$DICTAIT_ROOT/macos/backend/memory_graph.html" "$DICTAIT_APP/Contents/Resources/backend/"
    rm -f "$DICTAIT_APP/Contents/Resources/backend/benchmark.py"
    cp -p build/icon.icns "$DICTAIT_APP/Contents/Resources/$ICON_NAME.icns"
    if $WITH_MLX; then
        ditto build/python "$DICTAIT_APP/Contents/Resources/python"
    fi
    printf 'APPL????' > "$DICTAIT_APP/Contents/PkgInfo"
    cat > "$DICTAIT_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>Dictait</string>
    <key>CFBundleExecutable</key><string>Dictait</string>
    <key>CFBundleIconFile</key><string>${ICON_NAME}.icns</string>
    <key>CFBundleIdentifier</key><string>org.dictait.mac</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Dictait</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Dictait records your voice only when you start dictation. Audio is transcribed on this Mac and then deleted.</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
fi

# Ad-hoc sign everything, then give the app a stable designated requirement so
# macOS keeps Microphone and Accessibility permissions across rebuilds.
codesign --force --deep --sign - "$DICTAIT_APP"
codesign --force --sign - --identifier org.dictait.mac \
    --requirements '=designated => identifier "org.dictait.mac"' \
    --entitlements "$DICTAIT_ROOT/desktop/build/entitlements.mac.plist" "$DICTAIT_APP"
codesign --verify --deep --strict "$DICTAIT_APP"
echo "Built $DICTAIT_APP"

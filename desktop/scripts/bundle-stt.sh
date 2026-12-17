#!/bin/bash
# Stage the ~9.4 MB transcribe.cpp native Metal/CPU dylibs into desktop/build/lib
# so Dictait runs Parakeet Unified 0.6B with zero bundled Python runtime.
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$DESKTOP/build/lib"
VER="0.6.0"

find_local() {
    local candidates=()
    [[ -n "${TRANSCRIBE_LIBRARY:-}" ]] && candidates+=("$(dirname "$TRANSCRIBE_LIBRARY")")
    candidates+=(
        "$OUT"
        "/Applications/Dictait.app/Contents/Resources/lib"
    )
    for ver in 3.12 3.13 3.11; do
        candidates+=(
            "$HOME/Library/Application Support/Dictait/runtime/lib/python${ver}/site-packages/transcribe_cpp_native/_native"
            "$HOME/Library/Application Support/Dictait/runtime-mlx/lib/python${ver}/site-packages/transcribe_cpp_native/_native"
            "/Applications/Dictait.app/Contents/Resources/python/lib/python${ver}/site-packages/transcribe_cpp_native/_native"
            "$DESKTOP/build/python/lib/python${ver}/site-packages/transcribe_cpp_native/_native"
        )
    done
    for dir in "${candidates[@]}"; do
        if [[ -f "$dir/libtranscribe.dylib" && -f "$dir/libggml-metal.dylib" ]]; then
            echo "$dir"
            return 0
        fi
    done
    return 1
}

if SRC="$(find_local)"; then
    if [[ "$SRC" != "$OUT" ]]; then
        rm -rf "$OUT"
        mkdir -p "$OUT"
        cp -p "$SRC"/lib*.dylib "$OUT/"
        [[ -f "$SRC/contract.json" ]] && cp -p "$SRC/contract.json" "$OUT/"
    fi
    du -sh "$OUT"
    exit 0
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "No local libtranscribe.dylib found and python3 is unavailable to fetch transcribe-cpp-native==${VER}." >&2
    exit 1
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
python3 -m pip download --no-deps --only-binary :all: --platform macosx_14_0_arm64 --dest "$TMP" "transcribe-cpp-native==${VER}" \
    || python3 -m pip download --no-deps --only-binary :all: --dest "$TMP" "transcribe-cpp-native==${VER}"
WHEEL="$(ls "$TMP"/transcribe_cpp_native-*.whl | head -n 1)"
unzip -qo "$WHEEL" "transcribe_cpp_native/_native/*" -d "$TMP/unpack"
rm -rf "$OUT"
mkdir -p "$OUT"
cp -p "$TMP/unpack/transcribe_cpp_native/_native"/lib*.dylib "$OUT/"
[[ -f "$TMP/unpack/transcribe_cpp_native/_native/contract.json" ]] && cp -p "$TMP/unpack/transcribe_cpp_native/_native/contract.json" "$OUT/"
du -sh "$OUT"

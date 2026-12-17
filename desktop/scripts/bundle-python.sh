#!/bin/bash
# Bundle a relocatable Python runtime (optional: only required for Whisper or Qwen LLM cleanup;
# default Parakeet Unified runs natively via dictait-speech + libtranscribe.dylib with no Python).
#
#   ./bundle-python.sh               # minimal Python + transcribe-cpp into build/python
#   ./bundle-python.sh --mlx         # includes Whisper + Qwen cleanup into build/python
#   ./bundle-python.sh --mlx --user  # installs optional MLX runtime into ~/Library/Application Support/Dictait/runtime-mlx
set -euo pipefail
DESKTOP="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$DESKTOP/.." && pwd)"
WITH_MLX=false
USER_DEST=false
for arg in "$@"; do
    case "$arg" in
        --mlx) WITH_MLX=true ;;
        --user) USER_DEST=true ;;
        *) echo "Unknown flag: $arg" >&2; exit 2 ;;
    esac
done

TAG="20261001"
NAME="cpython-3.12.15+${TAG}-aarch64-apple-darwin-install_only_stripped.tar.gz"
BASE="https://github.com/astral-sh/python-build-standalone/releases/download/${TAG}"
CACHE="$DESKTOP/build/cache"
OUT="$DESKTOP/build/python"
if $USER_DEST; then
    OUT="$HOME/Library/Application Support/Dictait/runtime-mlx"
fi
mkdir -p "$CACHE"
if [[ ! -f "$CACHE/$NAME" ]]; then
    curl -fsSL --retry 3 -o "$CACHE/$NAME.part" "$BASE/${NAME//+/%2B}"
    mv "$CACHE/$NAME.part" "$CACHE/$NAME"
fi
curl -fsSL --retry 3 -o "$CACHE/SHA256SUMS-$TAG" "$BASE/SHA256SUMS"
expected="$(grep " $NAME\$" "$CACHE/SHA256SUMS-$TAG" | cut -d' ' -f1)"
actual="$(shasum -a 256 "$CACHE/$NAME" | cut -d' ' -f1)"
if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    echo "Checksum mismatch for $NAME; refusing to bundle it." >&2
    exit 1
fi
rm -rf "$OUT"
mkdir -p "$OUT"
tar -xzf "$CACHE/$NAME" -C "$OUT" --strip-components 1
PIP_DISABLE_PIP_VERSION_CHECK=1 "$OUT/bin/python3" -m pip install --no-warn-script-location -q -r "$ROOT/macos/requirements.txt"
if $WITH_MLX; then
    PIP_DISABLE_PIP_VERSION_CHECK=1 "$OUT/bin/python3" -m pip install --no-warn-script-location -q -r "$ROOT/macos/requirements-mlx.txt"
    # torch only converts model checkpoints; Dictait never imports it at runtime.
    "$OUT/bin/python3" -m pip uninstall -y -q torch sympy networkx mpmath parakeet-mlx librosa scikit-learn 2>/dev/null || true
    "$OUT/bin/python3" -m compileall -q "$OUT/lib/python3.12/site-packages" "$ROOT/macos/backend" || true
    "$OUT/bin/python3" -B -c "import mlx_whisper, mlx_lm, transcribe_cpp, numpy; print('MLX speech engine imports cleanly.')"
else
    "$OUT/bin/python3" -B -c "import transcribe_cpp; print('Minimal speech engine imports cleanly.')"
fi
"$OUT/bin/python3" -m pip uninstall -y -q pip setuptools wheel 2>/dev/null || true
find "$OUT/lib/python3.12/site-packages" -type d -name tests -prune -exec rm -rf {} +
du -sh "$OUT"

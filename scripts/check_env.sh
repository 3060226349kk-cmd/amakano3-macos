#!/bin/bash
# Stage 0: Environment, Toolchain, ANGLE Metal Staging & Optional Source Readability Check
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
DEFAULT_GAME_DIR="$HOME/Projects/Gal/《甜蜜女友》/Amakano3/game"
GAME_DIR="${GAME_DIR:-}"
if [[ -z "$GAME_DIR" && -d "$DEFAULT_GAME_DIR" ]]; then
  GAME_DIR="$DEFAULT_GAME_DIR"
fi
STAMP="$PROJ/state/checkpoints/00_env.done"
mkdir -p "$PROJ/state/checkpoints"

echo "[Stage 0] Checking macOS SDK & arm64 toolchain..."
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
CLANG_BIN="$(xcrun --sdk macosx -f clang++)"
[[ -d "$SDK_PATH" ]] || { echo "ERROR: macOS SDK missing" >&2; exit 1; }
[[ -x "$CLANG_BIN" ]] || { echo "ERROR: clang++ missing" >&2; exit 1; }

ARCH_HOST="$(uname -m)"
[[ "$ARCH_HOST" == "arm64" ]] || { echo "ERROR: Expected arm64 host, got $ARCH_HOST" >&2; exit 1; }

for tool in cmake ninja python3 codesign otool lipo nm shasum ditto curl tar; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: Required tool '$tool' missing (brew install cmake ninja)" >&2; exit 1; }
done

echo "[Stage 0] Staging / verifying arm64 ANGLE Metal libraries..."
"$PROJ/scripts/stage_angle.sh"

ANGLE_EGL="$PROJ/stage/angle/lib/libEGL.dylib"
ANGLE_GLES="$PROJ/stage/angle/lib/libGLESv2.dylib"
[[ -f "$ANGLE_EGL" && -f "$ANGLE_GLES" ]] || { echo "ERROR: Staged ANGLE dylibs missing" >&2; exit 1; }
lipo -info "$ANGLE_EGL" | grep -q "arm64" || { echo "ERROR: libEGL.dylib is not arm64" >&2; exit 1; }
lipo -info "$ANGLE_GLES" | grep -q "arm64" || { echo "ERROR: libGLESv2.dylib is not arm64" >&2; exit 1; }
grep -aFq "ANGLE Metal Renderer" "$ANGLE_GLES" || { echo "ERROR: libGLESv2.dylib lacks ANGLE Metal Renderer" >&2; exit 1; }

echo "[Stage 0] Checking icon extractor..."
ICON_SCRIPT="$PROJ/scripts/extract_exe_icon.py"
[[ -f "$ICON_SCRIPT" ]] || { echo "ERROR: extract_exe_icon.py missing at $ICON_SCRIPT" >&2; exit 1; }

echo "[Stage 0] Checking disk free space (>= 5 GB required)..."
FREE_KB="$(df -k "$PROJ" | awk 'NR==2 {print $4}')"
if (( FREE_KB < 5242880 )); then
  echo "ERROR: Insufficient free disk space (${FREE_KB} KB)" >&2
  exit 1
fi

if [[ -n "$GAME_DIR" && -d "$GAME_DIR" ]]; then
  echo "[Stage 0] Verifying read-only accessibility of $GAME_DIR..."
  GAME_DIR="$GAME_DIR" python3 - <<'PY'
import os, sys

root = os.environ["GAME_DIR"]
if not os.path.isfile(os.path.join(root, "Amakano3.pfs")):
    print(f"ERROR: Amakano3.pfs not found in {root}", file=sys.stderr)
    sys.exit(1)

bad = []
count = 0
for dp, _dns, fns in os.walk(root):
    if not os.access(dp, os.R_OK | os.X_OK):
        bad.append(dp)
    for fn in fns:
        count += 1
        fp = os.path.join(dp, fn)
        if not os.access(fp, os.R_OK):
            bad.append(fp)

if bad:
    print("ERROR: Unreadable files detected:", bad[:10], file=sys.stderr)
    print(f'Fix with: sudo chmod -R a+rX "{root}"', file=sys.stderr)
    sys.exit(1)
print(f"[Stage 0] Verified {count} files in {root} (all R_OK).")
PY
else
  echo "[Stage 0] GAME_DIR not set; will build app with fallback icon (game directory will be requested on first launch)."
fi

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP"
echo "[Stage 0] Environment check PASSED."

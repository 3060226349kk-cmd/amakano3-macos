#!/bin/bash
# Stage 5: Self-contained Mach-O, dylib leak, strict codesign & archive verification
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
DEFAULT_GAME_DIR="$HOME/Projects/AMAKANO3"
GAME_DIR="${GAME_DIR:-}"
if [[ -z "$GAME_DIR" && -d "$DEFAULT_GAME_DIR" ]]; then
  GAME_DIR="$DEFAULT_GAME_DIR"
fi
APP_OUT_DIR="${APP_OUT_DIR:-$HOME/Applications}"
APP_BUNDLE="${APP_BUNDLE:-$APP_OUT_DIR/甜蜜女友3.app}"
APP_SUPPORT="$HOME/Library/Application Support/Amakano3"
STAMP="$PROJ/state/checkpoints/05_verify.done"
REPORT_OUT="$PROJ/state/probe_report.txt"
mkdir -p "$PROJ/state/checkpoints"

PROBE_SCRIPT="$HOME/.agents/skills/verifying-game-ports/scripts/probe_macos_port.sh"
if [[ -f "$PROBE_SCRIPT" ]]; then
  echo "[Stage 5] Running verifying-game-ports probe_macos_port.sh..."
  bash "$PROBE_SCRIPT" "$APP_BUNDLE" "$GAME_DIR" "$APP_SUPPORT" | tee "$REPORT_OUT"
fi

echo "[Stage 5] Checking arm64 architecture & zero external library path leaks (otool -L)..."
for bin in \
  "$APP_BUNDLE/Contents/MacOS/Amakano3" \
  "$APP_BUNDLE/Contents/Frameworks/libEGL.dylib" \
  "$APP_BUNDLE/Contents/Frameworks/libGLESv2.dylib"
do
  lipo -info "$bin" | grep -q "arm64" || { echo "ERROR: Non-arm64 binary $bin" >&2; exit 1; }
  if otool -L "$bin" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/|/tmp/|/var/'; then
    echo "ERROR: External path leak detected in $bin" >&2
    exit 1
  fi
done

echo "[Stage 5] Verifying strict deep codesign & zero quarantine attributes..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
if xattr "$APP_BUNDLE" 2>/dev/null | grep -q "com.apple.quarantine"; then
  echo "ERROR: Residual quarantine attribute on $APP_BUNDLE" >&2
  exit 1
fi

if [[ -f "$APP_BUNDLE/Contents/Resources/full_cg_unlock.zip" ]]; then
  echo "[Stage 5] Verifying full_cg_unlock.zip contains strictly saveg.dat only..."
  ZIP_ENTRIES="$(unzip -Z1 "$APP_BUNDLE/Contents/Resources/full_cg_unlock.zip")"
  if [[ "$ZIP_ENTRIES" != "saveg.dat" ]]; then
    echo "ERROR: Unexpected files in full_cg_unlock.zip: $ZIP_ENTRIES" >&2
    exit 1
  fi
fi

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP"
echo "[Stage 5] All verification gates PASSED."

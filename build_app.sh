#!/bin/bash
# Build and install 甜蜜女友3.app for Apple Silicon macOS (arm64 + ANGLE Metal).
#
# Usage:
#   GAME_DIR="/path/to/AMAKANO3" ./build_app.sh
#   GAME_DIR="/path/to/AMAKANO3" APP_OUT_DIR="$HOME/Applications" ./build_app.sh --rebuild-native
#   ./build_app.sh --with-tests
set -euo pipefail

PROJ="$(cd "$(dirname "$0")" && pwd)"

REBUILD_NATIVE=0
SKIP_TESTS=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild-native) REBUILD_NATIVE=1; shift ;;
    --with-tests)     SKIP_TESTS=0; shift ;;
    --skip-tests)     SKIP_TESTS=1; shift ;;
    *) echo "Unknown option: $1 (supported: --rebuild-native, --with-tests, --skip-tests)" >&2; exit 2 ;;
  esac
done

export SKIP_TESTS

if [[ "$REBUILD_NATIVE" == "1" ]]; then
  rm -rf "$PROJ/stage/build-gles"
  rm -f "$PROJ/state/checkpoints/02_ctest.done" \
        "$PROJ/state/checkpoints/03_angle_audit.done" \
        "$PROJ/state/checkpoints/04_build_app.done" \
        "$PROJ/state/checkpoints/05_verify.done"
fi

"$PROJ/scripts/check_env.sh"
"$PROJ/scripts/build_ffmpeg_static.sh"
"$PROJ/scripts/test_engine.sh"
"$PROJ/scripts/build_app.sh"
"$PROJ/scripts/verify_port.sh"

#!/bin/bash
# Stage 2 & Stage 3:
#   Stage 2 (02_ctest.done): Headless + Apple AudioUnit + Static FFmpeg ctests & layering invariants
#   Stage 3 (03_angle_audit.done): Build ANGLE Metal artemis_core + run ANGLE Metal compositor_regressions + optional real-asset audit
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
ENG="$PROJ/engine"
FFMPEG_DIR="$PROJ/stage/ffmpeg"
ANGLE_DIR="$PROJ/stage/angle"
DEFAULT_GAME_DIR="$HOME/Projects/AMAKANO3"
GAME_DIR="${GAME_DIR:-}"
if [[ -z "$GAME_DIR" && -d "$DEFAULT_GAME_DIR" ]]; then
  GAME_DIR="$DEFAULT_GAME_DIR"
fi
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

STAMP_CTEST="$PROJ/state/checkpoints/02_ctest.done"
STAMP_AUDIT="$PROJ/state/checkpoints/03_angle_audit.done"
mkdir -p "$PROJ/state/checkpoints"

FFMPEG_LIBS="$FFMPEG_DIR/lib/libavformat.a;$FFMPEG_DIR/lib/libavcodec.a;$FFMPEG_DIR/lib/libswresample.a;$FFMPEG_DIR/lib/libswscale.a;$FFMPEG_DIR/lib/libavutil.a;-lz"

# ---- Stage 2: Synthetic Regression Suite + AGENT.md Layering Invariants ----
if [[ "${SKIP_TESTS:-0}" == "1" ]]; then
  echo "[Stage 2] SKIP_TESTS=1; skipping synthetic ctest suite."
elif [[ ! -f "$STAMP_CTEST" ]]; then
  echo "[Stage 2] Verifying AGENT.md module layering invariants..."
  if grep -rn '#include "script/' "$ENG/src/render/" >/dev/null 2>&1; then
    echo "ERROR: src/render/ must not include script/" >&2
    exit 1
  fi
  if grep -rn '#include "render/' "$ENG/src/script/"*.h >/dev/null 2>&1; then
    echo "ERROR: src/script/*.h must not include render/" >&2
    exit 1
  fi

  TEST_BUILD="$PROJ/stage/build-ctest"
  echo "[Stage 2] Configuring & building synthetic test suite (Apple AudioUnit + Static FFmpeg)..."
  cmake -S "$ENG" -B "$TEST_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
    -DARTC_BUILD_TESTS=ON \
    -DARTC_BUILD_MAC_HOST=OFF \
    -DARTC_AUDIO_BACKEND=APPLE \
    -DARTC_ENABLE_FFMPEG=ON \
    -DFFMPEG_FOUND=ON \
    -DFFMPEG_INCLUDE_DIRS="$FFMPEG_DIR/include" \
    -DFFMPEG_LIBRARIES="$FFMPEG_LIBS"
  cmake --build "$TEST_BUILD" -j"$JOBS"
  echo "[Stage 2] Running ctest suite..."
  ctest --test-dir "$TEST_BUILD" --output-on-failure -j4
  rm -rf "$TEST_BUILD"
  date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP_CTEST"
  echo "[Stage 2] All synthetic regressions PASSED."
else
  echo "[Stage 2] Synthetic regressions already passed (checkpoint hit)."
fi

# ---- Stage 3: Production ANGLE Metal Static Core + ANGLE Metal Regressions + Optional Real Asset Audit ----
GLES_BUILD="$PROJ/stage/build-gles"
if [[ ! -f "$STAMP_AUDIT" || ! -f "$GLES_BUILD/libartemis_core.a" || ! -f "$GLES_BUILD/liblua51.a" ]]; then
  echo "[Stage 3] Building production arm64 artemis_core (GLES -> ANGLE Metal + Apple AudioUnit + Static FFmpeg)..."

  WRAP_DIR="$PROJ/stage/cmake-gles-wrap"
  mkdir -p "$WRAP_DIR"
  cat > "$WRAP_DIR/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.16)
project(amakano3_gles_stage C CXX OBJCXX)

add_library(staged_angle INTERFACE)
target_include_directories(staged_angle INTERFACE "$ANGLE_DIR/include")
target_link_libraries(staged_angle INTERFACE
    "$ANGLE_DIR/lib/libGLESv2.dylib"
    "$ANGLE_DIR/lib/libEGL.dylib")

set(ARTC_GRAPHICS_BACKEND "GLES" CACHE STRING "" FORCE)
set(ARTC_AUDIO_BACKEND "APPLE" CACHE STRING "" FORCE)
set(ARTC_GLES_TARGET "staged_angle" CACHE STRING "" FORCE)
set(ARTC_BUILD_TESTS ON CACHE BOOL "" FORCE)
set(ARTC_TEST_GLES ON CACHE BOOL "" FORCE)
set(ARTC_BUILD_CLI ON CACHE BOOL "" FORCE)
set(ARTC_BUILD_MAC_HOST OFF CACHE BOOL "" FORCE)
set(ARTC_ENABLE_FFMPEG ON CACHE BOOL "" FORCE)
set(FFMPEG_FOUND ON CACHE BOOL "" FORCE)
set(FFMPEG_INCLUDE_DIRS "$FFMPEG_DIR/include" CACHE STRING "" FORCE)
set(FFMPEG_LIBRARIES "$FFMPEG_LIBS" CACHE STRING "" FORCE)

add_subdirectory("$ENG" engine_build)
EOF

  cmake -S "$WRAP_DIR" -B "$GLES_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
    -DCMAKE_BUILD_RPATH="$ANGLE_DIR/lib"

  if [[ "${SKIP_TESTS:-0}" == "1" ]]; then
    cmake --build "$GLES_BUILD" --target artemis_core lua51 -j"$JOBS"
  else
    cmake --build "$GLES_BUILD" --target artemis_core lua51 artc compositor_regressions font_style_regressions -j"$JOBS"
  fi

  cp -f "$GLES_BUILD/engine_build/libartemis_core.a" "$GLES_BUILD/libartemis_core.a"
  cp -f "$GLES_BUILD/engine_build/liblua51.a" "$GLES_BUILD/liblua51.a"

  if [[ "${SKIP_TESTS:-0}" != "1" ]]; then
    echo "[Stage 3] Running real ANGLE Metal offscreen compositor & font_style regressions..."
    ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
      "$GLES_BUILD/engine_build/tests/font_style_regressions"
    ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
      "$GLES_BUILD/engine_build/tests/compositor_regressions"

    if [[ -n "$GAME_DIR" && -f "$GAME_DIR/Amakano3.pfs" && -f "$GAME_DIR/Amakano3_chs.xp3" ]]; then
      echo "[Stage 3] Compiling & running read-only AMAKANO3 real-asset ANGLE Metal audit..."
      AUDIT_BIN="$GLES_BUILD/audit_amakano3_assets"
      xcrun --sdk macosx clang++ \
        -std=c++17 -O2 -Wall -Wextra \
        -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK_PATH" \
        -DARTC_HAS_GLES=1 -DARTC_HAS_FFMPEG=1 -DARTC_AUDIO_APPLE=1 \
        -I "$ENG/src" -I "$ENG/src/render" -I "$ENG/third_party" \
        -I "$ANGLE_DIR/include" -I "$FFMPEG_DIR/include" \
        "$PROJ/host/audit_amakano3_assets.cpp" \
        "$GLES_BUILD/libartemis_core.a" \
        "$GLES_BUILD/liblua51.a" \
        "$FFMPEG_DIR/lib/libavformat.a" \
        "$FFMPEG_DIR/lib/libavcodec.a" \
        "$FFMPEG_DIR/lib/libswresample.a" \
        "$FFMPEG_DIR/lib/libswscale.a" \
        "$FFMPEG_DIR/lib/libavutil.a" \
        -L "$ANGLE_DIR/lib" -lGLESv2 -lEGL \
        -Xlinker -rpath -Xlinker "$ANGLE_DIR/lib" \
        -lz \
        -framework Foundation -framework CoreAudio -framework AudioToolbox -framework AVFoundation \
        -o "$AUDIT_BIN"

      ANGLE_DEFAULT_PLATFORM=metal "$AUDIT_BIN" "$GAME_DIR"
      rm -f "$AUDIT_BIN"
    fi
    rm -rf "$GLES_BUILD/engine_build/tests"
  fi

  date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP_AUDIT"
  echo "[Stage 3] ANGLE Metal core build PASSED."
else
  echo "[Stage 3] ANGLE Metal core already built (checkpoint hit)."
fi

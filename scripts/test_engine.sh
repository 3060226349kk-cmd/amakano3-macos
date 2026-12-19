#!/bin/bash
# Stage 2 & Stage 3:
#   Stage 2 (02_ctest.done): Headless + Apple AudioUnit (0.0f muted) + Static FFmpeg ctests & layering invariants
#   Stage 3 (03_angle_audit.done): Build SHA-tracked ANGLE Metal artemis_core + ANGLE Metal suites + real-asset audit + mutation checks
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
ENG="$PROJ/engine"
FFMPEG_DIR="$PROJ/stage/ffmpeg"
ANGLE_DIR="$PROJ/stage/angle"
DEFAULT_GAME_DIR="$HOME/Projects/Gal/《甜蜜女友》/Amakano3/game"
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

ENG_SHA="$(
  find "$ENG/src" "$ENG/third_party" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 shasum -a 256 \
    | shasum -a 256 \
    | awk '{print $1}'
)"

# ---- Stage 2: Synthetic Regression Suite + AGENT.md Layering Invariants ----
if [[ "${SKIP_TESTS:-0}" == "1" ]]; then
  echo "[Stage 2] SKIP_TESTS=1; skipping synthetic ctest suite."
elif [[ ! -f "$STAMP_CTEST" || "$(cat "$STAMP_CTEST.sha256" 2>/dev/null || true)" != "$ENG_SHA" ]]; then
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
  CTEST_SAVE_TMP="$(mktemp -d)"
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
  echo "[Stage 2] Running ctest suite (silent zero-gain output gate)..."
  ARTC_MUTE=1 ARTC_SAVE_DIR="$CTEST_SAVE_TMP" \
    ctest --test-dir "$TEST_BUILD" --output-on-failure -j4
  rm -rf "$TEST_BUILD" "$CTEST_SAVE_TMP"
  printf '%s\n' "$ENG_SHA" > "$STAMP_CTEST.sha256"
  date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP_CTEST"
  echo "[Stage 2] All synthetic regressions PASSED."
else
  echo "[Stage 2] Synthetic regressions already passed for engine SHA ${ENG_SHA:0:12} (checkpoint hit)."
fi

# ---- Stage 3: Production ANGLE Metal Static Core + ANGLE Metal Regressions + Real Asset Audit ----
GLES_BUILD="$PROJ/stage/build-gles"
CACHED_LIB_SHA="$(cat "$GLES_BUILD/libartemis_core.a.sha256" 2>/dev/null || true)"
NEED_GLES_BUILD=0
if [[ ! -f "$GLES_BUILD/libartemis_core.a" || ! -f "$GLES_BUILD/liblua51.a" || "$CACHED_LIB_SHA" != "$ENG_SHA" ]]; then
  NEED_GLES_BUILD=1
fi
if [[ "${SKIP_TESTS:-0}" != "1" && ( ! -f "$STAMP_AUDIT" || "$(cat "$STAMP_AUDIT.sha256" 2>/dev/null || true)" != "$ENG_SHA" ) ]]; then
  NEED_GLES_BUILD=1
fi

if [[ "$NEED_GLES_BUILD" == "1" ]]; then
  echo "[Stage 3] Building production arm64 artemis_core (SHA ${ENG_SHA:0:12}, GLES -> ANGLE Metal + Apple AudioUnit + Static FFmpeg)..."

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
    cmake --build "$GLES_BUILD" --target artemis_core lua51 artc \
      compositor_regressions font_style_regressions rft_and_message_regressions -j"$JOBS"
  fi

  cp -f "$GLES_BUILD/engine_build/libartemis_core.a" "$GLES_BUILD/libartemis_core.a"
  cp -f "$GLES_BUILD/engine_build/liblua51.a" "$GLES_BUILD/liblua51.a"
  printf '%s\n' "$ENG_SHA" > "$GLES_BUILD/libartemis_core.a.sha256"

  if [[ "${SKIP_TESTS:-0}" != "1" ]]; then
    GLES_SAVE_TMP="$(mktemp -d)"
    echo "[Stage 3] Running real ANGLE Metal offscreen compositor, font_style & rft_and_message regressions..."
    ARTC_MUTE=1 ARTC_SAVE_DIR="$GLES_SAVE_TMP" ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
      "$GLES_BUILD/engine_build/tests/font_style_regressions"
    ARTC_MUTE=1 ARTC_SAVE_DIR="$GLES_SAVE_TMP" ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
      "$GLES_BUILD/engine_build/tests/compositor_regressions"
    ARTC_MUTE=1 ARTC_SAVE_DIR="$GLES_SAVE_TMP" ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
      "$GLES_BUILD/engine_build/tests/rft_and_message_regressions"
    rm -rf "$GLES_SAVE_TMP"

    if [[ -n "$GAME_DIR" && -f "$GAME_DIR/Amakano3.pfs" && -f "$GAME_DIR/Amakano3_chs.xp3" ]]; then
      if pgrep -x Amakano3 >/dev/null 2>&1 || pgrep -f "/Contents/MacOS/Amakano3([[:space:]]|$)" >/dev/null 2>&1; then
        echo "ERROR: Amakano3 game app is currently running; refusing to run asset/runtime audit." >&2
        exit 1
      fi

      echo "[Stage 3] Compiling read-only AMAKANO3 real-asset ANGLE Metal auditor (-Wall -Wextra -Werror)..."
      AUDIT_BIN="$GLES_BUILD/audit_amakano3_assets"
      xcrun --sdk macosx clang++ \
        -std=c++17 -O2 -Wall -Wextra -Werror \
        -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK_PATH" \
        -DARTC_HAS_GLES=1 -DARTC_HAS_FFMPEG=1 -DARTC_AUDIO_APPLE=1 \
        -I "$ENG/src" -I "$ENG/src/render" -I "$ENG/third_party" -I "$ENG/third_party/lua-5.1.5/src" \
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

      echo "[Stage 3] Running --mutation-check negative self-tests (proving audit cannot false-green)..."
      for mut in "--mutation-check" "--mutation-check=bad-shader" "--mutation-check=bad-psb" "--mutation-check=bad-video" "--mutation-check=bad-utf8-script" "--mutation-check=missing-pack"; do
        set +e
        mut_out="$(ANGLE_DEFAULT_PLATFORM=metal ARTC_MUTE=1 "$AUDIT_BIN" "$mut" "$GAME_DIR" 2>&1)"
        mut_rc=$?
        set -e
        if [[ "$mut_rc" -eq 0 || "$mut_rc" -eq 99 ]]; then
          echo "$mut_out" >&2
          echo "ERROR: Auditor failed negative mutation self-test ($mut returned rc=$mut_rc)!" >&2
          exit 1
        fi
        printf '  [Mutation %s -> exit=%d] %s\n' "$mut" "$mut_rc" "$(printf '%s\n' "$mut_out" | grep 'AUDIT FAIL:' | tail -n 1)"
      done

      # Missing split-volume symlink-farm mutation check (.097 omitted -> must fail!)
      MUT_FARM="$(mktemp -d)"
      for f in "$GAME_DIR"/Amakano3.pfs* "$GAME_DIR"/Amakano3_chs.xp3; do
        [[ -e "$f" ]] || continue
        base="$(basename "$f")"
        [[ "$base" == "Amakano3.pfs.097" ]] && continue
        ln -s "$f" "$MUT_FARM/$base"
      done
      set +e
      farm_out="$(ANGLE_DEFAULT_PLATFORM=metal ARTC_MUTE=1 "$AUDIT_BIN" "$MUT_FARM" 2>&1)"
      farm_rc=$?
      set -e
      rm -rf "$MUT_FARM"
      if [[ "$farm_rc" -eq 0 ]]; then
        echo "$farm_out" >&2
        echo "ERROR: Auditor failed missing-.097-volume mutation check!" >&2
        exit 1
      fi
      printf '  [Mutation missing-.097-volume -> exit=%d] %s\n' "$farm_rc" "$(printf '%s\n' "$farm_out" | grep 'AUDIT FAIL:' | tail -n 1)"
      echo "[Stage 3] All negative mutation checks caught cleanly."

      echo "[Stage 3] Running full read-only AMAKANO3 real-asset ANGLE Metal audit..."
      ANGLE_DEFAULT_PLATFORM=metal ARTC_MUTE=1 "$AUDIT_BIN" "$GAME_DIR"
      rm -f "$AUDIT_BIN"

      # Isolated silent artc drive smoke + negative unreachable-assert check
      DRIVE_TMP="$(mktemp -d)"
      echo "[Stage 3] Running isolated silent artc drive boot smoke..."
      ARTC_MUTE=1 ARTC_SAVE_DIR="$DRIVE_TMP/save" ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
        "$GLES_BUILD/engine_build/artc" drive "$GAME_DIR/Amakano3.pfs" --frames 90 --os windows >/dev/null
      set +e
      ARTC_MUTE=1 ARTC_SAVE_DIR="$DRIVE_TMP/save2" ANGLE_DEFAULT_PLATFORM=metal DYLD_LIBRARY_PATH="$ANGLE_DIR/lib" \
        "$GLES_BUILD/engine_build/artc" drive "$GAME_DIR/Amakano3.pfs" --frames 10 --os windows \
        --assert "__nonexistent_impossible_substring__" >/dev/null 2>&1
      bad_drive_rc=$?
      set -e
      rm -rf "$DRIVE_TMP"
      if [[ "$bad_drive_rc" -eq 0 ]]; then
        echo "ERROR: artc drive --assert failed negative mutation check!" >&2
        exit 1
      fi
    fi

    rm -rf "$GLES_BUILD/engine_build/tests"
    printf '%s\n' "$ENG_SHA" > "$STAMP_AUDIT.sha256"
    date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP_AUDIT"
  fi

  echo "[Stage 3] ANGLE Metal core build PASSED (SHA ${ENG_SHA:0:12})."
else
  echo "[Stage 3] ANGLE Metal core already up-to-date for SHA ${ENG_SHA:0:12} (checkpoint hit)."
fi

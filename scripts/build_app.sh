#!/bin/bash
# Stage 4: Atomic assembly, icon extraction, SHA-verified static core check,
# zero-warning ObjC++ host compile, strict deep codesign, and rollback-safe installation
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
ENG="$PROJ/engine"
FFMPEG_DIR="$PROJ/stage/ffmpeg"
ANGLE_DIR="$PROJ/stage/angle"
GLES_BUILD="$PROJ/stage/build-gles"
DEFAULT_GAME_DIR="$HOME/Projects/Gal/《甜蜜女友》/Amakano3/game"
GAME_DIR="${GAME_DIR:-}"
if [[ -z "$GAME_DIR" && -d "$DEFAULT_GAME_DIR" ]]; then
  GAME_DIR="$DEFAULT_GAME_DIR"
fi
APP_OUT_DIR="${APP_OUT_DIR:-$HOME/Applications}"
APP_NAME="甜蜜女友3"
EXEC_NAME="Amakano3"
APP_BUNDLE="$APP_OUT_DIR/$APP_NAME.app"
STAMP="$PROJ/state/checkpoints/04_build_app.done"
mkdir -p "$PROJ/state/checkpoints"

if pgrep -x "$EXEC_NAME" >/dev/null 2>&1 || pgrep -f "/Contents/MacOS/$EXEC_NAME([[:space:]]|$)" >/dev/null 2>&1; then
  echo "ERROR: $APP_NAME ($EXEC_NAME) is currently running; refusing to overwrite live app bundle." >&2
  exit 1
fi

ENG_SHA="$(
  find "$ENG/src" "$ENG/third_party" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 shasum -a 256 \
    | shasum -a 256 \
    | awk '{print $1}'
)"
BUILT_SHA="$(cat "$GLES_BUILD/libartemis_core.a.sha256" 2>/dev/null || true)"
if [[ ! -f "$GLES_BUILD/libartemis_core.a" || "$BUILT_SHA" != "$ENG_SHA" ]]; then
  echo "ERROR: libartemis_core.a SHA ($BUILT_SHA) does not match live engine tree ($ENG_SHA)!" >&2
  exit 1
fi

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

BUNDLE="$WORK/$APP_NAME.app"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Frameworks" "$BUNDLE/Contents/Resources/zh-Hans.lproj"

EXE_PATH=""
if [[ -n "$GAME_DIR" && -f "$GAME_DIR/Amakano3.exe" ]]; then
  EXE_PATH="$GAME_DIR/Amakano3.exe"
  echo "[Stage 4] Extracting high-resolution icon from $EXE_PATH..."
else
  echo "[Stage 4] Generating macOS fallback icon (set GAME_DIR to extract Amakano3.exe icon)..."
fi
python3 "$PROJ/scripts/extract_exe_icon.py" \
  "$EXE_PATH" \
  "$BUNDLE/Contents/Resources/AppIcon.icns"

if [[ -n "$GAME_DIR" && -f "$GAME_DIR/全CG存档/amakano3/saveg.dat" ]]; then
  echo "[Stage 4] Packaging whitelist-only Full-CG unlock archive (saveg.dat only)..."
  mkdir -p "$WORK/cg_whitelist"
  cp -f "$GAME_DIR/全CG存档/amakano3/saveg.dat" "$WORK/cg_whitelist/saveg.dat"
  (cd "$WORK/cg_whitelist" && /usr/bin/zip -q -9 "$BUNDLE/Contents/Resources/full_cg_unlock.zip" saveg.dat)
fi

BUILT_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
cat > "$BUNDLE/Contents/Resources/engine-base.txt" <<EOF
engine_tree_sha=$ENG_SHA
built_utc=$BUILT_UTC
EOF

echo "[Stage 4] Staging arm64 ANGLE Metal dylibs..."
cp -f "$ANGLE_DIR/lib/libEGL.dylib"    "$BUNDLE/Contents/Frameworks/libEGL.dylib"
cp -f "$ANGLE_DIR/lib/libGLESv2.dylib" "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"
chmod 755 "$BUNDLE/Contents/Frameworks/libEGL.dylib" "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"
install_name_tool -id "@rpath/libEGL.dylib"    "$BUNDLE/Contents/Frameworks/libEGL.dylib"
install_name_tool -id "@rpath/libGLESv2.dylib" "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"

echo "[Stage 4] Generating Info.plist & zh-Hans localization..."
cat > "$BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>$APP_NAME</string>
	<key>CFBundleExecutable</key>
	<string>$EXEC_NAME</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>com.azarashisoft.amakano3.macos</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$APP_NAME</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.02</string>
	<key>CFBundleVersion</key>
	<string>102</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.games</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
EOF
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"
cat > "$BUNDLE/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<EOF
CFBundleName = "$APP_NAME";
CFBundleDisplayName = "$APP_NAME";
EOF
printf '\n' > "$BUNDLE/Contents/Resources/zh-Hans.lproj/Localizable.strings"

echo "[Stage 4] Compiling native arm64 Mach-O executable ($EXEC_NAME) with -Wall -Wextra -Werror..."
xcrun --sdk macosx clang++ \
  -ObjC++ -std=c++17 -fobjc-arc \
  -O2 -Wall -Wextra -Werror \
  -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK_PATH" \
  -DARTC_HAS_GLES=1 -DARTC_HAS_FFMPEG=1 -DARTC_AUDIO_APPLE=1 \
  -I "$ENG/src" -I "$ENG/src/render" -I "$ENG/third_party" -I "$ENG/third_party/lua-5.1.5/src" \
  -I "$ANGLE_DIR/include" -I "$FFMPEG_DIR/include" \
  "$PROJ/host/AmakanoApp.mm" \
  "$GLES_BUILD/libartemis_core.a" \
  "$GLES_BUILD/liblua51.a" \
  "$FFMPEG_DIR/lib/libavformat.a" \
  "$FFMPEG_DIR/lib/libavcodec.a" \
  "$FFMPEG_DIR/lib/libswresample.a" \
  "$FFMPEG_DIR/lib/libswscale.a" \
  "$FFMPEG_DIR/lib/libavutil.a" \
  -L "$BUNDLE/Contents/Frameworks" \
  -lGLESv2 -lEGL \
  -lz \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -framework Cocoa \
  -framework Metal \
  -framework QuartzCore \
  -framework IOSurface \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework AVFoundation \
  -framework CoreGraphics \
  -framework Foundation \
  -o "$BUNDLE/Contents/MacOS/$EXEC_NAME"

echo "[Stage 4] Signing dylibs & app bundle with strict verification..."
xattr -cr "$BUNDLE" 2>/dev/null || true
codesign --force --sign - "$BUNDLE/Contents/Frameworks/libEGL.dylib"
codesign --force --sign - "$BUNDLE/Contents/Frameworks/libGLESv2.dylib"
codesign --force --deep --sign - "$BUNDLE"
codesign --verify --deep --strict --verbose=2 "$BUNDLE"

mkdir -p "$APP_OUT_DIR"
if [[ -e "$APP_BUNDLE" ]]; then
  mkdir -p "$HOME/.Trash"
  TS="$(date +%Y%m%d-%H%M%S)"
  TRASH_TARGET="$HOME/.Trash/${APP_NAME}-${TS}.app.old"
  while [[ -e "$TRASH_TARGET" ]]; do
    TS="${TS}_1"
    TRASH_TARGET="$HOME/.Trash/${APP_NAME}-${TS}.app.old"
  done
  echo "[Stage 4] Moving previous bundle to Trash (rename back to .app to roll back): $TRASH_TARGET"
  mv "$APP_BUNDLE" "$TRASH_TARGET"
fi

mv "$BUNDLE" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
shasum -a 256 "$APP_BUNDLE/Contents/MacOS/$EXEC_NAME" > "$PROJ/state/build_sha256.txt"
REPAIR_GAMES_SCRIPT="$HOME/Projects/Gal/_shared/repair-games-category.sh"
if [[ -x "$REPAIR_GAMES_SCRIPT" && ( "$APP_BUNDLE" == "$HOME/Applications/"* || "$APP_BUNDLE" == "/Applications/"* ) ]]; then
  "$REPAIR_GAMES_SCRIPT" --post-install --app "$APP_BUNDLE"
else
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

printf '%s\n' "$BUILT_UTC" > "$STAMP"
echo "[Stage 4] Built and signed $APP_BUNDLE successfully."

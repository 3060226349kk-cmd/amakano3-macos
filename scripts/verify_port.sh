#!/bin/bash
# Stage 5: Self-contained Mach-O, engine freshness, symlink safety, strict codesign,
# archive whitelist, and windowless offscreen Metal QA smoke + zero-mutation verification
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
ENG="$PROJ/engine"
DEFAULT_GAME_DIR="$HOME/Projects/Gal/《甜蜜女友》/Amakano3/game"
GAME_DIR="${GAME_DIR:-}"
if [[ -z "$GAME_DIR" && -d "$DEFAULT_GAME_DIR" ]]; then
  GAME_DIR="$DEFAULT_GAME_DIR"
fi
APP_OUT_DIR="${APP_OUT_DIR:-$HOME/Applications}"
APP_BUNDLE="${APP_BUNDLE:-$APP_OUT_DIR/甜蜜女友3.app}"
EXEC_BIN="$APP_BUNDLE/Contents/MacOS/Amakano3"
APP_SUPPORT="$HOME/Library/Application Support/Amakano3"
PREF_PLIST="$HOME/Library/Preferences/com.azarashisoft.amakano3.macos.plist"
STAMP="$PROJ/state/checkpoints/05_verify.done"
REPORT_OUT="$PROJ/state/probe_report.txt"
mkdir -p "$PROJ/state/checkpoints"

PROBE_SCRIPT="$HOME/.agents/skills/verifying-game-ports/scripts/probe_macos_port.sh"
if [[ -f "$PROBE_SCRIPT" ]]; then
  echo "[Stage 5] Running verifying-game-ports probe_macos_port.sh..."
  bash "$PROBE_SCRIPT" "$APP_BUNDLE" "$GAME_DIR" "$APP_SUPPORT" | tee "$REPORT_OUT"
fi

echo "[Stage 5] Verifying engine-base.txt SHA & source-vs-binary freshness..."
ENG_SHA="$(
  find "$ENG/src" "$ENG/third_party" "$ENG/CMakeLists.txt" "$ENG/cmake" -type f -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 shasum -a 256 \
    | shasum -a 256 \
    | awk '{print $1}'
)"
STAMPED_SHA="$(grep '^engine_tree_sha=' "$APP_BUNDLE/Contents/Resources/engine-base.txt" | cut -d= -f2)"
if [[ "$STAMPED_SHA" != "$ENG_SHA" ]]; then
  echo "ERROR: Stamped engine_tree_sha ($STAMPED_SHA) != live engine tree ($ENG_SHA)" >&2
  exit 1
fi
if [[ -f "$PROJ/state/build_sha256.txt" ]]; then
  EXPECTED_BIN_SHA="$(awk '{print $1}' "$PROJ/state/build_sha256.txt")"
  ACTUAL_BIN_SHA="$(shasum -a 256 "$EXEC_BIN" | awk '{print $1}')"
  if [[ "$EXPECTED_BIN_SHA" != "$ACTUAL_BIN_SHA" ]]; then
    echo "ERROR: Installed executable SHA-256 ($ACTUAL_BIN_SHA) != build_sha256.txt ($EXPECTED_BIN_SHA)" >&2
    exit 1
  fi
fi

BIN_MTIME="$(stat -f %m "$EXEC_BIN")"
NEWEST_SRC_MTIME="$(
  find "$ENG/src" "$PROJ/host" -type f -exec stat -f %m {} + | sort -nr | head -n 1
)"
if (( BIN_MTIME < NEWEST_SRC_MTIME )); then
  echo "ERROR: Installed binary ($BIN_MTIME) is older than newest source file ($NEWEST_SRC_MTIME)!" >&2
  exit 1
fi

echo "[Stage 5] Verifying zero external symlink escapes inside bundle..."
APP_BUNDLE="$APP_BUNDLE" python3 - <<'PY'
import os, sys
bundle = os.path.realpath(os.environ["APP_BUNDLE"])
for dp, dns, fns in os.walk(os.environ["APP_BUNDLE"], followlinks=False):
    for name in dns + fns:
        p = os.path.join(dp, name)
        if os.path.islink(p):
            target = os.path.realpath(p)
            if not (target == bundle or target.startswith(bundle + os.sep)):
                print(f"ERROR: Bundle symlink escapes outside .app: {p} -> {target}", file=sys.stderr)
                sys.exit(1)
PY

echo "[Stage 5] Checking arm64 architecture & zero external library path leaks (otool -L)..."
for bin in \
  "$EXEC_BIN" \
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

# Windowless, silent offscreen Metal QA smoke & immutability check when GAME_DIR is available
if [[ -n "$GAME_DIR" && -f "$GAME_DIR/Amakano3.pfs" ]]; then
  if pgrep -x Amakano3 >/dev/null 2>&1 || pgrep -f "/Contents/MacOS/Amakano3([[:space:]]|$)" >/dev/null 2>&1; then
    echo "ERROR: Amakano3 game app is currently running; refusing runtime smoke." >&2
    exit 1
  fi

  QA_TMP="$(mktemp -d)"
  trap 'rm -rf "$QA_TMP"' EXIT

  # Capture BEFORE immutability manifest of GAME_DIR, real APP_SUPPORT, and Preferences plist
  GAME_DIR="$GAME_DIR" APP_SUPPORT="$APP_SUPPORT" PREF_PLIST="$PREF_PLIST" OUT_JSON="$QA_TMP/before.json" python3 - <<'PY'
import hashlib, json, os

def snap_tree(root, hash_files=False):
    if not root or not os.path.exists(root):
        return {"exists": False, "entries": {}}
    entries = {}
    if os.path.isfile(root):
        st = os.stat(root)
        h = hashlib.sha256(open(root, "rb").read()).hexdigest() if hash_files else ""
        entries["."] = [st.st_size, st.st_mtime_ns, h]
        return {"exists": True, "entries": entries}
    for dp, _dns, fns in os.walk(root):
        for fn in sorted(fns):
            fp = os.path.join(dp, fn)
            rel = os.path.relpath(fp, root)
            st = os.stat(fp)
            h = hashlib.sha256(open(fp, "rb").read()).hexdigest() if hash_files else ""
            entries[rel] = [st.st_size, st.st_mtime_ns, h]
    return {"exists": True, "entries": entries}

data = {
    "game_dir": snap_tree(os.environ["GAME_DIR"], hash_files=False),
    "app_support": snap_tree(os.environ["APP_SUPPORT"], hash_files=True),
    "pref_plist": snap_tree(os.environ["PREF_PLIST"], hash_files=True),
}
with open(os.environ["OUT_JSON"], "w", encoding="utf-8") as f:
    json.dump(data, f)
PY

  echo "[Stage 5] Verifying --headless-qa refuses missing/real AMAKANO3_HOME (exit code 2)..."
  set +e
  env -u AMAKANO3_HOME "$EXEC_BIN" --headless-qa --frames 1 >/dev/null 2>&1
  refuse_unset_rc=$?
  AMAKANO3_HOME="$APP_SUPPORT" "$EXEC_BIN" --headless-qa --frames 1 >/dev/null 2>&1
  refuse_real_rc=$?
  set -e
  if [[ "$refuse_unset_rc" -ne 2 || "$refuse_real_rc" -ne 2 ]]; then
    echo "ERROR: Offscreen QA isolation guard failed (unset=$refuse_unset_rc, real=$refuse_real_rc; expected 2)!" >&2
    exit 1
  fi

  echo "[Stage 5] Running windowless, silent offscreen Metal 180-frame boot smoke..."
  mkdir -p "$QA_TMP/home"
  AMAKANO3_HOME="$QA_TMP/home" AMAKANO3_QA_OFFSCREEN=1 AMAKANO3_MUTE=1 \
    "$EXEC_BIN" "$GAME_DIR" --headless-qa --frames 180 \
    --snapshot "179:$QA_TMP/title.png" \
    --state-json "$QA_TMP/state.json"

  SIPS_W="$(sips -g pixelWidth "$QA_TMP/title.png" | awk '/pixelWidth:/{print $2}')"
  SIPS_H="$(sips -g pixelHeight "$QA_TMP/title.png" | awk '/pixelHeight:/{print $2}')"
  if [[ "$SIPS_W" != "3840" || "$SIPS_H" != "2160" ]]; then
    echo "ERROR: Expected 3840x2160 offscreen stage PNG, got ${SIPS_W}x${SIPS_H}" >&2
    exit 1
  fi

  STATE_JSON="$QA_TMP/state.json" TITLE_PNG="$QA_TMP/title.png" python3 - <<'PY'
import json, os, sys
st = json.load(open(os.environ["STATE_JSON"], "r", encoding="utf-8"))
assert "Metal" in st.get("gl_renderer", ""), f"Expected Metal renderer, got {st.get('gl_renderer')}"
assert st.get("audio_master_muted") is True, "Expected audio_master_muted == True"
ma = st.get("menu_audit", {})
assert ma.get("fullscreen_item_count") == 1, f"Expected 1 fullscreen menu item, got {ma}"
assert ma.get("has_paste_cmd_v") is True, "Missing Edit -> Paste Cmd+V"
assert ma.get("has_minimize_opt_cmd_m") is True, "Missing Window -> Minimize Opt+Cmd+M"
assert ma.get("has_english_residue") is False, f"English residue in menu bar: {ma}"
assert os.path.getsize(os.environ["TITLE_PNG"]) > 16384, "Title PNG unexpectedly tiny/blank"
PY

  # Verify AFTER immutability manifest matches BEFORE 100% (0 bytes changed)
  GAME_DIR="$GAME_DIR" APP_SUPPORT="$APP_SUPPORT" PREF_PLIST="$PREF_PLIST" BEFORE_JSON="$QA_TMP/before.json" python3 - <<'PY'
import hashlib, json, os, sys

def snap_tree(root, hash_files=False):
    if not root or not os.path.exists(root):
        return {"exists": False, "entries": {}}
    entries = {}
    if os.path.isfile(root):
        st = os.stat(root)
        h = hashlib.sha256(open(root, "rb").read()).hexdigest() if hash_files else ""
        entries["."] = [st.st_size, st.st_mtime_ns, h]
        return {"exists": True, "entries": entries}
    for dp, _dns, fns in os.walk(root):
        for fn in sorted(fns):
            fp = os.path.join(dp, fn)
            rel = os.path.relpath(fp, root)
            st = os.stat(fp)
            h = hashlib.sha256(open(fp, "rb").read()).hexdigest() if hash_files else ""
            entries[rel] = [st.st_size, st.st_mtime_ns, h]
    return {"exists": True, "entries": entries}

before = json.load(open(os.environ["BEFORE_JSON"], "r", encoding="utf-8"))
after = {
    "game_dir": snap_tree(os.environ["GAME_DIR"], hash_files=False),
    "app_support": snap_tree(os.environ["APP_SUPPORT"], hash_files=True),
    "pref_plist": snap_tree(os.environ["PREF_PLIST"], hash_files=True),
}
for k in ("game_dir", "app_support", "pref_plist"):
    if before[k] != after[k]:
        print(f"ERROR: Immutability violation in {k}!", file=sys.stderr)
        sys.exit(1)
print("[Stage 5] Verified 0-byte immutability of GAME_DIR, real SaveData, and Preferences plist.")
PY

  rm -rf "$QA_TMP"
  trap - EXIT
fi

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP"
echo "[Stage 5] All verification gates PASSED."

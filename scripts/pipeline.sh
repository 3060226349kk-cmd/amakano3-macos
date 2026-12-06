#!/bin/bash
# Master Checkpointed & Resumable Automated Porting Pipeline for 甜蜜女友3
# Usage:
#   ./scripts/pipeline.sh            # Resume from last unfinished stage (default)
#   ./scripts/pipeline.sh --force    # Wipe checkpoints (keep reusable stage/ffmpeg & stage/angle) and re-run
#   ./scripts/pipeline.sh --from 3   # Clear checkpoints >= 3 and resume from stage 3
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$PROJ/state"
CKPT_DIR="$STATE_DIR/checkpoints"
STATUS_JSON="$STATE_DIR/status.json"
LOG_FILE="$STATE_DIR/pipeline.log"
LOCK_DIR="$STATE_DIR/pipeline.lock"

mkdir -p "$CKPT_DIR"

FROM_STAGE=0
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --from)  FROM_STAGE="${2:-0}"; shift 2 ;;
    --resume) shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -d "$LOCK_DIR" ]]; then
  OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || echo "")"
  if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
    echo "Pipeline is already running (PID $OLD_PID)."
    exit 0
  fi
  rm -rf "$LOCK_DIR"
fi
mkdir -p "$LOCK_DIR"
echo "$$" > "$LOCK_DIR/pid"

update_status() {
  local stage="$1"
  local state="$2"
  local detail="$3"
  STATUS_JSON="$STATUS_JSON" STAGE="$stage" STATE="$state" DETAIL="$detail" PID="$$" python3 - <<'PY'
import datetime, glob, json, os
ckpts = sorted(os.path.basename(p) for p in glob.glob(os.path.join(os.path.dirname(os.environ["STATUS_JSON"]), "checkpoints/*.done")))
data = {
    "pid": int(os.environ["PID"]),
    "current_stage": os.environ["STAGE"],
    "state": os.environ["STATE"],
    "detail": os.environ["DETAIL"],
    "completed_checkpoints": ckpts,
    "updated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
tmp = os.environ["STATUS_JSON"] + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
os.replace(tmp, os.environ["STATUS_JSON"])
PY
}

cleanup() {
  local rc=$?
  rm -rf "$LOCK_DIR"
  if [[ $rc -ne 0 ]]; then
    update_status "${CURRENT_STAGE:-unknown}" "failed" "Exited with code $rc (re-run pipeline.sh to resume)"
  fi
}
trap cleanup EXIT

if [[ "$FORCE" == "1" ]]; then
  find "$CKPT_DIR" -maxdepth 1 -name '*.done' ! -name '01_ffmpeg.done' -delete
elif [[ "$FROM_STAGE" -gt 0 ]]; then
  for s in 00_env 01_ffmpeg 02_ctest 03_angle_audit 04_build_app 05_verify; do
    num="${s%%_*}"
    if (( 10#$num >= 10#$FROM_STAGE )); then
      rm -f "$CKPT_DIR/$s.done"
    fi
  done
fi

exec > >(tee -a "$LOG_FILE") 2>&1
echo "=================================================================="
echo "[Pipeline] Starting / Resuming Amakano3-macOS pipeline at $(date -u +"%Y-%m-%dT%H:%M:%SZ")"
echo "=================================================================="

CURRENT_STAGE="00_env"
update_status "$CURRENT_STAGE" "running" "Validating SDK, arm64 toolchain, ANGLE dylibs & game directory R_OK"
"$PROJ/scripts/check_env.sh"

CURRENT_STAGE="01_ffmpeg"
update_status "$CURRENT_STAGE" "running" "Building/verifying minimal static arm64 FFmpeg"
"$PROJ/scripts/build_ffmpeg_static.sh"

CURRENT_STAGE="02_03_engine_and_audit"
update_status "$CURRENT_STAGE" "running" "Running synthetic ctest + ANGLE Metal regressions + AMAKANO3 asset audit"
"$PROJ/scripts/test_engine.sh"

CURRENT_STAGE="04_build_app"
update_status "$CURRENT_STAGE" "running" "Compiling zero-warning ObjC++ host, packaging & signing 甜蜜女友3.app"
"$PROJ/scripts/build_app.sh"

CURRENT_STAGE="05_verify"
update_status "$CURRENT_STAGE" "running" "Running verification gates"
"$PROJ/scripts/verify_port.sh"

CURRENT_STAGE="completed"
update_status "completed" "succeeded" "All stages (00..05) completed and verified"
echo "[Pipeline] ALL STAGES SUCCEEDED."

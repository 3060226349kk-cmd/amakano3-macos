#!/bin/bash
# Local checkpoint-resume watchdog helper for long-running unattended builds.
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
STATUS_JSON="$PROJ/state/status.json"
LOCK_DIR="$PROJ/state/pipeline.lock"

if [[ -f "$PROJ/state/checkpoints/05_verify.done" ]]; then
  exit 0
fi

if [[ -d "$LOCK_DIR" ]]; then
  PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || echo "")"
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    exit 0
  fi
fi

echo "[Watchdog] Resuming unfinished pipeline ($(date -u +"%Y-%m-%dT%H:%M:%SZ"))..."
"$PROJ/scripts/pipeline.sh" --resume

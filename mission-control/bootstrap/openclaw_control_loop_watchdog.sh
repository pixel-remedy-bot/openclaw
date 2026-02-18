#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
STALL_MINUTES="${STALL_MINUTES:-15}"
AUTO_WAKE="${AUTO_WAKE:-0}"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"

resolve_openclaw_bin() {
  local hint="${OPENCLAW_BIN}"
  if [[ -n "$hint" && "$hint" == */* && -x "$hint" ]]; then
    echo "$hint"
    return 0
  fi
  if command -v "$hint" >/dev/null 2>&1; then
    command -v "$hint"
    return 0
  fi
  for candidate in \
    "$HOME/Library/pnpm/openclaw" \
    "/opt/homebrew/bin/openclaw" \
    "/usr/local/bin/openclaw" \
    "/usr/bin/openclaw"; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

stalled_output="$(
  python3 - "$STATE_ROOT" "$STALL_MINUTES" <<'PY'
from datetime import datetime, timezone
from pathlib import Path
import sys

state_root = Path(sys.argv[1]).expanduser()
stall_minutes = max(1, int(sys.argv[2]))
stall_seconds = stall_minutes * 60

workspace_map = {
    "main": state_root / "workspace",
    "ops": state_root / "workspace-ops",
    "backend": state_root / "workspace-backend",
    "frontend": state_root / "workspace-frontend",
    "research-seo": state_root / "workspace-research-seo",
    "content": state_root / "workspace-content",
    "evaluator": state_root / "workspace-evaluator",
}

stalled = []
now = datetime.now(tz=timezone.utc).timestamp()
for agent_id, ws in workspace_map.items():
    wp = ws / "WORKING.md"
    if not wp.exists():
        stalled.append((agent_id, "missing"))
        continue
    age_sec = now - wp.stat().st_mtime
    if age_sec > stall_seconds:
        stalled.append((agent_id, f"{int(age_sec // 60)}m"))

if not stalled:
    print("NONE")
else:
    for agent_id, age in stalled:
        print(f"{agent_id}:{age}")
PY
)"

mkdir -p "$STATE_ROOT/workspace/control-loop"
watchdog_file="$STATE_ROOT/workspace/control-loop/WATCHDOG.md"
ts="$(date -u +"%Y-%m-%d %H:%M UTC")"

if [[ "$stalled_output" == "NONE" ]]; then
  echo "[$ts] OK: no stalled workspaces (threshold=${STALL_MINUTES}m)." >>"$watchdog_file"
  echo "Watchdog: no stalls detected."
  exit 0
fi

echo "[$ts] STALLED (threshold=${STALL_MINUTES}m):" >>"$watchdog_file"
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  echo "- $line" >>"$watchdog_file"
done <<<"$stalled_output"

echo "Watchdog detected stalls:"
echo "$stalled_output"

if [[ "$AUTO_WAKE" == "1" ]]; then
  if openclaw_resolved="$(resolve_openclaw_bin)"; then
    wake_text="WATCHDOG_ALERT: stalled workspaces detected -> ${stalled_output//$'\n'/, }"
    "$openclaw_resolved" system event --mode next-heartbeat --text "$wake_text" >/dev/null
    echo "Wake signal sent."
  else
    echo "openclaw CLI not found; cannot send wake signal."
  fi
fi

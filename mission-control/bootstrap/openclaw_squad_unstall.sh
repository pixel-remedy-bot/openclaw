#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
KICK_AGENTS="${KICK_AGENTS:-1}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3
require_cmd "$OPENCLAW_BIN"

python3 - "$STATE_ROOT" <<'PY'
from datetime import datetime, timezone
from pathlib import Path
import sys

state_root = Path(sys.argv[1]).expanduser()
now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

workspace_map = {
    "main": state_root / "workspace",
    "ops": state_root / "workspace-ops",
    "backend": state_root / "workspace-backend",
    "frontend": state_root / "workspace-frontend",
    "research-seo": state_root / "workspace-research-seo",
    "content": state_root / "workspace-content",
    "evaluator": state_root / "workspace-evaluator",
}

for agent_id, ws in workspace_map.items():
    ws.mkdir(parents=True, exist_ok=True)
    wp = ws / "WORKING.md"
    if not wp.exists():
        wp.write_text(
            "\n".join(
                [
                    "# WORKING",
                    "",
                    "## Current objective",
                    "- Recover autonomous flow after stall.",
                    "",
                    "## Done",
                    "- Initialized by unstall bootstrap.",
                    "",
                    "## In progress",
                    "- Waiting for next heartbeat task dispatch.",
                    "",
                    "## Blockers",
                    "- None",
                    "",
                    "## Next exact step",
                    "- Read SOUL.md + policies and execute one highest-priority task.",
                    "",
                    "## Last checkpoint",
                    f"- {now} :: UNSTALL_INIT",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        print(f"Created: {wp}")
    else:
        with wp.open("a", encoding="utf-8") as fh:
            fh.write(f"\n- {now} :: UNSTALL_PING\n")
        print(f"Updated: {wp}")
PY

if [[ "$KICK_AGENTS" == "1" ]]; then
  for agent in ops backend frontend research-seo content evaluator; do
    "$OPENCLAW_BIN" agent \
      --agent "$agent" \
      --message "UNSTALL: Read WORKING.md + SOUL.md + policies. Execute one concrete task now, then write checkpoint with DONE|BLOCKED|RETRYING|ESCALATE and next exact step." \
      --thinking low \
      --timeout 180 >/dev/null || true
    echo "Kick sent: $agent"
  done
fi

echo "Unstall completed."

#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
CFG_PATH="${OPENCLAW_CONFIG_PATH:-$STATE_ROOT/openclaw.json}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
OUT_DIR="$WORKSPACE_MAIN/control-loop/scale"
PROFILE="${PROFILE:-balanced}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$OUT_DIR"
mkdir -p "$STATE_ROOT"
if [[ ! -f "$CFG_PATH" ]]; then
  echo "{}" >"$CFG_PATH"
fi

ts="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/THROUGHPUT_TUNING_LATEST.md"
report_json="$OUT_DIR/throughput-tuning-$ts.json"

python3 - "$CFG_PATH" "$PROFILE" "$report_md" "$report_json" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

cfg_path = Path(sys.argv[1]).expanduser()
profile = sys.argv[2]
report_md = sys.argv[3]
report_json = sys.argv[4]

if profile not in {"balanced", "throughput", "conservative"}:
    raise SystemExit(f"Unsupported PROFILE: {profile}")

cfg = {}
if cfg_path.exists():
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    except Exception:
        cfg = {}

agents = cfg.setdefault("agents", {})
defaults = agents.setdefault("defaults", {})
subagents = defaults.setdefault("subagents", {})
messages = cfg.setdefault("messages", {})
queue = messages.setdefault("queue", {})
env_cfg = cfg.setdefault("env", {})

before = {
    "maxConcurrent": subagents.get("maxConcurrent"),
    "archiveAfterMinutes": subagents.get("archiveAfterMinutes"),
    "queueDebounceMs": queue.get("debounceMs"),
    "queueCap": queue.get("cap"),
    "queueDrop": queue.get("drop"),
    "traceTurns": env_cfg.get("OPENCLAW_A2A_TRACE_TURNS"),
}

if profile == "balanced":
    subagents["maxConcurrent"] = 6
    subagents["archiveAfterMinutes"] = 20
    queue["mode"] = "collect"
    queue["debounceMs"] = 600
    queue["cap"] = 60
    queue["drop"] = "summarize"
    env_cfg["OPENCLAW_A2A_TRACE_TURNS"] = "6"
elif profile == "throughput":
    subagents["maxConcurrent"] = 8
    subagents["archiveAfterMinutes"] = 15
    queue["mode"] = "collect"
    queue["debounceMs"] = 400
    queue["cap"] = 80
    queue["drop"] = "summarize"
    env_cfg["OPENCLAW_A2A_TRACE_TURNS"] = "4"
elif profile == "conservative":
    subagents["maxConcurrent"] = 4
    subagents["archiveAfterMinutes"] = 30
    queue["mode"] = "collect"
    queue["debounceMs"] = 900
    queue["cap"] = 40
    queue["drop"] = "summarize"
    env_cfg["OPENCLAW_A2A_TRACE_TURNS"] = "8"

after = {
    "maxConcurrent": subagents.get("maxConcurrent"),
    "archiveAfterMinutes": subagents.get("archiveAfterMinutes"),
    "queueDebounceMs": queue.get("debounceMs"),
    "queueCap": queue.get("cap"),
    "queueDrop": queue.get("drop"),
    "traceTurns": env_cfg.get("OPENCLAW_A2A_TRACE_TURNS"),
}

cfg_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
md = []
md.append(f"# Phase 5 Throughput Tuning ({now})")
md.append("")
md.append(f"- profile: {profile}")
md.append(f"- config: {cfg_path}")
md.append("")
md.append("## Updated Knobs")
for k in [
    "maxConcurrent",
    "archiveAfterMinutes",
    "queueDebounceMs",
    "queueCap",
    "queueDrop",
    "traceTurns",
]:
    md.append(f"- {k}: {before.get(k)} -> {after.get(k)}")
md.append("")
md.append("## Next Step")
md.append("- Restart gateway to apply throughput knobs.")

Path(report_md).write_text("\n".join(md) + "\n", encoding="utf-8")
Path(report_json).write_text(
    json.dumps(
        {
            "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
            "profile": profile,
            "configPath": str(cfg_path),
            "before": before,
            "after": after,
        },
        indent=2,
    )
    + "\n",
    encoding="utf-8",
)

print(report_md)
print(report_json)
PY

echo "Throughput tuning report: $report_md"

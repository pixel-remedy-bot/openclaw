#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
CFG_PATH="${OPENCLAW_CONFIG_PATH:-$STATE_ROOT/openclaw.json}"
DEFAULT_SUBAGENT_MODEL="${DEFAULT_SUBAGENT_MODEL:-moonshot/kimi-k2.5}"
CODING_MODEL="${CODING_MODEL:-openai-codex/gpt-5.3-codex}"
FAST_CODING_MODEL="${FAST_CODING_MODEL:-openai-codex/gpt-5.3-codex-spark}"
SPECIALIST_MODEL="${SPECIALIST_MODEL:-moonshot/kimi-k2.5}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$STATE_ROOT"
[[ -f "$CFG_PATH" ]] || echo "{}" >"$CFG_PATH"

python3 - "$CFG_PATH" "$DEFAULT_SUBAGENT_MODEL" "$CODING_MODEL" "$SPECIALIST_MODEL" "$FAST_CODING_MODEL" <<'PY'
import json
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1]).expanduser()
default_subagent_model = str(sys.argv[2]).strip() or "google/gemini-2.0-flash"
coding_model = str(sys.argv[3]).strip() or "google/gemini-2.0-flash"
ops_model = str(sys.argv[4]).strip() or "google/gemini-2.0-flash"
fast_coding_model = str(sys.argv[5]).strip() or coding_model
cfg = json.loads(cfg_path.read_text(encoding="utf-8"))

agents = cfg.setdefault("agents", {})
defaults = agents.setdefault("defaults", {})

# Global runtime defaults for stable autonomy.
defaults.setdefault("timeoutSeconds", 900)
# Note: OpenClaw 2026.2.6 rejects per-agent thinkingDefault under agents.list[].
# Use the global default thinking level instead.
defaults["thinkingDefault"] = "high"
defaults.setdefault("verboseDefault", "off")

subdefaults = defaults.setdefault("subagents", {})
subdefaults.setdefault("model", default_subagent_model)
subdefaults["thinking"] = "high"
subdefaults.setdefault("archiveAfterMinutes", 30)
subdefaults["maxConcurrent"] = max(2, int(subdefaults.get("maxConcurrent", 4)))

agent_list = agents.setdefault("list", [])
if not isinstance(agent_list, list):
    agent_list = []
    agents["list"] = agent_list

by_id = {}
for entry in agent_list:
    if isinstance(entry, dict):
        agent_id = str(entry.get("id", "")).strip().lower()
        if agent_id:
            by_id[agent_id] = entry
        # Clean up invalid legacy/forward keys that break config validation.
        # (OpenClaw 2026.2.6 does not accept agents.list[].thinkingDefault.)
        if "thinkingDefault" in entry:
            del entry["thinkingDefault"]

def ensure_agent(agent_id: str):
    entry = by_id.get(agent_id)
    if entry is None:
        entry = {"id": agent_id}
        agent_list.append(entry)
        by_id[agent_id] = entry
    return entry

def pin_agent_model(entry: dict, desired: str):
    existing = entry.get("model")
    primary = desired
    if isinstance(existing, str) and existing.strip():
        primary = existing.strip()
    elif isinstance(existing, dict):
        current_primary = str(existing.get("primary", "")).strip()
        if current_primary:
            primary = current_primary
    entry["model"] = {
        "primary": primary,
        # Explicit empty fallback list disables implicit provider/model switching.
        "fallbacks": [],
    }

def set_subagent_model(entry: dict, primary: str, fallback=None):
    subcfg = entry.setdefault("subagents", {})
    fallbacks = []
    if fallback and fallback != primary:
        fallbacks = [fallback]
    subcfg["model"] = {"primary": primary, "fallbacks": fallbacks}
    subcfg["thinking"] = "high"

# Capability-driven model assignment.

for agent_id in ["main", "backend", "frontend"]:
    entry = ensure_agent(agent_id)
    pin_agent_model(entry, coding_model)
    primary_model = str(entry["model"]["primary"]).strip() or coding_model
    if agent_id in {"backend", "frontend"}:
        # Fast path for small implementation loops in coding lanes.
        # Escalation path remains the full coding model as first fallback.
        set_subagent_model(entry, fast_coding_model, primary_model)
    else:
        set_subagent_model(entry, primary_model)

for agent_id in ["ops", "research-seo", "content", "evaluator"]:
    entry = ensure_agent(agent_id)
    pin_agent_model(entry, ops_model)

cfg_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(f"Updated persona tuning: {cfg_path}")
PY

echo
echo "Persona tuning complete."
echo "Restart recommended: openclaw gateway restart"

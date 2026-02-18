#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
CFG_PATH="${OPENCLAW_CONFIG_PATH:-$STATE_ROOT/openclaw.json}"
DEFAULT_SUBAGENT_MODEL="${DEFAULT_SUBAGENT_MODEL:-moonshot/kimi-k2.5}"
APPLY_SUBAGENT_ANNOUNCE="${APPLY_SUBAGENT_ANNOUNCE:-0}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$STATE_ROOT"
if [[ ! -f "$CFG_PATH" ]]; then
  echo "{}" >"$CFG_PATH"
fi

python3 - "$CFG_PATH" "$DEFAULT_SUBAGENT_MODEL" "$APPLY_SUBAGENT_ANNOUNCE" <<'PY'
import json
import os
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1]).expanduser()
default_subagent_model = str(sys.argv[2]).strip() or "google/gemini-2.0-flash"
apply_subagent_announce = str(sys.argv[3]).strip() == "1"
cfg = {}
if cfg_path.exists():
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise SystemExit(f"Invalid JSON at {cfg_path}: {exc}") from exc

workers = ["ops", "backend", "frontend", "research-seo", "content", "evaluator"]
all_agents_for_a2a = ["main", *workers]

agents = cfg.setdefault("agents", {})
defaults = agents.setdefault("defaults", {})
subdefaults = defaults.setdefault("subagents", {})

# Subagent model policy: preserve existing quality-tuned model when present.
existing_subagent_model = str(subdefaults.get("model", "")).strip()
subdefaults["model"] = existing_subagent_model or default_subagent_model
subdefaults["thinking"] = "high"
subdefaults["maxConcurrent"] = max(1, int(subdefaults.get("maxConcurrent", 4)))
subdefaults["archiveAfterMinutes"] = int(subdefaults.get("archiveAfterMinutes", 30) or 30)
announce = subdefaults.setdefault("announce", {})
announce["mode"] = "digest"
announce["includeTranscriptTurns"] = max(
    4, int(announce.get("includeTranscriptTurns", 6) or 6)
)

heartbeat = defaults.setdefault("heartbeat", {})
heartbeat["every"] = str(heartbeat.get("every", "30m") or "30m")
heartbeat["target"] = "none"
heartbeat["ackMaxChars"] = 0
heartbeat["includeReasoning"] = False

messages = cfg.setdefault("messages", {})
queue = messages.setdefault("queue", {})
queue["mode"] = "followup"
queue.setdefault("debounceMs", 800)
queue.setdefault("cap", 40)
queue.setdefault("drop", "summarize")

tools = cfg.setdefault("tools", {})
agent_to_agent = tools.setdefault("agentToAgent", {})
agent_to_agent["enabled"] = True
allow = agent_to_agent.get("allow")
if not isinstance(allow, list):
    allow = []
for agent_id in all_agents_for_a2a:
    if agent_id not in allow:
        allow.append(agent_id)
agent_to_agent["allow"] = allow

agent_list = agents.setdefault("list", [])
if not isinstance(agent_list, list):
    agent_list = []
    agents["list"] = agent_list

main_entry = None
for entry in agent_list:
    if isinstance(entry, dict) and str(entry.get("id", "")).strip().lower() == "main":
        main_entry = entry
        break
if main_entry is None:
    main_entry = {"id": "main"}
    agent_list.insert(0, main_entry)

main_subagents = main_entry.setdefault("subagents", {})
allow_agents = main_subagents.get("allowAgents")
if not isinstance(allow_agents, list):
    allow_agents = []
for agent_id in workers:
    if agent_id not in allow_agents:
        allow_agents.append(agent_id)
main_subagents["allowAgents"] = allow_agents
existing_main_subagent_model = str(main_subagents.get("model", "")).strip()
main_subagents["model"] = existing_main_subagent_model or default_subagent_model
main_subagents["thinking"] = "high"

# Compatibility mode for OpenClaw 2026.2.6:
# prefer digest-style, human operator updates over raw trace payloads.
env_cfg = cfg.setdefault("env", {})
env_cfg["OPENCLAW_A2A_TRACE_MODE"] = "digest"
env_cfg["OPENCLAW_A2A_TRACE_STYLE"] = "dialog"
try:
    existing_turns = int(str(env_cfg.get("OPENCLAW_A2A_TRACE_TURNS", "2")).strip())
except ValueError:
    existing_turns = 2
env_cfg["OPENCLAW_A2A_TRACE_TURNS"] = str(max(1, min(3, existing_turns)))
state_root = str(cfg_path.parent)
default_media_roots = os.pathsep.join([f"{state_root}/media", "/tmp"])
if not str(env_cfg.get("OPENCLAW_MEDIA_ALLOWED_ROOTS", "")).strip():
    env_cfg["OPENCLAW_MEDIA_ALLOWED_ROOTS"] = default_media_roots

cfg_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(f"Updated autonomy config: {cfg_path}")
PY

timestamp="$(date +%Y%m%d%H%M%S)"
for ws in "$STATE_ROOT/workspace" "$STATE_ROOT"/workspace-*; do
  [[ -d "$ws" ]] || continue
  if [[ -f "$ws/BOOTSTRAP.md" ]]; then
    mv "$ws/BOOTSTRAP.md" "$ws/BOOTSTRAP.md.archived.$timestamp"
    echo "Archived bootstrap file: $ws/BOOTSTRAP.md.archived.$timestamp"
  fi
done

echo
echo "Autonomy tuning complete."
echo "Next: restart gateway -> openclaw gateway restart"

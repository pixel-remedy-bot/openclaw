#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
CFG_PATH="${OPENCLAW_CONFIG_PATH:-$STATE_ROOT/openclaw.json}"
APPROVALS_PATH="${APPROVALS_PATH:-$STATE_ROOT/exec-approvals.json}"
EXEC_SECURITY_PROFILE="${EXEC_SECURITY_PROFILE:-unattended}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$STATE_ROOT"
[[ -f "$CFG_PATH" ]] || echo "{}" >"$CFG_PATH"

python3 - "$CFG_PATH" "$EXEC_SECURITY_PROFILE" <<'PY'
import json
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1]).expanduser()
profile = str(sys.argv[2]).strip().lower()
cfg = json.loads(cfg_path.read_text(encoding="utf-8"))

tools = cfg.setdefault("tools", {})
exec_cfg = tools.setdefault("exec", {})
exec_cfg["host"] = "gateway"
base_safe_bins = [
    "jq",
    "grep",
    "cut",
    "sort",
    "uniq",
    "head",
    "tail",
    "tr",
    "wc",
    "ls",
    "pwd",
    "cat",
    "echo",
    "mkdir",
    "cp",
    "mv",
    "touch",
    "chmod",
    "find",
    "dirname",
    "basename",
    "node",
    "which",
    "git",
    "bash",
    "sh",
    "zsh",
    "pnpm",
    "bun",
    "npm",
    "npx",
    "gh",
    "curl",
    "wget",
]
existing_bins = exec_cfg.get("safeBins")
if not isinstance(existing_bins, list):
    existing_bins = []

if profile in {"unattended", "full", "remote"}:
    exec_cfg["security"] = "full"
    exec_cfg["ask"] = "off"
    merged_bins = []
    seen_bins = set()
    for value in [*base_safe_bins, *existing_bins]:
        name = str(value).strip()
        if not name or name in seen_bins:
            continue
        seen_bins.add(name)
        merged_bins.append(name)
    exec_cfg["safeBins"] = merged_bins
elif profile in {"strict", "hardened", "allowlist"}:
    exec_cfg["security"] = "allowlist"
    exec_cfg["ask"] = "on-miss"
    dangerous_bins = {"rm", "kill", "killall", "sudo", "launchctl", "shutdown", "reboot", "mkfs"}
    merged_bins = []
    seen_bins = set()
    for value in [*base_safe_bins, *existing_bins]:
        name = str(value).strip()
        if not name or name in dangerous_bins or name in seen_bins:
            continue
        seen_bins.add(name)
        merged_bins.append(name)
    exec_cfg["safeBins"] = merged_bins
else:
    raise SystemExit(f"Unsupported EXEC_SECURITY_PROFILE: {profile}")

agents = cfg.setdefault("agents", {})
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

def ensure_agent(agent_id: str):
    entry = by_id.get(agent_id)
    if entry is None:
        entry = {"id": agent_id}
        agent_list.append(entry)
        by_id[agent_id] = entry
    return entry

# Main stays orchestration-only for coding, but must be able to update
# shared coordination artifacts (TEAM_SYNC/WORKING/contracts metadata).
main_entry = ensure_agent("main")
main_tools_cfg = main_entry.setdefault("tools", {})
main_deny = main_tools_cfg.setdefault("deny", [])
if not isinstance(main_deny, list):
    main_deny = []
    main_tools_cfg["deny"] = main_deny
main_deny = [tool_name for tool_name in main_deny if str(tool_name).strip() not in {"write", "edit"}]
for tool_name in ["process", "apply_patch"]:
    if tool_name not in main_deny:
        main_deny.append(tool_name)
main_tools_cfg["deny"] = main_deny

# Non-coding lanes stay app-code-read-only by policy, but can update their own
# checkpoints and contracts in workspace/shared directories.
for agent_id in ["ops", "research-seo", "content", "evaluator"]:
    entry = ensure_agent(agent_id)
    tools_cfg = entry.setdefault("tools", {})
    deny = tools_cfg.setdefault("deny", [])
    if not isinstance(deny, list):
        deny = []
        tools_cfg["deny"] = deny
    deny = [tool_name for tool_name in deny if str(tool_name).strip() not in {"write", "edit"}]
    for tool_name in ["exec", "process", "apply_patch"]:
        if tool_name not in deny:
            deny.append(tool_name)
    tools_cfg["deny"] = deny

# Coding lanes get explicit coding profile.
for agent_id in ["backend", "frontend"]:
    entry = ensure_agent(agent_id)
    tools_cfg = entry.setdefault("tools", {})
    tools_cfg.setdefault("profile", "coding")
    deny = tools_cfg.get("deny")
    if isinstance(deny, list):
        tools_cfg["deny"] = [
            tool_name
            for tool_name in deny
            if str(tool_name).strip() not in {"write", "edit", "apply_patch"}
        ]

cfg_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(f"Updated config: {cfg_path}")
PY

python3 - "$APPROVALS_PATH" "$EXEC_SECURITY_PROFILE" <<'PY'
import json
import sys
from pathlib import Path
from uuid import uuid4

path = Path(sys.argv[1]).expanduser()
profile = str(sys.argv[2]).strip().lower()
if path.exists():
    data = json.loads(path.read_text(encoding="utf-8"))
else:
    data = {"version": 1, "defaults": {}, "agents": {}}

data.setdefault("version", 1)
defaults = data.setdefault("defaults", {})
if profile in {"unattended", "full", "remote"}:
    defaults["security"] = "full"
    defaults["ask"] = "off"
    defaults["askFallback"] = "full"
else:
    defaults["security"] = "allowlist"
    defaults["ask"] = "on-miss"
    defaults["askFallback"] = "allowlist"
agents = data.setdefault("agents", {})

base_patterns = [
    "/usr/bin/git",
    "/usr/bin/env",
    "/usr/bin/python3",
    "/bin/echo",
    "/bin/cat",
    "/usr/bin/grep",
    "/usr/bin/sed",
    "/usr/bin/awk",
    "/usr/bin/find",
    "/usr/bin/xargs",
    "/opt/homebrew/bin/node",
    "/opt/homebrew/bin/pnpm",
    "/opt/homebrew/bin/bun",
]

for agent_id in ["main", "backend", "frontend", "ops", "evaluator"]:
    entry = agents.setdefault(agent_id, {})
    allowlist = entry.setdefault("allowlist", [])
    existing = {item.get("pattern") for item in allowlist if isinstance(item, dict)}
    for pattern in base_patterns:
        if pattern in existing:
            continue
        allowlist.append({"id": str(uuid4()).upper(), "pattern": pattern})

path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(f"Updated approvals: {path}")
PY

echo
echo "Permissions baseline complete."
echo "Exec security profile: $EXEC_SECURITY_PROFILE"
echo "Restart recommended: openclaw gateway restart"

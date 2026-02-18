#!/usr/bin/env bash
set -euo pipefail

OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
QMD_BIN="${QMD_BIN:-}"
STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
SHARED_CONTEXT_PATH="${SHARED_CONTEXT_PATH:-$STATE_ROOT/workspace/shared}"
MEMORY_MAX_RESULTS="${MEMORY_MAX_RESULTS:-14}"
MEMORY_MAX_SNIPPET_CHARS="${MEMORY_MAX_SNIPPET_CHARS:-900}"
MEMORY_MAX_INJECTED_CHARS="${MEMORY_MAX_INJECTED_CHARS:-12000}"
MEMORY_TIMEOUT_MS="${MEMORY_TIMEOUT_MS:-12000}"
MEMORY_EXTRA_PATHS="${MEMORY_EXTRA_PATHS:-}"
AUTO_DISCOVER_EXTRA_PATHS="${AUTO_DISCOVER_EXTRA_PATHS:-1}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

resolve_qmd_bin() {
  if [[ -n "$QMD_BIN" ]]; then
    echo "$QMD_BIN"
    return
  fi
  if command -v qmd >/dev/null 2>&1; then
    command -v qmd
    return
  fi
  if [[ -x "$HOME/.bun/bin/qmd" ]]; then
    echo "$HOME/.bun/bin/qmd"
    return
  fi
  echo ""
}

install_qmd_if_missing() {
  local qmd_path="$1"
  if [[ -n "$qmd_path" ]]; then
    return
  fi
  require_cmd bun
  echo "Installing qmd via bun..."
  bun add --global github:tobi/qmd
}

set_cfg() {
  local path="$1"
  local value="$2"
  local mode="${3:-raw}"
  local current
  current="$("$OPENCLAW_BIN" config get "$path" 2>/dev/null || true)"

  if [[ "$mode" == "json" ]]; then
    if python3 - "$current" "$value" <<'PY'
import json
import sys

try:
    left = json.loads(sys.argv[1])
    right = json.loads(sys.argv[2])
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if left == right else 1)
PY
    then
      return
    fi
  else
    if [[ "$current" == "$value" ]]; then
      return
    fi
  fi

  if [[ "$mode" == "json" ]]; then
    "$OPENCLAW_BIN" config set "$path" "$value" --json
  else
    "$OPENCLAW_BIN" config set "$path" "$value"
  fi
}

require_cmd "$OPENCLAW_BIN"
require_cmd python3

qmd_path="$(resolve_qmd_bin)"
install_qmd_if_missing "$qmd_path"
qmd_path="$(resolve_qmd_bin)"

if [[ -z "$qmd_path" ]]; then
  echo "qmd binary still not found after install attempt." >&2
  exit 1
fi

echo "Using qmd binary: $qmd_path"

shared_paths_json="$(python3 - "$SHARED_CONTEXT_PATH" "$MEMORY_EXTRA_PATHS" "$AUTO_DISCOVER_EXTRA_PATHS" <<'PY'
from pathlib import Path
import json
import sys

shared_path = Path(sys.argv[1]).expanduser()
extra_csv = str(sys.argv[2]).strip()
auto_discover = str(sys.argv[3]).strip() == "1"

paths = [shared_path]
if extra_csv:
    for raw in extra_csv.split(","):
        val = raw.strip()
        if not val:
            continue
        paths.append(Path(val).expanduser())

if auto_discover:
    home = Path.home()
    candidates = [
        home / "Remedy AI" / "website-clinic" / "Remedy-com-pl-FE",
        home / "Remedy AI" / "pixel-remedy-plus",
        home / "Remedy AI" / "website-clinic",
    ]
    for candidate in candidates:
        if candidate.exists():
            paths.append(candidate)

normalized = []
seen = set()
for path in paths:
    text = str(path)
    if text in seen:
        continue
    seen.add(text)
    normalized.append(text)

print(json.dumps(normalized, ensure_ascii=False))
PY
)"

set_cfg "memory.backend" "qmd"
set_cfg "memory.citations" "auto"
set_cfg "memory.qmd.command" "$qmd_path"
set_cfg "memory.qmd.includeDefaultMemory" "true" "json"
set_cfg "memory.qmd.sessions.enabled" "true" "json"
set_cfg "memory.qmd.sessions.retentionDays" "14" "json"
set_cfg "memory.qmd.update.interval" "2m"
set_cfg "memory.qmd.update.debounceMs" "5000" "json"
set_cfg "memory.qmd.update.onBoot" "true" "json"
set_cfg "memory.qmd.update.embedInterval" "20m"
set_cfg "memory.qmd.limits.maxResults" "$MEMORY_MAX_RESULTS" "json"
set_cfg "memory.qmd.limits.maxSnippetChars" "$MEMORY_MAX_SNIPPET_CHARS" "json"
set_cfg "memory.qmd.limits.maxInjectedChars" "$MEMORY_MAX_INJECTED_CHARS" "json"
set_cfg "memory.qmd.limits.timeoutMs" "$MEMORY_TIMEOUT_MS" "json"
set_cfg "agents.defaults.memorySearch.experimental.sessionMemory" "true" "json"
set_cfg "agents.defaults.memorySearch.sources" "[\"memory\",\"sessions\"]" "json"
set_cfg "agents.defaults.memorySearch.extraPaths" "$shared_paths_json" "json"

echo
echo "QMD memory setup complete."
echo "Shared context path injected for all agents: $SHARED_CONTEXT_PATH"
echo "Memory limits: results=$MEMORY_MAX_RESULTS snippetChars=$MEMORY_MAX_SNIPPET_CHARS injectedChars=$MEMORY_MAX_INJECTED_CHARS timeoutMs=$MEMORY_TIMEOUT_MS"
echo "Restart the gateway to apply all memory backend changes."

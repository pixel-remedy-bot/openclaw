#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
REGISTRY="${CLAWHUB_REGISTRY:-https://clawhub.ai}"
SKILLS_DIR="${SKILLS_DIR:-$STATE_ROOT/skills}"
REPORT_DIR="${REPORT_DIR:-$STATE_ROOT/workspace/control-loop/skills}"
REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
LOCAL_SKILLS_DIR="${LOCAL_SKILLS_DIR:-$REPO_ROOT/skills}"

SKILLS=(
  "github"
  "coding-agent"
  "tmux"
  "session-logs"
  "model-usage"
  "healthcheck"
  "1password"
  "gog"
  "summarize"
  "mcporter"
  "self-improving-agent"
  "proactive-agent"
  "agent-browser"
  "ui-audit"
  "frontend-design"
  "test-runner"
  "debug-pro"
  "tavily-search"
  "web-search-plus"
  "exa-web-search-free"
)

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

run_clawhub() {
  clawhub --registry "$REGISTRY" --workdir "$STATE_ROOT" --no-input "$@"
}

run_clawhub_retry() {
  local attempt=1
  local max_attempts=6
  local delay_seconds=2
  local exit_code=0

  while true; do
    if run_clawhub "$@"; then
      return 0
    fi
    exit_code=$?
    if (( attempt >= max_attempts )); then
      return "$exit_code"
    fi
    echo "Command failed (attempt $attempt/$max_attempts). Retrying in ${delay_seconds}s..."
    sleep "$delay_seconds"
    attempt=$((attempt + 1))
    delay_seconds=$((delay_seconds * 2))
  done
}

skill_exists_in_registry() {
  local slug="$1"
  if clawhub --registry "$REGISTRY" --workdir "$STATE_ROOT" --no-input inspect "$slug" --json >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

install_from_local_skill() {
  local slug="$1"
  local src="$LOCAL_SKILLS_DIR/$slug"
  local dst="$SKILLS_DIR/$slug"
  if [[ ! -d "$src" ]]; then
    return 1
  fi
  python3 - "$src" "$dst" <<'PY'
import shutil
import sys
from pathlib import Path

src = Path(sys.argv[1]).expanduser()
dst = Path(sys.argv[2]).expanduser()
if dst.exists():
    shutil.rmtree(dst)
shutil.copytree(src, dst)
PY
  return 0
}

require_cmd clawhub
require_cmd awk

mkdir -p "$SKILLS_DIR"
mkdir -p "$REPORT_DIR"
sources_file="$(mktemp)"

echo "Installing Mission Control skillpack into: $SKILLS_DIR"
echo "Registry: $REGISTRY"
echo "Local skill fallback: $LOCAL_SKILLS_DIR"

for slug in "${SKILLS[@]}"; do
  echo
  echo "==> $slug"
  if ! skill_exists_in_registry "$slug"; then
    if install_from_local_skill "$slug"; then
      echo "Installed local fallback for $slug -> $SKILLS_DIR/$slug"
      echo "$slug	local" >>"$sources_file"
      continue
    fi
  fi

  if [[ -d "$SKILLS_DIR/$slug" ]]; then
    if ! run_clawhub_retry update "$slug"; then
      run_clawhub_retry install "$slug" --force
    fi
  else
    run_clawhub_retry install "$slug"
  fi
  echo "$slug	clawhub" >>"$sources_file"
done

list_output="$(run_clawhub_retry list || true)"
timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
report_file="$REPORT_DIR/SKILLPACK_LATEST.md"

{
  echo "# Mission Control Skillpack"
  echo
  echo "- Timestamp (UTC): $timestamp"
  echo "- Registry: $REGISTRY"
  echo "- Install root: $SKILLS_DIR"
  echo
  echo "## Installed Skills"
  for slug in "${SKILLS[@]}"; do
    version="$(printf '%s\n' "$list_output" | awk -v s="$slug" '$1 == s { print $2 }')"
    if [[ -z "$version" ]]; then
      version="unknown"
    fi
    source_kind="$(awk -v s="$slug" '$1 == s { print $2 }' "$sources_file" | tail -n1)"
    if [[ -z "$source_kind" ]]; then
      source_kind="unknown"
    fi
    echo "- $slug ($version, source=$source_kind)"
  done
  echo
  echo "## Enforcement Mapping"
  echo "- FE quality: frontend-design + ui-audit + agent-browser"
  echo "- BE quality: test-runner + debug-pro"
  echo "- Web research reliability: tavily-search -> web-search-plus -> exa-web-search-free"
  echo "- Continuous correction memory: self-improving-agent + proactive-agent"
  echo "- Dev delivery: github + coding-agent + tmux + session-logs"
  echo "- Ops & security: model-usage + healthcheck + 1password + gog + summarize + mcporter"
} >"$report_file"

rm -f "$sources_file"

echo
echo "Mission Control skillpack installed."
echo "Report: $report_file"

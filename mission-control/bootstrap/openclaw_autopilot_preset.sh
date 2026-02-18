#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_SCRIPT="$SCRIPT_DIR/openclaw_autopilot_state.sh"

usage() {
  cat <<'EOF'
Usage:
  openclaw_autopilot_preset.sh list
  openclaw_autopilot_preset.sh apply --preset try-hard|balanced|low-budget --task "<text>" [--stop GREEN|ACCEPTANCE_PASS]

Notes:
  - You can still override values later using openclaw_autopilot_state.sh enable ...
EOF
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd "$STATE_SCRIPT"

cmd="${1:-}"
if [[ -z "$cmd" ]]; then
  usage
  exit 2
fi
shift || true

if [[ "$cmd" == "list" ]]; then
  cat <<'EOF'
Available presets:

1) try-hard
   - max-rounds: 24
   - max-iter: 5
   - max-hours: 12
   - max-budget: 80
   - no-progress: 6
   - stop: GREEN
   - Use when delivery speed/completeness matters more than cost.

2) balanced
   - max-rounds: 10
   - max-iter: 3
   - max-hours: 8
   - max-budget: 20
   - no-progress: 3
   - stop: GREEN
   - Default tradeoff between quality, time, and cost.

3) low-budget
   - max-rounds: 6
   - max-iter: 2
   - max-hours: 6
   - max-budget: 8
   - no-progress: 2
   - stop: ACCEPTANCE_PASS
   - Cost-first mode with earlier stop criteria.
EOF
  exit 0
fi

if [[ "$cmd" != "apply" ]]; then
  usage
  exit 2
fi

preset=""
task=""
stop_override=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)
      preset="${2:-}"
      shift 2
      ;;
    --task)
      task="${2:-}"
      shift 2
      ;;
    --stop)
      stop_override="${2:-}"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

if [[ -z "$preset" || -z "$task" ]]; then
  echo "apply requires --preset and --task" >&2
  usage
  exit 2
fi

max_rounds=""
max_iter=""
max_hours=""
max_budget=""
no_progress=""
stop=""

case "$preset" in
  try-hard)
    max_rounds="24"
    max_iter="5"
    max_hours="12"
    max_budget="80"
    no_progress="6"
    stop="GREEN"
    ;;
  balanced)
    max_rounds="10"
    max_iter="3"
    max_hours="8"
    max_budget="20"
    no_progress="3"
    stop="GREEN"
    ;;
  low-budget)
    max_rounds="6"
    max_iter="2"
    max_hours="6"
    max_budget="8"
    no_progress="2"
    stop="ACCEPTANCE_PASS"
    ;;
  *)
    echo "Unsupported preset: $preset" >&2
    exit 2
    ;;
esac

if [[ -n "$stop_override" ]]; then
  stop="$stop_override"
fi

"$STATE_SCRIPT" enable \
  --task "$task" \
  --max-rounds "$max_rounds" \
  --max-iter "$max_iter" \
  --max-hours "$max_hours" \
  --max-budget "$max_budget" \
  --no-progress "$no_progress" \
  --stop "$stop"

echo
echo "Applied preset: $preset"
echo "task: $task"
echo "max-rounds=$max_rounds max-iter=$max_iter max-hours=$max_hours max-budget=$max_budget no-progress=$no_progress stop=$stop"

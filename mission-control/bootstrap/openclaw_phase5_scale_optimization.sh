#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$WORKSPACE_MAIN/control-loop/scale"
PROFILE="${PROFILE:-balanced}"

mkdir -p "$OUT_DIR"

"$SCRIPT_DIR/openclaw_phase5_cost_tune.sh"
"$SCRIPT_DIR/openclaw_phase5_throughput_tune.sh"
"$SCRIPT_DIR/openclaw_phase5_acceptance.sh"

latest="$OUT_DIR/SCALE_LATEST.md"
ts="$(date -u +"%Y-%m-%d %H:%M UTC")"

cat >"$latest" <<EOF
# Phase 5 Scale & Optimization Summary ($ts)

- profile: $PROFILE
- cost tuning: $OUT_DIR/COST_TUNING_LATEST.md
- throughput tuning: $OUT_DIR/THROUGHPUT_TUNING_LATEST.md
- final acceptance: $OUT_DIR/ACCEPTANCE_LATEST.md
- operational playbook: $OUT_DIR/PLAYBOOK_LATEST.md
EOF

echo "Scale summary: $latest"

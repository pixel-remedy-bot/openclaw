#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$WORKSPACE_MAIN/control-loop/hardening"

mkdir -p "$OUT_DIR"

"$SCRIPT_DIR/openclaw_phase4_chaos.sh"
"$SCRIPT_DIR/openclaw_phase4_policy_conformance.sh"
"$SCRIPT_DIR/openclaw_phase4_security_review.sh"

latest="$OUT_DIR/HARDENING_LATEST.md"
ts="$(date -u +"%Y-%m-%d %H:%M UTC")"

cat >"$latest" <<EOF
# Phase 4 Hardening Summary ($ts)

- chaos: $OUT_DIR/CHAOS_LATEST.md
- policy: $OUT_DIR/POLICY_CONFORMANCE_LATEST.md
- security: $OUT_DIR/SECURITY_REVIEW_LATEST.md

Use these reports as release gates for Mission Control phase 4.
EOF

echo "Hardening summary: $latest"

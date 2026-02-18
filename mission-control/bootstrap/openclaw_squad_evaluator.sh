#!/usr/bin/env bash
set -euo pipefail

OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
MC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROMPTS_DIR="$MC_ROOT/prompts"
POLICIES_DIR="$MC_ROOT/policies"
EVALUATOR_DIR="$MC_ROOT/evaluator"
ENABLE_DIALOG_DELIVERY="${ENABLE_DIALOG_DELIVERY:-1}"
DELIVERY_CHANNEL="${DELIVERY_CHANNEL:-telegram}"
DELIVERY_TO="${DELIVERY_TO:-}"

delivery_flags=()
resolved_delivery_to=""

if [[ ! -f "$COMMON_LIB" ]]; then
  echo "Missing common library: $COMMON_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$COMMON_LIB"

mc_require_cmd "$OPENCLAW_BIN"
mc_require_cmd python3

configure_delivery_flags() {
  mc_configure_delivery_flags "$STATE_ROOT" "$DELIVERY_CHANNEL" "$DELIVERY_TO" "$ENABLE_DIALOG_DELIVERY"
  resolved_delivery_to="$MC_RESOLVED_DELIVERY_TO"
  delivery_flags=("${MC_DELIVERY_FLAGS[@]}")
}
configure_delivery_flags

workspace="$STATE_ROOT/workspace-evaluator"
mkdir -p "$workspace/control-loop/evaluator"

if [[ "$(mc_agent_exists "$OPENCLAW_BIN" "evaluator")" != "yes" ]]; then
  "$OPENCLAW_BIN" agents add evaluator --workspace "$workspace" --non-interactive
fi

cp "$PROMPTS_DIR/evaluator.md" "$workspace/SOUL.md"
cp "$POLICIES_DIR/runtime_contract.md" "$workspace/RUNTIME_CONTRACT.md"
cp "$POLICIES_DIR/control_loop_policy.md" "$workspace/CONTROL_LOOP_POLICY.md"
cp "$POLICIES_DIR/evaluator_policy.md" "$workspace/EVALUATOR_POLICY.md"
cp "$EVALUATOR_DIR/scoring.schema.json" "$workspace/control-loop/evaluator/scoring.schema.json"

"$SCRIPT_DIR/openclaw_evaluator_report.sh"

mc_upsert_openclaw_cron_job \
  "$OPENCLAW_BIN" \
  "mc-evaluator-checkpoint" \
  "0,15,30,45 * * * *" \
  "evaluator" \
  "Read CONTROL_LOOP_POLICY.md and EVALUATOR_POLICY.md. Audit control-loop/LATEST.md, produce scorecard in control-loop/evaluator/LATEST.md, then report decision and next exact step in natural language, max 4 short lines, each prefixed with [evaluator]." \
  "${delivery_flags[@]}" \
  --thinking low >/dev/null

mc_upsert_openclaw_cron_job \
  "$OPENCLAW_BIN" \
  "mc-evaluator-daily-summary" \
  "5 8 * * *" \
  "evaluator" \
  "Prepare daily evaluator summary from control-loop/evaluator/*.md with trends, top failures, and 3 concrete remediation actions. Output natural language with [evaluator] prefix." \
  "${delivery_flags[@]}" \
  --thinking low >/dev/null

echo
echo "Evaluator setup complete."
echo "Workspace: $workspace"
echo "Run now (optional): $SCRIPT_DIR/openclaw_evaluator_report.sh"

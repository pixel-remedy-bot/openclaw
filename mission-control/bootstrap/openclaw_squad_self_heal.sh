#!/usr/bin/env bash
set -euo pipefail

OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
MC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
POLICIES_DIR="$MC_ROOT/policies"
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

configure_delivery_flags() {
  mc_configure_delivery_flags "$STATE_ROOT" "$DELIVERY_CHANNEL" "$DELIVERY_TO" "$ENABLE_DIALOG_DELIVERY"
  resolved_delivery_to="$MC_RESOLVED_DELIVERY_TO"
  delivery_flags=("${MC_DELIVERY_FLAGS[@]}")
}

mc_require_cmd "$OPENCLAW_BIN"
mc_require_cmd python3
configure_delivery_flags

mkdir -p "$STATE_ROOT/workspace"
mkdir -p "$STATE_ROOT/workspace-ops"
mkdir -p "$STATE_ROOT/workspace-evaluator"

cp "$POLICIES_DIR/self_heal_policy.md" "$STATE_ROOT/workspace/SELF_HEAL_POLICY.md"
cp "$POLICIES_DIR/self_heal_policy.md" "$STATE_ROOT/workspace-ops/SELF_HEAL_POLICY.md"
cp "$POLICIES_DIR/self_heal_policy.md" "$STATE_ROOT/workspace-evaluator/SELF_HEAL_POLICY.md"

"$SCRIPT_DIR/openclaw_control_loop_self_heal.sh"

mc_upsert_openclaw_cron_job \
  "$OPENCLAW_BIN" \
  "mc-self-heal-loop" \
  "7,22,37,52 * * * *" \
  "main" \
  "Read SELF_HEAL_POLICY.md. Run $SCRIPT_DIR/openclaw_control_loop_self_heal.sh using exec tools, then summarize decision, breached KPIs, and actions from control-loop/SELF_HEAL.md in natural language, max 4 short lines, each prefixed with [main]." \
  "${delivery_flags[@]}" \
  --thinking low >/dev/null

mc_upsert_openclaw_cron_job \
  "$OPENCLAW_BIN" \
  "mc-self-heal-daily" \
  "10 8 * * *" \
  "evaluator" \
  "Read control-loop/self-heal/*.md and evaluator/*.md. Publish daily top 3 regressions and 3 exact remediation actions in natural language, max 6 lines, each prefixed with [evaluator]." \
  "${delivery_flags[@]}" \
  --thinking low >/dev/null

echo
echo "Self-heal setup complete."
echo "Policy: $STATE_ROOT/workspace/SELF_HEAL_POLICY.md"
echo "Latest report: $STATE_ROOT/workspace/control-loop/SELF_HEAL.md"

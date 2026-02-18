#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
MC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
POLICY_SRC="$MC_ROOT/policies/autopilot_policy.md"
WORKSPACE_MAIN="$STATE_ROOT/workspace"
AUTOPILOT_POLICY_DST="$WORKSPACE_MAIN/AUTOPILOT_POLICY.md"
AUTOPILOT_EXPR="${AUTOPILOT_CRON:-*/5 * * * *}"
AUTOPILOT_TAG="# openclaw:mc-autopilot-native"
RUN_LOCK_DIR="${RUN_LOCK_DIR:-$STATE_ROOT/locks/openclaw_squad_autopilot.lock}"
CRONTAB_LOCK_FILE="${CRONTAB_LOCK_FILE:-$STATE_ROOT/locks/mc-crontab.lock}"
OPENCLAW_BIN_RESOLVED=""

if [[ ! -f "$COMMON_LIB" ]]; then
  echo "Missing common library: $COMMON_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$COMMON_LIB"

disable_model_autopilot_cron() {
  mc_disable_cron_by_name "$OPENCLAW_BIN" "mc-autopilot-loop"
}

upsert_native_autopilot_cron() {
  local log_path="$WORKSPACE_MAIN/control-loop/autopilot/cron.log"
  mkdir -p "$(dirname "$log_path")"

  local line
  line="$AUTOPILOT_EXPR STATE_ROOT=\"$STATE_ROOT\" WORKSPACE_MAIN=\"$WORKSPACE_MAIN\" OPENCLAW_BIN=\"$OPENCLAW_BIN_RESOLVED\" \"$SCRIPT_DIR/openclaw_autopilot_state.sh\" cycle --refresh-reports 1 >> \"$log_path\" 2>&1 $AUTOPILOT_TAG"

  mc_upsert_native_cron_line "$line" "$AUTOPILOT_TAG" "$CRONTAB_LOCK_FILE"

  echo "Upserted native autopilot cron ($AUTOPILOT_EXPR)."
}

mc_require_cmd "$OPENCLAW_BIN"
mc_require_cmd python3
mc_require_cmd crontab
mc_acquire_run_lock "$RUN_LOCK_DIR" "openclaw_squad_autopilot.sh"
OPENCLAW_BIN_RESOLVED="$(command -v "$OPENCLAW_BIN" 2>/dev/null || true)"
if [[ -z "$OPENCLAW_BIN_RESOLVED" ]]; then
  OPENCLAW_BIN_RESOLVED="$OPENCLAW_BIN"
fi

mkdir -p "$WORKSPACE_MAIN"
if [[ -f "$POLICY_SRC" ]]; then
  cp "$POLICY_SRC" "$AUTOPILOT_POLICY_DST"
fi

"$SCRIPT_DIR/openclaw_autopilot_state.sh" init >/dev/null
upsert_native_autopilot_cron
disable_model_autopilot_cron

echo
echo "Autopilot setup complete."
echo "Policy: $AUTOPILOT_POLICY_DST"
echo "State:  $WORKSPACE_MAIN/control-loop/autopilot/state.json"
echo "Cron:   native user crontab ($AUTOPILOT_EXPR)"
echo "Log:    $WORKSPACE_MAIN/control-loop/autopilot/cron.log"

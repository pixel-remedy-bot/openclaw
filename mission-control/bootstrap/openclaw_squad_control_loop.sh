#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
POLICIES_DIR="$MC_ROOT/policies"
CONTRACTS_DIR="$MC_ROOT/contracts"

copy_if_exists() {
  local src="$1"
  local dst="$2"
  if [[ -f "$src" ]]; then
    cp "$src" "$dst"
  fi
}

mkdir -p "$STATE_ROOT/workspace"
mkdir -p "$STATE_ROOT/workspace-ops"
mkdir -p "$STATE_ROOT/workspace-backend"
mkdir -p "$STATE_ROOT/workspace-frontend"
mkdir -p "$STATE_ROOT/workspace-evaluator"
mkdir -p "$STATE_ROOT/workspace/control-loop/reports"

copy_if_exists "$POLICIES_DIR/control_loop_policy.md" "$STATE_ROOT/workspace/CONTROL_LOOP_POLICY.md"
copy_if_exists "$POLICIES_DIR/control_loop_policy.md" "$STATE_ROOT/workspace-ops/CONTROL_LOOP_POLICY.md"
copy_if_exists "$POLICIES_DIR/self_heal_policy.md" "$STATE_ROOT/workspace/SELF_HEAL_POLICY.md"
copy_if_exists "$POLICIES_DIR/self_heal_policy.md" "$STATE_ROOT/workspace-ops/SELF_HEAL_POLICY.md"
copy_if_exists "$POLICIES_DIR/evaluator_policy.md" "$STATE_ROOT/workspace-evaluator/EVALUATOR_POLICY.md"

if [[ -d "$CONTRACTS_DIR" ]]; then
  mkdir -p "$STATE_ROOT/workspace-backend/contracts"
  mkdir -p "$STATE_ROOT/workspace-frontend/contracts"
  cp "$CONTRACTS_DIR"/*.md "$STATE_ROOT/workspace-backend/contracts/" 2>/dev/null || true
  cp "$CONTRACTS_DIR"/*.md "$STATE_ROOT/workspace-frontend/contracts/" 2>/dev/null || true
fi

"$SCRIPT_DIR/openclaw_control_loop_report.sh"
if [[ -f "$SCRIPT_DIR/openclaw_policy_ranking.sh" ]]; then
  bash "$SCRIPT_DIR/openclaw_policy_ranking.sh"
fi
if [[ -f "$SCRIPT_DIR/openclaw_conflict_arbiter.sh" ]]; then
  bash "$SCRIPT_DIR/openclaw_conflict_arbiter.sh"
fi
if [[ -f "$SCRIPT_DIR/openclaw_kpi_dashboard.sh" ]]; then
  bash "$SCRIPT_DIR/openclaw_kpi_dashboard.sh"
fi

echo
echo "Control-loop setup complete."
echo "Policies installed in main + ops workspaces."
echo "Contract templates installed in backend + frontend workspaces."
echo "Latest report: $STATE_ROOT/workspace/control-loop/LATEST.md"
echo "Latest KPI dashboard: $STATE_ROOT/workspace/control-loop/dashboard/LATEST.md"
echo "Self-heal policy: $STATE_ROOT/workspace/SELF_HEAL_POLICY.md"
echo
echo "Optional watchdog run:"
echo "  AUTO_WAKE=1 $SCRIPT_DIR/openclaw_control_loop_watchdog.sh"
echo "Optional self-heal run:"
echo "  $SCRIPT_DIR/openclaw_control_loop_self_heal.sh"

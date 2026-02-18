#!/usr/bin/env bash
set -euo pipefail

OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
TOOLS_EXEC_DIR="${TOOLS_EXEC_DIR:-$STATE_ROOT/workspace/tools}"
RUN_LOCK_DIR="${RUN_LOCK_DIR:-$STATE_ROOT/locks/openclaw_squad_crons.lock}"
CRONTAB_LOCK_FILE="${CRONTAB_LOCK_FILE:-$STATE_ROOT/locks/mc-crontab.lock}"
HEARTBEAT_MODEL="${HEARTBEAT_MODEL:-google/gemini-2.0-flash}"
A2A_TRACE_MODE="${A2A_TRACE_MODE:-digest}"
A2A_TRACE_STYLE="${A2A_TRACE_STYLE:-dialog}"
A2A_TRACE_TURNS="${A2A_TRACE_TURNS:-2}"
MAIN_HEARTBEAT_CRON="${MAIN_HEARTBEAT_CRON:-*/5 * * * *}"
BACKEND_HEARTBEAT_CRON="${BACKEND_HEARTBEAT_CRON:-1,16,31,46 * * * *}"
FRONTEND_HEARTBEAT_CRON="${FRONTEND_HEARTBEAT_CRON:-3,18,33,48 * * * *}"
OPS_HEARTBEAT_CRON="${OPS_HEARTBEAT_CRON:-10,40 * * * *}"
RESEARCH_HEARTBEAT_CRON="${RESEARCH_HEARTBEAT_CRON:-12,42 * * * *}"
CONTENT_HEARTBEAT_CRON="${CONTENT_HEARTBEAT_CRON:-14,44 * * * *}"
CONTEXT_SYNC_CRON="${CONTEXT_SYNC_CRON:-9,39 * * * *}"
FEEDBACK_COMPOUND_CRON="${FEEDBACK_COMPOUND_CRON:-20 23 * * *}"
POLICY_RANK_CRON="${POLICY_RANK_CRON:-13,43 * * * *}"
CONFLICT_SCAN_CRON="${CONFLICT_SCAN_CRON:-17,47 * * * *}"
KPI_DASHBOARD_CRON="${KPI_DASHBOARD_CRON:-11,26,41,56 * * * *}"
EVALUATOR_HEARTBEAT_CRON="${EVALUATOR_HEARTBEAT_CRON:-0,15,30,45 * * * *}"
ARBITER_HEARTBEAT_CRON="${ARBITER_HEARTBEAT_CRON:-5,20,35,50 * * * *}"
SELF_HEAL_LOOP_CRON="${SELF_HEAL_LOOP_CRON:-7,22,37,52 * * * *}"
NATIVE_MAINTENANCE_CRONS="${NATIVE_MAINTENANCE_CRONS:-1}"
QUALITY_GATE_THREE_PASS="${QUALITY_GATE_THREE_PASS:-1}"
ENABLE_DIALOG_DELIVERY="${ENABLE_DIALOG_DELIVERY:-1}"
DELIVERY_PROFILE="${DELIVERY_PROFILE:-quiet}"
DELIVERY_CHANNEL="${DELIVERY_CHANNEL:-telegram}"
DELIVERY_TO="${DELIVERY_TO:-}"
NATIVE_CRON_TAG_PREFIX="# openclaw:mc-native"

all_delivery_flags=()
main_delivery_flags=()
background_delivery_flags=()
resolved_delivery_to=""
OPENCLAW_BIN_RESOLVED=""
CRON_CACHE_JSON=""

if [[ ! -f "$COMMON_LIB" ]]; then
  echo "Missing common library: $COMMON_LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$COMMON_LIB"

disable_cron_by_name() {
  local target="$1"
  mc_disable_cron_by_name_cached "$OPENCLAW_BIN" "$target" "CRON_CACHE_JSON"
}

ensure_agent_exists() {
  local agent_id="$1"
  local workspace="$2"
  mc_ensure_agent_exists "$OPENCLAW_BIN" "$agent_id" "$workspace"
}

configure_delivery_flags() {
  mc_configure_delivery_flags "$STATE_ROOT" "$DELIVERY_CHANNEL" "$DELIVERY_TO" "$ENABLE_DIALOG_DELIVERY"
  resolved_delivery_to="$MC_RESOLVED_DELIVERY_TO"
  all_delivery_flags=("${MC_DELIVERY_FLAGS[@]}")
}

configure_job_delivery_flags() {
  case "$DELIVERY_PROFILE" in
    all)
      main_delivery_flags=("${all_delivery_flags[@]}")
      background_delivery_flags=("${all_delivery_flags[@]}")
      ;;
    focused)
      main_delivery_flags=("${all_delivery_flags[@]}")
      background_delivery_flags=(--no-deliver --best-effort-deliver)
      ;;
    quiet)
      main_delivery_flags=(--no-deliver --best-effort-deliver)
      background_delivery_flags=(--no-deliver --best-effort-deliver)
      ;;
    silent)
      main_delivery_flags=(--no-deliver --best-effort-deliver)
      background_delivery_flags=(--no-deliver --best-effort-deliver)
      ;;
    *)
      echo "Unsupported DELIVERY_PROFILE: $DELIVERY_PROFILE (use: focused|all|quiet|silent)" >&2
      exit 1
      ;;
  esac
}

enforce_a2a_trace_settings() {
  mc_set_config_if_changed "$OPENCLAW_BIN" env.OPENCLAW_A2A_TRACE_MODE "$A2A_TRACE_MODE"
  mc_set_config_if_changed "$OPENCLAW_BIN" env.OPENCLAW_A2A_TRACE_STYLE "$A2A_TRACE_STYLE"
  mc_set_config_if_changed "$OPENCLAW_BIN" env.OPENCLAW_A2A_TRACE_TURNS "$A2A_TRACE_TURNS"
  mc_set_config_if_changed "$OPENCLAW_BIN" env.OPENCLAW_MISSION_CONTROL_REHYDRATE "1"
}

install_runtime_tools() {
  mkdir -p "$TOOLS_EXEC_DIR"
  cp "$SCRIPT_DIR/openclaw_shared_context_sync.sh" "$TOOLS_EXEC_DIR/openclaw_shared_context_sync.sh"
  cp "$SCRIPT_DIR/openclaw_feedback_compound.sh" "$TOOLS_EXEC_DIR/openclaw_feedback_compound.sh"
  cp "$SCRIPT_DIR/openclaw_control_loop_self_heal.sh" "$TOOLS_EXEC_DIR/openclaw_control_loop_self_heal.sh"
  cp "$SCRIPT_DIR/openclaw_control_loop_report.sh" "$TOOLS_EXEC_DIR/openclaw_control_loop_report.sh"
  cp "$SCRIPT_DIR/openclaw_evaluator_report.sh" "$TOOLS_EXEC_DIR/openclaw_evaluator_report.sh"
  cp "$SCRIPT_DIR/openclaw_control_loop_watchdog.sh" "$TOOLS_EXEC_DIR/openclaw_control_loop_watchdog.sh"
  cp "$SCRIPT_DIR/openclaw_policy_ranking.sh" "$TOOLS_EXEC_DIR/openclaw_policy_ranking.sh"
  cp "$SCRIPT_DIR/openclaw_conflict_arbiter.sh" "$TOOLS_EXEC_DIR/openclaw_conflict_arbiter.sh"
  cp "$SCRIPT_DIR/openclaw_kpi_dashboard.sh" "$TOOLS_EXEC_DIR/openclaw_kpi_dashboard.sh"
  chmod +x \
    "$TOOLS_EXEC_DIR/openclaw_shared_context_sync.sh" \
    "$TOOLS_EXEC_DIR/openclaw_feedback_compound.sh" \
    "$TOOLS_EXEC_DIR/openclaw_control_loop_self_heal.sh" \
    "$TOOLS_EXEC_DIR/openclaw_control_loop_report.sh" \
    "$TOOLS_EXEC_DIR/openclaw_evaluator_report.sh" \
    "$TOOLS_EXEC_DIR/openclaw_control_loop_watchdog.sh" \
    "$TOOLS_EXEC_DIR/openclaw_policy_ranking.sh" \
    "$TOOLS_EXEC_DIR/openclaw_conflict_arbiter.sh" \
    "$TOOLS_EXEC_DIR/openclaw_kpi_dashboard.sh"
}

upsert_heartbeat_job() {
  local name="$1"
  local cron_expr="$2"
  local agent_id="$3"
  local message="$4"
  local delivery_scope="${5:-background}"
  local -a job_delivery_flags

  case "$delivery_scope" in
    main)
      job_delivery_flags=("${main_delivery_flags[@]}")
      ;;
    background)
      job_delivery_flags=("${background_delivery_flags[@]}")
      ;;
    silent)
      job_delivery_flags=(--no-deliver --best-effort-deliver)
      ;;
    *)
      echo "Unsupported delivery scope '$delivery_scope' for cron '$name'" >&2
      exit 1
      ;;
  esac

  MC_CRON_CACHE_VAR="CRON_CACHE_JSON" mc_upsert_openclaw_cron_job \
    "$OPENCLAW_BIN" \
    "$name" \
    "$cron_expr" \
    "$agent_id" \
    "$message" \
    --model "$HEARTBEAT_MODEL" \
    "${job_delivery_flags[@]}" \
    --thinking low >/dev/null
}

upsert_native_maintenance_crons() {
  local log_dir="$WORKSPACE_MAIN/control-loop/native-cron"
  mkdir -p "$log_dir"

  local context_tag="${NATIVE_CRON_TAG_PREFIX}-context-sync"
  local feedback_tag="${NATIVE_CRON_TAG_PREFIX}-feedback-compound"
  local policy_rank_tag="${NATIVE_CRON_TAG_PREFIX}-policy-rank"
  local conflict_scan_tag="${NATIVE_CRON_TAG_PREFIX}-conflict-scan"
  local kpi_dashboard_tag="${NATIVE_CRON_TAG_PREFIX}-kpi-dashboard"
  local self_heal_tag="${NATIVE_CRON_TAG_PREFIX}-self-heal"

  local context_line="$CONTEXT_SYNC_CRON STATE_ROOT=\"$STATE_ROOT\" MAIN_WORKSPACE=\"$WORKSPACE_MAIN\" SHARED_DIR=\"$WORKSPACE_MAIN/shared\" \"$TOOLS_EXEC_DIR/openclaw_shared_context_sync.sh\" >> \"$log_dir/context-sync.log\" 2>&1 $context_tag"
  local feedback_line="$FEEDBACK_COMPOUND_CRON STATE_ROOT=\"$STATE_ROOT\" MAIN_WORKSPACE=\"$WORKSPACE_MAIN\" SHARED_DIR=\"$WORKSPACE_MAIN/shared\" FEEDBACK_FILE=\"$WORKSPACE_MAIN/shared/FEEDBACK_LOG.md\" \"$TOOLS_EXEC_DIR/openclaw_feedback_compound.sh\" >> \"$log_dir/feedback-compound.log\" 2>&1 $feedback_tag"
  local policy_rank_line="$POLICY_RANK_CRON STATE_ROOT=\"$STATE_ROOT\" MAIN_WORKSPACE=\"$WORKSPACE_MAIN\" SHARED_DIR=\"$WORKSPACE_MAIN/shared\" \"$TOOLS_EXEC_DIR/openclaw_policy_ranking.sh\" >> \"$log_dir/policy-rank.log\" 2>&1 $policy_rank_tag"
  local conflict_scan_line="$CONFLICT_SCAN_CRON STATE_ROOT=\"$STATE_ROOT\" MAIN_WORKSPACE=\"$WORKSPACE_MAIN\" SHARED_DIR=\"$WORKSPACE_MAIN/shared\" \"$TOOLS_EXEC_DIR/openclaw_conflict_arbiter.sh\" >> \"$log_dir/conflict-scan.log\" 2>&1 $conflict_scan_tag"
  local kpi_dashboard_line="$KPI_DASHBOARD_CRON STATE_ROOT=\"$STATE_ROOT\" WORKSPACE_MAIN=\"$WORKSPACE_MAIN\" SHARED_DIR=\"$WORKSPACE_MAIN/shared\" \"$TOOLS_EXEC_DIR/openclaw_kpi_dashboard.sh\" >> \"$log_dir/kpi-dashboard.log\" 2>&1 $kpi_dashboard_tag"
  local self_heal_line="$SELF_HEAL_LOOP_CRON STATE_ROOT=\"$STATE_ROOT\" WORKSPACE_MAIN=\"$WORKSPACE_MAIN\" OPENCLAW_BIN=\"$OPENCLAW_BIN_RESOLVED\" \"$TOOLS_EXEC_DIR/openclaw_control_loop_self_heal.sh\" >> \"$log_dir/self-heal.log\" 2>&1 $self_heal_tag"

  mc_upsert_native_cron_line "$context_line" "$context_tag" "$CRONTAB_LOCK_FILE"
  mc_upsert_native_cron_line "$feedback_line" "$feedback_tag" "$CRONTAB_LOCK_FILE"
  mc_upsert_native_cron_line "$policy_rank_line" "$policy_rank_tag" "$CRONTAB_LOCK_FILE"
  mc_upsert_native_cron_line "$conflict_scan_line" "$conflict_scan_tag" "$CRONTAB_LOCK_FILE"
  mc_upsert_native_cron_line "$kpi_dashboard_line" "$kpi_dashboard_tag" "$CRONTAB_LOCK_FILE"
  mc_upsert_native_cron_line "$self_heal_line" "$self_heal_tag" "$CRONTAB_LOCK_FILE"

  echo "Upserted native maintenance crons (context-sync, feedback-compound, policy-rank, conflict-scan, kpi-dashboard, self-heal)."
}

mc_require_cmd "$OPENCLAW_BIN"
mc_require_cmd python3
mc_acquire_run_lock "$RUN_LOCK_DIR" "openclaw_squad_crons.sh"
OPENCLAW_BIN_RESOLVED="$(command -v "$OPENCLAW_BIN" 2>/dev/null || true)"
if [[ -z "$OPENCLAW_BIN_RESOLVED" ]]; then
  OPENCLAW_BIN_RESOLVED="$OPENCLAW_BIN"
fi
if [[ "$NATIVE_MAINTENANCE_CRONS" == "1" ]]; then
  mc_require_cmd crontab
fi
mc_refresh_cron_cache "$OPENCLAW_BIN" "CRON_CACHE_JSON"
enforce_a2a_trace_settings
configure_delivery_flags
configure_job_delivery_flags
install_runtime_tools
ensure_agent_exists "evaluator" "$STATE_ROOT/workspace-evaluator"
ensure_agent_exists "arbiter" "$STATE_ROOT/workspace-arbiter"

plain_text_guard="Respond with final answer only in plain text. No preface, no markdown fences, no JSON blocks."
quality_gate_clause=""
if [[ "$QUALITY_GATE_THREE_PASS" == "1" ]]; then
  quality_gate_clause="Mandatory 3-pass quality gate: internally do PASS 1 (draft), PASS 2 (self-critique with at least 2 concrete flaws/risks or explicit 'none'), PASS 3 (refined final). Return only PASS 3."
fi
heartbeat_guard="Heartbeat mode is check-only. Never edit files, never implement code, never run migrations, never run destructive commands."

supervisor_msg="Read SOUL.md + RUNTIME_CONTRACT.md + CONTROL_LOOP_POLICY.md + WORKING.md + shared/PRIORITIES.md + shared/CROSS_SIGNALS.json. Run consultation for every non-trivial route. For verification-only or trivial UI hotfix requests, skip research/stage gates and enforce local-first evidence checks. If operator asks for team opinions/status/discussion, trigger rapid multi-lane consult first and do not answer solo. Report only verified current facts from artifacts touched in this run. Never claim provider/key/quota failures without exact evidence. Never auto-switch model/provider. For active delegated tasks, send proactive progress updates without waiting for operator prompts and send immediate completion update when finished. $heartbeat_guard If no actionable work, return exactly HEARTBEAT_OK (single token, no prefix, no extra text). If there is work, send max 4 short lines, natural language, every line prefixed with [main]. $quality_gate_clause $plain_text_guard"
backend_msg="Read HEARTBEAT.md + RUNTIME_CONTRACT.md + CHECKPOINT_POLICY.md + WORKING.md + shared/PRIORITIES.md + shared/MISTAKES.json. Continue only active work summary. Report only verified current facts and never auto-switch model/provider. $heartbeat_guard If no active task, reply HEARTBEAT_OK. Otherwise send max 4 short lines in natural language, each prefixed with [backend], covering: position, key risk, suggestion to another lane, next step. $quality_gate_clause $plain_text_guard"
frontend_msg="Read HEARTBEAT.md + RUNTIME_CONTRACT.md + CHECKPOINT_POLICY.md + WORKING.md + shared/PRIORITIES.md + shared/MISTAKES.json. Continue only active work summary. Report only verified current facts and never auto-switch model/provider. $heartbeat_guard If no active task, reply HEARTBEAT_OK. Otherwise send max 4 short lines in natural language, each prefixed with [frontend], covering: position, UX/accessibility risk, suggestion to another lane, next step. $quality_gate_clause $plain_text_guard"
ops_msg="Read HEARTBEAT.md + CONTROL_LOOP_POLICY.md + WORKING.md + shared/TEAM_SYNC.md + shared/CROSS_SIGNALS.json. Report only verified current ops state and never auto-switch model/provider. $heartbeat_guard If no active ops task, reply HEARTBEAT_OK. Otherwise report max 4 short lines in natural language, each prefixed with [ops], covering: current state, risk, suggestion to another lane, next step. $quality_gate_clause $plain_text_guard"
research_msg="Read HEARTBEAT.md + WORKING.md + shared/PRIORITIES.md + shared/CROSS_SIGNALS.json. Surface only high-signal evidence for active priorities. Report only verified current facts and never auto-switch model/provider. $heartbeat_guard If nothing actionable, reply HEARTBEAT_OK. Otherwise max 4 short lines, each prefixed with [research-seo], covering: evidence signal, uncertainty, suggestion to another lane, next step. $quality_gate_clause $plain_text_guard"
content_msg="Read HEARTBEAT.md + WORKING.md + shared/PRIORITIES.md + shared/MISTAKES.json. Produce only actionable draft progress summary. Report only verified current facts and never auto-switch model/provider. $heartbeat_guard If nothing actionable, reply HEARTBEAT_OK. Otherwise max 4 short lines, each prefixed with [content], covering: messaging angle, risk, suggestion to another lane, next step. $quality_gate_clause $plain_text_guard"
context_sync_msg="Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_shared_context_sync.sh\". Report only completed result (never future intent). If command fails, report exact error. Then summarize stale lanes and amplified signals in natural language, max 4 short lines, each prefixed with [ops]. $plain_text_guard"
feedback_compound_msg="Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_feedback_compound.sh\". Report only completed result (never future intent). If command fails, report exact error. Then report top anti-patterns in natural language, max 4 short lines, each prefixed with [evaluator]. $plain_text_guard"
policy_rank_msg="Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_policy_ranking.sh\". Report only completed result (never future intent). If command fails, report exact error. Then summarize top 3 promote/demote policies in natural language, max 4 short lines, each prefixed with [evaluator]. $plain_text_guard"
conflict_scan_msg="Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_conflict_arbiter.sh\". Report only completed result (never future intent). If command fails, report exact error. Then summarize open conflicts and owners in natural language, max 4 short lines, each prefixed with [ops]. $plain_text_guard"
kpi_dashboard_msg="Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_kpi_dashboard.sh\". Report only completed result (never future intent). If command fails, report exact error. Then summarize KPI regressions (if any) in natural language, max 4 short lines, each prefixed with [ops]. $plain_text_guard"
evaluator_msg="Read CONTROL_LOOP_POLICY.md + EVALUATOR_POLICY.md + control-loop/LATEST.md. Produce evaluator decision summary with verified current evidence only, max 4 short lines, each prefixed with [evaluator], covering: confidence, gating risk, suggestion to another lane, next step, or HEARTBEAT_OK if no new signal. $quality_gate_clause $plain_text_guard"
arbiter_msg="Read shared/CONFLICT_ARBITER.md + shared/ARBITER_DECISIONS.md + shared/POLICY_RANKING.md + control-loop/dashboard/LATEST.md + WORKING.md. Resolve any unresolved cross-lane conflict and emit one arbitration decision with owner + deadline + acceptance criteria. If no conflict, reply HEARTBEAT_OK. Max 4 short lines, each prefixed with [arbiter]. $quality_gate_clause $plain_text_guard"
self_heal_msg="Read SELF_HEAL_POLICY.md. Run shell command: bash \"$TOOLS_EXEC_DIR/openclaw_control_loop_self_heal.sh\". Report only completed result (never future intent). If command fails, report exact error. Then report decision and blockers in natural language, max 4 short lines, each prefixed with [main]. $plain_text_guard"

# Teamwork cadence:
# - main: control-plane heartbeat
# - backend/frontend: status-only implementation heartbeats
# - ops/research/content: periodic specialist heartbeats
# - sync/compound jobs: shared memory compounding loop
upsert_heartbeat_job "mc-main-heartbeat" "$MAIN_HEARTBEAT_CRON" "main" "$supervisor_msg" "silent"
upsert_heartbeat_job "mc-backend-heartbeat" "$BACKEND_HEARTBEAT_CRON" "backend" "$backend_msg" "silent"
upsert_heartbeat_job "mc-frontend-heartbeat" "$FRONTEND_HEARTBEAT_CRON" "frontend" "$frontend_msg" "silent"
upsert_heartbeat_job "mc-ops-heartbeat" "$OPS_HEARTBEAT_CRON" "ops" "$ops_msg" "silent"
upsert_heartbeat_job "mc-research-seo-heartbeat" "$RESEARCH_HEARTBEAT_CRON" "research-seo" "$research_msg" "silent"
upsert_heartbeat_job "mc-content-heartbeat" "$CONTENT_HEARTBEAT_CRON" "content" "$content_msg" "silent"
upsert_heartbeat_job "mc-evaluator-checkpoint" "$EVALUATOR_HEARTBEAT_CRON" "evaluator" "$evaluator_msg" "silent"
upsert_heartbeat_job "mc-conflict-arbiter" "$ARBITER_HEARTBEAT_CRON" "arbiter" "$arbiter_msg" "silent"

# Disable stale daily jobs from older control-loop flows to avoid duplicated,
# contradictory recommendations.
disable_cron_by_name "mc-evaluator-daily-summary"
disable_cron_by_name "mc-self-heal-daily"

if [[ "$NATIVE_MAINTENANCE_CRONS" == "1" ]]; then
  disable_cron_by_name "mc-context-sync"
  disable_cron_by_name "mc-feedback-compound"
  disable_cron_by_name "mc-policy-rank"
  disable_cron_by_name "mc-conflict-scan"
  disable_cron_by_name "mc-kpi-dashboard"
  disable_cron_by_name "mc-self-heal-loop"
  upsert_native_maintenance_crons
else
  upsert_heartbeat_job "mc-context-sync" "$CONTEXT_SYNC_CRON" "main" "$context_sync_msg" "silent"
  upsert_heartbeat_job "mc-feedback-compound" "$FEEDBACK_COMPOUND_CRON" "main" "$feedback_compound_msg" "silent"
  upsert_heartbeat_job "mc-policy-rank" "$POLICY_RANK_CRON" "main" "$policy_rank_msg" "silent"
  upsert_heartbeat_job "mc-conflict-scan" "$CONFLICT_SCAN_CRON" "main" "$conflict_scan_msg" "silent"
  upsert_heartbeat_job "mc-kpi-dashboard" "$KPI_DASHBOARD_CRON" "main" "$kpi_dashboard_msg" "silent"
  upsert_heartbeat_job "mc-self-heal-loop" "$SELF_HEAL_LOOP_CRON" "main" "$self_heal_msg" "silent"
fi

echo
echo "Cron setup complete (Teamwork cadence)."
echo "Heartbeat model: $HEARTBEAT_MODEL"
echo "Delivery profile: $DELIVERY_PROFILE"
echo "A2A trace mode: $A2A_TRACE_MODE (style=$A2A_TRACE_STYLE, turns=$A2A_TRACE_TURNS)"
if [[ "${main_delivery_flags[*]}" == *"--announce"* ]]; then
  echo "Main delivery: announce -> $DELIVERY_CHANNEL:$resolved_delivery_to"
else
  echo "Main delivery: internal only (--no-deliver)"
fi
if [[ "${background_delivery_flags[*]}" == *"--announce"* ]]; then
  echo "Background delivery: announce -> $DELIVERY_CHANNEL:$resolved_delivery_to"
else
  echo "Background delivery: internal only (--no-deliver)"
fi
echo "Main cron: $MAIN_HEARTBEAT_CRON"
echo "Backend cron: $BACKEND_HEARTBEAT_CRON"
echo "Frontend cron: $FRONTEND_HEARTBEAT_CRON"
echo "Ops cron: $OPS_HEARTBEAT_CRON"
echo "Research cron: $RESEARCH_HEARTBEAT_CRON"
echo "Content cron: $CONTENT_HEARTBEAT_CRON"
echo "Context sync cron: $CONTEXT_SYNC_CRON"
echo "Feedback compound cron: $FEEDBACK_COMPOUND_CRON"
echo "Policy rank cron: $POLICY_RANK_CRON"
echo "Conflict scan cron: $CONFLICT_SCAN_CRON"
echo "KPI dashboard cron: $KPI_DASHBOARD_CRON"
echo "Evaluator cron: $EVALUATOR_HEARTBEAT_CRON"
echo "Arbiter cron: $ARBITER_HEARTBEAT_CRON"
echo "Self-heal cron: $SELF_HEAL_LOOP_CRON"
if [[ "$NATIVE_MAINTENANCE_CRONS" == "1" ]]; then
  echo "Maintenance execution: native user crontab ($NATIVE_CRON_TAG_PREFIX-*)"
  echo "Maintenance logs: $WORKSPACE_MAIN/control-loop/native-cron"
else
  echo "Maintenance execution: model crons (openclaw cron)"
fi

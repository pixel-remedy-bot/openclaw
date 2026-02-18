#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
WINDOW_MINUTES="${WINDOW_MINUTES:-60}"
STALL_MINUTES="${STALL_MINUTES:-15}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$WORKSPACE_MAIN/control-loop/reports"

python3 - "$STATE_ROOT" "$WORKSPACE_MAIN" "$WINDOW_MINUTES" "$STALL_MINUTES" <<'PY'
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, Optional

state_root = Path(sys.argv[1]).expanduser()
workspace_main = Path(sys.argv[2]).expanduser()
window_minutes = max(1, int(sys.argv[3]))
stall_minutes = max(1, int(sys.argv[4]))

agents = ["main", "ops", "backend", "frontend", "research-seo", "content", "evaluator", "arbiter"]
worker_agents = {"ops", "backend", "frontend", "research-seo", "content", "evaluator", "arbiter"}
now_ms = int(datetime.now(tz=timezone.utc).timestamp() * 1000)
window_ms = window_minutes * 60_000
window_start_ms = now_ms - window_ms
active_window_ms = 15 * 60_000
stall_seconds = stall_minutes * 60
active_declared_max_seconds = 6 * 3600


def read_jsonl(path: Path) -> Iterable[Dict[str, Any]]:
    if not path.exists():
        return []
    rows = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            raw = line.strip()
            if not raw:
                continue
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            if isinstance(obj, dict):
                rows.append(obj)
    except Exception:
        return []
    return rows


def parse_ts_ms(value: Any) -> Optional[int]:
    if isinstance(value, (int, float)):
        return int(value)
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    try:
        return int(datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp() * 1000)
    except Exception:
        return None


def in_window(ts_ms: Optional[int]) -> bool:
    return isinstance(ts_ms, int) and ts_ms >= window_start_ms


def parse_policy_code(reason: str, metadata: Dict[str, Any]) -> Optional[str]:
    code = str(metadata.get("repoContextCode", "")).strip().upper()
    if code:
        return code
    m = re.match(r"^\s*([A-Z_]+)\s*:", reason or "")
    if m:
        return m.group(1).strip().upper()
    return None


def parse_agent_id_from_session_key(session_key: str) -> Optional[str]:
    text = (session_key or "").strip().lower()
    if not text.startswith("agent:"):
        return None
    parts = [p for p in text.split(":") if p]
    if len(parts) < 3:
        return None
    return parts[1]


def read_text(path: Path) -> str:
    if not path.exists():
        return ""
    try:
        return path.read_text(encoding="utf-8")
    except Exception:
        return ""


def working_has_active_task(path: Path) -> bool:
    text_raw = read_text(path)
    text = text_raw.strip().lower()
    if not text:
        return False
    idle_markers = [
        "no active task",
        "nothing actionable",
        "heartbeat_ok",
        "in_progress: none",
        "in_progress: n/a",
        "next_exact_step: none",
        "next step: none",
        "idle",
    ]
    if any(marker in text for marker in idle_markers):
        return False
    if text.count("tbd") >= 2:
        return False

    explicit_state_markers = [
        "state: retrying",
        "state: blocked",
        "state: escalate",
    ]
    if any(marker in text for marker in explicit_state_markers):
        return True

    neutral_values = {"", "none", "n/a", "tbd", "no active task", "nothing actionable"}
    lines = text_raw.splitlines()
    section = ""
    section_values: Dict[str, list[str]] = {}
    for raw in lines:
        line = raw.strip()
        if line.lower().startswith("## "):
            section = line[3:].strip().lower()
            section_values.setdefault(section, [])
            continue
        if not section:
            continue
        if line.startswith("- "):
            section_values.setdefault(section, []).append(line[2:].strip().lower())

    for key in ["in progress", "current task", "current objective", "next exact step", "next step"]:
        for value in section_values.get(key, []):
            if value not in neutral_values:
                return True

    return False


def parse_pass_fail(markdown: str, label: str) -> Optional[str]:
    if not markdown.strip():
        return None
    # Only accept explicit terminal values ("pass" or "fail"), not templates like "pass | fail".
    expr = rf"(?im)^\s*-\s*{re.escape(label)}\s*:\s*(pass|fail)\s*(?:#.*)?$"
    m = re.search(expr, markdown)
    if not m:
        return None
    return m.group(1).strip().lower()


def parse_screenshot_capture_decision(markdown: str) -> Optional[str]:
    if not markdown.strip():
        return None
    m = re.search(
        r"(?im)^\s*-\s*`?Screenshot capture decision`?\s*:\s*(granted|declined|pending)\s*$",
        markdown,
    )
    if not m:
        return None
    return m.group(1).strip().lower()


run_policy_events = list(read_jsonl(state_root / "logs" / "run-policy" / "events.jsonl"))
agent_events = list(read_jsonl(state_root / "logs" / "agent-events.jsonl"))
a2a_events = list(read_jsonl(state_root / "logs" / "a2a-trace.jsonl"))
ui_proof_events = list(read_jsonl(state_root / "logs" / "ui-proof-events.jsonl"))

policy_counts = {
    "routing_blocked_count": 0,
    "research_gate_blocked_count": 0,
    "repo_context_blocked_count": 0,
    "repo_origin_mismatch_count": 0,
    "repo_branch_drift_count": 0,
    "build_loop_blocked_count": 0,
    "repo_selection_required_count": 0,
}
policy_decision_counts = {"allow": 0, "deny": 0, "require_approval": 0}

delegated_total = 0
delegated_ok = 0
approval_required = 0
delegated_mode_declared = 0
delegated_verification_only = 0
delegated_verification_with_repo = 0
delegated_verification_with_acceptance = 0
delegated_verification_with_evidence_refs = 0
delegated_targets_recent: set[str] = set()

for evt in run_policy_events:
    ts_ms = parse_ts_ms(evt.get("evaluatedAtMs")) or parse_ts_ms(evt.get("evaluatedAtUtc"))
    if not in_window(ts_ms):
        continue
    decision = str(evt.get("decision", "")).strip().lower()
    if decision in policy_decision_counts:
        policy_decision_counts[decision] += 1
    subject = str(evt.get("subject", "")).strip()
    target_agent_id = str(evt.get("targetAgentId", "")).strip().lower()
    metadata = evt.get("metadata")
    metadata_obj = metadata if isinstance(metadata, dict) else {}
    if subject == "tool.sessions_spawn":
        delegated_total += 1
        if decision == "allow" and target_agent_id in worker_agents:
            delegated_ok += 1
            delegated_targets_recent.add(target_agent_id)
        if decision == "require_approval":
            approval_required += 1
        task_mode = str(metadata_obj.get("taskMode", "")).strip().upper()
        if task_mode in {"VERIFICATION_ONLY", "TRIVIAL_UI_HOTFIX", "NON_TRIVIAL_BUILD"}:
            delegated_mode_declared += 1
        verification_only = bool(metadata_obj.get("verificationOnly"))
        if verification_only:
            delegated_verification_only += 1
            if str(metadata_obj.get("repoPath", "")).strip():
                delegated_verification_with_repo += 1
            acceptance_count_raw = metadata_obj.get("acceptanceCriteriaCount")
            acceptance_count = (
                int(acceptance_count_raw)
                if isinstance(acceptance_count_raw, (int, float)) and float(acceptance_count_raw) >= 0
                else 0
            )
            evidence_count_raw = metadata_obj.get("evidenceRefCount")
            evidence_count = (
                int(evidence_count_raw)
                if isinstance(evidence_count_raw, (int, float)) and float(evidence_count_raw) >= 0
                else 0
            )
            if acceptance_count > 0:
                delegated_verification_with_acceptance += 1
            if evidence_count > 0:
                delegated_verification_with_evidence_refs += 1
    reason = str(evt.get("reason", ""))
    code = parse_policy_code(reason, metadata_obj)
    if code == "ROUTING_BLOCKED":
        policy_counts["routing_blocked_count"] += 1
    elif code == "RESEARCH_GATE_BLOCKED":
        policy_counts["research_gate_blocked_count"] += 1
    elif code == "REPO_CONTEXT_BLOCKED":
        policy_counts["repo_context_blocked_count"] += 1
    elif code == "REPO_ORIGIN_MISMATCH":
        policy_counts["repo_origin_mismatch_count"] += 1
    elif code == "REPO_BRANCH_DRIFT":
        policy_counts["repo_branch_drift_count"] += 1
    elif code == "BUILD_LOOP_BLOCKED":
        policy_counts["build_loop_blocked_count"] += 1
    elif code == "REPO_SELECTION_REQUIRED":
        policy_counts["repo_selection_required_count"] += 1

repo_determinism_failures = (
    policy_counts["repo_context_blocked_count"]
    + policy_counts["repo_origin_mismatch_count"]
    + policy_counts["repo_branch_drift_count"]
)
routing_failures = policy_counts["routing_blocked_count"]
delegation_success_rate = 100.0 if delegated_total == 0 else (delegated_ok / delegated_total) * 100.0
approval_block_rate = (
    0.0 if delegated_total == 0 else (approval_required / delegated_total) * 100.0
)
mode_declared_rate = (
    100.0 if delegated_total == 0 else (delegated_mode_declared / delegated_total) * 100.0
)
verification_local_evidence_compliance_rate = (
    100.0
    if delegated_verification_only == 0
    else (delegated_verification_with_repo / delegated_verification_only) * 100.0
)
verification_acceptance_coverage_rate = (
    100.0
    if delegated_verification_only == 0
    else (delegated_verification_with_acceptance / delegated_verification_only) * 100.0
)
verification_evidence_ref_coverage_rate = (
    100.0
    if delegated_verification_only == 0
    else (delegated_verification_with_evidence_refs / delegated_verification_only) * 100.0
)

aborted_runs = 0
agent_error_runs = 0
agent_lifecycle_start = 0
agent_lifecycle_end = 0
agent_last_activity_ms: Dict[str, int] = {}

for evt in agent_events:
    ts_ms = parse_ts_ms(evt.get("emittedAtMs")) or parse_ts_ms(evt.get("emittedAtUtc"))
    if not in_window(ts_ms):
        continue
    stream = str(evt.get("stream", "")).strip().lower()
    data = evt.get("data")
    data_obj = data if isinstance(data, dict) else {}
    phase = str(data_obj.get("phase", "")).strip().lower()
    if stream == "lifecycle" and phase == "start":
        agent_lifecycle_start += 1
    if stream == "lifecycle" and phase == "end":
        agent_lifecycle_end += 1
        if bool(data_obj.get("aborted")):
            aborted_runs += 1
    if stream == "lifecycle" and phase == "error":
        agent_error_runs += 1
        aborted_runs += 1
    session_key = str(evt.get("sessionKey", "")).strip()
    if ":cron:" in session_key:
        continue
    agent_id = parse_agent_id_from_session_key(session_key)
    if agent_id and ts_ms is not None:
        agent_last_activity_ms[agent_id] = max(agent_last_activity_ms.get(agent_id, 0), ts_ms)

retry_rate = 0.0 if delegated_total == 0 else (aborted_runs / delegated_total) * 100.0

a2a_trace_events_window = 0
a2a_trace_delivery_failures_window = 0
a2a_trace_delivered_window = 0
a2a_trace_complete_window = 0
correlations: Dict[str, Dict[str, Any]] = {}

for evt in a2a_events:
    ts_ms = parse_ts_ms(evt.get("emittedAtMs")) or parse_ts_ms(evt.get("ts"))
    if not in_window(ts_ms):
        continue
    event_name = str(evt.get("event", "")).strip()
    correlation_id = str(evt.get("correlationId", "")).strip()
    run_id = str(evt.get("runId", "")).strip()
    if not event_name or not correlation_id or not run_id:
        continue
    # Ignore non-correlatable/system placeholders; they are noisy and inflate
    # false delivery failures without a real subagent correlation graph.
    if correlation_id.lower() == "a2a:unknown" or run_id.lower() == "unknown":
        continue
    a2a_trace_events_window += 1
    if event_name.endswith(".failed"):
        a2a_trace_delivery_failures_window += 1
    if event_name.endswith(".delivered"):
        a2a_trace_delivered_window += 1
    if event_name.endswith(".complete"):
        a2a_trace_complete_window += 1
    node = correlations.setdefault(
        correlation_id,
        {"failed": 0, "delivered": 0, "complete": 0, "lastTsMs": 0, "runId": run_id},
    )
    if event_name.endswith(".failed"):
        node["failed"] += 1
    if event_name.endswith(".delivered"):
        node["delivered"] += 1
    if event_name.endswith(".complete"):
        node["complete"] += 1
    if isinstance(ts_ms, int):
        node["lastTsMs"] = max(int(node.get("lastTsMs", 0)), ts_ms)

correlation_failed_only = 0
correlation_recovered = 0
for node in correlations.values():
    failed = int(node.get("failed", 0))
    delivered = int(node.get("delivered", 0))
    if failed > 0 and delivered == 0:
        correlation_failed_only += 1
    if failed > 0 and delivered > 0:
        correlation_recovered += 1

false_positive_proxy_rate = 0.0
failed_with_or_without_recovery = correlation_failed_only + correlation_recovered
if failed_with_or_without_recovery > 0:
    false_positive_proxy_rate = (correlation_recovered / failed_with_or_without_recovery) * 100.0

brand_checkpoint_path = state_root / "workspace-frontend" / "contracts" / "frontend_brand_fidelity_checkpoint.md"
integration_checkpoint_path = state_root / "workspace-frontend" / "contracts" / "integration_checkpoint.md"
visual_audit_checkpoint_path = (
    state_root / "workspace-frontend" / "contracts" / "frontend_visual_audit_checkpoint.md"
)
ui_audit_report_path = (
    state_root / "workspace-frontend" / "contracts" / "frontend_ui_audit_report.md"
)
visual_audit_md = read_text(visual_audit_checkpoint_path)
ui_audit_md = read_text(ui_audit_report_path)
screenshot_capture_decision = parse_screenshot_capture_decision(visual_audit_md)

ui_proof_events_window = 0
ui_proof_last_event_ms = None
for evt in ui_proof_events:
    ts_ms = parse_ts_ms(evt.get("timestampUtc")) or parse_ts_ms(evt.get("ts"))
    if not in_window(ts_ms):
        continue
    ui_proof_events_window += 1
    if ui_proof_last_event_ms is None or (isinstance(ts_ms, int) and ts_ms > ui_proof_last_event_ms):
        ui_proof_last_event_ms = ts_ms

active_agents = []
for agent_id in agents:
    last_ms = agent_last_activity_ms.get(agent_id)
    if isinstance(last_ms, int) and last_ms >= now_ms - active_window_ms:
        active_agents.append(agent_id)

now_epoch_seconds = datetime.now(tz=timezone.utc).timestamp()


def workspace_for_agent(agent_id: str) -> Path:
    return state_root / ("workspace" if agent_id == "main" else f"workspace-{agent_id}")


def lane_task_state(agent_id: str) -> Dict[str, Any]:
    wp = workspace_for_agent(agent_id) / "WORKING.md"
    declared_active = working_has_active_task(wp)
    age_seconds = None
    if wp.exists():
        age_seconds = now_epoch_seconds - wp.stat().st_mtime
    recent_activity = agent_id in active_agents
    task_active = False
    if declared_active:
        if recent_activity:
            task_active = True
        elif isinstance(age_seconds, (int, float)) and age_seconds <= active_declared_max_seconds:
            task_active = True
    return {
        "workingPath": wp,
        "declaredActive": declared_active,
        "ageSeconds": age_seconds,
        "recentActivity": recent_activity,
        "taskActive": task_active,
    }


frontend_lane_state = lane_task_state("frontend")
backend_lane_state = lane_task_state("backend")
frontend_task_active = bool(frontend_lane_state["taskActive"])
backend_task_active = bool(backend_lane_state["taskActive"])

ui_proof_last_age_seconds = None
if isinstance(ui_proof_last_event_ms, int):
    ui_proof_last_age_seconds = max(0, int((now_ms - ui_proof_last_event_ms) / 1000))
frontend_screenshot_required = frontend_task_active
if frontend_task_active and screenshot_capture_decision == "declined":
    frontend_screenshot_required = False
ui_proof_sla_breaches_window = 0
if frontend_screenshot_required and (ui_proof_last_age_seconds is None or ui_proof_last_age_seconds > 300):
    ui_proof_sla_breaches_window = 1

frontend_quality_window_active = frontend_task_active
cross_stack_window_active = frontend_quality_window_active and backend_task_active

brand_fidelity_breaches_window = 0
brand_fidelity_findings: list[str] = []
visual_audit_breaches_window = 0
visual_audit_findings: list[str] = []
ui_audit_breaches_window = 0
ui_audit_findings: list[str] = []

if frontend_quality_window_active:
    brand_md = read_text(brand_checkpoint_path)
    if not brand_md.strip():
        brand_fidelity_breaches_window += 1
        brand_fidelity_findings.append("frontend_brand_fidelity_checkpoint_missing")
    else:
        for label in [
            "Token reuse",
            "Background preserved",
            "Logo preserved",
            "No hardcoded visual primitives",
        ]:
            state = parse_pass_fail(brand_md, label)
            if state == "fail":
                brand_fidelity_breaches_window += 1
                brand_fidelity_findings.append(f"{label.lower().replace(' ', '_')}_failed")
            elif state is None:
                brand_fidelity_breaches_window += 1
                brand_fidelity_findings.append(f"{label.lower().replace(' ', '_')}_missing")

if frontend_quality_window_active:
    if not visual_audit_md.strip():
        visual_audit_breaches_window += 1
        visual_audit_findings.append("frontend_visual_audit_checkpoint_missing")
    elif screenshot_capture_decision is None:
        visual_audit_breaches_window += 1
        visual_audit_findings.append("screenshot_capture_decision_missing")
    elif screenshot_capture_decision == "pending":
        visual_audit_breaches_window += 1
        visual_audit_findings.append("screenshot_capture_decision_pending")
    elif screenshot_capture_decision == "declined":
        # Screenshot proof is optional when explicitly declined by operator for this run.
        pass
    else:
        for label in [
            "Browser capture",
            "Desktop + mobile coverage",
            "Pixel diff threshold",
            "Critical UX issues resolved",
            "Accessibility smoke",
        ]:
            state = parse_pass_fail(visual_audit_md, label)
            if state == "fail":
                visual_audit_breaches_window += 1
                visual_audit_findings.append(f"{label.lower().replace(' ', '_')}_failed")
            elif state is None:
                visual_audit_breaches_window += 1
                visual_audit_findings.append(f"{label.lower().replace(' ', '_')}_missing")

if frontend_quality_window_active:
    if not ui_audit_md.strip():
        ui_audit_breaches_window += 1
        ui_audit_findings.append("frontend_ui_audit_report_missing")
    else:
        verdict = parse_pass_fail(ui_audit_md, "Verdict")
        if verdict == "fail":
            ui_audit_breaches_window += 1
            ui_audit_findings.append("ui_audit_verdict_failed")
        elif verdict is None:
            ui_audit_breaches_window += 1
            ui_audit_findings.append("ui_audit_verdict_missing")

        for label in [
            "Visual hierarchy (headings/CTA/read flow)",
            "Spacing + symmetry rhythm",
            "Color palette + contrast quality",
            "Container sizing + alignment consistency",
            "Responsive behavior (desktop/mobile)",
        ]:
            state = parse_pass_fail(ui_audit_md, label)
            if state == "fail":
                ui_audit_breaches_window += 1
                ui_audit_findings.append(f"{label.lower().replace(' ', '_')}_failed")
            elif state is None:
                ui_audit_breaches_window += 1
                ui_audit_findings.append(f"{label.lower().replace(' ', '_')}_missing")

if cross_stack_window_active:
    integration_md = read_text(integration_checkpoint_path)
    if not integration_md.strip():
        brand_fidelity_breaches_window += 1
        brand_fidelity_findings.append("integration_checkpoint_missing")
    else:
        for label in [
            "Existing style/token continuity",
            "Existing background + logo continuity",
            "Frontend visual audit continuity",
        ]:
            state = parse_pass_fail(integration_md, label)
            if state == "fail":
                brand_fidelity_breaches_window += 1
                brand_fidelity_findings.append(f"{label.lower().replace(' ', '_')}_failed")
            elif state is None:
                brand_fidelity_breaches_window += 1
                brand_fidelity_findings.append(f"{label.lower().replace(' ', '_')}_missing")

workspace_map = {
    "main": state_root / "workspace",
    "ops": state_root / "workspace-ops",
    "backend": state_root / "workspace-backend",
    "frontend": state_root / "workspace-frontend",
    "research-seo": state_root / "workspace-research-seo",
    "content": state_root / "workspace-content",
    "evaluator": state_root / "workspace-evaluator",
    "arbiter": state_root / "workspace-arbiter",
}
stalled = []
active_task_lane_count = 0
for agent_id, ws in workspace_map.items():
    wp = ws / "WORKING.md"
    lane_active_recent = agent_id in active_agents
    lane_delegated_recent = agent_id in delegated_targets_recent
    if not wp.exists():
        if lane_delegated_recent:
            active_task_lane_count += 1
            stalled.append(f"{agent_id}:missing_active_checkpoint")
        continue
    age = now_epoch_seconds - wp.stat().st_mtime
    lane_active_declared = working_has_active_task(wp)
    if not lane_active_declared:
        continue
    if not lane_active_recent and age > active_declared_max_seconds:
        continue
    active_task_lane_count += 1
    if age > stall_seconds:
        stalled.append(f"{agent_id}:{int(age // 60)}m")

timestamp = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
date_slug = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d")

lines = [
    f"# Control Loop Report ({timestamp})",
    "",
    "## KPI Snapshot",
    f"- delegation_success_rate: {delegation_success_rate:.1f}% (target >= 95%)",
    f"- autonomy_close_rate: n/a (requires per-task state logs)",
    f"- active_task_lane_count: {active_task_lane_count}",
    f"- stalled_task_count: {len(stalled)} (target = 0)",
    f"- approval_block_rate: {approval_block_rate:.1f}% (target <= 15%)",
    f"- retry_rate: {retry_rate:.1f}% (target <= 20%)",
    f"- mode_declared_rate: {mode_declared_rate:.1f}% (target >= 95%)",
    f"- research_gate_blocked_count: {policy_counts['research_gate_blocked_count']} (target = 0)",
    f"- repo_determinism_failures: {repo_determinism_failures} (target = 0)",
    f"- build_loop_blocked_count: {policy_counts['build_loop_blocked_count']} (target = 0)",
    f"- repo_selection_required_count: {policy_counts['repo_selection_required_count']} (target = downtrend)",
    f"- a2a_trace_events_window_{window_minutes}m: {a2a_trace_events_window} (target > 0 when delegated_runs > 0)",
    f"- a2a_trace_delivery_failures_window_{window_minutes}m: {correlation_failed_only} (target = 0)",
    f"- a2a_trace_false_positive_proxy_rate_window_{window_minutes}m: {false_positive_proxy_rate:.1f}% (target < 5%)",
    f"- frontend_screenshot_required_window_{window_minutes}m: {1 if frontend_screenshot_required else 0} (target = 1 only when operator approved screenshots)",
    f"- ui_proof_events_window_{window_minutes}m: {ui_proof_events_window} (target >= 1 when frontend active and screenshots enabled)",
    f"- ui_proof_sla_breaches_window_{window_minutes}m: {ui_proof_sla_breaches_window} (target = 0)",
    f"- brand_fidelity_breaches_window_{window_minutes}m: {brand_fidelity_breaches_window} (target = 0)",
    f"- visual_audit_breaches_window_{window_minutes}m: {visual_audit_breaches_window} (target = 0)",
    f"- ui_audit_breaches_window_{window_minutes}m: {ui_audit_breaches_window} (target = 0)",
    f"- verification_only_runs_window_{window_minutes}m: {delegated_verification_only}",
    f"- verification_local_evidence_compliance_rate_window_{window_minutes}m: {verification_local_evidence_compliance_rate:.1f}% (target >= 95%)",
    f"- verification_acceptance_coverage_rate_window_{window_minutes}m: {verification_acceptance_coverage_rate:.1f}% (target >= 95%)",
    f"- verification_evidence_ref_coverage_rate_window_{window_minutes}m: {verification_evidence_ref_coverage_rate:.1f}% (target >= 95%)",
    "",
    "## Runtime Signals",
    f"- delegated_runs_window_{window_minutes}m: {delegated_total}",
    f"- delegated_mode_declared_window_{window_minutes}m: {delegated_mode_declared}",
    f"- delegated_verification_only_window_{window_minutes}m: {delegated_verification_only}",
    f"- delegated_routed_ok_window_{window_minutes}m: {delegated_ok}",
    f"- routing_failures_window_{window_minutes}m: {routing_failures}",
    f"- policy_decision_allow_window_{window_minutes}m: {policy_decision_counts['allow']}",
    f"- policy_decision_deny_window_{window_minutes}m: {policy_decision_counts['deny']}",
    f"- policy_decision_require_approval_window_{window_minutes}m: {policy_decision_counts['require_approval']}",
    f"- aborted_runs_window_{window_minutes}m: {aborted_runs}",
    f"- agent_lifecycle_start_window_{window_minutes}m: {agent_lifecycle_start}",
    f"- agent_lifecycle_end_window_{window_minutes}m: {agent_lifecycle_end}",
    f"- agent_lifecycle_error_window_{window_minutes}m: {agent_error_runs}",
    f"- marker_routing_blocked_window_{window_minutes}m: {policy_counts['routing_blocked_count']}",
    f"- marker_repo_context_blocked_window_{window_minutes}m: {policy_counts['repo_context_blocked_count']}",
    f"- marker_repo_origin_mismatch_window_{window_minutes}m: {policy_counts['repo_origin_mismatch_count']}",
    f"- marker_repo_branch_drift_window_{window_minutes}m: {policy_counts['repo_branch_drift_count']}",
    f"- marker_research_gate_blocked_window_{window_minutes}m: {policy_counts['research_gate_blocked_count']}",
    f"- marker_build_loop_blocked_window_{window_minutes}m: {policy_counts['build_loop_blocked_count']}",
    f"- marker_repo_selection_required_window_{window_minutes}m: {policy_counts['repo_selection_required_count']}",
    f"- a2a_trace_complete_window_{window_minutes}m: {a2a_trace_complete_window}",
    f"- a2a_trace_delivered_window_{window_minutes}m: {a2a_trace_delivered_window}",
    f"- a2a_trace_failed_window_{window_minutes}m: {a2a_trace_delivery_failures_window}",
    f"- a2a_trace_failed_unrecovered_window_{window_minutes}m: {correlation_failed_only}",
    f"- a2a_trace_failed_recovered_window_{window_minutes}m: {correlation_recovered}",
    f"- screenshot_capture_decision: {screenshot_capture_decision if screenshot_capture_decision is not None else 'missing'}",
    f"- frontend_screenshot_required_window_{window_minutes}m: {1 if frontend_screenshot_required else 0}",
    f"- ui_proof_last_age_seconds: {ui_proof_last_age_seconds if ui_proof_last_age_seconds is not None else 'n/a'}",
    f"- ui_proof_sla_breaches_window_{window_minutes}m: {ui_proof_sla_breaches_window}",
    f"- visual_audit_breaches_window_{window_minutes}m: {visual_audit_breaches_window}",
    f"- ui_audit_breaches_window_{window_minutes}m: {ui_audit_breaches_window}",
    f"- frontend_task_active_window_15m: {1 if frontend_task_active else 0}",
    f"- backend_task_active_window_15m: {1 if backend_task_active else 0}",
    f"- active_agents_last_15m: {', '.join(active_agents) if active_agents else '(none)'}",
    "",
    "## Incidents",
]

if stalled:
    lines.extend([f"- STALLED: {item}" for item in stalled])
else:
    lines.append("- none")

if routing_failures > 0:
    lines.append(f"- ROUTING_BLOCKED risk: {routing_failures} policy denials in window")
if delegation_success_rate < 95.0:
    lines.append("- Delegation quality below target: inspect sessions_spawn routing and approvals.")
if mode_declared_rate < 95.0 and delegated_total > 0:
    lines.append(
        f"- MODE_DECLARATION_GAP: mode_declared_rate is {mode_declared_rate:.1f}% (expected >= 95%)"
    )
if policy_counts["research_gate_blocked_count"] > 0:
    lines.append(
        f"- RESEARCH_GATE_BLOCKED incidents: {policy_counts['research_gate_blocked_count']} (missing/invalid research handoff)"
    )
if repo_determinism_failures > 0:
    lines.append(
        f"- REPO determinism failures: {repo_determinism_failures} (repo/origin/branch assertions failed)"
    )
if policy_counts["build_loop_blocked_count"] > 0:
    lines.append(
        f"- BUILD_LOOP_BLOCKED incidents: {policy_counts['build_loop_blocked_count']} (3 retries exhausted)"
    )
if policy_counts["repo_selection_required_count"] > 0:
    lines.append(
        f"- REPO_SELECTION_REQUIRED incidents: {policy_counts['repo_selection_required_count']} (ambiguous multi-repo context)"
    )
if delegated_total > 0 and a2a_trace_events_window == 0:
    lines.append("- OBSERVABILITY_GAP: delegated runs detected but no A2A trace events in window")
if correlation_failed_only > 0:
    lines.append(
        f"- A2A_TRACE_DELIVERY failures (unrecovered): {correlation_failed_only} (check channel/to/account routing)"
    )
if ui_proof_sla_breaches_window > 0:
    lines.append("- UI_PROOF_SLA_BREACH: latest frontend proof is older than 5 minutes or missing while screenshots are enabled")
if brand_fidelity_breaches_window > 0:
    details = ", ".join(brand_fidelity_findings[:4]) if brand_fidelity_findings else "unknown"
    lines.append(
        f"- QUALITY_GATE_BLOCKED risk: brand/system continuity evidence failed ({details})"
    )
if visual_audit_breaches_window > 0:
    details = ", ".join(visual_audit_findings[:4]) if visual_audit_findings else "unknown"
    lines.append(
        f"- VISUAL_AUDIT_BLOCKED risk: browser/pixel/self-check evidence failed ({details})"
    )
if ui_audit_breaches_window > 0:
    details = ", ".join(ui_audit_findings[:4]) if ui_audit_findings else "unknown"
    lines.append(
        f"- VISUAL_AUDIT_BLOCKED risk: frontend_ui_audit_report gate failed ({details})"
    )
if false_positive_proxy_rate >= 5.0 and failed_with_or_without_recovery > 0:
    lines.append(
        f"- KPI_NOISE_RISK: A2A false-positive proxy is {false_positive_proxy_rate:.1f}% (target < 5%)"
    )
if delegated_verification_only > 0 and verification_local_evidence_compliance_rate < 95.0:
    lines.append(
        f"- VERIFICATION_LOCAL_EVIDENCE_GAP: local evidence compliance is {verification_local_evidence_compliance_rate:.1f}%"
    )
if delegated_verification_only > 0 and verification_acceptance_coverage_rate < 95.0:
    lines.append(
        f"- VERIFICATION_ACCEPTANCE_GAP: acceptance criteria coverage is {verification_acceptance_coverage_rate:.1f}%"
    )
if delegated_verification_only > 0 and verification_evidence_ref_coverage_rate < 95.0:
    lines.append(
        f"- VERIFICATION_EVIDENCE_REF_GAP: evidence refs coverage is {verification_evidence_ref_coverage_rate:.1f}%"
    )

lines.extend(
    [
        "",
        "## Next Exact Step",
        "- If stalled_task_count > 0: run watchdog and trigger wake.",
        "- If delegation_success_rate < 95%: inspect sessions_spawn policy denials by code.",
        "- If mode_declared_rate < 95%: enforce explicit mode field in every sessions_spawn packet.",
        "- If research/repo/build markers > 0: enforce gate remediation before next retry.",
        "- If A2A unrecovered failures > 0: verify digest/trace routing and Telegram targets.",
        "- For frontend UI tasks: require explicit screenshot decision (`granted|declined`) before implementation.",
        "- If UI_PROOF_SLA_BREACH appears while screenshots are enabled: force frontend proof publish to Telegram immediately.",
        "- If QUALITY_GATE_BLOCKED risk appears: refresh brand fidelity checkpoint before any further UI edits.",
        "- If VISUAL_AUDIT_BLOCKED risk appears: rerun browser capture + pixel diff until all visual gates pass.",
        "- If UI audit breaches appear: refresh frontend_ui_audit_report.md until verdict is pass.",
        "- If false-positive proxy >= 5%: tighten event correlation logic before escalating incidents.",
        "- For verification-only runs: require local repo evidence + acceptance criteria + evidence refs before closure.",
    ]
)

report_dir = workspace_main / "control-loop" / "reports"
report_dir.mkdir(parents=True, exist_ok=True)
latest_md = workspace_main / "control-loop" / "LATEST.md"
latest_json = workspace_main / "control-loop" / "LATEST.json"
daily_md = report_dir / f"{date_slug}.md"
content = "\n".join(lines) + "\n"
latest_md.write_text(content, encoding="utf-8")

payload = {
    "schemaVersion": "control-loop.report.v2",
    "generatedAtUtc": datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "windowMinutes": window_minutes,
    "kpi": {
        "delegation_success_rate": delegation_success_rate,
        "active_task_lane_count": active_task_lane_count,
        "stalled_task_count": len(stalled),
        "approval_block_rate": approval_block_rate,
        "retry_rate": retry_rate,
        "mode_declared_rate": mode_declared_rate,
        "research_gate_blocked_count": policy_counts["research_gate_blocked_count"],
        "repo_determinism_failures": repo_determinism_failures,
        "build_loop_blocked_count": policy_counts["build_loop_blocked_count"],
        "repo_selection_required_count": policy_counts["repo_selection_required_count"],
        f"a2a_trace_events_window_{window_minutes}m": a2a_trace_events_window,
        f"a2a_trace_delivery_failures_window_{window_minutes}m": correlation_failed_only,
        f"a2a_trace_false_positive_proxy_rate_window_{window_minutes}m": false_positive_proxy_rate,
        f"frontend_screenshot_required_window_{window_minutes}m": 1 if frontend_screenshot_required else 0,
        f"ui_proof_events_window_{window_minutes}m": ui_proof_events_window,
        f"ui_proof_sla_breaches_window_{window_minutes}m": ui_proof_sla_breaches_window,
        f"brand_fidelity_breaches_window_{window_minutes}m": brand_fidelity_breaches_window,
        f"visual_audit_breaches_window_{window_minutes}m": visual_audit_breaches_window,
        f"ui_audit_breaches_window_{window_minutes}m": ui_audit_breaches_window,
        f"verification_only_runs_window_{window_minutes}m": delegated_verification_only,
        f"verification_local_evidence_compliance_rate_window_{window_minutes}m": verification_local_evidence_compliance_rate,
        f"verification_acceptance_coverage_rate_window_{window_minutes}m": verification_acceptance_coverage_rate,
        f"verification_evidence_ref_coverage_rate_window_{window_minutes}m": verification_evidence_ref_coverage_rate,
    },
    "runtimeSignals": {
        "delegated_runs": delegated_total,
        "delegated_mode_declared": delegated_mode_declared,
        "delegated_verification_only": delegated_verification_only,
        "delegated_verification_with_repo": delegated_verification_with_repo,
        "delegated_verification_with_acceptance": delegated_verification_with_acceptance,
        "delegated_verification_with_evidence_refs": delegated_verification_with_evidence_refs,
        "delegated_routed_ok": delegated_ok,
        "routing_failures": routing_failures,
        "policy_decisions": policy_decision_counts,
        "aborted_runs": aborted_runs,
        "agent_lifecycle_start": agent_lifecycle_start,
        "agent_lifecycle_end": agent_lifecycle_end,
        "agent_lifecycle_error": agent_error_runs,
        "a2a_failed_raw": a2a_trace_delivery_failures_window,
        "a2a_failed_unrecovered": correlation_failed_only,
        "a2a_failed_recovered": correlation_recovered,
        "screenshot_capture_decision": screenshot_capture_decision,
        "ui_proof_last_age_seconds": ui_proof_last_age_seconds,
        "frontend_task_active_window_15m": 1 if frontend_task_active else 0,
        "backend_task_active_window_15m": 1 if backend_task_active else 0,
        "brand_fidelity_findings": brand_fidelity_findings[:10],
        "visual_audit_findings": visual_audit_findings[:10],
        "ui_audit_findings": ui_audit_findings[:10],
        "active_agents_last_15m": active_agents,
    },
    "incidents": [line[2:] for line in lines if line.startswith("- ") and ("BLOCKED" in line or "BREACH" in line or "RISK" in line or "failures" in line.lower())],
}
latest_json.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

existing = daily_md.read_text(encoding="utf-8") if daily_md.exists() else ""
with daily_md.open("w", encoding="utf-8") as fh:
    if existing.strip():
        fh.write(existing.rstrip() + "\n\n---\n\n")
    fh.write(content)

print(f"Wrote: {latest_md}")
print(f"Wrote: {latest_json}")
print(f"Wrote: {daily_md}")
PY

echo "Control-loop report generated."

#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
WINDOW_MINUTES="${WINDOW_MINUTES:-60}"
CONTRACT_FRESH_HOURS="${CONTRACT_FRESH_HOURS:-24}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$WORKSPACE_MAIN/control-loop/evaluator"

python3 - "$STATE_ROOT" "$WORKSPACE_MAIN" "$WINDOW_MINUTES" "$CONTRACT_FRESH_HOURS" <<'PY'
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional, Union

state_root = Path(sys.argv[1]).expanduser()
workspace_main = Path(sys.argv[2]).expanduser()
window_minutes = max(1, int(sys.argv[3]))
fresh_hours = max(1, int(sys.argv[4]))

latest_control_json = workspace_main / "control-loop" / "LATEST.json"
schema_path = Path("mission-control/evaluator/scoring.schema.json")

control: dict[str, Any] = {}
if latest_control_json.exists():
    try:
        control = json.loads(latest_control_json.read_text(encoding="utf-8"))
    except Exception:
        control = {}

kpi = control.get("kpi", {}) if isinstance(control, dict) else {}
signals = control.get("runtimeSignals", {}) if isinstance(control, dict) else {}


def read_text(path: Path) -> str:
    if not path.exists():
        return ""
    try:
        return path.read_text(encoding="utf-8")
    except Exception:
        return ""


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


def as_num(value: Any) -> Optional[float]:
    if isinstance(value, (int, float)):
        return float(value)
    return None


active_agents = signals.get("active_agents_last_15m")
if not isinstance(active_agents, list):
    active_agents = []
normalized_active_agents = [str(item).strip().lower() for item in active_agents if isinstance(item, str)]
frontend_active = "frontend" in normalized_active_agents
backend_active = "backend" in normalized_active_agents
cross_stack_active = frontend_active and backend_active

delegation_success = as_num(kpi.get("delegation_success_rate"))
active_task_lanes = as_num(kpi.get("active_task_lane_count"))
retry_rate = as_num(kpi.get("retry_rate"))
stalled_count = as_num(kpi.get("stalled_task_count"))
repo_fail = as_num(kpi.get("repo_determinism_failures"))
build_blocked = as_num(kpi.get("build_loop_blocked_count"))
research_blocked = as_num(kpi.get("research_gate_blocked_count"))
approval_block_rate = as_num(kpi.get("approval_block_rate"))
a2a_unrecovered = as_num(kpi.get(f"a2a_trace_delivery_failures_window_{window_minutes}m"))
a2a_fp_proxy = as_num(kpi.get(f"a2a_trace_false_positive_proxy_rate_window_{window_minutes}m"))
frontend_screenshot_required_kpi = as_num(
    kpi.get(f"frontend_screenshot_required_window_{window_minutes}m")
)
ui_proof_breach = as_num(kpi.get(f"ui_proof_sla_breaches_window_{window_minutes}m"))
brand_fidelity_breaches = as_num(kpi.get(f"brand_fidelity_breaches_window_{window_minutes}m"))
visual_audit_breaches = as_num(kpi.get(f"visual_audit_breaches_window_{window_minutes}m"))

reasons: list[str] = []
hard_gate_findings: list[dict[str, str]] = []
evidence_gap = False


def add_hard_gate(code: str, severity: str, evidence: Union[Path, str]):
    hard_gate_findings.append(
        {
            "code": code,
            "severity": severity,
            "evidence": str(evidence),
        }
    )


required_metrics = {
    "delegation_success_rate": delegation_success,
    "retry_rate": retry_rate,
    "stalled_task_count": stalled_count,
    "repo_determinism_failures": repo_fail,
    "build_loop_blocked_count": build_blocked,
}
for key, value in required_metrics.items():
    if value is None:
        evidence_gap = True
        reasons.append(f"EVIDENCE_GAP: missing {key}")

if frontend_active and brand_fidelity_breaches is None:
    evidence_gap = True
    reasons.append("EVIDENCE_GAP: missing brand_fidelity_breaches metric for active frontend lane")
if frontend_active and visual_audit_breaches is None:
    evidence_gap = True
    reasons.append("EVIDENCE_GAP: missing visual_audit_breaches metric for active frontend lane")

quality = 85.0
brand_fidelity = 95.0
risk = 90.0
contract = 80.0
cost = 80.0

if delegation_success is not None:
    quality = max(0.0, min(100.0, delegation_success))
if retry_rate is not None:
    quality = max(0.0, quality - max(0.0, retry_rate - 10.0))
    cost = max(0.0, min(100.0, 100.0 - retry_rate))
if stalled_count is not None and active_task_lanes is not None and active_task_lanes > 0:
    penalty = stalled_count * 12.0
    quality = max(0.0, quality - penalty)
    risk = max(0.0, risk - penalty)
if repo_fail is not None and repo_fail > 0:
    risk = max(0.0, risk - min(40.0, repo_fail * 10.0))
    add_hard_gate("REPO_CONTEXT_BLOCKED", "high", latest_control_json)
if build_blocked is not None and build_blocked > 0:
    risk = max(0.0, risk - min(30.0, build_blocked * 15.0))
    add_hard_gate("BUILD_LOOP_BLOCKED", "high", latest_control_json)
if research_blocked is not None and research_blocked > 0:
    quality = max(0.0, quality - min(20.0, research_blocked * 5.0))
    add_hard_gate("RESEARCH_GATE_BLOCKED", "high", latest_control_json)
if approval_block_rate is not None and approval_block_rate > 15.0:
    quality = max(0.0, quality - min(15.0, (approval_block_rate - 15.0) / 2.0))
if a2a_unrecovered is not None and a2a_unrecovered > 0:
    risk = max(0.0, risk - min(35.0, a2a_unrecovered * 12.0))
if a2a_fp_proxy is not None and a2a_fp_proxy > 5.0:
    reasons.append(f"Telemetry false-positive proxy elevated ({a2a_fp_proxy:.1f}%)")
    contract = max(0.0, contract - min(25.0, a2a_fp_proxy - 5.0))
if brand_fidelity_breaches is not None and brand_fidelity_breaches > 0:
    brand_fidelity = max(0.0, brand_fidelity - min(80.0, brand_fidelity_breaches * 25.0))
    quality = max(0.0, quality - min(30.0, brand_fidelity_breaches * 8.0))
    reasons.append(
        f"Brand fidelity breaches in latest window: {int(brand_fidelity_breaches)} (must be zero for UI acceptance)"
    )
    add_hard_gate("QUALITY_GATE_BLOCKED", "critical", latest_control_json)
if visual_audit_breaches is not None and visual_audit_breaches > 0:
    brand_fidelity = max(0.0, brand_fidelity - min(80.0, visual_audit_breaches * 20.0))
    quality = max(0.0, quality - min(35.0, visual_audit_breaches * 10.0))
    risk = max(0.0, risk - min(30.0, visual_audit_breaches * 10.0))
    reasons.append(
        f"Visual audit breaches in latest window: {int(visual_audit_breaches)} (must be zero for UI acceptance)"
    )
    add_hard_gate("VISUAL_AUDIT_BLOCKED", "critical", latest_control_json)

contract_paths = [
    state_root / "workspace-backend" / "contracts" / "backend_to_frontend_contract.md",
    state_root / "workspace-frontend" / "contracts" / "frontend_brand_fidelity_checkpoint.md",
    state_root / "workspace-frontend" / "contracts" / "frontend_visual_audit_checkpoint.md",
    state_root / "workspace-frontend" / "contracts" / "integration_checkpoint.md",
]
fresh_hits = 0
now_ts = datetime.now(tz=timezone.utc).timestamp()
fresh_window_sec = fresh_hours * 3600
for p in contract_paths:
    if p.exists():
        age = now_ts - p.stat().st_mtime
        if age <= fresh_window_sec:
            fresh_hits += 1

if fresh_hits == 0:
    contract = min(contract, 55.0)
    reasons.append("Contracts stale or missing recent updates")
elif fresh_hits == 1:
    contract = min(contract, 70.0)
elif fresh_hits == 2:
    contract = min(contract, 82.0)
else:
    contract = min(100.0, max(contract, 90.0))

brand_checkpoint_path = state_root / "workspace-frontend" / "contracts" / "frontend_brand_fidelity_checkpoint.md"
brand_checkpoint_md = read_text(brand_checkpoint_path)
visual_audit_checkpoint_path = (
    state_root / "workspace-frontend" / "contracts" / "frontend_visual_audit_checkpoint.md"
)
visual_audit_checkpoint_md = read_text(visual_audit_checkpoint_path)
screenshot_capture_decision = parse_screenshot_capture_decision(visual_audit_checkpoint_md)
frontend_screenshot_required = frontend_active
if isinstance(frontend_screenshot_required_kpi, float):
    frontend_screenshot_required = frontend_screenshot_required_kpi > 0.5
elif frontend_active and screenshot_capture_decision == "declined":
    frontend_screenshot_required = False

if frontend_screenshot_required and ui_proof_breach is not None and ui_proof_breach > 0:
    risk = max(0.0, risk - 15.0)
    brand_fidelity = max(0.0, brand_fidelity - 20.0)
    reasons.append("UI proof SLA breached in latest window")
if frontend_active:
    if not brand_checkpoint_md.strip():
        add_hard_gate("QUALITY_GATE_BLOCKED", "critical", brand_checkpoint_path)
        reasons.append("Missing frontend brand-fidelity checkpoint for active frontend lane")
    else:
        for label in [
            "Token reuse",
            "Background preserved",
            "Logo preserved",
            "No hardcoded visual primitives",
        ]:
            status = parse_pass_fail(brand_checkpoint_md, label)
            if status == "fail":
                add_hard_gate("QUALITY_GATE_BLOCKED", "critical", brand_checkpoint_path)
                reasons.append(f"Brand checkpoint failed: {label}")
            elif status is None:
                add_hard_gate("QUALITY_GATE_BLOCKED", "high", brand_checkpoint_path)
                reasons.append(f"Brand checkpoint missing status: {label}")
    if not visual_audit_checkpoint_md.strip():
        add_hard_gate("VISUAL_AUDIT_BLOCKED", "critical", visual_audit_checkpoint_path)
        reasons.append("Missing frontend visual-audit checkpoint for active frontend lane")
    elif screenshot_capture_decision is None:
        add_hard_gate("VISUAL_AUDIT_BLOCKED", "high", visual_audit_checkpoint_path)
        reasons.append("Visual audit checkpoint missing screenshot capture decision")
    elif screenshot_capture_decision == "pending":
        add_hard_gate("VISUAL_AUDIT_BLOCKED", "high", visual_audit_checkpoint_path)
        reasons.append("Visual audit checkpoint has pending screenshot capture decision")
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
            status = parse_pass_fail(visual_audit_checkpoint_md, label)
            if status == "fail":
                add_hard_gate("VISUAL_AUDIT_BLOCKED", "critical", visual_audit_checkpoint_path)
                reasons.append(f"Visual audit checkpoint failed: {label}")
            elif status is None:
                add_hard_gate("VISUAL_AUDIT_BLOCKED", "high", visual_audit_checkpoint_path)
                reasons.append(f"Visual audit checkpoint missing status: {label}")

integration_checkpoint_path = state_root / "workspace-frontend" / "contracts" / "integration_checkpoint.md"
integration_checkpoint_md = read_text(integration_checkpoint_path)
if cross_stack_active:
    if not integration_checkpoint_md.strip():
        add_hard_gate("QUALITY_GATE_BLOCKED", "high", integration_checkpoint_path)
        reasons.append("Missing integration checkpoint for active cross-stack window")
    else:
        for label in [
            "Existing style/token continuity",
            "Existing background + logo continuity",
            "Frontend visual audit continuity",
        ]:
            status = parse_pass_fail(integration_checkpoint_md, label)
            if status == "fail":
                add_hard_gate("QUALITY_GATE_BLOCKED", "critical", integration_checkpoint_path)
                reasons.append(f"Integration checkpoint failed: {label}")

global_score = round(
    (quality * 0.30 + brand_fidelity * 0.25 + risk * 0.20 + contract * 0.15 + cost * 0.10), 1
)
quality = round(quality, 1)
brand_fidelity = round(brand_fidelity, 1)
risk = round(risk, 1)
contract = round(contract, 1)
cost = round(cost, 1)

critical_gate_present = any(
    finding.get("severity") in {"high", "critical"} for finding in hard_gate_findings
)
threshold_failures = []
if quality < 75.0:
    threshold_failures.append(f"quality<{75}")
if brand_fidelity < 90.0:
    threshold_failures.append(f"brandFidelity<{90}")
if risk < 80.0:
    threshold_failures.append(f"risk<{80}")
if contract < 80.0:
    threshold_failures.append(f"contract<{80}")
if cost < 70.0:
    threshold_failures.append(f"cost<{70}")

if evidence_gap:
    decision = "BLOCKED"
    next_step = "Regenerate control-loop LATEST.json and rerun evaluator."
elif global_score < 60:
    decision = "ESCALATE"
    next_step = "Escalate to supervisor with one concrete recovery plan."
elif global_score < 75:
    decision = "BLOCKED"
    next_step = "Resolve blocking quality/contract issues, then rerun one bounded implementation cycle."
elif global_score < 85:
    decision = "RETRYING"
    next_step = "Trigger one retry cycle with explicit corrective brief and fresh proof artifacts."
else:
    decision = "DONE"
    next_step = "Continue autonomous execution and monitor next window."

if threshold_failures and decision in {"DONE", "RETRYING"}:
    decision = "BLOCKED"
    next_step = "Raise failing score dimensions above policy thresholds and rerun evaluator."
    reasons.append(f"Thresholds not met: {', '.join(threshold_failures)}")

if critical_gate_present and decision in {"DONE", "RETRYING"}:
    decision = "BLOCKED"
    next_step = "Resolve hard-gate findings before any further implementation."
    reasons.append("Hard-gate finding blocks DONE/RETRYING state.")

if not reasons:
    reasons.append("System operating within target thresholds.")

scorecard = {
    "schemaVersion": "evaluator.report.v2",
    "timestampUtc": datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "windowMinutes": window_minutes,
    "scores": {
        "quality": quality,
        "brandFidelity": brand_fidelity,
        "risk": risk,
        "contract": contract,
        "cost": cost,
        "global": global_score,
    },
    "decision": decision,
    "reasons": reasons[:8],
    "hardGateFindings": hard_gate_findings[:10],
    "nextStep": next_step,
    "signals": {
        "delegation_success_rate": delegation_success,
        "active_task_lane_count": active_task_lanes,
        "retry_rate": retry_rate,
        "stalled_task_count": stalled_count,
        "repo_determinism_failures": repo_fail,
        "build_loop_blocked_count": build_blocked,
        "research_gate_blocked_count": research_blocked,
        "approval_block_rate": approval_block_rate,
        "a2a_trace_unrecovered_failures_window": a2a_unrecovered,
        "a2a_trace_false_positive_proxy_rate_window": a2a_fp_proxy,
        "frontend_screenshot_required_window": frontend_screenshot_required_kpi,
        "screenshot_capture_decision": screenshot_capture_decision,
        "frontend_screenshot_required": frontend_screenshot_required,
        "ui_proof_sla_breaches_window": ui_proof_breach,
        "brand_fidelity_breaches_window": brand_fidelity_breaches,
        "visual_audit_breaches_window": visual_audit_breaches,
        "fresh_contract_hits": fresh_hits,
        "control_loop_latest_json_path": str(latest_control_json),
        "schema_path": str(schema_path),
        "runtimeSignals": signals,
    },
}

eval_dir = workspace_main / "control-loop" / "evaluator"
json_path = eval_dir / "latest.json"
md_path = eval_dir / "LATEST.md"
daily_path = eval_dir / f"{datetime.now(tz=timezone.utc).strftime('%Y-%m-%d')}.md"

json_path.write_text(json.dumps(scorecard, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

md = [
    f"# Evaluator Report ({scorecard['timestampUtc']})",
    "",
    "## Scores",
    f"- quality: {quality}",
    f"- brandFidelity: {brand_fidelity}",
    f"- risk: {risk}",
    f"- contract: {contract}",
    f"- cost: {cost}",
    f"- global: {global_score}",
    "",
    "## Decision",
    f"- {decision}",
    "",
    "## Hard Gate Findings",
]
if scorecard["hardGateFindings"]:
    for finding in scorecard["hardGateFindings"]:
        md.append(
            f"- {finding['code']} ({finding['severity']}) evidence={finding['evidence']}"
        )
else:
    md.append("- none")
md.extend(["", "## Reasons"])
md.extend([f"- {r}" for r in scorecard["reasons"]])
md.extend(["", "## Next Exact Step", f"- {next_step}", ""])
md_text = "\n".join(md)

md_path.write_text(md_text, encoding="utf-8")
existing = daily_path.read_text(encoding="utf-8") if daily_path.exists() else ""
with daily_path.open("w", encoding="utf-8") as fh:
    if existing.strip():
        fh.write(existing.rstrip() + "\n\n---\n\n")
    fh.write(md_text)

print(f"Wrote: {json_path}")
print(f"Wrote: {md_path}")
print(f"Wrote: {daily_path}")
PY

echo "Evaluator report generated."

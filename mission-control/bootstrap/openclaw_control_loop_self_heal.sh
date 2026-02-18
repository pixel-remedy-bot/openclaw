#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"
STALL_MINUTES="${STALL_MINUTES:-15}"
DRY_RUN="${DRY_RUN:-0}"
REFRESH_REPORTS="${REFRESH_REPORTS:-1}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$WORKSPACE_MAIN/control-loop/self-heal"

if [[ "$REFRESH_REPORTS" == "1" ]]; then
  "$SCRIPT_DIR/openclaw_control_loop_report.sh" >/dev/null
  if [[ -f "$SCRIPT_DIR/openclaw_policy_ranking.sh" ]]; then
    bash "$SCRIPT_DIR/openclaw_policy_ranking.sh" >/dev/null
  fi
  if [[ -f "$SCRIPT_DIR/openclaw_conflict_arbiter.sh" ]]; then
    bash "$SCRIPT_DIR/openclaw_conflict_arbiter.sh" >/dev/null
  fi
  if [[ -f "$SCRIPT_DIR/openclaw_kpi_dashboard.sh" ]]; then
    bash "$SCRIPT_DIR/openclaw_kpi_dashboard.sh" >/dev/null
  fi
  if [[ -x "$SCRIPT_DIR/openclaw_evaluator_report.sh" ]]; then
    "$SCRIPT_DIR/openclaw_evaluator_report.sh" >/dev/null
  fi
fi

python3 - "$STATE_ROOT" "$WORKSPACE_MAIN" "$SCRIPT_DIR" "$STALL_MINUTES" "$DRY_RUN" "$OPENCLAW_BIN" <<'PY'
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

state_root = Path(sys.argv[1]).expanduser()
workspace_main = Path(sys.argv[2]).expanduser()
script_dir = Path(sys.argv[3]).expanduser()
stall_minutes = max(1, int(sys.argv[4]))
dry_run = sys.argv[5] == "1"
openclaw_bin_hint = sys.argv[6].strip() if len(sys.argv) > 6 else "openclaw"

warn_cfg = {
    "delegation_success_rate": 95.0,
    "retry_rate": 20.0,
    "stalled_task_count": 0,
    "evaluator_global_score": 75.0,
    "acceptance_rate_24h": 60.0,
    "decision_latency_minutes_p50": 90.0,
    "recall_quality_score_24h": 70.0,
    "open_conflicts": 2,
    "regression_alarm_count": 1,
    "research_gate_blocked_count": 0,
    "repo_determinism_failures": 0,
    "build_loop_blocked_count": 0,
    "repo_selection_required_count": 2,
    "a2a_trace_delivery_failures_window_60m": 0,
    "a2a_trace_false_positive_proxy_rate_window_60m": 5.0,
    "ui_proof_sla_breaches_window_60m": 0,
}
crit_cfg = {
    "delegation_success_rate": 85.0,
    "retry_rate": 35.0,
    "stalled_task_count": 3,
    "evaluator_global_score": 60.0,
    "acceptance_rate_24h": 40.0,
    "decision_latency_minutes_p50": 180.0,
    "recall_quality_score_24h": 50.0,
    "open_conflicts": 5,
    "regression_alarm_count": 3,
    "research_gate_blocked_count": 2,
    "repo_determinism_failures": 2,
    "build_loop_blocked_count": 1,
    "repo_selection_required_count": 6,
    "a2a_trace_delivery_failures_window_60m": 2,
    "a2a_trace_false_positive_proxy_rate_window_60m": 15.0,
    "ui_proof_sla_breaches_window_60m": 1,
}


def run_cmd(cmd, env=None):
    if dry_run:
        return {"ok": True, "cmd": cmd, "dryRun": True}
    p = subprocess.run(
        cmd,
        text=True,
        capture_output=True,
        env=env,
        check=False,
    )
    return {
        "ok": p.returncode == 0,
        "cmd": cmd,
        "stdout": (p.stdout or "").strip(),
        "stderr": (p.stderr or "").strip(),
        "code": p.returncode,
    }


def resolve_openclaw_bin(cmd_hint: str):
    hint = (cmd_hint or "").strip() or "openclaw"
    if "/" in hint:
        p = Path(hint).expanduser()
        if p.exists() and os.access(p, os.X_OK):
            return str(p)
    resolved = shutil.which(hint)
    if resolved:
        return resolved
    fallback = [
        str(Path.home() / "Library/pnpm/openclaw"),
        "/opt/homebrew/bin/openclaw",
        "/usr/local/bin/openclaw",
        "/usr/bin/openclaw",
    ]
    for candidate in fallback:
        p = Path(candidate)
        if p.exists() and os.access(candidate, os.X_OK):
            return candidate
    return None


control_latest_json = workspace_main / "control-loop" / "LATEST.json"
eval_latest_json = workspace_main / "control-loop" / "evaluator" / "latest.json"
dashboard_latest_json = workspace_main / "control-loop" / "dashboard" / "LATEST.json"
metrics = {}
evidence_gap = []

if control_latest_json.exists():
    try:
        control = json.loads(control_latest_json.read_text(encoding="utf-8"))
        kpi = control.get("kpi", {}) if isinstance(control, dict) else {}
        if isinstance(kpi, dict):
            metrics.update(kpi)
    except Exception:
        evidence_gap.append("control_loop_json_parse_failed")
else:
    evidence_gap.append("control_loop_latest_json_missing")

if dashboard_latest_json.exists():
    try:
        dashboard = json.loads(dashboard_latest_json.read_text(encoding="utf-8"))
        dashboard_metrics = dashboard.get("metrics", {}) if isinstance(dashboard, dict) else {}
        if isinstance(dashboard_metrics, dict):
            metrics.update(dashboard_metrics)
    except Exception:
        evidence_gap.append("kpi_dashboard_json_parse_failed")
else:
    evidence_gap.append("kpi_dashboard_latest_json_missing")

delegation = metrics.get("delegation_success_rate")
retry = metrics.get("retry_rate")
stalled = metrics.get("stalled_task_count")
research_gate_blocked = metrics.get("research_gate_blocked_count")
repo_determinism_failures = metrics.get("repo_determinism_failures")
build_loop_blocked = metrics.get("build_loop_blocked_count")
repo_selection_required = metrics.get("repo_selection_required_count")
a2a_trace_delivery_failures = metrics.get("a2a_trace_delivery_failures_window_60m")
a2a_trace_fp_proxy = metrics.get("a2a_trace_false_positive_proxy_rate_window_60m")
ui_proof_sla_breaches = metrics.get("ui_proof_sla_breaches_window_60m")
acceptance_rate_24h = metrics.get("acceptance_rate_24h")
decision_latency_p50 = metrics.get("decision_latency_minutes_p50")
decision_count_24h = metrics.get("decision_count_24h")
recall_event_count_24h = metrics.get("recall_event_count_24h")
recall_quality_24h = metrics.get("recall_quality_score_24h")
open_conflicts = metrics.get("open_conflicts")
regression_alarm_count = metrics.get("regression_alarm_count")

required = [
    ("delegation_success_rate", delegation),
    ("retry_rate", retry),
    ("stalled_task_count", stalled),
    ("research_gate_blocked_count", research_gate_blocked),
    ("repo_determinism_failures", repo_determinism_failures),
    ("build_loop_blocked_count", build_loop_blocked),
    ("repo_selection_required_count", repo_selection_required),
    ("a2a_trace_delivery_failures_window_60m", a2a_trace_delivery_failures),
    ("a2a_trace_false_positive_proxy_rate_window_60m", a2a_trace_fp_proxy),
    ("ui_proof_sla_breaches_window_60m", ui_proof_sla_breaches),
    ("open_conflicts", open_conflicts),
    ("regression_alarm_count", regression_alarm_count),
]
for key, value in required:
    if not isinstance(value, (int, float)):
        evidence_gap.append(key)

eval_global = None
if eval_latest_json.exists():
    try:
        data = json.loads(eval_latest_json.read_text(encoding="utf-8"))
        eval_global = float(data.get("scores", {}).get("global"))
    except Exception:
        eval_global = None
if eval_global is None:
    evidence_gap.append("evaluator_global_score")

warn_hits = []
crit_hits = []


def apply_band(name, value):
    if not isinstance(value, (int, float)):
        return
    v = float(value)
    if name in (
        "delegation_success_rate",
        "evaluator_global_score",
        "acceptance_rate_24h",
        "recall_quality_score_24h",
    ):
        if v < crit_cfg[name]:
            crit_hits.append(f"{name}={v:.1f}")
        elif v < warn_cfg[name]:
            warn_hits.append(f"{name}={v:.1f}")
        return
    if name == "a2a_trace_false_positive_proxy_rate_window_60m":
        if v > crit_cfg[name]:
            crit_hits.append(f"{name}={v:.1f}%")
        elif v > warn_cfg[name]:
            warn_hits.append(f"{name}={v:.1f}%")
        return
    if name in ("retry_rate",):
        if v > crit_cfg[name]:
            crit_hits.append(f"{name}={v:.1f}%")
        elif v > warn_cfg[name]:
            warn_hits.append(f"{name}={v:.1f}%")
        return
    if name == "decision_latency_minutes_p50":
        if v > crit_cfg[name]:
            crit_hits.append(f"{name}={v:.1f}m")
        elif v > warn_cfg[name]:
            warn_hits.append(f"{name}={v:.1f}m")
        return
    if v >= crit_cfg[name]:
        crit_hits.append(f"{name}={int(v)}")
    elif v > warn_cfg[name]:
        warn_hits.append(f"{name}={int(v)}")


for key, value in required:
    apply_band(key, value)
apply_band("evaluator_global_score", eval_global)
if isinstance(decision_count_24h, (int, float)) and float(decision_count_24h) >= 5:
    apply_band("acceptance_rate_24h", acceptance_rate_24h)
if isinstance(decision_count_24h, (int, float)) and float(decision_count_24h) >= 3:
    apply_band("decision_latency_minutes_p50", decision_latency_p50)
if isinstance(recall_event_count_24h, (int, float)) and float(recall_event_count_24h) >= 3:
    apply_band("recall_quality_score_24h", recall_quality_24h)

actions = []
decision = "DONE"
next_step = "Keep loop running."

openclaw_bin = resolve_openclaw_bin(openclaw_bin_hint)
openclaw_ok = isinstance(openclaw_bin, str)

# Noise-aware escalation guard: if correlation graph suggests high false-positive probability,
# we downgrade one level and request telemetry tightening before paging operators.
fp_noise_high = isinstance(a2a_trace_fp_proxy, (int, float)) and float(a2a_trace_fp_proxy) > 5.0

if evidence_gap:
    decision = "BLOCKED"
    next_step = "Regenerate control-loop/evaluator/dashboard reports with fresh event windows."
else:
    if isinstance(stalled, (int, float)) and float(stalled) > 0:
        env = dict(os.environ)
        env["AUTO_WAKE"] = "1"
        env["STALL_MINUTES"] = str(stall_minutes)
        res = run_cmd([str(script_dir / "openclaw_control_loop_watchdog.sh")], env=env)
        actions.append({"type": "watchdog", "result": res})

    if crit_hits and not fp_noise_high:
        decision = "ESCALATE"
        next_step = "Main agent should reroute ownership and publish recovery ETA."
        if openclaw_ok:
            text = "CONTROL_LOOP_ESCALATE: critical KPI drift -> " + ", ".join(crit_hits[:4])
            res = run_cmd([openclaw_bin, "system", "event", "--mode", "next-heartbeat", "--text", text])
            actions.append({"type": "wake_escalate", "result": res})
    elif crit_hits or warn_hits:
        decision = "RETRYING"
        if fp_noise_high and crit_hits:
            next_step = "Reduce telemetry noise (false positives) before hard escalation; re-evaluate next window."
        else:
            next_step = "Apply remediation in affected lanes and reassess in next cycle."
        if openclaw_ok:
            text = "CONTROL_LOOP_REMEDIATION: KPI drift -> " + ", ".join((crit_hits + warn_hits)[:4])
            res = run_cmd([openclaw_bin, "system", "event", "--mode", "next-heartbeat", "--text", text])
            actions.append({"type": "wake_remediation", "result": res})

ts_utc = datetime.now(tz=timezone.utc)
report = {
    "schemaVersion": "self-heal.report.v2",
    "timestampUtc": ts_utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "decision": decision,
    "reasons": (
        ["EVIDENCE_GAP: " + ", ".join(evidence_gap)]
        if evidence_gap
        else (crit_hits or warn_hits or ["Healthy KPI window"])
    ),
    "metrics": {
        "delegation_success_rate": delegation,
        "retry_rate": retry,
        "stalled_task_count": stalled,
        "research_gate_blocked_count": research_gate_blocked,
        "repo_determinism_failures": repo_determinism_failures,
        "build_loop_blocked_count": build_loop_blocked,
        "repo_selection_required_count": repo_selection_required,
        "a2a_trace_delivery_failures_window_60m": a2a_trace_delivery_failures,
        "a2a_trace_false_positive_proxy_rate_window_60m": a2a_trace_fp_proxy,
        "ui_proof_sla_breaches_window_60m": ui_proof_sla_breaches,
        "decision_count_24h": decision_count_24h,
        "acceptance_rate_24h": acceptance_rate_24h,
        "decision_latency_minutes_p50": decision_latency_p50,
        "recall_event_count_24h": recall_event_count_24h,
        "recall_quality_score_24h": recall_quality_24h,
        "open_conflicts": open_conflicts,
        "regression_alarm_count": regression_alarm_count,
        "evaluator_global_score": eval_global,
    },
    "thresholds": {"warn": warn_cfg, "critical": crit_cfg},
    "actions": actions,
    "nextStep": next_step,
    "dryRun": dry_run,
}

out_dir = workspace_main / "control-loop" / "self-heal"
out_dir.mkdir(parents=True, exist_ok=True)
latest_json = out_dir / "latest.json"
latest_md = workspace_main / "control-loop" / "SELF_HEAL.md"
daily_md = out_dir / f"{ts_utc.strftime('%Y-%m-%d')}.md"

latest_json.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

md_lines = [
    f"# Self-Heal Report ({report['timestampUtc']})",
    "",
    f"- decision: {decision}",
    f"- delegation_success_rate: {delegation if delegation is not None else 'n/a'}",
    f"- retry_rate: {retry if retry is not None else 'n/a'}",
    f"- stalled_task_count: {int(stalled) if isinstance(stalled, (int, float)) else 'n/a'}",
    f"- evaluator_global_score: {eval_global if eval_global is not None else 'n/a'}",
    f"- research_gate_blocked_count: {int(research_gate_blocked) if isinstance(research_gate_blocked, (int, float)) else 'n/a'}",
    f"- repo_determinism_failures: {int(repo_determinism_failures) if isinstance(repo_determinism_failures, (int, float)) else 'n/a'}",
    f"- build_loop_blocked_count: {int(build_loop_blocked) if isinstance(build_loop_blocked, (int, float)) else 'n/a'}",
    f"- repo_selection_required_count: {int(repo_selection_required) if isinstance(repo_selection_required, (int, float)) else 'n/a'}",
    f"- a2a_trace_delivery_failures_window_60m: {int(a2a_trace_delivery_failures) if isinstance(a2a_trace_delivery_failures, (int, float)) else 'n/a'}",
    f"- a2a_trace_false_positive_proxy_rate_window_60m: {round(float(a2a_trace_fp_proxy),1) if isinstance(a2a_trace_fp_proxy, (int, float)) else 'n/a'}",
    f"- ui_proof_sla_breaches_window_60m: {int(ui_proof_sla_breaches) if isinstance(ui_proof_sla_breaches, (int, float)) else 'n/a'}",
    f"- decision_count_24h: {int(decision_count_24h) if isinstance(decision_count_24h, (int, float)) else 'n/a'}",
    f"- acceptance_rate_24h: {round(float(acceptance_rate_24h),1) if isinstance(acceptance_rate_24h, (int, float)) else 'n/a'}",
    f"- decision_latency_minutes_p50: {round(float(decision_latency_p50),1) if isinstance(decision_latency_p50, (int, float)) else 'n/a'}",
    f"- recall_event_count_24h: {int(recall_event_count_24h) if isinstance(recall_event_count_24h, (int, float)) else 'n/a'}",
    f"- recall_quality_score_24h: {round(float(recall_quality_24h),1) if isinstance(recall_quality_24h, (int, float)) else 'n/a'}",
    f"- open_conflicts: {int(open_conflicts) if isinstance(open_conflicts, (int, float)) else 'n/a'}",
    f"- regression_alarm_count: {int(regression_alarm_count) if isinstance(regression_alarm_count, (int, float)) else 'n/a'}",
    "",
    "## Reasons",
]
md_lines.extend([f"- {r}" for r in report["reasons"]])
md_lines.extend(["", "## Actions", f"- count: {len(actions)}"])
for a in actions:
    r = a.get("result", {})
    cmd = " ".join(r.get("cmd", []))
    status = "ok" if r.get("ok") else "failed"
    if r.get("dryRun"):
        status = "dry-run"
    md_lines.append(f"- {a.get('type')}: {status} :: {cmd}")
md_lines.extend(["", "## Next Exact Step", f"- {next_step}", ""])
md_text = "\n".join(md_lines)

latest_md.write_text(md_text, encoding="utf-8")
old = daily_md.read_text(encoding="utf-8") if daily_md.exists() else ""
with daily_md.open("w", encoding="utf-8") as fh:
    if old.strip():
        fh.write(old.rstrip() + "\n\n---\n\n")
    fh.write(md_text)

print(f"Wrote: {latest_json}")
print(f"Wrote: {latest_md}")
print(f"Wrote: {daily_md}")
PY

echo "Self-heal run complete."

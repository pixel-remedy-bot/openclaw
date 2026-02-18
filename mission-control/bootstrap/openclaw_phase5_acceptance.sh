#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$WORKSPACE_MAIN/control-loop/scale"
PLAYBOOK_SRC="$REPO_ROOT/mission-control/operations/phase5_operational_playbook.md"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3
mkdir -p "$OUT_DIR"

control_latest="$WORKSPACE_MAIN/control-loop/LATEST.md"
phase4_chaos="$WORKSPACE_MAIN/control-loop/hardening/CHAOS_LATEST.md"
phase4_policy="$WORKSPACE_MAIN/control-loop/hardening/POLICY_CONFORMANCE_LATEST.md"
phase4_security="$WORKSPACE_MAIN/control-loop/hardening/SECURITY_REVIEW_LATEST.md"
phase5_cost="$OUT_DIR/COST_TUNING_LATEST.md"
phase5_throughput="$OUT_DIR/THROUGHPUT_TUNING_LATEST.md"

ts="$(date -u +"%Y%m%dT%H%M%SZ")"
accept_md="$OUT_DIR/ACCEPTANCE_LATEST.md"
accept_json="$OUT_DIR/acceptance-$ts.json"
playbook_out="$OUT_DIR/PLAYBOOK_LATEST.md"

python3 - "$control_latest" "$phase4_chaos" "$phase4_policy" "$phase4_security" "$phase5_cost" "$phase5_throughput" "$accept_md" "$accept_json" <<'PY'
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    control_latest,
    phase4_chaos,
    phase4_policy,
    phase4_security,
    phase5_cost,
    phase5_throughput,
    accept_md,
    accept_json,
) = [Path(p).expanduser() for p in sys.argv[1:]]

def metric(path: Path, key: str):
    if not path.exists():
        return None
    text = path.read_text(encoding="utf-8")
    m = re.search(rf"{re.escape(key)}:\s*([0-9]+(?:\.[0-9]+)?)", text)
    if not m:
        return None
    return float(m.group(1))

def metric_any(path: Path, keys):
    for key in keys:
        value = metric(path, key)
        if value is not None:
            return value, key
    return None, None

def has(path: Path, fragment: str):
    return path.exists() and fragment in path.read_text(encoding="utf-8")

checks = []

checks.append(("phase4_chaos_green", has(phase4_chaos, "failed: 0")))
checks.append(("phase4_policy_green", has(phase4_policy, "failed: 0")))
checks.append(("phase4_security_green", has(phase4_security, "critical_findings: 0")))
checks.append(("phase5_cost_report_present", phase5_cost.exists()))
checks.append(("phase5_throughput_report_present", phase5_throughput.exists()))

delegation = metric(control_latest, "delegation_success_rate")
retry = metric(control_latest, "retry_rate")
repo_fail = metric(control_latest, "repo_determinism_failures")
build_blocked = metric(control_latest, "build_loop_blocked_count")
a2a_fail, a2a_fail_key = metric_any(
    control_latest,
    [
        "a2a_trace_delivery_failures_window_60m",
        "a2a_trace_delivery_failures_window_30m",
        "a2a_trace_delivery_failures_window_15m",
    ],
)
a2a_delivered, a2a_delivered_key = metric_any(
    control_latest,
    [
        "a2a_trace_delivered_window_60m",
        "a2a_trace_delivered_window_30m",
        "a2a_trace_delivered_window_15m",
    ],
)

checks.append(("delegation_success_rate_gte_95", delegation is not None and delegation >= 95.0))
checks.append(("retry_rate_lte_20", retry is not None and retry <= 20.0))
checks.append(("repo_determinism_failures_eq_0", repo_fail is not None and repo_fail == 0.0))
checks.append(("build_loop_blocked_eq_0", build_blocked is not None and build_blocked == 0.0))
a2a_transient_ok = (
    a2a_fail is not None
    and a2a_delivered is not None
    and a2a_fail <= 1.0
    and a2a_delivered >= 3.0
)
checks.append(
    (
        "a2a_trace_delivery_gate",
        (a2a_fail is not None and a2a_fail == 0.0) or a2a_transient_ok,
    )
)

passed = sum(1 for _, ok in checks if ok)
failed = len(checks) - passed
verdict = "PASS" if failed == 0 else "CONDITIONAL"

now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
md = []
md.append(f"# Phase 5 Final Acceptance ({now})")
md.append("")
md.append(f"- verdict: {verdict}")
md.append(f"- passed: {passed}/{len(checks)}")
md.append("")
md.append("## Gate Checks")
for name, ok in checks:
    md.append(f"- {name}: {'PASS' if ok else 'FAIL'}")
md.append("")
md.append("## Runtime Metrics")
md.append(f"- delegation_success_rate: {delegation}")
md.append(f"- retry_rate: {retry}")
md.append(f"- repo_determinism_failures: {repo_fail}")
md.append(f"- build_loop_blocked_count: {build_blocked}")
md.append(f"- {a2a_fail_key or 'a2a_trace_delivery_failures_window_*'}: {a2a_fail}")
md.append(f"- {a2a_delivered_key or 'a2a_trace_delivered_window_*'}: {a2a_delivered}")
md.append("")
md.append("## Next Step")
if verdict == "PASS":
    md.append("- Promote phase 5 profile to standard operations.")
else:
    md.append("- Resolve failing checks and rerun acceptance.")
if a2a_transient_ok and not (a2a_fail == 0.0):
    md.append("- Transient A2A trace failure tolerated (delivery volume remains healthy).")

accept_md.write_text("\n".join(md) + "\n", encoding="utf-8")
accept_json.write_text(
    json.dumps(
        {
            "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
            "verdict": verdict,
            "passed": passed,
            "total": len(checks),
            "checks": [{"name": n, "ok": ok} for n, ok in checks],
            "metrics": {
                "delegation_success_rate": delegation,
                "retry_rate": retry,
                "repo_determinism_failures": repo_fail,
                "build_loop_blocked_count": build_blocked,
                "a2a_trace_delivery_failures_window_60m": a2a_fail,
                "a2a_trace_delivered_window_60m": a2a_delivered,
                "a2a_trace_delivery_failures_metric_key": a2a_fail_key,
                "a2a_trace_delivered_metric_key": a2a_delivered_key,
                "a2a_transient_ok": a2a_transient_ok,
            },
        },
        indent=2,
    )
    + "\n",
    encoding="utf-8",
)

print(accept_md)
print(accept_json)
PY

if [[ -f "$PLAYBOOK_SRC" ]]; then
  cp "$PLAYBOOK_SRC" "$playbook_out"
fi

echo "Acceptance report: $accept_md"
echo "Playbook: $playbook_out"

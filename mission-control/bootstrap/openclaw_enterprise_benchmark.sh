#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$WORKSPACE_MAIN/control-loop/benchmark"
TARGETS_FILE="${TARGETS_FILE:-$REPO_ROOT/mission-control/benchmarks/enterprise_reference_targets.json}"
WINDOW_MINUTES="${WINDOW_MINUTES:-15}"
SAMPLE_RUNS="${SAMPLE_RUNS:-3}"
QUEUE_BURST_EVENTS="${QUEUE_BURST_EVENTS:-12}"
A2A_PROBE_RUN="${A2A_PROBE_RUN:-1}"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd "$OPENCLAW_BIN"
require_cmd python3
require_cmd rg

mkdir -p "$OUT_DIR"

timestamp="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/ENTERPRISE_BENCHMARK_LATEST.md"
report_json="$OUT_DIR/enterprise-benchmark-$timestamp.json"
samples_file="$(mktemp)"
events_file="$(mktemp)"

cleanup() {
  rm -f "$samples_file" "$events_file"
}
trap cleanup EXIT

ack_ok=0
ack_total=0
for i in $(seq 1 "$SAMPLE_RUNS"); do
  token="BENCH_ACK_${timestamp}_${i}"
  start_s="$(date +%s)"
  set +e
  out="$($OPENCLAW_BIN agent --agent main --message "Reply exactly: ${token}" --thinking low --json 2>&1)"
  rc=$?
  set -e
  end_s="$(date +%s)"
  latency_s="$((end_s - start_s))"
  ack_total=$((ack_total + 1))
  status="fail"
  if [[ "$rc" -eq 0 ]] && echo "$out" | rg -q "$token"; then
    ack_ok=$((ack_ok + 1))
    status="pass"
  fi
  {
    echo "sample=$i"
    echo "status=$status"
    echo "latency_s=$latency_s"
    echo "---"
  } >>"$samples_file"
done

event_ok=0
event_total=0
for i in $(seq 1 "$QUEUE_BURST_EVENTS"); do
  event_total=$((event_total + 1))
  if "$OPENCLAW_BIN" system event --mode next-heartbeat --text "BENCH_QUEUE_${timestamp}_${i}" >/dev/null 2>&1; then
    event_ok=$((event_ok + 1))
  fi
done
echo "event_total=$event_total" >>"$events_file"
echo "event_ok=$event_ok" >>"$events_file"

a2a_probe_status="skipped"
if [[ "$A2A_PROBE_RUN" == "1" ]]; then
  probe_token="BENCH_A2A_DONE_${timestamp}"
  set +e
  probe_out="$($OPENCLAW_BIN agent --agent main --message "Run sessions_spawn for backend with prompt 'Reply exactly: BENCH_A2A_CHILD_${timestamp}'. After completion reply exactly: ${probe_token}" --thinking low --json 2>&1)"
  probe_rc=$?
  set -e
  if [[ "$probe_rc" -eq 0 ]] && echo "$probe_out" | rg -q "$probe_token"; then
    a2a_probe_status="pass"
  else
    a2a_probe_status="fail"
  fi
fi
echo "a2a_probe_status=$a2a_probe_status" >>"$events_file"

WINDOW_MINUTES="$WINDOW_MINUTES" "$REPO_ROOT/mission-control/bootstrap/openclaw_control_loop_report.sh" >/dev/null
control_latest="$WORKSPACE_MAIN/control-loop/LATEST.md"
cron_json="$($OPENCLAW_BIN cron list --json)"

python3 - "$TARGETS_FILE" "$control_latest" "$samples_file" "$events_file" "$cron_json" "$WINDOW_MINUTES" "$report_md" "$report_json" <<'PY'
import json
import math
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

(
    targets_path,
    control_path,
    samples_path,
    events_path,
    cron_json_raw,
    window_minutes,
    report_md,
    report_json,
) = sys.argv[1:]

targets = json.loads(Path(targets_path).read_text(encoding="utf-8")).get("targets", {})
control_text = Path(control_path).read_text(encoding="utf-8") if Path(control_path).exists() else ""
cron_data = json.loads(cron_json_raw)
window_minutes = int(window_minutes)

def metric(text: str, key: str):
    m = re.search(rf"{re.escape(key)}:\s*([0-9]+(?:\.[0-9]+)?)", text)
    return float(m.group(1)) if m else None

def metric_any(text: str, keys):
    for key in keys:
        value = metric(text, key)
        if value is not None:
            return value, key
    return None, None

def parse_samples(path: Path):
    raw = path.read_text(encoding="utf-8").strip()
    blocks = [b.strip() for b in raw.split("---") if b.strip()]
    rows = []
    for b in blocks:
        row = {}
        for line in b.splitlines():
            if "=" not in line:
                continue
            k, v = line.split("=", 1)
            row[k.strip()] = v.strip()
        rows.append(row)
    return rows

def parse_events(path: Path):
    out = {"event_total": 0, "event_ok": 0, "a2a_probe_status": "unknown"}
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k in out:
            if k in {"event_total", "event_ok"}:
                out[k] = int(v.strip())
            else:
                out[k] = v.strip()
    return out

def p95(values):
    if not values:
        return None
    arr = sorted(values)
    idx = max(0, math.ceil(0.95 * len(arr)) - 1)
    return float(arr[idx])

def runs_per_hour(expr: str):
    minute = expr.split(" ", 1)[0].strip()
    if minute.startswith("*/"):
        step = int(minute[2:])
        return 60 // max(1, step)
    if minute == "*":
        return 60
    return len([x for x in minute.split(",") if x.strip()])

samples = parse_samples(Path(samples_path))
events = parse_events(Path(events_path))
ack_total = len(samples)
ack_ok = sum(1 for r in samples if r.get("status") == "pass")
ack_rate = 100.0 if ack_total == 0 else (ack_ok / ack_total) * 100.0
latencies = [int(r.get("latency_s", "0")) for r in samples if r.get("latency_s", "0").isdigit()]
ack_p95 = p95(latencies)

event_total = events["event_total"]
event_ok = events["event_ok"]
event_rate = 100.0 if event_total == 0 else (event_ok / event_total) * 100.0

delegation = metric(control_text, "delegation_success_rate")
mode_declared_rate = metric(control_text, "mode_declared_rate")
retry = metric(control_text, "retry_rate")
repo_fail = metric(control_text, "repo_determinism_failures")
build_blocked = metric(control_text, "build_loop_blocked_count")
verification_local_evidence_compliance_rate, verification_local_evidence_compliance_key = metric_any(
    control_text,
    [
        f"verification_local_evidence_compliance_rate_window_{window_minutes}m",
        "verification_local_evidence_compliance_rate_window_15m",
        "verification_local_evidence_compliance_rate_window_60m",
    ],
)
verification_acceptance_coverage_rate, verification_acceptance_coverage_key = metric_any(
    control_text,
    [
        f"verification_acceptance_coverage_rate_window_{window_minutes}m",
        "verification_acceptance_coverage_rate_window_15m",
        "verification_acceptance_coverage_rate_window_60m",
    ],
)
verification_evidence_ref_coverage_rate, verification_evidence_ref_coverage_key = metric_any(
    control_text,
    [
        f"verification_evidence_ref_coverage_rate_window_{window_minutes}m",
        "verification_evidence_ref_coverage_rate_window_15m",
        "verification_evidence_ref_coverage_rate_window_60m",
    ],
)

a2a_fail, a2a_fail_key = metric_any(
    control_text,
    [
        f"a2a_trace_delivery_failures_window_{window_minutes}m",
        "a2a_trace_delivery_failures_window_15m",
        "a2a_trace_delivery_failures_window_60m",
    ],
)
a2a_delivered, a2a_delivered_key = metric_any(
    control_text,
    [
        f"a2a_trace_delivered_window_{window_minutes}m",
        "a2a_trace_delivered_window_15m",
        "a2a_trace_delivered_window_60m",
    ],
)

heartbeats = {"mc-main-heartbeat", "mc-backend-heartbeat", "mc-frontend-heartbeat"}
heartbeat_rph = 0
for j in cron_data.get("jobs", []):
    if not isinstance(j, dict):
        continue
    if str(j.get("name", "")) not in heartbeats:
        continue
    sched = j.get("schedule") or {}
    expr = sched.get("expr") if isinstance(sched, dict) else None
    if isinstance(expr, str):
        heartbeat_rph += runs_per_hour(expr)

checks = [
    ("delegation_success_rate", delegation, ">=", targets.get("delegation_success_rate_min")),
    ("mode_declared_rate", mode_declared_rate, ">=", targets.get("mode_declared_rate_min")),
    ("retry_rate", retry, "<=", targets.get("retry_rate_max")),
    ("repo_determinism_failures", repo_fail, "<=", targets.get("repo_determinism_failures_max")),
    ("build_loop_blocked_count", build_blocked, "<=", targets.get("build_loop_blocked_count_max")),
    ("a2a_trace_delivery_failures", a2a_fail, "<=", targets.get("a2a_trace_delivery_failures_max")),
    ("a2a_trace_delivered", a2a_delivered, ">=", targets.get("a2a_trace_delivered_min")),
    (
        "verification_local_evidence_compliance_rate",
        verification_local_evidence_compliance_rate,
        ">=",
        targets.get("verification_local_evidence_compliance_rate_min"),
    ),
    (
        "verification_acceptance_coverage_rate",
        verification_acceptance_coverage_rate,
        ">=",
        targets.get("verification_acceptance_coverage_rate_min"),
    ),
    (
        "verification_evidence_ref_coverage_rate",
        verification_evidence_ref_coverage_rate,
        ">=",
        targets.get("verification_evidence_ref_coverage_rate_min"),
    ),
    ("heartbeat_runs_per_hour", float(heartbeat_rph), "<=", targets.get("heartbeat_runs_per_hour_max")),
    ("ack_success_rate", ack_rate, ">=", targets.get("ack_success_rate_min")),
    ("ack_p95_latency_s", ack_p95, "<=", targets.get("ack_p95_latency_s_max")),
    ("queue_burst_submit_success_rate", event_rate, ">=", targets.get("queue_burst_submit_success_rate_min")),
]

def evaluate(value, op, target):
    if value is None or target is None:
        return False
    if op == ">=":
        return value >= target
    return value <= target

results = []
for name, value, op, target in checks:
    ok = evaluate(value, op, target)
    results.append({"name": name, "value": value, "op": op, "target": target, "ok": ok})

passed = sum(1 for r in results if r["ok"])
total = len(results)
score = round((passed / total) * 100, 1) if total else 0.0
verdict = "PASS" if passed == total else "CONDITIONAL"

now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
md = []
md.append(f"# Enterprise Benchmark ({now})")
md.append("")
md.append(f"- profile: {targets.get('profile', 'enterprise-reference-v1')}")
md.append(f"- verdict: {verdict}")
md.append(f"- score: {score}% ({passed}/{total})")
md.append("")
md.append("## KPI Checks")
for r in results:
    md.append(f"- {r['name']}: {r['value']} {r['op']} {r['target']} -> {'PASS' if r['ok'] else 'FAIL'}")
md.append("")
md.append("## Workload")
md.append(f"- ack_samples: {ack_ok}/{ack_total} pass, p95={ack_p95}s")
md.append(f"- queue_burst_submit: {event_ok}/{event_total} ({event_rate:.1f}%)")
md.append(f"- heartbeat_runs_per_hour: {heartbeat_rph}")
md.append(f"- a2a_probe_status: {events.get('a2a_probe_status')}")
md.append(f"- a2a_metric_keys: fail={a2a_fail_key}, delivered={a2a_delivered_key}")
md.append(
    f"- verification_metric_keys: local={verification_local_evidence_compliance_key}, acceptance={verification_acceptance_coverage_key}, evidenceRefs={verification_evidence_ref_coverage_key}"
)
md.append("")
md.append("## Next Step")
if verdict == "PASS":
    md.append("- Benchmark gate satisfied against enterprise reference targets.")
else:
    md.append("- Tune failing KPI(s) and rerun benchmark.")

Path(report_md).write_text("\n".join(md) + "\n", encoding="utf-8")
Path(report_json).write_text(
    json.dumps(
        {
            "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
            "verdict": verdict,
            "score": score,
            "passed": passed,
            "total": total,
            "results": results,
            "workload": {
                "ackOk": ack_ok,
                "ackTotal": ack_total,
                "ackP95LatencyS": ack_p95,
                "queueEventOk": event_ok,
                "queueEventTotal": event_total,
                "queueSuccessRate": event_rate,
                "heartbeatRunsPerHour": heartbeat_rph,
                "a2aProbeStatus": events.get("a2a_probe_status"),
                "a2aFailMetricKey": a2a_fail_key,
                "a2aDeliveredMetricKey": a2a_delivered_key,
                "verificationLocalEvidenceComplianceRate": verification_local_evidence_compliance_rate,
                "verificationAcceptanceCoverageRate": verification_acceptance_coverage_rate,
                "verificationEvidenceRefCoverageRate": verification_evidence_ref_coverage_rate,
                "verificationLocalEvidenceMetricKey": verification_local_evidence_compliance_key,
                "verificationAcceptanceMetricKey": verification_acceptance_coverage_key,
                "verificationEvidenceRefMetricKey": verification_evidence_ref_coverage_key,
            },
        },
        indent=2,
    )
    + "\n",
    encoding="utf-8",
)

print(report_md)
print(report_json)
PY

echo "Enterprise benchmark report: $report_md"

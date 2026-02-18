#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SHARED_DIR="${SHARED_DIR:-$WORKSPACE_MAIN/shared}"
WINDOW_HOURS="${WINDOW_HOURS:-24}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3
mkdir -p "$WORKSPACE_MAIN/control-loop/dashboard"
mkdir -p "$SHARED_DIR/events"

python3 - "$WORKSPACE_MAIN" "$SHARED_DIR" "$WINDOW_HOURS" <<'PY'
import hashlib
import json
import math
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from statistics import median
from typing import Any, Optional

workspace_main = Path(sys.argv[1]).expanduser()
shared_dir = Path(sys.argv[2]).expanduser()
window_hours = max(1, int(sys.argv[3]))
window_ms = window_hours * 60 * 60 * 1000

control_latest_path = workspace_main / "control-loop" / "LATEST.json"
dashboard_dir = workspace_main / "control-loop" / "dashboard"
history_path = dashboard_dir / "kpi-history.jsonl"
latest_json_path = dashboard_dir / "LATEST.json"
latest_md_path = dashboard_dir / "LATEST.md"

events_dir = shared_dir / "events"
decision_events_path = events_dir / "decision-events.jsonl"
priority_events_path = events_dir / "priority-events.jsonl"
signal_events_path = events_dir / "signal-events.jsonl"
recall_events_path = events_dir / "recall-events.jsonl"
regression_events_path = events_dir / "regression-events.jsonl"
conflict_snapshot_path = shared_dir / "CONFLICT_ARBITER.json"


def parse_ts(value: Any) -> Optional[int]:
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
        pass
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::(\d{2}))?\s+UTC$", text)
    if m:
        year, month, day, hour, minute, second = m.groups()
        second_val = int(second) if second is not None else 0
        try:
            dt = datetime(
                int(year),
                int(month),
                int(day),
                int(hour),
                int(minute),
                second_val,
                tzinfo=timezone.utc,
            )
            return int(dt.timestamp() * 1000)
        except Exception:
            return None
    return None


def read_json(path: Path, fallback: Any) -> Any:
    if not path.exists():
        return fallback
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return fallback


def read_jsonl(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    rows: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        raw = line.strip()
        if not raw:
            continue
        try:
            payload = json.loads(raw)
        except Exception:
            continue
        if isinstance(payload, dict):
            rows.append(payload)
    return rows


def percentile(values: list[float], pct: float) -> Optional[float]:
    if not values:
        return None
    xs = sorted(values)
    if len(xs) == 1:
        return float(xs[0])
    rank = max(0.0, min(1.0, pct)) * (len(xs) - 1)
    lo = int(math.floor(rank))
    hi = int(math.ceil(rank))
    if lo == hi:
        return float(xs[lo])
    frac = rank - lo
    return float(xs[lo] + (xs[hi] - xs[lo]) * frac)


now = datetime.now(tz=timezone.utc)
now_ms = int(now.timestamp() * 1000)
window_start_ms = now_ms - window_ms

control_payload = read_json(control_latest_path, {})
control_kpi = control_payload.get("kpi", {}) if isinstance(control_payload, dict) else {}
if not isinstance(control_kpi, dict):
    control_kpi = {}

decision_rows = read_jsonl(decision_events_path)
priority_rows = read_jsonl(priority_events_path)
signal_rows = read_jsonl(signal_events_path)
recall_rows = read_jsonl(recall_events_path)
conflict_payload = read_json(conflict_snapshot_path, {"openConflictCount": 0})

positive = {"approve", "approved_with_feedback", "send"}
negative = {"reject", "skip"}

recent_decisions: list[dict[str, Any]] = []
for row in decision_rows:
    ts = (
        parse_ts(row.get("decisionTimestampUtc"))
        or parse_ts(row.get("decisionTimestamp"))
        or parse_ts(row.get("timestampUtc"))
    )
    if not isinstance(ts, int) or ts < window_start_ms:
        continue
    recent_decisions.append({"ts": ts, "decision": str(row.get("decision", "")).strip().lower()})

decision_count = len(recent_decisions)
accepted_count = sum(1 for row in recent_decisions if row["decision"] in positive)
rejected_count = sum(1 for row in recent_decisions if row["decision"] in negative)
acceptance_rate = (accepted_count / decision_count) * 100.0 if decision_count > 0 else None

reference_ts: list[int] = []
for row in priority_rows:
    event_type = str(row.get("eventType", "")).strip().lower()
    if event_type not in {"priority_changed", "priority_cleared"}:
        continue
    ts = parse_ts(row.get("timestampUtc"))
    if isinstance(ts, int) and ts >= window_start_ms:
        reference_ts.append(ts)
for row in signal_rows:
    ts = parse_ts(row.get("timestampUtc"))
    if isinstance(ts, int) and ts >= window_start_ms:
        reference_ts.append(ts)
reference_ts.sort()

latencies_minutes: list[float] = []
if reference_ts:
    for row in recent_decisions:
        ts = int(row["ts"])
        prior_refs = [r for r in reference_ts if r <= ts]
        if not prior_refs:
            continue
        ref = prior_refs[-1]
        latency_min = max(0.0, (ts - ref) / 60_000.0)
        latencies_minutes.append(latency_min)

latency_p50 = percentile(latencies_minutes, 0.50)
latency_p90 = percentile(latencies_minutes, 0.90)

recent_recalls: list[float] = []
for row in recall_rows:
    ts = parse_ts(row.get("timestampUtc"))
    if not isinstance(ts, int) or ts < window_start_ms:
        continue
    if row.get("eventType") != "compaction_rehydration_enqueued":
        continue
    quality = row.get("continuityScore")
    if isinstance(quality, (int, float)):
        recent_recalls.append(float(quality) * 100.0)
recall_quality = (sum(recent_recalls) / len(recent_recalls)) if recent_recalls else None

open_conflicts = 0
if isinstance(conflict_payload, dict):
    raw_open = conflict_payload.get("openConflictCount")
    if isinstance(raw_open, (int, float)):
        open_conflicts = int(raw_open)

metrics: dict[str, Any] = {
  "acceptance_rate_24h": round(acceptance_rate, 2) if acceptance_rate is not None else None,
  "decision_count_24h": decision_count,
  "accepted_count_24h": accepted_count,
  "rejected_count_24h": rejected_count,
  "latency_sample_count_24h": len(latencies_minutes),
  "decision_latency_minutes_p50": round(latency_p50, 2) if latency_p50 is not None else None,
  "decision_latency_minutes_p90": round(latency_p90, 2) if latency_p90 is not None else None,
  "recall_event_count_24h": len(recent_recalls),
  "recall_quality_score_24h": round(recall_quality, 2) if recall_quality is not None else None,
  "open_conflicts": open_conflicts,
}
for key, value in control_kpi.items():
    if isinstance(value, (int, float)):
        metrics[str(key)] = float(value)

history = read_jsonl(history_path)
numeric_history: dict[str, list[float]] = {}
for row in history[-48:]:
    row_metrics = row.get("metrics")
    if not isinstance(row_metrics, dict):
        continue
    for key, value in row_metrics.items():
        if isinstance(value, (int, float)):
            numeric_history.setdefault(key, []).append(float(value))

alarm_specs = [
    {"key": "acceptance_rate_24h", "direction": "up", "warn_drop_abs": 8.0, "crit_drop_abs": 15.0},
    {"key": "recall_quality_score_24h", "direction": "up", "warn_drop_abs": 10.0, "crit_drop_abs": 20.0},
    {"key": "decision_latency_minutes_p50", "direction": "down", "warn_rise_pct": 25.0, "crit_rise_pct": 60.0},
    {"key": "decision_latency_minutes_p90", "direction": "down", "warn_rise_pct": 25.0, "crit_rise_pct": 60.0},
    {"key": "delegation_success_rate", "direction": "up", "warn_drop_abs": 3.0, "crit_drop_abs": 8.0},
    {"key": "retry_rate", "direction": "down", "warn_rise_abs": 5.0, "crit_rise_abs": 12.0},
    {"key": "approval_block_rate", "direction": "down", "warn_rise_abs": 5.0, "crit_rise_abs": 12.0},
    {"key": "stalled_task_count", "direction": "down", "warn_rise_abs": 1.0, "crit_rise_abs": 3.0},
]

alarms: list[dict[str, Any]] = []
for spec in alarm_specs:
    key = str(spec["key"])
    current = metrics.get(key)
    if not isinstance(current, (int, float)):
        continue
    baseline_samples = numeric_history.get(key, [])
    if len(baseline_samples) < 6:
        continue
    base = float(median(baseline_samples[-12:]))
    severity = None
    if spec["direction"] == "up":
        drop = base - float(current)
        crit = float(spec.get("crit_drop_abs", 1e9))
        warn = float(spec.get("warn_drop_abs", 1e9))
        if drop >= crit:
            severity = "critical"
        elif drop >= warn:
            severity = "warning"
    else:
        rise_abs = float(current) - base
        crit_abs = spec.get("crit_rise_abs")
        warn_abs = spec.get("warn_rise_abs")
        crit_pct = spec.get("crit_rise_pct")
        warn_pct = spec.get("warn_rise_pct")
        crit_hit = False
        warn_hit = False
        if isinstance(crit_abs, (int, float)) and rise_abs >= float(crit_abs):
            crit_hit = True
        if isinstance(warn_abs, (int, float)) and rise_abs >= float(warn_abs):
            warn_hit = True
        if base > 0:
            rise_pct = (rise_abs / base) * 100.0
            if isinstance(crit_pct, (int, float)) and rise_pct >= float(crit_pct):
                crit_hit = True
            if isinstance(warn_pct, (int, float)) and rise_pct >= float(warn_pct):
                warn_hit = True
        if crit_hit:
            severity = "critical"
        elif warn_hit:
            severity = "warning"
    if severity:
        alarms.append(
            {
                "code": f"REGRESSION_{key.upper()}",
                "severity": severity,
                "metric": key,
                "current": round(float(current), 3),
                "baseline": round(base, 3),
            }
        )

for key, value in metrics.items():
    if not isinstance(value, (int, float)):
        continue
    if key.startswith("brand_fidelity_breaches_window_") and float(value) > 0:
        alarms.append(
            {
                "code": "QUALITY_GATE_BRAND_FIDELITY",
                "severity": "critical",
                "metric": key,
                "current": round(float(value), 3),
                "baseline": 0.0,
            }
        )
    if key.startswith("visual_audit_breaches_window_") and float(value) > 0:
        alarms.append(
            {
                "code": "QUALITY_GATE_VISUAL_AUDIT",
                "severity": "critical",
                "metric": key,
                "current": round(float(value), 3),
                "baseline": 0.0,
            }
        )

snapshot = {
  "timestampUtc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
  "windowHours": window_hours,
  "metrics": metrics,
  "alarms": alarms,
}
metrics["regression_alarm_count"] = len(alarms)
snapshot["metrics"] = metrics

history_path.parent.mkdir(parents=True, exist_ok=True)
with history_path.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(snapshot, ensure_ascii=False) + "\n")

latest_payload = {
    "schemaVersion": "mission-control.kpi-dashboard.v1",
    "generatedAtUtc": snapshot["timestampUtc"],
    "windowHours": window_hours,
    "metrics": metrics,
    "alarms": alarms,
    "historyPoints": len(history) + 1,
}
latest_json_path.write_text(
    json.dumps(latest_payload, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
)

lines = [
    "# KPI DASHBOARD",
    "",
    "## Last update (UTC)",
    f"- {snapshot['timestampUtc']}",
    "",
    "## Metrics",
]
for key, value in metrics.items():
    lines.append(f"- {key}: {value if value is not None else 'n/a'}")

lines.extend(["", "## Regression alarms"])
if alarms:
    for alarm in alarms:
        lines.append(
            f"- [{alarm['severity']}] {alarm['code']} current={alarm['current']} baseline={alarm['baseline']}"
        )
else:
    lines.append("- none")
lines.append("")
latest_md_path.write_text("\n".join(lines), encoding="utf-8")

existing_ids: set[str] = set()
for row in read_jsonl(regression_events_path):
    event_id = row.get("eventId")
    if isinstance(event_id, str) and event_id:
        existing_ids.add(event_id)

with regression_events_path.open("a", encoding="utf-8") as fh:
    for alarm in alarms:
        key = f"{snapshot['timestampUtc']}:{alarm['code']}:{alarm['severity']}"
        event_id = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
        if event_id in existing_ids:
            continue
        event = {
            "schemaVersion": "mission-control.event.v1",
            "eventType": "kpi_regression_alarm",
            "eventId": event_id,
            "timestampUtc": snapshot["timestampUtc"],
            "source": "openclaw_kpi_dashboard.sh",
            "metric": alarm["metric"],
            "severity": alarm["severity"],
            "current": alarm["current"],
            "baseline": alarm["baseline"],
            "code": alarm["code"],
        }
        fh.write(json.dumps(event, ensure_ascii=False) + "\n")
        existing_ids.add(event_id)

print(f"Wrote: {latest_json_path}")
print(f"Wrote: {latest_md_path}")
print(f"Updated: {history_path}")
print(f"Updated: {regression_events_path}")
PY

echo "KPI dashboard refreshed."

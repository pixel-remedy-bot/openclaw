#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
MAIN_WORKSPACE="${MAIN_WORKSPACE:-$STATE_ROOT/workspace}"
SHARED_DIR="${SHARED_DIR:-$MAIN_WORKSPACE/shared}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3
mkdir -p "$SHARED_DIR/events"

python3 - "$SHARED_DIR" <<'PY'
import hashlib
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

shared_dir = Path(sys.argv[1]).expanduser()
events_dir = shared_dir / "events"
team_sync_path = shared_dir / "TEAM_SYNC.md"
signals_path = shared_dir / "CROSS_SIGNALS.json"
ranking_path = shared_dir / "POLICY_RANKING.json"
decision_events_path = events_dir / "decision-events.jsonl"
priority_events_path = events_dir / "priority-events.jsonl"
conflict_events_path = events_dir / "conflict-events.jsonl"
out_json_path = shared_dir / "CONFLICT_ARBITER.json"
out_md_path = shared_dir / "CONFLICT_ARBITER.md"
out_decisions_path = shared_dir / "ARBITER_DECISIONS.md"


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
    out: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        raw = line.strip()
        if not raw:
            continue
        try:
            payload = json.loads(raw)
        except Exception:
            continue
        if isinstance(payload, dict):
            out.append(payload)
    return out


def parse_lane_snapshot(text: str) -> dict[str, str]:
    statuses: dict[str, str] = {}
    in_lane_section = False
    for raw in text.splitlines():
        line = raw.strip()
        if line.lower().startswith("## lane snapshot"):
            in_lane_section = True
            continue
        if in_lane_section and line.startswith("## "):
            break
        if not in_lane_section:
            continue
        m = re.match(r"^-\s*([a-z0-9_-]+)\s*:\s*(.+)$", line, flags=re.I)
        if not m:
            continue
        statuses[m.group(1).strip().lower()] = m.group(2).strip()
    return statuses


def is_blocked(status: str) -> bool:
    lowered = status.strip().lower()
    return lowered.startswith("blocker:") or lowered.startswith("blocked:")


def lane_acceptance(rows: list[dict[str, Any]], window_start_ms: int) -> dict[str, dict[str, int]]:
    positive = {"approve", "approved_with_feedback", "send"}
    negative = {"reject", "skip"}
    out: dict[str, dict[str, int]] = {}
    for row in rows:
        ts = (
            parse_ts(row.get("decisionTimestampUtc"))
            or parse_ts(row.get("decisionTimestamp"))
            or parse_ts(row.get("timestampUtc"))
        )
        if not isinstance(ts, int) or ts < window_start_ms:
            continue
        lane = str(row.get("lane", "main")).strip().lower() or "main"
        decision = str(row.get("decision", "")).strip().lower()
        bucket = out.setdefault(lane, {"total": 0, "positive": 0, "negative": 0})
        bucket["total"] += 1
        if decision in positive:
            bucket["positive"] += 1
        elif decision in negative:
            bucket["negative"] += 1
    return out


now = datetime.now(tz=timezone.utc)
now_ms = int(now.timestamp() * 1000)
day_ago_ms = now_ms - 24 * 60 * 60 * 1000

team_sync_raw = team_sync_path.read_text(encoding="utf-8") if team_sync_path.exists() else ""
lane_status = parse_lane_snapshot(team_sync_raw)
blocked_lanes = sorted([lane for lane, status in lane_status.items() if is_blocked(status)])

signals_payload = read_json(signals_path, {"signals": []})
signals = signals_payload.get("signals", []) if isinstance(signals_payload, dict) else []
amplified = [s for s in signals if isinstance(s, dict) and bool(s.get("amplified"))]

ranking_payload = read_json(ranking_path, {"policies": []})
policies = ranking_payload.get("policies", []) if isinstance(ranking_payload, dict) else []
demote_policies = [
    p
    for p in policies
    if isinstance(p, dict) and p.get("status") == "demote" and int(p.get("total", 0)) >= 3
]

decision_rows = read_jsonl(decision_events_path)
priority_rows = read_jsonl(priority_events_path)
priority_change_events: list[dict[str, Any]] = []
recent_priorities: list[str] = []
for row in priority_rows:
    event_type = str(row.get("eventType", "")).strip().lower()
    if event_type not in {"priority_changed", "priority_cleared"}:
        continue
    ts = parse_ts(row.get("timestampUtc"))
    if not isinstance(ts, int) or ts < day_ago_ms:
        continue
    priority_change_events.append(row)
    priorities = row.get("priorities")
    if isinstance(priorities, list):
        for item in priorities:
            value = str(item).strip()
            if value:
                recent_priorities.append(value)
    priority = str(row.get("priority", "")).strip()
    if priority:
        recent_priorities.append(priority)

unique_recent_priorities = sorted({p.lower() for p in recent_priorities})
lane_stats = lane_acceptance(decision_rows, day_ago_ms)

conflicts: list[dict[str, Any]] = []

if len(priority_change_events) >= 3 and len(unique_recent_priorities) >= 3:
    conflicts.append(
        {
            "id": "priority_churn",
            "severity": "high",
            "type": "priority_churn",
            "evidence": [
                f"priority_changes_24h={len(priority_change_events)}",
                f"unique_priorities_24h={len(unique_recent_priorities)}",
            ],
            "resolution": "Freeze priority #1 for 4h. Route further changes through main lane approval.",
            "owner": "main",
        }
    )

if blocked_lanes and amplified:
    conflicts.append(
        {
            "id": "blocked_lanes_with_amplified_signals",
            "severity": "high",
            "type": "execution_conflict",
            "evidence": [
                f"blocked_lanes={','.join(blocked_lanes)}",
                f"amplified_signals={len(amplified)}",
            ],
            "resolution": "Assign ops to remove blockers within 30m, then re-run context sync and arbiter.",
            "owner": "ops",
        }
    )

for lane, stats in sorted(lane_stats.items()):
    total = int(stats.get("total", 0))
    if total < 5:
        continue
    positive = int(stats.get("positive", 0))
    acceptance = (positive / total) * 100.0
    if acceptance < 40.0:
        conflicts.append(
            {
                "id": f"low_acceptance_{lane}",
                "severity": "medium",
                "type": "decision_quality_regression",
                "evidence": [f"lane={lane}", f"acceptance_rate_24h={acceptance:.1f}%", f"n={total}"],
                "resolution": "Use top-ranked promote policies and require 3-pass refinement before decisions.",
                "owner": lane,
            }
        )

if demote_policies:
    names = [str(p.get("policyId")) for p in demote_policies[:5]]
    conflicts.append(
        {
            "id": "demoted_policies_still_active",
            "severity": "medium",
            "type": "policy_conflict",
            "evidence": [f"demote_count={len(demote_policies)}", f"sample={','.join(names)}"],
            "resolution": "Block demoted policies until replacement is approved in POLICY_RANKING.md.",
            "owner": "evaluator",
        }
    )

if amplified and lane_status:
    for item in amplified[:20]:
        lanes = [str(x).lower() for x in item.get("lanes", []) if isinstance(x, str)]
        if not lanes:
            continue
        blocked = [lane for lane in lanes if is_blocked(lane_status.get(lane, ""))]
        if len(blocked) == len(lanes):
            signal_name = str(item.get("signal", "unknown"))
            conflicts.append(
                {
                    "id": f"signal_unowned_{hashlib.sha256(signal_name.encode('utf-8')).hexdigest()[:8]}",
                    "severity": "medium",
                    "type": "signal_without_executable_owner",
                    "evidence": [f"signal={signal_name}", f"lanes={','.join(lanes)}"],
                    "resolution": "Reassign signal owner to a non-blocked lane and set next exact step in WORKING.md.",
                    "owner": "main",
                }
            )

dedup: dict[str, dict[str, Any]] = {}
for conflict in conflicts:
    dedup.setdefault(conflict["id"], conflict)
conflicts = list(dedup.values())
conflicts.sort(key=lambda c: ({"high": 0, "medium": 1, "low": 2}.get(c["severity"], 3), c["id"]))

overall = "healthy" if not conflicts else ("critical" if any(c["severity"] == "high" for c in conflicts) else "degraded")
payload = {
    "schemaVersion": "mission-control.conflict-arbiter.v1",
    "updatedAtUtc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "overallStatus": overall,
    "openConflictCount": len(conflicts),
    "conflicts": conflicts,
}
out_json_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

lines = [
    "# CONFLICT ARBITER",
    "",
    "## Last run (UTC)",
    f"- {payload['updatedAtUtc']}",
    f"- overall_status: {overall}",
    f"- open_conflicts: {len(conflicts)}",
    "",
    "## Open conflicts",
]
if conflicts:
    for c in conflicts:
        lines.append(
            f"- [{c['severity']}] {c['id']} | owner={c['owner']} | resolution={c['resolution']}"
        )
else:
    lines.append("- none")
lines.append("")
out_md_path.write_text("\n".join(lines), encoding="utf-8")

decision_lines = [
    "# ARBITER DECISIONS",
    "",
    "## Current directives",
]
if conflicts:
    for idx, c in enumerate(conflicts, start=1):
        decision_lines.append(
            f"- [{idx}] owner={c['owner']} severity={c['severity']} type={c['type']} -> {c['resolution']}"
        )
else:
    decision_lines.append("- No conflicts. Keep current ownership and cadence.")
decision_lines.extend(["", "## Next exact step", "- Validate execution in next cron cycle.", ""])
out_decisions_path.write_text("\n".join(decision_lines), encoding="utf-8")

known_ids: set[str] = set()
for row in read_jsonl(conflict_events_path):
    event_id = row.get("eventId")
    if isinstance(event_id, str) and event_id:
        known_ids.add(event_id)

stamp = now.strftime("%Y-%m-%dT%H:%M")
digest = hashlib.sha256(
    json.dumps({"overall": overall, "conflicts": [c["id"] for c in conflicts]}, sort_keys=True).encode("utf-8")
).hexdigest()[:12]
event_id = f"conflict-{stamp}-{digest}"
if event_id not in known_ids:
    event = {
        "schemaVersion": "mission-control.event.v1",
        "eventType": "conflict_snapshot",
        "eventId": event_id,
        "timestampUtc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": "openclaw_conflict_arbiter.sh",
        "overallStatus": overall,
        "openConflictCount": len(conflicts),
        "highSeverityCount": sum(1 for c in conflicts if c.get("severity") == "high"),
        "conflictIds": [c["id"] for c in conflicts[:10]],
    }
    with conflict_events_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(event, ensure_ascii=False) + "\n")

print(f"Wrote: {out_json_path}")
print(f"Wrote: {out_md_path}")
print(f"Wrote: {out_decisions_path}")
print(f"Updated: {conflict_events_path}")
PY

echo "Conflict arbiter snapshot complete."

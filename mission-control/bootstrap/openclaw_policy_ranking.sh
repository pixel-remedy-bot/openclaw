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
decision_events_path = events_dir / "decision-events.jsonl"
policy_events_path = events_dir / "policy-events.jsonl"
ranking_json_path = shared_dir / "POLICY_RANKING.json"
ranking_md_path = shared_dir / "POLICY_RANKING.md"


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


def normalize_key(value: str) -> str:
    cleaned = re.sub(r"[^a-z0-9:_-]+", "-", value.strip().lower())
    cleaned = re.sub(r"-{2,}", "-", cleaned).strip("-")
    return cleaned or "lane:main"


def extract_policy_ids(lane: str, reason: str, learning: str) -> list[str]:
    text = f"{reason} {learning}".strip()
    found: list[str] = []
    for m in re.finditer(r"(?i)(?:policy(?:_id)?|rule)\s*[:=]\s*([a-z0-9:_-]{2,64})", text):
        key = normalize_key(m.group(1))
        if key and key not in found:
            found.append(key)

    lowered = text.lower()
    if "send email" in lowered:
        found.append("action:send_email")
    if "next deal" in lowered:
        found.append("action:next_deal")
    if "skip" in lowered:
        found.append("action:skip")
    if "approve" in lowered:
        found.append("action:approve")
    if "reject" in lowered:
        found.append("action:reject")

    lane_key = normalize_key(f"lane:{lane or 'main'}")
    found.append(lane_key)

    deduped: list[str] = []
    seen: set[str] = set()
    for item in found:
        if item not in seen:
            deduped.append(item)
            seen.add(item)
    return deduped


now = datetime.now(tz=timezone.utc)
now_ms = int(now.timestamp() * 1000)
window_ms = 14 * 24 * 60 * 60 * 1000
window_start_ms = now_ms - window_ms
rows = read_jsonl(decision_events_path)

positive = {"approve", "approved_with_feedback", "send"}
negative = {"reject", "skip"}

stats: dict[str, dict[str, Any]] = {}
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
    reason = str(row.get("reason", "")).strip()
    learning = str(row.get("learning", "")).strip()
    for policy_id in extract_policy_ids(lane, reason, learning):
        bucket = stats.setdefault(
            policy_id,
            {
                "policyId": policy_id,
                "total": 0,
                "positive": 0,
                "negative": 0,
                "neutral": 0,
                "lastDecisionTsMs": ts,
            },
        )
        bucket["total"] += 1
        if decision in positive:
            bucket["positive"] += 1
        elif decision in negative:
            bucket["negative"] += 1
        else:
            bucket["neutral"] += 1
        bucket["lastDecisionTsMs"] = max(int(bucket["lastDecisionTsMs"]), ts)

ranked: list[dict[str, Any]] = []
for policy_id, item in stats.items():
    total = int(item["total"])
    if total <= 0:
        continue
    positive_count = int(item["positive"])
    negative_count = int(item["negative"])
    acceptance_rate = positive_count / total
    reject_rate = negative_count / total
    confidence = min(1.0, total / 10.0)
    age_days = max(0.0, (now_ms - int(item["lastDecisionTsMs"])) / (24 * 60 * 60 * 1000))
    freshness = max(0.0, 1.0 - (age_days / 14.0))
    score = (acceptance_rate * 0.6 + confidence * 0.25 + freshness * 0.15) * 100.0
    score -= reject_rate * 20.0
    score = max(0.0, min(100.0, score))
    ranked.append(
        {
            "policyId": policy_id,
            "score": round(score, 1),
            "acceptanceRate": round(acceptance_rate * 100.0, 1),
            "rejectRate": round(reject_rate * 100.0, 1),
            "total": total,
            "positive": positive_count,
            "negative": negative_count,
            "neutral": int(item["neutral"]),
            "confidence": round(confidence * 100.0, 1),
            "lastDecisionTsMs": int(item["lastDecisionTsMs"]),
        }
    )

ranked.sort(key=lambda x: (-float(x["score"]), -int(x["total"]), str(x["policyId"])))
for idx, row in enumerate(ranked, start=1):
    row["rank"] = idx
    row["status"] = (
        "promote"
        if row["score"] >= 70.0 and row["total"] >= 3
        else ("watch" if row["score"] >= 45.0 else "demote")
    )

payload = {
    "schemaVersion": "mission-control.policy-ranking.v1",
    "updatedAtUtc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "windowDays": 14,
    "policies": ranked,
}
ranking_json_path.write_text(
    json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
)

lines = [
    "# POLICY RANKING",
    "",
    "## Last update (UTC)",
    f"- {payload['updatedAtUtc']}",
    "",
    "## Top policies",
]
if ranked:
    for row in ranked[:12]:
        lines.append(
            "- "
            + f"#{row['rank']} {row['policyId']} | score={row['score']} | "
            + f"acceptance={row['acceptanceRate']}% | reject={row['rejectRate']}% | "
            + f"n={row['total']} | status={row['status']}"
        )
else:
    lines.append("- none")

lines.extend(["", "## Next exact step"])
if any(row["status"] == "demote" and row["total"] >= 3 for row in ranked):
    lines.append("- Demote low-score policies and require arbiter review before reuse.")
else:
    lines.append("- Keep top promote policies as default decision priors.")
lines.append("")
ranking_md_path.write_text("\n".join(lines), encoding="utf-8")

known_ids: set[str] = set()
if policy_events_path.exists():
    for row in read_jsonl(policy_events_path):
        event_id = row.get("eventId")
        if isinstance(event_id, str) and event_id:
            known_ids.add(event_id)

top_compact = [
    {
        "policyId": row["policyId"],
        "rank": row["rank"],
        "score": row["score"],
        "status": row["status"],
    }
    for row in ranked[:5]
]
stamp = now.strftime("%Y-%m-%dT%H:%M")
digest = hashlib.sha256(
    json.dumps(top_compact, sort_keys=True, ensure_ascii=False).encode("utf-8")
).hexdigest()[:12]
event_id = f"polrank-{stamp}-{digest}"

if event_id not in known_ids:
    event = {
        "schemaVersion": "mission-control.event.v1",
        "eventType": "policy_ranking_snapshot",
        "eventId": event_id,
        "timestampUtc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": "openclaw_policy_ranking.sh",
        "windowDays": 14,
        "policyCount": len(ranked),
        "topPolicies": top_compact,
    }
    with policy_events_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(event, ensure_ascii=False) + "\n")

print(f"Wrote: {ranking_json_path}")
print(f"Wrote: {ranking_md_path}")
print(f"Updated: {policy_events_path}")
PY

echo "Policy ranking complete."

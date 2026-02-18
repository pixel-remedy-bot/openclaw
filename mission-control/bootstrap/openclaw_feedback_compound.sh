#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
MAIN_WORKSPACE="${MAIN_WORKSPACE:-$STATE_ROOT/workspace}"
SHARED_DIR="${SHARED_DIR:-$MAIN_WORKSPACE/shared}"
FEEDBACK_FILE="${FEEDBACK_FILE:-$SHARED_DIR/FEEDBACK_LOG.md}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3

mkdir -p "$SHARED_DIR"

if [[ ! -f "$FEEDBACK_FILE" ]]; then
  cat >"$FEEDBACK_FILE" <<'EOF'
# FEEDBACK LOG

Use one line per decision:
- [YYYY-MM-DD HH:MM UTC] lane=<lane> decision=<approve|reject|edit|approved_with_feedback|send|next|skip> reason="<short reason>" learning="<what to repeat or avoid>"
EOF
fi

python3 - "$FEEDBACK_FILE" "$SHARED_DIR" <<'PY'
import json
import hashlib
import re
import sys
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

feedback_file = Path(sys.argv[1]).expanduser()
shared_dir = Path(sys.argv[2]).expanduser()

raw = feedback_file.read_text(encoding="utf-8")
lines = [line.strip() for line in raw.splitlines() if line.strip().startswith("- [")]

entry_re = re.compile(
    r"""^-\s*\[(?P<ts>[^\]]+)\]\s+
        lane=(?P<lane>[^\s]+)\s+
        decision=(?P<decision>[^\s]+)\s+
        reason="(?P<reason>[^"]*)"
        (?:\s+learning="(?P<learning>[^"]*)")?
        \s*$""",
    re.X,
)

entries = []
for line in lines:
    m = entry_re.match(line)
    if not m:
        continue
    lane = m.group("lane").strip()
    decision = m.group("decision").strip().lower()
    reason = (m.group("reason") or "").strip()
    learning = (m.group("learning") or "").strip()

    # Ignore template placeholders and malformed tutorial lines.
    if any(token in value for token in ("<", ">") for value in (lane, decision, reason, learning)):
        continue
    if decision not in {"approve", "reject", "edit", "approved_with_feedback", "send", "next", "skip"}:
        continue

    entries.append(
        {
            "timestamp": m.group("ts").strip(),
            "lane": lane,
            "decision": decision,
            "reason": reason,
            "learning": learning,
            "raw": line,
        }
    )


def to_decision_timestamp_utc(raw_ts: str) -> Optional[str]:
    value = (raw_ts or "").strip()
    if not value:
        return None
    try:
        dt = datetime.strptime(value, "%Y-%m-%d %H:%M UTC")
        return dt.replace(tzinfo=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except Exception:
        pass
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except Exception:
        return None

ts = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

mistake_counter: Counter[str] = Counter()
for entry in entries:
    decision = entry["decision"]
    if decision in {"reject", "edit", "approved_with_feedback"}:
        learning = entry["learning"] or entry["reason"]
        learning = re.sub(r"\s+", " ", learning).strip()
        if learning:
            key = f"{entry['lane']}: {learning}"
            mistake_counter[key] += 1

patterns = [
    {"pattern": pattern, "count": count}
    for pattern, count in sorted(mistake_counter.items(), key=lambda item: (-item[1], item[0]))
]

default_preventive_rules = [
    "Preserve existing design tokens, backgrounds, and approved logos on UI work.",
    "Do stage-A proposal and evidence before stage-B implementation on non-trivial tasks.",
    "Extend existing backend modules/contracts before creating parallel service paths.",
]
preventive_rules = []
for item in patterns[:12]:
    preventive_rules.append(
        {
            "rule": f"Avoid repeating pattern: {item['pattern']}",
            "source": "feedback",
            "count": item["count"],
        }
    )
if not preventive_rules:
    preventive_rules = [{"rule": rule, "source": "system-default", "count": 0} for rule in default_preventive_rules]

mistakes_payload = {
    "schemaVersion": "mission-control.mistakes.v1",
    "updatedAtUtc": ts,
    "entriesCount": len(entries),
    "patterns": patterns,
    "preventiveRules": preventive_rules,
}

mistakes_path = shared_dir / "MISTAKES.json"
mistakes_path.write_text(
    json.dumps(mistakes_payload, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
)

lane_counts: Counter[str] = Counter(entry["lane"] for entry in entries)
decision_counts: Counter[str] = Counter(entry["decision"] for entry in entries)

summary_lines = [
    "# LEARNING COMPOUND",
    "",
    "## Last update (UTC)",
    f"- {ts}",
    "",
    "## Feedback totals",
    f"- entries: {len(entries)}",
]

if decision_counts:
    for decision, count in sorted(decision_counts.items()):
        summary_lines.append(f"- decision.{decision}: {count}")
else:
    summary_lines.append("- decision.none: 0")

summary_lines.extend(["", "## Lane activity"])
if lane_counts:
    for lane, count in sorted(lane_counts.items()):
        summary_lines.append(f"- {lane}: {count}")
else:
    summary_lines.append("- none")

summary_lines.extend(["", "## Top anti-patterns"])
if patterns:
    for item in patterns[:10]:
        summary_lines.append(f"- {item['pattern']} (count={item['count']})")
else:
    summary_lines.append("- none")

summary_lines.extend(["", "## Preventive rules"])
for item in preventive_rules[:10]:
    summary_lines.append(f"- {item['rule']} (source={item['source']}, count={item['count']})")

summary_lines.append("")

summary_path = shared_dir / "LEARNING_COMPOUND.md"
summary_path.write_text("\n".join(summary_lines), encoding="utf-8")

events_dir = shared_dir / "events"
events_dir.mkdir(parents=True, exist_ok=True)
decision_events_path = events_dir / "decision-events.jsonl"

seen_ids: set[str] = set()
if decision_events_path.exists():
    for line in decision_events_path.read_text(encoding="utf-8").splitlines():
        raw_line = line.strip()
        if not raw_line:
            continue
        try:
            payload = json.loads(raw_line)
        except Exception:
            continue
        event_id = payload.get("eventId")
        if isinstance(event_id, str) and event_id:
            seen_ids.add(event_id)

added = 0
with decision_events_path.open("a", encoding="utf-8") as fh:
    for entry in entries:
        fingerprint = entry["raw"].strip().lower()
        event_id = hashlib.sha256(fingerprint.encode("utf-8")).hexdigest()[:16]
        if event_id in seen_ids:
            continue
        payload = {
            "schemaVersion": "mission-control.event.v1",
            "eventType": "feedback_decision_logged",
            "eventId": event_id,
            "timestampUtc": ts,
            "source": "openclaw_feedback_compound.sh",
            "decisionTimestamp": entry["timestamp"],
            "decisionTimestampUtc": to_decision_timestamp_utc(entry["timestamp"]) or ts,
            "lane": entry["lane"],
            "decision": entry["decision"],
            "reason": entry["reason"],
            "learning": entry["learning"],
        }
        fh.write(json.dumps(payload, ensure_ascii=False) + "\n")
        seen_ids.add(event_id)
        added += 1

print(f"Wrote: {mistakes_path}")
print(f"Wrote: {summary_path}")
print(f"Appended decision events: {added} -> {decision_events_path}")
PY

echo "Feedback compounding complete."

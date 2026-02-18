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

mkdir -p "$SHARED_DIR"

python3 - "$STATE_ROOT" "$SHARED_DIR" <<'PY'
import json
import hashlib
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

state_root = Path(sys.argv[1]).expanduser()
shared_dir = Path(sys.argv[2]).expanduser()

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


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except Exception:
        return ""


def extract_first_bullet(section_names: list[str], text: str) -> str:
    for section_name in section_names:
        pattern = re.compile(
            rf"(?ims)^##\s*{re.escape(section_name)}\s*$([\s\S]*?)(?=^##\s+|\Z)"
        )
        m = pattern.search(text)
        if not m:
            continue
        body = m.group(1)
        for line in body.splitlines():
            stripped = line.strip()
            if not stripped:
                continue
            if stripped.startswith("-"):
                return stripped[1:].strip()
    return ""


def extract_status(working_text: str) -> str:
    if not working_text.strip():
        return "missing WORKING.md"
    in_progress = extract_first_bullet(["In progress", "W toku"], working_text)
    blockers = extract_first_bullet(["Blockers", "Blokery"], working_text)
    next_step = extract_first_bullet(
        ["Next exact step", "Nastepny dokladny krok", "Następny dokładny krok"],
        working_text,
    )
    if in_progress and in_progress.upper() not in {"TBD", "NONE"}:
        return f"in_progress: {in_progress}"
    if blockers and blockers.lower() not in {"none", "tbd"}:
        return f"blocker: {blockers}"
    if next_step and next_step.upper() != "TBD":
        return f"next: {next_step}"
    # Legacy fallback: keep first non-empty line for visibility when file does
    # not follow the standard heading template.
    first_line = next(
        (line.strip() for line in working_text.splitlines() if line.strip()),
        "",
    )
    if first_line and not first_line.startswith("#"):
        clipped = re.sub(r"\s+", " ", first_line)
        return f"legacy_note: {clipped[:120]}"
    return "idle"


def extract_signals(text: str) -> list[str]:
    out: list[str] = []
    for match in re.finditer(r"(?im)^\s*(?:[-*]\s*)?signal\s*:\s*(.+?)\s*$", text):
        signal = match.group(1).strip()
        signal = re.sub(r"\s+", " ", signal)
        if signal:
            out.append(signal)
    return out


ENTITY_STOPWORDS = {
    "the",
    "and",
    "for",
    "with",
    "this",
    "that",
    "from",
    "into",
    "when",
    "where",
    "what",
    "why",
    "how",
    "read",
    "run",
    "use",
    "file",
    "files",
    "lane",
    "lanes",
    "main",
    "ops",
    "backend",
    "frontend",
    "content",
    "evaluator",
    "arbiter",
    "research",
    "seo",
    "working",
    "decisions",
    "decision",
    "next",
    "blockers",
    "status",
    "policy",
    "policies",
    "control",
    "loop",
    "heartbeart",
    "heartbeat",
    "done",
    "current",
    "last",
    "reason",
    "impact",
    "objective",
    "progress",
    "checkpoint",
    "decyzja",
    "powod",
    "wplyw",
    "yyyy",
    "mm",
    "dd",
    "none",
    "tbd",
    "utc",
    "json",
    "yaml",
    "md",
    "api",
}


def extract_entities(text: str) -> list[str]:
    # Heuristic entity extraction from lane artifacts:
    # - capitalized words/acronyms
    # - filtered by stopwords/noise tokens
    lines: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("#"):
            continue
        if re.search(r"(?i)yyyy-mm-dd|hh:mm|decision\s*-\s*reason\s*-\s*impact", line):
            continue
        if re.search(r"(?i)decyzja\s*-\s*powod\s*-\s*wplyw", line):
            continue
        lines.append(raw_line)
    cleaned = re.sub(r"(?s)```.*?```", " ", "\n".join(lines))
    cleaned = re.sub(r"`[^`]*`", " ", cleaned)
    cleaned = re.sub(r"\[[^\]]+\]\([^)]+\)", " ", cleaned)
    matches = re.finditer(r"\b(?:[A-Z][A-Za-z0-9_-]{2,}|[A-Z]{2,})\b", cleaned)
    out: list[str] = []
    seen: set[str] = set()
    for m in matches:
        raw = m.group(0).strip("._-")
        if len(raw) < 3:
            continue
        lowered = raw.lower()
        if lowered in ENTITY_STOPWORDS:
            continue
        if lowered.startswith("yyyy-") or lowered.endswith("-mm") or lowered.endswith("-dd"):
            continue
        if lowered.startswith("http"):
            continue
        if lowered.isdigit():
            continue
        if lowered in seen:
            continue
        seen.add(lowered)
        out.append(lowered)
    return out


def load_event_ids(path: Path) -> set[str]:
    ids: set[str] = set()
    if not path.exists():
        return ids
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                payload = json.loads(line)
            except Exception:
                continue
            event_id = payload.get("eventId")
            if isinstance(event_id, str) and event_id:
                ids.add(event_id)
    except Exception:
        return ids
    return ids


def load_latest_priority_snapshot(path: Path):
    if not path.exists():
        return None, []
    try:
        rows = path.read_text(encoding="utf-8").splitlines()
    except Exception:
        return None, []
    for raw in reversed(rows):
        line = raw.strip()
        if not line:
            continue
        try:
            payload = json.loads(line)
        except Exception:
            continue
        if not isinstance(payload, dict):
            continue
        if payload.get("eventType") not in {"priority_changed", "priority_cleared"}:
            continue
        digest = payload.get("snapshotDigest")
        priorities_raw = payload.get("priorities")
        priorities: list[str] = []
        if isinstance(priorities_raw, list):
            priorities = [str(item).strip() for item in priorities_raw if str(item).strip()]
        return (str(digest).strip() if isinstance(digest, str) and digest.strip() else None, priorities)
    return None, []


def append_new_events(path: Path, events: list[dict], known_ids: set[str]) -> int:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch(exist_ok=True)
    if not events:
        return 0
    appended = 0
    with path.open("a", encoding="utf-8") as fh:
        for event in events:
            event_id = event.get("eventId")
            if not isinstance(event_id, str) or not event_id or event_id in known_ids:
                continue
            fh.write(json.dumps(event, ensure_ascii=False) + "\n")
            known_ids.add(event_id)
            appended += 1
    return appended


def normalize_bullet(text: str) -> str:
    value = text.strip()
    value = re.sub(r"^\s*[-*]\s*", "", value)
    value = re.sub(r"\s+", " ", value).strip()
    return value


def extract_priorities(text: str) -> list[str]:
    priorities: list[str] = []
    seen: set[str] = set()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line.startswith("-"):
            continue
        value = normalize_bullet(line)
        if not value:
            continue
        lowered = value.lower()
        if lowered in {"tbd", "none"}:
            continue
        if "<" in value and ">" in value:
            continue
        if lowered in seen:
            continue
        priorities.append(value)
        seen.add(lowered)
    return priorities


lane_status: dict[str, str] = {}
signal_to_lanes: dict[str, set[str]] = {}
entity_to_lanes: dict[str, set[str]] = {}

for lane, ws in workspace_map.items():
    working_text = read_text(ws / "WORKING.md")
    decisions_text = read_text(ws / "DECISIONS.md")
    source_text = working_text + "\n" + decisions_text

    lane_status[lane] = extract_status(working_text)

    for signal in extract_signals(source_text):
        key = signal.lower()
        signal_to_lanes.setdefault(key, set()).add(lane)
    for entity in extract_entities(source_text):
        entity_to_lanes.setdefault(entity, set()).add(lane)

for entity, lanes in entity_to_lanes.items():
    if len(lanes) < 2:
        continue
    signal_to_lanes.setdefault(f"entity:{entity}", set()).update(lanes)

ts = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

signals = []
for normalized, lanes in signal_to_lanes.items():
    lane_list = sorted(lanes)
    signals.append(
        {
            "signal": normalized,
            "lanes": lane_list,
            "count": len(lane_list),
            "amplified": len(lane_list) >= 2,
        }
    )

signals.sort(key=lambda item: (-item["count"], item["signal"]))

cross_signals_payload = {
    "schemaVersion": "mission-control.cross-signals.v1",
    "updatedAtUtc": ts,
    "signals": signals,
}

cross_signals_path = shared_dir / "CROSS_SIGNALS.json"
cross_signals_path.write_text(
    json.dumps(cross_signals_payload, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
)

team_sync_lines = [
    "# TEAM SYNC",
    "",
    "## Last sync (UTC)",
    f"- {ts}",
    "",
    "## Lane snapshot",
]
for lane in workspace_map.keys():
    team_sync_lines.append(f"- {lane}: {lane_status.get(lane, 'unknown')}")

team_sync_lines.extend(["", "## Amplified signals (2+ lanes)"])
amplified = [item for item in signals if item["amplified"]]
if amplified:
    for item in amplified:
        team_sync_lines.append(
            f"- {item['signal']} (lanes={','.join(item['lanes'])}, count={item['count']})"
        )
else:
    team_sync_lines.append("- none")

team_sync_lines.extend(
    [
        "",
        "## Consultation synthesis",
        "- Keep this section updated by supervisor after each non-trivial consultation round.",
        "",
    ]
)

team_sync_path = shared_dir / "TEAM_SYNC.md"
team_sync_path.write_text("\n".join(team_sync_lines), encoding="utf-8")

events_dir = shared_dir / "events"
events_dir.mkdir(parents=True, exist_ok=True)

signal_events_path = events_dir / "signal-events.jsonl"
priority_events_path = events_dir / "priority-events.jsonl"

existing_signal_ids = load_event_ids(signal_events_path)
existing_priority_ids = load_event_ids(priority_events_path)

signal_events: list[dict] = []
for item in signals:
    signal_value = item["signal"]
    lanes_value = ",".join(item["lanes"])
    key = f"signal:{ts}:{signal_value}:{lanes_value}:{item['count']}:{int(item['amplified'])}"
    event_id = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    signal_events.append(
        {
            "schemaVersion": "mission-control.event.v1",
            "eventType": "cross_signal_detected",
            "eventId": event_id,
            "timestampUtc": ts,
            "source": "openclaw_shared_context_sync.sh",
            "signal": signal_value,
            "lanes": item["lanes"],
            "count": item["count"],
            "amplified": item["amplified"],
        }
    )

priorities_text = read_text(shared_dir / "PRIORITIES.md")
priority_events: list[dict] = []
current_priorities = extract_priorities(priorities_text)
priority_snapshot_value = "|".join([p.lower() for p in current_priorities])
priority_snapshot_digest = hashlib.sha256(priority_snapshot_value.encode("utf-8")).hexdigest()[:16]
last_snapshot_digest, last_priorities = load_latest_priority_snapshot(priority_events_path)
if current_priorities and priority_snapshot_digest != last_snapshot_digest:
    changed_priorities = sorted(set(current_priorities) - set(last_priorities))
    removed_priorities = sorted(set(last_priorities) - set(current_priorities))
    key = f"priority-change:{ts}:{priority_snapshot_digest}"
    event_id = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    priority_events.append(
        {
            "schemaVersion": "mission-control.event.v1",
            "eventType": "priority_changed",
            "eventId": event_id,
            "timestampUtc": ts,
            "source": "openclaw_shared_context_sync.sh",
            "priority": current_priorities[0],
            "rankHint": 1,
            "priorities": current_priorities,
            "prioritiesCount": len(current_priorities),
            "snapshotDigest": priority_snapshot_digest,
            "previousSnapshotDigest": last_snapshot_digest,
            "changedPriorities": changed_priorities,
            "removedPriorities": removed_priorities,
        }
    )
if (not current_priorities) and last_priorities:
    key = f"priority-clear:{ts}:{last_snapshot_digest or 'none'}"
    event_id = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    priority_events.append(
        {
            "schemaVersion": "mission-control.event.v1",
            "eventType": "priority_cleared",
            "eventId": event_id,
            "timestampUtc": ts,
            "source": "openclaw_shared_context_sync.sh",
            "priorities": [],
            "prioritiesCount": 0,
            "snapshotDigest": priority_snapshot_digest,
            "previousSnapshotDigest": last_snapshot_digest,
            "removedPriorities": sorted(set(last_priorities)),
        }
    )

signals_added = append_new_events(signal_events_path, signal_events, existing_signal_ids)
priorities_added = append_new_events(priority_events_path, priority_events, existing_priority_ids)

print(f"Wrote: {cross_signals_path}")
print(f"Wrote: {team_sync_path}")
print(f"Appended signal events: {signals_added} -> {signal_events_path}")
print(f"Appended priority change events: {priorities_added} -> {priority_events_path}")
PY

echo "Shared context sync complete."

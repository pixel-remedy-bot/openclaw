#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$WORKSPACE_MAIN/control-loop/scale"
PROFILE="${PROFILE:-balanced}"
HEARTBEAT_MODEL="${HEARTBEAT_MODEL:-google/gemini-2.0-flash}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd openclaw
require_cmd python3

mkdir -p "$OUT_DIR"

case "$PROFILE" in
  balanced)
    main_cron="*/5 * * * *"
    backend_cron="1,21,41 * * * *"
    frontend_cron="11,31,51 * * * *"
    ;;
  aggressive-save)
    main_cron="*/7 * * * *"
    backend_cron="1,31 * * * *"
    frontend_cron="16,46 * * * *"
    ;;
  throughput)
    main_cron="*/4 * * * *"
    backend_cron="1,11,21,31,41,51 * * * *"
    frontend_cron="6,16,26,36,46,56 * * * *"
    ;;
  *)
    echo "Unsupported PROFILE: $PROFILE (balanced|aggressive-save|throughput)" >&2
    exit 2
    ;;
esac

pre_json="$(openclaw cron list --json)"

HEARTBEAT_MODEL="$HEARTBEAT_MODEL" \
MAIN_HEARTBEAT_CRON="$main_cron" \
BACKEND_HEARTBEAT_CRON="$backend_cron" \
FRONTEND_HEARTBEAT_CRON="$frontend_cron" \
"$SCRIPT_DIR/openclaw_squad_crons.sh" >/tmp/openclaw_phase5_cost_tune.log 2>&1 || {
  cat /tmp/openclaw_phase5_cost_tune.log >&2
  exit 1
}

post_json="$(openclaw cron list --json)"
ts="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/COST_TUNING_LATEST.md"
report_json="$OUT_DIR/cost-tuning-$ts.json"

python3 - "$pre_json" "$post_json" "$PROFILE" "$main_cron" "$backend_cron" "$frontend_cron" "$HEARTBEAT_MODEL" "$report_md" "$report_json" <<'PY'
import json
import sys
from datetime import datetime, timezone

pre = json.loads(sys.argv[1])
post = json.loads(sys.argv[2])
profile = sys.argv[3]
main_cron = sys.argv[4]
backend_cron = sys.argv[5]
frontend_cron = sys.argv[6]
model = sys.argv[7]
report_md = sys.argv[8]
report_json = sys.argv[9]

names = ["mc-main-heartbeat", "mc-backend-heartbeat", "mc-frontend-heartbeat"]

def idx(data):
    out = {}
    for j in data.get("jobs", []):
        if isinstance(j, dict) and j.get("name") in names:
            out[j["name"]] = j
    return out

def runs_per_hour(expr):
    minute = expr.split(" ", 1)[0].strip()
    if minute.startswith("*/"):
        try:
            step = int(minute[2:])
            return 60 // max(step, 1)
        except Exception:
            return 0
    if minute == "*":
        return 60
    return len([x for x in minute.split(",") if x.strip()])

pre_i = idx(pre)
post_i = idx(post)
pre_rph = 0
post_rph = 0
rows = []
for name in names:
    p = pre_i.get(name, {})
    q = post_i.get(name, {})
    pre_expr = (((p.get("schedule") or {}).get("expr")) if isinstance(p.get("schedule"), dict) else None) or "(missing)"
    post_expr = (((q.get("schedule") or {}).get("expr")) if isinstance(q.get("schedule"), dict) else None) or "(missing)"
    pre_model = (((p.get("payload") or {}).get("model")) if isinstance(p.get("payload"), dict) else None) or "(missing)"
    post_model = (((q.get("payload") or {}).get("model")) if isinstance(q.get("payload"), dict) else None) or "(missing)"
    if post_expr != "(missing)":
        post_rph += runs_per_hour(post_expr)
    if pre_expr != "(missing)":
        pre_rph += runs_per_hour(pre_expr)
    rows.append(
        {
            "name": name,
            "preExpr": pre_expr,
            "postExpr": post_expr,
            "preModel": pre_model,
            "postModel": post_model,
        }
    )

delta = post_rph - pre_rph
now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
md = []
md.append(f"# Phase 5 Cost Tuning ({now})")
md.append("")
md.append(f"- profile: {profile}")
md.append(f"- target_model: {model}")
md.append(f"- runs_per_hour_before: {pre_rph}")
md.append(f"- runs_per_hour_after: {post_rph}")
md.append(f"- delta_runs_per_hour: {delta}")
md.append("")
md.append("## Heartbeat Lanes")
for r in rows:
    md.append(
        f"- {r['name']}: {r['preExpr']} -> {r['postExpr']} (model {r['preModel']} -> {r['postModel']})"
    )
md.append("")
md.append("## Next Step")
md.append("- If costs are still high, switch profile to aggressive-save and re-run.")

with open(report_md, "w", encoding="utf-8") as f:
    f.write("\n".join(md) + "\n")

payload = {
    "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
    "profile": profile,
    "targetModel": model,
    "runsPerHourBefore": pre_rph,
    "runsPerHourAfter": post_rph,
    "deltaRunsPerHour": delta,
    "lanes": rows,
    "targets": {
        "main": main_cron,
        "backend": backend_cron,
        "frontend": frontend_cron,
    },
}
with open(report_json, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
    f.write("\n")
print(report_md)
print(report_json)
PY

echo "Cost tuning report: $report_md"

#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
OUT_DIR="$WORKSPACE_MAIN/control-loop/hardening"
BURST_EVENTS="${BURST_EVENTS:-20}"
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

ts="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/CHAOS_LATEST.md"
report_json="$OUT_DIR/chaos-$ts.json"
tmp_results="$(mktemp)"
tmp_logs="$(mktemp)"

cleanup() {
  rm -f "$tmp_results" "$tmp_logs"
}
trap cleanup EXIT

run_case() {
  local name="$1"
  local expect="$2"
  local cmd="$3"
  local status="FAIL"
  local started ended elapsed rc
  started="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  local t0
  t0="$(date +%s)"

  set +e
  bash -lc "$cmd" >"$tmp_logs" 2>&1
  rc=$?
  set -e

  ended="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  elapsed="$(( $(date +%s) - t0 ))"

  if [[ "$expect" == "ok" && "$rc" -eq 0 ]]; then
    status="PASS"
  elif [[ "$expect" == "fail" && "$rc" -ne 0 ]]; then
    status="PASS"
  fi

  {
    echo "name=$name"
    echo "expect=$expect"
    echo "status=$status"
    echo "rc=$rc"
    echo "started=$started"
    echo "ended=$ended"
    echo "elapsed_s=$elapsed"
    echo "log=$(sed -n '1,40p' "$tmp_logs" | tr '\n' ' ' | sed 's/"/\\"/g')"
    echo "---"
  } >>"$tmp_results"
}

run_case \
  "model_down_handling" \
  "fail" \
  "$OPENCLAW_BIN agent --agent main --model 'google/__definitely_missing_model__' --message 'Reply exactly: CHAOS_MODEL_DOWN_TEST' --thinking low --json"

run_case \
  "gateway_restart_recovery" \
  "ok" \
  "$OPENCLAW_BIN gateway restart >/dev/null && for i in \$(seq 1 30); do $OPENCLAW_BIN status --deep >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1"

run_case \
  "queue_burst_recovery" \
  "ok" \
  "for i in \$(seq 1 $BURST_EVENTS); do $OPENCLAW_BIN system event --mode next-heartbeat --text \"CHAOS_QUEUE_BURST_\$i\" >/dev/null || exit 1; done; $OPENCLAW_BIN agent --agent main --message \"Reply exactly CHAOS_BURST_OK\" --thinking low --json | rg -q 'CHAOS_BURST_OK'"

python3 - "$tmp_results" "$report_md" "$report_json" <<'PY'
import json
import sys
from datetime import datetime, timezone

results_path, report_md, report_json = sys.argv[1], sys.argv[2], sys.argv[3]
raw = open(results_path, "r", encoding="utf-8").read().strip()
blocks = [b.strip() for b in raw.split("---") if b.strip()]
rows = []
for block in blocks:
    row = {}
    for line in block.splitlines():
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        row[k.strip()] = v.strip()
    rows.append(row)

passed = sum(1 for r in rows if r.get("status") == "PASS")
failed = len(rows) - passed
now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

md = []
md.append(f"# Phase 4 Chaos Report ({now})")
md.append("")
md.append(f"- total: {len(rows)}")
md.append(f"- passed: {passed}")
md.append(f"- failed: {failed}")
md.append("")
md.append("## Cases")
for r in rows:
    md.append(
        f"- {r.get('name')}: {r.get('status')} (expect={r.get('expect')}, rc={r.get('rc')}, elapsed={r.get('elapsed_s')}s)"
    )
md.append("")
md.append("## Next Step")
if failed == 0:
    md.append("- Chaos suite is green. Proceed to policy and security gates.")
else:
    md.append("- At least one chaos case failed. Fix before rollout.")

with open(report_md, "w", encoding="utf-8") as f:
    f.write("\n".join(md) + "\n")

payload = {
    "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
    "total": len(rows),
    "passed": passed,
    "failed": failed,
    "cases": rows,
}
with open(report_json, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
    f.write("\n")

print(report_md)
print(report_json)
PY

echo "Chaos report: $report_md"

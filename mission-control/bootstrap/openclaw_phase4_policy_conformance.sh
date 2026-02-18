#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
MC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$STATE_ROOT/workspace/control-loop/hardening}"
OPENCLAW_BIN="${OPENCLAW_BIN:-$(command -v openclaw || true)}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd "$OPENCLAW_BIN"
require_cmd rg
require_cmd python3

mkdir -p "$OUT_DIR"

ts="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/POLICY_CONFORMANCE_LATEST.md"
report_json="$OUT_DIR/policy-conformance-$ts.json"
tmp_results="$(mktemp)"
trap 'rm -f "$tmp_results"' EXIT

check() {
  local name="$1"
  local cmd="$2"
  if bash -lc "$cmd" >/dev/null 2>&1; then
    echo "name=$name" >>"$tmp_results"
    echo "status=PASS" >>"$tmp_results"
    echo "---" >>"$tmp_results"
  else
    echo "name=$name" >>"$tmp_results"
    echo "status=FAIL" >>"$tmp_results"
    echo "---" >>"$tmp_results"
  fi
}

check \
  "supervisor_has_hard_gates" \
  "rg -q 'RESEARCH_GATE_BLOCKED|REPO_SELECTION_REQUIRED|BUILD_LOOP_BLOCKED' '$MC_ROOT/prompts/supervisor.md' || rg -q 'RESEARCH_GATE_BLOCKED|REPO_SELECTION_REQUIRED|BUILD_LOOP_BLOCKED' '$MC_ROOT/policies/runtime_contract.md'"

check \
  "stage_gate_contract_present" \
  "rg -q 'STAGE_GATE_BLOCKED|STAGE_GATE_APPROVALS\\.json' '$MC_ROOT/prompts/supervisor.md' && rg -q 'Stage Gate Integrity|STAGE_GATE_BLOCKED' '$MC_ROOT/policies/runtime_contract.md' && rg -q 'Stage A is proposal-only|STAGE_GATE_BLOCKED' '$MC_ROOT/prompts/frontend.md'"

check \
  "stage_gate_bootstrap_seed_present" \
  "rg -q 'STAGE_GATE_APPROVALS\\.json' '$MC_ROOT/bootstrap/openclaw_squad_bootstrap.sh'"

check \
  "supervisor_repo_recovery_present" \
  "rg -q 'immediately stop current implementation attempt|respawn same lane with explicit repoPath/repoUrl/baseBranch/workBranch' '$MC_ROOT/prompts/supervisor.md' && rg -q 'openclaw_repo_context\\.sh resolve/remember' '$MC_ROOT/policies/control_loop_policy.md'"

check \
  "push_approval_gate_present" \
  "rg -q 'PUSH_APPROVAL_REQUIRED|Do not push any branch' '$MC_ROOT/policies/runtime_contract.md' && rg -q 'PUSH_APPROVAL_REQUIRED|shared/PUSH_APPROVAL_TOKEN\\.json' '$MC_ROOT/prompts/supervisor.md' && rg -q 'PUSH_APPROVAL_REQUIRED|shared/PUSH_APPROVAL_TOKEN\\.json' '$MC_ROOT/prompts/backend.md' && rg -q 'PUSH_APPROVAL_REQUIRED|shared/PUSH_APPROVAL_TOKEN\\.json' '$MC_ROOT/prompts/frontend.md'"

check \
  "spawn_mode_and_evidence_contract_present" \
  "rg -q 'VERIFICATION_ONLY\\|TRIVIAL_UI_HOTFIX\\|NON_TRIVIAL_BUILD|evidenceRefs' '$MC_ROOT/policies/runtime_contract.md' && rg -q 'VERIFICATION_ONLY|TRIVIAL_UI_HOTFIX|evidenceRefs' '$MC_ROOT/prompts/supervisor.md' && rg -q 'mode|evidenceRefs|acceptanceCriteria' '$MC_ROOT/../src/agents/tools/sessions-spawn-tool.ts'"

check \
  "proactive_operator_updates_present" \
  "rg -q 'proactively send operator progress update|immediate completion update' '$MC_ROOT/prompts/supervisor.md'"

check \
  "push_guard_script_present" \
  "test -f '$MC_ROOT/bootstrap/openclaw_git_push_guard.sh' && rg -q 'PUSH_APPROVAL_REQUIRED' '$MC_ROOT/bootstrap/openclaw_git_push_guard.sh'"

check \
  "contracts_present_backend_frontend" \
  "test -f '$STATE_ROOT/workspace-backend/contracts/research_to_build_handoff.md' && test -f '$STATE_ROOT/workspace-frontend/contracts/backend_to_frontend_contract.md'"

if "$OPENCLAW_BIN" cron list --json >/tmp/openclaw_phase4_crons.json 2>/dev/null; then
  check \
    "cron_heartbeat_model_gemini_flash" \
    "python3 - <<'PY'
import json
from pathlib import Path
data = json.loads(Path('/tmp/openclaw_phase4_crons.json').read_text(encoding='utf-8'))
jobs = data.get('jobs', [])
want = {
  'mc-main-heartbeat': 'google/gemini-2.0-flash',
  'mc-backend-heartbeat': 'google/gemini-2.0-flash',
  'mc-frontend-heartbeat': 'google/gemini-2.0-flash',
}
seen = {}
for j in jobs:
  if not isinstance(j, dict):
    continue
  name = j.get('name')
  model = (((j.get('payload') or {}).get('model')) if isinstance(j.get('payload'), dict) else None)
  if name in want:
    seen[name] = model
ok = all(seen.get(k) == v for k, v in want.items())
raise SystemExit(0 if ok else 1)
PY"
else
  echo "name=cron_heartbeat_model_gemini_flash" >>"$tmp_results"
  echo "status=FAIL" >>"$tmp_results"
  echo "---" >>"$tmp_results"
fi

check \
  "a2a_trace_env_configured" \
  "\"$OPENCLAW_BIN\" config get env.OPENCLAW_A2A_TRACE_MODE | rg -q 'both|trace|digest'"

check \
  "bootstrap_default_heartbeat_model_gemini_flash" \
  "rg -q 'HEARTBEAT_MODEL=.*google/gemini-2\\.0-flash' '$MC_ROOT/bootstrap/openclaw_squad_crons.sh'"

check \
  "heartbeat_mode_is_check_only" \
  "rg -q 'Heartbeat mode is check-only' '$MC_ROOT/bootstrap/openclaw_squad_crons.sh'"

check \
  "gemini_flash_present_in_bootstrap_default" \
  "rg -n 'google/gemini-2\\.0-flash' '$MC_ROOT/bootstrap/openclaw_squad_crons.sh'"

check \
  "frontend_prompt_has_brand_fidelity_gate" \
  "rg -q 'frontend_brand_fidelity_checkpoint\\.md|Brand fidelity contract' '$MC_ROOT/prompts/frontend.md'"

check \
  "evaluator_schema_includes_brand_fidelity_score" \
  "rg -q '\"brandFidelity\"' '$MC_ROOT/evaluator/scoring.schema.json'"

check \
  "supervisor_prompt_active_no_drift" \
  "test -f '$STATE_ROOT/workspace/SOUL.md' && rg -q 'Mission Control|supervisor|delegat' '$STATE_ROOT/workspace/SOUL.md'"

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
md.append(f"# Policy Conformance Report ({now})")
md.append("")
md.append(f"- total: {len(rows)}")
md.append(f"- passed: {passed}")
md.append(f"- failed: {failed}")
md.append("")
md.append("## Checks")
for r in rows:
    md.append(f"- {r.get('name')}: {r.get('status')}")
md.append("")
md.append("## Next Step")
if failed == 0:
    md.append("- Policy conformance is green.")
else:
    md.append("- Resolve failed checks before rollout.")

with open(report_md, "w", encoding="utf-8") as f:
    f.write("\n".join(md) + "\n")

payload = {
    "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
    "total": len(rows),
    "passed": passed,
    "failed": failed,
    "checks": rows,
}
with open(report_json, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
    f.write("\n")

print(report_md)
print(report_json)
PY

echo "Policy conformance report: $report_md"

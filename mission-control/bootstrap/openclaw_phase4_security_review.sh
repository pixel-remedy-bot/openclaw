#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$STATE_ROOT/workspace/control-loop/hardening}"
THREAT_MODEL_PATH="$REPO_ROOT/mission-control/security/threat-model.md"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd rg
require_cmd python3

mkdir -p "$OUT_DIR"
mkdir -p "$(dirname "$THREAT_MODEL_PATH")"

if [[ ! -f "$THREAT_MODEL_PATH" ]]; then
  cat >"$THREAT_MODEL_PATH" <<'EOF'
# Mission Control Threat Model

## Scope
- OpenClaw multi-agent control plane
- Gateway runtime and cron/event orchestration
- Cross-agent messaging and Telegram trace delivery
- Workspace files and policy assets

## Assets
- API keys and provider credentials
- Agent prompts, policies, contracts
- Session transcripts and A2A trace logs
- Repository source code and deployment scripts

## Trust Boundaries
- External providers (model APIs)
- Messaging channels (Telegram/WhatsApp/Discord/etc.)
- Local machine runtime and file system
- Agent tool execution boundary (`exec`, file edits, network)

## Top Threats
- Secret leakage in repo/config/session logs
- Prompt injection via untrusted web/content inputs
- Tool misuse (unsafe exec or destructive command execution)
- Silent routing drift (wrong model/provider or wrong target agent)
- Observability gaps hiding failed delegated runs

## Controls
- Secrets in `env.*` only, never hard-coded in tracked files
- Research-first + repo determinism gates before implementation
- Build auto-fix loop with bounded retries
- A2A digest/trace split with correlation IDs and delivery metrics
- Control-loop watchdog + self-heal + evaluator scoring

## Residual Risks
- Human-approved high-risk actions can still be misused
- Third-party channel outages can delay trace visibility
- Model regressions can pass syntax checks but degrade quality

## Security SLO
- Zero plaintext secrets in tracked files
- Zero unresolved critical policy drift items per release
- Control-loop reports updated on schedule
EOF
fi

ts="$(date -u +"%Y%m%dT%H%M%SZ")"
report_md="$OUT_DIR/SECURITY_REVIEW_LATEST.md"
report_json="$OUT_DIR/security-review-$ts.json"
tmp_hits="$(mktemp)"
trap 'rm -f "$tmp_hits"' EXIT

# Secret scan focused on real leak surfaces (no docs/examples noise).
(
  cd "$REPO_ROOT"
  rg -n --hidden --glob '!.git' --glob '!node_modules' --glob '!dist' \
    '(sk-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{20,}|apiKey["'"'"']?\s*[:=]\s*["'"'"'][^"$][^"'"'"']{20,}["'"'"'])' \
    mission-control src openclaw-config.json package.json 2>/dev/null || true
) >"$tmp_hits"

config_perm="missing"
if [[ -f "$STATE_ROOT/openclaw.json" ]]; then
  config_perm="$(stat -f '%Lp' "$STATE_ROOT/openclaw.json" 2>/dev/null || echo "unknown")"
fi

cred_perm="missing"
if [[ -d "$STATE_ROOT/credentials" ]]; then
  cred_perm="$(stat -f '%Lp' "$STATE_ROOT/credentials" 2>/dev/null || echo "unknown")"
fi

python3 - "$tmp_hits" "$report_md" "$report_json" "$THREAT_MODEL_PATH" "$config_perm" "$cred_perm" <<'PY'
import json
import re
import sys
from datetime import datetime, timezone

hits_path, report_md, report_json, threat_model_path, config_perm, cred_perm = sys.argv[1:]
hits_raw = open(hits_path, "r", encoding="utf-8").read().splitlines()

critical_findings = []
info_findings = []
for line in hits_raw:
    clean = line.strip()
    if not clean:
        continue
    # Ignore obvious placeholders/interpolation examples.
    if "${" in clean or "YOUR_" in clean or "..." in clean:
        continue
    redacted = re.sub(r"(sk-)[A-Za-z0-9]{8,}", r"\1***REDACTED***", clean)
    redacted = re.sub(r"(AIza)[0-9A-Za-z_-]{8,}", r"\1***REDACTED***", redacted)
    file_part = redacted.split(":", 1)[0]
    if ".test." in file_part or file_part.endswith(".spec.ts") or file_part.endswith("/schema.ts"):
        info_findings.append(redacted)
        continue
    critical_findings.append(redacted)

critical = len(critical_findings)
warnings = 0
if config_perm not in {"600", "640"} and config_perm not in {"missing", "unknown"}:
    warnings += 1
if cred_perm not in {"700", "750"} and cred_perm not in {"missing", "unknown"}:
    warnings += 1
info_count = len(info_findings)

now = datetime.now(tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
md = []
md.append(f"# Security Review ({now})")
md.append("")
md.append(f"- critical_findings: {critical}")
md.append(f"- warnings: {warnings}")
md.append(f"- informational_findings: {info_count}")
md.append(f"- threat_model: {threat_model_path}")
md.append(f"- config_perm: {config_perm}")
md.append(f"- credentials_perm: {cred_perm}")
md.append("")
md.append("## Secret Scan")
if critical_findings:
    for item in critical_findings[:20]:
        md.append(f"- {item}")
else:
    md.append("- no plaintext secret patterns detected in scanned paths")
if info_findings:
    md.append("")
    md.append("## Informational (tests/fixtures)")
    for item in info_findings[:20]:
        md.append(f"- {item}")
md.append("")
md.append("## Next Step")
if critical == 0 and warnings == 0:
    md.append("- Security baseline is green.")
elif critical > 0:
    md.append("- Rotate and remove leaked secrets immediately, then rerun review.")
else:
    md.append("- Review informational findings and file permissions, then rerun review.")

with open(report_md, "w", encoding="utf-8") as f:
    f.write("\n".join(md) + "\n")

payload = {
    "generatedAt": datetime.now(tz=timezone.utc).isoformat(),
    "criticalFindings": critical,
    "warnings": warnings,
    "informationalFindings": info_count,
    "threatModel": threat_model_path,
    "configPerm": config_perm,
    "credentialsPerm": cred_perm,
    "criticalFindingsList": critical_findings,
    "informationalFindingsList": info_findings,
}
with open(report_json, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
    f.write("\n")

print(report_md)
print(report_json)
PY

echo "Security review report: $report_md"

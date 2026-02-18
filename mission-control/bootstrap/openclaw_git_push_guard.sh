#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
SHARED_DIR="$STATE_ROOT/workspace/shared"
TOKEN_PATH="$SHARED_DIR/PUSH_APPROVAL_TOKEN.json"
HOOKS_DIR="${HOOKS_DIR:-$STATE_ROOT/git-hooks}"
HOOK_PATH="$HOOKS_DIR/pre-push"

usage() {
  cat <<'EOF'
Usage:
  openclaw_git_push_guard.sh install
  openclaw_git_push_guard.sh approve [--by <name>] [--ttl-minutes <n>] [--reason <text>]
  openclaw_git_push_guard.sh status

Notes:
- install: sets global git core.hooksPath to ~/.openclaw/git-hooks and installs pre-push guard.
- approve: creates one-time push token consumed by next successful push.
- status: prints current token state.
EOF
}

ensure_token_file() {
  mkdir -p "$SHARED_DIR"
  if [[ ! -f "$TOKEN_PATH" ]]; then
    cat >"$TOKEN_PATH" <<'EOF'
{
  "schemaVersion": "mission-control.push-approval.v1",
  "token": null,
  "approvedBy": null,
  "approvedAtUtc": null,
  "expiresAtUtc": null,
  "reason": null
}
EOF
  fi
}

install_hook() {
  mkdir -p "$HOOKS_DIR"
  cat >"$HOOK_PATH" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${OPENCLAW_STATE_DIR:-$HOME/.openclaw}"
TOKEN_PATH="$STATE_ROOT/workspace/shared/PUSH_APPROVAL_TOKEN.json"

if [[ ! -f "$TOKEN_PATH" ]]; then
  echo "PUSH_APPROVAL_REQUIRED: missing $TOKEN_PATH"
  echo "Run: mission-control/bootstrap/openclaw_git_push_guard.sh approve --by <name> --reason \"<reason>\""
  exit 1
fi

python3 - "$TOKEN_PATH" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

path = Path(sys.argv[1]).expanduser()
try:
    data = json.loads(path.read_text(encoding="utf-8"))
except Exception:
    print(f"PUSH_APPROVAL_REQUIRED: invalid token file {path}")
    raise SystemExit(1)

token = str(data.get("token") or "").strip()
expires_raw = str(data.get("expiresAtUtc") or "").strip()
if not token or not expires_raw:
    print("PUSH_APPROVAL_REQUIRED: token missing or expired")
    raise SystemExit(1)

try:
    expires = datetime.fromisoformat(expires_raw.replace("Z", "+00:00"))
except Exception:
    print("PUSH_APPROVAL_REQUIRED: invalid expiresAtUtc")
    raise SystemExit(1)

now = datetime.now(timezone.utc)
if expires <= now:
    print("PUSH_APPROVAL_REQUIRED: token expired")
    raise SystemExit(1)

# One-time consumption on successful validation.
data["token"] = None
data["approvedBy"] = None
data["approvedAtUtc"] = None
data["expiresAtUtc"] = None
data["reason"] = None
path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print("push-guard: approval token accepted and consumed")
PY
EOF
  chmod +x "$HOOK_PATH"
  git config --global core.hooksPath "$HOOKS_DIR"
  echo "Installed pre-push guard: $HOOK_PATH"
  echo "Global hooksPath set to: $(git config --global core.hooksPath)"
}

approve_token() {
  local approved_by="operator"
  local ttl_minutes="20"
  local reason="approved push"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --by)
        approved_by="${2:-operator}"
        shift 2
        ;;
      --ttl-minutes)
        ttl_minutes="${2:-20}"
        shift 2
        ;;
      --reason)
        reason="${2:-approved push}"
        shift 2
        ;;
      *)
        echo "Unknown option: $1" >&2
        usage
        exit 1
        ;;
    esac
  done

  ensure_token_file
  python3 - "$TOKEN_PATH" "$approved_by" "$ttl_minutes" "$reason" <<'PY'
import json
import sys
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

path = Path(sys.argv[1]).expanduser()
approved_by = str(sys.argv[2]).strip() or "operator"
try:
    ttl = int(sys.argv[3])
except Exception:
    ttl = 20
ttl = max(1, min(240, ttl))
reason = str(sys.argv[4]).strip() or "approved push"

try:
    data = json.loads(path.read_text(encoding="utf-8"))
except Exception:
    data = {
        "schemaVersion": "mission-control.push-approval.v1",
        "token": None,
        "approvedBy": None,
        "approvedAtUtc": None,
        "expiresAtUtc": None,
        "reason": None,
    }

now = datetime.now(timezone.utc)
expires = now + timedelta(minutes=ttl)
data["schemaVersion"] = "mission-control.push-approval.v1"
data["token"] = str(uuid.uuid4())
data["approvedBy"] = approved_by
data["approvedAtUtc"] = now.isoformat().replace("+00:00", "Z")
data["expiresAtUtc"] = expires.isoformat().replace("+00:00", "Z")
data["reason"] = reason
path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

print(f"Push approval granted until {data['expiresAtUtc']} (UTC)")
PY
}

status_token() {
  ensure_token_file
  python3 - "$TOKEN_PATH" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1]).expanduser()
data = json.loads(path.read_text(encoding="utf-8"))
print(json.dumps(data, indent=2, ensure_ascii=False))
PY
}

cmd="${1:-}"
case "$cmd" in
  install)
    shift
    ensure_token_file
    install_hook
    ;;
  approve)
    shift
    approve_token "$@"
    ;;
  status)
    shift
    status_token
    ;;
  *)
    usage
    exit 1
    ;;
esac

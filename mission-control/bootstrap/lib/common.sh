#!/usr/bin/env bash

mc_require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

mc_acquire_run_lock() {
  local run_lock_dir="$1"
  local run_label="$2"
  mkdir -p "$(dirname "$run_lock_dir")"
  if ! mkdir "$run_lock_dir" 2>/dev/null; then
    echo "$run_label: another run is in progress; skipping."
    exit 0
  fi
  trap 'rmdir "$run_lock_dir" >/dev/null 2>&1 || true' EXIT
}

mc_resolve_default_delivery_to() {
  local state_root="$1"
  local delivery_channel="$2"

  python3 - "$state_root/openclaw.json" "$delivery_channel" <<'PY'
import json
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1]).expanduser()
channel = sys.argv[2].strip().lower()
if not cfg_path.exists():
    print("")
    raise SystemExit(0)

try:
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
except Exception:
    print("")
    raise SystemExit(0)

raw = cfg.get("env", {}).get("OPENCLAW_A2A_TRACE_TO")
if not isinstance(raw, str):
    print("")
    raise SystemExit(0)

value = raw.strip()
if not value:
    print("")
    raise SystemExit(0)

if ":" in value:
    prefix, rest = value.split(":", 1)
    if prefix.strip().lower() == channel:
        print(rest.strip())
        raise SystemExit(0)

if channel == "telegram":
    print(value)
else:
    print("")
PY
}

mc_configure_delivery_flags() {
  local state_root="$1"
  local delivery_channel="$2"
  local delivery_to="$3"
  local enable_dialog_delivery="$4"

  MC_RESOLVED_DELIVERY_TO="$delivery_to"
  if [[ -z "$MC_RESOLVED_DELIVERY_TO" ]]; then
    MC_RESOLVED_DELIVERY_TO="$(mc_resolve_default_delivery_to "$state_root" "$delivery_channel")"
  fi

  if [[ "$enable_dialog_delivery" == "1" && -n "$MC_RESOLVED_DELIVERY_TO" ]]; then
    MC_DELIVERY_FLAGS=(
      --announce
      --channel "$delivery_channel"
      --to "$MC_RESOLVED_DELIVERY_TO"
      --best-effort-deliver
    )
  else
    MC_DELIVERY_FLAGS=(--no-deliver --best-effort-deliver)
  fi
}

mc_cron_id_by_name() {
  local openclaw_bin="$1"
  local target="$2"
  local cron_json
  cron_json="$("$openclaw_bin" cron list --json)"
  python3 - "$target" "$cron_json" <<'PY'
import json
import sys

target = sys.argv[1]
data = json.loads(sys.argv[2])
jobs = data.get("jobs", []) if isinstance(data, dict) else data
for job in jobs:
    if isinstance(job, dict) and job.get("name") == target:
        print(job.get("id", ""))
        break
else:
    print("")
PY
}

mc_cron_name_exists_from_json() {
  local target="$1"
  local cron_json="$2"
  python3 - "$target" "$cron_json" <<'PY'
import json
import sys

target = sys.argv[1]
data = json.loads(sys.argv[2])
jobs = data.get("jobs", []) if isinstance(data, dict) else data
print("yes" if any(isinstance(job, dict) and job.get("name") == target for job in jobs) else "no")
PY
}

mc_cron_id_by_name_from_json() {
  local target="$1"
  local cron_json="$2"
  python3 - "$target" "$cron_json" <<'PY'
import json
import sys

target = sys.argv[1]
data = json.loads(sys.argv[2])
jobs = data.get("jobs", []) if isinstance(data, dict) else data
for job in jobs:
    if isinstance(job, dict) and job.get("name") == target:
        print(job.get("id", ""))
        break
else:
    print("")
PY
}

mc_refresh_cron_cache() {
  local openclaw_bin="$1"
  local cache_var="$2"
  local cron_json
  cron_json="$("$openclaw_bin" cron list --json)"
  printf -v "$cache_var" '%s' "$cron_json"
}

mc_cron_name_exists_cached() {
  local openclaw_bin="$1"
  local target="$2"
  local cache_var="$3"
  local cron_json="${!cache_var:-}"
  if [[ -z "$cron_json" ]]; then
    mc_refresh_cron_cache "$openclaw_bin" "$cache_var"
    cron_json="${!cache_var:-}"
  fi
  mc_cron_name_exists_from_json "$target" "$cron_json"
}

mc_cron_id_by_name_cached() {
  local openclaw_bin="$1"
  local target="$2"
  local cache_var="$3"
  local cron_json="${!cache_var:-}"
  if [[ -z "$cron_json" ]]; then
    mc_refresh_cron_cache "$openclaw_bin" "$cache_var"
    cron_json="${!cache_var:-}"
  fi
  mc_cron_id_by_name_from_json "$target" "$cron_json"
}

mc_disable_cron_by_name() {
  local openclaw_bin="$1"
  local target="$2"
  local id
  id="$(mc_cron_id_by_name "$openclaw_bin" "$target")"
  if [[ -n "$id" ]]; then
    "$openclaw_bin" cron disable "$id" >/dev/null
    echo "Disabled model cron '$target'."
  fi
}

mc_disable_cron_by_name_cached() {
  local openclaw_bin="$1"
  local target="$2"
  local cache_var="$3"
  local id
  id="$(mc_cron_id_by_name_cached "$openclaw_bin" "$target" "$cache_var")"
  if [[ -n "$id" ]]; then
    "$openclaw_bin" cron disable "$id" >/dev/null
    echo "Disabled model cron '$target'."
  fi
}

mc_upsert_openclaw_cron_job() {
  local openclaw_bin="$1"
  local name="$2"
  local cron_expr="$3"
  local agent="$4"
  local message="$5"
  shift 5
  local id
  local cache_var="${MC_CRON_CACHE_VAR:-}"
  if [[ -n "$cache_var" ]]; then
    id="$(mc_cron_id_by_name_cached "$openclaw_bin" "$name" "$cache_var")"
  else
    id="$(mc_cron_id_by_name "$openclaw_bin" "$name")"
  fi

  if [[ -n "$id" ]]; then
    "$openclaw_bin" cron edit "$id" \
      --cron "$cron_expr" \
      --agent "$agent" \
      --session isolated \
      --wake next-heartbeat \
      --message "$message" \
      "$@"
    echo "Updated cron: $name"
    return 0
  fi

  "$openclaw_bin" cron add \
    --name "$name" \
    --cron "$cron_expr" \
    --agent "$agent" \
    --session isolated \
    --wake next-heartbeat \
    --message "$message" \
    "$@"
  echo "Created cron: $name"
}

mc_upsert_native_cron_line() {
  local line="$1"
  local tag="$2"
  local lock_file="$3"
  python3 - "$line" "$tag" "$lock_file" <<'PY'
import fcntl
import subprocess
import sys
import time
from pathlib import Path

line = sys.argv[1]
tag = sys.argv[2]
lock_path = Path(sys.argv[3]).expanduser()
lock_path.parent.mkdir(parents=True, exist_ok=True)

def run_with_retry(args, *, stdin_text=None, attempts=4, timeout=20):
    last = None
    for idx in range(attempts):
        try:
            proc = subprocess.run(
                args,
                text=True,
                input=stdin_text,
                capture_output=True,
                check=False,
                timeout=timeout,
            )
            if proc.returncode == 0:
                return proc
            last = proc
        except subprocess.TimeoutExpired:
            last = None
        if idx + 1 < attempts:
            time.sleep(1.0)
    return last

with lock_path.open("a+", encoding="utf-8") as lockf:
    fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)

    current = ""
    proc = run_with_retry(["crontab", "-l"], timeout=20)
    if proc is None:
        raise SystemExit("crontab -l timed out (possible lock contention)")
    if proc.returncode == 0:
        current = proc.stdout

    rows = [r for r in current.splitlines() if tag not in r]
    rows.append(line)
    next_text = "\n".join(r for r in rows if r.strip()) + "\n"

    apply_proc = run_with_retry(["crontab", "-"], stdin_text=next_text, timeout=20)
    if apply_proc is None:
        raise SystemExit("crontab update timed out (possible lock contention)")
    if apply_proc.returncode != 0:
        raise SystemExit((apply_proc.stderr or apply_proc.stdout or "failed to update crontab").strip())
PY
}

mc_agent_exists() {
  local openclaw_bin="$1"
  local agent_id="$2"
  local agents_json
  agents_json="$("$openclaw_bin" agents list --json)"
  python3 - "$agent_id" "$agents_json" <<'PY'
import json
import sys

agent_id = sys.argv[1]
items = json.loads(sys.argv[2])
print("yes" if any(isinstance(item, dict) and item.get("id") == agent_id for item in items) else "no")
PY
}

mc_ensure_agent_exists() {
  local openclaw_bin="$1"
  local agent_id="$2"
  local workspace="$3"
  local exists
  exists="$(mc_agent_exists "$openclaw_bin" "$agent_id")"
  if [[ "$exists" != "yes" ]]; then
    "$openclaw_bin" agents add "$agent_id" --workspace "$workspace" --non-interactive >/dev/null
    echo "Created missing agent '$agent_id' ($workspace)."
  fi
}

mc_json_string_literal() {
  python3 - "$1" <<'PY'
import json
import sys

print(json.dumps(sys.argv[1]))
PY
}

mc_set_config_if_changed() {
  local openclaw_bin="$1"
  local key="$2"
  local desired="$3"
  local current

  current="$("$openclaw_bin" config get "$key" 2>/dev/null || true)"
  if [[ "$current" == "$desired" ]]; then
    return 0
  fi

  "$openclaw_bin" config set "$key" "$(mc_json_string_literal "$desired")" >/dev/null
}

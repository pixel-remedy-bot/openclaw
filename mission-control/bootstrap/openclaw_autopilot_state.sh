#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
AUTOPILOT_DIR="$WORKSPACE_MAIN/control-loop/autopilot"
STATE_FILE="$AUTOPILOT_DIR/state.json"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENCLAW_BIN="${OPENCLAW_BIN:-openclaw}"

usage() {
  cat <<'USAGE'
Usage:
  openclaw_autopilot_state.sh init
  openclaw_autopilot_state.sh enable --task "<text>" [--max-rounds N] [--max-iter N] [--max-hours N] [--max-budget USD] [--no-progress N] [--stop GREEN|ACCEPTANCE_PASS] [--repo-path <path>] [--repo-url <url>] [--branch <name>] [--build-cmd <cmd>] [--test-cmd <cmd>] [--check-cmd <cmd>]
  openclaw_autopilot_state.sh disable [--reason "<text>"]
  openclaw_autopilot_state.sh guard
  openclaw_autopilot_state.sh cycle [--refresh-reports 1|0]
  openclaw_autopilot_state.sh status
USAGE
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

require_cmd python3
mkdir -p "$AUTOPILOT_DIR"

cmd="${1:-}"
if [[ -z "$cmd" ]]; then
  usage
  exit 2
fi
shift || true

python3 - "$cmd" "$STATE_FILE" "$SCRIPT_DIR" "$OPENCLAW_BIN" "$@" <<'PY'
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

cmd = sys.argv[1]
state_file = Path(sys.argv[2]).expanduser()
script_dir = Path(sys.argv[3]).expanduser()
openclaw_bin_hint = sys.argv[4]
argv = sys.argv[5:]


def parse_flags(items: List[str]) -> Dict[str, str]:
    out: Dict[str, str] = {}
    i = 0
    while i < len(items):
        key = items[i]
        if not key.startswith("--"):
            i += 1
            continue
        name = key[2:]
        val = "true"
        if i + 1 < len(items) and not items[i + 1].startswith("--"):
            val = items[i + 1]
            i += 1
        out[name] = val
        i += 1
    return out


def now_utc() -> datetime:
    return datetime.now(tz=timezone.utc)


def now_iso() -> str:
    return now_utc().strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value: Any) -> Optional[datetime]:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except Exception:
        return None


def elapsed_hours_since(started_at_utc: Any) -> float:
    started = parse_iso(started_at_utc)
    if not started:
        return 0.0
    delta = now_utc() - started
    return max(0.0, delta.total_seconds() / 3600.0)


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except Exception:
        return ""


def write_atomic(path: Path, data: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def with_locked_state(mutator):
    lock_path = state_file.with_suffix(state_file.suffix + ".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+", encoding="utf-8") as lockf:
        fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
        try:
            current = {}
            if state_file.exists():
                try:
                    current = json.loads(state_file.read_text(encoding="utf-8"))
                except Exception:
                    current = {}
            if not isinstance(current, dict):
                current = {}
            next_state, result = mutator(current)
            write_atomic(state_file, next_state)
            return result
        finally:
            fcntl.flock(lockf.fileno(), fcntl.LOCK_UN)


def try_acquire_cycle_lock() -> Optional[Any]:
    lock_path = state_file.with_name("cycle.lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lockf = lock_path.open("a+", encoding="utf-8")
    try:
        fcntl.flock(lockf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lockf.close()
        return None
    return lockf


def run_cmd(parts: List[str], env: Optional[Dict[str, str]] = None) -> Dict[str, Any]:
    try:
        proc = subprocess.run(parts, text=True, capture_output=True, check=False, env=env)
    except OSError as err:
        return {
            "ok": False,
            "cmd": parts,
            "code": 127,
            "stdout": "",
            "stderr": str(err),
        }
    return {
        "ok": proc.returncode == 0,
        "cmd": parts,
        "code": proc.returncode,
        "stdout": (proc.stdout or "").strip(),
        "stderr": (proc.stderr or "").strip(),
    }


def resolve_openclaw_bin(cmd_hint: str) -> Optional[str]:
    hint = (cmd_hint or "").strip() or "openclaw"
    if "/" in hint:
        p = Path(hint).expanduser()
        if p.exists() and os.access(p, os.X_OK):
            return str(p)
    resolved = shutil.which(hint)
    if resolved:
        return resolved
    fallback = [
        str(Path.home() / "Library/pnpm/openclaw"),
        "/opt/homebrew/bin/openclaw",
        "/usr/local/bin/openclaw",
        "/usr/bin/openclaw",
    ]
    for candidate in fallback:
        p = Path(candidate)
        if p.exists() and os.access(candidate, os.X_OK):
            return candidate
    return None


openclaw_bin = resolve_openclaw_bin(openclaw_bin_hint)


def usage_total_cost_usd() -> Optional[float]:
    if not isinstance(openclaw_bin, str):
        return None
    probe = run_cmd([openclaw_bin, "gateway", "usage-cost", "--json", "--days", "1"])
    if not probe["ok"]:
        return None
    try:
        payload = json.loads(probe["stdout"])
        totals = payload.get("totals") if isinstance(payload, dict) else None
        val = totals.get("totalCost") if isinstance(totals, dict) else None
        return float(val) if isinstance(val, (int, float)) else None
    except Exception:
        return None


def parse_metric(text: str, name: str) -> Optional[float]:
    m = re.search(rf"{re.escape(name)}:\s*([0-9]+(?:\.[0-9]+)?)", text)
    if not m:
        return None
    try:
        return float(m.group(1))
    except Exception:
        return None


def latest_ui_proof_sla_breaches() -> float:
    latest = state_file.parent.parent / "LATEST.md"
    text = read_text(latest)
    required = parse_metric(text, "frontend_screenshot_required_window_60m")
    if isinstance(required, float) and required <= 0.0:
        return 0.0
    value = parse_metric(text, "ui_proof_sla_breaches_window_60m")
    return float(value or 0.0)


def init_state() -> Dict[str, Any]:
    return {
        "enabled": False,
        "task": "",
        "startedAtUtc": None,
        "stoppedAtUtc": None,
        "stopReason": "",
        "maxRepairRounds": 8,
        "maxIterationsPerRound": 3,
        "maxDurationHours": 8.0,
        "maxBudgetUsd": 15.0,
        "noProgressLimit": 3,
        "stopCondition": "GREEN",
        "currentRound": 0,
        "totalCycles": 0,
        "consecutiveNoProgress": 0,
        "lastProgressRound": 0,
        "lastCycleFingerprint": "",
        "lastCycleAtUtc": None,
        "lastCycleDurationSec": 0.0,
        "lastGuardCode": "UNINITIALIZED",
        "lastGuardReason": "",
        "lastResult": "IDLE",
        "repoPath": "",
        "repoUrl": "",
        "branch": "",
        "buildCmd": "",
        "testCmd": "",
        "checkCmd": "",
        "budgetBaselineCostUsd": 0.0,
        "observedBudgetUsd": 0.0,
        "lastObservedTotalCostUsd": 0.0,
        "elapsedHours": 0.0,
        "updatedAtUtc": now_iso(),
    }


def merge_defaults(state: Dict[str, Any]) -> Dict[str, Any]:
    base = init_state()
    for key, value in base.items():
        state.setdefault(key, value)
    return state


def evaluate_guard(state: Dict[str, Any]) -> Tuple[bool, str, str, Optional[float], float]:
    state = merge_defaults(state)
    if not state.get("enabled"):
        return (False, "AUTOPILOT_DISABLED", "autopilot disabled", usage_total_cost_usd(), float(state.get("observedBudgetUsd", 0.0) or 0.0))

    total_cost = usage_total_cost_usd()
    baseline = float(state.get("budgetBaselineCostUsd", 0.0) or 0.0)
    observed_budget = float(state.get("observedBudgetUsd", 0.0) or 0.0)
    if isinstance(total_cost, float):
        observed_budget = max(0.0, total_cost - baseline)

    elapsed_hours = elapsed_hours_since(state.get("startedAtUtc"))

    if int(state.get("currentRound", 0) or 0) >= int(state.get("maxRepairRounds", 1) or 1):
        return (False, "HARD_STOP_MAX_ROUNDS", "currentRound reached maxRepairRounds", total_cost, observed_budget)
    if elapsed_hours >= float(state.get("maxDurationHours", 0.5) or 0.5):
        return (False, "HARD_STOP_MAX_DURATION", "elapsed hours reached maxDurationHours", total_cost, observed_budget)
    if observed_budget >= float(state.get("maxBudgetUsd", 1.0) or 1.0):
        return (False, "HARD_STOP_MAX_BUDGET", "observed budget reached maxBudgetUsd", total_cost, observed_budget)
    if int(state.get("consecutiveNoProgress", 0) or 0) >= int(state.get("noProgressLimit", 1) or 1):
        return (False, "HARD_STOP_NO_PROGRESS", "consecutiveNoProgress reached noProgressLimit", total_cost, observed_budget)
    if latest_ui_proof_sla_breaches() > 0:
        return (False, "HARD_STOP_UI_PROOF_SLA", "ui proof SLA breached (5m)", total_cost, observed_budget)

    return (True, "OK", "within limits", total_cost, observed_budget)


def set_stopped_state(state: Dict[str, Any], guard_code: str, guard_reason: str) -> Dict[str, Any]:
    state = merge_defaults(state)
    state["enabled"] = False
    state["stoppedAtUtc"] = now_iso()
    state["stopReason"] = f"{guard_code}: {guard_reason}"
    state["lastGuardCode"] = guard_code
    state["lastGuardReason"] = guard_reason
    state["lastResult"] = f"STOPPED: {guard_code}"
    state["updatedAtUtc"] = now_iso()
    return state


def stop_condition_met(state: Dict[str, Any]) -> Tuple[bool, str]:
    stop_condition = str(state.get("stopCondition", "GREEN") or "GREEN").strip().upper()
    if stop_condition == "GREEN":
        heal_path = state_file.parent.parent / "self-heal" / "latest.json"
        try:
            data = json.loads(read_text(heal_path))
            decision = str(data.get("decision", "")).strip().upper()
            reasons = [str(x) for x in data.get("reasons", []) if isinstance(x, str)]
            if decision == "DONE" and any("Healthy KPI window" in r for r in reasons):
                return True, "GREEN"
        except Exception:
            return False, "GREEN"
        return False, "GREEN"

    if stop_condition == "ACCEPTANCE_PASS":
        acceptance_path = state_file.parent.parent / "scale" / "ACCEPTANCE_LATEST.md"
        text = read_text(acceptance_path).upper()
        if "VERDICT: PASS" in text or "PASS" in text:
            return True, "ACCEPTANCE_PASS"
    return False, stop_condition


def cycle_fingerprint(parts: List[str]) -> str:
    h = hashlib.sha256()
    for part in parts:
        h.update(part.encode("utf-8", errors="ignore"))
        h.update(b"\n")
    return h.hexdigest()


def run_cycle(refresh_reports: bool) -> Dict[str, Any]:
    start_ts = time.time()

    # Phase A: guard + start round (atomic)
    def start_mutator(current: dict[str, Any]):
        state = merge_defaults(current)
        allowed, guard_code, guard_reason, total_cost, observed_budget = evaluate_guard(state)
        state["elapsedHours"] = elapsed_hours_since(state.get("startedAtUtc"))
        if isinstance(total_cost, float):
            state["lastObservedTotalCostUsd"] = total_cost
        state["observedBudgetUsd"] = observed_budget
        state["lastGuardCode"] = guard_code
        state["lastGuardReason"] = guard_reason

        if not allowed:
            if guard_code != "AUTOPILOT_DISABLED":
                state = set_stopped_state(state, guard_code, guard_reason)
            else:
                state["lastResult"] = "IDLE"
                state["updatedAtUtc"] = now_iso()
            return state, {
                "status": "IDLE" if guard_code == "AUTOPILOT_DISABLED" else "STOPPED",
                "guardCode": guard_code,
                "guardReason": guard_reason,
                "state": state,
            }

        state["currentRound"] = int(state.get("currentRound", 0) or 0) + 1
        state["totalCycles"] = int(state.get("totalCycles", 0) or 0) + 1
        state["lastCycleAtUtc"] = now_iso()
        state["lastResult"] = "RUNNING"
        state["updatedAtUtc"] = now_iso()
        return state, {
            "status": "RUNNING",
            "guardCode": guard_code,
            "guardReason": guard_reason,
            "round": state["currentRound"],
            "state": state,
        }

    started = with_locked_state(start_mutator)
    if started["status"] != "RUNNING":
        return started

    # Phase B: deterministic loop executor (no model)
    commands: List[Dict[str, Any]] = []
    if refresh_reports:
        commands.append(run_cmd([str(script_dir / "openclaw_control_loop_report.sh")]))
    commands.append(run_cmd([str(script_dir / "openclaw_control_loop_self_heal.sh")], env={**os.environ, "REFRESH_REPORTS": "0"}))

    state_snapshot = started["state"]
    repo_path = str(state_snapshot.get("repoPath", "") or "").strip()
    build_cmd = str(state_snapshot.get("buildCmd", "") or "").strip()
    test_cmd = str(state_snapshot.get("testCmd", "") or "").strip()
    check_cmd = str(state_snapshot.get("checkCmd", "") or "").strip()

    build_result = {
        "ok": True,
        "skipped": True,
        "code": 0,
        "stderr": "",
        "stdout": "",
    }
    if repo_path:
        env = dict(os.environ)
        env["MAX_ATTEMPTS"] = str(int(state_snapshot.get("maxIterationsPerRound", 3) or 3))
        if build_cmd:
            env["BUILD_CMD"] = build_cmd
        if test_cmd:
            env["TEST_CMD"] = test_cmd
        if check_cmd:
            env["CHECK_CMD"] = check_cmd
        build_result = run_cmd([str(script_dir / "openclaw_build_autofix.sh"), repo_path], env=env)
        build_result["skipped"] = False
        commands.append(build_result)

    control_latest = read_text(state_file.parent.parent / "LATEST.md")
    self_heal_latest = read_text(state_file.parent.parent / "self-heal" / "latest.json")
    finger = cycle_fingerprint([
        control_latest,
        self_heal_latest,
        json.dumps({"buildOk": build_result.get("ok"), "buildSkipped": build_result.get("skipped")}, sort_keys=True),
    ])

    stop_met, stop_tag = stop_condition_met(state_snapshot)
    duration_sec = max(0.0, time.time() - start_ts)

    # Phase C: finalize state atomically + post-guard hard stop
    def finalize_mutator(current: dict[str, Any]):
        state = merge_defaults(current)

        progress = state.get("lastCycleFingerprint") != finger
        if progress:
            state["consecutiveNoProgress"] = 0
            state["lastProgressRound"] = int(state.get("currentRound", 0) or 0)
        else:
            state["consecutiveNoProgress"] = int(state.get("consecutiveNoProgress", 0) or 0) + 1

        state["lastCycleFingerprint"] = finger
        state["lastCycleDurationSec"] = round(duration_sec, 3)

        if stop_met:
            state["enabled"] = False
            state["stoppedAtUtc"] = now_iso()
            state["stopReason"] = f"STOP_CONDITION_MET:{stop_tag}"
            state["lastResult"] = f"STOP_CONDITION_MET:{stop_tag}"
        elif not build_result.get("ok", False):
            state["lastResult"] = "BUILD_LOOP_BLOCKED"
        elif progress:
            state["lastResult"] = "PROGRESS"
        else:
            state["lastResult"] = "NO_PROGRESS"

        allowed, guard_code, guard_reason, total_cost, observed_budget = evaluate_guard(state)
        state["elapsedHours"] = elapsed_hours_since(state.get("startedAtUtc"))
        if isinstance(total_cost, float):
            state["lastObservedTotalCostUsd"] = total_cost
        state["observedBudgetUsd"] = observed_budget
        state["lastGuardCode"] = guard_code
        state["lastGuardReason"] = guard_reason

        if not allowed and guard_code != "AUTOPILOT_DISABLED":
            state = set_stopped_state(state, guard_code, guard_reason)

        state["updatedAtUtc"] = now_iso()

        result = {
            "status": "STOPPED" if not state.get("enabled") else "RUNNING",
            "guardCode": guard_code,
            "guardReason": guard_reason,
            "progress": progress,
            "stopConditionMet": stop_met,
            "stopCondition": stop_tag,
            "round": int(state.get("currentRound", 0) or 0),
            "commands": commands,
            "state": state,
        }
        return state, result

    return with_locked_state(finalize_mutator)


flags = parse_flags(argv)

if cmd == "init":
    result = with_locked_state(lambda current: (merge_defaults(current), {
        "status": "OK",
        "cmd": "init",
        "stateFile": str(state_file),
    }))
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

if cmd == "enable":
    task = (flags.get("task") or "").strip()
    if not task:
        raise SystemExit("enable requires --task")

    stop = (flags.get("stop") or "GREEN").strip().upper()
    if stop not in {"GREEN", "ACCEPTANCE_PASS"}:
        raise SystemExit("Invalid --stop (GREEN|ACCEPTANCE_PASS)")

    max_rounds = max(1, int(float(flags.get("max-rounds", "8") or "8")))
    max_iter = max(1, int(float(flags.get("max-iter", "3") or "3")))
    max_hours = max(0.5, float(flags.get("max-hours", "8") or "8"))
    max_budget = max(1.0, float(flags.get("max-budget", "15") or "15"))
    no_progress = max(1, int(float(flags.get("no-progress", "3") or "3")))

    repo_path = (flags.get("repo-path") or "").strip()
    repo_url = (flags.get("repo-url") or "").strip()
    branch = (flags.get("branch") or "").strip()
    build_cmd = (flags.get("build-cmd") or "").strip()
    test_cmd = (flags.get("test-cmd") or "").strip()
    check_cmd = (flags.get("check-cmd") or "").strip()

    initial_total = usage_total_cost_usd()
    baseline = initial_total if isinstance(initial_total, float) else 0.0

    def enable_mutator(current: dict[str, Any]):
        state = merge_defaults(current)
        state.update(
            {
                "enabled": True,
                "task": task,
                "startedAtUtc": now_iso(),
                "stoppedAtUtc": None,
                "stopReason": "",
                "maxRepairRounds": max_rounds,
                "maxIterationsPerRound": max_iter,
                "maxDurationHours": max_hours,
                "maxBudgetUsd": max_budget,
                "noProgressLimit": no_progress,
                "stopCondition": stop,
                "currentRound": 0,
                "totalCycles": 0,
                "consecutiveNoProgress": 0,
                "lastProgressRound": 0,
                "lastCycleFingerprint": "",
                "lastCycleAtUtc": None,
                "lastCycleDurationSec": 0.0,
                "lastGuardCode": "OK",
                "lastGuardReason": "enabled",
                "lastResult": "RUNNING",
                "repoPath": repo_path,
                "repoUrl": repo_url,
                "branch": branch,
                "buildCmd": build_cmd,
                "testCmd": test_cmd,
                "checkCmd": check_cmd,
                "budgetBaselineCostUsd": baseline,
                "observedBudgetUsd": 0.0,
                "lastObservedTotalCostUsd": baseline,
                "elapsedHours": 0.0,
                "updatedAtUtc": now_iso(),
            }
        )
        return state, {"status": "OK", "cmd": "enable", "state": state}

    print(json.dumps(with_locked_state(enable_mutator), ensure_ascii=False))
    raise SystemExit(0)

if cmd == "disable":
    reason = (flags.get("reason") or "").strip()

    def disable_mutator(current: dict[str, Any]):
        state = merge_defaults(current)
        state["enabled"] = False
        state["stoppedAtUtc"] = now_iso()
        state["stopReason"] = reason or "operator stop"
        state["lastResult"] = f"STOPPED: {state['stopReason']}"
        state["updatedAtUtc"] = now_iso()
        return state, {"status": "OK", "cmd": "disable", "state": state}

    print(json.dumps(with_locked_state(disable_mutator), ensure_ascii=False))
    raise SystemExit(0)

if cmd == "status":
    def status_mutator(current: dict[str, Any]):
        state = merge_defaults(current)
        return state, {"status": "OK", "cmd": "status", "state": state}

    print(json.dumps(with_locked_state(status_mutator), ensure_ascii=False))
    raise SystemExit(0)

if cmd == "guard":
    def guard_mutator(current: dict[str, Any]):
        state = merge_defaults(current)
        allowed, guard_code, guard_reason, total_cost, observed_budget = evaluate_guard(state)
        state["elapsedHours"] = elapsed_hours_since(state.get("startedAtUtc"))
        if isinstance(total_cost, float):
            state["lastObservedTotalCostUsd"] = total_cost
        state["observedBudgetUsd"] = observed_budget
        state["lastGuardCode"] = guard_code
        state["lastGuardReason"] = guard_reason
        if not allowed and guard_code != "AUTOPILOT_DISABLED":
            state = set_stopped_state(state, guard_code, guard_reason)
        else:
            state["updatedAtUtc"] = now_iso()
        return state, {
            "status": "OK",
            "cmd": "guard",
            "allowed": allowed,
            "guardCode": guard_code,
            "guardReason": guard_reason,
            "state": state,
        }

    print(json.dumps(with_locked_state(guard_mutator), ensure_ascii=False))
    raise SystemExit(0)

if cmd == "cycle":
    refresh_reports = (flags.get("refresh-reports") or "1").strip() != "0"
    cycle_lock = try_acquire_cycle_lock()
    if cycle_lock is None:
        print(json.dumps({
            "status": "SKIPPED",
            "cmd": "cycle",
            "reason": "CYCLE_ALREADY_RUNNING",
        }, ensure_ascii=False))
        raise SystemExit(0)
    try:
        print(json.dumps(run_cycle(refresh_reports=refresh_reports), ensure_ascii=False))
    finally:
        try:
            fcntl.flock(cycle_lock.fileno(), fcntl.LOCK_UN)
        finally:
            cycle_lock.close()
    raise SystemExit(0)

raise SystemExit(f"Unsupported command: {cmd}")
PY

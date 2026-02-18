#!/usr/bin/env bash
set -euo pipefail

STATE_ROOT="${STATE_ROOT:-$HOME/.openclaw}"
WORKSPACE_MAIN="${WORKSPACE_MAIN:-$STATE_ROOT/workspace}"
REGISTRY_PATH="${REGISTRY_PATH:-$WORKSPACE_MAIN/memory/REPO_REGISTRY.json}"
BINDINGS_PATH="${BINDINGS_PATH:-$WORKSPACE_MAIN/memory/SESSION_REPO_BINDINGS.json}"

usage() {
  cat <<'EOF'
Usage:
  openclaw_repo_context.sh remember --repo-path <path> [--repo-url <url>] [--alias <name>] [--branch <name>] [--session-key <key>] [--task-id <id>]
  openclaw_repo_context.sh resolve [--repo-path <path>] [--repo-url <url>] [--alias <name>] [--session-key <key>] [--task-id <id>] [--hint <text>]
  openclaw_repo_context.sh list
EOF
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing command: $1" >&2
    exit 1
  fi
}

cmd="${1:-}"
if [[ -z "$cmd" ]]; then
  usage
  exit 2
fi
shift || true

require_cmd python3

mkdir -p "$(dirname "$REGISTRY_PATH")"
mkdir -p "$(dirname "$BINDINGS_PATH")"

if [[ ! -f "$REGISTRY_PATH" ]]; then
  cat >"$REGISTRY_PATH" <<'EOF'
{
  "version": 1,
  "repos": []
}
EOF
fi

if [[ ! -f "$BINDINGS_PATH" ]]; then
  cat >"$BINDINGS_PATH" <<'EOF'
{
  "version": 1,
  "bindings": []
}
EOF
fi

python3 - "$cmd" "$REGISTRY_PATH" "$BINDINGS_PATH" "$@" <<'PY'
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

cmd = sys.argv[1]
registry_path = Path(sys.argv[2]).expanduser()
bindings_path = Path(sys.argv[3]).expanduser()
args = sys.argv[4:]

def now_iso() -> str:
    return datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def parse_flags(items: list[str]) -> dict[str, str]:
    out: dict[str, str] = {}
    i = 0
    while i < len(items):
        part = items[i]
        if not part.startswith("--"):
            i += 1
            continue
        key = part[2:]
        if i + 1 >= len(items) or items[i + 1].startswith("--"):
            out[key] = "true"
            i += 1
            continue
        out[key] = items[i + 1]
        i += 2
    return out

def load_json(path: Path, default_value: Any) -> Any:
    if not path.exists():
        return default_value
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default_value

def write_json(path: Path, data: Any) -> None:
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

def git(path: str, *parts: str) -> str:
    p = subprocess.run(
        ["git", "-C", path, *parts],
        text=True,
        capture_output=True,
        check=False,
    )
    if p.returncode != 0:
        raise RuntimeError((p.stderr or p.stdout or "").strip() or "git command failed")
    return (p.stdout or "").strip()

def norm_path(raw: str) -> str:
    return str(Path(raw).expanduser().resolve())

def validate_repo(repo_path: str, expected_repo_url: Optional[str], expected_branch: Optional[str]) -> tuple[str, str]:
    p = Path(repo_path)
    if not p.exists() or not p.is_dir():
        raise ValueError("REPO_CONTEXT_BLOCKED")
    try:
        inside = git(repo_path, "rev-parse", "--is-inside-work-tree")
    except RuntimeError:
        raise ValueError("REPO_CONTEXT_BLOCKED")
    if inside.strip() != "true":
        raise ValueError("REPO_CONTEXT_BLOCKED")
    origin = ""
    try:
        origin = git(repo_path, "remote", "get-url", "origin")
    except RuntimeError:
        origin = ""
    if expected_repo_url and origin != expected_repo_url:
        raise ValueError("REPO_ORIGIN_MISMATCH")
    branch = ""
    try:
        branch = git(repo_path, "branch", "--show-current")
    except RuntimeError:
        branch = ""
    if expected_branch and branch != expected_branch:
        raise ValueError("REPO_BRANCH_DRIFT")
    return origin, branch

registry = load_json(registry_path, {"version": 1, "repos": []})
bindings = load_json(bindings_path, {"version": 1, "bindings": []})
repos = registry.setdefault("repos", [])
binding_rows = bindings.setdefault("bindings", [])

flags = parse_flags(args)

def json_out(payload: dict[str, Any], code: int = 0) -> None:
    print(json.dumps(payload, ensure_ascii=False))
    raise SystemExit(code)

if cmd == "list":
    repos_sorted = sorted(repos, key=lambda r: r.get("lastUsedAt", ""), reverse=True)
    json_out({"status": "OK", "repos": repos_sorted})

if cmd == "remember":
    repo_path_raw = flags.get("repo-path", "")
    if not repo_path_raw:
        json_out({"status": "ERROR", "code": "REPO_CONTEXT_BLOCKED", "reason": "missing --repo-path"}, 1)
    repo_path = norm_path(repo_path_raw)
    repo_url = flags.get("repo-url") or None
    alias = flags.get("alias") or ""
    branch_expected = flags.get("branch") or None
    session_key = flags.get("session-key") or ""
    task_id = flags.get("task-id") or ""

    try:
        origin, branch = validate_repo(repo_path, repo_url, branch_expected)
    except ValueError as e:
        json_out({"status": "ERROR", "code": str(e)}, 1)

    repo_id = origin or repo_path
    now = now_iso()
    found = None
    for row in repos:
        if row.get("repoId") == repo_id:
            found = row
            break
    if found is None:
        found = {"repoId": repo_id}
        repos.append(found)
    found["repoPath"] = repo_path
    found["repoUrl"] = origin or repo_url or ""
    if alias:
        found["alias"] = alias
    elif not found.get("alias"):
        found["alias"] = Path(repo_path).name
    found["branch"] = branch or branch_expected or ""
    found["lastSeenAt"] = now
    found["lastUsedAt"] = now

    if session_key:
        binding_key = f"{session_key}::{task_id}" if task_id else f"{session_key}::"
        updated = False
        for row in binding_rows:
            row_key = f"{row.get('sessionKey', '')}::{row.get('taskId', '')}"
            if row_key == binding_key:
                row["repoId"] = repo_id
                row["updatedAt"] = now
                updated = True
                break
        if not updated:
            binding_rows.append(
                {
                    "sessionKey": session_key,
                    "taskId": task_id,
                    "repoId": repo_id,
                    "updatedAt": now,
                }
            )

    write_json(registry_path, registry)
    write_json(bindings_path, bindings)
    json_out(
        {
            "status": "OK",
            "code": "REPO_ASSERT_OK",
            "repoPath": repo_path,
            "repoUrl": origin or repo_url or "",
            "branch": branch or branch_expected or "",
            "repoId": repo_id,
            "alias": found.get("alias", ""),
        }
    )

if cmd == "resolve":
    repo_path_raw = flags.get("repo-path") or ""
    repo_url = flags.get("repo-url") or ""
    alias = flags.get("alias") or ""
    session_key = flags.get("session-key") or ""
    task_id = flags.get("task-id") or ""
    hint = (flags.get("hint") or "").lower()

    candidates: list[dict[str, Any]] = []

    if repo_path_raw:
        rp = norm_path(repo_path_raw)
        candidates.extend([r for r in repos if r.get("repoPath") == rp])

    if repo_url:
        candidates.extend([r for r in repos if r.get("repoUrl") == repo_url])

    if alias:
        candidates.extend([r for r in repos if str(r.get("alias", "")).lower() == alias.lower()])

    if session_key:
        # priority: exact task binding
        exact = [
            b for b in binding_rows
            if b.get("sessionKey") == session_key and b.get("taskId", "") == task_id and task_id
        ]
        any_task = [
            b for b in binding_rows
            if b.get("sessionKey") == session_key
        ]
        generic = [
            b for b in binding_rows
            if b.get("sessionKey") == session_key and (not b.get("taskId"))
        ]
        bound = exact or generic or any_task
        for b in sorted(bound, key=lambda x: x.get("updatedAt", ""), reverse=True):
            rid = b.get("repoId")
            for r in repos:
                if r.get("repoId") == rid:
                    candidates.append(r)

    if hint:
        for r in repos:
            hay = " ".join(
                [
                    str(r.get("alias", "")),
                    str(r.get("repoPath", "")),
                    str(r.get("repoUrl", "")),
                ]
            ).lower()
            if hint in hay:
                candidates.append(r)

    # dedupe while keeping order
    seen = set()
    ordered: list[dict[str, Any]] = []
    for c in candidates:
        rid = c.get("repoId")
        if rid in seen:
            continue
        seen.add(rid)
        ordered.append(c)

    if not ordered:
        json_out({"status": "ERROR", "code": "REPO_CONTEXT_BLOCKED", "reason": "no repository context found"}, 1)

    if len(ordered) > 1:
        json_out(
            {
                "status": "ERROR",
                "code": "REPO_SELECTION_REQUIRED",
                "reason": "ambiguous repository context",
                "candidates": [
                    {
                        "alias": c.get("alias", ""),
                        "repoPath": c.get("repoPath", ""),
                        "repoUrl": c.get("repoUrl", ""),
                        "branch": c.get("branch", ""),
                        "lastUsedAt": c.get("lastUsedAt", ""),
                    }
                    for c in ordered[:5]
                ],
            },
            1,
        )

    chosen = ordered[0]
    try:
        origin, branch = validate_repo(chosen.get("repoPath", ""), chosen.get("repoUrl") or None, chosen.get("branch") or None)
    except ValueError as e:
        json_out({"status": "ERROR", "code": str(e)}, 1)

    chosen["lastUsedAt"] = now_iso()
    write_json(registry_path, registry)
    json_out(
        {
            "status": "OK",
            "code": "REPO_ASSERT_OK",
            "repoPath": chosen.get("repoPath", ""),
            "repoUrl": origin or chosen.get("repoUrl", ""),
            "branch": branch or chosen.get("branch", ""),
            "alias": chosen.get("alias", ""),
            "repoId": chosen.get("repoId", ""),
        }
    )

json_out({"status": "ERROR", "reason": f"unknown command: {cmd}"}, 2)
PY

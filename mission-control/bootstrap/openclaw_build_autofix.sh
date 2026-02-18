#!/usr/bin/env bash
set -euo pipefail

REPO_PATH="${1:-}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
BUILD_CMD="${BUILD_CMD:-}"
TEST_CMD="${TEST_CMD:-}"
CHECK_CMD="${CHECK_CMD:-}"

if [[ -z "$REPO_PATH" ]]; then
  echo "Usage: $0 <repoPath>" >&2
  exit 2
fi

if [[ ! -d "$REPO_PATH" ]]; then
  echo "REPO_CONTEXT_BLOCKED: repoPath does not exist: $REPO_PATH" >&2
  exit 3
fi

if ! git -C "$REPO_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "REPO_CONTEXT_BLOCKED: not a git repo: $REPO_PATH" >&2
  exit 4
fi

detect_cmds() {
  if [[ -n "$BUILD_CMD" && -n "$TEST_CMD" && -n "$CHECK_CMD" ]]; then
    return 0
  fi

  if [[ -f "$REPO_PATH/pnpm-lock.yaml" ]]; then
    BUILD_CMD="${BUILD_CMD:-pnpm build}"
    TEST_CMD="${TEST_CMD:-pnpm test}"
    CHECK_CMD="${CHECK_CMD:-pnpm check}"
    return 0
  fi

  if [[ -f "$REPO_PATH/bun.lockb" || -f "$REPO_PATH/bun.lock" ]]; then
    BUILD_CMD="${BUILD_CMD:-bun run build}"
    TEST_CMD="${TEST_CMD:-bun test}"
    CHECK_CMD="${CHECK_CMD:-bun run check}"
    return 0
  fi

  if [[ -f "$REPO_PATH/package-lock.json" ]]; then
    BUILD_CMD="${BUILD_CMD:-npm run build}"
    TEST_CMD="${TEST_CMD:-npm test}"
    CHECK_CMD="${CHECK_CMD:-npm run check}"
    return 0
  fi

  BUILD_CMD="${BUILD_CMD:-}"
  TEST_CMD="${TEST_CMD:-}"
  CHECK_CMD="${CHECK_CMD:-}"
}

run_step() {
  local label="$1"
  local cmd="$2"
  if [[ -z "$cmd" ]]; then
    echo "BUILD_LOOP_BLOCKED: missing command for step '$label'" >&2
    return 2
  fi

  echo "[$label] $cmd"
  if ! (cd "$REPO_PATH" && bash -lc "$cmd"); then
    echo "FAILED_STEP=$label"
    echo "FAILED_CMD=$cmd"
    return 1
  fi
  return 0
}

detect_cmds

attempt=1
while [[ "$attempt" -le "$MAX_ATTEMPTS" ]]; do
  echo "BUILD_LOOP_ATTEMPT=$attempt/$MAX_ATTEMPTS"
  if run_step "build" "$BUILD_CMD" && run_step "tests" "$TEST_CMD" && run_step "check" "$CHECK_CMD"; then
    echo "BUILD_LOOP_OK: all validation steps passed on attempt $attempt"
    exit 0
  fi

  if [[ "$attempt" -lt "$MAX_ATTEMPTS" ]]; then
    echo "BUILD_LOOP_RETRY: validation failed, retrying after fix."
  fi
  attempt=$((attempt + 1))
done

echo "BUILD_LOOP_BLOCKED: exhausted $MAX_ATTEMPTS attempts. Provide root-cause hypothesis and minimal repro command." >&2
exit 1

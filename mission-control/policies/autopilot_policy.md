# Mission Control Autopilot Policy

## Purpose
- Allow unattended overnight build/debug loops with bounded risk and cost.
- Enforce hard runtime stops without relying on model judgment.

## Handshake (mandatory)
- For any non-trivial build request, supervisor must ask whether to enable autopilot.
- If user says yes, supervisor must confirm these parameters before execution:
  - `maxRepairRounds` (default: 8)
  - `maxIterationsPerRound` (default: 3)
  - `maxDurationHours` (default: 8)
  - `maxBudgetUsd` (default: 15)
  - `noProgressLimit` (default: 3)
  - `stopCondition` (`GREEN` or `ACCEPTANCE_PASS`, default: `GREEN`)

## Runtime governor contract
- The governor is deterministic and runs in `openclaw_autopilot_state.sh cycle`.
- Every cycle must execute in this order:
  1. guard pre-check,
  2. atomic state update (`currentRound += 1`),
  3. bounded executor (`report -> self-heal -> optional build autofix`),
  4. atomic state finalize,
  5. guard post-check.
- If any hard limit is hit in pre/post guard, autopilot must set `enabled=false` immediately.

## Autopilot state
- Persist state in:
  - `~/.openclaw/workspace/control-loop/autopilot/state.json`
- Writes must be atomic (temp file + rename) under lock.
- Required fields:
  - `enabled`
  - `task`
  - `startedAtUtc`
  - `stoppedAtUtc`
  - `stopReason`
  - `maxRepairRounds`
  - `maxIterationsPerRound`
  - `maxDurationHours`
  - `maxBudgetUsd`
  - `noProgressLimit`
  - `stopCondition`
  - `currentRound`
  - `totalCycles`
  - `consecutiveNoProgress`
  - `lastProgressRound`
  - `lastCycleFingerprint`
  - `lastResult`
  - `lastGuardCode`
  - `lastGuardReason`
  - `budgetBaselineCostUsd`
  - `observedBudgetUsd`
  - `lastObservedTotalCostUsd`
  - `elapsedHours`

## Runtime budget source
- Budget must come from runtime cost telemetry, not prompt estimates.
- Source of truth:
  - `openclaw gateway usage-cost --json --days 1`
  - use `totals.totalCost` as observed cumulative spend,
  - compute `observedBudgetUsd = max(0, observedTotalCost - budgetBaselineCostUsd)`.

## No-progress detector
- Each cycle computes a deterministic fingerprint from:
  - latest control-loop report,
  - latest self-heal JSON,
  - build step status.
- If fingerprint is unchanged vs previous cycle:
  - increment `consecutiveNoProgress`.
- Else:
  - reset `consecutiveNoProgress` to `0` and set `lastProgressRound=currentRound`.

## Stop conditions (hard stop)
- Stop immediately when one is true:
  - stop condition satisfied (`GREEN` or `ACCEPTANCE_PASS`),
  - `currentRound >= maxRepairRounds`,
  - elapsed hours exceeds `maxDurationHours`,
  - observed budget exceeds `maxBudgetUsd`,
  - `consecutiveNoProgress >= noProgressLimit`.
- Hard stop codes:
  - `HARD_STOP_MAX_ROUNDS`
  - `HARD_STOP_MAX_DURATION`
  - `HARD_STOP_MAX_BUDGET`
  - `HARD_STOP_NO_PROGRESS`
  - `HARD_STOP_UI_PROOF_SLA` (frontend proof older than 5 minutes / missing, only when screenshot decision is `granted`)

## Safety
- Never bypass research/repo/build gates.
- Never switch repos implicitly.
- Never run destructive git commands.
- On stop, emit concise summary with:
  - final status,
  - what was fixed,
  - remaining blockers,
  - exact next action.

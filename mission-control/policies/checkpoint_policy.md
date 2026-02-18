# Checkpoint Policy v1 (Frequent State Sync)

## Goal
Keep agent continuity high across isolated runs and restarts.

## Required cadence
- While a task is active, write a checkpoint at least every 5 minutes.
- Always checkpoint after each major phase transition.
- Always checkpoint before handoff to another agent.

## Required files
- `WORKING.md`: live task state and next action.
- `DECISIONS.md`: important decisions and why.
- `memory/YYYY-MM-DD.md`: dated execution log.

## Checkpoint minimum content
- timestamp
- done since last checkpoint
- current in-progress step
- blockers/risk
- next exact step

## Anti-bloat rule
- Keep each checkpoint concise (3-8 bullets).
- Store details in artifacts/files; keep `WORKING.md` action-focused.

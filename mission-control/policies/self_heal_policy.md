# Self-Heal Policy v1

## Goal
Turn KPI drift into automatic recovery actions with clear thresholds and deterministic outputs.

## Thresholds
- `delegation_success_rate`: warn `< 95`, critical `< 85`
- `retry_rate`: warn `> 20`, critical `> 35`
- `stalled_task_count`: warn `> 0`, critical `>= 3`
- `evaluator_global_score`: warn `< 75`, critical `< 60`

## Automatic Actions
1) `stalled_task_count > 0`
   - run watchdog with wake enabled,
   - append action log in `control-loop/SELF_HEAL.md`.
2) Warning-only drift
   - send one remediation wake (`CONTROL_LOOP_REMEDIATION`) with exact failing KPIs.
3) Critical drift
   - send one escalation wake (`CONTROL_LOOP_ESCALATE`) with failing KPIs,
   - require next loop to include explicit owner + deadline in `SELF_HEAL.md`.

## Guardrails
- Max one remediation wake per run.
- Max one escalation wake per run.
- Always write machine-readable result to `control-loop/self-heal/latest.json`.
- If evidence is missing, return `BLOCKED` and ask for report regeneration.

# Mission Control Operational Playbook (Phase 5)

## Objective
- Keep multi-agent delivery stable under load while controlling model and heartbeat cost.

## Daily Operator Loop
1. Refresh control loop report:
   - `mission-control/bootstrap/openclaw_control_loop_report.sh`
2. Refresh hardening/scale reports:
   - `mission-control/bootstrap/openclaw_phase4_hardening.sh`
   - `mission-control/bootstrap/openclaw_phase5_scale_optimization.sh`
3. Check acceptance verdict:
   - `~/.openclaw/workspace/control-loop/scale/ACCEPTANCE_LATEST.md`

## Alert Routing
- `ROUTING_BLOCKED`: retry once with explicit `agentId`; if repeated, escalate to operator.
- `RESEARCH_GATE_BLOCKED`: force research-seo brief approval before coding resumes (`approved` for `FULL`, `approved-lite|approved` for `MINI`).
- `REPO_SELECTION_REQUIRED`: ask for explicit repo target and bind via repo-context memory.
- `BUILD_LOOP_BLOCKED`: assign root-cause owner lane and run auto-fix loop.
- `A2A_TRACE_DELIVERY_FAILED`: keep digest live, fix trace channel/to/account routing.

## Cost Profiles
- `balanced`: default profile for normal operation.
- `aggressive-save`: for cost pressure periods.
- `throughput`: for short high-load windows (release, migration, large redesign).

## Throughput Knobs
- `agents.defaults.subagents.maxConcurrent`
- `agents.defaults.subagents.archiveAfterMinutes`
- `messages.queue.debounceMs`
- `messages.queue.cap`
- `env.OPENCLAW_A2A_TRACE_TURNS`

## Rollback
1. Reapply baseline crons:
   - `HEARTBEAT_MODEL=google/gemini-2.0-flash mission-control/bootstrap/openclaw_squad_crons.sh`
2. Reapply baseline autonomy:
   - `mission-control/bootstrap/openclaw_squad_autonomy_tune.sh`
3. Restart gateway:
   - `openclaw gateway restart`

## Acceptance Gate
- All must hold:
  - Phase 4 chaos/policy/security green.
  - Phase 5 cost/throughput reports generated in current cycle.
  - `delegation_success_rate >= 95%`
  - `retry_rate <= 20%`
  - `repo_determinism_failures = 0`
  - `build_loop_blocked_count = 0`
  - `a2a_trace_delivery_failures_window_60m = 0` (or documented transient with mitigation)
